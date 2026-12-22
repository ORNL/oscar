//go:build windows

package lifecycle

import (
	"bufio"
	"os"
	"strings"
	"syscall"
	"unsafe"
)

const winEnableEchoInput = 0x0004

var (
	modKernel32TTY     = syscall.NewLazyDLL("kernel32.dll")
	procGetConsoleMode = modKernel32TTY.NewProc("GetConsoleMode")
	procSetConsoleMode = modKernel32TTY.NewProc("SetConsoleMode")
)

func isTerminalFile(f *os.File) bool {
	var mode uint32
	r, _, _ := procGetConsoleMode.Call(f.Fd(), uintptr(unsafe.Pointer(&mode)))
	return r != 0
}

func readHiddenLineTTY(f *os.File) (string, error) {
	var oldMode uint32
	if r, _, err := procGetConsoleMode.Call(f.Fd(), uintptr(unsafe.Pointer(&oldMode))); r == 0 {
		return "", err
	}
	newMode := oldMode &^ winEnableEchoInput
	if r, _, err := procSetConsoleMode.Call(f.Fd(), uintptr(newMode)); r == 0 {
		return "", err
	}
	defer procSetConsoleMode.Call(f.Fd(), uintptr(oldMode))

	line, err := bufio.NewReader(f).ReadString('\n')
	if err != nil && len(line) == 0 {
		return "", err
	}
	return strings.TrimRight(line, "\r\n"), nil
}
