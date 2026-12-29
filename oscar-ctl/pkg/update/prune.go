package update

import (
	"context"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

var (
	releaseDirNameRe     = regexp.MustCompile(`^oscar-([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)(?:-r[0-9]{14})?$`)
	nestedVersionDirRe   = regexp.MustCompile(`^v?([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)$`)
	orphanStageVolNameRe = regexp.MustCompile(`^oscar_usb_(?:.*stage_|pgverify_|rscratch_)`)
	oscarImageRepos      = map[string]bool{
		"oscar":                      true,
		"oscar-postgis":              true,
		"oscar-gateway":              true,
		"oscar-tunnel":               true,
		"oscar-rpm-proxy":            true,
		"oscar-academy-proxy":        true,
		"oscar-sandbox":              true,
		"ghcr.io/ornl/oscar":         true,
		"ghcr.io/ornl/oscar-postgis": true,
	}
	oscarBaseImageRepos = map[string]bool{
		"nginx/nginx-unprivileged": true,
		"postgis/postgis":          true,
		"ghcr.io/ornl/postgis":     true,
	}
	protectedDirLeaves = map[string]bool{
		"oscar-storage":     true,
		"academy":           true,
		"archive":           true,
		"backups":           true,
		"secrets":           true,
		"tls":               true,
		"oscar-update-work": true,
		"remote-access":     true,
		"host-ipc":          true,
		"host-health":       true,
		"ups":               true,
	}
)

// PruneAfterUpgrade implements PR #310 / #314 post-upgrade cleanup:
//   - Honors OSCAR_UPDATE_SKIP_PRUNE=1 and OSCAR_KEEP_PRIOR_RELEASES (default 1, clamped 0..10).
//   - Checks PostgreSQL volume for .oscar-rollback-* via shell-free `--entrypoint find`
//     (if present, skips ALL cleanup so a pending major-PG rollback is never broken!).
//   - Prunes old flat (<parent>/oscar-<ver>) and nested (<grand>/<ver>/oscar-<ver>) release
//     directories while protecting activeDir, immediate priorDir, OSCAR_ARCHIVE_DIR,
//     OSCAR_BACKUP_DIR, .oscar-storage-root, symlinks, and protected storage leaf names.
//   - Prunes unreferenced OSCAR Docker images (preserving oscar:baseline-* and third-party
//     images), dangling images, BuildKit cache (>24h & reserved-space), and orphan
//     oscar_usb_*stage_* / pgverify / rscratch volumes (>24h).
func (m *Manager) PruneAfterUpgrade(ctx context.Context, activeDir, priorDir string, logf func(string, ...any)) {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	if os.Getenv("OSCAR_UPDATE_SKIP_PRUNE") == "1" {
		logf("Skipping post-upgrade cleanup (OSCAR_UPDATE_SKIP_PRUNE=1).")
		return
	}
	keepPrior := resolveKeepPriorReleases(activeDir)
	isDryRun := os.Getenv("OSCAR_UPDATE_DRY_RUN_UPGRADE") == "1"
	doDockerPrune := !isDryRun || os.Getenv("OSCAR_UPDATE_ENABLE_DOCKER_PRUNE") == "1"

	activeVer := readEnvOrExampleVersion(activeDir)

	// 1. PR #310 / #314 shell-free .oscar-rollback-* safety guard
	if doDockerPrune && m.hasPostgresRollbackMarker(ctx, activeVer) {
		logf("WARNING: Detected .oscar-rollback-* marker in oscar_postgres_data; skipping ALL post-upgrade pruning to protect rollback safety.")
		return
	}

	// 2. Collect protected storage paths from activeDir/.env and active Academy service
	protectedPaths := collectProtectedPaths(activeDir, priorDir)
	academyDirs, academyVers := collectAcademyProtected(activeDir)
	protectedPaths = append(protectedPaths, academyDirs...)

	// 3. Prune prior release directories (flat & nested layouts)
	retainedDirs, retainedVers := prunePriorReleaseDirs(activeDir, priorDir, keepPrior, protectedPaths, logf)
	if activeVer != "" {
		retainedVers[activeVer] = true
	}
	for _, av := range academyVers {
		if av != "" {
			retainedVers[av] = true
		}
	}

	// 4. Docker image, BuildKit cache, and orphan staging volume pruning
	if doDockerPrune && m.Runner != nil {
		m.pruneUnusedDockerArtifacts(ctx, retainedDirs, retainedVers, keepPrior, logf)
	}
}

func resolveKeepPriorReleases(activeDir string) int {
	raw := strings.TrimSpace(os.Getenv("OSCAR_KEEP_PRIOR_RELEASES"))
	if raw == "" {
		if ef, err := oscarRt.LoadEnvFile(filepath.Join(activeDir, ".env")); err == nil {
			raw = strings.TrimSpace(ef.Get("OSCAR_KEEP_PRIOR_RELEASES", ""))
		}
	}
	if raw == "" {
		return 1
	}
	n, err := strconv.Atoi(raw)
	if err != nil {
		return 1
	}
	if n < 0 {
		return 0
	}
	if n > 10 {
		return 10
	}
	return n
}

func (m *Manager) hasPostgresRollbackMarker(ctx context.Context, activeVer string) bool {
	if m.Runner == nil || activeVer == "" {
		return false
	}
	tctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	out, _, err := m.Runner.RunDocker(
		tctx, nil,
		"run", "--rm",
		"--memory=128m",
		"--pids-limit=64",
		"--network", "none",
		"--read-only",
		"--user", "999:999",
		"-v", "oscar_postgres_data:/var/lib/postgresql:ro",
		"--entrypoint", "find",
		"oscar-postgis:"+activeVer,
		"/var/lib/postgresql", "-maxdepth", "1", "-name", ".oscar-rollback-*",
	)
	if err != nil {
		return false
	}
	return strings.TrimSpace(out) != ""
}

func collectProtectedPaths(activeDir, priorDir string) []string {
	var paths []string
	addPath := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if abs, err := filepath.Abs(p); err == nil {
			p = abs
		}
		if real, err := filepath.EvalSymlinks(p); err == nil {
			p = real
		}
		paths = append(paths, filepath.Clean(p))
	}
	addPath(activeDir)
	addPath(priorDir)
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(activeDir, ".env")); err == nil {
		for _, k := range []string{"OSCAR_ARCHIVE_DIR", "OSCAR_BACKUP_DIR", "OSCAR_WAL_ARCHIVE_DIR"} {
			if v := strings.TrimSpace(ef.Get(k, "")); v != "" {
				if !filepath.IsAbs(v) {
					v = filepath.Join(activeDir, v)
				}
				addPath(v)
			}
		}
	}
	return paths
}

var (
	academyExecStartRe = regexp.MustCompile(`(?m)^\s*ExecStart=.*?"([^"]+)[/\\]oscar-academy-agent\.py"|^\s*ExecStart=.*?\s([^\s"]+)[/\\]oscar-academy-agent\.py`)
	academyEnvFileRe   = regexp.MustCompile(`(?m)^\s*EnvironmentFile=-?([^\s#]+)`)
)

// collectAcademyProtected inspects the systemd unit oscar-academy-agent.service
// (when present) and academy.env so post-upgrade pruning never deletes the
// release directory or Docker image tag actively powering OSCAR Academy.
func collectAcademyProtected(activeDir string) ([]string, []string) {
	var dirs []string
	var vers []string
	addDir := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if abs, err := filepath.Abs(p); err == nil {
			p = abs
		}
		if real, err := filepath.EvalSymlinks(p); err == nil {
			p = real
		}
		dirs = append(dirs, filepath.Clean(p))
	}

	unitPath := strings.TrimSpace(os.Getenv("OSCAR_ACADEMY_SYSTEMD_UNIT"))
	if unitPath == "" {
		unitPath = "/etc/systemd/system/oscar-academy-agent.service"
	}
	var envFiles []string
	if raw, err := os.ReadFile(unitPath); err == nil {
		txt := string(raw)
		if m := academyExecStartRe.FindStringSubmatch(txt); len(m) >= 3 {
			dir := strings.TrimSpace(m[1])
			if dir == "" {
				dir = strings.TrimSpace(m[2])
			}
			addDir(dir)
		}
		if m := academyEnvFileRe.FindStringSubmatch(txt); len(m) >= 2 {
			envFiles = append(envFiles, strings.TrimSpace(m[1]))
		}
	}

	if explicit := strings.TrimSpace(os.Getenv("OSCAR_ACADEMY_DIR")); explicit != "" {
		envFiles = append(envFiles, filepath.Join(explicit, "academy.env"))
	}
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(activeDir, ".env")); err == nil {
		if arch := strings.TrimSpace(ef.Get("OSCAR_ARCHIVE_DIR", "")); arch != "" {
			if !filepath.IsAbs(arch) {
				arch = filepath.Join(activeDir, arch)
			}
			envFiles = append(envFiles, filepath.Join(filepath.Dir(filepath.Clean(arch)), "academy", "academy.env"))
		}
	}
	envFiles = append(envFiles, filepath.Join(filepath.Dir(filepath.Clean(activeDir)), "oscar-storage", "academy", "academy.env"))

	seenEnv := map[string]bool{}
	for _, cf := range envFiles {
		cf = filepath.Clean(cf)
		if cf == "" || seenEnv[cf] {
			continue
		}
		seenEnv[cf] = true
		if fi, err := os.Lstat(cf); err != nil || !fi.Mode().IsRegular() {
			continue
		}
		if aef, err := oscarRt.LoadEnvFile(cf); err == nil {
			if v := strings.TrimSpace(aef.Get("OSCAR_VERSION", "")); v != "" {
				vers = append(vers, v)
			}
		}
	}
	return dirs, vers
}

func isPathProtected(cand string, protected []string) bool {
	c := filepath.Clean(cand)
	if abs, err := filepath.Abs(c); err == nil {
		c = abs
	}
	cReal := ""
	if real, err := filepath.EvalSymlinks(c); err == nil {
		cReal = filepath.Clean(real)
	}
	if protectedDirLeaves[strings.ToLower(filepath.Base(c))] {
		return true
	}
	if _, err := os.Lstat(filepath.Join(c, ".oscar-storage-root")); err == nil {
		return true
	}
	for _, p := range protected {
		if pathOverlap(c, p) || (cReal != "" && pathOverlap(cReal, p)) {
			return true
		}
	}
	return false
}

func pathOverlap(a, b string) bool {
	as := strings.TrimRight(filepath.ToSlash(filepath.Clean(a)), "/")
	bs := strings.TrimRight(filepath.ToSlash(filepath.Clean(b)), "/")
	if runtime.GOOS == "windows" {
		as = strings.ToLower(as)
		bs = strings.ToLower(bs)
	}
	if as == bs {
		return true
	}
	return strings.HasPrefix(as, bs+"/") || strings.HasPrefix(bs, as+"/")
}

func prunePriorReleaseDirs(activeDir, priorDir string, keepPrior int, protected []string, logf func(string, ...any)) ([]string, map[string]bool) {
	activeClean, _ := filepath.Abs(activeDir)
	if r, err := filepath.EvalSymlinks(activeClean); err == nil {
		activeClean = r
	}
	priorClean := ""
	if priorDir != "" {
		priorClean, _ = filepath.Abs(priorDir)
		if r, err := filepath.EvalSymlinks(priorClean); err == nil {
			priorClean = r
		}
	}

	type releaseCandidate struct {
		innerDir  string
		outerDir  string // non-empty for nested <grand>/<ver>/oscar-<ver>
		ver       string
		isPrior   bool
		mtimeNano int64
	}

	var candidates []releaseCandidate
	seenInner := map[string]bool{activeClean: true}

	parent := filepath.Dir(activeClean)
	grand := filepath.Dir(parent)
	isNested := nestedVersionDirRe.MatchString(filepath.Base(parent))

	// Scan flat siblings in parent
	if entries, err := os.ReadDir(parent); err == nil {
		for _, e := range entries {
			if !e.IsDir() {
				continue
			}
			m := releaseDirNameRe.FindStringSubmatch(e.Name())
			if len(m) < 2 {
				continue
			}
			full := filepath.Join(parent, e.Name())
			fi, lerr := os.Lstat(full)
			if lerr != nil || fi.Mode()&os.ModeSymlink != 0 || seenInner[full] {
				continue
			}
			seenInner[full] = true
			candidates = append(candidates, releaseCandidate{
				innerDir:  full,
				ver:       m[1],
				isPrior:   priorClean != "" && pathOverlap(full, priorClean),
				mtimeNano: fi.ModTime().UnixNano(),
			})
		}
	}

	// Scan nested siblings in grand (<grand>/<ver>/oscar-<ver>)
	if isNested && grand != parent {
		if entries, err := os.ReadDir(grand); err == nil {
			for _, e := range entries {
				if !e.IsDir() || !nestedVersionDirRe.MatchString(e.Name()) {
					continue
				}
				outer := filepath.Join(grand, e.Name())
				ofi, olerr := os.Lstat(outer)
				if olerr != nil || ofi.Mode()&os.ModeSymlink != 0 {
					continue
				}
				subEntries, serr := os.ReadDir(outer)
				if serr != nil {
					continue
				}
				for _, se := range subEntries {
					if !se.IsDir() {
						continue
					}
					m := releaseDirNameRe.FindStringSubmatch(se.Name())
					if len(m) < 2 {
						continue
					}
					inner := filepath.Join(outer, se.Name())
					ifi, ilerr := os.Lstat(inner)
					if ilerr != nil || ifi.Mode()&os.ModeSymlink != 0 || seenInner[inner] {
						continue
					}
					seenInner[inner] = true
					candidates = append(candidates, releaseCandidate{
						innerDir:  inner,
						outerDir:  outer,
						ver:       m[1],
						isPrior:   priorClean != "" && pathOverlap(inner, priorClean),
						mtimeNano: ifi.ModTime().UnixNano(),
					})
				}
			}
		}
	}

	// Sort: immediate priorDir first, then newest SemVer, then newest mtime
	sort.Slice(candidates, func(i, j int) bool {
		if candidates[i].isPrior != candidates[j].isPrior {
			return candidates[i].isPrior
		}
		if c := CompareSemver(candidates[i].ver, candidates[j].ver); c != 0 {
			return c > 0
		}
		return candidates[i].mtimeNano > candidates[j].mtimeNano
	})

	retainedDirs := []string{activeClean}
	retainedVers := map[string]bool{}
	kept := 0
	for _, cand := range candidates {
		if kept < keepPrior {
			kept++
			retainedDirs = append(retainedDirs, cand.innerDir)
			retainedVers[cand.ver] = true
			continue
		}
		if isPathProtected(cand.innerDir, protected) {
			retainedDirs = append(retainedDirs, cand.innerDir)
			retainedVers[cand.ver] = true
			continue
		}
		if err := os.RemoveAll(cand.innerDir); err != nil {
			logf("WARNING: could not prune old release dir %s: %v", cand.innerDir, err)
			continue
		}
		logf("Pruned superseded release directory: %s", cand.innerDir)
		// In nested layout, remove outer <ver> dir ONLY if empty and unprotected
		if cand.outerDir != "" && !isPathProtected(cand.outerDir, protected) {
			if rem, rerr := os.ReadDir(cand.outerDir); rerr == nil && len(rem) == 0 {
				_ = os.Remove(cand.outerDir)
			}
		}
	}
	return retainedDirs, retainedVers
}

func (m *Manager) pruneUnusedDockerArtifacts(ctx context.Context, retainedDirs []string, retainedVers map[string]bool, keepPrior int, logf func(string, ...any)) {
	protectedRefs := map[string]bool{}

	// 1. Protect all images referenced by any container (`docker ps -a`)
	if out, _, err := m.Runner.RunDocker(ctx, nil, "ps", "-a", "--format", "{{.Image}}"); err == nil {
		for _, ln := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
			if ref := strings.TrimSpace(ln); ref != "" {
				protectedRefs[ref] = true
			}
		}
	}

	// 2. Protect images declared in retained release directories' compose.yaml
	for _, rd := range retainedDirs {
		cf := filepath.Join(rd, "compose.yaml")
		ef := filepath.Join(rd, ".env")
		if _, err := os.Lstat(cf); err != nil {
			continue
		}
		args := []string{"compose", "--project-name", "oscar", "--project-directory", rd, "--file", cf}
		if _, err := os.Lstat(ef); err == nil {
			args = append(args, "--env-file", ef)
		}
		args = append(args, "config", "--images")
		if out, _, err := m.Runner.RunDocker(ctx, nil, args...); err == nil {
			for _, ln := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
				if ref := strings.TrimSpace(ln); ref != "" {
					protectedRefs[ref] = true
				}
			}
		}
	}

	// 3. List images and prune unreferenced old OSCAR semver tags (NEVER oscar:baseline-* or 3rd-party!)
	if out, _, err := m.Runner.RunDocker(ctx, nil, "image", "ls", "--format", "{{.Repository}}:{{.Tag}}"); err == nil {
		// Single-dir fallback: if retainedVers has fewer than keepPrior+1 versions, also protect top semver tags from docker image ls
		var semverTags []string
		var allRefs []string
		for _, ln := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
			ref := strings.TrimSpace(ln)
			if ref == "" || strings.HasSuffix(ref, ":<none>") {
				continue
			}
			allRefs = append(allRefs, ref)
			repo, tag, ok := strings.Cut(ref, ":")
			if ok && oscarImageRepos[repo] && ValidateSemVer(tag) {
				semverTags = append(semverTags, tag)
			}
		}
		sort.Slice(semverTags, func(i, j int) bool { return CompareSemver(semverTags[i], semverTags[j]) > 0 })
		for _, t := range semverTags {
			if len(retainedVers) >= keepPrior+1 {
				break
			}
			retainedVers[t] = true
		}

		for _, ref := range allRefs {
			if protectedRefs[ref] {
				continue
			}
			repo, tag, ok := strings.Cut(ref, ":")
			if !ok {
				continue
			}
			if strings.HasPrefix(tag, "baseline-") {
				continue
			}
			if oscarImageRepos[repo] && ValidateSemVer(tag) && !retainedVers[tag] {
				if _, _, rerr := m.Runner.RunDocker(ctx, nil, "image", "rm", ref); rerr == nil {
					logf("Pruned unreferenced OSCAR image: %s", ref)
				}
				continue
			}
			if oscarBaseImageRepos[repo] {
				_, _, _ = m.Runner.RunDocker(ctx, nil, "image", "rm", ref)
			}
		}
	}

	// 4. Dangling images & BuildKit cache pruning
	_, _, _ = m.Runner.RunDocker(ctx, nil, "image", "prune", "--force", "--filter", "dangling=true")
	_, _, _ = m.Runner.RunDocker(ctx, nil, "builder", "prune", "--force", "--filter", "until=24h")
	keepStorage := strings.TrimSpace(os.Getenv("OSCAR_BUILD_CACHE_KEEP_STORAGE"))
	if keepStorage == "" {
		keepStorage = "4GB"
	}
	if _, _, err := m.Runner.RunDocker(ctx, nil, "builder", "prune", "--force", "--reserved-space", keepStorage); err != nil {
		_, _, _ = m.Runner.RunDocker(ctx, nil, "builder", "prune", "--force", "--keep-storage", keepStorage)
	}

	// 5. Sweep orphan unattached oscar_usb_*stage_* / pgverify / rscratch volumes older than maxAge
	maxAgeSec := 86400
	if raw := strings.TrimSpace(os.Getenv("OSCAR_ORPHAN_STAGE_MAX_AGE_SECONDS")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n >= 0 {
			maxAgeSec = n
		}
	}
	if volOut, _, err := m.Runner.RunDocker(ctx, nil, "volume", "ls", "--filter", "dangling=true", "--format", "{{.Name}}"); err == nil {
		for _, ln := range strings.Split(strings.ReplaceAll(volOut, "\r\n", "\n"), "\n") {
			vname := strings.TrimSpace(ln)
			if !orphanStageVolNameRe.MatchString(vname) {
				continue
			}
			createdOut, _, ierr := m.Runner.RunDocker(ctx, nil, "volume", "inspect", "--format", "{{.CreatedAt}}", vname)
			if ierr != nil {
				continue
			}
			createdStr := strings.TrimSpace(createdOut)
			if ts, perr := time.Parse(time.RFC3339, createdStr); perr == nil {
				if time.Since(ts).Seconds() < float64(maxAgeSec) {
					continue
				}
			}
			if attachedOut, _, aerr := m.Runner.RunDocker(ctx, nil, "ps", "-a", "--quiet", "--filter", "volume="+vname); aerr == nil && strings.TrimSpace(attachedOut) != "" {
				continue
			}
			_, _, _ = m.Runner.RunDocker(ctx, nil, "volume", "rm", vname)
		}
	}
}
