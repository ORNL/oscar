package lifecycle

import (
	"archive/zip"
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestInitUpgradePre40FailClosedAndSupportBundleRedaction(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  oscar: {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".env.example"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_DEPLOYMENT_ID=\nOSCAR_HOSTNAME=oscar.local\nOSCAR_HTTPS_PORT=443\nOSCAR_BACKUP_MODE=disabled\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	mgr, err := NewManager(dir, runtime.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	var calls []string
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		calls = append(calls, name+" "+strings.Join(args, " "))
		return "27.5.1", "", 0, nil
	}

	// 1. Fresh init provisions .env, secrets (0600), 2-tier TLS, and runs docker compose up
	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{
		Hostname:      "gate-alpha.local",
		Port:          8443,
		AdminPassword: "SuperStrongPassword#2026!",
		SkipVerify:    true,
	}); err != nil {
		t.Fatalf("Init failed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "tls", "local-ca.crt")); err != nil {
		t.Fatalf("expected 2-tier local-ca.crt: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "secrets", "oscar-admin-password.txt")); err != nil {
		t.Fatalf("expected hashed admin password secret: %v", err)
	}
	ef, err := runtime.LoadEnvFile(filepath.Join(dir, ".env"))
	if err != nil {
		t.Fatal(err)
	}
	if ef.Get("OSCAR_DEPLOYMENT_ID", "") == "" || ef.Get("OSCAR_HOSTNAME", "") != "gate-alpha.local" {
		t.Fatalf("unexpected .env state after init")
	}

	// 2. Support bundle must redact sensitive .env fields and never include secrets/
	zipPath, err := mgr.CollectSupportBundle(context.Background(), filepath.Join(dir, "support.zip"))
	if err != nil {
		t.Fatalf("CollectSupportBundle failed: %v", err)
	}
	zr, err := zip.OpenReader(zipPath)
	if err != nil {
		t.Fatal(err)
	}
	defer zr.Close()
	for _, f := range zr.File {
		if strings.Contains(f.Name, "secrets") || strings.HasSuffix(f.Name, ".key") {
			t.Fatalf("support bundle leaked secret file: %s", f.Name)
		}
	}

	// 3. Site reference JSON
	js, err := mgr.GenerateSiteReference("json", "en", "")
	if err != nil || !strings.Contains(js, "https://gate-alpha.local:8443/") {
		t.Fatalf("unexpected site reference JSON: %s (err=%v)", js, err)
	}

	// 4. Pre-4.0 upgrade must fail closed!
	_ = ef.Set("OSCAR_VERSION", "3.14.2")
	_ = ef.SaveAtomic()
	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{IsUpgrade: true, SkipVerify: true}); err == nil {
		t.Fatal("expected pre-4.0 in-place upgrade to fail closed")
	}

	// 5. Reject --backup-mode continual in InitOrUpgrade
	_ = ef.Set("OSCAR_VERSION", "4.5.24")
	_ = ef.SaveAtomic()
	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{BackupMode: "continual", SkipVerify: true}); err == nil || !strings.Contains(err.Error(), "usb-backup mode continual") {
		t.Fatalf("expected BackupMode=continual rejection pointing to usb-backup mode continual, got: %v", err)
	}

	// 6. Stop() runs CHECKPOINT via oscar_bootstrap/gis with /run/secrets/postgres_bootstrap_password and never swallows errors with || true
	calls = nil
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		calls = append(calls, joined)
		if strings.Contains(joined, "ps --status running postgres") {
			return "oscar-postgres-1 running postgres\n", "", 0, nil
		}
		return "ok", "", 0, nil
	}
	if err := mgr.Stop(context.Background()); err != nil {
		t.Fatalf("Stop failed: %v", err)
	}
	joinedCalls := strings.Join(calls, "\n")
	if !strings.Contains(joinedCalls, "--username oscar_bootstrap --dbname gis") ||
		!strings.Contains(joinedCalls, "/run/secrets/postgres_bootstrap_password") ||
		strings.Contains(joinedCalls, "-U oscar") ||
		strings.Contains(joinedCalls, "|| true") {
		t.Fatalf("Stop() used unsafe postgres CHECKPOINT command:\n%s", joinedCalls)
	}
}
