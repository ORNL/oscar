package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/pkg/hostadmin"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func cmdHostAdmin(args []string, stdout, stderr io.Writer) error {
	if len(args) == 0 {
		printHostAdminUsage(stdout)
		return nil
	}
	sub := strings.ToLower(strings.TrimSpace(args[0]))
	rest := args[1:]

	switch sub {
	case "help", "-h", "--help":
		printHostAdminUsage(stdout)
		return nil

	case "install-agent", "uninstall-agent":
		return fmt.Errorf("oscar-ctl host-admin %s manages host OS systemd/Scheduled-Task units and stays on the native script; run 'oscar.sh host-admin %s' (Linux) or 'oscar.bat host-admin %s' (Windows) instead", sub, sub, sub)

	case "status":
		fs := flag.NewFlagSet("host-admin status", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printHostAdminUsage(stdout)
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown host-admin status option: %s", fs.Arg(0))
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		broker := hostadmin.NewBroker(relDir, "", runner, nil, nil)
		doc, raw, found, ctrlDir, readErr := broker.ReadStatus(context.Background())
		if readErr != nil && !found {
			return readErr
		}
		serviceActive := hostadmin.IsAgentServiceActive(context.Background())
		if *asJSON {
			if found && len(raw) > 0 {
				fmt.Fprintln(stdout, strings.TrimRight(string(raw), "\r\n"))
				return nil
			}
			return writeJSON(stdout, map[string]any{
				"schemaVersion":   hostadmin.SchemaVersion,
				"agentActive":     serviceActive,
				"hostOs":          runtime.GOOS,
				"hostArch":        hostadmin.NormalizedArch(),
				"oscarVersion":    broker.OscarVersion,
				"statusAvailable": false,
			})
		}
		fmt.Fprint(stdout, hostadmin.FormatHumanStatus(doc, ctrlDir, serviceActive))
		return nil

	case "process-once":
		fs := flag.NewFlagSet("host-admin process-once", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printHostAdminUsage(stdout)
				return nil
			}
			return err
		}
		if err := assertHostAdminPrivileged(); err != nil {
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		broker := hostadmin.NewBroker(relDir, "", runner, nil, nil)
		_, err = broker.ProcessOnce(context.Background(), true)
		return err

	case "heartbeat":
		fs := flag.NewFlagSet("host-admin heartbeat", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		inactive := fs.Bool("inactive", false, "publish agentActive=false")
		allowOffline := fs.Bool("allow-offline", false, "allow publishing status when OSCAR container is stopped on Windows")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printHostAdminUsage(stdout)
				return nil
			}
			return err
		}
		if err := assertHostAdminPrivileged(); err != nil {
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		broker := hostadmin.NewBroker(relDir, "", runner, nil, nil)
		return broker.WriteHeartbeat(context.Background(), !*inactive, *allowOffline)

	case "agent-watch":
		fs := flag.NewFlagSet("host-admin agent-watch", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rtMode := fs.String("runtime", "auto", "container runtime")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printHostAdminUsage(stdout)
				return nil
			}
			return err
		}
		if err := assertHostAdminPrivileged(); err != nil {
			return err
		}
		relDir := resolveReleaseDir(*dir)
		runner, err := oscarRt.NewRunner(relDir, oscarRt.BackendMode(*rtMode))
		if err != nil {
			return err
		}
		broker := hostadmin.NewBroker(relDir, "", runner, nil, nil)
		return broker.AgentWatch(context.Background())

	default:
		printHostAdminUsage(stderr)
		return fmt.Errorf("unknown host-admin subcommand: %s", sub)
	}
}

func assertHostAdminPrivileged() error {
	if os.Getenv("OSCAR_HOST_ADMIN_ALLOW_NONROOT") == "1" || os.Getenv("OSCAR_HOST_ADMIN_ALLOW_NONADMIN") == "1" {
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

func printHostAdminUsage(w io.Writer) {
	if runtime.GOOS == "windows" {
		fmt.Fprintln(w, `OSCAR Detached Host-Agent Admin Bridge (Windows 11 + WSL 2)

Usage:
  oscar-ctl host-admin status [--dir DIR] [--json]        Display bridge agent status and recent task summaries
  oscar-ctl host-admin process-once [--dir DIR]           Process at most one queued request and publish heartbeat
  oscar-ctl host-admin heartbeat [--dir DIR] [--inactive] Publish a bridge heartbeat snapshot
  oscar-ctl host-admin agent-watch [--dir DIR]            Run the detached Windows bridge polling loop
  oscar-ctl host-admin help                               Show this usage message

To register or remove the OSCAR-HostAdminAgent Windows Scheduled Task, run:
  .\oscar.bat host-admin install-agent | uninstall-agent`)
		return
	}
	fmt.Fprintln(w, `OSCAR Detached Host-Agent Admin Bridge (Linux)

Usage:
  oscar-ctl host-admin status [--dir DIR] [--json]        Display bridge agent status and recent task summaries
  oscar-ctl host-admin process-once [--dir DIR]           Process at most one queued request and publish heartbeat
  oscar-ctl host-admin heartbeat [--dir DIR] [--inactive] Publish a bridge heartbeat snapshot
  oscar-ctl host-admin help                               Show this usage message

To install or remove the 5-second systemd bridge timer, run:
  sudo ./oscar.sh host-admin install-agent | uninstall-agent`)
}
