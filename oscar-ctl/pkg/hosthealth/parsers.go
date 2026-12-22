package hosthealth

import (
	"encoding/binary"
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	maxVerifyReceiptBytes = 65536
	maxUSBConfigBytes     = 65536
)

var (
	safeSnapIDRe      = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)
	timedateOffsetRe  = regexp.MustCompile(`Offset=([+-]?[0-9]+(?:\.[0-9]+)?)(us|ms|s)\b`)
	ntpqOffsetRe      = regexp.MustCompile(`offset=([+-]?[0-9]+(?:\.[0-9]+)?)`)
	ntpqLeap00Re      = regexp.MustCompile(`\bleap=00\b`)
	w32tmPhaseRe      = regexp.MustCompile(`^\s*Phase Offset\s*:\s*([+-]?[0-9]+(?:\.[0-9]+)?)s\s*$`)
	w32tmStratumRe    = regexp.MustCompile(`^\s*Stratum\s*:\s*([0-9]+)`)
	w32tmSourceRe     = regexp.MustCompile(`^\s*Source\s*:\s*(.+)$`)
	w32tmLocalClockRe = regexp.MustCompile(`(?i)Local CMOS Clock|Free-running System Clock|Unspecified`)
	wslUpdAvailSecRe  = regexp.MustCompile(`^UPDAVAIL=(\d+)\s+.*security`)
	wslDigitsRe       = regexp.MustCompile(`^\d+$`)
)

// SmartMetrics holds parsed NVMe or SATA SMART reliability metrics.
type SmartMetrics struct {
	Model                 string
	WearPct               *float64
	SparePct              *float64
	MediaErrors           *int64
	UnsafeShutdowns       *int64
	TempCMax              *float64
	ProjectedEnduranceYrs *float64
}

// BackupMetadataInfo captures host-level USB backup references needed for downstream SMART/timer probes.
type BackupMetadataInfo struct {
	USBMode       string
	USBMount      string
	USBUUID       string
	USBDiskNumber *int
}

func roundTo(v float64, decimals int) float64 {
	pow := math.Pow(10, float64(decimals))
	return math.Round(v*pow) / pow
}

func collapseSpaces(s string) string {
	return strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
}

func computeProjectedEnduranceYrs(wear *float64, poh *float64) *float64 {
	if wear == nil {
		return nil
	}
	w := *wear
	if w >= 100.0 {
		z := 0.0
		return &z
	}
	if w > 0 && poh != nil && *poh > 0 {
		yrs := ((100.0 - w) / w) * (*poh / 8760.0)
		if yrs > 99.9 {
			yrs = 99.9
		}
		v := roundTo(yrs, 1)
		return &v
	}
	return nil
}

func jsonFloat(m map[string]any, keys ...string) *float64 {
	for _, k := range keys {
		raw, ok := m[k]
		if !ok || raw == nil {
			continue
		}
		if f, ok := raw.(float64); ok && !math.IsNaN(f) && !math.IsInf(f, 0) {
			v := f
			return &v
		}
	}
	return nil
}

func jsonInt64(m map[string]any, keys ...string) *int64 {
	if f := jsonFloat(m, keys...); f != nil {
		v := int64(*f)
		return &v
	}
	return nil
}

func jsonString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if raw, ok := m[k]; ok {
			if s, ok := raw.(string); ok {
				if cleaned := collapseSpaces(s); cleaned != "" {
					return cleaned
				}
			}
		}
	}
	return ""
}

// ParseNVMeSmartJSON parses `nvme smart-log -o json` (+ optional `nvme id-ctrl -o json`)
// with exact parity to parse_nvme_smart_json in oscar-host-health.sh:585-655.
func ParseNVMeSmartJSON(smartRaw, ctrlRaw []byte) (SmartMetrics, bool) {
	var s map[string]any
	if err := json.Unmarshal(smartRaw, &s); err != nil || s == nil {
		return SmartMetrics{}, false
	}
	var c map[string]any
	if len(ctrlRaw) > 0 {
		_ = json.Unmarshal(ctrlRaw, &c)
	}

	var out SmartMetrics
	if c != nil {
		out.Model = jsonString(c, "mn", "model_number", "model_name")
	}
	if out.Model == "" {
		out.Model = jsonString(s, "mn", "model_number", "model_name")
	}

	out.WearPct = jsonFloat(s, "percent_used", "percentage_used")
	out.SparePct = jsonFloat(s, "avail_spare", "available_spare")
	out.MediaErrors = jsonInt64(s, "media_errors")
	out.UnsafeShutdowns = jsonInt64(s, "unsafe_shutdowns")
	poh := jsonFloat(s, "power_on_hours")

	var temps []float64
	addTemp := func(v *float64) {
		if v == nil {
			return
		}
		t := *v
		if t >= 200.0 {
			t -= 273.15
		}
		if t >= -40.0 && t <= 150.0 {
			temps = append(temps, t)
		}
	}
	addTemp(jsonFloat(s, "temperature"))
	for i := 1; i <= 8; i++ {
		addTemp(jsonFloat(s, "temperature_sensor_"+strconv.Itoa(i)))
	}
	if len(temps) > 0 {
		maxT := temps[0]
		for _, t := range temps[1:] {
			if t > maxT {
				maxT = t
			}
		}
		v := roundTo(maxT, 1)
		out.TempCMax = &v
	}

	out.ProjectedEnduranceYrs = computeProjectedEnduranceYrs(out.WearPct, poh)
	return out, true
}

// ParseSmartctlJSON parses `smartctl -A -i -H -j` output (both NVMe and SATA/ATA)
// with exact parity to parse_smartctl_json in oscar-host-health.sh:688-778.
func ParseSmartctlJSON(raw []byte) (SmartMetrics, bool) {
	var d map[string]any
	if err := json.Unmarshal(raw, &d); err != nil || d == nil {
		return SmartMetrics{}, false
	}
	var out SmartMetrics
	out.Model = jsonString(d, "model_name", "scsi_model_name")

	var poh *float64
	if nvme, ok := d["nvme_smart_health_information_log"].(map[string]any); ok {
		out.WearPct = jsonFloat(nvme, "percentage_used")
		out.SparePct = jsonFloat(nvme, "available_spare")
		out.MediaErrors = jsonInt64(nvme, "media_errors")
		out.UnsafeShutdowns = jsonInt64(nvme, "unsafe_shutdowns")
		poh = jsonFloat(nvme, "power_on_hours")

		var temps []float64
		if t := jsonFloat(nvme, "temperature"); t != nil && *t >= -40 && *t <= 150 {
			temps = append(temps, *t)
		}
		if sensors, ok := nvme["temperature_sensors"].([]any); ok {
			for _, st := range sensors {
				if f, ok := st.(float64); ok && f >= -40 && f <= 150 {
					temps = append(temps, f)
				}
			}
		}
		if len(temps) > 0 {
			maxT := temps[0]
			for _, t := range temps[1:] {
				if t > maxT {
					maxT = t
				}
			}
			v := roundTo(maxT, 1)
			out.TempCMax = &v
		}
	} else {
		if tempObj, ok := d["temperature"].(map[string]any); ok {
			if ct := jsonFloat(tempObj, "current"); ct != nil && *ct >= -40 && *ct <= 150 {
				v := roundTo(*ct, 1)
				out.TempCMax = &v
			}
		}
		if pohObj, ok := d["power_on_time"].(map[string]any); ok {
			poh = jsonFloat(pohObj, "hours")
		}
		if ataObj, ok := d["ata_smart_attributes"].(map[string]any); ok {
			if table, ok := ataObj["table"].([]any); ok {
				var mediaAcc int64
				sawMedia := false
				for _, elem := range table {
					attr, ok := elem.(map[string]any)
					if !ok {
						continue
					}
					aid := jsonInt64(attr, "id")
					if aid == nil {
						continue
					}
					name := jsonString(attr, "name")
					val := jsonFloat(attr, "value")
					var rawVal *float64
					if rawObj, ok := attr["raw"].(map[string]any); ok {
						rawVal = jsonFloat(rawObj, "value")
					}
					switch *aid {
					case 231, 233, 202, 177:
						if out.WearPct == nil {
							if strings.Contains(name, "Used") && rawVal != nil && *rawVal >= 0 && *rawVal <= 100 {
								v := *rawVal
								out.WearPct = &v
							} else if val != nil && *val >= 0 && *val <= 100 {
								v := 100.0 - *val
								out.WearPct = &v
							}
						}
					case 187, 198:
						if rawVal != nil {
							mediaAcc += int64(*rawVal)
							sawMedia = true
						}
					case 192:
						if rawVal != nil && out.UnsafeShutdowns == nil {
							v := int64(*rawVal)
							out.UnsafeShutdowns = &v
						}
					}
				}
				if sawMedia {
					out.MediaErrors = &mediaAcc
				}
			}
		}
	}

	out.ProjectedEnduranceYrs = computeProjectedEnduranceYrs(out.WearPct, poh)
	return out, true
}

// ParseChronycTracking parses `chronyc tracking` output matching oscar-host-health.sh:1178-1204.
func ParseChronycTracking(out string) (synced bool, offsetMs *float64, ok bool) {
	if strings.TrimSpace(out) == "" {
		return false, nil, false
	}
	var lastOff, sysOff, leap, refid string
	for _, line := range strings.Split(out, "\n") {
		k, v, found := strings.Cut(line, ":")
		if !found {
			continue
		}
		k = strings.TrimSpace(k)
		v = strings.TrimSpace(v)
		switch k {
		case "Last offset":
			if flds := strings.Fields(v); len(flds) > 0 && lastOff == "" {
				lastOff = flds[0]
			}
		case "System time":
			if flds := strings.Fields(v); len(flds) > 0 && sysOff == "" {
				sysOff = flds[0]
			}
		case "Leap status":
			if leap == "" {
				leap = v
			}
		case "Reference ID":
			if flds := strings.Fields(v); len(flds) > 0 && refid == "" {
				refid = flds[0]
			}
		}
	}
	offStr := lastOff
	if offStr == "" {
		offStr = sysOff
	}
	if offStr != "" {
		if sec, err := strconv.ParseFloat(offStr, 64); err == nil && !math.IsNaN(sec) {
			ms := roundTo(math.Abs(sec)*1000.0, 2)
			offsetMs = &ms
		}
	}
	synced = leap == "Normal" && refid != "" && refid != "00000000"
	return synced, offsetMs, true
}

// ParseTimedatectl parses `timedatectl show -p NTPSynchronized --value` and `show-timesync`.
func ParseTimedatectl(syncedOut, msgOut string) (synced bool, offsetMs *float64, ok bool) {
	s := strings.TrimSpace(syncedOut)
	if m := timedateOffsetRe.FindStringSubmatch(msgOut); len(m) == 3 {
		if num, err := strconv.ParseFloat(m[1], 64); err == nil {
			v := math.Abs(num)
			switch m[2] {
			case "us":
				v /= 1000.0
			case "s":
				v *= 1000.0
			}
			ms := roundTo(v, 2)
			offsetMs = &ms
		}
	}
	if s == "" {
		return false, offsetMs, false
	}
	return s == "yes", offsetMs, true
}

// ParseNtpqRv parses `ntpq -c rv` output matching oscar-host-health.sh:1236-1246.
func ParseNtpqRv(out string) (synced bool, offsetMs *float64, ok bool) {
	if strings.TrimSpace(out) == "" {
		return false, nil, false
	}
	if m := ntpqOffsetRe.FindStringSubmatch(out); len(m) == 2 {
		if val, err := strconv.ParseFloat(m[1], 64); err == nil {
			ms := roundTo(math.Abs(val), 2)
			offsetMs = &ms
		}
	}
	synced = ntpqLeap00Re.MatchString(out)
	return synced, offsetMs, true
}

// ParseW32tmStatus parses `w32tm.exe /query /status` output matching oscar-host-health.ps1:703-723.
func ParseW32tmStatus(out string) (synced bool, offsetMs *float64) {
	if strings.TrimSpace(out) == "" {
		return false, nil
	}
	var stratum *int
	var source string
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimSuffix(line, "\r")
		if m := w32tmPhaseRe.FindStringSubmatch(line); len(m) == 2 {
			if sec, err := strconv.ParseFloat(m[1], 64); err == nil {
				ms := roundTo(math.Abs(sec)*1000.0, 2)
				offsetMs = &ms
			}
		} else if m := w32tmStratumRe.FindStringSubmatch(line); len(m) == 2 {
			if sv, err := strconv.Atoi(m[1]); err == nil {
				stratum = &sv
			}
		} else if m := w32tmSourceRe.FindStringSubmatch(line); len(m) == 2 {
			source = strings.TrimSpace(m[1])
		}
	}
	if stratum != nil && *stratum >= 1 && *stratum <= 15 && source != "" && !w32tmLocalClockRe.MatchString(source) {
		synced = true
	}
	return synced, offsetMs
}

// ParseOSPatchJSON applies `oscar-os-patch.sh status --json` output into snap,
// matching oscar-host-health.sh:1261-1303.
func ParseOSPatchJSON(raw []byte, snap *Snapshot) bool {
	var d struct {
		Boot *struct {
			FreeBytes *uint64  `json:"freeBytes"`
			UsedPct   *float64 `json:"usedPct"`
		} `json:"boot"`
		RebootRequired       *bool   `json:"rebootRequired"`
		PendingSecurityCount *int    `json:"pendingSecurityCount"`
		PendingTotalCount    *int    `json:"pendingTotalCount"`
		PendingDockerCount   *int    `json:"pendingDockerCount"`
		LastPatchedAt        *string `json:"lastPatchedAt"`
		AptCacheAgeDays      *int    `json:"aptCacheAgeDays"`
		LtsEolDate           *string `json:"ltsEolDate"`
		DockerPackagesHeld   *bool   `json:"dockerPackagesHeld"`
		Tpm2Luks             *struct {
			Tpm2Active *bool `json:"tpm2Active"`
		} `json:"tpm2Luks"`
	}
	if err := json.Unmarshal(raw, &d); err != nil {
		return false
	}
	if d.Boot != nil {
		snap.HostBootFreeBytes = d.Boot.FreeBytes
		if d.Boot.UsedPct != nil {
			v := roundTo(*d.Boot.UsedPct, 1)
			snap.HostBootUsedPct = &v
		}
	}
	snap.HostOSRebootRequired = d.RebootRequired
	snap.HostOSPendingSecurityUpdates = d.PendingSecurityCount
	snap.HostOSPendingTotalUpdates = d.PendingTotalCount
	snap.HostOSPendingDockerUpdates = d.PendingDockerCount
	if d.LastPatchedAt != nil && strings.TrimSpace(*d.LastPatchedAt) != "" {
		v := strings.TrimSpace(*d.LastPatchedAt)
		snap.HostOSLastPatchedAt = &v
	}
	snap.HostOSAptCacheAgeDays = d.AptCacheAgeDays
	if d.LtsEolDate != nil && strings.TrimSpace(*d.LtsEolDate) != "" {
		v := strings.TrimSpace(*d.LtsEolDate)
		snap.HostOSLtsEolDate = &v
	}
	snap.HostOSDockerHeld = d.DockerPackagesHeld
	if d.Tpm2Luks != nil {
		snap.HostOSTpm2LuksActive = d.Tpm2Luks.Tpm2Active
	}
	return true
}

// CollectBackupMetadata reads .env OSCAR_BACKUP_MODE, USB backup config (.env or .json),
// LATEST -> epoch.json age, and closed-loop last-verify.json receipts (symlink-safe, <= 64 KiB).
func CollectBackupMetadata(releaseDir, usbConfigPath string, now time.Time, snap *Snapshot) BackupMetadataInfo {
	var info BackupMetadataInfo
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(releaseDir, ".env")); err == nil {
		if ef.Get("OSCAR_BACKUP_MODE", "disabled") == "single" {
			snap.BackupEnabled = true
			m := "single"
			snap.USBBackupMode = &m
		}
	}

	if usbConfigPath != "" {
		if raw, err := oscarRt.ReadRegularFileBounded(usbConfigPath, maxUSBConfigBytes); err == nil {
			trimmed := strings.TrimSpace(string(raw))
			var usbLabel string
			if strings.HasPrefix(trimmed, "{") {
				// Windows %ProgramData%\OSCAR\usb-backup.json format
				var cfg struct {
					Mode        string `json:"mode"`
					TargetPath  string `json:"targetPath"`
					VolumeLabel string `json:"volumeLabel"`
					DiskNumber  *int   `json:"diskNumber"`
				}
				if json.Unmarshal(raw, &cfg) == nil {
					info.USBMode = strings.ToLower(strings.TrimSpace(cfg.Mode))
					info.USBMount = strings.TrimSpace(cfg.TargetPath)
					usbLabel = strings.TrimSpace(cfg.VolumeLabel)
					if cfg.DiskNumber != nil && *cfg.DiskNumber >= 0 {
						info.USBDiskNumber = cfg.DiskNumber
					}
				}
			} else {
				// Linux /etc/oscar/usb-backup.env format
				kv := parseEnvKV(trimmed)
				info.USBMode = strings.ToLower(strings.TrimSpace(kv["USB_BACKUP_MODE"]))
				info.USBMount = strings.TrimSpace(kv["USB_BACKUP_MOUNT"])
				info.USBUUID = strings.TrimSpace(kv["USB_BACKUP_FS_UUID"])
				usbLabel = strings.TrimSpace(kv["USB_BACKUP_LABEL"])
			}

			if info.USBMode == "continual" || info.USBMode == "occasional" {
				snap.BackupEnabled = true
				m := info.USBMode
				snap.USBBackupMode = &m
			}
			if usbLabel != "" {
				snap.USBBackupTargetLabel = &usbLabel
			} else if info.USBMount != "" {
				lbl := filepath.Base(strings.TrimRight(info.USBMount, `/\`))
				if lbl != "" && lbl != "." && lbl != string(filepath.Separator) {
					snap.USBBackupTargetLabel = &lbl
				}
			}

			var snapTS string
			if info.USBMount != "" {
				backupRoot := filepath.Join(info.USBMount, "OSCAR-Backup")
				if oscarRt.CheckPathIsSafeDir(backupRoot) == nil {
					latestPath := filepath.Join(backupRoot, "LATEST")
					if lraw, lerr := oscarRt.ReadRegularFileBounded(latestPath, maxUSBConfigBytes); lerr == nil {
						snapID := parseEnvKV(string(lraw))["snapshot_id"]
						if snapID != "" && safeSnapIDRe.MatchString(snapID) && !strings.Contains(snapID, "..") {
							epochPath := filepath.Join(backupRoot, "snapshots", snapID, "epoch.json")
							snapTS = extractSnapshotTimestamp(epochPath)
						}
					}
				}
			}
			if snapTS == "" {
				cachePath := filepath.Join(filepath.Dir(usbConfigPath), "usb-backup-last-snapshot.json")
				snapTS = extractSnapshotTimestamp(cachePath)
			}
			if snapTS != "" {
				if hrs, ok := computeHoursSinceISO(snapTS, now); ok {
					snap.HoursSinceVerifiedBackup = &hrs
				}
			}
		}
	}

	// Closed-loop backup verification receipt (last-verify.json)
	var candidates []string
	if envVF := strings.TrimSpace(os.Getenv("OSCAR_HOST_HEALTH_BACKUP_VERIFY_FILE")); envVF != "" {
		candidates = append(candidates, envVF)
	}
	if info.USBMount != "" {
		backupRoot := filepath.Join(info.USBMount, "OSCAR-Backup")
		if oscarRt.CheckPathIsSafeDir(backupRoot) == nil {
			candidates = append(candidates, filepath.Join(backupRoot, "last-verify.json"))
		}
	}
	if usbConfigPath != "" {
		candidates = append(candidates, filepath.Join(filepath.Dir(usbConfigPath), "usb-backup-last-verify.json"))
	}
	for _, vf := range candidates {
		raw, err := oscarRt.ReadRegularFileBounded(vf, maxVerifyReceiptBytes)
		if err != nil || len(raw) == 0 {
			continue
		}
		var doc struct {
			VerifiedAt *string `json:"verifiedAt"`
			Passed     *bool   `json:"passed"`
			Message    *string `json:"message"`
			SnapshotID *string `json:"snapshotId"`
		}
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		if doc.VerifiedAt != nil && strings.TrimSpace(*doc.VerifiedAt) != "" {
			v := sanitizeOneLine(*doc.VerifiedAt)
			snap.BackupLastVerifiedAt = &v
		}
		if doc.Passed != nil {
			v := *doc.Passed
			snap.BackupVerifyPassed = &v
		}
		if doc.Message != nil && strings.TrimSpace(*doc.Message) != "" {
			v := sanitizeOneLine(*doc.Message)
			if len(v) > 256 {
				v = v[:256]
			}
			snap.BackupVerifyMessage = &v
		} else if doc.SnapshotID != nil && strings.TrimSpace(*doc.SnapshotID) != "" {
			v := "Snapshot " + sanitizeOneLine(*doc.SnapshotID)
			snap.BackupVerifyMessage = &v
		}
		if snap.BackupLastVerifiedAt != nil || snap.BackupVerifyPassed != nil {
			break
		}
	}
	return info
}

func extractSnapshotTimestamp(path string) string {
	raw, err := oscarRt.ReadRegularFileBounded(path, maxVerifyReceiptBytes)
	if err != nil {
		return ""
	}
	var m map[string]any
	if json.Unmarshal(raw, &m) != nil {
		return ""
	}
	for _, k := range []string{"verifiedAt", "createdAt", "completedAt", "updatedAt"} {
		if v, ok := m[k].(string); ok && strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func computeHoursSinceISO(iso string, now time.Time) (float64, bool) {
	iso = strings.TrimSpace(iso)
	if iso == "" {
		return 0, false
	}
	for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02T15:04:05"} {
		if t, err := time.Parse(layout, iso); err == nil {
			hrs := now.UTC().Sub(t.UTC()).Hours()
			if hrs < 0 {
				hrs = 0
			}
			return roundTo(hrs, 2), true
		}
	}
	return 0, false
}

func sanitizeOneLine(s string) string {
	s = strings.ReplaceAll(s, "\r", "")
	s = strings.ReplaceAll(s, "\n", " ")
	return strings.TrimSpace(s)
}

func parseEnvKV(raw string) map[string]string {
	out := map[string]string{}
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSuffix(line, "\r")
		if line == "" || strings.HasPrefix(strings.TrimSpace(line), "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		if _, exists := out[k]; !exists {
			out[k] = strings.TrimSpace(v)
		}
	}
	return out
}

// FormatWindowsOSPrettyName converts Registry ProductName + CurrentBuildNumber into
// the exact Win32_OperatingSystem.Caption format (fixing Microsoft's Windows 11
// registry compatibility quirk where ProductName stays "Windows 10 ..." for builds >= 22000).
func FormatWindowsOSPrettyName(productName, buildNumberStr string) string {
	name := collapseSpaces(productName)
	if name == "" {
		return "Microsoft Windows"
	}
	if build, err := strconv.Atoi(strings.TrimSpace(buildNumberStr)); err == nil && build >= 22000 {
		if strings.Contains(name, "Windows 10") {
			name = strings.Replace(name, "Windows 10", "Windows 11", 1)
		}
	}
	if !strings.HasPrefix(strings.ToLower(name), "microsoft ") {
		name = "Microsoft " + name
	}
	return name
}

// WSLGuestStats holds inode, ext4 block utilization, and Linux guest maintenance state
// parsed from the single quote-free POSIX probe executed inside an already-running WSL distro.
type WSLGuestStats struct {
	InodeUsedPct                *float64
	InodeUsedCount              *uint64
	InodeTotalCount             *uint64
	Ext4UsedBytes               *uint64
	Ext4TotalBytes              *uint64
	GuestRebootRequired         *bool
	GuestPendingSecurityUpdates *int
	GuestLastPatchedAt          *string
}

// ParseWSLInodeAndGuestOutput parses the stdout of Get-OscarWslInodeStats's POSIX probe
// (oscar-windows-runtime.ps1:1211-1299), stripping UTF-16 NUL bytes and BOM markers.
func ParseWSLInodeAndGuestOutput(raw string) WSLGuestStats {
	var out WSLGuestStats
	clean := strings.ReplaceAll(strings.ReplaceAll(raw, "\x00", ""), "\ufeff", "")
	section := ""
	for _, rawLine := range strings.Split(strings.ReplaceAll(clean, "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		switch line {
		case "INODE", "BLOCK", "GUEST":
			section = line
			continue
		}
		if section == "GUEST" {
			switch {
			case line == "REBOOT=1":
				v := true
				out.GuestRebootRequired = &v
			case line == "REBOOT=0":
				v := false
				out.GuestRebootRequired = &v
			case strings.HasPrefix(line, "LASTPATCH="):
				cand := strings.TrimSpace(strings.TrimPrefix(line, "LASTPATCH="))
				for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02T15:04:05"} {
					if t, err := time.Parse(layout, cand); err == nil {
						s := t.UTC().Format(time.RFC3339)
						out.GuestLastPatchedAt = &s
						break
					}
				}
			case strings.HasPrefix(line, "LASTPATCH_EPOCH="):
				rawEp := strings.TrimSpace(strings.TrimPrefix(line, "LASTPATCH_EPOCH="))
				if ep, err := strconv.ParseInt(rawEp, 10, 64); err == nil && ep > 946684800 {
					s := time.Unix(ep, 0).UTC().Format(time.RFC3339)
					out.GuestLastPatchedAt = &s
				}
			case strings.HasPrefix(line, "SECUPDATES="):
				rawN := strings.TrimSpace(strings.TrimPrefix(line, "SECUPDATES="))
				if n, err := strconv.Atoi(rawN); err == nil && n >= 0 {
					out.GuestPendingSecurityUpdates = &n
				}
			default:
				if m := wslUpdAvailSecRe.FindStringSubmatch(line); len(m) == 2 {
					if n, err := strconv.Atoi(m[1]); err == nil && n >= 0 {
						if out.GuestPendingSecurityUpdates == nil || n > *out.GuestPendingSecurityUpdates {
							v := n
							out.GuestPendingSecurityUpdates = &v
						}
					}
				}
			}
			continue
		}
		if strings.HasPrefix(line, "Filesystem") {
			continue
		}
		cols := strings.Fields(line)
		if len(cols) < 4 || !wslDigitsRe.MatchString(cols[1]) || !wslDigitsRe.MatchString(cols[2]) {
			continue
		}
		if section == "INODE" && out.InodeTotalCount == nil {
			tInodes, err1 := strconv.ParseUint(cols[1], 10, 64)
			uInodes, err2 := strconv.ParseUint(cols[2], 10, 64)
			if err1 == nil && err2 == nil && tInodes > 0 {
				out.InodeTotalCount = &tInodes
				out.InodeUsedCount = &uInodes
				pct := roundTo((float64(uInodes)/float64(tInodes))*100.0, 2)
				out.InodeUsedPct = &pct
			}
		} else if section == "BLOCK" && out.Ext4TotalBytes == nil {
			tKib, err1 := strconv.ParseUint(cols[1], 10, 64)
			uKib, err2 := strconv.ParseUint(cols[2], 10, 64)
			if err1 == nil && err2 == nil && tKib > 0 {
				tb := tKib * 1024
				ub := uKib * 1024
				out.Ext4TotalBytes = &tb
				out.Ext4UsedBytes = &ub
			}
		}
	}
	return out
}

// ParseNVMeSmartLogBytes parses a raw 512-byte NVMe SMART / Health Information Log Page (0x02)
// returned by Win32 IOCTL_STORAGE_QUERY_PROPERTY (NVMeDataTypeLogPage) per NVMe Base Spec.
func ParseNVMeSmartLogBytes(buf []byte) (SmartMetrics, bool) {
	if len(buf) < 216 {
		return SmartMetrics{}, false
	}
	var m SmartMetrics

	// Byte 3: Available Spare (%)
	spare := float64(buf[3])
	if spare >= 0 && spare <= 100 {
		v := roundTo(spare, 1)
		m.SparePct = &v
	}
	// Byte 5: Percentage Used (0..255)
	wear := float64(buf[5])
	if wear >= 0 && wear <= 255 {
		v := roundTo(wear, 1)
		m.WearPct = &v
	}

	// Bytes 1..2: Composite Temperature (Kelvin, uint16 LE)
	// Bytes 200..215: Temperature Sensors 1..8 (Kelvin, 8 x uint16 LE)
	var maxC *float64
	considerKelvin := func(k uint16) {
		if k == 0 {
			return
		}
		c := float64(k) - 273.15
		if c >= -40.0 && c <= 150.0 {
			if maxC == nil || c > *maxC {
				v := roundTo(c, 1)
				maxC = &v
			}
		}
	}
	considerKelvin(binary.LittleEndian.Uint16(buf[1:3]))
	for off := 200; off <= 214; off += 2 {
		considerKelvin(binary.LittleEndian.Uint16(buf[off : off+2]))
	}
	m.TempCMax = maxC

	// Bytes 128..135: Power On Hours (low 64 bits of 128-bit LE counter)
	pohVal := binary.LittleEndian.Uint64(buf[128:136])
	var poh *float64
	if pohVal > 0 {
		v := float64(pohVal)
		poh = &v
	}
	// Bytes 144..151: Unsafe Shutdowns
	unsafeSD := int64(binary.LittleEndian.Uint64(buf[144:152]))
	if unsafeSD >= 0 {
		m.UnsafeShutdowns = &unsafeSD
	}
	// Bytes 160..167: Media and Data Integrity Errors
	mediaErr := int64(binary.LittleEndian.Uint64(buf[160:168]))
	if mediaErr >= 0 {
		m.MediaErrors = &mediaErr
	}
	m.ProjectedEnduranceYrs = computeProjectedEnduranceYrs(m.WearPct, poh)
	return m, true
}
