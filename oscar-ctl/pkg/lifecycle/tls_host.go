package lifecycle

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"time"

	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
)

// ErrSymlinkRefused is returned when a TLS, hosts, or Firefox policy path is a symlink or non-regular file.
var ErrSymlinkRefused = errors.New("refusing symlink or non-regular file")

type tlsFileBackup struct {
	name    string
	existed bool
	mode    os.FileMode
	path    string
}

type tlsSnapshot struct {
	tlsDir string
	tmpDir string
	files  []tlsFileBackup
}

var managedTLSFiles = []struct {
	name string
	mode os.FileMode
}{
	{oscartls.ServerCertFile, 0o644},
	{oscartls.ServerKeyFile, 0o644},
	{oscartls.LocalCACertFile, 0o644},
	{oscartls.LocalCAKeyFile, 0o600},
}

// snapshotTLSDir copies existing regular TLS files into an owner-only (0700) temporary directory
// so RefreshTLS can roll back atomically (preserving server.crt/server.key inodes) on failure.
func snapshotTLSDir(tlsDir string) (*tlsSnapshot, error) {
	if fi, err := os.Lstat(tlsDir); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
			return nil, fmt.Errorf("%w: %s", ErrSymlinkRefused, tlsDir)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	tmpDir, err := os.MkdirTemp("", "oscar-tls-refresh-*")
	if err != nil {
		return nil, fmt.Errorf("create TLS rollback snapshot dir: %w", err)
	}
	_ = os.Chmod(tmpDir, 0o700)

	snap := &tlsSnapshot{
		tlsDir: tlsDir,
		tmpDir: tmpDir,
	}
	for _, spec := range managedTLSFiles {
		src := filepath.Join(tlsDir, spec.name)
		entry := tlsFileBackup{name: spec.name, mode: spec.mode}
		fi, err := os.Lstat(src)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				snap.files = append(snap.files, entry)
				continue
			}
			snap.Cleanup()
			return nil, err
		}
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			snap.Cleanup()
			return nil, fmt.Errorf("%w: %s", ErrSymlinkRefused, src)
		}
		raw, err := os.ReadFile(src)
		if err != nil {
			snap.Cleanup()
			return nil, err
		}
		dst := filepath.Join(tmpDir, spec.name)
		if err := os.WriteFile(dst, raw, 0o600); err != nil {
			snap.Cleanup()
			return nil, err
		}
		entry.existed = true
		entry.path = dst
		snap.files = append(snap.files, entry)
	}
	return snap, nil
}

// Restore rolls back tls/* to the exact state captured by snapshotTLSDir,
// restoring server.crt and server.key in-place when they still exist as regular files.
func (s *tlsSnapshot) Restore() error {
	if s == nil {
		return nil
	}
	var firstErr error
	for _, entry := range s.files {
		dst := filepath.Join(s.tlsDir, entry.name)
		if !entry.existed {
			if err := os.Remove(dst); err != nil && !errors.Is(err, os.ErrNotExist) && firstErr == nil {
				firstErr = err
			}
			continue
		}
		raw, err := os.ReadFile(entry.path)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		if err := writeFileInPlacePreserveInode(dst, raw, entry.mode); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// Cleanup removes the temporary snapshot directory.
func (s *tlsSnapshot) Cleanup() {
	if s != nil && s.tmpDir != "" {
		_ = os.RemoveAll(s.tmpDir)
	}
}

func writeFileInPlacePreserveInode(dst string, data []byte, mode os.FileMode) error {
	fi, err := os.Lstat(dst)
	if err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			return fmt.Errorf("%w: %s", ErrSymlinkRefused, dst)
		}
		if fi.Mode().Perm()&0o200 == 0 {
			_ = os.Chmod(dst, mode|0o200)
		}
		f, err := os.OpenFile(dst, os.O_WRONLY|os.O_TRUNC, mode)
		if err != nil {
			return err
		}
		if _, err := f.Write(data); err != nil {
			_ = f.Close()
			return err
		}
		if err := f.Sync(); err != nil {
			_ = f.Close()
			return err
		}
		if err := f.Chmod(mode); err != nil {
			_ = f.Close()
			return err
		}
		return f.Close()
	}
	if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
		return err
	}
	if err := os.WriteFile(dst, data, mode); err != nil {
		return err
	}
	return os.Chmod(dst, mode)
}

func defaultHostsFilePath() string {
	if goruntime.GOOS == "windows" {
		sysRoot := os.Getenv("SystemRoot")
		if sysRoot == "" {
			sysRoot = `C:\Windows`
		}
		return filepath.Join(sysRoot, "System32", "drivers", "etc", "hosts")
	}
	return "/etc/hosts"
}

// SyncHostsEntry ensures `127.0.0.1 <hostname> # OSCAR setup` exists in hostsPath.
// IP addresses are skipped (no-op), symlinks are refused, and existing mappings are idempotent.
// Returns (updated, error).
func SyncHostsEntry(hostsPath, hostname string) (bool, error) {
	host := strings.TrimSpace(hostname)
	if host == "" {
		return false, nil
	}
	trimmedIP := strings.TrimSuffix(strings.TrimPrefix(host, "["), "]")
	if net.ParseIP(trimmedIP) != nil {
		return false, nil
	}
	if err := oscartls.ValidateHostname(host); err != nil {
		return false, err
	}
	if hostsPath == "" {
		hostsPath = defaultHostsFilePath()
	}
	fi, err := os.Lstat(hostsPath)
	if err != nil {
		return false, err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return false, fmt.Errorf("%w: %s", ErrSymlinkRefused, hostsPath)
	}
	raw, err := os.ReadFile(hostsPath)
	if err != nil {
		return false, err
	}
	for _, line := range strings.Split(string(raw), "\n") {
		code, _, _ := strings.Cut(strings.TrimSuffix(line, "\r"), "#")
		fields := strings.Fields(code)
		if len(fields) < 2 || fields[0] != "127.0.0.1" {
			continue
		}
		for _, alias := range fields[1:] {
			if strings.EqualFold(alias, host) {
				return false, nil
			}
		}
	}

	var entry strings.Builder
	if len(raw) > 0 && raw[len(raw)-1] != '\n' {
		entry.WriteByte('\n')
	}
	entry.WriteString("\n127.0.0.1\t")
	entry.WriteString(host)
	entry.WriteString("\t# OSCAR setup\n")

	f, err := os.OpenFile(hostsPath, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		return false, err
	}
	if _, err := f.WriteString(entry.String()); err != nil {
		_ = f.Close()
		return false, err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return false, err
	}
	return true, f.Close()
}

// FirefoxPolicyOptions controls Linux Firefox Enterprise CA policy & system CA sync.
type FirefoxPolicyOptions struct {
	TLSDir               string
	Hostname             string
	Port                 int
	PoliciesDir          string // overrides OSCAR_FIREFOX_POLICIES_DIR / /etc/firefox/policies
	SystemCACertsDir     string // overrides /usr/local/share/ca-certificates in tests
	InstallProfilePath   string // overrides /etc/oscar/install-profile in tests
	ForceEnable          bool   // force sync regardless of OS/Firefox detection (for unit tests)
	SkipUpdateCACertsCmd bool   // skip invoking update-ca-certificates (for unit tests)
}

// SyncLocalFirefoxTLSPolicy synchronizes Linux Firefox Enterprise CA policy
// (`/etc/firefox/policies/policies.json` + `certificates/oscar-local.crt`) and optionally
// `/usr/local/share/ca-certificates/oscar-local.crt` with strict symlink refusal on every path,
// matching `dist/release/oscar-setup.sh:sync_local_firefox_tls_policy`.
// Returns (synced, error).
func SyncLocalFirefoxTLSPolicy(ctx context.Context, opts FirefoxPolicyOptions) (bool, error) {
	explicitDir := strings.TrimSpace(opts.PoliciesDir)
	if explicitDir == "" {
		explicitDir = strings.TrimSpace(os.Getenv("OSCAR_FIREFOX_POLICIES_DIR"))
	}
	if goruntime.GOOS != "linux" && explicitDir == "" && !opts.ForceEnable {
		return false, nil
	}

	policiesDir := explicitDir
	if policiesDir == "" {
		policiesDir = "/etc/firefox/policies"
	}

	// Choose cert source: prefer tls/local-ca.crt if it exists OR is a symlink
	// (so a symlinked local-ca.crt is refused rather than silently bypassed).
	certName := oscartls.ServerCertFile
	usingLocalCA := false
	localCAPath := filepath.Join(opts.TLSDir, oscartls.LocalCACertFile)
	if _, err := os.Lstat(localCAPath); err == nil {
		certName = oscartls.LocalCACertFile
		usingLocalCA = true
	}

	// Best-effort Linux system CA store sync when running as root on default policies dir with local-ca.crt.
	if usingLocalCA && goruntime.GOOS == "linux" && explicitDir == "" && os.Geteuid() == 0 {
		sysCADir := opts.SystemCACertsDir
		if sysCADir == "" {
			sysCADir = "/usr/local/share/ca-certificates"
		}
		if fi, err := os.Lstat(sysCADir); err == nil && fi.Mode()&os.ModeSymlink == 0 && fi.IsDir() {
			if certBytes, err := readRegularFileNoFollow(opts.TLSDir, certName); err == nil {
				if root, err := os.OpenRoot(sysCADir); err == nil {
					if werr := atomicWriteInRoot(root, "oscar-local.crt", certBytes, 0o644); werr == nil && !opts.SkipUpdateCACertsCmd {
						if _, lpErr := exec.LookPath("update-ca-certificates"); lpErr == nil {
							uctx, cancel := context.WithTimeout(ctx, 15*time.Second)
							cmd := exec.CommandContext(uctx, "update-ca-certificates")
							cmd.Stdin = nil
							_ = cmd.Run()
							cancel()
						}
					}
					_ = root.Close()
				}
			}
		}
	}

	shouldSync := opts.ForceEnable || explicitDir != ""
	if !shouldSync {
		profilePath := opts.InstallProfilePath
		if profilePath == "" {
			profilePath = "/etc/oscar/install-profile"
		}
		if raw, err := os.ReadFile(profilePath); err == nil && bytes.Contains(raw, []byte("desktop")) {
			shouldSync = true
		} else if _, err := os.Stat("/snap/firefox"); err == nil {
			shouldSync = true
		} else if _, err := os.Stat("/etc/firefox"); err == nil {
			shouldSync = true
		} else if _, err := exec.LookPath("firefox"); err == nil {
			shouldSync = true
		}
	}
	if !shouldSync {
		return false, nil
	}

	// Strictly read source cert with no-symlink containment.
	certBytes, err := readRegularFileNoFollow(opts.TLSDir, certName)
	if err != nil {
		return false, fmt.Errorf("refusing to sync local Firefox TLS policy: %w", err)
	}

	// Refuse symlink policiesDir (and create if absent).
	if fi, err := os.Lstat(policiesDir); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
			return false, fmt.Errorf("%w: %s", ErrSymlinkRefused, policiesDir)
		}
	} else if errors.Is(err, os.ErrNotExist) {
		if mkErr := os.MkdirAll(policiesDir, 0o755); mkErr != nil {
			return false, mkErr
		}
		_ = os.Chmod(policiesDir, 0o755)
	} else {
		return false, err
	}

	polRoot, err := os.OpenRoot(policiesDir)
	if err != nil {
		return false, err
	}
	defer polRoot.Close()

	// Ensure certificates/ subdirectory is a real non-symlink directory inside policiesDir.
	if fi, err := polRoot.Lstat("certificates"); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
			return false, fmt.Errorf("%w: %s", ErrSymlinkRefused, filepath.Join(policiesDir, "certificates"))
		}
	} else if errors.Is(err, os.ErrNotExist) {
		if mkErr := polRoot.Mkdir("certificates", 0o755); mkErr != nil {
			return false, mkErr
		}
	} else {
		return false, err
	}

	certRoot, err := polRoot.OpenRoot("certificates")
	if err != nil {
		return false, err
	}
	defer certRoot.Close()

	certDstPath := filepath.Join(policiesDir, "certificates", "oscar-local.crt")
	if err := atomicWriteInRoot(certRoot, "oscar-local.crt", certBytes, 0o644); err != nil {
		return false, err
	}

	// Load existing policies.json if present (refusing symlink or non-regular file).
	existing := map[string]any{}
	if fi, err := polRoot.Lstat("policies.json"); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			return false, fmt.Errorf("%w: %s", ErrSymlinkRefused, filepath.Join(policiesDir, "policies.json"))
		}
		if raw, rerr := polRoot.ReadFile("policies.json"); rerr == nil && len(raw) <= 1024*1024 {
			var parsed map[string]any
			if json.Unmarshal(raw, &parsed) == nil && parsed != nil {
				existing = parsed
			}
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return false, err
	}

	host := strings.TrimSpace(opts.Hostname)
	if host == "" {
		host = "oscar.local"
	}
	port := opts.Port
	if port <= 0 || port > 65535 {
		port = 443
	}
	urlHost := formatURLHost(host)
	portSuffix := ""
	if port != 443 {
		portSuffix = fmt.Sprintf(":%d", port)
	}
	consoleURL := fmt.Sprintf("https://%s%s/", urlHost, portSuffix)
	adminURL := fmt.Sprintf("https://%s%s/admin/", urlHost, portSuffix)

	policies, ok := existing["policies"].(map[string]any)
	if !ok || policies == nil {
		policies = map[string]any{}
	}
	certsCfg, ok := policies["Certificates"].(map[string]any)
	if !ok || certsCfg == nil {
		certsCfg = map[string]any{}
	}
	var installList []string
	if rawList, ok := certsCfg["Install"].([]any); ok {
		for _, item := range rawList {
			if s, ok := item.(string); ok && s != "" && s != certDstPath {
				installList = append(installList, s)
			}
		}
	}
	installList = append(installList, certDstPath)
	certsCfg["ImportEnterpriseRoots"] = true
	certsCfg["Install"] = installList
	policies["Certificates"] = certsCfg
	policies["OverrideFirstRunPage"] = ""
	policies["DontCheckDefaultBrowser"] = true
	policies["DisableTelemetry"] = true
	policies["ManagedBookmarks"] = []map[string]string{
		{"toplevel_name": "OSCAR"},
		{"name": "OSCAR Console", "url": consoleURL},
		{"name": "OSCAR Admin", "url": adminURL},
	}
	existing["policies"] = policies

	policyBytes, err := json.MarshalIndent(existing, "", "  ")
	if err != nil {
		return false, err
	}
	policyBytes = append(policyBytes, '\n')
	if err := atomicWriteInRoot(polRoot, "policies.json", policyBytes, 0o644); err != nil {
		return false, err
	}
	return true, nil
}

func readRegularFileNoFollow(dir, name string) ([]byte, error) {
	if fi, err := os.Lstat(dir); err != nil {
		return nil, err
	} else if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return nil, fmt.Errorf("%w: %s", ErrSymlinkRefused, dir)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		return nil, err
	}
	defer root.Close()
	fi, err := root.Lstat(name)
	if err != nil {
		return nil, err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("%w: %s", ErrSymlinkRefused, filepath.Join(dir, name))
	}
	return root.ReadFile(name)
}

func atomicWriteInRoot(root *os.Root, name string, payload []byte, mode os.FileMode) error {
	if fi, err := root.Lstat(name); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			return fmt.Errorf("%w: %s", ErrSymlinkRefused, name)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}

	var rnd [12]byte
	if _, err := rand.Read(rnd[:]); err != nil {
		return err
	}
	tmpName := "." + name + "." + hex.EncodeToString(rnd[:]) + ".tmp"
	f, err := root.OpenFile(tmpName, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	cleaned := false
	cleanup := func() {
		if !cleaned {
			cleaned = true
			_ = root.Remove(tmpName)
		}
	}
	if _, err := f.Write(payload); err != nil {
		_ = f.Close()
		cleanup()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		cleanup()
		return err
	}
	if err := f.Chmod(mode); err != nil {
		_ = f.Close()
		cleanup()
		return err
	}
	if err := f.Close(); err != nil {
		cleanup()
		return err
	}
	if fi, err := root.Lstat(name); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			cleanup()
			return fmt.Errorf("%w: %s", ErrSymlinkRefused, name)
		}
	}
	if err := root.Rename(tmpName, name); err != nil {
		cleanup()
		return err
	}
	cleaned = true
	return nil
}

func formatURLHost(host string) string {
	h := strings.TrimSpace(host)
	if strings.Contains(h, ":") && !strings.HasPrefix(h, "[") {
		return "[" + h + "]"
	}
	return h
}
