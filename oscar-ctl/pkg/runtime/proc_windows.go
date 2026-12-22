//go:build windows

package runtime

import (
	"syscall"
	"unsafe"
)

const (
	processQueryLimitedInformation = 0x1000
	stillActiveExitCode            = 259
)

var (
	modKernel32Runtime     = syscall.NewLazyDLL("kernel32.dll")
	procGetExitCodeProcess = modKernel32Runtime.NewProc("GetExitCodeProcess")
)

func isProcessAlive(pid int) bool {
	if pid <= 0 {
		return false
	}
	h, err := syscall.OpenProcess(processQueryLimitedInformation, false, uint32(pid))
	if err != nil {
		return err == syscall.ERROR_ACCESS_DENIED
	}
	defer syscall.CloseHandle(h)
	var exitCode uint32
	r1, _, _ := procGetExitCodeProcess.Call(uintptr(h), uintptr(unsafe.Pointer(&exitCode)))
	if r1 == 0 {
		return true
	}
	return exitCode == stillActiveExitCode
}
