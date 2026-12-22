#!/usr/bin/env bash
# Deterministic unit & regression test suite for OSCAR v4.4.0 (Gelato)
# Linux, Compose, Gateway, USB Backup, Storage, and Ubuntu SCADA Hardening
# (#255, #256, #257, #258, #260, #261).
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
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-v440-gelato-linux.XXXXXX")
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

echo "=== OSCAR v4.4.0 (Gelato) Linux, Compose, Gateway, Backup & Storage Suite ==="

# ------------------------------------------------------------------------------
# 1. Compose PID/OOM caps, host-ipc mount, Dockerfile mountpoint, Nginx 512k buffer
# ------------------------------------------------------------------------------
echo "--- [1/5] Compose, Dockerfile, .env.example & Nginx Gateway invariants (#256, #260, #261) ---"
python3 - "$repo_root/dist/release" <<'PY' || fail "Static Compose/Gateway/Dockerfile checks failed"
import pathlib, re, sys

rel = pathlib.Path(sys.argv[1])

# #261: Nginx client_body_buffer_size 512k + MQTT proxy_buffering off
conf = (rel / "docker/gateway/default.conf").read_text(encoding="utf-8")
assert "client_body_buffer_size 512k;" in conf, "Missing client_body_buffer_size 512k; in default.conf"
mqtt = re.search(r"location\s+\^~\s+/sensorhub/mqtt\s*\{([^}]*)\}", conf, re.S)
assert mqtt and "proxy_buffering off;" in mqtt.group(1), "proxy_buffering off missing in /sensorhub/mqtt"

# #258: OSCAR_KEEP_PRIOR_RELEASES=1 in .env.example
env_ex = (rel / ".env.example").read_text(encoding="utf-8")
assert "\nOSCAR_KEEP_PRIOR_RELEASES=1\n" in ("\n" + env_ex + "\n"), "Missing OSCAR_KEEP_PRIOR_RELEASES=1 in .env.example"

# Dockerfile creates /run/oscar-host-ipc alongside /var/lib/oscar /run/oscar-native
dockerfile = (rel / "docker/oscar/Dockerfile").read_text(encoding="utf-8")
assert "/var/lib/oscar /run/oscar-native /run/oscar-host-ipc" in dockerfile, "Dockerfile missing /run/oscar-host-ipc"

# Zero docker.sock across all compose files
forbidden_sock = "docker" + ".sock"
for name in ("compose.yaml", "compose.tunnel.yaml", "compose.sandbox.yaml"):
    txt = (rel / name).read_text(encoding="utf-8")
    assert forbidden_sock not in txt, f"Forbidden socket mount in {name}"

try:
    import yaml
except ImportError:
    yaml = None

if yaml is not None:
    c_main = yaml.safe_load((rel / "compose.yaml").read_text(encoding="utf-8"))
    svcs = c_main["services"]
    assert svcs["gateway"]["pids_limit"] == 256 and svcs["gateway"]["oom_score_adj"] == 300
    assert svcs["oscar"]["pids_limit"] == 1024 and svcs["oscar"]["oom_score_adj"] == 100
    assert svcs["postgres"]["pids_limit"] == 512 and svcs["postgres"]["oom_score_adj"] == 0
    assert svcs["postgres"]["shm_size"] == "256m"
    assert "PGDATA" not in svcs["postgres"]["environment"], "Compose must not override native PG19 PGDATA"
    assert "postgres_data:/var/lib/postgresql" in svcs["postgres"]["volumes"]
    assert "${OSCAR_HOST_IPC_DIR:-./host-ipc}:/run/oscar-host-ipc:rw" in svcs["oscar"]["volumes"]
    assert svcs["postgres"]["oom_score_adj"] < svcs["oscar"]["oom_score_adj"] < svcs["gateway"]["oom_score_adj"]

    c_tun = yaml.safe_load((rel / "compose.tunnel.yaml").read_text(encoding="utf-8"))
    assert c_tun["services"]["tunnel"]["pids_limit"] == 256
    assert c_tun["services"]["tunnel"]["oom_score_adj"] == 500

    c_sb = yaml.safe_load((rel / "compose.sandbox.yaml").read_text(encoding="utf-8"))
    for sname, expected_pids in (("gateway", 256), ("oscar", 512), ("postgres", 256)):
        assert c_sb["services"][sname]["pids_limit"] == expected_pids
        assert c_sb["services"][sname]["oom_score_adj"] == 500
else:
    c_main_txt = (rel / "compose.yaml").read_text(encoding="utf-8")
    assert "${OSCAR_HOST_IPC_DIR:-./host-ipc}:/run/oscar-host-ipc:rw" in c_main_txt
    assert "pids_limit: 1024" in c_main_txt
    assert "oom_score_adj: 100" in c_main_txt
PY
pass "Compose PID/OOM caps, host-ipc bind mount, Dockerfile mountpoint, .env.example, and Nginx 512k body buffer verified"

# ------------------------------------------------------------------------------
# 2. Zero-idle-poll ./host-ipc provisioning & resolution across all 4 agents (#256)
# ------------------------------------------------------------------------------
echo "--- [2/5] Zero-idle-poll ./host-ipc creation & resolution across all 4 bridge agents (#256) ---"
ipc_root="$work_dir/ipc-test"
ipc_deploy="$ipc_root/deploy"
ipc_nodocker="$ipc_root/no-docker-bin"
mkdir -p "$ipc_deploy" "$ipc_nodocker"
cat >"$ipc_nodocker/docker" <<'EOF'
#!/usr/bin/env bash
printf 'ERROR: docker MUST NOT be invoked when ./host-ipc exists!\n' >&2
exit 99
EOF
chmod 0755 "$ipc_nodocker/docker"
printf 'OSCAR_VERSION=4.4.0\n' >"$ipc_deploy/.env"
for s in oscar-common.sh oscar-setup.sh oscar-usb-backup.sh oscar-sandbox.sh oscar-host-admin.sh oscar-update.sh; do
    cp "$repo_root/dist/release/$s" "$ipc_deploy/$s"
    chmod 0755 "$ipc_deploy/$s"
done

# 2a. oscar-setup.sh ensure_host_ipc_directories creates all 4 subdirs and rejects symlinks
bash -c '
    set -Eeuo pipefail
    script_dir=$1
    fail() { printf "ERR: %s\n" "$*" >&2; exit 1; }
    eval "$(sed -n "/^get_env_value()/,/^}/p" "$script_dir/oscar-setup.sh")"
    eval "$(sed -n "/^assert_safe_creatable_directory_path()/,/^}/p" "$script_dir/oscar-setup.sh")"
    eval "$(sed -n "/^resolve_host_ipc_dir()/,/^}/p" "$script_dir/oscar-setup.sh")"
    eval "$(sed -n "/^ensure_host_ipc_directories()/,/^}/p" "$script_dir/oscar-setup.sh")"
    ensure_host_ipc_directories
' _ "$ipc_deploy"
for sub in usb-backup-control sandbox-control host-admin-control update-control; do
    [[ -d "$ipc_deploy/host-ipc/$sub" && ! -L "$ipc_deploy/host-ipc/$sub" ]] || fail "Missing host-ipc subdir: $sub"
done

# 2b. All 4 bridge agents resolve ./host-ipc/<subdir> with ZERO docker calls:
#     - Native bash scripts (oscar-usb-backup.sh, oscar-sandbox.sh) via resolve_control_dir
#     - Go-backed slim shims (oscar-host-admin.sh, oscar-update.sh) via live process-once / channel
for pair in \
    "oscar-usb-backup.sh|usb-backup-control" \
    "oscar-sandbox.sh|sandbox-control"; do
    script_name=${pair%%|*}
    ctrl_name=${pair#*|}
    resolved=$(PATH="$ipc_nodocker:/usr/bin:/bin" bash -c '
        set -Eeuo pipefail
        script_dir=$1; script_file=$2
        prod_state_volume=oscar_oscar_state
        state_volume=oscar_oscar_state
        eval "$(sed -n "/^env_value()/,/^}/p" "$script_file")"
        eval "$(sed -n "/^resolve_host_ipc_dir()/,/^}/p" "$script_file")"
        eval "$(sed -n "/^resolve_control_dir()/,/^}/p" "$script_file")"
        resolve_control_dir
    ' _ "$ipc_deploy" "$ipc_deploy/$script_name")
    [[ $resolved == "$ipc_deploy/host-ipc/$ctrl_name" ]] || fail "$script_name resolved unexpected ctrl_dir: $resolved"
done

PATH="$ipc_nodocker:/usr/bin:/bin" \
OSCAR_HOST_ADMIN_ALLOW_NONROOT=1 \
OSCAR_HOST_ADMIN_SKIP_SYSTEMD=1 \
OSCAR_HOST_ADMIN_LOCK_FILE="$ipc_root/ha.lock" \
    bash "$ipc_deploy/oscar-host-admin.sh" process-once
[[ -f "$ipc_deploy/host-ipc/host-admin-control/status.json" && ! -L "$ipc_deploy/host-ipc/host-admin-control/status.json" ]] \
    || fail "oscar-host-admin.sh did not write ./host-ipc/host-admin-control/status.json with zero docker calls"

printf '{"channel":"stable","updatedAt":"2026-12-01T00:00:00Z"}\n' >"$ipc_deploy/host-ipc/update-control/channel.json"
upd_chan=$(env -u OSCAR_UPDATE_CONTROL_DIR PATH="$ipc_nodocker:/usr/bin:/bin" \
    OSCAR_UPDATE_ALLOW_NONROOT=1 \
    bash "$ipc_deploy/oscar-update.sh" channel)
[[ $upd_chan == "stable" ]] || fail "oscar-update.sh did not read ./host-ipc/update-control/channel.json with zero docker calls (got '$upd_chan')"

# 2c. Symlinked ./host-ipc or ./host-ipc/<subdir> fails closed across all 4 bridge agents + oscar-setup.sh
mkdir -p "$ipc_root/evil-target"
rm -rf "$ipc_deploy/host-ipc/update-control"
ln -s "$ipc_root/evil-target" "$ipc_deploy/host-ipc/update-control"
if bash -c '
    set -Eeuo pipefail
    script_dir=$1
    fail() { printf "ERR: %s\n" "$*" >&2; exit 1; }
    eval "$(sed -n "/^get_env_value()/,/^}/p" "$script_dir/oscar-setup.sh")"
    eval "$(sed -n "/^assert_safe_creatable_directory_path()/,/^}/p" "$script_dir/oscar-setup.sh")"
    eval "$(sed -n "/^resolve_host_ipc_dir()/,/^}/p" "$script_dir/oscar-setup.sh")"
    eval "$(sed -n "/^ensure_host_ipc_directories()/,/^}/p" "$script_dir/oscar-setup.sh")"
    ensure_host_ipc_directories
' _ "$ipc_deploy" >/dev/null 2>&1; then
    fail "oscar-setup.sh ensure_host_ipc_directories accepted symlinked host-ipc/update-control!"
fi

rm -rf "$ipc_deploy/host-ipc"
ln -s "$ipc_root/evil-target" "$ipc_deploy/host-ipc"
for script_name in oscar-usb-backup.sh oscar-sandbox.sh; do
    rc=0
    PATH="$ipc_nodocker:/usr/bin:/bin" bash -c '
        set -Eeuo pipefail
        script_dir=$1; script_file=$2
        prod_state_volume=oscar_oscar_state
        state_volume=oscar_oscar_state
        eval "$(sed -n "/^env_value()/,/^}/p" "$script_file")"
        eval "$(sed -n "/^resolve_host_ipc_dir()/,/^}/p" "$script_file")"
        eval "$(sed -n "/^resolve_control_dir()/,/^}/p" "$script_file")"
        resolve_control_dir
    ' _ "$ipc_deploy" "$ipc_deploy/$script_name" >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "$script_name did not return exit 2 on symlinked ./host-ipc (got $rc)"
done
if PATH="$ipc_nodocker:/usr/bin:/bin" \
   OSCAR_HOST_ADMIN_ALLOW_NONROOT=1 \
   OSCAR_HOST_ADMIN_SKIP_SYSTEMD=1 \
   OSCAR_HOST_ADMIN_LOCK_FILE="$ipc_root/ha.lock" \
   bash "$ipc_deploy/oscar-host-admin.sh" process-once >/dev/null 2>&1; then
    fail "oscar-host-admin.sh accepted symlinked ./host-ipc!"
fi
if env -u OSCAR_UPDATE_CONTROL_DIR PATH="$ipc_nodocker:/usr/bin:/bin" \
   OSCAR_UPDATE_ALLOW_NONROOT=1 \
   OSCAR_UPDATE_LOCK_DIR="$ipc_root/upd.lock" \
   bash "$ipc_deploy/oscar-update.sh" poll-bridge >/dev/null 2>&1; then
    fail "oscar-update.sh accepted symlinked ./host-ipc!"
fi
pass "All 4 bridge agents + oscar-setup.sh resolve ./host-ipc with ZERO docker calls and fail closed on symlinks"

# ------------------------------------------------------------------------------
# 3. USB Backup engine scaling, v2/events, closed-month & archive short-circuiting,
#    transient queue excludes, last-verify.json, container caps & orphan sweep (#255, #257)
# ------------------------------------------------------------------------------
echo "--- [3/5] USB Backup engine scaling, v2/events, transient excludes, last-verify.json & caps (#255, #257) ---"

# 3a. Static & runtime checks on oscar-usb-backup.sh
python3 - "$repo_root/dist/release/oscar-usb-backup.sh" <<'PY' || fail "oscar-usb-backup.sh static caps/flags check failed"
import pathlib, re, sys
txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "OSCAR_USB_FULL_STATE_SCAN_INTERVAL_SECONDS:-604800" in txt, "Missing 7-day (604800s) default scan interval"
assert "--full-reconcile" in txt, "Missing --full-reconcile flag"
assert "com.oscar.ephemeral=usb-stage" in txt, "Missing com.oscar.ephemeral=usb-stage volume label"
assert "vacuumdb --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2" in txt, "Missing post-restore vacuumdb --analyze-in-stages"

# Every docker run invoking /engine.sh must specify bounded memory, pids-limit, and oom-score-adj
for m in re.finditer(r"docker run[\s\S]{0,1200}?/engine\.sh", txt):
    block = m.group(0)
    assert "--memory=512m" in block, f"Missing --memory=512m in engine docker run:\n{block}"
    assert "--pids-limit=256" in block, f"Missing --pids-limit=256 in engine docker run:\n{block}"
    assert "--oom-score-adj=500" in block, f"Missing --oom-score-adj=500 in engine docker run:\n{block}"
PY

# 3b. Exercise cleanup_orphaned_usb_stage_volumes in oscar-usb-backup.sh
usb_vol_mock="$work_dir/usb-vol-mock"
usb_vol_log="$work_dir/usb-vol.log"
mkdir -p "$usb_vol_mock"
: >"$usb_vol_log"
old_vol_ts=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=36)).strftime("%Y-%m-%dT%H:%M:%SZ"))')
fresh_vol_ts=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ"))')
cat >"$usb_vol_mock/docker" <<EOF
#!/usr/bin/env bash
printf 'docker %s\n' "\$*" >>"$usb_vol_log"
case "\${1:-} \${2:-}" in
    "volume ls")
        printf 'oscar_oscar_state\noscar_usb_pgstage_stale\noscar_usb_pgverify_stale\noscar_usb_pgstage_fresh\noscar_usb_pgstage_busy\n'
        ;;
    "ps -a")
        if [[ \$* == *"volume=oscar_usb_pgstage_busy"* ]]; then
            printf 'busy-container-id\n'
        fi
        ;;
    "volume inspect")
        case "\${*: -1}" in
            oscar_usb_pgstage_stale|oscar_usb_pgverify_stale|oscar_usb_pgstage_busy) printf '%s\n' "$old_vol_ts" ;;
            oscar_usb_pgstage_fresh) printf '%s\n' "$fresh_vol_ts" ;;
        esac
        ;;
esac
EOF
chmod 0755 "$usb_vol_mock/docker"
PATH="$usb_vol_mock:/usr/bin:/bin" bash -c '
    set -Eeuo pipefail
    eval "$(sed -n "/^cleanup_orphaned_usb_stage_volumes()/,/^}/p" "$1")"
    cleanup_orphaned_usb_stage_volumes
' _ "$repo_root/dist/release/oscar-usb-backup.sh"
grep -Fq 'docker volume rm oscar_usb_pgstage_stale' "$usb_vol_log" || fail "Stale >24h pgstage volume not pruned"
grep -Fq 'docker volume rm oscar_usb_pgverify_stale' "$usb_vol_log" || fail "Stale >24h pgverify volume not pruned"
if grep -Eq 'docker volume rm (oscar_oscar_state|oscar_usb_pgstage_fresh|oscar_usb_pgstage_busy)' "$usb_vol_log"; then
    fail "Protected/fresh/busy volume was wrongly pruned in oscar-usb-backup.sh!"
fi

# 3c. Live execution of oscar-usb-backup-engine.sh
eng_root="$work_dir/engine-test"
eng_usb="$eng_root/usb"
eng_arch="$eng_root/archive"
eng_state="$eng_root/state"
eng_deploy="$eng_root/deploy"
eng_key="$eng_root/backup-key.txt"
cur_ym=$(date -u +%Y/%m)
today_ymd=$(date -u +%Y-%m-%d)
mkdir -p \
    "$eng_usb/OSCAR-Backup/packs/postgres" \
    "$eng_usb/OSCAR-Backup/packs/archive" \
    "$eng_usb/OSCAR-Backup/packs/state" \
    "$eng_usb/OSCAR-Backup/snapshots" \
    "$eng_arch/datasets/observations/date=2025-01-01/profile=RAW_GATED" \
    "$eng_arch/datasets/observations/date=${today_ymd}/profile=RAW_GATED" \
    "$eng_state/files/videos/retained-media/v1/events/2024/01" \
    "$eng_state/files/videos/retained-media/v2/events/2024/01" \
    "$eng_state/files/videos/retained-media/v2/events/${cur_ym}" \
    "$eng_state/files/videos/retained-media/v1/catalog-queue" \
    "$eng_state/files/videos/retained-media/v2/catalog-queue" \
    "$eng_state/files/videos/retained-media/v2/pressure-queue" \
    "$eng_state/files/videos/retained-media/v2/deletion-index" \
    "$eng_state/files/videos/retained-media/v2/retention-processed-index" \
    "$eng_state/files/dailyfiles/2024/01" \
    "$eng_state/.moduledata" \
    "$eng_deploy/secrets" "$eng_deploy/tls"

printf 'PARQUET_OLD\n' >"$eng_arch/datasets/observations/date=2025-01-01/profile=RAW_GATED/gen-old.parquet"
printf 'PARQUET_TODAY\n' >"$eng_arch/datasets/observations/date=${today_ymd}/profile=RAW_GATED/gen-now.parquet"
printf 'v1-old-jpg\n' >"$eng_state/files/videos/retained-media/v1/events/2024/01/v1-old.jpg"
printf 'v2-old-jpg\n' >"$eng_state/files/videos/retained-media/v2/events/2024/01/v2-old.jpg"
printf 'v2-cur-jpg\n' >"$eng_state/files/videos/retained-media/v2/events/${cur_ym}/v2-cur.jpg"
printf 'daily-old\n' >"$eng_state/files/dailyfiles/2024/01/old.csv"
printf '{"site":"gelato"}\n' >"$eng_state/config.json"
printf 'queue-v1\n' >"$eng_state/files/videos/retained-media/v1/catalog-queue/q1.dat"
printf 'queue-v2\n' >"$eng_state/files/videos/retained-media/v2/catalog-queue/q2.dat"
printf 'pressure-v2\n' >"$eng_state/files/videos/retained-media/v2/pressure-queue/p2.dat"
printf 'delidx-v2\n' >"$eng_state/files/videos/retained-media/v2/deletion-index/d2.dat"
printf 'retidx-v2\n' >"$eng_state/files/videos/retained-media/v2/retention-processed-index/r2.dat"

eng_dep="33333333-4444-4555-8666-777777777777"
printf 'OSCAR_VERSION=4.4.0\nOSCAR_DEPLOYMENT_ID=%s\n' "$eng_dep" >"$eng_deploy/.env"
printf 'admin\n' >"$eng_deploy/secrets/oscar-admin-password.txt"
printf 'db\n' >"$eng_deploy/secrets/oscar-db-password.txt"
printf 'pg\n' >"$eng_deploy/secrets/postgres-bootstrap-password.txt"
openssl rand -base64 48 | tr -d '\n' >"$eng_key"; printf '\n' >>"$eng_key"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=gelato.local" \
    -keyout "$eng_deploy/tls/server.key" -out "$eng_deploy/tls/server.crt" >/dev/null 2>&1
cp "$repo_root/dist/release/oscar-common.sh" "$eng_deploy/"
cp "$repo_root/dist/release/oscar-usb-backup.sh" "$eng_deploy/"
cp "$repo_root/dist/release/oscar-usb-backup-engine.sh" "$eng_deploy/"

run_eng() {
    OSCAR_USB_ENGINE_SCRATCH="$eng_root/scratch" \
    OSCAR_USB_ENGINE_BACKUP_DIR="$eng_usb" \
    OSCAR_USB_ENGINE_ARCHIVE_DIR="$eng_arch" \
    OSCAR_USB_ENGINE_STATE_DIR="$eng_state" \
    OSCAR_USB_ENGINE_DEPLOYMENT_DIR="$eng_deploy" \
    OSCAR_USB_ENGINE_KEY_FILE="$eng_key" \
    bash "$repo_root/dist/release/oscar-usb-backup-engine.sh" "$@"
}

make_pg() {
    local sid=$1 rel="packs/postgres/pg-${1}.tar" full
    full="$eng_usb/OSCAR-Backup/$rel"
    mkdir -p "$eng_root/pg-$sid"
    printf '19\n' >"$eng_root/pg-$sid/PG_VERSION"
    tar -C "$eng_root/pg-$sid" -cf "$full" .
    local sha
    sha=$(sha256sum "$full" | awk '{print $1}')
    printf '%s  pg-%s.tar\n' "$sha" "$sid" >"$full.sha256"
    printf '%s|%s\n' "$rel" "$sha"
}

# Baseline full snapshot
s1="20261209T010000Z-aaaa1111"
IFS='|' read -r pg1_rel pg1_sha <<<"$(make_pg "$s1")"
run_eng pack-sync "$s1" "$eng_dep" "4.4.0" "continual" "0/1000" "11111111-1111-4111-8111-111111111111" "2026-12-09T01:00:00Z" "$pg1_rel" "$pg1_sha" "full"
v1_out=$(run_eng verify-snapshot false "$s1")
[[ $v1_out == "$s1" ]] || fail "verify-snapshot stdout contract broken: '$v1_out'"
mv "$eng_usb/OSCAR-Backup/snapshots/$s1.partial" "$eng_usb/OSCAR-Backup/snapshots/$s1"
run_eng commit-latest "$s1" "2026-12-09T01:00:00Z"

# Verify last-verify.json written with passed=true
python3 - "$eng_usb/OSCAR-Backup/last-verify.json" "$s1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["schemaVersion"] == 1 and d["passed"] is True and d["snapshotId"] == sys.argv[2], d
PY

# Verify v1/events and v2/events are in catalog.tsv (immutable packs), NOT mutable-state.tar, and transient queues are excluded
grep -Fq 'files/videos/retained-media/v1/events/2024/01/v1-old.jpg' "$eng_usb/OSCAR-Backup/packs/state/catalog.tsv" || fail "v1/events missing from state catalog"
grep -Fq 'files/videos/retained-media/v2/events/2024/01/v2-old.jpg' "$eng_usb/OSCAR-Backup/packs/state/catalog.tsv" || fail "v2/events old missing from state catalog"
grep -Fq "files/videos/retained-media/v2/events/${cur_ym}/v2-cur.jpg" "$eng_usb/OSCAR-Backup/packs/state/catalog.tsv" || fail "v2/events current missing from state catalog"
mut_list=$(tar -tf "$eng_usb/OSCAR-Backup/snapshots/$s1/mutable-state.tar")
grep -Fq 'config.json' <<<"$mut_list" || fail "config.json missing from mutable-state.tar"
for excl in v1-old.jpg v2-old.jpg v2-cur.jpg catalog-queue pressure-queue deletion-index retention-processed-index; do
    if grep -Fq "$excl" <<<"$mut_list"; then
        fail "Excluded immutable/transient path leaked into mutable-state.tar: $excl"
    fi
done

# Backdate old archive + old 2024/01 closed-month dir mtimes prior to since.marker, then test incremental pruning
touch -d '2025-01-02T00:00:00Z' \
    "$eng_arch/datasets/observations/date=2025-01-01/profile=RAW_GATED/gen-old.parquet" \
    "$eng_arch/datasets/observations/date=2025-01-01/profile=RAW_GATED" \
    "$eng_arch/datasets/observations/date=2025-01-01" \
    "$eng_arch/datasets/observations" \
    "$eng_usb/OSCAR-Backup/packs/archive/archive-2025-01-01.tar"
old_arch_mt_before=$(stat -c '%Y' "$eng_usb/OSCAR-Backup/packs/archive/archive-2025-01-01.tar")

# Add a new file in current month AND sneak a file in closed 2024/01 while keeping 2024/01 dir mtime older than since.marker
touch -d '2026-01-01T00:00:00Z' "$eng_usb/OSCAR-Backup/packs/state/since.marker"
printf 'v2-new-cur\n' >"$eng_state/files/videos/retained-media/v2/events/${cur_ym}/v2-new-cur.jpg"
printf 'v2-sneak-closed\n' >"$eng_state/files/videos/retained-media/v2/events/2024/01/v2-sneak.jpg"
touch -d '2024-02-01T00:00:00Z' "$eng_state/files/videos/retained-media/v2/events/2024/01"
touch -d '2024-02-01T00:00:00Z' "$eng_state/files/videos/retained-media/v1/events/2024/01"
touch -d '2024-02-01T00:00:00Z' "$eng_state/files/dailyfiles/2024/01"

s2="20261209T011500Z-bbbb2222"
IFS='|' read -r pg2_rel pg2_sha <<<"$(make_pg "$s2")"
run_eng pack-sync "$s2" "$eng_dep" "4.4.0" "continual" "0/2000" "22222222-2222-4222-8222-222222222222" "2026-12-09T01:15:00Z" "$pg2_rel" "$pg2_sha" "incremental"
[[ $(run_eng verify-snapshot false "$s2") == "$s2" ]] || fail "Incremental snap s2 failed verify"
mv "$eng_usb/OSCAR-Backup/snapshots/$s2.partial" "$eng_usb/OSCAR-Backup/snapshots/$s2"
run_eng commit-latest "$s2" "2026-12-09T01:15:00Z"

# Current month new file MUST be packed; untouched closed-month sneak file MUST be pruned/skipped; old archive untouched
grep -Fq "files/videos/retained-media/v2/events/${cur_ym}/v2-new-cur.jpg" "$eng_usb/OSCAR-Backup/packs/state/catalog.tsv" || fail "Current month v2 file missed on incremental sync"
if grep -Fq 'files/videos/retained-media/v2/events/2024/01/v2-sneak.jpg' "$eng_usb/OSCAR-Backup/packs/state/catalog.tsv"; then
    fail "Untouched closed month 2024/01 was NOT short-circuited during incremental scan!"
fi
old_arch_mt_after=$(stat -c '%Y' "$eng_usb/OSCAR-Backup/packs/archive/archive-2025-01-01.tar")
[[ $old_arch_mt_after == "$old_arch_mt_before" ]] || fail "Old >7d archive-2025-01-01.tar was needlessly rewritten on incremental sync!"

# Now touch 2024/01 dir mtime to now (simulating a real write to a closed month) -> incremental sync MUST pick up v2-sneak.jpg!
touch "$eng_state/files/videos/retained-media/v2/events/2024/01"
s3="20261209T013000Z-cccc3333"
IFS='|' read -r pg3_rel pg3_sha <<<"$(make_pg "$s3")"
run_eng pack-sync "$s3" "$eng_dep" "4.4.0" "continual" "0/3000" "33333333-3333-4333-8333-333333333333" "2026-12-09T01:30:00Z" "$pg3_rel" "$pg3_sha" "incremental"
[[ $(run_eng verify-snapshot false "$s3") == "$s3" ]] || fail "Incremental snap s3 failed verify"
mv "$eng_usb/OSCAR-Backup/snapshots/$s3.partial" "$eng_usb/OSCAR-Backup/snapshots/$s3"
run_eng commit-latest "$s3" "2026-12-09T01:30:00Z"
grep -Fq 'files/videos/retained-media/v2/events/2024/01/v2-sneak.jpg' "$eng_usb/OSCAR-Backup/packs/state/catalog.tsv" || fail "Modified closed month 2024/01 file was not picked up!"

# Test full-reconcile picks up even a backdated closed-month file
printf 'v2-reconcile\n' >"$eng_state/files/videos/retained-media/v2/events/2024/01/v2-reconcile.jpg"
touch -d '2024-02-01T00:00:00Z' "$eng_state/files/videos/retained-media/v2/events/2024/01"
s4="20261209T014500Z-dddd4444"
IFS='|' read -r pg4_rel pg4_sha <<<"$(make_pg "$s4")"
run_eng pack-sync "$s4" "$eng_dep" "4.4.0" "continual" "0/4000" "44444444-4444-4444-8444-444444444444" "2026-12-09T01:45:00Z" "$pg4_rel" "$pg4_sha" "full-reconcile"
[[ $(run_eng verify-snapshot false "$s4") == "$s4" ]] || fail "full-reconcile snap s4 failed verify"
mv "$eng_usb/OSCAR-Backup/snapshots/$s4.partial" "$eng_usb/OSCAR-Backup/snapshots/$s4"
run_eng commit-latest "$s4" "2026-12-09T01:45:00Z"
grep -Fq 'files/videos/retained-media/v2/events/2024/01/v2-reconcile.jpg' "$eng_usb/OSCAR-Backup/packs/state/catalog.tsv" || fail "full-reconcile did not pick up closed-month file!"

# Test verify-snapshot failure writes last-verify.json with passed=false
printf 'TAMPER\n' >>"$eng_usb/OSCAR-Backup/snapshots/$s4/epoch.json"
if run_eng verify-snapshot false "$s4" >/dev/null 2>&1; then
    fail "Tampered snapshot $s4 unexpectedly passed verify-snapshot!"
fi
python3 - "$eng_usb/OSCAR-Backup/last-verify.json" "$s4" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["passed"] is False and d["snapshotId"] == sys.argv[2], d
PY
pass "USB backup engine v2/events, closed-month & >7d archive short-circuits, full-reconcile, transient excludes, last-verify.json & container caps verified"

# ------------------------------------------------------------------------------
# 4. Storage: shard-legacy-buckets, orphan stage sweep, vacuumdb wiring (#255, #258)
# ------------------------------------------------------------------------------
echo "--- [4/5] Storage shard-legacy-buckets, orphan sweep & vacuumdb wiring (#255, #258) ---"
sh_root="$work_dir/shard-test"
sh_state="$sh_root/state"
mkdir -p \
    "$sh_state/files/dailyfiles/2025/03" \
    "$sh_state/files/adjudication" \
    "$sh_state/files/reports/2025/04"

printf 'csv-data\n' >"$sh_state/files/dailyfiles/lane-01_2025-03-14.csv"
printf 'NEW_COLLISION\n' >"$sh_state/files/dailyfiles/lane-02_2025-03-14.csv"
printf 'EXISTING_KEEP\n' >"$sh_state/files/dailyfiles/2025/03/lane-02_2025-03-14.csv"
printf 'adj-data\n' >"$sh_state/files/adjudication/adj_20241109_001.pdf"
printf 'nodate-data\n' >"$sh_state/files/adjudication/legacy-nodate.bin"
touch -d '2023-07-20T12:00:00Z' "$sh_state/files/adjudication/legacy-nodate.bin"
printf 'resumed-report\n' >"$sh_state/files/reports/rep_2025-04-01.pdf"
ln "$sh_state/files/reports/rep_2025-04-01.pdf" "$sh_state/files/reports/2025/04/rep_2025-04-01.pdf"
printf 'outside\n' >"$sh_root/outside.txt"
ln -s "$sh_root/outside.txt" "$sh_state/files/adjudication/evil-2025-01-01.pdf"

# 4a. Dry-run leaves all source files untouched
dry_out=$(bash "$repo_root/dist/release/oscar-storage.sh" shard-legacy-buckets --dry-run --state-dir "$sh_state")
[[ $dry_out == *"would_move=4 skipped_existing=1"* ]] || fail "Unexpected shard dry-run output: $dry_out"
[[ -f "$sh_state/files/dailyfiles/lane-01_2025-03-14.csv" ]] || fail "Dry-run moved file!"

# 4b. Live execution via `archive shard-legacy-buckets`
real_out=$(bash "$repo_root/dist/release/oscar-storage.sh" archive shard-legacy-buckets --state-dir "$sh_state")
[[ $real_out == *"moved=4 skipped_existing=1"* ]] || fail "Unexpected shard live output: $real_out"
[[ -f "$sh_state/files/dailyfiles/2025/03/lane-01_2025-03-14.csv" && ! -e "$sh_state/files/dailyfiles/lane-01_2025-03-14.csv" ]] || fail "YYYY-MM-DD file not sharded"
[[ -f "$sh_state/files/adjudication/2024/11/adj_20241109_001.pdf" && ! -e "$sh_state/files/adjudication/adj_20241109_001.pdf" ]] || fail "YYYYMMDD file not sharded"
[[ -f "$sh_state/files/adjudication/2023/07/legacy-nodate.bin" && ! -e "$sh_state/files/adjudication/legacy-nodate.bin" ]] || fail "mtime-fallback file not sharded"
[[ $(cat "$sh_state/files/dailyfiles/2025/03/lane-02_2025-03-14.csv") == "EXISTING_KEEP" ]] || fail "Collision overwrote existing target!"
[[ $(cat "$sh_state/files/dailyfiles/lane-02_2025-03-14.csv") == "NEW_COLLISION" ]] || fail "Collision deleted source!"
[[ -f "$sh_state/files/reports/2025/04/rep_2025-04-01.pdf" && ! -e "$sh_state/files/reports/rep_2025-04-01.pdf" ]] || fail "Crash-resume hardlink duplicate not cleaned!"
[[ -L "$sh_state/files/adjudication/evil-2025-01-01.pdf" && ! -e "$sh_state/files/adjudication/2025/01/evil-2025-01-01.pdf" ]] || fail "Symlink was moved!"

# 4c. Idempotent re-run moves 0
rerun_out=$(bash "$repo_root/dist/release/oscar-storage.sh" shard-legacy-buckets --state-dir "$sh_state")
[[ $rerun_out == *"moved=0 skipped_existing=1"* ]] || fail "Shard re-run was not idempotent: $rerun_out"

# 4d. cleanup-orphaned-stage-volumes via oscar-storage.sh (sourced in OSCAR_STORAGE_TEST_MODE=1)
: >"$usb_vol_log"
OSCAR_STORAGE_TEST_MODE=1 PATH="$usb_vol_mock:/usr/bin:/bin" bash -c '
    set -Eeuo pipefail
    storage_script=$1
    set -- cleanup-orphaned-stage-volumes
    source "$storage_script"
' _ "$repo_root/dist/release/oscar-storage.sh" >/dev/null
grep -Fq 'docker volume rm oscar_usb_pgstage_stale' "$usb_vol_log" || fail "oscar-storage.sh did not prune >24h orphan volume"
if grep -Eq 'docker volume rm (oscar_oscar_state|oscar_usb_pgstage_fresh|oscar_usb_pgstage_busy)' "$usb_vol_log"; then
    fail "oscar-storage.sh wrongly pruned protected/fresh/busy volume!"
fi

# 4e. Verify vacuumdb --analyze-in-stages wiring in restore_backup and upgrade_postgres_major_if_needed
python3 - "$repo_root/dist/release/oscar-storage.sh" <<'PY' || fail "vacuumdb --analyze-in-stages wiring check failed"
import pathlib, sys
txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
restore_fn = txt.split("restore_backup() (", 1)[1].split("\n)\n", 1)[0]
upgrade_pg_fn = txt.split("upgrade_postgres_major_if_needed() {", 1)[1].split("\nupgrade_persistent_state() {", 1)[0]
assert "vacuumdb_analyze_in_stages" in restore_fn, "restore_backup() missing vacuumdb_analyze_in_stages call"
assert "vacuumdb --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2" in txt, "Missing vacuumdb --analyze-in-stages in oscar-storage.sh"
assert "vacuumdb --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2" in upgrade_pg_fn, "upgrade_postgres_major_if_needed() missing vacuumdb --analyze-in-stages"
PY
pass "Storage shard-legacy-buckets (dry-run, date/mtime sharding, collision safety, crash-resume, idempotency), orphan sweep, and vacuumdb wiring verified"

# ------------------------------------------------------------------------------
# 5. Ubuntu SCADA Hardening & host-check --json (#260)
# ------------------------------------------------------------------------------
echo "--- [5/5] Ubuntu SCADA Hardening (prepare-host & host-check --json) (#260) ---"
ub_root="$work_dir/ubuntu-root"
ub_deploy="$work_dir/ubuntu-deploy/oscar-4.4.0"
mkdir -p "$ub_root/etc/docker" "$ub_root/etc/chrony/conf.d" "$ub_root/etc/apt/apt.conf.d" "$ub_root/dev" "$ub_deploy"
cp "$repo_root/dist/release/configure-ubuntu-host.sh" "$ub_deploy/configure-ubuntu-host.sh"
chmod 0755 "$ub_deploy/configure-ubuntu-host.sh"
printf 'OSCAR_VERSION=4.4.0\nOSCAR_ARCHIVE_DIR=/srv/oscar-storage/archive\n' >"$ub_deploy/.env"
cat >"$ub_root/etc/os-release" <<'EOF'
ID=ubuntu
VERSION_ID="24.04"
PRETTY_NAME="Ubuntu 24.04.2 LTS"
EOF
printf '{"custom-key":"keep","storage-driver":"overlay2"}\n' >"$ub_root/etc/docker/daemon.json"
cat >"$ub_root/etc/updatedb.conf" <<'EOF'
PRUNE_BIND_MOUNTS="yes"
PRUNEPATHS="/tmp /var/spool /media"
EOF
printf 'pool ntp.ubuntu.com iburst\nmakestep 1.0 3\n' >"$ub_root/etc/chrony/chrony.conf"
: >"$ub_root/dev/watchdog"

OSCAR_UBUNTU_HOST_TEST_ROOT="$ub_root" \
    bash "$ub_deploy/configure-ubuntu-host.sh" prepare-host >/dev/null
# Run prepare-host a second time to assert full idempotency
OSCAR_UBUNTU_HOST_TEST_ROOT="$ub_root" \
    bash "$ub_deploy/configure-ubuntu-host.sh" prepare-host >/dev/null

# Verify all generated SCADA hardening files
python3 - "$ub_root" <<'PY' || fail "prepare-host SCADA hardening file verification failed"
import json, pathlib, sys
r = pathlib.Path(sys.argv[1])

dj = json.loads((r / "etc/docker/daemon.json").read_text(encoding="utf-8"))
assert dj.get("custom-key") == "keep", dj
assert dj.get("live-restore") is True, dj
assert dj.get("log-driver") == "json-file", dj
assert dj.get("log-opts", {}).get("max-size") == "50m", dj
assert dj.get("log-opts", {}).get("max-file") == "5", dj

jconf = (r / "etc/systemd/journald.conf.d/oscar.conf").read_text(encoding="utf-8")
for token in ("SystemMaxUse=256M", "MaxFileSec=1month"):
    assert token in jconf, f"Missing {token} in journald oscar.conf"

wconf = (r / "etc/systemd/system.conf.d/oscar-watchdog.conf").read_text(encoding="utf-8")
assert "RuntimeWatchdogSec=30s" in wconf and "RebootWatchdogSec=5min" in wconf, wconf

apt_conf = (r / "etc/apt/apt.conf.d/52oscar-unattended-upgrades").read_text(encoding="utf-8")
assert 'Unattended-Upgrade::Automatic-Reboot "false";' in apt_conf, apt_conf

chrony_conf = (r / "etc/chrony/conf.d/90-oscar-airgap.conf").read_text(encoding="utf-8")
assert "makestep 1.0 3" in chrony_conf, chrony_conf

udb = (r / "etc/updatedb.conf").read_text(encoding="utf-8")
line = next(l for l in udb.splitlines() if l.strip().startswith("PRUNEPATHS="))
val = line.split("=", 1)[1].strip().strip('"').split()
for expected in ("/tmp", "/var/spool", "/media", "/var/lib/docker", "/srv/oscar-storage"):
    assert val.count(expected) == 1, f"Expected exactly 1 occurrence of {expected} in PRUNEPATHS: {val}"
PY

# Verify host-check --json reports PASS on all new SCADA checks + WARN/PASS on docker-package-hold
hc_warn=$(OSCAR_UBUNTU_HOST_TEST_ROOT="$ub_root" \
    OSCAR_UBUNTU_APT_INSTALLED_PACKAGES="docker-ce containerd.io" \
    OSCAR_UBUNTU_APT_HELD_PACKAGES="" \
    bash "$ub_deploy/configure-ubuntu-host.sh" host-check --json || true)
python3 - "$hc_warn" <<'PY' || fail "host-check --json PASS/WARN assertions failed"
import json, sys
d = json.loads(sys.argv[1])
by_id = {c["id"]: c["status"] for c in d["checks"]}
for cid in ("docker-live-restore", "journald-limits", "hardware-watchdog", "updatedb-prunepaths", "ntp-step-guardrail"):
    assert by_id.get(cid) == "PASS", f"Expected {cid}=PASS, got {by_id.get(cid)}: {d['checks']}"
assert by_id.get("docker-package-hold") == "WARN", f"Expected docker-package-hold=WARN, got {by_id.get('docker-package-hold')}"
PY

hc_held=$(OSCAR_UBUNTU_HOST_TEST_ROOT="$ub_root" \
    OSCAR_UBUNTU_APT_INSTALLED_PACKAGES="docker-ce containerd.io" \
    OSCAR_UBUNTU_APT_HELD_PACKAGES="docker-ce containerd.io" \
    bash "$ub_deploy/configure-ubuntu-host.sh" host-check --json || true)
python3 - "$hc_held" <<'PY'
import json, sys
by_id = {c["id"]: c["status"] for c in json.loads(sys.argv[1])["checks"]}
assert by_id.get("docker-package-hold") == "PASS", by_id
PY

# Verify negative chrony makestep (live stepping) causes ntp-step-guardrail FAIL
rm -f "$ub_root/etc/chrony/conf.d/90-oscar-airgap.conf"
printf 'pool ntp.ubuntu.com iburst\nmakestep 1.0 -1\n' >"$ub_root/etc/chrony/chrony.conf"
hc_bad_ntp=$(OSCAR_UBUNTU_HOST_TEST_ROOT="$ub_root" \
    bash "$ub_deploy/configure-ubuntu-host.sh" host-check --json || true)
python3 - "$hc_bad_ntp" <<'PY'
import json, sys
by_id = {c["id"]: c["status"] for c in json.loads(sys.argv[1])["checks"]}
assert by_id.get("ntp-step-guardrail") == "FAIL", f"Expected ntp-step-guardrail=FAIL on makestep 1.0 -1, got {by_id.get('ntp-step-guardrail')}"
PY

# Verify prepare-host skips oscar-watchdog.conf when /dev/watchdog is absent
ub_nowd="$work_dir/ubuntu-nowd"
mkdir -p "$ub_nowd/etc/docker" "$ub_nowd/etc/chrony/conf.d" "$ub_nowd/etc/apt/apt.conf.d" "$ub_nowd/dev"
cp "$ub_root/etc/os-release" "$ub_nowd/etc/os-release"
OSCAR_UBUNTU_HOST_TEST_ROOT="$ub_nowd" \
    bash "$ub_deploy/configure-ubuntu-host.sh" prepare-host >/dev/null
[[ ! -e "$ub_nowd/etc/systemd/system.conf.d/oscar-watchdog.conf" ]] || fail "oscar-watchdog.conf created even without /dev/watchdog"
pass "Ubuntu SCADA hardening (journald, watchdog, live-restore merge, APT hold check, updatedb PRUNEPATHS, chrony makestep guardrail) verified"

# ------------------------------------------------------------------------------
# 6. Continual-backup timer self-healing & shared maintenance pause marker (v4.5.18)
# ------------------------------------------------------------------------------
echo "--- [6/6] Continual-backup timer self-healing & shared maintenance helper (v4.5.18) ---"
cb_root="$work_dir/cb-selfheal"
cb_rel="$cb_root/release"
cb_ctrl="$cb_root/ctrl"
cb_locks="$cb_root/locks"
cb_sd="$cb_root/systemd"
cb_udev="$cb_root/udev"
cb_sd_run="$cb_root/run-systemd"
cb_bin="$cb_root/mock-bin"
cb_etc="$cb_root/etc-oscar"
cb_marker="$cb_root/run-oscar/continual-backup-paused-by-maintenance"
cb_state="$cb_root/systemctl-state"
cb_log="$cb_root/systemctl.log"
mkdir -p "$cb_rel" "$cb_ctrl" "$cb_locks" "$cb_sd" "$cb_udev" "$cb_sd_run" "$cb_bin" "$cb_etc" "$cb_root/usb-mount/OSCAR-Backup"
cp "$repo_root/dist/release/oscar-common.sh" "$cb_rel/"
cp "$repo_root/dist/release/oscar-usb-backup.sh" "$cb_rel/"
cp "$repo_root/dist/release/oscar-usb-backup-engine.sh" "$cb_rel/"
chmod 0755 "$cb_rel/oscar-common.sh" "$cb_rel/oscar-usb-backup.sh" "$cb_rel/oscar-usb-backup-engine.sh"
printf 'OSCAR_VERSION=4.5.18\nOSCAR_DEPLOYMENT_ID=44444444-5555-4666-8777-888888888888\n' >"$cb_rel/.env"
cat >"$cb_etc/usb-backup.env" <<EOF
USB_BACKUP_MOUNT=$cb_root/usb-mount
USB_BACKUP_MODE=continual
USB_BACKUP_INTERVAL_MINUTES=15
USB_BACKUP_FS_UUID=
USB_BACKUP_FILESYSTEM=directory
RELEASE_SCRIPT_DIR=$cb_rel
EOF
touch "$cb_sd/oscar-continual-backup.timer"

cat >"$cb_bin/systemctl" <<EOF
#!/usr/bin/env bash
state_file="$cb_state"
log_file="$cb_log"
printf '%s\n' "\$*" >>"\$log_file"
enabled=\$(awk -F= '\$1=="enabled"{print \$2}' "\$state_file" 2>/dev/null || printf '0')
active=\$(awk -F= '\$1=="active"{print \$2}' "\$state_file" 2>/dev/null || printf '0')
# Strip leading flags like --no-ask-password or --quiet
args=()
for a in "\$@"; do
    case "\$a" in
        --no-ask-password|--quiet) ;;
        *) args+=("\$a") ;;
    esac
done
cmd="\${args[0]:-}"
case "\$cmd" in
    is-enabled)
        [[ \${args[1]:-} == "oscar-continual-backup.timer" && \$enabled == 1 ]] && exit 0 || exit 1
        ;;
    is-active)
        [[ \${args[1]:-} == "oscar-continual-backup.timer" && \$active == 1 ]] && exit 0 || exit 3
        ;;
    start)
        if [[ " \${args[*]} " == *" oscar-continual-backup.timer "* ]]; then
            printf 'enabled=%s\nactive=1\n' "\$enabled" >"\$state_file"
        fi
        exit 0
        ;;
    stop)
        if [[ " \${args[*]} " == *" oscar-continual-backup.timer "* ]]; then
            printf 'enabled=%s\nactive=0\n' "\$enabled" >"\$state_file"
        fi
        exit 0
        ;;
    enable)
        if [[ " \${args[*]} " == *" oscar-continual-backup.timer "* ]]; then
            if [[ " \${args[*]} " == *" --now "* ]]; then
                printf 'enabled=1\nactive=1\n' >"\$state_file"
            else
                printf 'enabled=1\nactive=%s\n' "\$active" >"\$state_file"
            fi
        fi
        exit 0
        ;;
    disable)
        if [[ " \${args[*]} " == *" oscar-continual-backup.timer "* ]]; then
            if [[ " \${args[*]} " == *" --now "* ]]; then
                printf 'enabled=0\nactive=0\n' >"\$state_file"
            else
                printf 'enabled=0\nactive=%s\n' "\$active" >"\$state_file"
            fi
        fi
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
EOF
chmod 0755 "$cb_bin/systemctl"

run_cb_usb() {
    PATH="$cb_bin:$PATH" \
    OSCAR_MAINTENANCE_PAUSE_MARKER="$cb_marker" \
    OSCAR_USB_BACKUP_ALLOW_NONROOT=1 \
    OSCAR_USB_BACKUP_SKIP_SYSTEMD=0 \
    OSCAR_USB_BACKUP_CONFIG="$cb_etc/usb-backup.env" \
    OSCAR_USB_CONTROL_DIR="$cb_ctrl" \
    OSCAR_STORAGE_LOCK_DIR="$cb_locks" \
    OSCAR_USB_SYSTEMD_DIR="$cb_sd" \
    OSCAR_USB_UDEV_DIR="$cb_udev" \
    bash "$cb_rel/oscar-usb-backup.sh" "$@"
}

# 6a. Dead-PID maintenance pause marker is self-healed by `agent-tick --status-only`
printf 'enabled=1\nactive=0\n' >"$cb_state"
: >"$cb_log"
sleep 0.1 &
dead_pid=$!
wait "$dead_pid" || true
mkdir -p "$(dirname "$cb_marker")"
printf 'pid=%s\nstarttime=1\nreason=crashed-upgrade\npaused_at=2026-12-18T00:00:00Z\n' "$dead_pid" >"$cb_marker"
run_cb_usb agent-tick --status-only
[[ ! -e "$cb_marker" ]] || fail "Stale dead-PID pause marker was not removed by agent-tick --status-only"
[[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "1" ]] || fail "agent-tick --status-only did not restart oscar-continual-backup.timer after dead-PID crash"

# 6b. Live-PID maintenance pause marker is preserved by BOTH `agent-tick --status-only` AND `install-agent`
printf 'enabled=1\nactive=0\n' >"$cb_state"
: >"$cb_log"
sleep 60 &
live_pid=$!
(
    export OSCAR_MAINTENANCE_PAUSE_MARKER="$cb_marker"
    source "$cb_rel/oscar-common.sh"
    oscar_maintenance_write_pause_marker "live-upgrade" "$live_pid"
)
run_cb_usb agent-tick --status-only
[[ -f "$cb_marker" ]] || fail "agent-tick --status-only removed a LIVE maintenance pause marker!"
[[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "0" ]] || fail "agent-tick --status-only prematurely restarted timer while maintenance PID was alive!"

inst_live_out=$(run_cb_usb install-agent)
[[ -f "$cb_marker" ]] || fail "install-agent removed a LIVE maintenance pause marker!"
[[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "0" ]] || fail "install-agent prematurely restarted timer during live maintenance window!"
[[ $inst_live_out == *"active maintenance window"* ]] || fail "install-agent did not report preserving maintenance pause: $inst_live_out"

kill "$live_pid" 2>/dev/null || true
wait "$live_pid" 2>/dev/null || true

# 6c. `install-agent` heals `enabled`+`inactive` timer when no live maintenance marker exists (even after stale marker or legacy stop)
printf 'enabled=1\nactive=0\n' >"$cb_state"
run_cb_usb install-agent >/dev/null
[[ ! -e "$cb_marker" ]] || fail "install-agent did not clear stale dead-PID pause marker"
[[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "1" ]] || fail "install-agent did not heal enabled+inactive oscar-continual-backup.timer!"

# 6d. `install-agent` respects intentional `systemctl disable` (`enabled=0`, `active=0`)
printf 'enabled=0\nactive=0\n' >"$cb_state"
inst_dis_out=$(run_cb_usb install-agent)
[[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "0" ]] || fail "install-agent overrode intentionally disabled timer!"
[[ $inst_dis_out == *"disabled/stopped"* ]] || fail "Expected disabled/stopped message from install-agent, got: $inst_dis_out"

# 6e. Dead-PID self-heal respects `USB_BACKUP_MODE=occasional` (clears stale marker without starting timer)
sed -i 's/^USB_BACKUP_MODE=.*/USB_BACKUP_MODE=occasional/' "$cb_etc/usb-backup.env"
printf 'enabled=1\nactive=0\n' >"$cb_state"
printf 'pid=%s\nstarttime=1\nreason=old-patch\npaused_at=2026-12-18T00:00:00Z\n' "$dead_pid" >"$cb_marker"
run_cb_usb agent-tick --status-only
[[ ! -e "$cb_marker" ]] || fail "Stale marker not cleared in occasional mode"
[[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "0" ]] || fail "Self-heal started continual timer even though USB_BACKUP_MODE=occasional!"

# 6f. `oscar-common.sh` pause/resume lifecycle: active pause -> marker written -> clean resume -> reboot skip_start=true
sed -i 's/^USB_BACKUP_MODE=.*/USB_BACKUP_MODE=continual/' "$cb_etc/usb-backup.env"
printf 'enabled=1\nactive=1\n' >"$cb_state"
(
    export PATH="$cb_bin:$PATH"
    export OSCAR_MAINTENANCE_PAUSE_MARKER="$cb_marker"
    export OSCAR_USB_BACKUP_CONFIG="$cb_etc/usb-backup.env"
    export OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR="$cb_sd_run"
    source "$cb_rel/oscar-common.sh"
    oscar_maintenance_pause_backup_timer "unit-test" "$$" "$cb_sd_run"
    [[ -f "$cb_marker" ]] || exit 11
    oscar_maintenance_timer_pause_is_active || exit 12
    [[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "0" ]] || exit 13
    oscar_maintenance_resume_backup_timer "$$" false
    [[ ! -e "$cb_marker" ]] || exit 14
    [[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "1" ]] || exit 15
    # Verify skip_start=true clears marker without calling start (reboot path)
    oscar_maintenance_pause_backup_timer "unit-test-reboot" "$$" "$cb_sd_run"
    oscar_maintenance_resume_backup_timer "$$" true
    [[ ! -e "$cb_marker" ]] || exit 16
    [[ $(awk -F= '$1=="active"{print $2}' "$cb_state") == "0" ]] || exit 17
) || fail "oscar-common.sh pause/resume lifecycle check failed (rc=$?)"
pass "Continual-backup timer self-healing, live/stale marker handling, disable preservation, and oscar-common.sh lifecycle verified"

echo "PASS: All OSCAR v4.4.0 (Gelato) Linux, Compose, Gateway, Backup & Storage tests succeeded."
