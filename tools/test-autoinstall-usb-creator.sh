#!/usr/bin/env bash
# End-to-end validation for native `oscar-ctl image` bare-metal Ubuntu autoinstall
# rendering, target-appliance CIDATA helpers (`dist/release/ubuntu/`), `oscar.sh`
# native dispatch, Technician One-Sheet PDF symlink safety, and Wi-Fi seed rendering.
# Compatible with both Ubuntu Linux bash and stock macOS /bin/bash (Bash 3.2).
set -euo pipefail

repo_root=$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
ubuntu_dir="$repo_root/dist/release/ubuntu"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-test-usb-imager.XXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT HUP INT TERM

file_mode_octal() {
    python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "$1"
}

find_go_bin() {
    local cand
    if cand=$(command -v go 2>/dev/null); then
        printf '%s' "$cand"
        return 0
    fi
    for cand in "$HOME/.local/go/bin/go" "/usr/local/go/bin/go" "/opt/homebrew/bin/go"; do
        if [ -x "$cand" ]; then
            printf '%s' "$cand"
            return 0
        fi
    done
    return 1
}

# 1. Verify retired Tier 1 legacy scripts are absent and kept Ubuntu appliance assets are intact + LF-clean
for retired in \
    "$ubuntu_dir/create-autoinstall-usb.sh" \
    "$ubuntu_dir/create-autoinstall-usb.ps1" \
    "$ubuntu_dir/create-autoinstall-usb.bat" \
    "$ubuntu_dir/oscar-installer-win.ps1" \
    "$ubuntu_dir/oscar-installer-win-lib.ps1" \
    "$ubuntu_dir/oscar-installer-server.py" \
    "$ubuntu_dir/installer-ui/index.html" \
    "$ubuntu_dir/Install-OSCAR.bat" \
    "$ubuntu_dir/Install-OSCAR.command" \
    "$ubuntu_dir/Install-OSCAR.sh"; do
    if [ -e "$retired" ]; then
        printf 'FAIL: Retired Tier 1 legacy installer file still exists: %s\n' "$retired" >&2
        exit 1
    fi
done

for kept_lf in \
    "$ubuntu_dir/oscar-installer-lib.py" \
    "$ubuntu_dir/oscar-firstboot-wizard.sh" \
    "$ubuntu_dir/autoinstall/user-data.yaml" \
    "$ubuntu_dir/autoinstall/meta-data" \
    "$ubuntu_dir/autoinstall/stage-oscar.sh" \
    "$ubuntu_dir/autoinstall/oscar-unpack-bundle.py" \
    "$ubuntu_dir/autoinstall/oscar-wizard" \
    "$ubuntu_dir/autoinstall/oscar-appliance-console.py" \
    "$ubuntu_dir/autoinstall/oscar-capture-install-failure.sh"; do
    [ -f "$kept_lf" ] || { printf 'FAIL: Missing required Ubuntu target-appliance asset: %s\n' "$kept_lf" >&2; exit 1; }
    if grep -q $'\r$' "$kept_lf"; then
        printf 'FAIL: %s must have LF line endings.\n' "$kept_lf" >&2
        exit 1
    fi
done

bash -n \
    "$ubuntu_dir/oscar-firstboot-wizard.sh" \
    "$ubuntu_dir/autoinstall/stage-oscar.sh" \
    "$ubuntu_dir/autoinstall/oscar-wizard" \
    "$ubuntu_dir/autoinstall/oscar-capture-install-failure.sh"
python3 -m py_compile \
    "$ubuntu_dir/oscar-installer-lib.py" \
    "$ubuntu_dir/autoinstall/oscar-unpack-bundle.py" \
    "$ubuntu_dir/autoinstall/oscar-appliance-console.py"
[ -f "$repo_root/dist/release/release-signing-pubkey.pem" ] || { printf 'FAIL: Missing release-signing-pubkey.pem.\n' >&2; exit 1; }

# Verify all 11 locale packs exist under dist/release/ubuntu/locales
python3 - "$ubuntu_dir/locales" <<'PY'
import json, pathlib, sys
loc_dir = pathlib.Path(sys.argv[1])
idx = json.loads((loc_dir / "index.json").read_text(encoding="utf-8"))
langs = idx.get("languages", [])
assert len(langs) == 11, f"Expected 11 locales, got {len(langs)}"
for entry in langs:
    code = entry["code"]
    data = json.loads((loc_dir / f"{code}.json").read_text(encoding="utf-8"))
    assert data, f"Empty locale file {code}.json"
PY

# 2. Build native oscar-ctl binary and verify oscar.sh dispatch for create-autoinstall-usb & refresh-tls
go_bin=$(find_go_bin) || { printf 'FAIL: Go toolchain not found.\n' >&2; exit 1; }
oscar_ctl="$work_dir/oscar-ctl"
(cd "$repo_root/oscar-ctl" && CGO_ENABLED=0 "$go_bin" build -trimpath -o "$oscar_ctl" ./cmd/oscar-ctl)

os_tag="linux"
[ "$(uname -s)" = "Darwin" ] && os_tag="darwin"
arch_tag="amd64"
case "$(uname -m)" in
    arm64|aarch64) arch_tag="arm64" ;;
esac

stage_dir="$work_dir/stage-release"
mkdir -p "$stage_dir/bin"
cp "$repo_root/dist/release/oscar.sh" "$stage_dir/oscar.sh"
cp "$repo_root/dist/release/oscar-setup.sh" "$stage_dir/oscar-setup.sh"
cp "$oscar_ctl" "$stage_dir/bin/oscar-ctl-${os_tag}-${arch_tag}"
chmod 0755 "$stage_dir/oscar.sh" "$stage_dir/oscar-setup.sh" "$stage_dir/bin/oscar-ctl-${os_tag}-${arch_tag}"

list_out=$(bash "$stage_dir/oscar.sh" create-autoinstall-usb --list-drives)
grep -Fq 'Protected OS / OSCAR / backup disks' <<<"$list_out"

if OSCAR_USE_LEGACY_SCRIPTS=1 bash "$stage_dir/oscar.sh" create-autoinstall-usb --list-drives >/dev/null 2>&1; then
    printf 'FAIL: oscar.sh create-autoinstall-usb must fail closed when OSCAR_USE_LEGACY_SCRIPTS=1.\n' >&2
    exit 1
fi

# Verify oscar.sh refresh-tls dispatches natively to oscar-ctl (fail-fast on --tls-mode import --rotate-key)
if ref_out=$(bash "$stage_dir/oscar.sh" refresh-tls --tls-mode import --rotate-key --certificate /tmp/a.crt --private-key /tmp/a.key 2>&1); then
    printf 'FAIL: oscar.sh refresh-tls --tls-mode import --rotate-key should have failed fast.\n' >&2
    exit 1
fi
grep -Fq -- '--rotate-key cannot be used with --tls-mode import' <<<"$ref_out"

# 3. Verify oscar-ctl image --render-user-data-only (hardened Server + el/Athens) and replay late-commands
printf 'StrongPortalAdmin!2026\n' > "$work_dir/pw.txt"
printf 'LocalOperatorPass!2026\n' > "$work_dir/op-pw.txt"
printf 'StrongLuksDiskPass!2026\n' > "$work_dir/luks.txt"
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyForNativeImagerTest admin@portal\n' > "$work_dir/id_ed25519.pub"

"$oscar_ctl" image \
    --hostname portal-gate-01 \
    --username siteadmin \
    --password-file "$work_dir/pw.txt" \
    --luks-passphrase-file "$work_dir/luks.txt" \
    --require-sudo-password \
    --ssh-key-file "$work_dir/id_ed25519.pub" \
    --ssh-keys-only \
    --target-lang el \
    --keyboard gr \
    --timezone Europe/Athens \
    --render-user-data-only "$work_dir/rendered-user-data.yaml" >/dev/null

grep -Fq 'hostname: portal-gate-01' "$work_dir/rendered-user-data.yaml"
grep -Fq 'username: siteadmin' "$work_dir/rendered-user-data.yaml"
grep -Eq 'password: "\$6\$[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}"' "$work_dir/rendered-user-data.yaml"
grep -Fq '"StrongLuksDiskPass!2026"' "$work_dir/rendered-user-data.yaml"
grep -Fq 'allow-pw: false' "$work_dir/rendered-user-data.yaml"
grep -Fq 'PasswordAuthentication no' "$work_dir/rendered-user-data.yaml"
grep -Fq 'locale: el_GR.UTF-8' "$work_dir/rendered-user-data.yaml"
grep -Fq 'timezone: Europe/Athens' "$work_dir/rendered-user-data.yaml"
grep -Fq 'layout: gr' "$work_dir/rendered-user-data.yaml"
grep -Fq 'oscar-capture-install-failure.sh' "$work_dir/rendered-user-data.yaml"
grep -Fq 'oscar-appliance-console.service' "$work_dir/rendered-user-data.yaml"
grep -Fq 'oscar-wifi-seed.service' "$work_dir/rendered-user-data.yaml"
grep -Fq 'oscar-autoprovision.service' "$work_dir/rendered-user-data.yaml"
grep -Fq 'stage-oscar.sh" "siteadmin"' "$work_dir/rendered-user-data.yaml"
if grep -Fq 'NOPASSWD:ALL' "$work_dir/rendered-user-data.yaml"; then
    printf 'FAIL: rendered user-data retained NOPASSWD:ALL despite --require-sudo-password.\n' >&2
    exit 1
fi
if grep -Fq '<<"PYZ"' "$work_dir/rendered-user-data.yaml"; then
    printf 'FAIL: user-data.yaml must delegate extraction to standalone CIDATA scripts, not inline PYZ heredocs.\n' >&2
    exit 1
fi

# Replay nested curtin late-commands via sh -c + bash -n
python3 - "$work_dir/rendered-user-data.yaml" "$work_dir/late-command-stubs" <<'PY'
import os, pathlib, re, stat, subprocess, sys, yaml

raw_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "\r" not in raw_text, "Rendered user-data must be pure LF"
doc = yaml.safe_load(raw_text)
assert doc["autoinstall"]["identity"]["hostname"] == "portal-gate-01"

lines = raw_text.splitlines()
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
assert len(nested) >= 3, f"expected >= 3 nested late-commands, found {len(nested)}"

stub_dir = pathlib.Path(sys.argv[2])
stub_dir.mkdir()
for name in ("bash", "curtin", "touch", "chmod", "mkdir", "ln", "cat"):
    stub = stub_dir / name
    stub.write_text('#!/bin/sh\nprintf "%s\\n" "$(basename "$0")" >>"$STUB_LOG"\n'
                    'for a in "$@"; do last=$a; done\nprintf "%s" "$last" >"$STUB_LAST"\n')
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
log, last = stub_dir / "calls.log", stub_dir / "last-arg"
for cmd in nested:
    log.write_text("")
    env = dict(os.environ, PATH=f"{stub_dir}:/usr/bin:/bin", STUB_LOG=str(log), STUB_LAST=str(last))
    res = subprocess.run(["/bin/sh", "-c", cmd], env=env, capture_output=True, text=True)
    calls = log.read_text().split()
    assert res.returncode == 0 and calls in (["bash"], ["curtin"]), f"late-command shell wrap broke: calls={calls} rc={res.returncode}"
    syntax = subprocess.run(["bash", "-n"], input=last.read_text(), capture_output=True, text=True)
    assert syntax.returncode == 0, f"nested late-command bash -n failed: {syntax.stderr}"
PY

# 4. Verify Desktop profile rendering (ar/Cairo) + operator/admin collision rejection
"$oscar_ctl" image \
    --profile desktop \
    --hostname desktop-cairo-01 \
    --username siteadmin \
    --password-file "$work_dir/pw.txt" \
    --operator-user oscarop \
    --operator-password-file "$work_dir/op-pw.txt" \
    --target-lang ar \
    --keyboard ara \
    --timezone Africa/Cairo \
    --render-user-data-only "$work_dir/rendered-ar-desktop.yaml" >/dev/null

grep -Fq 'id: ubuntu-desktop-minimal' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq 'renderer: NetworkManager' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq 'install-server: false' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq 'locale: ar_EG.UTF-8' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq '/etc/oscar/desktop-profile' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq '"RequestedLocales"' "$work_dir/rendered-ar-desktop.yaml"
grep -Fq '/etc/firefox/policies/policies.json' "$work_dir/rendered-ar-desktop.yaml"

if "$oscar_ctl" image --profile desktop --username oscaradmin --operator-user oscaradmin --render-user-data-only "$work_dir/collide.yaml" >/dev/null 2>&1; then
    printf 'FAIL: desktop profile accepted operator-user colliding with admin username.\n' >&2
    exit 1
fi

# 5. Verify Technician One-Sheet PDF rendering + symlink safety + 0600 permissions
pdf_sentinel="$work_dir/pdf-sentinel.txt"
printf 'UNTOUCHED-SENTINEL\n' > "$pdf_sentinel"
ln -s "$pdf_sentinel" "$work_dir/onesheet.pdf"
"$oscar_ctl" image \
    --hostname portal-gate-01 \
    --username siteadmin \
    --password-file "$work_dir/pw.txt" \
    --luks-passphrase-file "$work_dir/luks.txt" \
    --render-one-sheet-pdf-only "$work_dir/onesheet.pdf" >/dev/null

[ "$(cat "$pdf_sentinel")" = "UNTOUCHED-SENTINEL" ] || { printf 'FAIL: One-Sheet PDF followed symlink.\n' >&2; exit 1; }
[ -f "$work_dir/onesheet.pdf" ] && [ ! -L "$work_dir/onesheet.pdf" ] || { printf 'FAIL: One-Sheet PDF was not atomically replaced.\n' >&2; exit 1; }
[ "$(file_mode_octal "$work_dir/onesheet.pdf")" = "600" ] || { printf 'FAIL: One-Sheet PDF must be mode 0600.\n' >&2; exit 1; }
python3 - "$work_dir/onesheet.pdf" <<'PY'
import pathlib, sys
raw = pathlib.Path(sys.argv[1]).read_bytes()
assert raw.startswith(b"%PDF-1.4\n") and b"xref\n" in raw and raw.endswith(b"%%EOF\n")
assert b"/Count 2" in raw and b"portal-gate-01" in raw and b"NEVER written to the USB drive" in raw
PY

# 6. Verify oscar-installer-lib.py Wi-Fi PBKDF2 seed + oscar-capture-install-failure.sh localized diagnostic bundle
python3 - "$ubuntu_dir" "$work_dir" <<'PY'
import importlib.util, os, pathlib, subprocess, sys, zipfile

ubuntu_dir = pathlib.Path(sys.argv[1])
wd = pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("oscar_installer_lib", ubuntu_dir / "oscar-installer-lib.py")
lib = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lib)

# Valid Wi-Fi seed rendering + invalid argument rejection
seed_txt = lib.build_wifi_seed_env("OSCAR-Bench", "BenchPass!2026", security="wpa2-psk", country="US")
assert "WIFI_SSID=" in seed_txt and "WIFI_PSK=" in seed_txt and "BenchPass!2026" not in seed_txt
for bad_args in [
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

# Self-healing localized failure diagnostic bundle capture
fail_dir = wd / "fail-out"
fail_dir.mkdir()
env = dict(os.environ, OSCAR_FAILURE_OUT_DIR=str(fail_dir), OSCAR_FAILURE_LOCALES_DIR=str(ubuntu_dir / "locales"), OSCAR_FAILURE_LANG="es")
fail_out = subprocess.check_output(["bash", str(ubuntu_dir / "autoinstall/oscar-capture-install-failure.sh"), "no-disk"], env=env, text=True)
assert "Intel VMD" in fail_out and "OSCAR_MEDIA" in fail_out
zips = list(fail_dir.glob("oscar-install-failure-*.zip"))
assert len(zips) == 1
with zipfile.ZipFile(zips[0], "r") as zf:
    assert {"00-summary.txt", "01-lsblk.txt", "02-lspci.txt", "03-df.txt"}.issubset(set(zf.namelist()))
PY

# 7. Verify configure-ubuntu-host.sh configure-wifi (--from-seed, --consume-seed, WPA2/WPA3/Open, --status --json, --disable)
grep -Fq 'wpasupplicant iw wireless-regdb' "$repo_root/tools/offline/build-ubuntu-offline-bundle.sh" || {
    printf 'FAIL: tools/offline/build-ubuntu-offline-bundle.sh must bundle wpasupplicant, iw, and wireless-regdb.\n' >&2
    exit 1
}

wifi_root="$work_dir/wifi-host-root"
mkdir -p "$wifi_root/etc/netplan" "$wifi_root/etc/oscar" "$wifi_root/srv/oscar/seed"
printf 'BenchPass!2026\n' > "$work_dir/wifi-pw.txt"
python3 "$ubuntu_dir/oscar-installer-lib.py" render-wifi-seed \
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

[ ! -e "$wifi_root/srv/oscar/seed/wifi.env" ] || { printf 'FAIL: --consume-seed must scrub and delete wifi.env.\n' >&2; exit 1; }
wifi_yaml="$wifi_root/etc/netplan/95-oscar-wifi.yaml"
[ -f "$wifi_yaml" ] || { printf 'FAIL: Missing generated 95-oscar-wifi.yaml.\n' >&2; exit 1; }
[ "$(file_mode_octal "$wifi_yaml")" = "600" ] || { printf 'FAIL: 95-oscar-wifi.yaml must be chmod 0600.\n' >&2; exit 1; }

python3 - "$wifi_yaml" <<'PY'
import pathlib, sys, yaml
raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "BenchPass!2026" not in raw, "Plaintext WPA2 passphrase leaked into 95-oscar-wifi.yaml!"
doc = yaml.safe_load(raw)
w = doc["network"]["wifis"]["wlp3s0"]
assert w["dhcp4"] is True and w["dhcp6"] is False and w["optional"] is True
assert w["regulatory-domain"] == "US" and w["dhcp4-overrides"]["route-metric"] == 600
ap = w["access-points"]['OSCAR "Bench" 5G']
assert ap["hidden"] is True and ap["auth"]["key-management"] == "psk" and len(ap["auth"]["password"]) == 64
PY

status_json=$(OSCAR_UBUNTU_HOST_TEST_ROOT="$wifi_root" OSCAR_WIFI_TEST_IFACE="wlp3s0" \
    bash "$repo_root/dist/release/configure-ubuntu-host.sh" configure-wifi --status --json)
python3 - "$status_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["configured"] is True and d["activeInterface"] == "wlp3s0"
PY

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
[ ! -e "$wifi_yaml" ] || { printf 'FAIL: configure-wifi --disable must remove 95-oscar-wifi.yaml.\n' >&2; exit 1; }

printf 'PASS: Native oscar-ctl image, CIDATA templates, oscar.sh dispatch, and Wi-Fi seed tests succeeded.\n'
