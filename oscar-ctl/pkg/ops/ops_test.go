package ops

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

func TestOpsSandboxAcademyRPMProxyAndLimaConfig(t *testing.T) {
	dir := t.TempDir()
	r, err := oscarRt.NewRunner(dir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	var calls []string
	r.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		calls = append(calls, name+" "+strings.Join(args, " "))
		return "ok", "", 0, nil
	}
	ctrl := NewController(dir, r)

	if _, err := ctrl.Sandbox(context.Background(), "start"); err != nil {
		t.Fatal(err)
	}
	if _, err := ctrl.Sandbox(context.Background(), "stop"); err != nil {
		t.Fatal(err)
	}
	if len(calls) != 2 {
		t.Fatalf("expected 2 sandbox compose calls, got %d: %v", len(calls), calls)
	}
	for _, c := range calls {
		if !strings.Contains(c, "--project-name oscar-sandbox") {
			t.Fatalf("sandbox compose call MUST use --project-name oscar-sandbox, got: %s", c)
		}
		if strings.Contains(c, "--project-name oscar ") {
			t.Fatalf("sandbox compose call targeted production project 'oscar': %s", c)
		}
	}
	if msg, err := ctrl.Academy(context.Background(), "init", "standalone", 6); err != nil || !strings.Contains(msg, "maxSessions=6") {
		t.Fatalf("Academy init failed: %q err=%v", msg, err)
	}

	csvPath := filepath.Join(dir, "lanes.csv")
	_ = os.WriteFile(csvPath, []byte("lane,host,port\nLane-01,10.0.0.10,1601\nLane-02,10.0.0.11,1602\n"), 0o644)
	routes, err := ctrl.RPMProxyConfigure(csvPath, "port-map")
	if err != nil || len(routes) != 2 || routes[0].ListenPort != 16001 {
		t.Fatalf("RPMProxyConfigure failed: %+v err=%v", routes, err)
	}

	limaYAML := RenderLimaVMConfig(6, 16, 200)
	if !strings.Contains(limaYAML, "mounts: []") || !strings.Contains(limaYAML, `vmType: "vz"`) {
		t.Fatalf("Lima config violated isolation invariant:\n%s", limaYAML)
	}

	if _, err := IdentifyNICs(); err != nil {
		t.Fatalf("IdentifyNICs failed: %v", err)
	}
}
