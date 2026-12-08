#!/usr/bin/env bash
# Deterministic unit & lifecycle integration test for oscar-update.sh (zero-login GitHub
# release discovery, SHA-256 verification, sibling-directory state preservation, and
# automatic fail-safe rollback).
set -Eeuo pipefail

repo_root=$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
bash -n "$repo_root/dist/release/oscar-update.sh"
bash -n "$repo_root/dist/release/oscar-setup.sh"
bash -n "$repo_root/dist/release/oscar.sh"

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/oscar-system-update-test.XXXXXX")
server_pid=""
cleanup() {
    [[ -z $server_pid ]] || kill "$server_pid" 2>/dev/null || true
    rm -rf -- "$tmp_root"
}
trap cleanup EXIT

# 1. Build a mock v4.0.1 release zip and mock v4.0.0 active installation
pkg_stage="$tmp_root/pkg-build/oscar-4.0.1"
mkdir -p "$pkg_stage"
cp -f "$repo_root/dist/release/oscar-update.sh" "$pkg_stage/oscar-update.sh"
chmod +x "$pkg_stage/oscar-update.sh"
cat >"$pkg_stage/.env.example" <<'EOF'
OSCAR_VERSION=4.0.1
OSCAR_BACKUP_MODE=disabled
EOF
cat >"$pkg_stage/compose.yaml" <<'EOF'
services:
  oscar:
    image: oscar:4.0.1
EOF
cat >"$pkg_stage/oscar-setup.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dir=$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
if [[ -n ${OSCAR_TEST_EVENT_LOG:-} ]]; then
    printf 'setup:%s\n' "${1:-}" >>"$OSCAR_TEST_EVENT_LOG"
fi
if [[ ${1:-} == simulated-upgrade ]]; then
    # Drain stdin to simulate docker/ssh child commands; oscar-update.sh must isolate child stdin via </dev/null.
    cat >/dev/null || true
    if [[ -f "$dir/.force-fail" ]]; then
        echo "Simulated container healthcheck failure" >&2
        exit 1
    fi
    sed -i.bak 's/^OSCAR_VERSION=.*/OSCAR_VERSION=4.0.1/' "$dir/.env" && rm -f "$dir/.env.bak"
    echo "Upgrade simulated cleanly"
    exit 0
fi
exit 0
EOF
chmod +x "$pkg_stage/oscar-setup.sh"

serve_dir="$tmp_root/http/ORNL/oscar/releases/download/v4.0.1"
mkdir -p "$serve_dir"
(cd "$tmp_root/pkg-build" && zip -qr "$serve_dir/oscar-4.0.1.zip" oscar-4.0.1)
good_sha=$(sha256sum "$serve_dir/oscar-4.0.1.zip" | awk '{print $1}')
printf '%s *oscar-4.0.1.zip\n' "$good_sha" >"$serve_dir/oscar-4.0.1.zip.sha256"

# Also build a failing v4.0.2 zip to prove automatic rollback
fail_stage="$tmp_root/pkg-fail/oscar-4.0.2"
mkdir -p "$fail_stage"
cp -rf "$pkg_stage/"* "$pkg_stage/.env.example" "$fail_stage/"
sed -i.bak 's/4\.0\.1/4.0.2/g' "$fail_stage/.env.example" "$fail_stage/compose.yaml" && rm -f "$fail_stage"/*.bak
touch "$fail_stage/.force-fail"
serve_fail_dir="$tmp_root/http/ORNL/oscar/releases/download/v4.0.2"
mkdir -p "$serve_fail_dir"
(cd "$tmp_root/pkg-fail" && zip -qr "$serve_fail_dir/oscar-4.0.2.zip" oscar-4.0.2)
fail_sha=$(sha256sum "$serve_fail_dir/oscar-4.0.2.zip" | awk '{print $1}')
printf '%s *oscar-4.0.2.zip\n' "$fail_sha" >"$serve_fail_dir/oscar-4.0.2.zip.sha256"

# Also build a Dev pre-release v4.1.0-dev.1 zip to prove opt-in dev channel discovery & isolation from Latest
dev_stage="$tmp_root/pkg-dev/oscar-4.1.0-dev.1"
mkdir -p "$dev_stage"
cp -rf "$pkg_stage/"* "$pkg_stage/.env.example" "$dev_stage/"
sed -i.bak 's/4\.0\.1/4.1.0-dev.1/g' "$dev_stage/.env.example" "$dev_stage/compose.yaml" && rm -f "$dev_stage"/*.bak
serve_dev_dir="$tmp_root/http/ORNL/oscar/releases/download/v4.1.0-dev.1"
mkdir -p "$serve_dev_dir"
(cd "$tmp_root/pkg-dev" && zip -qr "$serve_dev_dir/oscar-4.1.0-dev.1.zip" oscar-4.1.0-dev.1)
dev_sha=$(sha256sum "$serve_dev_dir/oscar-4.1.0-dev.1.zip" | awk '{print $1}')
printf '%s *oscar-4.1.0-dev.1.zip\n' "$dev_sha" >"$serve_dev_dir/oscar-4.1.0-dev.1.zip.sha256"

port_file="$tmp_root/port.txt"
python3 - "$tmp_root/http" "$port_file" <<'PY' &
import http.server, os, socketserver, sys

root_dir, port_path = sys.argv[1], sys.argv[2]
os.chdir(root_dir)

class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        if "Authorization" in self.headers:
            self.send_error(400, "Unexpected Authorization header in zero-login request")
            return
        if self.path == "/ORNL/oscar/releases/latest":
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{self.server.server_address[1]}/ORNL/oscar/releases/tag/v4.0.1")
            self.end_headers()
            return
        if self.path == "/ORNL/oscar/releases.atom":
            base = f"http://127.0.0.1:{self.server.server_address[1]}/ORNL/oscar"
            atom = (
                '<?xml version="1.0" encoding="UTF-8"?>'
                '<feed xmlns="http://www.w3.org/2005/Atom">'
                f'<entry><link href="{base}/releases/tag/v4.1.0-dev.1"/><title>v4.1.0-dev.1 (Dev)</title></entry>'
                f'<entry><link href="{base}/releases/tag/v4.0.1"/><title>v4.0.1</title></entry>'
                '</feed>'
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/atom+xml; charset=utf-8")
            self.send_header("Content-Length", str(len(atom)))
            self.end_headers()
            self.wfile.write(atom)
            return
        super().do_GET()

with socketserver.TCPServer(("127.0.0.1", 0), Handler) as httpd:
    with open(port_path, "w", encoding="utf-8") as fh:
        fh.write(str(httpd.server_address[1]))
    httpd.serve_forever()
PY
server_pid=$!
for _ in $(seq 1 30); do [[ -s $port_file ]] && break; sleep 0.1; done
port=$(cat "$port_file")

active_dir="$tmp_root/deploy/oscar-4.0.0"
ctrl_dir="$tmp_root/control"
mkdir -p "$active_dir/secrets" "$active_dir/tls" "$ctrl_dir/staged"
cp -f "$repo_root/dist/release/oscar-update.sh" "$active_dir/oscar-update.sh"
chmod +x "$active_dir/oscar-update.sh"
cat >"$active_dir/.env" <<'EOF'
OSCAR_VERSION=4.0.0
OSCAR_BACKUP_MODE=disabled
EOF
printf 'secret-db-pw\n' >"$active_dir/secrets/oscar-db-password.txt"
printf 'cert-pem\n' >"$active_dir/tls/server.crt"
printf 'version=4.0.0\n' >"$active_dir/.oscar-init-state"
cat >"$active_dir/oscar-setup.sh" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == simulated-rollback ]]; then
    touch "$(dirname -- "${BASH_SOURCE[0]}")/.rollback-invoked"
    exit 0
fi
exit 0
EOF
chmod +x "$active_dir/oscar-setup.sh"

export OSCAR_UPDATE_ALLOW_NONROOT=1
export OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL=1
export OSCAR_UPDATE_GITHUB_BASE_URL="http://127.0.0.1:${port}/ORNL/oscar"
export OSCAR_UPDATE_CONTROL_DIR="$ctrl_dir"
export OSCAR_UPDATE_FORCE_BRIDGE_ACTIVE=1
export OSCAR_UPDATE_DRY_RUN_UPGRADE=1
export OSCAR_UPDATE_MIN_DISK_GIB=1

# 2. Verify anonymous zero-login check --json (default stable channel MUST return 4.0.1, NOT 4.1.0-dev.1)
check_out=$(bash "$active_dir/oscar-update.sh" check --json)
[[ $check_out == *'"currentVersion":"4.0.0"'* ]] || { echo "Bad currentVersion: $check_out" >&2; exit 1; }
[[ $check_out == *'"channel":"stable"'* ]] || { echo "Bad channel: $check_out" >&2; exit 1; }
[[ $check_out == *'"isPrerelease":false'* ]] || { echo "Expected isPrerelease=false: $check_out" >&2; exit 1; }
[[ $check_out == *'"latestVersion":"4.0.1"'* ]] || { echo "Bad latestVersion: $check_out" >&2; exit 1; }
[[ $check_out == *'"updateAvailable":true'* ]] || { echo "Expected updateAvailable=true: $check_out" >&2; exit 1; }
[[ $check_out == *'"requiresGitHubLogin":false'* ]] || { echo "Expected requiresGitHubLogin=false: $check_out" >&2; exit 1; }
[[ $check_out == *"\"expectedSha256\":\"${good_sha}\""* ]] || { echo "Bad expectedSha256: $check_out" >&2; exit 1; }

# 2a. Verify opt-in --channel dev discovers 4.1.0-dev.1 and persisted channel command toggles cleanly
dev_out=$(bash "$active_dir/oscar-update.sh" check --channel dev --json)
[[ $dev_out == *'"channel":"dev"'* ]] || { echo "Bad dev channel: $dev_out" >&2; exit 1; }
[[ $dev_out == *'"isPrerelease":true'* ]] || { echo "Expected isPrerelease=true: $dev_out" >&2; exit 1; }
[[ $dev_out == *'"latestVersion":"4.1.0-dev.1"'* ]] || { echo "Bad dev latestVersion: $dev_out" >&2; exit 1; }
[[ $dev_out == *"\"expectedSha256\":\"${dev_sha}\""* ]] || { echo "Bad dev expectedSha256: $dev_out" >&2; exit 1; }
bash "$active_dir/oscar-update.sh" channel dev >/dev/null
[[ $(bash "$active_dir/oscar-update.sh" channel) == "dev" ]]
persisted_dev=$(bash "$active_dir/oscar-update.sh" check --json)
[[ $persisted_dev == *'"latestVersion":"4.1.0-dev.1"'* ]] || { echo "Persisted dev channel check failed: $persisted_dev" >&2; exit 1; }
bash "$active_dir/oscar-update.sh" channel stable >/dev/null
[[ $(bash "$active_dir/oscar-update.sh" channel) == "stable" ]]

# 2b. Verify pre-4.0 target version is rejected by the >= 4.0.0 floor
cat >"$ctrl_dir/request.json" <<'EOF'
{"requestId":"req-pre40","action":"upgrade-github","targetVersion":"3.12.2","expectedSha256":"","createBackupFirst":false}
EOF
bash "$active_dir/oscar-update.sh" poll-bridge
grep -Fq '"state": "FAILED"' "$ctrl_dir/status.json"
grep -Fq 'OSCAR 4.0.0 or newer' "$ctrl_dir/status.json"

# 3. Verify tampered SHA-256 is rejected before extracting
cat >"$ctrl_dir/request.json" <<'EOF'
{"requestId":"req-bad-sha","action":"upgrade-github","targetVersion":"4.0.1","expectedSha256":"0000000000000000000000000000000000000000000000000000000000000000","createBackupFirst":false}
EOF
bash "$active_dir/oscar-update.sh" poll-bridge
grep -Fq '"state": "FAILED"' "$ctrl_dir/status.json"
[[ ! -d "$tmp_root/deploy/oscar-4.0.1" ]]

# 4. Verify GUI poll-bridge upgrade-github extracts to clean sibling dir, preserves secrets/tls/receipts, and marks COMPLETED
cat >"$ctrl_dir/request.json" <<EOF
{"requestId":"req-good-401","action":"upgrade-github","targetVersion":"4.0.1","expectedSha256":"${good_sha}","createBackupFirst":false}
EOF
bash "$active_dir/oscar-update.sh" poll-bridge
grep -Fq '"state": "COMPLETED"' "$ctrl_dir/status.json"
grep -Fq '"currentVersion": "4.0.1"' "$ctrl_dir/status.json"
[[ -f "$tmp_root/deploy/oscar-4.0.1/secrets/oscar-db-password.txt" ]]
[[ -f "$tmp_root/deploy/oscar-4.0.1/tls/server.crt" ]]
[[ -f "$tmp_root/deploy/oscar-4.0.1/.oscar-init-state" ]]

# 5. Verify automatic fail-safe rollback when target upgrade fails
cat >"$ctrl_dir/request.json" <<EOF
{"requestId":"req-fail-402","action":"upgrade-github","targetVersion":"4.0.2","expectedSha256":"${fail_sha}","createBackupFirst":false}
EOF
bash "$active_dir/oscar-update.sh" poll-bridge
grep -Fq '"state": "ROLLED_BACK"' "$ctrl_dir/status.json"
[[ -f "$active_dir/.rollback-invoked" ]]
[[ ! -d "$tmp_root/deploy/oscar-4.0.2" ]]

# 6. Verify attached OSCAR_BACKUP USB NVMe takes precedence over OSCAR_BACKUP_MODE=single during pre-upgrade backup
usb_mnt="$tmp_root/mock-usb-nvme"
mkdir -p "$usb_mnt/OSCAR-Backup"
touch "$usb_mnt/OSCAR-Backup/.oscar-usb-backup-root"
usb_cfg="$tmp_root/usb-backup.env"
cat >"$usb_cfg" <<EOF
USB_BACKUP_MOUNT=$usb_mnt
USB_BACKUP_MODE=continual
EOF
cat >>"$active_dir/.env" <<'EOF'
OSCAR_BACKUP_MODE=single
EOF
cat >"$active_dir/oscar-usb-backup.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == sync ]]; then
    touch "$(dirname "$0")/.usb-sync-invoked"
    exit 0
fi
printf 'Drive State:           ATTACHED\n'
EOF
chmod +x "$active_dir/oscar-usb-backup.sh"
cat >"$active_dir/oscar-setup.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == backup ]]; then
    touch "$(dirname "$0")/.cold-backup-invoked"
    exit 1
fi
exit 0
EOF
chmod +x "$active_dir/oscar-setup.sh"
rm -rf "$tmp_root/deploy/oscar-4.0.1"
cat >"$ctrl_dir/request.json" <<EOF
{"requestId":"req-usb-precedence-401","action":"upgrade-github","targetVersion":"4.0.1","expectedSha256":"${good_sha}","createBackupFirst":true}
EOF
OSCAR_USB_BACKUP_CONFIG="$usb_cfg" bash "$active_dir/oscar-update.sh" poll-bridge
grep -Fq '"state": "COMPLETED"' "$ctrl_dir/status.json"
[[ -f "$active_dir/.usb-sync-invoked" ]]
[[ ! -f "$active_dir/.cold-backup-invoked" ]]

# 7. Verify oscar-update.sh does not consume caller stdin when invoked from a piped shell (e.g. ssh 'bash -s' <<'EOF')
rm -rf "$tmp_root/deploy/oscar-4.0.1"
piped_marker="$tmp_root/piped-stdin-survived.txt"
bash -s <<EOF
set -euo pipefail
bash "$active_dir/oscar-update.sh" apply --version 4.0.1 >/dev/null
printf 'STDIN_SURVIVED\n' >"$piped_marker"
EOF
[[ -f "$piped_marker" ]] && [[ $(cat "$piped_marker") == "STDIN_SURVIVED" ]]

# 8. Verify oscar-update.sh waits for a running Type=oneshot oscar-continual-backup.service
# (where `systemctl is-active` returns exit 3 while ActiveState=activating) before invoking oscar-setup.sh.
rm -rf "$tmp_root/deploy/oscar-4.0.1"
mock_bin="$tmp_root/mock-bin"
fake_systemd_run="$tmp_root/fake-systemd-run"
oneshot_log="$tmp_root/oneshot-events.log"
oneshot_count="$tmp_root/oneshot-show-count.txt"
mkdir -p "$mock_bin" "$fake_systemd_run"
: >"$oneshot_log"
printf '0\n' >"$oneshot_count"
cat >"$mock_bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args=()
for arg in "$@"; do
    [[ $arg == "--no-ask-password" ]] && continue
    args+=("$arg")
done
joined="${args[*]}"
case "$joined" in
    "is-active --quiet oscar-continual-backup.timer")
        exit 0
        ;;
    "stop oscar-continual-backup.timer")
        printf 'systemctl:stop:timer\n' >>"$OSCAR_TEST_EVENT_LOG"
        exit 0
        ;;
    "start oscar-continual-backup.timer")
        printf 'systemctl:start:timer\n' >>"$OSCAR_TEST_EVENT_LOG"
        exit 0
        ;;
    "is-active --quiet oscar-continual-backup.service")
        printf 'systemctl:is-active:service\n' >>"$OSCAR_TEST_EVENT_LOG"
        # Type=oneshot services return exit code 3 while ActiveState=activating.
        exit 3
        ;;
    "show -p ActiveState --value oscar-continual-backup.service")
        n=$(cat "$OSCAR_TEST_SHOW_COUNT")
        n=$((n + 1))
        printf '%s\n' "$n" >"$OSCAR_TEST_SHOW_COUNT"
        if ((n <= 2)); then
            printf 'systemctl:show:activating\n' >>"$OSCAR_TEST_EVENT_LOG"
            printf 'activating\n'
        else
            printf 'systemctl:show:inactive\n' >>"$OSCAR_TEST_EVENT_LOG"
            printf 'inactive\n'
        fi
        exit 0
        ;;
    *)
        exit 3
        ;;
esac
EOF
chmod +x "$mock_bin/systemctl"
OSCAR_UPDATE_SKIP_SYSTEMD=0 \
OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR="$fake_systemd_run" \
OSCAR_TEST_EVENT_LOG="$oneshot_log" \
OSCAR_TEST_SHOW_COUNT="$oneshot_count" \
PATH="$mock_bin:$PATH" \
    bash "$active_dir/oscar-update.sh" apply --version 4.0.1 >/dev/null
expected_oneshot_events=$'systemctl:stop:timer\nsystemctl:show:activating\nsystemctl:show:activating\nsystemctl:show:inactive\nsetup:simulated-upgrade\nsystemctl:start:timer'
actual_oneshot_events=$(cat "$oneshot_log")
if [[ $actual_oneshot_events != "$expected_oneshot_events" ]]; then
    printf 'Unexpected Type=oneshot backup wait event order:\nExpected:\n%s\nActual:\n%s\n' \
        "$expected_oneshot_events" "$actual_oneshot_events" >&2
    exit 1
fi

printf 'PASS: oscar-update.sh zero-login discovery, >=4.0.0 floor, SHA-256 verification, USB-NVMe backup precedence, Type=oneshot backup wait, sibling upgrade, stdin preservation, and fail-safe rollback verified.\n'
