package bundle

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
)

const (
	DefaultGitHubBase = "https://github.com/ORNL/oscar"
	DefaultUbuntuBase = "https://releases.ubuntu.com"
	DefaultUserAgent  = "OSCAR-Ctl/4.6"
)

var (
	releaseTagRe = regexp.MustCompile(`/releases/tag/v?([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)$`)
)

// DownloadProgress reports streaming transfer status.
type DownloadProgress struct {
	DoneBytes  int64
	TotalBytes int64
	SpeedBps   float64
}

// ProgressFunc receives periodic download progress callbacks.
type ProgressFunc func(DownloadProgress)

// UbuntuISOInfo describes a discovered official Ubuntu LTS ISO entry from SHA256SUMS.
type UbuntuISOInfo struct {
	Series   string `json:"series"`
	Version  string `json:"version"`
	Profile  string `json:"profile"`
	Filename string `json:"filename"`
	SHA256   string `json:"sha256"`
	URL      string `json:"url"`
}

// VerifiedOscarAsset describes a cryptographically verified OSCAR release artifact.
type VerifiedOscarAsset struct {
	Version  string `json:"version"`
	Filename string `json:"filename"`
	Path     string `json:"path"`
	SHA256   string `json:"sha256"`
	SigPath  string `json:"sigPath"`
	SumsPath string `json:"sumsPath"`
	Verified string `json:"verified"`
}

// Downloader performs enterprise-proxy-aware, HTTPS-enforced, resumable verified downloads.
type Downloader struct {
	Client          *http.Client
	UserAgent       string
	AllowCustomURLs bool // Allows http:// strictly for local automated unit tests
}

// NewDownloader constructs a Downloader honoring HTTPS_PROXY / HTTP_PROXY / NO_PROXY and system CAs.
func NewDownloader() *Downloader {
	allowCustom := os.Getenv("OSCAR_INSTALLER_ALLOW_CUSTOM_URLS") == "1"
	d := &Downloader{
		UserAgent:       DefaultUserAgent,
		AllowCustomURLs: allowCustom,
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.Proxy = http.ProxyFromEnvironment
	d.Client = &http.Client{
		Transport: tr,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 10 {
				return errors.New("stopped after 10 redirects")
			}
			return d.assertSafeURL(req.URL.String())
		},
	}
	return d
}

func (d *Downloader) assertSafeURL(rawURL string) error {
	u, err := url.Parse(rawURL)
	if err != nil {
		return fmt.Errorf("invalid URL %q: %w", rawURL, err)
	}
	if d.AllowCustomURLs {
		if u.Scheme != "https" && u.Scheme != "http" {
			return fmt.Errorf("unsupported URL scheme: %s", rawURL)
		}
		return nil
	}
	if u.Scheme != "https" {
		return fmt.Errorf("refusing non-HTTPS URL: %s", rawURL)
	}
	return nil
}

func (d *Downloader) userAgent() string {
	if d.UserAgent != "" {
		return d.UserAgent
	}
	return DefaultUserAgent
}

// FetchText retrieves a small UTF-8 text resource (e.g. SHA256SUMS) with strict size capping.
func (d *Downloader) FetchText(ctx context.Context, rawURL string, maxBytes int64) (string, error) {
	if err := d.assertSafeURL(rawURL); err != nil {
		return "", err
	}
	if maxBytes <= 0 {
		maxBytes = 4 * 1024 * 1024
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", d.userAgent())
	resp, err := d.Client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", &HTTPStatusError{StatusCode: resp.StatusCode, URL: rawURL}
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err != nil {
		return "", err
	}
	if int64(len(data)) > maxBytes {
		return "", fmt.Errorf("response from %s exceeded %d-byte limit", rawURL, maxBytes)
	}
	return string(data), nil
}

// DiscoverLatestOscarVersion follows `<githubBase>/releases/latest` redirect with zero GitHub API quota usage.
func (d *Downloader) DiscoverLatestOscarVersion(ctx context.Context, githubBase string) (string, error) {
	base := strings.TrimRight(strings.TrimSpace(githubBase), "/")
	if base == "" {
		base = DefaultGitHubBase
	}
	latestURL := base + "/releases/latest"
	if err := d.assertSafeURL(latestURL); err != nil {
		return "", err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, latestURL, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", d.userAgent())
	resp, err := d.Client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	finalURL := resp.Request.URL.String()
	m := releaseTagRe.FindStringSubmatch(finalURL)
	if len(m) != 2 {
		return "", fmt.Errorf("could not determine latest OSCAR release version from %s", finalURL)
	}
	return m[1], nil
}

// DiscoverUbuntuISO parses official Ubuntu `<series>/SHA256SUMS` and returns the highest point-release ISO.
// Accepts any valid `YY.MM` Ubuntu LTS series (e.g., 24.04, 26.04, 28.04) so future LTS releases
// announced via signed imager-manifest.json work automatically without rebuilding the Imager.
func (d *Downloader) DiscoverUbuntuISO(ctx context.Context, series, profile, ubuntuBase string) (*UbuntuISOInfo, error) {
	series = strings.TrimSpace(series)
	if !ubuntuSeriesFormatRe.MatchString(series) {
		return nil, fmt.Errorf("unsupported Ubuntu LTS series format: %q (expected YY.MM, e.g. 26.04)", series)
	}
	if profile != "server" && profile != "desktop" {
		return nil, fmt.Errorf("unsupported profile: %q", profile)
	}
	base := strings.TrimRight(strings.TrimSpace(ubuntuBase), "/")
	if base == "" {
		base = DefaultUbuntuBase
	}
	sumsURL := fmt.Sprintf("%s/%s/SHA256SUMS", base, series)
	sumsText, err := d.FetchText(ctx, sumsURL, 2*1024*1024)
	if err != nil {
		return nil, err
	}
	flavor := "live-server"
	if profile == "desktop" {
		flavor = "desktop"
	}
	isoRe := regexp.MustCompile(fmt.Sprintf(`^ubuntu-(%s(?:\.\d+)*)-%s-amd64\.iso$`, regexp.QuoteMeta(series), flavor))

	type candidate struct {
		verParts []int
		info     UbuntuISOInfo
	}
	var cands []candidate
	scanner := bufio.NewScanner(strings.NewReader(sumsText))
	for scanner.Scan() {
		sha, name, ok := crypto.ParseFlexibleSHA256SUMSLine(scanner.Text())
		if !ok {
			continue
		}
		m := isoRe.FindStringSubmatch(name)
		if len(m) != 2 {
			continue
		}
		cands = append(cands, candidate{
			verParts: parseVersionTuple(m[1]),
			info: UbuntuISOInfo{
				Series:   series,
				Version:  m[1],
				Profile:  profile,
				Filename: name,
				SHA256:   sha,
				URL:      fmt.Sprintf("%s/%s/%s", base, series, name),
			},
		})
	}
	if len(cands) == 0 {
		return nil, fmt.Errorf("no %s amd64 ISO found in %s", flavor, sumsURL)
	}
	sort.Slice(cands, func(i, j int) bool {
		return compareVersionTuples(cands[i].verParts, cands[j].verParts) < 0
	})
	best := cands[len(cands)-1].info
	return &best, nil
}

// DownloadFileResumable downloads rawURL to destPath with HTTP Range resume, verified cache hit reuse,
// HTTP 416 stale-part recovery, optional SHA-256 verification, and atomic rename publication.
func (d *Downloader) DownloadFileResumable(ctx context.Context, rawURL, destPath, expectedSHA256 string, progress ProgressFunc) error {
	if err := d.assertSafeURL(rawURL); err != nil {
		return err
	}
	expectedSHA256 = strings.ToLower(strings.TrimSpace(expectedSHA256))
	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		return err
	}
	shaMarker := destPath + ".verified.sha256"

	// Fast cache hit verification when expectedSHA256 is known.
	if expectedSHA256 != "" {
		if fi, err := os.Stat(destPath); err == nil && fi.Mode().IsRegular() {
			if actual, err := crypto.SHA256File(destPath); err == nil && actual == expectedSHA256 {
				_ = os.WriteFile(shaMarker, []byte(expectedSHA256+"\n"), 0o644)
				if progress != nil {
					progress(DownloadProgress{DoneBytes: fi.Size(), TotalBytes: fi.Size(), SpeedBps: 0})
				}
				return nil
			}
		}
	}

	partPath := destPath + ".part"
	if err := d.downloadPartAttempt(ctx, rawURL, partPath, progress, true); err != nil {
		return err
	}

	if expectedSHA256 != "" {
		actual, err := crypto.SHA256File(partPath)
		if err != nil {
			_ = os.Remove(partPath)
			return err
		}
		if actual != expectedSHA256 {
			_ = os.Remove(partPath)
			return fmt.Errorf("SHA-256 verification FAILED for %s (expected %s, got %s)", filepath.Base(destPath), expectedSHA256, actual)
		}
		_ = os.WriteFile(shaMarker, []byte(expectedSHA256+"\n"), 0o644)
	}

	if err := os.Rename(partPath, destPath); err != nil {
		return err
	}
	if fi, err := os.Stat(destPath); err == nil && progress != nil {
		progress(DownloadProgress{DoneBytes: fi.Size(), TotalBytes: fi.Size(), SpeedBps: 0})
	}
	return nil
}

func (d *Downloader) downloadPartAttempt(ctx context.Context, rawURL, partPath string, progress ProgressFunc, allow416Reset bool) error {
	var existing int64
	if fi, err := os.Stat(partPath); err == nil && fi.Mode().IsRegular() {
		existing = fi.Size()
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", d.userAgent())
	if existing > 0 {
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-", existing))
	}

	resp, err := d.Client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusRequestedRangeNotSatisfiable && existing > 0 && allow416Reset {
		_ = os.Remove(partPath)
		return d.downloadPartAttempt(ctx, rawURL, partPath, progress, false)
	}
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
		return &HTTPStatusError{StatusCode: resp.StatusCode, URL: rawURL}
	}

	openFlags := os.O_WRONLY | os.O_CREATE
	var done int64
	if resp.StatusCode == http.StatusPartialContent && existing > 0 {
		openFlags |= os.O_APPEND
		done = existing
	} else {
		openFlags |= os.O_TRUNC
		done = 0
		existing = 0
	}

	var total int64
	if resp.ContentLength > 0 {
		total = done + resp.ContentLength
	}

	out, err := os.OpenFile(partPath, openFlags, 0o644)
	if err != nil {
		return err
	}
	defer out.Close()

	buf := make([]byte, 256*1024)
	start := time.Now()
	lastReport := start
	for {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := out.Write(buf[:n]); werr != nil {
				return werr
			}
			done += int64(n)
			if progress != nil && time.Since(lastReport) >= 150*time.Millisecond {
				elapsed := time.Since(start).Seconds()
				if elapsed < 0.05 {
					elapsed = 0.05
				}
				progress(DownloadProgress{
					DoneBytes:  done,
					TotalBytes: total,
					SpeedBps:   float64(done-existing) / elapsed,
				})
				lastReport = time.Now()
			}
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			return rerr
		}
	}
	return out.Sync()
}

// DownloadAndVerifyOscarAsset fetches OSCAR-<ver>-SHA256SUMS.txt + .sig, verifies its
// Ed25519 signature against pubKeyPEMPath, downloads the target asset + .sig, and verifies
// BOTH SHA-256 and streaming Ed25519 signature (deleting corrupted/forged files immediately).
func (d *Downloader) DownloadAndVerifyOscarAsset(ctx context.Context, assetKind, version, cacheDir, githubBase, pubKeyPEMPath string, progress ProgressFunc) (*VerifiedOscarAsset, error) {
	base := strings.TrimRight(strings.TrimSpace(githubBase), "/")
	if base == "" {
		base = DefaultGitHubBase
	}
	ver := strings.TrimPrefix(strings.TrimSpace(version), "v")
	if ver == "" {
		var err error
		ver, err = d.DiscoverLatestOscarVersion(ctx, base)
		if err != nil {
			return nil, err
		}
	}

	var assetName string
	switch assetKind {
	case "offline-full", "ubuntu-offline-full":
		assetName = fmt.Sprintf("oscar-%s-ubuntu-x86_64-offline-full.zip", ver)
	case "windows-offline-full":
		assetName = fmt.Sprintf("oscar-%s-windows-x86_64-offline-full.zip", ver)
	case "windows-offline-images":
		assetName = fmt.Sprintf("oscar-%s-windows-x86_64-offline-images.zip", ver)
	case "standard":
		assetName = fmt.Sprintf("oscar-%s.zip", ver)
	default:
		return nil, fmt.Errorf("unsupported OSCAR asset kind: %q", assetKind)
	}

	if err := os.MkdirAll(cacheDir, 0o755); err != nil {
		return nil, err
	}

	dlBase := fmt.Sprintf("%s/releases/download/v%s", base, ver)
	sumsName := fmt.Sprintf("OSCAR-%s-SHA256SUMS.txt", ver)
	sumsPath := filepath.Join(cacheDir, sumsName)
	sumsSigPath := sumsPath + ".sig"

	// Step A: Fetch and Ed25519-verify the release checksum manifest.
	// If a specifically pinned historical version returns HTTP 404 (pruned from GitHub Releases),
	// surface a structured ErrReleaseAssetPruned pointing to current Latest.
	if err := d.DownloadFileResumable(ctx, dlBase+"/"+sumsName, sumsPath, "", nil); err != nil {
		var httpErr *HTTPStatusError
		if errors.As(err, &httpErr) && httpErr.StatusCode == http.StatusNotFound && strings.TrimSpace(version) != "" {
			latest, _ := d.DiscoverLatestOscarVersion(ctx, base)
			return nil, &ErrReleaseAssetPruned{
				RequestedVersion: ver,
				LatestVersion:    latest,
				AssetName:        assetName,
			}
		}
		return nil, err
	}
	if err := d.DownloadFileResumable(ctx, dlBase+"/"+sumsName+".sig", sumsSigPath, "", nil); err != nil {
		return nil, err
	}
	ok, err := crypto.VerifyEd25519File(sumsPath, sumsSigPath, pubKeyPEMPath)
	if err != nil || !ok {
		_ = os.Remove(sumsPath)
		_ = os.Remove(sumsSigPath)
		return nil, fmt.Errorf("Ed25519 signature verification FAILED for %s against pinned key %s", sumsName, filepath.Base(pubKeyPEMPath))
	}

	sumsData, err := os.ReadFile(sumsPath)
	if err != nil {
		return nil, err
	}
	var expectedSHA string
	scanner := bufio.NewScanner(strings.NewReader(string(sumsData)))
	for scanner.Scan() {
		sha, name, parsed := crypto.ParseFlexibleSHA256SUMSLine(scanner.Text())
		if parsed && name == assetName {
			expectedSHA = sha
			break
		}
	}
	if expectedSHA == "" {
		return nil, fmt.Errorf("asset %s was not listed in verified %s", assetName, sumsName)
	}

	// Step B: Download the asset + detached .sig and verify BOTH SHA-256 and Ed25519.
	assetPath := filepath.Join(cacheDir, assetName)
	assetSigPath := assetPath + ".sig"
	if err := d.DownloadFileResumable(ctx, dlBase+"/"+assetName+".sig", assetSigPath, "", nil); err != nil {
		return nil, err
	}
	if err := d.DownloadFileResumable(ctx, dlBase+"/"+assetName, assetPath, expectedSHA, progress); err != nil {
		var httpErr *HTTPStatusError
		if errors.As(err, &httpErr) && httpErr.StatusCode == http.StatusNotFound && strings.TrimSpace(version) != "" {
			latest, _ := d.DiscoverLatestOscarVersion(ctx, base)
			return nil, &ErrReleaseAssetPruned{
				RequestedVersion: ver,
				LatestVersion:    latest,
				AssetName:        assetName,
			}
		}
		return nil, err
	}
	ok, err = crypto.VerifyEd25519File(assetPath, assetSigPath, pubKeyPEMPath)
	if err != nil || !ok {
		_ = os.Remove(assetPath)
		_ = os.Remove(assetSigPath)
		_ = os.Remove(assetPath + ".verified.sha256")
		return nil, fmt.Errorf("Ed25519 detached signature verification FAILED for %s against %s", assetName, filepath.Base(pubKeyPEMPath))
	}

	return &VerifiedOscarAsset{
		Version:  ver,
		Filename: assetName,
		Path:     assetPath,
		SHA256:   expectedSHA,
		SigPath:  assetSigPath,
		SumsPath: sumsPath,
		Verified: "ed25519+sha256",
	}, nil
}

func parseVersionTuple(ver string) []int {
	parts := strings.Split(ver, ".")
	out := make([]int, 0, len(parts))
	for _, p := range parts {
		if n, err := strconv.Atoi(p); err == nil {
			out = append(out, n)
		}
	}
	return out
}

func compareVersionTuples(a, b []int) int {
	n := max(len(a), len(b))
	for i := range n {
		av, bv := 0, 0
		if i < len(a) {
			av = a[i]
		}
		if i < len(b) {
			bv = b[i]
		}
		if av != bv {
			if av < bv {
				return -1
			}
			return 1
		}
	}
	return 0
}
