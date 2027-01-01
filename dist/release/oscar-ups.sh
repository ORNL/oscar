#!/usr/bin/env bash
# OSCAR Native UPS Monitoring OS Timer Installer & oscar-ctl Shim (Linux)
#
# Manages the host-level 10s systemd timer/service (oscar-ups-monitor.timer / .service)
# and delegates runtime UPS polling, simulation, configuration persistence, and
# 6-step ordered controlled shutdown to the compiled Go `oscar-ctl ups` engine.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi

ups_dir="$script_dir/ups"
status_file="$ups_dir/status.json"
config_file="${OSCAR_UPS_CONFIG_FILE:-/etc/oscar/ups.env}"
systemd_dir="${OSCAR_UPS_SYSTEMD_DIR:-/etc/systemd/system}"
skip_systemd="${OSCAR_UPS_SKIP_SYSTEMD:-0}"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
    if [[ ${OSCAR_UPS_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        fail 'UPS management requires root privileges (use sudo).'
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

is_ups_config_enabled() {
    [[ -f $config_file && ! -L $config_file && -r $config_file ]] || return 1
    local val=''
    val=$(awk -F= '$1=="OSCAR_UPS_ENABLED"{print $2; exit}' "$config_file" 2>/dev/null | tr -d '\r' || true)
    [[ $val == "true" ]]
}

assert_ups_dir_safe() {
    [[ ! -L $ups_dir ]] || fail "UPS status directory must be a real directory, not a symlink: $ups_dir"
    [[ ! -L $status_file ]] || fail "UPS status file must be a regular file, not a symlink: $status_file"
}

usage() {
    cat <<'EOF'
OSCAR Native UPS Monitoring & Controlled Shutdown (Linux)

Usage:
  sudo ./oscar.sh ups configure [--driver auto|nut|apcupsd|sysfs] [--target TARGET]
      [--min-battery-pct 20] [--min-runtime-seconds 300]
      [--auto-shutdown true|false] [--poweroff-host true|false]
  sudo ./oscar.sh ups configure --disable
  sudo ./oscar.sh ups poll [--dry-run]
  sudo ./oscar.sh ups shutdown [--dry-run] [--no-host-poweroff] [--reason TEXT]
  ./oscar.sh ups status [--json]
  sudo ./oscar.sh ups install-agent
  sudo ./oscar.sh ups remove-agent
  ./oscar.sh ups simulate --state ONLINE|ON_BATTERY|LOW_BATTERY|SHUTTING_DOWN|COMMS_LOST|UNCONFIGURED
      [--battery-pct N] [--runtime-seconds N] [--load-pct N] [--input-voltage N]
      [--model TEXT] [--ups-name TEXT] [--replace-battery] [--overload] [--message TEXT]
EOF
}

cmd_remove_agent() {
    local quiet=false
    if [[ ${1:-} == --quiet ]]; then
        quiet=true
    fi
    require_root
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password disable --now oscar-ups-monitor.timer oscar-ups-monitor.service >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-ups-monitor.timer" "$systemd_dir/oscar-ups-monitor.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    else
        rm -f -- "$systemd_dir/oscar-ups-monitor.timer" "$systemd_dir/oscar-ups-monitor.service" 2>/dev/null || true
    fi
    if [[ $quiet != true ]]; then
        printf 'Removed OSCAR UPS monitoring agent units.\n'
    fi
}

cmd_install_agent() {
    require_root
    assert_ups_dir_safe
    mkdir -p "$ups_dir"
    chmod 0755 "$ups_dir"

    local ctl_bin
    ctl_bin=$(resolve_ctl_bin)

    if ! is_ups_config_enabled; then
        cmd_remove_agent --quiet
        if [[ ! -f $status_file ]]; then
            OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" ups poll --dir "$script_dir" --dry-run >/dev/null 2>&1 || true
        fi
        return 0
    fi

    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d $systemd_dir ]]; then
        local svc="$systemd_dir/oscar-ups-monitor.service"
        local tmr="$systemd_dir/oscar-ups-monitor.timer"
        [[ ! -L $svc ]] || fail "Refusing to overwrite symlinked systemd unit: $svc"
        [[ ! -L $tmr ]] || fail "Refusing to overwrite symlinked systemd timer: $tmr"

        cat >"$svc" <<EOF
[Unit]
Description=OSCAR Native UPS Status Poller & Controlled Shutdown Agent
After=docker.service

[Service]
Type=oneshot
TimeoutStartSec=240
ExecStart=/usr/bin/env bash "$script_dir/oscar-ups.sh" poll
Nice=10
EOF
        chmod 0644 "$svc"

        cat >"$tmr" <<'EOF'
[Unit]
Description=Periodic OSCAR UPS Telemetry Poll (every 10s)

[Timer]
OnBootSec=10s
OnUnitActiveSec=10s
AccuracySec=2s

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "$tmr"

        systemctl daemon-reload
        systemctl enable --now oscar-ups-monitor.timer >/dev/null
        printf 'Installed and enabled systemd timer oscar-ups-monitor.timer (10s interval).\n'
    fi

    OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" ups poll --dir "$script_dir" --dry-run >/dev/null 2>&1 || true
}

cmd_configure() {
    local arg disable=false
    for arg in "$@"; do
        case "$arg" in
            --help|-h) usage; return 0 ;;
            --disable) disable=true ;;
        esac
    done
    require_root
    local ctl_bin
    ctl_bin=$(resolve_ctl_bin)
    OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" ups configure --dir "$script_dir" "$@"
    if [[ $disable == true ]]; then
        cmd_remove_agent --quiet
    else
        cmd_install_agent
    fi
}

subcommand=${1:-status}
if (($#)); then shift; fi

case "$subcommand" in
    configure)     cmd_configure "$@" ;;
    install-agent) cmd_install_agent "$@" ;;
    remove-agent)  cmd_remove_agent "$@" ;;
    poll|shutdown|status|simulate|agent-watch)
        ctl_bin=$(resolve_ctl_bin)
        OSCAR_RELEASE_DIR="$script_dir" exec "$ctl_bin" ups "$subcommand" --dir "$script_dir" "$@"
        ;;
    help|--help|-h) usage ;;
    *) fail "Unknown ups subcommand: $subcommand (run './oscar.sh ups help')" ;;
esac
