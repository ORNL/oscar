package imager

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"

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
func DetectLocalInstallation(candidateDir string) LocalInstallStatus {
	if strings.TrimSpace(candidateDir) == "" {
		candidateDir = DefaultLocalInstallDir()
	}
	st := LocalInstallStatus{InstallDir: candidateDir}

	envPaths := []string{filepath.Join(candidateDir, ".env")}
	if entries, err := os.ReadDir(candidateDir); err == nil {
		for i := len(entries) - 1; i >= 0; i-- {
			e := entries[i]
			if e.IsDir() && strings.HasPrefix(strings.ToLower(e.Name()), "oscar-") {
				envPaths = append(envPaths, filepath.Join(candidateDir, e.Name(), ".env"))
			}
		}
	}
	for _, ep := range envPaths {
		data, err := os.ReadFile(ep)
		if err != nil {
			continue
		}
		kv := parseSimpleEnv(string(data))
		if ver := kv["OSCAR_VERSION"]; ver != "" {
			st.Installed = true
			st.InstallDir = filepath.Dir(ep)
			st.InstalledVersion = ver
			st.Hostname = kv["OSCAR_HOSTNAME"]
			st.HTTPSPort = kv["OSCAR_HTTPS_PORT"]
			st.Runtime = kv["OSCAR_WINDOWS_RUNTIME"]
			if st.Runtime == "" {
				switch runtime.GOOS {
				case "darwin":
					st.Runtime = "lima"
				case "windows":
					st.Runtime = "wsl-native"
				default:
					st.Runtime = "docker"
				}
			}
			st.UpgradeEligible = isVersionAtLeast4(ver)
			if st.UpgradeEligible {
				st.Message = fmt.Sprintf("Existing OSCAR %s deployment found at %s. Upgrading preserves .env, secrets, TLS certificates, database, and Parquet archives.", ver, st.InstallDir)
			} else {
				st.Message = fmt.Sprintf("Existing OSCAR %s deployment at %s is pre-4.0.0 and cannot be upgraded in place (requires OSCAR 4.0.0+).", ver, st.InstallDir)
			}
			return st
		}
	}
	return st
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
		}
		if spec.BackupMode == "single" && spec.BackupDir != "" {
			args = append(args, "-BackupMode", "single", "-BackupDir", spec.BackupDir)
		}
		if spec.SkipStart && action == "init" {
			args = append(args, "-SkipStart")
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
		}
		if spec.BackupMode == "single" && spec.BackupDir != "" {
			args = append(args, "--backup-mode", "single", "--backup-dir", spec.BackupDir)
		}
		cmd = exec.CommandContext(ctx, "bash", args...)
		if action == "init" && darwinInitAdminPW != "" {
			cmd.Env = append(os.Environ(), "OSCAR_SETUP_ADMIN_PASSWORD="+darwinInitAdminPW)
		}
	default:
		oscarSh := filepath.Join(relDir, "oscar.sh")
		args := []string{oscarSh, action}
		if action == "init" {
			args = append(args, "--hostname", hostname, "--port", fmt.Sprintf("%d", port), "--non-interactive")
			if spec.Timezone != "" {
				args = append(args, "--timezone", spec.Timezone)
			}
		}
		if spec.BackupMode == "single" && spec.BackupDir != "" {
			args = append(args, "--backup-mode", "single", "--backup-dir", spec.BackupDir)
		}
		if spec.SkipStart && action == "init" {
			args = append(args, "--skip-start")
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
		dm := exec.CommandContext(ctx, "bash", filepath.Join(relDir, "oscar.sh"), "macos", "install-daemon", "--harden-power")
		dm.Dir = relDir
		dm.Stdin = nil
		_ = dm.Run()
	}
	return nil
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
	for _, sub := range []string{"secrets", "tls"} {
		if err := copyPrivateDirNoSymlink(filepath.Join(srcDir, sub), filepath.Join(dstDir, sub)); err != nil {
			return fmt.Errorf("stage %s/: %w", sub, err)
		}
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
