package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"

	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func cmdCheck(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("check", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl check [--dir DIR] [--runtime auto|docker|wsl] [--json]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected check argument: %s", fs.Arg(0))
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	rep := mgr.Check(context.Background())
	if *asJSON {
		return writeJSON(stdout, rep)
	}
	fmt.Fprint(stdout, lifecycle.FormatCheckReport(rep))
	return nil
}

func cmdLogs(args []string, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet("logs", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	service := fs.String("service", "all", "service name (all|oscar|postgres|gateway)")
	tail := fs.Int("tail", 200, "lines to display (1..10000)")
	follow := fs.Bool("follow", false, "follow log output")
	followShort := fs.Bool("f", false, "short alias for --follow")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl logs [--dir DIR] [--service all|oscar|postgres|gateway] [--tail 200] [--follow]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected logs argument: %s", fs.Arg(0))
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	return mgr.Logs(context.Background(), lifecycle.LogsOptions{
		Service: *service,
		Tail:    *tail,
		Follow:  *follow || *followShort,
	}, stdout, stderr)
}

func cmdSiteReference(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("site-reference", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	format := fs.String("format", "html", "output format (html|json)")
	lang := fs.String("lang", "en", "language code (en, es, fr, el, ...)")
	output := fs.String("output", "", "output file or directory path")
	outputShort := fs.String("o", "", "short alias for --output")
	dest := fs.String("destination", "", "alias for --output")
	asJSON := fs.Bool("json", false, "output JSON metadata receipt")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl site-reference [--dir DIR] [--format html|json] [--lang en] [--output PATH] [--json]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected site-reference argument: %s", fs.Arg(0))
	}
	outPath := *output
	if outPath == "" {
		outPath = *outputShort
	}
	if outPath == "" {
		outPath = *dest
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	res, err := mgr.ExportSiteReference(context.Background(), lifecycle.SiteReferenceOptions{
		Format:     *format,
		Lang:       *lang,
		OutputPath: outPath,
	})
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintf(stdout, "Site Architecture & Network Reference written to: %s\n", res.OutputPath)
	fmt.Fprintln(stdout, "Redaction status: verified zero secrets (credentials, passwords, tokens, private keys, and RTSP userinfo excluded).")
	return nil
}

func cmdResetAdminPassword(args []string, stdout, stderr io.Writer) error {
	// PR #62 security boundary: reject any password argument on argv BEFORE flag parsing.
	if err := lifecycle.CheckResetPasswordArgvSecurity(args); err != nil {
		return err
	}
	fs := flag.NewFlagSet("reset-admin-password", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	user := fs.String("user", "admin", "OSCAR local username")
	pwStdin := fs.Bool("password-stdin", false, "read new password from stdin")
	mustChange := fs.Bool("must-change", false, "require password change at next sign-in")
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl reset-admin-password [--dir DIR] [--user admin] [--password-stdin] [--must-change] [--json]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected reset-admin-password argument: %s", fs.Arg(0))
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	res, err := mgr.ResetAdminPassword(context.Background(), lifecycle.ResetPasswordOptions{
		User:          *user,
		PasswordStdin: *pwStdin,
		MustChange:    *mustChange,
		Stdin:         os.Stdin,
		Stderr:        stderr,
	})
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintf(stdout, "\nBreak-glass password reset applied for '%s' (mode=%s, revokedSessions=%d, actor=%s).\n",
		res.User, res.Mode, res.RevokedSessions, res.Actor)
	if runtime.GOOS == "windows" {
		fmt.Fprintln(stdout, "Audit trail recorded in /var/lib/oscar/.moduledata/security-break-glass-audit.log and Windows Event Log (EventId 4724).")
	} else {
		fmt.Fprintln(stdout, "Audit trail recorded in /var/lib/oscar/.moduledata/security-break-glass-audit.log and host syslog.")
	}
	fmt.Fprintln(stdout, "Sign in at the browser login page, then enroll a new Passkey for the current domain under Users & Access -> My Account.")
	return nil
}
