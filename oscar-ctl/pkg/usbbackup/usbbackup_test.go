package usbbackup

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestUSBBackupMtimeDeltaVerifyAndRestore(t *testing.T) {
	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "release")
	srcDir := filepath.Join(tmp, "archive")
	mntDir := filepath.Join(tmp, "usb")
	restoreDir := filepath.Join(tmp, "restored")
	keyPath := filepath.Join(relDir, "secrets", "backup-key.txt")

	_ = os.MkdirAll(srcDir, 0o755)
	_ = os.MkdirAll(mntDir, 0o755)
	if err := oscarRt.WriteSecretFile(keyPath, "usb-hmac-secret-key-2026"); err != nil {
		t.Fatal(err)
	}

	f1 := filepath.Join(srcDir, "2026", "file1.parquet")
	_ = os.MkdirAll(filepath.Dir(f1), 0o755)
	_ = os.WriteFile(f1, []byte("PAR1-alpha"), 0o644)
	past := time.Now().UTC().Add(-5 * time.Second)
	_ = os.Chtimes(f1, past, past)

	eng := NewEngine(relDir, srcDir, mntDir, keyPath)
	if _, err := eng.SetMode("continual"); err != nil {
		t.Fatal(err)
	}

	// Snapshot 1 picks up file1.parquet
	s1, err := eng.SyncDelta()
	if err != nil || len(s1.DeltaFiles) != 1 {
		t.Fatalf("expected 1 file in snapshot 1, got %+v err=%v", s1, err)
	}

	// Snapshot 2 with no mtime changes picks up 0 files (O(delta)!)
	time.Sleep(15 * time.Millisecond)
	s2, err := eng.SyncDelta()
	if err != nil || len(s2.DeltaFiles) != 0 {
		t.Fatalf("expected 0 delta files when nothing modified, got %+v err=%v", s2, err)
	}

	// Add file2.parquet -> Snapshot 3 picks up ONLY file2.parquet
	time.Sleep(15 * time.Millisecond)
	f2 := filepath.Join(srcDir, "2026", "file2.parquet")
	_ = os.WriteFile(f2, []byte("PAR1-beta"), 0o644)
	s3, err := eng.SyncDelta()
	if err != nil || len(s3.DeltaFiles) != 1 {
		t.Fatalf("expected 1 delta file in snapshot 3, got %+v err=%v", s3, err)
	}

	// Deep verify + restore
	nSnaps, err := eng.VerifyCarrier(true)
	if err != nil || nSnaps != 3 {
		t.Fatalf("VerifyCarrier failed: nSnaps=%d err=%v", nSnaps, err)
	}
	restored, err := eng.Restore(restoreDir, "RESTORE")
	if err != nil || restored != 2 {
		t.Fatalf("Restore failed: restored=%d err=%v", restored, err)
	}
	got, err := os.ReadFile(filepath.Join(restoreDir, "2026", "file2.parquet"))
	if err != nil || string(got) != "PAR1-beta" {
		t.Fatalf("unexpected restored content: %q err=%v", string(got), err)
	}
}
