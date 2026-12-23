#!/bin/bash
# Native macOS (Darwin, stock Bash 3.2) End-to-End Autoinstall USB Imager Test.
# Uses native static `oscar-ctl image` to build a 3-partition UEFI Secure Boot GPT
# disk image (UBUNTU_LIVE FAT32, CIDATA FAT32, OSCAR_MEDIA ExFAT), verifies partition
# labels + Technician One-Sheet PDF + 11-Language Interactive Handover HTML, and emits
# the built image path so a Linux KVM host can cross-boot it under Microsoft UEFI Secure Boot.
set -euo pipefail

OSCAR_CTL_BIN=""
ISO_PATH=""
OFFLINE_BUNDLE=""
SSH_KEY_FILE=""
OSCAR_ADMIN_PW_FILE=""
AUTO_INIT_OSCAR="false"
WORK_DIR="/tmp/oscar-macos-usb-test"
INSTALL_PROFILE="server"
TARGET_HOSTNAME="oscar-mac-usb"
IMAGE_SIZE_GIB="10"

usage() {
    cat <<'EOF'
Usage: /bin/bash tools/test-macos-autoinstall-usb-e2e.sh \
  --oscar-ctl /path/to/oscar-ctl-darwin-arm64 \
  --iso /path/to/ubuntu-26.04.x-live-server-amd64.iso \
  [--offline-bundle /path/to/oscar-X.Y.Z-ubuntu-x86_64-offline-full.zip] \
  [--ssh-key-file /path/to/id_ed25519.pub] \
  [--oscar-admin-password-file /path/to/pw.txt] \
  [--auto-init-oscar] \
  [--profile server|desktop] \
  [--hostname oscar-mac-usb] \
  [--image-size-gib 10] \
  [--work-dir /tmp/oscar-macos-usb-test]
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --oscar-ctl) OSCAR_CTL_BIN=${2:?}; shift 2 ;;
        --iso) ISO_PATH=${2:?}; shift 2 ;;
        --offline-bundle) OFFLINE_BUNDLE=${2:?}; shift 2 ;;
        --ssh-key-file) SSH_KEY_FILE=${2:?}; shift 2 ;;
        --oscar-admin-password-file) OSCAR_ADMIN_PW_FILE=${2:?}; shift 2 ;;
        --auto-init-oscar) AUTO_INIT_OSCAR="true"; shift ;;
        --profile) INSTALL_PROFILE=${2:?}; shift 2 ;;
        --hostname) TARGET_HOSTNAME=${2:?}; shift 2 ;;
        --image-size-gib) IMAGE_SIZE_GIB=${2:?}; shift 2 ;;
        --work-dir) WORK_DIR=${2:?}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[ "$(uname -s)" = "Darwin" ] || { echo "ERROR: test-macos-autoinstall-usb-e2e.sh must run on macOS (Darwin)." >&2; exit 1; }
[ -x "$OSCAR_CTL_BIN" ] || { echo "ERROR: Executable --oscar-ctl binary not found: $OSCAR_CTL_BIN" >&2; exit 1; }
[ -f "$ISO_PATH" ] || { echo "ERROR: Ubuntu ISO not found: $ISO_PATH" >&2; exit 1; }
[ "$INSTALL_PROFILE" = "server" ] || [ "$INSTALL_PROFILE" = "desktop" ] || { echo "ERROR: Invalid --profile: $INSTALL_PROFILE" >&2; exit 1; }

mkdir -p "$WORK_DIR"
PW_FILE="$WORK_DIR/admin-pw.txt"
printf 'OscarMacUsb!2026\n' >"$PW_FILE"
chmod 0600 "$PW_FILE"

IMG_PATH="$WORK_DIR/mac-autoinstall-${INSTALL_PROFILE}.img"
PDF_PATH="$WORK_DIR/mac-onesheet-${INSTALL_PROFILE}.pdf"
HTML_PATH="$WORK_DIR/mac-handover-${INSTALL_PROFILE}.html"
CREATOR_LOG="$WORK_DIR/creator.log"
rm -f "$IMG_PATH" "$PDF_PATH" "$HTML_PATH" "$CREATOR_LOG"

CREATOR_ARGS=(
    --profile "$INSTALL_PROFILE"
    --iso "$ISO_PATH"
    --output-image "$IMG_PATH"
    --image-size-gib "$IMAGE_SIZE_GIB"
    --hostname "$TARGET_HOSTNAME"
    --username oscaradmin
    --password-file "$PW_FILE"
    --target-lang es
    --one-sheet-pdf "$PDF_PATH"
    --handover-html "$HTML_PATH"
    --unattended
    --confirm ERASE-USB
)
if [ -n "$OFFLINE_BUNDLE" ]; then
    CREATOR_ARGS+=(--offline-bundle "$OFFLINE_BUNDLE")
fi
if [ -n "$SSH_KEY_FILE" ]; then
    CREATOR_ARGS+=(--ssh-key-file "$SSH_KEY_FILE")
fi
if [ -n "$OSCAR_ADMIN_PW_FILE" ]; then
    CREATOR_ARGS+=(--oscar-admin-password-file "$OSCAR_ADMIN_PW_FILE")
fi
if [ "$AUTO_INIT_OSCAR" = "true" ]; then
    CREATOR_ARGS+=(--auto-init-oscar)
fi

echo "==> [macOS-USB] Running native oscar-ctl image (profile=$INSTALL_PROFILE, image=$IMG_PATH)..."
sudo "$OSCAR_CTL_BIN" image "${CREATOR_ARGS[@]}" 2>&1 | tee "$CREATOR_LOG"

[ -s "$IMG_PATH" ] || { echo "ERROR: Built image missing or empty: $IMG_PATH" >&2; exit 1; }
[ -s "$PDF_PATH" ] || { echo "ERROR: Technician One-Sheet PDF missing or empty: $PDF_PATH" >&2; exit 1; }
[ -s "$HTML_PATH" ] || { echo "ERROR: 11-Language Interactive Handover HTML missing or empty: $HTML_PATH" >&2; exit 1; }
python3 - "$PDF_PATH" "$HTML_PATH" <<'PY'
import pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_bytes()
assert raw.startswith(b"%PDF-"), "Technician One-Sheet is not a valid PDF"
html_txt = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
assert '"es"' in html_txt and '"ar"' in html_txt and '"ur"' in html_txt, "Handover HTML missing 11-language bundle"
assert "OscarMacUsb!2026" in html_txt, "Local confidential Handover HTML missing recorded password"
PY

# Verify GPT partition labels inside the built raw image without leaving anything attached
ATTACH_DEV=""
cleanup_verify() {
    set +e
    if [ -n "$ATTACH_DEV" ]; then
        diskutil eject "$ATTACH_DEV" >/dev/null 2>&1 || hdiutil detach -force "$ATTACH_DEV" >/dev/null 2>&1 || true
    fi
}
trap cleanup_verify EXIT

if diskutil image attach -h >/dev/null 2>&1; then
    ATTACH_DEV=$(diskutil image attach --readOnly --nobrowse --noMount "$IMG_PATH" | awk 'NR==1{print $1}')
else
    ATTACH_DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -readonly -nobrowse -nomount "$IMG_PATH" | awk 'NR==1{print $1}')
fi
[ -n "$ATTACH_DEV" ] || { echo "ERROR: Failed to attach built image for GPT verification." >&2; exit 1; }

python3 - "$ATTACH_DEV" <<'PY'
import plistlib, subprocess, sys
dev = sys.argv[1]
raw = subprocess.check_output(["diskutil", "list", "-plist", dev])
pl = plistlib.loads(raw)
names = []
for d in pl.get("AllDisksAndPartitions") or []:
    for p in d.get("Partitions") or []:
        vn = p.get("VolumeName")
        if vn:
            names.append(vn)
print(f"==> [macOS-USB] Verified macOS GPT partition labels: {', '.join(names)}")
for req in ("UBUNTU_LIVE", "CIDATA", "OSCAR_MEDIA"):
    if req not in names:
        raise SystemExit(f"ERROR: Missing required GPT partition '{req}' (found: {names})")
PY

cleanup_verify
trap - EXIT
sudo chown "$(id -u):$(id -g)" "$IMG_PATH" "$PDF_PATH" "$HTML_PATH" 2>/dev/null || true
echo "MACOS_AUTOINSTALL_USB_E2E_PASS IMG=$IMG_PATH PDF=$PDF_PATH HTML=$HTML_PATH"
