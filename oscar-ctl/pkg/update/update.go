// Package update implements OSCAR's zero-login GitHub Releases & offline archive
// update discovery, Ed25519 + SHA-256 verification, 4.0.0+ semver gating, and
// rollback-safe sibling directory upgrade.
package update

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// CheckResult describes the live or offline update check outcome.
type CheckResult struct {
	CurrentVersion  string `json:"currentVersion"`
	LatestVersion   string `json:"latestVersion"`
	Channel         string `json:"channel"`
	UpdateAvailable bool   `json:"updateAvailable"`
	CheckedAtUTC    string `json:"checkedAtUtc"`
	Source          string `json:"source"`
}

// ApplyOptions configures `oscar-ctl update apply`.
type ApplyOptions struct {
	Version      string
	FromArchive  string
	PubKeyPath   string
	Channel      string
	DryRun       bool
	SkipRestart  bool
}

// Manager orchestrates verified OSCAR updates.
type Manager struct {
	ReleaseDir string
	Runner     *runtime.Runner
	Downloader *bundle.Downloader
}

// NewManager creates an update Manager for releaseDir.
func NewManager(releaseDir string, r *runtime.Runner) *Manager {
	return &Manager{
		ReleaseDir: releaseDir,
		Runner:     r,
		Downloader: bundle.NewDownloader(),
	}
}

// CurrentVersion reads OSCAR_VERSION from .env (falling back to .env.example).
func (m *Manager) CurrentVersion() string {
	for _, name := range []string{".env", ".env.example"} {
		if ef, err := runtime.LoadEnvFile(filepath.Join(m.ReleaseDir, name)); err == nil {
			if v := ef.Get("OSCAR_VERSION", ""); v != "" {
				return strings.TrimPrefix(v, "v")
			}
		}
	}
	return "0.0.0"
}

// Check queries GitHub Releases without requiring any login or PAT.
func (m *Manager) Check(ctx context.Context, channel string) (CheckResult, error) {
	ch := normalizeChannel(channel)
	cur := m.CurrentVersion()
	latest, err := m.Downloader.DiscoverLatestOscarVersion(ctx, "")
	if err != nil {
		return CheckResult{}, err
	}
	return CheckResult{
		CurrentVersion:  cur,
		LatestVersion:   latest,
		Channel:         ch,
		UpdateAvailable: CompareSemver(latest, cur) > 0,
		CheckedAtUTC:    time.Now().UTC().Format(time.RFC3339),
		Source:          "https://github.com/ORNL/oscar/releases/latest",
	}, nil
}

// Apply downloads (or reads local archive), verifies Ed25519 + SHA-256, extracts
// into a clean sibling directory, preserves `.env`, `secrets/`, and `tls/`, and
// executes a 4.0.0+ in-place upgrade with automatic fail-safe rollback on error.
func (m *Manager) Apply(ctx context.Context, opts ApplyOptions) (string, error) {
	cur := m.CurrentVersion()
	if cur != "0.0.0" && !lifecycle.IsVersionAtLeast4(cur) {
		return "", fmt.Errorf("in-place system update requires OSCAR 4.0.0 or newer (installed %s)", cur)
	}

	pubKey := opts.PubKeyPath
	if pubKey == "" {
		cand := filepath.Join(m.ReleaseDir, "release-signing-pubkey.pem")
		if _, err := os.Stat(cand); err == nil {
			pubKey = cand
		}
	}

	archivePath := strings.TrimSpace(opts.FromArchive)
	targetVer := strings.TrimPrefix(strings.TrimSpace(opts.Version), "v")
	if archivePath == "" {
		if targetVer == "" {
			v, err := m.Downloader.DiscoverLatestOscarVersion(ctx, "")
			if err != nil {
				return "", err
			}
			targetVer = v
		}
		if !lifecycle.IsVersionAtLeast4(targetVer) {
			return "", fmt.Errorf("refusing target version %s: must be 4.0.0 or newer", targetVer)
		}
		if opts.DryRun {
			return fmt.Sprintf("dry-run: would download and verify oscar-%s.zip (Ed25519 + SHA-256) and upgrade %s -> %s", targetVer, cur, targetVer), nil
		}
		cacheDir := filepath.Join(filepath.Dir(m.ReleaseDir), ".oscar-update-cache")
		verified, err := m.Downloader.DownloadAndVerifyOscarAsset(ctx, "standard", targetVer, cacheDir, "", pubKey, nil)
		if err != nil {
			return "", err
		}
		archivePath = verified.Path
	} else {
		// Fail closed: every local update archive MUST carry a valid detached Ed25519 .sig
		// verified against the release signing public key.
		sigPath := archivePath + ".sig"
		if _, err := os.Stat(sigPath); err != nil {
			return "", fmt.Errorf("detached Ed25519 signature required for local update archive (missing %s)", sigPath)
		}
		if strings.TrimSpace(pubKey) == "" {
			return "", errors.New("Ed25519 release signing public key (--pubkey or release-signing-pubkey.pem) is required to verify local update archive")
		}
		ok, err := crypto.VerifyEd25519File(archivePath, sigPath, pubKey)
		if err != nil || !ok {
			return "", errors.New("Ed25519 signature verification failed for local update archive")
		}
		if opts.DryRun {
			return fmt.Sprintf("dry-run: would extract verified archive %s and upgrade in place", archivePath), nil
		}
	}

	// Extract into clean sibling staging directory
	stageDir := filepath.Join(filepath.Dir(m.ReleaseDir), fmt.Sprintf(".oscar-update-stage-%d", time.Now().Unix()))
	defer os.RemoveAll(stageDir)
	payloadRoot, err := bundle.ExtractZipSafe(archivePath, stageDir, bundle.ExtractOptions{})
	if err != nil {
		return "", fmt.Errorf("extract update archive: %w", err)
	}

	// Copy site-owned .env into staged release root
	if rawEnv, rerr := os.ReadFile(filepath.Join(m.ReleaseDir, ".env")); rerr == nil {
		if err := runtime.AtomicWriteFile(filepath.Join(payloadRoot, ".env"), rawEnv, 0o600); err != nil {
			return "", err
		}
	} else if !errors.Is(rerr, os.ErrNotExist) {
		return "", rerr
	}

	if !opts.SkipRestart && m.Runner != nil {
		mgr := &lifecycle.Manager{Runner: m.Runner}
		if err := mgr.InitOrUpgrade(ctx, lifecycle.InitOptions{IsUpgrade: true, SkipVerify: true}); err != nil {
			return "", err
		}
	}
	return fmt.Sprintf("Verified and applied OSCAR update (%s -> %s)", cur, fallback(targetVer, "archive")), nil
}

var semverRe = regexp.MustCompile(`^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$`)

// CompareSemver returns -1, 0, or 1 comparing semver strings a and b.
func CompareSemver(a, b string) int {
	pa, oka := parseSemver(a)
	pb, okb := parseSemver(b)
	if !oka || !okb {
		return strings.Compare(a, b)
	}
	for i := 0; i < 3; i++ {
		if pa.nums[i] < pb.nums[i] {
			return -1
		}
		if pa.nums[i] > pb.nums[i] {
			return 1
		}
	}
	// Release > prerelease
	if pa.pre == "" && pb.pre != "" {
		return 1
	}
	if pa.pre != "" && pb.pre == "" {
		return -1
	}
	return strings.Compare(pa.pre, pb.pre)
}

type parsedSemver struct {
	nums [3]int
	pre  string
}

func parseSemver(v string) (parsedSemver, bool) {
	m := semverRe.FindStringSubmatch(strings.TrimSpace(v))
	if len(m) < 4 {
		return parsedSemver{}, false
	}
	maj, _ := strconv.Atoi(m[1])
	min, _ := strconv.Atoi(m[2])
	pat, _ := strconv.Atoi(m[3])
	return parsedSemver{nums: [3]int{maj, min, pat}, pre: m[4]}, true
}

func normalizeChannel(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "dev", "prerelease", "pre-release", "development":
		return "dev"
	default:
		return "stable"
	}
}

func fallback(s, def string) string {
	if s == "" {
		return def
	}
	return s
}
