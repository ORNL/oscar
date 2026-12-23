package imager

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
)

// LocalInstallSpec configures installing or upgrading OSCAR directly on this computer.
type LocalInstallSpec struct {
	ArchivePath        string `json:"archivePath"`
	InstallDir         string `json:"installDir"`
	Hostname           string `json:"hostname"`
	HTTPSPort          int    `json:"httpsPort"`
	Runtime            string `json:"runtime"` // auto | docker | wsl-native | docker-desktop | lima
	BackupMode         string `json:"backupMode,omitempty"`
	BackupDir          string `json:"backupDir,omitempty"`
	FederationHubURL   string `json:"federationHubUrl,omitempty"`
	Language           string `json:"language,omitempty"`
	Timezone           string `json:"timezone,omitempty"`
	OscarAdminPassword string `json:"-"`
	OscarAdminPWHash   string `json:"oscarAdminPasswordHash,omitempty"`
	IsUpgrade          bool   `json:"isUpgrade,omitempty"`
	SkipStart          bool   `json:"skipStart,omitempty"`
	InstallDaemon      bool   `json:"installDaemon,omitempty"`
	DaemonOwnerUser    string `json:"daemonOwnerUser,omitempty"`
}

// MacOSDaemonSpec configures elevated macOS LaunchDaemon installation for an already-staged release.
type MacOSDaemonSpec struct {
	ReleaseDir  string `json:"releaseDir"`
	OwnerUser   string `json:"ownerUser"`
	HardenPower bool   `json:"hardenPower"`
}

// LocalInstallStatus describes an existing OSCAR installation on this host (if any).
type LocalInstallStatus struct {
	Installed        bool   `json:"installed"`
	InstallDir       string `json:"installDir"`
	InstalledVersion string `json:"installedVersion,omitempty"`
	Hostname         string `json:"hostname,omitempty"`
	HTTPSPort        string `json:"httpsPort,omitempty"`
	Runtime          string `json:"runtime,omitempty"`
	UpgradeEligible  bool   `json:"upgradeEligible"`
	Message          string `json:"message,omitempty"`
}

// LocalInstallResult summarizes a completed local host install or upgrade.
type LocalInstallResult struct {
	ReleaseDir       string `json:"releaseDir"`
	OscarURL         string `json:"oscarUrl"`
	WasUpgrade       bool   `json:"wasUpgrade"`
	OneSheetPDFPath  string `json:"oneSheetPdfPath,omitempty"`
	HandoverHTMLPath string `json:"handoverHtmlPath,omitempty"`
}

// DefaultLocalInstallDir returns the platform-standard OSCAR installation directory.
func DefaultLocalInstallDir() string {
	switch runtime.GOOS {
	case "windows":
		return `C:\OSCAR`
	case "darwin":
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return filepath.Join(home, "OSCAR")
		}
		return "/Users/Shared/OSCAR"
	default:
		return "/srv/oscar"
	}
}

// DetectLocalInstallation inspects candidateDir for an existing OSCAR 4.0.0+ deployment.
// Candidate oscar-* subdirectories containing .env are ranked by parsed numeric semver descending
// (e.g. 4.5.23 > 4.5.9). On macOS, when no host-side .env is found, it also performs a bounded
// best-effort check of a running oscar-linux Lima VM.
func DetectLocalInstallation(candidateDir string) LocalInstallStatus {
	if strings.TrimSpace(candidateDir) == "" {
		candidateDir = DefaultLocalInstallDir()
	}
	st := LocalInstallStatus{InstallDir: candidateDir}

	// Direct release directory (.env directly inside candidateDir) takes highest priority.
	if direct, ok := loadLocalStatusFromEnvFile(filepath.Join(candidateDir, ".env"), ""); ok {
		return direct
	}

	type detectedCandidate struct {
		status LocalInstallStatus
		ver    parsedSemver
		name   string
	}
	var candidates []detectedCandidate
	if entries, err := os.ReadDir(candidateDir); err == nil {
		for _, e := range entries {
			if !e.IsDir() || !strings.HasPrefix(strings.ToLower(e.Name()), "oscar-") {
				continue
			}
			ep := filepath.Join(candidateDir, e.Name(), ".env")
			if cand, ok := loadLocalStatusFromEnvFile(ep, ""); ok {
				candidates = append(candidates, detectedCandidate{
					status: cand,
					ver:    parseNumericSemver(cand.InstalledVersion),
					name:   e.Name(),
				})
			}
		}
	}
	if len(candidates) > 0 {
		sort.SliceStable(candidates, func(i, j int) bool {
			if cmp := compareSemver(candidates[i].ver, candidates[j].ver); cmp != 0 {
				return cmp > 0
			}
			return candidates[i].name > candidates[j].name
		})
		return candidates[0].status
	}

	if runtime.GOOS == "darwin" {
		if limaSt, ok := detectMacOSLimaInstallation(); ok {
			return limaSt
		}
	}
	return st
}

func loadLocalStatusFromEnvFile(envPath, runtimeOverride string) (LocalInstallStatus, bool) {
	data, err := os.ReadFile(envPath)
	if err != nil {
		return LocalInstallStatus{}, false
	}
	relDir := filepath.Dir(envPath)
	st, ok := buildLocalStatusFromEnv(relDir, string(data), runtimeOverride)
	if !ok {
		return LocalInstallStatus{}, false
	}
	// For 4.x host deployments, require an initialized credential/TLS artifact matching
	// oscar-setup.sh base_configured() so a partial failed `init` (.env + empty secrets/)
	// never traps retry attempts in `upgrade` mode. Pre-4.0 fail-safe detection stays intact.
	if st.UpgradeEligible && !hasInitializedArtifacts(relDir) {
		return LocalInstallStatus{}, false
	}
	return st, true
}

func hasInitializedArtifacts(relDir string) bool {
	for _, rel := range []string{
		filepath.Join("tls", "server.crt"),
		filepath.Join("secrets", "oscar-db-password.txt"),
	} {
		p := filepath.Join(relDir, rel)
		fi, err := os.Lstat(p)
		if err == nil && fi.Mode()&os.ModeSymlink == 0 && fi.Mode().IsRegular() && fi.Size() > 0 {
			return true
		}
	}
	return false
}

func buildLocalStatusFromEnv(installDir, envText, runtimeOverride string) (LocalInstallStatus, bool) {
	kv := parseSimpleEnv(envText)
	ver := kv["OSCAR_VERSION"]
	if ver == "" {
		return LocalInstallStatus{}, false
	}
	rt := runtimeOverride
	if rt == "" {
		rt = kv["OSCAR_WINDOWS_RUNTIME"]
	}
	if rt == "" {
		switch runtime.GOOS {
		case "darwin":
			rt = "lima"
		case "windows":
			rt = "wsl-native"
		default:
			rt = "docker"
		}
	}
	eligible := isVersionAtLeast4(ver)
	msg := fmt.Sprintf("Existing OSCAR %s deployment found at %s. Upgrading preserves .env, secrets, TLS certificates, database, and Parquet archives.", ver, installDir)
	if !eligible {
		msg = fmt.Sprintf("Existing OSCAR %s deployment at %s is pre-4.0.0 and cannot be upgraded in place (requires OSCAR 4.0.0+).", ver, installDir)
	}
	return LocalInstallStatus{
		Installed:        true,
		InstallDir:       installDir,
		InstalledVersion: ver,
		Hostname:         kv["OSCAR_HOSTNAME"],
		HTTPSPort:        kv["OSCAR_HTTPS_PORT"],
		Runtime:          rt,
		UpgradeEligible:  eligible,
		Message:          msg,
	}, true
}

func resolveMacOSLimactl() (string, error) {
	if p, err := exec.LookPath("limactl"); err == nil && p != "" {
		return p, nil
	}
	for _, cand := range []string{"/opt/homebrew/bin/limactl", "/usr/local/bin/limactl"} {
		if fi, err := os.Stat(cand); err == nil && !fi.IsDir() && fi.Mode().Perm()&0o111 != 0 {
			return cand, nil
		}
	}
	return "", errors.New("limactl not found in PATH, /opt/homebrew/bin, or /usr/local/bin")
}

func darwinAugmentedEnv(extra ...string) []string {
	env := os.Environ()
	out := make([]string, 0, len(env)+len(extra)+1)
	hasPath := false
	for _, kv := range env {
		if strings.HasPrefix(kv, "PATH=") {
			hasPath = true
			cur := strings.TrimPrefix(kv, "PATH=")
			for _, dir := range []string{"/usr/local/bin", "/opt/homebrew/bin"} {
				if !strings.Contains(":"+cur+":", ":"+dir+":") {
					if cur == "" {
						cur = dir
					} else {
						cur = dir + ":" + cur
					}
				}
			}
			out = append(out, "PATH="+cur)
			continue
		}
		out = append(out, kv)
	}
	if !hasPath {
		out = append(out, "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
	}
	out = append(out, extra...)
	return out
}

func detectMacOSLimaInstallation() (LocalInstallStatus, bool) {
	limactl, err := resolveMacOSLimactl()
	if err != nil {
		return LocalInstallStatus{}, false
	}
	vmName := strings.TrimSpace(os.Getenv("OSCAR_MACOS_VM_NAME"))
	if vmName == "" {
		vmName = "oscar-linux"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	// Check whether the VM exists and is currently Running (never wake/start a stopped VM during passive detection).
	listCmd := exec.CommandContext(ctx, limactl, "list", "--format", "{{.Name}}|{{.Status}}")
	listCmd.Env = darwinAugmentedEnv()
	listCmd.Stdin = nil
	listOut, err := listCmd.Output()
	if err != nil {
		return LocalInstallStatus{}, false
	}
	running := false
	for _, ln := range strings.Split(string(listOut), "\n") {
		parts := strings.SplitN(strings.TrimSpace(ln), "|", 2)
		if len(parts) == 2 && parts[0] == vmName && strings.EqualFold(strings.TrimSpace(parts[1]), "Running") {
			running = true
			break
		}
	}
	if !running {
		return LocalInstallStatus{}, false
	}

	probeScript := `rel=$(cat /srv/oscar/.active-release 2>/dev/null || true)
if [ -n "$rel" ] && [ -f "$rel/.env" ]; then
  printf '__OSCAR_DIR__=%s\n' "$rel"
  cat "$rel/.env"
else
  for d in /srv/oscar/oscar-*; do
    if [ -f "$d/.env" ]; then
      printf '__OSCAR_DIR__=%s\n' "$d"
      cat "$d/.env"
      printf '\n__OSCAR_NEXT__\n'
    fi
  done
fi`
	shCmd := exec.CommandContext(ctx, limactl, "shell", "--workdir", "/", vmName, "--", "sudo", "sh", "-c", probeScript)
	shCmd.Env = darwinAugmentedEnv()
	shCmd.Stdin = nil
	out, err := shCmd.Output()
	if err != nil {
		return LocalInstallStatus{}, false
	}
	return parseLimaProbeOutput(string(out))
}

func parseLimaProbeOutput(raw string) (LocalInstallStatus, bool) {
	type cand struct {
		status LocalInstallStatus
		ver    parsedSemver
	}
	var cands []cand
	for _, block := range strings.Split(raw, "__OSCAR_NEXT__") {
		block = strings.TrimSpace(block)
		if block == "" {
			continue
		}
		dir := "/srv/oscar"
		var envLines []string
		for _, ln := range strings.Split(block, "\n") {
			trimmed := strings.TrimSpace(strings.TrimSuffix(ln, "\r"))
			if after, ok := strings.CutPrefix(trimmed, "__OSCAR_DIR__="); ok {
				if strings.TrimSpace(after) != "" {
					dir = strings.TrimSpace(after)
				}
				continue
			}
			envLines = append(envLines, ln)
		}
		if st, ok := buildLocalStatusFromEnv(dir, strings.Join(envLines, "\n"), "lima"); ok {
			cands = append(cands, cand{status: st, ver: parseNumericSemver(st.InstalledVersion)})
		}
	}
	if len(cands) == 0 {
		return LocalInstallStatus{}, false
	}
	sort.SliceStable(cands, func(i, j int) bool {
		return compareSemver(cands[i].ver, cands[j].ver) > 0
	})
	return cands[0].status, true
}

type parsedSemver struct {
	valid bool
	major int
	minor int
	patch int
	pre   string
}

func parseNumericSemver(raw string) parsedSemver {
	s := strings.TrimPrefix(strings.TrimSpace(raw), "v")
	if s == "" {
		return parsedSemver{}
	}
	core, pre, _ := strings.Cut(s, "-")
	core, _, _ = strings.Cut(core, "+")
	parts := strings.Split(core, ".")
	if len(parts) == 0 {
		return parsedSemver{}
	}
	nums := [3]int{}
	for i := 0; i < len(parts) && i < 3; i++ {
		n, err := strconv.Atoi(parts[i])
		if err != nil || n < 0 {
			return parsedSemver{}
		}
		nums[i] = n
	}
	return parsedSemver{valid: true, major: nums[0], minor: nums[1], patch: nums[2], pre: pre}
}

func compareSemver(a, b parsedSemver) int {
	if a.valid != b.valid {
		if a.valid {
			return 1
		}
		return -1
	}
	if a.major != b.major {
		if a.major > b.major {
			return 1
		}
		return -1
	}
	if a.minor != b.minor {
		if a.minor > b.minor {
			return 1
		}
		return -1
	}
	if a.patch != b.patch {
		if a.patch > b.patch {
			return 1
		}
		return -1
	}
	// Stable release (empty pre-release) outranks pre-release of the same major.minor.patch.
	if a.pre == b.pre {
		return 0
	}
	if a.pre == "" {
		return 1
	}
	if b.pre == "" {
		return -1
	}
	if a.pre > b.pre {
		return 1
	}
	return -1
}

// ExecuteLocalInstall extracts a verified OSCAR release ZIP and runs fresh init or 4.0.0+ in-place upgrade
// on Ubuntu Linux, Windows 11 (wsl-native / Docker Desktop), or macOS (vz/Lima VM + LaunchDaemons).
func ExecuteLocalInstall(ctx context.Context, spec LocalInstallSpec, sink ProgressSink) (*LocalInstallResult, error) {
	if strings.TrimSpace(spec.ArchivePath) == "" {
		return nil, errors.New("OSCAR release archive path is required")
	}
	if fi, err := os.Stat(spec.ArchivePath); err != nil || !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("OSCAR archive not found: %s", spec.ArchivePath)
	}
	installDir := strings.TrimSpace(spec.InstallDir)
	if installDir == "" {
		installDir = DefaultLocalInstallDir()
	}
	hostname := strings.TrimSpace(spec.Hostname)
	if hostname == "" {
		hostname = "localhost"
	}
	port := spec.HTTPSPort
	if port <= 0 {
		port = 443
	}

	existing := DetectLocalInstallation(installDir)
	doUpgrade := spec.IsUpgrade || (existing.Installed && existing.UpgradeEligible)
	if existing.Installed && !existing.UpgradeEligible {
		return nil, fmt.Errorf("existing OSCAR %s deployment at %s is pre-4.0.0 and cannot be upgraded in place (requires 4.0.0+)", existing.InstalledVersion, existing.InstallDir)
	}

	emit(sink, ProgressEvent{
		PhaseIndex: 1, Phase: "extract", Percent: 52,
		Message: "Extracting verified OSCAR release archive safely...",
		LogLine: fmt.Sprintf("Extracting %s -> %s", filepath.Base(spec.ArchivePath), installDir),
	})
	relDir, err := bundle.ExtractZipSafe(spec.ArchivePath, installDir, bundle.ExtractOptions{})
	if err != nil {
		return nil, fmt.Errorf("safe extract OSCAR archive: %w", err)
	}

	// On Linux and Windows, upgrading into a new versioned release folder requires staging
	// existing .env, secrets/, and tls/ (0700/0600, zero symlinks) before running upgrade.
	// On macOS, oscar-macos-vm.sh preserves .env/secrets/tls inside the Lima VM automatically.
	if doUpgrade && existing.Installed && existing.InstallDir != "" && existing.InstallDir != relDir && runtime.GOOS != "darwin" {
		emit(sink, ProgressEvent{
			PhaseIndex: 1, Phase: "stage-upgrade", Percent: 62,
			Message: "Staging existing .env, secrets/, and tls/ into the new release directory...",
			LogLine: fmt.Sprintf("Staging upgrade credentials from %s -> %s", existing.InstallDir, relDir),
		})
		if err := stageUpgradeCredentials(existing.InstallDir, relDir); err != nil {
			return nil, fmt.Errorf("stage existing OSCAR credentials for upgrade: %w", err)
		}
	}

	// Seed pre-encoded PBKDF2 admin password on fresh install when provided.
	var darwinInitAdminPW string
	if !doUpgrade && (spec.OscarAdminPWHash != "" || spec.OscarAdminPassword != "") {
		pwLine := spec.OscarAdminPWHash
		if pwLine == "" {
			if err := crypto.ValidatePassword(spec.OscarAdminPassword, "OSCAR web admin password", 14); err != nil {
				return nil, err
			}
			pwLine, err = crypto.EncodeOscarAdminPBKDF2(spec.OscarAdminPassword)
			if err != nil {
				return nil, err
			}
		}
		if runtime.GOOS == "darwin" {
			// oscar-macos-vm.sh intentionally excludes host ./secrets from VM tar sync
			// and pipes OSCAR_SETUP_ADMIN_PASSWORD over stdin into the Lima VM during init.
			darwinInitAdminPW = pwLine
		} else {
			secDir := filepath.Join(relDir, "secrets")
			if err := os.MkdirAll(secDir, 0o700); err != nil {
				return nil, err
			}
			if err := writeFileAtomic(filepath.Join(secDir, "oscar-admin-password.txt"), []byte(pwLine+"\n"), 0o600); err != nil {
				return nil, err
			}
		}
	}

	action := "init"
	if doUpgrade {
		action = "upgrade"
	}
	emit(sink, ProgressEvent{
		PhaseIndex: 2, Phase: action, Percent: 72,
		Message: fmt.Sprintf("Running OSCAR local %s (%s)...", action, runtime.GOOS),
		LogLine: fmt.Sprintf("Executing %s in %s (hostname=%s port=%d)", action, relDir, hostname, port),
	})

	if err := invokeHostLifecycle(ctx, relDir, action, spec, hostname, port, darwinInitAdminPW, sink); err != nil {
		return nil, err
	}

	url := fmt.Sprintf("https://%s/", hostname)
	if port != 443 {
		url = fmt.Sprintf("https://%s:%d/", hostname, port)
	}
	emit(sink, ProgressEvent{
		PhaseIndex: 3, Phase: "done", Percent: 100,
		Message: "OSCAR is installed and ready.",
		LogLine: "SUCCESS: OSCAR ready at " + url,
	})
	return &LocalInstallResult{
		ReleaseDir: relDir,
		OscarURL:   url,
		WasUpgrade: doUpgrade,
	}, nil
}

func invokeHostLifecycle(ctx context.Context, relDir, action string, spec LocalInstallSpec, hostname string, port int, darwinInitAdminPW string, sink ProgressSink) error {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "windows":
		setupPs1 := filepath.Join(relDir, "oscar-setup.ps1")
		args := []string{"-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", setupPs1, action}
		if action == "init" {
			args = append(args, "-Hostname", hostname, "-Port", fmt.Sprintf("%d", port), "-NonInteractive")
			if spec.Runtime == "wsl-native" || spec.Runtime == "docker-desktop" {
				args = append(args, "-Runtime", spec.Runtime)
			}
			if spec.BackupMode == "single" && spec.BackupDir != "" {
				args = append(args, "-BackupMode", "single", "-BackupDir", spec.BackupDir)
			}
			if spec.SkipStart {
				args = append(args, "-SkipStart")
			}
		}
		cmd = exec.CommandContext(ctx, "powershell.exe", args...)
	case "darwin":
		oscarSh := filepath.Join(relDir, "oscar.sh")
		if action == "init" {
			// Provision headless vz/Lima VM first if needed
			provArgs := []string{oscarSh, "macos", "provision"}
			if port != 443 {
				provArgs = append(provArgs, "--port", fmt.Sprintf("%d", port))
			}
			prov := exec.CommandContext(ctx, "bash", provArgs...)
			prov.Dir = relDir
			prov.Env = darwinAugmentedEnv()
			prov.Stdin = nil
			if out, err := prov.CombinedOutput(); err != nil {
				return fmt.Errorf("macOS Lima VM provision failed: %v: %s", err, strings.TrimSpace(string(out)))
			}
		}
		args := []string{oscarSh, action}
		if action == "init" {
			args = append(args, "--hostname", hostname, "--port", fmt.Sprintf("%d", port), "--non-interactive")
			if spec.Timezone != "" {
				args = append(args, "--timezone", spec.Timezone)
			}
			if spec.BackupMode == "single" && spec.BackupDir != "" {
				args = append(args, "--backup-mode", "single", "--backup-dir", spec.BackupDir)
			}
		}
		cmd = exec.CommandContext(ctx, "bash", args...)
		if action == "init" && darwinInitAdminPW != "" {
			cmd.Env = darwinAugmentedEnv("OSCAR_SETUP_ADMIN_PASSWORD=" + darwinInitAdminPW)
		} else {
			cmd.Env = darwinAugmentedEnv()
		}
	default:
		oscarSh := filepath.Join(relDir, "oscar.sh")
		args := []string{oscarSh, action}
		if action == "init" {
			args = append(args, "--hostname", hostname, "--port", fmt.Sprintf("%d", port), "--non-interactive")
			if spec.Timezone != "" {
				args = append(args, "--timezone", spec.Timezone)
			}
			if spec.BackupMode == "single" && spec.BackupDir != "" {
				args = append(args, "--backup-mode", "single", "--backup-dir", spec.BackupDir)
			}
			if spec.SkipStart {
				args = append(args, "--skip-start")
			}
		}
		cmd = exec.CommandContext(ctx, "bash", args...)
	}

	cmd.Dir = relDir
	cmd.Stdin = nil // Never deadlock Compose v5 on PTY stdin!
	out, err := cmd.CombinedOutput()
	for _, ln := range strings.Split(string(out), "\n") {
		if strings.TrimSpace(ln) != "" {
			emit(sink, ProgressEvent{PhaseIndex: 2, Phase: action, Percent: 85, LogLine: ln})
		}
	}
	if err != nil {
		return fmt.Errorf("OSCAR local %s failed: %w", action, err)
	}
	if runtime.GOOS == "darwin" && spec.InstallDaemon {
		if err := InstallMacOSDaemon(ctx, relDir, spec.DaemonOwnerUser, true, sink); err != nil {
			return err
		}
	}
	return nil
}

// InstallMacOSDaemon installs com.oscar.macos-vm and com.oscar.macos-ups LaunchDaemons
// using the release's oscar.sh macos install-daemon helper (which writes /Library/LaunchDaemons
// and must run elevated with --user <non-root-owner>).
func InstallMacOSDaemon(ctx context.Context, relDir, ownerUser string, hardenPower bool, sink ProgressSink) error {
	if runtime.GOOS != "darwin" {
		return errors.New("macOS LaunchDaemon installation is only supported on macOS")
	}
	absDir, err := filepath.Abs(strings.TrimSpace(relDir))
	if err != nil || absDir == "" {
		return fmt.Errorf("invalid release directory: %q", relDir)
	}
	if err := bundle.AssertNoSymlinkComponents(absDir); err != nil {
		return fmt.Errorf("unsafe release directory for macOS daemon install: %w", err)
	}
	oscarSh := filepath.Join(absDir, "oscar.sh")
	if fi, err := os.Lstat(oscarSh); err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return fmt.Errorf("missing or unsafe oscar.sh in %s", absDir)
	}
	vmSh := filepath.Join(absDir, "oscar-macos-vm.sh")
	if fi, err := os.Lstat(vmSh); err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return fmt.Errorf("missing or unsafe oscar-macos-vm.sh in %s", absDir)
	}

	args := []string{oscarSh, "macos", "install-daemon"}
	if hardenPower {
		args = append(args, "--harden-power")
	}
	owner := strings.TrimSpace(ownerUser)
	if owner != "" {
		if owner == "root" || !isValidMacOSOwnerUsername(owner) {
			return fmt.Errorf("invalid macOS LaunchDaemon owner username: %q", owner)
		}
		args = append(args, "--user", owner)
	}

	emit(sink, ProgressEvent{
		PhaseIndex: 2, Phase: "install-daemon", Percent: 95,
		Message: "Installing macOS LaunchDaemons for headless boot & UPS sync...",
		LogLine: fmt.Sprintf("Installing macOS LaunchDaemons (owner=%s, hardenPower=%v)", owner, hardenPower),
	})

	dm := exec.CommandContext(ctx, "bash", args...)
	dm.Dir = absDir
	dm.Env = darwinAugmentedEnv()
	dm.Stdin = nil
	out, err := dm.CombinedOutput()
	for _, ln := range strings.Split(string(out), "\n") {
		if strings.TrimSpace(ln) != "" {
			emit(sink, ProgressEvent{PhaseIndex: 2, Phase: "install-daemon", Percent: 97, LogLine: ln})
		}
	}
	if err != nil {
		detail := strings.TrimSpace(string(out))
		if detail != "" {
			return fmt.Errorf("macOS install-daemon failed: %w: %s", err, detail)
		}
		return fmt.Errorf("macOS install-daemon failed: %w", err)
	}
	return nil
}

func isValidMacOSOwnerUsername(name string) bool {
	if name == "" || name == "root" {
		return false
	}
	for _, r := range name {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-') {
			return false
		}
	}
	return true
}

func parseSimpleEnv(text string) map[string]string {
	m := make(map[string]string)
	for _, raw := range strings.Split(text, "\n") {
		ln := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if ln == "" || strings.HasPrefix(ln, "#") {
			continue
		}
		k, v, ok := strings.Cut(ln, "=")
		if !ok {
			continue
		}
		m[strings.TrimSpace(k)] = strings.Trim(strings.TrimSpace(v), `"'`)
	}
	return m
}

func isVersionAtLeast4(ver string) bool {
	ver = strings.TrimPrefix(strings.TrimSpace(ver), "v")
	majorStr, _, _ := strings.Cut(ver, ".")
	if len(majorStr) == 0 {
		return false
	}
	major := 0
	for i := range len(majorStr) {
		ch := majorStr[i]
		if ch < '0' || ch > '9' {
			return false
		}
		major = major*10 + int(ch-'0')
	}
	return major >= 4
}

// stageUpgradeCredentials copies .env, secrets/, and tls/ from an existing OSCAR 4.x
// deployment into a newly extracted release directory before running `upgrade`,
// enforcing 0700/0600 private permissions and strictly refusing symlinks or non-regular files.
func stageUpgradeCredentials(srcDir, dstDir string) error {
	srcFi, err := os.Lstat(srcDir)
	if err != nil {
		return fmt.Errorf("stat existing OSCAR dir %s: %w", srcDir, err)
	}
	if srcFi.Mode()&os.ModeSymlink != 0 || !srcFi.IsDir() {
		return fmt.Errorf("refusing symlink or non-directory source: %s", srcDir)
	}
	dstFi, err := os.Lstat(dstDir)
	if err != nil {
		return fmt.Errorf("stat target release dir %s: %w", dstDir, err)
	}
	if dstFi.Mode()&os.ModeSymlink != 0 || !dstFi.IsDir() {
		return fmt.Errorf("refusing symlink or non-directory destination: %s", dstDir)
	}
	srcReal, err := filepath.EvalSymlinks(srcDir)
	if err != nil {
		return err
	}
	dstReal, err := filepath.EvalSymlinks(dstDir)
	if err != nil {
		return err
	}
	if filepath.Clean(srcReal) == filepath.Clean(dstReal) {
		return nil
	}

	if err := copyRegularPrivateFileNoSymlink(filepath.Join(srcDir, ".env"), filepath.Join(dstDir, ".env"), 0o600); err != nil {
		return fmt.Errorf("stage .env: %w", err)
	}
	// Optional .oscar-init-state carry-over (mirrors pkg/update/updater.go copyDeploymentStateToTarget)
	initStateSrc := filepath.Join(srcDir, ".oscar-init-state")
	if _, err := os.Lstat(initStateSrc); err == nil {
		if err := copyRegularPrivateFileNoSymlink(initStateSrc, filepath.Join(dstDir, ".oscar-init-state"), 0o600); err != nil {
			return fmt.Errorf("stage .oscar-init-state: %w", err)
		}
	}
	for _, sub := range []string{"secrets", "tls"} {
		if err := copyPrivateDirNoSymlink(filepath.Join(srcDir, sub), filepath.Join(dstDir, sub)); err != nil {
			return fmt.Errorf("stage %s/: %w", sub, err)
		}
	}
	// Optional host-ipc leaf state carry-over (strictly channel.json & last-verify.json <= 64 KiB,
	// never copying ephemeral request.json/status.json/staged/ or ups/host-health snapshots).
	if err := stageOptionalHostIPCLeaves(srcDir, dstDir); err != nil {
		return fmt.Errorf("stage host-ipc state: %w", err)
	}
	return nil
}

const oscarContainerUID = 10001

func stageOptionalHostIPCLeaves(srcDir, dstDir string) error {
	srcIPC := filepath.Join(srcDir, "host-ipc")
	sfi, err := os.Lstat(srcIPC)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	if sfi.Mode()&os.ModeSymlink != 0 || !sfi.IsDir() {
		return fmt.Errorf("refusing symlink or non-directory host-ipc source: %s", srcIPC)
	}

	leaves := []string{
		filepath.Join("update-control", "channel.json"),
		filepath.Join("usb-backup-control", "last-verify.json"),
	}
	for _, rel := range leaves {
		srcLeaf := filepath.Join(srcIPC, rel)
		lfi, lerr := os.Lstat(srcLeaf)
		if lerr != nil {
			if errors.Is(lerr, os.ErrNotExist) {
				continue
			}
			return lerr
		}
		if lfi.Mode()&os.ModeSymlink != 0 || !lfi.Mode().IsRegular() {
			return fmt.Errorf("refusing symlink or non-regular host-ipc leaf: %s", srcLeaf)
		}
		if lfi.Size() > 65536 {
			return fmt.Errorf("refusing oversized host-ipc leaf (%d bytes): %s", lfi.Size(), srcLeaf)
		}

		dstIPC := filepath.Join(dstDir, "host-ipc")
		if err := ensureOwnedDirNoSymlink(dstIPC, 0o750, true); err != nil {
			return err
		}
		dstLeaf := filepath.Join(dstIPC, rel)
		if err := ensureOwnedDirNoSymlink(filepath.Dir(dstLeaf), 0o700, true); err != nil {
			return err
		}
		if err := copyRegularPrivateFileNoSymlink(srcLeaf, dstLeaf, 0o600); err != nil {
			return err
		}
		if runtime.GOOS != "windows" && os.Geteuid() == 0 {
			_ = os.Chown(dstLeaf, oscarContainerUID, oscarContainerUID)
		}
	}
	return nil
}

func ensureOwnedDirNoSymlink(dir string, mode os.FileMode, chownOscar bool) error {
	if fi, err := os.Lstat(dir); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
			return fmt.Errorf("refusing symlink or non-directory destination: %s", dir)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	} else {
		if mkErr := os.MkdirAll(dir, mode); mkErr != nil {
			return mkErr
		}
	}
	if err := os.Chmod(dir, mode); err != nil {
		return err
	}
	if chownOscar && runtime.GOOS != "windows" && os.Geteuid() == 0 {
		_ = os.Chown(dir, oscarContainerUID, oscarContainerUID)
	}
	return nil
}

func copyRegularPrivateFileNoSymlink(src, dst string, mode os.FileMode) error {
	fi, err := os.Lstat(src)
	if err != nil {
		return err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return fmt.Errorf("refusing symlink or non-regular credential file: %s", src)
	}
	if dfi, derr := os.Lstat(dst); derr == nil {
		if dfi.Mode()&os.ModeSymlink != 0 || !dfi.Mode().IsRegular() {
			return fmt.Errorf("refusing symlink or non-regular destination path: %s", dst)
		}
	} else if !errors.Is(derr, os.ErrNotExist) {
		return derr
	}
	raw, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	if err := writeFileAtomic(dst, raw, mode); err != nil {
		return err
	}
	return os.Chmod(dst, mode)
}

func copyPrivateDirNoSymlink(srcDir, dstDir string) error {
	sfi, err := os.Lstat(srcDir)
	if err != nil {
		return err
	}
	if sfi.Mode()&os.ModeSymlink != 0 || !sfi.IsDir() {
		return fmt.Errorf("refusing symlink or non-directory credential path: %s", srcDir)
	}
	if dfi, derr := os.Lstat(dstDir); derr == nil {
		if dfi.Mode()&os.ModeSymlink != 0 || !dfi.IsDir() {
			return fmt.Errorf("refusing symlink or non-directory destination path: %s", dstDir)
		}
	} else if !errors.Is(derr, os.ErrNotExist) {
		return derr
	} else {
		if mkErr := os.MkdirAll(dstDir, 0o700); mkErr != nil {
			return mkErr
		}
	}
	if err := os.Chmod(dstDir, 0o700); err != nil {
		return err
	}

	entries, err := os.ReadDir(srcDir)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		srcPath := filepath.Join(srcDir, entry.Name())
		dstPath := filepath.Join(dstDir, entry.Name())
		fi, err := os.Lstat(srcPath)
		if err != nil {
			return err
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("refusing symlink inside credential directory: %s", srcPath)
		}
		if fi.IsDir() {
			if err := copyPrivateDirNoSymlink(srcPath, dstPath); err != nil {
				return err
			}
			continue
		}
		if !fi.Mode().IsRegular() {
			return fmt.Errorf("refusing non-regular file inside credential directory: %s", srcPath)
		}
		if err := copyRegularPrivateFileNoSymlink(srcPath, dstPath, 0o600); err != nil {
			return err
		}
	}
	return nil
}
