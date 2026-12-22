//go:build darwin

package hosthealth

import (
	"context"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func populatePlatformHealth(ctx context.Context, releaseDir string, now time.Time, snap *Snapshot) {
	snap.ContainerRuntime = "macos-lima"
	fam := "macOS"
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if out, err := exec.CommandContext(cctx, "sw_vers", "-productVersion").Output(); err == nil {
		if ver := strings.TrimSpace(string(out)); ver != "" {
			fam = "macOS " + ver
		}
	}
	snap.OSFamily = &fam
	prettyCopy := fam
	snap.HostOSPrettyName = &prettyCopy

	arch := runtime.GOARCH
	if out, err := exec.CommandContext(cctx, "uname", "-m").Output(); err == nil {
		if a := strings.TrimSpace(string(out)); a != "" {
			arch = a
		}
	}
	snap.HostArchitecture = &arch

	if out, err := exec.CommandContext(cctx, "sysctl", "-n", "machdep.cpu.brand_string").Output(); err == nil {
		if m := collapseSpaces(string(out)); m != "" {
			if len(m) > 120 {
				m = m[:120]
			}
			snap.HostCPUModel = &m
		}
	}
	if cores := runtime.NumCPU(); cores > 0 {
		snap.HostCPUCores = &cores
	}
	if out, err := exec.CommandContext(cctx, "sysctl", "-n", "hw.memsize").Output(); err == nil {
		if b, err := strconv.ParseUint(strings.TrimSpace(string(out)), 10, 64); err == nil {
			snap.HostMemoryTotalBytes = &b
		}
	}

	target := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_DISK_PATH"))
	if target == "" {
		target = releaseDir
	}
	var st syscall.Statfs_t
	if err := syscall.Statfs(target, &st); err == nil && st.Blocks > 0 {
		bsize := uint64(st.Bsize)
		total := st.Blocks * bsize
		var used uint64
		if st.Blocks >= st.Bfree {
			used = (st.Blocks - st.Bfree) * bsize
		}
		pct := roundTo((float64(used)/float64(total))*100.0, 1)
		snap.DiskTotalBytes = &total
		snap.DiskUsedBytes = &used
		snap.DiskUsedPct = &pct
		if st.Files > 0 {
			iTotal := st.Files
			var iUsed uint64
			if st.Files >= st.Ffree {
				iUsed = st.Files - st.Ffree
			}
			iPct := roundTo((float64(iUsed)/float64(iTotal))*100.0, 1)
			snap.InodeTotalCount = &iTotal
			snap.InodeUsedCount = &iUsed
			snap.InodeUsedPct = &iPct
		}
	}

	usbCfg := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG"))
	if usbCfg == "" {
		usbCfg = "/etc/oscar/usb-backup.env"
	}
	CollectBackupMetadata(releaseDir, usbCfg, now, snap)
}
