package bundle

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
)

// UbuntuSeriesOption describes an Ubuntu LTS release recommended by the signed OSCAR release manifest.
type UbuntuSeriesOption struct {
	Series      string   `json:"series"`
	Label       string   `json:"label"`
	Recommended bool     `json:"recommended"`
	Profiles    []string `json:"profiles"`
}

// ManifestAssets lists canonical release archive filenames for a given OSCAR release.
type ManifestAssets struct {
	Standard             string `json:"standard,omitempty"`
	UbuntuOfflineFull    string `json:"ubuntuOfflineFull,omitempty"`
	WindowsOfflineFull   string `json:"windowsOfflineFull,omitempty"`
	WindowsOfflineImages string `json:"windowsOfflineImages,omitempty"`
}

// ImagerManifest is published as `imager-manifest.json` + Ed25519 `.sig` on every OSCAR
// GitHub Release so installed OSCAR Imager apps always track Latest OSCAR releases and
// future Ubuntu LTS series without breaking when older release binaries are pruned.
type ImagerManifest struct {
	SchemaVersion           int                  `json:"schemaVersion"`
	LatestVersion           string               `json:"latestVersion"`
	MinImagerVersion        string               `json:"minImagerVersion,omitempty"`
	ImagerReleaseURL        string               `json:"imagerReleaseUrl,omitempty"`
	RecommendedUbuntuSeries string               `json:"recommendedUbuntuSeries"`
	UbuntuSeries            []UbuntuSeriesOption `json:"ubuntuSeries"`
	Assets                  ManifestAssets       `json:"assets,omitempty"`
	GeneratedAtUTC          string               `json:"generatedAtUtc,omitempty"`
	Source                  string               `json:"source"` // "signed-manifest" | "github-latest-fallback" | "builtin-offline"
	SignatureVerified       bool                 `json:"signatureVerified"`
}

// ErrReleaseAssetPruned indicates a specifically requested historical OSCAR version
// is no longer hosted on GitHub Releases (HTTP 404 after release pruning).
type ErrReleaseAssetPruned struct {
	RequestedVersion string
	LatestVersion    string
	AssetName        string
}

func (e *ErrReleaseAssetPruned) Error() string {
	if e.LatestVersion != "" && e.LatestVersion != e.RequestedVersion {
		return fmt.Sprintf("OSCAR v%s (%s) is no longer hosted on GitHub Releases (older release binaries are pruned once newer releases ship). Current Latest is v%s — use Latest or select a local offline .zip archive.",
			e.RequestedVersion, e.AssetName, e.LatestVersion)
	}
	return fmt.Sprintf("OSCAR v%s (%s) was not found on GitHub Releases (HTTP 404). Use Latest or select a local offline .zip archive.",
		e.RequestedVersion, e.AssetName)
}

// HTTPStatusError captures non-200 HTTP responses cleanly for callers inspecting 404s.
type HTTPStatusError struct {
	StatusCode int
	URL        string
}

func (e *HTTPStatusError) Error() string {
	return fmt.Sprintf("HTTP %d fetching %s", e.StatusCode, e.URL)
}

var ubuntuSeriesFormatRe = regexp.MustCompile(`^\d{2}\.\d{2}$`)

// DefaultImagerManifest returns the built-in offline fallback manifest when no internet
// connection is available.
func DefaultImagerManifest(latestVer string) ImagerManifest {
	return ImagerManifest{
		SchemaVersion:           1,
		LatestVersion:           latestVer,
		ImagerReleaseURL:        DefaultGitHubBase + "/releases/latest",
		RecommendedUbuntuSeries: "26.04",
		UbuntuSeries: []UbuntuSeriesOption{
			{Series: "26.04", Label: "Ubuntu 26.04 LTS (Recommended — newest hardware support)", Recommended: true, Profiles: []string{"server", "desktop"}},
			{Series: "24.04", Label: "Ubuntu 24.04 LTS (Proven legacy LTS)", Recommended: false, Profiles: []string{"server", "desktop"}},
		},
		Source:            "builtin-offline",
		SignatureVerified: false,
	}
}

// FetchSignedImagerManifest downloads and Ed25519-verifies `imager-manifest.json` from the
// Latest OSCAR GitHub Release.
//   - If a manifest exists and its Ed25519 signature FAILS verification, this returns a hard
//     security error (fail-closed against tampering/MITM).
//   - If the Latest release predates `imager-manifest.json` (HTTP 404), it safely falls back
//     to the live `Latest` version + built-in Ubuntu LTS series options.
//   - If offline/unreachable, callers receive the error alongside a usable built-in default.
func (d *Downloader) FetchSignedImagerManifest(ctx context.Context, githubBase, pubKeyPEMPath, cacheDir string) (ImagerManifest, error) {
	base := strings.TrimRight(strings.TrimSpace(githubBase), "/")
	if base == "" {
		base = DefaultGitHubBase
	}
	latestVer, err := d.DiscoverLatestOscarVersion(ctx, base)
	if err != nil {
		return DefaultImagerManifest(""), err
	}

	dlBase := fmt.Sprintf("%s/releases/download/v%s", base, latestVer)
	manifestURL := dlBase + "/imager-manifest.json"
	sigURL := manifestURL + ".sig"

	tmpDir := cacheDir
	if tmpDir == "" {
		tmpDir, err = os.MkdirTemp("", "oscar-manifest-*")
		if err != nil {
			return DefaultImagerManifest(latestVer), err
		}
		defer os.RemoveAll(tmpDir)
	} else {
		_ = os.MkdirAll(tmpDir, 0o755)
	}

	manPath := filepath.Join(tmpDir, fmt.Sprintf("imager-manifest-%s.json", latestVer))
	sigPath := manPath + ".sig"

	if err := d.DownloadFileResumable(ctx, manifestURL, manPath, "", nil); err != nil {
		var httpErr *HTTPStatusError
		if errors.As(err, &httpErr) && httpErr.StatusCode == http.StatusNotFound {
			// Pre-4.5.24 release without imager-manifest.json: safe fallback with live latestVersion.
			fb := DefaultImagerManifest(latestVer)
			fb.Source = "github-latest-fallback"
			return fb, nil
		}
		return DefaultImagerManifest(latestVer), err
	}
	if err := d.DownloadFileResumable(ctx, sigURL, sigPath, "", nil); err != nil {
		_ = os.Remove(manPath)
		return DefaultImagerManifest(latestVer), fmt.Errorf("missing Ed25519 signature for imager-manifest.json: %w", err)
	}

	ok, verr := crypto.VerifyEd25519File(manPath, sigPath, pubKeyPEMPath)
	if verr != nil || !ok {
		_ = os.Remove(manPath)
		_ = os.Remove(sigPath)
		return ImagerManifest{}, fmt.Errorf("Ed25519 signature verification FAILED for imager-manifest.json (v%s)", latestVer)
	}

	raw, err := os.ReadFile(manPath)
	if err != nil {
		return ImagerManifest{}, err
	}
	var man ImagerManifest
	if err := json.Unmarshal(raw, &man); err != nil {
		return ImagerManifest{}, fmt.Errorf("parse imager-manifest.json: %w", err)
	}
	if man.SchemaVersion != 1 {
		return ImagerManifest{}, fmt.Errorf("unsupported imager-manifest.json schemaVersion %d", man.SchemaVersion)
	}
	if man.LatestVersion == "" {
		man.LatestVersion = latestVer
	}
	// Validate every declared Ubuntu LTS series string strictly (YY.MM) to block injection/path traversal.
	validSeries := make([]UbuntuSeriesOption, 0, len(man.UbuntuSeries))
	for _, opt := range man.UbuntuSeries {
		s := strings.TrimSpace(opt.Series)
		if !ubuntuSeriesFormatRe.MatchString(s) {
			return ImagerManifest{}, fmt.Errorf("invalid Ubuntu series %q in imager-manifest.json", opt.Series)
		}
		opt.Series = s
		if len(opt.Profiles) == 0 {
			opt.Profiles = []string{"server", "desktop"}
		}
		validSeries = append(validSeries, opt)
	}
	if len(validSeries) == 0 {
		validSeries = DefaultImagerManifest(man.LatestVersion).UbuntuSeries
	}
	man.UbuntuSeries = validSeries
	if !ubuntuSeriesFormatRe.MatchString(man.RecommendedUbuntuSeries) {
		man.RecommendedUbuntuSeries = validSeries[0].Series
	}
	if man.ImagerReleaseURL == "" {
		man.ImagerReleaseURL = base + "/releases/latest"
	}
	man.Source = "signed-manifest"
	man.SignatureVerified = true
	return man, nil
}
