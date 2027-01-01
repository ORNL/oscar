#!/usr/bin/env bash
# Automated security, schema, and end-to-end tests for OSCAR v4.2.0
# Detached Host-Agent Admin Bridge (ORNL/oscar#177)
set -Eeuo pipefail

repo_root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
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
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-host-admin-test.XXXXXX")
cleanup() {
    local rc=$?
    set +e
    trap '' HUP INT TERM
    rm -rf -- "$work_dir"
    return "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf '  [OK] %s\n' "$*"; }

echo "=== OSCAR Detached Host-Agent Admin Bridge Test Suite ==="

# 1. Syntax checks, zero container daemon socket references, and PowerShell 5.1 parity checks
bash -n "$repo_root/dist/release/oscar-host-admin.sh"
bash -n "$repo_root/dist/release/oscar-setup.sh"
bash -n "$repo_root/dist/release/oscar.sh"
[[ -x "$repo_root/dist/release/oscar-host-admin.sh" ]] || fail "dist/release/oscar-host-admin.sh must be executable (0755)"

forbidden_sock="docker"".sock"
for checked in \
    "$repo_root/dist/release/oscar-host-admin.sh" \
    "$repo_root/dist/release/oscar-host-admin.ps1" \
    "$repo_root/dist/release/compose.yaml"; do
    if grep -Fq "$forbidden_sock" "$checked"; then
        fail "Forbidden container socket reference found in $checked"
    fi
done

python3 - \
    "$repo_root/dist/release/oscar-host-admin.sh" \
    "$repo_root/dist/release/oscar-host-admin.ps1" \
    "$repo_root/dist/release/oscar-setup.ps1" \
    "$repo_root/dist/release/oscar.bat" \
    "$repo_root/oscar-ctl/pkg/hostadmin" <<'PY' || fail "Static PowerShell 5.1 / parity verification failed"
import pathlib, re, sys

sh_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
ps1_text = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
setup_ps1_text = pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
bat_raw = pathlib.Path(sys.argv[4]).read_bytes()
go_dir = pathlib.Path(sys.argv[5])
go_types = (go_dir / "types.go").read_text(encoding="utf-8")
go_broker = (go_dir / "broker.go").read_text(encoding="utf-8")
go_unix = (go_dir / "io_unix.go").read_text(encoding="utf-8")
go_win = (go_dir / "io_windows.go").read_text(encoding="utf-8")

# PS 5.1 compatibility checks on slim OS-service-installer shim
assert "#Requires -Version 5.1" in ps1_text, "Missing #Requires -Version 5.1"
assert "Set-StrictMode -Version 2.0" in ps1_text, "Missing Set-StrictMode -Version 2.0"
assert "cmd.exe /c" not in ps1_text, "oscar-host-admin.ps1 must never invoke cmd.exe /c"
assert "-AsHashtable" not in ps1_text, "ConvertFrom-Json -AsHashtable is not supported in PS 5.1"
assert "OSCAR-HostAdminAgent" in ps1_text, "Missing Windows Scheduled Task OSCAR-HostAdminAgent"
assert "Invoke-HostAdminCtl" in ps1_text and "Resolve-OscarCtlBinary" in ps1_text, "Slim oscar-host-admin.ps1 missing oscar-ctl delegation"
assert "oscar_require_ctl_bin" in sh_text, "Slim oscar-host-admin.sh missing oscar_require_ctl_bin delegation"
assert "OSCAR-HostAdminAgent" in setup_ps1_text, "oscar-setup.ps1 missing OSCAR-HostAdminAgent cleanup"
assert "'host-admin'" in setup_ps1_text, "oscar-setup.ps1 missing host-admin dispatch"
assert b"\r\n" in bat_raw and b'goto host_admin\r\n' in bat_raw, "oscar.bat missing CRLF host-admin dispatch"

# Go broker heartbeat refresh & per-action timeout invariants (Linux + Windows)
for token in [
    "func ActionTimeout(",
    'case "archive-verify":',
    "return 1800 * time.Second",
    "HeartbeatInterval(",
    "OnHeartbeat:",
    "ExitCode: 124",
]:
    assert token in (go_types + "\n" + go_broker + "\n" + (go_dir / "executor.go").read_text(encoding="utf-8")), \
        f"Go hostadmin missing required heartbeat/timeout token: {token}"

for token in ["Setpgid: true", "killProcessGroupUnix"]:
    assert token in go_unix, f"Go hostadmin io_unix.go missing process-group kill token: {token}"

for token in ["taskkill.exe", "killProcessTreeWindows", '"/T", "/F", "/PID"', "cmd.Stdin = nil"]:
    assert token in go_win, f"Go hostadmin io_windows.go missing Windows process-tree kill token: {token}"

# Exact 19-action cross-platform parity & OS-scoped lists in Go hostadmin/types.go
expected_19 = [
    "ups-status", "ups-configure", "ups-disable", "ups-dry-run",
    "tls-refresh",
    "archive-status", "archive-verify", "archive-hold-list", "archive-hold-create", "archive-hold-release",
    "host-check", "host-health-refresh", "container-logs", "discover-devices",
    "remote-access-status", "remote-access-enroll",
    "rpm-proxy-status", "rpm-proxy-restart", "rpm-proxy-stop",
]
shared_block = go_types.split("var SharedActions", 1)[1].split("}", 1)[0]
linux_block = go_types.split("var LinuxOnlyActions", 1)[1].split("}", 1)[0]
win_block = go_types.split("var WindowsOnlyActions", 1)[1].split("}", 1)[0]
for act in expected_19:
    assert f'"{act}"' in shared_block, f"Action missing in Go SharedActions: {act}"
assert '"wsl-vhdx-compact"' in win_block, "Windows-only action wsl-vhdx-compact missing in Go WindowsOnlyActions"
assert '"wsl-vhdx-compact"' not in linux_block and '"wsl-vhdx-compact"' not in shared_block, \
    "wsl-vhdx-compact must be Windows-only"

# Verify balanced braces/parens outside strings/comments in PowerShell script (basic static check)
stripped = re.sub(r"<#[\s\S]*?#>", "", ps1_text)
depth_brace = 0
depth_paren = 0
in_sq = False
in_dq = False
in_here_sq = False
in_here_dq = False
for line in stripped.splitlines():
    if in_here_sq:
        if line.startswith("'@"):
            in_here_sq = False
        continue
    if in_here_dq:
        if line.startswith('"@'):
            in_here_dq = False
        continue
    s = line.strip()
    if s.endswith("@'") and not s.startswith("#"):
        in_here_sq = True
        continue
    if s.endswith('@"') and not s.startswith("#"):
        in_here_dq = True
        continue
    i = 0
    while i < len(line):
        ch = line[i]
        if not in_sq and not in_dq and ch == "#":
            break
        if in_sq:
            if ch == "'":
                if i + 1 < len(line) and line[i + 1] == "'":
                    i += 2
                    continue
                in_sq = False
        elif in_dq:
            if ch == "`" and i + 1 < len(line):
                i += 2
                continue
            if ch == '"':
                in_dq = False
        else:
            if ch == "'":
                in_sq = True
            elif ch == '"':
                in_dq = True
            elif ch == "{":
                depth_brace += 1
            elif ch == "}":
                depth_brace -= 1
            elif ch == "(":
                depth_paren += 1
            elif ch == ")":
                depth_paren -= 1
        i += 1
assert depth_brace == 0, f"Unbalanced braces in oscar-host-admin.ps1: {depth_brace}"
assert depth_paren == 0, f"Unbalanced parens in oscar-host-admin.ps1: {depth_paren}"
PY
pass "Syntax, zero-docker-socket, 19-action parity, and PowerShell 5.1 static checks passed"

# 2. Build isolated release fixture with stubbed host scripts + mock docker
rel_dir="$work_dir/release"
ctrl_dir="$work_dir/control/host-admin-control"
systemd_dir="$work_dir/systemd"
mock_bin="$work_dir/mock-bin"
lock_file="$work_dir/host-admin.lock"
inv_log="$work_dir/invocations.log"
mkdir -p "$rel_dir" "$systemd_dir" "$mock_bin"
: > "$inv_log"

cp "$repo_root/dist/release/oscar-common.sh" "$rel_dir/oscar-common.sh"
cp "$repo_root/dist/release/oscar-host-admin.sh" "$rel_dir/oscar-host-admin.sh"
cp "$repo_root/dist/release/oscar.sh" "$rel_dir/oscar.sh"
chmod 0755 "$rel_dir/oscar-common.sh" "$rel_dir/oscar-host-admin.sh" "$rel_dir/oscar.sh"

mkdir -p "$rel_dir/ups" "$rel_dir/tls" "$rel_dir/secrets" "$rel_dir/docker/tunnel"
cat >"$rel_dir/ups/status.json" <<'EOF'
{"schemaVersion":1,"configured":true,"driver":"nut","upsName":"ups1@localhost","model":"Test UPS","status":"ONLINE","rawStatus":"OL","onBattery":false,"lowBattery":false,"replaceBattery":false,"overload":false,"shutdownInProgress":false,"batteryChargePct":100,"batteryRuntimeSeconds":3600,"loadPct":10,"inputVoltage":120.0,"shutdownPolicy":{"autoShutdownEnabled":true,"minBatteryPct":20,"minRuntimeSeconds":300,"powerOffHost":false},"updatedAt":"2026-12-05T15:00:00Z","message":"UPS online."}
EOF
printf 'dummy-admin-pw-123456\n' >"$rel_dir/secrets/oscar-admin-password.txt"
printf 'dummy-db-pw-123456\n' >"$rel_dir/secrets/oscar-db-password.txt"
printf 'dummy-pg-pw-123456\n' >"$rel_dir/secrets/postgres-bootstrap-password.txt"
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj '/CN=oscar-lab.local' \
    -keyout "$rel_dir/tls/server.key" -out "$rel_dir/tls/server.crt" >/dev/null 2>&1
chmod 0644 "$rel_dir/tls/server.crt"
chmod 0600 "$rel_dir/tls/server.key"
cat >"$rel_dir/.env" <<EOF
OSCAR_VERSION=4.2.0-test
OSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555
OSCAR_HOSTNAME=oscar-lab.local
OSCAR_HTTPS_PORT=443
OSCAR_TIMEZONE=UTC
OSCAR_ARCHIVE_DIR=$work_dir/archive
OSCAR_BACKUP_MODE=disabled
OSCAR_SECRETS_DIR=./secrets
OSCAR_TLS_DIR=./tls
EOF
cat >"$rel_dir/compose.yaml" <<'EOF'
services: {}
EOF
cat >"$rel_dir/compose.tunnel.yaml" <<'EOF'
services:
  tunnel:
    image: oscar-tunnel:4.2.0-test
EOF
printf 'FROM scratch\n' >"$rel_dir/docker/tunnel/Dockerfile"

# Helper stub creator
cat >"$rel_dir/oscar-ups.sh" <<EOF
#!/usr/bin/env bash
printf 'oscar-ups.sh|%s\n' "\$*" >> "$inv_log"
case "\${1:-}" in
    status) printf 'UPS monitoring: ONLINE (driver=nut, ups=ups1@localhost)\n' ;;
    configure)
        if [[ \${2:-} == "--disable" ]]; then
            printf 'UPS monitoring disabled.\n'
        else
            printf 'UPS monitoring configured (%s).\n' "\$*"
        fi
        ;;
    shutdown)
        [[ \${2:-} == "--dry-run" ]] || { printf 'ERROR: refusing live shutdown in test\n' >&2; exit 99; }
        printf '[DRY-RUN] Controlled shutdown plan verified.\n'
        ;;
    *) exit 1 ;;
esac
EOF

cat >"$rel_dir/oscar-setup.sh" <<EOF
#!/usr/bin/env bash
if [[ \${1:-} == "host-admin" ]]; then
    shift
    exec bash "$rel_dir/oscar-host-admin.sh" "\$@"
fi
printf 'oscar-setup.sh|%s\n' "\$*" >> "$inv_log"
case "\${1:-}" in
    refresh-tls)
        printf 'TLS certificate refreshed cleanly.\n'
        ;;
    archive)
        case "\${2:-}" in
            status)
                if [[ \${OSCAR_TEST_ARCHIVE_MODE:-} == slow ]]; then
                    printf 'Slow archive status running...\n'
                    sleep 4
                    printf 'Archive status: 12 sealed generations, 0 active holds (slow).\n'
                elif [[ \${OSCAR_TEST_ARCHIVE_MODE:-} == hang ]]; then
                    printf 'Simulated hung archive status...\n'
                    sleep 60
                else
                    printf 'Archive status: 12 sealed generations, 0 active holds.\n'
                fi
                ;;
            verify) printf 'Archive verification passed: 12/12 checksums verified.\n' ;;
            hold)
                case "\${3:-}" in
                    list) printf 'No active retention holds.\n' ;;
                    create) printf 'Retention hold created: 11111111-2222-4333-8444-555555555555 (store=obs_table, id-scope=1, resolution=GENERATION_EXACT)\n' ;;
                    release) printf 'Retention hold released: 11111111-2222-4333-8444-555555555555\n' ;;
                    *) exit 1 ;;
                esac
                ;;
            *) exit 1 ;;
        esac
        ;;
    host-check)
        cat <<'CHK'
OSCAR Ubuntu Host Readiness Audit
=================================
[ PASS ] os-version                  Ubuntu 24.04 LTS x86_64 detected.
[ PASS ] docker-engine               Docker Engine + Compose ready.
[ WARN ] time-sync                   NTP drift elevated.
[ PASS ] lvm-root-capacity           Storage capacity healthy (180 GiB free).

Summary: 3 PASS, 1 WARN, 0 FAIL
CHK
        ;;
    discover-devices)
        printf '192.0.2.51  00:11:22:33:44:55  ports=[1601]  Rapiscan / Aspect RPM Controller\n'
        ;;
    *) exit 1 ;;
esac
EOF

cat >"$rel_dir/oscar-host-health.sh" <<EOF
#!/usr/bin/env bash
printf 'oscar-host-health.sh|%s\n' "\$*" >> "$inv_log"
case "\${1:-}" in
    install) printf 'Host health timer installed.\n' ;;
    snapshot) printf 'Host health snapshot refreshed.\n' ;;
    status) printf 'Host health status: HEALTHY (cpu=12%%, disk=31%%)\n' ;;
    *) exit 1 ;;
esac
EOF

cat >"$rel_dir/oscar-rpm-proxy.sh" <<EOF
#!/usr/bin/env bash
printf 'oscar-rpm-proxy.sh|%s\n' "\$*" >> "$inv_log"
printf 'RPM Edge Proxy %s OK\n' "\${1:-status}"
EOF

cat >"$mock_bin/docker" <<EOF
#!/usr/bin/env bash
printf 'docker|%s\n' "\$*" >> "$inv_log"
case "\${1:-}" in
    info|build|rm|stop)
        exit 0
        ;;
    image)
        exit 0
        ;;
    ps)
        exit 0
        ;;
    compose)
        if [[ "\$*" == *"--tail 199"* ]]; then
            python3 -c 'for i in range(1800): print(f"2026-12-05T15:00:00Z line={i} " + "A"*90)'
            exit 0
        fi
        if [[ "\$*" == *" logs "* ]]; then
            cat <<'LOGS'
2026-12-05T15:00:00Z INFO oscar startup ok
2026-12-05T15:00:01Z WARN Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.SuperSecretJwtPayload.Signature123
2026-12-05T15:00:02Z WARN Authorization: Basic YWRtaW46U3VwZXJTZWNyZXRQYXNz
2026-12-05T15:00:03Z DEBUG jdbc url=postgresql://oscar_app:DbSecret999@postgres:5432/gis password=MyPlainPassword42 secret="TopSecretValue!" token=tok_live_abc123456 api_key=ak_live_999888
2026-12-05T15:00:04Z DEBUG rtsp://admin:CameraSecret77@192.0.2.50:554/stream1
-----BEGIN RSA PRIVATE KEY-----
MIIEowIBAAKCAQEAtestPrivateKeyMaterialShouldNeverLeak1234567890
-----END RSA PRIVATE KEY-----
2026-12-05T15:00:05Z INFO ready
LOGS
            exit 0
        fi
        exit 0
        ;;
esac
exit 0
EOF

chmod 0755 "$rel_dir"/oscar-*.sh "$mock_bin/docker"

run_ha() {
    PATH="$mock_bin:$PATH" \
    OSCAR_HOST_ADMIN_ALLOW_NONROOT=1 \
    OSCAR_HOST_ADMIN_CONTROL_DIR="$ctrl_dir" \
    OSCAR_HOST_ADMIN_SYSTEMD_DIR="$systemd_dir" \
    OSCAR_HOST_ADMIN_SKIP_SYSTEMD=1 \
    OSCAR_HOST_ADMIN_LOCK_FILE="$lock_file" \
    OSCAR_HOST_HEALTH_ALLOW_NONROOT=1 \
    OSCAR_HOST_HEALTH_SKIP_SYSTEMD=1 \
    OSCAR_LIFECYCLE_ALLOW_NONROOT=1 \
    bash "$rel_dir/oscar-host-admin.sh" "$@"
}

enqueue_req() {
    local json_payload=$1
    printf '%s\n' "$json_payload" > "$ctrl_dir/request.json.tmp"
    mv -f "$ctrl_dir/request.json.tmp" "$ctrl_dir/request.json"
}

assert_result() {
    local req_id=$1 expected_state=$2 py_expr=${3:-True}
    python3 - "$ctrl_dir/results/${req_id}.json" "$expected_state" "$py_expr" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
assert p.is_file() and not p.is_symlink(), f"Result file missing: {p}"
d = json.loads(p.read_text(encoding="utf-8"))
assert d["schemaVersion"] == 1
assert d["state"] == sys.argv[2], f"Expected state {sys.argv[2]}, got {d['state']}: {d}"
assert eval(sys.argv[3], {"d": d}), f"Assertion failed ({sys.argv[3]}) for {d}"
PY
}

# 3. install-agent + heartbeat & status.json schema + unit file verification
run_ha install-agent >/dev/null
[[ -f "$systemd_dir/oscar-host-admin-agent.service" ]] || fail "Missing systemd service file"
[[ -f "$systemd_dir/oscar-host-admin-agent.timer" ]] || fail "Missing systemd timer file"
grep -Fq "OnUnitActiveSec=5s" "$systemd_dir/oscar-host-admin-agent.timer" || fail "Timer missing OnUnitActiveSec=5s"
grep -Fq "AccuracySec=1s" "$systemd_dir/oscar-host-admin-agent.timer" || fail "Timer missing AccuracySec=1s"
grep -Fq "TimeoutStartSec=7200" "$systemd_dir/oscar-host-admin-agent.service" || fail "Service missing TimeoutStartSec=7200 (> 6300s max host-admin action budget)"
grep -Fq "process-once" "$systemd_dir/oscar-host-admin-agent.service" || fail "Service missing process-once ExecStart"

python3 - "$ctrl_dir" <<'PY' || fail "Heartbeat status.json schema or permissions invalid"
import json, os, pathlib, stat, sys
ctrl = pathlib.Path(sys.argv[1])
assert (stat.S_IMODE(os.stat(ctrl).st_mode) & 0o777) == 0o755
assert (stat.S_IMODE(os.stat(ctrl / "results").st_mode) & 0o777) == 0o755
assert (stat.S_IMODE(os.stat(ctrl / "secrets").st_mode) & 0o777) == 0o700
st_path = ctrl / "status.json"
assert (stat.S_IMODE(os.stat(st_path).st_mode) & 0o777) == 0o644
d = json.loads(st_path.read_text(encoding="utf-8"))
assert d["schemaVersion"] == 1
assert d["agentActive"] is True
assert d["hostOs"] == "linux"
assert d["hostArch"] in ("x86_64", "arm64") or len(d["hostArch"]) > 0
assert d["oscarVersion"] == "4.2.0-test"
assert d["lastHeartbeatUtc"].endswith("Z")
assert d["busy"] is False
assert d["activeRequestId"] is None
assert d["activeAction"] is None
assert len(d["supportedActions"]) == 22
assert "os-patch-check" in d["supportedActions"]
assert "os-patch-apply" in d["supportedActions"]
assert "os-patch-export-manifest" in d["supportedActions"]
assert isinstance(d["recentTasks"], list)
assert isinstance(d["latestByAction"], dict)
PY
pass "install-agent creates 5s systemd timer/service and publishes valid status.json with strict permissions"

# Check oscar.sh host-admin dispatch
status_cli=$(PATH="$mock_bin:$PATH" OSCAR_HOST_ADMIN_CONTROL_DIR="$ctrl_dir" bash "$rel_dir/oscar.sh" host-admin status --json)
python3 -c 'import json, sys; d = json.loads(sys.argv[1]); assert d["agentActive"] is True and len(d["supportedActions"]) == 22' "$status_cli" \
    || fail "oscar.sh host-admin status --json dispatch failed"
pass "oscar.sh host-admin status --json CLI dispatch verified"

# 4. Valid execution of all allowlisted actions
enqueue_req '{"schemaVersion":1,"requestId":"req-ups-status","action":"ups-status","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:00Z","params":{}}'
run_ha process-once
assert_result req-ups-status SUCCEEDED 'd["exitCode"] == 0 and "ONLINE" in d["redactedOutput"]'

enqueue_req '{"schemaVersion":1,"requestId":"req-ups-cfg","action":"ups-configure","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:01Z","params":{"driver":"nut","minBatteryPct":25,"minRuntimeSeconds":300,"autoShutdown":true,"poweroffHost":false,"upsName":"ups1@localhost"}}'
run_ha process-once
assert_result req-ups-cfg SUCCEEDED 'd["exitCode"] == 0 and d["data"]["driver"] == "nut" and d["data"]["minBatteryPct"] == 25'
grep -Fq 'oscar-ups.sh|configure --driver nut --min-battery-pct 25 --min-runtime-seconds 300 --auto-shutdown true --poweroff-host false --target ups1@localhost' "$inv_log" \
    || fail "ups-configure did not pass exact expected flags"

enqueue_req '{"schemaVersion":1,"requestId":"req-ups-dis","action":"ups-disable","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:02Z","params":{}}'
run_ha process-once
assert_result req-ups-dis SUCCEEDED 'd["exitCode"] == 0'
grep -Fq 'oscar-ups.sh|configure --disable' "$inv_log" || fail "ups-disable did not dispatch configure --disable"

enqueue_req '{"schemaVersion":1,"requestId":"req-ups-dry","action":"ups-dry-run","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:03Z","params":{}}'
run_ha process-once
assert_result req-ups-dry SUCCEEDED 'd["exitCode"] == 0 and "SHUTTING_DOWN" in d["redactedOutput"] and "CHECKPOINT" in d["redactedOutput"] and "Stop postgres" in d["redactedOutput"]'
pass "UPS actions (ups-status, ups-configure, ups-disable, ups-dry-run) verified"

enqueue_req '{"schemaVersion":1,"requestId":"req-tls-1","action":"tls-refresh","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:04Z","params":{"sanList":["oscar-site.example.org","192.0.2.10"]}}'
run_ha process-once
assert_result req-tls-1 SUCCEEDED 'd["exitCode"] == 0 and d["data"]["sanList"] == ["oscar-site.example.org","192.0.2.10"]'
openssl x509 -in "$rel_dir/tls/server.crt" -noout -text | grep -Fq 'DNS:oscar-site.example.org' \
    || fail "tls-refresh did not embed DNS:oscar-site.example.org into server.crt"
openssl x509 -in "$rel_dir/tls/server.crt" -noout -text | grep -Fq 'IP Address:192.0.2.10' \
    || fail "tls-refresh did not embed IP:192.0.2.10 into server.crt"
pass "tls-refresh with validated sanList verified (native Go X.509 renewal)"

enqueue_req '{"schemaVersion":1,"requestId":"req-arch-st","action":"archive-status","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:05Z","params":{}}'
run_ha process-once
assert_result req-arch-st SUCCEEDED 'd["exitCode"] == 0 and "12 sealed" in d["redactedOutput"]'

enqueue_req '{"schemaVersion":1,"requestId":"req-arch-ver","action":"archive-verify","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:06Z","params":{}}'
run_ha process-once
assert_result req-arch-ver SUCCEEDED 'd["exitCode"] == 0 and "12/12" in d["redactedOutput"]'

enqueue_req '{"schemaVersion":1,"requestId":"req-hold-list","action":"archive-hold-list","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:07Z","params":{}}'
run_ha process-once
assert_result req-hold-list SUCCEEDED 'd["exitCode"] == 0'

enqueue_req '{"schemaVersion":1,"requestId":"req-hold-create","action":"archive-hold-create","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:08Z","params":{"storeKey":"obs_table","idScope":1,"generation":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","reason":"Legal hold for port review 2026"}}'
run_ha process-once
assert_result req-hold-create SUCCEEDED 'd["exitCode"] == 0 and d["data"].get("holdId") == "11111111-2222-4333-8444-555555555555"'
grep -Fq 'oscar-setup.sh|archive hold create --store-key obs_table --id-scope 1 --generation aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee --reason Legal hold for port review 2026 --created-by admin' "$inv_log" \
    || fail "archive-hold-create dispatch arguments mismatch"

enqueue_req '{"schemaVersion":1,"requestId":"req-hold-rel","action":"archive-hold-release","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:09Z","params":{"holdId":"11111111-2222-4333-8444-555555555555"}}'
run_ha process-once
assert_result req-hold-rel SUCCEEDED 'd["exitCode"] == 0'
grep -Fq 'oscar-setup.sh|archive hold release --id 11111111-2222-4333-8444-555555555555 --released-by admin' "$inv_log" \
    || fail "archive-hold-release dispatch arguments mismatch"
pass "Archive actions (status, verify, hold list/create/release) verified"

enqueue_req '{"schemaVersion":1,"requestId":"req-hc-1","action":"host-check","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:10Z","params":{}}'
run_ha process-once
assert_result req-hc-1 SUCCEEDED 'd["exitCode"] == 0 and len(d["data"]["checks"]) == 4 and d["data"]["passCount"] == 3 and d["data"]["warnCount"] == 1 and d["data"]["failCount"] == 0'
pass "host-check action and structured PASS/WARN/FAIL data.checks parsing verified"

enqueue_req '{"schemaVersion":1,"requestId":"req-hh-1","action":"host-health-refresh","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:11Z","params":{"ensureInstalled":true}}'
run_ha process-once
assert_result req-hh-1 SUCCEEDED 'd["exitCode"] == 0 and "OSCAR Host Health Telemetry Snapshot" in d["redactedOutput"]'
grep -Fq 'oscar-host-health.sh|install --quiet' "$inv_log" || fail "host-health-refresh missing install --quiet"
[[ -f "$rel_dir/host-health/status.json" && ! -L "$rel_dir/host-health/status.json" ]] || fail "host-health-refresh did not publish host-health/status.json"
pass "host-health-refresh (install --quiet + native Go snapshot/status) verified"

# Container logs + strict secret redaction + 128 KiB cap
enqueue_req '{"schemaVersion":1,"requestId":"req-logs-1","action":"container-logs","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:12Z","params":{"service":"oscar","tail":50}}'
run_ha process-once
python3 - "$ctrl_dir/results/req-logs-1.json" "$ctrl_dir/status.json" <<'PY' || fail "container-logs redaction failed"
import json, pathlib, sys
res_raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
st_raw = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
doc = json.loads(res_raw)
assert doc["state"] == "SUCCEEDED" and doc["exitCode"] == 0
out = doc["redactedOutput"]
for leaked in [
    "SuperSecretJwtPayload",
    "YWRtaW46U3VwZXJTZWNyZXRQYXNz",
    "DbSecret999",
    "MyPlainPassword42",
    "TopSecretValue!",
    "tok_live_abc123456",
    "ak_live_999888",
    "CameraSecret77",
    "MIIEowIBAAKCAQEAtestPrivateKeyMaterial",
]:
    assert leaked not in res_raw, f"Leaked secret in result JSON: {leaked}"
    assert leaked not in st_raw, f"Leaked secret in status JSON: {leaked}"
assert "[REDACTED]" in out and "[REDACTED PRIVATE KEY]" in out
PY
pass "container-logs strict secret redaction (Bearer, Basic, password=, secret=, token=, api_key=, URL creds, PRIVATE KEY) verified"

enqueue_req '{"schemaVersion":1,"requestId":"req-logs-cap","action":"container-logs","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:13Z","params":{"service":"postgres","tail":199}}'
run_ha process-once
python3 - "$ctrl_dir/results/req-logs-cap.json" <<'PY' || fail "128 KiB cap failed"
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
b = d["redactedOutput"].encode("utf-8")
assert len(b) <= 131072, f"Output exceeded 128 KiB: {len(b)}"
assert "...[truncated to 128 KiB]" in d["redactedOutput"]
PY
pass "redactedOutput 128 KiB hard byte cap verified"

enqueue_req '{"schemaVersion":1,"requestId":"req-disc-1","action":"discover-devices","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:14Z","params":{"interfaceName":"enp2s0"}}'
run_ha process-once
assert_result req-disc-1 SUCCEEDED 'd["exitCode"] == 0 and "192.0.2.51" in d["redactedOutput"]'
grep -Fq 'oscar-setup.sh|discover-devices --interface enp2s0' "$inv_log" || fail "discover-devices args mismatch"
pass "discover-devices read-only dispatch verified"

enqueue_req '{"schemaVersion":1,"requestId":"req-ra-st","action":"remote-access-status","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:15Z","params":{}}'
run_ha process-once
assert_result req-ra-st SUCCEEDED 'd["exitCode"] == 0'

# remote-access-enroll with ephemeral secrets/<id>.key shredding & zero leakage
enroll_secret="tskey-auth-test-EPHEMERALKEY987654321"
printf '%s\n' "$enroll_secret" > "$ctrl_dir/secrets/req-ra-enroll.key"
chmod 0600 "$ctrl_dir/secrets/req-ra-enroll.key"
enqueue_req '{"schemaVersion":1,"requestId":"req-ra-enroll","action":"remote-access-enroll","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:16Z","params":{"domain":"hub.example.org","service":"port-east","loginUrl":"https://vpn.hub.example.org"}}'
run_ha process-once
[[ ! -e "$ctrl_dir/secrets/req-ra-enroll.key" ]] || fail "secrets/req-ra-enroll.key was NOT deleted after enrollment!"
python3 - "$ctrl_dir/results/req-ra-enroll.json" "$ctrl_dir/status.json" "$enroll_secret" <<'PY' || fail "Enrollment secret leaked!"
import json, pathlib, sys
res_raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
st_raw = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
secret = sys.argv[3]
assert secret not in res_raw, "Pre-auth key leaked into results JSON!"
assert secret not in st_raw, "Pre-auth key leaked into status JSON!"
d = json.loads(res_raw)
assert d["state"] == "SUCCEEDED" and d["exitCode"] == 0
PY
pass "remote-access-enroll verified: secrets/<id>.key shredded immediately and key scrubbed from all JSON outputs"

# Stale secret sweep (> 5 minutes old)
printf 'stale-key-should-be-swept\n' > "$ctrl_dir/secrets/stale-old.key"
touch -d '10 minutes ago' "$ctrl_dir/secrets/stale-old.key"
run_ha process-once
[[ ! -e "$ctrl_dir/secrets/stale-old.key" ]] || fail "Stale secrets/*.key older than 5 minutes was NOT deleted!"
pass "Stale secrets/*.key (>5 min) automatic sweep verified"

# RPM proxy status / restart / stop
for sub in status restart stop; do
    enqueue_req "{\"schemaVersion\":1,\"requestId\":\"req-rpm-${sub}\",\"action\":\"rpm-proxy-${sub}\",\"requestedBy\":\"admin\",\"requestedAtUtc\":\"2026-12-05T15:00:17Z\",\"params\":{}}"
    run_ha process-once
    assert_result "req-rpm-${sub}" SUCCEEDED 'd["exitCode"] == 0'
    grep -Fq "oscar-rpm-proxy.sh|${sub}" "$inv_log" || fail "rpm-proxy-${sub} did not dispatch"
done
pass "rpm-proxy-status, rpm-proxy-restart, rpm-proxy-stop verified"

# 5. flock non-blocking collision guard
exec 8>"$lock_file"
flock -x 8
enqueue_req '{"schemaVersion":1,"requestId":"req-flock-wait","action":"ups-status","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:00:18Z","params":{}}'
run_ha process-once
[[ -f "$ctrl_dir/request.json" ]] || fail "Overlapping process-once ignored flock and consumed request.json!"
flock -u 8
exec 8>&-
run_ha process-once
[[ ! -e "$ctrl_dir/request.json" ]] || fail "process-once did not consume request.json after flock released"
assert_result req-flock-wait SUCCEEDED 'd["exitCode"] == 0'
pass "Exclusive non-blocking flock guard prevents overlapping timer collisions"

# 6. STRICT SECURITY REJECTIONS — ZERO command execution allowed!
before_inv_lines=$(wc -l < "$inv_log")

forbidden_actions=(
    init prepare-host create-autoinstall-usb firstboot-wizard reset-admin-password
    identify-nics stage-site-network apply-site-network configure-wifi stop restore usb-backup
    archive-purge ups-shutdown "ups-status; id" '$(whoami)' "unknown-action"
)
idx=0
for bad_act in "${forbidden_actions[@]}"; do
    idx=$((idx + 1))
    rid="req-forbid-${idx}"
    payload=$(python3 -c 'import json, sys; print(json.dumps({"schemaVersion":1,"requestId":sys.argv[1],"action":sys.argv[2],"requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:00Z","params":{}}))' "$rid" "$bad_act")
    enqueue_req "$payload"
    run_ha process-once
    assert_result "$rid" FAILED 'd["exitCode"] != 0 and d["data"].get("rejected") is True and "Security boundary violation" in d["summary"]'
done

# Parameter validation & injection rejections
bad_requests=(
    '{"schemaVersion":1,"requestId":"req-bad-san-1","action":"tls-refresh","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:01Z","params":{"sanList":["ok.local","; rm -rf /"]}}'
    '{"schemaVersion":1,"requestId":"req-bad-san-2","action":"tls-refresh","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:01Z","params":{"sanList":["--tls-mode"]}}'
    '{"schemaVersion":1,"requestId":"req-bad-san-3","action":"tls-refresh","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:01Z","params":{"sanList":["a1","a2","a3","a4","a5","a6","a7","a8","a9","a10","a11","a12","a13","a14","a15","a16","a17"]}}'
    '{"schemaVersion":1,"requestId":"req-bad-reason-1","action":"archive-hold-create","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:02Z","params":{"storeKey":"obs_table","idScope":1,"generation":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","reason":"hold; rm -rf /"}}'
    '{"schemaVersion":1,"requestId":"req-bad-reason-2","action":"archive-hold-create","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:02Z","params":{"storeKey":"obs_table","idScope":1,"generation":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","reason":"$(whoami)"}}'
    '{"schemaVersion":1,"requestId":"req-bad-reason-3","action":"archive-hold-create","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:02Z","params":{"storeKey":"obs_table","idScope":1,"generation":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","reason":"line1\nline2"}}'
    '{"schemaVersion":1,"requestId":"req-bad-svc-1","action":"container-logs","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:03Z","params":{"service":"all","tail":50}}'
    '{"schemaVersion":1,"requestId":"req-bad-svc-2","action":"container-logs","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:03Z","params":{"service":"oscar; id","tail":50}}'
    '{"schemaVersion":1,"requestId":"req-bad-tail-1","action":"container-logs","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:03Z","params":{"service":"oscar","tail":201}}'
    '{"schemaVersion":1,"requestId":"req-bad-drv-1","action":"ups-configure","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:04Z","params":{"driver":"nut; id","minBatteryPct":20,"minRuntimeSeconds":300,"autoShutdown":true,"poweroffHost":false}}'
    '{"schemaVersion":1,"requestId":"req-bad-pct-low","action":"ups-configure","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:04Z","params":{"driver":"auto","minBatteryPct":5,"minRuntimeSeconds":300,"autoShutdown":true,"poweroffHost":false}}'
    '{"schemaVersion":1,"requestId":"req-bad-pct-high","action":"ups-configure","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:04Z","params":{"driver":"auto","minBatteryPct":95,"minRuntimeSeconds":300,"autoShutdown":true,"poweroffHost":false}}'
    '{"schemaVersion":1,"requestId":"req-bad-ups-poweroff","action":"ups-configure","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:04Z","params":{"driver":"nut","minBatteryPct":25,"minRuntimeSeconds":300,"autoShutdown":true,"poweroffHost":true,"upsName":"ups1@localhost"}}'
    '{"schemaVersion":1,"requestId":"req-bad-ups-remote-nut","action":"ups-configure","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:04Z","params":{"driver":"nut","minBatteryPct":25,"minRuntimeSeconds":300,"autoShutdown":true,"poweroffHost":false,"upsName":"ups1@10.0.0.99"}}'
    '{"schemaVersion":1,"requestId":"req-bad-ups-remote-apc","action":"ups-configure","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:04Z","params":{"driver":"apcupsd","minBatteryPct":25,"minRuntimeSeconds":300,"autoShutdown":true,"poweroffHost":false,"upsName":"10.0.0.99:3551"}}'
    '{"schemaVersion":1,"requestId":"req-bad-ra-url","action":"remote-access-enroll","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:05Z","params":{"domain":"hub.example.org","service":"port-east","loginUrl":"http://insecure.example.org"}}'
    '{"schemaVersion":1,"requestId":"req-bad-ra-nokey","action":"remote-access-enroll","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:05Z","params":{"domain":"hub.example.org","service":"port-east"}}'
    '{"schemaVersion":1,"requestId":"req-bad-iface","action":"discover-devices","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:06Z","params":{"interfaceName":"--temp-ip"}}'
)
for bad_json in "${bad_requests[@]}"; do
    rid=$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["requestId"])' "$bad_json")
    enqueue_req "$bad_json"
    run_ha process-once
    assert_result "$rid" FAILED 'd["exitCode"] != 0 and d["data"].get("rejected") is True'
done

# Symlinked request.json and status.json MUST NOT touch host sentinel
sentinel="$work_dir/host-sentinel.txt"
printf 'UNTOUCHED-HOST-SECRET\n' > "$sentinel"
ln -sf "$sentinel" "$ctrl_dir/request.json"
ln -sf "$sentinel" "$ctrl_dir/status.json"
run_ha process-once
[[ $(cat "$sentinel") == "UNTOUCHED-HOST-SECRET" ]] || fail "Host-admin bridge followed symlink into host sentinel!"
[[ ! -L "$ctrl_dir/request.json" && ! -e "$ctrl_dir/request.json" ]] || fail "Symlinked request.json was not removed!"
[[ -f "$ctrl_dir/status.json" && ! -L "$ctrl_dir/status.json" ]] || fail "Symlinked status.json was not atomically replaced with a regular file!"

# Symlinked secrets/<id>.key MUST NOT read or overwrite sentinel
ln -sf "$sentinel" "$ctrl_dir/secrets/req-symlink-key.key"
enqueue_req '{"schemaVersion":1,"requestId":"req-symlink-key","action":"remote-access-enroll","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:01:07Z","params":{"domain":"hub.example.org","service":"port-east"}}'
run_ha process-once
[[ $(cat "$sentinel") == "UNTOUCHED-HOST-SECRET" ]] || fail "Symlinked secrets/*.key touched host sentinel!"
[[ ! -L "$ctrl_dir/secrets/req-symlink-key.key" ]] || fail "Symlinked secrets/*.key was not removed!"
assert_result req-symlink-key FAILED 'd["exitCode"] != 0 and d["data"].get("rejected") is True'

after_inv_lines=$(wc -l < "$inv_log")
[[ $before_inv_lines -eq $after_inv_lines ]] || fail "Expected ZERO command executions for all forbidden/invalid/symlinked requests (before=$before_inv_lines, after=$after_inv_lines)!"
pass "All 16 forbidden/CLI-only actions, 15 injection/bounds violations, and symlinked request/status/secret attacks rejected with ZERO command execution"

# 7. Verify results/ pruning to 50 newest and recentTasks cap of 20
for n in $(seq 1 35); do
    rid=$(printf 'req-prune-%02d' "$n")
    enqueue_req "{\"schemaVersion\":1,\"requestId\":\"${rid}\",\"action\":\"ups-status\",\"requestedBy\":\"admin\",\"requestedAtUtc\":\"2026-12-05T15:02:00Z\",\"params\":{}}"
    run_ha process-once
done
python3 - "$ctrl_dir" <<'PY' || fail "Results pruning or recentTasks cap failed"
import json, pathlib, sys
ctrl = pathlib.Path(sys.argv[1])
res_files = list((ctrl / "results").glob("*.json"))
assert len(res_files) == 50, f"Expected 50 retained result files, got {len(res_files)}"
st = json.loads((ctrl / "status.json").read_text(encoding="utf-8"))
assert len(st["recentTasks"]) == 20, f"Expected 20 recentTasks, got {len(st['recentTasks'])}"
assert "ups-status" in st["latestByAction"]
assert st["latestByAction"]["ups-status"]["requestId"] == "req-prune-35"
PY
pass "results/ pruning (50 newest) and status.json recentTasks (20 newest) + latestByAction verified"

# 7b. Verify CLI `status` renders status.json cleanly without Python syntax errors
status_cli_out=$(run_ha status)
grep -Fq "Agent Active:    True" <<<"$status_cli_out" || fail "CLI status missing Agent Active line: $status_cli_out"
grep -Fq "Allowlisted Ops: 22" <<<"$status_cli_out" || fail "CLI status missing Allowlisted Ops line: $status_cli_out"
grep -Fq "Recent Tasks:    20" <<<"$status_cli_out" || fail "CLI status missing Recent Tasks line: $status_cli_out"
grep -Fq "req-prune-35" <<<"$status_cli_out" || fail "CLI status missing latest recent task entry: $status_cli_out"
pass "CLI status formatted status.json and recent tasks cleanly"

# 7c. Live heartbeat refresh during slow action & clean timeout recovery (exitCode=124, busy=false)
enqueue_req '{"schemaVersion":1,"requestId":"req-slow-hb","action":"archive-status","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:03:00Z","params":{}}'
(
    OSCAR_TEST_ARCHIVE_MODE=slow \
    OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC=1 \
    OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC=15 \
    run_ha process-once
) &
slow_pid=$!
hb_seen=$(python3 - "$ctrl_dir/status.json" "$slow_pid" <<'PY'
import json, os, pathlib, sys, time
st_path = pathlib.Path(sys.argv[1])
pid = int(sys.argv[2])
seen = set()
deadline = time.monotonic() + 15.0
while time.monotonic() < deadline:
    try:
        os.kill(pid, 0)
        alive = True
    except OSError:
        alive = False
    if st_path.is_file():
        try:
            d = json.loads(st_path.read_text(encoding="utf-8"))
            if d.get("busy") is True and d.get("activeRequestId") == "req-slow-hb" and d.get("activeAction") == "archive-status":
                seen.add(d.get("lastHeartbeatUtc"))
        except Exception:
            pass
    if not alive:
        break
    time.sleep(0.25)
print(len(seen))
PY
)
wait "$slow_pid" || fail "Slow action with live heartbeat refresh exited non-zero"
[[ $hb_seen -ge 2 ]] || fail "Expected at least 2 distinct busy lastHeartbeatUtc timestamps during slow action, saw $hb_seen"
assert_result req-slow-hb SUCCEEDED 'd["exitCode"] == 0 and "12 sealed" in d["redactedOutput"]'
python3 - "$ctrl_dir/status.json" <<'PY' || fail "Bridge stayed busy after slow action completed"
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
assert st["busy"] is False and st["activeRequestId"] is None
PY
pass "Live heartbeat refresh during slow action verified ($hb_seen distinct busy heartbeats)"

enqueue_req '{"schemaVersion":1,"requestId":"req-timeout-1","action":"archive-status","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:03:10Z","params":{}}'
t0=$(date +%s)
OSCAR_TEST_ARCHIVE_MODE=hang \
OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC=2 \
OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC=1 \
run_ha process-once
t1=$(date +%s)
[[ $((t1 - t0)) -lt 10 ]] || fail "Timed-out action took too long to terminate ($((t1 - t0))s)"
assert_result req-timeout-1 FAILED 'd["exitCode"] == 124 and "timed out after 2s" in d["summary"] and "timed out after 2s" in d["redactedOutput"]'
python3 - "$ctrl_dir/status.json" <<'PY' || fail "Bridge stayed busy after action timeout"
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
assert st["busy"] is False and st["activeRequestId"] is None
PY
enqueue_req '{"schemaVersion":1,"requestId":"req-after-timeout","action":"ups-status","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:03:20Z","params":{}}'
run_ha process-once
assert_result req-after-timeout SUCCEEDED 'd["exitCode"] == 0 and "ONLINE" in d["redactedOutput"]'
pass "Per-action timeout (exitCode=124) terminates hung child process group cleanly and recovers bridge immediately"

# 8. uninstall-agent cleanup
run_ha uninstall-agent >/dev/null
[[ ! -e "$systemd_dir/oscar-host-admin-agent.service" ]] || fail "uninstall-agent left service unit behind"
[[ ! -e "$systemd_dir/oscar-host-admin-agent.timer" ]] || fail "uninstall-agent left timer unit behind"
python3 - "$ctrl_dir/status.json" <<'PY' || fail "uninstall-agent did not set agentActive=false"
import json, pathlib, sys
st = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
assert st["agentActive"] is False
PY
pass "uninstall-agent removed systemd units and published agentActive=false"

# 8b. Zero-idle-poll bind-mounted ./host-ipc/host-admin-control resolution (ZERO docker calls)
ipc_bin="$work_dir/no-docker-bin"
mkdir -p "$ipc_bin" "$rel_dir/host-ipc/host-admin-control"
cat >"$ipc_bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'ERROR: docker should NEVER be called when ./host-ipc/host-admin-control exists\n' >&2
exit 99
EOF
chmod 0755 "$ipc_bin/docker"
PATH="$ipc_bin:$PATH" \
OSCAR_HOST_ADMIN_ALLOW_NONROOT=1 \
OSCAR_HOST_ADMIN_SYSTEMD_DIR="$systemd_dir" \
OSCAR_HOST_ADMIN_SKIP_SYSTEMD=1 \
OSCAR_HOST_ADMIN_LOCK_FILE="$work_dir/host-admin-ipc.lock" \
    bash "$rel_dir/oscar-host-admin.sh" process-once
[[ -f "$rel_dir/host-ipc/host-admin-control/status.json" && ! -L "$rel_dir/host-ipc/host-admin-control/status.json" ]] \
    || fail "process-once did not write status.json into ./host-ipc/host-admin-control"

# Symlinked ./host-ipc MUST fail closed
rm -rf "$rel_dir/host-ipc"
mkdir -p "$work_dir/evil-ipc-target"
ln -s "$work_dir/evil-ipc-target" "$rel_dir/host-ipc"
if PATH="$ipc_bin:$PATH" \
   OSCAR_HOST_ADMIN_ALLOW_NONROOT=1 \
   OSCAR_HOST_ADMIN_SYSTEMD_DIR="$systemd_dir" \
   OSCAR_HOST_ADMIN_SKIP_SYSTEMD=1 \
   OSCAR_HOST_ADMIN_LOCK_FILE="$work_dir/host-admin-ipc.lock" \
       bash "$rel_dir/oscar-host-admin.sh" process-once >/dev/null 2>&1; then
    fail "oscar-host-admin.sh followed symlinked ./host-ipc directory!"
fi
rm -f "$rel_dir/host-ipc"
pass "Bind-mounted ./host-ipc/host-admin-control runs idle ticks with ZERO docker calls and rejects symlinked host-ipc"

# 8c. Verify os-patch-check / os-patch-apply param validation (require_bool / require_int_range regression test)
cat >"$rel_dir/oscar-os-patch.sh" <<EOF
#!/usr/bin/env bash
printf 'oscar-os-patch.sh|%s\n' "\$*" >> "$inv_log"
printf '{"ok":true,"pendingSecurity":0}\n'
EOF
chmod 0755 "$rel_dir/oscar-os-patch.sh"
enqueue_req '{"schemaVersion":1,"requestId":"req-patch-chk","action":"os-patch-check","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:04:00Z","params":{"refreshApt":false}}'
run_ha process-once
assert_result req-patch-chk SUCCEEDED 'd["exitCode"] == 0 and d["data"].get("refreshApt") is False and d["data"].get("ok") is True'
enqueue_req '{"schemaVersion":1,"requestId":"req-patch-bad-wait","action":"os-patch-apply","requestedBy":"admin","requestedAtUtc":"2026-12-05T15:04:01Z","params":{"confirm":"PATCH","waitForIdleSeconds":9999}}'
run_ha process-once
assert_result req-patch-bad-wait FAILED 'd["exitCode"] == 2 and d["data"].get("rejected") is True'
pass "os-patch-check & os-patch-apply require_bool/require_int_range parameter validation verified"

# 8d. Verify oscar.sh Wave 4 native oscar-ctl dispatch boundary (status/process-once/heartbeat -> oscar-ctl; install-agent/uninstall-agent/help -> shim; OSCAR_USE_LEGACY_SCRIPTS=1 -> fail closed)
ctl_arch=$(uname -m)
case "$ctl_arch" in
    x86_64|amd64) ctl_arch=amd64 ;;
    aarch64|arm64) ctl_arch=arm64 ;;
esac
mkdir -p "$rel_dir/bin"
ctl_log="$work_dir/ctl-dispatch.log"
: > "$ctl_log"
cat >"$rel_dir/bin/oscar-ctl-linux-${ctl_arch}" <<EOF
#!/usr/bin/env bash
printf 'CTL|%s\n' "\$*" >> "$ctl_log"
EOF
chmod 0755 "$rel_dir/bin/oscar-ctl-linux-${ctl_arch}"
env -u OSCAR_CTL_BIN bash "$rel_dir/oscar.sh" host-admin status --json >/dev/null
env -u OSCAR_CTL_BIN bash "$rel_dir/oscar.sh" host-admin process-once >/dev/null
env -u OSCAR_CTL_BIN bash "$rel_dir/oscar.sh" host-admin heartbeat >/dev/null
grep -Fq 'CTL|host-admin status --json' "$ctl_log" || fail "oscar.sh host-admin status did not route to oscar-ctl"
grep -Fq 'CTL|host-admin process-once' "$ctl_log" || fail "oscar.sh host-admin process-once did not route to oscar-ctl"
grep -Fq 'CTL|host-admin heartbeat' "$ctl_log" || fail "oscar.sh host-admin heartbeat did not route to oscar-ctl"
: > "$ctl_log"
env -u OSCAR_CTL_BIN OSCAR_HOST_ADMIN_ALLOW_NONROOT=1 OSCAR_HOST_ADMIN_CONTROL_DIR="$ctrl_dir" OSCAR_HOST_ADMIN_SYSTEMD_DIR="$systemd_dir" OSCAR_HOST_ADMIN_SKIP_SYSTEMD=1 OSCAR_HOST_ADMIN_LOCK_FILE="$lock_file" \
    bash "$rel_dir/oscar.sh" host-admin help >/dev/null
[[ ! -s "$ctl_log" ]] || fail "host-admin help unexpectedly invoked oscar-ctl: $(cat "$ctl_log")"
legacy_err=""
if legacy_err=$(env -u OSCAR_CTL_BIN OSCAR_USE_LEGACY_SCRIPTS=1 OSCAR_HOST_ADMIN_CONTROL_DIR="$ctrl_dir" \
    bash "$rel_dir/oscar.sh" host-admin status --json 2>&1); then
    fail "OSCAR_USE_LEGACY_SCRIPTS=1 must fail closed for retired Tier 2 host-admin status"
fi
[[ $legacy_err == *"retired"* ]] || fail "Expected fail-closed retired message for OSCAR_USE_LEGACY_SCRIPTS=1, got: $legacy_err"
rm -rf "$rel_dir/bin"
pass "oscar.sh Wave 4 host-admin oscar-ctl dispatch boundary and fail-closed OSCAR_USE_LEGACY_SCRIPTS=1 verified"

# 9. Verify release packaging & CI wiring
for f in "$repo_root/build.gradle" "$repo_root/tools/validate-packaged-release.js" "$repo_root/.github/workflows/release.yml"; do
    grep -Fq "oscar-host-admin.sh" "$f" || fail "Missing oscar-host-admin.sh in $f"
    grep -Fq "oscar-host-admin.ps1" "$f" || fail "Missing oscar-host-admin.ps1 in $f"
done
grep -Fq "test-host-admin-bridge.sh" "$repo_root/.github/workflows/ci.yml" || fail "Missing test-host-admin-bridge.sh in ci.yml"
grep -Fq "test-host-admin-bridge.sh" "$repo_root/.github/workflows/release.yml" || fail "Missing test-host-admin-bridge.sh in release.yml"
pass "Release bundle packaging and CI/release workflow wiring verified"

echo "ALL HOST-ADMIN BRIDGE TESTS PASSED."
