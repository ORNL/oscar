package storage

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestBackupVerifyTamperDetectionAndParallelArchiveVerify(t *testing.T) {
	dir := t.TempDir()
	backupDir := filepath.Join(dir, "backups")
	archiveDir := filepath.Join(dir, "archive")
	gen1 := "11111111-2222-4333-8444-555555555555"
	if err := os.MkdirAll(filepath.Join(archiveDir, gen1), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(archiveDir, gen1, "part-000.parquet"), []byte("PAR1test"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(archiveDir, "dailyfiles"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(archiveDir, "dailyfiles", "legacy.dat"), []byte("old"), 0o644); err != nil {
		t.Fatal(err)
	}

	if err := oscarRt.WriteSecretFile(filepath.Join(dir, "secrets", "backup-key.txt"), "super-secret-hmac-key-0123456789"); err != nil {
		t.Fatal(err)
	}
	ef, _ := oscarRt.LoadEnvFile(filepath.Join(dir, ".env"))
	_ = ef.Set("OSCAR_VERSION", "4.5.24")
	_ = ef.Set("OSCAR_DEPLOYMENT_ID", "dep-001")
	_ = ef.Set("OSCAR_BACKUP_MODE", "disabled")
	_ = ef.Set("OSCAR_BACKUP_DIR", backupDir)
	_ = ef.Set("OSCAR_ARCHIVE_DIR", archiveDir)
	_ = ef.SaveAtomic()

	mgr, err := NewManager(dir, nil)
	if err != nil {
		t.Fatal(err)
	}

	// Disabled mode must fail with exact platform guidance
	if _, err := mgr.CreateBackup(context.Background()); err == nil || !strings.Contains(err.Error(), "OSCAR backups are disabled.") {
		t.Fatalf("expected disabled-backup guidance, got: %v", err)
	}

	// Enable single mode and run backup + verify
	_ = ef.Set("OSCAR_BACKUP_MODE", "single")
	_ = ef.SaveAtomic()

	man, err := mgr.CreateBackup(context.Background())
	if err != nil {
		t.Fatalf("CreateBackup failed: %v", err)
	}
	if man.ArchiveGenerationCount != 1 {
		t.Fatalf("expected 1 archive generation, got %d", man.ArchiveGenerationCount)
	}
	if _, err := mgr.VerifyBackup(man.BackupID); err != nil {
		t.Fatalf("VerifyBackup failed: %v", err)
	}

	// Tampering with archive-generation-ids.txt must fail verification!
	invPath := filepath.Join(backupDir, man.BackupID, "archive-generation-ids.txt")
	_ = os.WriteFile(invPath, []byte("tampered\n"), 0o600)
	if _, err := mgr.VerifyBackup(man.BackupID); err == nil {
		t.Fatal("expected tampered backup to fail SHA-256 verification")
	}

	// Parallel archive verification & legacy sharding
	vrep, err := mgr.ArchiveVerify(context.Background(), 4)
	if err != nil || !vrep.OK || vrep.VerifiedFiles != 2 {
		t.Fatalf("unexpected parallel archive verify report: %+v err=%v", vrep, err)
	}
	moved, err := mgr.ShardLegacyBuckets(nil, false)
	if err != nil || moved != 1 {
		t.Fatalf("expected 1 legacy file sharded, got moved=%d err=%v", moved, err)
	}
}
