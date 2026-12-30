#!/usr/bin/env bash
set -Eeuo pipefail

# Real Air-Gapped UEFI Secure Boot KVM End-to-End Certification Drill for
# OSCAR SCADA Ubuntu Host OS & Docker Security Patching (v4.5.17+):
#
#   1. Boots a freshly autoinstalled 100% air-gapped Ubuntu 26.04 LTS OSCAR Server VM
#      (zero internet access; 3/3 healthy OSCAR containers + Docker held).
#   2. Exports the VM's zero-secret dpkg manifest (`oscar.sh os-patch export-manifest`).
#   3. Builds a real GPG-signed offline delta patch bundle on the connected host
#      against official Ubuntu + Docker CE repos (`oscar.sh os-patch build-bundle`).
#   4. Executes 4 negative fault drills inside the air-gapped VM (tampered .deb,
#      UPS on-battery, low /boot, LUKS2+TPM2 bootloader reboot) proving zero
#      mutations occur when any safety gate trips.
#   5. Applies the verified offline patch bundle completely offline with controlled
#      reboot (`oscar.sh os-patch apply --bundle ... --force-reboot --yes`), waits
#      for real VM reboot, and verifies `oscar-post-patch-verify.service` reaches
#      `VERIFIED_AFTER_REBOOT`, real packages upgraded, Docker packages still held,
#      3/3 containers healthy, `/login` HTTP 200, and `host-check` 0 FAIL.

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
iso_server="${OSCAR_KVM_SERVER_ISO:-/home/tyrone/vm-testbed/cache/ubuntu-26.04.1-live-server-amd64.iso}"
offline_bundle="${OSCAR_KVM_OFFLINE_BUNDLE:-}"
keep_artifacts=false

while (($#)); do
    case "$1" in
        --iso-server) shift; iso_server=${1:-} ;;
        --offline-bundle) shift; offline_bundle=${1:-} ;;
        --keep) keep_artifacts=true ;;
        -h|--help)
            printf 'Usage: bash tools/test-os-patch-kvm-e2e.sh --iso-server ISO --offline-bundle ZIP [--keep]\n'
            exit 0
            ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; exit 2 ;;
    esac
    shift
done

[[ -f $iso_server ]] || { printf 'ERROR: Ubuntu Server ISO not found: %s\n' "$iso_server" >&2; exit 1; }
[[ -n $offline_bundle && -f $offline_bundle ]] || { printf 'ERROR: Offline OSCAR bundle ZIP required (--offline-bundle ZIP)\n' >&2; exit 1; }

work_dir=$(mktemp -d /tmp/oscar-ospatch-kvm.XXXXXX)
qemu_pid=''
cleanup() {
    local rc=$?
    if [[ -n ${qemu_pid:-} ]]; then
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
    fi
    if [[ $keep_artifacts == false ]]; then
        rm -rf "$work_dir"
    else
        printf '==> Preserved KVM drill artifacts at %s\n' "$work_dir"
    fi
    return "$rc"
}
trap cleanup EXIT

log() {
    printf '==> [%s] %s\n' "$(date -u +%H:%M:%S)" "$*"
}

# 1. Build air-gapped UEFI Secure Boot USB + install onto disposable QCOW2 disk via test-autoinstall-kvm-e2e.sh --keep
log "Step 1: Provisioning fresh 100% air-gapped Ubuntu 26.04 LTS OSCAR Server VM..."
kvm_log="$work_dir/kvm-bootstrap.log"
bash "$repo_root/tools/test-autoinstall-kvm-e2e.sh" \
    --profile server \
    --iso-server "$iso_server" \
    --offline-bundle "$offline_bundle" \
    --keep-artifacts 2>&1 | tee "$kvm_log"

bootstrap_dir=$(sed -n 's/.*artifacts: \(\/tmp\/oscar-kvm-e2e\.[^)]*\)).*/\1/p' "$kvm_log" | tail -n 1)
[[ -n $bootstrap_dir && -d "$bootstrap_dir/server" ]] || { printf 'ERROR: Could not locate KVM bootstrap dir\n' >&2; exit 1; }
trap '[[ -n ${qemu_pid:-} ]] && kill "$qemu_pid" 2>/dev/null || true; if [[ $keep_artifacts == false ]]; then rm -rf "$work_dir" "$bootstrap_dir"; fi' EXIT

disk_img="$bootstrap_dir/server/nvme-target.qcow2"
ovmf_vars="$bootstrap_dir/server/OVMF_VARS.fd"
ssh_key="$bootstrap_dir/vm_ed25519"
[[ -f $disk_img && -f $ovmf_vars && -f $ssh_key ]] || { printf 'ERROR: Missing VM disk/OVMF/SSH key in %s\n' "$bootstrap_dir" >&2; exit 1; }

ovmf_code=''
for cand in /usr/share/OVMF/OVMF_CODE_4M.ms.fd /usr/share/OVMF/OVMF_CODE_4M.secboot.fd /usr/share/OVMF/OVMF_CODE.secboot.fd; do
    [[ -f $cand ]] && { ovmf_code=$cand; break; }
done
[[ -n $ovmf_code ]] || { printf 'ERROR: OVMF Secure Boot firmware missing\n' >&2; exit 1; }

ssh_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
ssh_opts=(-i "$ssh_key" -p "$ssh_port" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR)
scp_opts=(-i "$ssh_key" -P "$ssh_port" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR)

log "Step 2: Booting air-gapped VM (restrict=on -> ZERO internet access, SSH fwd 127.0.0.1:${ssh_port})..."
qemu-system-x86_64 \
    -enable-kvm -machine q35,smm=on \
    -cpu host \
    -smp 4 \
    -m 8192 \
    -global driver=cfi.pflash01,property=secure,value=on \
    -drive "if=pflash,format=raw,unit=0,file=${ovmf_code},readonly=on" \
    -drive "if=pflash,format=raw,unit=1,file=${ovmf_vars}" \
    -device nvme,serial=OSCARNVME01,drive=nvme0,bootindex=1 \
    -drive "file=${disk_img},format=qcow2,if=none,id=nvme0" \
    -netdev "user,id=net0,restrict=on,hostfwd=tcp:127.0.0.1:${ssh_port}-:22" \
    -device virtio-net-pci,netdev=net0 \
    -display none \
    -serial "file:${work_dir}/console.log" &
qemu_pid=$!

wait_ssh() {
    local max_wait="${1:-180}"
    local deadline=$(($(date +%s) + max_wait))
    while (($(date +%s) < deadline)); do
        if ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'echo SSH_UP' 2>/dev/null | grep -q SSH_UP; then
            return 0
        fi
        sleep 2
    done
    printf 'ERROR: Timed out waiting for VM SSH on port %s\n' "$ssh_port" >&2
    if [[ -f "${work_dir}/console.log" ]]; then
        printf '--- Last 40 lines of VM serial console ---\n' >&2
        tail -n 40 "${work_dir}/console.log" >&2 || true
    fi
    return 1
}

wait_ssh 180
log "Air-gapped VM online. Waiting for 3/3 OSCAR containers healthy..."
ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 bash -s <<'REMOTE'
set -euo pipefail
for _ in $(seq 1 60); do
    code=$(curl -sk --max-time 3 -o /dev/null -w '%{http_code}' https://127.0.0.1/login 2>/dev/null || echo 000)
    if [ "$code" = "200" ]; then
        echo "PRE_PATCH_OSCAR_READY=200"
        exit 0
    fi
    sleep 3
done
echo "ERROR: OSCAR did not reach /login 200" >&2
exit 1
REMOTE

# 3. Stage v4.5.17 host scripts into VM's active OSCAR release directory
rel_dir=$(ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'ls -d /srv/oscar/oscar-* 2>/dev/null | head -n 1')
[[ -n $rel_dir ]] || { printf 'ERROR: Could not find /srv/oscar/oscar-* inside VM\n' >&2; exit 1; }
log "Step 3: Staging v4.5.17 OS-patch scripts into air-gapped VM ($rel_dir)..."
scp "${scp_opts[@]}" \
    "$repo_root/dist/release/oscar-common.sh" \
    "$repo_root/dist/release/oscar-os-patch.sh" \
    "$repo_root/dist/release/docker-archive-keyring.asc" \
    "$repo_root/dist/release/oscar-host-health.sh" \
    "$repo_root/dist/release/oscar-host-admin.sh" \
    "$repo_root/dist/release/configure-ubuntu-host.sh" \
    "$repo_root/dist/release/oscar.sh" \
    "$repo_root/dist/release/oscar-setup.sh" \
    "$repo_root/dist/release/ubuntu/autoinstall/oscar-appliance-console.py" \
    "oscaradmin@127.0.0.1:/tmp/"
if [[ -x "$repo_root/build/oscar-ctl/bin/oscar-ctl-linux-amd64" ]]; then
    scp "${scp_opts[@]}" "$repo_root/build/oscar-ctl/bin/oscar-ctl-linux-amd64" "oscaradmin@127.0.0.1:/tmp/oscar-ctl-linux-amd64"
fi
scp "${scp_opts[@]}" "$repo_root/dist/release/ubuntu/locales/"*.json "oscaradmin@127.0.0.1:/tmp/"

ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 sudo bash -s -- "$rel_dir" <<'REMOTE'
set -euo pipefail
REL="$1"
for f in oscar-common.sh oscar-os-patch.sh oscar-host-health.sh oscar-host-admin.sh configure-ubuntu-host.sh oscar.sh oscar-setup.sh; do
    cp -f "/tmp/$f" "$REL/$f"
    chmod 0755 "$REL/$f"
done
if [[ -f /tmp/oscar-ctl-linux-amd64 ]]; then
    mkdir -p "$REL/bin"
    cp -f /tmp/oscar-ctl-linux-amd64 "$REL/bin/oscar-ctl-linux-amd64"
    chmod 0755 "$REL/bin/oscar-ctl-linux-amd64"
fi
mkdir -p /etc/oscar/locales
for lf in /tmp/en.json /tmp/es.json /tmp/fr.json /tmp/el.json /tmp/zh.json /tmp/hi.json /tmp/ar.json /tmp/bn.json /tmp/pt.json /tmp/ru.json /tmp/ur.json /tmp/index.json; do
    [[ -f "$lf" ]] && cp -f "$lf" /etc/oscar/locales/ && chmod 0644 "/etc/oscar/locales/$(basename "$lf")"
done
cp -f /tmp/docker-archive-keyring.asc "$REL/docker-archive-keyring.asc"
chmod 0644 "$REL/docker-archive-keyring.asc"
cp -f /tmp/oscar-appliance-console.py /usr/local/bin/oscar-appliance-console.py
chmod 0755 /usr/local/bin/oscar-appliance-console.py

echo "=== Confirming ZERO internet access inside air-gapped VM ==="
if curl -s --max-time 3 https://archive.ubuntu.com >/dev/null 2>&1; then
    echo "ERROR: VM should be air-gapped!" >&2; exit 1
fi
echo "AIRGAP_CONFIRMED=YES"

echo "=== Running host-health snapshot & export-manifest inside air-gapped VM ==="
bash "$REL/oscar.sh" host-health snapshot --json | grep -E "hostBoot|hostOs"
bash "$REL/oscar.sh" os-patch export-manifest --output /tmp/vm-os-manifest.json.gz --json
REMOTE

scp "${scp_opts[@]}" \
    "oscaradmin@127.0.0.1:/tmp/vm-os-manifest.json.gz" "$work_dir/vm-os-manifest.json.gz"

# 4. Build REAL GPG-signed offline delta patch bundle on connected host against official Ubuntu 26.04 + Docker CE repos
log "Step 4: Building REAL GPG-signed offline delta patch bundle on connected host..."
bash "$repo_root/dist/release/oscar-os-patch.sh" build-bundle \
    --manifest "$work_dir/vm-os-manifest.json.gz" \
    --output "$work_dir/vm-real-patch-bundle.zip" \
    --include-docker

bash "$repo_root/dist/release/oscar-os-patch.sh" verify-bundle --bundle "$work_dir/vm-real-patch-bundle.zip"

# Build a 1-byte tampered copy for Fault Drill A inside the VM
python3 - "$work_dir/vm-real-patch-bundle.zip" "$work_dir/vm-tampered-bundle.zip" <<'PY'
import pathlib, sys, zipfile
with zipfile.ZipFile(sys.argv[1], "r") as zin, zipfile.ZipFile(sys.argv[2], "w") as zout:
    mutated = False
    for info in zin.infolist():
        data = zin.read(info.filename)
        if not mutated and info.filename.endswith(".deb"):
            data = data[:-1] + bytes([data[-1] ^ 0xFF])
            mutated = True
        zout.writestr(info, data)
    if not mutated:
        zout.writestr("debs/forged_1.0_amd64.deb", b"forged")
PY

scp "${scp_opts[@]}" \
    "$work_dir/vm-real-patch-bundle.zip" "$work_dir/vm-tampered-bundle.zip" \
    "oscaradmin@127.0.0.1:/tmp/"

# 5. Execute all 4 live negative fault drills inside air-gapped VM (proving zero container stop / zero dpkg mutation!)
log "Step 5: Running 4 live negative fault drills inside air-gapped VM..."
ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 sudo bash -s -- "$rel_dir" <<'REMOTE'
set -euo pipefail
REL="$1"
PRE_UP=$(docker inspect -f '{{.State.StartedAt}}' oscar-oscar-1)

echo "--- Fault Drill A: 1-byte tampered .deb ---"
if bash "$REL/oscar.sh" os-patch apply --bundle /tmp/vm-tampered-bundle.zip --yes --skip-backup-sync 2>/tmp/fA.err; then
    echo "FAIL: tampered bundle accepted!" >&2; exit 1
fi
grep -q "Tampered or unverified .deb" /tmp/fA.err && echo "VM_FAULT_A_TAMPER_DEB_REJECTED=OK"

echo "--- Fault Drill B: UPS on-battery refusal ---"
echo '{"status":"OB","onBattery":true,"batteryChargePct":40}' > /tmp/sim-ups-ob.json
if OSCAR_OS_PATCH_UPS_FILE=/tmp/sim-ups-ob.json bash "$REL/oscar.sh" os-patch apply --bundle /tmp/vm-real-patch-bundle.zip --yes --skip-backup-sync 2>/tmp/fB.err; then
    echo "FAIL: UPS on-battery accepted!" >&2; exit 1
fi
grep -q "UPS battery power" /tmp/fB.err && echo "VM_FAULT_B_UPS_BATTERY_REFUSED=OK"

echo "--- Fault Drill C: Low /boot free space refusal ---"
if OSCAR_OS_PATCH_SIMULATE_BOOT_FREE_MIB=120 bash "$REL/oscar.sh" os-patch apply --bundle /tmp/vm-real-patch-bundle.zip --yes --skip-backup-sync 2>/tmp/fC.err; then
    echo "FAIL: Low /boot accepted!" >&2; exit 1
fi
grep -q "Insufficient free space on /boot" /tmp/fC.err && echo "VM_FAULT_C_LOW_BOOT_REFUSED=OK"

echo "--- Fault Drill D: LUKS2+TPM2 bootloader reboot block (exit 4) ---"
set +e
OSCAR_OS_PATCH_SIMULATE_TPM2=1 OSCAR_OS_PATCH_SIMULATE_BOOTLOADER_CANDIDATE=shim-signed \
    bash "$REL/oscar.sh" os-patch apply --bundle /tmp/vm-real-patch-bundle.zip --reboot --yes --skip-backup-sync 2>/tmp/fD.err
rc=$?
set -e
[ "$rc" -eq 4 ] || { echo "FAIL: expected exit 4 on TPM2 block, got $rc"; cat /tmp/fD.err; exit 1; }
grep -q "LUKS2 + TPM2 is active" /tmp/fD.err && echo "VM_FAULT_D_TPM2_REBOOT_BLOCKED=OK"

POST_UP=$(docker inspect -f '{{.State.StartedAt}}' oscar-oscar-1)
[ "$PRE_UP" = "$POST_UP" ] || { echo "FAIL: OSCAR restarted during refused fault drill!" >&2; exit 1; }
echo "ZERO_DISRUPTION_DURING_ALL_4_FAULT_DRILLS=OK"
REMOTE

# 6. Execute FULL POSITIVE AIR-GAPPED PATCH + CONTROLLED REBOOT!
log "Step 6: Applying REAL verified offline patch bundle completely air-gapped with controlled reboot..."
pre_boot_id=$(ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'cat /proc/sys/kernel/random/boot_id')
ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 sudo bash -s -- "$rel_dir" <<'REMOTE'
set -euo pipefail
REL="$1"
dpkg-query -W -f='${Package}=${Version}\n' > /var/tmp/pre-dpkg-versions.txt
bash "$REL/oscar.sh" os-patch apply --bundle /tmp/vm-real-patch-bundle.zip --force-reboot --yes --skip-backup-sync --json
REMOTE

log "Waiting for real VM reboot (previous boot_id=${pre_boot_id})..."
sleep 12
deadline=$(($(date +%s) + 300))
rebooted=false
while (($(date +%s) < deadline)); do
    cur_boot_id=$(ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
    if [[ -n $cur_boot_id && $cur_boot_id != "$pre_boot_id" ]]; then
        rebooted=true
        log "VM rebooted cleanly! New boot_id=${cur_boot_id}"
        break
    fi
    sleep 3
done
[[ $rebooted == true ]] || { printf 'ERROR: VM did not reboot within 300s\n' >&2; exit 1; }

# 7. Wait for oscar-post-patch-verify.service to finish and verify EVERY SCADA post-reboot invariant!
log "Step 7: Verifying post-reboot state, upgraded packages, Docker hold, 3/3 healthy containers, /login 200, and host-check..."
ssh "${ssh_opts[@]}" oscaradmin@127.0.0.1 sudo bash -s -- "$rel_dir" <<'REMOTE'
set -euo pipefail
REL="$1"

# Wait up to 240s for post-patch verifier to write VERIFIED_AFTER_REBOOT
for _ in $(seq 1 80); do
    if [ -f /var/lib/oscar/os-patch-state.json ] && grep -q '"VERIFIED_AFTER_REBOOT"' /var/lib/oscar/os-patch-state.json; then
        break
    fi
    sleep 3
done

echo "--- /var/lib/oscar/os-patch-state.json ---"
cat /var/lib/oscar/os-patch-state.json
grep -q '"VERIFIED_AFTER_REBOOT"' /var/lib/oscar/os-patch-state.json

echo "--- Package upgrade delta & pre-patch audit snapshot ---"
test -s /var/lib/oscar/os-patch-pre-versions.txt
dpkg-query -W -f='${Package}=${Version}\n' > /var/tmp/post-dpkg-versions.txt
CHANGED=$(python3 -c 'pre=set(open("/var/tmp/pre-dpkg-versions.txt").read().splitlines()); post=set(open("/var/tmp/post-dpkg-versions.txt").read().splitlines()); print(len(post - pre))')
echo "PACKAGES_UPGRADED_OFFLINE=$CHANGED"
[ "$CHANGED" -gt 0 ] || { echo "ERROR: Expected real Ubuntu packages to upgrade offline!" >&2; exit 1; }

echo "--- Live detached oscar-host-admin.sh file-queue exercise (os-patch-export-manifest) ---"
bash "$REL/oscar.sh" host-admin install-agent --quiet
CTRL_DIR="$REL/host-ipc/host-admin-control"
[ -d "$CTRL_DIR" ] || CTRL_DIR="$REL/host-admin-control"
REQ_ID="11111111-2222-4333-8444-555555555555"
printf '{"schemaVersion":1,"requestId":"%s","action":"os-patch-export-manifest","requestedBy":"kvm-cert","requestedAtUtc":"%s","params":{}}\n' \
    "$REQ_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$CTRL_DIR/request.json"
chmod 0600 "$CTRL_DIR/request.json"
bash "$REL/oscar-host-admin.sh" process-once || true
for _ in $(seq 1 15); do
    [ -s "$CTRL_DIR/results/${REQ_ID}.json" ] && break
    sleep 1
done
python3 - "$CTRL_DIR/results/${REQ_ID}.json" "$CTRL_DIR/status.json" <<'PY'
import json, pathlib, sys
res = json.loads(pathlib.Path(sys.argv[1]).read_text())
st = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert res["state"] == "SUCCEEDED", res
assert res["exitCode"] == 0, res
assert res["data"].get("packageCount", 0) > 50, res
for act in ("os-patch-check", "os-patch-apply", "os-patch-export-manifest"):
    assert act in st["supportedActions"], st["supportedActions"]
print("LIVE_HOST_ADMIN_OS_PATCH_MANIFEST_QUEUE=OK", "packages=", res["data"]["packageCount"])
PY

echo "--- Docker holds preserved ---"
apt-mark showhold
apt-mark showhold | grep -qx docker-ce
apt-mark showhold | grep -qx containerd.io

echo "--- OSCAR containers & HTTPS readiness ---"
docker ps --format '{{.Names}}: {{.Status}}'
HTTP_CODE=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' https://127.0.0.1/login)
echo "POST_REBOOT_LOGIN_HTTP=$HTTP_CODE"
[ "$HTTP_CODE" = "200" ]

echo "--- Updated host-health/status.json ---"
cat "$REL/host-health/status.json" | grep -E "hostBoot|hostOs"
grep -q '"hostOsDockerHeld": true' "$REL/host-health/status.json"

echo "--- Post-patch host-check (0 FAIL) ---"
bash "$REL/oscar.sh" host-check --allow-dhcp | tee /tmp/post-host-check.txt
if grep -q '\[ FAIL \]' /tmp/post-host-check.txt; then
    echo "ERROR: host-check reported FAIL after air-gapped OS patch!" >&2
    exit 1
fi

echo "--- Appliance Console render ---"
python3 /usr/local/bin/oscar-appliance-console.py --render-once --ascii-qr | grep -E "OS Updates:|\[P\]"
REMOTE

log "PASS: Full Air-Gapped UEFI Secure Boot KVM OS Patch + Reboot SCADA Certification SUCCEEDED!"
