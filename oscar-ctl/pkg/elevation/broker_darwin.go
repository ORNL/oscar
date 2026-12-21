//go:build darwin

package elevation

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

func posixSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'"'"'`) + "'"
}

func appleScriptStringQuote(s string) string {
	r := strings.NewReplacer(`\`, `\\`, `"`, `\"`)
	return `"` + r.Replace(s) + `"`
}

// RunElevated triggers a single native macOS Administrator / Touch ID authorization sheet via osascript
// to execute the signed adjacent `oscar-ctl internal-exec` helper with zero secrets on argv.
func RunElevated(ctx context.Context, helperPath string, job *PreparedJob, onEvent func(EventRecord)) (*EventRecord, error) {
	verifiedHelper, err := verifyHelperBinary(helperPath)
	if err != nil {
		return nil, err
	}

	var cmd *exec.Cmd
	if os.Geteuid() == 0 {
		cmd = exec.CommandContext(ctx, verifiedHelper, "internal-exec", "--job-file", job.JobFile, "--events-file", job.EventsFile)
	} else {
		shellCmd := strings.Join([]string{
			posixSingleQuote(verifiedHelper),
			"internal-exec",
			"--job-file", posixSingleQuote(job.JobFile),
			"--events-file", posixSingleQuote(job.EventsFile),
		}, " ")
		osa := fmt.Sprintf("do shell script %s with administrator privileges", appleScriptStringQuote(shellCmd))
		cmd = exec.CommandContext(ctx, "osascript", "-e", osa)
	}

	var stderrBuf strings.Builder
	cmd.Stderr = &stderrBuf

	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("launch macOS elevated helper: %w", err)
	}

	doneCh := make(chan error, 1)
	go func() {
		doneCh <- cmd.Wait()
	}()

	var finalRec *EventRecord
	offset := 0
	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()

	drain := func() {
		evs, next := ReadNewEvents(job.EventsFile, offset)
		offset = next
		for i := range evs {
			rec := evs[i]
			if onEvent != nil {
				onEvent(rec)
			}
			if rec.Done {
				rCopy := rec
				finalRec = &rCopy
			}
		}
	}

	var waitErr error
loop:
	for {
		select {
		case waitErr = <-doneCh:
			drain()
			break loop
		case <-ticker.C:
			drain()
		case <-ctx.Done():
			_ = cmd.Process.Kill()
			return nil, ctx.Err()
		}
	}

	if waitErr != nil {
		if finalRec != nil && finalRec.Error != "" {
			return finalRec, errors.New(finalRec.Error)
		}
		stderrStr := strings.TrimSpace(stderrBuf.String())
		if stderrStr != "" {
			return finalRec, fmt.Errorf("macOS elevated helper failed: %v (%s)", waitErr, stderrStr)
		}
		return finalRec, fmt.Errorf("macOS elevated helper failed: %w", waitErr)
	}
	if finalRec != nil && finalRec.Error != "" {
		return finalRec, errors.New(finalRec.Error)
	}
	return finalRec, nil
}
