#!/usr/bin/env bash
# OSCAR Detached Host-Agent Admin Bridge OS Timer Installer & oscar-ctl Shim (Linux)
#
# Manages the host-level 5-second systemd timer/service
# (oscar-host-admin-agent.timer / .service) and delegates runtime request brokering,
# heartbeat publishing, and status inspection to the compiled Go `oscar-ctl host-admin` engine.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi

systemd_dir="${OSCAR_HOST_ADMIN_SYSTEMD_DIR:-/etc/systemd/system}"
skip_systemd="${OSCAR_HOST_ADMIN_SKIP_SYSTEMD:-0}"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
    if [[ ${OSCAR_HOST_ADMIN_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        fail 'Host-admin bridge operations require root privileges (use sudo).'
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

write_systemd_units() {
    mkdir -p "$systemd_dir"
    local svc="$systemd_dir/oscar-host-admin-agent.service"
    local tmr="$systemd_dir/oscar-host-admin-agent.timer"
    [[ ! -L $svc ]] || fail "Refusing to overwrite symlinked systemd unit: $svc"
    [[ ! -L $tmr ]] || fail "Refusing to overwrite symlinked systemd timer: $tmr"

    cat >"$svc" <<EOF
[Unit]
Description=OSCAR Detached Host-Agent Admin Bridge
After=docker.service

[Service]
Type=oneshot
TimeoutStartSec=3600
ExecStart=/bin/bash "$script_dir/oscar-host-admin.sh" process-once
EOF
    chmod 0644 "$svc"

    cat >"$tmr" <<'EOF'
[Unit]
Description=Poll OSCAR Detached Host-Agent Admin Bridge (every 5s)

[Timer]
OnBootSec=10s
OnUnitActiveSec=5s
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
    chmod 0644 "$tmr"
}

do_install_agent() {
    require_root
    local ctl_bin
    ctl_bin=$(resolve_ctl_bin)

    local bridge_pref
    bridge_pref=$(env_value OSCAR_HOST_ADMIN_BRIDGE 'enabled')
    if [[ ${bridge_pref,,} == "disabled" ]]; then
        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" host-admin heartbeat --dir "$script_dir" --inactive >/dev/null 2>&1 || true
        printf 'OSCAR host-admin bridge is disabled via OSCAR_HOST_ADMIN_BRIDGE=disabled.\n'
        return 0
    fi

    if [[ $skip_systemd != 1 && -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        write_systemd_units
        systemctl daemon-reload
        systemctl enable --now oscar-host-admin-agent.timer >/dev/null
        printf 'Installed and enabled oscar-host-admin-agent.timer (5s polling interval).\n'
    elif [[ $skip_systemd == 1 && -n ${OSCAR_HOST_ADMIN_SYSTEMD_DIR:-} ]]; then
        write_systemd_units
    fi

    OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" host-admin heartbeat --dir "$script_dir" || true
}

do_uninstall_agent() {
    require_root
    local ctl_bin
    ctl_bin=$(resolve_ctl_bin)

    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password disable --now oscar-host-admin-agent.timer oscar-host-admin-agent.service >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-host-admin-agent.timer" "$systemd_dir/oscar-host-admin-agent.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    else
        rm -f -- "$systemd_dir/oscar-host-admin-agent.timer" "$systemd_dir/oscar-host-admin-agent.service" 2>/dev/null || true
    fi
    OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" host-admin heartbeat --dir "$script_dir" --inactive >/dev/null 2>&1 || true
    printf 'Removed OSCAR Detached Host-Agent Admin Bridge units.\n'
}

usage() {
    cat <<'EOF'
OSCAR Detached Host-Agent Admin Bridge (Linux)

Usage:
  sudo ./oscar.sh host-admin install-agent     Install and enable the 5s systemd bridge timer
  sudo ./oscar.sh host-admin uninstall-agent   Disable and remove the systemd bridge units
  sudo ./oscar.sh host-admin process-once      Process at most one queued request and publish heartbeat
  ./oscar.sh host-admin status [--json]        Display bridge agent status and recent task summaries
  ./oscar.sh host-admin help                   Show this usage message
EOF
}

subcmd=${1:-help}
if (($#)); then shift; fi

case "$subcmd" in
    status|process-once|heartbeat|agent-watch)
        ctl_bin=$(resolve_ctl_bin)
        OSCAR_RELEASE_DIR="$script_dir" exec "$ctl_bin" host-admin "$subcmd" --dir "$script_dir" "$@"
        ;;
    install-agent)
        do_install_agent
        ;;
    uninstall-agent)
        do_uninstall_agent
        ;;
    help|--help|-h)
        usage
        ;;
    *)
        usage >&2
        fail "Unknown host-admin subcommand: $subcmd"
        ;;
esac
