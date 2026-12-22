package update

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// Manager executes OSCAR signed system-update checks, bridge polling, WAITING_FOR_BACKUP
// coordination, atomic staging/upgrade, health verification, automatic rollback, and pruning.
type Manager struct {
	ReleaseDir string
	Runner     *oscarRt.Runner
	ControlDir string // optional explicit override
	Stdout     io.Writer
	Stderr     io.Writer
	Now        func() time.Time
	// HealthCheckFunc optionally overrides the post-upgrade HTTPS /healthz probe in unit tests.
	HealthCheckFunc func(ctx context.Context, port string) error
	// SetupUpgradeFunc optionally overrides the oscar-setup.{sh,ps1} upgrade/start subprocess in tests.
	SetupUpgradeFunc func(ctx context.Context, dir, verb string) (string, error)

	logMu    sync.Mutex
	logLines []string
}

// NewManager constructs a signed system-update Manager for releaseDir.
func NewManager(releaseDir string, runner *oscarRt.Runner) *Manager {
	if runner == nil {
		if r, err := oscarRt.NewRunner(releaseDir, "auto"); err == nil {
			runner = r
		}
	}
	return &Manager{
		ReleaseDir: releaseDir,
		Runner:     runner,
		Stdout:     io.Discard,
		Stderr:     io.Discard,
		Now:        func() time.Time { return time.Now().UTC() },
	}
}

func (m *Manager) nowISO() string {
	if m.Now != nil {
		return m.Now().UTC().Format(time.RFC3339)
	}
	return time.Now().UTC().Format(time.RFC3339)
}

func (m *Manager) logf(format string, args ...any) {
	line := fmt.Sprintf("[%s] %s", m.nowISO(), fmt.Sprintf(format, args...))
	if len(line) > MaxLogLineChars {
		line = line[:MaxLogLineChars]
	}
	m.logMu.Lock()
	m.logLines = append(m.logLines, line)
	if len(m.logLines) > MaxLogTailLines {
		m.logLines = m.logLines[len(m.logLines)-MaxLogTailLines:]
	}
	m.logMu.Unlock()
	if m.Stderr != nil && m.Stderr != io.Discard {
		fmt.Fprintln(m.Stderr, line)
	}
}

func (m *Manager) logTail() string {
	m.logMu.Lock()
	defer m.logMu.Unlock()
	return strings.Join(m.logLines, "\n")
}

func readEnvOrExampleVersion(releaseDir string) string {
	for _, name := range []string{".env", ".env.example"} {
		if ef, err := oscarRt.LoadEnvFile(filepath.Join(releaseDir, name)); err == nil {
			if v := strings.TrimSpace(ef.Get("OSCAR_VERSION", "")); v != "" {
				return v
			}
		}
	}
	return "unknown"
}

func (m *Manager) CurrentVersion() string {
	return readEnvOrExampleVersion(m.ReleaseDir)
}

func (m *Manager) resolveHostIPCDir() string {
	ipcRoot := strings.TrimSpace(os.Getenv("OSCAR_HOST_IPC_DIR"))
	if ipcRoot == "" {
		if ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env")); err == nil {
			ipcRoot = strings.TrimSpace(ef.Get("OSCAR_HOST_IPC_DIR", ""))
		}
	}
	if ipcRoot == "" {
		return filepath.Join(m.ReleaseDir, "host-ipc")
	}
	if filepath.IsAbs(ipcRoot) {
		return ipcRoot
	}
	return filepath.Join(m.ReleaseDir, ipcRoot)
}

// ResolveControlDir resolves <ctrlDir> with zero Docker calls when OSCAR_UPDATE_CONTROL_DIR
// or ./host-ipc exists, rejecting symlinks fail-closed.
func (m *Manager) ResolveControlDir(ctx context.Context) (string, bool, error) {
	if strings.TrimSpace(m.ControlDir) != "" {
		if err := oscarRt.CheckPathIsSafeDir(m.ControlDir); err != nil {
			return "", false, err
		}
		return m.ControlDir, true, nil
	}
	if env := strings.TrimSpace(os.Getenv("OSCAR_UPDATE_CONTROL_DIR")); env != "" {
		if err := oscarRt.CheckPathIsSafeDir(env); err != nil {
			return "", false, err
		}
		return env, true, nil
	}
	ipcRoot := m.resolveHostIPCDir()
	if fi, err := os.Lstat(ipcRoot); err == nil {
		if fi.Mode()&os.ModeSymlink != 0 {
			return "", false, fmt.Errorf("refusing symlinked host IPC directory: %s", ipcRoot)
		}
		if err := oscarRt.CheckPathIsSafeDir(ipcRoot); err != nil {
			return "", false, err
		}
		if fi.IsDir() {
			ctrl := filepath.Join(ipcRoot, "update-control")
			if cfi, cerr := os.Lstat(ctrl); cerr == nil && cfi.Mode()&os.ModeSymlink != 0 {
				return "", false, fmt.Errorf("refusing symlinked update-control directory: %s", ctrl)
			}
			return ctrl, true, nil
		}
	}
	// Legacy pre-4.4.0 Unix volume fallback
	if runtime.GOOS != "windows" && m.Runner != nil {
		vol := strings.TrimSpace(os.Getenv("OSCAR_STATE_VOLUME"))
		if vol == "" {
			vol = "oscar_oscar_state"
		}
		if out, _, err := m.Runner.RunDocker(ctx, nil, "volume", "inspect", "--format", "{{.Mountpoint}}", vol); err == nil {
			mp := strings.TrimSpace(out)
			if mp != "" {
				if fi, lerr := os.Lstat(mp); lerr == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0 {
					if _, cerr := os.Lstat(filepath.Join(mp, "config.json")); cerr == nil {
						return filepath.Join(mp, ".moduledata", "update-control"), false, nil
					}
				}
			}
		}
	}
	return "", false, nil
}

func (m *Manager) isGUIUpdateEnabled() bool {
	if _, err := os.Lstat(defaultBridgeDisabledMarker()); err == nil {
		return false
	}
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env")); err == nil {
		v := strings.ToLower(strings.TrimSpace(ef.Get("OSCAR_GUI_UPDATE", "enabled")))
		if v == "disabled" || v == "false" || v == "0" {
			return false
		}
	}
	return true
}

func (m *Manager) isBackupPossible(ctx context.Context) bool {
	if isUSBBackupAttached(ctx, m.ReleaseDir) {
		return true
	}
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env")); err == nil {
		return strings.EqualFold(strings.TrimSpace(ef.Get("OSCAR_BACKUP_MODE", "")), "single")
	}
	return false
}

// GetChannel reads the active release channel ("stable" or "dev") from channel.json,
// OSCAR_UPDATE_CHANNEL env, or .env (default "stable").
func (m *Manager) GetChannel(ctx context.Context) string {
	if ctrlDir, _, err := m.ResolveControlDir(ctx); err == nil && ctrlDir != "" {
		if raw, rerr := readRegularNoFollowNonBlock(filepath.Join(ctrlDir, "channel.json"), 16384); rerr == nil {
			var doc ChannelDocument
			if json.Unmarshal(raw, &doc) == nil {
				ch := strings.ToLower(strings.TrimSpace(doc.Channel))
				if ch == "stable" || ch == "dev" {
					return ch
				}
			}
		}
	}
	if env := strings.ToLower(strings.TrimSpace(os.Getenv("OSCAR_UPDATE_CHANNEL"))); env == "stable" || env == "dev" {
		return env
	}
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env")); err == nil {
		if v := strings.ToLower(strings.TrimSpace(ef.Get("OSCAR_UPDATE_CHANNEL", ""))); v == "stable" || v == "dev" {
			return v
		}
	}
	return "stable"
}

// SetChannel persists channel ("stable" or "dev") atomically to <ctrlDir>/channel.json (0600, 10001:10001).
func (m *Manager) SetChannel(ctx context.Context, channel string) error {
	ch := strings.ToLower(strings.TrimSpace(channel))
	if ch != "stable" && ch != "dev" {
		return fmt.Errorf("invalid release channel %q (expected 'stable' or 'dev')", channel)
	}
	ctrlDir, _, err := m.ResolveControlDir(ctx)
	if err != nil {
		return err
	}
	if ctrlDir == "" {
		ctrlDir = filepath.Join(m.resolveHostIPCDir(), "update-control")
	}
	if err := ensureUpdateControlDir(ctrlDir); err != nil {
		return err
	}
	doc := ChannelDocument{
		Channel:   ch,
		UpdatedAt: m.nowISO(),
		UpdatedBy: "cli",
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteReplaceSymlink(filepath.Join(ctrlDir, "channel.json"), append(raw, '\n'), 0o600, true)
}

// Check queries GitHub Releases (zero-login HTTPS) and reports whether an update is available.
func (m *Manager) Check(ctx context.Context, channel string) (CheckResult, error) {
	ch := strings.ToLower(strings.TrimSpace(channel))
	if ch == "" {
		ch = m.GetChannel(ctx)
	}
	if ch != "stable" && ch != "dev" {
		return CheckResult{}, fmt.Errorf("invalid channel %q (expected stable or dev)", channel)
	}
	baseURL, allowCustom, err := ResolveGitHubBaseURL()
	if err != nil {
		return CheckResult{}, err
	}
	latest, err := DiscoverLatestVersion(ctx, baseURL, allowCustom, ch)
	if err != nil {
		return CheckResult{}, err
	}
	cur := m.CurrentVersion()
	dlURL := fmt.Sprintf("%s/releases/download/v%s/oscar-%s.zip", baseURL, latest, latest)
	sha, _ := FetchExpectedSHA256(ctx, dlURL+".sha256", allowCustom)

	updateAvail := false
	if ValidateSemVer(cur) && ValidateSemVer(latest) {
		updateAvail = CompareSemver(latest, cur) > 0
	} else if cur != latest {
		updateAvail = true
	}

	return CheckResult{
		CurrentVersion:      cur,
		Channel:             ch,
		IsPrerelease:        IsPrerelease(latest),
		LatestVersion:       latest,
		UpdateAvailable:     updateAvail,
		RequiresGitHubLogin: false,
		DownloadURL:         dlURL,
		ExpectedSHA256:      sha,
	}, nil
}

// ReadStatus reads <ctrlDir>/status.json if available, or returns a FallbackStatusSummary.
func (m *Manager) ReadStatus(ctx context.Context) (*StatusDocument, []byte, FallbackStatusSummary, error) {
	fallback := FallbackStatusSummary{
		CurrentVersion:   m.CurrentVersion(),
		ReleaseChannel:   m.GetChannel(ctx),
		AgentActive:      isBridgeAgentActive(ctx),
		ReleaseDir:       m.ReleaseDir,
		AvailableDiskGiB: availableDiskGiB(m.ReleaseDir),
	}
	ctrlDir, _, err := m.ResolveControlDir(ctx)
	if err != nil {
		return nil, nil, fallback, err
	}
	if ctrlDir == "" {
		return nil, nil, fallback, nil
	}
	raw, rerr := readRegularNoFollowNonBlock(filepath.Join(ctrlDir, "status.json"), 512*1024)
	if rerr != nil {
		if os.IsNotExist(rerr) {
			return nil, nil, fallback, nil
		}
		return nil, nil, fallback, rerr
	}
	var doc StatusDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, raw, fallback, err
	}
	return &doc, raw, fallback, nil
}

type statusExtra struct {
	Cancellable bool
	WaitElapsed int
	WaitBudget  int
	WaitReason  string
	TargetVer   string
	RequestID   string
	Action      string
	ReleaseDir  string
	CurrentVer  string
}

func (m *Manager) writeStatus(ctx context.Context, ctrlDir, state, stage string, pct int, msg string, ext statusExtra) error {
	if ctrlDir == "" {
		return nil
	}
	if err := ensureUpdateControlDir(ctrlDir); err != nil {
		return err
	}
	curVer := ext.CurrentVer
	if curVer == "" {
		curVer = m.CurrentVersion()
	}
	relDir := ext.ReleaseDir
	if relDir == "" {
		relDir = m.ReleaseDir
	}
	now := m.nowISO()
	doc := StatusDocument{
		AgentActive:        isBridgeAgentActive(ctx),
		GUIUpdateEnabled:   m.isGUIUpdateEnabled(),
		BackupPossible:     m.isBackupPossible(ctx),
		State:              state,
		Stage:              stage,
		ProgressPercent:    pct,
		CurrentVersion:     curVer,
		ReleaseDir:         relDir,
		AvailableDiskGiB:   availableDiskGiB(relDir),
		UpdatedAt:          now,
		Cancellable:        ext.Cancellable,
		WaitElapsedSeconds: ext.WaitElapsed,
		WaitBudgetSeconds:  ext.WaitBudget,
		WaitReason:         ext.WaitReason,
		TargetVersion:      ext.TargetVer,
		Message:            msg,
		LogTail:            m.logTail(),
	}
	if ext.RequestID != "" || ext.Action != "" {
		doc.ActiveJob = &ActiveJob{
			RequestID:       ext.RequestID,
			Action:          ext.Action,
			State:           state,
			Stage:           stage,
			ProgressPercent: pct,
			TargetVersion:   ext.TargetVer,
			Message:         msg,
			UpdatedAt:       now,
		}
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return atomicWriteReplaceSymlink(filepath.Join(ctrlDir, "status.json"), append(raw, '\n'), 0o600, true)
}

// WriteCompletedStatus writes the post-upgrade COMPLETED status document anchored to the
// newly promoted release directory and version.
func (m *Manager) WriteCompletedStatus(ctx context.Context, targetVer, reqID, action string) error {
	ctrlDir, _, err := m.ResolveControlDir(ctx)
	if err != nil {
		return err
	}
	if ctrlDir == "" {
		ctrlDir = filepath.Join(m.resolveHostIPCDir(), "update-control")
	}
	return m.writeStatus(ctx, ctrlDir, StateCompleted, StageCompleted, 100,
		fmt.Sprintf("Successfully upgraded OSCAR to v%s.", targetVer),
		statusExtra{
			TargetVer:  targetVer,
			RequestID:  reqID,
			Action:     action,
			ReleaseDir: m.ReleaseDir,
			CurrentVer: targetVer,
		})
}

// WriteIdleStatus publishes an IDLE bridge status document (used by native OS
// bridge installers enable-ui-bridge / install-agent / disable-ui-bridge).
// When preserveTerminal is true, an existing RUNNING/COMPLETED/FAILED/ROLLED_BACK
// status.json is preserved untouched.
func (m *Manager) WriteIdleStatus(ctx context.Context, preserveTerminal bool, action, msg string) error {
	ctrlDir, _, err := m.ResolveControlDir(ctx)
	if err != nil {
		return err
	}
	if ctrlDir == "" {
		ctrlDir = filepath.Join(m.resolveHostIPCDir(), "update-control")
	}
	if preserveTerminal {
		if existing, _, _, rerr := m.ReadStatus(ctx); rerr == nil && existing != nil {
			switch existing.State {
			case StateRunning, StateCompleted, StateFailed, StateRolledBack:
				return nil
			}
		}
	}
	if strings.TrimSpace(msg) == "" {
		msg = "Ready for system updates."
	}
	return m.writeStatus(ctx, ctrlDir, StateIdle, StageIdle, 0, msg, statusExtra{Action: action})
}

// PollBridge processes at most one queued <ctrlDir>/request.json from SystemUpdateHostBridge,
// enforcing non-blocking lock, Windows #244 stopped-stack quiescence, and strict bridge locks
// (allowUnsigned=false, allowDowngrade=false, compactVhdx=false).
func (m *Manager) PollBridge(ctx context.Context) error {
	if !m.isGUIUpdateEnabled() {
		return nil
	}
	ctrlDir, localMode, err := m.ResolveControlDir(ctx)
	if err != nil {
		return err
	}
	// Windows PR #244 stopped-stack quiescence when not in local host-ipc mode:
	// probe exact running oscar container labels before returning or touching legacy state.
	if runtime.GOOS == "windows" && !localMode && !m.isRunningOscarContainer(ctx) {
		return nil
	}
	if ctrlDir == "" {
		return nil
	}
	release, acquired, err := acquireUpdateLock()
	if err != nil {
		return err
	}
	if !acquired {
		return nil
	}
	defer release()

	if err := ensureUpdateControlDir(ctrlDir); err != nil {
		return err
	}

	reqPath := filepath.Join(ctrlDir, "request.json")
	fi, lerr := os.Lstat(reqPath)
	if lerr != nil {
		if os.IsNotExist(lerr) {
			// Refresh idle heartbeat if status.json is missing or stale
			if _, serr := os.Lstat(filepath.Join(ctrlDir, "status.json")); os.IsNotExist(serr) {
				_ = m.writeStatus(ctx, ctrlDir, StateIdle, StageIdle, 0, "Ready for system updates.", statusExtra{})
			}
			return nil
		}
		return nil
	}
	maxReq := int64(256 * 1024)
	if runtime.GOOS == "windows" {
		maxReq = 64 * 1024
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() || fi.Size() > maxReq {
		_ = os.Remove(reqPath)
		_ = m.writeStatus(ctx, ctrlDir, StateFailed, StageFailed, 0,
			"Security boundary violation: rejected symlinked, non-regular, or oversized update request.json.", statusExtra{})
		return nil
	}
	var rb [8]byte
	_, _ = rand.Read(rb[:])
	claimed := filepath.Join(ctrlDir, ".claimed-"+hex.EncodeToString(rb[:]))
	if err := os.Rename(reqPath, claimed); err != nil {
		return nil
	}
	raw, rerr := readRegularNoFollowNonBlock(claimed, maxReq)
	_ = os.Remove(claimed)
	if rerr != nil {
		_ = m.writeStatus(ctx, ctrlDir, StateFailed, StageFailed, 0,
			"Security boundary violation: rejected unsafe update request.json.", statusExtra{})
		return nil
	}
	var req RequestDocument
	if err := json.Unmarshal(raw, &req); err != nil {
		_ = m.writeStatus(ctx, ctrlDir, StateFailed, StageFailed, 0,
			"Rejected malformed JSON system update request.", statusExtra{})
		return nil
	}
	if req.Action != "upgrade-github" && req.Action != "upgrade-staged" {
		if runtime.GOOS == "windows" || strings.TrimSpace(req.Action) == "" {
			_ = m.writeStatus(ctx, ctrlDir, StateFailed, StageFailed, 0,
				fmt.Sprintf("Rejected unsupported update request action: %q", req.Action),
				statusExtra{RequestID: req.RequestID, Action: req.Action})
		} else {
			_ = m.writeStatus(ctx, ctrlDir, StateIdle, StageIdle, 0,
				fmt.Sprintf("Ignored unsupported update request action: %q", req.Action), statusExtra{})
		}
		return nil
	}

	waitSec := DefaultWaitForBackupSec
	if req.WaitForBackupSeconds != nil {
		waitSec = *req.WaitForBackupSeconds
	}
	if waitSec < 0 {
		waitSec = 0
	}
	if waitSec > MaxWaitForBackupSec {
		waitSec = MaxWaitForBackupSec
	}

	opts := ApplyOptions{
		Action:               req.Action,
		RequestID:            req.RequestID,
		Version:              strings.TrimSpace(req.TargetVersion),
		ExpectedSHA256:       strings.TrimSpace(req.ExpectedSHA256),
		BundleFileName:       strings.TrimSpace(req.BundleFileName),
		Staged:               req.Action == "upgrade-staged",
		BackupFirst:          req.CreateBackupFirst,
		WaitForBackupSeconds: waitSec,
		// Bridge hard lock: NEVER allow unsigned, downgrade, or VHDX compact over IPC!
		AllowUnsigned:  false,
		AllowDowngrade: false,
		CompactVHDX:    false,
	}
	// Run directly (lock already held by PollBridge)
	err = m.applyUnlocked(ctx, ctrlDir, opts)
	if err != nil {
		var ece *ExitCodeError
		if errors.As(err, &ece) && ece.Code == 130 {
			// Bridge cancel returns exit 0 cleanly
			return nil
		}
		return &BridgeRequestError{Err: err}
	}
	return nil
}

// Apply performs a full signed OSCAR system update with lock acquisition, signal-safe
// maintenance pause, WAITING_FOR_BACKUP + cancel-wait.json handling, preflight storage
// guardrail warning, Ed25519 verification, safe ZIP extraction, state carry-over,
// oscar-setup upgrade handoff, HTTPS /healthz verification, automatic rollback, and pruning.
func (m *Manager) Apply(ctx context.Context, opts ApplyOptions) error {
	if opts.Action == "" {
		opts.Action = "cli-apply"
	}
	if opts.RequestID == "" {
		var rb [6]byte
		_, _ = rand.Read(rb[:])
		opts.RequestID = "cli-" + hex.EncodeToString(rb[:])
	}
	if opts.WaitForBackupSeconds < 0 {
		opts.WaitForBackupSeconds = 0
	}
	if opts.WaitForBackupSeconds > MaxWaitForBackupSec {
		return fmt.Errorf("--wait-for-backup-seconds must be between 0 and %d", MaxWaitForBackupSec)
	}

	ctrlDir, _, err := m.ResolveControlDir(ctx)
	if err != nil {
		return err
	}
	if ctrlDir == "" {
		ctrlDir = filepath.Join(m.resolveHostIPCDir(), "update-control")
	}

	release, acquired, err := acquireUpdateLock()
	if err != nil {
		return err
	}
	if !acquired {
		return errors.New("another OSCAR system update is already in progress")
	}
	defer release()

	return m.applyUnlocked(ctx, ctrlDir, opts)
}

func (m *Manager) applyUnlocked(ctx context.Context, ctrlDir string, opts ApplyOptions) error {
	isBridge := !strings.HasPrefix(opts.Action, "cli-")
	if isBridge {
		opts.AllowUnsigned = false
		opts.AllowDowngrade = false
		opts.CompactVHDX = false
	}

	if err := ensureUpdateControlDir(ctrlDir); err != nil {
		return err
	}

	// Signal-safe maintenance pause (PR #241 / #318): ALWAYS clear marker & restart timer on exit or signal
	resumeBackupTimer := pauseContinualBackup(ctx)
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	sigDone := make(chan struct{})
	go func() {
		select {
		case <-sigCh:
			resumeBackupTimer()
		case <-sigDone:
		}
	}()
	defer func() {
		close(sigDone)
		signal.Stop(sigCh)
		resumeBackupTimer()
	}()

	failUpdate := func(msg string, targetVer string, extra ...statusExtra) error {
		ext := statusExtra{
			TargetVer: targetVer,
			RequestID: opts.RequestID,
			Action:    opts.Action,
		}
		if len(extra) > 0 {
			ext = extra[0]
			ext.TargetVer = targetVer
			ext.RequestID = opts.RequestID
			ext.Action = opts.Action
		}
		m.logf("ERROR: %s", msg)
		_ = m.writeStatus(ctx, ctrlDir, StateFailed, StageFailed, 0, msg, ext)
		return errors.New(msg)
	}

	// 1. WAITING_FOR_BACKUP queue gate ahead of CHECKING (PR #279)
	if cancelled, waitErr := m.waitForInFlightBackups(ctx, ctrlDir, opts); waitErr != nil {
		return waitErr
	} else if cancelled {
		if !isBridge && runtime.GOOS == "windows" {
			return &ExitCodeError{Code: 130, Err: errors.New("update cancelled while waiting for in-flight backup")}
		}
		return nil
	}

	// 2. CHECKING stage + preflight versioned-release storage guardrail warning!
	_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageChecking, 10, "Running pre-flight update checks...",
		statusExtra{TargetVer: opts.Version, RequestID: opts.RequestID, Action: opts.Action})

	// New live-ops guardrail: warn (non-fatal, stderr + log ONLY — never stdout!) if
	// OSCAR_ARCHIVE_DIR or OSCAR_BACKUP_DIR resolves inside a versioned release directory.
	for _, w := range lifecycle.CheckStoragePathsInVersionedRelease(m.ReleaseDir) {
		m.logf("WARNING: %s", w)
	}

	// Disk headroom check
	minDisk := DefaultMinDiskGiB
	if raw := strings.TrimSpace(os.Getenv("OSCAR_UPDATE_MIN_DISK_GIB")); raw != "" {
		if f, ferr := strconv.ParseFloat(raw, 64); ferr == nil && f >= 0 {
			minDisk = f
		}
	}
	if avail := availableDiskGiB(m.ReleaseDir); avail > 0 && avail < minDisk {
		return failUpdate(fmt.Sprintf("insufficient free disk space (%.1f GiB available, %.1f GiB required)", avail, minDisk), opts.Version)
	}

	// Private 0700 work directory for TOCTOU-safe copy-in, hashing, verification, and extraction
	workDir, err := os.MkdirTemp("", "oscar-update-work-")
	if err != nil {
		return failUpdate(fmt.Sprintf("failed to create temporary update workspace: %v", err), opts.Version)
	}
	_ = os.Chmod(workDir, 0o700)
	_ = oscarRt.ProtectSecretPath(workDir, "None")
	defer func() { _ = os.RemoveAll(workDir) }()

	curVer := m.CurrentVersion()
	targetVer := strings.TrimSpace(opts.Version)
	expectedSHA := strings.ToLower(strings.TrimSpace(opts.ExpectedSHA256))
	if expectedSHA != "" && !hex64Re.MatchString(expectedSHA) {
		return failUpdate(fmt.Sprintf("invalid --sha256 digest: %q (expected 64 hex chars)", opts.ExpectedSHA256), targetVer)
	}

	localZip := filepath.Join(workDir, "input-bundle.zip")
	localSig := ""
	dlURL := ""

	// 3. Acquire bundle (staged / --from-zip / GitHub HTTPS) into private workDir BEFORE hashing
	switch {
	case opts.Staged || opts.Action == "upgrade-staged":
		if opts.Action == "upgrade-staged" && expectedSHA == "" {
			return failUpdate("security boundary violation: upgrade-staged requires a 64-hex expectedSha256 in request.json", targetVer)
		}
		stagedDir := filepath.Join(ctrlDir, "staged")
		srcZip, serr := resolveStagedBundlePath(stagedDir, opts.BundleFileName)
		if serr != nil {
			return failUpdate(serr.Error(), targetVer)
		}
		_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageDownloading, 25, "Copying staged offline bundle into isolated workspace...",
			statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})
		if _, cerr := copyRegularFileNoFollowBounded(srcZip, localZip, MaxUpdateZipBytes, 0o600); cerr != nil {
			return failUpdate(fmt.Sprintf("failed to copy staged bundle safely: %v", cerr), targetVer)
		}
		if expectedSHA == "" {
			if rawSha, rerr := readRegularNoFollowNonBlock(srcZip+".sha256", 65536); rerr == nil {
				if tok, terr := parseSHA256Token(string(rawSha)); terr == nil {
					expectedSHA = tok
				}
			}
		}
		localSig = copyOptionalSidecarSig(srcZip, workDir)

	case strings.TrimSpace(opts.FromZip) != "":
		srcZip := strings.TrimSpace(opts.FromZip)
		_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageDownloading, 25, "Copying local offline bundle into isolated workspace...",
			statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})
		if _, cerr := copyRegularFileNoFollowBounded(srcZip, localZip, MaxUpdateZipBytes, 0o600); cerr != nil {
			return failUpdate(fmt.Sprintf("failed to copy local bundle %s safely: %v", srcZip, cerr), targetVer)
		}
		if expectedSHA == "" {
			if rawSha, rerr := readRegularNoFollowNonBlock(srcZip+".sha256", 65536); rerr == nil {
				if tok, terr := parseSHA256Token(string(rawSha)); terr == nil {
					expectedSHA = tok
				}
			}
		}
		localSig = copyOptionalSidecarSig(srcZip, workDir)

	default:
		// Zero-login HTTPS download from GitHub Releases
		baseURL, allowCustom, berr := ResolveGitHubBaseURL()
		if berr != nil {
			return failUpdate(berr.Error(), targetVer)
		}
		ch := opts.Channel
		if ch == "" {
			ch = m.GetChannel(ctx)
		}
		if targetVer == "" {
			latest, derr := DiscoverLatestVersion(ctx, baseURL, allowCustom, ch)
			if derr != nil {
				return failUpdate(fmt.Sprintf("failed to discover latest release on channel %s: %v", ch, derr), "")
			}
			targetVer = latest
		}
		if err := ValidateSemVer40(targetVer); err != nil {
			return failUpdate(err.Error(), targetVer)
		}
		if ValidateSemVer(curVer) && ValidateSemVer40(curVer) == nil && CompareSemver(curVer, targetVer) > 0 && !opts.AllowDowngrade {
			return failUpdate(fmt.Sprintf("Refusing downgrade from v%s to v%s (pass --allow-downgrade on host CLI to override)", curVer, targetVer), targetVer)
		}

		dlURL = fmt.Sprintf("%s/releases/download/v%s/oscar-%s.zip", baseURL, targetVer, targetVer)
		_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageDownloading, 25, fmt.Sprintf("Downloading OSCAR v%s release bundle...", targetVer),
			statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})

		if expectedSHA == "" {
			sha, serr := FetchExpectedSHA256(ctx, dlURL+".sha256", allowCustom)
			if serr != nil {
				return failUpdate(fmt.Sprintf("failed to download release checksum %s.sha256: %v", dlURL, serr), targetVer)
			}
			expectedSHA = sha
		}
		if _, derr := DownloadFile(ctx, dlURL, localZip, allowCustom, MaxUpdateZipBytes); derr != nil {
			return failUpdate(fmt.Sprintf("failed to download release bundle %s: %v", dlURL, derr), targetVer)
		}
		// Fetch detached signature (.sig preferred, fallback .minisig)
		sigCand := filepath.Join(workDir, "input-bundle.zip.sig")
		if code, serr := DownloadFile(ctx, dlURL+".sig", sigCand, allowCustom, 65536); serr == nil {
			localSig = sigCand
		} else if code == http.StatusNotFound {
			miniCand := filepath.Join(workDir, "input-bundle.zip.minisig")
			if _, merr := DownloadFile(ctx, dlURL+".minisig", miniCand, allowCustom, 65536); merr == nil {
				localSig = miniCand
			}
		}
	}

	// 4. VERIFYING_SHA256 & Ed25519 Signature Verification (pure Go stdlib — zero C# / zero WSL 9p!)
	_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageVerifyingSHA256, 40, "Verifying SHA-256 integrity and Ed25519 release signature...",
		statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})

	actualSHA, err := crypto.SHA256File(localZip)
	if err != nil {
		return failUpdate(fmt.Sprintf("failed to compute SHA-256 of release bundle: %v", err), targetVer)
	}
	if expectedSHA != "" {
		if !strings.EqualFold(actualSHA, expectedSHA) {
			return failUpdate(fmt.Sprintf("SHA-256 mismatch: expected %s, got %s", expectedSHA, actualSHA), targetVer)
		}
	} else if isBridge || os.Getenv("OSCAR_UPDATE_ALLOW_UNVERIFIED_CLI_ZIP") != "1" {
		return failUpdate("refusing release bundle without SHA-256 checksum (supply --sha256 or sidecar .sha256 file)", targetVer)
	}

	// Signed update policy: OSCAR_REQUIRE_SIGNED_UPDATES defaults to true.
	// Additionally, whenever a pinned release-signing-pubkey.pem exists, signature verification
	// is ALWAYS enforced unless explicit host CLI --allow-unsigned was passed (C-4 invariant).
	allowUnsignedCLI := !isBridge && opts.AllowUnsigned
	requireSigned := true
	if strings.EqualFold(strings.TrimSpace(os.Getenv("OSCAR_REQUIRE_SIGNED_UPDATES")), "false") || allowUnsignedCLI {
		requireSigned = false
	}
	// Resolve pubkey ALWAYS first so commit 13e4506 fail-closed symlink/ownership check runs!
	pubkeyPath, pkErr := ResolveReleaseSigningPubkey(m.ReleaseDir)
	if pkErr != nil {
		return failUpdate(pkErr.Error(), targetVer)
	}
	if pubkeyPath == "" {
		if requireSigned {
			return failUpdate("Cryptographic release signature verification failed: no pinned release-signing-pubkey.pem was found (OSCAR_REQUIRE_SIGNED_UPDATES=true)", targetVer)
		}
	} else if !allowUnsignedCLI {
		if err := VerifyReleaseSignature(ctx, localZip, localSig, pubkeyPath); err != nil {
			return failUpdate("Cryptographic release signature verification failed: "+err.Error(), targetVer)
		}
		m.logf("Verified Ed25519 release signature against pinned key %s.", pubkeyPath)
	} else {
		m.logf("WARNING: Proceeding without release signature verification due to explicit CLI --allow-unsigned opt-out.")
	}

	// 5. Post-verify embedded .env.example version inspection & pre-4.0 / downgrade refusal
	embeddedVer, err := ExtractEmbeddedEnvVersion(localZip)
	if err != nil {
		return failUpdate(err.Error(), targetVer)
	}
	if err := ValidateSemVer40(embeddedVer); err != nil {
		return failUpdate(err.Error(), embeddedVer)
	}
	if targetVer != "" && embeddedVer != targetVer {
		return failUpdate(fmt.Sprintf("release bundle version mismatch: requested v%s, archive declares v%s", targetVer, embeddedVer), targetVer)
	}
	targetVer = embeddedVer
	if ValidateSemVer(curVer) && ValidateSemVer40(curVer) == nil && CompareSemver(curVer, targetVer) > 0 && !opts.AllowDowngrade {
		return failUpdate(fmt.Sprintf("Refusing downgrade from v%s to v%s (pass --allow-downgrade on host CLI to override)", curVer, targetVer), targetVer)
	}

	// 6. Optional pre-upgrade backup with attached USB NVMe precedence (PR #67)
	if opts.BackupFirst {
		_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageBackingUp, 50, "Creating pre-upgrade backup...",
			statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})
		if berr := m.runPreUpgradeBackup(ctx); berr != nil {
			return failUpdate(fmt.Sprintf("pre-upgrade backup failed: %v", berr), targetVer)
		}
	}

	// 7. EXTRACTING stage (2-pass Zip-Slip/symlink-safe, 8 GiB cap, 100k entries, single top-level dir)
	_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageExtracting, 60, fmt.Sprintf("Extracting OSCAR v%s release archive...", targetVer),
		statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})

	extractStageDir := filepath.Join(workDir, "extracted")
	extractedRoot, err := bundle.ExtractZipSafe(localZip, extractStageDir, bundle.ExtractOptions{
		MaxEntries:               MaxExtractEntries,
		MaxTotalBytes:            MaxExtractZipBytes,
		RequireSingleTopLevelDir: true,
	})
	if err != nil {
		return failUpdate(fmt.Sprintf("safe archive extraction failed: %v", err), targetVer)
	}

	// 8. Stage target sibling release directory + carry over state + Windows PR #239 ACLs
	physSrc, err := oscarRt.ResolvePhysicalReleaseDir(m.ReleaseDir)
	if err != nil {
		return failUpdate(err.Error(), targetVer)
	}
	targetDir := filepath.Join(filepath.Dir(physSrc), "oscar-"+targetVer)
	if pathOverlap(targetDir, physSrc) {
		targetDir = filepath.Join(filepath.Dir(physSrc), fmt.Sprintf("oscar-%s-r%s", targetVer, time.Now().UTC().Format("20060102150405")))
	}
	if err := oscarRt.CheckPathIsSafeDir(targetDir); err != nil {
		return failUpdate(fmt.Sprintf("unsafe target release directory: %v", err), targetVer)
	}

	prevBackup := ""
	if _, serr := os.Lstat(targetDir); serr == nil {
		var rb [4]byte
		_, _ = rand.Read(rb[:])
		prevBackup = fmt.Sprintf("%s.prev-%s", targetDir, hex.EncodeToString(rb[:]))
		if err := os.Rename(targetDir, prevBackup); err != nil {
			return failUpdate(fmt.Sprintf("failed to back up existing target directory %s: %v", targetDir, err), targetVer)
		}
	}

	restorePrev := func() {
		_ = os.RemoveAll(targetDir)
		if prevBackup != "" {
			_ = os.Rename(prevBackup, targetDir)
		}
	}

	if err := moveDirCrossDevice(extractedRoot, targetDir); err != nil {
		restorePrev()
		return failUpdate(fmt.Sprintf("failed to stage release into %s: %v", targetDir, err), targetVer)
	}
	if err := copyDeploymentStateToTarget(physSrc, targetDir); err != nil {
		restorePrev()
		return failUpdate(fmt.Sprintf("failed to carry over deployment state into %s: %v", targetDir, err), targetVer)
	}

	// 9. UPGRADING_CONTAINERS: run oscar-setup.{sh,ps1} upgrade with OSCAR_UPDATE_MANAGED=1 + detached stdin
	_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageUpgradingContainers, 75, fmt.Sprintf("Upgrading containers to OSCAR v%s...", targetVer),
		statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})

	isDryRun := os.Getenv("OSCAR_UPDATE_DRY_RUN_UPGRADE") == "1"
	upgradeVerb := "upgrade"
	if isDryRun {
		upgradeVerb = "simulated-upgrade"
	}

	upgradeErr := m.invokeSetupLifecycle(ctx, targetDir, upgradeVerb)

	// 10. WAITING_HEALTHY: 30 x 2s HTTPS /healthz probe (skipped when dry-run)
	if upgradeErr == nil && !isDryRun {
		_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageWaitingHealthy, 85, "Waiting for OSCAR HTTPS /healthz readiness...",
			statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})
		port := "443"
		if ef, lerr := oscarRt.LoadEnvFile(filepath.Join(targetDir, ".env")); lerr == nil {
			if p := strings.TrimSpace(ef.Get("OSCAR_HTTPS_PORT", "")); p != "" {
				port = p
			}
		}
		upgradeErr = m.waitForHealthz(ctx, port)
	}

	// 11. Automatic Rollback on failure!
	if upgradeErr != nil {
		m.logf("Upgrade failed (%v); initiating automatic rollback to v%s...", upgradeErr, curVer)
		_ = m.writeStatus(ctx, ctrlDir, StateRunning, StageRollingBack, 88,
			fmt.Sprintf("Upgrade to v%s failed; rolling back to v%s...", targetVer, curVer),
			statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})

		rbVerb := "upgrade"
		if isDryRun {
			rbVerb = "simulated-rollback"
		}
		if rbErr := m.invokeSetupLifecycle(ctx, physSrc, rbVerb); rbErr != nil && !isDryRun {
			_ = m.invokeSetupLifecycle(ctx, physSrc, "start")
		}
		restorePrev()
		_ = m.writeStatus(ctx, ctrlDir, StateRolledBack, StageRolledBack, 0,
			fmt.Sprintf("Upgrade to v%s failed (%v); rolled back to v%s.", targetVer, upgradeErr, curVer),
			statusExtra{TargetVer: targetVer, RequestID: opts.RequestID, Action: opts.Action})
		return fmt.Errorf("upgrade to v%s failed and was rolled back to v%s: %w", targetVer, curVer, upgradeErr)
	}

	// Success! Clean up prevBackup and publish COMPLETED anchored to targetDir
	if prevBackup != "" {
		_ = os.RemoveAll(prevBackup)
	}

	// Prune old releases/images/cache & run zero-downtime housekeeping
	m.PruneAfterUpgrade(ctx, targetDir, physSrc, m.logf)
	postUpgradeHostHousekeeping(ctx, targetDir, isDryRun, opts.CompactVHDX, m.Runner, m.logf)

	// Write final COMPLETED status anchored to new targetDir & targetVer.
	// On default deployments (./host-ipc), the newly booted container mounts
	// targetDir/host-ipc, so publish COMPLETED into targetDir's control dir first
	// and also mirror to the prior ctrlDir when distinct.
	completedMsg := fmt.Sprintf("Successfully upgraded OSCAR to v%s.", targetVer)
	completedExtra := statusExtra{
		TargetVer:  targetVer,
		RequestID:  opts.RequestID,
		Action:     opts.Action,
		ReleaseDir: targetDir,
		CurrentVer: targetVer,
	}
	targetCtrlDir := ""
	targetMgr := NewManager(targetDir, m.Runner)
	if resolved, isHostIPC, rerr := targetMgr.ResolveControlDir(ctx); rerr == nil {
		if isHostIPC && resolved != "" {
			targetCtrlDir = resolved
		} else {
			// v4.6.0+ releases always mount ${OSCAR_HOST_IPC_DIR:-./host-ipc}:/run/oscar-host-ipc:rw.
			// Never let a legacy pre-4.4.0 oscar_oscar_state Docker volume fallback hijack
			// targetDir's COMPLETED status when targetDir/host-ipc does not yet exist.
			targetIPCRoot := targetMgr.resolveHostIPCDir()
			if err := ensureHostIPCRoot(targetIPCRoot); err != nil {
				m.logf("WARNING: refusing unsafe target host-ipc directory %s: %v", targetIPCRoot, err)
				targetCtrlDir = ""
			} else {
				targetCtrlDir = filepath.Join(targetIPCRoot, "update-control")
			}
		}
		if targetCtrlDir != "" {
			if err := oscarRt.CheckPathIsSafeDir(targetCtrlDir); err != nil {
				m.logf("WARNING: refusing unsafe target update-control directory %s: %v", targetCtrlDir, err)
				targetCtrlDir = ""
			}
		}
	} else {
		m.logf("WARNING: could not resolve target update-control directory under %s: %v", targetDir, rerr)
	}
	if targetCtrlDir != "" {
		_ = m.writeStatus(ctx, targetCtrlDir, StateCompleted, StageCompleted, 100, completedMsg, completedExtra)
	}
	if ctrlDir != "" && (targetCtrlDir == "" || filepath.Clean(ctrlDir) != filepath.Clean(targetCtrlDir)) {
		if oscarRt.CheckPathIsSafeDir(ctrlDir) == nil {
			_ = m.writeStatus(ctx, ctrlDir, StateCompleted, StageCompleted, 100, completedMsg, completedExtra)
		}
	}

	if checkAcademyRefreshNotice(ctx) {
		m.logf("NOTE: oscar-academy-agent.service is active/enabled; refresh it from %s if desired.", targetDir)
	}
	return nil
}

func (m *Manager) waitForInFlightBackups(ctx context.Context, ctrlDir string, opts ApplyOptions) (bool, error) {
	pollSec := 2
	if raw := strings.TrimSpace(os.Getenv("OSCAR_UPDATE_WAIT_POLL_SECONDS")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n >= 1 && n <= 30 {
			pollSec = n
		}
	}
	budget := opts.WaitForBackupSeconds
	start := time.Now()
	lastLog := time.Time{}

	for {
		reason := m.detectBackupBusyReason(ctx)
		if reason == "" {
			// Final cancel-wait check right before leaving wait loop (PR #279)
			if m.consumeCancelWaitIfMatching(ctrlDir, opts.RequestID) {
				_ = m.writeStatus(ctx, ctrlDir, StateCancelled, StageCancelled, 0,
					"Update cancelled before starting upgrade.",
					statusExtra{Cancellable: false, TargetVer: opts.Version, RequestID: opts.RequestID, Action: opts.Action})
				return true, nil
			}
			return false, nil
		}

		if m.consumeCancelWaitIfMatching(ctrlDir, opts.RequestID) {
			elapsed := int(time.Since(start).Seconds())
			_ = m.writeStatus(ctx, ctrlDir, StateCancelled, StageCancelled, 0,
				fmt.Sprintf("Update cancelled while waiting for in-flight backup (%s).", reason),
				statusExtra{
					Cancellable: false,
					WaitElapsed: elapsed,
					WaitBudget:  budget,
					WaitReason:  reason,
					TargetVer:   opts.Version,
					RequestID:   opts.RequestID,
					Action:      opts.Action,
				})
			return true, nil
		}

		elapsed := int(time.Since(start).Seconds())
		if budget == 0 || elapsed >= budget {
			msg := fmt.Sprintf("Timed out after %ds waiting for in-flight backup (%s) to finish.", elapsed, reason)
			_ = m.writeStatus(ctx, ctrlDir, StateFailed, StageFailed, 0, msg,
				statusExtra{
					Cancellable: false,
					WaitElapsed: elapsed,
					WaitBudget:  budget,
					WaitReason:  reason,
					TargetVer:   opts.Version,
					RequestID:   opts.RequestID,
					Action:      opts.Action,
				})
			return false, errors.New(msg)
		}

		_ = m.writeStatus(ctx, ctrlDir, StateWaitingForBackup, StageWaitingForBackup, 8,
			fmt.Sprintf("Waiting for in-flight backup (%s) to finish (%ds / %ds)...", reason, elapsed, budget),
			statusExtra{
				Cancellable: true,
				WaitElapsed: elapsed,
				WaitBudget:  budget,
				WaitReason:  reason,
				TargetVer:   opts.Version,
				RequestID:   opts.RequestID,
				Action:      opts.Action,
			})
		if lastLog.IsZero() || time.Since(lastLog) >= 15*time.Second {
			m.logf("Waiting for in-flight backup (%s): %ds / %ds elapsed...", reason, elapsed, budget)
			lastLog = time.Now()
		}

		select {
		case <-ctx.Done():
			return false, ctx.Err()
		case <-time.After(time.Duration(pollSec) * time.Second):
		}
	}
}

func (m *Manager) detectBackupBusyReason(ctx context.Context) string {
	// 1. Test simulation file
	if sim := strings.TrimSpace(os.Getenv("OSCAR_UPDATE_SIMULATE_BUSY_FILE")); sim != "" {
		if _, err := os.Lstat(sim); err == nil {
			return "simulated-backup-busy"
		}
	}
	// 2. Continual backup oneshot service (Linux ActiveState / Windows Scheduled Task)
	if isContinualBackupRunning(ctx) {
		return "continual-backup"
	}
	// 3. Deployment storage lock (<lockDir>/<deploymentId>.lock)
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env")); err == nil {
		if depID := strings.TrimSpace(ef.Get("OSCAR_DEPLOYMENT_ID", "")); depID != "" {
			if oscarRt.IsStorageLockHeld("", depID) {
				return "storage-backup-lock"
			}
		}
	}
	// 4. Running oscar-usb-backup container (unless dry-run)
	if os.Getenv("OSCAR_UPDATE_DRY_RUN_UPGRADE") != "1" && m.Runner != nil {
		tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		out, _, err := m.Runner.RunDocker(tctx, nil,
			"ps", "-q",
			"--filter", "label=com.docker.compose.project=oscar-usb-backup",
			"--filter", "status=running",
		)
		cancel()
		if err == nil && strings.TrimSpace(out) != "" {
			return "usb-backup-container"
		}
	}
	return ""
}

func (m *Manager) consumeCancelWaitIfMatching(ctrlDir, expectedReqID string) bool {
	cancelPath := filepath.Join(ctrlDir, "cancel-wait.json")
	fi, err := os.Lstat(cancelPath)
	if err != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() || fi.Size() > 16384 {
		return false
	}
	raw, err := readRegularNoFollowNonBlock(cancelPath, 16384)
	if err != nil {
		return false
	}
	var doc CancelWaitDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		return false
	}
	cid := strings.TrimSpace(doc.RequestID)
	if expectedReqID == "" || cid == "" || cid == expectedReqID || cid == "active" {
		var rb [4]byte
		_, _ = rand.Read(rb[:])
		claimed := filepath.Join(ctrlDir, ".cancel-claimed-"+hex.EncodeToString(rb[:]))
		if os.Rename(cancelPath, claimed) == nil {
			_ = os.Remove(claimed)
		} else {
			_ = os.Remove(cancelPath)
		}
		return true
	}
	return false
}

func (m *Manager) isRunningOscarContainer(ctx context.Context) bool {
	if m.Runner == nil {
		return false
	}
	tctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, _, err := m.Runner.RunDocker(tctx, nil,
		"ps", "--quiet",
		"--filter", "label=com.docker.compose.project=oscar",
		"--filter", "label=com.docker.compose.service=oscar",
		"--filter", "status=running",
	)
	return err == nil && strings.TrimSpace(out) != ""
}

func (m *Manager) runPreUpgradeBackup(ctx context.Context) error {
	// Attached USB NVMe strictly precedes OSCAR_BACKUP_MODE=single (PR #67)
	if isUSBBackupAttached(ctx, m.ReleaseDir) {
		m.logf("Attached OSCAR USB backup drive detected; running USB backup sync before upgrade.")
		if runtime.GOOS == "windows" {
			return runScriptDetached(ctx, m.ReleaseDir, "oscar-usb-backup.ps1", []string{"sync"}, nil)
		}
		extraEnv := map[string]string{"OSCAR_USB_LOCK_WAIT_SECONDS": "300"}
		if v := strings.TrimSpace(os.Getenv("OSCAR_USB_LOCK_WAIT_SECONDS")); v != "" {
			extraEnv["OSCAR_USB_LOCK_WAIT_SECONDS"] = v
		}
		return runScriptDetached(ctx, m.ReleaseDir, "oscar-usb-backup.sh", []string{"sync"}, extraEnv)
	}
	if ef, err := oscarRt.LoadEnvFile(filepath.Join(m.ReleaseDir, ".env")); err == nil {
		if strings.EqualFold(strings.TrimSpace(ef.Get("OSCAR_BACKUP_MODE", "")), "single") {
			m.logf("Running local single-host backup before upgrade.")
			return m.invokeSetupLifecycle(ctx, m.ReleaseDir, "backup")
		}
	}
	return errors.New("pre-upgrade backup requested (--backup-first), but neither an attached USB backup drive nor OSCAR_BACKUP_MODE=single is configured")
}

func (m *Manager) invokeSetupLifecycle(ctx context.Context, dir, verb string) error {
	if m.SetupUpgradeFunc != nil {
		out, err := m.SetupUpgradeFunc(ctx, dir, verb)
		if strings.TrimSpace(out) != "" {
			m.logf("%s", strings.TrimSpace(out))
		}
		return err
	}
	extraEnv := map[string]string{"OSCAR_UPDATE_MANAGED": "1"}
	if runtime.GOOS == "windows" {
		return runScriptDetached(ctx, dir, "oscar-setup.ps1", []string{"-Command", verb}, extraEnv)
	}
	return runScriptDetached(ctx, dir, "oscar-setup.sh", []string{verb}, extraEnv)
}

func runScriptDetached(ctx context.Context, dir, scriptName string, args []string, extraEnv map[string]string) error {
	full := filepath.Join(dir, scriptName)
	if err := oscarRt.CheckPathIsSafeFile(full); err != nil {
		return fmt.Errorf("unsafe host script %s: %w", full, err)
	}
	fi, err := os.Lstat(full)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("host script missing or unsafe symlink: %s", full)
	}
	var cmd *exec.Cmd
	if runtime.GOOS == "windows" {
		psExe := filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
		if _, serr := os.Stat(psExe); serr != nil {
			psExe = "powershell.exe"
		}
		argv := append([]string{"-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", full}, args...)
		cmd = exec.CommandContext(ctx, psExe, argv...)
	} else {
		argv := append([]string{full}, args...)
		cmd = exec.CommandContext(ctx, "bash", argv...)
	}
	cmd.Dir = dir
	cmd.Stdin = nil // PR #239 piped-SSH stdin detachment invariant!
	if len(extraEnv) > 0 {
		env := append([]string(nil), os.Environ()...)
		for k, v := range extraEnv {
			env = append(env, k+"="+v)
		}
		cmd.Env = env
	}
	out, runErr := cmd.CombinedOutput()
	if runErr != nil {
		return fmt.Errorf("%s %s failed: %w (%s)", scriptName, strings.Join(args, " "), runErr, strings.TrimSpace(string(out)))
	}
	return nil
}

func (m *Manager) waitForHealthz(ctx context.Context, port string) error {
	if m.HealthCheckFunc != nil {
		return m.HealthCheckFunc(ctx, port)
	}
	url := fmt.Sprintf("https://127.0.0.1:%s/healthz", port)
	client := &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, //nolint:gosec // local self-signed readiness check
		},
	}
	var lastErr error
	for attempt := 0; attempt < 30; attempt++ {
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		resp, err := client.Do(req)
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode >= 200 && resp.StatusCode < 300 {
				return nil
			}
			lastErr = fmt.Errorf("HTTP %d from %s", resp.StatusCode, url)
		} else {
			lastErr = err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(2 * time.Second):
		}
	}
	return fmt.Errorf("OSCAR /healthz did not become ready within 60s: %w", lastErr)
}

func resolveStagedBundlePath(stagedDir, requestedName string) (string, error) {
	if err := oscarRt.CheckPathIsSafeDir(stagedDir); err != nil {
		return "", fmt.Errorf("unsafe staged directory: %w", err)
	}
	if requestedName != "" {
		if strings.Contains(requestedName, "..") || strings.ContainsAny(requestedName, `/\`) || !stagedBundleRe.MatchString(requestedName) {
			return "", fmt.Errorf("security boundary violation: invalid staged bundle filename %q", requestedName)
		}
		cand := filepath.Join(stagedDir, requestedName)
		if err := oscarRt.CheckPathIsSafeFile(cand); err != nil {
			return "", err
		}
		return cand, nil
	}
	entries, err := os.ReadDir(stagedDir)
	if err != nil {
		return "", fmt.Errorf("no staged offline bundle found in %s: %w", stagedDir, err)
	}
	bestPath := ""
	var bestTime int64
	for _, e := range entries {
		if e.IsDir() || !stagedBundleRe.MatchString(e.Name()) {
			continue
		}
		full := filepath.Join(stagedDir, e.Name())
		fi, lerr := os.Lstat(full)
		if lerr != nil || fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
			continue
		}
		if bestPath == "" || fi.ModTime().UnixNano() > bestTime {
			bestPath = full
			bestTime = fi.ModTime().UnixNano()
		}
	}
	if bestPath == "" {
		return "", fmt.Errorf("no staged oscar-*.zip bundle found in %s", stagedDir)
	}
	return bestPath, nil
}

func copyOptionalSidecarSig(srcZip, workDir string) string {
	for _, ext := range []string{".sig", ".minisig"} {
		cand := srcZip + ext
		if fi, err := os.Lstat(cand); err == nil && fi.Mode().IsRegular() && fi.Mode()&os.ModeSymlink == 0 {
			dst := filepath.Join(workDir, "input-bundle.zip"+ext)
			if _, cerr := copyRegularFileNoFollowBounded(cand, dst, 65536, 0o600); cerr == nil {
				return dst
			}
		}
	}
	return ""
}

func moveDirCrossDevice(src, dst string) error {
	if err := os.Rename(src, dst); err == nil {
		return nil
	}
	if err := copyDirNoSymlinks(src, dst); err != nil {
		return err
	}
	return os.RemoveAll(src)
}

func copyDirNoSymlinks(src, dst string) error {
	return filepath.WalkDir(src, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, rerr := filepath.Rel(src, path)
		if rerr != nil {
			return rerr
		}
		target := filepath.Join(dst, rel)
		fi, lerr := os.Lstat(path)
		if lerr != nil {
			return lerr
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("refusing symlink while staging %s", path)
		}
		if fi.IsDir() {
			return os.MkdirAll(target, fi.Mode().Perm()|0o700)
		}
		if !fi.Mode().IsRegular() {
			return nil
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		_, cerr := copyRegularFileNoFollowBounded(path, target, MaxUpdateZipBytes, fi.Mode().Perm())
		return cerr
	})
}

var protectSecretPathFunc = oscarRt.ProtectSecretPath

// parseSchtasksListStatus extracts the normalized Status field value (e.g. "ready",
// "running", "disabled") from `schtasks.exe /Query /TN <name> /FO LIST` output.
func parseSchtasksListStatus(raw string) string {
	for _, line := range strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n") {
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		if strings.EqualFold(strings.TrimSpace(k), "status") {
			return strings.ToLower(strings.TrimSpace(v))
		}
	}
	return ""
}

// pauseWindowsScheduledTaskWithRunner disables an active scheduled task for the
// duration of an upgrade and returns an idempotent restore closure. If the task is
// absent or already Disabled, it leaves the task untouched and returns a no-op.
func pauseWindowsScheduledTaskWithRunner(
	ctx context.Context,
	queryFn func(context.Context) (string, error),
	disableFn func(context.Context) error,
	enableFn func(context.Context) error,
) func() {
	out, err := queryFn(ctx)
	if err != nil {
		return func() {}
	}
	if parseSchtasksListStatus(out) == "disabled" {
		return func() {}
	}
	if err := disableFn(ctx); err != nil {
		return func() {}
	}
	restored := false
	return func() {
		if restored {
			return
		}
		restored = true
		_ = enableFn(context.Background())
	}
}

// copyDeploymentStateToTarget carries over .env, secrets/, tls/, .oscar-init-state,
// and host-ipc JSON state across Linux and Windows, enforcing Windows PR #239
// docker-users ACLs (.env=None, secrets=RX, tls=RX, tls/local-ca.key=None).
func copyDeploymentStateToTarget(srcDir, targetDir string) error {
	// 1. .env (0600, Windows docker-users=None)
	if raw, err := readRegularNoFollowNonBlock(filepath.Join(srcDir, ".env"), 256*1024); err == nil {
		dstEnv := filepath.Join(targetDir, ".env")
		if err := atomicWriteReplaceSymlink(dstEnv, raw, 0o600, false); err != nil {
			return err
		}
		_ = protectSecretPathFunc(dstEnv, "None")
	}
	// 2. .oscar-init-state
	if raw, err := readRegularNoFollowNonBlock(filepath.Join(srcDir, ".oscar-init-state"), 65536); err == nil {
		_ = atomicWriteReplaceSymlink(filepath.Join(targetDir, ".oscar-init-state"), raw, 0o600, false)
	}
	// 3. secrets/ and tls/ (Windows PR #239: docker-users=RX so WSL 2 / Docker Desktop mounts work;
	//    H-9 defense-in-depth: immediately re-lock tls/local-ca.key to None!)
	for _, sub := range []string{"secrets", "tls"} {
		srcSub := filepath.Join(srcDir, sub)
		if fi, err := os.Lstat(srcSub); err == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0 {
			dstSub := filepath.Join(targetDir, sub)
			_ = os.RemoveAll(dstSub)
			if err := copyDirNoSymlinks(srcSub, dstSub); err != nil {
				return err
			}
			_ = protectSecretPathFunc(dstSub, "RX")
			if sub == "tls" {
				caKey := filepath.Join(dstSub, "local-ca.key")
				if kfi, kerr := os.Lstat(caKey); kerr == nil && kfi.Mode().IsRegular() && kfi.Mode()&os.ModeSymlink == 0 {
					_ = protectSecretPathFunc(caKey, "None")
				}
			}
		}
	}
	// 4. host-ipc carry-over (Linux & Windows): non-symlink channel.json & last-verify.json (<= 64 KiB).
	//    Ensure host-ipc and leaf control subdirs are symlink-checked and owned by 10001:10001 on Unix root
	//    (no-op chown on Windows).
	srcIPC := filepath.Join(srcDir, "host-ipc")
	if fi, err := os.Lstat(srcIPC); err == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0 {
		dstIPC := filepath.Join(targetDir, "host-ipc")
		if err := ensureHostIPCRoot(dstIPC); err != nil {
			return err
		}
		for _, rel := range []string{
			filepath.Join("update-control", "channel.json"),
			filepath.Join("usb-backup-control", "last-verify.json"),
		} {
			if raw, rerr := readRegularNoFollowNonBlock(filepath.Join(srcIPC, rel), 65536); rerr == nil {
				dstLeaf := filepath.Join(dstIPC, rel)
				if err := ensureUpdateControlDir(filepath.Dir(dstLeaf)); err != nil {
					return err
				}
				_ = atomicWriteReplaceSymlink(dstLeaf, raw, 0o600, true)
			}
		}
	}
	return nil
}
