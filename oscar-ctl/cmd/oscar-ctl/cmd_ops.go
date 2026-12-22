package main

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/cli"
	"github.com/ORNL/oscar/oscar-ctl/pkg/hostadmin"
	"github.com/ORNL/oscar/oscar-ctl/pkg/hosthealth"
	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	"github.com/ORNL/oscar/oscar-ctl/pkg/ups"
)

func resolveReleaseDir(flagVal string) string {
	if strings.TrimSpace(flagVal) != "" {
		return flagVal
	}
	if env := strings.TrimSpace(os.Getenv("OSCAR_RELEASE_DIR")); env != "" {
		return env
	}
	return "."
}

func cmdRefreshTLS(args []string, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet("refresh-tls", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	hostname := fs.String("hostname", "", "OSCAR hostname or IP address")
	tlsMode := fs.String("tls-mode", "", "TLS mode (self-signed|import)")
	certPath := fs.String("certificate", "", "imported certificate PEM path")
	keyPath := fs.String("private-key", "", "imported private key PEM path")
	noAutoSANs := fs.Bool("no-auto-network-sans", false, "disable automatic LAN/Tailscale SAN discovery")
	addHosts := fs.Bool("add-hosts-entry", false, "add /etc/hosts mapping")
	skipHosts := fs.Bool("skip-hosts-entry", false, "skip /etc/hosts mapping")
	rotateKey := fs.Bool("rotate-key", false, "rotate TLS leaf private key")
	asJSON := fs.Bool("json", false, "output JSON")
	var sans multiStringFlag
	fs.Var(&sans, "tls-san", "additional TLS SAN (repeatable or comma-separated)")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl refresh-tls [--dir DIR] [--hostname HOST] [--tls-san SAN] [--tls-mode self-signed|import] [--certificate FILE] [--private-key FILE] [--no-auto-network-sans] [--add-hosts-entry] [--skip-hosts-entry] [--rotate-key] [--json]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected refresh-tls argument: %s", fs.Arg(0))
	}
	tlsModeExplicit := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "tls-mode" {
			tlsModeExplicit = true
		}
	})
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	res, err := mgr.RefreshTLS(context.Background(), lifecycle.RefreshTLSOptions{
		Hostname:          *hostname,
		TLSMode:           *tlsMode,
		TLSModeExplicit:   tlsModeExplicit,
		CertificatePath:   *certPath,
		PrivateKeyPath:    *keyPath,
		ExtraSANs:         sans,
		NoAutoNetworkSANs: *noAutoSANs,
		AddHostsEntry:     *addHosts,
		SkipHostsEntry:    *skipHosts,
		RotateKey:         *rotateKey,
	})
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintln(stdout, res.Message)
	for _, w := range res.Warnings {
		fmt.Fprintf(stderr, "WARNING: %s\n", w)
	}
	if res.PreservedCA {
		if runtime.GOOS == "windows" {
			fmt.Fprintf(stdout, "To replace it with a renewed CA certificate, run:\n  .\\oscar.bat refresh-tls -Hostname %s -TlsMode import -CertificatePath C:\\path\\to\\fullchain.pem -PrivateKeyPath C:\\path\\to\\privkey.pem\n", res.Hostname)
			fmt.Fprintln(stdout, "To intentionally revert to a self-signed certificate, pass -TlsMode self-signed explicitly.")
		} else {
			fmt.Fprintf(stdout, "To replace it with a renewed CA certificate, run:\n  sudo ./oscar.sh refresh-tls --hostname %s --tls-mode import --certificate /path/to/fullchain.pem --private-key /path/to/privkey.pem\n", res.Hostname)
			fmt.Fprintln(stdout, "To intentionally revert to a self-signed certificate, pass --tls-mode self-signed explicitly.")
		}
		return nil
	}
	if res.Inspection != nil {
		fmt.Fprintf(stdout, "TLS refreshed: spkiSha256=%s notAfter=%s\n", res.Inspection.SPKISHA256Base64, res.Inspection.NotAfter.Format(time.RFC3339))
	}
	fmt.Fprint(stdout, lifecycle.FormatClientAccessInstructions(res))
	return nil
}

func buildHostAdminExecutor(relDir string, lifecycleMgr *lifecycle.Manager) hostadmin.ActionExecutor {
	return func(ctx context.Context, action string, params map[string]any) (string, int, map[string]any, error) {
		switch action {
		case "host-health-refresh":
			snap, err := hosthealth.NewCollector(relDir).CollectAndPublish(ctx)
			if err != nil {
				return "", 1, nil, err
			}
			return "host-health refreshed", 0, map[string]any{"updatedAt": snap.UpdatedAt}, nil
		case "ups-status":
			snap := ups.NewManager(relDir, nil).ReadStatus()
			return snap.Status, 0, map[string]any{"status": snap.Status}, nil
		case "ups-dry-run":
			plan, err := ups.NewManager(relDir, nil).ControlledShutdown(ctx, ups.ShutdownOptions{DryRun: true})
			return strings.Join(plan, "\n"), 0, nil, err
		case "tls-refresh":
			sans, rotateKey, err := hostadmin.ParseTLSRefreshParams(params)
			if err != nil {
				return "", 2, nil, err
			}
			mgr := lifecycleMgr
			if mgr == nil {
				mgr, err = lifecycle.NewManager(relDir, "auto")
				if err != nil {
					return "", 1, nil, err
				}
			}
			res, err := mgr.RefreshTLS(ctx, lifecycle.RefreshTLSOptions{
				ExtraSANs: sans,
				RotateKey: rotateKey,
			})
			if err != nil {
				return "", 1, nil, err
			}
			sanOut := sans
			if sanOut == nil {
				sanOut = []string{}
			}
			data := map[string]any{
				"sanList":          sanOut,
				"hostname":         res.Hostname,
				"preservedCa":      res.PreservedCA,
				"gatewayRecreated": res.GatewayRecreated,
			}
			if res.Inspection != nil {
				data["spkiSha256"] = res.Inspection.SPKISHA256Base64
				data["notAfter"] = res.Inspection.NotAfter.Format(time.RFC3339)
				data["origin"] = res.Inspection.Origin
			}
			if len(res.Warnings) > 0 {
				data["warnings"] = res.Warnings
			}
			return res.Message, 0, data, nil
		default:
			return "", 1, nil, fmt.Errorf("unsupported host-admin action %q", action)
		}
	}
}

func runInteractiveMenu(stdin io.Reader, stdout, stderr io.Writer) int {
	fmt.Fprintln(stdout, "OSCAR Imager & Host Utility (oscar-ctl)")
	fmt.Fprintln(stdout, "=======================================")
	fmt.Fprintln(stdout, "Certified commands: image, refresh-tls, host-health, ups, tls-ensure, tls-inspect, verify-bundle, verify-signature, locales, version, help, exit.")
	fmt.Fprintln(stdout, "For remaining host lifecycle, storage, backup, and agent commands, use oscar.sh (Linux/macOS) or oscar.bat (Windows).")
	sc := bufio.NewScanner(stdin)
	for {
		fmt.Fprint(stdout, "\noscar> ")
		if !sc.Scan() {
			return 0
		}
		parsed, err := cli.ParseMenuLine(sc.Text())
		if err != nil {
			fmt.Fprintf(stderr, "ERROR: %v\n", err)
			continue
		}
		if len(parsed) == 0 {
			continue
		}
		if strings.EqualFold(parsed[0], "exit") || strings.EqualFold(parsed[0], "quit") {
			return 0
		}
		_ = run(parsed, stdout, stderr)
	}
}
