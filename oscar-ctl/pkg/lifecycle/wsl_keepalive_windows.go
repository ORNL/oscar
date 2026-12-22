//go:build windows

package lifecycle

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

var (
	modKernel32KA    = syscall.NewLazyDLL("kernel32.dll")
	procMoveFileExKA = modKernel32KA.NewProc("MoveFileExW")
)

func atomicWriteKeepaliveFile(dst string, data []byte) error {
	var rb [6]byte
	_, _ = rand.Read(rb[:])
	tmp := filepath.Join(filepath.Dir(dst), "."+filepath.Base(dst)+".tmp."+hex.EncodeToString(rb[:]))
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	srcPtr, err := syscall.UTF16PtrFromString(tmp)
	if err != nil {
		_ = os.Remove(tmp)
		return err
	}
	dstPtr, err := syscall.UTF16PtrFromString(dst)
	if err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if r1, _, callErr := procMoveFileExKA.Call(uintptr(unsafe.Pointer(srcPtr)), uintptr(unsafe.Pointer(dstPtr)), 0x9); r1 == 0 {
		_ = os.Remove(tmp)
		return fmt.Errorf("MoveFileExW failed: %w", callErr)
	}
	return nil
}

func resolveWslKeepalivePausePath() (string, bool) {
	if env := strings.TrimSpace(os.Getenv("OSCAR_WSL_KEEPALIVE_PAUSE_PATH")); env != "" {
		return env, false
	}
	progData := strings.TrimSpace(os.Getenv("ProgramData"))
	if progData == "" {
		progData = `C:\ProgramData`
	}
	return filepath.Join(progData, "OSCAR", "wsl-keepalive.paused"), true
}

// StopWslKeepalive pauses the Windows OSCAR-WSL-BootStart keepalive task and terminates
// ONLY wsl.exe processes whose command line contains "oscar-wsl-keepalive" (never running
// wsl --shutdown or touching unrelated WSL processes), matching oscar-windows-runtime.ps1:1368-1447.
func StopWslKeepalive(ctx context.Context, setPause bool) error {
	if setPause {
		pausePath, isDefault := resolveWslKeepalivePausePath()
		parent := filepath.Dir(pausePath)
		if err := runtime.CheckPathIsSafeDir(parent); err != nil {
			return fmt.Errorf("unsafe wsl-keepalive pause directory %s: %w", parent, err)
		}
		if err := os.MkdirAll(parent, 0o700); err != nil {
			return fmt.Errorf("create wsl-keepalive pause directory %s: %w", parent, err)
		}
		if isDefault {
			_ = runtime.ProtectSecretPath(parent, "None")
		}
		if err := runtime.CheckPathIsSafeFile(pausePath); err != nil {
			return fmt.Errorf("unsafe wsl-keepalive pause file %s: %w", pausePath, err)
		}
		payload := fmt.Sprintf("pausedAtUtc=%s\n", time.Now().UTC().Format(time.RFC3339))
		if err := atomicWriteKeepaliveFile(pausePath, []byte(payload)); err != nil {
			return fmt.Errorf("write wsl-keepalive pause marker: %w", err)
		}
		if isDefault {
			_ = runtime.ProtectSecretPath(pausePath, "None")
		}
	}

	// Best-effort: stop OSCAR-WSL-BootStart Scheduled Task if present.
	tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	_ = exec.CommandContext(tctx, "schtasks.exe", "/End", "/TN", "OSCAR-WSL-BootStart").Run()

	// Best-effort: kill ONLY wsl.exe processes matching "oscar-wsl-keepalive".
	kctx, kcancel := context.WithTimeout(ctx, 10*time.Second)
	defer kcancel()
	psExe := filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
	if _, err := os.Stat(psExe); err != nil {
		psExe = "powershell.exe"
	}
	out, err := exec.CommandContext(
		kctx,
		psExe, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command",
		`Get-CimInstance Win32_Process -Filter "Name='wsl.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -and $_.CommandLine -match 'oscar-wsl-keepalive' } | ForEach-Object { $_.ProcessId }`,
	).Output()
	if err == nil {
		for _, line := range strings.Split(strings.ReplaceAll(string(out), "\r\n", "\n"), "\n") {
			pidStr := strings.TrimSpace(line)
			if pid, perr := strconv.Atoi(pidStr); perr == nil && pid > 0 {
				if p, ferr := os.FindProcess(pid); ferr == nil {
					_ = p.Kill()
				}
			}
		}
	}
	return nil
}
