#!/usr/bin/env bash
# OSCAR Incremental & Continual USB Backup Container Engine
# Runs inside the hardened oscar:<version> container (--network none) on both
# Ubuntu Server 24.04 LTS and Windows 11 (Docker Desktop + WSL 2) so backup
# packs, HMAC manifests, and restores are 100% portable across host platforms.
set -Eeuo pipefail

ENGINE_SCRATCH_BASE=${OSCAR_USB_ENGINE_SCRATCH:-/tmp}
BACKUP_MOUNT=${OSCAR_USB_ENGINE_BACKUP_DIR:-/backup}
ARCHIVE_MOUNT=${OSCAR_USB_ENGINE_ARCHIVE_DIR:-/archive}
STATE_MOUNT=${OSCAR_USB_ENGINE_STATE_DIR:-/state}
DEPLOYMENT_MOUNT=${OSCAR_USB_ENGINE_DEPLOYMENT_DIR:-/deployment}
BACKUP_KEY_PATH=${OSCAR_USB_ENGINE_KEY_FILE:-/backup-key.txt}
REMOTE_ACCESS_MOUNT=${OSCAR_USB_ENGINE_REMOTE_ACCESS_DIR:-/remote-access-src}
RESTORE_CREDS_MOUNT=${OSCAR_USB_ENGINE_RESTORE_CREDS_DIR:-/restore-creds}
mkdir -p "$ENGINE_SCRATCH_BASE"
ENGINE_SCRATCH=$(mktemp -d "${ENGINE_SCRATCH_BASE%/}/oscar-usb-engine.XXXXXX")
export TMPDIR="$ENGINE_SCRATCH"
cleanup_engine_scratch() {
    local rc=$?
    set +e
    trap '' HUP INT TERM
    rm -rf -- "${ENGINE_SCRATCH:-}"
    return "$rc"
}
trap cleanup_engine_scratch EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

valid_snapshot_id() {
    [[ ${1:-} =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]]
}

sha256_file() {
    sha256sum -- "$1" | awk '{print $1}'
}

hmac_file_base64() {
    local target=$1 key_file=$2
    openssl dgst -sha256 -mac HMAC -macopt "key:$(cat "$key_file")" -binary "$target" | openssl base64 -A
}

json_escape_engine() {
    local s=${1:-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/ }
    s=${s//$'\r'/}
    s=${s//$'\t'/ }
    printf '%s' "$s"
}

write_last_verify_record() {
    local backup_root=$1 verified_at=$2 passed=$3 snapshot_id=$4 message=$5
    [[ -d $backup_root && ! -L $backup_root && -w $backup_root ]] || return 0
    local dest="$backup_root/last-verify.json"
    [[ ! -L $dest ]] || return 0
    local passed_bool=false
    [[ $passed == true ]] && passed_bool=true
    local tmp
    tmp=$(mktemp "$backup_root/.last-verify.json.tmp.XXXXXX" 2>/dev/null) || return 0
    cat >"$tmp" <<EOF
{
  "schemaVersion": 1,
  "verifiedAt": "$(json_escape_engine "$verified_at")",
  "passed": $passed_bool,
  "snapshotId": "$(json_escape_engine "$snapshot_id")",
  "message": "$(json_escape_engine "$message")"
}
EOF
    chmod 0644 "$tmp" 2>/dev/null || true
    sync -f "$tmp" 2>/dev/null || true
    if [[ ! -L $dest ]]; then
        mv -f -- "$tmp" "$dest" 2>/dev/null || rm -f -- "$tmp" 2>/dev/null || true
    else
        rm -f -- "$tmp" 2>/dev/null || true
    fi
}

write_carrier_helpers() {
    local usb_root=$1
    [[ -d $usb_root ]] || fail "USB carrier root does not exist: $usb_root"

    cat >"$usb_root/README-DATA-ADMIN.txt" <<'EOF'
================================================================================
OSCAR PORTABLE / CONTINUAL USB NVMe BACKUP CARRIER
================================================================================

This drive contains an encrypted-credential, HMAC-authenticated incremental
OSCAR portal backup inside the "OSCAR-Backup" folder.

1. COPYING THIS BACKUP ON YOUR LAPTOP (WINDOWS, macOS, OR LINUX)
--------------------------------------------------------------------------------
- Do NOT edit, rename, or delete individual files inside "OSCAR-Backup".
- Keep the site's "backup-key.txt" stored separately from this drive.
- To copy this backup onto another external SSD or laptop folder quickly
  (transferring ONLY new daily packs since your last visit and verifying
  SHA-256 checksums):
    * Windows laptop: Double-click COPY-TO-ANOTHER-DRIVE.bat
      (or run: COPY-TO-ANOTHER-DRIVE.bat "E:\Site-Backup-Copy")
    * macOS / Linux laptop:
      bash ./copy-to-another-drive.sh "/Volumes/ArchiveSSD/Site-Backup-Copy"
- Standard File Explorer / Finder copy of the entire "OSCAR-Backup" folder
  is also supported.

2. RETURNING THIS DRIVE TO THE OSCAR SERVER
--------------------------------------------------------------------------------
- Simply plug this USB NVMe SSD back into the OSCAR server's USB 3.x port.
- In "continual" mode, OSCAR automatically detects the drive and pulls in all
  radiation telemetry, Daily-File CSVs, retained JPEGs, OCR crops, and database
  updates recorded while the drive was disconnected.
- In "occasional" mode (or to trigger immediate catch-up manually), run:
    * Ubuntu:  sudo bash oscar.sh usb-backup attach
    * Windows: .\oscar.bat usb-backup attach

3. RESTORING ONTO A REPLACEMENT OSCAR SERVER
--------------------------------------------------------------------------------
- Ubuntu:
    sudo bash oscar.sh usb-backup restore \
      --from /srv/oscar-usb-backup \
      --backup-key /secure/path/backup-key.txt \
      --confirm RESTORE
- Windows:
    .\oscar.bat usb-backup restore `
      -From R:\ `
      -BackupKey C:\secure\backup-key.txt `
      -Confirm RESTORE
================================================================================
EOF

    cat >"$usb_root/COPY-TO-ANOTHER-DRIVE.bat" <<'EOF'
@echo off
setlocal EnableExtensions
title OSCAR USB Backup - Copy and Verify to Another Drive

set "SRC_DIR=%~dp0OSCAR-Backup"
if not exist "%SRC_DIR%\LATEST" (
    echo ERROR: "%SRC_DIR%\LATEST" was not found on this drive.
    pause
    exit /b 1
)

set "DEST_ROOT=%~1"
if "%DEST_ROOT%"=="" (
    echo Enter destination folder on your laptop or second SSD
    echo Example: E:\OSCAR-Site-Archive
    set /p "DEST_ROOT=Destination path: "
)
if "%DEST_ROOT%"=="" (
    echo Cancelled.
    exit /b 1
)

set "DEST_BACKUP=%DEST_ROOT%\OSCAR-Backup"
echo.
echo [1/2] Incrementally copying OSCAR-Backup to "%DEST_BACKUP%" ...
robocopy "%SRC_DIR%" "%DEST_BACKUP%" /MIR /XO /FFT /MT:8 /R:2 /W:2 /NP /NFL /NDL
set "RC=%ERRORLEVEL%"
if %RC% GEQ 8 (
    echo ERROR: robocopy reported failure code %RC%.
    pause
    exit /b %RC%
)
copy /Y "%SRC_DIR%\LATEST" "%DEST_BACKUP%\LATEST" >nul 2>&1
copy /Y "%SRC_DIR%\.oscar-usb-backup-root" "%DEST_BACKUP%\.oscar-usb-backup-root" >nul 2>&1
if exist "%SRC_DIR%\packs\state\catalog.tsv" copy /Y "%SRC_DIR%\packs\state\catalog.tsv" "%DEST_BACKUP%\packs\state\catalog.tsv" >nul 2>&1
copy /Y "%~dp0README-DATA-ADMIN.txt" "%DEST_ROOT%\README-DATA-ADMIN.txt" >nul 2>&1
copy /Y "%~dp0COPY-TO-ANOTHER-DRIVE.bat" "%DEST_ROOT%\COPY-TO-ANOTHER-DRIVE.bat" >nul 2>&1
copy /Y "%~dp0copy-to-another-drive.sh" "%DEST_ROOT%\copy-to-another-drive.sh" >nul 2>&1

echo [2/2] Verifying snapshot SHA-256 digests at "%DEST_BACKUP%" ...
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command ^
  "$ErrorActionPreference='Stop'; " ^
  "$latestLine = Get-Content -LiteralPath '%DEST_BACKUP%\LATEST' | Where-Object { $_ -like 'snapshot_id=*' } | Select-Object -First 1; " ^
  "if (-not $latestLine) { throw 'Invalid LATEST pointer' }; " ^
  "$snapId = $latestLine.Substring('snapshot_id='.Length); " ^
  "$snapDir = Join-Path '%DEST_BACKUP%\snapshots' $snapId; " ^
  "Get-Content -LiteralPath (Join-Path $snapDir 'SHA256SUMS') | ForEach-Object { " ^
  "  if ($_ -match '^([0-9a-f]{64})  \./(.+)$') { " ^
  "    $p = Join-Path $snapDir ($Matches[2] -replace '/','\'); " ^
  "    $h = (Get-FileHash -Algorithm SHA256 -LiteralPath $p).Hash.ToLowerInvariant(); " ^
  "    if ($h -ne $Matches[1]) { throw ('Checksum mismatch: ' + $p) } " ^
  "  } " ^
  "}; " ^
  "Write-Host ('VERIFIED OK: Snapshot ' + $snapId + ' copied cleanly to %DEST_BACKUP%') -ForegroundColor Green"
if errorlevel 1 (
    echo ERROR: Destination checksum verification failed!
    pause
    exit /b 1
)
echo.
echo Copy and verification complete. You can now safely eject this drive and
echo plug the OSCAR USB NVMe SSD back into the OSCAR server.
if "%~1"=="" pause
exit /b 0
EOF
    sed -i 's/$/\r/' "$usb_root/COPY-TO-ANOTHER-DRIVE.bat" 2>/dev/null || true

    cat >"$usb_root/copy-to-another-drive.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
src_backup="$script_dir/OSCAR-Backup"
[[ -f "$src_backup/LATEST" ]] || { echo "ERROR: $src_backup/LATEST not found." >&2; exit 1; }

dest_root=${1:-}
if [[ -z $dest_root ]]; then
    printf 'Enter destination directory on your laptop or second drive: '
    IFS= read -r dest_root
fi
[[ -n $dest_root ]] || { echo "Cancelled." >&2; exit 1; }

mkdir -p "$dest_root/OSCAR-Backup"
echo "[1/2] Incrementally syncing OSCAR-Backup -> $dest_root/OSCAR-Backup ..."
if command -v rsync >/dev/null 2>&1; then
    rsync -rt --delete-after "$src_backup/" "$dest_root/OSCAR-Backup/"
else
    rm -rf "$dest_root/OSCAR-Backup"
    cp -R "$src_backup" "$dest_root/OSCAR-Backup"
fi
cp -f "$src_backup/LATEST" "$dest_root/OSCAR-Backup/LATEST"
cp -f "$src_backup/.oscar-usb-backup-root" "$dest_root/OSCAR-Backup/.oscar-usb-backup-root" 2>/dev/null || true
[[ -f "$src_backup/packs/state/catalog.tsv" ]] && cp -f "$src_backup/packs/state/catalog.tsv" "$dest_root/OSCAR-Backup/packs/state/catalog.tsv" || true
cp -f "$script_dir/README-DATA-ADMIN.txt" "$dest_root/" 2>/dev/null || true
cp -f "$script_dir/COPY-TO-ANOTHER-DRIVE.bat" "$dest_root/" 2>/dev/null || true
cp -f "$script_dir/copy-to-another-drive.sh" "$dest_root/" 2>/dev/null || true

snap_id=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$dest_root/OSCAR-Backup/LATEST" | tr -d '\r')
snap_dir="$dest_root/OSCAR-Backup/snapshots/$snap_id"
echo "[2/2] Verifying snapshot $snap_id SHA-256 digests ..."
(
    cd "$snap_dir"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c SHA256SUMS >/dev/null
    else
        shasum -a 256 -c SHA256SUMS >/dev/null
    fi
)
echo "VERIFIED OK: Snapshot $snap_id copied cleanly to $dest_root/OSCAR-Backup"
EOF
    chmod 0755 "$usb_root/copy-to-another-drive.sh" 2>/dev/null || true
}

# Coalesce trailing small (< 128 MiB) sub-day state delta packs using pure
# sequential `tar --concatenate` (zero /tmp tmpfs extraction, zero NTFS MFT
# directory/inode churn, and never rewriting >= 128 MiB base packs).
# Non-destructive (copy-on-write): always writes a new higher-sequence pack
# filename and updates only the staged catalog; existing packs referenced by
# LATEST remain completely untouched until post-commit GC.
coalesce_state_packs_if_needed() {
    local state_packs_dir=$1 catalog_file=$2 today_utc=$3 scratch=$4 created_log=${5:-}
    [[ -f $catalog_file ]] || return 0

    cut -f4 "$catalog_file" | grep -E '^pack-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}\.tar$' |
        LC_ALL=C sort -u >"$scratch/active_catalog_packs.list" || true
    [[ -s "$scratch/active_catalog_packs.list" ]] || { rm -f -- "$scratch/active_catalog_packs.list"; return 0; }

    local day count merged_path merged_pack p sz idx total_bytes max_seq disk_pack dseq
    local -a all_day_packs=() rev_small=() small_packs=()
    for day in $(cut -c6-15 "$scratch/active_catalog_packs.list" | LC_ALL=C sort -u); do
        all_day_packs=()
        while IFS= read -r p; do
            [[ -n $p && -f "$state_packs_dir/$p" ]] && all_day_packs+=("$p")
        done < <(grep -E "^pack-${day}-[0-9]{6}\.tar$" "$scratch/active_catalog_packs.list" | LC_ALL=C sort)
        rev_small=()
        total_bytes=0
        for ((idx = ${#all_day_packs[@]} - 1; idx >= 0; idx--)); do
            p=${all_day_packs[$idx]}
            sz=$(stat -c '%s' "$state_packs_dir/$p" 2>/dev/null || printf '0')
            if ((sz < 134217728 && total_bytes + sz < 536870912)); then
                rev_small+=("$p")
                total_bytes=$((total_bytes + sz))
            else
                break
            fi
        done
        small_packs=()
        for ((idx = ${#rev_small[@]} - 1; idx >= 0; idx--)); do
            small_packs+=("${rev_small[$idx]}")
        done
        count=${#small_packs[@]}
        if [[ $day != "$today_utc" && $count -gt 1 ]] || [[ $day == "$today_utc" && $count -ge 6 ]]; then
            max_seq=0
            while IFS= read -r disk_pack; do
                if [[ $disk_pack =~ ^pack-[0-9-]+-([0-9]{6})\.tar$ ]]; then
                    dseq=$((10#${BASH_REMATCH[1]}))
                    ((dseq > max_seq)) && max_seq=$dseq
                fi
            done < <(find "$state_packs_dir" -maxdepth 1 -type f -name "pack-${day}-*.tar" -printf '%f\n' 2>/dev/null)
            merged_pack=$(printf 'pack-%s-%06d.tar' "$day" "$((max_seq + 1))")
            merged_path="$state_packs_dir/${merged_pack}.coalesce.tmp"
            rm -f -- "$merged_path"
            cp -f -- "$state_packs_dir/${small_packs[0]}" "$merged_path"
            for ((idx = 1; idx < count; idx++)); do
                tar --concatenate --file="$merged_path" "$state_packs_dir/${small_packs[$idx]}"
            done
            printf '%s\n' "${small_packs[@]}" >"$scratch/merged_small_packs.list"
            awk -F'\t' -v OFS='\t' -v target="$merged_pack" '
                FILENAME == ARGV[1] { merged[$0] = 1; next }
                ($4 in merged) { $4 = target }
                { print }
            ' "$scratch/merged_small_packs.list" "$catalog_file" >"$scratch/catalog.updated"
            mv -f -- "$merged_path" "$state_packs_dir/$merged_pack"
            printf '%s  %s\n' "$(sha256_file "$state_packs_dir/$merged_pack")" "$merged_pack" >"$state_packs_dir/$merged_pack.sha256"
            [[ -n $created_log ]] && printf 'packs/state/%s\n' "$merged_pack" >>"$created_log"
            mv -f -- "$scratch/catalog.updated" "$catalog_file"
            rm -f -- "$scratch/merged_small_packs.list"
            sync
        fi
    done
    rm -f -- "$scratch/active_catalog_packs.list"
}

# Reconcile any catalog rows whose small sub-day pack was previously coalesced into a
# higher-numbered pack on the same UTC date before catalog.tsv finished updating.
reconcile_coalesced_catalog_packs() {
    local state_packs_dir=$1 catalog_file=$2 scratch=$3
    [[ -s $catalog_file ]] || return 0
    find "$state_packs_dir" -maxdepth 1 -type f -name 'pack-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar' \
        -printf '%f\n' 2>/dev/null | LC_ALL=C sort >"$scratch/existing_state_packs.list"
    [[ -s "$scratch/existing_state_packs.list" ]] || { rm -f -- "$scratch/existing_state_packs.list"; return 0; }
    cut -f4 "$catalog_file" | LC_ALL=C sort -u >"$scratch/catalog_packs.list"
    LC_ALL=C comm -23 "$scratch/catalog_packs.list" "$scratch/existing_state_packs.list" >"$scratch/missing_catalog_packs.list"
    if [[ -s "$scratch/missing_catalog_packs.list" ]]; then
        awk -F'\t' -v OFS='\t' '
            FILENAME == ARGV[1] {
                existing[$0] = 1
                day = substr($0, 6, 10)
                seq = substr($0, 17, 6) + 0
                idx = ++day_cnt[day]
                day_seq[day, idx] = seq
                day_pack[day, idx] = $0
                next
            }
            {
                p = $4
                if (!(p in existing) && length(p) == 26 && substr(p, 1, 5) == "pack-" && substr(p, 23, 4) == ".tar") {
                    day = substr(p, 6, 10)
                    seq = substr(p, 17, 6) + 0
                    cnt = day_cnt[day] + 0
                    for (i = 1; i <= cnt; i++) {
                        if (day_seq[day, i] > seq) {
                            $4 = day_pack[day, i]
                            break
                        }
                    }
                }
                print
            }
        ' "$scratch/existing_state_packs.list" "$catalog_file" >"$scratch/catalog.reconciled"
        mv -f -- "$scratch/catalog.reconciled" "$catalog_file"
    fi
    rm -f -- "$scratch/existing_state_packs.list" "$scratch/catalog_packs.list" "$scratch/missing_catalog_packs.list"
}

cmd_pack_sync() {
    local snapshot_id=${1:?missing snapshot_id}
    local deployment_id=${2:?missing deployment_id}
    local oscar_version=${3:?missing oscar_version}
    local backup_mode=${4:?missing backup_mode}
    local postgres_lsn=${5:?missing postgres_lsn}
    local epoch_id=${6:?missing epoch_id}
    local timestamp_iso=${7:?missing timestamp_iso}
    local pg_pack_rel=${8:-}
    local pg_pack_sha=${9:-}
    local sync_mode=${10:-full}

    local backup_root="$BACKUP_MOUNT/OSCAR-Backup"
    local work="$backup_root/snapshots/$snapshot_id.partial"
    local archive_packs="$backup_root/packs/archive"
    local state_packs="$backup_root/packs/state"
    local catalog_file="$state_packs/catalog.tsv"
    local staged_prefix="$state_packs/.staged-${snapshot_id}"
    local staged_catalog_replace="${staged_prefix}-catalog.replace.tsv"
    local staged_catalog_append="${staged_prefix}-catalog.append.tsv"
    local staged_inc_epoch="${staged_prefix}-inc-epoch"
    local staged_full_epoch="${staged_prefix}-full-epoch"
    local staged_created_packs="${staged_prefix}-created-packs.list"
    local scratch="$ENGINE_SCRATCH/pack-sync"
    mkdir -p "$scratch"

    mkdir -p "$archive_packs" "$state_packs" "$work"
    rm -f -- "${staged_prefix}-"*
    : >"$staged_created_packs"
    if [[ -n $pg_pack_rel ]]; then
        [[ $pg_pack_rel == packs/postgres/pg-*.tar && -f "$backup_root/$pg_pack_rel" ]] ||
            fail "Referenced PostgreSQL base pack is missing: $pg_pack_rel"
        if [[ -z $pg_pack_sha ]]; then
            if [[ -f "$backup_root/$pg_pack_rel.sha256" ]]; then
                pg_pack_sha=$(awk '{print $1; exit}' "$backup_root/$pg_pack_rel.sha256")
            else
                pg_pack_sha=$(sha256_file "$backup_root/$pg_pack_rel")
            fi
        fi
    else
        [[ -f "$work/postgres.tar" ]] ||
            fail 'Online PostgreSQL base backup (postgres.tar) is missing from staging directory.'
    fi

    local today_utc yesterday_utc cutoff_7d_utc cur_y cur_m prior_ym
    today_utc=$(date -u +%Y-%m-%d)
    yesterday_utc=$(date -u -d 'yesterday' +%Y-%m-%d 2>/dev/null || date -u +%Y-%m-%d)
    cutoff_7d_utc=$(date -u -d '7 days ago' +%Y-%m-%d 2>/dev/null || printf '%s' "$yesterday_utc")
    cur_y=${today_utc:0:4}
    cur_m=${today_utc:5:2}
    if ((10#$cur_m == 1)); then
        prior_ym=$(printf '%04d/12' "$((10#$cur_y - 1))")
    else
        prior_ym=$(printf '%04d/%02d' "$((10#$cur_y))" "$((10#$cur_m - 1))")
    fi

    local full_scan_interval=${OSCAR_USB_FULL_STATE_SCAN_INTERVAL_SECONDS:-604800}
    local scan_start_epoch last_full_epoch=0 last_inc_epoch=0 prev_snap_id='' prev_live_gz='' prev_pack_index='' catalog_snap_id=''
    scan_start_epoch=$(date -u +%s)
    [[ -f "$state_packs/.last-full-scan-epoch" ]] && last_full_epoch=$(tr -d '[:space:]' <"$state_packs/.last-full-scan-epoch" || echo 0)
    [[ -f "$state_packs/.last-inc-scan-epoch" ]] && last_inc_epoch=$(tr -d '[:space:]' <"$state_packs/.last-inc-scan-epoch" || echo 0)
    [[ -f "$state_packs/.catalog-snapshot-id" ]] && catalog_snap_id=$(tr -d '[:space:]' <"$state_packs/.catalog-snapshot-id" || true)
    if [[ -f "$backup_root/LATEST" ]]; then
        prev_snap_id=$(awk -F= '$1 == "snapshot_id" { print $2; exit }' "$backup_root/LATEST" | tr -d '\r[:space:]')
        if [[ -n $prev_snap_id && -s "$backup_root/snapshots/$prev_snap_id/live-immutable-paths.txt.gz" ]]; then
            prev_live_gz="$backup_root/snapshots/$prev_snap_id/live-immutable-paths.txt.gz"
        fi
        if [[ -n $prev_snap_id && -s "$backup_root/snapshots/$prev_snap_id/pack-index.txt" ]]; then
            prev_pack_index="$backup_root/snapshots/$prev_snap_id/pack-index.txt"
        fi
    fi

    local use_fast_archive_inc=false use_fast_incremental=false
    if [[ $sync_mode == incremental && ${OSCAR_USB_FULL_RECONCILE:-0} != 1 ]] &&
       [[ $last_full_epoch =~ ^[0-9]+$ && $last_inc_epoch =~ ^[0-9]+$ && $full_scan_interval =~ ^[0-9]+$ ]] &&
       ((last_full_epoch > 0 && last_inc_epoch > 0 && full_scan_interval > 0)) &&
       ((scan_start_epoch >= last_full_epoch && scan_start_epoch - last_full_epoch < full_scan_interval)); then
        use_fast_archive_inc=true
        local since_epoch=$((last_inc_epoch > 120 ? last_inc_epoch - 120 : 0))
        touch -d "@$since_epoch" "$scratch/since.marker"
        if [[ -s $catalog_file && -n $prev_live_gz && -n $prev_pack_index ]] &&
           [[ -z $catalog_snap_id || $catalog_snap_id == "$prev_snap_id" ]]; then
            use_fast_incremental=true
        fi
    fi

    # Map UTC date -> archive pack filename currently referenced by LATEST so
    # unchanged dates reuse their active pack (legacy or generation-suffixed)
    # and changed dates write a brand-new generation pack without mutating any
    # pack still referenced by LATEST.
    local -A prev_archive_pack_by_date=()
    if [[ -n $prev_pack_index && -f $prev_pack_index ]]; then
        local _p_line _p_rel _p_name _p_date
        while IFS= read -r _p_line || [[ -n $_p_line ]]; do
            [[ -n $_p_line ]] || continue
            _p_rel=${_p_line#*  }
            if [[ $_p_rel =~ ^packs/archive/(archive-([0-9]{4}-[0-9]{2}-[0-9]{2})(-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8})?\.tar)$ ]]; then
                _p_name=${BASH_REMATCH[1]}
                _p_date=${BASH_REMATCH[2]}
                prev_archive_pack_by_date[$_p_date]=$_p_name
            fi
        done <"$prev_pack_index"
    fi

    # 1. Incremental Parquet Archive Sync (Copy-on-Write):
    #    UTC dates strictly older than yesterday are packed into
    #    packs/archive/archive-YYYY-MM-DD.tar (or archive-YYYY-MM-DD-<snapId>.tar
    #    when rebuilt) and invalidated automatically via a fast directory-tree
    #    signature (.tree) whenever Day-1 compaction, Monthly consolidation,
    #    defragmentation, or archive purge updates a date. Existing packs
    #    referenced by LATEST are NEVER overwritten or deleted before commit;
    #    superseded and purged packs are pruned strictly post-commit.
    : >"$work/pack-index.txt"
    if [[ -n $pg_pack_rel ]]; then
        printf '%s  %s\n' "$pg_pack_sha" "$pg_pack_rel" >>"$work/pack-index.txt"
    fi
    local -a recent_archive_items=()
    local obs_root="$ARCHIVE_MOUNT/datasets/observations"
    if [[ -d $obs_root ]]; then
        local obs_root_unchanged=false
        if [[ $use_fast_archive_inc == true && "$scratch/since.marker" -nt "$obs_root" ]]; then
            obs_root_unchanged=true
        fi
        local date_dir base date_str cur_pack_name cur_pack_path pack_name pack_path sha tree_sig dir_dirty sub_entry cached_sha
        for date_dir in "$obs_root"/date=*; do
            [[ -d $date_dir ]] || continue
            base=${date_dir##*/}
            date_str=${base#date=}
            if [[ $date_str =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && $date_str < "$yesterday_utc" ]]; then
                cur_pack_name=${prev_archive_pack_by_date[$date_str]:-}
                if [[ -z $cur_pack_name && -z $prev_pack_index && -f "$archive_packs/archive-${date_str}.tar" ]]; then
                    cur_pack_name="archive-${date_str}.tar"
                fi
                cur_pack_path=''
                [[ -n $cur_pack_name ]] && cur_pack_path="$archive_packs/$cur_pack_name"
                if [[ $use_fast_archive_inc == true && -n $cur_pack_path && -f $cur_pack_path && -s "$cur_pack_path.sha256" && -s "$cur_pack_path.tree" ]]; then
                    dir_dirty=false
                    # O(1) short-circuit for settled historical archive dates (> 7 days old)
                    # whose parent and date directory mtimes predate since.marker, avoiding
                    # 14,000+ profile=* stat walks on every 30-min continual backup tick.
                    if [[ $date_str < "$cutoff_7d_utc" && $obs_root_unchanged == true && "$scratch/since.marker" -nt "$date_dir" ]]; then
                        dir_dirty=false
                    elif [[ ! "$scratch/since.marker" -nt "$date_dir" ]]; then
                        dir_dirty=true
                    else
                        for sub_entry in "$date_dir"/*; do
                            [[ -e $sub_entry ]] || continue
                            if [[ ! "$scratch/since.marker" -nt "$sub_entry" ]]; then
                                dir_dirty=true
                                break
                            fi
                        done
                    fi
                    if [[ $dir_dirty == false ]]; then
                        cached_sha=''
                        IFS=' ' read -r cached_sha _ <"$cur_pack_path.sha256" || true
                        if [[ $cached_sha =~ ^[0-9a-f]{64}$ ]]; then
                            printf '%s  packs/archive/%s\n' "$cached_sha" "$cur_pack_name" >>"$work/pack-index.txt"
                            continue
                        fi
                    fi
                fi
                if [[ -z $(find "$date_dir" -name '*.partial*' -print -quit 2>/dev/null) ]]; then
                    tree_sig=$(find "$date_dir" -ignore_readdir_race -type f -printf '%P\t%s\n' 2>/dev/null | LC_ALL=C sort | sha256sum | awk '{print $1}')
                    if [[ -n $cur_pack_path && -f $cur_pack_path && -f "$cur_pack_path.sha256" && -f "$cur_pack_path.tree" && $(cat "$cur_pack_path.tree" 2>/dev/null || true) == "$tree_sig" ]]; then
                        pack_name=$cur_pack_name
                        IFS=' ' read -r sha _ <"$cur_pack_path.sha256" || sha=$(sha256_file "$cur_pack_path")
                    else
                        if [[ -z $cur_pack_name && ! -e "$archive_packs/archive-${date_str}.tar" ]]; then
                            pack_name="archive-${date_str}.tar"
                        else
                            pack_name="archive-${date_str}-${snapshot_id}.tar"
                        fi
                        pack_path="$archive_packs/$pack_name"
                        tar -C "$ARCHIVE_MOUNT" --ignore-failed-read --warning=no-file-changed --warning=no-file-removed \
                            -cf "$pack_path.tmp" "datasets/observations/$base" || {
                            local arc_rc=$?
                            ((arc_rc <= 1)) || fail "Failed creating archive pack $pack_name (tar exit $arc_rc)."
                        }
                        mv -f -- "$pack_path.tmp" "$pack_path"
                        sha=$(sha256_file "$pack_path")
                        printf '%s  %s\n' "$sha" "$pack_name" >"$pack_path.sha256"
                        printf '%s\n' "$tree_sig" >"$pack_path.tree"
                        printf 'packs/archive/%s\n' "$pack_name" >>"$staged_created_packs"
                    fi
                    printf '%s  packs/archive/%s\n' "$sha" "$pack_name" >>"$work/pack-index.txt"
                else
                    recent_archive_items+=("datasets/observations/$base")
                fi
            else
                recent_archive_items+=("datasets/observations/$base")
            fi
        done
    fi
    # Include any non-observations top-level entries inside /archive (excluding .oscar-storage-root and datasets/observations)
    local top_entry top_base
    for top_entry in "$ARCHIVE_MOUNT"/* "$ARCHIVE_MOUNT"/.[!.]*; do
        [[ -e $top_entry ]] || continue
        top_base=${top_entry##*/}
        [[ $top_base == ".oscar-storage-root" || $top_base == "datasets" ]] && continue
        recent_archive_items+=("$top_base")
    done
    if [[ -d "$ARCHIVE_MOUNT/datasets" ]]; then
        for top_entry in "$ARCHIVE_MOUNT/datasets"/*; do
            [[ -e $top_entry ]] || continue
            top_base=${top_entry##*/}
            [[ $top_base == "observations" ]] && continue
            recent_archive_items+=("datasets/$top_base")
        done
    fi
    if ((${#recent_archive_items[@]} > 0)); then
        tar -C "$ARCHIVE_MOUNT" -cf "$work/archive-recent.tar" "${recent_archive_items[@]}"
    else
        tar -cf "$work/archive-recent.tar" --files-from /dev/null
    fi

    # 2. Incremental State Immutable Media / DailyFiles / Crops / Reports / Offline Maps Sync:
    #    Scheduled continual ticks run an O(delta) fast scan using -newer/-cnewer
    #    against the previous scan watermark (backdated 120s for safety), avoiding
    #    multi-million-file catalog sorts and full recompression on 15-min ticks.
    #    Authoritative full sweeps run once every 24h (or on manual sync/eject/quiesce)
    #    to prune deleted files and copy-on-write coalesce prior-day packs. All
    #    catalog/watermark mutations and unreferenced pack GC occur strictly
    #    post-commit inside cmd_commit_latest after verification succeeds.
    local -a imm_roots=(
        "files/dailyfiles"
        "files/.dailyfile-journal/segments"
        "files/videos/retained-media/v2/events"
        "files/videos/retained-media/v1/events"
        "files/ocr/crops"
        "files/adjudication"
        "files/reports"
        "extensions/maps-storage"
    )

    local imm_file_count=0 state_scan_kind=full rel_root created_state_pack=''
    if [[ $use_fast_incremental == true ]]; then
        state_scan_kind=incremental
        : >"$scratch/recent.tsv"
        for rel_root in "${imm_roots[@]}"; do
            if [[ -d "$STATE_MOUNT/$rel_root" ]]; then
                # Closed-month YYYY/MM/ mtime short-circuiting: skip historical
                # months strictly older than prior_ym whose directory mtime predates
                # since.marker, eliminating multi-million-stat crawls on sharded portals.
                local -a prune_paths=() find_prune=()
                local yr_dir mm_dir yr mm ym p first_p
                shopt -s nullglob
                for yr_dir in "$STATE_MOUNT/$rel_root"/[0-9][0-9][0-9][0-9]; do
                    [[ -d $yr_dir && ! -L $yr_dir ]] || continue
                    yr=${yr_dir##*/}
                    for mm_dir in "$yr_dir"/[0-9][0-9]; do
                        [[ -d $mm_dir && ! -L $mm_dir ]] || continue
                        mm=${mm_dir##*/}
                        [[ $mm =~ ^(0[1-9]|1[0-2])$ ]] || continue
                        ym="${yr}/${mm}"
                        if [[ $ym < "$prior_ym" && "$scratch/since.marker" -nt "$mm_dir" ]]; then
                            prune_paths+=("${rel_root}/${yr}/${mm}")
                        fi
                    done
                done
                shopt -u nullglob
                if ((${#prune_paths[@]} > 0)); then
                    find_prune+=(\()
                    first_p=true
                    for p in "${prune_paths[@]}"; do
                        $first_p || find_prune+=(-o)
                        first_p=false
                        find_prune+=(-path "$p")
                    done
                    find_prune+=(\) -prune -o)
                fi
                (cd "$STATE_MOUNT" && find "$rel_root" -ignore_readdir_race "${find_prune[@]}" -type f \
                    -newer "$scratch/since.marker" \
                    -printf '%p\t%s\t%Ts\n' 2>/dev/null) >>"$scratch/recent.tsv" || true
            fi
        done

        if [[ ! -s "$scratch/recent.tsv" ]]; then
            # Quiet tick: zero new/changed immutable files -> O(1) reuse!
            cp -f -- "$prev_live_gz" "$work/live-immutable-paths.txt.gz"
            imm_file_count=$(wc -l <"$catalog_file" | tr -d '[:space:]')
        else
            # Read-only scan of catalog.tsv against the small recent delta set:
            # avoids rewriting a multi-hundred-MiB catalog on pure-append ticks
            # and stages updates for atomic commit after verify passes.
            LC_ALL=C awk -F'\t' -v OFS='\t' \
                -v delta_out="$scratch/delta.paths" \
                -v new_only_out="$scratch/new_only.paths" \
                -v new_only_tsv="$scratch/new_only.tsv" \
                -v mod_only_out="$scratch/mod_only.paths" '
                FILENAME == ARGV[1] {
                    rec_size[$1] = $2
                    rec_mtime[$1] = $3
                    rec_present[$1] = 1
                    next
                }
                ($1 in rec_present) {
                    p = $1
                    if (rec_size[p] != $2 || rec_mtime[p] != $3) {
                        print p > delta_out
                        print p > mod_only_out
                    }
                    delete rec_present[p]
                }
                END {
                    for (p in rec_present) {
                        print p > delta_out
                        print p > new_only_out
                        print p, rec_size[p], rec_mtime[p] > new_only_tsv
                    }
                }
            ' "$scratch/recent.tsv" "$catalog_file"

            [[ -f "$scratch/delta.paths" ]] || : >"$scratch/delta.paths"
            [[ -f "$scratch/new_only.paths" ]] || : >"$scratch/new_only.paths"
            [[ -f "$scratch/new_only.tsv" ]] || : >"$scratch/new_only.tsv"
            [[ -f "$scratch/mod_only.paths" ]] || : >"$scratch/mod_only.paths"

            if [[ -s "$scratch/delta.paths" ]]; then
                local next_seq=1 existing_last
                existing_last=$(find "$state_packs" -maxdepth 1 -type f -name "pack-${today_utc}-*.tar" -printf '%f\n' 2>/dev/null | LC_ALL=C sort | tail -n 1 || true)
                if [[ -n $existing_last && $existing_last =~ ^pack-[0-9-]+-([0-9]{6})\.tar$ ]]; then
                    next_seq=$((10#${BASH_REMATCH[1]} + 1))
                fi
                local new_pack
                new_pack=$(printf 'pack-%s-%06d.tar' "$today_utc" "$next_seq")
                (cd "$STATE_MOUNT" && tar --ignore-failed-read --warning=no-file-changed --warning=no-file-removed \
                    -cf "$state_packs/$new_pack.tmp" --files-from "$scratch/delta.paths") || {
                    local rc=$?
                    ((rc <= 1)) || fail "Failed creating incremental state pack $new_pack (tar exit $rc)."
                }
                mv -f -- "$state_packs/$new_pack.tmp" "$state_packs/$new_pack"
                printf '%s  %s\n' "$(sha256_file "$state_packs/$new_pack")" "$new_pack" >"$state_packs/$new_pack.sha256"
                printf 'packs/state/%s\n' "$new_pack" >>"$staged_created_packs"
                created_state_pack=$new_pack
                if [[ ! -s "$scratch/mod_only.paths" ]]; then
                    # Pure-append fast path: stage only delta rows for post-commit append
                    LC_ALL=C awk -F'\t' -v OFS='\t' -v pk="$new_pack" '{ print $1, $2, $3, pk }' \
                        "$scratch/new_only.tsv" >"$staged_catalog_append"
                    local base_cnt add_cnt
                    base_cnt=$(wc -l <"$catalog_file" | tr -d '[:space:]')
                    add_cnt=$(wc -l <"$staged_catalog_append" | tr -d '[:space:]')
                    imm_file_count=$((base_cnt + add_cnt))
                else
                    # Single-pass staged update (never mutating live catalog.tsv before commit)
                    LC_ALL=C awk -F'\t' -v OFS='\t' -v pk="$new_pack" '
                        FILENAME == ARGV[1] {
                            rec_size[$1] = $2
                            rec_mtime[$1] = $3
                            rec_present[$1] = 1
                            next
                        }
                        {
                            p = $1
                            if (p in rec_present) {
                                if (rec_size[p] == $2 && rec_mtime[p] == $3) {
                                    print p, $2, $3, $4
                                } else {
                                    print p, rec_size[p], rec_mtime[p], pk
                                }
                                delete rec_present[p]
                            } else {
                                print p, $2, $3, $4
                            }
                        }
                        END {
                            for (p in rec_present) {
                                print p, rec_size[p], rec_mtime[p], pk
                            }
                        }
                    ' "$scratch/recent.tsv" "$catalog_file" >"$staged_catalog_replace"
                    imm_file_count=$(wc -l <"$staged_catalog_replace" | tr -d '[:space:]')
                fi
            else
                imm_file_count=$(wc -l <"$catalog_file" | tr -d '[:space:]')
            fi
            if [[ -s "$scratch/new_only.paths" ]]; then
                # RFC 1952 multi-member gzip append: zero decompression of historical paths!
                {
                    cat "$prev_live_gz"
                    gzip -1 <"$scratch/new_only.paths"
                } >"$work/live-immutable-paths.txt.gz"
            else
                cp -f -- "$prev_live_gz" "$work/live-immutable-paths.txt.gz"
            fi
            rm -f -- "$scratch/delta.paths" "$scratch/new_only.paths" "$scratch/new_only.tsv" "$scratch/mod_only.paths"
        fi
        rm -f -- "$scratch/recent.tsv" "$scratch/since.marker"
        printf '%s\n' "$scan_start_epoch" >"$staged_inc_epoch"
    else
        : >"$scratch/live.tsv"
        for rel_root in "${imm_roots[@]}"; do
            if [[ -d "$STATE_MOUNT/$rel_root" ]]; then
                (cd "$STATE_MOUNT" && find "$rel_root" -ignore_readdir_race -type f -printf '%p\t%s\t%Ts\n' 2>/dev/null) >>"$scratch/live.tsv" || true
            fi
        done
        imm_file_count=$(wc -l <"$scratch/live.tsv" | tr -d '[:space:]')
        cut -f1 "$scratch/live.tsv" | gzip -1 >"$work/live-immutable-paths.txt.gz"

        if [[ -f $catalog_file ]]; then
            cp -f -- "$catalog_file" "$scratch/catalog.work.tsv"
        else
            : >"$scratch/catalog.work.tsv"
        fi
        reconcile_coalesced_catalog_packs "$state_packs" "$scratch/catalog.work.tsv" "$scratch"

        # Determine new or modified files (size or mtime_sec changed) while pruning deleted catalog rows.
        # Use bounded-RAM external sort (-S 32M, spilling to TMPDIR=$scratch) + single-pass O(1)-RAM
        # two-pointer streaming merge so multi-million-row daily sweeps stay < 50 MB RAM.
        LC_ALL=C sort -t $'\t' -k1,1 -S 32M "$scratch/catalog.work.tsv" -o "$scratch/catalog.sorted.tsv"
        LC_ALL=C sort -t $'\t' -k1,1 -u -S 32M "$scratch/live.tsv" -o "$scratch/live.sorted.tsv"
        LC_ALL=C awk -F'\t' -v OFS='\t' \
            -v cat_file="$scratch/catalog.sorted.tsv" \
            -v delta_out="$scratch/delta.paths" \
            -v kept_out="$scratch/kept.tsv" '
            function next_cat(    line, parts) {
                if (cat_eof) return
                if ((getline line < cat_file) > 0) {
                    split(line, parts, "\t")
                    c_p = parts[1]; c_sz = parts[2]; c_mt = parts[3]; c_pk = parts[4]
                } else {
                    cat_eof = 1
                    c_p = ""; c_sz = ""; c_mt = ""; c_pk = ""
                }
            }
            BEGIN {
                cat_eof = 0
                next_cat()
            }
            {
                p = $1; sz = $2; mt = $3
                while (!cat_eof && c_p < p) {
                    next_cat()
                }
                matched = 0
                while (!cat_eof && c_p == p) {
                    if (!matched && c_sz == sz && c_mt == mt) {
                        print p, sz, mt, c_pk > kept_out
                        matched = 1
                    }
                    next_cat()
                }
                if (!matched) {
                    print p > delta_out
                    print p, sz, mt, "__NEW_PACK__" > kept_out
                }
            }
            END {
                close(cat_file)
                close(delta_out)
                close(kept_out)
            }
        ' "$scratch/live.sorted.tsv"
        rm -f -- "$scratch/catalog.work.tsv" "$scratch/catalog.sorted.tsv" "$scratch/live.sorted.tsv" "$scratch/since.marker"

        [[ -f "$scratch/delta.paths" ]] || : >"$scratch/delta.paths"
        [[ -f "$scratch/kept.tsv" ]] || : >"$scratch/kept.tsv"

        if [[ -s "$scratch/delta.paths" ]]; then
            local next_seq=1 existing_last
            existing_last=$(find "$state_packs" -maxdepth 1 -type f -name "pack-${today_utc}-*.tar" -printf '%f\n' 2>/dev/null | LC_ALL=C sort | tail -n 1 || true)
            if [[ -n $existing_last && $existing_last =~ ^pack-[0-9-]+-([0-9]{6})\.tar$ ]]; then
                next_seq=$((10#${BASH_REMATCH[1]} + 1))
            fi
            local new_pack
            new_pack=$(printf 'pack-%s-%06d.tar' "$today_utc" "$next_seq")
            # Ignore transient vanish if VideoRetention prunes an old frame mid-scan
            (cd "$STATE_MOUNT" && tar --ignore-failed-read --warning=no-file-changed --warning=no-file-removed \
                -cf "$state_packs/$new_pack.tmp" --files-from "$scratch/delta.paths") || {
                local rc=$?
                ((rc <= 1)) || fail "Failed creating incremental state pack $new_pack (tar exit $rc)."
            }
            mv -f -- "$state_packs/$new_pack.tmp" "$state_packs/$new_pack"
            printf '%s  %s\n' "$(sha256_file "$state_packs/$new_pack")" "$new_pack" >"$state_packs/$new_pack.sha256"
            printf 'packs/state/%s\n' "$new_pack" >>"$staged_created_packs"
            sed "s/__NEW_PACK__/$new_pack/g" "$scratch/kept.tsv" >"$staged_catalog_replace"
        else
            cp -f -- "$scratch/kept.tsv" "$staged_catalog_replace"
        fi
        rm -f -- "$scratch/live.tsv" "$scratch/kept.tsv" "$scratch/delta.paths"

        coalesce_state_packs_if_needed "$state_packs" "$staged_catalog_replace" "$today_utc" "$scratch" "$staged_created_packs"
        printf '%s\n' "$scan_start_epoch" >"$staged_full_epoch"
        printf '%s\n' "$scan_start_epoch" >"$staged_inc_epoch"
    fi

    # Record only state packs actively referenced by the candidate snapshot.
    # Unreferenced state packs are NEVER deleted pre-commit; they are pruned
    # strictly post-commit in cmd_commit_latest after LATEST is verified and updated.
    if [[ $use_fast_incremental == true && -n $prev_pack_index ]]; then
        awk '$2 ~ /^packs\/state\/pack-.*\.tar$/ { sub(/^packs\/state\//, "", $2); print $2 }' \
            "$prev_pack_index" >"$scratch/referenced_state_packs.raw"
        [[ -n $created_state_pack ]] && printf '%s\n' "$created_state_pack" >>"$scratch/referenced_state_packs.raw"
        LC_ALL=C sort -u "$scratch/referenced_state_packs.raw" >"$scratch/referenced_state_packs"
        rm -f -- "$scratch/referenced_state_packs.raw"
    elif [[ -f $staged_catalog_replace ]]; then
        cut -f4 "$staged_catalog_replace" | LC_ALL=C sort -u >"$scratch/referenced_state_packs"
    elif [[ -f $catalog_file ]]; then
        cut -f4 "$catalog_file" | LC_ALL=C sort -u >"$scratch/referenced_state_packs"
    else
        : >"$scratch/referenced_state_packs"
    fi
    find "$state_packs" -maxdepth 1 -type f -name 'pack-*.tar' -printf '%f\n' 2>/dev/null |
        LC_ALL=C sort -u >"$scratch/existing_state_packs"
    local sp sp_base sp_sha
    while IFS= read -r sp_base; do
        [[ -n $sp_base ]] || continue
        sp="$state_packs/$sp_base"
        if [[ ! -f "$sp.sha256" ]]; then
            printf '%s  %s\n' "$(sha256_file "$sp")" "$sp_base" >"$sp.sha256"
        fi
        sp_sha=''
        IFS=' ' read -r sp_sha _ <"$sp.sha256" || sp_sha=$(sha256_file "$sp")
        printf '%s  packs/state/%s\n' "$sp_sha" "$sp_base" >>"$work/pack-index.txt"
    done < <(LC_ALL=C comm -12 "$scratch/existing_state_packs" "$scratch/referenced_state_packs")
    rm -f -- "$scratch/referenced_state_packs" "$scratch/existing_state_packs"
    LC_ALL=C sort -k2,2 "$work/pack-index.txt" -o "$work/pack-index.txt"

    # 3. Mutable State Tar (everything in /state except image symlinks, scratch, archive, and the 5 immutable prefixes)
    (
        cd "$STATE_MOUNT"
        tar --ignore-failed-read --warning=no-file-changed --warning=no-file-removed \
            --exclude='./archive' --exclude='./backups' --exclude='./duckdb-tmp' \
            --exclude='./lib' --exclude='./web' --exclude='./rules' --exclude='./models' \
            --exclude='./documentation' --exclude='./trusted_certificates' --exclude='./config' \
            --exclude='./logback.xml' --exclude='./.cache' --exclude='./.javacpp' --exclude='./logs' \
            --exclude='./.moduledata/usb-backup-control' \
            --exclude='./files/videos/clips' --exclude='./files/videos/streams' \
            --exclude='./files/dailyfiles' \
            --exclude='./files/.dailyfile-journal/segments' \
            --exclude='./files/videos/retained-media/v2/events' \
            --exclude='./files/videos/retained-media/v1/events' \
            --exclude='./files/videos/retained-media/v1/catalog-queue' \
            --exclude='./files/videos/retained-media/v1/pressure-queue' \
            --exclude='./files/videos/retained-media/v1/deletion-index' \
            --exclude='./files/videos/retained-media/v1/retention-processed-index' \
            --exclude='./files/videos/retained-media/v2/catalog-queue' \
            --exclude='./files/videos/retained-media/v2/pressure-queue' \
            --exclude='./files/videos/retained-media/v2/deletion-index' \
            --exclude='./files/videos/retained-media/v2/retention-processed-index' \
            --exclude='./files/ocr/crops' \
            --exclude='./files/adjudication' \
            --exclude='./files/reports' \
            --exclude='./extensions/maps-storage' \
            -cf "$work/mutable-state.tar" .
    ) || {
        local mrc=$?
        ((mrc <= 1)) || fail "Failed capturing mutable OSCAR state (tar exit $mrc)."
    }

    # 4. Encrypted Deployment Credentials (.env, secrets/, tls/, optional remote-access/)
    mkdir -p "$scratch/secret-stage/secrets" "$scratch/secret-stage/tls"
    cp -f "$DEPLOYMENT_MOUNT/.env" "$scratch/secret-stage/.env"
    cp -f "$BACKUP_KEY_PATH" "$scratch/secret-stage/secrets/backup-key.txt"
    for sec in oscar-admin-password.txt oscar-db-password.txt postgres-bootstrap-password.txt; do
        [[ -f "$DEPLOYMENT_MOUNT/secrets/$sec" ]] || fail "Missing required secret: $sec"
        cp -f "$DEPLOYMENT_MOUNT/secrets/$sec" "$scratch/secret-stage/secrets/$sec"
    done
    cp -f "$DEPLOYMENT_MOUNT/tls/server.crt" "$DEPLOYMENT_MOUNT/tls/server.key" "$scratch/secret-stage/tls/"
    [[ -f "$DEPLOYMENT_MOUNT/tls/local-ca.crt" && ! -L "$DEPLOYMENT_MOUNT/tls/local-ca.crt" ]] && cp -f "$DEPLOYMENT_MOUNT/tls/local-ca.crt" "$scratch/secret-stage/tls/local-ca.crt" || true
    [[ -f "$DEPLOYMENT_MOUNT/tls/local-ca.key" && ! -L "$DEPLOYMENT_MOUNT/tls/local-ca.key" ]] && cp -f "$DEPLOYMENT_MOUNT/tls/local-ca.key" "$scratch/secret-stage/tls/local-ca.key" || true
    if [[ -d "$REMOTE_ACCESS_MOUNT" && -f "$REMOTE_ACCESS_MOUNT/tunnel.env" && ! -L "$REMOTE_ACCESS_MOUNT/tunnel.env" ]]; then
        mkdir -p "$scratch/secret-stage/remote-access"
        cp -f "$REMOTE_ACCESS_MOUNT/tunnel.env" "$scratch/secret-stage/remote-access/tunnel.env"
        if [[ -f "$REMOTE_ACCESS_MOUNT/tunnel-auth-key.txt" && ! -L "$REMOTE_ACCESS_MOUNT/tunnel-auth-key.txt" ]]; then
            cp -f "$REMOTE_ACCESS_MOUNT/tunnel-auth-key.txt" "$scratch/secret-stage/remote-access/tunnel-auth-key.txt"
        fi
        if [[ -f "$REMOTE_ACCESS_MOUNT/state/node/tailscaled.state" && ! -L "$REMOTE_ACCESS_MOUNT/state/node/tailscaled.state" ]]; then
            cp -f "$REMOTE_ACCESS_MOUNT/state/node/tailscaled.state" "$scratch/secret-stage/remote-access/tailscaled.state"
        elif [[ -f "$REMOTE_ACCESS_MOUNT/state/tailscaled.state" && ! -L "$REMOTE_ACCESS_MOUNT/state/tailscaled.state" ]]; then
            cp -f "$REMOTE_ACCESS_MOUNT/state/tailscaled.state" "$scratch/secret-stage/remote-access/tailscaled.state"
        fi
    fi
    tar -C "$scratch/secret-stage" -czf "$scratch/secrets.tar.gz" .
    openssl enc -aes-256-cbc -pbkdf2 -salt -pass "file:$BACKUP_KEY_PATH" \
        -in "$scratch/secrets.tar.gz" -out "$work/deployment-secrets.tar.gz.enc"
    rm -rf -- "$scratch/secret-stage" "$scratch/secrets.tar.gz"

    # 5. Release Config Archive & Epoch Metadata
    local -a rel_files=()
    local candidate
    for candidate in .dockerignore .env.example DEPLOYMENT.md QUICKSTART.md compose.yaml compose.tunnel.yaml \
        oscar.sh oscar.bat oscar-setup.sh oscar-setup.ps1 oscar-storage.sh oscar-storage.ps1 \
        oscar-usb-backup.sh oscar-usb-backup.ps1 oscar-usb-backup-engine.sh \
        configure-ubuntu-host.sh configure-windows-host.ps1 oscar-windows-runtime.ps1 oscar-migrate-wsl.ps1 oscar-maintenance-gui.ps1 validate-storage-archive.sh; do
        [[ -f "$DEPLOYMENT_MOUNT/$candidate" ]] && rel_files+=("$candidate")
    done
    tar -C "$DEPLOYMENT_MOUNT" -czf "$work/release-config.tar.gz" "${rel_files[@]}"

    local archive_pack_count state_pack_count
    archive_pack_count=$(grep -c '  packs/archive/' "$work/pack-index.txt" || true)
    state_pack_count=$(grep -c '  packs/state/' "$work/pack-index.txt" || true)

    cat >"$work/epoch.json" <<EOF
{
  "format": "oscar-usb-incremental-backup",
  "version": 1,
  "backupEpochId": "$epoch_id",
  "snapshotId": "$snapshot_id",
  "deploymentId": "$deployment_id",
  "oscarVersion": "$oscar_version",
  "backupMode": "$backup_mode",
  "createdAt": "$timestamp_iso",
  "postgresLsn": "$postgres_lsn",
  "postgresPack": "${pg_pack_rel}",
  "stateScanMode": "$state_scan_kind",
  "archivePackCount": $archive_pack_count,
  "statePackCount": $state_pack_count,
  "immutableStateFileCount": $imm_file_count
}
EOF

    # 6. Snapshot SHA256SUMS + HMAC-SHA256
    (
        cd "$work"
        find . -type f ! -name SHA256SUMS ! -name SHA256SUMS.hmac ! -name VERIFIED -print0 | LC_ALL=C sort -z |
            xargs -0 sha256sum >SHA256SUMS
    )
    hmac_file_base64 "$work/SHA256SUMS" "$BACKUP_KEY_PATH" >"$work/SHA256SUMS.hmac"
    printf '\n' >>"$work/SHA256SUMS.hmac"
    sync
}

cmd_commit_latest() {
    local snapshot_id=${1:?missing snapshot_id}
    local timestamp_iso=${2:?missing timestamp_iso}
    valid_snapshot_id "$snapshot_id" || fail "Invalid snapshot_id: $snapshot_id"
    local backup_root="$BACKUP_MOUNT/OSCAR-Backup"
    local snap_dir="$backup_root/snapshots/$snapshot_id"
    local state_packs="$backup_root/packs/state"
    local scratch="$ENGINE_SCRATCH/commit-gc"
    mkdir -p "$scratch"
    [[ -d $snap_dir && -f "$snap_dir/SHA256SUMS.hmac" && -f "$snap_dir/pack-index.txt" ]] || fail "Snapshot is incomplete: $snapshot_id"

    printf 'verified_at=%s\nsnapshot_id=%s\n' "$timestamp_iso" "$snapshot_id" >"$snap_dir/VERIFIED"

    local body_tmp="$backup_root/.LATEST.body.$$"
    local pointer_tmp="$backup_root/.LATEST.tmp.$$"
    printf 'format=oscar-usb-latest\nversion=1\nsnapshot_id=%s\n' "$snapshot_id" >"$body_tmp"
    local mac
    mac=$(hmac_file_base64 "$body_tmp" "$BACKUP_KEY_PATH")
    {
        cat "$body_tmp"
        printf 'hmac_sha256=%s\n' "$mac"
    } >"$pointer_tmp"
    rm -f -- "$body_tmp"
    sync
    mv -f -- "$pointer_tmp" "$backup_root/LATEST"
    sync

    # Confirm LATEST pointer readback matches expected snapshot and HMAC before committing catalog or running GC
    tr -d '\r' <"$backup_root/LATEST" >"$scratch/LATEST.clean"
    head -n 3 "$scratch/LATEST.clean" >"$scratch/LATEST.body"
    local read_snap read_mac check_mac
    read_snap=$(awk -F= '$1 == "snapshot_id" { print substr($0, index($0, "=") + 1); exit }' "$scratch/LATEST.clean")
    read_mac=$(awk -F= '$1 == "hmac_sha256" { print substr($0, index($0, "=") + 1); exit }' "$scratch/LATEST.clean")
    check_mac=$(hmac_file_base64 "$scratch/LATEST.body" "$BACKUP_KEY_PATH")
    [[ $read_snap == "$snapshot_id" && $read_mac == "$check_mac" ]] ||
        fail "Post-write LATEST pointer verification failed for $snapshot_id; aborting post-commit GC."

    # Commit staged state catalog and scan epoch watermarks ONLY after LATEST is durably committed
    local staged_prefix="$state_packs/.staged-${snapshot_id}"
    if [[ -f "${staged_prefix}-catalog.replace.tsv" ]]; then
        mv -f -- "${staged_prefix}-catalog.replace.tsv" "$state_packs/catalog.tsv"
    elif [[ -f "${staged_prefix}-catalog.append.tsv" ]]; then
        cat "${staged_prefix}-catalog.append.tsv" >>"$state_packs/catalog.tsv"
        rm -f -- "${staged_prefix}-catalog.append.tsv"
    fi
    if [[ -f "${staged_prefix}-inc-epoch" ]]; then
        mv -f -- "${staged_prefix}-inc-epoch" "$state_packs/.last-inc-scan-epoch"
    fi
    if [[ -f "${staged_prefix}-full-epoch" ]]; then
        mv -f -- "${staged_prefix}-full-epoch" "$state_packs/.last-full-scan-epoch"
    fi
    if [[ -d $state_packs ]]; then
        printf '%s\n' "$snapshot_id" >"$state_packs/.catalog-snapshot-id.tmp.$$"
        mv -f -- "$state_packs/.catalog-snapshot-id.tmp.$$" "$state_packs/.catalog-snapshot-id"
    fi
    sync

    # Post-commit GC: prune prior snapshots, stale .partial dirs, and unreferenced PG/archive/state packs
    # ONLY AFTER LATEST atomically points to the new verified snapshot and catalog is committed.
    local old_dir old_base
    for old_dir in "$backup_root/snapshots"/*; do
        [[ -d $old_dir ]] || continue
        old_base=${old_dir##*/}
        [[ $old_base == "$snapshot_id" ]] && continue
        rm -rf -- "$old_dir"
    done
    if [[ -d "$backup_root/packs/postgres" ]]; then
        local active_pg_pack
        active_pg_pack=$(awk '$2 ~ /^packs\/postgres\/pg-.*\.tar$/ { print $2; exit }' "$snap_dir/pack-index.txt" 2>/dev/null || true)
        local pg_p pg_p_rel
        for pg_p in "$backup_root/packs/postgres"/pg-*.tar; do
            [[ -f $pg_p ]] || continue
            pg_p_rel="packs/postgres/${pg_p##*/}"
            [[ $pg_p_rel == "$active_pg_pack" ]] && continue
            rm -f -- "$pg_p" "$pg_p.sha256"
        done
        rm -f -- "$backup_root/packs/postgres"/*.tmp 2>/dev/null || true
    fi
    if [[ -d "$backup_root/packs/archive" ]]; then
        awk '$2 ~ /^packs\/archive\/archive-.*\.tar$/ { sub(/^packs\/archive\//, "", $2); print $2 }' \
            "$snap_dir/pack-index.txt" | LC_ALL=C sort -u >"$scratch/referenced_archive_packs"
        find "$backup_root/packs/archive" -maxdepth 1 -type f -name 'archive-*.tar' -printf '%f\n' 2>/dev/null |
            LC_ALL=C sort -u >"$scratch/existing_archive_packs"
        local ap_base
        while IFS= read -r ap_base; do
            [[ -n $ap_base ]] || continue
            rm -f -- "$backup_root/packs/archive/$ap_base" \
                "$backup_root/packs/archive/$ap_base.sha256" \
                "$backup_root/packs/archive/$ap_base.tree"
        done < <(LC_ALL=C comm -23 "$scratch/existing_archive_packs" "$scratch/referenced_archive_packs")
        rm -f -- "$backup_root/packs/archive"/*.tmp 2>/dev/null || true
    fi
    if [[ -d "$state_packs" ]]; then
        awk '$2 ~ /^packs\/state\/pack-.*\.tar$/ { sub(/^packs\/state\//, "", $2); print $2 }' \
            "$snap_dir/pack-index.txt" | LC_ALL=C sort -u >"$scratch/referenced_state_packs"
        find "$state_packs" -maxdepth 1 -type f -name 'pack-*.tar' -printf '%f\n' 2>/dev/null |
            LC_ALL=C sort -u >"$scratch/existing_state_packs"
        local sp_base
        while IFS= read -r sp_base; do
            [[ -n $sp_base ]] || continue
            rm -f -- "$state_packs/$sp_base" "$state_packs/$sp_base.sha256"
        done < <(LC_ALL=C comm -23 "$scratch/existing_state_packs" "$scratch/referenced_state_packs")
        rm -f -- "$state_packs"/*.tmp "$state_packs"/*.coalesce.tmp "$state_packs"/.staged-* 2>/dev/null || true
    fi
    chmod -R a+rX "$backup_root" 2>/dev/null || true
    write_last_verify_record "$backup_root" "$timestamp_iso" true "$snapshot_id" \
        "Snapshot $snapshot_id verified and committed to LATEST."
    sync
}

cmd_verify_snapshot() {
    local deep=${1:-false}
    local staged_snap_id=${2:-}
    local backup_root="$BACKUP_MOUNT/OSCAR-Backup"

    local snap_id='' snap_dir expected_mac actual_mac
    local scratch="$ENGINE_SCRATCH/verify"
    mkdir -p "$scratch"

    verify_fail() {
        local msg=$*
        write_last_verify_record "$backup_root" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" false "${snap_id:-$staged_snap_id}" "$msg"
        fail "$msg"
    }

    if [[ -n $staged_snap_id ]]; then
        valid_snapshot_id "$staged_snap_id" || verify_fail "Invalid staged snapshot_id: $staged_snap_id"
        snap_id=$staged_snap_id
        if [[ -d "$backup_root/snapshots/$snap_id.partial" ]]; then
            snap_dir="$backup_root/snapshots/$snap_id.partial"
        else
            snap_dir="$backup_root/snapshots/$snap_id"
        fi
    else
        [[ -f "$backup_root/LATEST" && ! -L "$backup_root/LATEST" ]] || verify_fail "Missing $backup_root/LATEST pointer."
        tr -d '\r' <"$backup_root/LATEST" >"$scratch/LATEST.clean"
        head -n 3 "$scratch/LATEST.clean" >"$scratch/LATEST.body"
        snap_id=$(awk -F= '$1 == "snapshot_id" { print substr($0, index($0, "=") + 1); exit }' "$scratch/LATEST.clean")
        expected_mac=$(awk -F= '$1 == "hmac_sha256" { print substr($0, index($0, "=") + 1); exit }' "$scratch/LATEST.clean")
        valid_snapshot_id "$snap_id" || verify_fail "Invalid snapshot_id in LATEST: $snap_id"
        actual_mac=$(hmac_file_base64 "$scratch/LATEST.body" "$BACKUP_KEY_PATH")
        [[ $actual_mac == "$expected_mac" ]] || verify_fail 'LATEST pointer HMAC authentication failed (wrong backup-key.txt or tampered pointer).'
        snap_dir="$backup_root/snapshots/$snap_id"
    fi

    [[ -d $snap_dir && ! -L $snap_dir ]] || verify_fail "Snapshot directory missing: $snap_dir"
    [[ -f "$snap_dir/SHA256SUMS" && -f "$snap_dir/SHA256SUMS.hmac" ]] || verify_fail "Missing SHA256SUMS or SHA256SUMS.hmac in $snap_dir"
    local sums_mac_expected sums_mac_actual
    sums_mac_expected=$(tr -d '[:space:]' <"$snap_dir/SHA256SUMS.hmac")
    sums_mac_actual=$(hmac_file_base64 "$snap_dir/SHA256SUMS" "$BACKUP_KEY_PATH")
    [[ $sums_mac_actual == "$sums_mac_expected" ]] || verify_fail "Snapshot $snap_id SHA256SUMS.hmac authentication failed."

    (cd "$snap_dir" && sha256sum -c SHA256SUMS >/dev/null) || verify_fail "Snapshot $snap_id payload SHA-256 mismatch."

    # Verify every referenced pack exists (supports both legacy and generation-suffixed pack names)
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -n $line ]] || continue
        local expected_sha=${line%%  *}
        local rel_pack=${line#*  }
        [[ $expected_sha =~ ^[0-9a-f]{64}$ ]] || verify_fail "Malformed pack-index digest line: $line"
        [[ $rel_pack =~ ^packs/(archive|state|postgres)/[A-Za-z0-9._-]+\.tar$ && $rel_pack != *..* ]] ||
            verify_fail "Unsafe or unsupported pack path in pack-index.txt: $rel_pack"
        local full_pack="$backup_root/$rel_pack"
        [[ -f $full_pack && ! -L $full_pack ]] || verify_fail "Referenced pack is missing: $rel_pack"
        if [[ $deep == true || ! -f "$full_pack.sha256" ]]; then
            [[ $(sha256_file "$full_pack") == "$expected_sha" ]] || verify_fail "Deep SHA-256 mismatch in pack: $rel_pack"
        else
            local recorded_sha=''
            IFS=' ' read -r recorded_sha _ <"$full_pack.sha256" || true
            recorded_sha=${recorded_sha%$'\r'}
            [[ $recorded_sha == "$expected_sha" ]] || verify_fail "Pack sidecar SHA-256 mismatch: $rel_pack"
        fi
    done <"$snap_dir/pack-index.txt"

    # Ensure snapshot references either a legacy inline postgres.tar or a verified packs/postgres/pg-*.tar
    if [[ ! -f "$snap_dir/postgres.tar" ]]; then
        grep -Eq '^[0-9a-f]{64}  packs/postgres/pg-.*\.tar$' "$snap_dir/pack-index.txt" ||
            verify_fail "Snapshot $snap_id is missing both postgres.tar and a packs/postgres/pg-*.tar entry."
    fi

    # Verify secret bundle decrypts cleanly and contains .env + secrets + tls
    mkdir -p "$scratch/secrets-check"
    openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:$BACKUP_KEY_PATH" \
        -in "$snap_dir/deployment-secrets.tar.gz.enc" | tar -C "$scratch/secrets-check" -xzf - ||
        verify_fail "Decryption or extraction of deployment-secrets.tar.gz.enc failed for snapshot $snap_id."
    [[ -f "$scratch/secrets-check/.env" && -f "$scratch/secrets-check/tls/server.crt" && -f "$scratch/secrets-check/tls/server.key" ]] ||
        verify_fail 'Decrypted secret archive is missing .env or TLS key material.'

    write_last_verify_record "$backup_root" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" true "$snap_id" \
        "Snapshot $snap_id passed HMAC, SHA-256 manifest, pack, and encrypted-secret verification (deep=$deep)."
    printf '%s\n' "$snap_id"
}

cmd_decrypt_credentials() {
    local snap_id=${1:?missing snapshot_id}
    local snap_dir="$BACKUP_MOUNT/OSCAR-Backup/snapshots/$snap_id"
    openssl enc -d -aes-256-cbc -pbkdf2 -pass "file:$BACKUP_KEY_PATH" \
        -in "$snap_dir/deployment-secrets.tar.gz.enc" | tar -C "$RESTORE_CREDS_MOUNT" --no-same-owner -xzf -
    chmod -R u+rwX,go-rwx "$RESTORE_CREDS_MOUNT"
}

cmd_extract_restore() {
    local snap_id=${1:?missing snapshot_id}
    local backup_root="$BACKUP_MOUNT/OSCAR-Backup"
    local snap_dir="$backup_root/snapshots/$snap_id"
    local scratch="$ENGINE_SCRATCH/restore"
    mkdir -p "$scratch"

    # 1. Restore Parquet cold archive
    find "$ARCHIVE_MOUNT" -mindepth 1 -maxdepth 1 ! -name '.oscar-storage-root' -exec rm -rf -- {} +
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -n $line ]] || continue
        local rel_pack=${line#*  }
        case $rel_pack in
            packs/archive/*.tar)
                tar -C "$ARCHIVE_MOUNT" --no-same-owner -xf "$backup_root/$rel_pack"
                ;;
        esac
    done <"$snap_dir/pack-index.txt"
    if [[ -f "$snap_dir/archive-recent.tar" ]]; then
        tar -C "$ARCHIVE_MOUNT" --no-same-owner -xf "$snap_dir/archive-recent.tar"
    fi
    chown -R 10001:10001 "$ARCHIVE_MOUNT/datasets" 2>/dev/null || true

    # 2. Restore OSCAR state (mutable base state -> immutable packs in chronological order -> prune unlinked)
    find "$STATE_MOUNT" -mindepth 1 -maxdepth 1 ! -name 'archive' -exec rm -rf -- {} +
    tar -C "$STATE_MOUNT" --no-same-owner -xf "$snap_dir/mutable-state.tar"
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -n $line ]] || continue
        local rel_pack=${line#*  }
        case $rel_pack in
            packs/state/*.tar)
                tar -C "$STATE_MOUNT" --no-same-owner -xf "$backup_root/$rel_pack"
                ;;
        esac
    done < <(grep '  packs/state/' "$snap_dir/pack-index.txt" | LC_ALL=C sort -k2,2 || true)

    # Prune any immutable files that were unlinked (e.g. Day-30 secondary JPEGs or deleted maps) prior to snapshot
    gzip -dc "$snap_dir/live-immutable-paths.txt.gz" | LC_ALL=C sort -u >"$scratch/live.expected"
    : >"$scratch/live.extracted"
    local rel_root
    for rel_root in "files/dailyfiles" "files/.dailyfile-journal/segments" "files/videos/retained-media/v2/events" "files/videos/retained-media/v1/events" "files/ocr/crops" "files/adjudication" "files/reports" "extensions/maps-storage"; do
        if [[ -d "$STATE_MOUNT/$rel_root" ]]; then
            (cd "$STATE_MOUNT" && find "$rel_root" -type f -printf '%p\n' 2>/dev/null) >>"$scratch/live.extracted" || true
        fi
    done
    LC_ALL=C sort -u "$scratch/live.extracted" -o "$scratch/live.extracted"
    LC_ALL=C comm -23 "$scratch/live.extracted" "$scratch/live.expected" >"$scratch/to_prune"
    if [[ -s "$scratch/to_prune" ]]; then
        (cd "$STATE_MOUNT" && xargs -d '\n' rm -f -- <"$scratch/to_prune")
    fi

    for link_name in lib web rules models documentation trusted_certificates config logback.xml; do
        rm -rf -- "$STATE_MOUNT/$link_name"
        ln -s "/opt/oscar/$link_name" "$STATE_MOUNT/$link_name"
    done
    chown -R 10001:10001 "$STATE_MOUNT"
    [[ -f "$STATE_MOUNT/config.json" ]] && chmod 0600 "$STATE_MOUNT/config.json" || true
    sync
}

subcmd=${1:-}
shift || true
case $subcmd in
    write-helpers) write_carrier_helpers "${1:-$BACKUP_MOUNT}" ;;
    pack-sync) cmd_pack_sync "$@" ;;
    commit-latest) cmd_commit_latest "$@" ;;
    verify-snapshot) cmd_verify_snapshot "$@" ;;
    decrypt-credentials) cmd_decrypt_credentials "$@" ;;
    extract-restore) cmd_extract_restore "$@" ;;
    *) fail "Unknown engine subcommand: $subcmd" ;;
esac
