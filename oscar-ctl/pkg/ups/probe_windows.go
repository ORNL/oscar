//go:build windows

package ups

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

var (
	modKernel32UPS           = syscall.NewLazyDLL("kernel32.dll")
	procGetSystemPowerStatus = modKernel32UPS.NewProc("GetSystemPowerStatus")
)

type systemPowerStatus struct {
	ACLineStatus        byte
	BatteryFlag         byte
	BatteryLifePercent  byte
	SystemStatusFlag    byte
	BatteryLifeTime     uint32
	BatteryFullLifeTime uint32
}

func probePlatformUPS(ctx context.Context, cfg Config) (ProbeReading, error) {
	var order []string
	switch cfg.Driver {
	case "win32":
		order = []string{"win32"}
	case "nut":
		order = []string{"nut"}
	case "apcupsd":
		order = []string{"apcupsd"}
	default:
		// Exact target-hint ordering from oscar-ups.ps1:691-705
		if strings.Contains(cfg.Target, "@") {
			order = []string{"nut", "win32", "apcupsd"}
		} else if strings.Contains(cfg.Target, ":") {
			order = []string{"apcupsd", "win32", "nut"}
		} else {
			order = []string{"win32", "nut", "apcupsd"}
		}
	}

	var lastErr error
	for i, drv := range order {
		tgt := cfg.Target
		if i > 0 && cfg.Driver == "auto" {
			tgt = ""
		}
		switch drv {
		case "nut":
			if r, err := probeWindowsNUT(ctx, tgt); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "apcupsd":
			if r, err := probeWindowsApcupsd(ctx, tgt); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "win32":
			if r, err := probeWin32NativePower(tgt); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no Windows HID UPS, NUT, or apcupsd telemetry detected")
	}
	return ProbeReading{}, lastErr
}

func findExternalWindowsExe(name string, fallbacks []string) string {
	if p, err := exec.LookPath(name); err == nil {
		return p
	}
	for _, p := range fallbacks {
		if fi, err := os.Stat(p); err == nil && !fi.IsDir() {
			return p
		}
	}
	return ""
}

func probeWindowsNUT(ctx context.Context, target string) (ProbeReading, error) {
	bin := findExternalWindowsExe("upsc.exe", []string{
		`C:\Program Files (x86)\NUT\bin\upsc.exe`,
		`C:\Program Files\NUT\bin\upsc.exe`,
	})
	if bin == "" {
		return ProbeReading{}, errors.New("upsc.exe not found")
	}
	if target == "" {
		lctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		cmd := exec.CommandContext(lctx, bin, "-l")
		cmd.Stdin = nil
		out, err := cmd.Output()
		cancel()
		if err == nil {
			for _, ln := range strings.Split(string(out), "\n") {
				if flds := strings.Fields(ln); len(flds) > 0 {
					target = flds[0] + "@localhost"
					break
				}
			}
		}
		if target == "" {
			target = "ups@localhost"
		}
	}
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, bin, target)
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		return ProbeReading{}, err
	}
	return ParseNUTOutput(target, string(out))
}

func probeWindowsApcupsd(ctx context.Context, target string) (ProbeReading, error) {
	bin := findExternalWindowsExe("apcaccess.exe", []string{
		`C:\apcupsd\bin\apcaccess.exe`,
		`C:\Program Files\apcupsd\bin\apcaccess.exe`,
		`C:\Program Files (x86)\apcupsd\bin\apcaccess.exe`,
	})
	if bin == "" {
		return ProbeReading{}, errors.New("apcaccess.exe not found")
	}
	if target == "" {
		target = "127.0.0.1:3551"
	}
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, bin, "status", target)
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		return ProbeReading{}, err
	}
	return ParseApcupsdOutput(target, string(out))
}

// probeWin32NativePower queries Windows USB-HID UPS / battery state directly via
// kernel32.dll GetSystemPowerStatus (pure Win32 syscall, zero powershell.exe spawn).
func probeWin32NativePower(target string) (ProbeReading, error) {
	var st systemPowerStatus
	r1, _, err := procGetSystemPowerStatus.Call(uintptr(unsafe.Pointer(&st)))
	if r1 == 0 {
		return ProbeReading{}, fmt.Errorf("GetSystemPowerStatus failed: %w", err)
	}
	// BatteryFlag 128 = no system battery, 255 = unknown status
	if (st.BatteryFlag&128) != 0 || st.BatteryFlag == 255 {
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
		RawStatus: fmt.Sprintf("ACLineStatus=%d BatteryFlag=%d", st.ACLineStatus, st.BatteryFlag),
		Status:    "ONLINE",
		Message:   "UPS is online (AC utility power).",
	}
	if st.BatteryLifePercent <= 100 {
		pct := float64(st.BatteryLifePercent)
		r.BatteryPct = &pct
	}
	if st.BatteryLifeTime != 0xFFFFFFFF && st.BatteryLifeTime < 1000000*60 {
		sec := int(st.BatteryLifeTime)
		r.RuntimeSeconds = &sec
	}
	if st.ACLineStatus == 0 {
		r.OnBattery = true
		r.Status = "ON_BATTERY"
		r.Message = "Windows HID UPS running on battery power (Windows HID UPS)."
	}
	// BatteryFlag bit 0x02 = Low (<33%), bit 0x04 = Critical (<5%)
	if (st.BatteryFlag&0x04) != 0 || (r.OnBattery && (st.BatteryFlag&0x02) != 0) {
		r.LowBattery = true
		if r.OnBattery {
			r.Status = "LOW_BATTERY"
			r.Message = "Windows HID UPS on battery with low charge (Windows HID UPS)."
		}
	}
	return r, nil
}
