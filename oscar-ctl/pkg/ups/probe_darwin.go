//go:build darwin

package ups

import (
	"context"
	"errors"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var pmsetPctRe = regexp.MustCompile(`(\d+)%`)

func probePlatformUPS(ctx context.Context, _ Config) (ProbeReading, error) {
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(cctx, "pmset", "-g", "batt").Output()
	if err != nil {
		return ProbeReading{}, err
	}
	txt := string(out)
	if !strings.Contains(txt, "InternalBattery") && !strings.Contains(txt, "UPS") {
		return ProbeReading{}, errors.New("no internal battery or USB-HID UPS reported by pmset")
	}
	r := ProbeReading{
		Driver:    "pmset",
		UPSName:   "macos-power",
		Model:     "macOS Power / USB-HID UPS",
		RawStatus: strings.TrimSpace(txt),
		Status:    "ONLINE",
		Message:   "macOS pmset power telemetry active.",
	}
	if strings.Contains(txt, "Battery Power") || strings.Contains(txt, "UPS Power") {
		r.OnBattery = true
		r.Status = "ON_BATTERY"
	}
	if m := pmsetPctRe.FindStringSubmatch(txt); len(m) == 2 {
		if v, err := strconv.ParseFloat(m[1], 64); err == nil {
			r.BatteryPct = &v
		}
	}
	return r, nil
}
