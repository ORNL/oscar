#!/usr/bin/env bash
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)
if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi
command_name=${1:-help}
if (($#)); then shift; fi

case "$command_name" in
    backup|backup-verify|restore|archive)
        exec bash "$script_dir/oscar-storage.sh" "$command_name" "$@"
        ;;
    usb-backup|continual-backup)
        exec bash "$script_dir/oscar-usb-backup.sh" "$@"
        ;;
    sandbox|training-sandbox)
        exec bash "$script_dir/oscar-sandbox.sh" "$@"
        ;;
    academy)
        exec bash "$script_dir/oscar-academy.sh" "$@"
        ;;
    update|self-update)
        exec bash "$script_dir/oscar-update.sh" "$@"
        ;;
    remote-access)
        exec bash "$script_dir/oscar-remote-access.sh" "$@"
        ;;
    rpm-proxy)
        exec bash "$script_dir/oscar-rpm-proxy.sh" "$@"
        ;;
    ups)
        exec bash "$script_dir/oscar-ups.sh" "$@"
        ;;
    host-health)
        exec bash "$script_dir/oscar-host-health.sh" "$@"
        ;;
    host-admin)
        exec bash "$script_dir/oscar-host-admin.sh" "$@"
        ;;
    os-patch)
        exec bash "$script_dir/oscar-os-patch.sh" "$@"
        ;;
    wizard|firstboot-wizard)
        exec bash "$script_dir/ubuntu/oscar-firstboot-wizard.sh" "$@"
        ;;
    create-autoinstall-usb)
        os_tag=''; arch_tag=''
        case "$(uname -s)" in Linux) os_tag="linux" ;; Darwin) os_tag="darwin" ;; esac
        case "$(uname -m)" in x86_64|amd64) arch_tag="amd64" ;; arm64|aarch64) arch_tag="arm64" ;; esac
        ctl_bin="$script_dir/bin/oscar-ctl-${os_tag}-${arch_tag}"
        if [[ ${OSCAR_USE_LEGACY_SCRIPTS:-0} == 1 ]]; then
            printf 'ERROR: Legacy create-autoinstall-usb scripts have been retired. Run without OSCAR_USE_LEGACY_SCRIPTS=1 (uses oscar-ctl image) or use the native OSCAR Installer & Imager app.\n' >&2
            exit 1
        fi
        if [[ -n $os_tag && -n $arch_tag && -x $ctl_bin && ! -L $ctl_bin ]]; then
            OSCAR_RELEASE_DIR="$script_dir" exec "$ctl_bin" image "$@"
        fi
        printf 'ERROR: oscar-ctl binary not found under %s/bin/. Use the native OSCAR Installer & Imager app or a packaged OSCAR release bundle.\n' "$script_dir" >&2
        exit 1
        ;;
    host-check|prepare-host|identify-nics|stage-site-network|apply-site-network|rollback-network|configure-wifi|discover-devices)
        exec bash "$script_dir/configure-ubuntu-host.sh" "$command_name" "$@"
        ;;
    macos)
        exec bash "$script_dir/oscar-macos-vm.sh" "$@"
        ;;
esac

hostname_value=''
timezone_value=''
port_value=443
tls_mode='self-signed'
tls_mode_explicit=false
rotate_key=false
certificate_path=''
private_key_path=''
tls_sans=()
auto_network_sans=true
add_hosts=true
non_interactive=false
skip_start=false
backup_mode_value=''
backup_directory_value=''
prerequisites_mode=auto
log_service=all
log_tail=200
log_tail_explicit=false
log_follow=false
support_output_path=''
site_reference_format='html'
site_reference_lang='en'
reset_user='admin'
reset_must_change=false
reset_password_stdin=false

usage() {
    cat <<'EOF'
OSCAR deployment administration

  sudo ./oscar.sh wizard [--scan-only]
  sudo ./oscar.sh create-autoinstall-usb [--list-drives] [--iso FILE] [--offline-bundle ZIP] [--device /dev/sdX]
  sudo ./oscar.sh host-check [--strict] [--json] [--allow-dhcp]
  sudo ./oscar.sh os-patch status|check|apply|export-manifest|build-bundle|verify-bundle [OPTIONS]
  sudo ./oscar.sh prepare-host [--expand-lvm] [--configure-ufw] [--offline] [--hold-docker]
  sudo ./oscar.sh identify-nics [--watch [SECONDS]] [--blink NIC]
  sudo ./oscar.sh stage-site-network [--config FILE | --from-netplan YAML]
  sudo ./oscar.sh apply-site-network [--keep-wifi]
  sudo ./oscar.sh rollback-network
  sudo ./oscar.sh configure-wifi [--status | --disable | --from-seed FILE]
  sudo ./oscar.sh discover-devices [--interface NIC] [--subnet CIDR] [--temp-ip IP/CIDR]
  sudo ./oscar.sh init [--hostname oscar.local] [--port 443] [--timezone America/Chicago]
      [--tls-mode self-signed|import] [--certificate FILE --private-key FILE]
      [--tls-san DNS_OR_IP]... [--no-auto-network-sans]
      [--add-hosts-entry] [--skip-hosts-entry] [--skip-start]
      [--backup-mode disabled|single] [--backup-dir ABSOLUTE_PATH]
      [--prerequisites auto|existing|bundled]
  sudo ./oscar.sh refresh-tls [--hostname oscar.local] [--tls-san DNS_OR_IP]...
      [--tls-mode self-signed|import] [--certificate FILE --private-key FILE]
      [--no-auto-network-sans] [--rotate-key] [--add-hosts-entry] [--skip-hosts-entry]
  sudo ./oscar.sh reset-admin-password [--user admin] [--must-change] [--password-stdin]
  sudo ./oscar.sh check|verify|start|stop|restart|status
  sudo ./oscar.sh upgrade [--backup-mode disabled|single] [--backup-dir ABSOLUTE_PATH]
  sudo ./oscar.sh logs [--service all|oscar|postgres|gateway] [--tail 200] [--follow]
  sudo ./oscar.sh support-bundle [--tail 2500] [--output PATH]
  sudo ./oscar.sh site-reference [--format html|json] [--lang en] [--output PATH]
  sudo ./oscar.sh backup
  sudo ./oscar.sh backup-verify BACKUP_ID
  sudo ./oscar.sh restore --backup BACKUP_ID --confirm BACKUP_ID
  sudo ./oscar.sh usb-backup list-drives|status|attach|eject|sync
  sudo ./oscar.sh usb-backup prepare-drive (--device /dev/sdX --confirm FORMAT | --path DIR) [--mode continual|occasional]
  sudo ./oscar.sh usb-backup mode continual|occasional|disabled [--interval-minutes 15]
  sudo ./oscar.sh usb-backup verify [--from PATH] [--backup-key FILE] [--deep]
  sudo ./oscar.sh usb-backup restore [--from PATH] [--backup-key FILE] --confirm RESTORE
  sudo ./oscar.sh sandbox start [--port 8444] [--ttl-minutes 120] [--track operator|supervisor|administrator]
  sudo ./oscar.sh sandbox stop|reset|status
  sudo ./oscar.sh academy init|start|stop|status|sessions|kick|install-agent|uninstall-agent|enable-tunnel|disable-tunnel
  sudo ./oscar.sh rpm-proxy configure --from-csv LANES_CSV [--mode port-map|virtual-ip] [--start]
  sudo ./oscar.sh rpm-proxy start|stop|restart|upgrade|status|logs|validate|disable
  sudo ./oscar.sh ups configure [--driver auto|nut|apcupsd|sysfs] [--target TARGET] [--min-battery-pct 20] [--min-runtime-seconds 300]
  sudo ./oscar.sh ups status|poll|shutdown|install-agent|remove-agent|simulate
  sudo ./oscar.sh host-health snapshot|status|install|uninstall|remove
  sudo ./oscar.sh host-admin install-agent|uninstall-agent|process-once|status|help
  sudo ./oscar.sh archive status|verify
  sudo ./oscar.sh archive hold list
  sudo ./oscar.sh archive hold create --store-key KEY --id-scope INT (--generation UUID | --observation ID) --reason TEXT
  sudo ./oscar.sh archive hold release --id UUID
  sudo ./oscar.sh archive dry-run --store-key KEY --id-scope INT --before YYYY-MM-DDTHH:MM:SSZ
  sudo ./oscar.sh archive purge --store-key KEY --id-scope INT --plan UUID --token TOKEN
  sudo ./oscar.sh archive export --store-key KEY --id-scope INT --generation UUID --destination PATH
  sudo ./oscar.sh archive shard-legacy-buckets [--dry-run] [--buckets dailyfiles,adjudication,reports]

Open oscar.sh with no arguments for the interactive administration menu.
For automated setup, use --non-interactive and provide
OSCAR_SETUP_ADMIN_PASSWORD in the process environment.
EOF
}

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
heading() { printf '\n== %s ==\n' "$*"; }

while (($#)); do
    case "$1" in
        --hostname) hostname_value=${2:?missing hostname}; shift 2 ;;
        --timezone) timezone_value=${2:?missing timezone}; shift 2 ;;
        --port) port_value=${2:?missing port}; shift 2 ;;
        --tls-mode) tls_mode=${2:?missing TLS mode}; tls_mode_explicit=true; shift 2 ;;
        --rotate-key) rotate_key=true; shift ;;
        --certificate) certificate_path=${2:?missing certificate path}; shift 2 ;;
        --private-key) private_key_path=${2:?missing private-key path}; shift 2 ;;
        --tls-san) tls_sans+=("${2:?missing TLS subject alternative name}"); shift 2 ;;
        --no-auto-network-sans) auto_network_sans=false; shift ;;
        --add-hosts-entry) add_hosts=true; shift ;;
        --skip-hosts-entry) add_hosts=false; shift ;;
        --non-interactive) non_interactive=true; shift ;;
        --skip-start) skip_start=true; shift ;;
        --backup-mode) backup_mode_value=${2:?missing backup mode}; shift 2 ;;
        --backup-dir) backup_directory_value=${2:?missing backup directory}; shift 2 ;;
        --wait-for-backup-seconds) wait_for_backup_seconds=${2:?missing wait-for-backup seconds}; shift 2 ;;
        --prerequisites) prerequisites_mode=${2:?missing prerequisite mode}; shift 2 ;;
        --service) log_service=${2:?missing service}; shift 2 ;;
        --tail) log_tail=${2:?missing tail count}; log_tail_explicit=true; shift 2 ;;
        --follow) log_follow=true; shift ;;
        --output|--destination|-o) support_output_path=${2:?missing output path}; shift 2 ;;
        --format) site_reference_format=${2:?missing format}; shift 2 ;;
        --lang) site_reference_lang=${2:?missing language code}; shift 2 ;;
        --user) reset_user=${2:?missing username}; shift 2 ;;
        --must-change) reset_must_change=true; shift ;;
        --password-stdin) reset_password_stdin=true; shift ;;
        --password|--new-password)
            fail 'Never pass passwords on the command line (visible in process listings and shell history). Prompt interactively or pipe via --password-stdin.'
            ;;
        --help|-h) usage; exit 0 ;;
        *) fail "Unknown option: $1" ;;
    esac
done

[[ $prerequisites_mode =~ ^(auto|existing|bundled)$ ]] || fail '--prerequisites must be auto, existing, or bundled.'
[[ -z $backup_mode_value || $backup_mode_value == disabled || $backup_mode_value == single ]] ||
    fail '--backup-mode must be disabled or single.'
[[ -z $backup_directory_value || $backup_directory_value == /* ]] ||
    fail '--backup-dir must be an operator-selected safe absolute path.'
[[ $tls_mode == self-signed || $tls_mode == import ]] ||
    fail "Unsupported TLS mode: $tls_mode (use self-signed or import)."
if [[ (-n $certificate_path || -n $private_key_path) && $tls_mode != import ]]; then
    fail '--certificate and --private-key require --tls-mode import.'
fi
if $rotate_key && [[ $tls_mode == import ]]; then
    fail '--rotate-key cannot be used with --tls-mode import (provide the replacement key via --private-key).'
fi

require_admin() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command as root (for example, with sudo).'
}

require_supported_storage_host() {
    [[ $(uname -s) != Darwin ]] ||
        fail "OSCAR $(release_version) storage deployment is not supported on macOS Docker Desktop because its unprivileged bind-mount transport cannot preserve both service write access and administrator-only root identity protection. On macOS, run 'bash oscar.sh macos provision' followed by 'bash oscar.sh init' to deploy inside the dedicated OSCAR Linux Apple vz VM with native ext4 storage, or use Ubuntu 24.04/26.04 LTS or Windows."
}

offline_manifest_hash() {
    [[ -f $script_dir/SHA256SUMS ]] || return 1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$script_dir/SHA256SUMS" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum --algorithm 256 "$script_dir/SHA256SUMS" | awk '{print $1}'
    else
        fail 'sha256sum or shasum is required to verify an offline bundle.'
    fi
}

offline_verification_status() {
    local manifest_hash verified_hash
    manifest_hash=$(offline_manifest_hash) || { printf 'not an offline bundle'; return; }
    [[ -f $script_dir/.bundle-verified ]] || { printf 'not verified'; return; }
    IFS= read -r verified_hash <"$script_dir/.bundle-verified" || true
    if [[ $verified_hash == "$manifest_hash" ]]; then
        printf 'verified'
    else
        printf 'verification required (bundle changed)'
    fi
}

sync_receipt_path() {
    sync -f "$1" 2>/dev/null || sync
}

atomic_replace_receipt() {
    local source=$1 destination=$2
    if mv --help 2>&1 | grep -q -- '--no-target-directory'; then
        mv -fT -- "$source" "$destination"
    elif command -v perl >/dev/null 2>&1; then
        perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$source" "$destination"
    else
        fail 'An atomic same-directory rename implementation is required.'
    fi
}

write_offline_verification_receipt() {
    local manifest_hash=$1 receipt="$script_dir/.bundle-verified"
    temporary_receipt=$(mktemp "$script_dir/.bundle-verified.tmp.XXXXXX") ||
        fail 'Could not create a private offline-verification receipt.'
    cleanup_offline_receipt() { local rc=$?; set +e; trap '' HUP INT TERM; rm -f -- "$temporary_receipt"; return "$rc"; }
    trap cleanup_offline_receipt EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf '%s\n' "$manifest_hash" >"$temporary_receipt"
    chmod 0644 "$temporary_receipt"
    sync_receipt_path "$temporary_receipt"
    if [[ -e $receipt || -L $receipt ]]; then
        [[ -f $receipt && ! -L $receipt ]] || fail "Offline verification receipt is not a regular, non-symlink file: $receipt"
    fi
    atomic_replace_receipt "$temporary_receipt" "$receipt" || fail 'Offline verification receipt could not be atomically replaced.'
    sync_receipt_path "$script_dir"
    trap - EXIT HUP INT TERM
}

assert_offline_bundle_integrity() {
    local manifest_hash
    manifest_hash=$(offline_manifest_hash) || return 0
    heading 'Offline bundle integrity'
    [[ -f $script_dir/verify-bundle.sh ]] || fail 'The offline bundle verifier is missing.'
    bash "$script_dir/verify-bundle.sh" || fail 'Offline bundle integrity verification failed.'
    write_offline_verification_receipt "$manifest_hash"
}

docker_ready() {
    command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 && docker info >/dev/null 2>&1
}

install_bundled_prerequisites() {
    heading 'Docker prerequisite'
    case "$(uname -s)" in
        Linux)
            local host_os_ver='24.04'
            if [[ -f /etc/os-release ]]; then
                host_os_ver=$(. /etc/os-release && printf '%s' "${VERSION_ID:-24.04}")
            fi
            local installer_dir="$script_dir/installers/ubuntu-${host_os_ver}-x86_64"
            local packages=()
            if [[ -d $installer_dir ]]; then
                while IFS= read -r -d '' package; do packages+=("$package"); done < <(find "$installer_dir" -maxdepth 1 -type f -name '*.deb' -print0)
            fi
            ((${#packages[@]})) || fail "Docker is unavailable. Place the official Ubuntu ${host_os_ver} x86-64 Docker .deb bundle in $installer_dir and run setup again."
            printf 'Installing bundled official Docker packages...\n'
            dpkg -i "${packages[@]}"
            if [[ -f "$script_dir/docker-archive-keyring.asc" && ! -f /etc/apt/keyrings/docker.asc ]]; then
                install -m 0755 -d /etc/apt/keyrings
                install -m 0644 "$script_dir/docker-archive-keyring.asc" /etc/apt/keyrings/docker.asc
            fi
            if command -v apt-mark >/dev/null 2>&1; then
                apt-mark hold docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1 || true
            fi
            systemctl enable --now docker
            ;;
        *) fail "Unsupported setup host: $(uname -s)" ;;
    esac

    for _attempt in {1..90}; do
        docker_ready && return
        sleep 2
    done
    fail 'Docker is installed but its engine is not ready. Start Docker, then run setup again.'
}

require_docker() {
    docker_ready && return
    if [[ $prerequisites_mode == existing ]]; then
        fail "The existing Docker installation is unavailable or not ready. Start Docker and ensure 'docker compose' works, or rerun init with --prerequisites auto."
    fi
    install_bundled_prerequisites
    docker_ready || fail 'Docker Engine and Docker Compose are required.'
}

is_ip_address() {
    local value=$1
    if [[ $value =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local octet
        IFS=. read -r -a octets <<<"$value"
        for octet in "${octets[@]}"; do ((10#$octet <= 255)) || return 1; done
        return 0
    fi
    [[ $value == *:* && $value =~ ^[0-9A-Fa-f:]+$ ]]
}

valid_hostname() {
    local value=$1 label
    is_ip_address "$value" && return 0
    ((${#value} >= 1 && ${#value} <= 253)) || return 1
    IFS=. read -r -a labels <<<"$value"
    for label in "${labels[@]}"; do
        ((${#label} >= 1 && ${#label} <= 63)) || return 1
        [[ $label =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ || $label =~ ^[A-Za-z0-9]$ ]] || return 1
    done
}

append_unique_tls_san() {
    local candidate=$1 existing
    valid_hostname "$candidate" || fail "Invalid TLS subject alternative name: $candidate"
    for existing in "${resolved_tls_sans[@]:-}"; do
        [[ $existing == "$candidate" ]] && return
    done
    resolved_tls_sans+=("$candidate")
}

detect_network_tls_sans() {
    local interface address dns_name
    if command -v ip >/dev/null 2>&1; then
        while read -r interface address; do
            case "$interface" in
                lo|docker*|br-*|veth*|virbr*|cni*|podman*) continue ;;
            esac
            address=${address%%/*}
            address=${address%%%*}
            # Ordinary SLAAC privacy addresses rotate far sooner than the
            # certificate. Include IPv6 automatically only for Tailscale,
            # whose node address is stable; site-stable IPv6 remains explicit.
            if [[ $address == *:* && $interface != tailscale* ]]; then continue; fi
            is_ip_address "$address" && append_unique_tls_san "$address"
        done < <(ip -o address show up scope global 2>/dev/null | awk '{print $2, $4}')
    fi

    # Include any pre-staged on-site static IPv4s prepared via stage-site-network
    # (for example, while staging off-site on hotel Wi-Fi/DHCP before site cutover).
    if [[ -f /etc/oscar/staged-netplan/90-oscar-site.yaml ]]; then
        while IFS= read -r address; do
            [[ -n $address ]] && is_ip_address "$address" && append_unique_tls_san "$address"
        done < <(sed -nE 's/^[[:space:]]*-[[:space:]]*([0-9]{1,3}(\.[0-9]{1,3}){3})\/[0-9]{1,2}[[:space:]]*$/\1/p' /etc/oscar/staged-netplan/90-oscar-site.yaml 2>/dev/null || true)
    fi

    # Tailscale IPs are normally discovered from tailscale0 above. Include its
    # stable MagicDNS name as well when the client is installed and connected.
    if command -v tailscale >/dev/null 2>&1; then
        dns_name=$(tailscale status --json 2>/dev/null |
            sed -n 's/.*"DNSName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)
        dns_name=${dns_name%.}
        [[ -z $dns_name ]] || append_unique_tls_san "$dns_name"
    fi
}

resolve_tls_sans() {
    local primary_name=$1 explicit
    local -a requested_sans=()
    [[ -z ${tls_sans[*]-} ]] || requested_sans=("${tls_sans[@]}")
    resolved_tls_sans=()
    append_unique_tls_san "$primary_name"
    if [[ -n ${requested_sans[*]-} ]]; then
        for explicit in "${requested_sans[@]}"; do append_unique_tls_san "$explicit"; done
    fi
    if [[ $tls_mode == self-signed ]] && $auto_network_sans; then detect_network_tls_sans; fi
}

tls_san_extension() {
    local value prefix output=''
    for value in "${resolved_tls_sans[@]}"; do
        prefix=DNS
        is_ip_address "$value" && prefix=IP
        [[ -z $output ]] || output+=,
        output+="$prefix:$value"
    done
    printf '%s' "$output"
}

tls_url_host() {
    local value=$1
    if [[ $value == *:* ]]; then printf '[%s]' "$value"; else printf '%s' "$value"; fi
}

print_client_access_instructions() {
    local value fingerprint
    printf '\nOSCAR client URLs covered by this certificate:\n'
    for value in "${resolved_tls_sans[@]}"; do
        printf '  https://%s:%s/\n' "$(tls_url_host "$value")" "$port_value"
    done
    local trust_cert_file='server.crt'
    if [[ $tls_mode == self-signed ]]; then
        if [[ -f $script_dir/tls/local-ca.crt && ! -L $script_dir/tls/local-ca.crt ]]; then
            trust_cert_file='local-ca.crt'
            printf 'LAN/Tailscale clients must trust the local Root CA certificate: %s\n' "$script_dir/tls/local-ca.crt"
        else
            printf 'LAN/Tailscale clients must trust the public certificate: %s\n' "$script_dir/tls/server.crt"
        fi
    else
        printf 'LAN/Tailscale clients must trust the imported certificate issuer chain presented by: %s\n' "$script_dir/tls/server.crt"
    fi
    fingerprint=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 0:0 --entrypoint openssl --volume "$script_dir/tls:/tls:ro" "$(oscar_image)" \
        x509 -in "/tls/$trust_cert_file" -noout -fingerprint -sha256)
    printf 'Verify before trusting: %s\n' "$fingerprint"
    if [[ $trust_cert_file == 'local-ca.crt' ]]; then
        printf 'Copy only local-ca.crt to clients; never copy tls/local-ca.key or tls/server.key.\n'
    else
        printf 'Copy only server.crt to clients; never copy tls/server.key.\n'
    fi
    printf 'DNS names must resolve to this host on each client. Direct IP URLs require that IP in the list above.\n'
    printf 'The gateway listens on host interfaces. Permit inbound TCP %s only from approved LAN/Tailscale clients; permit TCP 80 only when the hostname redirect is required.\n' "$port_value"
}

set_env_value() {
    local name=$1 value=$2 env_file="$script_dir/.env" source_file="$script_dir/.env.example" temp_file
    [[ -f $env_file ]] && source_file=$env_file
    temp_file=$(mktemp "$script_dir/.env.tmp.XXXXXX")
    awk -v name="$name" -v value="$value" -F= '
        BEGIN { found=0 }
        $1 == name { print name "=" value; found=1; next }
        { print }
        END { if (!found) print name "=" value }
    ' "$source_file" >"$temp_file"
    chmod 600 "$temp_file"
    mv -f "$temp_file" "$env_file"
}

get_env_value() {
    local name=$1 env_file="$script_dir/.env"
    [[ -f $env_file ]] || return 0
    awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$env_file"
}

valid_backup_mode() { [[ $1 == disabled || $1 == single ]]; }

configured_backup_mode() {
    local mode
    mode=$(get_env_value OSCAR_BACKUP_MODE)
    valid_backup_mode "$mode" || fail 'OSCAR_BACKUP_MODE must be exactly disabled or single.'
    printf '%s' "$mode"
}

normalize_backup_mode_for_upgrade() {
    local env_file="$script_dir/.env" count mode
    count=$(awk -F= '$1 == "OSCAR_BACKUP_MODE" { count++ } END { print count+0 }' "$env_file")
    if ((count == 0)); then
        # Every release before this setting continuously prepared backup/WAL
        # storage. Preserve that operator capability on upgrade; only fresh
        # installations default to disabled.
        set_env_value OSCAR_BACKUP_MODE single
        printf 'Preserved the legacy backup policy as OSCAR_BACKUP_MODE=single.\n'
        return
    fi
    ((count == 1)) || fail 'Upgrade source .env contains duplicate OSCAR_BACKUP_MODE bindings.'
    mode=$(get_env_value OSCAR_BACKUP_MODE)
    valid_backup_mode "$mode" || fail 'OSCAR_BACKUP_MODE must be exactly disabled or single.'
}

require_unique_literal_environment_keys() {
    local env_file="$script_dir/.env" name count value mode required
    [[ -f $env_file && ! -L $env_file ]] || fail 'Deployment .env must be a regular, non-symlink file.'
    mode=$(configured_backup_mode)
    for name in OSCAR_VERSION OSCAR_DEPLOYMENT_ID OSCAR_ARCHIVE_DIR OSCAR_BACKUP_MODE OSCAR_BACKUP_DIR OSCAR_WAL_ARCHIVE_DIR; do
        count=$(awk -F= -v name="$name" '$1 == name { count++ } END { print count+0 }' "$env_file")
        required=false
        case $name in
            OSCAR_VERSION|OSCAR_DEPLOYMENT_ID|OSCAR_ARCHIVE_DIR|OSCAR_BACKUP_MODE) required=true ;;
            OSCAR_BACKUP_DIR) [[ $mode == single ]] && required=true ;;
        esac
        if $required; then
            ((count == 1)) || fail "Deployment .env must contain exactly one literal $name binding."
        else
            ((count <= 1)) || fail "Deployment .env contains duplicate optional $name bindings."
            ((count == 1)) || continue
        fi
        value=$(get_env_value "$name")
        [[ -n $value && $value != *'$'* && $value != *'#'* && $value != *\"* && $value != *\'* &&
           $value != *[[:space:]]* ]] || fail "Deployment .env contains a Compose-interpreted or nonliteral $name value."
        [[ $name != OSCAR_BACKUP_MODE ]] || valid_backup_mode "$value" ||
            fail 'OSCAR_BACKUP_MODE must be exactly disabled or single.'
    done
}

# A pre-3.11.0 deployment legitimately has no deployment identity or external
# storage-root bindings yet.  Validate everything that is present without
# making the documented one-time adoption path depend on the new schema.  The
# fully normalized environment is subjected to the strict validator later.
require_upgrade_environment_keys() {
    local env_file="$script_dir/.env" name count value
    [[ -f $env_file && ! -L $env_file ]] || fail 'Deployment .env must be a regular, non-symlink file.'
    for name in OSCAR_VERSION OSCAR_DEPLOYMENT_ID OSCAR_ARCHIVE_DIR OSCAR_BACKUP_MODE OSCAR_BACKUP_DIR OSCAR_WAL_ARCHIVE_DIR; do
        count=$(awk -F= -v name="$name" '$1 == name { count++ } END { print count+0 }' "$env_file")
        if [[ $name == OSCAR_VERSION ]]; then
            ((count == 1)) || fail 'Upgrade source .env must contain exactly one literal OSCAR_VERSION binding.'
        else
            ((count <= 1)) || fail "Upgrade source .env contains duplicate $name bindings."
        fi
        if ((count == 1)); then
            value=$(get_env_value "$name")
            [[ -n $value && $value != *'$'* && $value != *'#'* && $value != *\"* && $value != *\'* &&
               $value != *[[:space:]]* ]] || fail "Upgrade source .env contains a Compose-interpreted or nonliteral $name value."
            [[ $name != OSCAR_BACKUP_MODE ]] || valid_backup_mode "$value" ||
                fail 'OSCAR_BACKUP_MODE must be exactly disabled or single.'
        fi
    done
}

require_managed_environment_bindings() {
    local name value mode
    require_unique_literal_environment_keys
    require_canonical_credential_bindings
    mode=$(configured_backup_mode)
    for name in OSCAR_ARCHIVE_DIR; do
        value=$(get_env_value "$name")
        [[ $value == /* ]] || fail "$name must be an absolute stable storage-root path."
    done
    if [[ $mode == single ]]; then
        value=$(get_env_value OSCAR_BACKUP_DIR)
        [[ $value == /* ]] || fail 'OSCAR_BACKUP_DIR must be an absolute stable storage-root path.'
    fi
    value=$(get_env_value OSCAR_WAL_ARCHIVE_DIR)
    [[ -z $value || $value == /* ]] || fail 'A preserved OSCAR_WAL_ARCHIVE_DIR must be an absolute path.'
}

assert_upgrade_source_version_supported() {
    local source_version target_version major
    source_version=$(get_env_value OSCAR_VERSION)
    target_version=$(release_version)
    if [[ $source_version == local && $target_version == local ]]; then
        return 0
    fi
    if [[ $source_version =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9A-Za-z.-]+)?$ ]]; then
        major=$((10#${BASH_REMATCH[1]}))
        if ((major >= 4)); then
            return 0
        fi
    fi
    fail "In-place upgrades to OSCAR $target_version require an existing OSCAR 4.0.0 or newer deployment (found ${source_version:-missing}). Pre-4.0 pilot installations must perform a fresh OSCAR 4.0.0 install ('oscar init'); all future 4.x and 5.x upgrades are supported in place."
}

require_canonical_credential_bindings() {
    local name expected value count env_file="$script_dir/.env" mode
    [[ -f $env_file && ! -L $env_file ]] || fail 'Deployment .env must be a regular file.'
    mode=$(configured_backup_mode)
    while IFS=: read -r name expected; do
        [[ $name != OSCAR_BACKUP_KEY_FILE || $mode == single ]] || continue
        count=$(awk -F= -v name="$name" '$1 == name { count++ } END { print count+0 }' "$env_file")
        value=$(get_env_value "$name")
        [[ $count == 1 && $value == "$expected" ]] ||
            fail "$name must use the canonical supported binding $expected. Custom credential paths are not supported."
    done <<'EOF'
OSCAR_SECRETS_DIR:./secrets
OSCAR_TLS_DIR:./tls
OSCAR_BACKUP_KEY_FILE:./secrets/backup-key.txt
EOF
}

configure_storage_paths() {
    # Storage must outlive a versioned release directory. Persist absolute
    # sibling paths in .env so copying .env into a clean release cannot silently
    # attach empty archive/backup directories.
    local parent stable_root name suffix value sibling_default
    parent=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
    stable_root="$parent/oscar-storage"
    while IFS=: read -r name suffix; do
        [[ $name != OSCAR_BACKUP_DIR || $(configured_backup_mode) == single ]] || continue
        value=$(get_env_value "$name")
        sibling_default="../oscar-storage/$suffix"
        if [[ -z $value || $value == "$sibling_default" ]]; then
            set_env_value "$name" "$stable_root/$suffix"
        elif [[ $value == /* ]]; then
            # The storage CLI performs the strict normalized-path,
            # overlap, and symlink-component checks before creating it.
            set_env_value "$name" "$value"
        else
            fail "$name must be an absolute path. Relative custom storage paths cannot be relocated safely during an upgrade: $value"
        fi
    done <<'EOF'
OSCAR_ARCHIVE_DIR:archive
OSCAR_BACKUP_DIR:backups
EOF
}

valid_deployment_id() {
    [[ $1 =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

volume_deployment_label() {
    local label
    label=$(docker volume inspect --format '{{ index .Labels "com.botts.oscar.deployment-id" }}' "$1" 2>/dev/null || true)
    [[ $label == '<no value>' ]] && label=''
    printf '%s' "$label"
}

ensure_deployment_id() {
    local deployment_id hex
    deployment_id=$(get_env_value OSCAR_DEPLOYMENT_ID)
    if [[ -z $deployment_id ]]; then
        hex=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
        deployment_id="${hex:0:8}-${hex:8:4}-4${hex:13:3}-8${hex:17:3}-${hex:20:12}"
        set_env_value OSCAR_DEPLOYMENT_ID "$deployment_id"
    fi
    valid_deployment_id "$deployment_id" ||
        fail 'OSCAR_DEPLOYMENT_ID in .env is missing or invalid.'
    printf '%s' "$deployment_id"
}

write_init_receipt() {
    local deployment_id=$1 state=$2 receipt="$script_dir/.oscar-init-state" temporary
    temporary=$(mktemp "$script_dir/.oscar-init-state.tmp.XXXXXX")
    {
        printf 'format=oscar-init-state\n'
        printf 'version=1\n'
        printf 'deployment_id=%s\n' "$deployment_id"
        printf 'state=%s\n' "$state"
    } >"$temporary"
    chmod 0600 "$temporary"
    mv -f "$temporary" "$receipt"
}

read_init_receipt_value() {
    local name=$1 receipt="$script_dir/.oscar-init-state"
    [[ -f $receipt && ! -L $receipt ]] || return 0
    awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$receipt"
}

validate_init_receipt() {
    local receipt="$script_dir/.oscar-init-state" deployment_id state
    [[ -f $receipt && ! -L $receipt ]] || fail 'The OSCAR initialization receipt is missing, is not a regular file, or is a symbolic link.'
    [[ $(wc -l <"$receipt" | tr -d '[:space:]') == 4 ]] || fail 'The OSCAR initialization receipt has an invalid number of fields.'
    [[ $(grep -Fxc 'format=oscar-init-state' "$receipt") == 1 ]] || fail 'The OSCAR initialization receipt format is invalid.'
    [[ $(grep -Fxc 'version=1' "$receipt") == 1 ]] || fail 'The OSCAR initialization receipt version is invalid.'
    deployment_id=$(read_init_receipt_value deployment_id)
    state=$(read_init_receipt_value state)
    valid_deployment_id "$deployment_id" || fail 'The OSCAR initialization receipt deployment identity is invalid.'
    [[ $state == INITIALIZING || $state == COMPLETE ]] || fail 'The OSCAR initialization receipt state is invalid.'
    [[ $(grep -Ec '^deployment_id=' "$receipt") == 1 && $(grep -Ec '^state=' "$receipt") == 1 ]] ||
        fail 'The OSCAR initialization receipt contains duplicate or missing fields.'
}

assert_deployment_volume_ownership() {
    local deployment_id state_label postgres_label
    deployment_id=$(get_env_value OSCAR_DEPLOYMENT_ID)
    valid_deployment_id "$deployment_id" || fail 'OSCAR_DEPLOYMENT_ID is missing or invalid in .env.'
    docker volume inspect oscar_oscar_state >/dev/null 2>&1 || fail 'Required Docker volume is missing: oscar_oscar_state.'
    docker volume inspect oscar_postgres_data >/dev/null 2>&1 || fail 'Required Docker volume is missing: oscar_postgres_data.'
    state_label=$(volume_deployment_label oscar_oscar_state)
    postgres_label=$(volume_deployment_label oscar_postgres_data)
    if [[ $state_label == "$deployment_id" && $postgres_label == "$deployment_id" ]]; then
        return 0
    fi
    fail 'OSCAR named volumes do not match this deployment identity (missing, mixed, or foreign com.botts.oscar.deployment-id labels). Refusing to attach or mutate them.'
}

preflight_fresh_init() {
    local deployment_id receipt_id receipt_state state_exists=false volume label
    deployment_id=$(ensure_deployment_id)
    for volume in oscar_oscar_state oscar_postgres_data; do
        docker volume inspect "$volume" >/dev/null 2>&1 && state_exists=true || true
    done
    docker ps -aq --filter label=com.docker.compose.project=oscar | grep -q . && state_exists=true || true

    receipt_id=$(read_init_receipt_value deployment_id)
    receipt_state=$(read_init_receipt_value state)
    if [[ -n $receipt_id || -n $receipt_state ]]; then
        validate_init_receipt
        [[ $receipt_id == "$deployment_id" ]] ||
            fail 'The local OSCAR initialization receipt does not match .env.'
    elif $state_exists; then
        fail 'Existing Docker state for project oscar was found, but this directory did not initialize it. Use upgrade to retain that deployment. On an explicitly disposable test host, stop OSCAR and remove the old oscar project volumes before init.'
    else
        write_init_receipt "$deployment_id" INITIALIZING
        receipt_state=INITIALIZING
    fi

    if [[ $receipt_state == COMPLETE ]]; then
        for volume in oscar_oscar_state oscar_postgres_data; do
            docker volume inspect "$volume" >/dev/null 2>&1 ||
                fail "Initialized OSCAR volume is missing: $volume. Refusing to replace it silently."
        done
    fi
    for volume in oscar_oscar_state oscar_postgres_data; do
        if docker volume inspect "$volume" >/dev/null 2>&1; then
            label=$(volume_deployment_label "$volume")
            [[ $label == "$deployment_id" ]] ||
                fail "Docker volume $volume belongs to another or unlabelled deployment. Use upgrade, or explicitly reset this disposable test deployment."
        fi
    done
    printf '%s' "$deployment_id"
}

ensure_fresh_init_volumes() {
    local deployment_id receipt_id receipt_state volume label
    validate_init_receipt
    deployment_id=$(ensure_deployment_id)
    receipt_id=$(read_init_receipt_value deployment_id)
    receipt_state=$(read_init_receipt_value state)
    [[ $receipt_id == "$deployment_id" ]] || fail 'The OSCAR initialization receipt does not match .env.'
    [[ $receipt_state == INITIALIZING || $receipt_state == COMPLETE ]] ||
        fail 'The OSCAR initialization receipt state is invalid.'
    if [[ $receipt_state == INITIALIZING && $(id -u) -eq 0 ]] && command -v systemctl >/dev/null 2>&1; then
        # Stop any lingering host bridge timers from a prior installation before
        # creating fresh oscar_oscar_state so background pollers cannot create
        # root-owned .moduledata paths before Docker's first-mount UID 10001 copy-up.
        systemctl --no-ask-password stop \
            oscar-sandbox-agent.timer oscar-sandbox-agent.service \
            oscar-update-agent.timer oscar-update-agent.service \
            oscar-host-admin-agent.timer oscar-host-admin-agent.service \
            oscar-usb-backup-status.timer oscar-usb-backup-status.service \
            oscar-usb-backup-agent.service \
            oscar-continual-backup.timer oscar-continual-backup.service >/dev/null 2>&1 || true
    fi
    for volume in oscar_oscar_state oscar_postgres_data; do
        if ! docker volume inspect "$volume" >/dev/null 2>&1; then
            [[ $receipt_state == INITIALIZING ]] ||
                fail "Initialized OSCAR volume is missing: $volume. Refusing to replace it silently."
            docker volume create --label "com.botts.oscar.deployment-id=$deployment_id" "$volume" >/dev/null
        fi
        label=$(volume_deployment_label "$volume")
        [[ $label == "$deployment_id" ]] ||
            fail "Docker volume $volume does not belong to this OSCAR initialization."
    done
}

random_password() { head -c 32 /dev/urandom | base64 | tr -d '\r\n'; }

read_admin_password() {
    if [[ -n ${OSCAR_SETUP_ADMIN_PASSWORD:-} ]]; then
        ((${#OSCAR_SETUP_ADMIN_PASSWORD} >= 14)) || fail 'OSCAR_SETUP_ADMIN_PASSWORD must contain at least 14 characters.'
        printf '%s' "$OSCAR_SETUP_ADMIN_PASSWORD"
        return
    fi
    $non_interactive && fail 'Set OSCAR_SETUP_ADMIN_PASSWORD for non-interactive initialization.'
    local first second
    while true; do
        read -r -s -p 'Initial OSCAR administrator password: ' first || fail 'Aborted while reading administrator password (EOF). Pass --non-interactive with OSCAR_SETUP_ADMIN_PASSWORD for automated setup.'
        printf '\n' >&2
        read -r -s -p 'Confirm administrator password: ' second || fail 'Aborted while reading administrator password confirmation (EOF). Pass --non-interactive with OSCAR_SETUP_ADMIN_PASSWORD for automated setup.'
        printf '\n' >&2
        ((${#first} >= 14)) || { printf 'Use at least 14 characters.\n' >&2; continue; }
        [[ $first == "$second" ]] || { printf 'Passwords do not match.\n' >&2; continue; }
        printf '%s' "$first"
        return
    done
}

write_secret() {
    local path=$1 value=$2
    if [[ ! -e $path && ! -L $path ]]; then
        (set -C; umask 077; printf '%s' "$value" >"$path") || fail "Could not create secret without replacing an existing path: $path"
    fi
}

# write_secret never replaces an existing file, so it cannot scrub the bootstrap password.
# Overwrite in place rather than rename: the running oscar container bind-mounts this file.
consume_bootstrap_admin_secret() {
    local path="$script_dir/secrets/oscar-admin-password.txt"
    [[ -f $path && ! -L $path ]] || fail "Deployment credential file is unsafe: $path"
    printf '%s' '# CONSUMED_AT_INIT: Initial bootstrap password hashed into OSCAR state; manage accounts in OSCAR Viewer -> Users & Access.' >"$path"
}

assert_safe_creatable_directory_path() {
    local value=$1 remainder=${1#/} current='' component
    IFS='/' read -r -a components <<<"$remainder"
    for component in "${components[@]}"; do
        [[ -n $component ]] || continue
        current="$current/$component"
        [[ ! -L $current ]] || fail "Privileged deployment paths must not contain symbolic links: $current"
        if [[ -e $current ]]; then
            [[ -d $current ]] || fail "Privileged deployment path component is not a directory: $current"
        else
            return 0
        fi
    done
}

resolve_host_ipc_dir() {
    local ipc_dir
    ipc_dir=$(get_env_value OSCAR_HOST_IPC_DIR)
    if [[ -z $ipc_dir ]]; then
        printf '%s/host-ipc' "$script_dir"
    elif [[ $ipc_dir == /* ]]; then
        printf '%s' "$ipc_dir"
    else
        printf '%s/%s' "$script_dir" "$ipc_dir"
    fi
}

ensure_host_ipc_directories() {
    local ipc_root sub sub_dir
    ipc_root=$(resolve_host_ipc_dir)
    assert_safe_creatable_directory_path "$ipc_root"
    if [[ -e $ipc_root || -L $ipc_root ]]; then
        [[ -d $ipc_root && ! -L $ipc_root ]] || fail "Host IPC directory is unsafe: $ipc_root"
    fi
    mkdir -p "$ipc_root"
    [[ -d $ipc_root && ! -L $ipc_root ]] || fail "Host IPC directory is unsafe: $ipc_root"
    for sub in usb-backup-control sandbox-control host-admin-control update-control; do
        sub_dir="$ipc_root/$sub"
        if [[ -e $sub_dir || -L $sub_dir ]]; then
            [[ -d $sub_dir && ! -L $sub_dir ]] || fail "Host IPC control directory is unsafe: $sub_dir"
        fi
        mkdir -p "$sub_dir"
        [[ -d $sub_dir && ! -L $sub_dir ]] || fail "Host IPC control directory is unsafe: $sub_dir"
        if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
            chown 10001:10001 "$sub_dir"
        fi
        if [[ $sub == host-admin-control ]]; then
            chmod 0750 "$sub_dir"
        else
            chmod 0700 "$sub_dir"
        fi
    done
    if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
        chown 0:10001 "$ipc_root"
    fi
    chmod 0750 "$ipc_root"
}

ensure_deployment_storage_lock() {
    local dep_id lock_dir lock_file
    dep_id=$(get_env_value OSCAR_DEPLOYMENT_ID)
    [[ $dep_id =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || return 0
    if [[ -n ${OSCAR_STORAGE_LOCK_DIR:-} ]]; then
        lock_dir=$OSCAR_STORAGE_LOCK_DIR
    else
        case $(uname -s) in
            Linux) lock_dir=/run/lock/oscar-storage ;;
            Darwin) lock_dir=/private/var/run/oscar-storage ;;
            *) lock_dir=/var/run/oscar-storage ;;
        esac
    fi
    if [[ -e $lock_dir || -L $lock_dir ]]; then
        [[ -d $lock_dir && ! -L $lock_dir ]] || fail "Storage lock directory is unsafe: $lock_dir"
    else
        (umask 077; mkdir -p "$lock_dir") || fail "Cannot create storage lock directory: $lock_dir"
    fi
    chmod 0700 "$lock_dir"
    lock_file="$lock_dir/$dep_id.lock"
    if [[ -e $lock_file || -L $lock_file ]]; then
        [[ -f $lock_file && ! -L $lock_file ]] || fail "Storage administration lock is not a regular file: $lock_file"
    else
        (umask 077; : >"$lock_file") || fail "Cannot create storage administration lock: $lock_file"
    fi
    chmod 0600 "$lock_file"
    if [[ $(uname -s) == Linux && ${EUID:-$(id -u)} -eq 0 && -d /etc/tmpfiles.d && ! -L /etc/tmpfiles.d && -z ${OSCAR_STORAGE_LOCK_DIR:-} ]]; then
        if [[ ! -f /etc/tmpfiles.d/oscar-storage.conf ]]; then
            printf 'd /run/lock/oscar-storage 0700 root root -\n' >/etc/tmpfiles.d/oscar-storage.conf
            chmod 0644 /etc/tmpfiles.d/oscar-storage.conf
        fi
        local dep_tmpfile="/etc/tmpfiles.d/oscar-storage-${dep_id}.conf"
        if [[ ! -L $dep_tmpfile ]]; then
            printf 'f /run/lock/oscar-storage/%s.lock 0600 root root -\n' "$dep_id" >"$dep_tmpfile"
            chmod 0644 "$dep_tmpfile"
        fi
    fi
}

assert_deployment_paths_safe() {
    local directory leaf ipc_root sub
    assert_safe_creatable_directory_path "$script_dir"
    [[ -d $script_dir && ! -L $script_dir ]] || fail "Release directory is unsafe: $script_dir"
    ipc_root=$(resolve_host_ipc_dir)
    for directory in "$script_dir/secrets" "$script_dir/tls" "$script_dir/ups" "$script_dir/host-health" "$ipc_root"; do
        assert_safe_creatable_directory_path "$directory"
        if [[ -e $directory || -L $directory ]]; then
            [[ -d $directory && ! -L $directory ]] || fail "Deployment directory is unsafe: $directory"
        fi
    done
    for sub in usb-backup-control sandbox-control host-admin-control update-control; do
        directory="$ipc_root/$sub"
        if [[ -e $directory || -L $directory ]]; then
            [[ -d $directory && ! -L $directory ]] || fail "Host IPC control directory is unsafe: $directory"
        fi
    done
    for leaf in "$script_dir/.env" "$script_dir/secrets/oscar-admin-password.txt" \
        "$script_dir/secrets/oscar-db-password.txt" "$script_dir/secrets/postgres-bootstrap-password.txt" \
        "$script_dir/secrets/backup-key.txt" "$script_dir/secrets/release-signing-pubkey.pem" \
        "$script_dir/release-signing-pubkey.pem" \
        "$script_dir/tls/server.crt" "$script_dir/tls/server.key" \
        "$script_dir/tls/local-ca.crt" "$script_dir/tls/local-ca.key" \
        "$script_dir/ups/status.json" "$script_dir/host-health/status.json"; do
        if [[ -e $leaf || -L $leaf ]]; then
            [[ -f $leaf && ! -L $leaf ]] || fail "Deployment credential file is unsafe: $leaf"
        fi
    done
}

protect_deployment_files() {
    chmod 700 "$script_dir/secrets" "$script_dir/tls"
    # Compose file-backed secrets retain host file modes. The protected parent
    # prevents host traversal while 0644 lets the non-root containers read mounts.
    chmod 644 "$script_dir"/secrets/*.txt "$script_dir/tls/server.crt" "$script_dir/tls/server.key"
    if [[ -f $script_dir/tls/local-ca.crt && ! -L $script_dir/tls/local-ca.crt ]]; then
        chmod 644 "$script_dir/tls/local-ca.crt"
    fi
    # local-ca.key is host-only (never mounted into containers): enforce 0600.
    if [[ -f $script_dir/tls/local-ca.key && ! -L $script_dir/tls/local-ca.key ]]; then
        chmod 600 "$script_dir/tls/local-ca.key"
    fi
    # backup-key.txt is host-only (never mounted into containers): enforce 0600.
    if [[ -f $script_dir/secrets/backup-key.txt && ! -L $script_dir/secrets/backup-key.txt ]]; then
        chmod 600 "$script_dir/secrets/backup-key.txt"
    fi
    for pub in "$script_dir/secrets/release-signing-pubkey.pem" "$script_dir/release-signing-pubkey.pem"; do
        if [[ -f $pub && ! -L $pub ]]; then
            if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
                chown 0:0 "$pub" 2>/dev/null || true
            fi
            chmod 644 "$pub"
        fi
    done
    chmod 600 "$script_dir/.env"
}

harden_runtime_config_permissions() {
    compose ps --status running oscar 2>/dev/null | grep -q oscar || return 0
    compose exec -T oscar sh -eu -c '
        umask 077
        [ -d /var/lib/oscar/.moduledata ] && [ ! -L /var/lib/oscar/.moduledata ] && chmod 0700 /var/lib/oscar/.moduledata
        for f in /var/lib/oscar/config.json /var/lib/oscar/config.json.bak* /var/lib/oscar/config.json.tmp* /var/lib/oscar/.moduledata/oscar-identity.json*; do
            if [ -f "$f" ] && [ ! -L "$f" ]; then
                chmod 0600 "$f"
            fi
        done
    ' </dev/null >/dev/null 2>&1 || true
}

allow_docker_desktop_bind_mount_access() {
    [[ $(uname -s) == Darwin ]] || return 0
    [[ -n ${SUDO_UID:-} && -n ${SUDO_GID:-} ]] || return 0
    chown "$SUDO_UID:$SUDO_GID" "$script_dir/secrets" "$script_dir/tls"
    if [[ -d $script_dir/ups && ! -L $script_dir/ups ]]; then
        chown "$SUDO_UID:$SUDO_GID" "$script_dir/ups"
    fi
    if [[ -d $script_dir/host-health && ! -L $script_dir/host-health ]]; then
        chown "$SUDO_UID:$SUDO_GID" "$script_dir/host-health"
    fi
    local ipc_root sub
    ipc_root=$(resolve_host_ipc_dir)
    if [[ -d $ipc_root && ! -L $ipc_root ]]; then
        chown "$SUDO_UID:$SUDO_GID" "$ipc_root"
        for sub in usb-backup-control sandbox-control host-admin-control update-control; do
            if [[ -d "$ipc_root/$sub" && ! -L "$ipc_root/$sub" ]]; then
                chown "$SUDO_UID:$SUDO_GID" "$ipc_root/$sub"
            fi
        done
    fi
}

oscar_image() {
    local version=local
    if [[ -f $script_dir/.env ]]; then
        version=$(awk -F= '$1 == "OSCAR_VERSION" { print substr($0, index($0, "=") + 1); exit }' "$script_dir/.env")
        [[ -n $version ]] || version=local
    fi
    printf 'oscar:%s' "$version"
}

release_version() {
    local version
    [[ -f $script_dir/.env.example ]] || fail 'The release version file .env.example is missing.'
    version=$(awk -F= '$1 == "OSCAR_VERSION" { print substr($0, index($0, "=") + 1); exit }' "$script_dir/.env.example")
    [[ -n $version ]] || fail 'OSCAR_VERSION is missing from .env.example.'
    printf '%s' "$version"
}

container_image_exists() { docker image inspect "$1" >/dev/null 2>&1; }

required_images() {
    compose config --images | awk 'NF && !seen[$0]++'
}

assert_deployment_images_available() {
    local missing=() image
    while IFS= read -r image; do container_image_exists "$image" || missing+=("$image"); done < <(required_images)
    ((${#missing[@]} == 0)) || fail "Required container images are unavailable: ${missing[*]}. Run 'oscar init' or 'oscar upgrade'."
}

refresh_build_context_mtimes() {
    # Gradle 9 reproducible release ZIPs stamp every entry with 1980-02-01 00:00:00.
    # Docker BuildKit's incremental local context transfer (fsutil) skips sending
    # files whose (path, size, mtime, mode) match a previously cached build context,
    # even when --no-cache is passed. Refreshing regular-file mtimes before building
    # guarantees BuildKit transfers this release's exact bytes for same-size HTML/JS/JARs.
    local ctx_dir
    for ctx_dir in "$script_dir/osh-node-oscar" "$script_dir/docker" "$script_dir/postgis"; do
        [[ -d $ctx_dir && ! -L $ctx_dir ]] || continue
        find "$ctx_dir" -type f -exec touch -m -- {} +
    done
}

prepare_deployment_images() {
    local missing=() image
    if [[ -f $script_dir/offline-images.tar ]]; then
        # The archive was authenticated by assert_offline_bundle_integrity for
        # every mutating setup run. Always load it, even when matching tags
        # already exist locally: a tag alone does not bind image content to the
        # authenticated release bundle.
        heading 'Importing offline container images'
        docker load --input "$script_dir/offline-images.tar"
    else
        # Connected releases build both local contexts on every mutating init/
        # upgrade. A matching mutable pre-release tag is not proof that its
        # bytes came from this extracted release (and can otherwise leave an
        # older PostGIS restore helper paired with a newer OSCAR image).
        heading 'Building deployment images'
        refresh_build_context_mtimes
        compose build oscar postgres

        # Recheck the complete inventory after building the two local images.
        # If the pinned gateway tag is already present, pulling it again is
        # unnecessary and can make an otherwise offline-capable upgrade depend
        # on a registry credential helper. Pull only when an image is still
        # missing after the local builds have completed.
        missing=()
        while IFS= read -r image; do container_image_exists "$image" || missing+=("$image"); done < <(required_images)
        ((${#missing[@]} == 0)) || compose pull gateway
    fi

    missing=()
    while IFS= read -r image; do container_image_exists "$image" || missing+=("$image"); done < <(required_images)
    ((${#missing[@]} == 0)) || fail "Required container images are unavailable: ${missing[*]}"
}

# Inspect existing tls/server.crt and tls/server.key in one sandboxed helper run.
# Sets tls_inspect_* globals: parse_ok, origin (self-signed|ca-issued|unknown),
# expired (true|false), key_match (true|false), subject, issuer, not_after, missing_sans.
inspect_existing_tls_certificate() {
    local tls_dir=$1 image=$2
    shift 2
    local output line key val
    tls_inspect_parse_ok=false
    tls_inspect_origin='unknown'
    tls_inspect_expired=true
    tls_inspect_key_match=false
    tls_inspect_subject=''
    tls_inspect_issuer=''
    tls_inspect_not_after=''
    tls_inspect_missing_sans=''

    output=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev --workdir / --user 0:0 --entrypoint sh --volume "${tls_dir}:/tls:ro" "$image" -eu -c '
            if [ ! -f /tls/server.crt ] || [ ! -f /tls/server.key ]; then
                printf "CERT_PARSE=missing\n"
                exit 0
            fi
            if ! openssl x509 -in /tls/server.crt -noout >/dev/null 2>&1; then
                printf "CERT_PARSE=fail\n"
                exit 0
            fi
            printf "CERT_PARSE=ok\n"
            subject=$(openssl x509 -in /tls/server.crt -noout -subject -nameopt RFC2253 2>/dev/null | sed "s/^subject=[[:space:]]*//")
            issuer=$(openssl x509 -in /tls/server.crt -noout -issuer -nameopt RFC2253 2>/dev/null | sed "s/^issuer=[[:space:]]*//")
            not_after=$(openssl x509 -in /tls/server.crt -noout -enddate 2>/dev/null | sed "s/^notAfter=[[:space:]]*//")
            printf "SUBJECT=%s\n" "$subject"
            printf "ISSUER=%s\n" "$issuer"
            printf "NOT_AFTER=%s\n" "$not_after"
            # Treat any certificate with a non-empty issuer that differs from its subject
            # (including RFC 5280 SAN-only certificates with an empty Subject DN) as CA-issued.
            if [ -n "$issuer" ] && [ "$subject" = "$issuer" ]; then
                printf "ORIGIN=self-signed\n"
            elif [ -f /tls/local-ca.crt ] && openssl verify -CAfile /tls/local-ca.crt /tls/server.crt >/dev/null 2>&1; then
                printf "ORIGIN=self-signed\n"
            elif [ -n "$issuer" ]; then
                printf "ORIGIN=ca-issued\n"
            else
                printf "ORIGIN=unknown\n"
            fi
            if openssl x509 -in /tls/server.crt -noout -checkend 0 >/dev/null 2>&1; then
                printf "EXPIRED=no\n"
            else
                printf "EXPIRED=yes\n"
            fi
            if openssl x509 -in /tls/server.crt -pubkey -noout >/tmp/cert.pub 2>/dev/null &&
               openssl pkey -in /tls/server.key -pubout >/tmp/key.pub 2>/dev/null &&
               cmp -s /tmp/cert.pub /tmp/key.pub; then
                printf "KEY_MATCH=yes\n"
            else
                printf "KEY_MATCH=no\n"
            fi
            missing=""
            for san in "$@"; do
                [ -n "$san" ] || continue
                case "$san" in
                    *:*) check_flag=-checkip ;;
                    *)
                        if printf "%s" "$san" | grep -Eq "^([0-9]{1,3}\.){3}[0-9]{1,3}$"; then
                            check_flag=-checkip
                        else
                            check_flag=-checkhost
                        fi
                        ;;
                esac
                res=$(openssl x509 -in /tls/server.crt -noout "$check_flag" "$san" 2>/dev/null || true)
                case "$res" in
                    *" does match certificate") ;;
                    *)
                        if [ -z "$missing" ]; then missing=$san; else missing="$missing,$san"; fi
                        ;;
                esac
            done
            printf "MISSING_SANS=%s\n" "$missing"
        ' tls-inspect "$@") || return 1

    while IFS= read -r line; do
        key=${line%%=*}
        val=${line#*=}
        case "$key" in
            CERT_PARSE) [[ $val == ok ]] && tls_inspect_parse_ok=true ;;
            ORIGIN) tls_inspect_origin=$val ;;
            EXPIRED) [[ $val == no ]] && tls_inspect_expired=false || tls_inspect_expired=true ;;
            KEY_MATCH) [[ $val == yes ]] && tls_inspect_key_match=true || tls_inspect_key_match=false ;;
            SUBJECT) tls_inspect_subject=$val ;;
            ISSUER) tls_inspect_issuer=$val ;;
            NOT_AFTER) tls_inspect_not_after=$val ;;
            MISSING_SANS) tls_inspect_missing_sans=$val ;;
        esac
    done <<<"$output"
    return 0
}

# Capability-free uid0 helpers use a neutral workdir rather than inheriting the
# image-owned, mode-0700 OSCAR state workdir.
initialize_tls() {
    local name=$1 refresh_mode=${2:-false} should_rotate=${rotate_key:-false}
    local tls_dir="$script_dir/tls" cert="$script_dir/tls/server.crt" key="$script_dir/tls/server.key" image san_value name_check output
    local generate_tls=false
    if [[ $refresh_mode == true ]]; then
        generate_tls=true
    elif [[ (-e $cert && ! -e $key) || (! -e $cert && -e $key) ]]; then
        fail 'TLS setup is incomplete. Remove the partial certificate/key pair or provide both files.'
    fi
    image=$(oscar_image)

    if [[ $refresh_mode != true && -e $cert && -e $key && $tls_mode == 'self-signed' ]]; then
        inspect_existing_tls_certificate "$tls_dir" "$image" ||
            fail 'Could not inspect the existing TLS certificate.'
        if [[ $tls_inspect_parse_ok != true ]]; then
            if $tls_mode_explicit; then
                echo 'Existing TLS certificate is unreadable; regenerating a new 10-year self-signed certificate per explicit --tls-mode self-signed.'
                rm -f "$cert" "$key"
                generate_tls=true
            else
                fail 'Existing TLS certificate could not be parsed. Import a valid CA certificate (--tls-mode import --certificate FILE --private-key FILE) or pass --tls-mode self-signed explicitly to replace it.'
            fi
        elif [[ $tls_inspect_expired == true ]]; then
            if [[ $tls_inspect_origin == 'self-signed' ]]; then
                echo 'Existing self-signed TLS certificate has expired; regenerating a new 10-year certificate.'
                if [[ $should_rotate == true ]]; then
                    rm -f "$cert" "$key"
                else
                    rm -f "$cert"
                fi
                generate_tls=true
            elif $tls_mode_explicit; then
                echo 'Existing CA-issued TLS certificate has expired; replacing with a new 10-year self-signed certificate per explicit --tls-mode self-signed.'
                rm -f "$cert" "$key"
                generate_tls=true
            else
                fail "Existing CA-issued TLS certificate (issuer: ${tls_inspect_issuer:-unknown}, notAfter: ${tls_inspect_not_after:-unknown}) has expired. Refusing to replace it silently with a self-signed certificate. Renew via '--tls-mode import --certificate FILE --private-key FILE' or pass '--tls-mode self-signed' explicitly to revert."
            fi
        fi
    fi

    if [[ $generate_tls == true || ! -e $cert ]]; then
        case "$tls_mode" in
            import)
                [[ -f $certificate_path ]] || fail 'A valid --certificate PEM file is required.'
                [[ -f $private_key_path ]] || fail 'A valid --private-key PEM file is required.'
                rm -f "$tls_dir/local-ca.crt" "$tls_dir/local-ca.key"
                if [[ -f $cert && ! -L $cert ]]; then
                    cat "$certificate_path" >"$cert"
                else
                    cp "$certificate_path" "$cert"
                fi
                if [[ -f $key && ! -L $key ]]; then
                    cat "$private_key_path" >"$key"
                else
                    cp "$private_key_path" "$key"
                fi
                ;;
            self-signed)
                # RFC 5280 2-tier local PKI: generate (or reuse valid) Local Site Root CA
                # (CA:TRUE, pathlen:0) and sign a strict end-entity server leaf (CA:FALSE,
                # serverAuth) so Mozilla NSS / Firefox Enterprise Policies and OS trust stores
                # trust HTTPS without MOZILLA_PKIX_ERROR_CA_CERT_USED_AS_END_ENTITY.
                # Preserve an existing unencrypted leaf private key on planned renewal so
                # paired OSCAR-MIKE clients pinned to the leaf SPKI SHA-256 keep working;
                # rotate the leaf keypair only when --rotate-key is passed or the key is
                # missing/unreadable. Write /out/server.crt in place when present so a
                # running oscar container's /run/secrets/tls_certificate.pem bind mount
                # reflects the renewed expiry/SPKI immediately without restarting oscar.
                docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
                    --tmpfs /tmp:rw,noexec,nosuid,nodev --workdir / --user 0:0 --entrypoint sh --volume "${tls_dir}:/out" "$image" -eu -c '
                    cn=$1
                    san_ext=$2
                    rotate_leaf_key=${3:-false}
                    reuse_ca=false
                    if [ -f /out/local-ca.crt ] && [ -f /out/local-ca.key ] \
                        && openssl x509 -in /out/local-ca.crt -noout -checkend 86400 >/dev/null 2>&1 \
                        && openssl x509 -in /out/local-ca.crt -pubkey -noout >/tmp/ca.pub 2>/dev/null \
                        && openssl pkey -in /out/local-ca.key -pubout >/tmp/cakey.pub 2>/dev/null \
                        && cmp -s /tmp/ca.pub /tmp/cakey.pub; then
                        reuse_ca=true
                    fi
                    if [ "$reuse_ca" != true ]; then
                        openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 3650 \
                            -subj "/CN=OSCAR Local Root CA ($cn)" \
                            -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
                            -addext "keyUsage=critical,keyCertSign,cRLSign" \
                            -keyout /out/local-ca.key -out /out/local-ca.crt
                    fi
                    reuse_leaf_key=false
                    if [ "$rotate_leaf_key" != true ] && [ -f /out/server.key ] && [ ! -L /out/server.key ] \
                        && openssl pkey -in /out/server.key -passin pass: -noout </dev/null >/dev/null 2>&1; then
                        reuse_leaf_key=true
                    fi
                    if [ "$reuse_leaf_key" = true ]; then
                        openssl req -new -key /out/server.key -sha256 -subj "/CN=$cn" \
                            -out /tmp/server.csr
                    else
                        rm -f /out/server.key
                        openssl req -newkey rsa:3072 -sha256 -nodes -subj "/CN=$cn" \
                            -keyout /out/server.key -out /tmp/server.csr
                    fi
                    cat >/tmp/leaf.ext <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=${san_ext}
EOF
                    openssl x509 -req -in /tmp/server.csr -CA /out/local-ca.crt -CAkey /out/local-ca.key \
                        -CAcreateserial -CAserial /tmp/local-ca.srl -days 3650 -sha256 \
                        -extfile /tmp/leaf.ext -out /tmp/server.crt
                    cat /tmp/server.crt >/out/server.crt
                ' tls-gen "$name" "$(tls_san_extension)" "$should_rotate"
                ;;
            *) fail "Unsupported TLS mode: $tls_mode" ;;
        esac
    fi

    # The parent directory remains mode 0700, while file-backed Compose secrets
    # must be readable by the deliberately non-root service processes.
    chmod 644 "$cert" "$key"
    if [[ -f $tls_dir/local-ca.crt && ! -L $tls_dir/local-ca.crt ]]; then
        chmod 644 "$tls_dir/local-ca.crt"
    fi
    if [[ -f $tls_dir/local-ca.key && ! -L $tls_dir/local-ca.key ]]; then
        chmod 600 "$tls_dir/local-ca.key"
    fi
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev --workdir / --user 0:0 --entrypoint sh --volume "${tls_dir}:/tls:ro" "$image" -c \
        'openssl x509 -in /tls/server.crt -pubkey -noout >/tmp/cert.pub && openssl pkey -in /tls/server.key -pubout >/tmp/key.pub && cmp -s /tmp/cert.pub /tmp/key.pub' \
        || fail 'The TLS certificate and private key are invalid or do not match.'
    for san_value in "${resolved_tls_sans[@]}"; do
        name_check=-checkhost
        is_ip_address "$san_value" && name_check=-checkip
        # openssl x509 -checkhost/-checkip reports a mismatch in its text but
        # still exits zero. Inspect the result text explicitly.
        docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
            --tmpfs /tmp:rw,noexec,nosuid,nodev --workdir / --user 0:0 --entrypoint sh --volume "${tls_dir}:/tls:ro" "$image" -eu -c '
            output=$(openssl x509 -in /tls/server.crt -noout "$1" "$2")
            printf "%s\n" "$output"
            case $output in *" does match certificate") ;; *) exit 1 ;; esac
        ' tls-name-check "$name_check" "$san_value" \
            || fail "The TLS certificate is not valid for $san_value."
    done
}

add_local_hosts_mapping() {
    local name=$1 hosts_file=/etc/hosts
    is_ip_address "$name" && return
    grep -Eq "^[[:space:]]*127\.0\.0\.1[[:space:]].*\b${name//./\\.}\b" "$hosts_file" && return
    printf '\n127.0.0.1\t%s\t# OSCAR setup\n' "$name" >>"$hosts_file"
}

sync_local_firefox_tls_policy() {
    local host=${1:-$(get_env_value OSCAR_HOSTNAME)}
    local port=${2:-$(get_env_value OSCAR_HTTPS_PORT)}
    local policies_dir=${OSCAR_FIREFOX_POLICIES_DIR:-/etc/firefox/policies}
    local local_ca_src="$script_dir/tls/local-ca.crt"
    local cert_src="$script_dir/tls/server.crt"
    local sync_system_ca=false
    if [[ -e $local_ca_src || -L $local_ca_src ]]; then
        cert_src=$local_ca_src
        if [[ -z ${OSCAR_FIREFOX_POLICIES_DIR:-} && ${EUID:-$(id -u)} -eq 0 && -d /usr/local/share/ca-certificates && ! -L /usr/local/share/ca-certificates ]]; then
            sync_system_ca=true
        fi
    fi
    local should_sync=false url_host port_suffix='' console_url admin_url rc=0

    if $sync_system_ca; then
        if [[ ! -L $cert_src && -f $cert_src ]] && command -v python3 >/dev/null 2>&1; then
            python3 - "$cert_src" <<'SYSPY' 2>/dev/null || true
import os, pathlib, secrets, stat, sys

src = pathlib.Path(sys.argv[1])
ca_dir = pathlib.Path("/usr/local/share/ca-certificates")
if src.is_symlink() or not src.is_file() or ca_dir.is_symlink() or not ca_dir.is_dir():
    sys.exit(0)
sfd = os.open(str(src), os.O_RDONLY | os.O_NOFOLLOW)
try:
    st = os.fstat(sfd)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(0)
    data = os.read(sfd, max(1, st.st_size + 1))
    while True:
        chunk = os.read(sfd, 65536)
        if not chunk:
            break
        data += chunk
finally:
    os.close(sfd)
dfd = os.open(str(ca_dir), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
tmp = f".oscar-local.crt.{secrets.token_hex(8)}.tmp"
fd = -1
try:
    try:
        dst_st = os.lstat("oscar-local.crt", dir_fd=dfd)
        if stat.S_ISLNK(dst_st.st_mode) or not stat.S_ISREG(dst_st.st_mode):
            sys.exit(0)
    except FileNotFoundError:
        pass
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=dfd)
    os.write(fd, data)
    os.fsync(fd)
    os.fchmod(fd, 0o644)
    os.close(fd)
    fd = -1
    os.replace(tmp, "oscar-local.crt", src_dir_fd=dfd, dst_dir_fd=dfd)
finally:
    if fd != -1:
        try: os.close(fd)
        except OSError: pass
    try: os.unlink(tmp, dir_fd=dfd)
    except OSError: pass
    os.close(dfd)
SYSPY
            command -v update-ca-certificates >/dev/null 2>&1 && update-ca-certificates >/dev/null 2>&1 || true
        fi
    fi

    if [[ -n ${OSCAR_FIREFOX_POLICIES_DIR:-} ]]; then
        should_sync=true
    elif [[ -f /etc/oscar/install-profile ]] && grep -Fq 'desktop' /etc/oscar/install-profile 2>/dev/null; then
        should_sync=true
    elif [[ -e /snap/firefox || -d /etc/firefox ]] || command -v firefox >/dev/null 2>&1; then
        should_sync=true
    fi
    $should_sync || return 0

    if [[ -L $cert_src || ! -f $cert_src ]]; then
        printf 'WARNING: Refusing to sync local Firefox TLS policy: %s is missing, symlinked, or not a regular file.\n' "$cert_src" >&2
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        printf 'WARNING: python3 is unavailable; skipping local Firefox TLS policy sync.\n' >&2
        return 0
    fi

    host=${host:-oscar.local}
    port=${port:-443}
    url_host=$(tls_url_host "$host")
    [[ $port == 443 ]] || port_suffix=":${port}"
    console_url="https://${url_host}${port_suffix}/"
    admin_url="https://${url_host}${port_suffix}/admin/"

    python3 - "$cert_src" "$policies_dir" "$console_url" "$admin_url" <<'PY' || rc=$?
import errno
import json
import os
import pathlib
import secrets
import stat
import sys


class SymlinkRefusal(Exception):
    pass


def open_dir_nofollow(path_obj: pathlib.Path) -> int:
    if path_obj.is_symlink():
        raise SymlinkRefusal(f"Refusing symlink directory: {path_obj}")
    return os.open(str(path_obj), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)


def atomic_write_regular(dir_fd: int, name: str, payload: bytes, mode: int, label: str) -> None:
    try:
        st = os.lstat(name, dir_fd=dir_fd)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise SymlinkRefusal(f"Refusing symlink or non-regular destination: {label}")
    except FileNotFoundError:
        pass
    tmp_name = f".{name}.{secrets.token_hex(12)}.tmp"
    fd = -1
    try:
        fd = os.open(tmp_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode, dir_fd=dir_fd)
        os.write(fd, payload)
        os.fsync(fd)
        os.fchmod(fd, mode)
        os.close(fd)
        fd = -1
        try:
            st = os.lstat(name, dir_fd=dir_fd)
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                raise SymlinkRefusal(f"Refusing symlink or non-regular destination: {label}")
        except FileNotFoundError:
            pass
        os.replace(tmp_name, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
    except Exception:
        if fd != -1:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_name, dir_fd=dir_fd)
        except OSError:
            pass
        raise


def main() -> int:
    cert_src = pathlib.Path(sys.argv[1])
    policies_dir = pathlib.Path(sys.argv[2])
    console_url = sys.argv[3]
    admin_url = sys.argv[4]

    if cert_src.is_symlink() or not cert_src.is_file():
        raise SymlinkRefusal(f"Refusing symlink or non-regular certificate source: {cert_src}")

    src_fd = os.open(str(cert_src), os.O_RDONLY | os.O_NOFOLLOW)
    try:
        st = os.fstat(src_fd)
        if not stat.S_ISREG(st.st_mode):
            raise SymlinkRefusal(f"Refusing non-regular certificate source: {cert_src}")
        cert_bytes = os.read(src_fd, max(1, st.st_size + 1))
        while True:
            chunk = os.read(src_fd, 65536)
            if not chunk:
                break
            cert_bytes += chunk
    finally:
        os.close(src_fd)

    if policies_dir.is_symlink():
        raise SymlinkRefusal(f"Refusing symlink policies directory: {policies_dir}")
    policies_dir.mkdir(parents=True, exist_ok=True, mode=0o755)
    try:
        os.chmod(policies_dir, 0o755)
    except OSError:
        pass

    pol_dfd = open_dir_nofollow(policies_dir)
    cert_dfd = -1
    try:
        certs_subdir = policies_dir / "certificates"
        if certs_subdir.is_symlink():
            raise SymlinkRefusal(f"Refusing symlink certificates directory: {certs_subdir}")
        try:
            os.mkdir("certificates", 0o755, dir_fd=pol_dfd)
        except FileExistsError:
            pass
        cert_dfd = os.open("certificates", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=pol_dfd)
        try:
            os.fchmod(cert_dfd, 0o755)
        except OSError:
            pass

        cert_dst_path = str(policies_dir / "certificates" / "oscar-local.crt")
        atomic_write_regular(cert_dfd, "oscar-local.crt", cert_bytes, 0o644, cert_dst_path)

        existing = {}
        try:
            st = os.lstat("policies.json", dir_fd=pol_dfd)
            if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
                raise SymlinkRefusal(f"Refusing symlink or non-regular destination: {policies_dir / 'policies.json'}")
            rfd = os.open("policies.json", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=pol_dfd)
            try:
                raw = os.read(rfd, 1024 * 1024)
            finally:
                os.close(rfd)
            parsed = json.loads(raw.decode("utf-8"))
            if isinstance(parsed, dict):
                existing = parsed
        except FileNotFoundError:
            pass
        except (ValueError, UnicodeDecodeError):
            existing = {}

        policies = existing.get("policies")
        if not isinstance(policies, dict):
            policies = {}
        certs_cfg = policies.get("Certificates")
        if not isinstance(certs_cfg, dict):
            certs_cfg = {}
        install_list = certs_cfg.get("Install")
        if not isinstance(install_list, list):
            install_list = []
        install_list = [item for item in install_list if isinstance(item, str) and item != cert_dst_path]
        install_list.append(cert_dst_path)
        certs_cfg["ImportEnterpriseRoots"] = True
        certs_cfg["Install"] = install_list
        policies["Certificates"] = certs_cfg
        policies["OverrideFirstRunPage"] = ""
        policies["DontCheckDefaultBrowser"] = True
        policies["DisableTelemetry"] = True
        policies["ManagedBookmarks"] = [
            {"toplevel_name": "OSCAR"},
            {"name": "OSCAR Console", "url": console_url},
            {"name": "OSCAR Admin", "url": admin_url},
        ]
        existing["policies"] = policies
        policy_bytes = (json.dumps(existing, indent=2) + "\n").encode("utf-8")
        atomic_write_regular(pol_dfd, "policies.json", policy_bytes, 0o644, str(policies_dir / "policies.json"))
    finally:
        if cert_dfd != -1:
            os.close(cert_dfd)
        os.close(pol_dfd)
    return 0


try:
    sys.exit(main())
except SymlinkRefusal as exc:
    sys.stderr.write(f"WARNING: {exc}\n")
    sys.exit(2)
except PermissionError as exc:
    sys.stderr.write(f"WARNING: Could not write local Firefox TLS policy ({exc}); skipping.\n")
    sys.exit(75)
except OSError as exc:
    if exc.errno in (errno.EACCES, errno.EPERM, errno.EROFS):
        sys.stderr.write(f"WARNING: Could not write local Firefox TLS policy ({exc}); skipping.\n")
        sys.exit(75)
    if exc.errno in (errno.ELOOP, errno.ENOTDIR):
        sys.stderr.write(f"WARNING: Refusing unsafe local Firefox TLS policy path ({exc}).\n")
        sys.exit(2)
    sys.stderr.write(f"WARNING: Local Firefox TLS policy sync failed ({exc}); skipping.\n")
    sys.exit(75)
PY
    if ((rc == 0)); then
        return 0
    elif ((rc == 75)); then
        return 0
    else
        return 1
    fi
}

base_configured() {
    local required
    for required in secrets/oscar-admin-password.txt secrets/oscar-db-password.txt secrets/postgres-bootstrap-password.txt tls/server.crt tls/server.key .env; do
        [[ -s $script_dir/$required ]] || return 1
    done
}

configured() {
    base_configured || return 1
    case $(get_env_value OSCAR_BACKUP_MODE) in
        disabled) return 0 ;;
        single) [[ -s $script_dir/secrets/backup-key.txt ]] ;;
        *) return 1 ;;
    esac
}

compose_up_has_explicit_services() {
    shift || return 1
    while (($# > 0)); do
        case "$1" in
            --) shift; (($# > 0)) && return 0 || return 1 ;;
            --pull|--wait-timeout|--timeout|-t|--scale|--exit-code-from|--attach|--no-attach)
                shift 2 || return 1
                ;;
            -*)
                shift
                ;;
            *)
                return 0
                ;;
        esac
    done
    return 1
}

compose() {
    assert_deployment_paths_safe
    require_managed_environment_bindings
    local tunnel_rp_id="" archive_dir storage_root tunnel_env
    local tunnel_enabled=false tunnel_domain="" tunnel_service="" tunnel_login_url="" tunnel_auth_key_file="" tunnel_state_dir=""
    local compose_files=(--file "$script_dir/compose.yaml")
    local compose_args=("$@")
    local extra_env=()
    archive_dir=$(get_env_value OSCAR_ARCHIVE_DIR)
    if [[ -n $archive_dir && $archive_dir == /* ]]; then
        storage_root=$(dirname "$archive_dir")
    else
        storage_root="$(CDPATH= cd -- "$script_dir/.." && pwd -P)/oscar-storage"
    fi
    tunnel_env="$storage_root/remote-access/tunnel.env"
    if [[ -f $tunnel_env ]] && awk -F= '$1 == "TUNNEL_ENABLED" { v=substr($0, index($0, "=") + 1); gsub(/\r/, "", v); if (v == "true") found=1 } END { exit !found }' "$tunnel_env"; then
        tunnel_enabled=true
        tunnel_domain=$(awk -F= '$1 == "TUNNEL_DOMAIN" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_service=$(awk -F= '$1 == "TUNNEL_SERVICE" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_login_url=$(awk -F= '$1 == "TUNNEL_LOGIN_URL" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_auth_key_file=$(awk -F= '$1 == "TUNNEL_AUTH_KEY_FILE" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_state_dir=$(awk -F= '$1 == "TUNNEL_STATE_DIR" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_rp_id=$tunnel_domain
    fi
    # Include compose.tunnel.yaml on `compose up` when Remote Access is enabled so Docker Compose
    # recognizes oscar-tunnel-1 without warning that it is an orphan, while targeting only core
    # services so tunnel startup/failure remains isolated inside oscar-remote-access.sh sync
    # and genuine unexpected orphan containers are still reported.
    if [[ $tunnel_enabled == true && ${1:-} == up && -f $script_dir/compose.tunnel.yaml && -n $tunnel_domain && -n $tunnel_service ]]; then
        [[ -n $tunnel_login_url ]] || tunnel_login_url="https://vpn.$tunnel_domain"
        [[ -n $tunnel_auth_key_file ]] || tunnel_auth_key_file="$storage_root/remote-access/tunnel-auth-key.txt"
        [[ -n $tunnel_state_dir ]] || tunnel_state_dir="$storage_root/remote-access/state"
        compose_files+=(--file "$script_dir/compose.tunnel.yaml")
        extra_env+=(
            "TUNNEL_DOMAIN=$tunnel_domain"
            "TUNNEL_SERVICE=$tunnel_service"
            "TUNNEL_LOGIN_URL=$tunnel_login_url"
            "TUNNEL_AUTH_KEY_FILE=$tunnel_auth_key_file"
            "TUNNEL_STATE_DIR=$tunnel_state_dir"
        )
        if ! compose_up_has_explicit_services "$@"; then
            compose_args+=(postgres oscar gateway)
        fi
    fi
    (
        cd "$script_dir"
        env -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u COMPOSE_ENV_FILES -u COMPOSE_PROFILES \
            -u OSCAR_VERSION -u OSCAR_DEPLOYMENT_ID -u OSCAR_ARCHIVE_DIR -u OSCAR_BACKUP_DIR \
            -u OSCAR_BACKUP_MODE -u OSCAR_WAL_ARCHIVE_DIR -u OSCAR_SECRETS_DIR -u OSCAR_TLS_DIR -u OSCAR_BACKUP_KEY_FILE \
            -u OSCAR_HTTPS_PORT -u OSCAR_TIMEZONE -u OSCAR_JAVA_OPTS -u OSCAR_POSTGIS_PLATFORM \
            -u TUNNEL_DOMAIN -u TUNNEL_SERVICE -u TUNNEL_LOGIN_URL -u TUNNEL_AUTH_KEY_FILE -u TUNNEL_STATE_DIR \
            OSCAR_WEBAUTHN_RP_ID="$tunnel_rp_id" \
            ${extra_env[@]+"${extra_env[@]}"} \
            docker compose --project-name oscar --env-file "$script_dir/.env" "${compose_files[@]}" "${compose_args[@]}"
    )
}

invoke_remote_access_subcommand() {
    if [[ ${OSCAR_STORAGE_TEST_MODE:-0} == 1 && ${OSCAR_REMOTE_ACCESS_TEST_ALLOW:-0} != 1 ]]; then
        return 0
    fi
    [[ -f $script_dir/oscar-remote-access.sh ]] || return 0
    bash "$script_dir/oscar-remote-access.sh" "$@"
}

invoke_rpm_proxy_subcommand() {
    if [[ ${OSCAR_STORAGE_TEST_MODE:-0} == 1 && ${OSCAR_RPM_PROXY_TEST_ALLOW:-0} != 1 ]]; then
        return 0
    fi
    [[ -f $script_dir/oscar-rpm-proxy.sh ]] || return 0
    bash "$script_dir/oscar-rpm-proxy.sh" "$@"
}

invoke_ups_subcommand() {
    if [[ ${OSCAR_STORAGE_TEST_MODE:-0} == 1 && ${OSCAR_UPS_TEST_ALLOW:-0} != 1 ]]; then
        return 0
    fi
    [[ -f $script_dir/oscar-ups.sh ]] || return 0
    bash "$script_dir/oscar-ups.sh" "$@"
}

invoke_host_health_subcommand() {
    if [[ ${OSCAR_STORAGE_TEST_MODE:-0} == 1 && ${OSCAR_HOST_HEALTH_TEST_ALLOW:-0} != 1 ]]; then
        return 0
    fi
    [[ -f $script_dir/oscar-host-health.sh ]] || return 0
    bash "$script_dir/oscar-host-health.sh" "$@"
}

stop_application_tier_ordered() {
    # Compose does not apply depends_on in reverse for `stop`/`restart` and a
    # multi-service stop signals every container concurrently. Keep the
    # database available while OSCAR drains its writers and completes its
    # module shutdown. The service stop_grace_period values in compose.yaml
    # remain the authoritative per-service deadlines.
    invoke_remote_access_subcommand stop-if-enabled || true
    compose stop gateway
    compose stop oscar
}

stop_deployment_ordered() {
    stop_application_tier_ordered
    compose stop postgres
}

psql_bootstrap() {
    compose exec -T postgres sh -eu -c '
        PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password)
        export PGPASSWORD
        exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis "$@"
    ' psql-wrapper "$@" </dev/null
}

ensure_storage_database_features() {
    psql_bootstrap --command 'CREATE EXTENSION IF NOT EXISTS pg_stat_statements;' >/dev/null
    local checksums
    checksums=$(psql_bootstrap --tuples-only --no-align --command 'SHOW data_checksums;' | tr -d '[:space:]')
    if [[ $checksums != on ]]; then
        printf 'WARNING: PostgreSQL data checksums are disabled. OSCAR %s enables them on fresh databases; rebuild this test/production database before relying on checksum protection.\n' "$(release_version)" >&2
    fi
}

finalize_pending_fresh_init() {
    local receipt="$script_dir/.oscar-init-state" deployment_id receipt_id receipt_state checksums expected_version image_label postgres_image postgres_label postgres_profile volume label attempt profile_ready=false
    [[ -e $receipt ]] || return 0
    validate_init_receipt
    deployment_id=$(ensure_deployment_id)
    receipt_id=$(read_init_receipt_value deployment_id)
    receipt_state=$(read_init_receipt_value state)
    [[ $receipt_id == "$deployment_id" ]] || fail 'The OSCAR initialization receipt does not match .env.'
    [[ $receipt_state == INITIALIZING ]] || return 0

    for volume in oscar_oscar_state oscar_postgres_data; do
        docker volume inspect "$volume" >/dev/null 2>&1 || fail "Fresh initialization did not create required Docker volume: $volume"
        label=$(volume_deployment_label "$volume")
        [[ $label == "$deployment_id" ]] || fail "Docker volume $volume does not belong to this OSCAR initialization."
    done

    expected_version=$(release_version)
    checksums=$(psql_bootstrap --tuples-only --no-align --command 'SHOW data_checksums;' | tr -d '[:space:]')
    [[ $checksums == on ]] || fail "Fresh OSCAR $expected_version initialization requires PostgreSQL data checksums."
    compose exec -T postgres sh -eu -c '
        expected_version=$1
        marker="${PGDATA:?PGDATA is required}/.oscar-data-checksum-init"
        test -f "$marker" && test ! -L "$marker"
        test "$(wc -l <"$marker" | tr -d "[:space:]")" = 4
        test "$(grep -Fxc format=oscar-storage-profile "$marker")" = 1
        test "$(grep -Fxc "version=$expected_version" "$marker")" = 1
        test "$(grep -Fxc data_checksums=on "$marker")" = 1
        test "$(grep -Ec "^initialized_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$" "$marker")" = 1
    ' profile-check "$expected_version" </dev/null || fail "The PostgreSQL volume is not marked as a complete OSCAR $expected_version storage profile."
    # The HTTP health endpoint can become ready while SensorHub is completing
    # its first durable configuration save. Treat that short interval as
    # startup, while retaining a strict bounded failure for the wrong profile.
    for attempt in {1..30}; do
        if compose exec -T oscar sh -eu -c '
            config=/var/lib/oscar/config.json
            test -f "$config" && test ! -L "$config"
            grep -Fq "\"objClass\": \"com.botts.impl.service.dailyfile.DailyFileJournalServiceConfig\"" "$config"
            grep -Fq "\"objClass\": \"org.sensorhub.impl.datastore.postgis.database.OscarTieredObsSystemDatabaseConfig\"" "$config"
            grep -Fq "\"frameRetentionCount\": 5" "$config"
        ' </dev/null >/dev/null 2>&1; then
            profile_ready=true
            break
        fi
        ((attempt < 30)) && sleep 1
    done
    $profile_ready || fail "The saved OSCAR configuration does not contain the complete $expected_version storage profile after 30 seconds."
    image_label=$(docker image inspect "$(oscar_image)" --format '{{ index .Config.Labels "org.opencontainers.image.version" }}' 2>/dev/null || true)
    [[ $image_label == "$expected_version" ]] || fail "The selected OSCAR image is not labeled $expected_version (received: ${image_label:-missing})."
    postgres_image=$(compose config --images | awk '/(^|\/)oscar-postgis:/ { print; exit }')
    [[ -n $postgres_image ]] || fail 'The Compose model does not identify the OSCAR PostGIS image.'
    postgres_label=$(docker image inspect "$postgres_image" --format '{{ index .Config.Labels "org.opencontainers.image.version" }}' 2>/dev/null || true)
    postgres_profile=$(docker image inspect "$postgres_image" --format '{{ index .Config.Labels "com.botts.oscar.storage-profile" }}' 2>/dev/null || true)
    [[ $postgres_label == "$expected_version" && $postgres_profile == "$expected_version" ]] ||
        fail "The selected PostGIS image does not carry the OSCAR $expected_version storage-profile labels."
    write_init_receipt "$deployment_id" COMPLETE
}

export_site_reference() {
    local fmt lang ts_compact target_path target_parent tmp_out ver image_ref
    fmt=$(printf '%s' "$site_reference_format" | tr '[:upper:]' '[:lower:]')
    [[ $fmt == html || $fmt == json ]] || fail '--format must be html or json.'
    lang=${site_reference_lang:-en}
    [[ $lang =~ ^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$ ]] || fail "Invalid --lang code: $lang"

    require_docker
    configured || fail 'Run init before exporting the Site Architecture & Network Reference.'
    assert_deployment_paths_safe

    image_ref=$(oscar_image)
    container_image_exists "$image_ref" || fail "Required OSCAR image is not available locally: $image_ref"
    ver=$(release_version 2>/dev/null || echo '')

    ts_compact=$(date -u +%Y%m%dT%H%M%SZ)
    if [[ -z $support_output_path ]]; then
        local default_dir
        default_dir=$(dirname "$script_dir")
        if [[ -z $default_dir || $default_dir == / || ! -w $default_dir ]]; then
            default_dir=${TMPDIR:-/tmp}
        fi
        target_path="${default_dir%/}/oscar-site-reference-${lang}-${ts_compact}.${fmt}"
    elif [[ -d $support_output_path ]]; then
        target_path="${support_output_path%/}/oscar-site-reference-${lang}-${ts_compact}.${fmt}"
    else
        target_path=$support_output_path
    fi
    target_parent=$(dirname "$target_path")
    mkdir -p "$target_parent"
    target_parent=$(CDPATH= cd -- "$target_parent" && pwd -P)
    target_path="$target_parent/$(basename "$target_path")"
    if [[ -f $script_dir/SHA256SUMS && ( $target_path == "$script_dir"/* || $target_path == "$script_dir" ) ]]; then
        fail 'Choose an --output path outside the offline bundle directory so SHA256SUMS verification remains intact.'
    fi
    [[ ! -L $target_path ]] || fail "Site reference output path must not be a symlink: $target_path"

    heading 'Generating zero-secret Site Architecture & Network Reference'

    local -a docker_args=(
        run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges
        --tmpfs /tmp:rw,noexec,nosuid,nodev
        --workdir /tmp
        --entrypoint java
        --volume oscar_oscar_state:/var/lib/oscar:ro
    )
    local -a cli_args=(
        -Xms32m -Xmx256m -Djava.io.tmpdir=/tmp
        -cp '/opt/oscar/lib/*'
        com.botts.impl.service.oscar.admin.siteref.SiteReferenceCli
        --config /var/lib/oscar/config.json
        --format "$fmt"
        --lang "$lang"
    )
    if [[ -n $ver ]]; then
        cli_args+=(--version "$ver")
    fi
    if [[ -d $script_dir/host-health && ! -L $script_dir/host-health ]]; then
        docker_args+=(--volume "$script_dir/host-health:/run/oscar-host-health:ro")
        cli_args+=(--host-health /run/oscar-host-health/status.json)
    fi
    if [[ -d $script_dir/ups && ! -L $script_dir/ups ]]; then
        docker_args+=(--volume "$script_dir/ups:/run/oscar-ups:ro")
        cli_args+=(--ups-status /run/oscar-ups/status.json)
    fi
    if [[ -f $script_dir/tls/server.crt && ! -L $script_dir/tls/server.crt ]]; then
        docker_args+=(--volume "$script_dir/tls/server.crt:/tls/server.crt:ro")
        cli_args+=(--tls-cert /tls/server.crt)
    fi

    tmp_out=$(mktemp "${target_parent}/.oscar-site-reference.XXXXXX")
    cleanup_site_ref_tmp() { local rc=$?; set +e; [[ -z ${tmp_out:-} ]] || rm -f -- "$tmp_out"; return "$rc"; }
    trap cleanup_site_ref_tmp EXIT

    docker "${docker_args[@]}" "$image_ref" "${cli_args[@]}" >"$tmp_out" ||
        fail 'Zero-secret Site Architecture & Network Reference generation failed.'
    [[ -s $tmp_out ]] || fail 'Site Architecture & Network Reference output was empty.'
    chmod 0644 "$tmp_out"
    mv -f -- "$tmp_out" "$target_path"
    tmp_out=''
    trap - EXIT

    printf 'Site Architecture & Network Reference written to: %s\n' "$target_path"
    printf 'Redaction status: verified zero secrets (credentials, passwords, tokens, private keys, and RTSP userinfo excluded).\n'
}

export_host_support_bundle() {
    local effective_tail=$log_tail ts_compact generated_at target_zip target_parent stage_dir raw_dir helper_image container_ids cid cname
    $log_tail_explicit || effective_tail=2500
    [[ $effective_tail =~ ^[0-9]+$ ]] && ((effective_tail >= 1 && effective_tail <= 10000)) ||
        fail '--tail must be between 1 and 10000.'
    command -v python3 >/dev/null 2>&1 || fail 'python3 is required to package and redact the host support bundle.'

    ts_compact=$(date -u +%Y%m%dT%H%M%SZ)
    generated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [[ -z $support_output_path ]]; then
        local default_dir
        default_dir=$(dirname "$script_dir")
        if [[ -z $default_dir || $default_dir == / || ! -w $default_dir ]]; then
            default_dir=${TMPDIR:-/tmp}
        fi
        target_zip="${default_dir%/}/oscar-host-support-${ts_compact}.zip"
    elif [[ -d $support_output_path ]]; then
        target_zip="${support_output_path%/}/oscar-host-support-${ts_compact}.zip"
    else
        target_zip=$support_output_path
    fi
    target_parent=$(dirname "$target_zip")
    mkdir -p "$target_parent"
    target_parent=$(CDPATH= cd -- "$target_parent" && pwd -P)
    target_zip="$target_parent/$(basename "$target_zip")"
    if [[ -f $script_dir/SHA256SUMS && ( $target_zip == "$script_dir"/* || $target_zip == "$script_dir" ) ]]; then
        fail 'Choose an --output path outside the offline bundle directory so SHA256SUMS verification remains intact.'
    fi
    [[ ! -L $target_zip ]] || fail "Support bundle output path must not be a symlink: $target_zip"

    stage_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-support-bundle.XXXXXX")
    raw_dir="$stage_dir/raw"
    mkdir -p "$raw_dir/host" "$raw_dir/docker" "$raw_dir/logs" "$raw_dir/volume/module-logs" "$raw_dir/tls" "$raw_dir/archive" "$raw_dir/ups" "$raw_dir/host-health"
    cleanup_support_stage() { local rc=$?; set +e; trap '' HUP INT TERM; [[ -z ${stage_dir:-} ]] || rm -rf -- "$stage_dir"; return "$rc"; }
    trap cleanup_support_stage EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    heading 'Collecting OSCAR host support bundle'

    {
        printf 'Generated (UTC): %s\n' "$generated_at"
        printf 'Release directory: %s\n' "$script_dir"
        printf 'Release version (.env.example): %s\n' "$(release_version 2>/dev/null || echo unknown)"
        printf 'Effective user: id=%s sudo_user=%s\n' "$(id -u)" "${SUDO_USER:-none}"
        printf '\n--- uname -a ---\n'
        uname -a 2>&1 || true
        if [[ -r /etc/os-release ]]; then
            printf '\n--- /etc/os-release ---\n'
            cat /etc/os-release 2>&1 || true
        fi
        printf '\n--- uptime ---\n'
        uptime 2>&1 || true
        if command -v free >/dev/null 2>&1; then
            printf '\n--- free -h ---\n'
            free -h 2>&1 || true
        fi
        printf '\n--- df -h ---\n'
        df -h 2>&1 || true
        if command -v docker >/dev/null 2>&1; then
            printf '\n--- docker version ---\n'
            docker version 2>&1 || true
            printf '\n--- docker compose version ---\n'
            docker compose version 2>&1 || true
        else
            printf '\nDocker CLI: not installed\n'
        fi
    } >"$raw_dir/host/system-info.txt"

    if [[ -r $script_dir/.env && ! -L $script_dir/.env ]]; then
        cp "$script_dir/.env" "$raw_dir/host/env.raw" 2>/dev/null || true
    fi
    if [[ -r $script_dir/.oscar-init-state && ! -L $script_dir/.oscar-init-state ]]; then
        cp "$script_dir/.oscar-init-state" "$raw_dir/host/init-state.txt" 2>/dev/null || true
    fi
    if [[ -f $script_dir/ups/status.json && ! -L $script_dir/ups/status.json && -r $script_dir/ups/status.json ]]; then
        cp "$script_dir/ups/status.json" "$raw_dir/ups/status.json" 2>/dev/null || true
    fi
    if [[ -f $script_dir/host-health/status.json && ! -L $script_dir/host-health/status.json && -r $script_dir/host-health/status.json ]]; then
        cp "$script_dir/host-health/status.json" "$raw_dir/host-health/status.json" 2>/dev/null || true
    fi

    if [[ -r $script_dir/tls/server.crt && ! -L $script_dir/tls/server.crt ]]; then
        if command -v openssl >/dev/null 2>&1; then
            openssl x509 -in "$script_dir/tls/server.crt" -noout -subject -issuer -dates -fingerprint -sha256 -ext subjectAltName \
                >"$raw_dir/tls/certificate-info.txt" 2>&1 || true
        elif docker_ready && container_image_exists "$(oscar_image)"; then
            docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
                --workdir / --user 0:0 --entrypoint openssl --volume "$script_dir/tls:/tls:ro" "$(oscar_image)" \
                x509 -in /tls/server.crt -noout -subject -issuer -dates -fingerprint -sha256 -ext subjectAltName \
                >"$raw_dir/tls/certificate-info.txt" 2>&1 || true
        fi
    fi

    if docker_ready; then
        docker ps -a --no-trunc --filter label=com.docker.compose.project=oscar \
            >"$raw_dir/docker/compose-ps.txt" 2>&1 || true
        docker volume ls --filter name=oscar \
            >"$raw_dir/docker/volumes.txt" 2>&1 || true

        container_ids=$(docker ps -aq --filter label=com.docker.compose.project=oscar 2>/dev/null || true)
        if [[ -n $container_ids ]]; then
            # shellcheck disable=SC2086
            docker inspect $container_ids >"$raw_dir/docker/inspect.raw.json" 2>/dev/null || true
            for cid in $container_ids; do
                cname=$(docker inspect --format '{{.Name}}' "$cid" 2>/dev/null | sed 's|^/||; s|[^A-Za-z0-9._-]|_|g')
                [[ -n $cname ]] || cname=$cid
                docker logs --timestamps --tail "$effective_tail" "$cid" \
                    >"$raw_dir/logs/${cname}.log" 2>&1 || true
            done
        fi

        if docker volume inspect oscar_oscar_state >/dev/null 2>&1; then
            helper_image=$(oscar_image)
            if ! container_image_exists "$helper_image"; then
                helper_image=$(docker images --format '{{.Repository}}:{{.Tag}}' | awk '/^oscar:/ { print; exit }')
            fi
            if [[ -n $helper_image ]] && container_image_exists "$helper_image"; then
                docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
                    --workdir / --user 10001:10001 --entrypoint sh \
                    --volume oscar_oscar_state:/state:ro \
                    "$helper_image" -eu -c '
                        tail_count=$1
                        if [ -f /state/config.json ] && [ ! -L /state/config.json ]; then
                            printf "FILE:config.raw.json:"
                            head -c 4194304 /state/config.json | base64 | tr -d "\r\n"
                            printf "\n"
                        fi
                        if [ -f /state/logs/oscar.log ] && [ ! -L /state/logs/oscar.log ]; then
                            printf "FILE:oscar.log:"
                            tail -n "$tail_count" /state/logs/oscar.log | base64 | tr -d "\r\n"
                            printf "\n"
                        fi
                        if [ -d /state/.moduledata ]; then
                            count=0
                            for mod_log in /state/.moduledata/*/log.txt; do
                                [ -f "$mod_log" ] && [ ! -L "$mod_log" ] || continue
                                mod_name=$(basename "$(dirname "$mod_log")" | tr -c "A-Za-z0-9._-" "_")
                                printf "FILE:module-logs/%s.log:" "$mod_name"
                                tail -n 200 "$mod_log" | base64 | tr -d "\r\n"
                                printf "\n"
                                count=$((count + 1))
                                [ "$count" -lt 10 ] || break
                            done
                        fi
                    ' support-volume-extract "$effective_tail" >"$raw_dir/volume/extracted.b64" 2>/dev/null || true
            fi
        fi

        if [[ ${EUID:-$(id -u)} -eq 0 ]] && configured; then
            bash "$script_dir/oscar-storage.sh" archive status >"$raw_dir/archive/status.txt" 2>&1 || true
        fi
        invoke_rpm_proxy_subcommand support-snapshot "$raw_dir/rpm-proxy" || true
    fi

    python3 - "$raw_dir" "$target_zip" "$generated_at" "$(release_version 2>/dev/null || echo unknown)" "$effective_tail" <<'PY'
import base64
import json
import os
import re
import sys
import zipfile
from pathlib import Path

raw_dir = Path(sys.argv[1])
target_zip = Path(sys.argv[2])
generated_at = sys.argv[3]
release_ver = sys.argv[4]
tail_lines = int(sys.argv[5])

REDACTED = "[REDACTED]"
REDACTED_SECRET_FILE = "[REDACTED_SECRET_FILE]"
REDACTED_PRIVATE_KEY = "[REDACTED_PRIVATE_KEY]"
MAX_ZIP_BYTES = 25 * 1024 * 1024

SAFE_KEYS = {"cookiename", "keyalias", "idprovidertype", "authmethod", "securecookie"}
SECRET_FILE_KEYS = {"passwordfile", "secretfile", "privatekeyfile", "keystorepath", "truststorepath"}
SENSITIVE_EXACT = {
    "password", "passwd", "pwd", "secret", "token", "accesstoken", "access_token",
    "refreshtoken", "refresh_token", "idtoken", "id_token", "apikey", "api_key",
    "authorization", "cookie", "cookies", "set-cookie", "sessioncookie", "oscar_session",
    "jsessionid", "privatekey", "private_key", "passphrase", "credentials",
    "clientsecret", "client_secret", "keystorepassword", "truststorepassword", "hmac",
}

PEM_RE = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----")
URI_RE = re.compile(r"((?:jdbc:)?[a-zA-Z][a-zA-Z0-9+.-]*://)([^/@\s\"'<>]+)@")
AUTH_HDR_RE = re.compile(r"(?i)(\bAuthorization\s*[:=]\s*(?:Basic|Bearer|Digest|Token)\s+)([^\s,;\"']+)")
AUTH_SCHEME_RE = re.compile(r"(?i)\b(Bearer|Basic)\s+([A-Za-z0-9._~+/=-]{12,})")
COOKIE_HDR_RE = re.compile(r"(?i)(\b(?:Cookie|Set-Cookie)\s*:\s*)([A-Za-z0-9._-]+)=([^;\s\"',]+)((?:\s*;\s*[A-Za-z0-9._-]+=[^;\s\"',]+)*)")
COOKIE_PAIR_RE = re.compile(r"([A-Za-z0-9._-]+)=([^;\s\"',]+)")
SESSION_RE = re.compile(r"(?i)\b(OSCAR_SESSION|JSESSIONID)\s*=\s*([^;\s\"',]+)")
QUERY_RE = re.compile(r"(?i)([?&](?:password|passwd|pwd|token|access_token|refresh_token|api_key|apikey|secret|auth|session|sig|signature)=)([^&\s\"'#]+)")
KV_RE = re.compile(r"(?i)(\"?\b(?:password|passwd|pwd|secret|api[_-]?key|(?:(?:access|refresh|id|auth|session|csrf|api)[_-]?)?token|private[_-]?key|passphrase|db_password|admin_password)\b\"?\s*[:=]\s*)(\"[^\"]*\"|'[^']*'|[^\s,;}\]\"]+)")
EMAIL_RE = re.compile(r"\b([A-Za-z0-9._%+-])[A-Za-z0-9._%+-]*@([A-Za-z0-9.-]+\.[A-Za-z]{2,})\b")

stats = {
    "jsonFieldsRedacted": 0,
    "uriCredentialsRedacted": 0,
    "authHeadersRedacted": 0,
    "cookiesRedacted": 0,
    "querySecretsRedacted": 0,
    "keyValueSecretsRedacted": 0,
    "pemBlocksRedacted": 0,
    "emailsMasked": 0,
    "containerEnvStripped": 0,
}

def is_sensitive_key(k: str) -> bool:
    low = k.strip().lower()
    if low in SAFE_KEYS:
        return False
    if low in SENSITIVE_EXACT:
        return True
    return low.endswith(("password", "passwd", "secret", "token", "apikey", "api_key", "privatekey", "private_key", "passphrase"))

def redact_text(text: str) -> str:
    if not text:
        return ""
    out, n = PEM_RE.subn(REDACTED_PRIVATE_KEY, text)
    stats["pemBlocksRedacted"] += n
    out, n = URI_RE.subn(lambda m: f"{m.group(1)}{REDACTED}@", out)
    stats["uriCredentialsRedacted"] += n
    out, n = AUTH_HDR_RE.subn(lambda m: f"{m.group(1)}{REDACTED}", out)
    stats["authHeadersRedacted"] += n
    out, n = AUTH_SCHEME_RE.subn(lambda m: f"{m.group(1)} {REDACTED}", out)
    stats["authHeadersRedacted"] += n
    def _cookie_hdr(m):
        tail = COOKIE_PAIR_RE.sub(rf"\1={REDACTED}", m.group(4) or "")
        return f"{m.group(1)}{m.group(2)}={REDACTED}{tail}"
    out, n = COOKIE_HDR_RE.subn(_cookie_hdr, out)
    stats["cookiesRedacted"] += n
    out, n = SESSION_RE.subn(lambda m: f"{m.group(1)}={REDACTED}", out)
    stats["cookiesRedacted"] += n
    out, n = QUERY_RE.subn(lambda m: f"{m.group(1)}{REDACTED}", out)
    stats["querySecretsRedacted"] += n
    def _kv(m):
        val = m.group(2)
        if not val or val in ('""', "''") or REDACTED in val:
            return m.group(0)
        stats["keyValueSecretsRedacted"] += 1
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
            return f"{m.group(1)}{val[0]}{REDACTED}{val[0]}"
        return f"{m.group(1)}{REDACTED}"
    out = KV_RE.sub(_kv, out)
    out, n = EMAIL_RE.subn(lambda m: f"{m.group(1)}***@{m.group(2)}", out)
    stats["emailsMasked"] += n
    return out

def redact_json(node):
    if isinstance(node, list):
        return [redact_json(x) for x in node]
    if isinstance(node, dict):
        res = {}
        for k, v in node.items():
            low = k.strip().lower()
            if low in SECRET_FILE_KEYS:
                if isinstance(v, str) and v.strip():
                    stats["jsonFieldsRedacted"] += 1
                    res[k] = REDACTED_SECRET_FILE
                else:
                    res[k] = v
            elif is_sensitive_key(k):
                if v in (None, ""):
                    res[k] = v
                else:
                    stats["jsonFieldsRedacted"] += 1
                    res[k] = REDACTED
            else:
                res[k] = redact_json(v)
        return res
    if isinstance(node, str):
        return redact_text(node)
    return node

entries: dict[str, bytes] = {}
error_lines = 0
warn_lines = 0
highlights: list[str] = []

def add_text_entry(zip_path: str, text: str, scan_highlights: bool = False):
    global error_lines, warn_lines
    sanitized = redact_text(text)
    if scan_highlights:
        for line in sanitized.splitlines():
            if " ERROR " in line or line.startswith("ERROR") or "Exception:" in line or "FATAL" in line:
                error_lines += 1
                highlights.append(f"[{zip_path}] {line[:360]}")
                if len(highlights) > 30:
                    highlights.pop(0)
            elif " WARN " in line or line.startswith("WARN"):
                warn_lines += 1
                highlights.append(f"[{zip_path}] {line[:360]}")
                if len(highlights) > 30:
                    highlights.pop(0)
    entries[zip_path] = (sanitized.rstrip("\n") + "\n").encode("utf-8")

sys_info = raw_dir / "host" / "system-info.txt"
if sys_info.is_file():
    add_text_entry("host/system-info.txt", sys_info.read_text(encoding="utf-8", errors="replace"))

env_raw = raw_dir / "host" / "env.raw"
configured_ver = None
if env_raw.is_file():
    env_lines = []
    for raw_line in env_raw.read_text(encoding="utf-8", errors="replace").splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#") or "=" not in raw_line:
            env_lines.append(redact_text(raw_line))
            continue
        k, v = raw_line.split("=", 1)
        if k.strip() == "OSCAR_VERSION" and v.strip():
            configured_ver = v.strip()
        if is_sensitive_key(k) or "SECRET" in k.upper() or "KEY" in k.upper() and "BACKUP_MODE" not in k.upper():
            if v.strip():
                stats["keyValueSecretsRedacted"] += 1
                env_lines.append(f"{k}={REDACTED}")
            else:
                env_lines.append(f"{k}=")
        else:
            env_lines.append(f"{k}={redact_text(v)}")
    entries["host/env.redacted.txt"] = ("\n".join(env_lines) + "\n").encode("utf-8")

init_state = raw_dir / "host" / "init-state.txt"
if init_state.is_file():
    add_text_entry("host/init-state.txt", init_state.read_text(encoding="utf-8", errors="replace"))

cert_info = raw_dir / "tls" / "certificate-info.txt"
if cert_info.is_file():
    add_text_entry("tls/certificate-info.txt", cert_info.read_text(encoding="utf-8", errors="replace"))

for dfile in ("compose-ps.txt", "volumes.txt"):
    p = raw_dir / "docker" / dfile
    if p.is_file():
        add_text_entry(f"docker/{dfile}", p.read_text(encoding="utf-8", errors="replace"))

container_summaries = []
inspect_raw = raw_dir / "docker" / "inspect.raw.json"
if inspect_raw.is_file():
    try:
        parsed_inspect = json.loads(inspect_raw.read_text(encoding="utf-8", errors="replace"))
        sanitized_inspect = []
        for item in parsed_inspect if isinstance(parsed_inspect, list) else []:
            if not isinstance(item, dict):
                continue
            cfg = item.get("Config") or {}
            if "Env" in cfg and cfg["Env"]:
                stats["containerEnvStripped"] += len(cfg["Env"])
            state = item.get("State") or {}
            summary_obj = {
                "name": (item.get("Name") or "").lstrip("/"),
                "image": cfg.get("Image"),
                "created": item.get("Created"),
                "status": state.get("Status"),
                "running": state.get("Running"),
                "restarting": state.get("Restarting"),
                "oomKilled": state.get("OOMKilled"),
                "exitCode": state.get("ExitCode"),
                "error": redact_text(str(state.get("Error") or "")),
                "startedAt": state.get("StartedAt"),
                "finishedAt": state.get("FinishedAt"),
                "restartCount": item.get("RestartCount"),
                "health": redact_json(state.get("Health")) if state.get("Health") else None,
                "mounts": [
                    {
                        "type": m.get("Type"),
                        "name": m.get("Name"),
                        "destination": m.get("Destination"),
                        "rw": m.get("RW"),
                    }
                    for m in (item.get("Mounts") or [])
                    if isinstance(m, dict) and not str(m.get("Destination") or "").startswith("/run/secrets")
                ],
            }
            container_summaries.append(summary_obj)
            sanitized_inspect.append(summary_obj)
        entries["docker/inspect.redacted.json"] = (json.dumps(sanitized_inspect, indent=2) + "\n").encode("utf-8")
    except Exception as exc:
        add_text_entry("docker/inspect.error.txt", str(exc))

logs_dir = raw_dir / "logs"
if logs_dir.is_dir():
    for lf in sorted(logs_dir.glob("*.log")):
        add_text_entry(f"logs/{lf.name}", lf.read_text(encoding="utf-8", errors="replace"), scan_highlights=True)

vol_root = (raw_dir / "volume").resolve()
extracted_b64 = vol_root / "extracted.b64"
if extracted_b64.is_file():
    for raw_b64_line in extracted_b64.read_text(encoding="ascii", errors="ignore").splitlines():
        if not raw_b64_line.startswith("FILE:"):
            continue
        parts = raw_b64_line.split(":", 2)
        if len(parts) != 3:
            continue
        rel_name, b64_payload = parts[1], parts[2]
        dest = (vol_root / rel_name).resolve()
        if vol_root not in dest.parents and dest != vol_root:
            continue
        try:
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(base64.b64decode(b64_payload))
        except Exception:
            pass

vol_cfg = raw_dir / "volume" / "config.raw.json"
if vol_cfg.is_file():
    try:
        cfg_parsed = json.loads(vol_cfg.read_text(encoding="utf-8", errors="replace"))
        entries["volume/config.redacted.json"] = (json.dumps(redact_json(cfg_parsed), indent=2) + "\n").encode("utf-8")
    except Exception as exc:
        add_text_entry("volume/config.error.txt", str(exc))

vol_log = raw_dir / "volume" / "oscar.log"
if vol_log.is_file():
    add_text_entry("volume/oscar.log", vol_log.read_text(encoding="utf-8", errors="replace"), scan_highlights=True)

mod_logs_dir = raw_dir / "volume" / "module-logs"
if mod_logs_dir.is_dir():
    for mf in sorted(mod_logs_dir.glob("*.log")):
        add_text_entry(f"volume/module-logs/{mf.name}", mf.read_text(encoding="utf-8", errors="replace"), scan_highlights=True)

arch_status = raw_dir / "archive" / "status.txt"
if arch_status.is_file() and arch_status.stat().st_size > 0:
    add_text_entry("archive/status.txt", arch_status.read_text(encoding="utf-8", errors="replace"))

ups_status = raw_dir / "ups" / "status.json"
if ups_status.is_file() and ups_status.stat().st_size > 0:
    try:
        ups_parsed = json.loads(ups_status.read_text(encoding="utf-8", errors="replace"))
        entries["ups/status.json"] = (json.dumps(redact_json(ups_parsed), indent=2) + "\n").encode("utf-8")
    except Exception:
        add_text_entry("ups/status.json", ups_status.read_text(encoding="utf-8", errors="replace"))

host_health_status = raw_dir / "host-health" / "status.json"
if host_health_status.is_file() and host_health_status.stat().st_size > 0:
    try:
        hh_parsed = json.loads(host_health_status.read_text(encoding="utf-8", errors="replace"))
        entries["host-health/status.json"] = (json.dumps(redact_json(hh_parsed), indent=2) + "\n").encode("utf-8")
    except Exception:
        add_text_entry("host-health/status.json", host_health_status.read_text(encoding="utf-8", errors="replace"))

rpm_proxy_dir = raw_dir / "rpm-proxy"
if rpm_proxy_dir.is_dir():
    for rpf in sorted(rpm_proxy_dir.iterdir()):
        if rpf.is_file() and rpf.stat().st_size > 0:
            add_text_entry(
                f"rpm-proxy/{rpf.name}",
                rpf.read_text(encoding="utf-8", errors="replace"),
                scan_highlights=(rpf.suffix == ".log"),
            )

total_redactions = sum(stats.values())
redaction_report = {
    "schemaVersion": 1,
    "generatedAt": generated_at,
    "policy": "automatic-edge-redaction",
    "bundleSource": "host-cli",
    "neverCollected": ["secrets/*", "/run/secrets/*", "tls/*.key", ".keystore/*", "hivemq-data/*", ".moduledata/oscar-identity.json", ".moduledata/.break-glass-reset.*", "remote-access/*"],
    "counts": {**stats, "totalRedactions": total_redactions},
}
summary = {
    "schemaVersion": 1,
    "bundleType": "oscar-support-bundle",
    "bundleSource": "host-cli",
    "platform": "linux",
    "generatedAt": generated_at,
    "releaseVersion": release_ver,
    "configuredVersion": configured_ver or release_ver,
    "tailLinesRequested": tail_lines,
    "containers": container_summaries,
    "logs": {
        "errorLineCount": error_lines,
        "warnLineCount": warn_lines,
        "recentHighlights": highlights,
    },
    "redaction": {
        "applied": True,
        "totalRedactions": total_redactions,
    },
}

tmp_zip = target_zip.with_name(target_zip.name + ".tmp")
with zipfile.ZipFile(tmp_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
    zf.writestr("summary.json", json.dumps(summary, indent=2) + "\n")
    zf.writestr("redaction-report.json", json.dumps(redaction_report, indent=2) + "\n")
    for name, payload in entries.items():
        if tmp_zip.stat().st_size + len(payload) // 2 > MAX_ZIP_BYTES - 65536:
            break
        zf.writestr(name, payload)

os.chmod(tmp_zip, 0o600)
os.replace(tmp_zip, target_zip)
PY

    chmod 0600 "$target_zip"
    if [[ ${EUID:-$(id -u)} -eq 0 && -n ${SUDO_UID:-} && -n ${SUDO_GID:-} && ${SUDO_UID} != 0 ]]; then
        chown "${SUDO_UID}:${SUDO_GID}" "$target_zip" 2>/dev/null || true
    fi
    cleanup_support_stage
    trap - EXIT HUP INT TERM
    printf 'Support bundle written to: %s\n' "$target_zip"
}

case "$command_name" in
    help) usage ;;
    check)
        heading 'Prerequisite check'
        printf 'Administrator: %s\n' "$([[ ${EUID:-$(id -u)} -eq 0 ]] && echo true || echo false)"
        printf 'Docker CLI: %s\n' "$(command -v docker >/dev/null 2>&1 && echo true || echo false)"
        printf 'Docker ready: %s\n' "$(docker_ready && echo true || echo false)"
        printf 'Offline bundle: %s\n' "$([[ -f $script_dir/offline-images.tar ]] && echo true || echo false)"
        printf 'Bundle verification: %s\n' "$(offline_verification_status)"
        printf 'Configured: %s\n' "$(configured && echo true || echo false)"
        # TODO(offline-maps): add MBTiles validation/import after deployment requirements are defined.
        ;;
    verify)
        require_admin
        assert_deployment_paths_safe
        [[ -f $script_dir/SHA256SUMS ]] || fail 'SHA256SUMS is missing. This is not a complete offline bundle.'
        assert_offline_bundle_integrity true
        ;;
    init)
        require_admin
        require_supported_storage_host
        assert_deployment_paths_safe
        assert_offline_bundle_integrity
        require_docker
        if [[ -z $hostname_value ]]; then
            if $non_interactive; then fail '--hostname is required in non-interactive mode.'; fi
            read -r -p 'Hostname or IP address [oscar.local]: ' hostname_value
            hostname_value=${hostname_value:-oscar.local}
        fi
        if [[ -z $timezone_value ]]; then
            timezone_default=UTC
            if [[ -f $script_dir/.env ]]; then
                timezone_default=$(awk -F= '$1 == "OSCAR_TIMEZONE" { print substr($0, index($0, "=") + 1); exit }' "$script_dir/.env")
                timezone_default=${timezone_default:-UTC}
            fi
            if ! $non_interactive; then
                read -r -p "Local IANA timezone (e.g. America/Chicago) [$timezone_default]: " timezone_value
            fi
            timezone_value=${timezone_value:-$timezone_default}
        fi
        [[ $timezone_value =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] || fail 'Use an IANA timezone such as America/Chicago or UTC.'
        valid_hostname "$hostname_value" || fail "Invalid hostname or IP address: $hostname_value"
        resolve_tls_sans "$hostname_value"
        [[ $port_value =~ ^[0-9]+$ ]] && ((port_value >= 1 && port_value <= 65535)) || fail 'Port must be between 1 and 65535.'
        ((port_value != 80)) || fail 'Port 80 is reserved for the HTTP-to-HTTPS redirect.'
        target_backup_mode=${backup_mode_value:-disabled}
        if [[ $target_backup_mode == disabled && -n $backup_directory_value ]]; then
            fail '--backup-dir is valid only when --backup-mode single is selected.'
        fi
        if [[ $target_backup_mode == single && -z $backup_directory_value ]]; then
            fail 'Fresh single-backup mode requires --backup-dir with a safe absolute path that does not overlap the release or archive roots.'
        fi
        mkdir -p "$script_dir/secrets" "$script_dir/tls" "$script_dir/ups" "$script_dir/host-health"
        chmod 0755 "$script_dir/ups" "$script_dir/host-health"
        ensure_host_ipc_directories
        allow_docker_desktop_bind_mount_access
        set_env_value OSCAR_VERSION "$(release_version)"
        if [[ ! -f $script_dir/offline-images.tar ]]; then
            host_arch=$(uname -m 2>/dev/null || true)
            if [[ $host_arch == aarch64 || $host_arch == arm64 ]] && ! grep -Eq '^OSCAR_POSTGIS_PLATFORM=' "$script_dir/.env" 2>/dev/null; then
                set_env_value OSCAR_POSTGIS_PLATFORM linux/arm64
            elif [[ ($host_arch == aarch64 || $host_arch == arm64) && $(get_env_value OSCAR_POSTGIS_PLATFORM) == linux/amd64 && ! -e $script_dir/.oscar-init-state ]]; then
                set_env_value OSCAR_POSTGIS_PLATFORM linux/arm64
            fi
        fi
        set_env_value OSCAR_HTTPS_PORT "$port_value"
        set_env_value OSCAR_HOSTNAME "$hostname_value"
        [[ -z $backup_mode_value ]] || set_env_value OSCAR_BACKUP_MODE "$backup_mode_value"
        [[ -z $backup_directory_value ]] || set_env_value OSCAR_BACKUP_DIR "$backup_directory_value"
        require_canonical_credential_bindings
        configure_storage_paths
        preflight_fresh_init >/dev/null
        ensure_fresh_init_volumes
        require_managed_environment_bindings
        if [[ ! -e $script_dir/secrets/oscar-admin-password.txt ]]; then
            # Capture first: a failure inside "$(...)" as a command argument would be ignored and
            # leave an empty secret file that every later init run then refuses to replace.
            initial_admin_password=$(read_admin_password)
            [[ -n $initial_admin_password ]] || fail 'Initial OSCAR administrator password must not be empty.'
            write_secret "$script_dir/secrets/oscar-admin-password.txt" "$initial_admin_password"
            unset initial_admin_password
        fi
        [[ -e $script_dir/secrets/oscar-db-password.txt ]] || write_secret "$script_dir/secrets/oscar-db-password.txt" "$(random_password)"
        [[ -e $script_dir/secrets/postgres-bootstrap-password.txt ]] || write_secret "$script_dir/secrets/postgres-bootstrap-password.txt" "$(random_password)"
        if [[ $(configured_backup_mode) == single ]]; then
            [[ -e $script_dir/secrets/backup-key.txt ]] || write_secret "$script_dir/secrets/backup-key.txt" "$(random_password)$(random_password)"
        fi
        prepare_deployment_images
        docker run --rm --entrypoint test "$(oscar_image)" -f "/usr/share/zoneinfo/$timezone_value" \
            || fail "Unknown IANA timezone: $timezone_value"
        set_env_value OSCAR_TIMEZONE "$timezone_value"
        bash "$script_dir/oscar-storage.sh" prepare-directories
        ensure_deployment_storage_lock
        initialize_tls "$hostname_value"
        protect_deployment_files
        sync_local_firefox_tls_policy "$hostname_value" "$port_value" || true
        $add_hosts && add_local_hosts_mapping "$hostname_value"
        configured || fail 'Setup did not produce every required deployment file.'
        if ! $skip_start; then
            compose up --detach --no-build --pull never --wait --wait-timeout 240
            ensure_storage_database_features
            finalize_pending_fresh_init
            harden_runtime_config_permissions
            if [[ ${OSCAR_KEEP_BOOTSTRAP_SECRET:-false} != true ]]; then
                consume_bootstrap_admin_secret
                protect_deployment_files
            fi
            [[ -f "$script_dir/oscar-usb-backup.sh" ]] && bash "$script_dir/oscar-usb-backup.sh" install-agent >/dev/null 2>&1 || true
            [[ -f "$script_dir/oscar-sandbox.sh" ]] && bash "$script_dir/oscar-sandbox.sh" install-agent >/dev/null 2>&1 || true
            [[ -f "$script_dir/oscar-update.sh" ]] && bash "$script_dir/oscar-update.sh" install-agent >/dev/null 2>&1 || true
            [[ -f "$script_dir/oscar-host-admin.sh" ]] && bash "$script_dir/oscar-host-admin.sh" install-agent >/dev/null 2>&1 || true
            invoke_ups_subcommand install-agent >/dev/null 2>&1 || true
        invoke_host_health_subcommand install --quiet >/dev/null 2>&1 || true
        fi
        printf '\nOSCAR setup complete: https://%s:%s/admin/\n' "$hostname_value" "$port_value"
        print_client_access_instructions
        ;;
    start)
        require_admin; require_supported_storage_host; require_docker; configured || fail 'Run init before starting OSCAR.'
        assert_deployment_paths_safe
        mkdir -p "$script_dir/ups" "$script_dir/host-health" && chmod 0755 "$script_dir/ups" "$script_dir/host-health"
        ensure_host_ipc_directories
        ensure_deployment_storage_lock
        allow_docker_desktop_bind_mount_access
        assert_deployment_volume_ownership
        assert_deployment_images_available
        compose up --detach --no-build --pull never --wait --wait-timeout 240
        ensure_storage_database_features
        finalize_pending_fresh_init
        harden_runtime_config_permissions
        [[ -f "$script_dir/oscar-usb-backup.sh" ]] && bash "$script_dir/oscar-usb-backup.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-sandbox.sh" ]] && bash "$script_dir/oscar-sandbox.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-update.sh" ]] && bash "$script_dir/oscar-update.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-host-admin.sh" ]] && bash "$script_dir/oscar-host-admin.sh" install-agent >/dev/null 2>&1 || true
        invoke_ups_subcommand install-agent >/dev/null 2>&1 || true
        invoke_host_health_subcommand install --quiet >/dev/null 2>&1 || true
        invoke_remote_access_subcommand sync
        ;;
    stop)
        require_admin; require_docker; configured || fail 'Run init before stopping OSCAR.'
        stop_deployment_ordered
        printf 'OSCAR stopped. Persistent application and database data were retained.\n'
        ;;
    restart)
        require_admin; require_supported_storage_host; require_docker; configured || fail 'Run init before restarting OSCAR.'
        assert_deployment_paths_safe
        mkdir -p "$script_dir/ups" "$script_dir/host-health" && chmod 0755 "$script_dir/ups" "$script_dir/host-health"
        ensure_host_ipc_directories
        ensure_deployment_storage_lock
        allow_docker_desktop_bind_mount_access
        assert_deployment_volume_ownership
        assert_deployment_images_available
        stop_deployment_ordered
        compose up --detach --no-build --pull never --wait --wait-timeout 240
        ensure_storage_database_features
        finalize_pending_fresh_init
        harden_runtime_config_permissions
        [[ -f "$script_dir/oscar-usb-backup.sh" ]] && bash "$script_dir/oscar-usb-backup.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-sandbox.sh" ]] && bash "$script_dir/oscar-sandbox.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-update.sh" ]] && bash "$script_dir/oscar-update.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-host-admin.sh" ]] && bash "$script_dir/oscar-host-admin.sh" install-agent >/dev/null 2>&1 || true
        invoke_ups_subcommand install-agent >/dev/null 2>&1 || true
        invoke_host_health_subcommand install --quiet >/dev/null 2>&1 || true
        invoke_remote_access_subcommand sync
        ;;
    status)
        require_docker; compose ps
        if configured; then
            local_hostname=$(awk -F= '$1 == "OSCAR_HOSTNAME" { print substr($0, index($0, "=") + 1); exit }' "$script_dir/.env")
            local_port=$(awk -F= '$1 == "OSCAR_HTTPS_PORT" { print substr($0, index($0, "=") + 1); exit }' "$script_dir/.env")
            printf 'OSCAR URL: https://%s:%s/admin/\n' "${local_hostname:-oscar.local}" "${local_port:-443}"
            invoke_remote_access_subcommand status || true
            invoke_rpm_proxy_subcommand status || true
            invoke_ups_subcommand status || true
        fi
        ;;
    logs)
        require_docker; configured || fail 'Run init before reading OSCAR logs.'
        [[ $log_service =~ ^(all|oscar|postgres|gateway)$ ]] || fail '--service must be all, oscar, postgres, or gateway.'
        [[ $log_tail =~ ^[0-9]+$ ]] && ((log_tail >= 1 && log_tail <= 10000)) || fail '--tail must be between 1 and 10000.'
        log_args=(logs --tail "$log_tail")
        $log_follow && log_args+=(--follow)
        [[ $log_service == all ]] || log_args+=("$log_service")
        compose "${log_args[@]}"
        ;;
    support-bundle)
        export_host_support_bundle
        ;;
    site-reference)
        export_site_reference
        ;;
    refresh-tls)
        require_admin
        require_supported_storage_host
        assert_deployment_paths_safe
        require_docker
        configured || fail 'Run init before refreshing the TLS certificate.'
        if [[ (-n $certificate_path || -n $private_key_path) && $tls_mode != import ]]; then
            fail '--certificate and --private-key require --tls-mode import.'
        fi
        if $rotate_key && [[ $tls_mode == import ]]; then
            fail '--rotate-key cannot be used with --tls-mode import (provide the replacement key via --private-key).'
        fi
        if [[ -z $hostname_value ]]; then
            hostname_value=$(get_env_value OSCAR_HOSTNAME)
            hostname_value=${hostname_value:-oscar.local}
        fi
        valid_hostname "$hostname_value" || fail "Invalid hostname or IP address: $hostname_value"
        port_value=$(get_env_value OSCAR_HTTPS_PORT)
        port_value=${port_value:-443}
        resolve_tls_sans "$hostname_value"
        # Protect CA-issued certificates before mutating .env or touching tls/ files.
        if ! $tls_mode_explicit; then
            inspect_existing_tls_certificate "$script_dir/tls" "$(oscar_image)" "${resolved_tls_sans[@]}" ||
                fail 'Could not inspect the existing TLS certificate.'
            if [[ $tls_inspect_parse_ok != true ]]; then
                fail 'Existing TLS certificate could not be parsed. Import a replacement with --tls-mode import --certificate FILE --private-key FILE or pass --tls-mode self-signed explicitly.'
            fi
            if [[ $tls_inspect_origin == 'ca-issued' ]]; then
                if [[ $tls_inspect_expired == true || $tls_inspect_key_match != true ]]; then
                    ca_problems=()
                    [[ $tls_inspect_expired == true ]] && ca_problems+=("certificate is expired (notAfter: ${tls_inspect_not_after:-unknown})")
                    [[ $tls_inspect_key_match != true ]] && ca_problems+=("certificate public key does not match tls/server.key")
                    ca_problem_summary=$(IFS='; '; printf '%s' "${ca_problems[*]}")
                    fail "Existing CA-issued TLS certificate (issuer: ${tls_inspect_issuer:-unknown}) cannot be preserved because ${ca_problem_summary}. Refusing to overwrite a CA-issued certificate automatically. Renew with '--tls-mode import --certificate FILE --private-key FILE', or pass '--tls-mode self-signed' explicitly to revert to a self-signed certificate."
                fi
                printf 'Existing TLS certificate is CA-issued (issuer: %s, expires: %s); preserving it untouched.\n' \
                    "${tls_inspect_issuer:-unknown}" "${tls_inspect_not_after:-unknown}"
                if [[ -n $tls_inspect_missing_sans ]]; then
                    printf 'WARNING: Existing CA-issued TLS certificate does not cover requested SAN(s): %s\n' "$tls_inspect_missing_sans" >&2
                fi
                printf 'To replace it with a renewed CA certificate, run:\n'
                printf '  sudo ./oscar.sh refresh-tls --hostname %s --tls-mode import --certificate /path/to/fullchain.pem --private-key /path/to/privkey.pem\n' "$hostname_value"
                printf 'To intentionally revert to a self-signed certificate, pass --tls-mode self-signed explicitly.\n'
                exit 0
            fi
        fi
        tls_backup_tmp=$(mktemp -d "${TMPDIR:-/tmp}/oscar-tls-refresh.XXXXXX")
        chmod 0700 "$tls_backup_tmp"
        cp -f "$script_dir/tls/server.crt" "$tls_backup_tmp/server.crt"
        cp -f "$script_dir/tls/server.key" "$tls_backup_tmp/server.key"
        [[ -f $script_dir/tls/local-ca.crt ]] && cp -f "$script_dir/tls/local-ca.crt" "$tls_backup_tmp/local-ca.crt"
        [[ -f $script_dir/tls/local-ca.key ]] && cp -f "$script_dir/tls/local-ca.key" "$tls_backup_tmp/local-ca.key"
        # Preserve tls/server.crt's inode for regular non-symlink files so a running
        # oscar container's /run/secrets/tls_certificate.pem bind mount reflects the
        # renewed certificate immediately without restarting oscar.
        if [[ -f $script_dir/tls/server.crt && ! -L $script_dir/tls/server.crt ]]; then
            [[ ${EUID:-$(id -u)} -eq 0 ]] && chown 0:0 "$script_dir/tls/server.crt" 2>/dev/null || true
            chmod 644 "$script_dir/tls/server.crt"
        else
            rm -f "$script_dir/tls/server.crt"
        fi
        if [[ $tls_mode == self-signed && $rotate_key != true && -f $script_dir/tls/server.key && ! -L $script_dir/tls/server.key ]]; then
            [[ ${EUID:-$(id -u)} -eq 0 ]] && chown 0:0 "$script_dir/tls/server.key" 2>/dev/null || true
            chmod 644 "$script_dir/tls/server.key"
        else
            rm -f "$script_dir/tls/server.key"
        fi
        # Subshell: initialize_tls reports errors through fail (exit 1), which would otherwise
        # end the whole script here and skip restoring the previous certificate and key.
        if ! (initialize_tls "$hostname_value" true); then
            if [[ -f $script_dir/tls/server.crt && ! -L $script_dir/tls/server.crt ]]; then
                cat "$tls_backup_tmp/server.crt" >"$script_dir/tls/server.crt"
            else
                cp -f "$tls_backup_tmp/server.crt" "$script_dir/tls/server.crt"
            fi
            if [[ -f $script_dir/tls/server.key && ! -L $script_dir/tls/server.key ]]; then
                cat "$tls_backup_tmp/server.key" >"$script_dir/tls/server.key"
            else
                cp -f "$tls_backup_tmp/server.key" "$script_dir/tls/server.key"
            fi
            if [[ -f $tls_backup_tmp/local-ca.crt ]]; then
                cp -f "$tls_backup_tmp/local-ca.crt" "$script_dir/tls/local-ca.crt"
            else
                rm -f "$script_dir/tls/local-ca.crt"
            fi
            if [[ -f $tls_backup_tmp/local-ca.key ]]; then
                cp -f "$tls_backup_tmp/local-ca.key" "$script_dir/tls/local-ca.key"
            else
                rm -f "$script_dir/tls/local-ca.key"
            fi
            protect_deployment_files
            rm -rf -- "$tls_backup_tmp"
            fail 'Failed to refresh TLS certificate; restored previous certificate/key.'
        fi
        rm -rf -- "$tls_backup_tmp"
        set_env_value OSCAR_HOSTNAME "$hostname_value"
        protect_deployment_files
        sync_local_firefox_tls_policy "$hostname_value" "$port_value" || true
        $add_hosts && add_local_hosts_mapping "$hostname_value"
        if compose ps --status running gateway 2>/dev/null | grep -q gateway; then
            compose up --detach --force-recreate --no-deps --no-build --pull never --wait gateway
        fi
        printf 'TLS certificate refreshed for %s.\n' "$hostname_value"
        print_client_access_instructions
        ;;
    reset-admin-password)
        require_admin
        require_supported_storage_host
        assert_deployment_paths_safe
        require_docker
        base_configured || fail 'Run init before resetting an OSCAR account password.'
        assert_deployment_volume_ownership
        [[ $reset_user =~ ^[A-Za-z0-9._@-]{2,64}$ ]] || fail "Invalid --user value: $reset_user"
        [[ ${reset_user,,} != svc-fed-* ]] || fail "Cannot reset password on federation service user: $reset_user"

        new_reset_pw=''
        if $reset_password_stdin; then
            IFS= read -r new_reset_pw || fail 'No password supplied on standard input.'
            new_reset_pw=${new_reset_pw%$'\r'}
            ((${#new_reset_pw} >= 14)) || fail 'Break-glass password must contain at least 14 characters.'
        else
            [[ -t 0 ]] || fail 'Standard input is not a terminal; prompt interactively on a TTY or pass --password-stdin.'
            printf "Break-glass local password recovery for OSCAR user '%s' (>= 14 characters; input is hidden).\n" "$reset_user" >&2
            while true; do
                read -r -s -p "New password for '$reset_user': " pw_one; printf '\n' >&2
                read -r -s -p "Confirm password for '$reset_user': " pw_two; printf '\n' >&2
                if ((${#pw_one} < 14)); then
                    printf 'Use at least 14 characters.\n' >&2
                    continue
                fi
                if [[ $pw_one != "$pw_two" ]]; then
                    printf 'Passwords do not match.\n' >&2
                    continue
                fi
                new_reset_pw=$pw_one
                unset pw_one pw_two
                break
            done
        fi

        host_short=$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf 'linux-host')
        if [[ -n ${SUDO_USER:-} ]]; then
            reset_actor="sudo:${SUDO_USER}@${host_short}"
        else
            reset_actor="root@${host_short}"
        fi

        reset_tool_args=(--state-dir /var/lib/oscar --user "$reset_user" --actor "$reset_actor")
        $reset_must_change && reset_tool_args+=(--must-change)

        reset_receipt=''
        if compose ps --status running oscar 2>/dev/null | grep -q oscar; then
            if ! reset_receipt=$(printf '%s\n' "$new_reset_pw" | compose exec -T oscar java -classpath '/opt/oscar/lib/*' org.sensorhub.impl.security.session.BreakGlassAdminResetTool apply-live "${reset_tool_args[@]}"); then
                if ! compose ps --status running oscar 2>/dev/null | grep -q oscar; then
                    reset_receipt=$(printf '%s\n' "$new_reset_pw" | docker run --rm --interactive --network none --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:rw,noexec,nosuid,nodev --workdir /var/lib/oscar --user 10001:10001 --entrypoint java --volume oscar_oscar_state:/var/lib/oscar "$(oscar_image)" -classpath '/opt/oscar/lib/*' org.sensorhub.impl.security.session.BreakGlassAdminResetTool apply-offline "${reset_tool_args[@]}")
                else
                    unset new_reset_pw
                    fail 'Break-glass live password reset failed (inspect oscar container logs or stop OSCAR and retry).'
                fi
            fi
        else
            docker image inspect "$(oscar_image)" >/dev/null 2>&1 || fail "OSCAR container image $(oscar_image) is not loaded."
            reset_receipt=$(printf '%s\n' "$new_reset_pw" | docker run --rm --interactive --network none --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:rw,noexec,nosuid,nodev --workdir /var/lib/oscar --user 10001:10001 --entrypoint java --volume oscar_oscar_state:/var/lib/oscar "$(oscar_image)" -classpath '/opt/oscar/lib/*' org.sensorhub.impl.security.session.BreakGlassAdminResetTool apply-offline "${reset_tool_args[@]}")
        fi
        unset new_reset_pw
        harden_runtime_config_permissions

        if command -v logger >/dev/null 2>&1; then
            logger -p authpriv.notice -t oscar-security "BREAK_GLASS_PASSWORD_RESET user=${reset_user} actor=${reset_actor}" 2>/dev/null || true
        fi

        reset_mode=$(printf '%s' "$reset_receipt" | sed -n 's/.*"mode":"\([^"]*\)".*/\1/p')
        revoked_cnt=$(printf '%s' "$reset_receipt" | sed -n 's/.*"revokedSessions":\([0-9]*\).*/\1/p')
        printf "\nBreak-glass password reset applied for '%s' (mode=%s, revokedSessions=%s, actor=%s).\n" \
            "$reset_user" "${reset_mode:-applied}" "${revoked_cnt:-0}" "$reset_actor"
        printf 'Audit trail recorded in /var/lib/oscar/.moduledata/security-break-glass-audit.log and host syslog.\n'
        printf 'Sign in at the browser login page, then enroll a new Passkey for the current domain under Users & Access -> My Account.\n'
        ;;
    upgrade)
        require_admin
        require_supported_storage_host
        assert_deployment_paths_safe
        assert_offline_bundle_integrity
        require_docker; base_configured || fail 'This release directory has not been initialized.'
        require_upgrade_environment_keys
        assert_upgrade_source_version_supported
        heading 'Upgrade preflight'
        normalize_backup_mode_for_upgrade
        current_backup_mode=$(configured_backup_mode)
        target_backup_mode=${backup_mode_value:-$current_backup_mode}
        if [[ $target_backup_mode == disabled && -n $backup_directory_value ]]; then
            fail '--backup-dir is valid only when single-backup mode is enabled.'
        fi
        if [[ $current_backup_mode == disabled && $target_backup_mode == single && -z $backup_directory_value ]]; then
            fail 'Enabling single-backup mode requires --backup-dir with a safe absolute path that does not overlap the release or archive roots.'
        fi
        [[ -z $backup_mode_value ]] || set_env_value OSCAR_BACKUP_MODE "$backup_mode_value"
        [[ -z $backup_directory_value ]] || set_env_value OSCAR_BACKUP_DIR "$backup_directory_value"
        require_canonical_credential_bindings
        assert_deployment_volume_ownership
        configure_storage_paths
        require_unique_literal_environment_keys
        target_version=$(release_version)
        set_env_value OSCAR_VERSION "$target_version"
        require_managed_environment_bindings
        if [[ $(configured_backup_mode) == single ]]; then
            [[ -e $script_dir/secrets/backup-key.txt ]] || write_secret "$script_dir/secrets/backup-key.txt" "$(random_password)$(random_password)"
        fi
        mkdir -p "$script_dir/ups" "$script_dir/host-health" && chmod 0755 "$script_dir/ups" "$script_dir/host-health"
        ensure_host_ipc_directories
        ensure_deployment_storage_lock
        allow_docker_desktop_bind_mount_access
        protect_deployment_files
        sync_local_firefox_tls_policy "$(get_env_value OSCAR_HOSTNAME)" "$(get_env_value OSCAR_HTTPS_PORT)" || true
        printf 'Preparing OSCAR %s\n' "$target_version"
        prepare_deployment_images
        # Direct CLI upgrade wait-for-backup gate (when not orchestrated by oscar-update.sh):
        # pause continual backup timer and wait cleanly for any in-flight backup/storage lock
        # BEFORE prepare-directories (which acquires the deployment storage lock) so direct
        # `oscar.sh upgrade` never collides with an active backup.
        upgrade_wait_budget=${wait_for_backup_seconds:-1800}
        if [[ ! $upgrade_wait_budget =~ ^[0-9]+$ ]] || (( upgrade_wait_budget < 0 || upgrade_wait_budget > 3600 )); then
            fail "--wait-for-backup-seconds must be an integer between 0 and 3600 (received: $upgrade_wait_budget)."
        fi
        _oscar_setup_upgrade_paused_cb=0
        restore_upgrade_cb_timer() {
            local rc=$?
            set +e
            trap '' HUP INT TERM
            if declare -F oscar_maintenance_resume_backup_timer >/dev/null 2>&1; then
                oscar_maintenance_resume_backup_timer "$$" false || true
            elif (( ${_oscar_setup_upgrade_paused_cb:-0} == 1 )); then
                _oscar_setup_upgrade_paused_cb=0
                systemctl --no-ask-password start oscar-continual-backup.timer >/dev/null 2>&1 </dev/null || true
            fi
            return "$rc"
        }
        if [[ ${OSCAR_UPDATE_MANAGED:-0} != 1 ]]; then
            trap restore_upgrade_cb_timer EXIT
            trap 'exit 129' HUP
            trap 'exit 130' INT
            trap 'exit 143' TERM
            if declare -F oscar_maintenance_pause_backup_timer >/dev/null 2>&1; then
                oscar_maintenance_pause_backup_timer "upgrade" "$$" "${OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR:-/run/systemd/system}"
            elif [[ ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
                if systemctl --no-ask-password is-active --quiet oscar-continual-backup.timer 2>/dev/null; then
                    systemctl --no-ask-password stop oscar-continual-backup.timer >/dev/null 2>&1 </dev/null || true
                    _oscar_setup_upgrade_paused_cb=1
                fi
            fi
            upgrade_wait_start=$(date +%s)
            upgrade_last_log=-999
            upgrade_dep_id=$(get_env_value OSCAR_DEPLOYMENT_ID)
            upgrade_lock_file="${OSCAR_STORAGE_LOCK_DIR:-/run/lock/oscar-storage}/${upgrade_dep_id}.lock"
            upgrade_poll_sec=${OSCAR_UPDATE_WAIT_POLL_SECONDS:-2}
            [[ $upgrade_poll_sec =~ ^[1-9][0-9]*$ ]] || upgrade_poll_sec=2
            while true; do
                upgrade_busy=""
                if [[ -n ${OSCAR_UPDATE_SIMULATE_BUSY_FILE:-} && -e ${OSCAR_UPDATE_SIMULATE_BUSY_FILE} ]]; then
                    upgrade_busy="simulated-backup-busy"
                elif [[ ${OSCAR_UPDATE_SKIP_SYSTEMD:-0} != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
                    case "$(systemctl --no-ask-password show -p ActiveState --value oscar-continual-backup.service 2>/dev/null || true)" in
                        active|activating|deactivating) upgrade_busy="continual-backup" ;;
                    esac
                fi
                if [[ -z $upgrade_busy && -n $upgrade_dep_id && -f $upgrade_lock_file && ! -L $upgrade_lock_file ]] && command -v flock >/dev/null 2>&1; then
                    if ! ( exec 9<"$upgrade_lock_file" && flock -n 9 ) 2>/dev/null; then
                        upgrade_busy="storage-backup-lock"
                    fi
                fi
                if [[ -z $upgrade_busy ]]; then
                    upgrade_usb_cid=$(docker ps -q --filter 'label=com.docker.compose.project=oscar-usb-backup' --filter 'status=running' 2>/dev/null | head -n 1 || true)
                    [[ -z $upgrade_usb_cid ]] || upgrade_busy="usb-backup-container"
                fi
                [[ -n $upgrade_busy ]] || break
                upgrade_elapsed=$(( $(date +%s) - upgrade_wait_start ))
                if (( upgrade_wait_budget == 0 || upgrade_elapsed >= upgrade_wait_budget )); then
                    fail "Timed out after ${upgrade_elapsed}s waiting for active backup (${upgrade_busy}) to finish before starting upgrade."
                fi
                if (( upgrade_elapsed - upgrade_last_log >= 15 )); then
                    printf 'Waiting for active backup to complete before starting upgrade (%ss / %ss; %s)... Press Ctrl+C to cancel.\n' \
                        "$upgrade_elapsed" "$upgrade_wait_budget" "$upgrade_busy" >&2
                    upgrade_last_log=$upgrade_elapsed
                fi
                sleep "$upgrade_poll_sec"
            done
        fi
        bash "$script_dir/oscar-storage.sh" prepare-directories
        ensure_deployment_storage_lock
        # The storage command keeps its deployment-scoped lock across the
        # ordered stop, PostgreSQL major-version upgrade (when needed), and
        # force-recreated restart. Persistent named volumes are retained throughout.
        bash "$script_dir/oscar-storage.sh" upgrade-state
        restore_upgrade_cb_timer
        trap - EXIT HUP INT TERM
        ensure_storage_database_features
        finalize_pending_fresh_init
        harden_runtime_config_permissions
        [[ -f "$script_dir/oscar-usb-backup.sh" ]] && bash "$script_dir/oscar-usb-backup.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-sandbox.sh" ]] && bash "$script_dir/oscar-sandbox.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-update.sh" ]] && bash "$script_dir/oscar-update.sh" install-agent >/dev/null 2>&1 || true
        [[ -f "$script_dir/oscar-host-admin.sh" ]] && bash "$script_dir/oscar-host-admin.sh" install-agent >/dev/null 2>&1 || true
        invoke_ups_subcommand install-agent >/dev/null 2>&1 || true
        invoke_host_health_subcommand install --quiet >/dev/null 2>&1 || true
        if [[ -f $script_dir/offline-images.tar ]]; then
            invoke_remote_access_subcommand sync
        else
            invoke_remote_access_subcommand sync --rebuild
        fi
        invoke_rpm_proxy_subcommand build-image-only || true
        if [[ ${OSCAR_UPDATE_MANAGED:-0} != 1 && ${OSCAR_UPDATE_SKIP_PRUNE:-0} != 1 && -f "$script_dir/oscar-update.sh" ]]; then
            bash "$script_dir/oscar-update.sh" prune-after-upgrade >/dev/null 2>&1 </dev/null || true
        fi
        printf 'Upgrade deployment completed. Persistent OSCAR and PostgreSQL volumes were retained.\n'
        ;;
    *) fail "Unknown command: $command_name" ;;
esac
