#!/usr/bin/env bash
# OSCAR Ephemeral Hands-On Training Sandbox & Guided Academy Manager (Ubuntu 24.04 LTS)
# Launches an isolated :8444 training stack reusing the installed oscar:<version> and
# oscar-postgis:<version> images with archive.enabled=false, disposable volumes, zero
# writes to production PostgreSQL/Parquet/config.json, automatic TTL shutdown, and
# instant < 2 s complete wipe on stop or reset.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
[[ ! -L $script_path ]] || { printf 'ERROR: Refusing to execute symlinked script: %s\n' "$script_path" >&2; exit 1; }
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

sandbox_project=${OSCAR_SANDBOX_PROJECT_NAME:-oscar-sandbox}
runtime_dir=${OSCAR_SANDBOX_RUNTIME_DIR:-/run/oscar-sandbox}
prod_state_volume=${OSCAR_STATE_VOLUME:-oscar_oscar_state}
sandbox_state_volume=${OSCAR_SANDBOX_STATE_VOLUME:-oscar_sandbox_state}
systemd_dir=${OSCAR_SANDBOX_SYSTEMD_DIR:-/etc/systemd/system}
min_avail_ram_mib=${OSCAR_SANDBOX_MIN_RAM_MIB:-3584}
meminfo_file=${OSCAR_SANDBOX_MEMINFO_FILE:-/proc/meminfo}
zfs_arcstats_file=${OSCAR_SANDBOX_ZFS_ARCSTATS_FILE:-/proc/spl/kstat/zfs/arcstats}

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

require_root() {
    if [[ ${OSCAR_SANDBOX_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command with sudo (root privileges required).'
}

env_value() {
    local name=$1 default=${2:-} file=${3:-"$script_dir/.env"}
    [[ -f $file ]] || { printf '%s' "$default"; return 0; }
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
        printf '8192'
    fi
}

zfs_arc_reclaimable_mib() {
    # On Linux, /proc/meminfo MemAvailable omits OpenZFS ARC pages even though
    # ARC bytes above c_min (size - c_min) are dynamically reclaimed under
    # memory pressure. Only add reclaimable ARC when both size and c_min are
    # present and readable from /proc/spl/kstat/zfs/arcstats.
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

available_ram_mib() {
    local mem_mib arc_mib
    mem_mib=$(meminfo_available_ram_mib)
    arc_mib=$(zfs_arc_reclaimable_mib)
    printf '%d' "$((mem_mib + arc_mib))"
}

resolve_host_ipc_dir() {
    local ipc_root=${OSCAR_HOST_IPC_DIR:-}
    [[ -n $ipc_root ]] || ipc_root=$(env_value OSCAR_HOST_IPC_DIR '')
    if [[ -z $ipc_root ]]; then
        printf '%s/host-ipc' "$script_dir"
    elif [[ $ipc_root == /* ]]; then
        printf '%s' "$ipc_root"
    else
        printf '%s/%s' "$script_dir" "$ipc_root"
    fi
}

resolve_control_dir() {
    if [[ -n ${OSCAR_SANDBOX_CONTROL_DIR:-} ]]; then
        printf '%s' "$OSCAR_SANDBOX_CONTROL_DIR"
        return 0
    fi
    # Preferred v4.4.0+ bind-mounted host IPC directory (zero idle Docker API polling)
    local ipc_root ipc_ctrl
    ipc_root=$(resolve_host_ipc_dir)
    if [[ -L $ipc_root ]]; then
        printf 'ERROR: Refusing symlinked host IPC directory: %s\n' "$ipc_root" >&2
        return 2
    fi
    if [[ -d $ipc_root ]]; then
        ipc_ctrl="$ipc_root/sandbox-control"
        if [[ -L $ipc_ctrl ]]; then
            printf 'ERROR: Refusing symlinked host IPC control directory: %s\n' "$ipc_ctrl" >&2
            return 2
        fi
        printf '%s' "$ipc_ctrl"
        return 0
    fi
    # Legacy pre-4.4.0 fallback: resolve volume mountpoint inside oscar_oscar_state
    if command -v docker >/dev/null 2>&1 && docker volume inspect "$prod_state_volume" >/dev/null 2>&1; then
        local mp
        mp=$(docker volume inspect --format '{{.Mountpoint}}' "$prod_state_volume" 2>/dev/null || true)
        if [[ -n $mp && -d $mp && -f "$mp/config.json" ]]; then
            printf '%s/.moduledata/sandbox-control' "$mp"
            return 0
        fi
    fi
    return 1
}

resolve_sandbox_control_dir() {
    if [[ -n ${OSCAR_SANDBOX_LOCAL_CONTROL_DIR:-} ]]; then
        printf '%s' "$OSCAR_SANDBOX_LOCAL_CONTROL_DIR"
        return 0
    fi
    if command -v docker >/dev/null 2>&1 && docker volume inspect "$sandbox_state_volume" >/dev/null 2>&1; then
        local mp
        mp=$(docker volume inspect --format '{{.Mountpoint}}' "$sandbox_state_volume" 2>/dev/null || true)
        if [[ -n $mp && -d $mp ]]; then
            printf '%s/.moduledata/sandbox-control' "$mp"
            return 0
        fi
    fi
    return 1
}

is_sandbox_running() {
    command -v docker >/dev/null 2>&1 || return 1
    local running
    running=$(docker ps --filter "label=com.docker.compose.project=${sandbox_project}" --filter "label=com.docker.compose.service=gateway" --format '{{.ID}}' 2>/dev/null || true)
    [[ -n $running ]]
}

is_bridge_enabled() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password is-active --quiet oscar-sandbox-agent.path 2>/dev/null || \
            systemctl --no-ask-password is-active --quiet oscar-sandbox-agent.timer 2>/dev/null
        return $?
    fi
    return 1
}

resolve_tunnel_env() {
    local archive_dir storage_root parent
    archive_dir=$(env_value OSCAR_ARCHIVE_DIR '')
    if [[ -n $archive_dir && $archive_dir == /* ]]; then
        storage_root=$(dirname "$archive_dir")
    else
        parent=$(CDPATH= cd -P -- "$script_dir/.." && pwd -P)
        storage_root="$parent/oscar-storage"
    fi
    printf '%s/remote-access/tunnel.env' "$storage_root"
}

resolve_remote_sandbox_info() {
    oct_domain=""
    oct_sandbox_url=""
    local tunnel_env tunnel_enabled tunnel_service
    tunnel_env=$(resolve_tunnel_env)
    [[ -f $tunnel_env ]] || return 0
    tunnel_enabled=$(env_value TUNNEL_ENABLED 'false' "$tunnel_env")
    [[ ${tunnel_enabled,,} == "true" ]] || return 0
    oct_domain=$(env_value TUNNEL_DOMAIN '' "$tunnel_env")
    tunnel_service=$(env_value TUNNEL_SERVICE '' "$tunnel_env")
    if [[ -n $oct_domain && -n $tunnel_service ]]; then
        oct_sandbox_url="https://${tunnel_service}-sandbox.${oct_domain}"
    fi
}

sandbox_lock_dir() {
    if [[ -n ${OSCAR_SANDBOX_LOCK_DIR:-} ]]; then
        printf '%s' "$OSCAR_SANDBOX_LOCK_DIR"
    elif [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        printf '/run/oscar/sandbox'
    else
        printf '%s/oscar-sandbox-lock-%s' "${TMPDIR:-/tmp}" "${EUID:-$(id -u)}"
    fi
}

sandbox_bridge_helper() {
    local op=$1
    shift
    python3 -c '
import errno
import os
import secrets
import stat
import sys

op = sys.argv[1]
CONTAINER_UID = 10001
CONTAINER_GID = 10001
MAX_JSON_BYTES = 131072


def split_anchor(path_str: str):
    norm = os.path.normpath(os.path.abspath(path_str))
    marker = "/_data/"
    idx = norm.find(marker)
    if idx != -1:
        anchor = norm[: idx + len("/_data")]
        rel = norm[idx + len(marker) :]
        parts = [p for p in rel.split("/") if p]
        return anchor, parts
    parent = os.path.dirname(norm)
    base = os.path.basename(norm)
    return parent, ([base] if base else [])


def open_safe_dir(path_str: str, create: bool = False, mode: int = 0o700) -> int:
    anchor, parts = split_anchor(path_str)
    if not os.path.isdir(anchor):
        if create:
            os.makedirs(anchor, mode=0o755, exist_ok=True)
        else:
            raise FileNotFoundError(anchor)
    cur_fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for part in parts:
            if part in ("", ".", "..") or "/" in part:
                raise ValueError(f"Unsafe directory segment: {part}")
            try:
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
            except FileNotFoundError:
                if not create:
                    raise
                try:
                    os.mkdir(part, mode, dir_fd=cur_fd)
                except FileExistsError:
                    pass
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
                os.fchmod(next_fd, mode)
                if os.geteuid() == 0:
                    os.fchown(next_fd, CONTAINER_UID, CONTAINER_GID)
            os.close(cur_fd)
            cur_fd = next_fd
        return cur_fd
    except Exception:
        os.close(cur_fd)
        raise


def assert_leaf(name: str):
    if not name or "/" in name or "\\" in name or name in (".", "..") or "\x00" in name:
        raise ValueError(f"Unsafe filename: {name}")


if op == "ensure-dir":
    for target in sys.argv[2:]:
        dfd = open_safe_dir(target, create=True, mode=0o700)
        os.close(dfd)

elif op == "write-file":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    mode = int(sys.argv[4], 8) if len(sys.argv) > 4 else 0o600
    assert_leaf(filename)
    payload = sys.stdin.buffer.read()
    dfd = open_safe_dir(ctrl_dir, create=True, mode=0o700)
    tmp_name = f".host-tmp-{secrets.token_hex(16)}"
    fd = -1
    try:
        fd = os.open(tmp_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
        os.write(fd, payload)
        os.fsync(fd)
        os.fchmod(fd, mode)
        if os.geteuid() == 0:
            os.fchown(fd, CONTAINER_UID, CONTAINER_GID)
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

elif op == "pop-request":
    ctrl_dir, filename = sys.argv[2], sys.argv[3]
    assert_leaf(filename)
    try:
        dfd = open_safe_dir(ctrl_dir, create=False)
    except FileNotFoundError:
        sys.exit(2)
    claimed = f".claimed-{secrets.token_hex(12)}"
    try:
        try:
            os.rename(filename, claimed, src_dir_fd=dfd, dst_dir_fd=dfd)
        except FileNotFoundError:
            sys.exit(2)
        try:
            fd = os.open(claimed, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_JSON_BYTES:
                    sys.exit(3)
                data = os.read(fd, MAX_JSON_BYTES + 1)
                if len(data) > MAX_JSON_BYTES:
                    sys.exit(3)
                sys.stdout.buffer.write(data)
            finally:
                os.close(fd)
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                sys.exit(3)
            raise
        finally:
            try:
                os.unlink(claimed, dir_fd=dfd)
            except OSError:
                pass
    finally:
        os.close(dfd)
else:
    raise ValueError(f"Unknown sandbox bridge helper op: {op}")
' "$op" "$@"
}

write_status_file_to_dir() {
    local target_dir=$1 payload=$2
    [[ -n $target_dir ]] || return 0
    printf '%s\n' "$payload" | sandbox_bridge_helper write-file "$target_dir" status.json 0600
}

write_bridge_status() {
    local job_id=${1:-} job_action=${2:-} job_state=${3:-} job_msg=${4:-}
    local ctrl_dir sandbox_ctrl_dir=""
    ctrl_dir=$(resolve_control_dir || true)
    if is_sandbox_running; then
        sandbox_ctrl_dir=$(resolve_sandbox_control_dir || true)
    fi
    [[ -n $ctrl_dir || -n $sandbox_ctrl_dir ]] || return 0

    local agent_active=false running=false port=8444 ttl=120 expires="" exp_epoch="" ram_mib oct_domain="" oct_sandbox_url=""
    is_bridge_enabled && agent_active=true
    is_sandbox_running && running=true
    if [[ -f "$runtime_dir/sandbox.meta" ]]; then
        port=$(env_value HTTPS_PORT 8444 "$runtime_dir/sandbox.meta")
        ttl=$(env_value TTL_MINUTES 120 "$runtime_dir/sandbox.meta")
        expires=$(env_value EXPIRES_AT '' "$runtime_dir/sandbox.meta")
    fi
    if [[ $running == true ]]; then
        exp_epoch=$(sandbox_expiry_epoch || true)
    fi
    ram_mib=$(available_ram_mib)
    resolve_remote_sandbox_info

    local payload
    payload=$(
        printf '{\n'
        printf '  "agentActive": %s,\n' "$agent_active"
        printf '  "sandboxRunning": %s,\n' "$running"
        printf '  "httpsPort": %s,\n' "$port"
        printf '  "ttlMinutes": %s,\n' "$ttl"
        printf '  "availableRamMib": %s' "$ram_mib"
        if [[ -n $oct_domain ]]; then
            printf ',\n  "remoteDomain": "%s"' "$(json_escape "$oct_domain")"
        fi
        if [[ -n $oct_sandbox_url ]]; then
            printf ',\n  "remoteSandboxUrl": "%s"' "$(json_escape "$oct_sandbox_url")"
        fi
        if [[ -n $expires ]]; then
            printf ',\n  "expiresAt": "%s"' "$(json_escape "$expires")"
        fi
        if [[ $exp_epoch =~ ^[0-9]+$ ]]; then
            printf ',\n  "expiresEpochSeconds": %s' "$exp_epoch"
        fi
        if [[ -n $job_id ]]; then
            printf ',\n  "activeJob": {"requestId": "%s", "action": "%s", "state": "%s", "message": "%s"}' \
                "$(json_escape "$job_id")" "$(json_escape "$job_action")" "$(json_escape "$job_state")" "$(json_escape "$job_msg")"
        fi
        printf '\n}'
    )
    if [[ -n $ctrl_dir ]]; then
        write_status_file_to_dir "$ctrl_dir" "$payload" || true
    fi
    if [[ -n $sandbox_ctrl_dir && "$sandbox_ctrl_dir" != "$ctrl_dir" ]]; then
        write_status_file_to_dir "$sandbox_ctrl_dir" "$payload" || true
    fi
}

resolve_sandbox_tls_files() {
    # Mount the deployment's trusted TLS cert/key read-only directly into the
    # unprivileged Nginx sandbox gateway (NEVER copying tls/server.key into the
    # disposable runtime dir and NEVER exposing it to sandbox-oscar/postgres).
    # Because operational :443 sends HSTS for the host, an untrusted self-signed
    # cert on :8444 is hard-blocked by Chrome/Edge/Safari with no bypass.
    # Fall back to the ephemeral keypair only when no host deployment TLS exists.
    if [[ -f "$script_dir/tls/server.crt" && ! -L "$script_dir/tls/server.crt" && -s "$script_dir/tls/server.crt" &&
          -f "$script_dir/tls/server.key" && ! -L "$script_dir/tls/server.key" && -s "$script_dir/tls/server.key" ]]; then
        sandbox_tls_cert_file="$script_dir/tls/server.crt"
        sandbox_tls_key_file="$script_dir/tls/server.key"
    else
        sandbox_tls_cert_file="$runtime_dir/tls/certificate.pem"
        sandbox_tls_key_file="$runtime_dir/tls/private-key.pem"
    fi
}

sandbox_compose() {
    local ver tz oct_domain="" oct_sandbox_url="" sandbox_tls_cert_file="" sandbox_tls_key_file=""
    ver=$(oscar_version)
    tz=$(env_value OSCAR_TIMEZONE 'UTC')
    resolve_remote_sandbox_info
    resolve_sandbox_tls_files
    OSCAR_VERSION="$ver" \
    OSCAR_TIMEZONE="$tz" \
    OSCAR_SANDBOX_RUNTIME_DIR="$runtime_dir" \
    OSCAR_SANDBOX_TLS_CERT_FILE="$sandbox_tls_cert_file" \
    OSCAR_SANDBOX_TLS_KEY_FILE="$sandbox_tls_key_file" \
    OSCAR_WEBAUTHN_RP_ID="${OSCAR_WEBAUTHN_RP_ID:-$oct_domain}" \
    docker compose --project-name "$sandbox_project" --project-directory "$script_dir" \
        --file "$script_dir/compose.sandbox.yaml" "$@"
}

is_running_in_expiry_unit() {
    if [[ ${OSCAR_SANDBOX_EXPIRY_TRIGGERED:-0} == 1 ]]; then
        return 0
    fi
    if [[ -r /proc/self/cgroup ]] && grep -q 'oscar-sandbox-expiry\.service' /proc/self/cgroup 2>/dev/null; then
        return 0
    fi
    return 1
}

sandbox_now_epoch() {
    if [[ -n ${OSCAR_SANDBOX_NOW_EPOCH:-} && ${OSCAR_SANDBOX_NOW_EPOCH} =~ ^[0-9]+$ ]]; then
        printf '%s' "$OSCAR_SANDBOX_NOW_EPOCH"
        return 0
    fi
    date +%s
}

sandbox_expiry_epoch() {
    local started="" ttl="" expires="" exp_epoch=""
    if [[ -f "$runtime_dir/sandbox.meta" ]]; then
        exp_epoch=$(env_value EXPIRES_EPOCH '' "$runtime_dir/sandbox.meta")
        if [[ $exp_epoch =~ ^[0-9]+$ ]] && ((exp_epoch > 0)); then
            printf '%s' "$exp_epoch"
            return 0
        fi
        started=$(env_value STARTED_EPOCH '' "$runtime_dir/sandbox.meta")
        ttl=$(env_value TTL_MINUTES '' "$runtime_dir/sandbox.meta")
        expires=$(env_value EXPIRES_AT '' "$runtime_dir/sandbox.meta")
        if [[ $started =~ ^[0-9]+$ && $ttl =~ ^[0-9]+$ ]] && ((started > 0 && ttl > 0)); then
            printf '%s' "$((started + ttl * 60))"
            return 0
        fi
        if [[ -n $expires ]]; then
            exp_epoch=$(date -u -d "$expires" +%s 2>/dev/null || true)
            if [[ $exp_epoch =~ ^[0-9]+$ ]] && ((exp_epoch > 0)); then
                printf '%s' "$exp_epoch"
                return 0
            fi
        fi
    fi

    # Fallback: read TTL metadata directly from the running oscar sandbox container
    # in case /run/oscar-sandbox/sandbox.meta was removed or truncated.
    if command -v docker >/dev/null 2>&1; then
        local oscar_cid env_dump
        oscar_cid=$(docker ps --filter "label=com.docker.compose.project=${sandbox_project}" \
            --filter "label=com.docker.compose.service=oscar" --format '{{.ID}}' 2>/dev/null | head -n 1 || true)
        if [[ -n $oscar_cid ]]; then
            env_dump=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$oscar_cid" 2>/dev/null || true)
            started=$(awk -F= '$1 == "OSCAR_SANDBOX_STARTED_EPOCH_SEC" { print $2; exit }' <<<"$env_dump" | tr -d '\r')
            ttl=$(awk -F= '$1 == "OSCAR_SANDBOX_TTL_MINUTES" { print $2; exit }' <<<"$env_dump" | tr -d '\r')
            if [[ $started =~ ^[0-9]+$ && $ttl =~ ^[0-9]+$ ]] && ((started > 0 && ttl > 0)); then
                printf '%s' "$((started + ttl * 60))"
                return 0
            fi
        fi
    fi
    return 1
}

cancel_expiry_timer() {
    # Never stop oscar-sandbox-expiry.service from inside itself: systemd sends
    # SIGTERM to the running stop script before docker compose down can execute.
    if is_running_in_expiry_unit; then
        return 0
    fi
    if [[ ${EUID:-$(id -u)} -eq 0 || ${OSCAR_SANDBOX_ALLOW_NONROOT:-0} == 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password stop oscar-sandbox-expiry.timer oscar-sandbox-expiry.service >/dev/null 2>&1 || true
        systemctl --no-ask-password reset-failed oscar-sandbox-expiry.timer oscar-sandbox-expiry.service >/dev/null 2>&1 || true
    fi
}

schedule_expiry_timer() {
    local ttl_minutes=$1
    local target_expiry_epoch=${2:-}
    cancel_expiry_timer
    if [[ ${EUID:-$(id -u)} -eq 0 ]] && command -v systemd-run >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        local delay_sec=$((ttl_minutes * 60))
        if [[ $target_expiry_epoch =~ ^[0-9]+$ ]]; then
            local now_sec
            now_sec=$(sandbox_now_epoch)
            delay_sec=$((target_expiry_epoch - now_sec))
            ((delay_sec < 1)) && delay_sec=1
        fi
        systemd-run --no-ask-password --quiet --collect \
            --unit=oscar-sandbox-expiry \
            --on-active="${delay_sec}s" \
            --setenv=OSCAR_SANDBOX_EXPIRY_TRIGGERED=1 \
            /bin/bash "$script_dir/oscar-sandbox.sh" stop >/dev/null 2>&1 || true
    fi
}

enforce_expiry_if_due() {
    is_sandbox_running || return 1
    local exp_epoch now_epoch
    exp_epoch=$(sandbox_expiry_epoch || true)
    [[ $exp_epoch =~ ^[0-9]+$ ]] || return 1
    now_epoch=$(sandbox_now_epoch)
    if ((now_epoch >= exp_epoch)); then
        do_stop "Training Sandbox auto-shutdown TTL expired; ephemeral volumes flushed." >/dev/null 2>&1 || true
        return 0
    fi
    return 1
}

prepare_sandbox_secrets_and_tls() {
    local explicit_password=${1:-}
    install -d -m 0700 "$runtime_dir" "$runtime_dir/secrets" "$runtime_dir/tls"

    openssl rand -hex 24 >"$runtime_dir/secrets/oscar-db-password.txt"
    openssl rand -hex 24 >"$runtime_dir/secrets/postgres-bootstrap-password.txt"
    chmod 0400 "$runtime_dir/secrets/oscar-db-password.txt" "$runtime_dir/secrets/postgres-bootstrap-password.txt"

    printed_sandbox_password=""
    if [[ -n $explicit_password ]]; then
        printf '%s\n' "$explicit_password" >"$runtime_dir/secrets/oscar-admin-password.txt"
        printed_sandbox_password="(custom --admin-password supplied)"
    else
        local extracted_hash="" ver_probe
        ver_probe=$(oscar_version)
        if docker volume inspect "$prod_state_volume" >/dev/null 2>&1; then
            extracted_hash=$(docker run --rm -v "${prod_state_volume}:/prod:ro" --user root --entrypoint /bin/sh "oscar:${ver_probe}" \
                -c 'if [ -f /prod/config.json ]; then awk '\''/\042objClass\042:[ \t]*\042org\.sensorhub\.impl\.security\.BasicSecurityRealmConfig\042/ { f=1 } f && /\042password\042:[ \t]*\042/ { sub(/^.*\042password\042:[ \t]*\042/, ""); sub(/\042.*$/, ""); if ($0 != "" && $0 != "__INITIAL_ADMIN_PASSWORD__") { print; exit } }'\'' /prod/config.json; fi' 2>/dev/null || true)
        fi
        if [[ -n $extracted_hash ]]; then
            printf '# PBKDF2_PREENCODED:%s\n' "$extracted_hash" >"$runtime_dir/secrets/oscar-admin-password.txt"
            printed_sandbox_password="(same credentials & Passkeys as your operational OSCAR site)"
        else
            local gen_pw
            gen_pw="Sandbox-$(openssl rand -hex 6)"
            printf '%s\n' "$gen_pw" >"$runtime_dir/secrets/oscar-admin-password.txt"
            printed_sandbox_password="admin / ${gen_pw}"
        fi
    fi
    if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
        chown 10001:10001 "$runtime_dir/secrets/oscar-admin-password.txt"
        chmod 0400 "$runtime_dir/secrets/oscar-admin-password.txt"
    else
        chmod 0444 "$runtime_dir/secrets/oscar-admin-password.txt"
    fi
    chmod 0444 "$runtime_dir/secrets/oscar-db-password.txt" "$runtime_dir/secrets/postgres-bootstrap-password.txt"

    # H-9: NEVER copy production tls/server.key into the disposable runtime dir.
    # When operational tls/server.crt + tls/server.key exist, sandbox_compose()
    # mounts them read-only directly into the unprivileged Nginx gateway container
    # so browsers trust :8444 under the portal's HSTS policy without duplicating
    # key material. Only generate an ephemeral self-signed fallback when absent.
    if [[ -f "$script_dir/tls/server.crt" && ! -L "$script_dir/tls/server.crt" && -s "$script_dir/tls/server.crt" &&
          -f "$script_dir/tls/server.key" && ! -L "$script_dir/tls/server.key" && -s "$script_dir/tls/server.key" ]]; then
        return 0
    fi
    local host_cn san_list ver_tls
    host_cn=$(env_value OSCAR_HOSTNAME "$(hostname -f 2>/dev/null || hostname || echo localhost)")
    host_cn=$(printf '%s' "$host_cn" | tr -cd 'A-Za-z0-9._:-')
    [[ -n $host_cn ]] || host_cn="localhost"
    if [[ $host_cn =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || $host_cn == *:* ]]; then
        san_list="IP:${host_cn},DNS:localhost,IP:127.0.0.1"
    else
        san_list="DNS:${host_cn},DNS:localhost,IP:127.0.0.1"
    fi
    if command -v openssl >/dev/null 2>&1; then
        openssl req -x509 -newkey rsa:2048 -sha256 -days 7 -nodes \
            -subj "/CN=${host_cn}" \
            -addext "subjectAltName=${san_list}" \
            -keyout "$runtime_dir/tls/private-key.pem" \
            -out "$runtime_dir/tls/certificate.pem" >/dev/null 2>&1
    else
        ver_tls=$(oscar_version)
        docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
            --tmpfs /tmp:rw,noexec,nosuid,nodev --workdir / --user 0:0 \
            -v "$runtime_dir/tls:/out" --entrypoint openssl "oscar:${ver_tls}" \
            req -x509 -newkey rsa:2048 -sha256 -days 7 -nodes \
            -subj "/CN=${host_cn}" \
            -addext "subjectAltName=${san_list}" \
            -keyout /out/private-key.pem \
            -out /out/certificate.pem >/dev/null 2>&1
    fi
    chmod 0444 "$runtime_dir/tls/certificate.pem" "$runtime_dir/tls/private-key.pem"
}

seed_identities_one_way() {
    local ver
    ver=$(oscar_version)
    docker run --rm -v oscar_sandbox_state:/sb --user root --entrypoint /bin/sh "oscar:${ver}" \
        -c 'chown 10001:10001 /sb && chmod 0700 /sb' >/dev/null
    if ! docker volume inspect "$prod_state_volume" >/dev/null 2>&1; then
        return 0
    fi
    docker run --rm -v "${prod_state_volume}:/prod:ro" -v oscar_sandbox_state:/sb --user root --entrypoint /bin/sh "oscar:${ver}" \
        -c 'set -eu; chown 10001:10001 /sb && chmod 0700 /sb && install -d -m 0700 -o 10001 -g 10001 /sb/.moduledata && if [ -f /prod/.moduledata/oscar-identity.json ]; then cp -f /prod/.moduledata/oscar-identity.json /sb/.moduledata/oscar-identity.json && chown 10001:10001 /sb/.moduledata/oscar-identity.json && chmod 0600 /sb/.moduledata/oscar-identity.json; fi && if [ -f /prod/config.json ]; then java -classpath "/opt/oscar/lib/*" com.botts.impl.service.oscar.sandbox.SandboxAuthConfigSeeder extract /prod/config.json /sb/.moduledata/sandbox-auth-seed.json >/dev/null && chown 10001:10001 /sb/.moduledata/sandbox-auth-seed.json && chmod 0600 /sb/.moduledata/sandbox-auth-seed.json; fi' >/dev/null
}

do_stop() {
    local stop_msg=${1:-"Training Sandbox stopped and ephemeral volumes flushed."}
    cancel_expiry_timer
    if [[ -d $runtime_dir ]] && command -v docker >/dev/null 2>&1; then
        sandbox_compose down -v --remove-orphans >/dev/null 2>&1 || true
    fi
    if command -v docker >/dev/null 2>&1; then
        docker ps -aq --filter "label=com.docker.compose.project=${sandbox_project}" | xargs -r docker rm -f >/dev/null 2>&1 || true
        docker volume rm -f oscar_sandbox_state oscar_sandbox_pg >/dev/null 2>&1 || true
        docker network rm "${sandbox_project}_sandbox_frontend" "${sandbox_project}_sandbox_database" >/dev/null 2>&1 || true
    fi
    chmod -R u+w "$runtime_dir" 2>/dev/null || true
    rm -rf -- "$runtime_dir"
    write_bridge_status "" "stop" "COMPLETED" "$stop_msg"
}

do_start() {
    local port=8444 ttl=120 track="operator" admin_pw="" allow_low_mem=false
    while (($#)); do
        case "$1" in
            --port) port=${2:?Missing value for --port}; shift 2 ;;
            --ttl-minutes) ttl=${2:?Missing value for --ttl-minutes}; shift 2 ;;
            --track) track=${2:?Missing value for --track}; shift 2 ;;
            --admin-password) admin_pw=${2:?Missing value for --admin-password}; shift 2 ;;
            --allow-low-memory) allow_low_mem=true; shift ;;
            *) fail "Unknown sandbox start option: $1" ;;
        esac
    done

    [[ $port =~ ^[0-9]+$ ]] && ((port >= 1024 && port <= 65535 && port != 8443 && port != 443)) || \
        fail "Sandbox HTTPS port must be between 1024 and 65535 (excluding 443 and 8443)."
    [[ $ttl =~ ^[0-9]+$ ]] && ((ttl >= 5 && ttl <= 1440)) || \
        fail "Sandbox --ttl-minutes must be between 5 and 1440."

    local prod_port
    prod_port=$(env_value OSCAR_HTTPS_PORT '443')
    [[ $port != "$prod_port" ]] || fail "Sandbox port ($port) must not match operational OSCAR_HTTPS_PORT ($prod_port)."

    local mem_avail_mib zfs_arc_mib avail_mib
    mem_avail_mib=$(meminfo_available_ram_mib)
    zfs_arc_mib=$(zfs_arc_reclaimable_mib)
    avail_mib=$((mem_avail_mib + zfs_arc_mib))
    if ((zfs_arc_mib > 0)); then
        printf 'Training Sandbox memory check: %s MiB effective available (%s MiB MemAvailable + %s MiB reclaimable OpenZFS ARC).\n' \
            "$avail_mib" "$mem_avail_mib" "$zfs_arc_mib"
    fi
    if ! $allow_low_mem && ((avail_mib < min_avail_ram_mib)); then
        if ((zfs_arc_mib > 0)); then
            fail "Insufficient free memory for Training Sandbox (${avail_mib} MiB effective available: ${mem_avail_mib} MiB MemAvailable + ${zfs_arc_mib} MiB reclaimable OpenZFS ARC; >= ${min_avail_ram_mib} MiB required so operational OSCAR is never starved). Pass --allow-low-memory on lab VMs to override."
        fi
        fail "Insufficient free memory for Training Sandbox (${avail_mib} MiB available; >= ${min_avail_ram_mib} MiB required so operational OSCAR is never starved). Pass --allow-low-memory on lab VMs to override."
    fi

    local ver
    ver=$(oscar_version)
    docker image inspect "oscar:${ver}" >/dev/null 2>&1 || \
        fail "Docker image oscar:${ver} is not loaded yet. Run 'sudo bash oscar.sh init' or load offline images first."
    docker image inspect "oscar-postgis:${ver}" >/dev/null 2>&1 || \
        fail "Docker image oscar-postgis:${ver} is not loaded yet."

    do_stop >/dev/null 2>&1 || true
    prepare_sandbox_secrets_and_tls "$admin_pw"

    local now_epoch exp_epoch exp_iso
    now_epoch=$(sandbox_now_epoch)
    exp_epoch=$((now_epoch + ttl * 60))
    exp_iso=$(date -u -d "@${exp_epoch}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '')
    cat >"$runtime_dir/sandbox.meta" <<EOF
HTTPS_PORT=$port
TTL_MINUTES=$ttl
STARTED_EPOCH=$now_epoch
EXPIRES_EPOCH=$exp_epoch
EXPIRES_AT=$exp_iso
INITIAL_TRACK=$track
EOF
    chmod 0600 "$runtime_dir/sandbox.meta"

    docker volume create oscar_sandbox_state >/dev/null
    docker volume create oscar_sandbox_pg >/dev/null
    docker run --rm -v oscar_sandbox_state:/sb --user root --entrypoint /bin/sh "oscar:${ver}" \
        -c 'chown 10001:10001 /sb && chmod 0700 /sb' >/dev/null
    if [[ -z $admin_pw ]]; then
        seed_identities_one_way
    fi

    OSCAR_SANDBOX_PORT="$port" \
    OSCAR_SANDBOX_TTL_MINUTES="$ttl" \
    OSCAR_SANDBOX_STARTED_EPOCH_SEC="$now_epoch" \
    OSCAR_SANDBOX_INITIAL_TRACK="$track" \
    sandbox_compose up --detach --no-build --pull never --wait --wait-timeout 180

    schedule_expiry_timer "$ttl" "$exp_epoch"
    write_bridge_status "" "start" "COMPLETED" "Training Sandbox active on port ${port}"

    local host_display oct_domain="" oct_sandbox_url="" remote_line=""
    host_display=$(env_value OSCAR_HOSTNAME "$(hostname -I 2>/dev/null | awk '{print $1}' || echo localhost)")
    [[ -n $host_display ]] || host_display="localhost"
    resolve_remote_sandbox_info
    if [[ -n $oct_sandbox_url ]]; then
        remote_line=$'\n'"  Remote Tunnel:    ${oct_sandbox_url} (Let's Encrypt + Passkeys)"
    fi
    cat <<EOF

========================================================================
OSCAR ${ver} — Hands-On Training Sandbox & Guided Academy ACTIVE
========================================================================
  Sandbox URL:      https://${host_display}:${port}${remote_line}
  Credentials:      ${printed_sandbox_password}
  Initial Track:    ${track} (switchable in-UI: Operator / Supervisor / Admin)
  Auto-Flush TTL:   ${ttl} minutes (${exp_iso:-auto})
  Isolation:        ZERO mounts to oscar_postgres_data, oscar_oscar_state,
                    or Parquet archive (archive.enabled = false)
  Stop & Flush:     sudo bash oscar.sh sandbox stop
  Extend Session:   sudo bash oscar.sh sandbox extend --minutes 120
========================================================================
EOF
}

do_extend() {
    local add_minutes=120
    while (($#)); do
        case "$1" in
            --minutes)
                (($# >= 2)) || fail 'Missing value for --minutes'
                add_minutes=$2
                shift 2
                ;;
            *)
                fail "Unknown sandbox extend argument: $1"
                ;;
        esac
    done
    [[ $add_minutes =~ ^[0-9]+$ ]] && ((add_minutes >= 15 && add_minutes <= 240)) || \
        fail 'Extend duration must be between 15 and 240 minutes.'
    is_sandbox_running || fail 'Training Sandbox is not currently running.'

    local now_epoch cur_exp base_exp new_exp max_exp started_epoch port track new_ttl new_exp_iso rem_min
    now_epoch=$(sandbox_now_epoch)
    cur_exp=$(sandbox_expiry_epoch || printf '%s' "$now_epoch")
    base_exp=$cur_exp
    ((base_exp < now_epoch)) && base_exp=$now_epoch
    new_exp=$((base_exp + add_minutes * 60))
    max_exp=$((now_epoch + 480 * 60))
    ((new_exp > max_exp)) && new_exp=$max_exp

    port=8444
    started_epoch=$now_epoch
    track="operator"
    if [[ -f "$runtime_dir/sandbox.meta" ]]; then
        port=$(env_value HTTPS_PORT 8444 "$runtime_dir/sandbox.meta")
        started_epoch=$(env_value STARTED_EPOCH "$now_epoch" "$runtime_dir/sandbox.meta")
        track=$(env_value INITIAL_TRACK "operator" "$runtime_dir/sandbox.meta")
    fi
    [[ $started_epoch =~ ^[0-9]+$ ]] || started_epoch=$now_epoch
    new_ttl=$(( (new_exp - started_epoch + 59) / 60 ))
    ((new_ttl < 15)) && new_ttl=15
    new_exp_iso=$(date -u -d "@${new_exp}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf '')
    rem_min=$(( (new_exp - now_epoch + 59) / 60 ))
    ((rem_min < 1)) && rem_min=1

    install -d -m 0700 "$runtime_dir"
    local tmp_meta="$runtime_dir/sandbox.meta.tmp.$$"
    cat >"$tmp_meta" <<EOF
HTTPS_PORT=$port
TTL_MINUTES=$new_ttl
STARTED_EPOCH=$started_epoch
EXPIRES_EPOCH=$new_exp
EXPIRES_AT=$new_exp_iso
INITIAL_TRACK=$track
EOF
    chmod 0600 "$tmp_meta"
    mv -f -- "$tmp_meta" "$runtime_dir/sandbox.meta"

    schedule_expiry_timer "$new_ttl" "$new_exp"
    write_bridge_status "" "extend" "COMPLETED" "Extended Training Sandbox session (+${add_minutes} min; ${rem_min} min remaining, expires ${new_exp_iso:-auto}, max 8h cap)."
    printf 'Extended Training Sandbox session: %s minutes remaining (expires %s, max 8h cap).\n' "$rem_min" "${new_exp_iso:-auto}"
}

do_status() {
    local json_mode=false
    [[ ${1:-} == "--json" ]] && json_mode=true
    local running=false port=8444 ttl=120 expires="" oct_domain="" oct_sandbox_url=""
    is_sandbox_running && running=true
    if [[ -f "$runtime_dir/sandbox.meta" ]]; then
        port=$(env_value HTTPS_PORT 8444 "$runtime_dir/sandbox.meta")
        ttl=$(env_value TTL_MINUTES 120 "$runtime_dir/sandbox.meta")
        expires=$(env_value EXPIRES_AT '' "$runtime_dir/sandbox.meta")
    fi
    resolve_remote_sandbox_info
    if $json_mode; then
        printf '{"sandboxRunning":%s,"httpsPort":%s,"ttlMinutes":%s,"expiresAt":"%s","availableRamMib":%s,"remoteSandboxUrl":"%s"}\n' \
            "$running" "$port" "$ttl" "$(json_escape "$expires")" "$(available_ram_mib)" "$(json_escape "$oct_sandbox_url")"
        return 0
    fi
    if $running; then
        printf 'Training Sandbox: RUNNING on HTTPS port %s (TTL: %sm, expires: %s)\n' "$port" "$ttl" "${expires:-n/a}"
        if [[ -n $oct_sandbox_url ]]; then
            printf 'Remote Sandbox URL: %s\n' "$oct_sandbox_url"
        fi
        docker ps --filter "label=com.docker.compose.project=${sandbox_project}" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
    else
        printf 'Training Sandbox: STOPPED (0 sandbox containers, 0 sandbox volumes)\n'
    fi
}

enable_ui_bridge() {
    require_root
    command -v systemctl >/dev/null 2>&1 || fail 'systemd is required for enable-ui-bridge.'
    rm -f -- /etc/oscar-sandbox-bridge.disabled
    local ctrl_dir
    ctrl_dir=$(resolve_control_dir || true)
    if [[ -n $ctrl_dir ]]; then
        sandbox_bridge_helper ensure-dir "$ctrl_dir"
    fi
    cat >"$systemd_dir/oscar-sandbox-agent.service" <<EOF
[Unit]
Description=OSCAR Training Sandbox Host Control Bridge
After=docker.service

[Service]
Type=oneshot
TimeoutStartSec=600
ExecStart=/bin/bash "$script_dir/oscar-sandbox.sh" poll-bridge
EOF
    if [[ -n $ctrl_dir ]]; then
        local sb_req_path=""
        if [[ $ctrl_dir == *"/${prod_state_volume}/_data/.moduledata/sandbox-control" ]]; then
            local vol_root="${ctrl_dir%/${prod_state_volume}/_data/.moduledata/sandbox-control}"
            sb_req_path="${vol_root}/${sandbox_state_volume}/_data/.moduledata/sandbox-control/request.json"
        fi
        {
            cat <<EOF
[Unit]
Description=Watch OSCAR Training Sandbox UI Launch Queue

[Path]
PathExists=$ctrl_dir/request.json
PathChanged=$ctrl_dir/request.json
EOF
            if [[ -n $sb_req_path ]]; then
                cat <<EOF
PathExists=$sb_req_path
PathChanged=$sb_req_path
EOF
            fi
            cat <<'EOF'
Unit=oscar-sandbox-agent.service

[Install]
WantedBy=multi-user.target
EOF
        } >"$systemd_dir/oscar-sandbox-agent.path"
    fi
    cat >"$systemd_dir/oscar-sandbox-agent.timer" <<EOF
[Unit]
Description=Refresh OSCAR Training Sandbox UI Host Status

[Timer]
OnBootSec=15s
OnUnitActiveSec=30s
AccuracySec=2s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    if [[ -n $ctrl_dir ]]; then
        systemctl enable --now oscar-sandbox-agent.path >/dev/null 2>&1 || true
    fi
    systemctl enable --now oscar-sandbox-agent.timer
    write_bridge_status "" "enable-ui-bridge" "COMPLETED" "1-click Guided Walkthrough & Help (?) browser launch enabled."
    printf 'Enabled 1-click Training Sandbox launch in Guided Walkthrough & Help (?).\n'
}

install_agent() {
    require_root
    local bridge_pref
    bridge_pref=$(env_value OSCAR_SANDBOX_UI_BRIDGE 'enabled')
    if [[ -f /etc/oscar-sandbox-bridge.disabled || ${bridge_pref,,} == "disabled" || ${OSCAR_SANDBOX_SKIP_SYSTEMD:-0} == "1" ]]; then
        write_bridge_status || true
        return 0
    fi
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        enable_ui_bridge >/dev/null 2>&1 || true
    else
        write_bridge_status || true
    fi
}

disable_ui_bridge() {
    require_root
    touch /etc/oscar-sandbox-bridge.disabled 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now oscar-sandbox-agent.path oscar-sandbox-agent.timer oscar-sandbox-agent.service >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-sandbox-agent.path" "$systemd_dir/oscar-sandbox-agent.timer" "$systemd_dir/oscar-sandbox-agent.service"
        systemctl daemon-reload || true
    fi
    write_bridge_status "" "disable-ui-bridge" "COMPLETED" "Browser UI bridge disabled."
    printf 'Disabled Training Sandbox browser UI bridge.\n'
}

poll_bridge() {
    local ctrl_dir sandbox_ctrl_dir="" rc=0
    ctrl_dir=$(resolve_control_dir) || rc=$?
    if ((rc == 2)); then
        return 1
    fi
    if is_sandbox_running; then
        sandbox_ctrl_dir=$(resolve_sandbox_control_dir || true)
    fi
    [[ -n $ctrl_dir || -n $sandbox_ctrl_dir ]] || return 0
    local lock_dir lock_file
    lock_dir=$(sandbox_lock_dir)
    if [[ ${EUID:-$(id -u)} -eq 0 && $lock_dir == /run/oscar/* ]]; then
        install -d -m 0700 /run/oscar
    fi
    install -d -m 0700 "$lock_dir"
    lock_file="$lock_dir/.active-job.lock"

    local raw="" req_source="prod" pop_rc=2
    if [[ -n $ctrl_dir ]]; then
        pop_rc=0
        raw=$(sandbox_bridge_helper pop-request "$ctrl_dir" request.json 2>/dev/null) || pop_rc=$?
        if ((pop_rc == 0)); then
            req_source="prod"
        elif ((pop_rc != 2)); then
            write_bridge_status "" "poll-bridge" "FAILED" "Rejected unsafe or symlinked sandbox request."
            return 0
        fi
    fi
    if ((pop_rc == 2)) && [[ -n $sandbox_ctrl_dir && "$sandbox_ctrl_dir" != "$ctrl_dir" ]]; then
        pop_rc=0
        raw=$(sandbox_bridge_helper pop-request "$sandbox_ctrl_dir" request.json 2>/dev/null) || pop_rc=$?
        if ((pop_rc == 0)); then
            req_source="sandbox"
        elif ((pop_rc != 2)); then
            write_bridge_status "" "poll-bridge" "FAILED" "Rejected unsafe or symlinked sandbox request."
            return 0
        fi
    fi

    if ((pop_rc == 2)); then
        if [[ -f $lock_file ]]; then
            local lock_age=$(( $(date +%s) - $(stat -c %Y "$lock_file" 2>/dev/null || echo 0) ))
            if (( lock_age >= 0 && lock_age < 180 )); then
                return 0
            fi
            rm -f -- "$lock_file"
        fi
        if ! enforce_expiry_if_due; then
            write_bridge_status
        fi
        return 0
    fi
    : >"$lock_file"
    chmod 0600 "$lock_file"

    local req_id="" action="" port="" ttl="" extend_min="" parsed_fields=""
    if ! parsed_fields=$(printf '%s' "$raw" | python3 -c '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, dict):
    raise SystemExit(1)
def s(k):
    v = data.get(k, "")
    return str(v).replace("\n", "").replace("\r", "") if isinstance(v, (str, int, float)) else ""
def n(k, default):
    v = data.get(k, default)
    return str(v) if isinstance(v, int) and not isinstance(v, bool) else str(default)
print(s("requestId"))
print(s("action"))
print(n("httpsPort", 8444))
print(n("ttlMinutes", 120))
print(n("extendMinutes", 120))
'); then
        rm -f -- "$lock_file"
        write_bridge_status "" "poll-bridge" "FAILED" "Rejected malformed JSON sandbox request."
        return 0
    fi
    {
        IFS= read -r req_id
        IFS= read -r action
        IFS= read -r port
        IFS= read -r ttl
        IFS= read -r extend_min
    } <<<"$parsed_fields"
    [[ $port =~ ^[0-9]+$ ]] || port=8444
    [[ $ttl =~ ^[0-9]+$ ]] || ttl=120
    [[ $extend_min =~ ^[0-9]+$ ]] || extend_min=120

    # Strict isolation: requests from inside the sandbox volume may ONLY extend or refresh status.
    if [[ $req_source == "sandbox" && $action != "extend" && $action != "refresh-status" ]]; then
        rm -f -- "$lock_file"
        write_bridge_status "$req_id" "$action" "FAILED" "Action '${action}' is not permitted from inside the Training Sandbox."
        return 0
    fi

    write_bridge_status "$req_id" "$action" "RUNNING" "Executing sandbox '${action}'..."
    case "$action" in
        start)
            if is_sandbox_running && ! enforce_expiry_if_due; then
                rm -f -- "$lock_file"
                write_bridge_status "$req_id" "start" "COMPLETED" "Training Sandbox already running on port ${port}."
            elif do_start --port "$port" --ttl-minutes "$ttl" >/dev/null 2>&1; then
                rm -f -- "$lock_file"
                write_bridge_status "$req_id" "start" "COMPLETED" "Training Sandbox ready on port ${port}."
            else
                rm -f -- "$lock_file"
                write_bridge_status "$req_id" "start" "FAILED" "Sandbox start failed; check host RAM or run sudo bash oscar.sh sandbox start."
            fi
            ;;
        extend)
            if do_extend --minutes "$extend_min" >/dev/null 2>&1; then
                local new_exp_iso new_rem_min new_exp_ep now_ep
                new_exp_iso=$(env_value EXPIRES_AT '' "$runtime_dir/sandbox.meta")
                new_exp_ep=$(sandbox_expiry_epoch || echo 0)
                now_ep=$(sandbox_now_epoch)
                new_rem_min=$(( (new_exp_ep - now_ep + 59) / 60 ))
                ((new_rem_min < 1)) && new_rem_min=1
                rm -f -- "$lock_file"
                write_bridge_status "$req_id" "extend" "COMPLETED" "Extended Training Sandbox session (+${extend_min} min; ${new_rem_min} min remaining, expires ${new_exp_iso:-auto}, max 8h cap)."
            else
                rm -f -- "$lock_file"
                write_bridge_status "$req_id" "extend" "FAILED" "Could not extend Training Sandbox; ensure the sandbox is running."
            fi
            ;;
        reset)
            if do_start --port "$port" --ttl-minutes "$ttl" >/dev/null 2>&1; then
                rm -f -- "$lock_file"
                write_bridge_status "$req_id" "reset" "COMPLETED" "Training Sandbox reset and ready on port ${port}."
            else
                rm -f -- "$lock_file"
                write_bridge_status "$req_id" "reset" "FAILED" "Sandbox reset failed; check host RAM or run sudo bash oscar.sh sandbox reset."
            fi
            ;;
        stop)
            do_stop >/dev/null 2>&1 || true
            rm -f -- "$lock_file"
            write_bridge_status "$req_id" "stop" "COMPLETED" "Training Sandbox stopped and flushed."
            ;;
        *)
            rm -f -- "$lock_file"
            write_bridge_status "$req_id" "$action" "COMPLETED" "Refreshed status."
            ;;
    esac
}

usage() {
    cat <<'EOF'
Usage:
  sudo bash oscar.sh sandbox start [--port 8444] [--ttl-minutes 120] [--track operator|supervisor|administrator] [--admin-password PASS]
  sudo bash oscar.sh sandbox extend [--minutes 120]
  sudo bash oscar.sh sandbox stop
  sudo bash oscar.sh sandbox reset [--port 8444] [--ttl-minutes 120] [--track operator|supervisor|administrator]
  sudo bash oscar.sh sandbox status [--json]
  sudo bash oscar.sh sandbox enable-ui-bridge | disable-ui-bridge
EOF
}

subcmd=${1:-help}
if (($#)); then shift; fi

case "$subcmd" in
    start)
        require_root
        do_start "$@"
        ;;
    extend)
        require_root
        do_extend "$@"
        ;;
    stop)
        require_root
        do_stop
        printf 'OSCAR Training Sandbox stopped and all ephemeral practice volumes were completely flushed.\n'
        ;;
    reset)
        require_root
        do_start "$@"
        ;;
    status)
        do_status "$@"
        ;;
    enable-ui-bridge)
        enable_ui_bridge
        ;;
    install-agent)
        install_agent
        ;;
    disable-ui-bridge)
        disable_ui_bridge
        ;;
    poll-bridge)
        require_root
        poll_bridge
        ;;
    help|--help|-h)
        usage
        ;;
    *)
        usage >&2
        fail "Unknown sandbox subcommand: $subcmd"
        ;;
esac
