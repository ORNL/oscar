package lifecycle

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// CheckReport summarizes host readiness matching `oscar-setup.{sh,ps1} check`.
type CheckReport struct {
	ReleaseDir         string   `json:"releaseDir"`
	Backend            string   `json:"backend"`
	Administrator      bool     `json:"administrator"`
	DockerCLI          bool     `json:"dockerCli"`
	DockerAvailable    bool     `json:"dockerAvailable"`
	WSLReady           *bool    `json:"wslReady,omitempty"`
	OfflineBundle      bool     `json:"offlineBundle"`
	BundleVerification string   `json:"bundleVerification"`
	Configured         bool     `json:"configured"`
	Version            string   `json:"version"`
	DeploymentID       string   `json:"deploymentId,omitempty"`
	Hostname           string   `json:"hostname"`
	HTTPSPort          int      `json:"httpsPort"`
	BackupMode         string   `json:"backupMode"`
	ComposePresent     bool     `json:"composePresent"`
	SecretsPresent     bool     `json:"secretsPresent"`
	TLSPresent         bool     `json:"tlsPresent"`
	OK                 bool     `json:"ok"`
	StorageWarnings    []string `json:"storageWarnings,omitempty"`
	Warnings           []string `json:"warnings,omitempty"`
	Errors             []string `json:"errors,omitempty"`
}

// Check performs read-only prerequisite & configuration readiness checks (never requires root;
// returns cleanly even when Docker is down, matching oscar-setup.sh:2408-2416 and oscar-setup.ps1).
func (m *Manager) Check(ctx context.Context) CheckReport {
	dir := m.Runner.ReleaseDir
	isAdmin := runtime.IsPrivilegedHost()
	if m.IsAdminFunc != nil {
		isAdmin = m.IsAdminFunc()
	}

	rep := CheckReport{
		ReleaseDir:    dir,
		Backend:       string(m.Runner.Backend),
		Administrator: isAdmin,
		OK:            true,
	}

	if _, err := os.Stat(filepath.Join(dir, "compose.yaml")); err == nil {
		rep.ComposePresent = true
	} else {
		rep.Errors = append(rep.Errors, "compose.yaml is missing in "+dir)
		rep.OK = false
	}

	envPath := filepath.Join(dir, ".env")
	if _, err := os.Stat(envPath); err != nil {
		envPath = filepath.Join(dir, ".env.example")
	}
	if ef, err := runtime.LoadEnvFile(envPath); err == nil {
		rep.Version = ef.Get("OSCAR_VERSION", "unknown")
		rep.DeploymentID = ef.Get("OSCAR_DEPLOYMENT_ID", "")
		rep.Hostname = ef.Get("OSCAR_HOSTNAME", "oscar.local")
		rep.BackupMode = ef.Get("OSCAR_BACKUP_MODE", "disabled")
		if p, err := strconv.Atoi(ef.Get("OSCAR_HTTPS_PORT", "443")); err == nil {
			rep.HTTPSPort = p
		}
	}

	if _, err := os.Stat(filepath.Join(dir, "secrets", "oscar-db-password.txt")); err == nil {
		rep.SecretsPresent = true
	} else {
		rep.Warnings = append(rep.Warnings, "secrets/oscar-db-password.txt not initialized yet (run oscar init)")
	}
	if _, err := os.Stat(filepath.Join(dir, "tls", "server.crt")); err == nil {
		rep.TLSPresent = true
	} else {
		rep.Warnings = append(rep.Warnings, "tls/server.crt not initialized yet (run oscar init)")
	}
	rep.Configured = m.IsConfigured()
	if sw := CheckStoragePathsInVersionedRelease(dir); len(sw) > 0 {
		rep.StorageWarnings = sw
		rep.Warnings = append(rep.Warnings, sw...)
	}

	// Offline bundle & verification status matching offline_verification_status()
	if fi, err := os.Lstat(filepath.Join(dir, "offline-images.tar")); err == nil && fi.Mode().IsRegular() {
		rep.OfflineBundle = true
	}
	rep.BundleVerification = offlineVerificationStatus(dir)

	// Docker CLI presence & daemon readiness
	if m.Runner.ExecOverride != nil {
		rep.DockerCLI = true
	} else if m.Runner.Backend == runtime.BackendWSLDistro {
		_, err := exec.LookPath("wsl.exe")
		rep.DockerCLI = err == nil
	} else {
		_, err := exec.LookPath("docker")
		rep.DockerCLI = err == nil
	}

	if goruntime.GOOS == "windows" {
		distro := m.Runner.WSLDistro
		if distro == "" {
			distro = runtime.DefaultWSLDistroName
		}
		w := runtime.HasWSLDistro(distro)
		rep.WSLReady = &w
	}

	dctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if _, _, err := m.Runner.RunDocker(dctx, nil, "info", "--format", "{{.ServerVersion}}"); err == nil {
		rep.DockerAvailable = true
	} else {
		rep.Errors = append(rep.Errors, "Docker daemon unreachable: "+err.Error())
		rep.OK = false
	}
	return rep
}

// FormatCheckReport renders human-readable prerequisite check output matching oscar-setup.{sh,ps1}.
func FormatCheckReport(rep CheckReport) string {
	var b strings.Builder
	b.WriteString("\n== Prerequisite check ==\n")
	fmt.Fprintf(&b, "Administrator: %t\n", rep.Administrator)
	fmt.Fprintf(&b, "Docker CLI: %t\n", rep.DockerCLI)
	fmt.Fprintf(&b, "Docker ready: %t\n", rep.DockerAvailable)
	if rep.WSLReady != nil {
		fmt.Fprintf(&b, "WSL ready: %t\n", *rep.WSLReady)
	}
	fmt.Fprintf(&b, "Offline bundle: %t\n", rep.OfflineBundle)
	fmt.Fprintf(&b, "Bundle verification: %s\n", rep.BundleVerification)
	fmt.Fprintf(&b, "Configured: %t\n", rep.Configured)
	for _, w := range rep.StorageWarnings {
		fmt.Fprintf(&b, "WARNING: %s\n", w)
	}
	return b.String()
}

func offlineVerificationStatus(dir string) string {
	tarPath := filepath.Join(dir, "offline-images.tar")
	sumsPath := filepath.Join(dir, "SHA256SUMS")
	tfi, terr := os.Lstat(tarPath)
	sfi, serr := os.Lstat(sumsPath)
	if terr != nil || !tfi.Mode().IsRegular() || serr != nil || !sfi.Mode().IsRegular() {
		return "not an offline bundle"
	}
	receiptPath := filepath.Join(dir, ".bundle-verified")
	rfi, rerr := os.Lstat(receiptPath)
	if rerr != nil || !rfi.Mode().IsRegular() {
		return "not verified"
	}
	sumsBytes, err := os.ReadFile(sumsPath)
	if err != nil {
		return "not verified"
	}
	h := sha256.Sum256(sumsBytes)
	manifestHash := hex.EncodeToString(h[:])
	recBytes, err := os.ReadFile(receiptPath)
	if err != nil {
		return "not verified"
	}
	firstLine, _, _ := strings.Cut(string(recBytes), "\n")
	if strings.TrimSpace(firstLine) == manifestHash {
		return "verified"
	}
	return "verification required (bundle changed)"
}
