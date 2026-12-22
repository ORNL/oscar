// Package remoteaccess implements OSCAR's Headscale / WireGuard Zero-Trust
// remote-access sidecar administration (oscar-remote-access.{sh,ps1} parity).
//
// Security & operational invariants:
//   - Rejects symlinks / NTFS reparse points on remote-access/, state/, tunnel.env,
//     tunnel-auth-key.txt, and incoming --auth-key-file (O_NOFOLLOW, 64 KiB cap).
//   - Validates and trims replacement auth keys BEFORE wiping state/node or
//     tailscaled.state in BOTH enable and rotate-key (fdc42a1).
//   - Zero world-writable/readable fallbacks on Unix (b6627c6): 0700 state/,
//     0400 tunnel-auth-key.txt (best-effort chown 10002:10002), 0600 tunnel.env.
//   - Enforces Windows H-9 NTFS DACLs via runtime.ProtectSecretPath (791ab79).
//   - Honors OSCAR_STORAGE_TEST_MODE=1 (unless OSCAR_REMOTE_ACCESS_TEST_ALLOW=1).
//   - Label-based stop-if-enabled works even without tunnel.env (PR #244).
//   - Retries Windows Docker Desktop non-interactive builds with an ephemeral
//     anonymous --config + DOCKER_BUILDKIT=0 (03ba4cf), and retains preloaded
//     offline tunnel images when registry is unreachable.
package remoteaccess

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	maxAuthKeyBytes = 65536
	maxConfigBytes  = 65536
	tunnelUID       = 10002
	tunnelGID       = 10002
)

var (
	domainRe      = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$`)
	serviceSlugRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)
	loginURLRe    = regexp.MustCompile(`^https?://[A-Za-z0-9._:-]+(/.*)?$`)
)

// Config represents the exact 6-key <storageRoot>/remote-access/tunnel.env contract.
type Config struct {
	Enabled     bool   `json:"enabled"`
	Domain      string `json:"domain"`
	Service     string `json:"service"`
	LoginURL    string `json:"loginUrl"`
	AuthKeyFile string `json:"authKeyFile"`
	StateDir    string `json:"stateDir"`
}

// EnableOptions holds parameters for `remote-access enable|configure`.
type EnableOptions struct {
	Domain      string
	Service     string
	AuthKeyFile string
	LoginURL    string
}

// EnableResult reports the enabled service URLs.
type EnableResult struct {
	Domain           string `json:"domain"`
	Service          string `json:"service"`
	LoginURL         string `json:"loginUrl"`
	PublicServiceURL string `json:"publicServiceUrl"`
	SandboxURL       string `json:"sandboxServiceUrl"`
}

// Status reports remote-access configuration and live container / mesh telemetry.
type Status struct {
	Configured         bool   `json:"configured"`
	Enabled            bool   `json:"enabled"`
	Domain             string `json:"domain,omitempty"`
	Service            string `json:"service,omitempty"`
	LoginURL           string `json:"loginUrl,omitempty"`
	PublicServiceURL   string `json:"publicServiceUrl,omitempty"`
	SandboxServiceURL  string `json:"sandboxServiceUrl,omitempty"`
	ContainerLine      string `json:"containerLine,omitempty"`
	ContainerRunning   bool   `json:"containerRunning"`
	WireGuardMeshState string `json:"wireGuardMeshStatus,omitempty"`
}

// LogsOptions configures `remote-access logs`.
type LogsOptions struct {
	Tail   string
	Follow bool
}

// Manager operates Headscale/WireGuard remote-access sidecar configuration and lifecycle.
type Manager struct {
	ReleaseDir string
	Runner     *oscarRt.Runner
	// Stdout and Stderr receive human progress / warning lines (optional).
	Stdout io.Writer
	Stderr io.Writer
	// SkipSandboxHook disables best-effort oscar-sandbox.{sh,ps1} poll-bridge in unit tests.
	SkipSandboxHook bool
	// ForceWindowsDesktopRetryTest forces the Windows Docker Desktop anon-config retry branch in tests.
	ForceWindowsDesktopRetryTest bool
}

// NewManager creates a remote-access Manager bound to releaseDir.
func NewManager(releaseDir string, r *oscarRt.Runner) *Manager {
	return &Manager{
		ReleaseDir: releaseDir,
		Runner:     r,
		Stdout:     io.Discard,
		Stderr:     io.Discard,
	}
}

// IsTestModeSuppressed enforces OSCAR_STORAGE_TEST_MODE=1 unless OSCAR_REMOTE_ACCESS_TEST_ALLOW=1.
func IsTestModeSuppressed() bool {
	return os.Getenv("OSCAR_STORAGE_TEST_MODE") == "1" && os.Getenv("OSCAR_REMOTE_ACCESS_TEST_ALLOW") != "1"
}

// ValidateDomain validates a Headscale/WireGuard hub domain name.
func ValidateDomain(domain string) error {
	if strings.TrimSpace(domain) == "" {
		return errors.New("--domain is required")
	}
	if !domainRe.MatchString(domain) {
		return fmt.Errorf("invalid Hub domain: %s", domain)
	}
	return nil
}

// ValidateServiceSlug validates a site slug (1-63 lowercase letters, digits, or hyphens).
func ValidateServiceSlug(service string) error {
	if strings.TrimSpace(service) == "" {
		return errors.New("--service is required")
	}
	if !serviceSlugRe.MatchString(service) {
		return fmt.Errorf("service name must be 1-63 lowercase letters, digits, or hyphens: %s", service)
	}
	return nil
}

// ValidateLoginURL validates an http(s) Headscale/Tailscale control-plane URL.
func ValidateLoginURL(loginURL string) error {
	if !loginURLRe.MatchString(loginURL) {
		return fmt.Errorf("invalid --login-url: %s", loginURL)
	}
	return nil
}

// ValidateTail validates `--tail` (non-negative integer or "all", rejecting flag injection).
func ValidateTail(tail string) (string, error) {
	t := strings.TrimSpace(tail)
	if t == "" {
		return "200", nil
	}
	if strings.EqualFold(t, "all") {
		return "all", nil
	}
	if strings.HasPrefix(t, "-") {
		return "", fmt.Errorf("invalid --tail value: %s", tail)
	}
	n, err := strconv.Atoi(t)
	if err != nil || n < 0 {
		return "", fmt.Errorf("invalid --tail value (expected non-negative integer or 'all'): %s", tail)
	}
	return strconv.Itoa(n), nil
}

// ReadAndTrimAuthKey safely reads a regular, non-symlink auth key file (<= 64 KiB),
// strips whitespace (\r, \n, space, tab), and fails if empty.
func ReadAndTrimAuthKey(path string) (string, error) {
	if strings.TrimSpace(path) == "" {
		return "", errors.New("--auth-key-file is required")
	}
	raw, err := oscarRt.ReadRegularFileBounded(path, maxAuthKeyBytes)
	if err != nil {
		return "", fmt.Errorf("auth key file must be a non-empty regular file (%s): %w", path, err)
	}
	cleaned := stripKeyWhitespace(string(raw))
	if cleaned == "" {
		return "", errors.New("auth key file contained only whitespace")
	}
	return cleaned, nil
}

func stripKeyWhitespace(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\r', '\n', ' ', '\t':
			continue
		default:
			b.WriteByte(s[i])
		}
	}
	return b.String()
}

// ResolveDir returns <storageRoot>/remote-access matching oscar-remote-access.{sh,ps1}.
func (m *Manager) ResolveDir() string {
	return filepath.Join(oscarRt.ResolveStorageRoot(m.ReleaseDir), "remote-access")
}

// ConfigPath returns <storageRoot>/remote-access/tunnel.env.
func (m *Manager) ConfigPath() string {
	return filepath.Join(m.ResolveDir(), "tunnel.env")
}

// LoadConfig reads and parses tunnel.env safely (O_NOFOLLOW, 64 KiB cap).
func (m *Manager) LoadConfig() (Config, bool, error) {
	cfgPath := m.ConfigPath()
	if _, err := os.Lstat(cfgPath); errors.Is(err, os.ErrNotExist) {
		return Config{}, false, nil
	}
	raw, err := oscarRt.ReadRegularFileBounded(cfgPath, maxConfigBytes)
	if err != nil {
		return Config{}, false, err
	}
	kv := parseKV(string(raw))
	raDir := m.ResolveDir()
	cfg := Config{
		Enabled:     kv["TUNNEL_ENABLED"] == "true",
		Domain:      kv["TUNNEL_DOMAIN"],
		Service:     kv["TUNNEL_SERVICE"],
		LoginURL:    kv["TUNNEL_LOGIN_URL"],
		AuthKeyFile: kv["TUNNEL_AUTH_KEY_FILE"],
		StateDir:    kv["TUNNEL_STATE_DIR"],
	}
	if cfg.LoginURL == "" && cfg.Domain != "" {
		cfg.LoginURL = "https://vpn." + cfg.Domain
	}
	if cfg.AuthKeyFile == "" {
		cfg.AuthKeyFile = filepath.Join(raDir, "tunnel-auth-key.txt")
	}
	if cfg.StateDir == "" {
		cfg.StateDir = filepath.Join(raDir, "state")
	}
	return cfg, true, nil
}

func (m *Manager) writeConfig(cfg Config) error {
	cfgPath := m.ConfigPath()
	keyLine := cfg.AuthKeyFile
	stateLine := cfg.StateDir
	if runtime.GOOS == "windows" {
		keyLine = filepath.ToSlash(keyLine)
		stateLine = filepath.ToSlash(stateLine)
	}
	enabledStr := "false"
	if cfg.Enabled {
		enabledStr = "true"
	}
	content := strings.Join([]string{
		"TUNNEL_ENABLED=" + enabledStr,
		"TUNNEL_DOMAIN=" + cfg.Domain,
		"TUNNEL_SERVICE=" + cfg.Service,
		"TUNNEL_LOGIN_URL=" + cfg.LoginURL,
		"TUNNEL_AUTH_KEY_FILE=" + keyLine,
		"TUNNEL_STATE_DIR=" + stateLine,
	}, "\n") + "\n"
	if err := oscarRt.AtomicWriteFile(cfgPath, []byte(content), 0o600); err != nil {
		return err
	}
	return oscarRt.ProtectSecretPath(cfgPath, "None")
}

func (m *Manager) releaseEnvValue(key, def string) string {
	ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env"))
	if err != nil {
		return def
	}
	return ef.Get(key, def)
}

func (m *Manager) warnf(format string, args ...any) {
	if m.Stderr != nil {
		fmt.Fprintf(m.Stderr, format, args...)
	}
}

func (m *Manager) printf(format string, args ...any) {
	if m.Stdout != nil {
		fmt.Fprintf(m.Stdout, format, args...)
	}
}

func (m *Manager) ensureStateDirPermissions(raDir, stateDir string) error {
	if err := oscarRt.CheckPathIsSafeDir(raDir); err != nil {
		return fmt.Errorf("remote-access directory unsafe: %w", err)
	}
	if err := os.MkdirAll(raDir, 0o700); err != nil {
		return err
	}
	_ = os.Chmod(raDir, 0o700)
	if err := oscarRt.ProtectSecretPath(raDir, "RX"); err != nil {
		return err
	}

	if err := oscarRt.CheckPathIsSafeDir(stateDir); err != nil {
		return fmt.Errorf("remote-access state directory unsafe: %w", err)
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return err
	}
	_ = os.Chmod(stateDir, 0o700)
	if runtime.GOOS != "windows" {
		// L-2 invariant (b6627c6): NEVER fall back to 0777 on chown EPERM.
		if err := oscarRt.ChownBestEffort(stateDir, tunnelUID, tunnelGID); err != nil {
			m.warnf("WARNING: Could not chown %s to %d:%d (%v); retaining 0700 permissions.\n", stateDir, tunnelUID, tunnelGID, err)
		}
	}
	if err := oscarRt.ProtectSecretPath(stateDir, "F"); err != nil {
		return err
	}
	return nil
}

func (m *Manager) writeAuthKeyDest(keyDest, cleanedKey string) error {
	if err := oscarRt.CheckPathIsSafeFile(keyDest); err != nil {
		return fmt.Errorf("tunnel auth key path unsafe: %w", err)
	}
	// Clear read-only attribute before replacing existing 0400 file.
	if _, err := os.Lstat(keyDest); err == nil {
		_ = os.Chmod(keyDest, 0o600)
	}
	if err := oscarRt.AtomicWriteFile(keyDest, []byte(cleanedKey), 0o400); err != nil {
		return err
	}
	if runtime.GOOS != "windows" {
		// L-2 invariant (b6627c6): NEVER weaken to 0644 on chown EPERM.
		if err := oscarRt.ChownBestEffort(keyDest, tunnelUID, tunnelGID); err != nil {
			m.warnf("WARNING: Could not chown %s to %d:%d (%v); retaining 0400 permissions.\n", keyDest, tunnelUID, tunnelGID, err)
		}
		_ = os.Chmod(keyDest, 0o400)
	}
	return oscarRt.ProtectSecretPath(keyDest, "RX")
}

func (m *Manager) wipeNodeState(stateDir string) error {
	if err := oscarRt.CheckPathIsSafeDir(stateDir); err != nil {
		return fmt.Errorf("remote-access state directory unsafe: %w", err)
	}
	for _, leaf := range []string{"node", "tailscaled.state"} {
		p := filepath.Join(stateDir, leaf)
		if fi, err := os.Lstat(p); err == nil {
			if fi.Mode()&os.ModeSymlink != 0 {
				return fmt.Errorf("refusing symlink in remote-access state: %s", p)
			}
			if err := os.RemoveAll(p); err != nil {
				return err
			}
		}
	}
	return nil
}

func (m *Manager) buildTunnelEnv(cfg Config) (map[string]string, error) {
	raDir := m.ResolveDir()
	keyFile := cfg.AuthKeyFile
	if keyFile == "" {
		keyFile = filepath.Join(raDir, "tunnel-auth-key.txt")
	}
	stateDir := cfg.StateDir
	if stateDir == "" {
		stateDir = filepath.Join(raDir, "state")
	}
	if err := m.ensureStateDirPermissions(raDir, stateDir); err != nil {
		return nil, err
	}
	if _, err := os.Lstat(keyFile); errors.Is(err, os.ErrNotExist) {
		if err := m.writeAuthKeyDest(keyFile, ""); err != nil {
			return nil, err
		}
	}
	loginURL := cfg.LoginURL
	if loginURL == "" && cfg.Domain != "" {
		loginURL = "https://vpn." + cfg.Domain
	}
	oscarVer := m.releaseEnvValue("OSCAR_VERSION", "local")
	if oscarVer == "" {
		oscarVer = "local"
	}
	oscarTZ := m.releaseEnvValue("OSCAR_TIMEZONE", "UTC")
	if oscarTZ == "" {
		oscarTZ = "UTC"
	}
	sandboxPort := strings.TrimSpace(os.Getenv("OSCAR_SANDBOX_PORT"))
	if sandboxPort == "" {
		sandboxPort = m.releaseEnvValue("OSCAR_SANDBOX_PORT", "8444")
	}
	if sandboxPort == "" {
		sandboxPort = "8444"
	}

	keyEnvVal := keyFile
	stateEnvVal := stateDir
	if runtime.GOOS == "windows" {
		keyEnvVal = filepath.ToSlash(keyFile)
		stateEnvVal = filepath.ToSlash(stateDir)
	}
	return map[string]string{
		"OSCAR_VERSION":        oscarVer,
		"OSCAR_TIMEZONE":       oscarTZ,
		"TUNNEL_DOMAIN":        cfg.Domain,
		"TUNNEL_SERVICE":       cfg.Service,
		"TUNNEL_LOGIN_URL":     loginURL,
		"TUNNEL_AUTH_KEY_FILE": keyEnvVal,
		"TUNNEL_STATE_DIR":     stateEnvVal,
		"OSCAR_WEBAUTHN_RP_ID": cfg.Domain,
		"OSCAR_SANDBOX_PORT":   sandboxPort,
	}, nil
}

func (m *Manager) runTunnelCompose(ctx context.Context, cfg Config, args ...string) (string, string, error) {
	if m.Runner == nil {
		return "", "", errors.New("docker runner is not initialized")
	}
	tunnelEnv, err := m.buildTunnelEnv(cfg)
	if err != nil {
		return "", "", err
	}
	return m.Runner.ComposeWithEnv(ctx, []string{"compose.yaml", "compose.tunnel.yaml"}, tunnelEnv, nil, args...)
}

// EnsureTunnelImage builds oscar-tunnel:<OSCAR_VERSION> when missing or forceRebuild=true,
// implementing Windows Docker Desktop non-interactive anonymous config retry (03ba4cf)
// and retaining preloaded local images when offline.
func (m *Manager) EnsureTunnelImage(ctx context.Context, forceRebuild bool) error {
	if m.Runner == nil {
		return errors.New("docker runner is not initialized")
	}
	ver := m.releaseEnvValue("OSCAR_VERSION", "local")
	if ver == "" {
		ver = "local"
	}
	tag := "oscar-tunnel:" + ver

	hadExisting := false
	if _, _, err := m.Runner.RunDocker(ctx, nil, "image", "inspect", tag); err == nil {
		hadExisting = true
	}
	if !forceRebuild && hadExisting {
		return nil
	}

	m.printf("Building %s...\n", tag)
	dockerfilePath := filepath.Join(m.ReleaseDir, "docker", "tunnel", "Dockerfile")
	_, _, buildErr := m.Runner.RunDocker(ctx, nil,
		"build",
		"--build-arg", "OSCAR_VERSION="+ver,
		"--tag", tag,
		"--file", dockerfilePath,
		m.ReleaseDir,
	)

	// 03ba4cf: Non-interactive Windows SSH / SYSTEM Scheduled Tasks cannot use Docker Desktop's
	// interactive desktop.exe credential helper. Retry with ephemeral anon config + DOCKER_BUILDKIT=0.
	shouldWinRetry := buildErr != nil && m.Runner.Backend != oscarRt.BackendWSLDistro && (runtime.GOOS == "windows" || m.ForceWindowsDesktopRetryTest)
	if shouldWinRetry {
		anonDir, mkErr := os.MkdirTemp("", "oscar-docker-anon-*")
		if mkErr == nil {
			defer os.RemoveAll(anonDir)
			if wErr := os.WriteFile(filepath.Join(anonDir, "config.json"), []byte(`{"credsStore":"","auths":{}}`), 0o600); wErr == nil {
				m.printf("Retrying %s build without interactive Docker Desktop credential helper...\n", tag)
				_, _, buildErr = m.Runner.RunDockerWithEnv(
					ctx,
					map[string]string{"DOCKER_BUILDKIT": "0"},
					nil,
					"--config", anonDir,
					"build",
					"--build-arg", "OSCAR_VERSION="+ver,
					"--tag", tag,
					"--file", "docker/tunnel/Dockerfile",
					".",
				)
			}
		}
	}

	if buildErr != nil {
		if hadExisting {
			m.warnf("WARNING: Could not rebuild %s (offline or registry unreachable); retaining existing local tunnel image.\n", tag)
			return nil
		}
		return fmt.Errorf("failed to build %s and no preloaded local image is available: %w", tag, buildErr)
	}
	return nil
}

// Enable configures and launches the Headscale/WireGuard remote-access sidecar.
func (m *Manager) Enable(ctx context.Context, opts EnableOptions) (EnableResult, error) {
	if IsTestModeSuppressed() {
		return EnableResult{}, nil
	}
	if err := ValidateDomain(opts.Domain); err != nil {
		return EnableResult{}, err
	}
	if err := ValidateServiceSlug(opts.Service); err != nil {
		return EnableResult{}, err
	}
	loginURL := strings.TrimSpace(opts.LoginURL)
	if loginURL == "" {
		loginURL = "https://vpn." + opts.Domain
	}
	if err := ValidateLoginURL(loginURL); err != nil {
		return EnableResult{}, err
	}

	// fdc42a1: Read & validate auth key BEFORE wiping any existing node state!
	cleanedKey, err := ReadAndTrimAuthKey(opts.AuthKeyFile)
	if err != nil {
		return EnableResult{}, err
	}

	raDir := m.ResolveDir()
	stateDir := filepath.Join(raDir, "state")
	keyDest := filepath.Join(raDir, "tunnel-auth-key.txt")

	if err := m.ensureStateDirPermissions(raDir, stateDir); err != nil {
		return EnableResult{}, err
	}
	if err := m.wipeNodeState(stateDir); err != nil {
		return EnableResult{}, err
	}
	if err := m.ensureStateDirPermissions(raDir, stateDir); err != nil {
		return EnableResult{}, err
	}
	if err := m.writeAuthKeyDest(keyDest, cleanedKey); err != nil {
		return EnableResult{}, err
	}

	cfg := Config{
		Enabled:     true,
		Domain:      opts.Domain,
		Service:     opts.Service,
		LoginURL:    loginURL,
		AuthKeyFile: keyDest,
		StateDir:    stateDir,
	}
	if err := m.writeConfig(cfg); err != nil {
		return EnableResult{}, err
	}

	if err := m.EnsureTunnelImage(ctx, true); err != nil {
		return EnableResult{}, err
	}
	m.removeStaleTunnelContainer(ctx)
	if _, _, err := m.runTunnelCompose(ctx, cfg, "up", "--detach", "--force-recreate", "--no-build", "tunnel"); err != nil {
		return EnableResult{}, err
	}
	m.triggerSandboxPollBridge(ctx)

	return EnableResult{
		Domain:           cfg.Domain,
		Service:          cfg.Service,
		LoginURL:         cfg.LoginURL,
		PublicServiceURL: fmt.Sprintf("https://%s.%s", cfg.Service, cfg.Domain),
		SandboxURL:       fmt.Sprintf("https://%s-sandbox.%s", cfg.Service, cfg.Domain),
	}, nil
}

// RotateKey replaces the enrollment auth key and resets node state cleanly.
// Validates replacement key BEFORE wiping state (fdc42a1).
func (m *Manager) RotateKey(ctx context.Context, authKeyFile string) error {
	if IsTestModeSuppressed() {
		return nil
	}
	// Validate the replacement key FIRST before checking or wiping any state (fdc42a1).
	cleanedKey, err := ReadAndTrimAuthKey(authKeyFile)
	if err != nil {
		return err
	}
	cfg, exists, err := m.LoadConfig()
	if err != nil {
		return err
	}
	if !exists {
		return errors.New("remote access is not configured yet. Run remote-access enable first")
	}

	raDir := m.ResolveDir()
	if err := m.ensureStateDirPermissions(raDir, cfg.StateDir); err != nil {
		return err
	}
	if err := m.wipeNodeState(cfg.StateDir); err != nil {
		return err
	}
	if err := m.ensureStateDirPermissions(raDir, cfg.StateDir); err != nil {
		return err
	}
	if err := m.writeAuthKeyDest(cfg.AuthKeyFile, cleanedKey); err != nil {
		return err
	}
	if cfg.Enabled {
		if _, _, err := m.runTunnelCompose(ctx, cfg, "up", "--detach", "--force-recreate", "--no-build", "tunnel"); err != nil {
			return err
		}
	}
	return nil
}

// Disable stops/removes the tunnel container, sets TUNNEL_ENABLED=false, and optionally purges key & state.
func (m *Manager) Disable(ctx context.Context, purgeState bool) error {
	if IsTestModeSuppressed() {
		return nil
	}
	cfg, exists, err := m.LoadConfig()
	if err != nil {
		return err
	}
	if exists {
		if _, _, rerr := m.runTunnelCompose(ctx, cfg, "rm", "--force", "--stop", "tunnel"); rerr != nil {
			m.removeStaleTunnelContainer(ctx)
		}
		cfg.Enabled = false
		if err := m.writeConfig(cfg); err != nil {
			return err
		}
		if purgeState {
			raDir := m.ResolveDir()
			keyPath := filepath.Join(raDir, "tunnel-auth-key.txt")
			stateDir := filepath.Join(raDir, "state")
			if oscarRt.CheckPathIsSafeFile(keyPath) == nil {
				_ = os.Chmod(keyPath, 0o600)
				_ = os.Remove(keyPath)
			}
			if oscarRt.CheckPathIsSafeDir(stateDir) == nil {
				_ = os.RemoveAll(stateDir)
			}
		}
	} else {
		m.removeStaleTunnelContainer(ctx)
	}
	m.triggerSandboxPollBridge(ctx)
	return nil
}

// GetStatus returns current configuration, container status line, and WireGuard mesh status.
func (m *Manager) GetStatus(ctx context.Context) (Status, error) {
	cfg, exists, err := m.LoadConfig()
	if err != nil {
		return Status{}, err
	}
	if !exists {
		return Status{Configured: false}, nil
	}
	st := Status{
		Configured:        true,
		Enabled:           cfg.Enabled,
		Domain:            cfg.Domain,
		Service:           cfg.Service,
		LoginURL:          cfg.LoginURL,
		PublicServiceURL:  fmt.Sprintf("https://%s.%s", cfg.Service, cfg.Domain),
		SandboxServiceURL: fmt.Sprintf("https://%s-sandbox.%s", cfg.Service, cfg.Domain),
	}
	if m.Runner != nil {
		if out, _, derr := m.Runner.RunDocker(ctx, nil, "ps", "--filter", "name=^/oscar-tunnel-1$", "--format", "Tunnel Container:                    {{.Names}} ({{.Status}})"); derr == nil {
			st.ContainerLine = strings.TrimSpace(out)
		}
		if idOut, _, derr := m.Runner.RunDocker(ctx, nil, "ps", "-q", "--filter", "name=^/oscar-tunnel-1$"); derr == nil && strings.TrimSpace(idOut) != "" {
			st.ContainerRunning = true
			meshOut, meshErr, _ := m.Runner.RunDocker(ctx, nil, "exec", "oscar-tunnel-1", "tailscale", "--socket=/tmp/tunnel/tailscaled.sock", "status")
			combined := strings.TrimRight(meshOut, "\r\n")
			if trimmedErr := strings.TrimRight(meshErr, "\r\n"); trimmedErr != "" {
				if combined != "" {
					combined += "\n" + trimmedErr
				} else {
					combined = trimmedErr
				}
			}
			st.WireGuardMeshState = combined
		}
	}
	return st, nil
}

// FormatStatus formats Status matching oscar-remote-access.{sh,ps1} stdout verbatim.
func FormatStatus(st Status) string {
	if !st.Configured {
		return "Remote Access (Headscale/WireGuard): disabled (not configured)\n"
	}
	var b strings.Builder
	enabled := "false"
	if st.Enabled {
		enabled = "true"
	}
	fmt.Fprintf(&b, "Remote Access (Headscale/WireGuard): %s\n", enabled)
	fmt.Fprintf(&b, "Control Plane URL:                   %s\n", st.LoginURL)
	fmt.Fprintf(&b, "Public Service URL:                  %s\n", st.PublicServiceURL)
	fmt.Fprintf(&b, "Sandbox Service URL:                 %s\n", st.SandboxServiceURL)
	if st.ContainerLine != "" {
		b.WriteString(st.ContainerLine + "\n")
	}
	if st.ContainerRunning {
		b.WriteString("WireGuard Mesh Status:\n")
		if st.WireGuardMeshState != "" {
			b.WriteString(st.WireGuardMeshState + "\n")
		}
	}
	return b.String()
}

// Logs streams tunnel container logs matching `oscar-remote-access logs`.
func (m *Manager) Logs(ctx context.Context, opts LogsOptions, stdout, stderr io.Writer) error {
	if m.Runner == nil {
		return errors.New("docker runner is not initialized")
	}
	tail, err := ValidateTail(opts.Tail)
	if err != nil {
		return err
	}
	cfg, exists, err := m.LoadConfig()
	if err != nil {
		return err
	}
	if !exists {
		return fmt.Errorf("remote access is not configured (%s not found)", m.ConfigPath())
	}
	tunnelEnv, err := m.buildTunnelEnv(cfg)
	if err != nil {
		return err
	}
	args := []string{"logs", "--tail", tail}
	if opts.Follow {
		args = append(args, "--follow")
	}
	args = append(args, "tunnel")
	return m.Runner.ComposeStreamingWithEnv(ctx, []string{"compose.yaml", "compose.tunnel.yaml"}, tunnelEnv, stdout, stderr, args...)
}

// Sync reconciles the tunnel container when enabled, tolerating offline image-build failures cleanly.
func (m *Manager) Sync(ctx context.Context, rebuild bool) error {
	if IsTestModeSuppressed() {
		return nil
	}
	cfg, exists, err := m.LoadConfig()
	if err != nil {
		return err
	}
	if exists && cfg.Enabled {
		if err := m.EnsureTunnelImage(ctx, rebuild); err == nil {
			if _, _, uerr := m.runTunnelCompose(ctx, cfg, "up", "--detach", "--force-recreate", "--no-build", "tunnel"); uerr != nil {
				return uerr
			}
		} else {
			m.warnf("WARNING: Skipping optional remote-access tunnel rebuild on offline host (core OSCAR HTTPS services remain active).\n")
		}
	}
	m.triggerSandboxPollBridge(ctx)
	return nil
}

// StopIfEnabled stops any running oscar tunnel container using PR #244 label filtering
// (works even when tunnel.env is absent; zero compose.tunnel.yaml dependency), while
// skipping Docker entirely on unconfigured directories (neither .env nor tunnel.env
// present) or under OSCAR_STORAGE_TEST_MODE=1.
func (m *Manager) StopIfEnabled(ctx context.Context) error {
	if IsTestModeSuppressed() || m.Runner == nil {
		return nil
	}
	_, envErr := os.Stat(filepath.Join(m.ReleaseDir, ".env"))
	_, cfgErr := os.Stat(m.ConfigPath())
	if os.IsNotExist(envErr) && os.IsNotExist(cfgErr) {
		return nil
	}
	out, _, err := m.Runner.RunDocker(ctx, nil,
		"ps", "--quiet",
		"--filter", "label=com.docker.compose.project=oscar",
		"--filter", "label=com.docker.compose.service=tunnel",
		"--filter", "status=running",
	)
	if err != nil {
		return nil
	}
	var ids []string
	for _, ln := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
		if id := strings.TrimSpace(ln); id != "" {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return nil
	}
	args := append([]string{"stop"}, ids...)
	_, _, _ = m.Runner.RunDocker(ctx, nil, args...)
	return nil
}

func (m *Manager) removeStaleTunnelContainer(ctx context.Context) {
	if m.Runner == nil {
		return
	}
	if idOut, _, err := m.Runner.RunDocker(ctx, nil, "ps", "-a", "-q", "--filter", "name=^/oscar-tunnel-1$"); err == nil && strings.TrimSpace(idOut) != "" {
		_, _, _ = m.Runner.RunDocker(ctx, nil, "rm", "-f", "oscar-tunnel-1")
	}
}

func (m *Manager) triggerSandboxPollBridge(ctx context.Context) {
	if m.SkipSandboxHook {
		return
	}
	pctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if runtime.GOOS == "windows" {
		sb := filepath.Join(m.ReleaseDir, "oscar-sandbox.ps1")
		if oscarRt.CheckPathIsSafeFile(sb) != nil {
			return
		}
		if fi, err := os.Stat(sb); err != nil || !fi.Mode().IsRegular() {
			return
		}
		cmd := exec.CommandContext(pctx, "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", sb, "poll-bridge")
		cmd.Stdin = nil
		_ = cmd.Run()
		return
	}
	sb := filepath.Join(m.ReleaseDir, "oscar-sandbox.sh")
	if oscarRt.CheckPathIsSafeFile(sb) != nil {
		return
	}
	if fi, err := os.Stat(sb); err != nil || !fi.Mode().IsRegular() {
		return
	}
	cmd := exec.CommandContext(pctx, "bash", sb, "poll-bridge")
	cmd.Stdin = nil
	_ = cmd.Run()
}

func parseKV(raw string) map[string]string {
	out := map[string]string{}
	for _, line := range strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		if _, exists := out[k]; !exists {
			out[k] = strings.TrimSpace(v)
		}
	}
	return out
}
