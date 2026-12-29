//go:build linux

package hosthealth

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	flatDirSizeFastEstimateBytes = 262144 // 256 KiB O(1) ext4 directory slab guard
	flatDirScandirCap            = 5001
	maxPauseMarkerBytes          = 4096
)

var (
	watchdogActiveRe = regexp.MustCompile(`(?m)^\s*RuntimeWatchdogSec=[1-9]`)
	nvmePartRe       = regexp.MustCompile(`^(nvme[0-9]+n[0-9]+)p[0-9]+$`)
	sdPartRe         = regexp.MustCompile(`^([sv]d[a-z]+)[0-9]+$`)
	safeDepIDRe      = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)
)

func populatePlatformHealth(ctx context.Context, releaseDir string, now time.Time, snap *Snapshot) {
	snap.ContainerRuntime = "linux-dockerd"

	collectOSFamilyLinux(snap)
	collectHardwareLinux(snap)
	targetDisk := resolveTargetDiskPathLinux(releaseDir)
	collectDiskUsageLinux(targetDisk, snap)
	collectInodeUsageLinux(targetDisk, snap)
	collectMaxFlatDirEntriesLinux(snap)
	collectNVMeSmartLinux(ctx, targetDisk, snap)
	collectUSBBackupHealthLinux(ctx, releaseDir, now, snap)
	collectCPUThermalLinux(snap)
	collectNICStatsLinux(ctx, snap)
	collectNTPSyncLinux(ctx, snap)
	collectWatchdogStatusLinux(ctx, snap)
	collectLinuxOSPatchHealth(ctx, releaseDir, snap)
	collectAcademyHealthLinux(releaseDir, snap)
}

// collectAcademyHealthLinux reads strictly redacted, zero-secret OSCAR Academy
// status metadata when academy.env exists (zero docker.sock access, zero host
// SOP paths, zero trainee usernames or hashes).
func collectAcademyHealthLinux(releaseDir string, snap *Snapshot) {
	academyDir := strings.TrimSpace(os.Getenv("OSCAR_ACADEMY_DIR"))
	if academyDir == "" {
		if ef, err := oscarRt.LoadEnvFile(filepath.Join(releaseDir, ".env")); err == nil {
			if arch := strings.TrimSpace(ef.Get("OSCAR_ARCHIVE_DIR", "")); arch != "" {
				if !filepath.IsAbs(arch) {
					arch = filepath.Join(releaseDir, arch)
				}
				academyDir = filepath.Join(filepath.Dir(filepath.Clean(arch)), "academy")
			}
		}
	}
	if academyDir == "" {
		academyDir = filepath.Join(filepath.Dir(filepath.Clean(releaseDir)), "oscar-storage", "academy")
	}
	cfgPath := filepath.Join(academyDir, "academy.env")
	fi, err := os.Lstat(cfgPath)
	if err != nil || !fi.Mode().IsRegular() {
		return
	}
	aef, err := oscarRt.LoadEnvFile(cfgPath)
	if err != nil {
		return
	}
	maxSess, _ := strconv.Atoi(strings.TrimSpace(aef.Get("ACADEMY_MAX_SESSIONS", "4")))
	if maxSess <= 0 {
		maxSess = 4
	}
	runtimeDir := strings.TrimSpace(aef.Get("ACADEMY_RUNTIME_DIR", ""))
	if runtimeDir == "" {
		runtimeDir = envOrDefault("OSCAR_ACADEMY_RUNTIME_DIR", "/run/oscar-academy")
	}
	agentActive := false
	if sfi, serr := os.Lstat(filepath.Join(runtimeDir, "control", "agent.sock")); serr == nil && (sfi.Mode()&os.ModeSocket) != 0 {
		agentActive = true
	}
	tel := &AcademyTelemetry{
		Initialized:          true,
		AgentActive:          agentActive,
		AuthMode:             strings.TrimSpace(aef.Get("ACADEMY_AUTH_MODE", "")),
		TraineeVersion:       strings.TrimSpace(aef.Get("OSCAR_VERSION", "")),
		MaxSessions:          maxSess,
		EffectiveMaxSessions: maxSess,
		OrgSopConfigured:     strings.TrimSpace(aef.Get("ACADEMY_ORG_SOP_FILE", "")) != "",
	}
	snapPath := filepath.Join(runtimeDir, "sessions.json")
	if raw, rerr := oscarRt.ReadRegularFileBounded(snapPath, 131072); rerr == nil {
		var parsed struct {
			ActiveSessions       int    `json:"activeSessions"`
			EffectiveMaxSessions int    `json:"effectiveMaxSessions"`
			WaitingCount         int    `json:"waitingCount"`
			LimitingFactor       string `json:"limitingFactor"`
			Draining             bool   `json:"draining"`
			DrainReason          string `json:"drainReason"`
			OrgSopConfigured     *bool  `json:"orgSopConfigured"`
		}
		if json.Unmarshal(raw, &parsed) == nil {
			tel.ActiveSessions = parsed.ActiveSessions
			if parsed.EffectiveMaxSessions > 0 {
				tel.EffectiveMaxSessions = parsed.EffectiveMaxSessions
			}
			tel.WaitingCount = parsed.WaitingCount
			tel.LimitingFactor = parsed.LimitingFactor
			tel.Draining = parsed.Draining
			tel.DrainReason = parsed.DrainReason
			if parsed.OrgSopConfigured != nil && agentActive {
				tel.OrgSopConfigured = *parsed.OrgSopConfigured
			}
		}
	}
	snap.Academy = tel
}

func envOrDefault(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func runBoundedOutput(ctx context.Context, timeout time.Duration, name string, args ...string) ([]byte, error) {
	cctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(cctx, name, args...)
	cmd.Stdin = nil
	return cmd.Output()
}

func collectOSFamilyLinux(snap *Snapshot) {
	osRelease := envOrDefault("OSCAR_HOST_HEALTH_OS_RELEASE", "/etc/os-release")
	var pretty, name, ver string
	if raw, err := os.ReadFile(osRelease); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			line = strings.TrimSuffix(line, "\r")
			k, v, ok := strings.Cut(line, "=")
			if !ok {
				continue
			}
			v = strings.Trim(strings.TrimSpace(v), `"`)
			switch k {
			case "PRETTY_NAME":
				if pretty == "" {
					pretty = v
				}
			case "NAME":
				if name == "" {
					name = v
				}
			case "VERSION_ID":
				if ver == "" {
					ver = v
				}
			}
		}
	}
	fam := pretty
	if fam == "" && name != "" {
		if ver != "" {
			fam = name + " " + ver
		} else {
			fam = name
		}
	}
	if fam == "" {
		var u syscall.Utsname
		if syscall.Uname(&u) == nil {
			fam = strings.TrimSpace(int8CharsToString(u.Sysname[:]) + " " + int8CharsToString(u.Release[:]))
		}
		if fam == "" {
			fam = "Linux"
		}
	}
	snap.OSFamily = &fam
	prettyCopy := fam
	snap.HostOSPrettyName = &prettyCopy
}

func collectHardwareLinux(snap *Snapshot) {
	var u syscall.Utsname
	if syscall.Uname(&u) == nil {
		if arch := int8CharsToString(u.Machine[:]); arch != "" {
			snap.HostArchitecture = &arch
		}
	}
	if snap.HostArchitecture == nil {
		arch := runtime.GOARCH
		snap.HostArchitecture = &arch
	}

	if f, err := os.Open("/proc/cpuinfo"); err == nil {
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			k, v, ok := strings.Cut(sc.Text(), ":")
			if !ok {
				continue
			}
			switch strings.TrimSpace(k) {
			case "model name", "Model", "Hardware":
				m := collapseSpaces(v)
				if m != "" {
					if len(m) > 120 {
						m = m[:120]
					}
					snap.HostCPUModel = &m
					goto doneCPU
				}
			}
		}
	doneCPU:
		_ = f.Close()
	}

	cores := runtime.NumCPU()
	if cores > 0 {
		snap.HostCPUCores = &cores
	}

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

	var shmSt syscall.Statfs_t
	if err := syscall.Statfs("/dev/shm", &shmSt); err == nil && shmSt.Blocks > 0 {
		shmBytes := shmSt.Blocks * uint64(shmSt.Bsize)
		snap.HostShmBytes = &shmBytes
	}
}

func resolveTargetDiskPathLinux(releaseDir string) string {
	if p := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_DISK_PATH")); p != "" {
		if fi, err := os.Stat(p); err == nil && fi.IsDir() {
			return p
		}
	}
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(releaseDir, ".env")); err == nil {
		archiveDir := strings.TrimSpace(ef.Get("OSCAR_ARCHIVE_DIR", ""))
		if archiveDir != "" {
			if !filepath.IsAbs(archiveDir) {
				archiveDir = filepath.Join(releaseDir, archiveDir)
			}
			if fi, err := os.Stat(archiveDir); err == nil && fi.IsDir() {
				return archiveDir
			}
		}
	}
	if fi, err := os.Stat(releaseDir); err == nil && fi.IsDir() {
		return releaseDir
	}
	return "/"
}

func collectDiskUsageLinux(targetPath string, snap *Snapshot) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(targetPath, &st); err != nil || st.Blocks == 0 {
		return
	}
	bsize := uint64(st.Bsize)
	total := st.Blocks * bsize
	// Exact parity with `df -B1 --output=size,used`: used = (Blocks - Bfree) * Bsize.
	var used uint64
	if st.Blocks >= st.Bfree {
		used = (st.Blocks - st.Bfree) * bsize
	}
	pct := (float64(used) / float64(total)) * 100.0
	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	pctRounded := roundTo(pct, 1)
	snap.DiskTotalBytes = &total
	snap.DiskUsedBytes = &used
	snap.DiskUsedPct = &pctRounded
}

func collectInodeUsageLinux(targetPath string, snap *Snapshot) {
	var paths []string
	if raw := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_INODE_PATHS")); raw != "" {
		paths = strings.Split(raw, ":")
	} else {
		paths = []string{targetPath, "/var/lib/docker", "/"}
	}

	seen := map[string]bool{}
	var bestPct float64
	var bestUsed, bestTotal uint64
	found := false

	for _, p := range paths {
		p = strings.TrimSpace(p)
		if p == "" || seen[p] {
			continue
		}
		seen[p] = true
		fi, err := os.Stat(p)
		if err != nil || !fi.IsDir() {
			continue
		}
		var st syscall.Statfs_t
		if err := syscall.Statfs(p, &st); err != nil || st.Files == 0 {
			continue
		}
		total := st.Files
		var used uint64
		if st.Files >= st.Ffree {
			used = st.Files - st.Ffree
		}
		pct := (float64(used) / float64(total)) * 100.0
		if pct < 0 {
			pct = 0
		}
		if pct > 100 {
			pct = 100
		}
		pctRounded := roundTo(pct, 1)
		if !found || pctRounded > bestPct || (pctRounded == bestPct && used > bestUsed) {
			found = true
			bestPct = pctRounded
			bestUsed = used
			bestTotal = total
		}
	}
	if found {
		snap.InodeUsedPct = &bestPct
		snap.InodeUsedCount = &bestUsed
		snap.InodeTotalCount = &bestTotal
	}
}

// collectMaxFlatDirEntriesLinux performs the exact O(1) O_DIRECTORY|O_NOFOLLOW probe
// from oscar-host-health.sh:453-525 natively in Go without spawning python3.
func collectMaxFlatDirEntriesLinux(snap *Snapshot) {
	stateDir := envOrDefault("OSCAR_HOST_HEALTH_STATE_DIR", "/var/lib/docker/volumes/oscar_oscar_state/_data")
	fi, err := os.Lstat(stateDir)
	if err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return
	}
	relDirs := [][]string{
		{"files", "videos", "retained-media", "v1", "events"},
		{"files", "videos", "retained-media", "v2", "events"},
		{"files", "dailyfiles"},
		{"files", "adjudication"},
		{"files", "reports"},
	}

	var maxEntries int
	found := false
	for _, parts := range relDirs {
		dfd, err := openRelDirNoFollow(stateDir, parts)
		if err != nil {
			continue
		}
		var st syscall.Stat_t
		var est int
		if ferr := syscall.Fstat(dfd, &st); ferr == nil {
			if st.Size > flatDirSizeFastEstimateBytes {
				est = int(st.Size / 64)
				if est < 5000 {
					est = 5000
				}
				_ = syscall.Close(dfd)
			} else {
				f := os.NewFile(uintptr(dfd), "bucket-dir")
				names, _ := f.Readdirnames(flatDirScandirCap)
				est = len(names)
				_ = f.Close()
			}
			if !found || est > maxEntries {
				found = true
				maxEntries = est
			}
		} else {
			_ = syscall.Close(dfd)
		}
	}
	if found {
		snap.MaxFlatDirEntries = &maxEntries
	}
}

func openRelDirNoFollow(basePath string, parts []string) (int, error) {
	flags := syscall.O_RDONLY | syscall.O_DIRECTORY | syscall.O_NOFOLLOW | syscall.O_CLOEXEC
	fd, err := syscall.Open(basePath, flags, 0)
	if err != nil {
		return -1, err
	}
	for _, part := range parts {
		nxt, err := syscall.Openat(fd, part, flags, 0)
		_ = syscall.Close(fd)
		if err != nil {
			return -1, err
		}
		fd = nxt
	}
	return fd, nil
}

func resolveBackingDiskDeviceLinux(ctx context.Context, path string) string {
	var src string
	if _, err := exec.LookPath("findmnt"); err == nil {
		if out, err := runBoundedOutput(ctx, 3*time.Second, "findmnt", "-no", "SOURCE", "--target", path); err == nil {
			lines := strings.Split(strings.TrimSpace(string(out)), "\n")
			if len(lines) > 0 {
				src = strings.TrimSpace(lines[0])
			}
		}
	}
	if !strings.HasPrefix(src, "/dev/") {
		return ""
	}
	if _, err := exec.LookPath("lsblk"); err == nil {
		if out, err := runBoundedOutput(ctx, 3*time.Second, "lsblk", "-s", "-no", "NAME,TYPE", src); err == nil {
			for _, line := range strings.Split(string(out), "\n") {
				flds := strings.Fields(line)
				if len(flds) >= 2 && flds[1] == "disk" {
					cand := "/dev/" + flds[0]
					if isBlockDevice(cand) {
						return cand
					}
				}
			}
		}
	}
	base := strings.TrimPrefix(src, "/dev/")
	if m := nvmePartRe.FindStringSubmatch(base); len(m) == 2 {
		base = m[1]
	} else if m := sdPartRe.FindStringSubmatch(base); len(m) == 2 {
		base = m[1]
	}
	cand := "/dev/" + base
	if isBlockDevice(cand) {
		return cand
	}
	return ""
}

func isBlockDevice(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && (fi.Mode()&os.ModeDevice) != 0 && (fi.Mode()&os.ModeCharDevice) == 0
}

func probeDeviceSmartLinux(ctx context.Context, dev string) (SmartMetrics, bool) {
	nvmeEnv := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_NVME_DEVICE"))
	usbEnv := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_USB_DEVICE"))
	if _, err := exec.LookPath("nvme"); err == nil && (strings.Contains(dev, "nvme") || (nvmeEnv != "" && dev == nvmeEnv) || (usbEnv != "" && dev == usbEnv)) {
		if smartOut, err := runBoundedOutput(ctx, 5*time.Second, "nvme", "smart-log", dev, "-o", "json"); err == nil && strings.Contains(string(smartOut), "{") {
			ctrlOut, _ := runBoundedOutput(ctx, 5*time.Second, "nvme", "id-ctrl", dev, "-o", "json")
			if parsed, ok := ParseNVMeSmartJSON(smartOut, ctrlOut); ok {
				return parsed, true
			}
		}
	}
	if _, err := exec.LookPath("smartctl"); err == nil {
		if smartOut, _ := runBoundedOutput(ctx, 5*time.Second, "smartctl", "-A", "-i", "-H", "-j", dev); strings.Contains(string(smartOut), "{") {
			if parsed, ok := ParseSmartctlJSON(smartOut); ok {
				return parsed, true
			}
		}
	}
	return SmartMetrics{}, false
}

func collectNVMeSmartLinux(ctx context.Context, targetDisk string, snap *Snapshot) {
	dev := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_NVME_DEVICE"))
	if dev == "" {
		dev = resolveBackingDiskDeviceLinux(ctx, targetDisk)
	}
	if dev == "" {
		return
	}
	devBase := strings.TrimPrefix(dev, "/dev/")
	if raw, err := os.ReadFile(filepath.Join("/sys/block", devBase, "device", "model")); err == nil {
		if m := collapseSpaces(string(raw)); m != "" {
			snap.SSDModel = &m
		}
	}
	if parsed, ok := probeDeviceSmartLinux(ctx, dev); ok {
		if parsed.Model != "" {
			m := parsed.Model
			snap.SSDModel = &m
		}
		if parsed.WearPct != nil {
			v := roundTo(*parsed.WearPct, 1)
			snap.NVMeWearPctUsed = &v
		}
		if parsed.SparePct != nil {
			v := roundTo(*parsed.SparePct, 1)
			snap.NVMeAvailableSparePct = &v
		}
		snap.NVMeMediaErrors = parsed.MediaErrors
		snap.NVMeUnsafeShutdowns = parsed.UnsafeShutdowns
		snap.NVMeTempCMax = parsed.TempCMax
		snap.NVMeProjectedEnduranceYrs = parsed.ProjectedEnduranceYrs
	}
}

func collectUSBBackupHealthLinux(ctx context.Context, releaseDir string, now time.Time, snap *Snapshot) {
	usbCfg := envOrDefault("OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG", "/etc/oscar/usb-backup.env")
	info := CollectBackupMetadata(releaseDir, usbCfg, now, snap)

	// Continual-backup systemd timer liveness & maintenance-pause check (oscar-host-health.sh:935-969)
	skipSystemd := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_SKIP_SYSTEMD")) == "1"
	if info.USBMode == "continual" && !skipSystemd {
		if _, err := exec.LookPath("systemctl"); err == nil {
			en := false
			if _, err := runBoundedOutput(ctx, 3*time.Second, "systemctl", "--no-ask-password", "is-enabled", "--quiet", "oscar-continual-backup.timer"); err == nil {
				en = true
			}
			act := false
			if _, err := runBoundedOutput(ctx, 3*time.Second, "systemctl", "--no-ask-password", "is-active", "--quiet", "oscar-continual-backup.timer"); err == nil {
				act = true
			}
			maintActive := IsMaintenancePauseMarkerActive(envOrDefault("OSCAR_MAINTENANCE_PAUSE_MARKER", "/run/oscar/continual-backup-paused-by-maintenance"))
			if !maintActive {
				if ef, err := oscarRt.LoadEnvFile(filepath.Join(releaseDir, ".env")); err == nil {
					depID := strings.TrimSpace(ef.Get("OSCAR_DEPLOYMENT_ID", ""))
					if depID != "" && safeDepIDRe.MatchString(depID) && oscarRt.IsStorageLockHeld(oscarRt.DefaultStorageLockDir(), depID) {
						maintActive = true
					}
				}
			}
			snap.USBBackupTimerEnabled = &en
			snap.USBBackupTimerActive = &act
			snap.USBBackupTimerPausedByMaintenance = &maintActive
			if en && !act && !maintActive {
				w := "oscar-continual-backup.timer is enabled but inactive outside an active maintenance window (run 'sudo systemctl start oscar-continual-backup.timer' or verify oscar-usb-backup-status.timer self-healing)."
				snap.USBBackupTimerWarning = &w
			}
		}
	}

	usbDev := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_USB_DEVICE"))
	if usbDev == "" && info.USBUUID != "" && snap.BackupEnabled {
		if _, err := exec.LookPath("blkid"); err == nil {
			if out, err := runBoundedOutput(ctx, 3*time.Second, "blkid", "-U", info.USBUUID); err == nil {
				partDev := strings.TrimSpace(string(out))
				if isBlockDevice(partDev) {
					if _, lerr := exec.LookPath("lsblk"); lerr == nil {
						if lout, lerr := runBoundedOutput(ctx, 3*time.Second, "lsblk", "-s", "-no", "NAME,TYPE", partDev); lerr == nil {
							for _, line := range strings.Split(string(lout), "\n") {
								flds := strings.Fields(line)
								if len(flds) >= 2 && flds[1] == "disk" && isBlockDevice("/dev/"+flds[0]) {
									usbDev = "/dev/" + flds[0]
									break
								}
							}
						}
					}
				}
			}
		}
	}
	if usbDev != "" {
		if parsed, ok := probeDeviceSmartLinux(ctx, usbDev); ok && parsed.WearPct != nil {
			v := roundTo(*parsed.WearPct, 1)
			snap.USBBackupWearPctUsed = &v
		}
	}
}

// IsMaintenancePauseMarkerActive checks the PID-owned maintenance pause marker
// written by oscar-common.sh (`pid`, `starttime`), verifying both live PID and
// /proc/<pid>/stat field 22 starttime match (protecting against PID reuse).
func IsMaintenancePauseMarkerActive(markerPath string) bool {
	raw, err := oscarRt.ReadRegularFileBounded(markerPath, maxPauseMarkerBytes)
	if err != nil {
		return false
	}
	kv := parseEnvKV(string(raw))
	pid, err := strconv.Atoi(strings.TrimSpace(kv["pid"]))
	if err != nil || pid <= 0 {
		return false
	}
	if err := syscall.Kill(pid, 0); err != nil && err != syscall.EPERM {
		return false
	}
	expectedST := strings.TrimSpace(kv["starttime"])
	if expectedST != "" {
		if actualST, ok := readProcStarttimeLinux(pid); ok && actualST != expectedST {
			return false
		}
	}
	return true
}

func readProcStarttimeLinux(pid int) (string, bool) {
	raw, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return "", false
	}
	s := string(raw)
	idx := strings.LastIndex(s, ") ")
	if idx < 0 {
		return "", false
	}
	fields := strings.Fields(s[idx+2:])
	// Field 3 is index 0 -> field 22 (starttime) is index 19 (matching oscar-common.sh:38-41).
	if len(fields) <= 19 {
		return "", false
	}
	st := fields[19]
	if _, err := strconv.ParseUint(st, 10, 64); err != nil {
		return "", false
	}
	return st, true
}

func collectCPUThermalLinux(snap *Snapshot) {
	thermalRoot := envOrDefault("OSCAR_HOST_HEALTH_SYSFS_THERMAL", "/sys/class/thermal")
	hwmonRoot := envOrDefault("OSCAR_HOST_HEALTH_SYSFS_HWMON", "/sys/class/hwmon")
	cpuRoot := envOrDefault("OSCAR_HOST_HEALTH_SYSFS_CPU", "/sys/devices/system/cpu")

	var tempFiles []string
	if m, _ := filepath.Glob(filepath.Join(thermalRoot, "thermal_zone*", "temp")); len(m) > 0 {
		tempFiles = append(tempFiles, m...)
	}
	if m, _ := filepath.Glob(filepath.Join(hwmonRoot, "hwmon*", "temp*_input")); len(m) > 0 {
		tempFiles = append(tempFiles, m...)
	}
	maxTemp := -999.0
	sawTemp := false
	for _, tf := range tempFiles {
		raw, err := os.ReadFile(tf)
		if err != nil {
			continue
		}
		mc, err := strconv.ParseFloat(strings.TrimSpace(string(raw)), 64)
		if err != nil {
			continue
		}
		c := mc / 1000.0
		if c >= -40.0 && c <= 150.0 {
			if !sawTemp || c > maxTemp {
				sawTemp = true
				maxTemp = c
			}
		}
	}
	if sawTemp {
		v := roundTo(maxTemp, 1)
		snap.CPUTempCMax = &v
	}

	var coreSum, pkgMax int64
	sawThrottle := false
	if files, _ := filepath.Glob(filepath.Join(cpuRoot, "cpu*", "thermal_throttle", "core_throttle_count")); len(files) > 0 {
		for _, f := range files {
			if raw, err := os.ReadFile(f); err == nil {
				if n, err := strconv.ParseInt(strings.TrimSpace(string(raw)), 10, 64); err == nil && n >= 0 {
					sawThrottle = true
					coreSum += n
				}
			}
		}
	}
	if files, _ := filepath.Glob(filepath.Join(cpuRoot, "cpu*", "thermal_throttle", "package_throttle_count")); len(files) > 0 {
		for _, f := range files {
			if raw, err := os.ReadFile(f); err == nil {
				if n, err := strconv.ParseInt(strings.TrimSpace(string(raw)), 10, 64); err == nil && n >= 0 {
					sawThrottle = true
					if n > pkgMax {
						pkgMax = n
					}
				}
			}
		}
	}
	if sawThrottle {
		best := coreSum
		if pkgMax > best {
			best = pkgMax
		}
		snap.CPUThermalThrottleCount = &best
	}
}

func resolvePrimaryNICLinux(ctx context.Context, sysfsNetRoot string) string {
	if nic := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_NIC")); nic != "" {
		return nic
	}
	if _, err := exec.LookPath("ip"); err == nil {
		if out, err := runBoundedOutput(ctx, 3*time.Second, "ip", "-o", "route", "show", "default"); err == nil {
			flds := strings.Fields(string(out))
			for i := 0; i < len(flds)-1; i++ {
				if flds[i] == "dev" {
					iface := flds[i+1]
					if fi, serr := os.Stat(filepath.Join(sysfsNetRoot, iface)); serr == nil && fi.IsDir() {
						return iface
					}
					break
				}
			}
		}
	}
	entries, err := os.ReadDir(sysfsNetRoot)
	if err != nil {
		return ""
	}
	var fallback string
	for _, e := range entries {
		name := e.Name()
		if isVirtualNIC(name) {
			continue
		}
		dir := filepath.Join(sysfsNetRoot, name)
		fi, err := os.Stat(dir)
		if err != nil || !fi.IsDir() {
			continue
		}
		if raw, err := os.ReadFile(filepath.Join(dir, "operstate")); err == nil && strings.TrimSpace(string(raw)) == "up" {
			return name
		}
		if fallback == "" {
			fallback = name
		}
	}
	return fallback
}

func isVirtualNIC(name string) bool {
	if name == "lo" {
		return true
	}
	for _, p := range []string{"docker", "br-", "veth", "virbr", "tailscale", "wg", "tun", "tap"} {
		if strings.HasPrefix(name, p) {
			return true
		}
	}
	return false
}

func collectNICStatsLinux(ctx context.Context, snap *Snapshot) {
	netRoot := envOrDefault("OSCAR_HOST_HEALTH_SYSFS_NET", "/sys/class/net")
	iface := resolvePrimaryNICLinux(ctx, netRoot)
	if iface == "" {
		return
	}
	netDir := filepath.Join(netRoot, iface)
	if fi, err := os.Stat(netDir); err != nil || !fi.IsDir() {
		return
	}
	if n, ok := readNonNegInt64(filepath.Join(netDir, "speed")); ok && n > 0 {
		spd := int(n)
		snap.NICLinkSpeedMbps = &spd
	}
	rxErr, okRx := readNonNegInt64(filepath.Join(netDir, "statistics", "rx_errors"))
	txErr, okTx := readNonNegInt64(filepath.Join(netDir, "statistics", "tx_errors"))
	if okRx && okTx {
		sum := rxErr + txErr
		snap.NICRxTxErrors = &sum
	}
	if rxDrop, ok := readNonNegInt64(filepath.Join(netDir, "statistics", "rx_dropped")); ok {
		snap.NICRxDropped = &rxDrop
	}
	if carrier, ok := readNonNegInt64(filepath.Join(netDir, "carrier_changes")); ok {
		snap.NICCarrierChanges = &carrier
	}
}

func readNonNegInt64(path string) (int64, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	n, err := strconv.ParseInt(strings.TrimSpace(string(raw)), 10, 64)
	if err != nil || n < 0 {
		return 0, false
	}
	return n, true
}

func collectNTPSyncLinux(ctx context.Context, snap *Snapshot) {
	if _, err := exec.LookPath("chronyc"); err == nil {
		if out, err := runBoundedOutput(ctx, 3*time.Second, "chronyc", "tracking"); err == nil {
			if synced, off, ok := ParseChronycTracking(string(out)); ok {
				snap.NTPSynced = synced
				snap.NTPOffsetMs = off
				return
			}
		}
	}
	if _, err := exec.LookPath("timedatectl"); err == nil {
		syncedOut, _ := runBoundedOutput(ctx, 3*time.Second, "timedatectl", "show", "-p", "NTPSynchronized", "--value")
		msgOut, _ := runBoundedOutput(ctx, 3*time.Second, "timedatectl", "show-timesync", "--property=NTPMessage", "--value")
		if synced, off, ok := ParseTimedatectl(string(syncedOut), string(msgOut)); ok {
			snap.NTPSynced = synced
			snap.NTPOffsetMs = off
			return
		}
	}
	if _, err := exec.LookPath("ntpq"); err == nil {
		if out, err := runBoundedOutput(ctx, 3*time.Second, "ntpq", "-c", "rv"); err == nil {
			if synced, off, ok := ParseNtpqRv(string(out)); ok {
				snap.NTPSynced = synced
				snap.NTPOffsetMs = off
			}
		}
	}
}

func collectWatchdogStatusLinux(ctx context.Context, snap *Snapshot) {
	wdDev := envOrDefault("OSCAR_HOST_HEALTH_WATCHDOG_DEV", "/dev/watchdog")
	sysconfDir := envOrDefault("OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR", "/etc/systemd/system.conf.d")
	snap.HostWatchdogActive = false

	_, err0 := os.Stat(wdDev)
	_, err1 := os.Stat(wdDev + "0")
	if err0 != nil && err1 != nil {
		return
	}

	dropin := filepath.Join(sysconfDir, "oscar-watchdog.conf")
	if raw, err := oscarRt.ReadRegularFileBounded(dropin, 16384); err == nil && watchdogActiveRe.Match(raw) {
		snap.HostWatchdogActive = true
		return
	}
	if strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR")) == "" {
		if raw, err := os.ReadFile("/etc/systemd/system.conf"); err == nil && watchdogActiveRe.Match(raw) {
			snap.HostWatchdogActive = true
			return
		}
	}
	if strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_WATCHDOG_DEV")) == "" && strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR")) == "" {
		if _, err := exec.LookPath("systemctl"); err == nil {
			if out, err := runBoundedOutput(ctx, 3*time.Second, "systemctl", "show", "--property=RuntimeWatchdogUSec", "--value"); err == nil {
				v := strings.TrimSpace(string(out))
				if v != "" && v != "0" && v != "0us" && v != "off" && v != "infinity" {
					snap.HostWatchdogActive = true
				}
			}
		}
	}
}

func collectLinuxOSPatchHealth(ctx context.Context, releaseDir string, snap *Snapshot) {
	patchScript := filepath.Join(releaseDir, "oscar-os-patch.sh")
	if fi, err := os.Lstat(patchScript); err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return
	}
	out, err := runBoundedOutput(ctx, 12*time.Second, "bash", patchScript, "status", "--json")
	if err != nil || len(out) == 0 {
		return
	}
	ParseOSPatchJSON(out, snap)
}

func int8CharsToString(arr []int8) string {
	b := make([]byte, 0, len(arr))
	for _, c := range arr {
		if c == 0 {
			break
		}
		b = append(b, byte(c))
	}
	return string(b)
}
