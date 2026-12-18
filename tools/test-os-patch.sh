#!/usr/bin/env bash
set -Eeuo pipefail

# Deterministic SCADA safety test suite for Ubuntu Host OS & Docker Patching:
#   - Verifies status/check/export-manifest zero-secret hygiene
#   - Generates an isolated GPG keypair and signed InRelease -> Packages -> .deb chain
#     to exercise verify-bundle completely offline (zero network required in CI)
#   - Proves fail-closed rejection of tampered .deb, tampered InRelease GPG signature,
#     tampered Packages, orphan Packages, [trusted=yes], untrusted mirrors, Zip-Slip,
#     and symlinks
#   - Proves apply safety gates: UPS on-battery refusal, low /boot refusal, LUKS2+TPM2
#     bootloader reboot hard-block (exit 4), and cancel-flag wait-for-idle (exit 130)
#   - Exercises oscar-host-admin.sh Linux allowlist + param validation + manifest export

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
patch_script="$repo_root/dist/release/oscar-os-patch.sh"
host_admin_script="$repo_root/dist/release/oscar-host-admin.sh"

tmp_dir=$(mktemp -d /tmp/oscar-test-ospatch.XXXXXX)
cleanup() {
    rm -rf "$tmp_dir"
}
trap cleanup EXIT

echo "==> 1. Syntax & read-only status / manifest hygiene checks"
bash -n "$patch_script"
bash "$patch_script" status --json > "$tmp_dir/status.json"
python3 - "$tmp_dir/status.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
for k in ("osPrettyName", "kernelRunning", "boot", "root", "ups", "tpm2Luks", "rebootRequired", "pendingSecurityCount"):
    assert k in d, f"Missing status key: {k}"
print("STATUS_JSON_OK:", d["osPrettyName"], "bootFreeMiB=", d["boot"]["freeMiB"])
PY

manifest_gz="$tmp_dir/os-manifest.json.gz"
bash "$patch_script" export-manifest --output "$manifest_gz" --json > "$tmp_dir/export.json"
python3 - "$manifest_gz" <<'PY'
import gzip, json, pathlib, sys
doc = json.loads(gzip.open(sys.argv[1], "rb").read().decode("utf-8"))
assert doc["schemaVersion"] == 1
assert doc["packageCount"] > 10
status_txt = doc["dpkgStatus"]
# Must never include Conffiles or Description prose
assert "\nConffiles:" not in status_txt
assert "\nDescription:" not in status_txt
print("EXPORT_MANIFEST_HYGIENE_OK: packages=", doc["packageCount"])
PY

echo "==> 2. Offline GPG InRelease -> Packages -> .deb cryptographic verification & tamper rejection"
command -v gpg >/dev/null 2>&1 || { echo "SKIP: gpg not installed"; exit 0; }
command -v gpgv >/dev/null 2>&1 || { echo "SKIP: gpgv not installed"; exit 0; }

gnupg_home="$tmp_dir/gnupg"
mkdir -p "$gnupg_home"
chmod 0700 "$gnupg_home"
export GNUPGHOME="$gnupg_home"
gpg --batch --passphrase '' --quick-generate-key "OSCAR Test Archive Key <test@example.invalid>" rsa2048 sign 1y >/dev/null 2>&1
gpg --export > "$tmp_dir/test-keyring.gpg"

stage="$tmp_dir/bundle-stage"
mkdir -p "$stage/meta" "$stage/apt-lists" "$stage/debs"
deb_name="testpkg_1.2.3-1ubuntu1_amd64.deb"
printf 'OSCAR-TEST-DEB-PAYLOAD-0123456789\n' > "$stage/debs/$deb_name"
deb_sha=$(sha256sum "$stage/debs/$deb_name" | awk '{print $1}')
deb_sz=$(stat -c '%s' "$stage/debs/$deb_name")

pkg_file="$stage/apt-lists/archive.ubuntu.com_ubuntu_dists_resolute_main_binary-amd64_Packages"
cat > "$pkg_file" <<EOF
Package: testpkg
Architecture: amd64
Version: 1.2.3-1ubuntu1
Filename: pool/main/t/testpkg/${deb_name}
Size: ${deb_sz}
SHA256: ${deb_sha}

EOF
pkg_sha=$(sha256sum "$pkg_file" | awk '{print $1}')
pkg_sz=$(stat -c '%s' "$pkg_file")

cat > "$tmp_dir/Release.unsigned" <<EOF
Origin: Ubuntu
Label: Ubuntu
Suite: resolute
Codename: resolute
Architectures: amd64
Components: main
SHA256:
 ${pkg_sha} ${pkg_sz} main/binary-amd64/Packages
EOF
inrelease_file="$stage/apt-lists/archive.ubuntu.com_ubuntu_dists_resolute_InRelease"
gpg --batch --yes --clearsign --output "$inrelease_file" "$tmp_dir/Release.unsigned" >/dev/null 2>&1

cat > "$stage/meta/apt-sources.list" <<'EOF'
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://archive.ubuntu.com/ubuntu resolute main
EOF
cat > "$stage/meta/manifest.json" <<EOF
{"schemaVersion":1,"codename":"resolute","arch":"amd64","builtAt":"2026-12-18T00:00:00Z","debCount":1,"debs":["${deb_name}"]}
EOF

valid_zip="$tmp_dir/valid-bundle.zip"
python3 - "$stage" "$valid_zip" <<'PY'
import pathlib, sys, zipfile
src, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for p in sorted(src.rglob("*")):
        if p.is_file():
            zf.write(p, p.relative_to(src).as_posix())
PY

OSCAR_OS_PATCH_KEYRINGS="$tmp_dir/test-keyring.gpg" bash "$patch_script" verify-bundle --bundle "$valid_zip" --json > "$tmp_dir/verified.json"
python3 - "$tmp_dir/verified.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert d["verified"] is True and d["verifiedInReleaseCount"] == 1 and d["verifiedPackagesCount"] == 1 and d["verifiedDebCount"] == 1
print("SYNTHETIC_GPG_BUNDLE_VERIFIED_OK")
PY

python3 - "$valid_zip" "$patch_script" "$tmp_dir" <<'PY'
import os, pathlib, subprocess, sys, zipfile

orig = pathlib.Path(sys.argv[1])
patch_sh = sys.argv[2]
tmp = pathlib.Path(sys.argv[3])
env = dict(os.environ)
env["OSCAR_OS_PATCH_KEYRINGS"] = str(tmp / "test-keyring.gpg")

def run_verify(zp: pathlib.Path):
    return subprocess.run(["bash", patch_sh, "verify-bundle", "--bundle", str(zp)], env=env, capture_output=True, text=True)

def mutate_zip(name, fn, extra=None):
    out = tmp / name
    with zipfile.ZipFile(orig, "r") as zin, zipfile.ZipFile(out, "w") as zout:
        for info in zin.infolist():
            data = fn(info.filename, zin.read(info.filename))
            zout.writestr(info, data)
        if extra:
            for k, v in extra.items():
                zout.writestr(k, v)
    return out

# 1. Tampered .deb
r = run_verify(mutate_zip("t1.zip", lambda fn, d: (d[:-1] + b"X") if fn.endswith(".deb") else d))
assert r.returncode != 0 and "Tampered or unverified .deb" in r.stderr, r.stderr

# 2. Tampered InRelease
r = run_verify(mutate_zip("t2.zip", lambda fn, d: d.replace(b"Ubuntu", b"UbuntX", 1) if fn.endswith("_InRelease") else d))
assert r.returncode != 0 and "GPG signature verification FAILED" in r.stderr, r.stderr

# 3. Tampered Packages
r = run_verify(mutate_zip("t3.zip", lambda fn, d: (d + b"\n") if fn.endswith("_Packages") else d))
assert r.returncode != 0 and "Tampered Packages index" in r.stderr, r.stderr

# 4. Orphan Packages not in any InRelease
r = run_verify(mutate_zip("t4.zip", lambda fn, d: d, extra={"apt-lists/archive.ubuntu.com_ubuntu_dists_fake_main_binary-amd64_Packages": b"Package: evil\n"}))
assert r.returncode != 0 and "Orphan Packages index" in r.stderr, r.stderr

# 5. [trusted=yes] rejected
r = run_verify(mutate_zip("t5.zip", lambda fn, d: d.replace(b"deb [", b"deb [trusted=yes ") if fn.endswith("apt-sources.list") else d))
assert r.returncode != 0 and "Rejected insecure APT option" in r.stderr, r.stderr

# 6. Untrusted mirror host rejected
r = run_verify(mutate_zip("t6.zip", lambda fn, d: d.replace(b"archive.ubuntu.com", b"evil.mirror.invalid") if fn.endswith("apt-sources.list") else d))
assert r.returncode != 0 and "Rejected untrusted APT repository host" in r.stderr, r.stderr

# 7. Zip-Slip rejected
z7 = tmp / "t7.zip"
with zipfile.ZipFile(z7, "w") as zout:
    zout.writestr("../../etc/pwn", b"x")
r = run_verify(z7)
assert r.returncode != 0 and "Zip-Slip" in r.stderr, r.stderr

# 8. Symlink entry rejected
z8 = tmp / "t8.zip"
with zipfile.ZipFile(z8, "w") as zout:
    zi = zipfile.ZipInfo("debs/link.deb")
    zi.external_attr = (0o120777 << 16)
    zout.writestr(zi, b"/etc/passwd")
r = run_verify(z8)
assert r.returncode != 0 and "Rejected symlink" in r.stderr, r.stderr

print("ALL_8_NEGATIVE_TAMPER_TESTS_PASSED")
PY

echo "==> 3. SCADA apply preflight safety gates (UPS battery, low /boot, TPM2 bootloader, cancel-flag)"
echo '{"status":"OB","onBattery":true,"batteryChargePct":35}' > "$tmp_dir/ups-ob.json"
if OSCAR_OS_PATCH_ALLOW_NONROOT=1 OSCAR_OS_PATCH_STATE_DIR="$tmp_dir/st" OSCAR_OS_PATCH_LOCK_DIR="$tmp_dir/lk" \
   OSCAR_OS_PATCH_UPS_FILE="$tmp_dir/ups-ob.json" OSCAR_OS_PATCH_KEYRINGS="$tmp_dir/test-keyring.gpg" \
   bash "$patch_script" apply --yes --skip-backup-sync --skip-host-check --bundle "$valid_zip" 2>"$tmp_dir/e1.txt"; then
    echo "FAIL: should have refused on UPS battery" >&2; exit 1
fi
grep -q "UPS battery power" "$tmp_dir/e1.txt"

if OSCAR_OS_PATCH_ALLOW_NONROOT=1 OSCAR_OS_PATCH_STATE_DIR="$tmp_dir/st" OSCAR_OS_PATCH_LOCK_DIR="$tmp_dir/lk" \
   OSCAR_OS_PATCH_UPS_FILE="$tmp_dir/no-ups.json" OSCAR_OS_PATCH_SIMULATE_BOOT_FREE_MIB=120 OSCAR_OS_PATCH_KEYRINGS="$tmp_dir/test-keyring.gpg" \
   bash "$patch_script" apply --yes --skip-backup-sync --skip-host-check --bundle "$valid_zip" 2>"$tmp_dir/e2.txt"; then
    echo "FAIL: should have refused on low /boot" >&2; exit 1
fi
grep -q "Insufficient free space on /boot" "$tmp_dir/e2.txt"

set +e
OSCAR_OS_PATCH_ALLOW_NONROOT=1 OSCAR_OS_PATCH_STATE_DIR="$tmp_dir/st" OSCAR_OS_PATCH_LOCK_DIR="$tmp_dir/lk" \
OSCAR_OS_PATCH_UPS_FILE="$tmp_dir/no-ups.json" OSCAR_OS_PATCH_SIMULATE_TPM2=1 OSCAR_OS_PATCH_SIMULATE_BOOTLOADER_CANDIDATE=shim-signed \
OSCAR_OS_PATCH_KEYRINGS="$tmp_dir/test-keyring.gpg" \
bash "$patch_script" apply --yes --reboot --skip-backup-sync --skip-host-check --bundle "$valid_zip" 2>"$tmp_dir/e3.txt"
tpm_rc=$?
set -e
[[ $tpm_rc -eq 4 ]] || { echo "FAIL: expected exit 4 on TPM2 bootloader block, got $tpm_rc"; cat "$tmp_dir/e3.txt"; exit 1; }
grep -q "LUKS2 + TPM2 is active" "$tmp_dir/e3.txt"

# Cancel flag test during wait-for-idle
touch "$tmp_dir/cancel.flag"
set +e
OSCAR_OS_PATCH_ALLOW_NONROOT=1 OSCAR_OS_PATCH_STATE_DIR="$tmp_dir/st" OSCAR_OS_PATCH_LOCK_DIR="$tmp_dir/lk" \
bash "$patch_script" apply --yes --cancel-file "$tmp_dir/cancel.flag" --wait-for-idle-seconds 10 2>"$tmp_dir/e4.txt"
cancel_rc=$?
set -e
[[ $cancel_rc -eq 130 ]] || { echo "FAIL: expected exit 130 on cancel flag, got $cancel_rc"; cat "$tmp_dir/e4.txt"; exit 1; }
echo "ALL_4_SAFETY_GATES_PASSED"

echo "==> 4. oscar-host-admin.sh Linux os-patch action allowlist & manifest round-trip"
ctrl_dir="$tmp_dir/host-admin-ctrl"
mkdir -p "$ctrl_dir/results" "$ctrl_dir/secrets"
req_id="aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
cat > "$ctrl_dir/request.json" <<EOF
{"schemaVersion":1,"requestId":"${req_id}","action":"os-patch-export-manifest","requestedBy":"admin","requestedAtUtc":"2026-12-18T00:00:00Z","params":{}}
EOF
OSCAR_HOST_ADMIN_ALLOW_NONROOT=1 OSCAR_HOST_ADMIN_CONTROL_DIR="$ctrl_dir" OSCAR_OS_PATCH_STATE_DIR="$tmp_dir/st" \
  bash "$host_admin_script" process-once >/dev/null
python3 - "$ctrl_dir/results/${req_id}.json" "$ctrl_dir/status.json" <<'PY'
import json, pathlib, sys
res = json.loads(pathlib.Path(sys.argv[1]).read_text())
st = json.loads(pathlib.Path(sys.argv[2]).read_text())
assert res["state"] == "SUCCEEDED", res
assert res["exitCode"] == 0, res
assert res["data"].get("packageCount", 0) > 10, res
assert "os-patch-check" in st["supportedActions"]
assert "os-patch-apply" in st["supportedActions"]
assert "os-patch-export-manifest" in st["supportedActions"]
print("HOST_ADMIN_LINUX_OS_PATCH_OK")
PY

echo "PASS: All SCADA Ubuntu OS patching tests passed!"
