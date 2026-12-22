package lifecycle

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// AssertAdmin verifies root (Unix) or Administrator (Windows) privileges,
// honoring Manager.IsAdminFunc overrides in tests and OSCAR_LIFECYCLE_ALLOW_NONROOT=1.
func (m *Manager) AssertAdmin() error {
	if os.Getenv("OSCAR_LIFECYCLE_ALLOW_NONROOT") == "1" {
		return nil
	}
	if m.IsAdminFunc != nil {
		if m.IsAdminFunc() {
			return nil
		}
	} else if runtime.IsPrivilegedHost() {
		return nil
	}
	if goruntime.GOOS == "windows" {
		return errors.New("this command requires an Administrator PowerShell window")
	}
	return errors.New("this command requires root privileges (run with sudo)")
}

// AssertSupportedHost refuses direct execution on macOS outside the Lima Linux VM
// (matching oscar-setup.sh:require_supported_storage_host).
func (m *Manager) AssertSupportedHost() error {
	if m.AllowDarwinTest || os.Getenv("OSCAR_LIFECYCLE_ALLOW_DARWIN") == "1" {
		return nil
	}
	if goruntime.GOOS == "darwin" {
		return errors.New("this deployment command must run inside the OSCAR Lima Linux VM (invoke via oscar.sh on macOS)")
	}
	return nil
}

// ResolveHostIPCDir resolves ${OSCAR_HOST_IPC_DIR:-<releaseDir>/host-ipc}.
func (m *Manager) ResolveHostIPCDir() string {
	dir := m.Runner.ReleaseDir
	if ef, err := runtime.LoadEnvFile(filepath.Join(dir, ".env")); err == nil {
		if raw := strings.TrimSpace(ef.Get("OSCAR_HOST_IPC_DIR", "")); raw != "" {
			if filepath.IsAbs(raw) {
				return filepath.Clean(raw)
			}
			return filepath.Join(dir, raw)
		}
	}
	return filepath.Join(dir, "host-ipc")
}

// AssertDeploymentPathsSafe checks releaseDir, core subdirectories, host-ipc subdirs,
// .env, and all managed credential/TLS/status leaves for symlinks or NTFS reparse points
// (matching oscar-setup.sh:909-937 and oscar-setup.ps1:1608-1609).
func (m *Manager) AssertDeploymentPathsSafe() error {
	dir := m.Runner.ReleaseDir
	if err := runtime.CheckPathIsSafeDir(dir); err != nil {
		return fmt.Errorf("release directory is unsafe: %w", err)
	}
	ipcRoot := m.ResolveHostIPCDir()
	for _, subDir := range []string{
		filepath.Join(dir, "secrets"),
		filepath.Join(dir, "tls"),
		filepath.Join(dir, "ups"),
		filepath.Join(dir, "host-health"),
		ipcRoot,
		filepath.Join(ipcRoot, "usb-backup-control"),
		filepath.Join(ipcRoot, "sandbox-control"),
		filepath.Join(ipcRoot, "host-admin-control"),
		filepath.Join(ipcRoot, "update-control"),
	} {
		if err := runtime.CheckPathIsSafeDir(subDir); err != nil {
			return fmt.Errorf("deployment directory is unsafe: %w", err)
		}
	}
	for _, leaf := range []string{
		filepath.Join(dir, ".env"),
		filepath.Join(dir, "secrets", "oscar-admin-password.txt"),
		filepath.Join(dir, "secrets", "oscar-db-password.txt"),
		filepath.Join(dir, "secrets", "postgres-bootstrap-password.txt"),
		filepath.Join(dir, "secrets", "backup-key.txt"),
		filepath.Join(dir, "secrets", "release-signing-pubkey.pem"),
		filepath.Join(dir, "release-signing-pubkey.pem"),
		filepath.Join(dir, "tls", "server.crt"),
		filepath.Join(dir, "tls", "server.key"),
		filepath.Join(dir, "tls", "local-ca.crt"),
		filepath.Join(dir, "tls", "local-ca.key"),
		filepath.Join(dir, "ups", "status.json"),
		filepath.Join(dir, "host-health", "status.json"),
	} {
		if err := runtime.CheckPathIsSafeFile(leaf); err != nil {
			return fmt.Errorf("deployment credential file is unsafe: %w", err)
		}
	}
	return nil
}

// IsBaseConfigured reports whether .env, core DB secrets, and TLS server cert/key exist.
func (m *Manager) IsBaseConfigured() bool {
	dir := m.Runner.ReleaseDir
	for _, rel := range []string{
		".env",
		filepath.Join("secrets", "oscar-db-password.txt"),
		filepath.Join("secrets", "postgres-bootstrap-password.txt"),
		filepath.Join("tls", "server.crt"),
		filepath.Join("tls", "server.key"),
	} {
		p := filepath.Join(dir, rel)
		fi, err := os.Lstat(p)
		if err != nil || !fi.Mode().IsRegular() {
			return false
		}
	}
	return true
}

// IsConfigured checks IsBaseConfigured plus secrets/backup-key.txt when OSCAR_BACKUP_MODE=single.
func (m *Manager) IsConfigured() bool {
	if !m.IsBaseConfigured() {
		return false
	}
	dir := m.Runner.ReleaseDir
	if ef, err := runtime.LoadEnvFile(filepath.Join(dir, ".env")); err == nil {
		if strings.EqualFold(strings.TrimSpace(ef.Get("OSCAR_BACKUP_MODE", "disabled")), "single") {
			p := filepath.Join(dir, "secrets", "backup-key.txt")
			fi, err := os.Lstat(p)
			if err != nil || !fi.Mode().IsRegular() {
				return false
			}
		}
	}
	return true
}

// AssertManagedEnvironmentBindings enforces canonical secret/TLS bindings and unique literal
// .env keys (matching oscar-setup.sh:require_managed_environment_bindings).
func (m *Manager) AssertManagedEnvironmentBindings() error {
	envPath := filepath.Join(m.Runner.ReleaseDir, ".env")
	raw, err := runtime.ReadRegularFileBounded(envPath, 256*1024)
	if err != nil {
		return fmt.Errorf("cannot read .env safely: %w", err)
	}
	seen := map[string]bool{}
	kv := map[string]string{}
	for _, line := range strings.Split(strings.ReplaceAll(string(raw), "\r\n", "\n"), "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		if seen[k] {
			return fmt.Errorf(".env contains duplicate key %q; remove duplicate definitions before proceeding", k)
		}
		seen[k] = true
		kv[k] = strings.TrimSpace(v)
	}
	if secDir := kv["OSCAR_SECRETS_DIR"]; secDir != "" && secDir != "./secrets" {
		return fmt.Errorf("OSCAR_SECRETS_DIR must be ./secrets (got %q)", secDir)
	}
	if tlsDir := kv["OSCAR_TLS_DIR"]; tlsDir != "" && tlsDir != "./tls" {
		return fmt.Errorf("OSCAR_TLS_DIR must be ./tls (got %q)", tlsDir)
	}
	if strings.EqualFold(kv["OSCAR_BACKUP_MODE"], "single") {
		if bk := kv["OSCAR_BACKUP_KEY_FILE"]; bk != "" && bk != "./secrets/backup-key.txt" {
			return fmt.Errorf("OSCAR_BACKUP_KEY_FILE must be ./secrets/backup-key.txt (got %q)", bk)
		}
	}
	return nil
}

// AssertDeploymentVolumeOwnership verifies that an existing oscar_oscar_state Docker volume
// belongs to the oscar compose project and matches .env OSCAR_DEPLOYMENT_ID when labeled.
func (m *Manager) AssertDeploymentVolumeOwnership(ctx context.Context) error {
	if m.Runner == nil {
		return nil
	}
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	out, _, err := m.Runner.RunDocker(cctx, nil, "volume", "inspect", "--format",
		`{{index .Labels "com.docker.compose.project"}}|{{index .Labels "org.ornl.oscar.deployment_id"}}`,
		"oscar_oscar_state")
	if err != nil {
		// Volume may not exist yet or docker inspect may return not found; handled by caller.
		return nil
	}
	parts := strings.SplitN(strings.TrimSpace(out), "|", 2)
	if len(parts) > 0 && parts[0] != "" && parts[0] != "oscar" {
		return fmt.Errorf("volume oscar_oscar_state belongs to unexpected Compose project %q (expected oscar)", parts[0])
	}
	if len(parts) == 2 && parts[1] != "" && parts[1] != "<no value>" {
		if ef, err := runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env")); err == nil {
			if depID := strings.TrimSpace(ef.Get("OSCAR_DEPLOYMENT_ID", "")); depID != "" && !strings.EqualFold(depID, parts[1]) {
				return fmt.Errorf("volume oscar_oscar_state deployment ID (%s) does not match .env OSCAR_DEPLOYMENT_ID (%s)", parts[1], depID)
			}
		}
	}
	return nil
}

// HardenRuntimeConfigPermissions enforces 0700 on /var/lib/oscar/.moduledata and 0600
// on runtime config.json and identity files inside a running oscar container.
func (m *Manager) HardenRuntimeConfigPermissions(ctx context.Context) {
	if m.Runner == nil {
		return
	}
	psCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	psOut, _, psErr := m.Runner.Compose(psCtx, nil, nil, "ps", "--status", "running", "oscar")
	cancel()
	if psErr != nil || !strings.Contains(psOut, "oscar") {
		return
	}
	hCtx, hCancel := context.WithTimeout(ctx, 15*time.Second)
	defer hCancel()
	const script = `umask 077
[ -d /var/lib/oscar/.moduledata ] && [ ! -L /var/lib/oscar/.moduledata ] && chmod 0700 /var/lib/oscar/.moduledata
for f in /var/lib/oscar/config.json /var/lib/oscar/config.json.bak* /var/lib/oscar/config.json.tmp* /var/lib/oscar/.moduledata/oscar-identity.json*; do
  if [ -f "$f" ] && [ ! -L "$f" ]; then chmod 0600 "$f"; fi
done`
	_, _, _ = m.Runner.ComposeExec(hCtx, "oscar", nil, "sh", "-eu", "-c", script)
}

func (m *Manager) oscarImageRef() string {
	ver := "local"
	if ef, err := runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env")); err == nil {
		if v := strings.TrimSpace(ef.Get("OSCAR_VERSION", "")); v != "" {
			ver = v
		}
	} else if ef2, err := runtime.LoadEnvFile(filepath.Join(m.Runner.ReleaseDir, ".env.example")); err == nil {
		if v := strings.TrimSpace(ef2.Get("OSCAR_VERSION", "")); v != "" {
			ver = v
		}
	}
	return "oscar:" + ver
}
