// Package lifecycle implements OSCAR's core host deployment lifecycle commands:
// init, upgrade (4.0.0+ in-place, fail-closed pre-4.0), check, verify,
// start, stop, restart, status, logs, refresh-tls, reset-admin-password,
// support-bundle, and site-reference.
package lifecycle

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"
	goruntime "runtime"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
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
	Inspection           *oscartls.CertInspection `json:"inspection"`
	Hostname             string                   `json:"hostname"`
	HTTPSPort            int                      `json:"httpsPort"`
	TLSMode              string                   `json:"tlsMode"`
	ResolvedSANs         []string                 `json:"resolvedSans,omitempty"`
	TrustCertPath        string                   `json:"trustCertPath,omitempty"`
	TrustCertFingerprint string                   `json:"trustCertFingerprint,omitempty"`
	PreservedCA          bool                     `json:"preservedCa"`
	GatewayRecreated     bool                     `json:"gatewayRecreated"`
	HostsUpdated         bool                     `json:"hostsUpdated"`
	FirefoxSynced        bool                     `json:"firefoxSynced"`
	Warnings             []string                 `json:"warnings,omitempty"`
	Message              string                   `json:"message"`
}

// Manager coordinates lifecycle actions against a physical OSCAR release directory.
type Manager struct {
	Runner *runtime.Runner
	// Optional host/clock/privilege overrides used by unit tests (zero values use real host defaults).
	NowFunc                 func() time.Time
	DiscoverNetworkSANsFunc func(ctx context.Context) []string
	IsAdminFunc             func() bool
	AllowDarwinTest         bool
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

// RefreshTLS renews or imports the deployment TLS certificate with full parity to oscar-setup.{sh,ps1}:
//   - Fail-fast validation of --tls-mode, --certificate/--private-key, and --rotate-key + import BEFORE admin check
//   - Admin / root privilege check, supported-host check, path-safety, configured & managed .env binding checks
//   - CA-issued certificate guard (never overwrites an external CA cert unless explicit --tls-mode)
//   - In-memory tls/* rollback snapshot (zero private keys in %TEMP%) & in-place inode-preserving restore
//   - Preserves leaf server.key & SPKI SHA-256 on planned self-signed renewal unless RotateKey=true
//   - Writes server.crt in-place without unlinking its inode (for live Docker file-secret mounts)
//   - Enforces Windows H-9 docker-users RX ACLs on tls/, updates .env OSCAR_HOSTNAME, Linux Firefox CA policy, and hosts
//   - Recreates running gateway container (`compose up -d --force-recreate --no-deps ... gateway`)
func (m *Manager) RefreshTLS(ctx context.Context, opts RefreshTLSOptions) (*RefreshTLSResult, error) {
	// Ordering invariant: flag fail-fast validation MUST run BEFORE admin check (oscar-setup.ps1:2881-2887).
	tlsMode, explicit, err := validateTLSModeFlags(opts.TLSMode, opts.TLSModeExplicit, opts.CertificatePath, opts.PrivateKeyPath, opts.RotateKey)
	if err != nil {
		return nil, err
	}
	if opts.AddHostsEntry && opts.SkipHostsEntry {
		return nil, errors.New("--add-hosts-entry and --skip-hosts-entry cannot be combined")
	}

	if err := m.AssertAdmin(); err != nil {
		return nil, err
	}
	if err := m.AssertSupportedHost(); err != nil {
		return nil, err
	}
	if err := m.AssertDeploymentPathsSafe(); err != nil {
		return nil, err
	}

	dir := m.Runner.ReleaseDir
	envPath := filepath.Join(dir, ".env")
	if _, err := os.Stat(envPath); errors.Is(err, os.ErrNotExist) {
		return nil, errors.New("run init before refreshing the TLS certificate (.env not found)")
	}
	if !m.IsConfigured() {
		return nil, errors.New("run init before refreshing the TLS certificate (required deployment secrets or TLS files are missing)")
	}
	if err := m.AssertManagedEnvironmentBindings(); err != nil {
		return nil, err
	}

	lock, err := runtime.AcquireDeployLock(filepath.Join(dir, ".locks"), "lifecycle", 10*time.Second)
	if err != nil {
		return nil, err
	}
	defer lock.Release()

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
				HTTPSPort:    port,
				TLSMode:      tlsMode,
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

	// Enforce Windows H-9 NTFS DACLs (docker-users:RX on tls/ & mounted certs, None on host-only local-ca.key).
	if err := protectTLSDirACLs(tlsDir); err != nil {
		return nil, err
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

	trustCertPath := filepath.Join(tlsDir, oscartls.ServerCertFile)
	if tlsMode == "self-signed" {
		localCAPath := filepath.Join(tlsDir, oscartls.LocalCACertFile)
		if fi, err := os.Lstat(localCAPath); err == nil && fi.Mode().IsRegular() {
			trustCertPath = localCAPath
		}
	}
	trustFP, _ := oscartls.CertSHA256FingerprintColon(trustCertPath)

	return &RefreshTLSResult{
		Inspection:           info,
		Hostname:             hostname,
		HTTPSPort:            port,
		TLSMode:              tlsMode,
		ResolvedSANs:         resolvedSANs,
		TrustCertPath:        trustCertPath,
		TrustCertFingerprint: trustFP,
		PreservedCA:          false,
		GatewayRecreated:     gatewayRecreated,
		HostsUpdated:         hostsUpdated,
		FirefoxSynced:        firefoxSynced,
		Warnings:             warnings,
		Message:              fmt.Sprintf("TLS certificate refreshed for %s.", hostname),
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

func protectTLSDirACLs(tlsDir string) error {
	if goruntime.GOOS != "windows" {
		return nil
	}
	if err := runtime.ProtectSecretPath(tlsDir, "RX"); err != nil {
		return err
	}
	for _, f := range []string{oscartls.ServerCertFile, oscartls.ServerKeyFile, oscartls.LocalCACertFile} {
		p := filepath.Join(tlsDir, f)
		if _, err := os.Lstat(p); err == nil {
			if err := runtime.ProtectSecretPath(p, "RX"); err != nil {
				return err
			}
		}
	}
	caKey := filepath.Join(tlsDir, oscartls.LocalCAKeyFile)
	if _, err := os.Lstat(caKey); err == nil {
		if err := runtime.ProtectSecretPath(caKey, "None"); err != nil {
			return err
		}
	}
	return nil
}

// FormatClientAccessInstructions renders client trust & URL guidance matching
// print_client_access_instructions (oscar-setup.sh:434-462 / oscar-setup.ps1:610-635).
func FormatClientAccessInstructions(res *RefreshTLSResult) string {
	if res == nil {
		return ""
	}
	port := res.HTTPSPort
	if port <= 0 {
		port = 443
	}
	var b strings.Builder
	b.WriteString("\nOSCAR client URLs covered by this certificate:\n")
	for _, san := range res.ResolvedSANs {
		host := san
		if ip := net.ParseIP(san); ip != nil && ip.To4() == nil {
			host = "[" + san + "]"
		}
		fmt.Fprintf(&b, "  https://%s:%d/\n", host, port)
	}
	trustBase := filepath.Base(res.TrustCertPath)
	if res.TLSMode == "self-signed" {
		if trustBase == oscartls.LocalCACertFile {
			fmt.Fprintf(&b, "LAN/Tailscale clients must trust the local Root CA certificate: %s\n", res.TrustCertPath)
		} else {
			fmt.Fprintf(&b, "LAN/Tailscale clients must trust the public certificate: %s\n", res.TrustCertPath)
		}
	} else {
		fmt.Fprintf(&b, "LAN/Tailscale clients must trust the imported certificate issuer chain presented by: %s\n", res.TrustCertPath)
	}
	if res.TrustCertFingerprint != "" {
		fmt.Fprintf(&b, "Verify before trusting: %s\n", res.TrustCertFingerprint)
	}
	if trustBase == oscartls.LocalCACertFile {
		b.WriteString("Copy only local-ca.crt to clients; never copy tls/local-ca.key or tls/server.key.\n")
	} else {
		b.WriteString("Copy only server.crt to clients; never copy tls/server.key.\n")
	}
	b.WriteString("DNS names must resolve to this host on each client. Direct IP URLs require that IP in the list above.\n")
	fmt.Fprintf(&b, "The gateway listens on host interfaces. Permit inbound TCP %d only from approved LAN/Tailscale clients; permit TCP 80 only when the hostname redirect is required.\n", port)
	return b.String()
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
