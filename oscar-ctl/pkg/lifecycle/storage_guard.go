package lifecycle

import (
	"fmt"
	"path"
	"path/filepath"
	"regexp"
	goruntime "runtime"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

var (
	// Matches version segments under a .../releases/<ver>/... hierarchy (e.g. 4.5.24, v4.6.0-rc.1, oscar-4.5.24).
	versionedReleaseSegRe = regexp.MustCompile(`^(?:v|oscar-)?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:-r[0-9]+)?$`)
	// Matches standalone versioned release folder names (e.g. oscar-4.5.24, oscar-4.6.0-rc.1-r20261222120000),
	// excluding non-release siblings like oscar-storage or oscar-4.6.0-storage.
	oscarReleaseDirSegRe = regexp.MustCompile(`^oscar-[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:-r[0-9]{14})?$`)
)

// CheckStoragePathsInVersionedRelease inspects <releaseDir>/.env (read-only) and returns
// non-fatal warning strings whenever OSCAR_ARCHIVE_DIR or OSCAR_BACKUP_DIR resolves inside
// the active release directory or any versioned release directory (such as .../releases/<ver>/...
// or .../oscar-<semver>/...), where manual release-folder pruning could orphan Parquet archives
// or backups.
//
// Returns nil on healthy sibling storage layouts (e.g. /srv/oscar/oscar-storage/archive,
// C:\OSCAR\oscar-storage\archive, /mnt/oscar-10yr/archive) and when .env does not exist.
func CheckStoragePathsInVersionedRelease(releaseDir string) []string {
	envPath := filepath.Join(releaseDir, ".env")
	ef, err := runtime.LoadEnvFile(envPath)
	if err != nil {
		return nil
	}

	physRel := normalizeStorageProbePath(releaseDir, "")
	backupMode := strings.TrimSpace(ef.Get("OSCAR_BACKUP_MODE", ""))

	type candidate struct {
		key string
		raw string
	}
	var checks []candidate
	if v := strings.TrimSpace(ef.Get("OSCAR_ARCHIVE_DIR", "")); v != "" {
		checks = append(checks, candidate{key: "OSCAR_ARCHIVE_DIR", raw: v})
	}
	if v := strings.TrimSpace(ef.Get("OSCAR_BACKUP_DIR", "")); v != "" || strings.EqualFold(backupMode, "single") {
		if v != "" {
			checks = append(checks, candidate{key: "OSCAR_BACKUP_DIR", raw: v})
		}
	}

	var warnings []string
	for _, c := range checks {
		resolved := normalizeStorageProbePath(c.raw, releaseDir)
		if reason := detectVersionedReleaseContainment(resolved, physRel); reason != "" {
			warnings = append(warnings, fmt.Sprintf(
				"%s (%s) resolves inside %s; relocate persistent storage outside versioned release directories (e.g. a sibling oscar-storage directory) so release pruning never orphans data.",
				c.key, c.raw, reason,
			))
		}
	}
	return warnings
}

func normalizeStorageProbePath(raw, baseDir string) string {
	cleaned := strings.TrimSpace(raw)
	if cleaned == "" {
		return ""
	}
	// When unit-testing Windows drive paths on a non-Windows OS, normalize deterministically
	// via POSIX path.Clean without letting OS filepath semantics alter the drive prefix.
	isWinStyle := winLocalDriveAbsRe.MatchString(cleaned) || strings.Contains(cleaned, `\`)
	if isWinStyle && goruntime.GOOS != "windows" {
		norm := strings.ReplaceAll(cleaned, `\`, "/")
		if len(norm) >= 2 && norm[1] == ':' {
			drive := strings.ToUpper(norm[:2])
			rest := path.Clean("/" + norm[2:])
			return drive + rest
		}
		return path.Clean(norm)
	}
	// On Windows, POSIX-style absolute paths (e.g. WSL /srv/oscar/... or /mnt/c/...) are NOT
	// reported as absolute by filepath.IsAbs; treat them as standalone POSIX paths rather than
	// joining them onto a Windows drive-letter baseDir.
	if goruntime.GOOS == "windows" && strings.HasPrefix(cleaned, "/") && !strings.HasPrefix(cleaned, "//") {
		return path.Clean(cleaned)
	}

	p := cleaned
	if !filepath.IsAbs(p) && baseDir != "" {
		p = filepath.Join(baseDir, p)
	}
	abs, err := filepath.Abs(p)
	if err == nil {
		p = abs
	}
	// Resolve symlinks and Windows 8.3 short paths (e.g. RUNNER~1 -> runneradmin) along the
	// deepest existing ancestor prefix without failing on missing leaf directories.
	p = resolveExistingPrefixSymlinks(p)
	slashed := filepath.ToSlash(filepath.Clean(p))
	if len(slashed) >= 2 && slashed[1] == ':' {
		slashed = strings.ToUpper(slashed[:2]) + slashed[2:]
	}
	return slashed
}

func resolveExistingPrefixSymlinks(p string) string {
	cur := filepath.Clean(p)
	var suffix []string
	for {
		if real, err := filepath.EvalSymlinks(cur); err == nil {
			parts := append([]string{real}, suffix...)
			return filepath.Join(parts...)
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return filepath.Clean(p)
		}
		suffix = append([]string{filepath.Base(cur)}, suffix...)
		cur = parent
	}
}

func detectVersionedReleaseContainment(resolvedSlash, physRelSlash string) string {
	if resolvedSlash == "" {
		return ""
	}
	// 1. Direct containment inside (or equal to) active releaseDir
	if physRelSlash != "" && pathEqualsOrWithin(resolvedSlash, physRelSlash) {
		return fmt.Sprintf("the active release directory (%s)", physRelSlash)
	}

	segs := strings.Split(strings.Trim(resolvedSlash, "/"), "/")
	for i, seg := range segs {
		if seg == "" {
			continue
		}
		// 2. .../releases/<ver>/...
		if strings.EqualFold(seg, "releases") && i+1 < len(segs) && versionedReleaseSegRe.MatchString(segs[i+1]) {
			return fmt.Sprintf("a versioned release directory (releases/%s)", segs[i+1])
		}
		// 3. .../oscar-<semver>[-r<ts>]/... (excluding non-release siblings like oscar-storage or oscar-4.6.0-storage)
		if oscarReleaseDirSegRe.MatchString(seg) && !strings.HasSuffix(strings.ToLower(seg), "-storage") {
			return fmt.Sprintf("a versioned release directory (%s)", seg)
		}
	}
	return ""
}

func pathEqualsOrWithin(targetSlash, rootSlash string) bool {
	t := strings.TrimRight(targetSlash, "/")
	r := strings.TrimRight(rootSlash, "/")
	if r == "" {
		return false
	}
	if goruntime.GOOS == "windows" || winLocalDriveAbsRe.MatchString(r) {
		t = strings.ToLower(t)
		r = strings.ToLower(r)
	}
	return t == r || strings.HasPrefix(t, r+"/")
}
