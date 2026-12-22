// Package ups implements OSCAR's cross-platform Uninterruptible Power Supply (UPS)
// monitoring, atomic ./ups/status.json schema v1 publishing, state simulation,
// and 6-step ordered controlled shutdown (publishing SHUTTING_DOWN -> draining
// sandbox/remote-access/gateway -> stopping oscar -> PostgreSQL CHECKPOINT ->
// stopping postgres -> filesystem sync + optional host poweroff).
//
// Security & operational invariants:
//   - Configuration is stored OUTSIDE ./ups/ (/etc/oscar/ups.env or %ProgramData%\OSCAR\ups.json,
//     mode 0600) so ./ups:/run/oscar-ups:ro exposes ONLY status.json to the non-root container.
//   - Symlinks/reparse points on releaseDir, ./ups, ./ups/status.json, and config files fail closed.
//   - status.json reads enforce O_NOFOLLOW and a strict 64 KiB cap.
//   - First-crossing-poll threshold semantics preserve exact parity with oscar-ups.{sh,ps1}.
//   - PostgreSQL CHECKPOINT runs with stdin detached (/dev/null) using oscar_bootstrap/gis.
package ups

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// ShutdownPolicy defines thresholds for automated graceful shutdown on power loss.
type ShutdownPolicy struct {
	AutoShutdownEnabled bool `json:"autoShutdownEnabled"`
	MinBatteryPct       *int `json:"minBatteryPct"`
	MinRuntimeSeconds   *int `json:"minRuntimeSeconds"`
	PowerOffHost        bool `json:"powerOffHost"`
}

// StatusSnapshot matches OSCAR's exact 19-field schemaVersion 1 contract consumed by
// /run/oscar-ups/status.json inside the non-root OSCAR container.
type StatusSnapshot struct {
	SchemaVersion         int            `json:"schemaVersion"`
	Configured            bool           `json:"configured"`
	Driver                *string        `json:"driver"`
	UPSName               *string        `json:"upsName"`
	Model                 *string        `json:"model"`
	Status                string         `json:"status"`
	RawStatus             *string        `json:"rawStatus"`
	OnBattery             bool           `json:"onBattery"`
	LowBattery            bool           `json:"lowBattery"`
	ReplaceBattery        bool           `json:"replaceBattery"`
	Overload              bool           `json:"overload"`
	ShutdownInProgress    bool           `json:"shutdownInProgress"`
	BatteryChargePct      *float64       `json:"batteryChargePct"`
	BatteryRuntimeSeconds *int           `json:"batteryRuntimeSeconds"`
	LoadPct               *float64       `json:"loadPct"`
	InputVoltage          *float64       `json:"inputVoltage"`
	ShutdownPolicy        ShutdownPolicy `json:"shutdownPolicy"`
	UpdatedAt             string         `json:"updatedAt"`
	Message               string         `json:"message"`
}

// ProbeReading holds normalized telemetry returned by an OS UPS driver probe.
type ProbeReading struct {
	Driver         string
	UPSName        string
	Model          string
	Status         string // ONLINE | ON_BATTERY | LOW_BATTERY | SHUTTING_DOWN | COMMS_LOST
	RawStatus      string
	OnBattery      bool
	LowBattery     bool
	ReplaceBattery bool
	Overload       bool
	FSD            bool
	BatteryPct     *float64
	RuntimeSeconds *int
	LoadPct        *float64
	InputVoltage   *float64
	Message        string
}

// SimulateOptions configures `oscar-ctl ups simulate` matching all 11 flags in oscar-ups.{sh,ps1}.
type SimulateOptions struct {
	State          string
	BatteryPct     *float64
	RuntimeSeconds *int
	LoadPct        *float64
	InputVoltage   *float64
	Model          string
	UPSName        string
	Driver         string
	ReplaceBattery bool
	Overload       bool
	Message        string
}

// ShutdownOptions configures `oscar-ctl ups shutdown`.
type ShutdownOptions struct {
	DryRun         bool
	NoHostPowerOff bool
	Reason         string
}

// PollResult reports the snapshot and threshold outcome of a single UPS poll.
type PollResult struct {
	Snapshot        StatusSnapshot
	ThresholdReason string
	ShouldShutdown  bool
	ShutdownRan     bool
}

// Manager operates UPS configuration, probing, atomic status publishing, and controlled shutdown.
type Manager struct {
	ReleaseDir string
	Runner     *oscarRt.Runner
	// ConfigPath overrides DefaultConfigPath() (outside ./ups/).
	ConfigPath string
	// LockDir overrides the shutdown exclusion lock directory.
	LockDir string
	// GatewayDrainWait controls the pause after writing SHUTTING_DOWN when gateway is running (default 2s).
	GatewayDrainWait time.Duration
	// SkipGatewayDrain disables the 2s sleep in fast unit tests.
	SkipGatewayDrain bool
	// ProbeOverride injects a deterministic probe in unit tests.
	ProbeOverride func(ctx context.Context, cfg Config) (ProbeReading, error)
	// PowerOffFunc overrides host poweroff in unit tests.
	PowerOffFunc func(ctx context.Context) error
	// Now overrides wall-clock UTC time in unit tests.
	Now func() time.Time
}

// NewManager creates a UPS Manager for releaseDir with config stored outside ./ups/.
func NewManager(releaseDir string, r *oscarRt.Runner) *Manager {
	return &Manager{
		ReleaseDir:       releaseDir,
		Runner:           r,
		ConfigPath:       DefaultConfigPath(),
		GatewayDrainWait: 2 * time.Second,
	}
}

func (m *Manager) nowUTC() time.Time {
	if m.Now != nil {
		return m.Now().UTC()
	}
	return time.Now().UTC()
}

func (m *Manager) upsDir() string     { return filepath.Join(m.ReleaseDir, "ups") }
func (m *Manager) StatusPath() string { return filepath.Join(m.upsDir(), "status.json") }

func (m *Manager) effectiveConfigPath() string {
	if strings.TrimSpace(m.ConfigPath) != "" {
		return m.ConfigPath
	}
	return DefaultConfigPath()
}

func (m *Manager) effectiveLockDir() string {
	if strings.TrimSpace(m.LockDir) != "" {
		return m.LockDir
	}
	if env := strings.TrimSpace(os.Getenv("OSCAR_UPS_LOCK_DIR")); env != "" {
		return env
	}
	if runtime.GOOS != "windows" && os.Geteuid() == 0 {
		return "/run/oscar/ups-shutdown.lock"
	}
	return filepath.Join(os.TempDir(), fmt.Sprintf("oscar-ups-shutdown-%d.lock", os.Geteuid()))
}

// AssertPathsSafe rejects symlinks / reparse points on releaseDir, ./ups, and ./ups/status.json.
func (m *Manager) AssertPathsSafe() error {
	if err := oscarRt.CheckPathIsSafeDir(m.ReleaseDir); err != nil {
		return fmt.Errorf("release directory is unsafe: %w", err)
	}
	if err := oscarRt.CheckPathIsSafeDir(m.upsDir()); err != nil {
		return fmt.Errorf("UPS status directory must be a real directory, not a symlink: %w", err)
	}
	if err := oscarRt.CheckPathIsSafeFile(m.StatusPath()); err != nil {
		return fmt.Errorf("UPS status file must be a regular, non-symlink file: %w", err)
	}
	return nil
}

// LoadConfig reads the host UPS configuration outside ./ups/.
func (m *Manager) LoadConfig() (Config, bool, error) {
	return LoadConfigFile(m.effectiveConfigPath())
}

// Configure validates and saves UPS configuration outside ./ups/ (mode 0600)
// and publishes an initial dry-run probe snapshot (or UNCONFIGURED when disabled).
func (m *Manager) Configure(ctx context.Context, cfg Config) (StatusSnapshot, error) {
	if cfg.Driver == "" {
		cfg.Driver = "auto"
	}
	if cfg.MinBatteryPct == 0 {
		cfg.MinBatteryPct = 20
	}
	if cfg.MinRuntimeSeconds == 0 {
		cfg.MinRuntimeSeconds = 300
	}
	if err := ValidateConfig(cfg, runtime.GOOS); err != nil {
		return StatusSnapshot{}, err
	}
	if err := SaveConfigFile(m.effectiveConfigPath(), cfg); err != nil {
		return StatusSnapshot{}, err
	}
	if !cfg.Enabled {
		snap := m.unconfiguredSnapshot(cfg, "UPS monitoring is disabled.")
		if err := m.WriteStatus(snap); err != nil {
			return StatusSnapshot{}, err
		}
		return snap, nil
	}
	res, err := m.Poll(ctx, true)
	if err != nil {
		return StatusSnapshot{}, err
	}
	return res.Snapshot, nil
}

// Disable disables UPS monitoring in host config and publishes UNCONFIGURED.
func (m *Manager) Disable() (StatusSnapshot, error) {
	cfg, _, _ := m.LoadConfig()
	cfg.Enabled = false
	if err := SaveConfigFile(m.effectiveConfigPath(), cfg); err != nil {
		return StatusSnapshot{}, err
	}
	snap := m.unconfiguredSnapshot(cfg, "UPS monitoring is disabled.")
	if err := m.WriteStatus(snap); err != nil {
		return StatusSnapshot{}, err
	}
	return snap, nil
}

func (m *Manager) unconfiguredSnapshot(cfg Config, message string) StatusSnapshot {
	minPct := cfg.MinBatteryPct
	minRt := cfg.MinRuntimeSeconds
	return StatusSnapshot{
		SchemaVersion: 1,
		Configured:    false,
		Status:        "UNCONFIGURED",
		ShutdownPolicy: ShutdownPolicy{
			AutoShutdownEnabled: cfg.AutoShutdown,
			MinBatteryPct:       &minPct,
			MinRuntimeSeconds:   &minRt,
			PowerOffHost:        cfg.PowerOffHost,
		},
		UpdatedAt: m.nowUTC().Format(time.RFC3339),
		Message:   message,
	}
}

// ReadStatus safely loads ./ups/status.json (O_NOFOLLOW, 64 KiB cap) or returns UNCONFIGURED.
func (m *Manager) ReadStatus() StatusSnapshot {
	raw, err := oscarRt.ReadRegularFileBounded(m.StatusPath(), maxUPSStatusBytes)
	if err == nil {
		var snap StatusSnapshot
		if json.Unmarshal(raw, &snap) == nil && snap.SchemaVersion == 1 {
			return snap
		}
	}
	cfg, _, _ := m.LoadConfig()
	return m.unconfiguredSnapshot(cfg, "UPS monitoring is not configured.")
}

// ReadStatusRaw reads ./ups/status.json enforcing symlink/reparse safety and 64 KiB cap.
func (m *Manager) ReadStatusRaw() ([]byte, bool, error) {
	if err := m.AssertPathsSafe(); err != nil {
		return nil, false, err
	}
	raw, err := oscarRt.ReadRegularFileBounded(m.StatusPath(), maxUPSStatusBytes)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, false, nil
		}
		return nil, false, err
	}
	return raw, true, nil
}

// WriteStatus atomically publishes ./ups/status.json (mode 0644, symlink-safe).
func (m *Manager) WriteStatus(snap StatusSnapshot) error {
	if err := m.AssertPathsSafe(); err != nil {
		return err
	}
	if err := os.MkdirAll(m.upsDir(), 0o755); err != nil {
		return err
	}
	_ = os.Chmod(m.upsDir(), 0o755)
	if err := m.AssertPathsSafe(); err != nil {
		return err
	}
	if snap.SchemaVersion == 0 {
		snap.SchemaVersion = 1
	}
	if snap.UpdatedAt == "" {
		snap.UpdatedAt = m.nowUTC().Format(time.RFC3339)
	}
	b, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return err
	}
	return oscarRt.AtomicWriteFile(m.StatusPath(), append(b, '\n'), 0o644)
}

// Poll queries the active host UPS driver, publishes ./ups/status.json, evaluates
// first-crossing-poll threshold breach, and runs ControlledShutdown when !dryRun.
func (m *Manager) Poll(ctx context.Context, dryRun bool) (PollResult, error) {
	cfg, _, err := m.LoadConfig()
	if err != nil {
		return PollResult{}, err
	}
	if !cfg.Enabled {
		snap := m.unconfiguredSnapshot(cfg, "UPS monitoring is not configured.")
		if err := m.WriteStatus(snap); err != nil {
			return PollResult{}, err
		}
		return PollResult{Snapshot: snap}, nil
	}

	var reading ProbeReading
	var perr error
	if m.ProbeOverride != nil {
		reading, perr = m.ProbeOverride(ctx, cfg)
	} else {
		reading, perr = probePlatformUPS(ctx, cfg)
	}

	nowISO := m.nowUTC().Format(time.RFC3339)
	if perr != nil {
		upsName := cfg.Target
		if upsName == "" {
			upsName = "auto"
		}
		msg := fmt.Sprintf("Unable to communicate with UPS via driver '%s'", cfg.Driver)
		if cfg.Target != "" {
			msg += fmt.Sprintf(" (target: %s)", cfg.Target)
		}
		msg += "."
		reading = ProbeReading{
			Driver:  cfg.Driver,
			UPSName: upsName,
			Status:  "COMMS_LOST",
			Message: msg,
		}
	}

	snap, reason, shouldShutdown := EvaluatePolicy(reading, cfg, nowISO)
	if err := m.WriteStatus(snap); err != nil {
		return PollResult{}, err
	}
	res := PollResult{
		Snapshot:        snap,
		ThresholdReason: reason,
		ShouldShutdown:  shouldShutdown,
	}
	if shouldShutdown && !dryRun {
		if _, err := m.ControlledShutdown(ctx, ShutdownOptions{Reason: reason}); err != nil {
			return res, err
		}
		res.ShutdownRan = true
	}
	return res, nil
}

// AgentWatch runs the persistent UPS polling loop (default 10s interval), exiting
// cleanly when UPS monitoring is disabled in config or when ctx is cancelled.
// Matches oscar-ups.ps1 Invoke-AgentWatch (invoked by Windows Scheduled Task OSCAR-UPS-Monitor).
func (m *Manager) AgentWatch(ctx context.Context, interval time.Duration) error {
	if os.Getenv("OSCAR_UPS_ALLOW_NONROOT") != "1" && !isPrivilegedHost() {
		if runtime.GOOS == "windows" {
			return fmt.Errorf("UPS agent-watch requires an Administrator PowerShell window (or OSCAR_UPS_ALLOW_NONROOT=1 for isolated tests)")
		}
		return fmt.Errorf("UPS agent-watch requires root privileges (use sudo, or OSCAR_UPS_ALLOW_NONROOT=1 for isolated tests)")
	}
	if interval <= 0 {
		interval = 10 * time.Second
	}
	for {
		cfg, _, err := m.LoadConfig()
		if err != nil || !cfg.Enabled {
			return nil
		}
		_, _ = m.Poll(ctx, false)
		timer := time.NewTimer(interval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil
		case <-timer.C:
		}
	}
}

// Simulate publishes a deterministic simulated UPS state without triggering shutdown,
// preserving exact defaults and override semantics from oscar-ups.sh:1077-1168 & .ps1:1057-1175.
func (m *Manager) Simulate(opts SimulateOptions) (StatusSnapshot, error) {
	state := strings.ToUpper(strings.TrimSpace(opts.State))
	if state == "" {
		state = "ONLINE"
	}
	switch state {
	case "ONLINE", "ON_BATTERY", "LOW_BATTERY", "SHUTTING_DOWN", "COMMS_LOST", "UNCONFIGURED":
	default:
		return StatusSnapshot{}, fmt.Errorf("--state must be one of: ONLINE, ON_BATTERY, LOW_BATTERY, SHUTTING_DOWN, COMMS_LOST, UNCONFIGURED (got %q)", opts.State)
	}
	if opts.BatteryPct != nil && (*opts.BatteryPct < 0 || *opts.BatteryPct > 100) {
		return StatusSnapshot{}, fmt.Errorf("--battery-pct must be between 0 and 100")
	}
	if opts.RuntimeSeconds != nil && *opts.RuntimeSeconds < 0 {
		return StatusSnapshot{}, fmt.Errorf("--runtime-seconds must be a non-negative integer")
	}
	if opts.LoadPct != nil && (*opts.LoadPct < 0 || *opts.LoadPct > 100) {
		return StatusSnapshot{}, fmt.Errorf("--load-pct must be between 0 and 100")
	}
	if opts.InputVoltage != nil && *opts.InputVoltage < 0 {
		return StatusSnapshot{}, fmt.Errorf("--input-voltage must be a non-negative number")
	}

	cfg, _, _ := m.LoadConfig()
	drv := opts.Driver
	if drv == "" {
		drv = "simulated"
	}
	upsName := opts.UPSName
	if upsName == "" {
		upsName = "sim-ups@localhost"
	}
	model := opts.Model
	if model == "" {
		model = "Simulated UPS 1500VA"
	}
	pct := opts.BatteryPct
	rt := opts.RuntimeSeconds
	load := opts.LoadPct
	volt := opts.InputVoltage
	msg := opts.Message

	var configured = true
	var onBatt, lowBatt, sdProg bool
	var raw string

	setFloatDef := func(p **float64, def float64) {
		if *p == nil {
			v := def
			*p = &v
		}
	}
	setIntDef := func(p **int, def int) {
		if *p == nil {
			v := def
			*p = &v
		}
	}

	switch state {
	case "UNCONFIGURED":
		configured = false
		drv, upsName, model, raw = "", "", "", ""
		if msg == "" {
			msg = "UPS monitoring is not configured."
		}
	case "ONLINE":
		raw = "OL"
		setFloatDef(&pct, 100)
		setIntDef(&rt, 2400)
		setFloatDef(&load, 24)
		setFloatDef(&volt, 120.0)
		if msg == "" {
			msg = "Simulated UPS is online (AC utility power)."
		}
	case "ON_BATTERY":
		onBatt = true
		raw = "OB DISCHRG"
		setFloatDef(&pct, 72)
		setIntDef(&rt, 900)
		setFloatDef(&load, 28)
		setFloatDef(&volt, 0.0)
		if msg == "" {
			msg = "Simulated utility power outage: UPS running on battery."
		}
	case "LOW_BATTERY":
		onBatt, lowBatt = true, true
		raw = "OB LB"
		setFloatDef(&pct, 15)
		setIntDef(&rt, 180)
		setFloatDef(&load, 30)
		setFloatDef(&volt, 0.0)
		if msg == "" {
			msg = "Simulated UPS low battery warning."
		}
	case "SHUTTING_DOWN":
		onBatt, lowBatt, sdProg = true, true, true
		raw = "OB LB FSD"
		setFloatDef(&pct, 10)
		setIntDef(&rt, 90)
		setFloatDef(&load, 30)
		setFloatDef(&volt, 0.0)
		if msg == "" {
			msg = "Simulated controlled OSCAR shutdown in progress (no containers stopped)."
		}
	case "COMMS_LOST":
		raw = "COMMBAD"
		if msg == "" {
			msg = "Simulated UPS communication loss."
		}
	}

	minPct := cfg.MinBatteryPct
	minRt := cfg.MinRuntimeSeconds
	snap := StatusSnapshot{
		SchemaVersion:         1,
		Configured:            configured,
		Driver:                strPtrOrNil(drv),
		UPSName:               strPtrOrNil(upsName),
		Model:                 strPtrOrNil(model),
		Status:                state,
		RawStatus:             strPtrOrNil(raw),
		OnBattery:             onBatt,
		LowBattery:            lowBatt,
		ReplaceBattery:        opts.ReplaceBattery,
		Overload:              opts.Overload,
		ShutdownInProgress:    sdProg,
		BatteryChargePct:      pct,
		BatteryRuntimeSeconds: rt,
		LoadPct:               load,
		InputVoltage:          volt,
		ShutdownPolicy: ShutdownPolicy{
			AutoShutdownEnabled: cfg.AutoShutdown,
			MinBatteryPct:       &minPct,
			MinRuntimeSeconds:   &minRt,
			PowerOffHost:        cfg.PowerOffHost,
		},
		UpdatedAt: m.nowUTC().Format(time.RFC3339),
		Message:   msg,
	}
	if err := m.WriteStatus(snap); err != nil {
		return StatusSnapshot{}, err
	}
	return snap, nil
}

// ControlledShutdown executes OSCAR's exact 6-step ordered graceful power-loss shutdown.
// Matches oscar-ups.sh:797-952 and oscar-ups.ps1:749-907.
func (m *Manager) ControlledShutdown(ctx context.Context, opts ShutdownOptions) ([]string, error) {
	cfg, _, _ := m.LoadConfig()
	effectivePowerOff := cfg.PowerOffHost && !opts.NoHostPowerOff
	reason := strings.TrimSpace(opts.Reason)
	if reason == "" {
		reason = "UPS critical battery threshold reached"
	}

	step6 := "6. Flush host filesystems (sync) — host power-off skipped (powerOffHost=false or --no-host-poweroff)."
	if effectivePowerOff {
		step6 = "6. Flush host filesystems (sync) and power off host."
	}
	plan := []string{
		fmt.Sprintf("1. Publish %s with status=\"SHUTTING_DOWN\", shutdownInProgress=true.", m.StatusPath()),
		"2. Stop oscar-sandbox (if active), oscar-remote-access (if enabled), and gateway.",
		"3. Stop oscar (45s grace period to drain SensorHub modules, Parquet writers, and DB writes).",
		"4. Run PostgreSQL CHECKPOINT; via bootstrap psql (30s bounded timeout, stdin detached).",
		"5. Stop postgres (60s grace period).",
		step6,
	}

	if err := m.AssertPathsSafe(); err != nil {
		return plan, err
	}
	if opts.DryRun {
		return plan, nil
	}

	// Match oscar-ups.sh:809-811 (require_root) and oscar-ups.ps1:766 (Assert-Administrator):
	// fail closed BEFORE mutating ./ups/status.json to SHUTTING_DOWN.
	if os.Getenv("OSCAR_UPS_ALLOW_NONROOT") != "1" && !isPrivilegedHost() {
		if runtime.GOOS == "windows" {
			return plan, fmt.Errorf("controlled UPS shutdown requires an Administrator PowerShell window (or OSCAR_UPS_ALLOW_NONROOT=1 for isolated tests)")
		}
		return plan, fmt.Errorf("controlled UPS shutdown requires root privileges (use sudo, or OSCAR_UPS_ALLOW_NONROOT=1 for isolated tests)")
	}

	releaseLock, acquired, err := m.acquireShutdownLock()
	if err != nil {
		return plan, err
	}
	if !acquired {
		return plan, nil
	}
	defer releaseLock()

	// Step 1: Carry forward last probe fields and publish SHUTTING_DOWN before stopping gateway.
	prev := m.ReadStatus()
	drv := cfg.Driver
	if prev.Driver != nil && *prev.Driver != "" {
		drv = *prev.Driver
	}
	upsName := cfg.Target
	if upsName == "" {
		upsName = "ups"
	}
	if prev.UPSName != nil && *prev.UPSName != "" {
		upsName = *prev.UPSName
	}
	rawSt := "OB LB FSD"
	if prev.RawStatus != nil && *prev.RawStatus != "" {
		rawSt = *prev.RawStatus
	}
	minPct := cfg.MinBatteryPct
	minRt := cfg.MinRuntimeSeconds
	sdSnap := StatusSnapshot{
		SchemaVersion:         1,
		Configured:            true,
		Driver:                strPtrOrNil(drv),
		UPSName:               strPtrOrNil(upsName),
		Model:                 prev.Model,
		Status:                "SHUTTING_DOWN",
		RawStatus:             strPtrOrNil(rawSt),
		OnBattery:             true,
		LowBattery:            true,
		ReplaceBattery:        prev.ReplaceBattery,
		Overload:              prev.Overload,
		ShutdownInProgress:    true,
		BatteryChargePct:      prev.BatteryChargePct,
		BatteryRuntimeSeconds: prev.BatteryRuntimeSeconds,
		LoadPct:               prev.LoadPct,
		InputVoltage:          prev.InputVoltage,
		ShutdownPolicy: ShutdownPolicy{
			AutoShutdownEnabled: cfg.AutoShutdown,
			MinBatteryPct:       &minPct,
			MinRuntimeSeconds:   &minRt,
			PowerOffHost:        effectivePowerOff,
		},
		UpdatedAt: m.nowUTC().Format(time.RFC3339),
		Message:   "Controlled OSCAR shutdown in progress: " + reason,
	}
	if err := m.WriteStatus(sdSnap); err != nil {
		return plan, err
	}

	if m.Runner != nil {
		if m.isServiceRunning(ctx, "gateway") && !m.SkipGatewayDrain && m.GatewayDrainWait > 0 {
			select {
			case <-time.After(m.GatewayDrainWait):
			case <-ctx.Done():
			}
		}

		// Step 2: Stop oscar-sandbox (strictly project=oscar-sandbox), remote-access tunnel, and gateway.
		m.stopSandboxIfRunning(ctx)
		m.stopTunnelIfRunning(ctx)
		if m.isServiceRunning(ctx, "gateway") {
			cctx, cancel := context.WithTimeout(ctx, 30*time.Second)
			_, _, _ = m.Runner.Compose(cctx, nil, nil, "stop", "gateway")
			cancel()
		}

		// Step 3: Stop OSCAR JVM cleanly while PostgreSQL stays up.
		if m.isServiceRunning(ctx, "oscar") {
			cctx, cancel := context.WithTimeout(ctx, 60*time.Second)
			_, _, _ = m.Runner.Compose(cctx, nil, nil, "stop", "oscar")
			cancel()
		}

		// Step 4: Bounded 30s PostgreSQL CHECKPOINT; with stdin strictly detached (/dev/null)
		// using oscar_bootstrap/gis and POSIX IFS= read -r (never GNU cat over WSL 2 9p).
		if m.isServiceRunning(ctx, "postgres") {
			const pgCheckpointCmd = `IFS= read -r PGPASSWORD </run/secrets/postgres_bootstrap_password || true; export PGPASSWORD; exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis -c 'CHECKPOINT;'`
			cctx, cancel := context.WithTimeout(ctx, 30*time.Second)
			_, _, _ = m.Runner.ComposeExec(cctx, "postgres", nil, "sh", "-eu", "-c", pgCheckpointCmd)
			cancel()
		}

		// Step 5: Stop PostgreSQL cleanly.
		if m.isServiceRunning(ctx, "postgres") {
			cctx, cancel := context.WithTimeout(ctx, 75*time.Second)
			_, _, _ = m.Runner.Compose(cctx, nil, nil, "stop", "postgres")
			cancel()
		}
	}

	// Step 6: Sync host filesystems and optionally power off host.
	syncHostFilesystems()
	if effectivePowerOff {
		if m.PowerOffFunc != nil {
			if err := m.PowerOffFunc(ctx); err != nil {
				return plan, err
			}
		} else if err := defaultPowerOffHost(ctx); err != nil {
			return plan, err
		}
	}
	return plan, nil
}

func (m *Manager) isServiceRunning(ctx context.Context, svc string) bool {
	if m.Runner == nil {
		return false
	}
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	out, _, err := m.Runner.Compose(cctx, nil, nil, "ps", "--status", "running", "--services")
	if err != nil {
		return false
	}
	for _, ln := range strings.Split(out, "\n") {
		if strings.TrimSpace(ln) == svc {
			return true
		}
	}
	return false
}

func (m *Manager) stopSandboxIfRunning(ctx context.Context) {
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	out, _, err := m.Runner.RunDocker(cctx, nil, "ps", "-q", "--filter", "label=com.docker.compose.project=oscar-sandbox")
	cancel()
	if err != nil {
		return
	}
	var ids []string
	for _, ln := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
		if id := strings.TrimSpace(ln); id != "" {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return
	}
	// Stop discovered oscar-sandbox container IDs directly (matching stopTunnelIfRunning)
	// rather than invoking compose.sandbox.yaml, which binds ${OSCAR_SANDBOX_RUNTIME_DIR}
	// that is absent from .env and stripped by Runner.sanitizedComposeEnv.
	sctx, scancel := context.WithTimeout(ctx, 30*time.Second)
	defer scancel()
	args := append([]string{"stop", "-t", "10"}, ids...)
	_, _, _ = m.Runner.RunDocker(sctx, nil, args...)
}

func (m *Manager) stopTunnelIfRunning(ctx context.Context) {
	// Match PR #244 label-based stop-if-enabled (never invoke compose.tunnel.yaml
	// stop without TUNNEL_* env vars, and stop running tunnel even if tunnel.env is absent).
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	out, _, err := m.Runner.RunDocker(cctx, nil, "ps", "--quiet",
		"--filter", "label=com.docker.compose.project=oscar",
		"--filter", "label=com.docker.compose.service=tunnel",
		"--filter", "status=running")
	cancel()
	if err != nil {
		return
	}
	var ids []string
	for _, ln := range strings.Split(strings.ReplaceAll(out, "\r\n", "\n"), "\n") {
		if id := strings.TrimSpace(ln); id != "" {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return
	}
	tctx, tcancel := context.WithTimeout(ctx, 20*time.Second)
	defer tcancel()
	args := append([]string{"stop"}, ids...)
	_, _, _ = m.Runner.RunDocker(tctx, nil, args...)
}

func (m *Manager) acquireShutdownLock() (func(), bool, error) {
	lockDir := m.effectiveLockDir()
	parent := filepath.Dir(lockDir)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return nil, false, err
	}
	tryCreate := func() bool {
		if err := os.Mkdir(lockDir, 0o700); err != nil {
			return false
		}
		_ = os.WriteFile(filepath.Join(lockDir, "pid"), []byte(strconv.Itoa(os.Getpid())+"\n"), 0o600)
		return true
	}
	if tryCreate() {
		return func() { _ = os.RemoveAll(lockDir) }, true, nil
	}
	// Check if holder PID is still alive (stale recovery matching oscar-ups.sh:645-657).
	if raw, err := os.ReadFile(filepath.Join(lockDir, "pid")); err == nil {
		if pid, perr := strconv.Atoi(strings.TrimSpace(string(raw))); perr == nil && pid > 0 {
			if isPIDAliveForLock(pid) {
				return nil, false, nil
			}
		}
	}
	_ = os.RemoveAll(lockDir)
	if tryCreate() {
		return func() { _ = os.RemoveAll(lockDir) }, true, nil
	}
	return nil, false, nil
}

func isPIDAliveForLock(pid int) bool {
	if pid == os.Getpid() {
		return true
	}
	p, err := os.FindProcess(pid)
	if err != nil {
		return false
	}
	// Delegate cross-platform liveness through lock file check: on Windows FindProcess fails if dead;
	// on Unix signal 0 verifies existence.
	return checkProcessAlive(p, pid)
}

// FormatHumanStatus renders the human-readable UPS status summary matching oscar-ups.sh:1198-1237.
func FormatHumanStatus(snap StatusSnapshot, cfg Config) string {
	if !cfg.Enabled && !snap.Configured {
		return "UPS monitoring: not configured\n"
	}
	st := snap.Status
	if st == "" {
		st = "UNKNOWN"
	}
	drv := cfg.Driver
	if snap.Driver != nil && *snap.Driver != "" {
		drv = *snap.Driver
	}
	uname := cfg.Target
	if uname == "" {
		uname = "auto"
	}
	if snap.UPSName != nil && *snap.UPSName != "" {
		uname = *snap.UPSName
	}
	mdlSuffix := ""
	if snap.Model != nil && *snap.Model != "" {
		mdlSuffix = ", model=" + *snap.Model
	}
	pct := "n/a"
	if snap.BatteryChargePct != nil {
		pct = fmt.Sprintf("%g", *snap.BatteryChargePct)
	}
	rt := "n/a"
	if snap.BatteryRuntimeSeconds != nil {
		rt = strconv.Itoa(*snap.BatteryRuntimeSeconds)
	}
	ld := "n/a"
	if snap.LoadPct != nil {
		ld = fmt.Sprintf("%g", *snap.LoadPct)
	}
	volt := "n/a"
	if snap.InputVoltage != nil {
		volt = fmt.Sprintf("%g", *snap.InputVoltage)
	}
	polAuto := cfg.AutoShutdown
	polPct := cfg.MinBatteryPct
	polRt := cfg.MinRuntimeSeconds
	polPowerOff := cfg.PowerOffHost
	if !cfg.Enabled && snap.Configured {
		polAuto = snap.ShutdownPolicy.AutoShutdownEnabled
		if snap.ShutdownPolicy.MinBatteryPct != nil {
			polPct = *snap.ShutdownPolicy.MinBatteryPct
		}
		if snap.ShutdownPolicy.MinRuntimeSeconds != nil {
			polRt = *snap.ShutdownPolicy.MinRuntimeSeconds
		}
		polPowerOff = snap.ShutdownPolicy.PowerOffHost
	}

	var b strings.Builder
	fmt.Fprintf(&b, "UPS monitoring: %s (driver=%s, ups=%s%s)\n", st, drv, uname, mdlSuffix)
	fmt.Fprintf(&b, "  Battery: %s%% | Runtime: %ss | Load: %s%% | Input: %sV\n", pct, rt, ld, volt)
	fmt.Fprintf(&b, "  Policy:  autoShutdown=%t, minBattery=%d%%, minRuntime=%ds, powerOffHost=%t\n", polAuto, polPct, polRt, polPowerOff)
	if snap.UpdatedAt != "" {
		fmt.Fprintf(&b, "  Updated: %s\n", snap.UpdatedAt)
	}
	if snap.Message != "" {
		fmt.Fprintf(&b, "  Message: %s\n", snap.Message)
	}
	return b.String()
}

func strPtrOrNil(s string) *string {
	if strings.TrimSpace(s) == "" {
		return nil
	}
	v := strings.TrimSpace(s)
	return &v
}
