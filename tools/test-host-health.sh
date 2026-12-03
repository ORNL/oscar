#!/usr/bin/env bash
# Unit and regression tests for OSCAR v4.1.0 Read-Only Host Health Telemetry Agent
set -Eeuo pipefail

repo_root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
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
mock_bin="$work_dir/mock-bin"
os_rel="$work_dir/os-release"
mkdir -p \
    "$rel_dir" "$etc_dir" "$systemd_dir" \
    "$sysfs_thermal/thermal_zone0" "$sysfs_thermal/thermal_zone1" \
    "$sysfs_hwmon" \
    "$sysfs_cpu/cpu0/thermal_throttle" "$sysfs_cpu/cpu1/thermal_throttle" \
    "$sysfs_net/eth0/statistics" \
    "$usb_mount/OSCAR-Backup/snapshots/snap-20261203T013000Z" \
    "$mock_bin"

cp "$repo_root/dist/release/oscar-host-health.sh" "$rel_dir/oscar-host-health.sh"
cp "$repo_root/dist/release/oscar.sh" "$rel_dir/oscar.sh"
cp "$repo_root/dist/release/oscar-setup.sh" "$rel_dir/oscar-setup.sh"
chmod 0755 "$rel_dir/oscar-host-health.sh" "$rel_dir/oscar.sh" "$rel_dir/oscar-setup.sh"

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
    OSCAR_HOST_HEALTH_NVME_DEVICE="/dev/mock-nvme0n1" \
    OSCAR_HOST_HEALTH_USB_DEVICE="/dev/mock-usb0" \
    bash "$rel_dir/oscar-host-health.sh" "$@"
}

# 2. Full snapshot + exact Section 7 24-key schema + 0644 permissions + atomic cleanliness
run_hh snapshot --quiet
[[ -f "$rel_dir/host-health/status.json" && ! -L "$rel_dir/host-health/status.json" ]] || fail "status.json not created"
mode=$(stat -c '%a' "$rel_dir/host-health/status.json")
[[ $mode == "644" ]] || fail "Expected 0644 on status.json, got $mode"
leftover_tmp=$(find "$rel_dir/host-health" -name '.status.json.tmp.*' | wc -l)
[[ $leftover_tmp -eq 0 ]] || fail "Leftover temporary files in host-health/"

python3 - "$rel_dir/host-health/status.json" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
expected_keys = {
    "schemaVersion", "updatedAt", "osFamily", "ssdModel",
    "nvmeWearPctUsed", "nvmeAvailableSparePct", "nvmeMediaErrors",
    "nvmeUnsafeShutdowns", "nvmeTempCMax", "nvmeProjectedEnduranceYrs",
    "usbBackupWearPctUsed", "hoursSinceVerifiedBackup", "backupEnabled",
    "diskUsedPct", "diskUsedBytes", "diskTotalBytes",
    "cpuTempCMax", "cpuThermalThrottleCount",
    "nicLinkSpeedMbps", "nicRxTxErrors", "nicRxDropped", "nicCarrierChanges",
    "ntpOffsetMs", "ntpSynced",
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
PY
pass "oscar-host-health.sh snapshot writes exact 24-field Section 7 JSON atomically with 0644 permissions"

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
grep -Fq '/run/oscar-host-health' "$repo_root/dist/release/docker/oscar/Dockerfile" || \
    fail "Dockerfile missing /run/oscar-host-health mountpoint"
grep -Fq "include 'oscar-host-health.sh'" "$repo_root/build.gradle" || fail "build.gradle missing oscar-host-health.sh"
grep -Fq "include 'oscar-host-health.ps1'" "$repo_root/build.gradle" || fail "build.gradle missing oscar-host-health.ps1"
[ "$(grep -Fc 'oscar-host-health.sh' "$repo_root/.github/workflows/release.yml")" -ge 3 ] || \
    fail "release.yml missing oscar-host-health.sh in connected/offline allowlists"
[ "$(grep -Fc 'oscar-host-health.ps1' "$repo_root/.github/workflows/release.yml")" -ge 3 ] || \
    fail "release.yml missing oscar-host-health.ps1 in connected/offline allowlists"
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

echo "PASS: All OSCAR Read-Only Host Health Telemetry Agent tests succeeded."
