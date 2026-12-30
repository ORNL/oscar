#!/usr/bin/env bash
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd)
setup_script="$script_dir/oscar-setup.sh"
macos_vm_script="$script_dir/oscar-macos-vm.sh"

find_oscar_ctl() {
    local os_tag arch_tag cand
    if [[ -n ${OSCAR_CTL_BIN:-} && -x $OSCAR_CTL_BIN && ! -L $OSCAR_CTL_BIN ]]; then
        printf '%s' "$OSCAR_CTL_BIN"
        return 0
    fi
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
    cand="$script_dir/bin/oscar-ctl-${os_tag}-${arch_tag}"
    if [[ -x $cand && ! -L $cand ]]; then
        printf '%s' "$cand"
        return 0
    fi
    cand="$script_dir/../../build/oscar-ctl/bin/oscar-ctl-${os_tag}-${arch_tag}"
    if [[ -x $cand && ! -L $cand ]]; then
        printf '%s' "$cand"
        return 0
    fi
    return 1
}

resolve_oscar_ctl() {
    [[ ${OSCAR_USE_LEGACY_SCRIPTS:-0} == 1 ]] && return 1
    find_oscar_ctl
}

is_retired_tier2_ctl_command() {
    local cmd=${1:-} sub=${2:-}
    case "$cmd" in
        refresh-tls|check|status|stop|support-bundle|logs|site-reference|reset-admin-password|remote-access)
            return 0
            ;;
        host-health)
            case "$sub" in ''|snapshot|status) return 0 ;; esac
            ;;
        ups)
            case "$sub" in ''|status|simulate|poll|shutdown|agent-watch) return 0 ;; esac
            ;;
        host-admin)
            case "$sub" in status|process-once|heartbeat|agent-watch) return 0 ;; esac
            ;;
        update|self-update)
            case "$sub" in check|apply|upgrade|channel|status|poll-bridge|run-once|write-completed-status|write-idle-status|prune-after-upgrade) return 0 ;; esac
            ;;
    esac
    return 1
}

exec_menu_oscar_ctl() {
    local needs_root=$1 ctl_bin=$2
    shift 2
    if [[ $needs_root == 1 && ${EUID:-$(id -u)} -ne 0 ]]; then
        sudo env OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" "$@"
    else
        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" "$@"
    fi
}

dispatch_menu_ported_command() {
    local command_name=$1
    shift || true
    local ctl_bin='' sub=${1:-} use_ctl=0 needs_root=1
    case "$command_name" in
        refresh-tls|stop|reset-admin-password|support-bundle|site-reference|remote-access)
            use_ctl=1
            case "$command_name:$sub" in
                remote-access:status|remote-access:logs|remote-access:help|remote-access:--help|remote-access:-h|remote-access:)
                    needs_root=0
                    ;;
            esac
            ;;
        check|status|logs)
            use_ctl=1
            needs_root=0
            ;;
        host-health)
            case "$sub" in
                ''|status) use_ctl=1; needs_root=0 ;;
                snapshot) use_ctl=1; needs_root=1 ;;
            esac
            ;;
        ups)
            case "$sub" in
                ''|status) use_ctl=1; needs_root=0 ;;
                simulate|poll|shutdown|agent-watch) use_ctl=1; needs_root=1 ;;
            esac
            ;;
        host-admin)
            case "$sub" in
                status) use_ctl=1; needs_root=0 ;;
                process-once|heartbeat|agent-watch) use_ctl=1; needs_root=1 ;;
            esac
            ;;
        update|self-update)
            case "$sub" in
                check|status) use_ctl=1; needs_root=0 ;;
                channel)
                    use_ctl=1
                    if (($# <= 1)); then needs_root=0; else needs_root=1; fi
                    ;;
                apply|upgrade|poll-bridge|run-once|write-completed-status|write-idle-status|prune-after-upgrade)
                    use_ctl=1; needs_root=1
                    ;;
            esac
            ;;
    esac
    if ((use_ctl == 1)); then
        if [[ ${OSCAR_USE_LEGACY_SCRIPTS:-0} == 1 ]]; then
            printf 'ERROR: Legacy Tier 2 scripts for %s have been retired. Run without OSCAR_USE_LEGACY_SCRIPTS=1 (uses oscar-ctl %s).\n' "$command_name" "$command_name" >&2
            return 1
        fi
        if ctl_bin=$(find_oscar_ctl); then
            exec_menu_oscar_ctl "$needs_root" "$ctl_bin" "$command_name" ${@+"$@"}
            return $?
        fi
        printf 'ERROR: oscar-ctl binary not found under %s/bin/ or repo build output. Use a packaged OSCAR release bundle or build oscar-ctl first.\n' "$script_dir" >&2
        return 1
    fi
    if [[ $needs_root == 1 && ${EUID:-$(id -u)} -ne 0 ]]; then
        sudo bash "$setup_script" "$command_name" ${@+"$@"}
    else
        bash "$setup_script" "$command_name" ${@+"$@"}
    fi
}

open_terminal_menu() {
    case "$(uname -s)" in
        Linux)
            if [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
                if command -v gnome-terminal >/dev/null 2>&1; then
                    gnome-terminal -- bash "$script_dir/oscar.sh" --menu
                    return 0
                fi
                if command -v x-terminal-emulator >/dev/null 2>&1; then
                    x-terminal-emulator -e bash "$script_dir/oscar.sh" --menu
                    return 0
                fi
            fi
            ;;
        Darwin)
            if [[ -z ${SSH_CONNECTION:-}${SSH_TTY:-} && -z ${CI:-} && -z ${TERM:-} ]] && command -v open >/dev/null 2>&1; then
                open -a Terminal "$script_dir/oscar.sh"
                return 0
            fi
            ;;
    esac
    return 1
}

# Parse shell-style quoting without eval, command substitution, or expansion.
# This lets administrators enter paths containing spaces in the menu safely.
parse_menu_command() {
    local input=$1 state=plain token='' char next index=0 token_started=false
    menu_args=()
    while ((index < ${#input})); do
        char=${input:index:1}
        case "$state:$char" in
            plain:" "|plain:$'\t')
                if $token_started; then menu_args+=("$token"); token=''; token_started=false; fi
                ;;
            plain:"'") state=single; token_started=true ;;
            plain:'"') state=double; token_started=true ;;
            single:"'") state=plain ;;
            double:'"') state=plain ;;
            plain:'\'|double:'\')
                ((index += 1))
                ((index < ${#input})) || { printf 'A trailing backslash is not valid.\n' >&2; return 1; }
                next=${input:index:1}; token+=$next; token_started=true
                ;;
            *) token+=$char; token_started=true ;;
        esac
        ((index += 1))
    done
    [[ $state == plain ]] || { printf 'A quote was not closed.\n' >&2; return 1; }
    if $token_started; then menu_args+=("$token"); fi
}

run_menu_command() {
    local command_name=${1:-}
    shift || true
    if [[ $(uname -s) == Darwin && -f $macos_vm_script ]]; then
        case "$command_name" in
            create-autoinstall-usb|image)
                if [[ ${OSCAR_USE_LEGACY_SCRIPTS:-0} == 1 ]]; then
                    printf 'ERROR: Legacy create-autoinstall-usb scripts have been retired. Run without OSCAR_USE_LEGACY_SCRIPTS=1 (uses oscar-ctl image) or use the native OSCAR Installer & Imager app.\n' >&2
                    return 1
                fi
                local ctl_bin
                if ctl_bin=$(find_oscar_ctl); then
                    if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
                        OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" image ${@+"$@"}
                    else
                        sudo env OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" image ${@+"$@"}
                    fi
                    return $?
                fi
                printf 'ERROR: oscar-ctl binary not found under %s/bin/. Use the native OSCAR Installer & Imager app or a packaged OSCAR release bundle.\n' "$script_dir" >&2
                return 1
                ;;
            version|--version|verify-bundle|verify-signature|tls-ensure|tls-inspect|locales)
                local ctl_bin
                if ctl_bin=$(resolve_oscar_ctl); then
                    OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" "$command_name" ${@+"$@"}
                    return $?
                fi
                printf 'ERROR: oscar-ctl binary not found under %s/bin/.\n' "$script_dir" >&2
                return 1
                ;;
            macos)
                bash "$macos_vm_script" ${@+"$@"}
                return $?
                ;;
            exit|quit) return 2 ;;
            '') return 0 ;;
            *)
                bash "$macos_vm_script" delegate "$command_name" ${@+"$@"}
                return $?
                ;;
        esac
    fi
    case "$command_name" in
        create-autoinstall-usb)
            if [[ ${OSCAR_USE_LEGACY_SCRIPTS:-0} == 1 ]]; then
                printf 'ERROR: Legacy create-autoinstall-usb scripts have been retired. Run without OSCAR_USE_LEGACY_SCRIPTS=1 (uses oscar-ctl image) or use the native OSCAR Installer & Imager app.\n' >&2
                return 1
            fi
            local ctl_bin
            if ctl_bin=$(find_oscar_ctl); then
                if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
                    OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" image ${@+"$@"}
                else
                    sudo env OSCAR_RELEASE_DIR="$script_dir" "$ctl_bin" image ${@+"$@"}
                fi
                return $?
            fi
            printf 'ERROR: oscar-ctl binary not found under %s/bin/. Use the native OSCAR Installer & Imager app or a packaged OSCAR release bundle.\n' "$script_dir" >&2
            return 1
            ;;
        refresh-tls|stop|reset-admin-password|support-bundle|site-reference|remote-access|ups|host-health|host-admin|update|self-update|check|status|logs)
            dispatch_menu_ported_command "$command_name" ${@+"$@"}
            ;;
        init|verify|start|restart|upgrade|prepare-host|stage-site-network|apply-site-network|rollback-network|configure-wifi|discover-devices|backup|backup-verify|restore|archive|usb-backup|continual-backup|sandbox|training-sandbox|academy|rpm-proxy|os-patch|wizard|firstboot-wizard)
            if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
                bash "$setup_script" "$command_name" ${@+"$@"}
            else
                sudo bash "$setup_script" "$command_name" ${@+"$@"}
            fi
            ;;
        macos|host-check|identify-nics|help)
            bash "$setup_script" "$command_name" ${@+"$@"}
            ;;
        exit|quit) return 2 ;;
        '') return 0 ;;
        *) printf 'Unknown command: %s\n' "$command_name" >&2; return 1 ;;
    esac
}

interactive_menu() {
    local input result
    while true; do
        clear 2>/dev/null || true
        cat <<'EOF'
OSCAR Administration
====================

Enter a command and any options. Examples:
  wizard
  create-autoinstall-usb
  host-check
  os-patch status
  os-patch check --refresh-apt
  os-patch apply --reboot
  os-patch export-manifest
  prepare-host --expand-lvm --configure-ufw
  identify-nics --watch
  stage-site-network
  apply-site-network
  configure-wifi
  discover-devices --interface enp2s0
  init
  init --hostname oscar.local --port 443
  init --hostname oscar.local --tls-san oscar-site.example.org
  refresh-tls
  refresh-tls --rotate-key
  reset-admin-password
  start
  stop
  restart
  status
  logs --service oscar --tail 200
  logs --service postgres --follow
  support-bundle
  site-reference [--format html|json] [--lang en] [--output PATH]
  check
  verify
  upgrade
  update check
  update apply
  backup
  backup-verify BACKUP_ID
  restore --backup BACKUP_ID --confirm BACKUP_ID
  usb-backup list-drives
  usb-backup prepare-drive --device /dev/sdX --mode continual --confirm FORMAT
  usb-backup mode continual
  usb-backup mode occasional
  usb-backup sync
  usb-backup eject
  usb-backup attach
  usb-backup status
  usb-backup restore --from /srv/oscar-usb-backup --backup-key FILE --confirm RESTORE
  sandbox start
  sandbox status
  sandbox stop
  academy init --mode standalone --max-sessions 4
  academy start
  academy status
  academy sessions
  academy stop
  rpm-proxy configure --from-csv lanes.csv --mode port-map --start
  rpm-proxy status
  rpm-proxy stop
  ups configure --driver auto --min-battery-pct 20 --min-runtime-seconds 300
  ups status
  ups shutdown --dry-run
  host-health snapshot
  host-health status
  host-health install
  host-admin status
  host-admin install-agent
  archive status
  archive verify
  archive hold list
  archive hold create --store-key KEY --id-scope INT --generation UUID --reason "legal hold"
  archive hold release --id UUID
  archive dry-run --store-key KEY --id-scope INT --before YYYY-MM-DDTHH:MM:SSZ
  archive purge --store-key KEY --id-scope INT --plan UUID --token TOKEN
  archive shard-legacy-buckets [--dry-run]
  macos provision
  macos check
  macos install-daemon --harden-power
  help

Enter exit (or q / quit) to close this window.
EOF
        printf '\noscar> '
        IFS= read -r input || break
        input=${input%$'\r'}
        printf '\n'
        if parse_menu_command "$input"; then
            if ((${#menu_args[@]} == 0)); then
                continue
            fi
            case "${menu_args[0]}" in
                q|Q|quit|QUIT|exit|EXIT) break ;;
            esac
            set +e
            run_menu_command "${menu_args[@]}"
            result=$?
            set -e
            ((result == 2)) && break
            ((result == 0)) || printf '\nCommand failed with exit code %s.\n' "$result"
        fi
        printf '\nPress Enter to return to the menu...'
        IFS= read -r _ || break
    done
}

if (($# == 0)); then
    if [[ -t 0 && -t 1 ]]; then
        interactive_menu
        exit 0
    fi
    if [[ -p /dev/stdin || -f /dev/stdin ]]; then
        exec bash "$setup_script" help
    fi
    if open_terminal_menu; then
        exit 0
    fi
    exec bash "$setup_script" help
fi

if [[ $1 == --help || $1 == -h ]]; then
    exec bash "$setup_script" help
fi

if [[ $1 == --menu ]]; then
    shift
    interactive_menu
    exit 0
fi

if [[ ${1:-} == create-autoinstall-usb ]]; then
    if [[ ${OSCAR_USE_LEGACY_SCRIPTS:-0} == 1 ]]; then
        printf 'ERROR: Legacy create-autoinstall-usb scripts have been retired. Run without OSCAR_USE_LEGACY_SCRIPTS=1 (uses oscar-ctl image) or use the native OSCAR Installer & Imager app.\n' >&2
        exit 1
    fi
    if oscar_ctl_bin=$(find_oscar_ctl); then
        shift
        OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" image "$@"
    fi
    printf 'ERROR: oscar-ctl binary not found under %s/bin/. Use the native OSCAR Installer & Imager app or a packaged OSCAR release bundle.\n' "$script_dir" >&2
    exit 1
fi

if oscar_ctl_bin=$(resolve_oscar_ctl); then
    case "${1:-}" in
        version|--version|verify-bundle|verify-signature|tls-ensure|tls-inspect|locales|image|internal-exec)
            OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" "$@"
            ;;
    esac
fi

if [[ $(uname -s) == Darwin && -f $macos_vm_script ]]; then
    if [[ $1 == macos ]]; then
        shift
        exec bash "$macos_vm_script" ${@+"$@"}
    fi
    exec bash "$macos_vm_script" delegate "$@"
fi

if is_retired_tier2_ctl_command "${1:-}" "${2:-}"; then
    if [[ ${OSCAR_USE_LEGACY_SCRIPTS:-0} == 1 ]]; then
        printf 'ERROR: Legacy Tier 2 scripts for %s have been retired. Run without OSCAR_USE_LEGACY_SCRIPTS=1 (uses oscar-ctl %s).\n' "${1:-}" "${1:-}" >&2
        exit 1
    fi
fi

if oscar_ctl_bin=$(resolve_oscar_ctl); then
    case "${1:-}" in
        refresh-tls|check|status|stop|support-bundle|logs|site-reference|reset-admin-password|remote-access)
            OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" "$@"
            ;;
        host-health)
            case "${2:-}" in
                ''|snapshot|status)
                    OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" "$@"
                    ;;
            esac
            ;;
        ups)
            # Keep configure (which installs/removes the 10s systemd timer) and
            # install-agent/remove-agent/help on oscar-ups.sh.
            case "${2:-}" in
                ''|status|simulate|poll|shutdown|agent-watch)
                    OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" "$@"
                    ;;
            esac
            ;;
        host-admin)
            # Keep bare help, install-agent, and uninstall-agent (systemd timer setup)
            # on oscar-host-admin.sh.
            case "${2:-}" in
                status|process-once|heartbeat|agent-watch)
                    OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" "$@"
                    ;;
            esac
            ;;
        update|self-update)
            # Keep bare help, enable-ui-bridge, install-agent, and disable-ui-bridge
            # (systemd unit/timer setup) on oscar-update.sh.
            case "${2:-}" in
                check|apply|upgrade|channel|status|poll-bridge|run-once|write-completed-status|write-idle-status|prune-after-upgrade)
                    OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" "$@"
                    ;;
            esac
            ;;
        *)
            if [[ ${OSCAR_USE_GO_CTL:-0} == 1 ]]; then
                OSCAR_RELEASE_DIR="$script_dir" exec "$oscar_ctl_bin" "$@"
            fi
            ;;
    esac
fi

if is_retired_tier2_ctl_command "${1:-}" "${2:-}"; then
    printf 'ERROR: oscar-ctl binary not found under %s/bin/ or repo build output. Use a packaged OSCAR release bundle or build oscar-ctl first.\n' "$script_dir" >&2
    exit 1
fi

exec bash "$setup_script" "$@"
