package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"runtime"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/pkg/remoteaccess"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func printRemoteAccessUsage(w io.Writer) {
	if runtime.GOOS == "windows" {
		fmt.Fprint(w, `OSCAR Remote Access Administration (Headscale / WireGuard Zero-Trust Sidecar)

  .\oscar.bat remote-access enable -Domain <HUB_DOMAIN> -Service <SITE_SLUG> -AuthKeyFile <PATH> [-LoginUrl https://vpn.<HUB_DOMAIN>]
  .\oscar.bat remote-access status [-Json]
  .\oscar.bat remote-access logs [-Tail 200] [-Follow]
  .\oscar.bat remote-access rotate-key -AuthKeyFile <PATH>
  .\oscar.bat remote-access disable [-PurgeState]
`)
		return
	}
	fmt.Fprint(w, `OSCAR Remote Access Administration (Headscale / WireGuard Zero-Trust Sidecar)

  sudo ./oscar.sh remote-access enable --domain <HUB_DOMAIN> --service <SITE_SLUG> --auth-key-file <PATH>
      [--login-url https://vpn.<HUB_DOMAIN>]
  sudo ./oscar.sh remote-access status [--json]
  sudo ./oscar.sh remote-access logs [--tail 200] [--follow]
  sudo ./oscar.sh remote-access rotate-key --auth-key-file <PATH>
  sudo ./oscar.sh remote-access disable [--purge-state]
`)
}

func cmdRemoteAccess(args []string, stdout, stderr io.Writer) error {
	// Default no-arg subcommand matches oscar-remote-access.{sh,ps1}: help (NOT status).
	sub := "help"
	rest := args
	if len(args) > 0 {
		if !strings.HasPrefix(args[0], "-") || args[0] == "--help" || args[0] == "-h" {
			sub = strings.ToLower(strings.TrimSpace(args[0]))
			rest = args[1:]
		}
	}

	switch sub {
	case "help", "--help", "-h":
		printRemoteAccessUsage(stdout)
		return nil

	case "enable", "configure":
		fs := flag.NewFlagSet("remote-access enable", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		domain := fs.String("domain", "", "hub domain")
		service := fs.String("service", "", "site service slug")
		authKeyFile := fs.String("auth-key-file", "", "pre-auth key file path")
		tokenFile := fs.String("token-file", "", "legacy alias for --auth-key-file")
		loginURL := fs.String("login-url", "", "control plane login URL")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printRemoteAccessUsage(stdout)
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown option for remote-access enable: %s", fs.Arg(0))
		}
		keyPath := *authKeyFile
		if keyPath == "" {
			keyPath = *tokenFile
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := remoteaccess.NewManager(relDir, r)
		mgr.Stdout = stdout
		mgr.Stderr = stderr
		res, err := mgr.Enable(context.Background(), remoteaccess.EnableOptions{
			Domain:      *domain,
			Service:     *service,
			AuthKeyFile: keyPath,
			LoginURL:    *loginURL,
		})
		if err != nil {
			return err
		}
		if remoteaccess.IsTestModeSuppressed() {
			return nil
		}
		if *asJSON {
			return writeJSON(stdout, res)
		}
		fmt.Fprintf(stdout, "OSCAR WireGuard Zero-Trust tunnel enabled: %s\n", res.PublicServiceURL)
		fmt.Fprintf(stdout, "Practice Sandbox tunnel ready:             %s\n", res.SandboxURL)
		return nil

	case "rotate-key", "rotate-token":
		fs := flag.NewFlagSet("remote-access rotate-key", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		authKeyFile := fs.String("auth-key-file", "", "pre-auth key file path")
		tokenFile := fs.String("token-file", "", "legacy alias for --auth-key-file")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printRemoteAccessUsage(stdout)
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown option for remote-access rotate-key: %s", fs.Arg(0))
		}
		keyPath := *authKeyFile
		if keyPath == "" {
			keyPath = *tokenFile
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := remoteaccess.NewManager(relDir, r)
		mgr.Stdout = stdout
		mgr.Stderr = stderr
		if err := mgr.RotateKey(context.Background(), keyPath); err != nil {
			return err
		}
		if remoteaccess.IsTestModeSuppressed() {
			return nil
		}
		if *asJSON {
			return writeJSON(stdout, map[string]any{"rotated": true})
		}
		fmt.Fprintln(stdout, "Rotated WireGuard enrollment key and re-enrolled tunnel.")
		return nil

	case "disable":
		fs := flag.NewFlagSet("remote-access disable", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		purgeState := fs.Bool("purge-state", false, "purge enrollment key and WireGuard state")
		purgeToken := fs.Bool("purge-token", false, "legacy alias for --purge-state")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printRemoteAccessUsage(stdout)
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown option for remote-access disable: %s", fs.Arg(0))
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := remoteaccess.NewManager(relDir, r)
		mgr.Stdout = stdout
		mgr.Stderr = stderr
		if err := mgr.Disable(context.Background(), *purgeState || *purgeToken); err != nil {
			return err
		}
		if remoteaccess.IsTestModeSuppressed() {
			return nil
		}
		if *asJSON {
			return writeJSON(stdout, map[string]any{"disabled": true, "purged": *purgeState || *purgeToken})
		}
		fmt.Fprintln(stdout, "OSCAR WireGuard remote-access tunnel disabled.")
		return nil

	case "status":
		fs := flag.NewFlagSet("remote-access status", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		asJSON := fs.Bool("json", false, "output JSON")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printRemoteAccessUsage(stdout)
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown option for remote-access status: %s", fs.Arg(0))
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := remoteaccess.NewManager(relDir, r)
		st, err := mgr.GetStatus(context.Background())
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, st)
		}
		fmt.Fprint(stdout, remoteaccess.FormatStatus(st))
		return nil

	case "logs":
		fs := flag.NewFlagSet("remote-access logs", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		tail := fs.String("tail", "200", "number of lines to show")
		follow := fs.Bool("follow", false, "follow log output")
		followShort := fs.Bool("f", false, "short alias for --follow")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printRemoteAccessUsage(stdout)
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown option for remote-access logs: %s", fs.Arg(0))
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := remoteaccess.NewManager(relDir, r)
		return mgr.Logs(context.Background(), remoteaccess.LogsOptions{
			Tail:   *tail,
			Follow: *follow || *followShort,
		}, stdout, stderr)

	case "sync":
		fs := flag.NewFlagSet("remote-access sync", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		rebuild := fs.Bool("rebuild", false, "force rebuild of oscar-tunnel image")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printRemoteAccessUsage(stdout)
				return nil
			}
			return err
		}
		if fs.NArg() > 0 {
			return fmt.Errorf("unknown option for remote-access sync: %s", fs.Arg(0))
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := remoteaccess.NewManager(relDir, r)
		mgr.Stdout = stdout
		mgr.Stderr = stderr
		return mgr.Sync(context.Background(), *rebuild)

	case "stop-if-enabled":
		fs := flag.NewFlagSet("remote-access stop-if-enabled", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		dir := fs.String("dir", "", "release directory")
		if err := fs.Parse(rest); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				printRemoteAccessUsage(stdout)
				return nil
			}
			return err
		}
		relDir, err := oscarRt.ResolvePhysicalReleaseDir(resolveReleaseDir(*dir))
		if err != nil {
			return err
		}
		r, _ := oscarRt.NewRunner(relDir, "auto")
		mgr := remoteaccess.NewManager(relDir, r)
		return mgr.StopIfEnabled(context.Background())

	default:
		return fmt.Errorf("unknown remote-access subcommand: %s", sub)
	}
}
