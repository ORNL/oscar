#!/usr/bin/env bash
# Unified Parallelized Release Certification Orchestrator for OSCAR Deployment,
# Bare-Metal Autoinstall USB (Linux / macOS / Windows), Day-0 Multi-OS Appliances,
# and Multi-Detector / RPM Edge Proxy Paths.
#
# Runs three parallelized waves and prints a deterministic PASS/FAIL/SKIP matrix
# so release certification exercises every operator deployment path before promotion.
set -Eeuo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P)

export NO_PROXY="${NO_PROXY:+${NO_PROXY},}127.0.0.1,localhost"
export no_proxy="$NO_PROXY"

WAVE="all"
ISO_SERVER=""
ISO_DESKTOP=""
ISO_2404=""
OFFLINE_BUNDLE=""
RELEASE_ZIP=""
OSCAR_CTL_WIN=""
OSCAR_CTL_MAC=""
OSCAR_URL=""
OSCAR_USER="admin"
OSCAR_PASSWORD_FILE=""
MOCK_CONNECT_HOST="172.17.0.1"
WIN_HOST=""
MAC_HOST=""
WORK_DIR=""
VERSION=""

usage() {
    cat <<'EOF'
Usage: tools/certify-release-all-deployment-paths.sh [options]

Options:
  --wave 1|2|3|all              Wave(s) to execute (default: all)
  --version X.Y.Z               Release version for metadata validation (auto-detected if omitted)
  --iso-server PATH             Ubuntu 26.04 LTS Server ISO (for KVM Server + LUKS2 tests)
  --iso-desktop PATH            Ubuntu 26.04 LTS Desktop ISO (for KVM Desktop + Firefox TLS tests)
  --iso-2404 PATH               Ubuntu 24.04 LTS Server ISO (for dual-LTS noble .deb pool test)
  --offline-bundle PATH         oscar-X.Y.Z-ubuntu-x86_64-offline-full.zip
  --release-zip PATH            oscar-X.Y.Z.zip (for connected Day-0 macOS/Windows/Linux checks)
  --oscar-ctl-win PATH          oscar-ctl-windows-amd64.exe (for native Windows VHDX USB + KVM cross-boot)
  --oscar-ctl-mac PATH          oscar-ctl-darwin-arm64 (for native macOS USB + KVM cross-boot)
  --oscar-url URL               Live OSCAR portal URL for Wave 3 multi-detector E2E
  --oscar-user USER             OSCAR admin username for Wave 3 (default: admin)
  --oscar-password-file FILE    Admin password file for Wave 3
  --mock-connect-host HOST      Host/IP OSCAR container uses to reach Wave 3 mock detectors
  --win-host USER@HOST          Optional SSH target for Windows 11 Day-0 + USB creator check
  --mac-host HOST               Optional SSH target for macOS Day-0 + USB creator check
  --work-dir DIR                Working directory for logs and temporary artifacts
  -h, --help                    Show this help
EOF
}

while (($# > 0)); do
    case "$1" in
        --wave) WAVE=${2:?}; shift 2 ;;
        --version) VERSION=${2:?}; shift 2 ;;
        --iso-server) ISO_SERVER=${2:?}; shift 2 ;;
        --iso-desktop) ISO_DESKTOP=${2:?}; shift 2 ;;
        --iso-2404) ISO_2404=${2:?}; shift 2 ;;
        --offline-bundle) OFFLINE_BUNDLE=${2:?}; shift 2 ;;
        --release-zip) RELEASE_ZIP=${2:?}; shift 2 ;;
        --oscar-ctl-win) OSCAR_CTL_WIN=${2:?}; shift 2 ;;
        --oscar-ctl-mac) OSCAR_CTL_MAC=${2:?}; shift 2 ;;
        --oscar-url) OSCAR_URL=${2:?}; shift 2 ;;
        --oscar-user) OSCAR_USER=${2:?}; shift 2 ;;
        --oscar-password-file) OSCAR_PASSWORD_FILE=${2:?}; shift 2 ;;
        --mock-connect-host) MOCK_CONNECT_HOST=${2:?}; shift 2 ;;
        --win-host) WIN_HOST=${2:?}; shift 2 ;;
        --mac-host) MAC_HOST=${2:?}; shift 2 ;;
        --work-dir) WORK_DIR=${2:?}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -z $VERSION && -f "$repo_root/build.gradle" ]]; then
    VERSION=$(sed -n "s/^[[:space:]]*version[[:space:]]*=[[:space:]]*['\"]\([^'\"]*\)['\"].*/\1/p" "$repo_root/build.gradle" | head -n 1 || true)
fi
if [[ -z $OSCAR_CTL_WIN && -f "$repo_root/build/oscar-ctl/bin/oscar-ctl-windows-amd64.exe" ]]; then
    OSCAR_CTL_WIN="$repo_root/build/oscar-ctl/bin/oscar-ctl-windows-amd64.exe"
fi
if [[ -z $OSCAR_CTL_MAC && -f "$repo_root/build/oscar-ctl/bin/oscar-ctl-darwin-arm64" ]]; then
    OSCAR_CTL_MAC="$repo_root/build/oscar-ctl/bin/oscar-ctl-darwin-arm64"
fi
if [[ -z $WORK_DIR ]]; then
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oscar-deploy-cert.XXXXXX")
else
    mkdir -p "$WORK_DIR"
fi
LOG_DIR="$WORK_DIR/logs"
mkdir -p "$LOG_DIR"

declare -a JOB_NAMES=()
declare -a JOB_PIDS=()
declare -a RESULTS=()
FAILURES=0

launch_job() {
    local name=$1
    shift
    local log_file="$LOG_DIR/${name}.log"
    echo "==> [START] $name (log: $log_file)"
    ( "$@" ) >"$log_file" 2>&1 &
    JOB_NAMES+=("$name")
    JOB_PIDS+=("$!")
}

record_skip() {
    local name=$1 reason=$2
    echo "==> [SKIP ] $name ($reason)"
    RESULTS+=("SKIP|$name|$reason")
}

wait_wave() {
    local wave_label=$1
    local i name pid rc
    for ((i = 0; i < ${#JOB_PIDS[@]}; i++)); do
        name=${JOB_NAMES[$i]}
        pid=${JOB_PIDS[$i]}
        if wait "$pid"; then
            echo "==> [PASS ] $name"
            RESULTS+=("PASS|$name|$LOG_DIR/${name}.log")
        else
            rc=$?
            echo "==> [FAIL ] $name (exit $rc; see $LOG_DIR/${name}.log)" >&2
            tail -n 20 "$LOG_DIR/${name}.log" >&2 || true
            RESULTS+=("FAIL|$name|exit=$rc ($LOG_DIR/${name}.log)")
            FAILURES=$((FAILURES + 1))
        fi
    done
    JOB_NAMES=()
    JOB_PIDS=()
    echo "--- Wave $wave_label complete (cumulative failures: $FAILURES) ---"
}

run_wave_1() {
    echo "=== Wave 1: Fast Deterministic Validators & Unit Suites (Parallel) ==="
    launch_job "w1-autoinstall-usb-creator" bash "$repo_root/tools/test-autoinstall-usb-creator.sh"
    launch_job "w1-security-hardening" bash "$repo_root/tools/test-security-hardening.sh"
    launch_job "w1-detector-mock-units" python3 -m unittest discover -s "$repo_root/tools/mobile-detector-mocks" -p 'test_*.py' -v
    launch_job "w1-architecture-invariants" node "$repo_root/tools/validate-architecture-invariants.js"
    if [[ -n $VERSION && -f "$repo_root/tools/validate-release-metadata.js" ]]; then
        launch_job "w1-release-metadata" node "$repo_root/tools/validate-release-metadata.js" "$VERSION"
    fi
    wait_wave "1"
}

run_wave_2() {
    echo "=== Wave 2: Bare-Metal KVM & Multi-OS Day-0 Deployment Paths (Parallel) ==="
    if [[ -n $ISO_SERVER && -n $OFFLINE_BUNDLE && -r /dev/kvm ]]; then
        launch_job "w2-kvm-2604-server" sudo -n bash "$repo_root/tools/test-autoinstall-kvm-e2e.sh" \
            --profile server --iso-server "$ISO_SERVER" --offline-bundle "$OFFLINE_BUNDLE" \
            --work-dir "$WORK_DIR/kvm-2604-server"
    else
        record_skip "w2-kvm-2604-server" "requires --iso-server, --offline-bundle, and /dev/kvm"
    fi

    if [[ -n $ISO_DESKTOP && -n $OFFLINE_BUNDLE && -r /dev/kvm ]]; then
        launch_job "w2-kvm-2604-desktop" sudo -n bash "$repo_root/tools/test-autoinstall-kvm-e2e.sh" \
            --profile desktop --iso-desktop "$ISO_DESKTOP" --offline-bundle "$OFFLINE_BUNDLE" \
            --work-dir "$WORK_DIR/kvm-2604-desktop"
    else
        record_skip "w2-kvm-2604-desktop" "requires --iso-desktop, --offline-bundle, and /dev/kvm"
    fi

    if [[ -n $ISO_2404 && -n $OFFLINE_BUNDLE && -r /dev/kvm ]]; then
        launch_job "w2-kvm-2404-server" sudo -n bash "$repo_root/tools/test-autoinstall-kvm-e2e.sh" \
            --profile server --iso-server "$ISO_2404" --offline-bundle "$OFFLINE_BUNDLE" \
            --work-dir "$WORK_DIR/kvm-2404-server"
    else
        record_skip "w2-kvm-2404-server" "requires --iso-2404, --offline-bundle, and /dev/kvm"
    fi

    if [[ -n $WIN_HOST ]]; then
        launch_job "w2-windows-day0" bash -ceu '
            ssh "$2" "powershell -NoProfile -Command \"New-Item -ItemType Directory -Force -Path C:\Temp | Out-Null\""
            scp -q "$1" "$2:C:/Temp/test-windows-day0-deployment.ps1"
            ssh "$2" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\Temp\test-windows-day0-deployment.ps1"
        ' _ "$repo_root/tools/test-windows-day0-deployment.ps1" "$WIN_HOST"
    else
        record_skip "w2-windows-day0" "pass --win-host USER@HOST to run Windows 11 Day-0 validation"
    fi

    if [[ -n $WIN_HOST && -n $OSCAR_CTL_WIN && -n $ISO_SERVER && -r /dev/kvm ]]; then
        launch_job "w2-win-autoinstall-usb-kvm" bash -ceu '
            repo_root=$1; win_host=$2; ctl_win=$3; iso_server=$4; job_dir=$5
            mkdir -p "$job_dir"
            umask 077
            ssh_key="$job_dir/win_usb_ed25519"
            ssh-keygen -q -t ed25519 -N "" -f "$ssh_key" -C "oscar-win-usb-kvm"
            cleanup_remote() {
                ssh "$win_host" "powershell -NoProfile -Command \"Remove-Item -LiteralPath C:\Temp\oscar-usb-cert -Recurse -Force -ErrorAction SilentlyContinue\"" >/dev/null 2>&1 || true
            }
            trap cleanup_remote EXIT
            ssh "$win_host" "powershell -NoProfile -Command \"Remove-Item -LiteralPath C:\Temp\oscar-usb-cert -Recurse -Force -ErrorAction SilentlyContinue; New-Item -ItemType Directory -Force -Path C:\Temp\oscar-usb-cert | Out-Null\""
            scp -q "$repo_root/tools/test-windows-autoinstall-usb-e2e.ps1" "$ctl_win" "$iso_server" "${ssh_key}.pub" "$win_host:C:/Temp/oscar-usb-cert/"
            c_name=$(basename "$ctl_win")
            i_name=$(basename "$iso_server")
            k_name=$(basename "${ssh_key}.pub")
            ssh "$win_host" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\Temp\oscar-usb-cert\test-windows-autoinstall-usb-e2e.ps1 -OscarCtlPath C:\Temp\oscar-usb-cert\\${c_name} -IsoPath C:\Temp\oscar-usb-cert\\${i_name} -SshKeyFile C:\Temp\oscar-usb-cert\\${k_name} -WorkDir C:\Temp\oscar-usb-cert\work"
            scp -q "$win_host:C:/Temp/oscar-usb-cert/work/win-autoinstall-server.vhdx" "$job_dir/win-autoinstall-server.vhdx"
            cleanup_remote
            trap - EXIT
            bash "$repo_root/tools/test-autoinstall-kvm-e2e.sh" \
                --profile server \
                --usb-image "$job_dir/win-autoinstall-server.vhdx" \
                --ssh-key-file "$ssh_key" \
                --expect-offline-bundle false \
                --work-dir "$job_dir/kvm"
        ' _ "$repo_root" "$WIN_HOST" "$OSCAR_CTL_WIN" "$ISO_SERVER" "$WORK_DIR/win-usb-kvm"
    else
        record_skip "w2-win-autoinstall-usb-kvm" "requires --win-host, --oscar-ctl-win, --iso-server, and /dev/kvm"
    fi

    if [[ -n $MAC_HOST && -n $OSCAR_CTL_MAC && -n $ISO_SERVER && -r /dev/kvm ]]; then
        launch_job "w2-mac-autoinstall-usb-kvm" bash -ceu '
            repo_root=$1; mac_host=$2; ctl_mac=$3; iso_server=$4; job_dir=$5
            mkdir -p "$job_dir"
            umask 077
            ssh_key="$job_dir/mac_usb_ed25519"
            ssh-keygen -q -t ed25519 -N "" -f "$ssh_key" -C "oscar-mac-usb-kvm"
            cleanup_remote() {
                ssh "$mac_host" "rm -rf /tmp/oscar-usb-cert" >/dev/null 2>&1 || true
            }
            trap cleanup_remote EXIT
            ssh "$mac_host" "rm -rf /tmp/oscar-usb-cert && mkdir -p /tmp/oscar-usb-cert"
            scp -q "$repo_root/tools/test-macos-autoinstall-usb-e2e.sh" "$ctl_mac" "$iso_server" "${ssh_key}.pub" "$mac_host:/tmp/oscar-usb-cert/"
            c_name=$(basename "$ctl_mac")
            i_name=$(basename "$iso_server")
            k_name=$(basename "${ssh_key}.pub")
            ssh "$mac_host" "chmod +x /tmp/oscar-usb-cert/${c_name} && /bin/bash /tmp/oscar-usb-cert/test-macos-autoinstall-usb-e2e.sh --oscar-ctl /tmp/oscar-usb-cert/${c_name} --iso /tmp/oscar-usb-cert/${i_name} --ssh-key-file /tmp/oscar-usb-cert/${k_name} --work-dir /tmp/oscar-usb-cert/work"
            scp -q "$mac_host:/tmp/oscar-usb-cert/work/mac-autoinstall-server.img" "$job_dir/mac-autoinstall-server.img"
            cleanup_remote
            trap - EXIT
            bash "$repo_root/tools/test-autoinstall-kvm-e2e.sh" \
                --profile server \
                --usb-image "$job_dir/mac-autoinstall-server.img" \
                --ssh-key-file "$ssh_key" \
                --expect-offline-bundle false \
                --work-dir "$job_dir/kvm"
        ' _ "$repo_root" "$MAC_HOST" "$OSCAR_CTL_MAC" "$ISO_SERVER" "$WORK_DIR/mac-usb-kvm"
    else
        record_skip "w2-mac-autoinstall-usb-kvm" "requires --mac-host, --oscar-ctl-mac, --iso-server, and /dev/kvm"
    fi

    if [[ -n $MAC_HOST && -n $RELEASE_ZIP ]]; then
        launch_job "w2-macos-day0" bash -ceu '
            ssh "$1" "mkdir -p /tmp/oscar-cert-mac"
            scp -q "$2" "$3" "$1:/tmp/oscar-cert-mac/"
            ssh "$1" "set -euo pipefail
                export PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\$PATH\"
                rm -rf /tmp/oscar-cert-mac/src && mkdir -p /tmp/oscar-cert-mac/src
                unzip -q /tmp/oscar-cert-mac/$(basename "$2") -d /tmp/oscar-cert-mac/src
                REL=\$(ls -d /tmp/oscar-cert-mac/src/oscar-* | head -n 1)
                chmod 0755 /tmp/oscar-cert-mac/test-macos-day0-provision.sh
                bash /tmp/oscar-cert-mac/test-macos-day0-provision.sh \"\$REL\"
            "
        ' _ "$MAC_HOST" "$RELEASE_ZIP" "$repo_root/tools/test-macos-day0-provision.sh"
    else
        record_skip "w2-macos-day0" "pass --mac-host and --release-zip to run isolated macOS Day-0 E2E"
    fi

    wait_wave "2"
}

run_wave_3() {
    echo "=== Wave 3: Multi-Detector (Aspect/RS-350/D5/OSCAR-MIKE) & oscar-rpm-proxy E2E ==="
    if [[ -n $OSCAR_URL && -n $OSCAR_PASSWORD_FILE ]]; then
        launch_job "w3-alt-detectors-rpm-proxy" bash "$repo_root/tools/test-alt-detectors-and-rpm-proxy-e2e.sh" \
            --url "$OSCAR_URL" --user "$OSCAR_USER" \
            --password-file "$OSCAR_PASSWORD_FILE" \
            --mock-connect-host "$MOCK_CONNECT_HOST"
        wait_wave "3"
    else
        record_skip "w3-alt-detectors-rpm-proxy" "pass --oscar-url and --oscar-password-file to execute live multi-detector E2E"
    fi
}

case "$WAVE" in
    1) run_wave_1 ;;
    2) run_wave_2 ;;
    3) run_wave_3 ;;
    all)
        run_wave_1
        run_wave_2
        run_wave_3
        ;;
    *) echo "ERROR: Invalid --wave value: $WAVE" >&2; exit 2 ;;
esac

echo ""
echo "======================================================================"
echo " OSCAR All-Deployment-Paths Certification Summary (logs: $LOG_DIR)"
echo "======================================================================"
for row in "${RESULTS[@]+"${RESULTS[@]}"}"; do
    IFS='|' read -r st nm detail <<<"$row"
    printf '  [%-4s] %-30s %s\n' "$st" "$nm" "$detail"
done
echo "======================================================================"
if ((FAILURES > 0)); then
    echo "CERTIFICATION RESULT: FAIL ($FAILURES failed job(s))" >&2
    exit 1
fi
echo "CERTIFICATION RESULT: PASS (0 failed jobs)"
