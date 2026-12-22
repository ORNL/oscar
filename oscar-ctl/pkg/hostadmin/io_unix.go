//go:build !windows

package hostadmin

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// readRegularNoFollowNonBlock opens path with O_RDONLY|O_NOFOLLOW|O_NONBLOCK so FIFOs
// and symlinks never block or redirect host-admin reads, enforcing a strict byte cap.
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

// atomicWriteFileReplaceSymlink writes data to a fresh temp file in the same directory
// and atomically renames it over dstPath WITHOUT following a symlink at dstPath (replacing
// a malicious symlink safely without mutating the symlink's target, matching
// test-host-admin-bridge.sh:610-626).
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
	if os.Geteuid() == 0 {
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

func ensureDirContainerOwned(path string, mode os.FileMode) error {
	if err := oscarRt.CheckPathIsSafeDir(path); err != nil {
		return err
	}
	if err := os.MkdirAll(path, mode); err != nil {
		return err
	}
	_ = os.Chmod(path, mode)
	if os.Geteuid() == 0 {
		_ = os.Chown(path, ContainerUID, ContainerGID)
	}
	return nil
}

// shredAndUnlink overwrites a regular non-symlink file with zeros and unlinks it.
func shredAndUnlink(path string) {
	fi, err := os.Lstat(path)
	if err != nil {
		return
	}
	if fi.Mode().IsRegular() && fi.Mode()&os.ModeSymlink == 0 && fi.Size() > 0 && fi.Size() <= MaxSecretKeyBytes*4 {
		if fd, oerr := syscall.Open(path, syscall.O_WRONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0); oerr == nil {
			f := os.NewFile(uintptr(fd), path)
			zeros := make([]byte, fi.Size())
			_, _ = f.Write(zeros)
			_ = f.Sync()
			_ = f.Close()
		}
	}
	_ = os.Remove(path)
}

func defaultHostAdminLockPath() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_HOST_ADMIN_LOCK_FILE")); env != "" {
		return env
	}
	if os.Geteuid() == 0 {
		return "/run/oscar/host-admin.lock"
	}
	return filepath.Join(os.TempDir(), fmt.Sprintf("oscar-host-admin-%d.lock", os.Geteuid()))
}

// acquireAgentLock acquires a non-blocking exclusive flock on Unix so overlapping
// 5-second timer invocations never collide.
func acquireAgentLock(lockPath string) (release func(), acquired bool, err error) {
	if lockPath == "" {
		lockPath = defaultHostAdminLockPath()
	}
	parent := filepath.Dir(lockPath)
	mode := os.FileMode(0o755)
	if parent == "/run/oscar" && os.Geteuid() == 0 {
		mode = 0o700
	}
	if err := os.MkdirAll(parent, mode); err != nil {
		return nil, false, err
	}
	if parent == "/run/oscar" && os.Geteuid() == 0 {
		_ = os.Chmod(parent, 0o700)
	}
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, false, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = f.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN) {
			return nil, false, nil
		}
		return nil, false, err
	}
	return func() {
		_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
		_ = f.Close()
	}, true, nil
}

func isHostAdminBridgeDisabledWindows() bool {
	return false
}

// runManagedSubprocess runs a child process in its own process group (Setpgid),
// refreshes busy heartbeats periodically, caps combined output to MaxCaptureBytes,
// and terminates the entire process group on timeout (returning exitCode=124).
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
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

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
			killProcessGroupUnix(cmd.Process.Pid)
			waitErr = <-waitCh
			goto done
		case <-ctx.Done():
			killProcessGroupUnix(cmd.Process.Pid)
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

func killProcessGroupUnix(pid int) {
	if pid <= 0 {
		return
	}
	_ = syscall.Kill(-pid, syscall.SIGTERM)
	time.Sleep(500 * time.Millisecond)
	_ = syscall.Kill(-pid, syscall.SIGKILL)
}
