package lifecycle

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
)

// LogsOptions configures `oscar-ctl logs`.
type LogsOptions struct {
	Service string // "" | "all" | "oscar" | "postgres" | "gateway"
	Tail    int    // 1..10000 (default 200)
	Follow  bool
}

// Logs streams container logs matching `oscar-setup.{sh,ps1} logs`.
func (m *Manager) Logs(ctx context.Context, opts LogsOptions, stdout, stderr io.Writer) error {
	if err := m.AssertSupportedHost(); err != nil {
		return err
	}
	if err := m.AssertDeploymentPathsSafe(); err != nil {
		return err
	}
	if !m.IsConfigured() {
		return errors.New("run init before viewing OSCAR logs")
	}
	if err := m.AssertManagedEnvironmentBindings(); err != nil {
		return err
	}

	svc := strings.ToLower(strings.TrimSpace(opts.Service))
	switch svc {
	case "", "all", "oscar", "postgres", "gateway":
	default:
		return fmt.Errorf("invalid --service %q (expected all, oscar, postgres, or gateway)", opts.Service)
	}

	tail := opts.Tail
	if tail == 0 {
		tail = 200
	}
	if tail < 1 || tail > 10000 {
		return fmt.Errorf("--tail must be between 1 and 10000 (got %d)", opts.Tail)
	}

	args := []string{"logs", "--tail", strconv.Itoa(tail)}
	if opts.Follow {
		args = append(args, "--follow")
	}
	if svc != "" && svc != "all" {
		args = append(args, svc)
	}
	return m.Runner.ComposeStreaming(ctx, nil, stdout, stderr, args...)
}
