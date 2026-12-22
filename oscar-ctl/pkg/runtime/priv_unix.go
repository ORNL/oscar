//go:build !windows

package runtime

import "os"

// IsPrivilegedHost reports whether the current process has root privileges on Unix.
func IsPrivilegedHost() bool {
	return os.Geteuid() == 0
}
