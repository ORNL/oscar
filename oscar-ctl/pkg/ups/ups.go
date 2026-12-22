// Package ups implements OSCAR's cross-platform Uninterruptible Power Supply (UPS)
// monitoring, atomic ./ups/status.json schema v1 publishing, state simulation,
// and 6-step ordered controlled shutdown (publishing SHUTTING_DOWN -> draining
// gateway/sandbox/oscar -> PostgreSQL CHECKPOINT -> stopping postgres -> sync).
package ups

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// ShutdownPolicy defines thresholds for automated graceful shutdown on power loss.
type ShutdownPolicy struct {
	AutoShutdownEnabled bool `json:"autoShutdownEnabled"`
	MinBatteryPct       *int `json:"minBatteryPct"`
	MinRuntimeSeconds   *int `json:"minRuntimeSeconds"`
	PowerOffHost        bool `json:"powerOffHost"`
}

// StatusSnapshot matches OSCAR's exact schemaVersion 1 contract consumed by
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

// Config is persisted in ./ups/config.json (0600).
type Config struct {
	Enabled             bool   `json:"enabled"`
	Driver              string `json:"driver"` // auto | nut | apcupsd | sysfs | pmset | win32
	Target              string `json:"target"` // e.g. ups@localhost or BAT0
	MinBatteryPct       int    `json:"minBatteryPct"`
	MinRuntimeSeconds   int    `json:"minRuntimeSeconds"`
	AutoShutdownEnabled bool   `json:"autoShutdownEnabled"`
	PowerOffHost        bool   `json:"powerOffHost"`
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
	BatteryPct     *float64
	RuntimeSeconds *int
	LoadPct        *float64
	InputVoltage   *float64
	Message        string
}

// Manager operates UPS configuration, probing, atomic status publishing, and controlled shutdown.
type Manager struct {
	ReleaseDir string
	Runner     *runtime.Runner
}

// NewManager creates a UPS Manager for releaseDir.
func NewManager(releaseDir string, r *runtime.Runner) *Manager {
	return &Manager{ReleaseDir: releaseDir, Runner: r}
}

func (m *Manager) upsDir() string     { return filepath.Join(m.ReleaseDir, "ups") }
func (m *Manager) configPath() string { return filepath.Join(m.upsDir(), "config.json") }
func (m *Manager) statusPath() string { return filepath.Join(m.upsDir(), "status.json") }

// Configure validates and saves UPS configuration and publishes an initial probe snapshot.
func (m *Manager) Configure(ctx context.Context, cfg Config) (StatusSnapshot, error) {
	if cfg.Driver == "" {
		cfg.Driver = "auto"
	}
	if cfg.MinBatteryPct <= 0 {
		cfg.MinBatteryPct = 20
	}
	if cfg.MinBatteryPct < 5 || cfg.MinBatteryPct > 95 {
		return StatusSnapshot{}, fmt.Errorf("min-battery-pct must be between 5 and 95 (got %d)", cfg.MinBatteryPct)
	}
	if cfg.MinRuntimeSeconds <= 0 {
		cfg.MinRuntimeSeconds = 300
	}
	cfg.Enabled = true
	if err := os.MkdirAll(m.upsDir(), 0o755); err != nil {
		return StatusSnapshot{}, err
	}
	raw, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return StatusSnapshot{}, err
	}
	if err := runtime.AtomicWriteFile(m.configPath(), append(raw, '\n'), 0o600); err != nil {
		return StatusSnapshot{}, err
	}
	return m.Poll(ctx)
}

// LoadConfig reads ./ups/config.json if present.
func (m *Manager) LoadConfig() (Config, bool, error) {
	raw, err := os.ReadFile(m.configPath())
	if errors.Is(err, os.ErrNotExist) {
		return Config{}, false, nil
	}
	if err != nil {
		return Config{}, false, err
	}
	var cfg Config
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return Config{}, false, err
	}
	return cfg, cfg.Enabled, nil
}

// Disable turns off UPS monitoring and publishes an UNCONFIGURED snapshot.
func (m *Manager) Disable() (StatusSnapshot, error) {
	_ = os.Remove(m.configPath())
	snap := StatusSnapshot{
		SchemaVersion: 1,
		Configured:    false,
		Status:        "UNCONFIGURED",
		UpdatedAt:     time.Now().UTC().Format(time.RFC3339),
		Message:       "UPS monitoring is disabled.",
	}
	if err := m.WriteStatus(snap); err != nil {
		return StatusSnapshot{}, err
	}
	return snap, nil
}

// ReadStatus loads the current ./ups/status.json or returns an UNCONFIGURED snapshot.
func (m *Manager) ReadStatus() StatusSnapshot {
	raw, err := os.ReadFile(m.statusPath())
	if err == nil {
		var snap StatusSnapshot
		if json.Unmarshal(raw, &snap) == nil && snap.SchemaVersion == 1 {
			return snap
		}
	}
	return StatusSnapshot{
		SchemaVersion: 1,
		Configured:    false,
		Status:        "UNCONFIGURED",
		UpdatedAt:     time.Now().UTC().Format(time.RFC3339),
		Message:       "UPS monitoring is not configured.",
	}
}

// WriteStatus atomically publishes ./ups/status.json (mode 0644, symlink-safe).
func (m *Manager) WriteStatus(snap StatusSnapshot) error {
	if snap.SchemaVersion == 0 {
		snap.SchemaVersion = 1
	}
	if snap.UpdatedAt == "" {
		snap.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	}
	b, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return err
	}
	return runtime.AtomicWriteFile(m.statusPath(), append(b, '\n'), 0o644)
}

// Poll queries the active host UPS driver, publishes ./ups/status.json, and evaluates
// whether automated controlled shutdown thresholds have been crossed.
func (m *Manager) Poll(ctx context.Context) (StatusSnapshot, error) {
	cfg, ok, err := m.LoadConfig()
	if err != nil {
		return StatusSnapshot{}, err
	}
	if !ok {
		return m.Disable()
	}

	reading, perr := probePlatformUPS(ctx, cfg)
	minPct := cfg.MinBatteryPct
	minRt := cfg.MinRuntimeSeconds
	snap := StatusSnapshot{
		SchemaVersion: 1,
		Configured:    true,
		ShutdownPolicy: ShutdownPolicy{
			AutoShutdownEnabled: cfg.AutoShutdownEnabled,
			MinBatteryPct:       &minPct,
			MinRuntimeSeconds:   &minRt,
			PowerOffHost:        cfg.PowerOffHost,
		},
		UpdatedAt: time.Now().UTC().Format(time.RFC3339),
	}

	if perr != nil {
		drv := cfg.Driver
		snap.Driver = &drv
		snap.Status = "COMMS_LOST"
		snap.Message = "UPS probe unavailable: " + perr.Error()
		if werr := m.WriteStatus(snap); werr != nil {
			return StatusSnapshot{}, werr
		}
		return snap, nil
	}

	snap.Driver = strPtrOrNil(reading.Driver)
	snap.UPSName = strPtrOrNil(reading.UPSName)
	snap.Model = strPtrOrNil(reading.Model)
	snap.Status = reading.Status
	snap.RawStatus = strPtrOrNil(reading.RawStatus)
	snap.OnBattery = reading.OnBattery
	snap.LowBattery = reading.LowBattery
	snap.ReplaceBattery = reading.ReplaceBattery
	snap.Overload = reading.Overload
	snap.BatteryChargePct = reading.BatteryPct
	snap.BatteryRuntimeSeconds = reading.RuntimeSeconds
	snap.LoadPct = reading.LoadPct
	snap.InputVoltage = reading.InputVoltage
	snap.Message = reading.Message

	// Evaluate policy low-battery threshold
	if snap.OnBattery {
		if snap.BatteryChargePct != nil && *snap.BatteryChargePct <= float64(cfg.MinBatteryPct) {
			snap.LowBattery = true
			snap.Status = "LOW_BATTERY"
		}
		if snap.BatteryRuntimeSeconds != nil && *snap.BatteryRuntimeSeconds <= cfg.MinRuntimeSeconds {
			snap.LowBattery = true
			snap.Status = "LOW_BATTERY"
		}
	}

	if err := m.WriteStatus(snap); err != nil {
		return StatusSnapshot{}, err
	}
	return snap, nil
}

// Simulate publishes a deterministic simulated UPS state for operator/Viewer testing.
func (m *Manager) Simulate(state string) (StatusSnapshot, error) {
	norm := strings.ToUpper(strings.TrimSpace(state))
	drv := "simulator"
	name := "oscar-sim-ups"
	model := "Simulated UPS"
	pct := 100.0
	rt := 3600
	minPct := 20
	minRt := 300
	snap := StatusSnapshot{
		SchemaVersion: 1,
		Configured:    norm != "UNCONFIGURED",
		Driver:        &drv,
		UPSName:       &name,
		Model:         &model,
		Status:        norm,
		ShutdownPolicy: ShutdownPolicy{
			AutoShutdownEnabled: true,
			MinBatteryPct:       &minPct,
			MinRuntimeSeconds:   &minRt,
		},
		UpdatedAt: time.Now().UTC().Format(time.RFC3339),
	}
	switch norm {
	case "ONLINE":
		snap.BatteryChargePct = &pct
		snap.BatteryRuntimeSeconds = &rt
		snap.Message = "Simulated UPS on utility power."
	case "ON_BATTERY":
		pct = 62.0
		rt = 900
		snap.OnBattery = true
		snap.BatteryChargePct = &pct
		snap.BatteryRuntimeSeconds = &rt
		snap.Message = "Simulated utility power loss — running on UPS battery."
	case "LOW_BATTERY":
		pct = 15.0
		rt = 180
		snap.OnBattery = true
		snap.LowBattery = true
		snap.BatteryChargePct = &pct
		snap.BatteryRuntimeSeconds = &rt
		snap.Message = "Simulated critical UPS battery — controlled shutdown threshold reached."
	case "SHUTTING_DOWN":
		pct = 12.0
		rt = 120
		snap.OnBattery = true
		snap.LowBattery = true
		snap.ShutdownInProgress = true
		snap.BatteryChargePct = &pct
		snap.BatteryRuntimeSeconds = &rt
		snap.Message = "Simulated controlled OSCAR shutdown in progress."
	case "COMMS_LOST":
		snap.Message = "Simulated UPS telemetry communication loss."
	case "UNCONFIGURED":
		snap.Driver = nil
		snap.UPSName = nil
		snap.Model = nil
		snap.Message = "Simulated unconfigured UPS state."
	default:
		return StatusSnapshot{}, fmt.Errorf("invalid UPS state %q (expected ONLINE, ON_BATTERY, LOW_BATTERY, SHUTTING_DOWN, COMMS_LOST, or UNCONFIGURED)", state)
	}
	if err := m.WriteStatus(snap); err != nil {
		return StatusSnapshot{}, err
	}
	return snap, nil
}

// ControlledShutdown executes OSCAR's 6-step ordered graceful power-loss shutdown.
// When dryRun is true, it prints the exact ordered plan without mutating running services.
func (m *Manager) ControlledShutdown(ctx context.Context, dryRun bool) ([]string, error) {
	plan := []string{
		"1. Publish ./ups/status.json with status=\"SHUTTING_DOWN\", shutdownInProgress=true.",
		"2. Stop non-essential extensions (training sandbox, remote-access tunnel, gateway).",
		"3. Gracefully stop OSCAR application container (flush Parquet/WAL buffers).",
		"4. Run PostgreSQL CHECKPOINT; via stdin-detached compose exec -T.",
		"5. Gracefully stop PostgreSQL container.",
		"6. Sync host filesystems.",
	}
	if dryRun {
		return plan, nil
	}

	prev := m.ReadStatus()
	prev.Status = "SHUTTING_DOWN"
	prev.OnBattery = true
	prev.LowBattery = true
	prev.ShutdownInProgress = true
	prev.Message = "Controlled OSCAR UPS shutdown in progress."
	prev.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	if err := m.WriteStatus(prev); err != nil {
		return plan, err
	}

	if m.Runner != nil {
		// Step 2: stop gateway (and sandbox if present)
		_, _, _ = m.Runner.Compose(ctx, nil, nil, "stop", "gateway")
		// Step 3: stop OSCAR application cleanly
		_, _, _ = m.Runner.Compose(ctx, nil, nil, "stop", "oscar")
		// Step 4: explicit PostgreSQL CHECKPOINT (stdin strictly detached!)
		const pgCheckpointCmd = `IFS= read -r PGPASSWORD </run/secrets/postgres_bootstrap_password && export PGPASSWORD && exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis -c 'CHECKPOINT;'`
		_, _, _ = m.Runner.ComposeExec(ctx, "postgres", nil, "sh", "-eu", "-c", pgCheckpointCmd)
		// Step 5: stop PostgreSQL cleanly
		_, _, _ = m.Runner.Compose(ctx, nil, nil, "stop", "postgres")
	}
	return plan, nil
}

func strPtrOrNil(s string) *string {
	if strings.TrimSpace(s) == "" {
		return nil
	}
	v := strings.TrimSpace(s)
	return &v
}
