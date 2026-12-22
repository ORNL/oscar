package runtime

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
)

const maxRuntimeManifestBytes = 65536

var (
	wslDistroNameRe = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)
	windowsOwnerSID = regexp.MustCompile(`^S-1-[0-9-]+$`)
)

// WindowsRuntimeManifest mirrors C:\ProgramData\OSCAR\runtime.json
// (schemaVersion 1, managed by oscar-windows-runtime.ps1).
type WindowsRuntimeManifest struct {
	SchemaVersion   int         `json:"schemaVersion"`
	Runtime         BackendMode `json:"runtime"`
	WSLDistro       string      `json:"wslDistro"`
	InstallDir      string      `json:"installDir,omitempty"`
	OwnerSID        string      `json:"ownerSid,omitempty"`
	UpdatedAtUTC    string      `json:"updatedAtUtc,omitempty"`
	ManifestPath    string      `json:"-"`
	ManifestPresent bool        `json:"-"`
}

// DefaultWindowsRuntimeManifestPath resolves OSCAR_RUNTIME_MANIFEST_PATH or
// %ProgramData%\OSCAR\runtime.json on Windows (empty string on non-Windows unless overridden).
func DefaultWindowsRuntimeManifestPath() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_RUNTIME_MANIFEST_PATH")); env != "" {
		if abs, err := filepath.Abs(env); err == nil {
			return abs
		}
		return env
	}
	if runtime.GOOS != "windows" {
		return ""
	}
	progData := strings.TrimSpace(os.Getenv("ProgramData"))
	if progData == "" {
		progData = `C:\ProgramData`
	}
	return filepath.Join(progData, "OSCAR", "runtime.json")
}

// LoadWindowsRuntimeManifest reads and validates runtime.json with strict parity to
// Get-OscarWindowsRuntime in dist/release/oscar-windows-runtime.ps1:272-339.
// When the manifest is absent, returns default docker-desktop / OSCAR-Linux with ManifestPresent=false.
func LoadWindowsRuntimeManifest(manifestPath string) (WindowsRuntimeManifest, error) {
	path := strings.TrimSpace(manifestPath)
	if path == "" {
		path = DefaultWindowsRuntimeManifestPath()
	}
	def := WindowsRuntimeManifest{
		SchemaVersion:   1,
		Runtime:         BackendDockerDesktop,
		WSLDistro:       DefaultWSLDistroName,
		ManifestPath:    path,
		ManifestPresent: false,
	}
	if path == "" {
		return def, nil
	}
	if _, err := os.Lstat(path); errors.Is(err, os.ErrNotExist) {
		return def, nil
	}
	raw, err := ReadRegularFileBounded(path, maxRuntimeManifestBytes)
	if err != nil {
		return WindowsRuntimeManifest{}, fmt.Errorf("OSCAR runtime manifest %s: %w", path, err)
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return WindowsRuntimeManifest{}, fmt.Errorf("OSCAR runtime manifest is empty: %s", path)
	}

	var parsed struct {
		SchemaVersion *int    `json:"schemaVersion"`
		Runtime       *string `json:"runtime"`
		WSLDistro     *string `json:"wslDistro"`
		InstallDir    *string `json:"installDir"`
		OwnerSID      *string `json:"ownerSid"`
		UpdatedAtUTC  *string `json:"updatedAtUtc"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return WindowsRuntimeManifest{}, fmt.Errorf("parse OSCAR runtime manifest %s: %w", path, err)
	}

	schemaVer := 1
	if parsed.SchemaVersion != nil {
		schemaVer = *parsed.SchemaVersion
	}
	if schemaVer != 1 {
		return WindowsRuntimeManifest{}, fmt.Errorf("unsupported OSCAR runtime manifest schemaVersion %d in %s", schemaVer, path)
	}

	rtMode := BackendDockerDesktop
	if parsed.Runtime != nil {
		rtRaw := strings.ToLower(strings.TrimSpace(*parsed.Runtime))
		switch BackendMode(rtRaw) {
		case BackendDockerDesktop, BackendWSLDistro:
			rtMode = BackendMode(rtRaw)
		default:
			return WindowsRuntimeManifest{}, fmt.Errorf("invalid OSCAR runtime value %q in %s (expected docker-desktop or wsl-native)", rtRaw, path)
		}
	}

	distro := DefaultWSLDistroName
	if parsed.WSLDistro != nil && strings.TrimSpace(*parsed.WSLDistro) != "" {
		distro = strings.TrimSpace(*parsed.WSLDistro)
	}
	if !wslDistroNameRe.MatchString(distro) {
		return WindowsRuntimeManifest{}, fmt.Errorf("invalid OSCAR runtime wslDistro %q in %s", distro, path)
	}

	var installDir, ownerSID, updatedAt string
	if parsed.InstallDir != nil {
		installDir = strings.TrimSpace(*parsed.InstallDir)
	}
	if parsed.OwnerSID != nil {
		ownerSID = strings.TrimSpace(*parsed.OwnerSID)
		if ownerSID != "" && !windowsOwnerSID.MatchString(ownerSID) {
			return WindowsRuntimeManifest{}, fmt.Errorf("invalid OSCAR runtime ownerSid %q in %s", ownerSID, path)
		}
	}
	if parsed.UpdatedAtUTC != nil {
		updatedAt = strings.TrimSpace(*parsed.UpdatedAtUTC)
	}

	return WindowsRuntimeManifest{
		SchemaVersion:   schemaVer,
		Runtime:         rtMode,
		WSLDistro:       distro,
		InstallDir:      installDir,
		OwnerSID:        ownerSID,
		UpdatedAtUTC:    updatedAt,
		ManifestPath:    path,
		ManifestPresent: true,
	}, nil
}
