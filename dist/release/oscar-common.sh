#!/usr/bin/env bash
# OSCAR Shared Linux Maintenance & Continual-Backup Timer Guard Helper
#
# Sourced by oscar-setup.sh, oscar-update.sh, oscar-os-patch.sh,
# oscar-usb-backup.sh, and oscar-host-health.sh.
#
# Persists a PID-owned maintenance pause marker under root-owned 0700
# /run/oscar/continual-backup-paused-by-maintenance (tmpfs, cleared on reboot)
# whenever OSCAR pauses oscar-continual-backup.timer during an upgrade, system
# update, or OS patch. If a maintenance process exits abnormally (SIGKILL, OOM,
# dropped terminal) before its EXIT trap can resume the timer,
# oscar-usb-backup-status.service (every 15s) detects the dead owner PID and
# automatically restarts oscar-continual-backup.timer while still respecting
# intentional `usb-backup mode occasional|disabled` or `systemctl disable`.

if [[ ${OSCAR_COMMON_SH_LOADED:-0} == 1 ]]; then
    return 0 2>/dev/null || exit 0
fi
OSCAR_COMMON_SH_LOADED=1

# Script-global state safe inside EXIT traps under `set -u`.
_oscar_maint_paused_cb_timer=0
_oscar_maint_pause_owner_pid=''

oscar_maintenance_pause_marker_path() {
    printf '%s' "${OSCAR_MAINTENANCE_PAUSE_MARKER:-/run/oscar/continual-backup-paused-by-maintenance}"
}

oscar_maintenance_proc_starttime() {
    local pid=${1:-}
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    [[ -r "/proc/$pid/stat" ]] || return 1
    local raw after_comm
    raw=$(cat "/proc/$pid/stat" 2>/dev/null || true)
    [[ -n $raw && $raw == *') '* ]] || return 1
    # Field 2 (comm) may contain spaces or ')'; strip through the LAST ') '.
    after_comm=${raw##*') '}
    # After field 2, field 3 is index 0 -> field 22 (starttime) is index 19 (1-based field 20).
    local -a fields=()
    IFS=' ' read -r -a fields <<<"$after_comm"
    local st=${fields[19]:-}
    [[ $st =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$st"
}

oscar_maintenance_pid_alive_for_marker() {
    local pid=${1:-} expected_st=${2:-}
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    if [[ -n $expected_st && -r "/proc/$pid/stat" ]]; then
        local actual_st=''
        actual_st=$(oscar_maintenance_proc_starttime "$pid" 2>/dev/null || true)
        if [[ -n $actual_st && $actual_st != "$expected_st" ]]; then
            return 1
        fi
    fi
    return 0
}

oscar_maintenance_marker_is_safe_file() {
    local marker=$1
    local parent
    parent=$(dirname "$marker")
    [[ ! -L $parent ]] || return 1
    [[ ! -L $marker ]] || return 1
    [[ -f $marker && -r $marker ]] || return 1
    local sz=''
    sz=$(stat -c '%s' "$marker" 2>/dev/null || printf '999999')
    [[ $sz =~ ^[0-9]+$ && $sz -le 4096 ]] || return 1
    return 0
}

# Prints "pid|starttime|reason|paused_at" (non-whitespace delimiter) when marker exists.
oscar_maintenance_read_pause_marker() {
    local marker
    marker=$(oscar_maintenance_pause_marker_path)
    oscar_maintenance_marker_is_safe_file "$marker" || return 1
    local line='' k='' v='' m_pid='' m_st='' m_reason='' m_ts=''
    while IFS= read -r line; do
        line=${line%$'\r'}
        [[ $line == *=* ]] || continue
        k=${line%%=*}
        v=${line#*=}
        v=${v//|/\/}
        case "$k" in
            pid) m_pid=$v ;;
            starttime) m_st=$v ;;
            reason) m_reason=$v ;;
            paused_at) m_ts=$v ;;
        esac
    done <"$marker"
    [[ $m_pid =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s|%s|%s|%s\n' "$m_pid" "$m_st" "$m_reason" "$m_ts"
}

# Read-only check: returns 0 iff a valid maintenance pause marker exists AND its owner PID is live.
oscar_maintenance_timer_pause_is_active() {
    local parsed='' m_pid='' m_st='' m_reason='' m_ts=''
    parsed=$(oscar_maintenance_read_pause_marker 2>/dev/null) || return 1
    IFS='|' read -r m_pid m_st m_reason m_ts <<<"$parsed"
    oscar_maintenance_pid_alive_for_marker "$m_pid" "$m_st"
}

oscar_maintenance_write_pause_marker() {
    local reason=${1:-maintenance} owner_pid=${2:-$$}
    local marker parent tmp_file st='' now_utc=''
    marker=$(oscar_maintenance_pause_marker_path)
    parent=$(dirname "$marker")
    [[ ! -L $parent ]] || return 1
    [[ ! -L $marker ]] || return 1
    install -d -m 0700 "$parent" 2>/dev/null || return 1
    [[ -d $parent && ! -L $parent ]] || return 1
    st=$(oscar_maintenance_proc_starttime "$owner_pid" 2>/dev/null || true)
    now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    tmp_file=$(mktemp "$parent/.continual-backup-paused.tmp.XXXXXX" 2>/dev/null) || return 1
    chmod 0600 "$tmp_file" 2>/dev/null || true
    {
        printf 'pid=%s\n' "$owner_pid"
        printf 'starttime=%s\n' "$st"
        printf 'reason=%s\n' "${reason//[$'\r\n|']/ }"
        printf 'paused_at=%s\n' "$now_utc"
    } >"$tmp_file"
    mv -f -- "$tmp_file" "$marker" 2>/dev/null || {
        rm -f -- "$tmp_file" 2>/dev/null || true
        return 1
    }
    return 0
}

oscar_maintenance_clear_pause_marker() {
    local expected_pid=${1:-}
    local marker parsed='' m_pid='' m_st='' m_reason='' m_ts=''
    marker=$(oscar_maintenance_pause_marker_path)
    [[ -e $marker || -L $marker ]] || return 0
    [[ ! -L $marker ]] || return 1
    if [[ -n $expected_pid ]]; then
        if parsed=$(oscar_maintenance_read_pause_marker 2>/dev/null); then
            IFS='|' read -r m_pid m_st m_reason m_ts <<<"$parsed"
            if [[ $m_pid != "$expected_pid" ]] && oscar_maintenance_pid_alive_for_marker "$m_pid" "$m_st"; then
                return 0
            fi
        fi
    fi
    rm -f -- "$marker" 2>/dev/null || true
    return 0
}

oscar_maintenance_usb_backup_mode() {
    local cfg=${1:-${OSCAR_USB_BACKUP_CONFIG:-/etc/oscar/usb-backup.env}}
    if [[ -f $cfg && ! -L $cfg && -r $cfg ]]; then
        awk -F= '$1 == "USB_BACKUP_MODE" { print substr($0, index($0, "=") + 1); exit }' "$cfg" 2>/dev/null | tr -d '\r'
        return 0
    fi
    printf ''
}

# Pause oscar-continual-backup.timer cleanly for a managed maintenance window and
# record a PID-owned pause marker so crashes self-heal within 15s.
# Usage: oscar_maintenance_pause_backup_timer <reason> [owner_pid] [systemd_runtime_dir] [log_file]
oscar_maintenance_pause_backup_timer() {
    local reason=${1:-maintenance}
    local owner_pid=${2:-$$}
    local sd_runtime_dir=${3:-${OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR:-/run/systemd/system}}
    local log_file=${4:-}

    if [[ ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} == 1 || ${OSCAR_USB_BACKUP_SKIP_SYSTEMD:-0} == 1 ]]; then
        return 0
    fi
    command -v systemctl >/dev/null 2>&1 || return 0
    if [[ -n $sd_runtime_dir && ! -d $sd_runtime_dir ]]; then
        return 0
    fi

    local should_pause=0
    if systemctl --no-ask-password is-active --quiet oscar-continual-backup.timer 2>/dev/null; then
        should_pause=1
    elif ! oscar_maintenance_timer_pause_is_active && \
         systemctl --no-ask-password is-enabled --quiet oscar-continual-backup.timer 2>/dev/null; then
        # Adopt an enabled-but-already-stopped timer (e.g. from a prior crashed maintenance
        # run) so our EXIT trap cleanly restarts it once maintenance completes.
        local cfg_mode=''
        cfg_mode=$(oscar_maintenance_usb_backup_mode)
        if [[ -z $cfg_mode || $cfg_mode == continual ]]; then
            should_pause=1
        fi
    fi

    if ((should_pause == 1)); then
        if [[ -n $log_file ]]; then
            systemctl --no-ask-password stop oscar-continual-backup.timer >>"$log_file" 2>&1 </dev/null || true
        else
            systemctl --no-ask-password stop oscar-continual-backup.timer >/dev/null 2>&1 </dev/null || true
        fi
        oscar_maintenance_write_pause_marker "$reason" "$owner_pid" || true
        _oscar_maint_paused_cb_timer=1
        _oscar_maint_pause_owner_pid=$owner_pid
    fi
    return 0
}

# Resume oscar-continual-backup.timer and clear the PID-owned maintenance pause marker.
# Usage: oscar_maintenance_resume_backup_timer [owner_pid] [skip_start=false] [log_file]
oscar_maintenance_resume_backup_timer() {
    local owner_pid=${1:-${_oscar_maint_pause_owner_pid:-$$}}
    local skip_start=${2:-false}
    local log_file=${3:-}

    if (( ${_oscar_maint_paused_cb_timer:-0} == 1 )); then
        _oscar_maint_paused_cb_timer=0
        oscar_maintenance_clear_pause_marker "$owner_pid" || true
        if [[ $skip_start != true ]] && command -v systemctl >/dev/null 2>&1; then
            local cfg_mode=''
            cfg_mode=$(oscar_maintenance_usb_backup_mode)
            if [[ -z $cfg_mode || $cfg_mode == continual ]]; then
                if [[ -n $log_file ]]; then
                    systemctl --no-ask-password start oscar-continual-backup.timer >>"$log_file" 2>&1 </dev/null || true
                else
                    systemctl --no-ask-password start oscar-continual-backup.timer >/dev/null 2>&1 </dev/null || true
                fi
            fi
        fi
    fi
    return 0
}

# Called every 15s by oscar-usb-backup-status.service (`agent-tick --status-only`):
# if a maintenance pause marker exists whose owner PID is dead, clear the stale
# marker and automatically restart oscar-continual-backup.timer (when USB_BACKUP_MODE=continual
# and the timer is enabled, respecting intentional `mode occasional|disabled` or `systemctl disable`).
# Usage: oscar_maintenance_heal_stale_backup_timer [usb_config_file]
oscar_maintenance_heal_stale_backup_timer() {
    local cfg=${1:-${OSCAR_USB_BACKUP_CONFIG:-/etc/oscar/usb-backup.env}}
    local marker
    marker=$(oscar_maintenance_pause_marker_path)
    [[ -e $marker ]] || return 0
    oscar_maintenance_marker_is_safe_file "$marker" || return 0

    local parsed='' m_pid='' m_st='' m_reason='' m_ts=''
    if parsed=$(oscar_maintenance_read_pause_marker 2>/dev/null); then
        IFS='|' read -r m_pid m_st m_reason m_ts <<<"$parsed"
        if oscar_maintenance_pid_alive_for_marker "$m_pid" "$m_st"; then
            # Active maintenance process is still running; leave timer paused.
            return 0
        fi
    fi

    # Owner PID is dead (or marker was corrupt/truncated): clear stale marker.
    rm -f -- "$marker" 2>/dev/null || true

    if [[ ${OSCAR_USB_BACKUP_SKIP_SYSTEMD:-0} == 1 ]]; then
        return 0
    fi
    command -v systemctl >/dev/null 2>&1 || return 0

    local cfg_mode=''
    cfg_mode=$(oscar_maintenance_usb_backup_mode "$cfg")
    [[ $cfg_mode == continual ]] || return 0

    if systemctl --no-ask-password is-enabled --quiet oscar-continual-backup.timer 2>/dev/null; then
        if ! systemctl --no-ask-password is-active --quiet oscar-continual-backup.timer 2>/dev/null; then
            printf 'Self-healing oscar-continual-backup.timer after dead maintenance process (pid=%s, reason=%s).\n' \
                "${m_pid:-unknown}" "${m_reason:-unknown}" >&2
            systemctl --no-ask-password start oscar-continual-backup.timer >/dev/null 2>&1 </dev/null || true
        fi
    fi
    return 0
}

# Resolve the static oscar-ctl binary cleanly (rejecting symlinks):
#   1. OSCAR_CTL_BIN environment override
#   2. <base_dir>/bin/oscar-ctl-<os>-<arch> (packaged release)
#   3. <base_dir>/../../build/oscar-ctl/bin/oscar-ctl-<os>-<arch> (raw repo checkout)
oscar_find_ctl_bin() {
    local base_dir=${1:-${script_dir:-.}}
    if [[ -n ${OSCAR_CTL_BIN:-} ]]; then
        if [[ -x $OSCAR_CTL_BIN && ! -L $OSCAR_CTL_BIN ]]; then
            printf '%s' "$OSCAR_CTL_BIN"
            return 0
        fi
        return 1
    fi
    local os_tag='' arch_tag='' cand=''
    case "$(uname -s)" in
        Linux) os_tag="linux" ;;
        Darwin) os_tag="darwin" ;;
        *) return 1 ;;
    esac
    case "$(uname -m)" in
        x86_64|amd64) arch_tag="amd64" ;;
        arm64|aarch64) arch_tag="arm64" ;;
        *) return 1 ;;
    esac
    cand="$base_dir/bin/oscar-ctl-${os_tag}-${arch_tag}"
    if [[ -x $cand && ! -L $cand ]]; then
        printf '%s' "$cand"
        return 0
    fi
    cand="$base_dir/../../build/oscar-ctl/bin/oscar-ctl-${os_tag}-${arch_tag}"
    if [[ -x $cand && ! -L $cand ]]; then
        printf '%s' "$cand"
        return 0
    fi
    return 1
}

oscar_require_ctl_bin() {
    local base_dir=${1:-${script_dir:-.}}
    local ctl_bin=''
    if ctl_bin=$(oscar_find_ctl_bin "$base_dir"); then
        printf '%s' "$ctl_bin"
        return 0
    fi
    printf 'ERROR: oscar-ctl binary not found (checked OSCAR_CTL_BIN, %s/bin/, and %s/../../build/oscar-ctl/bin/). Run from a packaged OSCAR release bundle or build oscar-ctl first.\n' "$base_dir" "$base_dir" >&2
    return 1
}
