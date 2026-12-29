#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ -z ${OSCAR_CTL_BIN:-} ]]; then
    _ctl_arch=$(uname -m)
    case "$_ctl_arch" in
        x86_64|amd64) _ctl_arch=amd64 ;;
        aarch64|arm64) _ctl_arch=arm64 ;;
    esac
    _ctl_cand="$repo_root/build/oscar-ctl/bin/oscar-ctl-linux-${_ctl_arch}"
    if [[ -x $_ctl_cand ]]; then
        export OSCAR_CTL_BIN="$_ctl_cand"
    fi
fi
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-sec-hardening-test.XXXXXX")
cleanup() { rm -rf -- "$work_dir"; }
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

pass() {
    printf '  [OK] %s\n' "$*"
}

echo "=== OSCAR 4.0 Security Hardening Regression Suite ==="

# ------------------------------------------------------------------------------
# 1. C-4: Mandatory 64-hex expectedSha256 + Ed25519 signature verification
# ------------------------------------------------------------------------------
echo "--- [C-4] Staged update SHA-256 & Ed25519 signature verification ---"
c4_dir="$work_dir/c4"
c4_deploy="$c4_dir/deploy/oscar-4.0.0"
c4_bridge="$c4_dir/bridge"
c4_lock="$c4_dir/lock"
mkdir -p "$c4_deploy/secrets" "$c4_bridge/staged" "$c4_lock"
cp "$repo_root/dist/release/oscar-common.sh" "$c4_deploy/oscar-common.sh"
cp "$repo_root/dist/release/oscar-update.sh" "$c4_deploy/oscar-update.sh"
chmod +x "$c4_deploy/oscar-common.sh" "$c4_deploy/oscar-update.sh"
printf 'OSCAR_VERSION=4.0.0\n' >"$c4_deploy/.env"
printf 'OSCAR_VERSION=4.0.0\n' >"$c4_deploy/.env.example"

# Build a minimal valid release ZIP fixture
c4_zip_src="$c4_dir/zip-src/oscar-4.0.1"
mkdir -p "$c4_zip_src"
printf 'OSCAR_VERSION=4.0.1\n' >"$c4_zip_src/.env.example"
printf '#!/usr/bin/env bash\nexit 0\n' >"$c4_zip_src/oscar-setup.sh"
printf 'name: oscar\n' >"$c4_zip_src/compose.yaml"
(cd "$c4_dir/zip-src" && zip -qr "$c4_dir/oscar-4.0.1.zip" oscar-4.0.1)
c4_zip="$c4_dir/oscar-4.0.1.zip"
c4_sha=$(sha256sum "$c4_zip" | awk '{print $1}')

# 1a. Blank expectedSha256 on staged update request MUST be rejected
cp "$c4_zip" "$c4_bridge/staged/oscar-4.0.1.zip"
printf '{"action":"upgrade-staged","bundleFileName":"oscar-4.0.1.zip","expectedSha256":""}\n' >"$c4_bridge/request.json"
OSCAR_UPDATE_ALLOW_NONROOT=1 OSCAR_UPDATE_CONTROL_DIR="$c4_bridge" OSCAR_UPDATE_LOCK_DIR="$c4_lock" \
    bash "$c4_deploy/oscar-update.sh" poll-bridge >/dev/null 2>&1 || true
grep -Fq '"state": "FAILED"' "$c4_bridge/status.json" || fail "Blank expectedSha256 did not fail"
grep -Eq 'valid 64-character SHA-256|64-hex expectedSha256' "$c4_bridge/status.json" || fail "Missing SHA-256 error detail in status.json"
pass "Blank expectedSha256 rejected on upgrade-staged"

# 1b. Malformed expectedSha256 MUST be rejected
printf '{"action":"upgrade-staged","bundleFileName":"oscar-4.0.1.zip","expectedSha256":"not-a-sha256"}\n' >"$c4_bridge/request.json"
OSCAR_UPDATE_ALLOW_NONROOT=1 OSCAR_UPDATE_CONTROL_DIR="$c4_bridge" OSCAR_UPDATE_LOCK_DIR="$c4_lock" \
    bash "$c4_deploy/oscar-update.sh" poll-bridge >/dev/null 2>&1 || true
grep -Fq '"state": "FAILED"' "$c4_bridge/status.json" || fail "Malformed expectedSha256 did not fail"
pass "Malformed expectedSha256 rejected on upgrade-staged"

# 1c. Ed25519 signature verification (missing, tampered, valid raw, valid base64, fail-closed env)
openssl genpkey -algorithm ED25519 -out "$c4_dir/release-priv.pem" >/dev/null 2>&1
openssl pkey -in "$c4_dir/release-priv.pem" -pubout -out "$c4_deploy/secrets/release-signing-pubkey.pem" >/dev/null 2>&1
openssl pkeyutl -sign -inkey "$c4_dir/release-priv.pem" -rawin -in "$c4_zip" -out "$c4_zip.sig.raw"
base64 -w 0 "$c4_zip.sig.raw" >"$c4_zip.sig.b64"

run_verify_sig() {
    local zip_arg=$1 req_env=${2:-false} pub_env=${3:-}
    local wt zip_sha rc=0
    wt=$(mktemp -d "${work_dir}/sig-check.XXXXXX")
    zip_sha=$(sha256sum "$zip_arg" | awk '{print $1}')
    rm -rf -- "$c4_dir/deploy/oscar-4.0.1"
    if [[ -n $pub_env ]]; then
        OSCAR_REQUIRE_SIGNED_UPDATES="$req_env" \
        OSCAR_RELEASE_SIGNING_PUBKEY="$pub_env" \
        OSCAR_UPDATE_ALLOW_NONROOT=1 \
        OSCAR_UPDATE_DRY_RUN_UPGRADE=1 \
        OSCAR_UPDATE_MIN_DISK_GIB=1 \
        OSCAR_UPDATE_CONTROL_DIR="$wt/ctrl" \
        OSCAR_UPDATE_LOCK_DIR="$wt/lock" \
            bash "$c4_deploy/oscar-update.sh" apply --from-zip "$zip_arg" --sha256 "$zip_sha" || rc=$?
    else
        env -u OSCAR_RELEASE_SIGNING_PUBKEY \
        OSCAR_REQUIRE_SIGNED_UPDATES="$req_env" \
        OSCAR_UPDATE_ALLOW_NONROOT=1 \
        OSCAR_UPDATE_DRY_RUN_UPGRADE=1 \
        OSCAR_UPDATE_MIN_DISK_GIB=1 \
        OSCAR_UPDATE_CONTROL_DIR="$wt/ctrl" \
        OSCAR_UPDATE_LOCK_DIR="$wt/lock" \
            bash "$c4_deploy/oscar-update.sh" apply --from-zip "$zip_arg" --sha256 "$zip_sha" || rc=$?
    fi
    rm -rf -- "$wt" "$c4_dir/deploy/oscar-4.0.1"
    return "$rc"
}

# Missing .sig with pubkey present MUST fail
rm -f "$c4_zip.sig" "$c4_zip.minisig"
if run_verify_sig "$c4_zip" false "" >/dev/null 2>&1; then
    fail "Unsigned ZIP was accepted when release-signing-pubkey.pem is provisioned"
fi
pass "Unsigned ZIP rejected when release-signing-pubkey.pem is provisioned"

# An unsafe pinned key (here a symlink) MUST fail closed, not be treated as "no key configured"
ln -sf "$c4_deploy/secrets/release-signing-pubkey.pem" "$c4_deploy/pubkey-link.pem"
if run_verify_sig "$c4_zip" false "$c4_deploy/pubkey-link.pem" >/dev/null 2>&1; then
    fail "Unsigned ZIP was accepted when the pinned release signing key is an unsafe symlink"
fi
rm -f "$c4_deploy/pubkey-link.pem"
pass "Unsafe (symlinked) pinned release signing key fails closed"

# Tampered .sig MUST fail
printf 'tampered-signature-bytes' >"$c4_zip.sig"
if run_verify_sig "$c4_zip" false "" >/dev/null 2>&1; then
    fail "Tampered Ed25519 signature was accepted"
fi
pass "Tampered Ed25519 signature rejected"

# Valid raw 64-byte Ed25519 .sig MUST pass
cp "$c4_zip.sig.raw" "$c4_zip.sig"
run_verify_sig "$c4_zip" false "" || fail "Valid raw Ed25519 signature was rejected"
pass "Valid raw 64-byte Ed25519 signature verified"

# Valid base64-encoded Ed25519 .sig MUST pass
cp "$c4_zip.sig.b64" "$c4_zip.sig"
run_verify_sig "$c4_zip" false "" || fail "Valid base64 Ed25519 signature was rejected"
pass "Valid base64-encoded Ed25519 signature verified"

# Bundled root-level release-signing-pubkey.pem MUST also enforce Ed25519 verification
rm -f "$c4_deploy/secrets/release-signing-pubkey.pem"
openssl pkey -in "$c4_dir/release-priv.pem" -pubout -out "$c4_deploy/release-signing-pubkey.pem" >/dev/null 2>&1
rm -f "$c4_zip.sig"
if run_verify_sig "$c4_zip" false "" >/dev/null 2>&1; then
    fail "Unsigned ZIP was accepted when bundled release-signing-pubkey.pem is present"
fi
cp "$c4_zip.sig.raw" "$c4_zip.sig"
run_verify_sig "$c4_zip" false "" || fail "Valid Ed25519 signature rejected with bundled release-signing-pubkey.pem"
pass "Bundled root-level release-signing-pubkey.pem enforces Ed25519 signature verification"

# 1c-2. Multi-key PEM bridge rotation (2-key bundle accepts key1 & key2, rejects key3; 0-key & >16-key rejected)
openssl genpkey -algorithm ED25519 -out "$c4_dir/release-priv-2.pem" >/dev/null 2>&1
openssl pkey -in "$c4_dir/release-priv-2.pem" -pubout -out "$c4_dir/release-pub-2.pem" >/dev/null 2>&1
openssl genpkey -algorithm ED25519 -out "$c4_dir/release-priv-3.pem" >/dev/null 2>&1
openssl pkeyutl -sign -inkey "$c4_dir/release-priv-2.pem" -rawin -in "$c4_zip" -out "$c4_zip.sig.key2"
openssl pkeyutl -sign -inkey "$c4_dir/release-priv-3.pem" -rawin -in "$c4_zip" -out "$c4_zip.sig.key3"
cat "$c4_deploy/release-signing-pubkey.pem" "$c4_dir/release-pub-2.pem" >"$c4_dir/bridge-pubkeys.pem"
cp "$c4_dir/bridge-pubkeys.pem" "$c4_deploy/release-signing-pubkey.pem"

cp "$c4_zip.sig.raw" "$c4_zip.sig"
run_verify_sig "$c4_zip" false "" || fail "2-key bridge PEM rejected signature from key #1"
cp "$c4_zip.sig.key2" "$c4_zip.sig"
run_verify_sig "$c4_zip" false "" || fail "2-key bridge PEM rejected signature from key #2"
cp "$c4_zip.sig.key3" "$c4_zip.sig"
if run_verify_sig "$c4_zip" false "" >/dev/null 2>&1; then
    fail "2-key bridge PEM accepted signature from untrusted key #3"
fi
printf 'not-a-pem-key\n' >"$c4_deploy/release-signing-pubkey.pem"
cp "$c4_zip.sig.raw" "$c4_zip.sig"
if run_verify_sig "$c4_zip" false "" >/dev/null 2>&1; then
    fail "Empty/invalid PEM key bundle was accepted"
fi
: >"$c4_dir/too-many-keys.pem"
for _i in $(seq 1 17); do
    cat "$c4_dir/release-pub-2.pem" >>"$c4_dir/too-many-keys.pem"
done
cp "$c4_dir/too-many-keys.pem" "$c4_deploy/release-signing-pubkey.pem"
cp "$c4_zip.sig.key2" "$c4_zip.sig"
if run_verify_sig "$c4_zip" false "" >/dev/null 2>&1; then
    fail "PEM key bundle exceeding 16 keys was accepted"
fi
pass "Multi-key PEM bridge rotation accepts pinned keys 1 & 2 and rejects key 3, 0-key, and >16-key bundles"

# 1c-3. tools/init-release-signing-key.sh (refuses inside-git, initial, --rotate, refuses accidental overwrite)
init_repo="$c4_dir/fake-repo"
init_keys="$c4_dir/offline-keys"
mkdir -p "$init_repo/tools" "$init_repo/dist/release"
cp "$repo_root/tools/init-release-signing-key.sh" "$init_repo/tools/init-release-signing-key.sh"
chmod +x "$init_repo/tools/init-release-signing-key.sh"
if bash "$init_repo/tools/init-release-signing-key.sh" --out-dir "$init_repo/leaked-keys" >/dev/null 2>&1; then
    fail "init-release-signing-key.sh allowed writing private key inside git checkout"
fi
bash "$init_repo/tools/init-release-signing-key.sh" --out-dir "$init_keys" --repo "ORNL/oscar" >/dev/null
[[ -s "$init_repo/dist/release/release-signing-pubkey.pem" ]] || fail "init-release-signing-key.sh did not write pinned pubkey"
priv_count=$(find "$init_keys" -maxdepth 1 -name 'oscar-release-signing-*.key.pem' | wc -l)
[[ $priv_count -eq 1 ]] || fail "Expected 1 generated private key, found $priv_count"
priv_perm=$(stat -c '%a' "$init_keys"/oscar-release-signing-*.key.pem)
[[ $priv_perm == "600" ]] || fail "Generated private key permission was $priv_perm (expected 600)"
if bash "$init_repo/tools/init-release-signing-key.sh" --out-dir "$init_keys" >/dev/null 2>&1; then
    fail "init-release-signing-key.sh overwrote existing pubkey without --rotate or --force"
fi
sleep 1
bash "$init_repo/tools/init-release-signing-key.sh" --out-dir "$init_keys" --rotate >/dev/null
key_blocks=$(grep -c '^-----BEGIN PUBLIC KEY-----$' "$init_repo/dist/release/release-signing-pubkey.pem")
[[ $key_blocks -eq 2 ]] || fail "Expected 2 PEM blocks after --rotate, found $key_blocks"
pass "tools/init-release-signing-key.sh blocks in-repo keys, sets 0600, and appends cleanly with --rotate"

# OSCAR_REQUIRE_SIGNED_UPDATES=true without pubkey MUST fail closed
rm -f "$c4_deploy/release-signing-pubkey.pem"
if run_verify_sig "$c4_zip" true "" >/dev/null 2>&1; then
    fail "OSCAR_REQUIRE_SIGNED_UPDATES=true did not fail closed when pubkey missing"
fi
pass "OSCAR_REQUIRE_SIGNED_UPDATES=true fails closed without pubkey"

# 1d. release.yml Ed25519 signing step contract, job isolation, multi-key bridge support (Go oscar-ctl) & YAML syntax
python3 - "$repo_root/.github/workflows/release.yml" "$repo_root/oscar-ctl/pkg/crypto/ed25519.go" "$repo_root/oscar-ctl/pkg/update/verify.go" <<'PY' || fail "release.yml / oscar-ctl C-4 Ed25519 signing contract check failed"
import sys, pathlib
txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
for needle in (
    "id: sign_release",
    "OSCAR_RELEASE_SIGNING_PRIVATE_KEY: ${{ secrets.OSCAR_RELEASE_SIGNING_PRIVATE_KEY }}",
    "openssl pkeyutl -sign -inkey",
    "openssl pkeyutl -verify -pubin -inkey",
    "derived_norm not in blocks",
    "required_files+=(release-signing-pubkey.pem)",
    "sign-and-publish:",
    "gh release upload",
):
    assert needle in txt, f"Missing expected release.yml C-4 snippet: {needle}"
assert "softprops/action-gh-release" not in txt, "release.yml must not use third-party softprops/action-gh-release"
assert "actions/cache@" not in txt, "release.yml must remain cache-free"
go_ed = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
go_upd = pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
for needle in ("MaxEd25519BundleKeys", "PUBLIC KEY", "VerifyEd25519File", "VerifyEd25519Stream"):
    assert needle in go_ed, f"Missing expected oscar-ctl/pkg/crypto/ed25519.go multi-key snippet: {needle}"
for needle in ("ResolveReleaseSigningPubkey", "VerifyReleaseSignature", "crypto.VerifyEd25519File"):
    assert needle in go_upd, f"Missing expected oscar-ctl/pkg/update/verify.go snippet: {needle}"
try:
    import yaml
    doc = yaml.safe_load(txt)
    assert isinstance(doc, dict) and "jobs" in doc
    build_job = doc["jobs"]["build"]
    sign_job = doc["jobs"]["sign-and-publish"]
    assert build_job.get("permissions", {}).get("contents") == "read", "build job must hold contents: read only"
    assert "OSCAR_RELEASE_SIGNING_PRIVATE_KEY" not in str(build_job), "build job must never reference signing private key"
    assert "trivy-action" not in str(sign_job), "sign-and-publish job must never run trivy-action"
except ImportError:
    pass
PY
pass "release.yml and oscar-ctl multi-key Ed25519 signing contracts verified"

# ------------------------------------------------------------------------------
# 2. C-5: Symlink / TOCTOU resistance in update, sandbox, and USB backup bridges
# ------------------------------------------------------------------------------
echo "--- [C-5] Bridge symlink & TOCTOU resistance ---"
c5_dir="$work_dir/c5"
mkdir -p "$c5_dir/update-bridge/staged" "$c5_dir/sandbox-bridge" "$c5_dir/usb-bridge" "$c5_dir/lock"
c5_sentinel="$c5_dir/host-root-sentinel.txt"
printf 'UNTOUCHED-HOST-SECRET\n' >"$c5_sentinel"

# 2a. oscar-update.sh: symlinked request.json & status.json MUST NOT touch sentinel
ln -s "$c5_sentinel" "$c5_dir/update-bridge/request.json"
ln -s "$c5_sentinel" "$c5_dir/update-bridge/status.json"
OSCAR_UPDATE_ALLOW_NONROOT=1 OSCAR_UPDATE_CONTROL_DIR="$c5_dir/update-bridge" OSCAR_UPDATE_LOCK_DIR="$c5_dir/lock" \
    bash "$c4_deploy/oscar-update.sh" poll-bridge >/dev/null 2>&1 || true
[[ $(cat "$c5_sentinel") == 'UNTOUCHED-HOST-SECRET' ]] || fail "oscar-update.sh followed symlink into host sentinel!"
[[ ! -L "$c5_dir/update-bridge/request.json" ]] || fail "oscar-update.sh did not clear symlinked request.json"
pass "oscar-update.sh rejected symlinked request.json/status.json without touching sentinel"

# 2b. oscar-update.sh: symlinked staged ZIP MUST be rejected
ln -s "$c5_sentinel" "$c5_dir/update-bridge/staged/oscar-4.0.1.zip"
sentinel_sha=$(sha256sum "$c5_sentinel" | awk '{print $1}')
printf '{"action":"upgrade-staged","bundleFileName":"oscar-4.0.1.zip","expectedSha256":"%s"}\n' "$sentinel_sha" >"$c5_dir/update-bridge/request.json"
OSCAR_UPDATE_ALLOW_NONROOT=1 OSCAR_UPDATE_CONTROL_DIR="$c5_dir/update-bridge" OSCAR_UPDATE_LOCK_DIR="$c5_dir/lock" \
    bash "$c4_deploy/oscar-update.sh" poll-bridge >/dev/null 2>&1 || true
grep -Fq '"state": "FAILED"' "$c5_dir/update-bridge/status.json" || fail "Symlinked staged ZIP was not rejected"
grep -Eq 'symlink|symbolic link|non-regular|reparse|unsafe' "$c5_dir/update-bridge/status.json" || fail "Unexpected failure reason for symlinked staged ZIP: $(cat "$c5_dir/update-bridge/status.json")"
[[ $(cat "$c5_sentinel") == 'UNTOUCHED-HOST-SECRET' ]] || fail "Symlinked staged ZIP modified sentinel"
pass "oscar-update.sh rejected symlinked staged bundle ZIP"

# 2c. oscar-sandbox.sh: symlinked status.json replaced atomically without following symlink
ln -s "$c5_sentinel" "$c5_dir/sandbox-bridge/status.json"
ln -s "$c5_sentinel" "$c5_dir/sandbox-bridge/request.json"
bash -c '
    set -euo pipefail
    eval "$(sed -n "/^sandbox_bridge_helper()/,/^}/p" "$1")"
    sandbox_bridge_helper write-file "$2" status.json 0644 <<< "{\"state\":\"stopped\"}"
    popped=$(sandbox_bridge_helper pop-request "$2" request.json || true)
    [[ -z $popped ]]
' _ "$repo_root/dist/release/oscar-sandbox.sh" "$c5_dir/sandbox-bridge"
[[ $(cat "$c5_sentinel") == 'UNTOUCHED-HOST-SECRET' ]] || fail "oscar-sandbox.sh followed symlink into host sentinel!"
[[ -f "$c5_dir/sandbox-bridge/status.json" && ! -L "$c5_dir/sandbox-bridge/status.json" ]] || fail "oscar-sandbox.sh did not replace symlinked status.json with regular file"
pass "oscar-sandbox.sh rejected symlinked request.json and atomically replaced symlinked status.json"

# 2d. oscar-usb-backup.sh: symlinked status.json/request.json safe
ln -s "$c5_sentinel" "$c5_dir/usb-bridge/status.json"
ln -s "$c5_sentinel" "$c5_dir/usb-bridge/request.json"
bash -c '
    set -euo pipefail
    eval "$(sed -n "/^usb_bridge_helper()/,/^}/p" "$1")"
    usb_bridge_helper write-file "$2" status.json 0644 <<< "{\"status\":\"IDLE\"}"
    popped=$(usb_bridge_helper pop-request "$2" request.json || true)
    [[ -z $popped ]]
' _ "$repo_root/dist/release/oscar-usb-backup.sh" "$c5_dir/usb-bridge"
[[ $(cat "$c5_sentinel") == 'UNTOUCHED-HOST-SECRET' ]] || fail "oscar-usb-backup.sh followed symlink into host sentinel!"
[[ -f "$c5_dir/usb-bridge/status.json" && ! -L "$c5_dir/usb-bridge/status.json" ]] || fail "oscar-usb-backup.sh did not replace symlinked status.json"
pass "oscar-usb-backup.sh rejected symlinked request.json and atomically replaced symlinked status.json"

# ------------------------------------------------------------------------------
# 3. C-6 & H-9: Windows PowerShell injection/ACL hardening + Sandbox ephemeral TLS
# ------------------------------------------------------------------------------
echo "--- [C-6 & H-9] Sandbox ephemeral TLS & Windows PowerShell hardening ---"
# 3a. Sandbox TLS: NEVER copy production server.key into disposable runtime dir;
# mount host tls/server.{crt,key} read-only directly into Nginx gateway when
# present (preventing HSTS lockout on :8444), and generate an ephemeral keypair
# fallback when no deployment TLS exists.
h9_dir="$work_dir/h9"
h9_deploy="$h9_dir/deploy"
h9_rt="$h9_dir/runtime"
h9_rt_ephem="$h9_dir/runtime-ephem"
mkdir -p "$h9_deploy/tls" "$h9_deploy/secrets" "$h9_rt" "$h9_rt_ephem"
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$h9_deploy/tls/server.key" -out "$h9_deploy/tls/server.crt" \
    -days 30 -subj "/CN=prod.example.invalid" >/dev/null 2>&1
cp "$repo_root/dist/release/oscar-sandbox.sh" "$h9_deploy/oscar-sandbox.sh"
printf 'OSCAR_VERSION=4.0.1\nOSCAR_HOSTNAME=prod.example.invalid\n' >"$h9_deploy/.env"
bash -c '
    set -euo pipefail
    script_dir=$1; runtime_dir=$2; prod_state_volume=nonexistent_vol_for_test
    fail() { printf "ERR: %s\n" "$*" >&2; exit 1; }
    oscar_version() { printf "4.0.1"; }
    eval "$(sed -n "/^env_value()/,/^}/p" "$script_dir/oscar-sandbox.sh")"
    eval "$(sed -n "/^resolve_sandbox_tls_files()/,/^}/p" "$script_dir/oscar-sandbox.sh")"
    eval "$(sed -n "/^prepare_sandbox_secrets_and_tls()/,/^}/p" "$script_dir/oscar-sandbox.sh")"
    prepare_sandbox_secrets_and_tls "SandboxTestPass!2026"
    resolve_sandbox_tls_files
    [[ $sandbox_tls_cert_file == "$script_dir/tls/server.crt" ]] || fail "Expected host server.crt mount, got $sandbox_tls_cert_file"
    [[ $sandbox_tls_key_file == "$script_dir/tls/server.key" ]] || fail "Expected host server.key mount, got $sandbox_tls_key_file"
' _ "$h9_deploy" "$h9_rt"
[[ ! -e "$h9_rt/tls/private-key.pem" && ! -e "$h9_rt/tls/certificate.pem" ]] || fail "Sandbox must NEVER copy production tls/server.{crt,key} into disposable runtime dir!"

# Fallback case: without host tls/server.{crt,key}, sandbox generates a fresh ephemeral keypair
h9_ephem_deploy="$h9_dir/deploy-ephem"
mkdir -p "$h9_ephem_deploy/secrets"
cp "$repo_root/dist/release/oscar-sandbox.sh" "$h9_ephem_deploy/oscar-sandbox.sh"
printf 'OSCAR_VERSION=4.0.1\nOSCAR_HOSTNAME=prod.example.invalid\n' >"$h9_ephem_deploy/.env"
bash -c '
    set -euo pipefail
    script_dir=$1; runtime_dir=$2; prod_state_volume=nonexistent_vol_for_test
    fail() { printf "ERR: %s\n" "$*" >&2; exit 1; }
    oscar_version() { printf "4.0.1"; }
    eval "$(sed -n "/^env_value()/,/^}/p" "$script_dir/oscar-sandbox.sh")"
    eval "$(sed -n "/^resolve_sandbox_tls_files()/,/^}/p" "$script_dir/oscar-sandbox.sh")"
    eval "$(sed -n "/^prepare_sandbox_secrets_and_tls()/,/^}/p" "$script_dir/oscar-sandbox.sh")"
    prepare_sandbox_secrets_and_tls "SandboxTestPass!2026"
    resolve_sandbox_tls_files
    [[ $sandbox_tls_cert_file == "$runtime_dir/tls/certificate.pem" ]] || fail "Expected ephemeral cert fallback"
    [[ $sandbox_tls_key_file == "$runtime_dir/tls/private-key.pem" ]] || fail "Expected ephemeral key fallback"
' _ "$h9_ephem_deploy" "$h9_rt_ephem"
[[ -s "$h9_rt_ephem/tls/private-key.pem" && -s "$h9_rt_ephem/tls/certificate.pem" ]] || fail "Sandbox failed to generate ephemeral TLS keypair fallback"
openssl x509 -in "$h9_rt_ephem/tls/certificate.pem" -noout -subject | grep -Fq 'prod.example.invalid' || fail "Ephemeral sandbox cert missing expected CN"

# Verify compose.sandbox.yaml mounts sandbox_tls_private_key ONLY in gateway (never oscar/postgres)
python3 - "$repo_root/dist/release/compose.sandbox.yaml" <<'PY'
import pathlib, re, sys
txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
oscar_block = txt.split("\n  oscar:\n", 1)[1].split("\n  postgres:\n", 1)[0]
pg_block = txt.split("\n  postgres:\n", 1)[1].split("\nnetworks:\n", 1)[0]
assert "sandbox_tls_private_key" not in oscar_block, "sandbox_tls_private_key must not mount into sandbox oscar container"
assert "sandbox_tls_private_key" not in pg_block, "sandbox_tls_private_key must not mount into sandbox postgres container"
assert "OSCAR_SANDBOX_TLS_CERT_FILE" in txt and "OSCAR_SANDBOX_TLS_KEY_FILE" in txt, "compose.sandbox.yaml missing host-TLS read-only secret override"
PY
pass "oscar-sandbox.sh never copies production server.key, mounts host TLS read-only in Nginx gateway only, and falls back to ephemeral TLS"

# 3b. PowerShell & Go oscar-ctl C-4/C-6/H-9/H-11 hardening checks
python3 - "$repo_root" <<'PY'
import pathlib, sys

repo = pathlib.Path(sys.argv[1])
root = repo / "dist" / "release"
go_pkg = repo / "oscar-ctl" / "pkg"

# Retired PS1 runtime bodies now live in pure-Go oscar-ctl (verify all C-4/C-6/H-9/H-11 invariants)
upd_go = (go_pkg / "update" / "updater.go").read_text(encoding="utf-8") + (go_pkg / "update" / "verify.go").read_text(encoding="utf-8")
assert "VerifyReleaseSignature" in upd_go, "C-4: VerifyReleaseSignature missing in oscar-ctl/pkg/update"
assert "ExtractZipSafe" in upd_go, "H-11: bundle.ExtractZipSafe call missing in oscar-ctl/pkg/update"
assert "ProtectSecretPath" in upd_go, "H-9: ProtectSecretPath missing in oscar-ctl/pkg/update"
assert "resolveStagedBundlePath" in upd_go, "C-6: strict staged bundle path check missing in oscar-ctl/pkg/update"

ra_go = (go_pkg / "remoteaccess" / "remoteaccess.go").read_text(encoding="utf-8")
assert "ProtectSecretPath" in ra_go, "H-9: ProtectSecretPath missing in oscar-ctl/pkg/remoteaccess"

acl_go = (go_pkg / "runtime" / "acl_windows.go").read_text(encoding="utf-8")
assert "/inheritance:r" in acl_go and "*S-1-5-18" in acl_go and "*S-1-5-32-544" in acl_go, \
    "H-9: Windows icacls lockdown missing in oscar-ctl/pkg/runtime/acl_windows.go"

for rel in ["oscar-sandbox.ps1", "oscar-usb-backup.ps1"]:
    txt = (root / rel).read_text(encoding="utf-8")
    assert "Protect-OscarSecretPath" in txt, f"H-9: Protect-OscarSecretPath missing in {rel}"
    assert "/inheritance:r" in txt and "*S-1-5-18" in txt and "*S-1-5-32-544" in txt, f"H-9: icacls lockdown missing in {rel}"

sandbox_ps1 = (root / "oscar-sandbox.ps1").read_text(encoding="utf-8")
assert "server.key" not in sandbox_ps1 or "Copy-Item" not in "\n".join(
    line for line in sandbox_ps1.splitlines() if "server.key" in line
), "H-9: oscar-sandbox.ps1 still copies production server.key"

# Guard against PowerShell cat /run/secrets regression (OSCAR design invariant)
for ps1 in root.rglob("*.ps1"):
    txt = ps1.read_text(encoding="utf-8")
    assert "cat /run/secrets/" not in txt, f"Invariant violation: 'cat /run/secrets/' found in {ps1}"
PY
pass "Windows .ps1 and Go oscar-ctl enforce C-4/C-6/H-9/H-11 hardening and zero cat /run/secrets regressions"

# ------------------------------------------------------------------------------
# 4. H-10 & M-12: USB backup export-backup-key authorization gate + LATEST traversal
# ------------------------------------------------------------------------------
echo "--- [H-10 & M-12] USB backup key-export host gate & LATEST snapshot_id validation ---"
h10_dir="$work_dir/h10"
h10_marker="$h10_dir/key-export.allow"
mkdir -p "$h10_dir"

# Default: unauthorized
if OSCAR_USB_KEY_EXPORT_MARKER="$h10_marker" bash -c '
    set -euo pipefail
    script_dir=$2
    eval "$(sed -n "/^env_value()/,/^}/p" "$1")"
    eval "$(sed -n "/^key_export_marker_file()/,/^}/p" "$1")"
    eval "$(sed -n "/^is_bridge_key_export_authorized()/,/^}/p" "$1")"
    is_bridge_key_export_authorized
' _ "$repo_root/dist/release/oscar-usb-backup.sh" "$h10_dir"; then
    fail "export-backup-key authorized by default without host approval!"
fi
pass "export-backup-key fails closed by default"

# Expired marker: unauthorized
printf '1000000000\n' >"$h10_marker"
chmod 0600 "$h10_marker"
if OSCAR_USB_KEY_EXPORT_MARKER="$h10_marker" bash -c '
    set -euo pipefail
    script_dir=$2
    eval "$(sed -n "/^env_value()/,/^}/p" "$1")"
    eval "$(sed -n "/^key_export_marker_file()/,/^}/p" "$1")"
    eval "$(sed -n "/^is_bridge_key_export_authorized()/,/^}/p" "$1")"
    is_bridge_key_export_authorized
' _ "$repo_root/dist/release/oscar-usb-backup.sh" "$h10_dir"; then
    fail "Expired key-export marker was accepted!"
fi
pass "Expired export-backup-key marker rejected"

# Fresh TTL marker via authorize-key-export: authorized, then revoked
OSCAR_USB_KEY_EXPORT_MARKER="$h10_marker" bash -c '
    set -euo pipefail
    script_dir=$2
    fail() { printf "ERR: %s\n" "$*" >&2; exit 1; }
    require_root() { :; }
    eval "$(sed -n "/^env_value()/,/^}/p" "$1")"
    eval "$(sed -n "/^key_export_marker_file()/,/^}/p" "$1")"
    eval "$(sed -n "/^is_bridge_key_export_authorized()/,/^}/p" "$1")"
    eval "$(sed -n "/^cmd_authorize_key_export()/,/^}/p" "$1")"
    cmd_authorize_key_export --ttl-seconds 120 >/dev/null
    is_bridge_key_export_authorized
    cmd_authorize_key_export --revoke >/dev/null
    if is_bridge_key_export_authorized; then exit 1; fi
' _ "$repo_root/dist/release/oscar-usb-backup.sh" "$h10_dir"
pass "authorize-key-export grants short-lived approval and --revoke clears it"

# M-12: snapshot_id validation rejects traversal
for bad_snap in "../../etc/passwd" "../escape" ".hidden" "snap/sub" "bad;cmd"; do
    if bash -c '
        set -euo pipefail
        eval "$(sed -n "/^valid_snapshot_id()/,/^}/p" "$1")"
        valid_snapshot_id "$2"
    ' _ "$repo_root/dist/release/oscar-usb-backup.sh" "$bad_snap"; then
        fail "M-12: malicious snapshot_id accepted: $bad_snap"
    fi
done
bash -c '
    set -euo pipefail
    eval "$(sed -n "/^valid_snapshot_id()/,/^}/p" "$1")"
    valid_snapshot_id "20261130T020000Z-abc12345"
' _ "$repo_root/dist/release/oscar-usb-backup.sh" || fail "Valid snapshot_id rejected"
pass "M-12: external USB LATEST snapshot_id rejects path traversal and accepts valid IDs"

# ------------------------------------------------------------------------------
# 5. H-11: Zip-Slip / Symlink extraction rejection & Nginx gateway hardening
# ------------------------------------------------------------------------------
echo "--- [H-11] Zip-Slip / Symlink validation & Nginx default.conf ---"
h11_dir="$work_dir/h11"
mkdir -p "$h11_dir"
python3 - "$h11_dir" <<'PY'
import pathlib, stat, zipfile, sys

d = pathlib.Path(sys.argv[1])

with zipfile.ZipFile(d / "traversal.zip", "w") as zf:
    zf.writestr("../../pwned.txt", "boom")

with zipfile.ZipFile(d / "absolute.zip", "w") as zf:
    zf.writestr("/tmp/pwned.txt", "boom")

with zipfile.ZipFile(d / "symlink.zip", "w") as zf:
    zi = zipfile.ZipInfo("oscar-4.0.1/evil-link")
    zi.create_system = 3
    zi.external_attr = (stat.S_IFLNK | 0o777) << 16
    zf.writestr(zi, "/etc/passwd")
PY

# 5a. oscar-update.sh -> oscar-ctl ExtractZipSafe rejects all three pre-extraction
for bad_zip in traversal.zip absolute.zip symlink.zip; do
    bad_sha=$(sha256sum "$h11_dir/$bad_zip" | awk '{print $1}')
    if OSCAR_UPDATE_ALLOW_NONROOT=1 \
       OSCAR_UPDATE_DRY_RUN_UPGRADE=1 \
       OSCAR_UPDATE_MIN_DISK_GIB=1 \
       OSCAR_UPDATE_CONTROL_DIR="$h11_dir/ctrl-$bad_zip" \
       OSCAR_UPDATE_LOCK_DIR="$h11_dir/lock-$bad_zip" \
       bash "$c4_deploy/oscar-update.sh" apply --from-zip "$h11_dir/$bad_zip" --sha256 "$bad_sha" --allow-unsigned >/dev/null 2>&1; then
        fail "oscar-update.sh accepted malicious archive: $bad_zip"
    fi
    [[ ! -e "$h11_dir/pwned.txt" && ! -e /tmp/pwned.txt ]] || fail "Zip-Slip escaped extraction!"
done
pass "oscar-update.sh (via oscar-ctl) rejects Zip-Slip traversal, absolute paths, and symlinks pre-extraction"

# 5b. Standalone CIDATA offline bundle extractor (oscar-unpack-bundle.py) rejects all three
python3 - "$repo_root/dist/release/ubuntu/autoinstall/oscar-unpack-bundle.py" "$h11_dir" <<'PY'
import pathlib, subprocess, sys, zipfile

extractor = pathlib.Path(sys.argv[1])
assert extractor.is_file(), f"Missing standalone extractor: {extractor}"
d = pathlib.Path(sys.argv[2])
for name in ("traversal.zip", "absolute.zip", "symlink.zip"):
    out = d / f"out-ud-{name}"
    out.mkdir()
    res = subprocess.run([sys.executable, str(extractor), str(d / name), str(out)], capture_output=True, text=True)
    assert res.returncode != 0, f"oscar-unpack-bundle.py accepted malicious archive: {name}"
    assert not any(out.iterdir()), f"oscar-unpack-bundle.py wrote files before rejecting {name}"

good_zip = d / "clean-bundle.zip"
with zipfile.ZipFile(good_zip, "w") as zf:
    zf.writestr("oscar-test/oscar.sh", "#!/bin/sh\necho ok\n")
out_good = d / "out-ud-clean"
res_good = subprocess.run([sys.executable, str(extractor), str(good_zip), str(out_good)], capture_output=True, text=True)
assert res_good.returncode == 0, f"oscar-unpack-bundle.py failed on clean archive: {res_good.stderr}"
assert (out_good / "oscar-test" / "oscar.sh").is_file()
assert ((out_good / "oscar-test" / "oscar.sh").stat().st_mode & 0o111) != 0, "Extracted .sh must be executable"
PY
pass "oscar-unpack-bundle.py offline bundle extractor rejects Zip-Slip traversal, absolute paths, and symlinks"

# 5c. Nginx default.conf hardening & syntax test
python3 - "$repo_root/dist/release/docker/gateway/default.conf" <<'PY'
import pathlib, re, sys

conf = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "server_tokens off;" in conf, "server_tokens off missing"
assert "client_max_body_size 16m;" in conf, "global client_max_body_size 16m missing"
assert "client_body_buffer_size 512k;" in conf, "global client_body_buffer_size 512k missing"
mqtt_match = re.search(r"location\s+\^~\s+/sensorhub/mqtt\s*\{([^}]*)\}", conf, re.S)
assert mqtt_match and "proxy_buffering off;" in mqtt_match.group(1), "proxy_buffering off missing in /sensorhub/mqtt"
assert "Strict-Transport-Security" in conf, "HSTS header missing"
assert "X-Content-Type-Options nosniff" in conf, "nosniff missing"
assert "Referrer-Policy no-referrer" in conf, "Referrer-Policy missing"
assert "map $uri $oscar_content_security_policy" in conf, "Viewer-scoped CSP map missing"
assert "add_header Content-Security-Policy $oscar_content_security_policy always;" in conf, "CSP add_header missing"
# Verify 2g body limit appears ONLY in the 5 upload location blocks, and /sensorhub/oscar/admin/ is capped at 256m for CSV/Site Diagram uploads
locs_with_2g = re.findall(r"location\s+\^~\s+([^\s{]+)\s*\{[^}]*client_max_body_size\s+2g;", conf, re.S)
expected = {
    "/sensorhub/buckets/videos/",
    "/sensorhub/buckets/",
    "/sensorhub/oscar/extensions/",
    "/sensorhub/oscar/system-update/",
    "/sensorhub/oscar/update/",
}
assert set(locs_with_2g) == expected, f"Unexpected 2g locations: {locs_with_2g}"
assert conf.count("client_max_body_size 2g;") == len(expected), "2g body limit leaked outside upload routes"
locs_with_256m = re.findall(r"location\s+\^~\s+([^\s{]+)\s*\{[^}]*client_max_body_size\s+256m;", conf, re.S)
assert set(locs_with_256m) == {"/sensorhub/oscar/admin/"}, f"Unexpected 256m locations: {locs_with_256m}"
assert "location = /sensorhub/admin {" in conf and "return 302 /admin/;" in conf, "Missing /sensorhub/admin 302 redirect to /admin/"
assert "location ^~ /sensorhub/admin/ {" in conf and "return 404;" in conf, "Missing /sensorhub/admin/* 404 fail-closed route"
PY

if command -v docker >/dev/null 2>&1 && docker image inspect nginx/nginx-unprivileged:1.30.8-alpine >/dev/null 2>&1; then
    nginx_tmp="$h11_dir/nginx-test"
    mkdir -p "$nginx_tmp"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$nginx_tmp/tls_private_key.pem" -out "$nginx_tmp/tls_certificate.pem" \
        -days 1 -subj "/CN=localhost" >/dev/null 2>&1
    chmod 0644 "$nginx_tmp/tls_private_key.pem" "$nginx_tmp/tls_certificate.pem"
    sed 's/\${OSCAR_HTTPS_PORT}/443/g; s/server oscar:8282;/server 127.0.0.1:8282;/g' \
        "$repo_root/dist/release/docker/gateway/default.conf" >"$nginx_tmp/default.conf"
    docker run --rm --network none \
        -v "$nginx_tmp/default.conf:/etc/nginx/conf.d/default.conf:ro" \
        -v "$nginx_tmp/tls_certificate.pem:/run/secrets/tls_certificate.pem:ro" \
        -v "$nginx_tmp/tls_private_key.pem:/run/secrets/tls_private_key.pem:ro" \
        nginx/nginx-unprivileged:1.30.8-alpine nginx -t >/dev/null 2>&1 || fail "nginx -t failed on hardened default.conf"
    pass "Nginx default.conf passes live nginx -t and scopes 2g body limit + Viewer CSP + HSTS"
else
    pass "Nginx default.conf static assertions passed (nginx image not cached for live nginx -t)"
fi

# ------------------------------------------------------------------------------
# 6. H-12 & M-5: CI workflow supply-chain & staging certification hardening
# ------------------------------------------------------------------------------
echo "--- [H-12 & M-5] GitHub Actions workflows hardening ---"
python3 - "$repo_root/.github/workflows/staging-50-lane-certification.yml" "$repo_root/.github/workflows/release.yml" <<'PY'
import pathlib, sys, yaml

staging = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
release = yaml.safe_load(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))

assert release.get("permissions") == {"contents": "read"}, f"M-5: release.yml top-level permissions wrong: {release.get('permissions')}"

staging_txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
assert "^[0-9a-fA-F]{7,40}$" in staging_txt, "H-12: raw commit SHA rejection missing"
assert "^oscar-[0-9A-Za-z._-]{1,96}\\.zip$" in staging_txt, "H-12: BRANCH_ZIP_NAME regex validation missing"
assert "^[0-9a-f]{64}$" in staging_txt, "H-12: BRANCH_ZIP_SHA256 regex validation missing"
assert "^branch-[0-9A-Za-z._-]{1,80}$" in staging_txt, "H-12: BRANCH_BUILD_LABEL regex validation missing"
PY
pass "staging-50-lane-certification.yml and release.yml YAML + H-12/M-5 guards verified"

# ------------------------------------------------------------------------------
# 7. M-4, M-7, M-8: USB credential hardening, PBKDF2-SHA256, config.json 0600
# ------------------------------------------------------------------------------
echo "--- [M-4, M-7, M-8] USB hardening, PBKDF2-SHA256, and config.json 0600 ---"
m4_dir="$work_dir/m4"
mkdir -p "$m4_dir"
m4_oscar_ctl="${OSCAR_CTL_BIN:-}"
if [[ -z $m4_oscar_ctl ]]; then
    m4_go=$(command -v go || true)
    [[ -z $m4_go && -x "$HOME/.local/go/bin/go" ]] && m4_go="$HOME/.local/go/bin/go"
    [[ -z $m4_go && -x /usr/local/go/bin/go ]] && m4_go="/usr/local/go/bin/go"
    [[ -n $m4_go ]] || fail "M-4: go toolchain not found and OSCAR_CTL_BIN not set"
    m4_oscar_ctl="$m4_dir/oscar-ctl"
    (cd "$repo_root/oscar-ctl" && CGO_ENABLED=0 "$m4_go" build -trimpath -o "$m4_oscar_ctl" ./cmd/oscar-ctl)
fi
# 7a. SSH key with quotes/backslashes produces valid YAML
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest "quoted\\comment" user@host\n' >"$m4_dir/quoted.pub"
"$m4_oscar_ctl" image \
    --hostname m4-host --username siteadmin --ssh-key-file "$m4_dir/quoted.pub" \
    --render-user-data-only "$m4_dir/user-data.yaml" >/dev/null
python3 - "$m4_dir/user-data.yaml" <<'PY'
import pathlib, sys, yaml
doc = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
keys = doc["autoinstall"]["ssh"]["authorized-keys"]
assert len(keys) == 1 and '"quoted\\comment"' in keys[0], f"SSH key YAML escaping broke: {keys}"
pw = doc["autoinstall"]["identity"]["password"]
assert "$6$oscar3110field$" not in pw and pw.startswith("$6$"), f"Template default password leaked: {pw}"
PY
pass "SSH key YAML escaping and random per-USB password verified"

# 7b. One-Sheet PDF writer MUST NOT follow symlinks
m4_pdf_sentinel="$m4_dir/pdf-sentinel.txt"
printf 'UNTOUCHED-PDF-TARGET\n' >"$m4_pdf_sentinel"
ln -s "$m4_pdf_sentinel" "$m4_dir/handover.pdf"
"$m4_oscar_ctl" image \
    --hostname m4-host --username siteadmin \
    --render-one-sheet-pdf-only "$m4_dir/handover.pdf" >/dev/null
[[ $(cat "$m4_pdf_sentinel") == 'UNTOUCHED-PDF-TARGET' ]] || fail "M-4: PDF writer followed symlink into sentinel!"
[[ -f "$m4_dir/handover.pdf" && ! -L "$m4_dir/handover.pdf" ]] || fail "M-4: symlinked PDF path was not replaced safely"
pass "Technician One-Sheet PDF writer refuses to follow symlinks"

# 7c. M-7 entrypoint.sh & oscar-setup.sh config.json.bak* 0600 enforcement
grep -Fq 'config.json.bak*' "$repo_root/dist/release/docker/oscar/entrypoint.sh" || fail "M-7: entrypoint.sh missing config.json.bak* 0600 enforcement"
grep -Fq 'harden_runtime_config_permissions' "$repo_root/dist/release/oscar-setup.sh" || fail "M-7: oscar-setup.sh missing harden_runtime_config_permissions"
grep -Fq 'chmod 600 "$script_dir/secrets/backup-key.txt"' "$repo_root/dist/release/oscar-setup.sh" || fail "M-7: backup-key.txt not tightened to 0600"
pass "M-7: entrypoint.sh and oscar-setup.sh enforce 0600 on config.json, config.json.bak*, and backup-key.txt"

# 7d. M-8: security-utils PBKDF2WithHmacSHA256 (310,000) & legacy SHA-1 compatibility
if command -v javac >/dev/null 2>&1; then
    jetty_jar=$(find "${HOME}/.gradle/caches" -name "jetty-util-9.4.*.jar" 2>/dev/null | sort -V | tail -n 1 || true)
    if [[ -z $jetty_jar ]]; then
        jetty_jar=$(find "${HOME}/.gradle/caches" -name "jetty-util-[0-9]*.jar" 2>/dev/null | sort -V | tail -n 1 || true)
    fi
    if [[ -n $jetty_jar ]]; then
        cls_dir="$work_dir/sec-utils-cls"
        mkdir -p "$cls_dir/META-INF/services"
        javac -cp "$jetty_jar" -d "$cls_dir" \
            "$repo_root"/security-utils/src/main/java/com/botts/impl/security/PBKDF2*.java
        cp "$repo_root/security-utils/src/main/resources/META-INF/services/org.eclipse.jetty.util.security.CredentialProvider" \
            "$cls_dir/META-INF/services/"
        gen_hash=$(printf 'OscarHardenedAdmin!2026\n' | java -cp "$cls_dir:$jetty_jar" com.botts.impl.security.PBKDF2CredentialProvider)
        [[ $gen_hash == PBKDF2WithHmacSHA256:310000:* ]] || fail "PBKDF2CredentialProvider emitted unexpected format: $gen_hash"
        legacy_hash=$(python3 -c 'import hashlib,base64,os; s=os.urandom(16); dk=hashlib.pbkdf2_hmac("sha1", b"LegacyPass!2025", s, 65536, dklen=16); print("PBKDF2WithHmacSHA1:16:" + base64.b64encode(s).decode() + ":" + base64.b64encode(dk).decode())')
        cat >"$cls_dir/VerifyPbkdf2.java" <<'JAVA'
import org.eclipse.jetty.util.security.Credential;
public class VerifyPbkdf2 {
    public static void main(String[] args) {
        if (!Credential.getCredential(args[0]).check("OscarHardenedAdmin!2026")) throw new AssertionError("sha256 check failed");
        if (Credential.getCredential(args[0]).check("wrong")) throw new AssertionError("sha256 wrong accepted");
        if (!Credential.getCredential(args[1]).check("LegacyPass!2025")) throw new AssertionError("sha1 legacy failed");
        String bad = "PBKDF2WithHmacSHA256:999999999:AAAA:BBBB";
        if (Credential.getCredential(bad).check(bad)) throw new AssertionError("malformed hash fell back to plaintext");
    }
}
JAVA
        javac -cp "$cls_dir:$jetty_jar" -d "$cls_dir" "$cls_dir/VerifyPbkdf2.java"
        java -cp "$cls_dir:$jetty_jar" VerifyPbkdf2 "$gen_hash" "$legacy_hash"
        pass "M-8: security-utils PBKDF2WithHmacSHA256 (310,000), legacy SHA-1, and fail-closed checks verified"
    fi
fi

# ------------------------------------------------------------------------------
# 8. BuildKit local-context stale-mtime defense (Gradle 9 1980-02-01 ZIP timestamps)
# ------------------------------------------------------------------------------
echo "--- [BuildKit] Release ZIP timestamps & pre-build mtime refresh ---"
bk_dir="$work_dir/buildkit-mtime"
mkdir -p "$bk_dir/osh-node-oscar/web" "$bk_dir/docker/oscar" "$bk_dir/postgis"
printf '<html>old</html>\n' >"$bk_dir/osh-node-oscar/web/index.html"
printf 'FROM scratch\n' >"$bk_dir/docker/oscar/Dockerfile"
printf 'SELECT 1;\n' >"$bk_dir/postgis/init.sql"
printf 'outside\n' >"$bk_dir/outside.txt"
ln -s "$bk_dir/outside.txt" "$bk_dir/osh-node-oscar/web/link.txt"
touch -d '1980-02-01 00:00:00 UTC' \
    "$bk_dir/osh-node-oscar/web/index.html" \
    "$bk_dir/docker/oscar/Dockerfile" \
    "$bk_dir/postgis/init.sql" \
    "$bk_dir/outside.txt"
bash -c '
    set -euo pipefail
    script_dir=$2
    eval "$(sed -n "/^refresh_build_context_mtimes()/,/^}/p" "$1")"
    refresh_build_context_mtimes
' _ "$repo_root/dist/release/oscar-setup.sh" "$bk_dir"
python3 - "$bk_dir" "$repo_root" <<'PY'
import os, pathlib, sys

bk = pathlib.Path(sys.argv[1])
repo = pathlib.Path(sys.argv[2])
for rel in ("osh-node-oscar/web/index.html", "docker/oscar/Dockerfile", "postgis/init.sql"):
    st = os.stat(bk / rel)
    assert st.st_mtime > 1_700_000_000, f"Expected refreshed mtime on {rel}, got {st.st_mtime}"
outside_st = os.stat(bk / "outside.txt")
assert outside_st.st_mtime < 400_000_000, f"refresh_build_context_mtimes followed symlink! mtime={outside_st.st_mtime}"

gradle_txt = (repo / "build.gradle").read_text(encoding="utf-8")
assert "preserveFileTimestamps = true" in gradle_txt, "build.gradle missing preserveFileTimestamps = true"
ps1_txt = (repo / "dist/release/oscar-setup.ps1").read_text(encoding="utf-8")
assert "function Update-BuildContextTimestamps" in ps1_txt and "Update-BuildContextTimestamps" in ps1_txt.split("function Build-ConnectedDeploymentImages", 1)[1], "oscar-setup.ps1 missing Update-BuildContextTimestamps"
extract_go = (repo / "oscar-ctl/pkg/bundle/extract.go").read_text(encoding="utf-8")
assert "func ExtractZipSafe(" in extract_go and "os.Chtimes" not in extract_go, \
    "oscar-ctl/pkg/bundle/extract.go must create extracted files with current wall-clock mtimes (never restoring 1980 ZIP timestamps)"
PY
pass "BuildKit stale-mtime defenses verified across build.gradle, oscar-setup.sh/.ps1, and oscar-ctl ExtractZipSafe"

# ------------------------------------------------------------------------------
# 9. CA-issued TLS certificate protection in refresh-tls & initialize_tls
# ------------------------------------------------------------------------------
echo "--- [TLS] CA-issued certificate guard in refresh-tls & initialize_tls ---"
tls_root="$work_dir/tls-guard"
tls_deploy="$tls_root/deploy"
tls_ca="$tls_root/ca"
tls_bin="$tls_root/bin"
tls_docker_log="$tls_root/docker-runs.log"
mkdir -p "$tls_deploy/secrets" "$tls_deploy/tls" "$tls_deploy/ups" "$tls_ca" "$tls_bin"

cp "$repo_root/dist/release/oscar-common.sh" "$tls_deploy/oscar-common.sh"
cp "$repo_root/dist/release/oscar-setup.sh" "$tls_deploy/oscar-setup.sh"
# Allow non-root execution inside unit test fixture only (leaving production logic intact).
sed -i 's/require_admin() {/require_admin() { return 0;/' "$tls_deploy/oscar-setup.sh"
chmod 0755 "$tls_deploy/oscar-setup.sh"

cat >"$tls_deploy/.env.example" <<'EOF'
OSCAR_VERSION=4.0.3
EOF
cat >"$tls_deploy/.env" <<EOF
OSCAR_VERSION=4.0.3
OSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555
OSCAR_HOSTNAME=oscar-site.local
OSCAR_HTTPS_PORT=443
OSCAR_TIMEZONE=UTC
OSCAR_ARCHIVE_DIR=$tls_root/storage/archive
OSCAR_BACKUP_MODE=disabled
OSCAR_BACKUP_DIR=$tls_root/storage/backups
OSCAR_SECRETS_DIR=./secrets
OSCAR_TLS_DIR=./tls
OSCAR_BACKUP_KEY_FILE=./secrets/backup-key.txt
EOF
printf 'dummy-admin-pw-123456\n' >"$tls_deploy/secrets/oscar-admin-password.txt"
printf 'dummy-db-pw-123456\n' >"$tls_deploy/secrets/oscar-db-password.txt"
printf 'dummy-pg-pw-123456\n' >"$tls_deploy/secrets/postgres-bootstrap-password.txt"

# Docker shim executing real host openssl/sh against bind-mounted /tls and /out
cat >"$tls_bin/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
case "\${1:-}" in
    info) exit 0 ;;
    compose)
        shift
        for arg in "\$@"; do
            [[ \$arg == version ]] && exit 0
            [[ \$arg == ps ]] && exit 1
        done
        exit 0
        ;;
    run)
        printf 'docker-run\n' >>"$tls_docker_log"
        shift
        vol_tls='' vol_out='' entry=''
        while ((\$#)); do
            case "\$1" in
                --rm|--interactive|-i|--read-only) shift ;;
                --network|--cap-drop|--security-opt|--tmpfs|--workdir|--user) shift 2 ;;
                --entrypoint) entry=\$2; shift 2 ;;
                --volume)
                    v=\$2; shift 2
                    case "\$v" in
                        *:/tls:ro|*:/tls) vol_tls=\${v%%:/tls*} ;;
                        *:/out:ro|*:/out) vol_out=\${v%%:/out*} ;;
                    esac
                    ;;
                *)
                    # First non-option token is the image name
                    shift
                    break
                    ;;
            esac
        done
        shim_tmp=\$(mktemp -d "${work_dir}/shim-tmp.XXXXXX")
        trap 'rm -rf -- "\$shim_tmp"' EXIT
        if [[ \$entry == sh ]]; then
            # Find -c script argument and rewrite /tls -> vol_tls, /tmp -> shim_tmp
            args=()
            expect_script=false
            for a in "\$@"; do
                if \$expect_script; then
                    a=\${a//\/tmp/\$shim_tmp}
                    a=\${a//\/tls/\$vol_tls}
                    a=\${a//\/out/\$vol_out}
                    args+=("\$a")
                    expect_script=false
                elif [[ \$a == -c ]]; then
                    args+=("\$a")
                    expect_script=true
                else
                    args+=("\$a")
                fi
            done
            sh "\${args[@]}"
        elif [[ \$entry == openssl ]]; then
            args=()
            for a in "\$@"; do
                a=\${a//\/tls/\$vol_tls}
                a=\${a//\/out/\$vol_out}
                args+=("\$a")
            done
            openssl "\${args[@]}"
        else
            exit 0
        fi
        ;;
esac
EOF
chmod 0755 "$tls_bin/docker"

# Generate test X.509 fixtures: CA, valid CA leaf, empty-Subject SAN-only CA leaf, expired CA leaf, valid & expired self-signed, mismatched key
python3 - "$tls_ca" <<'PY'
import pathlib, subprocess, sys
ca = pathlib.Path(sys.argv[1])
(ca / "index.txt").write_text("")
(ca / "serial").write_text("01\n")
(ca / "ca.cnf").write_text(f"""
[ca]
default_ca = myca
[myca]
dir = {ca}
database = {ca}/index.txt
serial = {ca}/serial
new_certs_dir = {ca}
certificate = {ca}/ca.crt
private_key = {ca}/ca.key
default_md = sha256
policy = pol
copy_extensions = copy
unique_subject = no
[pol]
commonName = optional
organizationName = optional
""")
def run(*cmd):
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# Root CA
run("openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","3650","-subj","/CN=Test Site CA/O=ORNL","-keyout",str(ca/"ca.key"),"-out",str(ca/"ca.crt"))

# Valid CA-issued leaf covering oscar-site.local + 127.0.0.1
run("openssl","req","-new","-newkey","rsa:2048","-nodes","-subj","/CN=oscar-site.local","-addext","subjectAltName=DNS:oscar-site.local,IP:127.0.0.1","-keyout",str(ca/"valid-ca.key"),"-out",str(ca/"valid-ca.csr"))
run("openssl","ca","-batch","-config",str(ca/"ca.cnf"),"-days","365","-in",str(ca/"valid-ca.csr"),"-out",str(ca/"valid-ca.crt"))

# Valid CA-issued replacement leaf covering new-import.local + 127.0.0.1
run("openssl","req","-new","-newkey","rsa:2048","-nodes","-subj","/CN=new-import.local","-addext","subjectAltName=DNS:new-import.local,IP:127.0.0.1","-keyout",str(ca/"import-ca.key"),"-out",str(ca/"import-ca.csr"))
run("openssl","ca","-batch","-config",str(ca/"ca.cnf"),"-days","365","-in",str(ca/"import-ca.csr"),"-out",str(ca/"import-ca.crt"))

# RFC 5280 empty-Subject SAN-only CA-issued leaf
run("openssl","req","-new","-newkey","rsa:2048","-nodes","-subj","/","-addext","subjectAltName=DNS:oscar-site.local,IP:127.0.0.1","-keyout",str(ca/"empty-subj-ca.key"),"-out",str(ca/"empty-subj-ca.csr"))
run("openssl","ca","-batch","-config",str(ca/"ca.cnf"),"-days","365","-in",str(ca/"empty-subj-ca.csr"),"-out",str(ca/"empty-subj-ca.crt"))

# Expired CA-issued leaf
run("openssl","req","-new","-newkey","rsa:2048","-nodes","-subj","/CN=oscar-site.local","-addext","subjectAltName=DNS:oscar-site.local,IP:127.0.0.1","-keyout",str(ca/"expired-ca.key"),"-out",str(ca/"expired-ca.csr"))
run("openssl","ca","-batch","-config",str(ca/"ca.cnf"),"-startdate","20200101000000Z","-enddate","20210101000000Z","-in",str(ca/"expired-ca.csr"),"-out",str(ca/"expired-ca.crt"))

# Unrelated private key (for key-mismatch check)
run("openssl","genrsa","-out",str(ca/"wrong.key"),"2048")

# Valid self-signed cert
run("openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","365","-subj","/CN=oscar-site.local","-addext","subjectAltName=DNS:oscar-site.local,IP:127.0.0.1","-keyout",str(ca/"self.key"),"-out",str(ca/"self.crt"))

# Expired self-signed cert (signed by its own key with same subject == issuer)
(ca / "self-ca.cnf").write_text(f"""
[ca]
default_ca = selfca
[selfca]
dir = {ca}
database = {ca}/index.txt
serial = {ca}/serial
new_certs_dir = {ca}
certificate = {ca}/self.crt
private_key = {ca}/self.key
default_md = sha256
policy = pol
copy_extensions = copy
unique_subject = no
[pol]
commonName = optional
""")
run("openssl","req","-new","-key",str(ca/"self.key"),"-subj","/CN=oscar-site.local","-addext","subjectAltName=DNS:oscar-site.local,IP:127.0.0.1","-out",str(ca/"expired-self.csr"))
run("openssl","ca","-batch","-config",str(ca/"self-ca.cnf"),"-startdate","20200101000000Z","-enddate","20210101000000Z","-in",str(ca/"expired-self.csr"),"-out",str(ca/"expired-self.crt"))
PY

run_setup_tls() {
    PATH="$tls_bin:$PATH" OSCAR_LIFECYCLE_ALLOW_NONROOT=1 bash "$tls_deploy/oscar-setup.sh" "$@"
}

cert_spki_sha256() {
    openssl x509 -in "$1" -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | openssl base64
}

# 9a. --certificate without --tls-mode import fails fast without touching .env or tls/
cp -f "$tls_ca/valid-ca.crt" "$tls_deploy/tls/server.crt"
cp -f "$tls_ca/valid-ca.key" "$tls_deploy/tls/server.key"
if run_setup_tls refresh-tls --certificate "$tls_ca/import-ca.crt" --private-key "$tls_ca/import-ca.key" --no-auto-network-sans --skip-hosts-entry >/dev/null 2>&1; then
    fail "TLS: --certificate without --tls-mode import was not rejected"
fi
pass "TLS: --certificate/--private-key without --tls-mode import rejected fail-fast"

# 9a-rotate. --rotate-key with --tls-mode import fails fast without touching .env or tls/
before_crt_sha=$(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}')
before_key_sha=$(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}')
before_env_sha=$(sha256sum "$tls_deploy/.env" | awk '{print $1}')
if run_setup_tls refresh-tls --tls-mode import --rotate-key --certificate "$tls_ca/import-ca.crt" --private-key "$tls_ca/import-ca.key" --no-auto-network-sans --skip-hosts-entry >/dev/null 2>&1; then
    fail "TLS: --rotate-key with --tls-mode import was not rejected"
fi
[[ $(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}') == "$before_crt_sha" ]] || fail "TLS: --rotate-key --tls-mode import mutated server.crt"
[[ $(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}') == "$before_key_sha" ]] || fail "TLS: --rotate-key --tls-mode import mutated server.key"
[[ $(sha256sum "$tls_deploy/.env" | awk '{print $1}') == "$before_env_sha" ]] || fail "TLS: --rotate-key --tls-mode import mutated .env"
pass "TLS: --rotate-key with --tls-mode import rejected fail-fast without mutating .env or tls/"

# 9b. Valid CA-issued cert preserved untouched with ZERO docker runs (native Go crypto/x509), warns on uncovered SAN, .env NOT mutated!
: >"$tls_docker_log"
before_crt_sha=$(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}')
before_env_sha=$(sha256sum "$tls_deploy/.env" | awk '{print $1}')
ca_out=$(run_setup_tls refresh-tls --hostname other-host.local --no-auto-network-sans --skip-hosts-entry 2>&1)
after_crt_sha=$(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}')
after_env_sha=$(sha256sum "$tls_deploy/.env" | awk '{print $1}')
[[ $before_crt_sha == "$after_crt_sha" ]] || fail "TLS: valid CA cert was overwritten!"
[[ $before_env_sha == "$after_env_sha" ]] || fail "TLS: .env OSCAR_HOSTNAME was mutated before early CA exit!"
[[ $ca_out == *"preserving it untouched"* && $ca_out == *"other-host.local"* ]] || fail "TLS: missing preservation/SAN warning: $ca_out"
docker_calls=$(wc -l <"$tls_docker_log" | tr -d '[:space:]')
[[ $docker_calls == 0 ]] || fail "TLS: expected 0 docker runs for native Go CA inspection, got $docker_calls"
pass "TLS: valid CA-issued cert preserved with 0 docker runs (native Go x509), warns on uncovered SAN, never mutates .env"

# 9c. Empty-Subject RFC 5280 SAN-only CA cert detected as ca-issued & preserved
cp -f "$tls_ca/empty-subj-ca.crt" "$tls_deploy/tls/server.crt"
cp -f "$tls_ca/empty-subj-ca.key" "$tls_deploy/tls/server.key"
before_crt_sha=$(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}')
before_env_sha=$(sha256sum "$tls_deploy/.env" | awk '{print $1}')
empty_out=$(run_setup_tls refresh-tls --hostname another.local --no-auto-network-sans --skip-hosts-entry 2>&1)
[[ $(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}') == "$before_crt_sha" ]] || fail "TLS: empty-Subject CA cert was overwritten!"
[[ $(sha256sum "$tls_deploy/.env" | awk '{print $1}') == "$before_env_sha" ]] || fail "TLS: .env mutated on empty-Subject CA early exit!"
[[ $empty_out == *"CA-issued"* ]] || fail "TLS: empty-Subject CA cert not recognized as CA-issued: $empty_out"
pass "TLS: RFC 5280 empty-Subject SAN-only CA-issued cert detected and preserved"

# 9d. Expired CA-issued cert fails closed (nonzero) without mutating .env or tls/
cp -f "$tls_ca/expired-ca.crt" "$tls_deploy/tls/server.crt"
cp -f "$tls_ca/expired-ca.key" "$tls_deploy/tls/server.key"
before_crt_sha=$(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}')
before_env_sha=$(sha256sum "$tls_deploy/.env" | awk '{print $1}')
if exp_out=$(run_setup_tls refresh-tls --hostname another.local --no-auto-network-sans --skip-hosts-entry 2>&1); then
    fail "TLS: expired CA-issued cert should have failed closed, got: $exp_out"
fi
[[ $(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}') == "$before_crt_sha" ]] || fail "TLS: expired CA cert overwritten!"
[[ $(sha256sum "$tls_deploy/.env" | awk '{print $1}') == "$before_env_sha" ]] || fail "TLS: .env mutated on expired CA failure!"
pass "TLS: expired CA-issued cert fails closed without mutating .env or tls/"

# 9e. Valid CA-issued cert with mismatched private key fails closed (nonzero) without mutating .env
cp -f "$tls_ca/valid-ca.crt" "$tls_deploy/tls/server.crt"
cp -f "$tls_ca/wrong.key" "$tls_deploy/tls/server.key"
before_env_sha=$(sha256sum "$tls_deploy/.env" | awk '{print $1}')
if mm_out=$(run_setup_tls refresh-tls --hostname another.local --no-auto-network-sans --skip-hosts-entry 2>&1); then
    fail "TLS: mismatched CA key should have failed closed, got: $mm_out"
fi
[[ $(sha256sum "$tls_deploy/.env" | awk '{print $1}') == "$before_env_sha" ]] || fail "TLS: .env mutated on mismatched CA key failure!"
pass "TLS: CA-issued cert with mismatched key fails closed without mutating .env"

# 9f. Explicit --tls-mode import replaces CA cert and updates .env
run_setup_tls refresh-tls --hostname new-import.local --tls-mode import --certificate "$tls_ca/import-ca.crt" --private-key "$tls_ca/import-ca.key" --no-auto-network-sans --skip-hosts-entry >/dev/null
cmp -s "$tls_ca/import-ca.crt" "$tls_deploy/tls/server.crt" || fail "TLS: explicit --tls-mode import did not install new cert"
grep -Fxq 'OSCAR_HOSTNAME=new-import.local' "$tls_deploy/.env" || fail "TLS: explicit --tls-mode import did not update OSCAR_HOSTNAME"
pass "TLS: explicit --tls-mode import replaces CA cert and updates .env"

# 9g. Explicit --tls-mode self-signed replaces CA cert with RFC 5280 2-tier Local Root CA + CA:FALSE leaf cert
run_setup_tls refresh-tls --hostname reverted-self.local --tls-mode self-signed --no-auto-network-sans --skip-hosts-entry >/dev/null
[[ -f "$tls_deploy/tls/local-ca.crt" && -f "$tls_deploy/tls/local-ca.key" ]] || fail "TLS: explicit --tls-mode self-signed did not generate local-ca.crt/key"
[[ $(stat -c '%a' "$tls_deploy/tls/local-ca.key") == "600" ]] || fail "TLS: local-ca.key must be mode 0600"
subj=$(openssl x509 -in "$tls_deploy/tls/server.crt" -noout -subject -nameopt RFC2253 | sed 's/^subject=[[:space:]]*//')
[[ $subj == "CN=reverted-self.local" ]] || fail "TLS: unexpected server.crt subject ($subj)"
openssl verify -CAfile "$tls_deploy/tls/local-ca.crt" "$tls_deploy/tls/server.crt" >/dev/null || fail "TLS: server.crt failed verification against local-ca.crt"
openssl x509 -in "$tls_deploy/tls/server.crt" -noout -ext basicConstraints | grep -Fq 'CA:FALSE' || fail "TLS: server.crt leaf must have CA:FALSE"
openssl x509 -in "$tls_deploy/tls/local-ca.crt" -noout -ext basicConstraints | grep -Fq 'CA:TRUE' || fail "TLS: local-ca.crt must have CA:TRUE"
grep -Fxq 'OSCAR_HOSTNAME=reverted-self.local' "$tls_deploy/.env" || fail "TLS: explicit --tls-mode self-signed did not update OSCAR_HOSTNAME"
pass "TLS: explicit --tls-mode self-signed generates 2-tier Local Root CA (0600 key) + CA:FALSE leaf and updates .env"

# 9h. 2-tier self-signed cert refreshes cleanly without --tls-mode flag and preserves Local Root CA, server.key, leaf SPKI SHA-256, and server.crt inode
before_self_sha=$(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}')
before_self_ino=$(stat -c '%i' "$tls_deploy/tls/server.crt")
before_key_sha=$(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}')
before_spki_sha=$(cert_spki_sha256 "$tls_deploy/tls/server.crt")
before_ca_sha=$(sha256sum "$tls_deploy/tls/local-ca.crt" | awk '{print $1}')
run_setup_tls refresh-tls --hostname refreshed-self.local --no-auto-network-sans --skip-hosts-entry >/dev/null
[[ $(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}') != "$before_self_sha" ]] || fail "TLS: self-signed cert was not refreshed"
[[ $(stat -c '%i' "$tls_deploy/tls/server.crt") == "$before_self_ino" ]] || fail "TLS: planned refresh-tls replaced server.crt inode instead of updating in-place"
[[ $(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}') == "$before_key_sha" ]] || fail "TLS: planned refresh-tls rotated server.key unexpectedly"
[[ $(cert_spki_sha256 "$tls_deploy/tls/server.crt") == "$before_spki_sha" ]] || fail "TLS: planned refresh-tls changed leaf SPKI SHA-256"
[[ $(sha256sum "$tls_deploy/tls/local-ca.crt" | awk '{print $1}') == "$before_ca_sha" ]] || fail "TLS: refresh-tls rotated valid local-ca.crt unnecessarily"
openssl verify -CAfile "$tls_deploy/tls/local-ca.crt" "$tls_deploy/tls/server.crt" >/dev/null || fail "TLS: refreshed server.crt failed verification against reused local-ca.crt"
grep -Fxq 'OSCAR_HOSTNAME=refreshed-self.local' "$tls_deploy/.env" || fail "TLS: self-signed refresh did not update OSCAR_HOSTNAME"
pass "TLS: planned refresh-tls renews self-signed cert in-place while preserving Local Root CA, server.key, and leaf SPKI SHA-256"

# 9h-rotate. --rotate-key rotates server.key and leaf SPKI SHA-256 while still reusing valid Local Root CA
before_rot_crt_sha=$(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}')
before_rot_ino=$(stat -c '%i' "$tls_deploy/tls/server.crt")
before_rot_key_sha=$(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}')
before_rot_spki_sha=$(cert_spki_sha256 "$tls_deploy/tls/server.crt")
before_rot_ca_sha=$(sha256sum "$tls_deploy/tls/local-ca.crt" | awk '{print $1}')
run_setup_tls refresh-tls --hostname rotated-self.local --rotate-key --no-auto-network-sans --skip-hosts-entry >/dev/null
[[ $(sha256sum "$tls_deploy/tls/server.crt" | awk '{print $1}') != "$before_rot_crt_sha" ]] || fail "TLS: --rotate-key did not refresh server.crt"
[[ $(stat -c '%i' "$tls_deploy/tls/server.crt") == "$before_rot_ino" ]] || fail "TLS: --rotate-key replaced server.crt inode instead of updating in-place"
[[ $(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}') != "$before_rot_key_sha" ]] || fail "TLS: --rotate-key did not rotate server.key"
[[ $(cert_spki_sha256 "$tls_deploy/tls/server.crt") != "$before_rot_spki_sha" ]] || fail "TLS: --rotate-key did not rotate leaf SPKI SHA-256"
[[ $(sha256sum "$tls_deploy/tls/local-ca.crt" | awk '{print $1}') == "$before_rot_ca_sha" ]] || fail "TLS: --rotate-key rotated valid local-ca.crt unnecessarily"
openssl verify -CAfile "$tls_deploy/tls/local-ca.crt" "$tls_deploy/tls/server.crt" >/dev/null || fail "TLS: --rotate-key server.crt failed verification against reused local-ca.crt"
grep -Fxq 'OSCAR_HOSTNAME=rotated-self.local' "$tls_deploy/.env" || fail "TLS: --rotate-key did not update OSCAR_HOSTNAME"
pass "TLS: refresh-tls --rotate-key rotates server.key and leaf SPKI SHA-256 while reusing Local Root CA"

# 9i. initialize_tls (init re-run) refuses to silently delete expired CA-issued cert, but regenerates expired self-signed cert
cp -f "$tls_ca/expired-ca.crt" "$tls_deploy/tls/server.crt"
cp -f "$tls_ca/expired-ca.key" "$tls_deploy/tls/server.key"
if PATH="$tls_bin:$PATH" bash -euo pipefail -c '
    script_dir=$1
    tls_mode=self-signed
    tls_mode_explicit=false
    resolved_tls_sans=(oscar-site.local)
    fail() { printf "ERROR: %s\n" "$*" >&2; exit 1; }
    eval "$(sed -n "/^is_ip_address()/,/^}/p" "$2")"
    eval "$(sed -n "/^tls_san_extension()/,/^}/p" "$2")"
    eval "$(sed -n "/^oscar_image()/,/^}/p" "$2")"
    eval "$(sed -n "/^inspect_existing_tls_certificate()/,/^}/p" "$2")"
    eval "$(sed -n "/^initialize_tls()/,/^}/p" "$2")"
    initialize_tls oscar-site.local
' _ "$tls_deploy" "$tls_deploy/oscar-setup.sh" >/dev/null 2>&1; then
    fail "TLS: initialize_tls silently replaced expired CA-issued cert without explicit --tls-mode self-signed!"
fi
cmp -s "$tls_ca/expired-ca.crt" "$tls_deploy/tls/server.crt" || fail "TLS: initialize_tls deleted expired CA-issued cert!"

cp -f "$tls_ca/expired-self.crt" "$tls_deploy/tls/server.crt"
cp -f "$tls_ca/self.key" "$tls_deploy/tls/server.key"
before_exp_key_sha=$(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}')
before_exp_spki_sha=$(cert_spki_sha256 "$tls_deploy/tls/server.crt")
PATH="$tls_bin:$PATH" bash -euo pipefail -c '
    script_dir=$1
    tls_mode=self-signed
    tls_mode_explicit=false
    resolved_tls_sans=(oscar-site.local)
    fail() { printf "ERROR: %s\n" "$*" >&2; exit 1; }
    eval "$(sed -n "/^is_ip_address()/,/^}/p" "$2")"
    eval "$(sed -n "/^tls_san_extension()/,/^}/p" "$2")"
    eval "$(sed -n "/^oscar_image()/,/^}/p" "$2")"
    eval "$(sed -n "/^inspect_existing_tls_certificate()/,/^}/p" "$2")"
    eval "$(sed -n "/^initialize_tls()/,/^}/p" "$2")"
    initialize_tls oscar-site.local
' _ "$tls_deploy" "$tls_deploy/oscar-setup.sh" >/dev/null
openssl x509 -in "$tls_deploy/tls/server.crt" -noout -checkend 0 >/dev/null 2>&1 || fail "TLS: initialize_tls did not regenerate expired self-signed cert"
[[ $(sha256sum "$tls_deploy/tls/server.key" | awk '{print $1}') == "$before_exp_key_sha" ]] || fail "TLS: initialize_tls unexpectedly rotated server.key on expired self-signed renewal"
[[ $(cert_spki_sha256 "$tls_deploy/tls/server.crt") == "$before_exp_spki_sha" ]] || fail "TLS: initialize_tls changed leaf SPKI SHA-256 on expired self-signed renewal"
pass "TLS: initialize_tls protects expired CA-issued certs while renewing expired self-signed certs with SPKI continuity"

# ------------------------------------------------------------------------------
# 10. Year-10 O(N) batched archive_verify & audit_archive_filesystem
# ------------------------------------------------------------------------------
echo "--- [Storage] Fast O(N) batched archive_verify & audit_archive_filesystem ---"
arch_root="$work_dir/archive-scale"
arch_dir="$arch_root/archive dir"
mkdir -p "$arch_dir"
printf 'storage-root-marker\n' >"$arch_dir/.oscar-storage-root"

arch_catalog_verify="$arch_root/verify-catalog.txt"
arch_catalog_paths="$arch_root/audit-paths.txt"

# Build 2,000 synthetic generation triplets (6,000 real files, 8,000 catalog rows)
python3 - "$arch_dir" "$arch_catalog_verify" "$arch_catalog_paths" <<'PY'
import hashlib, pathlib, sys

arch_dir = pathlib.Path(sys.argv[1])
verify_out = pathlib.Path(sys.argv[2])
paths_out = pathlib.Path(sys.argv[3])

days = [f"2026-10-{(d % 28) + 1:02d}" for d in range(20)]
profiles = ["RAW_EVENTS", "RAW_TELEMETRY"]
for day in days:
    for prof in profiles:
        (arch_dir / "datasets" / "observations" / f"date={day}" / f"profile={prof}").mkdir(parents=True, exist_ok=True)

us = "\x1f"
verify_lines = []
path_lines = []

for idx in range(2000):
    gen_id = f"{idx:08x}-1111-4111-8111-{idx:012x}"
    day = days[idx % len(days)]
    prof = profiles[idx % len(profiles)]
    base = f"datasets/observations/date={day}/profile={prof}/generation-{gen_id}"
    specs = [
        ("OBSERVATIONS_PARQUET", f"{base}.parquet", f"pq-{idx}\n".encode()),
        ("GENERATION_MANIFEST", f"{base}.manifest.json", f"{{\"id\":\"{gen_id}\"}}\n".encode()),
        ("DATASTREAM_SCHEMAS", f"{base}.schemas.json.gz", f"sc-{idx}\n".encode()),
    ]
    shas = {}
    for kind, rel, payload in specs:
        (arch_dir / rel).write_bytes(payload)
        shas[kind] = hashlib.sha256(payload).hexdigest()
        path_lines.append(rel)
    pq_rel = specs[0][1]
    pq_sha = shas["OBSERVATIONS_PARQUET"]
    mf_rel = specs[1][1]
    for kind, rel, _ in specs:
        verify_lines.append(us.join([
            "REQUIRED", gen_id, kind, "1", "ACTIVE", rel, shas[kind], pq_rel, pq_sha, mf_rel
        ]))
    verify_lines.append(us.join([
        "RELATIONAL", gen_id, "ID_BLOCK_AND_SCHEMAS", "1", "MATCH", "1", "", pq_rel, pq_sha, mf_rel
    ]))

verify_out.write_text("\n".join(verify_lines) + "\n", encoding="utf-8")
paths_out.write_text("\n".join(path_lines) + "\n", encoding="utf-8")
PY

run_archive_verify_fixture() {
    local mode=${1:-reject-partials}
    local verify_file=${2:-$arch_catalog_verify}
    local paths_file=${3:-$arch_catalog_paths}
    bash -euo pipefail -c '
        storage_script=$1; test_archive=$2; mode=$3; verify_file=$4; paths_file=$5
        set -- help; source "$storage_script" >/dev/null
        archive_dir=$test_archive
        require_configured() { :; }
        psql_admin() {
            local query=${!#}
            case $query in
                *"oscar_archive_stream_set"*) printf "0\n" ;;
                *"CROSS JOIN required"*) cat "$verify_file" ;;
                *"SELECT relative_path FROM oscar_archive_object"*) cat "$paths_file" ;;
                *) return 0 ;;
            esac
        }
        archive_verify "$mode"
    ' _ "$repo_root/dist/release/oscar-storage.sh" "$arch_dir" "$mode" "$verify_file" "$paths_file"
}

run_archive_audit_fixture() {
    local reject_partials=${1:-false}
    local paths_file=${2:-$arch_catalog_paths}
    bash -euo pipefail -c '
        storage_script=$1; test_archive=$2; reject_partials=$3; paths_file=$4
        set -- help; source "$storage_script" >/dev/null
        archive_dir=$test_archive
        psql_admin() { cat "$paths_file"; }
        audit_archive_filesystem "$reject_partials"
    ' _ "$repo_root/dist/release/oscar-storage.sh" "$arch_dir" "$reject_partials" "$paths_file"
}

# 10a. Scale benchmark: 2,000 generations (6,000 files + spaces in archive_dir) completes in seconds
scale_start_ns=$(date +%s%N)
run_archive_verify_fixture reject-partials >/dev/null
scale_end_ns=$(date +%s%N)
scale_ms=$(( (scale_end_ns - scale_start_ns) / 1000000 ))
(( scale_ms < 15000 )) || fail "Storage: 2,000-generation (6,000-file) archive_verify took ${scale_ms}ms (>= 15000ms)"
pass "Storage: 2,000-generation (6,000-file) batched archive_verify + audit passed in ${scale_ms}ms (with space in archive_dir)"

sample_pq="$arch_dir/datasets/observations/date=2026-10-01/profile=RAW_EVENTS/generation-00000000-1111-4111-8111-000000000000.parquet"
sample_mf="$arch_dir/datasets/observations/date=2026-10-01/profile=RAW_EVENTS/generation-00000000-1111-4111-8111-000000000000.manifest.json"
sample_pq_bak="$arch_root/sample.parquet.bak"
sample_mf_bak="$arch_root/sample.manifest.bak"
cp -f "$sample_pq" "$sample_pq_bak"
cp -f "$sample_mf" "$sample_mf_bak"

# 10b. Corrupted SHA-256 byte must fail closed
printf 'corrupted-bytes\n' >"$sample_pq"
if bad_sha_out=$(run_archive_verify_fixture reject-partials 2>&1); then
    fail "Storage: archive_verify accepted corrupted SHA-256 bytes"
fi
[[ $bad_sha_out == *"Checksum mismatch:"* ]] || fail "Storage: missing Checksum mismatch diagnostic: $bad_sha_out"
cp -f "$sample_pq_bak" "$sample_pq"
pass "Storage: batched archive_verify rejects corrupted SHA-256 bytes"

# 10c. Missing file must fail closed
rm -f -- "$sample_mf"
if miss_out=$(run_archive_verify_fixture reject-partials 2>&1); then
    fail "Storage: archive_verify accepted a missing archive file"
fi
[[ $miss_out == *"Archive object is missing:"* ]] || fail "Storage: missing file diagnostic mismatch: $miss_out"
cp -f "$sample_mf_bak" "$sample_mf"
pass "Storage: batched archive_verify rejects missing archive files"

# 10d. Leaf symlink and directory symlink must fail closed
outside_secret="$arch_root/outside-secret.txt"
cp -f "$sample_pq_bak" "$outside_secret"
rm -f -- "$sample_pq"
ln -s "$outside_secret" "$sample_pq"
if sym_out=$(run_archive_verify_fixture reject-partials 2>&1); then
    fail "Storage: archive_verify accepted a symlinked archive object"
fi
[[ $sym_out == *"not a regular, non-symlink file"* ]] || fail "Storage: symlink rejection diagnostic mismatch: $sym_out"
rm -f -- "$sample_pq"
cp -f "$sample_pq_bak" "$sample_pq"

ln -s "$arch_root" "$arch_dir/datasets/observations/escape-link"
if dir_sym_out=$(run_archive_audit_fixture false 2>&1); then
    fail "Storage: audit_archive_filesystem accepted a symlink inside archive"
fi
rm -f -- "$arch_dir/datasets/observations/escape-link"
pass "Storage: archive_verify & audit_archive_filesystem reject symlinks"

# 10e. .partial-* file rejected when quiesced or stale, tolerated only when recent & live
partial_file="$arch_dir/datasets/observations/date=2026-10-01/profile=RAW_EVENTS/generation-aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa.parquet.partial-99"
printf 'in-flight\n' >"$partial_file"
run_archive_audit_fixture false >/dev/null 2>&1 || fail "Storage: audit_archive_filesystem rejected a recent live .partial-* file"
if run_archive_verify_fixture reject-partials >/dev/null 2>&1; then
    fail "Storage: quiesced archive_verify accepted a .partial-* file"
fi
touch -t 202001010000 "$partial_file"
if stale_out=$(run_archive_audit_fixture false 2>&1); then
    fail "Storage: audit_archive_filesystem accepted a stale .partial-* file"
fi
[[ $stale_out == *"Stale archive partial"* ]] || fail "Storage: stale partial diagnostic mismatch: $stale_out"
rm -f -- "$partial_file"
pass "Storage: audit_archive_filesystem & archive_verify enforce .partial-* quiesced/stale rules"

# 10f. Orphan (unregistered) file must fail closed
orphan_file="$arch_dir/datasets/observations/date=2026-10-01/profile=RAW_EVENTS/generation-bbbbbbbb-1111-4111-8111-bbbbbbbbbbbb.parquet"
printf 'orphan\n' >"$orphan_file"
if orphan_out=$(run_archive_verify_fixture reject-partials 2>&1); then
    fail "Storage: archive_verify accepted an orphaned unregistered archive object"
fi
[[ $orphan_out == *"Unregistered archive object:"* ]] || fail "Storage: orphan diagnostic mismatch: $orphan_out"
rm -f -- "$orphan_file"
pass "Storage: archive_verify & audit_archive_filesystem reject orphaned files"

# 10g. Path-traversal catalog entry and embedded-newline filename must fail closed
trav_verify="$arch_root/traversal-verify.txt"
cp -f "$arch_catalog_verify" "$trav_verify"
printf 'ADDITIONAL\037ffffffff-1111-4111-8111-ffffffffffff\037EXTRA\0371\037ACTIVE\037datasets/observations/../../../etc/passwd\037%s\037\037\037\n' \
    "$(printf '%064d' 0 | tr 0 a)" >>"$trav_verify"
if trav_out=$(run_archive_verify_fixture reject-partials "$trav_verify" "$arch_catalog_paths" 2>&1); then
    fail "Storage: archive_verify accepted a path-traversal catalog path"
fi
[[ $trav_out == *"Catalog contains unsafe object path:"* ]] || fail "Storage: traversal diagnostic mismatch: $trav_out"

trav_paths="$arch_root/traversal-paths.txt"
cp -f "$arch_catalog_paths" "$trav_paths"
printf 'datasets/observations/../../../etc/passwd\n' >>"$trav_paths"
if run_archive_audit_fixture false "$trav_paths" >/dev/null 2>&1; then
    fail "Storage: audit_archive_filesystem accepted a path-traversal catalog path"
fi

newline_file="$arch_dir/datasets/observations/bad"$'\n'"name.parquet"
printf 'evil\n' >"$newline_file"
if nl_out=$(run_archive_audit_fixture false 2>&1); then
    fail "Storage: audit_archive_filesystem accepted a filename containing an embedded newline"
fi
rm -f -- "$newline_file"
pass "Storage: archive_verify & audit_archive_filesystem reject path traversal and embedded-newline filenames"

# 10h. Backup tar uses --hard-dereference across Linux & Windows while validator still rejects untrusted hardlinks
grep -Fq 'tar --hard-dereference --exclude="./archive"' "$repo_root/dist/release/oscar-storage.sh" || \
    fail "oscar-storage.sh missing --hard-dereference on oscar-state.tar.gz creation"
grep -Fq "tar --hard-dereference --exclude='./.oscar-storage-root'" "$repo_root/dist/release/oscar-storage.sh" || \
    fail "oscar-storage.sh missing --hard-dereference on archive.tar.gz creation"
grep -Fq "tar --hard-dereference --exclude='./archive'" "$repo_root/dist/release/oscar-storage.ps1" || \
    fail "oscar-storage.ps1 missing --hard-dereference on oscar-state.tar.gz creation"
grep -Fq "tar --hard-dereference --exclude='./.oscar-storage-root'" "$repo_root/dist/release/oscar-storage.ps1" || \
    fail "oscar-storage.ps1 missing --hard-dereference on archive.tar.gz creation"
hl_dir="$work_dir/hl-backup"
mkdir -p "$hl_dir/src"
printf 'payload\n' >"$hl_dir/src/a.txt"
ln "$hl_dir/src/a.txt" "$hl_dir/src/b.txt"
tar -C "$hl_dir/src" -czf "$hl_dir/with-hardlink.tar.gz" .
tar --hard-dereference -C "$hl_dir/src" -czf "$hl_dir/deref.tar.gz" .
if sh "$repo_root/dist/release/validate-storage-archive.sh" oscar-state "$hl_dir/with-hardlink.tar.gz" >/dev/null 2>&1; then
    fail "validate-storage-archive.sh must still reject untrusted tar archives containing hardlinks"
fi
sh "$repo_root/dist/release/validate-storage-archive.sh" oscar-state "$hl_dir/deref.tar.gz" >/dev/null 2>&1 || \
    fail "validate-storage-archive.sh rejected a --hard-dereference archive"
pass "Storage: backup tar --hard-dereference matches Linux/Windows parity while validator still rejects untrusted hardlinks"

# ------------------------------------------------------------------------------
# 11. Standalone Workstation Local Firefox Enterprise TLS Policy Sync
# ------------------------------------------------------------------------------
echo "--- [Desktop] Local Firefox TLS policy sync & symlink refusal ---"
ff_root="$work_dir/firefox-policy"
ff_deploy="$ff_root/deploy"
ff_policies="$ff_root/etc-firefox-policies"
ff_sentinel="$ff_root/host-sentinel.txt"
mkdir -p "$ff_deploy/tls" "$ff_policies"
printf 'UNTOUCHED-FIREFOX-SENTINEL\n' >"$ff_sentinel"
cp -f "$tls_ca/self.crt" "$ff_deploy/tls/server.crt"
cat >"$ff_deploy/.env" <<'EOF'
OSCAR_HOSTNAME=workstation.local
OSCAR_HTTPS_PORT=8443
EOF

run_firefox_policy_sync() {
    local pol_dir=$1 host_arg=${2:-} port_arg=${3:-}
    OSCAR_FIREFOX_POLICIES_DIR="$pol_dir" bash -euo pipefail -c '
        script_dir=$1; setup_sh=$2; h=$3; p=$4
        eval "$(sed -n "/^get_env_value()/,/^}/p" "$setup_sh")"
        eval "$(sed -n "/^tls_url_host()/,/^}/p" "$setup_sh")"
        eval "$(sed -n "/^sync_local_firefox_tls_policy()/,/^}/p" "$setup_sh")"
        sync_local_firefox_tls_policy "$h" "$p"
    ' _ "$ff_deploy" "$repo_root/dist/release/oscar-setup.sh" "$host_arg" "$port_arg"
}

# 11a. Initial sync installs oscar-local.crt (0644, byte parity) + valid policies.json (0644)
run_firefox_policy_sync "$ff_policies"
[[ -f "$ff_policies/certificates/oscar-local.crt" && ! -L "$ff_policies/certificates/oscar-local.crt" ]] || fail "Firefox sync did not install regular oscar-local.crt"
[[ -f "$ff_policies/policies.json" && ! -L "$ff_policies/policies.json" ]] || fail "Firefox sync did not write regular policies.json"
cmp -s "$ff_deploy/tls/server.crt" "$ff_policies/certificates/oscar-local.crt" || fail "Firefox oscar-local.crt does not match tls/server.crt byte-for-byte"
[[ $(stat -c '%a' "$ff_policies/certificates/oscar-local.crt") == "644" ]] || fail "Firefox oscar-local.crt must be mode 0644"
[[ $(stat -c '%a' "$ff_policies/policies.json") == "644" ]] || fail "Firefox policies.json must be mode 0644"

python3 - "$ff_policies" <<'PY'
import json, pathlib, sys
pol_dir = pathlib.Path(sys.argv[1])
doc = json.loads((pol_dir / "policies.json").read_text(encoding="utf-8"))
p = doc["policies"]
expected_cert = str(pol_dir / "certificates" / "oscar-local.crt")
assert p["Certificates"]["Install"] == [expected_cert], f"Unexpected Certificates.Install: {p.get('Certificates')}"
assert p["Certificates"].get("ImportEnterpriseRoots") is True, f"Expected ImportEnterpriseRoots=True: {p.get('Certificates')}"
assert p["OverrideFirstRunPage"] == "", f"Unexpected OverrideFirstRunPage: {p.get('OverrideFirstRunPage')}"
assert p["DontCheckDefaultBrowser"] is True, f"Unexpected DontCheckDefaultBrowser: {p.get('DontCheckDefaultBrowser')}"
assert p.get("DisableTelemetry") is True, f"Expected DisableTelemetry=True: {p}"
bms = p["ManagedBookmarks"]
assert {"name": "OSCAR Console", "url": "https://workstation.local:8443/"} in bms, f"Missing Console bookmark: {bms}"
assert {"name": "OSCAR Admin", "url": "https://workstation.local:8443/admin/"} in bms, f"Missing Admin bookmark: {bms}"
PY
pass "Firefox sync_local_firefox_tls_policy wrote valid policies.json and byte-identical oscar-local.crt (0644)"

# 11b. Idempotent re-sync (port 443 omits :443 suffix and avoids duplicate Certificates.Install entries)
run_firefox_policy_sync "$ff_policies" "portal.local" "443"
python3 - "$ff_policies" <<'PY'
import json, pathlib, sys
pol_dir = pathlib.Path(sys.argv[1])
doc = json.loads((pol_dir / "policies.json").read_text(encoding="utf-8"))
p = doc["policies"]
expected_cert = str(pol_dir / "certificates" / "oscar-local.crt")
assert p["Certificates"]["Install"] == [expected_cert], f"Duplicate Certificates.Install on re-sync: {p['Certificates']}"
bms = p["ManagedBookmarks"]
assert {"name": "OSCAR Console", "url": "https://portal.local/"} in bms, f"Port 443 Console URL wrong: {bms}"
assert {"name": "OSCAR Admin", "url": "https://portal.local/admin/"} in bms, f"Port 443 Admin URL wrong: {bms}"
PY
pass "Firefox sync_local_firefox_tls_policy is idempotent across hostname/port updates"

# 11c. Symlink refusal: destination oscar-local.crt symlink, policies.json symlink, and source server.crt symlink
rm -f "$ff_policies/certificates/oscar-local.crt"
ln -s "$ff_sentinel" "$ff_policies/certificates/oscar-local.crt"
if run_firefox_policy_sync "$ff_policies" "portal.local" "443" >/dev/null 2>&1; then
    fail "Firefox sync accepted symlinked destination oscar-local.crt!"
fi
[[ $(cat "$ff_sentinel") == 'UNTOUCHED-FIREFOX-SENTINEL' ]] || fail "Firefox sync modified sentinel via oscar-local.crt symlink!"
rm -f "$ff_policies/certificates/oscar-local.crt"

rm -f "$ff_policies/policies.json"
ln -s "$ff_sentinel" "$ff_policies/policies.json"
if run_firefox_policy_sync "$ff_policies" "portal.local" "443" >/dev/null 2>&1; then
    fail "Firefox sync accepted symlinked destination policies.json!"
fi
[[ $(cat "$ff_sentinel") == 'UNTOUCHED-FIREFOX-SENTINEL' ]] || fail "Firefox sync modified sentinel via policies.json symlink!"
rm -f "$ff_policies/policies.json"

rm -f "$ff_deploy/tls/server.crt"
ln -s "$ff_sentinel" "$ff_deploy/tls/server.crt"
if run_firefox_policy_sync "$ff_policies" "portal.local" "443" >/dev/null 2>&1; then
    fail "Firefox sync accepted symlinked source tls/server.crt!"
fi
[[ $(cat "$ff_sentinel") == 'UNTOUCHED-FIREFOX-SENTINEL' ]] || fail "Firefox sync modified sentinel via server.crt symlink!"

# 11c2. 2-tier Local Root CA preference (tls/local-ca.crt preferred over tls/server.crt; symlink refused)
rm -f "$ff_deploy/tls/server.crt"
cp -f "$tls_ca/self.crt" "$ff_deploy/tls/server.crt"
cp -f "$tls_ca/ca.crt" "$ff_deploy/tls/local-ca.crt"
run_firefox_policy_sync "$ff_policies" "portal.local" "443"
cmp -s "$ff_deploy/tls/local-ca.crt" "$ff_policies/certificates/oscar-local.crt" || fail "Firefox sync did not prefer tls/local-ca.crt over tls/server.crt"
rm -f "$ff_deploy/tls/local-ca.crt"
ln -s "$ff_sentinel" "$ff_deploy/tls/local-ca.crt"
if run_firefox_policy_sync "$ff_policies" "portal.local" "443" >/dev/null 2>&1; then
    fail "Firefox sync accepted symlinked source tls/local-ca.crt!"
fi
[[ $(cat "$ff_sentinel") == 'UNTOUCHED-FIREFOX-SENTINEL' ]] || fail "Firefox sync modified sentinel via local-ca.crt symlink!"
rm -f "$ff_deploy/tls/local-ca.crt"

# 11d. Verify oscar-setup.sh hooks sync_local_firefox_tls_policy in init/upgrade and Go lifecycle.RefreshTLS hooks SyncLocalFirefoxTLSPolicy
python3 - "$repo_root/dist/release/oscar-setup.sh" "$repo_root/oscar-ctl/pkg/lifecycle/lifecycle.go" <<'PY'
import pathlib, sys
txt = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
for block_name in ("    init)\n", "    upgrade)\n"):
    assert block_name in txt, f"Missing command block {block_name}"
    seg = txt.split(block_name, 1)[1].split("        ;;\n", 1)[0]
    assert "sync_local_firefox_tls_policy" in seg, f"sync_local_firefox_tls_policy missing from {block_name.strip()}"
go_lc = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
refresh_seg = go_lc.split("func (m *Manager) RefreshTLS(", 1)[1].split("\nfunc ", 1)[0]
assert "SyncLocalFirefoxTLSPolicy(" in refresh_seg, "SyncLocalFirefoxTLSPolicy missing from Go lifecycle.RefreshTLS"
PY
pass "Firefox TLS policy sync refuses symlinks and is wired into init, upgrade, and Go refresh-tls"

# ------------------------------------------------------------------------------
# 12. verify-bundle.sh parity with verify-bundle.ps1 (post-init host-health & host-ipc)
# ------------------------------------------------------------------------------
echo "--- [verify-bundle.sh] Runtime host-health & host-ipc parity ---"
vb_dir="$work_dir/verify-bundle-parity"
mkdir -p "$vb_dir/host-health" \
         "$vb_dir/tls" \
         "$vb_dir/pre-restore-20261216T000000Z-deadbeef/tls" \
         "$vb_dir/pre-restore-usb-20261216T000000Z-deadbeef/tls" \
         "$vb_dir/pre-restore-usb-20261216T000000Z-deadbeef/secrets" \
         "$vb_dir/host-ipc/host-admin-control" \
         "$vb_dir/host-ipc/sandbox-control" \
         "$vb_dir/host-ipc/update-control" \
         "$vb_dir/host-ipc/usb-backup-control"
cp -f "$repo_root/dist/release/verify-bundle.sh" "$vb_dir/verify-bundle.sh"
printf 'ok\n' >"$vb_dir/payload.txt"
(
    cd "$vb_dir"
    sha256sum --binary payload.txt verify-bundle.sh >SHA256SUMS
)
printf '{"ok":true}\n' >"$vb_dir/host-health/status.json"
printf 'CERT\n' >"$vb_dir/tls/server.crt"
printf 'KEY\n' >"$vb_dir/tls/server.key"
printf 'CA-CERT\n' >"$vb_dir/tls/local-ca.crt"
printf 'CA-KEY\n' >"$vb_dir/tls/local-ca.key"
printf 'CA-CERT\n' >"$vb_dir/pre-restore-20261216T000000Z-deadbeef/tls/local-ca.crt"
printf 'CA-KEY\n' >"$vb_dir/pre-restore-20261216T000000Z-deadbeef/tls/local-ca.key"
printf 'CA-CERT\n' >"$vb_dir/pre-restore-usb-20261216T000000Z-deadbeef/tls/local-ca.crt"
printf 'KEY\n' >"$vb_dir/pre-restore-usb-20261216T000000Z-deadbeef/secrets/backup-key.txt"
printf '{"state":"IDLE"}\n' >"$vb_dir/host-ipc/host-admin-control/status.json"
printf '{"state":"IDLE"}\n' >"$vb_dir/host-ipc/sandbox-control/status.json"
printf '{"state":"IDLE"}\n' >"$vb_dir/host-ipc/update-control/status.json"
printf '{"state":"IDLE"}\n' >"$vb_dir/host-ipc/usb-backup-control/status.json"
bash "$vb_dir/verify-bundle.sh" >/dev/null || fail "verify-bundle.sh rejected valid post-init host-health/host-ipc runtime files"
[[ -s "$vb_dir/.bundle-verified" ]] || fail "verify-bundle.sh did not write .bundle-verified receipt"
# Ensure SHA256SUMS is STILL forbidden from claiming host-health/ or host-ipc/ files
for bad_entry in "host-health/status.json" "host-ipc/update-control/status.json"; do
    cp -f "$vb_dir/SHA256SUMS" "$vb_dir/SHA256SUMS.orig"
    (cd "$vb_dir" && sha256sum --binary "$bad_entry" >>SHA256SUMS)
    if bash "$vb_dir/verify-bundle.sh" >/dev/null 2>&1; then
        fail "verify-bundle.sh accepted reserved runtime path in SHA256SUMS: $bad_entry"
    fi
    mv -f "$vb_dir/SHA256SUMS.orig" "$vb_dir/SHA256SUMS"
done
pass "verify-bundle.sh allows post-init host-health/ and host-ipc/ runtime files on disk while rejecting them in SHA256SUMS"

echo "PASS: All OSCAR 4.0 security hardening regression checks succeeded."
