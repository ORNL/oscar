#!/usr/bin/env bash
# Unit and regression tests for OSCAR v4.1.0 Read-Only Host Health Telemetry Agent
set -Eeuo pipefail

repo_root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ -z ${OSCAR_CTL_BIN:-} ]]; then
    _ctl_arch=$(uname -m)
    case "$_ctl_arch" in
        x86_64|amd64) _ctl_arch=amd64 ;;
        aarch64|arm64) _ctl_arch=arm64 ;;
    esac
    _ctl_cand="$repo_root/build/oscar-ctl/bin/oscar-ctl-linux-${_ctl_arch}"
    if [[ -x $_ctl_cand ]]; then
        export OSCAR_CTL_BIN="$_ctl_cand"
    fi
fi
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-host-health-test.XXXXXX")
cleanup() {
    local rc=$?
    set +e
    trap '' HUP INT TERM
    rm -rf -- "$work_dir"
    return "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf '  [OK] %s\n' "$*"; }

echo "=== OSCAR Read-Only Host Health Telemetry Agent Test Suite ==="

# 1. Syntax checks & zero container daemon socket references
bash -n "$repo_root/dist/release/oscar-common.sh"
bash -n "$repo_root/dist/release/oscar-host-health.sh"
bash -n "$repo_root/dist/release/oscar.sh"
bash -n "$repo_root/dist/release/oscar-setup.sh"
forbidden_sock="docker"".sock"
for checked in \
    "$repo_root/dist/release/oscar-host-health.sh" \
    "$repo_root/dist/release/oscar-host-health.ps1" \
    "$repo_root/dist/release/compose.yaml"; do
    if grep -Fq "$forbidden_sock" "$checked"; then
        fail "Forbidden container socket reference found in $checked"
    fi
done
pass "Shell syntax clean and zero container socket references across host-health scripts and compose.yaml"

# Prepare isolated release directory fixture
rel_dir="$work_dir/release"
etc_dir="$work_dir/etc-oscar"
systemd_dir="$work_dir/systemd"
sysfs_thermal="$work_dir/sys-thermal"
sysfs_hwmon="$work_dir/sys-hwmon"
sysfs_cpu="$work_dir/sys-cpu"
sysfs_net="$work_dir/sys-net"
usb_mount="$work_dir/usb-mount"
state_dir="$work_dir/mock-state"
sysconf_dir="$work_dir/systemd-system.conf.d"
watchdog_dev="$work_dir/mock-watchdog"
mock_bin="$work_dir/mock-bin"
os_rel="$work_dir/os-release"
mkdir -p \
    "$rel_dir" "$etc_dir" "$systemd_dir" "$sysconf_dir" \
    "$sysfs_thermal/thermal_zone0" "$sysfs_thermal/thermal_zone1" \
    "$sysfs_hwmon" \
    "$sysfs_cpu/cpu0/thermal_throttle" "$sysfs_cpu/cpu1/thermal_throttle" \
    "$sysfs_net/eth0/statistics" \
    "$usb_mount/OSCAR-Backup/snapshots/snap-20261203T013000Z" \
    "$state_dir/files/dailyfiles" \
    "$state_dir/files/videos/retained-media/v2/events" \
    "$mock_bin"
: >"$watchdog_dev"
cat >"$sysconf_dir/oscar-watchdog.conf" <<'EOF'
[Manager]
RuntimeWatchdogSec=30s
ShutdownWatchdogSec=10min
EOF
for i in $(seq 1 7); do : >"$state_dir/files/dailyfiles/lane-01_${i}.csv"; done
for i in $(seq 1 12); do : >"$state_dir/files/videos/retained-media/v2/events/ev-${i}.json"; done

cp "$repo_root/dist/release/oscar-common.sh" "$rel_dir/oscar-common.sh"
cp "$repo_root/dist/release/oscar-host-health.sh" "$rel_dir/oscar-host-health.sh"
cp "$repo_root/dist/release/oscar.sh" "$rel_dir/oscar.sh"
cp "$repo_root/dist/release/oscar-setup.sh" "$rel_dir/oscar-setup.sh"
chmod 0755 "$rel_dir/oscar-common.sh" "$rel_dir/oscar-host-health.sh" "$rel_dir/oscar.sh" "$rel_dir/oscar-setup.sh"

cat >"$os_rel" <<'EOF'
NAME="Ubuntu"
VERSION_ID="24.04"
PRETTY_NAME="Ubuntu 24.04.2 LTS"
EOF

printf '52000\n' >"$sysfs_thermal/thermal_zone0/temp"
printf '48500\n' >"$sysfs_thermal/thermal_zone1/temp"
printf '0\n' >"$sysfs_cpu/cpu0/thermal_throttle/core_throttle_count"
printf '2\n' >"$sysfs_cpu/cpu1/thermal_throttle/core_throttle_count"
printf '1\n' >"$sysfs_cpu/cpu0/thermal_throttle/package_throttle_count"
printf 'up\n' >"$sysfs_net/eth0/operstate"
printf '1000\n' >"$sysfs_net/eth0/speed"
printf '1\n' >"$sysfs_net/eth0/statistics/rx_errors"
printf '2\n' >"$sysfs_net/eth0/statistics/tx_errors"
printf '4\n' >"$sysfs_net/eth0/statistics/rx_dropped"
printf '3\n' >"$sysfs_net/eth0/carrier_changes"

cat >"$etc_dir/usb-backup.env" <<EOF
USB_BACKUP_MODE=continual
USB_BACKUP_MOUNT=$usb_mount
USB_BACKUP_FS_UUID=1111-2222
EOF
printf 'snapshot_id=snap-20261203T013000Z\n' >"$usb_mount/OSCAR-Backup/LATEST"
recent_iso=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=24)).strftime("%Y-%m-%dT%H:%M:%SZ"))')
printf '{"snapshotId":"snap-20261203T013000Z","createdAt":"%s"}\n' "$recent_iso" >"$usb_mount/OSCAR-Backup/snapshots/snap-20261203T013000Z/epoch.json"
printf '{"schemaVersion":1,"verifiedAt":"%s","passed":true,"snapshotId":"snap-20261203T013000Z","message":"Snapshot snap-20261203T013000Z verified"}\n' "$recent_iso" >"$usb_mount/OSCAR-Backup/last-verify.json"

cat >"$mock_bin/nvme" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    smart-log)
        if [[ ${2:-} == /dev/mock-usb0 ]]; then
            cat <<'JSON'
{"percent_used": 1, "avail_spare": 100, "media_errors": 0, "unsafe_shutdowns": 0, "temperature": 308, "power_on_hours": 1000}
JSON
        else
            cat <<'JSON'
{"percent_used": 4, "avail_spare": 100, "media_errors": 0, "unsafe_shutdowns": 2, "temperature": 312, "temperature_sensor_1": 310, "power_on_hours": 4562}
JSON
        fi
        ;;
    id-ctrl)
        cat <<'JSON'
{"mn": "Samsung PM9A3     "}
JSON
        ;;
esac
EOF
cat >"$mock_bin/chronyc" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
Reference ID    : C0A80001 (ntp.example.org)
Stratum         : 2
System time     : 0.001200000 seconds fast of NTP time
Last offset     : +0.001200000 seconds
Leap status     : Normal
OUT
EOF
chmod 0755 "$mock_bin/nvme" "$mock_bin/chronyc"

run_hh() {
    PATH="$mock_bin:$PATH" \
    OSCAR_HOST_HEALTH_SYSTEMD_DIR="$systemd_dir" \
    OSCAR_HOST_HEALTH_SKIP_SYSTEMD=1 \
    OSCAR_HOST_HEALTH_ALLOW_NONROOT=1 \
    OSCAR_HOST_HEALTH_SYSFS_THERMAL="$sysfs_thermal" \
    OSCAR_HOST_HEALTH_SYSFS_HWMON="$sysfs_hwmon" \
    OSCAR_HOST_HEALTH_SYSFS_CPU="$sysfs_cpu" \
    OSCAR_HOST_HEALTH_SYSFS_NET="$sysfs_net" \
    OSCAR_HOST_HEALTH_NIC="eth0" \
    OSCAR_HOST_HEALTH_OS_RELEASE="$os_rel" \
    OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG="$etc_dir/usb-backup.env" \
    OSCAR_HOST_HEALTH_DISK_PATH="$work_dir" \
    OSCAR_HOST_HEALTH_INODE_PATHS="$work_dir" \
    OSCAR_HOST_HEALTH_STATE_DIR="$state_dir" \
    OSCAR_HOST_HEALTH_WATCHDOG_DEV="$watchdog_dev" \
    OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR="$sysconf_dir" \
    OSCAR_HOST_HEALTH_NVME_DEVICE="/dev/mock-nvme0n1" \
    OSCAR_HOST_HEALTH_USB_DEVICE="/dev/mock-usb0" \
    bash "$rel_dir/oscar-host-health.sh" "$@"
}

# 2. Full snapshot + exact 37-key schema (24 original + 13 v4.4.0 additive) + 0644 permissions + atomic cleanliness
run_hh snapshot --quiet
[[ -f "$rel_dir/host-health/status.json" && ! -L "$rel_dir/host-health/status.json" ]] || fail "status.json not created"
mode=$(stat -c '%a' "$rel_dir/host-health/status.json")
[[ $mode == "644" ]] || fail "Expected 0644 on status.json, got $mode"
leftover_tmp=$(find "$rel_dir/host-health" -name '.status.json.tmp.*' | wc -l)
[[ $leftover_tmp -eq 0 ]] || fail "Leftover temporary files in host-health/"

python3 - "$rel_dir/host-health/status.json" "$recent_iso" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
expected_verify_ts = sys.argv[2]
expected_keys = {
    "schemaVersion", "updatedAt", "osFamily", "ssdModel",
    "nvmeWearPctUsed", "nvmeAvailableSparePct", "nvmeMediaErrors",
    "nvmeUnsafeShutdowns", "nvmeTempCMax", "nvmeProjectedEnduranceYrs",
    "usbBackupWearPctUsed", "hoursSinceVerifiedBackup", "backupEnabled",
    "diskUsedPct", "diskUsedBytes", "diskTotalBytes",
    "cpuTempCMax", "cpuThermalThrottleCount",
    "nicLinkSpeedMbps", "nicRxTxErrors", "nicRxDropped", "nicCarrierChanges",
    "ntpOffsetMs", "ntpSynced",
    # v4.4.0 additive SCADA/reliability fields
    "inodeUsedPct", "inodeUsedCount", "inodeTotalCount",
    "maxFlatDirEntries",
    "backupLastVerifiedAt", "backupVerifyPassed", "backupVerifyMessage",
    "containerRuntime", "wslVhdxBytes", "wslVhdxSparse",
    "dockerBackendRssBytes", "vmmemWslBytes", "hostWatchdogActive",
    # v4.5.0 additive non-secret Site Architecture & Network Reference metadata fields
    "hostOsPrettyName", "hostArchitecture", "hostCpuModel", "hostCpuCores",
    "hostMemoryTotalBytes", "hostShmBytes", "usbBackupMode", "usbBackupTargetLabel",
    # v4.5.17 additive Linux OS patch & /boot capacity telemetry fields
    "hostBootFreeBytes", "hostBootUsedPct", "hostOsRebootRequired",
    "hostOsPendingSecurityUpdates", "hostOsPendingTotalUpdates", "hostOsPendingDockerUpdates",
    "hostOsLastPatchedAt", "hostOsAptCacheAgeDays", "hostOsLtsEolDate",
    "hostOsDockerHeld", "hostOsTpm2LuksActive",
    # v4.5.18 additive continual-backup timer health telemetry fields
    "usbBackupTimerEnabled", "usbBackupTimerActive",
    "usbBackupTimerPausedByMaintenance", "usbBackupTimerWarning",
}
assert set(d.keys()) == expected_keys, f"Schema key mismatch: extra={set(d.keys()) - expected_keys}, missing={expected_keys - set(d.keys())}"
assert d["schemaVersion"] == 1, d["schemaVersion"]
assert re.match(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", d["updatedAt"]), d["updatedAt"]
assert d["osFamily"] == "Ubuntu 24.04.2 LTS", d["osFamily"]
assert d["ssdModel"] == "Samsung PM9A3", d["ssdModel"]
assert d["nvmeWearPctUsed"] == 4.0, d["nvmeWearPctUsed"]
assert d["nvmeAvailableSparePct"] == 100.0, d["nvmeAvailableSparePct"]
assert d["nvmeMediaErrors"] == 0, d["nvmeMediaErrors"]
assert d["nvmeUnsafeShutdowns"] == 2, d["nvmeUnsafeShutdowns"]
assert d["nvmeTempCMax"] == 38.9, d["nvmeTempCMax"]
assert d["nvmeProjectedEnduranceYrs"] == 12.5, d["nvmeProjectedEnduranceYrs"]
assert d["usbBackupWearPctUsed"] == 1.0, d["usbBackupWearPctUsed"]
assert 0.3 <= d["hoursSinceVerifiedBackup"] <= 0.6, d["hoursSinceVerifiedBackup"]
assert d["backupEnabled"] is True, d["backupEnabled"]
assert isinstance(d["diskTotalBytes"], int) and d["diskTotalBytes"] > 0, d["diskTotalBytes"]
assert isinstance(d["diskUsedBytes"], int) and d["diskUsedBytes"] >= 0, d["diskUsedBytes"]
assert isinstance(d["diskUsedPct"], (int, float)) and 0.0 <= d["diskUsedPct"] <= 100.0, d["diskUsedPct"]
assert d["cpuTempCMax"] == 52.0, d["cpuTempCMax"]
assert d["cpuThermalThrottleCount"] == 2, d["cpuThermalThrottleCount"]
assert d["nicLinkSpeedMbps"] == 1000, d["nicLinkSpeedMbps"]
assert d["nicRxTxErrors"] == 3, d["nicRxTxErrors"]
assert d["nicRxDropped"] == 4, d["nicRxDropped"]
assert d["nicCarrierChanges"] == 3, d["nicCarrierChanges"]
assert d["ntpOffsetMs"] == 1.2, d["ntpOffsetMs"]
assert d["ntpSynced"] is True, d["ntpSynced"]
# v4.4.0 additive assertions
if d["inodeTotalCount"] is not None:
    assert isinstance(d["inodeTotalCount"], int) and d["inodeTotalCount"] > 0, d["inodeTotalCount"]
    assert isinstance(d["inodeUsedCount"], int) and d["inodeUsedCount"] >= 0, d["inodeUsedCount"]
    assert isinstance(d["inodeUsedPct"], (int, float)) and 0.0 <= d["inodeUsedPct"] <= 100.0, d["inodeUsedPct"]
assert d["maxFlatDirEntries"] == 12, d["maxFlatDirEntries"]
assert d["backupLastVerifiedAt"] == expected_verify_ts, d["backupLastVerifiedAt"]
assert d["backupVerifyPassed"] is True, d["backupVerifyPassed"]
# v4.5.0 additive Site Architecture & Network Reference metadata assertions
assert d["hostOsPrettyName"] == "Ubuntu 24.04.2 LTS", d["hostOsPrettyName"]
assert isinstance(d["hostArchitecture"], str) and len(d["hostArchitecture"]) > 0, d["hostArchitecture"]
assert isinstance(d["hostCpuCores"], int) and d["hostCpuCores"] > 0, d["hostCpuCores"]
assert isinstance(d["hostMemoryTotalBytes"], int) and d["hostMemoryTotalBytes"] > 0, d["hostMemoryTotalBytes"]
assert d["usbBackupMode"] == "continual", d["usbBackupMode"]
assert isinstance(d["usbBackupTargetLabel"], str) and len(d["usbBackupTargetLabel"]) > 0, d["usbBackupTargetLabel"]
assert d["backupVerifyMessage"] == "Snapshot snap-20261203T013000Z verified", d["backupVerifyMessage"]
assert d["containerRuntime"] == "linux-dockerd", d["containerRuntime"]
assert d["wslVhdxBytes"] is None, d["wslVhdxBytes"]
assert d["wslVhdxSparse"] is None, d["wslVhdxSparse"]
assert d["dockerBackendRssBytes"] is None, d["dockerBackendRssBytes"]
assert d["vmmemWslBytes"] is None, d["vmmemWslBytes"]
assert d["hostWatchdogActive"] is True, d["hostWatchdogActive"]
PY
pass "oscar-host-health.sh snapshot writes exact 37-field JSON atomically with 0644 permissions"

# 2b. Verify failed last-verify.json propagates backupVerifyPassed=false and message cleanly
printf '{"schemaVersion":1,"verifiedAt":"%s","passed":false,"snapshotId":"snap-20261203T013000Z","message":"HMAC verification mismatch"}\n' "$recent_iso" >"$usb_mount/OSCAR-Backup/last-verify.json"
run_hh snapshot --quiet
python3 - "$rel_dir/host-health/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["backupVerifyPassed"] is False, d["backupVerifyPassed"]
assert d["backupVerifyMessage"] == "HMAC verification mismatch", d["backupVerifyMessage"]
PY
printf '{"schemaVersion":1,"verifiedAt":"%s","passed":true,"snapshotId":"snap-20261203T013000Z","message":"Snapshot snap-20261203T013000Z verified"}\n' "$recent_iso" >"$usb_mount/OSCAR-Backup/last-verify.json"
pass "oscar-host-health.sh surfaces failed last-verify.json receipts with backupVerifyPassed=false"

# 2c. Verify continual-backup timer stalled warning & active maintenance pause suppression (v4.5.18)
mock_bin_timer="$work_dir/mock-bin-timer"
timer_marker="$work_dir/run-oscar/continual-backup-paused-by-maintenance"
timer_state_file="$work_dir/mock-timer-state"
mkdir -p "$mock_bin_timer"
cp "$mock_bin/nvme" "$mock_bin/chronyc" "$mock_bin_timer/"
cat >"$mock_bin_timer/systemctl" <<EOF
#!/usr/bin/env bash
state_file="$timer_state_file"
enabled=\$(awk -F= '\$1=="enabled"{print \$2}' "\$state_file" 2>/dev/null || printf '0')
active=\$(awk -F= '\$1=="active"{print \$2}' "\$state_file" 2>/dev/null || printf '0')
args="\$*"
if [[ \$args == *"is-enabled"* && \$args == *"oscar-continual-backup.timer"* ]]; then
    [[ \$enabled == 1 ]] && exit 0 || exit 1
fi
if [[ \$args == *"is-active"* && \$args == *"oscar-continual-backup.timer"* ]]; then
    [[ \$active == 1 ]] && exit 0 || exit 3
fi
exit 0
EOF
chmod 0755 "$mock_bin_timer/systemctl"

run_hh_timer() {
    PATH="$mock_bin_timer:$PATH" \
    OSCAR_MAINTENANCE_PAUSE_MARKER="$timer_marker" \
    OSCAR_STORAGE_LOCK_DIR="$work_dir/empty-locks" \
    OSCAR_HOST_HEALTH_SYSTEMD_DIR="$systemd_dir" \
    OSCAR_HOST_HEALTH_SKIP_SYSTEMD=0 \
    OSCAR_HOST_HEALTH_ALLOW_NONROOT=1 \
    OSCAR_HOST_HEALTH_SYSFS_THERMAL="$sysfs_thermal" \
    OSCAR_HOST_HEALTH_SYSFS_HWMON="$sysfs_hwmon" \
    OSCAR_HOST_HEALTH_SYSFS_CPU="$sysfs_cpu" \
    OSCAR_HOST_HEALTH_SYSFS_NET="$sysfs_net" \
    OSCAR_HOST_HEALTH_NIC="eth0" \
    OSCAR_HOST_HEALTH_OS_RELEASE="$os_rel" \
    OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG="$etc_dir/usb-backup.env" \
    OSCAR_HOST_HEALTH_DISK_PATH="$work_dir" \
    OSCAR_HOST_HEALTH_INODE_PATHS="$work_dir" \
    OSCAR_HOST_HEALTH_STATE_DIR="$state_dir" \
    OSCAR_HOST_HEALTH_WATCHDOG_DEV="$watchdog_dev" \
    OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR="$sysconf_dir" \
    OSCAR_HOST_HEALTH_NVME_DEVICE="/dev/mock-nvme0n1" \
    OSCAR_HOST_HEALTH_USB_DEVICE="/dev/mock-usb0" \
    bash "$rel_dir/oscar-host-health.sh" "$@"
}

# Stalled timer (enabled=1, active=0, no marker) -> warning emitted in JSON + stderr + status CLI
printf 'enabled=1\nactive=0\n' >"$timer_state_file"
warn_err=$(run_hh_timer snapshot 2>&1 >/dev/null || true)
[[ $warn_err == *"oscar-continual-backup.timer"* ]] || fail "Expected stderr warning for stalled continual-backup timer, got: $warn_err"
python3 - "$rel_dir/host-health/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["usbBackupTimerEnabled"] is True, d
assert d["usbBackupTimerActive"] is False, d
assert d["usbBackupTimerPausedByMaintenance"] is False, d
assert isinstance(d["usbBackupTimerWarning"], str) and "oscar-continual-backup.timer" in d["usbBackupTimerWarning"], d
PY
status_warn_out=$(bash "$rel_dir/oscar.sh" host-health status)
[[ $status_warn_out == *"WARNING (Backup):"* && $status_warn_out == *"oscar-continual-backup.timer"* ]] || \
    fail "oscar.sh host-health status did not surface continual-backup timer warning: $status_warn_out"

# Active maintenance pause marker (live PID) -> warning suppressed cleanly
sleep 60 &
live_maint_pid=$!
(
    export OSCAR_MAINTENANCE_PAUSE_MARKER="$timer_marker"
    source "$rel_dir/oscar-common.sh"
    oscar_maintenance_write_pause_marker "test-upgrade" "$live_maint_pid"
)
maint_err=$(run_hh_timer snapshot 2>&1 >/dev/null || true)
[[ -z $maint_err ]] || fail "Expected zero stderr warning during active maintenance pause, got: $maint_err"
python3 - "$rel_dir/host-health/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["usbBackupTimerEnabled"] is True, d
assert d["usbBackupTimerActive"] is False, d
assert d["usbBackupTimerPausedByMaintenance"] is True, d
assert d["usbBackupTimerWarning"] is None, d
PY

# Dead-PID stale marker -> warning resurfaces immediately
kill "$live_maint_pid" 2>/dev/null || true
wait "$live_maint_pid" 2>/dev/null || true
stale_err=$(run_hh_timer snapshot 2>&1 >/dev/null || true)
[[ $stale_err == *"oscar-continual-backup.timer"* ]] || fail "Expected stderr warning for dead-PID stale marker, got: $stale_err"
python3 - "$rel_dir/host-health/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["usbBackupTimerPausedByMaintenance"] is False, d
assert isinstance(d["usbBackupTimerWarning"], str) and "oscar-continual-backup.timer" in d["usbBackupTimerWarning"], d
PY

# Healthy active timer -> warning cleared
rm -f "$timer_marker"
printf 'enabled=1\nactive=1\n' >"$timer_state_file"
ok_err=$(run_hh_timer snapshot 2>&1 >/dev/null || true)
[[ -z $ok_err ]] || fail "Expected zero stderr warning when timer is active, got: $ok_err"
python3 - "$rel_dir/host-health/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["usbBackupTimerEnabled"] is True, d
assert d["usbBackupTimerActive"] is True, d
assert d["usbBackupTimerWarning"] is None, d
PY
pass "oscar-host-health.sh continual-backup timer warning & maintenance-pause suppression verified"

# 3. smartctl + timedatectl fallback path (nvme & chronyc unavailable/failing)
mock_bin2="$work_dir/mock-bin-fallback"
mkdir -p "$mock_bin2"
cat >"$mock_bin2/nvme" <<'EOF'
#!/usr/bin/env bash
exit 127
EOF
cat >"$mock_bin2/chronyc" <<'EOF'
#!/usr/bin/env bash
exit 127
EOF
cat >"$mock_bin2/smartctl" <<'EOF'
#!/usr/bin/env bash
cat <<'JSON'
{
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
}
JSON
EOF
cat >"$mock_bin2/timedatectl" <<'EOF'
#!/usr/bin/env bash
if [[ $* == *NTPSynchronized* ]]; then
    printf 'yes\n'
else
    printf '{ Leap=0, Offset=+2.500ms }\n'
fi
EOF
chmod 0755 "$mock_bin2/nvme" "$mock_bin2/chronyc" "$mock_bin2/smartctl" "$mock_bin2/timedatectl"

PATH="$mock_bin2:/usr/bin:/bin" \
OSCAR_HOST_HEALTH_ALLOW_NONROOT=1 \
OSCAR_HOST_HEALTH_SYSFS_THERMAL="$work_dir/empty-thermal" \
OSCAR_HOST_HEALTH_SYSFS_HWMON="$work_dir/empty-hwmon" \
OSCAR_HOST_HEALTH_SYSFS_CPU="$work_dir/empty-cpu" \
OSCAR_HOST_HEALTH_SYSFS_NET="$work_dir/empty-net" \
OSCAR_HOST_HEALTH_NIC="nonexistent0" \
OSCAR_HOST_HEALTH_OS_RELEASE="$os_rel" \
OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG="$work_dir/missing-usb.env" \
OSCAR_HOST_HEALTH_DISK_PATH="$work_dir" \
OSCAR_HOST_HEALTH_INODE_PATHS="$work_dir" \
OSCAR_HOST_HEALTH_STATE_DIR="$work_dir/missing-state" \
OSCAR_HOST_HEALTH_WATCHDOG_DEV="$work_dir/missing-watchdog" \
OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR="$work_dir/missing-sysconf" \
OSCAR_HOST_HEALTH_NVME_DEVICE="/dev/mock-sda" \
bash "$rel_dir/oscar-host-health.sh" snapshot --quiet

python3 - "$rel_dir/host-health/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["ssdModel"] == "Crucial MX500", d["ssdModel"]
assert d["nvmeWearPctUsed"] == 8.0, d["nvmeWearPctUsed"]
assert d["nvmeMediaErrors"] == 1, d["nvmeMediaErrors"]
assert d["nvmeUnsafeShutdowns"] == 5, d["nvmeUnsafeShutdowns"]
assert d["nvmeTempCMax"] == 34.0, d["nvmeTempCMax"]
assert d["nvmeProjectedEnduranceYrs"] == 11.5, d["nvmeProjectedEnduranceYrs"]
assert d["backupEnabled"] is False and d["hoursSinceVerifiedBackup"] is None, d
assert d["backupLastVerifiedAt"] is None and d["backupVerifyPassed"] is None and d["backupVerifyMessage"] is None, d
assert d["maxFlatDirEntries"] is None, d["maxFlatDirEntries"]
assert d["hostWatchdogActive"] is False, d["hostWatchdogActive"]
assert d["containerRuntime"] == "linux-dockerd", d["containerRuntime"]
assert d["cpuTempCMax"] is None and d["cpuThermalThrottleCount"] is None, d
assert d["nicLinkSpeedMbps"] is None and d["nicRxTxErrors"] is None, d
assert d["ntpSynced"] is True and d["ntpOffsetMs"] == 2.5, d
PY
pass "smartctl SATA fallback, timedatectl fallback, and graceful null handling verified"

# 4. Symlink refusal (both host-health/status.json and host-health/ directory)
sentinel="$work_dir/sentinel.txt"
printf 'UNTOUCHED\n' >"$sentinel"
rm -f "$rel_dir/host-health/status.json"
ln -s "$sentinel" "$rel_dir/host-health/status.json"
if run_hh snapshot --quiet >/dev/null 2>&1; then
    fail "oscar-host-health.sh followed symlinked host-health/status.json!"
fi
[[ $(cat "$sentinel") == "UNTOUCHED" ]] || fail "Sentinel overwritten via symlinked status.json!"
rm -f "$rel_dir/host-health/status.json"
rmdir "$rel_dir/host-health"

mkdir -p "$work_dir/outside-hh"
ln -s "$work_dir/outside-hh" "$rel_dir/host-health"
if run_hh snapshot --quiet >/dev/null 2>&1; then
    fail "oscar-host-health.sh followed symlinked host-health/ directory!"
fi
[[ ! -e "$work_dir/outside-hh/status.json" ]] || fail "Wrote into symlinked host-health/ target!"
rm -f "$rel_dir/host-health"
pass "Symlinked host-health/ directory and status.json are rejected fail-closed"

# 5. CLI dispatch via oscar.sh -> oscar-setup.sh -> oscar-host-health.sh
run_hh snapshot --quiet
status_out=$(bash "$rel_dir/oscar.sh" host-health status)
[[ $status_out == *"OSCAR Host Health Telemetry Snapshot"* && $status_out == *"Samsung PM9A3"* ]] || \
    fail "oscar.sh host-health status output unexpected: $status_out"
status_json=$(bash "$rel_dir/oscar.sh" host-health status --json)
python3 - "$status_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["schemaVersion"] == 1 and d["ssdModel"] == "Samsung PM9A3", d
PY
pass "oscar.sh host-health status (human + --json) dispatches cleanly"

# 6. install and uninstall/remove systemd service + 5-minute timer
cat >"$mock_bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 0755 "$mock_bin/systemctl"

PATH="$mock_bin:$PATH" \
OSCAR_HOST_HEALTH_SYSTEMD_DIR="$systemd_dir" \
OSCAR_HOST_HEALTH_SKIP_SYSTEMD=0 \
OSCAR_HOST_HEALTH_ALLOW_NONROOT=1 \
OSCAR_HOST_HEALTH_SYSFS_THERMAL="$sysfs_thermal" \
OSCAR_HOST_HEALTH_SYSFS_CPU="$sysfs_cpu" \
OSCAR_HOST_HEALTH_SYSFS_NET="$sysfs_net" \
OSCAR_HOST_HEALTH_NIC="eth0" \
OSCAR_HOST_HEALTH_OS_RELEASE="$os_rel" \
OSCAR_HOST_HEALTH_DISK_PATH="$work_dir" \
OSCAR_HOST_HEALTH_NVME_DEVICE="/dev/mock-nvme0n1" \
bash "$rel_dir/oscar-host-health.sh" install >/dev/null

[[ -f "$systemd_dir/oscar-host-health.service" && -f "$systemd_dir/oscar-host-health.timer" ]] || \
    fail "install did not create oscar-host-health.service and .timer"
grep -Fq 'Type=oneshot' "$systemd_dir/oscar-host-health.service" || fail "Missing Type=oneshot"
grep -Fq 'snapshot --quiet' "$systemd_dir/oscar-host-health.service" || fail "Missing snapshot --quiet in ExecStart"
grep -Fq 'OnUnitActiveSec=5min' "$systemd_dir/oscar-host-health.timer" || fail "Missing 5min timer interval"

PATH="$mock_bin:$PATH" \
OSCAR_HOST_HEALTH_SYSTEMD_DIR="$systemd_dir" \
OSCAR_HOST_HEALTH_SKIP_SYSTEMD=0 \
OSCAR_HOST_HEALTH_ALLOW_NONROOT=1 \
bash "$rel_dir/oscar-host-health.sh" uninstall >/dev/null
[[ ! -e "$systemd_dir/oscar-host-health.service" && ! -e "$systemd_dir/oscar-host-health.timer" ]] || \
    fail "uninstall left systemd unit/timer files behind"
[[ -f "$rel_dir/host-health/status.json" ]] || fail "uninstall without --purge-snapshot should preserve snapshot"

PATH="$mock_bin:$PATH" \
OSCAR_HOST_HEALTH_SYSTEMD_DIR="$systemd_dir" \
OSCAR_HOST_HEALTH_SKIP_SYSTEMD=0 \
OSCAR_HOST_HEALTH_ALLOW_NONROOT=1 \
bash "$rel_dir/oscar-host-health.sh" remove --purge-snapshot >/dev/null
[[ ! -e "$rel_dir/host-health/status.json" ]] || fail "remove --purge-snapshot did not remove status.json"
pass "install, uninstall, and remove --purge-snapshot manage systemd units and snapshot cleanly"

# 7. Static wiring, packaging allowlists, compose mount, Dockerfile, and Windows parity
grep -Fq -- '- ./host-health:/run/oscar-host-health:ro' "$repo_root/dist/release/compose.yaml" || \
    fail "compose.yaml missing ./host-health:/run/oscar-host-health:ro"
grep -Fq -- '${OSCAR_HOST_IPC_DIR:-./host-ipc}:/run/oscar-host-ipc:rw' "$repo_root/dist/release/compose.yaml" || \
    fail "compose.yaml missing host-ipc bind mount"
grep -Fq '/run/oscar-host-health' "$repo_root/dist/release/docker/oscar/Dockerfile" || \
    fail "Dockerfile missing /run/oscar-host-health mountpoint"
grep -Fq '/run/oscar-host-ipc' "$repo_root/dist/release/docker/oscar/Dockerfile" || \
    fail "Dockerfile missing /run/oscar-host-ipc mountpoint"
grep -Fq "include 'oscar-common.sh'" "$repo_root/build.gradle" || fail "build.gradle missing oscar-common.sh"
grep -Fq "include 'oscar-host-health.sh'" "$repo_root/build.gradle" || fail "build.gradle missing oscar-host-health.sh"
grep -Fq "include 'oscar-host-health.ps1'" "$repo_root/build.gradle" || fail "build.gradle missing oscar-host-health.ps1"
[ "$(grep -Fc 'oscar-common.sh' "$repo_root/.github/workflows/release.yml")" -ge 3 ] || \
    fail "release.yml missing oscar-common.sh in connected/offline allowlists"
[ "$(grep -Fc 'oscar-host-health.sh' "$repo_root/.github/workflows/release.yml")" -ge 3 ] || \
    fail "release.yml missing oscar-host-health.sh in connected/offline allowlists"
[ "$(grep -Fc 'oscar-host-health.ps1' "$repo_root/.github/workflows/release.yml")" -ge 3 ] || \
    fail "release.yml missing oscar-host-health.ps1 in connected/offline allowlists"
grep -Fq "'oscar-common.sh'" "$repo_root/tools/validate-packaged-release.js" || \
    fail "validate-packaged-release.js missing oscar-common.sh"
grep -Fq "'oscar-host-health.sh', 'oscar-host-health.ps1'" "$repo_root/tools/validate-packaged-release.js" || \
    fail "validate-packaged-release.js missing oscar-host-health scripts"
grep -Fq 'host-health)' "$repo_root/dist/release/oscar-setup.sh" || fail "oscar-setup.sh missing host-health dispatch"
grep -Fq '|host-health|' "$repo_root/dist/release/oscar.sh" || fail "oscar.sh menu missing host-health allowlist"
grep -Fq 'if /I "%~1"=="host-health" goto host_health' "$repo_root/dist/release/oscar.bat" || fail "oscar.bat missing host-health dispatch"
if grep -Fq 'cmd.exe /c' "$repo_root/dist/release/oscar-host-health.ps1"; then
    fail "oscar-host-health.ps1 must never invoke cmd.exe /c"
fi
if grep -Fq 'cat /run/secrets' "$repo_root/dist/release/oscar-host-health.ps1"; then
    fail "oscar-host-health.ps1 must never use cat /run/secrets"
fi
python3 - "$repo_root/dist/release/oscar.bat" <<'PY'
import pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_bytes()
assert b"\r\n" in raw, "oscar.bat missing CRLF"
assert b"\n" not in raw.replace(b"\r\n", b""), "oscar.bat has bare LF line endings"
PY
pass "Compose mount, Dockerfile mountpoint, packaging allowlists, CLI wiring, CRLF oscar.bat, and Windows parity verified"

# 8. Wave 4 oscar.sh -> oscar-ctl dispatch & fail-closed retired legacy flag (snapshot/status -> Go; install/remove -> shim; OSCAR_USE_LEGACY_SCRIPTS=1 -> fail closed)
dispatch_stage="$work_dir/wave1-dispatch"
mkdir -p "$dispatch_stage/bin"
cp "$repo_root/dist/release/oscar.sh" "$dispatch_stage/oscar.sh"
chmod 0755 "$dispatch_stage/oscar.sh"
ctl_arch=$(uname -m)
case "$ctl_arch" in
    x86_64|amd64) ctl_arch=amd64 ;;
    aarch64|arm64) ctl_arch=arm64 ;;
esac
dispatch_log="$work_dir/wave1-hh-dispatch.log"
cat > "$dispatch_stage/bin/oscar-ctl-linux-$ctl_arch" <<'EOF'
#!/usr/bin/env bash
printf 'GO_CTL dir=%s args=%s\n' "${OSCAR_RELEASE_DIR:-}" "$*" >> "${WAVE1_DISPATCH_LOG:?}"
EOF
cat > "$dispatch_stage/oscar-setup.sh" <<'EOF'
#!/usr/bin/env bash
printf 'SCRIPT args=%s\n' "$*" >> "${WAVE1_DISPATCH_LOG:?}"
EOF
chmod 0755 "$dispatch_stage/bin/oscar-ctl-linux-$ctl_arch" "$dispatch_stage/oscar-setup.sh"
: > "$dispatch_log"
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" host-health status --json
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" host-health snapshot --quiet
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" host-health
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" host-health install
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" host-health remove --purge-snapshot
legacy_err=""
if legacy_err=$(env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" OSCAR_USE_LEGACY_SCRIPTS=1 bash "$dispatch_stage/oscar.sh" host-health status --json 2>&1); then
    fail "OSCAR_USE_LEGACY_SCRIPTS=1 must fail closed for retired Tier 2 host-health status"
fi
[[ $legacy_err == *"retired"* ]] || fail "Expected fail-closed retired message for OSCAR_USE_LEGACY_SCRIPTS=1, got: $legacy_err"
grep -Fq "GO_CTL dir=$dispatch_stage args=host-health status --json" "$dispatch_log" || fail "oscar.sh host-health status did not route to oscar-ctl"
grep -Fq "GO_CTL dir=$dispatch_stage args=host-health snapshot --quiet" "$dispatch_log" || fail "oscar.sh host-health snapshot did not route to oscar-ctl"
grep -Fq "GO_CTL dir=$dispatch_stage args=host-health" "$dispatch_log" || fail "oscar.sh host-health default did not route to oscar-ctl"
grep -Fq "SCRIPT args=host-health install" "$dispatch_log" || fail "oscar.sh host-health install must stay on native script"
grep -Fq "SCRIPT args=host-health remove --purge-snapshot" "$dispatch_log" || fail "oscar.sh host-health remove must stay on native script"
pass "Wave 4 oscar.sh host-health dispatch, installer retention, and fail-closed OSCAR_USE_LEGACY_SCRIPTS=1 verified"

# 9. P3 #5: uninstall --quiet must NOT bypass root privilege check
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    if OSCAR_HOST_HEALTH_ALLOW_NONROOT=0 OSCAR_HOST_HEALTH_SKIP_SYSTEMD=1 OSCAR_HOST_HEALTH_SYSTEMD_DIR="$work_dir/nonroot-sysd" bash "$rel_dir/oscar-host-health.sh" uninstall --quiet >/dev/null 2>&1; then
        fail "oscar-host-health.sh uninstall --quiet bypassed root privilege check"
    fi
    pass "oscar-host-health.sh uninstall --quiet enforces root privilege check"
fi

echo "PASS: All OSCAR Read-Only Host Health Telemetry Agent tests succeeded."
