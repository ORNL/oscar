#!/usr/bin/env bash
# Isolated macOS Apple Silicon / Intel Day-0 Fresh Appliance Provisioning & Lifecycle E2E Test
# Provisions a completely isolated temporary Lima VM + dedicated raw ext4 disk
# (OSCAR_MACOS_VM_NAME=oscar-linux-day0, OSCAR_MACOS_DISK_NAME=oscar-data-day0,
# OSCAR_MACOS_SANDBOX_PORT=18444, --port 18443) so live oscar-linux deployments
# are NEVER touched, then runs oscar.sh init + health/TLS verification + clean destroy.
set -Eeuo pipefail

RELEASE_DIR=${1:?Usage: test-macos-day0-provision.sh <expanded-release-dir>}
[[ -f "$RELEASE_DIR/oscar.sh" && -f "$RELEASE_DIR/oscar-macos-vm.sh" ]] || {
    echo "ERROR: Invalid OSCAR release directory: $RELEASE_DIR" >&2
    exit 1
}

export OSCAR_MACOS_VM_NAME=${OSCAR_MACOS_VM_NAME:-oscar-linux-day0}
export OSCAR_MACOS_DISK_NAME=${OSCAR_MACOS_DISK_NAME:-oscar-data-day0}
export OSCAR_MACOS_STATE_DIR=${OSCAR_MACOS_STATE_DIR:-/tmp/oscar-mac-day0-state}
export OSCAR_MACOS_SANDBOX_PORT=${OSCAR_MACOS_SANDBOX_PORT:-18444}
OSCAR_MACOS_CPUS=${OSCAR_MACOS_CPUS:-4}
OSCAR_MACOS_MEMORY_GIB=${OSCAR_MACOS_MEMORY_GIB:-6}
OSCAR_MACOS_DISK_GIB=${OSCAR_MACOS_DISK_GIB:-40}
DAY0_PORT=${OSCAR_DAY0_HTTPS_PORT:-18443}
DAY0_ADMIN_PASSWORD=${OSCAR_DAY0_ADMIN_PASSWORD:-MacDay0Test!Pass2026}
WORK_COPY="/tmp/oscar-mac-day0-release.$$"

cleanup() {
    local rc=$?
    set +e
    echo "==> [macOS-Day0] Tearing down isolated VM '$OSCAR_MACOS_VM_NAME' and disk '$OSCAR_MACOS_DISK_NAME'..."
    if [[ -d "$WORK_COPY" ]]; then
        (cd "$WORK_COPY" && bash ./oscar-macos-vm.sh destroy --yes >/dev/null 2>&1 || true)
    fi
    limactl stop --force "$OSCAR_MACOS_VM_NAME" >/dev/null 2>&1 || true
    limactl delete --force "$OSCAR_MACOS_VM_NAME" >/dev/null 2>&1 || true
    limactl disk delete "$OSCAR_MACOS_DISK_NAME" >/dev/null 2>&1 || true
    rm -rf "$WORK_COPY" "$OSCAR_MACOS_STATE_DIR"
    return "$rc"
}
trap cleanup EXIT

# Safety check: never collide with default live oscar-linux VM or disk
[[ "$OSCAR_MACOS_VM_NAME" != "oscar-linux" && "$OSCAR_MACOS_DISK_NAME" != "oscar-data" ]] || {
    echo "ERROR: Refusing to run Day-0 destructive test against default oscar-linux/oscar-data!" >&2
    exit 1
}

rm -rf "$WORK_COPY" "$OSCAR_MACOS_STATE_DIR"
mkdir -p "$WORK_COPY"
cp -R "$RELEASE_DIR/." "$WORK_COPY/"
rm -rf "$WORK_COPY/.env" "$WORK_COPY/secrets" "$WORK_COPY/tls" "$WORK_COPY/host-health" "$WORK_COPY/host-ipc" "$WORK_COPY/ups"

# Clean any leftover failed Day-0 VM/disk from prior interrupted runs
limactl stop --force "$OSCAR_MACOS_VM_NAME" >/dev/null 2>&1 || true
limactl delete --force "$OSCAR_MACOS_VM_NAME" >/dev/null 2>&1 || true
limactl disk delete "$OSCAR_MACOS_DISK_NAME" >/dev/null 2>&1 || true

cd "$WORK_COPY"
echo "==> [macOS-Day0] Step 1: Provisioning isolated Lima VM ($OSCAR_MACOS_VM_NAME, ${OSCAR_MACOS_CPUS} vCPU, ${OSCAR_MACOS_MEMORY_GIB}GiB RAM, ext4 disk $OSCAR_MACOS_DISK_NAME ${OSCAR_MACOS_DISK_GIB}GiB, port $DAY0_PORT)..."
bash ./oscar-macos-vm.sh provision \
    --cpus "$OSCAR_MACOS_CPUS" \
    --memory "$OSCAR_MACOS_MEMORY_GIB" \
    --disk-size "$OSCAR_MACOS_DISK_GIB" \
    --port "$DAY0_PORT"

echo "==> [macOS-Day0] Step 2: Verifying isolated VM check (dedicated ext4 /srv/oscar + /var/lib/docker + /var/lib/containerd)..."
bash ./oscar-macos-vm.sh check

echo "==> [macOS-Day0] Step 3: Initializing fresh OSCAR appliance non-interactively inside Day-0 VM..."
OSCAR_SETUP_ADMIN_PASSWORD="$DAY0_ADMIN_PASSWORD" \
    bash ./oscar.sh init --non-interactive --hostname oscar-mac-day0.local --port "$DAY0_PORT" --timezone America/New_York --skip-hosts-entry

echo "==> [macOS-Day0] Step 3b: Verifying automated weekly online fstrim timer inside Day-0 VM..."
limactl shell "$OSCAR_MACOS_VM_NAME" -- sudo systemctl is-active oscar-macos-maintenance.timer

echo "==> [macOS-Day0] Step 4: Verifying HTTPS login & 2-tier Local Root CA certificate..."
for _i in $(seq 1 30); do
    code=$(curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1:${DAY0_PORT}/login" 2>/dev/null || echo 000)
    if [[ "$code" == "200" ]]; then
        break
    fi
    sleep 2
done
[[ "$code" == "200" ]] || { echo "ERROR: Day-0 HTTPS /login returned $code" >&2; exit 1; }
bash ./oscar.sh status | head -n 25
limactl shell "$OSCAR_MACOS_VM_NAME" -- sudo sh -eu -c '
    dir=$(ls -d /srv/oscar/deployments/* /srv/oscar/oscar-* 2>/dev/null | head -n 1 || true)
    [ -n "$dir" ] && [ -f "$dir/tls/local-ca.crt" ] && [ -f "$dir/tls/server.crt" ]
    openssl verify -CAfile "$dir/tls/local-ca.crt" "$dir/tls/server.crt"
    openssl x509 -in "$dir/tls/server.crt" -noout -ext basicConstraints | grep -Fq "CA:FALSE"
'
echo "MACOS_DAY0_PROVISION_INIT_DESTROY_PASS"
