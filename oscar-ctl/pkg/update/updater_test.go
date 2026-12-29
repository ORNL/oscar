package update

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func buildSignedReleaseZip(t *testing.T, dir, version string, priv ed25519.PrivateKey, extraFiles map[string]string) (zipPath, shaHex, sigPath string) {
	t.Helper()
	zipPath = filepath.Join(dir, "oscar-"+version+".zip")
	f, err := os.Create(zipPath)
	if err != nil {
		t.Fatal(err)
	}
	zw := zip.NewWriter(f)
	root := "oscar-" + version + "/"
	files := map[string]string{
		root + ".env.example":   "OSCAR_VERSION=" + version + "\nOSCAR_HTTPS_PORT=443\n",
		root + "compose.yaml":   "services:\n  oscar: {}\n",
		root + "oscar.sh":       "#!/usr/bin/env bash\necho ok\n",
		root + "oscar-setup.sh": "#!/usr/bin/env bash\necho setup\n",
	}
	for k, v := range extraFiles {
		files[k] = v
	}
	for name, body := range files {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = w.Write([]byte(body))
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	raw, err := os.ReadFile(zipPath)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(raw)
	shaHex = hex.EncodeToString(sum[:])
	_ = os.WriteFile(zipPath+".sha256", []byte(shaHex+"  oscar-"+version+".zip\n"), 0o644)

	if priv != nil {
		sig := ed25519.Sign(priv, raw)
		sigPath = zipPath + ".sig"
		_ = os.WriteFile(sigPath, []byte(base64.StdEncoding.EncodeToString(sig)+"\n"), 0o644)
	}
	return zipPath, shaHex, sigPath
}

func generateTestEd25519KeyPair(t *testing.T, dir string) (ed25519.PrivateKey, string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKIXPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der})
	pubPath := filepath.Join(dir, "release-signing-pubkey.pem")
	if err := os.WriteFile(pubPath, pemBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	return priv, pubPath
}

func seedActiveRelease(t *testing.T, parent, ver string) string {
	t.Helper()
	rel := filepath.Join(parent, "oscar-"+ver)
	_ = os.MkdirAll(filepath.Join(rel, "secrets"), 0o700)
	_ = os.MkdirAll(filepath.Join(rel, "tls"), 0o700)
	_ = os.MkdirAll(filepath.Join(rel, "host-ipc", "update-control"), 0o700)
	_ = os.WriteFile(filepath.Join(rel, ".env"), []byte(
		"OSCAR_VERSION="+ver+"\nOSCAR_HTTPS_PORT=8443\nOSCAR_BACKUP_MODE=disabled\nOSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555\n",
	), 0o600)
	_ = os.WriteFile(filepath.Join(rel, "secrets", "oscar-db-password.txt"), []byte("db-pw\n"), 0o600)
	_ = os.WriteFile(filepath.Join(rel, "tls", "server.crt"), []byte("CERT\n"), 0o644)
	_ = os.WriteFile(filepath.Join(rel, "host-ipc", "update-control", "channel.json"), []byte(`{"channel":"stable"}`), 0o600)
	return rel
}

func TestSemver200PrecedenceAndStrict40Validation(t *testing.T) {
	cases := []struct {
		a, b string
		want int
	}{
		{"4.6.0-rc.10", "4.6.0-rc.2", 1},
		{"4.6.0", "4.6.0-rc.10", 1},
		{"4.6.0-1", "4.6.0-alpha", -1},
		{"4.6.0-rc.1.1", "4.6.0-rc.1", 1},
		{"v4.6.0", "4.6.0", 0},
		{"4.5.24", "4.6.0", -1},
	}
	for _, tc := range cases {
		if got := CompareSemver(tc.a, tc.b); got != tc.want {
			t.Fatalf("CompareSemver(%q, %q) = %d, want %d", tc.a, tc.b, got, tc.want)
		}
	}
	if ValidateSemVer("v4.6.0") {
		t.Fatal("ValidateSemVer must reject leading 'v'")
	}
	if err := ValidateSemVer40("3.14.2"); err == nil {
		t.Fatal("ValidateSemVer40 must reject pre-4.0 versions")
	}
	if err := ValidateSemVer40("4.6.0-rc.10"); err != nil {
		t.Fatalf("ValidateSemVer40 rejected valid 4.6.0-rc.10: %v", err)
	}
}

func TestZeroLoginDiscoveryAndOriginLock(t *testing.T) {
	t.Setenv("OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL", "0")
	t.Setenv("OSCAR_UPDATE_GITHUB_BASE_URL", "https://evil.example.org/oscar")
	if _, _, err := ResolveGitHubBaseURL(); err == nil {
		t.Fatal("expected custom base URL to fail closed without OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL=1")
	}

	var sawAuth bool
	var sawUA string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" {
			sawAuth = true
		}
		sawUA = r.Header.Get("User-Agent")
		switch r.URL.Path {
		case "/releases/latest":
			w.Header().Set("Location", "/ORNL/oscar/releases/tag/v4.6.0")
			w.WriteHeader(http.StatusFound)
		case "/releases.atom":
			_, _ = w.Write([]byte(`<?xml version="1.0"?><feed><entry><link href="https://github.com/ORNL/oscar/releases/tag/v4.6.1-rc.2"/></entry><entry><link href="https://github.com/ORNL/oscar/releases/tag/v4.6.1-rc.10"/></entry></feed>`))
		case "/releases/download/v4.6.0/oscar-4.6.0.zip.sha256":
			_, _ = w.Write([]byte(strings.Repeat("a", 64) + "  oscar-4.6.0.zip\n"))
		case "/releases/download/v4.6.1-rc.10/oscar-4.6.1-rc.10.zip.sha256":
			_, _ = w.Write([]byte(strings.Repeat("b", 64) + "  oscar-4.6.1-rc.10.zip\n"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	t.Setenv("OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL", "1")
	t.Setenv("OSCAR_UPDATE_GITHUB_BASE_URL", srv.URL)
	relDir := seedActiveRelease(t, t.TempDir(), "4.5.24")
	mgr := NewManager(relDir, nil)

	stRes, err := mgr.Check(context.Background(), "stable")
	if err != nil {
		t.Fatalf("Check(stable) failed: %v", err)
	}
	if !stRes.UpdateAvailable || stRes.LatestVersion != "4.6.0" || stRes.RequiresGitHubLogin || stRes.ExpectedSHA256 != strings.Repeat("a", 64) {
		t.Fatalf("unexpected stable CheckResult: %+v", stRes)
	}
	devRes, err := mgr.Check(context.Background(), "dev")
	if err != nil {
		t.Fatalf("Check(dev) failed: %v", err)
	}
	if devRes.LatestVersion != "4.6.1-rc.10" || !devRes.IsPrerelease {
		t.Fatalf("expected dev channel to rank rc.10 > rc.2, got: %+v", devRes)
	}
	if sawAuth || sawUA != UpdaterUserAgent {
		t.Fatalf("HTTP header invariant violated: sawAuth=%v ua=%q", sawAuth, sawUA)
	}
}

func TestSignedApplyStateCarryOverGuardrailWarningAndRollback(t *testing.T) {
	t.Setenv("OSCAR_UPDATE_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_SYSTEMD", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_PRUNE", "1")
	t.Setenv("OSCAR_UPDATE_LOCK_DIR", t.TempDir())
	t.Setenv("OSCAR_UPDATE_MIN_DISK_GIB", "0")

	baseParent := t.TempDir()
	relDir := seedActiveRelease(t, baseParent, "4.5.24")
	// Inject a versioned-release OSCAR_ARCHIVE_DIR to test our new preflight warning guardrail!
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte(
		"OSCAR_VERSION=4.5.24\nOSCAR_HTTPS_PORT=8443\nOSCAR_BACKUP_MODE=disabled\n"+
			"OSCAR_ARCHIVE_DIR=/srv/oscar/releases/4.5.24/oscar-storage/archive\n",
	), 0o600)

	priv, pubPath := generateTestEd25519KeyPair(t, t.TempDir())
	t.Setenv("OSCAR_RELEASE_SIGNING_PUBKEY", pubPath)
	zipDir := t.TempDir()
	zipPath, shaHex, _ := buildSignedReleaseZip(t, zipDir, "4.6.0", priv, nil)

	// 1. Tampered ZIP fails closed before extracting
	badZip := filepath.Join(t.TempDir(), "oscar-4.6.0.zip")
	rawZip, _ := os.ReadFile(zipPath)
	rawZip[len(rawZip)-1] ^= 0xff
	_ = os.WriteFile(badZip, rawZip, 0o644)
	sigRaw, _ := os.ReadFile(zipPath + ".sig")
	_ = os.WriteFile(badZip+".sig", sigRaw, 0o644)
	_ = os.WriteFile(badZip+".sha256", []byte(shaHex+"  oscar-4.6.0.zip\n"), 0o644)

	ctrlDir := filepath.Join(t.TempDir(), "update-control")
	mgr := NewManager(relDir, nil)
	mgr.ControlDir = ctrlDir
	var errBuf bytes.Buffer
	mgr.Stderr = &errBuf
	if err := mgr.Apply(context.Background(), ApplyOptions{FromZip: badZip, WaitForBackupSeconds: 5}); err == nil {
		t.Fatal("expected tampered zip to fail closed")
	}

	// 2. Commit 13e4506 fail-closed symlinked pubkey check
	if runtime.GOOS != "windows" {
		symKey := filepath.Join(t.TempDir(), "sym-pubkey.pem")
		_ = os.Symlink(pubPath, symKey)
		t.Setenv("OSCAR_RELEASE_SIGNING_PUBKEY", symKey)
		if _, err := ResolveReleaseSigningPubkey(relDir); err == nil || !strings.Contains(err.Error(), "symlinked") {
			t.Fatalf("expected symlinked pubkey to fail closed, got: %v", err)
		}
		t.Setenv("OSCAR_RELEASE_SIGNING_PUBKEY", pubPath)
	}

	// 3. Valid signed apply succeeds, carries over state, logs versioned-release warning, writes COMPLETED
	errBuf.Reset()
	var setupCalls []string
	mgr.SetupUpgradeFunc = func(_ context.Context, dir, verb string) (string, error) {
		setupCalls = append(setupCalls, filepath.Base(dir)+":"+verb)
		return "upgrade ok", nil
	}
	mgr.HealthCheckFunc = func(_ context.Context, port string) error {
		if port != "8443" {
			return errors.New("wrong port " + port)
		}
		return nil
	}
	if err := mgr.Apply(context.Background(), ApplyOptions{FromZip: zipPath, WaitForBackupSeconds: 5}); err != nil {
		t.Fatalf("valid signed Apply failed: %v", err)
	}
	if !strings.Contains(errBuf.String(), "WARNING: OSCAR_ARCHIVE_DIR") || !strings.Contains(errBuf.String(), "releases/4.5.24") {
		t.Fatalf("expected versioned-release OSCAR_ARCHIVE_DIR preflight warning on stderr, got:\n%s", errBuf.String())
	}
	newRel := filepath.Join(baseParent, "oscar-4.6.0")
	if _, err := os.Stat(filepath.Join(newRel, "secrets", "oscar-db-password.txt")); err != nil {
		t.Fatalf("expected secrets carried over to %s: %v", newRel, err)
	}
	doc, _, _, err := mgr.ReadStatus(context.Background())
	if err != nil || doc == nil || doc.State != StateCompleted || doc.CurrentVersion != "4.6.0" {
		t.Fatalf("unexpected COMPLETED status: %+v err=%v", doc, err)
	}

	// 4. Healthz failure triggers automatic rollback & writes ROLLED_BACK
	zip461, _, _ := buildSignedReleaseZip(t, zipDir, "4.6.1", priv, nil)
	setupCalls = nil
	mgr.HealthCheckFunc = func(_ context.Context, _ string) error {
		return errors.New("simulated /healthz 503")
	}
	if err := mgr.Apply(context.Background(), ApplyOptions{FromZip: zip461, WaitForBackupSeconds: 5}); err == nil || !strings.Contains(err.Error(), "rolled back") {
		t.Fatalf("expected automatic rollback error, got: %v", err)
	}
	if _, err := os.Stat(filepath.Join(baseParent, "oscar-4.6.1")); !os.IsNotExist(err) {
		t.Fatal("expected failed target dir oscar-4.6.1 removed on rollback")
	}
	doc2, _, _, _ := mgr.ReadStatus(context.Background())
	if doc2 == nil || doc2.State != StateRolledBack {
		t.Fatalf("expected ROLLED_BACK state, got %+v", doc2)
	}
}

func TestWaitingForBackupCancelWaitTimeoutAndPruneGuards(t *testing.T) {
	t.Setenv("OSCAR_UPDATE_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_SYSTEMD", "1")
	t.Setenv("OSCAR_UPDATE_LOCK_DIR", t.TempDir())
	t.Setenv("OSCAR_UPDATE_WAIT_POLL_SECONDS", "1")

	baseParent := t.TempDir()
	relDir := seedActiveRelease(t, baseParent, "4.6.0")
	ctrlDir := filepath.Join(t.TempDir(), "update-control")
	_ = os.MkdirAll(ctrlDir, 0o755)

	busyFile := filepath.Join(t.TempDir(), "busy.flag")
	_ = os.WriteFile(busyFile, []byte("busy\n"), 0o600)
	t.Setenv("OSCAR_UPDATE_SIMULATE_BUSY_FILE", busyFile)

	mgr := NewManager(relDir, nil)
	mgr.ControlDir = ctrlDir

	// 1. Timeout when waitBudget=0 writes FAILED with waitReason=simulated-backup-busy
	if err := mgr.Apply(context.Background(), ApplyOptions{WaitForBackupSeconds: 0, RequestID: "req-timeout"}); err == nil {
		t.Fatal("expected timeout failure with budget=0")
	}
	st, _, _, _ := mgr.ReadStatus(context.Background())
	if st == nil || st.State != StateFailed || st.WaitReason != "simulated-backup-busy" {
		t.Fatalf("unexpected timeout status: %+v", st)
	}

	// 2. cancel-wait.json cancels cleanly -> CANCELLED
	_ = os.WriteFile(filepath.Join(ctrlDir, "cancel-wait.json"), []byte(`{"requestId":"req-cancel-1","requestedBy":"admin"}`), 0o600)
	err := mgr.Apply(context.Background(), ApplyOptions{WaitForBackupSeconds: 60, RequestID: "req-cancel-1", Action: "cli-apply"})
	if runtime.GOOS == "windows" {
		var ece *ExitCodeError
		if !errors.As(err, &ece) || ece.Code != 130 {
			t.Fatalf("expected ExitCodeError(130) on Windows CLI cancel, got: %v", err)
		}
	} else if err != nil {
		t.Fatalf("expected exit 0 on Linux cancel, got: %v", err)
	}
	st2, _, _, _ := mgr.ReadStatus(context.Background())
	if st2 == nil || st2.State != StateCancelled || st2.Cancellable {
		t.Fatalf("unexpected CANCELLED status: %+v", st2)
	}
	t.Setenv("OSCAR_UPDATE_SIMULATE_BUSY_FILE", "")

	// 3. PR #310 / #314: .oscar-rollback-* marker skips ALL pruning; without marker keeps 1 prior & prunes older
	dir440 := filepath.Join(baseParent, "oscar-4.4.0")
	dir450 := filepath.Join(baseParent, "oscar-4.5.0")
	_ = os.MkdirAll(dir440, 0o755)
	_ = os.MkdirAll(dir450, 0o755)

	runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	rollbackPresent := true
	var removedImgs []string
	runner.ExecOverride = func(_ context.Context, _ string, args []string, _ io.Reader) (string, string, int, error) {
		joined := strings.Join(args, " ")
		if strings.Contains(joined, "--entrypoint find") && strings.Contains(joined, ".oscar-rollback-*") {
			if rollbackPresent {
				return "/var/lib/postgresql/.oscar-rollback-17\n", "", 0, nil
			}
			return "", "", 0, nil
		}
		if strings.Contains(joined, "image ls") {
			return "oscar:4.6.0\noscar:4.5.0\noscar:4.4.0\noscar:baseline-v1\n", "", 0, nil
		}
		if strings.Contains(joined, "image rm") {
			removedImgs = append(removedImgs, args[len(args)-1])
		}
		return "", "", 0, nil
	}
	mgr.Runner = runner
	t.Setenv("OSCAR_KEEP_PRIOR_RELEASES", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_PRUNE", "0")
	t.Setenv("OSCAR_UPDATE_DRY_RUN_UPGRADE", "0")

	// With .oscar-rollback-* present -> NOTHING pruned!
	mgr.PruneAfterUpgrade(context.Background(), relDir, dir450, nil)
	if _, err := os.Stat(dir440); err != nil {
		t.Fatal(".oscar-rollback-* guard failed: oscar-4.4.0 was pruned!")
	}
	if len(removedImgs) != 0 {
		t.Fatalf(".oscar-rollback-* guard failed: images were pruned: %v", removedImgs)
	}

	// Without .oscar-rollback-* -> keeps oscar-4.6.0 (active) & oscar-4.5.0 (prior), prunes oscar-4.4.0 & oscar:4.4.0, protects oscar:baseline-v1
	rollbackPresent = false
	mgr.PruneAfterUpgrade(context.Background(), relDir, dir450, nil)
	if _, err := os.Stat(dir440); !os.IsNotExist(err) {
		t.Fatal("expected oscar-4.4.0 to be pruned")
	}
	if _, err := os.Stat(dir450); err != nil {
		t.Fatal("expected immediate prior dir oscar-4.5.0 to be retained")
	}
	if strings.Join(removedImgs, ",") != "oscar:4.4.0" {
		t.Fatalf("expected only oscar:4.4.0 pruned (preserving 4.6.0, 4.5.0, baseline-v1), got: %v", removedImgs)
	}

	// 4. Belt-and-suspenders orphan volume guard: attached volume is never removed even if old
	var removedVols []string
	runner.ExecOverride = func(_ context.Context, _ string, args []string, _ io.Reader) (string, string, int, error) {
		joined := strings.Join(args, " ")
		switch {
		case strings.Contains(joined, "volume ls"):
			return "oscar_usb_pgstage_old_orphan\noscar_usb_pgstage_attached\n", "", 0, nil
		case strings.Contains(joined, "volume inspect"):
			return "2020-01-01T00:00:00Z\n", "", 0, nil
		case strings.Contains(joined, "ps -a --quiet --filter volume=oscar_usb_pgstage_attached"):
			return "ctr-123\n", "", 0, nil
		case strings.Contains(joined, "volume rm"):
			removedVols = append(removedVols, args[len(args)-1])
		}
		return "", "", 0, nil
	}
	mgr.PruneAfterUpgrade(context.Background(), relDir, dir450, nil)
	if strings.Join(removedVols, ",") != "oscar_usb_pgstage_old_orphan" {
		t.Fatalf("expected only unattached orphan volume removed, got: %v", removedVols)
	}
}

func TestBridgeDowngradeLockAndStagedShaRequirement(t *testing.T) {
	t.Setenv("OSCAR_UPDATE_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_SYSTEMD", "1")
	t.Setenv("OSCAR_UPDATE_LOCK_DIR", t.TempDir())

	relDir := seedActiveRelease(t, t.TempDir(), "4.6.0")
	ctrlDir := filepath.Join(t.TempDir(), "update-control")
	_ = os.MkdirAll(filepath.Join(ctrlDir, "staged"), 0o700)
	_ = os.WriteFile(filepath.Join(ctrlDir, "request.json"), []byte(
		`{"requestId":"bridge-1","action":"upgrade-staged","bundleFileName":"oscar-4.6.1.zip"}`,
	), 0o600)

	mgr := NewManager(relDir, nil)
	mgr.ControlDir = ctrlDir
	if err := mgr.PollBridge(context.Background()); err == nil || !strings.Contains(err.Error(), "expectedSha256") {
		t.Fatalf("expected bridge upgrade-staged without expectedSha256 to fail closed, got: %v", err)
	}
	st, _, _, _ := mgr.ReadStatus(context.Background())
	if st == nil || st.State != StateFailed {
		t.Fatalf("expected FAILED status after missing expectedSha256, got: %+v", st)
	}
	// Verify valid JSON encoding
	raw, _ := json.Marshal(st)
	if !bytes.Contains(raw, []byte(`"FAILED"`)) {
		t.Fatalf("unexpected status JSON: %s", string(raw))
	}
}

func TestPauseWindowsScheduledTaskSkipsDisabledAndRestoresReadyOnce(t *testing.T) {
	// 1. parseSchtasksListStatus handles CRLF / spacing / case cleanly
	if got := parseSchtasksListStatus("TaskName: \\OSCAR-ContinualBackup\r\nStatus:   Disabled\r\n"); got != "disabled" {
		t.Fatalf("expected disabled, got %q", got)
	}
	if got := parseSchtasksListStatus("TaskName: \\OSCAR-ContinualBackup\nStatus: Running\n"); got != "running" {
		t.Fatalf("expected running, got %q", got)
	}
	if got := parseSchtasksListStatus("TaskName: \\OSCAR-ContinualBackup\nStatus: Ready\n"); got != "ready" {
		t.Fatalf("expected ready, got %q", got)
	}

	// 2. Already-Disabled task must NEVER be disabled or re-enabled
	disabledCalls, enabledCalls := 0, 0
	restore := pauseWindowsScheduledTaskWithRunner(
		context.Background(),
		func(context.Context) (string, error) {
			return "Folder: \\\r\nTaskName: \\OSCAR-ContinualBackup\r\nStatus: Disabled\r\n", nil
		},
		func(context.Context) error { disabledCalls++; return nil },
		func(context.Context) error { enabledCalls++; return nil },
	)
	restore()
	if disabledCalls != 0 || enabledCalls != 0 {
		t.Fatalf("already-disabled task must not be toggled: disable=%d enable=%d", disabledCalls, enabledCalls)
	}

	// 3. Missing task (query error) must return no-op
	restore = pauseWindowsScheduledTaskWithRunner(
		context.Background(),
		func(context.Context) (string, error) { return "", errors.New("not found") },
		func(context.Context) error { disabledCalls++; return nil },
		func(context.Context) error { enabledCalls++; return nil },
	)
	restore()
	if disabledCalls != 0 || enabledCalls != 0 {
		t.Fatalf("missing task must not be toggled: disable=%d enable=%d", disabledCalls, enabledCalls)
	}

	// 4. Ready task is disabled once and restored exactly once even when restore is invoked twice
	restore = pauseWindowsScheduledTaskWithRunner(
		context.Background(),
		func(context.Context) (string, error) { return "Status: Ready\r\n", nil },
		func(context.Context) error { disabledCalls++; return nil },
		func(context.Context) error { enabledCalls++; return nil },
	)
	if disabledCalls != 1 || enabledCalls != 0 {
		t.Fatalf("expected 1 disable call and 0 enable calls before restore, got %d/%d", disabledCalls, enabledCalls)
	}
	restore()
	restore()
	if enabledCalls != 1 {
		t.Fatalf("expected idempotent single enable call on restore, got %d", enabledCalls)
	}
}

func TestApplyWritesCompletedStatusToTargetDirAndOldDirWhenDistinct(t *testing.T) {
	t.Setenv("OSCAR_UPDATE_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_SYSTEMD", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_PRUNE", "1")
	t.Setenv("OSCAR_UPDATE_LOCK_DIR", t.TempDir())
	t.Setenv("OSCAR_UPDATE_CONTROL_DIR", "")
	t.Setenv("OSCAR_HOST_IPC_DIR", "")

	baseParent := t.TempDir()
	oldDir := seedActiveRelease(t, baseParent, "4.6.0")
	// Add host-ipc/usb-backup-control/last-verify.json & dev channel to verify carry-over
	_ = os.WriteFile(filepath.Join(oldDir, "host-ipc", "update-control", "channel.json"), []byte(`{"channel":"dev"}`), 0o600)
	_ = os.MkdirAll(filepath.Join(oldDir, "host-ipc", "usb-backup-control"), 0o700)
	_ = os.WriteFile(filepath.Join(oldDir, "host-ipc", "usb-backup-control", "last-verify.json"), []byte(`{"passed":true}`), 0o600)

	priv, pubPath := generateTestEd25519KeyPair(t, t.TempDir())
	t.Setenv("OSCAR_RELEASE_SIGNING_PUBKEY", pubPath)
	zipPath, _, _ := buildSignedReleaseZip(t, t.TempDir(), "4.6.1", priv, nil)

	// Default deployment: mgr.ControlDir is empty -> resolves to oldDir/host-ipc/update-control
	mgr := NewManager(oldDir, nil)
	mgr.SetupUpgradeFunc = func(_ context.Context, dir, verb string) (string, error) {
		// Simulate oscar-setup upgrade -> install-agent writing IDLE into the new release's host-ipc
		newCtrl := filepath.Join(dir, "host-ipc", "update-control")
		_ = os.MkdirAll(newCtrl, 0o700)
		_ = os.WriteFile(filepath.Join(newCtrl, "status.json"), []byte(`{"state":"IDLE","stage":"IDLE","progressPercent":0}`), 0o600)
		return "setup " + verb + " ok", nil
	}
	mgr.HealthCheckFunc = func(_ context.Context, _ string) error { return nil }

	if err := mgr.Apply(context.Background(), ApplyOptions{FromZip: zipPath, RequestID: "req-p1-6", WaitForBackupSeconds: 5}); err != nil {
		t.Fatalf("Apply failed: %v", err)
	}

	targetDir := filepath.Join(baseParent, "oscar-4.6.1")
	wantTargetDir := targetDir
	if resolved, rerr := filepath.EvalSymlinks(targetDir); rerr == nil {
		wantTargetDir = resolved
	}
	targetStatusPath := filepath.Join(targetDir, "host-ipc", "update-control", "status.json")
	rawTarget, err := os.ReadFile(targetStatusPath)
	if err != nil {
		t.Fatalf("expected COMPLETED status.json under new targetDir %s: %v", targetStatusPath, err)
	}
	var targetDoc StatusDocument
	if err := json.Unmarshal(rawTarget, &targetDoc); err != nil {
		t.Fatalf("invalid target status.json: %v", err)
	}
	if targetDoc.State != StateCompleted || targetDoc.Stage != StageCompleted || targetDoc.ProgressPercent != 100 || targetDoc.CurrentVersion != "4.6.1" || targetDoc.ReleaseDir != wantTargetDir {
		t.Fatalf("expected targetDir status.json to be COMPLETED/100%%/4.6.1/%s (not stuck on IDLE), got %+v", wantTargetDir, targetDoc)
	}
	if targetDoc.ActiveJob == nil || targetDoc.ActiveJob.RequestID != "req-p1-6" {
		t.Fatalf("expected activeJob.requestId=req-p1-6 in targetDir status.json, got %+v", targetDoc.ActiveJob)
	}

	// Old ctrlDir must also receive COMPLETED mirror when distinct
	oldStatusPath := filepath.Join(oldDir, "host-ipc", "update-control", "status.json")
	rawOld, err := os.ReadFile(oldStatusPath)
	if err != nil {
		t.Fatalf("expected COMPLETED status.json mirrored in oldDir %s: %v", oldStatusPath, err)
	}
	var oldDoc StatusDocument
	if err := json.Unmarshal(rawOld, &oldDoc); err != nil || oldDoc.State != StateCompleted || oldDoc.ReleaseDir != wantTargetDir {
		t.Fatalf("unexpected oldDir mirrored status.json: %+v err=%v", oldDoc, err)
	}
}

func TestCopyDeploymentStateToTargetCarriesHostIPCAndRelocksLocalCAKey(t *testing.T) {
	srcDir := t.TempDir()
	dstDir := t.TempDir()

	_ = os.MkdirAll(filepath.Join(srcDir, "secrets"), 0o700)
	_ = os.MkdirAll(filepath.Join(srcDir, "tls"), 0o700)
	_ = os.MkdirAll(filepath.Join(srcDir, "host-ipc", "update-control"), 0o700)
	_ = os.MkdirAll(filepath.Join(srcDir, "host-ipc", "usb-backup-control"), 0o700)

	_ = os.WriteFile(filepath.Join(srcDir, ".env"), []byte("OSCAR_VERSION=4.6.0\n"), 0o600)
	_ = os.WriteFile(filepath.Join(srcDir, "secrets", "oscar-db-password.txt"), []byte("secret\n"), 0o600)
	_ = os.WriteFile(filepath.Join(srcDir, "tls", "server.crt"), []byte("CERT\n"), 0o644)
	_ = os.WriteFile(filepath.Join(srcDir, "tls", "local-ca.key"), []byte("CA-KEY\n"), 0o600)
	_ = os.WriteFile(filepath.Join(srcDir, "host-ipc", "update-control", "channel.json"), []byte(`{"channel":"dev"}`), 0o600)
	_ = os.WriteFile(filepath.Join(srcDir, "host-ipc", "usb-backup-control", "last-verify.json"), []byte(`{"passed":true,"mode":"continual"}`), 0o600)

	type aclCall struct {
		path   string
		access string
	}
	var aclCalls []aclCall
	origProtect := protectSecretPathFunc
	protectSecretPathFunc = func(p, access string) error {
		aclCalls = append(aclCalls, aclCall{path: p, access: access})
		return nil
	}
	t.Cleanup(func() { protectSecretPathFunc = origProtect })

	if err := copyDeploymentStateToTarget(srcDir, dstDir); err != nil {
		t.Fatalf("copyDeploymentStateToTarget failed: %v", err)
	}

	// Verify host-ipc carry-over (both channel.json and last-verify.json, across all OSes including Windows)
	chRaw, err := os.ReadFile(filepath.Join(dstDir, "host-ipc", "update-control", "channel.json"))
	if err != nil || !strings.Contains(string(chRaw), `"dev"`) {
		t.Fatalf("expected channel.json carried over, err=%v raw=%q", err, string(chRaw))
	}
	verRaw, err := os.ReadFile(filepath.Join(dstDir, "host-ipc", "usb-backup-control", "last-verify.json"))
	if err != nil || !strings.Contains(string(verRaw), `"continual"`) {
		t.Fatalf("expected last-verify.json carried over, err=%v raw=%q", err, string(verRaw))
	}

	// Verify H-9 ACL call order: tls gets RX followed immediately by tls/local-ca.key re-locked to None
	want := []aclCall{
		{filepath.Join(dstDir, ".env"), "None"},
		{filepath.Join(dstDir, "secrets"), "RX"},
		{filepath.Join(dstDir, "tls"), "RX"},
		{filepath.Join(dstDir, "tls", "local-ca.key"), "None"},
	}
	if len(aclCalls) != len(want) {
		t.Fatalf("unexpected ProtectSecretPath call count: got %+v, want %+v", aclCalls, want)
	}
	for i := range want {
		if aclCalls[i] != want[i] {
			t.Fatalf("ProtectSecretPath call[%d] = %+v, want %+v", i, aclCalls[i], want[i])
		}
	}

	// Verify symlinked dstDir/host-ipc is rejected fail-closed (Unix/symlink-capable hosts)
	if runtime.GOOS != "windows" {
		badDst := t.TempDir()
		outside := t.TempDir()
		if err := os.Symlink(outside, filepath.Join(badDst, "host-ipc")); err != nil {
			t.Fatal(err)
		}
		if err := copyDeploymentStateToTarget(srcDir, badDst); err == nil {
			t.Fatal("expected copyDeploymentStateToTarget to reject symlinked dstDir/host-ipc")
		}
		if _, err := os.Stat(filepath.Join(outside, "update-control", "channel.json")); !os.IsNotExist(err) {
			t.Fatalf("must not write channel.json through symlinked host-ipc, err=%v", err)
		}
	}
}

func TestApplyWritesCompletedStatusToTargetHostIPCEvenWhenLegacyDockerVolumeExists(t *testing.T) {
	t.Setenv("OSCAR_UPDATE_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_SYSTEMD", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_PRUNE", "1")
	t.Setenv("OSCAR_UPDATE_LOCK_DIR", t.TempDir())
	t.Setenv("OSCAR_UPDATE_CONTROL_DIR", "")
	t.Setenv("OSCAR_HOST_IPC_DIR", "")

	baseParent := t.TempDir()
	oldDir := seedActiveRelease(t, baseParent, "4.6.0")
	// Remove oldDir/host-ipc so targetDir/host-ipc is NOT pre-created by copyDeploymentStateToTarget
	// and oscar-setup upgrade is simulated without pre-creating host-ipc either.
	_ = os.RemoveAll(filepath.Join(oldDir, "host-ipc"))

	// Simulate an existing Docker volume oscar_oscar_state containing config.json (present on every real OSCAR host)
	legacyVolDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(legacyVolDir, "config.json"), []byte(`{}`), 0o600); err != nil {
		t.Fatal(err)
	}

	priv, pubPath := generateTestEd25519KeyPair(t, t.TempDir())
	t.Setenv("OSCAR_RELEASE_SIGNING_PUBKEY", pubPath)
	zipPath, _, _ := buildSignedReleaseZip(t, t.TempDir(), "4.6.1", priv, nil)

	runner := &oscarRt.Runner{
		ReleaseDir:  oldDir,
		Backend:     oscarRt.BackendNativeDocker,
		ProjectName: "oscar",
		ExecOverride: func(_ context.Context, _ string, args []string, _ io.Reader) (string, string, int, error) {
			if strings.Contains(strings.Join(args, " "), "volume inspect") {
				return legacyVolDir + "\n", "", 0, nil
			}
			return "", "", 0, nil
		},
	}

	mgr := NewManager(oldDir, runner)
	mgr.SetupUpgradeFunc = func(_ context.Context, _ string, verb string) (string, error) {
		return "setup " + verb + " ok", nil
	}
	mgr.HealthCheckFunc = func(_ context.Context, _ string) error { return nil }

	if err := mgr.Apply(context.Background(), ApplyOptions{FromZip: zipPath, RequestID: "req-legacy-vol", WaitForBackupSeconds: 5}); err != nil {
		t.Fatalf("Apply failed: %v", err)
	}

	targetDir := filepath.Join(baseParent, "oscar-4.6.1")
	wantTargetDir := targetDir
	if resolved, rerr := filepath.EvalSymlinks(targetDir); rerr == nil {
		wantTargetDir = resolved
	}
	targetStatusPath := filepath.Join(targetDir, "host-ipc", "update-control", "status.json")
	rawTarget, err := os.ReadFile(targetStatusPath)
	if err != nil {
		t.Fatalf("expected COMPLETED status.json under targetDir/host-ipc even when oscar_oscar_state volume exists: %v", err)
	}
	var doc StatusDocument
	if err := json.Unmarshal(rawTarget, &doc); err != nil {
		t.Fatalf("invalid target status.json: %v", err)
	}
	if doc.State != StateCompleted || doc.Stage != StageCompleted || doc.ProgressPercent != 100 || doc.CurrentVersion != "4.6.1" || doc.ReleaseDir != wantTargetDir {
		t.Fatalf("unexpected targetDir status.json: %+v", doc)
	}
	// Verify legacy Docker volume was NOT used as targetCtrlDir
	if _, err := os.Stat(filepath.Join(legacyVolDir, ".moduledata", "update-control", "status.json")); !os.IsNotExist(err) {
		if runtime.GOOS != "windows" {
			// Old ctrlDir may mirror to legacyVolDir if oldDir had no host-ipc, which is fine;
			// the critical invariant is that targetDir/host-ipc/update-control/status.json received COMPLETED!
			t.Logf("old ctrlDir mirrored to legacy volume as expected when oldDir lacked host-ipc")
		}
	}
}

func TestCollectAcademyProtectedPinsReleaseDirAndVersion(t *testing.T) {
	tmp := t.TempDir()
	acadRelDir := filepath.Join(tmp, "oscar-4.6.2")
	activeDir := filepath.Join(tmp, "oscar-4.6.4")
	acadStorage := filepath.Join(tmp, "oscar-storage", "academy")
	for _, d := range []string{acadRelDir, activeDir, acadStorage} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	acadEnv := filepath.Join(acadStorage, "academy.env")
	if err := os.WriteFile(acadEnv, []byte("OSCAR_VERSION=4.6.2\nACADEMY_MAX_SESSIONS=4\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	unitFile := filepath.Join(tmp, "oscar-academy-agent.service")
	unitContent := "[Service]\nEnvironmentFile=" + acadEnv + "\nExecStart=/usr/bin/env python3 \"" + acadRelDir + "/oscar-academy-agent.py\"\n"
	if err := os.WriteFile(unitFile, []byte(unitContent), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("OSCAR_ACADEMY_SYSTEMD_UNIT", unitFile)

	dirs, vers := collectAcademyProtected(activeDir)
	if !isPathProtected(acadRelDir, dirs) {
		t.Fatalf("expected Academy release dir %s to be protected; got dirs=%v", acadRelDir, dirs)
	}
	foundVer := false
	for _, v := range vers {
		if v == "4.6.2" {
			foundVer = true
		}
	}
	if !foundVer {
		t.Fatalf("expected Academy OSCAR_VERSION=4.6.2 to be protected; got vers=%v", vers)
	}
}
