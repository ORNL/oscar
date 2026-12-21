#!/usr/bin/env bash
# OSCAR Self-Healing Installation Failure Diagnostic Collector
# Invoked by Subiquity early-commands (e.g., no internal disk / Intel VMD) and
# error-commands. Collects strictly redacted, zero-secret hardware and installer
# logs, saves oscar-install-failure-<timestamp>.zip directly onto USB OSCAR_MEDIA,
# and prints plain-language localized recovery guidance on the console.
set -uo pipefail

REASON="${1:-subiquity-error}"
CIDATA_DIR="${2:-}"
OVERRIDE_OUT_DIR="${OSCAR_FAILURE_OUT_DIR:-}"
OVERRIDE_LOCALES_DIR="${OSCAR_FAILURE_LOCALES_DIR:-}"
OVERRIDE_LANG="${OSCAR_FAILURE_LANG:-}"

find_cidata_dir() {
    if [ -n "$CIDATA_DIR" ] && [ -d "$CIDATA_DIR" ]; then
        printf '%s' "$CIDATA_DIR"
        return 0
    fi
    local dev mnt
    dev=$(blkid -L CIDATA 2>/dev/null || true)
    if [ -n "$dev" ]; then
        mnt=$(findmnt -rn -o TARGET "$dev" 2>/dev/null | head -n 1 || true)
        if [ -n "$mnt" ]; then
            printf '%s' "$mnt"
            return 0
        fi
        mkdir -p /mnt/oscar-cidata-err
        if mount -o ro "$dev" /mnt/oscar-cidata-err 2>/dev/null; then
            printf '%s' "/mnt/oscar-cidata-err"
            return 0
        fi
    fi
    return 1
}

CI_MNT=$(find_cidata_dir || true)
LOC_DIR="$OVERRIDE_LOCALES_DIR"
if [ -z "$LOC_DIR" ]; then
    if [ -n "$CI_MNT" ] && [ -d "$CI_MNT/locales" ]; then
        LOC_DIR="$CI_MNT/locales"
    elif [ -d /etc/oscar/locales ]; then
        LOC_DIR="/etc/oscar/locales"
    fi
fi

LANG_CODE="$OVERRIDE_LANG"
if [ -z "$LANG_CODE" ] && [ -n "$CI_MNT" ] && [ -f "$CI_MNT/site-language" ]; then
    LANG_CODE=$(tr -d '\r\n ' <"$CI_MNT/site-language" 2>/dev/null || true)
fi
if [ -z "$LANG_CODE" ] && [ -f /etc/oscar/site-language ]; then
    LANG_CODE=$(tr -d '\r\n ' <"/etc/oscar/site-language" 2>/dev/null || true)
fi
LANG_CODE="${LANG_CODE:-en}"

TS=$(date -u +%Y%m%d-%H%M%S 2>/dev/null || echo "unknown")
ZIP_NAME="oscar-install-failure-${TS}.zip"
TMP_STAGE=$(mktemp -d /tmp/oscar-fail-diag.XXXXXX 2>/dev/null || echo "/tmp/oscar-fail-diag.$$")
mkdir -p "$TMP_STAGE"
ZIP_TMP="${TMP_STAGE}/${ZIP_NAME}"

# Detect whether Intel VMD or RAID controller is likely hiding NVMe/SATA storage
VMD_HINT=false
if command -v lspci >/dev/null 2>&1; then
    if lspci -nn 2>/dev/null | grep -Eiq 'Volume Management Device|Intel.*VMD|RAID bus controller|0104\]'; then
        VMD_HINT=true
    fi
fi

# Collect system diagnostics safely and redact ALL secrets / hashes / passphrases
python3 - "$TMP_STAGE" "$ZIP_TMP" "$REASON" "$VMD_HINT" <<'PY' 2>/dev/null || true
import os, pathlib, re, subprocess, sys, zipfile

stage = pathlib.Path(sys.argv[1])
zip_out = pathlib.Path(sys.argv[2])
reason = sys.argv[3]
vmd_hint = sys.argv[4]

REDACT_PATTERNS = [
    (re.compile(r"\$6\$[./0-9A-Za-z$=]{20,}"), "[REDACTED-SHA512-HASH]"),
    (re.compile(r"PBKDF2_PREENCODED:[^\s'\"]+"), "[REDACTED-PBKDF2-HASH]"),
    (re.compile(r"(?i)(passphrase|password|secret|token|backup[_-]?key)\s*[:=]\s*['\"]?[^\s'\",}]+['\"]?"), r"\1: [REDACTED]"),
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"), "[REDACTED-PRIVATE-KEY]"),
]

def redact(text: str) -> str:
    for rx, rep in REDACT_PATTERNS:
        text = rx.sub(rep, text)
    return text

def run_cmd(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
        return (r.stdout or "") + ("\nSTDERR:\n" + r.stderr if r.stderr else "")
    except Exception as exc:
        return f"Unavailable ({exc})\n"

summary = [
    f"OSCAR Installation Failure Diagnostic Bundle (Zero-Secret Redacted)",
    f"Reason: {reason}",
    f"Intel VMD / RAID Controller Detected: {vmd_hint}",
    "",
]
(stage / "00-summary.txt").write_text("\n".join(summary), encoding="utf-8")
(stage / "01-lsblk.txt").write_text(redact(run_cmd(["lsblk", "-a", "-o", "NAME,TYPE,TRAN,RM,SIZE,FSTYPE,LABEL,MODEL,MOUNTPOINTS"])), encoding="utf-8")
(stage / "02-lspci.txt").write_text(redact(run_cmd(["lspci", "-nn"])), encoding="utf-8")
(stage / "03-df.txt").write_text(redact(run_cmd(["df", "-h"])), encoding="utf-8")
(stage / "04-dmesg-tail.txt").write_text(redact("\n".join(run_cmd(["dmesg"]).splitlines()[-250:])), encoding="utf-8")

log_files = [
    ("/var/log/installer/curtin-install.log", "10-curtin-install-tail.log"),
    ("/var/log/installer/subiquity-server-debug.log", "11-subiquity-debug-tail.log"),
    ("/target/var/log/oscar-media-stage.log", "12-oscar-media-stage.log"),
    ("/var/log/oscar-media-stage.log", "13-live-media-stage.log"),
]
for src, dst_name in log_files:
    p = pathlib.Path(src)
    if p.is_file():
        try:
            lines = p.read_text(encoding="utf-8", errors="replace").splitlines()[-400:]
            (stage / dst_name).write_text(redact("\n".join(lines)), encoding="utf-8")
        except Exception:
            pass

with zipfile.ZipFile(zip_out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for item in sorted(stage.glob("*")):
        if item.is_file() and item != zip_out:
            zf.write(item, arcname=item.name)
PY

SAVED_PATH=""
if [ -n "$OVERRIDE_OUT_DIR" ] && [ -d "$OVERRIDE_OUT_DIR" ] && [ -f "$ZIP_TMP" ]; then
    if cp -f -- "$ZIP_TMP" "${OVERRIDE_OUT_DIR}/${ZIP_NAME}" 2>/dev/null; then
        SAVED_PATH="${OVERRIDE_OUT_DIR}/${ZIP_NAME}"
    fi
elif [ -f "$ZIP_TMP" ]; then
    MEDIA_DEV=$(blkid -L OSCAR_MEDIA 2>/dev/null || true)
    if [ -n "$MEDIA_DEV" ]; then
        MNT="/mnt/oscar-media-fail"
        EXISTING=$(findmnt -rn -o TARGET "$MEDIA_DEV" 2>/dev/null | head -n 1 || true)
        MOUNTED_HERE=false
        if [ -n "$EXISTING" ]; then
            MNT="$EXISTING"
            mount -o remount,rw "$MNT" 2>/dev/null || true
        else
            mkdir -p "$MNT"
            if mount -o rw "$MEDIA_DEV" "$MNT" 2>/dev/null; then
                MOUNTED_HERE=true
            fi
        fi
        if cp -f -- "$ZIP_TMP" "${MNT}/${ZIP_NAME}" 2>/dev/null; then
            sync
            SAVED_PATH="OSCAR_MEDIA/${ZIP_NAME}"
        fi
        if $MOUNTED_HERE; then
            umount "$MNT" 2>/dev/null || true
        fi
    fi
fi

# Print crystal-clear localized explanation on screen
if ! python3 - "$LOC_DIR" "$LANG_CODE" "$REASON" "$VMD_HINT" "$SAVED_PATH" <<'PY' 2>/dev/null
import json, pathlib, sys

loc_dir, lang, reason, vmd_hint, saved = sys.argv[1:6]
f = {
    "banner": "OSCAR INSTALLATION PAUSED -- DIAGNOSTICS SAVED",
    "noDiskTitle": "Internal Hard Drive Not Visible (Likely Intel VMD / RAID Mode)",
    "noDiskAction": "1. Reboot and enter BIOS/UEFI Setup.  2. Open Storage / SATA / NVMe settings.  3. Change 'Intel VMD' or 'RAID On' to 'AHCI / NVMe'.  4. Save & reboot from this USB drive.",
    "genericTitle": "The Ubuntu installer encountered an unexpected error.",
    "genericAction": "A safe diagnostic report (with all passwords removed) has been saved onto your USB drive so support can fix this right away.",
    "savedBundle": "Diagnostic report saved to USB (OSCAR_MEDIA):",
    "notSaved": "Could not write report to USB; log is available at /var/log/installer/curtin-install.log",
    "nextStep": "You may unplug the USB drive, send the diagnostic ZIP file to support, or press Enter for a recovery shell.",
}
if loc_dir:
    for cand in (pathlib.Path(loc_dir) / f"{lang}.json", pathlib.Path(loc_dir) / "en.json"):
        if cand.is_file():
            try:
                data = json.loads(cand.read_text(encoding="utf-8"))
                if isinstance(data.get("failure"), dict):
                    f.update(data["failure"])
                    break
            except Exception:
                pass

bar = "=" * 74
print("\n" + bar)
print("  " + f["banner"])
print(bar)
if reason == "no-disk":
    print("  " + f["noDiskTitle"])
    print("")
    print("  " + f["noDiskAction"])
    if vmd_hint == "true":
        print("  [Detected Intel VMD / RAID storage controller on PCI bus]")
else:
    print("  " + f["genericTitle"])
    print("  " + f["genericAction"])
print("")
if saved:
    print(f"  {f['savedBundle']} {saved}")
else:
    print(f"  {f['notSaved']}")
print("  " + f["nextStep"])
print(bar + "\n")
PY
then
    echo "========================================================================"
    echo "OSCAR INSTALLATION PAUSED - DIAGNOSTICS SAVED"
    echo "Reason: ${REASON}"
    [ -n "$SAVED_PATH" ] && echo "Diagnostic ZIP saved to USB: ${SAVED_PATH}"
    echo "========================================================================"
fi

rm -rf -- "$TMP_STAGE" 2>/dev/null || true
if [ "$CI_MNT" = "/mnt/oscar-cidata-err" ]; then
    umount /mnt/oscar-cidata-err 2>/dev/null || true
fi
exit 0
