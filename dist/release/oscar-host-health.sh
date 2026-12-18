#!/usr/bin/env bash
# OSCAR Read-Only Host Health Telemetry Collector (Linux)
#
# Collects best-effort host NVMe/SSD SMART wear, USB backup status/wear, disk
# utilization, CPU temperature & thermal throttling, primary NIC link/error
# counters, and NTP clock synchronization, then atomically publishes a
# world-readable JSON snapshot at ./host-health/status.json for the non-root
# OSCAR container (/run/oscar-host-health/status.json, mounted read-only).
#
# Security guarantees:
#   - Strictly read-only host telemetry; never touches container daemon sockets.
#   - Never follows symlinks on output directory or destination file.
#   - Publishes atomically via temp file + fsync + rename with 0644 permissions.
#   - Every external probe is timeout-bounded with stdin redirected from /dev/null.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)
if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi

host_health_dir="$script_dir/host-health"
status_file="$host_health_dir/status.json"
systemd_dir=${OSCAR_HOST_HEALTH_SYSTEMD_DIR:-/etc/systemd/system}
skip_systemd=${OSCAR_HOST_HEALTH_SKIP_SYSTEMD:-0}
allow_nonroot=${OSCAR_HOST_HEALTH_ALLOW_NONROOT:-0}
sysfs_thermal_root=${OSCAR_HOST_HEALTH_SYSFS_THERMAL:-/sys/class/thermal}
sysfs_hwmon_root=${OSCAR_HOST_HEALTH_SYSFS_HWMON:-/sys/class/hwmon}
sysfs_cpu_root=${OSCAR_HOST_HEALTH_SYSFS_CPU:-/sys/devices/system/cpu}
sysfs_net_root=${OSCAR_HOST_HEALTH_SYSFS_NET:-/sys/class/net}
os_release_file=${OSCAR_HOST_HEALTH_OS_RELEASE:-/etc/os-release}
usb_backup_config=${OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG:-/etc/oscar/usb-backup.env}

_hh_active_tmp=''

cleanup_host_health() {
    local rc=$?
    set +e
    trap '' HUP INT TERM
    if [[ -n ${_hh_active_tmp:-} ]]; then
        rm -f -- "$_hh_active_tmp" 2>/dev/null || true
    fi
    return "$rc"
}
trap cleanup_host_health EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

require_root() {
    if [[ $allow_nonroot == 1 ]]; then
        return 0
    fi
    [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command as root (for example, with sudo).'
}

assert_no_symlink_components() {
    local value=$1 remainder=${1#/} current='' component
    [[ $value == /* ]] || fail "Path must be absolute: $value"
    IFS='/' read -r -a components <<<"$remainder"
    for component in "${components[@]}"; do
        [[ -n $component ]] || continue
        current="$current/$component"
        [[ ! -L $current ]] || fail "Path must not traverse symbolic links: $current"
        if [[ -e $current ]]; then
            [[ -d $current ]] || fail "Path component is not a directory: $current"
        else
            return 0
        fi
    done
}

assert_host_health_paths_safe() {
    assert_no_symlink_components "$script_dir"
    [[ -d $script_dir && ! -L $script_dir ]] || fail "Release directory is unsafe: $script_dir"
    if [[ -e $host_health_dir || -L $host_health_dir ]]; then
        [[ -d $host_health_dir && ! -L $host_health_dir ]] || fail "Host health directory must be a real directory, not a symlink: $host_health_dir"
    fi
    if [[ -e $status_file || -L $status_file ]]; then
        [[ -f $status_file && ! -L $status_file ]] || fail "Host health status file must be a regular, non-symlink file: $status_file"
    fi
}

ensure_host_health_dir() {
    assert_host_health_paths_safe
    if [[ ! -d $host_health_dir ]]; then
        mkdir -p "$host_health_dir"
    fi
    chmod 0755 "$host_health_dir" 2>/dev/null || true
    assert_host_health_paths_safe
}

sync_path() {
    sync -f "$1" 2>/dev/null || sync 2>/dev/null || true
}

atomic_replace_file() {
    local source=$1 destination=$2
    if mv --help 2>&1 | grep -q -- '--no-target-directory'; then
        mv -fT -- "$source" "$destination"
    elif command -v perl >/dev/null 2>&1; then
        perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$source" "$destination"
    else
        mv -f -- "$source" "$destination"
    fi
}

run_with_timeout() {
    local seconds=$1
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout --kill-after=5s "${seconds}s" "$@" </dev/null
    else
        "$@" </dev/null
    fi
}

json_escape() {
    local s=${1:-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\t'/\\t}
    s=${s//$'\r'/}
    s=${s//$'\n'/\\n}
    printf '%s' "$s"
}

json_string_or_null() {
    local val=${1:-}
    if [[ -z $val ]]; then
        printf 'null'
    else
        printf '"%s"' "$(json_escape "$val")"
    fi
}

json_int_or_null() {
    local val=${1:-}
    if [[ $val =~ ^-?[0-9]+$ ]]; then
        awk -v n="$val" 'BEGIN { printf "%.0f", n + 0 }'
    else
        printf 'null'
    fi
}

json_float_or_null() {
    local val=${1:-} decimals=${2:-2}
    if [[ $val =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
        awk -v n="$val" -v d="$decimals" 'BEGIN {
            fmt = "%." d "f"
            s = sprintf(fmt, n + 0)
            if (index(s, ".") > 0) {
                sub(/0+$/, "", s)
                if (substr(s, length(s), 1) == ".") {
                    s = s "0"
                }
            } else {
                s = s ".0"
            }
            print s
        }'
    else
        printf 'null'
    fi
}

json_bool() {
    if [[ ${1:-false} == true ]]; then
        printf 'true'
    else
        printf 'false'
    fi
}

json_bool_or_null() {
    case "${1:-}" in
        true) printf 'true' ;;
        false) printf 'false' ;;
        *) printf 'null' ;;
    esac
}

env_file_value() {
    local file=$1 key=$2 default_val=${3:-} val=''
    if [[ -f $file && ! -L $file && -r $file ]]; then
        val=$(awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$file" 2>/dev/null | tr -d '\r' || true)
    fi
    if [[ -n $val ]]; then
        printf '%s' "$val"
    else
        printf '%s' "$default_val"
    fi
}

# ---------------------------------------------------------------------------
# Telemetry collection helpers (all best-effort, non-blocking)
# ---------------------------------------------------------------------------
val_os_family=''
val_ssd_model=''
val_nvme_wear=''
val_nvme_spare=''
val_nvme_media_errors=''
val_nvme_unsafe_shutdowns=''
val_nvme_temp_c_max=''
val_nvme_endurance_yrs=''
val_usb_backup_wear=''
val_hours_since_backup=''
val_backup_enabled=false
val_disk_used_pct=''
val_disk_used_bytes=''
val_disk_total_bytes=''
val_cpu_temp_c_max=''
val_cpu_throttle_count=''
val_nic_speed_mbps=''
val_nic_rx_tx_errors=''
val_nic_rx_dropped=''
val_nic_carrier_changes=''
val_ntp_offset_ms=''
val_ntp_synced=false
val_inode_used_pct=''
val_inode_used_count=''
val_inode_total_count=''
val_max_flat_dir_entries=''
val_backup_last_verified_at=''
val_backup_verify_passed=''
val_backup_verify_message=''
val_host_watchdog_active=false
val_host_arch=''
val_host_cpu_model=''
val_host_cpu_cores=''
val_host_mem_total_bytes=''
val_host_shm_bytes=''
val_usb_backup_mode=''
val_usb_backup_target_label=''
val_usb_backup_timer_enabled=''
val_usb_backup_timer_active=''
val_usb_backup_timer_paused_maint=''
val_usb_backup_timer_warning=''
val_host_boot_free_bytes=''
val_host_boot_used_pct=''
val_host_os_reboot_required=''
val_host_os_pending_sec=''
val_host_os_pending_total=''
val_host_os_pending_docker=''
val_host_os_last_patched_at=''
val_host_os_apt_cache_age_days=''
val_host_os_lts_eol_date=''
val_host_os_docker_held=''
val_host_os_tpm2_luks_active=''

reset_metrics() {
    val_os_family=''
    val_ssd_model=''
    val_nvme_wear=''
    val_nvme_spare=''
    val_nvme_media_errors=''
    val_nvme_unsafe_shutdowns=''
    val_nvme_temp_c_max=''
    val_nvme_endurance_yrs=''
    val_usb_backup_wear=''
    val_hours_since_backup=''
    val_backup_enabled=false
    val_disk_used_pct=''
    val_disk_used_bytes=''
    val_disk_total_bytes=''
    val_cpu_temp_c_max=''
    val_cpu_throttle_count=''
    val_nic_speed_mbps=''
    val_nic_rx_tx_errors=''
    val_nic_rx_dropped=''
    val_nic_carrier_changes=''
    val_ntp_offset_ms=''
    val_ntp_synced=false
    val_inode_used_pct=''
    val_inode_used_count=''
    val_inode_total_count=''
    val_max_flat_dir_entries=''
    val_backup_last_verified_at=''
    val_backup_verify_passed=''
    val_backup_verify_message=''
    val_host_watchdog_active=false
    val_host_arch=''
    val_host_cpu_model=''
    val_host_cpu_cores=''
    val_host_mem_total_bytes=''
    val_host_shm_bytes=''
    val_usb_backup_mode=''
    val_usb_backup_target_label=''
    val_usb_backup_timer_enabled=''
    val_usb_backup_timer_active=''
    val_usb_backup_timer_paused_maint=''
    val_usb_backup_timer_warning=''
    val_host_boot_free_bytes=''
    val_host_boot_used_pct=''
    val_host_os_reboot_required=''
    val_host_os_pending_sec=''
    val_host_os_pending_total=''
    val_host_os_pending_docker=''
    val_host_os_last_patched_at=''
    val_host_os_apt_cache_age_days=''
    val_host_os_lts_eol_date=''
    val_host_os_docker_held=''
    val_host_os_tpm2_luks_active=''
}

collect_host_hardware() {
    val_host_arch=$(uname -m 2>/dev/null || true)
    if [[ -r /proc/cpuinfo ]]; then
        val_host_cpu_model=$(awk -F: '
            /^[[:space:]]*(model name|Model|Hardware)[[:space:]]*:/ {
                v = $2
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                gsub(/[[:space:]]+/, " ", v)
                if (length(v) > 0) {
                    print substr(v, 1, 120)
                    exit
                }
            }
        ' /proc/cpuinfo 2>/dev/null || true)
    fi
    if command -v nproc >/dev/null 2>&1; then
        val_host_cpu_cores=$(nproc 2>/dev/null | tr -d '[:space:]' || true)
    elif [[ -r /proc/cpuinfo ]]; then
        val_host_cpu_cores=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)
    fi
    if [[ -r /proc/meminfo ]]; then
        val_host_mem_total_bytes=$(awk '/^MemTotal:[[:space:]]+[0-9]+/ { printf "%.0f", ($2 + 0) * 1024; exit }' /proc/meminfo 2>/dev/null || true)
    fi
    if [[ -d /dev/shm ]]; then
        val_host_shm_bytes=$(run_with_timeout 3 df -B1 --output=size /dev/shm 2>/dev/null | awk 'NR==2 && $1 ~ /^[0-9]+$/ { print $1 }' || true)
    fi
}

collect_os_family() {
    local pretty='' name='' ver=''
    if [[ -r $os_release_file ]]; then
        pretty=$(awk -F= '$1 == "PRETTY_NAME" { v = substr($0, index($0, "=") + 1); gsub(/^"|"$/, "", v); print v; exit }' "$os_release_file" 2>/dev/null | tr -d '\r' || true)
        if [[ -n $pretty ]]; then
            val_os_family=$pretty
            return 0
        fi
        name=$(awk -F= '$1 == "NAME" { v = substr($0, index($0, "=") + 1); gsub(/^"|"$/, "", v); print v; exit }' "$os_release_file" 2>/dev/null | tr -d '\r' || true)
        ver=$(awk -F= '$1 == "VERSION_ID" { v = substr($0, index($0, "=") + 1); gsub(/^"|"$/, "", v); print v; exit }' "$os_release_file" 2>/dev/null | tr -d '\r' || true)
        if [[ -n $name ]]; then
            val_os_family="${name}${ver:+ $ver}"
            return 0
        fi
    fi
    val_os_family=$(uname -sr 2>/dev/null || printf 'Linux')
}

resolve_target_disk_path() {
    if [[ -n ${OSCAR_HOST_HEALTH_DISK_PATH:-} && -d ${OSCAR_HOST_HEALTH_DISK_PATH} ]]; then
        printf '%s' "$OSCAR_HOST_HEALTH_DISK_PATH"
        return 0
    fi
    local archive_dir
    archive_dir=$(env_file_value "$script_dir/.env" OSCAR_ARCHIVE_DIR '')
    if [[ -n $archive_dir ]]; then
        if [[ $archive_dir != /* ]]; then
            archive_dir="$script_dir/$archive_dir"
        fi
        if [[ -d $archive_dir ]]; then
            printf '%s' "$archive_dir"
            return 0
        fi
    fi
    if [[ -d $script_dir ]]; then
        printf '%s' "$script_dir"
    else
        printf '/'
    fi
}

collect_disk_usage() {
    local target_path df_line total_b used_b
    target_path=$(resolve_target_disk_path)
    df_line=$(run_with_timeout 5 df -B1 --output=size,used "$target_path" 2>/dev/null | awk 'NR==2 { print $1, $2 }' || true)
    if [[ -z $df_line ]]; then
        df_line=$(run_with_timeout 5 df -P -k "$target_path" 2>/dev/null | awk 'NR==2 { printf "%.0f %.0f\n", ($2 + 0) * 1024, ($3 + 0) * 1024 }' || true)
    fi
    if [[ -n $df_line ]]; then
        read -r total_b used_b <<<"$df_line"
        if [[ $total_b =~ ^[0-9]+$ && $used_b =~ ^[0-9]+$ && $total_b -gt 0 ]]; then
            val_disk_total_bytes=$total_b
            val_disk_used_bytes=$used_b
            val_disk_used_pct=$(awk -v u="$used_b" -v t="$total_b" 'BEGIN {
                p = (u / t) * 100.0
                if (p < 0) p = 0
                if (p > 100) p = 100
                printf "%.1f", p
            }')
        fi
    fi
}

collect_inode_usage() {
    local -a paths=()
    local p target_path
    if [[ -n ${OSCAR_HOST_HEALTH_INODE_PATHS:-} ]]; then
        IFS=':' read -r -a paths <<<"$OSCAR_HOST_HEALTH_INODE_PATHS"
    else
        target_path=$(resolve_target_disk_path)
        paths+=("$target_path" "/var/lib/docker" "/")
    fi

    local best_pct='' best_used='' best_total=''
    local -A seen_paths=()
    local df_i_line total_i used_i pct_i
    for p in "${paths[@]}"; do
        [[ -n $p && -d $p ]] || continue
        [[ -z ${seen_paths[$p]:-} ]] || continue
        seen_paths[$p]=1
        df_i_line=$(run_with_timeout 5 df -P -i "$p" 2>/dev/null | awk 'NR==2 { print $2, $3 }' || true)
        [[ -n $df_i_line ]] || continue
        read -r total_i used_i <<<"$df_i_line"
        if [[ $total_i =~ ^[0-9]+$ && $used_i =~ ^[0-9]+$ && $total_i -gt 0 ]]; then
            pct_i=$(awk -v u="$used_i" -v t="$total_i" 'BEGIN {
                p = (u / t) * 100.0
                if (p < 0) p = 0
                if (p > 100) p = 100
                printf "%.1f", p
            }')
            if [[ -z $best_pct ]] || awk -v a="$pct_i" -v b="$best_pct" -v ua="$used_i" -v ub="${best_used:-0}" 'BEGIN {
                exit !((a + 0.0) > (b + 0.0) || ((a + 0.0) == (b + 0.0) && (ua + 0) > (ub + 0)))
            }'; then
                best_pct=$pct_i
                best_used=$used_i
                best_total=$total_i
            fi
        fi
    done

    if [[ -n $best_pct ]]; then
        val_inode_used_pct=$best_pct
        val_inode_used_count=$best_used
        val_inode_total_count=$best_total
    fi
}

collect_max_flat_dir_entries() {
    # O(1)-safe flat-directory high-water probe (never crawls millions of files):
    # - Uses O_NOFOLLOW strictly on the 5 OSCAR bucket roots.
    # - For huge ext4 flat directories (st_size > 256 KiB), emits an O(1) lower-bound
    #   estimate from directory inode size (st_size // 64) with zero readdir() slab churn.
    # - For small/sharded directories (st_size <= 256 KiB), bounds scandir() at 5001 entries.
    local state_dir=${OSCAR_HOST_HEALTH_STATE_DIR:-/var/lib/docker/volumes/oscar_oscar_state/_data}
    [[ -d $state_dir && ! -L $state_dir && -r $state_dir ]] || return 0
    command -v python3 >/dev/null 2>&1 || return 0

    local count_out py_probe
    read -r -d '' py_probe <<'PY' || true
import os, sys

root = sys.argv[1]
rel_dirs = (
    ("files", "videos", "retained-media", "v1", "events"),
    ("files", "videos", "retained-media", "v2", "events"),
    ("files", "dailyfiles"),
    ("files", "adjudication"),
    ("files", "reports"),
)
SIZE_FAST_ESTIMATE_BYTES = 262144
SCANDIR_CAP = 5001


def open_rel_dir(base_path, parts):
    fd = os.open(base_path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for part in parts:
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = nxt
        return fd
    except Exception:
        os.close(fd)
        raise


max_entries = None
for parts in rel_dirs:
    dfd = -1
    try:
        dfd = open_rel_dir(root, parts)
        st = os.fstat(dfd)
        if st.st_size > SIZE_FAST_ESTIMATE_BYTES:
            est = max(5000, st.st_size // 64)
        else:
            est = 0
            with os.scandir(dfd) as it:
                for _ in it:
                    est += 1
                    if est >= SCANDIR_CAP:
                        break
        if max_entries is None or est > max_entries:
            max_entries = est
    except OSError:
        continue
    finally:
        if dfd != -1:
            try:
                os.close(dfd)
            except OSError:
                pass

if max_entries is not None:
    print(max_entries)
PY
    count_out=$(run_with_timeout 5 python3 -c "$py_probe" "$state_dir" 2>/dev/null || true)
    if [[ $count_out =~ ^[0-9]+$ ]]; then
        val_max_flat_dir_entries=$count_out
    fi
}

collect_watchdog_status() {
    local watchdog_dev=${OSCAR_HOST_HEALTH_WATCHDOG_DEV:-/dev/watchdog}
    local sysconf_dir=${OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR:-/etc/systemd/system.conf.d}
    val_host_watchdog_active=false

    [[ -e $watchdog_dev || -e "${watchdog_dev}0" ]] || return 0

    local dropin="$sysconf_dir/oscar-watchdog.conf"
    if [[ -f $dropin && ! -L $dropin && -r $dropin ]] &&
       grep -Eq '^[[:space:]]*RuntimeWatchdogSec=[1-9]' "$dropin" 2>/dev/null; then
        val_host_watchdog_active=true
        return 0
    fi
    if [[ -z ${OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR:-} && -f /etc/systemd/system.conf && -r /etc/systemd/system.conf ]] &&
       grep -Eq '^[[:space:]]*RuntimeWatchdogSec=[1-9]' /etc/systemd/system.conf 2>/dev/null; then
        val_host_watchdog_active=true
        return 0
    fi
    if [[ -z ${OSCAR_HOST_HEALTH_WATCHDOG_DEV:-} && -z ${OSCAR_HOST_HEALTH_SYSTEMD_CONF_DIR:-} ]] &&
       command -v systemctl >/dev/null 2>&1; then
        local wd_val
        wd_val=$(run_with_timeout 3 systemctl show --property=RuntimeWatchdogUSec --value 2>/dev/null | tr -d '[:space:]' || true)
        if [[ -n $wd_val && $wd_val != "0" && $wd_val != "0us" && $wd_val != "off" && $wd_val != "infinity" ]]; then
            val_host_watchdog_active=true
        fi
    fi
}

resolve_backing_disk_device() {
    local path=$1 src='' disk_name=''
    if command -v findmnt >/dev/null 2>&1; then
        src=$(run_with_timeout 3 findmnt -no SOURCE --target "$path" 2>/dev/null | head -n1 || true)
    fi
    if [[ -z $src ]]; then
        src=$(run_with_timeout 3 df -P "$path" 2>/dev/null | awk 'NR==2 { print $1 }' || true)
    fi
    [[ $src == /dev/* ]] || return 1
    if command -v lsblk >/dev/null 2>&1; then
        disk_name=$(run_with_timeout 3 lsblk -s -no NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" { print $1; exit }' || true)
        if [[ -n $disk_name && -b "/dev/$disk_name" ]]; then
            printf '/dev/%s' "$disk_name"
            return 0
        fi
    fi
    # Strip trailing partition suffix for standard nvme/sd/vd names
    local base=${src#/dev/}
    if [[ $base =~ ^(nvme[0-9]+n[0-9]+)p[0-9]+$ ]]; then
        base=${BASH_REMATCH[1]}
    elif [[ $base =~ ^([sv]d[a-z]+)[0-9]+$ ]]; then
        base=${BASH_REMATCH[1]}
    fi
    if [[ -b "/dev/$base" ]]; then
        printf '/dev/%s' "$base"
        return 0
    fi
    return 1
}

parse_nvme_smart_json() {
    local smart_json=$1 ctrl_json=${2:-}
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$smart_json" "$ctrl_json" <<'PY' 2>/dev/null || true
import json, sys

def safe_load(raw):
    if not raw or not raw.strip():
        return {}
    try:
        d = json.loads(raw)
        return d if isinstance(d, dict) else {}
    except Exception:
        return {}

s = safe_load(sys.argv[1])
c = safe_load(sys.argv[2])

model = ""
for k in ("mn", "model_number", "model_name"):
    v = c.get(k) or s.get(k)
    if isinstance(v, str) and v.strip():
        model = " ".join(v.strip().split())
        break

wear = s.get("percent_used")
if wear is None:
    wear = s.get("percentage_used")
spare = s.get("avail_spare")
if spare is None:
    spare = s.get("available_spare")
media = s.get("media_errors")
unsafe = s.get("unsafe_shutdowns")
poh = s.get("power_on_hours")

temps = []
def add_temp(v):
    if isinstance(v, (int, float)):
        t = float(v)
        if t >= 200.0:
            t = t - 273.15
        if -40.0 <= t <= 150.0:
            temps.append(t)

add_temp(s.get("temperature"))
for idx in range(1, 9):
    add_temp(s.get(f"temperature_sensor_{idx}"))
temp_max = round(max(temps), 1) if temps else None

endurance = None
if isinstance(wear, (int, float)):
    if wear >= 100:
        endurance = 0.0
    elif wear > 0 and isinstance(poh, (int, float)) and poh > 0:
        endurance = min(round(((100.0 - float(wear)) / float(wear)) * (float(poh) / 8760.0), 1), 99.9)

def fmt_num(v):
    return "" if not isinstance(v, (int, float)) else str(v)

def fmt_int(v):
    return "" if not isinstance(v, (int, float)) else str(int(v))

print("model=" + model.replace("\r", " ").replace("\n", " "))
print("wear=" + fmt_num(wear))
print("spare=" + fmt_num(spare))
print("media=" + fmt_int(media))
print("unsafe=" + fmt_int(unsafe))
print("temp=" + fmt_num(temp_max))
print("endurance=" + fmt_num(endurance))
PY
        return 0
    fi

    # Fallback pure-awk parser when python3 is not installed
    local model='' wear='' spare='' media='' unsafe='' temp='' poh='' endurance=''
    if [[ -n $ctrl_json ]]; then
        model=$(printf '%s\n' "$ctrl_json" | sed -nE 's/.*"mn"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]]\+/ /g')
    fi
    wear=$(printf '%s\n' "$smart_json" | sed -nE 's/.*"(percent_used|percentage_used)"[[:space:]]*:[[:space:]]*([0-9]+(\.[0-9]+)?).*/\2/p' | head -n1)
    spare=$(printf '%s\n' "$smart_json" | sed -nE 's/.*"(avail_spare|available_spare)"[[:space:]]*:[[:space:]]*([0-9]+(\.[0-9]+)?).*/\2/p' | head -n1)
    media=$(printf '%s\n' "$smart_json" | sed -nE 's/.*"media_errors"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' | head -n1)
    unsafe=$(printf '%s\n' "$smart_json" | sed -nE 's/.*"unsafe_shutdowns"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' | head -n1)
    temp=$(printf '%s\n' "$smart_json" | sed -nE 's/.*"temperature"[[:space:]]*:[[:space:]]*([0-9]+(\.[0-9]+)?).*/\1/p' | head -n1)
    poh=$(printf '%s\n' "$smart_json" | sed -nE 's/.*"power_on_hours"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' | head -n1)
    if [[ $temp =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        temp=$(awk -v t="$temp" 'BEGIN { if (t >= 200) t = t - 273.15; if (t >= -40 && t <= 150) printf "%.1f", t }')
    else
        temp=''
    fi
    if [[ $wear =~ ^[0-9]+(\.[0-9]+)?$ && $poh =~ ^[0-9]+$ && $poh -gt 0 ]]; then
        endurance=$(awk -v w="$wear" -v h="$poh" 'BEGIN {
            if (w >= 100) { printf "0.0" }
            else if (w > 0) {
                y = ((100.0 - w) / w) * (h / 8760.0)
                if (y > 99.9) y = 99.9
                printf "%.1f", y
            }
        }')
    fi
    printf 'model=%s\nwear=%s\nspare=%s\nmedia=%s\nunsafe=%s\ntemp=%s\nendurance=%s\n' \
        "$model" "$wear" "$spare" "$media" "$unsafe" "$temp" "$endurance"
}

parse_smartctl_json() {
    local raw_json=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$raw_json" <<'PY' 2>/dev/null || true
import json, sys

try:
    d = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)
if not isinstance(d, dict):
    sys.exit(0)

model = ""
for k in ("model_name", "scsi_model_name"):
    v = d.get(k)
    if isinstance(v, str) and v.strip():
        model = " ".join(v.strip().split())
        break

wear = spare = media = unsafe = temp_max = endurance = poh = None

nvme = d.get("nvme_smart_health_information_log")
if isinstance(nvme, dict):
    wear = nvme.get("percentage_used")
    spare = nvme.get("available_spare")
    media = nvme.get("media_errors")
    unsafe = nvme.get("unsafe_shutdowns")
    poh = nvme.get("power_on_hours")
    temps = []
    t = nvme.get("temperature")
    if isinstance(t, (int, float)) and -40 <= t <= 150:
        temps.append(float(t))
    for st in (nvme.get("temperature_sensors") or []):
        if isinstance(st, (int, float)) and -40 <= st <= 150:
            temps.append(float(st))
    if temps:
        temp_max = round(max(temps), 1)
else:
    temp_obj = d.get("temperature")
    if isinstance(temp_obj, dict) and isinstance(temp_obj.get("current"), (int, float)):
        ct = float(temp_obj["current"])
        if -40 <= ct <= 150:
            temp_max = round(ct, 1)
    poh_obj = d.get("power_on_time")
    if isinstance(poh_obj, dict) and isinstance(poh_obj.get("hours"), (int, float)):
        poh = float(poh_obj["hours"])
    ata = (d.get("ata_smart_attributes") or {}).get("table") or []
    media_acc = 0
    saw_media = False
    for attr in ata:
        if not isinstance(attr, dict):
            continue
        aid = attr.get("id")
        name = str(attr.get("name") or "")
        val = attr.get("value")
        raw_v = (attr.get("raw") or {}).get("value")
        if aid in (231, 233, 202, 177) and wear is None:
            if "Used" in name and isinstance(raw_v, (int, float)) and 0 <= raw_v <= 100:
                wear = float(raw_v)
            elif isinstance(val, (int, float)) and 0 <= val <= 100:
                wear = float(100 - val)
        elif aid in (187, 198) and isinstance(raw_v, (int, float)):
            media_acc += int(raw_v)
            saw_media = True
        elif aid == 192 and isinstance(raw_v, (int, float)) and unsafe is None:
            unsafe = int(raw_v)
    if saw_media:
        media = media_acc

if isinstance(wear, (int, float)):
    if wear >= 100:
        endurance = 0.0
    elif wear > 0 and isinstance(poh, (int, float)) and poh > 0:
        endurance = min(round(((100.0 - float(wear)) / float(wear)) * (float(poh) / 8760.0), 1), 99.9)

def fmt_num(v):
    return "" if not isinstance(v, (int, float)) else str(v)

def fmt_int(v):
    return "" if not isinstance(v, (int, float)) else str(int(v))

print("model=" + model.replace("\r", " ").replace("\n", " "))
print("wear=" + fmt_num(wear))
print("spare=" + fmt_num(spare))
print("media=" + fmt_int(media))
print("unsafe=" + fmt_int(unsafe))
print("temp=" + fmt_num(temp_max))
print("endurance=" + fmt_num(endurance))
PY
    fi
}

probe_device_smart() {
    local dev=$1
    local smart_out='' ctrl_out='' parsed=''
    if command -v nvme >/dev/null 2>&1 && [[ $dev == *nvme* || ( -n ${OSCAR_HOST_HEALTH_NVME_DEVICE:-} && $dev == "$OSCAR_HOST_HEALTH_NVME_DEVICE" ) || ( -n ${OSCAR_HOST_HEALTH_USB_DEVICE:-} && $dev == "$OSCAR_HOST_HEALTH_USB_DEVICE" ) ]]; then
        smart_out=$(run_with_timeout 5 nvme smart-log "$dev" -o json 2>/dev/null || true)
        if [[ $smart_out == *'{'* ]]; then
            ctrl_out=$(run_with_timeout 5 nvme id-ctrl "$dev" -o json 2>/dev/null || true)
            parsed=$(parse_nvme_smart_json "$smart_out" "$ctrl_out")
            if [[ -n $parsed ]]; then
                printf '%s\n' "$parsed"
                return 0
            fi
        fi
    fi
    if command -v smartctl >/dev/null 2>&1; then
        smart_out=$(run_with_timeout 5 smartctl -A -i -H -j "$dev" 2>/dev/null || true)
        if [[ $smart_out == *'{'* ]]; then
            parsed=$(parse_smartctl_json "$smart_out")
            if [[ -n $parsed ]]; then
                printf '%s\n' "$parsed"
                return 0
            fi
        fi
    fi
    return 1
}

collect_nvme_smart() {
    local dev=${OSCAR_HOST_HEALTH_NVME_DEVICE:-} target_path parsed='' line k v
    if [[ -z $dev ]]; then
        target_path=$(resolve_target_disk_path)
        dev=$(resolve_backing_disk_device "$target_path" 2>/dev/null || true)
    fi
    if [[ -z $dev ]]; then
        return 0
    fi
    local dev_base=${dev#/dev/}
    if [[ -r "/sys/block/$dev_base/device/model" ]]; then
        val_ssd_model=$(tr -d '\r\n' <"/sys/block/$dev_base/device/model" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]]\+/ /g' || true)
    fi
    if parsed=$(probe_device_smart "$dev"); then
        while IFS= read -r line; do
            [[ $line == *=* ]] || continue
            k=${line%%=*}
            v=${line#*=}
            [[ -n $v ]] || continue
            case "$k" in
                model) val_ssd_model=$v ;;
                wear) val_nvme_wear=$v ;;
                spare) val_nvme_spare=$v ;;
                media) val_nvme_media_errors=$v ;;
                unsafe) val_nvme_unsafe_shutdowns=$v ;;
                temp) val_nvme_temp_c_max=$v ;;
                endurance) val_nvme_endurance_yrs=$v ;;
            esac
        done <<<"$parsed"
    fi
}

compute_hours_since_iso() {
    local iso=$1 now_epoch snap_epoch
    [[ -n $iso ]] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$iso" <<'PY' 2>/dev/null || return 1
import datetime, sys
raw = sys.argv[1].strip()
if raw.endswith("Z"):
    raw = raw[:-1] + "+00:00"
dt = datetime.datetime.fromisoformat(raw)
if dt.tzinfo is None:
    dt = dt.replace(tzinfo=datetime.timezone.utc)
now = datetime.datetime.now(datetime.timezone.utc)
hrs = max(0.0, (now - dt).total_seconds() / 3600.0)
print(f"{hrs:.2f}")
PY
        return 0
    fi
    now_epoch=$(date -u +%s)
    snap_epoch=$(date -u -d "$iso" +%s 2>/dev/null) || return 1
    awk -v now="$now_epoch" -v snap="$snap_epoch" 'BEGIN {
        d = (now - snap) / 3600.0
        if (d < 0) d = 0
        printf "%.2f", d
    }'
}

extract_snapshot_timestamp() {
    local epoch_file=$1
    [[ -f $epoch_file && ! -L $epoch_file && -r $epoch_file ]] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$epoch_file" <<'PY' 2>/dev/null || return 1
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
if isinstance(d, dict):
    for key in ("verifiedAt", "createdAt", "completedAt", "updatedAt"):
        v = d.get(key)
        if isinstance(v, str) and v.strip():
            print(v.strip())
            break
PY
        return 0
    fi
    sed -nE 's/.*"(verifiedAt|createdAt|completedAt)"[[:space:]]*:[[:space:]]*"([^"]+)".*/\2/p' "$epoch_file" 2>/dev/null | head -n1
}

collect_usb_backup_health() {
    local usb_mode='' usb_mount='' usb_uuid='' single_mode=''
    local snap_id='' epoch_file='' last_snap_cache='' snap_ts=''
    local usb_dev='' parsed='' p_model='' p_wear='' _rest=''

    single_mode=$(env_file_value "$script_dir/.env" OSCAR_BACKUP_MODE 'disabled')
    if [[ $single_mode == single ]]; then
        val_backup_enabled=true
        val_usb_backup_mode='single'
    fi

    if [[ -f $usb_backup_config && ! -L $usb_backup_config && -r $usb_backup_config ]]; then
        usb_mode=$(env_file_value "$usb_backup_config" USB_BACKUP_MODE 'disabled')
        usb_mount=$(env_file_value "$usb_backup_config" USB_BACKUP_MOUNT '')
        usb_uuid=$(env_file_value "$usb_backup_config" USB_BACKUP_FS_UUID '')
        local usb_label=''
        usb_label=$(env_file_value "$usb_backup_config" USB_BACKUP_LABEL '')
        case "$usb_mode" in
            continual|occasional)
                val_backup_enabled=true
                val_usb_backup_mode=$usb_mode
                ;;
        esac
        if [[ -n $usb_label ]]; then
            val_usb_backup_target_label=$usb_label
        elif [[ -n $usb_mount ]]; then
            val_usb_backup_target_label=$(basename "$usb_mount")
        fi

        if [[ -n $usb_mount && -d "$usb_mount/OSCAR-Backup" && ! -L "$usb_mount/OSCAR-Backup" ]]; then
            local latest_file="$usb_mount/OSCAR-Backup/LATEST"
            if [[ -f $latest_file && ! -L $latest_file && -r $latest_file ]]; then
                snap_id=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$latest_file" 2>/dev/null | tr -d '\r' || true)
                if [[ $snap_id =~ ^[A-Za-z0-9._-]+$ && $snap_id != *..* ]]; then
                    epoch_file="$usb_mount/OSCAR-Backup/snapshots/$snap_id/epoch.json"
                    snap_ts=$(extract_snapshot_timestamp "$epoch_file" 2>/dev/null || true)
                fi
            fi
        fi

        if [[ -z $snap_ts ]]; then
            last_snap_cache="$(dirname "$usb_backup_config")/usb-backup-last-snapshot.json"
            snap_ts=$(extract_snapshot_timestamp "$last_snap_cache" 2>/dev/null || true)
        fi

        if [[ -n $snap_ts ]]; then
            val_hours_since_backup=$(compute_hours_since_iso "$snap_ts" 2>/dev/null || true)
        fi

        # Check continual-backup systemd timer liveness (read-only) so a stuck
        # enabled-but-inactive timer outside an active maintenance window surfaces immediately.
        if [[ $val_usb_backup_mode == continual && $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
            if systemctl --no-ask-password is-enabled --quiet oscar-continual-backup.timer 2>/dev/null; then
                val_usb_backup_timer_enabled=true
            else
                val_usb_backup_timer_enabled=false
            fi
            if systemctl --no-ask-password is-active --quiet oscar-continual-backup.timer 2>/dev/null; then
                val_usb_backup_timer_active=true
            else
                val_usb_backup_timer_active=false
            fi
            local maint_active=false
            if declare -F oscar_maintenance_timer_pause_is_active >/dev/null 2>&1 && \
               oscar_maintenance_timer_pause_is_active; then
                maint_active=true
            fi
            if [[ $maint_active == false ]]; then
                local dep_id_hh='' lock_file_hh=''
                dep_id_hh=$(env_file_value "$script_dir/.env" OSCAR_DEPLOYMENT_ID '')
                if [[ -n $dep_id_hh && $dep_id_hh =~ ^[A-Za-z0-9._-]+$ ]]; then
                    lock_file_hh="${OSCAR_STORAGE_LOCK_DIR:-/run/lock/oscar-storage}/${dep_id_hh}.lock"
                    if [[ -f $lock_file_hh && ! -L $lock_file_hh ]] && command -v flock >/dev/null 2>&1; then
                        if ! ( exec 9<"$lock_file_hh" && flock -n 9 ) 2>/dev/null; then
                            maint_active=true
                        fi
                    fi
                fi
            fi
            val_usb_backup_timer_paused_maint=$maint_active
            if [[ $val_usb_backup_timer_enabled == true && $val_usb_backup_timer_active == false && $val_usb_backup_timer_paused_maint == false ]]; then
                val_usb_backup_timer_warning="oscar-continual-backup.timer is enabled but inactive outside an active maintenance window (run 'sudo systemctl start oscar-continual-backup.timer' or verify oscar-usb-backup-status.timer self-healing)."
            fi
        fi
    fi

    # Closed-loop backup verification receipt (last-verify.json)
    local -a verify_candidates=()
    [[ -n ${OSCAR_HOST_HEALTH_BACKUP_VERIFY_FILE:-} ]] && verify_candidates+=("$OSCAR_HOST_HEALTH_BACKUP_VERIFY_FILE")
    [[ -n $usb_mount && ! -L "$usb_mount/OSCAR-Backup" ]] && verify_candidates+=("$usb_mount/OSCAR-Backup/last-verify.json")
    verify_candidates+=("$(dirname "$usb_backup_config")/usb-backup-last-verify.json")
    local vfile='' vparsed='' vk='' vv='' vline=''
    for vfile in "${verify_candidates[@]}"; do
        [[ -n $vfile && -f $vfile && ! -L $vfile && -r $vfile ]] || continue
        local vsz
        vsz=$(stat -c '%s' "$vfile" 2>/dev/null || echo 999999)
        [[ $vsz =~ ^[0-9]+$ && $vsz -gt 0 && $vsz -le 65536 ]] || continue
        if command -v python3 >/dev/null 2>&1; then
            vparsed=$(python3 - "$vfile" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
if not isinstance(d, dict):
    sys.exit(0)
ts = d.get("verifiedAt")
passed = d.get("passed")
msg = d.get("message")
snap = d.get("snapshotId")
if isinstance(ts, str) and ts.strip():
    print("verifiedAt=" + ts.strip().replace("\r", "").replace("\n", " "))
if isinstance(passed, bool):
    print("passed=" + ("true" if passed else "false"))
if isinstance(msg, str) and msg.strip():
    print("message=" + msg.strip().replace("\r", "").replace("\n", " "))
elif isinstance(snap, str) and snap.strip():
    print("message=Snapshot " + snap.strip().replace("\r", "").replace("\n", " "))
PY
)
        else
            local v_ts v_pass v_msg
            v_ts=$(sed -nE 's/.*"verifiedAt"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$vfile" 2>/dev/null | head -n1 || true)
            v_pass=$(sed -nE 's/.*"passed"[[:space:]]*:[[:space:]]*(true|false).*/\1/p' "$vfile" 2>/dev/null | head -n1 || true)
            v_msg=$(sed -nE 's/.*"message"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' "$vfile" 2>/dev/null | head -n1 || true)
            vparsed=$(printf 'verifiedAt=%s\npassed=%s\nmessage=%s\n' "$v_ts" "$v_pass" "$v_msg")
        fi
        if [[ -n $vparsed ]]; then
            while IFS= read -r vline; do
                [[ $vline == *=* ]] || continue
                vk=${vline%%=*}
                vv=${vline#*=}
                case "$vk" in
                    verifiedAt) val_backup_last_verified_at=$vv ;;
                    passed) val_backup_verify_passed=$vv ;;
                    message) val_backup_verify_message=$vv ;;
                esac
            done <<<"$vparsed"
            if [[ -n $val_backup_last_verified_at || -n $val_backup_verify_passed ]]; then
                break
            fi
        fi
    done

    usb_dev=${OSCAR_HOST_HEALTH_USB_DEVICE:-}
    if [[ -z $usb_dev && -n $usb_uuid && $val_backup_enabled == true ]] && command -v blkid >/dev/null 2>&1; then
        local part_dev
        part_dev=$(run_with_timeout 3 blkid -U "$usb_uuid" 2>/dev/null || true)
        if [[ -n $part_dev && -b $part_dev ]] && command -v lsblk >/dev/null 2>&1; then
            local disk_name
            disk_name=$(run_with_timeout 3 lsblk -s -no NAME,TYPE "$part_dev" 2>/dev/null | awk '$2 == "disk" { print $1; exit }' || true)
            if [[ -n $disk_name && -b "/dev/$disk_name" ]]; then
                usb_dev="/dev/$disk_name"
            fi
        fi
    fi
    if [[ -n $usb_dev ]]; then
        if parsed=$(probe_device_smart "$usb_dev"); then
            local line k v
            while IFS= read -r line; do
                [[ $line == *=* ]] || continue
                k=${line%%=*}
                v=${line#*=}
                if [[ $k == wear && -n $v ]]; then
                    val_usb_backup_wear=$v
                    break
                fi
            done <<<"$parsed"
        fi
    fi
}

collect_cpu_thermal() {
    local max_temp='' raw_t temp_c f
    local core_sum=0 pkg_max=0 saw_throttle=false cnt

    shopt -s nullglob
    for f in "$sysfs_thermal_root"/thermal_zone*/temp "$sysfs_hwmon_root"/hwmon*/temp*_input; do
        [[ -r $f ]] || continue
        raw_t=$(cat "$f" 2>/dev/null | tr -d '[:space:]' || true)
        [[ $raw_t =~ ^-?[0-9]+$ ]] || continue
        temp_c=$(awk -v r="$raw_t" 'BEGIN {
            c = r / 1000.0
            if (c >= -40.0 && c <= 150.0) printf "%.1f", c
        }')
        [[ -n $temp_c ]] || continue
        if [[ -z $max_temp ]] || awk -v a="$temp_c" -v b="$max_temp" 'BEGIN { exit !(a > b) }'; then
            max_temp=$temp_c
        fi
    done

    for f in "$sysfs_cpu_root"/cpu*/thermal_throttle/core_throttle_count; do
        [[ -r $f ]] || continue
        cnt=$(cat "$f" 2>/dev/null | tr -d '[:space:]' || true)
        [[ $cnt =~ ^[0-9]+$ ]] || continue
        saw_throttle=true
        core_sum=$((core_sum + 10#$cnt))
    done

    for f in "$sysfs_cpu_root"/cpu*/thermal_throttle/package_throttle_count; do
        [[ -r $f ]] || continue
        cnt=$(cat "$f" 2>/dev/null | tr -d '[:space:]' || true)
        [[ $cnt =~ ^[0-9]+$ ]] || continue
        saw_throttle=true
        if ((10#$cnt > pkg_max)); then
            pkg_max=$((10#$cnt))
        fi
    done
    shopt -u nullglob

    val_cpu_temp_c_max=$max_temp
    if [[ $saw_throttle == true ]]; then
        if ((core_sum >= pkg_max)); then
            val_cpu_throttle_count=$core_sum
        else
            val_cpu_throttle_count=$pkg_max
        fi
    fi
}

resolve_primary_nic() {
    if [[ -n ${OSCAR_HOST_HEALTH_NIC:-} ]]; then
        printf '%s' "$OSCAR_HOST_HEALTH_NIC"
        return 0
    fi
    local iface=''
    if command -v ip >/dev/null 2>&1; then
        iface=$(run_with_timeout 3 ip -o route show default 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }' || true)
        if [[ -n $iface && -d "$sysfs_net_root/$iface" ]]; then
            printf '%s' "$iface"
            return 0
        fi
    fi
    local d name state fallback=''
    shopt -s nullglob
    for d in "$sysfs_net_root"/*; do
        [[ -d $d ]] || continue
        name=$(basename "$d")
        case "$name" in
            lo|docker*|br-*|veth*|virbr*|tailscale*|wg*|tun*|tap*) continue ;;
        esac
        state=$(cat "$d/operstate" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ $state == up ]]; then
            shopt -u nullglob
            printf '%s' "$name"
            return 0
        fi
        [[ -n $fallback ]] || fallback=$name
    done
    shopt -u nullglob
    [[ -n $fallback ]] && printf '%s' "$fallback"
}

collect_nic_stats() {
    local iface net_dir spd rx_err tx_err rx_drop carrier
    iface=$(resolve_primary_nic || true)
    [[ -n $iface ]] || return 0
    net_dir="$sysfs_net_root/$iface"
    [[ -d $net_dir ]] || return 0

    if [[ -r "$net_dir/speed" ]]; then
        spd=$(cat "$net_dir/speed" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ $spd =~ ^[0-9]+$ ]] && ((10#$spd > 0)); then
            val_nic_speed_mbps=$((10#$spd))
        fi
    fi
    if [[ -r "$net_dir/statistics/rx_errors" && -r "$net_dir/statistics/tx_errors" ]]; then
        rx_err=$(cat "$net_dir/statistics/rx_errors" 2>/dev/null | tr -d '[:space:]' || true)
        tx_err=$(cat "$net_dir/statistics/tx_errors" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ $rx_err =~ ^[0-9]+$ && $tx_err =~ ^[0-9]+$ ]]; then
            val_nic_rx_tx_errors=$((10#$rx_err + 10#$tx_err))
        fi
    fi
    if [[ -r "$net_dir/statistics/rx_dropped" ]]; then
        rx_drop=$(cat "$net_dir/statistics/rx_dropped" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ $rx_drop =~ ^[0-9]+$ ]]; then
            val_nic_rx_dropped=$((10#$rx_drop))
        fi
    fi
    if [[ -r "$net_dir/carrier_changes" ]]; then
        carrier=$(cat "$net_dir/carrier_changes" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ $carrier =~ ^[0-9]+$ ]]; then
            val_nic_carrier_changes=$((10#$carrier))
        fi
    fi
}

collect_ntp_sync() {
    local out='' offset_sec='' leap='' refid='' synced=''
    if command -v chronyc >/dev/null 2>&1; then
        out=$(run_with_timeout 3 chronyc tracking 2>/dev/null || true)
        if [[ -n $out ]]; then
            offset_sec=$(printf '%s\n' "$out" | awk -F: '/^[[:space:]]*Last offset[[:space:]]*:/ {
                v = $2; gsub(/^[[:space:]]+/, "", v); split(v, a, /[[:space:]]+/); print a[1]; exit
            }')
            if [[ -z $offset_sec ]]; then
                offset_sec=$(printf '%s\n' "$out" | awk -F: '/^[[:space:]]*System time[[:space:]]*:/ {
                    v = $2; gsub(/^[[:space:]]+/, "", v); split(v, a, /[[:space:]]+/); print a[1]; exit
                }')
            fi
            leap=$(printf '%s\n' "$out" | awk -F: '/^[[:space:]]*Leap status[[:space:]]*:/ {
                v = $2; gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); print v; exit
            }')
            refid=$(printf '%s\n' "$out" | awk -F: '/^[[:space:]]*Reference ID[[:space:]]*:/ {
                v = $2; gsub(/^[[:space:]]+/, "", v); split(v, a, /[[:space:]]+/); print a[1]; exit
            }')
            if [[ $offset_sec =~ ^[+-]?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$ ]]; then
                val_ntp_offset_ms=$(awk -v s="$offset_sec" 'BEGIN {
                    ms = (s + 0.0) * 1000.0
                    if (ms < 0) ms = -ms
                    printf "%.2f", ms
                }')
            fi
            if [[ $leap == Normal && -n $refid && $refid != 00000000 ]]; then
                val_ntp_synced=true
            else
                val_ntp_synced=false
            fi
            return 0
        fi
    fi

    if command -v timedatectl >/dev/null 2>&1; then
        synced=$(run_with_timeout 3 timedatectl show -p NTPSynchronized --value 2>/dev/null | tr -d '[:space:]' || true)
        if [[ $synced == yes ]]; then
            val_ntp_synced=true
        else
            val_ntp_synced=false
        fi
        out=$(run_with_timeout 3 timedatectl show-timesync --property=NTPMessage --value 2>/dev/null || true)
        if [[ -n $out ]]; then
            offset_sec=$(printf '%s' "$out" | sed -nE 's/.*Offset=([+-]?[0-9]+(\.[0-9]+)?)(us|ms|s).*/\1 \3/p' | head -n1 || true)
            if [[ -n $offset_sec ]]; then
                local num unit
                read -r num unit <<<"$offset_sec"
                val_ntp_offset_ms=$(awk -v n="$num" -v u="$unit" 'BEGIN {
                    v = n + 0.0
                    if (v < 0) v = -v
                    if (u == "us") v = v / 1000.0
                    else if (u == "s") v = v * 1000.0
                    printf "%.2f", v
                }')
            fi
        fi
        if [[ -n $synced ]]; then
            return 0
        fi
    fi

    if command -v ntpq >/dev/null 2>&1; then
        out=$(run_with_timeout 3 ntpq -c rv 2>/dev/null || true)
        if [[ -n $out ]]; then
            local off_ms
            off_ms=$(printf '%s' "$out" | sed -nE 's/.*offset=([+-]?[0-9]+(\.[0-9]+)?).*/\1/p' | head -n1 || true)
            if [[ $off_ms =~ ^[+-]?[0-9]+(\.[0-9]+)?$ ]]; then
                val_ntp_offset_ms=$(awk -v m="$off_ms" 'BEGIN { if (m < 0) m = -m; printf "%.2f", m }')
            fi
            if printf '%s' "$out" | grep -Eq 'leap=00\b'; then
                val_ntp_synced=true
            fi
        fi
    fi
}

collect_linux_os_patch_health() {
    # Strictly read-only, zero-network local inspection of /boot space, pending
    # local APT security updates, /var/run/reboot-required, Docker package holds,
    # APT cache age (catches air-gapped staleness), LTS EOL, and TPM2/LUKS2.
    local patch_script="$script_dir/oscar-os-patch.sh"
    [[ -f $patch_script ]] || return 0
    command -v python3 >/dev/null 2>&1 || return 0
    local raw_json=''
    raw_json=$(run_with_timeout 12 bash "$patch_script" status --json 2>/dev/null || true)
    [[ -n $raw_json ]] || return 0
    local parsed=''
    parsed=$(python3 - "$raw_json" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)
def fmt(v):
    if v is None:
        return ""
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v).replace("\n", " ").replace("\t", " ").replace("|", "/")
boot = d.get("boot") or {}
tpm2 = d.get("tpm2Luks") or {}
vals = [
    fmt(boot.get("freeBytes")),
    fmt(boot.get("usedPct")),
    fmt(d.get("rebootRequired")),
    fmt(d.get("pendingSecurityCount")),
    fmt(d.get("pendingTotalCount")),
    fmt(d.get("pendingDockerCount")),
    fmt(d.get("lastPatchedAt")),
    fmt(d.get("aptCacheAgeDays")),
    fmt(d.get("ltsEolDate")),
    fmt(d.get("dockerPackagesHeld")),
    fmt(tpm2.get("tpm2Active")),
]
print("|".join(vals))
PY
)
    [[ -n $parsed ]] || return 0
    IFS='|' read -r \
        val_host_boot_free_bytes \
        val_host_boot_used_pct \
        val_host_os_reboot_required \
        val_host_os_pending_sec \
        val_host_os_pending_total \
        val_host_os_pending_docker \
        val_host_os_last_patched_at \
        val_host_os_apt_cache_age_days \
        val_host_os_lts_eol_date \
        val_host_os_docker_held \
        val_host_os_tpm2_luks_active <<<"$parsed"
}

write_snapshot_json() {
    local updated_at tmp_json
    updated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    ensure_host_health_dir
    tmp_json=$(mktemp "$host_health_dir/.status.json.tmp.XXXXXX") || fail "Could not create temporary host health status file in $host_health_dir"
    _hh_active_tmp=$tmp_json
    cat >"$tmp_json" <<EOF
{
  "schemaVersion": 1,
  "updatedAt": "$updated_at",
  "osFamily": $(json_string_or_null "$val_os_family"),
  "ssdModel": $(json_string_or_null "$val_ssd_model"),
  "nvmeWearPctUsed": $(json_float_or_null "$val_nvme_wear" 1),
  "nvmeAvailableSparePct": $(json_float_or_null "$val_nvme_spare" 1),
  "nvmeMediaErrors": $(json_int_or_null "$val_nvme_media_errors"),
  "nvmeUnsafeShutdowns": $(json_int_or_null "$val_nvme_unsafe_shutdowns"),
  "nvmeTempCMax": $(json_float_or_null "$val_nvme_temp_c_max" 1),
  "nvmeProjectedEnduranceYrs": $(json_float_or_null "$val_nvme_endurance_yrs" 1),
  "usbBackupWearPctUsed": $(json_float_or_null "$val_usb_backup_wear" 1),
  "hoursSinceVerifiedBackup": $(json_float_or_null "$val_hours_since_backup" 2),
  "backupEnabled": $(json_bool "$val_backup_enabled"),
  "diskUsedPct": $(json_float_or_null "$val_disk_used_pct" 1),
  "diskUsedBytes": $(json_int_or_null "$val_disk_used_bytes"),
  "diskTotalBytes": $(json_int_or_null "$val_disk_total_bytes"),
  "cpuTempCMax": $(json_float_or_null "$val_cpu_temp_c_max" 1),
  "cpuThermalThrottleCount": $(json_int_or_null "$val_cpu_throttle_count"),
  "nicLinkSpeedMbps": $(json_int_or_null "$val_nic_speed_mbps"),
  "nicRxTxErrors": $(json_int_or_null "$val_nic_rx_tx_errors"),
  "nicRxDropped": $(json_int_or_null "$val_nic_rx_dropped"),
  "nicCarrierChanges": $(json_int_or_null "$val_nic_carrier_changes"),
  "ntpOffsetMs": $(json_float_or_null "$val_ntp_offset_ms" 2),
  "ntpSynced": $(json_bool "$val_ntp_synced"),
  "inodeUsedPct": $(json_float_or_null "$val_inode_used_pct" 1),
  "inodeUsedCount": $(json_int_or_null "$val_inode_used_count"),
  "inodeTotalCount": $(json_int_or_null "$val_inode_total_count"),
  "maxFlatDirEntries": $(json_int_or_null "$val_max_flat_dir_entries"),
  "backupLastVerifiedAt": $(json_string_or_null "$val_backup_last_verified_at"),
  "backupVerifyPassed": $(json_bool_or_null "$val_backup_verify_passed"),
  "backupVerifyMessage": $(json_string_or_null "$val_backup_verify_message"),
  "containerRuntime": "linux-dockerd",
  "wslVhdxBytes": null,
  "wslVhdxSparse": null,
  "dockerBackendRssBytes": null,
  "vmmemWslBytes": null,
  "hostWatchdogActive": $(json_bool "$val_host_watchdog_active"),
  "hostOsPrettyName": $(json_string_or_null "$val_os_family"),
  "hostArchitecture": $(json_string_or_null "$val_host_arch"),
  "hostCpuModel": $(json_string_or_null "$val_host_cpu_model"),
  "hostCpuCores": $(json_int_or_null "$val_host_cpu_cores"),
  "hostMemoryTotalBytes": $(json_int_or_null "$val_host_mem_total_bytes"),
  "hostShmBytes": $(json_int_or_null "$val_host_shm_bytes"),
  "usbBackupMode": $(json_string_or_null "$val_usb_backup_mode"),
  "usbBackupTargetLabel": $(json_string_or_null "$val_usb_backup_target_label"),
  "usbBackupTimerEnabled": $(json_bool_or_null "$val_usb_backup_timer_enabled"),
  "usbBackupTimerActive": $(json_bool_or_null "$val_usb_backup_timer_active"),
  "usbBackupTimerPausedByMaintenance": $(json_bool_or_null "$val_usb_backup_timer_paused_maint"),
  "usbBackupTimerWarning": $(json_string_or_null "$val_usb_backup_timer_warning"),
  "hostBootFreeBytes": $(json_int_or_null "$val_host_boot_free_bytes"),
  "hostBootUsedPct": $(json_float_or_null "$val_host_boot_used_pct" 1),
  "hostOsRebootRequired": $(json_bool_or_null "$val_host_os_reboot_required"),
  "hostOsPendingSecurityUpdates": $(json_int_or_null "$val_host_os_pending_sec"),
  "hostOsPendingTotalUpdates": $(json_int_or_null "$val_host_os_pending_total"),
  "hostOsPendingDockerUpdates": $(json_int_or_null "$val_host_os_pending_docker"),
  "hostOsLastPatchedAt": $(json_string_or_null "$val_host_os_last_patched_at"),
  "hostOsAptCacheAgeDays": $(json_int_or_null "$val_host_os_apt_cache_age_days"),
  "hostOsLtsEolDate": $(json_string_or_null "$val_host_os_lts_eol_date"),
  "hostOsDockerHeld": $(json_bool_or_null "$val_host_os_docker_held"),
  "hostOsTpm2LuksActive": $(json_bool_or_null "$val_host_os_tpm2_luks_active")
}
EOF
    chmod 0644 "$tmp_json"
    sync_path "$tmp_json"
    if [[ -e $status_file || -L $status_file ]]; then
        [[ -f $status_file && ! -L $status_file ]] || fail "Host health status destination became unsafe: $status_file"
    fi
    atomic_replace_file "$tmp_json" "$status_file" || fail "Could not atomically publish $status_file"
    _hh_active_tmp=''
    sync_path "$host_health_dir"
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------
usage() {
    cat <<'EOF'
OSCAR Read-Only Host Health Telemetry Agent (Linux)

Usage:
  sudo ./oscar.sh host-health snapshot [--json] [--quiet]
      Collect host SMART, USB backup, disk, CPU thermal, NIC, and NTP metrics
      and publish atomically to ./host-health/status.json (mode 0644).

  ./oscar.sh host-health status [--json]
      Display the latest host health telemetry snapshot.

  sudo ./oscar.sh host-health install
      Install and enable the 5-minute systemd timer (oscar-host-health.timer)
      and publish an immediate snapshot.

  sudo ./oscar.sh host-health uninstall [--purge-snapshot]
  sudo ./oscar.sh host-health remove [--purge-snapshot]
      Disable and remove oscar-host-health.timer / oscar-host-health.service
      (and optionally remove ./host-health/status.json).
EOF
}

cmd_snapshot() {
    local print_json=false quiet=false
    while (($#)); do
        case "$1" in
            --json) print_json=true; shift ;;
            --quiet) quiet=true; shift ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown snapshot option: $1" ;;
        esac
    done

    reset_metrics
    collect_os_family
    collect_host_hardware
    collect_disk_usage
    collect_inode_usage
    collect_max_flat_dir_entries
    collect_nvme_smart
    collect_usb_backup_health
    collect_cpu_thermal
    collect_nic_stats
    collect_ntp_sync
    collect_watchdog_status
    collect_linux_os_patch_health
    write_snapshot_json

    if [[ $print_json == true ]]; then
        cat "$status_file"
    elif [[ $quiet != true ]]; then
        printf 'Host health snapshot written to %s (os=%s, diskUsed=%s%%, ntpSynced=%s)\n' \
            "$status_file" "${val_os_family:-unknown}" "${val_disk_used_pct:-n/a}" "$val_ntp_synced"
        if [[ -n $val_usb_backup_timer_warning ]]; then
            printf 'WARNING: %s\n' "$val_usb_backup_timer_warning" >&2
        fi
    fi
}

cmd_status() {
    local print_json=false
    while (($#)); do
        case "$1" in
            --json) print_json=true; shift ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown status option: $1" ;;
        esac
    done

    assert_host_health_paths_safe
    if [[ ! -f $status_file ]]; then
        if [[ $print_json == true ]]; then
            printf '{"schemaVersion":1,"available":false,"statusFile":"%s"}\n' "$(json_escape "$status_file")"
        else
            printf 'Host health telemetry: no snapshot found at %s (run `sudo ./oscar.sh host-health snapshot`).\n' "$status_file"
        fi
        return 0
    fi

    if [[ $print_json == true ]]; then
        cat "$status_file"
        return 0
    fi

    if command -v python3 >/dev/null 2>&1; then
        python3 - "$status_file" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
def fmt(v, suffix=""):
    return "n/a" if v is None else f"{v}{suffix}"
print("OSCAR Host Health Telemetry Snapshot")
print("====================================")
print(f"Snapshot File:      {p}")
print(f"Updated (UTC):      {fmt(d.get('updatedAt'))}")
print(f"OS Family:          {fmt(d.get('osFamily'))}")
print(f"SSD / NVMe Model:   {fmt(d.get('ssdModel'))}")
print(f"NVMe Wear / Spare:  {fmt(d.get('nvmeWearPctUsed'), '%')} used / {fmt(d.get('nvmeAvailableSparePct'), '%')} spare")
print(f"NVMe Errors/Temp:   mediaErrors={fmt(d.get('nvmeMediaErrors'))}, unsafeShutdowns={fmt(d.get('nvmeUnsafeShutdowns'))}, maxTemp={fmt(d.get('nvmeTempCMax'), ' C')}, endurance={fmt(d.get('nvmeProjectedEnduranceYrs'), ' yrs')}")
print(f"Backup Status:      enabled={d.get('backupEnabled')}, verifiedAge={fmt(d.get('hoursSinceVerifiedBackup'), ' h')}, usbWear={fmt(d.get('usbBackupWearPctUsed'), '%')}")
print(f"Disk Usage:         {fmt(d.get('diskUsedPct'), '%')} ({fmt(d.get('diskUsedBytes'))} / {fmt(d.get('diskTotalBytes'))} bytes)")
print(f"CPU Thermal:        maxTemp={fmt(d.get('cpuTempCMax'), ' C')}, throttleCount={fmt(d.get('cpuThermalThrottleCount'))}")
print(f"Primary NIC:        speed={fmt(d.get('nicLinkSpeedMbps'), ' Mbps')}, rxTxErrors={fmt(d.get('nicRxTxErrors'))}, rxDropped={fmt(d.get('nicRxDropped'))}, carrierChanges={fmt(d.get('nicCarrierChanges'))}")
print(f"NTP Sync:           synced={d.get('ntpSynced')}, offset={fmt(d.get('ntpOffsetMs'), ' ms')}")
print(f"Inode Usage:        {fmt(d.get('inodeUsedPct'), '%')} ({fmt(d.get('inodeUsedCount'))} / {fmt(d.get('inodeTotalCount'))} inodes), maxFlatDirEntries={fmt(d.get('maxFlatDirEntries'))}")
print(f"Backup Verify:      passed={fmt(d.get('backupVerifyPassed'))}, verifiedAt={fmt(d.get('backupLastVerifiedAt'))}, message={fmt(d.get('backupVerifyMessage'))}")
if d.get('usbBackupTimerWarning'):
    print(f"WARNING (Backup):   {d.get('usbBackupTimerWarning')}")
print(f"Runtime / Watchdog: runtime={fmt(d.get('containerRuntime'))}, hostWatchdogActive={d.get('hostWatchdogActive')}")
PY
    else
        cat "$status_file"
    fi
}

cmd_install() {
    local quiet=false
    while (($#)); do
        case "$1" in
            --quiet) quiet=true; shift ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown install option: $1" ;;
        esac
    done

    require_root
    ensure_host_health_dir

    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d $systemd_dir ]]; then
        assert_no_symlink_components "$systemd_dir"
        local svc="$systemd_dir/oscar-host-health.service"
        local tmr="$systemd_dir/oscar-host-health.timer"
        [[ ! -L $svc ]] || fail "Refusing to overwrite symlinked systemd unit: $svc"
        [[ ! -L $tmr ]] || fail "Refusing to overwrite symlinked systemd timer: $tmr"

        cat >"$svc" <<EOF
[Unit]
Description=OSCAR Read-Only Host Health Telemetry Collector
After=local-fs.target network.target

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash "$script_dir/oscar-host-health.sh" snapshot --quiet
Nice=15
IOSchedulingClass=idle
EOF
        chmod 0644 "$svc"

        cat >"$tmr" <<'EOF'
[Unit]
Description=Periodic OSCAR Host Health Telemetry Snapshot (every 5 minutes)

[Timer]
OnBootSec=30s
OnUnitActiveSec=5min
AccuracySec=15s
Persistent=false

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "$tmr"

        systemctl daemon-reload
        systemctl enable --now oscar-host-health.timer >/dev/null
        if [[ $quiet != true ]]; then
            printf 'Installed and enabled systemd timer oscar-host-health.timer (5-minute interval).\n'
        fi
    fi

    # Publish an immediate initial snapshot so OSCAR has live host metrics on startup.
    if [[ $quiet == true ]]; then
        cmd_snapshot --quiet >/dev/null 2>&1 || true
    else
        cmd_snapshot
    fi
}

cmd_uninstall() {
    local quiet=false purge_snapshot=false
    while (($#)); do
        case "$1" in
            --quiet) quiet=true; shift ;;
            --purge-snapshot|--remove-snapshot) purge_snapshot=true; shift ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown uninstall option: $1" ;;
        esac
    done

    if [[ $quiet != true ]]; then
        require_root
    fi

    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password disable --now oscar-host-health.timer oscar-host-health.service >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-host-health.timer" "$systemd_dir/oscar-host-health.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    else
        rm -f -- "$systemd_dir/oscar-host-health.timer" "$systemd_dir/oscar-host-health.service" 2>/dev/null || true
    fi

    if [[ $purge_snapshot == true ]]; then
        assert_host_health_paths_safe
        if [[ -f $status_file && ! -L $status_file ]]; then
            rm -f -- "$status_file"
        fi
    fi

    if [[ $quiet != true ]]; then
        printf 'Removed OSCAR host health telemetry agent units.\n'
    fi
}

main() {
    local subcmd=${1:-status}
    if (($#)); then shift; fi
    case "$subcmd" in
        snapshot) cmd_snapshot "$@" ;;
        status) cmd_status "$@" ;;
        install|install-agent) cmd_install "$@" ;;
        uninstall|remove|remove-agent) cmd_uninstall "$@" ;;
        help|--help|-h) usage ;;
        *) fail "Unknown host-health subcommand: $subcmd (expected: snapshot, status, install, uninstall, remove, help)" ;;
    esac
}

main "$@"
