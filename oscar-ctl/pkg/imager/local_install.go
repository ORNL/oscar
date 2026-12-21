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
		for _, e := range entries {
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

	// Seed pre-encoded PBKDF2 admin password on fresh install when provided.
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
		secDir := filepath.Join(relDir, "secrets")
		if err := os.MkdirAll(secDir, 0o700); err != nil {
			return nil, err
		}
		if err := writeFileAtomic(filepath.Join(secDir, "oscar-admin-password.txt"), []byte(pwLine+"\n"), 0o600); err != nil {
			return nil, err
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

	if err := invokeHostLifecycle(ctx, relDir, action, spec, hostname, port, sink); err != nil {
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

func invokeHostLifecycle(ctx context.Context, relDir, action string, spec LocalInstallSpec, hostname string, port int, sink ProgressSink) error {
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
			prov := exec.CommandContext(ctx, "bash", oscarSh, "macos", "provision")
			prov.Dir = relDir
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
