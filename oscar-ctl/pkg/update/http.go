package update

import (
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
)

var releaseTagPathRe = regexp.MustCompile(`/releases/tag/v?([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)`)

// ResolveGitHubBaseURL enforces the default https://github.com/ORNL/oscar origin
// unless OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL=1 is explicitly set for isolated testing.
func ResolveGitHubBaseURL() (string, bool, error) {
	allowCustom := os.Getenv("OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL") == "1"
	raw := strings.TrimRight(strings.TrimSpace(os.Getenv("OSCAR_UPDATE_GITHUB_BASE_URL")), "/")
	if raw == "" {
		return DefaultGitHubBaseURL, allowCustom, nil
	}
	if !allowCustom && raw != DefaultGitHubBaseURL {
		return "", false, fmt.Errorf("refusing custom update base URL %q without OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL=1", raw)
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return "", false, fmt.Errorf("invalid update base URL %q", raw)
	}
	if !allowCustom && !strings.EqualFold(u.Scheme, "https") {
		return "", false, fmt.Errorf("update base URL must use https:// (got %q)", raw)
	}
	return raw, allowCustom, nil
}

func newUpdaterHTTPClient(allowCustom bool, followRedirects bool, timeout time.Duration) *http.Client {
	transport := &http.Transport{
		Proxy:               http.ProxyFromEnvironment,
		MaxIdleConns:        4,
		IdleConnTimeout:     30 * time.Second,
		TLSHandshakeTimeout: 15 * time.Second,
	}
	client := &http.Client{
		Transport: transport,
		Timeout:   timeout,
	}
	client.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if !followRedirects {
			return http.ErrUseLastResponse
		}
		if len(via) >= 10 {
			return errors.New("stopped after 10 redirects")
		}
		if !allowCustom && !strings.EqualFold(req.URL.Scheme, "https") {
			return fmt.Errorf("refusing redirect to non-HTTPS URL: %s", req.URL.String())
		}
		// Never leak Authorization headers across redirects (zero-login guarantee).
		req.Header.Del("Authorization")
		req.Header.Set("User-Agent", UpdaterUserAgent)
		return nil
	}
	return client
}

func newAnonymousRequest(ctx context.Context, method, rawURL string, allowCustom bool) (*http.Request, error) {
	u, err := url.Parse(rawURL)
	if err != nil {
		return nil, err
	}
	if !allowCustom && !strings.EqualFold(u.Scheme, "https") {
		return nil, fmt.Errorf("refusing non-HTTPS update URL: %s", rawURL)
	}
	req, err := http.NewRequestWithContext(ctx, method, rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", UpdaterUserAgent)
	req.Header.Del("Authorization")
	return req, nil
}

// DiscoverLatestVersion discovers the latest OSCAR release for channel ("stable" or "dev")
// using zero-login public GitHub endpoints (releases/latest 302 Location or releases.atom).
func DiscoverLatestVersion(ctx context.Context, baseURL string, allowCustom bool, channel string) (string, error) {
	ch := strings.ToLower(strings.TrimSpace(channel))
	if ch == "" {
		ch = "stable"
	}
	if ch != "stable" && ch != "dev" {
		return "", fmt.Errorf("invalid release channel %q (expected stable or dev)", channel)
	}

	if ch == "stable" {
		target := baseURL + "/releases/latest"
		client := newUpdaterHTTPClient(allowCustom, false, 30*time.Second)
		req, err := newAnonymousRequest(ctx, http.MethodGet, target, allowCustom)
		if err != nil {
			return "", err
		}
		resp, err := client.Do(req)
		if err != nil {
			return "", fmt.Errorf("failed to query %s: %w", target, err)
		}
		defer resp.Body.Close()
		loc := resp.Header.Get("Location")
		if loc != "" {
			if m := releaseTagPathRe.FindStringSubmatch(loc); len(m) == 2 {
				return m[1], nil
			}
		}
		// If server returned 200 directly after following or serving tag URL in body/FinalURL
		if resp.Request != nil && resp.Request.URL != nil {
			if m := releaseTagPathRe.FindStringSubmatch(resp.Request.URL.String()); len(m) == 2 {
				return m[1], nil
			}
		}
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
		if m := releaseTagPathRe.FindStringSubmatch(string(body)); len(m) == 2 {
			return m[1], nil
		}
		return "", fmt.Errorf("could not extract latest stable version from %s (HTTP %d)", target, resp.StatusCode)
	}

	// Dev channel: parse releases.atom and select highest valid SemVer >= 4.0.0
	atomURL := baseURL + "/releases.atom"
	client := newUpdaterHTTPClient(allowCustom, true, 30*time.Second)
	req, err := newAnonymousRequest(ctx, http.MethodGet, atomURL, allowCustom)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("failed to query %s: %w", atomURL, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("unexpected HTTP %d from %s", resp.StatusCode, atomURL)
	}
	rawAtom, err := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
	if err != nil {
		return "", err
	}
	return parseHighestVersionFromAtom(rawAtom)
}

type atomFeed struct {
	Entries []struct {
		ID    string `xml:"id"`
		Title string `xml:"title"`
		Links []struct {
			Href string `xml:"href,attr"`
		} `xml:"link"`
	} `xml:"entry"`
}

func parseHighestVersionFromAtom(raw []byte) (string, error) {
	var feed atomFeed
	var candidates []string
	if err := xml.Unmarshal(raw, &feed); err == nil {
		for _, entry := range feed.Entries {
			for _, lnk := range entry.Links {
				if m := releaseTagPathRe.FindStringSubmatch(lnk.Href); len(m) == 2 {
					candidates = append(candidates, m[1])
				}
			}
			if m := releaseTagPathRe.FindStringSubmatch(entry.ID); len(m) == 2 {
				candidates = append(candidates, m[1])
			}
			// GitHub Atom <id> often ends with "/v4.6.0-rc.1"
			if idx := strings.LastIndexByte(entry.ID, '/'); idx >= 0 {
				tok := strings.TrimPrefix(strings.TrimSpace(entry.ID[idx+1:]), "v")
				if ValidateSemVer(tok) {
					candidates = append(candidates, tok)
				}
			}
		}
	}
	if len(candidates) == 0 {
		for _, m := range releaseTagPathRe.FindAllStringSubmatch(string(raw), -1) {
			if len(m) == 2 {
				candidates = append(candidates, m[1])
			}
		}
	}
	best := ""
	for _, c := range candidates {
		if ValidateSemVer40(c) != nil {
			continue
		}
		if best == "" || CompareSemver(c, best) > 0 {
			best = c
		}
	}
	if best == "" {
		return "", errors.New("no valid OSCAR 4.0+ release versions found in releases.atom")
	}
	return best, nil
}

// FetchExpectedSHA256 downloads <downloadURL>.sha256 and extracts the first 64-hex token.
func FetchExpectedSHA256(ctx context.Context, shaURL string, allowCustom bool) (string, error) {
	client := newUpdaterHTTPClient(allowCustom, true, 30*time.Second)
	req, err := newAnonymousRequest(ctx, http.MethodGet, shaURL, allowCustom)
	if err != nil {
		return "", err
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("HTTP %d fetching %s", resp.StatusCode, shaURL)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return "", err
	}
	return parseSHA256Token(string(body))
}

func parseSHA256Token(text string) (string, error) {
	m := hex64TokenRe.FindStringSubmatch(text)
	if len(m) != 2 {
		return "", errors.New("no valid 64-hex SHA-256 digest found")
	}
	return strings.ToLower(m[1]), nil
}

// DownloadFile streams an HTTPS resource directly to dstPath with an O(1)-RAM buffer
// and strict maxBytes cap, returning HTTP status code on non-200 failure.
func DownloadFile(ctx context.Context, rawURL, dstPath string, allowCustom bool, maxBytes int64) (int, error) {
	client := newUpdaterHTTPClient(allowCustom, true, 15*time.Minute)
	req, err := newAnonymousRequest(ctx, http.MethodGet, rawURL, allowCustom)
	if err != nil {
		return 0, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return resp.StatusCode, fmt.Errorf("HTTP %d downloading %s", resp.StatusCode, rawURL)
	}
	out, err := os.OpenFile(dstPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return resp.StatusCode, err
	}
	buf := make([]byte, 1024*1024)
	n, copyErr := io.CopyBuffer(out, io.LimitReader(resp.Body, maxBytes+1), buf)
	syncErr := out.Sync()
	closeErr := out.Close()
	if copyErr != nil {
		_ = os.Remove(dstPath)
		return resp.StatusCode, copyErr
	}
	if n > maxBytes {
		_ = os.Remove(dstPath)
		return resp.StatusCode, fmt.Errorf("downloaded file exceeded %d byte safety limit", maxBytes)
	}
	if syncErr != nil {
		_ = os.Remove(dstPath)
		return resp.StatusCode, syncErr
	}
	if closeErr != nil {
		_ = os.Remove(dstPath)
		return resp.StatusCode, closeErr
	}
	return resp.StatusCode, nil
}
