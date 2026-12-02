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

# Ensure compact standalone size (< 512 KiB)
zip_bytes=$(stat -c '%s' "$zip_path")
(( zip_bytes < 524288 )) || { printf 'FAIL: Creator zip unexpectedly large (%d bytes)\n' "$zip_bytes" >&2; exit 1; }

mkdir -p "$work_dir/unpack"
unzip -q "$zip_path" -d "$work_dir/unpack"
[[ $(find "$work_dir/unpack" -mindepth 1 -maxdepth 1 | wc -l) -eq 1 ]] || { printf 'FAIL: Zip must unpack to a single root directory.\n' >&2; exit 1; }

pkg_root="$work_dir/unpack/oscar-${version}-autoinstall-usb-creator"
[[ -d $pkg_root ]] || { printf 'FAIL: Expected root dir missing: %s\n' "$pkg_root" >&2; exit 1; }

(cd "$pkg_root" && sha256sum --check --strict SHA256SUMS >/dev/null)

# Verify executable bits and CRLF/LF hygiene
[[ -x "$pkg_root/create-autoinstall-usb.sh" ]] || { printf 'FAIL: create-autoinstall-usb.sh must be executable.\n' >&2; exit 1; }
grep -q $'\r$' "$pkg_root/create-autoinstall-usb.bat" || { printf 'FAIL: create-autoinstall-usb.bat must have CRLF line endings.\n' >&2; exit 1; }
if grep -q $'\r$' "$pkg_root/create-autoinstall-usb.sh"; then
    printf 'FAIL: create-autoinstall-usb.sh must have LF line endings.\n' >&2
    exit 1
fi

# Verify --help and --list-drives work from the standalone extracted folder (outside full OSCAR tree)
bash "$pkg_root/create-autoinstall-usb.sh" --help | grep -Fq -- '--gui'
bash "$pkg_root/create-autoinstall-usb.sh" --list-drives | grep -Fq 'Protected OS / OSCAR / backup disks'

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
# Curtin runs each string late-command with sh -c. Replay the ones that wrap a script in
# bash -euc '...' against recording stubs: the outer shell must hand exactly one intact
# script to bash/curtin and run nothing itself, the script must parse as bash, and the
# offline-bundle extractor heredoc must reach python3 as valid Python.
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

nested = [c for c in commands if re.match(r"(bash -euc|curtin in-target .*-- bash -euc) '", c)]
assert len(nested) >= 2, f"expected the offline-bundle and first-boot wizard late-commands, found {len(nested)}"

stub_dir = pathlib.Path(sys.argv[2])
stub_dir.mkdir()
for name in ("bash", "curtin", "touch", "chmod", "mkdir", "ln", "cat"):
    stub = stub_dir / name
    stub.write_text('#!/bin/sh\nprintf "%s\\n" "$(basename "$0")" >>"$STUB_LOG"\n'
                    'for a in "$@"; do last=$a; done\nprintf "%s" "$last" >"$STUB_LAST"\n')
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
log, last = stub_dir / "calls.log", stub_dir / "last-arg"
extract_script = None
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
    if "python3 - " in inner and "PYZ" in inner:
        extract_script = inner
assert extract_script is not None, "offline-bundle extractor late-command not found"

# Run the heredoc through bash with cat in place of python3, so the check sees the text
# python3 really receives, including any heredoc expansion.
script_lines = extract_script.splitlines()
first = next(n for n, l in enumerate(script_lines) if l.lstrip().startswith("python3 - ") and "PYZ" in l)
term = next(n for n in range(first + 1, len(script_lines)) if script_lines[n] == "PYZ")
heredoc = "\n".join([re.sub(r"python3 - \S+", "cat", script_lines[first], count=1)]
                    + script_lines[first + 1:term + 1]) + "\n"
snippet = subprocess.run(["bash", "-c", heredoc], capture_output=True, text=True, check=True).stdout
compile(snippet, "user-data.yaml:offline-bundle-extractor", "exec")
PY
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
cmd = f'source <(sed -n "/^hash_oscar_pbkdf2_password()/,/^}}/p" "{script}"); hash_oscar_pbkdf2_password "{pw}"'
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
expected_bundle_sha=$(sha256sum --binary "$work_dir/oscar-${version}-ubuntu-x86_64-offline-full.zip" | awk '{print $1}')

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
pdf_mode=$(stat -c '%a' "$work_dir/handover.pdf")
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
]:
    assert needle in text, f"Missing expected One-Sheet PDF token: {needle}"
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

printf 'PASS: Standalone oscar-%s-autoinstall-usb-creator.zip validated (%d bytes).\n' "$version" "$zip_bytes"
