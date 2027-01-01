#!/usr/bin/env bash
# OSCAR Continual & Occasional USB NVMe Incremental Backup Manager (Ubuntu 24.04 LTS)
# Supports zero-downtime continual background sync, 1-command switching between
# continual and occasional modes, safe field USB eject -> laptop copy -> hotplug
# auto-catch-up, and full bare-metal restoration onto a replacement machine.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
[[ ! -L $script_path ]] || { printf 'ERROR: Refusing to execute symlinked script: %s\n' "$script_path" >&2; exit 1; }
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)
engine_script="$script_dir/oscar-usb-backup-engine.sh"
if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi
config_file=${OSCAR_USB_BACKUP_CONFIG:-/etc/oscar/usb-backup.env}
systemd_dir=${OSCAR_USB_SYSTEMD_DIR:-/etc/systemd/system}
udev_dir=${OSCAR_USB_UDEV_DIR:-/etc/udev/rules.d}
skip_systemd=${OSCAR_USB_BACKUP_SKIP_SYSTEMD:-0}
compose_project=${OSCAR_COMPOSE_PROJECT_NAME:-oscar}
state_volume=${OSCAR_STATE_VOLUME:-oscar_oscar_state}
postgres_volume=${OSCAR_POSTGRES_VOLUME:-oscar_postgres_data}

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

heading() {
    printf '\n==> %s\n' "$*"
}

require_root() {
    if [[ ${OSCAR_USB_BACKUP_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command with sudo (root privileges required).'
}

env_value() {
    local name=$1 default=${2:-} file=${3:-"$script_dir/.env"}
    [[ -f $file ]] || { printf '%s' "$default"; return 0; }
    local val
    val=$(awk -F= -v k="$name" '$1 == k { print substr($0, index($0, "=") + 1) }' "$file" | tail -n 1 | tr -d '\r')
    if [[ -n $val ]]; then printf '%s' "$val"; else printf '%s' "$default"; fi
}

usb_cfg_value() {
    local name=$1 default=${2:-}
    env_value "$name" "$default" "$config_file"
}

ejected_flag_file() {
    printf '%s/usb-backup.ejected' "$(dirname "$config_file")"
}

json_escape() {
    local s=${1:-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/ }
    s=${s//$'\r'/}
    s=${s//$'\t'/ }
    printf '%s' "$s"
}

resolve_host_ipc_dir() {
    local ipc_root=${OSCAR_HOST_IPC_DIR:-}
    [[ -n $ipc_root ]] || ipc_root=$(env_value OSCAR_HOST_IPC_DIR '')
    if [[ -z $ipc_root ]]; then
        printf '%s/host-ipc' "$script_dir"
    elif [[ $ipc_root == /* ]]; then
        printf '%s' "$ipc_root"
    else
        printf '%s/%s' "$script_dir" "$ipc_root"
    fi
}

resolve_control_dir() {
    if [[ -n ${OSCAR_USB_CONTROL_DIR:-} ]]; then
        printf '%s' "$OSCAR_USB_CONTROL_DIR"
        return 0
    fi
    # Preferred v4.4.0+ bind-mounted host IPC directory (zero idle Docker API polling)
    local ipc_root ipc_ctrl
    ipc_root=$(resolve_host_ipc_dir)
    if [[ -L $ipc_root ]]; then
        printf 'ERROR: Refusing symlinked host IPC directory: %s\n' "$ipc_root" >&2
        return 2
    fi
    if [[ -d $ipc_root ]]; then
        ipc_ctrl="$ipc_root/usb-backup-control"
        if [[ -L $ipc_ctrl ]]; then
            printf 'ERROR: Refusing symlinked host IPC control directory: %s\n' "$ipc_ctrl" >&2
            return 2
        fi
        printf '%s' "$ipc_ctrl"
        return 0
    fi
    # Legacy pre-4.4.0 fallback: resolve volume mountpoint inside oscar_oscar_state
    if command -v docker >/dev/null 2>&1 && docker volume inspect "$state_volume" >/dev/null 2>&1; then
        local mp
        mp=$(docker volume inspect --format '{{.Mountpoint}}' "$state_volume" 2>/dev/null || true)
        if [[ -n $mp && -d $mp && -f "$mp/config.json" ]]; then
            printf '%s/.moduledata/usb-backup-control' "$mp"
            return 0
        fi
    fi
    return 1
}

cleanup_orphaned_usb_stage_volumes() {
    command -v docker >/dev/null 2>&1 || return 0
    local max_age_sec=${OSCAR_ORPHAN_STAGE_MAX_AGE_SECONDS:-86400}
    [[ $max_age_sec =~ ^[0-9]+$ ]] || max_age_sec=86400
    local now_epoch vol created_at vol_epoch age_sec attached
    now_epoch=$(date -u +%s)
    while IFS= read -r vol; do
        [[ -n $vol ]] || continue
        [[ $vol =~ ^oscar_usb_.*stage_.*$ || $vol =~ ^oscar_usb_pgverify_.*$ ]] || continue
        attached=$(docker ps -a --filter "volume=$vol" --format '{{.ID}}' 2>/dev/null || true)
        [[ -z $attached ]] || continue
        created_at=$(docker volume inspect --format '{{.CreatedAt}}' "$vol" 2>/dev/null | tr -d '\r' || true)
        [[ -n $created_at ]] || continue
        vol_epoch=''
        if command -v python3 >/dev/null 2>&1; then
            vol_epoch=$(python3 - "$created_at" <<'PY' 2>/dev/null || true
import datetime, re, sys
raw = sys.argv[1].strip()
m = re.match(r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.\d+)?(Z|[+-]\d{2}:?\d{2})?", raw)
if not m:
    sys.exit(0)
tz = m.group(3) or "Z"
if tz == "Z":
    tz = "+00:00"
elif len(tz) == 5 and ":" not in tz:
    tz = tz[:3] + ":" + tz[3:]
dt = datetime.datetime.fromisoformat(f"{m.group(1)}T{m.group(2)}{tz}")
print(int(dt.timestamp()))
PY
)
        fi
        if [[ -z $vol_epoch ]]; then
            vol_epoch=$(date -u -d "$created_at" +%s 2>/dev/null || true)
        fi
        [[ $vol_epoch =~ ^[0-9]+$ ]] || continue
        age_sec=$((now_epoch - vol_epoch))
        if ((age_sec >= max_age_sec)); then
            docker volume rm "$vol" >/dev/null 2>&1 || true
        fi
    done < <(docker volume ls --format '{{.Name}}' 2>/dev/null || true)
}

write_atomic_verify_file() {
    local dest_path=$1 payload=$2 mode=${3:-0644}
    local dest_dir tmp
    dest_dir=$(dirname -- "$dest_path")
    [[ -d $dest_dir && ! -L $dest_dir && -w $dest_dir ]] || return 0
    [[ ! -L $dest_path ]] || return 0
    tmp=$(mktemp "$dest_dir/.last-verify.json.tmp.XXXXXX" 2>/dev/null) || return 0
    printf '%s\n' "$payload" >"$tmp"
    chmod "$mode" "$tmp" 2>/dev/null || true
    sync -f "$tmp" 2>/dev/null || true
    if [[ ! -L $dest_path ]]; then
        mv -f -- "$tmp" "$dest_path" 2>/dev/null || rm -f -- "$tmp" 2>/dev/null || true
    else
        rm -f -- "$tmp" 2>/dev/null || true
    fi
}

write_host_last_verify_json() {
    local passed=$1 snap_id=${2:-} message=${3:-} mount_path=${4:-} verified_at=${5:-}
    [[ -n $verified_at ]] || verified_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    local passed_bool=false
    [[ $passed == true ]] && passed_bool=true
    local payload
    payload=$(cat <<EOF
{
  "schemaVersion": 1,
  "verifiedAt": "$(json_escape "$verified_at")",
  "passed": $passed_bool,
  "snapshotId": "$(json_escape "$snap_id")",
  "message": "$(json_escape "$message")"
}
EOF
)
    local cfg_dir
    cfg_dir=$(dirname -- "$config_file")
    install -d -m 0700 "$cfg_dir" 2>/dev/null || true
    write_atomic_verify_file "$cfg_dir/usb-backup-last-verify.json" "$payload" 0644 || true
    if [[ -n $mount_path && -d "$mount_path/OSCAR-Backup" && ! -L "$mount_path/OSCAR-Backup" ]]; then
        write_atomic_verify_file "$mount_path/OSCAR-Backup/last-verify.json" "$payload" 0644 || true
    fi
    local ctrl_dir=''
    ctrl_dir=$(resolve_control_dir 2>/dev/null || true)
    if [[ -n $ctrl_dir ]] && command -v python3 >/dev/null 2>&1; then
        printf '%s\n' "$payload" | usb_bridge_helper write-file "$ctrl_dir" last-verify.json 0644 >/dev/null 2>&1 || true
    fi
}

save_usb_config() {
    local mount_path=$1 mode=$2 interval=$3 fs_uuid=$4 fs_type=$5
    install -d -m 0700 "$(dirname "$config_file")"
    local tmp="$config_file.tmp.$$"
    cat >"$tmp" <<EOF
USB_BACKUP_MOUNT=$mount_path
USB_BACKUP_MODE=$mode
USB_BACKUP_INTERVAL_MINUTES=$interval
USB_BACKUP_FS_UUID=$fs_uuid
USB_BACKUP_FILESYSTEM=$fs_type
RELEASE_SCRIPT_DIR=$script_dir
EOF
    chmod 0600 "$tmp"
    mv -f -- "$tmp" "$config_file"
}

compose() {
    docker compose --project-name "$compose_project" --project-directory "$script_dir" \
        --env-file "$script_dir/.env" --file "$script_dir/compose.yaml" "$@"
}

oscar_version() {
    local v
    v=$(env_value OSCAR_VERSION '')
    [[ -n $v ]] || v=$(env_value OSCAR_VERSION 'local' "$script_dir/.env.example")
    printf '%s' "$v"
}

resolve_archive_dir() {
    local raw=${1:-$(env_value OSCAR_ARCHIVE_DIR '../oscar-storage/archive')}
    case $raw in
        /*) printf '%s' "$raw" ;;
        *) (mkdir -p "$script_dir/$raw" 2>/dev/null || true; cd "$script_dir" && realpath -m -- "$raw") ;;
    esac
}

ensure_backup_key() {
    local key_path=${1:-"$script_dir/secrets/backup-key.txt"}
    if [[ ! -f $key_path ]]; then
        install -d -m 0700 "$(dirname "$key_path")"
        openssl rand -base64 48 | tr -d '\n' >"$key_path"
        printf '\n' >>"$key_path"
        chmod 0600 "$key_path"
        printf 'Generated new AES-256/HMAC backup key at %s\n' "$key_path"
        printf 'IMPORTANT: Copy %s to secure off-host escrow (never store it solely on the USB backup drive).\n' "$key_path"
    fi
    printf '%s' "$key_path"
}

file_owner_id() {
    if stat -c %u "$1" >/dev/null 2>&1; then stat -c %u "$1"; else stat -f %u "$1"; fi
}

file_mode() {
    local raw
    if stat -c %a "$1" >/dev/null 2>&1; then
        stat -c %a "$1"
    else
        raw=$(stat -f %p "$1") || return
        printf '%o\n' "$((8#$raw & 07777))"
    fi
}

assert_no_symlink_components() {
    local value=$1 remainder=${1#/} current='' component
    IFS='/' read -r -a components <<<"$remainder"
    for component in "${components[@]}"; do
        [[ -n $component ]] || continue
        current="$current/$component"
        [[ ! -L $current ]] || fail "Privileged storage paths must not contain symbolic links: $current"
    done
}

assert_safe_creatable_directory_path() {
    local value=$1 remainder=${1#/} current='' component
    IFS='/' read -r -a components <<<"$remainder"
    for component in "${components[@]}"; do
        [[ -n $component ]] || continue
        current="$current/$component"
        [[ ! -L $current ]] || fail "Privileged storage paths must not contain symbolic links: $current"
        if [[ -e $current ]]; then
            [[ -d $current ]] || fail "Privileged storage path component is not a directory: $current"
        else
            return 0
        fi
    done
}

valid_lock_deployment_id() {
    local id=${1:-}
    [[ $id =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ || $id == uninitialized ]]
}

_oscar_storage_lock_file_fd9=''
_oscar_storage_lock_file_fd10=''

acquire_storage_lock() {
    local wait_sec=${1:-60}
    local dep_id=${2:-}
    local lock_fd=${3:-9}
    if [[ -n ${OSCAR_USB_LOCK_WAIT_SECONDS:-} && ${OSCAR_USB_LOCK_WAIT_SECONDS} =~ ^[0-9]+$ ]]; then
        wait_sec=$OSCAR_USB_LOCK_WAIT_SECONDS
    fi
    if [[ -z $dep_id ]]; then
        dep_id=$(env_value OSCAR_DEPLOYMENT_ID 'uninitialized')
    fi
    valid_lock_deployment_id "$dep_id" ||
        fail "OSCAR_DEPLOYMENT_ID is invalid; refusing to acquire deployment storage lock: $dep_id"

    local lock_root
    if [[ -n ${OSCAR_STORAGE_LOCK_DIR:-} ]]; then
        lock_root=$OSCAR_STORAGE_LOCK_DIR
    else
        case $(uname -s) in
            Linux) lock_root=/run/lock/oscar-storage ;;
            Darwin) lock_root=/private/var/run/oscar-storage ;;
            *) lock_root=/var/run/oscar-storage ;;
        esac
    fi
    assert_safe_creatable_directory_path "$lock_root"
    mkdir -p "$lock_root" || fail "Cannot create stable storage lock directory: $lock_root"
    [[ -d $lock_root && ! -L $lock_root ]] || fail "Storage lock directory is unsafe: $lock_root"
    assert_no_symlink_components "$lock_root"
    chmod 0700 "$lock_root"
    local owner mode status
    owner=$(file_owner_id "$lock_root") || fail "Cannot inspect storage lock directory owner: $lock_root"
    [[ $owner == "${EUID:-$(id -u)}" ]] || fail "Storage lock directory is not administrator-owned: $lock_root"

    local lock_file="$lock_root/${dep_id}.lock"
    if [[ $lock_fd == 9 && ${_oscar_storage_lock_file_fd9:-} == "$lock_file" ]]; then
        return 0
    fi
    if [[ $lock_fd == 10 && ${_oscar_storage_lock_file_fd10:-} == "$lock_file" ]]; then
        return 0
    fi

    if [[ -e $lock_file || -L $lock_file ]]; then
        [[ -f $lock_file && ! -L $lock_file ]] || fail "Storage administration lock is not a regular file: $lock_file"
    else
        (umask 077; : >"$lock_file") || fail "Cannot create storage administration lock: $lock_file"
    fi
    chmod 0600 "$lock_file"
    owner=$(file_owner_id "$lock_file") || fail "Cannot inspect storage administration lock owner: $lock_file"
    mode=$(file_mode "$lock_file") || fail "Cannot inspect storage administration lock permissions: $lock_file"
    [[ $owner == "${EUID:-$(id -u)}" && $((8#$mode & 022)) -eq 0 ]] ||
        fail "Storage administration lock is not administrator-owned and private: $lock_file"

    if [[ $lock_fd == 10 ]]; then
        exec 10>>"$lock_file"
    else
        lock_fd=9
        exec 9>>"$lock_file"
    fi
    if command -v flock >/dev/null 2>&1; then
        if ! flock -w "$wait_sec" "$lock_fd"; then
            fail "Another OSCAR storage or backup operation is currently holding $lock_file."
        fi
    elif command -v lockf >/dev/null 2>&1; then
        set +e
        lockf -s -t "$wait_sec" "$lock_fd"
        status=$?
        set -e
        if ((status == 75)); then
            fail "Another OSCAR storage or backup operation is currently holding $lock_file."
        fi
        ((status == 0)) || fail "The OSCAR storage administration lock could not be acquired: $lock_file"
    else
        fail 'Neither flock nor lockf is available; refusing to run USB backup/restore without a crash-safe lock.'
    fi
    if [[ $lock_fd == 10 ]]; then
        _oscar_storage_lock_file_fd10=$lock_file
    else
        _oscar_storage_lock_file_fd9=$lock_file
    fi
}

is_drive_attached() {
    local mount_path=$1 fs_uuid=${2:-}
    [[ -n $mount_path && -d $mount_path ]] || return 1
    [[ ! -e "$mount_path/.oscar-unmounted-guard" ]] || return 1
    [[ ! -e "$mount_path/.oscar-ejected" ]] || return 1
    if [[ -n $fs_uuid ]] && command -v findmnt >/dev/null 2>&1; then
        findmnt -rn --target "$mount_path" >/dev/null 2>&1 || return 1
        local mounted_src
        mounted_src=$(findmnt -rn -o SOURCE --target "$mount_path" 2>/dev/null || true)
        local root_src
        root_src=$(findmnt -rn -o SOURCE --target / 2>/dev/null || true)
        [[ -n $mounted_src && $mounted_src != "$root_src" ]] || return 1
    fi
    [[ -f "$mount_path/OSCAR-Backup/.oscar-usb-backup-root" ]] || return 1
    return 0
}

configure_systemd_and_udev() {
    local mount_path=$1 mode=$2 interval=$3 fs_uuid=$4 preserve_existing_timer=${5:-false}
    [[ $skip_systemd == 1 ]] && return 0
    command -v systemctl >/dev/null 2>&1 || return 0

    local svc="$systemd_dir/oscar-continual-backup.service"
    local tmr="$systemd_dir/oscar-continual-backup.timer"
    local hp_svc="$systemd_dir/oscar-usb-hotplug-catchup.service"
    local udev_rule="$udev_dir/99-oscar-usb-backup.rules"

    if [[ $mode == continual ]]; then
        local timer_existed=false
        local timer_was_running_or_enabled=false
        local active_maint_pause=false
        if declare -F oscar_maintenance_timer_pause_is_active >/dev/null 2>&1 && \
           oscar_maintenance_timer_pause_is_active; then
            active_maint_pause=true
        elif declare -F oscar_maintenance_clear_pause_marker >/dev/null 2>&1; then
            # Clean up any dead-PID pause marker before deciding timer restoration.
            oscar_maintenance_clear_pause_marker '' || true
        fi
        if [[ -f $tmr ]]; then
            timer_existed=true
            if systemctl is-active --quiet oscar-continual-backup.timer 2>/dev/null || \
               systemctl is-enabled --quiet oscar-continual-backup.timer 2>/dev/null; then
                timer_was_running_or_enabled=true
            fi
        fi
        cat >"$svc" <<EOF
[Unit]
Description=OSCAR Zero-Downtime Continual Incremental USB Backup Sync
After=docker.service local-fs.target
Requires=docker.service

[Service]
Type=oneshot
TimeoutStartSec=14400
ExecStart=/usr/bin/env bash "$script_dir/oscar-usb-backup.sh" sync --if-attached --scheduled
Nice=19
CPUSchedulingPolicy=batch
CPUQuota=100%
IOSchedulingClass=idle
EOF

        cat >"$tmr" <<EOF
[Unit]
Description=OSCAR Continual USB Backup Timer (every ${interval}m)

[Timer]
OnBootSec=2min
OnUnitActiveSec=${interval}min
Persistent=true

[Install]
WantedBy=timers.target
EOF

        cat >"$hp_svc" <<EOF
[Unit]
Description=OSCAR USB Backup Hotplug Auto-Mount & Catch-Up Sync
After=docker.service

[Service]
Type=oneshot
TimeoutStartSec=28800
ExecStart=/usr/bin/env bash "$script_dir/oscar-usb-backup.sh" attach --quiet-if-busy
Nice=19
CPUSchedulingPolicy=batch
CPUQuota=100%
IOSchedulingClass=idle
EOF

        if [[ -n $fs_uuid ]]; then
            install -d -m 0755 "$udev_dir"
            cat >"$udev_rule" <<EOF
ACTION=="add", SUBSYSTEM=="block", ENV{ID_FS_UUID}=="$fs_uuid", TAG+="systemd", ENV{SYSTEMD_WANTS}+="oscar-usb-hotplug-catchup.service"
EOF
            udevadm control --reload-rules >/dev/null 2>&1 || true
        fi
        systemctl daemon-reload
        if [[ $preserve_existing_timer == true && $active_maint_pause == true ]]; then
            printf 'Preserving paused state of oscar-continual-backup.timer during active maintenance window (unit files refreshed).\n'
        elif [[ $preserve_existing_timer == true && $timer_existed == true && $timer_was_running_or_enabled == false ]]; then
            printf 'Preserving disabled/stopped state of oscar-continual-backup.timer (unit files refreshed).\n'
        else
            systemctl enable --now oscar-continual-backup.timer >/dev/null
        fi
    else
        systemctl disable --now oscar-continual-backup.timer >/dev/null 2>&1 || true
        rm -f -- "$udev_rule"
        udevadm control --reload-rules >/dev/null 2>&1 || true
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
}

disable_usb_autosuspend() {
    [[ $skip_systemd == 1 ]] && return 0
    # Prevent UAS multi-tag / UNMAP / U1-U2 LPM firmware lockups on Realtek RTL9210 (0bda:9210),
    # JMicron JMS583/562/578 (152d:0583/0562/0578), and ASMedia ASM2362 (174c:2362) USB 3.2 NVMe enclosures
    if [[ -d /etc/modprobe.d && -w /etc/modprobe.d ]]; then
        cat >/etc/modprobe.d/oscar-usb-nvme-quirks.conf <<'EOF'
# Use rock-solid Bulk-Only Transport (BOT) and disable USB3 U1/U2 LPM on USB-to-NVMe
# bridge chips known to lock up under Linux UAS NCQ / UNMAP / LPM bursts
options usb-storage quirks=0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u
options usbcore quirks=0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k
EOF
    fi
    modprobe usb_storage 2>/dev/null || true
    if [[ -w /sys/module/usb_storage/parameters/quirks ]]; then
        echo "0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u" >/sys/module/usb_storage/parameters/quirks 2>/dev/null || true
    fi
    if [[ -w /sys/module/usbcore/parameters/quirks ]]; then
        echo "0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k" >/sys/module/usbcore/parameters/quirks 2>/dev/null || true
    fi
    if [[ -d $udev_dir ]]; then
        cat >"$udev_dir/98-oscar-usb-nosuspend.rules" <<'EOF'
# Prevent Linux USB autosuspend & cap USB-NVMe max_sectors_kb / UNMAP for sustained reliability
ACTION=="add", SUBSYSTEM=="usb", ATTR{bInterfaceClass}=="08", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add", SUBSYSTEM=="usb", DRIVERS=="uas|usb-storage", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ENV{ID_BUS}=="usb", TEST=="queue/max_sectors_kb", ATTR{queue/max_sectors_kb}="1024"
ACTION=="add|change", SUBSYSTEM=="scsi_disk", DRIVERS=="sd", ENV{ID_BUS}=="usb", TEST=="provisioning_mode", ATTR{provisioning_mode}="disabled"
EOF
        udevadm control --reload-rules >/dev/null 2>&1 || true
    fi
    local ctrl blk pm
    for ctrl in /sys/bus/usb/devices/*/power/control; do
        [[ -w $ctrl ]] || continue
        echo on >"$ctrl" 2>/dev/null || true
    done
    for blk in /sys/block/sd*; do
        [[ -d $blk ]] || continue
        if readlink -f "$blk" 2>/dev/null | grep -q '/usb'; then
            [[ -w "$blk/queue/max_sectors_kb" ]] && echo 1024 >"$blk/queue/max_sectors_kb" 2>/dev/null || true
            for pm in "$blk"/device/scsi_disk/*/provisioning_mode; do
                [[ -w $pm ]] && echo disabled >"$pm" 2>/dev/null || true
            done
        fi
    done
}

protected_base_disks() {
    {
        local p src
        for p in / /boot /boot/efi /var "$script_dir" "$(resolve_archive_dir)"; do
            [[ -e $p ]] || continue
            src=$(findmnt -rn -o SOURCE --target "$p" 2>/dev/null || true)
            [[ $src == /dev/* ]] || continue
            printf '%s\n' "${src#/dev/}"
            lsblk -s -rno NAME "$src" 2>/dev/null || true
        done
    } | sort -u
}

cmd_list_drives() {
    heading 'Candidate External USB / Secondary Drives'
    local protected
    protected=$(protected_base_disks | tr '\n' ' ')
    printf 'Protected system/active devices (will NEVER be formatted): %s\n\n' "${protected:-none}"
    lsblk -o NAME,TRAN,RM,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINT,MODEL -e 1,2,7,11,43
}

cmd_prepare_drive() {
    require_root
    [[ -f "$script_dir/.env" ]] || fail 'Initialize OSCAR first (`sudo bash oscar.sh init`) before preparing a backup drive.'
    local device='' adopt_uuid='' mount_path='/srv/oscar-usb-backup' path_only='' fs_type='ntfs'
    local mode='continual' interval=15 confirm='' skip_initial_sync=false no_format=false require_usb=false

    while (($#)); do
        case $1 in
            --device) device=${2:?missing --device}; shift 2 ;;
            --adopt-uuid) adopt_uuid=${2:?missing --adopt-uuid}; shift 2 ;;
            --no-format) no_format=true; shift ;;
            --require-usb) require_usb=true; shift ;;
            --mount) mount_path=${2:?missing --mount}; shift 2 ;;
            --path) path_only=${2:?missing --path}; shift 2 ;;
            --filesystem) fs_type=${2:?missing --filesystem}; shift 2 ;;
            --mode) mode=${2:?missing --mode}; shift 2 ;;
            --interval-minutes) interval=${2:?missing --interval-minutes}; shift 2 ;;
            --confirm) confirm=${2:?missing --confirm}; shift 2 ;;
            --skip-initial-sync) skip_initial_sync=true; shift ;;
            *) fail "Unknown prepare-drive option: $1" ;;
        esac
    done

    [[ $mode =~ ^(continual|occasional)$ ]] || fail '--mode must be continual or occasional.'
    [[ $interval =~ ^[0-9]+$ ]] && ((interval >= 5 && interval <= 1440)) || fail '--interval-minutes must be between 5 and 1440.'
    [[ $fs_type =~ ^(ntfs|ext4)$ ]] || fail '--filesystem must be ntfs (universal laptop-readable default) or ext4.'

    local archive_real
    archive_real=$(resolve_archive_dir)
    local fs_uuid='' actual_fs=$fs_type

    if [[ -n $adopt_uuid ]]; then
        [[ -z $device && -z $path_only ]] || fail 'Specify only one of --device, --adopt-uuid, or --path.'
        [[ $adopt_uuid =~ ^[A-Za-z0-9-]+$ ]] || fail "Invalid filesystem UUID: $adopt_uuid"
        fs_uuid=$adopt_uuid
        umount "$mount_path" 2>/dev/null || true
        install -d -m 0700 "$mount_path"
        printf 'OSCAR_UNMOUNTED_GUARD\n' >"$mount_path/.oscar-unmounted-guard"
        chmod 0400 "$mount_path/.oscar-unmounted-guard"
        sed -i "\|[[:space:]]${mount_path}[[:space:]]|d" /etc/fstab
        sed -i "/UUID=$fs_uuid/d" /etc/fstab
        if [[ $fs_type == ntfs ]]; then
            local ntfs_driver=ntfs3
            modprobe ntfs3 2>/dev/null || ntfs_driver=ntfs
            printf 'UUID=%s\t%s\t%s\tuid=0,gid=0,umask=0077,nofail,x-systemd.device-timeout=5s\t0\t0\n' \
                "$fs_uuid" "$mount_path" "$ntfs_driver" >>/etc/fstab
        else
            printf 'UUID=%s\t%s\text4\tdefaults,nofail,noatime,x-systemd.device-timeout=5s\t0\t2\n' \
                "$fs_uuid" "$mount_path" >>/etc/fstab
        fi
        systemctl daemon-reload 2>/dev/null || true
        mount "$mount_path" 2>/dev/null || true
        disable_usb_autosuspend
        ensure_backup_key >/dev/null
        save_usb_config "$mount_path" "$mode" "$interval" "$fs_uuid" "$actual_fs"
        configure_systemd_and_udev "$mount_path" "$mode" "$interval" "$fs_uuid"
        if ! is_drive_attached "$mount_path" "$fs_uuid"; then
            printf 'Pre-registered USB backup carrier UUID=%s at %s (mode=%s, filesystem=%s — currently unplugged; ready for hotplug).\n' \
                "$fs_uuid" "$mount_path" "$mode" "$actual_fs"
            return 0
        fi
    elif [[ -n $device ]]; then
        [[ -z $path_only ]] || fail 'Specify either --device (for a physical USB SSD) or --path (for an already-mounted directory), not both.'
        [[ -b $device ]] || fail "Block device does not exist: $device"

        local dev_name=${device#/dev/} parent_disk
        parent_disk=$(lsblk -ndo PKNAME "$device" 2>/dev/null || true)
        local prot
        for prot in $(protected_base_disks); do
            if [[ $dev_name == "$prot" || $parent_disk == "$prot" ]]; then
                fail "Refusing to target protected OS/OSCAR disk: $device"
            fi
        done

        if [[ $require_usb == true ]]; then
            local base_disk=$device
            [[ -n $parent_disk ]] && base_disk="/dev/$parent_disk"
            local dev_tran dev_rm
            dev_tran=$(lsblk -ndo TRAN "$base_disk" 2>/dev/null | tr -d '[:space:]' || true)
            dev_rm=$(lsblk -ndo RM "$base_disk" 2>/dev/null | tr -d '[:space:]' || true)
            if [[ ${dev_tran,,} != usb && $dev_rm != 1 ]]; then
                fail "Refusing non-USB / non-removable disk over the host bridge: $device (TRAN=${dev_tran:-unknown}, RM=${dev_rm:-unknown}). Use the host CLI to configure an internal secondary disk."
            fi
        fi

        local part_dev=$device
        if [[ $no_format == false ]]; then
            [[ $confirm == FORMAT ]] || fail "Formatting $device erases all data on that USB drive. Re-run with --confirm FORMAT (or pass --no-format to adopt an already-formatted partition)."
            heading "Formatting USB NVMe SSD $device as $fs_type (label: OSCAR_BACKUP)"
            disable_usb_autosuspend
            local blk_child
            while IFS= read -r blk_child; do
                [[ -n $blk_child ]] || continue
                umount "$blk_child" 2>/dev/null || true
            done < <(lsblk -nrpo NAME "$device" 2>/dev/null || printf '%s\n' "$device")
            wipefs -a "$device" >/dev/null 2>&1 || true
            if command -v parted >/dev/null 2>&1; then
                local parted_fs=ext4
                [[ $fs_type == ntfs ]] && parted_fs=ntfs
                parted -s "$device" mklabel gpt mkpart OSCAR_BACKUP "$parted_fs" 1MiB 100%
            elif [[ $fs_type == ntfs ]]; then
                printf 'label: gpt\nstart=2048, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="OSCAR_BACKUP"\n' | sfdisk --quiet "$device"
            else
                printf 'label: gpt\nstart=2048, type=linux, name="OSCAR_BACKUP"\n' | sfdisk --quiet "$device"
            fi
            partprobe "$device" 2>/dev/null || true
            udevadm settle 2>/dev/null || sleep 2
            part_dev="${device}1"
            [[ $device =~ [0-9]$ ]] && part_dev="${device}p1"
            [[ -b $part_dev ]] || fail "Partition $part_dev did not appear after partitioning $device."
            umount "$part_dev" 2>/dev/null || true

            if [[ $fs_type == ntfs ]]; then
                command -v mkfs.ntfs >/dev/null 2>&1 || fail 'mkfs.ntfs is not installed. Install ntfs-3g on the host CLI (sudo apt-get install -y ntfs-3g) or format the USB drive as ext4 (--filesystem ext4).'
                mkfs.ntfs -f -F -L OSCAR_BACKUP "$part_dev" >/dev/null
            else
                mkfs.ext4 -F -L OSCAR_BACKUP "$part_dev" >/dev/null
            fi
            udevadm settle 2>/dev/null || sleep 1
            umount "$part_dev" 2>/dev/null || true
        else
            if [[ $(lsblk -ndo TYPE "$device" 2>/dev/null || true) == disk ]]; then
                if [[ -b "${device}1" ]]; then
                    part_dev="${device}1"
                elif [[ -b "${device}p1" ]]; then
                    part_dev="${device}p1"
                fi
            fi
            umount "$part_dev" 2>/dev/null || true
            local detected_fs
            detected_fs=$(blkid -s TYPE -o value "$part_dev" 2>/dev/null | tr -d '[:space:]' || true)
            [[ $detected_fs =~ ^(ntfs|ext4)$ ]] || fail "Partition $part_dev has unsupported filesystem '${detected_fs:-none}'; expected ntfs or ext4."
            fs_type=$detected_fs
            actual_fs=$detected_fs
        fi
        fs_uuid=$(blkid -s UUID -o value "$part_dev" | tr -d '[:space:]')
        [[ -n $fs_uuid ]] || fail "Could not read filesystem UUID from $part_dev."

        # Place unmounted-root guard BEFORE mounting so OS root disk can never be filled when unplugged
        umount "$mount_path" 2>/dev/null || true
        install -d -m 0700 "$mount_path"
        printf 'OSCAR_UNMOUNTED_GUARD\n' >"$mount_path/.oscar-unmounted-guard"
        chmod 0400 "$mount_path/.oscar-unmounted-guard"

        # Register /etc/fstab with nofail so rebooting with USB unplugged NEVER hangs Ubuntu boot
        sed -i "\|[[:space:]]${mount_path}[[:space:]]|d" /etc/fstab
        sed -i "/UUID=$fs_uuid/d" /etc/fstab
        if [[ $fs_type == ntfs ]]; then
            local ntfs_driver=ntfs3
            modprobe ntfs3 2>/dev/null || ntfs_driver=ntfs
            printf 'UUID=%s\t%s\t%s\tuid=0,gid=0,umask=0077,nofail,x-systemd.device-timeout=5s\t0\t0\n' \
                "$fs_uuid" "$mount_path" "$ntfs_driver" >>/etc/fstab
        else
            printf 'UUID=%s\t%s\text4\tdefaults,nofail,noatime,x-systemd.device-timeout=5s\t0\t2\n' \
                "$fs_uuid" "$mount_path" >>/etc/fstab
        fi
        systemctl daemon-reload 2>/dev/null || true
        mount "$mount_path"
        chmod 0700 "$mount_path" 2>/dev/null || true
        disable_usb_autosuspend
    else
        [[ -n $path_only ]] || fail 'Specify either --device /dev/sdX --confirm FORMAT (for a USB SSD) or --path /mounted/dir.'
        mkdir -p "$path_only"
        mount_path=$(realpath -- "$path_only")
        actual_fs='directory'
        if command -v findmnt >/dev/null 2>&1 && findmnt -rn -M "$mount_path" >/dev/null 2>&1; then
            local msrc
            msrc=$(findmnt -rn -M "$mount_path" -o SOURCE 2>/dev/null || true)
            if [[ $msrc == /dev/* ]]; then
                fs_uuid=$(blkid -s UUID -o value "$msrc" 2>/dev/null | tr -d '[:space:]' || true)
                actual_fs=$(findmnt -rn -M "$mount_path" -o FSTYPE 2>/dev/null || echo directory)
            fi
        fi
        disable_usb_autosuspend
    fi

    [[ $mount_path != "$script_dir"* && $mount_path != "$archive_real"* ]] ||
        fail "USB backup path ($mount_path) must not overlap the release directory or live archive directory."

    rm -f -- "$mount_path/.oscar-ejected" "$(ejected_flag_file)" 2>/dev/null || true
    mkdir -p "$mount_path/OSCAR-Backup/packs/archive" "$mount_path/OSCAR-Backup/packs/state" "$mount_path/OSCAR-Backup/snapshots"
    chmod 0700 "$mount_path/OSCAR-Backup" 2>/dev/null || true

    local dep_id host_name
    dep_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    host_name=$(env_value OSCAR_HOSTNAME 'oscar.local')
    cat >"$mount_path/OSCAR-Backup/.oscar-usb-backup-root" <<EOF
format=oscar-usb-backup-root
version=1
deployment_id=$dep_id
hostname=$host_name
created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

    ensure_backup_key >/dev/null
    local img="oscar:$(oscar_version)"
    docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m \
        --user 0:0 --entrypoint bash \
        --volume "$engine_script:/engine.sh:ro" \
        --volume "$mount_path:/backup" \
        "$img" /engine.sh write-helpers /backup

    save_usb_config "$mount_path" "$mode" "$interval" "$fs_uuid" "$actual_fs"
    configure_systemd_and_udev "$mount_path" "$mode" "$interval" "$fs_uuid"

    printf 'Prepared OSCAR USB backup carrier at %s (mode=%s, filesystem=%s).\n' "$mount_path" "$mode" "$actual_fs"
    if [[ $skip_initial_sync == false ]]; then
        cmd_sync
    else
        write_agent_status_json >/dev/null 2>&1 || true
    fi
}

cmd_mode() {
    require_root
    [[ -f $config_file ]] || fail 'No USB backup drive is configured yet. Run `sudo bash oscar.sh usb-backup prepare-drive ...` first.'
    local new_mode=${1:-}
    shift || true
    [[ $new_mode =~ ^(continual|occasional|disabled)$ ]] ||
        fail 'Usage: oscar.sh usb-backup mode <continual|occasional|disabled> [--interval-minutes N]'

    local interval
    interval=$(usb_cfg_value USB_BACKUP_INTERVAL_MINUTES 15)
    while (($#)); do
        case $1 in
            --interval-minutes) interval=${2:?missing --interval-minutes}; shift 2 ;;
            *) fail "Unknown mode option: $1" ;;
        esac
    done
    [[ $interval =~ ^[0-9]+$ ]] && ((interval >= 5 && interval <= 1440)) || fail '--interval-minutes must be between 5 and 1440.'

    local mount_path fs_uuid fs_type
    mount_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
    fs_uuid=$(usb_cfg_value USB_BACKUP_FS_UUID '')
    fs_type=$(usb_cfg_value USB_BACKUP_FILESYSTEM 'ntfs')

    save_usb_config "$mount_path" "$new_mode" "$interval" "$fs_uuid" "$fs_type"
    configure_systemd_and_udev "$mount_path" "$new_mode" "$interval" "$fs_uuid"

    case $new_mode in
        continual)
            printf 'Switched backup mode -> CONTINUAL (every %s minutes, zero portal downtime, auto-sync on USB reconnect).\n' "$interval"
            if is_drive_attached "$mount_path" "$fs_uuid"; then
                cmd_sync
            else
                write_agent_status_json >/dev/null 2>&1 || true
                printf 'Note: USB backup drive (%s) is currently unplugged. Sync will start automatically as soon as it is plugged in.\n' "$mount_path"
            fi
            ;;
        occasional)
            write_agent_status_json >/dev/null 2>&1 || true
            printf 'Switched backup mode -> OCCASIONAL (background timer disabled; run `sudo bash oscar.sh usb-backup sync` whenever you connect the drive).\n'
            ;;
        disabled)
            write_agent_status_json >/dev/null 2>&1 || true
            printf 'Switched backup mode -> DISABLED (background timer disabled; existing backup files on the USB drive were preserved).\n'
            ;;
    esac
}

resolve_snapshot_pg_tar_rel() {
    local backup_root=$1 snap_id=$2
    local snap_dir="$backup_root/snapshots/$snap_id"
    if [[ -f "$snap_dir/postgres.tar" ]]; then
        printf 'snapshots/%s/postgres.tar\n' "$snap_id"
        return 0
    fi
    if [[ -f "$snap_dir/pack-index.txt" ]]; then
        local pg_pack
        pg_pack=$(awk '$2 ~ /^packs\/postgres\/pg-.*\.tar$/ { print $2; exit }' "$snap_dir/pack-index.txt")
        if [[ -n $pg_pack && -f "$backup_root/$pg_pack" ]]; then
            printf '%s\n' "$pg_pack"
            return 0
        fi
    fi
    fail "Could not locate PostgreSQL base backup archive for snapshot $snap_id."
}

adaptive_pg_basebackup_interval_minutes() {
    local db_bytes=${1:-0}
    local override=${OSCAR_USB_PG_BASEBACKUP_INTERVAL_MINUTES:-}
    if [[ -n $override && $override =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$override"
        return 0
    fi
    if ((db_bytes >= 4294967296)); then
        printf '180\n'
    elif ((db_bytes >= 1073741824)); then
        printf '60\n'
    else
        printf '15\n'
    fi
}

cmd_sync() {
    require_root
    [[ -f $config_file ]] || fail 'No USB backup drive is configured yet. Run `sudo bash oscar.sh usb-backup prepare-drive ...` first.'
    local quiesce=false if_attached=false scheduled=false full_reconcile=false
    while (($#)); do
        case $1 in
            --quiesce) quiesce=true; shift ;;
            --if-attached) if_attached=true; shift ;;
            --scheduled) scheduled=true; shift ;;
            --full-reconcile) full_reconcile=true; shift ;;
            *) fail "Unknown sync option: $1" ;;
        esac
    done

    local mount_path mode fs_uuid ej_flag
    mount_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
    mode=$(usb_cfg_value USB_BACKUP_MODE 'occasional')
    fs_uuid=$(usb_cfg_value USB_BACKUP_FS_UUID '')
    ej_flag=$(ejected_flag_file)

    if ! is_drive_attached "$mount_path" "$fs_uuid"; then
        if [[ -e $ej_flag ]]; then
            if [[ -n $fs_uuid ]] && ! blkid -U "$fs_uuid" >/dev/null 2>&1; then
                # Drive was physically removed after safe eject; re-arm auto-catch-up for next plug-in
                rm -f -- "$ej_flag" 2>/dev/null || true
            elif [[ $if_attached == true ]]; then
                printf 'USB backup drive (%s) is DETACHED (safely ejected and awaiting physical removal); skipping background timer mount.\n' "$mount_path"
                return 0
            fi
        fi
        # Attempt non-blocking fstab mount in case drive was just plugged in (unless awaiting physical removal)
        if [[ -n $fs_uuid && ! -e "$mount_path/.oscar-ejected" && ! -e $ej_flag ]]; then
            mount "$mount_path" 2>/dev/null || true
        fi
    fi

    if ! is_drive_attached "$mount_path" "$fs_uuid"; then
        if [[ $if_attached == true ]]; then
            printf 'USB backup drive (%s) is currently DETACHED; OSCAR continues recording on internal storage and will catch up automatically when reconnected.\n' "$mount_path"
            return 0
        fi
        fail "USB backup drive is not attached at $mount_path. Plug in the drive (or run \`sudo bash oscar.sh usb-backup attach\`)."
    fi

    acquire_storage_lock 120
    cleanup_orphaned_usb_stage_volumes || true

    local dep_id root_dep_id ver img pg_img archive_real key_path
    dep_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    root_dep_id=$(awk -F= '$1 == "deployment_id" { print $2; exit }' "$mount_path/OSCAR-Backup/.oscar-usb-backup-root" | tr -d '\r')
    [[ $dep_id == "$root_dep_id" ]] ||
        fail "USB backup drive belongs to deployment $root_dep_id, not active deployment $dep_id."

    ver=$(oscar_version)
    img="oscar:$ver"
    pg_img="oscar-postgis:$ver"
    archive_real=$(resolve_archive_dir)
    key_path=$(ensure_backup_key)

    compose ps --status running --services | grep -Fxq postgres ||
        fail 'PostgreSQL container must be running to capture an online backup.'

    # Keep EXIT-trap cleanup state in script-level variables (not function-local):
    # on Linux GNU Bash 4.4+/5.x, a set -e command failure unwinds cmd_sync's
    # local scope before running the EXIT trap, which would hide local variables.
    _usb_sync_resume_gateway=false
    _usb_sync_resume_oscar=false
    _usb_sync_pg_stage_vol=''
    _usb_sync_scratch_dir=''
    _usb_sync_uncommitted_snap_id=''
    _usb_sync_uncommitted_backup_root=''
    _usb_sync_uncommitted_pg_rel=''
    cleanup_quiesce() {
        local rc=$?
        set +e
        trap '' HUP INT TERM
        # A failed base backup, verify, or tar-to-USB must not strand a database-sized staging volume or scratch dir.
        [[ -z ${_usb_sync_scratch_dir:-} ]] || rm -rf -- "$_usb_sync_scratch_dir" 2>/dev/null || true
        _usb_sync_scratch_dir=''
        [[ -z ${_usb_sync_pg_stage_vol:-} ]] || docker volume rm -f "$_usb_sync_pg_stage_vol" >/dev/null 2>&1 || true
        _usb_sync_pg_stage_vol=''
        if [[ -n ${_usb_sync_uncommitted_snap_id:-} && -n ${_usb_sync_uncommitted_backup_root:-} ]]; then
            local _br=$_usb_sync_uncommitted_backup_root
            local _sid=$_usb_sync_uncommitted_snap_id
            local _latest_sid=''
            if [[ -f "$_br/LATEST" && ! -L "$_br/LATEST" ]]; then
                _latest_sid=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$_br/LATEST" 2>/dev/null | tr -d '\r[:space:]' || true)
            fi
            if [[ $_latest_sid != "$_sid" ]]; then
                rm -rf -- "$_br/snapshots/$_sid.partial" "$_br/snapshots/$_sid" 2>/dev/null || true
                local _latest_idx=''
                [[ -n $_latest_sid && -f "$_br/snapshots/$_latest_sid/pack-index.txt" ]] && _latest_idx="$_br/snapshots/$_latest_sid/pack-index.txt"
                local _created_list="$_br/packs/state/.staged-${_sid}-created-packs.list"
                local _rel_p
                if [[ -f $_created_list ]]; then
                    while IFS= read -r _rel_p || [[ -n $_rel_p ]]; do
                        [[ -n $_rel_p && $_rel_p =~ ^packs/(archive|state|postgres)/[A-Za-z0-9._-]+\.tar$ ]] || continue
                        if [[ -z $_latest_idx ]] || ! grep -Fq "  $_rel_p" "$_latest_idx" 2>/dev/null; then
                            rm -f -- "$_br/$_rel_p" "$_br/$_rel_p.sha256" "$_br/$_rel_p.tree" 2>/dev/null || true
                        fi
                    done <"$_created_list"
                fi
                if [[ -n ${_usb_sync_uncommitted_pg_rel:-} ]]; then
                    if [[ -z $_latest_idx ]] || ! grep -Fq "  $_usb_sync_uncommitted_pg_rel" "$_latest_idx" 2>/dev/null; then
                        rm -f -- "$_br/$_usb_sync_uncommitted_pg_rel" "$_br/$_usb_sync_uncommitted_pg_rel.sha256" 2>/dev/null || true
                    fi
                fi
                rm -f -- "$_br/packs/state/.staged-${_sid}-"* 2>/dev/null || true
            fi
            _usb_sync_uncommitted_snap_id=''
            _usb_sync_uncommitted_backup_root=''
            _usb_sync_uncommitted_pg_rel=''
        fi
        if [[ ${_usb_sync_resume_oscar:-false} == true || ${_usb_sync_resume_gateway:-false} == true ]]; then
            local -a svcs=()
            [[ ${_usb_sync_resume_oscar:-false} == true ]] && svcs+=(oscar)
            [[ ${_usb_sync_resume_gateway:-false} == true ]] && svcs+=(gateway)
            compose up --detach --no-build --pull never --wait --wait-timeout 240 "${svcs[@]}" >/dev/null 2>&1 || true
            _usb_sync_resume_oscar=false
            _usb_sync_resume_gateway=false
        fi
        return "$rc"
    }
    trap cleanup_quiesce EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ $quiesce == true ]]; then
        compose ps --status running --services | grep -Fxq gateway && _usb_sync_resume_gateway=true || true
        compose ps --status running --services | grep -Fxq oscar && _usb_sync_resume_oscar=true || true
        $_usb_sync_resume_gateway && compose stop gateway >/dev/null
        $_usb_sync_resume_oscar && compose stop oscar >/dev/null
    fi

    local ts ts_iso rand snap_id work pg_cid lsn epoch_id
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    ts_iso="${ts:0:4}-${ts:4:2}-${ts:6:2}T${ts:9:2}:${ts:11:2}:${ts:13:2}Z"
    rand=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
    snap_id="${ts}-${rand}"
    work="$mount_path/OSCAR-Backup/snapshots/$snap_id.partial"
    _usb_sync_uncommitted_snap_id=$snap_id
    _usb_sync_uncommitted_backup_root="$mount_path/OSCAR-Backup"
    rm -rf -- "$work"
    mkdir -p "$work"

    heading "Syncing incremental backup snapshot $snap_id (quiesce=$quiesce)"
    pg_cid=$(compose ps --quiet postgres | tr -d '[:space:]')
    [[ -n $pg_cid ]] || fail 'Could not resolve running PostgreSQL container ID.'

    # Query current LSN, UUID, and live gis database size for adaptive pg_basebackup cadence
    local meta_line pg_db_bytes=0
    meta_line=$(docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network "container:$pg_cid" --read-only --cap-drop ALL \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --security-opt no-new-privileges --user 999:999 --entrypoint sh \
        --volume "$script_dir/secrets/postgres-bootstrap-password.txt:/run/secrets/pg_pass:ro" \
        "$pg_img" -eu -c '
        PGPASSWORD=$(cat /run/secrets/pg_pass)
        export PGPASSWORD
        psql "host=127.0.0.1 port=5432 user=oscar_bootstrap dbname=gis" --tuples-only --no-align \
            --command "SELECT pg_current_wal_lsn()::text || '\''|'\'' || gen_random_uuid()::text || '\''|'\'' || pg_database_size('\''gis'\'')::text;"
    ' | tr -d '[:space:]')
    IFS='|' read -r lsn epoch_id pg_db_bytes <<<"$meta_line"
    [[ $pg_db_bytes =~ ^[0-9]+$ ]] || pg_db_bytes=0

    # Adaptive PostgreSQL base-backup deduplication:
    # Scheduled continual ticks reuse the latest verified packs/postgres/pg-*.tar
    # within the DB-size-adaptive window (<1 GiB: 15m, 1-4 GiB: 60m, >=4 GiB: 180m)
    # to eliminate 30x-75x unnecessary multi-year USB NVMe write wear, while manual
    # sync, eject, attach, occasional mode, and --quiesce ALWAYS capture a fresh base backup.
    local pg_pack_rel='' pg_pack_sha='' reused_pg_pack=false
    local sync_mode=full
    if [[ $full_reconcile == true ]]; then
        sync_mode=full-reconcile
    elif [[ $scheduled == true && $quiesce == false && $mode == continual ]]; then
        sync_mode=incremental
        local pg_interval_min
        pg_interval_min=$(adaptive_pg_basebackup_interval_minutes "$pg_db_bytes")
        if ((pg_interval_min > 0)) && [[ -f "$mount_path/OSCAR-Backup/LATEST" && ! -L "$mount_path/OSCAR-Backup/LATEST" ]]; then
            local prev_snap prev_pg_rel prev_pg_file prev_pg_sha prev_mtime now_epoch
            prev_snap=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$mount_path/OSCAR-Backup/LATEST" | tr -d '\r[:space:]')
            if valid_snapshot_id "$prev_snap" && [[ -f "$mount_path/OSCAR-Backup/snapshots/$prev_snap/pack-index.txt" && ! -L "$mount_path/OSCAR-Backup/snapshots/$prev_snap/pack-index.txt" ]]; then
                prev_pg_rel=$(awk '$2 ~ /^packs\/postgres\/pg-.*\.tar$/ { print $2; exit }' "$mount_path/OSCAR-Backup/snapshots/$prev_snap/pack-index.txt")
                prev_pg_file="$mount_path/OSCAR-Backup/$prev_pg_rel"
                if [[ -n $prev_pg_rel && -f $prev_pg_file && -f "$prev_pg_file.sha256" ]]; then
                    prev_mtime=$(stat -c %Y "$prev_pg_file" 2>/dev/null || echo 0)
                    now_epoch=$(date -u +%s)
                    if [[ $prev_mtime =~ ^[0-9]+$ ]] && ((now_epoch >= prev_mtime && (now_epoch - prev_mtime) < pg_interval_min * 60)); then
                        prev_pg_sha=$(awk '{print $1; exit}' "$prev_pg_file.sha256")
                        if [[ $prev_pg_sha =~ ^[0-9a-f]{64}$ ]]; then
                            pg_pack_rel=$prev_pg_rel
                            pg_pack_sha=$prev_pg_sha
                            reused_pg_pack=true
                            printf 'Reusing verified PostgreSQL base pack %s (age=%ds < adaptive %dm interval)\n' \
                                "$pg_pack_rel" "$((now_epoch - prev_mtime))" "$pg_interval_min"
                        fi
                    fi
                fi
            fi
        fi
    fi

    if [[ $reused_pg_pack != true ]]; then
        _usb_sync_pg_stage_vol="oscar_usb_pgstage_${rand}"
        docker volume create --label com.oscar.ephemeral=usb-stage "$_usb_sync_pg_stage_vol" >/dev/null
        docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --user 0:0 --entrypoint sh \
            --memory=512m --pids-limit=256 --oom-score-adj=500 \
            --volume "${_usb_sync_pg_stage_vol}:/pgbackup" "$pg_img" -eu -c 'rm -rf /pgbackup/* && chown 999:999 /pgbackup && chmod 0700 /pgbackup'
        docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network "container:$pg_cid" --read-only --cap-drop ALL \
            --cpus=1 --cpu-shares=128 --memory=512m --pids-limit=256 --oom-score-adj=500 \
            --security-opt no-new-privileges --tmpfs /tmp:rw,noexec,nosuid,nodev \
            --user 999:999 --entrypoint sh \
            --volume "${_usb_sync_pg_stage_vol}:/pgbackup" \
            --volume "$script_dir/secrets/postgres-bootstrap-password.txt:/run/secrets/pg_pass:ro" \
            "$pg_img" -eu -c '
            PGPASSWORD=$(cat /run/secrets/pg_pass)
            export PGPASSWORD
            exec pg_basebackup --pgdata=/pgbackup --username=oscar_bootstrap \
                --dbname="host=127.0.0.1 port=5432 dbname=gis" --format=plain \
                --wal-method=stream --checkpoint=fast
        '
        # Verify PostgreSQL base backup integrity immediately while in volume staging
        docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --cap-drop ALL --cap-add DAC_READ_SEARCH \
            --cpus=1 --cpu-shares=128 --memory=512m --pids-limit=256 --oom-score-adj=500 \
            --security-opt no-new-privileges --user 999:999 --entrypoint pg_verifybackup \
            --volume "${_usb_sync_pg_stage_vol}:/pgbackup:ro" \
            "$pg_img" --quiet /pgbackup
        pg_pack_rel="packs/postgres/pg-${snap_id}.tar"
        _usb_sync_uncommitted_pg_rel=$pg_pack_rel
        pg_pack_sha=$(docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
            --cpus=1 --cpu-shares=128 --memory=512m --pids-limit=256 --oom-score-adj=500 \
            --user 0:0 --entrypoint sh \
            --volume "${_usb_sync_pg_stage_vol}:/pgbackup:ro" \
            --volume "$mount_path:/backup" \
            "$img" -eu -c "mkdir -p '/backup/OSCAR-Backup/packs/postgres' && tar -C /pgbackup -cf '/backup/OSCAR-Backup/${pg_pack_rel}.tmp' . && mv -f '/backup/OSCAR-Backup/${pg_pack_rel}.tmp' '/backup/OSCAR-Backup/${pg_pack_rel}' && sha=\$(sha256sum '/backup/OSCAR-Backup/${pg_pack_rel}' | awk '{print \$1}') && printf '%s  %s\n' \"\$sha\" 'pg-${snap_id}.tar' >'/backup/OSCAR-Backup/${pg_pack_rel}.sha256' && chmod -R a+rX '/backup/OSCAR-Backup/packs/postgres' && printf '%s\n' \"\$sha\"" | tr -d '[:space:]')
        docker volume rm -f "$_usb_sync_pg_stage_vol" >/dev/null 2>&1 || true
        _usb_sync_pg_stage_vol=''
        [[ $pg_pack_sha =~ ^[0-9a-f]{64}$ ]] || fail "Failed recording SHA-256 for PostgreSQL pack $pg_pack_rel."
    fi

    local -a extra_vols=()
    local ra_dir="$(dirname "$archive_real")/remote-access"
    if [[ -d $ra_dir && -f "$ra_dir/tunnel.env" && ! -L "$ra_dir/tunnel.env" ]]; then
        extra_vols+=(--volume "$ra_dir:/remote-access-src:ro")
    fi

    _usb_sync_scratch_dir=$(mktemp -d "${TMPDIR:-/var/tmp}/oscar-usb-sync-scratch.XXXXXX")
    chmod 0700 "$_usb_sync_scratch_dir"

    docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --cpus=1 --cpu-shares=128 --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=256m \
        --env OSCAR_USB_ENGINE_SCRATCH=/scratch \
        --env "OSCAR_USB_FULL_STATE_SCAN_INTERVAL_SECONDS=${OSCAR_USB_FULL_STATE_SCAN_INTERVAL_SECONDS:-604800}" \
        --env "OSCAR_USB_FULL_RECONCILE=$(if [[ $full_reconcile == true ]]; then echo 1; else echo "${OSCAR_USB_FULL_RECONCILE:-0}"; fi)" \
        --user 0:0 --entrypoint bash \
        --volume "$engine_script:/engine.sh:ro" \
        --volume "$_usb_sync_scratch_dir:/scratch" \
        --volume "${state_volume}:/state:ro" \
        --volume "$archive_real:/archive:ro" \
        --volume "$script_dir:/deployment:ro" \
        --volume "$key_path:/backup-key.txt:ro" \
        --volume "$mount_path:/backup" \
        "${extra_vols[@]}" \
        "$img" /engine.sh pack-sync "$snap_id" "$dep_id" "$ver" "$mode" "$lsn" "$epoch_id" "$ts_iso" "$pg_pack_rel" "$pg_pack_sha" "$sync_mode" || {
        local sync_rc=$?
        rm -rf -- "$_usb_sync_scratch_dir"
        _usb_sync_scratch_dir=''
        exit "$sync_rc"
    }
    rm -rf -- "$_usb_sync_scratch_dir"
    _usb_sync_scratch_dir=''

    # Verify staged candidate snapshot HMAC, manifest digests, packs & decryptable secrets
    # BEFORE renaming, stamping VERIFIED, advancing LATEST, or pruning any prior snapshot/packs.
    if ! docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --cpus=1 --cpu-shares=128 --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=256m \
        --user 0:0 --entrypoint bash \
        --volume "$engine_script:/engine.sh:ro" \
        --volume "$key_path:/backup-key.txt:ro" \
        --volume "$mount_path:/backup:ro" \
        "$img" /engine.sh verify-snapshot false "$snap_id" >/dev/null; then
        write_host_last_verify_json false "$snap_id" \
            "Pre-commit verification failed for staged snapshot $snap_id; prior LATEST preserved." "$mount_path" || true
        fail "Staged snapshot $snap_id failed cryptographic verification before commit."
    fi

    mv -- "$work" "$mount_path/OSCAR-Backup/snapshots/$snap_id"

    docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --cpus=1 --cpu-shares=128 --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=256m \
        --user 0:0 --entrypoint bash \
        --volume "$engine_script:/engine.sh:ro" \
        --volume "$key_path:/backup-key.txt:ro" \
        --volume "$mount_path:/backup" \
        "$img" /engine.sh commit-latest "$snap_id" "$ts_iso"

    _usb_sync_uncommitted_snap_id=''
    _usb_sync_uncommitted_backup_root=''
    _usb_sync_uncommitted_pg_rel=''

    write_host_last_verify_json true "$snap_id" \
        "Snapshot $snap_id passed HMAC, SHA-256 manifest, pack, and encrypted-secret verification." "$mount_path" "$ts_iso" || true

    if $_usb_sync_resume_oscar || $_usb_sync_resume_gateway; then
        local -a svcs=()
        $_usb_sync_resume_oscar && svcs+=(oscar)
        $_usb_sync_resume_gateway && svcs+=(gateway)
        compose up --detach --no-build --pull never --wait --wait-timeout 240 "${svcs[@]}"
        _usb_sync_resume_oscar=false
        _usb_sync_resume_gateway=false
    fi
    trap - EXIT HUP INT TERM
    write_agent_status_json >/dev/null 2>&1 || true
    printf 'Incremental backup sync COMPLETE: snapshot=%s (portal downtime: %s)\n' \
        "$snap_id" "$(if $quiesce; then echo 'brief quiesce'; else echo '0s — remained online'; fi)"
}

cmd_eject() {
    require_root
    [[ -f $config_file ]] || fail 'No USB backup drive is configured.'
    local no_sync=false
    while (($#)); do
        case $1 in
            --no-sync) no_sync=true; shift ;;
            *) fail "Unknown eject option: $1" ;;
        esac
    done

    local mount_path fs_uuid fs_type
    mount_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
    fs_uuid=$(usb_cfg_value USB_BACKUP_FS_UUID '')
    fs_type=$(usb_cfg_value USB_BACKUP_FILESYSTEM 'ntfs')

    if ! is_drive_attached "$mount_path" "$fs_uuid"; then
        install -d -m 0700 "$(dirname "$config_file")" 2>/dev/null || true
        printf 'ejected_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$(ejected_flag_file)" 2>/dev/null || true
        write_agent_status_json >/dev/null 2>&1 || true
        printf 'USB backup drive (%s) is already unmounted / detached. Safe to unplug.\n' "$mount_path"
        return 0
    fi

    if [[ $no_sync == false ]]; then
        heading 'Running final delta sync before safe USB eject'
        cmd_sync
    fi

    acquire_storage_lock 120
    sync
    if [[ -n $fs_uuid ]] || (command -v findmnt >/dev/null 2>&1 && findmnt -rn -M "$mount_path" >/dev/null 2>&1); then
        umount "$mount_path"
    else
        printf 'ejected_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$mount_path/.oscar-ejected"
    fi
    install -d -m 0700 "$(dirname "$config_file")" 2>/dev/null || true
    printf 'ejected_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$(ejected_flag_file)"
    sync
    write_agent_status_json >/dev/null 2>&1 || true
    cat <<EOF

================================================================================
SAFE TO UNPLUG: $mount_path has been flushed and cleanly unmounted.
- OSCAR remains 100% online and continues recording on internal NVMe storage.
- Plug the USB NVMe SSD into your laptop and run COPY-TO-ANOTHER-DRIVE.bat
  (Windows) or ./copy-to-another-drive.sh (macOS/Linux) to copy new packs.
- When finished, plug the USB NVMe SSD back into the OSCAR USB 3.x port; OSCAR
  will automatically pull in all data recorded while the drive was away.
================================================================================
EOF
}

cmd_attach() {
    require_root
    [[ -f $config_file ]] || fail 'No USB backup drive is configured.'
    local quiet_if_busy=false
    while (($#)); do
        case $1 in
            --quiet-if-busy) quiet_if_busy=true; shift ;;
            *) fail "Unknown attach option: $1" ;;
        esac
    done

    local mount_path fs_uuid
    mount_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
    fs_uuid=$(usb_cfg_value USB_BACKUP_FS_UUID '')

    rm -f -- "$mount_path/.oscar-ejected" "$(ejected_flag_file)" 2>/dev/null || true
    if [[ -n $fs_uuid ]] && ! findmnt -rn -M "$mount_path" >/dev/null 2>&1; then
        mount "$mount_path" || {
            [[ $quiet_if_busy == true ]] && exit 0
            fail "Could not mount USB backup drive at $mount_path (check USB cable / lsblk)."
        }
    fi
    is_drive_attached "$mount_path" "$fs_uuid" ||
        fail "Drive at $mount_path does not contain a valid OSCAR-Backup/.oscar-usb-backup-root marker."

    heading 'USB backup drive attached — pulling in all data recorded while disconnected'
    cmd_sync
}

cmd_status() {
    heading 'OSCAR Continual / USB NVMe Backup Status'
    if [[ ! -f $config_file ]]; then
        printf 'Status: UNCONFIGURED (run `sudo bash oscar.sh usb-backup prepare-drive ...` to set up)\n'
        return 0
    fi
    local mount_path mode interval fs_uuid fs_type
    mount_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
    mode=$(usb_cfg_value USB_BACKUP_MODE 'disabled')
    interval=$(usb_cfg_value USB_BACKUP_INTERVAL_MINUTES '15')
    fs_uuid=$(usb_cfg_value USB_BACKUP_FS_UUID '')
    fs_type=$(usb_cfg_value USB_BACKUP_FILESYSTEM 'ntfs')

    printf 'Configured Mode:       %s' "$mode"
    [[ $mode == continual ]] && printf ' (every %s min + USB hotplug auto-catch-up)' "$interval"
    printf '\n'
    printf 'Mount / Target Path:   %s (filesystem=%s%s)\n' "$mount_path" "$fs_type" "${fs_uuid:+, uuid=$fs_uuid}"

    if command -v systemctl >/dev/null 2>&1 && [[ $skip_systemd != 1 ]]; then
        local tmr_state
        tmr_state=$(systemctl is-active oscar-continual-backup.timer 2>/dev/null || echo inactive)
        printf 'Systemd Timer State:   %s\n' "$tmr_state"
    fi

    if is_drive_attached "$mount_path" "$fs_uuid"; then
        local free_human used_human
        free_human=$(df -h "$mount_path" | awk 'NR==2 {print $4}')
        used_human=$(du -sh "$mount_path/OSCAR-Backup" 2>/dev/null | awk '{print $1}' || echo unknown)
        printf 'Drive State:           ATTACHED (%s used by OSCAR-Backup, %s free on drive)\n' "$used_human" "$free_human"
        if [[ -f "$mount_path/OSCAR-Backup/LATEST" && ! -L "$mount_path/OSCAR-Backup/LATEST" ]]; then
            local snap_id snap_dir
            snap_id=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$mount_path/OSCAR-Backup/LATEST" | tr -d '\r')
            if valid_snapshot_id "$snap_id"; then
                snap_dir="$mount_path/OSCAR-Backup/snapshots/$snap_id"
                printf 'Latest Verified Point: %s\n' "$snap_id"
                if [[ -f "$snap_dir/epoch.json" && ! -L "$snap_dir/epoch.json" ]]; then
                    awk -F'"' '
                        /"createdAt"/ { printf "Snapshot UTC Time:     %s\n", $4 }
                        /"postgresLsn"/ { printf "PostgreSQL LSN:        %s\n", $4 }
                    ' "$snap_dir/epoch.json"
                    awk -F': ' '
                        /"archivePackCount"/ { gsub(/[, ]/, "", $2); printf "Sealed Archive Packs:  %s\n", $2 }
                        /"statePackCount"/   { gsub(/[, ]/, "", $2); printf "State Media/CSV Packs: %s\n", $2 }
                        /"immutableStateFileCount"/ { gsub(/[, }]/, "", $2); printf "Tracked Media/CSV Files: %s\n", $2 }
                    ' "$snap_dir/epoch.json"
                fi
            else
                printf 'Latest Verified Point: (rejected invalid snapshot_id in LATEST)\n'
            fi
        else
            printf 'Latest Verified Point: NONE (run `sudo bash oscar.sh usb-backup sync`)\n'
        fi
    else
        printf 'Drive State:           DETACHED / UNPLUGGED (OSCAR continues recording normally; plug drive back in to auto-catch-up)\n'
    fi
}

cmd_verify() {
    require_root
    disable_usb_autosuspend
    local from_path='' key_path='' deep=false
    while (($#)); do
        case $1 in
            --from) from_path=${2:?missing --from}; shift 2 ;;
            --backup-key) key_path=${2:?missing --backup-key}; shift 2 ;;
            --deep) deep=true; shift ;;
            *) fail "Unknown verify option: $1" ;;
        esac
    done
    [[ -n $from_path ]] || from_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
    [[ -n $from_path && -d "$from_path/OSCAR-Backup" ]] || fail "OSCAR-Backup directory not found under: ${from_path:-<unspecified>}"
    [[ -n $key_path ]] || key_path="$script_dir/secrets/backup-key.txt"
    [[ -f $key_path ]] || fail "Backup key file not found: $key_path"

    local ver img pg_img snap_id from_real
    ver=$(oscar_version)
    img="oscar:$ver"
    pg_img="oscar-postgis:$ver"
    from_real=$(realpath -- "$from_path")

    if ! snap_id=$(docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=256m \
        --user 0:0 --entrypoint bash \
        --volume "$engine_script:/engine.sh:ro" \
        --volume "$(realpath -- "$key_path"):/backup-key.txt:ro" \
        --volume "$from_real:/backup:ro" \
        "$img" /engine.sh verify-snapshot "$deep" | tr -d '[:space:]'); then
        write_host_last_verify_json false "" "USB backup snapshot HMAC/manifest verification failed." "$from_real" || true
        fail "USB backup snapshot verification failed for $from_real."
    fi

    local pg_tar_rel
    pg_tar_rel=$(resolve_snapshot_pg_tar_rel "$from_real/OSCAR-Backup" "$snap_id")

    local pg_verify_vol="oscar_usb_pgverify_${snap_id//[^a-zA-Z0-9]/}"
    docker volume create --label com.oscar.ephemeral=usb-stage "$pg_verify_vol" >/dev/null
    if ! docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --user 0:0 --entrypoint sh \
        --volume "$from_real:/backup:ro" \
        --volume "${pg_verify_vol}:/pgbackup" \
        "$img" -eu -c "tar -C /pgbackup --no-same-owner -xf '/backup/OSCAR-Backup/$pg_tar_rel' && chown -R 999:999 /pgbackup"; then
        docker volume rm -f "$pg_verify_vol" >/dev/null 2>&1 || true
        write_host_last_verify_json false "$snap_id" "Failed extracting PostgreSQL base backup pack during verification." "$from_real" || true
        fail "Failed extracting PostgreSQL base backup pack for snapshot $snap_id."
    fi
    if ! docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --cap-drop ALL --cap-add DAC_READ_SEARCH \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --security-opt no-new-privileges --user 999:999 --entrypoint pg_verifybackup \
        --volume "${pg_verify_vol}:/pgbackup:ro" \
        "$pg_img" --quiet /pgbackup; then
        docker volume rm -f "$pg_verify_vol" >/dev/null 2>&1 || true
        write_host_last_verify_json false "$snap_id" "pg_verifybackup failed for snapshot $snap_id." "$from_real" || true
        fail "pg_verifybackup failed for snapshot $snap_id."
    fi
    docker volume rm -f "$pg_verify_vol" >/dev/null 2>&1 || true

    write_host_last_verify_json true "$snap_id" \
        "Snapshot $snap_id passed HMAC, SHA-256 manifests, packs, secrets, and pg_verifybackup (deep=$deep)." "$from_real" || true
    printf 'VERIFIED OK: USB incremental backup snapshot %s (HMAC, SHA-256 manifests, packs, secrets, and pg_verifybackup all valid).\n' "$snap_id"
}

cmd_restore() {
    require_root
    disable_usb_autosuspend
    local from_path='' key_path='' target_archive='' confirm=''
    while (($#)); do
        case $1 in
            --from) from_path=${2:?missing --from}; shift 2 ;;
            --backup-key) key_path=${2:?missing --backup-key}; shift 2 ;;
            --archive-dir) target_archive=${2:?missing --archive-dir}; shift 2 ;;
            --confirm) confirm=${2:?missing --confirm}; shift 2 ;;
            *) fail "Unknown restore option: $1" ;;
        esac
    done
    [[ $confirm == RESTORE ]] || fail 'Restore overwrites target PostgreSQL, state, archive, and credentials. Re-run with --confirm RESTORE'
    [[ -n $from_path ]] || from_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
    [[ -n $from_path && -d "$from_path/OSCAR-Backup" ]] || fail "OSCAR-Backup directory not found under: ${from_path:-<unspecified>}"
    from_path=$(realpath -- "$from_path")
    [[ -n $key_path ]] || key_path="$script_dir/secrets/backup-key.txt"
    [[ -f $key_path ]] || fail "Backup key file not found: $key_path (supply --backup-key /path/to/backup-key.txt)"
    key_path=$(realpath -- "$key_path")

    # Acquire the unified deployment storage lock before mutating or racing with oscar-storage.sh.
    # On cold-host restores where .env does not exist yet, lock using the carrier's deployment_id
    # (falling back to 'uninitialized') and also lock restored_dep_id once credentials are decrypted.
    local initial_lock_dep_id=''
    if [[ -f "$script_dir/.env" ]]; then
        initial_lock_dep_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    fi
    if [[ -z $initial_lock_dep_id && -f "$from_path/OSCAR-Backup/.oscar-usb-backup-root" && ! -L "$from_path/OSCAR-Backup/.oscar-usb-backup-root" ]]; then
        initial_lock_dep_id=$(awk -F= '$1 == "deployment_id" { print $2; exit }' "$from_path/OSCAR-Backup/.oscar-usb-backup-root" | tr -d '\r[:space:]')
    fi
    if ! valid_lock_deployment_id "$initial_lock_dep_id"; then
        initial_lock_dep_id='uninitialized'
    fi
    acquire_storage_lock 120 "$initial_lock_dep_id" 9

    # If this is a brand-new air-gapped machine with offline-images.tar, load images automatically if needed
    local ver
    ver=$(oscar_version)
    if ! docker image inspect "oscar:$ver" >/dev/null 2>&1 && [[ -f "$script_dir/offline-images.tar" ]]; then
        heading 'Loading offline container images on replacement host'
        docker load --input "$script_dir/offline-images.tar" >/dev/null
    fi
    docker image inspect "oscar:$ver" >/dev/null 2>&1 ||
        fail "Required image oscar:$ver is not loaded. Run \`sudo bash oscar.sh prepare-host --offline\` or build/load images first."
    docker image inspect "oscar-postgis:$ver" >/dev/null 2>&1 ||
        fail "Required image oscar-postgis:$ver is not loaded."

    heading 'Step 1/5 — Deep-verifying USB backup cryptographic HMAC, packs & PostgreSQL base backup'
    cmd_verify --from "$from_path" --backup-key "$key_path" --deep

    local snap_id
    [[ -f "$from_path/OSCAR-Backup/LATEST" && ! -L "$from_path/OSCAR-Backup/LATEST" ]] || fail 'Missing or unsafe LATEST file on USB backup drive.'
    snap_id=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$from_path/OSCAR-Backup/LATEST" | tr -d '\r')
    valid_snapshot_id "$snap_id" || fail "Invalid snapshot_id in LATEST: $snap_id"
    local snap_dir="$from_path/OSCAR-Backup/snapshots/$snap_id"

    RESTORE_CREDS_STAGE=$(mktemp -d "${TMPDIR:-/tmp}/oscar-usb-creds.XXXXXX")
    chmod 0700 "$RESTORE_CREDS_STAGE"
    cleanup_restore_creds_stage() { local rc=$?; set +e; trap '' HUP INT TERM; rm -rf -- "${RESTORE_CREDS_STAGE:-}"; return "$rc"; }
    trap cleanup_restore_creds_stage EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    local creds_stage=$RESTORE_CREDS_STAGE

    docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m \
        --user "$(id -u):$(id -g)" --entrypoint bash \
        --volume "$engine_script:/engine.sh:ro" \
        --volume "$key_path:/backup-key.txt:ro" \
        --volume "$from_path:/backup:ro" \
        --volume "$creds_stage:/restore-creds" \
        "oscar:$ver" /engine.sh decrypt-credentials "$snap_id"

    local restored_dep_id
    restored_dep_id=$(env_value OSCAR_DEPLOYMENT_ID '' "$creds_stage/.env")
    [[ -n $restored_dep_id ]] || fail 'Restored .env does not contain a valid OSCAR_DEPLOYMENT_ID.'
    if valid_lock_deployment_id "$restored_dep_id" && [[ $restored_dep_id != "$initial_lock_dep_id" ]]; then
        acquire_storage_lock 120 "$restored_dep_id" 10
    fi

    # Preserve pre-existing credentials if restoring over an initialized host
    if [[ -f "$script_dir/.env" ]]; then
        compose stop gateway oscar postgres >/dev/null 2>&1 || true
        local safety="$script_dir/pre-restore-usb-$snap_id"
        mkdir -p "$safety"
        chmod 0700 "$safety"
        cp -a "$script_dir/.env" "$safety/" 2>/dev/null || true
        [[ -d "$script_dir/secrets" ]] && cp -a "$script_dir/secrets" "$safety/" || true
        [[ -d "$script_dir/tls" ]] && cp -a "$script_dir/tls" "$safety/" || true
    fi

    heading 'Step 2/5 — Installing restored credentials, storage roots & deployment-labeled volumes'
    if [[ -z $target_archive ]]; then
        if [[ -f "$script_dir/.env" ]]; then
            target_archive=$(resolve_archive_dir)
        else
            target_archive=$(resolve_archive_dir '../oscar-storage/archive')
        fi
    else
        target_archive=$(realpath -m -- "$target_archive")
    fi

    # Update OSCAR_ARCHIVE_DIR and OSCAR_VERSION in restored .env for the target machine
    awk -F= -v arch="$target_archive" -v v="$ver" '
        $1 == "OSCAR_ARCHIVE_DIR" { print "OSCAR_ARCHIVE_DIR=" arch; next }
        $1 == "OSCAR_VERSION"     { print "OSCAR_VERSION=" v; next }
        $1 == "OSCAR_BACKUP_MODE" { print "OSCAR_BACKUP_MODE=disabled"; next }
        $1 == "OSCAR_BACKUP_DIR"  { next }
        $1 == "OSCAR_WAL_ARCHIVE_DIR" { next }
        { print }
    ' "$creds_stage/.env" >"$creds_stage/.env.normalized"
    mv -f -- "$creds_stage/.env.normalized" "$creds_stage/.env"

    rm -rf -- "$script_dir/secrets" "$script_dir/tls"
    cp -f -- "$creds_stage/.env" "$script_dir/.env"
    cp -a -- "$creds_stage/secrets" "$script_dir/secrets"
    cp -a -- "$creds_stage/tls" "$script_dir/tls"
    chmod 0700 "$script_dir/secrets" "$script_dir/tls"
    chmod 0644 "$script_dir"/secrets/*.txt "$script_dir/tls/server.crt" "$script_dir/tls/server.key"
    [[ -f "$script_dir/tls/local-ca.crt" && ! -L "$script_dir/tls/local-ca.crt" ]] && chmod 0644 "$script_dir/tls/local-ca.crt" || true
    [[ -f "$script_dir/tls/local-ca.key" && ! -L "$script_dir/tls/local-ca.key" ]] && chmod 0600 "$script_dir/tls/local-ca.key" || true
    [[ -f "$script_dir/secrets/backup-key.txt" ]] && chmod 0600 "$script_dir/secrets/backup-key.txt" || true
    chmod 0600 "$script_dir/.env"

    if [[ -d "$creds_stage/remote-access" && -f "$creds_stage/remote-access/tunnel.env" ]]; then
        local target_ra_dir="$(dirname "$target_archive")/remote-access"
        local target_state_dir="$target_ra_dir/state"
        install -d -m 0700 "$target_ra_dir" "$target_state_dir"
        chown 10002:10002 "$target_state_dir" 2>/dev/null || chmod 0777 "$target_state_dir" 2>/dev/null || true
        if [[ -f "$creds_stage/remote-access/tunnel-auth-key.txt" ]]; then
            cp -f "$creds_stage/remote-access/tunnel-auth-key.txt" "$target_ra_dir/tunnel-auth-key.txt"
            chown 10002:10002 "$target_ra_dir/tunnel-auth-key.txt" 2>/dev/null || chmod 0644 "$target_ra_dir/tunnel-auth-key.txt"
            chmod 0400 "$target_ra_dir/tunnel-auth-key.txt" 2>/dev/null || true
        fi
        if [[ -f "$creds_stage/remote-access/tailscaled.state" ]]; then
            install -d -m 0700 "$target_state_dir/node"
            cp -f "$creds_stage/remote-access/tailscaled.state" "$target_state_dir/node/tailscaled.state"
            chown -R 10002:10002 "$target_state_dir" 2>/dev/null || true
            chmod 0600 "$target_state_dir/node/tailscaled.state" 2>/dev/null || true
        fi
        awk -F= -v keyf="$target_ra_dir/tunnel-auth-key.txt" -v sdir="$target_state_dir" '
            $1 == "TUNNEL_AUTH_KEY_FILE" { print "TUNNEL_AUTH_KEY_FILE=" keyf; next }
            $1 == "TUNNEL_STATE_DIR" { print "TUNNEL_STATE_DIR=" sdir; next }
            { print }
        ' "$creds_stage/remote-access/tunnel.env" >"$target_ra_dir/tunnel.env"
        chmod 0600 "$target_ra_dir/tunnel.env"
    fi

    # Ensure external volumes exist with exact deployment_id label
    local vol existing_lbl
    for vol in "$state_volume" "$postgres_volume"; do
        if docker volume inspect "$vol" >/dev/null 2>&1; then
            existing_lbl=$(docker volume inspect --format '{{ index .Labels "com.botts.oscar.deployment-id" }}' "$vol" 2>/dev/null || true)
            if [[ $existing_lbl != "$restored_dep_id" ]]; then
                docker volume rm -f "$vol" >/dev/null
                docker volume create --label "com.botts.oscar.deployment-id=$restored_dep_id" "$vol" >/dev/null
            fi
        else
            docker volume create --label "com.botts.oscar.deployment-id=$restored_dep_id" "$vol" >/dev/null
        fi
    done

    install -d -o "${EUID:-$(id -u)}" -g 10001 -m 1770 "$target_archive" 2>/dev/null || mkdir -p "$target_archive"
    local claimed_now
    claimed_now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    cat >"$target_archive/.oscar-storage-root" <<EOF
format=oscar-storage-root-identity
version=1
deployment_id=$restored_dep_id
root_kind=archive
adoption=new
claimed_at=$claimed_now
adopted_at=none
adopted_by=none
EOF
    chown "${EUID:-$(id -u)}:${EUID:-$(id -u)}" "$target_archive/.oscar-storage-root" 2>/dev/null || true
    chmod 0600 "$target_archive/.oscar-storage-root"

    heading 'Step 3/5 — Extracting cold Parquet archive packs & OSCAR application state'
    local restore_scratch
    restore_scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/oscar-usb-restore-scratch.XXXXXX")
    chmod 0700 "$restore_scratch"
    docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=256m \
        --env OSCAR_USB_ENGINE_SCRATCH=/scratch \
        --user 0:0 --entrypoint bash \
        --volume "$engine_script:/engine.sh:ro" \
        --volume "$restore_scratch:/scratch" \
        --volume "$from_path:/backup:ro" \
        --volume "${state_volume}:/state" \
        --volume "$target_archive:/archive" \
        "oscar:$ver" /engine.sh extract-restore "$snap_id" || {
        local restore_rc=$?
        rm -rf -- "$restore_scratch"
        exit "$restore_rc"
    }
    rm -rf -- "$restore_scratch"

    heading 'Step 4/5 — Restoring PostgreSQL cluster & promoting onto clean timeline'
    local restore_pg_tar_rel pg_major
    restore_pg_tar_rel=$(resolve_snapshot_pg_tar_rel "$from_path/OSCAR-Backup" "$snap_id")
    pg_major=$(docker image inspect "oscar-postgis:$ver" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null |
        awk -F= '$1 == "PG_MAJOR" { print $2; exit }' | tr -d '\r[:space:]')
    [[ $pg_major =~ ^[1-9][0-9]*$ ]] || fail "Could not determine PG_MAJOR from oscar-postgis:$ver"
    docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --user 0:0 --entrypoint sh \
        --volume "$from_path:/backup:ro" \
        --volume "${postgres_volume}:/var/lib/postgresql" \
        "oscar:$ver" -eu -c '
            pg_major=$1
            tar_rel=$2
            pgdata="/var/lib/postgresql/$pg_major/docker"
            find /var/lib/postgresql -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
            install -d -m 0700 "/var/lib/postgresql/$pg_major" "$pgdata"
            tar -C "$pgdata" --no-same-owner -xf "/backup/OSCAR-Backup/$tar_rel"
            [ -f "$pgdata/PG_VERSION" ] || { echo "Restored PostgreSQL backup is missing PG_VERSION." >&2; exit 1; }
            backup_major=$(tr -d "[:space:]" <"$pgdata/PG_VERSION")
            [ "$backup_major" = "$pg_major" ] || {
                printf "USB backup PostgreSQL major (%s) does not match release PostgreSQL major (%s).\n" "$backup_major" "$pg_major" >&2
                exit 1
            }
            chown -R 999:999 /var/lib/postgresql
            chmod 0700 /var/lib/postgresql "/var/lib/postgresql/$pg_major" "$pgdata"
        ' restore-usb-pg "$pg_major" "$restore_pg_tar_rel"
    local src_tl
    src_tl=$(docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --user 999:999 --entrypoint /usr/local/bin/oscar-prepare-restore \
        --volume "${postgres_volume}:/var/lib/postgresql" \
        "oscar-postgis:$ver" "/var/lib/postgresql/$pg_major/docker" | tr -d '[:space:]')
    [[ $src_tl =~ ^[1-9][0-9]*$ ]] || fail "Invalid source PostgreSQL timeline: $src_tl"

    compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 postgres
    local pg_cid
    pg_cid=$(compose ps --quiet postgres | tr -d '[:space:]')
    docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network "container:$pg_cid" --read-only --cap-drop ALL \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --security-opt no-new-privileges --user 999:999 --entrypoint sh \
        --volume "$script_dir/secrets/postgres-bootstrap-password.txt:/run/secrets/pg_pass:ro" \
        "oscar-postgis:$ver" -eu -c '
        PGPASSWORD=$(cat /run/secrets/pg_pass)
        export PGPASSWORD
        for s in restore_command recovery_target recovery_target_timeline recovery_target_action; do
            psql "host=127.0.0.1 port=5432 user=oscar_bootstrap dbname=gis" -q -c "ALTER SYSTEM RESET $s;"
        done
        psql "host=127.0.0.1 port=5432 user=oscar_bootstrap dbname=gis" -q -c "CHECKPOINT; SELECT pg_reload_conf();"
    ' >/dev/null
    compose stop postgres >/dev/null
    compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 postgres
    pg_cid=$(compose ps --quiet postgres | tr -d '[:space:]')
    if [[ -n $pg_cid ]]; then
        printf 'Refreshing PostgreSQL planner statistics (vacuumdb --analyze-in-stages --jobs=2)...\n'
        docker run --rm --label com.docker.compose.project=oscar-usb-backup --label com.docker.compose.service=usb-backup-engine --network "container:$pg_cid" --read-only --cap-drop ALL \
            --memory=512m --pids-limit=256 --oom-score-adj=500 \
            --security-opt no-new-privileges --tmpfs /tmp:rw,noexec,nosuid,nodev \
            --user 999:999 --entrypoint sh \
            --volume "$script_dir/secrets/postgres-bootstrap-password.txt:/run/secrets/pg_pass:ro" \
            "oscar-postgis:$ver" -eu -c '
            PGPASSWORD=$(cat /run/secrets/pg_pass)
            export PGPASSWORD
            exec vacuumdb --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2 --quiet
        ' </dev/null
    fi

    if [[ ${OSCAR_USB_RESTORE_POSTGRES_ONLY:-0} != 1 ]]; then
        heading 'Step 5/5 — Starting OSCAR application & HTTPS gateway'
        compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 oscar gateway
        if [[ -d "$(dirname "$target_archive")/remote-access" ]]; then
            local ra_ctl=''
            if declare -F oscar_find_ctl_bin >/dev/null 2>&1 && ra_ctl=$(oscar_find_ctl_bin "$script_dir"); then
                OSCAR_RELEASE_DIR="$script_dir" "$ra_ctl" remote-access sync --dir "$script_dir" || true
            fi
        fi
    fi

    rm -rf -- "${RESTORE_CREDS_STAGE:-}"
    trap - EXIT HUP INT TERM
    printf '\nRESTORE COMPLETE: Snapshot %s is now live on https://%s:%s/\n' \
        "$snap_id" "$(env_value OSCAR_HOSTNAME oscar.local)" "$(env_value OSCAR_HTTPS_PORT 443)"
}

json_req_field() {
    local file=$1 key=$2
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$file" "$key" <<'PY' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1], 'r', encoding='utf-8') as fh:
        data = json.load(fh)
    val = data.get(sys.argv[2], '')
    if isinstance(val, bool):
        print('true' if val else 'false')
    elif val is None:
        print('')
    else:
        print(str(val))
except Exception:
    pass
PY
        return 0
    fi
    sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p; s/.*\"$key\"[[:space:]]*:[[:space:]]*\(true\|false\|[0-9][0-9]*\).*/\1/p" "$file" | head -n 1
}

collect_candidate_drives_json() {
    local configured_uuid=${1:-}
    local -A prot_map=()
    local p
    for p in $(protected_base_disks); do
        [[ -n $p ]] && prot_map[$p]=1
    done

    local lsblk_raw
    lsblk_raw=$(lsblk -P -b -o NAME,PKNAME,PATH,TYPE,TRAN,RM,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINT,MODEL -e 1,2,7,11,43 2>/dev/null || true)
    [[ -n $lsblk_raw ]] || { printf '[]'; return 0; }

    local -a disk_names=()
    local -A d_path=() d_tran=() d_rm=() d_size=() d_model=()
    local -A p_path=() p_fstype=() p_label=() p_uuid=() p_mnt=()

    local line NAME PKNAME PATH_VAL TYPE TRAN RM SIZE FSTYPE LABEL UUID MOUNTPOINT MODEL
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        NAME=$(sed -n 's/.*\<NAME="\([^"]*\)".*/\1/p' <<<"$line")
        PKNAME=$(sed -n 's/.*\<PKNAME="\([^"]*\)".*/\1/p' <<<"$line")
        PATH_VAL=$(sed -n 's/.*\<PATH="\([^"]*\)".*/\1/p' <<<"$line")
        TYPE=$(sed -n 's/.*\<TYPE="\([^"]*\)".*/\1/p' <<<"$line")
        TRAN=$(sed -n 's/.*\<TRAN="\([^"]*\)".*/\1/p' <<<"$line")
        RM=$(sed -n 's/.*\<RM="\([^"]*\)".*/\1/p' <<<"$line")
        SIZE=$(sed -n 's/.*\<SIZE="\([^"]*\)".*/\1/p' <<<"$line")
        FSTYPE=$(sed -n 's/.*\<FSTYPE="\([^"]*\)".*/\1/p' <<<"$line")
        LABEL=$(sed -n 's/.*\<LABEL="\([^"]*\)".*/\1/p' <<<"$line")
        UUID=$(sed -n 's/.*\<UUID="\([^"]*\)".*/\1/p' <<<"$line")
        MOUNTPOINT=$(sed -n 's/.*\<MOUNTPOINT="\([^"]*\)".*/\1/p' <<<"$line")
        MODEL=$(sed -n 's/.*\<MODEL="\([^"]*\)".*/\1/p' <<<"$line")

        if [[ $TYPE == disk ]]; then
            [[ -n ${prot_map[$NAME]:-} ]] && continue
            if [[ $TRAN == usb || $RM == 1 || ( -n ${OSCAR_USB_CANDIDATE_ALLOW_DISK:-} && $PATH_VAL == "$OSCAR_USB_CANDIDATE_ALLOW_DISK" ) ]]; then
                disk_names+=("$NAME")
                d_path[$NAME]=$PATH_VAL
                d_tran[$NAME]=${TRAN:-usb}
                d_rm[$NAME]=${RM:-0}
                d_size[$NAME]=${SIZE:-0}
                d_model[$NAME]=${MODEL:-External USB Drive}
                if [[ -n $FSTYPE ]]; then
                    p_path[$NAME]=$PATH_VAL
                    p_fstype[$NAME]=$FSTYPE
                    p_label[$NAME]=$LABEL
                    p_uuid[$NAME]=$UUID
                    p_mnt[$NAME]=$MOUNTPOINT
                fi
            fi
        elif [[ $TYPE == part && -n $PKNAME && -z ${p_path[$PKNAME]:-} ]]; then
            p_path[$PKNAME]=$PATH_VAL
            p_fstype[$PKNAME]=$FSTYPE
            p_label[$PKNAME]=$LABEL
            p_uuid[$PKNAME]=$UUID
            p_mnt[$PKNAME]=$MOUNTPOINT
        fi
    done <<<"$lsblk_raw"

    local out='[' first=true dn sz sz_human is_cfg uuid_val
    for dn in "${disk_names[@]}"; do
        sz=${d_size[$dn]:-0}
        [[ $sz =~ ^[0-9]+$ ]] || sz=0
        sz_human=$(awk -v b="$sz" 'BEGIN {
            if (b >= 1000000000000) printf "%.2f TB", b / 1000000000000.0;
            else if (b >= 1000000000) printf "%.1f GB", b / 1000000000.0;
            else printf "%.1f MB", b / 1000000.0;
        }')
        uuid_val=${p_uuid[$dn]:-}
        is_cfg=false
        [[ -n $configured_uuid && $uuid_val == "$configured_uuid" ]] && is_cfg=true
        $first || out+=','
        first=false
        out+=$(printf '{"device":"%s","partition":"%s","model":"%s","transport":"%s","sizeBytes":%s,"sizeHuman":"%s","fstype":"%s","label":"%s","uuid":"%s","mountpoint":"%s","isConfiguredCarrier":%s}' \
            "$(json_escape "${d_path[$dn]}")" \
            "$(json_escape "${p_path[$dn]:-${d_path[$dn]}}")" \
            "$(json_escape "${d_model[$dn]}")" \
            "$(json_escape "${d_tran[$dn]}")" \
            "$sz" \
            "$(json_escape "$sz_human")" \
            "$(json_escape "${p_fstype[$dn]:-}")" \
            "$(json_escape "${p_label[$dn]:-}")" \
            "$(json_escape "$uuid_val")" \
            "$(json_escape "${p_mnt[$dn]:-}")" \
            "$is_cfg")
    done
    out+=']'
    printf '%s' "$out"
}

usb_bridge_helper() {
    local op=$1
    shift
    python3 -c '
import errno
import json
import os
import secrets
import stat
import sys
import time

op = sys.argv[1]
CONTAINER_UID = 10001
CONTAINER_GID = 10001
MAX_JSON_BYTES = 262144


def split_anchor(path_str: str):
    norm = os.path.normpath(os.path.abspath(path_str))
    marker = "/_data/"
    idx = norm.find(marker)
    if idx != -1:
        anchor = norm[: idx + len("/_data")]
        rel = norm[idx + len(marker) :]
        parts = [p for p in rel.split("/") if p]
        return anchor, parts
    parent = os.path.dirname(norm)
    base = os.path.basename(norm)
    return parent, ([base] if base else [])


def open_safe_dir(path_str: str, create: bool = False, mode: int = 0o700) -> int:
    anchor, parts = split_anchor(path_str)
    if not os.path.isdir(anchor):
        if create:
            os.makedirs(anchor, mode=0o755, exist_ok=True)
        else:
            raise FileNotFoundError(anchor)
    cur_fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for part in parts:
            if part in ("", ".", "..") or "/" in part:
                raise ValueError(f"Unsafe directory segment: {part}")
            try:
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
            except FileNotFoundError:
                if not create:
                    raise
                try:
                    os.mkdir(part, mode, dir_fd=cur_fd)
                except FileExistsError:
                    pass
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
                os.fchmod(next_fd, mode)
                if os.geteuid() == 0:
                    os.fchown(next_fd, CONTAINER_UID, CONTAINER_GID)
            os.close(cur_fd)
            cur_fd = next_fd
        return cur_fd
    except Exception:
        os.close(cur_fd)
        raise


def assert_leaf(name: str):
    if not name or "/" in name or "\\" in name or name in (".", "..") or "\x00" in name:
        raise ValueError(f"Unsafe filename: {name}")


if op == "ensure-dir":
    for target in sys.argv[2:]:
        dfd = open_safe_dir(target, create=True, mode=0o700)
        os.close(dfd)

elif op == "write-file":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    mode = int(sys.argv[4], 8) if len(sys.argv) > 4 else 0o600
    assert_leaf(filename)
    payload = sys.stdin.buffer.read()
    dfd = open_safe_dir(ctrl_dir, create=True, mode=0o700)
    tmp_name = f".host-tmp-{secrets.token_hex(16)}"
    fd = -1
    try:
        fd = os.open(tmp_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
        os.write(fd, payload)
        os.fsync(fd)
        os.fchmod(fd, mode)
        if os.geteuid() == 0:
            os.fchown(fd, CONTAINER_UID, CONTAINER_GID)
        os.close(fd)
        fd = -1
        os.replace(tmp_name, filename, src_dir_fd=dfd, dst_dir_fd=dfd)
    except Exception:
        if fd != -1:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_name, dir_fd=dfd)
        except OSError:
            pass
        raise
    finally:
        os.close(dfd)

elif op == "read-file":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    assert_leaf(filename)
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(2)
    try:
        fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_JSON_BYTES:
                sys.exit(3)
            data = os.read(fd, MAX_JSON_BYTES + 1)
            if len(data) > MAX_JSON_BYTES:
                sys.exit(3)
            sys.stdout.buffer.write(data)
        finally:
            os.close(fd)
    except FileNotFoundError:
        sys.exit(2)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            sys.exit(3)
        raise
    finally:
        os.close(dfd)

elif op == "has-request":
    ctrl_dir = sys.argv[2]
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(1)
    try:
        st = os.lstat("request.json", dir_fd=dfd)
        sys.exit(0 if stat.S_ISREG(st.st_mode) else 1)
    except FileNotFoundError:
        sys.exit(1)
    finally:
        os.close(dfd)

elif op == "pop-request":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    assert_leaf(filename)
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(2)
    claimed = f".claimed-{secrets.token_hex(12)}"
    try:
        try:
            os.rename(filename, claimed, src_dir_fd=dfd, dst_dir_fd=dfd)
        except FileNotFoundError:
            sys.exit(2)
        try:
            fd = os.open(claimed, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_JSON_BYTES:
                    sys.exit(3)
                data = os.read(fd, MAX_JSON_BYTES + 1)
                if len(data) > MAX_JSON_BYTES:
                    sys.exit(3)
                sys.stdout.buffer.write(data)
            finally:
                os.close(fd)
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                sys.exit(3)
            raise
        finally:
            try:
                os.unlink(claimed, dir_fd=dfd)
            except OSError:
                pass
    finally:
        os.close(dfd)

elif op == "pop-export-key":
    ctrl_dir = sys.argv[2]
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(2)
    try:
        fd = os.open("request.json", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_JSON_BYTES:
                sys.exit(2)
            raw = os.read(fd, MAX_JSON_BYTES + 1)
        finally:
            os.close(fd)
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict) or data.get("action") != "export-backup-key":
            sys.exit(2)
        claimed = f".claimed-{secrets.token_hex(12)}"
        try:
            os.rename("request.json", claimed, src_dir_fd=dfd, dst_dir_fd=dfd)
        except FileNotFoundError:
            sys.exit(2)
        restore_non_export = False
        try:
            fd2 = os.open(claimed, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
            try:
                st2 = os.fstat(fd2)
                if not stat.S_ISREG(st2.st_mode) or st2.st_size > MAX_JSON_BYTES:
                    sys.exit(3)
                raw2 = os.read(fd2, MAX_JSON_BYTES + 1)
                data2 = json.loads(raw2.decode("utf-8"))
                if st2.st_ino != st.st_ino or not isinstance(data2, dict) or data2.get("action") != "export-backup-key":
                    restore_non_export = True
                    sys.exit(2)
                sys.stdout.buffer.write(raw2)
            finally:
                os.close(fd2)
        finally:
            if restore_non_export:
                try:
                    os.link(claimed, "request.json", src_dir_fd=dfd, dst_dir_fd=dfd)
                except OSError:
                    pass
            try:
                os.unlink(claimed, dir_fd=dfd)
            except OSError:
                pass
    except (FileNotFoundError, ValueError, UnicodeDecodeError):
        sys.exit(2)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            sys.exit(3)
        raise
    finally:
        os.close(dfd)

elif op == "sweep-escrow":
    ctrl_dir = sys.argv[2]
    max_age = int(sys.argv[3]) if len(sys.argv) > 3 else 60
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(0)
    now = time.time()
    try:
        for name in os.listdir(dfd):
            if not (name.startswith("escrow-") and name.endswith(".key")):
                continue
            try:
                st = os.lstat(name, dir_fd=dfd)
                if stat.S_ISREG(st.st_mode) and (now - st.st_mtime) > max_age:
                    os.unlink(name, dir_fd=dfd)
            except OSError:
                pass
    finally:
        os.close(dfd)
else:
    raise ValueError(f"Unknown usb bridge helper op: {op}")
' "$op" "$@"
}

valid_snapshot_id() {
    local id=${1:-}
    [[ $id =~ ^[A-Za-z0-9._-]{1,128}$ && $id != .* && $id != *..* ]]
}

key_export_marker_file() {
    if [[ -n ${OSCAR_USB_KEY_EXPORT_MARKER:-} ]]; then
        printf '%s' "$OSCAR_USB_KEY_EXPORT_MARKER"
    elif [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        printf '/run/oscar/usb-key-export.allow'
    else
        printf '%s/oscar-usb-key-export-%s.allow' "${TMPDIR:-/tmp}" "${EUID:-$(id -u)}"
    fi
}

is_bridge_key_export_authorized() {
    local env_opt=${OSCAR_ALLOW_BRIDGE_KEY_EXPORT:-}
    [[ -n $env_opt ]] || env_opt=$(env_value OSCAR_ALLOW_BRIDGE_KEY_EXPORT 'false')
    case "${env_opt,,}" in
        1|true|yes) return 0 ;;
    esac

    local marker
    marker=$(key_export_marker_file)
    [[ -f $marker && ! -L $marker ]] || return 1
    if [[ ${EUID:-$(id -u)} -eq 0 && ${OSCAR_USB_BACKUP_ALLOW_NONROOT:-0} != 1 ]]; then
        local owner perm
        owner=$(stat -c '%u' "$marker" 2>/dev/null || printf 'invalid')
        perm=$(stat -c '%a' "$marker" 2>/dev/null || printf '777')
        [[ $owner == "0" ]] || return 1
        (( (8#$perm & 8#077) == 0 )) || return 1
    fi
    local exp_epoch now_epoch
    exp_epoch=$(head -n 1 "$marker" 2>/dev/null | tr -d '[:space:]')
    [[ $exp_epoch =~ ^[0-9]+$ ]] || { rm -f -- "$marker" 2>/dev/null || true; return 1; }
    now_epoch=$(date +%s)
    if (( now_epoch <= exp_epoch )); then
        return 0
    fi
    rm -f -- "$marker" 2>/dev/null || true
    return 1
}

cmd_authorize_key_export() {
    require_root
    local ttl_sec=300
    while (($#)); do
        case $1 in
            --ttl-seconds) ttl_sec=${2:?missing --ttl-seconds}; shift 2 ;;
            --revoke)
                rm -f -- "$(key_export_marker_file)"
                printf 'Revoked temporary host bridge backup-key export authorization.\n'
                return 0
                ;;
            *) fail "Unknown authorize-key-export option: $1" ;;
        esac
    done
    [[ $ttl_sec =~ ^[0-9]+$ ]] && ((ttl_sec >= 30 && ttl_sec <= 900)) || \
        fail '--ttl-seconds must be between 30 and 900.'
    local marker marker_dir exp_epoch tmp_m
    marker=$(key_export_marker_file)
    marker_dir=$(dirname -- "$marker")
    install -d -m 0700 "$marker_dir"
    exp_epoch=$(( $(date +%s) + ttl_sec ))
    tmp_m=$(mktemp "$marker_dir/.key-export-allow.XXXXXX")
    chmod 0600 "$tmp_m"
    printf '%s\n' "$exp_epoch" >"$tmp_m"
    mv -f -- "$tmp_m" "$marker"
    printf 'Authorized host bridge backup-key export for %s seconds (until epoch %s).\n' "$ttl_sec" "$exp_epoch"
}

write_agent_status_json() {
    local override_job_json=${1:-}
    local ctrl_dir rc=0
    ctrl_dir=$(resolve_control_dir) || rc=$?
    if ((rc == 2)); then
        return 1
    fi
    [[ -n $ctrl_dir ]] || return 0
    usb_bridge_helper ensure-dir "$ctrl_dir"

    local last_snap_cache
    last_snap_cache="$(dirname "$config_file")/usb-backup-last-snapshot.json"

    local prev_job_json='null'
    if [[ -n $override_job_json ]]; then
        prev_job_json=$override_job_json
    elif command -v python3 >/dev/null 2>&1; then
        local existing_status=""
        existing_status=$(usb_bridge_helper read-file "$ctrl_dir" status.json 2>/dev/null || true)
        if [[ -n $existing_status ]]; then
            prev_job_json=$(printf '%s' "$existing_status" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    aj = d.get("activeJob")
    print(json.dumps(aj) if isinstance(aj, dict) else "null")
except Exception:
    print("null")
' 2>/dev/null || echo 'null')
        fi
    fi

    local configured=false mode='unconfigured' interval=15 mount_path='' fs_type='ntfs' fs_uuid=''
    local timer_active=false drive_state='UNCONFIGURED' backup_key_present=false key_export_authorized=false
    local total_bytes=0 used_bytes=0 free_bytes=0
    local latest_snap_json='null'

    [[ -f "$script_dir/secrets/backup-key.txt" ]] && backup_key_present=true
    is_bridge_key_export_authorized && key_export_authorized=true

    if [[ -f $config_file ]]; then
        configured=true
        mount_path=$(usb_cfg_value USB_BACKUP_MOUNT '')
        mode=$(usb_cfg_value USB_BACKUP_MODE 'disabled')
        interval=$(usb_cfg_value USB_BACKUP_INTERVAL_MINUTES '15')
        [[ $interval =~ ^[0-9]+$ ]] || interval=15
        fs_uuid=$(usb_cfg_value USB_BACKUP_FS_UUID '')
        fs_type=$(usb_cfg_value USB_BACKUP_FILESYSTEM 'ntfs')

        if command -v systemctl >/dev/null 2>&1 && [[ $skip_systemd != 1 ]]; then
            systemctl is-active --quiet oscar-continual-backup.timer 2>/dev/null && timer_active=true || true
        fi

        if is_drive_attached "$mount_path" "$fs_uuid"; then
            drive_state='ATTACHED'
            local df_line
            df_line=$(df -B1 --output=size,used,avail "$mount_path" 2>/dev/null | awk 'NR==2 {print $1, $2, $3}' || true)
            if [[ -n $df_line ]]; then
                read -r total_bytes used_bytes free_bytes <<<"$df_line"
            fi
            [[ $total_bytes =~ ^[0-9]+$ ]] || total_bytes=0
            [[ $used_bytes =~ ^[0-9]+$ ]] || used_bytes=0
            [[ $free_bytes =~ ^[0-9]+$ ]] || free_bytes=0
            if [[ $fs_type == directory && -d "$mount_path/OSCAR-Backup" ]]; then
                used_bytes=$(find "$mount_path/OSCAR-Backup" -type f -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {printf "%.0f", s+0}')
            fi
            if [[ -f "$mount_path/OSCAR-Backup/LATEST" && ! -L "$mount_path/OSCAR-Backup/LATEST" ]]; then
                local snap_id snap_epoch
                snap_id=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$mount_path/OSCAR-Backup/LATEST" | tr -d '\r')
                if valid_snapshot_id "$snap_id"; then
                    snap_epoch="$mount_path/OSCAR-Backup/snapshots/$snap_id/epoch.json"
                    if [[ -f $snap_epoch && ! -L $snap_epoch ]]; then
                        latest_snap_json=$(tr '\n\r' ' ' <"$snap_epoch" | sed 's/  */ /g')
                        install -d -m 0700 "$(dirname "$last_snap_cache")" 2>/dev/null || true
                        printf '%s\n' "$latest_snap_json" >"$last_snap_cache" 2>/dev/null || true
                    fi
                fi
            fi
        else
            local ej_flag
            ej_flag=$(ejected_flag_file)
            if [[ -e $ej_flag || -e "$mount_path/.oscar-ejected" ]]; then
                if [[ -n $fs_uuid ]] && ! blkid -U "$fs_uuid" >/dev/null 2>&1; then
                    rm -f -- "$ej_flag" 2>/dev/null || true
                    drive_state='DETACHED'
                else
                    drive_state='SAFE_TO_UNPLUG'
                fi
            else
                drive_state='DETACHED'
            fi
            if [[ -f $last_snap_cache ]]; then
                latest_snap_json=$(cat "$last_snap_cache" 2>/dev/null || echo 'null')
                [[ -n $latest_snap_json ]] || latest_snap_json='null'
            fi
        fi
    fi

    local candidates_json now_iso
    candidates_json=$(collect_candidate_drives_json "$fs_uuid")
    now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    cat <<EOF | usb_bridge_helper write-file "$ctrl_dir" status.json 0600
{
  "agentActive": true,
  "hostPlatform": "linux",
  "updatedAt": "$now_iso",
  "configured": $configured,
  "mode": "$(json_escape "$mode")",
  "intervalMinutes": $interval,
  "mountPath": "$(json_escape "$mount_path")",
  "filesystem": "$(json_escape "$fs_type")",
  "fsUuid": "$(json_escape "$fs_uuid")",
  "timerActive": $timer_active,
  "driveState": "$drive_state",
  "backupKeyPresent": $backup_key_present,
  "bridgeKeyExportAuthorized": $key_export_authorized,
  "driveTotalBytes": $total_bytes,
  "driveFreeBytes": $free_bytes,
  "backupUsedBytes": $used_bytes,
  "latestSnapshot": $latest_snap_json,
  "candidateDrives": $candidates_json,
  "activeJob": $prev_job_json
}
EOF
}

handle_export_key_if_present() {
    local ctrl_dir=$1
    local raw="" pop_rc=0
    raw=$(usb_bridge_helper pop-export-key "$ctrl_dir" 2>/dev/null) || pop_rc=$?
    ((pop_rc == 0)) || return 1

    local req_id req_by
    req_id=$(printf '%s' "$raw" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(str(d.get("requestId","")))' 2>/dev/null || true)
    req_by=$(printf '%s' "$raw" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(str(d.get("requestedBy","")))' 2>/dev/null || true)
    [[ $req_id =~ ^[A-Za-z0-9-]{8,64}$ ]] || return 0

    if ! is_bridge_key_export_authorized; then
        local now_iso deny_job
        now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        deny_job=$(printf '{"requestId":"%s","action":"export-backup-key","state":"FAILED","startedAt":"%s","finishedAt":"%s","requestedBy":"%s","message":"Bridge backup-key export is disabled by default for host secret isolation. Authorize a temporary 5-minute window on the host with sudo bash oscar.sh usb-backup authorize-key-export (or set OSCAR_ALLOW_BRIDGE_KEY_EXPORT=true), or copy secrets/backup-key.txt directly on the host."}' \
            "$(json_escape "$req_id")" "$now_iso" "$now_iso" "$(json_escape "$req_by")")
        write_agent_status_json "$deny_job" >/dev/null 2>&1 || true
        return 0
    fi

    local key_path
    key_path=$(ensure_backup_key)
    [[ -f $key_path && ! -L $key_path ]] || return 0
    usb_bridge_helper write-file "$ctrl_dir" "escrow-${req_id}.key" 0600 <"$key_path"
    write_agent_status_json >/dev/null 2>&1 || true
    return 0
}

cmd_agent_tick() {
    require_root
    local status_only=false
    while (($#)); do
        case $1 in
            --status-only) status_only=true; shift ;;
            *) shift ;;
        esac
    done

    local ctrl_dir rc=0
    ctrl_dir=$(resolve_control_dir) || rc=$?
    if ((rc == 2)); then
        return 1
    fi
    [[ -n $ctrl_dir ]] || return 0
    usb_bridge_helper ensure-dir "$ctrl_dir"

    # Self-heal oscar-continual-backup.timer within 15s if a prior maintenance
    # process (upgrade, system update, or OS patch) exited abnormally without
    # running its EXIT trap.
    if declare -F oscar_maintenance_heal_stale_backup_timer >/dev/null 2>&1; then
        oscar_maintenance_heal_stale_backup_timer "$config_file" || true
    fi

    # Sweep any stale one-time escrow files older than 60 seconds without following symlinks
    usb_bridge_helper sweep-escrow "$ctrl_dir" 60 2>/dev/null || true

    # Fast-path one-time backup-key export even if a background sync is running
    if handle_export_key_if_present "$ctrl_dir"; then
        return 0
    fi

    local lock_root=${OSCAR_STORAGE_LOCK_DIR:-/run/lock/oscar-storage}
    assert_safe_creatable_directory_path "$lock_root"
    mkdir -p "$lock_root"
    [[ -d $lock_root && ! -L $lock_root ]] || fail "Storage lock directory is unsafe: $lock_root"
    assert_no_symlink_components "$lock_root"
    chmod 0700 "$lock_root"
    local agent_lock_file="$lock_root/oscar-usb-agent.lock"
    if [[ -e $agent_lock_file || -L $agent_lock_file ]]; then
        [[ -f $agent_lock_file && ! -L $agent_lock_file ]] || fail "USB agent lock is not a regular file: $agent_lock_file"
    else
        (umask 077; : >"$agent_lock_file")
    fi
    chmod 0600 "$agent_lock_file"
    exec 8>>"$agent_lock_file"
    if [[ $status_only == true ]]; then
        # Status-only ticks run under oscar-usb-backup-status.service (TimeoutStartSec=60)
        # and MUST ONLY refresh status.json — never pop or execute queued backup requests.
        flock -n 8 || return 0
        write_agent_status_json
        return 0
    fi
    if usb_bridge_helper has-request "$ctrl_dir" 2>/dev/null; then
        flock -w 10 8 || return 0
    else
        flock -n 8 || return 0
    fi

    while usb_bridge_helper has-request "$ctrl_dir" 2>/dev/null; do
        if handle_export_key_if_present "$ctrl_dir"; then
            continue
        fi
        local proc_file raw_req="" pop_rc=0
        raw_req=$(usb_bridge_helper pop-request "$ctrl_dir" request.json 2>/dev/null) || pop_rc=$?
        if ((pop_rc == 2)); then
            break
        elif ((pop_rc != 0)); then
            local err_ts err_job
            err_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
            err_job=$(printf '{"requestId":"","action":"agent-tick","state":"FAILED","startedAt":"%s","finishedAt":"%s","requestedBy":"","message":"Rejected unsafe or symlinked USB backup request."}' "$err_ts" "$err_ts")
            write_agent_status_json "$err_job"
            break
        fi
        proc_file=$(mktemp "$lock_root/usb-req.XXXXXX")
        chmod 0600 "$proc_file"
        printf '%s' "$raw_req" >"$proc_file"

        local req_id req_by act started_at
        req_id=$(json_req_field "$proc_file" requestId)
        req_by=$(json_req_field "$proc_file" requestedBy)
        act=$(json_req_field "$proc_file" action)
        started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

        if [[ $act == refresh-status ]]; then
            rm -f -- "$proc_file"
            local done_job
            done_job=$(printf '{"requestId":"%s","action":"refresh-status","state":"SUCCEEDED","startedAt":"%s","finishedAt":"%s","requestedBy":"%s","message":"Refreshed USB drive status."}' \
                "$(json_escape "$req_id")" "$started_at" "$started_at" "$(json_escape "$req_by")")
            write_agent_status_json "$done_job"
            continue
        fi

        local running_msg="Executing $act..."
        case $act in
            prepare-drive) running_msg="Initializing USB NVMe backup carrier and running initial online snapshot..." ;;
            sync)          running_msg="Capturing zero-downtime online incremental backup snapshot..." ;;
            eject)         running_msg="Syncing final delta and unmounting USB drive for safe removal..." ;;
            attach)        running_msg="Mounting USB backup drive and catching up data recorded while unplugged..." ;;
            verify)        running_msg="Verifying snapshot HMAC, SHA-256 pack digests, encrypted secrets, and PostgreSQL base backup..." ;;
            set-mode)      running_msg="Updating backup mode and host schedule..." ;;
        esac

        local run_job
        run_job=$(printf '{"requestId":"%s","action":"%s","state":"RUNNING","startedAt":"%s","requestedBy":"%s","message":"%s"}' \
            "$(json_escape "$req_id")" "$(json_escape "$act")" "$started_at" "$(json_escape "$req_by")" "$(json_escape "$running_msg")")
        write_agent_status_json "$run_job"

        local out_log
        out_log=$(mktemp "$lock_root/usb-job-out.XXXXXX")
        chmod 0600 "$out_log"
        local rc=0
        (
            set -Eeuo pipefail
            case $act in
                prepare-drive)
                    local dev adopt_uuid no_fmt confirm fs mode iv
                    dev=$(json_req_field "$proc_file" device)
                    adopt_uuid=$(json_req_field "$proc_file" adoptUuid)
                    no_fmt=$(json_req_field "$proc_file" noFormat)
                    confirm=$(json_req_field "$proc_file" confirm)
                    fs=$(json_req_field "$proc_file" filesystem)
                    mode=$(json_req_field "$proc_file" mode)
                    iv=$(json_req_field "$proc_file" intervalMinutes)
                    [[ $fs =~ ^(ntfs|ext4)$ ]] || fs=ntfs
                    [[ $mode =~ ^(continual|occasional)$ ]] || fail "Invalid initial mode: $mode"
                    [[ $iv =~ ^[0-9]+$ ]] && ((iv >= 5 && iv <= 1440)) || iv=15
                    local -a args=(prepare-drive --filesystem "$fs" --mode "$mode" --interval-minutes "$iv")
                    if [[ -n $adopt_uuid ]]; then
                        [[ $adopt_uuid =~ ^[A-Za-z0-9-]{4,64}$ ]] || fail "Invalid adoptUuid."
                        args+=(--adopt-uuid "$adopt_uuid")
                    else
                        [[ $dev =~ ^/dev/(sd[a-z][0-9]*|nvme[0-9]+n[0-9]+(p[0-9]+)?)$ ]] || fail "Invalid USB block device: $dev"
                        args+=(--device "$dev" --require-usb)
                        if [[ $no_fmt == true ]]; then
                            args+=(--no-format)
                        else
                            [[ $confirm == FORMAT ]] || fail "Confirmation token FORMAT is required."
                            args+=(--confirm FORMAT)
                        fi
                    fi
                    bash "$script_dir/oscar-usb-backup.sh" "${args[@]}"
                    ;;
                set-mode)
                    local mode iv
                    mode=$(json_req_field "$proc_file" mode)
                    iv=$(json_req_field "$proc_file" intervalMinutes)
                    [[ $mode =~ ^(continual|occasional|disabled)$ ]] || fail "Invalid mode: $mode"
                    [[ $iv =~ ^[0-9]+$ ]] && ((iv >= 5 && iv <= 1440)) || iv=15
                    bash "$script_dir/oscar-usb-backup.sh" mode "$mode" --interval-minutes "$iv"
                    ;;
                sync)
                    local q
                    q=$(json_req_field "$proc_file" quiesce)
                    if [[ $q == true ]]; then
                        bash "$script_dir/oscar-usb-backup.sh" sync --quiesce
                    else
                        bash "$script_dir/oscar-usb-backup.sh" sync
                    fi
                    ;;
                eject)
                    local ns
                    ns=$(json_req_field "$proc_file" noSync)
                    if [[ $ns == true ]]; then
                        bash "$script_dir/oscar-usb-backup.sh" eject --no-sync
                    else
                        bash "$script_dir/oscar-usb-backup.sh" eject
                    fi
                    ;;
                attach)
                    bash "$script_dir/oscar-usb-backup.sh" attach
                    ;;
                verify)
                    local dp
                    dp=$(json_req_field "$proc_file" deep)
                    if [[ $dp == true ]]; then
                        bash "$script_dir/oscar-usb-backup.sh" verify --deep
                    else
                        bash "$script_dir/oscar-usb-backup.sh" verify
                    fi
                    ;;
                *)
                    fail "Unsupported action: $act"
                    ;;
            esac
        ) >"$out_log" 2>&1 || rc=$?

        rm -f -- "$proc_file"
        local finished_at summary_line final_state final_job
        finished_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
        if ((rc == 0)); then
            final_state='SUCCEEDED'
            summary_line=$(grep -E '^(Incremental backup sync COMPLETE|SAFE TO UNPLUG|VERIFIED OK|Switched backup mode|Prepared OSCAR USB|Pre-registered USB)' "$out_log" | tail -n 1 || true)
            [[ -n $summary_line ]] || summary_line="Completed $act successfully."
        else
            final_state='FAILED'
            summary_line=$(grep -E '^ERROR:' "$out_log" | tail -n 1 || tail -n 2 "$out_log" | tr '\n' ' ' || true)
            [[ -n $summary_line ]] || summary_line="Operation $act failed with exit code $rc."
        fi
        rm -f -- "$out_log"

        final_job=$(printf '{"requestId":"%s","action":"%s","state":"%s","startedAt":"%s","finishedAt":"%s","requestedBy":"%s","message":"%s"}' \
            "$(json_escape "$req_id")" "$(json_escape "$act")" "$final_state" "$started_at" "$finished_at" "$(json_escape "$req_by")" "$(json_escape "$summary_line")")
        write_agent_status_json "$final_job"
    done
}

cmd_install_agent() {
    require_root
    local ctrl_dir
    ctrl_dir=$(resolve_control_dir) || {
        printf 'Skipping USB backup host agent registration (Docker volume %s is not initialized yet).\n' "$state_volume"
        return 0
    }
    usb_bridge_helper ensure-dir "$ctrl_dir"
    disable_usb_autosuspend

    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
        cat >"$systemd_dir/oscar-usb-backup-agent.service" <<EOF
[Unit]
Description=OSCAR Admin Panel USB Backup Control Agent
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
TimeoutStartSec=28800
ExecStart=/usr/bin/env bash "$script_dir/oscar-usb-backup.sh" agent-tick
Nice=19
IOSchedulingClass=idle
EOF

        cat >"$systemd_dir/oscar-usb-backup-agent.path" <<EOF
[Unit]
Description=Watch OSCAR Admin Panel USB Backup Control Queue

[Path]
PathExists=$ctrl_dir/request.json
PathChanged=$ctrl_dir/request.json
Unit=oscar-usb-backup-agent.service

[Install]
WantedBy=multi-user.target
EOF

        cat >"$systemd_dir/oscar-usb-backup-status.service" <<EOF
[Unit]
Description=OSCAR USB Backup Drive & Snapshot Status Refresh
After=docker.service

[Service]
Type=oneshot
TimeoutStartSec=60
ExecStart=/usr/bin/env bash "$script_dir/oscar-usb-backup.sh" agent-tick --status-only
Nice=19
IOSchedulingClass=idle
EOF

        cat >"$systemd_dir/oscar-usb-backup-status.timer" <<EOF
[Unit]
Description=Periodic OSCAR USB Backup Status Refresh (every 15s)

[Timer]
OnBootSec=10s
OnUnitActiveSec=15s
AccuracySec=2s

[Install]
WantedBy=timers.target
EOF

        if [[ -d $udev_dir ]]; then
            cat >"$udev_dir/97-oscar-usb-agent-status.rules" <<'EOF'
ACTION=="add|remove|change", SUBSYSTEM=="block", ENV{ID_BUS}=="usb", TAG+="systemd", ENV{SYSTEMD_WANTS}+="oscar-usb-backup-status.service"
EOF
            udevadm control --reload-rules >/dev/null 2>&1 || true
        fi

        # Re-bind continual timer if usb-backup.env already exists (e.g. across release upgrades!)
        if [[ -f $config_file ]]; then
            local mnt md iv uuid ft
            mnt=$(usb_cfg_value USB_BACKUP_MOUNT '')
            md=$(usb_cfg_value USB_BACKUP_MODE 'disabled')
            iv=$(usb_cfg_value USB_BACKUP_INTERVAL_MINUTES '15')
            uuid=$(usb_cfg_value USB_BACKUP_FS_UUID '')
            ft=$(usb_cfg_value USB_BACKUP_FILESYSTEM 'ntfs')
            save_usb_config "$mnt" "$md" "$iv" "$uuid" "$ft"
            configure_systemd_and_udev "$mnt" "$md" "$iv" "$uuid" true
        fi

        systemctl daemon-reload
        systemctl enable --now oscar-usb-backup-agent.path oscar-usb-backup-status.timer >/dev/null
    fi

    cmd_agent_tick --status-only
    printf 'Installed OSCAR USB backup host control agent (watching %s).\n' "$ctrl_dir"
}

usage() {
    cat <<'EOF'
Usage:
  sudo bash oscar.sh usb-backup list-drives
  sudo bash oscar.sh usb-backup prepare-drive --device /dev/sdX [--no-format] [--mount /srv/oscar-usb-backup] [--filesystem ntfs|ext4] [--mode continual|occasional] [--interval-minutes 15] [--confirm FORMAT]
  sudo bash oscar.sh usb-backup prepare-drive --adopt-uuid UUID [--mount /srv/oscar-usb-backup] [--filesystem ntfs|ext4] [--mode continual|occasional] [--interval-minutes 15]
  sudo bash oscar.sh usb-backup prepare-drive --path /mounted/backup-dir [--mode continual|occasional] [--interval-minutes 15]
  sudo bash oscar.sh usb-backup mode <continual|occasional|disabled> [--interval-minutes 15]
  sudo bash oscar.sh usb-backup sync [--quiesce] [--if-attached] [--full-reconcile]
  sudo bash oscar.sh usb-backup eject [--no-sync]
  sudo bash oscar.sh usb-backup attach
  sudo bash oscar.sh usb-backup status
  sudo bash oscar.sh usb-backup verify [--from PATH] [--backup-key FILE] [--deep]
  sudo bash oscar.sh usb-backup restore [--from PATH] [--backup-key FILE] [--archive-dir PATH] --confirm RESTORE
  sudo bash oscar.sh usb-backup authorize-key-export [--ttl-seconds 300 | --revoke]
  sudo bash oscar.sh usb-backup install-agent
EOF
}

action=${1:-help}
shift || true
case $action in
    help|--help|-h)
        usage
        exit 0
        ;;
esac
for _arg in "$@"; do
    case $_arg in
        -h|--help)
            case $action in
                list-drives|prepare-drive|mode|sync|eject|attach|status|verify|restore|authorize-key-export|install-agent|agent-tick)
                    usage
                    exit 0
                    ;;
            esac
            ;;
    esac
done
case $action in
    list-drives) cmd_list_drives "$@" ;;
    prepare-drive) cmd_prepare_drive "$@" ;;
    mode) cmd_mode "$@" ;;
    sync) cmd_sync "$@" ;;
    eject) cmd_eject "$@" ;;
    attach) cmd_attach "$@" ;;
    status) cmd_status "$@" ;;
    verify) cmd_verify "$@" ;;
    restore) cmd_restore "$@" ;;
    authorize-key-export) cmd_authorize_key_export "$@" ;;
    install-agent) cmd_install_agent "$@" ;;
    agent-tick) cmd_agent_tick "$@" ;;
    *) fail "Unknown usb-backup subcommand: $action (run \`oscar.sh usb-backup help\`)" ;;
esac
