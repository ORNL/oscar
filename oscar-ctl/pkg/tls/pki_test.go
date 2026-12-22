package tls

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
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

func TestInPlaceServerCrtPreservesInodeAndKeyBytes(t *testing.T) {
	tlsDir := filepath.Join(t.TempDir(), "tls")
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)

	initial, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar.local",
		SANs:       []string{"127.0.0.1"},
		KeyBits:    2048,
		Now:        now,
	})
	if err != nil {
		t.Fatalf("initial EnsureSelfSignedPKI: %v", err)
	}
	certPath := filepath.Join(tlsDir, ServerCertFile)
	keyPath := filepath.Join(tlsDir, ServerKeyFile)
	caPath := filepath.Join(tlsDir, LocalCACertFile)

	certFIBefore, err := os.Stat(certPath)
	if err != nil {
		t.Fatal(err)
	}
	keyBytesBefore, err := os.ReadFile(keyPath)
	if err != nil {
		t.Fatal(err)
	}
	caBytesBefore, err := os.ReadFile(caPath)
	if err != nil {
		t.Fatal(err)
	}

	// Planned renewal (RotateKey=false) must preserve server.crt inode, server.key bytes, SPKI, and local-ca.crt.
	renewed, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar.local",
		SANs:       []string{"127.0.0.1", "portal.example.org"},
		KeyBits:    2048,
		RotateKey:  false,
		Now:        now.Add(24 * time.Hour),
	})
	if err != nil {
		t.Fatalf("planned renewal: %v", err)
	}
	certFIAfter, err := os.Stat(certPath)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(certFIBefore, certFIAfter) {
		t.Fatal("planned renewal unlinked server.crt instead of updating in place")
	}
	keyBytesAfter, _ := os.ReadFile(keyPath)
	if !bytes.Equal(keyBytesBefore, keyBytesAfter) {
		t.Fatal("planned renewal rewrote server.key bytes unexpectedly")
	}
	caBytesAfter, _ := os.ReadFile(caPath)
	if !bytes.Equal(caBytesBefore, caBytesAfter) {
		t.Fatal("planned renewal rotated valid local-ca.crt unnecessarily")
	}
	if renewed.SPKISHA256Base64 != initial.SPKISHA256Base64 {
		t.Fatal("planned renewal changed leaf SPKI SHA-256")
	}

	// RotateKey=true must still preserve server.crt inode while rotating server.key & SPKI.
	rotated, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar.local",
		SANs:       []string{"127.0.0.1"},
		KeyBits:    2048,
		RotateKey:  true,
		Now:        now.Add(48 * time.Hour),
	})
	if err != nil {
		t.Fatalf("rotate-key renewal: %v", err)
	}
	certFIRotated, err := os.Stat(certPath)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(certFIBefore, certFIRotated) {
		t.Fatal("--rotate-key unlinked server.crt instead of updating in place")
	}
	if rotated.SPKISHA256Base64 == initial.SPKISHA256Base64 {
		t.Fatal("--rotate-key did not change leaf SPKI SHA-256")
	}

	// ImportTLS must also update server.crt in place and remove local-ca.{crt,key}.
	extDir := t.TempDir()
	extCertPath, extKeyPath := generateTestExternalCACert(t, extDir, "Corporate Test CA", "oscar.local", []string{"oscar.local"}, now, now.Add(365*24*time.Hour), false)
	imported, err := ImportTLS(tlsDir, extCertPath, extKeyPath, []string{"oscar.local"}, now)
	if err != nil {
		t.Fatalf("ImportTLS: %v", err)
	}
	certFIImported, err := os.Stat(certPath)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(certFIBefore, certFIImported) {
		t.Fatal("ImportTLS unlinked server.crt instead of updating in place")
	}
	if imported.Origin != "ca-issued" || imported.HasLocalCA {
		t.Fatalf("expected ca-issued without local-ca after ImportTLS, got %+v", imported)
	}
}

func TestInspectTLSOriginsExpiryAndValidateHostname(t *testing.T) {
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)

	// 1. RFC 5280 empty-Subject SAN-only external CA cert -> origin=ca-issued + MissingSANs detection
	dirEmpty := filepath.Join(t.TempDir(), "tls")
	_ = os.MkdirAll(dirEmpty, 0o700)
	certPath, keyPath := generateTestExternalCACert(t, dirEmpty, "Enterprise Root CA", "", []string{"san-only.local"}, now.Add(-time.Hour), now.Add(30*24*time.Hour), true)
	_ = os.Rename(certPath, filepath.Join(dirEmpty, ServerCertFile))
	_ = os.Rename(keyPath, filepath.Join(dirEmpty, ServerKeyFile))

	insp, err := InspectTLSWithSANs(dirEmpty, []string{"san-only.local", "missing.local"}, now)
	if err != nil {
		t.Fatalf("InspectTLSWithSANs: %v", err)
	}
	if insp.Origin != "ca-issued" || insp.Expired || !insp.KeyMatchesCert {
		t.Fatalf("unexpected inspection for empty-subject CA cert: %+v", insp)
	}
	if len(insp.MissingSANs) != 1 || insp.MissingSANs[0] != "missing.local" {
		t.Fatalf("expected missing SAN [missing.local], got %v", insp.MissingSANs)
	}

	// 2. Expired 2-tier OSCAR Local Root CA leaf cert must remain origin=self-signed even without local-ca.crt!
	dirLocalExp := filepath.Join(t.TempDir(), "tls")
	if _, err := EnsureSelfSignedPKI(GenerateOptions{
		TLSDir:       dirLocalExp,
		CommonName:   "oscar.local",
		KeyBits:      2048,
		ValidityDays: 1,
		Now:          now.Add(-48 * time.Hour),
	}); err != nil {
		t.Fatalf("EnsureSelfSignedPKI expired fixture: %v", err)
	}
	_ = os.Remove(filepath.Join(dirLocalExp, LocalCACertFile))
	expLocal, err := InspectTLS(dirLocalExp, now)
	if err != nil {
		t.Fatalf("InspectTLS expired local: %v", err)
	}
	if expLocal.Origin != "self-signed" || !expLocal.Expired {
		t.Fatalf("expired OSCAR Local Root CA cert should remain self-signed & expired, got %+v", expLocal)
	}

	// 3. ValidateHostname edge cases
	for _, valid := range []string{"oscar.local", "localhost", "a1", "127.0.0.1", "10.20.30.40", "::1", "[::1]", "oscar-gate-01.site.example.org"} {
		if err := ValidateHostname(valid); err != nil {
			t.Fatalf("expected valid hostname %q, got error: %v", valid, err)
		}
	}
	for _, invalid := range []string{"", "-bad.local", "bad-.local", "foo..bar", "; rm -rf /", "999.999.999.999", "bad host", "foo:bar"} {
		if err := ValidateHostname(invalid); err == nil {
			t.Fatalf("expected invalid hostname %q to be rejected", invalid)
		}
	}
}

func TestNetworkSANDiscovery(t *testing.T) {
	tmp := t.TempDir()
	netplan := filepath.Join(tmp, "90-oscar-site.yaml")
	yaml := "network:\n  ethernets:\n    eth0:\n      addresses:\n        - 192.168.50.10/24\n        - 10.20.30.40/16\n"
	if err := os.WriteFile(netplan, []byte(yaml), 0o600); err != nil {
		t.Fatal(err)
	}

	sans := DiscoverNetworkSANs(context.Background(), NetworkDiscoveryOptions{
		StagedNetplanPath: netplan,
		SkipInterfaces:    true,
		TailscaleStatusJSONFn: func(context.Context) ([]byte, error) {
			return []byte(`{"Self":{"DNSName":"oscar-site.example-tailnet.ts.net."}}`), nil
		},
	})
	want := []string{"192.168.50.10", "10.20.30.40", "oscar-site.example-tailnet.ts.net"}
	if len(sans) != len(want) {
		t.Fatalf("expected %v, got %v", want, sans)
	}
	for i := range want {
		if sans[i] != want[i] {
			t.Fatalf("index %d: expected %q, got %q", i, want[i], sans[i])
		}
	}
}

func generateTestExternalCACert(t *testing.T, dir, caCN, leafCN string, dnsSANs []string, notBefore, notAfter time.Time, emptySubject bool) (string, string) {
	t.Helper()
	caKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(100),
		Subject:               pkix.Name{CommonName: caCN},
		NotBefore:             notBefore.Add(-time.Hour),
		NotAfter:              notAfter.Add(365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatal(err)
	}

	leafKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	subj := pkix.Name{CommonName: leafCN}
	if emptySubject {
		subj = pkix.Name{}
	}
	var ips []net.IP
	var dns []string
	for _, s := range dnsSANs {
		if ip := net.ParseIP(s); ip != nil {
			ips = append(ips, ip)
		} else {
			dns = append(dns, s)
		}
	}
	leafTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(200),
		Subject:               subj,
		NotBefore:             notBefore,
		NotAfter:              notAfter,
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  false,
		DNSNames:              dns,
		IPAddresses:           ips,
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, &leafKey.PublicKey, caKey)
	if err != nil {
		t.Fatal(err)
	}
	certFile := filepath.Join(dir, "ext-leaf.crt")
	keyFile := filepath.Join(dir, "ext-leaf.key")
	if err := os.WriteFile(certFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}), 0o644); err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(leafKey)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyFile, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}), 0o600); err != nil {
		t.Fatal(err)
	}
	return certFile, keyFile
}
