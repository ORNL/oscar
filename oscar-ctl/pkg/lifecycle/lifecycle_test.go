package lifecycle

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"testing"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
)

func seedConfiguredRelease(t *testing.T) (*Manager, string) {
	t.Helper()
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  oscar: {}\n  gateway: {}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte(
		"OSCAR_VERSION=4.6.0\n"+
			"OSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555\n"+
			"OSCAR_HOSTNAME=gate-alpha.local\n"+
			"OSCAR_HTTPS_PORT=8443\n"+
			"OSCAR_BACKUP_MODE=disabled\n"+
			"OSCAR_SECRETS_DIR=./secrets\n"+
			"OSCAR_TLS_DIR=./tls\n",
	), 0o600)
	_ = os.MkdirAll(filepath.Join(dir, "secrets"), 0o700)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "oscar-admin-password.txt"), []byte("admin-pw\n"), 0o600)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "oscar-db-password.txt"), []byte("db-pw\n"), 0o600)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "postgres-bootstrap-password.txt"), []byte("pg-pw\n"), 0o600)
	if _, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:     filepath.Join(dir, "tls"),
		CommonName: "gate-alpha.local",
		KeyBits:    2048,
	}); err != nil {
		t.Fatal(err)
	}
	mgr, err := NewManager(dir, runtime.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	mgr.IsAdminFunc = func() bool { return true }
	mgr.AllowDarwinTest = true
	return mgr, dir
}

func TestInitUpgradePre40FailClosedAndBackupModeGuard(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  oscar: {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".env.example"), []byte("OSCAR_VERSION=4.6.0\nOSCAR_DEPLOYMENT_ID=\nOSCAR_HOSTNAME=oscar.local\nOSCAR_HTTPS_PORT=443\nOSCAR_BACKUP_MODE=disabled\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	mgr, err := NewManager(dir, runtime.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	mgr.Runner.ExecOverride = func(_ context.Context, _ string, _ []string, _ io.Reader) (string, string, int, error) {
		return "27.5.1", "", 0, nil
	}

	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{
		Hostname:      "gate-alpha.local",
		Port:          8443,
		AdminPassword: "SuperStrongPassword#2026!",
		SkipVerify:    true,
	}); err != nil {
		t.Fatalf("Init failed: %v", err)
	}
	ef, err := runtime.LoadEnvFile(filepath.Join(dir, ".env"))
	if err != nil {
		t.Fatal(err)
	}
	if ef.Get("OSCAR_DEPLOYMENT_ID", "") == "" || ef.Get("OSCAR_HOSTNAME", "") != "gate-alpha.local" {
		t.Fatalf("unexpected .env state after init")
	}

	// Pre-4.0 upgrade must fail closed!
	_ = ef.Set("OSCAR_VERSION", "3.14.2")
	_ = ef.SaveAtomic()
	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{IsUpgrade: true, SkipVerify: true}); err == nil {
		t.Fatal("expected pre-4.0 in-place upgrade to fail closed")
	}

	// Reject --backup-mode continual in InitOrUpgrade
	_ = ef.Set("OSCAR_VERSION", "4.6.0")
	_ = ef.SaveAtomic()
	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{BackupMode: "continual", SkipVerify: true}); err == nil || !strings.Contains(err.Error(), "usb-backup mode continual") {
		t.Fatalf("expected BackupMode=continual rejection pointing to usb-backup mode continual, got: %v", err)
	}
}

func TestWave2CCheckAndLogs(t *testing.T) {
	mgr, dir := seedConfiguredRelease(t)
	var seenArgs []string
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		seenArgs = append(seenArgs, joined)
		if strings.Contains(joined, "info --format") {
			return "27.5.1", "", 0, nil
		}
		if strings.Contains(joined, " logs ") {
			return "oscar log sample\n", "", 0, nil
		}
		return "", "", 0, nil
	}

	// 1. Check report & human parity
	rep := mgr.Check(context.Background())
	if !rep.OK || !rep.Configured || !rep.DockerAvailable || rep.BundleVerification != "not an offline bundle" {
		t.Fatalf("unexpected CheckReport: %+v", rep)
	}
	human := FormatCheckReport(rep)
	for _, want := range []string{"Administrator: true", "Docker CLI: true", "Docker ready: true", "Offline bundle: false", "Bundle verification: not an offline bundle", "Configured: true"} {
		if !strings.Contains(human, want) {
			t.Fatalf("FormatCheckReport missing %q:\n%s", want, human)
		}
	}

	// 2. Logs: "all" omits service name, specific service forwards it, invalid service/tail rejected
	var logOut bytes.Buffer
	if err := mgr.Logs(context.Background(), LogsOptions{Service: "all", Tail: 150}, &logOut, io.Discard); err != nil {
		t.Fatalf("Logs(all) failed: %v", err)
	}
	if !strings.Contains(logOut.String(), "oscar log sample") {
		t.Fatalf("unexpected logs output: %q", logOut.String())
	}
	lastCall := seenArgs[len(seenArgs)-1]
	if strings.HasSuffix(lastCall, " all") || !strings.Contains(lastCall, "--tail 150") {
		t.Fatalf("Logs(all) must omit 'all' service arg: %s", lastCall)
	}
	if err := mgr.Logs(context.Background(), LogsOptions{Service: "oscar", Tail: 50, Follow: true}, &logOut, io.Discard); err != nil {
		t.Fatalf("Logs(oscar) failed: %v", err)
	}
	if !strings.HasSuffix(seenArgs[len(seenArgs)-1], "--tail 50 --follow oscar") {
		t.Fatalf("unexpected Logs(oscar) call: %s", seenArgs[len(seenArgs)-1])
	}
	if err := mgr.Logs(context.Background(), LogsOptions{Service: "bash", Tail: 50}, &logOut, io.Discard); err == nil {
		t.Fatal("expected invalid service 'bash' to fail")
	}
	if err := mgr.Logs(context.Background(), LogsOptions{Service: "oscar", Tail: 20000}, &logOut, io.Discard); err == nil {
		t.Fatal("expected out-of-range tail 20000 to fail")
	}
	_ = dir
}

func TestWave2CSiteReferenceSandboxedAndOfflineGuard(t *testing.T) {
	mgr, dir := seedConfiguredRelease(t)
	_ = os.WriteFile(filepath.Join(dir, "SHA256SUMS"), []byte("dummy\n"), 0o644)
	_ = os.MkdirAll(filepath.Join(dir, "host-health"), 0o755)
	_ = os.MkdirAll(filepath.Join(dir, "ups"), 0o755)

	var dockerCmd string
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		if strings.Contains(joined, "image inspect oscar:4.6.0") {
			return "sha256:ok", "", 0, nil
		}
		if strings.Contains(joined, "SiteReferenceCli") {
			dockerCmd = joined
			return "<html><body>OSCAR 4-Level Reference</body></html>\n", "", 0, nil
		}
		return "", "", 0, nil
	}

	// 1. Refuse writing inside offline bundle ReleaseDir when SHA256SUMS exists
	if _, err := mgr.ExportSiteReference(context.Background(), SiteReferenceOptions{
		Format:     "html",
		Lang:       "en",
		OutputPath: filepath.Join(dir, "inside-bundle.html"),
	}); err == nil || !strings.Contains(err.Error(), "SHA256SUMS") {
		t.Fatalf("expected offline bundle SHA256SUMS output-path refusal, got: %v", err)
	}

	// 2. Valid output outside ReleaseDir executes sandboxed SiteReferenceCli and writes atomically
	outFile := filepath.Join(t.TempDir(), "site-ref.html")
	res, err := mgr.ExportSiteReference(context.Background(), SiteReferenceOptions{
		Format:     "html",
		Lang:       "es",
		OutputPath: outFile,
	})
	if err != nil {
		t.Fatalf("ExportSiteReference failed: %v", err)
	}
	for _, must := range []string{"--network none", "--read-only", "--cap-drop ALL", "--security-opt no-new-privileges", "oscar_oscar_state:/var/lib/oscar:ro", "SiteReferenceCli", "--format html", "--lang es", "--version 4.6.0"} {
		if !strings.Contains(dockerCmd, must) {
			t.Fatalf("SiteReferenceCli docker command missing %q:\n%s", must, dockerCmd)
		}
	}
	raw, err := os.ReadFile(res.OutputPath)
	if err != nil || !strings.Contains(string(raw), "OSCAR 4-Level Reference") {
		t.Fatalf("unexpected site reference file content: %q err=%v", string(raw), err)
	}
}

func TestWave2CResetAdminPasswordSecurityAndLiveToOfflineFallback(t *testing.T) {
	// 1. PR #62 fail-fast argv password rejection
	for _, bad := range [][]string{
		{"--password", "secret"},
		{"--password=secret"},
		{"-Password", "secret"},
		{"--new-password", "secret"},
	} {
		if err := CheckResetPasswordArgvSecurity(bad); err == nil {
			t.Fatalf("expected argv password rejection for %v", bad)
		}
	}

	mgr, _ := seedConfiguredRelease(t)

	// 2. Block svc-fed-* federation service users
	if _, err := mgr.ResetAdminPassword(context.Background(), ResetPasswordOptions{
		User:          "svc-fed-portal",
		PasswordStdin: true,
		Stdin:         strings.NewReader("StrongBreakGlass#2026!\n"),
	}); err == nil || !strings.Contains(err.Error(), "federation service user") {
		t.Fatalf("expected svc-fed-* rejection, got: %v", err)
	}

	// 3. Reject < 14 char password
	if _, err := mgr.ResetAdminPassword(context.Background(), ResetPasswordOptions{
		User:          "admin",
		PasswordStdin: true,
		Stdin:         strings.NewReader("shortpw\n"),
	}); err == nil || !strings.Contains(err.Error(), "14 characters") {
		t.Fatalf("expected <14 char rejection, got: %v", err)
	}

	// 4. Live -> race-safe offline fallback when oscar stops between ps and apply-live
	oscarRunningCalls := 0
	var calls []string
	var stdinSeen string
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, stdin io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		calls = append(calls, joined)
		if stdin != nil {
			b, _ := io.ReadAll(stdin)
			stdinSeen = string(b)
		}
		if strings.Contains(joined, "volume inspect") {
			return "oscar|11111111-2222-4333-8444-555555555555\n", "", 0, nil
		}
		if strings.Contains(joined, "ps --status running oscar") {
			oscarRunningCalls++
			if oscarRunningCalls == 1 {
				return "oscar-oscar-1 running oscar\n", "", 0, nil
			}
			return "", "", 0, nil
		}
		if strings.Contains(joined, "BreakGlassAdminResetTool apply-live") {
			return "", "container stopped", 1, errors.New("exit 1")
		}
		if strings.Contains(joined, "image inspect oscar:4.6.0") {
			return "sha256:ok", "", 0, nil
		}
		if strings.Contains(joined, "BreakGlassAdminResetTool apply-offline") {
			return `{"mode":"offline","revokedSessions":3}` + "\n", "", 0, nil
		}
		return "", "", 0, nil
	}

	res, err := mgr.ResetAdminPassword(context.Background(), ResetPasswordOptions{
		User:          "admin",
		PasswordStdin: true,
		MustChange:    true,
		Stdin:         strings.NewReader("StrongBreakGlass#2026!\n"),
		Stderr:        io.Discard,
	})
	if err != nil {
		t.Fatalf("ResetAdminPassword fallback failed: %v", err)
	}
	if res.Mode != "offline" || res.RevokedSessions != 3 || res.User != "admin" {
		t.Fatalf("unexpected reset result: %+v", res)
	}
	if stdinSeen != "StrongBreakGlass#2026!\n" {
		t.Fatalf("expected password piped on stdin, got %q", stdinSeen)
	}
	joinedCalls := strings.Join(calls, "\n")
	if !strings.Contains(joinedCalls, "apply-live") || !strings.Contains(joinedCalls, "apply-offline") || !strings.Contains(joinedCalls, "--must-change") {
		t.Fatalf("expected live -> offline fallback with --must-change:\n%s", joinedCalls)
	}
	for _, c := range calls {
		if strings.Contains(c, "StrongBreakGlass") {
			t.Fatalf("SECURITY VIOLATION: password leaked into argv: %s", c)
		}
	}

	// 5. Non-root RefreshTLS fails closed BEFORE mutating tls/
	if goruntime.GOOS != "windows" && os.Geteuid() != 0 {
		t.Setenv("OSCAR_LIFECYCLE_ALLOW_NONROOT", "")
		mgr.IsAdminFunc = nil
		if _, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
			Hostname:          "gate-alpha.local",
			NoAutoNetworkSANs: true,
			SkipHostsEntry:    true,
		}); err == nil || !strings.Contains(err.Error(), "root privileges") {
			t.Fatalf("expected non-root RefreshTLS to fail closed, got: %v", err)
		}
	}
}
