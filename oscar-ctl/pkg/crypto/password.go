package crypto

import (
	"bytes"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"math/big"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	// OscarAdminPBKDF2Iterations matches oscar-installer-server.py / oscar-installer-win.ps1 / Java BasicSessionAuthenticator.
	OscarAdminPBKDF2Iterations = 310000
	oscarAdminSaltBytes        = 16
	oscarAdminKeyBytes         = 32

	sha512CryptDefaultRounds = 5000
	sha512CryptMinRounds     = 1000
	sha512CryptMaxRounds     = 999999999
	sha512CryptAlphabet      = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
	passphraseAlphabet       = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
)

var (
	sha512CryptHashRe = regexp.MustCompile(`^\$6\$(rounds=[0-9]+\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}$`)
	hex64Re           = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
)

// ValidatePassword validates single-line UTF-8 passwords (zero NUL / control characters, minimum rune count).
func ValidatePassword(pw, label string, minLen int) error {
	if !utf8.ValidString(pw) {
		return fmt.Errorf("%s must be valid UTF-8", label)
	}
	if strings.ContainsAny(pw, "\r\n\x00") {
		return fmt.Errorf("%s must be a single line without control characters", label)
	}
	for _, r := range pw {
		if r < 32 || r == 127 {
			return fmt.Errorf("%s must not contain control characters", label)
		}
	}
	if utf8.RuneCountInString(pw) < minLen {
		return fmt.Errorf("%s must contain at least %d characters", label, minLen)
	}
	return nil
}

// ReadSingleLinePasswordFile reads and validates a password from a 0600 file on disk.
func ReadSingleLinePasswordFile(path, label string, minLen int) (string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("%s file error: %w", label, err)
	}
	if bytes.IndexByte(raw, 0) >= 0 {
		return "", fmt.Errorf("%s must not contain control characters", label)
	}
	if !utf8.Valid(raw) {
		return "", fmt.Errorf("%s must be valid UTF-8", label)
	}
	text := string(raw)
	text = strings.TrimSuffix(text, "\n")
	text = strings.TrimSuffix(text, "\r")
	if strings.ContainsAny(text, "\r\n") {
		return "", fmt.Errorf("%s must contain a single-line password", label)
	}
	if err := ValidatePassword(text, label, minLen); err != nil {
		return "", err
	}
	return text, nil
}

// EncodeOscarAdminPBKDF2 produces OSCAR's `# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:<b64salt>:<b64dk>` line.
func EncodeOscarAdminPBKDF2(password string) (string, error) {
	if password == "" {
		return "", errors.New("OSCAR admin password must not be empty")
	}
	salt := make([]byte, oscarAdminSaltBytes)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	dk, err := pbkdf2.Key(sha256.New, password, salt, OscarAdminPBKDF2Iterations, oscarAdminKeyBytes)
	if err != nil {
		return "", err
	}
	defer ZeroBytes(dk)
	return fmt.Sprintf("# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:%d:%s:%s",
		OscarAdminPBKDF2Iterations,
		base64.StdEncoding.EncodeToString(salt),
		base64.StdEncoding.EncodeToString(dk),
	), nil
}

// VerifyOscarAdminPBKDF2 verifies a plaintext password against an OSCAR PBKDF2_PREENCODED line.
func VerifyOscarAdminPBKDF2(password, encoded string) (bool, error) {
	trimmed := strings.TrimSpace(encoded)
	trimmed = strings.TrimPrefix(trimmed, "# PBKDF2_PREENCODED:")
	parts := strings.Split(trimmed, ":")
	if len(parts) != 4 || parts[0] != "PBKDF2WithHmacSHA256" {
		return false, errors.New("invalid OSCAR PBKDF2_PREENCODED format")
	}
	iters, err := strconv.Atoi(parts[1])
	if err != nil || iters < 10000 {
		return false, errors.New("invalid PBKDF2 iteration count")
	}
	salt, err := base64.StdEncoding.DecodeString(parts[2])
	if err != nil || len(salt) == 0 {
		return false, errors.New("invalid PBKDF2 salt")
	}
	expectedDK, err := base64.StdEncoding.DecodeString(parts[3])
	if err != nil || len(expectedDK) == 0 {
		return false, errors.New("invalid PBKDF2 derived key")
	}
	actualDK, err := pbkdf2.Key(sha256.New, password, salt, iters, len(expectedDK))
	if err != nil {
		return false, err
	}
	defer ZeroBytes(actualDK)
	return subtle.ConstantTimeCompare(actualDK, expectedDK) == 1, nil
}

// ValidSHA512CryptHash returns true when h is a structurally valid Linux SHA-512 crypt ($6$) hash.
func ValidSHA512CryptHash(h string) bool {
	return sha512CryptHashRe.MatchString(h)
}

// HashLinuxSHA512Crypt generates a Linux shadow-compatible SHA-512 crypt ($6$) hash
// with a fresh 16-character cryptographic salt and 5,000 rounds (Ulrich Drepper spec).
func HashLinuxSHA512Crypt(password string) (string, error) {
	salt, err := randomFromAlphabet(sha512CryptAlphabet, 16)
	if err != nil {
		return "", err
	}
	return HashLinuxSHA512CryptWithSalt(password, salt, sha512CryptDefaultRounds)
}

// HashLinuxSHA512CryptWithSalt computes deterministic SHA-512 crypt ($6$) for testing/verification.
func HashLinuxSHA512CryptWithSalt(password, salt string, rounds int) (string, error) {
	if len(salt) == 0 || len(salt) > 16 {
		return "", errors.New("sha512-crypt salt must be 1..16 characters")
	}
	for i := range len(salt) {
		if !strings.ContainsRune(sha512CryptAlphabet, rune(salt[i])) {
			return "", fmt.Errorf("invalid sha512-crypt salt character %q", salt[i])
		}
	}
	explicitRounds := rounds != sha512CryptDefaultRounds
	if rounds < sha512CryptMinRounds {
		rounds = sha512CryptMinRounds
	} else if rounds > sha512CryptMaxRounds {
		rounds = sha512CryptMaxRounds
	}

	pw := []byte(password)
	sb := []byte(salt)

	// Step 4-8: Alternate digest B = SHA512(pw + salt + pw)
	hAlt := sha512.New()
	hAlt.Write(pw)
	hAlt.Write(sb)
	hAlt.Write(pw)
	alt := hAlt.Sum(nil)

	// Step 1-3, 9-12: Digest A
	hA := sha512.New()
	hA.Write(pw)
	hA.Write(sb)
	for cnt := len(pw); cnt > 64; cnt -= 64 {
		hA.Write(alt)
	}
	if rem := len(pw) % 64; rem > 0 {
		hA.Write(alt[:rem])
	} else if len(pw) > 0 && len(pw) == 64 {
		hA.Write(alt)
	}
	for cnt := len(pw); cnt > 0; cnt >>= 1 {
		if (cnt & 1) != 0 {
			hA.Write(alt)
		} else {
			hA.Write(pw)
		}
	}
	cur := hA.Sum(nil)

	// Step 13-16: Byte sequence P
	hDP := sha512.New()
	for range len(pw) {
		hDP.Write(pw)
	}
	dp := hDP.Sum(nil)
	pBytes := repeatToLen(dp, len(pw))

	// Step 17-20: Byte sequence S
	hDS := sha512.New()
	for range 16 + int(cur[0]) {
		hDS.Write(sb)
	}
	ds := hDS.Sum(nil)
	sBytes := repeatToLen(ds, len(sb))

	// Step 21: rounds loop
	hC := sha512.New()
	for r := range rounds {
		hC.Reset()
		if (r & 1) != 0 {
			hC.Write(pBytes)
		} else {
			hC.Write(cur)
		}
		if r%3 != 0 {
			hC.Write(sBytes)
		}
		if r%7 != 0 {
			hC.Write(pBytes)
		}
		if (r & 1) != 0 {
			hC.Write(cur)
		} else {
			hC.Write(pBytes)
		}
		cur = hC.Sum(cur[:0])
	}

	var b strings.Builder
	b.Grow(128)
	b.WriteString("$6$")
	if explicitRounds {
		fmt.Fprintf(&b, "rounds=%d$", rounds)
	}
	b.WriteString(salt)
	b.WriteByte('$')
	encodeCrypt24(&b, cur[0], cur[21], cur[42], 4)
	encodeCrypt24(&b, cur[22], cur[43], cur[1], 4)
	encodeCrypt24(&b, cur[44], cur[2], cur[23], 4)
	encodeCrypt24(&b, cur[3], cur[24], cur[45], 4)
	encodeCrypt24(&b, cur[25], cur[46], cur[4], 4)
	encodeCrypt24(&b, cur[47], cur[5], cur[26], 4)
	encodeCrypt24(&b, cur[6], cur[27], cur[48], 4)
	encodeCrypt24(&b, cur[28], cur[49], cur[7], 4)
	encodeCrypt24(&b, cur[50], cur[8], cur[29], 4)
	encodeCrypt24(&b, cur[9], cur[30], cur[51], 4)
	encodeCrypt24(&b, cur[31], cur[52], cur[10], 4)
	encodeCrypt24(&b, cur[53], cur[11], cur[32], 4)
	encodeCrypt24(&b, cur[12], cur[33], cur[54], 4)
	encodeCrypt24(&b, cur[34], cur[55], cur[13], 4)
	encodeCrypt24(&b, cur[56], cur[14], cur[35], 4)
	encodeCrypt24(&b, cur[15], cur[36], cur[57], 4)
	encodeCrypt24(&b, cur[37], cur[58], cur[16], 4)
	encodeCrypt24(&b, cur[59], cur[17], cur[38], 4)
	encodeCrypt24(&b, cur[18], cur[39], cur[60], 4)
	encodeCrypt24(&b, cur[40], cur[61], cur[19], 4)
	encodeCrypt24(&b, cur[62], cur[20], cur[41], 4)
	encodeCrypt24(&b, 0, 0, cur[63], 2)

	return b.String(), nil
}

// VerifyLinuxSHA512Crypt checks plaintext password against a $6$ Linux shadow hash.
func VerifyLinuxSHA512Crypt(password, encoded string) (bool, error) {
	if !ValidSHA512CryptHash(encoded) {
		return false, errors.New("invalid SHA-512 crypt hash format")
	}
	body := strings.TrimPrefix(encoded, "$6$")
	rounds := sha512CryptDefaultRounds
	explicitRounds := false
	if strings.HasPrefix(body, "rounds=") {
		idx := strings.IndexByte(body, '$')
		rVal, err := strconv.Atoi(body[len("rounds="):idx])
		if err != nil {
			return false, err
		}
		rounds = rVal
		explicitRounds = true
		body = body[idx+1:]
	}
	sep := strings.IndexByte(body, '$')
	salt := body[:sep]
	computed, err := HashLinuxSHA512CryptWithSalt(password, salt, rounds)
	if err != nil {
		return false, err
	}
	if explicitRounds && rounds == sha512CryptDefaultRounds {
		// Normalize explicit rounds=5000 prefix when comparing.
		computed = "$6$rounds=5000$" + strings.TrimPrefix(computed, "$6$")
	}
	return subtle.ConstantTimeCompare([]byte(computed), []byte(encoded)) == 1, nil
}

func repeatToLen(src []byte, n int) []byte {
	if n == 0 {
		return nil
	}
	out := make([]byte, n)
	for offset := 0; offset < n; offset += len(src) {
		copy(out[offset:], src)
	}
	return out
}

func encodeCrypt24(b *strings.Builder, b2, b1, b0 byte, n int) {
	w := (uint32(b2) << 16) | (uint32(b1) << 8) | uint32(b0)
	for range n {
		b.WriteByte(sha512CryptAlphabet[w&0x3f])
		w >>= 6
	}
}

// DeriveWPA2PSK derives the 64-lowercase-hex IEEE 802.11i WPA2-PSK key using PBKDF2-HMAC-SHA1
// (4096 iterations, 32 bytes) so plaintext Wi-Fi passphrases are never written to WPA2 seeds.
// If passphrase is already a 64-hex PSK, it is normalized to lowercase and returned as-is.
func DeriveWPA2PSK(ssid, passphrase string) (string, error) {
	if len(ssid) == 0 || len(ssid) > 32 {
		return "", errors.New("Wi-Fi SSID must be 1..32 bytes")
	}
	if strings.ContainsAny(ssid, "\x00\r\n") {
		return "", errors.New("Wi-Fi SSID must not contain NUL or newline characters")
	}
	if hex64Re.MatchString(passphrase) {
		return strings.ToLower(passphrase), nil
	}
	if len(passphrase) < 8 || len(passphrase) > 63 {
		return "", errors.New("WPA2-PSK passphrase must be 8..63 ASCII characters (or 64 hex chars)")
	}
	for i := range len(passphrase) {
		if passphrase[i] < 0x20 || passphrase[i] > 0x7e {
			return "", errors.New("WPA2-PSK passphrase must contain printable ASCII characters")
		}
	}
	dk, err := pbkdf2.Key(sha1.New, passphrase, []byte(ssid), 4096, 32)
	if err != nil {
		return "", err
	}
	defer ZeroBytes(dk)
	return hex.EncodeToString(dk), nil
}

// GenerateRandomPassphrase generates a human-readable grouped cryptographic password
// matching create-autoinstall-usb.sh (e.g. 4 groups of 4 chars joined by "-").
func GenerateRandomPassphrase(groups, groupLen int) (string, error) {
	if groups <= 0 || groupLen <= 0 {
		return "", errors.New("groups and groupLen must be positive")
	}
	parts := make([]string, groups)
	for i := range groups {
		s, err := randomFromAlphabet(passphraseAlphabet, groupLen)
		if err != nil {
			return "", err
		}
		parts[i] = s
	}
	return strings.Join(parts, "-"), nil
}

func randomFromAlphabet(alphabet string, length int) (string, error) {
	max := big.NewInt(int64(len(alphabet)))
	out := make([]byte, length)
	for i := range length {
		idx, err := rand.Int(rand.Reader, max)
		if err != nil {
			return "", err
		}
		out[i] = alphabet[idx.Int64()]
	}
	return string(out), nil
}

// ZeroBytes overwrites a byte slice in memory with zeros.
func ZeroBytes(b []byte) {
	clear(b)
}

// ScrubAndRemoveFile overwrites a regular file with zeros, syncs, and unlinks it.
func ScrubAndRemoveFile(path string) error {
	fi, err := os.Lstat(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if fi.Mode().IsRegular() && fi.Size() > 0 {
		if f, err := os.OpenFile(path, os.O_WRONLY, 0); err == nil {
			zeros := make([]byte, min(fi.Size(), 64*1024))
			remaining := fi.Size()
			for remaining > 0 {
				chunk := zeros
				if int64(len(chunk)) > remaining {
					chunk = zeros[:remaining]
				}
				if _, werr := f.Write(chunk); werr != nil {
					break
				}
				remaining -= int64(len(chunk))
			}
			_ = f.Sync()
			_ = f.Close()
		}
	}
	return os.Remove(path)
}

// ScrubAndRemoveDir zero-overwrites every regular file under dir and removes the tree.
func ScrubAndRemoveDir(dir string) error {
	_ = filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if d.Type().IsRegular() {
			_ = ScrubAndRemoveFile(p)
		}
		return nil
	})
	return os.RemoveAll(dir)
}
