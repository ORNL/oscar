//go:build windows

package ups

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"unsafe"
)

var (
	procGetExitCodeProcessUPS = modKernel32UPS.NewProc("GetExitCodeProcess")
	modShell32UPS             = syscall.NewLazyDLL("shell32.dll")
	procIsUserAnAdminUPS      = modShell32UPS.NewProc("IsUserAnAdmin")
)

func isPrivilegedHost() bool {
	r1, _, _ := procIsUserAnAdminUPS.Call()
	return r1 != 0
}

func checkProcessAlive(_ *os.Process, pid int) bool {
	if pid <= 0 {
		return false
	}
	const processQueryLimitedInformation = 0x1000
	const stillActiveExitCode = 259
	h, err := syscall.OpenProcess(processQueryLimitedInformation, false, uint32(pid))
	if err != nil {
		return err == syscall.ERROR_ACCESS_DENIED
	}
	defer syscall.CloseHandle(h)
	var exitCode uint32
	r1, _, _ := procGetExitCodeProcessUPS.Call(uintptr(h), uintptr(unsafe.Pointer(&exitCode)))
	if r1 == 0 {
		return true
	}
	return exitCode == stillActiveExitCode
}

func syncHostFilesystems() {
	// Windows flushes volumes during shutdown.exe /s.
}

func defaultPowerOffHost(ctx context.Context) error {
	bin := filepath.Join(os.Getenv("SystemRoot"), `System32\shutdown.exe`)
	if _, err := os.Stat(bin); err != nil {
		bin = "shutdown.exe"
	}
	cmd := exec.CommandContext(ctx, bin, "/s", "/t", "0", "/f")
	cmd.Stdin = nil
	return cmd.Run()
}
