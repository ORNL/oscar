package lifecycle

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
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

func (m *Manager) readRPMProxyStatus(ctx context.Context) RPMProxyStatus {
	storageRoot := runtime.ResolveStorageRoot(m.Runner.ReleaseDir)
	rpmDir := filepath.Join(storageRoot, "rpm-proxy")
	cfgPath := filepath.Join(rpmDir, "config.json")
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

	composeFile := filepath.Join(m.Runner.ReleaseDir, "compose.rpm-proxy.yaml")
	if cfi, cerr := os.Lstat(composeFile); cerr == nil && cfi.Mode().IsRegular() {
		pctx, cancel := context.WithTimeout(ctx, 8*time.Second)
		psOut, _, perr := m.Runner.RunDocker(
			pctx, nil,
			"compose", "--project-name", "oscar-rpm-proxy", "--file", composeFile, "ps",
		)
		cancel()
		if perr == nil && strings.TrimSpace(psOut) != "" {
			st.ComposePS = strings.TrimRight(psOut, "\r\n")
			lines = append(lines, st.ComposePS)
		}
	}

	checkHost := "127.0.0.1"
	statusPort := 19100
	if envRaw, rerr := runtime.ReadRegularFileBounded(filepath.Join(rpmDir, "rpm-proxy.env"), 32768); rerr == nil {
		for _, ln := range strings.Split(strings.ReplaceAll(string(envRaw), "\r\n", "\n"), "\n") {
			k, v, ok := strings.Cut(strings.TrimSpace(ln), "=")
			if !ok {
				continue
			}
			v = strings.Trim(strings.TrimSpace(v), `"'`)
			switch strings.TrimSpace(k) {
			case "RPM_PROXY_STATUS_BIND":
				if v != "" && v != "0.0.0.0" && v != "::" {
					checkHost = v
				}
			case "RPM_PROXY_STATUS_PORT":
				if n, nerr := strconv.Atoi(v); nerr == nil && n > 0 && n <= 65535 {
					statusPort = n
				}
			}
		}
	}
	st.LiveStatusURL = fmt.Sprintf("http://%s:%d/status", checkHost, statusPort)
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
