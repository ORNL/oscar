//go:build linux

package ups

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func probePlatformUPS(ctx context.Context, cfg Config) (ProbeReading, error) {
	order := []string{cfg.Driver}
	if cfg.Driver == "" || cfg.Driver == "auto" {
		order = []string{"nut", "apcupsd", "sysfs"}
	}
	var lastErr error
	for _, drv := range order {
		switch drv {
		case "nut":
			if r, err := probeNUT(ctx, cfg.Target); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "apcupsd":
			if r, err := probeAPCUPSD(ctx); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "sysfs":
			if r, err := probeSysfsBattery(); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no UPS driver detected (checked nut, apcupsd, sysfs)")
	}
	return ProbeReading{}, lastErr
}

func probeNUT(ctx context.Context, target string) (ProbeReading, error) {
	if _, err := exec.LookPath("upsc"); err != nil {
		return ProbeReading{}, err
	}
	if target == "" {
		target = "ups@localhost"
	}
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(cctx, "upsc", target).Output()
	if err != nil {
		return ProbeReading{}, err
	}
	kv := map[string]string{}
	for _, ln := range strings.Split(string(out), "\n") {
		if k, v, ok := strings.Cut(ln, ":"); ok {
			kv[strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
	}
	raw := kv["ups.status"]
	r := ProbeReading{
		Driver:    "nut",
		UPSName:   target,
		Model:     kv["ups.model"],
		RawStatus: raw,
		Status:    "ONLINE",
		Message:   "UPS telemetry active via NUT.",
	}
	tokens := strings.Fields(raw)
	for _, tok := range tokens {
		switch tok {
		case "OB":
			r.OnBattery = true
			r.Status = "ON_BATTERY"
		case "LB":
			r.LowBattery = true
			r.Status = "LOW_BATTERY"
		case "FSD":
			r.Status = "SHUTTING_DOWN"
		case "RB":
			r.ReplaceBattery = true
		case "OVER":
			r.Overload = true
		}
	}
	if v, err := strconv.ParseFloat(kv["battery.charge"], 64); err == nil {
		r.BatteryPct = &v
	}
	if v, err := strconv.Atoi(kv["battery.runtime"]); err == nil {
		r.RuntimeSeconds = &v
	}
	if v, err := strconv.ParseFloat(kv["ups.load"], 64); err == nil {
		r.LoadPct = &v
	}
	if v, err := strconv.ParseFloat(kv["input.voltage"], 64); err == nil {
		r.InputVoltage = &v
	}
	return r, nil
}

func probeAPCUPSD(ctx context.Context) (ProbeReading, error) {
	if _, err := exec.LookPath("apcaccess"); err != nil {
		return ProbeReading{}, err
	}
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(cctx, "apcaccess", "status").Output()
	if err != nil {
		return ProbeReading{}, err
	}
	kv := map[string]string{}
	for _, ln := range strings.Split(string(out), "\n") {
		if k, v, ok := strings.Cut(ln, ":"); ok {
			kv[strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
	}
	raw := kv["STATUS"]
	r := ProbeReading{
		Driver:    "apcupsd",
		UPSName:   kv["UPSNAME"],
		Model:     kv["MODEL"],
		RawStatus: raw,
		Status:    "ONLINE",
		Message:   "UPS telemetry active via apcupsd.",
	}
	if strings.Contains(raw, "ONBATT") {
		r.OnBattery = true
		r.Status = "ON_BATTERY"
	}
	if strings.Contains(raw, "LOWBATT") {
		r.LowBattery = true
		r.Status = "LOW_BATTERY"
	}
	if flds := strings.Fields(kv["BCHARGE"]); len(flds) > 0 {
		if v, err := strconv.ParseFloat(flds[0], 64); err == nil {
			r.BatteryPct = &v
		}
	}
	if flds := strings.Fields(kv["TIMELEFT"]); len(flds) > 0 {
		if v, err := strconv.ParseFloat(flds[0], 64); err == nil {
			sec := int(v * 60)
			r.RuntimeSeconds = &sec
		}
	}
	return r, nil
}

func probeSysfsBattery() (ProbeReading, error) {
	entries, err := os.ReadDir("/sys/class/power_supply")
	if err != nil {
		return ProbeReading{}, err
	}
	for _, e := range entries {
		base := filepath.Join("/sys/class/power_supply", e.Name())
		typ, err := os.ReadFile(filepath.Join(base, "type"))
		if err != nil || strings.TrimSpace(string(typ)) != "Battery" {
			continue
		}
		capRaw, err := os.ReadFile(filepath.Join(base, "capacity"))
		if err != nil {
			continue
		}
		pct, err := strconv.ParseFloat(strings.TrimSpace(string(capRaw)), 64)
		if err != nil {
			continue
		}
		stRaw, _ := os.ReadFile(filepath.Join(base, "status"))
		st := strings.TrimSpace(string(stRaw))
		modelRaw, _ := os.ReadFile(filepath.Join(base, "model_name"))
		r := ProbeReading{
			Driver:     "sysfs",
			UPSName:    e.Name(),
			Model:      strings.TrimSpace(string(modelRaw)),
			RawStatus:  st,
			Status:     "ONLINE",
			BatteryPct: &pct,
			Message:    "Linux power_supply battery telemetry active.",
		}
		if strings.EqualFold(st, "Discharging") {
			r.OnBattery = true
			r.Status = "ON_BATTERY"
		}
		return r, nil
	}
	return ProbeReading{}, errors.New("no sysfs Battery device found")
}
