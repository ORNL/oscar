// Package hosthealth collects read-only host hardware, NVMe/SSD SMART wear,
// disk/inode capacity, thermal, NIC, NTP, WSL VHDX non-sparse health, and OS
// patch readiness metrics and publishes them atomically to ./host-health/status.json
// (mode 0644) for OSCAR's predictive subsystem health engine.
package hosthealth

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

// Snapshot matches OSCAR's exact schemaVersion 1 contract at ./host-health/status.json.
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
	HostOSDockerHeld                  *bool    `json:"hostOsDockerHeld"`
	HostOSTpm2LuksActive              *bool    `json:"hostOsTpm2LuksActive"`
}

// Collector gathers and publishes host health snapshots for a release directory.
type Collector struct {
	ReleaseDir string
}

// NewCollector returns a Collector for releaseDir.
func NewCollector(releaseDir string) *Collector {
	return &Collector{ReleaseDir: releaseDir}
}

func (c *Collector) statusPath() string {
	return filepath.Join(c.ReleaseDir, "host-health", "status.json")
}

// CollectAndPublish collects fresh host telemetry and atomically writes ./host-health/status.json (0644).
func (c *Collector) CollectAndPublish(ctx context.Context) (Snapshot, error) {
	arch := runtime.GOARCH
	cores := runtime.NumCPU()
	snap := Snapshot{
		SchemaVersion:    1,
		UpdatedAt:        time.Now().UTC().Format(time.RFC3339),
		HostArchitecture: &arch,
		HostCPUCores:     &cores,
	}

	if ef, err := oscarRt.LoadEnvFile(filepath.Join(c.ReleaseDir, ".env")); err == nil {
		bMode := ef.Get("OSCAR_BACKUP_MODE", "disabled")
		snap.BackupEnabled = bMode != "" && bMode != "disabled"
		if bMode != "" {
			snap.USBBackupMode = &bMode
		}
	}

	populatePlatformHealth(ctx, c.ReleaseDir, &snap)

	raw, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return Snapshot{}, err
	}
	if err := oscarRt.AtomicWriteFile(c.statusPath(), append(raw, '\n'), 0o644); err != nil {
		return Snapshot{}, err
	}
	return snap, nil
}

// ReadStatus reads ./host-health/status.json if present.
func (c *Collector) ReadStatus() (Snapshot, bool) {
	raw, err := os.ReadFile(c.statusPath())
	if err != nil {
		return Snapshot{}, false
	}
	var snap Snapshot
	if err := json.Unmarshal(raw, &snap); err != nil || snap.SchemaVersion != 1 {
		return Snapshot{}, false
	}
	return snap, true
}
