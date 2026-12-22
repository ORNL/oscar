#!/usr/bin/env bash
# Deterministic unit & lifecycle integration test for oscar-update.sh (zero-login GitHub
# release discovery, SHA-256 verification, sibling-directory state preservation, and
# automatic fail-safe rollback).
set -Eeuo pipefail

repo_root=$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ -z ${OSCAR_CTL_BIN:-} ]]; then
    _ctl_arch=$(uname -m)
    case "$_ctl_arch" in
        x86_64|amd64) _ctl_arch=amd64 ;;
        aarch64|arm64) _ctl_arch=arm64 ;;
    esac
    _ctl_cand="$repo_root/build/oscar-ctl/bin/oscar-ctl-linux-${_ctl_arch}"
    if [[ -x $_ctl_cand ]]; then
        export OSCAR_CTL_BIN="$_ctl_cand"
    fi
fi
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
cp -f "$repo_root/dist/release/oscar-common.sh" "$pkg_stage/oscar-common.sh"
cp -f "$repo_root/dist/release/oscar-update.sh" "$pkg_stage/oscar-update.sh"
chmod +x "$pkg_stage/oscar-common.sh" "$pkg_stage/oscar-update.sh"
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

# Generate an offline Ed25519 signing keypair for default signed-update verification
openssl genpkey -algorithm ED25519 -out "$tmp_root/release-signing-priv.pem" >/dev/null 2>&1
openssl pkey -in "$tmp_root/release-signing-priv.pem" -pubout -out "$tmp_root/release-signing-pubkey.pem" >/dev/null 2>&1
openssl pkeyutl -sign -inkey "$tmp_root/release-signing-priv.pem" -rawin -in "$serve_dir/oscar-4.0.1.zip" -out "$serve_dir/oscar-4.0.1.zip.sig"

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
openssl pkeyutl -sign -inkey "$tmp_root/release-signing-priv.pem" -rawin -in "$serve_fail_dir/oscar-4.0.2.zip" -out "$serve_fail_dir/oscar-4.0.2.zip.sig"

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
openssl pkeyutl -sign -inkey "$tmp_root/release-signing-priv.pem" -rawin -in "$serve_dev_dir/oscar-4.1.0-dev.1.zip" -out "$serve_dev_dir/oscar-4.1.0-dev.1.zip.sig"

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
cp -f "$repo_root/dist/release/oscar-common.sh" "$active_dir/oscar-common.sh"
cp -f "$repo_root/dist/release/oscar-update.sh" "$active_dir/oscar-update.sh"
chmod +x "$active_dir/oscar-common.sh" "$active_dir/oscar-update.sh"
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

# 3b. Verify browser-triggered bridge fails closed by default without a pinned signing key, then pin the Ed25519 pubkey
cat >"$ctrl_dir/request.json" <<EOF
{"requestId":"req-unsigned-default","action":"upgrade-github","targetVersion":"4.0.1","expectedSha256":"${good_sha}","createBackupFirst":false}
EOF
bash "$active_dir/oscar-update.sh" poll-bridge
grep -Fq '"state": "FAILED"' "$ctrl_dir/status.json"
grep -Fq 'Cryptographic release signature verification failed' "$ctrl_dir/status.json"
[[ ! -d "$tmp_root/deploy/oscar-4.0.1" ]]
# Explicit CLI --allow-unsigned opt-out succeeds without a pinned pubkey
bash "$active_dir/oscar-update.sh" apply --version 4.0.1 --allow-unsigned >/dev/null
[[ -d "$tmp_root/deploy/oscar-4.0.1" ]]
rm -rf "$tmp_root/deploy/oscar-4.0.1"
# Pin Ed25519 pubkey for signed bridge & CLI flows below
cp -f "$tmp_root/release-signing-pubkey.pem" "$active_dir/secrets/release-signing-pubkey.pem"
chmod 0644 "$active_dir/secrets/release-signing-pubkey.pem"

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

# 4b. Verify monotonic downgrade protection from 4.0.1 -> 4.0.0 on the upgraded deployment
cat >"$ctrl_dir/request.json" <<EOF
{"requestId":"req-downgrade-400","action":"upgrade-github","targetVersion":"4.0.0","expectedSha256":"${good_sha}","createBackupFirst":false}
EOF
bash "$tmp_root/deploy/oscar-4.0.1/oscar-update.sh" poll-bridge
grep -Fq '"state": "FAILED"' "$ctrl_dir/status.json"
grep -Fq 'Refusing downgrade' "$ctrl_dir/status.json"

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

# 9. Verify v4.4.0 zero-docker ./host-ipc/update-control, host-ipc state preservation, and post-upgrade pruning
rm -rf "$tmp_root/deploy/oscar-4.0.1"
cat >"$active_dir/.env.example" <<'EOF'
OSCAR_VERSION=4.0.0
OSCAR_KEEP_PRIOR_RELEASES=1
EOF
cat >"$active_dir/compose.yaml" <<'EOF'
services:
  oscar:
    image: oscar:4.0.0
EOF
mkdir -p "$active_dir/host-ipc/update-control" "$active_dir/host-ipc/usb-backup-control"
printf '{"channel":"stable","updatedAt":"2026-12-01T00:00:00Z"}\n' >"$active_dir/host-ipc/update-control/channel.json"
printf '{"schemaVersion":1,"verifiedAt":"2026-12-01T00:00:00Z","passed":true,"snapshotId":"snap-1","message":"OK"}\n' >"$active_dir/host-ipc/usb-backup-control/last-verify.json"

# Seed two superseded OSCAR release dirs, a protected storage dir, and an unrelated sibling dir
for old_ver in 3.12.0 3.12.1; do
    old_dir="$tmp_root/deploy/oscar-${old_ver}"
    mkdir -p "$old_dir"
    printf 'OSCAR_VERSION=%s\n' "$old_ver" >"$old_dir/.env"
    printf 'OSCAR_VERSION=%s\n' "$old_ver" >"$old_dir/.env.example"
    printf 'services:\n  oscar:\n    image: oscar:%s\n' "$old_ver" >"$old_dir/compose.yaml"
    printf '#!/usr/bin/env bash\nexit 0\n' >"$old_dir/oscar-setup.sh"
    chmod +x "$old_dir/oscar-setup.sh"
done
touch -d '2026-01-01T00:00:00Z' "$tmp_root/deploy/oscar-3.12.0"
touch -d '2026-06-01T00:00:00Z' "$tmp_root/deploy/oscar-3.12.1"
mkdir -p "$tmp_root/deploy/oscar-storage/archive" "$tmp_root/deploy/other-unrelated"
printf 'keep-archive\n' >"$tmp_root/deploy/oscar-storage/archive/sentinel.txt"
printf 'keep-other\n' >"$tmp_root/deploy/other-unrelated/sentinel.txt"
printf 'OSCAR_ARCHIVE_DIR=%s\nOSCAR_KEEP_PRIOR_RELEASES=1\n' "$tmp_root/deploy/oscar-storage/archive" >>"$active_dir/.env"

# Verify zero-docker resolution of ./host-ipc/update-control when OSCAR_UPDATE_CONTROL_DIR is unset
nodocker_bin="$tmp_root/no-docker-bin"
mkdir -p "$nodocker_bin"
cat >"$nodocker_bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'ERROR: docker should never be called when ./host-ipc/update-control exists\n' >&2
exit 99
EOF
chmod +x "$nodocker_bin/docker"
ipc_channel=$(env -u OSCAR_UPDATE_CONTROL_DIR PATH="$nodocker_bin:$PATH" bash "$active_dir/oscar-update.sh" channel)
[[ $ipc_channel == "stable" ]] || { echo "Zero-docker host-ipc channel lookup failed: $ipc_channel" >&2; exit 1; }

# Mock docker to verify post-upgrade image, dangling-layer, and orphaned USB stage volume pruning
prune_bin="$tmp_root/prune-mock-bin"
prune_log="$tmp_root/prune-docker.log"
mkdir -p "$prune_bin"
: >"$prune_log"
old_vol_ts=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=48)).strftime("%Y-%m-%dT%H:%M:%SZ"))')
new_vol_ts=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%SZ"))')
cat >"$prune_bin/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf 'docker %s\n' "\$*" >>"$prune_log"
case "\${1:-} \${2:-}" in
    "ps -a")
        if [[ \$* == *"volume=oscar_usb_pgstage_attached"* ]]; then
            printf 'ctr-attached-123\n'
        elif [[ \$* == *"--format {{.Image}}"* ]]; then
            printf 'oscar:4.0.1\npostgres:custom\nnginx/nginx-unprivileged:1.30.8-alpine\n'
        fi
        ;;
    "compose --project-name")
        printf 'oscar:4.0.1\noscar-postgis:4.0.1\nnginx/nginx-unprivileged:1.30.8-alpine\n'
        ;;
    "image inspect")
        img=\${*: -1}
        case "\$img" in
            oscar:4.0.1) printf 'sha256:id-oscar-401\n' ;;
            oscar:4.0.0) printf 'sha256:id-oscar-400\n' ;;
            oscar-postgis:4.0.1) printf 'sha256:id-pg-401\n' ;;
            oscar-postgis:4.0.0) printf 'sha256:id-pg-400\n' ;;
            oscar-gateway:4.0.1) printf 'sha256:id-gw-401\n' ;;
            oscar-gateway:4.0.0) printf 'sha256:id-gw-400\n' ;;
            oscar-tunnel:4.0.1) printf 'sha256:id-tun-401\n' ;;
            oscar-tunnel:4.0.0) printf 'sha256:id-tun-400\n' ;;
            oscar-academy-proxy:4.0.1) printf 'sha256:id-acad-401\n' ;;
            oscar-academy-proxy:4.0.0) printf 'sha256:id-acad-400\n' ;;
            nginx/nginx-unprivileged:1.30.8-alpine) printf 'sha256:id-nginx-1308\n' ;;
            postgres:custom) printf 'sha256:id-thirdparty\n' ;;
            *) exit 1 ;;
        esac
        ;;
    "image ls")
        if [[ \$* == *'{{.Repository}}:{{.Tag}}'* ]]; then
            cat <<'IMGS'
oscar:4.0.1
oscar:4.0.0
oscar:3.12.0
oscar-postgis:3.12.0
ghcr.io/ornl/oscar-postgis:3.12.0
oscar-gateway:3.12.0
oscar-tunnel:4.0.1
oscar-tunnel:4.0.0
oscar-tunnel:3.12.0
oscar-academy-proxy:4.0.1
oscar-academy-proxy:4.0.0
oscar-academy-proxy:3.12.0
oscar-rpm-proxy:3.12.0
oscar-sandbox:3.12.0
nginx/nginx-unprivileged:1.30.8-alpine
nginx/nginx-unprivileged:1.30.7-alpine
oscar:baseline-pre-test
thirdparty/app:1.0.0
IMGS
        else
            cat <<'IMGS'
oscar|4.0.1|sha256:id-oscar-401
oscar|4.0.0|sha256:id-oscar-400
oscar|3.12.0|sha256:id-oscar-3120
oscar-postgis|3.12.0|sha256:id-pg-3120
ghcr.io/ornl/oscar-postgis|3.12.0|sha256:id-ghcr-pg-3120
oscar-gateway|3.12.0|sha256:id-gw-3120
oscar-tunnel|4.0.1|sha256:id-tun-401
oscar-tunnel|4.0.0|sha256:id-tun-400
oscar-tunnel|3.12.0|sha256:id-tun-3120
oscar-academy-proxy|4.0.1|sha256:id-acad-401
oscar-academy-proxy|4.0.0|sha256:id-acad-400
oscar-academy-proxy|3.12.0|sha256:id-acad-3120
oscar-rpm-proxy|3.12.0|sha256:id-rpm-3120
oscar-sandbox|3.12.0|sha256:id-sb-3120
nginx/nginx-unprivileged|1.30.8-alpine|sha256:id-nginx-1308
nginx/nginx-unprivileged|1.30.7-alpine|sha256:id-nginx-1307
oscar|baseline-pre-test|sha256:id-baseline
thirdparty/app|1.0.0|sha256:id-unrelated
IMGS
        fi
        ;;
    "image rm"|"image prune"|"builder prune"|"run --rm")
        exit 0
        ;;
    "volume ls")
        cat <<'VOLS'
oscar_oscar_state
oscar_usb_pgstage_old_orphan
oscar_usb_pgstage_recent
oscar_usb_pgstage_attached
VOLS
        ;;
    "volume inspect")
        vol=\${*: -1}
        case "\$vol" in
            oscar_usb_pgstage_old_orphan) printf '%s\n' "$old_vol_ts" ;;
            oscar_usb_pgstage_recent) printf '%s\n' "$new_vol_ts" ;;
            oscar_usb_pgstage_attached) printf '%s\n' "$old_vol_ts" ;;
        esac
        ;;
    "volume rm")
        exit 0
        ;;
esac
EOF
chmod +x "$prune_bin/docker"

# Also restore active_dir/oscar-setup.sh to a clean passing stub (section 6 replaced it)
cat >"$active_dir/oscar-setup.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$active_dir/oscar-setup.sh"

OSCAR_UPDATE_ENABLE_DOCKER_PRUNE=1 \
PATH="$prune_bin:$PATH" \
    bash "$active_dir/oscar-update.sh" apply --version 4.0.1 >/dev/null

# Verify host-ipc state preserved in target release
[[ -f "$tmp_root/deploy/oscar-4.0.1/host-ipc/update-control/channel.json" ]] || { echo "host-ipc channel.json not preserved" >&2; exit 1; }
[[ -f "$tmp_root/deploy/oscar-4.0.1/host-ipc/usb-backup-control/last-verify.json" ]] || { echo "host-ipc last-verify.json not preserved" >&2; exit 1; }
# Verify active (4.0.1) + 1 prior rollback (4.0.0) kept; older 3.12.0 & 3.12.1 pruned; storage & unrelated untouched
[[ -d "$tmp_root/deploy/oscar-4.0.1" ]] || { echo "Active release 4.0.1 missing!" >&2; exit 1; }
[[ -d "$tmp_root/deploy/oscar-4.0.0" ]] || { echo "Prior rollback release 4.0.0 was wrongly pruned!" >&2; exit 1; }
[[ ! -e "$tmp_root/deploy/oscar-3.12.0" ]] || { echo "Superseded oscar-3.12.0 was not pruned!" >&2; exit 1; }
[[ ! -e "$tmp_root/deploy/oscar-3.12.1" ]] || { echo "Superseded oscar-3.12.1 was not pruned!" >&2; exit 1; }
[[ -f "$tmp_root/deploy/oscar-storage/archive/sentinel.txt" ]] || { echo "Protected oscar-storage was touched!" >&2; exit 1; }
[[ -f "$tmp_root/deploy/other-unrelated/sentinel.txt" ]] || { echo "Unrelated sibling dir was touched!" >&2; exit 1; }
# Verify Docker image/dangling/orphan-volume prune calls
grep -Fq 'docker image rm oscar:3.12.0' "$prune_log" || { echo "Expected oscar:3.12.0 to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm oscar-postgis:3.12.0' "$prune_log" || { echo "Expected oscar-postgis:3.12.0 to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm ghcr.io/ornl/oscar-postgis:3.12.0' "$prune_log" || { echo "Expected ghcr.io/ornl/oscar-postgis:3.12.0 to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm nginx/nginx-unprivileged:1.30.7-alpine' "$prune_log" || { echo "Expected stale nginx/nginx-unprivileged:1.30.7-alpine to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm oscar-gateway:3.12.0' "$prune_log" || { echo "Expected oscar-gateway:3.12.0 to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm oscar-tunnel:3.12.0' "$prune_log" || { echo "Expected oscar-tunnel:3.12.0 to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm oscar-academy-proxy:3.12.0' "$prune_log" || { echo "Expected oscar-academy-proxy:3.12.0 to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm oscar-rpm-proxy:3.12.0' "$prune_log" || { echo "Expected oscar-rpm-proxy:3.12.0 to be pruned" >&2; exit 1; }
grep -Fq 'docker image rm oscar-sandbox:3.12.0' "$prune_log" || { echo "Expected oscar-sandbox:3.12.0 to be pruned" >&2; exit 1; }
if grep -Eq 'docker image rm (oscar:4\.0\.1|oscar:4\.0\.0|oscar-tunnel:4\.0\.1|oscar-tunnel:4\.0\.0|oscar-academy-proxy:4\.0\.1|oscar-academy-proxy:4\.0\.0|nginx/nginx-unprivileged:1\.30\.8-alpine|oscar:baseline-pre-test|thirdparty/app:1\.0\.0)' "$prune_log"; then
    echo "Protected active/rollback/baseline/third-party image was wrongly pruned!" >&2
    cat "$prune_log" >&2
    exit 1
fi
grep -Fq 'docker image prune --force --filter dangling=true' "$prune_log" || { echo "Missing immediate dangling image prune" >&2; exit 1; }
grep -Fq 'docker builder prune --force --filter until=24h' "$prune_log" || { echo "Missing >24h Docker BuildKit cache prune" >&2; exit 1; }
grep -Fq 'docker builder prune --force --reserved-space 4GB' "$prune_log" || { echo "Missing 4GB-capped Docker BuildKit cache prune" >&2; exit 1; }
grep -Fq 'docker volume rm oscar_usb_pgstage_old_orphan' "$prune_log" || { echo "Expected >24h orphan USB stage volume to be pruned" >&2; exit 1; }
if grep -Eq 'docker volume rm (oscar_oscar_state|oscar_usb_pgstage_recent|oscar_usb_pgstage_attached)' "$prune_log"; then
    echo "Protected or <24h/attached volume was wrongly pruned!" >&2
    cat "$prune_log" >&2
    exit 1
fi

# 10. Verify direct CLI prune-after-upgrade subcommand (invoked by oscar-setup.sh upgrade)
: >"$prune_log"
OSCAR_UPDATE_ENABLE_DOCKER_PRUNE=1 \
PATH="$prune_bin:$PATH" \
    bash "$tmp_root/deploy/oscar-4.0.1/oscar-update.sh" prune-after-upgrade >/dev/null
grep -Fq 'docker image rm oscar-tunnel:3.12.0' "$prune_log" || { echo "Direct prune-after-upgrade did not prune oscar-tunnel:3.12.0" >&2; exit 1; }
if grep -Eq 'docker image rm (oscar:4\.0\.1|oscar:4\.0\.0|oscar-tunnel:4\.0\.1|oscar-tunnel:4\.0\.0|oscar:baseline-pre-test)' "$prune_log"; then
    echo "Direct prune-after-upgrade wrongly pruned protected image!" >&2
    cat "$prune_log" >&2
    exit 1
fi

# 11. P3 #5 slim-shim parity: disable-ui-bridge honors OSCAR_UPDATE_SKIP_SYSTEMD=1, and
#     enable-ui-bridge passes --preserve-terminal ONLY for install-agent (matching oscar-update.ps1)
shim_stage="$tmp_root/shim-parity"
shim_sysd="$tmp_root/shim-systemd"
shim_run="$tmp_root/shim-systemd-run"
shim_bin="$tmp_root/shim-bin"
shim_log="$tmp_root/shim-ctl.log"
mkdir -p "$shim_stage/host-ipc/update-control" "$shim_sysd" "$shim_run" "$shim_bin"
cp "$repo_root/dist/release/oscar-update.sh" "$shim_stage/oscar-update.sh"
cp "$repo_root/dist/release/oscar-common.sh" "$shim_stage/oscar-common.sh"
chmod +x "$shim_stage/oscar-update.sh"
cat > "$shim_bin/fake-oscar-ctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$shim_log"
EOF
cat > "$shim_bin/systemctl" <<EOF
#!/usr/bin/env bash
printf 'SYSTEMCTL %s\n' "\$*" >> "$shim_log"
EOF
chmod +x "$shim_bin/fake-oscar-ctl" "$shim_bin/systemctl"

# 11a. disable-ui-bridge with OSCAR_UPDATE_SKIP_SYSTEMD=1 removes unit files without invoking systemctl
touch "$shim_sysd/oscar-update-agent.service" "$shim_sysd/oscar-update-agent.path" "$shim_sysd/oscar-update-agent.timer"
: > "$shim_log"
OSCAR_UPDATE_ALLOW_NONROOT=1 \
OSCAR_UPDATE_SKIP_SYSTEMD=1 \
OSCAR_UPDATE_SYSTEMD_DIR="$shim_sysd" \
OSCAR_CTL_BIN="$shim_bin/fake-oscar-ctl" \
PATH="$shim_bin:$PATH" \
    bash "$shim_stage/oscar-update.sh" disable-ui-bridge >/dev/null
[[ ! -e "$shim_sysd/oscar-update-agent.service" && ! -e "$shim_sysd/oscar-update-agent.path" && ! -e "$shim_sysd/oscar-update-agent.timer" ]] || { echo "disable-ui-bridge did not clean systemd files under SKIP_SYSTEMD=1" >&2; exit 1; }
if grep -Fq 'SYSTEMCTL ' "$shim_log"; then
    echo "disable-ui-bridge invoked systemctl despite OSCAR_UPDATE_SKIP_SYSTEMD=1" >&2
    cat "$shim_log" >&2
    exit 1
fi

# 11b. Direct enable-ui-bridge must NOT pass --preserve-terminal; install-agent MUST pass --preserve-terminal
: > "$shim_log"
OSCAR_UPDATE_ALLOW_NONROOT=1 \
OSCAR_UPDATE_SKIP_SYSTEMD=0 \
OSCAR_UPDATE_SYSTEMD_DIR="$shim_sysd" \
OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR="$shim_run" \
OSCAR_UPDATE_LOCK_DIR="$tmp_root/shim-lock" \
OSCAR_CTL_BIN="$shim_bin/fake-oscar-ctl" \
PATH="$shim_bin:$PATH" \
    bash "$shim_stage/oscar-update.sh" enable-ui-bridge >/dev/null
grep -Fq 'update write-idle-status' "$shim_log" || { echo "enable-ui-bridge did not invoke write-idle-status" >&2; exit 1; }
if grep -Fq -- '--preserve-terminal' "$shim_log"; then
    echo "direct enable-ui-bridge must not pass --preserve-terminal" >&2
    cat "$shim_log" >&2
    exit 1
fi

: > "$shim_log"
OSCAR_UPDATE_ALLOW_NONROOT=1 \
OSCAR_UPDATE_SKIP_SYSTEMD=0 \
OSCAR_UPDATE_SYSTEMD_DIR="$shim_sysd" \
OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR="$shim_run" \
OSCAR_UPDATE_LOCK_DIR="$tmp_root/shim-lock" \
OSCAR_CTL_BIN="$shim_bin/fake-oscar-ctl" \
PATH="$shim_bin:$PATH" \
    bash "$shim_stage/oscar-update.sh" install-agent >/dev/null
grep -Fq -- '--preserve-terminal' "$shim_log" || { echo "install-agent did not pass --preserve-terminal" >&2; cat "$shim_log" >&2; exit 1; }

printf 'PASS: oscar-update.sh zero-login discovery, >=4.0.0 floor, SHA-256 verification, USB-NVMe backup precedence, Type=oneshot backup wait, sibling upgrade, host-ipc preservation, post-upgrade pruning, stdin preservation, and fail-safe rollback verified.\n'
