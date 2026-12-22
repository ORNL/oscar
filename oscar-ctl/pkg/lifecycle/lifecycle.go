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
	goruntime "runtime"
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
	TLSMode           string // "" (auto), "self-signed", or "import"
	TLSModeExplicit   bool
	CertificatePath   string
	PrivateKeyPath    string
	TLSSANs           []string
	NoAutoNetworkSANs bool
	AddHostsEntry     bool
	SkipHostsEntry    bool
	RotateKey         bool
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

// RefreshTLSOptions controls `oscar-ctl refresh-tls` with full parity to oscar-setup.{sh,ps1}.
type RefreshTLSOptions struct {
	Hostname          string
	TLSMode           string // "" (auto/preserve CA), "self-signed", or "import"
	TLSModeExplicit   bool
	CertificatePath   string
	PrivateKeyPath    string
	ExtraSANs         []string
	NoAutoNetworkSANs bool
	AddHostsEntry     bool
	SkipHostsEntry    bool
	RotateKey         bool
}

// RefreshTLSResult summarizes the outcome of `RefreshTLS`.
type RefreshTLSResult struct {
	Inspection       *oscartls.CertInspection `json:"inspection"`
	Hostname         string                   `json:"hostname"`
	ResolvedSANs     []string                 `json:"resolvedSans,omitempty"`
	PreservedCA      bool                     `json:"preservedCa"`
	GatewayRecreated bool                     `json:"gatewayRecreated"`
	HostsUpdated     bool                     `json:"hostsUpdated"`
	FirefoxSynced    bool                     `json:"firefoxSynced"`
	Warnings         []string                 `json:"warnings,omitempty"`
	Message          string                   `json:"message"`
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
	// Optional host/clock overrides used by unit tests (zero values use real host defaults).
	NowFunc                 func() time.Time
	DiscoverNetworkSANsFunc func(ctx context.Context) []string
	HostsFilePath           string
	FirefoxPoliciesDir      string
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
		case "disabled", "single":
			_ = ef.Set("OSCAR_BACKUP_MODE", opts.BackupMode)
		case "continual":
			return errors.New("unsupported --backup-mode \"continual\" for init/upgrade; configure continual USB backup via 'oscar.sh usb-backup mode continual' (or 'oscar.bat usb-backup mode continual')")
		default:
			return fmt.Errorf("unsupported backup mode %q (expected disabled or single)", opts.BackupMode)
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

	// Provision or validate TLS certificate with CA-issued certificate guard
	tlsDir := filepath.Join(dir, "tls")
	hostname := ef.Get("OSCAR_HOSTNAME", "oscar.local")
	port := 443
	if p, err := strconv.Atoi(ef.Get("OSCAR_HTTPS_PORT", "443")); err == nil && p >= 1 && p <= 65535 {
		port = p
	}
	if err := m.initializeTLS(ctx, tlsDir, hostname, port, opts); err != nil {
		return fmt.Errorf("TLS provisioning failed: %w", err)
	}
	if opts.AddHostsEntry && !opts.SkipHostsEntry {
		if _, err := SyncHostsEntry(m.HostsFilePath, hostname); err != nil {
			return fmt.Errorf("failed to update hosts file for %s: %w", hostname, err)
		}
	}
	_, _ = SyncLocalFirefoxTLSPolicy(ctx, FirefoxPolicyOptions{
		TLSDir:      tlsDir,
		Hostname:    hostname,
		Port:        port,
		PoliciesDir: m.FirefoxPoliciesDir,
	})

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
	const pgCheckpointCmd = `IFS= read -r PGPASSWORD </run/secrets/postgres_bootstrap_password && export PGPASSWORD && exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis -c 'CHECKPOINT;'`
	var checkpointErr error
	if psOut, _, psErr := m.Runner.Compose(ctx, nil, nil, "ps", "--status", "running", "postgres"); psErr == nil && strings.Contains(psOut, "postgres") {
		if _, stderr, err := m.Runner.ComposeExec(ctx, "postgres", nil, "sh", "-eu", "-c", pgCheckpointCmd); err != nil {
			detail := strings.TrimSpace(stderr)
			if detail != "" {
				checkpointErr = fmt.Errorf("PostgreSQL CHECKPOINT failed: %w (%s)", err, detail)
			} else {
				checkpointErr = fmt.Errorf("PostgreSQL CHECKPOINT failed: %w", err)
			}
		}
	}
	_, _, stopErr := m.Runner.Compose(ctx, nil, nil, "stop")
	if stopErr != nil && checkpointErr != nil {
		return fmt.Errorf("%v; docker compose stop also failed: %w", checkpointErr, stopErr)
	}
	if stopErr != nil {
		return stopErr
	}
	return checkpointErr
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

// RefreshTLS renews or imports the deployment TLS certificate with full parity to oscar-setup.{sh,ps1}:
//   - Fail-fast validation of --tls-mode, --certificate/--private-key, and --rotate-key + import
//   - CA-issued certificate guard (never overwrites an external CA cert unless explicit --tls-mode)
//   - Atomic tls/* snapshot & in-place rollback on failure
//   - Preserves leaf server.key & SPKI SHA-256 on planned self-signed renewal unless RotateKey=true
//   - Writes server.crt in-place without unlinking its inode (for live Docker file-secret mounts)
//   - Updates .env OSCAR_HOSTNAME, Linux Firefox Enterprise CA policy, and /etc/hosts
//   - Recreates running gateway container (`compose up -d --force-recreate --no-deps ... gateway`)
func (m *Manager) RefreshTLS(ctx context.Context, opts RefreshTLSOptions) (*RefreshTLSResult, error) {
	dir := m.Runner.ReleaseDir
	lock, err := runtime.AcquireDeployLock(filepath.Join(dir, ".locks"), "lifecycle", 10*time.Second)
	if err != nil {
		return nil, err
	}
	defer lock.Release()

	tlsMode, explicit, err := validateTLSModeFlags(opts.TLSMode, opts.TLSModeExplicit, opts.CertificatePath, opts.PrivateKeyPath, opts.RotateKey)
	if err != nil {
		return nil, err
	}
	if opts.AddHostsEntry && opts.SkipHostsEntry {
		return nil, errors.New("--add-hosts-entry and --skip-hosts-entry cannot be combined")
	}

	envPath := filepath.Join(dir, ".env")
	if _, err := os.Stat(envPath); errors.Is(err, os.ErrNotExist) {
		return nil, errors.New("run init before refreshing the TLS certificate (.env not found)")
	}
	ef, err := runtime.LoadEnvFile(envPath)
	if err != nil {
		return nil, err
	}

	hostname := strings.TrimSpace(opts.Hostname)
	if hostname == "" {
		hostname = ef.Get("OSCAR_HOSTNAME", "oscar.local")
	}
	if err := oscartls.ValidateHostname(hostname); err != nil {
		return nil, fmt.Errorf("invalid hostname or IP address %q: %w", hostname, err)
	}

	port := 443
	if p, err := strconv.Atoi(ef.Get("OSCAR_HTTPS_PORT", "443")); err == nil && p >= 1 && p <= 65535 {
		port = p
	}

	resolvedSANs, err := m.resolveTLSSANs(ctx, hostname, opts.ExtraSANs, tlsMode, opts.NoAutoNetworkSANs)
	if err != nil {
		return nil, err
	}

	now := m.now()
	tlsDir := filepath.Join(dir, "tls")

	// Protect external CA-issued certificates BEFORE mutating .env or touching tls/ files.
	if !explicit {
		insp, ierr := oscartls.InspectTLSWithSANs(tlsDir, resolvedSANs, now)
		if ierr != nil {
			return nil, fmt.Errorf("existing TLS certificate could not be parsed (%v). Import a replacement with --tls-mode import --certificate FILE --private-key FILE or pass --tls-mode self-signed explicitly", ierr)
		}
		if insp.Origin == "ca-issued" {
			issuer := insp.Issuer
			if issuer == "" {
				issuer = "unknown"
			}
			if opts.RotateKey {
				return nil, fmt.Errorf("existing TLS certificate is CA-issued (issuer: %s); refusing to rotate private key automatically. Renew with '--tls-mode import --certificate FILE --private-key FILE' or pass '--tls-mode self-signed' explicitly", issuer)
			}
			if insp.Expired || !insp.KeyMatchesCert {
				var problems []string
				if insp.Expired {
					problems = append(problems, fmt.Sprintf("certificate is expired (notAfter: %s)", insp.NotAfter.Format(time.RFC3339)))
				}
				if !insp.KeyMatchesCert {
					problems = append(problems, "certificate public key does not match tls/server.key")
				}
				return nil, fmt.Errorf("existing CA-issued TLS certificate (issuer: %s) cannot be preserved because %s. Refusing to overwrite a CA-issued certificate automatically. Renew with '--tls-mode import --certificate FILE --private-key FILE', or pass '--tls-mode self-signed' explicitly to revert to a self-signed certificate", issuer, strings.Join(problems, "; "))
			}
			var warnings []string
			if len(insp.MissingSANs) > 0 {
				warnings = append(warnings, "Existing CA-issued TLS certificate does not cover requested SAN(s): "+strings.Join(insp.MissingSANs, ", "))
			}
			msg := fmt.Sprintf("Existing TLS certificate is CA-issued (issuer: %s, expires: %s); preserving it untouched.", issuer, insp.NotAfter.Format(time.RFC3339))
			return &RefreshTLSResult{
				Inspection:   insp,
				Hostname:     hostname,
				ResolvedSANs: resolvedSANs,
				PreservedCA:  true,
				Warnings:     warnings,
				Message:      msg,
			}, nil
		}
	}

	// Snapshot tls/* (server.{crt,key}, local-ca.{crt,key}) so any error rolls back atomically.
	snap, err := snapshotTLSDir(tlsDir)
	if err != nil {
		return nil, err
	}
	defer snap.Cleanup()

	var info *oscartls.CertInspection
	var refreshErr error
	switch tlsMode {
	case "import":
		info, refreshErr = oscartls.ImportTLS(tlsDir, opts.CertificatePath, opts.PrivateKeyPath, resolvedSANs, now)
	case "self-signed":
		info, refreshErr = oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
			TLSDir:     tlsDir,
			CommonName: hostname,
			SANs:       resolvedSANs,
			RotateKey:  opts.RotateKey,
			Now:        now,
		})
	default:
		refreshErr = fmt.Errorf("unsupported TLS mode: %s", tlsMode)
	}
	if refreshErr != nil {
		if rerr := snap.Restore(); rerr != nil {
			return nil, fmt.Errorf("failed to refresh TLS certificate (%w); rollback also encountered error: %v", refreshErr, rerr)
		}
		return nil, fmt.Errorf("failed to refresh TLS certificate; restored previous certificate/key: %w", refreshErr)
	}

	// Only persist OSCAR_HOSTNAME after the certificate/key replacement succeeds and validates.
	if err := ef.Set("OSCAR_HOSTNAME", hostname); err != nil {
		return nil, err
	}
	if err := ef.SaveAtomic(); err != nil {
		return nil, err
	}

	var warnings []string
	firefoxSynced, ffErr := SyncLocalFirefoxTLSPolicy(ctx, FirefoxPolicyOptions{
		TLSDir:      tlsDir,
		Hostname:    hostname,
		Port:        port,
		PoliciesDir: m.FirefoxPoliciesDir,
	})
	if ffErr != nil {
		warnings = append(warnings, fmt.Sprintf("Firefox TLS policy sync warning: %v", ffErr))
	}

	hostsUpdated := false
	if !opts.SkipHostsEntry {
		shouldAttemptHosts := opts.AddHostsEntry || m.HostsFilePath != "" || goruntime.GOOS == "windows" || os.Geteuid() == 0
		if shouldAttemptHosts {
			updated, herr := SyncHostsEntry(m.HostsFilePath, hostname)
			if herr != nil {
				if opts.AddHostsEntry {
					return nil, fmt.Errorf("TLS refreshed, but updating hosts file failed: %w", herr)
				}
				warnings = append(warnings, fmt.Sprintf("Hosts file sync warning: %v", herr))
			} else {
				hostsUpdated = updated
			}
		}
	}

	// Recreate running gateway container instead of `nginx -s reload` so new cert/key & mounts apply cleanly.
	gatewayRecreated := false
	if m.Runner != nil {
		psOut, psStderr, psErr := m.Runner.Compose(ctx, nil, nil, "ps", "--status", "running", "gateway")
		if psErr != nil {
			detail := strings.TrimSpace(psStderr)
			if detail == "" {
				detail = psErr.Error()
			}
			warnings = append(warnings, fmt.Sprintf("Could not check running gateway container (%s); if OSCAR is running, recreate gateway ('docker compose up -d --force-recreate --no-deps gateway') so the updated certificate takes effect.", detail))
		} else if strings.Contains(psOut, "gateway") {
			if _, _, upErr := m.Runner.Compose(ctx, nil, nil, "up", "-d", "--force-recreate", "--no-deps", "--no-build", "--pull", "never", "--wait", "gateway"); upErr != nil {
				return nil, fmt.Errorf("TLS certificate refreshed, but gateway recreation failed: %w", upErr)
			}
			gatewayRecreated = true
		}
	}

	return &RefreshTLSResult{
		Inspection:       info,
		Hostname:         hostname,
		ResolvedSANs:     resolvedSANs,
		PreservedCA:      false,
		GatewayRecreated: gatewayRecreated,
		HostsUpdated:     hostsUpdated,
		FirefoxSynced:    firefoxSynced,
		Warnings:         warnings,
		Message:          fmt.Sprintf("TLS certificate refreshed for %s.", hostname),
	}, nil
}

func (m *Manager) initializeTLS(ctx context.Context, tlsDir, hostname string, port int, opts InitOptions) error {
	_ = port
	tlsMode, explicit, err := validateTLSModeFlags(opts.TLSMode, opts.TLSModeExplicit, opts.CertificatePath, opts.PrivateKeyPath, opts.RotateKey)
	if err != nil {
		return err
	}
	if err := oscartls.ValidateHostname(hostname); err != nil {
		return fmt.Errorf("invalid hostname or IP address %q: %w", hostname, err)
	}
	resolvedSANs, err := m.resolveTLSSANs(ctx, hostname, opts.TLSSANs, tlsMode, opts.NoAutoNetworkSANs)
	if err != nil {
		return err
	}

	certPath := filepath.Join(tlsDir, oscartls.ServerCertFile)
	keyPath := filepath.Join(tlsDir, oscartls.ServerKeyFile)
	_, certStatErr := os.Lstat(certPath)
	_, keyStatErr := os.Lstat(keyPath)
	certExists := certStatErr == nil
	keyExists := keyStatErr == nil

	if certExists != keyExists {
		return errors.New("TLS setup is incomplete: remove the partial certificate/key pair or provide both files")
	}

	now := m.now()
	generateTLS := !certExists || (explicit && tlsMode == "import")

	if certExists && keyExists && tlsMode == "self-signed" {
		insp, ierr := oscartls.InspectTLSWithSANs(tlsDir, resolvedSANs, now)
		if ierr != nil {
			if explicit {
				_ = os.Remove(certPath)
				_ = os.Remove(keyPath)
				generateTLS = true
			} else {
				return fmt.Errorf("existing TLS certificate could not be parsed (%v). Import a valid CA certificate (--tls-mode import --certificate FILE --private-key FILE) or pass --tls-mode self-signed explicitly to replace it", ierr)
			}
		} else if insp.Expired {
			switch {
			case insp.Origin == "self-signed":
				// Expired self-signed cert: regenerate preserving server.key unless RotateKey is requested.
				generateTLS = true
			case explicit:
				_ = os.Remove(certPath)
				_ = os.Remove(keyPath)
				generateTLS = true
			default:
				issuer := insp.Issuer
				if issuer == "" {
					issuer = "unknown"
				}
				return fmt.Errorf("existing CA-issued TLS certificate (issuer: %s, notAfter: %s) has expired. Refusing to replace it silently with a self-signed certificate. Renew via '--tls-mode import --certificate FILE --private-key FILE' or pass '--tls-mode self-signed' explicitly to revert", issuer, insp.NotAfter.Format(time.RFC3339))
			}
		} else if insp.Origin == "ca-issued" && explicit {
			_ = os.Remove(certPath)
			_ = os.Remove(keyPath)
			generateTLS = true
		}
	}

	if !generateTLS {
		// Validate existing cert/key match before continuing.
		insp, err := oscartls.InspectTLSWithSANs(tlsDir, resolvedSANs, now)
		if err != nil {
			return err
		}
		if !insp.KeyMatchesCert {
			return errors.New("existing TLS certificate and private key do not match")
		}
		return nil
	}

	if tlsMode == "import" {
		_, err := oscartls.ImportTLS(tlsDir, opts.CertificatePath, opts.PrivateKeyPath, resolvedSANs, now)
		return err
	}
	_, err = oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: hostname,
		SANs:       resolvedSANs,
		RotateKey:  opts.RotateKey,
		Now:        now,
	})
	return err
}

func (m *Manager) now() time.Time {
	if m.NowFunc != nil {
		return m.NowFunc().UTC()
	}
	return time.Now().UTC()
}

func (m *Manager) resolveTLSSANs(ctx context.Context, primary string, extra []string, tlsMode string, noAutoNetwork bool) ([]string, error) {
	seen := map[string]struct{}{}
	var out []string
	add := func(raw string) error {
		v := strings.TrimSpace(raw)
		if v == "" {
			return nil
		}
		if err := oscartls.ValidateHostname(v); err != nil {
			return fmt.Errorf("invalid TLS subject alternative name %q: %w", v, err)
		}
		key := strings.ToLower(v)
		if _, ok := seen[key]; ok {
			return nil
		}
		seen[key] = struct{}{}
		out = append(out, v)
		return nil
	}
	if err := add(primary); err != nil {
		return nil, err
	}
	for _, item := range extra {
		for _, part := range strings.Split(item, ",") {
			if err := add(part); err != nil {
				return nil, err
			}
		}
	}
	if tlsMode == "self-signed" && !noAutoNetwork {
		var discovered []string
		if m.DiscoverNetworkSANsFunc != nil {
			discovered = m.DiscoverNetworkSANsFunc(ctx)
		} else {
			discovered = oscartls.DiscoverNetworkSANs(ctx, oscartls.NetworkDiscoveryOptions{})
		}
		for _, d := range discovered {
			_ = add(d)
		}
	}
	return out, nil
}

func validateTLSModeFlags(mode string, explicit bool, certPath, keyPath string, rotateKey bool) (effectiveMode string, isExplicit bool, err error) {
	m := strings.ToLower(strings.TrimSpace(mode))
	isExplicit = explicit || m != ""
	if m == "" {
		m = "self-signed"
	}
	if m != "self-signed" && m != "import" {
		return "", false, fmt.Errorf("unsupported --tls-mode %q (expected self-signed or import)", mode)
	}
	if (strings.TrimSpace(certPath) != "" || strings.TrimSpace(keyPath) != "") && m != "import" {
		return "", false, errors.New("--certificate and --private-key require --tls-mode import")
	}
	if rotateKey && m == "import" {
		return "", false, errors.New("--rotate-key cannot be used with --tls-mode import (provide the replacement key via --private-key)")
	}
	if m == "import" && (strings.TrimSpace(certPath) == "" || strings.TrimSpace(keyPath) == "") {
		return "", false, errors.New("--tls-mode import requires both --certificate and --private-key")
	}
	return m, isExplicit, nil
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
