// Package hostadmin implements OSCAR's secure file-based Host Admin IPC broker
// (100% wire-compatible with HostAdminBridge.java, HostAdminApi.ts,
// oscar-host-admin.{sh,ps1}, and ORNL/oscar-regression).
//
// Security & operational invariants:
//   - Zero container daemon socket inside any container; host daemon communicates exclusively
//     via <ctrlDir>/request.json -> .claimed-<hex>, status.json, results/<id>.json,
//     and 0700 secrets/<id>.key (zero-shredded immediately upon consumption).
//   - Single-file atomic claim (max 1 request per process-once tick), non-blocking
//     O_NOFOLLOW | O_NONBLOCK reads (64 KiB request cap, 4 KiB secret cap).
//   - OS-scoped action allowlists (22 Linux, 20 Windows, 19 other) and 17
//     HOST_CLI_ONLY_ACTIONS rejected with exitCode=126.
//   - Refuses poweroffHost=true on ups-configure (PR #292) and refuses rotateKey /
//     extraSans on browser-triggered tls-refresh.
//   - 7-pattern secret redaction + literal ephemeral secret scrubbing + 128 KiB
//     UTF-8-safe output cap + 512 KiB subprocess capture cap.
//   - Non-blocking flock (Unix) / named Mutex (Windows), live busy heartbeats,
//     per-action timeouts with process-group/tree termination (exitCode=124),
//     cancel-<id>.flag & progress-<id>.json support (exitCode=130 -> CANCELLED),
//     and Windows #244 stopped-stack quiescence.
package hostadmin

import (
	"runtime"
	"strings"
)

const (
	SchemaVersion         = 1
	ContainerUID          = 10001
	ContainerGID          = 10001
	MaxRequestBytes       = 65536
	MaxSecretKeyBytes     = 4096
	MaxOutputBytes        = 131072
	MaxCaptureBytes       = 524288
	MaxSummaryBytes       = 300
	MaxRecentTasks        = 20
	MaxRetainedResults    = 50
	StaleSecretAgeSeconds = 300
)

// Canonical UPPERCASE task states matching HostAdminBridge.java / HostAdminApi.ts.
const (
	StateQueued         = "QUEUED"
	StateWaitingForIdle = "WAITING_FOR_IDLE"
	StateRunning        = "RUNNING"
	StateSucceeded      = "SUCCEEDED"
	StateFailed         = "FAILED"
	StateCancelled      = "CANCELLED"
)

// SharedActions are supported on both Linux and Windows (19 actions).
var SharedActions = []string{
	"ups-status",
	"ups-configure",
	"ups-disable",
	"ups-dry-run",
	"tls-refresh",
	"archive-status",
	"archive-verify",
	"archive-hold-list",
	"archive-hold-create",
	"archive-hold-release",
	"host-check",
	"host-health-refresh",
	"container-logs",
	"discover-devices",
	"remote-access-status",
	"remote-access-enroll",
	"rpm-proxy-status",
	"rpm-proxy-restart",
	"rpm-proxy-stop",
}

// LinuxOnlyActions are strictly scoped to Linux hosts (total 22 Linux actions).
var LinuxOnlyActions = []string{
	"os-patch-check",
	"os-patch-apply",
	"os-patch-export-manifest",
}

// WindowsOnlyActions are strictly scoped to Windows hosts (total 20 Windows actions).
var WindowsOnlyActions = []string{
	"wsl-vhdx-compact",
}

// HostCLIOnlyActions are strictly denied over the browser/container IPC bridge (exitCode=126).
var HostCLIOnlyActions = map[string]bool{
	"init":                   true,
	"prepare-host":           true,
	"create-autoinstall-usb": true,
	"firstboot-wizard":       true,
	"wizard":                 true,
	"reset-admin-password":   true,
	"identify-nics":          true,
	"stage-site-network":     true,
	"apply-site-network":     true,
	"rollback-network":       true,
	"stop":                   true,
	"restore":                true,
	"usb-backup":             true,
	"continual-backup":       true,
	"archive-purge":          true,
	"archive-dry-run":        true,
	"ups-shutdown":           true,
}

// SupportedActionsForOS returns the exact OS-scoped action allowlist (22 Linux, 20 Windows, 19 other).
func SupportedActionsForOS(goos string) []string {
	if goos == "" {
		goos = runtime.GOOS
	}
	out := append([]string(nil), SharedActions...)
	switch goos {
	case "linux":
		out = append(out, LinuxOnlyActions...)
	case "windows":
		out = append(out, WindowsOnlyActions...)
	}
	return out
}

// IsActionSupportedForOS checks whether action is allowlisted for goos.
func IsActionSupportedForOS(action, goos string) bool {
	for _, a := range SupportedActionsForOS(goos) {
		if a == action {
			return true
		}
	}
	return false
}

// NormalizedArch maps Go's GOARCH to OSCAR's canonical wire hostArch string.
func NormalizedArch() string {
	switch strings.ToLower(runtime.GOARCH) {
	case "amd64", "x86_64":
		return "x86_64"
	case "arm64", "aarch64":
		return "arm64"
	default:
		if runtime.GOARCH != "" {
			return runtime.GOARCH
		}
		return "unknown"
	}
}

// Request matches HostAdminBridge.java's single-file <ctrlDir>/request.json schema v1.
type Request struct {
	SchemaVersion  any            `json:"schemaVersion"`
	RequestID      string         `json:"requestId"`
	Action         string         `json:"action"`
	RequestedBy    string         `json:"requestedBy"`
	RequestedAtUTC string         `json:"requestedAtUtc"`
	Params         map[string]any `json:"params"`
}

// TaskResult matches <ctrlDir>/results/<requestId>.json schema v1.
type TaskResult struct {
	SchemaVersion  int            `json:"schemaVersion"`
	RequestID      string         `json:"requestId"`
	Action         string         `json:"action"`
	State          string         `json:"state"`
	RequestedBy    string         `json:"requestedBy"`
	RequestedAtUTC string         `json:"requestedAtUtc"`
	StartedAtUTC   string         `json:"startedAtUtc"`
	CompletedAtUTC *string        `json:"completedAtUtc"`
	ExitCode       *int           `json:"exitCode"`
	Summary        string         `json:"summary"`
	Data           map[string]any `json:"data"`
	RedactedOutput string         `json:"redactedOutput"`
	Cancellable    *bool          `json:"cancellable,omitempty"`
}

// TaskSummary matches recentTasks[] and latestByAction{} entries in status.json.
type TaskSummary struct {
	RequestID      string  `json:"requestId"`
	Action         string  `json:"action"`
	State          string  `json:"state"`
	RequestedBy    string  `json:"requestedBy"`
	RequestedAtUTC string  `json:"requestedAtUtc"`
	StartedAtUTC   string  `json:"startedAtUtc"`
	CompletedAtUTC *string `json:"completedAtUtc"`
	ExitCode       *int    `json:"exitCode"`
	Summary        string  `json:"summary"`
}

// StatusDocument matches <ctrlDir>/status.json schema v1.
type StatusDocument struct {
	SchemaVersion    int                    `json:"schemaVersion"`
	AgentActive      bool                   `json:"agentActive"`
	HostOS           string                 `json:"hostOs"`
	HostArch         string                 `json:"hostArch"`
	OscarVersion     string                 `json:"oscarVersion"`
	LastHeartbeatUTC string                 `json:"lastHeartbeatUtc"`
	Busy             bool                   `json:"busy"`
	ActiveRequestID  *string                `json:"activeRequestId"`
	ActiveAction     *string                `json:"activeAction"`
	SupportedActions []string               `json:"supportedActions"`
	RecentTasks      []TaskSummary          `json:"recentTasks"`
	LatestByAction   map[string]TaskSummary `json:"latestByAction"`
}

func (r TaskResult) SummaryView() TaskSummary {
	return TaskSummary{
		RequestID:      r.RequestID,
		Action:         r.Action,
		State:          r.State,
		RequestedBy:    r.RequestedBy,
		RequestedAtUTC: r.RequestedAtUTC,
		StartedAtUTC:   r.StartedAtUTC,
		CompletedAtUTC: r.CompletedAtUTC,
		ExitCode:       r.ExitCode,
		Summary:        r.Summary,
	}
}
