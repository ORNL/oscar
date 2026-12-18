#!/usr/bin/env bash
# End-to-end integration test for OSCAR Continual & Occasional USB NVMe Backup,
# mode switching, safe USB eject -> laptop copy -> reconnect catch-up, and
# bare-metal restore onto a brand-new server.
set -Eeuo pipefail
trap 'echo "TEST FAILED AT LINE $LINENO: $BASH_COMMAND" >&2' ERR

repo_root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
work_root=$(mktemp -d "${TMPDIR:-/tmp}/oscar-usb-e2e.XXXXXX")
proj_src="oscar_usbe2e_src_$$"
proj_dst="oscar_usbe2e_dst_$$"
vol_state_src="${proj_src}_state"
vol_pg_src="${proj_src}_pg"
vol_state_dst="${proj_dst}_state"
vol_pg_dst="${proj_dst}_pg"

cleanup() {
    local rc=$?
    if ((rc != 0)) && [[ -f "$work_root/server-b/.env" && -f "$work_root/server-b/compose.yaml" ]]; then
        docker compose --project-name "$proj_dst" --project-directory "$work_root/server-b" --env-file "$work_root/server-b/.env" --file "$work_root/server-b/compose.yaml" logs postgres 2>&1 || true
    fi
    for d in "$work_root/server-a" "$work_root/server-b"; do
        if [[ -f "$d/compose.yaml" && -f "$d/.env" ]]; then
            docker compose --project-name "${d##*-}" --project-directory "$d" --env-file "$d/.env" --file "$d/compose.yaml" down -v >/dev/null 2>&1 || true
        fi
    done
    docker compose --project-name "$proj_src" --file "$work_root/server-a/compose.yaml" down >/dev/null 2>&1 || true
    docker compose --project-name "$proj_dst" --file "$work_root/server-b/compose.yaml" down >/dev/null 2>&1 || true
    docker volume rm -f "$vol_state_src" "$vol_pg_src" "$vol_state_dst" "$vol_pg_dst" >/dev/null 2>&1 || true
    docker run --rm --user 0:0 --volume "$work_root:/w" --entrypoint sh "oscar:${ver:-3.11.0}" -c 'rm -rf /w/*' >/dev/null 2>&1 || true
    rm -rf -- "$work_root"
    exit "$rc"
}
trap cleanup EXIT HUP INT TERM

echo "=== [0/6] Running host-level USB backup hardening regressions (#131, #132) ==="

# ------------------------------------------------------------------------------
# Regression 1 (#131): Pre-commit verification, copy-on-write archive & state
# packs, zero pre-commit mutation/deletion of packs referenced by prior LATEST,
# rollback on verify failure, and post-commit GC only after LATEST commits.
# ------------------------------------------------------------------------------
(
    h_root="$work_root/hardening-131"
    h_backup="$h_root/usb"
    h_arch="$h_root/archive"
    h_state="$h_root/state"
    h_deploy="$h_root/deploy"
    h_key="$h_root/backup-key.txt"
    mkdir -p "$h_backup/OSCAR-Backup/packs/postgres" \
             "$h_backup/OSCAR-Backup/packs/archive" \
             "$h_backup/OSCAR-Backup/packs/state" \
             "$h_backup/OSCAR-Backup/snapshots" \
             "$h_arch/datasets/observations/date=2026-09-01/profile=RAW_GATED" \
             "$h_arch/datasets/observations/date=2026-10-01/profile=RAW_GATED" \
             "$h_state/files/dailyfiles" \
             "$h_state/.moduledata" \
             "$h_deploy/secrets" "$h_deploy/tls"
    printf 'OLD_PURGE_CANDIDATE\n' >"$h_arch/datasets/observations/date=2026-09-01/profile=RAW_GATED/gen-000.parquet"
    printf 'PARQUET_DAY1_V1\n' >"$h_arch/datasets/observations/date=2026-10-01/profile=RAW_GATED/gen-001.parquet"
    printf 'lane1,2026-11-30,alpha\n' >"$h_state/files/dailyfiles/lane-01_2026-11-30-a.csv"
    printf 'lane1,2026-11-30,beta\n' >"$h_state/files/dailyfiles/lane-01_2026-11-30-b.csv"
    printf '{"site":"hardening"}\n' >"$h_state/config.json"

    h_dep="aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    cat >"$h_deploy/.env" <<EOF
OSCAR_VERSION=4.1.0
OSCAR_DEPLOYMENT_ID=$h_dep
OSCAR_HOSTNAME=hardening.local
OSCAR_HTTPS_PORT=443
OSCAR_ARCHIVE_DIR=$h_arch
OSCAR_BACKUP_MODE=disabled
EOF
    printf 'admin-pass\n' >"$h_deploy/secrets/oscar-admin-password.txt"
    printf 'db-pass\n' >"$h_deploy/secrets/oscar-db-password.txt"
    printf 'pg-pass\n' >"$h_deploy/secrets/postgres-bootstrap-password.txt"
    openssl rand -base64 48 | tr -d '\n' >"$h_key"
    printf '\n' >>"$h_key"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=hardening.local" \
        -keyout "$h_deploy/tls/server.key" -out "$h_deploy/tls/server.crt" >/dev/null 2>&1
    cp "$repo_root/dist/release/oscar-common.sh" "$h_deploy/"
    cp "$repo_root/dist/release/oscar-usb-backup.sh" "$h_deploy/"
    cp "$repo_root/dist/release/oscar-usb-backup-engine.sh" "$h_deploy/"

    run_engine() {
        OSCAR_USB_ENGINE_SCRATCH="$h_root/scratch" \
        OSCAR_USB_ENGINE_BACKUP_DIR="$h_backup" \
        OSCAR_USB_ENGINE_ARCHIVE_DIR="$h_arch" \
        OSCAR_USB_ENGINE_STATE_DIR="$h_state" \
        OSCAR_USB_ENGINE_DEPLOYMENT_DIR="$h_deploy" \
        OSCAR_USB_ENGINE_KEY_FILE="$h_key" \
        bash "$repo_root/dist/release/oscar-usb-backup-engine.sh" "$@"
    }

    make_pg_pack() {
        local sid=$1
        local rel="packs/postgres/pg-${sid}.tar"
        local full="$h_backup/OSCAR-Backup/$rel"
        mkdir -p "$h_root/pg-src-$sid"
        printf '19\n' >"$h_root/pg-src-$sid/PG_VERSION"
        printf 'pg-%s\n' "$sid" >"$h_root/pg-src-$sid/marker.txt"
        tar -C "$h_root/pg-src-$sid" -cf "$full" .
        local sha
        sha=$(sha256sum "$full" | awk '{print $1}')
        printf '%s  pg-%s.tar\n' "$sha" "$sid" >"$full.sha256"
        printf '%s|%s\n' "$rel" "$sha"
    }

    # Seed two small prior-day state packs + matching catalog so Snap 1 commits them and Snap 2 triggers coalescing.
    (cd "$h_state" && tar -cf "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000001.tar" files/dailyfiles/lane-01_2026-11-30-a.csv)
    (cd "$h_state" && tar -cf "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar" files/dailyfiles/lane-01_2026-11-30-b.csv)
    for sp in pack-2026-11-30-000001.tar pack-2026-11-30-000002.tar; do
        sp_sha=$(sha256sum "$h_backup/OSCAR-Backup/packs/state/$sp" | awk '{print $1}')
        printf '%s  %s\n' "$sp_sha" "$sp" >"$h_backup/OSCAR-Backup/packs/state/$sp.sha256"
    done
    a_sz=$(stat -c '%s' "$h_state/files/dailyfiles/lane-01_2026-11-30-a.csv")
    a_mt=$(stat -c '%Y' "$h_state/files/dailyfiles/lane-01_2026-11-30-a.csv")
    b_sz=$(stat -c '%s' "$h_state/files/dailyfiles/lane-01_2026-11-30-b.csv")
    b_mt=$(stat -c '%Y' "$h_state/files/dailyfiles/lane-01_2026-11-30-b.csv")
    printf 'files/dailyfiles/lane-01_2026-11-30-a.csv\t%s\t%s\tpack-2026-11-30-000001.tar\n' "$a_sz" "$a_mt" >"$h_backup/OSCAR-Backup/packs/state/catalog.tsv"
    printf 'files/dailyfiles/lane-01_2026-11-30-b.csv\t%s\t%s\tpack-2026-11-30-000002.tar\n' "$b_sz" "$b_mt" >>"$h_backup/OSCAR-Backup/packs/state/catalog.tsv"

    # --- Snap 1: baseline verified & committed snapshot ---
    snap1="20261201T000000Z-aaaa1111"
    IFS='|' read -r pg1_rel pg1_sha <<<"$(make_pg_pack "$snap1")"
    # Run initial incremental-style commit? Actually Snap 1 runs full sweep which coalesces 11-30;
    # let's keep Snap 1 with 1 pack first, then inject a second prior-day pack before Snap 1B!
    rm -f "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar" "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar.sha256"
    sed -i '/lane-01_2026-11-30-b\.csv/d' "$h_backup/OSCAR-Backup/packs/state/catalog.tsv"
    rm -f "$h_state/files/dailyfiles/lane-01_2026-11-30-b.csv"

    run_engine pack-sync "$snap1" "$h_dep" "4.1.0" "continual" "0/1000000" "11111111-1111-4111-8111-111111111111" "2026-12-01T00:00:00Z" "$pg1_rel" "$pg1_sha" "full"
    # Verify staged snapshot BEFORE rename/commit
    [[ $(run_engine verify-snapshot false "$snap1") == "$snap1" ]]
    [[ ! -e "$h_backup/OSCAR-Backup/LATEST" ]]
    mv "$h_backup/OSCAR-Backup/snapshots/$snap1.partial" "$h_backup/OSCAR-Backup/snapshots/$snap1"
    run_engine commit-latest "$snap1" "2026-12-01T00:00:00Z"
    [[ $(run_engine verify-snapshot true) == "$snap1" ]]
    [[ -f "$h_backup/OSCAR-Backup/snapshots/$snap1/VERIFIED" ]]
    [[ -f "$h_backup/OSCAR-Backup/packs/archive/archive-2026-10-01.tar" ]]
    [[ -f "$h_backup/OSCAR-Backup/packs/archive/archive-2026-09-01.tar" ]]

    # Add a second prior-day state pack and commit Snap 1B via incremental tick so LATEST references
    # BOTH pack-2026-11-30-000001.tar AND pack-2026-11-30-000002.tar (prior to Snap 2's full-sweep coalesce).
    printf 'lane1,2026-11-30,beta\n' >"$h_state/files/dailyfiles/lane-01_2026-11-30-b.csv"
    (cd "$h_state" && tar -cf "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar" files/dailyfiles/lane-01_2026-11-30-b.csv)
    sp2_sha=$(sha256sum "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar" | awk '{print $1}')
    printf '%s  pack-2026-11-30-000002.tar\n' "$sp2_sha" >"$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar.sha256"
    b_sz=$(stat -c '%s' "$h_state/files/dailyfiles/lane-01_2026-11-30-b.csv")
    b_mt=$(stat -c '%Y' "$h_state/files/dailyfiles/lane-01_2026-11-30-b.csv")
    printf 'files/dailyfiles/lane-01_2026-11-30-b.csv\t%s\t%s\tpack-2026-11-30-000002.tar\n' "$b_sz" "$b_mt" >>"$h_backup/OSCAR-Backup/packs/state/catalog.tsv"
    printf '%s  packs/state/pack-2026-11-30-000002.tar\n' "$sp2_sha" >>"$h_backup/OSCAR-Backup/snapshots/$snap1/pack-index.txt"
    LC_ALL=C sort -k2,2 "$h_backup/OSCAR-Backup/snapshots/$snap1/pack-index.txt" -o "$h_backup/OSCAR-Backup/snapshots/$snap1/pack-index.txt"
    (cd "$h_backup/OSCAR-Backup/snapshots/$snap1" && find . -type f ! -name SHA256SUMS ! -name SHA256SUMS.hmac ! -name VERIFIED -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS)
    openssl dgst -sha256 -mac HMAC -macopt "key:$(cat "$h_key")" -binary "$h_backup/OSCAR-Backup/snapshots/$snap1/SHA256SUMS" | openssl base64 -A >"$h_backup/OSCAR-Backup/snapshots/$snap1/SHA256SUMS.hmac"
    printf '\n' >>"$h_backup/OSCAR-Backup/snapshots/$snap1/SHA256SUMS.hmac"
    [[ $(run_engine verify-snapshot true) == "$snap1" ]]

    # Snapshot baseline digests of every shared pack and catalog referenced by LATEST (snap1)
    orig_arch10_sha=$(sha256sum "$h_backup/OSCAR-Backup/packs/archive/archive-2026-10-01.tar" | awk '{print $1}')
    orig_arch09_sha=$(sha256sum "$h_backup/OSCAR-Backup/packs/archive/archive-2026-09-01.tar" | awk '{print $1}')
    orig_st1_sha=$(sha256sum "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000001.tar" | awk '{print $1}')
    orig_st2_sha=$(sha256sum "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar" | awk '{print $1}')
    orig_cat_sha=$(sha256sum "$h_backup/OSCAR-Backup/packs/state/catalog.tsv" | awk '{print $1}')

    # --- Snap 2: Compact date=2026-10-01, purge date=2026-09-01, trigger state coalesce, then FAIL verify ---
    printf 'PARQUET_DAY1_COMPACTED_V2\n' >"$h_arch/datasets/observations/date=2026-10-01/profile=RAW_GATED/gen-002-compacted.parquet"
    rm -f "$h_arch/datasets/observations/date=2026-10-01/profile=RAW_GATED/gen-001.parquet"
    rm -rf "$h_arch/datasets/observations/date=2026-09-01"

    snap2="20261202T000000Z-bbbb2222"
    IFS='|' read -r pg2_rel pg2_sha <<<"$(make_pg_pack "$snap2")"
    run_engine pack-sync "$snap2" "$h_dep" "4.1.0" "continual" "0/2000000" "22222222-2222-4222-8222-222222222222" "2026-12-02T00:00:00Z" "$pg2_rel" "$pg2_sha" "full"

    # Assert ZERO pre-commit mutation/deletion of packs & catalog referenced by prior LATEST (snap1)!
    [[ $(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$h_backup/OSCAR-Backup/LATEST") == "$snap1" ]]
    [[ $(sha256sum "$h_backup/OSCAR-Backup/packs/archive/archive-2026-10-01.tar" | awk '{print $1}') == "$orig_arch10_sha" ]] || { echo "FAIL(#131): archive-2026-10-01.tar was mutated pre-commit!"; exit 1; }
    [[ -f "$h_backup/OSCAR-Backup/packs/archive/archive-2026-10-01-${snap2}.tar" ]] || { echo "FAIL(#131): copy-on-write archive-2026-10-01-${snap2}.tar was not created!"; exit 1; }
    [[ $(sha256sum "$h_backup/OSCAR-Backup/packs/archive/archive-2026-09-01.tar" | awk '{print $1}') == "$orig_arch09_sha" ]] || { echo "FAIL(#131): purged archive-2026-09-01.tar was deleted pre-commit!"; exit 1; }
    [[ $(sha256sum "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000001.tar" | awk '{print $1}') == "$orig_st1_sha" ]] || { echo "FAIL(#131): pack-2026-11-30-000001.tar was deleted/mutated pre-commit!"; exit 1; }
    [[ $(sha256sum "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar" | awk '{print $1}') == "$orig_st2_sha" ]] || { echo "FAIL(#131): pack-2026-11-30-000002.tar was overwritten pre-commit!"; exit 1; }
    [[ -f "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000003.tar" ]] || { echo "FAIL(#131): copy-on-write coalesced pack-2026-11-30-000003.tar was not created!"; exit 1; }
    [[ $(sha256sum "$h_backup/OSCAR-Backup/packs/state/catalog.tsv" | awk '{print $1}') == "$orig_cat_sha" ]] || { echo "FAIL(#131): live catalog.tsv was mutated pre-commit!"; exit 1; }
    [[ $(run_engine verify-snapshot true) == "$snap1" ]] || { echo "FAIL(#131): prior LATEST (snap1) failed deep verify before snap2 commit!"; exit 1; }

    # Simulate verification failure on staged snap2 (tamper payload before verify)
    printf 'CORRUPTED\n' >>"$h_backup/OSCAR-Backup/snapshots/$snap2.partial/epoch.json"
    if run_engine verify-snapshot false "$snap2" >/dev/null 2>&1; then
        echo "FAIL(#131): tampered staged snapshot $snap2 unexpectedly passed verify-snapshot!"
        exit 1
    fi
    [[ ! -e "$h_backup/OSCAR-Backup/snapshots/$snap2.partial/VERIFIED" ]]
    [[ $(run_engine verify-snapshot true) == "$snap1" ]] || { echo "FAIL(#131): failed verify left prior LATEST unverifiable!"; exit 1; }

    # Verify host cleanup_quiesce rolls back uncommitted snap2 artifacts while leaving snap1 100% intact
    bash -Eeuo pipefail -c '
        usb_script=$1; br=$2; sid=$3; pg_rel=$4
        docker() { :; }
        compose() { :; }
        f() {
            _usb_sync_resume_gateway=false
            _usb_sync_resume_oscar=false
            _usb_sync_pg_stage_vol=""
            _usb_sync_uncommitted_snap_id=$sid
            _usb_sync_uncommitted_backup_root=$br
            _usb_sync_uncommitted_pg_rel=$pg_rel
            eval "$(sed -n "/^    cleanup_quiesce()/,/^    }/p" "$usb_script")"
            trap cleanup_quiesce EXIT
            false
        }
        f
    ' _ "$repo_root/dist/release/oscar-usb-backup.sh" "$h_backup/OSCAR-Backup" "$snap2" "$pg2_rel" && {
        echo "FAIL(#131): expected simulated failure to exit non-zero"; exit 1
    } || true
    [[ ! -e "$h_backup/OSCAR-Backup/snapshots/$snap2.partial" ]]
    [[ ! -e "$h_backup/OSCAR-Backup/packs/archive/archive-2026-10-01-${snap2}.tar" ]]
    [[ ! -e "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000003.tar" ]]
    [[ ! -e "$h_backup/OSCAR-Backup/$pg2_rel" ]]
    [[ $(run_engine verify-snapshot true) == "$snap1" ]] || { echo "FAIL(#131): cleanup_quiesce damaged prior LATEST!"; exit 1; }

    # --- Snap 3: Clean verify -> commit -> post-commit GC cleans stale archive, state & PG packs ---
    snap3="20261202T010000Z-cccc3333"
    IFS='|' read -r pg3_rel pg3_sha <<<"$(make_pg_pack "$snap3")"
    run_engine pack-sync "$snap3" "$h_dep" "4.1.0" "continual" "0/3000000" "33333333-3333-4333-8333-333333333333" "2026-12-02T01:00:00Z" "$pg3_rel" "$pg3_sha" "full"
    [[ $(run_engine verify-snapshot false "$snap3") == "$snap3" ]]
    mv "$h_backup/OSCAR-Backup/snapshots/$snap3.partial" "$h_backup/OSCAR-Backup/snapshots/$snap3"
    run_engine commit-latest "$snap3" "2026-12-02T01:00:00Z"

    [[ $(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$h_backup/OSCAR-Backup/LATEST") == "$snap3" ]]
    [[ $(run_engine verify-snapshot true) == "$snap3" ]] || { echo "FAIL(#131): committed snap3 failed deep verify!"; exit 1; }
    [[ ! -e "$h_backup/OSCAR-Backup/snapshots/$snap1" ]] || { echo "FAIL(#131): old snap1 was not pruned post-commit!"; exit 1; }
    [[ ! -e "$h_backup/OSCAR-Backup/packs/archive/archive-2026-10-01.tar" ]] || { echo "FAIL(#131): superseded archive-2026-10-01.tar was not pruned post-commit!"; exit 1; }
    [[ ! -e "$h_backup/OSCAR-Backup/packs/archive/archive-2026-09-01.tar" ]] || { echo "FAIL(#131): purged archive-2026-09-01.tar was not pruned post-commit!"; exit 1; }
    [[ -f "$h_backup/OSCAR-Backup/packs/archive/archive-2026-10-01-${snap3}.tar" ]] || { echo "FAIL(#131): active archive-2026-10-01-${snap3}.tar missing post-commit!"; exit 1; }
    [[ ! -e "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000001.tar" && ! -e "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000002.tar" ]] || {
        echo "FAIL(#131): coalesced prior-day state packs were not pruned post-commit!"; exit 1
    }
    [[ -f "$h_backup/OSCAR-Backup/packs/state/pack-2026-11-30-000003.tar" ]] || { echo "FAIL(#131): active coalesced state pack missing post-commit!"; exit 1; }
    [[ ! -e "$h_backup/OSCAR-Backup/$pg1_rel" ]] || { echo "FAIL(#131): old PG pack was not pruned post-commit!"; exit 1; }
    [[ -z $(find "$h_backup/OSCAR-Backup/packs/state" -maxdepth 1 -name '.staged-*' -print -quit) ]] || {
        echo "FAIL(#131): leftover .staged-* files remained after commit!"; exit 1
    }

    # Verify cmd_sync in oscar-usb-backup.sh calls verify-snapshot BEFORE commit-latest
    python3 - "$repo_root/dist/release/oscar-usb-backup.sh" <<'PY'
import pathlib, sys
txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
sync_block = txt.split("cmd_sync() {", 1)[1].split("\ncmd_eject() {", 1)[0]
v_idx = sync_block.index('/engine.sh verify-snapshot false "$snap_id"')
c_idx = sync_block.index('/engine.sh commit-latest "$snap_id"')
assert v_idx < c_idx, "oscar-usb-backup.sh must verify staged snapshot BEFORE commit-latest!"
PY
    echo "  [OK] #131 pre-commit verify, copy-on-write packs, failed-verify rollback, and post-commit GC verified"
)

# ------------------------------------------------------------------------------
# Regression 2 (#132): Unified storage lock path (<deployment_id>.lock) shared
# with oscar-storage.sh, two-way mutual exclusion, append-open non-truncation,
# symlink rejection, and restore lock acquisition (initialized & cold hosts).
# ------------------------------------------------------------------------------
(
    l_root="$work_root/hardening-132"
    l_lock_dir="$l_root/locks"
    l_deploy="$l_root/deploy"
    l_cold="$l_root/cold-deploy"
    l_usb="$l_root/usb"
    l_dep="22222222-3333-4444-8555-666666666666"
    mkdir -p "$l_lock_dir" "$l_deploy/secrets" "$l_cold" "$l_usb/OSCAR-Backup"
    chmod 0700 "$l_lock_dir"
    cp "$repo_root/dist/release/oscar-common.sh" "$l_deploy/"
    cp "$repo_root/dist/release/oscar-common.sh" "$l_cold/"
    cp "$repo_root/dist/release/oscar-usb-backup.sh" "$l_deploy/"
    cp "$repo_root/dist/release/oscar-usb-backup.sh" "$l_cold/"
    cp "$repo_root/dist/release/oscar-storage.sh" "$l_deploy/"
    cp "$repo_root/dist/release/.env.example" "$l_deploy/"
    printf 'OSCAR_VERSION=4.1.0\nOSCAR_DEPLOYMENT_ID=%s\n' "$l_dep" >"$l_deploy/.env"
    printf 'test-key\n' >"$l_deploy/secrets/backup-key.txt"
    printf 'format=oscar-usb-backup-root\nversion=1\ndeployment_id=%s\n' "$l_dep" >"$l_usb/OSCAR-Backup/.oscar-usb-backup-root"
    cat >"$l_root/usb.env" <<EOF
USB_BACKUP_MOUNT=$l_usb
USB_BACKUP_MODE=occasional
USB_BACKUP_INTERVAL_MINUTES=15
USB_BACKUP_FS_UUID=
USB_BACKUP_FILESYSTEM=directory
RELEASE_SCRIPT_DIR=$l_deploy
EOF

    unified_lock="$l_lock_dir/${l_dep}.lock"
    printf 'oscar-storage-sentinel\n' >"$unified_lock"
    chmod 0600 "$unified_lock"

    # Hold exclusive flock on oscar-storage.sh's exact lock path and assert both sync AND restore (initialized + cold) block/fail
    holder_ready="$l_root/holder.ready"
    (
        exec 9>>"$unified_lock"
        flock -x 9
        : >"$holder_ready"
        exec sleep 30
    ) &
    holder_pid=$!
    trap 'kill "$holder_pid" 2>/dev/null || true; wait "$holder_pid" 2>/dev/null || true' EXIT
    for _t in {1..50}; do [[ -f $holder_ready ]] && break; sleep 0.1; done
    [[ -f $holder_ready ]] || { echo "FAIL(#132): lock holder did not start"; exit 1; }

    # 2a. oscar-usb-backup.sh sync respects active oscar-storage.sh lock & never truncates it
    sync_err=$(OSCAR_USB_BACKUP_ALLOW_NONROOT=1 OSCAR_USB_BACKUP_SKIP_SYSTEMD=1 \
        OSCAR_USB_BACKUP_CONFIG="$l_root/usb.env" OSCAR_STORAGE_LOCK_DIR="$l_lock_dir" \
        OSCAR_USB_LOCK_WAIT_SECONDS=1 \
        bash "$l_deploy/oscar-usb-backup.sh" sync 2>&1) && {
        echo "FAIL(#132): usb-backup sync ignored active oscar-storage lock ($unified_lock)!"; exit 1
    } || true
    grep -Fq "$unified_lock" <<<"$sync_err" || { echo "FAIL(#132): unexpected sync lock error: $sync_err"; exit 1; }
    [[ $(cat "$unified_lock") == "oscar-storage-sentinel" ]] || { echo "FAIL(#132): usb-backup sync truncated $unified_lock!"; exit 1; }

    # 2b. oscar-usb-backup.sh restore acquires unified lock on initialized host
    rest_err=$(OSCAR_USB_BACKUP_ALLOW_NONROOT=1 OSCAR_USB_BACKUP_SKIP_SYSTEMD=1 \
        OSCAR_STORAGE_LOCK_DIR="$l_lock_dir" OSCAR_USB_LOCK_WAIT_SECONDS=1 \
        bash "$l_deploy/oscar-usb-backup.sh" restore --from "$l_usb" --backup-key "$l_deploy/secrets/backup-key.txt" --confirm RESTORE 2>&1) && {
        echo "FAIL(#132): usb-backup restore (initialized host) ignored active oscar-storage lock!"; exit 1
    } || true
    grep -Fq "$unified_lock" <<<"$rest_err" || { echo "FAIL(#132): unexpected restore lock error: $rest_err"; exit 1; }

    # 2c. oscar-usb-backup.sh restore acquires unified lock on COLD host (no .env yet, resolves deployment_id from carrier)
    cold_err=$(OSCAR_USB_BACKUP_ALLOW_NONROOT=1 OSCAR_USB_BACKUP_SKIP_SYSTEMD=1 \
        OSCAR_STORAGE_LOCK_DIR="$l_lock_dir" OSCAR_USB_LOCK_WAIT_SECONDS=1 \
        bash "$l_cold/oscar-usb-backup.sh" restore --from "$l_usb" --backup-key "$l_deploy/secrets/backup-key.txt" --confirm RESTORE 2>&1) && {
        echo "FAIL(#132): usb-backup restore (cold host) ignored active oscar-storage lock!"; exit 1
    } || true
    grep -Fq "$unified_lock" <<<"$cold_err" || { echo "FAIL(#132): unexpected cold restore lock error: $cold_err"; exit 1; }

    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    trap - EXIT

    # 2d. Reverse direction: usb-backup acquire_storage_lock excludes oscar-storage.sh acquire_storage_admin_lock!
    usb_holder_ready="$l_root/usb-holder.ready"
    (
        export OSCAR_STORAGE_LOCK_DIR="$l_lock_dir"
        script_dir="$l_deploy"
        fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
        eval "$(sed -n '/^env_value()/,/^}/p' "$l_deploy/oscar-usb-backup.sh")"
        eval "$(sed -n '/^file_owner_id()/,/^acquire_storage_lock()/{ /^acquire_storage_lock()/!p; }' "$l_deploy/oscar-usb-backup.sh")"
        eval "$(sed -n '/^acquire_storage_lock()/,/^}/p' "$l_deploy/oscar-usb-backup.sh")"
        acquire_storage_lock 5
        : >"$usb_holder_ready"
        exec sleep 30
    ) &
    holder_pid=$!
    trap 'kill "$holder_pid" 2>/dev/null || true; wait "$holder_pid" 2>/dev/null || true' EXIT
    for _t in {1..50}; do [[ -f $usb_holder_ready ]] && break; sleep 0.1; done
    [[ -f $usb_holder_ready ]] || { echo "FAIL(#132): usb lock holder did not start"; exit 1; }

    storage_err=$(bash -Eeuo pipefail -c '
        export OSCAR_STORAGE_TEST_MODE=1
        export OSCAR_STORAGE_LOCK_DIR=$1
        # shellcheck source=/dev/null
        source "$2/oscar-storage.sh" help >/dev/null
        storage_command=backup
        acquire_storage_admin_lock
    ' _ "$l_lock_dir" "$l_deploy" 2>&1) && {
        echo "FAIL(#132): oscar-storage.sh acquire_storage_admin_lock bypassed active usb-backup lock!"; exit 1
    } || true
    grep -Fq 'Another OSCAR storage administration command is already running.' <<<"$storage_err" || {
        echo "FAIL(#132): unexpected oscar-storage lock error: $storage_err"; exit 1
    }

    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    trap - EXIT

    # 2e. Symlinked lock file MUST be rejected
    rm -f "$unified_lock"
    ln -s "$l_root/symlink-target" "$unified_lock"
    if OSCAR_USB_BACKUP_ALLOW_NONROOT=1 OSCAR_USB_BACKUP_SKIP_SYSTEMD=1 \
        OSCAR_USB_BACKUP_CONFIG="$l_root/usb.env" OSCAR_STORAGE_LOCK_DIR="$l_lock_dir" \
        OSCAR_USB_LOCK_WAIT_SECONDS=1 \
        bash "$l_deploy/oscar-usb-backup.sh" sync >/dev/null 2>&1; then
        echo "FAIL(#132): usb-backup accepted symlinked lock file!"
        exit 1
    fi
    echo "  [OK] #132 unified <deployment_id>.lock mutual exclusion (sync + restore + oscar-storage.sh) and symlink/truncation guards verified"
)

ver=${OSCAR_TEST_IMAGE_VERSION:-$(awk -F'"' '/^[[:space:]]*version[[:space:]]*=/ { print $2; exit }' "$repo_root/build.gradle")}
docker image inspect "oscar:$ver" >/dev/null 2>&1 || { echo "SKIP: oscar:$ver image not present locally (host-level #131/#132 regressions PASSED)"; exit 0; }
docker image inspect "oscar-postgis:$ver" >/dev/null 2>&1 || { echo "SKIP: oscar-postgis:$ver image not present locally (host-level #131/#132 regressions PASSED)"; exit 0; }

echo "=== [1/6] Setting up isolated source server ($proj_src) ==="
mkdir -p "$work_root/server-a" "$work_root/server-b" "$work_root/usb-ssd" "$work_root/laptop-copy" "$work_root/escrow"
cp -a "$repo_root/dist/release/." "$work_root/server-a/"
cp -a "$repo_root/dist/release/." "$work_root/server-b/"
sed -i "s/^OSCAR_VERSION=.*/OSCAR_VERSION=$ver/" "$work_root/server-b/.env.example"

# Rewrite compose.yaml in server-a and server-b to use isolated external volumes & ephemeral high ports
python3 - "$work_root/server-a/compose.yaml" "$vol_state_src" "$vol_pg_src" <<'PY'
import sys, pathlib, re
p = pathlib.Path(sys.argv[1])
txt = p.read_text()
txt = txt.replace("name: oscar_oscar_state", f"name: {sys.argv[2]}")
txt = txt.replace("name: oscar_postgres_data", f"name: {sys.argv[3]}")
txt = re.sub(r'^\s*-\s*"80:8080"\s*\n', '', txt, flags=re.M)
p.write_text(txt)
PY
python3 - "$work_root/server-b/compose.yaml" "$vol_state_dst" "$vol_pg_dst" <<'PY'
import sys, pathlib, re
p = pathlib.Path(sys.argv[1])
txt = p.read_text()
txt = txt.replace("name: oscar_oscar_state", f"name: {sys.argv[2]}")
txt = txt.replace("name: oscar_postgres_data", f"name: {sys.argv[3]}")
txt = re.sub(r'^\s*-\s*"80:8080"\s*\n', '', txt, flags=re.M)
p.write_text(txt)
PY

dep_id="11111111-2222-4333-8444-555555555555"
arch_a="$work_root/storage-a/archive"
arch_b="$work_root/storage-b/archive"
mkdir -p "$arch_a/datasets/observations/date=2026-10-01/profile=RAW_GATED" "$work_root/server-a/secrets" "$work_root/server-a/tls"
printf 'PARQUET_GEN_1_PAYLOAD\n' >"$arch_a/datasets/observations/date=2026-10-01/profile=RAW_GATED/gen-001.parquet"
cat >"$arch_a/.oscar-storage-root" <<EOF
format=oscar-storage-root-identity
version=1
deployment_id=$dep_id
root_kind=archive
adoption=new
claimed_at=2026-10-01T00:00:00Z
adopted_at=none
adopted_by=none
EOF
chmod 0600 "$arch_a/.oscar-storage-root"

cat >"$work_root/server-a/.env" <<EOF
OSCAR_VERSION=$ver
OSCAR_DEPLOYMENT_ID=$dep_id
OSCAR_HOSTNAME=oscar-test.local
OSCAR_HTTPS_PORT=18443
OSCAR_TIMEZONE=UTC
OSCAR_ARCHIVE_DIR=$arch_a
OSCAR_BACKUP_MODE=disabled
OSCAR_SECRETS_DIR=./secrets
OSCAR_TLS_DIR=./tls
OSCAR_BACKUP_KEY_FILE=./secrets/backup-key.txt
EOF

printf 'test-admin-pass\n' >"$work_root/server-a/secrets/oscar-admin-password.txt"
printf 'test-db-pass\n' >"$work_root/server-a/secrets/oscar-db-password.txt"
printf 'test-pg-boot-pass\n' >"$work_root/server-a/secrets/postgres-bootstrap-password.txt"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=oscar-test.local" \
    -keyout "$work_root/server-a/tls/server.key" -out "$work_root/server-a/tls/server.crt" >/dev/null 2>&1

docker volume create --label "com.botts.oscar.deployment-id=$dep_id" "$vol_state_src" >/dev/null
docker volume create --label "com.botts.oscar.deployment-id=$dep_id" "$vol_pg_src" >/dev/null

# Populate initial state volume (including frame-01.jpg + frame-03.jpg + dailyfile CSV + config.json)
docker run --rm --user 0:0 --volume "$vol_state_src:/state" --entrypoint sh "oscar:$ver" -eu -c '
    mkdir -p /state/.moduledata /state/files/dailyfiles /state/files/videos/retained-media/v1/events/ev1 /state/files/ocr/crops/2026-11-18
    printf "[{\"id\":\"seed\"}]\n" >/state/config.json
    printf "{\"users\":[\"admin\"]}\n" >/state/.moduledata/oscar-identity.json
    printf "lane1,2026-11-18,initial\n" >/state/files/dailyfiles/lane-01_2026-11-18.csv
    printf "FRAME01_SECONDARY\n" >/state/files/videos/retained-media/v1/events/ev1/frame-01.jpg
    printf "FRAME03_PRIMARY\n" >/state/files/videos/retained-media/v1/events/ev1/frame-03.jpg
    printf "OCR_CROP_1\n" >/state/files/ocr/crops/2026-11-18/crop1.jpg
    chown -R 10001:10001 /state
'

docker compose --project-name "$proj_src" --project-directory "$work_root/server-a" \
    --env-file "$work_root/server-a/.env" --file "$work_root/server-a/compose.yaml" \
    up --detach --no-build --pull never --wait postgres

pg_cid_a=$(docker compose --project-name "$proj_src" --project-directory "$work_root/server-a" \
    --env-file "$work_root/server-a/.env" --file "$work_root/server-a/compose.yaml" ps --quiet postgres | tr -d '[:space:]')
for _pg_try in {1..30}; do
    docker exec "$pg_cid_a" sh -c 'PGPASSWORD=test-pg-boot-pass psql -U oscar_bootstrap -d gis -c "SELECT 1"' >/dev/null 2>&1 && break
    sleep 1
done
docker exec "$pg_cid_a" sh -c 'PGPASSWORD=test-pg-boot-pass psql -U oscar_bootstrap -d gis -c "CREATE TABLE usb_test_audit(id serial primary key, note text); INSERT INTO usb_test_audit(note) VALUES ('\''before_eject'\'');"' >/dev/null

run_usb_a() {
    OSCAR_USB_BACKUP_ALLOW_NONROOT=1 \
    OSCAR_USB_BACKUP_SKIP_SYSTEMD=1 \
    OSCAR_USB_BACKUP_CONFIG="$work_root/usb-a.env" \
    OSCAR_STORAGE_LOCK_DIR="$work_root/locks" \
    OSCAR_COMPOSE_PROJECT_NAME="$proj_src" \
    OSCAR_STATE_VOLUME="$vol_state_src" \
    OSCAR_POSTGRES_VOLUME="$vol_pg_src" \
    bash "$work_root/server-a/oscar-setup.sh" usb-backup "$@"
}

echo "=== [2/6] Testing prepare-drive (continual mode) & O(1) immutable pack skip ==="
run_usb_a prepare-drive --path "$work_root/usb-ssd" --mode continual --interval-minutes 15
cp -f "$work_root/server-a/secrets/backup-key.txt" "$work_root/escrow/backup-key.txt"

[[ -f "$work_root/usb-ssd/README-DATA-ADMIN.txt" ]]
[[ -f "$work_root/usb-ssd/COPY-TO-ANOTHER-DRIVE.bat" ]]
[[ -x "$work_root/usb-ssd/copy-to-another-drive.sh" ]]
[[ -f "$work_root/usb-ssd/OSCAR-Backup/packs/archive/archive-2026-10-01.tar" ]]

pack_mtime_before=$(stat -c %Y "$work_root/usb-ssd/OSCAR-Backup/packs/archive/archive-2026-10-01.tar")
pg_pack_initial=$(find "$work_root/usb-ssd/OSCAR-Backup/packs/postgres" -maxdepth 1 -type f -name 'pg-*.tar' | head -n 1)
[[ -n $pg_pack_initial && -f "$pg_pack_initial.sha256" ]] || { echo "FAIL: initial packs/postgres/pg-*.tar missing!"; exit 1; }
pg_pack_mtime_before=$(stat -c %Y "$pg_pack_initial")
sleep 2
# Scheduled continual tick within adaptive PG window must reuse pg-*.tar and run O(delta) incremental state scan!
OSCAR_USB_PG_BASEBACKUP_INTERVAL_MINUTES=180 run_usb_a sync --if-attached --scheduled
pack_mtime_after=$(stat -c %Y "$work_root/usb-ssd/OSCAR-Backup/packs/archive/archive-2026-10-01.tar")
[[ $pack_mtime_before == "$pack_mtime_after" ]] || { echo "FAIL: historical archive pack was rewritten!"; exit 1; }
[[ -f $pg_pack_initial && $(stat -c %Y "$pg_pack_initial") == "$pg_pack_mtime_before" ]] || {
    echo "FAIL: scheduled continual tick rewrote PostgreSQL base pack instead of reusing it!"
    exit 1
}
latest_sched_snap=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$work_root/usb-ssd/OSCAR-Backup/LATEST" | tr -d '\r[:space:]')
grep -Fq '"stateScanMode": "incremental"' "$work_root/usb-ssd/OSCAR-Backup/snapshots/$latest_sched_snap/epoch.json" || {
    echo "FAIL: scheduled continual tick did not record stateScanMode=incremental"
    cat "$work_root/usb-ssd/OSCAR-Backup/snapshots/$latest_sched_snap/epoch.json"
    exit 1
}
# Manual sync must ALWAYS capture a fresh PostgreSQL base pack, run full state scan, and GC old pg-*.tar!
run_usb_a sync
pg_pack_count=$(find "$work_root/usb-ssd/OSCAR-Backup/packs/postgres" -maxdepth 1 -type f -name 'pg-*.tar' | wc -l | tr -d '[:space:]')
[[ $pg_pack_count == "1" ]] || { echo "FAIL: expected exactly 1 active pg-*.tar after GC, got $pg_pack_count"; exit 1; }
pg_pack_after_manual=$(find "$work_root/usb-ssd/OSCAR-Backup/packs/postgres" -maxdepth 1 -type f -name 'pg-*.tar' | head -n 1)
[[ $pg_pack_after_manual != "$pg_pack_initial" ]] || { echo "FAIL: manual sync did not capture a fresh pg-*.tar!"; exit 1; }
latest_manual_snap=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$work_root/usb-ssd/OSCAR-Backup/LATEST" | tr -d '\r[:space:]')
grep -Fq '"stateScanMode": "full"' "$work_root/usb-ssd/OSCAR-Backup/snapshots/$latest_manual_snap/epoch.json" || {
    echo "FAIL: manual sync did not record stateScanMode=full"
    exit 1
}

echo "=== [3/6] Testing seamless mode switching (continual <-> occasional <-> disabled) ==="
run_usb_a mode occasional
grep -Fq "Configured Mode:       occasional" <<<"$(run_usb_a status)"
run_usb_a mode disabled
grep -Fq "Configured Mode:       disabled" <<<"$(run_usb_a status)"
run_usb_a mode continual --interval-minutes 10
grep -Fq "Configured Mode:       continual" <<<"$(run_usb_a status)"

echo "=== [4/6] Testing Field Data Admin eject -> laptop copy -> record while unplugged ==="
run_usb_a eject
grep -Fq "DETACHED" <<<"$(run_usb_a status)"
# Background timer tick while unplugged must succeed cleanly with exit 0
grep -Fq "DETACHED" <<<"$(run_usb_a sync --if-attached)"

# Laptop Visit #1 copy
grep -Fq "VERIFIED OK" <<<"$(bash "$work_root/usb-ssd/copy-to-another-drive.sh" "$work_root/laptop-copy")"

# Simulate new portal data arriving WHILE the USB SSD is unplugged (plus Day-1 compaction on date=2026-10-01 and Day-30 secondary frame pruning!)
docker exec "$pg_cid_a" sh -c 'PGPASSWORD=test-pg-boot-pass psql -U oscar_bootstrap -d gis -c "INSERT INTO usb_test_audit(note) VALUES ('\''recorded_while_usb_unplugged'\'');"' >/dev/null
printf 'PARQUET_GEN_1_COMPACTED\n' >"$arch_a/datasets/observations/date=2026-10-01/profile=RAW_GATED/gen-001-compacted.parquet"
mkdir -p "$arch_a/datasets/observations/date=2026-10-02/profile=RAW_GATED"
printf 'PARQUET_GEN_2_WHILE_UNPLUGGED\n' >"$arch_a/datasets/observations/date=2026-10-02/profile=RAW_GATED/gen-002.parquet"
docker run --rm --user 0:0 --volume "$vol_state_src:/state" --entrypoint sh "oscar:$ver" -eu -c '
    rm -f /state/files/videos/retained-media/v1/events/ev1/frame-01.jpg
    mkdir -p /state/files/videos/retained-media/v1/events/ev2
    printf "FRAME03_WHILE_UNPLUGGED\n" >/state/files/videos/retained-media/v1/events/ev2/frame-03.jpg
    printf "lane1,2026-11-19,while_unplugged\n" >/state/files/dailyfiles/lane-01_2026-11-19.csv
    chown -R 10001:10001 /state
'

echo "=== [5/6] Plugging USB SSD back in (attach), exercising Admin UI host agent queue, & delta-copying to laptop drive ==="
run_usb_a attach
[[ -f "$work_root/usb-ssd/OSCAR-Backup/packs/archive/archive-2026-10-02.tar" ]]
# Compacted date=2026-10-01 must have been rebuilt via copy-on-write generation pack and legacy pack GC'd post-commit
[[ ! -e "$work_root/usb-ssd/OSCAR-Backup/packs/archive/archive-2026-10-01.tar" ]] || {
    echo "FAIL: legacy archive-2026-10-01.tar was not GC'd after copy-on-write compaction rebuild!"; exit 1
}
compacted_pack_count=$(find "$work_root/usb-ssd/OSCAR-Backup/packs/archive" -maxdepth 1 -type f -name 'archive-2026-10-01-*.tar' | wc -l | tr -d '[:space:]')
[[ $compacted_pack_count == "1" ]] || {
    echo "FAIL: expected 1 generation-suffixed archive-2026-10-01-<snapId>.tar, got $compacted_pack_count"; exit 1
}
# Unified deployment lock file (<dep_id>.lock) must exist in OSCAR_STORAGE_LOCK_DIR (never oscar-storage-<dep_id>.lock)
[[ -f "$work_root/locks/${dep_id}.lock" && ! -e "$work_root/locks/oscar-storage-${dep_id}.lock" ]] || {
    echo "FAIL: expected unified lock $work_root/locks/${dep_id}.lock"; ls -la "$work_root/locks"; exit 1
}

# Exercise Admin Panel control queue (agent-tick: refresh-status, H-10 default-deny + authorized export-backup-key, set-mode, eject -> SAFE_TO_UNPLUG, attach -> ATTACHED)
ctrl_dir="$work_root/usb-control"
key_marker="$work_root/usb-key-export.allow"
mkdir -p "$ctrl_dir"
cat >"$ctrl_dir/request.json" <<'EOF'
{"requestId":"req-key-denied-0000","requestedBy":"admin","action":"export-backup-key"}
EOF
OSCAR_USB_CONTROL_DIR="$ctrl_dir" OSCAR_USB_KEY_EXPORT_MARKER="$key_marker" run_usb_a agent-tick
[[ ! -e "$ctrl_dir/escrow-req-key-denied-0000.key" ]] || { echo "FAIL: agent-tick exported backup key without host authorization"; exit 1; }
grep -Fq '"state":"FAILED"' "$ctrl_dir/status.json" || grep -Fq '"state": "FAILED"' "$ctrl_dir/status.json" || { echo "FAIL: expected FAILED status on unauthorized export-backup-key"; cat "$ctrl_dir/status.json"; exit 1; }

OSCAR_USB_KEY_EXPORT_MARKER="$key_marker" run_usb_a authorize-key-export --ttl-seconds 120 >/dev/null
cat >"$ctrl_dir/request.json" <<'EOF'
{"requestId":"req-key-0001","requestedBy":"admin","action":"export-backup-key"}
EOF
OSCAR_USB_CONTROL_DIR="$ctrl_dir" OSCAR_USB_KEY_EXPORT_MARKER="$key_marker" run_usb_a agent-tick
[[ -s "$ctrl_dir/escrow-req-key-0001.key" ]] || { echo "FAIL: agent-tick did not export backup key after authorize-key-export"; exit 1; }
cmp -s "$ctrl_dir/escrow-req-key-0001.key" "$work_root/escrow/backup-key.txt" || { echo "FAIL: exported key mismatch"; exit 1; }
rm -f "$ctrl_dir/escrow-req-key-0001.key" "$key_marker"

cat >"$ctrl_dir/request.json" <<'EOF'
{"requestId":"req-eject-0002","requestedBy":"admin","action":"eject","noSync":true}
EOF
OSCAR_USB_CONTROL_DIR="$ctrl_dir" run_usb_a agent-tick
grep -Fq '"driveState": "SAFE_TO_UNPLUG"' "$ctrl_dir/status.json" || { echo "FAIL: expected SAFE_TO_UNPLUG in status.json"; cat "$ctrl_dir/status.json"; exit 1; }

cat >"$ctrl_dir/request.json" <<'EOF'
{"requestId":"req-attach-0003","requestedBy":"admin","action":"attach"}
EOF
OSCAR_USB_CONTROL_DIR="$ctrl_dir" run_usb_a agent-tick
grep -Fq '"driveState": "ATTACHED"' "$ctrl_dir/status.json" || { echo "FAIL: expected ATTACHED in status.json"; cat "$ctrl_dir/status.json"; exit 1; }

grep -Fq "VERIFIED OK" <<<"$(bash "$work_root/usb-ssd/copy-to-another-drive.sh" "$work_root/laptop-copy")"

# Stop source server before spinning up replacement server
docker compose --project-name "$proj_src" --project-directory "$work_root/server-a" \
    --env-file "$work_root/server-a/.env" --file "$work_root/server-a/compose.yaml" down >/dev/null

echo "=== [6/6] Restoring laptop copy onto brand-new UNINITIALIZED server ($proj_dst) ==="
# Override port on restored .env after decrypt? Wait: server-a already used port 18443 which is now free!
OSCAR_USB_BACKUP_ALLOW_NONROOT=1 \
OSCAR_USB_BACKUP_SKIP_SYSTEMD=1 \
OSCAR_USB_RESTORE_POSTGRES_ONLY=1 \
OSCAR_USB_BACKUP_CONFIG="$work_root/usb-b.env" \
OSCAR_STORAGE_LOCK_DIR="$work_root/locks" \
OSCAR_COMPOSE_PROJECT_NAME="$proj_dst" \
OSCAR_STATE_VOLUME="$vol_state_dst" \
OSCAR_POSTGRES_VOLUME="$vol_pg_dst" \
bash "$work_root/server-b/oscar-setup.sh" usb-backup restore \
    --from "$work_root/laptop-copy" \
    --backup-key "$work_root/escrow/backup-key.txt" \
    --archive-dir "$arch_b" \
    --confirm RESTORE

# Verify every piece of historical + while-unplugged state on the brand-new replacement machine!
pg_cid_b=$(docker compose --project-name "$proj_dst" --project-directory "$work_root/server-b" \
    --env-file "$work_root/server-b/.env" --file "$work_root/server-b/compose.yaml" ps --quiet postgres | tr -d '[:space:]')
for _pg_try in {1..30}; do
    docker exec "$pg_cid_b" sh -c 'PGPASSWORD=test-pg-boot-pass psql -U oscar_bootstrap -d gis -c "SELECT 1"' >/dev/null 2>&1 && break
    sleep 1
done
notes=$(docker exec "$pg_cid_b" sh -c 'PGPASSWORD=test-pg-boot-pass psql -U oscar_bootstrap -d gis -tAc "SELECT note FROM usb_test_audit ORDER BY id;"' | tr '\n' ',')
[[ $notes == "before_eject,recorded_while_usb_unplugged," ]] || { echo "FAIL: restored DB rows mismatch: $notes"; exit 1; }

# Prove non-root OSCAR runtime user (10001:10001) can read every restored cold Parquet generation & state file!
docker run --rm --user 10001:10001 --volume "$arch_b:/archive:ro" --volume "$vol_state_dst:/state:ro" --entrypoint sh "oscar:$ver" -eu -c '
    test "$(cat /archive/datasets/observations/date=2026-10-01/profile=RAW_GATED/gen-001.parquet)" = "PARQUET_GEN_1_PAYLOAD"
    test "$(cat /archive/datasets/observations/date=2026-10-01/profile=RAW_GATED/gen-001-compacted.parquet)" = "PARQUET_GEN_1_COMPACTED"
    test "$(cat /archive/datasets/observations/date=2026-10-02/profile=RAW_GATED/gen-002.parquet)" = "PARQUET_GEN_2_WHILE_UNPLUGGED"
    test -f /state/files/dailyfiles/lane-01_2026-11-18.csv
    test -f /state/files/dailyfiles/lane-01_2026-11-19.csv
    test -f /state/files/videos/retained-media/v1/events/ev1/frame-03.jpg
    test -f /state/files/videos/retained-media/v1/events/ev2/frame-03.jpg
    test ! -e /state/files/videos/retained-media/v1/events/ev1/frame-01.jpg
    test -f /state/.moduledata/oscar-identity.json
'

[[ $(wc -l <"$arch_b/.oscar-storage-root" | tr -d '[:space:]') == 8 &&
   $(grep -Fxc 'format=oscar-storage-root-identity' "$arch_b/.oscar-storage-root") == 1 &&
   $(grep -Fxc 'version=1' "$arch_b/.oscar-storage-root") == 1 &&
   $(grep -Fxc "deployment_id=$dep_id" "$arch_b/.oscar-storage-root") == 1 &&
   $(grep -Fxc 'root_kind=archive' "$arch_b/.oscar-storage-root") == 1 &&
   $(grep -Fxc 'adoption=new' "$arch_b/.oscar-storage-root") == 1 &&
   $(grep -Fxc 'adopted_at=none' "$arch_b/.oscar-storage-root") == 1 &&
   $(grep -Fxc 'adopted_by=none' "$arch_b/.oscar-storage-root") == 1 ]] || {
    echo "FAIL: restored .oscar-storage-root did not match canonical 8-line identity schema:"
    cat "$arch_b/.oscar-storage-root"
    exit 1
}

echo "ALL CONTINUAL & OCCASIONAL USB NVMe BACKUP / EJECT / LAPTOP-COPY / CATCH-UP / BARE-METAL RESTORE CHECKS PASSED!"
