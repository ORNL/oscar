//go:build windows

package hosthealth

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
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

	// NtQuerySystemInformation
	winSysInfoClassProcess      = 5
	winStatusInfoLengthMismatch = 0xC0000004

	// IP Helper (iphlpapi.dll)
	winIfOperStatusUp = 1

	// PDH (pdh.dll)
	winPdhFmtDouble = 0x00000200
	winPdhMoreData  = 0x800007D2

	// Storage IOCTLs (kernel32.dll DeviceIoControl)
	winIoctlStorageGetDeviceNumber = 0x002D1080
	winIoctlStorageQueryProperty   = 0x002D1400
	winStorageDeviceProperty       = 0
	winStorageAdapterProtoProp     = 49
	winStorageDeviceProtoProp      = 50
	winStorageDeviceTempProp       = 52
	winPropertyStandardQuery       = 0
	winProtocolTypeNvme            = 3
	winNvmeDataTypeLogPage         = 2
	winNvmeLogPageHealthInfo       = 2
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

	modNtdllHealth               = syscall.NewLazyDLL("ntdll.dll")
	procNtQuerySystemInformation = modNtdllHealth.NewProc("NtQuerySystemInformation")

	modIphlpapiHealth    = syscall.NewLazyDLL("iphlpapi.dll")
	procGetBestInterface = modIphlpapiHealth.NewProc("GetBestInterface")
	procGetIfTable2      = modIphlpapiHealth.NewProc("GetIfTable2")
	procFreeMibTable     = modIphlpapiHealth.NewProc("FreeMibTable")

	modPdhHealth                     = syscall.NewLazyDLL("pdh.dll")
	procPdhOpenQueryW                = modPdhHealth.NewProc("PdhOpenQueryW")
	procPdhAddEnglishCounterW        = modPdhHealth.NewProc("PdhAddEnglishCounterW")
	procPdhCollectQueryData          = modPdhHealth.NewProc("PdhCollectQueryData")
	procPdhGetFormattedCounterArrayW = modPdhHealth.NewProc("PdhGetFormattedCounterArrayW")
	procPdhCloseQuery                = modPdhHealth.NewProc("PdhCloseQuery")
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

type winUnicodeString struct {
	Length        uint16
	MaximumLength uint16
	_             uint32
	Buffer        *uint16
}

// winSystemProcessInformation mirrors Microsoft winternl.h SYSTEM_PROCESS_INFORMATION (64-bit).
type winSystemProcessInformation struct {
	NextEntryOffset              uint32
	NumberOfThreads              uint32
	WorkingSetPrivateSize        int64
	HardFaultCount               uint32
	NumberOfThreadsHighWaterMark uint32
	CycleTime                    uint64
	CreateTime                   int64
	UserTime                     int64
	KernelTime                   int64
	ImageName                    winUnicodeString
	BasePriority                 int32
	_                            uint32
	UniqueProcessId              uintptr
	InheritedFromUniqueProcessId uintptr
	HandleCount                  uint32
	SessionId                    uint32
	UniqueProcessKey             uintptr
	PeakVirtualSize              uintptr
	VirtualSize                  uintptr
	PageFaultCount               uint32
	_                            uint32
	PeakWorkingSetSize           uintptr
	WorkingSetSize               uintptr
}

// winMibIfRow2 mirrors Windows SDK netioapi.h MIB_IF_ROW2 (1352 bytes).
type winMibIfRow2 struct {
	InterfaceLuid               uint64
	InterfaceIndex              uint32
	InterfaceGuid               [16]byte
	Alias                       [257]uint16
	Description                 [257]uint16
	PhysicalAddressLength       uint32
	PhysicalAddress             [32]byte
	PermanentPhysicalAddress    [32]byte
	Mtu                         uint32
	Type                        uint32
	TunnelType                  uint32
	MediaType                   uint32
	PhysicalMediumType          uint32
	AccessType                  uint32
	DirectionType               uint32
	InterfaceAndOperStatusFlags byte
	_                           [3]byte
	OperStatus                  uint32
	AdminStatus                 uint32
	MediaConnectState           uint32
	NetworkGuid                 [16]byte
	ConnectionType              uint32
	_                           uint32
	TransmitLinkSpeed           uint64
	ReceiveLinkSpeed            uint64
	InOctets                    uint64
	InUcastPkts                 uint64
	InNUcastPkts                uint64
	InDiscards                  uint64
	InErrors                    uint64
	InUnknownProtos             uint64
	InUcastOctets               uint64
	InMulticastOctets           uint64
	InBroadcastOctets           uint64
	OutOctets                   uint64
	OutUcastPkts                uint64
	OutNUcastPkts               uint64
	OutDiscards                 uint64
	OutErrors                   uint64
	OutUcastOctets              uint64
	OutMulticastOctets          uint64
	OutBroadcastOctets          uint64
	OutQLen                     uint64
}

type winMibIfTable2 struct {
	NumEntries uint32
	_          uint32
	Table      [1]winMibIfRow2
}

type winPdhFmtCounterValueItem struct {
	SzName      *uint16
	CStatus     uint32
	_           uint32
	DoubleValue float64
}

type winStorageDeviceNumber struct {
	DeviceType      uint32
	DeviceNumber    uint32
	PartitionNumber uint32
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
	rawProd := readRegString(hkeyLocalMachine, `SOFTWARE\Microsoft\Windows NT\CurrentVersion`, "ProductName")
	rawBuild := readRegString(hkeyLocalMachine, `SOFTWARE\Microsoft\Windows NT\CurrentVersion`, "CurrentBuildNumber")
	osName := FormatWindowsOSPrettyName(rawProd, rawBuild)
	snap.OSFamily = &osName
	osNameCopy := osName
	snap.HostOSPrettyName = &osNameCopy

	arch := "64-bit"
	if runtime.GOARCH == "386" || runtime.GOARCH == "arm" {
		arch = "32-bit"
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

	// 4. Physical disk model & NVMe SMART via pure Win32 DeviceIoControl
	driveLetter := driveLetterFromPath(targetPath)
	diskNum, hasDiskNum := getPhysicalDiskNumberWin(driveLetter)
	if !hasDiskNum {
		diskNum = 0
	}
	if mdl, sm := probePhysicalDiskWin(diskNum); mdl != "" || sm.WearPct != nil || sm.TempCMax != nil {
		if mdl != "" {
			snap.SSDModel = &mdl
		}
		snap.NVMeWearPctUsed = sm.WearPct
		snap.NVMeAvailableSparePct = sm.SparePct
		snap.NVMeMediaErrors = sm.MediaErrors
		snap.NVMeUnsafeShutdowns = sm.UnsafeShutdowns
		snap.NVMeTempCMax = sm.TempCMax
		snap.NVMeProjectedEnduranceYrs = sm.ProjectedEnduranceYrs
	}

	// 5. USB backup metadata, closed-loop verification receipt & USB drive wear (pure Go + Win32)
	usbCfg := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG"))
	if usbCfg == "" {
		progData := strings.TrimSpace(os.Getenv("ProgramData"))
		if progData == "" {
			progData = `C:\ProgramData`
		}
		usbCfg = filepath.Join(progData, "OSCAR", "usb-backup.json")
	}
	backupInfo := CollectBackupMetadata(releaseDir, usbCfg, now, snap)
	if backupInfo.USBDiskNumber != nil && *backupInfo.USBDiskNumber >= 0 {
		if _, usbSM := probePhysicalDiskWin(uint32(*backupInfo.USBDiskNumber)); usbSM.WearPct != nil {
			snap.USBBackupWearPctUsed = usbSM.WearPct
		}
	}

	// 6. CPU thermal zone temperature via pure Win32 PDH (\Thermal Zone Information(*)\Temperature)
	if cpuTemp := probeCPUTempPDHWin(); cpuTemp != nil {
		snap.CPUTempCMax = cpuTemp
	}

	// 7. Primary NIC link speed & packet counters via pure Win32 iphlpapi.dll (GetBestInterface + GetIfTable2)
	probePrimaryNICWin(snap)

	// 8. NTP sync via direct w32tm.exe /query /status (zero powershell.exe)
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

	// 9. Active WSL VHDX physical size (GetCompressedFileSizeW) & NTFS sparse flag (pure Win32)
	vhdxPath := strings.TrimSpace(os.Getenv("OSCAR_WSL_VHDX_PATH"))
	if vhdxPath == "" {
		vhdxPath = findActiveVhdxPathWin(rtInfo)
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

	// 10. Windows container runtime memory footprint (vmmemWSL + com.docker.backend) via NtQuerySystemInformation
	vmmemBytes, backendBytes := probeProcessWorkingSetsWin()
	if vmmemBytes > 0 {
		snap.VmmemWSLBytes = &vmmemBytes
	}
	if rtInfo.Runtime != oscarRt.BackendWSLDistro && backendBytes > 0 {
		snap.DockerBackendRSSBytes = &backendBytes
	}

	// 11. WSL 2 inode, ext4 utilization & guest maintenance stamps via direct wsl.exe (NEVER cold-starts WSL)
	if wslStats := probeRunningWSLGuestStatsWin(ctx, rtInfo); wslStats != nil {
		snap.InodeUsedPct = wslStats.InodeUsedPct
		snap.InodeUsedCount = wslStats.InodeUsedCount
		snap.InodeTotalCount = wslStats.InodeTotalCount
		snap.WSLVhdxExt4UsedBytes = wslStats.Ext4UsedBytes
		snap.WSLGuestRebootRequired = wslStats.GuestRebootRequired
		snap.WSLGuestPendingSecurityUpdates = wslStats.GuestPendingSecurityUpdates
		snap.WSLGuestLastPatchedAt = wslStats.GuestLastPatchedAt
		if snap.WSLVhdxBytes != nil && snap.WSLVhdxExt4UsedBytes != nil {
			var slack uint64
			if *snap.WSLVhdxBytes > *snap.WSLVhdxExt4UsedBytes {
				slack = *snap.WSLVhdxBytes - *snap.WSLVhdxExt4UsedBytes
			}
			snap.WSLVhdxSlackBytes = &slack
		}
	}

	// 12. Carry forward fresh (<60 min) WSL ext4/inode metrics if wsl.exe timed out transiently while vmmemWSL is running
	if snap.WSLVhdxExt4UsedBytes == nil && snap.VmmemWSLBytes != nil && *snap.VmmemWSLBytes > 0 {
		carryForwardRecentWSLMetrics(filepath.Join(releaseDir, "host-health", "status.json"), now, snap)
	}

	// 13. Host crash auto-reboot watchdog (HKLM\SYSTEM\CurrentControlSet\Control\CrashControl\AutoReboot == 1)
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

func driveLetterFromPath(targetPath string) string {
	vol := filepath.VolumeName(filepath.Clean(targetPath))
	if len(vol) >= 2 && vol[1] == ':' {
		c := vol[0]
		if c >= 'a' && c <= 'z' {
			c -= 'a' - 'A'
		}
		if c >= 'A' && c <= 'Z' {
			return string(c)
		}
	}
	return "C"
}

func openDeviceWin(path string, access uint32) (syscall.Handle, error) {
	p, err := syscall.UTF16PtrFromString(path)
	if err != nil {
		return syscall.InvalidHandle, err
	}
	return syscall.CreateFile(
		p,
		access,
		syscall.FILE_SHARE_READ|syscall.FILE_SHARE_WRITE,
		nil,
		syscall.OPEN_EXISTING,
		0,
		0,
	)
}

func getPhysicalDiskNumberWin(driveLetter string) (uint32, bool) {
	h, err := openDeviceWin(`\\.\`+driveLetter+`:`, 0)
	if err != nil {
		return 0, false
	}
	defer syscall.CloseHandle(h)

	var devNum winStorageDeviceNumber
	var bytesRet uint32
	if err := syscall.DeviceIoControl(
		h,
		winIoctlStorageGetDeviceNumber,
		nil, 0,
		(*byte)(unsafe.Pointer(&devNum)), uint32(unsafe.Sizeof(devNum)),
		&bytesRet, nil,
	); err != nil {
		return 0, false
	}
	return devNum.DeviceNumber, true
}

func probePhysicalDiskWin(diskNum uint32) (string, SmartMetrics) {
	var sm SmartMetrics
	devPath := fmt.Sprintf(`\\.\PhysicalDrive%d`, diskNum)
	h, err := openDeviceWin(devPath, syscall.GENERIC_READ|syscall.GENERIC_WRITE)
	if err != nil {
		h, err = openDeviceWin(devPath, syscall.GENERIC_READ)
		if err != nil {
			h, err = openDeviceWin(devPath, 0)
			if err != nil {
				return "", sm
			}
		}
	}
	defer syscall.CloseHandle(h)

	// 1. StorageDeviceProperty -> VendorId + ProductId (model string)
	model := queryStorageDeviceModelWin(h)

	// 2. NVMe SMART / Health Information Log Page (0x02) via StorageAdapterProtocolSpecificProperty (49) or Device (50)
	for _, propID := range []uint32{winStorageAdapterProtoProp, winStorageDeviceProtoProp} {
		if parsed, ok := queryNVMeHealthLogWin(h, propID); ok {
			sm = parsed
			break
		}
	}

	// 3. StorageDeviceTemperatureProperty (52) -> sensor temperatures (take max if higher than NVMe composite)
	if maxTempC, ok := queryStorageDeviceTempWin(h); ok {
		if sm.TempCMax == nil || maxTempC > *sm.TempCMax {
			v := roundTo(maxTempC, 1)
			sm.TempCMax = &v
		}
	}
	return model, sm
}

func queryStorageDeviceModelWin(h syscall.Handle) string {
	var query [12]byte
	binary.LittleEndian.PutUint32(query[0:4], winStorageDeviceProperty)
	binary.LittleEndian.PutUint32(query[4:8], winPropertyStandardQuery)
	out := make([]byte, 1024)
	var bytesRet uint32
	if err := syscall.DeviceIoControl(
		h, winIoctlStorageQueryProperty,
		&query[0], uint32(len(query)),
		&out[0], uint32(len(out)),
		&bytesRet, nil,
	); err != nil || bytesRet < 28 {
		return ""
	}
	vendorOff := binary.LittleEndian.Uint32(out[12:16])
	productOff := binary.LittleEndian.Uint32(out[16:20])
	readCString := func(off uint32) string {
		if off == 0 || off >= bytesRet {
			return ""
		}
		end := off
		for end < bytesRet && out[end] != 0 {
			end++
		}
		return collapseSpaces(string(out[off:end]))
	}
	vendor := readCString(vendorOff)
	product := readCString(productOff)
	switch {
	case vendor != "" && product != "" && !strings.HasPrefix(strings.ToLower(product), strings.ToLower(vendor)):
		return collapseSpaces(vendor + " " + product)
	case product != "":
		return product
	default:
		return vendor
	}
}

func queryNVMeHealthLogWin(h syscall.Handle, propID uint32) (SmartMetrics, bool) {
	// STORAGE_PROPERTY_QUERY header (8B) + STORAGE_PROTOCOL_SPECIFIC_DATA (40B) + 512B NVMe Health Log
	const headerSize = 8
	const protoDataSize = 40
	const logLen = 512
	buf := make([]byte, headerSize+protoDataSize+logLen)
	binary.LittleEndian.PutUint32(buf[0:4], propID)
	binary.LittleEndian.PutUint32(buf[4:8], winPropertyStandardQuery)
	binary.LittleEndian.PutUint32(buf[8:12], winProtocolTypeNvme)
	binary.LittleEndian.PutUint32(buf[12:16], winNvmeDataTypeLogPage)
	binary.LittleEndian.PutUint32(buf[16:20], winNvmeLogPageHealthInfo)
	binary.LittleEndian.PutUint32(buf[20:24], 0)
	binary.LittleEndian.PutUint32(buf[24:28], protoDataSize)
	binary.LittleEndian.PutUint32(buf[28:32], logLen)

	var bytesRet uint32
	if err := syscall.DeviceIoControl(
		h, winIoctlStorageQueryProperty,
		&buf[0], uint32(len(buf)),
		&buf[0], uint32(len(buf)),
		&bytesRet, nil,
	); err != nil || bytesRet < headerSize+protoDataSize+216 {
		return SmartMetrics{}, false
	}
	dataOff := binary.LittleEndian.Uint32(buf[24:28])
	dataLen := binary.LittleEndian.Uint32(buf[28:32])
	start := headerSize + int(dataOff)
	if dataLen < 216 || start < headerSize || start+int(dataLen) > len(buf) {
		return SmartMetrics{}, false
	}
	return ParseNVMeSmartLogBytes(buf[start : start+int(dataLen)])
}

func queryStorageDeviceTempWin(h syscall.Handle) (float64, bool) {
	var query [12]byte
	binary.LittleEndian.PutUint32(query[0:4], winStorageDeviceTempProp)
	binary.LittleEndian.PutUint32(query[4:8], winPropertyStandardQuery)
	out := make([]byte, 512)
	var bytesRet uint32
	if err := syscall.DeviceIoControl(
		h, winIoctlStorageQueryProperty,
		&query[0], uint32(len(query)),
		&out[0], uint32(len(out)),
		&bytesRet, nil,
	); err != nil || bytesRet < 24 {
		return 0, false
	}
	infoCount := int(binary.LittleEndian.Uint16(out[12:14]))
	best := -999.0
	found := false
	for i := 0; i < infoCount; i++ {
		off := 24 + i*16
		if off+4 > int(bytesRet) {
			break
		}
		tempC := float64(int16(binary.LittleEndian.Uint16(out[off+2 : off+4])))
		if tempC > 0 && tempC <= 150 {
			if !found || tempC > best {
				best = tempC
				found = true
			}
		}
	}
	return best, found
}

func probeCPUTempPDHWin() *float64 {
	var hQuery uintptr
	if r, _, _ := procPdhOpenQueryW.Call(0, 0, uintptr(unsafe.Pointer(&hQuery))); r != 0 {
		return nil
	}
	defer procPdhCloseQuery.Call(hQuery)

	pathPtr, err := syscall.UTF16PtrFromString(`\Thermal Zone Information(*)\Temperature`)
	if err != nil {
		return nil
	}
	var hCounter uintptr
	if r, _, _ := procPdhAddEnglishCounterW.Call(hQuery, uintptr(unsafe.Pointer(pathPtr)), 0, uintptr(unsafe.Pointer(&hCounter))); r != 0 {
		return nil
	}
	if r, _, _ := procPdhCollectQueryData.Call(hQuery); r != 0 {
		return nil
	}

	var bufSize, itemCount uint32
	r, _, _ := procPdhGetFormattedCounterArrayW.Call(hCounter, winPdhFmtDouble, uintptr(unsafe.Pointer(&bufSize)), uintptr(unsafe.Pointer(&itemCount)), 0)
	if r != winPdhMoreData || bufSize == 0 || itemCount == 0 {
		return nil
	}
	buf := make([]byte, bufSize)
	if r, _, _ := procPdhGetFormattedCounterArrayW.Call(hCounter, winPdhFmtDouble, uintptr(unsafe.Pointer(&bufSize)), uintptr(unsafe.Pointer(&itemCount)), uintptr(unsafe.Pointer(&buf[0]))); r != 0 || itemCount == 0 {
		return nil
	}
	items := unsafe.Slice((*winPdhFmtCounterValueItem)(unsafe.Pointer(&buf[0])), int(itemCount))
	var maxC *float64
	for _, it := range items {
		if it.CStatus != 0 || it.DoubleValue <= 0 {
			continue
		}
		c := it.DoubleValue - 273.15
		if c >= -40.0 && c <= 150.0 {
			if maxC == nil || c > *maxC {
				v := roundTo(c, 1)
				maxC = &v
			}
		}
	}
	return maxC
}

func probePrimaryNICWin(snap *Snapshot) {
	var bestIdx uint32
	hasBest := false
	if r, _, _ := procGetBestInterface.Call(uintptr(0x08080808), uintptr(unsafe.Pointer(&bestIdx))); r == 0 && bestIdx > 0 {
		hasBest = true
	}

	var tbl *winMibIfTable2
	if r, _, _ := procGetIfTable2.Call(uintptr(unsafe.Pointer(&tbl))); r != 0 || tbl == nil {
		return
	}
	defer procFreeMibTable.Call(uintptr(unsafe.Pointer(tbl)))

	rows := unsafe.Slice(&tbl.Table[0], int(tbl.NumEntries))
	var chosen *winMibIfRow2
	if hasBest {
		for i := range rows {
			if rows[i].InterfaceIndex == bestIdx {
				chosen = &rows[i]
				break
			}
		}
	}
	if chosen == nil {
		for i := range rows {
			if rows[i].OperStatus != winIfOperStatusUp {
				continue
			}
			alias := strings.ToLower(syscall.UTF16ToString(rows[i].Alias[:]))
			if strings.Contains(alias, "loopback") || strings.Contains(alias, "vethernet") ||
				strings.Contains(alias, "wsl") || strings.Contains(alias, "tailscale") {
				continue
			}
			chosen = &rows[i]
			break
		}
	}
	if chosen == nil {
		return
	}
	if chosen.TransmitLinkSpeed > 0 && chosen.TransmitLinkSpeed < ^uint64(0) {
		mbps := int(roundTo(float64(chosen.TransmitLinkSpeed)/1_000_000.0, 0))
		if mbps > 0 {
			snap.NICLinkSpeedMbps = &mbps
		}
	}
	errs := int64(chosen.InErrors + chosen.OutErrors)
	snap.NICRxTxErrors = &errs
	dropped := int64(chosen.InDiscards)
	snap.NICRxDropped = &dropped
}

func probeProcessWorkingSetsWin() (vmmemBytes uint64, dockerBackendBytes uint64) {
	size := uint32(256 * 1024)
	for attempt := 0; attempt < 8; attempt++ {
		buf := make([]byte, size)
		var retLen uint32
		r, _, _ := procNtQuerySystemInformation.Call(
			winSysInfoClassProcess,
			uintptr(unsafe.Pointer(&buf[0])),
			uintptr(len(buf)),
			uintptr(unsafe.Pointer(&retLen)),
		)
		if uint32(r) == winStatusInfoLengthMismatch {
			if retLen > size {
				size = retLen + 65536
			} else {
				size *= 2
			}
			if size > 32*1024*1024 {
				return 0, 0
			}
			continue
		}
		if r != 0 {
			return 0, 0
		}
		offset := uint32(0)
		for int(offset)+int(unsafe.Sizeof(winSystemProcessInformation{})) <= len(buf) {
			spi := (*winSystemProcessInformation)(unsafe.Pointer(&buf[offset]))
			if spi.ImageName.Buffer != nil && spi.ImageName.Length > 0 {
				nameSlice := unsafe.Slice(spi.ImageName.Buffer, int(spi.ImageName.Length/2))
				name := strings.ToLower(syscall.UTF16ToString(nameSlice))
				ws := uint64(spi.WorkingSetSize)
				switch name {
				case "vmmemwsl", "vmmemwsl.exe", "vmmem", "vmmem.exe":
					vmmemBytes += ws
				case "com.docker.backend", "com.docker.backend.exe":
					dockerBackendBytes += ws
				}
			}
			if spi.NextEntryOffset == 0 {
				break
			}
			offset += spi.NextEntryOffset
		}
		return vmmemBytes, dockerBackendBytes
	}
	return 0, 0
}

func probeRunningWSLGuestStatsWin(ctx context.Context, rt oscarRt.WindowsRuntimeManifest) *WSLGuestStats {
	wslExe := filepath.Join(os.Getenv("SystemRoot"), `System32\wsl.exe`)
	if _, err := os.Stat(wslExe); err != nil {
		return nil
	}

	runWsl := func(timeout time.Duration, args ...string) (string, bool) {
		for attempt := 0; attempt < 2; attempt++ {
			cctx, cancel := context.WithTimeout(ctx, timeout)
			cmd := exec.CommandContext(cctx, wslExe, args...)
			cmd.Stdin = nil
			out, err := cmd.Output()
			timedOut := cctx.Err() == context.DeadlineExceeded
			cancel()
			if err == nil {
				return string(out), true
			}
			if !timedOut {
				return "", false
			}
			if attempt == 0 {
				time.Sleep(500 * time.Millisecond)
			}
		}
		return "", false
	}

	// Never cold-start WSL during a health snapshot; query only if already running.
	runningOut, ok := runWsl(8*time.Second, "--list", "--running", "--quiet")
	if !ok || strings.TrimSpace(runningOut) == "" {
		return nil
	}
	cleanRunning := strings.ReplaceAll(strings.ReplaceAll(runningOut, "\x00", ""), "\ufeff", "")
	targetDistro := "docker-desktop"
	if rt.Runtime == oscarRt.BackendWSLDistro {
		targetDistro = rt.WSLDistro
		if targetDistro == "" {
			targetDistro = oscarRt.DefaultWSLDistroName
		}
	}
	isRunning := false
	for _, ln := range strings.Split(strings.ReplaceAll(cleanRunning, "\r\n", "\n"), "\n") {
		if strings.EqualFold(strings.TrimSpace(ln), targetDistro) {
			isRunning = true
			break
		}
	}
	if !isRunning {
		return nil
	}

	shCmd := `echo INODE; df -P -i /; echo BLOCK; df -P -k /`
	if rt.Runtime == oscarRt.BackendWSLDistro {
		shCmd = `echo INODE; (df -P -i /var/lib/docker 2>/dev/null || df -P -i /); echo BLOCK; (df -P -k /var/lib/docker 2>/dev/null || df -P -k /); echo GUEST; [ -f /var/run/reboot-required ] && echo REBOOT=1 || echo REBOOT=0; if [ -f /var/lib/oscar-host/last-patched-at ]; then printf LASTPATCH=; cat /var/lib/oscar-host/last-patched-at 2>/dev/null; echo; elif [ -f /var/lib/apt/periodic/upgrade-stamp ]; then printf LASTPATCH_EPOCH=; stat -c %Y /var/lib/apt/periodic/upgrade-stamp 2>/dev/null; elif [ -f /var/log/dpkg.log ]; then printf LASTPATCH_EPOCH=; stat -c %Y /var/log/dpkg.log 2>/dev/null; fi; if [ -f /var/lib/oscar-host/pending-security-updates ]; then printf SECUPDATES=; cat /var/lib/oscar-host/pending-security-updates 2>/dev/null; echo; elif [ -f /var/lib/update-notifier/updates-available ]; then sed -n s/^/UPDAVAIL=/p /var/lib/update-notifier/updates-available 2>/dev/null; fi`
	}
	dfOut, ok := runWsl(12*time.Second, "-d", targetDistro, "-u", "root", "--", "sh", "-c", shCmd)
	if !ok || strings.TrimSpace(dfOut) == "" {
		return nil
	}
	parsed := ParseWSLInodeAndGuestOutput(dfOut)
	return &parsed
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

func findActiveVhdxPathWin(rt oscarRt.WindowsRuntimeManifest) string {
	var candidates []string
	distro := rt.WSLDistro
	if distro == "" {
		distro = oscarRt.DefaultWSLDistroName
	}
	progData := strings.TrimSpace(os.Getenv("ProgramData"))
	if progData == "" {
		progData = `C:\ProgramData`
	}
	userProf := strings.TrimSpace(os.Getenv("USERPROFILE"))
	if rt.Runtime == oscarRt.BackendWSLDistro {
		if rt.InstallDir != "" {
			candidates = append(candidates, filepath.Join(rt.InstallDir, "ext4.vhdx"))
		}
		candidates = append(candidates, filepath.Join(progData, "OSCAR", "wsl", distro, "ext4.vhdx"))
		if userProf != "" {
			candidates = append(candidates, filepath.Join(userProf, "AppData", "Local", "OSCAR", "wsl", distro, "ext4.vhdx"))
		}
		if lx := findWSLDistroVhdxFromRegistry(distro); lx != "" {
			candidates = append(candidates, lx)
		}
	} else if userProf != "" {
		candidates = append(candidates,
			filepath.Join(userProf, "AppData", "Local", "Docker", "wsl", "disk", "docker_data.vhdx"),
			filepath.Join(userProf, "AppData", "Local", "Docker", "wsl", "data", "ext4.vhdx"),
		)
	}

	var bestPath string
	var bestSize int64 = -1
	seen := map[string]bool{}
	for _, cand := range candidates {
		if cand == "" {
			continue
		}
		clean := filepath.Clean(cand)
		key := strings.ToLower(clean)
		if seen[key] {
			continue
		}
		seen[key] = true
		if oscarRt.CheckPathIsSafeFile(clean) != nil {
			continue
		}
		if fi, err := os.Stat(clean); err == nil && fi.Mode().IsRegular() && fi.Size() > bestSize {
			bestPath = clean
			bestSize = fi.Size()
		}
	}
	return bestPath
}

func findWSLDistroVhdxFromRegistry(distro string) string {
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
