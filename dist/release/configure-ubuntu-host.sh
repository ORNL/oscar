#!/usr/bin/env bash
# OSCAR Ubuntu 24.04 / 26.04 LTS Host Readiness, Hotel-to-Site Network Staging & Device Discovery
# Supports:
#   host-check          Audit Ubuntu 24.04 / 26.04 LTS power, LVM, Docker, sysctl, time, and NIC readiness
#   prepare-host        Converge Ubuntu 24.04 / 26.04 LTS host settings (online APT or offline bundled .debs)
#   identify-nics       List physical NICs, blink RJ45 LEDs, or watch live cable plug/unplug events
#   stage-site-network  Pre-stage on-site static IP Netplan YAML (interactive or file) without dropping hotel DHCP/Wi-Fi
#   apply-site-network  Back up current Netplan, activate staged static site IPs, and refresh OSCAR TLS SANs
#   rollback-network    Restore the previous Netplan configuration backup and re-apply
#   configure-wifi      Configure, inspect, or disable optional WPA2/WPA3-Personal Wi-Fi (wired Ethernet remains primary)
#   discover-devices    Scan an attached or factory-default sensor subnet for RPMs and RTSP cameras

set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)

# Test-isolation override so automated tests never touch the host's /etc.
host_root=${OSCAR_UBUNTU_HOST_TEST_ROOT:-}
etc_dir="${host_root}/etc"
oscar_etc_dir="${etc_dir}/oscar"
staged_netplan_dir="${oscar_etc_dir}/staged-netplan"
staged_netplan_file="${staged_netplan_dir}/90-oscar-site.yaml"
staged_summary_file="${staged_netplan_dir}/site-summary.env"
netplan_backup_root="${oscar_etc_dir}/netplan-backups"
live_netplan_dir="${etc_dir}/netplan"
wifi_netplan_file="${live_netplan_dir}/95-oscar-wifi.yaml"

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

info() {
    printf '==> %s\n' "$*"
}

require_root() {
    [[ -n $host_root || ${EUID:-$(id -u)} -eq 0 ]] || fail "Run this command with sudo: sudo bash oscar.sh ${subcommand:-prepare-host}"
}

require_linux() {
    [[ -n $host_root || $(uname -s) == Linux ]] || fail "Ubuntu host tools are only supported on Linux (detected: $(uname -s))."
}

json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    printf '%s' "$s"
}

is_ipv4() {
    local ip=$1 octet
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<<"$ip"
    for octet in "${octets[@]}"; do
        ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
    done
    return 0
}

netmask_to_prefix() {
    local mask=$1 octet bits=0 seen_zero=false
    is_ipv4 "$mask" || return 1
    IFS=. read -r -a octets <<<"$mask"
    for octet in "${octets[@]}"; do
        case $((10#$octet)) in
            255) $seen_zero && return 1; ((bits += 8)) ;;
            254) $seen_zero && return 1; ((bits += 7)); seen_zero=true ;;
            252) $seen_zero && return 1; ((bits += 6)); seen_zero=true ;;
            248) $seen_zero && return 1; ((bits += 5)); seen_zero=true ;;
            240) $seen_zero && return 1; ((bits += 4)); seen_zero=true ;;
            224) $seen_zero && return 1; ((bits += 3)); seen_zero=true ;;
            192) $seen_zero && return 1; ((bits += 2)); seen_zero=true ;;
            128) $seen_zero && return 1; ((bits += 1)); seen_zero=true ;;
            0)   seen_zero=true ;;
            *)   return 1 ;;
        esac
    done
    ((bits >= 8 && bits <= 32)) || return 1
    printf '%s' "$bits"
}

normalize_ipv4_cidr() {
    local raw=${1//[[:space:]]/} ip mask prefix
    if [[ $raw == */* ]]; then
        ip=${raw%%/*}
        mask=${raw#*/}
        is_ipv4 "$ip" || return 1
        if [[ $mask =~ ^[0-9]{1,2}$ ]]; then
            ((10#$mask >= 8 && 10#$mask <= 32)) || return 1
            prefix=$((10#$mask))
        else
            prefix=$(netmask_to_prefix "$mask") || return 1
        fi
        printf '%s/%s' "$ip" "$prefix"
        return 0
    fi
    return 1
}

valid_iface_name() {
    [[ $1 =~ ^[A-Za-z0-9._-]{1,15}$ ]] && [[ $1 != lo ]]
}

list_physical_nics() {
    local sys_net="/sys/class/net" dev name
    [[ -d $sys_net ]] || return 0
    for dev in "$sys_net"/*; do
        [[ -e $dev ]] || continue
        name=${dev##*/}
        case "$name" in
            lo|docker*|br-*|veth*|vnet*|virbr*|cni*|flannel*|cali*|tun*|tap*|wg*|tailscale*|sit*|ip6tnl*|gre*|erspan*|bond_masters)
                continue
                ;;
        esac
        printf '%s\n' "$name"
    done | LC_ALL=C sort
}

nic_type() {
    local name=$1
    if [[ -d "/sys/class/net/$name/wireless" || -d "/sys/class/net/$name/phy80211" ]]; then
        printf 'wifi'
    else
        printf 'ethernet'
    fi
}

nic_carrier_label() {
    local name=$1 carrier operstate
    carrier=$(cat "/sys/class/net/$name/carrier" 2>/dev/null || echo 0)
    operstate=$(cat "/sys/class/net/$name/operstate" 2>/dev/null || echo unknown)
    if [[ $carrier == 1 || $operstate == up ]]; then
        printf 'PLUGGED_IN'
    else
        printf 'unplugged'
    fi
}

nic_speed_label() {
    local name=$1 speed
    speed=$(cat "/sys/class/net/$name/speed" 2>/dev/null || true)
    if [[ -n $speed && $speed =~ ^[0-9]+$ && $speed -gt 0 ]]; then
        printf '%sMb/s' "$speed"
    else
        printf '-'
    fi
}

nic_mac() {
    cat "/sys/class/net/$1/address" 2>/dev/null || printf '-'
}

nic_ipv4_summary() {
    local name=$1 addrs
    addrs=$(ip -4 -o addr show dev "$name" 2>/dev/null | awk '{print $4}' | paste -sd ',' - || true)
    printf '%s' "${addrs:--}"
}

nic_ipv4_origin() {
    local name=$1 line
    line=$(ip -4 -o addr show dev "$name" 2>/dev/null | head -n1 || true)
    if [[ -z $line ]]; then
        printf 'none'
    elif [[ $line == *' dynamic '* ]]; then
        printf 'dhcp'
    else
        printf 'static'
    fi
}

nic_hw_desc() {
    local name=$1 dev_path pci_slot desc=''
    if [[ -L "/sys/class/net/$name/device" ]]; then
        dev_path=$(readlink -f "/sys/class/net/$name/device" 2>/dev/null || true)
        pci_slot=${dev_path##*/}
        if command -v lspci >/dev/null 2>&1 && [[ $pci_slot =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9]$ ]]; then
            desc=$(lspci -s "${pci_slot#0000:}" 2>/dev/null | sed -E 's/^[^:]+: [^:]+: //' | head -c 44 || true)
        fi
        [[ -n $desc ]] || desc=$pci_slot
    fi
    printf '%s' "${desc:-virtual/onboard}"
}

detect_netplan_renderer() {
    if [[ -n ${OSCAR_NETPLAN_RENDERER:-} ]]; then
        printf '%s' "$OSCAR_NETPLAN_RENDERER"
        return
    fi
    if [[ -d $live_netplan_dir ]] && grep -Rqs 'renderer:[[:space:]]*NetworkManager' "$live_netplan_dir" 2>/dev/null; then
        printf 'NetworkManager'
        return
    fi
    if [[ -z $host_root ]] && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null && ! systemctl is-active --quiet systemd-networkd 2>/dev/null; then
        printf 'NetworkManager'
        return
    fi
    printf 'networkd'
}

extract_staged_ips() {
    local file=${1:-$staged_netplan_file}
    [[ -f $file ]] || return 0
    sed -nE 's/^[[:space:]]*-[[:space:]]*([0-9]{1,3}(\.[0-9]{1,3}){3})\/[0-9]{1,2}[[:space:]]*$/\1/p' "$file" | awk '!seen[$0]++'
}

resolve_oscar_storage_root() {
    if [[ -n ${OSCAR_STORAGE_ROOT:-} ]]; then
        printf '%s' "${OSCAR_STORAGE_ROOT%/}"
        return 0
    fi
    local archive_dir=''
    if [[ -f "$script_dir/.env" && ! -L "$script_dir/.env" ]]; then
        archive_dir=$(awk -F= '$1 == "OSCAR_ARCHIVE_DIR" { print substr($0, index($0, "=") + 1); exit }' "$script_dir/.env" 2>/dev/null | tr -d '\r' || true)
    fi
    if [[ -n $archive_dir ]]; then
        if [[ $archive_dir == /* ]]; then
            dirname -- "${archive_dir%/}"
        else
            dirname -- "$(realpath -m -- "$script_dir/$archive_dir" 2>/dev/null || printf '%s/%s' "$script_dir" "$archive_dir")"
        fi
        return 0
    fi
    local parent
    parent=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
    printf '%s/oscar-storage' "${parent%/}"
}

inspect_chrony_makestep() {
    local chrony_dir="${etc_dir}/chrony"
    local -a files=()
    [[ -f "$chrony_dir/chrony.conf" && ! -L "$chrony_dir/chrony.conf" ]] && files+=("$chrony_dir/chrony.conf")
    if [[ -d "$chrony_dir/conf.d" ]]; then
        local f
        while IFS= read -r f; do
            [[ -f $f && ! -L $f ]] && files+=("$f")
        done < <(find "$chrony_dir/conf.d" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | LC_ALL=C sort)
    fi
    ((${#files[@]} > 0)) || return 1
    local last_line='' f
    for f in "${files[@]}"; do
        local match
        match=$(awk '
            /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
            /^[[:space:]]*makestep[[:space:]]+/ {
                sub(/^[[:space:]]*makestep[[:space:]]+/, "")
                sub(/[[:space:]]*#.*$/, "")
                sub(/[[:space:]]+$/, "")
                last = $0
            }
            END { if (last != "") print last }
        ' "$f" 2>/dev/null || true)
        [[ -n $match ]] && last_line=$match
    done
    [[ -n $last_line ]] || return 1
    printf '%s' "$last_line"
}

# ---------------------------------------------------------------------------
# 1. HOST-CHECK
# ---------------------------------------------------------------------------
check_ids=()
check_statuses=()
check_details=()

record_check() {
    check_ids+=("$1")
    check_statuses+=("$2")
    check_details+=("$3")
}

detect_lvm_unallocated_gib() {
    [[ -z $host_root ]] || { printf '0'; return; }
    command -v vgs >/dev/null 2>&1 || { printf '0'; return; }
    local root_src vg_name free_bytes
    root_src=$(findmnt -n -o SOURCE / 2>/dev/null || true)
    [[ $root_src == /dev/mapper/* || $root_src == /dev/*/* ]] || { printf '0'; return; }
    if command -v lvs >/dev/null 2>&1; then
        vg_name=$(lvs --noheadings -o vg_name "$root_src" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ -n $vg_name ]]; then
            free_bytes=$(vgs --noheadings --nosuffix --units b -o vg_free "$vg_name" 2>/dev/null | tr -d '[:space:]' || echo 0)
            if [[ $free_bytes =~ ^[0-9]+$ ]]; then
                printf '%s' $((free_bytes / 1073741824))
                return
            fi
        fi
    fi
    printf '0'
}

run_host_check() {
    local strict=false json_out=false allow_dhcp=false
    while (($# > 0)); do
        case "$1" in
            --strict) strict=true; shift ;;
            --json) json_out=true; shift ;;
            --allow-dhcp) allow_dhcp=true; shift ;;
            -h|--help)
                cat <<'EOF'
Usage: sudo bash oscar.sh host-check [--strict] [--json] [--allow-dhcp]

Audits Ubuntu 24.04 / 26.04 LTS readiness for 24/7 OSCAR operation, hotel-room staging,
and air-gapped field cutover.
EOF
                return 0
                ;;
            *) fail "Unknown host-check option: $1" ;;
        esac
    done

    check_ids=()
    check_statuses=()
    check_details=()

    # 1. OS Version (Dual-LTS: Ubuntu 24.04 Noble and Ubuntu 26.04 Resolute)
    local os_id='' os_ver='' os_arch
    if [[ -f "${etc_dir}/os-release" ]]; then
        # shellcheck disable=SC1090
        source "${etc_dir}/os-release"
        os_id=${ID:-}
        os_ver=${VERSION_ID:-}
    fi
    os_arch=$(uname -m)
    if [[ $os_id == ubuntu && ( $os_ver == 24.04 || $os_ver == 26.04 ) && $os_arch == x86_64 ]]; then
        record_check "os-version" "PASS" "Ubuntu ${os_ver} LTS x86_64 detected (certified dual-LTS target: 24.04 / 26.04)."
    elif [[ $os_id == ubuntu && $os_arch == x86_64 ]]; then
        record_check "os-version" "WARN" "Ubuntu ${os_ver:-unknown} x86_64 detected (Ubuntu 24.04 LTS and 26.04 LTS are the certified release targets)."
    else
        record_check "os-version" "WARN" "Detected ${os_id:-unknown} ${os_ver:-unknown} (${os_arch}); Ubuntu 24.04 LTS or 26.04 LTS x86_64 is recommended."
    fi

    # 2. Snap Docker absence
    if [[ -z $host_root ]] && command -v snap >/dev/null 2>&1 && snap list docker >/dev/null 2>&1; then
        record_check "snap-docker" "FAIL" "Snap-confined Docker is installed ('snap list docker'). Snap Docker breaks bind-mount paths and triggers background container restarts. Run 'sudo bash oscar.sh prepare-host' to replace with APT docker-ce."
    else
        record_check "snap-docker" "PASS" "Snap Docker is not installed."
    fi

    # 3. Official Docker Engine + Compose v2
    if [[ -z $host_root ]] && command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        local dver
        dver=$(docker --version 2>/dev/null | head -n1)
        if command -v systemctl >/dev/null 2>&1 && ! systemctl is-enabled --quiet docker 2>/dev/null; then
            record_check "docker-engine" "WARN" "${dver} is running, but docker.service is not enabled at boot."
        else
            record_check "docker-engine" "PASS" "${dver} + Compose plugin ready and enabled at boot."
        fi
    elif [[ -n $host_root ]]; then
        record_check "docker-engine" "PASS" "Test-root mode: skipped live Docker daemon check."
    else
        record_check "docker-engine" "FAIL" "Docker Engine / Compose plugin is missing or not running. Run 'sudo bash oscar.sh prepare-host' (add '--offline' if using the Ubuntu offline bundle)."
    fi

    # 4. Docker JSON log rotation & live-restore + APT hold guard
    local daemon_json="${etc_dir}/docker/daemon.json"
    if [[ -f $daemon_json ]] && grep -Fq '"max-size"' "$daemon_json" && grep -Fq '"max-file"' "$daemon_json"; then
        record_check "docker-log-rotation" "PASS" "Bounded container log rotation is configured in /etc/docker/daemon.json."
    else
        record_check "docker-log-rotation" "WARN" "/etc/docker/daemon.json lacks bounded max-size/max-file log rotation; run 'sudo bash oscar.sh prepare-host'."
    fi

    local live_restore_ok=false
    if [[ -f $daemon_json && ! -L $daemon_json ]]; then
        if command -v python3 >/dev/null 2>&1; then
            if python3 - "$daemon_json" <<'PY' >/dev/null 2>&1
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
sys.exit(0 if isinstance(d, dict) and d.get("live-restore") is True else 1)
PY
            then
                live_restore_ok=true
            fi
        elif grep -Eq '"live-restore"[[:space:]]*:[[:space:]]*true' "$daemon_json"; then
            live_restore_ok=true
        fi
    fi
    if $live_restore_ok; then
        record_check "docker-live-restore" "PASS" "Docker daemon live-restore is enabled in /etc/docker/daemon.json (containers survive dockerd restarts)."
    else
        record_check "docker-live-restore" "WARN" "/etc/docker/daemon.json does not enable \"live-restore\": true; run 'sudo bash oscar.sh prepare-host'."
    fi

    local -a unheld_docker_pkgs=()
    local checked_docker_holds=false pkg held_list=''
    if [[ -n ${OSCAR_UBUNTU_APT_INSTALLED_PACKAGES:-} || -n ${OSCAR_UBUNTU_APT_HELD_PACKAGES:-} ]]; then
        checked_docker_holds=true
        held_list=" ${OSCAR_UBUNTU_APT_HELD_PACKAGES:-} "
        local installed_list=" ${OSCAR_UBUNTU_APT_INSTALLED_PACKAGES:-docker-ce containerd.io} "
        for pkg in docker-ce containerd.io; do
            if [[ $installed_list == *" $pkg "* && $held_list != *" $pkg "* ]]; then
                unheld_docker_pkgs+=("$pkg")
            fi
        done
    elif [[ -z $host_root ]] && command -v apt-mark >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1; then
        held_list=" $(apt-mark showhold 2>/dev/null | tr '\n' ' ') "
        for pkg in docker-ce containerd.io; do
            if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true) == *" ok installed" ]]; then
                checked_docker_holds=true
                if [[ $held_list != *" $pkg "* ]]; then
                    unheld_docker_pkgs+=("$pkg")
                fi
            fi
        done
    fi
    if $checked_docker_holds; then
        if ((${#unheld_docker_pkgs[@]} == 0)); then
            record_check "docker-package-hold" "PASS" "docker-ce and containerd.io are pinned via apt-mark hold (protected from unattended mid-shift restarts)."
        else
            record_check "docker-package-hold" "WARN" "Docker runtime package(s) not held (${unheld_docker_pkgs[*]}); unattended APT upgrades could restart containers mid-shift. Run 'sudo bash oscar.sh prepare-host --hold-docker'."
        fi
    else
        record_check "docker-package-hold" "PASS" "Docker APT package hold check skipped (test-root or non-APT Docker)."
    fi

    # 5. Ubuntu 100 GiB LVM unallocated space trap + free disk space
    local unalloc_gib avail_gib
    unalloc_gib=$(detect_lvm_unallocated_gib)
    avail_gib=$(df -BG "${script_dir}" 2>/dev/null | awk 'NR==2 {gsub(/G/,"",$4); print $4}' || echo 0)
    if ((unalloc_gib >= 10)); then
        record_check "lvm-root-capacity" "WARN" "Ubuntu LVM volume group has ${unalloc_gib} GiB of UNALLOCATED disk space (the classic 100 GiB installer cap). Run 'sudo bash oscar.sh prepare-host --expand-lvm' to claim 100% of the NVMe."
    elif [[ $avail_gib =~ ^[0-9]+$ ]] && ((avail_gib < 40)); then
        record_check "lvm-root-capacity" "WARN" "Only ${avail_gib} GiB free on the filesystem hosting ${script_dir} (50+ GiB recommended)."
    else
        record_check "lvm-root-capacity" "PASS" "Storage capacity healthy (${avail_gib} GiB free; 0 GiB trapped in unallocated LVM extents)."
    fi

    # 6. Sleep / Suspend / Lid-close masking
    local logind_dropin="${etc_dir}/systemd/logind.conf.d/oscar-nosleep.conf"
    local sleep_masked=true
    if [[ -z $host_root ]] && command -v systemctl >/dev/null 2>&1; then
        local st
        st=$(systemctl is-enabled sleep.target suspend.target 2>/dev/null | paste -sd ',' - || true)
        [[ $st == *masked* ]] || sleep_masked=false
    fi
    if [[ -f $logind_dropin ]] && $sleep_masked; then
        record_check "sleep-suspend-masked" "PASS" "System sleep/suspend targets are masked and lid-close suspend is disabled."
    else
        record_check "sleep-suspend-masked" "WARN" "Sleep/suspend targets or lid-close ignore drop-in not yet applied; run 'sudo bash oscar.sh prepare-host'."
    fi

    # 7. Unattended-Upgrades Auto-Reboot Guard
    local uu_dropin="${etc_dir}/apt/apt.conf.d/52oscar-unattended-upgrades"
    if [[ -f $uu_dropin ]] && grep -Eq 'Automatic-Reboot[[:space:]]+"false"' "$uu_dropin"; then
        record_check "unattended-reboot-guard" "PASS" "Unattended-upgrades automatic reboots are disabled (52oscar-unattended-upgrades)."
    else
        record_check "unattended-reboot-guard" "WARN" "Unattended-upgrades auto-reboot guard not present; run 'sudo bash oscar.sh prepare-host'."
    fi

    # 7b. Live Ubuntu OS patch, /boot capacity, reboot-required & LTS EOL audits (skipped on synthetic host_root)
    if [[ -z $host_root && -f "$script_dir/oscar-os-patch.sh" ]] && command -v python3 >/dev/null 2>&1; then
        local os_patch_json=''
        os_patch_json=$(bash "$script_dir/oscar-os-patch.sh" status --json 2>/dev/null || true)
        if [[ -n $os_patch_json ]]; then
            local boot_mib boot_pct rr_flag sec_cnt dock_cnt cache_age eol_date eol_days
            IFS=$'\t' read -r boot_mib boot_pct rr_flag sec_cnt dock_cnt cache_age eol_date eol_days < <(
                python3 - "$os_patch_json" <<'PY' 2>/dev/null || true
import json, sys
d = json.loads(sys.argv[1])
b = d.get("boot") or {}
print("\t".join(str(x if x is not None else "") for x in [
    b.get("freeMiB", ""),
    b.get("usedPct", ""),
    "true" if d.get("rebootRequired") else "false",
    d.get("pendingSecurityCount", 0),
    d.get("pendingDockerCount", 0),
    d.get("aptCacheAgeDays", ""),
    d.get("ltsEolDate", ""),
    d.get("ltsEolDaysRemaining", ""),
]))
PY
            )
            if [[ $boot_mib =~ ^[0-9]+$ ]]; then
                if ((boot_mib < 150)); then
                    record_check "boot-partition-space" "FAIL" "/boot has only ${boot_mib} MiB free (${boot_pct}% used); kernel updates risk initramfs failure. Run 'sudo bash oscar.sh os-patch apply' to safely prune obsolete kernels."
                elif ((boot_mib < 350)); then
                    record_check "boot-partition-space" "WARN" "/boot free space is getting tight (${boot_mib} MiB free, ${boot_pct}% used; 350+ MiB recommended)."
                else
                    record_check "boot-partition-space" "PASS" "/boot free space healthy (${boot_mib} MiB free, ${boot_pct}% used)."
                fi
            fi
            if [[ $rr_flag == true ]]; then
                record_check "os-reboot-required" "WARN" "Ubuntu kernel/system update requires a planned reboot (/var/run/reboot-required). Schedule 'sudo bash oscar.sh os-patch apply --reboot' during a maintenance window."
            else
                record_check "os-reboot-required" "PASS" "No pending Ubuntu kernel/system reboot required."
            fi
            if [[ $sec_cnt =~ ^[0-9]+$ ]] && ((sec_cnt > 0)); then
                record_check "os-security-updates" "WARN" "${sec_cnt} Ubuntu security update(s) and ${dock_cnt:-0} Docker runtime update(s) pending. Run 'sudo bash oscar.sh os-patch check' and apply during a planned maintenance window."
            elif [[ $cache_age =~ ^[0-9]+$ ]] && ((cache_age >= 90)); then
                record_check "os-security-updates" "WARN" "Local APT metadata is ${cache_age} days old (typical on air-gapped sites). Export a patch manifest ('sudo bash oscar.sh os-patch export-manifest') to apply an offline security bundle."
            else
                record_check "os-security-updates" "PASS" "Ubuntu local APT cache reports 0 pending security updates (cache age: ${cache_age:-0} day(s))."
            fi
            if [[ -n $eol_date && $eol_days =~ ^-?[0-9]+$ ]]; then
                if ((eol_days <= 0)); then
                    record_check "os-lts-support" "FAIL" "Ubuntu LTS standard security support ended on ${eol_date}. Plan a clean OSCAR Autoinstall USB migration + usb-backup restore to a supported LTS."
                elif ((eol_days <= 180)); then
                    record_check "os-lts-support" "WARN" "Ubuntu LTS standard security support ends in ${eol_days} days (${eol_date}). Plan a clean Autoinstall USB + usb-backup restore upgrade."
                else
                    record_check "os-lts-support" "PASS" "Ubuntu LTS standard security support active through ${eol_date} (${eol_days} days remaining)."
                fi
            fi
        fi
    fi

    # 8. Kernel network & inotify sysctl tuning
    local sysctl_dropin="${etc_dir}/sysctl.d/90-oscar.conf"
    if [[ -f $sysctl_dropin ]]; then
        record_check "kernel-sysctl" "PASS" "RTSP/PostgreSQL socket buffer and inotify tuning present (/etc/sysctl.d/90-oscar.conf)."
    else
        record_check "kernel-sysctl" "WARN" "/etc/sysctl.d/90-oscar.conf not yet installed; run 'sudo bash oscar.sh prepare-host'."
    fi

    # 9. Offline boot wait-online timeout protection
    local wait_dropin="${etc_dir}/systemd/system/systemd-networkd-wait-online.service.d/oscar-timeout.conf"
    if [[ -f $wait_dropin ]]; then
        record_check "offline-boot-wait-guard" "PASS" "Boot network-wait timeout bounded (prevents 2-minute boot hangs on air-gapped/no-DHCP sites)."
    else
        record_check "offline-boot-wait-guard" "WARN" "systemd-networkd-wait-online timeout guard missing; air-gapped multi-NIC boots may pause 120s without 'prepare-host'."
    fi

    # 10. Time synchronization, air-gapped orphan stratum & chrony makestep guardrail
    local chrony_airgap="${etc_dir}/chrony/conf.d/90-oscar-airgap.conf"
    if [[ -n $host_root ]]; then
        [[ -f $chrony_airgap ]] && record_check "time-sync" "PASS" "Air-gapped chrony local-stratum fallback configured." \
            || record_check "time-sync" "WARN" "Air-gapped chrony config not yet written."
    elif command -v systemctl >/dev/null 2>&1 && (systemctl is-active --quiet chrony 2>/dev/null || systemctl is-active --quiet chronyd 2>/dev/null || systemctl is-active --quiet systemd-timesyncd 2>/dev/null); then
        record_check "time-sync" "PASS" "System time synchronization service is active."
    else
        record_check "time-sync" "WARN" "Neither chrony nor systemd-timesyncd is active; run 'sudo bash oscar.sh prepare-host'."
    fi

    local makestep_val='' ms_thr='' ms_lim=''
    makestep_val=$(inspect_chrony_makestep || true)
    if [[ -n $makestep_val ]]; then
        read -r ms_thr ms_lim _ <<<"$makestep_val"
        if [[ $ms_lim =~ ^-[0-9]+$ ]]; then
            record_check "ntp-step-guardrail" "FAIL" "chrony permits unbounded live clock stepping (makestep ${makestep_val}); sudden RTC/NTP jumps can disrupt 30-minute stage partition windows. Run 'sudo bash oscar.sh prepare-host' to enforce 'makestep 1.0 3'."
        elif [[ $ms_lim =~ ^[0-9]+$ ]] && ((10#$ms_lim <= 5)); then
            record_check "ntp-step-guardrail" "PASS" "chrony NTP step guardrail active (makestep ${makestep_val}: boot-only step, slew during live operation)."
        else
            record_check "ntp-step-guardrail" "WARN" "chrony makestep limit is elevated (makestep ${makestep_val}); recommend 'makestep 1.0 3' via 'sudo bash oscar.sh prepare-host'."
        fi
    else
        record_check "ntp-step-guardrail" "WARN" "No chrony makestep boot-only guardrail found in /etc/chrony/; run 'sudo bash oscar.sh prepare-host'."
    fi

    # 11. Network static IP vs DHCP + Staged site plan awareness
    local dhcp_nics=() static_nics=() nic origin
    while IFS= read -r nic; do
        [[ -n $nic ]] || continue
        origin=$(nic_ipv4_origin "$nic")
        case "$origin" in
            dhcp) dhcp_nics+=("$nic") ;;
            static) static_nics+=("$nic") ;;
        esac
    done < <(list_physical_nics)

    if ((${#dhcp_nics[@]} == 0)) && ((${#static_nics[@]} > 0)); then
        record_check "network-address-stability" "PASS" "Static IPv4 active on: ${static_nics[*]}."
    elif [[ -f $staged_netplan_file ]]; then
        local staged_ips
        staged_ips=$(extract_staged_ips "$staged_netplan_file" | paste -sd ',' - || true)
        record_check "network-address-stability" "PASS" "Currently on DHCP (${dhcp_nics[*]:-none}) for off-site/hotel staging; static site Netplan is staged (${staged_ips:-ready}) for 'apply-site-network' on arrival."
    elif $allow_dhcp; then
        record_check "network-address-stability" "PASS" "DHCP acknowledged via --allow-dhcp (${dhcp_nics[*]:-none})."
    else
        record_check "network-address-stability" "WARN" "Active NICs use dynamic DHCP (${dhcp_nics[*]:-none}) and no site static IP plan is staged yet. Run 'sudo bash oscar.sh stage-site-network' (hotel staging) or pass '--allow-dhcp' if using router DHCP reservations."
    fi

    # 12. Field network tools
    local missing_tools=() tool
    for tool in ip ethtool nmap; do
        command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
    done
    if ((${#missing_tools[@]} == 0)); then
        record_check "field-tools" "PASS" "Field NIC & sensor discovery tools installed (ip, ethtool, nmap)."
    else
        record_check "field-tools" "WARN" "Optional field diagnostic tools missing (${missing_tools[*]}); run 'sudo bash oscar.sh prepare-host'."
    fi

    # 13. Host break-glass & OS security posture checks (bare-metal autoinstall & production hardening)
    if [[ -r "${etc_dir}/shadow" ]] && grep -Fq '$6$oscar3110field$' "${etc_dir}/shadow" 2>/dev/null; then
        record_check "os-default-password" "WARN" "An OS account still uses the bare-metal autoinstall template bootstrap password! Run 'sudo passwd oscaradmin' immediately."
    else
        record_check "os-default-password" "PASS" "No OS account uses the bare-metal autoinstall template password hash."
    fi

    local ssh_hardening="${etc_dir}/ssh/sshd_config.d/90-oscar-hardening.conf"
    if [[ -f $ssh_hardening ]] && grep -Eq '^[[:space:]]*PermitRootLogin[[:space:]]+no' "$ssh_hardening" 2>/dev/null; then
        if grep -Eq '^[[:space:]]*PasswordAuthentication[[:space:]]+no' "$ssh_hardening" 2>/dev/null; then
            record_check "ssh-hardening" "PASS" "SSH root login and SSH password login disabled (SSH keys only)."
        else
            record_check "ssh-hardening" "PASS" "SSH root login disabled (90-oscar-hardening.conf; pass --ssh-keys-only to disable SSH password login)."
        fi
    else
        record_check "ssh-hardening" "WARN" "SSH root-login hardening drop-in not yet applied; run 'sudo bash oscar.sh prepare-host'."
    fi

    if compgen -G "${etc_dir}/sudoers.d/90-*" >/dev/null && grep -Rqs 'NOPASSWD:ALL' "${etc_dir}/sudoers.d/90-"* 2>/dev/null; then
        if $strict; then
            record_check "sudo-password-policy" "WARN" "Passwordless sudo (NOPASSWD:ALL) is active; run 'sudo bash oscar.sh prepare-host --require-sudo-password' on production sites."
        else
            record_check "sudo-password-policy" "PASS" "Passwordless sudo active (for production hardening, run 'sudo bash oscar.sh prepare-host --require-sudo-password')."
        fi
    else
        record_check "sudo-password-policy" "PASS" "Sudo requires explicit authentication (no 90-* NOPASSWD:ALL drop-in)."
    fi

    # 14. Gateway HTTPS TLS certificate expiration headroom
    local tls_cert_path=${OSCAR_GATEWAY_TLS_CERT_FILE:-"$script_dir/tls/server.crt"}
    if [[ -f $tls_cert_path ]]; then
        if command -v openssl >/dev/null 2>&1; then
            local end_str end_epoch now_epoch days_left
            end_str=$(openssl x509 -enddate -noout -in "$tls_cert_path" 2>/dev/null | sed 's/^notAfter=//')
            end_epoch=$(date -u -d "$end_str" +%s 2>/dev/null || echo '')
            now_epoch=$(date -u +%s)
            if [[ $end_epoch =~ ^[0-9]+$ ]]; then
                days_left=$(( (end_epoch - now_epoch) / 86400 ))
                if ((end_epoch <= now_epoch)); then
                    record_check "gateway-tls-cert" "FAIL" "Gateway TLS certificate ($tls_cert_path) EXPIRED on $end_str! Run 'sudo bash oscar.sh refresh-tls' immediately."
                elif ((days_left < 14)); then
                    record_check "gateway-tls-cert" "FAIL" "Gateway TLS certificate expires in ${days_left} day(s) ($end_str). Run 'sudo bash oscar.sh refresh-tls' immediately."
                elif ((days_left < 60)); then
                    record_check "gateway-tls-cert" "WARN" "Gateway TLS certificate expires in ${days_left} day(s) ($end_str). Schedule renewal with 'sudo bash oscar.sh refresh-tls'."
                else
                    record_check "gateway-tls-cert" "PASS" "Gateway TLS certificate valid for ${days_left} day(s) (expires $end_str)."
                fi
            else
                record_check "gateway-tls-cert" "WARN" "Could not parse expiration date from gateway TLS certificate ($tls_cert_path)."
            fi
        else
            record_check "gateway-tls-cert" "WARN" "openssl is not installed; cannot inspect gateway TLS certificate expiry."
        fi
    else
        record_check "gateway-tls-cert" "PASS" "Gateway TLS certificate not initialized yet (generated during 'sudo bash oscar.sh init')."
    fi

    # 15. PostgreSQL XID wraparound headroom (when local OSCAR stack is running)
    if [[ -z $host_root ]] && command -v docker >/dev/null 2>&1 && [[ -f "$script_dir/compose.yaml" && -f "$script_dir/.env" ]]; then
        local pg_cid
        pg_cid=$(docker compose --project-name oscar --project-directory "$script_dir" --env-file "$script_dir/.env" --file "$script_dir/compose.yaml" ps --status running --quiet postgres 2>/dev/null | tr -d '[:space:]' || true)
        if [[ -n $pg_cid ]]; then
            local xid_line xid_age db_size_pretty
            xid_line=$(docker exec "$pg_cid" sh -c 'PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password 2>/dev/null || true) psql -U oscar_bootstrap -d gis -tA -c "SELECT age(datfrozenxid)::text || '\''|'\'' || pg_size_pretty(pg_database_size('\''gis'\'')) FROM pg_database WHERE datname = '\''gis'\'';"' 2>/dev/null | tr -d '\r\n' || true)
            if [[ $xid_line == *'|'* ]]; then
                xid_age=${xid_line%%|*}
                db_size_pretty=${xid_line#*|}
                if [[ $xid_age =~ ^[0-9]+$ ]]; then
                    if ((xid_age >= 1200000000)); then
                        record_check "postgres-xid-headroom" "FAIL" "PostgreSQL age(datfrozenxid)=${xid_age} (gis=${db_size_pretty}) is approaching wraparound! Run manual VACUUM FREEZE immediately."
                    elif ((xid_age >= 800000000)); then
                        record_check "postgres-xid-headroom" "WARN" "PostgreSQL age(datfrozenxid)=${xid_age} (gis=${db_size_pretty}) is elevated; verify autovacuum is running."
                    else
                        record_check "postgres-xid-headroom" "PASS" "PostgreSQL XID headroom healthy (age(datfrozenxid)=${xid_age}, gis=${db_size_pretty})."
                    fi
                fi
            fi
        fi
    fi

    # 16. Systemd journald bounded storage retention
    local journald_dropin="${etc_dir}/systemd/journald.conf.d/oscar.conf"
    if [[ -f $journald_dropin && ! -L $journald_dropin ]] &&
       grep -Eq '^[[:space:]]*SystemMaxUse=' "$journald_dropin" &&
       grep -Eq '^[[:space:]]*MaxFileSec=' "$journald_dropin"; then
        record_check "journald-limits" "PASS" "Bounded systemd journald retention configured (/etc/systemd/journald.conf.d/oscar.conf)."
    else
        record_check "journald-limits" "WARN" "/etc/systemd/journald.conf.d/oscar.conf missing SystemMaxUse=256M / MaxFileSec=1month; run 'sudo bash oscar.sh prepare-host'."
    fi

    # 17. Hardware/kernel watchdog (RuntimeWatchdogSec when /dev/watchdog exists)
    local watchdog_dev=${OSCAR_UBUNTU_WATCHDOG_DEV:-${host_root}/dev/watchdog}
    local watchdog_dropin="${etc_dir}/systemd/system.conf.d/oscar-watchdog.conf"
    if [[ -e $watchdog_dev || -e "${watchdog_dev}0" ]]; then
        if [[ -f $watchdog_dropin && ! -L $watchdog_dropin ]] &&
           grep -Eq '^[[:space:]]*RuntimeWatchdogSec=[1-9]' "$watchdog_dropin"; then
            record_check "hardware-watchdog" "PASS" "Hardware watchdog configured (/etc/systemd/system.conf.d/oscar-watchdog.conf enables RuntimeWatchdogSec)."
        else
            record_check "hardware-watchdog" "WARN" "Hardware watchdog device (${watchdog_dev}) detected, but /etc/systemd/system.conf.d/oscar-watchdog.conf (RuntimeWatchdogSec=30s) is not configured; run 'sudo bash oscar.sh prepare-host'."
        fi
    else
        record_check "hardware-watchdog" "PASS" "No hardware watchdog device (${watchdog_dev}) detected on this host (skipped)."
    fi

    # 18. /etc/updatedb.conf PRUNEPATHS exclusion for Docker and OSCAR storage
    local updatedb_conf="${etc_dir}/updatedb.conf"
    local storage_root_prune
    storage_root_prune=$(resolve_oscar_storage_root)
    if [[ -f $updatedb_conf && ! -L $updatedb_conf ]]; then
        local prune_line missing_prune=()
        prune_line=$(awk -F= '/^[[:space:]]*PRUNEPATHS[[:space:]]*=/ {
            v = substr($0, index($0, "=") + 1)
            gsub(/^["'\''[:space:]]+|["'\''[:space:]]+$/, "", v)
            print " " v " "
            exit
        }' "$updatedb_conf" 2>/dev/null || true)
        [[ $prune_line == *" /var/lib/docker "* ]] || missing_prune+=("/var/lib/docker")
        [[ -z $storage_root_prune || $prune_line == *" $storage_root_prune "* ]] || missing_prune+=("$storage_root_prune")
        if ((${#missing_prune[@]} == 0)); then
            record_check "updatedb-prunepaths" "PASS" "/etc/updatedb.conf PRUNEPATHS excludes /var/lib/docker and ${storage_root_prune}."
        else
            record_check "updatedb-prunepaths" "WARN" "/etc/updatedb.conf PRUNEPATHS is missing: ${missing_prune[*]}; run 'sudo bash oscar.sh prepare-host' to prevent daily locate I/O storms."
        fi
    else
        record_check "updatedb-prunepaths" "PASS" "/etc/updatedb.conf not present (locate/plocate indexing not installed)."
    fi

    local pass_count=0 warn_count=0 fail_count=0 i
    for i in "${!check_ids[@]}"; do
        case "${check_statuses[$i]}" in
            PASS) ((pass_count += 1)) ;;
            WARN) ((warn_count += 1)) ;;
            FAIL) ((fail_count += 1)) ;;
        esac
    done

    if $json_out; then
        printf '{\n  "platform": "ubuntu-x86_64",\n  "pass": %d,\n  "warn": %d,\n  "fail": %d,\n  "stagedSiteNetplan": %s,\n  "checks": [\n' \
            "$pass_count" "$warn_count" "$fail_count" "$([[ -f $staged_netplan_file ]] && echo true || echo false)"
        for i in "${!check_ids[@]}"; do
            local comma=','
            ((i + 1 == ${#check_ids[@]})) && comma=''
            printf '    {"id": "%s", "status": "%s", "detail": "%s"}%s\n' \
                "$(json_escape "${check_ids[$i]}")" \
                "$(json_escape "${check_statuses[$i]}")" \
                "$(json_escape "${check_details[$i]}")" \
                "$comma"
        done
        printf '  ]\n}\n'
    else
        printf 'OSCAR Ubuntu Host Readiness Audit\n'
        printf '=================================\n'
        for i in "${!check_ids[@]}"; do
            printf '[ %-4s ] %-27s %s\n' "${check_statuses[$i]}" "${check_ids[$i]}" "${check_details[$i]}"
        done
        printf '\nSummary: %d PASS, %d WARN, %d FAIL\n' "$pass_count" "$warn_count" "$fail_count"
    fi

    if ((fail_count > 0)); then
        return 1
    fi
    if $strict && ((warn_count > 0)); then
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# 2. PREPARE-HOST
# ---------------------------------------------------------------------------
install_packages_offline_dir() {
    local dir=$1
    [[ -d $dir ]] || return 1
    local debs=() deb pkg_name installed_state
    while IFS= read -r -d '' deb; do
        pkg_name=$(dpkg-deb -f "$deb" Package 2>/dev/null || true)
        if [[ -n $pkg_name ]]; then
            installed_state=$(dpkg-query -W -f='${Status}' "$pkg_name" 2>/dev/null || true)
            if [[ $installed_state == "install ok installed" ]]; then
                continue
            fi
        fi
        debs+=("$deb")
    done < <(find "$dir" -maxdepth 1 -type f -name '*.deb' -print0 | sort -z)

    if ((${#debs[@]} > 0)); then
        info "Installing ${#debs[@]} bundled offline .deb package(s) from ${dir}..."
        DEBIAN_FRONTEND=noninteractive dpkg -i --skip-same-version --refuse-downgrade "${debs[@]}" || \
            DEBIAN_FRONTEND=noninteractive dpkg --configure -a
    fi
    return 0
}

run_prepare_host() {
    local offline_mode=auto expand_lvm=false configure_ufw=false hold_docker=false
    local require_sudo_pw=false ssh_keys_only=false ufw_ssh_cidr='' ufw_disable_ssh=false
    while (($# > 0)); do
        case "$1" in
            --offline) offline_mode=true; shift ;;
            --online) offline_mode=false; shift ;;
            --expand-lvm) expand_lvm=true; shift ;;
            --configure-ufw) configure_ufw=true; shift ;;
            --hold-docker) hold_docker=true; shift ;;
            --require-sudo-password) require_sudo_pw=true; shift ;;
            --ssh-keys-only) ssh_keys_only=true; shift ;;
            --ufw-ssh-cidr) ufw_ssh_cidr=${2:?missing CIDR for --ufw-ssh-cidr}; configure_ufw=true; shift 2 ;;
            --ufw-disable-ssh) ufw_disable_ssh=true; configure_ufw=true; shift ;;
            -h|--help)
                cat <<'EOF'
Usage: sudo bash oscar.sh prepare-host [options]

Options:
  --expand-lvm             Expand Ubuntu's default 100 GiB root LVM logical volume to 100% of free NVMe space
  --configure-ufw          Allow OpenSSH (22/tcp), HTTP (80/tcp), and HTTPS (443/tcp) in UFW and enable UFW
  --ufw-ssh-cidr CIDR      Restrict OpenSSH (22/tcp) in UFW strictly to management subnet/host CIDR (implies --configure-ufw)
  --ufw-disable-ssh        Block inbound OpenSSH (22/tcp) in UFW for local-console-only portals (implies --configure-ufw)
  --require-sudo-password  Remove autoinstall NOPASSWD:ALL sudoers drop-in so sudo requires OS password re-entry
  --ssh-keys-only          Disable SSH password login in sshd_config.d (verifies authorized_keys exists first)
  --offline                Install Docker & field utilities strictly from bundled installers/ubuntu-<24.04|26.04>-x86_64/*.deb
  --hold-docker            Pin docker-ce & containerd.io via apt-mark hold so background APT runs never restart containers
EOF
                return 0
                ;;
            *) fail "Unknown prepare-host option: $1" ;;
        esac
    done

    require_linux
    require_root

    local host_os_ver='24.04'
    if [[ -f "${etc_dir}/os-release" ]]; then
        host_os_ver=$(. "${etc_dir}/os-release" && printf '%s' "${VERSION_ID:-24.04}")
    fi
    local docker_deb_dir="$script_dir/installers/ubuntu-${host_os_ver}-x86_64"
    local tools_deb_dir="$docker_deb_dir/host-tools"
    if [[ $offline_mode == auto ]]; then
        if [[ -d $docker_deb_dir ]] && compgen -G "${docker_deb_dir}/*.deb" >/dev/null; then
            offline_mode=true
        else
            offline_mode=false
        fi
    fi

    # 1. Remove Snap Docker if installed and idle
    if [[ -z $host_root ]] && command -v snap >/dev/null 2>&1 && snap list docker >/dev/null 2>&1; then
        info "Removing Snap-confined Docker so official APT Docker Engine can manage volumes cleanly..."
        snap remove --purge docker
    fi

    # 2. Install Docker Engine + Compose v2 + field utilities (online APT or offline bundled .debs)
    if [[ -z $host_root ]]; then
        if [[ $offline_mode == true ]]; then
            info "Preparing packages from local offline bundle for Ubuntu ${host_os_ver} (zero internet required)..."
            if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
                [[ -d $docker_deb_dir ]] || fail "Offline mode requested for Ubuntu ${host_os_ver}, but ${docker_deb_dir} was not found. Use an Ubuntu dual-LTS offline bundle (oscar-<version>-ubuntu-x86_64-offline-full.zip)."
                install_packages_offline_dir "$docker_deb_dir"
            fi
            [[ -d $tools_deb_dir ]] && install_packages_offline_dir "$tools_deb_dir" || true
        else
            info "Installing official APT Docker Engine, Compose v2, chrony, openssh-server, and field NIC tools..."
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y
            apt-get install -y ca-certificates curl gnupg openssh-server chrony ethtool nmap arp-scan jq ntfs-3g rsync ufw lsb-release wpasupplicant iw wireless-regdb
            if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
                install -m 0755 -d /etc/apt/keyrings
                if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
                    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
                    chmod a+r /etc/apt/keyrings/docker.asc
                fi
                local codename arch
                codename=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-noble}")
                arch=$(dpkg --print-architecture)
                cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable
EOF
                apt-get update -y
                apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
            fi
        fi

        if $hold_docker; then
            apt-mark hold docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin 2>/dev/null || true
        fi
    fi

    # 3. Expand LVM root LV if requested
    if $expand_lvm && [[ -z $host_root ]]; then
        local unalloc_gib root_src fstype
        unalloc_gib=$(detect_lvm_unallocated_gib)
        if ((unalloc_gib >= 2)); then
            root_src=$(findmnt -n -o SOURCE /)
            fstype=$(findmnt -n -o FSTYPE /)
            info "Expanding ${root_src} (${fstype}) to reclaim ${unalloc_gib} GiB of unallocated LVM space..."
            lvextend -l +100%FREE "$root_src"
            case "$fstype" in
                ext4|ext3) resize2fs "$root_src" ;;
                xfs) xfs_growfs / ;;
                *) warn "Expanded LV ${root_src}; run your filesystem's online grow tool for ${fstype}." ;;
            esac
        else
            info "LVM check: no unallocated volume-group space detected (nothing to expand)."
        fi
    fi

    # 4. Bounded Docker JSON log rotation & live-restore (/etc/docker/daemon.json)
    mkdir -p "${etc_dir}/docker"
    local daemon_json="${etc_dir}/docker/daemon.json" daemon_changed=false swarm_active=false
    if [[ -z $host_root ]] && command -v docker >/dev/null 2>&1; then
        if [[ $(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || true) == "active" ]]; then
            swarm_active=true
        fi
    fi
    if [[ ! -f $daemon_json ]]; then
        if $swarm_active; then
            cat > "$daemon_json" <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "5"
  }
}
EOF
        else
            cat > "$daemon_json" <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "5"
  },
  "live-restore": true
}
EOF
        fi
        chmod 0644 "$daemon_json"
        daemon_changed=true
    elif command -v python3 >/dev/null 2>&1; then
        local merge_status
        merge_status=$(python3 - "$daemon_json" "$swarm_active" <<'PY' 2>/dev/null || true
import json, os, pathlib, secrets, sys

p = pathlib.Path(sys.argv[1])
swarm_active = sys.argv[2] == "true"
if p.is_symlink():
    raise SystemExit(2)
data = json.loads(p.read_text(encoding="utf-8"))
if not isinstance(data, dict):
    raise SystemExit(2)
changed = False
if "log-driver" not in data:
    data["log-driver"] = "json-file"
    changed = True
opts = data.get("log-opts")
if not isinstance(opts, dict):
    opts = {}
    data["log-opts"] = opts
    changed = True
if "max-size" not in opts:
    opts["max-size"] = "50m"
    changed = True
if "max-file" not in opts:
    opts["max-file"] = "5"
    changed = True
if not swarm_active and "live-restore" not in data:
    data["live-restore"] = True
    changed = True
if changed:
    tmp = p.parent / f".daemon.json.tmp.{secrets.token_hex(8)}"
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o644)
    os.replace(tmp, p)
    print("CHANGED")
else:
    print("UNCHANGED")
PY
)
        [[ $merge_status == CHANGED ]] && daemon_changed=true
    fi

    # 5. Mask sleep/suspend/hibernate + laptop/KVM lid-close ignore
    mkdir -p "${etc_dir}/systemd/logind.conf.d"
    cat > "${etc_dir}/systemd/logind.conf.d/oscar-nosleep.conf" <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
    chmod 0644 "${etc_dir}/systemd/logind.conf.d/oscar-nosleep.conf"

    # 6. Prevent unattended-upgrades from automatically rebooting a 24/7 portal
    mkdir -p "${etc_dir}/apt/apt.conf.d"
    cat > "${etc_dir}/apt/apt.conf.d/52oscar-unattended-upgrades" <<'EOF'
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::SyslogEnable "true";
EOF
    chmod 0644 "${etc_dir}/apt/apt.conf.d/52oscar-unattended-upgrades"

    # 7. Kernel socket buffers (100 RTSP cameras + 50 RPMs), inotify, & swappiness
    mkdir -p "${etc_dir}/sysctl.d"
    cat > "${etc_dir}/sysctl.d/90-oscar.conf" <<'EOF'
# OSCAR 24/7 Portal Tuning (50 RPM lanes + 100 H.264 RTSP cameras + PostgreSQL/DuckDB)
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.netdev_max_backlog = 16384
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
vm.swappiness = 10
EOF
    chmod 0644 "${etc_dir}/sysctl.d/90-oscar.conf"

    # 8. Bound systemd-networkd-wait-online so air-gapped / unplugged-NIC boots never stall 120s
    mkdir -p "${etc_dir}/systemd/system/systemd-networkd-wait-online.service.d"
    cat > "${etc_dir}/systemd/system/systemd-networkd-wait-online.service.d/oscar-timeout.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=/lib/systemd/systemd-networkd-wait-online --any --timeout=10
EOF
    chmod 0644 "${etc_dir}/systemd/system/systemd-networkd-wait-online.service.d/oscar-timeout.conf"

    # 9. Air-gapped chrony local orphan clock fallback + boot-only NTP step guardrail
    mkdir -p "${etc_dir}/chrony/conf.d"
    cat > "${etc_dir}/chrony/conf.d/90-oscar-airgap.conf" <<'EOF'
# Allow chrony to maintain a stable local reference if deployed on an air-gapped site without NTP,
# and restrict clock stepping strictly to the first 3 boot updates so live operation always slews smoothly.
local stratum 10
makestep 1.0 3
EOF
    chmod 0644 "${etc_dir}/chrony/conf.d/90-oscar-airgap.conf"

    # 9b. Bounded systemd journald retention (prevents unbounded /var/log/journal growth)
    mkdir -p "${etc_dir}/systemd/journald.conf.d"
    cat > "${etc_dir}/systemd/journald.conf.d/oscar.conf" <<'EOF'
[Journal]
SystemMaxUse=256M
MaxFileSec=1month
EOF
    chmod 0644 "${etc_dir}/systemd/journald.conf.d/oscar.conf"

    # 9c. Hardware/kernel watchdog (enabled when /dev/watchdog exists)
    local watchdog_dev=${OSCAR_UBUNTU_WATCHDOG_DEV:-${host_root}/dev/watchdog}
    if [[ -e $watchdog_dev || -e "${watchdog_dev}0" ]]; then
        mkdir -p "${etc_dir}/systemd/system.conf.d"
        cat > "${etc_dir}/systemd/system.conf.d/oscar-watchdog.conf" <<'EOF'
[Manager]
RuntimeWatchdogSec=30s
RebootWatchdogSec=5min
EOF
        chmod 0644 "${etc_dir}/systemd/system.conf.d/oscar-watchdog.conf"
    fi

    # 9d. Exclude Docker overlayfs and OSCAR storage from daily updatedb/plocate scans
    local updatedb_conf="${etc_dir}/updatedb.conf"
    local storage_root_prune
    storage_root_prune=$(resolve_oscar_storage_root)
    if [[ -f $updatedb_conf && ! -L $updatedb_conf ]]; then
        if command -v python3 >/dev/null 2>&1; then
            python3 - "$updatedb_conf" "/var/lib/docker" "$storage_root_prune" <<'PY'
import os, pathlib, re, secrets, sys

p = pathlib.Path(sys.argv[1])
targets = [t for t in sys.argv[2:] if t]
text = p.read_text(encoding="utf-8")
lines = text.splitlines(keepends=True)
found = False
changed = False
out = []
for line in lines:
    m = re.match(r'^(\s*PRUNEPATHS\s*=\s*")([^"]*)(".*)$', line.rstrip("\r\n"))
    if m and not found:
        found = True
        tokens = m.group(2).split()
        for t in targets:
            if t not in tokens:
                tokens.append(t)
                changed = True
        newline = "\r\n" if line.endswith("\r\n") else "\n"
        out.append(f'{m.group(1)}{" ".join(tokens)}{m.group(3)}{newline}')
    else:
        out.append(line)
if not found and targets:
    if out and not out[-1].endswith("\n"):
        out[-1] += "\n"
    out.append(f'PRUNEPATHS="{" ".join(targets)}"\n')
    changed = True
if changed:
    tmp = p.parent / f".updatedb.conf.tmp.{secrets.token_hex(8)}"
    tmp.write_text("".join(out), encoding="utf-8")
    os.chmod(tmp, 0o644)
    os.replace(tmp, p)
PY
        fi
    fi

    # 10. USB-to-NVMe Bulk-Only Transport (:u) + No-LPM (:k) stability quirks
    mkdir -p "${etc_dir}/modprobe.d" "${etc_dir}/default/grub.d" "${etc_dir}/udev/rules.d"
    cat > "${etc_dir}/modprobe.d/oscar-usb-nvme-quirks.conf" <<'EOF'
# Force Bulk-Only Transport (no UAS) and disable USB3 U1/U2 Link Power Management
# on Realtek RTL9210, JMicron JMS583/562/578, and ASMedia ASM2362 NVMe enclosures.
options usb-storage quirks=0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u
options usbcore quirks=0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k
EOF
    chmod 0644 "${etc_dir}/modprobe.d/oscar-usb-nvme-quirks.conf"
    cat > "${etc_dir}/default/grub.d/90-oscar-usb-quirks.cfg" <<'EOF'
GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT} usb-storage.quirks=0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u usbcore.quirks=0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k"
EOF
    chmod 0644 "${etc_dir}/default/grub.d/90-oscar-usb-quirks.cfg"
    cat > "${etc_dir}/udev/rules.d/98-oscar-usb-nosuspend.rules" <<'EOF'
ACTION=="add", SUBSYSTEM=="usb", ATTR{bInterfaceClass}=="08", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add", SUBSYSTEM=="usb", DRIVERS=="uas|usb-storage", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ENV{ID_BUS}=="usb", TEST=="queue/max_sectors_kb", ATTR{queue/max_sectors_kb}="1024"
ACTION=="add|change", SUBSYSTEM=="scsi_disk", DRIVERS=="sd", ENV{ID_BUS}=="usb", TEST=="provisioning_mode", ATTR{provisioning_mode}="disabled"
EOF
    chmod 0644 "${etc_dir}/udev/rules.d/98-oscar-usb-nosuspend.rules"

    # 11. SSH root-login & optional SSH key-only hardening + sudo password enforcement
    mkdir -p "${etc_dir}/ssh/sshd_config.d"
    local ssh_dropin="${etc_dir}/ssh/sshd_config.d/90-oscar-hardening.conf"
    if $ssh_keys_only; then
        local found_auth_key=false ak_file
        for ak_file in "${host_root}"/home/*/.ssh/authorized_keys "${host_root}"/root/.ssh/authorized_keys; do
            if [[ -s $ak_file ]] && grep -Eq '^[[:space:]]*ssh-|^[[:space:]]*ecdsa-|^[[:space:]]*sk-' "$ak_file" 2>/dev/null; then
                found_auth_key=true
                break
            fi
        done
        $found_auth_key || fail "Refusing --ssh-keys-only because no non-empty ~/.ssh/authorized_keys file was found (prevents SSH lockout)."
        cat > "$ssh_dropin" <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
X11Forwarding no
MaxAuthTries 4
EOF
    elif [[ ! -f $ssh_dropin ]]; then
        cat > "$ssh_dropin" <<'EOF'
PermitRootLogin no
X11Forwarding no
MaxAuthTries 4
EOF
    fi
    chmod 0644 "$ssh_dropin"

    if $require_sudo_pw; then
        local sudo_dropin target_sudo_user shadow_pw
        for sudo_dropin in "${etc_dir}"/sudoers.d/90-*; do
            [[ -f $sudo_dropin ]] || continue
            grep -Fq 'NOPASSWD:ALL' "$sudo_dropin" 2>/dev/null || continue
            target_sudo_user=$(awk '{print $1; exit}' "$sudo_dropin")
            if [[ -z $host_root && -n $target_sudo_user ]]; then
                id -nG "$target_sudo_user" 2>/dev/null | tr ' ' '\n' | grep -Fxq 'sudo' || usermod -aG sudo "$target_sudo_user"
                shadow_pw=$(awk -F: -v u="$target_sudo_user" '$1 == u {print $2; exit}' "${etc_dir}/shadow" 2>/dev/null || true)
                [[ -n $shadow_pw && $shadow_pw != '!'* && $shadow_pw != '*'* ]] || \
                    fail "Refusing --require-sudo-password because '$target_sudo_user' has no local password set in /etc/shadow (run 'sudo passwd $target_sudo_user' first)."
            fi
            info "Removing passwordless sudo drop-in ${sudo_dropin} so sudo requires OS password authentication..."
            rm -f -- "$sudo_dropin"
        done
    fi

    if [[ -z $host_root ]]; then
        modprobe usb_storage 2>/dev/null || true
        [[ -w /sys/module/usb_storage/parameters/quirks ]] && echo "0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u" >/sys/module/usb_storage/parameters/quirks 2>/dev/null || true
        [[ -w /sys/module/usbcore/parameters/quirks ]] && echo "0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k" >/sys/module/usbcore/parameters/quirks 2>/dev/null || true
        udevadm control --reload-rules >/dev/null 2>&1 || true
        command -v update-grub >/dev/null 2>&1 && update-grub >/dev/null 2>&1 || true
        sysctl --system >/dev/null 2>&1 || true
        systemctl daemon-reload || true
        systemctl restart systemd-journald >/dev/null 2>&1 || true
        systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1 || true
        systemctl enable --now docker >/dev/null 2>&1 || true
        if $daemon_changed && ! docker ps -q --filter label=com.docker.compose.project=oscar | grep -q .; then
            systemctl restart docker || true
        fi
        systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now sshd >/dev/null 2>&1 || true
        systemctl reload ssh >/dev/null 2>&1 || systemctl reload sshd >/dev/null 2>&1 || true
        systemctl enable --now fstrim.timer >/dev/null 2>&1 || true
        if systemctl list-unit-files chrony.service >/dev/null 2>&1; then
            systemctl enable --now chrony >/dev/null 2>&1 || true
            systemctl restart chrony >/dev/null 2>&1 || true
        fi
        if $configure_ufw && command -v ufw >/dev/null 2>&1; then
            if $ufw_disable_ssh; then
                info "Configuring UFW host firewall (blocking inbound 22/tcp SSH; allowing 80/tcp HTTP redirect & 443/tcp HTTPS)..."
                ufw delete allow 22/tcp >/dev/null 2>&1 || true
                ufw deny 22/tcp >/dev/null
            elif [[ -n $ufw_ssh_cidr ]]; then
                info "Configuring UFW host firewall (restricting 22/tcp SSH to ${ufw_ssh_cidr}; allowing 80/tcp & 443/tcp)..."
                ufw delete allow 22/tcp >/dev/null 2>&1 || true
                ufw allow from "$ufw_ssh_cidr" to any port 22 proto tcp >/dev/null
            else
                info "Configuring UFW host firewall (allowing 22/tcp SSH, 80/tcp HTTP redirect, 443/tcp HTTPS)..."
                ufw allow 22/tcp >/dev/null
            fi
            ufw allow 80/tcp >/dev/null
            ufw allow 443/tcp >/dev/null
            ufw --force enable >/dev/null
        fi
    fi

    info "Ubuntu ${host_os_ver} host preparation complete."
    run_host_check --allow-dhcp || true
}

# ---------------------------------------------------------------------------
# 3. IDENTIFY-NICS (Physical Port Mapping & Live Cable Plug/Unplug Detector)
# ---------------------------------------------------------------------------
print_nic_table() {
    printf '%-12s %-9s %-12s %-10s %-19s %-22s %s\n' \
        "INTERFACE" "TYPE" "CABLE" "SPEED" "MAC ADDRESS" "CURRENT IPv4 (MODE)" "HARDWARE"
    printf '%-12s %-9s %-12s %-10s %-19s %-22s %s\n' \
        "------------" "---------" "------------" "----------" "-------------------" "----------------------" "------------------------"
    local nic ip_str origin
    while IFS= read -r nic; do
        [[ -n $nic ]] || continue
        ip_str=$(nic_ipv4_summary "$nic")
        origin=$(nic_ipv4_origin "$nic")
        [[ $ip_str == '-' ]] || ip_str="${ip_str} (${origin})"
        printf '%-12s %-9s %-12s %-10s %-19s %-22s %s\n' \
            "$nic" \
            "$(nic_type "$nic")" \
            "$(nic_carrier_label "$nic")" \
            "$(nic_speed_label "$nic")" \
            "$(nic_mac "$nic")" \
            "$ip_str" \
            "$(nic_hw_desc "$nic")"
    done < <(list_physical_nics)
}

run_identify_nics() {
    local watch_secs=0 blink_nic=''
    while (($# > 0)); do
        case "$1" in
            --watch)
                if [[ ${2:-} =~ ^[0-9]+$ ]]; then watch_secs=$2; shift 2; else watch_secs=60; shift; fi
                ;;
            --blink)
                blink_nic=${2:?missing interface name for --blink}; shift 2
                ;;
            -h|--help)
                cat <<'EOF'
Usage:
  sudo bash oscar.sh identify-nics                Show all physical Ethernet/Wi-Fi ports, MACs, and cable state
  sudo bash oscar.sh identify-nics --watch [SEC]  Watch live cable plug/unplug events (label physical RJ45 ports!)
  sudo bash oscar.sh identify-nics --blink <NIC>  Blink the RJ45 port LED for 15 seconds (when NIC driver supports it)
EOF
                return 0
                ;;
            *) fail "Unknown identify-nics option: $1" ;;
        esac
    done

    require_linux
    print_nic_table

    if [[ -n $blink_nic ]]; then
        require_root
        valid_iface_name "$blink_nic" || fail "Invalid interface name: $blink_nic"
        command -v ethtool >/dev/null 2>&1 || fail "ethtool is not installed. Run 'sudo bash oscar.sh prepare-host' first."
        info "Blinking physical RJ45 LED on ${blink_nic} for 15 seconds..."
        ethtool --identify "$blink_nic" 15 || warn "Driver for ${blink_nic} does not support LED blink; use '--watch' and plug/unplug a cable instead."
        return 0
    fi

    if ((watch_secs > 0)); then
        printf '\nWatching physical cable state for %d seconds (Ctrl+C to stop early)...\n' "$watch_secs"
        printf 'Tip: Plug or unplug ONE Ethernet cable at a time and label the physical port with tape.\n\n'
        declare -A prev_state=()
        local nic cur elapsed=0
        while IFS= read -r nic; do
            [[ -n $nic ]] || continue
            prev_state["$nic"]=$(nic_carrier_label "$nic")
        done < <(list_physical_nics)

        while ((elapsed < watch_secs)); do
            sleep 1
            ((elapsed += 1))
            while IFS= read -r nic; do
                [[ -n $nic ]] || continue
                cur=$(nic_carrier_label "$nic")
                if [[ ${prev_state["$nic"]:-unknown} != "$cur" ]]; then
                    printf '[%s] >>> %s changed to %-10s (MAC %s, speed %s) <<<\n' \
                        "$(date +%H:%M:%S)" "$nic" "$cur" "$(nic_mac "$nic")" "$(nic_speed_label "$nic")"
                    prev_state["$nic"]=$cur
                fi
            done < <(list_physical_nics)
        done
    fi
}

# ---------------------------------------------------------------------------
# 4. STAGE-SITE-NETWORK & APPLY-SITE-NETWORK & ROLLBACK-NETWORK
# ---------------------------------------------------------------------------
prompt_default() {
    local prompt=$1 default_val=${2:-} reply=''
    if [[ -n $default_val ]]; then
        printf '%s [%s]: ' "$prompt" "$default_val" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    IFS= read -r reply || true
    reply=${reply%$'\r'}
    printf '%s' "${reply:-$default_val}"
}

validate_netplan_yaml_file() {
    local yaml_file=$1
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import netplan' >/dev/null 2>&1; then
        python3 - "$yaml_file" <<'PY' >/dev/null 2>&1
import netplan, sys
parser = netplan.Parser()
parser.load_yaml(sys.argv[1])
state = netplan.State()
state.import_parser_results(parser)
PY
        return $?
    fi
    grep -Eq '^network:[[:space:]]*$' "$yaml_file" && grep -Eq '^[[:space:]]+version:[[:space:]]*2[[:space:]]*$' "$yaml_file"
}

write_staged_netplan() {
    local renderer=$1 primary_nic=$2 primary_cidr=$3 primary_gw=$4 primary_dns=$5 sensor_nic=$6 sensor_cidr=$7 site_hostname=$8
    mkdir -p "$staged_netplan_dir"
    chmod 0700 "$staged_netplan_dir"

    local tmp_yaml="${staged_netplan_file}.tmp.$$"
    {
        printf '# Generated by OSCAR stage-site-network (%s)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '# Staged off-site (e.g., hotel room) without disrupting current DHCP/Wi-Fi.\n'
        printf '# Activate on arrival at the site with: sudo bash oscar.sh apply-site-network\n'
        printf 'network:\n'
        printf '  version: 2\n'
        printf '  renderer: %s\n' "$renderer"
        printf '  ethernets:\n'
        printf '    %s:\n' "$primary_nic"
        printf '      dhcp4: false\n'
        printf '      dhcp6: false\n'
        printf '      optional: true\n'
        printf '      addresses:\n'
        printf '        - %s\n' "$primary_cidr"
        if [[ -n $primary_gw ]]; then
            printf '      routes:\n'
            printf '        - to: default\n'
            printf '          via: %s\n' "$primary_gw"
        fi
        if [[ -n $primary_dns ]]; then
            printf '      nameservers:\n'
            printf '        addresses:\n'
            local dns_entry
            IFS=', ' read -r -a dns_list <<<"$primary_dns"
            for dns_entry in "${dns_list[@]}"; do
                [[ -n $dns_entry ]] || continue
                printf '          - %s\n' "$dns_entry"
            done
        fi
        if [[ -n $sensor_nic && -n $sensor_cidr ]]; then
            printf '    %s:\n' "$sensor_nic"
            printf '      dhcp4: false\n'
            printf '      dhcp6: false\n'
            printf '      # Isolated RPM & camera sensor network: intentionally NO default gateway\n'
            printf '      # and optional: true so boot never hangs when switches power up after server.\n'
            printf '      optional: true\n'
            printf '      addresses:\n'
            printf '        - %s\n' "$sensor_cidr"
        fi
    } > "$tmp_yaml"
    chmod 0600 "$tmp_yaml"

    if ! validate_netplan_yaml_file "$tmp_yaml"; then
        rm -f -- "$tmp_yaml"
        fail "Generated Netplan YAML failed Netplan schema validation. Check NIC names and IP addresses."
    fi

    mv -f "$tmp_yaml" "$staged_netplan_file"
    {
        printf 'PRIMARY_NIC=%s\n' "$primary_nic"
        printf 'PRIMARY_IP_CIDR=%s\n' "$primary_cidr"
        printf 'PRIMARY_GATEWAY=%s\n' "$primary_gw"
        printf 'PRIMARY_DNS=%s\n' "$primary_dns"
        printf 'SENSOR_NIC=%s\n' "$sensor_nic"
        printf 'SENSOR_IP_CIDR=%s\n' "$sensor_cidr"
        printf 'OSCAR_SITE_HOSTNAME=%s\n' "$site_hostname"
    } > "$staged_summary_file"
    chmod 0600 "$staged_summary_file"
}

run_stage_site_network() {
    local config_file='' from_netplan=''
    local primary_nic='' primary_cidr='' primary_gw='' primary_dns='' sensor_nic='' sensor_cidr='' site_hostname=''
    while (($# > 0)); do
        case "$1" in
            --config) config_file=${2:?missing file path for --config}; shift 2 ;;
            --from-netplan) from_netplan=${2:?missing YAML path for --from-netplan}; shift 2 ;;
            --primary-nic) primary_nic=${2:?}; shift 2 ;;
            --primary-ip) primary_cidr=${2:?}; shift 2 ;;
            --primary-gateway) primary_gw=${2:-}; shift 2 ;;
            --primary-dns) primary_dns=${2:-}; shift 2 ;;
            --sensor-nic) sensor_nic=${2:-}; shift 2 ;;
            --sensor-ip) sensor_cidr=${2:-}; shift 2 ;;
            --hostname) site_hostname=${2:-}; shift 2 ;;
            -h|--help)
                cat <<'EOF'
Usage:
  sudo bash oscar.sh stage-site-network
      Interactive step-by-step wizard (safe to run in a hotel room — keeps current Wi-Fi/DHCP active!)

  sudo bash oscar.sh stage-site-network --config ubuntu/site-network.env
      Stage from a simple KEY=VALUE worksheet file

  sudo bash oscar.sh stage-site-network --from-netplan my-site.yaml
      Stage an existing Netplan v2 YAML file after validating syntax
EOF
                return 0
                ;;
            *) fail "Unknown stage-site-network option: $1" ;;
        esac
    done

    require_linux
    require_root

    if [[ -n $from_netplan ]]; then
        [[ -f $from_netplan ]] || fail "Netplan file not found: $from_netplan"
        mkdir -p "$staged_netplan_dir"
        chmod 0700 "$staged_netplan_dir"
        if ! validate_netplan_yaml_file "$from_netplan"; then
            fail "Provided YAML failed Netplan schema validation: $from_netplan"
        fi
        cp "$from_netplan" "$staged_netplan_file"
        chmod 0600 "$staged_netplan_file"
        info "Staged custom Netplan file to ${staged_netplan_file} (current network NOT changed yet)."
    else
        if [[ -n $config_file ]]; then
            [[ -f $config_file ]] || fail "Config file not found: $config_file"
            while IFS='=' read -r k v || [[ -n ${k:-} ]]; do
                k=${k//[[:space:]]/}
                [[ -z $k || $k == \#* ]] && continue
                v=${v%$'\r'}
                v=${v#\"}
                v=${v%\"}
                v=${v#\'}
                v=${v%\'}
                case "$k" in
                    PRIMARY_NIC) primary_nic=$v ;;
                    PRIMARY_IP_CIDR) primary_cidr=$v ;;
                    PRIMARY_GATEWAY) primary_gw=$v ;;
                    PRIMARY_DNS) primary_dns=$v ;;
                    SENSOR_NIC) sensor_nic=$v ;;
                    SENSOR_IP_CIDR) sensor_cidr=$v ;;
                    OSCAR_SITE_HOSTNAME) site_hostname=$v ;;
                esac
            done < "$config_file"
        elif [[ -z $primary_nic && -t 0 ]]; then
            printf '\nOSCAR Off-Site / Hotel-Room Site Network Staging Wizard\n'
            printf '=======================================================\n'
            printf 'Current network adapters on this machine:\n\n'
            print_nic_table || true
            printf '\nNOTE: Saving this plan will NOT change your active hotel Wi-Fi/DHCP connection.\n'
            printf '      It prepares /etc/oscar/staged-netplan/90-oscar-site.yaml for one-command\n'
            printf '      activation once you arrive on-site.\n\n'

            local first_eth
            first_eth=$(list_physical_nics | while read -r n; do [[ $(nic_type "$n") == ethernet ]] && { echo "$n"; break; }; done || true)
            primary_nic=$(prompt_default "1) Primary / Operator LAN Ethernet interface name" "${first_eth:-enp1s0}")
            local raw_ip raw_mask
            raw_ip=$(prompt_default "2) On-site Primary Static IPv4 (e.g. 10.20.30.10/24 or 10.20.30.10)" "")
            if [[ $raw_ip != */* ]]; then
                raw_mask=$(prompt_default "   Subnet mask or prefix (e.g. 255.255.255.0 or 24)" "24")
                primary_cidr="${raw_ip}/${raw_mask#/}"
            else
                primary_cidr=$raw_ip
            fi
            primary_gw=$(prompt_default "3) On-site Default Gateway IPv4 (press Enter if offline/no router)" "")
            primary_dns=$(prompt_default "4) On-site DNS Server IPv4s, comma-separated (press Enter if offline)" "")

            local has_sensor
            has_sensor=$(prompt_default "5) Configure a 2nd dedicated Ethernet NIC for RPMs & Cameras? (y/N)" "N")
            if [[ $has_sensor =~ ^[Yy] ]]; then
                sensor_nic=$(prompt_default "   Sensor Ethernet interface name (must differ from ${primary_nic})" "")
                raw_ip=$(prompt_default "   Sensor Static IPv4 (e.g. 192.168.50.10/24 or 192.168.50.10)" "")
                if [[ $raw_ip != */* ]]; then
                    raw_mask=$(prompt_default "   Sensor subnet mask or prefix (e.g. 255.255.255.0 or 24)" "24")
                    sensor_cidr="${raw_ip}/${raw_mask#/}"
                else
                    sensor_cidr=$raw_ip
                fi
            fi
            site_hostname=$(prompt_default "6) On-site OSCAR hostname" "oscar.local")
        fi

        valid_iface_name "$primary_nic" || fail "Invalid PRIMARY_NIC '${primary_nic}'."
        primary_cidr=$(normalize_ipv4_cidr "$primary_cidr") || fail "Invalid PRIMARY_IP_CIDR '${primary_cidr}'. Use CIDR (10.20.30.10/24) or IP/Netmask (10.20.30.10/255.255.255.0)."
        if [[ -n $primary_gw ]]; then
            is_ipv4 "$primary_gw" || fail "Invalid PRIMARY_GATEWAY IPv4: ${primary_gw}"
        fi
        if [[ -n $primary_dns ]]; then
            local d
            IFS=', ' read -r -a dlist <<<"$primary_dns"
            for d in "${dlist[@]}"; do
                [[ -n $d ]] || continue
                is_ipv4 "$d" || fail "Invalid DNS IPv4 address: ${d}"
            done
        fi
        if [[ -n $sensor_nic || -n $sensor_cidr ]]; then
            [[ -n $sensor_nic && -n $sensor_cidr ]] || fail "Both SENSOR_NIC and SENSOR_IP_CIDR are required when configuring a second NIC."
            valid_iface_name "$sensor_nic" || fail "Invalid SENSOR_NIC '${sensor_nic}'."
            [[ $sensor_nic != "$primary_nic" ]] || fail "SENSOR_NIC (${sensor_nic}) must be a different port than PRIMARY_NIC (${primary_nic})."
            sensor_cidr=$(normalize_ipv4_cidr "$sensor_cidr") || fail "Invalid SENSOR_IP_CIDR '${sensor_cidr}'."
        fi

        local renderer
        renderer=$(detect_netplan_renderer)
        write_staged_netplan "$renderer" "$primary_nic" "$primary_cidr" "$primary_gw" "$primary_dns" "$sensor_nic" "$sensor_cidr" "${site_hostname:-oscar.local}"
        info "Validated and staged on-site Netplan configuration -> ${staged_netplan_file}"
    fi

    local san_args=() ip
    while IFS= read -r ip; do
        [[ -n $ip ]] && san_args+=("--tls-san" "$ip")
    done < <(extract_staged_ips "$staged_netplan_file")

    if [[ -z $host_root && -f "$script_dir/.oscar-init-state" && -f "$script_dir/oscar-setup.sh" ]]; then
        info "Updating existing OSCAR TLS certificate SANs so ${staged_netplan_file} IPs are pre-trusted..."
        bash "$script_dir/oscar-setup.sh" refresh-tls "${san_args[@]}"
    else
        printf '\nNext Steps While Still Off-Site / In the Hotel Room:\n'
        printf '  1) Initialize OSCAR (automatically embeds your staged on-site IPs into TLS):\n'
        printf '       sudo bash oscar.sh init --hostname %s' "${site_hostname:-oscar.local}"
        for ip in "${san_args[@]}"; do printf ' %s' "$ip"; done
        printf '\n'
        printf '  2) Open OSCAR Viewer / Admin UI locally, pre-load your RPM & Camera Lane CSV, and add users.\n'
        printf '  3) When you arrive ON-SITE and plug in the site cables, run ONE command:\n'
        printf '       sudo bash oscar.sh apply-site-network\n\n'
    fi
}

run_apply_site_network() {
    local keep_wifi=false
    while (($# > 0)); do
        case "$1" in
            --keep-wifi) keep_wifi=true; shift ;;
            -h|--help)
                cat <<'EOF'
Usage: sudo bash oscar.sh apply-site-network [--keep-wifi]

Backs up /etc/netplan/*.yaml, activates /etc/oscar/staged-netplan/90-oscar-site.yaml,
refreshes OSCAR's self-signed TLS certificate SANs if needed, and verifies OSCAR health.
To undo and revert to DHCP: sudo bash oscar.sh rollback-network
EOF
                return 0
                ;;
            *) fail "Unknown apply-site-network option: $1" ;;
        esac
    done

    require_linux
    require_root
    [[ -f $staged_netplan_file ]] || fail "No staged site network found at ${staged_netplan_file}. Run 'sudo bash oscar.sh stage-site-network' first."

    local ts backup_dir
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    backup_dir="${netplan_backup_root}/${ts}"
    mkdir -p "$backup_dir" "$live_netplan_dir"
    chmod 0700 "$netplan_backup_root" "$backup_dir"

    local f base
    for f in "$live_netplan_dir"/*.yaml "$live_netplan_dir"/*.yml; do
        [[ -e $f ]] || continue
        base=$(basename "$f")
        cp -a "$f" "$backup_dir/$base"
        if $keep_wifi && grep -Eq '^[[:space:]]*wifis:' "$f"; then
            info "Keeping existing Wi-Fi Netplan file (${base}) alongside static Ethernet."
        else
            rm -f "$f"
        fi
    done

    cp "$staged_netplan_file" "$live_netplan_dir/90-oscar-site.yaml"
    chmod 0600 "$live_netplan_dir/90-oscar-site.yaml"
    printf '%s\n' "$backup_dir" > "${oscar_etc_dir}/last-netplan-backup"

    if [[ -z $host_root ]]; then
        info "Applying on-site static Netplan configuration (backup saved to ${backup_dir})..."
        netplan apply
        sleep 2
        printf '\nActive On-Site NIC Status:\n'
        print_nic_table || true

        if [[ -f "$script_dir/.oscar-init-state" && -f "$script_dir/oscar-setup.sh" ]]; then
            info "Ensuring OSCAR TLS certificate covers active site IP addresses and services are running..."
            bash "$script_dir/oscar-setup.sh" refresh-tls
            bash "$script_dir/oscar-setup.sh" start
            bash "$script_dir/oscar-setup.sh" status
        fi
    else
        info "Test-root mode: installed ${live_netplan_dir}/90-oscar-site.yaml (backup: ${backup_dir})."
    fi

    printf '\nSite network cutover complete. If you ever need to revert to the previous DHCP config:\n'
    printf '  sudo bash oscar.sh rollback-network\n'
}

run_rollback_network() {
    while (($#)); do
        case "$1" in
            -h|--help|help)
                cat <<'EOF'
Usage: sudo bash oscar.sh rollback-network

Revert /etc/netplan to the previous DHCP/pre-cutover Netplan backup
saved by 'apply-site-network' and re-apply networking immediately.
EOF
                return 0
                ;;
            *) fail "Unknown option for rollback-network: $1" ;;
        esac
    done
    require_linux
    require_root
    local backup_dir=''
    if [[ -f "${oscar_etc_dir}/last-netplan-backup" ]]; then
        backup_dir=$(cat "${oscar_etc_dir}/last-netplan-backup")
    fi
    if [[ -z $backup_dir || ! -d $backup_dir ]]; then
        backup_dir=$(find "$netplan_backup_root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | LC_ALL=C sort | tail -n1 || true)
    fi
    [[ -n $backup_dir && -d $backup_dir ]] || fail "No Netplan backup found under ${netplan_backup_root}."

    info "Restoring Netplan configuration from ${backup_dir}..."
    rm -f "$live_netplan_dir/90-oscar-site.yaml"
    local f
    for f in "$backup_dir"/*; do
        [[ -e $f ]] || continue
        cp -a "$f" "$live_netplan_dir/"
    done
    if [[ -z $host_root ]]; then
        netplan apply
        sleep 2
        print_nic_table || true
    fi
    info "Network configuration rolled back."
}

# ---------------------------------------------------------------------------
# 4b. CONFIGURE-WIFI (Optional Bench / Headless WPA2/WPA3-Personal Wi-Fi)
# ---------------------------------------------------------------------------
list_wifi_nics() {
    if [[ -n ${OSCAR_WIFI_TEST_IFACE:-} ]]; then
        printf '%s\n' "$OSCAR_WIFI_TEST_IFACE"
        return 0
    fi
    local nic
    while IFS= read -r nic; do
        [[ -n $nic ]] || continue
        if [[ $(nic_type "$nic") == wifi ]]; then
            printf '%s\n' "$nic"
        fi
    done < <(list_physical_nics)
}

scan_wifi_ssids() {
    local iface=$1
    if [[ -n $host_root ]]; then
        return 0
    fi
    if command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
        nmcli -t -f SSID,SIGNAL,SECURITY dev wifi list ifname "$iface" --rescan yes 2>/dev/null \
            | awk -F: '$1 != "" && !seen[$1]++ { printf "%s\t%s%%\t%s\n", $1, $2, ($3 == "" ? "open" : $3) }' \
            | head -n 15 || true
        return 0
    fi
    if command -v iw >/dev/null 2>&1; then
        ip link set "$iface" up >/dev/null 2>&1 || true
        iw dev "$iface" scan 2>/dev/null \
            | sed -nE 's/^[[:space:]]*SSID:[[:space:]]*(.+)$/\1/p' \
            | awk 'NF && !seen[$0]++ { printf "%s\t-\twpa2\n", $0 }' \
            | head -n 15 || true
    fi
}

render_wifi_netplan_yaml() {
    local out_file=$1 renderer=$2 iface=$3 ssid=$4 security=$5 psk=$6 password=$7 country=$8 hidden=$9
    python3 - "$out_file" "$renderer" "$iface" "$ssid" "$security" "$psk" "$password" "$country" "$hidden" <<'PY'
import hashlib, json, pathlib, re, sys

out_path, renderer, iface, ssid, security, psk, password, country, hidden_raw = sys.argv[1:10]
if not re.fullmatch(r"[A-Za-z0-9_.:-]{1,32}", iface):
    raise SystemExit(f"Invalid Wi-Fi interface name: {iface!r}")
if not ssid or len(ssid.encode("utf-8")) > 32 or any(ord(ch) < 32 or ord(ch) == 127 for ch in ssid):
    raise SystemExit("Wi-Fi SSID must be 1-32 printable UTF-8 bytes with no control characters.")
if security not in ("wpa2-psk", "wpa3-sae", "open"):
    raise SystemExit(f"Unsupported Wi-Fi security mode: {security!r} (expected wpa2-psk, wpa3-sae, or open).")
country_u = (country or "US").strip().upper()
if not re.fullmatch(r"[A-Z]{2}", country_u):
    raise SystemExit(f"Invalid Wi-Fi country code: {country!r} (expected 2-letter ISO code such as US).")
hidden = str(hidden_raw).strip().lower() in ("1", "true", "yes")

secret_val = ""
if security == "wpa2-psk":
    if psk:
        if not re.fullmatch(r"[0-9a-fA-F]{64}", psk):
            raise SystemExit("WIFI_PSK must be a 64-character hexadecimal PBKDF2-SHA1 key.")
        secret_val = psk.lower()
    else:
        if not (8 <= len(password) <= 63) or any(ord(ch) < 32 or ord(ch) == 127 for ch in password):
            raise SystemExit("WPA2 passphrase must be 8-63 printable characters.")
        secret_val = hashlib.pbkdf2_hmac("sha1", password.encode("utf-8"), ssid.encode("utf-8"), 4096, 32).hex()
elif security == "wpa3-sae":
    if not (8 <= len(password) <= 63) or any(ord(ch) < 32 or ord(ch) == 127 for ch in password):
        raise SystemExit("WPA3-SAE passphrase must be 8-63 printable characters.")
    secret_val = password

lines = [
    "# Generated by OSCAR configure-wifi (optional staging/headless Wi-Fi).",
    "# Wired Ethernet (default metric 100) always takes priority over Wi-Fi (metric 600).",
    "# Remove cleanly anytime with: sudo bash oscar.sh configure-wifi --disable",
    "network:",
    "  version: 2",
    f"  renderer: {renderer}",
    "  wifis:",
    f"    {iface}:",
    "      dhcp4: true",
    "      dhcp6: false",
    "      optional: true",
    f"      regulatory-domain: {json.dumps(country_u)}",
    "      dhcp4-overrides:",
    "        route-metric: 600",
    "      access-points:",
    f"        {json.dumps(ssid, ensure_ascii=False)}:",
]
if hidden:
    lines.append("          hidden: true")
if security == "open":
    lines.append("          auth:")
    lines.append("            key-management: none")
elif security == "wpa3-sae":
    lines.append("          auth:")
    lines.append("            key-management: sae")
    lines.append(f"            password: {json.dumps(secret_val, ensure_ascii=False)}")
else:
    lines.append("          auth:")
    lines.append("            key-management: psk")
    lines.append(f"            password: {json.dumps(secret_val)}")

pathlib.Path(out_path).write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
}

scrub_and_remove_file() {
    local fp=$1
    [[ -f $fp ]] || return 0
    python3 - "$fp" <<'PY' 2>/dev/null || true
import os, pathlib, sys
p = pathlib.Path(sys.argv[1])
if p.is_file():
    sz = p.stat().st_size
    with open(p, "r+b") as fh:
        fh.write(b"\x00" * sz)
        fh.flush()
        os.fsync(fh.fileno())
PY
    rm -f -- "$fp"
}

run_configure_wifi() {
    local from_seed='' consume_seed=false disable_wifi=false show_status=false json_out=false
    local iface='' ssid='' psk='' password_file='' security='wpa2-psk' country='US' hidden=false
    local password_val=''

    while (($# > 0)); do
        case "$1" in
            --from-seed) from_seed=${2:?missing --from-seed FILE}; shift 2 ;;
            --consume-seed) consume_seed=true; shift ;;
            --disable|--forget) disable_wifi=true; shift ;;
            --status) show_status=true; shift ;;
            --json) json_out=true; shift ;;
            --interface|-i) iface=${2:?missing --interface NIC}; shift 2 ;;
            --ssid) ssid=${2:?missing --ssid VALUE}; shift 2 ;;
            --psk) psk=${2:?missing --psk HEX}; shift 2 ;;
            --password-file) password_file=${2:?missing --password-file FILE}; shift 2 ;;
            --security) security=${2:?missing --security MODE}; shift 2 ;;
            --country) country=${2:?missing --country CC}; shift 2 ;;
            --hidden) hidden=true; shift ;;
            -h|--help)
                cat <<'EOF'
Usage:
  sudo bash oscar.sh configure-wifi                        # Interactive Wi-Fi setup / disable menu
  sudo bash oscar.sh configure-wifi --status [--json]      # Inspect Wi-Fi NIC and active connection
  sudo bash oscar.sh configure-wifi --disable              # Remove OSCAR Wi-Fi config & disconnect
  sudo bash oscar.sh configure-wifi --from-seed /srv/oscar/seed/wifi.env [--consume-seed]
  sudo bash oscar.sh configure-wifi --ssid NAME [--password-file FILE | --psk HEX] [--security wpa2-psk|wpa3-sae|open] [--country US] [--hidden] [--interface NIC]

Notes:
  - Supports WPA2-Personal (default, PBKDF2 hashed PSK), WPA3-Personal (SAE), and Open networks.
  - Writes chmod 0600 /etc/netplan/95-oscar-wifi.yaml with optional: true and route-metric: 600
    so wired Ethernet (metric 100) always takes priority and air-gapped boots never hang.
EOF
                return 0
                ;;
            *) fail "Unknown configure-wifi option: $1" ;;
        esac
    done

    require_linux
    if ! $show_status; then
        require_root
    fi

    local wifi_nics=() nic_item
    while IFS= read -r nic_item; do
        [[ -n $nic_item ]] && wifi_nics+=("$nic_item")
    done < <(list_wifi_nics)

    local renderer
    renderer=$(detect_netplan_renderer)

    if $show_status; then
        local configured=false active_iface='' active_ip='-' active_ssid=''
        [[ -f $wifi_netplan_file ]] && configured=true
        if ((${#wifi_nics[@]} > 0)); then
            active_iface=${wifi_nics[0]}
            if [[ -z $host_root ]]; then
                active_ip=$(nic_ipv4_summary "$active_iface")
                if command -v iw >/dev/null 2>&1; then
                    active_ssid=$(iw dev "$active_iface" link 2>/dev/null | sed -nE 's/^[[:space:]]*SSID:[[:space:]]*(.+)$/\1/p' | head -n1 || true)
                fi
            fi
        fi
        if $json_out; then
            python3 - "$renderer" "$configured" "$wifi_netplan_file" "$active_iface" "$active_ip" "$active_ssid" "${wifi_nics[@]+"${wifi_nics[@]}"}" <<'PY'
import json, sys
renderer, cfg, cfg_path, a_if, a_ip, a_ssid = sys.argv[1:7]
nics = sys.argv[7:]
print(json.dumps({
    "renderer": renderer,
    "configured": cfg == "true",
    "configFile": cfg_path,
    "interfaces": nics,
    "activeInterface": a_if,
    "activeIpv4": "" if a_ip == "-" else a_ip,
    "activeSsid": a_ssid,
}, indent=2))
PY
        else
            printf 'OSCAR Wi-Fi Status:\n'
            printf '  Netplan renderer : %s\n' "$renderer"
            printf '  Wi-Fi NIC(s)     : %s\n' "${wifi_nics[*]:-(none detected)}"
            printf '  OSCAR Wi-Fi file : %s (%s)\n' "$wifi_netplan_file" "$( $configured && echo configured || echo not configured )"
            if [[ -n $active_iface ]]; then
                printf '  Active SSID / IP : %s / %s\n' "${active_ssid:-(not connected)}" "$active_ip"
            fi
        fi
        return 0
    fi

    if $disable_wifi; then
        if [[ -f $wifi_netplan_file ]]; then
            scrub_and_remove_file "$wifi_netplan_file"
            info "Removed ${wifi_netplan_file}."
        else
            info "No OSCAR Wi-Fi configuration found at ${wifi_netplan_file}."
        fi
        if [[ -z $host_root ]]; then
            if command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
                local nm_conn
                while IFS= read -r nm_conn; do
                    [[ -n $nm_conn ]] || continue
                    nmcli connection delete "$nm_conn" >/dev/null 2>&1 || true
                done < <(nmcli -t -f NAME,TYPE connection show 2>/dev/null | awk -F: '$2 == "802-11-wireless" && $1 ~ /^netplan-|^oscar-wifi/ { print $1 }')
            fi
            if command -v netplan >/dev/null 2>&1; then
                netplan apply || warn "netplan apply returned non-zero while disabling Wi-Fi."
            fi
        fi
        info "Optional Wi-Fi disabled. Wired Ethernet remains unaffected."
        return 0
    fi

    # Load from seed file if supplied (strict parser — never executes shell code!)
    if [[ -n $from_seed ]]; then
        [[ -f $from_seed ]] || fail "Wi-Fi seed file not found: $from_seed"
        local parsed_seed
        parsed_seed=$(python3 - "$from_seed" <<'PY'
import json, pathlib, shlex, sys

vals = {}
for raw in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    k = k.strip()
    v = v.strip()
    if k not in ("WIFI_SSID", "WIFI_PSK", "WIFI_PASSWORD", "WIFI_SECURITY", "WIFI_COUNTRY", "WIFI_HIDDEN", "WIFI_INTERFACE"):
        continue
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
        try:
            parts = shlex.split(v)
            v = parts[0] if parts else ""
        except ValueError:
            v = v[1:-1]
    vals[k] = v
print(json.dumps(vals))
PY
        ) || fail "Could not parse Wi-Fi seed file: $from_seed"
        ssid=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("WIFI_SSID",""))' "$parsed_seed")
        psk=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("WIFI_PSK",""))' "$parsed_seed")
        password_val=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("WIFI_PASSWORD",""))' "$parsed_seed")
        local seed_sec seed_cc seed_hid seed_if
        seed_sec=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("WIFI_SECURITY","wpa2-psk"))' "$parsed_seed")
        seed_cc=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("WIFI_COUNTRY","US"))' "$parsed_seed")
        seed_hid=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("WIFI_HIDDEN","false"))' "$parsed_seed")
        seed_if=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("WIFI_INTERFACE",""))' "$parsed_seed")
        [[ -n $seed_sec ]] && security=$seed_sec
        [[ -n $seed_cc ]] && country=$seed_cc
        [[ $seed_hid == true || $seed_hid == 1 ]] && hidden=true
        [[ -z $iface && -n $seed_if ]] && iface=$seed_if
    fi

    if ((${#wifi_nics[@]} == 0)) && [[ -z $iface ]]; then
        if [[ -n $from_seed ]]; then
            warn "No Wi-Fi hardware interface detected on this machine; skipping optional Wi-Fi seed."
            $consume_seed && scrub_and_remove_file "$from_seed"
            return 0
        fi
        fail "No Wi-Fi hardware interface detected on this machine (check /sys/class/net/*/wireless)."
    fi

    if [[ -z $iface ]]; then
        iface=${wifi_nics[0]}
    fi

    if [[ -n $password_file ]]; then
        [[ -f $password_file ]] || fail "Wi-Fi password file not found: $password_file"
        password_val=$(head -n 1 "$password_file" | tr -d '\r\n')
    fi

    # Interactive mode when no --ssid or --from-seed was passed
    if [[ -z $ssid ]]; then
        [[ -t 0 && -t 1 ]] || fail "Specify --ssid (or --from-seed FILE) in non-interactive mode."
        local has_tui=false
        command -v whiptail >/dev/null 2>&1 && has_tui=true

        if [[ -f $wifi_netplan_file ]]; then
            if $has_tui; then
                local action_choice
                action_choice=$(whiptail --title "OSCAR Optional Wi-Fi (${iface})" \
                    --menu "Wi-Fi is currently configured (${wifi_netplan_file}). Choose an action:" 14 74 3 \
                    "configure" "Connect to a different Wi-Fi network (WPA2/WPA3-Personal)" \
                    "disable"   "Disable & forget OSCAR Wi-Fi (recommended before site handoff)" \
                    "cancel"    "Return without changes" 3>&1 1>&2 2>&3) || return 0
                [[ $action_choice == cancel ]] && return 0
                if [[ $action_choice == disable ]]; then
                    run_configure_wifi --disable
                    return 0
                fi
            else
                printf 'Wi-Fi is currently configured (%s).\n  [1] Configure/replace Wi-Fi\n  [2] Disable & forget Wi-Fi\n  [3] Cancel\nChoice [1-3]: ' "$wifi_netplan_file"
                local act_ch=''
                IFS= read -r act_ch || return 0
                [[ $act_ch == 2 ]] && { run_configure_wifi --disable; return 0; }
                [[ $act_ch == 1 ]] || return 0
            fi
        fi

        local scan_rows=() row_s
        while IFS= read -r row_s; do
            [[ -n $row_s ]] && scan_rows+=("$row_s")
        done < <(scan_wifi_ssids "$iface")

        if $has_tui; then
            if ((${#scan_rows[@]} > 0)); then
                local menu_items=() s_name s_sig s_sec
                for row_s in "${scan_rows[@]}"; do
                    IFS=$'\t' read -r s_name s_sig s_sec <<<"$row_s"
                    menu_items+=("$s_name" "Signal: ${s_sig}  Security: ${s_sec}")
                done
                menu_items+=("__MANUAL__" "Type SSID manually (or hidden network)")
                local picked_ssid
                picked_ssid=$(whiptail --title "Select Wi-Fi Network (${iface})" \
                    --menu "Choose a nearby Wi-Fi network (WPA2/WPA3-Personal; Ethernet always stays primary):" 20 76 10 \
                    "${menu_items[@]}" 3>&1 1>&2 2>&3) || return 0
                if [[ $picked_ssid != "__MANUAL__" ]]; then
                    ssid=$picked_ssid
                fi
            fi
            if [[ -z $ssid ]]; then
                ssid=$(whiptail --title "Wi-Fi Network Name (SSID)" \
                    --inputbox "Enter the Wi-Fi network name (SSID, 1-32 characters):" 10 70 "" 3>&1 1>&2 2>&3) || return 0
            fi
            [[ -n $ssid ]] || return 0
            security=$(whiptail --title "Wi-Fi Security Mode" \
                --menu "Select security type for '${ssid}':" 14 74 3 \
                "wpa2-psk" "WPA2-Personal / WPA2+WPA3 Transition (Recommended, hashed PSK)" \
                "wpa3-sae" "WPA3-Personal Only (SAE)" \
                "open"     "Open Network (No Password)" 3>&1 1>&2 2>&3) || return 0
            if [[ $security != open ]]; then
                password_val=$(whiptail --title "Wi-Fi Passphrase" \
                    --passwordbox "Enter Wi-Fi passphrase for '${ssid}' (8-63 characters):" 10 70 "" 3>&1 1>&2 2>&3) || return 0
            fi
            country=$(whiptail --title "Wi-Fi Country Code" \
                --inputbox "2-letter regulatory country code (e.g., US, GB, DE, JP):" 10 64 "US" 3>&1 1>&2 2>&3) || country='US'
            if whiptail --title "Hidden Network?" --defaultno --yesno "Is '${ssid}' a hidden (non-broadcast) Wi-Fi network?" 9 68; then
                hidden=true
            fi
        else
            if ((${#scan_rows[@]} > 0)); then
                printf '\nNearby Wi-Fi networks on %s:\n' "$iface"
                local idx_w=1
                for row_s in "${scan_rows[@]}"; do
                    printf '  [%d] %s\n' "$idx_w" "$row_s"
                    idx_w=$((idx_w + 1))
                done
            fi
            printf '\nWi-Fi SSID (Enter to cancel): '
            IFS= read -r ssid || return 0
            [[ -n $ssid ]] || return 0
            printf 'Security [1=WPA2-Personal (default), 2=WPA3-SAE, 3=Open]: '
            local sec_ch=''
            IFS= read -r sec_ch || sec_ch='1'
            case "$sec_ch" in
                2) security='wpa3-sae' ;;
                3) security='open' ;;
                *) security='wpa2-psk' ;;
            esac
            if [[ $security != open ]]; then
                printf 'Wi-Fi passphrase (8-63 chars): '
                IFS= read -rs password_val || return 0
                printf '\n'
            fi
            printf '2-letter country code [US]: '
            local cc_in=''
            IFS= read -r cc_in || cc_in=''
            [[ -n $cc_in ]] && country=$cc_in
            printf 'Hidden SSID? [y/N]: '
            local hid_in=''
            IFS= read -r hid_in || hid_in=''
            [[ $hid_in =~ ^[Yy] ]] && hidden=true
        fi
    fi

    if [[ -z $host_root && $renderer == networkd ]] && ! command -v wpa_supplicant >/dev/null 2>&1; then
        fail "wpasupplicant is not installed on this Ubuntu Server host. Run 'sudo bash oscar.sh prepare-host --offline' (or 'sudo apt-get install wpasupplicant') first."
    fi

    mkdir -p "$live_netplan_dir"
    local tmp_wifi="${wifi_netplan_file}.tmp.$$"
    trap 'rm -f -- "$tmp_wifi"' RETURN
    render_wifi_netplan_yaml "$tmp_wifi" "$renderer" "$iface" "$ssid" "$security" "$psk" "$password_val" "$country" "$hidden"
    chmod 0600 "$tmp_wifi"
    if ! validate_netplan_yaml_file "$tmp_wifi"; then
        fail "Generated Wi-Fi Netplan YAML failed validation."
    fi
    mv -f "$tmp_wifi" "$wifi_netplan_file"
    chmod 0600 "$wifi_netplan_file"

    if [[ -n $from_seed ]] && $consume_seed; then
        scrub_and_remove_file "$from_seed"
        info "Consumed and scrubbed one-time Wi-Fi seed file."
    fi

    if [[ -z $host_root ]]; then
        if command -v iw >/dev/null 2>&1 && [[ ${country^^} =~ ^[A-Z]{2}$ ]]; then
            iw reg set "${country^^}" >/dev/null 2>&1 || true
        fi
        info "Applying optional Wi-Fi configuration on ${iface} (SSID: ${ssid}, renderer: ${renderer}, route-metric: 600)..."
        netplan apply || fail "netplan apply failed while activating Wi-Fi on ${iface}."

        local wait_s=0 wifi_ip='-'
        while ((wait_s < 15)); do
            wifi_ip=$(nic_ipv4_summary "$iface")
            [[ $wifi_ip != '-' ]] && break
            sleep 1
            wait_s=$((wait_s + 1))
        done
        if [[ $wifi_ip != '-' ]]; then
            info "Wi-Fi connected on ${iface}: ${wifi_ip} (SSID: ${ssid}). Wired Ethernet still takes priority whenever plugged in."
        else
            warn "Wi-Fi profile saved to ${wifi_netplan_file} (${ssid}), but no DHCP IPv4 was acquired within 15s (AP may be out of range or passphrase may differ; boot remains non-blocking via optional: true)."
        fi
    else
        info "Test-root mode: wrote validated ${wifi_netplan_file} (iface=${iface}, ssid=${ssid}, security=${security}, renderer=${renderer})."
    fi
}

# ---------------------------------------------------------------------------
# 5. DISCOVER-DEVICES (Find Unknown RPMs & RTSP Cameras on Offline Switches)
# ---------------------------------------------------------------------------
classify_open_ports() {
    local ports=$1
    if [[ ",$ports," == *,554,* || ",$ports," == *,8554,* ]]; then
        printf 'Likely IP Camera (RTSP)'
    elif [[ ",$ports," == *,10001,* || ",$ports," == *,2101,* || ",$ports," == *,4001,* || ",$ports," == *,4002,* || ",$ports," == *,502,* ]]; then
        printf 'Likely RPM / Serial-Ethernet Controller'
    elif [[ ",$ports," == *,8000,* || ",$ports," == *,37777,* ]]; then
        printf 'Likely Camera / NVR'
    elif [[ ",$ports," == *,80,* || ",$ports," == *,443,* || ",$ports," == *,8080,* ]]; then
        printf 'Web-Managed Device / Camera / Switch'
    elif [[ ",$ports," == *,22,* ]]; then
        printf 'Linux / SSH Host'
    else
        printf 'Active Network Device'
    fi
}

run_discover_devices() {
    local iface='' subnet='' temp_ip='' csv_out='/tmp/oscar-discovered-devices.csv'
    while (($# > 0)); do
        case "$1" in
            --interface|-i) iface=${2:?missing interface name}; shift 2 ;;
            --subnet|-s) subnet=${2:?missing subnet CIDR}; shift 2 ;;
            --temp-ip) temp_ip=${2:?missing temporary IP/CIDR (e.g. 192.168.1.250/24)}; shift 2 ;;
            --output|-o) csv_out=${2:?missing CSV path}; shift 2 ;;
            -h|--help)
                cat <<'EOF'
Usage:
  sudo bash oscar.sh discover-devices [--interface NIC] [--subnet CIDR] [--temp-ip IP/CIDR]

Examples:
  # Scan the subnet already assigned to enp2s0:
  sudo bash oscar.sh discover-devices --interface enp2s0

  # Scan an unknown/no-DHCP camera switch on factory subnet 192.168.1.0/24
  # (temporarily adds 192.168.1.250/24 during the scan and cleans it up automatically):
  sudo bash oscar.sh discover-devices --interface enp2s0 --temp-ip 192.168.1.250/24
EOF
                return 0
                ;;
            *) fail "Unknown discover-devices option: $1" ;;
        esac
    done

    require_linux
    require_root

    if [[ -z $iface ]]; then
        iface=$(list_physical_nics | while read -r n; do [[ $(nic_carrier_label "$n") == PLUGGED_IN && $(nic_type "$n") == ethernet ]] && { echo "$n"; break; }; done || true)
        [[ -n $iface ]] || fail "Could not auto-select a plugged-in Ethernet port. Pass '--interface <NIC>' (run 'sudo bash oscar.sh identify-nics' first)."
    fi
    valid_iface_name "$iface" || fail "Invalid interface: $iface"

    local added_temp_ip=''
    cleanup_temp_ip() {
        local rc=$?
        set +e
        trap '' HUP INT TERM
        if [[ -n $added_temp_ip ]]; then
            ip addr del "$added_temp_ip" dev "$iface" 2>/dev/null || true
        fi
        return "$rc"
    }
    trap cleanup_temp_ip EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ -n $temp_ip ]]; then
        temp_ip=$(normalize_ipv4_cidr "$temp_ip") || fail "Invalid --temp-ip '${temp_ip}' (expected e.g. 192.168.1.250/24)."
        ip link set "$iface" up || true
        if ! ip -4 -o addr show dev "$iface" | grep -Fq " ${temp_ip} "; then
            info "Temporarily assigning probe address ${temp_ip} on ${iface} (auto-removed after scan)..."
            ip addr add "$temp_ip" dev "$iface"
            added_temp_ip=$temp_ip
            sleep 1
        fi
        [[ -n $subnet ]] || subnet=$temp_ip
    fi

    if [[ -z $subnet ]]; then
        subnet=$(ip -4 -o addr show dev "$iface" 2>/dev/null | awk 'NR==1 {print $4}' || true)
        [[ -n $subnet ]] || fail "Interface ${iface} has no IPv4 address (no DHCP on this wire?). Pass '--temp-ip 192.168.1.250/24' (or 192.168.0.250/24, 10.0.0.250/24) to probe factory subnets."
    fi

    local self_ips
    self_ips=$(ip -4 -o addr show 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4}' | paste -sd '|' - || true)
    info "Scanning ${subnet} on ${iface} for cameras (RTSP 554/8554, HTTP 80/443/8000/8080) and RPM controllers..."

    local host_ips=()
    if command -v arp-scan >/dev/null 2>&1 && [[ -z $temp_ip ]]; then
        while IFS= read -r hip; do
            [[ -n $hip ]] && host_ips+=("$hip")
        done < <(arp-scan --interface="$iface" --localnet --quiet 2>/dev/null | awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\t/ {print $1}' | LC_ALL=C sort -u || true)
    fi

    if ((${#host_ips[@]} == 0)) && command -v nmap >/dev/null 2>&1; then
        while IFS= read -r hip; do
            [[ -n $hip ]] && host_ips+=("$hip")
        done < <(nmap -sn -n -e "$iface" "$subnet" 2>/dev/null | awk '/Nmap scan report for / {print $NF}' | tr -d '()' | LC_ALL=C sort -u || true)
    fi

    printf 'ip,mac,open_ports,classification\n' > "$csv_out"
    printf '\n%-16s %-19s %-24s %s\n' "IP ADDRESS" "MAC ADDRESS" "OPEN PORTS" "CLASSIFICATION"
    printf '%-16s %-19s %-24s %s\n' "----------------" "-------------------" "------------------------" "---------------------------------------"

    local found=0 hip mac open_ports role
    for hip in "${host_ips[@]}"; do
        [[ "|${self_ips}|" == *"|${hip}|"* ]] && continue
        mac=$(ip neigh show "$hip" dev "$iface" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="lladdr") print $(i+1)}' | head -n1 || true)
        open_ports=''
        if command -v nmap >/dev/null 2>&1; then
            open_ports=$(nmap -Pn -n -T4 --open -p 22,80,443,502,554,2101,4001,4002,8000,8080,8554,10001,37777 "$hip" 2>/dev/null \
                | awk -F/ '/^[0-9]+\/tcp[[:space:]]+open/ {print $1}' | paste -sd ',' - || true)
        fi
        role=$(classify_open_ports "${open_ports:-none}")
        printf '%-16s %-19s %-24s %s\n' "$hip" "${mac:--}" "${open_ports:-icmp/arp-only}" "$role"
        printf '%s,%s,"%s","%s"\n' "$hip" "${mac:--}" "${open_ports:-}" "$role" >> "$csv_out"
        ((found += 1))
    done

    cleanup_temp_ip
    trap - EXIT HUP INT TERM
    printf '\nDiscovered %d live device(s) on %s (saved to %s).\n' "$found" "$iface" "$csv_out"
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
subcommand=${1:-help}
shift || true

case "$subcommand" in
    host-check|check)       run_host_check "$@" ;;
    prepare-host|apply)     run_prepare_host "$@" ;;
    identify-nics|nics)     run_identify_nics "$@" ;;
    stage-site-network)     run_stage_site_network "$@" ;;
    apply-site-network)     run_apply_site_network "$@" ;;
    rollback-network)       run_rollback_network "$@" ;;
    configure-wifi)         run_configure_wifi "$@" ;;
    discover-devices|scan)  run_discover_devices "$@" ;;
    help|-h|--help)
        cat <<'EOF'
OSCAR Ubuntu 24.04 / 26.04 LTS Host & Field Cutover Utility
===========================================================

Commands (invoke via 'sudo bash oscar.sh <command>'):
  host-check          Audit Ubuntu 24.04 / 26.04 LTS LVM, Docker, sleep, reboot, sysctl, time, and NIC readiness
  prepare-host        Install/configure Docker, disable sleep & auto-reboots, tune sysctl (online or --offline)
  identify-nics       List physical Ethernet/Wi-Fi ports, blink port LEDs, or --watch cable plug/unplug live
  stage-site-network  Pre-stage on-site static IP Netplan YAML in a hotel room without dropping Wi-Fi/DHCP
  apply-site-network  Activate the staged static IPs on-site, refresh TLS SANs, and verify OSCAR startup
  rollback-network    Revert /etc/netplan to the previous DHCP backup immediately
  configure-wifi      Configure, inspect, or disable optional WPA2/WPA3-Personal Wi-Fi (Ethernet stays primary)
  discover-devices    Scan an attached or factory-default switch subnet for RPMs and RTSP cameras
EOF
        ;;
    *)
        fail "Unknown Ubuntu host command: ${subcommand}. Run 'bash configure-ubuntu-host.sh help'."
        ;;
esac
