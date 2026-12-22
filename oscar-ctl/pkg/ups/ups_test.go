package ups

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestUPSSimulateAndControlledShutdown(t *testing.T) {
	dir := t.TempDir()
	r, err := runtime.NewRunner(dir, runtime.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	var calls []string
	r.ExecOverride = func(_ context.Context, name string, args []string, stdin io.Reader) (string, string, int, error) {
		if stdin != nil {
			t.Fatalf("expected nil stdin on UPS shutdown docker call")
		}
		calls = append(calls, name+" "+strings.Join(args, " "))
		return "", "", 0, nil
	}
	mgr := NewManager(dir, r)

	snap, err := mgr.Simulate("ON_BATTERY")
	if err != nil || !snap.OnBattery || snap.Status != "ON_BATTERY" {
		t.Fatalf("Simulate ON_BATTERY failed: %+v err=%v", snap, err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "ups", "status.json"))
	if err != nil {
		t.Fatal(err)
	}
	var parsed StatusSnapshot
	if err := json.Unmarshal(raw, &parsed); err != nil || parsed.SchemaVersion != 1 {
		t.Fatalf("invalid status.json: %s", string(raw))
	}

	// Dry-run does not call docker
	plan, err := mgr.ControlledShutdown(context.Background(), true)
	if err != nil || len(plan) != 6 || len(calls) != 0 {
		t.Fatalf("unexpected dry-run result: len(plan)=%d len(calls)=%d err=%v", len(plan), len(calls), err)
	}

	// Live controlled shutdown publishes SHUTTING_DOWN and executes ordered stops + PG CHECKPOINT
	if _, err := mgr.ControlledShutdown(context.Background(), false); err != nil {
		t.Fatalf("ControlledShutdown failed: %v", err)
	}
	after := mgr.ReadStatus()
	if after.Status != "SHUTTING_DOWN" || !after.ShutdownInProgress {
		t.Fatalf("expected SHUTTING_DOWN snapshot, got %+v", after)
	}
	joined := strings.Join(calls, "\n")
	if !strings.Contains(joined, "stop oscar") ||
		!strings.Contains(joined, "CHECKPOINT;") ||
		!strings.Contains(joined, "--username oscar_bootstrap --dbname gis") ||
		!strings.Contains(joined, "/run/secrets/postgres_bootstrap_password") ||
		strings.Contains(joined, "-U oscar") ||
		!strings.Contains(joined, "stop postgres") {
		t.Fatalf("missing or unsafe ordered shutdown steps in docker calls:\n%s", joined)
	}
}
