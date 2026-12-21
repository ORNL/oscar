package tls

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestTwoTierLocalPKIAndSPKIContinuityOnPlannedRenewal(t *testing.T) {
	tlsDir := filepath.Join(t.TempDir(), "tls")
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)

	// 1. Initial 2-tier PKI generation (default RSA-3072)
	initial, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar.local",
		SANs:       []string{"localhost", "127.0.0.1", "10.20.30.40", "::1"},
		Now:        now,
	})
	if err != nil {
		t.Fatalf("EnsureSelfSignedPKI initial: %v", err)
	}
	if initial.IsCA {
		t.Fatal("leaf server.crt MUST have IsCA=false (Firefox rejects CA:TRUE end-entity certs)")
	}
	if !initial.HasLocalCA || !initial.VerifiedByLocalCA {
		t.Fatalf("expected valid 2-tier Local Site Root CA chain, got %+v", initial)
	}
	if initial.Origin != "self-signed" {
		t.Fatalf("expected origin=self-signed, got %q", initial.Origin)
	}
	if initial.TrustCertFile != LocalCACertFile {
		t.Fatalf("expected trustCertFile=%s, got %s", LocalCACertFile, initial.TrustCertFile)
	}
	if !initial.KeyMatchesCert {
		t.Fatal("expected keyMatchesCert=true")
	}
	if runtime.GOOS != "windows" {
		fi, err := os.Stat(filepath.Join(tlsDir, LocalCAKeyFile))
		if err != nil {
			t.Fatal(err)
		}
		if fi.Mode().Perm() != 0o600 {
			t.Fatalf("expected local-ca.key mode 0600, got %04o", fi.Mode().Perm())
		}
	}

	// Cross-check with openssl verify if installed
	if _, err := exec.LookPath("openssl"); err == nil {
		cmd := exec.Command("openssl", "verify", "-CAfile", filepath.Join(tlsDir, LocalCACertFile), filepath.Join(tlsDir, ServerCertFile))
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("openssl verify failed: %v\n%s", err, out)
		}
	}

	// 2. Planned renewal (RotateKey=false) adding a new SAN must preserve BOTH Local Root CA AND leaf SPKI pin!
	renewed, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar.local",
		SANs:       []string{"localhost", "127.0.0.1", "oscar-site.example.org"},
		RotateKey:  false,
		Now:        now.Add(24 * time.Hour),
	})
	if err != nil {
		t.Fatalf("EnsureSelfSignedPKI planned renewal: %v", err)
	}
	if renewed.TrustCertSHA256 != initial.TrustCertSHA256 {
		t.Fatal("planned renewal must reuse valid Local Root CA")
	}
	if renewed.SPKISHA256Base64 != initial.SPKISHA256Base64 {
		t.Fatalf("planned renewal broke SPKI continuity:\n before: %s\n  after: %s", initial.SPKISHA256Base64, renewed.SPKISHA256Base64)
	}
	if renewed.CertSHA256 == initial.CertSHA256 {
		t.Fatal("expected refreshed leaf certificate to have a new serial/bytes")
	}

	// 3. Explicit --rotate-key must rotate the leaf keypair (new SPKI) while still reusing the Local Root CA
	rotated, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar.local",
		SANs:       []string{"localhost", "127.0.0.1"},
		KeyBits:    2048,
		RotateKey:  true,
		Now:        now.Add(48 * time.Hour),
	})
	if err != nil {
		t.Fatalf("EnsureSelfSignedPKI rotate-key: %v", err)
	}
	if rotated.TrustCertSHA256 != initial.TrustCertSHA256 {
		t.Fatal("rotate-key should preserve valid Local Root CA")
	}
	if rotated.SPKISHA256Base64 == initial.SPKISHA256Base64 {
		t.Fatal("rotate-key=true MUST produce a new leaf SPKI pin")
	}
	if !rotated.VerifiedByLocalCA {
		t.Fatal("rotated leaf cert must verify against Local Root CA")
	}
}

func TestSymlinkTLSDirOrLeafRejected(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlink creation requires elevated privileges on Windows")
	}
	tmp := t.TempDir()
	realDir := filepath.Join(tmp, "real-tls")
	if err := os.MkdirAll(realDir, 0o700); err != nil {
		t.Fatal(err)
	}
	linkDir := filepath.Join(tmp, "link-tls")
	if err := os.Symlink(realDir, linkDir); err != nil {
		t.Fatal(err)
	}
	if _, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:     linkDir,
		CommonName: "oscar.local",
		KeyBits:    2048,
	}); err == nil {
		t.Fatal("expected symlinked TLS directory to be rejected")
	}
}
