//go:build linux

package ups

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"strings"
	"time"
)

func probePlatformUPS(ctx context.Context, cfg Config) (ProbeReading, error) {
	sysfsRoot := strings.TrimSpace(os.Getenv("OSCAR_UPS_SYSFS_ROOT"))
	if sysfsRoot == "" {
		sysfsRoot = "/sys/class/power_supply"
	}
	order := []string{cfg.Driver}
	if cfg.Driver == "" || cfg.Driver == "auto" {
		order = []string{"nut", "apcupsd", "sysfs"}
	}
	var lastErr error
	for _, drv := range order {
		switch drv {
		case "nut":
			if r, err := probeNUTExec(ctx, "upsc", cfg.Target); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "apcupsd":
			if r, err := probeApcupsdExec(ctx, "apcaccess", cfg.Target); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "sysfs":
			if r, err := ProbeSysfsDir(sysfsRoot, cfg.Target); err == nil {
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

func probeNUTExec(ctx context.Context, bin, target string) (ProbeReading, error) {
	if _, err := exec.LookPath(bin); err != nil {
		return ProbeReading{}, err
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

func probeApcupsdExec(ctx context.Context, bin, target string) (ProbeReading, error) {
	if _, err := exec.LookPath(bin); err != nil {
		return ProbeReading{}, err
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
