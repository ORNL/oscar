// Package hosthealth collects read-only host hardware, NVMe/SSD SMART wear,
// disk/inode capacity, O(1) flat-directory high-water counts, thermal, NIC,
// NTP, continual-backup timer health, WSL VHDX non-sparse health, and OS patch
// readiness metrics, publishing them atomically to ./host-health/status.json
// (mode 0644) for OSCAR's predictive subsystem health engine.
//
// Security invariants:
//   - Strictly read-only host telemetry; zero container daemon socket access.
//   - Rejects symbolic links / NTFS reparse points on release dir, host-health/,
//     status.json, and all backup/verify/pause-marker files (O_NOFOLLOW).
//   - Every external probe is timeout-bounded with stdin strictly detached.
package hosthealth

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const maxStatusReadBytes = 131072 // 128 KiB contract per AGENTS.md

// AcademyTelemetry holds optional redacted OSCAR Academy pool metadata
// included in host-health snapshots only when Academy is initialized on Linux.
// Strictly zero secrets, zero host SOP paths, and zero trainee identifiers.
type AcademyTelemetry struct {
	Initialized          bool   `json:"initialized"`
	AgentActive          bool   `json:"agentActive"`
	AuthMode             string `json:"authMode,omitempty"`
	TraineeVersion       string `json:"traineeVersion,omitempty"`
	ActiveSessions       int    `json:"activeSessions"`
	MaxSessions          int    `json:"maxSessions"`
	EffectiveMaxSessions int    `json:"effectiveMaxSessions"`
	WaitingCount         int    `json:"waitingCount"`
	LimitingFactor       string `json:"limitingFactor,omitempty"`
	Draining             bool   `json:"draining"`
	DrainReason          string `json:"drainReason,omitempty"`
	OrgSopConfigured     bool   `json:"orgSopConfigured"`
}

// Snapshot represents OSCAR's schemaVersion 1 host-health telemetry contract
// at ./host-health/status.json (60 Linux/macOS keys + 5 Windows-only WSL keys).
type Snapshot struct {
	SchemaVersion                     int      `json:"schemaVersion"`
	UpdatedAt                         string   `json:"updatedAt"`
	OSFamily                          *string  `json:"osFamily"`
	SSDModel                          *string  `json:"ssdModel"`
	NVMeWearPctUsed                   *float64 `json:"nvmeWearPctUsed"`
	NVMeAvailableSparePct             *float64 `json:"nvmeAvailableSparePct"`
	NVMeMediaErrors                   *int64   `json:"nvmeMediaErrors"`
	NVMeUnsafeShutdowns               *int64   `json:"nvmeUnsafeShutdowns"`
	NVMeTempCMax                      *float64 `json:"nvmeTempCMax"`
	NVMeProjectedEnduranceYrs         *float64 `json:"nvmeProjectedEnduranceYrs"`
	USBBackupWearPctUsed              *float64 `json:"usbBackupWearPctUsed"`
	HoursSinceVerifiedBackup          *float64 `json:"hoursSinceVerifiedBackup"`
	BackupEnabled                     bool     `json:"backupEnabled"`
	DiskUsedPct                       *float64 `json:"diskUsedPct"`
	DiskUsedBytes                     *uint64  `json:"diskUsedBytes"`
	DiskTotalBytes                    *uint64  `json:"diskTotalBytes"`
	CPUTempCMax                       *float64 `json:"cpuTempCMax"`
	CPUThermalThrottleCount           *int64   `json:"cpuThermalThrottleCount"`
	NICLinkSpeedMbps                  *int     `json:"nicLinkSpeedMbps"`
	NICRxTxErrors                     *int64   `json:"nicRxTxErrors"`
	NICRxDropped                      *int64   `json:"nicRxDropped"`
	NICCarrierChanges                 *int64   `json:"nicCarrierChanges"`
	NTPOffsetMs                       *float64 `json:"ntpOffsetMs"`
	NTPSynced                         bool     `json:"ntpSynced"`
	InodeUsedPct                      *float64 `json:"inodeUsedPct"`
	InodeUsedCount                    *uint64  `json:"inodeUsedCount"`
	InodeTotalCount                   *uint64  `json:"inodeTotalCount"`
	MaxFlatDirEntries                 *int     `json:"maxFlatDirEntries"`
	BackupLastVerifiedAt              *string  `json:"backupLastVerifiedAt"`
	BackupVerifyPassed                *bool    `json:"backupVerifyPassed"`
	BackupVerifyMessage               *string  `json:"backupVerifyMessage"`
	ContainerRuntime                  string   `json:"containerRuntime"`
	WSLVhdxBytes                      *uint64  `json:"wslVhdxBytes"`
	WSLVhdxSparse                     *bool    `json:"wslVhdxSparse"`
	WSLVhdxExt4UsedBytes              *uint64  `json:"wslVhdxExt4UsedBytes,omitempty"`
	WSLVhdxSlackBytes                 *uint64  `json:"wslVhdxSlackBytes,omitempty"`
	WSLGuestRebootRequired            *bool    `json:"wslGuestRebootRequired,omitempty"`
	WSLGuestPendingSecurityUpdates    *int     `json:"wslGuestPendingSecurityUpdates,omitempty"`
	WSLGuestLastPatchedAt             *string  `json:"wslGuestLastPatchedAt,omitempty"`
	DockerBackendRSSBytes             *uint64  `json:"dockerBackendRssBytes"`
	VmmemWSLBytes                     *uint64  `json:"vmmemWslBytes"`
	HostWatchdogActive                bool     `json:"hostWatchdogActive"`
	HostOSPrettyName                  *string  `json:"hostOsPrettyName"`
	HostArchitecture                  *string  `json:"hostArchitecture"`
	HostCPUModel                      *string  `json:"hostCpuModel"`
	HostCPUCores                      *int     `json:"hostCpuCores"`
	HostMemoryTotalBytes              *uint64  `json:"hostMemoryTotalBytes"`
	HostShmBytes                      *uint64  `json:"hostShmBytes"`
	USBBackupMode                     *string  `json:"usbBackupMode"`
	USBBackupTargetLabel              *string  `json:"usbBackupTargetLabel"`
	USBBackupTimerEnabled             *bool    `json:"usbBackupTimerEnabled"`
	USBBackupTimerActive              *bool    `json:"usbBackupTimerActive"`
	USBBackupTimerPausedByMaintenance *bool    `json:"usbBackupTimerPausedByMaintenance"`
	USBBackupTimerWarning             *string  `json:"usbBackupTimerWarning"`
	HostBootFreeBytes                 *uint64  `json:"hostBootFreeBytes"`
	HostBootUsedPct                   *float64 `json:"hostBootUsedPct"`
	HostOSRebootRequired              *bool    `json:"hostOsRebootRequired"`
	HostOSPendingSecurityUpdates      *int     `json:"hostOsPendingSecurityUpdates"`
	HostOSPendingTotalUpdates         *int     `json:"hostOsPendingTotalUpdates"`
	HostOSPendingDockerUpdates        *int     `json:"hostOsPendingDockerUpdates"`
	HostOSLastPatchedAt               *string  `json:"hostOsLastPatchedAt"`
	HostOSAptCacheAgeDays             *int     `json:"hostOsAptCacheAgeDays"`
	HostOSLtsEolDate                  *string  `json:"hostOsLtsEolDate"`
	HostOSDockerHeld                  *bool             `json:"hostOsDockerHeld"`
	HostOSTpm2LuksActive              *bool             `json:"hostOsTpm2LuksActive"`
	Academy                           *AcademyTelemetry `json:"academy,omitempty"`
}

// windowsSnapshotWire emits the exact 50-key schema produced by oscar-host-health.ps1:330-381
// (including null-valued WSL VHDX/guest keys and omitting Linux-only systemd/APT keys).
type windowsSnapshotWire struct {
	SchemaVersion                  int      `json:"schemaVersion"`
	UpdatedAt                      string   `json:"updatedAt"`
	OSFamily                       *string  `json:"osFamily"`
	SSDModel                       *string  `json:"ssdModel"`
	NVMeWearPctUsed                *float64 `json:"nvmeWearPctUsed"`
	NVMeAvailableSparePct          *float64 `json:"nvmeAvailableSparePct"`
	NVMeMediaErrors                *int64   `json:"nvmeMediaErrors"`
	NVMeUnsafeShutdowns            *int64   `json:"nvmeUnsafeShutdowns"`
	NVMeTempCMax                   *float64 `json:"nvmeTempCMax"`
	NVMeProjectedEnduranceYrs      *float64 `json:"nvmeProjectedEnduranceYrs"`
	USBBackupWearPctUsed           *float64 `json:"usbBackupWearPctUsed"`
	HoursSinceVerifiedBackup       *float64 `json:"hoursSinceVerifiedBackup"`
	BackupEnabled                  bool     `json:"backupEnabled"`
	DiskUsedPct                    *float64 `json:"diskUsedPct"`
	DiskUsedBytes                  *uint64  `json:"diskUsedBytes"`
	DiskTotalBytes                 *uint64  `json:"diskTotalBytes"`
	CPUTempCMax                    *float64 `json:"cpuTempCMax"`
	CPUThermalThrottleCount        *int64   `json:"cpuThermalThrottleCount"`
	NICLinkSpeedMbps               *int     `json:"nicLinkSpeedMbps"`
	NICRxTxErrors                  *int64   `json:"nicRxTxErrors"`
	NICRxDropped                   *int64   `json:"nicRxDropped"`
	NICCarrierChanges              *int64   `json:"nicCarrierChanges"`
	NTPOffsetMs                    *float64 `json:"ntpOffsetMs"`
	NTPSynced                      bool     `json:"ntpSynced"`
	InodeUsedPct                   *float64 `json:"inodeUsedPct"`
	InodeUsedCount                 *uint64  `json:"inodeUsedCount"`
	InodeTotalCount                *uint64  `json:"inodeTotalCount"`
	MaxFlatDirEntries              *int     `json:"maxFlatDirEntries"`
	BackupLastVerifiedAt           *string  `json:"backupLastVerifiedAt"`
	BackupVerifyPassed             *bool    `json:"backupVerifyPassed"`
	BackupVerifyMessage            *string  `json:"backupVerifyMessage"`
	ContainerRuntime               string   `json:"containerRuntime"`
	WSLVhdxBytes                   *uint64  `json:"wslVhdxBytes"`
	WSLVhdxSparse                  *bool    `json:"wslVhdxSparse"`
	WSLVhdxExt4UsedBytes           *uint64  `json:"wslVhdxExt4UsedBytes"`
	WSLVhdxSlackBytes              *uint64  `json:"wslVhdxSlackBytes"`
	WSLGuestRebootRequired         *bool    `json:"wslGuestRebootRequired"`
	WSLGuestPendingSecurityUpdates *int     `json:"wslGuestPendingSecurityUpdates"`
	WSLGuestLastPatchedAt          *string  `json:"wslGuestLastPatchedAt"`
	DockerBackendRSSBytes          *uint64  `json:"dockerBackendRssBytes"`
	VmmemWSLBytes                  *uint64  `json:"vmmemWslBytes"`
	HostWatchdogActive             bool     `json:"hostWatchdogActive"`
	HostOSPrettyName               *string  `json:"hostOsPrettyName"`
	HostArchitecture               *string  `json:"hostArchitecture"`
	HostCPUModel                   *string  `json:"hostCpuModel"`
	HostCPUCores                   *int     `json:"hostCpuCores"`
	HostMemoryTotalBytes           *uint64  `json:"hostMemoryTotalBytes"`
	HostShmBytes                   *uint64  `json:"hostShmBytes"`
	USBBackupMode                  *string  `json:"usbBackupMode"`
	USBBackupTargetLabel           *string  `json:"usbBackupTargetLabel"`
}

// MarshalJSON preserves exact 60-key Linux/macOS parity (oscar-host-health.sh:1315-1375)
// and exact 50-key Windows parity (oscar-host-health.ps1:330-381).
func (s Snapshot) MarshalJSON() ([]byte, error) {
	if strings.HasPrefix(s.ContainerRuntime, "windows-") {
		w := windowsSnapshotWire{
			SchemaVersion:                  s.SchemaVersion,
			UpdatedAt:                      s.UpdatedAt,
			OSFamily:                       s.OSFamily,
			SSDModel:                       s.SSDModel,
			NVMeWearPctUsed:                s.NVMeWearPctUsed,
			NVMeAvailableSparePct:          s.NVMeAvailableSparePct,
			NVMeMediaErrors:                s.NVMeMediaErrors,
			NVMeUnsafeShutdowns:            s.NVMeUnsafeShutdowns,
			NVMeTempCMax:                   s.NVMeTempCMax,
			NVMeProjectedEnduranceYrs:      s.NVMeProjectedEnduranceYrs,
			USBBackupWearPctUsed:           s.USBBackupWearPctUsed,
			HoursSinceVerifiedBackup:       s.HoursSinceVerifiedBackup,
			BackupEnabled:                  s.BackupEnabled,
			DiskUsedPct:                    s.DiskUsedPct,
			DiskUsedBytes:                  s.DiskUsedBytes,
			DiskTotalBytes:                 s.DiskTotalBytes,
			CPUTempCMax:                    s.CPUTempCMax,
			CPUThermalThrottleCount:        s.CPUThermalThrottleCount,
			NICLinkSpeedMbps:               s.NICLinkSpeedMbps,
			NICRxTxErrors:                  s.NICRxTxErrors,
			NICRxDropped:                   s.NICRxDropped,
			NICCarrierChanges:              s.NICCarrierChanges,
			NTPOffsetMs:                    s.NTPOffsetMs,
			NTPSynced:                      s.NTPSynced,
			InodeUsedPct:                   s.InodeUsedPct,
			InodeUsedCount:                 s.InodeUsedCount,
			InodeTotalCount:                s.InodeTotalCount,
			MaxFlatDirEntries:              s.MaxFlatDirEntries,
			BackupLastVerifiedAt:           s.BackupLastVerifiedAt,
			BackupVerifyPassed:             s.BackupVerifyPassed,
			BackupVerifyMessage:            s.BackupVerifyMessage,
			ContainerRuntime:               s.ContainerRuntime,
			WSLVhdxBytes:                   s.WSLVhdxBytes,
			WSLVhdxSparse:                  s.WSLVhdxSparse,
			WSLVhdxExt4UsedBytes:           s.WSLVhdxExt4UsedBytes,
			WSLVhdxSlackBytes:              s.WSLVhdxSlackBytes,
			WSLGuestRebootRequired:         s.WSLGuestRebootRequired,
			WSLGuestPendingSecurityUpdates: s.WSLGuestPendingSecurityUpdates,
			WSLGuestLastPatchedAt:          s.WSLGuestLastPatchedAt,
			DockerBackendRSSBytes:          s.DockerBackendRSSBytes,
			VmmemWSLBytes:                  s.VmmemWSLBytes,
			HostWatchdogActive:             s.HostWatchdogActive,
			HostOSPrettyName:               s.HostOSPrettyName,
			HostArchitecture:               s.HostArchitecture,
			HostCPUModel:                   s.HostCPUModel,
			HostCPUCores:                   s.HostCPUCores,
			HostMemoryTotalBytes:           s.HostMemoryTotalBytes,
			HostShmBytes:                   s.HostShmBytes,
			USBBackupMode:                  s.USBBackupMode,
			USBBackupTargetLabel:           s.USBBackupTargetLabel,
		}
		return json.Marshal(w)
	}
	type linuxAlias Snapshot
	la := linuxAlias(s)
	// Ensure Linux/macOS wire schema strictly omits the 5 Windows-only fields.
	la.WSLVhdxExt4UsedBytes = nil
	la.WSLVhdxSlackBytes = nil
	la.WSLGuestRebootRequired = nil
	la.WSLGuestPendingSecurityUpdates = nil
	la.WSLGuestLastPatchedAt = nil
	return json.Marshal(la)
}

// Collector gathers and publishes host health snapshots for a release directory.
type Collector struct {
	ReleaseDir string
	// Now optionally overrides wall-clock time for deterministic testing.
	Now func() time.Time
}

// NewCollector returns a Collector for releaseDir.
func NewCollector(releaseDir string) *Collector {
	return &Collector{ReleaseDir: releaseDir}
}

func (c *Collector) nowUTC() time.Time {
	if c.Now != nil {
		return c.Now().UTC()
	}
	return time.Now().UTC()
}

// StatusPath returns the canonical ./host-health/status.json path.
func (c *Collector) StatusPath() string {
	return filepath.Join(c.ReleaseDir, "host-health", "status.json")
}

// AssertPathsSafe verifies releaseDir, ./host-health, and ./host-health/status.json
// contain zero symlinks or NTFS reparse points.
func (c *Collector) AssertPathsSafe() error {
	if err := oscarRt.CheckPathIsSafeDir(c.ReleaseDir); err != nil {
		return fmt.Errorf("release directory is unsafe: %w", err)
	}
	hhDir := filepath.Join(c.ReleaseDir, "host-health")
	if err := oscarRt.CheckPathIsSafeDir(hhDir); err != nil {
		return fmt.Errorf("host-health directory is unsafe: %w", err)
	}
	if err := oscarRt.CheckPathIsSafeFile(c.StatusPath()); err != nil {
		return fmt.Errorf("host-health status file is unsafe: %w", err)
	}
	return nil
}

// Collect gathers a fresh read-only Snapshot without writing to disk.
func (c *Collector) Collect(ctx context.Context) (Snapshot, error) {
	now := c.nowUTC()
	snap := Snapshot{
		SchemaVersion: 1,
		UpdatedAt:     now.Format(time.RFC3339),
	}
	populatePlatformHealth(ctx, c.ReleaseDir, now, &snap)
	return snap, nil
}

// CollectAndPublish collects fresh host telemetry and atomically writes
// ./host-health/status.json (mode 0644, symlink/reparse fail-closed).
func (c *Collector) CollectAndPublish(ctx context.Context) (Snapshot, error) {
	if err := c.AssertPathsSafe(); err != nil {
		return Snapshot{}, err
	}
	hhDir := filepath.Join(c.ReleaseDir, "host-health")
	if err := os.MkdirAll(hhDir, 0o755); err != nil {
		return Snapshot{}, err
	}
	_ = os.Chmod(hhDir, 0o755)
	if err := c.AssertPathsSafe(); err != nil {
		return Snapshot{}, err
	}

	snap, err := c.Collect(ctx)
	if err != nil {
		return Snapshot{}, err
	}
	raw, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return Snapshot{}, err
	}
	if err := oscarRt.AtomicWriteFile(c.StatusPath(), append(raw, '\n'), 0o644); err != nil {
		return Snapshot{}, err
	}
	return snap, nil
}

// ReadStatus safely reads ./host-health/status.json (O_NOFOLLOW, 128 KiB cap).
func (c *Collector) ReadStatus() (Snapshot, bool) {
	raw, err := oscarRt.ReadRegularFileBounded(c.StatusPath(), maxStatusReadBytes)
	if err != nil {
		return Snapshot{}, false
	}
	var snap Snapshot
	if err := json.Unmarshal(raw, &snap); err != nil || snap.SchemaVersion != 1 {
		return Snapshot{}, false
	}
	return snap, true
}

// FormatHumanStatus renders the human-readable host health report matching
// oscar-host-health.sh:1482-1499 and oscar-host-health.ps1:940-959.
func FormatHumanStatus(snap Snapshot, statusFile string) string {
	var b strings.Builder
	b.WriteString("OSCAR Host Health Telemetry Snapshot\n")
	b.WriteString("====================================\n")
	fmt.Fprintf(&b, "Snapshot File:      %s\n", statusFile)
	fmt.Fprintf(&b, "Updated (UTC):      %s\n", fmtStr(snap.UpdatedAt))
	fmt.Fprintf(&b, "OS Family:          %s\n", fmtStrPtr(snap.OSFamily))
	fmt.Fprintf(&b, "SSD / NVMe Model:   %s\n", fmtStrPtr(snap.SSDModel))
	fmt.Fprintf(&b, "NVMe Wear / Spare:  %s used / %s spare\n", fmtFloatPtr(snap.NVMeWearPctUsed, "%"), fmtFloatPtr(snap.NVMeAvailableSparePct, "%"))
	fmt.Fprintf(&b, "NVMe Errors/Temp:   mediaErrors=%s, unsafeShutdowns=%s, maxTemp=%s, endurance=%s\n",
		fmtInt64Ptr(snap.NVMeMediaErrors), fmtInt64Ptr(snap.NVMeUnsafeShutdowns),
		fmtFloatPtr(snap.NVMeTempCMax, " C"), fmtFloatPtr(snap.NVMeProjectedEnduranceYrs, " yrs"))
	fmt.Fprintf(&b, "Backup Status:      enabled=%v, verifiedAge=%s, usbWear=%s\n",
		snap.BackupEnabled, fmtFloatPtr(snap.HoursSinceVerifiedBackup, " h"), fmtFloatPtr(snap.USBBackupWearPctUsed, "%"))
	fmt.Fprintf(&b, "Disk Usage:         %s (%s / %s bytes)\n",
		fmtFloatPtr(snap.DiskUsedPct, "%"), fmtUint64Ptr(snap.DiskUsedBytes), fmtUint64Ptr(snap.DiskTotalBytes))
	fmt.Fprintf(&b, "CPU Thermal:        maxTemp=%s, throttleCount=%s\n",
		fmtFloatPtr(snap.CPUTempCMax, " C"), fmtInt64Ptr(snap.CPUThermalThrottleCount))
	fmt.Fprintf(&b, "Primary NIC:        speed=%s, rxTxErrors=%s, rxDropped=%s, carrierChanges=%s\n",
		fmtIntPtr(snap.NICLinkSpeedMbps, " Mbps"), fmtInt64Ptr(snap.NICRxTxErrors),
		fmtInt64Ptr(snap.NICRxDropped), fmtInt64Ptr(snap.NICCarrierChanges))
	fmt.Fprintf(&b, "NTP Sync:           synced=%v, offset=%s\n", snap.NTPSynced, fmtFloatPtr(snap.NTPOffsetMs, " ms"))
	fmt.Fprintf(&b, "Inode Usage:        %s (%s / %s inodes), maxFlatDirEntries=%s\n",
		fmtFloatPtr(snap.InodeUsedPct, "%"), fmtUint64Ptr(snap.InodeUsedCount),
		fmtUint64Ptr(snap.InodeTotalCount), fmtIntPtr(snap.MaxFlatDirEntries, ""))
	fmt.Fprintf(&b, "Backup Verify:      passed=%s, verifiedAt=%s, message=%s\n",
		fmtBoolPtr(snap.BackupVerifyPassed), fmtStrPtr(snap.BackupLastVerifiedAt), fmtStrPtr(snap.BackupVerifyMessage))
	if snap.USBBackupTimerWarning != nil && *snap.USBBackupTimerWarning != "" {
		fmt.Fprintf(&b, "WARNING (Backup):   %s\n", *snap.USBBackupTimerWarning)
	}
	fmt.Fprintf(&b, "Runtime / Watchdog: runtime=%s, hostWatchdogActive=%v\n", fmtStr(snap.ContainerRuntime), snap.HostWatchdogActive)
	if strings.HasPrefix(snap.ContainerRuntime, "windows-") {
		fmt.Fprintf(&b, "WSL VHDX:           bytes=%s, sparse=%s, ext4Used=%s, slack=%s\n",
			fmtUint64Ptr(snap.WSLVhdxBytes), fmtBoolPtr(snap.WSLVhdxSparse),
			fmtUint64Ptr(snap.WSLVhdxExt4UsedBytes), fmtUint64Ptr(snap.WSLVhdxSlackBytes))
		fmt.Fprintf(&b, "WSL / Backend Mem:  vmmemWslBytes=%s, dockerBackendRssBytes=%s\n",
			fmtUint64Ptr(snap.VmmemWSLBytes), fmtUint64Ptr(snap.DockerBackendRSSBytes))
	}
	return b.String()
}

func fmtStr(s string) string {
	if s == "" {
		return "n/a"
	}
	return s
}

func fmtStrPtr(p *string) string {
	if p == nil || *p == "" {
		return "n/a"
	}
	return *p
}

func fmtFloatPtr(p *float64, suffix string) string {
	if p == nil {
		return "n/a"
	}
	return fmt.Sprintf("%g%s", *p, suffix)
}

func fmtIntPtr(p *int, suffix string) string {
	if p == nil {
		return "n/a"
	}
	return fmt.Sprintf("%d%s", *p, suffix)
}

func fmtInt64Ptr(p *int64) string {
	if p == nil {
		return "n/a"
	}
	return fmt.Sprintf("%d", *p)
}

func fmtUint64Ptr(p *uint64) string {
	if p == nil {
		return "n/a"
	}
	return fmt.Sprintf("%d", *p)
}

func fmtBoolPtr(p *bool) string {
	if p == nil {
		return "n/a"
	}
	if *p {
		return "true"
	}
	return "false"
}
