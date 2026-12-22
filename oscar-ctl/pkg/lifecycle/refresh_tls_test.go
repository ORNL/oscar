package lifecycle

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"testing"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
)

func setupTestDeployment(t *testing.T) (*Manager, string, *[]string) {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  oscar: {}\n  gateway: {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".env.example"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_DEPLOYMENT_ID=\nOSCAR_HOSTNAME=oscar-site.local\nOSCAR_HTTPS_PORT=8443\nOSCAR_BACKUP_MODE=disabled\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555\nOSCAR_HOSTNAME=oscar-site.local\nOSCAR_HTTPS_PORT=8443\nOSCAR_BACKUP_MODE=disabled\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	_ = os.MkdirAll(filepath.Join(dir, "secrets"), 0o700)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "oscar-admin-password.txt"), []byte("admin-pw\n"), 0o600)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "oscar-db-password.txt"), []byte("db-pw\n"), 0o600)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "postgres-bootstrap-password.txt"), []byte("pg-pw\n"), 0o600)
	mgr, err := NewManager(dir, runtime.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	mgr.IsAdminFunc = func() bool { return true }
	mgr.AllowDarwinTest = true
	var calls []string
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		calls = append(calls, joined)
		if strings.Contains(joined, "ps --status running gateway") {
			return "oscar-gateway-1   running   gateway\n", "", 0, nil
		}
		return "ok", "", 0, nil
	}
	return mgr, dir, &calls
}

func writeExternalCAFixture(t *testing.T, dir, prefix, caCN, leafCN string, sans []string, notBefore, notAfter time.Time, emptySubject bool) (string, string) {
	t.Helper()
	caKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1001),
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
	for _, s := range sans {
		if ip := net.ParseIP(s); ip != nil {
			ips = append(ips, ip)
		} else {
			dns = append(dns, s)
		}
	}
	leafTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(2002),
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
	certPath := filepath.Join(dir, prefix+".crt")
	keyPath := filepath.Join(dir, prefix+".key")
	if err := os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}), 0o644); err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(leafKey)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}), 0o600); err != nil {
		t.Fatal(err)
	}
	return certPath, keyPath
}

func TestRefreshTLSFailFastAndCAIssuedCertGuard(t *testing.T) {
	mgr, dir, calls := setupTestDeployment(t)
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)
	mgr.NowFunc = func() time.Time { return now }
	mgr.HostsFilePath = filepath.Join(t.TempDir(), "hosts")
	_ = os.WriteFile(mgr.HostsFilePath, []byte("127.0.0.1 localhost\n"), 0o644)
	mgr.FirefoxPoliciesDir = filepath.Join(t.TempDir(), "firefox-policies")

	caTmp := t.TempDir()
	validCert, validKey := writeExternalCAFixture(t, caTmp, "valid", "Site Enterprise CA", "oscar-site.local", []string{"oscar-site.local"}, now.Add(-time.Hour), now.Add(365*24*time.Hour), false)
	emptyCert, emptyKey := writeExternalCAFixture(t, caTmp, "empty", "Site Enterprise CA", "", []string{"oscar-site.local"}, now.Add(-time.Hour), now.Add(365*24*time.Hour), true)
	expiredCert, expiredKey := writeExternalCAFixture(t, caTmp, "expired", "Site Enterprise CA", "oscar-site.local", []string{"oscar-site.local"}, now.Add(-48*time.Hour), now.Add(-24*time.Hour), false)
	importCert, importKey := writeExternalCAFixture(t, caTmp, "import", "Site Enterprise CA", "new-import.local", []string{"new-import.local"}, now.Add(-time.Hour), now.Add(365*24*time.Hour), false)
	_, wrongKey := writeExternalCAFixture(t, caTmp, "wrong", "Other CA", "other.local", []string{"other.local"}, now.Add(-time.Hour), now.Add(365*24*time.Hour), false)

	tlsDir := filepath.Join(dir, "tls")
	_ = os.MkdirAll(tlsDir, 0o700)
	installPair := func(c, k string) {
		cb, _ := os.ReadFile(c)
		kb, _ := os.ReadFile(k)
		_ = os.WriteFile(filepath.Join(tlsDir, "server.crt"), cb, 0o644)
		_ = os.WriteFile(filepath.Join(tlsDir, "server.key"), kb, 0o644)
	}
	installPair(validCert, validKey)

	envBefore, _ := os.ReadFile(filepath.Join(dir, ".env"))
	crtBefore, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt"))
	keyBefore, _ := os.ReadFile(filepath.Join(tlsDir, "server.key"))

	// 1. --certificate without --tls-mode import fails fast
	if _, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		CertificatePath:   importCert,
		PrivateKeyPath:    importKey,
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	}); err == nil {
		t.Fatal("expected --certificate without --tls-mode import to fail fast")
	}

	// 2. --rotate-key with --tls-mode import fails fast without touching .env or tls/
	if _, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		TLSMode:           "import",
		TLSModeExplicit:   true,
		RotateKey:         true,
		CertificatePath:   importCert,
		PrivateKeyPath:    importKey,
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	}); err == nil || !strings.Contains(err.Error(), "--rotate-key cannot be used with --tls-mode import") {
		t.Fatalf("expected --rotate-key + --tls-mode import fail-fast error, got %v", err)
	}
	if cur, _ := os.ReadFile(filepath.Join(dir, ".env")); !bytes.Equal(cur, envBefore) {
		t.Fatal(".env mutated on --rotate-key + --tls-mode import failure")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt")); !bytes.Equal(cur, crtBefore) {
		t.Fatal("server.crt mutated on --rotate-key + --tls-mode import failure")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.key")); !bytes.Equal(cur, keyBefore) {
		t.Fatal("server.key mutated on --rotate-key + --tls-mode import failure")
	}

	// 3. Valid external CA-issued cert preserved untouched, warns on uncovered SAN, never mutates .env or recreates gateway
	*calls = nil
	res, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "other-host.local",
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	})
	if err != nil {
		t.Fatalf("valid CA preservation should succeed cleanly: %v", err)
	}
	if !res.PreservedCA || res.GatewayRecreated {
		t.Fatalf("expected PreservedCA=true, GatewayRecreated=false; got %+v", res)
	}
	if len(res.Warnings) == 0 || !strings.Contains(res.Warnings[0], "other-host.local") {
		t.Fatalf("expected missing SAN warning for other-host.local, got %v", res.Warnings)
	}
	if cur, _ := os.ReadFile(filepath.Join(dir, ".env")); !bytes.Equal(cur, envBefore) {
		t.Fatal(".env was mutated while preserving CA-issued cert")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt")); !bytes.Equal(cur, crtBefore) {
		t.Fatal("valid CA-issued server.crt was overwritten")
	}
	if len(*calls) != 0 {
		t.Fatalf("expected zero docker compose calls when preserving CA-issued cert, got %v", *calls)
	}

	// 4. RFC 5280 empty-Subject SAN-only external CA cert is detected & preserved
	installPair(emptyCert, emptyKey)
	emptyBefore, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt"))
	resEmpty, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "another.local",
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	})
	if err != nil || !resEmpty.PreservedCA {
		t.Fatalf("expected empty-Subject CA cert to be preserved, got res=%+v err=%v", resEmpty, err)
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt")); !bytes.Equal(cur, emptyBefore) {
		t.Fatal("empty-Subject CA cert was overwritten")
	}

	// 5. Expired CA-issued cert fails closed without mutating .env or tls/
	installPair(expiredCert, expiredKey)
	expBefore, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt"))
	if _, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "another.local",
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	}); err == nil {
		t.Fatal("expected expired CA-issued cert to fail closed")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt")); !bytes.Equal(cur, expBefore) {
		t.Fatal("expired CA cert was overwritten")
	}
	if cur, _ := os.ReadFile(filepath.Join(dir, ".env")); !bytes.Equal(cur, envBefore) {
		t.Fatal(".env mutated on expired CA failure")
	}

	// 6. Mismatched CA cert/key fails closed without mutating .env
	installPair(validCert, wrongKey)
	if _, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "another.local",
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	}); err == nil {
		t.Fatal("expected mismatched CA cert/key to fail closed")
	}
	if cur, _ := os.ReadFile(filepath.Join(dir, ".env")); !bytes.Equal(cur, envBefore) {
		t.Fatal(".env mutated on mismatched CA key failure")
	}

	// 7. Explicit --tls-mode import replaces cert in-place, updates .env, and force-recreates gateway!
	installPair(validCert, validKey)
	fiBeforeImport, _ := os.Stat(filepath.Join(tlsDir, "server.crt"))
	*calls = nil
	resImport, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "new-import.local",
		TLSMode:           "import",
		TLSModeExplicit:   true,
		CertificatePath:   importCert,
		PrivateKeyPath:    importKey,
		NoAutoNetworkSANs: true,
		AddHostsEntry:     true,
	})
	if err != nil {
		t.Fatalf("explicit --tls-mode import failed: %v", err)
	}
	if resImport.PreservedCA || !resImport.GatewayRecreated || !resImport.HostsUpdated {
		t.Fatalf("unexpected import result: %+v", resImport)
	}
	fiAfterImport, _ := os.Stat(filepath.Join(tlsDir, "server.crt"))
	if !os.SameFile(fiBeforeImport, fiAfterImport) {
		t.Fatal("import refresh unlinked server.crt instead of updating in place")
	}
	ef, _ := runtime.LoadEnvFile(filepath.Join(dir, ".env"))
	if ef.Get("OSCAR_HOSTNAME", "") != "new-import.local" {
		t.Fatalf("expected OSCAR_HOSTNAME=new-import.local, got %q", ef.Get("OSCAR_HOSTNAME", ""))
	}
	sawForceRecreate := false
	for _, c := range *calls {
		if strings.Contains(c, "nginx -s reload") {
			t.Fatalf("must NOT use nginx -s reload; got %s", c)
		}
		if strings.Contains(c, "up -d --force-recreate --no-deps") && strings.HasSuffix(c, " gateway") {
			sawForceRecreate = true
		}
	}
	if !sawForceRecreate {
		t.Fatalf("expected compose up -d --force-recreate --no-deps ... gateway, got calls: %v", *calls)
	}

	// 8. Explicit --tls-mode self-signed reverts CA cert to 2-tier Local Root CA + CA:FALSE leaf
	resRevert, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "reverted-self.local",
		TLSMode:           "self-signed",
		TLSModeExplicit:   true,
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	})
	if err != nil {
		t.Fatalf("explicit --tls-mode self-signed revert failed: %v", err)
	}
	if resRevert.Inspection == nil || !resRevert.Inspection.HasLocalCA || !resRevert.Inspection.VerifiedByLocalCA || resRevert.Inspection.IsCA {
		t.Fatalf("expected valid 2-tier self-signed cert after revert, got %+v", resRevert.Inspection)
	}
}

func TestRefreshTLSPlannedRenewalAutoSANsRotateKeyAndRollback(t *testing.T) {
	mgr, dir, calls := setupTestDeployment(t)
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)
	mgr.NowFunc = func() time.Time { return now }
	mgr.DiscoverNetworkSANsFunc = func(context.Context) []string {
		return []string{"10.44.55.66", "oscar-node.example-tailnet.ts.net"}
	}
	mgr.HostsFilePath = filepath.Join(t.TempDir(), "hosts")
	_ = os.WriteFile(mgr.HostsFilePath, []byte("127.0.0.1 localhost\n"), 0o644)
	mgr.FirefoxPoliciesDir = filepath.Join(t.TempDir(), "firefox-policies")

	tlsDir := filepath.Join(dir, "tls")
	initial, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar-site.local",
		KeyBits:    2048,
		Now:        now,
	})
	if err != nil {
		t.Fatal(err)
	}
	fiBefore, _ := os.Stat(filepath.Join(tlsDir, "server.crt"))
	keyBefore, _ := os.ReadFile(filepath.Join(tlsDir, "server.key"))
	caBefore, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.crt"))

	// Planned renewal (no --tls-mode, RotateKey=false) discovers LAN/Tailscale SANs,
	// preserves server.crt inode, server.key bytes, SPKI SHA-256, and Local Root CA.
	mgr.NowFunc = func() time.Time { return now.Add(24 * time.Hour) }
	*calls = nil
	res, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:      "refreshed-self.local",
		ExtraSANs:     []string{"extra-gate.local"},
		AddHostsEntry: true,
	})
	if err != nil {
		t.Fatalf("planned RefreshTLS failed: %v", err)
	}
	fiAfter, _ := os.Stat(filepath.Join(tlsDir, "server.crt"))
	if !os.SameFile(fiBefore, fiAfter) {
		t.Fatal("planned RefreshTLS replaced server.crt inode")
	}
	if keyAfter, _ := os.ReadFile(filepath.Join(tlsDir, "server.key")); !bytes.Equal(keyBefore, keyAfter) {
		t.Fatal("planned RefreshTLS modified server.key")
	}
	if caAfter, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.crt")); !bytes.Equal(caBefore, caAfter) {
		t.Fatal("planned RefreshTLS modified local-ca.crt")
	}
	if res.Inspection.SPKISHA256Base64 != initial.SPKISHA256Base64 {
		t.Fatal("planned RefreshTLS broke leaf SPKI continuity")
	}
	// Verify auto-discovered LAN IP + Tailscale MagicDNS + explicit SAN all appear in cert
	joinedDNS := strings.Join(res.Inspection.DNSNames, ",")
	joinedIPs := strings.Join(res.Inspection.IPAddresses, ",")
	if !strings.Contains(joinedDNS, "extra-gate.local") || !strings.Contains(joinedDNS, "oscar-node.example-tailnet.ts.net") || !strings.Contains(joinedIPs, "10.44.55.66") {
		t.Fatalf("expected auto-discovered + explicit SANs in cert, got dns=%v ips=%v", res.Inspection.DNSNames, res.Inspection.IPAddresses)
	}
	if !res.HostsUpdated || !res.FirefoxSynced || !res.GatewayRecreated {
		t.Fatalf("expected HostsUpdated, FirefoxSynced, GatewayRecreated all true; got %+v", res)
	}

	// Verify rollback on failed import leaves existing 2-tier PKI & .env completely untouched!
	crtSnap, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt"))
	keySnap, _ := os.ReadFile(filepath.Join(tlsDir, "server.key"))
	caSnap, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.crt"))
	caKeySnap, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.key"))
	envSnap, _ := os.ReadFile(filepath.Join(dir, ".env"))

	badTmp := t.TempDir()
	badCert, _ := writeExternalCAFixture(t, badTmp, "bad1", "Other CA", "wrong-host.local", []string{"wrong-host.local"}, now, now.Add(24*time.Hour), false)
	_, badKey := writeExternalCAFixture(t, badTmp, "bad2", "Other CA", "other.local", []string{"other.local"}, now, now.Add(24*time.Hour), false)

	if _, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "should-not-stick.local",
		TLSMode:           "import",
		TLSModeExplicit:   true,
		CertificatePath:   badCert,
		PrivateKeyPath:    badKey,
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	}); err == nil {
		t.Fatal("expected mismatched import to fail and roll back")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt")); !bytes.Equal(cur, crtSnap) {
		t.Fatal("server.crt not restored on rollback")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.key")); !bytes.Equal(cur, keySnap) {
		t.Fatal("server.key not restored on rollback")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.crt")); !bytes.Equal(cur, caSnap) {
		t.Fatal("local-ca.crt not restored on rollback")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.key")); !bytes.Equal(cur, caKeySnap) {
		t.Fatal("local-ca.key not restored on rollback")
	}
	if cur, _ := os.ReadFile(filepath.Join(dir, ".env")); !bytes.Equal(cur, envSnap) {
		t.Fatal(".env mutated on failed refresh rollback")
	}

	// Direct snapshot/restore test simulating mid-flight corruption of all 4 TLS files + inode preservation
	snap, err := snapshotTLSDir(tlsDir)
	if err != nil {
		t.Fatal(err)
	}
	defer snap.Cleanup()
	_ = writeFileInPlacePreserveInode(filepath.Join(tlsDir, "server.crt"), []byte("CORRUPTED"), 0o644)
	_ = os.Remove(filepath.Join(tlsDir, "local-ca.crt"))
	_ = os.Remove(filepath.Join(tlsDir, "local-ca.key"))
	if err := snap.Restore(); err != nil {
		t.Fatalf("snap.Restore failed: %v", err)
	}
	fiRestored, _ := os.Stat(filepath.Join(tlsDir, "server.crt"))
	if !os.SameFile(fiBefore, fiRestored) {
		t.Fatal("snapshot Restore broke server.crt inode")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt")); !bytes.Equal(cur, crtSnap) {
		t.Fatal("snapshot Restore did not restore server.crt content")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.key")); !bytes.Equal(cur, caKeySnap) {
		t.Fatal("snapshot Restore did not restore local-ca.key content")
	}

	// --rotate-key rotates key & SPKI while preserving server.crt inode and Local Root CA
	resRot, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "rotated-self.local",
		RotateKey:         true,
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	})
	if err != nil {
		t.Fatalf("rotate-key RefreshTLS failed: %v", err)
	}
	fiRot, _ := os.Stat(filepath.Join(tlsDir, "server.crt"))
	if !os.SameFile(fiBefore, fiRot) {
		t.Fatal("--rotate-key RefreshTLS broke server.crt inode")
	}
	if resRot.Inspection.SPKISHA256Base64 == initial.SPKISHA256Base64 {
		t.Fatal("--rotate-key RefreshTLS did not rotate leaf SPKI")
	}
	if caAfterRot, _ := os.ReadFile(filepath.Join(tlsDir, "local-ca.crt")); !bytes.Equal(caBefore, caAfterRot) {
		t.Fatal("--rotate-key RefreshTLS rotated valid Local Root CA unnecessarily")
	}
}

func TestInitializeTLSGuardsExpiredCAAndRegeneratesExpiredSelfSigned(t *testing.T) {
	mgr, dir, _ := setupTestDeployment(t)
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)
	mgr.NowFunc = func() time.Time { return now }
	mgr.FirefoxPoliciesDir = filepath.Join(t.TempDir(), "firefox-policies")

	tlsDir := filepath.Join(dir, "tls")
	_ = os.MkdirAll(tlsDir, 0o700)

	// 1. Expired external CA-issued cert -> initializeTLS MUST refuse silent replacement
	caTmp := t.TempDir()
	expCert, expKey := writeExternalCAFixture(t, caTmp, "expca", "External Root CA", "oscar-site.local", []string{"oscar-site.local"}, now.Add(-48*time.Hour), now.Add(-24*time.Hour), false)
	cb, _ := os.ReadFile(expCert)
	kb, _ := os.ReadFile(expKey)
	_ = os.WriteFile(filepath.Join(tlsDir, "server.crt"), cb, 0o644)
	_ = os.WriteFile(filepath.Join(tlsDir, "server.key"), kb, 0o644)

	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{
		Hostname:          "oscar-site.local",
		NoAutoNetworkSANs: true,
		SkipVerify:        true,
	}); err == nil {
		t.Fatal("expected InitOrUpgrade to refuse silently replacing expired external CA-issued cert")
	}
	if cur, _ := os.ReadFile(filepath.Join(tlsDir, "server.crt")); !bytes.Equal(cur, cb) {
		t.Fatal("expired CA cert was overwritten during InitOrUpgrade")
	}

	// 2. Expired self-signed cert -> initializeTLS regenerates while preserving server.key & SPKI!
	_ = os.RemoveAll(tlsDir)
	oldSelf, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:       tlsDir,
		CommonName:   "oscar-site.local",
		KeyBits:      2048,
		ValidityDays: 1,
		Now:          now.Add(-48 * time.Hour),
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := mgr.InitOrUpgrade(context.Background(), InitOptions{
		Hostname:          "oscar-site.local",
		NoAutoNetworkSANs: true,
		SkipVerify:        true,
	}); err != nil {
		t.Fatalf("InitOrUpgrade should regenerate expired self-signed cert: %v", err)
	}
	renewed, err := oscartls.InspectTLS(tlsDir, now)
	if err != nil {
		t.Fatal(err)
	}
	if renewed.Expired {
		t.Fatal("regenerated self-signed cert is still expired")
	}
	if renewed.SPKISHA256Base64 != oldSelf.SPKISHA256Base64 {
		t.Fatal("regenerated expired self-signed cert broke leaf SPKI continuity")
	}
}

func TestSyncLocalFirefoxTLSPolicyIdempotencyAndSymlinkRefusal(t *testing.T) {
	tmp := t.TempDir()
	tlsDir := filepath.Join(tmp, "tls")
	polDir := filepath.Join(tmp, "policies")
	sentinel := filepath.Join(tmp, "sentinel.txt")
	const sentinelText = "UNTOUCHED-FIREFOX-SENTINEL"
	if err := os.WriteFile(sentinel, []byte(sentinelText), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(tlsDir, 0o700); err != nil {
		t.Fatal(err)
	}
	serverCertBytes := []byte("-----BEGIN CERTIFICATE-----\nSERVER-CERT-BYTES\n-----END CERTIFICATE-----\n")
	localCABytes := []byte("-----BEGIN CERTIFICATE-----\nLOCAL-CA-BYTES\n-----END CERTIFICATE-----\n")
	_ = os.WriteFile(filepath.Join(tlsDir, "server.crt"), serverCertBytes, 0o644)

	// 1. Initial sync (only server.crt present) -> installs oscar-local.crt + policies.json (0644)
	synced, err := SyncLocalFirefoxTLSPolicy(context.Background(), FirefoxPolicyOptions{
		TLSDir:      tlsDir,
		Hostname:    "workstation.local",
		Port:        8443,
		PoliciesDir: polDir,
		ForceEnable: true,
	})
	if err != nil || !synced {
		t.Fatalf("initial Firefox sync failed: synced=%v err=%v", synced, err)
	}
	installedCert, err := os.ReadFile(filepath.Join(polDir, "certificates", "oscar-local.crt"))
	if err != nil || !bytes.Equal(installedCert, serverCertBytes) {
		t.Fatalf("installed oscar-local.crt mismatch: err=%v", err)
	}
	if goruntime.GOOS != "windows" {
		if fi, _ := os.Stat(filepath.Join(polDir, "certificates", "oscar-local.crt")); fi.Mode().Perm() != 0o644 {
			t.Fatalf("expected oscar-local.crt mode 0644, got %04o", fi.Mode().Perm())
		}
		if fi, _ := os.Stat(filepath.Join(polDir, "policies.json")); fi.Mode().Perm() != 0o644 {
			t.Fatalf("expected policies.json mode 0644, got %04o", fi.Mode().Perm())
		}
	}

	// 2. Idempotent re-sync with local-ca.crt preferred over server.crt + port 443 omits :443
	_ = os.WriteFile(filepath.Join(tlsDir, "local-ca.crt"), localCABytes, 0o644)
	synced, err = SyncLocalFirefoxTLSPolicy(context.Background(), FirefoxPolicyOptions{
		TLSDir:      tlsDir,
		Hostname:    "portal.local",
		Port:        443,
		PoliciesDir: polDir,
		ForceEnable: true,
	})
	if err != nil || !synced {
		t.Fatalf("re-sync Firefox failed: %v", err)
	}
	if cur, _ := os.ReadFile(filepath.Join(polDir, "certificates", "oscar-local.crt")); !bytes.Equal(cur, localCABytes) {
		t.Fatal("Firefox sync did not prefer local-ca.crt over server.crt")
	}
	rawPol, err := os.ReadFile(filepath.Join(polDir, "policies.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(rawPol, &doc); err != nil {
		t.Fatal(err)
	}
	pol := doc["policies"].(map[string]any)
	certs := pol["Certificates"].(map[string]any)
	install := certs["Install"].([]any)
	expectedCertPath := filepath.Join(polDir, "certificates", "oscar-local.crt")
	if len(install) != 1 || install[0] != expectedCertPath {
		t.Fatalf("expected deduplicated Install=[%s], got %v", expectedCertPath, install)
	}
	if certs["ImportEnterpriseRoots"] != true || pol["DisableTelemetry"] != true || pol["DontCheckDefaultBrowser"] != true || pol["OverrideFirstRunPage"] != "" {
		t.Fatalf("unexpected Firefox policy flags: %+v", pol)
	}
	bms := pol["ManagedBookmarks"].([]any)
	if len(bms) != 3 || bms[1].(map[string]any)["url"] != "https://portal.local/" || bms[2].(map[string]any)["url"] != "https://portal.local/admin/" {
		t.Fatalf("unexpected ManagedBookmarks: %+v", bms)
	}

	if goruntime.GOOS == "windows" {
		return
	}

	// 3. Strict symlink refusal on every target and source path
	assertSentinelUntouched := func(label string) {
		t.Helper()
		if cur, _ := os.ReadFile(sentinel); string(cur) != sentinelText {
			t.Fatalf("%s modified sentinel!", label)
		}
	}

	// 3a. Destination oscar-local.crt symlink
	_ = os.Remove(filepath.Join(polDir, "certificates", "oscar-local.crt"))
	_ = os.Symlink(sentinel, filepath.Join(polDir, "certificates", "oscar-local.crt"))
	if _, err := SyncLocalFirefoxTLSPolicy(context.Background(), FirefoxPolicyOptions{TLSDir: tlsDir, Hostname: "portal.local", Port: 443, PoliciesDir: polDir, ForceEnable: true}); !errors.Is(err, ErrSymlinkRefused) {
		t.Fatalf("expected ErrSymlinkRefused for symlinked oscar-local.crt, got %v", err)
	}
	assertSentinelUntouched("oscar-local.crt symlink")
	_ = os.Remove(filepath.Join(polDir, "certificates", "oscar-local.crt"))

	// 3b. Destination policies.json symlink
	_ = os.Remove(filepath.Join(polDir, "policies.json"))
	_ = os.Symlink(sentinel, filepath.Join(polDir, "policies.json"))
	if _, err := SyncLocalFirefoxTLSPolicy(context.Background(), FirefoxPolicyOptions{TLSDir: tlsDir, Hostname: "portal.local", Port: 443, PoliciesDir: polDir, ForceEnable: true}); !errors.Is(err, ErrSymlinkRefused) {
		t.Fatalf("expected ErrSymlinkRefused for symlinked policies.json, got %v", err)
	}
	assertSentinelUntouched("policies.json symlink")
	_ = os.Remove(filepath.Join(polDir, "policies.json"))

	// 3c. Source tls/local-ca.crt symlink
	_ = os.Remove(filepath.Join(tlsDir, "local-ca.crt"))
	_ = os.Symlink(sentinel, filepath.Join(tlsDir, "local-ca.crt"))
	if _, err := SyncLocalFirefoxTLSPolicy(context.Background(), FirefoxPolicyOptions{TLSDir: tlsDir, Hostname: "portal.local", Port: 443, PoliciesDir: polDir, ForceEnable: true}); !errors.Is(err, ErrSymlinkRefused) {
		t.Fatalf("expected ErrSymlinkRefused for symlinked local-ca.crt, got %v", err)
	}
	assertSentinelUntouched("local-ca.crt symlink")
	_ = os.Remove(filepath.Join(tlsDir, "local-ca.crt"))

	// 3d. Source tls/server.crt symlink
	_ = os.Remove(filepath.Join(tlsDir, "server.crt"))
	_ = os.Symlink(sentinel, filepath.Join(tlsDir, "server.crt"))
	if _, err := SyncLocalFirefoxTLSPolicy(context.Background(), FirefoxPolicyOptions{TLSDir: tlsDir, Hostname: "portal.local", Port: 443, PoliciesDir: polDir, ForceEnable: true}); !errors.Is(err, ErrSymlinkRefused) {
		t.Fatalf("expected ErrSymlinkRefused for symlinked server.crt, got %v", err)
	}
	assertSentinelUntouched("server.crt symlink")
}

func TestSyncHostsEntryIdempotentIPSkipAndSymlinkRefusal(t *testing.T) {
	tmp := t.TempDir()
	hostsPath := filepath.Join(tmp, "hosts")
	_ = os.WriteFile(hostsPath, []byte("127.0.0.1 localhost\n"), 0o644)

	// IP address is a no-op
	if updated, err := SyncHostsEntry(hostsPath, "192.168.1.50"); err != nil || updated {
		t.Fatalf("expected IP address to be skipped, got updated=%v err=%v", updated, err)
	}

	// Hostname appended once, idempotent on second call
	if updated, err := SyncHostsEntry(hostsPath, "oscar-gate.local"); err != nil || !updated {
		t.Fatalf("expected hosts entry added, got updated=%v err=%v", updated, err)
	}
	if updated, err := SyncHostsEntry(hostsPath, "oscar-gate.local"); err != nil || updated {
		t.Fatalf("expected idempotent second call, got updated=%v err=%v", updated, err)
	}
	raw, _ := os.ReadFile(hostsPath)
	if strings.Count(string(raw), "oscar-gate.local") != 1 {
		t.Fatalf("expected exactly 1 occurrence of oscar-gate.local in hosts, got:\n%s", string(raw))
	}

	if goruntime.GOOS != "windows" {
		linkHosts := filepath.Join(tmp, "hosts-link")
		_ = os.Symlink(hostsPath, linkHosts)
		if _, err := SyncHostsEntry(linkHosts, "another.local"); !errors.Is(err, ErrSymlinkRefused) {
			t.Fatalf("expected ErrSymlinkRefused for symlinked hosts file, got %v", err)
		}
	}
}

func TestRefreshTLSReportsGatewayComposeCheckFailure(t *testing.T) {
	mgr, dir, _ := setupTestDeployment(t)
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)
	mgr.NowFunc = func() time.Time { return now }
	mgr.FirefoxPoliciesDir = filepath.Join(t.TempDir(), "firefox-policies")

	tlsDir := filepath.Join(dir, "tls")
	if _, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar-site.local",
		KeyBits:    2048,
		Now:        now,
	}); err != nil {
		t.Fatal(err)
	}

	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		return "", "Cannot connect to the Docker daemon", 1, errors.New("exit status 1")
	}

	res, err := mgr.RefreshTLS(context.Background(), RefreshTLSOptions{
		Hostname:          "oscar-site.local",
		NoAutoNetworkSANs: true,
		SkipHostsEntry:    true,
	})
	if err != nil {
		t.Fatalf("RefreshTLS failed unexpectedly: %v", err)
	}
	if res.GatewayRecreated {
		t.Fatal("expected GatewayRecreated=false when docker compose ps fails")
	}
	foundWarn := false
	for _, w := range res.Warnings {
		if strings.Contains(w, "Cannot connect to the Docker daemon") && strings.Contains(w, "gateway") {
			foundWarn = true
		}
	}
	if !foundWarn {
		t.Fatalf("expected warning reporting compose ps error instead of swallowing it, got warnings=%v", res.Warnings)
	}
}
