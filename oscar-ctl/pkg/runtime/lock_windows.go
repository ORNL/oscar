//go:build windows

package runtime

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

var (
	deploymentUUIDRe = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	procLockFileEx   = modKernel32Runtime.NewProc("LockFileEx")
	procUnlockFileEx = modKernel32Runtime.NewProc("UnlockFileEx")
)

const (
	lockfileFailImmediately = 0x00000001
	lockfileExclusiveLock   = 0x00000002
)

// DefaultStorageLockDir returns the Windows deployment lock directory.
func DefaultStorageLockDir() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_STORAGE_LOCK_DIR")); env != "" {
		return env
	}
	progData := strings.TrimSpace(os.Getenv("ProgramData"))
	if progData == "" {
		progData = `C:\ProgramData`
	}
	return filepath.Join(progData, "OSCAR", "locks")
}

// StorageLock holds an exclusive Windows LockFileEx lock on <lockDir>/<deploymentID>.lock.
type StorageLock struct {
	Path string
	file *os.File
}

// AcquireStorageLock acquires an exclusive LockFileEx lock on <lockDir>/<deploymentID>.lock.
func AcquireStorageLock(lockDir, deploymentID string, waitTimeout time.Duration) (*StorageLock, error) {
	if !deploymentUUIDRe.MatchString(deploymentID) {
		return nil, fmt.Errorf("invalid OSCAR_DEPLOYMENT_ID %q: must be a canonical UUID", deploymentID)
	}
	if strings.TrimSpace(lockDir) == "" {
		lockDir = DefaultStorageLockDir()
	}
	if err := CheckPathIsSafeDir(lockDir); err != nil {
		return nil, fmt.Errorf("unsafe storage lock directory %s: %w", lockDir, err)
	}
	if err := os.MkdirAll(lockDir, 0o700); err != nil {
		return nil, fmt.Errorf("create storage lock directory %s: %w", lockDir, err)
	}
	lockPath := filepath.Join(lockDir, deploymentID+".lock")
	if err := CheckPathIsSafeFile(lockPath); err != nil {
		return nil, fmt.Errorf("unsafe storage lock file %s: %w", lockPath, err)
	}
	f, err := os.OpenFile(lockPath, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open storage lock file %s: %w", lockPath, err)
	}
	deadline := time.Now().Add(waitTimeout)
	for {
		var ov syscall.Overlapped
		r1, _, _ := procLockFileEx.Call(
			f.Fd(),
			uintptr(lockfileExclusiveLock|lockfileFailImmediately),
			0,
			1,
			0,
			uintptr(unsafe.Pointer(&ov)),
		)
		if r1 != 0 {
			return &StorageLock{Path: lockPath, file: f}, nil
		}
		if time.Now().After(deadline) {
			_ = f.Close()
			return nil, fmt.Errorf("another OSCAR storage administration command is already holding %s", lockPath)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// Release unlocks and closes the Windows lock handle.
func (l *StorageLock) Release() {
	if l == nil || l.file == nil {
		return
	}
	var ov syscall.Overlapped
	_, _, _ = procUnlockFileEx.Call(l.file.Fd(), 0, 1, 0, uintptr(unsafe.Pointer(&ov)))
	_ = l.file.Close()
	l.file = nil
}

// IsStorageLockHeld performs a non-blocking exclusive lock probe on <lockDir>/<deploymentID>.lock.
func IsStorageLockHeld(lockDir, deploymentID string) bool {
	if deploymentID == "" || strings.ContainsAny(deploymentID, `/\`) || strings.Contains(deploymentID, "..") {
		return false
	}
	if strings.TrimSpace(lockDir) == "" {
		lockDir = DefaultStorageLockDir()
	}
	lockPath := filepath.Join(lockDir, deploymentID+".lock")
	if err := CheckPathIsSafeFile(lockPath); err != nil {
		return false
	}
	f, err := os.OpenFile(lockPath, os.O_RDWR, 0)
	if err != nil {
		return false
	}
	defer f.Close()
	var ov syscall.Overlapped
	r1, _, _ := procLockFileEx.Call(
		f.Fd(),
		uintptr(lockfileExclusiveLock|lockfileFailImmediately),
		0,
		1,
		0,
		uintptr(unsafe.Pointer(&ov)),
	)
	if r1 == 0 {
		return true
	}
	_, _, _ = procUnlockFileEx.Call(f.Fd(), 0, 1, 0, uintptr(unsafe.Pointer(&ov)))
	return false
}
