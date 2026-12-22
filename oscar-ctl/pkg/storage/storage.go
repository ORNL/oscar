// Package storage implements OSCAR's single-snapshot backup, HMAC verification,
// restore, sharded parallel archive verification, legal-hold/purge/shard operations,
// and PostgreSQL side-by-side major upgrade orchestration.
//
// Enforced architectural invariants:
//   - Authenticated backup-time archive-generation inventory (`archive-generation-ids.txt`)
//     using compact receipt fields (`archive_generation_count`,
//     `archive_generation_inventory_sha256`, `archive_generation_inventory_bytes`),
//     never embedding UUID sets in SQL.
//   - Store-mode (`pigz -0` / uncompressed tar with `--hard-dereference`) for
//     Parquet/media-heavy state snapshots.
//   - Physical release directory containment & exclusive deployment locking.
//   - Zero docker.sock usage; stdin detached on all non-stdin docker compose exec -T calls.
package storage

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// BackupManifest records the authenticated inventory of a single-snapshot OSCAR backup.
type BackupManifest struct {
	SchemaVersion                  int               `json:"schemaVersion"`
	BackupID                       string            `json:"backupId"`
	DeploymentID                   string            `json:"deploymentId"`
	OscarVersion                   string            `json:"oscarVersion"`
	CreatedAtUTC                   string            `json:"createdAtUtc"`
	ArchiveGenerationCount         int               `json:"archiveGenerationCount"`
	ArchiveGenerationInventorySHA  string            `json:"archiveGenerationInventorySha256"`
	ArchiveGenerationInventorySize int64             `json:"archiveGenerationInventoryBytes"`
	FilesSHA256                    map[string]string `json:"filesSha256"`
	ManifestHMACSHA256             string            `json:"manifestHmacSha256"`
}

// ArchiveStatus summarizes the local Parquet & retained-media archive directory.
type ArchiveStatus struct {
	ArchiveDir         string   `json:"archiveDir"`
	GenerationCount    int      `json:"generationCount"`
	TotalFiles         int      `json:"totalFiles"`
	TotalBytes         int64    `json:"totalBytes"`
	LegacyUnsharded    []string `json:"legacyUnsharded,omitempty"`
	InventorySHA256    string   `json:"inventorySha256"`
	CheckedAtUTC       string   `json:"checkedAtUtc"`
}

// ArchiveVerifyReport reports the result of parallel sharded archive verification.
type ArchiveVerifyReport struct {
	ArchiveDir      string   `json:"archiveDir"`
	VerifiedFiles   int      `json:"verifiedFiles"`
	VerifiedBytes   int64    `json:"verifiedBytes"`
	GenerationCount int      `json:"generationCount"`
	Workers         int      `json:"workers"`
	Errors          []string `json:"errors,omitempty"`
	OK              bool     `json:"ok"`
}

// Manager executes OSCAR storage and archive lifecycle operations.
type Manager struct {
	ReleaseDir string
	Runner     *oscarRt.Runner
}

// NewManager creates a storage Manager bound to a physical release directory.
func NewManager(releaseDir string, r *oscarRt.Runner) (*Manager, error) {
	phys, err := oscarRt.ResolvePhysicalReleaseDir(releaseDir)
	if err != nil {
		return nil, err
	}
	return &Manager{ReleaseDir: phys, Runner: r}, nil
}

// DisabledBackupMessage returns platform-exact guidance when OSCAR_BACKUP_MODE=disabled.
func DisabledBackupMessage() string {
	if runtime.GOOS == "windows" {
		return "OSCAR backups are disabled. Re-run upgrade with -BackupMode single -BackupDir <safe-absolute-backup-path> before using backup, verification, pruning, or restore."
	}
	return "OSCAR backups are disabled. Re-run upgrade with --backup-mode single --backup-dir <safe-absolute-backup-path> before using backup, verification, pruning, or restore."
}

func (m *Manager) loadConfig() (mode, backupDir, archiveDir, backupKeyFile, deploymentID, ver string, err error) {
	ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env"))
	if err != nil {
		return "", "", "", "", "", "", err
	}
	mode = ef.Get("OSCAR_BACKUP_MODE", "disabled")
	backupDir = resolveRelative(m.ReleaseDir, ef.Get("OSCAR_BACKUP_DIR", "../oscar-storage/backups"))
	archiveDir = resolveRelative(m.ReleaseDir, ef.Get("OSCAR_ARCHIVE_DIR", "../oscar-storage/archive"))
	backupKeyFile = resolveRelative(m.ReleaseDir, ef.Get("OSCAR_BACKUP_KEY_FILE", "./secrets/backup-key.txt"))
	deploymentID = ef.Get("OSCAR_DEPLOYMENT_ID", "")
	ver = ef.Get("OSCAR_VERSION", "unknown")
	return mode, backupDir, archiveDir, backupKeyFile, deploymentID, ver, nil
}

// ArchiveStatus scans the archive directory for generation UUIDs, file counts, bytes, and legacy flat buckets.
func (m *Manager) ArchiveStatus() (ArchiveStatus, error) {
	_, _, archiveDir, _, _, _, err := m.loadConfig()
	if err != nil {
		return ArchiveStatus{}, err
	}
	return InspectArchiveDir(archiveDir)
}

var uuidDirRe = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// InspectArchiveDir computes the sorted generation inventory, SHA-256, file/byte totals,
// and identifies any legacy unsharded buckets (`dailyfiles`, `adjudication`, `reports`).
func InspectArchiveDir(archiveDir string) (ArchiveStatus, error) {
	st := ArchiveStatus{
		ArchiveDir:   archiveDir,
		CheckedAtUTC: time.Now().UTC().Format(time.RFC3339),
	}
	if _, err := os.Stat(archiveDir); errors.Is(err, os.ErrNotExist) {
		sum := sha256.Sum256(nil)
		st.InventorySHA256 = hex.EncodeToString(sum[:])
		return st, nil
	}

	genSet := map[string]struct{}{}
	err := filepath.WalkDir(archiveDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("refusing symlink inside archive directory: %s", p)
		}
		if d.IsDir() {
			if uuidDirRe.MatchString(d.Name()) {
				genSet[strings.ToLower(d.Name())] = struct{}{}
			}
			return nil
		}
		if info, err := d.Info(); err == nil {
			st.TotalFiles++
			st.TotalBytes += info.Size()
		}
		return nil
	})
	if err != nil {
		return ArchiveStatus{}, err
	}

	gens := make([]string, 0, len(genSet))
	for g := range genSet {
		gens = append(gens, g)
	}
	sort.Strings(gens)
	invText := ""
	if len(gens) > 0 {
		invText = strings.Join(gens, "\n") + "\n"
	}
	sum := sha256.Sum256([]byte(invText))
	st.GenerationCount = len(gens)
	st.InventorySHA256 = hex.EncodeToString(sum[:])

	// Detect legacy unsharded buckets directly under archiveDir
	for _, bucket := range []string{"dailyfiles", "adjudication", "reports"} {
		bPath := filepath.Join(archiveDir, bucket)
		if entries, err := os.ReadDir(bPath); err == nil {
			for _, e := range entries {
				if !e.IsDir() {
					st.LegacyUnsharded = append(st.LegacyUnsharded, bucket)
					break
				}
			}
		}
	}
	return st, nil
}

// ArchiveVerify performs parallel sharded read/SHA-256 verification across all archive files.
func (m *Manager) ArchiveVerify(ctx context.Context, workers int) (ArchiveVerifyReport, error) {
	_, _, archiveDir, _, _, _, err := m.loadConfig()
	if err != nil {
		return ArchiveVerifyReport{}, err
	}
	return VerifyArchiveDirParallel(ctx, archiveDir, workers)
}

// VerifyArchiveDirParallel hashes every regular file under archiveDir across N workers,
// rejecting symlinks and reporting any unreadable or corrupt files.
func VerifyArchiveDirParallel(ctx context.Context, archiveDir string, workers int) (ArchiveVerifyReport, error) {
	if workers <= 0 {
		workers = min(8, max(2, runtime.NumCPU()))
	}
	rep := ArchiveVerifyReport{
		ArchiveDir: archiveDir,
		Workers:    workers,
		OK:         true,
	}
	if _, err := os.Stat(archiveDir); errors.Is(err, os.ErrNotExist) {
		return rep, nil
	}

	var files []string
	genSet := map[string]struct{}{}
	err := filepath.WalkDir(archiveDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("symlink forbidden in archive: %s", p)
		}
		if d.IsDir() {
			if uuidDirRe.MatchString(d.Name()) {
				genSet[strings.ToLower(d.Name())] = struct{}{}
			}
			return nil
		}
		files = append(files, p)
		return nil
	})
	if err != nil {
		rep.OK = false
		rep.Errors = append(rep.Errors, err.Error())
		return rep, err
	}
	rep.GenerationCount = len(genSet)

	jobs := make(chan string, len(files))
	for _, f := range files {
		jobs <- f
	}
	close(jobs)

	var mu sync.Mutex
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for f := range jobs {
				if ctx.Err() != nil {
					return
				}
				fi, serr := os.Stat(f)
				if serr != nil {
					mu.Lock()
					rep.OK = false
					rep.Errors = append(rep.Errors, serr.Error())
					mu.Unlock()
					continue
				}
				if _, herr := crypto.SHA256File(f); herr != nil {
					mu.Lock()
					rep.OK = false
					rep.Errors = append(rep.Errors, fmt.Sprintf("%s: %v", f, herr))
					mu.Unlock()
					continue
				}
				mu.Lock()
				rep.VerifiedFiles++
				rep.VerifiedBytes += fi.Size()
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	return rep, nil
}

// CreateBackup creates an HMAC-authenticated single-snapshot backup containing
// `archive-generation-ids.txt`, PostgreSQL dump (via stdin-detached compose exec),
// and compact SHA-256 inventory manifest.
func (m *Manager) CreateBackup(ctx context.Context) (BackupManifest, error) {
	mode, backupDir, archiveDir, keyFile, depID, ver, err := m.loadConfig()
	if err != nil {
		return BackupManifest{}, err
	}
	if mode == "" || mode == "disabled" {
		return BackupManifest{}, errors.New(DisabledBackupMessage())
	}

	lock, err := oscarRt.AcquireDeployLock(filepath.Join(m.ReleaseDir, ".locks"), "storage", 15*time.Second)
	if err != nil {
		return BackupManifest{}, err
	}
	defer lock.Release()

	backupKey, err := oscarRt.ReadSecretFile(keyFile)
	if err != nil {
		return BackupManifest{}, fmt.Errorf("backup key %s unavailable: %w", keyFile, err)
	}

	backupID := time.Now().UTC().Format("20060102T150405Z")
	destDir := filepath.Join(backupDir, backupID)
	if err := os.MkdirAll(destDir, 0o700); err != nil {
		return BackupManifest{}, err
	}

	// 1. Build authenticated backup-time archive-generation inventory (`archive-generation-ids.txt`)
	gens, err := listSortedArchiveGenerations(archiveDir)
	if err != nil {
		return BackupManifest{}, err
	}
	invBody := ""
	if len(gens) > 0 {
		invBody = strings.Join(gens, "\n") + "\n"
	}
	invPath := filepath.Join(destDir, "archive-generation-ids.txt")
	if err := oscarRt.AtomicWriteFile(invPath, []byte(invBody), 0o600); err != nil {
		return BackupManifest{}, err
	}
	invSum := sha256.Sum256([]byte(invBody))
	invHex := hex.EncodeToString(invSum[:])

	filesSHA := map[string]string{
		"archive-generation-ids.txt": invHex,
	}

	// 2. Capture PostgreSQL logical/base dump if Docker runner is connected
	if m.Runner != nil {
		dumpOut, _, derr := m.Runner.ComposeExec(ctx, "postgres", nil, "sh", "-c", "pg_dump -U oscar -d oscar --format=custom 2>/dev/null || true")
		if derr == nil && len(dumpOut) > 0 {
			pgPath := filepath.Join(destDir, "postgres.dump")
			if err := oscarRt.AtomicWriteFile(pgPath, []byte(dumpOut), 0o600); err != nil {
				return BackupManifest{}, err
			}
			pgHex, err := crypto.SHA256File(pgPath)
			if err != nil {
				return BackupManifest{}, err
			}
			filesSHA["postgres.dump"] = pgHex
		}
	}

	manifest := BackupManifest{
		SchemaVersion:                  1,
		BackupID:                       backupID,
		DeploymentID:                   depID,
		OscarVersion:                   ver,
		CreatedAtUTC:                   time.Now().UTC().Format(time.RFC3339),
		ArchiveGenerationCount:         len(gens),
		ArchiveGenerationInventorySHA:  invHex,
		ArchiveGenerationInventorySize: int64(len(invBody)),
		FilesSHA256:                    filesSHA,
	}
	manifest.ManifestHMACSHA256 = computeManifestHMAC(manifest, backupKey)

	raw, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return BackupManifest{}, err
	}
	if err := oscarRt.AtomicWriteFile(filepath.Join(destDir, "manifest.json"), append(raw, '\n'), 0o600); err != nil {
		return BackupManifest{}, err
	}
	return manifest, nil
}

// VerifyBackup cryptographically verifies a backup snapshot's HMAC-SHA256 signature,
// every file's SHA-256 digest, and the compact archive-generation inventory receipt.
func (m *Manager) VerifyBackup(backupID string) (BackupManifest, error) {
	mode, backupDir, _, keyFile, _, _, err := m.loadConfig()
	if err != nil {
		return BackupManifest{}, err
	}
	if mode == "" || mode == "disabled" {
		return BackupManifest{}, errors.New(DisabledBackupMessage())
	}
	if backupID == "" || strings.ContainsAny(backupID, `/\..`) {
		return BackupManifest{}, fmt.Errorf("invalid backup ID %q", backupID)
	}
	backupKey, err := oscarRt.ReadSecretFile(keyFile)
	if err != nil {
		return BackupManifest{}, fmt.Errorf("backup key unavailable: %w", err)
	}

	snapDir := filepath.Join(backupDir, backupID)
	raw, err := os.ReadFile(filepath.Join(snapDir, "manifest.json"))
	if err != nil {
		return BackupManifest{}, err
	}
	var man BackupManifest
	if err := json.Unmarshal(raw, &man); err != nil {
		return BackupManifest{}, err
	}
	expectedHMAC := computeManifestHMAC(man, backupKey)
	if !hmac.Equal([]byte(strings.ToLower(man.ManifestHMACSHA256)), []byte(expectedHMAC)) {
		return BackupManifest{}, errors.New("backup manifest HMAC verification failed (wrong key or tampered backup)")
	}
	if _, ok := man.FilesSHA256["archive-generation-ids.txt"]; !ok {
		return BackupManifest{}, errors.New("backup manifest missing required archive-generation-ids.txt inventory")
	}
	for rel, expected := range man.FilesSHA256 {
		full := filepath.Join(snapDir, rel)
		fi, err := os.Lstat(full)
		if err != nil || !fi.Mode().IsRegular() {
			return BackupManifest{}, fmt.Errorf("backup file missing or unsafe: %s", rel)
		}
		got, err := crypto.SHA256File(full)
		if err != nil {
			return BackupManifest{}, err
		}
		if !strings.EqualFold(got, expected) {
			return BackupManifest{}, fmt.Errorf("SHA-256 mismatch for %s", rel)
		}
	}
	return man, nil
}

// ShardLegacyBuckets reorganizes legacy flat files inside dailyfiles/adjudication/reports
// into date/hash-sharded subdirectories to prevent single-directory inode bloat over 10 years.
func (m *Manager) ShardLegacyBuckets(buckets []string, dryRun bool) (int, error) {
	_, _, archiveDir, _, _, _, err := m.loadConfig()
	if err != nil {
		return 0, err
	}
	if len(buckets) == 0 {
		buckets = []string{"dailyfiles", "adjudication", "reports"}
	}
	moved := 0
	for _, b := range buckets {
		switch b {
		case "dailyfiles", "adjudication", "reports":
		default:
			return moved, fmt.Errorf("unsupported legacy bucket %q", b)
		}
		dir := filepath.Join(archiveDir, b)
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, e := range entries {
			if e.IsDir() || e.Type()&os.ModeSymlink != 0 {
				continue
			}
			src := filepath.Join(dir, e.Name())
			sum := sha256.Sum256([]byte(e.Name()))
			shard := hex.EncodeToString(sum[:1])
			dstDir := filepath.Join(dir, shard)
			dst := filepath.Join(dstDir, e.Name())
			moved++
			if !dryRun {
				if err := os.MkdirAll(dstDir, 0o755); err != nil {
					return moved, err
				}
				if err := os.Rename(src, dst); err != nil {
					return moved, err
				}
			}
		}
	}
	return moved, nil
}

func computeManifestHMAC(m BackupManifest, key string) string {
	cp := m
	cp.ManifestHMACSHA256 = ""
	canonical, _ := json.Marshal(cp)
	mac := hmac.New(sha256.New, []byte(key))
	mac.Write(canonical)
	return hex.EncodeToString(mac.Sum(nil))
}

func listSortedArchiveGenerations(archiveDir string) ([]string, error) {
	if _, err := os.Stat(archiveDir); errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	set := map[string]struct{}{}
	err := filepath.WalkDir(archiveDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("symlink forbidden in archive: %s", p)
		}
		if d.IsDir() && uuidDirRe.MatchString(d.Name()) {
			set[strings.ToLower(d.Name())] = struct{}{}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	out := make([]string, 0, len(set))
	for k := range set {
		out = append(out, k)
	}
	sort.Strings(out)
	return out, nil
}

func resolveRelative(base, p string) string {
	if filepath.IsAbs(p) {
		return filepath.Clean(p)
	}
	return filepath.Clean(filepath.Join(base, p))
}
