//go:build darwin

package hosthealth

import (
	"context"
	"math"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func populatePlatformHealth(ctx context.Context, releaseDir string, snap *Snapshot) {
	snap.ContainerRuntime = "macos-lima"
	fam := "macOS"
	snap.OSFamily = &fam

	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if out, err := exec.CommandContext(cctx, "sw_vers", "-productVersion").Output(); err == nil {
		pretty := "macOS " + strings.TrimSpace(string(out))
		snap.HostOSPrettyName = &pretty
	}
	if out, err := exec.CommandContext(cctx, "sysctl", "-n", "hw.memsize").Output(); err == nil {
		if b, err := strconv.ParseUint(strings.TrimSpace(string(out)), 10, 64); err == nil {
			snap.HostMemoryTotalBytes = &b
		}
	}
	var st syscall.Statfs_t
	if err := syscall.Statfs(releaseDir, &st); err == nil && st.Blocks > 0 {
		total := st.Blocks * uint64(st.Bsize)
		free := st.Bavail * uint64(st.Bsize)
		used := total - free
		pct := math.Round((float64(used)/float64(total))*1000) / 10
		snap.DiskTotalBytes = &total
		snap.DiskUsedBytes = &used
		snap.DiskUsedPct = &pct
	}
}
