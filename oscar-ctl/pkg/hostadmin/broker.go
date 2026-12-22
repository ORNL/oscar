package hostadmin

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// Broker processes OSCAR Detached Host-Agent Admin Bridge requests over the
// single-file IPC directory (<ctrlDir>/request.json -> .claimed-<hex>).
type Broker struct {
	ReleaseDir   string
	OscarVersion string
	// ControlDir optionally pins the host-admin-control directory (bypassing env/IPC discovery).
	ControlDir string
	// LockPath optionally overrides the non-blocking exclusive lock file / mutex name.
	LockPath string
	// OSOverride optionally overrides runtime.GOOS for cross-OS unit tests ("linux", "windows").
	OSOverride string
	Runner     *oscarRt.Runner
	Executor   ActionExecutor
	Now        func() time.Time
}

// NewBroker constructs a production Broker for releaseDir. If executor is nil,
// DefaultExecutor is installed automatically.
func NewBroker(releaseDir, oscarVersion string, runner *oscarRt.Runner, lifecycleMgr *lifecycle.Manager, executor ActionExecutor) *Broker {
	if runner == nil {
		if r, err := oscarRt.NewRunner(releaseDir, "auto"); err == nil {
			runner = r
		}
	}
	if strings.TrimSpace(oscarVersion) == "" {
		oscarVersion = detectOscarVersion(releaseDir)
	}
	if executor == nil {
		executor = DefaultExecutor(releaseDir, runner, lifecycleMgr)
	}
	return &Broker{
		ReleaseDir:   releaseDir,
		OscarVersion: oscarVersion,
		Runner:       runner,
		Executor:     executor,
		Now:          func() time.Time { return time.Now().UTC() },
	}
}

func (b *Broker) targetOS() string {
	if b.OSOverride != "" {
		return b.OSOverride
	}
	return runtime.GOOS
}

func (b *Broker) nowUTC() time.Time {
	if b.Now != nil {
		return b.Now().UTC()
	}
	return time.Now().UTC()
}

func (b *Broker) nowISO() string {
	return b.nowUTC().Format(time.RFC3339)
}

func detectOscarVersion(releaseDir string) string {
	for _, name := range []string{".env", ".env.example"} {
		if ef, err := oscarRt.LoadEnvFile(filepath.Join(releaseDir, name)); err == nil {
			if v := strings.TrimSpace(ef.Get("OSCAR_VERSION", "")); v != "" {
				return v
			}
		}
	}
	return "local"
}

func resolveHostIPCDir(releaseDir string) string {
	ipcRoot := strings.TrimSpace(os.Getenv("OSCAR_HOST_IPC_DIR"))
	if ipcRoot == "" {
		if ef, err := oscarRt.LoadEnvFile(filepath.Join(releaseDir, ".env")); err == nil {
			ipcRoot = strings.TrimSpace(ef.Get("OSCAR_HOST_IPC_DIR", ""))
		}
	}
	if ipcRoot == "" {
		return filepath.Join(releaseDir, "host-ipc")
	}
	if filepath.IsAbs(ipcRoot) {
		return ipcRoot
	}
	return filepath.Join(releaseDir, ipcRoot)
}

// ResolveControlDir resolves the host-admin-control directory with zero Docker API
// polling whenever OSCAR_HOST_ADMIN_CONTROL_DIR or ./host-ipc exists, rejecting symlinks
// fail-closed.
func (b *Broker) ResolveControlDir(ctx context.Context) (dir string, localMode bool, err error) {
	if strings.TrimSpace(b.ControlDir) != "" {
		if err := oscarRt.CheckPathIsSafeDir(b.ControlDir); err != nil {
			return "", false, err
		}
		return b.ControlDir, true, nil
	}
	if envDir := strings.TrimSpace(os.Getenv("OSCAR_HOST_ADMIN_CONTROL_DIR")); envDir != "" {
		if err := oscarRt.CheckPathIsSafeDir(envDir); err != nil {
			return "", false, err
		}
		return envDir, true, nil
	}

	ipcRoot := resolveHostIPCDir(b.ReleaseDir)
	if fi, lerr := os.Lstat(ipcRoot); lerr == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return "", false, fmt.Errorf("refusing symlinked host IPC directory: %s", ipcRoot)
		}
		if err := oscarRt.CheckPathIsSafeDir(ipcRoot); err != nil {
			return "", false, err
		}
		if fi.IsDir() {
			ipcCtrl := filepath.Join(ipcRoot, "host-admin-control")
			if cfi, cerr := os.Lstat(ipcCtrl); cerr == nil && cfi.Mode()&os.ModeSymlink != 0 {
				return "", false, fmt.Errorf("refusing symlinked host IPC control directory: %s", ipcCtrl)
			}
			return ipcCtrl, true, nil
		}
	}

	// Legacy pre-4.4.0 fallback: resolve volume mountpoint on Unix only.
	if b.targetOS() != "windows" {
		volName := strings.TrimSpace(os.Getenv("OSCAR_STATE_VOLUME"))
		if volName == "" {
			volName = "oscar_oscar_state"
		}
		if b.Runner != nil {
			stdout, _, rerr := b.Runner.RunDocker(ctx, nil, "volume", "inspect", "--format", "{{.Mountpoint}}", volName)
			if rerr == nil {
				mp := strings.TrimSpace(stdout)
				if mp != "" {
					if fi, lerr := os.Lstat(mp); lerr == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0 {
						if _, cerr := os.Lstat(filepath.Join(mp, "config.json")); cerr == nil {
							return filepath.Join(mp, ".moduledata", "host-admin-control"), false, nil
						}
					}
				}
			}
		}
	}
	return "", false, nil
}

// IsRunningOscarContainer implements PR #244 Windows stopped-stack quiescence using
// exact compose service labels (never starts or execs into a stopped container).
func (b *Broker) IsRunningOscarContainer(ctx context.Context) bool {
	if b.Runner == nil {
		return false
	}
	stdout, _, err := b.Runner.RunDocker(
		ctx,
		nil,
		"ps", "--quiet",
		"--filter", "label=com.docker.compose.project=oscar",
		"--filter", "label=com.docker.compose.service=oscar",
		"--filter", "status=running",
	)
	return err == nil && strings.TrimSpace(stdout) != ""
}

// SweepStaleSecrets deletes any symlinked, non-regular, future-skewed (>60s), or stale
// (>300s) secrets/*.key files.
func (b *Broker) SweepStaleSecrets(secretsDir string) {
	entries, err := os.ReadDir(secretsDir)
	if err != nil {
		return
	}
	now := b.nowUTC()
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".key") {
			continue
		}
		full := filepath.Join(secretsDir, name)
		fi, lerr := os.Lstat(full)
		if lerr != nil {
			continue
		}
		if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			_ = os.Remove(full)
			continue
		}
		age := now.Sub(fi.ModTime()).Seconds()
		if age > StaleSecretAgeSeconds || age < -60 {
			shredAndUnlink(full)
		}
	}
}

// ConsumeSecretKey reads secrets/<reqID>.key safely (no symlinks, <= 4096 B, no control
// chars) and IMMEDIATELY shreds + unlinks the file regardless of validation outcome.
func ConsumeSecretKey(secretsDir, reqID string) (string, error) {
	keyPath := filepath.Join(secretsDir, reqID+".key")
	defer shredAndUnlink(keyPath)

	fi, err := os.Lstat(keyPath)
	if err != nil {
		if os.IsNotExist(err) {
			return "", errors.New("missing ephemeral auth key file")
		}
		return "", err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return "", errors.New("refusing symlinked or non-regular ephemeral auth key file")
	}
	raw, err := readRegularNoFollowNonBlock(keyPath, MaxSecretKeyBytes)
	if err != nil {
		return "", fmt.Errorf("unsafe or oversized ephemeral auth key file: %w", err)
	}
	val := strings.TrimRight(string(raw), "\r\n")
	if strings.TrimSpace(val) == "" {
		return "", errors.New("ephemeral auth key file is empty")
	}
	for _, ch := range val {
		if ch < 32 || ch == 127 {
			return "", errors.New("ephemeral auth key contains illegal control characters")
		}
	}
	return val, nil
}

// WriteHeartbeat acquires the non-blocking agent lock, ensures control storage,
// sweeps stale secrets, and publishes an idle status.json heartbeat.
func (b *Broker) WriteHeartbeat(ctx context.Context, agentActive, allowOfflineStatusWrite bool) error {
	ctrlDir, localMode, err := b.ResolveControlDir(ctx)
	if err != nil {
		return err
	}
	if b.targetOS() == "windows" && !localMode && !allowOfflineStatusWrite && !b.IsRunningOscarContainer(ctx) {
		return nil
	}
	if ctrlDir == "" {
		return nil
	}
	release, acquired, err := acquireAgentLock(b.LockPath)
	if err != nil {
		return err
	}
	if !acquired {
		return nil
	}
	defer release()

	resultsDir, secretsDir, err := ensureControlStorage(ctrlDir)
	if err != nil {
		return err
	}
	b.SweepStaleSecrets(secretsDir)
	return b.writeStatus(ctrlDir, resultsDir, agentActive, false, nil, nil)
}

// ProcessOnce runs one atomic host-admin bridge tick:
//   - Acquires non-blocking exclusive lock (skips cleanly if another tick holds it).
//   - Claims at most ONE <ctrlDir>/request.json atomically.
//   - Validates schemaVersion, requestId, OS-scoped allowlist, and action parameters.
//   - Executes the allowlisted action with live heartbeats & per-action timeouts.
//   - Redacts secrets, caps output to 128 KiB, prunes results/ to 50, and updates status.json.
func (b *Broker) ProcessOnce(ctx context.Context, agentActive bool) (bool, error) {
	ctrlDir, localMode, err := b.ResolveControlDir(ctx)
	if err != nil {
		return false, err
	}
	if b.targetOS() == "windows" && !localMode && !b.IsRunningOscarContainer(ctx) {
		return false, nil
	}
	if ctrlDir == "" {
		return false, nil
	}
	release, acquired, err := acquireAgentLock(b.LockPath)
	if err != nil {
		return false, err
	}
	if !acquired {
		return false, nil
	}
	defer release()

	resultsDir, secretsDir, err := ensureControlStorage(ctrlDir)
	if err != nil {
		return false, err
	}
	b.SweepStaleSecrets(secretsDir)

	popState, rawBytes := popRequestFile(ctrlDir)
	if popState == "NONE" {
		return false, b.writeStatus(ctrlDir, resultsDir, agentActive, false, nil, nil)
	}
	if popState == "UNSAFE" {
		rejID := "rejected-" + newRandomUUIDv4()
		return true, b.recordRejected(
			ctrlDir, resultsDir, agentActive,
			rejID, "unknown", "unknown", b.nowISO(),
			126,
			"Security boundary violation: rejected symlinked, non-regular, or oversized request.json.",
			"unsafe_request_file",
		)
	}

	var rawAny any
	if err := json.Unmarshal(rawBytes, &rawAny); err != nil {
		rejID := "rejected-" + newRandomUUIDv4()
		return true, b.recordRejected(
			ctrlDir, resultsDir, agentActive,
			rejID, "unknown", "unknown", b.nowISO(),
			2,
			"Rejected malformed JSON host-admin request.",
			"malformed_json",
		)
	}
	reqMap, ok := rawAny.(map[string]any)
	if !ok || reqMap == nil {
		rejID := "rejected-" + newRandomUUIDv4()
		return true, b.recordRejected(
			ctrlDir, resultsDir, agentActive,
			rejID, "unknown", "unknown", b.nowISO(),
			2,
			"Rejected non-object host-admin request payload.",
			"malformed_request",
		)
	}

	rawReqID, _ := reqMap["requestId"].(string)
	validReqID := IsValidRequestID(rawReqID)
	safeReqID := rawReqID
	if !validReqID {
		safeReqID = "rejected-" + newRandomUUIDv4()
	}

	actionDisplay := "invalid"
	rawAction, actionIsStr := reqMap["action"].(string)
	if actionIsStr && len(rawAction) <= 128 {
		actionDisplay = stripControlChars(rawAction)
	}

	requestedBy := "unknown"
	if u, uok := reqMap["requestedBy"].(string); uok && strings.TrimSpace(u) != "" {
		cleanU := stripControlChars(strings.TrimSpace(u))
		if len(cleanU) > 128 {
			cleanU = cleanU[:128]
		}
		requestedBy = cleanU
	}

	requestedAt := b.nowISO()
	if ts, tsok := reqMap["requestedAtUtc"].(string); tsok && strings.TrimSpace(ts) != "" {
		cleanTS := stripControlChars(strings.TrimSpace(ts))
		if len(cleanTS) > 64 {
			cleanTS = cleanTS[:64]
		}
		requestedAt = cleanTS
	}

	if !validReqID {
		return true, b.recordRejected(
			ctrlDir, resultsDir, agentActive,
			safeReqID, actionDisplay, requestedBy, requestedAt,
			2,
			"Rejected host-admin request: invalid or missing requestId.",
			"invalid_request_id",
		)
	}

	schemaVal, hasSchema := reqMap["schemaVersion"]
	if !hasSchema {
		schemaVal = 1
	}
	if !IsExactSchemaV1(schemaVal) {
		shredAndUnlink(filepath.Join(secretsDir, safeReqID+".key"))
		return true, b.recordRejected(
			ctrlDir, resultsDir, agentActive,
			safeReqID, actionDisplay, requestedBy, requestedAt,
			2,
			fmt.Sprintf("Rejected host-admin request: unsupported schemaVersion '%v'.", schemaVal),
			"unsupported_schema",
		)
	}

	if !actionIsStr || !IsActionSupportedForOS(rawAction, b.targetOS()) {
		shredAndUnlink(filepath.Join(secretsDir, safeReqID+".key"))
		msg := fmt.Sprintf("Security boundary violation: action '%s' is not in the allowlisted host-agent action set.", actionDisplay)
		if actionIsStr && HostCLIOnlyActions[rawAction] {
			msg = fmt.Sprintf("Security boundary violation: action '%s' is restricted to the host CLI and is strictly refused by the Detached Host-Agent Bridge.", actionDisplay)
		}
		return true, b.recordRejected(
			ctrlDir, resultsDir, agentActive,
			safeReqID, actionDisplay, requestedBy, requestedAt,
			126,
			msg,
			"action_not_allowed",
		)
	}

	var paramsMap map[string]any
	if rawParams, exists := reqMap["params"]; exists && rawParams != nil {
		pm, pmok := rawParams.(map[string]any)
		if !pmok {
			shredAndUnlink(filepath.Join(secretsDir, safeReqID+".key"))
			return true, b.recordRejected(
				ctrlDir, resultsDir, agentActive,
				safeReqID, rawAction, requestedBy, requestedAt,
				2,
				fmt.Sprintf("Security validation failed for '%s': Request 'params' must be a JSON object.", rawAction),
				"invalid_params",
			)
		}
		paramsMap = pm
	}

	vp, valErr := ValidateActionParams(rawAction, paramsMap, requestedBy)
	if valErr != nil {
		shredAndUnlink(filepath.Join(secretsDir, safeReqID+".key"))
		return true, b.recordRejected(
			ctrlDir, resultsDir, agentActive,
			safeReqID, rawAction, requestedBy, requestedAt,
			2,
			fmt.Sprintf("Security validation failed for '%s': %v", rawAction, valErr),
			"invalid_params",
		)
	}

	ephemeralSecret := ""
	if rawAction == "remote-access-enroll" {
		sec, kerr := ConsumeSecretKey(secretsDir, safeReqID)
		if kerr != nil {
			return true, b.recordRejected(
				ctrlDir, resultsDir, agentActive,
				safeReqID, rawAction, requestedBy, requestedAt,
				2,
				fmt.Sprintf("Enrollment rejected: %v", kerr),
				"missing_or_invalid_auth_key",
			)
		}
		ephemeralSecret = sec
	} else {
		shredAndUnlink(filepath.Join(secretsDir, safeReqID+".key"))
	}

	startedAt := b.nowISO()
	runningDoc := TaskResult{
		SchemaVersion:  SchemaVersion,
		RequestID:      safeReqID,
		Action:         rawAction,
		State:          StateRunning,
		RequestedBy:    requestedBy,
		RequestedAtUTC: requestedAt,
		StartedAtUTC:   startedAt,
		CompletedAtUTC: nil,
		ExitCode:       nil,
		Summary:        fmt.Sprintf("Executing %s...", rawAction),
		Data:           map[string]any{},
		RedactedOutput: "",
	}
	_ = writeJSONAtomic(filepath.Join(resultsDir, safeReqID+".json"), runningDoc, 0o644)
	_ = b.writeStatus(ctrlDir, resultsDir, agentActive, true, &safeReqID, &rawAction)

	cancelFlagPath := filepath.Join(ctrlDir, "cancel-"+safeReqID+".flag")
	progressFilePath := filepath.Join(ctrlDir, "progress-"+safeReqID+".json")
	timeout := ActionTimeout(rawAction, vp.WaitForIdleSeconds)
	hbInterval := HeartbeatInterval(rawAction)

	onHeartbeat := func() {
		if rawAction == "wsl-vhdx-compact" {
			b.syncProgressFile(resultsDir, progressFilePath, safeReqID, rawAction, requestedBy, requestedAt, startedAt, vp.Meta)
		}
		_ = b.writeStatus(ctrlDir, resultsDir, agentActive, true, &safeReqID, &rawAction)
	}

	ec := &ExecContext{
		RequestID:         safeReqID,
		Action:            rawAction,
		RequestedBy:       requestedBy,
		Params:            vp,
		EphemeralSecret:   ephemeralSecret,
		ControlDir:        ctrlDir,
		CancelFilePath:    cancelFlagPath,
		ProgressFilePath:  progressFilePath,
		Timeout:           timeout,
		HeartbeatInterval: hbInterval,
		OnHeartbeat:       onHeartbeat,
	}

	var outcome *ExecOutcome
	var execErr error
	func() {
		defer func() {
			shredAndUnlink(filepath.Join(secretsDir, safeReqID+".key"))
			_ = os.Remove(cancelFlagPath)
			_ = os.Remove(progressFilePath)
		}()
		outcome, execErr = b.Executor(ctx, ec)
	}()

	var extraSecrets []string
	if ephemeralSecret != "" {
		extraSecrets = append(extraSecrets, ephemeralSecret)
		ephemeralSecret = ""
	}

	rawOut := ""
	exitCode := 0
	fallbackSummary := ""
	mergedMeta := make(map[string]any, len(vp.Meta)+4)
	for k, v := range vp.Meta {
		mergedMeta[k] = v
	}

	if outcome != nil {
		rawOut = outcome.Output
		exitCode = outcome.ExitCode
		fallbackSummary = outcome.Summary
		for k, v := range outcome.Data {
			mergedMeta[k] = v
		}
	}
	if execErr != nil {
		if exitCode == 0 {
			exitCode = 1
		}
		if rawOut != "" {
			rawOut += "\n"
		}
		rawOut += "ERROR: " + execErr.Error()
		if fallbackSummary == "" {
			fallbackSummary = fmt.Sprintf("Action '%s' failed: %v", rawAction, execErr)
		}
	}

	redacted := RedactOutput(rawOut, extraSecrets...)
	finalState := StateFailed
	switch {
	case exitCode == 0:
		finalState = StateSucceeded
	case exitCode == 130 && rawAction == "os-patch-apply":
		finalState = StateCancelled
		fallbackSummary = "OS patching was cancelled before stopping OSCAR."
	case exitCode == 130 && rawAction == "wsl-vhdx-compact":
		finalState = StateCancelled
		fallbackSummary = "WSL 2 VHDX compaction was cancelled before OSCAR shutdown."
	}

	data := EnrichResultData(rawAction, mergedMeta, redacted)
	if rawAction == "wsl-vhdx-compact" && finalState == StateSucceeded && fallbackSummary == "" {
		bGiB, hasB := data["beforeGiB"]
		aGiB, hasA := data["afterGiB"]
		rGiB, hasR := data["reclaimedGiB"]
		if hasB && hasA && hasR {
			fallbackSummary = fmt.Sprintf("Compacted WSL 2 VHDX: %v GiB -> %v GiB (reclaimed %v GiB).", bGiB, aGiB, rGiB)
		}
	}
	summary := SummarizeResult(rawAction, finalState, exitCode, redacted, fallbackSummary)

	completedAt := b.nowISO()
	finalExit := exitCode
	finalDoc := TaskResult{
		SchemaVersion:  SchemaVersion,
		RequestID:      safeReqID,
		Action:         rawAction,
		State:          finalState,
		RequestedBy:    requestedBy,
		RequestedAtUTC: requestedAt,
		StartedAtUTC:   startedAt,
		CompletedAtUTC: &completedAt,
		ExitCode:       &finalExit,
		Summary:        summary,
		Data:           data,
		RedactedOutput: redacted,
	}
	if err := writeJSONAtomic(filepath.Join(resultsDir, safeReqID+".json"), finalDoc, 0o644); err != nil {
		return true, err
	}
	return true, b.writeStatus(ctrlDir, resultsDir, agentActive, false, nil, nil)
}

func (b *Broker) syncProgressFile(resultsDir, progressPath, reqID, action, requestedBy, requestedAt, startedAt string, meta map[string]any) {
	raw, err := readRegularNoFollowNonBlock(progressPath, 16384)
	if err != nil || len(raw) == 0 {
		return
	}
	var pObj map[string]any
	if err := json.Unmarshal(raw, &pObj); err != nil {
		return
	}
	pState, _ := pObj["state"].(string)
	if pState != StateWaitingForIdle && pState != StateRunning {
		return
	}
	pSummary, _ := pObj["summary"].(string)
	if strings.TrimSpace(pSummary) == "" {
		pSummary = fmt.Sprintf("Executing %s...", action)
	}
	cancellable, _ := pObj["cancellable"].(bool)
	doc := TaskResult{
		SchemaVersion:  SchemaVersion,
		RequestID:      reqID,
		Action:         action,
		State:          pState,
		Cancellable:    &cancellable,
		RequestedBy:    requestedBy,
		RequestedAtUTC: requestedAt,
		StartedAtUTC:   startedAt,
		CompletedAtUTC: nil,
		ExitCode:       nil,
		Summary:        CapUTF8Bytes(pSummary, MaxSummaryBytes),
		Data:           meta,
		RedactedOutput: "",
	}
	_ = writeJSONAtomic(filepath.Join(resultsDir, reqID+".json"), doc, 0o644)
}

// AgentWatch runs a continuous detached polling loop (primarily for Windows Scheduled Task
// `agent-watch`), stopping cleanly if context is cancelled or Windows host-admin-bridge.disabled appears.
func (b *Broker) AgentWatch(ctx context.Context) error {
	var lastHeartbeat time.Time
	ticker := time.NewTicker(1 * time.Second)
	defer ticker.Stop()

	for {
		if isHostAdminBridgeDisabledWindows() {
			return nil
		}
		ctrlDir, _, err := b.ResolveControlDir(ctx)
		if err == nil && ctrlDir != "" {
			reqPath := filepath.Join(ctrlDir, "request.json")
			_, statErr := os.Lstat(reqPath)
			hasReq := statErr == nil
			needHeartbeat := time.Since(lastHeartbeat) >= 30*time.Second
			if hasReq || needHeartbeat {
				_, _ = b.ProcessOnce(ctx, true)
				lastHeartbeat = time.Now()
			}
		} else if time.Since(lastHeartbeat) >= 5*time.Second {
			_, _ = b.ProcessOnce(ctx, true)
			lastHeartbeat = time.Now()
		}

		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
		}
	}
}

// ReadStatus reads <ctrlDir>/status.json safely (rejecting symlinks and oversized files).
// Returns (doc, rawJSON, found, ctrlDir, err).
func (b *Broker) ReadStatus(ctx context.Context) (*StatusDocument, []byte, bool, string, error) {
	ctrlDir, _, err := b.ResolveControlDir(ctx)
	if err != nil {
		return nil, nil, false, "", err
	}
	if ctrlDir == "" {
		return nil, nil, false, "", nil
	}
	statusPath := filepath.Join(ctrlDir, "status.json")
	raw, rerr := readRegularNoFollowNonBlock(statusPath, MaxOutputBytes+65536)
	if rerr != nil {
		if os.IsNotExist(rerr) {
			return nil, nil, false, ctrlDir, nil
		}
		return nil, nil, false, ctrlDir, rerr
	}
	var doc StatusDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, raw, true, ctrlDir, err
	}
	return &doc, raw, true, ctrlDir, nil
}

// IsAgentServiceActive performs a read-only check of the host's native bridge scheduler
// (Linux systemd timer or Windows Scheduled Task).
func IsAgentServiceActive(ctx context.Context) bool {
	if runtime.GOOS == "windows" {
		tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		out, err := exec.CommandContext(tctx, "schtasks.exe", "/Query", "/TN", "OSCAR-HostAdminAgent", "/FO", "LIST").Output()
		if err != nil {
			return false
		}
		lower := strings.ToLower(string(out))
		return strings.Contains(lower, "oscar-hostadminagent") && !strings.Contains(lower, "status:       disabled") && !strings.Contains(lower, "status:\tdisabled")
	}
	if runtime.GOOS == "linux" {
		if _, err := exec.LookPath("systemctl"); err != nil {
			return false
		}
		tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		err := exec.CommandContext(tctx, "systemctl", "--no-ask-password", "is-active", "--quiet", "oscar-host-admin-agent.timer").Run()
		return err == nil
	}
	return false
}

// FormatHumanStatus formats human-readable `host-admin status` output matching
// oscar-host-admin.{sh,ps1}.
func FormatHumanStatus(doc *StatusDocument, ctrlDir string, serviceActive bool) string {
	var sb strings.Builder
	stateStr := "inactive"
	if serviceActive {
		stateStr = "active"
	}
	if runtime.GOOS == "windows" {
		sb.WriteString("OSCAR Detached Host-Agent Admin Bridge (Windows)\n")
		sb.WriteString("================================================\n")
		fmt.Fprintf(&sb, "Scheduled Task:  %s (OSCAR-HostAdminAgent)\n", stateStr)
	} else {
		sb.WriteString("OSCAR Detached Host-Agent Admin Bridge\n")
		sb.WriteString("======================================\n")
		fmt.Fprintf(&sb, "Systemd Timer:   %s (oscar-host-admin-agent.timer)\n", stateStr)
		dirLabel := ctrlDir
		if dirLabel == "" {
			dirLabel = "not initialized"
		}
		fmt.Fprintf(&sb, "Control Dir:     %s\n", dirLabel)
	}
	if doc == nil {
		if runtime.GOOS == "windows" {
			sb.WriteString("Status Snapshot: not yet published (run '.\\oscar.bat host-admin install-agent')\n")
		} else {
			sb.WriteString("Status Snapshot: not yet published (run `sudo ./oscar.sh host-admin install-agent`)\n")
		}
		return sb.String()
	}
	activeAct := "None"
	if doc.ActiveAction != nil && *doc.ActiveAction != "" {
		activeAct = *doc.ActiveAction
	}
	fmt.Fprintf(&sb, "Agent Active:    %s\n", titleBool(doc.AgentActive))
	fmt.Fprintf(&sb, "OSCAR Version:   %s\n", doc.OscarVersion)
	fmt.Fprintf(&sb, "Last Heartbeat:  %s\n", doc.LastHeartbeatUTC)
	fmt.Fprintf(&sb, "Busy:            %s (activeAction=%s)\n", titleBool(doc.Busy), activeAct)
	fmt.Fprintf(&sb, "Allowlisted Ops: %d\n", len(doc.SupportedActions))
	fmt.Fprintf(&sb, "Recent Tasks:    %d\n", len(doc.RecentTasks))
	limit := len(doc.RecentTasks)
	if limit > 5 {
		limit = 5
	}
	for _, t := range doc.RecentTasks[:limit] {
		rcStr := "None"
		if t.ExitCode != nil {
			rcStr = fmt.Sprintf("%d", *t.ExitCode)
		}
		fmt.Fprintf(&sb, "  - [%s] %s (%s) rc=%s: %s\n", t.State, t.Action, t.RequestID, rcStr, t.Summary)
	}
	return sb.String()
}

func titleBool(b bool) string {
	if b {
		return "True"
	}
	return "False"
}

func ensureControlStorage(ctrlDir string) (resultsDir, secretsDir string, err error) {
	if err := ensureDirContainerOwned(ctrlDir, 0o755); err != nil {
		return "", "", err
	}
	resultsDir = filepath.Join(ctrlDir, "results")
	if err := ensureDirContainerOwned(resultsDir, 0o755); err != nil {
		return "", "", err
	}
	secretsDir = filepath.Join(ctrlDir, "secrets")
	if err := ensureDirContainerOwned(secretsDir, 0o700); err != nil {
		return "", "", err
	}
	return resultsDir, secretsDir, nil
}

func popRequestFile(ctrlDir string) (state string, raw []byte) {
	reqPath := filepath.Join(ctrlDir, "request.json")
	fi, err := os.Lstat(reqPath)
	if err != nil {
		if os.IsNotExist(err) {
			return "NONE", nil
		}
		return "UNSAFE", nil
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() || fi.Size() > MaxRequestBytes {
		_ = os.Remove(reqPath)
		return "UNSAFE", nil
	}
	var rb [8]byte
	_, _ = rand.Read(rb[:])
	claimedPath := filepath.Join(ctrlDir, ".claimed-"+hex.EncodeToString(rb[:]))
	if err := os.Rename(reqPath, claimedPath); err != nil {
		if os.IsNotExist(err) {
			return "NONE", nil
		}
		return "UNSAFE", nil
	}
	defer func() { _ = os.Remove(claimedPath) }()
	data, rerr := readRegularNoFollowNonBlock(claimedPath, MaxRequestBytes)
	if rerr != nil {
		return "UNSAFE", nil
	}
	return "OK", data
}

func (b *Broker) recordRejected(
	ctrlDir, resultsDir string,
	agentActive bool,
	reqID, action, requestedBy, requestedAt string,
	exitCode int,
	message, reasonCode string,
) error {
	ts := b.nowISO()
	cleanMsg := RedactOutput(message)
	rc := exitCode
	doc := TaskResult{
		SchemaVersion:  SchemaVersion,
		RequestID:      reqID,
		Action:         action,
		State:          StateFailed,
		RequestedBy:    requestedBy,
		RequestedAtUTC: requestedAt,
		StartedAtUTC:   ts,
		CompletedAtUTC: &ts,
		ExitCode:       &rc,
		Summary:        CapUTF8Bytes(cleanMsg, MaxSummaryBytes),
		Data:           map[string]any{"rejected": true, "reason": reasonCode},
		RedactedOutput: cleanMsg,
	}
	if err := writeJSONAtomic(filepath.Join(resultsDir, reqID+".json"), doc, 0o644); err != nil {
		return err
	}
	return b.writeStatus(ctrlDir, resultsDir, agentActive, false, nil, nil)
}

func (b *Broker) writeStatus(
	ctrlDir, resultsDir string,
	agentActive, busy bool,
	activeRequestID, activeAction *string,
) error {
	protectID := ""
	if activeRequestID != nil {
		protectID = *activeRequestID
	}
	recentTasks, latestByAction := scanAndPruneResults(resultsDir, protectID)
	doc := StatusDocument{
		SchemaVersion:    SchemaVersion,
		AgentActive:      agentActive,
		HostOS:           b.targetOS(),
		HostArch:         NormalizedArch(),
		OscarVersion:     b.OscarVersion,
		LastHeartbeatUTC: b.nowISO(),
		Busy:             busy,
		ActiveRequestID:  activeRequestID,
		ActiveAction:     activeAction,
		SupportedActions: SupportedActionsForOS(b.targetOS()),
		RecentTasks:      recentTasks,
		LatestByAction:   latestByAction,
	}
	return writeJSONAtomic(filepath.Join(ctrlDir, "status.json"), doc, 0o644)
}

func scanAndPruneResults(resultsDir, protectRequestID string) ([]TaskSummary, map[string]TaskSummary) {
	type rec struct {
		sortTS  string
		mtimeNS int64
		name    string
		doc     TaskResult
	}
	entries, err := os.ReadDir(resultsDir)
	if err != nil {
		return []TaskSummary{}, map[string]TaskSummary{}
	}
	var records []rec
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".json") || strings.HasPrefix(name, ".") {
			continue
		}
		full := filepath.Join(resultsDir, name)
		fi, lerr := os.Lstat(full)
		if lerr != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() || fi.Size() > MaxOutputBytes+65536 {
			continue
		}
		raw, rerr := readRegularNoFollowNonBlock(full, MaxOutputBytes+65536)
		if rerr != nil {
			continue
		}
		var doc TaskResult
		if err := json.Unmarshal(raw, &doc); err != nil || doc.RequestID == "" {
			continue
		}
		sortTS := ""
		if doc.CompletedAtUTC != nil && *doc.CompletedAtUTC != "" {
			sortTS = *doc.CompletedAtUTC
		} else if doc.StartedAtUTC != "" {
			sortTS = doc.StartedAtUTC
		} else {
			sortTS = doc.RequestedAtUTC
		}
		records = append(records, rec{
			sortTS:  sortTS,
			mtimeNS: fi.ModTime().UnixNano(),
			name:    name,
			doc:     doc,
		})
	}

	sort.Slice(records, func(i, j int) bool {
		if records[i].sortTS != records[j].sortTS {
			return records[i].sortTS > records[j].sortTS
		}
		if records[i].mtimeNS != records[j].mtimeNS {
			return records[i].mtimeNS > records[j].mtimeNS
		}
		return records[i].name > records[j].name
	})

	if len(records) > MaxRetainedResults {
		for _, old := range records[MaxRetainedResults:] {
			if protectRequestID != "" && old.doc.RequestID == protectRequestID {
				continue
			}
			_ = os.Remove(filepath.Join(resultsDir, old.name))
		}
		records = records[:MaxRetainedResults]
	}

	recent := make([]TaskSummary, 0, MaxRecentTasks)
	latest := make(map[string]TaskSummary)
	for i, r := range records {
		sv := r.doc.SummaryView()
		if i < MaxRecentTasks {
			recent = append(recent, sv)
		}
		if r.doc.Action != "" {
			if _, exists := latest[r.doc.Action]; !exists {
				latest[r.doc.Action] = sv
			}
		}
	}
	return recent, latest
}

func writeJSONAtomic(dstPath string, v any, mode os.FileMode) error {
	raw, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	return atomicWriteFileReplaceSymlink(dstPath, raw, mode)
}

func stripControlChars(s string) string {
	var sb strings.Builder
	sb.Grow(len(s))
	for _, r := range s {
		if r < 32 || r == 127 {
			continue
		}
		sb.WriteRune(r)
	}
	return sb.String()
}

func newRandomUUIDv4() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}
