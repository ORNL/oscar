package lifecycle

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/remoteaccess"
	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	"github.com/ORNL/oscar/oscar-ctl/pkg/ups"
)

// RPMProxyStatus summarizes the optional OSCAR RPM Edge Proxy sidecar.
type RPMProxyStatus struct {
	Configured    bool           `json:"configured"`
	ConfigPath    string         `json:"configPath,omitempty"`
	ComposePS     string         `json:"composePs,omitempty"`
	LiveStatusURL string         `json:"liveStatusUrl,omitempty"`
	LiveTelemetry map[string]any `json:"liveTelemetry,omitempty"`
	RawOutput     string         `json:"rawOutput,omitempty"`
}

// StatusReport summarizes the full read-only OSCAR deployment status matching
// oscar-setup.{sh,ps1} status (non-root, exit 0 even when all containers are stopped).
type StatusReport struct {
	ReleaseDir     string               `json:"releaseDir"`
	Backend        string               `json:"backend"`
	Configured     bool                 `json:"configured"`
	ComposePS      string               `json:"composePs"`
	OscarURL       string               `json:"oscarUrl,omitempty"`
	RemoteAccess   *remoteaccess.Status `json:"remoteAccess,omitempty"`
	RemoteAccessTx string               `json:"-"`
	RPMProxy       *RPMProxyStatus      `json:"rpmProxy,omitempty"`
	UPS            *ups.StatusSnapshot  `json:"ups,omitempty"`
	UPSText        string               `json:"-"`
}

// Status inspects container and companion subsystem state without requiring root/Administrator
// privileges and always returning nil error when containers are cleanly stopped.
func (m *Manager) Status(ctx context.Context) (StatusReport, error) {
	if err := m.AssertSupportedHost(); err != nil {
		return StatusReport{}, err
	}
	if err := m.AssertDeploymentPathsSafe(); err != nil {
		return StatusReport{}, err
	}
	if !m.IsConfigured() {
		return StatusReport{}, errors.New("OSCAR is not initialized in this directory. Run 'sudo bash oscar.sh init' (Linux/macOS) or '.\\oscar.bat init' (Windows) first.")
	}
	if err := m.assertDockerReady(ctx); err != nil {
		return StatusReport{}, err
	}

	psOut, stderr, err := m.Runner.Compose(ctx, nil, nil, "ps")
	if err != nil {
		return StatusReport{}, fmt.Errorf("docker compose ps failed: %w (%s)", err, strings.TrimSpace(stderr))
	}

	rep := StatusReport{
		ReleaseDir: m.Runner.ReleaseDir,
		Backend:    string(m.Runner.Backend),
		Configured: m.IsConfigured(),
		ComposePS:  strings.TrimRight(psOut, "\r\n"),
	}

	if !rep.Configured {
		return rep, nil
	}

	host := "oscar.local"
	port := "443"
	if ef, lerr := runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env")); lerr == nil {
		if h := strings.TrimSpace(ef.Get("OSCAR_HOSTNAME", "")); h != "" {
			host = h
		}
		if p := strings.TrimSpace(ef.Get("OSCAR_HTTPS_PORT", "")); p != "" {
			port = p
		}
	}
	// PR #288 (3f8417c): canonical OSCAR URL uses /admin/
	rep.OscarURL = fmt.Sprintf("https://%s:%s/admin/", host, port)

	// Best-effort companion probes (never fail `status` exit code; honor test-mode guards)
	if !isTestModeSuppressed("OSCAR_REMOTE_ACCESS_TEST_ALLOW") {
		raMgr := remoteaccess.NewManager(m.Runner.ReleaseDir, m.Runner)
		if st, rerr := raMgr.GetStatus(ctx); rerr == nil {
			stCopy := st
			rep.RemoteAccess = &stCopy
			rep.RemoteAccessTx = strings.TrimRight(remoteaccess.FormatStatus(st), "\r\n")
		}
	}

	if !isTestModeSuppressed("OSCAR_RPM_PROXY_TEST_ALLOW") {
		rpmSt := m.readRPMProxyStatus(ctx)
		rep.RPMProxy = &rpmSt
	}

	if !isTestModeSuppressed("OSCAR_UPS_TEST_ALLOW") {
		upsMgr := ups.NewManager(m.Runner.ReleaseDir, m.Runner)
		cfg, _, _ := upsMgr.LoadConfig()
		snap := upsMgr.ReadStatus()
		rep.UPS = &snap
		rep.UPSText = strings.TrimRight(ups.FormatHumanStatus(snap, cfg), "\r\n")
	}

	return rep, nil
}

// FormatStatusReport formats StatusReport matching oscar-setup.{sh,ps1} status stdout.
func FormatStatusReport(rep StatusReport) string {
	var b strings.Builder
	if rep.ComposePS != "" {
		b.WriteString(rep.ComposePS)
		b.WriteByte('\n')
	}
	if !rep.Configured {
		return b.String()
	}
	fmt.Fprintf(&b, "OSCAR URL: %s\n", rep.OscarURL)
	if rep.RemoteAccessTx != "" {
		b.WriteString(rep.RemoteAccessTx)
		b.WriteByte('\n')
	}
	if rep.RPMProxy != nil && rep.RPMProxy.RawOutput != "" {
		b.WriteString(rep.RPMProxy.RawOutput)
		b.WriteByte('\n')
	}
	if rep.UPSText != "" {
		b.WriteString(rep.UPSText)
		b.WriteByte('\n')
	}
	return b.String()
}

const defaultRPMProxyStatusPort = 9090

func resolveRPMProxyDir(releaseDir string) string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_RPM_PROXY_STATE_DIR")); env != "" {
		return env
	}
	storageRoot := runtime.ResolveStorageRoot(releaseDir)
	return filepath.Join(storageRoot, "rpm-proxy")
}

func parseRPMProxyListenEndpoint(raw string) (string, int, bool) {
	st := strings.TrimSpace(raw)
	if st == "" {
		return "", 0, false
	}
	host, portStr, err := net.SplitHostPort(st)
	if err != nil {
		idx := strings.LastIndex(st, ":")
		if idx <= 0 || idx == len(st)-1 {
			return "", 0, false
		}
		host = st[:idx]
		portStr = st[idx+1:]
	}
	port, perr := strconv.Atoi(strings.TrimSpace(portStr))
	if perr != nil || port <= 0 || port > 65535 {
		return "", 0, false
	}
	host = strings.Trim(strings.TrimSpace(host), "[]")
	if host == "" || host == "0.0.0.0" || host == "::" {
		host = "127.0.0.1"
	}
	return host, port, true
}

func resolveRPMProxyStatusEndpoint(rpmDir string) (string, int) {
	checkHost := "127.0.0.1"
	statusPort := defaultRPMProxyStatusPort

	// 1. Authoritative source: config.json status_listen (matching oscar-rpm-proxy.{sh,ps1}).
	if cfgRaw, err := runtime.ReadRegularFileBounded(filepath.Join(rpmDir, "config.json"), 256*1024); err == nil {
		var doc struct {
			StatusListen string `json:"status_listen"`
		}
		if json.Unmarshal(cfgRaw, &doc) == nil {
			if h, p, ok := parseRPMProxyListenEndpoint(doc.StatusListen); ok {
				return h, p
			}
		}
	}

	// 2. Fallback: rpm-proxy.env (RPM_PROXY_STATUS_HOST preferred, RPM_PROXY_STATUS_BIND legacy alias).
	if envRaw, rerr := runtime.ReadRegularFileBounded(filepath.Join(rpmDir, "rpm-proxy.env"), 64*1024); rerr == nil {
		statusHostSet := false
		for _, ln := range strings.Split(strings.ReplaceAll(string(envRaw), "\r\n", "\n"), "\n") {
			k, v, ok := strings.Cut(strings.TrimSpace(ln), "=")
			if !ok {
				continue
			}
			key := strings.TrimSpace(k)
			v = strings.Trim(strings.TrimSpace(v), `"'`)
			switch key {
			case "RPM_PROXY_STATUS_HOST":
				if v != "" {
					hv := strings.Trim(v, "[]")
					if hv == "0.0.0.0" || hv == "::" {
						checkHost = "127.0.0.1"
					} else {
						checkHost = hv
					}
					statusHostSet = true
				}
			case "RPM_PROXY_STATUS_BIND":
				if !statusHostSet && v != "" {
					hv := strings.Trim(v, "[]")
					if hv != "0.0.0.0" && hv != "::" {
						checkHost = hv
					}
				}
			case "RPM_PROXY_STATUS_PORT":
				if n, nerr := strconv.Atoi(v); nerr == nil && n > 0 && n <= 65535 {
					statusPort = n
				}
			}
		}
	}
	return checkHost, statusPort
}

func buildRPMProxyComposeEnv(runner *runtime.Runner, cfgPath, checkHost string, statusPort int) map[string]string {
	cfgForCompose := cfgPath
	if runner != nil && runner.Backend == runtime.BackendWSLDistro {
		cfgForCompose = runtime.WindowsToWSLPath(cfgPath)
	}
	composeCheckHost := checkHost
	if strings.Contains(composeCheckHost, ":") && !strings.HasPrefix(composeCheckHost, "[") {
		composeCheckHost = "[" + composeCheckHost + "]"
	}
	env := map[string]string{
		"OSCAR_RPM_PROXY_CONFIG_FILE":       cfgForCompose,
		"OSCAR_RPM_PROXY_STATUS_CHECK_HOST": composeCheckHost,
		"OSCAR_RPM_PROXY_STATUS_PORT":       strconv.Itoa(statusPort),
	}
	if runner != nil && runner.ReleaseDir != "" {
		if ef, err := runtime.LoadEnvFile(filepath.Join(runner.ReleaseDir, ".env")); err == nil {
			if v := strings.TrimSpace(ef.Get("OSCAR_VERSION", "")); v != "" {
				env["OSCAR_VERSION"] = v
			}
			if tz := strings.TrimSpace(ef.Get("OSCAR_TIMEZONE", "")); tz != "" {
				env["OSCAR_TIMEZONE"] = tz
			}
		}
	}
	return env
}

func (m *Manager) readRPMProxyStatus(ctx context.Context) RPMProxyStatus {
	rpmDir := resolveRPMProxyDir(m.Runner.ReleaseDir)
	cfgPath := filepath.Join(rpmDir, "config.json")
	if runtime.CheckPathIsSafeFile(cfgPath) != nil {
		return RPMProxyStatus{
			Configured: false,
			RawOutput:  "RPM Edge Proxy: disabled (not configured)",
		}
	}
	fi, err := os.Lstat(cfgPath)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 {
		return RPMProxyStatus{
			Configured: false,
			RawOutput:  "RPM Edge Proxy: disabled (not configured)",
		}
	}

	st := RPMProxyStatus{
		Configured: true,
		ConfigPath: cfgPath,
	}

	var lines []string
	lines = append(lines, "OSCAR RPM Edge Proxy Status")
	lines = append(lines, "===========================")
	lines = append(lines, fmt.Sprintf("Config: %s", cfgPath))

	checkHost, statusPort := resolveRPMProxyStatusEndpoint(rpmDir)
	rpmComposeEnv := buildRPMProxyComposeEnv(m.Runner, cfgPath, checkHost, statusPort)

	composeFile := filepath.Join(m.Runner.ReleaseDir, "compose.rpm-proxy.yaml")
	if cfi, cerr := os.Lstat(composeFile); cerr == nil && cfi.Mode().IsRegular() {
		pctx, cancel := context.WithTimeout(ctx, 8*time.Second)
		psOut, _, perr := m.Runner.RunDockerWithEnv(
			pctx, rpmComposeEnv, nil,
			"compose", "--project-name", "oscar-rpm-proxy", "--file", composeFile, "ps",
		)
		cancel()
		if perr == nil && strings.TrimSpace(psOut) != "" {
			st.ComposePS = strings.TrimRight(psOut, "\r\n")
			lines = append(lines, st.ComposePS)
		}
	}

	st.LiveStatusURL = fmt.Sprintf("http://%s/status", net.JoinHostPort(checkHost, strconv.Itoa(statusPort)))
	hctx, hcancel := context.WithTimeout(ctx, 2*time.Second)
	defer hcancel()
	if req, rerr := http.NewRequestWithContext(hctx, http.MethodGet, st.LiveStatusURL, nil); rerr == nil {
		client := &http.Client{Timeout: 2 * time.Second}
		if resp, herr := client.Do(req); herr == nil {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 256*1024))
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK && len(body) > 0 {
				var parsed map[string]any
				if jerr := json.Unmarshal(body, &parsed); jerr == nil {
					st.LiveTelemetry = parsed
				}
				lines = append(lines, strings.TrimSpace(string(body)))
			}
		}
	}

	st.RawOutput = strings.Join(lines, "\n")
	return st
}
