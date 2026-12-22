// Package update implements OSCAR's signed, zero-login system updater,
// SemVer 2.0.0 comparison utilities, WAITING_FOR_BACKUP + cancel-wait IPC,
// pure-Go Ed25519 verification, automatic rollback, and post-upgrade pruning
// (100% wire-compatible with SystemUpdateHostBridge.java, SystemUpdateApi.ts,
// and dist/release/oscar-update.{sh,ps1}).
package update

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

var (
	// semverLenientRe allows optional leading "v" for shared oscar-imager CompareSemver callers.
	semverLenientRe = regexp.MustCompile(`^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$`)
	// semverStrictRe enforces strict OSCAR release version format (NO leading "v").
	semverStrictRe = regexp.MustCompile(`^([0-9]+)\.([0-9]+)\.([0-9]+)(?:-([0-9A-Za-z.-]+))?$`)
	digitsOnlyRe   = regexp.MustCompile(`^[0-9]+$`)
)

// ValidateSemVer checks strict OSCAR semantic version syntax (no leading "v").
func ValidateSemVer(v string) bool {
	return semverStrictRe.MatchString(strings.TrimSpace(v))
}

// ValidateSemVer40 validates strict SemVer syntax AND requires major version >= 4.
func ValidateSemVer40(v string) error {
	trimmed := strings.TrimSpace(v)
	m := semverStrictRe.FindStringSubmatch(trimmed)
	if len(m) < 4 {
		return fmt.Errorf("invalid OSCAR version %q (expected X.Y.Z or X.Y.Z-prerelease without leading 'v')", v)
	}
	maj, err := strconv.Atoi(m[1])
	if err != nil || maj < 4 {
		return fmt.Errorf("in-place system update requires OSCAR 4.0.0 or newer (got %s)", trimmed)
	}
	return nil
}

// IsPrerelease reports whether a valid semver string carries a prerelease suffix.
func IsPrerelease(v string) bool {
	p, ok := parseSemver(v)
	return ok && p.pre != ""
}

// CompareSemver returns -1, 0, or 1 comparing semver strings a and b according to
// full SemVer 2.0.0 precedence (dot-separated prerelease identifiers with numeric
// comparison so rc.10 > rc.2, numeric < alphanumeric, and final > prerelease).
func CompareSemver(a, b string) int {
	pa, oka := parseSemver(a)
	pb, okb := parseSemver(b)
	if !oka || !okb {
		return strings.Compare(a, b)
	}
	for i := 0; i < 3; i++ {
		if pa.nums[i] < pb.nums[i] {
			return -1
		}
		if pa.nums[i] > pb.nums[i] {
			return 1
		}
	}
	// Final release strictly ranks above prerelease
	if pa.pre == "" && pb.pre != "" {
		return 1
	}
	if pa.pre != "" && pb.pre == "" {
		return -1
	}
	if pa.pre == pb.pre {
		return 0
	}

	// SemVer 2.0.0 dot-separated prerelease identifier comparison
	aParts := strings.Split(pa.pre, ".")
	bParts := strings.Split(pb.pre, ".")
	minLen := len(aParts)
	if len(bParts) < minLen {
		minLen = len(bParts)
	}
	for i := 0; i < minLen; i++ {
		ai, bi := aParts[i], bParts[i]
		if ai == bi {
			continue
		}
		aNum := digitsOnlyRe.MatchString(ai)
		bNum := digitsOnlyRe.MatchString(bi)
		switch {
		case aNum && bNum:
			an, _ := strconv.Atoi(ai)
			bn, _ := strconv.Atoi(bi)
			if an < bn {
				return -1
			}
			if an > bn {
				return 1
			}
		case aNum && !bNum:
			// Numeric identifiers always have lower precedence than non-numeric identifiers
			return -1
		case !aNum && bNum:
			return 1
		default:
			if ai < bi {
				return -1
			}
			return 1
		}
	}
	if len(aParts) < len(bParts) {
		return -1
	}
	if len(aParts) > len(bParts) {
		return 1
	}
	return 0
}

type parsedSemver struct {
	nums [3]int
	pre  string
}

func parseSemver(v string) (parsedSemver, bool) {
	m := semverLenientRe.FindStringSubmatch(strings.TrimSpace(v))
	if len(m) < 4 {
		return parsedSemver{}, false
	}
	maj, _ := strconv.Atoi(m[1])
	min, _ := strconv.Atoi(m[2])
	pat, _ := strconv.Atoi(m[3])
	return parsedSemver{nums: [3]int{maj, min, pat}, pre: m[4]}, true
}
