//go:build darwin

package ups

import (
	"context"
	"errors"
	"os/exec"
	"time"
)

func probePlatformUPS(ctx context.Context, cfg Config) (ProbeReading, error) {
	order := []string{cfg.Driver}
	if cfg.Driver == "" || cfg.Driver == "auto" {
		order = []string{"pmset", "nut", "apcupsd"}
	}
	var lastErr error
	for _, drv := range order {
		switch drv {
		case "pmset":
			if r, err := probePmset(ctx); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "nut":
			if r, err := probeDarwinNUT(ctx, cfg.Target); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		case "apcupsd":
			if r, err := probeDarwinApcupsd(ctx, cfg.Target); err == nil {
				return r, nil
			} else {
				lastErr = err
			}
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no UPS driver detected (checked pmset, nut, apcupsd)")
	}
	return ProbeReading{}, lastErr
}

func probePmset(ctx context.Context) (ProbeReading, error) {
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, "pmset", "-g", "batt")
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		return ProbeReading{}, err
	}
	return ParsePmsetOutput(string(out))
}

func probeDarwinNUT(ctx context.Context, target string) (ProbeReading, error) {
	if _, err := exec.LookPath("upsc"); err != nil {
		return ProbeReading{}, err
	}
	if target == "" {
		target = "ups@localhost"
	}
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, "upsc", target)
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		return ProbeReading{}, err
	}
	return ParseNUTOutput(target, string(out))
}

func probeDarwinApcupsd(ctx context.Context, target string) (ProbeReading, error) {
	if _, err := exec.LookPath("apcaccess"); err != nil {
		return ProbeReading{}, err
	}
	if target == "" {
		target = "127.0.0.1:3551"
	}
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(cctx, "apcaccess", "status", target)
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		return ProbeReading{}, err
	}
	return ParseApcupsdOutput(target, string(out))
}
