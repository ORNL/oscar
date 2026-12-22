//go:build windows

package runtime

import "syscall"

var (
	modShell32Rt      = syscall.NewLazyDLL("shell32.dll")
	procIsUserAnAdmin = modShell32Rt.NewProc("IsUserAnAdmin")
)

// IsPrivilegedHost reports whether the current process is elevated as a Windows Administrator.
func IsPrivilegedHost() bool {
	r1, _, _ := procIsUserAnAdmin.Call()
	return r1 != 0
}
