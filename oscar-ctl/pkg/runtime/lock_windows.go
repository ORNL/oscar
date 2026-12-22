//go:build windows

package runtime

import (
	"errors"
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
	procCreateFileW  = modKernel32Runtime.NewProc("CreateFileW")
)

const (
	lockfileFailImmediately = 0x00000001
	lockfileExclusiveLock   = 0x00000002
	winGenericRead          = 0x80000000
	winGenericWrite         = 0x40000000
	winOpenExisting         = 3
	winFileAttrNormal       = 0x80
	winErrSharingViolation  = 32
	winErrLockViolation     = 33
)

// DefaultStorageLockDir returns the Windows deployment lock directory
// matching oscar-storage.ps1, oscar-usb-backup.ps1, oscar-setup.ps1, and oscar-update.ps1.
func DefaultStorageLockDir() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_STORAGE_LOCK_DIR")); env != "" {
		return env
	}
	progData := strings.TrimSpace(os.Getenv("ProgramData"))
	if progData == "" {
		progData = `C:\ProgramData`
	}
	return filepath.Join(progData, "OSCAR", "StorageLocks")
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
	deadline := time.Now().Add(waitTimeout)
	var f *os.File
	for {
		if f == nil {
			if err := CheckPathIsSafeFile(lockPath); err != nil {
				return nil, fmt.Errorf("unsafe storage lock file %s: %w", lockPath, err)
			}
			opened, err := os.OpenFile(lockPath, os.O_RDWR|os.O_CREATE, 0o600)
			if err != nil {
				if isWindowsLockContentionErr(err) {
					if !time.Now().Before(deadline) {
						return nil, fmt.Errorf("another OSCAR storage administration command is already holding %s", lockPath)
					}
					time.Sleep(100 * time.Millisecond)
					continue
				}
				return nil, fmt.Errorf("open storage lock file %s: %w", lockPath, err)
			}
			f = opened
		}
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
		if !time.Now().Before(deadline) {
			_ = f.Close()
			return nil, fmt.Errorf("another OSCAR storage administration command is already holding %s", lockPath)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func isWindowsLockContentionErr(err error) bool {
	var errno syscall.Errno
	if errors.As(err, &errno) {
		return errno == winErrSharingViolation || errno == winErrLockViolation
	}
	return false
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

// IsStorageLockHeld performs a non-blocking exclusive share-mode + LockFileEx probe on
// <lockDir>/<deploymentID>.lock so it interoperates with BOTH PowerShell's
// [IO.File]::Open(..., FileShare.None) (ERROR_SHARING_VIOLATION=32) and Win32 LockFileEx.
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
	if _, err := os.Lstat(lockPath); err != nil {
		return false
	}
	ptr, err := syscall.UTF16PtrFromString(lockPath)
	if err != nil {
		return false
	}
	// Open with dwShareMode=0 (FileShare.None) to detect PowerShell exclusive FileStream locks.
	h, _, callErr := procCreateFileW.Call(
		uintptr(unsafe.Pointer(ptr)),
		uintptr(winGenericRead|winGenericWrite),
		0, // dwShareMode = 0 (exclusive)
		0,
		uintptr(winOpenExisting),
		uintptr(winFileAttrNormal),
		0,
	)
	if syscall.Handle(h) == syscall.InvalidHandle {
		if errno, ok := callErr.(syscall.Errno); ok {
			return errno == winErrSharingViolation || errno == winErrLockViolation
		}
		return false
	}
	defer syscall.CloseHandle(syscall.Handle(h))
	var ov syscall.Overlapped
	r1, _, _ := procLockFileEx.Call(
		h,
		uintptr(lockfileExclusiveLock|lockfileFailImmediately),
		0,
		1,
		0,
		uintptr(unsafe.Pointer(&ov)),
	)
	if r1 == 0 {
		return true
	}
	_, _, _ = procUnlockFileEx.Call(h, 0, 1, 0, uintptr(unsafe.Pointer(&ov)))
	return false
}
