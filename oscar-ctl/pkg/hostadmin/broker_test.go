package hostadmin

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func enqueueRequest(t *testing.T, ctrlDir string, payload any) {
	t.Helper()
	if err := os.MkdirAll(ctrlDir, 0o755); err != nil {
		t.Fatal(err)
	}
	var raw []byte
	switch v := payload.(type) {
	case string:
		raw = []byte(v)
	case []byte:
		raw = v
	default:
		var err error
		raw, err = json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(ctrlDir, "request.json"), raw, 0o644); err != nil {
		t.Fatal(err)
	}
}

func readResult(t *testing.T, ctrlDir, reqID string) (TaskResult, string) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(ctrlDir, "results", reqID+".json"))
	if err != nil {
		t.Fatalf("read result %s: %v", reqID, err)
	}
	var doc TaskResult
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("unmarshal result %s: %v\n%s", reqID, err, string(raw))
	}
	return doc, string(raw)
}

func readStatusDoc(t *testing.T, ctrlDir string) (StatusDocument, string) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(ctrlDir, "status.json"))
	if err != nil {
		t.Fatalf("read status.json: %v", err)
	}
	var doc StatusDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("unmarshal status.json: %v", err)
	}
	return doc, string(raw)
}

func newTestBroker(t *testing.T, exec ActionExecutor) (*Broker, string) {
	t.Helper()
	relDir := t.TempDir()
	ctrlDir := filepath.Join(t.TempDir(), "host-admin-control")
	lockPath := filepath.Join(t.TempDir(), "host-admin.lock")
	r, err := oscarRt.NewRunner(relDir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	b := NewBroker(relDir, "4.6.0-test", r, nil, exec)
	b.ControlDir = ctrlDir
	b.LockPath = lockPath
	return b, ctrlDir
}

func TestSupportedActionsPerOS(t *testing.T) {
	linux := SupportedActionsForOS("linux")
	if len(linux) != 22 {
		t.Fatalf("expected 22 Linux actions, got %d: %v", len(linux), linux)
	}
	if !IsActionSupportedForOS("os-patch-apply", "linux") || IsActionSupportedForOS("wsl-vhdx-compact", "linux") {
		t.Fatalf("Linux OS-scoping mismatch: %v", linux)
	}

	win := SupportedActionsForOS("windows")
	if len(win) != 20 {
		t.Fatalf("expected 20 Windows actions, got %d: %v", len(win), win)
	}
	if !IsActionSupportedForOS("wsl-vhdx-compact", "windows") || IsActionSupportedForOS("os-patch-check", "windows") {
		t.Fatalf("Windows OS-scoping mismatch: %v", win)
	}

	other := SupportedActionsForOS("darwin")
	if len(other) != 19 {
		t.Fatalf("expected 19 shared actions for other OS, got %d", len(other))
	}
}

func TestSecurityRejectionsZeroExecution(t *testing.T) {
	executed := 0
	b, ctrlDir := newTestBroker(t, func(_ context.Context, ec *ExecContext) (*ExecOutcome, error) {
		executed++
		return &ExecOutcome{Output: "should never run", ExitCode: 0}, nil
	})
	b.OSOverride = "linux"

	// 1. All 17 HOST_CLI_ONLY_ACTIONS + injection + Windows-only on Linux
	forbidden := []string{
		"init", "prepare-host", "create-autoinstall-usb", "firstboot-wizard", "wizard",
		"reset-admin-password", "identify-nics", "stage-site-network", "apply-site-network",
		"rollback-network", "stop", "restore", "usb-backup", "continual-backup",
		"archive-purge", "archive-dry-run", "ups-shutdown",
		"wsl-vhdx-compact", "ups-status; id", "$(whoami)", "unknown-action",
	}
	for i, act := range forbidden {
		rid := fmt.Sprintf("req-forbid-%02d", i+1)
		enqueueRequest(t, ctrlDir, map[string]any{
			"schemaVersion":  1,
			"requestId":      rid,
			"action":         act,
			"requestedBy":    "admin",
			"requestedAtUtc": "2026-12-22T10:00:00Z",
			"params":         map[string]any{},
		})
		processed, err := b.ProcessOnce(context.Background(), true)
		if err != nil || !processed {
			t.Fatalf("ProcessOnce(%s) failed: processed=%v err=%v", act, processed, err)
		}
		res, _ := readResult(t, ctrlDir, rid)
		if res.State != StateFailed || res.ExitCode == nil || *res.ExitCode != 126 {
			t.Fatalf("expected FAILED exitCode=126 for %s, got %+v", act, res)
		}
		if res.Data["rejected"] != true || res.Data["reason"] != "action_not_allowed" || !strings.Contains(res.Summary, "Security boundary violation") {
			t.Fatalf("unexpected rejection payload for %s: %+v", act, res)
		}
	}

	// 2. Parameter validation & PR #292 security rejections
	badCases := []struct {
		id     string
		action string
		params map[string]any
	}{
		{"bad-ups-poweroff", "ups-configure", map[string]any{"driver": "nut", "minBatteryPct": 25, "minRuntimeSeconds": 300, "autoShutdown": true, "poweroffHost": true, "upsName": "ups1@localhost"}},
		{"bad-ups-poweroff-camel", "ups-configure", map[string]any{"driver": "nut", "minBatteryPct": 25, "minRuntimeSeconds": 300, "autoShutdown": true, "powerOffHost": true}},
		{"bad-ups-conflict", "ups-configure", map[string]any{"driver": "nut", "minBatteryPct": 25, "minRuntimeSeconds": 300, "autoShutdown": true, "poweroffHost": false, "powerOffHost": true}},
		{"bad-ups-remote-nut", "ups-configure", map[string]any{"driver": "nut", "minBatteryPct": 25, "minRuntimeSeconds": 300, "autoShutdown": true, "poweroffHost": false, "upsName": "ups1@10.0.0.99"}},
		{"bad-ups-remote-apc", "ups-configure", map[string]any{"driver": "apcupsd", "minBatteryPct": 25, "minRuntimeSeconds": 300, "autoShutdown": true, "poweroffHost": false, "upsName": "10.0.0.99:3551"}},
		{"bad-ups-missing-fields", "ups-configure", map[string]any{"driver": "auto"}},
		{"bad-tls-rotate-key", "tls-refresh", map[string]any{"rotateKey": true}},
		{"bad-tls-extra-sans", "tls-refresh", map[string]any{"extraSans": []string{"evil.local"}}},
		{"bad-tls-san-inject", "tls-refresh", map[string]any{"sanList": []string{"ok.local", "; rm -rf /"}}},
		{"bad-tls-san-flag", "tls-refresh", map[string]any{"sanList": []string{"--tls-mode"}}},
		{"bad-tls-san-too-many", "tls-refresh", map[string]any{"sanList": []string{"a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "a10", "a11", "a12", "a13", "a14", "a15", "a16", "a17"}}},
		{"bad-hold-reason-semi", "archive-hold-create", map[string]any{"storeKey": "obs", "idScope": 1, "generation": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", "reason": "hold; rm -rf /"}},
		{"bad-hold-reason-nl", "archive-hold-create", map[string]any{"storeKey": "obs", "idScope": 1, "generation": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", "reason": "line1\nline2"}},
		{"bad-hold-rel-uuid", "archive-hold-release", map[string]any{"holdId": "not-a-uuid"}},
		{"bad-logs-svc", "container-logs", map[string]any{"service": "all", "tail": 50}},
		{"bad-logs-tail", "container-logs", map[string]any{"service": "oscar", "tail": 201}},
		{"bad-ra-http", "remote-access-enroll", map[string]any{"domain": "hub.example.org", "service": "port-east", "loginUrl": "http://insecure.example.org"}},
		{"bad-ra-nokey", "remote-access-enroll", map[string]any{"domain": "hub.example.org", "service": "port-east"}},
		{"bad-iface-flag", "discover-devices", map[string]any{"interfaceName": "--temp-ip"}},
		{"bad-patch-confirm", "os-patch-apply", map[string]any{"confirm": "YES"}},
		{"bad-patch-wait", "os-patch-apply", map[string]any{"confirm": "PATCH", "waitForIdleSeconds": 9999}},
	}
	for _, tc := range badCases {
		enqueueRequest(t, ctrlDir, map[string]any{
			"schemaVersion":  1,
			"requestId":      tc.id,
			"action":         tc.action,
			"requestedBy":    "admin",
			"requestedAtUtc": "2026-12-22T10:01:00Z",
			"params":         tc.params,
		})
		processed, err := b.ProcessOnce(context.Background(), true)
		if err != nil || !processed {
			t.Fatalf("ProcessOnce(%s) failed: processed=%v err=%v", tc.id, processed, err)
		}
		res, _ := readResult(t, ctrlDir, tc.id)
		if res.State != StateFailed || res.ExitCode == nil || *res.ExitCode != 2 || res.Data["rejected"] != true {
			t.Fatalf("expected FAILED exitCode=2 rejected=true for %s, got %+v", tc.id, res)
		}
	}

	// 3. Schema version / malformed JSON / bad requestId
	for _, badRaw := range []string{
		`{not-valid-json`,
		`["array-not-object"]`,
		`{"schemaVersion":2,"requestId":"bad-schema-2","action":"ups-status","params":{}}`,
		`{"schemaVersion":true,"requestId":"bad-schema-bool","action":"ups-status","params":{}}`,
		`{"schemaVersion":1,"requestId":"../escape","action":"ups-status","params":{}}`,
	} {
		enqueueRequest(t, ctrlDir, badRaw)
		processed, err := b.ProcessOnce(context.Background(), true)
		if err != nil || !processed {
			t.Fatalf("ProcessOnce(%s) failed: processed=%v err=%v", badRaw, processed, err)
		}
	}

	if executed != 0 {
		t.Fatalf("SECURITY FAILURE: executor ran %d times on rejected requests!", executed)
	}
}

func TestSecretLifecycleRedactionAndStaleSweep(t *testing.T) {
	secretVal := "tskey-auth-test-EPHEMERAL987654321"
	b, ctrlDir := newTestBroker(t, func(_ context.Context, ec *ExecContext) (*ExecOutcome, error) {
		if ec.EphemeralSecret != secretVal {
			return nil, fmt.Errorf("secret mismatch: %q", ec.EphemeralSecret)
		}
		// Deliberately echo secret + all 7 sensitive patterns to prove redaction
		out := strings.Join([]string{
			"Enrolled tunnel with " + ec.EphemeralSecret + " ok",
			"Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.SuperSecretJwt.Sig123",
			"Authorization: Basic YWRtaW46U3VwZXJTZWNyZXRQYXNz",
			"jdbc url=postgresql://oscar_app:DbSecret999@postgres:5432/gis password=PlainPw42 secret=\"TopSec!\" api_key=ak_live_999888",
			"rtsp://admin:CamSecret77@192.0.2.50:554/stream1",
			"-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAtestPrivateKeyMaterial123456\n-----END RSA PRIVATE KEY-----",
		}, "\n")
		return &ExecOutcome{Output: out, ExitCode: 0}, nil
	})

	secretsDir := filepath.Join(ctrlDir, "secrets")
	if err := os.MkdirAll(secretsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	keyPath := filepath.Join(secretsDir, "req-enroll-1.key")
	if err := os.WriteFile(keyPath, []byte(secretVal+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// Also seed a stale secret (> 5 min old)
	stalePath := filepath.Join(secretsDir, "stale-old.key")
	if err := os.WriteFile(stalePath, []byte("old-secret\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	oldTime := time.Now().Add(-10 * time.Minute)
	_ = os.Chtimes(stalePath, oldTime, oldTime)

	enqueueRequest(t, ctrlDir, map[string]any{
		"schemaVersion":  1,
		"requestId":      "req-enroll-1",
		"action":         "remote-access-enroll",
		"requestedBy":    "admin",
		"requestedAtUtc": "2026-12-22T10:02:00Z",
		"params": map[string]any{
			"domain":   "hub.example.org",
			"service":  "port-east",
			"loginUrl": "https://vpn.hub.example.org",
		},
	})
	processed, err := b.ProcessOnce(context.Background(), true)
	if err != nil || !processed {
		t.Fatalf("ProcessOnce enroll failed: processed=%v err=%v", processed, err)
	}
	if _, err := os.Lstat(keyPath); !os.IsNotExist(err) {
		t.Fatalf("expected secrets/req-enroll-1.key to be shredded and unlinked")
	}
	if _, err := os.Lstat(stalePath); !os.IsNotExist(err) {
		t.Fatalf("expected stale secrets/stale-old.key to be swept")
	}

	res, rawRes := readResult(t, ctrlDir, "req-enroll-1")
	_, rawStatus := readStatusDoc(t, ctrlDir)
	if res.State != StateSucceeded || res.ExitCode == nil || *res.ExitCode != 0 {
		t.Fatalf("expected SUCCEEDED, got %+v", res)
	}
	for _, leaked := range []string{
		secretVal,
		"SuperSecretJwt",
		"YWRtaW46U3VwZXJTZWNyZXRQYXNz",
		"DbSecret999",
		"PlainPw42",
		"TopSec!",
		"ak_live_999888",
		"CamSecret77",
		"MIIEowIBAAKCAQEAtestPrivateKeyMaterial123456",
	} {
		if strings.Contains(rawRes, leaked) || strings.Contains(rawStatus, leaked) {
			t.Fatalf("SECRET LEAKED: %q found in output JSON", leaked)
		}
	}
	if !strings.Contains(res.RedactedOutput, "[REDACTED_SECRET]") || !strings.Contains(res.RedactedOutput, "[REDACTED PRIVATE KEY]") {
		t.Fatalf("missing redaction markers:\n%s", res.RedactedOutput)
	}
}

func TestSymlinkAttacksDoNotTouchSentinel(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlink test requires Unix")
	}
	executed := 0
	b, ctrlDir := newTestBroker(t, func(_ context.Context, _ *ExecContext) (*ExecOutcome, error) {
		executed++
		return &ExecOutcome{Output: "nope", ExitCode: 0}, nil
	})
	_ = os.MkdirAll(filepath.Join(ctrlDir, "secrets"), 0o700)

	sentinel := filepath.Join(t.TempDir(), "host-sentinel.txt")
	if err := os.WriteFile(sentinel, []byte("UNTOUCHED-HOST-SECRET\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. Symlinked request.json + status.json
	_ = os.Symlink(sentinel, filepath.Join(ctrlDir, "request.json"))
	_ = os.Symlink(sentinel, filepath.Join(ctrlDir, "status.json"))
	if _, err := b.ProcessOnce(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(sentinel)
	if string(got) != "UNTOUCHED-HOST-SECRET\n" {
		t.Fatalf("sentinel was mutated via symlink! got %q", string(got))
	}
	if _, err := os.Lstat(filepath.Join(ctrlDir, "request.json")); !os.IsNotExist(err) {
		t.Fatalf("symlinked request.json was not unlinked")
	}
	stFi, err := os.Lstat(filepath.Join(ctrlDir, "status.json"))
	if err != nil || stFi.Mode()&os.ModeSymlink != 0 || !stFi.Mode().IsRegular() {
		t.Fatalf("symlinked status.json was not atomically replaced with a regular file")
	}

	// 2. Symlinked secrets/<id>.key
	_ = os.Symlink(sentinel, filepath.Join(ctrlDir, "secrets", "req-sym-key.key"))
	enqueueRequest(t, ctrlDir, map[string]any{
		"schemaVersion":  1,
		"requestId":      "req-sym-key",
		"action":         "remote-access-enroll",
		"requestedBy":    "admin",
		"requestedAtUtc": "2026-12-22T10:03:00Z",
		"params":         map[string]any{"domain": "hub.example.org", "service": "port-east"},
	})
	if _, err := b.ProcessOnce(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	got, _ = os.ReadFile(sentinel)
	if string(got) != "UNTOUCHED-HOST-SECRET\n" {
		t.Fatalf("sentinel was mutated via symlinked secret key! got %q", string(got))
	}
	if _, err := os.Lstat(filepath.Join(ctrlDir, "secrets", "req-sym-key.key")); !os.IsNotExist(err) {
		t.Fatalf("symlinked secret key was not removed")
	}
	res, _ := readResult(t, ctrlDir, "req-sym-key")
	if res.State != StateFailed || res.Data["rejected"] != true {
		t.Fatalf("expected symlinked key to reject, got %+v", res)
	}

	// 3. Symlinked ./host-ipc fails closed
	relDir := t.TempDir()
	evilTarget := t.TempDir()
	_ = os.Symlink(evilTarget, filepath.Join(relDir, "host-ipc"))
	t.Setenv("OSCAR_HOST_ADMIN_CONTROL_DIR", "")
	t.Setenv("OSCAR_HOST_IPC_DIR", "")
	b2 := NewBroker(relDir, "4.6.0-test", nil, nil, nil)
	if _, _, err := b2.ResolveControlDir(context.Background()); err == nil {
		t.Fatalf("expected symlinked ./host-ipc to fail closed")
	}

	if executed != 0 {
		t.Fatalf("executor must never run on symlink attacks")
	}
}

func TestEnrichmentCapPruningAndCancellation(t *testing.T) {
	b, ctrlDir := newTestBroker(t, func(_ context.Context, ec *ExecContext) (*ExecOutcome, error) {
		switch ec.Action {
		case "host-check":
			return &ExecOutcome{
				Output: "[ PASS ] os-version ok\n[ WARN ] ntp drift\n[ FAIL ] disk full\n",
			}, nil
		case "container-logs":
			// Emit > 150 KiB to test 128 KiB UTF-8 cap
			return &ExecOutcome{
				Output: strings.Repeat("2026-12-22T10:00:00Z INFO "+strings.Repeat("A", 100)+"\n", 1800),
			}, nil
		case "os-patch-apply":
			// Verify cancel file path passed and simulate user cancel (exit 130)
			if ec.CancelFilePath == "" {
				return nil, fmt.Errorf("missing cancel file path")
			}
			_ = os.WriteFile(ec.CancelFilePath, []byte("cancel\n"), 0o644)
			return &ExecOutcome{Output: "Cancelled by operator", ExitCode: 130}, nil
		case "wsl-vhdx-compact":
			// Simulate progress file WAITING_FOR_IDLE sync during heartbeat, then success with GiB JSON
			_ = os.WriteFile(ec.ProgressFilePath, []byte(`{"state":"WAITING_FOR_IDLE","cancellable":true,"summary":"Waiting for idle lanes..."}`), 0o644)
			ec.OnHeartbeat()
			mid, _ := readResult(t, ec.ControlDir, ec.RequestID)
			if mid.State != StateWaitingForIdle || mid.Cancellable == nil || !*mid.Cancellable {
				return nil, fmt.Errorf("expected WAITING_FOR_IDLE cancellable=true during progress sync, got %+v", mid)
			}
			return &ExecOutcome{
				Output: "Compaction complete.\n{\"beforeGiB\":120.5,\"afterGiB\":42.1,\"reclaimedGiB\":78.4,\"healthzOk\":true}",
			}, nil
		default:
			return &ExecOutcome{Output: "OK " + ec.RequestID}, nil
		}
	})
	b.OSOverride = "linux"

	// 1. host-check enrichment
	enqueueRequest(t, ctrlDir, map[string]any{"schemaVersion": 1, "requestId": "req-hc", "action": "host-check", "requestedBy": "admin", "params": map[string]any{}})
	_, _ = b.ProcessOnce(context.Background(), true)
	hc, _ := readResult(t, ctrlDir, "req-hc")
	if hc.Data["passCount"] != float64(1) || hc.Data["warnCount"] != float64(1) || hc.Data["failCount"] != float64(1) {
		t.Fatalf("unexpected host-check enrichment: %+v", hc.Data)
	}

	// 2. 128 KiB output cap
	enqueueRequest(t, ctrlDir, map[string]any{"schemaVersion": 1, "requestId": "req-cap", "action": "container-logs", "requestedBy": "admin", "params": map[string]any{"service": "oscar", "tail": 200}})
	_, _ = b.ProcessOnce(context.Background(), true)
	capped, _ := readResult(t, ctrlDir, "req-cap")
	if len(capped.RedactedOutput) > MaxOutputBytes || !strings.Contains(capped.RedactedOutput, "...[truncated to 128 KiB]") {
		t.Fatalf("128 KiB output cap failed: len=%d", len(capped.RedactedOutput))
	}

	// 3. os-patch-apply cancellation (exit 130 -> CANCELLED, cancel flag cleaned)
	enqueueRequest(t, ctrlDir, map[string]any{"schemaVersion": 1, "requestId": "req-cancel", "action": "os-patch-apply", "requestedBy": "admin", "params": map[string]any{"confirm": "PATCH"}})
	_, _ = b.ProcessOnce(context.Background(), true)
	can, _ := readResult(t, ctrlDir, "req-cancel")
	if can.State != StateCancelled || can.ExitCode == nil || *can.ExitCode != 130 {
		t.Fatalf("expected CANCELLED exitCode=130, got %+v", can)
	}
	if _, err := os.Lstat(filepath.Join(ctrlDir, "cancel-req-cancel.flag")); !os.IsNotExist(err) {
		t.Fatalf("cancel flag was not cleaned up")
	}

	// 4. Windows wsl-vhdx-compact progress sync + GiB summary
	b.OSOverride = "windows"
	enqueueRequest(t, ctrlDir, map[string]any{"schemaVersion": 1, "requestId": "req-compact", "action": "wsl-vhdx-compact", "requestedBy": "admin", "params": map[string]any{"confirm": "COMPACT"}})
	_, _ = b.ProcessOnce(context.Background(), true)
	comp, _ := readResult(t, ctrlDir, "req-compact")
	if comp.State != StateSucceeded || !strings.Contains(comp.Summary, "120.5 GiB -> 42.1 GiB (reclaimed 78.4 GiB)") {
		t.Fatalf("unexpected wsl-vhdx-compact result: %+v", comp)
	}
	if _, err := os.Lstat(filepath.Join(ctrlDir, "progress-req-compact.json")); !os.IsNotExist(err) {
		t.Fatalf("progress file was not cleaned up")
	}

	// 5. Pruning to 50 results and 20 recentTasks
	b.OSOverride = "linux"
	baseTime := time.Date(2026, 12, 22, 11, 0, 0, 0, time.UTC)
	for i := 1; i <= 55; i++ {
		iCopy := i
		b.Now = func() time.Time { return baseTime.Add(time.Duration(iCopy) * time.Second) }
		rid := fmt.Sprintf("req-prune-%02d", i)
		enqueueRequest(t, ctrlDir, map[string]any{"schemaVersion": 1, "requestId": rid, "action": "ups-status", "requestedBy": "admin", "params": map[string]any{}})
		if _, err := b.ProcessOnce(context.Background(), true); err != nil {
			t.Fatal(err)
		}
	}
	files, _ := filepath.Glob(filepath.Join(ctrlDir, "results", "*.json"))
	if len(files) != MaxRetainedResults {
		t.Fatalf("expected %d retained results, got %d", MaxRetainedResults, len(files))
	}
	st, _ := readStatusDoc(t, ctrlDir)
	if len(st.RecentTasks) != MaxRecentTasks {
		t.Fatalf("expected %d recentTasks, got %d", MaxRecentTasks, len(st.RecentTasks))
	}
	if st.LatestByAction["ups-status"].RequestID != "req-prune-55" {
		t.Fatalf("expected latestByAction[ups-status]=req-prune-55, got %+v", st.LatestByAction["ups-status"])
	}
}

func TestFlockCollisionGuardAndTimeoutAndQuiescence(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix flock & bash timeout test")
	}

	// 1. Non-blocking flock skips overlapping tick without consuming request.json
	b, ctrlDir := newTestBroker(t, func(_ context.Context, _ *ExecContext) (*ExecOutcome, error) {
		return &ExecOutcome{Output: "ok"}, nil
	})
	release, acquired, err := acquireAgentLock(b.LockPath)
	if err != nil || !acquired {
		t.Fatalf("failed to pre-acquire lock: acq=%v err=%v", acquired, err)
	}
	enqueueRequest(t, ctrlDir, map[string]any{"schemaVersion": 1, "requestId": "req-locked", "action": "ups-status", "requestedBy": "admin", "params": map[string]any{}})
	processed, err := b.ProcessOnce(context.Background(), true)
	if err != nil || processed {
		t.Fatalf("overlapping ProcessOnce should skip cleanly: processed=%v err=%v", processed, err)
	}
	if _, err := os.Stat(filepath.Join(ctrlDir, "request.json")); err != nil {
		t.Fatalf("overlapping tick should not consume request.json")
	}
	release()
	processed, err = b.ProcessOnce(context.Background(), true)
	if err != nil || !processed {
		t.Fatalf("ProcessOnce after unlock failed: processed=%v err=%v", processed, err)
	}

	// 2. Managed subprocess timeout kills process group (exitCode=124) & recovers bridge
	t.Setenv("OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC", "1")
	t.Setenv("OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC", "1")
	relDir := t.TempDir()
	hangScript := filepath.Join(relDir, "oscar-setup.sh")
	_ = os.WriteFile(hangScript, []byte("#!/usr/bin/env bash\necho 'hanging...'\nsleep 30\n"), 0o755)
	b2 := NewBroker(relDir, "4.6.0-test", nil, nil, nil)
	b2.ControlDir = filepath.Join(t.TempDir(), "ctrl-timeout")
	b2.LockPath = filepath.Join(t.TempDir(), "timeout.lock")
	enqueueRequest(t, b2.ControlDir, map[string]any{"schemaVersion": 1, "requestId": "req-hang", "action": "archive-status", "requestedBy": "admin", "params": map[string]any{}})
	start := time.Now()
	if _, err := b2.ProcessOnce(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	if time.Since(start) > 8*time.Second {
		t.Fatalf("hung process took too long to terminate: %v", time.Since(start))
	}
	res, _ := readResult(t, b2.ControlDir, "req-hang")
	if res.State != StateFailed || res.ExitCode == nil || *res.ExitCode != 124 || !strings.Contains(res.Summary, "timed out after 1s") {
		t.Fatalf("expected timeout exitCode=124, got %+v", res)
	}
	st, _ := readStatusDoc(t, b2.ControlDir)
	if st.Busy || st.ActiveRequestID != nil {
		t.Fatalf("bridge remained busy after timeout: %+v", st)
	}

	// 3. Zero-docker-call ./host-ipc/host-admin-control resolution
	ipcRel := t.TempDir()
	_ = os.MkdirAll(filepath.Join(ipcRel, "host-ipc", "host-admin-control"), 0o755)
	dockerCalled := 0
	runner, err := oscarRt.NewRunner(ipcRel, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	runner.ExecOverride = func(_ context.Context, _ string, _ []string, _ io.Reader) (string, string, int, error) {
		dockerCalled++
		return "", "", 99, fmt.Errorf("docker must not be called")
	}
	t.Setenv("OSCAR_HOST_ADMIN_CONTROL_DIR", "")
	t.Setenv("OSCAR_HOST_IPC_DIR", "")
	b3 := NewBroker(ipcRel, "4.6.0-test", runner, nil, nil)
	b3.LockPath = filepath.Join(t.TempDir(), "ipc.lock")
	if _, err := b3.ProcessOnce(context.Background(), true); err != nil {
		t.Fatalf("host-ipc idle ProcessOnce failed: %v", err)
	}
	if dockerCalled != 0 {
		t.Fatalf("expected ZERO docker calls when ./host-ipc exists, got %d", dockerCalled)
	}

	// 4. Windows #244 stopped-stack quiescence
	winRel := t.TempDir()
	winRunner, err := oscarRt.NewRunner(winRel, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	psProbeCalls := 0
	winRunner.ExecOverride = func(_ context.Context, _ string, args []string, _ io.Reader) (string, string, int, error) {
		joined := strings.Join(args, " ")
		if joined == "ps --quiet --filter label=com.docker.compose.project=oscar --filter label=com.docker.compose.service=oscar --filter status=running" {
			psProbeCalls++
			return "", "", 0, nil // stopped stack
		}
		return "", "", 1, nil
	}
	b4 := NewBroker(winRel, "4.6.0-test", winRunner, nil, nil)
	b4.OSOverride = "windows"
	if b4.IsRunningOscarContainer(context.Background()) {
		t.Fatalf("expected IsRunningOscarContainer=false when docker ps returns empty")
	}
	processed, err = b4.ProcessOnce(context.Background(), true)
	if err != nil || processed {
		t.Fatalf("expected clean idle ProcessOnce on stopped Windows stack, got processed=%v err=%v", processed, err)
	}
	if psProbeCalls != 2 {
		t.Fatalf("expected exact docker ps --quiet probe during ProcessOnce on non-host-ipc Windows stack, got %d calls", psProbeCalls)
	}
}
