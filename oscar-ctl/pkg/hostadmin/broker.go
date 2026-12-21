// Package hostadmin implements OSCAR's detached bind-mounted host-admin IPC broker
// (`./host-ipc/host-admin-control`) — eliminating any need to mount docker.sock
// inside containers. Only strictly allowlisted actions with schema-validated
// parameters are executed, results are redacted and pruned, and symlinks are refused.
package hostadmin

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/imager"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
)

const (
	MaxRetainedResults = 50
	MaxRecentTasks     = 12
	MaxTLSRefreshSANs  = 16
)

// SupportedLinuxActions enumerates the 22 strictly allowlisted host-admin actions on Linux/macOS.
var SupportedLinuxActions = []string{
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
	"os-patch-check",
	"os-patch-export-manifest",
	"os-patch-apply",
}

// SupportedWindowsExtraActions adds Windows-specific cancelable WSL VHDX compaction.
var SupportedWindowsExtraActions = []string{
	"wsl-vhdx-compact",
}

// Request represents a JSON file dropped into host-ipc/host-admin-control/requests/<uuid>.json.
type Request struct {
	RequestID   string         `json:"requestId"`
	Action      string         `json:"action"`
	RequestedBy string         `json:"requestedBy,omitempty"`
	SubmittedAt string         `json:"submittedAt,omitempty"`
	Params      map[string]any `json:"params,omitempty"`
}

// TaskResult represents a completed or in-progress host-admin action persisted in results/<uuid>.json.
type TaskResult struct {
	SchemaVersion int            `json:"schemaVersion"`
	RequestID     string         `json:"requestId"`
	Action        string         `json:"action"`
	RequestedBy   string         `json:"requestedBy,omitempty"`
	State         string         `json:"state"` // running | succeeded | failed | rejected
	ExitCode      int            `json:"exitCode"`
	StartedUtc    string         `json:"startedUtc"`
	CompletedUtc  string         `json:"completedUtc,omitempty"`
	Summary       string         `json:"summary"`
	Output        string         `json:"output,omitempty"`
	Data          map[string]any `json:"data,omitempty"`
}

// TaskSummary is the compact view published in status.json.
type TaskSummary struct {
	RequestID    string `json:"requestId"`
	Action       string `json:"action"`
	State        string `json:"state"`
	ExitCode     int    `json:"exitCode"`
	StartedUtc   string `json:"startedUtc"`
	CompletedUtc string `json:"completedUtc,omitempty"`
	Summary      string `json:"summary"`
}

// StatusDoc matches OSCAR's exact host-admin status.json schemaVersion 1 contract.
type StatusDoc struct {
	SchemaVersion    int                    `json:"schemaVersion"`
	AgentActive      bool                   `json:"agentActive"`
	HostOS           string                 `json:"hostOs"`
	HostArch         string                 `json:"hostArch"`
	OscarVersion     string                 `json:"oscarVersion"`
	LastHeartbeatUtc string                 `json:"lastHeartbeatUtc"`
	Busy             bool                   `json:"busy"`
	ActiveRequestID  *string                `json:"activeRequestId"`
	ActiveAction     *string                `json:"activeAction"`
	SupportedActions []string               `json:"supportedActions"`
	RecentTasks      []TaskSummary          `json:"recentTasks"`
	LatestByAction   map[string]TaskSummary `json:"latestByAction"`
}

// ActionExecutor executes an already-validated action and returns (stdout, exitCode, optionalData, err).
type ActionExecutor func(ctx context.Context, action string, params map[string]any) (string, int, map[string]any, error)

// Broker processes queued IPC requests from host-ipc/host-admin-control.
type Broker struct {
	ReleaseDir   string
	ControlDir   string
	OscarVersion string
	Executor     ActionExecutor
}

// NewBroker constructs a host-admin IPC broker bound to releaseDir.
func NewBroker(releaseDir, oscarVersion string, exec ActionExecutor) *Broker {
	return &Broker{
		ReleaseDir:   releaseDir,
		ControlDir:   filepath.Join(releaseDir, "host-ipc", "host-admin-control"),
		OscarVersion: oscarVersion,
		Executor:     exec,
	}
}

func (b *Broker) requestsDir() string { return filepath.Join(b.ControlDir, "requests") }
func (b *Broker) resultsDir() string  { return filepath.Join(b.ControlDir, "results") }
func (b *Broker) statusPath() string  { return filepath.Join(b.ControlDir, "status.json") }

// SupportedActions returns the platform-appropriate allowlist.
func SupportedActions() []string {
	out := append([]string(nil), SupportedLinuxActions...)
	if runtime.GOOS == "windows" {
		out = append(out, SupportedWindowsExtraActions...)
	}
	return out
}

// IsActionSupported checks whether action is in the current platform allowlist.
func IsActionSupported(action string) bool {
	for _, a := range SupportedActions() {
		if a == action {
			return true
		}
	}
	return false
}

var (
	uuidRe     = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	dnsSlugRe  = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)
	sanEntryRe = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,253}$`)
)

// ValidateActionParams strictly validates an IPC action and its parameter map,
// rejecting unexpected keys, unsafe hosts, invalid UUIDs, or injection characters.
func ValidateActionParams(action string, params map[string]any) error {
	if !IsActionSupported(action) {
		return fmt.Errorf("unsupported action: %s", action)
	}
	if params == nil {
		params = map[string]any{}
	}
	checkAllowed := func(allowed ...string) error {
		set := map[string]bool{}
		for _, k := range allowed {
			set[k] = true
		}
		for k := range params {
			if !set[k] {
				return fmt.Errorf("unexpected parameter %q for action %s", k, action)
			}
		}
		return nil
	}

	switch action {
	case "ups-status", "ups-disable", "ups-dry-run", "archive-status", "archive-verify",
		"archive-hold-list", "host-check", "host-health-refresh", "remote-access-status",
		"rpm-proxy-status", "rpm-proxy-restart", "rpm-proxy-stop", "os-patch-export-manifest",
		"wsl-vhdx-compact":
		return checkAllowed()
	case "ups-configure":
		if err := checkAllowed("driver", "upsName", "minBatteryPct", "minRuntimeSeconds", "autoShutdown", "powerOffHost"); err != nil {
			return err
		}
		if target, ok := params["upsName"].(string); ok && target != "" {
			if !isLoopbackUPSTarget(target) {
				return fmt.Errorf("upsName must target a local loopback UPS host (received %q)", target)
			}
		}
		return nil
	case "tls-refresh":
		if err := checkAllowed("sanList", "extraSans", "rotateKey"); err != nil {
			return err
		}
		_, _, err := ParseTLSRefreshParams(params)
		return err
	case "archive-hold-create":
		if err := checkAllowed("storeKey", "idScope", "generation", "reason"); err != nil {
			return err
		}
		gen, _ := params["generation"].(string)
		if !uuidRe.MatchString(gen) {
			return errors.New("generation must be a valid UUID")
		}
		reason, _ := params["reason"].(string)
		if strings.TrimSpace(reason) == "" || len(reason) > 256 {
			return errors.New("reason must be 1..256 characters")
		}
		return nil
	case "archive-hold-release":
		if err := checkAllowed("id"); err != nil {
			return err
		}
		id, _ := params["id"].(string)
		if !uuidRe.MatchString(id) {
			return errors.New("id must be a valid UUID")
		}
		return nil
	case "container-logs":
		if err := checkAllowed("service", "tail"); err != nil {
			return err
		}
		if svc, ok := params["service"].(string); ok && svc != "" {
			if !dnsSlugRe.MatchString(svc) {
				return errors.New("service must be a lowercase DNS slug")
			}
		}
		return nil
	case "discover-devices":
		return checkAllowed("interface")
	case "remote-access-enroll":
		if err := checkAllowed("service", "token", "hubUrl"); err != nil {
			return err
		}
		if svc, ok := params["service"].(string); ok && svc != "" && !dnsSlugRe.MatchString(svc) {
			return errors.New("service must be a lowercase DNS slug (1..63 chars)")
		}
		return nil
	case "os-patch-check":
		return checkAllowed("refreshApt")
	case "os-patch-apply":
		return checkAllowed("reboot", "securityOnly")
	default:
		return fmt.Errorf("unsupported action: %s", action)
	}
}

// ProcessOnce drains all pending request files in host-ipc/host-admin-control/requests/
// and publishes an updated atomic status.json heartbeat.
func (b *Broker) ProcessOnce(ctx context.Context) (int, error) {
	if err := os.MkdirAll(b.requestsDir(), 0o755); err != nil {
		return 0, err
	}
	if err := os.MkdirAll(b.resultsDir(), 0o755); err != nil {
		return 0, err
	}

	entries, err := os.ReadDir(b.requestsDir())
	if err != nil {
		return 0, err
	}

	processed := 0
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		reqPath := filepath.Join(b.requestsDir(), e.Name())
		// Reject symlinks strictly
		if fi, err := os.Lstat(reqPath); err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			_ = os.Remove(reqPath)
			continue
		}
		raw, err := os.ReadFile(reqPath)
		_ = os.Remove(reqPath)
		if err != nil {
			continue
		}

		var req Request
		if err := json.Unmarshal(raw, &req); err != nil || !uuidRe.MatchString(req.RequestID) {
			continue
		}
		processed++
		b.executeOne(ctx, req)
	}

	if err := b.WriteStatus(true, false, nil, nil); err != nil {
		return processed, err
	}
	return processed, nil
}

func (b *Broker) executeOne(ctx context.Context, req Request) {
	started := time.Now().UTC().Format(time.RFC3339)
	reqID := req.RequestID
	act := req.Action

	if err := ValidateActionParams(act, req.Params); err != nil {
		res := TaskResult{
			SchemaVersion: 1,
			RequestID:     reqID,
			Action:        act,
			RequestedBy:   req.RequestedBy,
			State:         "rejected",
			ExitCode:      2,
			StartedUtc:    started,
			CompletedUtc:  time.Now().UTC().Format(time.RFC3339),
			Summary:       err.Error(),
		}
		_ = b.writeResult(res)
		return
	}

	_ = b.WriteStatus(true, true, &reqID, &act)

	var out string
	var exitCode int
	var data map[string]any
	var execErr error
	if b.Executor != nil {
		out, exitCode, data, execErr = b.Executor(ctx, act, req.Params)
	} else {
		execErr = errors.New("no host-admin action executor configured")
		exitCode = 1
	}

	state := "succeeded"
	summary := fmt.Sprintf("Action '%s' completed successfully.", act)
	if execErr != nil || exitCode != 0 {
		state = "failed"
		if exitCode == 0 {
			exitCode = 1
		}
		if execErr != nil {
			summary = imager.RedactLogLine(execErr.Error())
		} else {
			summary = fmt.Sprintf("Action '%s' failed with exit code %d.", act, exitCode)
		}
	}

	res := TaskResult{
		SchemaVersion: 1,
		RequestID:     reqID,
		Action:        act,
		RequestedBy:   req.RequestedBy,
		State:         state,
		ExitCode:      exitCode,
		StartedUtc:    started,
		CompletedUtc:  time.Now().UTC().Format(time.RFC3339),
		Summary:       summary,
		Output:        imager.RedactLogLine(out),
		Data:          data,
	}
	_ = b.writeResult(res)
}

func (b *Broker) writeResult(res TaskResult) error {
	raw, err := json.MarshalIndent(res, "", "  ")
	if err != nil {
		return err
	}
	dst := filepath.Join(b.resultsDir(), res.RequestID+".json")
	return oscarRt.AtomicWriteFile(dst, append(raw, '\n'), 0o644)
}

// WriteStatus prunes old results (> MaxRetainedResults) and atomically publishes status.json.
func (b *Broker) WriteStatus(agentActive, busy bool, activeReqID, activeAction *string) error {
	recent, latest := b.scanAndPruneResults(activeReqID)
	doc := StatusDoc{
		SchemaVersion:    1,
		AgentActive:      agentActive,
		HostOS:           runtime.GOOS,
		HostArch:         runtime.GOARCH,
		OscarVersion:     b.OscarVersion,
		LastHeartbeatUtc: time.Now().UTC().Format(time.RFC3339),
		Busy:             busy,
		ActiveRequestID:  activeReqID,
		ActiveAction:     activeAction,
		SupportedActions: SupportedActions(),
		RecentTasks:      recent,
		LatestByAction:   latest,
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return oscarRt.AtomicWriteFile(b.statusPath(), append(raw, '\n'), 0o644)
}

// ReadStatus reads the latest status.json or synthesizes an inactive StatusDoc.
func (b *Broker) ReadStatus() StatusDoc {
	if raw, err := os.ReadFile(b.statusPath()); err == nil {
		var doc StatusDoc
		if json.Unmarshal(raw, &doc) == nil && doc.SchemaVersion == 1 {
			return doc
		}
	}
	return StatusDoc{
		SchemaVersion:    1,
		AgentActive:      false,
		HostOS:           runtime.GOOS,
		HostArch:         runtime.GOARCH,
		OscarVersion:     b.OscarVersion,
		SupportedActions: SupportedActions(),
		RecentTasks:      []TaskSummary{},
		LatestByAction:   map[string]TaskSummary{},
	}
}

func (b *Broker) scanAndPruneResults(protectID *string) ([]TaskSummary, map[string]TaskSummary) {
	entries, err := os.ReadDir(b.resultsDir())
	if err != nil {
		return []TaskSummary{}, map[string]TaskSummary{}
	}
	type loaded struct {
		name string
		ts   string
		res  TaskResult
	}
	var all []loaded
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(b.resultsDir(), e.Name()))
		if err != nil {
			continue
		}
		var res TaskResult
		if json.Unmarshal(raw, &res) != nil {
			continue
		}
		ts := res.CompletedUtc
		if ts == "" {
			ts = res.StartedUtc
		}
		all = append(all, loaded{name: e.Name(), ts: ts, res: res})
	}
	sort.Slice(all, func(i, j int) bool { return all[i].ts > all[j].ts })

	if len(all) > MaxRetainedResults {
		for _, old := range all[MaxRetainedResults:] {
			if protectID != nil && old.res.RequestID == *protectID {
				continue
			}
			_ = os.Remove(filepath.Join(b.resultsDir(), old.name))
		}
		all = all[:MaxRetainedResults]
	}

	recent := make([]TaskSummary, 0, min(MaxRecentTasks, len(all)))
	latest := map[string]TaskSummary{}
	for idx, item := range all {
		sum := TaskSummary{
			RequestID:    item.res.RequestID,
			Action:       item.res.Action,
			State:        item.res.State,
			ExitCode:     item.res.ExitCode,
			StartedUtc:   item.res.StartedUtc,
			CompletedUtc: item.res.CompletedUtc,
			Summary:      item.res.Summary,
		}
		if idx < MaxRecentTasks {
			recent = append(recent, sum)
		}
		if _, exists := latest[item.res.Action]; !exists && item.res.Action != "" {
			latest[item.res.Action] = sum
		}
	}
	return recent, latest
}

// ParseTLSRefreshParams validates and extracts SAN entries (supporting both OSCAR Viewer's
// canonical `sanList` and `extraSans`) and optional `rotateKey` boolean for `tls-refresh`.
func ParseTLSRefreshParams(params map[string]any) (sans []string, rotateKey bool, err error) {
	if params == nil {
		return nil, false, nil
	}
	if rawRotate, ok := params["rotateKey"]; ok && rawRotate != nil {
		b, ok := rawRotate.(bool)
		if !ok {
			return nil, false, errors.New("rotateKey must be a boolean")
		}
		rotateKey = b
	}

	seen := map[string]struct{}{}
	parseList := func(field string) error {
		raw, ok := params[field]
		if !ok || raw == nil {
			return nil
		}
		var items []string
		switch list := raw.(type) {
		case []any:
			items = make([]string, 0, len(list))
			for _, elem := range list {
				s, ok := elem.(string)
				if !ok {
					return fmt.Errorf("%s must be an array of DNS/IP strings", field)
				}
				items = append(items, s)
			}
		case []string:
			items = list
		default:
			return fmt.Errorf("%s must be an array of DNS/IP strings", field)
		}
		if len(items) > MaxTLSRefreshSANs {
			return fmt.Errorf("%s must contain at most %d entries", field, MaxTLSRefreshSANs)
		}
		for _, entry := range items {
			if strings.HasPrefix(entry, "-") || strings.Contains(entry, "..") || !sanEntryRe.MatchString(entry) {
				return fmt.Errorf("each %s entry must match ^[A-Za-z0-9._:-]{1,253}$ and not start with '-'", field)
			}
			if err := oscartls.ValidateHostname(entry); err != nil {
				return fmt.Errorf("invalid %s entry %q: %w", field, entry, err)
			}
			key := strings.ToLower(entry)
			if _, dup := seen[key]; !dup {
				seen[key] = struct{}{}
				sans = append(sans, entry)
			}
		}
		return nil
	}

	if err := parseList("sanList"); err != nil {
		return nil, false, err
	}
	if err := parseList("extraSans"); err != nil {
		return nil, false, err
	}
	if len(sans) > MaxTLSRefreshSANs {
		return nil, false, fmt.Errorf("combined SAN list must contain at most %d entries", MaxTLSRefreshSANs)
	}
	return sans, rotateKey, nil
}

func isLoopbackUPSTarget(target string) bool {
	host := target
	if _, after, ok := strings.Cut(target, "@"); ok {
		host = after
	}
	host = strings.ToLower(strings.TrimSpace(host))
	if strings.HasPrefix(host, "[") && strings.Contains(host, "]") {
		host = host[1:strings.Index(host, "]")]
	} else if strings.Count(host, ":") == 1 {
		host, _, _ = strings.Cut(host, ":")
	}
	return host == "" || host == "localhost" || host == "127.0.0.1" || host == "::1"
}
