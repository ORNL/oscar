//go:build !windows

package runtime

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"syscall"
	"time"
)

var deploymentUUIDRe = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// DefaultStorageLockDir returns the OS-standard deployment storage lock directory
// matching oscar-storage.sh:486-494 and oscar-setup.sh:874-882.
func DefaultStorageLockDir() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_STORAGE_LOCK_DIR")); env != "" {
		return env
	}
	if runtime.GOOS == "darwin" {
		return "/private/var/run/oscar-storage"
	}
	return "/run/lock/oscar-storage"
}

// StorageLock holds an exclusive OS kernel flock on <lockDir>/<deploymentID>.lock,
// interoperating directly with oscar-storage.sh, oscar-usb-backup.sh, and oscar-host-health.sh.
type StorageLock struct {
	Path string
	fd   int
}

// AcquireStorageLock acquires a crash-safe exclusive OS flock on <lockDir>/<deploymentID>.lock.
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
	_ = os.Chmod(lockDir, 0o700)
	if err := CheckPathIsSafeDir(lockDir); err != nil {
		return nil, fmt.Errorf("storage lock directory became unsafe %s: %w", lockDir, err)
	}

	lockPath := filepath.Join(lockDir, deploymentID+".lock")
	if err := CheckPathIsSafeFile(lockPath); err != nil {
		return nil, fmt.Errorf("unsafe storage lock file %s: %w", lockPath, err)
	}

	fd, err := syscall.Open(lockPath, syscall.O_RDWR|syscall.O_CREAT|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open storage lock file %s: %w", lockPath, err)
	}
	_ = syscall.Fchmod(fd, 0o600)

	deadline := time.Now().Add(waitTimeout)
	for {
		err = syscall.Flock(fd, syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return &StorageLock{Path: lockPath, fd: fd}, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EAGAIN) {
			_ = syscall.Close(fd)
			return nil, fmt.Errorf("flock %s: %w", lockPath, err)
		}
		if time.Now().After(deadline) {
			_ = syscall.Close(fd)
			return nil, fmt.Errorf("another OSCAR storage administration command is already holding %s", lockPath)
		}
		time.Sleep(100 * time.Millisecond)
	}
}

// Release unlocks and closes the underlying file descriptor without unlinking the
// persistent lock inode (preserving flock coordination across concurrent waiters).
func (l *StorageLock) Release() {
	if l == nil || l.fd < 0 {
		return
	}
	_ = syscall.Flock(l.fd, syscall.LOCK_UN)
	_ = syscall.Close(l.fd)
	l.fd = -1
}

// IsStorageLockHeld performs a non-blocking flock probe on <lockDir>/<deploymentID>.lock
// without creating or mutating the lock file. Returns true iff another process holds the lock.
func IsStorageLockHeld(lockDir, deploymentID string) bool {
	if deploymentID == "" || strings.Contains(deploymentID, "/") || strings.Contains(deploymentID, "\\") || strings.Contains(deploymentID, "..") {
		return false
	}
	if strings.TrimSpace(lockDir) == "" {
		lockDir = DefaultStorageLockDir()
	}
	lockPath := filepath.Join(lockDir, deploymentID+".lock")
	fd, err := syscall.Open(lockPath, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return false
	}
	defer syscall.Close(fd)
	if err := syscall.Flock(fd, syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN)
	}
	_ = syscall.Flock(fd, syscall.LOCK_UN)
	return false
}
