package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"

	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func cmdStatus(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl status [--dir DIR] [--json]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected status argument: %s", fs.Arg(0))
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	rep, err := mgr.Status(context.Background())
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, rep)
	}
	fmt.Fprint(stdout, lifecycle.FormatStatusReport(rep))
	return nil
}

func cmdStop(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("stop", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl stop [--dir DIR]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected stop argument: %s", fs.Arg(0))
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	if err := mgr.Stop(context.Background()); err != nil {
		return err
	}
	fmt.Fprintln(stdout, "OSCAR stopped. Persistent application and database data were retained.")
	return nil
}

func cmdSupportBundle(args []string, stdout, stderr io.Writer) error {
	fs := flag.NewFlagSet("support-bundle", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "release directory")
	rtMode := fs.String("runtime", "auto", "container runtime")
	output := fs.String("output", "", "destination ZIP path or directory")
	outputShort := fs.String("o", "", "destination ZIP path or directory")
	tail := fs.Int("tail", lifecycle.DefaultSupportTailLines, "number of container log lines to include (1..10000)")
	asJSON := fs.Bool("json", false, "output JSON receipt")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl support-bundle [--dir DIR] [--output PATH|-o PATH] [--tail LINES] [--json]")
			return nil
		}
		return err
	}
	if fs.NArg() > 0 {
		return fmt.Errorf("unexpected support-bundle argument: %s", fs.Arg(0))
	}
	outPath := *output
	if outPath == "" {
		outPath = *outputShort
	}
	mgr, err := lifecycle.NewManager(resolveReleaseDir(*dir), oscarRt.BackendMode(*rtMode))
	if err != nil {
		return err
	}
	res, err := mgr.ExportSupportBundle(context.Background(), lifecycle.SupportBundleOptions{
		OutputPath: outPath,
		TailLines:  *tail,
	})
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, res)
	}
	for _, w := range res.Warnings {
		fmt.Fprintf(stderr, "WARNING: %s\n", w)
	}
	fmt.Fprintf(stdout, "Support bundle written to: %s (%d bytes, %d files, %d redactions applied).\n",
		res.OutputPath, res.SizeBytes, res.EntryCount, res.TotalRedactions)
	return nil
}
