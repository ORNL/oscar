#!/usr/bin/env bash
# Packages the standalone cross-platform OSCAR Bare-Metal Ubuntu 24.04
# Offline Autoinstall USB Creator archive:
#   oscar-<version>-autoinstall-usb-creator.zip
# Runs on Windows 11 (GUI + TUI + CLI) and Ubuntu (GUI + TUI + CLI) without
# requiring users to unpack oscar-<version>-ubuntu-x86_64-offline-full.zip first.
set -Eeuo pipefail

repo_root=$(CDPATH= cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
version=${1:-}
out_dir=${2:-"$repo_root/build/distributions"}

if [[ -z $version ]]; then
    version=$(sed -nE 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$repo_root/build.gradle" | head -n 1)
fi
[[ -n $version ]] || { printf 'ERROR: Could not determine OSCAR release version.\n' >&2; exit 1; }

pkg_name="oscar-${version}-autoinstall-usb-creator"
mkdir -p "$out_dir"
out_dir=$(CDPATH= cd -P -- "$out_dir" && pwd -P)
zip_path="$out_dir/${pkg_name}.zip"

stage_root=$(mktemp -d "${TMPDIR:-/tmp}/oscar-usb-creator-pkg.XXXXXX")
trap 'rm -rf -- "$stage_root"' EXIT HUP INT TERM

pkg_dir="$stage_root/$pkg_name"
mkdir -p "$pkg_dir/autoinstall" "$pkg_dir/netplan" "$pkg_dir/installer-ui" "$pkg_dir/locales"

src_ubuntu="$repo_root/dist/release/ubuntu"
cp -f -- "$src_ubuntu/Install-OSCAR.bat" "$pkg_dir/Install-OSCAR.bat"
cp -f -- "$src_ubuntu/Install-OSCAR.command" "$pkg_dir/Install-OSCAR.command"
cp -f -- "$src_ubuntu/Install-OSCAR.sh" "$pkg_dir/Install-OSCAR.sh"
cp -f -- "$src_ubuntu/oscar-installer-lib.py" "$pkg_dir/oscar-installer-lib.py"
cp -f -- "$src_ubuntu/oscar-installer-server.py" "$pkg_dir/oscar-installer-server.py"
cp -f -- "$src_ubuntu/oscar-installer-win.ps1" "$pkg_dir/oscar-installer-win.ps1"
cp -f -- "$src_ubuntu/oscar-installer-win-lib.ps1" "$pkg_dir/oscar-installer-win-lib.ps1"
cp -f -- "$src_ubuntu/installer-ui/index.html" "$pkg_dir/installer-ui/index.html"
cp -f -- "$src_ubuntu/locales/"*.json "$pkg_dir/locales/"
cp -f -- "$repo_root/dist/release/release-signing-pubkey.pem" "$pkg_dir/release-signing-pubkey.pem"
printf '%s\n' "$version" > "$pkg_dir/VERSION"
cp -f -- "$src_ubuntu/create-autoinstall-usb.bat" "$pkg_dir/create-autoinstall-usb.bat"
cp -f -- "$src_ubuntu/create-autoinstall-usb.ps1" "$pkg_dir/create-autoinstall-usb.ps1"
cp -f -- "$src_ubuntu/create-autoinstall-usb.sh" "$pkg_dir/create-autoinstall-usb.sh"
cp -f -- "$src_ubuntu/oscar-firstboot-wizard.sh" "$pkg_dir/oscar-firstboot-wizard.sh"
cp -f -- "$src_ubuntu/site-network.example.env" "$pkg_dir/site-network.example.env"
cp -f -- "$src_ubuntu/ansible-site-hosts.yml" "$pkg_dir/ansible-site-hosts.yml"
cp -f -- "$src_ubuntu/autoinstall/user-data.yaml" "$pkg_dir/autoinstall/user-data.yaml"
cp -f -- "$src_ubuntu/autoinstall/meta-data" "$pkg_dir/autoinstall/meta-data"
cp -f -- "$src_ubuntu/autoinstall/stage-oscar.sh" "$pkg_dir/autoinstall/stage-oscar.sh"
cp -f -- "$src_ubuntu/autoinstall/oscar-unpack-bundle.py" "$pkg_dir/autoinstall/oscar-unpack-bundle.py"
cp -f -- "$src_ubuntu/autoinstall/oscar-wizard" "$pkg_dir/autoinstall/oscar-wizard"
cp -f -- "$src_ubuntu/autoinstall/oscar-appliance-console.py" "$pkg_dir/autoinstall/oscar-appliance-console.py"
cp -f -- "$src_ubuntu/autoinstall/oscar-capture-install-failure.sh" "$pkg_dir/autoinstall/oscar-capture-install-failure.sh"
cp -f -- "$src_ubuntu/netplan/01-single-nic-static.yaml.example" "$pkg_dir/netplan/01-single-nic-static.yaml.example"
cp -f -- "$src_ubuntu/netplan/02-dual-nic-operator-and-sensor-vlan.yaml.example" "$pkg_dir/netplan/02-dual-nic-operator-and-sensor-vlan.yaml.example"

# Rewrite relative docs link in standalone README so it points to GitHub docs cleanly
sed "s|(../../../docs/UBUNTU_FIELD_SETUP_GUIDE.md)|(https://github.com/ORNL/oscar/blob/v${version}/docs/UBUNTU_FIELD_SETUP_GUIDE.md)|g" \
    "$src_ubuntu/README.md" > "$pkg_dir/README.md"

chmod 0755 \
    "$pkg_dir/Install-OSCAR.command" \
    "$pkg_dir/Install-OSCAR.sh" \
    "$pkg_dir/oscar-installer-lib.py" \
    "$pkg_dir/oscar-installer-server.py" \
    "$pkg_dir/create-autoinstall-usb.sh" \
    "$pkg_dir/oscar-firstboot-wizard.sh" \
    "$pkg_dir/autoinstall/stage-oscar.sh" \
    "$pkg_dir/autoinstall/oscar-unpack-bundle.py" \
    "$pkg_dir/autoinstall/oscar-wizard" \
    "$pkg_dir/autoinstall/oscar-appliance-console.py" \
    "$pkg_dir/autoinstall/oscar-capture-install-failure.sh"
chmod 0644 \
    "$pkg_dir/Install-OSCAR.bat" \
    "$pkg_dir/oscar-installer-win.ps1" \
    "$pkg_dir/oscar-installer-win-lib.ps1" \
    "$pkg_dir/installer-ui/index.html" \
    "$pkg_dir/locales/"*.json \
    "$pkg_dir/release-signing-pubkey.pem" \
    "$pkg_dir/VERSION" \
    "$pkg_dir/create-autoinstall-usb.bat" \
    "$pkg_dir/create-autoinstall-usb.ps1" \
    "$pkg_dir/README.md" \
    "$pkg_dir/site-network.example.env" \
    "$pkg_dir/ansible-site-hosts.yml" \
    "$pkg_dir/autoinstall/user-data.yaml" \
    "$pkg_dir/autoinstall/meta-data" \
    "$pkg_dir/netplan/01-single-nic-static.yaml.example" \
    "$pkg_dir/netplan/02-dual-nic-operator-and-sensor-vlan.yaml.example"

python3 - "$pkg_dir" <<'PY'
import hashlib, pathlib, sys

pkg_dir = pathlib.Path(sys.argv[1])
lines = []
for path in sorted(pkg_dir.rglob("*"), key=lambda p: p.relative_to(pkg_dir).as_posix()):
    if not path.is_file() or path.name == "SHA256SUMS":
        continue
    rel = path.relative_to(pkg_dir).as_posix()
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    lines.append(f"{digest} *{rel}\n")
(pkg_dir / "SHA256SUMS").write_text("".join(lines), encoding="utf-8")
PY
chmod 0644 "$pkg_dir/SHA256SUMS"

rm -f -- "$zip_path"
python3 - "$stage_root" "$pkg_name" "$zip_path" <<'PY'
import os, pathlib, stat, sys, zipfile

stage_root = pathlib.Path(sys.argv[1])
pkg_name = sys.argv[2]
zip_path = pathlib.Path(sys.argv[3])
pkg_dir = stage_root / pkg_name

with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    for path in sorted(pkg_dir.rglob("*")):
        if not path.is_file():
            continue
        rel = path.relative_to(stage_root).as_posix()
        zi = zipfile.ZipInfo(rel)
        zi.date_time = (2026, 1, 1, 0, 0, 0)
        zi.compress_type = zipfile.ZIP_DEFLATED
        mode = 0o755 if (path.suffix in (".sh", ".py", ".command") or path.name == "oscar-wizard") else 0o644
        zi.external_attr = (stat.S_IFREG | mode) << 16
        zf.writestr(zi, path.read_bytes())

print(f"Packaged {zip_path} ({zip_path.stat().st_size} bytes)")
PY
