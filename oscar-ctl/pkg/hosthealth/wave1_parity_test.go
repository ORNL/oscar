package hosthealth

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestNVMeSmartAndSmartctlParsers(t *testing.T) {
	nvmeSmart := []byte(`{"percent_used": 4, "avail_spare": 100, "media_errors": 0, "unsafe_shutdowns": 2, "temperature": 312, "temperature_sensor_1": 310, "power_on_hours": 4562}`)
	nvmeCtrl := []byte(`{"mn": "Samsung   PM9A3   "}`)
	got, ok := ParseNVMeSmartJSON(nvmeSmart, nvmeCtrl)
	if !ok {
		t.Fatal("ParseNVMeSmartJSON returned ok=false")
	}
	if got.Model != "Samsung PM9A3" ||
		got.WearPct == nil || *got.WearPct != 4.0 ||
		got.SparePct == nil || *got.SparePct != 100.0 ||
		got.MediaErrors == nil || *got.MediaErrors != 0 ||
		got.UnsafeShutdowns == nil || *got.UnsafeShutdowns != 2 ||
		got.TempCMax == nil || *got.TempCMax != 38.9 ||
		got.ProjectedEnduranceYrs == nil || *got.ProjectedEnduranceYrs != 12.5 {
		t.Fatalf("unexpected NVMe parsed metrics: %+v", got)
	}

	sataJSON := []byte(`{
  "model_name": "Crucial MX500",
  "temperature": {"current": 34},
  "power_on_time": {"hours": 8760},
  "ata_smart_attributes": {
    "table": [
      {"id": 202, "name": "Percent_Lifetime_Remain", "value": 92, "raw": {"value": 8}},
      {"id": 187, "name": "Reported_Uncorrect", "value": 100, "raw": {"value": 1}},
      {"id": 192, "name": "Power-Off_Retract_Count", "value": 100, "raw": {"value": 5}}
    ]
  }
}`)
	sata, ok := ParseSmartctlJSON(sataJSON)
	if !ok {
		t.Fatal("ParseSmartctlJSON returned ok=false")
	}
	if sata.Model != "Crucial MX500" ||
		sata.WearPct == nil || *sata.WearPct != 8.0 ||
		sata.MediaErrors == nil || *sata.MediaErrors != 1 ||
		sata.UnsafeShutdowns == nil || *sata.UnsafeShutdowns != 5 ||
		sata.TempCMax == nil || *sata.TempCMax != 34.0 ||
		sata.ProjectedEnduranceYrs == nil || *sata.ProjectedEnduranceYrs != 11.5 {
		t.Fatalf("unexpected SATA smartctl metrics: %+v", sata)
	}
}

func TestNTPParsersAllDrivers(t *testing.T) {
	chronyOut := "Reference ID    : C0A80001 (ntp.example.org)\nStratum         : 2\nSystem time     : 0.001200000 seconds fast of NTP time\nLast offset     : +0.001200000 seconds\nLeap status     : Normal\n"
	synced, off, ok := ParseChronycTracking(chronyOut)
	if !ok || !synced || off == nil || *off != 1.2 {
		t.Fatalf("chronyc parse failed: synced=%v off=%v ok=%v", synced, off, ok)
	}

	synced, off, ok = ParseTimedatectl("yes\n", "{ Leap=0, Offset=+2.500ms }\n")
	if !ok || !synced || off == nil || *off != 2.5 {
		t.Fatalf("timedatectl parse failed: synced=%v off=%v ok=%v", synced, off, ok)
	}

	synced, off, ok = ParseNtpqRv("associd=0 status=0615 leap_none, sync_ntp, leap=00, offset=-3.456, freq=1.2\n")
	if !ok || !synced || off == nil || *off != 3.46 {
		t.Fatalf("ntpq parse failed: synced=%v off=%v ok=%v", synced, off, ok)
	}

	w32Out := "Leap Indicator: 0(no warning)\nStratum: 3 (secondary reference - syncd by (S)NTP)\nPhase Offset: -0.0045123s\nSource: time.nist.gov\n"
	wSynced, wOff := ParseW32tmStatus(w32Out)
	if !wSynced || wOff == nil || *wOff != 4.51 {
		t.Fatalf("w32tm parse failed: synced=%v off=%v", wSynced, wOff)
	}
	wSyncedLocal, _ := ParseW32tmStatus("Stratum: 1\nSource: Local CMOS Clock\n")
	if wSyncedLocal {
		t.Fatal("Local CMOS Clock must not report ntpSynced=true")
	}
}

func TestOSPatchJSONAndWireSchemaKeySets(t *testing.T) {
	patchRaw := []byte(`{
  "boot": {"freeBytes": 734003200, "usedPct": 31.4},
  "rebootRequired": true,
  "pendingSecurityCount": 3,
  "pendingTotalCount": 12,
  "pendingDockerCount": 1,
  "lastPatchedAt": "2026-12-10T04:00:00Z",
  "aptCacheAgeDays": 4,
  "ltsEolDate": "2029-05-31",
  "dockerPackagesHeld": true,
  "tpm2Luks": {"tpm2Active": true}
}`)
	linuxSnap := Snapshot{SchemaVersion: 1, UpdatedAt: "2026-12-21T22:00:00Z", ContainerRuntime: "linux-dockerd"}
	if !ParseOSPatchJSON(patchRaw, &linuxSnap) {
		t.Fatal("ParseOSPatchJSON failed")
	}
	if linuxSnap.HostBootFreeBytes == nil || *linuxSnap.HostBootFreeBytes != 734003200 ||
		linuxSnap.HostOSPendingSecurityUpdates == nil || *linuxSnap.HostOSPendingSecurityUpdates != 3 ||
		linuxSnap.HostOSTpm2LuksActive == nil || !*linuxSnap.HostOSTpm2LuksActive {
		t.Fatalf("unexpected parsed OS patch fields: %+v", linuxSnap)
	}

	rawLinux, err := json.Marshal(linuxSnap)
	if err != nil {
		t.Fatal(err)
	}
	var linuxMap map[string]any
	if err := json.Unmarshal(rawLinux, &linuxMap); err != nil {
		t.Fatal(err)
	}
	if len(linuxMap) != 60 {
		t.Fatalf("expected exact 60 Linux JSON keys, got %d", len(linuxMap))
	}
	for _, winOnly := range []string{"wslVhdxExt4UsedBytes", "wslVhdxSlackBytes", "wslGuestRebootRequired", "wslGuestPendingSecurityUpdates", "wslGuestLastPatchedAt"} {
		if _, exists := linuxMap[winOnly]; exists {
			t.Fatalf("Linux snapshot must not emit Windows-only key %q", winOnly)
		}
	}

	winSnap := Snapshot{SchemaVersion: 1, UpdatedAt: "2026-12-21T22:00:00Z", ContainerRuntime: "windows-wsl-native"}
	rawWin, err := json.Marshal(winSnap)
	if err != nil {
		t.Fatal(err)
	}
	var winMap map[string]any
	if err := json.Unmarshal(rawWin, &winMap); err != nil {
		t.Fatal(err)
	}
	if len(winMap) != 50 {
		t.Fatalf("expected exact 50 Windows JSON keys, got %d", len(winMap))
	}
	for _, winKey := range []string{"wslVhdxExt4UsedBytes", "wslVhdxSlackBytes", "wslGuestRebootRequired", "wslGuestPendingSecurityUpdates", "wslGuestLastPatchedAt"} {
		if _, exists := winMap[winKey]; !exists {
			t.Fatalf("Windows snapshot missing required key %q", winKey)
		}
	}
}

func TestBackupMetadataWindowsJSONFormat(t *testing.T) {
	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "rel")
	usbMount := filepath.Join(tmp, "usb")
	snapDir := filepath.Join(usbMount, "OSCAR-Backup", "snapshots", "snap-20261221T200000Z")
	_ = os.MkdirAll(relDir, 0o755)
	_ = os.MkdirAll(snapDir, 0o755)

	now := time.Date(2026, 12, 21, 22, 0, 0, 0, time.UTC)
	ts := now.Add(-30 * time.Minute).Format(time.RFC3339)
	_ = os.WriteFile(filepath.Join(usbMount, "OSCAR-Backup", "LATEST"), []byte("snapshot_id=snap-20261221T200000Z\n"), 0o600)
	_ = os.WriteFile(filepath.Join(snapDir, "epoch.json"), []byte(`{"createdAt":"`+ts+`"}`), 0o600)
	_ = os.WriteFile(filepath.Join(usbMount, "OSCAR-Backup", "last-verify.json"), []byte(`{"verifiedAt":"`+ts+`","passed":false,"message":"HMAC mismatch"}`), 0o600)

	winCfgPath := filepath.Join(tmp, "usb-backup.json")
	cfgJSON, _ := json.Marshal(map[string]any{
		"mode":        "continual",
		"targetPath":  usbMount,
		"volumeLabel": "OSCAR_BACKUP",
		"diskNumber":  2,
	})
	_ = os.WriteFile(winCfgPath, cfgJSON, 0o600)

	var snap Snapshot
	info := CollectBackupMetadata(relDir, winCfgPath, now, &snap)
	if !snap.BackupEnabled || info.USBMode != "continual" || snap.USBBackupMode == nil || *snap.USBBackupMode != "continual" {
		t.Fatalf("unexpected backup mode: %+v info=%+v", snap, info)
	}
	if snap.USBBackupTargetLabel == nil || *snap.USBBackupTargetLabel != "OSCAR_BACKUP" {
		t.Fatalf("unexpected label: %v", snap.USBBackupTargetLabel)
	}
	if snap.HoursSinceVerifiedBackup == nil || *snap.HoursSinceVerifiedBackup != 0.5 {
		t.Fatalf("expected 0.5 hours since backup, got %v", snap.HoursSinceVerifiedBackup)
	}
	if snap.BackupVerifyPassed == nil || *snap.BackupVerifyPassed != false || snap.BackupVerifyMessage == nil || *snap.BackupVerifyMessage != "HMAC mismatch" {
		t.Fatalf("unexpected verify receipt: passed=%v msg=%v", snap.BackupVerifyPassed, snap.BackupVerifyMessage)
	}
}
