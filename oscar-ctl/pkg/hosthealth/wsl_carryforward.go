package hosthealth

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const maxWSLCarryForwardMinutes = 60.0

type wslLiveSampleStamp struct {
	LiveProbeAt string `json:"liveProbeAt"`
}

// resolveWSLLiveSampleStampPath returns the out-of-band WSL live-probe stamp
// path and whether it is the default shared %ProgramData%\OSCAR location.
func resolveWSLLiveSampleStampPath(overrideEnv, programDataEnv string) (string, bool) {
	if trimmed := strings.TrimSpace(overrideEnv); trimmed != "" {
		return filepath.Clean(trimmed), false
	}
	progData := strings.TrimSpace(programDataEnv)
	if progData == "" {
		progData = `C:\ProgramData`
	}
	return filepath.Join(progData, "OSCAR", "host-health-wsl-sample.json"), true
}

// shouldRecordLiveWSLSampleStamp gates live-probe stamp updates strictly on a
// genuine positive ext4 utilization reading so a partial wsl.exe failure
// returning a non-nil struct with nil/zero Ext4UsedBytes can never refresh the
// carry-forward window indefinitely.
func shouldRecordLiveWSLSampleStamp(ext4UsedBytes *uint64) bool {
	return ext4UsedBytes != nil && *ext4UsedBytes > 0
}

// recordLiveWSLSampleStamp persists the UTC timestamp of the last successful live
// WSL 2 guest probe in an out-of-band file (outside releaseDir/host-health so the
// 50-key Windows status.json wire schema and verify-bundle allowlist stay unchanged).
func recordLiveWSLSampleStamp(stampPath string, now time.Time) error {
	return recordLiveWSLSampleStampWithPolicy(stampPath, false, now)
}

func recordLiveWSLSampleStampWithPolicy(stampPath string, isDefault bool, now time.Time) error {
	if strings.TrimSpace(stampPath) == "" {
		return nil
	}
	dir := filepath.Dir(stampPath)
	if err := oscarRt.CheckPathIsSafeDir(dir); err != nil {
		return fmt.Errorf("unsafe wsl sample stamp directory %s: %w", dir, err)
	}
	trusted, err := ensureTrustedWSLStampDir(dir, isDefault, true)
	if err != nil {
		return err
	}
	if !trusted {
		return nil
	}
	if err := oscarRt.CheckPathIsSafeFile(stampPath); err != nil {
		return fmt.Errorf("unsafe wsl sample stamp file %s: %w", stampPath, err)
	}
	payload, err := json.Marshal(wslLiveSampleStamp{LiveProbeAt: now.UTC().Format(time.RFC3339)})
	if err != nil {
		return err
	}
	payload = append(payload, '\n')
	return oscarRt.AtomicWriteFile(stampPath, payload, 0o600)
}

// carryForwardRecentWSLMetrics preserves WSL-derived guest metrics across brief
// transient wsl.exe timeouts, bounded strictly to <= 60 minutes from the last
// genuine live WSL probe (stampPath) rather than prev.UpdatedAt, so a sustained
// WSL outage cannot cascade stale values indefinitely.
func carryForwardRecentWSLMetrics(statusPath, stampPath string, now time.Time, snap *Snapshot) {
	carryForwardRecentWSLMetricsWithPolicy(statusPath, stampPath, false, now, snap)
}

func carryForwardRecentWSLMetricsWithPolicy(statusPath, stampPath string, isDefault bool, now time.Time, snap *Snapshot) {
	if snap == nil || snap.WSLVhdxExt4UsedBytes != nil {
		return
	}
	if strings.TrimSpace(stampPath) == "" {
		return
	}
	dir := filepath.Dir(stampPath)
	if oscarRt.CheckPathIsSafeDir(dir) != nil {
		return
	}
	trusted, err := ensureTrustedWSLStampDir(dir, isDefault, false)
	if err != nil || !trusted {
		return
	}
	if oscarRt.CheckPathIsSafeFile(stampPath) != nil {
		return
	}
	stampRaw, err := oscarRt.ReadRegularFileBounded(stampPath, 4096)
	if err != nil {
		return
	}
	var stamp wslLiveSampleStamp
	if json.Unmarshal(stampRaw, &stamp) != nil || stamp.LiveProbeAt == "" {
		return
	}
	liveTime, err := time.Parse(time.RFC3339, stamp.LiveProbeAt)
	if err != nil {
		return
	}
	ageMin := now.UTC().Sub(liveTime.UTC()).Minutes()
	if ageMin < -5 || ageMin > maxWSLCarryForwardMinutes {
		return
	}

	raw, err := oscarRt.ReadRegularFileBounded(statusPath, maxStatusReadBytes)
	if err != nil {
		return
	}
	var prev Snapshot
	if json.Unmarshal(raw, &prev) != nil {
		return
	}
	if prev.WSLVhdxExt4UsedBytes != nil && *prev.WSLVhdxExt4UsedBytes > 0 {
		v := *prev.WSLVhdxExt4UsedBytes
		snap.WSLVhdxExt4UsedBytes = &v
		if snap.WSLVhdxBytes != nil {
			var slack uint64
			if *snap.WSLVhdxBytes > v {
				slack = *snap.WSLVhdxBytes - v
			}
			snap.WSLVhdxSlackBytes = &slack
		}
	}
	if snap.InodeUsedPct == nil && prev.InodeUsedPct != nil {
		v := *prev.InodeUsedPct
		snap.InodeUsedPct = &v
	}
	if snap.InodeUsedCount == nil && prev.InodeUsedCount != nil {
		v := *prev.InodeUsedCount
		snap.InodeUsedCount = &v
	}
	if snap.InodeTotalCount == nil && prev.InodeTotalCount != nil {
		v := *prev.InodeTotalCount
		snap.InodeTotalCount = &v
	}
	if snap.WSLGuestRebootRequired == nil && prev.WSLGuestRebootRequired != nil {
		v := *prev.WSLGuestRebootRequired
		snap.WSLGuestRebootRequired = &v
	}
	if snap.WSLGuestPendingSecurityUpdates == nil && prev.WSLGuestPendingSecurityUpdates != nil {
		v := *prev.WSLGuestPendingSecurityUpdates
		snap.WSLGuestPendingSecurityUpdates = &v
	}
	if snap.WSLGuestLastPatchedAt == nil && prev.WSLGuestLastPatchedAt != nil {
		v := *prev.WSLGuestLastPatchedAt
		snap.WSLGuestLastPatchedAt = &v
	}
}
