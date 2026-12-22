//go:build linux

package hosthealth

import (
	"context"
	"encoding/json"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"testing"
	"time"
)

// TestShadowParityAgainstHostHealthSh executes BOTH dist/release/oscar-host-health.sh
// and Go hosthealth.Collector against the exact same mock fixture and asserts 100%
// key-for-key and value-for-value JSON parity (including timer-stall & pause marker).
func TestShadowParityAgainstHostHealthSh(t *testing.T) {
	repoRoot, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	hhScript := filepath.Join(repoRoot, "dist", "release", "oscar-host-health.sh")
	commonScript := filepath.Join(repoRoot, "dist", "release", "oscar-common.sh")
	if _, err := os.Stat(hhScript); err != nil {
		t.Skipf("oscar-host-health.sh not found at %s", hhScript)
	}

	work := t.TempDir()
	relBash := filepath.Join(work, "rel-bash")
	relGo := filepath.Join(work, "rel-go")
	etcDir := filepath.Join(work, "etc-oscar")
	sysThermal := filepath.Join(work, "sys-thermal")
	sysHwmon := filepath.Join(work, "sys-hwmon")
	sysCPU := filepath.Join(work, "sys-cpu")
	sysNet := filepath.Join(work, "sys-net")
	usbMount := filepath.Join(work, "usb-mount")
	stateDir := filepath.Join(work, "mock-state")
	sysconfDir := filepath.Join(work, "systemd-conf")
	wdDev := filepath.Join(work, "mock-watchdog")
	mockBin := filepath.Join(work, "mock-bin")
	osRel := filepath.Join(work, "os-release")
	timerMarker := filepath.Join(work, "run-oscar", "continual-backup-paused-by-maintenance")
	timerStateFile := filepath.Join(work, "mock-timer-state")

	for _, d := range []string{
		relBash, relGo, etcDir, sysconfDir, mockBin, filepath.Dir(timerMarker),
		filepath.Join(sysThermal, "thermal_zone0"),
		filepath.Join(sysThermal, "thermal_zone1"),
		sysHwmon,
		filepath.Join(sysCPU, "cpu0", "thermal_throttle"),
		filepath.Join(sysCPU, "cpu1", "thermal_throttle"),
		filepath.Join(sysNet, "eth0", "statistics"),
		filepath.Join(usbMount, "OSCAR-Backup", "snapshots", "snap-20261221T200000Z"),
		filepath.Join(stateDir, "files", "dailyfiles"),
		filepath.Join(stateDir, "files", "videos", "retained-media", "v2", "events"),
	} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}

	copyFile(t, hhScript, filepath.Join(relBash, "oscar-host-health.sh"), 0o755)
	copyFile(t, commonScript, filepath.Join(relBash, "oscar-common.sh"), 0o755)

	_ = os.WriteFile(wdDev, nil, 0o644)
	_ = os.WriteFile(filepath.Join(sysconfDir, "oscar-watchdog.conf"), []byte("[Manager]\nRuntimeWatchdogSec=30s\n"), 0o644)
	for i := 1; i <= 7; i++ {
		_ = os.WriteFile(filepath.Join(stateDir, "files", "dailyfiles", "lane-"+strconv.Itoa(i)+".csv"), nil, 0o644)
	}
	for i := 1; i <= 12; i++ {
		_ = os.WriteFile(filepath.Join(stateDir, "files", "videos", "retained-media", "v2", "events", "ev-"+strconv.Itoa(i)+".json"), nil, 0o644)
	}
	_ = os.WriteFile(osRel, []byte("NAME=\"Ubuntu\"\nVERSION_ID=\"24.04\"\nPRETTY_NAME=\"Ubuntu 24.04.2 LTS\"\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysThermal, "thermal_zone0", "temp"), []byte("52000\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysThermal, "thermal_zone1", "temp"), []byte("48500\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysCPU, "cpu0", "thermal_throttle", "core_throttle_count"), []byte("0\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysCPU, "cpu1", "thermal_throttle", "core_throttle_count"), []byte("2\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysCPU, "cpu0", "thermal_throttle", "package_throttle_count"), []byte("1\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysNet, "eth0", "operstate"), []byte("up\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysNet, "eth0", "speed"), []byte("1000\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysNet, "eth0", "statistics", "rx_errors"), []byte("1\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysNet, "eth0", "statistics", "tx_errors"), []byte("2\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysNet, "eth0", "statistics", "rx_dropped"), []byte("4\n"), 0o644)
	_ = os.WriteFile(filepath.Join(sysNet, "eth0", "carrier_changes"), []byte("3\n"), 0o644)

	recentISO := time.Now().UTC().Add(-24 * time.Minute).Format(time.RFC3339)
	_ = os.WriteFile(filepath.Join(etcDir, "usb-backup.env"), []byte("USB_BACKUP_MODE=continual\nUSB_BACKUP_MOUNT="+usbMount+"\nUSB_BACKUP_FS_UUID=1111-2222\n"), 0o600)
	_ = os.WriteFile(filepath.Join(usbMount, "OSCAR-Backup", "LATEST"), []byte("snapshot_id=snap-20261221T200000Z\n"), 0o644)
	_ = os.WriteFile(filepath.Join(usbMount, "OSCAR-Backup", "snapshots", "snap-20261221T200000Z", "epoch.json"), []byte(`{"snapshotId":"snap-20261221T200000Z","createdAt":"`+recentISO+`"}`), 0o644)
	_ = os.WriteFile(filepath.Join(usbMount, "OSCAR-Backup", "last-verify.json"), []byte(`{"schemaVersion":1,"verifiedAt":"`+recentISO+`","passed":true,"snapshotId":"snap-20261221T200000Z","message":"Snapshot snap-20261221T200000Z verified"}`), 0o644)

	_ = os.WriteFile(filepath.Join(mockBin, "nvme"), []byte(`#!/usr/bin/env bash
case "${1:-}" in
  smart-log)
    if [[ ${2:-} == /dev/mock-usb0 ]]; then
      echo '{"percent_used": 1, "avail_spare": 100, "media_errors": 0, "unsafe_shutdowns": 0, "temperature": 308, "power_on_hours": 1000}'
    else
      echo '{"percent_used": 4, "avail_spare": 100, "media_errors": 0, "unsafe_shutdowns": 2, "temperature": 312, "temperature_sensor_1": 310, "power_on_hours": 4562}'
    fi ;;
  id-ctrl) echo '{"mn": "Samsung PM9A3     "}' ;;
esac
`), 0o755)
	_ = os.WriteFile(filepath.Join(mockBin, "chronyc"), []byte(`#!/usr/bin/env bash
cat <<'OUT'
Reference ID    : C0A80001 (ntp.example.org)
Stratum         : 2
System time     : 0.001200000 seconds fast of NTP time
Last offset     : +0.001200000 seconds
Leap status     : Normal
OUT
`), 0o755)
	_ = os.WriteFile(filepath.Join(mockBin, "systemctl"), []byte(`#!/usr/bin/env bash
state_file="`+timerStateFile+`"
enabled=$(awk -F= '$1=="enabled"{print $2}' "$state_file" 2>/dev/null || echo 0)
active=$(awk -F= '$1=="active"{print $2}' "$state_file" 2>/dev/null || echo 0)
args="$*"
if [[ $args == *"is-enabled"* && $args == *"oscar-continual-backup.timer"* ]]; then [[ $enabled == 1 ]] && exit 0 || exit 1; fi
if [[ $args == *"is-active"* && $args == *"oscar-continual-backup.timer"* ]]; then [[ $active == 1 ]] && exit 0 || exit 3; fi
exit 0
`), 0o755)

	_ = os.WriteFile(timerStateFile, []byte("enabled=1\nactive=0\n"), 0o644)

	envOverrides := map[string]string{
		"PATH":                                mockBin + ":" + os.Getenv("PATH"),
		"OSCAR_MAINTENANCE_PAUSE_MARKER":      timerMarker,
		"OSCAR_STORAGE_LOCK_DIR":              filepath.Join(work, "empty-locks"),
		"OSCAR_HOST_HEALTH_SKIP_SYSTEMD":      "0",
		"OSCAR_HOST_HEALTH_ALLOW_NONROOT":     "1",
		"OSCAR_HOST_HEALTH_SYSFS_THERMAL":     sysThermal,
		"OSCAR_HOST_HEALTH_SYSFS_HWMON":       sysHwmon,
		"OSCAR_HOST_HEALTH_SYSFS_CPU":         sysCPU,
		"OSCAR_HOST_HEALTH_SYSFS_NET":         sysNet,
		"OSCAR_HOST_HEALTH_NIC":               "eth0",
		"OSCAR_HOST_HEALTH_OS_RELEASE":        osRel,
		"OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG": filepath.Join(etcDir, "usb-backup.env"),
		"OSCAR_HOST_HEALTH_DISK_PATH":         work,
		"OSCAR_HOST_HEALTH_INODE_PATHS":       work,
		"OSCAR_HOST_HEALTH_STATE_DIR":         stateDir,
		"OSCAR_HOST_HEALTH_WATCHDOG_DEV":      wdDev,
		"OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR":  sysconfDir,
		"OSCAR_HOST_HEALTH_NVME_DEVICE":       "/dev/mock-nvme0n1",
		"OSCAR_HOST_HEALTH_USB_DEVICE":        "/dev/mock-usb0",
	}
	for k, v := range envOverrides {
		t.Setenv(k, v)
	}

	cmd := exec.Command("bash", filepath.Join(relBash, "oscar-host-health.sh"), "snapshot", "--quiet")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("oscar-host-health.sh failed: %v\n%s", err, string(out))
	}
	bashRaw, err := os.ReadFile(filepath.Join(relBash, "host-health", "status.json"))
	if err != nil {
		t.Fatal(err)
	}

	col := NewCollector(relGo)
	if _, err := col.CollectAndPublish(context.Background()); err != nil {
		t.Fatalf("Go CollectAndPublish failed: %v", err)
	}
	goRaw, err := os.ReadFile(filepath.Join(relGo, "host-health", "status.json"))
	if err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(filepath.Join(relGo, "host-health", "status.json"))
	if err != nil || fi.Mode().Perm() != 0o644 {
		t.Fatalf("expected 0644 on Go status.json, got %v err=%v", fi.Mode().Perm(), err)
	}

	var bashMap, goMap map[string]any
	if err := json.Unmarshal(bashRaw, &bashMap); err != nil {
		t.Fatalf("unmarshal bash json: %v", err)
	}
	if err := json.Unmarshal(goRaw, &goMap); err != nil {
		t.Fatalf("unmarshal go json: %v", err)
	}

	if len(bashMap) != len(goMap) {
		t.Fatalf("key count mismatch: bash=%d go=%d", len(bashMap), len(goMap))
	}
	for k := range bashMap {
		if _, ok := goMap[k]; !ok {
			t.Fatalf("Go snapshot missing key %q emitted by oscar-host-health.sh", k)
		}
	}

	exactFields := []string{
		"schemaVersion", "osFamily", "ssdModel",
		"nvmeWearPctUsed", "nvmeAvailableSparePct", "nvmeMediaErrors",
		"nvmeUnsafeShutdowns", "nvmeTempCMax", "nvmeProjectedEnduranceYrs",
		"usbBackupWearPctUsed", "backupEnabled",
		"cpuTempCMax", "cpuThermalThrottleCount",
		"nicLinkSpeedMbps", "nicRxTxErrors", "nicRxDropped", "nicCarrierChanges",
		"ntpOffsetMs", "ntpSynced",
		"maxFlatDirEntries",
		"backupLastVerifiedAt", "backupVerifyPassed", "backupVerifyMessage",
		"containerRuntime", "wslVhdxBytes", "wslVhdxSparse",
		"dockerBackendRssBytes", "vmmemWslBytes", "hostWatchdogActive",
		"hostOsPrettyName", "hostArchitecture", "hostCpuModel", "hostCpuCores",
		"hostMemoryTotalBytes", "hostShmBytes",
		"usbBackupMode", "usbBackupTargetLabel",
		"usbBackupTimerEnabled", "usbBackupTimerActive",
		"usbBackupTimerPausedByMaintenance", "usbBackupTimerWarning",
		"diskTotalBytes", "inodeTotalCount",
	}
	for _, f := range exactFields {
		bv, gv := bashMap[f], goMap[f]
		if !jsonEqual(bv, gv) {
			t.Errorf("shadow parity mismatch on %q:\n  bash: %#v\n  go:   %#v", f, bv, gv)
		}
	}

	if bh, ok1 := bashMap["hoursSinceVerifiedBackup"].(float64); ok1 {
		gh, ok2 := goMap["hoursSinceVerifiedBackup"].(float64)
		if !ok2 || math.Abs(bh-gh) > 0.05 {
			t.Errorf("hoursSinceVerifiedBackup drift: bash=%v go=%v", bh, gh)
		}
	}

	// Active live-PID maintenance pause marker suppresses warning
	selfPID := os.Getpid()
	st, ok := readProcStarttimeLinux(selfPID)
	if !ok {
		t.Fatal("failed reading self /proc/<pid>/stat starttime")
	}
	_ = os.WriteFile(timerMarker, []byte("pid="+strconv.Itoa(selfPID)+"\nstarttime="+st+"\nreason=test\n"), 0o600)
	snapPaused, err := col.CollectAndPublish(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if snapPaused.USBBackupTimerPausedByMaintenance == nil || !*snapPaused.USBBackupTimerPausedByMaintenance || snapPaused.USBBackupTimerWarning != nil {
		t.Fatalf("expected live-PID maintenance marker to suppress timer warning: %+v", snapPaused)
	}

	// Mismatched starttime resurfaces warning
	_ = os.WriteFile(timerMarker, []byte("pid="+strconv.Itoa(selfPID)+"\nstarttime=1\nreason=stale\n"), 0o600)
	snapStale, err := col.CollectAndPublish(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if snapStale.USBBackupTimerPausedByMaintenance == nil || *snapStale.USBBackupTimerPausedByMaintenance || snapStale.USBBackupTimerWarning == nil {
		t.Fatalf("expected mismatched starttime marker to resurface timer warning: %+v", snapStale)
	}

	// Symlink refusal (status.json & host-health dir) leaves sentinel untouched
	sentinel := filepath.Join(work, "sentinel.txt")
	_ = os.WriteFile(sentinel, []byte("UNTOUCHED\n"), 0o600)
	_ = os.Remove(filepath.Join(relGo, "host-health", "status.json"))
	_ = os.Symlink(sentinel, filepath.Join(relGo, "host-health", "status.json"))
	if _, err := col.CollectAndPublish(context.Background()); err == nil {
		t.Fatal("expected Go collector to refuse symlinked status.json")
	}
	if got, _ := os.ReadFile(sentinel); string(got) != "UNTOUCHED\n" {
		t.Fatalf("sentinel modified through symlinked status.json: %q", string(got))
	}
	_ = os.RemoveAll(filepath.Join(relGo, "host-health"))
	outside := filepath.Join(work, "outside-hh")
	_ = os.MkdirAll(outside, 0o755)
	_ = os.Symlink(outside, filepath.Join(relGo, "host-health"))
	if _, err := col.CollectAndPublish(context.Background()); err == nil {
		t.Fatal("expected Go collector to refuse symlinked host-health directory")
	}
	if _, err := os.Stat(filepath.Join(outside, "status.json")); err == nil {
		t.Fatal("wrote status.json through symlinked host-health directory")
	}
}

func jsonEqual(a, b any) bool {
	ab, _ := json.Marshal(a)
	bb, _ := json.Marshal(b)
	return string(ab) == string(bb)
}

func copyFile(t *testing.T, src, dst string, perm os.FileMode) {
	t.Helper()
	raw, err := os.ReadFile(src)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(dst, raw, perm); err != nil {
		t.Fatal(err)
	}
}
