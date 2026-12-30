package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"

	"github.com/ORNL/oscar/oscar-ctl/pkg/elevation"
)

func cmdInternalExec(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("internal-exec", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	jobFile := fs.String("job-file", "", "path to 0600 job-spec.json")
	eventsFile := fs.String("events-file", "", "path to 0600 events.ndjson")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl internal-exec --job-file FILE [--events-file FILE]")
			return nil
		}
		return err
	}
	if *jobFile == "" {
		return errors.New("--job-file is required")
	}
	return elevation.ExecuteJobFile(context.Background(), *jobFile, *eventsFile)
}
