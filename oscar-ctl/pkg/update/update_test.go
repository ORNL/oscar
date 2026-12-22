package update

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCompareSemverAndPre40Gate(t *testing.T) {
	if CompareSemver("4.5.24", "4.5.21") <= 0 {
		t.Fatal("expected 4.5.24 > 4.5.21")
	}
	if CompareSemver("4.5.24", "4.5.24-rc.1") <= 0 {
		t.Fatal("expected final release > rc prerelease")
	}
	if CompareSemver("4.5.20", "4.5.20") != 0 {
		t.Fatal("expected equal versions to return 0")
	}

	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=3.14.0\n"), 0o600)
	mgr := NewManager(dir, nil)
	if _, err := mgr.Apply(context.Background(), ApplyOptions{Version: "4.5.24", DryRun: true}); err == nil {
		t.Fatal("expected pre-4.0 current installation to be blocked from in-place update")
	}

	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=4.5.21\n"), 0o600)
	msg, err := mgr.Apply(context.Background(), ApplyOptions{Version: "4.5.24", DryRun: true})
	if err != nil || !strings.Contains(msg, "4.5.21 -> 4.5.24") {
		t.Fatalf("unexpected dry-run message: %q err=%v", msg, err)
	}

	// Local archive without detached .sig MUST fail closed (never silently skip Ed25519 verification!)
	unsignedZip := filepath.Join(dir, "oscar-4.5.24.zip")
	_ = os.WriteFile(unsignedZip, []byte("PK\x05\x06"+strings.Repeat("\x00", 18)), 0o644)
	if _, err := mgr.Apply(context.Background(), ApplyOptions{FromArchive: unsignedZip, DryRun: true}); err == nil || !strings.Contains(err.Error(), "signature required") {
		t.Fatalf("expected missing .sig on local archive to fail closed, got: %v", err)
	}
}
