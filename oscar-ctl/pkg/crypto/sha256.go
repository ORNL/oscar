package crypto

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"regexp"
	"strings"
)

var (
	sha256BinaryLineRe = regexp.MustCompile(`^([0-9a-fA-F]{64}) \*(.+)$`)
	sha256StrictLineRe = regexp.MustCompile(`^([0-9a-fA-F]{64}) [ *](.+)$`)
	sha256AnyLineRe    = regexp.MustCompile(`^([0-9a-fA-F]{64})\s+\*?(.+)$`)
)

// SHA256Reader streams r through SHA-256 using a 1 MiB buffer and returns the
// lowercase hex digest and total bytes read.
func SHA256Reader(r io.Reader) (string, int64, error) {
	h := sha256.New()
	buf := make([]byte, streamChunkBytes)
	n, err := io.CopyBuffer(h, r, buf)
	if err != nil {
		return "", n, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}

// SHA256File computes the lowercase SHA-256 hex digest of a regular file.
func SHA256File(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	sum, _, err := SHA256Reader(f)
	if err != nil {
		return "", fmt.Errorf("sha256 %s: %w", path, err)
	}
	return sum, nil
}

// ParseStrictBinarySHA256SUMSLine parses a strict `<64hex> *<path>` entry.
func ParseStrictBinarySHA256SUMSLine(line string) (digest string, relPath string, ok bool) {
	m := sha256BinaryLineRe.FindStringSubmatch(line)
	if len(m) != 3 {
		return "", "", false
	}
	return strings.ToLower(m[1]), m[2], true
}

// ParseStrictSHA256SUMSLine parses a strict GNU sha256sum entry in either
// binary (`<64hex> *<path>`) or text (`<64hex>  <path>`) format without trimming
// the path, matching verify-bundle.sh and verify-bundle.ps1.
func ParseStrictSHA256SUMSLine(line string) (digest string, relPath string, ok bool) {
	m := sha256StrictLineRe.FindStringSubmatch(line)
	if len(m) != 3 {
		return "", "", false
	}
	return strings.ToLower(m[1]), m[2], true
}

// ParseFlexibleSHA256SUMSLine parses either `<64hex> *<path>` or `<64hex>  <path>`
// (used for upstream Ubuntu SHA256SUMS and OSCAR-<ver>-SHA256SUMS.txt).
func ParseFlexibleSHA256SUMSLine(line string) (digest string, name string, ok bool) {
	m := sha256AnyLineRe.FindStringSubmatch(strings.TrimSpace(line))
	if len(m) != 3 {
		return "", "", false
	}
	return strings.ToLower(m[1]), strings.TrimSpace(m[2]), true
}
