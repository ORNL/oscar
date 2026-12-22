#!/usr/bin/env bash
# OSCAR Signed System Updater OS Bridge Installer & oscar-ctl Shim (Linux)
#
# Manages the host-level systemd units (oscar-update-agent.service/.path/.timer)
# and delegates runtime update discovery, Ed25519 signature verification, staging,
# apply/rollback, bridge polling, and post-upgrade pruning to `oscar-ctl update`.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi

systemd_dir="${OSCAR_UPDATE_SYSTEMD_DIR:-/etc/systemd/system}"
systemd_runtime_dir="${OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR:-/run/systemd/system}"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
    if [[ ${OSCAR_UPDATE_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        fail 'Run this command with sudo (root privileges required).'
    fi
}

resolve_ctl_bin() {
    if declare -F oscar_require_ctl_bin >/dev/null 2>&1; then
        oscar_require_ctl_bin "$script_dir"
        return $?
    fi
    if [[ -n ${OSCAR_CTL_BIN:-} ]]; then
        if [[ -x $OSCAR_CTL_BIN && ! -L $OSCAR_CTL_BIN ]]; then
            printf '%s' "$OSCAR_CTL_BIN"
            return 0
        fi
        fail "OSCAR_CTL_BIN is not an executable regular file: $OSCAR_CTL_BIN"
    fi
    local os_tag='' arch_tag='' cand=''
    case "$(uname -s)" in
        Linux) os_tag="linux" ;;
        Darwin) os_tag="darwin" ;;
        *) fail "Unsupported OS for oscar-ctl: $(uname -s)" ;;
    esac
    case "$(uname -m)" in
        x86_64|amd64) arch_tag="amd64" ;;
        arm64|aarch64) arch_tag="arm64" ;;
        *) fail "Unsupported architecture for oscar-ctl: $(uname -m)" ;;
    esac
    for cand in \
        "$script_dir/bin/oscar-ctl-${os_tag}-${arch_tag}" \
        "$script_dir/../../build/oscar-ctl/bin/oscar-ctl-${os_tag}-${arch_tag}"; do
        if [[ -x $cand && ! -L $cand ]]; then
            printf '%s' "$cand"
            return 0
        fi
    done
    fail "oscar-ctl binary not found under $script_dir/bin/ or repo build output."
}

env_value() {
    local key=$1 default_val=${2:-} val=''
    if [[ -f "$script_dir/.env" && ! -L "$script_dir/.env" ]]; then
        val=$(awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$script_dir/.env" 2>/dev/null | tr -d '\r' || true)
    fi
    printf '%s' "${val:-$default_val}"
}

resolve_local_control_dir() {
    if [[ -n ${OSCAR_UPDATE_CONTROL_DIR:-} ]]; then
        [[ ! -L $OSCAR_UPDATE_CONTROL_DIR ]] || return 1
        printf '%s' "$OSCAR_UPDATE_CONTROL_DIR"
        return 0
    fi
    local ipc_root
    ipc_root=$(env_value OSCAR_HOST_IPC_DIR "$script_dir/host-ipc")
    [[ $ipc_root == /* ]] || ipc_root="$script_dir/$ipc_root"
    if [[ -d $ipc_root && ! -L $ipc_root ]]; then
        local ctrl="$ipc_root/update-control"
        [[ ! -L $ctrl ]] || return 1
        printf '%s' "$ctrl"
        return 0
    fi
    return 1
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

enable_ui_bridge() {
    local auto_install=false
    if [[ ${1:-} == --auto-install ]]; then
        auto_install=true
    fi
    require_root
    command -v systemctl >/dev/null 2>&1 || fail 'systemd is required for enable-ui-bridge.'
    rm -f -- /etc/oscar-update-bridge.disabled

    local ctrl_dir=''
    ctrl_dir=$(resolve_local_control_dir 2>/dev/null || true)
    if [[ -n $ctrl_dir ]]; then
        mkdir -p "$ctrl_dir/staged"
        chmod 0700 "$ctrl_dir" "$ctrl_dir/staged"
        if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
            chown 10001:10001 "$ctrl_dir" "$ctrl_dir/staged" 2>/dev/null || true
        fi
    fi

    mkdir -p "$systemd_dir"
    local svc="$systemd_dir/oscar-update-agent.service"
    local pth="$systemd_dir/oscar-update-agent.path"
    local tmr="$systemd_dir/oscar-update-agent.timer"
    [[ ! -L $svc ]] || fail "Refusing to overwrite symlinked systemd unit: $svc"
    [[ ! -L $pth ]] || fail "Refusing to overwrite symlinked systemd path unit: $pth"
    [[ ! -L $tmr ]] || fail "Refusing to overwrite symlinked systemd timer: $tmr"

    cat >"$svc" <<EOF
[Unit]
Description=OSCAR Zero-Login System Update Host Agent
After=docker.service

[Service]
Type=oneshot
TimeoutStartSec=7200
ExecStart=/bin/bash "$script_dir/oscar-update.sh" poll-bridge
EOF
    chmod 0644 "$svc"

    if [[ -n $ctrl_dir ]]; then
        cat >"$pth" <<EOF
[Unit]
Description=Watch OSCAR System Update GUI Queue

[Path]
PathExists=$ctrl_dir/request.json
PathChanged=$ctrl_dir/request.json
Unit=oscar-update-agent.service

[Install]
WantedBy=multi-user.target
EOF
        chmod 0644 "$pth"
    fi

    cat >"$tmr" <<'EOF'
[Unit]
Description=Refresh OSCAR System Update Host Status

[Timer]
OnBootSec=20s
OnUnitActiveSec=60s
AccuracySec=3s

[Install]
WantedBy=timers.target
EOF
    chmod 0644 "$tmr"

    # Reload unit files and ensure .path + .timer are active WITHOUT restarting
    # oscar-update-agent.service (which may be the parent process during a GUI upgrade!).
    systemctl daemon-reload
    if [[ -n $ctrl_dir ]]; then
        systemctl enable --now oscar-update-agent.path >/dev/null 2>&1 || true
    fi
    systemctl enable --now oscar-update-agent.timer >/dev/null 2>&1 || true

    local lock_dir ctl_bin
    lock_dir=$(update_lock_dir)
    if [[ ! -f "$lock_dir/.active-update.lock" ]]; then
        ctl_bin=$(resolve_ctl_bin)
        local status_args=(update write-idle-status --dir "$script_dir" --action enable-ui-bridge --message 'GUI System Update agent active.')
        if [[ $auto_install == true ]]; then
            status_args+=(--preserve-terminal)
        fi
        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" "${status_args[@]}" >/dev/null 2>&1 || true
    fi
}

install_agent() {
    require_root
    local gui_pref ctl_bin
    gui_pref=$(env_value OSCAR_GUI_UPDATE 'enabled')
    if [[ -f /etc/oscar-update-bridge.disabled || ${gui_pref,,} == "disabled" || ${gui_pref,,} == "false" || ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} == "1" ]]; then
        ctl_bin=$(resolve_ctl_bin)
        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" update write-idle-status --dir "$script_dir" --preserve-terminal >/dev/null 2>&1 || true
        return 0
    fi
    if [[ -d $systemd_runtime_dir ]] && command -v systemctl >/dev/null 2>&1; then
        enable_ui_bridge --auto-install >/dev/null 2>&1 || true
    else
        ctl_bin=$(resolve_ctl_bin)
        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" update write-idle-status --dir "$script_dir" --preserve-terminal >/dev/null 2>&1 || true
    fi
}

disable_ui_bridge() {
    require_root
    touch /etc/oscar-update-bridge.disabled 2>/dev/null || true
    if [[ ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} != "1" ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now oscar-update-agent.path oscar-update-agent.timer >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-update-agent.path" "$systemd_dir/oscar-update-agent.timer" "$systemd_dir/oscar-update-agent.service"
        systemctl daemon-reload || true
    else
        rm -f -- "$systemd_dir/oscar-update-agent.path" "$systemd_dir/oscar-update-agent.timer" "$systemd_dir/oscar-update-agent.service" 2>/dev/null || true
    fi
    local ctl_bin
    ctl_bin=$(resolve_ctl_bin)
    OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" update write-idle-status --dir "$script_dir" --action disable-ui-bridge --message 'GUI System Update bridge disabled.' >/dev/null 2>&1 || true
    printf 'Disabled OSCAR GUI System Update host bridge.\n'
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
    check|apply|upgrade|channel|status|poll-bridge|run-once|write-completed-status|write-idle-status|prune-after-upgrade)
        ctl_bin=$(resolve_ctl_bin)
        OSCAR_RELEASE_DIR="$script_dir" exec "$ctl_bin" update "$subcmd" --dir "$script_dir" "$@"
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
    help|--help|-h)
        usage
        ;;
    *)
        usage >&2
        fail "Unknown update subcommand: $subcmd"
        ;;
esac
