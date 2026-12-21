#!/usr/bin/env python3
"""OSCAR Cross-Platform Guided Installer Core Library (Zero Third-Party Dependencies).

Provides:
  1. Pure-Python RFC 8032 Ed25519 detached signature verification (works identically
     on macOS LibreSSL, Ubuntu OpenSSL, and minimal environments with zero pip packages).
  2. Enterprise-proxy-aware, resumable HTTPS downloader (prefers native `curl` to honor
     macOS Keychain / Linux CA store / corporate HTTPS_PROXY) with dynamic Ubuntu LTS
     SHA256SUMS discovery and zero-rate-limit GitHub Release download + Ed25519/SHA-256 verification.
  3. Self-contained offline 11-language (+ Arabic/Urdu RTL) interactive HTML Handover Guide
     generator (confidential local 0600 copy AND zero-secret USB field copy).
  4. Pure-Python ISO/IEC 18004 QR code generator for the Headless Appliance Console.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import pathlib
import re
import secrets
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable, Dict, List, Optional, Tuple

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
LOCALES_DIR = SCRIPT_DIR / "locales"

DEFAULT_GITHUB_BASE = "https://github.com/ORNL/oscar"
DEFAULT_UBUNTU_BASE = "https://releases.ubuntu.com"

# ---------------------------------------------------------------------------
# 1. Pure-Python RFC 8032 Ed25519 Detached Signature Verification
# ---------------------------------------------------------------------------

_ED_P = (1 << 255) - 19
_ED_L = (1 << 252) + 27742317777372353535851937790883648493
_ED_D = (-121665 * pow(121666, _ED_P - 2, _ED_P)) % _ED_P
_ED_I = pow(2, (_ED_P - 1) // 4, _ED_P)
_ED_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")


def _ed_xrecover(y: int) -> int:
    p = _ED_P
    xx = (y * y - 1) * pow((_ED_D * y * y + 1) % p, p - 2, p) % p
    x = pow(xx, (p + 3) // 8, p)
    if (x * x - xx) % p != 0:
        x = (x * _ED_I) % p
    if (x * x - xx) % p != 0:
        raise ValueError("Invalid Ed25519 point encoding")
    if x % 2 != 0:
        x = p - x
    return x


def _ed_point_add(
    p1: Tuple[int, int, int, int], p2: Tuple[int, int, int, int]
) -> Tuple[int, int, int, int]:
    p = _ED_P
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = ((y1 - x1) * (y2 - x2)) % p
    b = ((y1 + x1) * (y2 + x2)) % p
    c = (2 * _ED_D * t1 * t2) % p
    d = (2 * z1 * z2) % p
    e = (b - a) % p
    f = (d - c) % p
    g = (d + c) % p
    h = (b + a) % p
    return ((e * f) % p, (g * h) % p, (f * g) % p, (e * h) % p)


def _ed_scalar_mult(
    pt: Tuple[int, int, int, int], e: int
) -> Tuple[int, int, int, int]:
    q = (0, 1, 1, 0)
    cur = pt
    while e > 0:
        if e & 1:
            q = _ed_point_add(q, cur)
        cur = _ed_point_add(cur, cur)
        e >>= 1
    return q


def _ed_decode_point(raw: bytes) -> Tuple[int, int, int, int]:
    if len(raw) != 32:
        raise ValueError("Ed25519 encoded point must be 32 bytes")
    y_int = int.from_bytes(raw, "little")
    sign = (y_int >> 255) & 1
    y = y_int & ((1 << 255) - 1)
    if y >= _ED_P:
        raise ValueError("Ed25519 point y >= p")
    x = _ed_xrecover(y)
    if x == 0 and sign == 1:
        raise ValueError("Non-canonical Ed25519 point encoding")
    if (x & 1) != sign:
        x = _ED_P - x
    return (x, y, 1, (x * y) % _ED_P)


def _ed_points_equal(
    p1: Tuple[int, int, int, int], p2: Tuple[int, int, int, int]
) -> bool:
    p = _ED_P
    x1, y1, z1, _ = p1
    x2, y2, z2, _ = p2
    return ((x1 * z2 - x2 * z1) % p == 0) and ((y1 * z2 - y2 * z1) % p == 0)


_ED_BY = (4 * pow(5, _ED_P - 2, _ED_P)) % _ED_P
_ED_BX = _ed_xrecover(_ED_BY)
if (_ED_BX & 1) != 0:
    _ED_BX = _ED_P - _ED_BX
_ED_BASE = (_ED_BX, _ED_BY, 1, (_ED_BX * _ED_BY) % _ED_P)


def parse_ed25519_pem_pubkeys(pem_path: pathlib.Path) -> List[bytes]:
    text = pem_path.read_text(encoding="utf-8", errors="strict")
    blocks = re.findall(
        r"-----BEGIN PUBLIC KEY-----\r?\n([\s\S]*?)-----END PUBLIC KEY-----",
        text,
    )
    if not blocks:
        raise ValueError(f"No PEM PUBLIC KEY block found in {pem_path}")
    if len(blocks) > 16:
        raise ValueError(f"Refused key bundle with {len(blocks)} keys (max 16)")
    keys: List[bytes] = []
    for blk in blocks:
        der = base64.b64decode("".join(blk.split()), validate=True)
        if len(der) != 44 or not der.startswith(_ED_SPKI_PREFIX):
            raise ValueError(f"Unsupported non-Ed25519 SPKI public key in {pem_path}")
        keys.append(der[12:])
    return keys


def parse_ed25519_signature(sig_path: pathlib.Path) -> bytes:
    raw = sig_path.read_bytes()
    if len(raw) == 64:
        return raw
    try:
        decoded = base64.b64decode(raw.decode("ascii").strip(), validate=True)
    except Exception as exc:
        raise ValueError(f"Invalid Ed25519 signature file {sig_path}: {exc}") from exc
    if len(decoded) != 64:
        raise ValueError(f"Invalid Ed25519 signature length: {len(decoded)} bytes")
    return decoded


def verify_ed25519_file(
    file_path: pathlib.Path, sig_path: pathlib.Path, pubkey_pem_path: pathlib.Path
) -> bool:
    """Verify a detached RFC 8032 Ed25519 signature against 1..16 PEM public keys."""
    sig = parse_ed25519_signature(sig_path)
    r_bytes = sig[:32]
    s_int = int.from_bytes(sig[32:], "little")
    if s_int >= _ED_L:
        return False
    try:
        r_pt = _ed_decode_point(r_bytes)
    except ValueError:
        return False

    pubkeys = parse_ed25519_pem_pubkeys(pubkey_pem_path)
    sb_pt = _ed_scalar_mult(_ED_BASE, s_int)

    for pk_bytes in pubkeys:
        try:
            a_pt = _ed_decode_point(pk_bytes)
        except ValueError:
            continue
        h = hashlib.sha512()
        h.update(r_bytes)
        h.update(pk_bytes)
        with open(file_path, "rb") as fh:
            while True:
                chunk = fh.read(1024 * 1024)
                if not chunk:
                    break
                h.update(chunk)
        k_int = int.from_bytes(h.digest(), "little") % _ED_L
        rhs = _ed_point_add(r_pt, _ed_scalar_mult(a_pt, k_int))
        if _ed_points_equal(sb_pt, rhs):
            return True
    return False


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------------------
# 2. Enterprise-Proxy-Aware, Resumable, Verified Downloader
# ---------------------------------------------------------------------------


def default_cache_dir() -> pathlib.Path:
    env_dir = os.environ.get("OSCAR_INSTALLER_CACHE_DIR", "").strip()
    if env_dir:
        p = pathlib.Path(env_dir)
    elif sys.platform == "darwin":
        p = pathlib.Path.home() / "Library" / "Caches" / "OSCAR-Installer"
    else:
        xdg = os.environ.get("XDG_CACHE_HOME", "").strip()
        base = pathlib.Path(xdg) if xdg else (pathlib.Path.home() / ".cache")
        p = base / "oscar-installer"
    p.mkdir(parents=True, exist_ok=True)
    return p


def resolve_bundled_pubkey() -> pathlib.Path:
    candidates = [
        pathlib.Path(os.environ["OSCAR_RELEASE_SIGNING_PUBKEY"])
        if os.environ.get("OSCAR_RELEASE_SIGNING_PUBKEY")
        else None,
        SCRIPT_DIR / "release-signing-pubkey.pem",
        SCRIPT_DIR.parent / "release-signing-pubkey.pem",
        pathlib.Path("/etc/oscar/release-signing-pubkey.pem"),
    ]
    for c in candidates:
        if c and c.is_file() and not c.is_symlink():
            return c
    raise FileNotFoundError(
        "Bundled release-signing-pubkey.pem not found; refusing unverified download."
    )


def resolve_bundled_version() -> str:
    vf = SCRIPT_DIR / "VERSION"
    if vf.is_file():
        v = vf.read_text(encoding="utf-8").strip().lstrip("v")
        if re.match(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$", v):
            return v
    env_ex = SCRIPT_DIR.parent / ".env.example"
    if env_ex.is_file():
        for line in env_ex.read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.startswith("OSCAR_VERSION="):
                v = line.split("=", 1)[1].strip().lstrip("v")
                if re.match(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$", v):
                    return v
    return ""


def _allow_custom_urls() -> bool:
    return os.environ.get("OSCAR_INSTALLER_ALLOW_CUSTOM_URLS", "0") == "1"


def _assert_safe_url(url: str) -> None:
    parsed = urllib.parse.urlparse(url)
    if _allow_custom_urls():
        if parsed.scheme not in ("https", "http"):
            raise ValueError(f"Unsupported URL scheme: {url}")
        return
    if parsed.scheme != "https":
        raise ValueError(f"Refusing non-HTTPS URL: {url}")


def fetch_text_url(url: str, timeout: int = 30) -> str:
    _assert_safe_url(url)
    curl_bin = shutil.which("curl")
    if curl_bin:
        cmd = [
            curl_bin,
            "-fsSL",
            "--connect-timeout",
            "15",
            "--max-time",
            str(timeout),
            "--retry",
            "3",
            "--retry-delay",
            "2",
            "-A",
            "OSCAR-GuidedInstaller/4.5",
        ]
        if not _allow_custom_urls():
            cmd.extend(["--proto", "=https", "--proto-redir", "=https"])
        cmd.extend(["--noproxy", "127.0.0.1,localhost", url])
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode == 0:
            return res.stdout
        raise RuntimeError(
            f"Download failed for {url}: {(res.stderr or '').strip() or f'curl exit {res.returncode}'}"
        )
    req = urllib.request.Request(url, headers={"User-Agent": "OSCAR-GuidedInstaller/4.5"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", errors="replace")


def discover_latest_oscar_version(github_base: Optional[str] = None) -> str:
    """Resolve latest OSCAR release version with zero GitHub API rate-limit usage (follows /releases/latest 302)."""
    base = (github_base or os.environ.get("OSCAR_INSTALLER_GITHUB_BASE") or DEFAULT_GITHUB_BASE).rstrip("/")
    latest_url = f"{base}/releases/latest"
    _assert_safe_url(latest_url)
    curl_bin = shutil.which("curl")
    final_url = ""
    if curl_bin:
        cmd = [
            curl_bin,
            "-fsSL",
            "-o",
            os.devnull,
            "-w",
            "%{url_effective}",
            "--connect-timeout",
            "15",
            "--max-time",
            "25",
            "-A",
            "OSCAR-GuidedInstaller/4.5",
        ]
        if not _allow_custom_urls():
            cmd.extend(["--proto", "=https", "--proto-redir", "=https"])
        cmd.append(latest_url)
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode == 0:
            final_url = res.stdout.strip()
    if not final_url:
        req = urllib.request.Request(latest_url, headers={"User-Agent": "OSCAR-GuidedInstaller/4.5"})
        with urllib.request.urlopen(req, timeout=25) as resp:
            final_url = resp.geturl()
    m = re.search(r"/releases/tag/v?([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)$", final_url)
    if not m:
        bundled = resolve_bundled_version()
        if bundled:
            return bundled
        raise RuntimeError(f"Could not determine latest OSCAR release version from {final_url}")
    return m.group(1)


def _version_tuple(ver_str: str) -> Tuple[int, ...]:
    return tuple(int(p) for p in ver_str.split(".") if p.isdigit())


def discover_ubuntu_iso(
    ubuntu_series: str = "26.04",
    profile: str = "server",
    ubuntu_base: Optional[str] = None,
) -> Dict[str, str]:
    """Fetch official Ubuntu SHA256SUMS and pick the newest matching point release ISO."""
    if ubuntu_series not in ("26.04", "24.04"):
        raise ValueError(f"Unsupported Ubuntu LTS series: {ubuntu_series}")
    if profile not in ("server", "desktop"):
        raise ValueError(f"Unsupported profile: {profile}")
    base = (ubuntu_base or os.environ.get("OSCAR_INSTALLER_UBUNTU_BASE") or DEFAULT_UBUNTU_BASE).rstrip("/")
    sums_url = f"{base}/{ubuntu_series}/SHA256SUMS"
    sums_text = fetch_text_url(sums_url, timeout=30)
    flavor = "live-server" if profile == "server" else "desktop"
    escaped_series = re.escape(ubuntu_series)
    pattern = re.compile(
        rf"^([0-9a-f]{{64}})\s+\*?(ubuntu-({escaped_series}(?:\.\d+)*)-{flavor}-amd64\.iso)$",
        re.M | re.I,
    )
    matches = []
    for m in pattern.finditer(sums_text):
        sha, filename, full_ver = m.group(1).lower(), m.group(2), m.group(3)
        matches.append((_version_tuple(full_ver), filename, sha, full_ver))
    if not matches:
        raise RuntimeError(
            f"No {flavor} amd64 ISO found in {sums_url}. Check network access or choose a local ISO."
        )
    matches.sort(key=lambda item: item[0])
    _, filename, sha, full_ver = matches[-1]
    return {
        "series": ubuntu_series,
        "version": full_ver,
        "profile": profile,
        "filename": filename,
        "sha256": sha,
        "url": f"{base}/{ubuntu_series}/{filename}",
    }


def _head_content_length(url: str) -> int:
    _assert_safe_url(url)
    curl_bin = shutil.which("curl")
    if curl_bin:
        cmd = [curl_bin, "-fsSIL", "--connect-timeout", "10", "--max-time", "20", "-A", "OSCAR-GuidedInstaller/4.5"]
        if not _allow_custom_urls():
            cmd.extend(["--proto", "=https", "--proto-redir", "=https"])
        cmd.extend(["--noproxy", "127.0.0.1,localhost", url])
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode == 0:
            lengths = re.findall(r"(?im)^content-length:\s*(\d+)\s*$", res.stdout)
            if lengths:
                return int(lengths[-1])
    return 0


def check_free_space_bytes(path: pathlib.Path, needed_bytes: int) -> None:
    target = path if path.is_dir() else path.parent
    target.mkdir(parents=True, exist_ok=True)
    usage = shutil.disk_usage(target)
    if usage.free < needed_bytes:
        avail_gb = usage.free / (1024 ** 3)
        need_gb = needed_bytes / (1024 ** 3)
        raise RuntimeError(
            f"Insufficient free disk space in {target}: {avail_gb:.1f} GB available, need at least {need_gb:.1f} GB."
        )


def download_file_resumable(
    url: str,
    dest_path: pathlib.Path,
    expected_sha256: Optional[str] = None,
    progress_cb: Optional[Callable[[int, int, float], None]] = None,
) -> pathlib.Path:
    """Download a file with HTTP Range resume, proxy/CA support via curl, and optional SHA-256 check."""
    _assert_safe_url(url)
    dest_path.parent.mkdir(parents=True, exist_ok=True)
    sha_marker = dest_path.parent / f"{dest_path.name}.verified.sha256"

    if dest_path.is_file() and expected_sha256:
        cached_ok = False
        if sha_marker.is_file():
            marker_val = sha_marker.read_text(encoding="utf-8", errors="ignore").strip().lower()
            if marker_val == expected_sha256.lower():
                actual = sha256_file(dest_path)
                if actual == expected_sha256.lower():
                    cached_ok = True
        else:
            if sha256_file(dest_path) == expected_sha256.lower():
                sha_marker.write_text(expected_sha256.lower() + "\n", encoding="utf-8")
                cached_ok = True
        if cached_ok:
            sz = dest_path.stat().st_size
            if progress_cb:
                progress_cb(sz, sz, 0.0)
            return dest_path

    total_bytes = _head_content_length(url)
    if total_bytes > 0:
        check_free_space_bytes(dest_path.parent, total_bytes + 512 * 1024 * 1024)

    part_path = dest_path.parent / f"{dest_path.name}.part"
    curl_bin = shutil.which("curl")
    start_ts = time.monotonic()

    if curl_bin:
        cmd = [
            curl_bin,
            "-fSL",
            "-C",
            "-",
            "--connect-timeout",
            "15",
            "--retry",
            "4",
            "--retry-delay",
            "2",
            "-A",
            "OSCAR-GuidedInstaller/4.5",
            "-o",
            str(part_path),
        ]
        if not _allow_custom_urls():
            cmd.extend(["--proto", "=https", "--proto-redir", "=https"])
        cmd.extend(["--noproxy", "127.0.0.1,localhost", url])

        proc = subprocess.Popen(
            cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True
        )
        start_size = part_path.stat().st_size if part_path.is_file() else 0
        while proc.poll() is None:
            cur = part_path.stat().st_size if part_path.is_file() else 0
            elapsed = max(0.1, time.monotonic() - start_ts)
            speed = max(0.0, (cur - start_size) / elapsed)
            if progress_cb:
                progress_cb(cur, total_bytes, speed)
            time.sleep(0.4)
        stderr_out = (proc.stderr.read() if proc.stderr else "").strip()
        if proc.returncode != 0:
            # Handle range-not-satisfiable (HTTP 416) by resetting stale .part once
            if "416" in stderr_out and part_path.is_file():
                part_path.unlink(missing_ok=True)
                return download_file_resumable(url, dest_path, expected_sha256, progress_cb)
            raise RuntimeError(f"Download failed for {url}: {stderr_out or f'curl exit {proc.returncode}'}")
    else:
        existing = part_path.stat().st_size if part_path.is_file() else 0
        headers = {"User-Agent": "OSCAR-GuidedInstaller/4.5"}
        if existing > 0:
            headers["Range"] = f"bytes={existing}-"
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=60) as resp:
            status = getattr(resp, "status", 200)
            mode = "ab" if (existing > 0 and status == 206) else "wb"
            done = existing if mode == "ab" else 0
            cl = resp.headers.get("Content-Length")
            if cl and cl.isdigit():
                total_bytes = done + int(cl)
            with open(part_path, mode) as fh:
                while True:
                    chunk = resp.read(1024 * 1024)
                    if not chunk:
                        break
                    fh.write(chunk)
                    done += len(chunk)
                    elapsed = max(0.1, time.monotonic() - start_ts)
                    if progress_cb:
                        progress_cb(done, total_bytes, (done - existing) / elapsed)

    if expected_sha256:
        actual = sha256_file(part_path)
        if actual != expected_sha256.lower():
            part_path.unlink(missing_ok=True)
            raise RuntimeError(
                f"SHA-256 verification FAILED for {dest_path.name} (expected {expected_sha256}, got {actual}). Corrupted partial file removed."
            )
        sha_marker.write_text(expected_sha256.lower() + "\n", encoding="utf-8")

    os.replace(part_path, dest_path)
    final_sz = dest_path.stat().st_size
    if progress_cb:
        progress_cb(final_sz, final_sz, 0.0)
    return dest_path


def download_and_verify_oscar_asset(
    asset_kind: str = "offline-full",
    version: Optional[str] = None,
    cache_dir: Optional[pathlib.Path] = None,
    github_base: Optional[str] = None,
    pubkey_path: Optional[pathlib.Path] = None,
    progress_cb: Optional[Callable[[int, int, float], None]] = None,
) -> Dict[str, str]:
    """Download an OSCAR release asset and cryptographically verify BOTH Ed25519 signature and SHA-256."""
    cdir = cache_dir or default_cache_dir()
    base = (github_base or os.environ.get("OSCAR_INSTALLER_GITHUB_BASE") or DEFAULT_GITHUB_BASE).rstrip("/")
    pk = pubkey_path or resolve_bundled_pubkey()
    ver = (version or "").strip().lstrip("v") or resolve_bundled_version() or discover_latest_oscar_version(base)

    if asset_kind == "offline-full":
        asset_name = f"oscar-{ver}-ubuntu-x86_64-offline-full.zip"
    elif asset_kind == "standard":
        asset_name = f"oscar-{ver}.zip"
    else:
        raise ValueError(f"Unsupported OSCAR asset_kind: {asset_kind}")

    dl_base = f"{base}/releases/download/v{ver}"
    sums_name = f"OSCAR-{ver}-SHA256SUMS.txt"
    sums_path = cdir / sums_name
    sums_sig_path = cdir / f"{sums_name}.sig"

    # Step A: Fetch and Ed25519-verify the release manifest (OSCAR-<ver>-SHA256SUMS.txt + .sig)
    download_file_resumable(f"{dl_base}/{sums_name}", sums_path)
    download_file_resumable(f"{dl_base}/{sums_name}.sig", sums_sig_path)
    if not verify_ed25519_file(sums_path, sums_sig_path, pk):
        sums_path.unlink(missing_ok=True)
        sums_sig_path.unlink(missing_ok=True)
        raise RuntimeError(
            f"Ed25519 signature verification FAILED for {sums_name} against pinned key {pk.name}!"
        )

    expected_sha = ""
    for line in sums_path.read_text(encoding="utf-8", errors="strict").splitlines():
        m = re.match(r"^([0-9a-f]{64})\s+\*?(.+)$", line.strip(), re.I)
        if m and m.group(2).strip() == asset_name:
            expected_sha = m.group(1).lower()
            break
    if not expected_sha:
        raise RuntimeError(f"Asset {asset_name} was not listed in verified {sums_name}.")

    # Step B: Download the asset + its detached .sig and verify BOTH SHA-256 and Ed25519
    asset_path = cdir / asset_name
    asset_sig_path = cdir / f"{asset_name}.sig"
    download_file_resumable(f"{dl_base}/{asset_name}.sig", asset_sig_path)
    download_file_resumable(
        f"{dl_base}/{asset_name}", asset_path, expected_sha256=expected_sha, progress_cb=progress_cb
    )
    if not verify_ed25519_file(asset_path, asset_sig_path, pk):
        asset_path.unlink(missing_ok=True)
        asset_sig_path.unlink(missing_ok=True)
        raise RuntimeError(
            f"Ed25519 detached signature verification FAILED for {asset_name} against {pk.name}!"
        )

    return {
        "version": ver,
        "filename": asset_name,
        "path": str(asset_path),
        "sha256": expected_sha,
        "sigPath": str(asset_sig_path),
        "sumsPath": str(sums_path),
        "verified": "ed25519+sha256",
    }


def inspect_local_cache(
    profile: str = "server",
    ubuntu_series: str = "26.04",
    version: Optional[str] = None,
    cache_dir: Optional[pathlib.Path] = None,
) -> Dict[str, Any]:
    cdir = cache_dir or default_cache_dir()
    flavor = "live-server" if profile == "server" else "desktop"
    ver = (version or "").strip().lstrip("v") or resolve_bundled_version()
    iso_cands = sorted(
        cdir.glob(f"ubuntu-{ubuntu_series}*-{flavor}-amd64.iso"),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    iso_cached = None
    for p in iso_cands:
        if (cdir / f"{p.name}.verified.sha256").is_file():
            iso_cached = str(p)
            break
    bundle_cached = None
    if ver:
        bp = cdir / f"oscar-{ver}-ubuntu-x86_64-offline-full.zip"
        if bp.is_file() and (cdir / f"{bp.name}.verified.sha256").is_file():
            bundle_cached = str(bp)
    local_zip_cached = None
    if ver:
        lz = cdir / f"oscar-{ver}.zip"
        if lz.is_file() and (cdir / f"{lz.name}.verified.sha256").is_file():
            local_zip_cached = str(lz)
    return {
        "cacheDir": str(cdir),
        "isoCached": iso_cached,
        "bundleCached": bundle_cached,
        "localZipCached": local_zip_cached,
        "readyForUsb": bool(iso_cached and bundle_cached),
        "readyForLocal": bool(local_zip_cached),
    }


# ---------------------------------------------------------------------------
# 3. Pure-Python ISO/IEC 18004 QR Code Generator (Versions 1..6, ECC L, Byte)
# ---------------------------------------------------------------------------

_QR_GF_EXP = [0] * 512
_QR_GF_LOG = [0] * 256
_x = 1
for _i in range(255):
    _QR_GF_EXP[_i] = _x
    _QR_GF_LOG[_x] = _i
    _x <<= 1
    if _x & 0x100:
        _x ^= 0x11D
for _i in range(255, 512):
    _QR_GF_EXP[_i] = _QR_GF_EXP[_i - 255]

# Version -> (size, data_codewords_L, ec_codewords_L, alignment_centers)
_QR_SPEC: Dict[int, Tuple[int, int, int, List[int]]] = {
    1: (21, 19, 7, []),
    2: (25, 34, 10, [6, 18]),
    3: (29, 55, 15, [6, 22]),
    4: (33, 80, 20, [6, 26]),
    5: (37, 108, 26, [6, 30]),
    6: (41, 136, 18, [6, 34]),  # Version 6-L has 2 blocks of (68 data, 18 ec)
}


def _qr_gf_mul(a: int, b: int) -> int:
    if a == 0 or b == 0:
        return 0
    return _QR_GF_EXP[_QR_GF_LOG[a] + _QR_GF_LOG[b]]


def _qr_rs_ec(data: List[int], ec_count: int) -> List[int]:
    gen = [1]
    for i in range(ec_count):
        nxt = [0] * (len(gen) + 1)
        factor = _QR_GF_EXP[i]
        for j, coeff in enumerate(gen):
            nxt[j] ^= coeff
            nxt[j + 1] ^= _qr_gf_mul(coeff, factor)
        gen = nxt
    rem = list(data) + [0] * ec_count
    for i in range(len(data)):
        lead = rem[i]
        if lead != 0:
            for j in range(1, len(gen)):
                rem[i + j] ^= _qr_gf_mul(gen[j], lead)
    return rem[len(data) :]


def _qr_format_bits(mask: int) -> int:
    # ECC Level L = 01
    data = (0b01 << 3) | mask
    rem = data << 10
    for i in range(4, -1, -1):
        if rem & (1 << (i + 10)):
            rem ^= 0x537 << i
    return ((data << 10) | rem) ^ 0x5412


def generate_qr_matrix(text: str) -> List[List[bool]]:
    raw = text.encode("utf-8")
    chosen_ver = None
    for ver in range(1, 7):
        _, data_cw, _, _ = _QR_SPEC[ver]
        # 4-bit mode (0100) + 8-bit length + bytes + 4-bit terminator
        if len(raw) + 2 <= data_cw:
            chosen_ver = ver
            break
    if chosen_ver is None:
        raise ValueError("QR text too long (max ~134 bytes)")

    size, data_cw, ec_cw, align = _QR_SPEC[chosen_ver]
    bits: List[int] = []

    def push_bits(val: int, width: int) -> None:
        for shift in range(width - 1, -1, -1):
            bits.append((val >> shift) & 1)

    push_bits(0b0100, 4)  # Byte mode
    push_bits(len(raw), 8)
    for b in raw:
        push_bits(b, 8)
    term = min(4, data_cw * 8 - len(bits))
    push_bits(0, term)
    while len(bits) % 8 != 0:
        bits.append(0)
    codewords = []
    for i in range(0, len(bits), 8):
        val = 0
        for b in bits[i : i + 8]:
            val = (val << 1) | b
        codewords.append(val)
    pad_bytes = [0xEC, 0x11]
    idx = 0
    while len(codewords) < data_cw:
        codewords.append(pad_bytes[idx & 1])
        idx += 1

    if chosen_ver == 6:
        b1, b2 = codewords[:68], codewords[68:]
        e1, e2 = _qr_rs_ec(b1, ec_cw), _qr_rs_ec(b2, ec_cw)
        final_cw = []
        for i in range(68):
            final_cw.append(b1[i])
            final_cw.append(b2[i])
        for i in range(ec_cw):
            final_cw.append(e1[i])
            final_cw.append(e2[i])
    else:
        final_cw = codewords + _qr_rs_ec(codewords, ec_cw)

    stream: List[int] = []
    for cw in final_cw:
        for shift in range(7, -1, -1):
            stream.append((cw >> shift) & 1)

    grid: List[List[Optional[bool]]] = [[None] * size for _ in range(size)]
    func: List[List[bool]] = [[False] * size for _ in range(size)]

    def set_func(r: int, c: int, val: bool) -> None:
        grid[r][c] = val
        func[r][c] = True

    def draw_finder(r0: int, c0: int) -> None:
        for dr in range(-1, 8):
            for dc in range(-1, 8):
                r, c = r0 + dr, c0 + dc
                if 0 <= r < size and 0 <= c < size:
                    in_outer = 0 <= dr <= 6 and 0 <= dc <= 6
                    on_border = dr in (0, 6) or dc in (0, 6)
                    in_center = 2 <= dr <= 4 and 2 <= dc <= 4
                    set_func(r, c, in_outer and (on_border or in_center))

    draw_finder(0, 0)
    draw_finder(0, size - 7)
    draw_finder(size - 7, 0)

    for r in align:
        for c in align:
            if func[r][c]:
                continue
            for dr in range(-2, 3):
                for dc in range(-2, 3):
                    on_edge = abs(dr) == 2 or abs(dc) == 2
                    set_func(r + dr, c + dc, on_edge or (dr == 0 and dc == 0))

    for i in range(8, size - 8):
        set_func(6, i, i % 2 == 0)
        set_func(i, 6, i % 2 == 0)

    set_func(size - 8, 8, True)  # dark module
    # Reserve format info cells
    for i in range(9):
        if i != 6:
            func[8][i] = True
            func[i][8] = True
    for i in range(size - 8, size):
        func[8][i] = True
        func[i][8] = True

    # Place data bits in upward/downward 2-column zig-zag
    bit_i = 0
    col = size - 1
    upward = True
    while col > 0:
        if col == 6:
            col -= 1
        rows = range(size - 1, -1, -1) if upward else range(size)
        for r in rows:
            for dc in (0, -1):
                c = col + dc
                if not func[r][c]:
                    v = bool(stream[bit_i]) if bit_i < len(stream) else False
                    bit_i += 1
                    grid[r][c] = v
        upward = not upward
        col -= 2

    # Apply mask 0 ((r + c) % 2 == 0) and write format info
    mask = 0
    out: List[List[bool]] = [[False] * size for _ in range(size)]
    for r in range(size):
        for c in range(size):
            val = bool(grid[r][c])
            if not func[r][c] and ((r + c) % 2 == 0):
                val = not val
            out[r][c] = val

    fmt = _qr_format_bits(mask)
    fmt_bits = [(fmt >> (14 - i)) & 1 for i in range(15)]
    coords_a = [
        (8, 0), (8, 1), (8, 2), (8, 3), (8, 4), (8, 5), (8, 7), (8, 8),
        (7, 8), (5, 8), (4, 8), (3, 8), (2, 8), (1, 8), (0, 8),
    ]
    coords_b = [
        (size - 1, 8), (size - 2, 8), (size - 3, 8), (size - 4, 8),
        (size - 5, 8), (size - 6, 8), (size - 7, 8),
        (8, size - 8), (8, size - 7), (8, size - 6), (8, size - 5),
        (8, size - 4), (8, size - 3), (8, size - 2), (8, size - 1),
    ]
    for i in range(15):
        out[coords_a[i][0]][coords_a[i][1]] = bool(fmt_bits[i])
        out[coords_b[i][0]][coords_b[i][1]] = bool(fmt_bits[i])
    return out


def render_qr_lines(text: str, ascii_only: bool = False) -> List[str]:
    mat = generate_qr_matrix(text)
    quiet = 2
    n = len(mat)
    padded: List[List[bool]] = [[False] * (n + 2 * quiet) for _ in range(n + 2 * quiet)]
    for r in range(n):
        for c in range(n):
            padded[r + quiet][c + quiet] = mat[r][c]
    h = len(padded)
    lines: List[str] = []
    if ascii_only:
        for row in padded:
            lines.append("".join("##" if cell else "  " for cell in row))
        return lines
    # Render 2 vertical modules per character row using Unicode half-blocks (black module on white background)
    for r in range(0, h, 2):
        top = padded[r]
        bot = padded[r + 1] if r + 1 < h else [False] * h
        buf = []
        for t, b in zip(top, bot):
            # Invert so white quiet zone uses full block on dark terminals
            if not t and not b:
                buf.append("\u2588")
            elif not t and b:
                buf.append("\u2580")
            elif t and not b:
                buf.append("\u2584")
            else:
                buf.append(" ")
        lines.append("".join(buf))
    return lines


# ---------------------------------------------------------------------------
# 4. Self-Contained Offline 11-Language Interactive Handover Guide HTML
# ---------------------------------------------------------------------------


def load_all_locales(locales_dir: Optional[pathlib.Path] = None) -> Dict[str, Any]:
    ldir = locales_dir or LOCALES_DIR
    index = json.loads((ldir / "index.json").read_text(encoding="utf-8"))
    packs: Dict[str, Any] = {}
    for entry in index["languages"]:
        code = entry["code"]
        packs[code] = json.loads((ldir / f"{code}.json").read_text(encoding="utf-8"))
    return {"index": index, "packs": packs}


def _safe_json_for_script(obj: Any) -> str:
    return (
        json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
        .replace("<", "\\u003c")
        .replace(">", "\\u003e")
        .replace("&", "\\u0026")
        .replace("\u2028", "\\u2028")
        .replace("\u2029", "\\u2029")
    )


def generate_handover_html(
    output_path: pathlib.Path,
    payload: Dict[str, Any],
    include_secrets: bool = False,
    locales_dir: Optional[pathlib.Path] = None,
) -> pathlib.Path:
    """Emit a self-contained offline 11-language + RTL Handover Guide HTML file."""
    loc_bundle = load_all_locales(locales_dir)
    default_lang = str(payload.get("targetLanguage") or payload.get("language") or "en")
    if default_lang not in loc_bundle["packs"]:
        default_lang = "en"

    # Strip all sensitive credentials when generating the public USB copy
    sanitized_data: Dict[str, Any] = {
        "includeSecrets": bool(include_secrets),
        "defaultLang": default_lang,
        "hostname": str(payload.get("hostname") or "oscar-host"),
        "installProfile": str(payload.get("installProfile") or "server"),
        "username": str(payload.get("username") or "oscaradmin"),
        "operatorUser": str(payload.get("operatorUser") or "oscarop"),
        "oscarVersion": str(payload.get("oscarVersion") or resolve_bundled_version() or "4.5"),
        "ubuntuVersion": str(payload.get("ubuntuVersion") or "26.04 LTS"),
        "targetLanguage": default_lang,
        "keyboardLayout": str(payload.get("keyboardLayout") or "us"),
        "timezone": str(payload.get("timezone") or "UTC"),
        "autoInitOscar": bool(payload.get("autoInitOscar", True)),
        "bundleName": str(payload.get("bundleName") or ""),
        "bundleSha256": str(payload.get("bundleSha256") or ""),
        "isoName": str(payload.get("isoName") or ""),
        "lanesFile": str(payload.get("lanesFile") or ""),
        "staticNetwork": str(payload.get("staticNetwork") or ""),
        "generatedUtc": str(payload.get("generatedUtc") or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())),
    }
    if include_secrets:
        sanitized_data["linuxPassword"] = str(payload.get("linuxPasswordPlain") or "")
        sanitized_data["oscarWebPassword"] = str(payload.get("oscarWebPasswordPlain") or "")
        sanitized_data["operatorPassword"] = str(payload.get("operatorPasswordPlain") or "")
        sanitized_data["luksPassphrase"] = str(payload.get("luksPassphrase") or "")
        sanitized_data["backupKey"] = str(payload.get("backupKeySummary") or "")

    embedded_json = _safe_json_for_script({"locales": loc_bundle, "data": sanitized_data})

    html = f"""<!doctype html>
<html lang="{default_lang}" dir="{loc_bundle['packs'][default_lang]['meta']['dir']}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>OSCAR Field Deployment Handover Guide</title>
<style>
  :root {{
    color-scheme: light dark;
    --bg: light-dark(#f6f8fa, #0f1419);
    --surface: light-dark(#ffffff, #171e26);
    --surface-2: light-dark(#f0f4f8, #1f2934);
    --border: light-dark(#d0d7de, #303b47);
    --text: light-dark(#1f2328, #e6edf3);
    --muted: light-dark(#59636e, #9aa6b2);
    --accent: light-dark(#0969da, #4da3ff);
    --danger-bg: light-dark(#ffebe9, #3b171b);
    --danger-border: light-dark(#cf222e, #f85149);
    --info-bg: light-dark(#ddf4ff, #112a3e);
    --info-border: light-dark(#0969da, #58a6ff);
    --warn-bg: light-dark(#fff8c5, #382c0e);
    --warn-border: light-dark(#9a6700, #d29922);
  }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0;
    font-family: system-ui, -apple-system, "Segoe UI", Roboto, "Noto Sans", sans-serif;
    background: var(--bg);
    color: var(--text);
    line-height: 1.5;
  }}
  .topbar {{
    position: sticky;
    top: 0;
    z-index: 10;
    background: var(--surface);
    border-block-end: 1px solid var(--border);
    padding: 0.75rem 1.25rem;
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 0.75rem;
  }}
  .brand {{ font-weight: 700; font-size: 1.05rem; }}
  .controls {{ display: flex; flex-wrap: wrap; align-items: center; gap: 0.75rem; }}
  select, button {{
    font: inherit;
    font-size: 0.95rem;
    padding: 0.45rem 0.75rem;
    border-radius: 0.5rem;
    border: 1px solid var(--border);
    background: var(--surface-2);
    color: var(--text);
  }}
  button.primary {{
    background: var(--accent);
    color: #fff;
    border-color: transparent;
    font-weight: 600;
    cursor: pointer;
  }}
  main {{
    max-width: 920px;
    margin: 1.25rem auto;
    padding-inline: 1rem;
    display: grid;
    gap: 1rem;
  }}
  .banner {{
    padding: 0.9rem 1rem;
    border-radius: 0.65rem;
    border-inline-start: 5px solid var(--info-border);
    background: var(--info-bg);
    font-weight: 600;
  }}
  .banner.confidential {{
    border-inline-start-color: var(--danger-border);
    background: var(--danger-bg);
  }}
  .card {{
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 0.75rem;
    padding: 1.1rem 1.25rem;
  }}
  h1 {{ margin: 0 0 0.25rem; font-size: 1.35rem; }}
  h2 {{ margin: 0 0 0.75rem; font-size: 1.1rem; border-block-end: 1px solid var(--border); padding-block-end: 0.4rem; }}
  table {{ width: 100%; border-collapse: collapse; }}
  th, td {{
    text-align: start;
    padding: 0.45rem 0.6rem;
    border-block-end: 1px solid var(--border);
    vertical-align: top;
  }}
  th {{ width: 34%; color: var(--muted); font-weight: 600; }}
  code {{
    font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
    background: var(--surface-2);
    padding: 0.12rem 0.35rem;
    border-radius: 0.3rem;
    word-break: break-all;
  }}
  ol, ul {{ margin: 0.35rem 0; padding-inline-start: 1.4rem; }}
  li {{ margin-block-end: 0.45rem; }}
  .warn-box {{
    margin-block-start: 0.75rem;
    padding: 0.75rem 0.9rem;
    border-radius: 0.5rem;
    background: var(--warn-bg);
    border-inline-start: 4px solid var(--warn-border);
  }}
  @media print {{
    :root {{ color-scheme: light; }}
    body {{ background: #fff; color: #111; font-size: 10.5pt; }}
    .topbar {{ display: none !important; }}
    main {{ margin: 0; max-width: none; padding: 0; gap: 0.65rem; }}
    .card {{ break-inside: avoid; border-color: #bbb; padding: 0.75rem 0.9rem; }}
  }}
</style>
</head>
<body>
<header class="topbar">
  <div class="brand" id="hdr-title">OSCAR</div>
  <div class="controls">
    <label for="lang-select" id="lbl-switch">Language:</label>
    <select id="lang-select"></select>
    <button type="button" class="primary" id="btn-print">Print / Save PDF</button>
  </div>
</header>
<main>
  <div id="mode-banner" class="banner"></div>
  <section class="card">
    <h1 id="doc-heading"></h1>
    <h2 id="sec-overview"></h2>
    <table id="tbl-overview"></table>
  </section>
  <section class="card" id="card-creds" hidden>
    <h2 id="sec-creds"></h2>
    <table id="tbl-creds"></table>
  </section>
  <section class="card">
    <h2 id="sec-steps"></h2>
    <ol id="list-steps"></ol>
    <h3 id="bios-heading"></h3>
    <table id="tbl-bios"></table>
    <div class="warn-box">
      <strong id="safe-heading"></strong>
      <ul id="list-safe"></ul>
    </div>
  </section>
  <section class="card">
    <h2 id="sec-firstboot"></h2>
    <p id="txt-firstboot"></p>
    <h2 id="sec-troubleshoot"></h2>
    <p id="txt-troubleshoot"></p>
  </section>
</main>
<script>
const BUNDLE = {embedded_json};
const packs = BUNDLE.locales.packs;
const langs = BUNDLE.locales.index.languages;
const d = BUNDLE.data;

const langSel = document.getElementById("lang-select");
for (const l of langs) {{
  const opt = document.createElement("option");
  opt.value = l.code;
  opt.textContent = l.nativeName + " (" + l.englishName + ")";
  langSel.appendChild(opt);
}}

function addRow(table, label, value, isCode) {{
  const tr = document.createElement("tr");
  const th = document.createElement("th");
  th.textContent = label;
  const td = document.createElement("td");
  if (isCode) {{
    const c = document.createElement("code");
    c.textContent = value;
    td.appendChild(c);
  }} else {{
    td.textContent = value;
  }}
  tr.appendChild(th);
  tr.appendChild(td);
  table.appendChild(tr);
}}

function render(code) {{
  const t = packs[code] || packs.en;
  document.documentElement.lang = t.meta.code;
  document.documentElement.dir = t.meta.dir;
  document.title = t.handover.docTitle + " — " + d.hostname;
  document.getElementById("hdr-title").textContent = t.app.title + " · v" + d.oscarVersion;
  document.getElementById("lbl-switch").textContent = t.handover.switchLanguage;
  document.getElementById("btn-print").textContent = t.handover.printBtn;
  document.getElementById("doc-heading").textContent = t.handover.docTitle + " — " + d.hostname;

  const banner = document.getElementById("mode-banner");
  banner.textContent = d.includeSecrets ? t.handover.confidentialBanner : t.handover.publicUsbBanner;
  banner.className = d.includeSecrets ? "banner confidential" : "banner";

  document.getElementById("sec-overview").textContent = t.handover.sectionOverview;
  const tblOv = document.getElementById("tbl-overview");
  tblOv.replaceChildren();
  addRow(tblOv, t.step4.summaryProfile, d.installProfile === "desktop" ? t.step1.desktopTitle : t.step1.serverTitle, false);
  addRow(tblOv, t.step4.summaryHostname, d.hostname, true);
  addRow(tblOv, t.app.versionLabel, "OSCAR v" + d.oscarVersion + " · Ubuntu " + d.ubuntuVersion, false);
  addRow(tblOv, t.step4.summaryTargetLang, d.targetLanguage + " / " + d.keyboardLayout + " (" + d.timezone + ")", true);
  addRow(tblOv, t.step4.summaryAutoInit, d.autoInitOscar ? t.step4.yes : t.step4.no, false);
  if (d.isoName) addRow(tblOv, t.step2.isoLabel, d.isoName, true);
  if (d.bundleName) addRow(tblOv, t.step2.bundleLabel, d.bundleName, true);
  if (d.bundleSha256) addRow(tblOv, "SHA-256", d.bundleSha256, true);
  if (d.lanesFile) addRow(tblOv, t.step3.lanesLabel, d.lanesFile, true);
  if (d.staticNetwork) addRow(tblOv, t.step3.staticIpLabel, d.staticNetwork, true);
  addRow(tblOv, "UTC", d.generatedUtc, true);

  const cardCreds = document.getElementById("card-creds");
  if (d.includeSecrets) {{
    cardCreds.hidden = false;
    document.getElementById("sec-creds").textContent = t.handover.sectionCredentials;
    const tblCr = document.getElementById("tbl-creds");
    tblCr.replaceChildren();
    addRow(tblCr, t.step3.linuxUserLabel, d.username, true);
    if (d.linuxPassword) addRow(tblCr, t.step3.linuxPassLabel, d.linuxPassword, true);
    if (d.oscarWebPassword) addRow(tblCr, t.step3.oscarPassLabel, "admin / " + d.oscarWebPassword, true);
    if (d.installProfile === "desktop") {{
      addRow(tblCr, t.step3.operatorUserLabel, d.operatorUser, true);
      if (d.operatorPassword) addRow(tblCr, t.step3.operatorPassLabel, d.operatorPassword, true);
    }}
    if (d.luksPassphrase) addRow(tblCr, t.step3.luksLabel, d.luksPassphrase, true);
    if (d.backupKey) addRow(tblCr, "Backup Key", d.backupKey, true);
  }} else {{
    cardCreds.hidden = true;
  }}

  document.getElementById("sec-steps").textContent = t.handover.sectionInstallSteps;
  const ol = document.getElementById("list-steps");
  ol.replaceChildren();
  const steps = [
    t.step5.usbStep1,
    t.step5.usbStep2,
    t.step5.usbStep3,
    d.installProfile === "desktop" ? t.step5.usbStep4Desktop : t.step5.usbStep4Server
  ];
  for (const s of steps) {{
    const li = document.createElement("li");
    li.textContent = s;
    ol.appendChild(li);
  }}

  document.getElementById("bios-heading").textContent = t.bios.bootKeysHeading;
  const tblBios = document.getElementById("tbl-bios");
  tblBios.replaceChildren();
  for (const row of t.bios.bootKeys) {{
    addRow(tblBios, row.brand, row.key, true);
  }}
  document.getElementById("safe-heading").textContent = t.bios.safeRulesHeading;
  const ulSafe = document.getElementById("list-safe");
  ulSafe.replaceChildren();
  for (const r of [t.bios.safeRule1, t.bios.safeRule2, t.bios.safeRule3]) {{
    const li = document.createElement("li");
    li.textContent = r;
    ulSafe.appendChild(li);
  }}

  document.getElementById("sec-firstboot").textContent = t.handover.sectionFirstBoot;
  document.getElementById("txt-firstboot").textContent = t.handover.firstBootTip;
  document.getElementById("sec-troubleshoot").textContent = t.handover.sectionTroubleshoot;
  document.getElementById("txt-troubleshoot").textContent = t.handover.troubleshootTip;
}}

langSel.value = d.defaultLang;
langSel.addEventListener("change", () => render(langSel.value));
document.getElementById("btn-print").addEventListener("click", () => window.print());
render(d.defaultLang);
</script>
</body>
</html>
"""

    output_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = output_path.parent / f".handover-{secrets.token_hex(8)}.tmp"
    mode = 0o600 if include_secrets else 0o644
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    try:
        os.write(fd, html.encode("utf-8"))
        os.fsync(fd)
        os.fchmod(fd, mode)
    finally:
        os.close(fd)
    os.replace(tmp, output_path)
    return output_path


# ---------------------------------------------------------------------------
# 4b. Optional Wi-Fi Staging Seed Helper (IEEE 802.11i PBKDF2-HMAC-SHA1)
# ---------------------------------------------------------------------------


def _sh_double_quote(val: str) -> str:
    return '"' + val.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("`", "\\`") + '"'


def build_wifi_seed_env(
    ssid: str,
    password: str = "",
    *,
    security: str = "wpa2-psk",
    country: str = "US",
    hidden: bool = False,
) -> str:
    """Validate optional Wi-Fi fields and emit a safe wifi.env seed file.

    In the default wpa2-psk mode, derives a 64-hex PBKDF2-HMAC-SHA1 (4096 iter)
    pre-shared key so the user's cleartext passphrase is never written to the USB.
    """
    ssid_clean = str(ssid or "").strip()
    if not ssid_clean or len(ssid_clean.encode("utf-8")) > 32 or any(ord(c) < 32 or ord(c) == 127 for c in ssid_clean):
        raise ValueError("Wi-Fi SSID must be 1-32 printable UTF-8 bytes with no control characters.")

    sec = str(security or "wpa2-psk").strip().lower()
    if sec not in ("wpa2-psk", "wpa3-sae", "open"):
        raise ValueError(f"Unsupported Wi-Fi security mode: {security!r} (expected wpa2-psk, wpa3-sae, or open).")

    cc = str(country or "US").strip().upper()
    if not re.fullmatch(r"[A-Z]{2}", cc):
        raise ValueError(f"Invalid Wi-Fi country code: {country!r} (expected 2-letter ISO code such as US).")

    pw = str(password or "")
    lines = [
        "# Optional OSCAR Wi-Fi staging seed (WPA2/WPA3-Personal; consumed and removed on first boot)",
        f"WIFI_SSID={_sh_double_quote(ssid_clean)}",
        f'WIFI_SECURITY="{sec}"',
        f'WIFI_COUNTRY="{cc}"',
        f'WIFI_HIDDEN="{"true" if hidden else "false"}"',
    ]

    if sec == "wpa2-psk":
        if re.fullmatch(r"[0-9a-fA-F]{64}", pw):
            psk_hex = pw.lower()
        else:
            if not (8 <= len(pw) <= 63) or any(ord(c) < 32 or ord(c) == 127 for c in pw):
                raise ValueError("WPA2 Wi-Fi passphrase must be 8-63 printable characters (or a 64-hex PSK).")
            psk_hex = hashlib.pbkdf2_hmac("sha1", pw.encode("utf-8"), ssid_clean.encode("utf-8"), 4096, 32).hex()
        lines.append(f'WIFI_PSK="{psk_hex}"')
    elif sec == "wpa3-sae":
        if not (8 <= len(pw) <= 63) or any(ord(c) < 32 or ord(c) == 127 for c in pw):
            raise ValueError("WPA3-SAE Wi-Fi passphrase must be 8-63 printable characters.")
        lines.append(f"WIFI_PASSWORD={_sh_double_quote(pw)}")

    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# 5. CLI Entrypoint (used by create-autoinstall-usb.sh and automated tests)
# ---------------------------------------------------------------------------


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="OSCAR Guided Installer Core Helper")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_ver = sub.add_parser("verify-ed25519")
    p_ver.add_argument("--file", required=True)
    p_ver.add_argument("--sig", required=True)
    p_ver.add_argument("--pubkey", required=True)

    p_ubu = sub.add_parser("download-ubuntu")
    p_ubu.add_argument("--series", default="26.04", choices=["26.04", "24.04"])
    p_ubu.add_argument("--profile", default="server", choices=["server", "desktop"])
    p_ubu.add_argument("--cache-dir", default="")

    p_osc = sub.add_parser("download-oscar")
    p_osc.add_argument("--kind", default="offline-full", choices=["offline-full", "standard"])
    p_osc.add_argument("--version", default="")
    p_osc.add_argument("--cache-dir", default="")

    p_hand = sub.add_parser("render-handover-html")
    p_hand.add_argument("--output", required=True)
    p_hand.add_argument("--include-secrets", action="store_true")

    p_qr = sub.add_parser("qr")
    p_qr.add_argument("text")
    p_qr.add_argument("--ascii", action="store_true")

    p_wifi = sub.add_parser("render-wifi-seed")
    p_wifi.add_argument("--ssid", required=True)
    p_wifi.add_argument("--password-file", default="")
    p_wifi.add_argument("--security", default="wpa2-psk", choices=["wpa2-psk", "wpa3-sae", "open"])
    p_wifi.add_argument("--country", default="US")
    p_wifi.add_argument("--hidden", action="store_true")
    p_wifi.add_argument("--output", required=True)

    args = parser.parse_args(argv)
    if args.cmd == "verify-ed25519":
        ok = verify_ed25519_file(
            pathlib.Path(args.file), pathlib.Path(args.sig), pathlib.Path(args.pubkey)
        )
        if not ok:
            sys.stderr.write("ERROR: Ed25519 signature verification failed.\n")
            return 1
        print("OK: Ed25519 signature verified.")
        return 0

    if args.cmd == "download-ubuntu":
        cdir = pathlib.Path(args.cache_dir) if args.cache_dir else default_cache_dir()
        info = discover_ubuntu_iso(args.series, args.profile)
        dest = cdir / info["filename"]
        download_file_resumable(info["url"], dest, expected_sha256=info["sha256"])
        info["path"] = str(dest)
        print(json.dumps(info))
        return 0

    if args.cmd == "download-oscar":
        cdir = pathlib.Path(args.cache_dir) if args.cache_dir else default_cache_dir()
        info = download_and_verify_oscar_asset(
            asset_kind=args.kind,
            version=args.version or None,
            cache_dir=cdir,
        )
        print(json.dumps(info))
        return 0

    if args.cmd == "render-handover-html":
        payload = json.loads(sys.stdin.read())
        out = generate_handover_html(
            pathlib.Path(args.output), payload, include_secrets=args.include_secrets
        )
        print(str(out))
        return 0

    if args.cmd == "qr":
        for line in render_qr_lines(args.text, ascii_only=args.ascii):
            print(line)
        return 0

    if args.cmd == "render-wifi-seed":
        pw_val = ""
        if args.password_file:
            pw_val = pathlib.Path(args.password_file).read_text(encoding="utf-8").splitlines()[0].rstrip("\r\n")
        content = build_wifi_seed_env(
            args.ssid,
            pw_val,
            security=args.security,
            country=args.country,
            hidden=bool(args.hidden),
        )
        out_p = pathlib.Path(args.output)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(out_p), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, content.encode("utf-8"))
        finally:
            os.close(fd)
        print(str(out_p))
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
