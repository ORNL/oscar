// Package usbbackup implements OSCAR's O(delta) continual and occasional USB NVMe
// backup engine with append-only catalog.tsv, independent HMAC-SHA256 manifest
// verification, and strict mtime-only delta selection (NEVER ctime/-cnewer).
package usbbackup

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// State tracks the local host's continual/occasional USB backup watermark and mode.
type State struct {
	Mode              string    `json:"mode"` // continual | occasional | disabled
	MountPoint        string    `json:"mountPoint"`
	TargetLabel       string    `json:"targetLabel"`
	LastSyncUTC       time.Time `json:"lastSyncUtc"`
	LastVerifiedUTC   time.Time `json:"lastVerifiedUtc"`
	LastVerifyPassed  bool      `json:"lastVerifyPassed"`
	TotalSnapshots    int       `json:"totalSnapshots"`
	Ejected           bool      `json:"ejected"`
}

// SnapshotManifest is stored on the USB carrier and authenticated via HMAC-SHA256
// using the host's ./secrets/backup-key.txt.
type SnapshotManifest struct {
	SchemaVersion int               `json:"schemaVersion"`
	SnapshotID    string            `json:"snapshotId"`
	CreatedAtUTC  string            `json:"createdAtUtc"`
	DeltaFiles    map[string]string `json:"deltaFilesSha256"`
	TotalBytes    int64             `json:"totalBytes"`
	HMACSHA256    string            `json:"hmacSha256"`
}

// Engine manages O(delta) USB NVMe snapshots, verification, and restore.
type Engine struct {
	ReleaseDir string
	SourceDir  string
	MountDir   string
	KeyFile    string
}

// NewEngine initializes a USB backup Engine.
func NewEngine(releaseDir, sourceDir, mountDir, keyFile string) *Engine {
	return &Engine{
		ReleaseDir: releaseDir,
		SourceDir:  sourceDir,
		MountDir:   mountDir,
		KeyFile:    keyFile,
	}
}

func (e *Engine) statePath() string {
	return filepath.Join(e.ReleaseDir, "host-ipc", "usb-backup-control", "state.json")
}

// LoadState reads persisted USB backup state.
func (e *Engine) LoadState() State {
	raw, err := os.ReadFile(e.statePath())
	if err == nil {
		var s State
		if json.Unmarshal(raw, &s) == nil {
			return s
		}
	}
	return State{Mode: "disabled", MountPoint: e.MountDir}
}

// SaveState atomically persists USB backup state.
func (e *Engine) SaveState(st State) error {
	raw, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	return oscarRt.AtomicWriteFile(e.statePath(), append(raw, '\n'), 0o600)
}

// SetMode switches between continual and occasional USB backup modes.
func (e *Engine) SetMode(mode string) (State, error) {
	norm := strings.ToLower(strings.TrimSpace(mode))
	switch norm {
	case "continual", "occasional", "disabled":
	default:
		return State{}, fmt.Errorf("invalid usb-backup mode %q (expected continual, occasional, or disabled)", mode)
	}
	st := e.LoadState()
	st.Mode = norm
	if e.MountDir != "" {
		st.MountPoint = e.MountDir
	}
	return st, e.SaveState(st)
}

// SyncDelta copies ONLY files whose modification time (ModTime — strictly mtime,
// NEVER ctime!) is newer than the last watermark, appends an entry to `catalog.tsv`,
// and signs the snapshot manifest with HMAC-SHA256.
func (e *Engine) SyncDelta() (SnapshotManifest, error) {
	if e.MountDir == "" {
		return SnapshotManifest{}, errors.New("USB backup mount directory is required")
	}
	key, err := oscarRt.ReadSecretFile(e.KeyFile)
	if err != nil {
		return SnapshotManifest{}, fmt.Errorf("backup key unavailable: %w", err)
	}
	st := e.LoadState()
	watermark := st.LastSyncUTC
	syncStart := time.Now().UTC()
	snapID := syncStart.Format("20060102T150405.000Z")

	snapDir := filepath.Join(e.MountDir, "snapshots", snapID)
	payloadDir := filepath.Join(snapDir, "files")
	if err := os.MkdirAll(payloadDir, 0o700); err != nil {
		return SnapshotManifest{}, err
	}

	deltaMap := map[string]string{}
	var totalBytes int64

	err = filepath.WalkDir(e.SourceDir, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil // never follow symlinks
		}
		if d.IsDir() {
			return nil
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		// INVARIANT: Strict mtime-only delta check (equivalent to find -newer, NEVER -cnewer).
		if !watermark.IsZero() && !info.ModTime().UTC().After(watermark) {
			return nil
		}
		rel, err := filepath.Rel(e.SourceDir, p)
		if err != nil {
			return err
		}
		relSlash := filepath.ToSlash(rel)
		dst := filepath.Join(payloadDir, filepath.FromSlash(relSlash))
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		sum, n, err := copyAndHash(p, dst)
		if err != nil {
			return err
		}
		deltaMap[relSlash] = sum
		totalBytes += n
		return nil
	})
	if err != nil {
		return SnapshotManifest{}, err
	}

	man := SnapshotManifest{
		SchemaVersion: 1,
		SnapshotID:    snapID,
		CreatedAtUTC:  syncStart.Format(time.RFC3339),
		DeltaFiles:    deltaMap,
		TotalBytes:    totalBytes,
	}
	man.HMACSHA256 = signSnapshotManifest(man, key)

	rawMan, err := json.MarshalIndent(man, "", "  ")
	if err != nil {
		return SnapshotManifest{}, err
	}
	if err := oscarRt.AtomicWriteFile(filepath.Join(snapDir, "manifest.json"), append(rawMan, '\n'), 0o600); err != nil {
		return SnapshotManifest{}, err
	}

	// Append-only catalog.tsv
	catPath := filepath.Join(e.MountDir, "catalog.tsv")
	f, err := os.OpenFile(catPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return SnapshotManifest{}, err
	}
	_, _ = fmt.Fprintf(f, "%s\t%s\t%d\t%d\t%s\n", snapID, man.CreatedAtUTC, len(deltaMap), totalBytes, man.HMACSHA256)
	_ = f.Close()

	st.LastSyncUTC = syncStart
	st.TotalSnapshots++
	st.Ejected = false
	_ = e.SaveState(st)
	return man, nil
}

// VerifyCarrier independently verifies every snapshot's HMAC-SHA256 manifest on the USB carrier
// (and when deep=true, re-hashes every file inside every snapshot).
func (e *Engine) VerifyCarrier(deep bool) (int, error) {
	key, err := oscarRt.ReadSecretFile(e.KeyFile)
	if err != nil {
		return 0, fmt.Errorf("backup key unavailable: %w", err)
	}
	snapsRoot := filepath.Join(e.MountDir, "snapshots")
	entries, err := os.ReadDir(snapsRoot)
	if err != nil {
		return 0, err
	}
	verified := 0
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		snapDir := filepath.Join(snapsRoot, ent.Name())
		raw, err := os.ReadFile(filepath.Join(snapDir, "manifest.json"))
		if err != nil {
			return verified, fmt.Errorf("snapshot %s missing manifest.json: %w", ent.Name(), err)
		}
		var man SnapshotManifest
		if err := json.Unmarshal(raw, &man); err != nil {
			return verified, fmt.Errorf("snapshot %s invalid manifest: %w", ent.Name(), err)
		}
		wantHMAC := signSnapshotManifest(man, key)
		if !hmac.Equal([]byte(strings.ToLower(man.HMACSHA256)), []byte(wantHMAC)) {
			return verified, fmt.Errorf("snapshot %s HMAC verification failed", ent.Name())
		}
		if deep {
			for rel, expected := range man.DeltaFiles {
				if strings.Contains(rel, "..") || strings.HasPrefix(rel, "/") {
					return verified, fmt.Errorf("snapshot %s unsafe relative path %q", ent.Name(), rel)
				}
				got, err := crypto.SHA256File(filepath.Join(snapDir, "files", filepath.FromSlash(rel)))
				if err != nil {
					return verified, err
				}
				if !strings.EqualFold(got, expected) {
					return verified, fmt.Errorf("snapshot %s file %s SHA-256 mismatch", ent.Name(), rel)
				}
			}
		}
		verified++
	}
	st := e.LoadState()
	st.LastVerifiedUTC = time.Now().UTC()
	st.LastVerifyPassed = true
	_ = e.SaveState(st)
	return verified, nil
}

// Restore replays all cryptographically verified snapshots from the USB carrier in
// chronological order into targetDir. Requires confirmToken == "RESTORE".
func (e *Engine) Restore(targetDir, confirmToken string) (int, error) {
	if confirmToken != "RESTORE" {
		return 0, errors.New("restore requires explicit confirmation token RESTORE")
	}
	if _, err := e.VerifyCarrier(true); err != nil {
		return 0, fmt.Errorf("carrier cryptographic verification failed before restore: %w", err)
	}
	snapsRoot := filepath.Join(e.MountDir, "snapshots")
	entries, err := os.ReadDir(snapsRoot)
	if err != nil {
		return 0, err
	}
	var names []string
	for _, ent := range entries {
		if ent.IsDir() {
			names = append(names, ent.Name())
		}
	}
	sort.Strings(names)

	restoredFiles := 0
	for _, name := range names {
		snapDir := filepath.Join(snapsRoot, name)
		raw, err := os.ReadFile(filepath.Join(snapDir, "manifest.json"))
		if err != nil {
			return restoredFiles, err
		}
		var man SnapshotManifest
		if err := json.Unmarshal(raw, &man); err != nil {
			return restoredFiles, err
		}
		for rel := range man.DeltaFiles {
			src := filepath.Join(snapDir, "files", filepath.FromSlash(rel))
			dst := filepath.Join(targetDir, filepath.FromSlash(rel))
			if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
				return restoredFiles, err
			}
			if _, _, err := copyAndHash(src, dst); err != nil {
				return restoredFiles, err
			}
			restoredFiles++
		}
	}
	return restoredFiles, nil
}

func signSnapshotManifest(m SnapshotManifest, key string) string {
	cp := m
	cp.HMACSHA256 = ""
	canonical, _ := json.Marshal(cp)
	mac := hmac.New(sha256.New, []byte(key))
	mac.Write(canonical)
	return hex.EncodeToString(mac.Sum(nil))
}

func copyAndHash(src, dst string) (string, int64, error) {
	in, err := os.Open(src)
	if err != nil {
		return "", 0, err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return "", 0, err
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(out, h), in)
	if err != nil {
		_ = out.Close()
		return "", 0, err
	}
	if err := out.Close(); err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}
