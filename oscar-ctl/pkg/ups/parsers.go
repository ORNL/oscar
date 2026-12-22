package ups

import (
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

var (
	pmsetPctRe    = regexp.MustCompile(`(\d+)%`)
	pmsetRemainRe = regexp.MustCompile(`(\d+):(\d{2})\s+remaining`)
)

func round2(v float64) float64 { return math.Round(v*100) / 100 }
func round1(v float64) float64 { return math.Round(v*10) / 10 }

func combineMfrModel(mfr, mdl string) string {
	mfr = strings.TrimSpace(mfr)
	mdl = strings.TrimSpace(mdl)
	if mfr != "" && mdl != "" {
		if strings.HasPrefix(strings.ToLower(mdl), strings.ToLower(mfr)) {
			return mdl
		}
		return mfr + " " + mdl
	}
	if mdl != "" {
		return mdl
	}
	return mfr
}

// ParseNUTOutput parses `upsc <target>` output with exact parity to oscar-ups.sh:365-423
// and oscar-ups.ps1:484-551.
func ParseNUTOutput(target, output string) (ProbeReading, error) {
	if strings.TrimSpace(output) == "" {
		return ProbeReading{}, errors.New("empty upsc output")
	}
	r := ProbeReading{
		Driver:  "nut",
		UPSName: target,
	}
	var mfr, mdl string
	for _, line := range strings.Split(output, "\n") {
		line = strings.TrimSuffix(line, "\r")
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		v = strings.TrimSpace(v)
		switch k {
		case "ups.status":
			r.RawStatus = v
		case "battery.charge":
			if f, err := strconv.ParseFloat(v, 64); err == nil {
				val := round2(f)
				r.BatteryPct = &val
			}
		case "battery.runtime":
			if f, err := strconv.ParseFloat(v, 64); err == nil {
				sec := int(math.Round(f))
				r.RuntimeSeconds = &sec
			}
		case "ups.load":
			if f, err := strconv.ParseFloat(v, 64); err == nil {
				val := round2(f)
				r.LoadPct = &val
			}
		case "input.voltage":
			if f, err := strconv.ParseFloat(v, 64); err == nil {
				val := round2(f)
				r.InputVoltage = &val
			}
		case "ups.mfr", "device.mfr":
			if mfr == "" {
				mfr = v
			}
		case "ups.model", "device.model":
			if mdl == "" {
				mdl = v
			}
		}
	}
	r.Model = combineMfrModel(mfr, mdl)

	var sawOL, sawCommBad bool
	for _, tok := range strings.Fields(r.RawStatus) {
		switch strings.ToUpper(tok) {
		case "OL":
			sawOL = true
		case "OB", "DISCHRG":
			r.OnBattery = true
		case "LB":
			r.LowBattery = true
		case "RB":
			r.ReplaceBattery = true
		case "OVER":
			r.Overload = true
		case "FSD":
			r.FSD = true
		case "COMMBAD", "NOCOMM", "OFF":
			sawCommBad = true
		}
	}

	switch {
	case r.FSD:
		r.Status = "SHUTTING_DOWN"
		r.Message = fmt.Sprintf("UPS forced shutdown (FSD) signaled by NUT (%s).", target)
	case sawCommBad || strings.TrimSpace(r.RawStatus) == "":
		r.Status = "COMMS_LOST"
		r.Message = fmt.Sprintf("NUT reported communication loss with UPS (%s).", target)
	case r.OnBattery && r.LowBattery:
		r.Status = "LOW_BATTERY"
		r.Message = fmt.Sprintf("UPS on battery with LOW BATTERY warning (%s).", target)
	case r.OnBattery:
		r.Status = "ON_BATTERY"
		r.Message = fmt.Sprintf("UPS running on battery power (%s).", target)
	case sawOL:
		r.Status = "ONLINE"
		r.Message = "UPS is online (AC utility power)."
	default:
		r.Status = "ONLINE"
		r.Message = fmt.Sprintf("UPS reporting status: %s.", r.RawStatus)
	}
	return r, nil
}

// ParseApcupsdOutput parses `apcaccess status <target>` output with exact parity to
// oscar-ups.sh:433-493 and oscar-ups.ps1:565-612.
func ParseApcupsdOutput(target, output string) (ProbeReading, error) {
	if strings.TrimSpace(output) == "" {
		return ProbeReading{}, errors.New("empty apcaccess output")
	}
	r := ProbeReading{
		Driver:  "apcupsd",
		UPSName: target,
	}
	for _, line := range strings.Split(output, "\n") {
		line = strings.TrimSuffix(line, "\r")
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		k = strings.ToUpper(strings.TrimSpace(k))
		v = strings.TrimSpace(v)
		firstTok := ""
		if flds := strings.Fields(v); len(flds) > 0 {
			firstTok = flds[0]
		}
		switch k {
		case "STATUS":
			r.RawStatus = v
		case "UPSNAME":
			if v != "" {
				r.UPSName = v
			}
		case "MODEL":
			r.Model = v
		case "BCHARGE":
			if f, err := strconv.ParseFloat(firstTok, 64); err == nil {
				val := round2(f)
				r.BatteryPct = &val
			}
		case "TIMELEFT":
			if f, err := strconv.ParseFloat(firstTok, 64); err == nil {
				sec := int(math.Floor((f * 60.0) + 0.5))
				r.RuntimeSeconds = &sec
			}
		case "LOADPCT":
			if f, err := strconv.ParseFloat(firstTok, 64); err == nil {
				val := round2(f)
				r.LoadPct = &val
			}
		case "LINEV":
			if f, err := strconv.ParseFloat(firstTok, 64); err == nil {
				val := round2(f)
				r.InputVoltage = &val
			}
		}
	}

	upper := strings.ToUpper(r.RawStatus)
	if strings.Contains(upper, "ONBATT") {
		r.OnBattery = true
	}
	if strings.Contains(upper, "LOWBATT") {
		r.LowBattery = true
	}
	if strings.Contains(upper, "REPLACEBATT") {
		r.ReplaceBattery = true
	}
	if strings.Contains(upper, "OVERLOAD") {
		r.Overload = true
	}
	if strings.Contains(upper, "SHUTTING DOWN") {
		r.FSD = true
	}

	switch {
	case r.FSD:
		r.Status = "SHUTTING_DOWN"
		r.Message = fmt.Sprintf("UPS shutdown signaled by apcupsd (%s).", r.UPSName)
	case strings.Contains(upper, "COMMLOST") || strings.TrimSpace(upper) == "":
		r.Status = "COMMS_LOST"
		r.Message = fmt.Sprintf("apcupsd reported communication loss with UPS (%s).", r.UPSName)
	case r.OnBattery && r.LowBattery:
		r.Status = "LOW_BATTERY"
		r.Message = fmt.Sprintf("UPS on battery with LOW BATTERY warning (%s).", r.UPSName)
	case r.OnBattery:
		r.Status = "ON_BATTERY"
		r.Message = fmt.Sprintf("UPS running on battery power (%s).", r.UPSName)
	case strings.Contains(upper, "ONLINE"):
		r.Status = "ONLINE"
		r.Message = "UPS is online (AC utility power)."
	default:
		r.Status = "ONLINE"
		r.Message = fmt.Sprintf("UPS reporting status: %s.", r.RawStatus)
	}
	return r, nil
}

// ParsePmsetOutput parses `pmset -g batt` output on macOS (internal battery or USB-HID UPS),
// matching parse_pmset_batt / build_macos_ups_json in oscar-macos-vm.sh:749-885.
func ParsePmsetOutput(output string) (ProbeReading, error) {
	if !strings.Contains(output, "InternalBattery") && !strings.Contains(output, "UPS") {
		return ProbeReading{}, errors.New("no internal battery or USB-HID UPS reported by pmset")
	}
	source := "unknown"
	lines := strings.Split(strings.ReplaceAll(output, "\r\n", "\n"), "\n")
	if len(lines) > 0 {
		hdr := lines[0]
		switch {
		case strings.Contains(hdr, "AC Power"):
			source = "ac"
		case strings.Contains(hdr, "Battery Power") || strings.Contains(hdr, "UPS Power"):
			source = "battery"
		}
	}

	var battLine string
	for i, ln := range lines {
		if i == 0 && strings.Contains(ln, "Now drawing from") {
			continue
		}
		if strings.Contains(ln, "InternalBattery") || strings.Contains(ln, "UPS") {
			battLine = ln
			break
		}
	}
	if battLine == "" {
		return ProbeReading{}, errors.New("no internal battery or USB-HID UPS reported by pmset")
	}

	kind := "internal-battery"
	model := "Apple Built-In Battery UPS"
	if strings.Contains(battLine, "UPS") {
		kind = "ups"
		model = "macOS USB HID UPS"
	}

	upsName := strings.TrimSpace(battLine)
	upsName = strings.TrimPrefix(upsName, "-")
	if idx := strings.Index(upsName, "("); idx >= 0 {
		upsName = upsName[:idx]
	}
	if idx := strings.Index(upsName, "\t"); idx >= 0 {
		upsName = upsName[:idx]
	}
	upsName = strings.TrimSpace(upsName)
	if upsName == "" {
		upsName = "macos-power"
	}

	stateRaw := ""
	switch {
	case strings.Contains(battLine, "discharging"):
		stateRaw = "discharging"
	case strings.Contains(battLine, "charging"):
		stateRaw = "charging"
	case strings.Contains(battLine, "charged"):
		stateRaw = "charged"
	case strings.Contains(battLine, "finishing charge"):
		stateRaw = "finishing-charge"
	case strings.Contains(battLine, "AC attached"):
		stateRaw = "ac-attached"
	}

	onBattery := source == "battery" || stateRaw == "discharging"
	rawStatus := source + ":" + stateRaw
	if source == "unknown" && stateRaw == "" {
		rawStatus = strings.TrimSpace(output)
	}

	r := ProbeReading{
		Driver:    "pmset",
		UPSName:   upsName,
		Model:     model,
		RawStatus: rawStatus,
		OnBattery: onBattery,
		Status:    "ONLINE",
		Message:   "UPS is online (AC utility power).",
	}
	if onBattery {
		r.Status = "ON_BATTERY"
		r.Message = "macOS power running on battery/UPS."
	}
	if m := pmsetPctRe.FindStringSubmatch(battLine); len(m) == 2 {
		if f, err := strconv.ParseFloat(m[1], 64); err == nil {
			r.BatteryPct = &f
		}
	}
	// Match oscar-macos-vm.sh:787 — on AC Power when charged, `0:00 remaining` means
	// 0:00 until full charge, NOT 0 seconds of battery runtime! Only report 0:00 when
	// actively on battery/discharging, or when remaining > 0.
	if m := pmsetRemainRe.FindStringSubmatch(battLine); len(m) == 3 {
		hh, err1 := strconv.Atoi(m[1])
		mm, err2 := strconv.Atoi(m[2])
		if err1 == nil && err2 == nil {
			sec := hh*3600 + mm*60
			if sec > 0 || onBattery {
				r.RuntimeSeconds = &sec
			}
		}
	}
	_ = kind
	return r, nil
}

// ProbeSysfsDir reads Linux /sys/class/power_supply telemetry with exact parity to
// probe_sysfs in oscar-ups.sh:502-601 (cross-OS testable with temp sysfs fixtures).
func ProbeSysfsDir(sysfsRoot, target string) (ProbeReading, error) {
	fi, err := os.Stat(sysfsRoot)
	if err != nil || !fi.IsDir() {
		return ProbeReading{}, fmt.Errorf("sysfs power_supply root unavailable: %s", sysfsRoot)
	}
	cleanRoot := filepath.Clean(sysfsRoot)
	var supplyDir string

	if target != "" {
		if filepath.IsAbs(target) {
			cleanTgt := filepath.Clean(target)
			if !strings.HasPrefix(cleanTgt, cleanRoot+string(filepath.Separator)) {
				return ProbeReading{}, fmt.Errorf("sysfs target escapes root: %s", target)
			}
			supplyDir = cleanTgt
		} else {
			if strings.Contains(target, "..") || strings.ContainsAny(target, `/\`) {
				return ProbeReading{}, fmt.Errorf("invalid sysfs target: %s", target)
			}
			supplyDir = filepath.Join(cleanRoot, target)
		}
		if sfi, err := os.Stat(supplyDir); err != nil || !sfi.IsDir() {
			return ProbeReading{}, fmt.Errorf("sysfs target not found: %s", supplyDir)
		}
	} else {
		entries, err := os.ReadDir(cleanRoot)
		if err != nil {
			return ProbeReading{}, err
		}
		// Prefer explicit type=UPS first, then hid-* USB HID UPS devices.
		for _, e := range entries {
			cand := filepath.Join(cleanRoot, e.Name())
			if sfi, err := os.Stat(cand); err != nil || !sfi.IsDir() {
				continue
			}
			if readTrimmedFile(filepath.Join(cand, "type")) == "UPS" {
				supplyDir = cand
				break
			}
		}
		if supplyDir == "" {
			for _, e := range entries {
				if !strings.HasPrefix(e.Name(), "hid-") {
					continue
				}
				cand := filepath.Join(cleanRoot, e.Name())
				if sfi, err := os.Stat(cand); err != nil || !sfi.IsDir() {
					continue
				}
				sType := readTrimmedFile(filepath.Join(cand, "type"))
				sScope := readTrimmedFile(filepath.Join(cand, "scope"))
				sPresent := readTrimmedFile(filepath.Join(cand, "present"))
				if sPresent == "" {
					sPresent = "1"
				}
				if (sType == "Battery" || sType == "UPS") && sScope != "Device" && sPresent == "1" {
					supplyDir = cand
					break
				}
			}
		}
		if supplyDir == "" {
			return ProbeReading{}, errors.New("no sysfs UPS or USB-HID battery device found")
		}
	}

	name := filepath.Base(supplyDir)
	sStatus := readTrimmedFile(filepath.Join(supplyDir, "status"))
	sCap := readTrimmedFile(filepath.Join(supplyDir, "capacity"))
	sTTE := readTrimmedFile(filepath.Join(supplyDir, "time_to_empty_now"))
	if sTTE == "" {
		sTTE = readTrimmedFile(filepath.Join(supplyDir, "time_to_empty_avg"))
	}
	sMfr := readTrimmedFile(filepath.Join(supplyDir, "manufacturer"))
	sMdl := readTrimmedFile(filepath.Join(supplyDir, "model_name"))
	sCapLevel := readTrimmedFile(filepath.Join(supplyDir, "capacity_level"))
	sInUV := readTrimmedFile(filepath.Join(supplyDir, "input_voltage_now"))
	sHealth := readTrimmedFile(filepath.Join(supplyDir, "health"))

	rawStatus := sStatus
	if rawStatus == "" {
		rawStatus = "Unknown"
	}
	r := ProbeReading{
		Driver:    "sysfs",
		UPSName:   name,
		Model:     combineMfrModel(sMfr, sMdl),
		RawStatus: rawStatus,
	}
	if f, err := strconv.ParseFloat(sCap, 64); err == nil && f >= 0 {
		val := round2(f)
		r.BatteryPct = &val
	}
	if sec, err := strconv.Atoi(sTTE); err == nil && sec >= 0 {
		r.RuntimeSeconds = &sec
	}
	if uv, err := strconv.ParseFloat(sInUV, 64); err == nil && uv >= 0 {
		v := round1(uv / 1000000.0)
		r.InputVoltage = &v
	}
	switch sHealth {
	case "Dead", "Replace", "Safety timer expire":
		r.ReplaceBattery = true
	}
	if sCapLevel == "Critical" {
		r.LowBattery = true
	}

	switch sStatus {
	case "Discharging":
		r.OnBattery = true
		if r.LowBattery {
			r.Status = "LOW_BATTERY"
			r.Message = fmt.Sprintf("USB HID UPS is on battery with critical charge (%s).", name)
		} else {
			r.Status = "ON_BATTERY"
			r.Message = fmt.Sprintf("USB HID UPS is running on battery power (%s).", name)
		}
	case "Charging", "Full", "Not charging":
		r.Status = "ONLINE"
		r.Message = "UPS is online (AC utility power)."
	case "":
		r.Status = "COMMS_LOST"
		r.Message = fmt.Sprintf("USB HID UPS sysfs status unreadable (%s).", name)
	default:
		r.Status = "ONLINE"
		r.Message = fmt.Sprintf("UPS reporting status: %s.", sStatus)
	}
	return r, nil
}

// ParseWin32SystemPowerStatus decodes Win32 SYSTEM_POWER_STATUS fields returned by
// kernel32.dll GetSystemPowerStatus into a ProbeReading.
// Only Win32 BATTERY_FLAG_CRITICAL (0x04, <5%) sets hardware LowBattery=true,
// matching Linux sysfs CapacityLevel=="Critical". Win32 BATTERY_FLAG_LOW (0x02)
// is hardcoded to <33% by Windows and must NOT force premature shutdown ahead of
// EvaluatePolicy's configurable MinBatteryPct (default 20%, valid 5..95%).
func ParseWin32SystemPowerStatus(target string, acLineStatus, batteryFlag, batteryLifePercent byte, batteryLifeTime uint32) (ProbeReading, error) {
	// BatteryFlag 128 = no system battery, 255 = unknown status
	if (batteryFlag&128) != 0 || batteryFlag == 255 {
		return ProbeReading{}, errors.New("no Windows system battery or USB-HID UPS present")
	}
	name := target
	if name == "" {
		name = "Win32_Battery"
	}
	r := ProbeReading{
		Driver:    "win32",
		UPSName:   name,
		Model:     "Windows HID UPS",
		RawStatus: fmt.Sprintf("ACLineStatus=%d BatteryFlag=%d", acLineStatus, batteryFlag),
		Status:    "ONLINE",
		Message:   "UPS is online (AC utility power).",
	}
	if batteryLifePercent <= 100 {
		pct := float64(batteryLifePercent)
		r.BatteryPct = &pct
	}
	if batteryLifeTime != 0xFFFFFFFF && batteryLifeTime < 1000000*60 {
		sec := int(batteryLifeTime)
		r.RuntimeSeconds = &sec
	}
	if acLineStatus == 0 {
		r.OnBattery = true
		r.Status = "ON_BATTERY"
		r.Message = "Windows HID UPS running on battery power (Windows HID UPS)."
	}
	// Only BATTERY_FLAG_CRITICAL (0x04, <5%) triggers immediate hardware LowBattery;
	// BATTERY_FLAG_LOW (0x02, <33%) is left to EvaluatePolicy MinBatteryPct/MinRuntimeSeconds.
	if (batteryFlag & 0x04) != 0 {
		r.LowBattery = true
		if r.OnBattery {
			r.Status = "LOW_BATTERY"
			r.Message = "Windows HID UPS on battery with critical charge (Windows HID UPS)."
		}
	}
	return r, nil
}

func readTrimmedFile(path string) string {
	raw, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(strings.ReplaceAll(strings.ReplaceAll(string(raw), "\r", ""), "\n", ""))
}

// EvaluatePolicy evaluates first-crossing-poll threshold logic with exact parity to
// oscar-ups.sh:749-786 and oscar-ups.ps1:716-738 (zero debounce added).
func EvaluatePolicy(reading ProbeReading, cfg Config, nowISO string) (snap StatusSnapshot, thresholdReason string, shouldShutdown bool) {
	minPct := cfg.MinBatteryPct
	minRt := cfg.MinRuntimeSeconds
	snap = StatusSnapshot{
		SchemaVersion:         1,
		Configured:            true,
		Driver:                strPtrOrNil(reading.Driver),
		UPSName:               strPtrOrNil(reading.UPSName),
		Model:                 strPtrOrNil(reading.Model),
		Status:                reading.Status,
		RawStatus:             strPtrOrNil(reading.RawStatus),
		OnBattery:             reading.OnBattery,
		LowBattery:            reading.LowBattery,
		ReplaceBattery:        reading.ReplaceBattery,
		Overload:              reading.Overload,
		BatteryChargePct:      reading.BatteryPct,
		BatteryRuntimeSeconds: reading.RuntimeSeconds,
		LoadPct:               reading.LoadPct,
		InputVoltage:          reading.InputVoltage,
		ShutdownPolicy: ShutdownPolicy{
			AutoShutdownEnabled: cfg.AutoShutdown,
			MinBatteryPct:       &minPct,
			MinRuntimeSeconds:   &minRt,
			PowerOffHost:        cfg.PowerOffHost,
		},
		UpdatedAt: nowISO,
		Message:   reading.Message,
	}

	if reading.FSD || snap.Status == "SHUTTING_DOWN" {
		thresholdReason = "UPS signaled forced shutdown (FSD)"
	} else if snap.OnBattery {
		if snap.LowBattery {
			thresholdReason = "UPS reported low battery"
		} else if snap.BatteryChargePct != nil && *snap.BatteryChargePct <= float64(cfg.MinBatteryPct) {
			snap.LowBattery = true
			snap.Status = "LOW_BATTERY"
			thresholdReason = fmt.Sprintf("battery charge %g%% <= threshold %d%%", *snap.BatteryChargePct, cfg.MinBatteryPct)
		} else if snap.BatteryRuntimeSeconds != nil && *snap.BatteryRuntimeSeconds <= cfg.MinRuntimeSeconds {
			snap.LowBattery = true
			snap.Status = "LOW_BATTERY"
			thresholdReason = fmt.Sprintf("estimated runtime %ds <= threshold %ds", *snap.BatteryRuntimeSeconds, cfg.MinRuntimeSeconds)
		}
	}

	if thresholdReason != "" && cfg.AutoShutdown {
		shouldShutdown = true
		if snap.Status != "SHUTTING_DOWN" {
			snap.Message = fmt.Sprintf("UPS threshold reached (%s).", thresholdReason)
		}
	}
	if snap.Status == "SHUTTING_DOWN" {
		snap.ShutdownInProgress = true
	}
	return snap, thresholdReason, shouldShutdown
}
