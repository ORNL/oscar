package hosthealth

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestCarryForwardRecentWSLMetricsRespectsLiveProbeAgeAndGuestFields(t *testing.T) {
	dir := t.TempDir()
	statusPath := filepath.Join(dir, "status.json")
	stampPath := filepath.Join(dir, "host-health-wsl-sample.json")

	liveAt := time.Date(2026, 12, 31, 10, 0, 0, 0, time.UTC)
	ext4Used := uint64(32 << 30)
	vhdxSize := uint64(50 << 30)
	inodePct := 17.5
	inodeUsed := uint64(5500000)
	inodeTotal := uint64(32000000)
	rebootReq := false
	secUpdates := 0
	lastPatched := "2026-12-30T08:00:00Z"

	prev := Snapshot{
		UpdatedAt:                      liveAt.Format(time.RFC3339),
		ContainerRuntime:               "windows-wsl-native",
		WSLVhdxExt4UsedBytes:           &ext4Used,
		InodeUsedPct:                   &inodePct,
		InodeUsedCount:                 &inodeUsed,
		InodeTotalCount:                &inodeTotal,
		WSLGuestRebootRequired:         &rebootReq,
		WSLGuestPendingSecurityUpdates: &secUpdates,
		WSLGuestLastPatchedAt:          &lastPatched,
	}
	raw, err := json.Marshal(prev)
	if err != nil {
		t.Fatalf("marshal prev: %v", err)
	}
	if err := os.WriteFile(statusPath, raw, 0o644); err != nil {
		t.Fatalf("write prev: %v", err)
	}
	if err := recordLiveWSLSampleStamp(stampPath, liveAt); err != nil {
		t.Fatalf("recordLiveWSLSampleStamp: %v", err)
	}

	// 1. Within 60 min of live probe: carry forward ext4, inode, slack, AND wslGuest* fields symmetrically.
	tWithin := liveAt.Add(35 * time.Minute)
	snapWithin := &Snapshot{UpdatedAt: tWithin.Format(time.RFC3339), WSLVhdxBytes: &vhdxSize}
	carryForwardRecentWSLMetrics(statusPath, stampPath, tWithin, snapWithin)
	if snapWithin.WSLVhdxExt4UsedBytes == nil || *snapWithin.WSLVhdxExt4UsedBytes != ext4Used {
		t.Fatalf("expected ext4Used=%d carried forward, got %v", ext4Used, snapWithin.WSLVhdxExt4UsedBytes)
	}
	if snapWithin.WSLVhdxSlackBytes == nil || *snapWithin.WSLVhdxSlackBytes != (vhdxSize-ext4Used) {
		t.Fatalf("expected slack=%d, got %v", vhdxSize-ext4Used, snapWithin.WSLVhdxSlackBytes)
	}
	if snapWithin.InodeUsedPct == nil || *snapWithin.InodeUsedPct != inodePct {
		t.Fatalf("expected inodeUsedPct=%v, got %v", inodePct, snapWithin.InodeUsedPct)
	}
	if snapWithin.WSLGuestRebootRequired == nil || *snapWithin.WSLGuestRebootRequired != false {
		t.Fatalf("expected wslGuestRebootRequired=false carried forward, got %v", snapWithin.WSLGuestRebootRequired)
	}
	if snapWithin.WSLGuestPendingSecurityUpdates == nil || *snapWithin.WSLGuestPendingSecurityUpdates != 0 {
		t.Fatalf("expected wslGuestPendingSecurityUpdates=0 carried forward, got %v", snapWithin.WSLGuestPendingSecurityUpdates)
	}
	if snapWithin.WSLGuestLastPatchedAt == nil || *snapWithin.WSLGuestLastPatchedAt != lastPatched {
		t.Fatalf("expected wslGuestLastPatchedAt=%q carried forward, got %v", lastPatched, snapWithin.WSLGuestLastPatchedAt)
	}

	// Simulate the 5-minute collector rewriting status.json with fresh UpdatedAt while WSL remains hung!
	rawCarried, err := json.Marshal(snapWithin)
	if err != nil {
		t.Fatalf("marshal carried: %v", err)
	}
	if err := os.WriteFile(statusPath, rawCarried, 0o644); err != nil {
		t.Fatalf("write carried: %v", err)
	}

	// 2. At +65 min after the last live probe (even though status.json UpdatedAt is only 30 min old!):
	//    MUST NOT cascade stale WSL metrics! All WSL-derived fields remain nil.
	tExpired := liveAt.Add(65 * time.Minute)
	snapExpired := &Snapshot{UpdatedAt: tExpired.Format(time.RFC3339), WSLVhdxBytes: &vhdxSize}
	carryForwardRecentWSLMetrics(statusPath, stampPath, tExpired, snapExpired)
	if snapExpired.WSLVhdxExt4UsedBytes != nil || snapExpired.InodeUsedPct != nil ||
		snapExpired.WSLGuestRebootRequired != nil || snapExpired.WSLGuestPendingSecurityUpdates != nil ||
		snapExpired.WSLGuestLastPatchedAt != nil {
		t.Fatalf("expected all WSL-derived fields nil after >60m without live probe, got %+v", snapExpired)
	}

	// 3. Missing stamp file must never carry forward blindly.
	snapNoStamp := &Snapshot{UpdatedAt: tWithin.Format(time.RFC3339), WSLVhdxBytes: &vhdxSize}
	carryForwardRecentWSLMetrics(statusPath, filepath.Join(dir, "missing.json"), tWithin, snapNoStamp)
	if snapNoStamp.WSLVhdxExt4UsedBytes != nil || snapNoStamp.InodeUsedPct != nil {
		t.Fatalf("expected nil WSL fields when stamp file is missing, got %+v", snapNoStamp)
	}
}

func TestWSLLiveSampleStampGateOverrideAndSymlinkRejection(t *testing.T) {
	// 1. Live stamp updates must require Ext4UsedBytes != nil && *Ext4UsedBytes > 0.
	var zero uint64 = 0
	var positive uint64 = 4096
	if shouldRecordLiveWSLSampleStamp(nil) {
		t.Fatal("nil Ext4UsedBytes must not refresh live WSL sample stamp")
	}
	if shouldRecordLiveWSLSampleStamp(&zero) {
		t.Fatal("zero Ext4UsedBytes must not refresh live WSL sample stamp")
	}
	if !shouldRecordLiveWSLSampleStamp(&positive) {
		t.Fatal("positive Ext4UsedBytes must allow live WSL sample stamp")
	}

	// 2. OSCAR_WSL_SAMPLE_STAMP_PATH override takes precedence and marks isDefault=false.
	overridePath, isDefault := resolveWSLLiveSampleStampPath(" /tmp/custom-stamp.json ", `C:\ProgramData`)
	if isDefault {
		t.Fatal("expected override path to report isDefault=false")
	}
	if overridePath != filepath.Clean("/tmp/custom-stamp.json") {
		t.Fatalf("unexpected override path %q", overridePath)
	}
	defPath, defFlag := resolveWSLLiveSampleStampPath("", `C:\ProgramData`)
	if !defFlag || filepath.Base(defPath) != "host-health-wsl-sample.json" {
		t.Fatalf("unexpected default stamp path (%q, default=%v)", defPath, defFlag)
	}

	// 3. Symlinked parent directory must be rejected BEFORE MkdirAll or writing.
	base := t.TempDir()
	realTarget := filepath.Join(base, "real-target")
	if err := os.MkdirAll(realTarget, 0o700); err != nil {
		t.Fatalf("mkdir realTarget: %v", err)
	}
	symlinkDir := filepath.Join(base, "symlink-dir")
	if err := os.Symlink(realTarget, symlinkDir); err != nil {
		t.Skipf("symlinks unavailable in test environment: %v", err)
	}
	err := recordLiveWSLSampleStamp(filepath.Join(symlinkDir, "nested", "host-health-wsl-sample.json"), time.Now().UTC())
	if err == nil {
		t.Fatal("expected symlinked parent directory to be rejected before MkdirAll")
	}
	if _, statErr := os.Stat(filepath.Join(realTarget, "nested")); !os.IsNotExist(statErr) {
		t.Fatalf("MkdirAll must not create directories through symlinked parent, statErr=%v", statErr)
	}
}
