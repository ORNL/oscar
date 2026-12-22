#!/usr/bin/env bash
# OSCAR fail-soft Subiquity media staging helper (runs from CIDATA during late-commands).
# Copies OSCAR offline release archives, checksums, manuals, and seed files from OSCAR_MEDIA
# into /target/srv/oscar WITHOUT extracting the 1+ GiB archive inside Subiquity, and NEVER
# aborts the Ubuntu OS installation on removable-media errors.
set -uo pipefail

TARGET_USER="${1:-oscaradmin}"
CIDATA_DIR="${2:-/mnt/oscar-cidata}"
TARGET_ROOT="/target"
LOG_DIR="${TARGET_ROOT}/var/log"
LOG_FILE="${LOG_DIR}/oscar-media-stage.log"
ETC_OSCAR="${TARGET_ROOT}/etc/oscar"
ERR_FILE="${ETC_OSCAR}/media-stage-error.txt"
OK_FILE="${ETC_OSCAR}/media-stage-ok"
MEDIA_MNT="/mnt/oscar-media"
MOUNTED_BY_US=false

mkdir -p "$LOG_DIR" "$ETC_OSCAR" "${TARGET_ROOT}/srv/oscar" "${TARGET_ROOT}/usr/local/bin" "${TARGET_ROOT}/usr/local/libexec"

log() {
    printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE" >&2
}

record_soft_error() {
    local msg="$1"
    log "SOFT-ERROR: ${msg}"
    printf '%s\n' "$msg" >"$ERR_FILE"
    chmod 0644 "$ERR_FILE" 2>/dev/null || true
}

cleanup() {
    if $MOUNTED_BY_US; then
        umount "$MEDIA_MNT" 2>/dev/null || umount -l "$MEDIA_MNT" 2>/dev/null || true
    fi
}
trap cleanup EXIT

log "Starting OSCAR fail-soft media staging (target_user=${TARGET_USER}, cidata=${CIDATA_DIR})"

# Install standalone first-boot helpers from CIDATA into /target (zero inline YAML quoting)
if [ -f "${CIDATA_DIR}/oscar-unpack-bundle.py" ]; then
    if install -m 0755 "${CIDATA_DIR}/oscar-unpack-bundle.py" "${TARGET_ROOT}/usr/local/libexec/oscar-unpack-bundle.py"; then
        log "Installed /usr/local/libexec/oscar-unpack-bundle.py"
    else
        record_soft_error "Failed installing /usr/local/libexec/oscar-unpack-bundle.py"
    fi
fi
if [ -f "${CIDATA_DIR}/oscar-wizard" ]; then
    if install -m 0755 "${CIDATA_DIR}/oscar-wizard" "${TARGET_ROOT}/usr/local/bin/oscar-wizard"; then
        log "Installed /usr/local/bin/oscar-wizard"
    else
        record_soft_error "Failed installing /usr/local/bin/oscar-wizard"
    fi
fi
if [ -f "${CIDATA_DIR}/oscar-appliance-console.py" ]; then
    if install -m 0755 "${CIDATA_DIR}/oscar-appliance-console.py" "${TARGET_ROOT}/usr/local/bin/oscar-appliance-console.py"; then
        log "Installed /usr/local/bin/oscar-appliance-console.py"
    fi
fi
if [ -f "${CIDATA_DIR}/oscar-installer-lib.py" ]; then
    if install -m 0755 "${CIDATA_DIR}/oscar-installer-lib.py" "${TARGET_ROOT}/usr/local/libexec/oscar-installer-lib.py"; then
        log "Installed /usr/local/libexec/oscar-installer-lib.py"
    fi
fi
if [ -f "${CIDATA_DIR}/oscar-capture-install-failure.sh" ]; then
    if install -m 0755 "${CIDATA_DIR}/oscar-capture-install-failure.sh" "${TARGET_ROOT}/usr/local/libexec/oscar-capture-install-failure.sh"; then
        log "Installed /usr/local/libexec/oscar-capture-install-failure.sh"
    fi
fi
if [ -d "${CIDATA_DIR}/locales" ]; then
    mkdir -p "${ETC_OSCAR}/locales"
    if cp -f "${CIDATA_DIR}/locales/"*.json "${ETC_OSCAR}/locales/" 2>>"$LOG_FILE"; then
        chmod 0644 "${ETC_OSCAR}/locales/"*.json 2>/dev/null || true
        log "Installed 11-language locale catalogs into /etc/oscar/locales/"
    fi
fi
for _meta_f in site-language site-keyboard; do
    if [ -f "${CIDATA_DIR}/${_meta_f}" ]; then
        install -m 0644 "${CIDATA_DIR}/${_meta_f}" "${ETC_OSCAR}/${_meta_f}" 2>/dev/null || true
    fi
done

DEV=$(blkid -L OSCAR_MEDIA 2>/dev/null || true)
if [ -z "$DEV" ]; then
    log "No OSCAR_MEDIA partition detected (OS-only autoinstall USB); skipping offline bundle staging."
    printf 'status=os-only\ntimestamp=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$OK_FILE"
    exit 0
fi

log "Detected OSCAR_MEDIA device: ${DEV} (fstype=$(blkid -o value -s TYPE "$DEV" 2>/dev/null || echo unknown))"

EXISTING_MNT=$(findmnt -rn -o TARGET "$DEV" 2>/dev/null | head -n 1 || true)
if [ -n "$EXISTING_MNT" ]; then
    MEDIA_MNT="$EXISTING_MNT"
    log "OSCAR_MEDIA already mounted at ${MEDIA_MNT}"
else
    mkdir -p "$MEDIA_MNT"
    if mount -o ro "$DEV" "$MEDIA_MNT" >>"$LOG_FILE" 2>&1; then
        MOUNTED_BY_US=true
        log "Mounted ${DEV} read-only at ${MEDIA_MNT}"
    elif mount -t ntfs3 -o ro,force "$DEV" "$MEDIA_MNT" >>"$LOG_FILE" 2>&1; then
        MOUNTED_BY_US=true
        log "Mounted dirty NTFS ${DEV} read-only (ntfs3 force) at ${MEDIA_MNT}"
    elif command -v ntfs-3g >/dev/null 2>&1 && ntfs-3g -o ro "$DEV" "$MEDIA_MNT" >>"$LOG_FILE" 2>&1; then
        MOUNTED_BY_US=true
        log "Mounted NTFS ${DEV} read-only via ntfs-3g at ${MEDIA_MNT}"
    else
        record_soft_error "Could not mount OSCAR_MEDIA (${DEV}). Ubuntu will still finish installing; after reboot, re-insert the USB and run: sudo oscar-wizard"
        exit 0
    fi
fi

# Check free disk space on /target/srv/oscar before copying large offline bundles
needed_kb=0
shopt -s nullglob
for zf in "${MEDIA_MNT}"/oscar-*-ubuntu-x86_64-offline-full.zip; do
    if [ -f "$zf" ]; then
        f_kb=$(du -k "$zf" | awk '{print $1}')
        needed_kb=$((needed_kb + f_kb))
    fi
done
avail_kb=$(df -Pk "${TARGET_ROOT}/srv/oscar" | awk 'NR==2 {print $4}')
log "Space check on /target/srv/oscar: available=${avail_kb} KiB, bundle_payload=${needed_kb} KiB"
if (( needed_kb > 0 && avail_kb < needed_kb + 1048576 )); then
    record_soft_error "Insufficient free space on /target/srv/oscar (available ${avail_kb} KiB, need at least $((needed_kb + 1048576)) KiB). See /var/log/oscar-media-stage.log."
    exit 0
fi

copy_failed=false
copied_count=0
for f in \
    "${MEDIA_MNT}"/oscar-*-ubuntu-x86_64-offline-full.zip \
    "${MEDIA_MNT}"/*.sha256 \
    "${MEDIA_MNT}"/*SHA256SUMS* \
    "${MEDIA_MNT}"/*.sig \
    "${MEDIA_MNT}"/*.pdf \
    "${MEDIA_MNT}"/OSCAR-Handover-Guide*.html \
    "${MEDIA_MNT}"/README*.txt; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    case "$base" in
        *OneSheet*|*one-sheet*|*onesheet*) continue ;;
    esac
    log "Copying ${base} -> /target/srv/oscar/"
    if cp -f -- "$f" "${TARGET_ROOT}/srv/oscar/${base}" >>"$LOG_FILE" 2>&1; then
        copied_count=$((copied_count + 1))
    else
        copy_failed=true
        record_soft_error "Failed copying ${base} from OSCAR_MEDIA to /target/srv/oscar/ (see /var/log/oscar-media-stage.log)."
    fi
done

if [ -d "${MEDIA_MNT}/seed" ]; then
    mkdir -p "${TARGET_ROOT}/srv/oscar/seed"
    log "Copying seed/ -> /target/srv/oscar/seed/"
    if cp -a "${MEDIA_MNT}/seed/." "${TARGET_ROOT}/srv/oscar/seed/" >>"$LOG_FILE" 2>&1; then
        chmod 0700 "${TARGET_ROOT}/srv/oscar/seed" 2>/dev/null || true
        for sf_priv in \
            "${TARGET_ROOT}"/srv/oscar/seed/*key*.txt \
            "${TARGET_ROOT}"/srv/oscar/seed/*password*.txt \
            "${TARGET_ROOT}"/srv/oscar/seed/*.env; do
            [ -f "$sf_priv" ] && chmod 0600 "$sf_priv" 2>/dev/null || true
        done
    else
        copy_failed=true
        record_soft_error "Failed copying seed directory from OSCAR_MEDIA (see /var/log/oscar-media-stage.log)."
    fi
fi

for kf in "${MEDIA_MNT}"/*backup*key*.txt; do
    [ -f "$kf" ] || continue
    mkdir -p "${TARGET_ROOT}/srv/oscar/seed"
    chmod 0700 "${TARGET_ROOT}/srv/oscar/seed" 2>/dev/null || true
    if cp -f -- "$kf" "${TARGET_ROOT}/srv/oscar/seed/" >>"$LOG_FILE" 2>&1; then
        chmod 0600 "${TARGET_ROOT}/srv/oscar/seed/$(basename "$kf")" 2>/dev/null || true
    else
        copy_failed=true
        record_soft_error "Failed copying backup key $(basename "$kf") from OSCAR_MEDIA."
    fi
done
shopt -u nullglob

if command -v curtin >/dev/null 2>&1; then
    if curtin in-target --target="$TARGET_ROOT" -- id -u "$TARGET_USER" >/dev/null 2>&1; then
        curtin in-target --target="$TARGET_ROOT" -- chown -R "${TARGET_USER}:${TARGET_USER}" /srv/oscar >>"$LOG_FILE" 2>&1 \
            || log "WARN: chown -R ${TARGET_USER}:${TARGET_USER} /srv/oscar returned non-zero"
    else
        log "WARN: Target user '${TARGET_USER}' not found in /target; leaving /srv/oscar root-owned."
    fi
fi

if ! $copy_failed; then
    rm -f "$ERR_FILE"
    printf 'status=staged\ncopied_files=%d\ntimestamp=%s\n' "$copied_count" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$OK_FILE"
    log "Completed OSCAR fail-soft media staging (${copied_count} files copied; archive verification & extraction deferred to first boot)."
fi

exit 0
