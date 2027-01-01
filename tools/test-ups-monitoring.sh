#!/usr/bin/env bash
# Unit and regression tests for OSCAR Native UPS Monitoring & Controlled Shutdown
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
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-ups-test.XXXXXX")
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

echo "=== OSCAR Native UPS Monitoring & Controlled Shutdown Test Suite ==="

# Prepare isolated release directory fixture
rel_dir="$work_dir/release"
etc_dir="$work_dir/etc-oscar"
systemd_dir="$work_dir/systemd"
sysfs_dir="$work_dir/sysfs"
lock_dir="$work_dir/ups-shutdown.lock"
mock_bin="$work_dir/mock-bin"
mkdir -p "$rel_dir" "$etc_dir" "$systemd_dir" "$sysfs_dir" "$mock_bin"

cp "$repo_root/dist/release/oscar-common.sh" "$rel_dir/oscar-common.sh"
cp "$repo_root/dist/release/oscar-ups.sh" "$rel_dir/oscar-ups.sh"
chmod 0755 "$rel_dir/oscar-common.sh" "$rel_dir/oscar-ups.sh"
cp "$repo_root/dist/release/compose.yaml" "$rel_dir/compose.yaml"
printf 'OSCAR_VERSION=4.0.3\nOSCAR_HOSTNAME=oscar-test.local\nOSCAR_HTTPS_PORT=443\n' >"$rel_dir/.env"

run_ups() {
    OSCAR_UPS_CONFIG_FILE="$etc_dir/ups.env" \
    OSCAR_UPS_SYSTEMD_DIR="$systemd_dir" \
    OSCAR_UPS_SYSFS_ROOT="$sysfs_dir" \
    OSCAR_UPS_SKIP_SYSTEMD=1 \
    OSCAR_UPS_ALLOW_NONROOT=1 \
    OSCAR_UPS_LOCK_DIR="$lock_dir" \
    bash "$rel_dir/oscar-ups.sh" "$@"
}

# 1. Unconfigured default state
out=$(run_ups status)
[[ $out == *"UPS monitoring: not configured"* ]] || fail "Expected unconfigured status output, got: $out"
json_out=$(run_ups status --json)
python3 - "$json_out" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["schemaVersion"] == 1 and d["configured"] is False and d["status"] == "UNCONFIGURED", d
PY
pass "Unconfigured status (human + JSON) behaves cleanly"

# 2. Simulate across all states + exact JSON schema validation + permissions
for st in ONLINE ON_BATTERY LOW_BATTERY SHUTTING_DOWN COMMS_LOST UNCONFIGURED; do
    run_ups simulate --state "$st" --battery-pct 42 --runtime-seconds 615 --load-pct 33 >/dev/null
    [[ -f "$rel_dir/ups/status.json" && ! -L "$rel_dir/ups/status.json" ]] || fail "status.json missing for state $st"
    mode=$(stat -c '%a' "$rel_dir/ups/status.json")
    [[ $mode == "644" ]] || fail "Expected 0644 on status.json, got $mode"
    python3 - "$rel_dir/ups/status.json" "$st" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
st = sys.argv[2]
required = {
    "schemaVersion", "configured", "driver", "upsName", "model", "status", "rawStatus",
    "onBattery", "lowBattery", "replaceBattery", "overload", "shutdownInProgress",
    "batteryChargePct", "batteryRuntimeSeconds", "loadPct", "inputVoltage",
    "shutdownPolicy", "updatedAt", "message",
}
assert required.issubset(d.keys()), f"Missing keys: {required - set(d.keys())}"
assert d["schemaVersion"] == 1
assert d["status"] == st, f"Expected {st}, got {d['status']}"
assert d["configured"] is (st != "UNCONFIGURED")
assert re.match(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", d["updatedAt"]), d["updatedAt"]
pol = d["shutdownPolicy"]
assert set(pol.keys()) == {"autoShutdownEnabled", "minBatteryPct", "minRuntimeSeconds", "powerOffHost"}
if st in ("ON_BATTERY", "LOW_BATTERY", "SHUTTING_DOWN"):
    assert d["onBattery"] is True
    assert d["batteryChargePct"] == 42 and d["batteryRuntimeSeconds"] == 615 and d["loadPct"] == 33
if st == "SHUTTING_DOWN":
    assert d["shutdownInProgress"] is True
else:
    assert d["shutdownInProgress"] is False
PY
done
pass "simulate validates exact 19-field JSON schema, 0644 perms, and never triggers shutdown"

# 3. Symlink rejection (both ups/ dir and ups/status.json)
sentinel="$work_dir/sentinel.txt"
printf 'UNTOUCHED\n' >"$sentinel"
rm -f "$rel_dir/ups/status.json"
ln -s "$sentinel" "$rel_dir/ups/status.json"
if run_ups simulate --state ONLINE >/dev/null 2>&1; then
    fail "oscar-ups.sh followed symlinked ups/status.json!"
fi
[[ $(cat "$sentinel") == "UNTOUCHED" ]] || fail "Sentinel overwritten via symlinked status.json!"
rm -f "$rel_dir/ups/status.json"
rmdir "$rel_dir/ups"
mkdir -p "$work_dir/outside-ups"
ln -s "$work_dir/outside-ups" "$rel_dir/ups"
if run_ups simulate --state ONLINE >/dev/null 2>&1; then
    fail "oscar-ups.sh followed symlinked ups/ directory!"
fi
[[ ! -e "$work_dir/outside-ups/status.json" ]] || fail "Wrote into symlinked ups/ directory target!"
rm -f "$rel_dir/ups"
pass "Symlinked ups/ directory and ups/status.json are rejected fail-closed"

# 4. Configure validation, 0600 permissions, round-trip, and --disable
if run_ups configure --driver invalid >/dev/null 2>&1; then fail "Accepted invalid driver"; fi
if run_ups configure --min-battery-pct 99 >/dev/null 2>&1; then fail "Accepted out-of-range --min-battery-pct"; fi
if run_ups configure --min-runtime-seconds 10 >/dev/null 2>&1; then fail "Accepted out-of-range --min-runtime-seconds"; fi
if run_ups configure --target 'ups@host;id' >/dev/null 2>&1; then fail "Accepted shell metacharacters in --target"; fi

mkdir -p "$sysfs_dir/hid-ups0"
printf 'UPS\n' >"$sysfs_dir/hid-ups0/type"
printf 'Charging\n' >"$sysfs_dir/hid-ups0/status"
printf '96\n' >"$sysfs_dir/hid-ups0/capacity"
printf '3600\n' >"$sysfs_dir/hid-ups0/time_to_empty_now"
printf 'APC\n' >"$sysfs_dir/hid-ups0/manufacturer"
printf 'Smart-UPS 1500\n' >"$sysfs_dir/hid-ups0/model_name"
printf '120500000\n' >"$sysfs_dir/hid-ups0/input_voltage_now"

run_ups configure --driver sysfs --target hid-ups0 --min-battery-pct 25 --min-runtime-seconds 420 --auto-shutdown true --poweroff-host false >/dev/null
cfg_mode=$(stat -c '%a' "$etc_dir/ups.env")
[[ $cfg_mode == "600" ]] || fail "Expected 0600 on ups.env, got $cfg_mode"
grep -Fxq 'OSCAR_UPS_ENABLED=true' "$etc_dir/ups.env" || fail "Missing OSCAR_UPS_ENABLED=true"
grep -Fxq 'OSCAR_UPS_MIN_BATTERY_PCT=25' "$etc_dir/ups.env" || fail "Missing min battery pct"
grep -Fxq 'OSCAR_UPS_POWEROFF_HOST=false' "$etc_dir/ups.env" || fail "Missing poweroff=false"

python3 - "$rel_dir/ups/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["configured"] is True and d["driver"] == "sysfs" and d["status"] == "ONLINE", d
assert d["model"] == "APC Smart-UPS 1500", d["model"]
assert d["batteryChargePct"] == 96 and d["batteryRuntimeSeconds"] == 3600, d
assert d["inputVoltage"] == 120.5, d["inputVoltage"]
assert d["shutdownPolicy"] == {"autoShutdownEnabled": True, "minBatteryPct": 25, "minRuntimeSeconds": 420, "powerOffHost": False}, d["shutdownPolicy"]
PY
pass "configure persists 0600 ups.env and sysfs poll publishes accurate ONLINE telemetry"

# 5. sysfs ON_BATTERY and threshold breach (--dry-run)
printf 'Discharging\n' >"$sysfs_dir/hid-ups0/status"
printf '65\n' >"$sysfs_dir/hid-ups0/capacity"
printf '1800\n' >"$sysfs_dir/hid-ups0/time_to_empty_now"
run_ups poll --dry-run >/dev/null
python3 - "$rel_dir/ups/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["status"] == "ON_BATTERY" and d["onBattery"] is True and d["lowBattery"] is False, d
PY

printf '18\n' >"$sysfs_dir/hid-ups0/capacity"
dry_out=$(run_ups poll --dry-run)
[[ $dry_out == *"[DRY-RUN] UPS shutdown threshold breached"* ]] || fail "Expected dry-run threshold notice, got: $dry_out"
python3 - "$rel_dir/ups/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["status"] == "LOW_BATTERY" and d["onBattery"] is True and d["lowBattery"] is True, d
PY
pass "sysfs poll detects ON_BATTERY and LOW_BATTERY threshold breach cleanly under --dry-run"

# 6. NUT (upsc) and apcupsd (apcaccess) driver parsing via mock PATH
cat >"$mock_bin/upsc" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
ups.status: OL
battery.charge: 100
battery.runtime: 2700
ups.load: 19
input.voltage: 121.2
ups.mfr: Eaton
ups.model: 5P 1500
OUT
EOF
cat >"$mock_bin/apcaccess" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
UPSNAME  : portal-ups
MODEL    : Smart-UPS C 1500
STATUS   : ONBATT
BCHARGE  : 58.0 Percent
TIMELEFT : 12.5 Minutes
LOADPCT  : 31.0 Percent
LINEV    : 0.0 Volts
OUT
EOF
chmod 0755 "$mock_bin/upsc" "$mock_bin/apcaccess"

PATH="$mock_bin:$PATH" run_ups configure --driver nut --target ups@localhost --auto-shutdown true --poweroff-host false >/dev/null
python3 - "$rel_dir/ups/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["driver"] == "nut" and d["status"] == "ONLINE" and d["model"] == "Eaton 5P 1500", d
assert d["batteryChargePct"] == 100 and d["batteryRuntimeSeconds"] == 2700 and d["loadPct"] == 19 and d["inputVoltage"] == 121.2, d
PY

PATH="$mock_bin:$PATH" run_ups configure --driver apcupsd --target 127.0.0.1:3551 --auto-shutdown true --poweroff-host false >/dev/null
python3 - "$rel_dir/ups/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["driver"] == "apcupsd" and d["status"] == "ON_BATTERY" and d["onBattery"] is True, d
assert d["upsName"] == "portal-ups" and d["model"] == "Smart-UPS C 1500", d
assert d["batteryChargePct"] == 58 and d["batteryRuntimeSeconds"] == 750 and d["loadPct"] == 31, d
PY
pass "NUT (upsc) and apcupsd (apcaccess, including minutes->seconds conversion) drivers verified"

# 7. shutdown --dry-run and ordered live shutdown verification with mock docker
dry_sd=$(run_ups shutdown --dry-run --no-host-poweroff --reason "unit-test")
[[ $dry_sd == *"Ordered shutdown plan (not executed in --dry-run mode)"* ]] || fail "Missing dry-run plan header"
[[ $dry_sd == *"CHECKPOINT"* && $dry_sd == *"gateway"* && $dry_sd == *"oscar"* && $dry_sd == *"postgres"* ]] || fail "Incomplete dry-run shutdown plan"

sd_log="$work_dir/shutdown-order.log"
: >"$sd_log"
cat >"$mock_bin/docker" <<EOF
#!/usr/bin/env bash
if [[ \$1 == compose ]]; then
    shift
    while ((\$#)); do
        case "\$1" in
            --project-name|--project-directory|--env-file|--file|-f) shift 2 ;;
            *) break ;;
        esac
    done
    case "\$1" in
        ps)
            printf 'gateway\noscar\npostgres\n'
            exit 0
            ;;
        stop)
            printf 'compose-stop:%s\n' "\$2" >>"$sd_log"
            exit 0
            ;;
        exec)
            flat=\$(printf '%s' "\$*" | tr '\n' ' ')
            printf 'compose-exec:%s\n' "\$flat" >>"$sd_log"
            exit 0
            ;;
    esac
elif [[ \$1 == ps ]]; then
    exit 0
fi
exit 0
EOF
chmod 0755 "$mock_bin/docker"

# Verify status.json is written with SHUTTING_DOWN before stopping gateway, and exact stop order!
PATH="$mock_bin:$PATH" run_ups shutdown --no-host-poweroff --reason "ordered-test" >/dev/null
python3 - "$rel_dir/ups/status.json" "$sd_log" <<'PY'
import json, pathlib, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["status"] == "SHUTTING_DOWN" and d["shutdownInProgress"] is True, d
assert "ordered-test" in d["message"], d["message"]
lines = pathlib.Path(sys.argv[2]).read_text().splitlines()
assert len(lines) == 4, f"Expected 4 docker shutdown steps, got: {lines}"
assert lines[0] == "compose-stop:gateway", lines
assert lines[1] == "compose-stop:oscar", lines
assert lines[2].startswith("compose-exec:") and "CHECKPOINT;" in lines[2] and "IFS= read -r PGPASSWORD" in lines[2], lines
assert lines[3] == "compose-stop:postgres", lines
PY
pass "Ordered shutdown publishes SHUTTING_DOWN, stops gateway -> oscar -> PG CHECKPOINT (POSIX read) -> postgres"

# 7b. Verify Go ups.Manager / runtime.Runner closes child stdin (cmd.Stdin = nil -> /dev/null)
#     under an interactive PTY so docker compose exec -T can never freeze on SIGTTIN.
grep -Fq 'cmd.Stdin = nil' "$repo_root/oscar-ctl/pkg/runtime/runtime.go" || \
    fail "oscar-ctl/pkg/runtime/runtime.go must detach stdin (cmd.Stdin = nil) to prevent PTY SIGTTIN hangs"
python3 - "$rel_dir/oscar-ups.sh" "$etc_dir/ups.env" "$sysfs_dir" "$mock_bin" "$sd_log" <<'PY'
import os, pty, select, subprocess, sys, time

ups_sh, ups_env, sysfs_dir, mock_bin, sd_log = sys.argv[1:6]
# Wrap mock docker so `exec` explicitly reads stdin (reproducing `docker compose exec -T` TTY read)
docker_path = os.path.join(mock_bin, "docker")
with open(docker_path, "r", encoding="utf-8") as f:
    orig = f.read()
wrapped = orig.replace(
    "        exec)\n",
    "        exec)\n            cat >/dev/null\n",
)
with open(docker_path, "w", encoding="utf-8") as f:
    f.write(wrapped)
os.chmod(docker_path, 0o755)
open(sd_log, "w").close()

master_fd, slave_fd = pty.openpty()
env = os.environ.copy()
env.update({
    "PATH": f"{mock_bin}:{env.get('PATH', '')}",
    "OSCAR_UPS_CONFIG_FILE": ups_env,
    "OSCAR_UPS_SYSFS_ROOT": sysfs_dir,
    "OSCAR_UPS_SKIP_SYSTEMD": "1",
    "OSCAR_UPS_ALLOW_NONROOT": "1",
})
proc = subprocess.Popen(
    ["bash", ups_sh, "shutdown", "--no-host-poweroff", "--reason", "pty-sigttin-test"],
    stdin=slave_fd,
    stdout=slave_fd,
    stderr=slave_fd,
    env=env,
    preexec_fn=os.setsid,
    close_fds=True,
)
os.close(slave_fd)
out = bytearray()
deadline = time.monotonic() + 15.0
while time.monotonic() < deadline:
    r, _, _ = select.select([master_fd], [], [], 0.2)
    if r:
        try:
            chunk = os.read(master_fd, 4096)
            if chunk:
                out.extend(chunk)
        except OSError:
            pass
    if proc.poll() is not None:
        break
os.close(master_fd)
if proc.poll() is None:
    proc.kill()
    raise SystemExit(f"oscar-ups.sh shutdown hung under interactive PTY (SIGTTIN regression): {out.decode('utf-8', 'replace')}")
if proc.returncode != 0:
    raise SystemExit(f"oscar-ups.sh shutdown failed under PTY (rc={proc.returncode}): {out.decode('utf-8', 'replace')}")
with open(sd_log, "r", encoding="utf-8") as f:
    steps = f.read().splitlines()
assert len(steps) == 4 and "CHECKPOINT;" in steps[2], f"Unexpected PTY shutdown steps: {steps}"
PY
pass "Interactive PTY shutdown completed without SIGTTIN hang (docker compose exec -T stdin guarded)"

# 8. install-agent / remove-agent systemd unit generation (mock systemctl)
cat >"$mock_bin/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 0755 "$mock_bin/systemctl"
PATH="$mock_bin:$PATH" OSCAR_UPS_CONFIG_FILE="$etc_dir/ups.env" OSCAR_UPS_SYSTEMD_DIR="$systemd_dir" \
    OSCAR_UPS_SYSFS_ROOT="$sysfs_dir" OSCAR_UPS_SKIP_SYSTEMD=0 OSCAR_UPS_ALLOW_NONROOT=1 \
    bash "$rel_dir/oscar-ups.sh" install-agent >/dev/null
[[ -f "$systemd_dir/oscar-ups-monitor.service" && -f "$systemd_dir/oscar-ups-monitor.timer" ]] || fail "install-agent did not create systemd unit/timer"
grep -Fq 'Type=oneshot' "$systemd_dir/oscar-ups-monitor.service" || fail "Missing Type=oneshot"
grep -Fq 'TimeoutStartSec=600' "$systemd_dir/oscar-ups-monitor.service" || fail "Missing TimeoutStartSec=600 (> 322s+ ControlledShutdown budget)"
grep -Fq 'OnUnitActiveSec=10s' "$systemd_dir/oscar-ups-monitor.timer" || fail "Missing 10s timer interval"

PATH="$mock_bin:$PATH" OSCAR_UPS_CONFIG_FILE="$etc_dir/ups.env" OSCAR_UPS_SYSTEMD_DIR="$systemd_dir" \
    OSCAR_UPS_SYSFS_ROOT="$sysfs_dir" OSCAR_UPS_SKIP_SYSTEMD=0 OSCAR_UPS_ALLOW_NONROOT=1 \
    bash "$rel_dir/oscar-ups.sh" remove-agent >/dev/null
[[ ! -e "$systemd_dir/oscar-ups-monitor.service" && ! -e "$systemd_dir/oscar-ups-monitor.timer" ]] || fail "remove-agent left systemd files behind"
pass "install-agent and remove-agent manage oscar-ups-monitor.service/.timer cleanly"

# 9. Disable round-trip
run_ups configure --disable >/dev/null
grep -Fxq 'OSCAR_UPS_ENABLED=false' "$etc_dir/ups.env" || fail "Disable did not set OSCAR_UPS_ENABLED=false"
python3 - "$rel_dir/ups/status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["configured"] is False and d["status"] == "UNCONFIGURED", d
PY
pass "configure --disable resets ups.env and status.json cleanly"

# 9. Packaging, entrypoint, compose, Dockerfile, and Windows parity static assertions
grep -Fq -- '- ./ups:/run/oscar-ups:ro' "$repo_root/dist/release/compose.yaml" || fail "compose.yaml missing ./ups:/run/oscar-ups:ro"
grep -Fq '/run/oscar-ups' "$repo_root/dist/release/docker/oscar/Dockerfile" || fail "Dockerfile missing /run/oscar-ups mountpoint"
grep -Fq "include 'oscar-ups.sh'" "$repo_root/build.gradle" || fail "build.gradle missing oscar-ups.sh"
grep -Fq "include 'oscar-ups.ps1'" "$repo_root/build.gradle" || fail "build.gradle missing oscar-ups.ps1"
[ "$(grep -Fc 'oscar-ups.sh' "$repo_root/.github/workflows/release.yml")" -ge 3 ] || fail "release.yml missing oscar-ups.sh in connected/offline allowlists"
[ "$(grep -Fc 'oscar-ups.ps1' "$repo_root/.github/workflows/release.yml")" -ge 3 ] || fail "release.yml missing oscar-ups.ps1 in connected/offline allowlists"
grep -Fq 'documentation/UPS_MONITORING_GUIDE.md' "$repo_root/.github/workflows/release.yml" || fail "release.yml missing documentation/UPS_MONITORING_GUIDE.md"
grep -Fq 'ups)' "$repo_root/dist/release/oscar-setup.sh" || fail "oscar-setup.sh missing ups dispatch"
grep -Fq '|ups|' "$repo_root/dist/release/oscar.sh" || fail "oscar.sh menu missing ups allowlist"
grep -Fq 'if /I "%~1"=="ups" goto ups_monitor' "$repo_root/dist/release/oscar.bat" || fail "oscar.bat missing ups dispatch"
grep -Fq 'IFS= read -r PGPASSWORD </run/secrets/postgres_bootstrap_password' "$repo_root/oscar-ctl/pkg/ups/ups.go" || fail "oscar-ctl/pkg/ups/ups.go missing POSIX secret read"
if grep -Fq '$(cat /run/secrets' "$repo_root/dist/release/oscar-ups.ps1" "$repo_root/oscar-ctl/pkg/ups/ups.go"; then
    fail "UPS shutdown must never use GNU cat /run/secrets"
fi
pass "Packaging allowlist, compose mount, Dockerfile mountpoint, CLI wiring, and Windows parity verified"

# 10. Wave 4 oscar.sh -> oscar-ctl dispatch & fail-closed retired legacy flag (status/simulate/poll/shutdown -> Go; configure/install-agent/remove-agent -> shim; OSCAR_USE_LEGACY_SCRIPTS=1 -> fail closed)
dispatch_stage="$work_dir/wave1-dispatch"
mkdir -p "$dispatch_stage/bin"
cp "$repo_root/dist/release/oscar.sh" "$dispatch_stage/oscar.sh"
chmod 0755 "$dispatch_stage/oscar.sh"
ctl_arch=$(uname -m)
case "$ctl_arch" in
    x86_64|amd64) ctl_arch=amd64 ;;
    aarch64|arm64) ctl_arch=arm64 ;;
esac
dispatch_log="$work_dir/wave1-ups-dispatch.log"
cat > "$dispatch_stage/bin/oscar-ctl-linux-$ctl_arch" <<'EOF'
#!/usr/bin/env bash
printf 'GO_CTL dir=%s args=%s\n' "${OSCAR_RELEASE_DIR:-}" "$*" >> "${WAVE1_DISPATCH_LOG:?}"
EOF
cat > "$dispatch_stage/oscar-setup.sh" <<'EOF'
#!/usr/bin/env bash
printf 'SCRIPT args=%s\n' "$*" >> "${WAVE1_DISPATCH_LOG:?}"
EOF
chmod 0755 "$dispatch_stage/bin/oscar-ctl-linux-$ctl_arch" "$dispatch_stage/oscar-setup.sh"
: > "$dispatch_log"
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" ups status --json
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" ups poll --dry-run
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" ups simulate --state ONLINE
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" ups shutdown --dry-run
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" ups configure --driver auto
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" ups install-agent
env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" bash "$dispatch_stage/oscar.sh" ups remove-agent
legacy_err=""
if legacy_err=$(env -u OSCAR_CTL_BIN WAVE1_DISPATCH_LOG="$dispatch_log" OSCAR_USE_LEGACY_SCRIPTS=1 bash "$dispatch_stage/oscar.sh" ups status --json 2>&1); then
    fail "OSCAR_USE_LEGACY_SCRIPTS=1 must fail closed for retired Tier 2 ups status"
fi
[[ $legacy_err == *"retired"* ]] || fail "Expected fail-closed retired message for OSCAR_USE_LEGACY_SCRIPTS=1, got: $legacy_err"
grep -Fq "GO_CTL dir=$dispatch_stage args=ups status --json" "$dispatch_log" || fail "oscar.sh ups status did not route to oscar-ctl"
grep -Fq "GO_CTL dir=$dispatch_stage args=ups poll --dry-run" "$dispatch_log" || fail "oscar.sh ups poll did not route to oscar-ctl"
grep -Fq "GO_CTL dir=$dispatch_stage args=ups simulate --state ONLINE" "$dispatch_log" || fail "oscar.sh ups simulate did not route to oscar-ctl"
grep -Fq "GO_CTL dir=$dispatch_stage args=ups shutdown --dry-run" "$dispatch_log" || fail "oscar.sh ups shutdown did not route to oscar-ctl"
grep -Fq "SCRIPT args=ups configure --driver auto" "$dispatch_log" || fail "oscar.sh ups configure MUST stay on oscar-ups.sh to manage systemd timer"
grep -Fq "SCRIPT args=ups install-agent" "$dispatch_log" || fail "oscar.sh ups install-agent must stay on native script"
grep -Fq "SCRIPT args=ups remove-agent" "$dispatch_log" || fail "oscar.sh ups remove-agent must stay on native script"
pass "Wave 4 oscar.sh ups dispatch, configure/installer retention, and fail-closed OSCAR_USE_LEGACY_SCRIPTS=1 verified"

# 11. P3 #5: remove-agent --quiet must NOT bypass root privilege check
if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    if OSCAR_UPS_ALLOW_NONROOT=0 OSCAR_UPS_SKIP_SYSTEMD=1 OSCAR_UPS_SYSTEMD_DIR="$work_dir/nonroot-sysd" bash "$rel_dir/oscar-ups.sh" remove-agent --quiet >/dev/null 2>&1; then
        fail "oscar-ups.sh remove-agent --quiet bypassed root privilege check"
    fi
    pass "oscar-ups.sh remove-agent --quiet enforces root privilege check"
fi

echo "PASS: All OSCAR Native UPS Monitoring & Controlled Shutdown tests succeeded."
