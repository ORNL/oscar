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
	"strings"
	"testing"
	"time"
)

// TestLinuxHostHealthContractAndShimDelegation verifies Go hosthealth.Collector against a full
// mock Linux fixture (exact 59-key JSON schema, field values, 0644 permissions, live-PID pause
// suppression, stale starttime warning resurfacing, symlink refusal) and confirms the slim
// dist/release/oscar-host-health.sh shim delegates snapshot/status to oscar-ctl cleanly.
func TestLinuxHostHealthContractAndShimDelegation(t *testing.T) {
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
	relShim := filepath.Join(work, "rel-shim")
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
		relShim, relGo, etcDir, sysconfDir, mockBin, filepath.Dir(timerMarker),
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

	copyFile(t, hhScript, filepath.Join(relShim, "oscar-host-health.sh"), 0o755)
	copyFile(t, commonScript, filepath.Join(relShim, "oscar-common.sh"), 0o755)

	// 1. Verify slim oscar-host-health.sh shim delegates snapshot/status to oscar-ctl with OSCAR_RELEASE_DIR
	ctlLog := filepath.Join(work, "shim-ctl.log")
	stubCtl := filepath.Join(work, "stub-oscar-ctl")
	_ = os.WriteFile(stubCtl, []byte("#!/usr/bin/env bash\nprintf 'dir=%s args=%s\\n' \"${OSCAR_RELEASE_DIR:-}\" \"$*\" >> \""+ctlLog+"\"\n"), 0o755)
	for _, shimArgs := range [][]string{{"snapshot", "--quiet"}, {"status", "--json"}, {}} {
		cmd := exec.Command("bash", append([]string{filepath.Join(relShim, "oscar-host-health.sh")}, shimArgs...)...)
		cmd.Env = append(os.Environ(), "OSCAR_CTL_BIN="+stubCtl)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("slim oscar-host-health.sh %v failed: %v\n%s", shimArgs, err, string(out))
		}
	}
	shimLogRaw, err := os.ReadFile(ctlLog)
	if err != nil {
		t.Fatal(err)
	}
	shimLog := string(shimLogRaw)
	for _, want := range []string{
		"dir=" + relShim + " args=host-health snapshot --dir " + relShim + " --quiet",
		"dir=" + relShim + " args=host-health status --dir " + relShim + " --json",
		"dir=" + relShim + " args=host-health status --dir " + relShim,
	} {
		if !strings.Contains(shimLog, want) {
			t.Errorf("slim oscar-host-health.sh missing expected delegation %q in log:\n%s", want, shimLog)
		}
	}

	// 2. Verify Go Collector directly against full mock fixture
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

	var goMap map[string]any
	if err := json.Unmarshal(goRaw, &goMap); err != nil {
		t.Fatalf("unmarshal go json: %v", err)
	}

	expectedKeys := []string{
		"schemaVersion", "updatedAt", "osFamily", "ssdModel",
		"nvmeWearPctUsed", "nvmeAvailableSparePct", "nvmeMediaErrors",
		"nvmeUnsafeShutdowns", "nvmeTempCMax", "nvmeProjectedEnduranceYrs",
		"usbBackupWearPctUsed", "hoursSinceVerifiedBackup", "backupEnabled",
		"diskUsedPct", "diskUsedBytes", "diskTotalBytes",
		"cpuTempCMax", "cpuThermalThrottleCount",
		"nicLinkSpeedMbps", "nicRxTxErrors", "nicRxDropped", "nicCarrierChanges",
		"ntpOffsetMs", "ntpSynced",
		"inodeUsedPct", "inodeUsedCount", "inodeTotalCount", "maxFlatDirEntries",
		"backupLastVerifiedAt", "backupVerifyPassed", "backupVerifyMessage",
		"containerRuntime", "wslVhdxBytes", "wslVhdxSparse",
		"dockerBackendRssBytes", "vmmemWslBytes", "hostWatchdogActive",
		"hostOsPrettyName", "hostArchitecture", "hostCpuModel", "hostCpuCores",
		"hostMemoryTotalBytes", "hostShmBytes", "usbBackupMode", "usbBackupTargetLabel",
		"hostBootFreeBytes", "hostBootUsedPct", "hostOsRebootRequired",
		"hostOsPendingSecurityUpdates", "hostOsPendingTotalUpdates", "hostOsPendingDockerUpdates",
		"hostOsLastPatchedAt", "hostOsAptCacheAgeDays", "hostOsLtsEolDate",
		"hostOsDockerHeld", "hostOsTpm2LuksActive",
		"usbBackupTimerEnabled", "usbBackupTimerActive",
		"usbBackupTimerPausedByMaintenance", "usbBackupTimerWarning",
	}
	if len(goMap) != len(expectedKeys) {
		t.Fatalf("expected %d Linux status.json keys, got %d", len(expectedKeys), len(goMap))
	}
	for _, k := range expectedKeys {
		if _, ok := goMap[k]; !ok {
			t.Fatalf("Go snapshot missing required key %q", k)
		}
	}

	expectedExact := map[string]any{
		"schemaVersion":                     float64(1),
		"osFamily":                          "Ubuntu 24.04.2 LTS",
		"ssdModel":                          "Samsung PM9A3",
		"nvmeWearPctUsed":                   float64(4),
		"nvmeAvailableSparePct":             float64(100),
		"nvmeMediaErrors":                   float64(0),
		"nvmeUnsafeShutdowns":               float64(2),
		"nvmeTempCMax":                      float64(38.9),
		"nvmeProjectedEnduranceYrs":         float64(12.5),
		"usbBackupWearPctUsed":              float64(1),
		"backupEnabled":                     true,
		"cpuTempCMax":                       float64(52),
		"cpuThermalThrottleCount":           float64(2),
		"nicLinkSpeedMbps":                  float64(1000),
		"nicRxTxErrors":                     float64(3),
		"nicRxDropped":                      float64(4),
		"nicCarrierChanges":                 float64(3),
		"ntpOffsetMs":                       float64(1.2),
		"ntpSynced":                         true,
		"maxFlatDirEntries":                 float64(12),
		"backupLastVerifiedAt":              recentISO,
		"backupVerifyPassed":                true,
		"backupVerifyMessage":               "Snapshot snap-20261221T200000Z verified",
		"containerRuntime":                  "linux-dockerd",
		"hostWatchdogActive":                true,
		"hostOsPrettyName":                  "Ubuntu 24.04.2 LTS",
		"usbBackupMode":                     "continual",
		"usbBackupTimerEnabled":             true,
		"usbBackupTimerActive":              false,
		"usbBackupTimerPausedByMaintenance": false,
	}
	for k, want := range expectedExact {
		if !jsonEqual(want, goMap[k]) {
			t.Errorf("field %q mismatch: want=%#v got=%#v", k, want, goMap[k])
		}
	}
	if w, ok := goMap["usbBackupTimerWarning"].(string); !ok || !strings.Contains(w, "oscar-continual-backup.timer") {
		t.Errorf("expected stalled timer warning, got %#v", goMap["usbBackupTimerWarning"])
	}
	if gh, ok := goMap["hoursSinceVerifiedBackup"].(float64); !ok || math.Abs(gh-0.4) > 0.15 {
		t.Errorf("unexpected hoursSinceVerifiedBackup: %#v", goMap["hoursSinceVerifiedBackup"])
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
