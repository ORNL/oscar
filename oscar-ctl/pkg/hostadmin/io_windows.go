//go:build windows

package hostadmin

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	winWaitObject0        = 0x00000000
	winWaitAbandoned      = 0x00000080
	winErrorAlreadyExists = 183
)

var (
	modKernel32HA       = syscall.NewLazyDLL("kernel32.dll")
	procCreateMutexWHA  = modKernel32HA.NewProc("CreateMutexW")
	procReleaseMutexHA  = modKernel32HA.NewProc("ReleaseMutex")
	procWaitSingleObjHA = modKernel32HA.NewProc("WaitForSingleObject")
	procMoveFileExWHA   = modKernel32HA.NewProc("MoveFileExW")
)

func readRegularNoFollowNonBlock(path string, maxBytes int64) ([]byte, error) {
	return oscarRt.ReadRegularFileBounded(path, maxBytes)
}

func atomicWriteFileReplaceSymlink(dstPath string, data []byte, mode os.FileMode) error {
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
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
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
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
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
	// MOVEFILE_REPLACE_EXISTING (0x1) | MOVEFILE_WRITE_THROUGH (0x8)
	if r1, _, callErr := procMoveFileExWHA.Call(uintptr(unsafe.Pointer(srcPtr)), uintptr(unsafe.Pointer(dstPtr)), 0x9); r1 == 0 {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("MoveFileExW failed: %w", callErr)
	}
	return nil
}

func ensureDirContainerOwned(path string, mode os.FileMode) error {
	if err := oscarRt.CheckPathIsSafeDir(path); err != nil {
		return err
	}
	return os.MkdirAll(path, mode)
}

func shredAndUnlink(path string) {
	if oscarRt.CheckPathIsSafeFile(path) == nil {
		if fi, err := os.Lstat(path); err == nil && fi.Mode().IsRegular() && fi.Size() > 0 && fi.Size() <= MaxSecretKeyBytes*4 {
			_ = os.Chmod(path, 0o600)
			if f, oerr := os.OpenFile(path, os.O_WRONLY, 0o600); oerr == nil {
				_, _ = f.Write(make([]byte, fi.Size()))
				_ = f.Sync()
				_ = f.Close()
			}
		}
	}
	_ = os.Chmod(path, 0o600)
	_ = os.Remove(path)
}

func defaultHostAdminLockPath() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_HOST_ADMIN_LOCK_FILE")); env != "" {
		return env
	}
	if os.Getenv("OSCAR_HOST_ADMIN_CONTROL_DIR") != "" {
		return `Local\OSCAR-HostAdminAgent-Test`
	}
	if oscarRt.IsPrivilegedHost() {
		return `Global\OSCAR-HostAdminAgent`
	}
	return `Local\OSCAR-HostAdminAgent`
}

// acquireAgentLock acquires a non-blocking Win32 named Mutex matching oscar-host-admin.ps1:1545-1560.
func acquireAgentLock(lockName string) (release func(), acquired bool, err error) {
	if lockName == "" {
		lockName = defaultHostAdminLockPath()
	}
	// Normalize arbitrary file path overrides into a valid Win32 mutex name
	if strings.ContainsAny(lockName, `/:`) {
		lockName = `Local\OSCAR-HostAdmin-` + hex.EncodeToString([]byte(filepath.Base(lockName)))
	}
	namePtr, err := syscall.UTF16PtrFromString(lockName)
	if err != nil {
		return nil, false, err
	}
	h, _, lastErr := procCreateMutexWHA.Call(0, 0, uintptr(unsafe.Pointer(namePtr)))
	if h == 0 {
		// Fall back to Local\ if Global\ fails under non-admin
		if strings.HasPrefix(lockName, `Global\`) {
			return acquireAgentLock(`Local\` + strings.TrimPrefix(lockName, `Global\`))
		}
		return nil, false, fmt.Errorf("CreateMutexW(%s): %w", lockName, lastErr)
	}
	w, _, _ := procWaitSingleObjHA.Call(h, 0)
	if w != winWaitObject0 && w != winWaitAbandoned {
		_ = syscall.CloseHandle(syscall.Handle(h))
		return nil, false, nil
	}
	return func() {
		_, _, _ = procReleaseMutexHA.Call(h)
		_ = syscall.CloseHandle(syscall.Handle(h))
	}, true, nil
}

func isHostAdminBridgeDisabledWindows() bool {
	progData := strings.TrimSpace(os.Getenv("ProgramData"))
	if progData == "" {
		progData = `C:\ProgramData`
	}
	marker := filepath.Join(progData, "OSCAR", "host-admin-bridge.disabled")
	_, err := os.Lstat(marker)
	return err == nil
}

func runManagedSubprocess(
	ctx context.Context,
	workDir string,
	name string,
	args []string,
	env []string,
	timeout time.Duration,
	heartbeatInterval time.Duration,
	onHeartbeat func(),
) (output string, exitCode int, timedOut bool, err error) {
	cmd := exec.Command(name, args...)
	cmd.Dir = workDir
	if env != nil {
		cmd.Env = env
	}
	cmd.Stdin = nil

	pr, pw, pipeErr := os.Pipe()
	if pipeErr != nil {
		return "", 1, false, pipeErr
	}
	cmd.Stdout = pw
	cmd.Stderr = pw

	if startErr := cmd.Start(); startErr != nil {
		_ = pr.Close()
		_ = pw.Close()
		return "", 1, false, startErr
	}
	_ = pw.Close()

	var buf bytes.Buffer
	var bufMu sync.Mutex
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		defer pr.Close()
		tmp := make([]byte, 4096)
		for {
			n, rerr := pr.Read(tmp)
			if n > 0 {
				bufMu.Lock()
				if buf.Len() < MaxCaptureBytes {
					rem := MaxCaptureBytes - buf.Len()
					if n > rem {
						n = rem
					}
					_, _ = buf.Write(tmp[:n])
				}
				bufMu.Unlock()
			}
			if rerr != nil {
				return
			}
		}
	}()

	waitCh := make(chan error, 1)
	go func() {
		waitCh <- cmd.Wait()
	}()

	if heartbeatInterval <= 0 {
		heartbeatInterval = 10 * time.Second
	}
	hbTicker := time.NewTicker(heartbeatInterval)
	defer hbTicker.Stop()

	timer := time.NewTimer(timeout)
	defer timer.Stop()

	var waitErr error
	for {
		select {
		case waitErr = <-waitCh:
			goto done
		case <-hbTicker.C:
			if onHeartbeat != nil {
				onHeartbeat()
			}
		case <-timer.C:
			timedOut = true
			killProcessTreeWindows(cmd.Process.Pid)
			waitErr = <-waitCh
			goto done
		case <-ctx.Done():
			killProcessTreeWindows(cmd.Process.Pid)
			waitErr = <-waitCh
			err = ctx.Err()
			goto done
		}
	}

done:
	<-readDone
	bufMu.Lock()
	output = buf.String()
	bufMu.Unlock()

	if timedOut {
		return output, 124, true, nil
	}
	if err != nil {
		return output, 1, false, err
	}
	if waitErr != nil {
		var ee *exec.ExitError
		if errors.As(waitErr, &ee) {
			return output, ee.ExitCode(), false, nil
		}
		return output, 1, false, waitErr
	}
	return output, 0, false, nil
}

func killProcessTreeWindows(pid int) {
	if pid <= 0 {
		return
	}
	taskkill := filepath.Join(os.Getenv("SystemRoot"), `System32\taskkill.exe`)
	if _, err := os.Stat(taskkill); err != nil {
		taskkill = "taskkill.exe"
	}
	kctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(kctx, taskkill, "/T", "/F", "/PID", strconv.Itoa(pid))
	cmd.Stdin = nil
	_ = cmd.Run()
}
