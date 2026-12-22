#!/usr/bin/env bash
# OSCAR Read-Only Host Health Telemetry OS Timer Installer & oscar-ctl Shim (Linux)
#
# Manages the host-level systemd timer/service (oscar-host-health.timer / .service)
# and delegates runtime telemetry collection and status inspection (`snapshot`, `status`)
# to the compiled Go `oscar-ctl host-health` engine.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi

host_health_dir="$script_dir/host-health"
status_file="$host_health_dir/status.json"
systemd_dir="${OSCAR_HOST_HEALTH_SYSTEMD_DIR:-/etc/systemd/system}"
skip_systemd="${OSCAR_HOST_HEALTH_SKIP_SYSTEMD:-0}"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
    if [[ ${OSCAR_HOST_HEALTH_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        fail 'Host health agent installation requires root privileges (use sudo).'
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

assert_no_symlink_components() {
    local target=$1
    local cur=$target
    while [[ $cur != / && $cur != . && -n $cur ]]; do
        if [[ -L $cur ]]; then
            fail "Refusing symlink path component: $cur"
        fi
        cur=$(dirname "$cur")
    done
}

assert_host_health_paths_safe() {
    assert_no_symlink_components "$script_dir"
    if [[ -L $host_health_dir ]]; then
        fail "Host health directory must be a real directory, not a symlink: $host_health_dir"
    fi
    if [[ -L $status_file ]]; then
        fail "Host health status file must be a regular file, not a symlink: $status_file"
    fi
}

ensure_host_health_dir() {
    assert_host_health_paths_safe
    mkdir -p "$host_health_dir"
    chmod 0755 "$host_health_dir"
}

usage() {
    cat <<'EOF'
OSCAR Read-Only Host Health Telemetry (Linux)

Usage:
  sudo ./oscar.sh host-health snapshot [--json] [--quiet]  Collect and publish ./host-health/status.json
  ./oscar.sh host-health status [--json]                   Display the latest published host health snapshot
  sudo ./oscar.sh host-health install [--quiet]            Install and enable 5-minute systemd timer
  sudo ./oscar.sh host-health uninstall [--purge-snapshot] Remove systemd timer and optionally delete status.json
  ./oscar.sh host-health help                              Show this usage message
EOF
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

    local ctl_bin
    ctl_bin=$(resolve_ctl_bin)
    if [[ $quiet == true ]]; then
        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" host-health snapshot --dir "$script_dir" --quiet >/dev/null 2>&1 || true
    else
        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" host-health snapshot --dir "$script_dir"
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
        snapshot|status)
            local ctl_bin
            ctl_bin=$(resolve_ctl_bin)
            OSCAR_RELEASE_DIR="$script_dir" exec "$ctl_bin" host-health "$subcmd" --dir "$script_dir" "$@"
            ;;
        install|install-agent) cmd_install "$@" ;;
        uninstall|remove|remove-agent) cmd_uninstall "$@" ;;
        help|--help|-h) usage ;;
        *) fail "Unknown host-health subcommand: $subcmd (expected: snapshot, status, install, uninstall, remove, help)" ;;
    esac
}

main "$@"
