//go:build windows

package update

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"github.com/ORNL/oscar/oscar-ctl/pkg/hosthealth"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	winWaitObject0Upd   = 0x00000000
	winWaitAbandonedUpd = 0x00000080
)

var (
	modKernel32Upd       = syscall.NewLazyDLL("kernel32.dll")
	procCreateMutexWUpd  = modKernel32Upd.NewProc("CreateMutexW")
	procReleaseMutexUpd  = modKernel32Upd.NewProc("ReleaseMutex")
	procWaitSingleObjUpd = modKernel32Upd.NewProc("WaitForSingleObject")
	procMoveFileExWUpd   = modKernel32Upd.NewProc("MoveFileExW")
	procGetDiskFreeSpExW = modKernel32Upd.NewProc("GetDiskFreeSpaceExW")
)

func readRegularNoFollowNonBlock(path string, maxBytes int64) ([]byte, error) {
	return oscarRt.ReadRegularFileBounded(path, maxBytes)
}

func copyRegularFileNoFollowBounded(srcPath, dstPath string, maxBytes int64, mode os.FileMode) (int64, error) {
	if err := oscarRt.CheckPathIsSafeFile(srcPath); err != nil {
		return 0, err
	}
	fi, err := os.Lstat(srcPath)
	if err != nil {
		return 0, err
	}
	if !fi.Mode().IsRegular() || fi.Size() > maxBytes {
		return 0, fmt.Errorf("source path is not a bounded regular file: %s", srcPath)
	}
	in, err := os.Open(srcPath)
	if err != nil {
		return 0, err
	}
	defer in.Close()
	out, err := os.OpenFile(dstPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return 0, err
	}
	buf := make([]byte, 1024*1024)
	n, copyErr := io.CopyBuffer(out, io.LimitReader(in, maxBytes+1), buf)
	syncErr := out.Sync()
	closeErr := out.Close()
	if copyErr != nil || n > maxBytes || syncErr != nil || closeErr != nil {
		_ = os.Remove(dstPath)
		if copyErr != nil {
			return 0, copyErr
		}
		if n > maxBytes {
			return 0, fmt.Errorf("source file exceeded %d byte safety limit", maxBytes)
		}
		if syncErr != nil {
			return 0, syncErr
		}
		return 0, closeErr
	}
	return n, nil
}

func atomicWriteReplaceSymlink(dstPath string, data []byte, mode os.FileMode, _ bool) error {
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
	if err := os.WriteFile(tmpPath, data, mode); err != nil {
		return err
	}
	srcPtr, err := syscall.UTF16PtrFromString(tmpPath)
	if err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	dstPtr, err := syscall.UTF16PtrFromString(dstPath)
	if err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if r1, _, callErr := procMoveFileExWUpd.Call(uintptr(unsafe.Pointer(srcPtr)), uintptr(unsafe.Pointer(dstPtr)), 0x9); r1 == 0 {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("MoveFileExW failed: %w", callErr)
	}
	return nil
}

func ensureHostIPCRoot(ipcDir string) error {
	if err := oscarRt.CheckPathIsSafeDir(ipcDir); err != nil {
		return err
	}
	return os.MkdirAll(ipcDir, 0o755)
}

func ensureUpdateControlDir(ctrlDir string) error {
	if err := oscarRt.CheckPathIsSafeDir(ctrlDir); err != nil {
		return err
	}
	return os.MkdirAll(ctrlDir, 0o755)
}

func availableDiskGiB(path string) float64 {
	target := path
	for {
		if _, err := os.Stat(target); err == nil {
			break
		}
		parent := filepath.Dir(target)
		if parent == target {
			break
		}
		target = parent
	}
	ptr, err := syscall.UTF16PtrFromString(target)
	if err != nil {
		return 0
	}
	var freeBytesAvail, totalBytes, totalFree uint64
	r1, _, _ := procGetDiskFreeSpExW.Call(
		uintptr(unsafe.Pointer(ptr)),
		uintptr(unsafe.Pointer(&freeBytesAvail)),
		uintptr(unsafe.Pointer(&totalBytes)),
		uintptr(unsafe.Pointer(&totalFree)),
	)
	if r1 == 0 {
		return 0
	}
	gib := float64(freeBytesAvail) / (1024.0 * 1024.0 * 1024.0)
	return float64(int(gib*10+0.5)) / 10.0
}

func acquireUpdateLock() (release func(), acquired bool, err error) {
	name := `Local\OSCAR-UpdateAgent`
	if os.Getenv("OSCAR_UPDATE_CONTROL_DIR") != "" {
		name = `Local\OSCAR-UpdateAgent-Test`
	} else if oscarRt.IsPrivilegedHost() {
		name = `Global\OSCAR-UpdateAgent`
	}
	ptr, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return nil, false, err
	}
	h, _, lastErr := procCreateMutexWUpd.Call(0, 0, uintptr(unsafe.Pointer(ptr)))
	if h == 0 {
		if strings.HasPrefix(name, `Global\`) {
			lp, _ := syscall.UTF16PtrFromString(`Local\OSCAR-UpdateAgent`)
			h, _, lastErr = procCreateMutexWUpd.Call(0, 0, uintptr(unsafe.Pointer(lp)))
		}
		if h == 0 {
			return nil, false, fmt.Errorf("CreateMutexW(%s): %w", name, lastErr)
		}
	}
	w, _, _ := procWaitSingleObjUpd.Call(h, 0)
	if w != winWaitObject0Upd && w != winWaitAbandonedUpd {
		_ = syscall.CloseHandle(syscall.Handle(h))
		return nil, false, nil
	}
	return func() {
		_, _, _ = procReleaseMutexUpd.Call(h)
		_ = syscall.CloseHandle(syscall.Handle(h))
	}, true, nil
}

func programDataDir() string {
	pd := strings.TrimSpace(os.Getenv("ProgramData"))
	if pd == "" {
		return `C:\ProgramData`
	}
	return pd
}

func defaultBridgeDisabledMarker() string {
	return filepath.Join(programDataDir(), "OSCAR", "update-bridge.disabled")
}

func defaultSystemPubkeyPath() string {
	return filepath.Join(programDataDir(), "OSCAR", "release-signing-pubkey.pem")
}

func assertPubkeyHostPermissions(_ string) error {
	return nil
}

func isBridgeAgentActive(ctx context.Context) bool {
	if os.Getenv("OSCAR_UPDATE_FORCE_BRIDGE_ACTIVE") == "1" {
		return true
	}
	tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(tctx, "schtasks.exe", "/Query", "/TN", "OSCAR-UpdateAgent", "/FO", "LIST").Output()
	if err != nil {
		return false
	}
	lower := strings.ToLower(string(out))
	return strings.Contains(lower, "oscar-updateagent") && !strings.Contains(lower, "disabled")
}

func isContinualBackupRunning(ctx context.Context) bool {
	tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(tctx, "schtasks.exe", "/Query", "/TN", "OSCAR-ContinualBackup", "/FO", "LIST").Output()
	if err != nil {
		return false
	}
	return parseSchtasksListStatus(string(out)) == "running"
}

func pauseContinualBackup(ctx context.Context) func() {
	return pauseWindowsScheduledTaskWithRunner(
		ctx,
		func(qctx context.Context) (string, error) {
			tctx, cancel := context.WithTimeout(qctx, 5*time.Second)
			defer cancel()
			out, err := exec.CommandContext(tctx, "schtasks.exe", "/Query", "/TN", "OSCAR-ContinualBackup", "/FO", "LIST").Output()
			return string(out), err
		},
		func(dctx context.Context) error {
			tctx, cancel := context.WithTimeout(dctx, 5*time.Second)
			defer cancel()
			return exec.CommandContext(tctx, "schtasks.exe", "/Change", "/TN", "OSCAR-ContinualBackup", "/DISABLE").Run()
		},
		func(ectx context.Context) error {
			tctx, cancel := context.WithTimeout(ectx, 5*time.Second)
			defer cancel()
			return exec.CommandContext(tctx, "schtasks.exe", "/Change", "/TN", "OSCAR-ContinualBackup", "/ENABLE").Run()
		},
	)
}

func isUSBBackupAttached(_ context.Context, _ string) bool {
	cfgPath := strings.TrimSpace(os.Getenv("OSCAR_USB_BACKUP_CONFIG"))
	if cfgPath == "" {
		cfgPath = filepath.Join(programDataDir(), "OSCAR", "usb-backup.json")
	}
	raw, err := oscarRt.ReadRegularFileBounded(cfgPath, 65536)
	if err != nil {
		return false
	}
	var doc map[string]any
	if err := json.Unmarshal(raw, &doc); err != nil {
		return false
	}
	target, _ := doc["targetPath"].(string)
	target = strings.TrimSpace(target)
	if target == "" {
		return false
	}
	if fi, serr := os.Stat(target); serr != nil || !fi.IsDir() {
		return false
	}
	if _, eerr := os.Lstat(filepath.Join(target, ".oscar-ejected")); eerr == nil {
		return false
	}
	_, rerr := os.Lstat(filepath.Join(target, "OSCAR-Backup", ".oscar-usb-backup-root"))
	return rerr == nil
}

func postUpgradeHostHousekeeping(ctx context.Context, targetDir string, isDryRun, compactVhdx bool, runner *oscarRt.Runner, logf func(string, ...any)) {
	if isDryRun {
		return
	}
	// 1. Sync releaseRoot in %ProgramData%\OSCAR\usb-backup.json atomically
	cfgPath := strings.TrimSpace(os.Getenv("OSCAR_USB_BACKUP_CONFIG"))
	if cfgPath == "" {
		cfgPath = filepath.Join(programDataDir(), "OSCAR", "usb-backup.json")
	}
	if raw, err := oscarRt.ReadRegularFileBounded(cfgPath, 65536); err == nil {
		var doc map[string]any
		if json.Unmarshal(raw, &doc) == nil {
			doc["releaseRoot"] = targetDir
			if updated, merr := json.MarshalIndent(doc, "", "  "); merr == nil {
				_ = atomicWriteReplaceSymlink(cfgPath, append(updated, '\n'), 0o600, false)
			}
		}
	}
	// 2. Remove stale compact-docker-vhdx.pending marker
	_ = os.Remove(filepath.Join(programDataDir(), "OSCAR", "compact-docker-vhdx.pending"))

	// 3. WSL-native Normal-zone memory compaction (zero downtime)
	if runner != nil && runner.Backend == oscarRt.BackendWSLDistro {
		distro := runner.WSLDistro
		if distro == "" {
			distro = oscarRt.DefaultWSLDistroName
		}
		wctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		_ = exec.CommandContext(
			wctx, "wsl.exe", "-d", distro, "-u", "root", "--",
			"sh", "-c", "sysctl -q -w vm.min_free_kbytes=131072 vm.watermark_scale_factor=200 2>/dev/null || true; echo 2 > /proc/sys/vm/drop_caches 2>/dev/null || true; echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true",
		).Run()
		cancel()
	}

	// 4. Refresh host-health snapshot natively
	_, _ = hosthealth.NewCollector(targetDir).CollectAndPublish(ctx)

	// 5. Optional CLI-only --compact-vhdx
	if compactVhdx {
		script := filepath.Join(targetDir, "oscar-migrate-wsl.ps1")
		if oscarRt.CheckPathIsSafeFile(script) == nil {
			psExe := filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
			if _, err := os.Stat(psExe); err != nil {
				psExe = "powershell.exe"
			}
			cctx, cancel := context.WithTimeout(ctx, 30*time.Minute)
			cmd := exec.CommandContext(cctx, psExe, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, "-Mode", "compact", "-Confirm", "COMPACT", "-WaitForIdleSeconds", "600")
			cmd.Dir = targetDir
			cmd.Stdin = nil
			if out, cerr := cmd.CombinedOutput(); cerr != nil {
				logf("WARNING: WSL VHDX compaction failed: %v (%s)", cerr, strings.TrimSpace(string(out)))
			} else {
				logf("Completed post-upgrade WSL 2 VHDX compaction.")
				_, _ = hosthealth.NewCollector(targetDir).CollectAndPublish(ctx)
			}
			cancel()
		}
	}
}

func checkAcademyRefreshNotice(_ context.Context) bool {
	return false
}
