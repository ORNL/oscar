//go:build !windows

package lifecycle

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"time"
)

func collectHostSystemInfo(ctx context.Context, releaseDir, releaseVer string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "Generated At (UTC): %s\n", time.Now().UTC().Format(time.RFC3339))
	fmt.Fprintf(&b, "Platform:           %s/%s\n", runtime.GOOS, runtime.GOARCH)
	fmt.Fprintf(&b, "Release Directory:  %s\n", releaseDir)
	fmt.Fprintf(&b, "Release Version:    %s\n", releaseVer)
	fmt.Fprintf(&b, "Effective UID:      %d (SUDO_USER=%s)\n", os.Geteuid(), os.Getenv("SUDO_USER"))
	if hn, err := os.Hostname(); err == nil {
		fmt.Fprintf(&b, "Hostname:           %s\n", hn)
	}

	runSection := func(title, bin string, args ...string) {
		cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		out, err := exec.CommandContext(cctx, bin, args...).CombinedOutput()
		if err != nil && len(out) == 0 {
			return
		}
		fmt.Fprintf(&b, "\n--- %s ---\n%s\n", title, strings.TrimRight(string(out), "\r\n"))
	}

	runSection("uname -a", "uname", "-a")
	if raw, err := os.ReadFile("/etc/os-release"); err == nil {
		fmt.Fprintf(&b, "\n--- /etc/os-release ---\n%s\n", strings.TrimRight(string(raw), "\r\n"))
	}
	runSection("uptime", "uptime")
	runSection("free -h", "free", "-h")
	runSection("df -h", "df", "-h")
	runSection("docker version", "docker", "version")
	runSection("docker compose version", "docker", "compose", "version")
	return b.String()
}

func chownToSudoCallerBestEffort(path string) {
	if os.Geteuid() != 0 {
		return
	}
	uidStr := strings.TrimSpace(os.Getenv("SUDO_UID"))
	gidStr := strings.TrimSpace(os.Getenv("SUDO_GID"))
	if uidStr == "" || gidStr == "" {
		return
	}
	uid, uerr := strconv.Atoi(uidStr)
	gid, gerr := strconv.Atoi(gidStr)
	if uerr != nil || gerr != nil || uid <= 0 || gid < 0 {
		return
	}
	_ = os.Chown(path, uid, gid)
}
