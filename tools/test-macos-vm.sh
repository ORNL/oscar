#!/usr/bin/env bash
# Self-contained unit and contract tests for dist/release/oscar-macos-vm.sh
# and macOS Darwin routing in dist/release/oscar.sh.
set -Eeuo pipefail

repo_root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
vm_script="$repo_root/dist/release/oscar-macos-vm.sh"
oscar_sh="$repo_root/dist/release/oscar.sh"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-macos-vm-test.XXXXXX")
cleanup() { rm -rf -- "$scratch"; }
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_contains() {
    local needle=$1 haystack=$2 label=$3
    printf '%s\n' "$haystack" | grep -Fq -- "$needle" || fail "$label (missing '$needle')"
}

assert_file_contains() {
    local needle=$1 file=$2 label=$3
    grep -Fq -- "$needle" "$file" || fail "$label (missing '$needle' in $file)"
}

echo "=== 1. Syntax checks ==="
bash -n "$vm_script"
bash -n "$oscar_sh"

echo "=== 2. Prepare mock Lima environment ==="
mkdir -p "$scratch/bin" "$scratch/state" "$scratch/launchd" "$scratch/release"
cp "$vm_script" "$scratch/release/oscar-macos-vm.sh"
cp "$oscar_sh" "$scratch/release/oscar.sh"
cp "$repo_root/dist/release/.env.example" "$scratch/release/.env.example"
chmod +x "$scratch/release/oscar-macos-vm.sh" "$scratch/release/oscar.sh"

cat >"$scratch/bin/limactl" <<'EOMOCK'
#!/usr/bin/env bash
set -euo pipefail
log_file="${MOCK_LIMA_LOG:?}"
printf 'limactl %s\n' "$*" >>"$log_file"
case "${1:-}" in
    --version) printf 'limactl version 2.3.1\n' ;;
    list)
        if [ -f "${MOCK_LIMA_STATE_DIR}/vm-running" ]; then
            if [ "${3:-}" = "{{.Name}}" ]; then printf 'oscar-linux\n'; else printf 'oscar-linux|Running\n'; fi
        elif [ -f "${MOCK_LIMA_STATE_DIR}/vm-stopped" ]; then
            if [ "${3:-}" = "{{.Name}}" ]; then printf 'oscar-linux\n'; else printf 'oscar-linux|Stopped\n'; fi
        fi
        ;;
    disk)
        case "${2:-}" in
            ls)
                printf 'NAME\tSIZE\tFORMAT\tDIR\tIN-USE-BY\n'
                if [ -f "${MOCK_LIMA_STATE_DIR}/disk-present" ]; then
                    printf 'oscar-data\t120GiB\traw\t/tmp/oscar-data\toscar-linux\n'
                fi
                ;;
            create)
                touch "${MOCK_LIMA_STATE_DIR}/disk-present"
                ;;
            delete)
                rm -f "${MOCK_LIMA_STATE_DIR}/disk-present"
                ;;
        esac
        ;;
    start)
        touch "${MOCK_LIMA_STATE_DIR}/vm-running"
        rm -f "${MOCK_LIMA_STATE_DIR}/vm-stopped"
        ;;
    stop)
        rm -f "${MOCK_LIMA_STATE_DIR}/vm-running"
        touch "${MOCK_LIMA_STATE_DIR}/vm-stopped"
        ;;
    delete)
        rm -f "${MOCK_LIMA_STATE_DIR}/vm-running" "${MOCK_LIMA_STATE_DIR}/vm-stopped"
        ;;
    shell)
        # Drain stdin if tar stream or UPS JSON was piped in
        if [ ! -t 0 ]; then
            cat >/dev/null
        fi
        case "$*" in
            *".active-release"*)
                if [ -f "${MOCK_LIMA_STATE_DIR}/active-release" ]; then
                    cat "${MOCK_LIMA_STATE_DIR}/active-release"
                fi
                ;;
            *"oscar.sh support-bundle"*)
                ;;
            *"sudo cat /tmp/oscar-support-bundle-"*)
                printf 'PKMOCKZIP'
                ;;
        esac
        ;;
esac
EOMOCK
chmod +x "$scratch/bin/limactl"

export MOCK_LIMA_LOG="$scratch/lima.log"
export MOCK_LIMA_STATE_DIR="$scratch/lima-state"
mkdir -p "$MOCK_LIMA_STATE_DIR"

run_vm() {
    OSCAR_MACOS_ALLOW_NON_DARWIN=1 \
    OSCAR_MACOS_LIMACTL_BIN="$scratch/bin/limactl" \
    OSCAR_MACOS_STATE_DIR="$scratch/state" \
    OSCAR_MACOS_LAUNCHD_DIR="$scratch/launchd" \
    bash "$scratch/release/oscar-macos-vm.sh" "$@"
}

echo "=== 3. Fail-closed validation checks ==="
if run_vm provision --https-port 80 >/dev/null 2>&1; then
    fail 'provision must reject reserved port 80'
fi
if run_vm provision --disk-size 10 >/dev/null 2>&1; then
    fail 'provision must reject undersized ext4 disk < 40 GiB'
fi
if run_vm provision --ubuntu 18.04 >/dev/null 2>&1; then
    fail 'provision must reject unsupported Ubuntu version'
fi
if run_vm compact >/dev/null 2>&1; then
    fail 'compact must fail closed without --confirm COMPACT'
fi
if run_vm destroy >/dev/null 2>&1; then
    fail 'destroy must fail closed without --confirm DESTROY'
fi
if OSCAR_MACOS_VM_NAME="../evil" run_vm help >/dev/null 2>&1; then
    fail 'invalid VM name must be rejected fail-closed'
fi

echo "=== 4. Provision Lima vz YAML contract & native ext4 isolation ==="
run_vm provision --cpus 6 --memory 12 --disk-size 120 --https-port 8443 --ubuntu 24.04 >/dev/null
yaml="$scratch/state/oscar-linux.yaml"
[ -f "$yaml" ] || fail 'provision did not render oscar-linux.yaml'
assert_file_contains 'vmType: vz' "$yaml" 'Apple vz hypervisor'
assert_file_contains 'enabled: false' "$yaml" 'Rosetta disabled for native arm64'
assert_file_contains 'mounts: []' "$yaml" 'Zero host APFS virtiofs mounts'
assert_file_contains 'fsType: "ext4"' "$yaml" 'Native Linux ext4 disk'
assert_file_contains 'mountPoint: "/srv/oscar"' "$yaml" 'Dedicated /srv/oscar mount'
assert_file_contains '/usr/local/libexec/oscar-docker-storage-mount.sh' "$yaml" 'Fail-closed oscar-data Docker storage bind mount helper'
assert_file_contains 'for sub in docker containerd; do' "$yaml" 'Both /var/lib/docker and /var/lib/containerd bound to oscar-data'
assert_file_contains 'containerd.service.d/require-oscar-data.conf' "$yaml" 'containerd ExecStartPre oscar-data guard drop-in'
assert_file_contains 'ExecStartPre=/usr/local/libexec/oscar-docker-storage-mount.sh' "$yaml" 'Docker ExecStartPre oscar-data guard drop-in'
assert_file_contains 'stat -c %d /var/lib/containerd' "$yaml" 'Lima probe asserts /var/lib/containerd on oscar-data'
assert_file_contains '/etc/tmpfiles.d/oscar-storage.conf' "$yaml" 'systemd-tmpfiles storage lock directory rule'
assert_file_contains 'oscar-vm-boot.service' "$yaml" 'Post-cloud-final oscar-vm-boot service'
assert_file_contains 'WantedBy=cloud-init.target' "$yaml" 'Ordered after Lima cloud-final disk mount'
assert_file_contains 'guestPort: 8443' "$yaml" 'Configured HTTPS port forwarded'
assert_file_contains 'hostIP: "0.0.0.0"' "$yaml" 'LAN binding for HTTPS'
assert_file_contains 'ignore: true' "$yaml" 'Catch-all port-forward blocklist'
assert_file_contains 'limactl disk create oscar-data --size 120GiB --format raw' "$MOCK_LIMA_LOG" 'Raw APFS sparse disk creation'

echo "=== 5. Native macOS pmset battery & USB-HID UPS parser tests ==="
cat >"$scratch/pmset-ac.txt" <<'EOF'
Now drawing from 'AC Power'
 -InternalBattery-0 (id=35651683)	100%; charged; 0:00 remaining present: true
EOF
ac_json=$(OSCAR_MACOS_PMSET_MOCK_FILE="$scratch/pmset-ac.txt" run_vm ups-sync --print-only)
assert_contains '"configured": true' "$ac_json" 'AC configured'
assert_contains '"driver": "macos-pmset"' "$ac_json" 'AC driver'
assert_contains '"status": "ONLINE"' "$ac_json" 'AC ONLINE'
assert_contains '"onBattery": false' "$ac_json" 'AC onBattery=false'
assert_contains '"batteryChargePct": 100' "$ac_json" 'AC 100%'
assert_contains '"batteryRuntimeSeconds": null' "$ac_json" 'AC charged 0:00 runtime normalized to null'

cat >"$scratch/pmset-batt.txt" <<'EOF'
Now drawing from 'Battery Power'
 -InternalBattery-0 (id=35651683)	64%; discharging; 3:15 remaining present: true
EOF
batt_json=$(OSCAR_MACOS_PMSET_MOCK_FILE="$scratch/pmset-batt.txt" run_vm ups-sync --print-only --min-battery-pct 20 --min-runtime-seconds 300)
assert_contains '"status": "ON_BATTERY"' "$batt_json" 'Battery ON_BATTERY'
assert_contains '"onBattery": true' "$batt_json" 'Battery onBattery=true'
assert_contains '"lowBattery": false' "$batt_json" 'Battery lowBattery=false'
assert_contains '"batteryChargePct": 64' "$batt_json" 'Battery 64%'
assert_contains '"batteryRuntimeSeconds": 11700' "$batt_json" 'Battery runtime 3:15 = 11700s'

cat >"$scratch/pmset-low.txt" <<'EOF'
Now drawing from 'UPS Power'
 -Back-UPS RS 1500G (id=9911)	14%; discharging; 0:04 remaining present: true
EOF
low_json=$(OSCAR_MACOS_PMSET_MOCK_FILE="$scratch/pmset-low.txt" run_vm ups-sync --print-only --min-battery-pct 20 --min-runtime-seconds 300 --auto-shutdown)
assert_contains '"model": "macOS USB HID UPS"' "$low_json" 'USB HID UPS model'
assert_contains '"status": "LOW_BATTERY"' "$low_json" 'Low battery status'
assert_contains '"lowBattery": true' "$low_json" 'Low battery flag'
assert_contains '"autoShutdownEnabled": true' "$low_json" 'Auto shutdown enabled'

cat >"$scratch/pmset-desktop.txt" <<'EOF'
Now drawing from 'AC Power'
EOF
desk_json=$(OSCAR_MACOS_PMSET_MOCK_FILE="$scratch/pmset-desktop.txt" run_vm ups-sync --print-only)
assert_contains '"configured": false' "$desk_json" 'Desktop no battery unconfigured'
assert_contains '"status": "UNCONFIGURED"' "$desk_json" 'Desktop UNCONFIGURED'

echo "=== 6. LaunchDaemon plist generation ==="
fake_home="$scratch/fake-home"
mkdir -p "$fake_home"
# Test render_launchdaemon_plists via install-daemon with overridden HOME-safe path
python3 - "$vm_script" "$scratch/launchd" <<'EOPY'
import subprocess, sys
script, outdir = sys.argv[1], sys.argv[2]
# Source functions indirectly by invoking render_launchdaemon_plists in a bash subshell
cmd = f'''
set -euo pipefail
eval "$(sed -n '/^render_launchdaemon_plists()/,/^}}/p' "{script}")"
render_launchdaemon_plists "testuser" "/Users/testuser/.local/bin/oscar-macos-vm.sh" "{outdir}/com.oscar.macos-vm.plist" "{outdir}/com.oscar.macos-ups.plist"
'''
subprocess.run(["bash", "-c", cmd], check=True)
EOPY
assert_file_contains '<string>com.oscar.macos-vm</string>' "$scratch/launchd/com.oscar.macos-vm.plist" 'VM plist label'
assert_file_contains '<string>vm-ensure-running</string>' "$scratch/launchd/com.oscar.macos-vm.plist" 'VM plist entrypoint'
assert_file_contains '<string>com.oscar.macos-ups</string>' "$scratch/launchd/com.oscar.macos-ups.plist" 'UPS plist label'
assert_file_contains '<integer>15</integer>' "$scratch/launchd/com.oscar.macos-ups.plist" 'UPS 15s interval'

echo "=== 7. Delegation (init, status, compact, destroy) ==="
run_vm delegate init --non-interactive --hostname oscar-portal.local >/dev/null
assert_file_contains 'oscar.sh init --port 8443 --non-interactive --hostname oscar-portal.local' "$MOCK_LIMA_LOG" 'Delegated init includes configured VM HTTPS port'
printf '/srv/oscar/oscar-4.4.7\n' >"$MOCK_LIMA_STATE_DIR/active-release"
run_vm delegate status >/dev/null
assert_file_contains '/srv/oscar/oscar-4.4.7/oscar.sh status' "$MOCK_LIMA_LOG" 'Delegated status uses active release'
run_vm compact --confirm COMPACT >/dev/null
assert_file_contains 'docker builder prune -af' "$MOCK_LIMA_LOG" 'Compact prunes stale Docker BuildKit cache before fstrim'
assert_file_contains 'fstrim -v /srv/oscar' "$MOCK_LIMA_LOG" 'Compact runs fstrim on ext4 storage'
assert_file_contains 'oscar-macos-maintenance.timer' "$scratch/state/oscar-linux.yaml" 'Lima YAML provisions weekly zero-downtime maintenance timer'
assert_file_contains 'fstrim -v /srv/oscar' "$scratch/state/oscar-linux.yaml" 'Lima YAML maintenance script runs online fstrim on /srv/oscar'
: >"$MOCK_LIMA_LOG"
run_vm delegate upgrade >/dev/null
assert_file_contains 'oscar-macos-maintenance.timer' "$MOCK_LIMA_LOG" 'Delegated upgrade syncs weekly auto-trim maintenance timer'
assert_file_contains 'fstrim -v /srv/oscar' "$MOCK_LIMA_LOG" 'Delegated upgrade runs online fstrim on /srv/oscar'
run_vm destroy --confirm DESTROY >/dev/null
[ -f "$MOCK_LIMA_STATE_DIR/disk-present" ] || fail 'destroy without --delete-storage must preserve ext4 disk'
run_vm destroy --confirm DESTROY --delete-storage >/dev/null
[ ! -f "$MOCK_LIMA_STATE_DIR/disk-present" ] || fail 'destroy with --delete-storage must delete ext4 disk'

echo "=== 8. macOS Darwin oscar.sh CLI & Menu routing (host-local vs Lima VM) ==="
darwin_stage="$scratch/darwin-dispatch"
mkdir -p "$darwin_stage/bin" "$darwin_stage/fakebin"
cp "$oscar_sh" "$darwin_stage/oscar.sh"
chmod +x "$darwin_stage/oscar.sh"

# Mock uname (Darwin arm64), sudo (passthrough env), host oscar-ctl-darwin-arm64, and oscar-macos-vm.sh
cat >"$darwin_stage/fakebin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -s) printf 'Darwin\n' ;;
    -m) printf 'arm64\n' ;;
    *) /usr/bin/uname "$@" ;;
esac
EOF
cat >"$darwin_stage/fakebin/sudo" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "env" ]; then
    shift
    exec env "$@"
fi
exec "$@"
EOF
cat >"$darwin_stage/bin/oscar-ctl-darwin-arm64" <<'EOF'
#!/usr/bin/env bash
printf 'HOST_CTL %s\n' "$*" >>"${DARWIN_ROUTE_LOG:?}"
EOF
cat >"$darwin_stage/oscar-macos-vm.sh" <<'EOF'
#!/usr/bin/env bash
printf 'LIMA_VM %s\n' "$*" >>"${DARWIN_ROUTE_LOG:?}"
EOF
chmod +x \
    "$darwin_stage/fakebin/uname" \
    "$darwin_stage/fakebin/sudo" \
    "$darwin_stage/bin/oscar-ctl-darwin-arm64" \
    "$darwin_stage/oscar-macos-vm.sh"

export DARWIN_ROUTE_LOG="$scratch/darwin-route.log"

# 8a. CLI: refresh-tls & OSCAR_USE_GO_CTL=1 deployment commands MUST delegate into Lima VM
# Unset OSCAR_CTL_BIN so CI's GITHUB_ENV binary does not bypass $darwin_stage/bin/oscar-ctl-darwin-arm64.
unset OSCAR_CTL_BIN || true
: >"$DARWIN_ROUTE_LOG"
PATH="$darwin_stage/fakebin:$PATH" bash "$darwin_stage/oscar.sh" refresh-tls --tls-san 10.0.0.5
assert_file_contains 'LIMA_VM delegate refresh-tls --tls-san 10.0.0.5' "$DARWIN_ROUTE_LOG" 'Darwin CLI refresh-tls delegates to Lima VM'
if grep -Fq 'HOST_CTL' "$DARWIN_ROUTE_LOG"; then
    fail 'Darwin CLI refresh-tls must NOT execute host oscar-ctl-darwin-*'
fi

: >"$DARWIN_ROUTE_LOG"
PATH="$darwin_stage/fakebin:$PATH" OSCAR_USE_GO_CTL=1 bash "$darwin_stage/oscar.sh" status
assert_file_contains 'LIMA_VM delegate status' "$DARWIN_ROUTE_LOG" 'Darwin CLI OSCAR_USE_GO_CTL=1 status delegates to Lima VM'
if grep -Fq 'HOST_CTL' "$DARWIN_ROUTE_LOG"; then
    fail 'Darwin CLI OSCAR_USE_GO_CTL=1 deployment command must NOT execute host oscar-ctl-darwin-*'
fi

: >"$DARWIN_ROUTE_LOG"
PATH="$darwin_stage/fakebin:$PATH" bash "$darwin_stage/oscar.sh" host-health status --json
assert_file_contains 'LIMA_VM delegate host-health status --json' "$DARWIN_ROUTE_LOG" 'Darwin CLI host-health status delegates to Lima VM'
if grep -Fq 'HOST_CTL' "$DARWIN_ROUTE_LOG"; then
    fail 'Darwin CLI host-health status must NOT execute host oscar-ctl-darwin-*'
fi

: >"$DARWIN_ROUTE_LOG"
PATH="$darwin_stage/fakebin:$PATH" bash "$darwin_stage/oscar.sh" ups status --json
assert_file_contains 'LIMA_VM delegate ups status --json' "$DARWIN_ROUTE_LOG" 'Darwin CLI ups status delegates to Lima VM'
if grep -Fq 'HOST_CTL' "$DARWIN_ROUTE_LOG"; then
    fail 'Darwin CLI ups status must NOT execute host oscar-ctl-darwin-*'
fi

for wave2_cmd in \
    "check" \
    "status" \
    "stop" \
    "support-bundle --tail 10" \
    "logs --service oscar --tail 5" \
    "site-reference --format json" \
    "reset-admin-password --help" \
    "remote-access status" \
    "host-admin status --json" \
    "update status --json" \
    "update check --json"; do
    : >"$DARWIN_ROUTE_LOG"
    # shellcheck disable=SC2086
    PATH="$darwin_stage/fakebin:$PATH" bash "$darwin_stage/oscar.sh" $wave2_cmd
    assert_file_contains "LIMA_VM delegate $wave2_cmd" "$DARWIN_ROUTE_LOG" "Darwin CLI $wave2_cmd delegates to Lima VM"
    if grep -Fq 'HOST_CTL' "$DARWIN_ROUTE_LOG"; then
        fail "Darwin CLI $wave2_cmd must NOT execute host oscar-ctl-darwin-*"
    fi
done

# 8b. CLI: create-autoinstall-usb & version MUST execute on macOS host oscar-ctl-darwin-*
: >"$DARWIN_ROUTE_LOG"
PATH="$darwin_stage/fakebin:$PATH" bash "$darwin_stage/oscar.sh" create-autoinstall-usb --list-drives
assert_file_contains 'HOST_CTL image --list-drives' "$DARWIN_ROUTE_LOG" 'Darwin CLI create-autoinstall-usb dispatches to host oscar-ctl'
if grep -Fq 'LIMA_VM' "$DARWIN_ROUTE_LOG"; then
    fail 'Darwin CLI create-autoinstall-usb must NOT delegate into Lima VM'
fi

: >"$DARWIN_ROUTE_LOG"
PATH="$darwin_stage/fakebin:$PATH" bash "$darwin_stage/oscar.sh" version --json
assert_file_contains 'HOST_CTL version --json' "$DARWIN_ROUTE_LOG" 'Darwin CLI version dispatches to host oscar-ctl'
if grep -Fq 'LIMA_VM' "$DARWIN_ROUTE_LOG"; then
    fail 'Darwin CLI version must NOT delegate into Lima VM'
fi

# 8c. Interactive menu: create-autoinstall-usb & version run on macOS host; refresh-tls delegates to Lima VM
: >"$DARWIN_ROUTE_LOG"
printf 'create-autoinstall-usb --list-drives\n\nversion\n\nrefresh-tls --rotate-key\n\nexit\n' |
    PATH="$darwin_stage/fakebin:$PATH" bash "$darwin_stage/oscar.sh" --menu >/dev/null
assert_file_contains 'HOST_CTL image --list-drives' "$DARWIN_ROUTE_LOG" 'Darwin menu create-autoinstall-usb runs on host oscar-ctl'
assert_file_contains 'HOST_CTL version' "$DARWIN_ROUTE_LOG" 'Darwin menu version runs on host oscar-ctl'
assert_file_contains 'LIMA_VM delegate refresh-tls --rotate-key' "$DARWIN_ROUTE_LOG" 'Darwin menu refresh-tls delegates to Lima VM'

echo "ALL_MACOS_VM_TESTS_PASS"
