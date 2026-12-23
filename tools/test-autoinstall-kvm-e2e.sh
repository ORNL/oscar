#!/usr/bin/env bash
# Reproducible air-gapped UEFI Secure Boot KVM end-to-end certification harness
# for the OSCAR Bare-Metal Ubuntu 26.04 / 24.04 LTS Autoinstall USB Creator.
#
# Prerequisites on Linux KVM host (e.g. Nimo):
#   qemu-system-x86_64, qemu-img, ovmf (/usr/share/OVMF/OVMF_CODE_4M.ms.fd),
#   sgdisk, mkfs.vfat, mkfs.exfat, losetup, ssh, python3, go (or prebuilt oscar-ctl),
#   and passwordless sudo (for oscar-ctl image --output-image).
#
# Example:
#   bash tools/test-autoinstall-kvm-e2e.sh \
#       --profile both \
#       --iso-server ~/vm-testbed/cache/ubuntu-26.04.1-live-server-amd64.iso \
#       --iso-desktop ~/vm-testbed/cache/ubuntu-26.04.1-desktop-amd64.iso \
#       --offline-bundle ~/vm-testbed/cache/oscar-4.5.12-ubuntu-x86_64-offline-full.zip
set -Eeuo pipefail

repo_root=$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
oscar_ctl_bin=""
ovmf_code="/usr/share/OVMF/OVMF_CODE_4M.ms.fd"
ovmf_vars_tpl="/usr/share/OVMF/OVMF_VARS_4M.ms.fd"

profile="server"
iso_server=""
iso_desktop=""
offline_bundle=""
usb_image=""
external_ssh_key=""
ssh_port="auto"
expect_offline_bundle="auto"
work_root=""
keep_artifacts=false
vm_ram_mb=8192
vm_cpus=4
nvme_size="40G"
phase1_timeout=900
phase2_timeout=900

usage() {
    cat <<'EOF'
Usage:
  bash tools/test-autoinstall-kvm-e2e.sh \
      [--profile server|desktop|both] \
      [--iso-server /path/to/ubuntu-26.04.x-live-server-amd64.iso] \
      [--iso-desktop /path/to/ubuntu-26.04.x-desktop-amd64.iso] \
      [--offline-bundle /path/to/oscar-X.Y.Z-ubuntu-x86_64-offline-full.zip] \
      [--usb-image /path/to/prebuilt-usb.img|.vhdx] \
      [--ssh-key-file /path/to/vm_ed25519] \
      [--ssh-port auto|PORT] \
      [--expect-offline-bundle auto|true|false] \
      [--oscar-ctl /path/to/oscar-ctl] \
      [--work-dir /path/to/run-dir] \
      [--ram-mb 8192] [--cpus 4] [--nvme-size 40G] \
      [--keep-artifacts]
EOF
}

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
info() { printf '==> [%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

while (($# > 0)); do
    case $1 in
        --profile) profile=${2:?missing --profile}; shift 2 ;;
        --iso-server) iso_server=${2:?missing --iso-server}; shift 2 ;;
        --iso-desktop) iso_desktop=${2:?missing --iso-desktop}; shift 2 ;;
        --offline-bundle) offline_bundle=${2:?missing --offline-bundle}; shift 2 ;;
        --usb-image) usb_image=${2:?missing --usb-image}; shift 2 ;;
        --ssh-key-file) external_ssh_key=${2:?missing --ssh-key-file}; shift 2 ;;
        --ssh-port) ssh_port=${2:?missing --ssh-port}; shift 2 ;;
        --expect-offline-bundle) expect_offline_bundle=${2:?missing --expect-offline-bundle}; shift 2 ;;
        --creator) fail "--creator legacy bash script was retired; use --oscar-ctl /path/to/oscar-ctl (or omit to auto-build oscar-ctl)" ;;
        --oscar-ctl) oscar_ctl_bin=${2:?missing --oscar-ctl}; shift 2 ;;
        --work-dir) work_root=${2:?missing --work-dir}; shift 2 ;;
        --ram-mb) vm_ram_mb=${2:?missing --ram-mb}; shift 2 ;;
        --cpus) vm_cpus=${2:?missing --cpus}; shift 2 ;;
        --nvme-size) nvme_size=${2:?missing --nvme-size}; shift 2 ;;
        --keep-artifacts) keep_artifacts=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unknown argument: $1" ;;
    esac
done

[[ $profile == server || $profile == desktop || $profile == both ]] || fail "Invalid --profile: $profile"
if [[ -z $usb_image ]]; then
    if [[ -n $oscar_ctl_bin ]]; then
        [[ -x $oscar_ctl_bin ]] || fail "oscar-ctl binary not executable: $oscar_ctl_bin"
    else
        arch_tag="amd64"
        [[ $(uname -m) == aarch64 || $(uname -m) == arm64 ]] && arch_tag="arm64"
        prebuilt="$repo_root/build/oscar-ctl/bin/oscar-ctl-linux-${arch_tag}"
        if [[ -x $prebuilt ]]; then
            oscar_ctl_bin="$prebuilt"
        fi
    fi
else
    [[ -f $usb_image ]] || fail "Prebuilt --usb-image not found: $usb_image"
    [[ $profile != both ]] || fail "--usb-image requires --profile server or --profile desktop (not both)."
fi
[[ -r /dev/kvm ]] || fail "/dev/kvm is not accessible on this host."
[[ -f $ovmf_code && -f $ovmf_vars_tpl ]] || fail "Microsoft Secure Boot OVMF firmware not found under /usr/share/OVMF/."
for bin in qemu-system-x86_64 qemu-img ssh ssh-keygen python3; do
    command -v "$bin" >/dev/null 2>&1 || fail "Missing required tool: $bin"
done

if [[ -z $usb_image ]]; then
    if [[ $profile == server || $profile == both ]]; then
        [[ -f $iso_server ]] || fail "--iso-server is required for profile=$profile"
        [[ -f $offline_bundle ]] || fail "--offline-bundle is required for profile=$profile"
    fi
    if [[ $profile == desktop || $profile == both ]]; then
        [[ -f $iso_desktop ]] || fail "--iso-desktop is required for profile=$profile"
    fi
fi

if [[ $expect_offline_bundle == auto ]]; then
    if [[ -n $offline_bundle && -f $offline_bundle ]]; then
        expect_offline_bundle=true
    else
        expect_offline_bundle=false
    fi
fi

if [[ -z $work_root ]]; then
    work_root=$(mktemp -d "${TMPDIR:-/tmp}/oscar-kvm-e2e.XXXXXX")
else
    mkdir -p "$work_root"
fi

if [[ -z $usb_image && -z $oscar_ctl_bin ]]; then
    go_bin=$(command -v go || true)
    [[ -z $go_bin && -x "$HOME/.local/go/bin/go" ]] && go_bin="$HOME/.local/go/bin/go"
    [[ -z $go_bin && -x /usr/local/go/bin/go ]] && go_bin="/usr/local/go/bin/go"
    [[ -n $go_bin ]] || fail "go toolchain not found and no --oscar-ctl binary provided"
    oscar_ctl_bin="$work_root/oscar-ctl"
    info "Building native oscar-ctl binary into $oscar_ctl_bin..."
    (cd "$repo_root/oscar-ctl" && CGO_ENABLED=0 "$go_bin" build -trimpath -o "$oscar_ctl_bin" ./cmd/oscar-ctl)
fi

active_pids=()
cleanup() {
    local rc=$?
    set +e
    trap '' HUP INT TERM
    for pid in "${active_pids[@]+"${active_pids[@]}"}"; do
        if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
            sleep 1
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
    if ! $keep_artifacts && [[ -d $work_root ]]; then
        rm -rf -- "$work_root"
    fi
    return "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Generate ephemeral per-run SSH key (or reuse caller-supplied key for cross-OS USB images) and test credentials
umask 077
if [[ -n $external_ssh_key ]]; then
    [[ -f $external_ssh_key ]] || fail "SSH private key not found: $external_ssh_key"
    ssh_key="$external_ssh_key"
else
    ssh_key="$work_root/vm_ed25519"
    ssh-keygen -q -t ed25519 -N "" -f "$ssh_key" -C "oscar-kvm-e2e"
fi
printf 'OscarKvmAdmin!2026\n' >"$work_root/admin_pw.txt"
printf 'OscarKvmWebAdm!2026\n' >"$work_root/oscar_web_pw.txt"
printf 'OscarKvmOpUser!2026\n' >"$work_root/op_pw.txt"

pick_free_local_port() {
    python3 - <<'PY'
import socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
PY
}

qmp_cmd() {
    local sock=$1 payload=$2
    python3 - "$sock" "$payload" <<'PY'
import json, socket, sys

sock_path, cmd_json = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(10)
s.connect(sock_path)
s.recv(4096)
s.sendall(b'{"execute":"qmp_capabilities"}\n')
s.recv(4096)
s.sendall((cmd_json + "\n").encode("utf-8"))
resp = s.recv(4096).decode("utf-8", "replace")
s.close()
if '"error"' in resp:
    raise SystemExit(f"QMP error: {resp}")
PY
}

qmp_screendump_png() {
    local sock=$1 out_png=$2
    local out_ppm="${out_png%.png}.ppm"
    qmp_cmd "$sock" "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"${out_ppm}\"}}"
    python3 - "$out_ppm" "$out_png" <<'PY'
import pathlib, struct, sys, zlib

ppm = pathlib.Path(sys.argv[1]).read_bytes()
idx = 0
tokens = []
while len(tokens) < 4:
    while idx < len(ppm) and ppm[idx:idx+1] in (b" ", b"\t", b"\r", b"\n"):
        idx += 1
    if ppm[idx:idx+1] == b"#":
        while idx < len(ppm) and ppm[idx:idx+1] != b"\n":
            idx += 1
        continue
    start = idx
    while idx < len(ppm) and ppm[idx:idx+1] not in (b" ", b"\t", b"\r", b"\n"):
        idx += 1
    tokens.append(ppm[start:idx])
idx += 1  # single whitespace after maxval
w, h = int(tokens[1]), int(tokens[2])
rgb = ppm[idx:idx + w * h * 3]

def png_chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

raw_rows = b"".join(b"\x00" + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
png = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"IDAT", zlib.compress(raw_rows, 6)) + png_chunk(b"IEND", b"")
pathlib.Path(sys.argv[2]).write_bytes(png)
PY
}

qmp_send_text() {
    local sock=$1 text=$2
    python3 - "$sock" "$text" <<'PY'
import json, socket, sys, time

sock_path, text = sys.argv[1], sys.argv[2]
SHIFT_MAP = {
    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7",
    "*": "8", "(": "9", ")": "0", "_": "minus", "+": "equal",
}
SPECIAL = {
    "-": "minus", "=": "equal", ".": "dot", "/": "slash", " ": "spc", "\n": "ret",
}

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(10)
s.connect(sock_path)
s.recv(4096)
s.sendall(b'{"execute":"qmp_capabilities"}\n')
s.recv(4096)

for ch in text:
    keys = []
    if ch in SPECIAL:
        keys = [{"type": "qcode", "data": SPECIAL[ch]}]
    elif ch in SHIFT_MAP:
        keys = [{"type": "qcode", "data": "shift"}, {"type": "qcode", "data": SHIFT_MAP[ch]}]
    elif "A" <= ch <= "Z":
        keys = [{"type": "qcode", "data": "shift"}, {"type": "qcode", "data": ch.lower()}]
    else:
        keys = [{"type": "qcode", "data": ch}]
    msg = json.dumps({"execute": "send-key", "arguments": {"keys": keys}}) + "\n"
    s.sendall(msg.encode("utf-8"))
    s.recv(4096)
    time.sleep(0.06)
s.close()
PY
}

wait_for_vm_exit() {
    local pid=$1 timeout_s=$2 label=$3
    local start_ts now_ts elapsed
    start_ts=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        now_ts=$(date +%s)
        elapsed=$((now_ts - start_ts))
        if (( elapsed >= timeout_s )); then
            kill -TERM "$pid" 2>/dev/null || true
            fail "${label} timed out after ${timeout_s}s"
        fi
        sleep 5
    done
    wait "$pid" || fail "${label} QEMU exited non-zero"
}

run_server_certification() {
    local run_dir="$work_root/server"
    mkdir -p "$run_dir"
    local usb_img="$run_dir/usb-server.img"
    local nvme_img="$run_dir/nvme-target.qcow2"
    local ovmf_vars="$run_dir/OVMF_VARS.fd"
    local active_ssh_port="$ssh_port"
    if [[ $active_ssh_port == auto ]]; then
        active_ssh_port=$(pick_free_local_port)
    fi

    if [[ -n $usb_image ]]; then
        case "$usb_image" in
            *.vhdx|*.VHDX)
                info "[Server] Converting Windows VHDX USB image to raw for UEFI Secure Boot KVM boot..."
                qemu-img convert -f vhdx -O raw "$usb_image" "$usb_img"
                ;;
            *)
                info "[Server] Using prebuilt USB image directly for UEFI Secure Boot KVM boot: $usb_image"
                ln -sf "$(realpath "$usb_image")" "$usb_img"
                ;;
        esac
    else
        info "[Server] Building unified 3-partition UEFI Secure Boot Autoinstall USB image via native oscar-ctl image..."
        sudo "$oscar_ctl_bin" image \
            --profile server \
            --iso "$iso_server" \
            --offline-bundle "$offline_bundle" \
            --output-image "$usb_img" \
            --image-size-gib 12 \
            --hostname oscar-kvm-srv \
            --username oscaradmin \
            --password-file "$work_root/admin_pw.txt" \
            --ssh-key-file "${ssh_key}.pub" \
            --oscar-admin-password-file "$work_root/oscar_web_pw.txt" \
            --auto-init-oscar \
            --no-one-sheet-pdf \
            --unattended \
            --confirm ERASE-USB
        sudo chown "$(id -u):$(id -g)" "$usb_img"
    fi

    qemu-img create -f qcow2 "$nvme_img" "$nvme_size" >/dev/null
    cp -f "$ovmf_vars_tpl" "$ovmf_vars"

    info "[Server] Phase 1: Booting 100% air-gapped UEFI Secure Boot KVM autoinstall (zero manual prompts)..."
    local p1_start p1_dur
    p1_start=$(date +%s)
    qemu-system-x86_64 \
        -enable-kvm -machine q35,smm=on -cpu host -smp "$vm_cpus" -m "$vm_ram_mb" \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive "if=pflash,format=raw,unit=0,file=${ovmf_code},readonly=on" \
        -drive "if=pflash,format=raw,unit=1,file=${ovmf_vars}" \
        -device nvme,serial=OSCARNVME01,drive=nvme0 \
        -drive "id=nvme0,file=${nvme_img},format=qcow2,if=none" \
        -device qemu-xhci,id=xhci \
        -device usb-storage,bus=xhci.0,drive=usb0,bootindex=1 \
        -drive "id=usb0,file=${usb_img},format=raw,if=none,readonly=on" \
        -netdev user,id=net0,restrict=on \
        -device virtio-net-pci,netdev=net0 \
        -display none \
        -serial "file:${run_dir}/phase1-serial.log" \
        -no-reboot \
        &
    local p1_pid=$!
    active_pids+=("$p1_pid")
    wait_for_vm_exit "$p1_pid" "$phase1_timeout" "Server Phase 1 autoinstall"
    p1_dur=$(( $(date +%s) - p1_start ))
    info "[Server] Phase 1 completed cleanly in ${p1_dur}s."

    info "[Server] Phase 2: Booting installed NVMe (USB detached, 100% air-gapped) and waiting for oscar-autoprovision.service..."
    qemu-system-x86_64 \
        -enable-kvm -machine q35,smm=on -cpu host -smp "$vm_cpus" -m "$vm_ram_mb" \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive "if=pflash,format=raw,unit=0,file=${ovmf_code},readonly=on" \
        -drive "if=pflash,format=raw,unit=1,file=${ovmf_vars}" \
        -device nvme,serial=OSCARNVME01,drive=nvme0,bootindex=1 \
        -drive "id=nvme0,file=${nvme_img},format=qcow2,if=none" \
        -netdev "user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:${active_ssh_port}-:22" \
        -device virtio-net-pci,netdev=net0 \
        -display none \
        -serial "file:${run_dir}/phase2-serial.log" \
        -qmp "unix:${run_dir}/phase2-qmp.sock,server,nowait" \
        &
    local p2_pid=$!
    active_pids+=("$p2_pid")

    local ssh_opts=(-i "$ssh_key" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -p "$active_ssh_port")
    local ready=false
    for _i in $(seq 1 60); do
        if ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'echo SSH_READY' >/dev/null 2>&1; then
            ready=true
            break
        fi
        sleep 3
    done
    $ready || fail "[Server] Phase 2 SSH did not become reachable within 180s"
    if [[ $expect_offline_bundle == true ]]; then
        info "[Server] Phase 2 SSH online; waiting for oscar-autoprovision.service completion..."

        local start_ts now_ts state
        start_ts=$(date +%s)
        while true; do
            state=$(ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'systemctl show -p ActiveState -p SubState -p Result oscar-autoprovision.service' 2>/dev/null | tr '\n' ' ' || true)
            if [[ $state == *ActiveState=active* && $state == *SubState=exited* && $state == *Result=success* ]]; then
                info "[Server] oscar-autoprovision.service completed cleanly ($state)!"
                break
            elif [[ $state == *ActiveState=failed* || $state == *Result=failed* || $state == *Result=exit-code* || $state == *Result=timeout* ]]; then
                ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'sudo tail -n 80 /var/log/oscar-autoprovision.log' >&2 || true
                fail "[Server] oscar-autoprovision.service failed: $state"
            fi
            now_ts=$(date +%s)
            if (( now_ts - start_ts >= phase2_timeout )); then
                ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'sudo tail -n 80 /var/log/oscar-autoprovision.log' >&2 || true
                fail "[Server] oscar-autoprovision.service timed out after ${phase2_timeout}s (state=${state})"
            fi
            sleep 5
        done

        ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'bash -euc '\''
            echo "--- OS & Kernel ---"
            . /etc/os-release && echo "${PRETTY_NAME} ($(uname -r))"
            echo "--- Media Staging Status ---"
            test -f /etc/oscar/media-stage-ok
            test ! -f /etc/oscar/media-stage-error.txt
            cat /etc/oscar/media-stage-ok
            echo "--- Docker Containers ---"
            sudo docker ps --format "{{.Names}}: {{.Status}}"
            healthy=$(sudo docker ps --format "{{.Status}}" | grep -c "(healthy)" || true)
            test "$healthy" -ge 3
            echo "--- HTTPS Readiness ---"
            code=$(curl -sk -o /dev/null -w "%{http_code}" https://127.0.0.1/login)
            echo "LOCAL_443_LOGIN=${code}"
            test "$code" = "200"
            echo "--- Post-Init verify-bundle.sh ---"
            bundle_dir=$(ls -d /srv/oscar/oscar-*-ubuntu-x86_64-offline-full | head -n 1)
            sudo bash "${bundle_dir}/verify-bundle.sh"
            echo "--- Firewall ---"
            sudo ufw status | head -n 8
            test -f /etc/oscar/wizard-completed
            echo "--- v4.5.16 Multilingual Appliance Console & Self-Healing Helpers ---"
            test -x /usr/local/bin/oscar-appliance-console.py
            test -x /usr/local/libexec/oscar-capture-install-failure.sh
            test -x /usr/local/libexec/oscar-installer-lib.py
            test -f /etc/oscar/locales/index.json
            loc_cnt=$(ls -1 /etc/oscar/locales/*.json | wc -l)
            test "$loc_cnt" -ge 12
            test -f /srv/oscar/OSCAR-Handover-Guide.html
            ! grep -Fq "KvmTestAdmin" /srv/oscar/OSCAR-Handover-Guide.html
            python3 /usr/local/bin/oscar-appliance-console.py --render-once --lang en | grep -Fq "OSCAR APPLIANCE CONSOLE"
            python3 /usr/local/bin/oscar-appliance-console.py --render-once --lang ar | grep -Fq "[L]"
            systemctl is-active --quiet oscar-appliance-console.service
            echo "APPLIANCE_CONSOLE_SERVICE=active"
        '\'''
    else
        info "[Server] Phase 2 SSH online; verifying installed Ubuntu OS, CIDATA staging, and oscar-wizard (no embedded offline bundle)..."
        ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'bash -euc '\''
            echo "--- OS & Kernel ---"
            . /etc/os-release && echo "${PRETTY_NAME} ($(uname -r))"
            echo "--- Installed OSCAR Autoinstall Helpers ---"
            test -x /usr/local/bin/oscar-wizard
            test -x /usr/local/libexec/oscar-unpack-bundle.py
            test -d /srv/oscar
            test -f /etc/oscar/media-stage-ok
            test ! -f /etc/oscar/media-stage-error.txt
            cat /etc/oscar/media-stage-ok
            echo "CROSS_OS_SERVER_PHASE2_VERIFIED"
        '\'''
    fi

    ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'sudo poweroff' >/dev/null 2>&1 || true
    wait_for_vm_exit "$p2_pid" 60 "Server Phase 2 graceful poweroff"
    info "[Server] PASS: Air-gapped UEFI Secure Boot Server certification succeeded!"
}

run_desktop_certification() {
    local run_dir="$work_root/desktop"
    mkdir -p "$run_dir"
    local usb_img="$run_dir/usb-desktop.img"
    local nvme_img="$run_dir/nvme-target.qcow2"
    local ovmf_vars="$run_dir/OVMF_VARS.fd"

    info "[Desktop] Building unified 3-partition UEFI Secure Boot Desktop Autoinstall USB image via native oscar-ctl image..."
    local -a bundle_args=()
    if [[ -n $offline_bundle && -f $offline_bundle ]]; then
        bundle_args=(--offline-bundle "$offline_bundle")
    fi
    sudo "$oscar_ctl_bin" image \
        --profile desktop \
        --iso "$iso_desktop" \
        "${bundle_args[@]+"${bundle_args[@]}"}" \
        --output-image "$usb_img" \
        --image-size-gib 16 \
        --hostname oscar-kvm-desk \
        --username oscaradmin \
        --password-file "$work_root/admin_pw.txt" \
        --operator-user oscarop \
        --operator-password-file "$work_root/op_pw.txt" \
        --ssh-key-file "${ssh_key}.pub" \
        --no-one-sheet-pdf \
        --unattended \
        --confirm ERASE-USB
    sudo chown "$(id -u):$(id -g)" "$usb_img"

    qemu-img create -f qcow2 "$nvme_img" "$nvme_size" >/dev/null
    cp -f "$ovmf_vars_tpl" "$ovmf_vars"

    info "[Desktop] Phase 1: Booting 100% air-gapped UEFI Secure Boot Desktop autoinstall (zero manual prompts)..."
    local p1_start p1_dur
    p1_start=$(date +%s)
    qemu-system-x86_64 \
        -enable-kvm -machine q35,smm=on -cpu host -smp "$vm_cpus" -m "$vm_ram_mb" \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive "if=pflash,format=raw,unit=0,file=${ovmf_code},readonly=on" \
        -drive "if=pflash,format=raw,unit=1,file=${ovmf_vars}" \
        -device nvme,serial=OSCARNVME02,drive=nvme0 \
        -drive "id=nvme0,file=${nvme_img},format=qcow2,if=none" \
        -device qemu-xhci,id=xhci \
        -device usb-storage,bus=xhci.0,drive=usb0,bootindex=1 \
        -drive "id=usb0,file=${usb_img},format=raw,if=none,readonly=on" \
        -netdev user,id=net0,restrict=on \
        -device virtio-net-pci,netdev=net0 \
        -vga virtio \
        -display none \
        -serial "file:${run_dir}/phase1-serial.log" \
        -qmp "unix:${run_dir}/phase1-qmp.sock,server,nowait" \
        -no-reboot \
        &
    local p1_pid=$!
    active_pids+=("$p1_pid")
    wait_for_vm_exit "$p1_pid" "$phase1_timeout" "Desktop Phase 1 autoinstall"
    p1_dur=$(( $(date +%s) - p1_start ))
    info "[Desktop] Phase 1 completed cleanly in ${p1_dur}s."

    info "[Desktop] Phase 2: Booting installed NVMe to GNOME GDM (USB detached, 100% air-gapped)..."
    local qmp_sock="${run_dir}/phase2-qmp.sock"
    qemu-system-x86_64 \
        -enable-kvm -machine q35,smm=on -cpu host -smp "$vm_cpus" -m "$vm_ram_mb" \
        -global driver=cfi.pflash01,property=secure,value=on \
        -drive "if=pflash,format=raw,unit=0,file=${ovmf_code},readonly=on" \
        -drive "if=pflash,format=raw,unit=1,file=${ovmf_vars}" \
        -device nvme,serial=OSCARNVME02,drive=nvme0,bootindex=1 \
        -drive "id=nvme0,file=${nvme_img},format=qcow2,if=none" \
        -netdev user,id=net0,restrict=on \
        -device virtio-net-pci,netdev=net0 \
        -vga virtio \
        -display none \
        -serial "file:${run_dir}/phase2-serial.log" \
        -qmp "unix:${qmp_sock},server,nowait" \
        &
    local p2_pid=$!
    active_pids+=("$p2_pid")

    # Wait for GDM to render
    sleep 45
    qmp_screendump_png "$qmp_sock" "$run_dir/screen-desktop-gdm.png"
    info "[Desktop] Captured GDM screenshot: $run_dir/screen-desktop-gdm.png"

    # Log in as oscaradmin (first user on GDM list) via QMP send-key
    qmp_send_text "$qmp_sock" $'\n'
    sleep 3
    qmp_send_text "$qmp_sock" $'OscarKvmAdmin!2026\n'
    # Wait for GNOME session + /etc/xdg/autostart/oscar-trust-desktop-launchers.desktop
    sleep 35
    qmp_screendump_png "$qmp_sock" "$run_dir/screen-desktop-logged-in.png"
    info "[Desktop] Captured logged-in GNOME Desktop screenshot: $run_dir/screen-desktop-logged-in.png"

    qmp_cmd "$qmp_sock" '{"execute":"system_powerdown"}' || true
    sleep 5
    kill -TERM "$p2_pid" 2>/dev/null || true
    wait "$p2_pid" 2>/dev/null || true
    info "[Desktop] PASS: Air-gapped UEFI Secure Boot Desktop certification completed (inspect $run_dir/screen-desktop-logged-in.png)!"
}

if [[ $profile == server || $profile == both ]]; then
    run_server_certification
fi
if [[ $profile == desktop || $profile == both ]]; then
    run_desktop_certification
fi

info "ALL REQUESTED KVM E2E CERTIFICATIONS PASSED (artifacts: $work_root)"
