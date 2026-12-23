package imager

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestDetectLocalInstallationJSONAndMessages(t *testing.T) {
	// 1. Empty directory -> not installed
	emptyDir := t.TempDir()
	stEmpty := DetectLocalInstallation(emptyDir)
	if stEmpty.Installed || stEmpty.UpgradeEligible {
		t.Fatalf("expected empty dir to report not installed, got %+v", stEmpty)
	}

	// 2. Existing OSCAR 4.5.24 installation -> upgradeEligible=true + JSON uses installedVersion & message
	root4 := t.TempDir()
	rel4 := filepath.Join(root4, "oscar-4.5.24")
	if err := os.MkdirAll(filepath.Join(rel4, "tls"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(rel4, ".env"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_HOSTNAME=portal.local\nOSCAR_HTTPS_PORT=8443\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(rel4, "tls", "server.crt"), []byte("-----BEGIN CERTIFICATE-----\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	st4 := DetectLocalInstallation(root4)
	if !st4.Installed || !st4.UpgradeEligible || st4.InstalledVersion != "4.5.24" || st4.InstallDir != rel4 {
		t.Fatalf("unexpected 4.x status: %+v", st4)
	}
	if !strings.Contains(st4.Message, "4.5.24") || !strings.Contains(st4.Message, ".env") {
		t.Fatalf("expected descriptive upgrade message, got %q", st4.Message)
	}
	rawJSON, err := json.Marshal(st4)
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(rawJSON, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded["installedVersion"] != "4.5.24" {
		t.Fatalf("JSON missing installedVersion=4.5.24: %s", string(rawJSON))
	}
	if _, hasStale := decoded["currentVersion"]; hasStale {
		t.Fatalf("JSON must not emit stale currentVersion field: %s", string(rawJSON))
	}
	if msg, ok := decoded["message"].(string); !ok || msg == "" {
		t.Fatalf("JSON missing non-empty message field: %s", string(rawJSON))
	}

	// 3. Existing legacy pre-4.0 installation -> upgradeEligible=false + explicit message
	root3 := t.TempDir()
	rel3 := filepath.Join(root3, "oscar-3.14.2")
	if err := os.MkdirAll(rel3, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(rel3, ".env"), []byte("OSCAR_VERSION=3.14.2\nOSCAR_HOSTNAME=legacy.local\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	st3 := DetectLocalInstallation(root3)
	if !st3.Installed || st3.UpgradeEligible || st3.InstalledVersion != "3.14.2" {
		t.Fatalf("unexpected 3.x status: %+v", st3)
	}
	if !strings.Contains(st3.Message, "pre-4.0.0") || !strings.Contains(st3.Message, "3.14.2") {
		t.Fatalf("expected pre-4.0.0 rejection message, got %q", st3.Message)
	}

	// 4. Numeric semver ordering: oscar-4.5.23 MUST win over oscar-4.5.9 (never lexicographical '9' > '2'),
	//    and an uninitialized or partial-init oscar-4.5.24 dir (.env + empty secrets/ without certs/db-pw) must be skipped.
	rootMulti := t.TempDir()
	for _, ver := range []string{"4.5.9", "4.5.23", "4.5.2"} {
		d := filepath.Join(rootMulti, "oscar-"+ver)
		if err := os.MkdirAll(filepath.Join(d, "secrets"), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(d, ".env"), []byte("OSCAR_VERSION="+ver+"\nOSCAR_HOSTNAME=site.local\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(d, "secrets", "oscar-db-password.txt"), []byte("initialized-db-secret\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	// Partial failed init with .env + empty secrets/ must NOT shadow initialized 4.5.23 or wedge retries into upgrade!
	partialDir := filepath.Join(rootMulti, "oscar-4.5.24")
	if err := os.MkdirAll(filepath.Join(partialDir, "secrets"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(partialDir, ".env"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_HOSTNAME=site.local\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	stMulti := DetectLocalInstallation(rootMulti)
	if !stMulti.Installed || stMulti.InstalledVersion != "4.5.23" || !strings.HasSuffix(stMulti.InstallDir, "oscar-4.5.23") {
		t.Fatalf("expected numeric semver to pick 4.5.23 over 4.5.9 and skip partial-init 4.5.24, got %+v", stMulti)
	}
	// Standalone partial-init directory must report Installed=false so retry runs fresh init cleanly.
	stPartial := DetectLocalInstallation(partialDir)
	if stPartial.Installed || stPartial.UpgradeEligible {
		t.Fatalf("expected partial-init dir (.env + empty secrets/) to report not installed, got %+v", stPartial)
	}

	// 5. Lima VM probe output parser ranks semver descending and sets runtime=lima
	limaRaw := "__OSCAR_DIR__=/srv/oscar/oscar-4.5.9\nOSCAR_VERSION=4.5.9\nOSCAR_HOSTNAME=mac.local\n__OSCAR_NEXT__\n__OSCAR_DIR__=/srv/oscar/oscar-4.5.23\nOSCAR_VERSION=4.5.23\nOSCAR_HOSTNAME=mac.local\nOSCAR_HTTPS_PORT=8443\n"
	stLima, ok := parseLimaProbeOutput(limaRaw)
	if !ok || !stLima.Installed || stLima.InstalledVersion != "4.5.23" || stLima.Runtime != "lima" || stLima.InstallDir != "/srv/oscar/oscar-4.5.23" {
		t.Fatalf("unexpected parseLimaProbeOutput result: ok=%v st=%+v", ok, stLima)
	}
}

func TestStageUpgradeCredentialsPermissionsAndSymlinkRefusal(t *testing.T) {
	tmp := t.TempDir()
	oldDir := filepath.Join(tmp, "oscar-4.5.23")
	newDir := filepath.Join(tmp, "oscar-4.5.24")

	for _, d := range []string{
		filepath.Join(oldDir, "secrets"),
		filepath.Join(oldDir, "tls"),
		filepath.Join(oldDir, "host-ipc", "update-control"),
		filepath.Join(oldDir, "host-ipc", "usb-backup-control"),
		newDir,
	} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(oldDir, ".env"), []byte("OSCAR_VERSION=4.5.23\nOSCAR_HOSTNAME=gate01.local\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(oldDir, ".oscar-init-state"), []byte("initialized=true\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(oldDir, "secrets", "oscar-db-password.txt"), []byte("db-secret-value\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(oldDir, "tls", "server.crt"), []byte("CERT-DATA\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(oldDir, "tls", "local-ca.key"), []byte("CA-KEY-DATA\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(oldDir, "host-ipc", "update-control", "channel.json"), []byte(`{"channel":"dev"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(oldDir, "host-ipc", "update-control", "request.json"), []byte(`{"stale":true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(oldDir, "host-ipc", "usb-backup-control", "last-verify.json"), []byte(`{"status":"ok"}`), 0o600); err != nil {
		t.Fatal(err)
	}

	if err := stageUpgradeCredentials(oldDir, newDir); err != nil {
		t.Fatalf("stageUpgradeCredentials failed: %v", err)
	}

	// Verify exact content and private 0600/0700 permissions (and that stale request.json was NOT copied!)
	checks := map[string]string{
		".env":                                   "OSCAR_VERSION=4.5.23\nOSCAR_HOSTNAME=gate01.local\n",
		".oscar-init-state":                      "initialized=true\n",
		"secrets/oscar-db-password.txt":          "db-secret-value\n",
		"tls/server.crt":                         "CERT-DATA\n",
		"tls/local-ca.key":                       "CA-KEY-DATA\n",
		"host-ipc/update-control/channel.json":   `{"channel":"dev"}`,
		"host-ipc/usb-backup-control/last-verify.json": `{"status":"ok"}`,
	}
	if _, err := os.Stat(filepath.Join(newDir, "host-ipc", "update-control", "request.json")); !os.IsNotExist(err) {
		t.Fatal("stale host-ipc/update-control/request.json MUST NOT be copied into new release dir")
	}
	for rel, want := range checks {
		p := filepath.Join(newDir, filepath.FromSlash(rel))
		got, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("missing staged file %s: %v", rel, err)
		}
		if string(got) != want {
			t.Fatalf("staged file %s content mismatch: got %q, want %q", rel, string(got), want)
		}
		if runtime.GOOS != "windows" {
			fi, err := os.Lstat(p)
			if err != nil {
				t.Fatal(err)
			}
			if fi.Mode().Perm() != 0o600 {
				t.Fatalf("staged file %s must have mode 0600, got %04o", rel, fi.Mode().Perm())
			}
		}
	}
	if runtime.GOOS != "windows" {
		for _, sub := range []string{"secrets", "tls"} {
			fi, err := os.Lstat(filepath.Join(newDir, sub))
			if err != nil {
				t.Fatal(err)
			}
			if fi.Mode().Perm() != 0o700 {
				t.Fatalf("staged dir %s must have mode 0700, got %04o", sub, fi.Mode().Perm())
			}
		}
	}

	if runtime.GOOS == "windows" {
		return
	}

	// Symlinks inside secrets/ or .env or destination must be strictly refused!
	sentinel := filepath.Join(tmp, "sentinel.txt")
	if err := os.WriteFile(sentinel, []byte("DO-NOT-TOUCH"), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. Source symlink inside secrets/
	badSecTarget := filepath.Join(tmp, "dst-bad-sec")
	_ = os.MkdirAll(badSecTarget, 0o755)
	_ = os.Symlink(sentinel, filepath.Join(oldDir, "secrets", "evil-link.txt"))
	if err := stageUpgradeCredentials(oldDir, badSecTarget); err == nil {
		t.Fatal("expected symlink inside source secrets/ to be rejected")
	}
	_ = os.Remove(filepath.Join(oldDir, "secrets", "evil-link.txt"))

	// 2. Destination symlink at .env
	badDstEnv := filepath.Join(tmp, "dst-bad-env")
	_ = os.MkdirAll(badDstEnv, 0o755)
	_ = os.Symlink(sentinel, filepath.Join(badDstEnv, ".env"))
	if err := stageUpgradeCredentials(oldDir, badDstEnv); err == nil {
		t.Fatal("expected symlinked destination .env to be rejected")
	}
	if got, _ := os.ReadFile(sentinel); string(got) != "DO-NOT-TOUCH" {
		t.Fatal("sentinel file was mutated through symlinked destination .env!")
	}
}
