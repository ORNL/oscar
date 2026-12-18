#!/bin/bash
# Native macOS (Darwin, stock Bash 3.2) End-to-End Autoinstall USB Creator Test.
# Extracts the standalone oscar-<ver>-autoinstall-usb-creator.zip archive, builds a
# 3-partition UEFI Secure Boot GPT disk image (UBUNTU_LIVE FAT32, CIDATA FAT32,
# OSCAR_MEDIA ExFAT) using native diskutil/mount_cd9660/python3 under stock /bin/bash,
# verifies partition labels + Technician One-Sheet PDF, and emits the built image path
# so a Linux KVM host can cross-boot it under Microsoft UEFI Secure Boot.
set -euo pipefail

CREATOR_ZIP=""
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
  --creator-zip /path/to/oscar-X.Y.Z-autoinstall-usb-creator.zip \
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
        --creator-zip) CREATOR_ZIP=${2:?}; shift 2 ;;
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
[ -f "$CREATOR_ZIP" ] || { echo "ERROR: Creator ZIP not found: $CREATOR_ZIP" >&2; exit 1; }
[ -f "$ISO_PATH" ] || { echo "ERROR: Ubuntu ISO not found: $ISO_PATH" >&2; exit 1; }
[ "$INSTALL_PROFILE" = "server" ] || [ "$INSTALL_PROFILE" = "desktop" ] || { echo "ERROR: Invalid --profile: $INSTALL_PROFILE" >&2; exit 1; }

mkdir -p "$WORK_DIR"
CREATOR_DIR="$WORK_DIR/creator"
rm -rf "$CREATOR_DIR"
mkdir -p "$CREATOR_DIR"
unzip -q "$CREATOR_ZIP" -d "$CREATOR_DIR"
PKG_DIR=$(find "$CREATOR_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1)
[ -n "$PKG_DIR" ] && [ -f "$PKG_DIR/create-autoinstall-usb.sh" ] || {
    echo "ERROR: Extracted creator directory missing create-autoinstall-usb.sh under $CREATOR_DIR" >&2
    exit 1
}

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

echo "==> [macOS-USB] Running native /bin/bash create-autoinstall-usb.sh (profile=$INSTALL_PROFILE, image=$IMG_PATH)..."
sudo /bin/bash "$PKG_DIR/create-autoinstall-usb.sh" "${CREATOR_ARGS[@]}" 2>&1 | tee "$CREATOR_LOG"

# Verify zero hdiutil deprecation warnings when diskutil image attach is available (macOS 26+/27+)
if diskutil image attach -h >/dev/null 2>&1; then
    if grep -Fq "hdiutil: WARNING:" "$CREATOR_LOG"; then
        echo "ERROR: Unexpected hdiutil deprecation warning on macOS supporting diskutil image attach!" >&2
        exit 1
    fi
fi

[ -s "$IMG_PATH" ] || { echo "ERROR: Built image missing or empty: $IMG_PATH" >&2; exit 1; }
[ -s "$PDF_PATH" ] || { echo "ERROR: Technician One-Sheet PDF missing or empty: $PDF_PATH" >&2; exit 1; }
[ -s "$HTML_PATH" ] || { echo "ERROR: 11-Language Interactive Handover HTML missing or empty: $HTML_PATH" >&2; exit 1; }
python3 - "$PDF_PATH" "$HTML_PATH" "$PKG_DIR" <<'PY'
import json, pathlib, subprocess, sys, time, urllib.error, urllib.request
raw = pathlib.Path(sys.argv[1]).read_bytes()
assert raw.startswith(b"%PDF-"), "Technician One-Sheet is not a valid PDF"
html_txt = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
assert '"es"' in html_txt and '"ar"' in html_txt and '"ur"' in html_txt, "Handover HTML missing 11-language bundle"
assert "OscarMacUsb!2026" in html_txt, "Local confidential Handover HTML missing recorded password"

pkg_dir = pathlib.Path(sys.argv[3])
if (pkg_dir / "oscar-installer-server.py").is_file():
    url_file = pathlib.Path(sys.argv[2]).parent / "mac-server-url.txt"
    url_file.unlink(missing_ok=True)
    proc = subprocess.Popen(
        [sys.executable, str(pkg_dir / "oscar-installer-server.py"), "--no-browser", "--print-url-file", str(url_file)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        url = ""
        for _ in range(40):
            time.sleep(0.2)
            if url_file.is_file():
                url = url_file.read_text(encoding="utf-8").strip()
                if url:
                    break
        assert url.startswith("http://127.0.0.1:"), f"Unexpected macOS loopback URL: {url!r}"
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        page = opener.open(url, timeout=5).read().decode("utf-8")
        import re
        m = re.search(r'name="oscar-token"\s+content="([^"]+)"', page)
        assert m, "macOS installer HTML missing session token"
        tok = m.group(1)
        try:
            opener.open(url + "api/bootstrap", timeout=5)
            raise SystemExit("macOS /api/bootstrap did not reject missing token!")
        except urllib.error.HTTPError as he:
            assert he.code == 403, f"Expected 403 without token, got {he.code}"
        req = urllib.request.Request(url + "api/bootstrap", headers={"X-OSCAR-Installer-Token": tok})
        boot = json.loads(opener.open(req, timeout=5).read().decode("utf-8"))
        assert boot["hostOs"] == "darwin", f"Expected darwin, got {boot['hostOs']}"
        assert len(boot["locales"]["index"]["languages"]) == 11, "Expected 11 languages on macOS server"
        print("==> [macOS-USB] Verified native macOS 11-language loopback server + token security!")
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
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
