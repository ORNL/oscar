package hosthealth

import (
	"encoding/json"
	"os"
	"path/filepath"
	"time"

	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
)

const maxWSLCarryForwardMinutes = 60.0

type wslLiveSampleStamp struct {
	LiveProbeAt string `json:"liveProbeAt"`
}

// recordLiveWSLSampleStamp persists the UTC timestamp of the last successful live
// WSL 2 guest probe in an out-of-band file (outside releaseDir/host-health so the
// 50-key Windows status.json wire schema and verify-bundle allowlist stay unchanged).
func recordLiveWSLSampleStamp(stampPath string, now time.Time) error {
	if stampPath == "" {
		return nil
	}
	payload, err := json.Marshal(wslLiveSampleStamp{LiveProbeAt: now.UTC().Format(time.RFC3339)})
	if err != nil {
		return err
	}
	payload = append(payload, '\n')
	if err := os.MkdirAll(filepath.Dir(stampPath), 0o755); err != nil {
		return err
	}
	return oscarRt.AtomicWriteFile(stampPath, payload, 0o644)
}

// carryForwardRecentWSLMetrics preserves WSL-derived guest metrics across brief
// transient wsl.exe timeouts, bounded strictly to <= 60 minutes from the last
// genuine live WSL probe (stampPath) rather than prev.UpdatedAt, so a sustained
// WSL outage cannot cascade stale values indefinitely.
func carryForwardRecentWSLMetrics(statusPath, stampPath string, now time.Time, snap *Snapshot) {
	if snap == nil || snap.WSLVhdxExt4UsedBytes != nil {
		return
	}
	if stampPath == "" {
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
