#!/usr/bin/env bash
# OSCAR Bare-Metal Ubuntu 26.04 / 24.04 LTS Offline Autoinstall USB Builder (Linux & macOS: GUI + TUI + CLI)
# Both target profiles use the unified 3-partition UEFI Secure Boot GPT layout:
#   - Partition 1 (UBUNTU_LIVE, FAT32 EF00): Extracted signed Ubuntu Live ISO (6 GiB server / 8 GiB desktop) + patched grub.cfg
#   - Partition 2 (CIDATA, 64 MiB FAT32): Declarative cloud-init autoinstall profile + standalone staging helpers
#   - Partition 3 (OSCAR_MEDIA, exFAT / NTFS / ext4): Offline bundle + manuals + seed files
# Profiles:
#   - server (default): Ubuntu Server 26.04 LTS (recommended) or 24.04 LTS (Headless — Preferred for Dedicated Portals)
#   - desktop: Ubuntu Desktop 26.04 LTS (recommended) or 24.04 LTS + Local Firefox (Standalone Single-PC Workstation)
# Host OS support:
#   - Linux: sgdisk, mkfs.vfat, mkfs.exfat/ntfs/ext4, python3, sha256sum (GUI via zenity, TUI via whiptail, or CLI)
#   - macOS (Darwin, stock Bash 3.2+): built-in diskutil, hdiutil, mount_cd9660, shasum, python3 (zero third-party tools)
set -Eeuo pipefail

host_os=$(uname -s)

script_path=${BASH_SOURCE[0]}
[[ ! -L $script_path ]] || { printf 'ERROR: Refusing to execute symlinked script: %s\n' "$script_path" >&2; exit 1; }
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
ubuntu_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)
release_dir=$(CDPATH= cd -P -- "$ubuntu_dir/.." && pwd -P)

template_user_data="$ubuntu_dir/autoinstall/user-data.yaml"
template_meta_data="$ubuntu_dir/autoinstall/meta-data"
template_stage_oscar="$ubuntu_dir/autoinstall/stage-oscar.sh"
template_unpack_bundle="$ubuntu_dir/autoinstall/oscar-unpack-bundle.py"
template_oscar_wizard="$ubuntu_dir/autoinstall/oscar-wizard"
template_appliance_console="$ubuntu_dir/autoinstall/oscar-appliance-console.py"
template_capture_failure="$ubuntu_dir/autoinstall/oscar-capture-install-failure.sh"
template_installer_lib="$ubuntu_dir/oscar-installer-lib.py"
template_locales_dir="$ubuntu_dir/locales"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }

sha256_file() {
    local f=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum --binary "$f" | awk '{print $1}'
    else
        shasum -a 256 "$f" | awk '{print $1}'
    fi
}

sha256_write_file() {
    local rel=$1 out=$2
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum --binary "$rel" > "$out"
    else
        printf '%s *%s\n' "$(shasum -a 256 "$rel" | awk '{print $1}')" "$rel" > "$out"
    fi
}

sha256_check_file() {
    local sum_file=$1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum --check --strict "$sum_file"
    else
        shasum -a 256 -c "$sum_file"
    fi
}

resolve_real_path() {
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

get_user_home() {
    python3 -c 'import pwd, sys
try:
    print(pwd.getpwnam(sys.argv[1]).pw_dir)
except KeyError:
    pass' "$1"
}

usage() {
    cat <<'EOF'
Usage:
  sudo bash create-autoinstall-usb.sh                             (Interactive whiptail TUI wizard)
  sudo bash create-autoinstall-usb.sh --gui                       (Desktop GTK GUI via zenity, or TUI fallback)
  sudo bash create-autoinstall-usb.sh --tui                       (Force full-screen terminal TUI wizard)
  sudo bash create-autoinstall-usb.sh --list-drives               (List candidate removable USB drives)
  sudo bash create-autoinstall-usb.sh \
      [--profile server|desktop] \
      [--download [--ubuntu-version 26.04|24.04]] \
      [--target-lang en|es|fr|el|zh|hi|ar|bn|pt|ru|ur] \
      [--keyboard us|es|fr|gr|ara|in|bd|br|ru|pk|...] \
      [--timezone UTC|America/New_York|...] \
      [--handover-html /path/to/OSCAR-Handover-Guide.html | --no-handover-html] \
      --iso /path/to/ubuntu-26.04.1-live-server-amd64.iso \
      [--offline-bundle /path/to/oscar-4.5.12-ubuntu-x86_64-offline-full.zip] \
      (--device /dev/sdX | --output-image /path/to/autoinstall.img) \
      [--hostname oscar-host] \
      [--username oscaradmin] \
      [--password-hash '$6$...' | --password-file FILE] \
      [--operator-user oscarop] \
      [--operator-password-file FILE | --operator-password-hash '$6$...'] \
      [--luks-passphrase-file FILE] \
      [--require-sudo-password] \
      [--ssh-key-file ~/.ssh/id_ed25519.pub]... [--ssh-keys-only] \
      [--oscar-admin-password-file FILE | --oscar-admin-password-hash 'PBKDF2WithHmacSHA256:...'] \
      [--lanes-file /path/to/lanes.csv-or-config.json] \
      [--auto-init-oscar] \
      [--seed-dir /path/to/seed-folder] \
      [--seed-file /path/to/config.json]... \
      [--wifi-ssid NAME [--wifi-password-file FILE] [--wifi-security wpa2-psk|wpa3-sae|open] [--wifi-country US] [--wifi-hidden]] \
      [--one-sheet-pdf /path/to/OSCAR-Install-OneSheet.pdf | --no-one-sheet-pdf] \
      --confirm ERASE-USB

Safety guarantees:
  - Refuses internal NVMe/SATA/SAS OS drives, root/boot/var/OSCAR storage disks,
    and any drive carrying an OSCAR_BACKUP label.
  - Preserves Canonical/Microsoft UEFI Secure Boot signatures on the Ubuntu ISO.
  - Bakes USB-to-NVMe Bulk-Only Transport + No-LPM quirks into the installed OS
    from first boot and installs the interactive OSCAR First-Boot Provisioning Wizard.
  - Generates a printable 1-page Technician Handover One-Sheet PDF strictly on
    this local workstation (0600 permissions, NEVER written to the USB stick)
    containing usernames, passwords, passphrases, SHA-256 checksums, staged
    seed/network details, and post-autoinstall checklist steps.
EOF
}

valid_linux_username() {
    [[ $1 =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]
}

valid_sha512_crypt_hash() {
    [[ $1 =~ ^\$6\$(rounds=[0-9]+\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}$ ]]
}

generate_random_usb_password() {
    python3 -c '
import secrets
alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
groups = ["".join(secrets.choice(alphabet) for _ in range(4)) for _ in range(4)]
print("-".join(groups))
'
}

generate_random_operator_password() {
    python3 -c '
import secrets
alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
print("".join(secrets.choice(alphabet) for _ in range(20)))
'
}

read_single_line_password_file() {
    local path=$1 label=$2 min_len=$3
    [[ -f $path ]] || fail "$label file not found: $path"
    python3 - "$path" "$label" "$min_len" <<'PY'
import pathlib, sys

p = pathlib.Path(sys.argv[1])
label = sys.argv[2]
min_len = int(sys.argv[3])
raw = p.read_bytes()
if b"\x00" in raw:
    sys.stderr.write(f"ERROR: {label} must not contain control characters.\n")
    sys.exit(1)
try:
    text = raw.decode("utf-8")
except UnicodeDecodeError:
    sys.stderr.write(f"ERROR: {label} must be valid UTF-8.\n")
    sys.exit(1)
lines = text.splitlines()
if len(lines) != 1:
    sys.stderr.write(f"ERROR: {label} must contain a single-line password.\n")
    sys.exit(1)
pw = lines[0]
if any(ord(ch) < 32 or ord(ch) == 127 for ch in pw):
    sys.stderr.write(f"ERROR: {label} must not contain control characters.\n")
    sys.exit(1)
if len(pw) < min_len:
    sys.stderr.write(f"ERROR: {label} must contain at least {min_len} characters.\n")
    sys.exit(1)
sys.stdout.write(pw)
PY
}

validate_operator_password_plain() {
    local pw=$1
    ((${#pw} >= 10)) || fail "Local operator desktop password must contain at least 10 characters."
    if printf '%s' "$pw" | LC_ALL=C grep -q '[[:cntrl:]]'; then
        fail "Local operator desktop password must not contain control characters."
    fi
}

hash_linux_password() {
    local plain=$1
    if [[ $host_os != Darwin ]] && command -v openssl >/dev/null 2>&1 && printf 'x' | openssl passwd -6 -stdin >/dev/null 2>&1; then
        printf '%s' "$plain" | openssl passwd -6 -stdin | head -n 1
    else
        # M-4: Pass plaintext strictly over stdin (never process argv).
        printf '%s' "$plain" | python3 -c '
import hashlib, secrets, sys

B64 = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
pw = sys.stdin.buffer.read()
salt = "".join(B64[b & 0x3F] for b in secrets.token_bytes(16)).encode("ascii")

alt = hashlib.sha512(pw + salt + pw).digest()
a = hashlib.sha512(pw + salt)
cnt = len(pw)
while cnt > 64:
    a.update(alt)
    cnt -= 64
if cnt:
    a.update(alt[:cnt])
cnt = len(pw)
while cnt:
    a.update(alt if (cnt & 1) else pw)
    cnt >>= 1
cur = a.digest()

dp = hashlib.sha512(pw * len(pw)).digest()
p_bytes = (dp * ((len(pw) // 64) + 1))[:len(pw)]
ds = hashlib.sha512(salt * (16 + cur[0])).digest()
s_bytes = (ds * ((len(salt) // 64) + 1))[:len(salt)]

for r in range(5000):
    c = hashlib.sha512()
    c.update(p_bytes if (r & 1) else cur)
    if r % 3:
        c.update(s_bytes)
    if r % 7:
        c.update(p_bytes)
    c.update(cur if (r & 1) else p_bytes)
    cur = c.digest()

def enc(b2, b1, b0, n):
    w = (b2 << 16) | (b1 << 8) | b0
    out = []
    for _ in range(n):
        out.append(B64[w & 0x3F])
        w >>= 6
    return "".join(out)

triples = [
    (cur[0],cur[21],cur[42],4),(cur[22],cur[43],cur[1],4),(cur[44],cur[2],cur[23],4),
    (cur[3],cur[24],cur[45],4),(cur[25],cur[46],cur[4],4),(cur[47],cur[5],cur[26],4),
    (cur[6],cur[27],cur[48],4),(cur[28],cur[49],cur[7],4),(cur[50],cur[8],cur[29],4),
    (cur[9],cur[30],cur[51],4),(cur[31],cur[52],cur[10],4),(cur[53],cur[11],cur[32],4),
    (cur[12],cur[33],cur[54],4),(cur[34],cur[55],cur[13],4),(cur[56],cur[14],cur[35],4),
    (cur[15],cur[36],cur[57],4),(cur[37],cur[58],cur[16],4),(cur[59],cur[17],cur[38],4),
    (cur[18],cur[39],cur[60],4),(cur[40],cur[61],cur[19],4),(cur[62],cur[20],cur[41],4),
    (0,0,cur[63],2)
]
print("$6$" + salt.decode("ascii") + "$" + "".join(enc(*t) for t in triples))
'
    fi
}

hash_password_sha512() {
    hash_linux_password "$1"
}

patch_grub_cfg_for_autoinstall() {
    local grub_cfg=$1
    [[ -f $grub_cfg && ! -L $grub_cfg ]] || fail "grub.cfg not found or is a symlink: $grub_cfg"
    python3 - "$grub_cfg" <<'PY'
import os, pathlib, re, secrets, sys

p = pathlib.Path(sys.argv[1])
if not p.is_file() or p.is_symlink():
    raise SystemExit(f"ERROR: grub.cfg not found or is a symlink: {p}")

text = p.read_text(encoding="utf-8")
inject = (
    "autoinstall ds=nocloud "
    "usb-storage.quirks=0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u "
    "usbcore.quirks=0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k"
)

text = re.sub(r"(?m)^(\s*set\s+timeout=)30(\s*)$", r"\g<1>5\g<2>", text)

kernel_line_re = re.compile(
    r"^(\s*linux(?:efi)?\s+/casper/(?:hwe-)?vmlinuz\b[^\n]*?)\s+(---[^\n]*)$",
    re.M,
)

def patch_line(m):
    prefix, suffix = m.group(1), m.group(2)
    if re.search(r"(?:^|\s)autoinstall(?:\s|$)", prefix):
        return m.group(0)
    return f"{prefix.rstrip()} {inject} {suffix}"

new_text, count = kernel_line_re.subn(patch_line, text)
if count == 0:
    raise SystemExit(f"ERROR: No /casper/vmlinuz kernel boot entry found in {p}")

tmp_path = p.parent / f".grub.cfg.{secrets.token_hex(8)}.tmp"
try:
    with open(tmp_path, "wb") as fh:
        fh.write(new_text.encode("utf-8"))
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp_path, p)
except Exception:
    try:
        tmp_path.unlink()
    except OSError:
        pass
    raise
PY
}

hash_oscar_pbkdf2_password() {
    local plain=$1
    ((${#plain} >= 14)) || fail "Initial OSCAR web administrator password must contain at least 14 characters."
    # M-4 / M-8: Pass plaintext strictly via stdin (never argv) and hash with
    # PBKDF2WithHmacSHA256 (310,000 iterations, 256-bit derived key) matching PasswordHasher.java & DEPLOYMENT.md.
    printf '%s' "$plain" | python3 -c '
import base64, hashlib, os, sys

pw = sys.stdin.buffer.read()
salt = os.urandom(16)
dk = hashlib.pbkdf2_hmac("sha256", pw, salt, 310000, dklen=32)
salt_b64 = base64.b64encode(salt).decode("ascii")
dk_b64 = base64.b64encode(dk).decode("ascii")
print(f"# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:{salt_b64}:{dk_b64}")
'
}

protected_disk_names() {
    if [[ $host_os == Darwin ]]; then
        python3 - <<'PY'
import plistlib, subprocess

def plist_cmd(args):
    try:
        raw = subprocess.check_output(args, stderr=subprocess.DEVNULL)
        return plistlib.loads(raw)
    except Exception:
        return {}

dl = plist_cmd(["diskutil", "list", "-plist"])
protected = set()
for disk_id in dl.get("WholeDisks") or []:
    info = plist_cmd(["diskutil", "info", "-plist", f"/dev/{disk_id}"])
    is_internal = bool(info.get("Internal", True))
    is_virtual = info.get("VirtualOrPhysical") == "Virtual" or bool(info.get("APFSPhysicalStores"))
    if is_internal or is_virtual:
        protected.add(disk_id)
    for d_entry in dl.get("AllDisksAndPartitions") or []:
        if d_entry.get("DeviceIdentifier") != disk_id:
            continue
        for part in d_entry.get("Partitions") or []:
            if (part.get("VolumeName") or "") == "OSCAR_BACKUP":
                protected.add(disk_id)
            if (part.get("MountPoint") or "") in ("/", "/System/Volumes/Data"):
                protected.add(disk_id)
for name in sorted(protected):
    print(name)
PY
        return 0
    fi
    {
        local p src
        for p in / /boot /boot/efi /var /home "$release_dir"; do
            [[ -e $p ]] || continue
            src=$(findmnt -rn -o SOURCE --target "$p" 2>/dev/null || true)
            [[ $src == /dev/* ]] || continue
            printf '%s\n' "${src#/dev/}"
            lsblk -s -rno NAME "$src" 2>/dev/null || true
        done
        local bdev
        for bdev in $(blkid -L OSCAR_BACKUP 2>/dev/null || true); do
            [[ $bdev == /dev/* ]] || continue
            printf '%s\n' "${bdev#/dev/}"
            lsblk -s -rno NAME "$bdev" 2>/dev/null || true
        done
    } | sort -u
}

list_candidate_usb_disks() {
    if [[ $host_os == Darwin ]]; then
        local min_gib=8
        [[ ${install_profile:-server} == desktop ]] && min_gib=16
        python3 - "$min_gib" <<'PY'
import plistlib, subprocess, sys

min_bytes = int(sys.argv[1]) * 1024 * 1024 * 1024

def plist_cmd(args):
    try:
        raw = subprocess.check_output(args, stderr=subprocess.DEVNULL)
        return plistlib.loads(raw)
    except Exception:
        return {}

dl = plist_cmd(["diskutil", "list", "-plist", "external", "physical"])
for disk_id in dl.get("WholeDisks") or []:
    info = plist_cmd(["diskutil", "info", "-plist", f"/dev/{disk_id}"])
    if info.get("Internal", True):
        continue
    if info.get("VirtualOrPhysical") == "Virtual" or info.get("APFSPhysicalStores"):
        continue
    has_backup = False
    for d_entry in dl.get("AllDisksAndPartitions") or []:
        if d_entry.get("DeviceIdentifier") != disk_id:
            continue
        for part in d_entry.get("Partitions") or []:
            if (part.get("VolumeName") or "") == "OSCAR_BACKUP":
                has_backup = True
    if has_backup:
        continue
    size_bytes = int(info.get("TotalSize") or 0)
    if size_bytes < min_bytes:
        continue
    sz_gib = size_bytes // (1024 ** 3)
    model = (info.get("MediaName") or info.get("IORegistryEntryName") or "External USB Drive").strip()
    proto = (info.get("BusProtocol") or "USB").strip()
    print(f"/dev/{disk_id}\t{sz_gib} GiB\t{model}\t{proto}")
PY
        return 0
    fi
    local prot_list
    prot_list=$'\n'"$(protected_disk_names)"$'\n'

    local line NAME PATH_VAL TYPE TRAN RM SIZE MODEL SERIAL
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        NAME=$(sed -n 's/.*\<NAME="\([^"]*\)".*/\1/p' <<<"$line")
        PATH_VAL=$(sed -n 's/.*\<PATH="\([^"]*\)".*/\1/p' <<<"$line")
        TYPE=$(sed -n 's/.*\<TYPE="\([^"]*\)".*/\1/p' <<<"$line")
        TRAN=$(sed -n 's/.*\<TRAN="\([^"]*\)".*/\1/p' <<<"$line")
        RM=$(sed -n 's/.*\<RM="\([^"]*\)".*/\1/p' <<<"$line")
        SIZE=$(sed -n 's/.*\<SIZE="\([^"]*\)".*/\1/p' <<<"$line")
        MODEL=$(sed -n 's/.*\<MODEL="\([^"]*\)".*/\1/p' <<<"$line")
        SERIAL=$(sed -n 's/.*\<SERIAL="\([^"]*\)".*/\1/p' <<<"$line")
        [[ $TYPE == disk ]] || continue
        [[ $prot_list != *$'\n'"$NAME"$'\n'* ]] || continue
        [[ $NAME != nvme* && $NAME != loop* && $NAME != dm-* && $NAME != md* ]] || continue
        if [[ $TRAN == usb || $RM == 1 ]]; then
            if lsblk -rno LABEL "$PATH_VAL" 2>/dev/null | grep -Fxq 'OSCAR_BACKUP'; then
                continue
            fi
            local sz_gib=$(( ${SIZE:-0} / 1073741824 ))
            printf '%s\t%s GiB\t%s\t%s\n' "$PATH_VAL" "$sz_gib" "${MODEL:-USB Drive}" "${SERIAL:-n/a}"
        fi
    done < <(lsblk -P -b -o NAME,PATH,TYPE,TRAN,RM,SIZE,MODEL,SERIAL -e 7 2>/dev/null || true)
}

validate_safe_usb_device() {
    local dev=$1
    local min_gib=8
    [[ ${install_profile:-server} == desktop ]] && min_gib=16
    if [[ $host_os == Darwin ]]; then
        [[ $dev =~ ^/dev/r?disk[0-9]+$ ]] || fail "Pass a whole macOS disk device such as /dev/disk4 (not a partition slice like /dev/disk4s1): $dev"
        local clean_dev="/dev/${dev#/dev/}"
        clean_dev="${clean_dev#/dev/r}"
        [[ $clean_dev == /dev/* ]] || clean_dev="/dev/$clean_dev"
        [[ -b $clean_dev ]] || fail "Block device does not exist: $clean_dev"
        python3 - "$clean_dev" "$min_gib" "${install_profile:-server}" <<'PY'
import plistlib, subprocess, sys

dev, min_gib, profile = sys.argv[1], int(sys.argv[2]), sys.argv[3]
disk_id = dev.replace("/dev/", "")
try:
    info = plistlib.loads(subprocess.check_output(["diskutil", "info", "-plist", dev], stderr=subprocess.DEVNULL))
except Exception as exc:
    raise SystemExit(f"ERROR: Could not inspect macOS disk {dev}: {exc}")
if not info.get("WholeDisk", False):
    raise SystemExit(f"ERROR: {dev} is not a whole disk (pass e.g. /dev/disk4, not a partition slice).")
if info.get("Internal", True):
    raise SystemExit(f"ERROR: Refusing internal macOS system disk: {dev}")
if info.get("VirtualOrPhysical") == "Virtual" or info.get("APFSPhysicalStores"):
    raise SystemExit(f"ERROR: Refusing virtual/synthesized APFS container disk: {dev}")
dl = plistlib.loads(subprocess.check_output(["diskutil", "list", "-plist", dev], stderr=subprocess.DEVNULL))
for entry in dl.get("AllDisksAndPartitions") or []:
    for part in entry.get("Partitions") or []:
        if (part.get("VolumeName") or "") == "OSCAR_BACKUP":
            raise SystemExit(f"ERROR: Refusing {dev} because it contains an OSCAR_BACKUP partition.")
        if (part.get("MountPoint") or "") in ("/", "/System/Volumes/Data"):
            raise SystemExit(f"ERROR: Refusing protected OS disk: {dev}")
size_bytes = int(info.get("TotalSize") or 0)
if size_bytes < min_gib * 1024 * 1024 * 1024:
    raise SystemExit(f"ERROR: USB drive {dev} is smaller than {min_gib} GiB required for --profile {profile} (16+ GiB recommended when bundling offline-full.zip).")
PY
        return 0
    fi
    [[ -b $dev ]] || fail "Block device does not exist: $dev"
    local real_dev base_name dev_type tran rm_flag size_bytes
    real_dev=$(resolve_real_path "$dev")
    base_name=${real_dev#/dev/}
    dev_type=$(lsblk -dnro TYPE "$real_dev" 2>/dev/null | tr -d '[:space:]')
    [[ $dev_type == disk ]] || fail "$dev ($real_dev) is a '$dev_type', not a whole disk (pass e.g. /dev/sdb, not /dev/sdb1)."
    [[ $base_name != nvme* ]] || fail "Refusing internal PCIe NVMe device $real_dev."

    local p
    for p in $(protected_disk_names); do
        [[ $p != "$base_name" ]] || fail "Refusing protected OS / OSCAR / backup disk: $real_dev"
    done
    if lsblk -rno LABEL "$real_dev" 2>/dev/null | grep -Fxq 'OSCAR_BACKUP'; then
        fail "Refusing $real_dev because it contains an OSCAR_BACKUP partition."
    fi

    tran=$(lsblk -dnro TRAN "$real_dev" 2>/dev/null | tr -d '[:space:]')
    rm_flag=$(lsblk -dnro RM "$real_dev" 2>/dev/null | tr -d '[:space:]')
    if [[ $tran != usb && $rm_flag != 1 ]]; then
        fail "Refusing non-USB / non-removable disk $real_dev (TRAN=${tran:-none}, RM=${rm_flag:-0})."
    fi

    size_bytes=$(lsblk -bdnro SIZE "$real_dev" 2>/dev/null | tr -d '[:space:]')
    (( size_bytes >= min_gib * 1024 * 1024 * 1024 )) || fail "USB drive $real_dev is smaller than ${min_gib} GiB required for --profile ${install_profile:-server} (16+ GiB recommended when bundling offline-full.zip)."
}

render_custom_user_data() {
    local out_file=$1 host_val=$2 user_val=$3 pass_hash=$4 luks_pass=$5 req_sudo_pw=$6 ssh_keys_only_flag=$7
    local inst_profile=$8 op_user=$9 op_pass_hash=${10}
    shift 10
    local -a ssh_keys=("$@")

    [[ -f $template_user_data ]] || fail "Missing autoinstall template: $template_user_data"
    # M-4: Pass password hashes, LUKS passphrase, and SSH keys strictly via stdin NUL stream (never process argv).
    local -a stream_args=(
        "hostname" "$host_val"
        "username" "$user_val"
        "passHash" "$pass_hash"
        "luksPass" "$luks_pass"
        "reqSudoPw" "$req_sudo_pw"
        "sshKeysOnly" "$ssh_keys_only_flag"
        "installProfile" "$inst_profile"
        "operatorUser" "$op_user"
        "operatorPassHash" "$op_pass_hash"
        "targetLang" "${target_lang_val:-en}"
        "keyboardLayout" "${keyboard_layout_val:-us}"
        "timezoneVal" "${timezone_val:-UTC}"
    )
    local item
    for item in "${ssh_keys[@]+"${ssh_keys[@]}"}"; do
        stream_args+=("sshKey" "$item")
    done
    printf '%s\0' "${stream_args[@]}" | python3 -c '
import base64, json, os, pathlib, re, secrets, sys

tpl_path, out_path = sys.argv[1], sys.argv[2]
raw_parts = sys.stdin.buffer.read().split(b"\x00")
if raw_parts and raw_parts[-1] == b"":
    raw_parts.pop()
kv = {}
ssh_keys = []
for i in range(0, len(raw_parts) - 1, 2):
    k = raw_parts[i].decode("utf-8", "replace")
    v = raw_parts[i + 1].decode("utf-8", "replace")
    if k == "sshKey":
        cleaned = v.strip()
        if cleaned:
            if any(ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
                raise SystemExit("Rejected SSH public key containing control characters")
            ssh_keys.append(cleaned)
    else:
        kv[k] = v

hostname = kv.get("hostname", "oscar-host")
username = kv.get("username", "oscaradmin")
pass_hash = kv.get("passHash", "")
luks_pass = kv.get("luksPass", "")
req_sudo_pw = kv.get("reqSudoPw", "false")
ssh_keys_only_flag = kv.get("sshKeysOnly", "false")
install_profile = kv.get("installProfile", "server")
operator_user = kv.get("operatorUser", "oscarop")
operator_pass_hash = kv.get("operatorPassHash", "")
target_lang = kv.get("targetLang", "en") or "en"
keyboard_layout = kv.get("keyboardLayout", "us") or "us"
timezone_val = kv.get("timezoneVal", "UTC") or "UTC"

locale_map = {
    "en": "en_US.UTF-8", "es": "es_ES.UTF-8", "fr": "fr_FR.UTF-8", "el": "el_GR.UTF-8",
    "zh": "zh_CN.UTF-8", "hi": "hi_IN.UTF-8", "ar": "ar_EG.UTF-8", "bn": "bn_BD.UTF-8",
    "pt": "pt_BR.UTF-8", "ru": "ru_RU.UTF-8", "ur": "ur_PK.UTF-8",
}
target_locale = locale_map.get(target_lang, "en_US.UTF-8")

text = pathlib.Path(tpl_path).read_text(encoding="utf-8")

text = re.sub(r"(^\s*locale:\s*).*$", rf"\g<1>{target_locale}", text, count=1, flags=re.M)
text = re.sub(r"(^\s*timezone:\s*).*$", rf"\g<1>{timezone_val}", text, count=1, flags=re.M)
text = re.sub(r"(^\s*layout:\s*).*$", rf"\g<1>{keyboard_layout}", text, count=1, flags=re.M)
text = re.sub(r"(^\s*hostname:\s*).*$", rf"\g<1>{hostname}", text, count=1, flags=re.M)
text = re.sub(r"(^\s*username:\s*).*$", rf"\g<1>{username}", text, count=1, flags=re.M)
if pass_hash:
    text = re.sub(r"(^\s*password:\s*).*$", lambda m: f"{m.group(1)}{json.dumps(pass_hash)}", text, count=1, flags=re.M)

if ssh_keys:
    keys_yaml = "    authorized-keys:\n" + "".join(f"      - {json.dumps(k)}\n" for k in ssh_keys)
    text = re.sub(r"^\s*authorized-keys:\s*\[\]\s*$", lambda _m: keys_yaml.rstrip("\n"), text, count=1, flags=re.M)

if ssh_keys_only_flag == "true":
    text = re.sub(r"(^\s*allow-pw:\s*).*$", r"\g<1>false", text, count=1, flags=re.M)
    text = text.replace(
        "PermitRootLogin no\\nX11Forwarding no\\nMaxAuthTries 4\\n",
        "PermitRootLogin no\\nPasswordAuthentication no\\nKbdInteractiveAuthentication no\\nX11Forwarding no\\nMaxAuthTries 4\\n",
    )

if luks_pass:
    luks_json = json.dumps(luks_pass)
    text = text.replace(
        "\"sizing-policy\": \"all\",\n          \"match\": {\"path\": target_disk},",
        f"\"sizing-policy\": \"all\",\n          \"password\": {luks_json},\n          \"match\": {{\"path\": target_disk}},",
    )
    text = text.replace(
        "    layout:\n      name: lvm\n      sizing-policy: all",
        f"    layout:\n      name: lvm\n      sizing-policy: all\n      password: {luks_json}",
    )

if req_sudo_pw == "true":
    text = re.sub(r"^\s*-\s*curtin in-target --target=/target -- sh -c \x27echo \"oscaradmin ALL=\(ALL\) NOPASSWD:ALL\".*$\n?", "", text, count=1, flags=re.M)
elif username != "oscaradmin":
    text = text.replace("oscaradmin ALL=(ALL) NOPASSWD:ALL", f"{username} ALL=(ALL) NOPASSWD:ALL")
    text = text.replace("90-oscaradmin", f"90-{username}")

if username != "oscaradmin":
    text = text.replace("stage-oscar.sh\" \"oscaradmin\"", f"stage-oscar.sh\" \"{username}\"")

if install_profile == "desktop":
    if not operator_user or operator_user in ("root", username) or not re.match(r"^[a-z_][a-z0-9_-]{0,30}$", operator_user):
        raise SystemExit(f"Invalid desktop operator username: {operator_user!r}")
    if not operator_pass_hash or not re.match(r"^\$6\$(?:rounds=[0-9]+\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}$", operator_pass_hash):
        raise SystemExit("Desktop profile requires a valid SHA-512 ($6$) operator password hash")

    text, n_src = re.subn(r"(^\s*id:\s*)ubuntu-server(\s*$)", r"\g<1>ubuntu-desktop-minimal\g<2>", text, count=1, flags=re.M)
    if n_src != 1:
        raise SystemExit("Failed to replace source.id with ubuntu-desktop-minimal")

    text, n_net = re.subn(r"(^  network:\n    version: 2\n)", r"\g<1>    renderer: NetworkManager\n", text, count=1, flags=re.M)
    if n_net != 1:
        raise SystemExit("Failed to insert network.renderer: NetworkManager")

    text, n_ssh = re.subn(r"(^\s*install-server:\s*)true(\s*$)", r"\g<1>false\g<2>", text, count=1, flags=re.M)
    if n_ssh != 1:
        raise SystemExit("Failed to set ssh.install-server: false for desktop profile")

    firefox_policies = {
        "policies": {
            "OverrideFirstRunPage": "",
            "DontCheckDefaultBrowser": True,
            "DisableTelemetry": True,
            "Certificates": {
                "ImportEnterpriseRoots": True,
            },
            "ManagedBookmarks": [
                {"toplevel_name": "OSCAR"},
                {"name": "OSCAR Console", "url": f"https://{hostname}/"},
                {"name": "OSCAR Admin", "url": f"https://{hostname}/admin/"},
            ],
        }
    }
    if target_lang and target_lang != "en":
        firefox_policies["policies"]["RequestedLocales"] = [target_lang, "en-US"]
    firefox_policies_str = json.dumps(firefox_policies, indent=2)

    ssh_keys_block = ""
    if ssh_keys:
        ssh_keys_b64 = base64.b64encode(("\n".join(ssh_keys) + "\n").encode("utf-8")).decode("ascii")
        ssh_keys_block = (
            f"if id -u {username} >/dev/null 2>&1; then\n"
            f"  install -d -m 0700 -o {username} -g {username} /home/{username}/.ssh\n"
            f"  base64 -d <<\\OSCAR_SSH_KEYS_B64 > /home/{username}/.ssh/authorized_keys\n"
            f"{ssh_keys_b64}\n"
            f"OSCAR_SSH_KEYS_B64\n"
            f"  chown {username}:{username} /home/{username}/.ssh/authorized_keys\n"
            f"  chmod 0600 /home/{username}/.ssh/authorized_keys\n"
            f"fi\n"
        )

    desktop_inner = f"""mkdir -p /etc/oscar /etc/firefox/policies /usr/share/applications /etc/skel/Desktop
printf "%s\\n" "desktop" > /etc/oscar/install-profile
touch /etc/oscar/desktop-profile
chmod 0644 /etc/oscar/install-profile /etc/oscar/desktop-profile
{ssh_keys_block}if ! id -u {operator_user} >/dev/null 2>&1; then
  useradd -m -s /bin/bash -c "OSCAR Local Operator" {operator_user}
fi
chpasswd -e <<\\OSCAR_OP_PW_EOF
{operator_user}:{operator_pass_hash}
OSCAR_OP_PW_EOF
for _priv_grp in sudo adm docker; do
  gpasswd -d {operator_user} "$_priv_grp" >/dev/null 2>&1 || true
done
cat >/usr/local/bin/oscar-open-console <<\\OSCAR_OPEN_CONSOLE_EOF
#!/usr/bin/env bash
set -euo pipefail
oscar_host=""
oscar_port=""
url=""
for env_file in /srv/oscar/oscar-*-ubuntu-x86_64-offline-full/.env /srv/oscar/oscar-*/.env; do
  if [ -r "$env_file" ]; then
    while IFS== read -r k v; do
      v=$(printf "%s" "$v" | tr -d "\\r")
      case "$k" in
        OSCAR_HOSTNAME) oscar_host="$v" ;;
        OSCAR_HTTPS_PORT) oscar_port="$v" ;;
      esac
    done < "$env_file"
    break
  fi
done
if [ -n "$oscar_host" ]; then
  oscar_port="${{oscar_port:-443}}"
  case "$oscar_host" in
    *:* )
      case "$oscar_host" in
        \\[*\\]) ;;
        *) oscar_host="[$oscar_host]" ;;
      esac
      ;;
  esac
  if [ "$oscar_port" = "443" ]; then
    url="https://${{oscar_host}}/"
  else
    url="https://${{oscar_host}}:${{oscar_port}}/"
  fi
elif [ -r /etc/firefox/policies/policies.json ] && command -v python3 >/dev/null 2>&1; then
  url=$(python3 -c "import json; p=json.load(open(\\"/etc/firefox/policies/policies.json\\")); bm=p.get(\\"policies\\",{{}}).get(\\"ManagedBookmarks\\",[]); print(next((b.get(\\"url\\",\\"\\") for b in bm if isinstance(b,dict) and b.get(\\"name\\")==\\"OSCAR Console\\"), \\"\\"))" 2>/dev/null || true)
fi
if [ -z "$url" ]; then
  oscar_host="${{oscar_host:-oscar.local}}"
  oscar_port="${{oscar_port:-443}}"
  if [ "$oscar_port" = "443" ]; then
    url="https://${{oscar_host}}/"
  else
    url="https://${{oscar_host}}:${{oscar_port}}/"
  fi
fi
if command -v firefox >/dev/null 2>&1; then
  exec firefox "$url"
elif [ -x /snap/bin/firefox ]; then
  exec /snap/bin/firefox "$url"
else
  exec xdg-open "$url"
fi
OSCAR_OPEN_CONSOLE_EOF
chmod 0755 /usr/local/bin/oscar-open-console
cat >/usr/share/applications/oscar-console.desktop <<\\OSCAR_CONSOLE_DESKTOP_EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=OSCAR Console
Comment=Open the local OSCAR Radiation Portal Monitoring Console in Firefox
Exec=/usr/local/bin/oscar-open-console
Icon=web-browser
Terminal=false
Categories=Network;WebBrowser;
OSCAR_CONSOLE_DESKTOP_EOF
chmod 0755 /usr/share/applications/oscar-console.desktop
cp -f /usr/share/applications/oscar-console.desktop /etc/skel/Desktop/OSCAR-Console.desktop
chmod 0755 /etc/skel/Desktop/OSCAR-Console.desktop
install -d -m 0755 -o {operator_user} -g {operator_user} /home/{operator_user}/Desktop
cp -f /usr/share/applications/oscar-console.desktop /home/{operator_user}/Desktop/OSCAR-Console.desktop
chown {operator_user}:{operator_user} /home/{operator_user}/Desktop/OSCAR-Console.desktop
chmod 0755 /home/{operator_user}/Desktop/OSCAR-Console.desktop
cat >/usr/share/applications/oscar-first-boot-setup.desktop <<\\OSCAR_FIRSTBOOT_DESKTOP_EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=OSCAR First-Boot Setup
Comment=Launch the interactive OSCAR First-Boot Provisioning Wizard
Exec=/bin/bash -lc "if command -v gnome-terminal >/dev/null 2>&1; then exec gnome-terminal -- /usr/local/bin/oscar-wizard; elif command -v ptyxis >/dev/null 2>&1; then exec ptyxis -- /usr/local/bin/oscar-wizard; elif command -v xdg-terminal-exec >/dev/null 2>&1; then exec xdg-terminal-exec /usr/local/bin/oscar-wizard; else exec x-terminal-emulator -e /usr/local/bin/oscar-wizard; fi"
Icon=utilities-terminal
Terminal=false
Categories=System;Settings;
OSCAR_FIRSTBOOT_DESKTOP_EOF
chmod 0755 /usr/share/applications/oscar-first-boot-setup.desktop
if id -u {username} >/dev/null 2>&1; then
  install -d -m 0755 -o {username} -g {username} /home/{username}/Desktop
  cp -f /usr/share/applications/oscar-first-boot-setup.desktop /home/{username}/Desktop/OSCAR-First-Boot-Setup.desktop
  chown {username}:{username} /home/{username}/Desktop/OSCAR-First-Boot-Setup.desktop
  chmod 0755 /home/{username}/Desktop/OSCAR-First-Boot-Setup.desktop
fi
mkdir -p /usr/local/libexec /etc/xdg/autostart /etc/skel/.config/gnome-initial-setup
cat >/usr/local/libexec/oscar-trust-desktop-launchers.sh <<\\OSCAR_TRUST_LAUNCHERS_EOF
#!/usr/bin/env bash
set -u
if id -Gn 2>/dev/null | tr " " "\\n" | grep -Fxq sudo; then
  if [ -f /usr/share/applications/oscar-first-boot-setup.desktop ] && [ ! -f /etc/oscar/wizard-completed ] && [ ! -f "$HOME/Desktop/OSCAR-First-Boot-Setup.desktop" ]; then
    mkdir -p "$HOME/Desktop" 2>/dev/null || true
    cp -f /usr/share/applications/oscar-first-boot-setup.desktop "$HOME/Desktop/OSCAR-First-Boot-Setup.desktop" 2>/dev/null || true
  fi
fi
command -v gio >/dev/null 2>&1 || exit 0
for _attempt in 1 2 3 4 5; do
  _ok=true
  for _f in "$HOME/Desktop"/OSCAR-*.desktop; do
    [ -f "$_f" ] || continue
    chmod 0755 "$_f" 2>/dev/null || true
    if ! gio set -t string "$_f" metadata::trusted true 2>/dev/null; then
      _ok=false
    fi
  done
  $_ok && exit 0
  sleep 1
done
exit 0
OSCAR_TRUST_LAUNCHERS_EOF
chmod 0755 /usr/local/libexec/oscar-trust-desktop-launchers.sh
cat >/etc/xdg/autostart/oscar-trust-desktop-launchers.desktop <<\\OSCAR_TRUST_AUTOSTART_EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=Trust OSCAR Desktop Launchers
Exec=/usr/local/libexec/oscar-trust-desktop-launchers.sh
OnlyShowIn=GNOME;
NoDisplay=true
X-GNOME-Autostart-enabled=true
OSCAR_TRUST_AUTOSTART_EOF
chmod 0644 /etc/xdg/autostart/oscar-trust-desktop-launchers.desktop
printf "yes\\n" > /etc/skel/.config/gnome-initial-setup-done
printf "yes\\n" > /etc/skel/.config/gnome-initial-setup/upgrade-26.04-done
chmod 0644 /etc/skel/.config/gnome-initial-setup-done /etc/skel/.config/gnome-initial-setup/upgrade-26.04-done
for _gis_user in {username} {operator_user}; do
  if id -u "$_gis_user" >/dev/null 2>&1; then
    install -d -m 0755 -o "$_gis_user" -g "$_gis_user" "/home/$_gis_user/.config" "/home/$_gis_user/.config/gnome-initial-setup"
    printf "yes\\n" > "/home/$_gis_user/.config/gnome-initial-setup-done"
    printf "yes\\n" > "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
    chown "$_gis_user:$_gis_user" "/home/$_gis_user/.config/gnome-initial-setup-done" "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
    chmod 0644 "/home/$_gis_user/.config/gnome-initial-setup-done" "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
  fi
done
# Suppress GNOME Software Updater popups for non-admin desktop operator user (OS updates managed in OSCAR /health)
if id -u {operator_user} >/dev/null 2>&1; then
  install -d -m 0755 -o {operator_user} -g {operator_user} /home/{operator_user}/.config/autostart
  cat >/home/{operator_user}/.config/autostart/update-notifier.desktop <<\\OSCAR_NO_UPDATENOTIFIER_EOF
[Desktop Entry]
Type=Application
Name=Update Notifier
Hidden=true
X-GNOME-Autostart-enabled=false
OSCAR_NO_UPDATENOTIFIER_EOF
  chown {operator_user}:{operator_user} /home/{operator_user}/.config/autostart/update-notifier.desktop
  chmod 0644 /home/{operator_user}/.config/autostart/update-notifier.desktop
fi
cat >/etc/firefox/policies/policies.json <<\\OSCAR_FIREFOX_POLICIES_EOF
{firefox_policies_str}
OSCAR_FIREFOX_POLICIES_EOF
chmod 0644 /etc/firefox/policies/policies.json
"""
    if "\x27" in desktop_inner:
        raise SystemExit("Internal error: unexpected single quote in desktop late-command body")

    indented_body = "\n".join(("      " + ln if ln else "") for ln in desktop_inner.rstrip("\n").splitlines())
    desktop_late_yaml = (
        "    # Standalone Workstation (Ubuntu Desktop + Local Firefox) provisioning\n"
        "    - |\n"
        "      curtin in-target --target=/target -- bash -euc \x27\n"
        f"{indented_body}\n"
        "      \x27\n"
        "    - curtin in-target --target=/target -- sh -c \"mkdir -p /etc/dconf/profile /etc/dconf/db/local.d && printf \x27user-db:user\\nsystem-db:local\\n\x27 > /etc/dconf/profile/user && printf \\\"[org/gnome/settings-daemon/plugins/power]\\nsleep-inactive-ac-type=\x27nothing\x27\\nsleep-inactive-ac-timeout=0\\n\\n[com/ubuntu/update-notifier]\\nno-show-notifications=true\\n\\\" > /etc/dconf/db/local.d/00-oscar-workstation && chmod 0644 /etc/dconf/profile/user /etc/dconf/db/local.d/00-oscar-workstation && dconf update || true\"\n"
    )
    if not text.endswith("\n"):
        text += "\n"
    text += desktop_late_yaml

out_p = pathlib.Path(out_path)
out_dir = out_p.parent
out_dir.mkdir(parents=True, exist_ok=True)
dfd = os.open(str(out_dir), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
tmp_name = f".user-data-{secrets.token_hex(12)}.tmp"
fd = -1
try:
    fd = os.open(tmp_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
    os.write(fd, text.replace("\r\n", "\n").encode("utf-8"))
    os.fsync(fd)
    os.fchmod(fd, 0o600)
    os.close(fd)
    fd = -1
    os.replace(tmp_name, out_p.name, src_dir_fd=dfd, dst_dir_fd=dfd)
except Exception:
    if fd != -1:
        try: os.close(fd)
        except OSError: pass
    try: os.unlink(tmp_name, dir_fd=dfd)
    except OSError: pass
    raise
finally:
    os.close(dfd)
' "$template_user_data" "$out_file"
}

resolve_default_one_sheet_pdf_path() {
    local host_slug ts target_home base_dir
    host_slug=$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')
    ts=$(date '+%Y%m%d-%H%M%S')
    if [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
        target_home=$(get_user_home "$SUDO_USER" 2>/dev/null || true)
    else
        target_home=${HOME:-}
    fi
    if [[ -n $target_home && -d "$target_home/Desktop" ]]; then
        base_dir="$target_home/Desktop"
    elif [[ -n $target_home && -d "$target_home" ]]; then
        base_dir="$target_home"
    else
        base_dir="$PWD"
    fi
    printf '%s/OSCAR-Install-OneSheet-%s-%s.pdf' "$base_dir" "$host_slug" "$ts"
}

generate_technician_one_sheet_pdf() {
    local pdf_path=$1
    local parent_dir
    parent_dir=$(dirname -- "$pdf_path")
    mkdir -p "$parent_dir"

    # Pass all credentials strictly over fd 3 pipe JSON (never on process argv or env) and write with 0600 permissions.
    (
        umask 077
        python3 - "$pdf_path" 3<&0 <<'PY'
import json
import os
import pathlib
import re
import sys

pdf_out = pathlib.Path(sys.argv[1])
with os.fdopen(3, "r", encoding="utf-8") as _in_fh:
    payload = json.loads(_in_fh.read())


def to_ascii(val):
    if val is None:
        return ""
    s = str(val)
    replacements = {
        "\u2014": "--",
        "\u2013": "-",
        "\u2018": "'",
        "\u2019": "'",
        "\u201c": '"',
        "\u201d": '"',
        "\u2022": "*",
        "\u00a0": " ",
    }
    for k, v in replacements.items():
        s = s.replace(k, v)
    return "".join(ch if 32 <= ord(ch) <= 126 else "?" for ch in s)


def pdf_escape(s):
    s = to_ascii(s)
    return s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")


def wrap_line(text, max_chars, max_lines=3):
    raw_paras = str(text or "").split("\n")
    lines = []
    truncated = False
    for raw_para in raw_paras:
        remaining = to_ascii(raw_para).strip()
        if not remaining:
            continue
        while remaining and len(lines) < max_lines:
            if len(remaining) <= max_chars:
                lines.append(remaining)
                remaining = ""
                break
            split_at = remaining.rfind(" ", 0, max_chars + 1)
            if split_at < max_chars // 3:
                split_at = max_chars
            lines.append(remaining[:split_at].rstrip())
            remaining = remaining[split_at:].lstrip()
        if remaining:
            truncated = True
            break
    if not lines:
        return ["-"]
    if truncated and max_lines > 0:
        last = lines[-1]
        lines[-1] = (last[: max(1, max_chars - 3)].rstrip() + "...")
    return lines


def parse_env_summary(path_str):
    if not path_str or not os.path.isfile(path_str):
        return ""
    kv = {}
    try:
        for raw in pathlib.Path(path_str).read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            kv[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        return ""
    parts = []
    if kv.get("PRIMARY_IP_CIDR"):
        p = f"Primary {kv.get('PRIMARY_NIC', 'NIC1')}: {kv['PRIMARY_IP_CIDR']}"
        if kv.get("PRIMARY_GATEWAY"):
            p += f" (GW {kv['PRIMARY_GATEWAY']})"
        if kv.get("PRIMARY_DNS"):
            p += f" DNS {kv['PRIMARY_DNS']}"
        parts.append(p)
    if kv.get("SENSOR_IP_CIDR"):
        parts.append(f"Sensor {kv.get('SENSOR_NIC', 'NIC2')}: {kv['SENSOR_IP_CIDR']}")
    if kv.get("OSCAR_SITE_HOSTNAME"):
        parts.append(f"Site Host: {kv['OSCAR_SITE_HOSTNAME']}")
    return " | ".join(parts)


def read_backup_key_summary(path_str):
    if not path_str or not os.path.isfile(path_str):
        return ""
    name = os.path.basename(path_str)
    try:
        raw_lines = [ln.strip() for ln in pathlib.Path(path_str).read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip() and not ln.strip().startswith("#")]
    except OSError:
        return f"Staged at /srv/oscar/seed/{name}"
    if len(raw_lines) == 1 and len(raw_lines[0]) <= 128 and all(32 <= ord(c) <= 126 for c in raw_lines[0]):
        return f"{raw_lines[0]}  (file: /srv/oscar/seed/{name})"
    return f"Key file staged at /srv/oscar/seed/{name} ({len(raw_lines)} line(s))"


def fmt_size(path_str):
    if not path_str or not os.path.isfile(path_str):
        return ""
    sz = os.path.getsize(path_str)
    if sz >= 1024 ** 3:
        return f"{sz / (1024 ** 3):.2f} GiB"
    if sz >= 1024 ** 2:
        return f"{sz / (1024 ** 2):.1f} MiB"
    if sz >= 1024:
        return f"{sz / 1024:.1f} KiB"
    return f"{sz} B"


hostname = payload.get("hostname") or "oscar-host"
username = payload.get("username") or "oscaradmin"
install_profile = payload.get("installProfile") or "server"
operator_user = payload.get("operatorUser") or "oscarop"
operator_pw_plain = payload.get("operatorPasswordPlain") or ""
operator_pw_hashed_only = bool(payload.get("operatorPasswordHashedOnly"))
linux_pw_plain = payload.get("linuxPasswordPlain") or ""
linux_pw_hashed_only = bool(payload.get("linuxPasswordHashedOnly"))
req_sudo_pw = bool(payload.get("requireSudoPassword"))
luks_pass = payload.get("luksPassphrase") or ""
ssh_keys_only = bool(payload.get("sshKeysOnly"))
ssh_keys = payload.get("sshKeys") or []
oscar_web_pw_plain = payload.get("oscarWebPasswordPlain") or ""
oscar_web_pw_hashed_only = bool(payload.get("oscarWebPasswordHashedOnly"))
auto_init = bool(payload.get("autoInitOscar"))
iso_path = payload.get("isoPath") or ""
bundle_path = payload.get("bundlePath") or ""
bundle_sha256 = payload.get("bundleSha256") or ""
lanes_file = payload.get("lanesFile") or ""
seed_dir = payload.get("seedDir") or ""
seed_files = payload.get("seedFiles") or []
target_desc = payload.get("targetDesc") or "Removable USB Drive"
generated_utc = payload.get("generatedUtc") or ""
generated_local = payload.get("generatedLocal") or ""
bundled_manuals = payload.get("bundledManuals") or []

# Discover staged seed files, site-network.env, and backup-key.txt
staged_seed_names = []
site_net_path = ""
backup_key_path = ""

def consider_seed_file(full_path, rel_name):
    global site_net_path, backup_key_path
    if rel_name not in staged_seed_names:
        staged_seed_names.append(rel_name)
    lower = os.path.basename(rel_name).lower()
    if lower == "site-network.env" and not site_net_path:
        site_net_path = full_path
    if "backup" in lower and "key" in lower and lower.endswith(".txt") and not backup_key_path:
        backup_key_path = full_path

if seed_dir and os.path.isdir(seed_dir):
    for root, _dirs, files in os.walk(seed_dir):
        for fn in sorted(files):
            fp = os.path.join(root, fn)
            rel = os.path.relpath(fp, seed_dir).replace("\\", "/")
            consider_seed_file(fp, rel)
for sf in seed_files:
    if sf and os.path.isfile(sf):
        consider_seed_file(sf, os.path.basename(sf))
if lanes_file and os.path.isfile(lanes_file):
    consider_seed_file(lanes_file, os.path.basename(lanes_file))
if oscar_web_pw_plain or oscar_web_pw_hashed_only:
    if "oscar-admin-password.txt" not in staged_seed_names:
        staged_seed_names.append("oscar-admin-password.txt (PBKDF2 hash)")
if auto_init:
    if "auto-provision.env" not in staged_seed_names:
        staged_seed_names.append("auto-provision.env")

site_net_summary = parse_env_summary(site_net_path)
backup_key_summary = read_backup_key_summary(backup_key_path)

oscar_version = "OS-Only USB"
if bundle_path:
    m = re.search(r"oscar-([0-9]+\.[0-9]+\.[0-9]+[^\s/\\]*?)-ubuntu", os.path.basename(bundle_path), re.I)
    oscar_version = f"v{m.group(1)}" if m else os.path.basename(bundle_path)

if install_profile == "desktop":
    profile_display = "Ubuntu Desktop + Local Firefox (Standalone Workstation)"
else:
    profile_display = "Ubuntu Server (Headless -- Dedicated Portal)"

if operator_pw_plain:
    operator_login_display = f"User: {operator_user}  |  Pass: {operator_pw_plain}\nNon-sudo, non-docker local browser account"
    operator_login_mono = True
elif operator_pw_hashed_only:
    operator_login_display = f"User: {operator_user}  |  Pass: (pre-hashed)\nNon-sudo, non-docker local browser account"
    operator_login_mono = False
else:
    operator_login_display = f"User: {operator_user}  |  Pass: [Auto-generated 20-char at USB write]\nNon-sudo, non-docker local browser account"
    operator_login_mono = False

if linux_pw_plain:
    linux_pw_display = linux_pw_plain
    linux_pw_mono = True
elif linux_pw_hashed_only:
    linux_pw_display = "[Pre-hashed SHA-512 supplied; plaintext unavailable]"
    linux_pw_mono = False
else:
    linux_pw_display = "[Not provided; random per-USB password generated at USB write]"
    linux_pw_mono = False

if oscar_web_pw_plain:
    oscar_web_display = f"User: admin   |   Pass: {oscar_web_pw_plain}"
    oscar_web_mono = True
elif oscar_web_pw_hashed_only:
    oscar_web_display = "User: admin   |   Pass: [Pre-encoded PBKDF2 hash supplied]"
    oscar_web_mono = False
else:
    oscar_web_display = "User: admin   |   Pass: [Set 14+ char password during first-boot wizard]"
    oscar_web_mono = False

if luks_pass:
    luks_display = f"ENABLED -- Passphrase: {luks_pass}"
    luks_mono = True
else:
    luks_display = "Disabled (unencrypted 100% internal NVMe/SSD LVM)"
    luks_mono = False

ssh_labels = []
for k in ssh_keys[:4]:
    parts = k.strip().split()
    if len(parts) >= 3:
        ssh_labels.append(f"{parts[0]} ({parts[2]})")
    elif len(parts) >= 1:
        ssh_labels.append(f"{parts[0]} (...{parts[-1][-12:]})")
if len(ssh_keys) > 4:
    ssh_labels.append(f"+{len(ssh_keys) - 4} more")
ssh_policy = "SSH keys ONLY (password login disabled)" if ssh_keys_only else "Password + SSH key login allowed"
if ssh_keys:
    ssh_display = f"{ssh_policy} | {len(ssh_keys)} key(s): {', '.join(ssh_labels)}"
else:
    ssh_display = f"{ssh_policy} | No SSH public keys staged"

iso_display = f"{os.path.basename(iso_path)} ({fmt_size(iso_path)})" if iso_path else "Not specified"
if bundle_path:
    bundle_display = f"{os.path.basename(bundle_path)} ({fmt_size(bundle_path)}) -> /srv/oscar/"
else:
    bundle_display = "None (OS-only Ubuntu 24.04 autoinstall USB)"
sha_display = bundle_sha256 if bundle_sha256 else ("Verified during USB write" if bundle_path else "N/A (no offline bundle)")
lanes_display = f"{os.path.basename(lanes_file)} -> /srv/oscar/seed/{os.path.basename(lanes_file)}" if lanes_file else "None pre-staged (configure in OSCAR UI or wizard)"
seeds_display = ", ".join(staged_seed_names) if staged_seed_names else "None"
manuals_display = ", ".join(bundled_manuals) if bundled_manuals else "Included inside offline bundle (/srv/oscar/)"
mode_display = (
    "Turnkey Unattended Auto-Init (oscar-autoprovision.service)"
    if auto_init
    else "Interactive First-Boot Wizard (auto-opens on login, or: sudo oscar-wizard)"
)

# PDF 1.4 Drawing Engine (US Letter: 612 x 792 pt, 36 pt margins => content x=36..576, w=540)
cmds = []
PAGE_W = 612.0
PAGE_H = 792.0
MARGIN_L = 36.0
CONTENT_W = 540.0


def set_fill(r, g, b):
    cmds.append(f"{r:.3f} {g:.3f} {b:.3f} rg")


def set_stroke(r, g, b):
    cmds.append(f"{r:.3f} {g:.3f} {b:.3f} RG")


def rect(x, y, w, h, fill=None, stroke=None, lw=0.6):
    cmds.append("q")
    if stroke:
        cmds.append(f"{lw:.2f} w")
        set_stroke(*stroke)
    if fill:
        set_fill(*fill)
    op = "B" if (fill and stroke) else ("f" if fill else "S")
    cmds.append(f"{x:.2f} {y:.2f} {w:.2f} {h:.2f} re {op}")
    cmds.append("Q")


def line(x1, y1, x2, y2, stroke=(0.80, 0.84, 0.88), lw=0.5):
    cmds.append("q")
    cmds.append(f"{lw:.2f} w")
    set_stroke(*stroke)
    cmds.append(f"{x1:.2f} {y1:.2f} m {x2:.2f} {y2:.2f} l S")
    cmds.append("Q")


def draw_text(x, y, text, font="F1", size=9.0, color=(0.10, 0.14, 0.20)):
    cmds.append("q")
    set_fill(*color)
    cmds.append(f"BT /{font} {size:.1f} Tf 1 0 0 1 {x:.2f} {y:.2f} Tm ({pdf_escape(text)}) Tj ET")
    cmds.append("Q")


# Colors
NAVY = (0.059, 0.153, 0.267)
SLATE = (0.118, 0.227, 0.373)
TEAL = (0.051, 0.580, 0.533)
BADGE_DARK = (0.200, 0.255, 0.333)
AMBER_BG = (0.996, 0.953, 0.780)
AMBER_BORDER = (0.851, 0.467, 0.024)
AMBER_TEXT = (0.573, 0.251, 0.055)
RED_BG = (0.996, 0.929, 0.929)
RED_BORDER = (0.780, 0.145, 0.145)
RED_TEXT = (0.549, 0.090, 0.090)
ROW_ALT = (0.969, 0.980, 0.988)
WHITE = (1.0, 1.0, 1.0)
BORDER = (0.796, 0.835, 0.882)
TEXT_DARK = (0.086, 0.125, 0.184)
TEXT_MUTED = (0.278, 0.333, 0.412)
CODE_BG = (0.945, 0.961, 0.976)

# Top Header Banner
cur_y = 758.0
header_h = 48.0
rect(MARGIN_L, cur_y - header_h, CONTENT_W, header_h, fill=NAVY)
draw_text(MARGIN_L + 12, cur_y - 19, "OSCAR BARE-METAL DEPLOYMENT -- TECHNICIAN ONE-SHEET", font="F2", size=12.5, color=WHITE)
sub_line = f"Target Host: {hostname}   |   OSCAR: {oscar_version}   |   Generated: {generated_utc or generated_local}"
draw_text(MARGIN_L + 12, cur_y - 36, sub_line[:95], font="F1", size=8.5, color=(0.82, 0.87, 0.93))

badge_txt = "TURNKEY AUTO-INIT" if auto_init else "INTERACTIVE WIZARD"
badge_w = 100.0 if auto_init else 106.0
badge_x = MARGIN_L + CONTENT_W - badge_w - 10
rect(badge_x, cur_y - 33, badge_w, 19, fill=(TEAL if auto_init else BADGE_DARK))
draw_text(badge_x + (11.0 if auto_init else 9.0), cur_y - 26.5, badge_txt, font="F2", size=7.8, color=WHITE)
cur_y -= (header_h + 6)

# Security Notice Callout Strip
warn_h = 24.0
rect(MARGIN_L, cur_y - warn_h, CONTENT_W, warn_h, fill=AMBER_BG, stroke=AMBER_BORDER, lw=0.9)
draw_text(MARGIN_L + 8, cur_y - 10.5, "SENSITIVE CREDENTIALS -- PRINT FOR SITE SECURITY BINDER & HANDOVER (LOCAL WORKSTATION COPY ONLY)", font="F2", size=7.6, color=AMBER_TEXT)
draw_text(MARGIN_L + 8, cur_y - 20.0, "This one-sheet is NEVER written to the USB drive. Print now for field setup, then securely delete this PDF after site handover.", font="F1", size=7.4, color=AMBER_TEXT)
cur_y -= (warn_h + 7)


def draw_section_header(title):
    global cur_y
    h = 16.5
    rect(MARGIN_L, cur_y - h, CONTENT_W, h, fill=SLATE)
    draw_text(MARGIN_L + 8, cur_y - 11.5, title, font="F2", size=8.6, color=WHITE)
    cur_y -= h


def draw_kv_table(rows):
    global cur_y
    label_w = 142.0
    val_x = MARGIN_L + label_w + 6.0
    top_y = cur_y
    compact = (install_profile == "desktop")
    row_pad = 3.5 if compact else 4.5
    line_h = 9.4 if compact else 10.2
    min_h = 13.5 if compact else 14.5
    for idx, row in enumerate(rows):
        label, value, is_mono, max_lines = row
        font_name = "F4" if is_mono else "F1"
        font_size = 7.9 if (compact and is_mono) else (8.1 if is_mono else (8.0 if compact else 8.2))
        max_chars = 66 if is_mono else 82
        wrapped = wrap_line(value, max_chars=max_chars, max_lines=max_lines)
        row_h = max(min_h, row_pad + len(wrapped) * line_h)
        bg = ROW_ALT if (idx % 2 == 1) else WHITE
        rect(MARGIN_L, cur_y - row_h, CONTENT_W, row_h, fill=bg)
        line(MARGIN_L, cur_y - row_h, MARGIN_L + CONTENT_W, cur_y - row_h, stroke=BORDER, lw=0.45)
        draw_text(MARGIN_L + 7, cur_y - 9.8, label, font="F2", size=7.9 if compact else 8.0, color=TEXT_MUTED)
        ly = cur_y - 9.8
        for wl in wrapped:
            draw_text(val_x, ly, wl, font=font_name, size=font_size, color=TEXT_DARK)
            ly -= line_h
        cur_y -= row_h
    line(MARGIN_L + label_w, top_y, MARGIN_L + label_w, cur_y, stroke=BORDER, lw=0.5)
    rect(MARGIN_L, cur_y, CONTENT_W, top_y - cur_y, fill=None, stroke=BORDER, lw=0.6)
    cur_y -= (5 if compact else 7)


# Section 1: Credentials & System Identity
draw_section_header("1. SYSTEM IDENTITY, PASSWORDS & PASSPHRASES")
sec1_rows = [
    ("Install Profile", profile_display, False, 1),
    ("Target Hostname / URLs", f"{hostname}  |  https://{hostname}/  |  /admin/", True, 2),
    ("Linux Admin Username", f"{username}   (SSH: ssh {username}@{hostname})", True, 1),
    ("Linux Admin Password", linux_pw_display, linux_pw_mono, 2),
]
if install_profile == "desktop":
    sec1_rows.append(("Local Operator Desktop", operator_login_display, operator_login_mono, 2))
sec1_rows.extend([
    ("Sudo Privilege Policy", "Password required for sudo" if req_sudo_pw else "Passwordless sudo (NOPASSWD enabled)", False, 1),
    ("LUKS2 Disk Encryption", luks_display, luks_mono, 2),
    ("SSH Access & Keys", ssh_display, False, 2),
    ("OSCAR Web Admin Login", oscar_web_display, oscar_web_mono, 2),
    ("Backup Encryption Key", backup_key_summary if backup_key_summary else "Not pre-staged (configure during USB backup setup)", bool(backup_key_summary), 2),
    ("Staged Site Network", site_net_summary if site_net_summary else "Non-blocking DHCP (configure static IP in First-Boot Wizard)", bool(site_net_summary), 2),
])
draw_kv_table(sec1_rows)

# Section 2: Installation Media, Checksums & Pre-Staged Files
draw_section_header("2. INSTALLATION MEDIA, VERIFIED CHECKSUMS & PRE-STAGED FILES")
sec2_rows = [
    ("Target USB / Image", target_desc, False, 1),
    ("Ubuntu Desktop Live ISO" if install_profile == "desktop" else "Ubuntu Live Server ISO", iso_display, False, 1),
    ("OSCAR Offline Bundle", bundle_display, False, 2),
    ("Verified Bundle SHA-256", sha_display, True, 2),
    ("Pre-Staged Lanes/Config", lanes_display, False, 2),
    ("Staged Seed Files", seeds_display, False, 2),
    ("Bundled Manuals / Docs", manuals_display, False, 2),
    ("First-Boot Mode", mode_display, False, 1),
]
draw_kv_table(sec2_rows)

# Section 3: Post-Autoinstall Field Setup Checklist
draw_section_header("3. POST-AUTOINSTALL FIELD SETUP & ACCESS CHECKLIST")
if auto_init:
    step4 = (
        f"4. Verify Turnkey OSCAR: Run 'sudo bash /srv/oscar/oscar-*/oscar.sh status' "
        f"(log: /var/log/oscar-autoprovision.log). Open https://{hostname}/ as 'admin', register site users/Passkeys, "
        f"and upload .pmtiles or site diagram if not pre-staged."
    )
else:
    if install_profile == "desktop":
        step4 = (
            f"4. Run First-Boot Wizard: Sign in as '{username}' and launch 'OSCAR-First-Boot-Setup' on Desktop "
            f"(or run 'sudo oscar-wizard') to install Docker/SSH offline and initialize OSCAR. Operators then sign in as '{operator_user}' and open 'OSCAR Console'."
        )
    else:
        step4 = (
            f"4. Run First-Boot Wizard: The OSCAR Provisioning Wizard auto-launches on first login "
            f"(or run 'sudo oscar-wizard') to optimize host offline, apply static IP, restore a backup, or initialize OSCAR."
        )

checklist_steps = [
    "1. Boot Target Machine: Insert this USB into the target x86-64 machine (no internet needed) and select USB in UEFI Boot Menu.",
    f"2. Complete Unattended Install: Ubuntu ({'Desktop Minimal + Local Firefox' if install_profile == 'desktop' else 'Server'}) installs onto the internal NVMe/SSD (100% LVM; USB drives protected) and stages OSCAR into /srv/oscar/ (verified & unpacked on first boot). Remove USB when prompted and press Enter.",
    f"3. Unlock & Sign In: {'Enter the LUKS2 Boot Passphrase above when prompted. ' if luks_pass else ''}Log in as admin '{username}'{' (daily operators sign in as ' + repr(operator_user) + ')' if install_profile == 'desktop' else ' on console or SSH'}.",
    step4,
    "5. Hardware & Ops Check: Verify Admin Console (/admin/), time sync, and lanes. Power 1-4 TB M.2 NVMe USB backup drives via a mains-powered USB 3.2 Gen 2 hub or 15W USB-C port (USB-NVMe quirks pre-installed).",
    "6. Handover & Cleanup: Record the assigned site IP below, file this printed one-sheet in the site binder, and securely delete the local PDF copy from the staging workstation.",
]

# Measure checklist height dynamically so it always fits comfortably above the footer
panel_top = cur_y
wrapped_steps = [wrap_line(st, max_chars=124, max_lines=3) for st in checklist_steps]
total_step_lines = sum(len(ws) for ws in wrapped_steps)
quick_cmd_h = 26.0
panel_h = 8.0 + total_step_lines * 9.5 + len(wrapped_steps) * 2.5 + quick_cmd_h + 6.0
min_panel_bottom = 94.0
if panel_top - panel_h < min_panel_bottom:
    line_step = 8.6
    step_gap = 1.6
    panel_h = 6.0 + total_step_lines * line_step + len(wrapped_steps) * step_gap + quick_cmd_h + 5.0
else:
    line_step = 9.5
    step_gap = 2.5

rect(MARGIN_L, panel_top - panel_h, CONTENT_W, panel_h, fill=WHITE, stroke=BORDER, lw=0.6)
cy = panel_top - 11.5
for ws in wrapped_steps:
    rect(MARGIN_L + 8, cy - 1.0, 6.5, 6.5, fill=WHITE, stroke=SLATE, lw=0.6)
    for sl in ws:
        draw_text(MARGIN_L + 19, cy, sl, font="F1", size=7.8, color=TEXT_DARK)
        cy -= line_step
    cy -= step_gap

cmd_box_y = panel_top - panel_h + 4.5
rect(MARGIN_L + 6, cmd_box_y, CONTENT_W - 12, quick_cmd_h, fill=CODE_BG, stroke=BORDER, lw=0.5)
draw_text(MARGIN_L + 12, cmd_box_y + 15.5, "Commands:  sudo bash /srv/oscar/oscar-*/oscar.sh status   |   sudo oscar-wizard   |   oscar.sh reset-admin-password", font="F3", size=7.3, color=NAVY)
draw_text(MARGIN_L + 12, cmd_box_y + 5.5, "Paths:     Release: /srv/oscar/   |   Seeds: /srv/oscar/seed/   |   Auto-Init Log: /var/log/oscar-autoprovision.log", font="F3", size=7.3, color=NAVY)

# Section 4: Technician Sign-Off Box (pinned cleanly near bottom margin)
sign_top = min(panel_top - panel_h - 6.0, 86.0)
sign_h = 44.0
sign_y = max(38.0, sign_top - sign_h)
rect(MARGIN_L, sign_y, CONTENT_W, sign_h, fill=ROW_ALT, stroke=BORDER, lw=0.6)
draw_text(MARGIN_L + 8, sign_y + 33.5, "FIELD DEPLOYMENT SIGN-OFF", font="F2", size=7.8, color=SLATE)
draw_text(MARGIN_L + 8, sign_y + 20.5, "Site / Facility: _____________________________________   Assigned IP: _________________________   Date: __________________", font="F1", size=8.0, color=TEXT_DARK)
draw_text(MARGIN_L + 8, sign_y + 7.5, "Technician: __________________________________________   Signature: ___________________________   Binder Ref: ____________", font="F1", size=8.0, color=TEXT_DARK)

# Bottom Micro-Footer (Page 1)
draw_text(MARGIN_L, 24.0, f"OSCAR Bare-Metal Autoinstall USB Creator   |   Host: {hostname}   |   Page 1 of 2 (Turn over for BIOS Checklist & Troubleshooting)   |   Local copy only", font="F1", size=7.0, color=TEXT_MUTED)

stream_bytes = ("\n".join(cmds) + "\n").encode("latin-1")

# Page 2 (Back Side -- Print Double-Sided): Pre-Boot Safe BIOS Checklist & Field Troubleshooting
cmds = []
cur_y = 758.0
p2_header_h = 44.0
rect(MARGIN_L, cur_y - p2_header_h, CONTENT_W, p2_header_h, fill=NAVY)
draw_text(MARGIN_L + 12, cur_y - 18, "OSCAR FIELD REFERENCE -- PRE-BOOT BIOS CHECKLIST & QUICK TROUBLESHOOTING", font="F2", size=11.5, color=WHITE)
p2_sub = f"Target Host: {hostname}   |   OSCAR: {oscar_version}   |   Page 2 of 2 (Back Side -- Site Binder)"
draw_text(MARGIN_L + 12, cur_y - 34, p2_sub[:115], font="F1", size=8.4, color=(0.82, 0.87, 0.93))
cur_y -= (p2_header_h + 7.0)

# Red Safety Guardrail Strip: Settings NOT to Change
red_h = 44.0
rect(MARGIN_L, cur_y - red_h, CONTENT_W, red_h, fill=RED_BG, stroke=RED_BORDER, lw=1.0)
draw_text(MARGIN_L + 8, cur_y - 11.5, "DO NOT CHANGE THESE BIOS / UEFI SETTINGS (RISK OF MAKING COMPUTER UNBOOTABLE)", font="F2", size=8.0, color=RED_TEXT)
draw_text(MARGIN_L + 8, cur_y - 22.5, "1) NEVER switch Boot Mode from UEFI to Legacy / CSM.   2) NEVER clear Secure Boot Platform Keys (PK) or enter Custom Key Mode.", font="F1", size=7.5, color=RED_TEXT)
draw_text(MARGIN_L + 8, cur_y - 33.0, "3) NEVER clear TPM keys while Windows BitLocker is active without a recovery key.   4) NEVER change CPU voltage or RAM overclocking.", font="F1", size=7.5, color=RED_TEXT)
cur_y -= (red_h + 8.0)

draw_section_header("4. PRE-BOOT BIOS / UEFI CHECKLIST (SAFE & REVERSIBLE SETTINGS ONLY)")
bios_steps = [
    "UEFI Secure Boot -- Keep ENABLED: Ubuntu 26.04 / 24.04 LTS uses a Microsoft-signed UEFI shim; do not disable Secure Boot.",
    "USB Boot & One-Time Boot Menu -- Enable USB Boot if disabled, then press the vendor Boot Menu key at power-on (Dell/Lenovo: F12, HP: F9, ASUS: F8/Esc, Supermicro/Intel: F11) and choose UEFI: <USB Drive>.",
    "Storage Controller (ONLY if Ubuntu reports 'No disk found') -- Some Dell/HP/ASUS PCs ship set to Intel VMD or RAID On, hiding the NVMe SSD from Linux. Switch strictly to AHCI / NVMe (reversible), save, and reboot USB.",
    "Windows Fast Startup & Existing BitLocker -- Fully shut down Windows (Shift + Shut Down) before booting USB. Existing BitLocker on an old Windows drive does not block a fresh OSCAR wipe-and-install once the SSD is visible.",
    "Wired Ethernet for Air-Gapped Installs -- Connect wired Gigabit Ethernet (inbox Linux drivers). Avoid exotic Wi-Fi 7 or unverified USB-Ethernet dongles during air-gapped provisioning.",
    "Unplug Extra External Drives -- Disconnect backup or data USB drives before booting the installer USB so only the internal target NVMe/SSD and installer USB are attached.",
]
bios_wrapped = [wrap_line(s, max_chars=120, max_lines=3) for s in bios_steps]
bios_lines = sum(len(ws) for ws in bios_wrapped)
bios_line_step = 9.4
bios_gap = 3.0
bios_panel_h = 10.0 + bios_lines * bios_line_step + len(bios_wrapped) * bios_gap + 4.0
rect(MARGIN_L, cur_y - bios_panel_h, CONTENT_W, bios_panel_h, fill=WHITE, stroke=BORDER, lw=0.6)
by = cur_y - 12.0
for ws in bios_wrapped:
    rect(MARGIN_L + 8, by - 1.0, 6.2, 6.2, fill=WHITE, stroke=SLATE, lw=0.6)
    for sl in ws:
        draw_text(MARGIN_L + 19, by, sl, font="F1", size=7.8, color=TEXT_DARK)
        by -= bios_line_step
    by -= bios_gap
cur_y -= (bios_panel_h + 9.0)

draw_section_header("5. FIELD INSTALL, NETWORK/TLS, CAMERA & DETECTOR QUICK TROUBLESHOOTING")
t_rows = [
    ("Installer reports 'No disk found'", "Enter BIOS -> Storage Controller -> change Intel VMD / RAID On to AHCI / NVMe (keep UEFI + Secure Boot ON), save, and reboot USB."),
    ("USB copy warning / slow USB stick", "Fail-soft staging still completes Ubuntu OS. After reboot, re-insert USB, sign in as admin, run 'sudo oscar-wizard', and check /var/log/oscar-media-stage.log."),
    ("Browser TLS warning (:443 / :8444)", "Desktop: open OSCAR Console in Firefox (auto-trusts tls/local-ca.crt). Chrome or other LAN PCs: open /health?tab=infrastructure -> Download Local Root CA and import once."),
    ("Server LAN IP changed (DHCP / move)", "If UI is reachable: /health?tab=infrastructure -> TLS Certificate -> enter new IP SAN -> Refresh TLS (~3s). To change the host OS NIC IP itself: sudo bash oscar.sh apply-site-network."),
    ("Camera blank / 'Preparing live video'", "OSCAR requires H.264 (codec_name=h264). If a camera defaults to H.265/HEVC, switch Primary Stream (and optional Substream) to H.264, 15 fps, 1-2s keyframe interval in camera UI."),
    ("RS-350 / Aspect / Kromek / Phone offline", "Confirm static IP & port reachability from the server (Rapiscan :1600, Aspect Modbus :502, RS-350 TCP/HTTP, OSCAR-MIKE mobile-ingest account) and inspect /admin/ + /health."),
    ("USB NVMe backup drive disconnects", "Power 1-4 TB M.2 NVMe enclosures through a mains-powered USB 3.2 Gen 2 hub or 15W USB-C port (avoid unpowered front USB 2.0). Verify under /usb-backups."),
    ("Windows WSL 2 disk / Support Bundle", "On Windows 11, reclaim WSL 2 space in-browser via /health?tab=infrastructure -> Compact WSL 2 VHDX (type COMPACT). Export a redacted Support Bundle anytime from Help (?) or /health."),
]
t_label_w = 152.0
t_val_x = MARGIN_L + t_label_w + 6.0
t_top_y = cur_y
for idx, (sym, fix) in enumerate(t_rows):
    sym_lines = wrap_line(sym, max_chars=29, max_lines=2)
    fix_lines = wrap_line(fix, max_chars=84, max_lines=3)
    n_lines = max(len(sym_lines), len(fix_lines))
    row_h = max(16.0, 6.0 + n_lines * 9.3)
    bg = ROW_ALT if (idx % 2 == 1) else WHITE
    rect(MARGIN_L, cur_y - row_h, CONTENT_W, row_h, fill=bg)
    line(MARGIN_L, cur_y - row_h, MARGIN_L + CONTENT_W, cur_y - row_h, stroke=BORDER, lw=0.45)
    sy = cur_y - 10.0
    for sl in sym_lines:
        draw_text(MARGIN_L + 7, sy, sl, font="F2", size=7.6, color=TEXT_MUTED)
        sy -= 9.3
    fy = cur_y - 10.0
    for fl in fix_lines:
        draw_text(t_val_x, fy, fl, font="F1", size=7.8, color=TEXT_DARK)
        fy -= 9.3
    cur_y -= row_h
line(MARGIN_L + t_label_w, t_top_y, MARGIN_L + t_label_w, cur_y, stroke=BORDER, lw=0.5)
rect(MARGIN_L, cur_y, CONTENT_W, t_top_y - cur_y, fill=None, stroke=BORDER, lw=0.6)
cur_y -= 10.0

draw_section_header("6. FIELD DIAGNOSTIC & RECOVERY COMMAND REFERENCE (RUN ON HOST CONSOLE / SSH)")
diag_box_h = 66.0
rect(MARGIN_L, cur_y - diag_box_h, CONTENT_W, diag_box_h, fill=CODE_BG, stroke=BORDER, lw=0.6)
draw_text(MARGIN_L + 10, cur_y - 12.5, "Host & Stack Check:  sudo bash /srv/oscar/oscar-*/oscar.sh host-check   |   sudo bash /srv/oscar/oscar-*/oscar.sh status", font="F3", size=7.2, color=NAVY)
draw_text(MARGIN_L + 10, cur_y - 24.0, "Network & TLS:       sudo bash /srv/oscar/oscar-*/oscar.sh apply-site-network   |   oscar.sh refresh-tls --tls-san <IP>", font="F3", size=7.2, color=NAVY)
draw_text(MARGIN_L + 10, cur_y - 35.5, "Camera Codec Check:  ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height rtsp://<CAM_IP>/...", font="F3", size=7.2, color=NAVY)
draw_text(MARGIN_L + 10, cur_y - 47.0, "Install Logs:        /var/log/oscar-media-stage.log   |   /var/log/oscar-autoprovision.log   |   sudo oscar-wizard", font="F3", size=7.2, color=NAVY)
draw_text(MARGIN_L + 10, cur_y - 58.5, "Support Bundle:      sudo bash /srv/oscar/oscar-*/oscar.sh support-bundle   (or Help (?) / /health in browser)", font="F3", size=7.2, color=NAVY)

# Page 2 Bottom Micro-Footer
draw_text(MARGIN_L, 24.0, f"OSCAR Bare-Metal Autoinstall USB Creator   |   Host: {hostname}   |   Page 2 of 2 (Back: BIOS & Troubleshooting)   |   In-App Help (?) & docs/TROUBLESHOOTING_GUIDE.md", font="F1", size=7.0, color=TEXT_MUTED)

p2_stream_bytes = ("\n".join(cmds) + "\n").encode("latin-1")

# Assemble valid 2-page PDF 1.4 with exact xref offsets
objects = [
    b"<< /Type /Catalog /Pages 2 0 R >>",
    b"<< /Type /Pages /Kids [3 0 R 9 0 R] /Count 2 >>",
    f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {PAGE_W:.0f} {PAGE_H:.0f}] /Resources << /Font << /F1 4 0 R /F2 5 0 R /F3 6 0 R /F4 7 0 R >> >> /Contents 8 0 R >>".encode("ascii"),
    b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>",
    b"<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
    b"<< /Type /Font /Subtype /Type1 /BaseFont /Courier-Bold /Encoding /WinAnsiEncoding >>",
    f"<< /Length {len(stream_bytes)} >>\nstream\n".encode("ascii") + stream_bytes + b"endstream",
    f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {PAGE_W:.0f} {PAGE_H:.0f}] /Resources << /Font << /F1 4 0 R /F2 5 0 R /F3 6 0 R /F4 7 0 R >> >> /Contents 10 0 R >>".encode("ascii"),
    f"<< /Length {len(p2_stream_bytes)} >>\nstream\n".encode("ascii") + p2_stream_bytes + b"endstream",
]

out = bytearray()
out.extend(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
offsets = [0]
for idx, obj in enumerate(objects, start=1):
    offsets.append(len(out))
    out.extend(f"{idx} 0 obj\n".encode("ascii"))
    out.extend(obj)
    out.extend(b"\nendobj\n")

xref_pos = len(out)
out.extend(f"xref\n0 {len(objects) + 1}\n".encode("ascii"))
out.extend(b"0000000000 65535 f \n")
for off in offsets[1:]:
    out.extend(f"{off:010d} 00000 n \n".encode("ascii"))
out.extend(f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode("ascii"))

# M-4: Write PDF via O_NOFOLLOW | O_CREAT | O_EXCL + fchmod/fchown + atomic replace
# so running under sudo can never follow a symlink planted on the user's Desktop.
import pwd, secrets as _secrets
pdf_parent = pdf_out.parent
pdf_parent.mkdir(parents=True, exist_ok=True)
dfd = os.open(str(pdf_parent), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
tmp_pdf = f".oscar-onesheet-{_secrets.token_hex(12)}.tmp"
fd = -1
try:
    fd = os.open(tmp_pdf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
    os.write(fd, bytes(out))
    os.fsync(fd)
    os.fchmod(fd, 0o600)
    sudo_user = os.environ.get("SUDO_USER", "")
    if os.geteuid() == 0 and sudo_user and sudo_user != "root":
        try:
            pw_ent = pwd.getpwnam(sudo_user)
            os.fchown(fd, pw_ent.pw_uid, pw_ent.pw_gid)
        except KeyError:
            pass
    os.close(fd)
    fd = -1
    os.replace(tmp_pdf, pdf_out.name, src_dir_fd=dfd, dst_dir_fd=dfd)
except Exception:
    if fd != -1:
        try:
            os.close(fd)
        except OSError:
            pass
    try:
        os.unlink(tmp_pdf, dir_fd=dfd)
    except OSError:
        pass
    raise
finally:
    os.close(dfd)
PY
    )
}

emit_one_sheet_pdf_from_state() {
    local pdf_path=$1
    local target_desc_val=$2
    local bundle_sha_val=$3
    shift 3
    local -a manuals_list=("$@")
    local gen_utc gen_local
    gen_utc=$(date -u '+%Y-%m-%d %H:%M UTC')
    gen_local=$(date '+%Y-%m-%d %H:%M %Z')

    local -a kv_stream=(
        "hostname" "$hostname_val"
        "username" "$username_val"
        "installProfile" "$install_profile"
        "operatorUser" "$operator_user_val"
        "operatorPasswordPlain" "$operator_pw_for_sheet"
        "operatorPasswordHashedOnly" "$([[ -n $operator_password_hash && -z $operator_pw_for_sheet ]] && echo true || echo false)"
        "linuxPasswordPlain" "$linux_pw_for_sheet"
        "linuxPasswordHashedOnly" "$([[ -n $password_hash && -z $linux_pw_for_sheet ]] && echo true || echo false)"
        "requireSudoPassword" "$($require_sudo_password && echo true || echo false)"
        "luksPassphrase" "$luks_passphrase"
        "sshKeysOnly" "$($ssh_keys_only && echo true || echo false)"
        "oscarWebPasswordPlain" "$oscar_web_pw_for_sheet"
        "oscarWebPasswordHashedOnly" "$([[ -n $oscar_admin_pw_hash && -z $oscar_web_pw_for_sheet ]] && echo true || echo false)"
        "autoInitOscar" "$($auto_init_oscar && echo true || echo false)"
        "isoPath" "$iso_path"
        "bundlePath" "$offline_bundle"
        "bundleSha256" "$bundle_sha_val"
        "lanesFile" "$lanes_file"
        "seedDir" "$seed_dir"
        "targetDesc" "$target_desc_val"
        "generatedUtc" "$gen_utc"
        "generatedLocal" "$gen_local"
    )
    local item
    for item in "${ssh_keys[@]+"${ssh_keys[@]}"}"; do
        kv_stream+=("sshKeys[]" "$item")
    done
    for item in "${seed_files[@]+"${seed_files[@]}"}"; do
        kv_stream+=("seedFiles[]" "$item")
    done
    for item in "${manuals_list[@]+"${manuals_list[@]}"}"; do
        kv_stream+=("bundledManuals[]" "$item")
    done

    printf '%s\0' "${kv_stream[@]}" | python3 -c '
import json, sys
raw = sys.stdin.buffer.read().split(b"\x00")
if raw and raw[-1] == b"":
    raw.pop()
obj = {"sshKeys": [], "seedFiles": [], "bundledManuals": []}
bool_keys = {"operatorPasswordHashedOnly", "linuxPasswordHashedOnly", "requireSudoPassword", "sshKeysOnly", "oscarWebPasswordHashedOnly", "autoInitOscar"}
for i in range(0, len(raw) - 1, 2):
    k = raw[i].decode("utf-8", "replace")
    v = raw[i + 1].decode("utf-8", "replace")
    if k.endswith("[]"):
        obj.setdefault(k[:-2], []).append(v)
    elif k in bool_keys:
        obj[k] = (v == "true")
    else:
        obj[k] = v
sys.stdout.write(json.dumps(obj))
' | generate_technician_one_sheet_pdf "$pdf_path"
}

want_gui=false
want_legacy_gui=false
want_tui=false
want_download=false
ubuntu_version_val='26.04'
target_lang_val='en'
keyboard_layout_val='us'
timezone_val='UTC'
handover_html_path=''
no_handover_html=false
list_only=false
install_profile='server'
profile_explicit=false
iso_path=''
offline_bundle=''
target_device=''
output_image=''
output_image_size_gib=12
output_image_size_explicit=false
hostname_val='oscar-host'
hostname_explicit=false
username_val='oscaradmin'
username_explicit=false
password_hash=''
password_file=''
linux_pw_for_sheet=''
operator_user_val='oscarop'
operator_user_explicit=false
operator_password_file=''
operator_password_hash=''
operator_pw_for_sheet=''
luks_passphrase_file=''
luks_passphrase=''
require_sudo_password=false
sudo_explicit=false
ssh_keys_only=false
ssh_keys_only_explicit=false
render_user_data_only=''
render_one_sheet_pdf_only=''
patch_grub_cfg_only=''
one_sheet_pdf_path=''
no_one_sheet_pdf=false
confirm_token=''
oscar_admin_pw_plain=''
oscar_admin_pw_file=''
oscar_admin_pw_hash=''
oscar_web_pw_for_sheet=''
lanes_file=''
auto_init_oscar=false
auto_init_explicit=false
seed_dir=''
declare -a ssh_key_files=()
declare -a seed_files=()
wifi_ssid=''
wifi_password_file=''
wifi_security='wpa2-psk'
wifi_country='US'
wifi_hidden=false
wifi_seed_tmp=''

while (($# > 0)); do
    case "$1" in
        --gui) want_gui=true; shift ;;
        --legacy-gui) want_gui=true; want_legacy_gui=true; shift ;;
        --tui) want_tui=true; shift ;;
        --download) want_download=true; shift ;;
        --ubuntu-version) ubuntu_version_val=${2:?missing --ubuntu-version}; shift 2 ;;
        --target-lang|--lang) target_lang_val=${2:?missing --target-lang}; shift 2 ;;
        --keyboard) keyboard_layout_val=${2:?missing --keyboard}; shift 2 ;;
        --timezone) timezone_val=${2:?missing --timezone}; shift 2 ;;
        --handover-html) handover_html_path=${2:?missing --handover-html}; shift 2 ;;
        --no-handover-html) no_handover_html=true; shift ;;
        --list-drives) list_only=true; shift ;;
        --profile) install_profile=${2:?missing --profile}; profile_explicit=true; shift 2 ;;
        --iso) iso_path=${2:?missing --iso}; shift 2 ;;
        --offline-bundle) offline_bundle=${2:?missing --offline-bundle}; shift 2 ;;
        --device) target_device=${2:?missing --device}; shift 2 ;;
        --output-image) output_image=${2:?missing --output-image}; shift 2 ;;
        --image-size-gib) output_image_size_gib=${2:?missing --image-size-gib}; output_image_size_explicit=true; shift 2 ;;
        --hostname) hostname_val=${2:?missing --hostname}; hostname_explicit=true; shift 2 ;;
        --username) username_val=${2:?missing --username}; username_explicit=true; shift 2 ;;
        --password-hash) password_hash=${2:?missing --password-hash}; shift 2 ;;
        --password-file) password_file=${2:?missing --password-file}; shift 2 ;;
        --operator-user) operator_user_val=${2:?missing --operator-user}; operator_user_explicit=true; shift 2 ;;
        --operator-password-file) operator_password_file=${2:?missing --operator-password-file}; shift 2 ;;
        --operator-password-hash) operator_password_hash=${2:?missing --operator-password-hash}; shift 2 ;;
        --luks-passphrase-file) luks_passphrase_file=${2:?missing --luks-passphrase-file}; shift 2 ;;
        --require-sudo-password) require_sudo_password=true; sudo_explicit=true; shift ;;
        --ssh-keys-only) ssh_keys_only=true; ssh_keys_only_explicit=true; shift ;;
        --oscar-admin-password) oscar_admin_pw_plain=${2:?missing --oscar-admin-password}; shift 2 ;;
        --oscar-admin-password-file) oscar_admin_pw_file=${2:?missing --oscar-admin-password-file}; shift 2 ;;
        --oscar-admin-password-hash) oscar_admin_pw_hash=${2:?missing --oscar-admin-password-hash}; shift 2 ;;
        --lanes-file) lanes_file=${2:?missing --lanes-file}; shift 2 ;;
        --auto-init-oscar) auto_init_oscar=true; auto_init_explicit=true; shift ;;
        --render-user-data-only) render_user_data_only=${2:?missing --render-user-data-only}; shift 2 ;;
        --render-one-sheet-pdf-only) render_one_sheet_pdf_only=${2:?missing --render-one-sheet-pdf-only}; shift 2 ;;
        --patch-grub-cfg-only) patch_grub_cfg_only=${2:?missing --patch-grub-cfg-only}; shift 2 ;;
        --one-sheet-pdf) one_sheet_pdf_path=${2:?missing --one-sheet-pdf}; shift 2 ;;
        --no-one-sheet-pdf) no_one_sheet_pdf=true; shift ;;
        --ssh-key-file) ssh_key_files+=("${2:?missing --ssh-key-file}"); shift 2 ;;
        --seed-dir) seed_dir=${2:?missing --seed-dir}; shift 2 ;;
        --seed-file) seed_files+=("${2:?missing --seed-file}"); shift 2 ;;
        --wifi-ssid) wifi_ssid=${2:?missing --wifi-ssid}; shift 2 ;;
        --wifi-password-file) wifi_password_file=${2:?missing --wifi-password-file}; shift 2 ;;
        --wifi-security) wifi_security=${2:?missing --wifi-security}; shift 2 ;;
        --wifi-country) wifi_country=${2:?missing --wifi-country}; shift 2 ;;
        --wifi-hidden) wifi_hidden=true; shift ;;
        --confirm) confirm_token=${2:?missing --confirm}; shift 2 ;;
        -h|--help|help) usage; exit 0 ;;
        *) fail "Unknown option: $1 (run with --help for usage)" ;;
    esac
done

[[ $install_profile == server || $install_profile == desktop ]] || fail "Invalid --profile: '$install_profile' (must be 'server' or 'desktop')."
[[ $ubuntu_version_val == 26.04 || $ubuntu_version_val == 24.04 ]] || fail "Invalid --ubuntu-version: '$ubuntu_version_val' (must be '26.04' or '24.04')."
[[ $target_lang_val =~ ^(en|es|fr|el|zh|hi|ar|bn|pt|ru|ur)$ ]] || fail "Invalid --target-lang: '$target_lang_val'."
[[ $keyboard_layout_val =~ ^[a-z0-9_-]{1,16}$ ]] || fail "Invalid --keyboard layout: '$keyboard_layout_val'."
[[ $timezone_val =~ ^[A-Za-z0-9_/+.-]{1,64}$ ]] || fail "Invalid --timezone: '$timezone_val'."

if $want_gui && ! $want_legacy_gui && ! $want_tui && [[ -f "$ubuntu_dir/oscar-installer-server.py" && -f "$ubuntu_dir/installer-ui/index.html" ]]; then
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import sys; assert sys.version_info >= (3, 8)' >/dev/null 2>&1; then
        exec python3 "$ubuntu_dir/oscar-installer-server.py"
    fi
fi

if $want_download && [[ -f "$template_installer_lib" ]]; then
    if [[ -z $iso_path ]]; then
        info "Auto-downloading and verifying Ubuntu ${ubuntu_version_val} LTS (${install_profile}) ISO..."
        iso_json=$(python3 "$template_installer_lib" download-ubuntu --series "$ubuntu_version_val" --profile "$install_profile")
        iso_path=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["path"])' "$iso_json")
    fi
    if [[ -z $offline_bundle ]]; then
        info "Auto-downloading and verifying signed OSCAR offline bundle (Ed25519 + SHA-256)..."
        osc_json=$(python3 "$template_installer_lib" download-oscar --kind offline-full)
        offline_bundle=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["path"])' "$osc_json")
    fi
fi

validate_desktop_operator_user() {
    valid_linux_username "$operator_user_val" || fail "Invalid --operator-user: $operator_user_val"
    [[ $operator_user_val != root ]] || fail "Invalid --operator-user: 'root' is forbidden."
    [[ $operator_user_val != "$username_val" ]] || fail "--operator-user ($operator_user_val) cannot equal the Linux admin --username ($username_val)."
}

if [[ -n $patch_grub_cfg_only ]]; then
    patch_grub_cfg_for_autoinstall "$patch_grub_cfg_only"
    exit 0
fi

if [[ -n $operator_password_file && -n $operator_password_hash ]]; then
    fail "Specify either --operator-password-file or --operator-password-hash, not both."
fi
if [[ -n $operator_password_file ]]; then
    op_pw_from_file=$(read_single_line_password_file "$operator_password_file" "Local operator desktop password" 10)
    operator_password_hash=$(hash_password_sha512 "$op_pw_from_file")
    if ! $no_one_sheet_pdf; then
        operator_pw_for_sheet=$op_pw_from_file
    fi
    unset op_pw_from_file
elif [[ -n $operator_password_hash ]]; then
    valid_sha512_crypt_hash "$operator_password_hash" || fail "--operator-password-hash must be a valid SHA-512 (\$6\$) crypt hash."
fi
if $operator_user_explicit && [[ $install_profile == server ]]; then
    valid_linux_username "$operator_user_val" || fail "Invalid --operator-user: $operator_user_val"
    [[ $operator_user_val != root ]] || fail "Invalid --operator-user: 'root' is forbidden."
fi

if [[ -n $luks_passphrase_file ]]; then
    [[ -f $luks_passphrase_file ]] || fail "LUKS passphrase file not found: $luks_passphrase_file"
    IFS= read -r luks_passphrase <"$luks_passphrase_file" || true
    luks_passphrase=${luks_passphrase%$'\r'}
    ((${#luks_passphrase} >= 12)) || fail "LUKS full-disk encryption passphrase must contain at least 12 characters."
fi

if [[ -n $password_file ]]; then
    [[ -f $password_file ]] || fail "Password file not found: $password_file"
    IFS= read -r pw_from_file <"$password_file" || true
    pw_from_file=${pw_from_file%$'\r'}
    [[ -n $pw_from_file ]] || fail "Password file is empty: $password_file"
    password_hash=$(hash_linux_password "$pw_from_file")
    if ! $no_one_sheet_pdf; then
        linux_pw_for_sheet=$pw_from_file
    fi
    unset pw_from_file
fi

if [[ -n $oscar_admin_pw_file ]]; then
    [[ -f $oscar_admin_pw_file ]] || fail "OSCAR admin password file not found: $oscar_admin_pw_file"
    IFS= read -r opw_from_file <"$oscar_admin_pw_file" || true
    opw_from_file=${opw_from_file%$'\r'}
    [[ -n $opw_from_file ]] || fail "OSCAR admin password file is empty: $oscar_admin_pw_file"
    if [[ $opw_from_file == '# PBKDF2_PREENCODED:'* ]]; then
        oscar_admin_pw_hash=$opw_from_file
    elif [[ $opw_from_file == PBKDF2WithHmacSHA256:* || $opw_from_file == PBKDF2WithHmacSHA1:* ]]; then
        oscar_admin_pw_hash="# PBKDF2_PREENCODED:$opw_from_file"
    else
        oscar_admin_pw_hash=$(hash_oscar_pbkdf2_password "$opw_from_file")
        if ! $no_one_sheet_pdf; then
            oscar_web_pw_for_sheet=$opw_from_file
        fi
    fi
    unset opw_from_file
elif [[ -n $oscar_admin_pw_plain ]]; then
    warn "--oscar-admin-password exposes plaintext on process argv; prefer --oscar-admin-password-file."
    oscar_admin_pw_hash=$(hash_oscar_pbkdf2_password "$oscar_admin_pw_plain")
    if ! $no_one_sheet_pdf; then
        oscar_web_pw_for_sheet=$oscar_admin_pw_plain
    fi
    unset oscar_admin_pw_plain
elif [[ -n $oscar_admin_pw_hash && $oscar_admin_pw_hash != '# PBKDF2_PREENCODED:'* ]]; then
    [[ $oscar_admin_pw_hash == PBKDF2WithHmacSHA256:* || $oscar_admin_pw_hash == PBKDF2WithHmacSHA1:* ]] || fail "--oscar-admin-password-hash must start with PBKDF2WithHmacSHA256:, PBKDF2WithHmacSHA1:, or '# PBKDF2_PREENCODED:'."
    oscar_admin_pw_hash="# PBKDF2_PREENCODED:$oscar_admin_pw_hash"
fi

if [[ -n $lanes_file ]]; then
    [[ -f $lanes_file ]] || fail "Pre-configured lanes file not found: $lanes_file"
    lanes_file_lower=$(printf '%s' "$lanes_file" | tr '[:upper:]' '[:lower:]')
    case "$lanes_file_lower" in
        *.csv|*.json) ;;
        *) fail "--lanes-file must be a .csv lane spreadsheet or .json SensorHub/OSCAR configuration: $lanes_file" ;;
    esac
fi

if [[ -n $render_one_sheet_pdf_only ]]; then
    [[ $hostname_val =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || fail "Invalid --hostname: $hostname_val"
    valid_linux_username "$username_val" || fail "Invalid Linux --username: $username_val"
    if [[ $install_profile == desktop ]]; then
        validate_desktop_operator_user
    fi
    declare -a ssh_keys=()
    for kf in "${ssh_key_files[@]+"${ssh_key_files[@]}"}"; do
        [[ -f $kf ]] || fail "SSH public key file not found: $kf"
        while IFS= read -r line; do
            line=${line%$'\r'}
            [[ -n $line && $line != \#* ]] && ssh_keys+=("$line")
        done <"$kf"
    done
    preview_sha=""
    if [[ -n $offline_bundle && -f $offline_bundle ]]; then
        preview_sha=$(sha256_file "$offline_bundle")
    fi
    emit_one_sheet_pdf_from_state "$render_one_sheet_pdf_only" "${target_device:-${output_image:-Preview / Dry-Run}}" "$preview_sha"
    unset linux_pw_for_sheet operator_pw_for_sheet oscar_web_pw_for_sheet luks_passphrase
    exit 0
fi

if [[ -n $render_user_data_only ]]; then
    [[ $hostname_val =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || fail "Invalid --hostname: $hostname_val"
    valid_linux_username "$username_val" || fail "Invalid Linux --username: $username_val"
    if [[ $install_profile == desktop ]]; then
        validate_desktop_operator_user
    fi
    declare -a render_keys=()
    for kf in "${ssh_key_files[@]+"${ssh_key_files[@]}"}"; do
        [[ -f $kf ]] || fail "SSH public key file not found: $kf"
        while IFS= read -r line; do
            line=${line%$'\r'}
            [[ -n $line && $line != \#* ]] && render_keys+=("$line")
        done <"$kf"
    done
    if $ssh_keys_only && ((${#render_keys[@]} == 0)); then
        fail "--ssh-keys-only requires at least one --ssh-key-file so you cannot lock yourself out of SSH."
    fi
    if [[ -z $password_hash ]]; then
        gen_render_pw=$(generate_random_usb_password)
        password_hash=$(hash_password_sha512 "$gen_render_pw")
        unset gen_render_pw
    fi
    if [[ $install_profile == desktop && -z $operator_password_hash ]]; then
        gen_render_op_pw=$(generate_random_operator_password)
        operator_password_hash=$(hash_password_sha512 "$gen_render_op_pw")
        unset gen_render_op_pw
    fi
    render_custom_user_data "$render_user_data_only" "$hostname_val" "$username_val" "$password_hash" "$luks_passphrase" "$require_sudo_password" "$ssh_keys_only" "$install_profile" "$operator_user_val" "$operator_password_hash" "${render_keys[@]+"${render_keys[@]}"}"
    exit 0
fi

if $list_only; then
    printf 'Protected OS / OSCAR / backup disks (NEVER touched): %s\n\n' "$(protected_disk_names | tr '\n' ' ')"
    printf 'DEVICE\tSIZE\tMODEL\tSERIAL\n'
    list_candidate_usb_disks || true
    exit 0
fi

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    if $want_gui && command -v pkexec >/dev/null 2>&1 && [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
        exec pkexec env DISPLAY="${DISPLAY:-}" WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" XAUTHORITY="${XAUTHORITY:-}" SUDO_USER="${USER:-}" bash "$ubuntu_dir/create-autoinstall-usb.sh" --gui
    fi
    fail "Run with sudo: sudo bash create-autoinstall-usb.sh (or pass --gui on Ubuntu Desktop)"
fi

[[ $hostname_val =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || fail "Invalid --hostname: $hostname_val"
[[ $username_val =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || fail "Invalid Linux --username: $username_val"

if [[ $host_os == Darwin ]]; then
    for req_cmd in diskutil mount_cd9660 python3 shasum; do
        command -v "$req_cmd" >/dev/null 2>&1 || fail "Required macOS system tool '$req_cmd' is missing."
    done
    if ! diskutil image attach -h >/dev/null 2>&1 && ! command -v hdiutil >/dev/null 2>&1; then
        fail "Required macOS image-attach tool ('diskutil image attach' or 'hdiutil') is missing."
    fi
else
    for req_cmd in dd sgdisk mkfs.vfat python3 sha256sum; do
        command -v "$req_cmd" >/dev/null 2>&1 || fail "Required tool '$req_cmd' is missing (apt-get install -y gdisk dosfstools python3)."
    done
fi

has_zenity=false
if $want_gui && ! $want_tui && command -v zenity >/dev/null 2>&1 && [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
    has_zenity=true
fi

has_tui=false
saved_printk_level=''
if ! $has_zenity && [[ -t 0 && -t 1 ]] && command -v whiptail >/dev/null 2>&1 && [[ ${TERM:-dumb} != dumb ]]; then
    has_tui=true
    if [[ -r /proc/sys/kernel/printk && -w /proc/sys/kernel/printk ]]; then
        saved_printk_level=$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null || true)
        dmesg --console-off 2>/dev/null || printf '1\n' >/proc/sys/kernel/printk 2>/dev/null || true
    fi
fi

find_default_iso() {
    local profile=${1:-$install_profile}
    local iso_flavor='live-server'
    [[ $profile == desktop ]] && iso_flavor='desktop'
    local cand ver
    for ver in 26.04 24.04; do
        for cand in \
            "$PWD"/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            "$ubuntu_dir"/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            "$(dirname "$release_dir")"/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            "${SUDO_USER:+/home/$SUDO_USER/Downloads}"/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            "${SUDO_USER:+/Users/$SUDO_USER/Downloads}"/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            "${HOME:-}/Downloads"/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            /srv/oscar/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            /tmp/*/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso \
            /tmp/ubuntu-"$ver"*-"$iso_flavor"-amd64.iso; do
            if [[ -f $cand ]]; then printf '%s' "$cand"; return 0; fi
        done
    done
}

find_default_bundle() {
    local cand
    for cand in \
        "$PWD"/oscar-*-ubuntu-x86_64-offline-full.zip \
        "$ubuntu_dir"/oscar-*-ubuntu-x86_64-offline-full.zip \
        "$(dirname "$release_dir")"/oscar-*-ubuntu-x86_64-offline-full.zip \
        "${SUDO_USER:+/home/$SUDO_USER/Downloads}"/oscar-*-ubuntu-x86_64-offline-full.zip \
        "${SUDO_USER:+/Users/$SUDO_USER/Downloads}"/oscar-*-ubuntu-x86_64-offline-full.zip \
        "${HOME:-}/Downloads"/oscar-*-ubuntu-x86_64-offline-full.zip \
        /srv/oscar/oscar-*-ubuntu-x86_64-offline-full.zip; do
        if [[ -f $cand ]]; then printf '%s' "$cand"; return 0; fi
    done
}

interactive_wizard=false
if [[ $confirm_token != ERASE-USB ]] && { $want_gui || $want_tui || [[ -z $target_device && -z $output_image ]] || [[ -z $iso_path ]]; }; then
    interactive_wizard=true
fi

# Desktop GTK GUI flow via zenity (--gui)
if $has_zenity && $interactive_wizard; then
    if ! $profile_explicit; then
        install_profile=$(zenity --list --radiolist --width=760 --height=260 \
            --title="OSCAR Bare-Metal Autoinstall USB Creator — Install Profile" \
            --text="1. Select the target Ubuntu Install Profile:" \
            --column="Select" --column="Profile" --column="Description" \
            TRUE "server" "Ubuntu Server (Headless — Preferred for Dedicated Portals)" \
            FALSE "desktop" "Ubuntu Desktop + Local Browser (Standalone Single-PC Workstation)") || exit 1
    fi

    min_usb_gib=8
    [[ $install_profile == desktop ]] && min_usb_gib=16
    usb_rows=()
    while IFS= read -r _usb_r; do
        [[ -n $_usb_r ]] && usb_rows+=("$_usb_r")
    done < <(list_candidate_usb_disks)
    if ((${#usb_rows[@]} == 0)); then
        zenity --error --title="OSCAR Autoinstall USB Creator" \
            --text="No safe removable USB drives (>= ${min_usb_gib} GiB) detected.\n\nInsert an external USB flash drive or SSD (16+ GiB recommended) and run again." || true
        exit 1
    fi
    zen_usb_args=()
    first_row=TRUE
    for row in "${usb_rows[@]}"; do
        IFS=$'\t' read -r d_path d_sz d_mod d_ser <<<"$row"
        zen_usb_args+=("$first_row" "$d_path" "$d_sz" "$d_mod ($d_ser)")
        first_row=FALSE
    done
    target_device=$(zenity --list --radiolist --width=680 --height=320 \
        --title="OSCAR Bare-Metal Autoinstall USB Creator" \
        --text="2. Select the removable USB drive (>= ${min_usb_gib} GiB) to turn into a bootable Ubuntu + OSCAR installer:" \
        --column="Select" --column="Device" --column="Size" --column="Model / Serial" \
        "${zen_usb_args[@]}") || exit 1

    if [[ -z $iso_path ]]; then
        default_iso=$(find_default_iso "$install_profile" || true)
        if [[ $install_profile == desktop ]]; then
            iso_prompt_title="3. Select Ubuntu Desktop LTS ISO (ubuntu-24.04.x-desktop-amd64.iso or ubuntu-26.04.x-desktop-amd64.iso)"
            iso_filter_label="Ubuntu Desktop ISO (*.iso) | *.iso"
        else
            iso_prompt_title="3. Select Ubuntu Live Server LTS ISO (ubuntu-24.04.x-live-server-amd64.iso or ubuntu-26.04.x-live-server-amd64.iso)"
            iso_filter_label="Ubuntu Live Server ISO (*.iso) | *.iso"
        fi
        iso_path=$(zenity --file-selection --title="$iso_prompt_title" \
            ${default_iso:+--filename="$default_iso"} \
            --file-filter="$iso_filter_label" --file-filter="All files | *") || exit 1
    fi

    if [[ -z $offline_bundle ]]; then
        default_bundle=$(find_default_bundle || true)
        offline_bundle=$(zenity --file-selection --title="4. Select oscar-*-ubuntu-x86_64-offline-full.zip (Cancel to build OS-only USB)" \
            ${default_bundle:+--filename="$default_bundle"} \
            --file-filter="OSCAR Ubuntu Offline Bundle (*.zip) | *ubuntu*offline-full*.zip *.zip" --file-filter="All files | *" || true)
    fi

    id_reply=$(zenity --forms --title="5. Target Host Identity" --width=480 \
        --text="Configure the target bare-metal Ubuntu host identity:" \
        --separator="|" \
        --add-entry="Target Hostname (default: $hostname_val)" \
        --add-entry="Linux Admin Username (default: $username_val)" \
        --add-password="Linux Admin Password (blank auto-generates strong password)" \
        --add-password="Confirm Linux Admin Password") || exit 1
    IFS='|' read -r g_host g_user g_pw1 g_pw2 <<<"$id_reply"
    [[ -n $g_host ]] && hostname_val=$g_host
    [[ -n $g_user ]] && username_val=$g_user
    if [[ -n $g_pw1 || -n $g_pw2 ]]; then
        [[ $g_pw1 == "$g_pw2" ]] || { zenity --error --text="Linux admin passwords did not match." || true; exit 1; }
        password_hash=$(hash_password_sha512 "$g_pw1")
        if ! $no_one_sheet_pdf; then
            linux_pw_for_sheet=$g_pw1
        fi
        unset g_pw1 g_pw2
        if zenity --question --title="Sudo Password Policy" --text="Require password re-entry for sudo on '$hostname_val'? (Recommended)"; then
            require_sudo_password=true
        fi
    fi

    if [[ $install_profile == desktop ]]; then
        op_reply=$(zenity --forms --title="6. Local Operator Desktop Account (Non-Admin)" --width=540 \
            --text="Configure the unprivileged local browser operator account (no sudo/docker access).\nLeave password blank to auto-generate a strong 20-char password onto the local One-Sheet PDF:" \
            --separator="|" \
            --add-entry="Local Operator Desktop Username (default: $operator_user_val)" \
            --add-password="Operator Password (10+ chars; blank auto-generates)" \
            --add-password="Confirm Operator Password") || exit 1
        IFS='|' read -r g_op_user g_op_pw1 g_op_pw2 <<<"$op_reply"
        [[ -n $g_op_user ]] && operator_user_val=$g_op_user
        validate_desktop_operator_user
        if [[ -n $g_op_pw1 || -n $g_op_pw2 ]]; then
            [[ $g_op_pw1 == "$g_op_pw2" ]] || { zenity --error --text="Local operator desktop passwords did not match." || true; exit 1; }
            validate_operator_password_plain "$g_op_pw1"
            operator_password_hash=$(hash_password_sha512 "$g_op_pw1")
            if ! $no_one_sheet_pdf; then
                operator_pw_for_sheet=$g_op_pw1
            fi
            unset g_op_pw1 g_op_pw2
        fi
        unset op_reply
    fi

    if zenity --question --title="LUKS2 Full-Disk Encryption" --default-cancel \
        --text="Enable LUKS2 full-disk encryption on the target server's internal NVMe/SSD?"; then
        luks_reply=$(zenity --forms --title="LUKS2 Passphrase" --width=460 \
            --text="Enter a LUKS2 disk encryption passphrase (minimum 12 characters):" \
            --separator="|" \
            --add-password="LUKS2 Passphrase (12+ chars)" \
            --add-password="Confirm LUKS2 Passphrase") || exit 1
        IFS='|' read -r gl1 gl2 <<<"$luks_reply"
        ((${#gl1} >= 12)) || { zenity --error --text="LUKS2 passphrase must contain at least 12 characters." || true; exit 1; }
        [[ $gl1 == "$gl2" ]] || { zenity --error --text="LUKS2 passphrases did not match." || true; exit 1; }
        luks_passphrase=$gl1
        unset gl1 gl2
    fi

    if [[ -n $offline_bundle ]]; then
        if [[ -z $oscar_admin_pw_hash ]]; then
            oscar_pw_reply=$(zenity --forms --title="5. Turnkey OSCAR Web Admin Password (Optional)" --width=500 \
                --text="Set the initial OSCAR web 'admin' password (14+ chars; hashed via PBKDF2 — leave blank to enter on site):" \
                --separator="|" \
                --add-password="OSCAR Web 'admin' Password (14+ chars)" \
                --add-password="Confirm OSCAR Web 'admin' Password" || true)
            if [[ -n $oscar_pw_reply ]]; then
                IFS='|' read -r go1 go2 <<<"$oscar_pw_reply"
                if [[ -n $go1 || -n $go2 ]]; then
                    ((${#go1} >= 14)) || { zenity --error --text="OSCAR web administrator password must contain at least 14 characters." || true; exit 1; }
                    [[ $go1 == "$go2" ]] || { zenity --error --text="OSCAR web administrator passwords did not match." || true; exit 1; }
                    oscar_admin_pw_hash=$(hash_oscar_pbkdf2_password "$go1")
                    if ! $no_one_sheet_pdf; then
                        oscar_web_pw_for_sheet=$go1
                    fi
                fi
                unset go1 go2 oscar_pw_reply
            fi
        fi

        if [[ -z $lanes_file ]] && zenity --question --title="Pre-Configure Site Lanes (Optional)" --default-cancel \
            --text="Do you want to pre-stage a lanes.csv spreadsheet or config.json so all lanes are pre-configured?"; then
            lanes_file=$(zenity --file-selection --title="Select lanes.csv or config.json" \
                --file-filter="OSCAR Lanes CSV or JSON (*.csv, *.json) | *.csv *.json" --file-filter="All files | *" || true)
        fi

        if [[ -n $oscar_admin_pw_hash ]] && ! $auto_init_explicit; then
            if zenity --question --title="Turnkey Unattended First-Boot Setup" \
                --text="Automatically initialize OSCAR and load pre-staged lanes on first boot?\n\n(On site you will only need to open https://$hostname_val/, register users, and upload .pmtiles or the site diagram.)"; then
                auto_init_oscar=true
            fi
        fi
    fi

    if zenity --question --title="Optional Extra Seed Folder" --default-cancel \
        --text="Do you want to pre-stage an extra seed folder (site-network.env, *.pmtiles, backup-key.txt)?"; then
        seed_dir=$(zenity --file-selection --directory --title="Select Seed Directory" || true)
    fi

    real_dev=$(resolve_real_path "$target_device")
    if [[ $host_os == Darwin ]]; then
        dev_desc=$(diskutil info "$real_dev" 2>/dev/null | awk -F: '/Device \/ Media Name:|Disk Size:/ {gsub(/^[ \t]+/, "", $2); printf "%s ", $2}')
    else
        dev_desc=$(lsblk -dnro SIZE,MODEL,SERIAL "$real_dev" 2>/dev/null | tr '\n' ' ')
    fi
    confirm_token=$(zenity --entry --width=520 --title="Confirm USB Erase" \
        --text="WARNING: ALL DATA ON $real_dev ($dev_desc) WILL BE ERASED!\n\nType ERASE-USB to build the bootable installer:") || exit 1
    [[ $confirm_token == ERASE-USB ]] || { zenity --error --text="Cancelled (expected exact confirmation ERASE-USB)." || true; exit 1; }
fi

# Interactive terminal / whiptail TUI prompts when required arguments are omitted
if ! $has_zenity && $interactive_wizard && ! $profile_explicit && [[ -t 0 && -t 1 ]]; then
    if $has_tui; then
        install_profile=$(whiptail --title "OSCAR Install Profile" \
            --radiolist "Select the Ubuntu target Install Profile (Space to select, Enter to continue):" \
            14 84 2 \
            "server" "Ubuntu Server (Headless — Preferred for Dedicated Portals)" ON \
            "desktop" "Ubuntu Desktop + Local Browser (Standalone Single-PC Workstation)" OFF \
            3>&1 1>&2 2>&3) || exit 1
    else
        printf '\nSelect Install Profile:\n'
        printf '  [1] server  — Ubuntu Server (Headless — Preferred for Dedicated Portals) [default]\n'
        printf '  [2] desktop — Ubuntu Desktop + Local Browser (Standalone Single-PC Workstation)\n'
        printf 'Select profile [1-2, default 1]: '
        IFS= read -r reply_prof
        case "${reply_prof:-1}" in
            1|server) install_profile='server' ;;
            2|desktop) install_profile='desktop' ;;
            *) fail "Invalid install profile selection: $reply_prof" ;;
        esac
    fi
fi

if ! $has_zenity && [[ -z $target_device && -z $output_image ]]; then
    [[ -t 0 && -t 1 ]] || fail "Specify --device /dev/sdX (or --output-image FILE) when running non-interactively."
    min_usb_gib=8
    [[ $install_profile == desktop ]] && min_usb_gib=16
    usb_rows=()
    while IFS= read -r _usb_r; do
        [[ -n $_usb_r ]] && usb_rows+=("$_usb_r")
    done < <(list_candidate_usb_disks)
    ((${#usb_rows[@]} > 0)) || fail "No safe removable USB drives (>= ${min_usb_gib} GiB) detected. Plug in a target USB stick/SSD and re-run."

    if $has_tui; then
        menu_items=()
        for row in "${usb_rows[@]}"; do
            IFS=$'\t' read -r d_path d_sz d_mod d_ser <<<"$row"
            menu_items+=("$d_path" "$d_sz — $d_mod ($d_ser)")
        done
        target_device=$(whiptail --title "OSCAR Bare-Metal Autoinstall USB Builder" \
            --menu "Select the external USB drive (>= ${min_usb_gib} GiB) to erase and turn into an OSCAR Ubuntu Autoinstall USB:" \
            18 78 8 "${menu_items[@]}" 3>&1 1>&2 2>&3) || exit 1
    else
        printf '\nCandidate External USB Drives:\n'
        idx=1
        for row in "${usb_rows[@]}"; do
            printf '  [%d] %s\n' "$idx" "$row"
            ((idx += 1))
        done
        printf 'Select USB drive number [1-%d]: ' "${#usb_rows[@]}"
        IFS= read -r choice
        [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#usb_rows[@]})) || fail "Invalid selection."
        IFS=$'\t' read -r target_device _ <<<"${usb_rows[$((choice - 1))]}"
    fi
fi

if [[ -z $iso_path ]]; then
    if [[ $install_profile == desktop ]]; then
        [[ -t 0 && -t 1 ]] || fail "Specify --iso /path/to/ubuntu-24.04.x-desktop-amd64.iso (or ubuntu-26.04.x-desktop-amd64.iso)"
        iso_label="Ubuntu Desktop LTS ISO"
        iso_example="ubuntu-24.04.x-desktop-amd64.iso"
    else
        [[ -t 0 && -t 1 ]] || fail "Specify --iso /path/to/ubuntu-24.04.x-live-server-amd64.iso"
        iso_label="Ubuntu Live Server LTS ISO"
        iso_example="ubuntu-24.04.x-live-server-amd64.iso"
    fi
    default_iso=$(find_default_iso "$install_profile" || true)
    if $has_tui; then
        iso_path=$(whiptail --title "$iso_label" \
            --inputbox "Enter path to ${iso_example}:" 10 78 "$default_iso" 3>&1 1>&2 2>&3) || exit 1
    else
        printf 'Path to %s [%s]: ' "$iso_example" "$default_iso"
        IFS= read -r iso_path
        iso_path=${iso_path:-$default_iso}
    fi
fi
[[ -f $iso_path ]] || fail "Ubuntu ISO not found: $iso_path"

if ! $has_zenity && $interactive_wizard && [[ -z $offline_bundle ]] && [[ -t 0 && -t 1 ]]; then
    default_bundle=$(find_default_bundle || true)
    if $has_tui; then
        offline_bundle=$(whiptail --title "OSCAR Offline Full Bundle (Recommended)" \
            --inputbox "Path to oscar-*-ubuntu-x86_64-offline-full.zip (leave blank for OS-only installer):" 11 78 "$default_bundle" 3>&1 1>&2 2>&3) || exit 1
    else
        printf 'Path to oscar-*-ubuntu-x86_64-offline-full.zip (blank to skip) [%s]: ' "$default_bundle"
        IFS= read -r reply_b
        offline_bundle=${reply_b:-$default_bundle}
    fi
fi
if [[ -n $offline_bundle ]]; then
    [[ -f $offline_bundle ]] || fail "Offline bundle ZIP not found: $offline_bundle"
fi

if ! $has_zenity && $interactive_wizard && [[ -t 0 && -t 1 ]]; then
    if ! $hostname_explicit; then
        if $has_tui; then
            hostname_val=$(whiptail --title "Target Server Hostname" \
                --inputbox "Hostname for the new Ubuntu 24.04 server:" 10 74 "$hostname_val" 3>&1 1>&2 2>&3) || exit 1
        else
            printf 'Target server hostname [%s]: ' "$hostname_val"
            IFS= read -r reply_h
            hostname_val=${reply_h:-$hostname_val}
        fi
    fi
    if ! $username_explicit; then
        if $has_tui; then
            username_val=$(whiptail --title "Linux Admin Username" \
                --inputbox "Administrator username on the new Ubuntu 24.04 server:" 10 74 "$username_val" 3>&1 1>&2 2>&3) || exit 1
        else
            printf 'Linux admin username [%s]: ' "$username_val"
            IFS= read -r reply_u
            username_val=${reply_u:-$username_val}
        fi
    fi
    [[ $hostname_val =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || fail "Invalid hostname: $hostname_val"
    [[ $username_val =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || fail "Invalid Linux username: $username_val"
fi

if ! $has_zenity && [[ -z $password_hash ]] && $interactive_wizard && [[ -t 0 && -t 1 ]]; then
    if $has_tui; then
        pw1=$(whiptail --title "OSCAR Linux Admin Password ($username_val)" \
            --passwordbox "Set password for '$username_val' on the new server (leave blank to keep template default):" 10 74 3>&1 1>&2 2>&3) || exit 1
        if [[ -n $pw1 ]]; then
            pw2=$(whiptail --title "Confirm Password" --passwordbox "Re-enter password for '$username_val':" 10 74 3>&1 1>&2 2>&3) || exit 1
            [[ $pw1 == "$pw2" ]] || fail "Passwords did not match."
            password_hash=$(hash_linux_password "$pw1")
            if ! $no_one_sheet_pdf; then
                linux_pw_for_sheet=$pw1
            fi
            unset pw1 pw2
            if ! $sudo_explicit && whiptail --title "Sudo Password Policy" --yesno "Require password re-entry for sudo on '$hostname_val'? (Recommended)" 9 72; then
                require_sudo_password=true
            fi
        fi
    else
        printf "Set Linux password for '%s' (press Enter to keep template default): " "$username_val"
        IFS= read -rs pw1; printf '\n'
        if [[ -n $pw1 ]]; then
            printf "Confirm password for '%s': " "$username_val"
            IFS= read -rs pw2; printf '\n'
            [[ $pw1 == "$pw2" ]] || fail "Passwords did not match."
            password_hash=$(hash_linux_password "$pw1")
            if ! $no_one_sheet_pdf; then
                linux_pw_for_sheet=$pw1
            fi
            unset pw1 pw2
            if ! $sudo_explicit; then
                printf 'Require password for sudo? [Y/n]: '
                IFS= read -r reply_sudo
                [[ -z $reply_sudo || $reply_sudo =~ ^[Yy] ]] && require_sudo_password=true
            fi
        fi
    fi
fi

if ! $has_zenity && [[ $install_profile == desktop ]] && $interactive_wizard && [[ -t 0 && -t 1 ]]; then
    if ! $operator_user_explicit; then
        if $has_tui; then
            operator_user_val=$(whiptail --title "Local Operator Desktop Username (Non-Admin)" \
                --inputbox "Unprivileged local browser operator username (no sudo/docker access):" 10 74 "$operator_user_val" 3>&1 1>&2 2>&3) || exit 1
        else
            printf 'Local operator desktop username [%s]: ' "$operator_user_val"
            IFS= read -r reply_op_u
            operator_user_val=${reply_op_u:-$operator_user_val}
        fi
    fi
    validate_desktop_operator_user
    if [[ -z $operator_password_hash ]]; then
        if $has_tui; then
            op_pw1=$(whiptail --title "Local Operator Desktop Password ($operator_user_val)" \
                --passwordbox "Set password for '$operator_user_val' (10+ chars; leave blank to auto-generate strong 20-char password onto One-Sheet PDF):" 11 76 3>&1 1>&2 2>&3) || exit 1
            if [[ -n $op_pw1 ]]; then
                validate_operator_password_plain "$op_pw1"
                op_pw2=$(whiptail --title "Confirm Operator Password" --passwordbox "Re-enter password for '$operator_user_val':" 10 74 3>&1 1>&2 2>&3) || exit 1
                [[ $op_pw1 == "$op_pw2" ]] || fail "Local operator desktop passwords did not match."
                operator_password_hash=$(hash_password_sha512 "$op_pw1")
                if ! $no_one_sheet_pdf; then
                    operator_pw_for_sheet=$op_pw1
                fi
                unset op_pw1 op_pw2
            fi
        else
            printf "Set local operator desktop password for '%s' (10+ chars; press Enter to auto-generate): " "$operator_user_val"
            IFS= read -rs op_pw1; printf '\n'
            if [[ -n $op_pw1 ]]; then
                validate_operator_password_plain "$op_pw1"
                printf "Confirm password for '%s': " "$operator_user_val"
                IFS= read -rs op_pw2; printf '\n'
                [[ $op_pw1 == "$op_pw2" ]] || fail "Local operator desktop passwords did not match."
                operator_password_hash=$(hash_password_sha512 "$op_pw1")
                if ! $no_one_sheet_pdf; then
                    operator_pw_for_sheet=$op_pw1
                fi
                unset op_pw1 op_pw2
            fi
        fi
    fi
fi

if ! $has_zenity && [[ -z $luks_passphrase ]] && $interactive_wizard && [[ -t 0 && -t 1 ]]; then
    if $has_tui; then
        if whiptail --title "LUKS2 Full-Disk Encryption" --defaultno \
            --yesno "Enable LUKS2 full-disk encryption on the target server's internal NVMe/SSD?" 9 74; then
            lp1=$(whiptail --title "LUKS2 Passphrase" --passwordbox "Enter LUKS2 passphrase (12+ characters):" 10 74 3>&1 1>&2 2>&3) || exit 1
            ((${#lp1} >= 12)) || fail "LUKS2 passphrase must contain at least 12 characters."
            lp2=$(whiptail --title "Confirm LUKS2 Passphrase" --passwordbox "Re-enter LUKS2 passphrase:" 10 74 3>&1 1>&2 2>&3) || exit 1
            [[ $lp1 == "$lp2" ]] || fail "LUKS2 passphrases did not match."
            luks_passphrase=$lp1
            unset lp1 lp2
        fi
    else
        printf 'Enable LUKS2 full-disk encryption on the target server? [y/N]: '
        IFS= read -r reply_luks
        if [[ $reply_luks =~ ^[Yy] ]]; then
            printf 'Enter LUKS2 passphrase (12+ characters): '
            IFS= read -rs lp1; printf '\n'
            ((${#lp1} >= 12)) || fail "LUKS2 passphrase must contain at least 12 characters."
            printf 'Confirm LUKS2 passphrase: '
            IFS= read -rs lp2; printf '\n'
            [[ $lp1 == "$lp2" ]] || fail "LUKS2 passphrases did not match."
            luks_passphrase=$lp1
            unset lp1 lp2
        fi
    fi
fi

# Collect SSH public keys
declare -a ssh_keys=()
if ((${#ssh_key_files[@]} == 0)) && [[ -t 0 && -t 1 || $has_zenity == true ]]; then
    user_home=''
    if [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
        user_home=$(get_user_home "$SUDO_USER" 2>/dev/null || true)
    fi
    user_home=${user_home:-$HOME}
    for pub in "$user_home"/.ssh/*.pub; do
        [[ -f $pub ]] && ssh_key_files+=("$pub")
    done
fi
for kf in "${ssh_key_files[@]+"${ssh_key_files[@]}"}"; do
    [[ -f $kf ]] || fail "SSH public key file not found: $kf"
    while IFS= read -r line; do
        line=${line%$'\r'}
        [[ -n $line && $line != \#* ]] && ssh_keys+=("$line")
    done <"$kf"
done

if ((${#ssh_keys[@]} > 0)) && ! $ssh_keys_only_explicit && $interactive_wizard; then
    if $has_zenity; then
        if zenity --question --title="SSH Keys Policy" --default-cancel \
            --text="Detected ${#ssh_keys[@]} SSH public key(s) in ~/.ssh.\n\nDisable SSH password login (SSH keys only)?"; then
            ssh_keys_only=true
        fi
    elif $has_tui; then
        if whiptail --title "SSH Keys Policy" --defaultno \
            --yesno "Detected ${#ssh_keys[@]} SSH public key(s) in ~/.ssh. Disable SSH password login (SSH keys only)?" 9 74; then
            ssh_keys_only=true
        fi
    elif [[ -t 0 && -t 1 ]]; then
        printf 'Detected %d SSH public key(s) in ~/.ssh. Disable SSH password login (SSH keys only)? [y/N]: ' "${#ssh_keys[@]}"
        IFS= read -r reply_ko
        [[ $reply_ko =~ ^[Yy] ]] && ssh_keys_only=true
    fi
fi

if ! $has_zenity && [[ -n $offline_bundle ]] && $interactive_wizard && [[ -t 0 && -t 1 ]]; then
    if [[ -z $oscar_admin_pw_hash ]]; then
        if $has_tui; then
            opw1=$(whiptail --title "Turnkey OSCAR Web Admin Password (Optional)" \
                --passwordbox "Set initial OSCAR web 'admin' password (14+ chars, hashed via PBKDF2; leave blank to enter on site):" 11 76 3>&1 1>&2 2>&3) || exit 1
            if [[ -n $opw1 ]]; then
                ((${#opw1} >= 14)) || fail "Initial OSCAR web administrator password must contain at least 14 characters."
                opw2=$(whiptail --title "Confirm OSCAR Web Admin Password" \
                    --passwordbox "Re-enter initial OSCAR web 'admin' password:" 10 74 3>&1 1>&2 2>&3) || exit 1
                [[ $opw1 == "$opw2" ]] || fail "OSCAR web administrator passwords did not match."
                oscar_admin_pw_hash=$(hash_oscar_pbkdf2_password "$opw1")
                if ! $no_one_sheet_pdf; then
                    oscar_web_pw_for_sheet=$opw1
                fi
                unset opw1 opw2
            fi
        else
            printf "Set initial OSCAR web 'admin' password (14+ chars; Enter to set on site): "
            IFS= read -rs opw1; printf '\n'
            if [[ -n $opw1 ]]; then
                ((${#opw1} >= 14)) || fail "Initial OSCAR web administrator password must contain at least 14 characters."
                printf "Confirm initial OSCAR web 'admin' password: "
                IFS= read -rs opw2; printf '\n'
                [[ $opw1 == "$opw2" ]] || fail "OSCAR web administrator passwords did not match."
                oscar_admin_pw_hash=$(hash_oscar_pbkdf2_password "$opw1")
                if ! $no_one_sheet_pdf; then
                    oscar_web_pw_for_sheet=$opw1
                fi
                unset opw1 opw2
            fi
        fi
    fi

    if [[ -z $lanes_file ]]; then
        if $has_tui; then
            lanes_file=$(whiptail --title "Pre-Configure Site Lanes (Optional)" \
                --inputbox "Optional path to lanes.csv spreadsheet or config.json to pre-configure lanes (leave blank to skip):" \
                11 78 "" 3>&1 1>&2 2>&3) || exit 1
        else
            printf 'Optional pre-configured lanes file (lanes.csv or config.json; Enter to skip): '
            IFS= read -r lanes_file
        fi
    fi
    if [[ -n $lanes_file ]]; then
        [[ -f $lanes_file ]] || fail "Pre-configured lanes file not found: $lanes_file"
    fi

    if [[ -n $oscar_admin_pw_hash ]] && ! $auto_init_explicit; then
        if $has_tui; then
            if whiptail --title "Turnkey Unattended First-Boot Setup" \
                --yesno "Automatically initialize OSCAR and load any pre-staged lanes on first boot (so on site you only register users and upload .pmtiles or the site background image)?" 11 78; then
                auto_init_oscar=true
            fi
        else
            printf 'Automatically initialize OSCAR & pre-staged lanes on first boot? [Y/n]: '
            IFS= read -r reply_ai
            [[ -z $reply_ai || $reply_ai =~ ^[Yy] ]] && auto_init_oscar=true
        fi
    fi
fi

if ! $has_zenity && [[ -z $seed_dir && ${#seed_files[@]} -eq 0 ]] && $interactive_wizard && [[ -t 0 && -t 1 ]]; then
    if $has_tui; then
        seed_dir=$(whiptail --title "Optional Extra Seed Folder" \
            --inputbox "Optional directory containing site-network.env, *.pmtiles, or backup-key.txt to pre-stage (leave blank if none):" \
            12 78 "" 3>&1 1>&2 2>&3) || exit 1
    else
        printf 'Optional extra seed directory (site-network.env / *.pmtiles / backup-key.txt; Enter to skip): '
        IFS= read -r seed_dir
    fi
fi
if ! $has_zenity && [[ -z $wifi_ssid ]] && $interactive_wizard && [[ -t 0 && -t 1 ]]; then
    if $has_tui; then
        if whiptail --title "Optional Wi-Fi Staging (Headless / Bench)" --defaultno \
            --yesno "Pre-configure optional Wi-Fi (WPA2/WPA3-Personal) on this USB for headless staging?\n\nLeave as <No> for shared/reusable USB drives (you can always configure Wi-Fi later from the first-boot console). Wired Ethernet always takes priority." 12 78; then
            wifi_ssid=$(whiptail --title "Wi-Fi Network Name (SSID)" \
                --inputbox "Enter Wi-Fi SSID (1-32 characters):" 10 70 "" 3>&1 1>&2 2>&3) || wifi_ssid=''
            if [[ -n $wifi_ssid ]]; then
                wifi_security=$(whiptail --title "Wi-Fi Security" \
                    --menu "Choose security mode for '${wifi_ssid}':" 14 76 3 \
                    "wpa2-psk" "WPA2-Personal (Recommended — stores PBKDF2 hashed PSK only)" \
                    "wpa3-sae" "WPA3-Personal Only (SAE — writes passphrase to one-time seed)" \
                    "open"     "Open Network (No Password)" 3>&1 1>&2 2>&3) || wifi_security='wpa2-psk'
                if [[ $wifi_security != open ]]; then
                    tui_wifi_pw=$(whiptail --title "Wi-Fi Passphrase" \
                        --passwordbox "Enter Wi-Fi passphrase for '${wifi_ssid}' (8-63 characters):" 10 70 "" 3>&1 1>&2 2>&3) || tui_wifi_pw=''
                    if [[ -n $tui_wifi_pw ]]; then
                        wifi_seed_tmp=$(mktemp -d "${TMPDIR:-/tmp}/oscar-wifi-seed.XXXXXX")
                        chmod 0700 "$wifi_seed_tmp"
                        (umask 077; printf '%s\n' "$tui_wifi_pw" > "$wifi_seed_tmp/wifi-pw.txt")
                        wifi_password_file="$wifi_seed_tmp/wifi-pw.txt"
                    fi
                    unset tui_wifi_pw
                fi
                wifi_country=$(whiptail --title "Wi-Fi Country Code" \
                    --inputbox "2-letter regulatory country code (e.g. US, GB, DE):" 10 64 "US" 3>&1 1>&2 2>&3) || wifi_country='US'
                if whiptail --title "Hidden Wi-Fi Network?" --defaultno --yesno "Is '${wifi_ssid}' a hidden network?" 9 64; then
                    wifi_hidden=true
                fi
            fi
        fi
    else
        printf 'Pre-configure optional Wi-Fi on this USB (leave N for shared sticks)? [y/N]: '
        IFS= read -r reply_wifi
        if [[ $reply_wifi =~ ^[Yy] ]]; then
            printf 'Wi-Fi SSID (1-32 chars): '
            IFS= read -r wifi_ssid
            if [[ -n $wifi_ssid ]]; then
                printf 'Wi-Fi security [1=WPA2-Personal hashed PSK (default), 2=WPA3-SAE, 3=Open]: '
                IFS= read -r reply_wsec
                case "$reply_wsec" in
                    2) wifi_security='wpa3-sae' ;;
                    3) wifi_security='open' ;;
                    *) wifi_security='wpa2-psk' ;;
                esac
                if [[ $wifi_security != open ]]; then
                    printf 'Wi-Fi passphrase (8-63 chars): '
                    IFS= read -rs tui_wifi_pw; printf '\n'
                    wifi_seed_tmp=$(mktemp -d "${TMPDIR:-/tmp}/oscar-wifi-seed.XXXXXX")
                    chmod 0700 "$wifi_seed_tmp"
                    (umask 077; printf '%s\n' "$tui_wifi_pw" > "$wifi_seed_tmp/wifi-pw.txt")
                    wifi_password_file="$wifi_seed_tmp/wifi-pw.txt"
                    unset tui_wifi_pw
                fi
                printf 'Wi-Fi country code [US]: '
                IFS= read -r reply_wcc
                [[ -n $reply_wcc ]] && wifi_country=$reply_wcc
            fi
        fi
    fi
fi

if [[ -n $wifi_ssid ]]; then
    [[ -f $template_installer_lib ]] || fail "oscar-installer-lib.py is required for --wifi-ssid seed generation."
    if [[ -n $wifi_password_file && ! -f $wifi_password_file ]]; then
        fail "Wi-Fi password file not found: $wifi_password_file"
    fi
    if [[ -z $wifi_seed_tmp ]]; then
        wifi_seed_tmp=$(mktemp -d "${TMPDIR:-/tmp}/oscar-wifi-seed.XXXXXX")
        chmod 0700 "$wifi_seed_tmp"
    fi
    wifi_cmd=(python3 "$template_installer_lib" render-wifi-seed --ssid "$wifi_ssid" --security "$wifi_security" --country "$wifi_country" --output "$wifi_seed_tmp/wifi.env")
    [[ -n $wifi_password_file ]] && wifi_cmd+=(--password-file "$wifi_password_file")
    $wifi_hidden && wifi_cmd+=(--hidden)
    "${wifi_cmd[@]}" >/dev/null || { rm -rf -- "$wifi_seed_tmp"; fail "Failed to generate optional Wi-Fi seed file."; }
    [[ -f "$wifi_seed_tmp/wifi-pw.txt" ]] && rm -f -- "$wifi_seed_tmp/wifi-pw.txt"
    seed_files+=("$wifi_seed_tmp/wifi.env")
fi

[[ -z $seed_dir || -d $seed_dir ]] || fail "Seed directory not found: $seed_dir"
for sf in "${seed_files[@]+"${seed_files[@]}"}"; do
    [[ -f $sf ]] || fail "Seed file not found: $sf"
done
if $auto_init_oscar; then
    [[ -n $offline_bundle ]] || fail "--auto-init-oscar requires --offline-bundle oscar-*-ubuntu-x86_64-offline-full.zip."
    [[ -n $oscar_admin_pw_hash ]] || fail "--auto-init-oscar requires --oscar-admin-password-file (or --oscar-admin-password-hash) so unattended initialization has an initial OSCAR web admin credential."
fi

if [[ $install_profile == desktop ]]; then
    validate_desktop_operator_user
fi

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-autoinstall-usb.XXXXXX")
loop_dev=''
darwin_iso_dev=''
darwin_img_dev=''
iso_mnt="$work_dir/mnt-iso"
live_mnt="$work_dir/mnt-live"
cidata_mnt="$work_dir/mnt-cidata"
media_mnt="$work_dir/mnt-media"
mkdir -p "$iso_mnt" "$live_mnt" "$cidata_mnt" "$media_mnt"

darwin_attach_image() {
    local mode=$1 img_file=$2 dev_out=''
    if diskutil image attach -h >/dev/null 2>&1; then
        if [[ $mode == iso ]]; then
            dev_out=$(diskutil image attach --readOnly --nobrowse --noMount "$img_file" 2>/dev/null | awk 'NR==1{print $1}' || true)
        else
            dev_out=$(diskutil image attach --noMount "$img_file" 2>/dev/null | awk 'NR==1{print $1}' || true)
        fi
    fi
    if [[ -z $dev_out ]] && command -v hdiutil >/dev/null 2>&1; then
        if [[ $mode == iso ]]; then
            dev_out=$(hdiutil attach -readonly -nobrowse -noverify -nomount "$img_file" | awk 'NR==1{print $1}')
        else
            dev_out=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$img_file" | awk 'NR==1{print $1}')
        fi
    fi
    printf '%s' "$dev_out"
}

darwin_detach_image() {
    local dev_path=$1
    [[ -n $dev_path ]] || return 0
    diskutil eject "$dev_path" >/dev/null 2>&1 \
        || hdiutil detach -force "$dev_path" >/dev/null 2>&1 \
        || true
}

cleanup() {
    local rc=$?
    local _os=${host_os:-$(uname -s)}
    set +e
    trap '' HUP INT TERM
    if [[ -n ${saved_printk_level:-} && -w /proc/sys/kernel/printk ]]; then
        printf '%s\n' "$saved_printk_level" >/proc/sys/kernel/printk 2>/dev/null || true
    fi
    if [[ $_os == Darwin ]]; then
        [[ -n ${iso_mnt:-} ]] && { umount "$iso_mnt" 2>/dev/null || diskutil unmount force "$iso_mnt" >/dev/null 2>&1 || true; }
        [[ -n ${live_mnt:-} ]] && { umount "$live_mnt" 2>/dev/null || diskutil unmount force "$live_mnt" >/dev/null 2>&1 || true; }
        [[ -n ${cidata_mnt:-} ]] && { umount "$cidata_mnt" 2>/dev/null || diskutil unmount force "$cidata_mnt" >/dev/null 2>&1 || true; }
        [[ -n ${media_mnt:-} ]] && { umount "$media_mnt" 2>/dev/null || diskutil unmount force "$media_mnt" >/dev/null 2>&1 || true; }
        [[ -n ${darwin_iso_dev:-} ]] && darwin_detach_image "$darwin_iso_dev"
        [[ -n ${darwin_img_dev:-} ]] && darwin_detach_image "$darwin_img_dev"
    else
        [[ -n ${iso_mnt:-} ]] && mountpoint -q "$iso_mnt" 2>/dev/null && umount "$iso_mnt"
        [[ -n ${live_mnt:-} ]] && mountpoint -q "$live_mnt" 2>/dev/null && umount "$live_mnt"
        [[ -n ${cidata_mnt:-} ]] && mountpoint -q "$cidata_mnt" 2>/dev/null && umount "$cidata_mnt"
        [[ -n ${media_mnt:-} ]] && mountpoint -q "$media_mnt" 2>/dev/null && umount "$media_mnt"
        [[ -n ${loop_dev:-} ]] && losetup -d "$loop_dev" 2>/dev/null
    fi
    rm -rf -- "$work_dir"
    [[ -n ${wifi_seed_tmp:-} ]] && rm -rf -- "$wifi_seed_tmp"
    return "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

copy_iso_tree_to_fat32() {
    local src_dir=$1 dst_dir=$2
    python3 - "$src_dir" "$dst_dir" <<'PY'
import os, pathlib, shutil, sys

src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
FAT32_MAX = (4 * 1024 ** 3) - 1

for root, dirs, files in os.walk(src, followlinks=False):
    root_p = pathlib.Path(root)
    rel_root = root_p.relative_to(src)
    target_dir = dst / rel_root
    target_dir.mkdir(parents=True, exist_ok=True)
    # Skip symlinked directories (e.g. Ubuntu ISO's self-referential /ubuntu -> . loop)
    dirs[:] = [d for d in dirs if not (root_p / d).is_symlink()]
    for fn in files:
        sp = root_p / fn
        if sp.is_symlink():
            continue
        if sp.stat().st_size > FAT32_MAX:
            raise SystemExit(f"ERROR: ISO file exceeds FAT32 4 GiB limit: {sp}")
        shutil.copyfile(sp, target_dir / fn)
PY
}

if [[ -z $password_hash ]]; then
    gen_linux_pw=$(generate_random_usb_password)
    password_hash=$(hash_password_sha512 "$gen_linux_pw")
    if ! $no_one_sheet_pdf; then
        linux_pw_for_sheet=$gen_linux_pw
        info "No custom Linux password was supplied for '$username_val'; generated a unique random per-USB password (recorded on the local 0600 Technician One-Sheet PDF)."
    else
        warn "No custom Linux password was supplied for '$username_val' and --no-one-sheet-pdf was set; generated a unique random per-USB password (never uses the public template default). Supply --password-file or enable the One-Sheet PDF to record it."
    fi
    unset gen_linux_pw
fi
if [[ $install_profile == desktop && -z $operator_password_hash ]]; then
    gen_op_pw=$(generate_random_operator_password)
    operator_password_hash=$(hash_password_sha512 "$gen_op_pw")
    if ! $no_one_sheet_pdf; then
        operator_pw_for_sheet=$gen_op_pw
        info "No custom local operator password was supplied for '$operator_user_val'; generated a unique 20-char random password (recorded on the local 0600 Technician One-Sheet PDF)."
    else
        warn "No custom local operator password was supplied for '$operator_user_val' and --no-one-sheet-pdf was set; generated a unique 20-char random password. Supply --operator-password-file or enable the One-Sheet PDF to record it."
    fi
    unset gen_op_pw
fi
if $ssh_keys_only && ((${#ssh_keys[@]} == 0)); then
    fail "--ssh-keys-only requires at least one SSH public key (--ssh-key-file or ~/.ssh/*.pub)."
fi

render_custom_user_data "$work_dir/user-data" "$hostname_val" "$username_val" "$password_hash" "$luks_passphrase" "$require_sudo_password" "$ssh_keys_only" "$install_profile" "$operator_user_val" "$operator_password_hash" "${ssh_keys[@]+"${ssh_keys[@]}"}"
cp -f -- "$template_meta_data" "$work_dir/meta-data"
for _helper_src in "$template_stage_oscar" "$template_unpack_bundle" "$template_oscar_wizard"; do
    [[ -f $_helper_src ]] || fail "Missing autoinstall CIDATA helper: $_helper_src"
done

# Validate ISO matches selected profile and keep mounted read-only for unified UEFI Secure Boot FAT32 extraction
info "Mounting Ubuntu ISO read-only to verify UEFI Secure Boot & ${install_profile} squashfs..."
if [[ $host_os == Darwin ]]; then
    darwin_iso_dev=$(darwin_attach_image iso "$iso_path")
    [[ -n $darwin_iso_dev ]] || fail "Failed to attach Ubuntu ISO on macOS: $iso_path"
    mount_cd9660 -o rdonly "$darwin_iso_dev" "$iso_mnt" || fail "Failed to mount Ubuntu ISO via mount_cd9660: $iso_path"
else
    mount -o loop,ro "$iso_path" "$iso_mnt"
fi
if [[ ! -f "$iso_mnt/EFI/boot/bootx64.efi" && ! -f "$iso_mnt/efi/boot/bootx64.efi" ]]; then
    fail "Selected ISO does not contain UEFI Secure Boot loader (EFI/boot/bootx64.efi): $iso_path"
fi
[[ -f "$iso_mnt/boot/grub/grub.cfg" ]] || fail "Selected ISO does not contain /boot/grub/grub.cfg: $iso_path"
iso_info=''
[[ -f "$iso_mnt/.disk/info" ]] && iso_info=$(cat "$iso_mnt/.disk/info" 2>/dev/null || true)
if [[ $install_profile == desktop ]]; then
    has_desktop_squashfs=false
    for sq in "$iso_mnt"/casper/minimal.standard*.squashfs "$iso_mnt"/casper/*desktop*.squashfs "$iso_mnt"/casper/filesystem.squashfs; do
        [[ -f $sq ]] && has_desktop_squashfs=true && break
    done
    if [[ $iso_info == *Ubuntu-Server* ]] || ! $has_desktop_squashfs; then
        fail "Selected ISO ($iso_path) appears to be an Ubuntu Server ISO (missing desktop squashfs; .disk/info='${iso_info:-unknown}'). Pass ubuntu-26.04.x-desktop-amd64.iso or ubuntu-24.04.x-desktop-amd64.iso for --profile desktop, or switch to --profile server."
    fi
else
    has_server_squashfs=false
    for sq in "$iso_mnt"/casper/ubuntu-server*.squashfs; do
        [[ -f $sq ]] && has_server_squashfs=true && break
    done
    if [[ -n $iso_info && $iso_info != *Ubuntu-Server* ]] && ! $has_server_squashfs; then
        fail "Selected ISO ($iso_path) appears to be an Ubuntu Desktop ISO (.disk/info='$iso_info'), not Ubuntu Live Server. Pass --profile desktop for Desktop ISOs, or select ubuntu-26.04.x-live-server-amd64.iso / ubuntu-24.04.x-live-server-amd64.iso."
    fi
fi

live_part_size_gib=6
[[ $install_profile == desktop ]] && live_part_size_gib=8

write_target=''
p_live=''
p_cidata=''
p_media=''

if [[ -n $output_image ]]; then
    [[ $confirm_token == ERASE-USB ]] || fail "Pass --confirm ERASE-USB when creating an image."
    if [[ $install_profile == desktop ]]; then
        if ! $output_image_size_explicit && (( output_image_size_gib < 16 )); then
            output_image_size_gib=16
        fi
        (( output_image_size_gib >= 16 )) || fail "--image-size-gib must be >= 16 for --profile desktop."
    else
        (( output_image_size_gib >= 8 )) || fail "--image-size-gib must be >= 8 for --profile server."
    fi
    info "Creating ${output_image_size_gib} GiB sparse autoinstall disk image at $output_image (UBUNTU_LIVE ${live_part_size_gib} GiB, CIDATA 64 MiB, OSCAR_MEDIA)..."
    rm -f -- "$output_image"
    if [[ $host_os == Darwin ]]; then
        python3 - "$output_image" "$output_image_size_gib" <<'PY'
import sys
with open(sys.argv[1], "wb") as fh:
    fh.truncate(int(sys.argv[2]) * 1024 * 1024 * 1024)
PY
        darwin_img_dev=$(darwin_attach_image raw "$output_image")
        [[ -n $darwin_img_dev ]] || fail "Failed to attach raw image on macOS: $output_image"
        write_target=$darwin_img_dev
    else
        truncate -s "${output_image_size_gib}G" "$output_image"
        sgdisk --zap-all "$output_image" >/dev/null
        sgdisk -o "$output_image" >/dev/null
        sgdisk -n "1:0:+${live_part_size_gib}G" -t 1:EF00 -c 1:UBUNTU_LIVE -n 2:0:+64M -t 2:0700 -c 2:CIDATA -n 3:0:0 -t 3:0700 -c 3:OSCAR_MEDIA "$output_image" >/dev/null
        loop_dev=$(losetup --find --show --partscan "$output_image")
        udevadm settle 2>/dev/null || sleep 1
        write_target=$loop_dev
        p_live="${loop_dev}p1"
        p_cidata="${loop_dev}p2"
        p_media="${loop_dev}p3"
    fi
else
    validate_safe_usb_device "$target_device"
    real_dev=$(resolve_real_path "$target_device")
    if [[ $host_os == Darwin ]]; then
        real_dev="/dev/${real_dev#/dev/}"
        real_dev="${real_dev#/dev/r}"
        [[ $real_dev == /dev/* ]] || real_dev="/dev/$real_dev"
        dev_desc=$(diskutil info "$real_dev" 2>/dev/null | awk -F: '/Device \/ Media Name:|Disk Size:/ {gsub(/^[ \t]+/, "", $2); printf "%s ", $2}')
    else
        dev_desc=$(lsblk -dnro SIZE,MODEL,SERIAL "$real_dev" 2>/dev/null | tr '\n' ' ')
    fi
    if [[ $confirm_token != ERASE-USB ]]; then
        [[ -t 0 && -t 1 ]] || fail "Pass --confirm ERASE-USB to confirm erasing $real_dev."
        if $has_tui; then
            confirm_token=$(whiptail --title "CONFIRM USB ERASE" \
                --inputbox "WARNING: ALL DATA ON USB DRIVE $real_dev ($dev_desc) WILL BE ERASED.\n\nType ERASE-USB to proceed:" \
                12 76 "" 3>&1 1>&2 2>&3) || exit 1
        else
            printf '\nWARNING: ALL DATA ON %s (%s) WILL BE ERASED!\nType ERASE-USB to proceed: ' "$real_dev" "$dev_desc"
            IFS= read -r confirm_token
        fi
        [[ $confirm_token == ERASE-USB ]] || fail "Confirmation cancelled (expected ERASE-USB)."
    fi

    if [[ $host_os == Darwin ]]; then
        write_target=$real_dev
    else
        info "Unmounting any mounted partitions on $real_dev..."
        for mp_dev in $(lsblk -lnpo NAME "$real_dev" | tail -n +2); do
            umount "$mp_dev" 2>/dev/null || umount -l "$mp_dev" 2>/dev/null || true
        done

        info "Partitioning $real_dev with unified UEFI Secure Boot GPT layout (UBUNTU_LIVE ${live_part_size_gib} GiB, CIDATA 64 MiB, OSCAR_MEDIA)..."
        sgdisk --zap-all "$real_dev" >/dev/null
        sgdisk -o "$real_dev" >/dev/null
        sgdisk -n "1:0:+${live_part_size_gib}G" -t 1:EF00 -c 1:UBUNTU_LIVE -n 2:0:+64M -t 2:0700 -c 2:CIDATA -n 3:0:0 -t 3:0700 -c 3:OSCAR_MEDIA "$real_dev" >/dev/null
        partprobe "$real_dev" 2>/dev/null || blockdev --rereadpt "$real_dev" 2>/dev/null || true
        udevadm settle 2>/dev/null || sleep 2

        write_target=$real_dev
        if [[ $real_dev =~ [0-9]$ ]]; then
            p_live="${real_dev}p1"
            p_cidata="${real_dev}p2"
            p_media="${real_dev}p3"
        else
            p_live="${real_dev}1"
            p_cidata="${real_dev}2"
            p_media="${real_dev}3"
        fi
    fi
fi

if [[ $host_os == Darwin ]]; then
    info "Partitioning and formatting $write_target on macOS (GPT: FAT32 UBUNTU_LIVE ${live_part_size_gib} GiB, FAT32 CIDATA 64 MiB, ExFAT OSCAR_MEDIA)..."
    diskutil unmountDisk force "$write_target" >/dev/null 2>&1 || true
    diskutil partitionDisk "$write_target" GPT \
        FAT32 UBUNTU_LIVE "${live_part_size_gib}G" \
        FAT32 CIDATA 64M \
        ExFAT OSCAR_MEDIA R >/dev/null
    diskutil unmountDisk force "$write_target" >/dev/null 2>&1 || true
    darwin_slices=$(python3 - "$write_target" <<'PY'
import plistlib, subprocess, sys
dl = plistlib.loads(subprocess.check_output(["diskutil", "list", "-plist", sys.argv[1]]))
found = {}
for entry in dl.get("AllDisksAndPartitions") or []:
    for part in entry.get("Partitions") or []:
        vn = (part.get("VolumeName") or "").upper()
        dev = part.get("DeviceIdentifier")
        if vn in ("UBUNTU_LIVE", "CIDATA", "OSCAR_MEDIA") and dev:
            found[vn] = f"/dev/{dev}"
for k in ("UBUNTU_LIVE", "CIDATA", "OSCAR_MEDIA"):
    if k not in found:
        raise SystemExit(f"ERROR: Partition {k} not found on {sys.argv[1]} after diskutil partitionDisk")
print(found["UBUNTU_LIVE"], found["CIDATA"], found["OSCAR_MEDIA"])
PY
)
    read -r p_live p_cidata p_media <<<"$darwin_slices"
    info "Copying signed Ubuntu ISO files to $p_live (FAT32 UBUNTU_LIVE)..."
    diskutil mount -mountPoint "$live_mnt" "$p_live" >/dev/null
    copy_iso_tree_to_fat32 "$iso_mnt" "$live_mnt"
    info "Patching $live_mnt/boot/grub/grub.cfg for unattended autoinstall + USB-NVMe stability quirks..."
    patch_grub_cfg_for_autoinstall "$live_mnt/boot/grub/grub.cfg"
    rm -rf "$live_mnt/.Spotlight-V100" "$live_mnt/.fseventsd" "$live_mnt/.Trashes" 2>/dev/null || true
    sync
    diskutil unmount "$live_mnt" >/dev/null
    umount "$iso_mnt"
    darwin_detach_image "$darwin_iso_dev"
    darwin_iso_dev=''

    info "Staging cloud-init autoinstall profile + standalone helpers to $p_cidata (FAT32 CIDATA)..."
    diskutil mount -mountPoint "$cidata_mnt" "$p_cidata" >/dev/null
    cp -f -- "$work_dir/user-data" "$cidata_mnt/user-data"
    cp -f -- "$work_dir/meta-data" "$cidata_mnt/meta-data"
    cp -f -- "$template_stage_oscar" "$cidata_mnt/stage-oscar.sh"
    cp -f -- "$template_unpack_bundle" "$cidata_mnt/oscar-unpack-bundle.py"
    cp -f -- "$template_oscar_wizard" "$cidata_mnt/oscar-wizard"
    [[ -f $template_appliance_console ]] && cp -f -- "$template_appliance_console" "$cidata_mnt/oscar-appliance-console.py"
    [[ -f $template_capture_failure ]] && cp -f -- "$template_capture_failure" "$cidata_mnt/oscar-capture-install-failure.sh"
    [[ -f $template_installer_lib ]] && cp -f -- "$template_installer_lib" "$cidata_mnt/oscar-installer-lib.py"
    if [[ -d $template_locales_dir ]]; then
        mkdir -p "$cidata_mnt/locales"
        cp -f -- "$template_locales_dir"/*.json "$cidata_mnt/locales/"
    fi
    printf '%s\n' "$target_lang_val" >"$cidata_mnt/site-language"
    printf '%s\n' "$keyboard_layout_val" >"$cidata_mnt/site-keyboard"
    rm -rf "$cidata_mnt/.Spotlight-V100" "$cidata_mnt/.fseventsd" "$cidata_mnt/.Trashes" 2>/dev/null || true
    sync
    diskutil unmount "$cidata_mnt" >/dev/null

    info "Staging offline payload + seed files to $p_media (ExFAT OSCAR_MEDIA)..."
    diskutil mount -mountPoint "$media_mnt" "$p_media" >/dev/null
else
    for _w in {1..20}; do
        [[ -b $p_live && -b $p_cidata && -b $p_media ]] && break
        sleep 0.5
    done
    [[ -b $p_live && -b $p_cidata && -b $p_media ]] || fail "Expected partitions $p_live, $p_cidata, and $p_media did not appear."
    info "Formatting $p_live (FAT32 UBUNTU_LIVE) and copying signed Ubuntu ISO files..."
    mkfs.vfat -F 32 -n UBUNTU_LIVE "$p_live" >/dev/null
    mount "$p_live" "$live_mnt"
    copy_iso_tree_to_fat32 "$iso_mnt" "$live_mnt"
    info "Patching $live_mnt/boot/grub/grub.cfg for unattended autoinstall + USB-NVMe stability quirks..."
    patch_grub_cfg_for_autoinstall "$live_mnt/boot/grub/grub.cfg"
    sync
    umount "$live_mnt"
    umount "$iso_mnt"

    info "Formatting $p_cidata (FAT32 CIDATA) and staging cloud-init autoinstall profile + standalone helpers..."
    mkfs.vfat -F 32 -n CIDATA "$p_cidata" >/dev/null
    mount "$p_cidata" "$cidata_mnt"
    cp -f -- "$work_dir/user-data" "$cidata_mnt/user-data"
    cp -f -- "$work_dir/meta-data" "$cidata_mnt/meta-data"
    cp -f -- "$template_stage_oscar" "$cidata_mnt/stage-oscar.sh"
    cp -f -- "$template_unpack_bundle" "$cidata_mnt/oscar-unpack-bundle.py"
    cp -f -- "$template_oscar_wizard" "$cidata_mnt/oscar-wizard"
    [[ -f $template_appliance_console ]] && cp -f -- "$template_appliance_console" "$cidata_mnt/oscar-appliance-console.py"
    [[ -f $template_capture_failure ]] && cp -f -- "$template_capture_failure" "$cidata_mnt/oscar-capture-install-failure.sh"
    [[ -f $template_installer_lib ]] && cp -f -- "$template_installer_lib" "$cidata_mnt/oscar-installer-lib.py"
    if [[ -d $template_locales_dir ]]; then
        mkdir -p "$cidata_mnt/locales"
        cp -f -- "$template_locales_dir"/*.json "$cidata_mnt/locales/"
    fi
    printf '%s\n' "$target_lang_val" >"$cidata_mnt/site-language"
    printf '%s\n' "$keyboard_layout_val" >"$cidata_mnt/site-keyboard"
    sync
    umount "$cidata_mnt"

    info "Formatting $p_media (OSCAR_MEDIA) and staging offline payload + seed files..."
    if command -v mkfs.exfat >/dev/null 2>&1; then
        mkfs.exfat -L OSCAR_MEDIA "$p_media" >/dev/null
    elif command -v mkfs.ntfs >/dev/null 2>&1; then
        mkfs.ntfs -f -Q -L OSCAR_MEDIA "$p_media" >/dev/null
    else
        mkfs.ext4 -F -L OSCAR_MEDIA "$p_media" >/dev/null
    fi

    mount "$p_media" "$media_mnt"
fi
mkdir -p "$media_mnt/seed"

verified_bundle_sha=''
declare -a bundled_manuals_copied=()
if [[ -n $offline_bundle ]]; then
    bundle_base=$(basename -- "$offline_bundle")
    info "Copying $bundle_base to OSCAR_MEDIA and verifying SHA-256 on USB..."
    cp -f -- "$offline_bundle" "$media_mnt/$bundle_base"
    if [[ -f "${offline_bundle}.sha256" ]]; then
        cp -f -- "${offline_bundle}.sha256" "$media_mnt/${bundle_base}.sha256"
    else
        (cd "$media_mnt" && sha256_write_file "$bundle_base" "${bundle_base}.sha256")
    fi
    (cd "$media_mnt" && sha256_check_file "${bundle_base}.sha256")
    verified_bundle_sha=$(awk '{print $1; exit}' "$media_mnt/${bundle_base}.sha256" | tr -d '\r')
    bundle_dir=$(dirname -- "$offline_bundle")
    for extra_doc in \
        "$bundle_dir"/OSCAR-*-Administrator-Operator-Manual-*.pdf \
        "$bundle_dir"/OSCAR-*-SHA256SUMS.txt \
        "$release_dir/documentation/operator-manual"/OSCAR-*-Administrator-Operator-Manual-*.pdf; do
        if [[ -f $extra_doc ]]; then
            doc_base=$(basename -- "$extra_doc")
            cp -f -- "$extra_doc" "$media_mnt/$doc_base"
            bundled_manuals_copied+=("$doc_base")
        fi
    done
fi

if [[ -n $seed_dir ]]; then
    cp -a -- "$seed_dir/." "$media_mnt/seed/"
fi
for sf in "${seed_files[@]+"${seed_files[@]}"}"; do
    cp -f -- "$sf" "$media_mnt/seed/$(basename -- "$sf")"
done
if [[ -n $lanes_file ]]; then
    cp -f -- "$lanes_file" "$media_mnt/seed/$(basename -- "$lanes_file")"
fi
if [[ -n $oscar_admin_pw_hash ]]; then
    printf '%s\n' "$oscar_admin_pw_hash" >"$media_mnt/seed/oscar-admin-password.txt"
    chmod 0600 "$media_mnt/seed/oscar-admin-password.txt" 2>/dev/null || true
fi
if $auto_init_oscar; then
    cat >"$media_mnt/seed/auto-provision.env" <<EOF
AUTO_INIT_OSCAR=true
OSCAR_HOSTNAME=$hostname_val
OSCAR_HTTPS_PORT=443
EOF
    chmod 0600 "$media_mnt/seed/auto-provision.env" 2>/dev/null || true
fi

if [[ $install_profile == desktop ]]; then
    readme_profile_label="Ubuntu Desktop + Local Firefox (Standalone Workstation)"
    readme_desktop_account_line="Local Operator:  $operator_user_val (non-sudo, non-docker local browser account; password on local One-Sheet PDF)"
    readme_step3="  3. Ubuntu Desktop Minimal + Local Firefox installs automatically onto the internal
     NVMe/SSD (100% LVM capacity, USB drives excluded, USB-NVMe stability quirks enabled)
     and stages OSCAR into /srv/oscar/ (verified and unpacked on first boot)."
    readme_step5="  5. Sign in to the GNOME desktop as admin '$username_val' and double-click
     'OSCAR-First-Boot-Setup' on the Desktop (or open a terminal and run: sudo oscar-wizard)
     to install Docker Engine, OpenSSH server, and OSCAR completely offline.
     Once initialized, day-to-day operators sign in as '$operator_user_val' and double-click
     'OSCAR Console' on the Desktop (local Firefox automatically trusts OSCAR HTTPS)."
else
    readme_profile_label="Ubuntu Server (Headless — Dedicated Portal)"
    readme_desktop_account_line=""
    readme_step3="  3. Ubuntu Server LTS installs automatically onto the internal NVMe/SSD
     (100% LVM capacity, USB drives excluded, USB-NVMe stability quirks enabled)
     and stages OSCAR into /srv/oscar/ (verified and unpacked on first boot)."
    readme_step5="  5. Log in as '$username_val' — the interactive OSCAR First-Boot Provisioning
     Wizard launches automatically so you can:
       - Optimize the Ubuntu host offline (Docker, sysctl, UFW, USB-NVMe quirks)
       - Restore from a Continual/Occasional USB NVMe Backup drive (including optional
         Safe Bench / DR Clone Isolation when testing while a live portal is active)
       - Restore from a Single-Snapshot Backup
       - Import a saved config.json, lanes.csv spreadsheet, or .pmtiles basemap
       - Run a clean site installation (with optional static IP staging)
     You can also re-open the wizard anytime via: sudo oscar-wizard"
fi

cat >"$media_mnt/README-BARE-METAL-INSTALL.txt" <<EOF
OSCAR Bare-Metal Ubuntu Offline Autoinstall USB
===============================================
Generated UTC:   $(date -u +%Y-%m-%dT%H:%M:%SZ)
Install Profile: $readme_profile_label
Target Hostname: $hostname_val
Admin Username:  $username_val
Target Language: $target_lang_val (keyboard: $keyboard_layout_val, timezone: $timezone_val)
${readme_desktop_account_line:+$readme_desktop_account_line
}
Interactive 11-Language Handover Guide (Offline, Zero Passwords):
  Open OSCAR-Handover-Guide.html on this USB drive in any browser to read
  all setup and BIOS steps in any of OSCAR's 11 supported languages.

How to Install on Bare-Metal Server / Workstation:
  1. Insert this USB drive into the target x86-64 machine (no internet needed).
  2. Power on and select this USB drive from the UEFI/BIOS One-Time Boot Menu.
$readme_step3
  4. Remove this USB drive when prompted at the end of installation and press Enter.
$readme_step5

Hardware Power Tip for 1-4 TB M.2 NVMe USB Backup Enclosures:
  High-capacity PCIe NVMe USB enclosures draw 6-8W inrush at spin-up. Connect them
  via a mains-powered USB 3.2 Gen 2 hub/dock or a dedicated rear/15W USB-C port
  rather than a 4.5W laptop USB-A port or a shared dual USB-C port next to another
  USB-C dongle.
EOF

# Write zero-password 11-language Interactive Handover Guide HTML onto USB OSCAR_MEDIA
if ! $no_handover_html && [[ -f $template_installer_lib && -d $template_locales_dir ]]; then
    python3 -c 'import json,sys; print(json.dumps({"hostname":sys.argv[1],"installProfile":sys.argv[2],"username":sys.argv[3],"operatorUser":sys.argv[4],"targetLanguage":sys.argv[5],"keyboardLayout":sys.argv[6],"timezone":sys.argv[7],"autoInitOscar":(sys.argv[8]=="true"),"bundleName":sys.argv[9],"bundleSha256":sys.argv[10],"isoName":sys.argv[11],"lanesFile":sys.argv[12]}))' \
        "$hostname_val" "$install_profile" "$username_val" "$operator_user_val" "$target_lang_val" "$keyboard_layout_val" "$timezone_val" "$auto_init_oscar" "$(basename -- "${offline_bundle:-}")" "$verified_bundle_sha" "$(basename -- "${iso_path:-}")" "$(basename -- "${lanes_file:-}")" \
        | python3 "$template_installer_lib" render-handover-html --output "$media_mnt/OSCAR-Handover-Guide.html" >/dev/null || warn "Could not emit USB 11-language Handover Guide HTML"
fi

sync
if [[ $host_os == Darwin ]]; then
    rm -rf "$media_mnt/.Spotlight-V100" "$media_mnt/.fseventsd" "$media_mnt/.Trashes" 2>/dev/null || true
    sync
    diskutil unmount "$media_mnt" >/dev/null
    if [[ -n $darwin_img_dev ]]; then
        darwin_detach_image "$darwin_img_dev"
        darwin_img_dev=''
    elif [[ -n ${real_dev:-} ]]; then
        diskutil eject "$real_dev" >/dev/null 2>&1 || diskutil unmountDisk force "$real_dev" >/dev/null 2>&1 || true
    fi
else
    umount "$media_mnt"
    if [[ -n $loop_dev ]]; then
        losetup -d "$loop_dev"
        loop_dev=''
    elif [[ -n ${real_dev:-} && -b $real_dev ]]; then
        udevadm settle 2>/dev/null || sleep 1
        for mp_dev in $(lsblk -lnpo NAME "$real_dev" | tail -n +2); do
            umount "$mp_dev" 2>/dev/null || true
        done
    fi
fi
sync

saved_one_sheet_pdf=''
saved_handover_html=''
if ! $no_one_sheet_pdf; then
    saved_one_sheet_pdf=${one_sheet_pdf_path:-$(resolve_default_one_sheet_pdf_path "$hostname_val")}
    target_sheet_desc="${output_image:-${real_dev:-$write_target}${dev_desc:+ ($dev_desc)}}"
    info "Generating printable Technician Handover One-Sheet PDF on local workstation (0600, never stored on USB)..."
    emit_one_sheet_pdf_from_state "$saved_one_sheet_pdf" "$target_sheet_desc" "$verified_bundle_sha" "${bundled_manuals_copied[@]+"${bundled_manuals_copied[@]}"}"
fi
if ! $no_handover_html && [[ -f $template_installer_lib && -d $template_locales_dir ]]; then
    if [[ -n $handover_html_path ]]; then
        saved_handover_html=$handover_html_path
    elif [[ -n $saved_one_sheet_pdf ]]; then
        saved_handover_html="${saved_one_sheet_pdf%.pdf}.html"
    fi
    if [[ -n $saved_handover_html ]]; then
        info "Generating 11-language Interactive Handover Guide HTML on local workstation (0600, never stored on USB)..."
        printf '%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0%s\0' \
            "$hostname_val" "$install_profile" "$username_val" "$operator_user_val" \
            "$target_lang_val" "$keyboard_layout_val" "$timezone_val" "$auto_init_oscar" \
            "$(basename -- "${offline_bundle:-}")" "$verified_bundle_sha" "$(basename -- "${iso_path:-}")" \
            "$(basename -- "${lanes_file:-}")" "$linux_pw_for_sheet" "$oscar_web_pw_for_sheet" \
            "$operator_pw_for_sheet" "$luks_passphrase" \
            | python3 -c '
import json, sys
p = [x.decode("utf-8", "replace") for x in sys.stdin.buffer.read().split(b"\x00")]
keys = ["hostname","installProfile","username","operatorUser","targetLanguage","keyboardLayout","timezone","autoInitOscar","bundleName","bundleSha256","isoName","lanesFile","linuxPasswordPlain","oscarWebPasswordPlain","operatorPasswordPlain","luksPassphrase"]
obj = {k: (p[i] if i < len(p) else "") for i, k in enumerate(keys)}
obj["autoInitOscar"] = (obj["autoInitOscar"] == "true")
sys.stdout.write(json.dumps(obj))
' | python3 "$template_installer_lib" render-handover-html --output "$saved_handover_html" --include-secrets >/dev/null || warn "Could not emit local 11-language Handover Guide HTML"
        if [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root && -f $saved_handover_html ]]; then
            chown "${SUDO_USER}:" "$saved_handover_html" 2>/dev/null || true
        fi
    fi
fi
unset linux_pw_for_sheet operator_pw_for_sheet oscar_web_pw_for_sheet luks_passphrase

if $has_zenity; then
    if [[ -n $saved_one_sheet_pdf && -f $saved_one_sheet_pdf ]]; then
        if zenity --question --width=560 --title="OSCAR Autoinstall USB Ready" \
            --ok-label="Open One-Sheet PDF to Print" --cancel-label="Close" \
            --text="OSCAR Bare-Metal Autoinstall USB is ready on ${output_image:-$write_target}!\n\nPrintable Technician Handover One-Sheet PDF saved locally (NEVER written to USB):\n$saved_one_sheet_pdf\n\nOpen the PDF now to print for site handover?"; then
            if [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]] && command -v xdg-open >/dev/null 2>&1; then
                sudo -u "$SUDO_USER" DISPLAY="${DISPLAY:-}" WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-}" xdg-open "$saved_one_sheet_pdf" >/dev/null 2>&1 &
            elif command -v xdg-open >/dev/null 2>&1; then
                xdg-open "$saved_one_sheet_pdf" >/dev/null 2>&1 &
            fi
        fi
    else
        zenity --info --width=500 --title="OSCAR Autoinstall USB Ready" \
            --text="OSCAR Bare-Metal Autoinstall USB is ready on ${output_image:-$write_target}!\n\nSafe to eject and boot on the target x86-64 machine." || true
    fi
fi

info "SUCCESS: OSCAR Bare-Metal Autoinstall USB ready on ${output_image:-$write_target}."
if [[ -n $saved_one_sheet_pdf && -f $saved_one_sheet_pdf ]]; then
    info "TECHNICIAN ONE-SHEET PDF (local only, chmod 0600, NEVER stored on USB): $saved_one_sheet_pdf"
    info "Print this one-sheet for site handover and securely delete the digital copy afterwards."
fi
