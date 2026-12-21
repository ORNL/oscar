//go:build !windows

package runtime

import (
	"errors"
	"syscall"
)

func isProcessAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	if err == nil {
		return true
	}
	// ESRCH means no such process exists; EPERM means it exists under another UID.
	return !errors.Is(err, syscall.ESRCH)
}
