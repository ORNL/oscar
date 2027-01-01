#!/usr/bin/env bash
# OSCAR macOS Headless Linux VM Runtime (Apple Virtualization.framework via Lima)
#
# Provides first-class Apple Silicon (arm64) and Intel (x86_64) macOS deployment
# by running OSCAR inside a hardened, headless Ubuntu LTS Linux VM backed by a
# dedicated native ext4 virtual disk (/srv/oscar) with zero macOS host-folder
# bind mounts (mounts: []), native Docker CE, strict port-forwarding allowlist,
# and native macOS pmset battery / USB-HID UPS telemetry bridging.
#
# Written for stock macOS /bin/bash (GNU Bash 3.2+) with zero Bash 4+ constructs.
set -euo pipefail

script_path=${BASH_SOURCE[0]}
case "$script_path" in
    */*) script_parent=${script_path%/*} ;;
    *) script_parent=. ;;
esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)

vm_name=${OSCAR_MACOS_VM_NAME:-oscar-linux}
disk_name=${OSCAR_MACOS_DISK_NAME:-oscar-data}
sandbox_port=${OSCAR_MACOS_SANDBOX_PORT:-8444}
launchd_dir=${OSCAR_MACOS_LAUNCHD_DIR:-/Library/LaunchDaemons}
state_dir=${OSCAR_MACOS_STATE_DIR:-"${HOME}/.config/oscar-macos"}
limactl_bin=${OSCAR_MACOS_LIMACTL_BIN:-limactl}
pmset_mock_file=${OSCAR_MACOS_PMSET_MOCK_FILE:-}
allow_non_darwin=${OSCAR_MACOS_ALLOW_NON_DARWIN:-0}

# Ensure Homebrew paths are visible even under minimal non-interactive shells or launchd.
case ":${PATH:-}:" in
    *:/opt/homebrew/bin:*) ;;
    *) PATH="/opt/homebrew/bin:/usr/local/bin:${PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" ;;
esac
export PATH

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

heading() {
    printf '\n== %s ==\n' "$*"
}

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n' '  '
}

json_bool() {
    if [ "${1:-false}" = "true" ]; then printf 'true'; else printf 'false'; fi
}

json_number_or_null() {
    case "${1:-}" in
        ''|*[!0-9.-]*) printf 'null' ;;
        *) printf '%s' "$1" ;;
    esac
}

json_string_or_null() {
    if [ -n "${1:-}" ]; then
        printf '"%s"' "$(json_escape "$1")"
    else
        printf 'null'
    fi
}

validate_identifier() {
    local label=$1 value=$2
    case "$value" in
        ''|-*|*[!a-z0-9-]*)
            fail "$label must contain only lowercase letters, digits, and hyphens (got: $value)."
            ;;
    esac
    if [ "${#value}" -gt 32 ]; then
        fail "$label must be at most 32 characters (got: $value)."
    fi
}

validate_positive_int() {
    local label=$1 value=$2 min_val=$3 max_val=$4
    case "$value" in
        ''|*[!0-9]*) fail "$label must be an integer between $min_val and $max_val (got: $value)." ;;
    esac
    if [ "$value" -lt "$min_val" ] || [ "$value" -gt "$max_val" ]; then
        fail "$label must be between $min_val and $max_val (got: $value)."
    fi
}

require_darwin() {
    if [ "$allow_non_darwin" = "1" ]; then
        return 0
    fi
    if [ "$(uname -s)" != "Darwin" ]; then
        fail 'oscar-macos-vm.sh is for macOS (Darwin) hosts. On Ubuntu/Linux, run sudo bash oscar.sh directly.'
    fi
}

require_limactl() {
    command -v "$limactl_bin" >/dev/null 2>&1 ||
        fail 'Lima (limactl) is required on macOS. Install it via Homebrew: brew install lima'
}

release_version() {
    local env_example="$script_dir/.env.example" version=''
    [ -f "$env_example" ] || fail "Missing release template: $env_example"
    version=$(awk -F= '$1 == "OSCAR_VERSION" { print substr($0, index($0, "=") + 1); exit }' "$env_example")
    [ -n "$version" ] || fail "OSCAR_VERSION is missing from $env_example"
    printf '%s' "$version"
}

vm_exists() {
    "$limactl_bin" list --format '{{.Name}}' 2>/dev/null |
        awk -v name="$vm_name" '$0 == name { found = 1 } END { exit (found ? 0 : 1) }'
}

vm_status() {
    "$limactl_bin" list --format '{{.Name}}|{{.Status}}' 2>/dev/null |
        awk -F'|' -v name="$vm_name" '!found && $1 == name { print $2; found = 1 }'
}

disk_exists() {
    "$limactl_bin" disk ls 2>/dev/null |
        awk -v name="$disk_name" 'NR > 1 && $1 == name { found = 1 } END { exit (found ? 0 : 1) }'
}

default_vm_cpus() {
    local host_cpus=4
    if command -v sysctl >/dev/null 2>&1; then
        host_cpus=$(sysctl -n hw.ncpu 2>/dev/null || printf '4')
    fi
    case "$host_cpus" in ''|*[!0-9]*) host_cpus=4 ;; esac
    if [ "$host_cpus" -ge 16 ]; then
        printf '8'
    elif [ "$host_cpus" -ge 10 ]; then
        printf '6'
    else
        printf '4'
    fi
}

default_vm_memory_gib() {
    local mem_bytes=0 mem_gib=8
    if command -v sysctl >/dev/null 2>&1; then
        mem_bytes=$(sysctl -n hw.memsize 2>/dev/null || printf '0')
    fi
    case "$mem_bytes" in ''|*[!0-9]*) mem_bytes=0 ;; esac
    if [ "$mem_bytes" -gt 0 ]; then
        mem_gib=$((mem_bytes / 1073741824))
    fi
    if [ "$mem_gib" -ge 64 ]; then
        printf '16'
    elif [ "$mem_gib" -ge 24 ]; then
        printf '12'
    else
        printf '8'
    fi
}

render_lima_yaml() {
    local cpus=$1 mem_gib=$2 https_port=$3 ubuntu_ver=$4 output_path=$5
    local root_disk_gib=${OSCAR_MACOS_ROOT_DISK_GIB:-30}
    local forward_http=''
    if [ "$https_port" != "80" ]; then
        forward_http=$(cat <<'EOHTTP'
- guestIP: "0.0.0.0"
  guestPort: 80
  hostIP: "0.0.0.0"
  hostPort: 80
  proto: tcp
EOHTTP
)
    fi

    cat >"$output_path" <<EOF
# Managed by OSCAR macOS Headless Linux VM Runtime (oscar-macos-vm.sh).
# Runs OSCAR on native Linux ext4 storage (/srv/oscar) under Apple
# Virtualization.framework (vz) with zero macOS host-folder bind mounts.
minimumLimaVersion: 2.0.0

vmType: vz
vmOpts:
  vz:
    rosetta:
      enabled: false
      binfmt: false

base:
- template:_images/ubuntu-${ubuntu_ver}

cpus: ${cpus}
memory: "${mem_gib}GiB"
disk: "${root_disk_gib}GiB"

# Security invariant: never mount macOS APFS folders over virtiofs into the
# OSCAR storage VM. All persistent OSCAR state, PostgreSQL clusters, Parquet
# archives, and backups reside on the dedicated ext4 Lima disk (/srv/oscar).
mounts: []

additionalDisks:
- name: "${disk_name}"
  format: true
  fsType: "ext4"
  mount: true
  mountPoint: "/srv/oscar"

containerd:
  system: false
  user: false

provision:
- mode: system
  script: |
    #!/bin/bash
    set -Eeuo pipefail
    export DEBIAN_FRONTEND=noninteractive

    # Verify /srv/oscar is mounted on native Linux ext4 before initializing layout.
    fstype=\$(findmnt -n -o FSTYPE /srv/oscar 2>/dev/null || true)
    if [ "\$fstype" != "ext4" ]; then
      echo "ERROR: /srv/oscar must be mounted on native ext4 (found: \${fstype:-unmounted})" >&2
      exit 1
    fi
    install -d -o root -g root -m 0755 /srv/oscar/oscar-storage /var/lib/oscar-host
    printf 'macos-vz-lima\n' >/var/lib/oscar-host/runtime-mode

    # Store Docker images, containerd snapshots, BuildKit cache, and container
    # layers on the dedicated APFS-sparse ext4 disk (/srv/oscar/docker ->
    # /var/lib/docker and /srv/oscar/containerd -> /var/lib/containerd) so
    # 10-year portals and repeated image upgrades never exhaust the VM root disk.
    # Because Lima mounts additionalDisks (/srv/oscar) inside cloud-final.service
    # (after local-fs.target and multi-user.target), NEVER place /var/lib/docker
    # or /var/lib/containerd in /etc/fstab (which would bind-mount an empty
    # root-disk directory before /srv/oscar mounts). Instead, run containerd and
    # docker strictly behind oscar-vm-boot.service (After=cloud-final.service,
    # WantedBy=cloud-init.target) and guard every start via ExecStartPre.
    install -d -o root -g root -m 0755 \
      /etc/tmpfiles.d /usr/local/libexec \
      /etc/systemd/system/docker.service.d \
      /etc/systemd/system/containerd.service.d
    cat >/usr/local/libexec/oscar-docker-storage-mount.sh <<'EOMOUNTSCRIPT'
    #!/bin/sh
    set -eu
    root_dev=\$(stat -c %d /)
    oscar_dev=\$(stat -c %d /srv/oscar)
    oscar_fs=\$(findmnt -n -o FSTYPE /srv/oscar 2>/dev/null || true)
    if [ "\$oscar_fs" != "ext4" ] || [ "\$oscar_dev" = "\$root_dev" ]; then
      echo "ERROR: /srv/oscar must be mounted on the dedicated ext4 oscar-data disk before Docker starts (fs=\${oscar_fs:-unmounted}, dev=\$oscar_dev, root=\$root_dev)" >&2
      exit 1
    fi
    for sub in docker containerd; do
      src="/srv/oscar/\$sub"
      dst="/var/lib/\$sub"
      install -d -o root -g root -m 0711 "\$src" "\$dst"
      dst_dev=\$(stat -c %d "\$dst")
      if [ "\$dst_dev" != "\$oscar_dev" ]; then
        if findmnt -n "\$dst" >/dev/null 2>&1; then
          umount "\$dst"
        fi
        mount --bind "\$src" "\$dst"
      fi
      if [ "\$(stat -c %d "\$dst")" != "\$oscar_dev" ]; then
        echo "ERROR: \$dst is not bound to the dedicated oscar-data disk." >&2
        exit 1
      fi
    done
    EOMOUNTSCRIPT
    chmod 0755 /usr/local/libexec/oscar-docker-storage-mount.sh
    /usr/local/libexec/oscar-docker-storage-mount.sh

    cat >/etc/systemd/system/docker.service.d/require-oscar-data.conf <<'EODOCKERUNIT'
    [Service]
    ExecStartPre=/usr/local/libexec/oscar-docker-storage-mount.sh
    EODOCKERUNIT

    cat >/etc/systemd/system/containerd.service.d/require-oscar-data.conf <<'EOCONTAINERDUNIT'
    [Service]
    ExecStartPre=/usr/local/libexec/oscar-docker-storage-mount.sh
    EOCONTAINERDUNIT

    # Pre-create the private deployment storage lock directory across cold VM
    # boots (/run/lock is tmpfs) and seed the active deployment's .lock file
    # before Docker starts so storage-health passes immediately post-reboot.
    cat >/etc/tmpfiles.d/oscar-storage.conf <<'EOTMPFILES'
    d /run/lock/oscar-storage 0700 root root -
    EOTMPFILES
    systemd-tmpfiles --create /etc/tmpfiles.d/oscar-storage.conf || install -d -o root -g root -m 0700 /run/lock/oscar-storage

    cat >/usr/local/libexec/oscar-storage-lock-init.sh <<'EOLOCKSCRIPT'
    #!/bin/sh
    set -eu
    lock_dir=/run/lock/oscar-storage
    [ ! -L "\$lock_dir" ] || exit 1
    install -d -o root -g root -m 0700 "\$lock_dir"
    [ -s /srv/oscar/.active-release ] || exit 0
    rel=\$(head -n 1 /srv/oscar/.active-release | tr -d '\r\n')
    [ -n "\$rel" ] && [ -f "\$rel/.env" ] || exit 0
    dep=\$(awk -F= '\$1 == "OSCAR_DEPLOYMENT_ID" { print substr(\$0, index(\$0, "=") + 1); exit }' "\$rel/.env" | tr -d '\r\n ')
    case "\$dep" in
      [0-9a-fA-F]*-*-*-*-*)
        lock_file="\$lock_dir/\$dep.lock"
        [ ! -L "\$lock_file" ] || exit 1
        if [ ! -f "\$lock_file" ]; then
          (umask 077; : >"\$lock_file")
        fi
        chmod 0600 "\$lock_file"
        ;;
    esac
    EOLOCKSCRIPT
    chmod 0755 /usr/local/libexec/oscar-storage-lock-init.sh

    cat >/etc/systemd/system/oscar-vm-boot.service <<'EOBOOTUNIT'
    [Unit]
    Description=Mount OSCAR Docker storage on oscar-data, initialize storage lock, and start Docker after Lima disks mount
    After=cloud-final.service systemd-tmpfiles-setup.service
    Before=cloud-init.target

    [Service]
    Type=oneshot
    TimeoutStartSec=300
    RemainAfterExit=yes
    ExecStart=/usr/local/libexec/oscar-docker-storage-mount.sh
    ExecStart=/usr/local/libexec/oscar-storage-lock-init.sh
    ExecStart=/bin/systemctl start containerd.service docker.socket docker.service

    [Install]
    WantedBy=cloud-init.target
    EOBOOTUNIT
    # Install non-disruptive weekly maintenance timer inside the VM: prunes superseded
    # OSCAR images (keeping active + 1 prior), caps Docker BuildKit cache at 4GB, vacuums
    # systemd journal logs, and runs online fstrim on /srv/oscar & / to return freed ext4
    # blocks back to macOS APFS sparse storage with zero OSCAR or PostgreSQL downtime.
    cat >/usr/local/libexec/oscar-macos-maintenance.sh <<'EOMAINTSCRIPT'
    #!/bin/sh
    set -eu
    lock_file=/run/lock/oscar-macos-maintenance.lock
    exec 9>"\$lock_file"
    if command -v flock >/dev/null 2>&1; then
      flock -n 9 || exit 0
    fi
    active_rel=""
    if [ -s /srv/oscar/.active-release ]; then
      active_rel=\$(head -n 1 /srv/oscar/.active-release | tr -d '\r\n')
    fi
    if [ -n "\$active_rel" ] && [ -f "\$active_rel/oscar-update.sh" ]; then
      bash "\$active_rel/oscar-update.sh" prune-after-upgrade </dev/null || echo "WARN: prune-after-upgrade failed" >&2
    fi
    if command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker.service; then
      docker image prune --force --filter "dangling=true" </dev/null || echo "WARN: docker image prune failed" >&2
      docker builder prune --force --filter "until=24h" </dev/null || echo "WARN: docker builder prune (24h) failed" >&2
      docker builder prune --force --reserved-space 4GB </dev/null \
        || docker builder prune --force --keep-storage 4GB </dev/null || echo "WARN: docker builder prune (4GB cap) failed" >&2
    fi
    if command -v journalctl >/dev/null 2>&1; then
      journalctl --vacuum-size=256M --vacuum-time=14d || echo "WARN: journalctl vacuum failed" >&2
    fi
    if command -v fstrim >/dev/null 2>&1; then
      fstrim -v /srv/oscar || echo "WARN: fstrim /srv/oscar failed" >&2
      fstrim -v / || echo "WARN: fstrim / failed" >&2
    fi
    EOMAINTSCRIPT
    chmod 0755 /usr/local/libexec/oscar-macos-maintenance.sh

    cat >/etc/systemd/system/oscar-macos-maintenance.service <<'EOMAINTUNIT'
    [Unit]
    Description=OSCAR macOS VM zero-downtime Docker cache prune, journal vacuum, and online APFS fstrim
    After=oscar-vm-boot.service docker.service

    [Service]
    Type=oneshot
    TimeoutStartSec=1800
    Nice=15
    IOSchedulingClass=idle
    ExecStart=/usr/local/libexec/oscar-macos-maintenance.sh
    EOMAINTUNIT

    cat >/etc/systemd/system/oscar-macos-maintenance.timer <<'EOMAINTTIMER'
    [Unit]
    Description=Weekly OSCAR macOS VM zero-downtime storage maintenance and APFS sparse trim

    [Timer]
    OnCalendar=Sun *-*-* 03:30:00
    RandomizedDelaySec=1800
    Persistent=true

    [Install]
    WantedBy=timers.target
    EOMAINTTIMER

    systemctl daemon-reload
    systemctl enable oscar-vm-boot.service || true
    systemctl enable --now oscar-macos-maintenance.timer || true

    # Tune Linux kernel limits for 50-lane OSCAR + PostgreSQL 19 workloads.
    cat >/etc/sysctl.d/99-oscar.conf <<'EOSYSCTL'
    vm.max_map_count = 262144
    fs.inotify.max_user_watches = 524288
    fs.inotify.max_user_instances = 1024
    net.core.somaxconn = 4096
    EOSYSCTL
    sysctl --system >/dev/null 2>&1 || true

    # Install baseline packages and official Docker CE repository (pinned GPG key).
    apt-get update -qq
    apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg unzip jq openssl acl util-linux unattended-upgrades

    if ! command -v docker >/dev/null 2>&1; then
      install -m 0755 -d /etc/apt/keyrings
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
      . /etc/os-release
      arch=\$(dpkg --print-architecture)
      cat >/etc/apt/sources.list.d/docker.sources <<EODOCKER
    Types: deb
    URIs: https://download.docker.com/linux/ubuntu
    Suites: \${VERSION_CODENAME}
    Components: stable
    Signed-By: /etc/apt/keyrings/docker.asc
    Architectures: \${arch}
    EODOCKER
      apt-get update -qq
      apt-get install -y --no-install-recommends \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    fi

    # Configure bounded Docker JSON logging and hand boot startup to
    # oscar-vm-boot.service so Docker never starts before Lima mounts /srv/oscar.
    install -d -m 0755 /etc/docker
    cat >/etc/docker/daemon.json <<'EODAEMON'
    {
      "log-driver": "json-file",
      "log-opts": {
        "max-size": "10m",
        "max-file": "3"
      },
      "live-restore": false
    }
    EODAEMON
    systemctl daemon-reload
    systemctl disable containerd.service docker.service docker.socket || true
    /usr/local/libexec/oscar-docker-storage-mount.sh
    /usr/local/libexec/oscar-storage-lock-init.sh
    systemctl restart containerd.service docker.socket docker.service
    systemctl enable --now unattended-upgrades || true
    date -u +%Y-%m-%dT%H:%M:%SZ >/var/lib/oscar-host/last-patched-at

probes:
- script: |
    #!/bin/bash
    set -euo pipefail
    timeout 60s bash -c 'until sudo docker info >/dev/null 2>&1; do sleep 2; done'
    [ "\$(findmnt -n -o FSTYPE /srv/oscar 2>/dev/null || true)" = "ext4" ]
    [ "\$(stat -c %d /srv/oscar)" != "\$(stat -c %d /)" ]
    [ "\$(stat -c %d /var/lib/docker)" = "\$(stat -c %d /srv/oscar)" ]
    [ "\$(stat -c %d /var/lib/containerd)" = "\$(stat -c %d /srv/oscar)" ]
    [ -d /run/lock/oscar-storage ] && [ ! -L /run/lock/oscar-storage ]
  hint: Inspect /var/log/cloud-init-output.log inside the OSCAR Linux VM.

# Strict port-forwarding allowlist: expose only OSCAR HTTPS, HTTP redirect,
# and loopback Training Sandbox (8444). Block all internal ports (e.g. 5432, 8282).
portForwards:
- guestIP: "0.0.0.0"
  guestPort: ${https_port}
  hostIP: "0.0.0.0"
  hostPort: ${https_port}
  proto: tcp
${forward_http}
- guestIP: "0.0.0.0"
  guestPort: 8444
  hostIP: "127.0.0.1"
  hostPort: ${sandbox_port}
  proto: tcp
- guestIP: "0.0.0.0"
  guestIPMustBeZero: false
  proto: any
  ignore: true
EOF
}

save_host_config() {
    local https_port=$1 ubuntu_ver=$2 cpus=$3 mem_gib=$4 disk_gib=$5
    mkdir -p "$state_dir"
    chmod 0700 "$state_dir"
    cat >"$state_dir/vm.env" <<EOF
OSCAR_MACOS_VM_NAME=${vm_name}
OSCAR_MACOS_DISK_NAME=${disk_name}
OSCAR_MACOS_HTTPS_PORT=${https_port}
OSCAR_MACOS_UBUNTU_VERSION=${ubuntu_ver}
OSCAR_MACOS_CPUS=${cpus}
OSCAR_MACOS_MEMORY_GIB=${mem_gib}
OSCAR_MACOS_DISK_GIB=${disk_gib}
EOF
    chmod 0600 "$state_dir/vm.env"
}

load_host_config_value() {
    local key=$1 default_val=$2 val=''
    if [ -f "$state_dir/vm.env" ]; then
        val=$(awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$state_dir/vm.env")
    fi
    if [ -n "$val" ]; then printf '%s' "$val"; else printf '%s' "$default_val"; fi
}

vm_exec_root() {
    "$limactl_bin" shell --workdir / "$vm_name" -- sudo "$@"
}

vm_active_release_dir() {
    vm_exec_root sh -c 'if [ -s /srv/oscar/.active-release ]; then head -n 1 /srv/oscar/.active-release | tr -d "\r\n"; fi' 2>/dev/null || true
}

ensure_vm_maintenance_timer() {
    vm_exec_root sh -eu -c '
        install -d -o root -g root -m 0755 /usr/local/libexec /etc/systemd/system
        cat >/usr/local/libexec/oscar-macos-maintenance.sh <<'\''EOMAINTSCRIPT'\''
#!/bin/sh
set -eu
lock_file=/run/lock/oscar-macos-maintenance.lock
exec 9>"$lock_file"
if command -v flock >/dev/null 2>&1; then
  flock -n 9 || exit 0
fi
active_rel=""
if [ -s /srv/oscar/.active-release ]; then
  active_rel=$(head -n 1 /srv/oscar/.active-release | tr -d "\r\n")
fi
if [ -n "$active_rel" ] && [ -f "$active_rel/oscar-update.sh" ]; then
  bash "$active_rel/oscar-update.sh" prune-after-upgrade </dev/null || echo "WARN: prune-after-upgrade failed" >&2
fi
if command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker.service; then
  docker image prune --force --filter "dangling=true" </dev/null || echo "WARN: docker image prune failed" >&2
  docker builder prune --force --filter "until=24h" </dev/null || echo "WARN: docker builder prune (24h) failed" >&2
  docker builder prune --force --reserved-space 4GB </dev/null \
    || docker builder prune --force --keep-storage 4GB </dev/null || echo "WARN: docker builder prune (4GB cap) failed" >&2
fi
if command -v journalctl >/dev/null 2>&1; then
  journalctl --vacuum-size=256M --vacuum-time=14d || echo "WARN: journalctl vacuum failed" >&2
fi
if command -v fstrim >/dev/null 2>&1; then
  fstrim -v /srv/oscar || echo "WARN: fstrim /srv/oscar failed" >&2
  fstrim -v / || echo "WARN: fstrim / failed" >&2
fi
EOMAINTSCRIPT
        chmod 0755 /usr/local/libexec/oscar-macos-maintenance.sh
        cat >/etc/systemd/system/oscar-macos-maintenance.service <<'\''EOMAINTUNIT'\''
[Unit]
Description=OSCAR macOS VM zero-downtime Docker cache prune, journal vacuum, and online APFS fstrim
After=oscar-vm-boot.service docker.service

[Service]
Type=oneshot
TimeoutStartSec=1800
Nice=15
IOSchedulingClass=idle
ExecStart=/usr/local/libexec/oscar-macos-maintenance.sh
EOMAINTUNIT
        cat >/etc/systemd/system/oscar-macos-maintenance.timer <<'\''EOMAINTTIMER'\''
[Unit]
Description=Weekly OSCAR macOS VM zero-downtime storage maintenance and APFS sparse trim

[Timer]
OnCalendar=Sun *-*-* 03:30:00
RandomizedDelaySec=1800
Persistent=true

[Install]
WantedBy=timers.target
EOMAINTTIMER
        systemctl daemon-reload
        systemctl enable --now oscar-macos-maintenance.timer >/dev/null 2>&1 || true
    ' || true
}

ensure_vm_running() {
    require_limactl
    if ! vm_exists; then
        fail "OSCAR macOS Linux VM '$vm_name' is not provisioned yet. Run: bash oscar.sh macos provision"
    fi
    local st
    st=$(vm_status)
    if [ "$st" != "Running" ]; then
        heading "Starting OSCAR macOS Linux VM ($vm_name)"
        "$limactl_bin" start --tty=false "$vm_name"
    fi
}

sync_release_into_vm() {
    ensure_vm_running
    local ver target_dir
    ver=$(release_version)
    target_dir="/srv/oscar/oscar-${ver}"
    heading "Staging OSCAR ${ver} into native ext4 VM (${target_dir})"
    vm_exec_root mkdir -p "$target_dir"
    # Stream release files cleanly without host macOS metadata (.DS_Store/AppleDouble)
    # and without overwriting live ext4 .env, secrets/, tls/, ups/, host-health/, or host-ipc/.
    COPYFILE_DISABLE=1 tar -cf - \
        --exclude='./.env' \
        --exclude='./secrets' \
        --exclude='./tls' \
        --exclude='./ups' \
        --exclude='./host-health' \
        --exclude='./host-ipc' \
        --exclude='./.DS_Store' \
        --exclude='*/.DS_Store' \
        --exclude='./._*' \
        --exclude='*/._*' \
        -C "$script_dir" . |
        "$limactl_bin" shell --workdir / "$vm_name" -- sudo tar -xf - -m -C "$target_dir" --no-same-owner
    vm_exec_root chmod 0755 \
        "$target_dir/oscar.sh" \
        "$target_dir/oscar-setup.sh" \
        "$target_dir/oscar-storage.sh" \
        "$target_dir/oscar-macos-vm.sh" 2>/dev/null || true
    printf 'Staged OSCAR %s cleanly at %s inside %s.\n' "$ver" "$target_dir" "$vm_name"
}

cmd_check() {
    require_darwin
    heading 'OSCAR macOS Headless Linux VM Check'
    printf 'macOS host: %s (%s)\n' "$(sw_vers -productVersion 2>/dev/null || uname -r)" "$(uname -m)"
    if command -v "$limactl_bin" >/dev/null 2>&1; then
        printf 'Lima CLI: %s\n' "$("$limactl_bin" --version 2>/dev/null || echo installed)"
    else
        printf 'Lima CLI: MISSING (install with: brew install lima)\n'
    fi
    if command -v "$limactl_bin" >/dev/null 2>&1; then
        local st
        st=$(vm_status)
        printf 'VM (%s): %s\n' "$vm_name" "${st:-not provisioned}"
        if disk_exists; then
            printf 'Storage disk (%s): present\n' "$disk_name"
        else
            printf 'Storage disk (%s): not created\n' "$disk_name"
        fi
    fi
    printf 'Configured HTTPS port: %s\n' "$(load_host_config_value OSCAR_MACOS_HTTPS_PORT 443)"
    if [ "$(vm_status)" = "Running" ]; then
        local active_rel
        active_rel=$(vm_active_release_dir)
        printf 'Active release inside VM: %s\n' "${active_rel:-none}"
        vm_exec_root sh -c '
            printf "Guest kernel: %s (%s)\n" "$(uname -r)" "$(uname -m)"
            printf "Root FS: %s\n" "$(findmnt -n -o FSTYPE,SIZE,USED,AVAIL,USE% / 2>/dev/null || echo unknown)"
            printf "Storage FS: %s\n" "$(findmnt -n -o FSTYPE,SIZE,USED,AVAIL,USE% /srv/oscar 2>/dev/null || echo unmounted)"
            if [ -d /var/lib/containerd ] && [ -d /srv/oscar ]; then
                if [ "$(stat -c %d /var/lib/containerd)" = "$(stat -c %d /srv/oscar)" ]; then
                    printf "containerd storage: oscar-data (/srv/oscar/containerd)\n"
                else
                    printf "containerd storage: VM root disk (run '\''bash oscar.sh macos compact --confirm COMPACT'\'' to reclaim BuildKit cache)\n"
                fi
            fi
            maint_state=$(systemctl is-active oscar-macos-maintenance.timer 2>/dev/null || echo inactive)
            printf "Weekly auto-trim & prune timer: %s\n" "$maint_state"
            docker --version 2>/dev/null || true
        '
        local datadisk_path="${HOME}/.lima/_disks/${disk_name}/datadisk"
        if [ -f "$datadisk_path" ] && command -v python3 >/dev/null 2>&1; then
            python3 - "$datadisk_path" <<'PY' 2>/dev/null || true
import os, sys
st = os.stat(sys.argv[1])
print(f"Host APFS sparse disk: {st.st_blocks * 512 / (1024 ** 3):.1f} GiB allocated / {st.st_size / (1024 ** 3):.1f} GiB logical")
PY
        fi
    fi
    printf 'Power / UPS (pmset -g batt):\n'
    if [ -n "$pmset_mock_file" ] && [ -r "$pmset_mock_file" ]; then
        cat "$pmset_mock_file"
    elif command -v pmset >/dev/null 2>&1; then
        pmset -g batt || true
    else
        printf '  pmset unavailable\n'
    fi
}

cmd_provision() {
    require_darwin
    require_limactl
    local cpus mem_gib disk_gib https_port ubuntu_ver
    cpus=$(default_vm_cpus)
    mem_gib=$(default_vm_memory_gib)
    disk_gib=100
    https_port=443
    ubuntu_ver=24.04

    while [ $# -gt 0 ]; do
        case "$1" in
            --cpus) cpus=${2:-}; shift 2 ;;
            --memory) mem_gib=${2:-}; shift 2 ;;
            --disk-size) disk_gib=${2:-}; shift 2 ;;
            --https-port|--port) https_port=${2:-}; shift 2 ;;
            --ubuntu) ubuntu_ver=${2:-}; shift 2 ;;
            *) fail "Unknown provision option: $1" ;;
        esac
    done

    validate_identifier 'VM name' "$vm_name"
    validate_identifier 'Disk name' "$disk_name"
    validate_positive_int '--cpus' "$cpus" 2 64
    validate_positive_int '--memory' "$mem_gib" 4 64
    validate_positive_int '--disk-size' "$disk_gib" 40 4096
    validate_positive_int '--https-port' "$https_port" 1 65535
    if [ "$https_port" = "80" ]; then
        fail '--https-port cannot be 80 (reserved for HTTP-to-HTTPS redirect).'
    fi
    case "$ubuntu_ver" in
        24.04|26.04) ;;
        *) fail "--ubuntu must be 24.04 or 26.04 (got: $ubuntu_ver)." ;;
    esac

    if vm_exists; then
        printf 'OSCAR Linux VM "%s" already exists (status: %s).\n' "$vm_name" "$(vm_status)"
        ensure_vm_running
        save_host_config "$https_port" "$ubuntu_ver" "$cpus" "$mem_gib" "$disk_gib"
        return 0
    fi

    heading "Provisioning dedicated native ext4 storage disk ($disk_name, ${disk_gib}GiB sparse raw)"
    if disk_exists; then
        printf 'Reusing existing persistent Lima ext4 disk "%s".\n' "$disk_name"
    else
        "$limactl_bin" disk create "$disk_name" --size "${disk_gib}GiB" --format raw
    fi

    mkdir -p "$state_dir"
    chmod 0700 "$state_dir"
    local yaml_path="$state_dir/${vm_name}.yaml"
    render_lima_yaml "$cpus" "$mem_gib" "$https_port" "$ubuntu_ver" "$yaml_path"
    chmod 0600 "$yaml_path"
    save_host_config "$https_port" "$ubuntu_ver" "$cpus" "$mem_gib" "$disk_gib"

    heading "Creating and booting hardened Apple vz Linux VM ($vm_name, Ubuntu ${ubuntu_ver}, ${cpus} vCPU, ${mem_gib}GiB RAM)"
    "$limactl_bin" start --tty=false --name="$vm_name" "$yaml_path"

    heading "Verifying native ext4 isolation and Docker CE inside $vm_name"
    vm_exec_root sh -eu -c '
        fstype=$(findmnt -n -o FSTYPE /srv/oscar)
        [ "$fstype" = "ext4" ] || { echo "Expected ext4 at /srv/oscar, found $fstype" >&2; exit 1; }
        docker version --format "Docker Engine {{.Server.Version}} ({{.Server.Os}}/{{.Server.Arch}})"
        docker compose version
    '
    printf '\nOSCAR macOS Linux VM "%s" is ready (HTTPS port %s forwarded to 0.0.0.0:%s).\n' \
        "$vm_name" "$https_port" "$https_port"
    printf 'Next step: bash oscar.sh init --hostname %s --port %s\n' \
        "$(scutil --get LocalHostName 2>/dev/null || hostname -s).local" "$https_port"
}

parse_pmset_batt() {
    # Reads `pmset -g batt` on stdin and outputs KEY=VALUE lines (safe to eval-free read).
    awk '
        BEGIN {
            source = "unknown"
            present = 0
            kind = "none"
            name = ""
            pct = ""
            state_raw = ""
            runtime_sec = ""
        }
        NR == 1 {
            if ($0 ~ /AC Power/) source = "ac"
            else if ($0 ~ /Battery Power/ || $0 ~ /UPS Power/) source = "battery"
        }
        /InternalBattery|UPS/ {
            present = 1
            if ($0 ~ /UPS/) kind = "ups"
            else kind = "internal-battery"
            line = $0
            sub(/^[[:space:]]*-/, "", line)
            name = line
            sub(/[[:space:]]*\(.*$/, "", name)
            sub(/\t.*$/, "", name)
            if (match(line, /[0-9]+%/)) {
                pct = substr(line, RSTART, RLENGTH - 1)
            }
            if (line ~ /discharging/) state_raw = "discharging"
            else if (line ~ /charging/) state_raw = "charging"
            else if (line ~ /charged/) state_raw = "charged"
            else if (line ~ /finishing charge/) state_raw = "finishing-charge"
            else if (line ~ /AC attached/) state_raw = "ac-attached"
            if (match(line, /[0-9]+:[0-9]+[[:space:]]+remaining/)) {
                rem = substr(line, RSTART, RLENGTH)
                sub(/[[:space:]]+remaining/, "", rem)
                split(rem, hm, ":")
                total_sec = (hm[1] * 3600) + (hm[2] * 60)
                if (total_sec > 0 || source == "battery" || state_raw == "discharging") {
                    runtime_sec = total_sec
                }
            }
        }
        END {
            printf "SOURCE=%s\nPRESENT=%d\nKIND=%s\nNAME=%s\nPCT=%s\nSTATE_RAW=%s\nRUNTIME_SEC=%s\n", \
                source, present, kind, name, pct, state_raw, runtime_sec
        }
    '
}

build_macos_ups_json() {
    local pmset_output=$1 min_pct=$2 min_rt=$3 auto_sd=$4 shutdown_in_progress=$5
    local source='unknown' present='0' kind='none' name='' pct='' state_raw='' runtime_sec=''
    local line key val
    while IFS= read -r line; do
        key=${line%%=*}
        val=${line#*=}
        case "$key" in
            SOURCE) source=$val ;;
            PRESENT) present=$val ;;
            KIND) kind=$val ;;
            NAME) name=$val ;;
            PCT) pct=$val ;;
            STATE_RAW) state_raw=$val ;;
            RUNTIME_SEC) runtime_sec=$val ;;
        esac
    done <<EOF
$(printf '%s\n' "$pmset_output" | parse_pmset_batt)
EOF

    local updated_at configured='false' driver='macos-pmset' model='' state='UNCONFIGURED'
    local on_battery='false' low_battery='false' message=''
    updated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    if [ "$present" = "1" ]; then
        configured='true'
        if [ "$kind" = "ups" ]; then
            model='macOS USB HID UPS'
        else
            model='Apple Built-In Battery UPS'
        fi
        if [ "$source" = "battery" ] || [ "$state_raw" = "discharging" ]; then
            on_battery='true'
            state='ON_BATTERY'
            if [ -n "$pct" ] && [ "$pct" -le "$min_pct" ]; then
                low_battery='true'
                state='LOW_BATTERY'
            elif [ -n "$runtime_sec" ] && [ "$runtime_sec" -gt 0 ] && [ "$runtime_sec" -le "$min_rt" ]; then
                low_battery='true'
                state='LOW_BATTERY'
            fi
            if [ "$low_battery" = "true" ]; then
                message="macOS power loss: battery below shutdown threshold (${pct:-?}% charge)."
            else
                message="macOS running on battery/UPS power (${pct:-?}% charge)."
            fi
        else
            state='ONLINE'
            message="macOS AC power online (${pct:-100}% charge, ${state_raw:-online})."
        fi
    else
        message='No macOS internal battery or USB HID UPS reported by pmset.'
    fi

    if [ "$shutdown_in_progress" = "true" ]; then
        state='SHUTTING_DOWN'
        message='OSCAR macOS UPS low-battery threshold reached: flushing PostgreSQL and stopping containers.'
    fi

    cat <<EOF
{
  "schemaVersion": 1,
  "configured": $(json_bool "$configured"),
  "driver": $(json_string_or_null "$driver"),
  "upsName": $(json_string_or_null "$name"),
  "model": $(json_string_or_null "$model"),
  "status": "$(json_escape "$state")",
  "rawStatus": $(json_string_or_null "${source}:${state_raw}"),
  "onBattery": $(json_bool "$on_battery"),
  "lowBattery": $(json_bool "$low_battery"),
  "replaceBattery": false,
  "overload": false,
  "shutdownInProgress": $(json_bool "$shutdown_in_progress"),
  "batteryChargePct": $(json_number_or_null "$pct"),
  "batteryRuntimeSeconds": $(json_number_or_null "$runtime_sec"),
  "loadPct": null,
  "inputVoltage": null,
  "shutdownPolicy": {
    "autoShutdownEnabled": $(json_bool "$auto_sd"),
    "minBatteryPct": $(json_number_or_null "$min_pct"),
    "minRuntimeSeconds": $(json_number_or_null "$min_rt"),
    "powerOffHost": false
  },
  "updatedAt": "${updated_at}",
  "message": "$(json_escape "$message")"
}
EOF
}

cmd_ups_sync() {
    require_darwin
    local min_pct=20 min_rt=300 auto_sd='false' print_only='false'
    while [ $# -gt 0 ]; do
        case "$1" in
            --min-battery-pct) min_pct=${2:-}; shift 2 ;;
            --min-runtime-seconds) min_rt=${2:-}; shift 2 ;;
            --auto-shutdown) auto_sd='true'; shift ;;
            --print-only) print_only='true'; shift ;;
            *) fail "Unknown ups-sync option: $1" ;;
        esac
    done
    validate_positive_int '--min-battery-pct' "$min_pct" 5 95
    validate_positive_int '--min-runtime-seconds' "$min_rt" 60 7200

    local pmset_out=''
    if [ -n "$pmset_mock_file" ] && [ -r "$pmset_mock_file" ]; then
        pmset_out=$(cat "$pmset_mock_file")
    elif command -v pmset >/dev/null 2>&1; then
        pmset_out=$(pmset -g batt 2>/dev/null || true)
    fi

    local payload
    payload=$(build_macos_ups_json "$pmset_out" "$min_pct" "$min_rt" "$auto_sd" "false")
    if [ "$print_only" = "true" ]; then
        printf '%s\n' "$payload"
        return 0
    fi

    [ "$(vm_status)" = "Running" ] || return 0
    local active_rel
    active_rel=$(vm_active_release_dir)
    [ -n "$active_rel" ] || return 0

    printf '%s\n' "$payload" | "$limactl_bin" shell --workdir / "$vm_name" -- sudo sh -eu -c '
        rel_dir=$1
        install -d -o root -g root -m 0755 "$rel_dir/ups"
        tmp="$rel_dir/ups/.status.json.tmp.$$"
        cat >"$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" "$rel_dir/ups/status.json"
    ' _ "$active_rel"

    if [ "$auto_sd" = "true" ] && case "$payload" in *'"lowBattery": true'*) true ;; *) false ;; esac; then
        warn 'macOS UPS low-battery threshold reached: initiating graceful PostgreSQL CHECKPOINT and OSCAR stop.'
        local sd_payload
        sd_payload=$(build_macos_ups_json "$pmset_out" "$min_pct" "$min_rt" "$auto_sd" "true")
        printf '%s\n' "$sd_payload" | "$limactl_bin" shell --workdir / "$vm_name" -- sudo sh -eu -c '
            rel_dir=$1
            tmp="$rel_dir/ups/.status.json.tmp.$$"
            cat >"$tmp"
            chmod 0644 "$tmp"
            mv -f "$tmp" "$rel_dir/ups/status.json"
        ' _ "$active_rel"
        vm_exec_root sh -eu -c '
            rel_dir=$1
            if [ -n "$(docker ps --filter "name=^/oscar-postgres-1$" --format "{{.Names}}")" ]; then
                pg_pw=$(head -n 1 "$rel_dir/secrets/postgres-bootstrap-password.txt" | tr -d "\r\n")
                docker exec -e PGPASSWORD="$pg_pw" oscar-postgres-1 psql -h 127.0.0.1 -U oscar_bootstrap -d gis -c "CHECKPOINT;" >/dev/null 2>&1 || true
            fi
            bash "$rel_dir/oscar.sh" stop || true
        ' _ "$active_rel"
        "$limactl_bin" stop "$vm_name" || true
    fi
}

cmd_patch() {
    require_darwin
    ensure_vm_running
    heading "Applying Ubuntu security and Docker CE updates inside $vm_name"
    vm_exec_root bash -euo pipefail -c '
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get -o APT::Get::Always-Include-Phased-Updates=true dist-upgrade -y
        apt-get autoremove -y -qq
        date -u +%Y-%m-%dT%H:%M:%SZ >/var/lib/oscar-host/last-patched-at
        if [ -f /var/run/reboot-required ]; then
            printf "REBOOT_REQUIRED=true\n"
            printf "Run: bash oscar.sh macos restart-vm\n"
        else
            printf "REBOOT_REQUIRED=false\n"
        fi
    '
}

cmd_restart_vm() {
    require_darwin
    ensure_vm_running
    local active_rel
    active_rel=$(vm_active_release_dir)
    heading "Gracefully restarting OSCAR Linux VM ($vm_name)"
    if [ -n "$active_rel" ]; then
        vm_exec_root sh -eu -c '
            rel_dir=$1
            if [ -f "$rel_dir/oscar.sh" ] && [ -f "$rel_dir/.env" ]; then
                bash "$rel_dir/oscar.sh" stop || true
            fi
        ' _ "$active_rel"
    fi
    "$limactl_bin" stop "$vm_name"
    "$limactl_bin" start --tty=false "$vm_name"
    vm_exec_root sh -eu -c '
        if systemctl cat oscar-vm-boot.service >/dev/null 2>&1; then
            systemctl start oscar-vm-boot.service
        fi
    '
    if [ -n "$active_rel" ]; then
        vm_exec_root bash "$active_rel/oscar.sh" start
    fi
    printf 'OSCAR Linux VM "%s" restarted cleanly.\n' "$vm_name"
}

cmd_compact() {
    require_darwin
    local confirm_val=''
    while [ $# -gt 0 ]; do
        case "$1" in
            --confirm) confirm_val=${2:-}; shift 2 ;;
            *) fail "Unknown compact option: $1" ;;
        esac
    done
    [ "$confirm_val" = "COMPACT" ] ||
        fail 'Compaction briefly stops OSCAR to flush PostgreSQL and trim sparse APFS blocks. Re-run with: --confirm COMPACT'
    ensure_vm_running
    local active_rel
    active_rel=$(vm_active_release_dir)
    heading "Compacting sparse ext4 storage disk ($disk_name) inside $vm_name"
    if [ -n "$active_rel" ]; then
        vm_exec_root sh -eu -c '
            rel_dir=$1
            if [ -n "$(docker ps --filter "name=^/oscar-postgres-1$" --format "{{.Names}}")" ]; then
                pg_pw=$(head -n 1 "$rel_dir/secrets/postgres-bootstrap-password.txt" | tr -d "\r\n")
                docker exec -e PGPASSWORD="$pg_pw" oscar-postgres-1 psql -h 127.0.0.1 -U oscar_bootstrap -d gis -c "CHECKPOINT;" >/dev/null 2>&1 || true
            fi
            bash "$rel_dir/oscar.sh" stop || true
        ' _ "$active_rel"
    fi
    vm_exec_root sh -c 'docker builder prune -af >/dev/null 2>&1 || true'
    vm_exec_root fstrim -v /srv/oscar || true
    vm_exec_root fstrim -v / || true
    if [ -n "$active_rel" ]; then
        vm_exec_root bash "$active_rel/oscar.sh" start
    fi
    printf 'Sparse APFS block trim completed for "%s".\n' "$disk_name"
}

cmd_export_backup() {
    require_darwin
    local backup_id='' dest_dir=''
    while [ $# -gt 0 ]; do
        case "$1" in
            --backup) backup_id=${2:-}; shift 2 ;;
            --dest) dest_dir=${2:-}; shift 2 ;;
            *) fail "Unknown export-backup option: $1" ;;
        esac
    done
    case "$backup_id" in
        ''|*/*|*..*) fail '--backup must be a valid backup snapshot ID (no slashes or ..).' ;;
    esac
    [ -n "$dest_dir" ] || fail '--dest is required (e.g., --dest /Volumes/OSCAR-Backup).'
    [ -d "$dest_dir" ] && [ -w "$dest_dir" ] || fail "Destination directory is missing or not writable: $dest_dir"
    ensure_vm_running
    local out_path="$dest_dir/$backup_id"
    mkdir -p "$out_path"
    heading "Exporting verified backup snapshot $backup_id to $out_path"
    "$limactl_bin" shell --workdir / "$vm_name" -- sudo tar -cf - \
        -C "/srv/oscar/oscar-storage/backups/$backup_id" . | tar -xf - -C "$out_path"
    if [ -f "$out_path/SHA256SUMS" ]; then
        (cd "$out_path" && shasum -a 256 -c SHA256SUMS)
    fi
    printf 'Exported backup %s cleanly to %s.\n' "$backup_id" "$out_path"
}

render_launchdaemon_plists() {
    local owner_user=$1 runner_script=$2 vm_plist=$3 ups_plist=$4
    local log_dir="/Users/${owner_user}/Library/Logs/oscar-macos"
    cat >"$vm_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.oscar.macos-vm</string>
    <key>UserName</key>
    <string>${owner_user}</string>
    <key>GroupName</key>
    <string>staff</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${runner_script}</string>
        <string>vm-ensure-running</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key>
        <string>/Users/${owner_user}</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${log_dir}/vm.out.log</string>
    <key>StandardErrorPath</key>
    <string>${log_dir}/vm.err.log</string>
</dict>
</plist>
EOF

    cat >"$ups_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.oscar.macos-ups</string>
    <key>UserName</key>
    <string>${owner_user}</string>
    <key>GroupName</key>
    <string>staff</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${runner_script}</string>
        <string>ups-sync</string>
        <string>--auto-shutdown</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key>
        <string>/Users/${owner_user}</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>StartInterval</key>
    <integer>15</integer>
    <key>StandardOutPath</key>
    <string>${log_dir}/ups.out.log</string>
    <key>StandardErrorPath</key>
    <string>${log_dir}/ups.err.log</string>
</dict>
</plist>
EOF
}

cmd_install_daemon() {
    require_darwin
    local harden_power='false' owner_user=''
    owner_user=${SUDO_USER:-$(id -un)}
    while [ $# -gt 0 ]; do
        case "$1" in
            --harden-power) harden_power='true'; shift ;;
            --user) owner_user=${2:-}; shift 2 ;;
            *) fail "Unknown install-daemon option: $1" ;;
        esac
    done
    case "$owner_user" in
        ''|root|*[!A-Za-z0-9._-]*) fail "Invalid macOS owning username: $owner_user (must be a non-root user)." ;;
    esac

    local installed_bin="/Users/${owner_user}/.local/bin/oscar-macos-vm.sh"
    local log_dir="/Users/${owner_user}/Library/Logs/oscar-macos"
    mkdir -p "/Users/${owner_user}/.local/bin" "$log_dir" "$launchd_dir"
    cp -f "$script_dir/oscar-macos-vm.sh" "$installed_bin"
    chmod 0755 "$installed_bin"
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        chown "${owner_user}:staff" "$installed_bin" "$log_dir"
    fi

    local vm_plist="${launchd_dir}/com.oscar.macos-vm.plist"
    local ups_plist="${launchd_dir}/com.oscar.macos-ups.plist"
    render_launchdaemon_plists "$owner_user" "$installed_bin" "$vm_plist" "$ups_plist"

    if [ "$allow_non_darwin" = "1" ]; then
        printf 'Rendered LaunchDaemons: %s %s\n' "$vm_plist" "$ups_plist"
        return 0
    fi

    [ "${EUID:-$(id -u)}" -eq 0 ] || fail 'install-daemon writes to /Library/LaunchDaemons and requires sudo (e.g., sudo bash oscar.sh macos install-daemon).'
    chown root:wheel "$vm_plist" "$ups_plist"
    chmod 0644 "$vm_plist" "$ups_plist"
    launchctl bootout system/com.oscar.macos-vm 2>/dev/null || true
    launchctl bootout system/com.oscar.macos-ups 2>/dev/null || true
    launchctl bootstrap system "$vm_plist"
    launchctl bootstrap system "$ups_plist"

    if [ "$harden_power" = "true" ]; then
        heading 'Hardening macOS AC power management for 24/7 headless uptime'
        pmset -c sleep 0 disksleep 0 standby 0 powernap 0 womp 1 autorestart 1
    fi
    printf 'Installed LaunchDaemons com.oscar.macos-vm and com.oscar.macos-ups (UserName=%s).\n' "$owner_user"
}

cmd_uninstall_daemon() {
    require_darwin
    if [ "$allow_non_darwin" != "1" ]; then
        [ "${EUID:-$(id -u)}" -eq 0 ] || fail 'uninstall-daemon requires sudo.'
        launchctl bootout system/com.oscar.macos-vm 2>/dev/null || true
        launchctl bootout system/com.oscar.macos-ups 2>/dev/null || true
    fi
    rm -f "${launchd_dir}/com.oscar.macos-vm.plist" "${launchd_dir}/com.oscar.macos-ups.plist"
    printf 'Removed com.oscar.macos-vm and com.oscar.macos-ups LaunchDaemons.\n'
}

cmd_destroy() {
    require_darwin
    require_limactl
    local confirm_val='' delete_storage='false'
    while [ $# -gt 0 ]; do
        case "$1" in
            --confirm) confirm_val=${2:-}; shift 2 ;;
            --delete-storage) delete_storage='true'; shift ;;
            *) fail "Unknown destroy option: $1" ;;
        esac
    done
    [ "$confirm_val" = "DESTROY" ] ||
        fail 'Destroying the OSCAR Linux VM requires explicit confirmation: --confirm DESTROY'
    if vm_exists; then
        "$limactl_bin" delete --force "$vm_name"
    fi
    if [ "$delete_storage" = "true" ] && disk_exists; then
        "$limactl_bin" disk delete "$disk_name"
        printf 'Deleted VM "%s" and persistent ext4 disk "%s".\n' "$vm_name" "$disk_name"
    else
        printf 'Deleted VM "%s" (persistent ext4 disk "%s" preserved).\n' "$vm_name" "$disk_name"
    fi
}

cmd_delegate() {
    require_darwin
    local subcmd=${1:-help}
    shift || true

    case "$subcmd" in
        help|-h|--help)
            print_help
            return 0
            ;;
        check)
            cmd_check
            return 0
            ;;
    esac

    ensure_vm_running
    local ver target_dir active_rel
    ver=$(release_version)
    target_dir="/srv/oscar/oscar-${ver}"

    case "$subcmd" in
        init)
            sync_release_into_vm
            local has_port='false' arg
            for arg in ${@+"$@"}; do
                if [ "$arg" = "--port" ]; then has_port='true'; fi
            done
            local configured_port
            configured_port=$(load_host_config_value OSCAR_MACOS_HTTPS_PORT 443)
            local init_args=()
            if [ "$has_port" = "false" ] && [ "$configured_port" != "443" ]; then
                init_args=(--port "$configured_port" ${@+"$@"})
            else
                init_args=(${@+"$@"})
            fi
            if [ -n "${OSCAR_SETUP_ADMIN_PASSWORD:-}" ]; then
                printf '%s\n' "$OSCAR_SETUP_ADMIN_PASSWORD" |
                    "$limactl_bin" shell --workdir / "$vm_name" -- sudo bash -euo pipefail -c '
                        IFS= read -r OSCAR_SETUP_ADMIN_PASSWORD
                        export OSCAR_SETUP_ADMIN_PASSWORD
                        target_dir=$1; shift
                        exec bash "$target_dir/oscar.sh" init "$@" </dev/null
                    ' _ "$target_dir" ${init_args[@]+"${init_args[@]}"}
            else
                vm_exec_root bash "$target_dir/oscar.sh" init ${init_args[@]+"${init_args[@]}"}
            fi
            vm_exec_root sh -eu -c 'printf "%s\n" "$1" >/srv/oscar/.active-release && chmod 0644 /srv/oscar/.active-release' _ "$target_dir"
            cmd_ups_sync || true
            ;;
        upgrade)
            sync_release_into_vm
            active_rel=$(vm_active_release_dir)
            [ -n "$active_rel" ] || fail 'No active OSCAR release found in /srv/oscar/.active-release inside the VM. Run init first.'
            if [ "$active_rel" != "$target_dir" ]; then
                vm_exec_root sh -eu -c '
                    src=$1; dst=$2
                    cp -a "$src/.env" "$src/secrets" "$src/tls" "$dst/"
                    chmod 0600 "$dst/.env"
                ' _ "$active_rel" "$target_dir"
            fi
            vm_exec_root sh -c '
                root_pct=$(df -P / 2>/dev/null | awk "NR==2 { gsub(/%/, \"\", \$5); print \$5 }")
                case "${root_pct:-0}" in
                    *[!0-9]*|"") root_pct=0 ;;
                esac
                if [ "$root_pct" -ge 75 ] && [ -d /var/lib/containerd ] && [ "$(stat -c %d /var/lib/containerd)" = "$(stat -c %d /)" ]; then
                    echo "WARNING: VM root disk is ${root_pct}% full with /var/lib/containerd on rootfs; pruning stale Docker BuildKit cache before upgrade." >&2
                    docker builder prune -af >/dev/null 2>&1 || true
                fi
            ' || true
            vm_exec_root bash "$target_dir/oscar.sh" upgrade ${@+"$@"}
            vm_exec_root sh -eu -c 'printf "%s\n" "$1" >/srv/oscar/.active-release && chmod 0644 /srv/oscar/.active-release' _ "$target_dir"
            ensure_vm_maintenance_timer
            vm_exec_root sh -c 'fstrim -v /srv/oscar >/dev/null 2>&1 || true; fstrim -v / >/dev/null 2>&1 || true' || true
            cmd_ups_sync || true
            ;;
        support-bundle)
            active_rel=$(vm_active_release_dir)
            if [ -z "$active_rel" ]; then
                sync_release_into_vm
                active_rel=$target_dir
            fi
            local host_out='' guest_out="/tmp/oscar-support-bundle-$$.zip"
            host_out="$(pwd)/oscar-support-bundle-$(date -u +%Y%m%dT%H%M%SZ).zip"
            local sb_args=() skip_next='false' a
            for a in ${@+"$@"}; do
                if [ "$skip_next" = "true" ]; then
                    host_out=$a
                    skip_next='false'
                    continue
                fi
                if [ "$a" = "--output" ] || [ "$a" = "-o" ]; then
                    skip_next='true'
                    continue
                fi
                sb_args+=("$a")
            done
            vm_exec_root bash "$active_rel/oscar.sh" support-bundle --output "$guest_out" ${sb_args[@]+"${sb_args[@]}"}
            "$limactl_bin" shell --workdir / "$vm_name" -- sudo cat "$guest_out" >"$host_out"
            chmod 0600 "$host_out"
            vm_exec_root rm -f "$guest_out"
            printf 'Copied redacted support bundle to macOS host: %s\n' "$host_out"
            ;;
        site-reference)
            active_rel=$(vm_active_release_dir)
            if [ -z "$active_rel" ]; then
                sync_release_into_vm
                active_rel=$target_dir
            fi
            local sr_format='html' sr_lang='en' sr_host_out='' sr_skip_mode='' a
            local sr_args=()
            for a in ${@+"$@"}; do
                case "$sr_skip_mode" in
                    output) sr_host_out=$a; sr_skip_mode=''; continue ;;
                    format) sr_format=$a; sr_args+=(--format "$a"); sr_skip_mode=''; continue ;;
                    lang) sr_lang=$a; sr_args+=(--lang "$a"); sr_skip_mode=''; continue ;;
                esac
                case "$a" in
                    --output|--destination|-o) sr_skip_mode='output' ;;
                    --format) sr_skip_mode='format' ;;
                    --lang) sr_skip_mode='lang' ;;
                    *) sr_args+=("$a") ;;
                esac
            done
            local sr_ext='html'
            if [ "${sr_format}" = "json" ]; then sr_ext='json'; fi
            local sr_guest_out="/tmp/oscar-site-reference-$$.${sr_ext}"
            if [ -z "$sr_host_out" ]; then
                sr_host_out="$(pwd)/oscar-site-reference-${sr_lang}-$(date -u +%Y%m%dT%H%M%SZ).${sr_ext}"
            elif [ -d "$sr_host_out" ]; then
                sr_host_out="${sr_host_out%/}/oscar-site-reference-${sr_lang}-$(date -u +%Y%m%dT%H%M%SZ).${sr_ext}"
            fi
            vm_exec_root bash "$active_rel/oscar.sh" site-reference --output "$sr_guest_out" ${sr_args[@]+"${sr_args[@]}"}
            "$limactl_bin" shell --workdir / "$vm_name" -- sudo cat "$sr_guest_out" >"$sr_host_out"
            chmod 0644 "$sr_host_out"
            vm_exec_root rm -f "$sr_guest_out"
            printf 'Copied zero-secret Site Architecture & Network Reference to macOS host: %s\n' "$sr_host_out"
            ;;
        *)
            active_rel=$(vm_active_release_dir)
            if [ -z "$active_rel" ]; then
                sync_release_into_vm
                active_rel=$target_dir
            fi
            vm_exec_root bash "$active_rel/oscar.sh" "$subcmd" ${@+"$@"}
            ;;
    esac
}

print_help() {
    cat <<'EOF'
OSCAR macOS Headless Linux VM Runtime (Apple Virtualization.framework / Lima)

Usage:
  bash oscar.sh macos <command> [options]

Commands:
  check                     Inspect macOS host, Lima, VM status, ext4 disk, and pmset UPS
  provision [options]       Create persistent ext4 disk + hardened Apple vz Ubuntu VM
                              --cpus N (2..64)        --memory GiB (4..64)
                              --disk-size GiB (40..)  --https-port PORT (default: 443)
                              --ubuntu 24.04|26.04    (default: 24.04)
  sync-release              Stage current release folder into /srv/oscar/oscar-<ver>
  patch                     Apply Ubuntu & Docker CE security updates inside the VM
  restart-vm                Gracefully stop OSCAR, restart VM, and bring OSCAR back online
  compact --confirm COMPACT Flush PostgreSQL, stop OSCAR, trim sparse APFS ext4 blocks, restart
  ups-sync [options]        Bridge macOS pmset battery/USB-HID UPS telemetry into OSCAR
                              --min-battery-pct N     --min-runtime-seconds N
                              --auto-shutdown         --print-only
  export-backup --backup ID --dest PATH
                            Copy and SHA-256-verify a VM backup snapshot onto a macOS drive
  install-daemon [--harden-power]
                            Install LaunchDaemons for headless boot-before-login + 15s UPS sync
  uninstall-daemon          Unload and remove OSCAR macOS LaunchDaemons
  shell                     Open an interactive shell inside the OSCAR Linux VM
  destroy --confirm DESTROY [--delete-storage]
                            Remove the VM (preserves ext4 storage disk unless --delete-storage)

Standard OSCAR commands run via `bash oscar.sh <cmd>` on macOS automatically
delegate into the native ext4 OSCAR Linux VM (init, upgrade, status, start, stop,
restart, logs, backup, backup-verify, restore, archive, sandbox, support-bundle,
site-reference, host-check, host-health, host-admin, update, remote-access, rpm-proxy, ups).
EOF
}

validate_identifier 'VM name' "$vm_name"
validate_identifier 'Disk name' "$disk_name"

action=${1:-help}
shift || true

case "$action" in
    help|-h|--help) print_help ;;
    check|status) cmd_check ;;
    provision) cmd_provision ${@+"$@"} ;;
    sync-release) require_darwin; sync_release_into_vm ;;
    vm-ensure-running) require_darwin; ensure_vm_running ;;
    ups-sync) cmd_ups_sync ${@+"$@"} ;;
    patch) cmd_patch ;;
    restart-vm) cmd_restart_vm ;;
    compact) cmd_compact ${@+"$@"} ;;
    export-backup) cmd_export_backup ${@+"$@"} ;;
    install-daemon) cmd_install_daemon ${@+"$@"} ;;
    uninstall-daemon) cmd_uninstall_daemon ;;
    shell) require_darwin; ensure_vm_running; exec "$limactl_bin" shell "$vm_name" ;;
    destroy) cmd_destroy ${@+"$@"} ;;
    delegate) cmd_delegate ${@+"$@"} ;;
    *) fail "Unknown macos command: $action (run 'bash oscar.sh macos help')" ;;
esac
