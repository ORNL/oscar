package tls

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	DefaultKeyBits      = 3072
	DefaultValidityDays = 3650
	minCAReuseMargin    = 24 * time.Hour

	LocalCACertFile = "local-ca.crt"
	LocalCAKeyFile  = "local-ca.key"
	ServerCertFile  = "server.crt"
	ServerKeyFile   = "server.key"
)

// GenerateOptions configures RFC 5280 2-tier Local Site Root CA and leaf server certificate generation.
type GenerateOptions struct {
	TLSDir       string
	CommonName   string
	SANs         []string
	ValidityDays int
	KeyBits      int
	// RotateKey forces a fresh leaf private key during planned renewal (e.g. key compromise).
	// When false (default), an existing valid server.key is preserved so SPKI SHA-256 pins stay continuous.
	RotateKey bool
	Now       time.Time
}

// CertInspection summarizes an installed OSCAR TLS certificate pair.
type CertInspection struct {
	Origin            string    `json:"origin"` // "self-signed", "ca-issued", or "unknown"
	Subject           string    `json:"subject,omitempty"`
	Issuer            string    `json:"issuer,omitempty"`
	SubjectCN         string    `json:"subjectCN"`
	IssuerCN          string    `json:"issuerCN"`
	IsCA              bool      `json:"isCA"`
	HasLocalCA        bool      `json:"hasLocalCA"`
	NotBefore         time.Time `json:"notBefore"`
	NotAfter          time.Time `json:"notAfter"`
	Expired           bool      `json:"expired"`
	CertSHA256        string    `json:"certSha256"`
	TrustCertFile     string    `json:"trustCertFile"`
	TrustCertSHA256   string    `json:"trustCertSha256"`
	SPKISHA256Base64  string    `json:"spkiSha256Base64"`
	SPKISHA256Hex     string    `json:"spkiSha256Hex"`
	DNSNames          []string  `json:"dnsNames"`
	IPAddresses       []string  `json:"ipAddresses"`
	MissingSANs       []string  `json:"missingSans,omitempty"`
	KeyMatchesCert    bool      `json:"keyMatchesCert"`
	VerifiedByLocalCA bool      `json:"verifiedByLocalCA"`
}

// EnsureSelfSignedPKI generates (or reuses) the 2-tier Local Site Root CA (local-ca.{crt,key})
// and signs a strict end-entity server certificate (CA:FALSE, serverAuth) at server.{crt,key}.
func EnsureSelfSignedPKI(opts GenerateOptions) (*CertInspection, error) {
	if opts.TLSDir == "" {
		return nil, errors.New("TLSDir is required")
	}
	cn := strings.TrimSpace(opts.CommonName)
	if cn == "" {
		cn = "localhost"
	}
	keyBits := opts.KeyBits
	if keyBits == 0 {
		keyBits = DefaultKeyBits
	}
	if keyBits < 2048 {
		return nil, fmt.Errorf("RSA key size must be >= 2048 bits, got %d", keyBits)
	}
	validityDays := opts.ValidityDays
	if validityDays <= 0 {
		validityDays = DefaultValidityDays
	}
	now := opts.Now
	if now.IsZero() {
		now = time.Now().UTC()
	}

	if err := ensureSafeTLSDir(opts.TLSDir); err != nil {
		return nil, err
	}

	caCertPath := filepath.Join(opts.TLSDir, LocalCACertFile)
	caKeyPath := filepath.Join(opts.TLSDir, LocalCAKeyFile)
	leafCertPath := filepath.Join(opts.TLSDir, ServerCertFile)
	leafKeyPath := filepath.Join(opts.TLSDir, ServerKeyFile)

	for _, p := range []string{caCertPath, caKeyPath, leafCertPath, leafKeyPath} {
		if err := rejectSymlink(p); err != nil {
			return nil, err
		}
	}

	caCert, caKey, reusedCA := tryLoadValidCA(caCertPath, caKeyPath, now)
	if !reusedCA {
		var err error
		caCert, caKey, err = generateLocalRootCA(cn, keyBits, validityDays, now)
		if err != nil {
			return nil, fmt.Errorf("generate local root CA: %w", err)
		}
		if err := writePEMAtomic(caKeyPath, encodePrivateKeyPEM(caKey), 0o600); err != nil {
			return nil, err
		}
		if err := writePEMAtomic(caCertPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caCert.Raw}), 0o644); err != nil {
			return nil, err
		}
	}

	// Preserve leaf keypair SPKI continuity across planned renewals unless --rotate-key is requested.
	var leafKey crypto.Signer
	reusedLeafKey := false
	if !opts.RotateKey {
		if existingKey, err := loadPrivateKeyFile(leafKeyPath); err == nil {
			leafKey = existingKey
			reusedLeafKey = true
		}
	}
	if leafKey == nil {
		generated, err := rsa.GenerateKey(rand.Reader, keyBits)
		if err != nil {
			return nil, fmt.Errorf("generate server private key: %w", err)
		}
		leafKey = generated
	}

	dnsNames, ipAddrs := normalizeSANs(cn, opts.SANs)
	leafCert, err := signServerLeaf(caCert, caKey, leafKey.Public(), cn, dnsNames, ipAddrs, validityDays, now)
	if err != nil {
		return nil, fmt.Errorf("sign server leaf certificate: %w", err)
	}

	// File modes match oscar-setup.sh: parent tls/ is 0700, local-ca.key is 0600 (host-only),
	// server.{crt,key} and local-ca.crt are 0644 so non-root Compose containers can mount them.
	// Write server.crt in place when already present so a running oscar container's
	// /run/secrets/tls_certificate.pem file bind mount sees the renewed cert without unlinking its inode.
	if reusedLeafKey {
		_ = os.Chmod(leafKeyPath, 0o644)
	} else {
		if err := writePEMInPlaceOrAtomic(leafKeyPath, encodePrivateKeyPEM(leafKey), 0o644); err != nil {
			return nil, err
		}
	}
	if err := writePEMInPlaceOrAtomic(leafCertPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafCert.Raw}), 0o644); err != nil {
		return nil, err
	}
	_ = os.Chmod(caKeyPath, 0o600)
	_ = os.Chmod(caCertPath, 0o644)

	insp, err := InspectTLS(opts.TLSDir, now)
	if err != nil {
		return nil, err
	}
	if !insp.KeyMatchesCert {
		return nil, errors.New("generated server certificate and private key do not match")
	}
	if err := VerifySANs(leafCert, append([]string{cn}, opts.SANs...)); err != nil {
		return nil, err
	}
	return insp, nil
}

// ImportTLS installs an administrator-supplied CA-issued certificate and key into tlsDir,
// removing any stale local-ca.{crt,key} files and verifying cert/key match and SANs.
func ImportTLS(tlsDir, certSrcPath, keySrcPath string, requiredSANs []string, now time.Time) (*CertInspection, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if err := ensureSafeTLSDir(tlsDir); err != nil {
		return nil, err
	}
	certBytes, err := os.ReadFile(certSrcPath)
	if err != nil {
		return nil, fmt.Errorf("read certificate: %w", err)
	}
	keyBytes, err := os.ReadFile(keySrcPath)
	if err != nil {
		return nil, fmt.Errorf("read private key: %w", err)
	}
	leafCert, err := parseFirstCertPEM(certBytes)
	if err != nil {
		return nil, fmt.Errorf("parse certificate: %w", err)
	}
	privKey, err := parsePrivateKeyPEM(keyBytes)
	if err != nil {
		return nil, fmt.Errorf("parse private key: %w", err)
	}
	if !publicKeysEqual(leafCert.PublicKey, privKey.Public()) {
		return nil, errors.New("imported TLS certificate and private key do not match")
	}
	if len(requiredSANs) > 0 {
		if err := VerifySANs(leafCert, requiredSANs); err != nil {
			return nil, err
		}
	}

	leafCertPath := filepath.Join(tlsDir, ServerCertFile)
	leafKeyPath := filepath.Join(tlsDir, ServerKeyFile)
	caCertPath := filepath.Join(tlsDir, LocalCACertFile)
	caKeyPath := filepath.Join(tlsDir, LocalCAKeyFile)
	for _, p := range []string{leafCertPath, leafKeyPath, caCertPath, caKeyPath} {
		if err := rejectSymlink(p); err != nil {
			return nil, err
		}
	}
	for _, p := range []string{caCertPath, caKeyPath} {
		_ = os.Chmod(p, 0o600)
		_ = os.Remove(p)
	}

	if err := writePEMInPlaceOrAtomic(leafCertPath, certBytes, 0o644); err != nil {
		return nil, err
	}
	if err := writePEMInPlaceOrAtomic(leafKeyPath, keyBytes, 0o644); err != nil {
		return nil, err
	}
	return InspectTLSWithSANs(tlsDir, requiredSANs, now)
}

// InspectTLS inspects tls/server.{crt,key} (and optional tls/local-ca.crt) inside tlsDir.
func InspectTLS(tlsDir string, now time.Time) (*CertInspection, error) {
	return InspectTLSWithSANs(tlsDir, nil, now)
}

// InspectTLSWithSANs inspects tls/server.{crt,key} (and optional tls/local-ca.crt) inside tlsDir
// and checks whether all expectedSANs are covered by the leaf certificate.
func InspectTLSWithSANs(tlsDir string, expectedSANs []string, now time.Time) (*CertInspection, error) {
	if now.IsZero() {
		now = time.Now().UTC()
	}
	leafCertPath := filepath.Join(tlsDir, ServerCertFile)
	leafKeyPath := filepath.Join(tlsDir, ServerKeyFile)
	caCertPath := filepath.Join(tlsDir, LocalCACertFile)

	for _, p := range []string{leafCertPath, leafKeyPath, caCertPath} {
		if err := rejectSymlink(p); err != nil {
			return nil, err
		}
	}
	certBytes, err := os.ReadFile(leafCertPath)
	if err != nil {
		return nil, err
	}
	leafCert, err := parseFirstCertPEM(certBytes)
	if err != nil {
		return nil, err
	}
	keyMatches := false
	if privKey, err := loadPrivateKeyFile(leafKeyPath); err == nil {
		keyMatches = publicKeysEqual(leafCert.PublicKey, privKey.Public())
	}

	spkiB64, spkiHex := SPKISHA256Pin(leafCert)
	leafFP := CertSHA256Fingerprint(leafCert)

	hasLocalCA := false
	verifiedByLocalCA := false
	signedByLocalCA := false
	trustCertFile := ServerCertFile
	trustCertSHA256 := leafFP

	if caBytes, err := os.ReadFile(caCertPath); err == nil {
		if caCert, err := parseFirstCertPEM(caBytes); err == nil {
			hasLocalCA = true
			trustCertFile = LocalCACertFile
			trustCertSHA256 = CertSHA256Fingerprint(caCert)
			if leafCert.CheckSignatureFrom(caCert) == nil {
				signedByLocalCA = true
			}
			roots := x509.NewCertPool()
			roots.AddCert(caCert)
			if _, verr := leafCert.Verify(x509.VerifyOptions{
				Roots:       roots,
				CurrentTime: now,
				KeyUsages:   []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			}); verr == nil {
				verifiedByLocalCA = true
			}
		}
	}

	origin := "unknown"
	subjStr := leafCert.Subject.String()
	issStr := leafCert.Issuer.String()
	switch {
	case issStr != "" && subjStr == issStr:
		origin = "self-signed"
	case verifiedByLocalCA || signedByLocalCA || IsLocalRootCAIssuer(leafCert):
		origin = "self-signed"
	case issStr != "":
		origin = "ca-issued"
	}

	ips := make([]string, 0, len(leafCert.IPAddresses))
	for _, ip := range leafCert.IPAddresses {
		ips = append(ips, ip.String())
	}

	return &CertInspection{
		Origin:            origin,
		Subject:           subjStr,
		Issuer:            issStr,
		SubjectCN:         leafCert.Subject.CommonName,
		IssuerCN:          leafCert.Issuer.CommonName,
		IsCA:              leafCert.IsCA,
		HasLocalCA:        hasLocalCA,
		NotBefore:         leafCert.NotBefore.UTC(),
		NotAfter:          leafCert.NotAfter.UTC(),
		Expired:           now.After(leafCert.NotAfter),
		CertSHA256:        leafFP,
		TrustCertFile:     trustCertFile,
		TrustCertSHA256:   trustCertSHA256,
		SPKISHA256Base64:  spkiB64,
		SPKISHA256Hex:     spkiHex,
		DNSNames:          append([]string(nil), leafCert.DNSNames...),
		IPAddresses:       ips,
		MissingSANs:       FindMissingSANs(leafCert, expectedSANs),
		KeyMatchesCert:    keyMatches,
		VerifiedByLocalCA: verifiedByLocalCA,
	}, nil
}

// IsLocalRootCAIssuer returns true when cert was issued by OSCAR's 2-tier Local Site Root CA
// (`CN=OSCAR Local Root CA (<hostname>)`).
func IsLocalRootCAIssuer(cert *x509.Certificate) bool {
	if cert == nil {
		return false
	}
	cn := strings.TrimSpace(cert.Issuer.CommonName)
	return strings.HasPrefix(cn, "OSCAR Local Root CA (") &&
		strings.HasSuffix(cn, ")") &&
		len(cn) > len("OSCAR Local Root CA ()")
}

// ValidateHostname verifies that raw is a valid IPv4/IPv6 address or RFC 1123 DNS hostname
// matching `dist/release/oscar-setup.sh:valid_hostname`.
func ValidateHostname(raw string) error {
	v := cleanSANValue(raw)
	if v == "" {
		return errors.New("hostname or IP address must not be empty")
	}
	if net.ParseIP(v) != nil {
		return nil
	}
	if strings.Contains(v, ":") {
		return fmt.Errorf("invalid IPv6 address or hostname %q", raw)
	}
	if len(v) > 253 || strings.HasPrefix(v, ".") || strings.HasSuffix(v, ".") {
		return fmt.Errorf("invalid hostname or IP address %q", raw)
	}
	labels := strings.Split(v, ".")
	allNumeric := true
	for _, label := range labels {
		if len(label) < 1 || len(label) > 63 {
			return fmt.Errorf("invalid hostname or IP address %q", raw)
		}
		if label[0] == '-' || label[len(label)-1] == '-' {
			return fmt.Errorf("invalid hostname or IP address %q", raw)
		}
		for i := 0; i < len(label); i++ {
			ch := label[i]
			isDigit := ch >= '0' && ch <= '9'
			isAlpha := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
			if !isDigit && !isAlpha && ch != '-' {
				return fmt.Errorf("invalid hostname or IP address %q", raw)
			}
			if !isDigit {
				allNumeric = false
			}
		}
	}
	if allNumeric {
		return fmt.Errorf("invalid hostname or IP address %q", raw)
	}
	return nil
}

// FindMissingSANs returns every expected SAN not covered by cert (deduplicated, in order).
func FindMissingSANs(cert *x509.Certificate, expectedSANs []string) []string {
	if cert == nil || len(expectedSANs) == 0 {
		return nil
	}
	seen := map[string]struct{}{}
	var missing []string
	for _, raw := range expectedSANs {
		host := cleanSANValue(raw)
		if host == "" {
			continue
		}
		key := strings.ToLower(host)
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		if err := cert.VerifyHostname(host); err != nil {
			missing = append(missing, host)
		}
	}
	return missing
}

// SPKISHA256Pin computes the SHA-256 digest of the certificate's DER SubjectPublicKeyInfo
// in both standard Base64 (Android/OSCAR-MIKE pin format) and lowercase hex.
func SPKISHA256Pin(cert *x509.Certificate) (base64Pin string, hexPin string) {
	sum := sha256.Sum256(cert.RawSubjectPublicKeyInfo)
	return base64.StdEncoding.EncodeToString(sum[:]), hex.EncodeToString(sum[:])
}

// CertSHA256Fingerprint returns colon-separated uppercase SHA-256 fingerprint (matching `openssl x509 -fingerprint -sha256`).
func CertSHA256Fingerprint(cert *x509.Certificate) string {
	sum := sha256.Sum256(cert.Raw)
	parts := make([]string, len(sum))
	for i, b := range sum {
		parts[i] = fmt.Sprintf("%02X", b)
	}
	return strings.Join(parts, ":")
}

// VerifySANs confirms that cert matches every requested hostname or IP address.
func VerifySANs(cert *x509.Certificate, expectedSANs []string) error {
	for _, raw := range expectedSANs {
		host := cleanSANValue(raw)
		if host == "" {
			continue
		}
		if err := cert.VerifyHostname(host); err != nil {
			return fmt.Errorf("TLS certificate is not valid for %q: %w", host, err)
		}
	}
	return nil
}

func generateLocalRootCA(cn string, keyBits, validityDays int, now time.Time) (*x509.Certificate, *rsa.PrivateKey, error) {
	key, err := rsa.GenerateKey(rand.Reader, keyBits)
	if err != nil {
		return nil, nil, err
	}
	serial, err := randomSerial()
	if err != nil {
		return nil, nil, err
	}
	ski := sha256SubjectKeyID(&key.PublicKey)
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName: fmt.Sprintf("OSCAR Local Root CA (%s)", cn),
		},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.Add(time.Duration(validityDays) * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
		MaxPathLen:            0,
		MaxPathLenZero:        true,
		SubjectKeyId:          ski,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		return nil, nil, err
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, nil, err
	}
	return cert, key, nil
}

func signServerLeaf(caCert *x509.Certificate, caKey crypto.Signer, pub crypto.PublicKey, cn string, dnsNames []string, ipAddrs []net.IP, validityDays int, now time.Time) (*x509.Certificate, error) {
	serial, err := randomSerial()
	if err != nil {
		return nil, err
	}
	tmpl := &x509.Certificate{
		SerialNumber: serial,
		Subject: pkix.Name{
			CommonName: cn,
		},
		NotBefore:             now.Add(-5 * time.Minute),
		NotAfter:              now.Add(time.Duration(validityDays) * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		IsCA:                  false,
		DNSNames:              dnsNames,
		IPAddresses:           ipAddrs,
		SubjectKeyId:          sha256SubjectKeyID(pub),
		AuthorityKeyId:        caCert.SubjectKeyId,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, pub, caKey)
	if err != nil {
		return nil, err
	}
	return x509.ParseCertificate(der)
}

func tryLoadValidCA(certPath, keyPath string, now time.Time) (*x509.Certificate, crypto.Signer, bool) {
	certBytes, err := os.ReadFile(certPath)
	if err != nil {
		return nil, nil, false
	}
	cert, err := parseFirstCertPEM(certBytes)
	if err != nil || !cert.IsCA || !cert.BasicConstraintsValid {
		return nil, nil, false
	}
	if !cert.NotAfter.After(now.Add(minCAReuseMargin)) {
		return nil, nil, false
	}
	key, err := loadPrivateKeyFile(keyPath)
	if err != nil {
		return nil, nil, false
	}
	if !publicKeysEqual(cert.PublicKey, key.Public()) {
		return nil, nil, false
	}
	return cert, key, true
}

func randomSerial() (*big.Int, error) {
	limit := new(big.Int).Lsh(big.NewInt(1), 128)
	n, err := rand.Int(rand.Reader, limit)
	if err != nil {
		return nil, err
	}
	if n.Sign() <= 0 {
		n = big.NewInt(1)
	}
	return n, nil
}

func sha256SubjectKeyID(pub crypto.PublicKey) []byte {
	der, err := x509.MarshalPKIXPublicKey(pub)
	if err != nil {
		return nil
	}
	sum := sha256.Sum256(der)
	return sum[:20]
}

func cleanSANValue(raw string) string {
	v := strings.TrimSpace(raw)
	if strings.HasPrefix(v, "[") && strings.HasSuffix(v, "]") {
		v = strings.TrimSuffix(strings.TrimPrefix(v, "["), "]")
	}
	return v
}

func normalizeSANs(cn string, extra []string) (dnsNames []string, ipAddrs []net.IP) {
	seenDNS := map[string]struct{}{}
	seenIP := map[string]struct{}{}
	add := func(raw string) {
		v := cleanSANValue(raw)
		if v == "" {
			return
		}
		if ip := net.ParseIP(v); ip != nil {
			key := ip.String()
			if _, ok := seenIP[key]; !ok {
				seenIP[key] = struct{}{}
				ipAddrs = append(ipAddrs, ip)
			}
			return
		}
		lower := strings.ToLower(v)
		if _, ok := seenDNS[lower]; !ok {
			seenDNS[lower] = struct{}{}
			dnsNames = append(dnsNames, v)
		}
	}
	add(cn)
	for _, s := range extra {
		add(s)
	}
	return dnsNames, ipAddrs
}

func parseFirstCertPEM(data []byte) (*x509.Certificate, error) {
	rest := data
	for {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			return nil, errors.New("no CERTIFICATE PEM block found")
		}
		if blk.Type == "CERTIFICATE" {
			return x509.ParseCertificate(blk.Bytes)
		}
	}
}

func loadPrivateKeyFile(path string) (crypto.Signer, error) {
	if err := rejectSymlink(path); err != nil {
		return nil, err
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return parsePrivateKeyPEM(data)
}

func parsePrivateKeyPEM(data []byte) (crypto.Signer, error) {
	rest := data
	for {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			return nil, errors.New("no private key PEM block found")
		}
		switch blk.Type {
		case "PRIVATE KEY":
			k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
			if err != nil {
				return nil, err
			}
			s, ok := k.(crypto.Signer)
			if !ok {
				return nil, errors.New("unsupported PKCS#8 private key type")
			}
			return s, nil
		case "RSA PRIVATE KEY":
			return x509.ParsePKCS1PrivateKey(blk.Bytes)
		case "EC PRIVATE KEY":
			return x509.ParseECPrivateKey(blk.Bytes)
		}
	}
}

func encodePrivateKeyPEM(k crypto.Signer) []byte {
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		panic("marshal private key: " + err.Error())
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func publicKeysEqual(a, b crypto.PublicKey) bool {
	switch ka := a.(type) {
	case *rsa.PublicKey:
		kb, ok := b.(*rsa.PublicKey)
		return ok && ka.Equal(kb)
	case *ecdsa.PublicKey:
		kb, ok := b.(*ecdsa.PublicKey)
		return ok && ka.Equal(kb)
	case ed25519.PublicKey:
		kb, ok := b.(ed25519.PublicKey)
		return ok && ka.Equal(kb)
	default:
		da, err1 := x509.MarshalPKIXPublicKey(a)
		db, err2 := x509.MarshalPKIXPublicKey(b)
		return err1 == nil && err2 == nil && string(da) == string(db)
	}
}

func ensureSafeTLSDir(dir string) error {
	if err := oscarRt.CheckPathIsSafeDir(dir); err != nil {
		return fmt.Errorf("TLS directory is unsafe: %w", err)
	}
	if _, err := os.Lstat(dir); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			if mkErr := os.MkdirAll(dir, 0o700); mkErr != nil {
				return mkErr
			}
			return os.Chmod(dir, 0o700)
		}
		return err
	}
	return os.Chmod(dir, 0o700)
}

func rejectSymlink(path string) error {
	if err := oscarRt.CheckPathIsSafeFile(path); err != nil {
		return fmt.Errorf("TLS file must be a regular non-symlink file: %w", err)
	}
	return nil
}

// CertSHA256FingerprintColon returns the OpenSSL-compatible colon-hex SHA-256
// fingerprint string ("sha256 Fingerprint=AA:BB:...") for pemPath in pure Go.
func CertSHA256FingerprintColon(pemPath string) (string, error) {
	raw, err := oscarRt.ReadRegularFileBounded(pemPath, 256*1024)
	if err != nil {
		return "", err
	}
	cert, err := parseFirstCertPEM(raw)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(cert.Raw)
	var b strings.Builder
	b.WriteString("sha256 Fingerprint=")
	for i, bt := range sum {
		if i > 0 {
			b.WriteByte(':')
		}
		fmt.Fprintf(&b, "%02X", bt)
	}
	return b.String(), nil
}

// writePEMInPlaceOrAtomic updates an existing regular non-symlink file in place (preserving its
// inode so Docker file bind mounts like /run/secrets/tls_certificate.pem inside running containers
// observe renewed bytes immediately without unlinking), or creates it atomically when absent.
func writePEMInPlaceOrAtomic(destPath string, content []byte, mode os.FileMode) error {
	if err := rejectSymlink(destPath); err != nil {
		return err
	}
	fi, err := os.Lstat(destPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return writePEMAtomic(destPath, content, mode)
		}
		return err
	}
	if fi.Mode().Perm()&0o200 == 0 {
		_ = os.Chmod(destPath, mode|0o200)
	}
	f, err := os.OpenFile(destPath, os.O_WRONLY|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := f.Write(content); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Chmod(mode); err != nil {
		_ = f.Close()
		return err
	}
	return f.Close()
}

func writePEMAtomic(destPath string, content []byte, mode os.FileMode) error {
	dir := filepath.Dir(destPath)
	base := filepath.Base(destPath)
	tmp, err := os.CreateTemp(dir, "."+base+".tmp.*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	success := false
	defer func() {
		if !success {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(content); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, destPath); err != nil {
		return err
	}
	success = true
	return nil
}
