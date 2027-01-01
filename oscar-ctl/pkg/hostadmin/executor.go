package hostadmin

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/hosthealth"
	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/remoteaccess"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	"github.com/ORNL/oscar/oscar-ctl/pkg/ups"
)

// ExecContext carries validated request metadata, ephemeral secrets, paths, and
// heartbeat/timeout hooks into an ActionExecutor.
type ExecContext struct {
	RequestID         string
	Action            string
	RequestedBy       string
	Params            *ValidatedParams
	EphemeralSecret   string
	ControlDir        string
	CancelFilePath    string
	ProgressFilePath  string
	Timeout           time.Duration
	HeartbeatInterval time.Duration
	OnHeartbeat       func()
}

// ExecOutcome holds the raw execution result before redaction, enrichment, and
// persistence by the broker.
type ExecOutcome struct {
	Output   string
	ExitCode int
	TimedOut bool
	Data     map[string]any
	Summary  string
}

// ActionExecutor executes a single strictly validated allowlisted host-admin action.
type ActionExecutor func(ctx context.Context, ec *ExecContext) (*ExecOutcome, error)

// ActionTimeout returns the exact per-action timeout matching oscar-host-admin.{sh,ps1},
// honoring OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC when set to a positive integer.
func ActionTimeout(action string, waitForIdleSeconds int) time.Duration {
	if raw := strings.TrimSpace(os.Getenv("OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			return time.Duration(n) * time.Second
		}
	}
	switch action {
	case "os-patch-apply":
		sec := 2400 + waitForIdleSeconds
		if sec < 2400 {
			sec = 2400
		}
		if sec > 6000 {
			sec = 6000
		}
		return time.Duration(sec) * time.Second
	case "wsl-vhdx-compact":
		sec := 2700 + waitForIdleSeconds
		if sec < 2700 {
			sec = 2700
		}
		if sec > 6300 {
			sec = 6300
		}
		return time.Duration(sec) * time.Second
	case "archive-verify":
		return 1800 * time.Second
	case "archive-status", "tls-refresh", "discover-devices", "remote-access-enroll", "os-patch-check", "host-check":
		return 300 * time.Second
	default:
		return 120 * time.Second
	}
}

// HeartbeatInterval returns the live busy heartbeat cadence during slow actions.
func HeartbeatInterval(action string) time.Duration {
	if action == "wsl-vhdx-compact" {
		return 3 * time.Second
	}
	if raw := strings.TrimSpace(os.Getenv("OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n >= 1 && n <= 60 {
			return time.Duration(n) * time.Second
		}
	}
	return 10 * time.Second
}

func cleanSubprocessEnv() []string {
	raw := os.Environ()
	out := make([]string, 0, len(raw))
	for _, kv := range raw {
		k, _, _ := strings.Cut(kv, "=")
		switch strings.ToUpper(k) {
		case "COMPOSE_FILE", "COMPOSE_PROJECT_NAME", "COMPOSE_ENV_FILES", "COMPOSE_PROFILES":
			continue
		}
		out = append(out, kv)
	}
	return out
}

func assertHostScriptSafe(relDir, scriptName string) (string, error) {
	if strings.ContainsAny(scriptName, `/\`) || strings.Contains(scriptName, "..") {
		return "", fmt.Errorf("unsafe host script name: %s", scriptName)
	}
	full := filepath.Join(relDir, scriptName)
	if err := oscarRt.CheckPathIsSafeFile(full); err != nil {
		return "", fmt.Errorf("host script missing or unsafe symlink: %s (%w)", scriptName, err)
	}
	fi, err := os.Lstat(full)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("host script missing or unsafe symlink: %s", scriptName)
	}
	return full, nil
}

func runAllowlistedScript(ctx context.Context, relDir, scriptName string, args []string, ec *ExecContext) (*ExecOutcome, error) {
	full, err := assertHostScriptSafe(relDir, scriptName)
	if err != nil {
		return &ExecOutcome{
			Output:   "ERROR: " + err.Error(),
			ExitCode: 1,
		}, nil
	}

	var bin string
	var argv []string
	if runtime.GOOS == "windows" {
		psExe := filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
		if _, statErr := os.Stat(psExe); statErr != nil {
			psExe = "powershell.exe"
		}
		bin = psExe
		argv = append([]string{"-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", full}, args...)
	} else {
		bin = "bash"
		argv = append([]string{full}, args...)
	}

	out, rc, timedOut, runErr := runManagedSubprocess(
		ctx,
		relDir,
		bin,
		argv,
		cleanSubprocessEnv(),
		ec.Timeout,
		ec.HeartbeatInterval,
		ec.OnHeartbeat,
	)
	if timedOut {
		timeoutSec := int(ec.Timeout / time.Second)
		msg := fmt.Sprintf("ERROR: Action '%s' timed out after %ds and was terminated.", ec.Action, timeoutSec)
		if strings.TrimSpace(out) != "" {
			out = strings.TrimRight(out, "\r\n") + "\n" + msg
		} else {
			out = msg
		}
		return &ExecOutcome{
			Output:   out,
			ExitCode: 124,
			TimedOut: true,
			Summary:  fmt.Sprintf("Action '%s' timed out after %ds.", ec.Action, timeoutSec),
		}, nil
	}
	if runErr != nil {
		if out != "" {
			out += "\n"
		}
		out += "ERROR: " + runErr.Error()
		return &ExecOutcome{
			Output:   out,
			ExitCode: 1,
		}, nil
	}
	return &ExecOutcome{
		Output:   out,
		ExitCode: rc,
	}, nil
}

func runWithHeartbeatLoop(ctx context.Context, timeout, hbInterval time.Duration, onHeartbeat func(), fn func(context.Context) (*ExecOutcome, error)) (*ExecOutcome, error) {
	tctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	if hbInterval <= 0 {
		hbInterval = 10 * time.Second
	}
	done := make(chan struct{})
	if onHeartbeat != nil {
		go func() {
			ticker := time.NewTicker(hbInterval)
			defer ticker.Stop()
			for {
				select {
				case <-done:
					return
				case <-tctx.Done():
					return
				case <-ticker.C:
					onHeartbeat()
				}
			}
		}()
	}
	res, err := fn(tctx)
	close(done)
	if tctx.Err() == context.DeadlineExceeded {
		timeoutSec := int(timeout / time.Second)
		out := ""
		if res != nil {
			out = res.Output
		}
		msg := fmt.Sprintf("ERROR: Action timed out after %ds and was terminated.", timeoutSec)
		if strings.TrimSpace(out) != "" {
			out = strings.TrimRight(out, "\r\n") + "\n" + msg
		} else {
			out = msg
		}
		return &ExecOutcome{
			Output:   out,
			ExitCode: 124,
			TimedOut: true,
			Summary:  fmt.Sprintf("Action timed out after %ds.", timeoutSec),
		}, nil
	}
	return res, err
}

// DefaultExecutor returns the production hybrid Wave 2A ActionExecutor:
//   - Native Go execution for Wave 1 + Wave 2B/2C ported operations (ups-status,
//     ups-dry-run, host-health-refresh snapshot/status, tls-refresh, container-logs,
//     remote-access-status, remote-access-enroll, and Windows discover-devices).
//   - Strict allowlisted direct-argv execution (zero shell interpolation, symlink-checked)
//     for kept native OS/storage/scheduler scripts (ups-configure/disable, archive-*,
//     host-check, Linux discover-devices, rpm-proxy-*, os-patch-*, wsl-vhdx-compact,
//     and host-health install when ensureInstalled=true).
func DefaultExecutor(relDir string, runner *oscarRt.Runner, lifecycleMgr *lifecycle.Manager) ActionExecutor {
	return func(ctx context.Context, ec *ExecContext) (*ExecOutcome, error) {
		vp := ec.Params
		r := runner
		if r == nil {
			if nr, err := oscarRt.NewRunner(relDir, "auto"); err == nil {
				r = nr
			}
		}

		switch ec.Action {
		case "ups-status":
			mgr := ups.NewManager(relDir, r)
			cfg, _, _ := mgr.LoadConfig()
			snap := mgr.ReadStatus()
			human := ups.FormatHumanStatus(snap, cfg)
			data := structToMap(snap)
			return &ExecOutcome{
				Output:   strings.TrimRight(human, "\n"),
				ExitCode: 0,
				Data:     data,
			}, nil

		case "ups-dry-run":
			mgr := ups.NewManager(relDir, r)
			plan, err := mgr.ControlledShutdown(ctx, ups.ShutdownOptions{DryRun: true})
			if err != nil {
				return &ExecOutcome{
					Output:   strings.Join(plan, "\n") + "\nERROR: " + err.Error(),
					ExitCode: 1,
				}, nil
			}
			return &ExecOutcome{
				Output:   strings.Join(plan, "\n"),
				ExitCode: 0,
			}, nil

		case "ups-configure":
			if runtime.GOOS == "windows" {
				args := []string{
					"configure",
					"-Driver", vp.UPSDriver,
					"-MinBatteryPct", strconv.Itoa(*vp.MinBatteryPct),
					"-MinRuntimeSeconds", strconv.Itoa(*vp.MinRuntimeSeconds),
					"-AutoShutdown", boolStr(*vp.AutoShutdown),
					"-PowerOffHost", boolStr(*vp.PowerOffHost),
				}
				if vp.UPSName != "" {
					args = append(args, "-Target", vp.UPSName)
				}
				return runAllowlistedScript(ctx, relDir, "oscar-ups.ps1", args, ec)
			}
			args := []string{
				"configure",
				"--driver", vp.UPSDriver,
				"--min-battery-pct", strconv.Itoa(*vp.MinBatteryPct),
				"--min-runtime-seconds", strconv.Itoa(*vp.MinRuntimeSeconds),
				"--auto-shutdown", boolStr(*vp.AutoShutdown),
				"--poweroff-host", boolStr(*vp.PowerOffHost),
			}
			if vp.UPSName != "" {
				args = append(args, "--target", vp.UPSName)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-ups.sh", args, ec)

		case "ups-disable":
			if runtime.GOOS == "windows" {
				return runAllowlistedScript(ctx, relDir, "oscar-ups.ps1", []string{"configure", "-Disable"}, ec)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-ups.sh", []string{"configure", "--disable"}, ec)

		case "tls-refresh":
			return runWithHeartbeatLoop(ctx, ec.Timeout, ec.HeartbeatInterval, ec.OnHeartbeat, func(tctx context.Context) (*ExecOutcome, error) {
				mgr := lifecycleMgr
				if mgr == nil {
					mode := oscarRt.BackendMode("auto")
					if r != nil {
						mode = r.Backend
					}
					var err error
					mgr, err = lifecycle.NewManager(relDir, mode)
					if err != nil {
						return &ExecOutcome{Output: "ERROR: " + err.Error(), ExitCode: 1}, nil
					}
					if runner != nil {
						mgr.Runner = runner
					}
				}
				// Browser bridge security invariant: RotateKey is ALWAYS false and hosts file is untouched.
				res, err := mgr.RefreshTLS(tctx, lifecycle.RefreshTLSOptions{
					ExtraSANs:      vp.SANList,
					RotateKey:      false,
					SkipHostsEntry: true,
				})
				if err != nil {
					return &ExecOutcome{Output: "ERROR: " + err.Error(), ExitCode: 1}, nil
				}
				sanOut := vp.SANList
				if sanOut == nil {
					sanOut = []string{}
				}
				data := map[string]any{
					"sanList":          sanOut,
					"hostname":         res.Hostname,
					"preservedCa":      res.PreservedCA,
					"gatewayRecreated": res.GatewayRecreated,
				}
				if res.Inspection != nil {
					data["spkiSha256"] = res.Inspection.SPKISHA256Base64
					data["notAfter"] = res.Inspection.NotAfter.Format(time.RFC3339)
					data["origin"] = res.Inspection.Origin
				}
				if len(res.Warnings) > 0 {
					data["warnings"] = res.Warnings
				}
				var lines []string
				for _, w := range res.Warnings {
					lines = append(lines, "WARNING: "+w)
				}
				if strings.TrimSpace(res.Message) != "" {
					lines = append(lines, res.Message)
				}
				return &ExecOutcome{
					Output:   strings.Join(lines, "\n"),
					ExitCode: 0,
					Data:     data,
				}, nil
			})

		case "host-health-refresh":
			var chunks []string
			if vp.EnsureInstalled {
				var res *ExecOutcome
				var err error
				if runtime.GOOS == "windows" {
					res, err = runAllowlistedScript(ctx, relDir, "oscar-host-health.ps1", []string{"install", "-Quiet"}, ec)
				} else {
					res, err = runAllowlistedScript(ctx, relDir, "oscar-host-health.sh", []string{"install", "--quiet"}, ec)
				}
				if err != nil {
					return &ExecOutcome{Output: "ERROR: " + err.Error(), ExitCode: 1}, nil
				}
				if res != nil {
					if strings.TrimSpace(res.Output) != "" {
						chunks = append(chunks, strings.TrimRight(res.Output, "\r\n"))
					}
					if res.ExitCode != 0 {
						return res, nil
					}
				}
			}
			collector := hosthealth.NewCollector(relDir)
			snap, err := collector.CollectAndPublish(ctx)
			if err != nil {
				chunks = append(chunks, "ERROR: "+err.Error())
				return &ExecOutcome{
					Output:   strings.Join(chunks, "\n"),
					ExitCode: 1,
				}, nil
			}
			human := hosthealth.FormatHumanStatus(snap, collector.StatusPath())
			chunks = append(chunks, strings.TrimRight(human, "\n"))
			return &ExecOutcome{
				Output:   strings.Join(chunks, "\n"),
				ExitCode: 0,
				Data:     structToMap(snap),
			}, nil

		case "container-logs":
			if r == nil {
				return &ExecOutcome{Output: "ERROR: container runtime unavailable for container-logs", ExitCode: 1}, nil
			}
			bin, argv, env := r.BuildComposeInvocation(
				[]string{"compose.yaml"},
				"logs", "--no-color", "--tail", strconv.Itoa(vp.LogTail), vp.LogService,
			)
			out, rc, timedOut, runErr := runManagedSubprocess(
				ctx,
				relDir,
				bin,
				argv,
				env,
				ec.Timeout,
				ec.HeartbeatInterval,
				ec.OnHeartbeat,
			)
			if timedOut {
				timeoutSec := int(ec.Timeout / time.Second)
				msg := fmt.Sprintf("ERROR: Action 'container-logs' timed out after %ds and was terminated.", timeoutSec)
				if strings.TrimSpace(out) != "" {
					out = strings.TrimRight(out, "\r\n") + "\n" + msg
				} else {
					out = msg
				}
				return &ExecOutcome{
					Output:   out,
					ExitCode: 124,
					TimedOut: true,
					Summary:  fmt.Sprintf("Action 'container-logs' timed out after %ds.", timeoutSec),
				}, nil
			}
			if runErr != nil {
				return &ExecOutcome{Output: "ERROR: " + runErr.Error(), ExitCode: 1}, nil
			}
			return &ExecOutcome{Output: out, ExitCode: rc}, nil

		case "remote-access-status":
			return runWithHeartbeatLoop(ctx, ec.Timeout, ec.HeartbeatInterval, ec.OnHeartbeat, func(tctx context.Context) (*ExecOutcome, error) {
				mgr := remoteaccess.NewManager(relDir, r)
				st, err := mgr.GetStatus(tctx)
				if err != nil {
					return &ExecOutcome{Output: "ERROR: " + err.Error(), ExitCode: 1}, nil
				}
				return &ExecOutcome{
					Output:   strings.TrimRight(remoteaccess.FormatStatus(st), "\n"),
					ExitCode: 0,
					Data:     structToMap(st),
				}, nil
			})

		case "remote-access-enroll":
			return runWithHeartbeatLoop(ctx, ec.Timeout, ec.HeartbeatInterval, ec.OnHeartbeat, func(tctx context.Context) (*ExecOutcome, error) {
				tmpDir, err := os.MkdirTemp("", "oscar-host-admin-key-")
				if err != nil {
					return &ExecOutcome{Output: "ERROR: " + err.Error(), ExitCode: 1}, nil
				}
				_ = os.Chmod(tmpDir, 0o700)
				_ = oscarRt.ProtectSecretPath(tmpDir, "None")
				keyPath := filepath.Join(tmpDir, "auth.key")
				defer func() {
					shredAndUnlink(keyPath)
					_ = os.RemoveAll(tmpDir)
				}()
				if err := os.WriteFile(keyPath, []byte(ec.EphemeralSecret), 0o600); err != nil {
					return &ExecOutcome{Output: "ERROR: " + err.Error(), ExitCode: 1}, nil
				}
				_ = os.Chmod(keyPath, 0o600)
				_ = oscarRt.ProtectSecretPath(keyPath, "None")

				var outBuf bytes.Buffer
				mgr := remoteaccess.NewManager(relDir, r)
				mgr.Stdout = &outBuf
				mgr.Stderr = &outBuf
				res, err := mgr.Enable(tctx, remoteaccess.EnableOptions{
					Domain:      vp.Domain,
					Service:     vp.Service,
					LoginURL:    vp.LoginURL,
					AuthKeyFile: keyPath,
				})
				if err != nil {
					if outBuf.Len() > 0 {
						outBuf.WriteByte('\n')
					}
					outBuf.WriteString("ERROR: " + err.Error())
					return &ExecOutcome{Output: outBuf.String(), ExitCode: 1}, nil
				}
				return &ExecOutcome{
					Output:   strings.TrimRight(outBuf.String(), "\n"),
					ExitCode: 0,
					Data:     structToMap(res),
				}, nil
			})

		case "archive-status":
			if runtime.GOOS == "windows" {
				return runAllowlistedScript(ctx, relDir, "oscar-setup.ps1", []string{"-Command", "archive", "-StorageAction", "status"}, ec)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-setup.sh", []string{"archive", "status"}, ec)

		case "archive-verify":
			if runtime.GOOS == "windows" {
				return runAllowlistedScript(ctx, relDir, "oscar-setup.ps1", []string{"-Command", "archive", "-StorageAction", "verify"}, ec)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-setup.sh", []string{"archive", "verify"}, ec)

		case "archive-hold-list":
			if runtime.GOOS == "windows" {
				return runAllowlistedScript(ctx, relDir, "oscar-setup.ps1", []string{"-Command", "archive", "-StorageAction", "hold", "-HoldAction", "list"}, ec)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-setup.sh", []string{"archive", "hold", "list"}, ec)

		case "archive-hold-create":
			if runtime.GOOS == "windows" {
				args := []string{
					"-Command", "archive", "-StorageAction", "hold", "-HoldAction", "create",
					"-StoreKey", vp.StoreKey, "-IdScope", strconv.Itoa(vp.IDScope),
					"-Generation", vp.Generation, "-Reason", vp.Reason,
				}
				if vp.AuditUser != "" {
					args = append(args, "-CreatedBy", vp.AuditUser)
				}
				return runAllowlistedScript(ctx, relDir, "oscar-setup.ps1", args, ec)
			}
			args := []string{
				"archive", "hold", "create",
				"--store-key", vp.StoreKey,
				"--id-scope", strconv.Itoa(vp.IDScope),
				"--generation", vp.Generation,
				"--reason", vp.Reason,
			}
			if vp.AuditUser != "" {
				args = append(args, "--created-by", vp.AuditUser)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-setup.sh", args, ec)

		case "archive-hold-release":
			if runtime.GOOS == "windows" {
				args := []string{"-Command", "archive", "-StorageAction", "hold", "-HoldAction", "release", "-HoldId", vp.HoldID}
				if vp.AuditUser != "" {
					args = append(args, "-ReleasedBy", vp.AuditUser)
				}
				return runAllowlistedScript(ctx, relDir, "oscar-setup.ps1", args, ec)
			}
			args := []string{"archive", "hold", "release", "--id", vp.HoldID}
			if vp.AuditUser != "" {
				args = append(args, "--released-by", vp.AuditUser)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-setup.sh", args, ec)

		case "host-check":
			if runtime.GOOS == "windows" {
				args := []string{"-Command", "host-check"}
				if vp.AllowDHCP {
					args = append(args, "-AllowDhcpAddress")
				}
				return runAllowlistedScript(ctx, relDir, "oscar-setup.ps1", args, ec)
			}
			args := []string{"host-check"}
			if vp.AllowDHCP {
				args = append(args, "--allow-dhcp")
			}
			return runAllowlistedScript(ctx, relDir, "oscar-setup.sh", args, ec)

		case "discover-devices":
			if runtime.GOOS == "windows" {
				return runWithHeartbeatLoop(ctx, ec.Timeout, ec.HeartbeatInterval, ec.OnHeartbeat, func(tctx context.Context) (*ExecOutcome, error) {
					return discoverDevicesWindowsNative(tctx, vp.InterfaceName), nil
				})
			}
			args := []string{"discover-devices"}
			if vp.InterfaceName != "" {
				args = append(args, "--interface", vp.InterfaceName)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-setup.sh", args, ec)

		case "rpm-proxy-status":
			if runtime.GOOS == "windows" {
				return runAllowlistedScript(ctx, relDir, "oscar-rpm-proxy.ps1", []string{"status"}, ec)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-rpm-proxy.sh", []string{"status"}, ec)

		case "rpm-proxy-restart":
			if runtime.GOOS == "windows" {
				return runAllowlistedScript(ctx, relDir, "oscar-rpm-proxy.ps1", []string{"restart"}, ec)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-rpm-proxy.sh", []string{"restart"}, ec)

		case "rpm-proxy-stop":
			if runtime.GOOS == "windows" {
				return runAllowlistedScript(ctx, relDir, "oscar-rpm-proxy.ps1", []string{"stop"}, ec)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-rpm-proxy.sh", []string{"stop"}, ec)

		case "os-patch-check":
			args := []string{"check", "--json"}
			if vp.RefreshApt {
				args = append(args, "--refresh-apt")
			}
			return runAllowlistedScript(ctx, relDir, "oscar-os-patch.sh", args, ec)

		case "os-patch-export-manifest":
			return runAllowlistedScript(ctx, relDir, "oscar-os-patch.sh", []string{"export-manifest", "--json"}, ec)

		case "os-patch-apply":
			args := []string{
				"apply",
				"--yes",
				"--json",
				"--wait-for-idle-seconds", strconv.Itoa(vp.WaitForIdleSeconds),
			}
			if vp.IncludeDocker {
				args = append(args, "--include-docker")
				if vp.IncludeDockerMajor {
					args = append(args, "--include-docker-major")
				}
			} else {
				args = append(args, "--no-docker")
			}
			if vp.RebootIfRequired {
				args = append(args, "--reboot")
			}
			if vp.AckTPM2RecoveryKey {
				args = append(args, "--ack-tpm2-recovery-key")
			}
			if ec.CancelFilePath != "" {
				args = append(args, "--cancel-file", ec.CancelFilePath)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-os-patch.sh", args, ec)

		case "wsl-vhdx-compact":
			args := []string{
				"-Mode", "compact",
				"-Confirm", "COMPACT",
				"-WaitForIdleSeconds", strconv.Itoa(vp.WaitForIdleSeconds),
				"-Json",
			}
			if ec.CancelFilePath != "" {
				args = append(args, "-CancelFile", ec.CancelFilePath)
			}
			if ec.ProgressFilePath != "" {
				args = append(args, "-ProgressFile", ec.ProgressFilePath)
			}
			return runAllowlistedScript(ctx, relDir, "oscar-migrate-wsl.ps1", args, ec)

		default:
			return &ExecOutcome{
				Output:   fmt.Sprintf("ERROR: Unsupported action: %s", ec.Action),
				ExitCode: 126,
			}, nil
		}
	}
}

func boolStr(b bool) string {
	if b {
		return "true"
	}
	return "false"
}

func structToMap(v any) map[string]any {
	raw, err := json.Marshal(v)
	if err != nil {
		return nil
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return nil
	}
	return m
}

var (
	winVirtualIfaceRe = regexp.MustCompile(`(?i)^(Loopback|vEthernet|Docker|WSL|Default Switch)`)
	arpSectionRe      = regexp.MustCompile(`^Interface:\s+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)`)
	arpEntryRe        = regexp.MustCompile(`^\s*([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\s+([0-9a-fA-F]{2}(?:[:-][0-9a-fA-F]{2}){5})\s+(dynamic|static)\s*$`)
)

// discoverDevicesWindowsNative implements Windows read-only sensor LAN discovery
// matching Invoke-WindowsDiscoverDevices (oscar-host-admin.ps1:1054-1116) without PowerShell.
func discoverDevicesWindowsNative(ctx context.Context, interfaceFilter string) *ExecOutcome {
	lines := []string{
		"OSCAR Read-Only Sensor LAN Discovery (Windows)",
		"==============================================",
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		return &ExecOutcome{
			Output:   fmt.Sprintf("ERROR: Windows device discovery failed: %v", err),
			ExitCode: 1,
			Data:     map[string]any{"devices": []any{}},
		}
	}
	ifaceIPToAlias := map[string]string{}
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		if winVirtualIfaceRe.MatchString(ifc.Name) {
			continue
		}
		if interfaceFilter != "" && !strings.EqualFold(ifc.Name, interfaceFilter) {
			continue
		}
		addrs, err := ifc.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			ipNet, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			v4 := ipNet.IP.To4()
			if v4 == nil || v4.IsLoopback() || v4.IsLinkLocalUnicast() {
				continue
			}
			ifaceIPToAlias[v4.String()] = ifc.Name
		}
	}
	if len(ifaceIPToAlias) == 0 {
		lines = append(lines, "No matching active IPv4 network interfaces found.")
		return &ExecOutcome{
			Output:   strings.Join(lines, "\n"),
			ExitCode: 0,
			Data:     map[string]any{"devices": []any{}},
		}
	}

	arpOut, err := exec.CommandContext(ctx, "arp", "-a").Output()
	if err != nil {
		return &ExecOutcome{
			Output:   fmt.Sprintf("ERROR: Windows device discovery failed: %v", err),
			ExitCode: 1,
			Data:     map[string]any{"devices": []any{}},
		}
	}

	type neighbor struct {
		ip    string
		mac   string
		alias string
	}
	var neighbors []neighbor
	seenIP := map[string]bool{}
	currentAlias := ""
	for _, rawLine := range strings.Split(string(arpOut), "\n") {
		line := strings.TrimRight(rawLine, "\r")
		if m := arpSectionRe.FindStringSubmatch(strings.TrimSpace(line)); len(m) == 2 {
			currentAlias = ifaceIPToAlias[m[1]]
			continue
		}
		if currentAlias == "" {
			continue
		}
		m := arpEntryRe.FindStringSubmatch(line)
		if len(m) != 4 {
			continue
		}
		ipStr, macStr := m[1], strings.ToUpper(strings.ReplaceAll(m[2], ":", "-"))
		if seenIP[ipStr] || ipStr == "255.255.255.255" || strings.HasPrefix(ipStr, "224.") || strings.HasPrefix(ipStr, "239.") || strings.HasSuffix(ipStr, ".255") {
			continue
		}
		seenIP[ipStr] = true
		neighbors = append(neighbors, neighbor{ip: ipStr, mac: macStr, alias: currentAlias})
		if len(neighbors) >= 64 {
			break
		}
	}

	probePorts := []int{554, 1601, 80, 443}
	type devResult struct {
		idx int
		dev map[string]any
		ln  string
	}
	results := make([]devResult, len(neighbors))
	sem := make(chan struct{}, 16)
	var wg sync.WaitGroup
	for i, nb := range neighbors {
		wg.Add(1)
		go func(idx int, n neighbor) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			var openPorts []int
			hasPort := map[int]bool{}
			for _, p := range probePorts {
				d := net.Dialer{Timeout: 250 * time.Millisecond}
				conn, derr := d.DialContext(ctx, "tcp", net.JoinHostPort(n.ip, strconv.Itoa(p)))
				if derr == nil {
					_ = conn.Close()
					openPorts = append(openPorts, p)
					hasPort[p] = true
				}
			}
			if openPorts == nil {
				openPorts = []int{}
			}
			classification := "Active Network Device"
			switch {
			case hasPort[1601]:
				classification = "Rapiscan / Aspect RPM Controller"
			case hasPort[554]:
				classification = "RTSP IP Camera"
			case hasPort[80] || hasPort[443]:
				classification = "Web-Managed Device / Camera / Switch"
			}
			portStr := "none"
			if len(openPorts) > 0 {
				ps := make([]string, len(openPorts))
				for k, p := range openPorts {
					ps[k] = strconv.Itoa(p)
				}
				portStr = strings.Join(ps, ",")
			}
			results[idx] = devResult{
				idx: idx,
				dev: map[string]any{
					"ip":             n.ip,
					"mac":            n.mac,
					"interfaceAlias": n.alias,
					"openPorts":      openPorts,
					"classification": classification,
				},
				ln: fmt.Sprintf("%-16s %-18s ports=[%s] %s", n.ip, n.mac, portStr, classification),
			}
		}(i, nb)
	}
	wg.Wait()

	sort.Slice(results, func(i, j int) bool { return results[i].idx < results[j].idx })
	devices := make([]any, 0, len(results))
	for _, r := range results {
		devices = append(devices, r.dev)
		lines = append(lines, r.ln)
	}
	lines = append(lines, fmt.Sprintf("Discovered %d neighbor device(s).", len(devices)))
	return &ExecOutcome{
		Output:   strings.Join(lines, "\n"),
		ExitCode: 0,
		Data:     map[string]any{"devices": devices},
	}
}
