#!/usr/bin/env python3
"""OSCAR Academy Host Session Orchestrator Daemon (stdlib-only Python 3).

Listens on a restricted Unix domain socket (/run/oscar-academy/control/agent.sock)
accepting strictly 5 JSON verbs (ensure, reset, stop, status, touch) from
oscar-academy-proxy (UID 10004). Neither oscar-academy-proxy nor any trainee
container ever receives /var/run/docker.sock.
"""

from __future__ import annotations

import argparse
import dataclasses
import errno
import json
import logging
import os
import re
import secrets
import signal
import socket
import socketserver
import stat
import struct
import subprocess
import sys
import threading
import time
from typing import Any, Optional

LOG = logging.getLogger("oscar-academy-agent")

ALLOWED_VERBS = frozenset({"ensure", "reset", "stop", "status", "touch"})
ADMIN_VERBS = frozenset({"drain", "resume", "pool-status"})
USER_HASH_RE = re.compile(r"^[0-9a-f]{12}$")
SAFE_LABEL_RE = re.compile(r"[^A-Za-z0-9._@ -]+")
SAFE_ROLE_VALUES = frozenset({"admin", "operator", "viewer"})
SAFE_TRACK_VALUES = frozenset({"operator", "supervisor", "administrator"})
MAX_REQUEST_BYTES = 4096
MAX_ORG_SOP_BYTES = 262144  # 256 KiB (matches SopPackManager.MAX_SOP_BYTES)
CONTAINER_ORG_SOP_PATH = "/var/lib/oscar/extensions/sop/organization-sop.json"
OSCAR_UID = 10001
OSCAR_GID = 10001
DEFAULT_JAVA_OPTS = (
    "-Xms256m -Xmx1536m -Xss256k -XX:ReservedCodeCacheSize=256m "
    "-XX:+UseG1GC -XX:+UseCompactObjectHeaders "
    "-XX:G1PeriodicGCInterval=300000 -XX:+G1PeriodicGCInvokesConcurrent "
    "-XX:MinHeapFreeRatio=15 -XX:MaxHeapFreeRatio=35"
)


def _assert_leaf(name: str) -> None:
    if not name or "/" in name or "\\" in name or name in (".", "..") or "\x00" in name:
        raise ValueError(f"Unsafe path component: {name!r}")


def open_safe_dir(path_str: str, create: bool = False, mode: int = 0o700, gid: Optional[int] = None) -> int:
    """Walk path components with O_NOFOLLOW so symlinks can never be traversed."""
    norm = os.path.normpath(os.path.abspath(path_str))
    parts = [p for p in norm.split(os.sep) if p]
    cur_fd = os.open(os.sep, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for idx, part in enumerate(parts):
            _assert_leaf(part)
            is_last = idx == len(parts) - 1
            try:
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
            except FileNotFoundError:
                if not create:
                    raise
                dir_mode = mode if is_last else 0o755
                try:
                    os.mkdir(part, dir_mode, dir_fd=cur_fd)
                except FileExistsError:
                    pass
                next_fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=cur_fd)
                if is_last:
                    os.fchmod(next_fd, mode)
                    if gid is not None and os.geteuid() == 0:
                        os.fchown(next_fd, 0, gid)
            os.close(cur_fd)
            cur_fd = next_fd
        if create:
            os.fchmod(cur_fd, mode)
            if gid is not None and os.geteuid() == 0:
                os.fchown(cur_fd, 0, gid)
        return cur_fd
    except Exception:
        os.close(cur_fd)
        raise


def safe_write_bytes(
    dir_path: str,
    filename: str,
    payload: bytes,
    *,
    dir_mode: int = 0o700,
    file_mode: int = 0o600,
    uid: Optional[int] = None,
    gid: Optional[int] = None,
) -> None:
    """Atomically write a file inside dir_path without following symlinks."""
    _assert_leaf(filename)
    dfd = open_safe_dir(dir_path, create=True, mode=dir_mode)
    tmp_name = f".academy-tmp-{secrets.token_hex(12)}"
    fd = -1
    try:
        fd = os.open(tmp_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
        view = memoryview(payload)
        while view:
            written = os.write(fd, view)
            view = view[written:]
        os.fsync(fd)
        os.fchmod(fd, file_mode)
        if os.geteuid() == 0 and (uid is not None or gid is not None):
            os.fchown(fd, uid if uid is not None else -1, gid if gid is not None else -1)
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


def safe_read_regular_text(path_str: str, max_bytes: int = 1048576) -> Optional[str]:
    """Read a regular non-symlink file safely using O_NOFOLLOW."""
    try:
        fd = os.open(path_str, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return None
        chunks: list[bytes] = []
        remaining = max_bytes
        while remaining > 0:
            chunk = os.read(fd, min(65536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        return b"".join(chunks).decode("utf-8", errors="replace")
    except OSError:
        return None
    finally:
        os.close(fd)


def safe_shred_and_remove_tree(root_dir: str, leaf_dir: str) -> None:
    """Overwrite regular files with zeros and remove root_dir/leaf_dir without following symlinks."""
    _assert_leaf(leaf_dir)
    try:
        parent_fd = open_safe_dir(root_dir, create=False)
    except OSError:
        return
    try:
        _shred_dir_at(parent_fd, leaf_dir)
    finally:
        os.close(parent_fd)


def _shred_dir_at(parent_fd: int, name: str) -> None:
    _assert_leaf(name)
    try:
        st = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    except OSError:
        return
    if stat.S_ISLNK(st.st_mode):
        try:
            os.unlink(name, dir_fd=parent_fd)
        except OSError:
            pass
        return
    if not stat.S_ISDIR(st.st_mode):
        _shred_file_at(parent_fd, name, st.st_size)
        return
    try:
        dfd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
    except OSError:
        return
    try:
        entries = os.listdir(dfd)
        for entry in entries:
            if entry in (".", ".."):
                continue
            _shred_dir_at(dfd, entry)
    finally:
        os.close(dfd)
    try:
        os.rmdir(name, dir_fd=parent_fd)
    except OSError:
        pass


def _shred_file_at(dir_fd: int, name: str, size: int) -> None:
    try:
        os.chmod(name, 0o600, dir_fd=dir_fd)
    except OSError:
        pass
    try:
        fd = os.open(name, os.O_WRONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
        try:
            if size > 0:
                zeros = b"\x00" * min(size, 65536)
                rem = size
                while rem > 0:
                    n = os.write(fd, zeros[: min(rem, len(zeros))])
                    if n <= 0:
                        break
                    rem -= n
                os.fsync(fd)
        finally:
            os.close(fd)
    except OSError:
        pass
    try:
        os.unlink(name, dir_fd=dir_fd)
    except OSError:
        pass


def read_meminfo_available_mib(meminfo_file: str) -> int:
    text = safe_read_regular_text(meminfo_file)
    if text is None:
        return 0
    for line in text.splitlines():
        if line.startswith("MemAvailable:"):
            parts = line.split()
            if len(parts) >= 2 and parts[1].isdigit():
                return int(parts[1]) // 1024
    return 0


def read_zfs_arc_reclaimable_mib(meminfo_file: str, arcstats_file: str) -> int:
    if safe_read_regular_text(meminfo_file) is None:
        return 0
    text = safe_read_regular_text(arcstats_file)
    if text is None:
        return 0
    arc_size: Optional[int] = None
    arc_c_min: Optional[int] = None
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[2].isdigit():
            if parts[0] == "size":
                arc_size = int(parts[2])
            elif parts[0] == "c_min":
                arc_c_min = int(parts[2])
    if arc_size is not None and arc_c_min is not None and arc_size > arc_c_min:
        return (arc_size - arc_c_min) // 1048576
    return 0


def effective_available_ram_mib(meminfo_file: str, arcstats_file: str) -> tuple[int, int, int]:
    mem_mib = read_meminfo_available_mib(meminfo_file)
    arc_mib = read_zfs_arc_reclaimable_mib(meminfo_file, arcstats_file)
    return mem_mib + arc_mib, mem_mib, arc_mib


def resolve_org_sop_mount(raw_path: Optional[str], *, log_warnings: bool = True) -> Optional[str]:
    """Validate an optional host Organization SOP JSON pack for read-only trainee mount.

    Returns the canonical resolved host path when valid (regular `.json` file,
    readable, 1..262144 bytes, strict UTF-8 JSON object without NUL bytes), or
    None when unset or invalid. Never raises so a misconfigured SOP never blocks
    Academy trainee boot.
    """
    if not raw_path or not isinstance(raw_path, str):
        return None
    trimmed = raw_path.strip()
    if not trimmed:
        return None

    def _warn(msg: str, *args: Any) -> None:
        if log_warnings:
            LOG.warning(msg, *args)

    if "\x00" in trimmed or "\n" in trimmed or "\r" in trimmed:
        _warn("Skipping ACADEMY_ORG_SOP_FILE: path contains disallowed control characters")
        return None
    if not trimmed.lower().endswith(".json"):
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: file must end with .json", trimmed)
        return None

    resolved = os.path.realpath(trimmed)
    if not resolved.lower().endswith(".json"):
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: resolved target must end with .json", trimmed)
        return None
    if ":" in resolved:
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: resolved path must not contain ':'", trimmed)
        return None

    try:
        lst = os.lstat(resolved)
    except OSError as exc:
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: cannot stat file (%s)", trimmed, exc)
        return None
    if not stat.S_ISREG(lst.st_mode):
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: target is not a regular file", trimmed)
        return None

    open_flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(resolved, open_flags)
    except OSError as exc:
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: cannot open file (%s)", trimmed, exc)
        return None

    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            _warn("Skipping ACADEMY_ORG_SOP_FILE %r: opened target is not a regular file", trimmed)
            return None
        if st.st_size <= 0:
            _warn("Skipping ACADEMY_ORG_SOP_FILE %r: file is empty", trimmed)
            return None
        if st.st_size > MAX_ORG_SOP_BYTES:
            _warn(
                "Skipping ACADEMY_ORG_SOP_FILE %r: file size %d exceeds %d-byte (256 KiB) limit",
                trimmed,
                st.st_size,
                MAX_ORG_SOP_BYTES,
            )
            return None

        chunks: list[bytes] = []
        total = 0
        while total <= MAX_ORG_SOP_BYTES:
            chunk = os.read(fd, min(65536, MAX_ORG_SOP_BYTES + 1 - total))
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total <= 0 or total > MAX_ORG_SOP_BYTES:
            _warn(
                "Skipping ACADEMY_ORG_SOP_FILE %r: payload size %d outside valid 1..%d byte range",
                trimmed,
                total,
                MAX_ORG_SOP_BYTES,
            )
            return None
        raw_bytes = b"".join(chunks)
        file_mode = st.st_mode
        file_uid = st.st_uid
        file_gid = st.st_gid
    except OSError as exc:
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: read error (%s)", trimmed, exc)
        return None
    finally:
        os.close(fd)

    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: invalid UTF-8 (%s)", trimmed, exc)
        return None
    if "\x00" in text:
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: contains NUL byte", trimmed)
        return None
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError as exc:
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: invalid JSON (%s)", trimmed, exc)
        return None
    if not isinstance(parsed, dict):
        _warn("Skipping ACADEMY_ORG_SOP_FILE %r: top-level JSON value must be an object", trimmed)
        return None

    if log_warnings and os.geteuid() == 0:
        container_readable = (
            bool(file_mode & stat.S_IROTH)
            or (file_uid == OSCAR_UID and bool(file_mode & stat.S_IRUSR))
            or (file_gid == OSCAR_GID and bool(file_mode & stat.S_IRGRP))
        )
        if not container_readable:
            LOG.warning(
                "ACADEMY_ORG_SOP_FILE %r may not be readable by non-root OSCAR container UID %d "
                "(mode=%#o); consider chmod 0644 or chown %d:%d",
                resolved,
                OSCAR_UID,
                stat.S_IMODE(file_mode),
                OSCAR_UID,
                OSCAR_GID,
            )

    return resolved


@dataclasses.dataclass
class AgentConfig:
    socket_path: str = "/run/oscar-academy/control/agent.sock"
    runtime_dir: str = "/run/oscar-academy"
    max_sessions: int = 4
    idle_ttl_seconds: int = 1800
    max_ttl_seconds: int = 14400
    per_session_ram_mib: int = 2048
    reserve_ram_mib: int = 3072
    allow_low_memory: bool = False
    oscar_version: str = "local"
    postgis_platform: str = "linux/amd64"
    timezone: str = "UTC"
    trainee_role: str = "admin"
    initial_track: str = "operator"
    java_opts: str = DEFAULT_JAVA_OPTS
    proxy_container: str = "oscar-academy-proxy"
    docker_bin: str = "docker"
    meminfo_file: str = "/proc/meminfo"
    zfs_arcstats_file: str = "/proc/spl/kstat/zfs/arcstats"
    reaper_interval_seconds: float = 15.0
    boot_poll_interval_seconds: float = 1.0
    boot_timeout_seconds: float = 180.0
    pg_timeout_seconds: float = 60.0
    socket_gid: int = 10004
    org_sop_file: str = ""


@dataclasses.dataclass
class SessionRecord:
    user_hash: str
    username: str
    groups: str
    auth_mode: str
    generation: int
    status: str  # starting | ready | stopping | error
    phase: str
    started_at: float
    last_touch: float
    tunnel_secret: str
    upstream_host: str = ""
    upstream_port: int = 8282
    error: str = ""


class AcademyManager:
    def __init__(self, cfg: AgentConfig) -> None:
        self.cfg = cfg
        self.lock = threading.Lock()
        self._user_locks: dict[str, threading.Lock] = {}
        self.sessions: dict[str, SessionRecord] = {}
        self._gen_counter = 0
        self.draining: bool = False
        self.drain_reason: str = ""
        self.drain_deadline: float = 0.0
        self._stop_event = threading.Event()
        self._reaper_thread: Optional[threading.Thread] = None
        self._org_sop_cache_lock = threading.Lock()
        self._org_sop_cache_key: Optional[tuple[str, int, int, int]] = None
        self._org_sop_cache_valid: bool = False

    def _is_org_sop_configured(self) -> bool:
        raw = (self.cfg.org_sop_file or "").strip()
        if not raw:
            return False
        try:
            resolved = os.path.realpath(raw)
            st = os.lstat(resolved)
            key = (resolved, st.st_ino, st.st_mtime_ns, st.st_size)
        except OSError:
            with self._org_sop_cache_lock:
                self._org_sop_cache_key = None
                self._org_sop_cache_valid = False
            return False
        with self._org_sop_cache_lock:
            if self._org_sop_cache_key == key:
                return self._org_sop_cache_valid
        valid = resolve_org_sop_mount(raw, log_warnings=False) is not None
        with self._org_sop_cache_lock:
            self._org_sop_cache_key = key
            self._org_sop_cache_valid = valid
        return valid

    def _get_user_lock(self, user_hash: str) -> threading.Lock:
        with self.lock:
            lk = self._user_locks.get(user_hash)
            if lk is None:
                lk = threading.Lock()
                self._user_locks[user_hash] = lk
            return lk

    @staticmethod
    def net_name(h: str) -> str:
        return f"oscar_academy_s_{h}"

    @staticmethod
    def state_vol(h: str) -> str:
        return f"oscar_academy_state_{h}"

    @staticmethod
    def pg_vol(h: str) -> str:
        return f"oscar_academy_pg_{h}"

    @staticmethod
    def pg_container(h: str) -> str:
        return f"oscar-academy-pg-{h}"

    @staticmethod
    def oscar_container(h: str) -> str:
        return f"oscar-academy-oscar-{h}"

    def _docker(self, args: list[str], *, check: bool = True, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
        cmd = [self.cfg.docker_bin, *args]
        return subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=check,
        )

    def _sanitize_text(self, value: Any, max_len: int) -> str:
        if not isinstance(value, str):
            return ""
        cleaned = SAFE_LABEL_RE.sub("", value.strip())
        return cleaned[:max_len].strip()

    def _session_response(self, rec: SessionRecord, *, include_secret: bool = True) -> dict[str, Any]:
        org_sop_configured = self._is_org_sop_configured()
        with self.lock:
            active_count = len(self.sessions)
        return self._format_response_unlocked(
            rec, active_count, include_secret=include_secret, org_sop_configured=org_sop_configured
        )

    def _format_response_unlocked(
        self,
        rec: SessionRecord,
        active_count: int,
        *,
        include_secret: bool = True,
        org_sop_configured: bool = False,
    ) -> dict[str, Any]:
        resp: dict[str, Any] = {
            "ok": rec.status in ("ready", "starting"),
            "status": rec.status,
            "phase": rec.phase,
            "upstreamHost": rec.upstream_host if include_secret else "",
            "upstreamPort": rec.upstream_port if include_secret else 0,
            "tunnelSecret": rec.tunnel_secret if include_secret else "",
            "username": rec.username,
            "userHash": rec.user_hash,
            "activeSessions": active_count,
            "maxSessions": self.cfg.max_sessions,
            "idleTtlSeconds": self.cfg.idle_ttl_seconds,
            "maxTtlSeconds": self.cfg.max_ttl_seconds,
            "startedAtEpoch": int(rec.started_at),
            "expiresAtEpoch": int(rec.started_at + self.cfg.max_ttl_seconds),
            "idleExpiresAtEpoch": int(rec.last_touch + self.cfg.idle_ttl_seconds),
            "retryAfterSeconds": 2 if rec.status == "starting" else 5,
            "draining": self.draining,
            "drainReason": self.drain_reason,
            "drainDeadlineEpoch": int(self.drain_deadline) if self.drain_deadline > 0 else 0,
            "orgSopConfigured": org_sop_configured,
            "error": rec.error,
        }
        return resp

    def persist_sessions_snapshot(self) -> None:
        """Write root-only 0600 snapshot of active sessions (never containing secrets)."""
        now = time.time()
        org_sop_configured = self._is_org_sop_configured()
        with self.lock:
            draining = self.draining
            drain_reason = self.drain_reason
            drain_deadline_epoch = int(self.drain_deadline) if self.drain_deadline > 0 else 0
            items = []
            for rec in sorted(self.sessions.values(), key=lambda r: r.started_at):
                items.append(
                    {
                        "userHash": rec.user_hash,
                        "username": rec.username,
                        "authMode": rec.auth_mode,
                        "status": rec.status,
                        "phase": rec.phase,
                        "startedAtEpoch": int(rec.started_at),
                        "lastTouchEpoch": int(rec.last_touch),
                        "expiresAtEpoch": int(rec.started_at + self.cfg.max_ttl_seconds),
                        "idleExpiresAtEpoch": int(rec.last_touch + self.cfg.idle_ttl_seconds),
                    }
                )
        eff_mib, mem_mib, arc_mib = effective_available_ram_mib(
            self.cfg.meminfo_file, self.cfg.zfs_arcstats_file
        )
        snapshot = {
            "updatedAtEpoch": int(now),
            "activeSessions": len(items),
            "maxSessions": self.cfg.max_sessions,
            "idleTtlSeconds": self.cfg.idle_ttl_seconds,
            "maxTtlSeconds": self.cfg.max_ttl_seconds,
            "draining": draining,
            "drainReason": drain_reason,
            "drainDeadlineEpoch": drain_deadline_epoch,
            "orgSopConfigured": org_sop_configured,
            "effectiveAvailableRamMib": eff_mib,
            "memAvailableMib": mem_mib,
            "zfsArcReclaimableMib": arc_mib,
            "sessions": items,
        }
        try:
            safe_write_bytes(
                self.cfg.runtime_dir,
                "sessions.json",
                (json.dumps(snapshot, indent=2) + "\n").encode("utf-8"),
                dir_mode=0o755,
                file_mode=0o600,
            )
        except OSError as exc:
            LOG.warning("Failed to persist sessions.json: %s", exc)

    def handle_request(self, raw_line: bytes, *, peer_uid: Optional[int] = None) -> dict[str, Any]:
        if len(raw_line) > MAX_REQUEST_BYTES:
            return {"ok": False, "status": "error", "error": "request_too_large"}
        try:
            req = json.loads(raw_line.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return {"ok": False, "status": "error", "error": "invalid_json"}
        if not isinstance(req, dict):
            return {"ok": False, "status": "error", "error": "invalid_request"}

        verb = req.get("verb")
        if not isinstance(verb, str):
            return {"ok": False, "status": "error", "error": "unsupported_verb"}

        if verb in ADMIN_VERBS:
            is_admin = peer_uid is not None and (peer_uid == 0 or peer_uid == os.geteuid())
            if not is_admin:
                return {"ok": False, "status": "error", "error": "admin_verb_forbidden"}
            if verb == "pool-status":
                return self.op_pool_status()
            if verb == "resume":
                return self.op_resume()
            if verb == "drain":
                reason = self._sanitize_text(req.get("reason", ""), 160)
                raw_timeout = req.get("timeoutSeconds", 0)
                try:
                    timeout_sec = max(0, min(86400, int(raw_timeout)))
                except (TypeError, ValueError):
                    timeout_sec = 0
                return self.op_drain(reason, timeout_sec)
            return {"ok": False, "status": "error", "error": "unsupported_verb"}

        user_hash = req.get("userHash")
        if verb not in ALLOWED_VERBS:
            return {"ok": False, "status": "error", "error": "unsupported_verb"}
        if not isinstance(user_hash, str) or not USER_HASH_RE.match(user_hash):
            return {"ok": False, "status": "error", "error": "invalid_user_hash"}

        username = self._sanitize_text(req.get("username", ""), 64) or f"trainee-{user_hash[:6]}"
        groups = self._sanitize_text(req.get("groups", ""), 256)
        auth_mode = self._sanitize_text(req.get("authMode", ""), 32) or "standalone"

        if verb == "status":
            return self.op_status(user_hash)
        if verb == "touch":
            return self.op_touch(user_hash)
        if verb == "stop":
            return self.op_stop(user_hash)
        if verb == "ensure":
            return self.op_ensure(user_hash, username, groups, auth_mode)
        if verb == "reset":
            return self.op_reset(user_hash, username, groups, auth_mode)
        return {"ok": False, "status": "error", "error": "unsupported_verb"}

    def op_pool_status(self) -> dict[str, Any]:
        org_sop_configured = self._is_org_sop_configured()
        with self.lock:
            return {
                "ok": True,
                "status": "maintenance" if self.draining else "open",
                "phase": "draining" if self.draining else "open",
                "draining": self.draining,
                "drainReason": self.drain_reason,
                "drainDeadlineEpoch": int(self.drain_deadline) if self.drain_deadline > 0 else 0,
                "orgSopConfigured": org_sop_configured,
                "activeSessions": len(self.sessions),
                "maxSessions": self.cfg.max_sessions,
            }

    def op_drain(self, reason: str = "", timeout_seconds: int = 0) -> dict[str, Any]:
        now = time.time()
        with self.lock:
            self.draining = True
            self.drain_reason = reason or "Scheduled staging maintenance"
            self.drain_deadline = (now + timeout_seconds) if timeout_seconds > 0 else 0.0
            resp = {
                "ok": True,
                "status": "maintenance",
                "phase": "draining",
                "draining": True,
                "drainReason": self.drain_reason,
                "drainDeadlineEpoch": int(self.drain_deadline) if self.drain_deadline > 0 else 0,
                "activeSessions": len(self.sessions),
                "maxSessions": self.cfg.max_sessions,
            }
        LOG.info("Academy pool entered drain mode (active=%d, reason=%r, timeout=%ds)", resp["activeSessions"], self.drain_reason, timeout_seconds)
        self.persist_sessions_snapshot()
        return resp

    def op_resume(self) -> dict[str, Any]:
        with self.lock:
            self.draining = False
            self.drain_reason = ""
            self.drain_deadline = 0.0
            resp = {
                "ok": True,
                "status": "open",
                "phase": "open",
                "draining": False,
                "drainReason": "",
                "drainDeadlineEpoch": 0,
                "activeSessions": len(self.sessions),
                "maxSessions": self.cfg.max_sessions,
            }
        LOG.info("Academy pool resumed accepting new sessions (active=%d)", resp["activeSessions"])
        self.persist_sessions_snapshot()
        return resp

    def op_status(self, user_hash: str) -> dict[str, Any]:
        org_sop_configured = self._is_org_sop_configured()
        with self.lock:
            rec = self.sessions.get(user_hash)
            active = len(self.sessions)
            if rec is None:
                if self.draining:
                    return {
                        "ok": False,
                        "status": "maintenance",
                        "phase": "draining",
                        "userHash": user_hash,
                        "activeSessions": active,
                        "maxSessions": self.cfg.max_sessions,
                        "idleTtlSeconds": self.cfg.idle_ttl_seconds,
                        "maxTtlSeconds": self.cfg.max_ttl_seconds,
                        "draining": True,
                        "drainReason": self.drain_reason,
                        "drainDeadlineEpoch": int(self.drain_deadline) if self.drain_deadline > 0 else 0,
                        "orgSopConfigured": org_sop_configured,
                        "retryAfterSeconds": 30,
                        "error": self.drain_reason or "OSCAR Academy is temporarily paused for maintenance.",
                    }
                return {
                    "ok": True,
                    "status": "stopped",
                    "phase": "stopped",
                    "userHash": user_hash,
                    "activeSessions": active,
                    "maxSessions": self.cfg.max_sessions,
                    "idleTtlSeconds": self.cfg.idle_ttl_seconds,
                    "maxTtlSeconds": self.cfg.max_ttl_seconds,
                    "draining": False,
                    "drainReason": "",
                    "drainDeadlineEpoch": 0,
                    "orgSopConfigured": org_sop_configured,
                    "retryAfterSeconds": 2,
                }
            return self._format_response_unlocked(
                rec, active, include_secret=True, org_sop_configured=org_sop_configured
            )

    def op_touch(self, user_hash: str) -> dict[str, Any]:
        now = time.time()
        org_sop_configured = self._is_org_sop_configured()
        with self.lock:
            rec = self.sessions.get(user_hash)
            active = len(self.sessions)
            if rec is None:
                return {
                    "ok": False,
                    "status": "stopped",
                    "phase": "stopped",
                    "userHash": user_hash,
                    "activeSessions": active,
                    "maxSessions": self.cfg.max_sessions,
                }
            rec.last_touch = now
            resp = self._format_response_unlocked(
                rec, active, include_secret=True, org_sop_configured=org_sop_configured
            )
        self.persist_sessions_snapshot()
        return resp

    def _required_ram_for_new_session_unlocked(self) -> int:
        """Account for host reserve plus this session and any concurrently starting sessions."""
        starting_count = sum(1 for rec in self.sessions.values() if rec.status == "starting")
        return self.cfg.reserve_ram_mib + (starting_count + 1) * self.cfg.per_session_ram_mib

    def op_ensure(self, user_hash: str, username: str, groups: str, auth_mode: str) -> dict[str, Any]:
        now = time.time()
        org_sop_configured = self._is_org_sop_configured()
        spawn_rec: Optional[SessionRecord] = None
        with self.lock:
            existing = self.sessions.get(user_hash)
            if existing is not None and existing.status in ("ready", "starting"):
                existing.last_touch = now
                resp = self._format_response_unlocked(
                    existing, len(self.sessions), include_secret=True, org_sop_configured=org_sop_configured
                )
                return resp

            # Block new sessions while pool is draining for maintenance or staging tasks.
            if self.draining:
                return {
                    "ok": False,
                    "status": "maintenance",
                    "phase": "draining",
                    "userHash": user_hash,
                    "activeSessions": len(self.sessions),
                    "maxSessions": self.cfg.max_sessions,
                    "draining": True,
                    "drainReason": self.drain_reason,
                    "drainDeadlineEpoch": int(self.drain_deadline) if self.drain_deadline > 0 else 0,
                    "retryAfterSeconds": 30,
                    "error": self.drain_reason or "OSCAR Academy is temporarily paused for maintenance.",
                }

            # Enforce hard session pool cap.
            if len(self.sessions) >= self.cfg.max_sessions:
                return {
                    "ok": False,
                    "status": "capacity_full",
                    "phase": "capacity_full",
                    "userHash": user_hash,
                    "activeSessions": len(self.sessions),
                    "maxSessions": self.cfg.max_sessions,
                    "retryAfterSeconds": 10,
                    "error": f"Academy pool at capacity ({len(self.sessions)}/{self.cfg.max_sessions})",
                }

            # Enforce OpenZFS-ARC-aware RAM preflight (including concurrently starting sessions).
            eff_mib, mem_mib, arc_mib = effective_available_ram_mib(
                self.cfg.meminfo_file, self.cfg.zfs_arcstats_file
            )
            required_mib = self._required_ram_for_new_session_unlocked()
            if not self.cfg.allow_low_memory and eff_mib < required_mib:
                return {
                    "ok": False,
                    "status": "capacity_full",
                    "phase": "insufficient_memory",
                    "userHash": user_hash,
                    "activeSessions": len(self.sessions),
                    "maxSessions": self.cfg.max_sessions,
                    "retryAfterSeconds": 15,
                    "error": (
                        f"Insufficient host RAM ({eff_mib} MiB effective available: "
                        f"{mem_mib} MiB MemAvailable + {arc_mib} MiB reclaimable OpenZFS ARC; "
                        f">= {required_mib} MiB required)"
                    ),
                }

            self._gen_counter += 1
            spawn_rec = SessionRecord(
                user_hash=user_hash,
                username=username,
                groups=groups,
                auth_mode=auth_mode,
                generation=self._gen_counter,
                status="starting",
                phase="queued",
                started_at=now,
                last_touch=now,
                tunnel_secret=secrets.token_hex(32),
            )
            self.sessions[user_hash] = spawn_rec
            resp = self._format_response_unlocked(
                spawn_rec, len(self.sessions), include_secret=True, org_sop_configured=org_sop_configured
            )

        self.persist_sessions_snapshot()
        worker = threading.Thread(
            target=self._provision_session,
            args=(spawn_rec.user_hash, spawn_rec.generation),
            daemon=True,
        )
        worker.start()
        return resp

    def op_stop(self, user_hash: str, *, async_teardown: bool = True) -> dict[str, Any]:
        with self.lock:
            rec = self.sessions.pop(user_hash, None)
            if rec is not None:
                rec.status = "stopping"
                rec.phase = "stopping"
                stopped_gen = rec.generation
            else:
                stopped_gen = self._gen_counter
            active = len(self.sessions)
        self.persist_sessions_snapshot()
        if async_teardown:
            worker = threading.Thread(
                target=self._teardown_session_resources_serialized,
                args=(user_hash, stopped_gen, 0.25),
                daemon=True,
            )
            worker.start()
        else:
            self._teardown_session_resources_serialized(user_hash, stopped_gen, 0.0)
        return {
            "ok": True,
            "status": "stopped",
            "phase": "stopped",
            "userHash": user_hash,
            "activeSessions": active,
            "maxSessions": self.cfg.max_sessions,
        }

    def op_reset(self, user_hash: str, username: str, groups: str, auth_mode: str) -> dict[str, Any]:
        now = time.time()
        org_sop_configured = self._is_org_sop_configured()
        with self.lock:
            if self.draining:
                return {
                    "ok": False,
                    "status": "maintenance",
                    "phase": "draining",
                    "userHash": user_hash,
                    "activeSessions": len(self.sessions),
                    "maxSessions": self.cfg.max_sessions,
                    "draining": True,
                    "drainReason": self.drain_reason,
                    "drainDeadlineEpoch": int(self.drain_deadline) if self.drain_deadline > 0 else 0,
                    "retryAfterSeconds": 30,
                    "error": self.drain_reason or "OSCAR Academy is temporarily paused for maintenance.",
                }
            existing = self.sessions.pop(user_hash, None)
            if existing is not None:
                existing.status = "stopping"
                existing.phase = "stopping"
            else:
                if len(self.sessions) >= self.cfg.max_sessions:
                    return {
                        "ok": False,
                        "status": "capacity_full",
                        "phase": "capacity_full",
                        "userHash": user_hash,
                        "activeSessions": len(self.sessions),
                        "maxSessions": self.cfg.max_sessions,
                        "retryAfterSeconds": 10,
                        "error": f"Academy pool at capacity ({len(self.sessions)}/{self.cfg.max_sessions})",
                    }
                eff_mib, mem_mib, arc_mib = effective_available_ram_mib(
                    self.cfg.meminfo_file, self.cfg.zfs_arcstats_file
                )
                required_mib = self._required_ram_for_new_session_unlocked()
                if not self.cfg.allow_low_memory and eff_mib < required_mib:
                    return {
                        "ok": False,
                        "status": "capacity_full",
                        "phase": "insufficient_memory",
                        "userHash": user_hash,
                        "activeSessions": len(self.sessions),
                        "maxSessions": self.cfg.max_sessions,
                        "retryAfterSeconds": 15,
                        "error": (
                            f"Insufficient host RAM ({eff_mib} MiB effective available: "
                            f"{mem_mib} MiB MemAvailable + {arc_mib} MiB reclaimable OpenZFS ARC; "
                            f">= {required_mib} MiB required)"
                        ),
                    }

            self._gen_counter += 1
            spawn_rec = SessionRecord(
                user_hash=user_hash,
                username=username,
                groups=groups,
                auth_mode=auth_mode,
                generation=self._gen_counter,
                status="starting",
                phase="queued",
                started_at=now,
                last_touch=now,
                tunnel_secret=secrets.token_hex(32),
            )
            self.sessions[user_hash] = spawn_rec
            resp = self._format_response_unlocked(
                spawn_rec, len(self.sessions), include_secret=True, org_sop_configured=org_sop_configured
            )

        self.persist_sessions_snapshot()
        worker = threading.Thread(
            target=self._provision_session,
            args=(spawn_rec.user_hash, spawn_rec.generation, 0.25),
            daemon=True,
        )
        worker.start()
        return resp

    def _teardown_session_resources_serialized(
        self, user_hash: str, expected_gen: Optional[int] = None, delay_seconds: float = 0.0
    ) -> None:
        if delay_seconds > 0:
            time.sleep(delay_seconds)
        with self._get_user_lock(user_hash):
            if expected_gen is not None:
                with self.lock:
                    cur = self.sessions.get(user_hash)
                    if cur is not None and cur.generation > expected_gen:
                        return
            self._teardown_session_resources(user_hash)

    def _is_current(self, user_hash: str, generation: int) -> bool:
        with self.lock:
            rec = self.sessions.get(user_hash)
            return rec is not None and rec.generation == generation and rec.status == "starting"

    def _set_phase(self, user_hash: str, generation: int, phase: str) -> bool:
        with self.lock:
            rec = self.sessions.get(user_hash)
            if rec is None or rec.generation != generation or rec.status != "starting":
                return False
            rec.phase = phase
        self.persist_sessions_snapshot()
        return True

    def _prepare_session_secrets(self, user_hash: str, tunnel_secret: str) -> str:
        sessions_root = os.path.join(self.cfg.runtime_dir, "sessions")
        session_dir = os.path.join(sessions_root, user_hash)
        secrets_dir = os.path.join(session_dir, "secrets")
        dfd = open_safe_dir(self.cfg.runtime_dir, create=True, mode=0o755)
        os.close(dfd)
        dfd = open_safe_dir(sessions_root, create=True, mode=0o700)
        os.close(dfd)
        dfd = open_safe_dir(session_dir, create=True, mode=0o700)
        os.close(dfd)
        dfd = open_safe_dir(secrets_dir, create=True, mode=0o700)
        os.close(dfd)

        admin_pw = f"Academy-{secrets.token_hex(12)}\n".encode("utf-8")
        db_pw = f"{secrets.token_hex(24)}\n".encode("utf-8")
        pg_boot_pw = f"{secrets.token_hex(24)}\n".encode("utf-8")
        tunnel_bytes = f"{tunnel_secret}\n".encode("utf-8")

        oscar_file_mode = 0o400 if os.geteuid() == 0 else 0o444
        oscar_uid = OSCAR_UID if os.geteuid() == 0 else None
        oscar_gid = OSCAR_GID if os.geteuid() == 0 else None

        safe_write_bytes(
            secrets_dir,
            "oscar-admin-password.txt",
            admin_pw,
            dir_mode=0o700,
            file_mode=oscar_file_mode,
            uid=oscar_uid,
            gid=oscar_gid,
        )
        safe_write_bytes(
            secrets_dir,
            "academy-tunnel-secret.txt",
            tunnel_bytes,
            dir_mode=0o700,
            file_mode=oscar_file_mode,
            uid=oscar_uid,
            gid=oscar_gid,
        )
        # Shared between non-root postgres and oscar containers inside 0700 host dir.
        safe_write_bytes(
            secrets_dir,
            "oscar-db-password.txt",
            db_pw,
            dir_mode=0o700,
            file_mode=0o444,
        )
        safe_write_bytes(
            secrets_dir,
            "postgres-bootstrap-password.txt",
            pg_boot_pw,
            dir_mode=0o700,
            file_mode=0o444,
        )
        return secrets_dir

    def _provision_session(self, user_hash: str, generation: int, delay_seconds: float = 0.0) -> None:
        if delay_seconds > 0:
            time.sleep(delay_seconds)
        with self._get_user_lock(user_hash):
            self._provision_session_locked(user_hash, generation)

    def _provision_session_locked(self, user_hash: str, generation: int) -> None:
        net = self.net_name(user_hash)
        s_vol = self.state_vol(user_hash)
        p_vol = self.pg_vol(user_hash)
        pg_c = self.pg_container(user_hash)
        osc_c = self.oscar_container(user_hash)
        labels = [
            "--label",
            "com.botts.oscar.academy=true",
            "--label",
            f"com.botts.oscar.academy.session={user_hash}",
        ]

        try:
            with self.lock:
                rec = self.sessions.get(user_hash)
                if rec is None or rec.generation != generation:
                    return
                owner_username = rec.username
                tunnel_secret = rec.tunnel_secret
                started_epoch = int(rec.started_at)

            # Clear any leftover resources for this hash before provisioning fresh ones.
            self._teardown_session_resources(user_hash)
            if not self._set_phase(user_hash, generation, "creating_network"):
                return

            secrets_dir = self._prepare_session_secrets(user_hash, tunnel_secret)

            # Per-session --internal bridge: zero LAN/WAN egress and zero lateral movement.
            self._docker(["network", "create", "--internal", *labels, net])
            self._docker(["volume", "create", *labels, s_vol])
            self._docker(["volume", "create", *labels, p_vol])
            org_sop_host_path = resolve_org_sop_mount(self.cfg.org_sop_file, log_warnings=True)
            vol_init_cmd = (
                "mkdir -p /sb/extensions/sop && chown -R 10001:10001 /sb && chmod 0700 /sb /sb/extensions /sb/extensions/sop"
                if org_sop_host_path
                else "chown 10001:10001 /sb && chmod 0700 /sb"
            )
            self._docker(
                [
                    "run",
                    "--rm",
                    "--network",
                    "none",
                    "--user",
                    "root",
                    "-v",
                    f"{s_vol}:/sb",
                    "--entrypoint",
                    "/bin/sh",
                    f"oscar:{self.cfg.oscar_version}",
                    "-c",
                    vol_init_cmd,
                ]
            )

            if not self._set_phase(user_hash, generation, "starting_postgres"):
                self._teardown_session_resources(user_hash)
                return

            pg_cmd = [
                "run",
                "-d",
                "--name",
                pg_c,
                "--platform",
                self.cfg.postgis_platform,
                "--network",
                net,
                "--network-alias",
                "postgres",
                "--restart",
                "no",
                "--user",
                "postgres",
                "--shm-size",
                "128m",
                "--memory",
                "384m",
                "--pids-limit",
                "128",
                "--read-only",
                "--cap-drop",
                "ALL",
                "--security-opt",
                "no-new-privileges:true",
                "--tmpfs",
                "/tmp:rw,noexec,nosuid,nodev",
                "--tmpfs",
                "/var/run/postgresql:rw,noexec,nosuid,nodev",
                "-v",
                f"{p_vol}:/var/lib/postgresql",
                "-v",
                f"{os.path.join(secrets_dir, 'postgres-bootstrap-password.txt')}:/run/secrets/postgres_bootstrap_password:ro",
                "-v",
                f"{os.path.join(secrets_dir, 'oscar-db-password.txt')}:/run/secrets/oscar_db_password:ro",
                "-e",
                "POSTGRES_DB=gis",
                "-e",
                "POSTGRES_USER=oscar_bootstrap",
                "-e",
                "POSTGRES_PASSWORD_FILE=/run/secrets/postgres_bootstrap_password",
                "-e",
                "OSCAR_DB_PASSWORD_FILE=/run/secrets/oscar_db_password",
                "-e",
                "POSTGRES_INITDB_ARGS=--data-checksums --auth-local=scram-sha-256 --auth-host=scram-sha-256 -c max_parallel_workers_per_gather=0 -c max_parallel_workers=0",
                "--log-driver",
                "json-file",
                "--log-opt",
                "max-size=5m",
                "--log-opt",
                "max-file=2",
                *labels,
                f"oscar-postgis:{self.cfg.oscar_version}",
                "postgres",
                "-c",
                "password_encryption=scram-sha-256",
                "-c",
                "max_connections=40",
                "-c",
                "shared_buffers=64MB",
                "-c",
                "work_mem=8MB",
                "-c",
                "random_page_cost=1.1",
                "-c",
                "effective_io_concurrency=16",
                "-c",
                "max_wal_size=256MB",
                "-c",
                "checkpoint_timeout=15min",
                "-c",
                "wal_compression=lz4",
                "-c",
                "archive_mode=off",
            ]
            self._docker(pg_cmd)

            # Wait for PostgreSQL readiness.
            pg_deadline = time.monotonic() + self.cfg.pg_timeout_seconds
            pg_ready = False
            while time.monotonic() < pg_deadline:
                if not self._is_current(user_hash, generation):
                    self._teardown_session_resources(user_hash)
                    return
                res = self._docker(
                    [
                        "exec",
                        pg_c,
                        "pg_isready",
                        "--host=127.0.0.1",
                        "--port=5432",
                        "--username=oscar_bootstrap",
                        "--dbname=gis",
                    ],
                    check=False,
                    timeout=10.0,
                )
                if res.returncode == 0:
                    pg_ready = True
                    break
                time.sleep(self.cfg.boot_poll_interval_seconds)
            if not pg_ready:
                raise RuntimeError("PostgreSQL did not become ready within timeout")

            if not self._set_phase(user_hash, generation, "starting_oscar"):
                self._teardown_session_resources(user_hash)
                return

            ttl_min = max(15, self.cfg.max_ttl_seconds // 60)
            idle_ttl_min = max(5, self.cfg.idle_ttl_seconds // 60)
            org_sop_mount_args: list[str] = []
            if org_sop_host_path:
                org_sop_mount_args = [
                    "-v",
                    f"{org_sop_host_path}:{CONTAINER_ORG_SOP_PATH}:ro",
                ]
            oscar_cmd = [
                "run",
                "-d",
                "--name",
                osc_c,
                "--network",
                net,
                "--network-alias",
                "oscar",
                "--restart",
                "no",
                "--init",
                "--memory",
                "2048m",
                "--pids-limit",
                "512",
                "--read-only",
                "--cap-drop",
                "ALL",
                "--security-opt",
                "no-new-privileges:true",
                "--tmpfs",
                "/tmp:rw,noexec,nosuid,nodev",
                "--tmpfs",
                "/run/oscar-native:rw,exec,nosuid,nodev,size=256m,mode=0700,uid=10001,gid=10001",
                "--tmpfs",
                "/var/lib/oscar/archive:rw,noexec,nosuid,nodev,size=64m,mode=0700,uid=10001,gid=10001",
                "-v",
                f"{s_vol}:/var/lib/oscar",
                "-v",
                f"{os.path.join(secrets_dir, 'oscar-admin-password.txt')}:/run/secrets/oscar_admin_password:ro",
                "-v",
                f"{os.path.join(secrets_dir, 'oscar-db-password.txt')}:/run/secrets/oscar_db_password:ro",
                "-v",
                f"{os.path.join(secrets_dir, 'academy-tunnel-secret.txt')}:/run/secrets/academy_tunnel_secret:ro",
                *org_sop_mount_args,
                "-e",
                f"TZ={self.cfg.timezone}",
                "-e",
                "OSCAR_SANDBOX_MODE=true",
                "-e",
                "OSCAR_ACADEMY_MODE=true",
                "-e",
                f"OSCAR_ACADEMY_OWNER={owner_username}",
                "-e",
                f"OSCAR_ACADEMY_IDLE_TTL_MINUTES={idle_ttl_min}",
                "-e",
                "OSCAR_ACADEMY_CONTROL_BASE=/_academy/api/session",
                "-e",
                f"OSCAR_ACADEMY_TRAINEE_ROLE={self.cfg.trainee_role}",
                "-e",
                f"OSCAR_SANDBOX_TTL_MINUTES={ttl_min}",
                "-e",
                f"OSCAR_SANDBOX_STARTED_EPOCH_SEC={started_epoch}",
                "-e",
                f"OSCAR_SANDBOX_INITIAL_TRACK={self.cfg.initial_track}",
                "-e",
                "INITIAL_ADMIN_PASSWORD_FILE=/run/secrets/oscar_admin_password",
                "-e",
                "OSCAR_DB_PASSWORD_FILE=/run/secrets/oscar_db_password",
                "-e",
                f"JAVA_OPTS={self.cfg.java_opts}",
                "--log-driver",
                "json-file",
                "--log-opt",
                "max-size=10m",
                "--log-opt",
                "max-file=2",
                *labels,
                f"oscar:{self.cfg.oscar_version}",
            ]
            self._docker(oscar_cmd)

            # Attach oscar-academy-proxy to this private --internal session network.
            # Because academy-proxy binds strictly to its academy_edge_net IP, the trainee
            # container cannot initiate inbound connections to academy-proxy.
            if self.cfg.proxy_container:
                self._docker(["network", "connect", net, self.cfg.proxy_container], check=True)

            ip_res = self._docker(
                [
                    "inspect",
                    "--format",
                    f'{{{{with index .NetworkSettings.Networks "{net}"}}}}{{{{.IPAddress}}}}{{{{end}}}}',
                    osc_c,
                ]
            )
            upstream_ip = ip_res.stdout.strip()
            if not upstream_ip:
                raise RuntimeError("Could not determine trainee OSCAR IP address on session network")

            oscar_deadline = time.monotonic() + self.cfg.boot_timeout_seconds
            oscar_ready = False
            while time.monotonic() < oscar_deadline:
                if not self._is_current(user_hash, generation):
                    self._teardown_session_resources(user_hash)
                    return
                res = self._docker(
                    [
                        "exec",
                        osc_c,
                        "sh",
                        "-c",
                        "test -f /tmp/oscar-ready && curl --silent --show-error --fail --output /dev/null http://127.0.0.1:8282/login",
                    ],
                    check=False,
                    timeout=10.0,
                )
                if res.returncode == 0:
                    oscar_ready = True
                    break
                time.sleep(self.cfg.boot_poll_interval_seconds)
            if not oscar_ready:
                raise RuntimeError("OSCAR sandbox did not become ready within timeout")

            with self.lock:
                rec = self.sessions.get(user_hash)
                if rec is None or rec.generation != generation or rec.status != "starting":
                    should_teardown = True
                else:
                    rec.status = "ready"
                    rec.phase = "ready"
                    rec.upstream_host = upstream_ip
                    rec.upstream_port = 8282
                    rec.last_touch = time.time()
                    should_teardown = False
            if should_teardown:
                self._teardown_session_resources(user_hash)
            self.persist_sessions_snapshot()
        except Exception as exc:
            LOG.error("Session %s provisioning failed: %s", user_hash, exc)
            self._teardown_session_resources(user_hash)
            with self.lock:
                rec = self.sessions.get(user_hash)
                if rec is not None and rec.generation == generation:
                    # Free slot so failed startups never leak capacity.
                    del self.sessions[user_hash]
            self.persist_sessions_snapshot()

    def _teardown_session_resources(self, user_hash: str) -> None:
        net = self.net_name(user_hash)
        s_vol = self.state_vol(user_hash)
        p_vol = self.pg_vol(user_hash)
        pg_c = self.pg_container(user_hash)
        osc_c = self.oscar_container(user_hash)

        if self.cfg.proxy_container:
            self._docker(["network", "disconnect", "-f", net, self.cfg.proxy_container], check=False)
        self._docker(["rm", "-f", osc_c, pg_c], check=False)
        self._docker(["network", "rm", net], check=False)
        self._docker(["volume", "rm", "-f", s_vol, p_vol], check=False)
        safe_shred_and_remove_tree(os.path.join(self.cfg.runtime_dir, "sessions"), user_hash)

    def cleanup_orphans(self) -> int:
        """Sweep any orphaned Academy trainee containers, networks, volumes, and secrets."""
        removed = 0
        c_res = self._docker(
            ["ps", "-aq", "--filter", "label=com.botts.oscar.academy=true"],
            check=False,
        )
        cids = [line.strip() for line in c_res.stdout.splitlines() if line.strip()]
        if cids:
            self._docker(["rm", "-f", *cids], check=False)
            removed += len(cids)

        n_res = self._docker(
            ["network", "ls", "-q", "--filter", "label=com.botts.oscar.academy=true"],
            check=False,
        )
        nids = [line.strip() for line in n_res.stdout.splitlines() if line.strip()]
        for nid in nids:
            if self.cfg.proxy_container:
                self._docker(["network", "disconnect", "-f", nid, self.cfg.proxy_container], check=False)
            self._docker(["network", "rm", nid], check=False)
            removed += 1

        v_res = self._docker(
            ["volume", "ls", "-q", "--filter", "label=com.botts.oscar.academy=true"],
            check=False,
        )
        vols = [line.strip() for line in v_res.stdout.splitlines() if line.strip()]
        if vols:
            self._docker(["volume", "rm", "-f", *vols], check=False)
            removed += len(vols)

        sessions_root = os.path.join(self.cfg.runtime_dir, "sessions")
        try:
            dfd = open_safe_dir(sessions_root, create=False)
        except OSError:
            dfd = -1
        if dfd != -1:
            try:
                for entry in os.listdir(dfd):
                    if USER_HASH_RE.match(entry):
                        _shred_dir_at(dfd, entry)
                        removed += 1
            finally:
                os.close(dfd)

        self.persist_sessions_snapshot()
        return removed

    def reap_expired_once(self, now: Optional[float] = None) -> list[str]:
        """Reap any sessions exceeding idle TTL, max TTL, or whose container exited."""
        ts = time.time() if now is None else now
        expired: list[tuple[str, str]] = []
        ready_hashes: list[str] = []
        with self.lock:
            drain_expired = self.draining and self.drain_deadline > 0 and ts >= self.drain_deadline
            for h, rec in list(self.sessions.items()):
                if drain_expired:
                    expired.append((h, "drain_deadline_reached"))
                elif (ts - rec.last_touch) >= self.cfg.idle_ttl_seconds:
                    expired.append((h, "idle_ttl_expired"))
                elif (ts - rec.started_at) >= self.cfg.max_ttl_seconds:
                    expired.append((h, "max_ttl_expired"))
                elif rec.status == "ready":
                    ready_hashes.append(h)

        # Verify ready containers are still running.
        for h in ready_hashes:
            if any(eh == h for eh, _ in expired):
                continue
            res = self._docker(
                ["inspect", "--format", "{{.State.Running}}", self.oscar_container(h)],
                check=False,
                timeout=5.0,
            )
            if res.returncode != 0 or res.stdout.strip().lower() != "true":
                expired.append((h, "container_exited"))

        reaped: list[str] = []
        for h, reason in expired:
            LOG.info("Reaping session %s (%s)", h, reason)
            self.op_stop(h, async_teardown=False)
            reaped.append(h)
        return reaped

    def start_reaper(self) -> None:
        self._stop_event.clear()

        def _loop() -> None:
            while not self._stop_event.wait(self.cfg.reaper_interval_seconds):
                try:
                    self.reap_expired_once()
                except Exception as exc:
                    LOG.warning("Reaper sweep error: %s", exc)

        self._reaper_thread = threading.Thread(target=_loop, name="academy-reaper", daemon=True)
        self._reaper_thread.start()

    def shutdown_all(self) -> None:
        self._stop_event.set()
        with self.lock:
            hashes = list(self.sessions.keys())
            self.sessions.clear()
        for h in hashes:
            self._teardown_session_resources(h)
        self.cleanup_orphans()


class _UnixRPCHandler(socketserver.StreamRequestHandler):
    def _peer_uid(self) -> Optional[int]:
        try:
            so_peercred = getattr(socket, "SO_PEERCRED", None)
            if so_peercred is None:
                return None
            raw_cred = self.connection.getsockopt(socket.SOL_SOCKET, so_peercred, struct.calcsize("3i"))
            _pid, uid, _gid = struct.unpack("3i", raw_cred)
            return uid
        except OSError:
            return None

    def handle(self) -> None:
        try:
            self.connection.settimeout(15.0)
            raw = self.rfile.readline(MAX_REQUEST_BYTES + 1)
            if not raw:
                return
            manager: AcademyManager = self.server.manager  # type: ignore[attr-defined]
            resp = manager.handle_request(raw, peer_uid=self._peer_uid())
            out = (json.dumps(resp) + "\n").encode("utf-8")
            self.wfile.write(out)
            self.wfile.flush()
        except Exception as exc:
            LOG.warning("Unix RPC handler error: %s", exc)


class AcademyUnixServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 256

    def __init__(self, socket_path: str, manager: AcademyManager) -> None:
        self.manager = manager
        super().__init__(socket_path, _UnixRPCHandler)


def serve_agent(cfg: AgentConfig) -> int:
    sock_dir = os.path.dirname(os.path.abspath(cfg.socket_path))
    sock_leaf = os.path.basename(os.path.abspath(cfg.socket_path))
    _assert_leaf(sock_leaf)

    dfd = open_safe_dir(sock_dir, create=True, mode=0o750, gid=cfg.socket_gid)
    try:
        try:
            st = os.stat(sock_leaf, dir_fd=dfd, follow_symlinks=False)
            if stat.S_ISSOCK(st.st_mode) or stat.S_ISLNK(st.st_mode):
                os.unlink(sock_leaf, dir_fd=dfd)
            else:
                raise RuntimeError(f"Refusing to remove non-socket file at {cfg.socket_path}")
        except FileNotFoundError:
            pass
    finally:
        os.close(dfd)

    manager = AcademyManager(cfg)
    cleaned = manager.cleanup_orphans()
    if cleaned:
        LOG.info("Cleaned %d orphaned Academy resource(s) on startup", cleaned)

    server = AcademyUnixServer(cfg.socket_path, manager)
    if os.geteuid() == 0:
        os.chown(cfg.socket_path, 0, cfg.socket_gid)
        os.chmod(cfg.socket_path, 0o660)
    else:
        os.chmod(cfg.socket_path, 0o600)

    manager.start_reaper()

    def _handle_signal(signum: int, _frame: Any) -> None:
        LOG.info("Received signal %d; shutting down OSCAR Academy agent", signum)
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    resolved_sop = resolve_org_sop_mount(cfg.org_sop_file, log_warnings=True)
    if resolved_sop is not None:
        LOG.info(
            "Organization SOP mount enabled -> %s (read-only)",
            CONTAINER_ORG_SOP_PATH,
        )

    LOG.info(
        "OSCAR Academy host agent listening on %s (max_sessions=%d, idle_ttl=%ds, max_ttl=%ds, org_sop_configured=%s)",
        cfg.socket_path,
        cfg.max_sessions,
        cfg.idle_ttl_seconds,
        cfg.max_ttl_seconds,
        resolved_sop is not None,
    )
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()
        manager.shutdown_all()
        try:
            os.unlink(cfg.socket_path)
        except OSError:
            pass
    return 0


def parse_args(argv: list[str]) -> tuple[AgentConfig, bool]:
    parser = argparse.ArgumentParser(description="OSCAR Academy Host Session Orchestrator Daemon")
    parser.add_argument("--socket", default=os.environ.get("ACADEMY_AGENT_SOCKET", "/run/oscar-academy/control/agent.sock"))
    parser.add_argument("--runtime-dir", default=os.environ.get("ACADEMY_RUNTIME_DIR", "/run/oscar-academy"))
    parser.add_argument("--max-sessions", type=int, default=int(os.environ.get("ACADEMY_MAX_SESSIONS", "4")))
    parser.add_argument("--idle-ttl-minutes", type=int, default=int(os.environ.get("ACADEMY_IDLE_TTL_MINUTES", "30")))
    parser.add_argument("--max-ttl-minutes", type=int, default=int(os.environ.get("ACADEMY_MAX_TTL_MINUTES", "240")))
    parser.add_argument("--per-session-ram-mib", type=int, default=int(os.environ.get("ACADEMY_PER_SESSION_RAM_MIB", "2048")))
    parser.add_argument("--reserve-ram-mib", type=int, default=int(os.environ.get("ACADEMY_RESERVE_RAM_MIB", "3072")))
    parser.add_argument(
        "--allow-low-memory",
        action="store_true",
        default=os.environ.get("ACADEMY_ALLOW_LOW_MEMORY", "false").lower() in ("1", "true", "yes"),
    )
    parser.add_argument("--oscar-version", default=os.environ.get("OSCAR_VERSION", "local"))
    parser.add_argument("--postgis-platform", default=os.environ.get("OSCAR_POSTGIS_PLATFORM", "linux/amd64"))
    parser.add_argument("--timezone", default=os.environ.get("OSCAR_TIMEZONE", "UTC"))
    parser.add_argument("--trainee-role", default=os.environ.get("OSCAR_ACADEMY_TRAINEE_ROLE", "admin"))
    parser.add_argument("--initial-track", default=os.environ.get("OSCAR_ACADEMY_INITIAL_TRACK", "operator"))
    parser.add_argument("--java-opts", default=os.environ.get("OSCAR_ACADEMY_JAVA_OPTS", DEFAULT_JAVA_OPTS))
    parser.add_argument("--proxy-container", default=os.environ.get("ACADEMY_PROXY_CONTAINER", "oscar-academy-proxy"))
    parser.add_argument("--docker-bin", default=os.environ.get("ACADEMY_DOCKER_BIN", "docker"))
    parser.add_argument("--meminfo-file", default=os.environ.get("ACADEMY_MEMINFO_FILE", "/proc/meminfo"))
    parser.add_argument("--zfs-arcstats-file", default=os.environ.get("ACADEMY_ZFS_ARCSTATS_FILE", "/proc/spl/kstat/zfs/arcstats"))
    parser.add_argument(
        "--reaper-interval-seconds",
        type=float,
        default=float(os.environ.get("ACADEMY_REAPER_INTERVAL_SECONDS", "15")),
    )
    parser.add_argument(
        "--boot-poll-interval-seconds",
        type=float,
        default=float(os.environ.get("ACADEMY_BOOT_POLL_INTERVAL_SECONDS", "1.0")),
    )
    parser.add_argument(
        "--boot-timeout-seconds",
        type=float,
        default=float(os.environ.get("ACADEMY_BOOT_TIMEOUT_SECONDS", "180")),
    )
    parser.add_argument(
        "--pg-timeout-seconds",
        type=float,
        default=float(os.environ.get("ACADEMY_PG_TIMEOUT_SECONDS", "60")),
    )
    parser.add_argument("--socket-gid", type=int, default=int(os.environ.get("ACADEMY_PROXY_GID", "10004")))
    parser.add_argument("--org-sop-file", default=os.environ.get("ACADEMY_ORG_SOP_FILE", ""))
    parser.add_argument("--cleanup-orphans", action="store_true", help="Remove orphaned Academy resources and exit")

    ns = parser.parse_args(argv)
    if ns.max_sessions < 1 or ns.max_sessions > 64:
        parser.error("--max-sessions must be between 1 and 64")
    if ns.trainee_role not in SAFE_ROLE_VALUES:
        parser.error(f"--trainee-role must be one of {sorted(SAFE_ROLE_VALUES)}")
    if ns.initial_track not in SAFE_TRACK_VALUES:
        parser.error(f"--initial-track must be one of {sorted(SAFE_TRACK_VALUES)}")

    cfg = AgentConfig(
        socket_path=ns.socket,
        runtime_dir=ns.runtime_dir,
        max_sessions=ns.max_sessions,
        idle_ttl_seconds=max(5, ns.idle_ttl_minutes * 60),
        max_ttl_seconds=max(15, ns.max_ttl_minutes * 60),
        per_session_ram_mib=max(256, ns.per_session_ram_mib),
        reserve_ram_mib=max(0, ns.reserve_ram_mib),
        allow_low_memory=ns.allow_low_memory,
        oscar_version=ns.oscar_version,
        postgis_platform=ns.postgis_platform,
        timezone=ns.timezone,
        trainee_role=ns.trainee_role,
        initial_track=ns.initial_track,
        java_opts=ns.java_opts,
        proxy_container=ns.proxy_container,
        docker_bin=ns.docker_bin,
        meminfo_file=ns.meminfo_file,
        zfs_arcstats_file=ns.zfs_arcstats_file,
        reaper_interval_seconds=max(0.1, ns.reaper_interval_seconds),
        boot_poll_interval_seconds=max(0.05, ns.boot_poll_interval_seconds),
        boot_timeout_seconds=max(5.0, ns.boot_timeout_seconds),
        pg_timeout_seconds=max(5.0, ns.pg_timeout_seconds),
        socket_gid=ns.socket_gid,
        org_sop_file=ns.org_sop_file,
    )
    return cfg, ns.cleanup_orphans


def main(argv: Optional[list[str]] = None) -> int:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    cfg, cleanup_only = parse_args(sys.argv[1:] if argv is None else argv)
    if cleanup_only:
        manager = AcademyManager(cfg)
        removed = manager.cleanup_orphans()
        LOG.info("Orphan cleanup removed %d Academy resource(s)", removed)
        return 0
    return serve_agent(cfg)


if __name__ == "__main__":
    raise SystemExit(main())
