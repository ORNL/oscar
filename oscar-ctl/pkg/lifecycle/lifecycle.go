// Package lifecycle implements OSCAR's core host deployment lifecycle commands:
// init, upgrade (4.0.0+ in-place, fail-closed pre-4.0), check, verify,
// start, stop, restart, status, logs, refresh-tls, reset-admin-password,
// support-bundle, and site-reference.
package lifecycle

import (
	"archive/zip"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/imager"
	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
)

// InitOptions controls `oscar-ctl init` and `oscar-ctl upgrade`.
type InitOptions struct {
	Hostname          string
	Port              int
	TLSSANs           []string
	Timezone          string
	BackupMode        string // disabled | single | continual
	BackupDir         string
	ArchiveDir        string
	AdminPassword     string
	AdminPasswordHash string
	FederationHubURL  string
	KeepPriorReleases int
	IsUpgrade         bool
	SkipVerify        bool
}

// CheckReport summarizes host readiness and `.env`/secret/TLS/Docker checks.
type CheckReport struct {
	ReleaseDir      string   `json:"releaseDir"`
	Backend         string   `json:"backend"`
	Version         string   `json:"version"`
	DeploymentID    string   `json:"deploymentId,omitempty"`
	Hostname        string   `json:"hostname"`
	HTTPSPort       int      `json:"httpsPort"`
	BackupMode      string   `json:"backupMode"`
	DockerAvailable bool     `json:"dockerAvailable"`
	ComposePresent  bool     `json:"composePresent"`
	SecretsPresent  bool     `json:"secretsPresent"`
	TLSPresent      bool     `json:"tlsPresent"`
	OK              bool     `json:"ok"`
	Warnings        []string `json:"warnings,omitempty"`
	Errors          []string `json:"errors,omitempty"`
}

// Manager coordinates lifecycle actions against a physical OSCAR release directory.
type Manager struct {
	Runner *runtime.Runner
}

// NewManager constructs a lifecycle Manager bound to releaseDir.
func NewManager(releaseDir string, backend runtime.BackendMode) (*Manager, error) {
	r, err := runtime.NewRunner(releaseDir, backend)
	if err != nil {
		return nil, err
	}
	return &Manager{Runner: r}, nil
}

// Check inspects the release bundle, .env, secrets, TLS certs, and Docker daemon.
func (m *Manager) Check(ctx context.Context) CheckReport {
	dir := m.Runner.ReleaseDir
	rep := CheckReport{
		ReleaseDir: dir,
		Backend:    string(m.Runner.Backend),
		OK:         true,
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
		rep.Warnings = append(rep.Warnings, "secrets/oscar-db-password.txt not initialized yet (run oscar-ctl init)")
	}
	if _, err := os.Stat(filepath.Join(dir, "tls", "server.crt")); err == nil {
		rep.TLSPresent = true
	} else {
		rep.Warnings = append(rep.Warnings, "tls/server.crt not initialized yet (run oscar-ctl init)")
	}

	if _, _, err := m.Runner.RunDocker(ctx, nil, "info", "--format", "{{.ServerVersion}}"); err == nil {
		rep.DockerAvailable = true
	} else {
		rep.Errors = append(rep.Errors, "Docker daemon unreachable: "+err.Error())
		rep.OK = false
	}
	return rep
}

// Verify runs bundle cryptographic verification (Ed25519 + SHA-256 + reserved-path guard).
func (m *Manager) Verify() (*bundle.VerifyResult, error) {
	return bundle.VerifyBundleDirectory(m.Runner.ReleaseDir, bundle.VerifyOptions{WriteReceipt: true})
}

// InitOrUpgrade initializes a fresh deployment or performs an in-place 4.0.0+ upgrade.
// Pre-4.0 installations fail closed with an actionable migration error.
func (m *Manager) InitOrUpgrade(ctx context.Context, opts InitOptions) error {
	dir := m.Runner.ReleaseDir
	lock, err := runtime.AcquireDeployLock(filepath.Join(dir, ".locks"), "lifecycle", 10*time.Second)
	if err != nil {
		return err
	}
	defer lock.Release()

	if !opts.SkipVerify {
		if _, err := os.Stat(filepath.Join(dir, "SHA256SUMS")); err == nil {
			if _, err := bundle.VerifyBundleDirectory(dir, bundle.VerifyOptions{WriteReceipt: true}); err != nil {
				return fmt.Errorf("release bundle verification failed: %w", err)
			}
		}
	}

	envPath := filepath.Join(dir, ".env")
	examplePath := filepath.Join(dir, ".env.example")

	// Enforce 4.0.0+ in-place upgrade boundary when upgrading an existing .env
	if opts.IsUpgrade {
		if existing, err := runtime.LoadEnvFile(envPath); err == nil && existing.Has("OSCAR_VERSION") {
			prev := existing.Get("OSCAR_VERSION", "")
			if prev != "" && !IsVersionAtLeast4(prev) {
				return fmt.Errorf("in-place upgrade requires OSCAR 4.0.0 or newer (found %s); perform a fresh 4.x installation and restore/migrate data", prev)
			}
		}
	}

	// Seed .env from .env.example if not yet created
	if _, err := os.Stat(envPath); errors.Is(err, os.ErrNotExist) {
		raw, rerr := os.ReadFile(examplePath)
		if rerr != nil {
			return fmt.Errorf("missing .env.example in %s: %w", dir, rerr)
		}
		if err := runtime.AtomicWriteFile(envPath, raw, 0o600); err != nil {
			return err
		}
	}

	ef, err := runtime.LoadEnvFile(envPath)
	if err != nil {
		return err
	}
	// Sync OSCAR_VERSION from .env.example when upgrading
	if ex, err := runtime.LoadEnvFile(examplePath); err == nil {
		if targetVer := ex.Get("OSCAR_VERSION", ""); targetVer != "" {
			_ = ef.Set("OSCAR_VERSION", targetVer)
		}
	}

	// Ensure immutable deployment ID exists
	if ef.Get("OSCAR_DEPLOYMENT_ID", "") == "" {
		id, err := generateUUIDv4()
		if err != nil {
			return err
		}
		_ = ef.Set("OSCAR_DEPLOYMENT_ID", id)
	}

	if opts.Hostname != "" {
		_ = ef.Set("OSCAR_HOSTNAME", opts.Hostname)
	}
	if opts.Port > 0 && opts.Port <= 65535 {
		_ = ef.Set("OSCAR_HTTPS_PORT", strconv.Itoa(opts.Port))
	}
	if opts.Timezone != "" {
		_ = ef.Set("OSCAR_TIMEZONE", opts.Timezone)
	}
	if opts.BackupMode != "" {
		switch opts.BackupMode {
		case "disabled", "single", "continual":
			_ = ef.Set("OSCAR_BACKUP_MODE", opts.BackupMode)
		default:
			return fmt.Errorf("unsupported backup mode %q (expected disabled, single, or continual)", opts.BackupMode)
		}
	}
	if opts.BackupDir != "" {
		if !filepath.IsAbs(opts.BackupDir) {
			return fmt.Errorf("backup directory must be an absolute path: %s", opts.BackupDir)
		}
		_ = ef.Set("OSCAR_BACKUP_DIR", opts.BackupDir)
	}
	if opts.ArchiveDir != "" {
		_ = ef.Set("OSCAR_ARCHIVE_DIR", opts.ArchiveDir)
	}
	if opts.FederationHubURL != "" {
		_ = ef.Set("OSCAR_FEDERATION_HUB_URL", opts.FederationHubURL)
	}
	if opts.KeepPriorReleases > 0 {
		_ = ef.Set("OSCAR_KEEP_PRIOR_RELEASES", strconv.Itoa(opts.KeepPriorReleases))
	}
	if err := ef.SaveAtomic(); err != nil {
		return err
	}

	// Provision required 0600 secrets idempotently (exact compose.yaml & verify-bundle paths)
	secretsDir := filepath.Join(dir, "secrets")
	if err := ensureRandomSecret(filepath.Join(secretsDir, "oscar-db-password.txt"), 32); err != nil {
		return err
	}
	if err := ensureRandomSecret(filepath.Join(secretsDir, "postgres-bootstrap-password.txt"), 32); err != nil {
		return err
	}
	if err := ensureRandomSecret(filepath.Join(secretsDir, "backup-key.txt"), 32); err != nil {
		return err
	}
	if opts.AdminPasswordHash != "" {
		if err := runtime.WriteSecretFile(filepath.Join(secretsDir, "oscar-admin-password.txt"), opts.AdminPasswordHash); err != nil {
			return err
		}
	} else if opts.AdminPassword != "" {
		if err := crypto.ValidatePassword(opts.AdminPassword, "OSCAR web admin password", 14); err != nil {
			return err
		}
		h, err := crypto.EncodeOscarAdminPBKDF2(opts.AdminPassword)
		if err != nil {
			return err
		}
		if err := runtime.WriteSecretFile(filepath.Join(secretsDir, "oscar-admin-password.txt"), h); err != nil {
			return err
		}
	}

	// Provision 2-tier Local Site Root CA + leaf certificate if missing
	tlsDir := filepath.Join(dir, "tls")
	if _, err := os.Stat(filepath.Join(tlsDir, "server.crt")); errors.Is(err, os.ErrNotExist) {
		hostname := ef.Get("OSCAR_HOSTNAME", "oscar.local")
		if _, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
			TLSDir:     tlsDir,
			CommonName: hostname,
			SANs:       opts.TLSSANs,
		}); err != nil {
			return fmt.Errorf("TLS provisioning failed: %w", err)
		}
	}

	// Create external Docker volumes idempotently (matching compose.yaml external volume invariant)
	for _, vol := range []string{"oscar_oscar_state", "oscar_postgres_data"} {
		_, _, _ = m.Runner.RunDocker(ctx, nil, "volume", "create", vol)
	}

	// Start or recreate stack
	if _, _, err := m.Runner.Compose(ctx, nil, nil, "up", "-d", "--remove-orphans"); err != nil {
		return fmt.Errorf("docker compose up failed: %w", err)
	}
	return nil
}

// Start brings up the OSCAR Docker Compose stack.
func (m *Manager) Start(ctx context.Context) error {
	_, _, err := m.Runner.Compose(ctx, nil, nil, "up", "-d")
	return err
}

// Stop gracefully stops the OSCAR Compose stack (flushing PostgreSQL CHECKPOINT first).
func (m *Manager) Stop(ctx context.Context) error {
	// Best-effort PostgreSQL CHECKPOINT before stopping services
	_, _, _ = m.Runner.ComposeExec(ctx, "postgres", nil, "sh", "-c", "psql -U oscar -d oscar -c 'CHECKPOINT;' >/dev/null 2>&1 || true")
	_, _, err := m.Runner.Compose(ctx, nil, nil, "stop")
	return err
}

// Restart gracefully restarts the OSCAR Compose stack.
func (m *Manager) Restart(ctx context.Context) error {
	if err := m.Stop(ctx); err != nil {
		return err
	}
	return m.Start(ctx)
}

// Status returns `docker compose ps` output.
func (m *Manager) Status(ctx context.Context, formatJSON bool) (string, error) {
	args := []string{"ps"}
	if formatJSON {
		args = append(args, "--format", "json")
	}
	out, _, err := m.Runner.Compose(ctx, nil, nil, args...)
	return out, err
}

// Logs streams container logs for a specific service or all services.
func (m *Manager) Logs(ctx context.Context, service string, tail int, follow bool, stdout, stderr io.Writer) error {
	args := []string{"logs"}
	if tail > 0 {
		args = append(args, "--tail", strconv.Itoa(tail))
	}
	if follow {
		args = append(args, "--follow")
	}
	if service != "" {
		if !isSafeServiceName(service) {
			return fmt.Errorf("invalid service name %q", service)
		}
		args = append(args, service)
	}
	return m.Runner.ComposeStreaming(ctx, nil, stdout, stderr, args...)
}

// RefreshTLS renews the TLS leaf certificate while preserving SPKI pinning continuity
// (or rotating the leaf private key when rotateKey=true), then reloads the gateway.
func (m *Manager) RefreshTLS(ctx context.Context, extraSANs []string, rotateKey bool) (*oscartls.CertInspection, error) {
	ef, _ := runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env"))
	hostname := "oscar.local"
	if ef != nil {
		hostname = ef.Get("OSCAR_HOSTNAME", "oscar.local")
	}
	tlsDir := filepath.Join(m.Runner.ReleaseDir, "tls")
	info, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: hostname,
		SANs:       extraSANs,
		RotateKey:  rotateKey,
	})
	if err != nil {
		return nil, err
	}
	// Reload gateway nginx without dropping active sessions
	_, _, _ = m.Runner.ComposeExec(ctx, "gateway", nil, "nginx", "-s", "reload")
	return info, nil
}

// ResetAdminPassword hashes a new OSCAR web admin password with PBKDF2_PREENCODED (310k)
// and writes it atomically to ./secrets/oscar-admin-password.txt (0600).
func (m *Manager) ResetAdminPassword(ctx context.Context, newPassword string) error {
	if err := crypto.ValidatePassword(newPassword, "OSCAR web admin password", 14); err != nil {
		return err
	}
	hash, err := crypto.EncodeOscarAdminPBKDF2(newPassword)
	if err != nil {
		return err
	}
	secretPath := filepath.Join(m.Runner.ReleaseDir, "secrets", "oscar-admin-password.txt")
	if err := runtime.WriteSecretFile(secretPath, hash); err != nil {
		return err
	}
	// Restart oscar container so it picks up the refreshed bootstrap hash cleanly
	_, _, _ = m.Runner.Compose(ctx, nil, nil, "restart", "oscar")
	return nil
}

// CollectSupportBundle generates a strictly redacted diagnostic ZIP bundle containing
// compose status, redacted `.env`, UPS telemetry, host-health snapshot, and bounded logs.
// Never includes secrets/, TLS private keys, or credentials.
func (m *Manager) CollectSupportBundle(ctx context.Context, outPath string) (string, error) {
	if outPath == "" {
		ts := time.Now().UTC().Format("20060102-150405")
		outPath = filepath.Join(m.Runner.ReleaseDir, "oscar-support-bundle-"+ts+".zip")
	}
	f, err := os.OpenFile(outPath, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return "", err
	}
	zw := zip.NewWriter(f)

	addText := func(name, content string) error {
		w, err := zw.Create(name)
		if err != nil {
			return err
		}
		_, err = io.WriteString(w, imager.RedactLogLine(content))
		return err
	}

	// 1. Redacted .env
	if raw, err := os.ReadFile(filepath.Join(m.Runner.ReleaseDir, ".env")); err == nil {
		var redLines []string
		for _, ln := range strings.Split(string(raw), "\n") {
			k, _, hasEq := strings.Cut(ln, "=")
			uk := strings.ToUpper(strings.TrimSpace(k))
			if hasEq && (strings.Contains(uk, "PASS") || strings.Contains(uk, "SECRET") || strings.Contains(uk, "TOKEN") || strings.Contains(uk, "KEY")) && !strings.HasSuffix(uk, "_FILE") {
				redLines = append(redLines, k+"=[REDACTED]")
			} else {
				redLines = append(redLines, ln)
			}
		}
		_ = addText("env-redacted.txt", strings.Join(redLines, "\n"))
	}

	// 2. Host check JSON
	checkBytes, _ := json.MarshalIndent(m.Check(ctx), "", "  ")
	_ = addText("host-check.json", string(checkBytes))

	// 3. UPS & host-health status snapshots if present
	for _, rel := range []string{"ups/status.json", "host-health/status.json"} {
		if raw, err := os.ReadFile(filepath.Join(m.Runner.ReleaseDir, rel)); err == nil {
			_ = addText(strings.ReplaceAll(rel, "/", "-"), string(raw))
		}
	}

	// 4. Docker compose ps & bounded logs
	if psOut, _, err := m.Runner.Compose(ctx, nil, nil, "ps", "-a"); err == nil {
		_ = addText("compose-ps.txt", psOut)
	}
	if logOut, _, err := m.Runner.Compose(ctx, nil, nil, "logs", "--tail", "300"); err == nil {
		_ = addText("compose-logs-tail300.txt", logOut)
	}

	if err := zw.Close(); err != nil {
		_ = f.Close()
		return "", err
	}
	if err := f.Close(); err != nil {
		return "", err
	}
	return outPath, nil
}

// SiteReferencePayload describes a zero-secret operational site reference document.
type SiteReferencePayload struct {
	Version      string `json:"version"`
	DeploymentID string `json:"deploymentId"`
	Hostname     string `json:"hostname"`
	HTTPSPort    int    `json:"httpsPort"`
	OscarURL     string `json:"oscarUrl"`
	Timezone     string `json:"timezone"`
	BackupMode   string `json:"backupMode"`
	Backend      string `json:"backend"`
	GeneratedUTC string `json:"generatedUtc"`
}

// GenerateSiteReference emits a zero-secret site reference in JSON or HTML format.
func (m *Manager) GenerateSiteReference(format, lang, outPath string) (string, error) {
	ef, _ := runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env"))
	if ef == nil || !ef.Has("OSCAR_VERSION") {
		ef, _ = runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env.example"))
	}
	hostname := "oscar.local"
	port := 443
	ver := "unknown"
	depID := ""
	tz := "UTC"
	bMode := "disabled"
	if ef != nil {
		hostname = ef.Get("OSCAR_HOSTNAME", "oscar.local")
		if p, err := strconv.Atoi(ef.Get("OSCAR_HTTPS_PORT", "443")); err == nil {
			port = p
		}
		ver = ef.Get("OSCAR_VERSION", "unknown")
		depID = ef.Get("OSCAR_DEPLOYMENT_ID", "")
		tz = ef.Get("OSCAR_TIMEZONE", "UTC")
		bMode = ef.Get("OSCAR_BACKUP_MODE", "disabled")
	}
	url := fmt.Sprintf("https://%s/", hostname)
	if port != 443 {
		url = fmt.Sprintf("https://%s:%d/", hostname, port)
	}
	payload := SiteReferencePayload{
		Version:      ver,
		DeploymentID: depID,
		Hostname:     hostname,
		HTTPSPort:    port,
		OscarURL:     url,
		Timezone:     tz,
		BackupMode:   bMode,
		Backend:      string(m.Runner.Backend),
		GeneratedUTC: time.Now().UTC().Format(time.RFC3339),
	}

	if strings.EqualFold(format, "json") {
		b, err := json.MarshalIndent(payload, "", "  ")
		if err != nil {
			return "", err
		}
		if outPath != "" {
			if err := runtime.AtomicWriteFile(outPath, append(b, '\n'), 0o644); err != nil {
				return "", err
			}
		}
		return string(b), nil
	}

	// Default HTML format (zero secrets, 11-language interactive guide)
	if outPath == "" {
		outPath = filepath.Join(m.Runner.ReleaseDir, "OSCAR-Site-Reference.html")
	}
	if err := imager.WriteHandoverHTML(outPath, imager.HandoverHTMLPayload{
		TargetLanguage: lang,
		Hostname:       hostname,
		InstallProfile: "local",
		Username:       "admin",
		Timezone:       tz,
		BundleName:     "OSCAR " + ver,
		GeneratedUTC:   payload.GeneratedUTC,
	}, false); err != nil {
		return "", err
	}
	return outPath, nil
}

var semverMajorRe = regexp.MustCompile(`^(\d+)\.(\d+)\.(\d+)`)

// IsVersionAtLeast4 returns true if version string starts with semver major >= 4.
func IsVersionAtLeast4(v string) bool {
	m := semverMajorRe.FindStringSubmatch(strings.TrimPrefix(strings.TrimSpace(v), "v"))
	if len(m) < 2 {
		return false
	}
	maj, err := strconv.Atoi(m[1])
	return err == nil && maj >= 4
}

func isSafeServiceName(s string) bool {
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_') {
			return false
		}
	}
	return len(s) > 0 && len(s) <= 64
}

func ensureRandomSecret(path string, numBytes int) error {
	if _, err := os.Stat(path); err == nil {
		return nil
	}
	buf := make([]byte, numBytes)
	if _, err := rand.Read(buf); err != nil {
		return err
	}
	return runtime.WriteSecretFile(path, hex.EncodeToString(buf))
}

func generateUUIDv4() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}
