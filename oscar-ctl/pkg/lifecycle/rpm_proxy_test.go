package lifecycle

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestResolveRPMProxyStatusEndpointPrecedenceAndDefaults(t *testing.T) {
	// 1. Default port is 9090 (NOT 19100)
	dirDefault := t.TempDir()
	_ = os.WriteFile(filepath.Join(dirDefault, "config.json"), []byte(`{"services":[]}`), 0o600)
	h, p := resolveRPMProxyStatusEndpoint(dirDefault)
	if h != "127.0.0.1" || p != 9090 {
		t.Fatalf("expected default 127.0.0.1:9090, got %s:%d", h, p)
	}

	// 2. config.json status_listen is authoritative over rpm-proxy.env (and wildcards map to 127.0.0.1)
	dirCfg := t.TempDir()
	_ = os.WriteFile(filepath.Join(dirCfg, "config.json"), []byte(`{"status_listen":"0.0.0.0:9191"}`), 0o600)
	_ = os.WriteFile(filepath.Join(dirCfg, "rpm-proxy.env"), []byte("RPM_PROXY_STATUS_HOST=192.0.2.5\nRPM_PROXY_STATUS_PORT=9292\n"), 0o600)
	h, p = resolveRPMProxyStatusEndpoint(dirCfg)
	if h != "127.0.0.1" || p != 9191 {
		t.Fatalf("expected config.json status_listen 127.0.0.1:9191, got %s:%d", h, p)
	}

	// 3. Explicit custom IP in config.json status_listen preserved
	dirCustomIP := t.TempDir()
	_ = os.WriteFile(filepath.Join(dirCustomIP, "config.json"), []byte(`{"status_listen":"127.0.0.2:9393"}`), 0o600)
	h, p = resolveRPMProxyStatusEndpoint(dirCustomIP)
	if h != "127.0.0.2" || p != 9393 {
		t.Fatalf("expected 127.0.0.2:9393, got %s:%d", h, p)
	}

	// 4. Fallback to rpm-proxy.env RPM_PROXY_STATUS_HOST (written by oscar-rpm-proxy.sh:470) over legacy RPM_PROXY_STATUS_BIND
	dirEnv := t.TempDir()
	_ = os.WriteFile(filepath.Join(dirEnv, "config.json"), []byte(`{}`), 0o600)
	_ = os.WriteFile(filepath.Join(dirEnv, "rpm-proxy.env"), []byte("RPM_PROXY_STATUS_BIND=192.0.2.99\nRPM_PROXY_STATUS_HOST=127.0.0.3\nRPM_PROXY_STATUS_PORT=9494\n"), 0o600)
	h, p = resolveRPMProxyStatusEndpoint(dirEnv)
	if h != "127.0.0.3" || p != 9494 {
		t.Fatalf("expected RPM_PROXY_STATUS_HOST 127.0.0.3:9494, got %s:%d", h, p)
	}

	// 5. Legacy RPM_PROXY_STATUS_BIND still works when RPM_PROXY_STATUS_HOST is absent
	dirLegacy := t.TempDir()
	_ = os.WriteFile(filepath.Join(dirLegacy, "config.json"), []byte(`{}`), 0o600)
	_ = os.WriteFile(filepath.Join(dirLegacy, "rpm-proxy.env"), []byte("RPM_PROXY_STATUS_BIND=127.0.0.4\n"), 0o600)
	h, p = resolveRPMProxyStatusEndpoint(dirLegacy)
	if h != "127.0.0.4" || p != 9090 {
		t.Fatalf("expected legacy RPM_PROXY_STATUS_BIND 127.0.0.4:9090, got %s:%d", h, p)
	}
}

func TestRPMProxyStatusAndSupportBundleWithStateDirOverrideAndWSLPathTranslation(t *testing.T) {
	// Live mock RPM Edge Proxy HTTP server serving /status and /metrics
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/status":
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"status":"ok","connected_lanes":2,"configured_lanes":2}`)
		case "/metrics":
			w.Header().Set("Content-Type", "text/plain; version=0.0.4")
			_, _ = io.WriteString(w, "oscar_rpm_proxy_connected_lanes 2\n")
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	parsedURL, err := url.Parse(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	srvHost := parsedURL.Hostname()
	srvPort, err := strconv.Atoi(parsedURL.Port())
	if err != nil {
		t.Fatal(err)
	}

	relDir := t.TempDir()
	stateDir := t.TempDir()
	t.Setenv("OSCAR_RPM_PROXY_STATE_DIR", stateDir)

	cfgPath := filepath.Join(stateDir, "config.json")
	cfgPayload, _ := json.Marshal(map[string]any{
		"status_listen": fmt.Sprintf("%s:%d", srvHost, srvPort),
		"services":      []any{},
	})
	if err := os.WriteFile(cfgPath, cfgPayload, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(stateDir, "rpm-proxy.env"), []byte("RPM_PROXY_ENABLED=true\nRPM_PROXY_STATUS_HOST="+srvHost+"\nRPM_PROXY_STATUS_PORT="+strconv.Itoa(srvPort)+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(relDir, "compose.rpm-proxy.yaml"), []byte("name: oscar-rpm-proxy\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	var seenEnv []string
	var seenArgs []string
	runner := &runtime.Runner{
		ReleaseDir:  relDir,
		Backend:     runtime.BackendNativeDocker,
		ProjectName: "oscar",
		ExecEnvOverride: func(_ context.Context, name string, args []string, _ io.Reader, env []string) (string, string, int, error) {
			seenArgs = append([]string{name}, args...)
			seenEnv = append([]string(nil), env...)
			if len(args) > 0 && args[len(args)-1] == "ps" {
				return "NAME  STATUS\noscar-rpm-proxy-1  Up 10m (healthy)\n", "", 0, nil
			}
			return "2026-12-22 rpm-proxy started cleanly\n", "", 0, nil
		},
	}
	mgr := &Manager{Runner: runner}

	// 1. Verify readRPMProxyStatus honors OSCAR_RPM_PROXY_STATE_DIR, status_listen, and passes required Compose env
	st := mgr.readRPMProxyStatus(context.Background())
	if !st.Configured || st.ConfigPath != cfgPath {
		t.Fatalf("expected Configured=true with config=%s, got %+v", cfgPath, st)
	}
	if !strings.Contains(st.ComposePS, "oscar-rpm-proxy-1") {
		t.Fatalf("expected compose ps output, got %q", st.ComposePS)
	}
	if st.LiveTelemetry == nil || st.LiveTelemetry["status"] != "ok" {
		t.Fatalf("expected live /status telemetry from %s, got %+v", st.LiveStatusURL, st.LiveTelemetry)
	}
	envJoined := strings.Join(seenEnv, "\n")
	if !strings.Contains(envJoined, "OSCAR_RPM_PROXY_CONFIG_FILE="+cfgPath) {
		t.Fatalf("missing OSCAR_RPM_PROXY_CONFIG_FILE=%s in compose ps env", cfgPath)
	}
	if !strings.Contains(envJoined, fmt.Sprintf("OSCAR_RPM_PROXY_STATUS_PORT=%d", srvPort)) {
		t.Fatalf("missing OSCAR_RPM_PROXY_STATUS_PORT=%d in compose ps env", srvPort)
	}

	// 2. Verify collectRPMProxySupportFiles passes Compose env and writes rpm-proxy/metrics.prom (NOT metrics.txt)
	seenEnv = nil
	seenArgs = nil
	red := NewRedactor()
	entries := mgr.collectRPMProxySupportFiles(context.Background(), red, func(string, string) {})
	byName := make(map[string]string, len(entries))
	for _, e := range entries {
		byName[e.name] = string(e.data)
	}
	if _, hasOld := byName["rpm-proxy/metrics.txt"]; hasOld {
		t.Fatal("support bundle must emit rpm-proxy/metrics.prom, not legacy rpm-proxy/metrics.txt")
	}
	if !strings.Contains(byName["rpm-proxy/metrics.prom"], "oscar_rpm_proxy_connected_lanes 2") {
		t.Fatalf("expected rpm-proxy/metrics.prom content, got %q", byName["rpm-proxy/metrics.prom"])
	}
	if !strings.Contains(byName["rpm-proxy/status.json"], `"connected_lanes":2`) {
		t.Fatalf("expected rpm-proxy/status.json content, got %q", byName["rpm-proxy/status.json"])
	}
	if !strings.Contains(byName["rpm-proxy/rpm-proxy.log"], "rpm-proxy started cleanly") {
		t.Fatalf("expected rpm-proxy/rpm-proxy.log content, got %q", byName["rpm-proxy/rpm-proxy.log"])
	}
	logEnvJoined := strings.Join(seenEnv, "\n")
	if !strings.Contains(logEnvJoined, "OSCAR_RPM_PROXY_CONFIG_FILE="+cfgPath) {
		t.Fatalf("missing OSCAR_RPM_PROXY_CONFIG_FILE in compose logs env (args=%v)", seenArgs)
	}

	// 3. Verify buildRPMProxyComposeEnv translates Windows paths (including spaces) for BackendWSLDistro
	//    and brackets IPv6 literals for compose.rpm-proxy.yaml's healthcheck URL.
	wslRunner := &runtime.Runner{ReleaseDir: relDir, Backend: runtime.BackendWSLDistro, WSLDistro: "OSCAR-Linux"}
	wslEnv := buildRPMProxyComposeEnv(wslRunner, `C:\Program Files\OSCAR\oscar-storage\rpm-proxy\config.json`, "::1", 9090)
	if got := wslEnv["OSCAR_RPM_PROXY_CONFIG_FILE"]; got != "/mnt/c/Program Files/OSCAR/oscar-storage/rpm-proxy/config.json" {
		t.Fatalf("expected WSL-translated OSCAR_RPM_PROXY_CONFIG_FILE with spaces preserved, got %q", got)
	}
	if got := wslEnv["OSCAR_RPM_PROXY_STATUS_CHECK_HOST"]; got != "[::1]" {
		t.Fatalf("expected bracketed IPv6 OSCAR_RPM_PROXY_STATUS_CHECK_HOST=[::1], got %q", got)
	}
	if got := wslEnv["OSCAR_RPM_PROXY_STATUS_PORT"]; got != "9090" {
		t.Fatalf("expected OSCAR_RPM_PROXY_STATUS_PORT=9090, got %q", got)
	}

	// 4. Verify inherited COMPOSE_PROFILES / OSCAR_RPM_PROXY_CONFIG_FILE shell hijack vars are stripped on compose calls
	t.Setenv("COMPOSE_PROFILES", "hijack-profile")
	t.Setenv("COMPOSE_FILE", "/tmp/hijack.yaml")
	t.Setenv("OSCAR_RPM_PROXY_CONFIG_FILE", "/tmp/hijack-config.json")
	seenEnv = nil
	_ = mgr.readRPMProxyStatus(context.Background())
	for _, kv := range seenEnv {
		if strings.HasPrefix(kv, "COMPOSE_PROFILES=") || strings.HasPrefix(kv, "COMPOSE_FILE=") {
			t.Fatalf("inherited compose hijack env leaked into rpm-proxy compose ps: %q", kv)
		}
		if kv == "OSCAR_RPM_PROXY_CONFIG_FILE=/tmp/hijack-config.json" {
			t.Fatalf("inherited OSCAR_RPM_PROXY_CONFIG_FILE hijacked rpm-proxy compose ps: %q", kv)
		}
	}
	// Verify WSL RunDockerWithEnv passes translated config path with spaces as a single env argv element
	var wslGotBin string
	var wslGotArgs []string
	wslRunner.ExecEnvOverride = func(_ context.Context, name string, args []string, _ io.Reader, _ []string) (string, string, int, error) {
		wslGotBin = name
		wslGotArgs = append([]string(nil), args...)
		return "", "", 0, nil
	}
	_, _, _ = wslRunner.RunDockerWithEnv(context.Background(), wslEnv, nil, "compose", "--project-name", "oscar-rpm-proxy", "--file", `C:\Program Files\OSCAR\compose.rpm-proxy.yaml`, "ps")
	if wslGotBin != "wsl.exe" {
		t.Fatalf("expected wsl.exe for BackendWSLDistro, got %q", wslGotBin)
	}
	wantEnvArg := "OSCAR_RPM_PROXY_CONFIG_FILE=/mnt/c/Program Files/OSCAR/oscar-storage/rpm-proxy/config.json"
	wantFileArg := "/mnt/c/Program Files/OSCAR/compose.rpm-proxy.yaml"
	foundEnv, foundFile := false, false
	for _, a := range wslGotArgs {
		if a == wantEnvArg {
			foundEnv = true
		}
		if a == wantFileArg {
			foundFile = true
		}
	}
	if !foundEnv || !foundFile {
		t.Fatalf("expected WSL env (%v) and translated --file (%v) in argv: %v", foundEnv, foundFile, wslGotArgs)
	}
}
