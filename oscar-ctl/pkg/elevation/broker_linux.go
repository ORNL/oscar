//go:build linux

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

// RunElevated executes the signed adjacent `oscar-ctl internal-exec` helper with a single native
// Linux privilege elevation prompt (pkexec with org.ornl.oscar.ctl.policy in GUI sessions, or sudo
// in headless/SSH sessions), streaming redacted NDJSON progress events back to onEvent.
func RunElevated(ctx context.Context, helperPath string, job *PreparedJob, onEvent func(EventRecord)) (*EventRecord, error) {
	verifiedHelper, err := verifyHelperBinary(helperPath)
	if err != nil {
		return nil, err
	}

	helperArgs := []string{"internal-exec", "--job-file", job.JobFile, "--events-file", job.EventsFile}
	var cmd *exec.Cmd
	switch {
	case os.Geteuid() == 0:
		cmd = exec.CommandContext(ctx, verifiedHelper, helperArgs...)
	case (os.Getenv("DISPLAY") != "" || os.Getenv("WAYLAND_DISPLAY") != "") && hasCmd("pkexec"):
		cmd = exec.CommandContext(ctx, "pkexec", append([]string{verifiedHelper}, helperArgs...)...)
	case hasCmd("sudo"):
		cmd = exec.CommandContext(ctx, "sudo", append([]string{"--", verifiedHelper}, helperArgs...)...)
	default:
		return nil, errors.New("neither pkexec nor sudo is available for privilege elevation")
	}

	var stderrBuf strings.Builder
	cmd.Stderr = &stderrBuf

	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("launch elevated helper: %w", err)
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
			return finalRec, fmt.Errorf("elevated helper failed: %v (%s)", waitErr, stderrStr)
		}
		return finalRec, fmt.Errorf("elevated helper failed: %w", waitErr)
	}
	if finalRec != nil && finalRec.Error != "" {
		return finalRec, errors.New(finalRec.Error)
	}
	return finalRec, nil
}

func hasCmd(name string) bool {
	_, err := exec.LookPath(name)
	return err == nil
}
