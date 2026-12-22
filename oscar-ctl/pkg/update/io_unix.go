//go:build !windows

package update

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/hosthealth"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func readRegularNoFollowNonBlock(path string, maxBytes int64) ([]byte, error) {
	if err := oscarRt.CheckPathIsSafeFile(path); err != nil {
		return nil, err
	}
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("path is not a regular file: %s", path)
	}
	if fi.Size() > maxBytes {
		return nil, fmt.Errorf("file exceeds %d byte cap: %s", maxBytes, path)
	}
	data, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > maxBytes {
		return nil, fmt.Errorf("file exceeds %d byte cap: %s", maxBytes, path)
	}
	return data, nil
}

func copyRegularFileNoFollowBounded(srcPath, dstPath string, maxBytes int64, mode os.FileMode) (int64, error) {
	if err := oscarRt.CheckPathIsSafeFile(srcPath); err != nil {
		return 0, err
	}
	fd, err := syscall.Open(srcPath, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return 0, err
	}
	in := os.NewFile(uintptr(fd), srcPath)
	defer in.Close()
	fi, err := in.Stat()
	if err != nil {
		return 0, err
	}
	if !fi.Mode().IsRegular() {
		return 0, fmt.Errorf("source path is not a regular file: %s", srcPath)
	}
	if fi.Size() > maxBytes {
		return 0, fmt.Errorf("source file exceeds %d byte safety limit: %s", maxBytes, srcPath)
	}
	out, err := os.OpenFile(dstPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, mode)
	if err != nil {
		return 0, err
	}
	buf := make([]byte, 1024*1024)
	n, copyErr := io.CopyBuffer(out, io.LimitReader(in, maxBytes+1), buf)
	syncErr := out.Sync()
	closeErr := out.Close()
	if copyErr != nil {
		_ = os.Remove(dstPath)
		return 0, copyErr
	}
	if n > maxBytes {
		_ = os.Remove(dstPath)
		return 0, fmt.Errorf("source file exceeded %d byte safety limit while copying", maxBytes)
	}
	if syncErr != nil {
		_ = os.Remove(dstPath)
		return 0, syncErr
	}
	if closeErr != nil {
		_ = os.Remove(dstPath)
		return 0, closeErr
	}
	return n, nil
}

func atomicWriteReplaceSymlink(dstPath string, data []byte, mode os.FileMode, containerOwned bool) error {
	parent := filepath.Dir(dstPath)
	if err := oscarRt.CheckPathIsSafeDir(parent); err != nil {
		return err
	}
	if err := os.MkdirAll(parent, 0o755); err != nil {
		return err
	}
	var rb [6]byte
	_, _ = rand.Read(rb[:])
	tmpPath := filepath.Join(parent, "."+filepath.Base(dstPath)+".tmp."+hex.EncodeToString(rb[:]))
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, mode)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	_ = f.Chmod(mode)
	if containerOwned && os.Geteuid() == 0 {
		_ = f.Chown(ContainerUID, ContainerGID)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, dstPath); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

func ensureHostIPCRoot(ipcDir string) error {
	if err := oscarRt.CheckPathIsSafeDir(ipcDir); err != nil {
		return err
	}
	if err := os.MkdirAll(ipcDir, 0o750); err != nil {
		return err
	}
	_ = os.Chmod(ipcDir, 0o750)
	if os.Geteuid() == 0 {
		_ = os.Chown(ipcDir, ContainerUID, ContainerGID)
	}
	return nil
}

func ensureUpdateControlDir(ctrlDir string) error {
	if err := oscarRt.CheckPathIsSafeDir(ctrlDir); err != nil {
		return err
	}
	if err := os.MkdirAll(ctrlDir, 0o700); err != nil {
		return err
	}
	_ = os.Chmod(ctrlDir, 0o700)
	if os.Geteuid() == 0 {
		_ = os.Chown(ctrlDir, ContainerUID, ContainerGID)
	}
	return nil
}

func availableDiskGiB(path string) float64 {
	target := path
	for {
		if _, err := os.Stat(target); err == nil {
			break
		}
		parent := filepath.Dir(target)
		if parent == target {
			target = "/"
			break
		}
		target = parent
	}
	var st syscall.Statfs_t
	if err := syscall.Statfs(target, &st); err != nil {
		return 0
	}
	avail := uint64(st.Bavail) * uint64(st.Bsize)
	gib := float64(avail) / (1024.0 * 1024.0 * 1024.0)
	return float64(int(gib*10+0.5)) / 10.0
}

func acquireUpdateLock() (release func(), acquired bool, err error) {
	lockDir := strings.TrimSpace(os.Getenv("OSCAR_UPDATE_LOCK_DIR"))
	if lockDir == "" {
		if os.Geteuid() == 0 {
			lockDir = "/run/oscar/update"
		} else {
			lockDir = filepath.Join(os.TempDir(), fmt.Sprintf("oscar-update-lock-%d", os.Geteuid()))
		}
	}
	if err := os.MkdirAll(lockDir, 0o700); err != nil {
		return nil, false, err
	}
	_ = os.Chmod(lockDir, 0o700)
	lockPath := filepath.Join(lockDir, ".active-update.lock")
	if fi, serr := os.Lstat(lockPath); serr == nil {
		if time.Since(fi.ModTime()).Seconds() > StaleUpdateLockSeconds {
			_ = os.Remove(lockPath)
		}
	}
	f, oerr := os.OpenFile(lockPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY|syscall.O_NOFOLLOW, 0o600)
	if oerr != nil {
		if errors.Is(oerr, os.ErrExist) {
			return nil, false, nil
		}
		return nil, false, oerr
	}
	_, _ = fmt.Fprintf(f, "%d\n", os.Getpid())
	_ = f.Close()
	return func() { _ = os.Remove(lockPath) }, true, nil
}

func defaultBridgeDisabledMarker() string {
	return "/etc/oscar-update-bridge.disabled"
}

func defaultSystemPubkeyPath() string {
	return "/etc/oscar/release-signing-pubkey.pem"
}

func assertPubkeyHostPermissions(path string) error {
	if os.Getenv("OSCAR_UPDATE_ALLOW_NONROOT") == "1" {
		return nil
	}
	if os.Geteuid() != 0 {
		return nil
	}
	fi, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if fi.Mode().Perm()&0o022 != 0 {
		return fmt.Errorf("release signing public key %s is group- or world-writable (mode %04o); refusing", path, fi.Mode().Perm())
	}
	if st, ok := fi.Sys().(*syscall.Stat_t); ok {
		if st.Uid != 0 {
			return fmt.Errorf("release signing public key %s is not owned by root (uid=%d); refusing", path, st.Uid)
		}
	}
	return nil
}

func systemdRuntimeDirAvailable() bool {
	dir := strings.TrimSpace(os.Getenv("OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR"))
	if dir == "" {
		dir = "/run/systemd/system"
	}
	fi, err := os.Stat(dir)
	return err == nil && fi.IsDir()
}

func isBridgeAgentActive(ctx context.Context) bool {
	if os.Getenv("OSCAR_UPDATE_FORCE_BRIDGE_ACTIVE") == "1" {
		return true
	}
	if runtime.GOOS != "linux" || os.Getenv("OSCAR_UPDATE_SKIP_SYSTEMD") == "1" || !systemdRuntimeDirAvailable() {
		return false
	}
	if _, err := exec.LookPath("systemctl"); err != nil {
		return false
	}
	for _, unit := range []string{"oscar-update-agent.timer", "oscar-update-agent.path"} {
		tctx, cancel := context.WithTimeout(ctx, 3*time.Second)
		err := exec.CommandContext(tctx, "systemctl", "--no-ask-password", "is-active", "--quiet", unit).Run()
		cancel()
		if err == nil {
			return true
		}
	}
	return false
}

// isContinualBackupRunning implements PR #241 Type=oneshot ActiveState inspection.
func isContinualBackupRunning(ctx context.Context) bool {
	if runtime.GOOS != "linux" || os.Getenv("OSCAR_UPDATE_SKIP_SYSTEMD") == "1" || !systemdRuntimeDirAvailable() {
		return false
	}
	if _, err := exec.LookPath("systemctl"); err != nil {
		return false
	}
	tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(tctx, "systemctl", "--no-ask-password", "show", "-p", "ActiveState", "--value", "oscar-continual-backup.service").Output()
	if err != nil {
		return false
	}
	switch strings.TrimSpace(string(out)) {
	case "active", "activating", "deactivating":
		return true
	default:
		return false
	}
}

func maintenancePauseMarkerPath() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_MAINTENANCE_PAUSE_MARKER")); env != "" {
		return env
	}
	return "/run/oscar/continual-backup-paused-by-maintenance"
}

func readProcStartTime(pid int) string {
	raw, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return ""
	}
	s := string(raw)
	rp := strings.LastIndexByte(s, ')')
	if rp < 0 || rp+2 >= len(s) {
		return ""
	}
	fields := strings.Fields(s[rp+2:])
	// Field 22 in /proc/<pid>/stat is index 19 after ") " (state is field 3 -> index 0)
	if len(fields) > 19 {
		return fields[19]
	}
	return ""
}

func readUSBBackupEnvValue(key string) string {
	cfgPath := strings.TrimSpace(os.Getenv("OSCAR_USB_BACKUP_CONFIG"))
	if cfgPath == "" {
		cfgPath = "/etc/oscar/usb-backup.env"
	}
	ef, err := oscarRt.LoadEnvFile(cfgPath)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(ef.Get(key, ""))
}

// pauseContinualBackup implements PR #318 oscar-common.sh-compatible crash-safe maintenance pause.
func pauseContinualBackup(ctx context.Context) func() {
	if runtime.GOOS != "linux" || os.Getenv("OSCAR_UPDATE_SKIP_SYSTEMD") == "1" || !systemdRuntimeDirAvailable() {
		return func() {}
	}
	if _, err := exec.LookPath("systemctl"); err != nil {
		return func() {}
	}

	// Check if timer is currently active, or enabled-but-inactive when mode=continual (adopt)
	tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	isActive := exec.CommandContext(tctx, "systemctl", "--no-ask-password", "is-active", "--quiet", "oscar-continual-backup.timer").Run() == nil
	isEnabled := exec.CommandContext(tctx, "systemctl", "--no-ask-password", "is-enabled", "--quiet", "oscar-continual-backup.timer").Run() == nil
	cancel()

	mode := strings.ToLower(readUSBBackupEnvValue("USB_BACKUP_MODE"))
	shouldPause := isActive || (isEnabled && (mode == "" || mode == "continual"))
	if !shouldPause {
		return func() {}
	}

	marker := maintenancePauseMarkerPath()
	_ = os.MkdirAll(filepath.Dir(marker), 0o700)
	_ = os.Chmod(filepath.Dir(marker), 0o700)
	pid := os.Getpid()
	markerBody := fmt.Sprintf("pid=%d\nstarttime=%s\nreason=system-update\npaused_at=%s\n",
		pid, readProcStartTime(pid), time.Now().UTC().Format(time.RFC3339))
	_ = atomicWriteReplaceSymlink(marker, []byte(markerBody), 0o600, false)

	sctx, scancel := context.WithTimeout(ctx, 10*time.Second)
	_ = exec.CommandContext(sctx, "systemctl", "--no-ask-password", "stop", "oscar-continual-backup.timer").Run()
	scancel()

	restored := false
	return func() {
		if restored {
			return
		}
		restored = true
		_ = os.Remove(marker)
		curMode := strings.ToLower(readUSBBackupEnvValue("USB_BACKUP_MODE"))
		if curMode == "occasional" || curMode == "disabled" {
			return
		}
		rctx, rcancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer rcancel()
		_ = exec.CommandContext(rctx, "systemctl", "--no-ask-password", "start", "oscar-continual-backup.timer").Run()
	}
}

func isUSBBackupAttached(ctx context.Context, releaseDir string) bool {
	cfgPath := strings.TrimSpace(os.Getenv("OSCAR_USB_BACKUP_CONFIG"))
	if cfgPath == "" {
		cfgPath = "/etc/oscar/usb-backup.env"
	}
	if ef, err := oscarRt.LoadEnvFile(cfgPath); err == nil {
		mnt := strings.TrimSpace(ef.Get("USB_BACKUP_MOUNT", ""))
		if mnt != "" {
			if fi, serr := os.Stat(mnt); serr == nil && fi.IsDir() {
				if _, gerr := os.Lstat(filepath.Join(mnt, ".oscar-unmounted-guard")); gerr == nil {
					return false
				}
				if _, eerr := os.Lstat(filepath.Join(mnt, ".oscar-ejected")); eerr == nil {
					return false
				}
				if fsUUID := strings.TrimSpace(ef.Get("USB_BACKUP_FS_UUID", "")); fsUUID != "" {
					if _, lerr := exec.LookPath("findmnt"); lerr == nil {
						tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
						mntSrc, err1 := exec.CommandContext(tctx, "findmnt", "-no", "SOURCE", "--target", mnt).Output()
						rootSrc, err2 := exec.CommandContext(tctx, "findmnt", "-no", "SOURCE", "--target", "/").Output()
						cancel()
						if err1 == nil && err2 == nil && strings.TrimSpace(string(mntSrc)) == strings.TrimSpace(string(rootSrc)) {
							return false
						}
					}
				}
				if _, rerr := os.Lstat(filepath.Join(mnt, "OSCAR-Backup", ".oscar-usb-backup-root")); rerr == nil {
					return true
				}
			}
			return false
		}
	}
	// Fallback: query oscar-usb-backup.sh status
	usbScript := filepath.Join(releaseDir, "oscar-usb-backup.sh")
	if fi, err := os.Lstat(usbScript); err == nil && fi.Mode().IsRegular() && fi.Mode()&os.ModeSymlink == 0 {
		tctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		out, err := exec.CommandContext(tctx, "bash", usbScript, "status").CombinedOutput()
		cancel()
		if err == nil {
			s := string(out)
			if strings.Contains(s, `"driveMounted": true`) || strings.Contains(s, "Drive State: ATTACHED") || strings.Contains(s, "Drive State:     ATTACHED") {
				return true
			}
		}
	}
	return false
}

func postUpgradeHostHousekeeping(ctx context.Context, targetDir string, isDryRun, _ bool, _ *oscarRt.Runner, logf func(string, ...any)) {
	if isDryRun {
		return
	}
	// 1. Journald vacuum
	if _, err := exec.LookPath("journalctl"); err == nil {
		jctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		_ = exec.CommandContext(jctx, "journalctl", "--vacuum-size=256M", "--vacuum-time=14d").Run()
		cancel()
	}
	// 2. macOS Lima VM online ext4 fstrim
	if raw, err := readRegularNoFollowNonBlock("/var/lib/oscar-host/runtime-mode", 256); err == nil {
		if strings.TrimSpace(string(raw)) == "macos-vz-lima" {
			if _, err := exec.LookPath("fstrim"); err == nil {
				for _, mnt := range []string{"/srv/oscar", "/"} {
					fctx, cancel := context.WithTimeout(ctx, 30*time.Second)
					_ = exec.CommandContext(fctx, "fstrim", "-v", mnt).Run()
					cancel()
				}
				logf("Ran zero-downtime ext4 fstrim inside Lima VM.")
			}
		}
	}
	// 3. Refresh host-health snapshot natively
	_, _ = hosthealth.NewCollector(targetDir).CollectAndPublish(ctx)
}

func checkAcademyRefreshNotice(ctx context.Context) bool {
	if runtime.GOOS != "linux" || os.Getenv("OSCAR_UPDATE_SKIP_SYSTEMD") == "1" || !systemdRuntimeDirAvailable() {
		return false
	}
	if _, err := exec.LookPath("systemctl"); err != nil {
		return false
	}
	tctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	if exec.CommandContext(tctx, "systemctl", "--no-ask-password", "is-active", "--quiet", "oscar-academy-agent.service").Run() == nil {
		return true
	}
	return exec.CommandContext(tctx, "systemctl", "--no-ask-password", "is-enabled", "--quiet", "oscar-academy-agent.service").Run() == nil
}
