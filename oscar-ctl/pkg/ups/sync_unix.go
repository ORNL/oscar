//go:build !windows

package ups

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"syscall"
)

func isPrivilegedHost() bool {
	return os.Geteuid() == 0
}

func checkProcessAlive(_ *os.Process, pid int) bool {
	if pid <= 0 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

func syncHostFilesystems() {
	syscall.Sync()
}

func defaultPowerOffHost(ctx context.Context) error {
	if _, err := exec.LookPath("systemctl"); err == nil {
		cmd := exec.CommandContext(ctx, "systemctl", "poweroff", "--no-wall")
		cmd.Stdin = nil
		if err := cmd.Run(); err == nil {
			return nil
		}
		cmd2 := exec.CommandContext(ctx, "systemctl", "poweroff")
		cmd2.Stdin = nil
		if err := cmd2.Run(); err == nil {
			return nil
		}
	}
	if _, err := exec.LookPath("shutdown"); err == nil {
		cmd := exec.CommandContext(ctx, "shutdown", "-h", "now")
		cmd.Stdin = nil
		return cmd.Run()
	}
	return errors.New("neither systemctl nor shutdown is available to power off host")
}
