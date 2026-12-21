//go:build linux

package hosthealth

import (
	"bufio"
	"context"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

func populatePlatformHealth(_ context.Context, releaseDir string, snap *Snapshot) {
	snap.ContainerRuntime = "linux-dockerd"

	// Pretty OS name from /etc/os-release
	if f, err := os.Open("/etc/os-release"); err == nil {
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			if k, v, ok := strings.Cut(sc.Text(), "="); ok && k == "PRETTY_NAME" {
				clean := strings.Trim(v, `"`)
				snap.OSFamily = &clean
				snap.HostOSPrettyName = &clean
				break
			}
		}
		_ = f.Close()
	}

	// CPU model from /proc/cpuinfo
	if f, err := os.Open("/proc/cpuinfo"); err == nil {
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			if k, v, ok := strings.Cut(sc.Text(), ":"); ok && strings.TrimSpace(k) == "model name" {
				m := strings.TrimSpace(v)
				snap.HostCPUModel = &m
				break
			}
		}
		_ = f.Close()
	}

	// Total RAM from /proc/meminfo
	if f, err := os.Open("/proc/meminfo"); err == nil {
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			if strings.HasPrefix(sc.Text(), "MemTotal:") {
				fields := strings.Fields(sc.Text())
				if len(fields) >= 2 {
					if kb, err := strconv.ParseUint(fields[1], 10, 64); err == nil {
						bytes := kb * 1024
						snap.HostMemoryTotalBytes = &bytes
					}
				}
				break
			}
		}
		_ = f.Close()
	}

	// Disk & inode stats for releaseDir
	var st syscall.Statfs_t
	if err := syscall.Statfs(releaseDir, &st); err == nil && st.Blocks > 0 {
		total := st.Blocks * uint64(st.Bsize)
		free := st.Bavail * uint64(st.Bsize)
		used := total - free
		pct := math.Round((float64(used)/float64(total))*1000) / 10
		snap.DiskTotalBytes = &total
		snap.DiskUsedBytes = &used
		snap.DiskUsedPct = &pct
		if st.Files > 0 {
			iTotal := st.Files
			iUsed := st.Files - st.Ffree
			iPct := math.Round((float64(iUsed)/float64(iTotal))*1000) / 10
			snap.InodeTotalCount = &iTotal
			snap.InodeUsedCount = &iUsed
			snap.InodeUsedPct = &iPct
		}
	}

	// /dev/shm size
	var shmSt syscall.Statfs_t
	if err := syscall.Statfs("/dev/shm", &shmSt); err == nil && shmSt.Blocks > 0 {
		shmBytes := shmSt.Blocks * uint64(shmSt.Bsize)
		snap.HostShmBytes = &shmBytes
	}

	// /boot free space
	var bootSt syscall.Statfs_t
	if err := syscall.Statfs("/boot", &bootSt); err == nil && bootSt.Blocks > 0 {
		total := bootSt.Blocks * uint64(bootSt.Bsize)
		free := bootSt.Bavail * uint64(bootSt.Bsize)
		usedPct := math.Round((float64(total-free)/float64(total))*1000) / 10
		snap.HostBootFreeBytes = &free
		snap.HostBootUsedPct = &usedPct
	}

	// Thermal max across /sys/class/thermal/thermal_zone*/temp
	if zones, err := filepath.Glob("/sys/class/thermal/thermal_zone*/temp"); err == nil {
		maxC := -1.0
		for _, z := range zones {
			if raw, err := os.ReadFile(z); err == nil {
				if mc, err := strconv.ParseFloat(strings.TrimSpace(string(raw)), 64); err == nil {
					c := mc / 1000.0
					if c > 0 && c < 130 && c > maxC {
						maxC = c
					}
				}
			}
		}
		if maxC > 0 {
			rounded := math.Round(maxC*10) / 10
			snap.CPUTempCMax = &rounded
		}
	}

	// Reboot required indicator
	_, err := os.Stat("/var/run/reboot-required")
	rebootReq := err == nil
	snap.HostOSRebootRequired = &rebootReq
}
