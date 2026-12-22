package lifecycle

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

var siteRefLangRe = regexp.MustCompile(`^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$`)

// SiteReferenceOptions configures `oscar-ctl site-reference`.
type SiteReferenceOptions struct {
	Format     string // "html" | "json" (default "html")
	Lang       string // e.g. "en", "es", "fr", "el", "zh" (default "en")
	OutputPath string // file or directory path; default outside ReleaseDir
}

// SiteReferenceResult describes the generated zero-secret Site Architecture & Network Reference.
type SiteReferenceResult struct {
	OutputPath string `json:"outputPath"`
	Format     string `json:"format"`
	Lang       string `json:"lang"`
	Bytes      int    `json:"bytes"`
}

// ExportSiteReference invokes Java SiteReferenceCli inside a network-isolated, read-only
// oscar:<version> container, matching oscar-setup.sh:1816-1900 and oscar-setup.ps1:2045-2150.
func (m *Manager) ExportSiteReference(ctx context.Context, opts SiteReferenceOptions) (*SiteReferenceResult, error) {
	if err := m.AssertSupportedHost(); err != nil {
		return nil, err
	}
	fmtStr := strings.ToLower(strings.TrimSpace(opts.Format))
	if fmtStr == "" {
		fmtStr = "html"
	}
	if fmtStr != "html" && fmtStr != "json" {
		return nil, errors.New("--format must be html or json")
	}
	lang := strings.TrimSpace(opts.Lang)
	if lang == "" {
		lang = "en"
	}
	if !siteRefLangRe.MatchString(lang) {
		return nil, fmt.Errorf("invalid --lang code: %s", lang)
	}

	if err := m.AssertDeploymentPathsSafe(); err != nil {
		return nil, err
	}
	if !m.IsConfigured() {
		return nil, errors.New("run init before exporting the Site Architecture & Network Reference")
	}
	if m.Runner == nil {
		return nil, errors.New("docker runner is not initialized")
	}

	imageRef := m.oscarImageRef()
	if _, _, err := m.Runner.RunDocker(ctx, nil, "image", "inspect", imageRef); err != nil {
		return nil, fmt.Errorf("required OSCAR image is not available locally: %s", imageRef)
	}

	ver := ""
	if ef, err := runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env")); err == nil {
		ver = strings.TrimSpace(ef.Get("OSCAR_VERSION", ""))
	}

	tsCompact := m.now().Format("20060102T150405Z")
	defaultName := fmt.Sprintf("oscar-site-reference-%s-%s.%s", lang, tsCompact, fmtStr)
	targetPath, err := m.resolveSiteReferenceOutputPath(opts.OutputPath, defaultName)
	if err != nil {
		return nil, err
	}

	dir := m.Runner.ReleaseDir
	dockerArgs := []string{
		"run", "--rm",
		"--network", "none",
		"--read-only",
		"--cap-drop", "ALL",
		"--security-opt", "no-new-privileges",
		"--tmpfs", "/tmp:rw,noexec,nosuid,nodev",
		"--workdir", "/tmp",
		"--entrypoint", "java",
		"--volume", "oscar_oscar_state:/var/lib/oscar:ro",
	}
	cliArgs := []string{
		"-Xms32m", "-Xmx256m", "-Djava.io.tmpdir=/tmp",
		"-cp", "/opt/oscar/lib/*",
		"com.botts.impl.service.oscar.admin.siteref.SiteReferenceCli",
		"--config", "/var/lib/oscar/config.json",
		"--format", fmtStr,
		"--lang", lang,
	}
	if ver != "" {
		cliArgs = append(cliArgs, "--version", ver)
	}

	hhDir := filepath.Join(dir, "host-health")
	if fi, err := os.Lstat(hhDir); err == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0 && runtime.CheckPathIsSafeDir(hhDir) == nil {
		dockerArgs = append(dockerArgs, "--volume", hhDir+":/run/oscar-host-health:ro")
		cliArgs = append(cliArgs, "--host-health", "/run/oscar-host-health/status.json")
	}
	upsDir := filepath.Join(dir, "ups")
	if fi, err := os.Lstat(upsDir); err == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0 && runtime.CheckPathIsSafeDir(upsDir) == nil {
		dockerArgs = append(dockerArgs, "--volume", upsDir+":/run/oscar-ups:ro")
		cliArgs = append(cliArgs, "--ups-status", "/run/oscar-ups/status.json")
	}
	certPath := filepath.Join(dir, "tls", "server.crt")
	if fi, err := os.Lstat(certPath); err == nil && fi.Mode().IsRegular() && runtime.CheckPathIsSafeFile(certPath) == nil {
		dockerArgs = append(dockerArgs, "--volume", certPath+":/tls/server.crt:ro")
		cliArgs = append(cliArgs, "--tls-cert", "/tls/server.crt")
	}

	dockerArgs = append(dockerArgs, imageRef)
	dockerArgs = append(dockerArgs, cliArgs...)

	stdout, stderr, err := m.Runner.RunDocker(ctx, nil, dockerArgs...)
	if err != nil {
		detail := strings.TrimSpace(stderr)
		if detail != "" {
			return nil, fmt.Errorf("zero-secret Site Architecture & Network Reference generation failed: %s", detail)
		}
		return nil, fmt.Errorf("zero-secret Site Architecture & Network Reference generation failed: %w", err)
	}
	if len(strings.TrimSpace(stdout)) == 0 {
		return nil, errors.New("Site Architecture & Network Reference output was empty")
	}
	if err := runtime.AtomicWriteFile(targetPath, []byte(stdout), 0o644); err != nil {
		return nil, err
	}
	return &SiteReferenceResult{
		OutputPath: targetPath,
		Format:     fmtStr,
		Lang:       lang,
		Bytes:      len(stdout),
	}, nil
}

func (m *Manager) resolveSiteReferenceOutputPath(requested, defaultName string) (string, error) {
	relDir := filepath.Clean(m.Runner.ReleaseDir)
	var targetPath string
	req := strings.TrimSpace(requested)
	if req == "" {
		parent := filepath.Dir(relDir)
		if parent == "" || parent == relDir {
			parent = os.TempDir()
		}
		targetPath = filepath.Join(parent, defaultName)
	} else if fi, err := os.Stat(req); err == nil && fi.IsDir() {
		targetPath = filepath.Join(req, defaultName)
	} else {
		targetPath = req
	}

	parent := filepath.Dir(targetPath)
	if err := runtime.CheckPathIsSafeDir(parent); err != nil {
		return "", fmt.Errorf("site reference output directory is unsafe: %w", err)
	}
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return "", err
	}
	physParent, err := runtime.ResolvePhysicalReleaseDir(parent)
	if err != nil {
		return "", err
	}
	targetPath = filepath.Join(physParent, filepath.Base(targetPath))
	if err := runtime.CheckPathIsSafeFile(targetPath); err != nil {
		return "", fmt.Errorf("site reference output path must not be a symlink: %w", err)
	}

	// Offline bundle guard: refuse writing inside ReleaseDir when SHA256SUMS is present.
	if _, err := os.Lstat(filepath.Join(relDir, "SHA256SUMS")); err == nil {
		physRel, rerr := runtime.ResolvePhysicalReleaseDir(relDir)
		if rerr != nil {
			physRel = relDir
		}
		if rel, rerr := filepath.Rel(physRel, targetPath); rerr == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			return "", errors.New("choose an --output path outside the offline bundle directory so SHA256SUMS verification remains intact")
		}
	}
	return targetPath, nil
}
