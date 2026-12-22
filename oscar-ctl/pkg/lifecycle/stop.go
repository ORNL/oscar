package lifecycle

import (
	"context"
	"errors"
	"fmt"
	"os"
	goruntime "runtime"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/remoteaccess"
	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// Stop performs an ordered graceful OSCAR deployment stop (matching
// oscar-setup.sh:1726-1740,2544-2548 and oscar-setup.ps1:1773-1815,3337-3342):
//  1. Stop optional Headscale/WireGuard tunnel sidecar (PR #244 label filter)
//  2. Stop gateway
//  3. Stop oscar (45s grace while postgres stays running so writers drain cleanly)
//  4. Stop postgres (60s grace)
//  5. Sweep any remaining running containers with label com.docker.compose.project=oscar (PR #244)
//  6. On Windows wsl-native: pause OSCAR-WSL-BootStart keepalive & write wsl-keepalive.paused
//
// Persistent application and database volumes are never removed, and oscar-sandbox /
// oscar-rpm-proxy are intentionally left untouched.
func (m *Manager) Stop(ctx context.Context) error {
	if err := m.AssertAdmin(); err != nil {
		return err
	}
	if err := m.AssertSupportedHost(); err != nil {
		return err
	}
	if err := m.assertDockerReady(ctx); err != nil {
		return err
	}
	if err := m.AssertDeploymentPathsSafe(); err != nil {
		return err
	}
	if !m.IsConfigured() {
		return errors.New("OSCAR is not initialized in this release directory; run 'oscar init' first")
	}
	if err := m.AssertManagedEnvironmentBindings(); err != nil {
		return err
	}

	// 1. Best-effort stop optional Headscale/WireGuard tunnel sidecar
	if !isTestModeSuppressed("OSCAR_REMOTE_ACCESS_TEST_ALLOW") {
		raMgr := remoteaccess.NewManager(m.Runner.ReleaseDir, m.Runner)
		_ = raMgr.StopIfEnabled(ctx)
	}

	// 2-4. Strictly ordered one-service-at-a-time compose stop (NEVER compose down or multi-service stop)
	for _, svc := range []string{"gateway", "oscar", "postgres"} {
		if _, stderr, err := m.Runner.Compose(ctx, nil, nil, "stop", svc); err != nil {
			return fmt.Errorf("failed to stop service %s: %w (%s)", svc, err, strings.TrimSpace(stderr))
		}
	}

	// 5. PR #244 safety sweep: stop any remaining running container under compose project "oscar"
	if !isTestModeSuppressed("OSCAR_STOP_PROJECT_SWEEP_TEST_ALLOW") {
		m.stopRemainingProjectContainers(ctx)
	}

	// 6. Windows wsl-native keepalive pause so OSCAR-WSL-BootStart doesn't immediately restart WSL
	if goruntime.GOOS == "windows" && m.Runner.Backend == runtime.BackendWSLDistro {
		if err := StopWslKeepalive(ctx, true); err != nil {
			return fmt.Errorf("failed to pause Windows WSL keepalive: %w", err)
		}
	}

	return nil
}

func (m *Manager) stopRemainingProjectContainers(ctx context.Context) {
	if m.Runner == nil {
		return
	}
	sctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	out, _, err := m.Runner.RunDocker(
		sctx, nil,
		"ps", "-q",
		"--filter", "label=com.docker.compose.project=oscar",
		"--filter", "status=running",
	)
	if err != nil {
		return
	}
	var ids []string
	for _, line := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
		if id := strings.TrimSpace(line); id != "" {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return
	}
	stopArgs := append([]string{"stop"}, ids...)
	_, _, _ = m.Runner.RunDocker(sctx, nil, stopArgs...)
}

func (m *Manager) assertDockerReady(ctx context.Context) error {
	if m.Runner == nil {
		return errors.New("container runtime runner is not initialized")
	}
	dctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if _, stderr, err := m.Runner.RunDocker(dctx, nil, "info", "--format", "{{.ServerVersion}}"); err != nil {
		return fmt.Errorf("Docker daemon is not ready: %w (%s)", err, strings.TrimSpace(stderr))
	}
	return nil
}

func isTestModeSuppressed(allowEnvKey string) bool {
	return os.Getenv("OSCAR_STORAGE_TEST_MODE") == "1" && os.Getenv(allowEnvKey) != "1"
}
