//go:build windows

package ups

import (
	"context"
	"encoding/json"
	"errors"
	"os/exec"
	"time"
)

func probePlatformUPS(ctx context.Context, _ Config) (ProbeReading, error) {
	cctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	ps := `Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1 Name,BatteryStatus,EstimatedChargeRemaining,EstimatedRunTime | ConvertTo-Json -Compress`
	out, err := exec.CommandContext(cctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps).Output()
	if err != nil || len(out) == 0 {
		return ProbeReading{}, errors.New("no Win32_Battery or USB-HID UPS detected")
	}
	var b struct {
		Name                     string `json:"Name"`
		BatteryStatus            int    `json:"BatteryStatus"`
		EstimatedChargeRemaining int    `json:"EstimatedChargeRemaining"`
		EstimatedRunTime         int    `json:"EstimatedRunTime"`
	}
	if err := json.Unmarshal(out, &b); err != nil || b.Name == "" {
		return ProbeReading{}, errors.New("Win32_Battery returned no active UPS")
	}
	pct := float64(b.EstimatedChargeRemaining)
	r := ProbeReading{
		Driver:     "win32",
		UPSName:    b.Name,
		Model:      b.Name,
		Status:     "ONLINE",
		BatteryPct: &pct,
		Message:    "Windows Win32_Battery / HID UPS telemetry active.",
	}
	if b.BatteryStatus == 1 {
		r.OnBattery = true
		r.Status = "ON_BATTERY"
	}
	if b.EstimatedRunTime > 0 && b.EstimatedRunTime < 71582788 {
		sec := b.EstimatedRunTime * 60
		r.RuntimeSeconds = &sec
	}
	return r, nil
}
