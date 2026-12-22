package remoteaccess

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestValidatorsAndAuthKeySafety(t *testing.T) {
	if err := ValidateDomain("hub.example.org"); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"", "-bad.org", "bad host", "a;id"} {
		if err := ValidateDomain(bad); err == nil {
			t.Fatalf("expected invalid domain %q", bad)
		}
	}
	if err := ValidateServiceSlug("port-alpha-01"); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"", "UPPER", "-lead", "bad_slug"} {
		if err := ValidateServiceSlug(bad); err == nil {
			t.Fatalf("expected invalid slug %q", bad)
		}
	}
	if err := ValidateLoginURL("https://vpn.hub.example.org:8443/headscale"); err != nil {
		t.Fatal(err)
	}
	if err := ValidateLoginURL("ftp://evil.example"); err == nil {
		t.Fatal("expected non-http(s) login URL rejection")
	}
	if got, err := ValidateTail("150"); err != nil || got != "150" {
		t.Fatalf("unexpected tail: %q err=%v", got, err)
	}
	if got, err := ValidateTail("all"); err != nil || got != "all" {
		t.Fatalf("unexpected tail all: %q err=%v", got, err)
	}
	for _, bad := range []string{"-1", "--follow", "abc"} {
		if _, err := ValidateTail(bad); err == nil {
			t.Fatalf("expected tail rejection for %q", bad)
		}
	}

	tmp := t.TempDir()
	wsFile := filepath.Join(tmp, "ws.key")
	_ = os.WriteFile(wsFile, []byte("  \r\n\t \n"), 0o600)
	if _, err := ReadAndTrimAuthKey(wsFile); err == nil {
		t.Fatal("expected whitespace-only auth key to fail")
	}
	goodFile := filepath.Join(tmp, "good.key")
	_ = os.WriteFile(goodFile, []byte(" hskey-abc 123\r\n"), 0o600)
	got, err := ReadAndTrimAuthKey(goodFile)
	if err != nil || got != "hskey-abc123" {
		t.Fatalf("unexpected trimmed key: %q err=%v", got, err)
	}
	if runtime.GOOS != "windows" {
		sym := filepath.Join(tmp, "sym.key")
		_ = os.Symlink(goodFile, sym)
		if _, err := ReadAndTrimAuthKey(sym); err == nil {
			t.Fatal("expected symlink auth key file rejection")
		}
	}
}

func TestEnableRotateDisableStatusLogsSyncStopParity(t *testing.T) {
	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "oscar-4.6.0")
	storageRoot := filepath.Join(tmp, "oscar-storage")
	_ = os.MkdirAll(relDir, 0o755)
	_ = os.MkdirAll(filepath.Join(storageRoot, "archive"), 0o755)
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte("OSCAR_VERSION=4.6.0\nOSCAR_TIMEZONE=UTC\nOSCAR_ARCHIVE_DIR="+filepath.Join(storageRoot, "archive")+"\n"), 0o600)
	_ = os.WriteFile(filepath.Join(relDir, "compose.yaml"), []byte("services: {}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(relDir, "compose.tunnel.yaml"), []byte("services: {}\n"), 0o644)

	r, err := oscarRt.NewRunner(relDir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	var calls []string
	imageExists := false
	failBuild := false
	tunnelRunning := false
	r.ExecOverride = func(_ context.Context, name string, args []string, stdin io.Reader) (string, string, int, error) {
		if stdin != nil {
			t.Fatalf("expected detached stdin for %s %v", name, args)
		}
		joined := name + " " + strings.Join(args, " ")
		calls = append(calls, joined)
		switch {
		case strings.Contains(joined, "image inspect oscar-tunnel:4.6.0"):
			if imageExists {
				return "sha256:abc", "", 0, nil
			}
			return "", "not found", 1, errors.New("exit 1")
		case strings.Contains(joined, " build "):
			if failBuild {
				return "", "network unreachable", 1, errors.New("exit 1")
			}
			imageExists = true
			return "built", "", 0, nil
		case strings.Contains(joined, "ps --quiet --filter label=com.docker.compose.project=oscar"):
			if tunnelRunning {
				return "tunnel-cid-1\n", "", 0, nil
			}
			return "", "", 0, nil
		case strings.Contains(joined, "ps --filter name=^/oscar-tunnel-1$"):
			if tunnelRunning {
				return "Tunnel Container:                    oscar-tunnel-1 (Up 2 minutes)\n", "", 0, nil
			}
			return "", "", 0, nil
		case strings.Contains(joined, "ps -q --filter name=^/oscar-tunnel-1$"):
			if tunnelRunning {
				return "tunnel-cid-1\n", "", 0, nil
			}
			return "", "", 0, nil
		case strings.Contains(joined, "tailscale --socket=/tmp/tunnel/tailscaled.sock status"):
			return "100.64.0.2  port-a  oscar  linux  -\n", "", 0, nil
		case strings.Contains(joined, "up --detach --force-recreate --no-build tunnel"):
			tunnelRunning = true
			return "", "", 0, nil
		case strings.Contains(joined, "logs --tail"):
			return "tunnel log line 1\n", "", 0, nil
		}
		return "", "", 0, nil
	}

	var outBuf, errBuf bytes.Buffer
	mgr := NewManager(relDir, r)
	mgr.Stdout = &outBuf
	mgr.Stderr = &errBuf
	mgr.SkipSandboxHook = true

	// 1. Unconfigured status
	st0, err := mgr.GetStatus(context.Background())
	if err != nil || st0.Configured || !strings.Contains(FormatStatus(st0), "disabled (not configured)") {
		t.Fatalf("unexpected unconfigured status: %+v err=%v", st0, err)
	}

	// 2. Enable with whitespace-only key MUST NOT wipe pre-existing state (fdc42a1)
	stateNode := filepath.Join(storageRoot, "remote-access", "state", "tailscaled.state")
	_ = os.MkdirAll(filepath.Dir(stateNode), 0o700)
	_ = os.WriteFile(stateNode, []byte("precious-state"), 0o600)
	wsKey := filepath.Join(tmp, "ws.key")
	_ = os.WriteFile(wsKey, []byte("   \n"), 0o600)
	if _, err := mgr.Enable(context.Background(), EnableOptions{Domain: "hub.example.org", Service: "port-a", AuthKeyFile: wsKey}); err == nil {
		t.Fatal("expected Enable to fail on whitespace-only key")
	}
	if _, err := os.Stat(stateNode); err != nil {
		t.Fatal("fdc42a1 VIOLATION: whitespace-only key wiped existing tailscaled.state on enable!")
	}

	// 3. Valid Enable writes 6-key tunnel.env, 0400 key, builds image, brings up tunnel
	key1 := filepath.Join(tmp, "k1.key")
	_ = os.WriteFile(key1, []byte("hskey-secret-1\n"), 0o600)
	res, err := mgr.Enable(context.Background(), EnableOptions{Domain: "hub.example.org", Service: "port-a", AuthKeyFile: key1})
	if err != nil {
		t.Fatalf("Enable failed: %v", err)
	}
	if res.PublicServiceURL != "https://port-a.hub.example.org" || res.SandboxURL != "https://port-a-sandbox.hub.example.org" {
		t.Fatalf("unexpected enable result: %+v", res)
	}
	if _, err := os.Stat(stateNode); !os.IsNotExist(err) {
		t.Fatal("expected old tailscaled.state to be wiped on valid enable")
	}
	if runtime.GOOS != "windows" {
		fiKey, _ := os.Stat(filepath.Join(storageRoot, "remote-access", "tunnel-auth-key.txt"))
		if fiKey.Mode().Perm() != 0o400 {
			t.Fatalf("expected 0400 on tunnel-auth-key.txt, got %o", fiKey.Mode().Perm())
		}
		fiCfg, _ := os.Stat(mgr.ConfigPath())
		if fiCfg.Mode().Perm() != 0o600 {
			t.Fatalf("expected 0600 on tunnel.env, got %o", fiCfg.Mode().Perm())
		}
	}

	// 4. RotateKey with whitespace-only key MUST NOT wipe enrolled state (fdc42a1)
	_ = os.WriteFile(stateNode, []byte("enrolled-state"), 0o600)
	if err := mgr.RotateKey(context.Background(), wsKey); err == nil {
		t.Fatal("expected RotateKey to fail on whitespace-only key")
	}
	if _, err := os.Stat(stateNode); err != nil {
		t.Fatal("fdc42a1 VIOLATION: RotateKey wiped enrolled state before validating replacement key!")
	}

	// 5. Valid RotateKey writes new key and recreates tunnel
	key2 := filepath.Join(tmp, "k2.key")
	_ = os.WriteFile(key2, []byte("hskey-secret-2\n"), 0o600)
	if err := mgr.RotateKey(context.Background(), key2); err != nil {
		t.Fatalf("RotateKey failed: %v", err)
	}
	rawKey, _ := os.ReadFile(filepath.Join(storageRoot, "remote-access", "tunnel-auth-key.txt"))
	if string(rawKey) != "hskey-secret-2" {
		t.Fatalf("unexpected rotated key content: %q", string(rawKey))
	}

	// 6. Status returns live container + mesh status
	st, err := mgr.GetStatus(context.Background())
	if err != nil || !st.Enabled || !st.ContainerRunning || !strings.Contains(st.WireGuardMeshState, "100.64.0.2") {
		t.Fatalf("unexpected active status: %+v err=%v", st, err)
	}
	formatted := FormatStatus(st)
	for _, want := range []string{
		"Remote Access (Headscale/WireGuard): true",
		"Control Plane URL:                   https://vpn.hub.example.org",
		"Public Service URL:                  https://port-a.hub.example.org",
		"Sandbox Service URL:                 https://port-a-sandbox.hub.example.org",
		"WireGuard Mesh Status:",
	} {
		if !strings.Contains(formatted, want) {
			t.Fatalf("FormatStatus missing %q:\n%s", want, formatted)
		}
	}

	// 7. Logs streams output
	var logOut bytes.Buffer
	if err := mgr.Logs(context.Background(), LogsOptions{Tail: "50", Follow: false}, &logOut, io.Discard); err != nil {
		t.Fatalf("Logs failed: %v", err)
	}
	if !strings.Contains(logOut.String(), "tunnel log line 1") {
		t.Fatalf("unexpected logs output: %q", logOut.String())
	}

	// 8. Offline Sync with failed rebuild & no preloaded image warns and exits cleanly (exit 0)
	imageExists = false
	failBuild = true
	errBuf.Reset()
	if err := mgr.Sync(context.Background(), true); err != nil {
		t.Fatalf("offline Sync should warn and return nil, got: %v", err)
	}
	if !strings.Contains(errBuf.String(), "Skipping optional remote-access tunnel rebuild on offline host") {
		t.Fatalf("expected offline sync warning on stderr, got: %q", errBuf.String())
	}

	// 9. PR #244 label-based StopIfEnabled stops tunnel even without tunnel.env
	calls = nil
	if err := mgr.StopIfEnabled(context.Background()); err != nil {
		t.Fatal(err)
	}
	joinedCalls := strings.Join(calls, "\n")
	if !strings.Contains(joinedCalls, "docker stop tunnel-cid-1") {
		t.Fatalf("expected label-based docker stop tunnel-cid-1, got:\n%s", joinedCalls)
	}

	// 10. Disable with --purge-state sets TUNNEL_ENABLED=false and removes key + state
	if err := mgr.Disable(context.Background(), true); err != nil {
		t.Fatalf("Disable failed: %v", err)
	}
	cfgAfter, exists, err := mgr.LoadConfig()
	if err != nil || !exists || cfgAfter.Enabled {
		t.Fatalf("expected TUNNEL_ENABLED=false after Disable, got %+v exists=%v err=%v", cfgAfter, exists, err)
	}
	if _, err := os.Stat(filepath.Join(storageRoot, "remote-access", "tunnel-auth-key.txt")); !os.IsNotExist(err) {
		t.Fatal("expected tunnel-auth-key.txt removed on --purge-state")
	}
	if _, err := os.Stat(filepath.Join(storageRoot, "remote-access", "state")); !os.IsNotExist(err) {
		t.Fatal("expected state/ removed on --purge-state")
	}

	// 11. Test-mode suppression prevents Docker calls
	t.Setenv("OSCAR_STORAGE_TEST_MODE", "1")
	t.Setenv("OSCAR_REMOTE_ACCESS_TEST_ALLOW", "0")
	calls = nil
	if err := mgr.StopIfEnabled(context.Background()); err != nil || len(calls) != 0 {
		t.Fatalf("OSCAR_STORAGE_TEST_MODE=1 must suppress StopIfEnabled docker calls: calls=%v err=%v", calls, err)
	}
}

func TestWindowsDockerDesktopAnonConfigRetry(t *testing.T) {
	relDir := t.TempDir()
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte("OSCAR_VERSION=4.6.0\n"), 0o600)
	r, err := oscarRt.NewRunner(relDir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	sawAnonRetry := false
	r.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		if strings.Contains(joined, "image inspect") {
			return "", "missing", 1, errors.New("exit 1")
		}
		if strings.Contains(joined, "--config ") {
			sawAnonRetry = true
			return "built", "", 0, nil
		}
		return "", "desktop.exe credential helper error", 1, errors.New("exit 1")
	}
	mgr := NewManager(relDir, r)
	mgr.ForceWindowsDesktopRetryTest = true
	if err := mgr.EnsureTunnelImage(context.Background(), true); err != nil {
		t.Fatalf("expected anon-config retry to succeed, got: %v", err)
	}
	if !sawAnonRetry {
		t.Fatal("expected Windows Docker Desktop anon --config retry to execute")
	}
}

func TestGetStatusCapturesNonZeroTailscaleDiagnostics(t *testing.T) {
	relDir := t.TempDir()
	storageRoot := filepath.Join(t.TempDir(), "oscar-storage")
	_ = os.MkdirAll(filepath.Join(storageRoot, "remote-access"), 0o700)
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte("OSCAR_ARCHIVE_DIR="+filepath.Join(storageRoot, "archive")+"\n"), 0o600)
	_ = os.WriteFile(filepath.Join(storageRoot, "remote-access", "tunnel.env"), []byte(
		"TUNNEL_ENABLED=true\nTUNNEL_DOMAIN=hub.example.org\nTUNNEL_SERVICE=site-a\nTUNNEL_LOGIN_URL=https://vpn.hub.example.org\n",
	), 0o600)
	r, err := oscarRt.NewRunner(relDir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	r.ExecOverride = func(_ context.Context, _ string, args []string, _ io.Reader) (string, string, int, error) {
		joined := strings.Join(args, " ")
		if strings.Contains(joined, "ps --filter") {
			return "Tunnel Container:                    oscar-tunnel-1 (Up 2 hours (unhealthy))\n", "", 0, nil
		}
		if strings.Contains(joined, "ps -q") {
			return "abc123\n", "", 0, nil
		}
		if strings.Contains(joined, "tailscale") && strings.Contains(joined, "status") {
			return "# Health check:\n#     - You are logged out.\n", "unexpected state: NoState\n", 1, errors.New("exit 1")
		}
		return "", "", 0, nil
	}
	mgr := NewManager(relDir, r)
	st, err := mgr.GetStatus(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	formatted := FormatStatus(st)
	if !strings.Contains(formatted, "# Health check:") || !strings.Contains(formatted, "unexpected state: NoState") {
		t.Fatalf("expected non-zero tailscale diagnostics in FormatStatus, got:\n%s", formatted)
	}
}
