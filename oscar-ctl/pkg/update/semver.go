// Package update provides semantic-version comparison utilities shared by
// oscar-imager and oscar-ctl. Full host system-updater orchestration remains
// in dist/release/oscar-update.{sh,ps1} until Wave 3.
package update

import (
	"regexp"
	"strconv"
	"strings"
)

var semverRe = regexp.MustCompile(`^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$`)

// CompareSemver returns -1, 0, or 1 comparing semver strings a and b.
// Final releases rank strictly above prereleases of the same major.minor.patch.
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
	// Release > prerelease
	if pa.pre == "" && pb.pre != "" {
		return 1
	}
	if pa.pre != "" && pb.pre == "" {
		return -1
	}
	return strings.Compare(pa.pre, pb.pre)
}

type parsedSemver struct {
	nums [3]int
	pre  string
}

func parseSemver(v string) (parsedSemver, bool) {
	m := semverRe.FindStringSubmatch(strings.TrimSpace(v))
	if len(m) < 4 {
		return parsedSemver{}, false
	}
	maj, _ := strconv.Atoi(m[1])
	min, _ := strconv.Atoi(m[2])
	pat, _ := strconv.Atoi(m[3])
	return parsedSemver{nums: [3]int{maj, min, pat}, pre: m[4]}, true
}
