package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	"github.com/ORNL/oscar/oscar-ctl/pkg/update"
)

func cmdUpdate(args []string, stdout, stderr io.Writer) error {
	if len(args) == 0 {
		printUpdateUsage(stdout)
		return nil
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]

	switch sub {
	case "help", "-h", "--help":
		printUpdateUsage(stdout)
		return nil

	case "enable-ui-bridge", "install-agent", "disable-ui-bridge":
		return fmt.Errorf("use 'sudo ./oscar.sh update %s' (Linux) or '.\\oscar.bat update %s' (Windows) to run update %s", sub, sub, sub)

	case "check":
		fs := flag.NewFlagSet("update check", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		channel := fs.String("channel", "", "release channel (stable|dev)")
		asJSON := fs.Bool("json", false, "output compact JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printUpdateUsage(stdout)
				return nil
			}
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		res, err := mgr.Check(context.Background(), *channel)
		if err != nil {
			return err
		}
		if *asJSON {
			// Compact JSON with zero spaces after colons (asserted by test-system-update.sh:171-188)
			raw, merr := json.Marshal(res)
			if merr != nil {
				return merr
			}
			fmt.Fprintln(stdout, string(raw))
			return nil
		}
		fmt.Fprintf(stdout, "Current version:  %s\n", res.CurrentVersion)
		fmt.Fprintf(stdout, "Release channel:  %s\n", res.Channel)
		fmt.Fprintf(stdout, "Latest version:   %s\n", res.LatestVersion)
		fmt.Fprintf(stdout, "Update available: %t\n", res.UpdateAvailable)
		if res.DownloadURL != "" {
			fmt.Fprintf(stdout, "Download URL:     %s\n", res.DownloadURL)
		}
		return nil

	case "channel":
		fs := flag.NewFlagSet("update channel", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printUpdateUsage(stdout)
				return nil
			}
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		if fs.NArg() == 0 {
			fmt.Fprintln(stdout, mgr.GetChannel(context.Background()))
			return nil
		}
		if err := assertUpdatePrivileged(); err != nil {
			return err
		}
		newCh := fs.Arg(0)
		if err := mgr.SetChannel(context.Background(), newCh); err != nil {
			return err
		}
		fmt.Fprintf(stdout, "Release channel updated to: %s\n", strings.ToLower(strings.TrimSpace(newCh)))
		return nil

	case "status":
		fs := flag.NewFlagSet("update status", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printUpdateUsage(stdout)
				return nil
			}
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		doc, raw, fallback, readErr := mgr.ReadStatus(context.Background())
		if readErr != nil && len(raw) == 0 {
			return readErr
		}
		if *asJSON {
			if len(raw) > 0 {
				fmt.Fprintln(stdout, strings.TrimRight(string(raw), "\r\n"))
				return nil
			}
			return writeJSON(stdout, fallback)
		}
		fmt.Fprintln(stdout, "OSCAR System Update Status")
		fmt.Fprintln(stdout, "==========================")
		fmt.Fprintf(stdout, "Current Version:  %s\n", fallback.CurrentVersion)
		fmt.Fprintf(stdout, "Release Channel:  %s\n", fallback.ReleaseChannel)
		fmt.Fprintf(stdout, "Bridge Agent:     %t\n", fallback.AgentActive)
		fmt.Fprintf(stdout, "Release Dir:      %s\n", fallback.ReleaseDir)
		fmt.Fprintf(stdout, "Available Disk:   %.1f GiB\n", fallback.AvailableDiskGiB)
		if doc != nil {
			fmt.Fprintf(stdout, "State:            %s (%s, %d%%)\n", doc.State, doc.Stage, doc.ProgressPercent)
			if doc.TargetVersion != "" {
				fmt.Fprintf(stdout, "Target Version:   %s\n", doc.TargetVersion)
			}
			if doc.Message != "" {
				fmt.Fprintf(stdout, "Message:          %s\n", doc.Message)
			}
			fmt.Fprintf(stdout, "Updated At:       %s\n", doc.UpdatedAt)
		}
		return nil

	case "apply", "upgrade":
		fs := flag.NewFlagSet("update apply", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		channel := fs.String("channel", "", "release channel (stable|dev)")
		ver := fs.String("version", "", "target OSCAR version X.Y.Z")
		fromZip := fs.String("from-zip", "", "path to offline oscar-X.Y.Z.zip bundle")
		staged := fs.Bool("staged", false, "apply newest staged bundle from update-control/staged/")
		sha256Hex := fs.String("sha256", "", "expected 64-hex SHA-256 checksum")
		backupFirst := fs.Bool("backup-first", false, "run pre-upgrade backup (USB NVMe > single-host)")
		waitSec := fs.Int("wait-for-backup-seconds", update.DefaultWaitForBackupSec, "seconds to wait for in-flight backups (0..3600)")
		allowUnsigned := fs.Bool("allow-unsigned", false, "allow unsigned release bundle (CLI only)")
		allowDowngrade := fs.Bool("allow-downgrade", false, "allow downgrade to older 4.0+ release (CLI only)")
		compactVhdx := fs.Bool("compact-vhdx", false, "compact WSL 2 VHDX after upgrade (Windows CLI only)")
		_ = fs.Bool("yes", false, "non-interactive confirmation (no-op)")
		_ = fs.Bool("y", false, "non-interactive confirmation (no-op)")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printUpdateUsage(stdout)
				return nil
			}
			return err
		}
		if runtime.GOOS == "windows" && *staged && strings.TrimSpace(*fromZip) == "" {
			return errors.New("-Staged is not supported on Windows CLI without -FromZip; supply -FromZip <path>")
		}
		if err := assertUpdatePrivileged(); err != nil {
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		mgr.Stdout = stdout
		mgr.Stderr = stderr
		return mgr.Apply(context.Background(), update.ApplyOptions{
			Channel:              *channel,
			Version:              *ver,
			FromZip:              *fromZip,
			Staged:               *staged,
			ExpectedSHA256:       *sha256Hex,
			BackupFirst:          *backupFirst,
			WaitForBackupSeconds: *waitSec,
			AllowUnsigned:        *allowUnsigned,
			AllowDowngrade:       *allowDowngrade,
			CompactVHDX:          *compactVhdx,
			Action:               "cli-apply",
		})

	case "poll-bridge", "run-once":
		fs := flag.NewFlagSet("update poll-bridge", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl update poll-bridge [--dir DIR] [--runtime auto|docker|wsl]")
				return nil
			}
			return err
		}
		if err := assertUpdatePrivileged(); err != nil {
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		mgr.Stdout = stdout
		mgr.Stderr = stderr
		err = mgr.PollBridge(context.Background())
		var bre *update.BridgeRequestError
		if errors.As(err, &bre) {
			// Request was consumed and status.json already reflects FAILED/ROLLED_BACK;
			// exit 0 so systemd/Scheduled-Task bridge workers remain healthy.
			fmt.Fprintf(stderr, "WARNING: update request did not complete: %v\n", bre.Err)
			return nil
		}
		return err

	case "write-idle-status":
		fs := flag.NewFlagSet("update write-idle-status", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		preserveTerminal := fs.Bool("preserve-terminal", false, "preserve existing RUNNING/COMPLETED/FAILED/ROLLED_BACK status")
		action := fs.String("action", "", "optional bridge action label")
		message := fs.String("message", "", "status message")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl update write-idle-status [--dir DIR] [--preserve-terminal] [--action STR] [--message STR]")
				return nil
			}
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		return mgr.WriteIdleStatus(context.Background(), *preserveTerminal, *action, *message)

	case "write-completed-status":
		fs := flag.NewFlagSet("update write-completed-status", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		verFlag := fs.String("version", "", "target version")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl update write-completed-status [--dir DIR] [--version X.Y.Z] [VERSION [REQUEST_ID [ACTION]]]")
				return nil
			}
			return err
		}
		ver := strings.TrimSpace(*verFlag)
		reqID, action := "", ""
		if ver == "" && fs.NArg() >= 1 {
			ver = fs.Arg(0)
		}
		if fs.NArg() >= 2 {
			reqID = fs.Arg(1)
		}
		if fs.NArg() >= 3 {
			action = fs.Arg(2)
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		if ver == "" {
			ver = mgr.CurrentVersion()
		}
		return mgr.WriteCompletedStatus(context.Background(), ver, reqID, action)

	case "prune-after-upgrade":
		fs := flag.NewFlagSet("update prune-after-upgrade", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				fmt.Fprintln(stdout, "Usage: oscar-ctl update prune-after-upgrade [--dir DIR] [PRIOR_RELEASE_DIR]")
				return nil
			}
			return err
		}
		if err := assertUpdatePrivileged(); err != nil {
			return err
		}
		priorDir := ""
		if fs.NArg() >= 1 {
			priorDir = fs.Arg(0)
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		mgr := update.NewManager(runner.ReleaseDir, runner)
		mgr.Stderr = stderr
		mgr.PruneAfterUpgrade(context.Background(), runner.ReleaseDir, priorDir, func(format string, a ...any) {
			fmt.Fprintf(stdout, format+"\n", a...)
		})
		return nil

	default:
		printUpdateUsage(stderr)
		return fmt.Errorf("unknown update subcommand: %s", sub)
	}
}

func assertUpdatePrivileged() error {
	if os.Getenv("OSCAR_UPDATE_ALLOW_NONROOT") == "1" || os.Getenv("OSCAR_UPDATE_ALLOW_NONADMIN") == "1" {
		return nil
	}
	if oscarRt.IsPrivilegedHost() {
		return nil
	}
	if runtime.GOOS == "windows" {
		return errors.New("Run this command from an Administrator PowerShell / Command Prompt (Administrator privileges required).")
	}
	return errors.New("Run this command with sudo (root privileges required).")
}

func printUpdateUsage(w io.Writer) {
	fmt.Fprintln(w, `OSCAR Signed System Updater (oscar-ctl update)

Usage:
  oscar-ctl update check [--channel stable|dev] [--json]
  oscar-ctl update apply [--version X.Y.Z | --from-zip FILE | --staged] [--sha256 HEX] [--backup-first] [--wait-for-backup-seconds N] [--allow-unsigned] [--allow-downgrade]
  oscar-ctl update channel [stable|dev]
  oscar-ctl update status [--json]
  oscar-ctl update poll-bridge | prune-after-upgrade | help

To install or remove OS bridge timers/tasks (enable-ui-bridge, install-agent, disable-ui-bridge), run:
  sudo ./oscar.sh update <subcommand>   (Linux)
  .\oscar.bat update <subcommand>       (Windows)`)
}
