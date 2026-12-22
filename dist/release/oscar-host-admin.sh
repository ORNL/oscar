#!/usr/bin/env bash
# OSCAR Detached Host-Agent Admin Bridge (Ubuntu 24.04 / 26.04 LTS)
#
# Executes strictly allowlisted, schema-validated day-to-day host administration
# tasks requested by OSCAR Administrator users over the volume-backed bridge
# directory (/var/lib/oscar/.moduledata/host-admin-control) with ZERO container
# daemon socket inside any container and ZERO arbitrary shell execution.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
[[ ! -L $script_path ]] || { printf 'ERROR: Refusing to execute symlinked script: %s\n' "$script_path" >&2; exit 1; }
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -P -- "$script_parent" && pwd -P)

prod_state_volume=${OSCAR_STATE_VOLUME:-oscar_oscar_state}
systemd_dir=${OSCAR_HOST_ADMIN_SYSTEMD_DIR:-/etc/systemd/system}
skip_systemd=${OSCAR_HOST_ADMIN_SKIP_SYSTEMD:-0}

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

require_root() {
    if [[ ${OSCAR_HOST_ADMIN_ALLOW_NONROOT:-0} == 1 ]]; then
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
    if [[ -n ${OSCAR_HOST_ADMIN_CONTROL_DIR:-} ]]; then
        printf '%s' "$OSCAR_HOST_ADMIN_CONTROL_DIR"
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
        ipc_ctrl="$ipc_root/host-admin-control"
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
        if [[ -n $mp && -d $mp && ! -L $mp && -f "$mp/config.json" ]]; then
            printf '%s/.moduledata/host-admin-control' "$mp"
            return 0
        fi
    fi
    return 1
}

resolve_lock_file() {
    if [[ -n ${OSCAR_HOST_ADMIN_LOCK_FILE:-} ]]; then
        printf '%s' "$OSCAR_HOST_ADMIN_LOCK_FILE"
    elif [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        printf '/run/oscar/host-admin.lock'
    else
        printf '%s/oscar-host-admin-%s.lock' "${TMPDIR:-/tmp}" "${EUID:-$(id -u)}"
    fi
}

is_systemd_timer_active() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password is-active --quiet oscar-host-admin-agent.timer 2>/dev/null
        return $?
    fi
    return 1
}

run_bridge_engine() {
    local op=$1 ctrl_dir=$2 agent_active=${3:-true}
    local ver
    ver=$(oscar_version)
    python3 - "$op" "$ctrl_dir" "$script_dir" "$ver" "$agent_active" <<'PY'
import errno
import json
import os
import platform
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from datetime import datetime, timezone

OP = sys.argv[1]
CTRL_DIR = sys.argv[2]
SCRIPT_DIR = sys.argv[3]
OSCAR_VERSION = sys.argv[4]
AGENT_ACTIVE = sys.argv[5].lower() == "true"

CONTAINER_UID = 10001
CONTAINER_GID = 10001
MAX_REQUEST_BYTES = 65536
MAX_SECRET_KEY_BYTES = 4096
MAX_OUTPUT_BYTES = 131072
MAX_RECENT_TASKS = 20
MAX_RETAINED_RESULTS = 50
STALE_SECRET_AGE_SECONDS = 300

SUPPORTED_ACTIONS = [
    "ups-status",
    "ups-configure",
    "ups-disable",
    "ups-dry-run",
    "tls-refresh",
    "archive-status",
    "archive-verify",
    "archive-hold-list",
    "archive-hold-create",
    "archive-hold-release",
    "host-check",
    "host-health-refresh",
    "container-logs",
    "discover-devices",
    "remote-access-status",
    "remote-access-enroll",
    "rpm-proxy-status",
    "rpm-proxy-restart",
    "rpm-proxy-stop",
    "os-patch-check",
    "os-patch-apply",
    "os-patch-export-manifest",
]
SUPPORTED_ACTION_SET = frozenset(SUPPORTED_ACTIONS)

HOST_CLI_ONLY_ACTIONS = frozenset([
    "init",
    "prepare-host",
    "create-autoinstall-usb",
    "firstboot-wizard",
    "wizard",
    "reset-admin-password",
    "identify-nics",
    "stage-site-network",
    "apply-site-network",
    "rollback-network",
    "stop",
    "restore",
    "usb-backup",
    "continual-backup",
    "archive-purge",
    "archive-dry-run",
    "ups-shutdown",
])

UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
REQUEST_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
UPS_DRIVERS = frozenset(["auto", "nut", "apcupsd", "sysfs", "win32"])
UPS_NAME_RE = re.compile(r"^[A-Za-z0-9._:@/-]{1,64}$")
SAN_RE = re.compile(r"^[A-Za-z0-9._:-]{1,253}$")
STORE_KEY_RE = re.compile(r"^[A-Za-z0-9._:-]{1,128}$")
IFACE_RE = re.compile(r"^[A-Za-z0-9._:-]{1,32}$")
DOMAIN_RE = re.compile(r"^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$")
SERVICE_SLUG_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
LOGIN_URL_RE = re.compile(r"^https://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/%-]*)?$")
AUDIT_USER_RE = re.compile(r"^[A-Za-z0-9_.@-]{1,128}$")
LOG_SERVICES = frozenset(["oscar", "postgres", "gateway"])
FORBIDDEN_REASON_CHARS = set("`$;|&<>\\'\"!*?{}[]~")

REDACT_PRIVATE_KEY_BLOCK_RE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"
)
REDACT_PRIVATE_KEY_OPEN_RE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*$"
)
REDACT_BEARER_RE = re.compile(
    r"(?i)(\bAuthorization\s*:\s*Bearer\s+|\bBearer\s+)[^\s\"',;\]})]+"
)
REDACT_BASIC_RE = re.compile(
    r"(?i)(\bAuthorization\s*:\s*Basic\s+|\bBasic\s+)[A-Za-z0-9+/=._:-]+"
)
REDACT_KV_RE = re.compile(
    r"(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|auth[_-]?key|pre[_-]?auth[_-]?key|"
    r"client[_-]?secret|access[_-]?token|refresh[_-]?token|private[_-]?key|pgpassword|"
    r"cookie|set-cookie)\b(\s*[:=]\s*)(?:\"[^\"]*\"|'[^']*'|[^\s,;&\"'\r\n\]})]+)"
)
REDACT_URL_CRED_RE = re.compile(
    r"(?i)((?:https?|rtsp|postgres(?:ql)?)://[^/\s:@]+:)([^@\s/]+)(@)"
)
REDACT_TS_KEY_RE = re.compile(r"\b(?:tskey|hskey)-[A-Za-z0-9_-]{8,}\b")

HOST_CHECK_LINE_RE = re.compile(
    r"^\s*(?:\[\s*(PASS|WARN|FAIL)\s*\]|(PASS|WARN|FAIL)\s*[:|-]?)\s+(.+?)\s*$"
)
HOLD_CREATED_UUID_RE = re.compile(
    r"Retention hold created:\s*([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})"
)


def now_utc() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def normalized_arch() -> str:
    m = platform.machine().lower()
    if m in ("x86_64", "amd64"):
        return "x86_64"
    if m in ("aarch64", "arm64"):
        return "arm64"
    return m or "unknown"


def is_exact_int(val) -> bool:
    return isinstance(val, int) and not isinstance(val, bool)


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


def open_safe_dir(path_str: str, create: bool = False, mode: int = 0o755) -> int:
    anchor, parts = split_anchor(path_str)
    if not os.path.isdir(anchor):
        if create:
            os.makedirs(anchor, mode=0o755, exist_ok=True)
        else:
            raise FileNotFoundError(anchor)
    cur_fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for i, part in enumerate(parts):
            if part in ("", ".", "..") or "/" in part or "\x00" in part:
                raise ValueError(f"Unsafe directory segment: {part}")
            seg_mode = mode if i == len(parts) - 1 else 0o755
            try:
                next_fd = os.open(
                    part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd
                )
            except FileNotFoundError:
                if not create:
                    raise
                try:
                    os.mkdir(part, seg_mode, dir_fd=cur_fd)
                except FileExistsError:
                    pass
                next_fd = os.open(
                    part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd
                )
                os.fchmod(next_fd, seg_mode)
                if os.geteuid() == 0:
                    os.fchown(next_fd, CONTAINER_UID, CONTAINER_GID)
            os.close(cur_fd)
            cur_fd = next_fd
        if create:
            os.fchmod(cur_fd, mode)
            if os.geteuid() == 0:
                os.fchown(cur_fd, CONTAINER_UID, CONTAINER_GID)
        return cur_fd
    except Exception:
        os.close(cur_fd)
        raise


def open_safe_subdir(parent_dfd: int, name: str, create: bool = False, mode: int = 0o755) -> int:
    if not name or "/" in name or "\\" in name or name in (".", "..") or "\x00" in name:
        raise ValueError(f"Unsafe subdir name: {name}")
    try:
        dfd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_dfd)
    except FileNotFoundError:
        if not create:
            raise
        try:
            os.mkdir(name, mode, dir_fd=parent_dfd)
        except FileExistsError:
            pass
        dfd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_dfd)
    if create:
        os.fchmod(dfd, mode)
        if os.geteuid() == 0:
            os.fchown(dfd, CONTAINER_UID, CONTAINER_GID)
    return dfd


def assert_leaf(name: str):
    if not name or "/" in name or "\\" in name or name in (".", "..") or "\x00" in name:
        raise ValueError(f"Unsafe filename: {name}")


def atomic_write_json(dfd: int, filename: str, obj, mode: int = 0o644):
    assert_leaf(filename)
    payload = (json.dumps(obj, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    tmp_name = f".host-tmp-{secrets.token_hex(16)}"
    fd = -1
    try:
        fd = os.open(
            tmp_name,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o600,
            dir_fd=dfd,
        )
        view = memoryview(payload)
        written = 0
        while written < len(payload):
            n = os.write(fd, view[written:])
            if n <= 0:
                raise OSError("Short write")
            written += n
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


def read_regular_file_bytes(dfd: int, filename: str, max_bytes: int):
    assert_leaf(filename)
    fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > max_bytes:
            raise ValueError("Not a bounded regular file")
        chunks = []
        total = 0
        while True:
            chunk = os.read(fd, min(65536, max_bytes + 1 - total))
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise ValueError("File exceeded byte limit")
            chunks.append(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


def shred_and_unlink(dfd: int, filename: str):
    assert_leaf(filename)
    try:
        st = os.lstat(filename, dir_fd=dfd)
        if stat.S_ISREG(st.st_mode) and st.st_size > 0 and st.st_size <= MAX_SECRET_KEY_BYTES:
            try:
                wfd = os.open(filename, os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
                try:
                    os.write(wfd, b"\x00" * st.st_size)
                    os.fsync(wfd)
                finally:
                    os.close(wfd)
            except OSError:
                pass
    except FileNotFoundError:
        return
    except OSError:
        pass
    try:
        os.unlink(filename, dir_fd=dfd)
    except OSError:
        pass


def sweep_stale_secrets(secrets_dfd: int):
    now_ts = time.time()
    try:
        entries = os.listdir(secrets_dfd)
    except OSError:
        return
    for name in entries:
        if name in (".", ".."):
            continue
        try:
            st = os.lstat(name, dir_fd=secrets_dfd)
        except OSError:
            continue
        if stat.S_ISLNK(st.st_mode):
            try:
                os.unlink(name, dir_fd=secrets_dfd)
            except OSError:
                pass
            continue
        if not stat.S_ISREG(st.st_mode):
            continue
        if name.endswith(".key"):
            age = now_ts - st.st_mtime
            if age >= STALE_SECRET_AGE_SECONDS or age < -60:
                shred_and_unlink(secrets_dfd, name)


def pop_request_file(ctrl_dfd: int):
    claimed = f".claimed-{secrets.token_hex(12)}"
    try:
        os.rename("request.json", claimed, src_dir_fd=ctrl_dfd, dst_dir_fd=ctrl_dfd)
    except FileNotFoundError:
        return "NONE", None
    try:
        try:
            data = read_regular_file_bytes(ctrl_dfd, claimed, MAX_REQUEST_BYTES)
            return "OK", data
        except (OSError, ValueError):
            return "UNSAFE", None
    finally:
        try:
            os.unlink(claimed, dir_fd=ctrl_dfd)
        except OSError:
            pass


def consume_secret_key(secrets_dfd: int, request_id: str):
    key_file = f"{request_id}.key"
    try:
        raw = read_regular_file_bytes(secrets_dfd, key_file, MAX_SECRET_KEY_BYTES)
    except FileNotFoundError:
        return None, "Missing ephemeral pre-auth key file."
    except (OSError, ValueError):
        shred_and_unlink(secrets_dfd, key_file)
        return None, "Rejected unsafe, symlinked, or oversized ephemeral pre-auth key file."
    shred_and_unlink(secrets_dfd, key_file)
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return None, "Ephemeral pre-auth key file is not valid UTF-8."
    key_val = re.sub(r"[\r\n\s]", "", text)
    if not key_val:
        return None, "Ephemeral pre-auth key file is empty."
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in key_val):
        return None, "Ephemeral pre-auth key contains control characters."
    return key_val, None


def redact_output(text: str, extra_secrets=None) -> str:
    if not text:
        return ""
    out = text.replace("\r\n", "\n").replace("\r", "\n")
    if extra_secrets:
        for sec in extra_secrets:
            if sec and len(sec) >= 4:
                out = out.replace(sec, "[REDACTED_SECRET]")
    out = REDACT_PRIVATE_KEY_BLOCK_RE.sub("[REDACTED PRIVATE KEY]", out)
    out = REDACT_PRIVATE_KEY_OPEN_RE.sub("[REDACTED PRIVATE KEY]", out)
    out = REDACT_BEARER_RE.sub(r"\1[REDACTED]", out)
    out = REDACT_BASIC_RE.sub(r"\1[REDACTED]", out)
    out = REDACT_KV_RE.sub(r"\1\2[REDACTED]", out)
    out = REDACT_URL_CRED_RE.sub(r"\1[REDACTED]\3", out)
    out = REDACT_TS_KEY_RE.sub("[REDACTED_KEY]", out)
    return cap_utf8_bytes(out, MAX_OUTPUT_BYTES)


def cap_utf8_bytes(text: str, max_bytes: int) -> str:
    encoded = text.encode("utf-8")
    if len(encoded) <= max_bytes:
        return text
    suffix = "\n...[truncated to 128 KiB]"
    suffix_bytes = suffix.encode("utf-8")
    budget = max(0, max_bytes - len(suffix_bytes))
    sliced = encoded[:budget]
    while sliced:
        try:
            return sliced.decode("utf-8") + suffix
        except UnicodeDecodeError:
            sliced = sliced[:-1]
    return suffix[:max_bytes]


def summarize_result(action: str, state: str, exit_code, redacted: str, fallback: str) -> str:
    if fallback:
        return cap_utf8_bytes(fallback.replace("\n", " ").strip(), 300)
    lines = [ln.strip() for ln in redacted.splitlines() if ln.strip()]
    if state == "SUCCEEDED":
        if lines:
            return cap_utf8_bytes(lines[-1], 300)
        return f"Action '{action}' completed successfully."
    if lines:
        for ln in reversed(lines):
            if "ERROR" in ln.upper() or "FAIL" in ln.upper():
                return cap_utf8_bytes(ln, 300)
        return cap_utf8_bytes(lines[-1], 300)
    return f"Action '{action}' failed with exit code {exit_code}."


def task_summary_view(doc: dict) -> dict:
    return {
        "requestId": doc.get("requestId"),
        "action": doc.get("action"),
        "state": doc.get("state"),
        "requestedBy": doc.get("requestedBy"),
        "requestedAtUtc": doc.get("requestedAtUtc"),
        "startedAtUtc": doc.get("startedAtUtc"),
        "completedAtUtc": doc.get("completedAtUtc"),
        "exitCode": doc.get("exitCode"),
        "summary": doc.get("summary"),
    }


def scan_and_prune_results(results_dfd: int, protect_request_id: str = None):
    records = []
    try:
        names = os.listdir(results_dfd)
    except OSError:
        return [], {}
    for name in names:
        if not name.endswith(".json") or name.startswith("."):
            continue
        try:
            st = os.lstat(name, dir_fd=results_dfd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > (MAX_OUTPUT_BYTES + 65536):
                continue
            raw = read_regular_file_bytes(results_dfd, name, MAX_OUTPUT_BYTES + 65536)
            doc = json.loads(raw.decode("utf-8"))
            if not isinstance(doc, dict) or not doc.get("requestId"):
                continue
            sort_ts = (
                str(doc.get("completedAtUtc") or "")
                or str(doc.get("startedAtUtc") or "")
                or str(doc.get("requestedAtUtc") or "")
            )
            records.append((sort_ts, st.st_mtime_ns, name, doc))
        except (OSError, ValueError, json.JSONDecodeError):
            continue

    records.sort(key=lambda item: (item[0], item[1]), reverse=True)

    # Prune results/ to MAX_RETAINED_RESULTS newest .json files.
    if len(records) > MAX_RETAINED_RESULTS:
        for _, _, old_name, old_doc in records[MAX_RETAINED_RESULTS:]:
            if protect_request_id and old_doc.get("requestId") == protect_request_id:
                continue
            try:
                os.unlink(old_name, dir_fd=results_dfd)
            except OSError:
                pass
        records = records[:MAX_RETAINED_RESULTS]

    recent_tasks = [task_summary_view(doc) for _, _, _, doc in records[:MAX_RECENT_TASKS]]
    latest_by_action = {}
    for _, _, _, doc in records:
        act = doc.get("action")
        if isinstance(act, str) and act and act not in latest_by_action:
            latest_by_action[act] = task_summary_view(doc)
    return recent_tasks, latest_by_action


def write_status(
    ctrl_dfd: int,
    results_dfd: int,
    agent_active: bool,
    busy: bool,
    active_request_id,
    active_action,
):
    recent_tasks, latest_by_action = scan_and_prune_results(
        results_dfd, protect_request_id=active_request_id
    )
    status_doc = {
        "schemaVersion": 1,
        "agentActive": bool(agent_active),
        "hostOs": "linux",
        "hostArch": normalized_arch(),
        "oscarVersion": OSCAR_VERSION,
        "lastHeartbeatUtc": now_utc(),
        "busy": bool(busy),
        "activeRequestId": active_request_id,
        "activeAction": active_action,
        "supportedActions": list(SUPPORTED_ACTIONS),
        "recentTasks": recent_tasks,
        "latestByAction": latest_by_action,
    }
    atomic_write_json(ctrl_dfd, "status.json", status_doc, mode=0o644)


def assert_host_script_safe(script_name: str) -> str:
    full = os.path.join(SCRIPT_DIR, script_name)
    if os.path.islink(full) or not os.path.isfile(full):
        raise FileNotFoundError(f"Host script missing or unsafe symlink: {script_name}")
    return full


def check_allowed_keys(params: dict, allowed: set):
    extra = sorted(set(params.keys()) - allowed)
    if extra:
        return f"Unexpected parameter(s): {', '.join(extra)}."
    return None


def require_bool(params: dict, key: str, default: bool = False):
    val = params.get(key, default)
    if val is None:
        return default, None
    if not isinstance(val, bool):
        return False, f"Parameter '{key}' must be a boolean."
    return val, None


def require_int_range(params: dict, key: str, min_val: int, max_val: int, default: int):
    val = params.get(key, default)
    if val is None:
        return default, None
    if not is_exact_int(val) or val < min_val or val > max_val:
        return default, f"Parameter '{key}' must be an integer between {min_val} and {max_val}."
    return val, None


def is_loopback_ups_host(host: str) -> bool:
    h = host.strip().lower()
    if h.startswith("[") and "]" in h:
        h = h[1 : h.index("]")]
    elif h.count(":") == 1:
        h = h.split(":", 1)[0]
    return h in {"localhost", "127.0.0.1", "::1"}


def is_local_ups_target(driver: str, ups_name: str) -> bool:
    if not ups_name:
        return True
    if driver == "apcupsd":
        return is_loopback_ups_host(ups_name)
    if driver in {"nut", "auto"}:
        if "@" in ups_name:
            _, host_part = ups_name.split("@", 1)
            return is_loopback_ups_host(host_part)
        if ":" in ups_name:
            return is_loopback_ups_host(ups_name)
        return True
    return ("@" not in ups_name) and (":" not in ups_name)


def validate_action_params(action: str, params: dict, requested_by: str):
    if params is None:
        params = {}
    if not isinstance(params, dict):
        return None, None, "Request 'params' must be a JSON object."

    if action == "ups-status":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-ups.sh", ["status"])], {}, None

    if action == "ups-configure":
        err = check_allowed_keys(
            params,
            {
                "driver",
                "minBatteryPct",
                "minRuntimeSeconds",
                "autoShutdown",
                "poweroffHost",
                "powerOffHost",
                "upsName",
            },
        )
        if err:
            return None, None, err
        driver = params.get("driver")
        if not isinstance(driver, str) or driver not in UPS_DRIVERS:
            return None, None, "driver must be one of: auto, nut, apcupsd, sysfs, win32."
        min_pct = params.get("minBatteryPct")
        if not is_exact_int(min_pct) or min_pct < 10 or min_pct > 80:
            return None, None, "minBatteryPct must be an integer between 10 and 80."
        min_rt = params.get("minRuntimeSeconds")
        if not is_exact_int(min_rt) or min_rt < 60 or min_rt > 3600:
            return None, None, "minRuntimeSeconds must be an integer between 60 and 3600."
        auto_sd = params.get("autoShutdown")
        if not isinstance(auto_sd, bool):
            return None, None, "autoShutdown must be a boolean."
        has_lower = "poweroffHost" in params
        has_camel = "powerOffHost" in params
        if has_lower and has_camel and params["poweroffHost"] != params["powerOffHost"]:
            return None, None, "Conflicting poweroffHost and powerOffHost values."
        poweroff = params["poweroffHost"] if has_lower else params.get("powerOffHost")
        if not isinstance(poweroff, bool):
            return None, None, "poweroffHost must be a boolean."
        if poweroff:
            return (
                None,
                None,
                "Enabling physical host power-off (poweroffHost=true) is restricted to the host CLI (sudo ./oscar.sh ups configure --poweroff-host true).",
            )
        ups_name = params.get("upsName")
        if ups_name is not None and ups_name != "":
            if (
                not isinstance(ups_name, str)
                or ups_name.startswith("-")
                or not UPS_NAME_RE.fullmatch(ups_name)
            ):
                return None, None, "upsName must match ^[A-Za-z0-9._:@/-]{1,64}$ and not start with '-'."
            if not is_local_ups_target(driver, ups_name):
                return (
                    None,
                    None,
                    "Remote network UPS targets must be configured on the host CLI; the browser bridge accepts local or loopback targets only.",
                )
        else:
            ups_name = ""

        args = [
            "configure",
            "--driver",
            driver,
            "--min-battery-pct",
            str(min_pct),
            "--min-runtime-seconds",
            str(min_rt),
            "--auto-shutdown",
            "true" if auto_sd else "false",
            "--poweroff-host",
            "true" if poweroff else "false",
        ]
        if ups_name:
            args.extend(["--target", ups_name])
        meta = {
            "driver": driver,
            "minBatteryPct": min_pct,
            "minRuntimeSeconds": min_rt,
            "autoShutdown": auto_sd,
            "poweroffHost": poweroff,
            "upsName": ups_name or None,
        }
        return [("script", "oscar-ups.sh", args)], meta, None

    if action == "ups-disable":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-ups.sh", ["configure", "--disable"])], {}, None

    if action == "ups-dry-run":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-ups.sh", ["shutdown", "--dry-run"])], {}, None

    if action == "tls-refresh":
        err = check_allowed_keys(params, {"sanList"})
        if err:
            return None, None, err
        san_list = params.get("sanList")
        validated_sans = []
        if san_list is not None:
            if not isinstance(san_list, list):
                return None, None, "sanList must be an array of DNS/IP strings."
            if len(san_list) > 16:
                return None, None, "sanList must contain at most 16 entries."
            for san in san_list:
                if (
                    not isinstance(san, str)
                    or san.startswith("-")
                    or ".." in san
                    or not SAN_RE.fullmatch(san)
                ):
                    return (
                        None,
                        None,
                        "Each sanList entry must match ^[A-Za-z0-9._:-]{1,253}$ and not start with '-'.",
                    )
                validated_sans.append(san)
        args = ["refresh-tls"]
        for san in validated_sans:
            args.extend(["--tls-san", san])
        return [("script", "oscar-setup.sh", args)], {"sanList": validated_sans}, None

    if action == "archive-status":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-setup.sh", ["archive", "status"])], {}, None

    if action == "archive-verify":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-setup.sh", ["archive", "verify"])], {}, None

    if action == "archive-hold-list":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-setup.sh", ["archive", "hold", "list"])], {}, None

    if action == "archive-hold-create":
        err = check_allowed_keys(params, {"storeKey", "idScope", "generation", "reason"})
        if err:
            return None, None, err
        store_key = params.get("storeKey")
        if (
            not isinstance(store_key, str)
            or store_key.startswith("-")
            or not STORE_KEY_RE.fullmatch(store_key)
        ):
            return None, None, "storeKey must match ^[A-Za-z0-9._:-]{1,128}$ and not start with '-'."
        id_scope = params.get("idScope")
        if not is_exact_int(id_scope) or id_scope < 0 or id_scope > 2147483647:
            return None, None, "idScope must be a non-negative 32-bit integer."
        generation = params.get("generation")
        if not isinstance(generation, str) or not UUID_RE.fullmatch(generation):
            return None, None, "generation must be a valid UUID."
        reason = params.get("reason")
        if (
            not isinstance(reason, str)
            or len(reason) < 1
            or len(reason) > 200
            or not reason.strip()
            or reason.startswith("-")
            or any((not ch.isprintable()) or (ch in FORBIDDEN_REASON_CHARS) for ch in reason)
        ):
            return (
                None,
                None,
                "reason must be 1..200 printable characters without control characters or shell metacharacters.",
            )
        args = [
            "archive",
            "hold",
            "create",
            "--store-key",
            store_key,
            "--id-scope",
            str(id_scope),
            "--generation",
            generation,
            "--reason",
            reason,
        ]
        if requested_by and AUDIT_USER_RE.fullmatch(requested_by):
            args.extend(["--created-by", requested_by])
        meta = {"storeKey": store_key, "idScope": id_scope, "generation": generation}
        return [("script", "oscar-setup.sh", args)], meta, None

    if action == "archive-hold-release":
        err = check_allowed_keys(params, {"holdId"})
        if err:
            return None, None, err
        hold_id = params.get("holdId")
        if not isinstance(hold_id, str) or not UUID_RE.fullmatch(hold_id):
            return None, None, "holdId must be a valid UUID."
        args = ["archive", "hold", "release", "--id", hold_id]
        if requested_by and AUDIT_USER_RE.fullmatch(requested_by):
            args.extend(["--released-by", requested_by])
        return [("script", "oscar-setup.sh", args)], {"holdId": hold_id}, None

    if action == "host-check":
        err = check_allowed_keys(params, {"allowDhcp"})
        if err:
            return None, None, err
        allow_dhcp = params.get("allowDhcp", False)
        if not isinstance(allow_dhcp, bool):
            return None, None, "allowDhcp must be a boolean."
        args = ["host-check"]
        if allow_dhcp:
            args.append("--allow-dhcp")
        return [("script", "oscar-setup.sh", args)], {}, None

    if action == "host-health-refresh":
        err = check_allowed_keys(params, {"ensureInstalled"})
        if err:
            return None, None, err
        ensure_installed = params.get("ensureInstalled", False)
        if not isinstance(ensure_installed, bool):
            return None, None, "ensureInstalled must be a boolean."
        steps = []
        if ensure_installed:
            steps.append(("script", "oscar-host-health.sh", ["install", "--quiet"]))
        steps.append(("script", "oscar-host-health.sh", ["snapshot"]))
        steps.append(("script", "oscar-host-health.sh", ["status"]))
        return steps, {"ensureInstalled": ensure_installed}, None

    if action == "container-logs":
        err = check_allowed_keys(params, {"service", "tail"})
        if err:
            return None, None, err
        service = params.get("service")
        if not isinstance(service, str) or service not in LOG_SERVICES:
            return None, None, "service must be one of: oscar, postgres, gateway."
        tail = params.get("tail", 100)
        if not is_exact_int(tail) or tail < 1 or tail > 200:
            return None, None, "tail must be an integer between 1 and 200."
        return (
            [("compose-logs", service, tail)],
            {"service": service, "tail": tail},
            None,
        )

    if action == "discover-devices":
        err = check_allowed_keys(params, {"interfaceName"})
        if err:
            return None, None, err
        iface = params.get("interfaceName")
        args = ["discover-devices"]
        meta = {}
        if iface is not None and iface != "":
            if (
                not isinstance(iface, str)
                or iface.startswith("-")
                or not IFACE_RE.fullmatch(iface)
            ):
                return (
                    None,
                    None,
                    "interfaceName must match ^[A-Za-z0-9._:-]{1,32}$ and not start with '-'.",
                )
            args.extend(["--interface", iface])
            meta["interfaceName"] = iface
        return [("script", "oscar-setup.sh", args)], meta, None

    if action == "remote-access-status":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-remote-access.sh", ["status"])], {}, None

    if action == "remote-access-enroll":
        err = check_allowed_keys(params, {"domain", "service", "loginUrl"})
        if err:
            return None, None, err
        domain = params.get("domain")
        if not isinstance(domain, str) or not DOMAIN_RE.fullmatch(domain):
            return None, None, "domain must be a valid DNS hostname."
        service = params.get("service")
        if not isinstance(service, str) or not SERVICE_SLUG_RE.fullmatch(service):
            return None, None, "service must be a lowercase DNS slug (1..63 chars)."
        login_url = params.get("loginUrl")
        if login_url is not None and login_url != "":
            if not isinstance(login_url, str) or not LOGIN_URL_RE.fullmatch(login_url):
                return None, None, "loginUrl must be a valid https:// URL."
        else:
            login_url = ""
        meta = {
            "domain": domain,
            "service": service,
            "loginUrl": login_url or f"https://vpn.{domain}",
        }
        return (
            [("remote-access-enroll", domain, service, login_url)],
            meta,
            None,
        )

    if action == "rpm-proxy-status":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-rpm-proxy.sh", ["status"])], {}, None

    if action == "rpm-proxy-restart":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-rpm-proxy.sh", ["restart"])], {}, None

    if action == "rpm-proxy-stop":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-rpm-proxy.sh", ["stop"])], {}, None

    if action == "os-patch-check":
        err = check_allowed_keys(params, {"refreshApt"})
        if err:
            return None, None, err
        refresh_apt, err = require_bool(params, "refreshApt", default=True)
        if err:
            return None, None, err
        args = ["check", "--json"]
        if refresh_apt:
            args.append("--refresh-apt")
        return [("script", "oscar-os-patch.sh", args)], {"refreshApt": refresh_apt}, None

    if action == "os-patch-export-manifest":
        err = check_allowed_keys(params, set())
        if err:
            return None, None, err
        return [("script", "oscar-os-patch.sh", ["export-manifest", "--json"])], {}, None

    if action == "os-patch-apply":
        err = check_allowed_keys(
            params,
            {
                "confirm",
                "includeDocker",
                "includeDockerMajor",
                "rebootIfRequired",
                "ackTpm2RecoveryKey",
                "waitForIdleSeconds",
            },
        )
        if err:
            return None, None, err
        confirm_val = params.get("confirm")
        if confirm_val != "PATCH":
            return None, None, "Parameter 'confirm' must equal 'PATCH'."
        include_docker, err = require_bool(params, "includeDocker", default=True)
        if err:
            return None, None, err
        include_docker_major, err = require_bool(params, "includeDockerMajor", default=False)
        if err:
            return None, None, err
        reboot_if_req, err = require_bool(params, "rebootIfRequired", default=False)
        if err:
            return None, None, err
        ack_tpm2, err = require_bool(params, "ackTpm2RecoveryKey", default=False)
        if err:
            return None, None, err
        wait_secs, err = require_int_range(params, "waitForIdleSeconds", 0, 3600, default=600)
        if err:
            return None, None, err
        args = [
            "apply",
            "--yes",
            "--json",
            "--wait-for-idle-seconds",
            str(wait_secs),
        ]
        if include_docker:
            args.append("--include-docker")
            if include_docker_major:
                args.append("--include-docker-major")
        else:
            args.append("--no-docker")
        if reboot_if_req:
            args.append("--reboot")
        if ack_tpm2:
            args.append("--ack-tpm2-recovery-key")
        meta = {
            "includeDocker": include_docker,
            "includeDockerMajor": include_docker_major,
            "rebootIfRequired": reboot_if_req,
            "ackTpm2RecoveryKey": ack_tpm2,
            "waitForIdleSeconds": wait_secs,
        }
        return [("script", "oscar-os-patch.sh", args)], meta, None

    return None, None, f"Unsupported action: {action}"


def action_timeout_seconds(action: str) -> int:
    override = os.environ.get("OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC", "")
    if override.isdigit() and int(override) > 0:
        return int(override)
    if action == "os-patch-apply":
        return 4200
    if action == "archive-verify":
        return 1800
    if action in ("archive-status", "tls-refresh", "discover-devices", "remote-access-enroll", "os-patch-check"):
        return 300
    return 120


def heartbeat_interval_seconds() -> int:
    override = os.environ.get("OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC", "")
    if override.isdigit() and 1 <= int(override) <= 60:
        return int(override)
    return 10


def clean_subprocess_env():
    env = dict(os.environ)
    for k in ("COMPOSE_FILE", "COMPOSE_PROJECT_NAME", "COMPOSE_ENV_FILES", "COMPOSE_PROFILES"):
        env.pop(k, None)
    return env


def run_process_with_heartbeat(
    argv,
    cwd: str,
    env: dict,
    timeout_sec: int,
    on_heartbeat=None,
    heartbeat_interval: int = 10,
):
    max_capture_bytes = MAX_OUTPUT_BYTES * 4
    proc = subprocess.Popen(
        argv,
        cwd=cwd,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    captured = bytearray()

    def drain_stdout():
        try:
            while True:
                chunk = proc.stdout.read(8192)
                if not chunk:
                    break
                remaining = max_capture_bytes - len(captured)
                if remaining > 0:
                    captured.extend(chunk[:remaining])
        except OSError:
            pass
        finally:
            try:
                proc.stdout.close()
            except OSError:
                pass

    reader = threading.Thread(target=drain_stdout, daemon=True)
    reader.start()

    start_ts = time.monotonic()
    last_hb = start_ts
    try:
        while True:
            elapsed = time.monotonic() - start_ts
            remaining_timeout = timeout_sec - elapsed
            if remaining_timeout <= 0:
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    try:
                        proc.wait(timeout=2.0)
                    except subprocess.TimeoutExpired:
                        pass
                reader.join(timeout=1.0)
                raise subprocess.TimeoutExpired(argv, timeout_sec, output=bytes(captured))
            wait_slice = min(1.0, remaining_timeout)
            try:
                rc = proc.wait(timeout=wait_slice)
                reader.join(timeout=5.0)
                return rc, bytes(captured).decode("utf-8", errors="replace")
            except subprocess.TimeoutExpired:
                now_ts = time.monotonic()
                if on_heartbeat is not None and (now_ts - last_hb) >= heartbeat_interval:
                    last_hb = now_ts
                    try:
                        on_heartbeat()
                    except Exception:
                        pass
    finally:
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def run_step(step, action: str, ephemeral_secret: str = None, on_heartbeat=None):
    timeout_sec = action_timeout_seconds(action)
    hb_interval = heartbeat_interval_seconds()
    kind = step[0]
    if kind == "script":
        script_path = assert_host_script_safe(step[1])
        argv = ["bash", script_path] + list(step[2])
        return run_process_with_heartbeat(
            argv,
            cwd=SCRIPT_DIR,
            env=clean_subprocess_env(),
            timeout_sec=timeout_sec,
            on_heartbeat=on_heartbeat,
            heartbeat_interval=hb_interval,
        )

    if kind == "compose-logs":
        service, tail = step[1], step[2]
        argv = [
            "docker",
            "compose",
            "--project-name",
            "oscar",
            "--env-file",
            ".env",
            "--file",
            "compose.yaml",
            "logs",
            "--no-color",
            "--tail",
            str(tail),
            service,
        ]
        return run_process_with_heartbeat(
            argv,
            cwd=SCRIPT_DIR,
            env=clean_subprocess_env(),
            timeout_sec=timeout_sec,
            on_heartbeat=on_heartbeat,
            heartbeat_interval=hb_interval,
        )

    if kind == "remote-access-enroll":
        domain, service, login_url = step[1], step[2], step[3]
        script_path = assert_host_script_safe("oscar-remote-access.sh")
        tmp_dir = tempfile.mkdtemp(prefix="oscar-host-admin-key-")
        os.chmod(tmp_dir, 0o700)
        key_path = os.path.join(tmp_dir, "auth.key")
        try:
            kfd = os.open(
                key_path,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600,
            )
            try:
                os.write(kfd, (ephemeral_secret or "").encode("utf-8"))
                os.fsync(kfd)
            finally:
                os.close(kfd)
            argv = [
                "bash",
                script_path,
                "enable",
                "--domain",
                domain,
                "--service",
                service,
                "--auth-key-file",
                key_path,
            ]
            if login_url:
                argv.extend(["--login-url", login_url])
            return run_process_with_heartbeat(
                argv,
                cwd=SCRIPT_DIR,
                env=clean_subprocess_env(),
                timeout_sec=timeout_sec,
                on_heartbeat=on_heartbeat,
                heartbeat_interval=hb_interval,
            )
        finally:
            try:
                if os.path.isfile(key_path) and not os.path.islink(key_path):
                    sz = os.path.getsize(key_path)
                    with open(key_path, "r+b") as kf:
                        kf.write(b"\x00" * max(sz, 64))
                        kf.flush()
                        os.fsync(kf.fileno())
            except OSError:
                pass
            shutil.rmtree(tmp_dir, ignore_errors=True)

    raise ValueError(f"Unknown execution step kind: {kind}")


def parse_host_check_lines(output_text: str):
    checks = []
    pass_count = 0
    warn_count = 0
    fail_count = 0
    for line in output_text.splitlines():
        m = HOST_CHECK_LINE_RE.match(line)
        if not m:
            continue
        st = m.group(1) or m.group(2)
        msg = m.group(3).strip()
        checks.append({"status": st, "message": msg})
        if st == "PASS":
            pass_count += 1
        elif st == "WARN":
            warn_count += 1
        elif st == "FAIL":
            fail_count += 1
    return {
        "checks": checks,
        "passCount": pass_count,
        "warnCount": warn_count,
        "failCount": fail_count,
    }


def enrich_result_data(action: str, meta: dict, redacted_output: str):
    data = dict(meta or {})
    if action == "host-check":
        data.update(parse_host_check_lines(redacted_output))
    elif action == "container-logs":
        data["lineCount"] = len(redacted_output.splitlines()) if redacted_output else 0
    elif action == "archive-hold-create":
        m = HOLD_CREATED_UUID_RE.search(redacted_output)
        if m:
            data["holdId"] = m.group(1)
    elif action in ("ups-status", "host-health-refresh", "os-patch-check", "os-patch-apply", "os-patch-export-manifest"):
        stripped = redacted_output.strip()
        # Extract the trailing JSON object cleanly even if log lines preceded it
        json_start = stripped.rfind("\n{")
        candidate = stripped[json_start + 1:] if json_start >= 0 else stripped
        if candidate.startswith("{") and candidate.endswith("}"):
            try:
                parsed = json.loads(candidate)
                if isinstance(parsed, dict):
                    data.update(parsed)
            except json.JSONDecodeError:
                pass
    return data


def record_rejected(
    ctrl_dfd: int,
    results_dfd: int,
    request_id: str,
    action: str,
    requested_by: str,
    requested_at: str,
    exit_code: int,
    message: str,
    reason_code: str,
):
    ts = now_utc()
    clean_msg = redact_output(message)
    doc = {
        "schemaVersion": 1,
        "requestId": request_id,
        "action": action,
        "state": "FAILED",
        "requestedBy": requested_by,
        "requestedAtUtc": requested_at,
        "startedAtUtc": ts,
        "completedAtUtc": ts,
        "exitCode": exit_code,
        "summary": cap_utf8_bytes(clean_msg, 300),
        "data": {"rejected": True, "reason": reason_code},
        "redactedOutput": clean_msg,
    }
    atomic_write_json(results_dfd, f"{request_id}.json", doc, mode=0o644)
    write_status(ctrl_dfd, results_dfd, AGENT_ACTIVE, False, None, None)


def main():
    if OP == "read-status":
        try:
            ctrl_dfd = open_safe_dir(CTRL_DIR, create=False, mode=0o755)
        except FileNotFoundError:
            sys.exit(2)
        try:
            data = read_regular_file_bytes(ctrl_dfd, "status.json", MAX_OUTPUT_BYTES + 65536)
            sys.stdout.buffer.write(data)
            return
        except FileNotFoundError:
            sys.exit(2)
        finally:
            os.close(ctrl_dfd)

    ctrl_dfd = open_safe_dir(CTRL_DIR, create=True, mode=0o755)
    results_dfd = -1
    secrets_dfd = -1
    try:
        results_dfd = open_safe_subdir(ctrl_dfd, "results", create=True, mode=0o755)
        secrets_dfd = open_safe_subdir(ctrl_dfd, "secrets", create=True, mode=0o700)
        sweep_stale_secrets(secrets_dfd)

        if OP == "heartbeat":
            write_status(ctrl_dfd, results_dfd, AGENT_ACTIVE, False, None, None)
            return

        if OP != "process-once":
            raise ValueError(f"Unknown bridge engine op: {OP}")

        pop_state, raw_bytes = pop_request_file(ctrl_dfd)
        if pop_state == "NONE":
            write_status(ctrl_dfd, results_dfd, AGENT_ACTIVE, False, None, None)
            return
        if pop_state == "UNSAFE":
            rej_id = f"rejected-{uuid.uuid4()}"
            record_rejected(
                ctrl_dfd,
                results_dfd,
                rej_id,
                "unknown",
                "unknown",
                now_utc(),
                126,
                "Security boundary violation: rejected symlinked, non-regular, or oversized request.json.",
                "unsafe_request_file",
            )
            return

        try:
            req = json.loads(raw_bytes.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            rej_id = f"rejected-{uuid.uuid4()}"
            record_rejected(
                ctrl_dfd,
                results_dfd,
                rej_id,
                "unknown",
                "unknown",
                now_utc(),
                2,
                "Rejected malformed JSON host-admin request.",
                "malformed_json",
            )
            return

        if not isinstance(req, dict):
            rej_id = f"rejected-{uuid.uuid4()}"
            record_rejected(
                ctrl_dfd,
                results_dfd,
                rej_id,
                "unknown",
                "unknown",
                now_utc(),
                2,
                "Rejected non-object host-admin request payload.",
                "malformed_request",
            )
            return

        raw_req_id = req.get("requestId")
        valid_req_id = (
            isinstance(raw_req_id, str)
            and ".." not in raw_req_id
            and REQUEST_ID_RE.fullmatch(raw_req_id) is not None
        )
        safe_req_id = raw_req_id if valid_req_id else f"rejected-{uuid.uuid4()}"

        raw_action = req.get("action")
        action_str = (
            raw_action if isinstance(raw_action, str) and len(raw_action) <= 128 else "invalid"
        )
        safe_action_display = re.sub(r"[\r\n\t\x00-\x1f\x7f]", "", action_str)

        raw_user = req.get("requestedBy")
        if isinstance(raw_user, str) and raw_user.strip():
            requested_by = re.sub(r"[\r\n\t\x00-\x1f\x7f]", "", raw_user.strip())[:128]
        else:
            requested_by = "unknown"

        raw_req_at = req.get("requestedAtUtc")
        if isinstance(raw_req_at, str) and raw_req_at.strip():
            requested_at = re.sub(r"[\r\n\t\x00-\x1f\x7f]", "", raw_req_at.strip())[:64]
        else:
            requested_at = now_utc()

        if not valid_req_id:
            record_rejected(
                ctrl_dfd,
                results_dfd,
                safe_req_id,
                safe_action_display,
                requested_by,
                requested_at,
                2,
                "Rejected host-admin request: invalid or missing requestId.",
                "invalid_request_id",
            )
            return

        schema_ver = req.get("schemaVersion", 1)
        if not is_exact_int(schema_ver) or schema_ver != 1:
            shred_and_unlink(secrets_dfd, f"{safe_req_id}.key")
            record_rejected(
                ctrl_dfd,
                results_dfd,
                safe_req_id,
                safe_action_display,
                requested_by,
                requested_at,
                2,
                f"Rejected host-admin request: unsupported schemaVersion '{schema_ver}'.",
                "unsupported_schema",
            )
            return

        if not isinstance(raw_action, str) or raw_action not in SUPPORTED_ACTION_SET:
            shred_and_unlink(secrets_dfd, f"{safe_req_id}.key")
            if isinstance(raw_action, str) and raw_action in HOST_CLI_ONLY_ACTIONS:
                msg = (
                    f"Security boundary violation: action '{safe_action_display}' is restricted "
                    "to the host CLI and is strictly refused by the Detached Host-Agent Bridge."
                )
            else:
                msg = (
                    f"Security boundary violation: action '{safe_action_display}' is not in the "
                    "allowlisted host-agent action set."
                )
            record_rejected(
                ctrl_dfd,
                results_dfd,
                safe_req_id,
                safe_action_display,
                requested_by,
                requested_at,
                126,
                msg,
                "action_not_allowed",
            )
            return

        steps, meta, val_err = validate_action_params(
            raw_action, req.get("params"), requested_by
        )
        if val_err is not None:
            shred_and_unlink(secrets_dfd, f"{safe_req_id}.key")
            record_rejected(
                ctrl_dfd,
                results_dfd,
                safe_req_id,
                raw_action,
                requested_by,
                requested_at,
                2,
                f"Security validation failed for '{raw_action}': {val_err}",
                "invalid_params",
            )
            return

        ephemeral_secret = None
        if raw_action == "remote-access-enroll":
            ephemeral_secret, key_err = consume_secret_key(secrets_dfd, safe_req_id)
            if key_err is not None:
                record_rejected(
                    ctrl_dfd,
                    results_dfd,
                    safe_req_id,
                    raw_action,
                    requested_by,
                    requested_at,
                    2,
                    f"Enrollment rejected: {key_err}",
                    "missing_or_invalid_auth_key",
                )
                return
        else:
            # Never leave stray secret files tied to non-enrollment requests.
            shred_and_unlink(secrets_dfd, f"{safe_req_id}.key")

        started_at = now_utc()
        running_doc = {
            "schemaVersion": 1,
            "requestId": safe_req_id,
            "action": raw_action,
            "state": "RUNNING",
            "requestedBy": requested_by,
            "requestedAtUtc": requested_at,
            "startedAtUtc": started_at,
            "completedAtUtc": None,
            "exitCode": None,
            "summary": f"Executing {raw_action}...",
            "data": {},
            "redactedOutput": "",
        }
        atomic_write_json(results_dfd, f"{safe_req_id}.json", running_doc, mode=0o644)
        write_status(ctrl_dfd, results_dfd, AGENT_ACTIVE, True, safe_req_id, raw_action)

        combined_chunks = []
        exit_code = 0
        fallback_summary = ""
        refresh_busy_heartbeat = lambda: write_status(
            ctrl_dfd, results_dfd, AGENT_ACTIVE, True, safe_req_id, raw_action
        )
        cancel_flag_path = os.path.join(CTRL_DIR, f"cancel-{safe_req_id}.flag")
        if raw_action == "os-patch-apply":
            steps = [
                (kind, target, list(args) + ["--cancel-file", cancel_flag_path])
                for (kind, target, args) in steps
            ]
        try:
            for step in steps:
                rc, chunk = run_step(
                    step,
                    raw_action,
                    ephemeral_secret=ephemeral_secret,
                    on_heartbeat=refresh_busy_heartbeat,
                )
                if chunk:
                    combined_chunks.append(chunk)
                exit_code = rc
                if rc != 0:
                    break
        except subprocess.TimeoutExpired as exc:
            exit_code = 124
            if exc.stdout:
                combined_chunks.append(
                    exc.stdout.decode("utf-8", errors="replace")
                    if isinstance(exc.stdout, bytes)
                    else str(exc.stdout)
                )
            timeout_s = action_timeout_seconds(raw_action)
            combined_chunks.append(
                f"ERROR: Action '{raw_action}' timed out after {timeout_s}s and was terminated."
            )
            fallback_summary = f"Action '{raw_action}' timed out after {timeout_s}s."
        except Exception as exc:
            exit_code = 1
            combined_chunks.append(f"ERROR: {exc}")
            fallback_summary = f"Action '{raw_action}' failed: {exc}"
        finally:
            extra_secrets = [ephemeral_secret] if ephemeral_secret else None
            ephemeral_secret = None
            shred_and_unlink(secrets_dfd, f"{safe_req_id}.key")
            try:
                os.unlink(cancel_flag_path)
            except OSError:
                pass

        raw_combined = "\n".join(c.rstrip("\n") for c in combined_chunks if c)
        redacted = redact_output(raw_combined, extra_secrets=extra_secrets)
        if exit_code == 0:
            final_state = "SUCCEEDED"
        elif exit_code == 130 and raw_action == "os-patch-apply":
            final_state = "CANCELLED"
            fallback_summary = "OS patching was cancelled before stopping OSCAR."
        else:
            final_state = "FAILED"
        completed_at = now_utc()
        data = enrich_result_data(raw_action, meta, redacted)
        summary = summarize_result(raw_action, final_state, exit_code, redacted, fallback_summary)

        final_doc = {
            "schemaVersion": 1,
            "requestId": safe_req_id,
            "action": raw_action,
            "state": final_state,
            "requestedBy": requested_by,
            "requestedAtUtc": requested_at,
            "startedAtUtc": started_at,
            "completedAtUtc": completed_at,
            "exitCode": exit_code,
            "summary": summary,
            "data": data,
            "redactedOutput": redacted,
        }
        atomic_write_json(results_dfd, f"{safe_req_id}.json", final_doc, mode=0o644)
        write_status(ctrl_dfd, results_dfd, AGENT_ACTIVE, False, None, None)
    finally:
        if secrets_dfd != -1:
            os.close(secrets_dfd)
        if results_dfd != -1:
            os.close(results_dfd)
        os.close(ctrl_dfd)


if __name__ == "__main__":
    main()
PY
}

do_process_once() {
    local op=${1:-process-once} agent_active=${2:-true}
    local ctrl_dir rc=0
    ctrl_dir=$(resolve_control_dir) || rc=$?
    if ((rc == 2)); then
        return 1
    fi
    [[ -n $ctrl_dir ]] || return 0

    local lock_file lock_parent
    lock_file=$(resolve_lock_file)
    lock_parent=$(dirname "$lock_file")
    if [[ ${EUID:-$(id -u)} -eq 0 && $lock_parent == /run/oscar ]]; then
        install -d -m 0700 "$lock_parent" 2>/dev/null || true
    else
        mkdir -p "$lock_parent" 2>/dev/null || true
    fi

    if command -v flock >/dev/null 2>&1; then
        exec 9>"$lock_file"
        if ! flock -n 9; then
            # Another host-admin tick is already running; skip cleanly so overlapping
            # 5-second timer invocations never collide.
            return 0
        fi
        run_bridge_engine "$op" "$ctrl_dir" "$agent_active"
        flock -u 9 2>/dev/null || true
        exec 9>&-
    else
        run_bridge_engine "$op" "$ctrl_dir" "$agent_active"
    fi
}

do_install_agent() {
    require_root
    local bridge_pref
    bridge_pref=$(env_value OSCAR_HOST_ADMIN_BRIDGE 'enabled')
    if [[ ${bridge_pref,,} == "disabled" ]]; then
        do_process_once heartbeat false || true
        printf 'OSCAR host-admin bridge is disabled via OSCAR_HOST_ADMIN_BRIDGE=disabled.\n'
        return 0
    fi

    if [[ $skip_systemd != 1 && -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        mkdir -p "$systemd_dir"
        cat >"$systemd_dir/oscar-host-admin-agent.service" <<EOF
[Unit]
Description=OSCAR Detached Host-Agent Admin Bridge
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash "$script_dir/oscar-host-admin.sh" process-once
EOF
        chmod 0644 "$systemd_dir/oscar-host-admin-agent.service"

        cat >"$systemd_dir/oscar-host-admin-agent.timer" <<'EOF'
[Unit]
Description=Poll OSCAR Detached Host-Agent Admin Bridge (every 5s)

[Timer]
OnBootSec=10s
OnUnitActiveSec=5s
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "$systemd_dir/oscar-host-admin-agent.timer"

        systemctl daemon-reload
        systemctl enable --now oscar-host-admin-agent.timer >/dev/null
        printf 'Installed and enabled oscar-host-admin-agent.timer (5s polling interval).\n'
    elif [[ $skip_systemd == 1 && -n ${OSCAR_HOST_ADMIN_SYSTEMD_DIR:-} ]]; then
        mkdir -p "$systemd_dir"
        cat >"$systemd_dir/oscar-host-admin-agent.service" <<EOF
[Unit]
Description=OSCAR Detached Host-Agent Admin Bridge
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash "$script_dir/oscar-host-admin.sh" process-once
EOF
        chmod 0644 "$systemd_dir/oscar-host-admin-agent.service"

        cat >"$systemd_dir/oscar-host-admin-agent.timer" <<'EOF'
[Unit]
Description=Poll OSCAR Detached Host-Agent Admin Bridge (every 5s)

[Timer]
OnBootSec=10s
OnUnitActiveSec=5s
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "$systemd_dir/oscar-host-admin-agent.timer"
    fi

    do_process_once heartbeat true || true
}

do_uninstall_agent() {
    require_root
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password disable --now oscar-host-admin-agent.timer oscar-host-admin-agent.service >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-host-admin-agent.timer" "$systemd_dir/oscar-host-admin-agent.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    else
        rm -f -- "$systemd_dir/oscar-host-admin-agent.timer" "$systemd_dir/oscar-host-admin-agent.service" 2>/dev/null || true
    fi
    do_process_once heartbeat false || true
    printf 'Removed OSCAR Detached Host-Agent Admin Bridge units.\n'
}

do_status() {
    local json_mode=false
    while (($#)); do
        case "$1" in
            --json) json_mode=true; shift ;;
            --help|-h) usage; return 0 ;;
            *) fail "Unknown host-admin status option: $1" ;;
        esac
    done

    local ctrl_dir="" status_raw=""
    ctrl_dir=$(resolve_control_dir || true)
    if [[ -n $ctrl_dir ]]; then
        status_raw=$(run_bridge_engine read-status "$ctrl_dir" true 2>/dev/null || true)
    fi

    if $json_mode; then
        if [[ -n $status_raw ]]; then
            printf '%s\n' "$status_raw"
        else
            local active_str=false
            is_systemd_timer_active && active_str=true
            printf '{"schemaVersion":1,"agentActive":%s,"hostOs":"linux","oscarVersion":"%s","statusAvailable":false}\n' \
                "$active_str" "$(oscar_version)"
        fi
        return 0
    fi

    local timer_state="inactive"
    is_systemd_timer_active && timer_state="active"
    printf 'OSCAR Detached Host-Agent Admin Bridge\n'
    printf '======================================\n'
    printf 'Systemd Timer:   %s (oscar-host-admin-agent.timer)\n' "$timer_state"
    printf 'Control Dir:     %s\n' "${ctrl_dir:-not initialized}"
    if [[ -n $status_raw ]]; then
        printf '%s' "$status_raw" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("Agent Active:   ", d.get("agentActive"))
print("OSCAR Version:  ", d.get("oscarVersion"))
print("Last Heartbeat: ", d.get("lastHeartbeatUtc"))
print("Busy:           ", d.get("busy"), "(activeAction=" + str(d.get("activeAction")) + ")")
print("Allowlisted Ops:", len(d.get("supportedActions") or []))
recent = d.get("recentTasks") or []
print("Recent Tasks:   ", len(recent))
for t in recent[:5]:
    print(
        "  - [" + str(t.get("state")) + "] "
        + str(t.get("action")) + " (" + str(t.get("requestId")) + ") rc="
        + str(t.get("exitCode")) + ": " + str(t.get("summary"))
    )
'
    else
        printf 'Status Snapshot: not yet published (run `sudo ./oscar.sh host-admin install-agent`)\n'
    fi
}

usage() {
    cat <<'EOF'
OSCAR Detached Host-Agent Admin Bridge (Linux)

Usage:
  sudo ./oscar.sh host-admin install-agent     Install and enable the 5s systemd bridge timer
  sudo ./oscar.sh host-admin uninstall-agent   Disable and remove the systemd bridge units
  sudo ./oscar.sh host-admin process-once      Process at most one queued request and publish heartbeat
  ./oscar.sh host-admin status [--json]        Display bridge agent status and recent task summaries
  ./oscar.sh host-admin help                   Show this usage message
EOF
}

subcmd=${1:-help}
if (($#)); then shift; fi

case "$subcmd" in
    status)
        do_status "$@"
        ;;
    process-once)
        require_root
        do_process_once process-once true
        ;;
    heartbeat)
        require_root
        do_process_once heartbeat true
        ;;
    install-agent)
        do_install_agent
        ;;
    uninstall-agent)
        do_uninstall_agent
        ;;
    help|--help|-h)
        usage
        ;;
    *)
        usage >&2
        fail "Unknown host-admin subcommand: $subcmd"
        ;;
esac
