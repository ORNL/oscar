package hostadmin

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
	"unicode/utf8"
)

var (
	redactPrivateKeyBlockRe = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----`)
	redactPrivateKeyOpenRe  = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*$`)
	redactBearerRe          = regexp.MustCompile(`(?i)(\bAuthorization\s*:\s*Bearer\s+|\bBearer\s+)[^\s"',;\]})]+`)
	redactBasicRe           = regexp.MustCompile(`(?i)(\bAuthorization\s*:\s*Basic\s+|\bBasic\s+)[A-Za-z0-9+/=._:-]+`)
	redactKVRe              = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|auth[_-]?key|pre[_-]?auth[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|private[_-]?key|pgpassword|cookie|set-cookie)\b(\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s,;&"'\r\n\]})]+)`)
	redactURLCredRe         = regexp.MustCompile(`(?i)((?:https?|rtsp|postgres(?:ql)?)://[^/\s:@]+:)([^@\s/]+)(@)`)
	redactTSKeyRe           = regexp.MustCompile(`\b(?:tskey|hskey)-[A-Za-z0-9_-]{8,}\b`)

	hostCheckLineRe   = regexp.MustCompile(`^\s*(?:\[\s*(PASS|WARN|FAIL)\s*\]|(PASS|WARN|FAIL)\s*[:|-]?)\s+(.+?)\s*$`)
	holdCreatedUUIDRe = regexp.MustCompile(`Retention hold created:\s*([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})`)
)

// RedactOutput applies all 7 production secret-redaction rules plus literal extraSecrets
// scrubbing and enforces the 128 KiB UTF-8-safe output cap (matching oscar-host-admin.sh:489-520
// and oscar-host-admin.ps1:501-544).
func RedactOutput(text string, extraSecrets ...string) string {
	if text == "" {
		return ""
	}
	out := strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n")
	for _, sec := range extraSecrets {
		if len(sec) >= 4 {
			out = strings.ReplaceAll(out, sec, "[REDACTED_SECRET]")
		}
	}
	out = redactPrivateKeyBlockRe.ReplaceAllString(out, "[REDACTED PRIVATE KEY]")
	out = redactPrivateKeyOpenRe.ReplaceAllString(out, "[REDACTED PRIVATE KEY]")
	out = redactBearerRe.ReplaceAllString(out, "${1}[REDACTED]")
	out = redactBasicRe.ReplaceAllString(out, "${1}[REDACTED]")
	out = redactKVRe.ReplaceAllString(out, "${1}${2}[REDACTED]")
	out = redactURLCredRe.ReplaceAllString(out, "${1}[REDACTED]${3}")
	out = redactTSKeyRe.ReplaceAllString(out, "[REDACTED_KEY]")
	return CapUTF8Bytes(out, MaxOutputBytes)
}

// CapUTF8Bytes truncates text cleanly on a valid UTF-8 rune boundary to at most maxBytes.
// When maxBytes >= MaxOutputBytes, appends "\n...[truncated to 128 KiB]" on truncation.
func CapUTF8Bytes(text string, maxBytes int) string {
	if len(text) <= maxBytes {
		return text
	}
	suffix := "\n...[truncated to 128 KiB]"
	if maxBytes < MaxOutputBytes {
		suffix = ""
	}
	if len(suffix) >= maxBytes {
		return suffix[:maxBytes]
	}
	budget := maxBytes - len(suffix)
	b := []byte(text[:budget])
	for len(b) > 0 && !utf8.Valid(b) {
		b = b[:len(b)-1]
	}
	return string(b) + suffix
}

// SummarizeResult builds a <= 300-byte summary matching summarize_result in oscar-host-admin.sh:523-536.
func SummarizeResult(action, state string, exitCode int, redacted, fallback string) string {
	if strings.TrimSpace(fallback) != "" {
		clean := strings.TrimSpace(strings.ReplaceAll(fallback, "\n", " "))
		return CapUTF8Bytes(clean, MaxSummaryBytes)
	}
	var lines []string
	for _, ln := range strings.Split(redacted, "\n") {
		if t := strings.TrimSpace(ln); t != "" {
			lines = append(lines, t)
		}
	}
	if state == StateSucceeded {
		if len(lines) > 0 {
			return CapUTF8Bytes(lines[len(lines)-1], MaxSummaryBytes)
		}
		return fmt.Sprintf("Action '%s' completed successfully.", action)
	}
	if len(lines) > 0 {
		for i := len(lines) - 1; i >= 0; i-- {
			upper := strings.ToUpper(lines[i])
			if strings.Contains(upper, "ERROR") || strings.Contains(upper, "FAIL") {
				return CapUTF8Bytes(lines[i], MaxSummaryBytes)
			}
		}
		return CapUTF8Bytes(lines[len(lines)-1], MaxSummaryBytes)
	}
	return fmt.Sprintf("Action '%s' failed with exit code %d.", action, exitCode)
}

// EnrichResultData extracts structured Viewer card data from redacted output,
// matching enrich_result_data (oscar-host-admin.sh:1308-1330 & .ps1:1464-1503).
func EnrichResultData(action string, meta map[string]any, redacted string) map[string]any {
	data := make(map[string]any, len(meta)+4)
	for k, v := range meta {
		data[k] = v
	}
	switch action {
	case "host-check":
		checks := make([]map[string]string, 0)
		passCount, warnCount, failCount := 0, 0, 0
		for _, line := range strings.Split(redacted, "\n") {
			m := hostCheckLineRe.FindStringSubmatch(line)
			if len(m) < 4 {
				continue
			}
			st := m[1]
			if st == "" {
				st = m[2]
			}
			msg := strings.TrimSpace(m[3])
			checks = append(checks, map[string]string{"status": st, "message": msg})
			switch st {
			case "PASS":
				passCount++
			case "WARN":
				warnCount++
			case "FAIL":
				failCount++
			}
		}
		data["checks"] = checks
		data["passCount"] = passCount
		data["warnCount"] = warnCount
		data["failCount"] = failCount
	case "container-logs":
		if redacted == "" {
			data["lineCount"] = 0
		} else {
			data["lineCount"] = len(strings.Split(strings.TrimRight(redacted, "\n"), "\n"))
		}
	case "archive-hold-create":
		if m := holdCreatedUUIDRe.FindStringSubmatch(redacted); len(m) == 2 {
			data["holdId"] = m[1]
		}
	case "ups-status", "host-health-refresh", "os-patch-check", "os-patch-apply", "os-patch-export-manifest", "wsl-vhdx-compact":
		if parsed := extractTrailingJSONObject(redacted); parsed != nil {
			for k, v := range parsed {
				data[k] = v
			}
		}
	}
	return data
}

func extractTrailingJSONObject(text string) map[string]any {
	stripped := strings.TrimSpace(text)
	if stripped == "" {
		return nil
	}
	candidate := stripped
	if idx := strings.LastIndex(stripped, "\n{"); idx >= 0 {
		candidate = stripped[idx+1:]
	}
	if !strings.HasPrefix(candidate, "{") || !strings.HasSuffix(candidate, "}") {
		return nil
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(candidate), &obj); err != nil {
		return nil
	}
	return obj
}
