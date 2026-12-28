#!/usr/bin/env bash
# OSCAR Academy — Opt-In Multi-Tenant Remote Onboarding Sandbox Manager (Ubuntu 24.04 / 26.04 LTS)
#
# Runs an isolated, hard-capped pool of per-trainee OSCAR sandbox sessions behind
# oscar-academy-proxy (UID 10004, FROM scratch, read_only, zero docker.sock) orchestrated
# by the root host daemon oscar-academy-agent.py over a restricted Unix socket.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
[[ ! -L $script_path ]] || { printf 'ERROR: Refusing to execute symlinked script: %s\n' "$script_path" >&2; exit 1; }
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

academy_project=${OSCAR_ACADEMY_PROJECT_NAME:-oscar-academy}
runtime_dir=${OSCAR_ACADEMY_RUNTIME_DIR:-/run/oscar-academy}
systemd_dir=${OSCAR_ACADEMY_SYSTEMD_DIR:-/etc/systemd/system}
skip_systemd=${OSCAR_ACADEMY_SKIP_SYSTEMD:-0}
proxy_gid=${ACADEMY_PROXY_GID:-10004}
meminfo_file=${ACADEMY_MEMINFO_FILE:-/proc/meminfo}
zfs_arcstats_file=${ACADEMY_ZFS_ARCSTATS_FILE:-/proc/spl/kstat/zfs/arcstats}

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

require_root() {
    if [[ ${OSCAR_ACADEMY_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command with sudo (root privileges required).'
}

env_value() {
    local name=$1 default=${2:-} file=${3:-"$script_dir/.env"}
    [[ -f $file && ! -L $file ]] || { printf '%s' "$default"; return 0; }
    local val
    val=$(awk -F= -v k="$name" '$1 == k { print substr($0, index($0, "=") + 1) }' "$file" | tail -n 1 | tr -d '\r')
    if [[ -n $val ]]; then printf '%s' "$val"; else printf '%s' "$default"; fi
}

oscar_version() {
    local v
    v=$(env_value OSCAR_VERSION '')
    [[ -n $v ]] || v=$(env_value OSCAR_VERSION 'local' "$script_dir/.env.example")
    printf '%s' "$v"
}

sync_academy_env_version() {
    local academy_dir=$1 target_ver=$2
    local cfg_file="$academy_dir/academy.env"
    [[ -f $cfg_file && ! -L $cfg_file ]] || return 0
    local current_ver
    current_ver=$(env_value OSCAR_VERSION '' "$cfg_file")
    if [[ $current_ver == "$target_ver" ]]; then
        return 0
    fi
    python3 - "$cfg_file" "$target_ver" <<'PY' | academy_safe_helper write-stdin "$academy_dir" academy.env 0750 0600
import sys

cfg_path, target_ver = sys.argv[1], sys.argv[2]
with open(cfg_path, "r", encoding="utf-8") as fh:
    lines = fh.read().splitlines()

replaced = False
out = []
for line in lines:
    if line.startswith("OSCAR_VERSION="):
        out.append(f"OSCAR_VERSION={target_ver}")
        replaced = True
    else:
        out.append(line)
if not replaced:
    out.insert(0, f"OSCAR_VERSION={target_ver}")
sys.stdout.write("\n".join(out) + "\n")
PY
    printf 'Updated OSCAR Academy trainee image tag in %s: %s -> %s\n' \
        "$cfg_file" "${current_ver:-unset}" "$target_ver"
}

resolve_academy_dir() {
    if [[ -n ${OSCAR_ACADEMY_DIR:-} ]]; then
        printf '%s' "$OSCAR_ACADEMY_DIR"
        return 0
    fi
    local archive_dir storage_root parent
    archive_dir=$(env_value OSCAR_ARCHIVE_DIR '')
    if [[ -n $archive_dir && $archive_dir == /* ]]; then
        storage_root=$(dirname "$archive_dir")
    else
        parent=$(CDPATH= cd -P -- "$script_dir/.." && pwd -P)
        storage_root="$parent/oscar-storage"
    fi
    printf '%s/academy' "$storage_root"
}

valid_dns_name() {
    local value=$1
    [[ $value =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]
}

valid_service_slug() {
    local value=$1
    [[ $value =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

valid_login_url() {
    local value=$1
    [[ $value =~ ^https?://[A-Za-z0-9._:-]+(/.*)?$ ]]
}

valid_user_hash() {
    local value=$1
    [[ $value =~ ^[0-9a-f]{12}$ ]]
}

valid_header_name() {
    local value=$1
    [[ $value =~ ^[A-Za-z0-9-]+$ ]]
}

resolve_valid_org_sop_file() {
    local candidate=${1:-}
    [[ -n $candidate ]] || return 1
    [[ -f "$script_dir/oscar-academy-agent.py" && ! -L "$script_dir/oscar-academy-agent.py" ]] || return 1
    python3 - "$script_dir/oscar-academy-agent.py" "$candidate" <<'PY'
import importlib.util, sys

agent_path, candidate = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("oscar_academy_agent_check", agent_path)
if spec is None or spec.loader is None:
    raise SystemExit(1)
mod = importlib.util.module_from_spec(spec)
sys.modules["oscar_academy_agent_check"] = mod
spec.loader.exec_module(mod)
resolved = mod.resolve_org_sop_mount(candidate, log_warnings=False)
if not resolved:
    raise SystemExit(1)
print(resolved)
PY
}

json_escape() {
    local s=${1:-}
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/ }
    s=${s//$'\r'/}
    s=${s//$'\t'/ }
    printf '%s' "$s"
}

meminfo_available_ram_mib() {
    if [[ -r $meminfo_file && ! -L $meminfo_file ]]; then
        local mib
        mib=$(awk '/^MemAvailable:/ && $2 ~ /^[0-9]+$/ { printf "%d", int($2 / 1024); found=1; exit } END { if (!found) printf "0" }' "$meminfo_file" 2>/dev/null || true)
        [[ $mib =~ ^[0-9]+$ ]] || mib=0
        printf '%s' "$mib"
    else
        printf '0'
    fi
}

zfs_arc_reclaimable_mib() {
    if [[ -r $meminfo_file && ! -L $meminfo_file && -r $zfs_arcstats_file && ! -L $zfs_arcstats_file ]]; then
        local mib
        mib=$(awk '
            $1 == "size"  && $3 ~ /^[0-9]+$/ { arc_size = $3 + 0; have_size = 1 }
            $1 == "c_min" && $3 ~ /^[0-9]+$/ { arc_c_min = $3 + 0; have_c_min = 1 }
            END {
                if (have_size && have_c_min && arc_size > arc_c_min) {
                    printf "%d", int((arc_size - arc_c_min) / 1048576)
                } else {
                    printf "0"
                }
            }
        ' "$zfs_arcstats_file" 2>/dev/null || true)
        [[ $mib =~ ^[0-9]+$ ]] || mib=0
        printf '%s' "$mib"
    else
        printf '0'
    fi
}

# Symlink- and TOCTOU-safe host directory/file helper using O_NOFOLLOW + atomic replace.
academy_safe_helper() {
    local op=$1
    shift
    python3 -c '
import os
import secrets
import stat
import sys

op = sys.argv[1]


def assert_leaf(name: str) -> None:
    if not name or "/" in name or "\\" in name or name in (".", "..") or "\x00" in name:
        raise ValueError(f"Unsafe filename: {name!r}")


def open_safe_dir(path_str: str, create: bool = False, mode: int = 0o700, gid: int = -1) -> int:
    norm = os.path.normpath(os.path.abspath(path_str))
    parts = [p for p in norm.split(os.sep) if p]
    cur_fd = os.open(os.sep, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for idx, part in enumerate(parts):
            assert_leaf(part)
            is_last = idx == len(parts) - 1
            try:
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
            except FileNotFoundError:
                if not create:
                    raise
                dmode = mode if is_last else 0o755
                try:
                    os.mkdir(part, dmode, dir_fd=cur_fd)
                except FileExistsError:
                    pass
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
            os.close(cur_fd)
            cur_fd = next_fd
        if create:
            os.fchmod(cur_fd, mode)
            if gid >= 0 and os.geteuid() == 0:
                os.fchown(cur_fd, 0, gid)
        return cur_fd
    except Exception:
        os.close(cur_fd)
        raise


def write_atomic(dir_path: str, filename: str, data: bytes, dir_mode: int, file_mode: int, uid: int = -1, gid: int = -1) -> None:
    assert_leaf(filename)
    dfd = open_safe_dir(dir_path, create=True, mode=dir_mode, gid=(gid if dir_mode & 0o070 else -1))
    tmp_name = f".academy-tmp-{secrets.token_hex(12)}"
    fd = -1
    try:
        fd = os.open(tmp_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
        view = memoryview(data)
        while view:
            n = os.write(fd, view)
            view = view[n:]
        os.fsync(fd)
        os.fchmod(fd, file_mode)
        if os.geteuid() == 0 and (uid >= 0 or gid >= 0):
            os.fchown(fd, uid, gid)
        os.close(fd)
        fd = -1
        os.replace(tmp_name, filename, src_dir_fd=dfd, dst_dir_fd=dfd)
    except Exception:
        if fd != -1:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_name, dir_fd=dfd)
        except OSError:
            pass
        raise
    finally:
        os.close(dfd)


if op == "ensure-dir":
    target = sys.argv[2]
    mode = int(sys.argv[3], 8)
    gid = int(sys.argv[4]) if len(sys.argv) > 4 else -1
    dfd = open_safe_dir(target, create=True, mode=mode, gid=gid)
    os.close(dfd)

elif op == "write-stdin":
    dir_path, filename = sys.argv[2], sys.argv[3]
    dir_mode = int(sys.argv[4], 8)
    file_mode = int(sys.argv[5], 8)
    uid = int(sys.argv[6]) if len(sys.argv) > 6 else -1
    gid = int(sys.argv[7]) if len(sys.argv) > 7 else -1
    payload = sys.stdin.buffer.read()
    write_atomic(dir_path, filename, payload, dir_mode, file_mode, uid=uid, gid=gid)

elif op == "copy-regular":
    src_path, dst_dir, dst_name = sys.argv[2], sys.argv[3], sys.argv[4]
    dir_mode = int(sys.argv[5], 8)
    file_mode = int(sys.argv[6], 8)
    uid = int(sys.argv[7]) if len(sys.argv) > 7 else -1
    gid = int(sys.argv[8]) if len(sys.argv) > 8 else -1
    sfd = os.open(src_path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        st = os.fstat(sfd)
        if not stat.S_ISREG(st.st_mode) or st.st_size <= 0 or st.st_size > 1048576:
            raise ValueError(f"Refusing non-regular, empty, or oversized source file: {src_path}")
        data = os.read(sfd, st.st_size + 1)
    finally:
        os.close(sfd)
    write_atomic(dst_dir, dst_name, data, dir_mode, file_mode, uid=uid, gid=gid)

else:
    raise ValueError(f"Unknown helper operation: {op}")
' "$op" "$@"
}

ensure_proxy_image() {
    local force_rebuild=${1:-false} ver image_tag had_existing=false
    ver=$(oscar_version)
    image_tag="oscar-academy-proxy:${ver}"
    if docker image inspect "$image_tag" >/dev/null 2>&1; then
        had_existing=true
    fi
    if [[ $force_rebuild == true || $had_existing == false ]]; then
        printf 'Building %s...\n' "$image_tag"
        if ! (
            cd "$script_dir"
            docker build \
                --build-arg "OSCAR_VERSION=${ver}" \
                --tag "$image_tag" \
                --file docker/academy-proxy/Dockerfile \
                .
        ); then
            if $had_existing; then
                printf 'WARNING: Could not rebuild %s; keeping existing local image.\n' "$image_tag" >&2
            else
                fail "Failed to build $image_tag and no preloaded local image is available."
            fi
        fi
    fi
}

ensure_tunnel_image() {
    local force_rebuild=${1:-false} ver image_tag had_existing=false
    ver=$(oscar_version)
    image_tag="oscar-tunnel:${ver}"
    if docker image inspect "$image_tag" >/dev/null 2>&1; then
        had_existing=true
    fi
    if [[ $force_rebuild == true || $had_existing == false ]]; then
        printf 'Building %s...\n' "$image_tag"
        if ! (
            cd "$script_dir"
            docker build \
                --build-arg "OSCAR_VERSION=${ver}" \
                --tag "$image_tag" \
                --file docker/tunnel/Dockerfile \
                .
        ); then
            if $had_existing; then
                printf 'WARNING: Could not rebuild %s; keeping existing local tunnel image.\n' "$image_tag" >&2
            else
                fail "Failed to build $image_tag and no preloaded local tunnel image is available."
            fi
        fi
    fi
}

is_agent_active() {
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password is-active --quiet oscar-academy-agent.service 2>/dev/null
        return $?
    fi
    [[ -S "$runtime_dir/control/agent.sock" ]]
}

is_proxy_running() {
    command -v docker >/dev/null 2>&1 || return 1
    local running
    running=$(docker ps --filter "label=com.docker.compose.project=${academy_project}" \
        --filter "label=com.docker.compose.service=academy-proxy" --format '{{.ID}}' 2>/dev/null || true)
    [[ -n $running ]]
}

is_tunnel_running() {
    command -v docker >/dev/null 2>&1 || return 1
    local running
    running=$(docker ps --filter "label=com.docker.compose.project=${academy_project}" \
        --filter "label=com.docker.compose.service=academy-tunnel" --format '{{.ID}}' 2>/dev/null || true)
    [[ -n $running ]]
}

container_health() {
    local name=$1
    command -v docker >/dev/null 2>&1 || { printf 'stopped'; return 0; }
    local health
    health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else if .State.Running}}running{{else}}stopped{{end}}' "$name" 2>/dev/null || true)
    [[ -n $health ]] && printf '%s' "$health" || printf 'stopped'
}

probe_host_capacity_json() {
    local per_ram=${1:-1536} res_ram=${2:-3072} max_s=${3:-4}
    [[ -f "$script_dir/oscar-academy-agent.py" && ! -L "$script_dir/oscar-academy-agent.py" ]] || {
        printf '{"configuredMaxSessions":%s,"effectiveMaxSessions":%s,"recommendedMaxSessions":%s,"limitingFactor":"max_sessions","capacityReason":"none","waitingCount":0,"logicalCpus":0,"diskAvailableMib":0}\n' "$max_s" "$max_s" "$max_s"
        return 0
    }
    python3 "$script_dir/oscar-academy-agent.py" \
        --probe-capacity --json \
        --runtime-dir "$runtime_dir" \
        --meminfo-file "$meminfo_file" \
        --zfs-arcstats-file "$zfs_arcstats_file" \
        --per-session-ram-mib "$per_ram" \
        --reserve-ram-mib "$res_ram" \
        --max-sessions "$max_s" 2>/dev/null || \
        printf '{"configuredMaxSessions":%s,"effectiveMaxSessions":%s,"recommendedMaxSessions":%s,"limitingFactor":"max_sessions","capacityReason":"none","waitingCount":0,"logicalCpus":0,"diskAvailableMib":0}\n' "$max_s" "$max_s" "$max_s"
}

academy_compose() {
    local academy_dir cfg_file tunnel_file ver tz mode port bind_host cookie_ttl rate_limit trust_https
    local proxy_user_hdr proxy_uid_hdr proxy_groups_hdr proxy_secret_hdr
    local c_tls_cert="" c_tls_key="" c_access="" c_cookie="" c_hub="" c_proxy_sec=""
    local compose_files=("--file" "$script_dir/compose.academy.yaml")
    local t_domain="" t_service="" t_login="" t_tags="" t_key="" t_state=""

    academy_dir=$(resolve_academy_dir)
    cfg_file="$academy_dir/academy.env"
    tunnel_file="$academy_dir/tunnel.env"
    ver=$(oscar_version)
    tz=$(env_value OSCAR_TIMEZONE 'UTC')

    mode=$(env_value ACADEMY_AUTH_MODE 'standalone' "$cfg_file")
    port=$(env_value ACADEMY_PORT '8445' "$cfg_file")
    bind_host=$(env_value ACADEMY_BIND_HOST '0.0.0.0' "$cfg_file")
    cookie_ttl=$(env_value ACADEMY_COOKIE_TTL_SECONDS '28800' "$cfg_file")
    rate_limit=$(env_value ACADEMY_LOGIN_RATE_LIMIT '5' "$cfg_file")
    trust_https=$(env_value ACADEMY_TRUST_HTTPS 'true' "$cfg_file")
    proxy_secret_hdr=$(env_value ACADEMY_PROXY_SECRET_HEADER 'X-Oscar-Academy-Secret' "$cfg_file")
    proxy_user_hdr=$(env_value ACADEMY_PROXY_USER_HEADER 'X-Forwarded-User' "$cfg_file")
    proxy_uid_hdr=$(env_value ACADEMY_PROXY_UID_HEADER '' "$cfg_file")
    proxy_groups_hdr=$(env_value ACADEMY_PROXY_GROUPS_HEADER 'X-Forwarded-Groups' "$cfg_file")

    if [[ -f "$runtime_dir/proxy-secrets/tls.crt" && -f "$runtime_dir/proxy-secrets/tls.key" ]]; then
        c_tls_cert="/run/oscar-academy/secrets/tls.crt"
        c_tls_key="/run/oscar-academy/secrets/tls.key"
    fi
    if [[ $mode == "standalone" ]]; then
        c_access="/run/oscar-academy/secrets/access-code.txt"
        c_cookie="/run/oscar-academy/secrets/cookie-key.bin"
    elif [[ $mode == "hub" ]]; then
        c_hub="/run/oscar-academy/secrets/hub-secret.txt"
    elif [[ $mode == "proxy-headers" ]]; then
        c_proxy_sec="/run/oscar-academy/secrets/hub-secret.txt"
    fi

    if [[ -f $tunnel_file && $(env_value ACADEMY_TUNNEL_ENABLED 'false' "$tunnel_file") == "true" ]]; then
        t_domain=$(env_value ACADEMY_TUNNEL_DOMAIN '' "$tunnel_file")
        t_service=$(env_value ACADEMY_TUNNEL_SERVICE '' "$tunnel_file")
        t_login=$(env_value ACADEMY_TUNNEL_LOGIN_URL "https://vpn.${t_domain}" "$tunnel_file")
        t_tags=$(env_value ACADEMY_TUNNEL_TAGS '' "$tunnel_file")
        t_key=$(env_value ACADEMY_TUNNEL_AUTH_KEY_FILE "$academy_dir/tunnel-auth-key.txt" "$tunnel_file")
        t_state=$(env_value ACADEMY_TUNNEL_STATE_DIR "$academy_dir/tunnel-state" "$tunnel_file")
        if [[ -n $t_domain && -n $t_service ]]; then
            compose_files+=("--file" "$script_dir/compose.academy-tunnel.yaml")
        fi
    fi

    (
        cd "$script_dir"
        env -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u COMPOSE_ENV_FILES -u COMPOSE_PROFILES \
            OSCAR_VERSION="$ver" \
            OSCAR_TIMEZONE="$tz" \
            ACADEMY_AUTH_MODE="$mode" \
            ACADEMY_PORT="$port" \
            ACADEMY_BIND_HOST="$bind_host" \
            ACADEMY_CONTROL_DIR="$runtime_dir/control" \
            ACADEMY_PROXY_SECRETS_DIR="$runtime_dir/proxy-secrets" \
            ACADEMY_CONTAINER_TLS_CERT_FILE="$c_tls_cert" \
            ACADEMY_CONTAINER_TLS_KEY_FILE="$c_tls_key" \
            ACADEMY_CONTAINER_ACCESS_CODE_FILE="$c_access" \
            ACADEMY_CONTAINER_COOKIE_KEY_FILE="$c_cookie" \
            ACADEMY_CONTAINER_HUB_SECRET_FILE="$c_hub" \
            ACADEMY_CONTAINER_PROXY_SECRET_FILE="$c_proxy_sec" \
            ACADEMY_PROXY_SECRET_HEADER="$proxy_secret_hdr" \
            ACADEMY_PROXY_USER_HEADER="$proxy_user_hdr" \
            ACADEMY_PROXY_UID_HEADER="$proxy_uid_hdr" \
            ACADEMY_PROXY_GROUPS_HEADER="$proxy_groups_hdr" \
            ACADEMY_TRUST_HTTPS="$trust_https" \
            ACADEMY_COOKIE_TTL_SECONDS="$cookie_ttl" \
            ACADEMY_LOGIN_RATE_LIMIT="$rate_limit" \
            ACADEMY_TUNNEL_DOMAIN="$t_domain" \
            ACADEMY_TUNNEL_SERVICE="$t_service" \
            ACADEMY_TUNNEL_LOGIN_URL="$t_login" \
            ACADEMY_TUNNEL_TAGS="$t_tags" \
            ACADEMY_TUNNEL_AUTH_KEY_FILE="$t_key" \
            ACADEMY_TUNNEL_STATE_DIR="$t_state" \
            docker compose --project-name "$academy_project" --project-directory "$script_dir" \
            "${compose_files[@]}" "$@"
    )
}

stage_proxy_runtime_secrets() {
    local academy_dir mode tls_cert tls_key access_code hub_secret cookie_key
    academy_dir=$(resolve_academy_dir)
    local cfg_file="$academy_dir/academy.env"
    [[ -f $cfg_file && ! -L $cfg_file ]] || fail "OSCAR Academy is not initialized yet. Run 'sudo bash oscar.sh academy init' first."

    mode=$(env_value ACADEMY_AUTH_MODE 'standalone' "$cfg_file")
    academy_safe_helper ensure-dir "$runtime_dir" 0755 -1
    academy_safe_helper ensure-dir "$runtime_dir/control" 0750 "$proxy_gid"
    academy_safe_helper ensure-dir "$runtime_dir/proxy-secrets" 0550 "$proxy_gid"
    chmod 0750 "$runtime_dir/proxy-secrets" 2>/dev/null || true

    if [[ $mode == "standalone" ]]; then
        access_code="$academy_dir/secrets/access-code.txt"
        cookie_key="$academy_dir/secrets/cookie-key.bin"
        tls_cert="$academy_dir/tls/server.crt"
        tls_key="$academy_dir/tls/server.key"
        [[ -f $access_code && ! -L $access_code ]] || fail "Missing standalone class access code: $access_code"
        [[ -f $cookie_key && ! -L $cookie_key ]] || fail "Missing cookie HMAC key: $cookie_key"
        academy_safe_helper copy-regular "$access_code" "$runtime_dir/proxy-secrets" access-code.txt 0750 0440 0 "$proxy_gid"
        academy_safe_helper copy-regular "$cookie_key" "$runtime_dir/proxy-secrets" cookie-key.bin 0750 0440 0 "$proxy_gid"
        if [[ -f $tls_cert && ! -L $tls_cert && -f $tls_key && ! -L $tls_key ]]; then
            academy_safe_helper copy-regular "$tls_cert" "$runtime_dir/proxy-secrets" tls.crt 0750 0440 0 "$proxy_gid"
            academy_safe_helper copy-regular "$tls_key" "$runtime_dir/proxy-secrets" tls.key 0750 0440 0 "$proxy_gid"
        fi
    else
        hub_secret="$academy_dir/secrets/hub-secret.txt"
        [[ -f $hub_secret && ! -L $hub_secret ]] || fail "Missing Academy shared secret: $hub_secret"
        academy_safe_helper copy-regular "$hub_secret" "$runtime_dir/proxy-secrets" hub-secret.txt 0750 0440 0 "$proxy_gid"
        tls_cert="$academy_dir/tls/server.crt"
        tls_key="$academy_dir/tls/server.key"
        if [[ -f $tls_cert && ! -L $tls_cert && -f $tls_key && ! -L $tls_key && $(env_value ACADEMY_ENABLE_TLS 'false' "$cfg_file") == "true" ]]; then
            academy_safe_helper copy-regular "$tls_cert" "$runtime_dir/proxy-secrets" tls.crt 0750 0440 0 "$proxy_gid"
            academy_safe_helper copy-regular "$tls_key" "$runtime_dir/proxy-secrets" tls.key 0750 0440 0 "$proxy_gid"
        fi
    fi
    chmod 0550 "$runtime_dir/proxy-secrets" 2>/dev/null || true
}

do_init() {
    local mode="standalone" port="8445" bind_host="" max_sessions="4" idle_ttl="30" max_ttl="240"
    local trainee_role="admin" initial_track="operator" hostname_val="" tls_cert_src="" tls_key_src=""
    local access_code_src="" hub_secret_src="" org_sop_src="" org_sop_file="" skip_build=false enable_tls=""
    local proxy_secret_hdr="X-Oscar-Academy-Secret" proxy_user_hdr="X-Forwarded-User"
    local proxy_uid_hdr="" proxy_groups_hdr="X-Forwarded-Groups"
    local per_session_ram="1536" reserve_ram="3072" login_rate_limit="5"
    local cache_dir="/var/lib/oscar-academy"

    while (($#)); do
        case "$1" in
            --mode) mode=${2:?Missing value for --mode}; shift 2 ;;
            --port) port=${2:?Missing value for --port}; shift 2 ;;
            --bind-host) bind_host=${2:?Missing value for --bind-host}; shift 2 ;;
            --max-sessions) max_sessions=${2:?Missing value for --max-sessions}; shift 2 ;;
            --idle-ttl-minutes) idle_ttl=${2:?Missing value for --idle-ttl-minutes}; shift 2 ;;
            --max-ttl-minutes) max_ttl=${2:?Missing value for --max-ttl-minutes}; shift 2 ;;
            --per-session-ram-mib) per_session_ram=${2:?Missing value for --per-session-ram-mib}; shift 2 ;;
            --reserve-ram-mib) reserve_ram=${2:?Missing value for --reserve-ram-mib}; shift 2 ;;
            --login-rate-limit) login_rate_limit=${2:?Missing value for --login-rate-limit}; shift 2 ;;
            --trainee-role) trainee_role=${2:?Missing value for --trainee-role}; shift 2 ;;
            --initial-track) initial_track=${2:?Missing value for --initial-track}; shift 2 ;;
            --hostname) hostname_val=${2:?Missing value for --hostname}; shift 2 ;;
            --tls-cert) tls_cert_src=${2:?Missing value for --tls-cert}; shift 2 ;;
            --tls-key) tls_key_src=${2:?Missing value for --tls-key}; shift 2 ;;
            --access-code-file) access_code_src=${2:?Missing value for --access-code-file}; shift 2 ;;
            --hub-secret-file|--proxy-secret-file) hub_secret_src=${2:?Missing value for --hub-secret-file}; shift 2 ;;
            --org-sop-file) org_sop_src=${2:?Missing value for --org-sop-file}; shift 2 ;;
            --proxy-secret-header) proxy_secret_hdr=${2:?Missing value for --proxy-secret-header}; shift 2 ;;
            --proxy-user-header) proxy_user_hdr=${2:?Missing value for --proxy-user-header}; shift 2 ;;
            --proxy-uid-header) proxy_uid_hdr=${2:?Missing value for --proxy-uid-header}; shift 2 ;;
            --proxy-groups-header) proxy_groups_hdr=${2:?Missing value for --proxy-groups-header}; shift 2 ;;
            --skip-build) skip_build=true; shift ;;
            *) fail "Unknown academy init option: $1" ;;
        esac
    done

    case "$mode" in
        standalone|hub|proxy-headers) ;;
        *) fail "--mode must be standalone, hub, or proxy-headers." ;;
    esac
    [[ $port =~ ^[0-9]+$ ]] && ((port >= 1024 && port <= 65535 && port != 8443 && port != 8444 && port != 443)) || \
        fail "--port must be between 1024 and 65535 (excluding 443, 8443, and 8444)."
    local prod_port
    prod_port=$(env_value OSCAR_HTTPS_PORT '443')
    [[ $port != "$prod_port" ]] || fail "Academy port ($port) must not match operational OSCAR_HTTPS_PORT ($prod_port)."

    [[ $per_session_ram =~ ^[0-9]+$ && $reserve_ram =~ ^[0-9]+$ ]] || \
        fail "--per-session-ram-mib and --reserve-ram-mib must be non-negative integers."
    [[ $login_rate_limit =~ ^[0-9]+$ ]] && ((login_rate_limit >= 1 && login_rate_limit <= 600)) || \
        fail "--login-rate-limit must be between 1 and 600 failed attempts/min."

    local cap_probe_json recommended_max
    cap_probe_json=$(probe_host_capacity_json "$per_session_ram" "$reserve_ram" 64)
    recommended_max=$(python3 -c 'import json,sys; print(max(1, min(64, int(json.loads(sys.argv[1]).get("recommendedMaxSessions", 4)))))' "$cap_probe_json" 2>/dev/null || echo 4)
    if [[ $max_sessions == "auto" ]]; then
        max_sessions=$recommended_max
    else
        [[ $max_sessions =~ ^[0-9]+$ ]] && ((max_sessions >= 1 && max_sessions <= 64)) || \
            fail "--max-sessions must be 'auto' or an integer between 1 and 64."
        if (( max_sessions > recommended_max )); then
            printf 'WARNING: Requested --max-sessions=%s exceeds current host capacity gauge recommendation (%s); runtime capacity gating will protect host headroom.\n' \
                "$max_sessions" "$recommended_max" >&2
        fi
    fi

    [[ $idle_ttl =~ ^[0-9]+$ ]] && ((idle_ttl >= 5 && idle_ttl <= 480)) || \
        fail "--idle-ttl-minutes must be between 5 and 480."
    [[ $max_ttl =~ ^[0-9]+$ ]] && ((max_ttl >= 15 && max_ttl <= 720)) || \
        fail "--max-ttl-minutes must be between 15 and 720."
    case "$trainee_role" in admin|operator|viewer|mirror-groups) ;; *) fail "--trainee-role must be admin, operator, viewer, or mirror-groups." ;; esac
    case "$initial_track" in operator|supervisor|administrator|specialty) ;; *) fail "--initial-track must be operator, supervisor, administrator, or specialty." ;; esac
    valid_header_name "$proxy_secret_hdr" || fail "Invalid --proxy-secret-header: $proxy_secret_hdr"
    valid_header_name "$proxy_user_hdr" || fail "Invalid --proxy-user-header: $proxy_user_hdr"
    valid_header_name "$proxy_groups_hdr" || fail "Invalid --proxy-groups-header: $proxy_groups_hdr"
    if [[ -n $proxy_uid_hdr ]]; then
        valid_header_name "$proxy_uid_hdr" || fail "Invalid --proxy-uid-header: $proxy_uid_hdr"
    fi
    if [[ -n $tls_cert_src || -n $tls_key_src ]]; then
        [[ -n $tls_cert_src && -n $tls_key_src ]] || fail "Provide both --tls-cert and --tls-key together."
        [[ -f $tls_cert_src && ! -L $tls_cert_src && -s $tls_cert_src ]] || fail "--tls-cert must be a non-empty regular file."
        [[ -f $tls_key_src && ! -L $tls_key_src && -s $tls_key_src ]] || fail "--tls-key must be a non-empty regular file."
    fi
    if [[ -n $org_sop_src ]]; then
        [[ -f $org_sop_src && ! -L $org_sop_src && -s $org_sop_src ]] || \
            fail "--org-sop-file must be a non-empty regular .json file (symlinks are not allowed)."
        org_sop_file=$(resolve_valid_org_sop_file "$org_sop_src") || \
            fail "--org-sop-file must be a valid UTF-8 JSON object (.json, <= 256 KiB)."
    fi

    if [[ -z $bind_host ]]; then
        if [[ $mode == "hub" ]]; then
            bind_host="127.0.0.1"
        else
            bind_host="0.0.0.0"
        fi
    fi
    if [[ -z $enable_tls ]]; then
        if [[ $mode == "standalone" || -n $tls_cert_src ]]; then
            enable_tls="true"
        else
            enable_tls="false"
        fi
    fi

    local academy_dir
    academy_dir=$(resolve_academy_dir)
    academy_safe_helper ensure-dir "$academy_dir" 0700 -1
    academy_safe_helper ensure-dir "$academy_dir/secrets" 0700 -1
    academy_safe_helper ensure-dir "$academy_dir/tls" 0700 -1

    # Generate or import mode-specific secrets without ever touching operational OSCAR secrets.
    local generated_code="" generated_secret_note=""
    if [[ $mode == "standalone" ]]; then
        if [[ -n $access_code_src ]]; then
            [[ -f $access_code_src && ! -L $access_code_src && -s $access_code_src ]] || \
                fail "--access-code-file must be a non-empty regular file."
            local code_val
            code_val=$(tr -d '\r\n' <"$access_code_src")
            (( ${#code_val} >= 12 )) || fail "Class access code must be at least 12 characters."
            printf '%s\n' "$code_val" | academy_safe_helper write-stdin "$academy_dir/secrets" access-code.txt 0700 0600
        elif [[ ! -f "$academy_dir/secrets/access-code.txt" ]]; then
            generated_code="OSCAR-$(openssl rand -hex 8)"
            printf '%s\n' "$generated_code" | academy_safe_helper write-stdin "$academy_dir/secrets" access-code.txt 0700 0600
        fi
        if [[ ! -f "$academy_dir/secrets/cookie-key.bin" ]]; then
            openssl rand 32 | academy_safe_helper write-stdin "$academy_dir/secrets" cookie-key.bin 0700 0600
        fi
    else
        if [[ -n $hub_secret_src ]]; then
            [[ -f $hub_secret_src && ! -L $hub_secret_src && -s $hub_secret_src ]] || \
                fail "--hub-secret-file must be a non-empty regular file."
            local sec_val
            sec_val=$(tr -d '\r\n ' <"$hub_secret_src")
            (( ${#sec_val} >= 16 )) || fail "Shared Hub/proxy secret must be at least 16 characters."
            printf '%s\n' "$sec_val" | academy_safe_helper write-stdin "$academy_dir/secrets" hub-secret.txt 0700 0600
        elif [[ ! -f "$academy_dir/secrets/hub-secret.txt" ]]; then
            openssl rand -hex 24 | academy_safe_helper write-stdin "$academy_dir/secrets" hub-secret.txt 0700 0600
            generated_secret_note="$academy_dir/secrets/hub-secret.txt"
        fi
    fi

    # Dedicated Academy TLS keypair for standalone mode (NEVER copies operational tls/server.key).
    if [[ -n $tls_cert_src && -n $tls_key_src ]]; then
        academy_safe_helper copy-regular "$tls_cert_src" "$academy_dir/tls" server.crt 0700 0600
        academy_safe_helper copy-regular "$tls_key_src" "$academy_dir/tls" server.key 0700 0600
    elif [[ $enable_tls == "true" && ! -f "$academy_dir/tls/server.crt" ]]; then
        local host_cn cert_cn san_list tmp_tls tls_err
        host_cn=${hostname_val:-$(env_value OSCAR_HOSTNAME "$(hostname -f 2>/dev/null || hostname || echo localhost)")}
        host_cn=$(printf '%s' "$host_cn" | tr -cd 'A-Za-z0-9._:-')
        [[ -n $host_cn ]] || host_cn="localhost"
        # X.509 CN is capped at 64 octets (RFC 5280); keep full FQDN in SAN and clamp CN safely.
        cert_cn=$host_cn
        if (( ${#cert_cn} > 64 )); then
            cert_cn=${host_cn%%.*}
            cert_cn=${cert_cn:0:64}
            [[ -n $cert_cn ]] || cert_cn="oscar-academy"
        fi
        if [[ $host_cn =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || $host_cn == *:* ]]; then
            san_list="IP:${host_cn},DNS:localhost,IP:127.0.0.1"
        else
            san_list="DNS:${host_cn},DNS:localhost,IP:127.0.0.1"
        fi
        tmp_tls=$(mktemp -d "${TMPDIR:-/tmp}/oscar-academy-tls.XXXXXX")
        chmod 0700 "$tmp_tls"
        if ! tls_err=$(openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
            -subj "/CN=${cert_cn}" \
            -addext "subjectAltName=${san_list}" \
            -keyout "$tmp_tls/server.key" \
            -out "$tmp_tls/server.crt" 2>&1); then
            rm -rf -- "$tmp_tls"
            fail "Failed to generate Academy TLS certificate for ${host_cn}: ${tls_err}"
        fi
        academy_safe_helper copy-regular "$tmp_tls/server.crt" "$academy_dir/tls" server.crt 0700 0600
        academy_safe_helper copy-regular "$tmp_tls/server.key" "$academy_dir/tls" server.key 0700 0600
        rm -rf -- "$tmp_tls"
    fi

    local ver tz
    ver=$(oscar_version)
    tz=$(env_value OSCAR_TIMEZONE 'UTC')

    academy_safe_helper write-stdin "$academy_dir" academy.env 0700 0600 <<EOF
OSCAR_VERSION=$ver
OSCAR_TIMEZONE=$tz
ACADEMY_AUTH_MODE=$mode
ACADEMY_PORT=$port
ACADEMY_BIND_HOST=$bind_host
ACADEMY_ENABLE_TLS=$enable_tls
ACADEMY_TRUST_HTTPS=true
ACADEMY_MAX_SESSIONS=$max_sessions
ACADEMY_IDLE_TTL_MINUTES=$idle_ttl
ACADEMY_MAX_TTL_MINUTES=$max_ttl
ACADEMY_PER_SESSION_RAM_MIB=$per_session_ram
ACADEMY_RESERVE_RAM_MIB=$reserve_ram
ACADEMY_LOGIN_RATE_LIMIT=$login_rate_limit
ACADEMY_CACHE_DIR=$cache_dir
OSCAR_ACADEMY_TRAINEE_ROLE=$trainee_role
OSCAR_ACADEMY_INITIAL_TRACK=$initial_track
ACADEMY_PROXY_SECRET_HEADER=$proxy_secret_hdr
ACADEMY_PROXY_USER_HEADER=$proxy_user_hdr
ACADEMY_PROXY_UID_HEADER=$proxy_uid_hdr
ACADEMY_PROXY_GROUPS_HEADER=$proxy_groups_hdr
ACADEMY_AGENT_SOCKET=$runtime_dir/control/agent.sock
ACADEMY_RUNTIME_DIR=$runtime_dir
# Optional host path to an Organization SOP & Training Flow JSON pack (<= 256 KiB,
# readable by container UID 10001 e.g. chmod 0644). Mounted read-only into every
# trainee container at /var/lib/oscar/extensions/sop/organization-sop.json.
ACADEMY_ORG_SOP_FILE=$org_sop_file
EOF

    if ! $skip_build && command -v docker >/dev/null 2>&1; then
        ensure_proxy_image false
    fi

    printf '\nOSCAR Academy initialized (%s mode)\n' "$mode"
    printf '  Config:         %s/academy.env\n' "$academy_dir"
    printf '  Listen:         %s:%s (TLS=%s)\n' "$bind_host" "$port" "$enable_tls"
    printf '  Session Cap:    %s concurrent trainee sandboxes (idle %sm, max %sm)\n' "$max_sessions" "$idle_ttl" "$max_ttl"
    if [[ -n $org_sop_file ]]; then
        printf '  Org SOP Pack:   configured (mounted :ro -> /var/lib/oscar/extensions/sop/organization-sop.json)\n'
    fi
    if [[ -n $generated_code ]]; then
        printf '  Class Code:     %s (saved in %s/secrets/access-code.txt)\n' "$generated_code" "$academy_dir"
    fi
    if [[ -n $generated_secret_note ]]; then
        printf '  Hub Secret:     %s (copy to Federation Hub Caddy forward-auth config)\n' "$generated_secret_note"
    fi
    printf '  Next Step:      sudo bash oscar.sh academy install-agent && sudo bash oscar.sh academy start\n'
}

do_install_agent() {
    require_root
    local academy_dir cfg_file unit_path ver
    academy_dir=$(resolve_academy_dir)
    cfg_file="$academy_dir/academy.env"
    [[ -f $cfg_file && ! -L $cfg_file ]] || fail "Run 'sudo bash oscar.sh academy init' before install-agent."
    [[ -f "$script_dir/oscar-academy-agent.py" && ! -L "$script_dir/oscar-academy-agent.py" ]] || \
        fail "Missing oscar-academy-agent.py in $script_dir"

    ver=$(oscar_version)
    sync_academy_env_version "$academy_dir" "$ver"

    academy_safe_helper ensure-dir "$systemd_dir" 0755 -1
    unit_path="$systemd_dir/oscar-academy-agent.service"
    academy_safe_helper write-stdin "$systemd_dir" oscar-academy-agent.service 0755 0644 <<EOF
[Unit]
Description=OSCAR Academy Multi-Tenant Host Session Orchestrator
After=docker.service network-online.target
Requires=docker.service

[Service]
Type=simple
EnvironmentFile=$cfg_file
RuntimeDirectory=oscar-academy
RuntimeDirectoryMode=0755
RuntimeDirectoryPreserve=yes
StateDirectory=oscar-academy
StateDirectoryMode=0755
UMask=0077
ExecStart=/usr/bin/env python3 "$script_dir/oscar-academy-agent.py"
Restart=on-failure
RestartSec=3
TimeoutStopSec=45

[Install]
WantedBy=multi-user.target
EOF

    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload
        systemctl enable oscar-academy-agent.service >/dev/null
    fi
    printf 'Installed OSCAR Academy host orchestrator unit: %s\n' "$unit_path"
}

do_uninstall_agent() {
    require_root
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl disable --now oscar-academy-agent.service >/dev/null 2>&1 || true
    fi
    rm -f -- "$systemd_dir/oscar-academy-agent.service"
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload || true
    fi
    printf 'Uninstalled OSCAR Academy host orchestrator unit.\n'
}

do_start() {
    require_root
    local skip_build=false allow_low_mem=false
    while (($#)); do
        case "$1" in
            --skip-build) skip_build=true; shift ;;
            --allow-low-memory) allow_low_mem=true; shift ;;
            *) fail "Unknown academy start option: $1" ;;
        esac
    done

    local academy_dir cfg_file ver
    academy_dir=$(resolve_academy_dir)
    cfg_file="$academy_dir/academy.env"
    [[ -f $cfg_file && ! -L $cfg_file ]] || fail "Run 'sudo bash oscar.sh academy init' before start."

    ver=$(oscar_version)
    sync_academy_env_version "$academy_dir" "$ver"
    docker image inspect "oscar:${ver}" >/dev/null 2>&1 || \
        fail "Docker image oscar:${ver} is not loaded yet. Run 'sudo bash oscar.sh init' or load offline images first."
    docker image inspect "oscar-postgis:${ver}" >/dev/null 2>&1 || \
        fail "Docker image oscar-postgis:${ver} is not loaded yet."

    if ! $skip_build; then
        ensure_proxy_image false
        if [[ -f "$academy_dir/tunnel.env" && $(env_value ACADEMY_TUNNEL_ENABLED 'false' "$academy_dir/tunnel.env") == "true" ]]; then
            ensure_tunnel_image false
        fi
    fi

    stage_proxy_runtime_secrets

    if [[ ! -f "$systemd_dir/oscar-academy-agent.service" ]]; then
        do_install_agent >/dev/null
    fi
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        if $allow_low_mem; then
            systemctl set-environment ACADEMY_ALLOW_LOW_MEMORY=true >/dev/null 2>&1 || true
        fi
        systemctl restart oscar-academy-agent.service
    fi

    # Wait up to 15 s for agent.sock when systemd launched the daemon.
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        local waited=0
        while [[ ! -S "$runtime_dir/control/agent.sock" ]] && ((waited < 30)); do
            sleep 0.5
            ((waited += 1))
        done
        [[ -S "$runtime_dir/control/agent.sock" ]] || \
            fail "OSCAR Academy host agent socket did not appear at $runtime_dir/control/agent.sock (check 'journalctl -u oscar-academy-agent')."
    fi

    academy_compose up --detach --no-build --pull never --wait --wait-timeout 60
    printf 'OSCAR Academy is RUNNING (proxy on %s:%s).\n' \
        "$(env_value ACADEMY_BIND_HOST '0.0.0.0' "$cfg_file")" \
        "$(env_value ACADEMY_PORT '8445' "$cfg_file")"
}

do_stop() {
    require_root
    local academy_dir cfg_file
    academy_dir=$(resolve_academy_dir)
    cfg_file="$academy_dir/academy.env"
    if [[ -f $cfg_file ]] && command -v docker >/dev/null 2>&1; then
        academy_compose down --remove-orphans >/dev/null 2>&1 || true
    elif command -v docker >/dev/null 2>&1; then
        docker rm -f oscar-academy-proxy oscar-academy-tunnel >/dev/null 2>&1 || true
    fi
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl stop oscar-academy-agent.service >/dev/null 2>&1 || true
    fi
    if command -v docker >/dev/null 2>&1 && [[ -f "$script_dir/oscar-academy-agent.py" ]]; then
        python3 "$script_dir/oscar-academy-agent.py" \
            --runtime-dir "$runtime_dir" \
            --cleanup-orphans >/dev/null 2>&1 || true
    fi
    chmod -R u+w "$runtime_dir/proxy-secrets" "$runtime_dir/control" 2>/dev/null || true
    rm -rf -- "$runtime_dir/proxy-secrets" "$runtime_dir/control" "$runtime_dir/sessions.json"
    printf 'OSCAR Academy stopped and all ephemeral trainee containers, networks, volumes, and secrets were wiped.\n'
}

do_status() {
    local json_mode=false
    [[ ${1:-} == "--json" ]] && json_mode=true
    local academy_dir cfg_file tunnel_file initialized=false agent_active=false proxy_running=false tunnel_running=false
    local proxy_health="stopped" tunnel_health="stopped" tunnel_healthy=false
    local mode="" port=8445 bind_host="" max_sessions=4 idle_ttl=30 max_ttl=240 active_sessions=0
    local per_session_ram=1536 reserve_ram=3072
    local trainee_ver="" release_ver
    local mem_mib arc_mib eff_mib
    local effective_max=4 limiting_factor="max_sessions" capacity_reason="none" waiting_count=0 logical_cpus=0 disk_avail_mib=0

    academy_dir=$(resolve_academy_dir)
    cfg_file="$academy_dir/academy.env"
    tunnel_file="$academy_dir/tunnel.env"
    release_ver=$(oscar_version)
    if [[ -f $cfg_file && ! -L $cfg_file ]]; then
        initialized=true
        trainee_ver=$(env_value OSCAR_VERSION '' "$cfg_file")
        mode=$(env_value ACADEMY_AUTH_MODE 'standalone' "$cfg_file")
        port=$(env_value ACADEMY_PORT '8445' "$cfg_file")
        bind_host=$(env_value ACADEMY_BIND_HOST '0.0.0.0' "$cfg_file")
        max_sessions=$(env_value ACADEMY_MAX_SESSIONS '4' "$cfg_file")
        idle_ttl=$(env_value ACADEMY_IDLE_TTL_MINUTES '30' "$cfg_file")
        max_ttl=$(env_value ACADEMY_MAX_TTL_MINUTES '240' "$cfg_file")
        per_session_ram=$(env_value ACADEMY_PER_SESSION_RAM_MIB '1536' "$cfg_file")
        reserve_ram=$(env_value ACADEMY_RESERVE_RAM_MIB '3072' "$cfg_file")
        effective_max=$max_sessions
    fi
    is_agent_active && agent_active=true
    is_proxy_running && proxy_running=true
    is_tunnel_running && tunnel_running=true
    proxy_health=$(container_health oscar-academy-proxy)
    tunnel_health=$(container_health oscar-academy-tunnel)
    if [[ $tunnel_health == "healthy" ]] || [[ $tunnel_running == true && $tunnel_health == "running" ]]; then
        tunnel_healthy=true
    fi
    mem_mib=$(meminfo_available_ram_mib)
    arc_mib=$(zfs_arc_reclaimable_mib)
    eff_mib=$((mem_mib + arc_mib))

    local draining=false drain_reason="" org_sop_configured=false org_sop_env=""
    if [[ $initialized == true ]]; then
        org_sop_env=$(env_value ACADEMY_ORG_SOP_FILE '' "$cfg_file")
    fi
    if [[ -f "$runtime_dir/sessions.json" && ! -L "$runtime_dir/sessions.json" ]]; then
        read -r active_sessions effective_max limiting_factor capacity_reason waiting_count logical_cpus disk_avail_mib draining org_sop_from_snap < <(
            python3 - "$runtime_dir/sessions.json" "$max_sessions" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
cfg_max = int(sys.argv[2])
print(
    int(d.get("activeSessions", 0)),
    int(d.get("effectiveMaxSessions", d.get("maxSessions", cfg_max))),
    str(d.get("limitingFactor", "max_sessions") or "max_sessions"),
    str(d.get("capacityReason", "none") or "none"),
    int(d.get("waitingCount", 0)),
    int(d.get("logicalCpus", 0)),
    int(d.get("diskAvailableMib", 0)),
    "true" if d.get("draining") else "false",
    "true" if d.get("orgSopConfigured") else "false",
)
PY
        ) || true
        drain_reason=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(str(d.get("drainReason", "")))' "$runtime_dir/sessions.json" 2>/dev/null || true)
        if [[ $agent_active == true ]]; then
            org_sop_configured=${org_sop_from_snap:-false}
        fi
    else
        local probe_json
        probe_json=$(probe_host_capacity_json "$per_session_ram" "$reserve_ram" "$max_sessions")
        read -r effective_max limiting_factor capacity_reason logical_cpus disk_avail_mib < <(
            python3 - "$probe_json" "$max_sessions" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
cfg_max = int(sys.argv[2])
print(
    int(d.get("effectiveMaxSessions", cfg_max)),
    str(d.get("limitingFactor", "max_sessions") or "max_sessions"),
    str(d.get("capacityReason", "none") or "none"),
    int(d.get("logicalCpus", 0)),
    int(d.get("diskAvailableMib", 0)),
)
PY
        ) || true
    fi
    if [[ $agent_active != true && -n $org_sop_env ]]; then
        if resolve_valid_org_sop_file "$org_sop_env" >/dev/null 2>&1; then
            org_sop_configured=true
        fi
    fi

    if $json_mode; then
        printf '{"initialized":%s,"agentActive":%s,"proxyRunning":%s,"proxyHealth":"%s","tunnelRunning":%s,"tunnelHealth":"%s","tunnelHealthy":%s,"authMode":"%s","bindHost":"%s","port":%s,"traineeVersion":"%s","releaseVersion":"%s","activeSessions":%s,"maxSessions":%s,"configuredMaxSessions":%s,"effectiveMaxSessions":%s,"limitingFactor":"%s","capacityReason":"%s","waitingCount":%s,"idleTtlMinutes":%s,"maxTtlMinutes":%s,"draining":%s,"drainReason":"%s","orgSopConfigured":%s,"effectiveAvailableRamMib":%s,"memAvailableMib":%s,"zfsArcReclaimableMib":%s,"logicalCpus":%s,"diskAvailableMib":%s}\n' \
            "$initialized" "$agent_active" "$proxy_running" "$(json_escape "$proxy_health")" \
            "$tunnel_running" "$(json_escape "$tunnel_health")" "$tunnel_healthy" \
            "$(json_escape "$mode")" "$(json_escape "$bind_host")" "$port" \
            "$(json_escape "$trainee_ver")" "$(json_escape "$release_ver")" \
            "$active_sessions" "$max_sessions" "$max_sessions" "$effective_max" \
            "$(json_escape "$limiting_factor")" "$(json_escape "$capacity_reason")" "$waiting_count" \
            "$idle_ttl" "$max_ttl" \
            "$draining" "$(json_escape "$drain_reason")" "$org_sop_configured" \
            "$eff_mib" "$mem_mib" "$arc_mib" "$logical_cpus" "$disk_avail_mib"
        return 0
    fi

    printf 'OSCAR Academy Status\n'
    printf '  Initialized:     %s\n' "$initialized"
    printf '  Auth Mode:       %s\n' "${mode:-not configured}"
    printf '  Listen:          %s:%s\n' "${bind_host:-n/a}" "$port"
    if [[ $initialized == true ]]; then
        local ver_note=""
        if [[ -n $trainee_ver && $trainee_ver != "$release_ver" ]]; then
            ver_note=" (differs from release ${release_ver} — run 'academy install-agent && academy start')"
        fi
        printf '  Trainee Image:   oscar:%s%s\n' "${trainee_ver:-unknown}" "$ver_note"
    fi
    printf '  Host Agent:      %s\n' "$([[ $agent_active == true ]] && echo RUNNING || echo STOPPED)"
    printf '  Edge Proxy:      %s (%s)\n' "$([[ $proxy_running == true ]] && echo RUNNING || echo STOPPED)" "$proxy_health"
    printf '  Hub Tunnel:      %s (%s)\n' "$([[ $tunnel_running == true ]] && echo RUNNING || echo STOPPED)" "$tunnel_health"
    printf '  Org SOP Pack:    %s\n' "$([[ $org_sop_configured == true ]] && echo "CONFIGURED (read-only mount)" || echo "default (shipped baseline)")"
    printf '  Maintenance:     %s%s\n' "$([[ $draining == true ]] && echo DRAINING || echo OPEN)" "$([[ -n $drain_reason ]] && printf ' (%s)' "$drain_reason" || true)"
    printf '  Active Sessions: %s / %s effective (configured cap %s, waiting %s, limiting=%s, idle TTL %sm, max TTL %sm)\n' \
        "$active_sessions" "$effective_max" "$max_sessions" "$waiting_count" "$limiting_factor" "$idle_ttl" "$max_ttl"
    printf '  Host Resources:  %s MiB effective RAM (%s MiB MemAvailable + %s MiB ZFS ARC), %s CPUs, %s MiB disk free\n' \
        "$eff_mib" "$mem_mib" "$arc_mib" "$logical_cpus" "$disk_avail_mib"
}

do_sessions() {
    local json_mode=false
    [[ ${1:-} == "--json" ]] && json_mode=true
    local snap="$runtime_dir/sessions.json"
    if [[ ! -f $snap || -L $snap ]]; then
        if $json_mode; then
            printf '{"activeSessions":0,"sessions":[]}\n'
        else
            printf 'No active OSCAR Academy sessions.\n'
        fi
        return 0
    fi
    if $json_mode; then
        cat "$snap"
        return 0
    fi
    python3 - "$snap" <<'PY'
import json, sys, time
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)
sessions = data.get("sessions") or []
if not sessions:
    print("No active OSCAR Academy sessions.")
    raise SystemExit(0)
now = int(time.time())
print(f"Active OSCAR Academy sessions ({len(sessions)} / {data.get('maxSessions', '?')}):")
print(f"{'USER_HASH':14} {'USERNAME':22} {'STATUS':10} {'PHASE':18} {'IDLE_REM':10} {'MAX_REM':10}")
for s in sessions:
    idle_rem = max(0, int(s.get("idleExpiresAtEpoch", now)) - now)
    max_rem = max(0, int(s.get("expiresAtEpoch", now)) - now)
    print(f"{s.get('userHash',''):14} {s.get('username',''):22} {s.get('status',''):10} {s.get('phase',''):18} {idle_rem//60:>6}m    {max_rem//60:>6}m")
PY
}

rpc_stop_hash() {
    local target_hash=$1
    local sock="$runtime_dir/control/agent.sock"
    [[ -S $sock ]] || fail "OSCAR Academy host agent socket is not active at $sock."
    python3 - "$sock" "$target_hash" <<'PY'
import json, socket, sys
sock_path, user_hash = sys.argv[1], sys.argv[2]
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(15.0)
    s.connect(sock_path)
    req = json.dumps({"verb": "stop", "userHash": user_hash}) + "\n"
    s.sendall(req.encode("utf-8"))
    chunks = []
    while True:
        b = s.recv(4096)
        if not b:
            break
        chunks.append(b)
        if b"\n" in b:
            break
resp = json.loads(b"".join(chunks).decode("utf-8"))
if not resp.get("ok"):
    raise SystemExit(f"Failed to stop session {user_hash}: {resp}")
PY
}

do_kick() {
    require_root
    local target=${1:-}
    [[ -n $target ]] || fail "Usage: oscar.sh academy kick <12-hex-userHash|--all>"
    if [[ $target == "--all" ]]; then
        local snap="$runtime_dir/sessions.json"
        if [[ ! -f $snap || -L $snap ]]; then
            printf 'No active sessions to terminate.\n'
            return 0
        fi
        local hashes
        hashes=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(s["userHash"] for s in d.get("sessions", [])))' "$snap")
        if [[ -z $hashes ]]; then
            printf 'No active sessions to terminate.\n'
            return 0
        fi
        local h
        while IFS= read -r h; do
            [[ -n $h ]] || continue
            valid_user_hash "$h" || continue
            rpc_stop_hash "$h"
            printf 'Terminated and wiped Academy session %s.\n' "$h"
        done <<<"$hashes"
        return 0
    fi
    valid_user_hash "$target" || fail "Invalid userHash '$target' (expected 12 lowercase hex characters)."
    rpc_stop_hash "$target"
    printf 'Terminated and wiped Academy session %s.\n' "$target"
}

rpc_admin_call() {
    local payload_json=$1
    local sock="$runtime_dir/control/agent.sock"
    [[ -S $sock ]] || fail "OSCAR Academy host agent socket is not active at $sock."
    python3 - "$sock" "$payload_json" <<'PY'
import json, socket, sys
sock_path, payload = sys.argv[1], sys.argv[2]
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(15.0)
    s.connect(sock_path)
    s.sendall((payload + "\n").encode("utf-8"))
    chunks = []
    while True:
        b = s.recv(4096)
        if not b:
            break
        chunks.append(b)
        if b"\n" in b:
            break
text = b"".join(chunks).decode("utf-8").strip()
resp = json.loads(text)
if not resp.get("ok"):
    raise SystemExit(f"Academy admin RPC failed: {resp}")
print(json.dumps(resp))
PY
}

do_drain() {
    require_root
    local reason="Scheduled staging validation" wait_empty=false timeout_sec=2700 force_at_timeout=false
    while (($#)); do
        case "$1" in
            --reason) reason=${2:?Missing value for --reason}; shift 2 ;;
            --wait) wait_empty=true; shift ;;
            --timeout) timeout_sec=${2:?Missing value for --timeout}; shift 2 ;;
            --force) force_at_timeout=true; shift ;;
            *) fail "Unknown academy drain option: $1" ;;
        esac
    done
    [[ $timeout_sec =~ ^[0-9]+$ ]] && ((timeout_sec >= 0 && timeout_sec <= 86400)) || \
        fail "--timeout must be between 0 and 86400 seconds."
    local req_json resp active
    req_json=$(python3 -c 'import json,sys; print(json.dumps({"verb":"drain","reason":sys.argv[1],"timeoutSeconds":int(sys.argv[2]),"force":sys.argv[3]=="true"}))' "$reason" "$timeout_sec" "$force_at_timeout")
    resp=$(rpc_admin_call "$req_json")
    active=$(python3 -c 'import json,sys; print(int(json.loads(sys.argv[1]).get("activeSessions", 0)))' "$resp")
    printf 'OSCAR Academy entered drain/maintenance mode (activeSessions=%s, reason=%s).\n' "$active" "$reason"

    if ! $wait_empty || ((active == 0)); then
        return 0
    fi

    local deadline=$(( $(date +%s) + timeout_sec ))
    printf 'Waiting for %s active Academy session(s) to finish (timeout=%ss)...\n' "$active" "$timeout_sec"
    while ((active > 0)); do
        if ((timeout_sec > 0 && $(date +%s) >= deadline)); then
            if $force_at_timeout; then
                printf 'Drain timeout reached; cleanly terminating remaining active session(s)...\n'
                do_kick --all
                sleep 2
            else
                fail "Drain timeout (${timeout_sec}s) reached with ${active} active session(s) still running."
            fi
        fi
        sleep 2
        resp=$(rpc_admin_call '{"verb":"pool-status"}')
        active=$(python3 -c 'import json,sys; print(int(json.loads(sys.argv[1]).get("activeSessions", 0)))' "$resp")
    done
    printf 'OSCAR Academy drained to 0 active sessions.\n'
}

do_configure() {
    require_root
    local academy_dir cfg_file
    academy_dir=$(resolve_academy_dir)
    cfg_file="$academy_dir/academy.env"
    [[ -f $cfg_file && ! -L $cfg_file ]] || fail "OSCAR Academy is not initialized yet. Run 'sudo bash oscar.sh academy init' first."

    local updates=()
    local agent_touched=false proxy_touched=false
    while (($#)); do
        case "$1" in
            --max-sessions)
                local ms=${2:?Missing value for --max-sessions}
                if [[ $ms == "auto" ]]; then
                    local cur_per cur_res cap_json
                    cur_per=$(env_value ACADEMY_PER_SESSION_RAM_MIB '1536' "$cfg_file")
                    cur_res=$(env_value ACADEMY_RESERVE_RAM_MIB '3072' "$cfg_file")
                    cap_json=$(probe_host_capacity_json "$cur_per" "$cur_res" 64)
                    ms=$(python3 -c 'import json,sys; print(max(1, min(64, int(json.loads(sys.argv[1]).get("recommendedMaxSessions", 4)))))' "$cap_json" 2>/dev/null || echo 4)
                else
                    [[ $ms =~ ^[0-9]+$ ]] && ((ms >= 1 && ms <= 64)) || fail "--max-sessions must be 'auto' or 1..64."
                fi
                updates+=("ACADEMY_MAX_SESSIONS=${ms}")
                agent_touched=true
                shift 2
                ;;
            --idle-ttl-minutes)
                local v=${2:?Missing value for --idle-ttl-minutes}
                [[ $v =~ ^[0-9]+$ ]] && ((v >= 5 && v <= 480)) || fail "--idle-ttl-minutes must be 5..480."
                updates+=("ACADEMY_IDLE_TTL_MINUTES=${v}")
                agent_touched=true
                shift 2
                ;;
            --max-ttl-minutes)
                local v=${2:?Missing value for --max-ttl-minutes}
                [[ $v =~ ^[0-9]+$ ]] && ((v >= 15 && v <= 720)) || fail "--max-ttl-minutes must be 15..720."
                updates+=("ACADEMY_MAX_TTL_MINUTES=${v}")
                agent_touched=true
                shift 2
                ;;
            --per-session-ram-mib)
                local v=${2:?Missing value for --per-session-ram-mib}
                [[ $v =~ ^[0-9]+$ ]] && ((v >= 256)) || fail "--per-session-ram-mib must be >= 256."
                updates+=("ACADEMY_PER_SESSION_RAM_MIB=${v}")
                agent_touched=true
                shift 2
                ;;
            --reserve-ram-mib)
                local v=${2:?Missing value for --reserve-ram-mib}
                [[ $v =~ ^[0-9]+$ ]] || fail "--reserve-ram-mib must be a non-negative integer."
                updates+=("ACADEMY_RESERVE_RAM_MIB=${v}")
                agent_touched=true
                shift 2
                ;;
            --trainee-role)
                local v=${2:?Missing value for --trainee-role}
                case "$v" in admin|operator|viewer|mirror-groups) ;; *) fail "--trainee-role must be admin, operator, viewer, or mirror-groups." ;; esac
                updates+=("OSCAR_ACADEMY_TRAINEE_ROLE=${v}")
                agent_touched=true
                shift 2
                ;;
            --initial-track)
                local v=${2:?Missing value for --initial-track}
                case "$v" in operator|supervisor|administrator|specialty) ;; *) fail "--initial-track must be operator, supervisor, administrator, or specialty." ;; esac
                updates+=("OSCAR_ACADEMY_INITIAL_TRACK=${v}")
                agent_touched=true
                shift 2
                ;;
            --org-sop-file)
                local src=${2:?Missing value for --org-sop-file}
                [[ -f $src && ! -L $src && -s $src ]] || fail "--org-sop-file must be a non-empty regular .json file (symlinks are not allowed)."
                local resolved
                resolved=$(resolve_valid_org_sop_file "$src") || fail "--org-sop-file must be a valid UTF-8 JSON object (.json, <= 256 KiB)."
                updates+=("ACADEMY_ORG_SOP_FILE=${resolved}")
                agent_touched=true
                shift 2
                ;;
            --clear-org-sop)
                updates+=("ACADEMY_ORG_SOP_FILE=")
                agent_touched=true
                shift
                ;;
            --login-rate-limit)
                local v=${2:?Missing value for --login-rate-limit}
                [[ $v =~ ^[0-9]+$ ]] && ((v >= 1 && v <= 600)) || fail "--login-rate-limit must be 1..600."
                updates+=("ACADEMY_LOGIN_RATE_LIMIT=${v}")
                proxy_touched=true
                shift 2
                ;;
            --port)
                local v=${2:?Missing value for --port}
                [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 8443 && v != 8444 && v != 443)) || fail "Invalid --port."
                updates+=("ACADEMY_PORT=${v}")
                proxy_touched=true
                shift 2
                ;;
            --bind-host)
                local v=${2:?Missing value for --bind-host}
                updates+=("ACADEMY_BIND_HOST=${v}")
                proxy_touched=true
                shift 2
                ;;
            *) fail "Unknown academy configure option: $1" ;;
        esac
    done
    (( ${#updates[@]} > 0 )) || fail "Provide at least one setting to update in 'academy configure'."

    python3 - "$cfg_file" "${updates[@]}" <<'PY' | academy_safe_helper write-stdin "$academy_dir" academy.env 0700 0600
import sys

cfg_path = sys.argv[1]
kv = {}
order = []
for pair in sys.argv[2:]:
    k, v = pair.split("=", 1)
    kv[k] = v
    order.append(k)

with open(cfg_path, "r", encoding="utf-8") as fh:
    lines = fh.read().splitlines()

seen = set()
out = []
for line in lines:
    if "=" in line and not line.lstrip().startswith("#"):
        k = line.split("=", 1)[0]
        if k in kv:
            out.append(f"{k}={kv[k]}")
            seen.add(k)
            continue
    out.append(line)
for k in order:
    if k not in seen:
        out.append(f"{k}={kv[k]}")
sys.stdout.write("\n".join(out) + "\n")
PY
    printf 'Updated %s preserving all untouched settings.\n' "$cfg_file"
    if $proxy_touched && ! $agent_touched && is_proxy_running; then
        stage_proxy_runtime_secrets
        academy_compose up --detach --force-recreate --no-build --no-deps academy-proxy >/dev/null
        printf 'Reloaded oscar-academy-proxy without restarting oscar-academy-agent.service (active trainee sessions preserved).\n'
    elif $agent_touched; then
        printf 'Note: Agent settings changed; run academy drain --wait followed by academy start (or systemctl restart oscar-academy-agent) when ready to apply.\n'
    fi
}

do_rotate_code() {
    require_root
    local academy_dir cfg_file mode access_code_src="" new_code=""
    while (($#)); do
        case "$1" in
            --access-code-file) access_code_src=${2:?Missing value for --access-code-file}; shift 2 ;;
            *) fail "Unknown academy rotate-code option: $1" ;;
        esac
    done
    academy_dir=$(resolve_academy_dir)
    cfg_file="$academy_dir/academy.env"
    [[ -f $cfg_file && ! -L $cfg_file ]] || fail "OSCAR Academy is not initialized yet."
    mode=$(env_value ACADEMY_AUTH_MODE 'standalone' "$cfg_file")
    [[ $mode == "standalone" ]] || fail "academy rotate-code is only applicable in standalone mode (current mode: $mode)."

    if [[ -n $access_code_src ]]; then
        [[ -f $access_code_src && ! -L $access_code_src && -s $access_code_src ]] || \
            fail "--access-code-file must be a non-empty regular file (symlinks are not allowed)."
        new_code=$(tr -d '\r\n' <"$access_code_src")
        (( ${#new_code} >= 12 )) || fail "Class access code must be at least 12 characters."
    else
        new_code="OSCAR-$(openssl rand -hex 8)"
    fi

    printf '%s\n' "$new_code" | academy_safe_helper write-stdin "$academy_dir/secrets" access-code.txt 0700 0600
    if [[ -d "$runtime_dir/proxy-secrets" ]]; then
        chmod 0750 "$runtime_dir/proxy-secrets" 2>/dev/null || true
        academy_safe_helper copy-regular "$academy_dir/secrets/access-code.txt" "$runtime_dir/proxy-secrets" access-code.txt 0750 0440 0 "$proxy_gid"
        chmod 0550 "$runtime_dir/proxy-secrets" 2>/dev/null || true
    fi
    if is_proxy_running; then
        docker kill --signal=HUP oscar-academy-proxy >/dev/null 2>&1 || true
    fi
    printf 'Rotated standalone class access code without disrupting active trainee sessions.\n'
    if [[ -z $access_code_src ]]; then
        printf '  New Class Code: %s (saved in %s/secrets/access-code.txt)\n' "$new_code" "$academy_dir"
    fi
}

do_resume() {
    require_root
    local resp
    resp=$(rpc_admin_call '{"verb":"resume"}')
    printf 'OSCAR Academy resumed accepting new trainee sessions (%s).\n' "$resp"
}

do_enable_tunnel() {
    require_root
    local domain="" service="" src_key="" login_url="" tags="" skip_start=false
    while (($#)); do
        case "$1" in
            --domain) domain=${2:?Missing value for --domain}; shift 2 ;;
            --service) service=${2:?Missing value for --service}; shift 2 ;;
            --auth-key-file|--token-file) src_key=${2:?Missing value for --auth-key-file}; shift 2 ;;
            --login-url) login_url=${2:?Missing value for --login-url}; shift 2 ;;
            --tags) tags=${2:?Missing value for --tags}; shift 2 ;;
            --skip-start) skip_start=true; shift ;;
            *) fail "Unknown academy enable-tunnel option: $1" ;;
        esac
    done
    [[ -n $domain ]] || fail "--domain is required."
    [[ -n $service ]] || fail "--service is required."
    [[ -n $src_key ]] || fail "--auth-key-file is required."
    valid_dns_name "$domain" || fail "Invalid Hub domain: $domain"
    valid_service_slug "$service" || fail "Service slug must be 1-63 lowercase letters, digits, or hyphens: $service"
    [[ -n $login_url ]] || login_url="https://vpn.${domain}"
    valid_login_url "$login_url" || fail "Invalid --login-url: $login_url"
    [[ -f $src_key && ! -L $src_key && -s $src_key ]] || fail "--auth-key-file must be a non-empty regular file: $src_key"

    local academy_dir state_dir key_val
    academy_dir=$(resolve_academy_dir)
    [[ -f "$academy_dir/academy.env" && ! -L "$academy_dir/academy.env" ]] || \
        fail "Run 'sudo bash oscar.sh academy init --mode hub' before enable-tunnel."
    state_dir="$academy_dir/tunnel-state"
    academy_safe_helper ensure-dir "$academy_dir" 0700 -1
    academy_safe_helper ensure-dir "$state_dir" 0700 -1
    rm -rf -- "$state_dir/node" "$state_dir/tailscaled.state"
    chown 10002:10002 "$state_dir" 2>/dev/null || true

    key_val=$(tr -d '\r\n ' <"$src_key")
    [[ -n $key_val ]] || fail "Auth key file contained only whitespace."
    printf '%s\n' "$key_val" | academy_safe_helper write-stdin "$academy_dir" tunnel-auth-key.txt 0700 0400 10002 10002

    academy_safe_helper write-stdin "$academy_dir" tunnel.env 0700 0600 <<EOF
ACADEMY_TUNNEL_ENABLED=true
ACADEMY_TUNNEL_DOMAIN=$domain
ACADEMY_TUNNEL_SERVICE=$service
ACADEMY_TUNNEL_LOGIN_URL=$login_url
ACADEMY_TUNNEL_TAGS=$tags
ACADEMY_TUNNEL_AUTH_KEY_FILE=$academy_dir/tunnel-auth-key.txt
ACADEMY_TUNNEL_STATE_DIR=$state_dir
EOF

    if ! $skip_start && command -v docker >/dev/null 2>&1; then
        ensure_tunnel_image false
        stage_proxy_runtime_secrets
        docker rm -f oscar-academy-tunnel >/dev/null 2>&1 || true
        academy_compose up --detach --force-recreate --no-build academy-tunnel
    fi
    printf 'OSCAR Academy WireGuard tunnel enabled (%s -> tcp://academy-proxy:8445 on :18445, tags=%s).\n' \
        "https://${service}.${domain}" "${tags:-preauth-key}"
}

do_disable_tunnel() {
    require_root
    local purge_state=false
    while (($#)); do
        case "$1" in
            --purge-state) purge_state=true; shift ;;
            *) fail "Unknown academy disable-tunnel option: $1" ;;
        esac
    done
    local academy_dir tunnel_file
    academy_dir=$(resolve_academy_dir)
    tunnel_file="$academy_dir/tunnel.env"
    if command -v docker >/dev/null 2>&1; then
        docker rm -f oscar-academy-tunnel >/dev/null 2>&1 || true
    fi
    if [[ -f $tunnel_file && ! -L $tunnel_file ]]; then
        sed 's/^ACADEMY_TUNNEL_ENABLED=.*/ACADEMY_TUNNEL_ENABLED=false/' "$tunnel_file" | \
            academy_safe_helper write-stdin "$academy_dir" tunnel.env 0700 0600
    fi
    if $purge_state; then
        rm -rf -- "$academy_dir/tunnel-auth-key.txt" "$academy_dir/tunnel-state"
    fi
    printf 'OSCAR Academy WireGuard tunnel disabled.\n'
}

usage() {
    cat <<'EOF'
OSCAR Academy — Multi-Tenant Remote Onboarding Sandbox Administration

  sudo ./oscar.sh academy init [--mode standalone|hub|proxy-headers] [--port 8445]
      [--bind-host 0.0.0.0|127.0.0.1] [--max-sessions auto|1..64]
      [--idle-ttl-minutes 30] [--max-ttl-minutes 240]
      [--trainee-role admin|operator|viewer|mirror-groups]
      [--initial-track operator|supervisor|administrator|specialty]
      [--login-rate-limit 5] [--org-sop-file FILE] [--tls-cert FILE --tls-key FILE]
      [--access-code-file FILE] [--hub-secret-file FILE]
  sudo ./oscar.sh academy configure [--max-sessions auto|1..64] [--idle-ttl-minutes N]
      [--max-ttl-minutes N] [--trainee-role ROLE] [--org-sop-file FILE|--clear-org-sop]
      [--login-rate-limit N]
  sudo ./oscar.sh academy rotate-code [--access-code-file FILE]
  sudo ./oscar.sh academy install-agent | uninstall-agent
  sudo ./oscar.sh academy start [--allow-low-memory] [--skip-build]
  sudo ./oscar.sh academy stop
  sudo ./oscar.sh academy status [--json]
  sudo ./oscar.sh academy sessions [--json]
  sudo ./oscar.sh academy kick <12-hex-userHash|--all>
  sudo ./oscar.sh academy drain [--reason "..."] [--wait] [--timeout 2700] [--force]
  sudo ./oscar.sh academy resume
  sudo ./oscar.sh academy enable-tunnel --domain <HUB_DOMAIN> --service <SLUG> --auth-key-file <PATH>
      [--login-url https://vpn.<HUB_DOMAIN>] [--tags tag:oscar-academy]
  sudo ./oscar.sh academy disable-tunnel [--purge-state]
EOF
}

subcmd=${1:-help}
if (($#)); then shift; fi

case "$subcmd" in
    init)
        require_root
        do_init "$@"
        ;;
    configure)
        do_configure "$@"
        ;;
    rotate-code)
        do_rotate_code "$@"
        ;;
    start)
        do_start "$@"
        ;;
    stop)
        do_stop "$@"
        ;;
    status)
        do_status "$@"
        ;;
    sessions)
        do_sessions "$@"
        ;;
    kick)
        do_kick "$@"
        ;;
    drain)
        do_drain "$@"
        ;;
    resume)
        do_resume "$@"
        ;;
    install-agent)
        do_install_agent "$@"
        ;;
    uninstall-agent)
        do_uninstall_agent "$@"
        ;;
    enable-tunnel)
        do_enable_tunnel "$@"
        ;;
    disable-tunnel)
        do_disable_tunnel "$@"
        ;;
    help|--help|-h)
        usage
        ;;
    *)
        usage >&2
        fail "Unknown academy subcommand: $subcmd"
        ;;
esac
