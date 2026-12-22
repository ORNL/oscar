package lifecycle

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/user"
	"regexp"
	goruntime "runtime"
	"strings"
)

var resetUserRe = regexp.MustCompile(`^[A-Za-z0-9._@-]{2,64}$`)

// ResetPasswordOptions configures `oscar-ctl reset-admin-password`.
type ResetPasswordOptions struct {
	User          string // default "admin"
	PasswordStdin bool
	MustChange    bool
	// Optional overrides for deterministic unit tests (nil uses os.Stdin / os.Stderr).
	Stdin  io.Reader
	Stderr io.Writer
}

// ResetPasswordResult summarizes the BreakGlassAdminResetTool execution.
type ResetPasswordResult struct {
	User            string `json:"user"`
	Mode            string `json:"mode"`
	RevokedSessions int    `json:"revokedSessions"`
	Actor           string `json:"actor"`
}

// CheckResetPasswordArgvSecurity enforces PR #62 fail-fast rejection of plaintext password
// flags on process argv (--password, --new-password, -Password, etc.).
func CheckResetPasswordArgvSecurity(rawArgs []string) error {
	for _, a := range rawArgs {
		k := strings.ToLower(strings.TrimSpace(a))
		if idx := strings.IndexByte(k, '='); idx >= 0 {
			k = k[:idx]
		}
		switch k {
		case "--password", "-password", "--new-password", "-new-password", "-newpassword", "--admin-password", "-admin-password", "-adminpassword":
			return errors.New("passing a password on the command line is prohibited for security; prompt interactively on a TTY or pipe via --password-stdin")
		}
	}
	return nil
}

// ResetAdminPassword performs break-glass local OSCAR account password recovery via
// org.sensorhub.impl.security.session.BreakGlassAdminResetTool (apply-live -> apply-offline),
// matching oscar-setup.sh:2702-2774 and oscar-setup.ps1 (PR #62 a646a3f / PR #124 3a7f3a3).
func (m *Manager) ResetAdminPassword(ctx context.Context, opts ResetPasswordOptions) (*ResetPasswordResult, error) {
	if err := m.AssertAdmin(); err != nil {
		return nil, err
	}
	if err := m.AssertSupportedHost(); err != nil {
		return nil, err
	}
	if err := m.AssertDeploymentPathsSafe(); err != nil {
		return nil, err
	}
	if !m.IsBaseConfigured() {
		return nil, errors.New("run init before resetting an OSCAR account password")
	}

	targetUser := strings.TrimSpace(opts.User)
	if targetUser == "" {
		targetUser = "admin"
	}
	if !resetUserRe.MatchString(targetUser) {
		return nil, fmt.Errorf("invalid --user value: %s", targetUser)
	}
	if strings.HasPrefix(strings.ToLower(targetUser), "svc-fed-") {
		return nil, fmt.Errorf("cannot reset password on federation service user: %s", targetUser)
	}

	stdin := opts.Stdin
	if stdin == nil {
		stdin = os.Stdin
	}
	stderr := opts.Stderr
	if stderr == nil {
		stderr = os.Stderr
	}

	newPW, err := readBreakGlassPassword(targetUser, opts.PasswordStdin, stdin, stderr)
	if err != nil {
		return nil, err
	}

	if err := m.AssertDeploymentVolumeOwnership(ctx); err != nil {
		return nil, err
	}

	actor := resolveBreakGlassActor()
	toolArgs := []string{"--state-dir", "/var/lib/oscar", "--user", targetUser, "--actor", actor}
	if opts.MustChange {
		toolArgs = append(toolArgs, "--must-change")
	}

	runOffline := func() (string, error) {
		imageRef := m.oscarImageRef()
		if _, _, ierr := m.Runner.RunDocker(ctx, nil, "image", "inspect", imageRef); ierr != nil {
			return "", fmt.Errorf("OSCAR container image %s is not loaded", imageRef)
		}
		args := []string{
			"run", "--rm", "--interactive",
			"--network", "none",
			"--cap-drop", "ALL",
			"--security-opt", "no-new-privileges",
			"--tmpfs", "/tmp:rw,noexec,nosuid,nodev",
			"--workdir", "/var/lib/oscar",
			"--user", "10001:10001",
			"--entrypoint", "java",
			"--volume", "oscar_oscar_state:/var/lib/oscar",
			imageRef,
			"-classpath", "/opt/oscar/lib/*",
			"org.sensorhub.impl.security.session.BreakGlassAdminResetTool",
			"apply-offline",
		}
		args = append(args, toolArgs...)
		out, errOut, derr := m.Runner.RunDocker(ctx, strings.NewReader(newPW+"\n"), args...)
		if derr != nil {
			detail := strings.TrimSpace(errOut)
			if detail != "" {
				return "", fmt.Errorf("break-glass offline password reset failed: %s", detail)
			}
			return "", fmt.Errorf("break-glass offline password reset failed: %w", derr)
		}
		return out, nil
	}

	var receiptRaw string
	if m.isOscarRunning(ctx) {
		liveArgs := append([]string{
			"java", "-classpath", "/opt/oscar/lib/*",
			"org.sensorhub.impl.security.session.BreakGlassAdminResetTool",
			"apply-live",
		}, toolArgs...)
		out, _, liveErr := m.Runner.ComposeExec(ctx, "oscar", strings.NewReader(newPW+"\n"), liveArgs...)
		if liveErr == nil {
			receiptRaw = out
		} else if !m.isOscarRunning(ctx) {
			// Race-safe fallback: container stopped between ps check and apply-live.
			receiptRaw, err = runOffline()
			if err != nil {
				return nil, err
			}
		} else {
			return nil, errors.New("break-glass live password reset failed (inspect oscar container logs or stop OSCAR and retry)")
		}
	} else {
		receiptRaw, err = runOffline()
		if err != nil {
			return nil, err
		}
	}

	m.HardenRuntimeConfigPermissions(ctx)
	emitBreakGlassAuditEvent(targetUser, actor)

	mode := "applied"
	revoked := 0
	var parsed struct {
		Mode            string `json:"mode"`
		RevokedSessions int    `json:"revokedSessions"`
	}
	if start := strings.IndexByte(receiptRaw, '{'); start >= 0 {
		if end := strings.LastIndexByte(receiptRaw, '}'); end > start {
			if json.Unmarshal([]byte(receiptRaw[start:end+1]), &parsed) == nil {
				if strings.TrimSpace(parsed.Mode) != "" {
					mode = strings.TrimSpace(parsed.Mode)
				}
				revoked = parsed.RevokedSessions
			}
		}
	}

	return &ResetPasswordResult{
		User:            targetUser,
		Mode:            mode,
		RevokedSessions: revoked,
		Actor:           actor,
	}, nil
}

func (m *Manager) isOscarRunning(ctx context.Context) bool {
	if m.Runner == nil {
		return false
	}
	out, _, err := m.Runner.Compose(ctx, nil, nil, "ps", "--status", "running", "oscar")
	return err == nil && strings.Contains(out, "oscar")
}

func readBreakGlassPassword(targetUser string, fromStdin bool, stdin io.Reader, stderr io.Writer) (string, error) {
	if fromStdin {
		br := bufio.NewReader(stdin)
		line, err := br.ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			return "", fmt.Errorf("failed reading password from stdin: %w", err)
		}
		pw := strings.TrimRight(line, "\r\n")
		if pw == "" {
			return "", errors.New("no password supplied on standard input")
		}
		if len(pw) < 14 {
			return "", errors.New("break-glass password must contain at least 14 characters")
		}
		return pw, nil
	}

	f, ok := stdin.(*os.File)
	if !ok || !isTerminalFile(f) {
		return "", errors.New("standard input is not a terminal; prompt interactively on a TTY or pass --password-stdin")
	}
	fmt.Fprintf(stderr, "Break-glass local password recovery for OSCAR user '%s' (>= 14 characters; input is hidden).\n", targetUser)
	for {
		fmt.Fprintf(stderr, "New password for '%s': ", targetUser)
		pw1, err := readHiddenLineTTY(f)
		fmt.Fprintln(stderr)
		if err != nil {
			return "", err
		}
		fmt.Fprintf(stderr, "Confirm password for '%s': ", targetUser)
		pw2, err := readHiddenLineTTY(f)
		fmt.Fprintln(stderr)
		if err != nil {
			return "", err
		}
		if len(pw1) < 14 {
			fmt.Fprintln(stderr, "Use at least 14 characters.")
			continue
		}
		if pw1 != pw2 {
			fmt.Fprintln(stderr, "Passwords do not match.")
			continue
		}
		return pw1, nil
	}
}

func resolveBreakGlassActor() string {
	host, _ := os.Hostname()
	if idx := strings.IndexByte(host, '.'); idx > 0 {
		host = host[:idx]
	}
	if host == "" {
		if goruntime.GOOS == "windows" {
			host = "windows-host"
		} else {
			host = "linux-host"
		}
	}
	if sudoUser := strings.TrimSpace(os.Getenv("SUDO_USER")); sudoUser != "" {
		return "sudo:" + sudoUser + "@" + host
	}
	if u, err := user.Current(); err == nil && strings.TrimSpace(u.Username) != "" {
		return u.Username + "@" + host
	}
	if goruntime.GOOS == "windows" {
		return "administrator@" + host
	}
	return "root@" + host
}
