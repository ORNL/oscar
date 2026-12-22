//go:build windows

package hosthealth

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
	"unsafe"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	winFileAttrSparseFile = 0x00000200
	winInvalidFileSize    = 0xFFFFFFFF
	regKeyRead            = 0x20019
	hkeyCurrentUser       = uintptr(0x80000001)
	hkeyLocalMachine      = uintptr(0x80000002)
	regSZ                 = 1
	regExpandSZ           = 2
	regDWord              = 4
)

var (
	modKernel32Health          = syscall.NewLazyDLL("kernel32.dll")
	procGetDiskFreeSpaceExW    = modKernel32Health.NewProc("GetDiskFreeSpaceExW")
	procGlobalMemoryStatusEx   = modKernel32Health.NewProc("GlobalMemoryStatusEx")
	procGetCompressedFileSizeW = modKernel32Health.NewProc("GetCompressedFileSizeW")

	modAdvapi32Health = syscall.NewLazyDLL("advapi32.dll")
	procRegOpenKeyExW = modAdvapi32Health.NewProc("RegOpenKeyExW")
	procRegCloseKey   = modAdvapi32Health.NewProc("RegCloseKey")
	procRegQueryValW  = modAdvapi32Health.NewProc("RegQueryValueExW")
	procRegEnumKeyExW = modAdvapi32Health.NewProc("RegEnumKeyExW")
)

type memoryStatusEx struct {
	Length               uint32
	MemoryLoad           uint32
	TotalPhys            uint64
	AvailPhys            uint64
	TotalPageFile        uint64
	AvailPageFile        uint64
	TotalVirtual         uint64
	AvailVirtual         uint64
	AvailExtendedVirtual uint64
}

func populatePlatformHealth(ctx context.Context, releaseDir string, now time.Time, snap *Snapshot) {
	// 1. Container runtime from C:\ProgramData\OSCAR\runtime.json (never cold-starts WSL)
	rtInfo, _ := oscarRt.LoadWindowsRuntimeManifest("")
	if rtInfo.Runtime == oscarRt.BackendWSLDistro {
		snap.ContainerRuntime = "windows-wsl-native"
	} else {
		snap.ContainerRuntime = "windows-docker-desktop"
	}

	// 2. OS family, architecture, CPU model, CPU cores, physical RAM (pure Win32 + Registry, zero powershell.exe)
	osName := readRegString(hkeyLocalMachine, `SOFTWARE\Microsoft\Windows NT\CurrentVersion`, "ProductName")
	if osName == "" {
		osName = "Microsoft Windows"
	}
	snap.OSFamily = &osName
	osNameCopy := osName
	snap.HostOSPrettyName = &osNameCopy

	arch := runtime.GOARCH
	if arch == "amd64" {
		arch = "x86_64"
	}
	snap.HostArchitecture = &arch

	if cpuModel := collapseSpaces(readRegString(hkeyLocalMachine, `HARDWARE\DESCRIPTION\System\CentralProcessor\0`, "ProcessorNameString")); cpuModel != "" {
		if len(cpuModel) > 120 {
			cpuModel = cpuModel[:120]
		}
		snap.HostCPUModel = &cpuModel
	}
	if cores := runtime.NumCPU(); cores > 0 {
		snap.HostCPUCores = &cores
	}
	var ms memoryStatusEx
	ms.Length = uint32(unsafe.Sizeof(ms))
	if r1, _, _ := procGlobalMemoryStatusEx.Call(uintptr(unsafe.Pointer(&ms))); r1 != 0 && ms.TotalPhys > 0 {
		mem := ms.TotalPhys
		snap.HostMemoryTotalBytes = &mem
	}

	// 3. Target disk usage via Win32 GetDiskFreeSpaceExW
	targetPath := resolveTargetDiskPathWindows(releaseDir)
	if pathPtr, err := syscall.UTF16PtrFromString(targetPath); err == nil {
		var freeAvail, totalBytes, totalFree uint64
		r1, _, _ := procGetDiskFreeSpaceExW.Call(
			uintptr(unsafe.Pointer(pathPtr)),
			uintptr(unsafe.Pointer(&freeAvail)),
			uintptr(unsafe.Pointer(&totalBytes)),
			uintptr(unsafe.Pointer(&totalFree)),
		)
		if r1 != 0 && totalBytes > 0 {
			var used uint64
			if totalBytes >= freeAvail {
				used = totalBytes - freeAvail
			}
			pct := roundTo((float64(used)/float64(totalBytes))*100.0, 1)
			snap.DiskTotalBytes = &totalBytes
			snap.DiskUsedBytes = &used
			snap.DiskUsedPct = &pct
		}
	}

	// 4. USB backup metadata & closed-loop verification receipt (pure Go)
	usbCfg := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG"))
	if usbCfg == "" {
		progData := strings.TrimSpace(os.Getenv("ProgramData"))
		if progData == "" {
			progData = `C:\ProgramData`
		}
		usbCfg = filepath.Join(progData, "OSCAR", "usb-backup.json")
	}
	CollectBackupMetadata(releaseDir, usbCfg, now, snap)

	// 5. NTP sync via direct w32tm.exe /query /status (zero powershell.exe)
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	w32tm := filepath.Join(os.Getenv("SystemRoot"), `System32\w32tm.exe`)
	if _, err := os.Stat(w32tm); err != nil {
		w32tm = "w32tm.exe"
	}
	cmd := exec.CommandContext(cctx, w32tm, "/query", "/status")
	cmd.Stdin = nil
	if out, err := cmd.Output(); err == nil {
		synced, off := ParseW32tmStatus(string(out))
		snap.NTPSynced = synced
		snap.NTPOffsetMs = off
	}

	// 6. Active WSL VHDX physical size (GetCompressedFileSizeW) & NTFS sparse flag (pure Win32)
	vhdxPath := strings.TrimSpace(os.Getenv("OSCAR_WSL_VHDX_PATH"))
	if vhdxPath == "" {
		distro := rtInfo.WSLDistro
		if distro == "" {
			distro = oscarRt.DefaultWSLDistroName
		}
		vhdxPath = findWSLDistroVhdxPath(distro)
	}
	if vhdxPath != "" && oscarRt.CheckPathIsSafeFile(vhdxPath) == nil {
		if fi, err := os.Stat(vhdxPath); err == nil && fi.Mode().IsRegular() {
			phys := getFilePhysicalBytesWin(vhdxPath, uint64(fi.Size()))
			snap.WSLVhdxBytes = &phys
			if p, perr := syscall.UTF16PtrFromString(vhdxPath); perr == nil {
				if attrs, aerr := syscall.GetFileAttributes(p); aerr == nil && attrs != syscall.INVALID_FILE_ATTRIBUTES {
					sp := (attrs & winFileAttrSparseFile) != 0
					snap.WSLVhdxSparse = &sp
				}
			}
		}
	}

	// 7. Carry forward fresh (<60 min) WSL ext4/inode metrics from previous status.json if present
	carryForwardRecentWSLMetrics(filepath.Join(releaseDir, "host-health", "status.json"), now, snap)

	// 8. Host crash auto-reboot watchdog (HKLM\SYSTEM\CurrentControlSet\Control\CrashControl\AutoReboot == 1)
	if v, ok := readRegDWord(hkeyLocalMachine, `SYSTEM\CurrentControlSet\Control\CrashControl`, "AutoReboot"); ok && v == 1 {
		snap.HostWatchdogActive = true
	}
}

func resolveTargetDiskPathWindows(releaseDir string) string {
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
	return releaseDir
}

func getFilePhysicalBytesWin(path string, logical uint64) uint64 {
	p, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return logical
	}
	var high uint32
	low, _, _ := procGetCompressedFileSizeW.Call(uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&high)))
	if low == winInvalidFileSize {
		return logical
	}
	return (uint64(high) << 32) | uint64(uint32(low))
}

func findWSLDistroVhdxPath(distro string) string {
	const lxssRoot = `Software\Microsoft\Windows\CurrentVersion\Lxss`
	rootPtr, err := syscall.UTF16PtrFromString(lxssRoot)
	if err != nil {
		return ""
	}
	var hRoot uintptr
	if r, _, _ := procRegOpenKeyExW.Call(hkeyCurrentUser, uintptr(unsafe.Pointer(rootPtr)), 0, regKeyRead, uintptr(unsafe.Pointer(&hRoot))); r != 0 {
		return ""
	}
	defer procRegCloseKey.Call(hRoot)

	var nameBuf [256]uint16
	for idx := uint32(0); ; idx++ {
		nameLen := uint32(len(nameBuf))
		r, _, _ := procRegEnumKeyExW.Call(hRoot, uintptr(idx), uintptr(unsafe.Pointer(&nameBuf[0])), uintptr(unsafe.Pointer(&nameLen)), 0, 0, 0, 0)
		if r != 0 {
			break
		}
		subName := syscall.UTF16ToString(nameBuf[:nameLen])
		subPath := lxssRoot + `\` + subName
		if strings.EqualFold(readRegString(hkeyCurrentUser, subPath, "DistributionName"), distro) {
			base := strings.TrimPrefix(readRegString(hkeyCurrentUser, subPath, "BasePath"), `\\?\`)
			if base != "" {
				return filepath.Join(base, "ext4.vhdx")
			}
		}
	}
	return ""
}

func readRegString(root uintptr, subKey, valName string) string {
	keyPtr, err := syscall.UTF16PtrFromString(subKey)
	if err != nil {
		return ""
	}
	var hKey uintptr
	if r, _, _ := procRegOpenKeyExW.Call(root, uintptr(unsafe.Pointer(keyPtr)), 0, regKeyRead, uintptr(unsafe.Pointer(&hKey))); r != 0 {
		return ""
	}
	defer procRegCloseKey.Call(hKey)

	valPtr, err := syscall.UTF16PtrFromString(valName)
	if err != nil {
		return ""
	}
	var typ uint32
	var bufLen uint32
	if r, _, _ := procRegQueryValW.Call(hKey, uintptr(unsafe.Pointer(valPtr)), 0, uintptr(unsafe.Pointer(&typ)), 0, uintptr(unsafe.Pointer(&bufLen))); r != 0 || bufLen == 0 || (typ != regSZ && typ != regExpandSZ) {
		return ""
	}
	buf := make([]uint16, bufLen/2+1)
	if r, _, _ := procRegQueryValW.Call(hKey, uintptr(unsafe.Pointer(valPtr)), 0, uintptr(unsafe.Pointer(&typ)), uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&bufLen))); r != 0 {
		return ""
	}
	return strings.TrimSpace(syscall.UTF16ToString(buf))
}

func readRegDWord(root uintptr, subKey, valName string) (uint32, bool) {
	keyPtr, err := syscall.UTF16PtrFromString(subKey)
	if err != nil {
		return 0, false
	}
	var hKey uintptr
	if r, _, _ := procRegOpenKeyExW.Call(root, uintptr(unsafe.Pointer(keyPtr)), 0, regKeyRead, uintptr(unsafe.Pointer(&hKey))); r != 0 {
		return 0, false
	}
	defer procRegCloseKey.Call(hKey)

	valPtr, err := syscall.UTF16PtrFromString(valName)
	if err != nil {
		return 0, false
	}
	var typ uint32
	var val uint32
	bufLen := uint32(unsafe.Sizeof(val))
	if r, _, _ := procRegQueryValW.Call(hKey, uintptr(unsafe.Pointer(valPtr)), 0, uintptr(unsafe.Pointer(&typ)), uintptr(unsafe.Pointer(&val)), uintptr(unsafe.Pointer(&bufLen))); r != 0 || typ != regDWord {
		return 0, false
	}
	return val, true
}

func carryForwardRecentWSLMetrics(statusPath string, now time.Time, snap *Snapshot) {
	if snap.WSLVhdxExt4UsedBytes != nil {
		return
	}
	raw, err := oscarRt.ReadRegularFileBounded(statusPath, maxStatusReadBytes)
	if err != nil {
		return
	}
	var prev Snapshot
	if json.Unmarshal(raw, &prev) != nil || prev.UpdatedAt == "" {
		return
	}
	prevTime, err := time.Parse(time.RFC3339, prev.UpdatedAt)
	if err != nil {
		return
	}
	ageMin := now.UTC().Sub(prevTime.UTC()).Minutes()
	if ageMin < -5 || ageMin > 60 {
		return
	}
	if prev.WSLVhdxExt4UsedBytes != nil && *prev.WSLVhdxExt4UsedBytes > 0 {
		v := *prev.WSLVhdxExt4UsedBytes
		snap.WSLVhdxExt4UsedBytes = &v
		if snap.WSLVhdxBytes != nil {
			var slack uint64
			if *snap.WSLVhdxBytes > v {
				slack = *snap.WSLVhdxBytes - v
			}
			snap.WSLVhdxSlackBytes = &slack
		}
	}
	if snap.InodeUsedPct == nil {
		snap.InodeUsedPct = prev.InodeUsedPct
	}
	if snap.InodeUsedCount == nil {
		snap.InodeUsedCount = prev.InodeUsedCount
	}
	if snap.InodeTotalCount == nil {
		snap.InodeTotalCount = prev.InodeTotalCount
	}
}
