package runtime

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"
)

// BackendMode selects how Docker & Compose commands are executed on the host.
type BackendMode string

const (
	BackendNativeDocker  BackendMode = "docker"
	BackendWSLDistro     BackendMode = "wsl-native"
	BackendDockerDesktop BackendMode = "docker-desktop"
	BackendLimaVM        BackendMode = "lima"
)

const (
	DefaultWSLDistroName = "OSCAR-Linux"
	DefaultLimaVMName    = "oscar-linux"
	DefaultComposeProj   = "oscar"
)

// Runner encapsulates physical release directory validation and cross-platform
// Docker / Compose execution with strict stdin detachment (`</dev/null`).
type Runner struct {
	ReleaseDir  string
	Backend     BackendMode
	WSLDistro   string
	LimaVM      string
	ProjectName string
	// ExecOverride allows unit tests to intercept command invocations deterministically.
	ExecOverride func(ctx context.Context, name string, args []string, stdin io.Reader) (string, string, int, error)
	// ExecEnvOverride optionally intercepts command invocations along with the resolved environment slice.
	ExecEnvOverride func(ctx context.Context, name string, args []string, stdin io.Reader, env []string) (string, string, int, error)
}

// NewRunner resolves the physical release directory (rejecting symlinked release paths)
// and detects the optimal container runtime backend for the current OS (reading
// C:\ProgramData\OSCAR\runtime.json on Windows when present).
func NewRunner(releaseDir string, requested BackendMode) (*Runner, error) {
	return NewRunnerWithManifest(releaseDir, requested, "")
}

// NewRunnerWithManifest is identical to NewRunner but accepts an explicit Windows
// runtime.json manifest path for deterministic cross-OS testing.
func NewRunnerWithManifest(releaseDir string, requested BackendMode, manifestPath string) (*Runner, error) {
	phys, err := ResolvePhysicalReleaseDir(releaseDir)
	if err != nil {
		return nil, err
	}
	distro := DefaultWSLDistroName
	mode := requested
	if mode == "" || mode == "auto" {
		mode, distro = DetectBackendWithManifest(manifestPath)
	} else if mode == BackendWSLDistro {
		if m, merr := LoadWindowsRuntimeManifest(manifestPath); merr == nil && m.ManifestPresent && m.WSLDistro != "" {
			distro = m.WSLDistro
		}
	}
	return &Runner{
		ReleaseDir:  phys,
		Backend:     mode,
		WSLDistro:   distro,
		LimaVM:      DefaultLimaVMName,
		ProjectName: DefaultComposeProj,
	}, nil
}

// ResolvePhysicalReleaseDir verifies the directory exists, contains no symlink
// terminal segment, and returns its canonical physical path.
func ResolvePhysicalReleaseDir(dir string) (string, error) {
	if strings.TrimSpace(dir) == "" {
		wd, err := os.Getwd()
		if err != nil {
			return "", err
		}
		dir = wd
	}
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", err
	}
	fi, err := os.Lstat(abs)
	if err != nil {
		return "", fmt.Errorf("release directory %s: %w", abs, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("refusing symlinked release directory: %s", abs)
	}
	if !fi.IsDir() {
		return "", fmt.Errorf("release path is not a directory: %s", abs)
	}
	real, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", err
	}
	return real, nil
}

// DetectBackend chooses the default container runtime for the current OS.
func DetectBackend() BackendMode {
	mode, _ := DetectBackendWithManifest("")
	return mode
}

// DetectBackendWithManifest resolves the container runtime and WSL distro name.
// When an explicit manifestPath (or OSCAR_RUNTIME_MANIFEST_PATH / Windows
// C:\ProgramData\OSCAR\runtime.json) is present, it takes strict precedence over
// live wsl.exe probing so stopped-stack queries never cold-start WSL 2.
func DetectBackendWithManifest(manifestPath string) (BackendMode, string) {
	if manifestPath != "" || strings.TrimSpace(os.Getenv("OSCAR_RUNTIME_MANIFEST_PATH")) != "" || runtime.GOOS == "windows" {
		if m, err := LoadWindowsRuntimeManifest(manifestPath); err == nil && m.ManifestPresent {
			return m.Runtime, m.WSLDistro
		}
	}
	switch runtime.GOOS {
	case "windows":
		if HasWSLDistro(DefaultWSLDistroName) {
			return BackendWSLDistro, DefaultWSLDistroName
		}
		return BackendDockerDesktop, DefaultWSLDistroName
	case "darwin":
		if _, err := exec.LookPath("limactl"); err == nil {
			return BackendLimaVM, DefaultWSLDistroName
		}
		for _, cand := range []string{"/opt/homebrew/bin/limactl", "/usr/local/bin/limactl"} {
			if fi, err := os.Stat(cand); err == nil && !fi.IsDir() && fi.Mode().Perm()&0o111 != 0 {
				return BackendLimaVM, DefaultWSLDistroName
			}
		}
		return BackendNativeDocker, DefaultWSLDistroName
	default:
		return BackendNativeDocker, DefaultWSLDistroName
	}
}

// HasWSLDistro checks whether a named WSL 2 distribution exists on Windows.
func HasWSLDistro(name string) bool {
	if runtime.GOOS != "windows" {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "wsl.exe", "-l", "-q").Output()
	if err != nil {
		return false
	}
	// Strip UTF-16LE null bytes emitted by wsl.exe
	clean := strings.ReplaceAll(string(out), "\x00", "")
	for _, line := range strings.Split(clean, "\n") {
		if strings.EqualFold(strings.TrimSpace(line), name) {
			return true
		}
	}
	return false
}

// RunDocker executes a `docker` CLI command via the active runtime backend.
// Stdin is ALWAYS detached (nil -> /dev/null) unless stdin != nil.
func (r *Runner) RunDocker(ctx context.Context, stdin io.Reader, args ...string) (string, string, error) {
	return r.RunDockerWithEnv(ctx, nil, stdin, args...)
}

// RunDockerWithEnv executes a `docker` CLI command with optional extra environment
// variables (for example DOCKER_BUILDKIT=0 on Windows Docker Desktop fallback)
// without mutating the process environment.
func (r *Runner) RunDockerWithEnv(ctx context.Context, extraEnv map[string]string, stdin io.Reader, args ...string) (string, string, error) {
	effArgs := args
	if r.Backend == BackendWSLDistro {
		effArgs = ConvertDockerArgsForWsl(args)
	}
	var env []string
	if detectDockerSubcommand(args) == "compose" {
		env = appendExtraEnv(sanitizedComposeEnv(os.Environ()), extraEnv)
	} else if len(extraEnv) > 0 {
		env = appendExtraEnv(os.Environ(), extraEnv)
	}
	name, fullArgs := r.wrapCommand("docker", effArgs...)
	if r.Backend == BackendWSLDistro && len(extraEnv) > 0 {
		// Pass extraEnv inside WSL via `env KEY=VAL ... docker ...`
		keys := make([]string, 0, len(extraEnv))
		for k := range extraEnv {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		wslArgs := []string{"-d", r.effectiveWSLDistro(), "-u", "root", "--", "env"}
		for _, k := range keys {
			wslArgs = append(wslArgs, k+"="+extraEnv[k])
		}
		wslArgs = append(wslArgs, "docker")
		wslArgs = append(wslArgs, effArgs...)
		name, fullArgs = "wsl.exe", wslArgs
	}
	stdout, stderr, code, err := r.execWithEnv(ctx, name, fullArgs, stdin, env)
	if err != nil || code != 0 {
		if err == nil {
			err = fmt.Errorf("docker %s exited with status %d: %s", strings.Join(args, " "), code, strings.TrimSpace(stderr))
		}
		return stdout, stderr, err
	}
	return stdout, stderr, nil
}

// BuildComposeInvocation resolves the final binary, arguments, and sanitized environment
// for a Docker Compose call — including dynamic compose.tunnel.yaml + OSCAR_WEBAUTHN_RP_ID
// overlay parity (oscar-setup.{sh,ps1}) and Windows wsl-native .env path translation
// (Get-WslComposeEnvOverrides in oscar-windows-runtime.ps1).
func (r *Runner) BuildComposeInvocation(composeFiles []string, args ...string) (string, []string, []string) {
	return r.BuildComposeInvocationWithEnv(composeFiles, nil, args...)
}

// BuildComposeInvocationWithEnv is BuildComposeInvocation with explicit extra environment
// overrides merged AFTER sanitizedComposeEnv and forwarded into WSLComposeEnvOverrides
// (required for explicit compose.tunnel.yaml invocations such as remote-access).
func (r *Runner) BuildComposeInvocationWithEnv(composeFiles []string, extraEnv map[string]string, args ...string) (string, []string, []string) {
	ov := ResolveTunnelComposeOverlay(r.ReleaseDir, composeFiles, args)
	effFiles := append([]string(nil), composeFiles...)
	if len(effFiles) == 0 {
		effFiles = []string{"compose.yaml"}
	}
	if ov.AttachComposeFile {
		effFiles = append(effFiles, "compose.tunnel.yaml")
	}
	effArgs := append([]string(nil), args...)
	if ov.AppendCoreServices {
		effArgs = append(effArgs, "postgres", "oscar", "gateway")
	}

	mergedExtra := make(map[string]string, len(ov.ExtraEnv)+len(extraEnv))
	for k, v := range ov.ExtraEnv {
		mergedExtra[k] = v
	}
	for k, v := range extraEnv {
		mergedExtra[k] = v
	}

	rawDockerArgs := r.buildRawComposeArgs(effFiles, effArgs...)
	hostEnv := appendExtraEnv(sanitizedComposeEnv(os.Environ()), mergedExtra)

	if r.Backend == BackendWSLDistro {
		overrides := WSLComposeEnvOverrides(rawDockerArgs, mergedExtra)
		translated := ConvertDockerArgsForWsl(rawDockerArgs)
		wslArgs := []string{"-d", r.effectiveWSLDistro(), "-u", "root", "--"}
		if len(overrides) > 0 {
			wslArgs = append(wslArgs, "env")
			wslArgs = append(wslArgs, overrides...)
		}
		wslArgs = append(wslArgs, "docker")
		wslArgs = append(wslArgs, translated...)
		return "wsl.exe", wslArgs, hostEnv
	}
	name, fullArgs := r.wrapCommand("docker", rawDockerArgs...)
	return name, fullArgs, hostEnv
}

// Compose runs `docker compose -p <project> -f <composeFiles...> <args...>` inside ReleaseDir.
// Inherited COMPOSE_*, OSCAR_*, and TUNNEL_* caller env vars are stripped so shell overrides
// cannot hijack Compose (matching oscar-setup.sh:1683-1688).
// All compose exec -T calls without an explicit stdin stream automatically detach stdin.
func (r *Runner) Compose(ctx context.Context, composeFiles []string, stdin io.Reader, args ...string) (string, string, error) {
	return r.ComposeWithEnv(ctx, composeFiles, nil, stdin, args...)
}

// ComposeWithEnv runs `docker compose` with explicit sanitized extraEnv overrides.
func (r *Runner) ComposeWithEnv(ctx context.Context, composeFiles []string, extraEnv map[string]string, stdin io.Reader, args ...string) (string, string, error) {
	name, fullArgs, env := r.BuildComposeInvocationWithEnv(composeFiles, extraEnv, args...)
	stdout, stderr, code, err := r.execWithEnv(ctx, name, fullArgs, stdin, env)
	if err != nil || code != 0 {
		if err == nil {
			err = fmt.Errorf("%s %s exited with status %d: %s", name, strings.Join(fullArgs, " "), code, strings.TrimSpace(stderr))
		}
		return stdout, stderr, err
	}
	return stdout, stderr, nil
}

func (r *Runner) buildRawComposeArgs(composeFiles []string, args ...string) []string {
	cArgs := []string{"compose", "--project-name", r.ProjectName}
	for _, cf := range composeFiles {
		if !filepath.IsAbs(cf) && !winDriveSlashRe.MatchString(cf) {
			cf = filepath.Join(r.ReleaseDir, cf)
		}
		cArgs = append(cArgs, "-f", cf)
	}
	envPath := filepath.Join(r.ReleaseDir, ".env")
	if _, err := os.Stat(envPath); err == nil {
		cArgs = append(cArgs, "--env-file", envPath)
	}
	return append(cArgs, args...)
}

func (r *Runner) effectiveWSLDistro() string {
	if strings.TrimSpace(r.WSLDistro) != "" {
		return r.WSLDistro
	}
	return DefaultWSLDistroName
}

func appendExtraEnv(base []string, extra map[string]string) []string {
	if len(extra) == 0 {
		return base
	}
	keys := make([]string, 0, len(extra))
	for k := range extra {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := append([]string(nil), base...)
	for _, k := range keys {
		out = append(out, k+"="+extra[k])
	}
	return out
}

// ComposeExec runs `docker compose exec -T <service> <cmd...>` with stdin strictly detached (/dev/null)
// unless stdin is explicitly passed, preventing SIGTTIN/loop-stdin stalls!
func (r *Runner) ComposeExec(ctx context.Context, service string, stdin io.Reader, cmdArgs ...string) (string, string, error) {
	args := append([]string{"exec", "-T", service}, cmdArgs...)
	return r.Compose(ctx, nil, stdin, args...)
}

// ComposeStreaming runs `docker compose` streaming directly to stdout/stderr (for `logs --follow`).
func (r *Runner) ComposeStreaming(ctx context.Context, composeFiles []string, stdout, stderr io.Writer, args ...string) error {
	return r.ComposeStreamingWithEnv(ctx, composeFiles, nil, stdout, stderr, args...)
}

// ComposeStreamingWithEnv runs `docker compose` with explicit extraEnv overrides, streaming to stdout/stderr.
func (r *Runner) ComposeStreamingWithEnv(ctx context.Context, composeFiles []string, extraEnv map[string]string, stdout, stderr io.Writer, args ...string) error {
	name, fullArgs, env := r.BuildComposeInvocationWithEnv(composeFiles, extraEnv, args...)
	if r.ExecOverride != nil {
		outStr, errStr, code, err := r.ExecOverride(ctx, name, fullArgs, nil)
		if stdout != nil && outStr != "" {
			_, _ = io.WriteString(stdout, outStr)
		}
		if stderr != nil && errStr != "" {
			_, _ = io.WriteString(stderr, errStr)
		}
		if err != nil {
			return err
		}
		if code != 0 {
			return fmt.Errorf("%s %s exited with status %d", name, strings.Join(fullArgs, " "), code)
		}
		return nil
	}
	cmd := exec.CommandContext(ctx, name, fullArgs...)
	cmd.Dir = r.ReleaseDir
	cmd.Env = env
	cmd.Stdin = nil
	cmd.Stdout = stdout
	cmd.Stderr = stderr
	return cmd.Run()
}

// sanitizedComposeEnv strips inherited COMPOSE_*, OSCAR_*, and TUNNEL_* caller variables
// so shell exports cannot silently override compose.yaml or --env-file .env.
func sanitizedComposeEnv(environ []string) []string {
	blocked := map[string]bool{
		"COMPOSE_FILE":         true,
		"COMPOSE_PROJECT_NAME": true,
		"COMPOSE_ENV_FILES":    true,
		"COMPOSE_PROFILES":     true,
		"TUNNEL_DOMAIN":        true,
		"TUNNEL_SERVICE":       true,
		"TUNNEL_LOGIN_URL":     true,
		"TUNNEL_AUTH_KEY_FILE": true,
		"TUNNEL_STATE_DIR":     true,
	}
	out := make([]string, 0, len(environ))
	for _, entry := range environ {
		k, _, _ := strings.Cut(entry, "=")
		uk := strings.ToUpper(strings.TrimSpace(k))
		if blocked[uk] || strings.HasPrefix(uk, "OSCAR_") {
			continue
		}
		out = append(out, entry)
	}
	return out
}

func (r *Runner) wrapCommand(bin string, args ...string) (string, []string) {
	switch r.Backend {
	case BackendWSLDistro:
		wslArgs := append([]string{"-d", r.effectiveWSLDistro(), "-u", "root", "--", bin}, args...)
		return "wsl.exe", wslArgs
	case BackendLimaVM:
		limaArgs := append([]string{"shell", r.LimaVM, "--", bin}, args...)
		return "limactl", limaArgs
	default:
		return bin, args
	}
}

func (r *Runner) exec(ctx context.Context, name string, args []string, stdin io.Reader) (string, string, int, error) {
	return r.execWithEnv(ctx, name, args, stdin, nil)
}

func (r *Runner) execWithEnv(ctx context.Context, name string, args []string, stdin io.Reader, env []string) (string, string, int, error) {
	if r.ExecEnvOverride != nil {
		return r.ExecEnvOverride(ctx, name, args, stdin, env)
	}
	if r.ExecOverride != nil {
		return r.ExecOverride(ctx, name, args, stdin)
	}
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Dir = r.ReleaseDir
	if env != nil {
		cmd.Env = env
	}
	// CRITICAL INVARIANT: never inherit parent TTY stdin for non-interactive container calls.
	if stdin != nil {
		cmd.Stdin = stdin
	} else {
		cmd.Stdin = nil
	}
	var outBuf, errBuf bytes.Buffer
	cmd.Stdout = &outBuf
	cmd.Stderr = &errBuf
	err := cmd.Run()
	code := 0
	if err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			code = ee.ExitCode()
		} else {
			code = -1
		}
	}
	return outBuf.String(), errBuf.String(), code, err
}

// DeployLock guards mutating host operations (backup, restore, upgrade, archive purge)
// via an exclusive O_CREATE|O_EXCL PID lock file with stale-PID recovery.
type DeployLock struct {
	path string
}

// AcquireDeployLock acquires an exclusive host deployment lock inside lockDir.
func AcquireDeployLock(lockDir, lockName string, waitTimeout time.Duration) (*DeployLock, error) {
	if err := os.MkdirAll(lockDir, 0o700); err != nil {
		return nil, err
	}
	lockPath := filepath.Join(lockDir, lockName+".lock")
	deadline := time.Now().Add(waitTimeout)
	for {
		f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
		if err == nil {
			_, _ = fmt.Fprintf(f, "%d\n%s\n", os.Getpid(), time.Now().UTC().Format(time.RFC3339))
			_ = f.Close()
			return &DeployLock{path: lockPath}, nil
		}
		if !errors.Is(err, os.ErrExist) {
			return nil, err
		}
		// Check if lock holder PID is stale (dead process or older than 24h)
		if isLockStale(lockPath) {
			_ = os.Remove(lockPath)
			continue
		}
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("deployment lock %s is held by another OSCAR operation", lockPath)
		}
		time.Sleep(150 * time.Millisecond)
	}
}

// Release frees the deployment lock.
func (l *DeployLock) Release() {
	if l != nil && l.path != "" {
		_ = os.Remove(l.path)
	}
}

func isLockStale(path string) bool {
	fi, err := os.Stat(path)
	if err != nil {
		return false
	}
	if time.Since(fi.ModTime()) > 24*time.Hour {
		return true
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(lines) == 0 {
		return true
	}
	pid, err := strconv.Atoi(strings.TrimSpace(lines[0]))
	if err != nil || pid <= 0 {
		return true
	}
	return !isProcessAlive(pid)
}
