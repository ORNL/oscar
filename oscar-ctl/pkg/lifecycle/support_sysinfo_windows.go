//go:build windows

package lifecycle

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func collectHostSystemInfo(ctx context.Context, releaseDir, releaseVer string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "Generated At (UTC): %s\n", time.Now().UTC().Format(time.RFC3339))
	fmt.Fprintf(&b, "Platform:           %s/%s\n", runtime.GOOS, runtime.GOARCH)
	fmt.Fprintf(&b, "Release Directory:  %s\n", releaseDir)
	fmt.Fprintf(&b, "Release Version:    %s\n", releaseVer)
	fmt.Fprintf(&b, "Administrator:      %t\n", oscarRt.IsPrivilegedHost())
	if hn, err := os.Hostname(); err == nil {
		fmt.Fprintf(&b, "Hostname:           %s\n", hn)
	}

	runSection := func(title, bin string, args ...string) {
		cctx, cancel := context.WithTimeout(ctx, 8*time.Second)
		defer cancel()
		out, err := exec.CommandContext(cctx, bin, args...).CombinedOutput()
		if err != nil && len(out) == 0 {
			return
		}
		// Strip UTF-16LE NULs from wsl.exe output if present
		clean := strings.ReplaceAll(string(out), "\x00", "")
		fmt.Fprintf(&b, "\n--- %s ---\n%s\n", title, strings.TrimRight(clean, "\r\n"))
	}

	if home, err := os.UserHomeDir(); err == nil {
		wslCfg := filepath.Join(home, ".wslconfig")
		if raw, rerr := oscarRt.ReadRegularFileBounded(wslCfg, 32768); rerr == nil {
			fmt.Fprintf(&b, "\n--- .wslconfig ---\n%s\n", strings.TrimRight(string(raw), "\r\n"))
		}
	}
	runSection("wsl --status", "wsl.exe", "--status")
	runSection("wsl -l -v", "wsl.exe", "-l", "-v")
	runSection("systeminfo (summary)", "cmd.exe", "/c", "ver")
	return b.String()
}

func chownToSudoCallerBestEffort(_ string) {}
