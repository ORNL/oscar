package bundle

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSignedImagerManifestFutureLTSAndPrunedReleaseError(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pubDER, _ := x509.MarshalPKIXPublicKey(pub)
	pubPEM := pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: pubDER})

	tmp := t.TempDir()
	pubPath := filepath.Join(tmp, "pubkey.pem")
	_ = os.WriteFile(pubPath, pubPEM, 0o644)

	manifestObj := ImagerManifest{
		SchemaVersion:           1,
		LatestVersion:           "4.9.0",
		MinImagerVersion:        "4.5.24",
		RecommendedUbuntuSeries: "28.04",
		UbuntuSeries: []UbuntuSeriesOption{
			{Series: "28.04", Label: "Ubuntu 28.04 LTS (Recommended)", Recommended: true, Profiles: []string{"server", "desktop"}},
			{Series: "26.04", Label: "Ubuntu 26.04 LTS (Previous LTS)", Recommended: false, Profiles: []string{"server", "desktop"}},
		},
	}
	manBytes, _ := json.MarshalIndent(manifestObj, "", "  ")
	manSig := ed25519.Sign(priv, manBytes)

	tamper := false
	omitManifest := false

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/ORNL/oscar/releases/latest":
			http.Redirect(w, r, "/ORNL/oscar/releases/tag/v4.9.0", http.StatusFound)
		case "/ORNL/oscar/releases/tag/v4.9.0":
			w.WriteHeader(http.StatusOK)
		case "/ORNL/oscar/releases/download/v4.9.0/imager-manifest.json":
			if omitManifest {
				http.NotFound(w, r)
				return
			}
			if tamper {
				_, _ = w.Write([]byte(`{"schemaVersion":1,"latestVersion":"9.9.9","recommendedUbuntuSeries":"28.04","ubuntuSeries":[]}`))
				return
			}
			_, _ = w.Write(manBytes)
		case "/ORNL/oscar/releases/download/v4.9.0/imager-manifest.json.sig":
			_, _ = w.Write(manSig)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	dl := NewDownloader()
	dl.AllowCustomURLs = true
	base := srv.URL + "/ORNL/oscar"

	// 1. Valid Ed25519-signed manifest with future Ubuntu 28.04 LTS
	got, err := dl.FetchSignedImagerManifest(context.Background(), base, pubPath, filepath.Join(tmp, "c1"))
	if err != nil {
		t.Fatalf("FetchSignedImagerManifest failed: %v", err)
	}
	if !got.SignatureVerified || got.LatestVersion != "4.9.0" || got.RecommendedUbuntuSeries != "28.04" {
		t.Fatalf("unexpected verified manifest: %+v", got)
	}

	// 2. Tampered manifest MUST fail closed!
	tamper = true
	if _, err := dl.FetchSignedImagerManifest(context.Background(), base, pubPath, filepath.Join(tmp, "c2")); err == nil || !strings.Contains(err.Error(), "Ed25519 signature verification FAILED") {
		t.Fatalf("expected tampered manifest to fail closed, got: %v", err)
	}
	tamper = false

	// 3. Pre-4.5.24 release without imager-manifest.json (404) falls back cleanly with live Latest version
	omitManifest = true
	fb, err := dl.FetchSignedImagerManifest(context.Background(), base, pubPath, filepath.Join(tmp, "c3"))
	if err != nil || fb.LatestVersion != "4.9.0" || fb.Source != "github-latest-fallback" {
		t.Fatalf("unexpected 404 fallback manifest: %+v err=%v", fb, err)
	}

	// 4. Explicitly pinned pruned older version returns ErrReleaseAssetPruned pointing to Latest v4.9.0
	_, err = dl.DownloadAndVerifyOscarAsset(context.Background(), "standard", "4.5.10", filepath.Join(tmp, "c4"), base, pubPath, nil)
	var pruned *ErrReleaseAssetPruned
	if !errors.As(err, &pruned) {
		t.Fatalf("expected ErrReleaseAssetPruned, got: %v", err)
	}
	if pruned.RequestedVersion != "4.5.10" || pruned.LatestVersion != "4.9.0" {
		t.Fatalf("unexpected pruned error fields: %+v", pruned)
	}

	// 5. DiscoverUbuntuISO accepts future YY.MM series (28.04) and rejects traversal
	isoSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/28.04/SHA256SUMS" {
			_, _ = w.Write([]byte("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa *ubuntu-28.04.1-live-server-amd64.iso\n"))
			return
		}
		http.NotFound(w, r)
	}))
	defer isoSrv.Close()
	iso, err := dl.DiscoverUbuntuISO(context.Background(), "28.04", "server", isoSrv.URL)
	if err != nil || iso.Filename != "ubuntu-28.04.1-live-server-amd64.iso" {
		t.Fatalf("DiscoverUbuntuISO 28.04 failed: %+v err=%v", iso, err)
	}
	if _, err := dl.DiscoverUbuntuISO(context.Background(), "../etc", "server", isoSrv.URL); err == nil {
		t.Fatal("expected traversal series to be rejected")
	}
}
