package crypto

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func encodePubKeyPEM(t *testing.T, pub ed25519.PublicKey) []byte {
	t.Helper()
	der, err := x509.MarshalPKIXPublicKey(pub)
	if err != nil {
		t.Fatalf("marshal pkix: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der})
}

func TestParseAndVerifyEd25519StreamMultiKeyAndPinnedRepoKey(t *testing.T) {
	// 1. Verify pinned ORNL release-signing-pubkey.pem parses cleanly
	repoPubPath := filepath.Join("..", "..", "..", "dist", "release", "release-signing-pubkey.pem")
	pinnedKeys, err := ParseEd25519PEMPubKeyFile(repoPubPath)
	if err != nil {
		t.Fatalf("failed to parse repo release-signing-pubkey.pem: %v", err)
	}
	if len(pinnedKeys) == 0 {
		t.Fatal("expected at least 1 pinned Ed25519 key in release-signing-pubkey.pem")
	}

	// 2. Multi-key rotation test (sign with key #2 of 3; payload > 2 MiB to exercise multi-chunk streaming)
	pub1, _, _ := ed25519.GenerateKey(rand.Reader)
	pub2, priv2, _ := ed25519.GenerateKey(rand.Reader)
	pub3, _, _ := ed25519.GenerateKey(rand.Reader)

	bundlePEM := bytes.Join([][]byte{
		encodePubKeyPEM(t, pub1),
		encodePubKeyPEM(t, pub2),
		encodePubKeyPEM(t, pub3),
	}, []byte("\n"))

	keys, err := ParseEd25519PEMPubKeys(bundlePEM)
	if err != nil {
		t.Fatalf("parse multi-key bundle: %v", err)
	}
	if len(keys) != 3 {
		t.Fatalf("expected 3 keys, got %d", len(keys))
	}

	payload := bytes.Repeat([]byte("OSCAR-v4.5.24-streaming-payload-block-"), 70000) // ~2.5 MiB
	rawSig := ed25519.Sign(priv2, payload)

	// Cross-check against stdlib ed25519.Verify
	if !ed25519.Verify(pub2, payload, rawSig) {
		t.Fatal("stdlib verify failed unexpectedly")
	}

	// Raw 64-byte signature
	ok, idx, err := VerifyEd25519Stream(bytes.NewReader(payload), rawSig, keys)
	if err != nil || !ok || idx != 1 {
		t.Fatalf("raw stream verify expected (true, 1, nil), got (%v, %d, %v)", ok, idx, err)
	}

	// Base64-encoded signature
	b64Sig := []byte(base64.StdEncoding.EncodeToString(rawSig) + "\n")
	ok, idx, err = VerifyEd25519Stream(bytes.NewReader(payload), b64Sig, keys)
	if err != nil || !ok || idx != 1 {
		t.Fatalf("b64 stream verify expected (true, 1, nil), got (%v, %d, %v)", ok, idx, err)
	}

	// Tampered payload must fail
	tampered := append([]byte(nil), payload...)
	tampered[len(tampered)/2] ^= 0x01
	ok, _, err = VerifyEd25519Stream(bytes.NewReader(tampered), rawSig, keys)
	if err != nil || ok {
		t.Fatalf("tampered payload must fail verification, got (%v, %v)", ok, err)
	}

	// Non-canonical S >= L must fail
	badS := append([]byte(nil), rawSig...)
	for i := 32; i < 64; i++ {
		badS[i] = 0xff
	}
	ok, _, err = VerifyEd25519Stream(bytes.NewReader(payload), badS, keys)
	if err != nil || ok {
		t.Fatalf("malleable S>=L signature must fail, got (%v, %v)", ok, err)
	}

	// > 16 keys must be rejected
	var tooMany bytes.Buffer
	for range 17 {
		p, _, _ := ed25519.GenerateKey(rand.Reader)
		tooMany.Write(encodePubKeyPEM(t, p))
	}
	if _, err := ParseEd25519PEMPubKeys(tooMany.Bytes()); err == nil {
		t.Fatal("expected error when bundle exceeds 16 Ed25519 keys")
	}
}

func TestEd25519OpenSSLInteroperability(t *testing.T) {
	if _, err := exec.LookPath("openssl"); err != nil {
		t.Skip("openssl not installed")
	}
	tmp := t.TempDir()
	privPath := filepath.Join(tmp, "key.pem")
	pubPath := filepath.Join(tmp, "pub.pem")
	dataPath := filepath.Join(tmp, "release.bin")
	sigPath := filepath.Join(tmp, "release.bin.sig")

	if err := exec.Command("openssl", "genpkey", "-algorithm", "ED25519", "-out", privPath).Run(); err != nil {
		t.Fatalf("openssl genpkey: %v", err)
	}
	if err := exec.Command("openssl", "pkey", "-in", privPath, "-pubout", "-out", pubPath).Run(); err != nil {
		t.Fatalf("openssl pkey pubout: %v", err)
	}
	if err := os.WriteFile(dataPath, []byte("OSCAR release archive bytes 2026\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := exec.Command("openssl", "pkeyutl", "-sign", "-inkey", privPath, "-rawin", "-in", dataPath, "-out", sigPath).Run(); err != nil {
		t.Fatalf("openssl pkeyutl -sign: %v", err)
	}

	ok, err := VerifyEd25519File(dataPath, sigPath, pubPath)
	if err != nil || !ok {
		t.Fatalf("VerifyEd25519File failed on OpenSSL signature: ok=%v err=%v", ok, err)
	}
}

func TestPBKDF2AndSHA512CryptAndWPA2PSK(t *testing.T) {
	// 1. OSCAR admin PBKDF2 round-trip
	enc, err := EncodeOscarAdminPBKDF2("StrongPortalAdm!2026")
	if err != nil {
		t.Fatalf("EncodeOscarAdminPBKDF2: %v", err)
	}
	if !strings.HasPrefix(enc, "# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:") {
		t.Fatalf("unexpected PBKDF2 prefix: %s", enc)
	}
	if ok, err := VerifyOscarAdminPBKDF2("StrongPortalAdm!2026", enc); err != nil || !ok {
		t.Fatalf("VerifyOscarAdminPBKDF2 failed: ok=%v err=%v", ok, err)
	}
	if ok, _ := VerifyOscarAdminPBKDF2("WrongPassword!2026", enc); ok {
		t.Fatal("VerifyOscarAdminPBKDF2 accepted wrong password")
	}

	// 2. Linux SHA-512 crypt ($6$) parity with openssl passwd -6
	const knownSalt = "oscar3110field"
	computed, err := HashLinuxSHA512CryptWithSalt("OscarChangeMe!24", knownSalt, 5000)
	if err != nil {
		t.Fatalf("HashLinuxSHA512CryptWithSalt: %v", err)
	}
	// Exact known hash from dist/release/ubuntu/autoinstall/user-data.yaml line 55!
	const expectedFromRepo = "$6$oscar3110field$B6BEPK3spFszW4DqG2E2K5g4MRdho0pjvuQJ8BtTfd9UJMZgCDHRhXeLvm2DQPTc8l47rUnfFDzkt8jRPUcVG0"
	if computed != expectedFromRepo {
		t.Fatalf("SHA-512 crypt mismatch vs user-data.yaml:\n got: %s\nwant: %s", computed, expectedFromRepo)
	}
	if !ValidSHA512CryptHash(computed) {
		t.Fatal("ValidSHA512CryptHash rejected valid hash")
	}
	if ok, err := VerifyLinuxSHA512Crypt("OscarChangeMe!24", computed); err != nil || !ok {
		t.Fatalf("VerifyLinuxSHA512Crypt failed: ok=%v err=%v", ok, err)
	}
	if ok, _ := VerifyLinuxSHA512Crypt("NotThePassword", computed); ok {
		t.Fatal("VerifyLinuxSHA512Crypt accepted wrong password")
	}

	// Also test long password (>64 bytes) against openssl passwd -6 if available
	if _, err := exec.LookPath("openssl"); err == nil {
		longPw := strings.Repeat("Ab1!xY9@", 10) // 80 bytes
		cmd := exec.Command("openssl", "passwd", "-6", "-salt", "TestSalt12345678", "-stdin")
		cmd.Stdin = strings.NewReader(longPw)
		out, err := cmd.Output()
		if err == nil {
			want := strings.TrimSpace(string(out))
			got, err := HashLinuxSHA512CryptWithSalt(longPw, "TestSalt12345678", 5000)
			if err != nil {
				t.Fatalf("HashLinuxSHA512CryptWithSalt long: %v", err)
			}
			if got != want {
				t.Fatalf("long password SHA-512 crypt mismatch vs openssl:\n got: %s\nwant: %s", got, want)
			}
		}
	}

	// 3. WPA2-PSK RFC 6070 / IEEE 802.11i test vector (wpa_passphrase "myssid" "passphrase")
	psk, err := DeriveWPA2PSK("IEEE", "password")
	if err != nil {
		t.Fatalf("DeriveWPA2PSK: %v", err)
	}
	const expectedIEEEVector = "f42c6fc52df0ebef9ebb4b90b38a5f902e83fe1b135a70e23aed762e9710a12e"
	if psk != expectedIEEEVector {
		t.Fatalf("WPA2 PSK IEEE vector mismatch:\n got: %s\nwant: %s", psk, expectedIEEEVector)
	}

	// 4. ScrubAndRemoveFile
	tmp := t.TempDir()
	secretPath := filepath.Join(tmp, "secret.txt")
	if err := os.WriteFile(secretPath, []byte("top-secret-value"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := ScrubAndRemoveFile(secretPath); err != nil {
		t.Fatalf("ScrubAndRemoveFile: %v", err)
	}
	if _, err := os.Stat(secretPath); !os.IsNotExist(err) {
		t.Fatal("expected secret file to be removed")
	}
}
