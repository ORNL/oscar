#!/usr/bin/env bash
# OSCAR Zero-Login GitHub & Offline Bundle System Update Manager (Ubuntu 24.04 / 26.04 LTS)
# Discovers, SHA-256 verifies, extracts to a clean sibling release directory, and
# upgrades OSCAR in place (with automatic fail-safe rollback on failure) without
# requiring a GitHub account, Personal Access Token, or docker.sock inside containers.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
[[ ! -L $script_path ]] || { printf 'ERROR: Refusing to execute symlinked script: %s\n' "$script_path" >&2; exit 1; }
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)
if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi

prod_state_volume=${OSCAR_STATE_VOLUME:-oscar_oscar_state}
systemd_dir=${OSCAR_UPDATE_SYSTEMD_DIR:-/etc/systemd/system}
systemd_runtime_dir=${OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR:-/run/systemd/system}
min_free_gib=${OSCAR_UPDATE_MIN_DISK_GIB:-4}

default_github_base="https://github.com/ORNL/oscar"
github_base=${OSCAR_UPDATE_GITHUB_BASE_URL:-$default_github_base}
github_base=${github_base%/}

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

require_root() {
    if [[ ${OSCAR_UPDATE_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command with sudo (root privileges required).'
}

assert_allowed_github_origin() {
    if [[ ${OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL:-0} == 1 ]]; then
        return 0
    fi
    [[ $github_base == "$default_github_base" ]] || \
        fail "Refusing untrusted GitHub release origin: $github_base (expected $default_github_base)."
}

env_value() {
    local name=$1 default=${2:-} file=${3:-"$script_dir/.env"}
    [[ -f $file ]] || { printf '%s' "$default"; return 0; }
    local val
    val=$(awk -F= -v k="$name" '$1 == k { print substr($0, index($0, "=") + 1) }' "$file" | tail -n 1 | tr -d '\r')
    if [[ -n $val ]]; then printf '%s' "$val"; else printf '%s' "$default"; fi
}

oscar_version() {
    local v
    v=$(env_value OSCAR_VERSION '')
    [[ -n $v ]] || v=$(env_value OSCAR_VERSION 'local' "$script_dir/.env.example")
    printf '%s' "$v"
}

json_escape() {
    local s=${1:-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/}
    s=${s//$'\t'/ }
    printf '%s' "$s"
}

validate_semver_format() {
    local v=${1:-}
    [[ $v =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9A-Za-z.-]+)?$ ]] || fail "Invalid release version format: $v"
}

is_semver_40() {
    local v=${1:-}
    [[ $v =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9A-Za-z.-]+)?$ ]] || return 1
    (( BASH_REMATCH[1] >= 4 ))
}

validate_semver_40() {
    local v=${1:-}
    validate_semver_format "$v"
    if ! is_semver_40 "$v"; then
        fail "In-place system update requires OSCAR 4.0.0 or newer (received $v)."
    fi
}

normalize_channel() {
    local raw=${1:-}
    case "${raw,,}" in
        dev|prerelease|pre-release|development) printf 'dev' ;;
        *) printf 'stable' ;;
    esac
}

validate_channel_arg() {
    local raw=${1:-}
    case "${raw,,}" in
        stable|dev) printf '%s' "${raw,,}" ;;
        *) fail "Unsupported release channel: ${raw:-<empty>} (expected stable or dev)." ;;
    esac
}

update_lock_dir() {
    if [[ -n ${OSCAR_UPDATE_LOCK_DIR:-} ]]; then
        printf '%s' "$OSCAR_UPDATE_LOCK_DIR"
    elif [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        printf '/run/oscar/update'
    else
        printf '%s/oscar-update-lock-%s' "${TMPDIR:-/tmp}" "${EUID:-$(id -u)}"
    fi
}

bridge_python_helper() {
    local op=$1
    shift
    python3 -c '
import errno
import os
import secrets
import stat
import sys

op = sys.argv[1]
CONTAINER_UID = 10001
CONTAINER_GID = 10001
MAX_JSON_BYTES = 262144
MAX_BUNDLE_BYTES = 2 * 1024 * 1024 * 1024 + 1024 * 1024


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
    # Refuse symlinks on the anchor leaf itself.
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


def assert_leaf_name(name: str):
    if not name or "/" in name or "\\" in name or name in (".", "..") or "\x00" in name:
        raise ValueError(f"Unsafe filename: {name}")


if op == "ensure-dir":
    for target in sys.argv[2:]:
        dfd = open_safe_dir(target, create=True, mode=0o700)
        os.close(dfd)

elif op == "write-file":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    mode = int(sys.argv[4], 8) if len(sys.argv) > 4 else 0o600
    assert_leaf_name(filename)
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
    assert_leaf_name(filename)
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(2)
    try:
        fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                sys.stderr.write(f"Refused non-regular bridge file: {filename}\n")
                sys.exit(3)
            if st.st_size > MAX_JSON_BYTES:
                sys.stderr.write(f"Refused oversized bridge file: {filename}\n")
                sys.exit(3)
            data = os.read(fd, MAX_JSON_BYTES + 1)
            if len(data) > MAX_JSON_BYTES:
                sys.stderr.write(f"Refused oversized bridge file: {filename}\n")
                sys.exit(3)
            sys.stdout.buffer.write(data)
        finally:
            os.close(fd)
    except FileNotFoundError:
        sys.exit(2)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            sys.stderr.write(f"Refused symlinked bridge file: {filename}\n")
            sys.exit(3)
        raise
    finally:
        os.close(dfd)

elif op == "pop-request":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    assert_leaf_name(filename)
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
                if not stat.S_ISREG(st.st_mode):
                    sys.stderr.write("Refused non-regular request.json\n")
                    sys.exit(3)
                if st.st_size > MAX_JSON_BYTES:
                    sys.stderr.write("Refused oversized request.json\n")
                    sys.exit(3)
                data = os.read(fd, MAX_JSON_BYTES + 1)
                if len(data) > MAX_JSON_BYTES:
                    sys.stderr.write("Refused oversized request.json\n")
                    sys.exit(3)
                sys.stdout.buffer.write(data)
            finally:
                os.close(fd)
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                sys.stderr.write("Refused symlinked request.json\n")
                sys.exit(3)
            raise
        finally:
            try:
                os.unlink(claimed, dir_fd=dfd)
            except OSError:
                pass
    finally:
        os.close(dfd)

elif op == "copy-out-staged":
    staged_dir, filename, dest_path = sys.argv[2], sys.argv[3], sys.argv[4]
    assert_leaf_name(filename)
    try:
        dfd = open_safe_dir(staged_dir, create=False)
    except FileNotFoundError:
        sys.exit(2)
    try:
        src_fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
        try:
            st = os.fstat(src_fd)
            if not stat.S_ISREG(st.st_mode):
                sys.stderr.write(f"Refused non-regular staged file: {filename}\n")
                sys.exit(3)
            if st.st_size > MAX_BUNDLE_BYTES:
                sys.stderr.write(f"Refused oversized staged file: {filename}\n")
                sys.exit(3)
            dst_fd = os.open(dest_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            total = 0
            try:
                while True:
                    chunk = os.read(src_fd, 1024 * 1024)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > MAX_BUNDLE_BYTES:
                        raise ValueError("Staged file exceeded 2 GiB limit during copy")
                    os.write(dst_fd, chunk)
                os.fsync(dst_fd)
            except Exception:
                os.close(dst_fd)
                try:
                    os.unlink(dest_path)
                except OSError:
                    pass
                raise
            os.close(dst_fd)
        finally:
            os.close(src_fd)
    except FileNotFoundError:
        sys.exit(2)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            sys.stderr.write(f"Refused symlinked staged file: {filename}\n")
            sys.exit(3)
        raise
    finally:
        os.close(dfd)

elif op == "exists-regular":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    assert_leaf_name(filename)
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(1)
    try:
        st = os.lstat(filename, dir_fd=dfd)
        sys.exit(0 if stat.S_ISREG(st.st_mode) else 1)
    except FileNotFoundError:
        sys.exit(1)
    finally:
        os.close(dfd)
else:
    raise ValueError(f"Unknown bridge helper op: {op}")
' "$op" "$@"
}

get_persisted_channel() {
    local ctrl_dir
    ctrl_dir=$(resolve_control_dir || true)
    if [[ -n $ctrl_dir ]]; then
        local raw ch
        raw=$(bridge_python_helper read-file "$ctrl_dir" channel.json 2>/dev/null || true)
        if [[ -n $raw ]]; then
            ch=$(printf '%s' "$raw" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
    v=d.get("channel","") if isinstance(d,dict) else ""
    if isinstance(v,str): print(v)
except Exception: pass' 2>/dev/null || true)
            if [[ -n $ch ]]; then
                normalize_channel "$ch"
                return 0
            fi
        fi
    fi
    if [[ -n ${OSCAR_UPDATE_CHANNEL:-} ]]; then
        normalize_channel "$OSCAR_UPDATE_CHANNEL"
        return 0
    fi
    printf 'stable'
}

set_persisted_channel() {
    local ch
    ch=$(validate_channel_arg "${1:-}")
    local ctrl_dir
    ctrl_dir=$(resolve_control_dir || fail 'OSCAR state volume not found; initialize OSCAR before persisting channel preference.')
    bridge_python_helper ensure-dir "$ctrl_dir" "$ctrl_dir/staged"
    local now_iso
    now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    printf '{"channel":"%s","updatedAt":"%s","updatedBy":"cli"}\n' "$ch" "$now_iso" | \
        bridge_python_helper write-file "$ctrl_dir" channel.json 0600
    printf '%s' "$ch"
}

semver_gt() {
    # Returns 0 if $1 > $2 under SemVer 2.0.0 (including numeric prerelease identifiers)
    local raw_a=${1:-} raw_b=${2:-}
    local core_a=${raw_a%%-*} core_b=${raw_b%%-*}
    local pre_a="" pre_b=""
    [[ $raw_a == *-* ]] && pre_a=${raw_a#*-}
    [[ $raw_b == *-* ]] && pre_b=${raw_b#*-}
    local IFS=.
    local -a va=($core_a) vb=($core_b)
    local i
    for i in 0 1 2; do
        local na=${va[$i]:-0} nb=${vb[$i]:-0}
        if (( 10#$na > 10#$nb )); then return 0; fi
        if (( 10#$na < 10#$nb )); then return 1; fi
    done
    if [[ -z $pre_a && -z $pre_b ]]; then return 1; fi
    if [[ -z $pre_a && -n $pre_b ]]; then return 0; fi
    if [[ -n $pre_a && -z $pre_b ]]; then return 1; fi
    local -a pa=($pre_a) pb=($pre_b)
    local max_len=${#pa[@]}
    (( ${#pb[@]} < max_len )) && max_len=${#pb[@]}
    for ((i = 0; i < max_len; i++)); do
        local ia=${pa[$i]} ib=${pb[$i]}
        [[ $ia == "$ib" ]] && continue
        if [[ $ia =~ ^[0-9]+$ && $ib =~ ^[0-9]+$ ]]; then
            (( 10#$ia > 10#$ib )) && return 0
            return 1
        elif [[ $ia =~ ^[0-9]+$ ]]; then
            return 1
        elif [[ $ib =~ ^[0-9]+$ ]]; then
            return 0
        else
            [[ $ia > $ib ]] && return 0
            return 1
        fi
    done
    (( ${#pa[@]} > ${#pb[@]} ))
}

available_disk_gib() {
    local target_path=${1:-$script_dir}
    local avail_kb
    avail_kb=$(df -Pk "$target_path" 2>/dev/null | awk 'NR==2 {print $4}' || echo 33554432)
    awk -v kb="${avail_kb:-33554432}" 'BEGIN { printf "%.1f", kb / (1024 * 1024) }'
}

assert_free_disk() {
    local check_dir=${1:-$script_dir}
    local avail_kb min_kb
    avail_kb=$(df -Pk "$check_dir" 2>/dev/null | awk 'NR==2 {print $4}' || echo 33554432)
    min_kb=$(( min_free_gib * 1024 * 1024 ))
    (( avail_kb >= min_kb )) || fail "Insufficient free disk space on $(df -P "$check_dir" | awk 'NR==2 {print $6}') ($(available_disk_gib "$check_dir") GiB free; >= ${min_free_gib} GiB required)."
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
    if [[ -n ${OSCAR_UPDATE_CONTROL_DIR:-} ]]; then
        printf '%s' "$OSCAR_UPDATE_CONTROL_DIR"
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
        ipc_ctrl="$ipc_root/update-control"
        if [[ -L $ipc_ctrl ]]; then
            printf 'ERROR: Refusing symlinked host IPC control directory: %s\n' "$ipc_ctrl" >&2
            return 2
        fi
        printf '%s' "$ipc_ctrl"
        return 0
    fi
    # Legacy pre-4.4.0 fallback: resolve volume mountpoint inside oscar_oscar_state
    if command -v docker >/dev/null 2>&1 && docker volume inspect "$prod_state_volume" >/dev/null 2>&1; then
        local mp
        mp=$(docker volume inspect --format '{{.Mountpoint}}' "$prod_state_volume" 2>/dev/null || true)
        if [[ -n $mp && -d $mp && -f "$mp/config.json" ]]; then
            printf '%s/.moduledata/update-control' "$mp"
            return 0
        fi
    fi
    return 1
}

is_bridge_enabled() {
    if [[ ${OSCAR_UPDATE_FORCE_BRIDGE_ACTIVE:-0} == 1 ]]; then
        return 0
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password is-active --quiet oscar-update-agent.path 2>/dev/null || \
            systemctl --no-ask-password is-active --quiet oscar-update-agent.timer 2>/dev/null
        return $?
    fi
    return 1
}

is_usb_backup_attached() {
    local usb_cfg=${OSCAR_USB_BACKUP_CONFIG:-/etc/oscar/usb-backup.env}
    if [[ -f $usb_cfg ]]; then
        local mnt fs_uuid
        mnt=$(env_value USB_BACKUP_MOUNT '' "$usb_cfg")
        fs_uuid=$(env_value USB_BACKUP_FS_UUID '' "$usb_cfg")
        if [[ -n $mnt && -d $mnt && ! -e "$mnt/.oscar-unmounted-guard" && ! -e "$mnt/.oscar-ejected" ]]; then
            if [[ -n $fs_uuid ]] && command -v findmnt >/dev/null 2>&1; then
                findmnt -rn --target "$mnt" >/dev/null 2>&1 || return 1
                local mounted_src root_src
                mounted_src=$(findmnt -rn -o SOURCE --target "$mnt" 2>/dev/null || true)
                root_src=$(findmnt -rn -o SOURCE --target / 2>/dev/null || true)
                [[ -n $mounted_src && $mounted_src != "$root_src" ]] || return 1
            fi
            [[ -f "$mnt/OSCAR-Backup/.oscar-usb-backup-root" ]] && return 0
        fi
        return 1
    fi
    if [[ -x "$script_dir/oscar-usb-backup.sh" || -f "$script_dir/oscar-usb-backup.sh" ]]; then
        if bash "$script_dir/oscar-usb-backup.sh" status 2>/dev/null | grep -Eq '(Drive State:[[:space:]]*ATTACHED|"driveMounted"[[:space:]]*:[[:space:]]*true)'; then
            return 0
        fi
    fi
    return 1
}

is_backup_possible() {
    if is_usb_backup_attached; then
        return 0
    fi
    local bmode
    bmode=$(env_value OSCAR_BACKUP_MODE 'disabled')
    if [[ $bmode == single ]]; then
        return 0
    fi
    return 1
}

write_bridge_status() {
    local state=${1:-IDLE} stage=${2:-IDLE} pct=${3:-0} target_ver=${4:-} req_id=${5:-} action=${6:-} msg=${7:-} log_file=${8:-}
    local cancellable=${9:-} wait_elapsed=${10:-} wait_budget=${11:-} wait_reason=${12:-}
    local ctrl_dir
    ctrl_dir=$(resolve_control_dir || true)
    [[ -n $ctrl_dir ]] || return 0
    bridge_python_helper ensure-dir "$ctrl_dir" "$ctrl_dir/staged"

    local agent_active=false gui_enabled=true backup_ok=false cur_ver disk_gib log_tail=""
    is_bridge_enabled && agent_active=true
    local gui_pref
    gui_pref=$(env_value OSCAR_GUI_UPDATE 'enabled')
    if [[ -f /etc/oscar-update-bridge.disabled || ${gui_pref,,} == "disabled" || ${gui_pref,,} == "false" ]]; then
        gui_enabled=false
    fi
    is_backup_possible && backup_ok=true
    cur_ver=$(oscar_version)
    disk_gib=$(available_disk_gib "$script_dir")
    if [[ -n $log_file && -f $log_file ]]; then
        log_tail=$(tail -n 25 "$log_file" 2>/dev/null | cut -c 1-240 || true)
    fi

    local now_iso
    now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    {
        printf '{\n'
        printf '  "agentActive": %s,\n' "$agent_active"
        printf '  "guiUpdateEnabled": %s,\n' "$gui_enabled"
        printf '  "backupPossible": %s,\n' "$backup_ok"
        printf '  "state": "%s",\n' "$(json_escape "$state")"
        printf '  "stage": "%s",\n' "$(json_escape "$stage")"
        printf '  "progressPercent": %s,\n' "${pct:-0}"
        printf '  "currentVersion": "%s",\n' "$(json_escape "$cur_ver")"
        printf '  "releaseDir": "%s",\n' "$(json_escape "$script_dir")"
        printf '  "availableDiskGib": %s,\n' "$disk_gib"
        printf '  "updatedAt": "%s"' "$now_iso"
        if [[ $cancellable == "true" || $cancellable == "false" ]]; then
            printf ',\n  "cancellable": %s' "$cancellable"
        fi
        if [[ $wait_elapsed =~ ^[0-9]+$ ]]; then
            printf ',\n  "waitElapsedSeconds": %s' "$wait_elapsed"
        fi
        if [[ $wait_budget =~ ^[0-9]+$ ]]; then
            printf ',\n  "waitBudgetSeconds": %s' "$wait_budget"
        fi
        if [[ -n $wait_reason ]]; then
            printf ',\n  "waitReason": "%s"' "$(json_escape "$wait_reason")"
        fi
        if [[ -n $target_ver ]]; then
            printf ',\n  "targetVersion": "%s"' "$(json_escape "$target_ver")"
        fi
        if [[ -n $msg ]]; then
            printf ',\n  "message": "%s"' "$(json_escape "$msg")"
        fi
        if [[ -n $log_tail ]]; then
            printf ',\n  "logTail": "%s"' "$(json_escape "$log_tail")"
        fi
        if [[ -n $req_id ]]; then
            printf ',\n  "activeJob": {"requestId": "%s", "action": "%s", "state": "%s", "stage": "%s", "progressPercent": %s, "targetVersion": "%s", "message": "%s", "updatedAt": "%s"}' \
                "$(json_escape "$req_id")" "$(json_escape "$action")" "$(json_escape "$state")" "$(json_escape "$stage")" "${pct:-0}" "$(json_escape "$target_ver")" "$(json_escape "$msg")" "$now_iso"
        fi
        printf '\n}\n'
    } | bridge_python_helper write-file "$ctrl_dir" status.json 0600
}

validate_wait_for_backup_seconds() {
    local raw=${1:-1800}
    if [[ ! $raw =~ ^[0-9]+$ ]] || (( raw < 0 || raw > 3600 )); then
        fail "wait-for-backup-seconds must be an integer between 0 and 3600 (received: ${raw:-<empty>})."
    fi
    printf '%s' "$raw"
}

check_cancel_wait_requested() {
    local expected_req_id=${1:-}
    local ctrl_dir raw_cancel cancel_req_id
    ctrl_dir=$(resolve_control_dir || true)
    [[ -n $ctrl_dir ]] || return 1
    if ! bridge_python_helper exists-regular "$ctrl_dir" cancel-wait.json 2>/dev/null; then
        return 1
    fi
    raw_cancel=$(bridge_python_helper read-file "$ctrl_dir" cancel-wait.json 2>/dev/null || true)
    [[ -n $raw_cancel ]] || return 1
    cancel_req_id=$(printf '%s' "$raw_cancel" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    v = d.get("requestId", "") if isinstance(d, dict) else ""
    print(str(v).strip() if isinstance(v, (str, int, float)) else "")
except Exception:
    pass
' 2>/dev/null || true)
    if [[ -z $expected_req_id || $cancel_req_id == "$expected_req_id" || $cancel_req_id == "active" || -z $cancel_req_id ]]; then
        bridge_python_helper pop-request "$ctrl_dir" cancel-wait.json >/dev/null 2>&1 || true
        return 0
    fi
    return 1
}

detect_active_backup_reason() {
    if [[ -n ${OSCAR_UPDATE_SIMULATE_BUSY_FILE:-} && -e ${OSCAR_UPDATE_SIMULATE_BUSY_FILE} ]]; then
        printf 'simulated-backup-busy'
        return 0
    fi
    if [[ ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d $systemd_runtime_dir ]]; then
        local backup_state
        backup_state=$(systemctl --no-ask-password show -p ActiveState --value oscar-continual-backup.service 2>/dev/null || true)
        case "$backup_state" in
            active|activating|deactivating)
                printf 'continual-backup'
                return 0
                ;;
        esac
    fi
    local dep_id lock_dir lock_file
    dep_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    if [[ -n $dep_id && $dep_id =~ ^[A-Za-z0-9._-]+$ ]]; then
        lock_dir=${OSCAR_STORAGE_LOCK_DIR:-/run/lock/oscar-storage}
        lock_file="$lock_dir/$dep_id.lock"
        if [[ -f $lock_file && ! -L $lock_file ]] && command -v flock >/dev/null 2>&1; then
            if ! ( exec 9<"$lock_file" && flock -n 9 ) 2>/dev/null; then
                printf 'storage-backup-lock'
                return 0
            fi
        fi
    fi
    if [[ ${OSCAR_UPDATE_DRY_RUN_UPGRADE:-0} != 1 ]] && command -v docker >/dev/null 2>&1; then
        local usb_cid
        usb_cid=$(docker ps -q --filter 'label=com.docker.compose.project=oscar-usb-backup' --filter 'status=running' 2>/dev/null | head -n 1 || true)
        if [[ -n $usb_cid ]]; then
            printf 'usb-backup-container'
            return 0
        fi
    fi
    return 1
}

discover_latest_github_release() {
    local channel
    channel=$(normalize_channel "${1:-$(get_persisted_channel)}")
    assert_allowed_github_origin
    command -v curl >/dev/null 2>&1 || fail 'curl is required for GitHub release checks.'

    discovered_version=""
    discovered_sha256=""
    discovered_url=""
    discovered_channel="$channel"
    discovered_prerelease=false

    local -a proto_args=()
    if [[ ${OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL:-0} != 1 ]]; then
        proto_args=(--proto '=https' --proto-redir '=https')
    fi

    local stable_version="" headers loc
    headers=$(curl "${proto_args[@]}" -sI --connect-timeout 8 --max-time 15 \
        -A "OSCAR-SystemUpdater/4.0" \
        "${github_base}/releases/latest" 2>/dev/null || true)
    loc=$(printf '%s\n' "$headers" | awk 'tolower($1) == "location:" { sub(/^[^:]+:[[:space:]]*/, ""); gsub(/\r/, ""); print; exit }')
    if [[ -z $loc ]]; then
        headers=$(curl "${proto_args[@]}" -sD - -o /dev/null --connect-timeout 8 --max-time 15 \
            -A "OSCAR-SystemUpdater/4.0" \
            "${github_base}/releases/latest" 2>/dev/null || true)
        loc=$(printf '%s\n' "$headers" | awk 'tolower($1) == "location:" { sub(/^[^:]+:[[:space:]]*/, ""); gsub(/\r/, ""); print; exit }')
    fi
    if [[ $loc =~ /releases/tag/v([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)([/?#]|$) ]]; then
        stable_version=${BASH_REMATCH[1]}
    fi

    if [[ $channel == dev ]]; then
        local atom cand best=""
        atom=$(curl "${proto_args[@]}" -fsSL --connect-timeout 8 --max-time 15 \
            -A "OSCAR-SystemUpdater/4.0" \
            "${github_base}/releases.atom" 2>/dev/null || true)
        while IFS= read -r cand; do
            [[ $cand =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || continue
            if [[ -z $best ]] || semver_gt "$cand" "$best"; then
                best=$cand
            fi
        done < <(printf '%s\n' "$atom" | grep -Eo '/releases/tag/v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | sed 's|^/releases/tag/v||' | sort -u)
        if [[ -n $best && ( -z $stable_version || ! $(semver_gt "$stable_version" "$best" && echo 1 || echo "") ) ]]; then
            discovered_version=$best
        elif [[ -n $stable_version ]]; then
            discovered_version=$stable_version
        fi
    else
        discovered_version=$stable_version
        if [[ -z $discovered_version ]]; then
            local atom
            atom=$(curl "${proto_args[@]}" -fsSL --connect-timeout 8 --max-time 15 \
                -A "OSCAR-SystemUpdater/4.0" \
                "${github_base}/releases.atom" 2>/dev/null || true)
            discovered_version=$(printf '%s\n' "$atom" | sed -n 's|.*/releases/tag/v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)["/?<].*|\1|p' | head -n 1)
        fi
    fi

    [[ -n $discovered_version ]] || fail "Unable to reach GitHub Releases at ${github_base} (host may be offline; use --from-zip or GUI Offline Bundle Upload)."
    validate_semver_format "$discovered_version"
    [[ $discovered_version == *-* ]] && discovered_prerelease=true

    discovered_url="${github_base}/releases/download/v${discovered_version}/oscar-${discovered_version}.zip"
    local sha_raw
    sha_raw=$(curl "${proto_args[@]}" -fsSL --connect-timeout 8 --max-time 15 \
        -A "OSCAR-SystemUpdater/4.0" \
        "${discovered_url}.sha256" 2>/dev/null || true)
    discovered_sha256=$(printf '%s\n' "$sha_raw" | grep -Eo '\b[0-9a-fA-F]{64}\b' | head -n 1 | tr 'A-F' 'a-f' || true)
}

do_check() {
    local json_mode=false channel=""
    while (($#)); do
        case "$1" in
            --json) json_mode=true ;;
            --channel) shift; channel=$(validate_channel_arg "${1:-}") ;;
            *) fail "Unknown check option: $1" ;;
        esac
        shift
    done
    [[ -n $channel ]] || channel=$(get_persisted_channel)
    local cur_ver update_avail=false
    cur_ver=$(oscar_version)
    discover_latest_github_release "$channel"
    if semver_gt "$discovered_version" "$cur_ver"; then
        update_avail=true
    fi
    if $json_mode; then
        printf '{"currentVersion":"%s","channel":"%s","isPrerelease":%s,"latestVersion":"%s","updateAvailable":%s,"requiresGitHubLogin":false,"downloadUrl":"%s","expectedSha256":"%s"}\n' \
            "$(json_escape "$cur_ver")" "$(json_escape "$discovered_channel")" "$discovered_prerelease" "$(json_escape "$discovered_version")" "$update_avail" "$(json_escape "$discovered_url")" "$(json_escape "$discovered_sha256")"
        return 0
    fi
    printf 'Current installed version: %s\n' "$cur_ver"
    printf 'Release channel:           %s\n' "$discovered_channel"
    printf 'Latest GitHub release:     %s (zero GitHub login required)\n' "$discovered_version"
    [[ -z $discovered_sha256 ]] || printf 'Expected SHA-256:          %s\n' "$discovered_sha256"
    if $update_avail; then
        printf 'Status:                    UPDATE AVAILABLE (%s -> %s)\n' "$cur_ver" "$discovered_version"
        if [[ $discovered_channel == dev ]]; then
            printf 'Apply upgrade:             sudo bash oscar.sh update apply --channel dev\n'
        else
            printf 'Apply upgrade:             sudo bash oscar.sh update apply\n'
        fi
    else
        printf 'Status:                    UP TO DATE\n'
    fi
}

resolve_sibling_target_dir() {
    local target_ver=$1
    local parent_dir parent_name grand_dir candidate
    parent_dir=$(CDPATH= cd -P -- "$script_dir/.." && pwd -P)
    parent_name=$(basename "$parent_dir")
    # Support both /srv/oscar/oscar-3.11.8 and /srv/oscar-test/releases/3.11.8/oscar-3.11.8 layouts
    if [[ $parent_name =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
        grand_dir=$(CDPATH= cd -P -- "$parent_dir/.." && pwd -P)
        install -d -m 0755 "$grand_dir/$target_ver"
        candidate="$grand_dir/$target_ver/oscar-$target_ver"
    else
        candidate="$parent_dir/oscar-$target_ver"
    fi
    if [[ $candidate == "$script_dir" ]]; then
        candidate="${candidate}-r$(date -u +%Y%m%d%H%M%S)"
    fi
    printf '%s' "$candidate"
}

copy_deployment_state_into_target() {
    local src_dir=$1 dst_dir=$2
    [[ -f "$src_dir/.env" ]] || fail "Active release directory $src_dir is missing .env (run init before upgrading)."
    cp -pf "$src_dir/.env" "$dst_dir/.env"

    if [[ -d "$src_dir/secrets" ]]; then
        install -d -m 0700 "$dst_dir/secrets"
        cp -pf "$src_dir/secrets/"* "$dst_dir/secrets/" 2>/dev/null || true
    fi
    if [[ -d "$src_dir/tls" ]]; then
        install -d -m 0700 "$dst_dir/tls"
        cp -pf "$src_dir/tls/"* "$dst_dir/tls/" 2>/dev/null || true
    fi
    for receipt in .oscar-init-state; do
        if [[ -f "$src_dir/$receipt" && ! -L "$src_dir/$receipt" ]]; then
            cp -pf "$src_dir/$receipt" "$dst_dir/$receipt"
        fi
    done
    # Preserve small non-secret host IPC metadata safely via O_NOFOLLOW|O_NONBLOCK bounded copy
    if [[ -d "$src_dir/host-ipc" && ! -L "$src_dir/host-ipc" ]]; then
        install -d -m 0750 "$dst_dir/host-ipc"
        local sub_ipc
        for sub_ipc in usb-backup-control sandbox-control host-admin-control update-control; do
            if [[ $sub_ipc == host-admin-control ]]; then
                install -d -m 0750 "$dst_dir/host-ipc/$sub_ipc"
            else
                install -d -m 0700 "$dst_dir/host-ipc/$sub_ipc"
            fi
            if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
                chown 10001:10001 "$dst_dir/host-ipc/$sub_ipc" 2>/dev/null || true
            fi
        done
        if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
            chown 0:10001 "$dst_dir/host-ipc" 2>/dev/null || true
        fi
        local ipc_rel src_ipc dst_ipc
        for ipc_rel in update-control/channel.json usb-backup-control/last-verify.json; do
            src_ipc="$src_dir/host-ipc/$ipc_rel"
            dst_ipc="$dst_dir/host-ipc/$ipc_rel"
            python3 - "$src_dir/host-ipc" "$ipc_rel" "$dst_ipc" <<'PY' 2>/dev/null || true
import os, stat, sys
ipc_root, rel, dst = sys.argv[1], sys.argv[2], sys.argv[3]
sub, leaf = rel.split("/", 1)
root_fd = os.open(ipc_root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    sub_fd = os.open(sub, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root_fd)
    try:
        fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=sub_fd)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > 65536:
                raise SystemExit(0)
            data = os.read(fd, 65537)
            if len(data) > 65536:
                raise SystemExit(0)
        finally:
            os.close(fd)
    finally:
        os.close(sub_fd)
finally:
    os.close(root_fd)
dst_dir = os.path.dirname(dst)
tmp_path = os.path.join(dst_dir, f".{leaf}.copy.{os.getpid()}")
out_fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
try:
    os.write(out_fd, data)
    os.fsync(out_fd)
finally:
    os.close(out_fd)
os.replace(tmp_path, dst)
PY
            if [[ -f $dst_ipc && ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
                chown 10001:10001 "$dst_ipc" 2>/dev/null || true
            fi
        done
    fi
}

is_valid_sha256_hex() {
    [[ ${1:-} =~ ^[0-9a-fA-F]{64}$ ]]
}

is_signed_updates_required() {
    local default_val=${1:-true}
    local val=${OSCAR_REQUIRE_SIGNED_UPDATES:-}
    [[ -n $val ]] || val=$(env_value OSCAR_REQUIRE_SIGNED_UPDATES "$default_val")
    case "${val,,}" in
        1|true|yes|required) return 0 ;;
        *) return 1 ;;
    esac
}

resolve_signing_pubkey() {
    local cand
    for cand in \
        "${OSCAR_RELEASE_SIGNING_PUBKEY:-}" \
        "$script_dir/secrets/release-signing-pubkey.pem" \
        "$script_dir/release-signing-pubkey.pem" \
        "/etc/oscar/release-signing-pubkey.pem"; do
        [[ -n $cand ]] || continue
        if [[ -e $cand || -L $cand ]]; then
            [[ -f $cand && ! -L $cand ]] || fail "Release signing public key must be a regular non-symlink file: $cand"
            if [[ ${EUID:-$(id -u)} -eq 0 && ${OSCAR_UPDATE_ALLOW_NONROOT:-0} != 1 ]]; then
                local owner perm
                owner=$(stat -c '%u' "$cand" 2>/dev/null || printf 'invalid')
                perm=$(stat -c '%a' "$cand" 2>/dev/null || printf '777')
                [[ $owner == "0" ]] || fail "Release signing public key must be owned by root (UID 0): $cand"
                (( (8#$perm & 8#022) == 0 )) || fail "Release signing public key must not be group/world-writable ($perm): $cand"
            fi
            printf '%s' "$cand"
            return 0
        fi
    done
    # No pinned key: succeed with empty output. A non-zero status means a key exists but is unsafe.
    return 0
}

# Detached Ed25519 / minisign cryptographic release signature verification.
# Provisioning & rotation workflow:
#   1. Generate an offline release signing keypair (outside git) and pin the public key:
#        tools/init-release-signing-key.sh
#      (or manually:
#        openssl genpkey -algorithm ED25519 -out release-signing-key.pem
#        openssl pkey -in release-signing-key.pem -pubout -out release-signing-pubkey.pem)
#   2. Sign each release archive automatically in GitHub Actions via repository secret
#      OSCAR_RELEASE_SIGNING_PRIVATE_KEY (or off-host with:
#        openssl pkeyutl -sign -inkey release-signing-key.pem -rawin -in oscar-X.Y.Z.zip -out oscar-X.Y.Z.zip.sig)
#   3. Multiple concatenated PEM PUBLIC KEY blocks (up to 16) are supported in
#      release-signing-pubkey.pem for zero-downtime 2-release bridge key rotations.
#   4. The public key is resolved from (first match): OSCAR_RELEASE_SIGNING_PUBKEY,
#      secrets/release-signing-pubkey.pem, bundled release-signing-pubkey.pem, or
#      /etc/oscar/release-signing-pubkey.pem. Set OSCAR_REQUIRE_SIGNED_UPDATES=true
#      in .env to fail closed if no pinned public key is present.
verify_release_signature() {
    local zip_path=$1 work_tmp=$2 dl_url=${3:-} log_file=$4 allow_unsigned=${5:-false}
    local pubkey="" required=false
    if [[ $allow_unsigned == true ]]; then
        required=false
    elif is_signed_updates_required true; then
        required=true
    fi
    # fail inside resolve_signing_pubkey only exits this command substitution, so an unsafe
    # pinned key (symlink, not root-owned, writable) must be caught here rather than read as "no key".
    if ! pubkey=$(resolve_signing_pubkey 2>>"$log_file"); then
        printf 'ERROR: The pinned release signing public key failed its safety checks; refusing the update.\n' >>"$log_file"
        return 1
    fi
    if [[ -z $pubkey ]]; then
        if $required; then
            printf 'ERROR: Signed release verification is required (default for bridge updates; pass CLI --allow-unsigned or set OSCAR_REQUIRE_SIGNED_UPDATES=false to opt out), but no root-owned release signing public key was found at secrets/release-signing-pubkey.pem, release-signing-pubkey.pem, or /etc/oscar/release-signing-pubkey.pem.\n' >>"$log_file"
            return 1
        fi
        return 0
    fi
    if [[ $allow_unsigned == true ]]; then
        printf 'WARNING: Proceeding without release signature verification due to explicit CLI --allow-unsigned opt-out.\n' >>"$log_file"
        return 0
    fi

    local -a proto_args=()
    if [[ ${OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL:-0} != 1 ]]; then
        proto_args=(--proto '=https' --proto-redir '=https')
    fi
    local sig_file="" sig_kind=""
    if [[ -f "${zip_path}.sig" && ! -L "${zip_path}.sig" ]]; then
        sig_file="${zip_path}.sig"
        sig_kind="ed25519"
    elif [[ -f "${zip_path}.minisig" && ! -L "${zip_path}.minisig" ]]; then
        sig_file="${zip_path}.minisig"
        sig_kind="minisign"
    elif [[ -n $dl_url ]]; then
        if curl "${proto_args[@]}" -fsSL --connect-timeout 8 --max-time 15 -A "OSCAR-SystemUpdater/4.0" -o "$work_tmp/release.zip.sig" "${dl_url}.sig" 2>>"$log_file"; then
            sig_file="$work_tmp/release.zip.sig"
            sig_kind="ed25519"
        elif curl "${proto_args[@]}" -fsSL --connect-timeout 8 --max-time 15 -A "OSCAR-SystemUpdater/4.0" -o "$work_tmp/release.zip.minisig" "${dl_url}.minisig" 2>>"$log_file"; then
            sig_file="$work_tmp/release.zip.minisig"
            sig_kind="minisign"
        fi
    fi

    if [[ -z $sig_file || ! -s $sig_file ]]; then
        printf 'ERROR: Detached release signature (.sig or .minisig) is required by %s but was not found.\n' "$pubkey" >>"$log_file"
        return 1
    fi

    if [[ $sig_kind == "minisign" ]] || head -n 1 "$pubkey" 2>/dev/null | grep -q '^untrusted comment:'; then
        if ! command -v minisign >/dev/null 2>&1; then
            printf 'ERROR: minisign binary is required to verify %s.\n' "$sig_file" >>"$log_file"
            return 1
        fi
        minisign -V -p "$pubkey" -m "$zip_path" -x "$sig_file" >>"$log_file" 2>&1
        return $?
    fi

    if ! command -v openssl >/dev/null 2>&1; then
        printf 'ERROR: openssl is required to verify Ed25519 release signature %s.\n' "$sig_file" >>"$log_file"
        return 1
    fi

    # Accept raw 64-byte Ed25519 signatures or Base64-encoded 64-byte signatures,
    # and extract 1..16 PEM PUBLIC KEY blocks to support zero-downtime key rotation.
    local raw_sig="$work_tmp/release.sig.bin"
    local pubkey_dir="$work_tmp/pubkeys"
    rm -rf -- "$pubkey_dir"
    mkdir -p "$pubkey_dir"
    python3 - "$sig_file" "$raw_sig" "$pubkey" "$pubkey_dir" <<'PY' >>"$log_file" 2>&1 || return 1
import base64, pathlib, re, sys

raw = pathlib.Path(sys.argv[1]).read_bytes()
if len(raw) == 64:
    sig_bytes = raw
else:
    text = raw.decode("ascii", errors="strict").strip()
    sig_bytes = base64.b64decode(text, validate=True)
    if len(sig_bytes) != 64:
        raise SystemExit(f"Invalid Ed25519 signature length: {len(sig_bytes)} bytes")
pathlib.Path(sys.argv[2]).write_bytes(sig_bytes)

pem_text = pathlib.Path(sys.argv[3]).read_text(encoding="utf-8", errors="strict")
blocks = re.findall(
    r"-----BEGIN PUBLIC KEY-----\r?\n[\s\S]*?-----END PUBLIC KEY-----",
    pem_text,
)
if not blocks:
    raise SystemExit(f"No valid PEM PUBLIC KEY block found in {sys.argv[3]}")
if len(blocks) > 16:
    raise SystemExit(f"Refused release signing key bundle with {len(blocks)} keys (max 16): {sys.argv[3]}")
out_dir = pathlib.Path(sys.argv[4])
for idx, block in enumerate(blocks, start=1):
    normalized = block.replace("\r\n", "\n").strip() + "\n"
    (out_dir / f"key-{idx:02d}.pem").write_text(normalized, encoding="ascii")
PY

    local key_part matched=false
    for key_part in "$pubkey_dir"/key-*.pem; do
        [[ -f $key_part ]] || continue
        if openssl pkeyutl -verify -pubin -inkey "$key_part" -rawin -in "$zip_path" -sigfile "$raw_sig" >>"$log_file" 2>&1; then
            matched=true
            break
        fi
    done
    if $matched; then
        return 0
    fi
    printf 'ERROR: Detached Ed25519 release signature verification failed against all pinned public key(s) in %s.\n' "$pubkey" >>"$log_file"
    return 1
}

validate_and_extract_release_zip() {
    local zip_path=$1 extract_stage=$2 log_file=$3
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$zip_path" "$extract_stage" >>"$log_file" 2>&1 <<'PY'
import os, pathlib, re, stat, sys, zipfile

zip_path = sys.argv[1]
dst_root = pathlib.Path(sys.argv[2]).resolve()
MAX_ENTRIES = 100000
MAX_UNCOMPRESSED_BYTES = 8 * 1024 * 1024 * 1024
DRIVE_RE = re.compile(r"^[A-Za-z]:")

with zipfile.ZipFile(zip_path, "r") as zf:
    infos = zf.infolist()
    if not infos or len(infos) > MAX_ENTRIES:
        raise SystemExit(f"Rejected release archive with invalid entry count: {len(infos)}")

    total_uncompressed = 0
    top_roots = set()
    # Pass 1: strictly pre-validate EVERY archive member before touching the filesystem.
    for info in infos:
        raw_name = info.filename
        if not raw_name or "\x00" in raw_name or "\\" in raw_name:
            raise SystemExit(f"Rejected unsafe archive entry name: {raw_name!r}")
        if raw_name.startswith("/") or DRIVE_RE.match(raw_name):
            raise SystemExit(f"Rejected absolute/drive-qualified entry in release zip: {raw_name}")
        parts = [p for p in raw_name.split("/") if p != ""]
        if not parts or any(p in (".", "..") for p in parts):
            raise SystemExit(f"Rejected path traversal entry in release zip: {raw_name}")
        top_roots.add(parts[0])
        unix_mode = info.external_attr >> 16
        file_type = stat.S_IFMT(unix_mode)
        if file_type and file_type not in (stat.S_IFREG, stat.S_IFDIR):
            raise SystemExit(f"Rejected symlink or special file entry in release zip: {raw_name}")
        target = (dst_root / pathlib.PurePosixPath(*parts)).resolve()
        if dst_root not in target.parents and target != dst_root:
            raise SystemExit(f"Rejected Zip-Slip traversal entry in release zip: {raw_name}")
        total_uncompressed += max(0, info.file_size)
        if total_uncompressed > MAX_UNCOMPRESSED_BYTES:
            raise SystemExit("Rejected release archive exceeding 8 GiB uncompressed safety ceiling")

    if len(top_roots) != 1:
        raise SystemExit(f"Release archive must expand into a single top-level directory (found: {sorted(top_roots)})")

    # Pass 2: extract validated entries without preserving setuid/setgid/sticky bits.
    actual_written = 0
    for info in infos:
        parts = [p for p in info.filename.split("/") if p != ""]
        target = dst_root.joinpath(*parts)
        if info.is_dir():
            target.mkdir(parents=True, exist_ok=True)
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.is_symlink():
            raise SystemExit(f"Refused pre-existing symlink during extraction: {target}")
        with zf.open(info, "r") as src_fh, open(target, "wb") as dst_fh:
            while True:
                buf = src_fh.read(1024 * 1024)
                if not buf:
                    break
                actual_written += len(buf)
                if actual_written > MAX_UNCOMPRESSED_BYTES:
                    raise SystemExit("Rejected release archive exceeding 8 GiB decompressed byte limit")
                dst_fh.write(buf)
        unix_mode = info.external_attr >> 16
        if unix_mode:
            os.chmod(target, stat.S_IMODE(unix_mode) & 0o777)
        elif str(target).endswith(".sh"):
            os.chmod(target, 0o755)
PY
        return $?
    fi

    # Fallback when python3 is absent: pre-validate every entry with unzip -Z before extracting.
    local listing_meta
    listing_meta=$(unzip -Z "$zip_path" 2>>"$log_file") || return 1
    if printf '%s\n' "$listing_meta" | awk 'NR > 2 && NF >= 9 { mode=$1; name=$9; if (substr(mode,1,1) == "l" || name ~ /^\// || name ~ /^[A-Za-z]:/ || name ~ /(^|\/)\.\.(\/|$)/ || name ~ /\\/) { print "UNSAFE:" mode " " name; exit 1 } }' >>"$log_file"; then
        unzip -q -DD "$zip_path" -d "$extract_stage" >>"$log_file" 2>&1
    else
        return 1
    fi
}

inspect_zip_version_safe() {
    local zip_path=$1
    python3 - "$zip_path" <<'PY'
import re, stat, sys, zipfile
DRIVE_RE = re.compile(r"^[A-Za-z]:")
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    for info in zf.infolist():
        name = info.filename
        if not name or "\x00" in name or "\\" in name or name.startswith("/") or DRIVE_RE.match(name):
            raise SystemExit("Rejected unsafe path in release zip")
        parts = [p for p in name.split("/") if p != ""]
        if not parts or any(p in (".", "..") for p in parts):
            raise SystemExit("Rejected path traversal in release zip")
        unix_mode = info.external_attr >> 16
        file_type = stat.S_IFMT(unix_mode)
        if file_type and file_type not in (stat.S_IFREG, stat.S_IFDIR):
            raise SystemExit("Rejected symlink/special file in release zip")
    for info in zf.infolist():
        if info.filename.endswith("/.env.example") and not info.is_dir():
            with zf.open(info, "r") as fh:
                raw = fh.read(65537)
            if len(raw) > 65536:
                raise SystemExit("Rejected oversized .env.example in release zip")
            for line in raw.decode("utf-8", errors="ignore").splitlines():
                if line.startswith("OSCAR_VERSION="):
                    print(line.split("=", 1)[1].strip())
                    raise SystemExit(0)
PY
}

verify_local_https_ready() {
    local target_dir=$1
    local port
    port=$(env_value OSCAR_HTTPS_PORT '443' "$target_dir/.env")
    if ! command -v curl >/dev/null 2>&1; then
        return 0
    fi
    local attempt
    for attempt in $(seq 1 30); do
        if curl -fsSk --connect-timeout 3 --max-time 5 "https://127.0.0.1:${port}/healthz" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    return 1
}

cleanup_orphaned_usb_stage_volumes() {
    local log_file=${1:-/dev/null}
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
# Docker volume CreatedAt may be RFC3339 (2026-12-01T10:00:00Z / +00:00) or Go String format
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
            printf 'Pruning orphaned ephemeral backup volume %s (age=%ss >= %ss)...\n' "$vol" "$age_sec" "$max_age_sec" >>"$log_file"
            docker volume rm "$vol" >>"$log_file" 2>&1 </dev/null || true
        fi
    done < <(docker volume ls --format '{{.Name}}' 2>/dev/null || true)
}

prune_superseded_releases_and_artifacts() {
    local active_dir=$1 prior_dir=$2 active_ver=$3 log_file=${4:-/dev/null}
    [[ ${OSCAR_UPDATE_SKIP_PRUNE:-0} != 1 ]] || return 0
    local keep_prior=${OSCAR_KEEP_PRIOR_RELEASES:-}
    [[ -n $keep_prior ]] || keep_prior=$(env_value OSCAR_KEEP_PRIOR_RELEASES '1' "$active_dir/.env")
    [[ $keep_prior =~ ^[0-9]+$ ]] || keep_prior=1

    # Guard: refuse cleanup if a PostgreSQL side-by-side rollback directory is still present.
    if [[ ${OSCAR_UPDATE_DRY_RUN_UPGRADE:-0} != 1 && -n $active_ver ]] && command -v docker >/dev/null 2>&1; then
        local rb_check=""
        rb_check=$(docker run --rm --memory=128m --pids-limit=64 --network none --read-only \
            --user 999:999 -v oscar_postgres_data:/var/lib/postgresql:ro \
            --entrypoint find "oscar-postgis:${active_ver}" \
            /var/lib/postgresql -maxdepth 1 -name '.oscar-rollback-*' \
            2>/dev/null </dev/null || true)
        if [[ $rb_check == */.oscar-rollback-* ]]; then
            printf 'Skipping post-upgrade cleanup because a PostgreSQL .oscar-rollback-* directory is still present.\n' >>"$log_file"
            return 0
        fi
    fi

    local active_real prior_real parent_dir parent_name search_root nested_layout=false
    active_real=$(CDPATH= cd -P -- "$active_dir" && pwd -P) || return 0
    prior_real=$(CDPATH= cd -P -- "$prior_dir" 2>/dev/null && pwd -P || printf '%s' "$prior_dir")
    parent_dir=$(CDPATH= cd -P -- "$active_real/.." && pwd -P) || return 0
    parent_name=$(basename "$parent_dir")
    if [[ $parent_name =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
        search_root=$(CDPATH= cd -P -- "$parent_dir/.." && pwd -P) || return 0
        nested_layout=true
    else
        search_root=$parent_dir
    fi

    # Resolve protected storage roots so pruning can NEVER touch archive/backup data.
    local -a protected_roots=("$active_real")
    local raw_path abs_path
    for raw_path in \
        "$(env_value OSCAR_ARCHIVE_DIR '' "$active_real/.env")" \
        "$(env_value OSCAR_BACKUP_DIR '' "$active_real/.env")"; do
        [[ -n $raw_path ]] || continue
        if [[ $raw_path == /* ]]; then
            abs_path=$(realpath -m -- "$raw_path" 2>/dev/null || printf '%s' "$raw_path")
        else
            abs_path=$(realpath -m -- "$active_real/$raw_path" 2>/dev/null || printf '%s/%s' "$active_real" "$raw_path")
        fi
        [[ -n $abs_path ]] && protected_roots+=("$abs_path")
    done

    is_protected_release_candidate() {
        local cand=$1 prot
        for prot in "${protected_roots[@]}"; do
            [[ -n $prot ]] || continue
            if [[ $cand == "$prot" || $prot == "$cand/"* || $cand == "$prot/"* ]]; then
                return 0
            fi
        done
        return 1
    }

    is_oscar_release_dir() {
        local d=$1 b
        [[ -d $d && ! -L $d ]] || return 1
        b=$(basename "$d")
        [[ $b =~ ^oscar-[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(-r[0-9]{14})?$ ]] || return 1
        [[ -f "$d/compose.yaml" && ! -L "$d/compose.yaml" ]] || return 1
        [[ -f "$d/oscar-setup.sh" && ! -L "$d/oscar-setup.sh" ]] || return 1
        [[ -f "$d/.env.example" && ! -L "$d/.env.example" ]] || return 1
        return 0
    }

    local -a other_candidates=()
    local entry sub cand_real mtime
    if $nested_layout; then
        for entry in "$search_root"/*; do
            [[ -d $entry && ! -L $entry ]] || continue
            [[ $(basename "$entry") =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || continue
            for sub in "$entry"/oscar-*; do
                is_oscar_release_dir "$sub" || continue
                cand_real=$(CDPATH= cd -P -- "$sub" && pwd -P) || continue
                is_protected_release_candidate "$cand_real" && continue
                [[ $cand_real == "$prior_real" ]] && continue
                mtime=$(stat -c '%Y' "$cand_real" 2>/dev/null || echo 0)
                other_candidates+=("${mtime}|${cand_real}")
            done
        done
    else
        for entry in "$search_root"/oscar-*; do
            is_oscar_release_dir "$entry" || continue
            cand_real=$(CDPATH= cd -P -- "$entry" && pwd -P) || continue
            is_protected_release_candidate "$cand_real" && continue
            [[ $cand_real == "$prior_real" ]] && continue
            mtime=$(stat -c '%Y' "$cand_real" 2>/dev/null || echo 0)
            other_candidates+=("${mtime}|${cand_real}")
        done
    fi

    # Build ordered list of prior releases: immediate rollback ($prior_real) first,
    # followed by remaining OSCAR release directories sorted newest-first by mtime.
    local -a ordered_priors=()
    if [[ $prior_real != "$active_real" ]] && is_oscar_release_dir "$prior_real" && ! is_protected_release_candidate "$prior_real"; then
        ordered_priors+=("$prior_real")
    fi
    if ((${#other_candidates[@]} > 0)); then
        local line
        while IFS= read -r line; do
            [[ -n $line ]] || continue
            ordered_priors+=("${line#*|}")
        done < <(printf '%s\n' "${other_candidates[@]}" | sort -t'|' -k1,1nr -k2,2r)
    fi

    local -A retained_versions=()
    [[ -n $active_ver ]] && retained_versions[$active_ver]=1
    local env_ver
    env_ver=$(env_value OSCAR_VERSION '' "$active_real/.env")
    [[ -n $env_ver ]] && retained_versions[$env_ver]=1

    local -a retained_release_dirs=("$active_real")
    local idx=0 kept_prior_versions=0 dir_cand cand_ver nested_parent
    for dir_cand in "${ordered_priors[@]}"; do
        if ((idx < keep_prior)); then
            retained_release_dirs+=("$dir_cand")
            cand_ver=$(env_value OSCAR_VERSION '' "$dir_cand/.env")
            [[ -n $cand_ver ]] || cand_ver=$(env_value OSCAR_VERSION '' "$dir_cand/.env.example")
            if [[ -n $cand_ver && -z ${retained_versions[$cand_ver]:-} && kept_prior_versions -lt keep_prior ]]; then
                retained_versions[$cand_ver]=1
                ((kept_prior_versions += 1))
            fi
        else
            printf 'Pruning superseded OSCAR release directory: %s (keeping active + %s prior)\n' "$dir_cand" "$keep_prior" >>"$log_file"
            rm -rf -- "$dir_cand" 2>>"$log_file" || true
            if $nested_layout; then
                nested_parent=$(dirname "$dir_cand")
                rmdir -- "$nested_parent" 2>/dev/null || true
            fi
        fi
        ((idx += 1))
    done
    # Always protect at most keep_prior (default: 1) prior rollback version images.
    if ((keep_prior >= 1 && kept_prior_versions < keep_prior)); then
        if [[ -n $prior_real && $prior_real != "$active_real" ]]; then
            local prev_ver
            prev_ver=$(oscar_version)
            if [[ -n $prev_ver && -z ${retained_versions[$prev_ver]:-} ]]; then
                retained_versions[$prev_ver]=1
                ((kept_prior_versions += 1))
            fi
        fi
        # Fallback for single-directory/in-place upgrades with no sibling release folder on disk:
        # still protect the newest non-active semver image tag(s) up to keep_prior.
        if ((kept_prior_versions < keep_prior)) && command -v docker >/dev/null 2>&1; then
            local fallback_tag
            while IFS= read -r fallback_tag; do
                [[ -n $fallback_tag ]] || continue
                [[ $fallback_tag =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || continue
                [[ -z ${retained_versions[$fallback_tag]:-} ]] || continue
                retained_versions[$fallback_tag]=1
                ((kept_prior_versions += 1))
                ((kept_prior_versions < keep_prior)) || break
            done < <(docker image ls --format '{{.Repository}}|{{.Tag}}' 2>/dev/null | awk -F'|' '$1 == "oscar" || $1 ~ /\/oscar$/ { print $2 }' | sort -V -r -u || true)
        fi
    fi

    # Prune superseded OSCAR container images (keeping active + at most keep_prior prior versions),
    # unreferenced stale bundled base tags, dangling layers, bounded BuildKit cache, and orphaned USB stage volumes.
    if [[ ${OSCAR_UPDATE_DRY_RUN_UPGRADE:-0} != 1 || ${OSCAR_UPDATE_ENABLE_DOCKER_PRUNE:-0} == 1 ]] && command -v docker >/dev/null 2>&1; then
        local -A protected_image_ids=()
        local cid_img img_id v repo_name rel_dir_iter
        while IFS= read -r cid_img; do
            [[ -n $cid_img ]] || continue
            img_id=$(docker image inspect --format '{{.Id}}' "$cid_img" 2>/dev/null || true)
            [[ -n $img_id ]] && protected_image_ids[$img_id]=1
        done < <(docker ps -a --format '{{.Image}}' 2>/dev/null | sort -u || true)

        for rel_dir_iter in "${retained_release_dirs[@]}"; do
            if [[ -f "$rel_dir_iter/compose.yaml" && -f "$rel_dir_iter/.env" ]]; then
                while IFS= read -r cid_img; do
                    [[ -n $cid_img ]] || continue
                    img_id=$(docker image inspect --format '{{.Id}}' "$cid_img" 2>/dev/null || true)
                    [[ -n $img_id ]] && protected_image_ids[$img_id]=1
                done < <(docker compose --project-name oscar --project-directory "$rel_dir_iter" \
                    --env-file "$rel_dir_iter/.env" --file "$rel_dir_iter/compose.yaml" \
                    config --images 2>/dev/null || true)
            fi
        done

        for v in "${!retained_versions[@]}"; do
            for repo_name in oscar oscar-postgis oscar-gateway oscar-tunnel oscar-rpm-proxy oscar-academy-proxy oscar-sandbox ghcr.io/ornl/oscar ghcr.io/ornl/oscar-postgis; do
                img_id=$(docker image inspect --format '{{.Id}}' "${repo_name}:${v}" 2>/dev/null || true)
                [[ -n $img_id ]] && protected_image_ids[$img_id]=1
            done
        done

        local repo leaf_repo tag full_id
        while IFS='|' read -r repo tag full_id; do
            [[ -n $repo && -n $tag ]] || continue
            [[ $tag != "<none>" ]] || continue
            leaf_repo=${repo##*/}
            case "$leaf_repo" in
                oscar|oscar-postgis|oscar-gateway|oscar-tunnel|oscar-rpm-proxy|oscar-academy-proxy|oscar-sandbox)
                    [[ $tag =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] || continue
                    [[ -z ${retained_versions[$tag]:-} ]] || continue
                    [[ -z ${protected_image_ids[$full_id]:-} ]] || continue
                    printf 'Pruning superseded OSCAR image: %s:%s\n' "$repo" "$tag" >>"$log_file"
                    docker image rm "${repo}:${tag}" >>"$log_file" 2>&1 </dev/null || true
                    ;;
                *)
                    case "$repo" in
                        nginx/nginx-unprivileged|postgis/postgis|ghcr.io/ornl/postgis)
                            [[ -z ${protected_image_ids[$full_id]:-} ]] || continue
                            printf 'Pruning unreferenced superseded base image: %s:%s\n' "$repo" "$tag" >>"$log_file"
                            docker image rm "${repo}:${tag}" >>"$log_file" 2>&1 </dev/null || true
                            ;;
                        *) continue ;;
                    esac
                    ;;
            esac
        done < <(docker image ls --no-trunc --format '{{.Repository}}|{{.Tag}}|{{.ID}}' 2>/dev/null || true)

        docker image prune --force --filter "dangling=true" >>"$log_file" 2>&1 </dev/null || true
        local build_cache_cap=${OSCAR_BUILD_CACHE_KEEP_STORAGE:-4GB}
        docker builder prune --force --filter "until=24h" >>"$log_file" 2>&1 </dev/null || true
        if ! docker builder prune --force --reserved-space "$build_cache_cap" >>"$log_file" 2>&1 </dev/null; then
            docker builder prune --force --keep-storage "$build_cache_cap" >>"$log_file" 2>&1 </dev/null || true
        fi
        cleanup_orphaned_usb_stage_volumes "$log_file"
    fi

    # Zero-downtime post-upgrade housekeeping (skipped during dry-run tests):
    # cap systemd journal logs, trim macOS Lima sparse APFS blocks immediately
    # after image/release pruning, and refresh host-health telemetry so
    # /health?tab=infrastructure immediately reflects reclaimed disk headroom.
    if [[ ${OSCAR_UPDATE_DRY_RUN_UPGRADE:-0} != 1 ]]; then
        if command -v journalctl >/dev/null 2>&1; then
            journalctl --vacuum-size=256M --vacuum-time=14d >>"$log_file" 2>&1 </dev/null || true
        fi
        if [[ -f /var/lib/oscar-host/runtime-mode && ! -L /var/lib/oscar-host/runtime-mode ]] &&
           grep -qx 'macos-vz-lima' /var/lib/oscar-host/runtime-mode 2>/dev/null &&
           command -v fstrim >/dev/null 2>&1; then
            fstrim -v /srv/oscar >>"$log_file" 2>&1 </dev/null || true
            fstrim -v / >>"$log_file" 2>&1 </dev/null || true
        fi
        if [[ -f "$active_dir/oscar-host-health.sh" && ! -L "$active_dir/oscar-host-health.sh" ]]; then
            bash "$active_dir/oscar-host-health.sh" snapshot --quiet >>"$log_file" 2>&1 </dev/null || true
        fi
    fi
}

perform_upgrade() {
    local target_ver=${1:-} zip_source=${2:-} expected_sha=${3:-} backup_first=${4:-false} req_id=${5:-cli} action_name=${6:-upgrade} channel=${7:-} wait_budget_raw=${8:-1800} allow_unsigned=${9:-false} allow_downgrade=${10:-false}
    # Only explicit CLI invocations may opt out of signature or monotonic-version enforcement.
    if [[ $action_name != cli-* ]]; then
        allow_unsigned=false
        allow_downgrade=false
    fi
    local wait_budget_sec
    wait_budget_sec=$(validate_wait_for_backup_seconds "${wait_budget_raw:-1800}")
    [[ -n $channel ]] || channel=$(get_persisted_channel)
    require_root
    [[ -f "$script_dir/.env" ]] || fail 'Current OSCAR directory is not initialized (.env not found).'
    command -v python3 >/dev/null 2>&1 || command -v unzip >/dev/null 2>&1 || fail 'python3 or unzip is required to extract OSCAR release archives.'
    command -v sha256sum >/dev/null 2>&1 || fail 'sha256sum is required to verify OSCAR release archives.'

    local work_tmp log_file
    work_tmp=$(mktemp -d "${TMPDIR:-/tmp}/oscar-update.XXXXXX")
    chmod 0700 "$work_tmp"
    log_file="$work_tmp/update.log"
    : >"$log_file"

    _oscar_update_paused_cb_timer=0
    _oscar_update_log_file=$log_file
    resume_continual_backup_timer() {
        local rc=$?
        set +e
        trap '' HUP INT TERM
        if declare -F oscar_maintenance_resume_backup_timer >/dev/null 2>&1; then
            oscar_maintenance_resume_backup_timer "$$" false "${_oscar_update_log_file:-}" || true
        elif (( ${_oscar_update_paused_cb_timer:-0} == 1 )); then
            _oscar_update_paused_cb_timer=0
            if [[ -n ${_oscar_update_log_file:-} ]]; then
                systemctl --no-ask-password start oscar-continual-backup.timer >>"$_oscar_update_log_file" 2>&1 </dev/null || true
            else
                systemctl --no-ask-password start oscar-continual-backup.timer >/dev/null 2>&1 </dev/null || true
            fi
        fi
        return "$rc"
    }
    trap resume_continual_backup_timer EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if declare -F oscar_maintenance_pause_backup_timer >/dev/null 2>&1; then
        oscar_maintenance_pause_backup_timer "system-update" "$$" "$systemd_runtime_dir" "$log_file"
    elif [[ ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d $systemd_runtime_dir ]]; then
        if systemctl --no-ask-password is-active --quiet oscar-continual-backup.timer 2>/dev/null; then
            systemctl --no-ask-password stop oscar-continual-backup.timer >>"$log_file" 2>&1 </dev/null || true
            _oscar_update_paused_cb_timer=1
        fi
    fi

    # Queued wait-for-backup gate (ahead of CHECKING for Windows/Linux parity):
    # wait cleanly for any in-flight continual backup, manual storage backup lock,
    # or USB backup container while reporting live WAITING_FOR_BACKUP status and
    # honoring administrator Cancel Wait requests.
    local wait_start_epoch wait_elapsed=0 wait_poll_sec busy_reason="" last_log_sec=-999
    wait_start_epoch=$(date +%s)
    wait_poll_sec=${OSCAR_UPDATE_WAIT_POLL_SECONDS:-2}
    [[ $wait_poll_sec =~ ^[1-9][0-9]*$ ]] || wait_poll_sec=2
    while true; do
        if check_cancel_wait_requested "$req_id"; then
            resume_continual_backup_timer
            trap - EXIT HUP INT TERM
            printf 'Queued upgrade wait cancelled by administrator before modifying containers.\n' >>"$log_file"
            write_bridge_status "CANCELLED" "CANCELLED" 0 "$target_ver" "$req_id" "$action_name" "Queued upgrade wait was cancelled before modifying containers." "$log_file" "false"
            rm -rf -- "$work_tmp"
            return 0
        fi
        busy_reason=$(detect_active_backup_reason || true)
        if [[ -z $busy_reason ]]; then
            break
        fi
        wait_elapsed=$(( $(date +%s) - wait_start_epoch ))
        if (( wait_budget_sec == 0 || wait_elapsed >= wait_budget_sec )); then
            resume_continual_backup_timer
            trap - EXIT HUP INT TERM
            local timeout_msg="Timed out after ${wait_elapsed}s waiting for active backup (${busy_reason}) to finish before starting upgrade."
            printf '%s\n' "$timeout_msg" >>"$log_file"
            write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "$timeout_msg" "$log_file" "false" "$wait_elapsed" "$wait_budget_sec" "$busy_reason"
            rm -rf -- "$work_tmp"
            fail "$timeout_msg"
        fi
        local wait_msg="Waiting for active backup to complete before starting upgrade (${wait_elapsed}s / ${wait_budget_sec}s; ${busy_reason})..."
        if (( wait_elapsed - last_log_sec >= 15 )); then
            printf '%s\n' "$wait_msg" >>"$log_file"
            printf '%s\n' "$wait_msg" >&2
            last_log_sec=$wait_elapsed
        fi
        write_bridge_status "WAITING_FOR_BACKUP" "WAITING_FOR_BACKUP" 8 "$target_ver" "$req_id" "$action_name" "$wait_msg" "$log_file" "true" "$wait_elapsed" "$wait_budget_sec" "$busy_reason"
        sleep "$wait_poll_sec"
    done

    # Final cancel check right before leaving the safe wait-for-backup boundary.
    if check_cancel_wait_requested "$req_id"; then
        resume_continual_backup_timer
        trap - EXIT
        printf 'Queued upgrade wait cancelled by administrator right before starting upgrade.\n' >>"$log_file"
        write_bridge_status "CANCELLED" "CANCELLED" 0 "$target_ver" "$req_id" "$action_name" "Queued upgrade wait was cancelled before modifying containers." "$log_file" "false"
        rm -rf -- "$work_tmp"
        trap - EXIT HUP INT TERM
        return 0
    fi

    local -a proto_args=()
    if [[ ${OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL:-0} != 1 ]]; then
        proto_args=(--proto '=https' --proto-redir '=https')
    fi
    local cur_ver
    cur_ver=$(oscar_version)

    local downloaded_zip="" dl_url="" local_zip_verified=false
    if [[ -z $zip_source ]]; then
        write_bridge_status "RUNNING" "CHECKING" 10 "$target_ver" "$req_id" "$action_name" "Checking GitHub Releases (no login required)..." "$log_file"
        assert_allowed_github_origin
        if [[ -z $target_ver ]]; then
            discover_latest_github_release "$channel"
            target_ver=$discovered_version
            [[ -n $expected_sha ]] || expected_sha=$discovered_sha256
        fi
        if ! is_semver_40 "$target_ver"; then
            write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "In-place system update requires OSCAR 4.0.0 or newer (received ${target_ver})." "$log_file"
            rm -rf -- "$work_tmp"
            fail "In-place system update requires OSCAR 4.0.0 or newer (received $target_ver)."
        fi
        if [[ $allow_downgrade != true ]] && is_semver_40 "$cur_ver" && semver_gt "$cur_ver" "$target_ver"; then
            write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Refusing downgrade from installed OSCAR ${cur_ver} to ${target_ver}." "$log_file"
            rm -rf -- "$work_tmp"
            fail "Refusing downgrade from installed OSCAR ${cur_ver} to ${target_ver} (pass CLI --allow-downgrade to override)."
        fi
        if [[ -z $expected_sha ]]; then
            local sha_url="${github_base}/releases/download/v${target_ver}/oscar-${target_ver}.zip.sha256"
            expected_sha=$(curl "${proto_args[@]}" -fsSL --connect-timeout 8 --max-time 15 -A "OSCAR-SystemUpdater/4.0" "$sha_url" 2>>"$log_file" | grep -Eo '\b[0-9a-fA-F]{64}\b' | head -n 1 | tr 'A-F' 'a-f' || true)
        fi
        if ! is_valid_sha256_hex "$expected_sha"; then
            write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Valid 64-character SHA-256 checksum not found for v${target_ver}." "$log_file"
            rm -rf -- "$work_tmp"
            fail "Could not retrieve valid SHA-256 checksum for oscar-${target_ver}.zip."
        fi
    else
        [[ -f $zip_source && ! -L $zip_source ]] || {
            write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Bundle zip file not found or is a symlink." "$log_file"
            rm -rf -- "$work_tmp"
            fail "Bundle zip file not found: $zip_source"
        }
        # Require valid 64-hex SHA-256 on ALL staged updates (never allow blank expectedSha256).
        if [[ -z $expected_sha && $action_name != "upgrade-staged" && -f "${zip_source}.sha256" && ! -L "${zip_source}.sha256" ]]; then
            expected_sha=$(grep -Eo '\b[0-9a-fA-F]{64}\b' "${zip_source}.sha256" | head -n 1 | tr 'A-F' 'a-f' || true)
        fi
        if ! is_valid_sha256_hex "$expected_sha"; then
            if [[ $action_name == "upgrade-staged" || $action_name == "cli-staged-upgrade" || ${OSCAR_UPDATE_ALLOW_UNVERIFIED_CLI_ZIP:-0} != 1 ]]; then
                write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Rejected update bundle: a valid 64-character SHA-256 expectedSha256 is required before extraction." "$log_file"
                rm -rf -- "$work_tmp"
                fail "Refusing update bundle without a valid 64-character SHA-256 expectedSha256."
            fi
        fi
        # Copy caller-supplied bundle into root-private work_tmp before verifying digest, signature, or ZIP headers.
        local staged_copy="$work_tmp/input-bundle.zip"
        cp -f -- "$zip_source" "$staged_copy"
        chmod 0600 "$staged_copy"
        for sig_ext in .sig .minisig; do
            if [[ -f "${zip_source}${sig_ext}" && ! -L "${zip_source}${sig_ext}" ]]; then
                cp -f -- "${zip_source}${sig_ext}" "${staged_copy}${sig_ext}"
                chmod 0600 "${staged_copy}${sig_ext}"
            fi
        done
        zip_source=$staged_copy
        if [[ -n $target_ver ]] && ! is_semver_40 "$target_ver"; then
            write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "In-place system update requires OSCAR 4.0.0 or newer (received ${target_ver})." "$log_file"
            rm -rf -- "$work_tmp"
            fail "In-place system update requires OSCAR 4.0.0 or newer (received $target_ver)."
        fi
    fi

    assert_free_disk "$script_dir"

    if [[ $backup_first == true ]]; then
        if is_usb_backup_attached && [[ -f "$script_dir/oscar-usb-backup.sh" ]]; then
            write_bridge_status "RUNNING" "BACKING_UP" 22 "$target_ver" "$req_id" "$action_name" "Running zero-downtime incremental pre-upgrade sync to attached USB NVMe backup drive..." "$log_file"
            local usb_sync_rc=0
            OSCAR_USB_LOCK_WAIT_SECONDS="${OSCAR_USB_LOCK_WAIT_SECONDS:-300}" \
                bash "$script_dir/oscar-usb-backup.sh" sync >>"$log_file" 2>&1 </dev/null || usb_sync_rc=$?
            if ((usb_sync_rc != 0)); then
                resume_continual_backup_timer
                write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Pre-upgrade USB NVMe backup sync failed; aborting upgrade." "$log_file"
                rm -rf -- "$work_tmp"
                fail 'Pre-upgrade USB backup sync failed; deployment was left untouched.'
            fi
        elif [[ $(env_value OSCAR_BACKUP_MODE 'disabled') == single ]]; then
            write_bridge_status "RUNNING" "BACKING_UP" 22 "$target_ver" "$req_id" "$action_name" "Creating pre-upgrade encrypted backup snapshot..." "$log_file"
            if ! bash "$script_dir/oscar-setup.sh" backup >>"$log_file" 2>&1 </dev/null; then
                resume_continual_backup_timer
                write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Pre-upgrade backup failed; aborting before modifying containers." "$log_file"
                rm -rf -- "$work_tmp"
                fail 'Pre-upgrade backup failed; deployment was left untouched.'
            fi
        fi
    fi

    if [[ -z $zip_source ]]; then
        dl_url="${github_base}/releases/download/v${target_ver}/oscar-${target_ver}.zip"
        downloaded_zip="$work_tmp/oscar-${target_ver}.zip"
        write_bridge_status "RUNNING" "DOWNLOADING" 38 "$target_ver" "$req_id" "$action_name" "Downloading oscar-${target_ver}.zip from GitHub Releases..." "$log_file"
        if ! curl "${proto_args[@]}" -fL --retry 2 --connect-timeout 15 -A "OSCAR-SystemUpdater/4.0" -o "$downloaded_zip" "$dl_url" >>"$log_file" 2>&1 </dev/null; then
            resume_continual_backup_timer
            write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Failed downloading oscar-${target_ver}.zip from GitHub Releases." "$log_file"
            rm -rf -- "$work_tmp"
            fail "Download failed for $dl_url"
        fi
        zip_source=$downloaded_zip
    fi

    write_bridge_status "RUNNING" "VERIFYING_SHA256" 52 "$target_ver" "$req_id" "$action_name" "Verifying SHA-256 cryptographic digest of release archive..." "$log_file"
    local actual_sha
    actual_sha=$(sha256sum "$zip_source" | awk '{print tolower($1)}')
    if ! is_valid_sha256_hex "$expected_sha" || [[ ${expected_sha,,} != "$actual_sha" ]]; then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "SHA-256 verification failed (expected ${expected_sha:-<missing>}, got ${actual_sha})." "$log_file"
        rm -rf -- "$work_tmp"
        fail "SHA-256 verification failed on $zip_source (expected ${expected_sha:-<missing>}, computed $actual_sha)."
    fi

    if ! verify_release_signature "$zip_source" "$work_tmp" "$dl_url" "$log_file" "$allow_unsigned"; then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Cryptographic release signature verification failed for oscar-${target_ver:-bundle}.zip." "$log_file"
        rm -rf -- "$work_tmp"
        fail "Cryptographic release signature verification failed for $zip_source."
    fi

    # Inspect embedded .env.example version AFTER digest + signature verification and enforce version match & monotonicity.
    local embedded_ver=""
    if ! embedded_ver=$(inspect_zip_version_safe "$zip_source" 2>>"$log_file"); then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Rejected unsafe or malformed release zip archive." "$log_file"
        rm -rf -- "$work_tmp"
        fail "Rejected unsafe or malformed release archive: $zip_source"
    fi
    if [[ -z $target_ver ]]; then
        target_ver=$embedded_ver
    elif [[ -n $embedded_ver && $embedded_ver != "$target_ver" ]]; then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Release archive version mismatch (expected ${target_ver}, archive contains ${embedded_ver})." "$log_file"
        rm -rf -- "$work_tmp"
        fail "Release archive version mismatch: requested ${target_ver}, archive contains ${embedded_ver}."
    fi
    if ! is_semver_40 "$target_ver"; then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "In-place system update requires OSCAR 4.0.0 or newer (received ${target_ver})." "$log_file"
        rm -rf -- "$work_tmp"
        fail "In-place system update requires OSCAR 4.0.0 or newer (received $target_ver)."
    fi
    if [[ $allow_downgrade != true ]] && is_semver_40 "$cur_ver" && semver_gt "$cur_ver" "$target_ver"; then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Refusing downgrade from installed OSCAR ${cur_ver} to ${target_ver}." "$log_file"
        rm -rf -- "$work_tmp"
        fail "Refusing downgrade from installed OSCAR ${cur_ver} to ${target_ver} (pass CLI --allow-downgrade to override)."
    fi

    write_bridge_status "RUNNING" "EXTRACTING" 64 "$target_ver" "$req_id" "$action_name" "Extracting verified release into clean sibling directory..." "$log_file"
    local extract_stage="$work_tmp/expanded"
    mkdir -p "$extract_stage"
    if ! validate_and_extract_release_zip "$zip_source" "$extract_stage" "$log_file"; then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Rejected or failed extracting release zip archive (pre-extraction path/symlink check)." "$log_file"
        rm -rf -- "$work_tmp"
        fail 'Failed pre-extraction validation or extraction of release archive.'
    fi
    if find "$extract_stage" -type l -print -quit | grep -q .; then
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Rejected release archive containing symbolic links." "$log_file"
        rm -rf -- "$work_tmp"
        fail 'Rejected release archive containing symbolic links.'
    fi

    local extracted_root
    extracted_root=$(find "$extract_stage" -mindepth 1 -maxdepth 1 -type d | head -n 1)
    [[ -n $extracted_root && -f "$extracted_root/oscar-setup.sh" && -f "$extracted_root/compose.yaml" ]] || {
        resume_continual_backup_timer
        write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action_name" "Extracted archive is missing oscar-setup.sh or compose.yaml." "$log_file"
        rm -rf -- "$work_tmp"
        fail 'Extracted archive is not a valid OSCAR release directory.'
    }

    local target_dir prev_existing_backup=""
    target_dir=$(resolve_sibling_target_dir "$target_ver")
    if [[ -e $target_dir ]]; then
        prev_existing_backup="${target_dir}.prev-$$"
        mv -f -- "$target_dir" "$prev_existing_backup"
    fi
    install -d -m 0755 "$(dirname "$target_dir")"
    mv -f -- "$extracted_root" "$target_dir"
    rm -f -- "$downloaded_zip" 2>/dev/null || true

    copy_deployment_state_into_target "$script_dir" "$target_dir"
    chmod +x "$target_dir"/*.sh 2>/dev/null || true

    write_bridge_status "RUNNING" "UPGRADING_CONTAINERS" 78 "$target_ver" "$req_id" "$action_name" "Building/loading OSCAR ${target_ver} images and upgrading containers (persistent volumes retained)..." "$log_file"

    local upgrade_ok=false
    if [[ ${OSCAR_UPDATE_DRY_RUN_UPGRADE:-0} == 1 ]]; then
        OSCAR_UPDATE_MANAGED=1 bash "$target_dir/oscar-setup.sh" simulated-upgrade >>"$log_file" 2>&1 </dev/null && upgrade_ok=true || upgrade_ok=false
    else
        if OSCAR_UPDATE_MANAGED=1 bash "$target_dir/oscar-setup.sh" upgrade >>"$log_file" 2>&1 </dev/null; then
            write_bridge_status "RUNNING" "WAITING_HEALTHY" 92 "$target_ver" "$req_id" "$action_name" "Verifying HTTPS gateway readiness on OSCAR ${target_ver}..." "$log_file"
            if verify_local_https_ready "$target_dir"; then
                upgrade_ok=true
            else
                printf 'HTTPS /healthz readiness check timed out on %s\n' "$target_dir" >>"$log_file"
                upgrade_ok=false
            fi
        fi
    fi

    if $upgrade_ok; then
        [[ -z $prev_existing_backup ]] || rm -rf -- "$prev_existing_backup"
        resume_continual_backup_timer
        # Self-maintaining appliance lifecycle: retain active + OSCAR_KEEP_PRIOR_RELEASES
        # rollback release(s) and prune older OSCAR releases/images/dangling layers/orphan USB stage volumes.
        prune_superseded_releases_and_artifacts "$target_dir" "$script_dir" "$target_ver" "$log_file" || true
        # Delegate final status write to the newly activated target_dir script so releaseDir & currentVersion reflect target_ver!
        if [[ -f "$target_dir/oscar-update.sh" ]]; then
            bash "$target_dir/oscar-update.sh" write-completed-status "$target_ver" "$req_id" "$action_name" "$log_file" </dev/null || true
        else
            write_bridge_status "COMPLETED" "COMPLETED" 100 "$target_ver" "$req_id" "$action_name" "Successfully upgraded OSCAR to ${target_ver}." "$log_file"
        fi
        printf 'OSCAR successfully upgraded to %s in %s\n' "$target_ver" "$target_dir"
        if [[ ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d $systemd_runtime_dir ]]; then
            if systemctl --no-ask-password is-active --quiet oscar-academy-agent.service 2>/dev/null || \
               systemctl --no-ask-password is-enabled --quiet oscar-academy-agent.service 2>/dev/null; then
                printf 'Note: Multi-Tenant OSCAR Academy is installed on this host. When no trainee sessions are active, refresh Academy onto %s:\n  sudo bash "%s/oscar.sh" academy drain && sudo bash "%s/oscar.sh" academy stop && sudo bash "%s/oscar.sh" academy install-agent && sudo bash "%s/oscar.sh" academy start && sudo bash "%s/oscar.sh" academy resume\n' \
                    "$target_ver" "$target_dir" "$target_dir" "$target_dir" "$target_dir" "$target_dir"
            fi
        fi
        rm -rf -- "$work_tmp"
        trap - EXIT HUP INT TERM
        return 0
    fi

    # Fail-safe rollback to the untouched previous release directory!
    write_bridge_status "RUNNING" "ROLLING_BACK" 88 "$target_ver" "$req_id" "$action_name" "Upgrade failed; automatically rolling back to previous OSCAR $(oscar_version) release..." "$log_file"
    if [[ ${OSCAR_UPDATE_DRY_RUN_UPGRADE:-0} == 1 ]]; then
        OSCAR_UPDATE_MANAGED=1 bash "$script_dir/oscar-setup.sh" simulated-rollback >>"$log_file" 2>&1 </dev/null || true
    else
        OSCAR_UPDATE_MANAGED=1 bash "$script_dir/oscar-setup.sh" upgrade >>"$log_file" 2>&1 </dev/null || bash "$script_dir/oscar-setup.sh" start >>"$log_file" 2>&1 </dev/null || true
    fi
    rm -rf -- "$target_dir" 2>/dev/null || true
    if [[ -n $prev_existing_backup && -d $prev_existing_backup ]]; then
        mv -f -- "$prev_existing_backup" "$target_dir" 2>/dev/null || true
    fi
    resume_continual_backup_timer
    write_bridge_status "ROLLED_BACK" "ROLLED_BACK" 0 "$target_ver" "$req_id" "$action_name" "Upgrade to ${target_ver} failed; automatically restored previous OSCAR $(oscar_version) deployment." "$log_file"
    rm -rf -- "$work_tmp"
    fail "Upgrade to ${target_ver} failed; rolled back to $(oscar_version)."
}

do_apply_cli() {
    local target_ver="" from_zip="" use_staged=false expected_sha="" backup_first=false channel="" wait_for_backup_seconds=1800 allow_unsigned=false allow_downgrade=false
    while (($#)); do
        case "$1" in
            --version) shift; target_ver=${1:-} ;;
            --channel) shift; channel=$(validate_channel_arg "${1:-}") ;;
            --from-zip) shift; from_zip=${1:-} ;;
            --staged) use_staged=true ;;
            --sha256) shift; expected_sha=${1:-} ;;
            --backup-first) backup_first=true ;;
            --wait-for-backup-seconds) shift; wait_for_backup_seconds=$(validate_wait_for_backup_seconds "${1:-}") ;;
            --allow-unsigned) allow_unsigned=true ;;
            --allow-downgrade) allow_downgrade=true ;;
            --yes|-y) ;;
            *) fail "Unknown apply option: $1" ;;
        esac
        shift
    done
    local staged_copy_tmp="" action_label="cli-upgrade"
    if $use_staged && [[ -z $from_zip ]]; then
        local ctrl_dir safe_leaf
        ctrl_dir=$(resolve_control_dir || fail 'OSCAR state volume not found for --staged.')
        safe_leaf=$(python3 - "$ctrl_dir/staged" <<'PY' 2>/dev/null || true
import os, re, stat, sys
p = os.path.normpath(os.path.abspath(sys.argv[1]))
if os.path.islink(p) or not os.path.isdir(p):
    raise SystemExit(1)
dfd = os.open(p, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
best = None
try:
    for name in os.listdir(dfd):
        if not re.match(r"^oscar-[0-9A-Za-z._-]+\.zip$", name) or ".." in name:
            continue
        st = os.lstat(name, dir_fd=dfd)
        if not stat.S_ISREG(st.st_mode):
            continue
        if best is None or st.st_mtime > best[0]:
            best = (st.st_mtime, name)
finally:
    os.close(dfd)
if best:
    print(best[1])
PY
)
        [[ -n $safe_leaf ]] || fail 'No valid staged release .zip found in update-control/staged/.'
        staged_copy_tmp=$(mktemp -d "${TMPDIR:-/tmp}/oscar-staged-cli.XXXXXX")
        chmod 0700 "$staged_copy_tmp"
        from_zip="$staged_copy_tmp/$safe_leaf"
        bridge_python_helper copy-out-staged "$ctrl_dir/staged" "$safe_leaf" "$from_zip" || {
            rm -rf -- "$staged_copy_tmp"
            fail "Failed copying staged bundle safely: $safe_leaf"
        }
        bridge_python_helper copy-out-staged "$ctrl_dir/staged" "${safe_leaf}.sig" "${from_zip}.sig" 2>/dev/null || true
        bridge_python_helper copy-out-staged "$ctrl_dir/staged" "${safe_leaf}.minisig" "${from_zip}.minisig" 2>/dev/null || true
        if [[ -z $expected_sha ]]; then
            local sha_txt
            sha_txt=$(bridge_python_helper read-file "$ctrl_dir/staged" "${safe_leaf}.sha256" 2>/dev/null || true)
            expected_sha=$(printf '%s' "$sha_txt" | grep -Eo '\b[0-9a-fA-F]{64}\b' | head -n 1 | tr 'A-F' 'a-f' || true)
        fi
        action_label="cli-staged-upgrade"
    fi
    local rc=0
    perform_upgrade "$target_ver" "$from_zip" "$expected_sha" "$backup_first" "cli-$(date +%s)" "$action_label" "$channel" "$wait_for_backup_seconds" "$allow_unsigned" "$allow_downgrade" || rc=$?
    [[ -z $staged_copy_tmp ]] || rm -rf -- "$staged_copy_tmp"
    return "$rc"
}

do_channel() {
    local target_ch=${1:-}
    if [[ -z $target_ch ]]; then
        printf '%s\n' "$(get_persisted_channel)"
        return 0
    fi
    require_root
    local saved
    saved=$(set_persisted_channel "$target_ch")
    printf 'OSCAR release channel set to: %s\n' "$saved"
}

do_status() {
    local json_mode=false
    [[ ${1:-} == --json ]] && json_mode=true
    local ctrl_dir
    ctrl_dir=$(resolve_control_dir || true)
    if $json_mode && [[ -n $ctrl_dir ]]; then
        local status_raw
        status_raw=$(bridge_python_helper read-file "$ctrl_dir" status.json 2>/dev/null || true)
        if [[ -n $status_raw ]]; then
            printf '%s\n' "$status_raw"
            return 0
        fi
    fi
    local cur_ver bridge="DISABLED" ch
    cur_ver=$(oscar_version)
    ch=$(get_persisted_channel)
    is_bridge_enabled && bridge="ACTIVE"
    if $json_mode; then
        printf '{"currentVersion":"%s","releaseChannel":"%s","agentActive":%s,"releaseDir":"%s","availableDiskGib":%s}\n' \
            "$(json_escape "$cur_ver")" "$(json_escape "$ch")" "$([[ $bridge == ACTIVE ]] && echo true || echo false)" "$(json_escape "$script_dir")" "$(available_disk_gib "$script_dir")"
        return 0
    fi
    printf 'OSCAR System Update Status\n'
    printf '  Installed Version: %s\n' "$cur_ver"
    printf '  Release Channel:   %s\n' "$ch"
    printf '  Release Directory: %s\n' "$script_dir"
    printf '  GUI Update Agent:  %s\n' "$bridge"
    printf '  Free Disk Space:   %s GiB\n' "$(available_disk_gib "$script_dir")"
}

enable_ui_bridge() {
    require_root
    command -v systemctl >/dev/null 2>&1 || fail 'systemd is required for enable-ui-bridge.'
    rm -f -- /etc/oscar-update-bridge.disabled
    local ctrl_dir
    ctrl_dir=$(resolve_control_dir || true)
    if [[ -n $ctrl_dir ]]; then
        bridge_python_helper ensure-dir "$ctrl_dir" "$ctrl_dir/staged"
    fi
    cat >"$systemd_dir/oscar-update-agent.service" <<EOF
[Unit]
Description=OSCAR Zero-Login System Update Host Agent
After=docker.service

[Service]
Type=oneshot
TimeoutStartSec=7200
ExecStart=/bin/bash "$script_dir/oscar-update.sh" poll-bridge
EOF
    if [[ -n $ctrl_dir ]]; then
        cat >"$systemd_dir/oscar-update-agent.path" <<EOF
[Unit]
Description=Watch OSCAR System Update GUI Queue

[Path]
PathExists=$ctrl_dir/request.json
PathChanged=$ctrl_dir/request.json
Unit=oscar-update-agent.service

[Install]
WantedBy=multi-user.target
EOF
    fi
    cat >"$systemd_dir/oscar-update-agent.timer" <<EOF
[Unit]
Description=Refresh OSCAR System Update Host Status

[Timer]
OnBootSec=20s
OnUnitActiveSec=60s
AccuracySec=3s

[Install]
WantedBy=timers.target
EOF
    # Reload unit files and ensure .path + .timer are active WITHOUT restarting
    # oscar-update-agent.service (which may be the parent process during a GUI upgrade!).
    systemctl daemon-reload
    if [[ -n $ctrl_dir ]]; then
        systemctl enable --now oscar-update-agent.path >/dev/null 2>&1 || true
    fi
    systemctl enable --now oscar-update-agent.timer >/dev/null 2>&1 || true
    local lock_dir
    lock_dir=$(update_lock_dir)
    if [[ ! -f "$lock_dir/.active-update.lock" ]]; then
        write_bridge_status "IDLE" "IDLE" 0 "" "" "enable-ui-bridge" "GUI System Update agent active."
    fi
}

install_agent() {
    require_root
    local gui_pref
    gui_pref=$(env_value OSCAR_GUI_UPDATE 'enabled')
    if [[ -f /etc/oscar-update-bridge.disabled || ${gui_pref,,} == "disabled" || ${gui_pref,,} == "false" || ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} == "1" ]]; then
        write_bridge_status "IDLE" "IDLE" 0 || true
        return 0
    fi
    if [[ -d $systemd_runtime_dir ]] && command -v systemctl >/dev/null 2>&1; then
        enable_ui_bridge >/dev/null 2>&1 || true
    else
        write_bridge_status "IDLE" "IDLE" 0 || true
    fi
}

disable_ui_bridge() {
    require_root
    touch /etc/oscar-update-bridge.disabled 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now oscar-update-agent.path oscar-update-agent.timer >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-update-agent.path" "$systemd_dir/oscar-update-agent.timer" "$systemd_dir/oscar-update-agent.service"
        systemctl daemon-reload || true
    fi
    write_bridge_status "IDLE" "IDLE" 0 "" "" "disable-ui-bridge" "GUI System Update bridge disabled."
    printf 'Disabled OSCAR GUI System Update host bridge.\n'
}

poll_bridge() {
    local ctrl_dir rc=0
    ctrl_dir=$(resolve_control_dir) || rc=$?
    if ((rc == 2)); then
        return 1
    fi
    [[ -n $ctrl_dir ]] || return 0
    local lock_dir lock_file
    lock_dir=$(update_lock_dir)
    if [[ ${EUID:-$(id -u)} -eq 0 && $lock_dir == /run/oscar/* ]]; then
        install -d -m 0700 /run/oscar
    fi
    install -d -m 0700 "$lock_dir"
    lock_file="$lock_dir/.active-update.lock"

    local raw="" pop_rc=0
    raw=$(bridge_python_helper pop-request "$ctrl_dir" request.json 2>/dev/null) || pop_rc=$?
    if ((pop_rc == 2)); then
        if [[ -f $lock_file ]]; then
            local lock_age=$(( $(date +%s) - $(stat -c %Y "$lock_file" 2>/dev/null || echo 0) ))
            if (( lock_age >= 0 && lock_age < 7200 )); then
                return 0
            fi
            rm -f -- "$lock_file"
        fi
        # Preserve terminal COMPLETED / ROLLED_BACK / FAILED summary until next request, only refreshing currentVersion & agentActive if status.json is missing
        if ! bridge_python_helper exists-regular "$ctrl_dir" status.json 2>/dev/null; then
            write_bridge_status "IDLE" "IDLE" 0
        fi
        return 0
    elif ((pop_rc != 0)); then
        write_bridge_status "FAILED" "FAILED" 0 "" "" "poll-bridge" "Rejected unsafe or symlinked update request."
        return 0
    fi

    : >"$lock_file"
    chmod 0600 "$lock_file"

    local req_id="" action="" target_ver="" expected_sha="" bundle_name="" backup_str="false" backup_first=false wait_sec_str="1800"
    local parsed_fields
    if ! parsed_fields=$(printf '%s' "$raw" | python3 -c '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, dict):
    raise SystemExit(1)
def s(k):
    v = data.get(k, "")
    return str(v).replace("\n", "").replace("\r", "") if isinstance(v, (str, int, float)) else ""
b = "true" if data.get("createBackupFirst") is True else "false"
raw_w = data.get("waitForBackupSeconds", 1800)
try:
    w_int = int(raw_w)
    if w_int < 0 or w_int > 3600:
        w_int = 1800
except Exception:
    w_int = 1800
print(s("requestId"))
print(s("action"))
print(s("targetVersion"))
print(s("expectedSha256"))
print(s("bundleFileName"))
print(b)
print(str(w_int))
'); then
        rm -f -- "$lock_file"
        write_bridge_status "FAILED" "FAILED" 0 "" "" "poll-bridge" "Rejected malformed JSON update request."
        return 0
    fi
    {
        IFS= read -r req_id
        IFS= read -r action
        IFS= read -r target_ver
        IFS= read -r expected_sha
        IFS= read -r bundle_name
        IFS= read -r backup_str
        IFS= read -r wait_sec_str
    } <<<"$parsed_fields"
    [[ $backup_str == "true" ]] && backup_first=true
    [[ $wait_sec_str =~ ^[0-9]+$ ]] || wait_sec_str=1800

    case "$action" in
        upgrade-github)
            ( perform_upgrade "$target_ver" "" "$expected_sha" "$backup_first" "$req_id" "$action" "" "$wait_sec_str" ) || true
            ;;
        upgrade-staged)
            if [[ ! $bundle_name =~ ^oscar-[0-9A-Za-z._-]+\.zip$ || $bundle_name == *..* ]]; then
                write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action" "Rejected invalid staged bundle filename."
            elif ! is_valid_sha256_hex "$expected_sha"; then
                write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action" "Staged update rejected: a valid 64-character SHA-256 expectedSha256 is required."
            else
                local staged_stage staged_zip
                staged_stage=$(mktemp -d "${TMPDIR:-/tmp}/oscar-staged-bridge.XXXXXX")
                chmod 0700 "$staged_stage"
                staged_zip="$staged_stage/$bundle_name"
                if bridge_python_helper copy-out-staged "$ctrl_dir/staged" "$bundle_name" "$staged_zip" 2>/dev/null; then
                    bridge_python_helper copy-out-staged "$ctrl_dir/staged" "${bundle_name}.sig" "${staged_zip}.sig" 2>/dev/null || true
                    bridge_python_helper copy-out-staged "$ctrl_dir/staged" "${bundle_name}.minisig" "${staged_zip}.minisig" 2>/dev/null || true
                    ( perform_upgrade "$target_ver" "$staged_zip" "$expected_sha" "$backup_first" "$req_id" "$action" "" "$wait_sec_str" ) || true
                else
                    write_bridge_status "FAILED" "FAILED" 0 "$target_ver" "$req_id" "$action" "Staged bundle not found or rejected (symlink/non-regular): $bundle_name"
                fi
                rm -rf -- "$staged_stage"
            fi
            ;;
        *)
            write_bridge_status "IDLE" "IDLE" 0 "" "$req_id" "$action" "Refreshed system update status."
            ;;
    esac
    rm -f -- "$lock_file"
}

usage() {
    cat <<'EOF'
Usage:
  bash oscar.sh update check [--channel stable|dev] [--json]
  sudo bash oscar.sh update apply [--channel stable|dev] [--version X.Y.Z] [--from-zip FILE | --staged] [--sha256 HEX] [--backup-first] [--wait-for-backup-seconds 0..3600] [--allow-unsigned] [--allow-downgrade]
  sudo bash oscar.sh update channel [stable|dev]
  bash oscar.sh update status [--json]
  sudo bash oscar.sh update enable-ui-bridge | disable-ui-bridge
EOF
}

subcmd=${1:-help}
if (($#)); then shift; fi

case "$subcmd" in
    check)
        do_check "$@"
        ;;
    apply|upgrade)
        do_apply_cli "$@"
        ;;
    channel)
        do_channel "$@"
        ;;
    status)
        do_status "$@"
        ;;
    enable-ui-bridge)
        enable_ui_bridge
        printf 'Enabled zero-login GUI System Update bridge.\n'
        ;;
    install-agent)
        install_agent
        ;;
    disable-ui-bridge)
        disable_ui_bridge
        ;;
    poll-bridge|run-once)
        require_root
        poll_bridge
        ;;
    write-completed-status)
        write_bridge_status "COMPLETED" "COMPLETED" 100 "${1:-}" "${2:-}" "${3:-upgrade}" "Successfully upgraded OSCAR to ${1:-$(oscar_version)}." "${4:-}"
        ;;
    prune-after-upgrade)
        require_root
        prune_superseded_releases_and_artifacts "$script_dir" "${1:-}" "$(oscar_version)" "/dev/null" || true
        ;;
    help|--help|-h)
        usage
        ;;
    *)
        usage >&2
        fail "Unknown update subcommand: $subcmd"
        ;;
esac
