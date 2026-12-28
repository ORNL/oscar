package lifecycle

import (
	"archive/zip"
	"bytes"
	"compress/flate"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	goruntime "runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	DefaultSupportTailLines = 2500
	MinSupportTailLines     = 1
	MaxSupportTailLines     = 10000
	MaxSupportZipBytes      = 25 * 1024 * 1024
	MaxSupportHighlights    = 30
	MaxSupportHighlightLen  = 360
)

var neverCollectedPaths = []string{
	"secrets/*",
	"/run/secrets/*",
	"tls/*.key",
	".keystore/*",
	"hivemq-data/*",
	".moduledata/oscar-identity.json",
	".moduledata/.break-glass-reset.*",
	"remote-access/*",
}

// SupportBundleOptions configures `oscar-ctl support-bundle`.
type SupportBundleOptions struct {
	OutputPath string
	TailLines  int
}

// SupportBundleResult describes the generated zero-secret support bundle ZIP.
type SupportBundleResult struct {
	OutputPath      string         `json:"outputPath"`
	SizeBytes       int64          `json:"sizeBytes"`
	EntryCount      int            `json:"entryCount"`
	TailLines       int            `json:"tailLinesRequested"`
	TotalRedactions int            `json:"totalRedactions"`
	RedactionCounts map[string]int `json:"redactionCounts"`
	ErrorLineCount  int            `json:"errorLineCount"`
	WarnLineCount   int            `json:"warnLineCount"`
	Warnings        []string       `json:"warnings,omitempty"`
}

// Redactor implements OSCAR's exact automatic-edge-redaction pipeline for support bundles
// (matching oscar-setup.sh:1902-2404 and oscar-setup.ps1:2187-2878).
type Redactor struct {
	Counts map[string]int
}

// NewRedactor initializes a Redactor with all 10 canonical counter keys zeroed.
func NewRedactor() *Redactor {
	return &Redactor{
		Counts: map[string]int{
			"privateKeyBlocks":     0,
			"uriCredentials":       0,
			"authHeaders":          0,
			"cookieHeaders":        0,
			"sessionTokens":        0,
			"queryParameters":      0,
			"keyValueSecrets":      0,
			"jsonFields":           0,
			"emails":               0,
			"containerEnvStripped": 0,
		},
	}
}

func (r *Redactor) Total() int {
	total := 0
	for _, c := range r.Counts {
		total += c
	}
	return total
}

var (
	sbSafeKeys = map[string]bool{
		"cookiename":     true,
		"keyalias":       true,
		"idprovidertype": true,
		"authmethod":     true,
		"securecookie":   true,
	}
	sbSecretFileKeys = map[string]bool{
		"passwordfile":   true,
		"secretfile":     true,
		"privatekeyfile": true,
		"keystorepath":   true,
		"truststorepath": true,
	}
	sbSensitiveExact = map[string]bool{
		"password": true, "passwd": true, "pwd": true, "secret": true, "token": true,
		"apikey": true, "api_key": true, "authkey": true, "auth_key": true,
		"preauthkey": true, "pre_auth_key": true, "clientsecret": true, "client_secret": true,
		"accesstoken": true, "access_token": true, "refreshtoken": true, "refresh_token": true,
		"idtoken": true, "id_token": true, "privatekey": true, "private_key": true,
		"passphrase": true, "pgpassword": true, "authorization": true, "cookie": true,
		"setcookie": true, "set_cookie": true, "sessionid": true, "backupkey": true, "backup_key": true,
	}
	sbSensitiveSuffixes = []string{
		"password", "passwd", "secret", "token", "apikey", "api_key", "privatekey", "private_key", "passphrase",
	}

	sbRePrivKeyBlock = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----`)
	sbRePrivKeyOpen  = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*$`)
	sbReURICreds     = regexp.MustCompile(`(?i)((?:jdbc:)?[a-z][a-z0-9+.-]*://[^/\s:@]+:)([^@\s/]+)(@)`)
	sbReAuthHeader   = regexp.MustCompile(`(?i)(\bAuthorization\s*:\s*(?:Bearer|Basic|Digest|Token)\s+)[^\s"',;\]})]+`)
	sbReBareBearer   = regexp.MustCompile(`(?i)(\b(?:Bearer|Basic)\s+)[A-Za-z0-9+/=._:-]{12,}`)
	sbReCookieHdr    = regexp.MustCompile(`(?i)(\b(?:Set-)?Cookie\s*:\s*)([^\r\n]+)`)
	sbReCookiePair   = regexp.MustCompile(`([A-Za-z0-9_.-]+=)([^;\r\n]+)`)
	sbReSessionTok   = regexp.MustCompile(`(?i)\b(OSCAR_SESSION|JSESSIONID)=([A-Za-z0-9._~:/%+-]+)`)
	sbReQueryParam   = regexp.MustCompile(`(?i)([?&](?:token|access_token|refresh_token|id_token|api_key|apikey|password|passwd|secret|auth|auth_key|key|sig|signature)=)([^&\s"']+)`)
	sbReKVSecret     = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|auth[_-]?key|pre[_-]?auth[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|private[_-]?key|passphrase|pgpassword)\b(\s*[:=]\s*)("([^"]*)"|'([^']*)'|([^\s,;&"'\r\n\]})]+))`)
	sbReEmail        = regexp.MustCompile(`([A-Za-z0-9._%+-])([A-Za-z0-9._%+-]*)@([A-Za-z0-9.-]+\.[A-Za-z]{2,})`)

	sbReSanitizeName = regexp.MustCompile(`[^A-Za-z0-9._-]+`)
	sbReSafeModLog   = regexp.MustCompile(`^[A-Za-z0-9._-]{1,120}$`)
)

func isSecretFileKey(k string) bool {
	return sbSecretFileKeys[strings.ToLower(strings.TrimSpace(k))]
}

func isSensitiveJSONKey(k string) bool {
	lk := strings.ToLower(strings.TrimSpace(k))
	if sbSafeKeys[lk] {
		return false
	}
	if sbSensitiveExact[lk] {
		return true
	}
	for _, suf := range sbSensitiveSuffixes {
		if strings.HasSuffix(lk, suf) {
			return true
		}
	}
	return false
}

// RedactText applies all 10 automatic-edge-redaction rules in canonical order and updates Counts.
func (r *Redactor) RedactText(in string) string {
	if in == "" {
		return ""
	}
	out := strings.ReplaceAll(strings.ReplaceAll(in, "\r\n", "\n"), "\r", "\n")

	out = sbRePrivKeyBlock.ReplaceAllStringFunc(out, func(_ string) string {
		r.Counts["privateKeyBlocks"]++
		return "[REDACTED_PRIVATE_KEY]"
	})
	out = sbRePrivKeyOpen.ReplaceAllStringFunc(out, func(_ string) string {
		r.Counts["privateKeyBlocks"]++
		return "[REDACTED_PRIVATE_KEY]"
	})

	out = sbReURICreds.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReURICreds.FindStringSubmatch(m)
		if len(sm) != 4 || sm[2] == "[REDACTED]" {
			return m
		}
		r.Counts["uriCredentials"]++
		return sm[1] + "[REDACTED]" + sm[3]
	})

	out = sbReAuthHeader.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReAuthHeader.FindStringSubmatch(m)
		if len(sm) != 2 || strings.HasSuffix(m, "[REDACTED]") {
			return m
		}
		r.Counts["authHeaders"]++
		return sm[1] + "[REDACTED]"
	})

	out = sbReBareBearer.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReBareBearer.FindStringSubmatch(m)
		if len(sm) != 2 || strings.HasSuffix(m, "[REDACTED]") {
			return m
		}
		r.Counts["authHeaders"]++
		return sm[1] + "[REDACTED]"
	})

	out = sbReCookieHdr.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReCookieHdr.FindStringSubmatch(m)
		if len(sm) != 3 {
			return m
		}
		valPart := sbReCookiePair.ReplaceAllStringFunc(sm[2], func(pm string) string {
			psm := sbReCookiePair.FindStringSubmatch(pm)
			if len(psm) != 3 || strings.TrimSpace(psm[2]) == "[REDACTED]" {
				return pm
			}
			r.Counts["cookieHeaders"]++
			return psm[1] + "[REDACTED]"
		})
		return sm[1] + valPart
	})

	out = sbReSessionTok.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReSessionTok.FindStringSubmatch(m)
		if len(sm) != 3 || sm[2] == "[REDACTED]" {
			return m
		}
		r.Counts["sessionTokens"]++
		return sm[1] + "=[REDACTED]"
	})

	out = sbReQueryParam.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReQueryParam.FindStringSubmatch(m)
		if len(sm) != 3 || sm[2] == "[REDACTED]" {
			return m
		}
		r.Counts["queryParameters"]++
		return sm[1] + "[REDACTED]"
	})

	out = sbReKVSecret.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReKVSecret.FindStringSubmatch(m)
		if len(sm) < 7 {
			return m
		}
		key, sep, rawVal := sm[1], sm[2], sm[3]
		quote := ""
		inner := rawVal
		if len(rawVal) >= 2 && ((rawVal[0] == '"' && rawVal[len(rawVal)-1] == '"') || (rawVal[0] == '\'' && rawVal[len(rawVal)-1] == '\'')) {
			quote = rawVal[:1]
			inner = rawVal[1 : len(rawVal)-1]
		}
		if inner == "" || strings.HasPrefix(inner, "[REDACTED") {
			return m
		}
		r.Counts["keyValueSecrets"]++
		return key + sep + quote + "[REDACTED]" + quote
	})

	out = sbReEmail.ReplaceAllStringFunc(out, func(m string) string {
		sm := sbReEmail.FindStringSubmatch(m)
		if len(sm) != 4 || sm[2] == "***" {
			return m
		}
		r.Counts["emails"]++
		return sm[1] + "***@" + sm[3]
	})

	return out
}

// RedactJSON recursively scrubs sensitive keys and string values while preserving numbers
// (caller must decode with dec.UseNumber()).
func (r *Redactor) RedactJSON(v any) any {
	switch cur := v.(type) {
	case map[string]any:
		out := make(map[string]any, len(cur))
		for k, val := range cur {
			if isSecretFileKey(k) {
				if val != nil && val != "" {
					r.Counts["jsonFields"]++
					out[k] = "[REDACTED_SECRET_FILE]"
				} else {
					out[k] = val
				}
				continue
			}
			if isSensitiveJSONKey(k) {
				if val != nil && val != "" {
					r.Counts["jsonFields"]++
					out[k] = "[REDACTED]"
				} else {
					out[k] = val
				}
				continue
			}
			out[k] = r.RedactJSON(val)
		}
		return out
	case []any:
		out := make([]any, len(cur))
		for i, item := range cur {
			out[i] = r.RedactJSON(item)
		}
		return out
	case string:
		return r.RedactText(cur)
	default:
		return cur
	}
}

// RedactEnvFile redacts .env line-by-line (preserving empty values as `K=`) and returns
// redacted content plus any extracted OSCAR_VERSION.
func (r *Redactor) RedactEnvFile(raw string) (string, string) {
	var outLines []string
	configuredVer := ""
	for _, line := range strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			outLines = append(outLines, r.RedactText(line))
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			outLines = append(outLines, r.RedactText(line))
			continue
		}
		keyTrim := strings.TrimSpace(k)
		upperKey := strings.ToUpper(keyTrim)
		valTrim := strings.TrimSpace(v)
		if keyTrim == "OSCAR_VERSION" && valTrim != "" {
			configuredVer = valTrim
		}
		if valTrim == "" {
			outLines = append(outLines, keyTrim+"=")
			continue
		}
		if isSecretFileKey(keyTrim) {
			r.Counts["keyValueSecrets"]++
			outLines = append(outLines, keyTrim+"=[REDACTED_SECRET_FILE]")
			continue
		}
		if isSensitiveJSONKey(keyTrim) || strings.Contains(upperKey, "SECRET") || (strings.Contains(upperKey, "KEY") && !strings.Contains(upperKey, "BACKUP_MODE")) {
			r.Counts["keyValueSecrets"]++
			outLines = append(outLines, keyTrim+"=[REDACTED]")
			continue
		}
		outLines = append(outLines, keyTrim+"="+r.RedactText(v))
	}
	return strings.Join(outLines, "\n"), configuredVer
}

func marshalNoEscapePretty(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func decodeJSONUseNumber(raw []byte) (any, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return nil, err
	}
	return v, nil
}

// ExportSupportBundle collects an automatically redacted, zero-secret host diagnostic ZIP
// archive (<= 25 MiB, mode 0600), working non-root, unconfigured, and even when Docker is
// stopped or degraded.
func (m *Manager) ExportSupportBundle(ctx context.Context, opts SupportBundleOptions) (*SupportBundleResult, error) {
	if err := m.AssertSupportedHost(); err != nil {
		return nil, err
	}
	tail := opts.TailLines
	if tail == 0 {
		tail = DefaultSupportTailLines
	}
	if tail < MinSupportTailLines || tail > MaxSupportTailLines {
		return nil, fmt.Errorf("--tail must be an integer between %d and %d (got %d)", MinSupportTailLines, MaxSupportTailLines, tail)
	}

	dir := m.Runner.ReleaseDir
	now := time.Now().UTC()
	tsStamp := now.Format("20060102T150405Z")
	defaultFile := fmt.Sprintf("oscar-host-support-%s.zip", tsStamp)

	explicitOutput := strings.TrimSpace(opts.OutputPath) != ""
	targetZip, err := resolveSupportOutputPath(dir, opts.OutputPath, defaultFile)
	if err != nil {
		return nil, err
	}

	// Offline bundle immutability guard: refuse writing inside ReleaseDir when SHA256SUMS exists
	if fi, serr := os.Lstat(filepath.Join(dir, "SHA256SUMS")); serr == nil && fi.Mode().IsRegular() {
		physDir := normalizeStorageProbePath(dir, "")
		physTarget := normalizeStorageProbePath(targetZip, "")
		if pathEqualsOrWithin(physTarget, physDir) {
			return nil, fmt.Errorf("refusing to write support bundle inside verified offline release directory (%s); specify --output outside the bundle", dir)
		}
	}

	if err := runtime.CheckPathIsSafeFile(targetZip); err != nil {
		return nil, fmt.Errorf("unsafe support bundle output path: %w", err)
	}

	red := NewRedactor()
	var entries []supportZipEntry
	addText := func(name, content string) {
		entries = append(entries, supportZipEntry{name: name, data: []byte(content)})
	}

	var errorLines, warnLines int
	var highlights []string
	scanHighlights := func(srcPath, text string) {
		for _, ln := range strings.Split(text, "\n") {
			upper := strings.ToUpper(ln)
			isErr := strings.Contains(upper, "ERROR") || strings.Contains(upper, "FATAL") || strings.Contains(upper, "EXCEPTION") || strings.Contains(upper, "PANIC")
			isWarn := !isErr && strings.Contains(upper, "WARN")
			if isErr {
				errorLines++
			} else if isWarn {
				warnLines++
			} else {
				continue
			}
			if len(highlights) < MaxSupportHighlights {
				h := fmt.Sprintf("[%s] %s", srcPath, strings.TrimSpace(ln))
				if len(h) > MaxSupportHighlightLen {
					h = h[:MaxSupportHighlightLen]
				}
				highlights = append(highlights, h)
			}
		}
	}

	releaseVer := "unknown"
	if ef, lerr := runtime.LoadEnvFile(filepath.Join(dir, ".env.example")); lerr == nil {
		if v := strings.TrimSpace(ef.Get("OSCAR_VERSION", "")); v != "" {
			releaseVer = v
		}
	}
	configuredVer := ""

	// 1. host/system-info.txt
	sysInfo := red.RedactText(collectHostSystemInfo(ctx, dir, releaseVer))
	addText("host/system-info.txt", sysInfo)

	// 2. host/env.redacted.txt
	if rawEnv, rerr := runtime.ReadRegularFileBounded(filepath.Join(dir, ".env"), 256*1024); rerr == nil {
		redEnv, cfgVer := red.RedactEnvFile(string(rawEnv))
		configuredVer = cfgVer
		addText("host/env.redacted.txt", redEnv)
	}

	// 3. host/init-state.txt
	if rawInit, rerr := runtime.ReadRegularFileBounded(filepath.Join(dir, ".oscar-init-state"), 64*1024); rerr == nil {
		addText("host/init-state.txt", red.RedactText(string(rawInit)))
	}

	// 4. tls/certificate-info.txt (pure Go crypto/x509 — zero openssl or container call)
	if certInfo := inspectPublicCertInfo(filepath.Join(dir, "tls", "server.crt")); certInfo != "" {
		addText("tls/certificate-info.txt", red.RedactText(certInfo))
	}

	// 5. Docker diagnostics (best-effort; works even when Docker is down)
	dockerReady := m.assertDockerReady(ctx) == nil
	var containerSummaries []map[string]any
	if dockerReady {
		if psOut, _, perr := m.Runner.Compose(ctx, nil, nil, "ps", "-a"); perr == nil && strings.TrimSpace(psOut) != "" {
			addText("docker/compose-ps.txt", red.RedactText(psOut))
		}
		if volOut, _, verr := m.Runner.RunDocker(ctx, nil, "volume", "ls", "--filter", "name=oscar"); verr == nil && strings.TrimSpace(volOut) != "" {
			addText("docker/volumes.txt", red.RedactText(volOut))
		}

		// Enumerate oscar project containers
		idOut, _, ierr := m.Runner.RunDocker(ctx, nil, "ps", "-a", "-q", "--filter", "label=com.docker.compose.project=oscar")
		var cids []string
		if ierr == nil {
			for _, ln := range strings.Split(strings.ReplaceAll(idOut, "\r\n", "\n"), "\n") {
				if cid := strings.TrimSpace(ln); cid != "" {
					cids = append(cids, cid)
				}
			}
		}
		if len(cids) > 0 {
			inspectArgs := append([]string{"inspect"}, cids...)
			if rawInsp, _, derr := m.Runner.RunDocker(ctx, nil, inspectArgs...); derr == nil && strings.TrimSpace(rawInsp) != "" {
				if redactedInsp, summaries := redactDockerInspect(rawInsp, red); len(redactedInsp) > 0 {
					entries = append(entries, supportZipEntry{name: "docker/inspect.redacted.json", data: redactedInsp})
					containerSummaries = summaries
				}
			}

			// Collect container logs
			for _, cid := range cids {
				nameOut, _, _ := m.Runner.RunDocker(ctx, nil, "inspect", "--format", "{{.Name}}", cid)
				cname := strings.TrimPrefix(strings.TrimSpace(nameOut), "/")
				if cname == "" {
					cname = cid
				}
				safeName := sbReSanitizeName.ReplaceAllString(cname, "_")
				lctx, lcancel := context.WithTimeout(ctx, 20*time.Second)
				logOut, logErr, _ := m.Runner.RunDocker(lctx, nil, "logs", "--timestamps", "--tail", strconv.Itoa(tail), cid)
				lcancel()
				combined := logOut
				if logErr != "" {
					if combined != "" && !strings.HasSuffix(combined, "\n") {
						combined += "\n"
					}
					combined += logErr
				}
				if strings.TrimSpace(combined) != "" {
					redLog := red.RedactText(combined)
					entryName := "logs/" + safeName + ".log"
					addText(entryName, redLog)
					scanHighlights(entryName, redLog)
				}
			}
		}

		// 6. Sandboxed oscar_oscar_state volume extraction via stdin script (zero -c quoting hazard)
		volItems := m.extractVolumeSupportFiles(ctx, tail, red, scanHighlights)
		for _, vi := range volItems {
			entries = append(entries, vi)
		}

		// 7. archive/status.txt (admin + configured only; bounded allowlisted script hook)
		if m.IsConfigured() && m.AssertAdmin() == nil {
			if archOut := m.collectArchiveStatusBestEffort(ctx); strings.TrimSpace(archOut) != "" {
				addText("archive/status.txt", red.RedactText(archOut))
			}
		}
	}

	// 8. ups/status.json & host-health/status.json
	for _, snap := range []struct {
		src  string
		dest string
	}{
		{filepath.Join(dir, "ups", "status.json"), "ups/status.json"},
		{filepath.Join(dir, "host-health", "status.json"), "host-health/status.json"},
	} {
		if raw, rerr := runtime.ReadRegularFileBounded(snap.src, 512*1024); rerr == nil {
			if parsed, perr := decodeJSONUseNumber(raw); perr == nil {
				if out, merr := marshalNoEscapePretty(red.RedactJSON(parsed)); merr == nil {
					entries = append(entries, supportZipEntry{name: snap.dest, data: out})
					continue
				}
			}
			addText(snap.dest, red.RedactText(string(raw)))
		}
	}

	// 9. rpm-proxy/* (if configured and not test-mode suppressed)
	if !isTestModeSuppressed("OSCAR_RPM_PROXY_TEST_ALLOW") {
		for _, item := range m.collectRPMProxySupportFiles(ctx, red, scanHighlights) {
			entries = append(entries, item)
		}
	}

	// 10. academy/status.redacted.json (if Academy is initialized; zero secrets, zero host SOP path, zero trainee PII)
	if acadEntry, ok := m.collectAcademySupportSummary(ctx, dockerReady, red); ok {
		entries = append(entries, acadEntry)
	}

	if containerSummaries == nil {
		containerSummaries = []map[string]any{}
	}
	if highlights == nil {
		highlights = []string{}
	}

	countsCopy := make(map[string]int, len(red.Counts))
	for k, v := range red.Counts {
		countsCopy[k] = v
	}
	totalRed := red.Total()

	summaryDoc := map[string]any{
		"schemaVersion":      1,
		"bundleType":         "oscar-support-bundle",
		"bundleSource":       "host-cli",
		"platform":           goruntime.GOOS + "/" + goruntime.GOARCH,
		"generatedAt":        now.Format(time.RFC3339),
		"releaseVersion":     releaseVer,
		"configuredVersion":  configuredVer,
		"tailLinesRequested": tail,
		"containers":         containerSummaries,
		"logs": map[string]any{
			"errorLineCount":   errorLines,
			"warnLineCount":    warnLines,
			"recentHighlights": highlights,
		},
		"redaction": map[string]any{
			"applied":         true,
			"totalRedactions": totalRed,
		},
	}
	redReportDoc := map[string]any{
		"schemaVersion":   1,
		"policy":          "automatic-edge-redaction",
		"bundleSource":    "host-cli",
		"neverCollected":  neverCollectedPaths,
		"counts":          countsCopy,
		"totalRedactions": totalRed,
	}

	summaryBytes, err := marshalNoEscapePretty(summaryDoc)
	if err != nil {
		return nil, err
	}
	redReportBytes, err := marshalNoEscapePretty(redReportDoc)
	if err != nil {
		return nil, err
	}

	// Order: summary.json and redaction-report.json ALWAYS first!
	ordered := make([]supportZipEntry, 0, len(entries)+2)
	ordered = append(ordered,
		supportZipEntry{name: "summary.json", data: summaryBytes},
		supportZipEntry{name: "redaction-report.json", data: redReportBytes},
	)
	ordered = append(ordered, entries...)

	var warnings []string
	finalPath, sizeBytes, entryCount, writeErr := writeSupportZipAtomic(targetZip, ordered, func(origErr error) (string, bool) {
		// Windows default-dir EACCES fallback to %TEMP% when --output was not explicitly given
		if !explicitOutput && errors.Is(origErr, os.ErrPermission) {
			fallback := filepath.Join(os.TempDir(), defaultFile)
			warnings = append(warnings, fmt.Sprintf("default output directory not writable; wrote support bundle to %s", fallback))
			return fallback, true
		}
		return "", false
	})
	if writeErr != nil {
		return nil, writeErr
	}
	chownToSudoCallerBestEffort(finalPath)

	return &SupportBundleResult{
		OutputPath:      finalPath,
		SizeBytes:       sizeBytes,
		EntryCount:      entryCount,
		TailLines:       tail,
		TotalRedactions: totalRed,
		RedactionCounts: countsCopy,
		ErrorLineCount:  errorLines,
		WarnLineCount:   warnLines,
		Warnings:        warnings,
	}, nil
}

func resolveSupportOutputPath(releaseDir, requested, defaultFilename string) (string, error) {
	req := strings.TrimSpace(requested)
	if req == "" {
		parent := filepath.Dir(releaseDir)
		if parent == "" || parent == releaseDir || parent == "/" {
			parent = os.TempDir()
		}
		if fi, err := os.Stat(parent); err != nil || !fi.IsDir() {
			parent = os.TempDir()
		}
		return filepath.Join(parent, defaultFilename), nil
	}
	abs, err := filepath.Abs(req)
	if err != nil {
		return "", err
	}
	if fi, serr := os.Lstat(abs); serr == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return "", fmt.Errorf("refusing symlinked output path: %s", abs)
		}
		if fi.IsDir() {
			return filepath.Join(abs, defaultFilename), nil
		}
	}
	return abs, nil
}

type supportZipEntry struct {
	name string
	data []byte
}

func writeSupportZipAtomic(targetPath string, items []supportZipEntry, fallbackFn func(error) (string, bool)) (string, int64, int, error) {
	attempt := func(dst string) (int64, int, error) {
		parent := filepath.Dir(dst)
		if err := runtime.CheckPathIsSafeDir(parent); err != nil {
			return 0, 0, err
		}
		if err := os.MkdirAll(parent, 0o755); err != nil {
			return 0, 0, err
		}
		var rb [6]byte
		_, _ = rand.Read(rb[:])
		tmpPath := filepath.Join(parent, "."+filepath.Base(dst)+".tmp."+hex.EncodeToString(rb[:]))
		f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			return 0, 0, err
		}
		zw := zip.NewWriter(f)
		zw.RegisterCompressor(zip.Deflate, func(out io.Writer) (io.WriteCloser, error) {
			return flate.NewWriter(out, 6)
		})

		estBytes := 0
		count := 0
		for i, it := range items {
			// Always include summary.json (0) and redaction-report.json (1); cap remaining to 25 MiB
			if i >= 2 && estBytes+len(it.data)/2 > MaxSupportZipBytes-65536 {
				continue
			}
			w, werr := zw.Create(it.name)
			if werr != nil {
				_ = zw.Close()
				_ = f.Close()
				_ = os.Remove(tmpPath)
				return 0, 0, werr
			}
			if _, werr := w.Write(it.data); werr != nil {
				_ = zw.Close()
				_ = f.Close()
				_ = os.Remove(tmpPath)
				return 0, 0, werr
			}
			estBytes += len(it.data) / 2
			count++
		}
		if err := zw.Close(); err != nil {
			_ = f.Close()
			_ = os.Remove(tmpPath)
			return 0, 0, err
		}
		_ = f.Chmod(0o600)
		if err := f.Sync(); err != nil {
			_ = f.Close()
			_ = os.Remove(tmpPath)
			return 0, 0, err
		}
		fi, statErr := f.Stat()
		if err := f.Close(); err != nil {
			_ = os.Remove(tmpPath)
			return 0, 0, err
		}
		if err := os.Rename(tmpPath, dst); err != nil {
			_ = os.Remove(tmpPath)
			return 0, 0, err
		}
		var sz int64
		if statErr == nil {
			sz = fi.Size()
		}
		return sz, count, nil
	}

	sz, cnt, err := attempt(targetPath)
	if err != nil && fallbackFn != nil {
		if fbPath, ok := fallbackFn(err); ok {
			sz2, cnt2, err2 := attempt(fbPath)
			if err2 == nil {
				return fbPath, sz2, cnt2, nil
			}
			return "", 0, 0, err2
		}
	}
	if err != nil {
		return "", 0, 0, err
	}
	return targetPath, sz, cnt, nil
}

func inspectPublicCertInfo(certPath string) string {
	raw, err := runtime.ReadRegularFileBounded(certPath, 256*1024)
	if err != nil {
		return ""
	}
	block, _ := pem.Decode(raw)
	if block == nil {
		return ""
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return fmt.Sprintf("Failed to parse certificate %s: %v\n", certPath, err)
	}
	fp := sha256.Sum256(cert.Raw)
	fpParts := make([]string, len(fp))
	for i, b := range fp {
		fpParts[i] = fmt.Sprintf("%02X", b)
	}
	var sans []string
	for _, d := range cert.DNSNames {
		sans = append(sans, "DNS:"+d)
	}
	for _, ip := range cert.IPAddresses {
		sans = append(sans, "IP:"+ip.String())
	}
	sort.Strings(sans)

	var b strings.Builder
	fmt.Fprintf(&b, "Subject:          %s\n", cert.Subject.String())
	fmt.Fprintf(&b, "Issuer:           %s\n", cert.Issuer.String())
	fmt.Fprintf(&b, "Serial:           %X\n", cert.SerialNumber)
	fmt.Fprintf(&b, "Not Before (UTC): %s\n", cert.NotBefore.UTC().Format(time.RFC3339))
	fmt.Fprintf(&b, "Not After (UTC):  %s\n", cert.NotAfter.UTC().Format(time.RFC3339))
	fmt.Fprintf(&b, "IsCA:             %t\n", cert.IsCA)
	fmt.Fprintf(&b, "SHA-256:          %s\n", strings.Join(fpParts, ":"))
	fmt.Fprintf(&b, "SANs:             %s\n", strings.Join(sans, ", "))
	return b.String()
}

func redactDockerInspect(rawJSON string, red *Redactor) ([]byte, []map[string]any) {
	parsed, err := decodeJSONUseNumber([]byte(rawJSON))
	if err != nil {
		return nil, nil
	}
	arr, ok := parsed.([]any)
	if !ok {
		return nil, nil
	}
	var sanitized []any
	var summaries []map[string]any
	for _, item := range arr {
		obj, ok := item.(map[string]any)
		if !ok {
			continue
		}
		name, _ := obj["Name"].(string)
		name = strings.TrimPrefix(name, "/")
		stateSummary := map[string]any{"name": name}
		if cfg, cok := obj["Config"].(map[string]any); cok {
			if envList, eok := cfg["Env"].([]any); eok {
				red.Counts["containerEnvStripped"] += len(envList)
			}
			delete(cfg, "Env")
			if img, iok := cfg["Image"].(string); iok {
				stateSummary["image"] = img
			}
		}
		if mounts, mok := obj["Mounts"].([]any); mok {
			var filtered []any
			for _, m := range mounts {
				mo, mook := m.(map[string]any)
				if !mook {
					continue
				}
				dest, _ := mo["Destination"].(string)
				if dest == "/run/secrets" || strings.HasPrefix(dest, "/run/secrets/") {
					continue
				}
				filtered = append(filtered, mo)
			}
			obj["Mounts"] = filtered
		}
		if st, sok := obj["State"].(map[string]any); sok {
			if statusStr, ok := st["Status"].(string); ok {
				stateSummary["status"] = statusStr
			}
			if h, hok := st["Health"].(map[string]any); hok {
				if hs, ok := h["Status"].(string); ok {
					stateSummary["health"] = hs
				}
			}
		}
		summaries = append(summaries, stateSummary)
		sanitized = append(sanitized, red.RedactJSON(obj))
	}
	out, err := marshalNoEscapePretty(sanitized)
	if err != nil {
		return nil, summaries
	}
	return out, summaries
}

const volumeSupportExtractScript = `tail_n="${1:-2500}"
emit_file() {
  rel="$1"; src="$2"; max_b="$3"
  [ -f "$src" ] && [ ! -L "$src" ] || return 0
  sz=$(wc -c < "$src" 2>/dev/null || echo 0)
  if [ "$max_b" -gt 0 ] && [ "$sz" -gt "$max_b" ]; then
    return 0
  fi
  printf 'FILE:%s:%s\n' "$rel" "$(base64 < "$src" | tr -d '\r\n')"
}
emit_tail() {
  rel="$1"; src="$2"; lines="$3"
  [ -f "$src" ] && [ ! -L "$src" ] || return 0
  printf 'FILE:%s:%s\n' "$rel" "$(tail -n "$lines" "$src" 2>/dev/null | base64 | tr -d '\r\n')"
}
emit_file "config.json" "/state/config.json" 4194304
emit_tail "oscar.log" "/state/oscar.log" "$tail_n"
cnt=0
for d in /state/logs /state/.moduledata; do
  [ -d "$d" ] && [ ! -L "$d" ] || continue
  for f in "$d"/*.log; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    cnt=$((cnt + 1))
    [ "$cnt" -le 10 ] || break
    bn=$(basename "$f")
    emit_tail "module-logs/$bn" "$f" 200
  done
done
`

func (m *Manager) extractVolumeSupportFiles(ctx context.Context, tail int, red *Redactor, scanHighlights func(string, string)) []supportZipEntry {
	if _, _, err := m.Runner.RunDocker(ctx, nil, "volume", "inspect", "oscar_oscar_state"); err != nil {
		return nil
	}
	helperImg := m.oscarImageRef()
	rctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	out, _, err := m.Runner.RunDocker(
		rctx,
		strings.NewReader(volumeSupportExtractScript),
		"run", "--rm", "-i",
		"--network", "none",
		"--read-only",
		"--cap-drop", "ALL",
		"--security-opt", "no-new-privileges",
		"--workdir", "/",
		"--user", "10001:10001",
		"--volume", "oscar_oscar_state:/state:ro",
		"--entrypoint", "sh",
		helperImg, "-seu", strconv.Itoa(tail),
	)
	if err != nil && strings.TrimSpace(out) == "" {
		return nil
	}
	var res []supportZipEntry
	for _, line := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
		if !strings.HasPrefix(line, "FILE:") {
			continue
		}
		rest := strings.TrimPrefix(line, "FILE:")
		rel, b64, ok := strings.Cut(rest, ":")
		if !ok || strings.Contains(rel, "..") || strings.HasPrefix(rel, "/") || strings.Contains(rel, `\`) {
			continue
		}
		decoded, derr := base64.StdEncoding.DecodeString(strings.TrimSpace(b64))
		if derr != nil {
			continue
		}
		switch {
		case rel == "config.json":
			parsed, perr := decodeJSONUseNumber(decoded)
			if perr != nil {
				// NEVER emit raw config.json on parse error!
				res = append(res, supportZipEntry{
					name: "volume/config.error.txt",
					data: []byte(fmt.Sprintf("Failed to parse volume config.json for automatic redaction: %v\nRaw file intentionally omitted.\n", perr)),
				})
				continue
			}
			redBytes, merr := marshalNoEscapePretty(red.RedactJSON(parsed))
			if merr == nil {
				res = append(res, supportZipEntry{name: "volume/config.redacted.json", data: redBytes})
			}
		case rel == "oscar.log":
			redLog := red.RedactText(string(decoded))
			res = append(res, supportZipEntry{name: "volume/oscar.log", data: []byte(redLog)})
			scanHighlights("volume/oscar.log", redLog)
		case strings.HasPrefix(rel, "module-logs/"):
			leaf := strings.TrimPrefix(rel, "module-logs/")
			if !sbReSafeModLog.MatchString(leaf) {
				continue
			}
			redLog := red.RedactText(string(decoded))
			entryName := "volume/module-logs/" + leaf
			res = append(res, supportZipEntry{name: entryName, data: []byte(redLog)})
			scanHighlights(entryName, redLog)
		}
	}
	return res
}

func (m *Manager) collectArchiveStatusBestEffort(ctx context.Context) string {
	dir := m.Runner.ReleaseDir
	cctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	if goruntime.GOOS == "windows" {
		script := filepath.Join(dir, "oscar-storage.ps1")
		if runtime.CheckPathIsSafeFile(script) != nil {
			return ""
		}
		if fi, err := os.Lstat(script); err != nil || !fi.Mode().IsRegular() {
			return ""
		}
		psExe := filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
		if _, err := os.Stat(psExe); err != nil {
			psExe = "powershell.exe"
		}
		cmd := exec.CommandContext(cctx, psExe, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, "-Command", "archive", "-Action", "status")
		cmd.Dir = dir
		cmd.Stdin = nil
		out, _ := cmd.CombinedOutput()
		return string(out)
	}
	script := filepath.Join(dir, "oscar-storage.sh")
	if runtime.CheckPathIsSafeFile(script) != nil {
		return ""
	}
	if fi, err := os.Lstat(script); err != nil || !fi.Mode().IsRegular() {
		return ""
	}
	cmd := exec.CommandContext(cctx, "bash", script, "archive", "status")
	cmd.Dir = dir
	cmd.Stdin = nil
	out, _ := cmd.CombinedOutput()
	return string(out)
}

func (m *Manager) collectRPMProxySupportFiles(ctx context.Context, red *Redactor, scanHighlights func(string, string)) []supportZipEntry {
	rpmDir := resolveRPMProxyDir(m.Runner.ReleaseDir)
	cfgPath := filepath.Join(rpmDir, "config.json")
	if runtime.CheckPathIsSafeFile(cfgPath) != nil {
		return nil
	}
	fi, err := os.Lstat(cfgPath)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 {
		return nil
	}

	var out []supportZipEntry
	if raw, rerr := runtime.ReadRegularFileBounded(cfgPath, 256*1024); rerr == nil {
		if parsed, perr := decodeJSONUseNumber(raw); perr == nil {
			if b, merr := marshalNoEscapePretty(red.RedactJSON(parsed)); merr == nil {
				out = append(out, supportZipEntry{name: "rpm-proxy/config.json", data: b})
			}
		} else {
			out = append(out, supportZipEntry{name: "rpm-proxy/config.json", data: []byte(red.RedactText(string(raw)))})
		}
	}
	if raw, rerr := runtime.ReadRegularFileBounded(filepath.Join(rpmDir, "rpm-proxy.env"), 64*1024); rerr == nil {
		redEnv, _ := red.RedactEnvFile(string(raw))
		out = append(out, supportZipEntry{name: "rpm-proxy/rpm-proxy.env", data: []byte(redEnv)})
	}
	if raw, rerr := runtime.ReadRegularFileBounded(filepath.Join(rpmDir, "vips.txt"), 64*1024); rerr == nil {
		out = append(out, supportZipEntry{name: "rpm-proxy/vips.txt", data: []byte(red.RedactText(string(raw)))})
	}

	checkHost, statusPort := resolveRPMProxyStatusEndpoint(rpmDir)
	rpmComposeEnv := buildRPMProxyComposeEnv(m.Runner, cfgPath, checkHost, statusPort)

	client := &http.Client{Timeout: 2 * time.Second}
	hostPort := net.JoinHostPort(checkHost, strconv.Itoa(statusPort))
	for _, ep := range []struct{ path, name string }{
		{"/status", "rpm-proxy/status.json"},
		{"/metrics", "rpm-proxy/metrics.prom"},
	} {
		hctx, cancel := context.WithTimeout(ctx, 2*time.Second)
		if req, rerr := http.NewRequestWithContext(hctx, http.MethodGet, fmt.Sprintf("http://%s%s", hostPort, ep.path), nil); rerr == nil {
			if resp, herr := client.Do(req); herr == nil {
				body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
				_ = resp.Body.Close()
				if resp.StatusCode == http.StatusOK && len(body) > 0 {
					out = append(out, supportZipEntry{name: ep.name, data: []byte(red.RedactText(string(body)))})
				}
			}
		}
		cancel()
	}

	composeFile := filepath.Join(m.Runner.ReleaseDir, "compose.rpm-proxy.yaml")
	if cfi, cerr := os.Lstat(composeFile); cerr == nil && cfi.Mode().IsRegular() {
		lctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		logOut, logErr, _ := m.Runner.RunDockerWithEnv(lctx, rpmComposeEnv, nil, "compose", "--project-name", "oscar-rpm-proxy", "--file", composeFile, "logs", "--no-color", "--tail", "500")
		cancel()
		combined := logOut
		if logErr != "" {
			combined += "\n" + logErr
		}
		if strings.TrimSpace(combined) != "" {
			redLog := red.RedactText(combined)
			out = append(out, supportZipEntry{name: "rpm-proxy/rpm-proxy.log", data: []byte(redLog)})
			scanHighlights("rpm-proxy/rpm-proxy.log", redLog)
		}
	}
	return out
}

// collectAcademySupportSummary exports strictly redacted, zero-secret OSCAR Academy
// telemetry into academy/status.redacted.json when Academy is initialized on this host.
// Never includes access codes, hub secrets, cookie keys, host SOP file paths, or trainee PII.
func (m *Manager) collectAcademySupportSummary(ctx context.Context, dockerReady bool, red *Redactor) (supportZipEntry, bool) {
	dir := m.Runner.ReleaseDir
	academyDir := strings.TrimSpace(os.Getenv("OSCAR_ACADEMY_DIR"))
	if academyDir == "" {
		if ef, err := runtime.LoadEnvFile(filepath.Join(dir, ".env")); err == nil {
			if arch := strings.TrimSpace(ef.Get("OSCAR_ARCHIVE_DIR", "")); arch != "" {
				if !filepath.IsAbs(arch) {
					arch = filepath.Join(dir, arch)
				}
				academyDir = filepath.Join(filepath.Dir(filepath.Clean(arch)), "academy")
			}
		}
	}
	if academyDir == "" {
		academyDir = filepath.Join(filepath.Dir(filepath.Clean(dir)), "oscar-storage", "academy")
	}
	cfgPath := filepath.Join(academyDir, "academy.env")
	fi, err := os.Lstat(cfgPath)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 {
		return supportZipEntry{}, false
	}
	aef, err := runtime.LoadEnvFile(cfgPath)
	if err != nil {
		return supportZipEntry{}, false
	}
	maxSess, _ := strconv.Atoi(strings.TrimSpace(aef.Get("ACADEMY_MAX_SESSIONS", "4")))
	if maxSess <= 0 {
		maxSess = 4
	}
	runtimeDir := strings.TrimSpace(aef.Get("ACADEMY_RUNTIME_DIR", ""))
	if runtimeDir == "" {
		runtimeDir = "/run/oscar-academy"
	}
	agentActive := false
	if sfi, serr := os.Lstat(filepath.Join(runtimeDir, "control", "agent.sock")); serr == nil && (sfi.Mode()&os.ModeSocket) != 0 {
		agentActive = true
	}

	doc := map[string]any{
		"initialized":          true,
		"agentActive":          agentActive,
		"authMode":             strings.TrimSpace(aef.Get("ACADEMY_AUTH_MODE", "")),
		"traineeVersion":       strings.TrimSpace(aef.Get("OSCAR_VERSION", "")),
		"maxSessions":          maxSess,
		"effectiveMaxSessions": maxSess,
		"activeSessions":       0,
		"waitingCount":         0,
		"draining":             false,
		"drainReason":          "",
		"orgSopConfigured":     strings.TrimSpace(aef.Get("ACADEMY_ORG_SOP_FILE", "")) != "",
	}
	if raw, rerr := runtime.ReadRegularFileBounded(filepath.Join(runtimeDir, "sessions.json"), 131072); rerr == nil {
		var snap struct {
			ActiveSessions       int    `json:"activeSessions"`
			EffectiveMaxSessions int    `json:"effectiveMaxSessions"`
			WaitingCount         int    `json:"waitingCount"`
			LimitingFactor       string `json:"limitingFactor"`
			CapacityReason       string `json:"capacityReason"`
			Draining             bool   `json:"draining"`
			DrainReason          string `json:"drainReason"`
			OrgSopConfigured     *bool  `json:"orgSopConfigured"`
		}
		if json.Unmarshal(raw, &snap) == nil {
			doc["activeSessions"] = snap.ActiveSessions
			if snap.EffectiveMaxSessions > 0 {
				doc["effectiveMaxSessions"] = snap.EffectiveMaxSessions
			}
			doc["waitingCount"] = snap.WaitingCount
			if snap.LimitingFactor != "" {
				doc["limitingFactor"] = snap.LimitingFactor
			}
			if snap.CapacityReason != "" {
				doc["capacityReason"] = snap.CapacityReason
			}
			doc["draining"] = snap.Draining
			doc["drainReason"] = red.RedactText(snap.DrainReason)
			if snap.OrgSopConfigured != nil && agentActive {
				doc["orgSopConfigured"] = *snap.OrgSopConfigured
			}
		}
	}
	if dockerReady && m.Runner != nil {
		for _, pair := range []struct{ key, cname string }{
			{"proxyHealth", "oscar-academy-proxy"},
			{"tunnelHealth", "oscar-academy-tunnel"},
		} {
			dctx, cancel := context.WithTimeout(ctx, 5*time.Second)
			out, _, ierr := m.Runner.RunDocker(dctx, nil, "inspect", "--format", "{{if .State.Health}}{{.State.Health.Status}}{{else if .State.Running}}running{{else}}stopped{{end}}", pair.cname)
			cancel()
			if ierr == nil && strings.TrimSpace(out) != "" {
				doc[pair.key] = strings.TrimSpace(out)
			} else {
				doc[pair.key] = "stopped"
			}
		}
	}
	b, merr := marshalNoEscapePretty(doc)
	if merr != nil {
		return supportZipEntry{}, false
	}
	return supportZipEntry{name: "academy/status.redacted.json", data: b}, true
}
