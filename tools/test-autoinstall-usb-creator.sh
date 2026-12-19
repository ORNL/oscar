#!/usr/bin/env bash
# End-to-end validation for the standalone cross-platform
# oscar-<version>-autoinstall-usb-creator.zip release artifact.
set -Eeuo pipefail

repo_root=$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
version=${1:-$(sed -nE 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$repo_root/build.gradle" | head -n 1)}

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-test-usb-creator.XXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT HUP INT TERM

bash "$repo_root/tools/package-autoinstall-usb-creator.sh" "$version" "$work_dir/out"
zip_path="$work_dir/out/oscar-${version}-autoinstall-usb-creator.zip"
[[ -s $zip_path ]] || { printf 'FAIL: Missing creator zip: %s\n' "$zip_path" >&2; exit 1; }

file_size_bytes() {
    python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$1"
}

file_mode_octal() {
    python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "$1"
}

file_sha256() {
    python3 -c 'import hashlib,pathlib,sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$1"
}

verify_sha256sums() {
    local dir=$1
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$dir" && sha256sum --check --strict SHA256SUMS >/dev/null)
    else
        (cd "$dir" && shasum -a 256 --check SHA256SUMS >/dev/null)
    fi
}

# Ensure compact standalone size (< 512 KiB)
zip_bytes=$(file_size_bytes "$zip_path")
(( zip_bytes < 524288 )) || { printf 'FAIL: Creator zip unexpectedly large (%d bytes)\n' "$zip_bytes" >&2; exit 1; }

mkdir -p "$work_dir/unpack"
unzip -q "$zip_path" -d "$work_dir/unpack"
[[ $(find "$work_dir/unpack" -mindepth 1 -maxdepth 1 | wc -l) -eq 1 ]] || { printf 'FAIL: Zip must unpack to a single root directory.\n' >&2; exit 1; }

pkg_root="$work_dir/unpack/oscar-${version}-autoinstall-usb-creator"
[[ -d $pkg_root ]] || { printf 'FAIL: Expected root dir missing: %s\n' "$pkg_root" >&2; exit 1; }

verify_sha256sums "$pkg_root"

# Verify executable bits and CRLF/LF hygiene
for exec_script in \
    "$pkg_root/Install-OSCAR.command" \
    "$pkg_root/Install-OSCAR.sh" \
    "$pkg_root/oscar-installer-lib.py" \
    "$pkg_root/oscar-installer-server.py" \
    "$pkg_root/create-autoinstall-usb.sh" \
    "$pkg_root/oscar-firstboot-wizard.sh" \
    "$pkg_root/autoinstall/stage-oscar.sh" \
    "$pkg_root/autoinstall/oscar-unpack-bundle.py" \
    "$pkg_root/autoinstall/oscar-wizard" \
    "$pkg_root/autoinstall/oscar-appliance-console.py" \
    "$pkg_root/autoinstall/oscar-capture-install-failure.sh"; do
    [[ -x "$exec_script" ]] || { printf 'FAIL: %s must be executable.\n' "$exec_script" >&2; exit 1; }
    if grep -q $'\r$' "$exec_script"; then
        printf 'FAIL: %s must have LF line endings.\n' "$exec_script" >&2
        exit 1
    fi
done
bash -n "$pkg_root/Install-OSCAR.sh" "$pkg_root/Install-OSCAR.command" "$pkg_root/autoinstall/stage-oscar.sh" "$pkg_root/autoinstall/oscar-wizard" "$pkg_root/autoinstall/oscar-capture-install-failure.sh"
python3 -m py_compile "$pkg_root/oscar-installer-lib.py" "$pkg_root/oscar-installer-server.py" "$pkg_root/autoinstall/oscar-unpack-bundle.py" "$pkg_root/autoinstall/oscar-appliance-console.py"
grep -q $'\r$' "$pkg_root/create-autoinstall-usb.bat" || { printf 'FAIL: create-autoinstall-usb.bat must have CRLF line endings.\n' >&2; exit 1; }
grep -q $'\r$' "$pkg_root/Install-OSCAR.bat" || { printf 'FAIL: Install-OSCAR.bat must have CRLF line endings.\n' >&2; exit 1; }
[[ -f "$pkg_root/release-signing-pubkey.pem" && -f "$pkg_root/VERSION" && -f "$pkg_root/installer-ui/index.html" ]] || { printf 'FAIL: Missing release-signing-pubkey.pem, VERSION, or installer-ui/index.html.\n' >&2; exit 1; }

# Verify --help and --list-drives work from the standalone extracted folder (outside full OSCAR tree)
help_out=$(bash "$pkg_root/create-autoinstall-usb.sh" --help)
grep -Fq -- '--gui' <<<"$help_out"
grep -Fq -- '--profile' <<<"$help_out"
list_out=$(bash "$pkg_root/create-autoinstall-usb.sh" --list-drives)
grep -Fq 'Protected OS / OSCAR / backup disks' <<<"$list_out"

# Verify --render-user-data-only with --password-file + LUKS2 + --require-sudo-password + SSH keys only
printf 'StrongPortalAdmin!2026\n' > "$work_dir/pw.txt"
printf 'StrongLuksDiskPass!2026\n' > "$work_dir/luks.txt"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyForStandaloneCreatorTest admin@portal\n' > "$work_dir/id_ed25519.pub"

bash "$pkg_root/create-autoinstall-usb.sh" \
    --hostname portal-gate-01 \
    --username siteadmin \
    --password-file "$work_dir/pw.txt" \
    --luks-passphrase-file "$work_dir/luks.txt" \
    --require-sudo-password \
    --ssh-key-file "$work_dir/id_ed25519.pub" \
    --ssh-keys-only \
    --render-user-data-only "$work_dir/rendered-user-data.yaml"

grep -Fq 'hostname: portal-gate-01' "$work_dir/rendered-user-data.yaml"
grep -Fq 'username: siteadmin' "$work_dir/rendered-user-data.yaml"
grep -Eq 'password: "\$6\$[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}"' "$work_dir/rendered-user-data.yaml"
grep -Fq '"StrongLuksDiskPass!2026"' "$work_dir/rendered-user-data.yaml"
grep -Fq 'allow-pw: false' "$work_dir/rendered-user-data.yaml"
grep -Fq 'PasswordAuthentication no' "$work_dir/rendered-user-data.yaml"
grep -Fq 'oscar-autoprovision.service' "$work_dir/rendered-user-data.yaml"
grep -Fq 'stage-oscar.sh" "siteadmin"' "$work_dir/rendered-user-data.yaml"
if grep -Fq '<<"PYZ"' "$work_dir/rendered-user-data.yaml"; then
    printf 'FAIL: user-data.yaml must delegate extraction to standalone CIDATA scripts, not inline PYZ heredocs.\n' >&2
    exit 1
fi
# Curtin runs each string late-command with sh -c. Replay the ones that wrap a script in
# bash -euc / bash -c '...' against recording stubs: the outer shell must hand exactly one intact
# script to bash/curtin and run nothing itself, and every inner script must parse as valid bash.
python3 - "$work_dir/rendered-user-data.yaml" "$work_dir/late-command-stubs" <<'PY'
import os, pathlib, re, stat, subprocess, sys

lines = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
start = next(i for i, l in enumerate(lines) if l.strip() == "late-commands:")
base = len(lines[start]) - len(lines[start].lstrip())
commands, i = [], start + 1
while i < len(lines):
    line = lines[i]
    if line.strip() and len(line) - len(line.lstrip()) <= base:
        break
    item = re.match(r"^(\s*)- \|\s*$", line)
    i += 1
    if not item:
        continue
    body, indent = [], None
    while i < len(lines):
        cur = lines[i]
        if cur.strip():
            cur_indent = len(cur) - len(cur.lstrip())
            if cur_indent <= len(item.group(1)):
                break
            indent = cur_indent if indent is None else indent
        body.append(cur[indent:] if indent is not None and cur.strip() else "")
        i += 1
    commands.append("\n".join(body).rstrip("\n") + "\n")

nested = [c for c in commands if re.match(r"(bash -(?:euc|c)|curtin in-target .*-- bash -euc) '", c)]
assert len(nested) >= 3, f"expected usb-quirks, stage-oscar, and first-boot wizard late-commands, found {len(nested)}"

stub_dir = pathlib.Path(sys.argv[2])
stub_dir.mkdir()
for name in ("bash", "curtin", "touch", "chmod", "mkdir", "ln", "cat"):
    stub = stub_dir / name
    stub.write_text('#!/bin/sh\nprintf "%s\\n" "$(basename "$0")" >>"$STUB_LOG"\n'
                    'for a in "$@"; do last=$a; done\nprintf "%s" "$last" >"$STUB_LAST"\n')
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
log, last = stub_dir / "calls.log", stub_dir / "last-arg"
found_stage = False
for cmd in nested:
    log.write_text("")
    env = dict(os.environ, PATH=f"{stub_dir}:/usr/bin:/bin", STUB_LOG=str(log), STUB_LAST=str(last))
    res = subprocess.run(["/bin/sh", "-c", cmd], env=env, capture_output=True, text=True)
    calls = log.read_text().split()
    assert res.returncode == 0 and calls in (["bash"], ["curtin"]), (
        f"late-command does not reach its inner shell as one script (calls={calls}, rc={res.returncode}, "
        f"stderr={res.stderr.strip()[:200]!r}): {cmd.splitlines()[0]!r}")
    inner = last.read_text()
    syntax = subprocess.run(["bash", "-n"], input=inner, capture_output=True, text=True)
    assert syntax.returncode == 0, f"late-command script is not valid bash: {syntax.stderr.strip()}"
    if 'stage-oscar.sh" "siteadmin"' in inner:
        found_stage = True
        assert not re.search(r"\bchown\b", inner), (
            "offline staging late-command must not call unguarded chown before cloud-init creates the login account"
        )
assert found_stage, "fail-soft stage-oscar.sh late-command with custom username not found"
PY
# Verify macOS 26+/27+ diskutil image attach preference (with hdiutil fallback on older macOS)
grep -Fq 'diskutil image attach' "$pkg_root/create-autoinstall-usb.sh" || { printf 'FAIL: create-autoinstall-usb.sh must prefer diskutil image attach on modern macOS.\n' >&2; exit 1; }
grep -Fq 'darwin_attach_image' "$pkg_root/create-autoinstall-usb.sh" || { printf 'FAIL: create-autoinstall-usb.sh missing darwin_attach_image helper.\n' >&2; exit 1; }

# Verify create-autoinstall-usb.sh remains compatible with macOS stock Bash 3.2 (no Bash 4+ builtins)
if grep -En '^\s*(local|declare)\s+-A\b|\b(mapfile|readarray)\b|\$\{[A-Za-z_][A-Za-z0-9_]*,,' "$pkg_root/create-autoinstall-usb.sh"; then
    printf 'FAIL: create-autoinstall-usb.sh contains Bash 4+ syntax incompatible with stock macOS Bash 3.2.\n' >&2
    exit 1
fi
if grep -Fq 'NOPASSWD:ALL' "$work_dir/rendered-user-data.yaml"; then
    printf 'FAIL: NOPASSWD:ALL must be omitted when --require-sudo-password is set.\n' >&2
    exit 1
fi
if grep -Fq 'StrongPortalAdmin!2026' "$work_dir/rendered-user-data.yaml"; then
    printf 'FAIL: Plaintext Linux password leaked into rendered user-data.\n' >&2
    exit 1
fi

# Verify omitting --password-file generates a random per-USB SHA-512 hash (never the public template default)
bash "$pkg_root/create-autoinstall-usb.sh" \
    --hostname portal-gate-02 \
    --username siteadmin \
    --render-user-data-only "$work_dir/rendered-random-pw.yaml"
if grep -Fq '$6$oscar3110field$' "$work_dir/rendered-random-pw.yaml"; then
    printf 'FAIL: Omitting --password-file left hardcoded template default hash active.\n' >&2
    exit 1
fi
grep -Eq 'password: "\$6\$[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}"' "$work_dir/rendered-random-pw.yaml"

# Verify PBKDF2 hashing for initial OSCAR web admin password matches OSCAR PBKDF2WithHmacSHA256 (310,000 iters) format
python3 - "$pkg_root/create-autoinstall-usb.sh" <<'PY'
import base64, hashlib, subprocess, sys

script = sys.argv[1]
pw = "TurnkeyPortal!2026#Admin"
cmd = f'eval "$(sed -n "/^hash_oscar_pbkdf2_password()/,/^}}/p" "{script}")"; hash_oscar_pbkdf2_password "{pw}"'
line = subprocess.check_output(["bash", "-c", cmd], text=True).strip()
assert line.startswith("# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:"), f"Unexpected header: {line}"
assert pw not in line, "Plaintext password leaked!"
parts = line.split(":")
# ['# PBKDF2_PREENCODED', 'PBKDF2WithHmacSHA256', '310000', b64_salt, b64_dk]
assert len(parts) == 5, f"Unexpected parts: {parts}"
salt = base64.b64decode(parts[3])
dk = base64.b64decode(parts[4])
assert len(salt) == 16 and len(dk) == 32
expected = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"), salt, 310000, dklen=32)
assert dk == expected, "PBKDF2-SHA256 derived key mismatch!"
PY

# Verify stage_spreadsheet_csv returns bare bucket object key (never 'spreadsheets/' prefix)
grep -Fq 'printf '\''%s'\'' "$norm_csv"' "$pkg_root/oscar-firstboot-wizard.sh"

# Verify printable 1-page Technician Handover One-Sheet PDF generation (pure Python stdlib, 0600, special-char escaping)
mkdir -p "$work_dir/pdf-seed"
printf 'P@ss(word)\\#2026!Lin\n' > "$work_dir/pdf-linux-pw.txt"
printf 'Luks(Disk)\\Passphrase!2026\n' > "$work_dir/pdf-luks.txt"
printf 'OscarWeb(Admin)\\#2026!\n' > "$work_dir/pdf-web-pw.txt"
printf 'Name,UniqueID,AutoStart\nLane 01,lane-01,true\n' > "$work_dir/pdf-lanes.csv"
cp "$pkg_root/site-network.example.env" "$work_dir/pdf-seed/site-network.env"
printf 'BackupVault(Key)\\2026!Sec\n' > "$work_dir/pdf-seed/backup-key.txt"
printf 'mock-iso\n' > "$work_dir/ubuntu-24.04.5-live-server-amd64.iso"
printf 'mock-bundle\n' > "$work_dir/oscar-${version}-ubuntu-x86_64-offline-full.zip"
expected_bundle_sha=$(file_sha256 "$work_dir/oscar-${version}-ubuntu-x86_64-offline-full.zip")

bash "$pkg_root/create-autoinstall-usb.sh" \
    --iso "$work_dir/ubuntu-24.04.5-live-server-amd64.iso" \
    --offline-bundle "$work_dir/oscar-${version}-ubuntu-x86_64-offline-full.zip" \
    --hostname portal-gate-01 \
    --username siteadmin \
    --password-file "$work_dir/pdf-linux-pw.txt" \
    --luks-passphrase-file "$work_dir/pdf-luks.txt" \
    --require-sudo-password \
    --ssh-key-file "$work_dir/id_ed25519.pub" \
    --ssh-keys-only \
    --oscar-admin-password-file "$work_dir/pdf-web-pw.txt" \
    --lanes-file "$work_dir/pdf-lanes.csv" \
    --auto-init-oscar \
    --seed-dir "$work_dir/pdf-seed" \
    --render-one-sheet-pdf-only "$work_dir/handover.pdf"

[[ -s "$work_dir/handover.pdf" ]] || { printf 'FAIL: Missing generated Technician One-Sheet PDF.\n' >&2; exit 1; }
pdf_mode=$(file_mode_octal "$work_dir/handover.pdf")
[[ $pdf_mode == "600" ]] || { printf 'FAIL: Technician One-Sheet PDF permissions must be 600 (got %s).\n' "$pdf_mode" >&2; exit 1; }

python3 - "$work_dir/handover.pdf" "$expected_bundle_sha" <<'PY'
import pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_bytes()
expected_sha = sys.argv[2]
assert raw.startswith(b"%PDF-1.4\n"), "Missing %PDF-1.4 header"
assert b"xref\n" in raw and b"startxref\n" in raw and raw.endswith(b"%%EOF\n"), "Invalid PDF xref/EOF structure"
text = raw.decode("latin-1")
for needle in [
    "TECHNICIAN ONE-SHEET",
    r"Ubuntu Server \(Headless -- Dedicated Portal\)",
    "portal-gate-01",
    "siteadmin",
    r"P@ss\(word\)\\#2026!Lin",
    r"Luks\(Disk\)\\Passphrase!2026",
    r"OscarWeb\(Admin\)\\#2026!",
    r"BackupVault\(Key\)\\2026!Sec",
    "198.51.100.10/24",
    "203.0.113.10/24",
    expected_sha,
    "pdf-lanes.csv",
    "NEVER written to the USB drive",
    "FIELD DEPLOYMENT SIGN-OFF",
    "/Count 2",
    "DO NOT CHANGE THESE BIOS / UEFI SETTINGS",
    "PRE-BOOT BIOS / UEFI CHECKLIST",
    "Intel VMD",
    "H.265/HEVC",
    "Compact WSL 2 VHDX",
]:
    assert needle in text, f"Missing expected One-Sheet PDF token: {needle}"
PY

# Verify Standalone All-in-One Workstation (--profile desktop) user-data, validation, GRUB patching, and One-Sheet PDF
printf 'OperatorDesk(Pass)\\!2026\n' > "$work_dir/op-pw.txt"
bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --hostname desktop-station-01 \
    --username siteadmin \
    --password-file "$work_dir/pw.txt" \
    --operator-user oscarop \
    --operator-password-file "$work_dir/op-pw.txt" \
    --ssh-key-file "$work_dir/id_ed25519.pub" \
    --render-user-data-only "$work_dir/rendered-desktop-user-data.yaml"

python3 - "$work_dir/rendered-desktop-user-data.yaml" "$work_dir/desktop-late-stubs" <<'PY'
import os, pathlib, re, stat, subprocess, sys, yaml

raw_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "OperatorDesk(Pass)\\!2026" not in raw_text, "Plaintext operator password leaked into rendered desktop user-data!"

doc = yaml.safe_load(raw_text)
ai = doc["autoinstall"]
assert ai["source"]["id"] == "ubuntu-desktop-minimal", f"Unexpected source.id: {ai['source']}"
assert ai["network"]["renderer"] == "NetworkManager", f"Missing NetworkManager renderer: {ai['network']}"
assert ai["ssh"]["install-server"] is False, f"Desktop ssh.install-server must be False: {ai['ssh']}"

late_cmds = [c for c in ai["late-commands"] if isinstance(c, str)]
joined_late = "\n".join(late_cmds)

for needle in [
    "/etc/oscar/install-profile",
    'useradd -m -s /bin/bash -c "OSCAR Local Operator" oscarop',
    "chpasswd -e",
    "/home/siteadmin/.ssh/authorized_keys",
    "/usr/local/bin/oscar-open-console",
    "/usr/share/applications/oscar-console.desktop",
    "/etc/skel/Desktop/OSCAR-Console.desktop",
    "/home/oscarop/Desktop/OSCAR-Console.desktop",
    "/home/siteadmin/Desktop/OSCAR-First-Boot-Setup.desktop",
    "gnome-terminal -- /usr/local/bin/oscar-wizard",
    "ptyxis -- /usr/local/bin/oscar-wizard",
    "/usr/local/libexec/oscar-trust-desktop-launchers.sh",
    "/etc/xdg/autostart/oscar-trust-desktop-launchers.desktop",
    "metadata::trusted true",
    "gnome-initial-setup-done",
    "upgrade-26.04-done",
    "/etc/dconf/profile/user",
    "/etc/dconf/db/local.d/00-oscar-workstation",
    "sleep-inactive-ac-type='nothing'",
    "sleep-inactive-ac-timeout=0",
    "no-show-notifications=true",
    "/home/oscarop/.config/autostart/update-notifier.desktop",
    "Hidden=true",
    "/etc/firefox/policies/policies.json",
    "OverrideFirstRunPage",
    "DontCheckDefaultBrowser",
    "ManagedBookmarks",
    "https://desktop-station-01/",
    "https://desktop-station-01/admin/",
]:
    assert needle in joined_late, f"Missing expected desktop late-command content: {needle}"

# Verify SHA-512 crypt hash for oscarop is staged via chpasswd -e
assert re.search(r"^oscarop:\$6\$[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}$", joined_late, re.M), (
    "Missing valid SHA-512 chpasswd -e entry for oscarop"
)

# Verify oscarop is NEVER added to sudo, adm, or docker
for bad_re in [
    r"(?:usermod|useradd|adduser)\b[^\n]*\b(?:sudo|adm|docker)\b[^\n]*\boscarop\b",
    r"(?:usermod|useradd|adduser)\b[^\n]*\boscarop\b[^\n]*\b(?:sudo|adm|docker)\b",
    r"oscarop\s+ALL=",
]:
    assert not re.search(bad_re, joined_late), f"Forbidden privilege grant for oscarop matched: {bad_re}"

# Verify every desktop bash -euc late-command passes /bin/sh -c single-arg delivery and bash -n syntax check
stub_dir = pathlib.Path(sys.argv[2])
stub_dir.mkdir()
for name in ("bash", "curtin", "sh"):
    stub = stub_dir / name
    stub.write_text('#!/bin/sh\nprintf "%s\\n" "$(basename "$0")" >>"$STUB_LOG"\n'
                    'for a in "$@"; do last=$a; done\nprintf "%s" "$last" >"$STUB_LAST"\n')
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
log, last = stub_dir / "calls.log", stub_dir / "last-arg"

desktop_bash_cmds = [c for c in late_cmds if "oscar-open-console" in c]
assert len(desktop_bash_cmds) == 1, f"Expected 1 desktop bash -euc block, found {len(desktop_bash_cmds)}"
log.write_text("")
env = dict(os.environ, PATH=f"{stub_dir}:/usr/bin:/bin", STUB_LOG=str(log), STUB_LAST=str(last))
res = subprocess.run(["/bin/sh", "-c", desktop_bash_cmds[0]], env=env, capture_output=True, text=True)
assert res.returncode == 0 and log.read_text().split() == ["curtin"], f"Desktop bash late-command broke outer sh: {res.stderr}"
inner_bash = last.read_text()
syn = subprocess.run(["bash", "-n"], input=inner_bash, capture_output=True, text=True)
assert syn.returncode == 0, f"Desktop inner bash script failed bash -n: {syn.stderr}"

dconf_cmds = [c for c in late_cmds if "00-oscar-workstation" in c]
assert len(dconf_cmds) == 1, f"Expected 1 desktop dconf late-command, found {len(dconf_cmds)}"
log.write_text("")
res2 = subprocess.run(["/bin/sh", "-c", dconf_cmds[0]], env=env, capture_output=True, text=True)
assert res2.returncode == 0 and log.read_text().split() == ["curtin"], f"Desktop dconf late-command broke outer sh: {res2.stderr}"
inner_sh = last.read_text()
assert "sleep-inactive-ac-type='nothing'" in inner_sh, f"dconf single quotes stripped by outer sh: {inner_sh}"
syn2 = subprocess.run(["/bin/sh", "-n"], input=inner_sh, capture_output=True, text=True)
assert syn2.returncode == 0, f"Desktop dconf inner sh failed sh -n: {syn2.stderr}"
PY

# Verify --profile desktop auto-generates a valid $6$ operator hash when no operator password flag is supplied
bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --hostname desktop-station-02 \
    --username siteadmin \
    --render-user-data-only "$work_dir/rendered-desktop-autogen.yaml"
grep -Eq '^      oscarop:\$6\$[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}$' "$work_dir/rendered-desktop-autogen.yaml"

# Verify --profile desktop fail-closed validations
if bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --operator-user oscaradmin \
    --render-user-data-only "$work_dir/should-fail-1.yaml" >/dev/null 2>&1; then
    printf 'FAIL: --profile desktop --operator-user oscaradmin (matching admin user) must fail closed.\n' >&2
    exit 1
fi
if bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --username siteadmin \
    --operator-user siteadmin \
    --render-user-data-only "$work_dir/should-fail-2.yaml" >/dev/null 2>&1; then
    printf 'FAIL: --profile desktop with operator user equal to custom admin user must fail closed.\n' >&2
    exit 1
fi
if bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --operator-user root \
    --render-user-data-only "$work_dir/should-fail-3.yaml" >/dev/null 2>&1; then
    printf 'FAIL: --profile desktop --operator-user root must fail closed.\n' >&2
    exit 1
fi
if bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile bogus \
    --render-user-data-only "$work_dir/should-fail-4.yaml" >/dev/null 2>&1; then
    printf 'FAIL: Invalid --profile value must fail closed.\n' >&2
    exit 1
fi
printf 'short9chr\n' > "$work_dir/short-op.txt"
if bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --operator-password-file "$work_dir/short-op.txt" \
    --render-user-data-only "$work_dir/should-fail-5.yaml" >/dev/null 2>&1; then
    printf 'FAIL: --operator-password-file shorter than 10 chars must fail closed.\n' >&2
    exit 1
fi
printf 'GoodPrefix\x07CtrlChar!\n' > "$work_dir/ctrl-op.txt"
if bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --operator-password-file "$work_dir/ctrl-op.txt" \
    --render-user-data-only "$work_dir/should-fail-6.yaml" >/dev/null 2>&1; then
    printf 'FAIL: --operator-password-file containing control chars must fail closed.\n' >&2
    exit 1
fi
if bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --operator-password-hash 'not-a-sha512-hash' \
    --render-user-data-only "$work_dir/should-fail-7.yaml" >/dev/null 2>&1; then
    printf 'FAIL: Invalid --operator-password-hash must fail closed.\n' >&2
    exit 1
fi

# Verify --patch-grub-cfg-only on BOTH realistic Ubuntu Desktop and Server grub.cfg files + idempotency
cat > "$work_dir/desktop-grub.cfg" <<'EOF'
set timeout=30

loadfont unicode

menuentry "Try or Install Ubuntu" {
	set gfxpayload=keep
	linux	/casper/vmlinuz quiet splash ---
	initrd	/casper/initrd
}
menuentry "Try or Install Ubuntu 26.04" {
	set gfxpayload=keep
	linux	/casper/vmlinuz --- quiet splash
	initrd	/casper/initrd
}
menuentry "Ubuntu (HWE kernel)" {
	set gfxpayload=keep
	linux	/casper/hwe-vmlinuz quiet splash ---
	initrd	/casper/hwe-initrd
}
EOF

cat > "$work_dir/server-grub.cfg" <<'EOF'
set timeout=30

menuentry "Try or Install Ubuntu Server" {
	set gfxpayload=keep
	linux	/casper/vmlinuz  ---
	initrd	/casper/initrd
}
EOF

bash "$pkg_root/create-autoinstall-usb.sh" --patch-grub-cfg-only "$work_dir/desktop-grub.cfg"
cp -f "$work_dir/desktop-grub.cfg" "$work_dir/desktop-grub-pass1.cfg"
bash "$pkg_root/create-autoinstall-usb.sh" --patch-grub-cfg-only "$work_dir/desktop-grub.cfg"
cmp -s "$work_dir/desktop-grub-pass1.cfg" "$work_dir/desktop-grub.cfg" || {
    printf 'FAIL: --patch-grub-cfg-only was not idempotent on desktop grub.cfg.\n' >&2
    exit 1
}

bash "$pkg_root/create-autoinstall-usb.sh" --patch-grub-cfg-only "$work_dir/server-grub.cfg"
cp -f "$work_dir/server-grub.cfg" "$work_dir/server-grub-pass1.cfg"
bash "$pkg_root/create-autoinstall-usb.sh" --patch-grub-cfg-only "$work_dir/server-grub.cfg"
cmp -s "$work_dir/server-grub-pass1.cfg" "$work_dir/server-grub.cfg" || {
    printf 'FAIL: --patch-grub-cfg-only was not idempotent on server grub.cfg.\n' >&2
    exit 1
}

python3 - "$work_dir/desktop-grub.cfg" "$work_dir/server-grub.cfg" <<'PY'
import pathlib, sys

quirks = (
    "autoinstall ds=nocloud "
    "usb-storage.quirks=0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u "
    "usbcore.quirks=0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k"
)

desk = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "set timeout=5" in desk and "set timeout=30" not in desk, f"Desktop timeout not patched: {desk}"
assert desk.count("autoinstall") == 3, f"Expected exactly 3 autoinstall entries in desktop grub.cfg: {desk}"
assert f"/casper/vmlinuz quiet splash {quirks} ---" in desk, f"Desktop vmlinuz line malformed: {desk}"
assert f"/casper/vmlinuz {quirks} --- quiet splash" in desk, f"Ubuntu 26.04 Desktop --- quiet splash line malformed: {desk}"
assert f"/casper/hwe-vmlinuz quiet splash {quirks} ---" in desk, f"Desktop hwe-vmlinuz line malformed: {desk}"

srv = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
assert "set timeout=5" in srv and "set timeout=30" not in srv, f"Server timeout not patched: {srv}"
assert srv.count("autoinstall") == 1, f"Expected exactly 1 autoinstall entry in server grub.cfg: {srv}"
assert f"/casper/vmlinuz {quirks} ---" in srv, f"Server vmlinuz line malformed: {srv}"
PY

# Verify --profile desktop --render-one-sheet-pdf-only produces valid 0600 PDF with Desktop profile & operator account
printf 'mock-desktop-iso\n' > "$work_dir/ubuntu-24.04.5-desktop-amd64.iso"
bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --iso "$work_dir/ubuntu-24.04.5-desktop-amd64.iso" \
    --offline-bundle "$work_dir/oscar-${version}-ubuntu-x86_64-offline-full.zip" \
    --hostname desktop-station-01 \
    --username siteadmin \
    --password-file "$work_dir/pdf-linux-pw.txt" \
    --operator-user oscarop \
    --operator-password-file "$work_dir/op-pw.txt" \
    --render-one-sheet-pdf-only "$work_dir/handover-desktop.pdf"

[[ -s "$work_dir/handover-desktop.pdf" ]] || { printf 'FAIL: Missing generated Desktop One-Sheet PDF.\n' >&2; exit 1; }
desktop_pdf_mode=$(file_mode_octal "$work_dir/handover-desktop.pdf")
[[ $desktop_pdf_mode == "600" ]] || { printf 'FAIL: Desktop One-Sheet PDF permissions must be 600 (got %s).\n' "$desktop_pdf_mode" >&2; exit 1; }

python3 - "$work_dir/handover-desktop.pdf" <<'PY'
import pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_bytes()
assert raw.startswith(b"%PDF-1.4\n"), "Desktop PDF missing %PDF-1.4 header"
assert b"xref\n" in raw and b"startxref\n" in raw and raw.endswith(b"%%EOF\n"), "Desktop PDF invalid xref/EOF"
text = raw.decode("latin-1")
for needle in [
    "Ubuntu Desktop + Local Firefox \\(Standalone Workstation\\)",
    "Local Operator Desktop",
    "oscarop",
    r"OperatorDesk\(Pass\)\\!2026",
    "Non-sudo, non-docker local browser account",
    "FIELD DEPLOYMENT SIGN-OFF",
]:
    assert needle in text, f"Missing expected Desktop One-Sheet PDF token: {needle}"
PY

# Verify pre-hashed operator password displays (pre-hashed) on Desktop One-Sheet PDF
sample_op_hash=$(openssl passwd -6 'PreHashedOperator!2026')
bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --hostname desktop-station-03 \
    --username siteadmin \
    --operator-user oscarop \
    --operator-password-hash "$sample_op_hash" \
    --render-one-sheet-pdf-only "$work_dir/handover-desktop-hashed.pdf"
python3 - "$work_dir/handover-desktop-hashed.pdf" <<'PY'
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_bytes().decode("latin-1")
assert "\\(pre-hashed\\)" in text, "Missing (pre-hashed) label in Desktop One-Sheet PDF"
assert "PreHashedOperator!2026" not in text, "Plaintext leaked!"
PY

# Verify separated EXIT/signal traps and double-SIGINT cleanup immunity across autoinstall USB creator & firstboot wizard
for script_under_test in "$pkg_root/create-autoinstall-usb.sh" "$pkg_root/oscar-firstboot-wizard.sh"; do
    grep -Fq "trap '' HUP INT TERM" "$script_under_test" || {
        printf 'FAIL: %s missing double-SIGINT trap immunity inside cleanup.\n' "$script_under_test" >&2
        exit 1
    }
    grep -Fq "trap 'exit 130' INT" "$script_under_test" || {
        printf 'FAIL: %s missing separated SIGINT exit-130 trap.\n' "$script_under_test" >&2
        exit 1
    }
    if grep -Eq 'trap [^ ]+ EXIT HUP INT TERM' "$script_under_test"; then
        printf 'FAIL: %s still combines EXIT with HUP INT TERM in one trap.\n' "$script_under_test" >&2
        exit 1
    fi
done

# Live double-SIGINT subprocess test on the real extracted cleanup() from create-autoinstall-usb.sh
# Use a fresh session with SIG_DFL for SIGINT and deliver SIGINT to the process group (matching real Ctrl+C).
sig_log="$work_dir/double-sigint.log"
sig_started="$work_dir/cleanup-started"
sig_workdir="$work_dir/fake-usb-work"
mkdir -p "$sig_workdir"
: >"$sig_log"
python3 - "$pkg_root/create-autoinstall-usb.sh" "$sig_log" "$sig_started" "$sig_workdir" <<'PY'
import os, pathlib, signal, subprocess, sys, time

script, log_path, started_path, wd_path = sys.argv[1:5]
child_code = r'''
set -Eeuo pipefail
script=$1; log=$2; started=$3; work_dir=$4
host_os="Linux"
saved_printk_level=""
cidata_mnt="$work_dir/mnt-cidata"
media_mnt="$work_dir/mnt-media"
loop_dev="/dev/loop99"
mountpoint() { return 0; }
umount() {
    printf "umount-start:%s\n" "$1" >>"$log"
    : >"$started"
    sleep 0.35
    printf "umount-done:%s\n" "$1" >>"$log"
}
losetup() { printf "losetup:%s\n" "$*" >>"$log"; }
eval "$(sed -n "/^cleanup()/,/^trap 'exit 143' TERM/p" "$script")"
printf "READY\n" >"$work_dir/ready"
sleep 10 &
wait $!
'''

def preexec():
    os.setsid()
    signal.signal(signal.SIGINT, signal.SIG_DFL)

proc = subprocess.Popen(
    ["bash", "-c", child_code, "_", script, log_path, started_path, wd_path],
    preexec_fn=preexec,
)
ready = pathlib.Path(wd_path) / "ready"
started = pathlib.Path(started_path)
for _ in range(100):
    if ready.exists():
        break
    time.sleep(0.02)
assert ready.exists(), "Child never became ready"

# First Ctrl+C triggers trap 'exit 130' INT -> cleanup()
os.killpg(proc.pid, signal.SIGINT)
for _ in range(100):
    if started.exists():
        break
    time.sleep(0.02)
assert started.exists(), "cleanup() did not start on first SIGINT"

# Second Ctrl+C mid-cleanup MUST be ignored by trap '' HUP INT TERM so cleanup finishes cleanly!
os.killpg(proc.pid, signal.SIGINT)
rc = proc.wait(timeout=10)
assert rc == 130, f"Expected exit 130 on double-SIGINT, got {rc}"
assert not pathlib.Path(wd_path).exists(), "cleanup() did not remove work_dir under double-SIGINT!"
lines = pathlib.Path(log_path).read_text().splitlines()
assert f"umount-done:{wd_path}/mnt-cidata" in lines, f"cidata umount aborted: {lines}"
assert f"umount-done:{wd_path}/mnt-media" in lines, f"media umount aborted: {lines}"
assert lines.count("losetup:-d /dev/loop99") == 1, f"Expected losetup -d once, got: {lines}"
PY

# Verify exFAT default preference and unified UBUNTU_LIVE layout across both Linux and Windows creators
python3 - "$pkg_root/create-autoinstall-usb.sh" "$pkg_root/create-autoinstall-usb.ps1" <<'PY'
import pathlib, sys
sh_txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
ps1_txt = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
assert sh_txt.index("mkfs.exfat") < sh_txt.index("mkfs.ntfs"), "Linux creator must prefer exFAT over NTFS for OSCAR_MEDIA"
assert "FileSystem exFAT -NewFileSystemLabel 'OSCAR_MEDIA'" in ps1_txt, "Windows creator must format OSCAR_MEDIA as exFAT"
for helper in ("stage-oscar.sh", "oscar-unpack-bundle.py", "oscar-wizard"):
    assert helper in sh_txt, f"Linux creator missing CIDATA helper copy: {helper}"
    assert helper in ps1_txt, f"Windows creator missing CIDATA helper copy: {helper}"
PY

# Verify v4.5.16 11-language catalogs, EDR/ASCII PS1 hygiene, pure-Python Ed25519 + mock-HTTP downloader,
# loopback web wizard security/API, 11-language Handover HTML, Appliance Console, failure diagnostics, and i18n user-data
python3 - "$pkg_root" "$work_dir" "$version" <<'PY'
import hashlib, http.server, importlib.util, json, os, pathlib, re, socketserver, stat, subprocess, sys, threading, time, urllib.error, urllib.request, zipfile

pkg = pathlib.Path(sys.argv[1])
wd = pathlib.Path(sys.argv[2])
ver = sys.argv[3]

# 1. 11-language locale catalog parity + RTL invariants
loc_dir = pkg / "locales"
idx = json.loads((loc_dir / "index.json").read_text(encoding="utf-8"))
codes = [l["code"] for l in idx["languages"]]
assert len(codes) == 11 and set(codes) == {"en","es","fr","el","zh","hi","ar","bn","pt","ru","ur"}, codes
def flatten(obj, prefix=""):
    out = {}
    if isinstance(obj, dict):
        for k, v in obj.items():
            out.update(flatten(v, f"{prefix}.{k}" if prefix else k))
    else:
        out[prefix] = obj
    return out
en_flat = flatten(json.loads((loc_dir / "en.json").read_text(encoding="utf-8")))
for c in codes:
    d = json.loads((loc_dir / f"{c}.json").read_text(encoding="utf-8"))
    fl = flatten(d)
    assert set(fl) == set(en_flat), f"Locale {c} key drift"
    assert d["meta"]["dir"] == ("rtl" if c in ("ar", "ur") else "ltr")
    assert all(v not in ("", None, []) for v in fl.values()), f"Locale {c} has empty value"

# 2. Strict 7-bit ASCII + zero EDR-flagged patterns in all Windows .ps1 scripts
for ps1 in sorted(pkg.glob("*.ps1")):
    raw = ps1.read_bytes()
    assert all(b <= 127 for b in raw), f"{ps1.name}: contains non-ASCII bytes!"
    txt = raw.decode("ascii")
    for banned in ("Invoke-Expression", "EncodedCommand", "WindowStyle Hidden", "DownloadString"):
        assert banned not in txt, f"{ps1.name}: contains EDR-flagged pattern {banned!r}"
    if ps1.name != "create-autoinstall-usb.ps1":
        assert "Add-Type -TypeDefinition" not in txt, f"{ps1.name}: must not compile C# via Add-Type -TypeDefinition"
    # Reject bare PowerShell 5.1 '(if (' / '(switch (' expressions missing '$' or '@' (AST-valid but runtime CommandNotFoundException!)
    bare_stmt_re = re.compile(r"(?<![$@\w])\(\s*(if|switch|foreach|for|while|try)\s*[({]")
    for lineno, line in enumerate(txt.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        assert not bare_stmt_re.search(line), f"{ps1.name}:{lineno}: bare statement in parens missing '$' subexpression: {line.strip()}"

# 3. Pure-Python RFC 8032 Ed25519 + Mock HTTP verified downloader + tamper rejection
spec = importlib.util.spec_from_file_location("lib", str(pkg / "oscar-installer-lib.py"))
lib = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lib)

mock_root = wd / "mock-http"
(mock_root / "26.04").mkdir(parents=True)
(mock_root / "releases" / "download" / f"v{ver}").mkdir(parents=True)

priv_pem = wd / "test-ed25519-priv.pem"
pub_pem = wd / "test-ed25519-pub.pem"
subprocess.check_call(["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(priv_pem)], stderr=subprocess.DEVNULL)
subprocess.check_call(["openssl", "pkey", "-in", str(priv_pem), "-pubout", "-out", str(pub_pem)], stderr=subprocess.DEVNULL)

iso_bytes = b"MOCK-UBUNTU-26.04.2-SERVER-ISO-" * 1024
iso_file = mock_root / "26.04" / "ubuntu-26.04.2-live-server-amd64.iso"
iso_file.write_bytes(iso_bytes)
iso_sha = hashlib.sha256(iso_bytes).hexdigest()
(mock_root / "26.04" / "SHA256SUMS").write_text(
    f"{'0'*64} *ubuntu-26.04.1-live-server-amd64.iso\n{iso_sha} *ubuntu-26.04.2-live-server-amd64.iso\n",
    encoding="utf-8",
)

bundle_name = f"oscar-{ver}-ubuntu-x86_64-offline-full.zip"
bundle_path = mock_root / "releases" / "download" / f"v{ver}" / bundle_name
with zipfile.ZipFile(bundle_path, "w") as zf:
    zf.writestr(f"oscar-{ver}/oscar.sh", "#!/bin/sh\necho ok\n")
bundle_sha = hashlib.sha256(bundle_path.read_bytes()).hexdigest()
sums_path = mock_root / "releases" / "download" / f"v{ver}" / f"OSCAR-{ver}-SHA256SUMS.txt"
sums_path.write_text(f"{bundle_sha} *{bundle_name}\n", encoding="utf-8")

for target in (sums_path, bundle_path):
    subprocess.check_call(
        ["openssl", "pkeyutl", "-sign", "-inkey", str(priv_pem), "-rawin", "-in", str(target), "-out", f"{target}.sig"],
        stderr=subprocess.DEVNULL,
    )

assert lib.verify_ed25519_file(sums_path, pathlib.Path(f"{sums_path}.sig"), pub_pem)
tampered = wd / "tampered.bin"
tampered.write_bytes(sums_path.read_bytes() + b"X")
assert not lib.verify_ed25519_file(tampered, pathlib.Path(f"{sums_path}.sig"), pub_pem)

class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=str(mock_root), **kw)
    def log_message(self, *a): pass

httpd = socketserver.TCPServer(("127.0.0.1", 0), QuietHandler)
mock_port = httpd.server_address[1]
t = threading.Thread(target=httpd.serve_forever, daemon=True)
t.start()
try:
    os.environ["OSCAR_INSTALLER_ALLOW_CUSTOM_URLS"] = "1"
    base_url = f"http://127.0.0.1:{mock_port}"
    u_info = lib.discover_ubuntu_iso("26.04", "server", ubuntu_base=base_url)
    assert u_info["filename"] == "ubuntu-26.04.2-live-server-amd64.iso" and u_info["sha256"] == iso_sha
    dl_cache = wd / "dl-cache"
    lib.download_file_resumable(u_info["url"], dl_cache / u_info["filename"], expected_sha256=iso_sha)
    o_info = lib.download_and_verify_oscar_asset(
        asset_kind="offline-full", version=ver, cache_dir=dl_cache, github_base=base_url, pubkey_path=pub_pem
    )
    assert o_info["verified"] == "ed25519+sha256" and pathlib.Path(o_info["path"]).is_file()
    cache_check = lib.inspect_local_cache(profile="server", ubuntu_series="26.04", version=ver, cache_dir=dl_cache)
    assert cache_check["readyForUsb"] is True
finally:
    httpd.shutdown()
    httpd.server_close()

# 4. Loopback Web Wizard Server security + API tests
url_file = wd / "srv-url.txt"
srv_proc = subprocess.Popen(
    ["python3", str(pkg / "oscar-installer-server.py"), "--no-browser", "--print-url-file", str(url_file)],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
try:
    for _ in range(100):
        if url_file.is_file() and url_file.read_text().strip():
            break
        time.sleep(0.05)
    srv_url = url_file.read_text().strip()
    assert srv_url.startswith("http://127.0.0.1:")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(srv_url, timeout=5) as r:
        assert r.status == 200
        assert "frame-ancestors 'none'" in (r.headers.get("Content-Security-Policy") or "")
        html = r.read().decode("utf-8")
    tok_m = re.search(r'<meta name="oscar-token" content="([^"]+)"', html)
    assert tok_m and len(tok_m.group(1)) >= 32
    tok = tok_m.group(1)

    # Reject unauthenticated /api/bootstrap (403)
    try:
        opener.open(srv_url + "api/bootstrap", timeout=5)
        raise AssertionError("Unauthenticated /api/bootstrap was not rejected!")
    except urllib.error.HTTPError as e:
        assert e.code == 403

    # Reject cross-origin Origin header (403)
    try:
        req = urllib.request.Request(srv_url + "api/bootstrap", headers={"X-OSCAR-Installer-Token": tok, "Origin": "https://evil.example"})
        opener.open(req, timeout=5)
        raise AssertionError("Cross-origin request was not rejected!")
    except urllib.error.HTTPError as e:
        assert e.code == 403

    # Accept valid token
    req = urllib.request.Request(srv_url + "api/bootstrap", headers={"X-OSCAR-Installer-Token": tok})
    with opener.open(req, timeout=5) as r:
        boot = json.loads(r.read().decode("utf-8"))
        assert len(boot["locales"]["index"]["languages"]) == 11
        assert boot["version"] == ver
finally:
    srv_proc.terminate()
    srv_proc.wait(timeout=5)

# 5. Handover HTML (zero-secret public + 0600 local RTL)
pub_h = wd / "usb-handover.html"
sec_h = wd / "local-handover.html"
sample_payload = {
    "hostname": "oscar-cairo-01", "installProfile": "server", "targetLanguage": "ar",
    "keyboardLayout": "ara", "timezone": "Africa/Cairo",
    "linuxPasswordPlain": "LinSecret!2026", "oscarWebPasswordPlain": "WebAdminSecret!2026",
}
lib.generate_handover_html(pub_h, sample_payload, include_secrets=False)
lib.generate_handover_html(sec_h, sample_payload, include_secrets=True)
assert "LinSecret!2026" not in pub_h.read_text(encoding="utf-8")
assert "WebAdminSecret!2026" not in pub_h.read_text(encoding="utf-8")
assert "WebAdminSecret!2026" in sec_h.read_text(encoding="utf-8")
assert stat.S_IMODE(sec_h.stat().st_mode) == 0o600

# 6. Appliance Console rendering across multiple languages + QR + optional [W] Wi-Fi visibility
for code, expect in [("en", "OSCAR APPLIANCE CONSOLE"), ("es", "CONSOLA DEL EQUIPO OSCAR"), ("ar", "وحدة تحكم جهاز OSCAR"), ("zh", "OSCAR 设备控制台")]:
    env_no_wifi = dict(os.environ, OSCAR_CONSOLE_FORCE_WIFI="0")
    out_no_wifi = subprocess.check_output(
        ["python3", str(pkg / "autoinstall/oscar-appliance-console.py"), "--render-once", "--lang", code, "--locales-dir", str(loc_dir)],
        env=env_no_wifi,
        text=True,
    )
    assert expect in out_no_wifi and "[L]" in out_no_wifi, f"Appliance console missing expected text for {code}"
    assert "[W]" not in out_no_wifi, f"Appliance console must hide [W] when no Wi-Fi NIC is present ({code})"

    env_wifi = dict(os.environ, OSCAR_CONSOLE_FORCE_WIFI="1")
    out_wifi = subprocess.check_output(
        ["python3", str(pkg / "autoinstall/oscar-appliance-console.py"), "--render-once", "--lang", code, "--locales-dir", str(loc_dir)],
        env=env_wifi,
        text=True,
    )
    assert "[W]" in out_wifi, f"Appliance console missing [W] Wi-Fi menu entry when Wi-Fi NIC is present ({code})"

# 6b. Optional Wi-Fi seed generation (IEEE 802.11i PBKDF2-HMAC-SHA1, zero cleartext in WPA2, fail-closed validation)
# Official IEEE 802.11i test vector: password="password", ssid="IEEE" (4 bytes < 8) ->
# f42c6fc52df0ebef9ebb4b90b38a5f902e83fe1b135a70e23aed762e9710a12e
vec_env = lib.build_wifi_seed_env("IEEE", "password", security="wpa2-psk", country="us", hidden=True)
assert 'WIFI_SSID="IEEE"' in vec_env
assert 'WIFI_PSK="f42c6fc52df0ebef9ebb4b90b38a5f902e83fe1b135a70e23aed762e9710a12e"' in vec_env
assert 'WIFI_COUNTRY="US"' in vec_env and 'WIFI_HIDDEN="true"' in vec_env
assert "password" not in vec_env, "Plaintext WPA2 passphrase must NEVER be written to wifi.env!"

sae_env = lib.build_wifi_seed_env('Lab "Gate" 5G', "StrongWpa3!Pass2026", security="wpa3-sae", country="DE")
assert 'WIFI_SECURITY="wpa3-sae"' in sae_env and 'WIFI_COUNTRY="DE"' in sae_env
open_env = lib.build_wifi_seed_env("GuestBench", "", security="open", country="GB")
assert 'WIFI_SECURITY="open"' in open_env and "WIFI_PSK" not in open_env and "WIFI_PASSWORD" not in open_env

for bad_args in [
    ("", "password123", "wpa2-psk", "US"),
    ("A" * 33, "password123", "wpa2-psk", "US"),
    ("Bad\nSSID", "password123", "wpa2-psk", "US"),
    ("GoodSSID", "short7!", "wpa2-psk", "US"),
    ("GoodSSID", "password123", "wpa2-psk", "USA"),
    ("GoodSSID", "password123", "wep", "US"),
]:
    try:
        lib.build_wifi_seed_env(bad_args[0], bad_args[1], security=bad_args[2], country=bad_args[3])
        raise AssertionError(f"Expected ValueError for invalid Wi-Fi args: {bad_args}")
    except ValueError:
        pass

# Verify Windows PowerShell helper parity (uses HMACSHA1 directly so short SSIDs work on PS 5.1)
win_lib_txt = (pkg / "oscar-installer-win-lib.ps1").read_text(encoding="ascii")
assert "function New-OscarWifiSeedContent" in win_lib_txt and "function Get-OscarWpa2PskHex" in win_lib_txt
assert "Rfc2898DeriveBytes" not in win_lib_txt, "PS 5.1 Rfc2898DeriveBytes rejects SSIDs < 8 bytes; use HMACSHA1 directly!"
win_ui_txt = (pkg / "installer-ui/index.html").read_text(encoding="utf-8")
for token in ('id="inp-wifi-ssid"', 'id="sel-wifi-security"', 'id="inp-wifi-pass"', 'id="inp-wifi-country"', 'id="chk-wifi-hidden"'):
    assert token in win_ui_txt, f"Missing Wi-Fi UI control {token} in installer-ui/index.html"

# 7. Self-healing failure diagnostic bundle capture (localized + zero-secret)
fail_dir = wd / "fail-out"
fail_dir.mkdir()
env = dict(os.environ, OSCAR_FAILURE_OUT_DIR=str(fail_dir), OSCAR_FAILURE_LOCALES_DIR=str(loc_dir), OSCAR_FAILURE_LANG="es")
fail_out = subprocess.check_output(["bash", str(pkg / "autoinstall/oscar-capture-install-failure.sh"), "no-disk"], env=env, text=True)
assert "Intel VMD" in fail_out and "OSCAR_MEDIA" in fail_out
zips = list(fail_dir.glob("oscar-install-failure-*.zip"))
assert len(zips) == 1
with zipfile.ZipFile(zips[0], "r") as zf:
    names = set(zf.namelist())
    assert {"00-summary.txt", "01-lsblk.txt", "02-lspci.txt", "03-df.txt"}.issubset(names)
PY

# 8. Verify target language, keyboard, timezone, error-commands, and Appliance Console in rendered user-data
bash "$pkg_root/create-autoinstall-usb.sh" \
    --hostname portal-athens-01 \
    --username siteadmin \
    --password-file "$work_dir/pw.txt" \
    --target-lang el \
    --keyboard gr \
    --timezone Europe/Athens \
    --render-user-data-only "$work_dir/rendered-el.yaml"
grep -Fq 'locale: el_GR.UTF-8' "$work_dir/rendered-el.yaml"
grep -Fq 'timezone: Europe/Athens' "$work_dir/rendered-el.yaml"
grep -Fq 'layout: gr' "$work_dir/rendered-el.yaml"
grep -Fq 'oscar-capture-install-failure.sh' "$work_dir/rendered-el.yaml"
grep -Fq 'oscar-appliance-console.service' "$work_dir/rendered-el.yaml"
grep -Fq 'oscar-wifi-seed.service' "$work_dir/rendered-el.yaml"

bash "$pkg_root/create-autoinstall-usb.sh" \
    --profile desktop \
    --hostname desktop-cairo-01 \
    --username siteadmin \
    --password-file "$work_dir/pw.txt" \
    --operator-user oscarop \
    --operator-password-file "$work_dir/op-pw.txt" \
    --target-lang ar \
    --keyboard ara \
    --timezone Africa/Cairo \
    --render-user-data-only "$work_dir/rendered-ar-desktop.yaml"
grep -Fq 'locale: ar_EG.UTF-8' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq '/etc/oscar/desktop-profile' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq '"RequestedLocales"' "$work_dir/rendered-ar-desktop.yaml"

# 9. Verify configure-ubuntu-host.sh configure-wifi (--from-seed, --consume-seed, --status --json, --disable)
#    under an isolated OSCAR_UBUNTU_HOST_TEST_ROOT + verify offline bundle script includes wpasupplicant/iw/wireless-regdb
grep -Fq 'wpasupplicant iw wireless-regdb' "$repo_root/tools/offline/build-ubuntu-offline-bundle.sh" || {
    printf 'FAIL: tools/offline/build-ubuntu-offline-bundle.sh must bundle wpasupplicant, iw, and wireless-regdb.\n' >&2
    exit 1
}

wifi_root="$work_dir/wifi-host-root"
mkdir -p "$wifi_root/etc/netplan" "$wifi_root/etc/oscar" "$wifi_root/srv/oscar/seed"
printf 'BenchPass!2026\n' > "$work_dir/wifi-pw.txt"
python3 "$pkg_root/oscar-installer-lib.py" render-wifi-seed \
    --ssid 'OSCAR "Bench" 5G' \
    --password-file "$work_dir/wifi-pw.txt" \
    --security wpa2-psk \
    --country us \
    --hidden \
    --output "$wifi_root/srv/oscar/seed/wifi.env" >/dev/null

OSCAR_UBUNTU_HOST_TEST_ROOT="$wifi_root" OSCAR_WIFI_TEST_IFACE="wlp3s0" \
    bash "$repo_root/dist/release/configure-ubuntu-host.sh" configure-wifi \
    --from-seed "$wifi_root/srv/oscar/seed/wifi.env" \
    --consume-seed >/dev/null

[[ ! -e "$wifi_root/srv/oscar/seed/wifi.env" ]] || { printf 'FAIL: --consume-seed must scrub and delete wifi.env.\n' >&2; exit 1; }
wifi_yaml="$wifi_root/etc/netplan/95-oscar-wifi.yaml"
[[ -f "$wifi_yaml" ]] || { printf 'FAIL: Missing generated 95-oscar-wifi.yaml.\n' >&2; exit 1; }
[[ $(file_mode_octal "$wifi_yaml") == "600" ]] || { printf 'FAIL: 95-oscar-wifi.yaml must be chmod 0600.\n' >&2; exit 1; }

python3 - "$wifi_yaml" <<'PY'
import pathlib, sys, yaml
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "BenchPass!2026" not in raw, "Plaintext WPA2 passphrase leaked into 95-oscar-wifi.yaml!"
doc = yaml.safe_load(raw)
net = doc["network"]
assert net["version"] == 2
w = net["wifis"]["wlp3s0"]
assert w["dhcp4"] is True and w["dhcp6"] is False and w["optional"] is True
assert w["regulatory-domain"] == "US"
assert w["dhcp4-overrides"]["route-metric"] == 600
ap = w["access-points"]['OSCAR "Bench" 5G']
assert ap["hidden"] is True
assert ap["auth"]["key-management"] == "psk"
assert len(ap["auth"]["password"]) == 64
PY

status_json=$(OSCAR_UBUNTU_HOST_TEST_ROOT="$wifi_root" OSCAR_WIFI_TEST_IFACE="wlp3s0" \
    bash "$repo_root/dist/release/configure-ubuntu-host.sh" configure-wifi --status --json)
python3 - "$status_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["configured"] is True and d["activeInterface"] == "wlp3s0"
PY

# Also validate WPA3-SAE and Open Netplan YAML generation through libnetplan
OSCAR_UBUNTU_HOST_TEST_ROOT="$wifi_root" OSCAR_WIFI_TEST_IFACE="wlp3s0" \
    bash "$repo_root/dist/release/configure-ubuntu-host.sh" configure-wifi \
    --ssid 'OSCAR-WPA3' --password-file "$work_dir/wifi-pw.txt" --security wpa3-sae --country DE >/dev/null
grep -Fq 'key-management: sae' "$wifi_yaml"

OSCAR_UBUNTU_HOST_TEST_ROOT="$wifi_root" OSCAR_WIFI_TEST_IFACE="wlp3s0" \
    bash "$repo_root/dist/release/configure-ubuntu-host.sh" configure-wifi \
    --ssid 'OSCAR-OPEN' --security open --country GB >/dev/null
grep -Fq 'key-management: none' "$wifi_yaml"

OSCAR_UBUNTU_HOST_TEST_ROOT="$wifi_root" OSCAR_WIFI_TEST_IFACE="wlp3s0" \
    bash "$repo_root/dist/release/configure-ubuntu-host.sh" configure-wifi --disable >/dev/null
[[ ! -e "$wifi_yaml" ]] || { printf 'FAIL: configure-wifi --disable must remove 95-oscar-wifi.yaml.\n' >&2; exit 1; }

printf 'PASS: Standalone oscar-%s-autoinstall-usb-creator.zip validated (%d bytes).\n' "$version" "$zip_bytes"
