#!/usr/bin/env python3
"""OSCAR Guided Installer Loopback Web Server (macOS & Ubuntu Linux).

Security & Enterprise Hardening:
  - Binds strictly to 127.0.0.1:0 (loopback only, zero firewall prompts, zero root required for Steps 1-3).
  - Enforces a 256-bit cryptographically random X-OSCAR-Installer-Token + strict loopback Host/Origin checks.
  - Passes all passwords strictly via 0600 temporary files in a 0700 directory, scrubbed immediately in finally.
  - Downloads Ubuntu LTS ISOs & signed OSCAR archives using native `curl` (honoring macOS Keychain,
    Linux /etc/ssl/certs, and corporate HTTPS_PROXY) and verifies Ed25519 + SHA-256 before writing.
  - Falls back cleanly to terminal TUI (`create-autoinstall-usb.sh --tui`) if loopback bind or browser is unavailable.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import pathlib
import plistlib
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import webbrowser
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, List, Optional

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
UI_HTML_PATH = SCRIPT_DIR / "installer-ui" / "index.html"
CREATE_USB_SH = SCRIPT_DIR / "create-autoinstall-usb.sh"


def _load_core_lib():
    spec = importlib.util.spec_from_file_location(
        "oscar_installer_lib", str(SCRIPT_DIR / "oscar-installer-lib.py")
    )
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


LIB = _load_core_lib()

SECRET_REDACT_RE = re.compile(
    r"(?i)(password|passphrase|secret|token|key)\s*[:=]\s*\S+"
)


def detect_system_language(valid_codes: List[str]) -> str:
    for env_key in ("OSCAR_INSTALLER_LANG", "LC_ALL", "LC_MESSAGES", "LANG"):
        val = (os.environ.get(env_key) or "").strip()
        if not val:
            continue
        code = val.split(".", 1)[0].split("_", 1)[0].split("-", 1)[0].lower()
        if code in valid_codes:
            return code
    if sys.platform == "darwin":
        try:
            out = subprocess.check_output(
                ["defaults", "read", "-g", "AppleLanguages"],
                stderr=subprocess.DEVNULL,
                text=True,
            )
            m = re.search(r'"([a-zA-Z]{2})', out)
            if m and m.group(1).lower() in valid_codes:
                return m.group(1).lower()
        except Exception:
            pass
    return "en"


def detect_system_timezone() -> str:
    tz_env = (os.environ.get("TZ") or "").strip()
    if tz_env and "/" in tz_env:
        return tz_env
    etctz = pathlib.Path("/etc/timezone")
    if etctz.is_file():
        t = etctz.read_text(encoding="utf-8", errors="ignore").strip()
        if t:
            return t
    lt = pathlib.Path("/etc/localtime")
    if lt.is_symlink():
        target = str(lt.resolve())
        idx = target.find("zoneinfo/")
        if idx != -1:
            return target[idx + len("zoneinfo/") :]
    return "UTC"


def fmt_bytes(n: int) -> str:
    if n >= 1024 ** 3:
        return f"{n / (1024 ** 3):.1f} GB"
    if n >= 1024 ** 2:
        return f"{n / (1024 ** 2):.1f} MB"
    return f"{n / 1024:.0f} KB"


def list_safe_usb_drives() -> List[Dict[str, Any]]:
    drives: List[Dict[str, Any]] = []
    if sys.platform == "darwin":
        try:
            dl = plistlib.loads(
                subprocess.check_output(["diskutil", "list", "-plist"], stderr=subprocess.DEVNULL)
            )
            for disk_id in dl.get("WholeDisks") or []:
                info = plistlib.loads(
                    subprocess.check_output(
                        ["diskutil", "info", "-plist", f"/dev/{disk_id}"],
                        stderr=subprocess.DEVNULL,
                    )
                )
                if info.get("Internal", True):
                    continue
                if info.get("VirtualOrPhysical") == "Virtual" or info.get("APFSPhysicalStores"):
                    continue
                # Exclude OSCAR_BACKUP drives
                is_backup = False
                for entry in dl.get("AllDisksAndPartitions") or []:
                    if entry.get("DeviceIdentifier") != disk_id:
                        continue
                    for p in entry.get("Partitions") or []:
                        if (p.get("VolumeName") or "") == "OSCAR_BACKUP":
                            is_backup = True
                        if (p.get("MountPoint") or "") in ("/", "/System/Volumes/Data"):
                            is_backup = True
                if is_backup:
                    continue
                size_b = int(info.get("TotalSize") or info.get("Size") or 0)
                if size_b < 2 * 1024 ** 3:
                    continue
                label = (info.get("MediaName") or info.get("IORegistryEntryName") or disk_id).strip()
                drives.append(
                    {
                        "id": f"/dev/{disk_id}",
                        "label": label,
                        "sizeBytes": size_b,
                        "sizeHuman": fmt_bytes(size_b),
                        "bus": str(info.get("BusProtocol") or "USB"),
                    }
                )
        except Exception:
            pass
        return drives

    # Linux via lsblk -J
    try:
        raw = subprocess.check_output(
            ["lsblk", "-J", "-b", "-p", "-o", "NAME,TYPE,TRAN,RM,SIZE,MODEL,LABEL,MOUNTPOINT,MOUNTPOINTS"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        data = json.loads(raw)
        protected = set()

        def walk_protect(nodes, top=None):
            for n in nodes or []:
                cur = n["name"] if n.get("type") == "disk" else top
                lbl = (n.get("label") or "").upper()
                mps = [m for m in (n.get("mountpoints") or [n.get("mountpoint")]) if m]
                if lbl == "OSCAR_BACKUP" or any(
                    m in ("/", "/boot", "/boot/efi", "/var", "/home") for m in mps
                ):
                    if cur:
                        protected.add(cur)
                walk_protect(n.get("children"), cur)

        walk_protect(data.get("blockdevices"))
        for n in data.get("blockdevices") or []:
            if n.get("type") != "disk":
                continue
            name = n["name"]
            if name in protected:
                continue
            tran = (n.get("tran") or "").lower()
            rm = bool(n.get("rm"))
            size_b = int(n.get("size") or 0)
            if (tran != "usb" and not rm) or size_b < 2 * 1024 ** 3:
                continue
            drives.append(
                {
                    "id": name,
                    "label": (n.get("model") or os.path.basename(name)).strip(),
                    "sizeBytes": size_b,
                    "sizeHuman": fmt_bytes(size_b),
                    "bus": tran.upper() or "USB",
                }
            )
    except Exception:
        pass
    return drives


def native_file_picker(kind: str) -> str:
    if sys.platform == "darwin":
        if kind == "dir":
            script = 'POSIX path of (choose folder with prompt "Select folder")'
        else:
            ext_map = {
                "iso": '{"iso"}',
                "zip": '{"zip"}',
                "lanes": '{"csv", "json"}',
                "pubkey": '{"pub"}',
            }
            filt = f" of type {ext_map[kind]}" if kind in ext_map else ""
            script = f'POSIX path of (choose file{filt})'
        res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, check=False)
        return res.stdout.strip() if res.returncode == 0 else ""

    if shutil.which("zenity"):
        cmd = ["zenity", "--file-selection"]
        if kind == "dir":
            cmd.append("--directory")
        elif kind == "iso":
            cmd.extend(["--file-filter=Ubuntu ISO (*.iso) | *.iso"])
        elif kind == "zip":
            cmd.extend(["--file-filter=OSCAR Archive (*.zip) | *.zip"])
        elif kind == "lanes":
            cmd.extend(["--file-filter=Lanes / Config (*.csv *.json) | *.csv *.json"])
        elif kind == "pubkey":
            cmd.extend(["--file-filter=SSH Public Key (*.pub) | *.pub"])
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        return res.stdout.strip() if res.returncode == 0 else ""
    return ""


def safe_extract_zip(zip_path: pathlib.Path, dst_dir: pathlib.Path) -> pathlib.Path:
    dst_root = dst_dir.resolve()
    dst_root.mkdir(parents=True, exist_ok=True)
    drive_re = re.compile(r"^[A-Za-z]:")
    with zipfile.ZipFile(zip_path, "r") as zf:
        infos = zf.infolist()
        if not infos or len(infos) > 100000:
            raise RuntimeError("Invalid OSCAR archive entry count.")
        for info in infos:
            raw = info.filename
            if not raw or "\x00" in raw or "\\" in raw or raw.startswith("/") or drive_re.match(raw):
                raise RuntimeError(f"Rejected unsafe archive path: {raw!r}")
            parts = [p for p in raw.split("/") if p]
            if not parts or any(p in (".", "..") for p in parts):
                raise RuntimeError(f"Rejected Zip-Slip path: {raw!r}")
            mode = info.external_attr >> 16
            ftype = stat.S_IFMT(mode)
            if ftype and ftype not in (stat.S_IFREG, stat.S_IFDIR):
                raise RuntimeError(f"Rejected symlink/special entry: {raw!r}")
            target = (dst_root / pathlib.PurePosixPath(*parts)).resolve()
            if dst_root not in target.parents and target != dst_root:
                raise RuntimeError(f"Rejected traversal path: {raw!r}")
        for info in infos:
            parts = [p for p in info.filename.split("/") if p]
            target = dst_root.joinpath(*parts)
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with zf.open(info, "r") as src, open(target, "wb") as dst:
                shutil.copyfileobj(src, dst, 1024 * 1024)
            unix_mode = info.external_attr >> 16
            if unix_mode:
                os.chmod(target, stat.S_IMODE(unix_mode) & 0o777)
            elif target.suffix in (".sh", ".py"):
                os.chmod(target, 0o755)
    # Find oscar.sh directory
    for cand in sorted(dst_root.glob("**/oscar.sh")):
        return cand.parent
    return dst_root


class InstallerState:
    def __init__(self, token: str):
        self.token = token
        self.lock = threading.Lock()
        self.status = "idle"
        self.phase_index = 0
        self.percent = 0
        self.message = ""
        self.metrics = ""
        self.error = ""
        self.logs: List[str] = []
        self.result: Dict[str, str] = {}
        self.allowed_artifacts: Dict[str, str] = {}

    def log(self, line: str) -> None:
        safe = SECRET_REDACT_RE.sub(r"\1=[REDACTED]", line.rstrip("\r\n"))
        with self.lock:
            self.logs.append(safe)
            if len(self.logs) > 400:
                self.logs = self.logs[-400:]

    def update(self, **kwargs: Any) -> None:
        with self.lock:
            for k, v in kwargs.items():
                setattr(self, k, v)

    def snapshot(self) -> Dict[str, Any]:
        with self.lock:
            return {
                "status": self.status,
                "phaseIndex": self.phase_index,
                "percent": self.percent,
                "message": self.message,
                "metrics": self.metrics,
                "error": self.error,
                "logs": list(self.logs),
                "result": dict(self.result),
            }


def _write_secret_file(tmp_dir: pathlib.Path, name: str, secret_val: str) -> pathlib.Path:
    p = tmp_dir / name
    fd = os.open(str(p), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        os.write(fd, (secret_val + "\n").encode("utf-8"))
        os.fsync(fd)
    finally:
        os.close(fd)
    return p


def _run_usb_builder_cmd(cmd: List[str], st: InstallerState) -> None:
    if os.geteuid() == 0:
        run_cmd = cmd
    elif sys.platform == "darwin":
        # Native macOS Touch ID / admin sheet (passwords are strictly inside 0600 temp files, never on argv)
        quoted = " ".join("'" + a.replace("'", "'\"'\"'") + "'" for a in cmd)
        osa = f'do shell script "{quoted.replace(chr(92), chr(92)*2).replace(chr(34), chr(92)+chr(34))}" with administrator privileges'
        run_cmd = ["osascript", "-e", osa]
    elif shutil.which("pkexec") and (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")):
        run_cmd = ["pkexec"] + cmd
    else:
        run_cmd = ["sudo"] + cmd

    proc = subprocess.Popen(
        run_cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1
    )
    assert proc.stdout is not None
    for line in proc.stdout:
        st.log(line)
        low = line.lower()
        if "partitioning" in low or "formatting" in low:
            st.update(phase_index=1, percent=52)
        elif "copying signed ubuntu iso" in low:
            st.update(phase_index=1, percent=62)
        elif "staging offline payload" in low or "verifying sha-256 on usb" in low:
            st.update(phase_index=2, percent=82)
        elif "handover" in low or "one-sheet pdf" in low:
            st.update(phase_index=2, percent=94)
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"USB creation failed (exit code {rc}). Open Technical Details for the exact message.")


def run_worker(payload: Dict[str, Any], st: InstallerState) -> None:
    tmp_dir = pathlib.Path(tempfile.mkdtemp(prefix="oscar-inst-secrets-"))
    os.chmod(tmp_dir, 0o700)
    try:
        mode = str(payload.get("mode") or "server")
        cache_dir = LIB.default_cache_dir()

        def dl_progress(done: int, total: int, speed: float) -> None:
            pct = int(min(45, (done / total) * 45)) if total > 0 else 15
            spd = f"{speed / (1024 * 1024):.1f} MB/s" if speed > 1024 else ""
            eta = ""
            if total > 0 and speed > 1024 and done < total:
                rem = int((total - done) / speed)
                eta = f" · ~{rem // 60}m{rem % 60:02d}s"
            metric = f"{fmt_bytes(done)} / {fmt_bytes(total) if total else '?'} {spd}{eta}".strip()
            st.update(percent=max(5, pct), metrics=metric)

        if mode == "local":
            st.update(status="running", phase_index=0, percent=5, message="Downloading & verifying signed OSCAR archive...")
            local_zip = str(payload.get("localZipPath") or "").strip()
            if local_zip:
                zip_path = pathlib.Path(local_zip)
                if not zip_path.is_file():
                    raise RuntimeError(f"Selected OSCAR archive not found: {zip_path}")
                st.log(f"Using local OSCAR archive: {zip_path}")
            else:
                res = LIB.download_and_verify_oscar_asset(
                    asset_kind="standard", cache_dir=cache_dir, progress_cb=dl_progress
                )
                zip_path = pathlib.Path(res["path"])
                st.log(f"Verified OSCAR archive (Ed25519 + SHA-256): {zip_path.name}")

            st.update(phase_index=1, percent=55, metrics="", message="Extracting and initializing OSCAR locally...")
            install_root = pathlib.Path(str(payload.get("installDir") or (pathlib.Path.home() / "OSCAR"))).expanduser()
            release_dir = safe_extract_zip(zip_path, install_root)
            st.log(f"Extracted OSCAR to {release_dir}")

            # Seed pre-encoded admin password securely
            oscar_pw = str(payload.get("oscarWebPassword") or "")
            if oscar_pw:
                secrets_dir = release_dir / "secrets"
                secrets_dir.mkdir(mode=0o700, exist_ok=True)
                import base64, hashlib
                salt = os.urandom(16)
                dk = hashlib.pbkdf2_hmac("sha256", oscar_pw.encode("utf-8"), salt, 310000, dklen=32)
                line = f"# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:{base64.b64encode(salt).decode('ascii')}:{base64.b64encode(dk).decode('ascii')}\n"
                pw_target = secrets_dir / "oscar-admin-password.txt"
                fd = os.open(str(pw_target), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                try:
                    os.write(fd, line.encode("ascii"))
                finally:
                    os.close(fd)

            oscar_sh = release_dir / "oscar.sh"
            init_cmd = ["bash", str(oscar_sh), "init", "--hostname", "localhost", "--non-interactive"]
            if sys.platform != "darwin" and os.geteuid() != 0:
                if shutil.which("pkexec") and (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")):
                    init_cmd = ["pkexec"] + init_cmd
                else:
                    init_cmd = ["sudo"] + init_cmd
            proc = subprocess.Popen(
                init_cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, cwd=str(release_dir)
            )
            assert proc.stdout is not None
            for ln in proc.stdout:
                st.log(ln)
            rc = proc.wait()
            if rc != 0:
                raise RuntimeError(f"OSCAR local init failed (exit {rc}). Check Docker / Lima VM status in Technical Details.")

            url = "https://localhost/"
            st.allowed_artifacts = {"oscarUrl": url}
            st.update(status="done", phase_index=2, percent=100, metrics="", result={"oscarUrl": url})
            return

        # USB Creation Mode (server / desktop)
        st.update(status="running", phase_index=0, percent=5, message="Checking & downloading verified Ubuntu ISO + OSCAR bundle...")
        iso_path_str = str(payload.get("isoPath") or "").strip()
        bundle_path_str = str(payload.get("bundlePath") or "").strip()
        ubuntu_series = str(payload.get("ubuntuSeries") or "26.04")

        if not iso_path_str:
            u_info = LIB.discover_ubuntu_iso(ubuntu_series, mode)
            st.log(f"Resolved official Ubuntu ISO: {u_info['filename']} (SHA-256 {u_info['sha256'][:16]}...)")
            iso_dest = cache_dir / u_info["filename"]
            LIB.download_file_resumable(u_info["url"], iso_dest, expected_sha256=u_info["sha256"], progress_cb=dl_progress)
            iso_path_str = str(iso_dest)
            st.log(f"Verified Ubuntu ISO: {iso_dest.name}")
        else:
            st.log(f"Using local Ubuntu ISO: {iso_path_str}")

        if not bundle_path_str:
            o_info = LIB.download_and_verify_oscar_asset(
                asset_kind="offline-full", cache_dir=cache_dir, progress_cb=dl_progress
            )
            bundle_path_str = o_info["path"]
            st.log(f"Verified OSCAR offline bundle (Ed25519 + SHA-256): {o_info['filename']}")
        else:
            st.log(f"Using local OSCAR offline bundle: {bundle_path_str}")

        # Stage passwords safely into 0600 files
        linux_pw_file = _write_secret_file(tmp_dir, "linux-pw.txt", str(payload.get("linuxPassword") or ""))
        oscar_pw_file = _write_secret_file(tmp_dir, "oscar-pw.txt", str(payload.get("oscarWebPassword") or ""))

        hostname = str(payload.get("hostname") or "oscar-host").strip()
        ts = time.strftime("%Y%m%d-%H%M%S")
        home_desktop = pathlib.Path.home() / "Desktop"
        out_base = home_desktop if home_desktop.is_dir() else pathlib.Path.home()
        pdf_out = out_base / f"OSCAR-Install-OneSheet-{hostname}-{ts}.pdf"
        html_out = out_base / f"OSCAR-Handover-Guide-{hostname}-{ts}.html"

        cmd = [
            "bash",
            str(CREATE_USB_SH),
            "--profile", mode,
            "--iso", iso_path_str,
            "--offline-bundle", bundle_path_str,
            "--device", str(payload.get("deviceId") or ""),
            "--hostname", hostname,
            "--username", str(payload.get("username") or "oscaradmin").strip(),
            "--password-file", str(linux_pw_file),
            "--oscar-admin-password-file", str(oscar_pw_file),
            "--target-lang", str(payload.get("targetLanguage") or "en"),
            "--keyboard", str(payload.get("keyboardLayout") or "us"),
            "--timezone", str(payload.get("timezone") or "UTC"),
            "--one-sheet-pdf", str(pdf_out),
            "--handover-html", str(html_out),
            "--confirm", "ERASE-USB",
        ]
        if mode == "desktop":
            cmd.extend(["--operator-user", str(payload.get("operatorUser") or "oscarop").strip()])
            op_pw = str(payload.get("operatorPassword") or "")
            if op_pw:
                op_pw_file = _write_secret_file(tmp_dir, "op-pw.txt", op_pw)
                cmd.extend(["--operator-password-file", str(op_pw_file)])
        if payload.get("autoInitOscar", True):
            cmd.append("--auto-init-oscar")
        if payload.get("requireSudoPassword"):
            cmd.append("--require-sudo-password")
        luks = str(payload.get("luksPassphrase") or "")
        if luks:
            luks_file = _write_secret_file(tmp_dir, "luks.txt", luks)
            cmd.extend(["--luks-passphrase-file", str(luks_file)])
        if payload.get("lanesFile"):
            cmd.extend(["--lanes-file", str(payload["lanesFile"])])
        if payload.get("sshKeyFile"):
            cmd.extend(["--ssh-key-file", str(payload["sshKeyFile"])])
        if payload.get("sshKeysOnly"):
            cmd.append("--ssh-keys-only")
        if payload.get("seedDir"):
            cmd.extend(["--seed-dir", str(payload["seedDir"])])

        # Generate optional site-network.env if static IP was entered
        static_ip = str(payload.get("staticIp") or "").strip()
        if static_ip:
            net_env = tmp_dir / "site-network.env"
            lines = [f'PRIMARY_IP_CIDR="{static_ip}"']
            if payload.get("gateway"):
                lines.append(f'PRIMARY_GATEWAY="{str(payload["gateway"]).strip()}"')
            if payload.get("dns"):
                lines.append(f'PRIMARY_DNS="{str(payload["dns"]).strip()}"')
            if payload.get("ntp"):
                lines.append(f'LOCAL_NTP_SERVERS="{str(payload["ntp"]).strip()}"')
            lines.append(f'OSCAR_SITE_HOSTNAME="{hostname}"')
            net_env.write_text("\n".join(lines) + "\n", encoding="utf-8")
            cmd.extend(["--seed-file", str(net_env)])

        # Generate optional wifi.env seed (WPA2-PSK writes PBKDF2 hex key only, never plaintext)
        wifi_ssid = str(payload.get("wifiSsid") or "").strip()
        if wifi_ssid:
            wifi_content = LIB.build_wifi_seed_env(
                wifi_ssid,
                str(payload.get("wifiPassword") or ""),
                security=str(payload.get("wifiSecurity") or "wpa2-psk"),
                country=str(payload.get("wifiCountry") or "US"),
                hidden=bool(payload.get("wifiHidden", False)),
            )
            wifi_env = _write_secret_file(tmp_dir, "wifi.env", wifi_content.rstrip("\n"))
            cmd.extend(["--seed-file", str(wifi_env)])

        st.update(phase_index=1, percent=48, metrics="", message="Partitioning USB drive and writing verified files...")
        _run_usb_builder_cmd(cmd, st)

        res_obj: Dict[str, str] = {}
        if html_out.is_file():
            res_obj["handoverHtml"] = str(html_out)
        if pdf_out.is_file():
            res_obj["handoverPdf"] = str(pdf_out)
        st.allowed_artifacts = dict(res_obj)
        st.update(status="done", phase_index=3, percent=100, metrics="", result=res_obj)
    except Exception as exc:
        st.log(f"ERROR: {exc}")
        st.update(status="failed", error=str(exc))
    finally:
        # Immediately scrub temporary secret files
        for p in tmp_dir.rglob("*"):
            if p.is_file():
                try:
                    sz = p.stat().st_size
                    with open(p, "r+b") as fh:
                        fh.write(b"\x00" * sz)
                        fh.flush()
                except Exception:
                    pass
        shutil.rmtree(tmp_dir, ignore_errors=True)


def make_handler(st: InstallerState, port: int):
    locales_bundle = LIB.load_all_locales()
    valid_codes = [l["code"] for l in locales_bundle["index"]["languages"]]
    detected_lang = detect_system_language(valid_codes)
    detected_tz = detect_system_timezone()
    bundled_ver = LIB.resolve_bundled_version() or "4.5"
    html_bytes = UI_HTML_PATH.read_text(encoding="utf-8").replace("__OSCAR_TOKEN__", st.token).encode("utf-8")

    allowed_hosts = {f"127.0.0.1:{port}", f"localhost:{port}"}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            return  # Keep terminal output clean and never log request details

        def _valid_loopback_request(self, require_token: bool) -> bool:
            host = (self.headers.get("Host") or "").strip().lower()
            if host not in allowed_hosts:
                self._send_json(403, {"error": "Invalid Host header"})
                return False
            origin = (self.headers.get("Origin") or "").strip().lower()
            if origin and origin not in {f"http://127.0.0.1:{port}", f"http://localhost:{port}"}:
                self._send_json(403, {"error": "Cross-origin request rejected"})
                return False
            if require_token:
                tok = self.headers.get("X-OSCAR-Installer-Token") or ""
                if not secrets.compare_digest(tok, st.token):
                    self._send_json(403, {"error": "Missing or invalid installer session token"})
                    return False
            return True

        def _send_json(self, code: int, obj: Any) -> None:
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path in ("/", "/index.html"):
                if not self._valid_loopback_request(require_token=False):
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(html_bytes)))
                self.send_header("Cache-Control", "no-store")
                self.send_header(
                    "Content-Security-Policy",
                    "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'",
                )
                self.send_header("X-Frame-Options", "DENY")
                self.send_header("X-Content-Type-Options", "nosniff")
                self.end_headers()
                self.wfile.write(html_bytes)
                return

            if not self._valid_loopback_request(require_token=True):
                return

            if parsed.path == "/api/bootstrap":
                self._send_json(
                    200,
                    {
                        "hostOs": sys.platform,
                        "version": bundled_ver,
                        "detectedLang": detected_lang,
                        "detectedTimezone": detected_tz,
                        "defaultInstallDir": str(pathlib.Path.home() / "OSCAR"),
                        "locales": locales_bundle,
                    },
                )
                return

            if parsed.path == "/api/drives":
                self._send_json(200, {"drives": list_safe_usb_drives()})
                return

            if parsed.path == "/api/cache":
                qs = urllib.parse.parse_qs(parsed.query)
                profile = (qs.get("profile") or ["server"])[0]
                ubuntu = (qs.get("ubuntu") or ["26.04"])[0]
                self._send_json(200, LIB.inspect_local_cache(profile=profile, ubuntu_series=ubuntu))
                return

            if parsed.path == "/api/status":
                self._send_json(200, st.snapshot())
                return

            self._send_json(404, {"error": "Not found"})

        def do_POST(self) -> None:
            if not self._valid_loopback_request(require_token=True):
                return
            length = int(self.headers.get("Content-Length") or 0)
            if length > 262144:
                self._send_json(413, {"error": "Payload too large"})
                return
            raw = self.rfile.read(length) if length > 0 else b"{}"
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                self._send_json(400, {"error": "Invalid JSON"})
                return

            parsed = urllib.parse.urlparse(self.path)
            if parsed.path == "/api/browse":
                kind = str(body.get("kind") or "")
                if kind not in ("iso", "zip", "lanes", "pubkey", "dir"):
                    self._send_json(400, {"error": "Invalid browse kind"})
                    return
                self._send_json(200, {"path": native_file_picker(kind)})
                return

            if parsed.path == "/api/start":
                with st.lock:
                    if st.status == "running":
                        self._send_json(409, {"error": "An installation job is already running."})
                        return
                    st.status = "running"
                    st.error = ""
                    st.logs = []
                    st.percent = 2
                    st.phase_index = 0
                t = threading.Thread(target=run_worker, args=(body, st), daemon=True)
                t.start()
                self._send_json(202, {"started": True})
                return

            if parsed.path == "/api/open-artifact":
                kind = str(body.get("kind") or "")
                target = st.allowed_artifacts.get(kind, "")
                if not target:
                    self._send_json(404, {"error": "Artifact not available"})
                    return
                if kind == "oscarUrl":
                    webbrowser.open(target)
                elif sys.platform == "darwin":
                    subprocess.Popen(["open", target])
                elif shutil.which("xdg-open"):
                    subprocess.Popen(["xdg-open", target])
                self._send_json(200, {"opened": True})
                return

            self._send_json(404, {"error": "Not found"})

    return Handler


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="OSCAR Guided Installer Web Server")
    parser.add_argument("--no-browser", action="store_true", help="Do not auto-open the web browser")
    parser.add_argument("--port", type=int, default=0, help="Loopback TCP port (0 = ephemeral)")
    parser.add_argument("--print-url-file", default="", help="Write local URL to file (for automated tests)")
    args = parser.parse_args(argv)

    token = secrets.token_urlsafe(32)
    st = InstallerState(token)

    try:
        server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(st, 0))
    except OSError as exc:
        sys.stderr.write(
            f"NOTICE: Local loopback web UI could not bind ({exc}); falling back to terminal wizard.\n"
        )
        os.execvp("bash", ["bash", str(CREATE_USB_SH), "--tui"])
        return 1

    port = server.server_address[1]
    server.RequestHandlerClass = make_handler(st, port)
    url = f"http://127.0.0.1:{port}/"
    if args.print_url_file:
        pathlib.Path(args.print_url_file).write_text(url + "\n", encoding="utf-8")

    print("========================================================================")
    print("  OSCAR Guided Installer")
    print(f"  Open in browser: {url}")
    print("  Press Ctrl+C in this window when finished.")
    print("========================================================================")
    sys.stdout.flush()

    if not args.no_browser:
        has_display = sys.platform == "darwin" or bool(
            os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")
        )
        if has_display:
            threading.Timer(0.4, lambda: webbrowser.open(url)).start()

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nClosing OSCAR Guided Installer...")
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
