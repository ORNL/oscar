package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/hosthealth"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	"github.com/ORNL/oscar/oscar-ctl/pkg/ups"
)

func cmdHostHealth(args []string, stdout, stderr io.Writer) error {
	sub := "status"
	rest := args
	if len(args) > 0 {
		first := strings.ToLower(strings.TrimSpace(args[0]))
		if !strings.HasPrefix(first, "-") || first == "--help" || first == "-h" {
			sub = first
			rest = args[1:]
		}
	}

	switch sub {
	case "help", "-h", "--help":
		fmt.Fprintln(stdout, `Usage: oscar-ctl host-health <subcommand> [options]

Subcommands:
  status    [--dir DIR] [--json]            Show latest host health telemetry snapshot
  snapshot  [--dir DIR] [--json] [--quiet]  Collect and publish a host health snapshot

To install or remove the host health timer/task, run:
  sudo ./oscar.sh host-health <install|uninstall|remove>   (Linux/macOS)
  .\oscar.bat host-health <install|uninstall|remove>       (Windows)`)
		return nil
	case "install", "install-agent", "uninstall", "remove", "remove-agent":
		return fmt.Errorf("use 'sudo ./oscar.sh host-health %s' (Linux/macOS) or '.\\oscar.bat host-health %s' (Windows) to run host-health %s", sub, sub, sub)
	case "snapshot":
		fs := flag.NewFlagSet("host-health snapshot", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		asJSON := fs.Bool("json", false, "output JSON")
		quiet := fs.Bool("quiet", false, "suppress human summary output")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl host-health snapshot [--dir DIR] [--json] [--quiet]")
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown snapshot argument: %s", fs.Arg(0))
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		col := hosthealth.NewCollector(relDir)
		snap, err := col.CollectAndPublish(context.Background())
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, snap)
		}
		if !*quiet {
			osDisp := "unknown"
			if snap.OSFamily != nil && *snap.OSFamily != "" {
				osDisp = *snap.OSFamily
			}
			diskDisp := "n/a"
			if snap.DiskUsedPct != nil {
				diskDisp = fmt.Sprintf("%g%%", *snap.DiskUsedPct)
			}
			fmt.Fprintf(stdout, "Host health snapshot written to %s (os=%s, diskUsed=%s, ntpSynced=%t)\n",
				col.StatusPath(), osDisp, diskDisp, snap.NTPSynced)
			if snap.USBBackupTimerWarning != nil && *snap.USBBackupTimerWarning != "" {
				fmt.Fprintf(stderr, "WARNING: %s\n", *snap.USBBackupTimerWarning)
			}
		}
		return nil

	case "status":
		fs := flag.NewFlagSet("host-health status", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl host-health status [--dir DIR] [--json]")
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown status argument: %s", fs.Arg(0))
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		col := hosthealth.NewCollector(relDir)
		if err := col.AssertPathsSafe(); err != nil {
			return err
		}
		snap, ok := col.ReadStatus()
		if !ok {
			if *asJSON {
				return writeJSON(stdout, map[string]any{
					"schemaVersion": 1,
					"available":     false,
					"statusFile":    col.StatusPath(),
				})
			}
			fmt.Fprintf(stdout, "Host health telemetry: no snapshot found at %s (run 'sudo bash ./oscar.sh host-health snapshot' on Linux or '.\\oscar.bat host-health snapshot' on Windows).\n", col.StatusPath())
			return nil
		}
		if *asJSON {
			return writeJSON(stdout, snap)
		}
		fmt.Fprint(stdout, hosthealth.FormatHumanStatus(snap, col.StatusPath()))
		return nil

	default:
		return fmt.Errorf("unknown host-health subcommand %q (expected snapshot or status)", sub)
	}
}

func cmdUPS(args []string, stdout, stderr io.Writer) error {
	sub := "status"
	rest := args
	if len(args) > 0 {
		first := strings.ToLower(strings.TrimSpace(args[0]))
		if !strings.HasPrefix(first, "-") || first == "--help" || first == "-h" {
			sub = first
			rest = args[1:]
		}
	}

	switch sub {
	case "help", "-h", "--help":
		fmt.Fprintln(stdout, `Usage: oscar-ctl ups <subcommand> [options]

Subcommands:
  status       [--dir DIR] [--json]                        Show current UPS status and configuration
  configure    [--dir DIR] [--driver DRV] [--disable] ...  Configure UPS driver and shutdown thresholds
  poll         [--dir DIR] [--dry-run] [--json]            Poll UPS state and evaluate shutdown thresholds
  simulate     --state STATE [--dir DIR] [--json] ...      Publish a simulated UPS state (no shutdown)
  shutdown     [--dir DIR] [--dry-run] [--no-host-poweroff] Run controlled OSCAR shutdown plan
  agent-watch  [--dir DIR] [--interval SECONDS]            Run continuous UPS polling loop

To install or remove the host UPS timer/task, run:
  sudo ./oscar.sh ups <install-agent|remove-agent>   (Linux/macOS)
  .\oscar.bat ups <install-agent|remove-agent>       (Windows)`)
		return nil
	case "install-agent", "remove-agent":
		return fmt.Errorf("use 'sudo ./oscar.sh ups %s' (Linux/macOS) or '.\\oscar.bat ups %s' (Windows) to run ups %s", sub, sub, sub)

	case "agent-watch":
		fs := flag.NewFlagSet("ups agent-watch", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		intervalSec := fs.Int("interval", 10, "polling interval in seconds (1..300)")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl ups agent-watch [--dir DIR] [--interval SECONDS]")
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown ups agent-watch argument: %s", fs.Arg(0))
		}
		if *intervalSec < 1 || *intervalSec > 300 {
			return fmt.Errorf("--interval must be an integer between 1 and 300 (got %d)", *intervalSec)
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := ups.NewManager(relDir, r)
		sigCtx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer stop()
		return mgr.AgentWatch(sigCtx, time.Duration(*intervalSec)*time.Second)

	case "status":
		fs := flag.NewFlagSet("ups status", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl ups status [--dir DIR] [--json]")
				return nil
			}
			return err
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		mgr := ups.NewManager(relDir, nil)
		raw, exists, err := mgr.ReadStatusRaw()
		if err != nil {
			return err
		}
		if *asJSON {
			if exists {
				_, err = stdout.Write(raw)
				return err
			}
			return writeJSON(stdout, map[string]any{
				"schemaVersion": 1,
				"configured":    false,
				"status":        "UNCONFIGURED",
				"message":       "UPS monitoring is not configured.",
			})
		}
		cfg, _, _ := mgr.LoadConfig()
		snap := mgr.ReadStatus()
		fmt.Fprint(stdout, ups.FormatHumanStatus(snap, cfg))
		return nil

	case "simulate":
		fs := flag.NewFlagSet("ups simulate", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		state := fs.String("state", "ONLINE", "simulated UPS state")
		battStr := fs.String("battery-pct", "", "battery charge percentage 0..100")
		rtStr := fs.String("runtime-seconds", "", "battery runtime seconds >= 0")
		loadStr := fs.String("load-pct", "", "load percentage 0..100")
		voltStr := fs.String("input-voltage", "", "input voltage >= 0")
		model := fs.String("model", "", "UPS model")
		upsName := fs.String("ups-name", "", "UPS name")
		driver := fs.String("driver", "", "driver label")
		replaceBatt := fs.Bool("replace-battery", false, "set replaceBattery flag")
		overload := fs.Bool("overload", false, "set overload flag")
		message := fs.String("message", "", "custom status message")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl ups simulate --state STATE [--dir DIR] [--battery-pct N] [--runtime-seconds N] [--load-pct N] [--input-voltage V] [--model STR] [--ups-name STR] [--driver STR] [--replace-battery] [--overload] [--message STR] [--json]")
				return nil
			}
			return err
		}
		opts := ups.SimulateOptions{
			State:          *state,
			Model:          *model,
			UPSName:        *upsName,
			Driver:         *driver,
			ReplaceBattery: *replaceBatt,
			Overload:       *overload,
			Message:        *message,
		}
		if *battStr != "" {
			v, err := strconv.ParseFloat(*battStr, 64)
			if err != nil {
				return fmt.Errorf("--battery-pct must be a number between 0 and 100")
			}
			opts.BatteryPct = &v
		}
		if *rtStr != "" {
			v, err := strconv.Atoi(*rtStr)
			if err != nil {
				return fmt.Errorf("--runtime-seconds must be a non-negative integer")
			}
			opts.RuntimeSeconds = &v
		}
		if *loadStr != "" {
			v, err := strconv.ParseFloat(*loadStr, 64)
			if err != nil {
				return fmt.Errorf("--load-pct must be a number between 0 and 100")
			}
			opts.LoadPct = &v
		}
		if *voltStr != "" {
			v, err := strconv.ParseFloat(*voltStr, 64)
			if err != nil {
				return fmt.Errorf("--input-voltage must be a non-negative number")
			}
			opts.InputVoltage = &v
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		mgr := ups.NewManager(relDir, nil)
		snap, err := mgr.Simulate(opts)
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, snap)
		}
		fmt.Fprintf(stdout, "Published simulated UPS state %s to %s (no shutdown triggered).\n", snap.Status, mgr.StatusPath())
		return nil

	case "poll":
		fs := flag.NewFlagSet("ups poll", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		dryRun := fs.Bool("dry-run", false, "evaluate thresholds without triggering shutdown")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl ups poll [--dir DIR] [--dry-run] [--json]")
				return nil
			}
			return err
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := ups.NewManager(relDir, r)
		res, err := mgr.Poll(context.Background(), *dryRun)
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, res.Snapshot)
		}
		if res.ShouldShutdown && *dryRun {
			fmt.Fprintf(stdout, "[DRY-RUN] UPS shutdown threshold breached (%s). Would execute controlled OSCAR shutdown (powerOffHost=%t).\n",
				res.ThresholdReason, res.Snapshot.ShutdownPolicy.PowerOffHost)
		}
		return nil

	case "configure":
		fs := flag.NewFlagSet("ups configure", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		disable := fs.Bool("disable", false, "disable UPS monitoring")
		driver := fs.String("driver", "", "driver (auto|nut|apcupsd|sysfs|win32|pmset)")
		target := fs.String("target", "", "UPS target")
		minPct := fs.Int("min-battery-pct", 0, "minimum battery charge percent (5..95)")
		minRt := fs.Int("min-runtime-seconds", 0, "minimum estimated runtime seconds (60..7200)")
		autoSdStr := fs.String("auto-shutdown", "", "enable automated shutdown (true|false)")
		powerOffStr := fs.String("poweroff-host", "", "power off host after stopping stack (true|false)")
		powerOffAlias := fs.String("power-off-host", "", "alias for --poweroff-host")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl ups configure [--dir DIR] [--disable] [--driver DRV] [--target TGT] [--min-battery-pct N] [--min-runtime-seconds N] [--auto-shutdown true|false] [--poweroff-host true|false] [--json]")
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown ups configure argument: %s", fs.Arg(0))
		}
		if os.Getenv("OSCAR_UPS_ALLOW_NONROOT") != "1" && !oscarRt.IsPrivilegedHost() {
			if runtime.GOOS == "windows" {
				return errors.New("UPS configure requires an Administrator PowerShell window (or OSCAR_UPS_ALLOW_NONROOT=1 for isolated tests)")
			}
			return errors.New("UPS configure requires root privileges (use sudo, or OSCAR_UPS_ALLOW_NONROOT=1 for isolated tests)")
		}
		minPctSet := false
		minRtSet := false
		fs.Visit(func(f *flag.Flag) {
			switch f.Name {
			case "min-battery-pct":
				minPctSet = true
			case "min-runtime-seconds":
				minRtSet = true
			}
		})
		if minPctSet && (*minPct < 5 || *minPct > 95) {
			return fmt.Errorf("--min-battery-pct must be an integer between 5 and 95 (got %d)", *minPct)
		}
		if minRtSet && (*minRt < 60 || *minRt > 7200) {
			return fmt.Errorf("--min-runtime-seconds must be an integer between 60 and 7200 (got %d)", *minRt)
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		mgr := ups.NewManager(relDir, nil)
		cfg, _, err := mgr.LoadConfig()
		if err != nil {
			return err
		}
		if *driver != "" {
			cfg.Driver = strings.ToLower(strings.TrimSpace(*driver))
		}
		if *target != "" {
			cfg.Target = strings.TrimSpace(*target)
		}
		if minPctSet {
			cfg.MinBatteryPct = *minPct
		}
		if minRtSet {
			cfg.MinRuntimeSeconds = *minRt
		}
		if *autoSdStr != "" {
			b, err := parseStrictBoolFlag("--auto-shutdown", *autoSdStr)
			if err != nil {
				return err
			}
			cfg.AutoShutdown = b
		}
		pfVal := *powerOffStr
		if pfVal == "" {
			pfVal = *powerOffAlias
		}
		if pfVal != "" {
			b, err := parseStrictBoolFlag("--poweroff-host", pfVal)
			if err != nil {
				return err
			}
			cfg.PowerOffHost = b
		}
		cfg.Enabled = !*disable
		snap, err := mgr.Configure(context.Background(), cfg)
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, snap)
		}
		if *disable {
			fmt.Fprintf(stdout, "UPS monitoring disabled.\n")
			return nil
		}
		dispTarget := cfg.Target
		if dispTarget == "" {
			dispTarget = "auto"
		}
		fmt.Fprintf(stdout, "UPS monitoring configured (driver=%s, target=%s, autoShutdown=%t, minBattery=%d%%, minRuntime=%ds, powerOffHost=%t).\n",
			cfg.Driver, dispTarget, cfg.AutoShutdown, cfg.MinBatteryPct, cfg.MinRuntimeSeconds, cfg.PowerOffHost)
		return nil

	case "shutdown":
		fs := flag.NewFlagSet("ups shutdown", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		dryRun := fs.Bool("dry-run", false, "print ordered shutdown plan without stopping services")
		noPowerOff := fs.Bool("no-host-poweroff", false, "stop OSCAR stack without powering off host")
		noPowerOffAlias := fs.Bool("no-host-power-off", false, "alias for --no-host-poweroff")
		reason := fs.String("reason", "", "shutdown reason")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl ups shutdown [--dir DIR] [--dry-run] [--no-host-poweroff] [--reason STR] [--json]")
				return nil
			}
			return err
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := ups.NewManager(relDir, r)
		opts := ups.ShutdownOptions{
			DryRun:         *dryRun,
			NoHostPowerOff: *noPowerOff || *noPowerOffAlias,
			Reason:         *reason,
		}
		plan, err := mgr.ControlledShutdown(context.Background(), opts)
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, map[string]any{"dryRun": opts.DryRun, "plan": plan})
		}
		if opts.DryRun {
			fmt.Fprintln(stdout, "Ordered shutdown plan (not executed in --dry-run mode):")
			for _, step := range plan {
				fmt.Fprintf(stdout, "  %s\n", step)
			}
			return nil
		}
		fmt.Fprintln(stdout, "OSCAR controlled UPS shutdown completed.")
		_ = stderr
		return nil

	default:
		return fmt.Errorf("unknown ups subcommand %q (expected status, simulate, poll, configure, shutdown, or agent-watch)", sub)
	}
}

func parseStrictBoolFlag(name, raw string) (bool, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "true":
		return true, nil
	case "false":
		return false, nil
	default:
		return false, errors.New(name + " must be true or false")
	}
}
