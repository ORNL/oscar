package ups

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const (
	maxUPSConfigBytes = 65536
	maxUPSStatusBytes = 65536
)

var validTargetRe = regexp.MustCompile(`^[A-Za-z0-9._:@/+-]+$`)

// Config holds host-level UPS monitoring settings persisted OUTSIDE ./ups/
// (never inside ./ups/, which is bind-mounted read-only into the non-root container).
// Unix default: /etc/oscar/ups.env (mode 0600)
// Windows default: %ProgramData%\OSCAR\ups.json (mode 0600)
type Config struct {
	Enabled           bool   `json:"enabled"`
	Driver            string `json:"driver"` // auto | nut | apcupsd | sysfs | win32 | pmset
	Target            string `json:"target"` // e.g. ups@localhost, 127.0.0.1:3551, hid-ups0
	AutoShutdown      bool   `json:"autoShutdown"`
	MinBatteryPct     int    `json:"minBatteryPct"`
	MinRuntimeSeconds int    `json:"minRuntimeSeconds"`
	PowerOffHost      bool   `json:"powerOffHost"`
}

// DefaultConfig returns OSCAR's canonical default UPS policy matching oscar-ups.{sh,ps1}.
func DefaultConfig() Config {
	return Config{
		Enabled:           false,
		Driver:            "auto",
		Target:            "",
		AutoShutdown:      true,
		MinBatteryPct:     20,
		MinRuntimeSeconds: 300,
		PowerOffHost:      true,
	}
}

// DefaultConfigPath resolves OSCAR_UPS_CONFIG_FILE or the OS-standard path outside ./ups/.
func DefaultConfigPath() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_UPS_CONFIG_FILE")); env != "" {
		return env
	}
	if runtime.GOOS == "windows" {
		progData := strings.TrimSpace(os.Getenv("ProgramData"))
		if progData == "" {
			progData = `C:\ProgramData`
		}
		return filepath.Join(progData, "OSCAR", "ups.json")
	}
	return "/etc/oscar/ups.env"
}

// IsValidTarget validates UPS target strings matching oscar-ups.sh:176-185 and oscar-ups.ps1:180-186.
func IsValidTarget(val string) bool {
	if val == "" {
		return true
	}
	if len(val) > 256 {
		return false
	}
	if strings.Contains(val, "..") {
		return false
	}
	return validTargetRe.MatchString(val)
}

// ValidateConfig checks driver allowlist, target syntax, and threshold bounds for goos.
func ValidateConfig(cfg Config, goos string) error {
	if goos == "" {
		goos = runtime.GOOS
	}
	drv := strings.ToLower(strings.TrimSpace(cfg.Driver))
	switch goos {
	case "windows":
		switch drv {
		case "auto", "win32", "nut", "apcupsd":
		default:
			return fmt.Errorf("--driver must be one of: auto, win32, nut, apcupsd (got %q)", cfg.Driver)
		}
	case "darwin":
		switch drv {
		case "auto", "pmset", "nut", "apcupsd":
		default:
			return fmt.Errorf("--driver must be one of: auto, pmset, nut, apcupsd (got %q)", cfg.Driver)
		}
	default:
		switch drv {
		case "auto", "nut", "apcupsd", "sysfs":
		default:
			return fmt.Errorf("--driver must be one of: auto, nut, apcupsd, sysfs (got %q)", cfg.Driver)
		}
	}
	if !IsValidTarget(cfg.Target) {
		return fmt.Errorf("invalid --target value: %q", cfg.Target)
	}
	if cfg.MinBatteryPct < 5 || cfg.MinBatteryPct > 95 {
		return fmt.Errorf("--min-battery-pct must be an integer between 5 and 95 (got %d)", cfg.MinBatteryPct)
	}
	if cfg.MinRuntimeSeconds < 60 || cfg.MinRuntimeSeconds > 7200 {
		return fmt.Errorf("--min-runtime-seconds must be an integer between 60 and 7200 (got %d)", cfg.MinRuntimeSeconds)
	}
	return nil
}

// LoadConfigFile reads either Linux ups.env or Windows ups.json safely (O_NOFOLLOW, 64 KiB cap).
// Missing files return DefaultConfig() with exists=false and nil error.
func LoadConfigFile(path string) (Config, bool, error) {
	cfg := DefaultConfig()
	if strings.TrimSpace(path) == "" {
		path = DefaultConfigPath()
	}
	if _, err := os.Lstat(path); errors.Is(err, os.ErrNotExist) {
		return cfg, false, nil
	}
	raw, err := oscarRt.ReadRegularFileBounded(path, maxUPSConfigBytes)
	if err != nil {
		return cfg, false, err
	}
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return cfg, false, nil
	}

	if strings.HasPrefix(trimmed, "{") {
		var j struct {
			Enabled           *bool   `json:"enabled"`
			Driver            *string `json:"driver"`
			Target            *string `json:"target"`
			AutoShutdown      *bool   `json:"autoShutdown"`
			MinBatteryPct     *int    `json:"minBatteryPct"`
			MinRuntimeSeconds *int    `json:"minRuntimeSeconds"`
			PowerOffHost      *bool   `json:"powerOffHost"`
		}
		if err := json.Unmarshal(raw, &j); err != nil {
			return cfg, false, fmt.Errorf("parse UPS JSON config %s: %w", path, err)
		}
		if j.Enabled != nil {
			cfg.Enabled = *j.Enabled
		}
		if j.Driver != nil {
			d := strings.ToLower(strings.TrimSpace(*j.Driver))
			if isAnyKnownDriver(d) {
				cfg.Driver = d
			}
		}
		if j.Target != nil && IsValidTarget(strings.TrimSpace(*j.Target)) {
			cfg.Target = strings.TrimSpace(*j.Target)
		}
		if j.AutoShutdown != nil {
			cfg.AutoShutdown = *j.AutoShutdown
		}
		if j.MinBatteryPct != nil && *j.MinBatteryPct >= 5 && *j.MinBatteryPct <= 95 {
			cfg.MinBatteryPct = *j.MinBatteryPct
		}
		if j.MinRuntimeSeconds != nil && *j.MinRuntimeSeconds >= 60 && *j.MinRuntimeSeconds <= 7200 {
			cfg.MinRuntimeSeconds = *j.MinRuntimeSeconds
		}
		if j.PowerOffHost != nil {
			cfg.PowerOffHost = *j.PowerOffHost
		}
		return cfg, true, nil
	}

	// Linux /etc/oscar/ups.env KEY=VAL format
	kv := map[string]string{}
	for _, line := range strings.Split(trimmed, "\n") {
		line = strings.TrimSuffix(line, "\r")
		t := strings.TrimSpace(line)
		if t == "" || strings.HasPrefix(t, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		if _, seen := kv[k]; !seen {
			kv[k] = strings.TrimSpace(v)
		}
	}
	if b, ok := parseStrictBool(kv["OSCAR_UPS_ENABLED"]); ok {
		cfg.Enabled = b
	}
	if d := strings.ToLower(kv["OSCAR_UPS_DRIVER"]); isAnyKnownDriver(d) {
		cfg.Driver = d
	}
	if tgt := kv["OSCAR_UPS_TARGET"]; IsValidTarget(tgt) {
		cfg.Target = tgt
	}
	if b, ok := parseStrictBool(kv["OSCAR_UPS_AUTO_SHUTDOWN"]); ok {
		cfg.AutoShutdown = b
	}
	if n, err := strconv.Atoi(kv["OSCAR_UPS_MIN_BATTERY_PCT"]); err == nil && n >= 5 && n <= 95 {
		cfg.MinBatteryPct = n
	}
	if n, err := strconv.Atoi(kv["OSCAR_UPS_MIN_RUNTIME_SECONDS"]); err == nil && n >= 60 && n <= 7200 {
		cfg.MinRuntimeSeconds = n
	}
	if b, ok := parseStrictBool(kv["OSCAR_UPS_POWEROFF_HOST"]); ok {
		cfg.PowerOffHost = b
	}
	return cfg, true, nil
}

// SaveConfigFile atomically persists cfg with mode 0600 outside ./ups/, choosing
// JSON format for *.json paths and KEY=VAL ups.env format otherwise.
func SaveConfigFile(path string, cfg Config) error {
	if strings.TrimSpace(path) == "" {
		path = DefaultConfigPath()
	}
	if err := oscarRt.CheckPathIsSafeFile(path); err != nil {
		return fmt.Errorf("UPS configuration path is unsafe: %w", err)
	}
	if strings.EqualFold(filepath.Ext(path), ".json") {
		doc := struct {
			SchemaVersion     int    `json:"schemaVersion"`
			Enabled           bool   `json:"enabled"`
			Driver            string `json:"driver"`
			Target            string `json:"target"`
			AutoShutdown      bool   `json:"autoShutdown"`
			MinBatteryPct     int    `json:"minBatteryPct"`
			MinRuntimeSeconds int    `json:"minRuntimeSeconds"`
			PowerOffHost      bool   `json:"powerOffHost"`
			UpdatedAt         string `json:"updatedAt"`
		}{
			SchemaVersion:     1,
			Enabled:           cfg.Enabled,
			Driver:            cfg.Driver,
			Target:            cfg.Target,
			AutoShutdown:      cfg.AutoShutdown,
			MinBatteryPct:     cfg.MinBatteryPct,
			MinRuntimeSeconds: cfg.MinRuntimeSeconds,
			PowerOffHost:      cfg.PowerOffHost,
			UpdatedAt:         time.Now().UTC().Format(time.RFC3339),
		}
		raw, err := json.MarshalIndent(doc, "", "  ")
		if err != nil {
			return err
		}
		return oscarRt.AtomicWriteFile(path, append(raw, '\n'), 0o600)
	}

	var b strings.Builder
	b.WriteString("# OSCAR Native UPS Monitoring Configuration (managed by oscar-ctl)\n")
	fmt.Fprintf(&b, "OSCAR_UPS_ENABLED=%t\n", cfg.Enabled)
	fmt.Fprintf(&b, "OSCAR_UPS_DRIVER=%s\n", cfg.Driver)
	fmt.Fprintf(&b, "OSCAR_UPS_TARGET=%s\n", cfg.Target)
	fmt.Fprintf(&b, "OSCAR_UPS_AUTO_SHUTDOWN=%t\n", cfg.AutoShutdown)
	fmt.Fprintf(&b, "OSCAR_UPS_MIN_BATTERY_PCT=%d\n", cfg.MinBatteryPct)
	fmt.Fprintf(&b, "OSCAR_UPS_MIN_RUNTIME_SECONDS=%d\n", cfg.MinRuntimeSeconds)
	fmt.Fprintf(&b, "OSCAR_UPS_POWEROFF_HOST=%t\n", cfg.PowerOffHost)
	return oscarRt.AtomicWriteFile(path, []byte(b.String()), 0o600)
}

func isAnyKnownDriver(d string) bool {
	switch d {
	case "auto", "nut", "apcupsd", "sysfs", "win32", "pmset":
		return true
	default:
		return false
	}
}

func parseStrictBool(s string) (bool, bool) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "true":
		return true, true
	case "false":
		return false, true
	default:
		return false, false
	}
}
