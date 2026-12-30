package bundle

import (
	"archive/zip"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
)

func writeFile(t *testing.T, p string, data []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, data, 0o644); err != nil {
		t.Fatal(err)
	}
}

func shaHex(b []byte) string {
	s := sha256.Sum256(b)
	return hex.EncodeToString(s[:])
}

func TestVerifyBundleDirectoryParityAndSecurity(t *testing.T) {
	dir := t.TempDir()
	f1 := []byte("#!/usr/bin/env bash\necho ok\n")
	f2 := []byte("OSCAR_VERSION=4.5.24\n")
	writeFile(t, filepath.Join(dir, "oscar.sh"), f1)
	writeFile(t, filepath.Join(dir, ".env.example"), f2)

	// Allowed post-init / post-DR reserved runtime files on disk MUST be tolerated.
	writeFile(t, filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=4.5.24\n"))
	writeFile(t, filepath.Join(dir, "tls", "local-ca.crt"), []byte("ca-cert"))
	writeFile(t, filepath.Join(dir, "tls", "local-ca.key"), []byte("ca-key"))
	writeFile(t, filepath.Join(dir, "tls", "server.crt"), []byte("srv-cert"))
	writeFile(t, filepath.Join(dir, "tls", "server.key"), []byte("srv-key"))
	writeFile(t, filepath.Join(dir, "host-health", "status.json"), []byte(`{"ok":true}`))
	writeFile(t, filepath.Join(dir, "host-ipc", "host-admin-control", "requests", "req-1.json"), []byte(`{}`))
	writeFile(t, filepath.Join(dir, "pre-restore-usb-20261220T120000Z-deadbeef", "tls", "local-ca.crt"), []byte("bk"))

	sums := fmt.Sprintf("%s *oscar.sh\n%s *.env.example\n", shaHex(f1), shaHex(f2))
	writeFile(t, filepath.Join(dir, "SHA256SUMS"), []byte(sums))

	res, err := VerifyBundleDirectory(dir, VerifyOptions{WriteReceipt: true})
	if err != nil {
		t.Fatalf("VerifyBundleDirectory valid bundle failed: %v", err)
	}
	if res.VerifiedFiles != 2 {
		t.Fatalf("expected 2 verified files, got %d", res.VerifiedFiles)
	}
	receiptBytes, err := os.ReadFile(filepath.Join(dir, ".bundle-verified"))
	if err != nil {
		t.Fatalf("missing receipt: %v", err)
	}
	if strings.TrimSpace(string(receiptBytes)) != res.ManifestHash {
		t.Fatalf("receipt hash mismatch: got %q want %q", strings.TrimSpace(string(receiptBytes)), res.ManifestHash)
	}

	// Extra undeclared file on disk must fail
	extraPath := filepath.Join(dir, "rogue.sh")
	writeFile(t, extraPath, []byte("rogue"))
	if _, err := VerifyBundleDirectory(dir, VerifyOptions{}); err == nil {
		t.Fatal("expected undeclared extra file to fail exact inventory verification")
	}
	_ = os.Remove(extraPath)

	// Reserved path listed INSIDE SHA256SUMS must be rejected (case-insensitively!)
	badSums := sums + fmt.Sprintf("%s *TLS/local-ca.crt\n", shaHex([]byte("ca-cert")))
	writeFile(t, filepath.Join(dir, "SHA256SUMS"), []byte(badSums))
	if _, err := VerifyBundleDirectory(dir, VerifyOptions{}); err == nil {
		t.Fatal("expected reserved path inside SHA256SUMS to be rejected")
	}

	// Symlink on disk must be rejected
	if runtime.GOOS != "windows" {
		writeFile(t, filepath.Join(dir, "SHA256SUMS"), []byte(sums))
		linkPath := filepath.Join(dir, "evil-link")
		if err := os.Symlink(filepath.Join(dir, "oscar.sh"), linkPath); err != nil {
			t.Fatal(err)
		}
		if _, err := VerifyBundleDirectory(dir, VerifyOptions{}); err == nil {
			t.Fatal("expected symlink inside bundle to be rejected")
		}
	}
}

func TestVerifyBundleDirectoryStrictTextAndBinarySHA256SUMSParity(t *testing.T) {
	dir := t.TempDir()
	f1 := []byte("#!/usr/bin/env bash\necho text-mode\n")
	f2 := []byte("OSCAR_VERSION=4.6.7\n")
	writeFile(t, filepath.Join(dir, "oscar.sh"), f1)
	writeFile(t, filepath.Join(dir, ".env.example"), f2)

	// 1. Strict GNU sha256sum text mode ("  ") succeeds
	textSums := fmt.Sprintf("%s  oscar.sh\n%s  .env.example\n", shaHex(f1), shaHex(f2))
	writeFile(t, filepath.Join(dir, "SHA256SUMS"), []byte(textSums))
	res, err := VerifyBundleDirectory(dir, VerifyOptions{})
	if err != nil || res.VerifiedFiles != 2 {
		t.Fatalf("expected strict two-space text SHA256SUMS to succeed, got res=%+v err=%v", res, err)
	}

	// 2. Mixed GNU binary (" *") and text ("  ") succeeds
	mixedSums := fmt.Sprintf("%s *oscar.sh\n%s  .env.example\n", shaHex(f1), shaHex(f2))
	writeFile(t, filepath.Join(dir, "SHA256SUMS"), []byte(mixedSums))
	res, err = VerifyBundleDirectory(dir, VerifyOptions{})
	if err != nil || res.VerifiedFiles != 2 {
		t.Fatalf("expected mixed binary+text SHA256SUMS to succeed, got res=%+v err=%v", res, err)
	}

	// 3. Invalid separators, non-trimmed triple space, traversal, reserved path, and case collision MUST fail closed
	badCases := []struct {
		name string
		sums string
	}{
		{"single-space", fmt.Sprintf("%s oscar.sh\n%s  .env.example\n", shaHex(f1), shaHex(f2))},
		{"tab-separator", fmt.Sprintf("%s\toscar.sh\n%s  .env.example\n", shaHex(f1), shaHex(f2))},
		{"triple-space-no-trim", fmt.Sprintf("%s   oscar.sh\n%s  .env.example\n", shaHex(f1), shaHex(f2))},
		{"traversal-text-mode", fmt.Sprintf("%s  ../oscar.sh\n%s  .env.example\n", shaHex(f1), shaHex(f2))},
		{"reserved-text-mode", textSums + fmt.Sprintf("%s  TLS/local-ca.crt\n", shaHex([]byte("x")))},
		{"case-collision-text-mode", fmt.Sprintf("%s  oscar.sh\n%s  OSCAR.SH\n%s  .env.example\n", shaHex(f1), shaHex(f1), shaHex(f2))},
	}
	for _, tc := range badCases {
		writeFile(t, filepath.Join(dir, "SHA256SUMS"), []byte(tc.sums))
		if _, err := VerifyBundleDirectory(dir, VerifyOptions{}); err == nil {
			t.Fatalf("case %s: expected VerifyBundleDirectory to fail closed", tc.name)
		}
	}
}

func TestExtractZipSafeRejectsZipSlipAndSymlinks(t *testing.T) {
	tmp := t.TempDir()

	// 1. Valid OSCAR-style zip
	goodZip := filepath.Join(tmp, "good.zip")
	func() {
		f, err := os.Create(goodZip)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		zw := zip.NewWriter(f)
		h := &zip.FileHeader{Name: "oscar-4.5.24/oscar.sh", Method: zip.Deflate}
		h.SetMode(0o755)
		w, _ := zw.CreateHeader(h)
		_, _ = w.Write([]byte("#!/usr/bin/env bash\n"))
		w2, _ := zw.Create("oscar-4.5.24/compose.yaml")
		_, _ = w2.Write([]byte("services: {}\n"))
		_ = zw.Close()
	}()

	dst := filepath.Join(tmp, "out")
	relRoot, err := ExtractZipSafe(goodZip, dst, ExtractOptions{})
	if err != nil {
		t.Fatalf("ExtractZipSafe good zip failed: %v", err)
	}
	if filepath.Base(relRoot) != "oscar-4.5.24" {
		t.Fatalf("expected release root oscar-4.5.24, got %s", relRoot)
	}

	// 2. Zip-Slip traversal rejected before any files are extracted
	evilZip := filepath.Join(tmp, "evil.zip")
	func() {
		f, _ := os.Create(evilZip)
		defer f.Close()
		zw := zip.NewWriter(f)
		w, _ := zw.Create("oscar-4.5.24/../../escape.txt")
		_, _ = w.Write([]byte("pwned"))
		_ = zw.Close()
	}()
	if _, err := ExtractZipSafe(evilZip, filepath.Join(tmp, "evil-out"), ExtractOptions{}); err == nil {
		t.Fatal("expected Zip-Slip archive to be rejected")
	}

	// 3. Symlink entry rejected
	symZip := filepath.Join(tmp, "sym.zip")
	func() {
		f, _ := os.Create(symZip)
		defer f.Close()
		zw := zip.NewWriter(f)
		h := &zip.FileHeader{Name: "oscar-4.5.24/link"}
		h.SetMode(os.ModeSymlink | 0o777)
		w, _ := zw.CreateHeader(h)
		_, _ = w.Write([]byte("/etc/passwd"))
		_ = zw.Close()
	}()
	if _, err := ExtractZipSafe(symZip, filepath.Join(tmp, "sym-out"), ExtractOptions{}); err == nil {
		t.Fatal("expected symlink archive entry to be rejected")
	}
}

func TestDownloadAndVerifyOscarAssetAndUbuntuDiscovery(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pubDER, _ := x509.MarshalPKIXPublicKey(pub)
	pubPEM := pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: pubDER})

	tmp := t.TempDir()
	pubPath := filepath.Join(tmp, "release-signing-pubkey.pem")
	writeFile(t, pubPath, pubPEM)

	assetBytes := []byte("PK-mock-oscar-4.5.24-release-payload-content-for-range-resume-test")
	assetSig := ed25519.Sign(priv, assetBytes)
	sumsBytes := []byte(fmt.Sprintf("%s *oscar-4.5.24.zip\n", shaHex(assetBytes)))
	sumsSig := ed25519.Sign(priv, sumsBytes)

	ubuntuSums := strings.Join([]string{
		"1111111111111111111111111111111111111111111111111111111111111111 *ubuntu-26.04-live-server-amd64.iso",
		"2222222222222222222222222222222222222222222222222222222222222222 *ubuntu-26.04.2-live-server-amd64.iso",
		"3333333333333333333333333333333333333333333333333333333333333333 *ubuntu-26.04.1-live-server-amd64.iso",
		"4444444444444444444444444444444444444444444444444444444444444444 *ubuntu-26.04.1-desktop-amd64.iso",
	}, "\n") + "\n"

	mux := http.NewServeMux()
	mux.HandleFunc("/releases/latest", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/releases/tag/v4.5.24", http.StatusFound)
	})
	mux.HandleFunc("/releases/tag/v4.5.24", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	mux.HandleFunc("/releases/download/v4.5.24/OSCAR-4.5.24-SHA256SUMS.txt", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(sumsBytes)
	})
	mux.HandleFunc("/releases/download/v4.5.24/OSCAR-4.5.24-SHA256SUMS.txt.sig", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(sumsSig)
	})
	mux.HandleFunc("/releases/download/v4.5.24/oscar-4.5.24.zip.sig", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(assetSig)
	})
	mux.HandleFunc("/releases/download/v4.5.24/oscar-4.5.24.zip", func(w http.ResponseWriter, r *http.Request) {
		http.ServeContent(w, r, "oscar-4.5.24.zip", time.Time{}, strings.NewReader(string(assetBytes)))
	})
	mux.HandleFunc("/26.04/SHA256SUMS", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(ubuntuSums))
	})

	srv := httptest.NewServer(mux)
	defer srv.Close()

	// Verify non-HTTPS is refused by default!
	strictDL := NewDownloader()
	strictDL.AllowCustomURLs = false
	if _, err := strictDL.DiscoverLatestOscarVersion(context.Background(), srv.URL); err == nil {
		t.Fatal("strict downloader must refuse plain http:// URL")
	}

	dl := NewDownloader()
	dl.AllowCustomURLs = true
	cacheDir := filepath.Join(tmp, "cache")

	// Pre-seed a partial .part file to exercise HTTP 206 Range resume!
	writeFile(t, filepath.Join(cacheDir, "oscar-4.5.24.zip.part"), assetBytes[:12])

	verified, err := dl.DownloadAndVerifyOscarAsset(context.Background(), "standard", "", cacheDir, srv.URL, pubPath, nil)
	if err != nil {
		t.Fatalf("DownloadAndVerifyOscarAsset failed: %v", err)
	}
	if verified.Version != "4.5.24" || verified.Verified != "ed25519+sha256" {
		t.Fatalf("unexpected verified asset result: %+v", verified)
	}
	gotHash, err := crypto.SHA256File(verified.Path)
	if err != nil || gotHash != shaHex(assetBytes) {
		t.Fatalf("downloaded asset hash mismatch: got %s err %v", gotHash, err)
	}

	// Verify Ubuntu ISO highest point-release selection
	iso, err := dl.DiscoverUbuntuISO(context.Background(), "26.04", "server", srv.URL)
	if err != nil {
		t.Fatalf("DiscoverUbuntuISO failed: %v", err)
	}
	if iso.Filename != "ubuntu-26.04.2-live-server-amd64.iso" {
		t.Fatalf("expected newest point release 26.04.2, got %s", iso.Filename)
	}
}
