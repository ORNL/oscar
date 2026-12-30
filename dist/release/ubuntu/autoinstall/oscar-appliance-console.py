#!/usr/bin/env python3
"""OSCAR 11-Language Headless Server Appliance Console (tty1).

Replaces a bare intimidating Linux login prompt on dedicated Headless Servers with:
  - Phase A: Live localized Step 1/4..4/4 progress screen while oscar-autoprovision.service runs.
  - Phase B: Crisp 80x24-safe OSCAR Appliance Status Screen showing https://<IP>, live container
    health, OS update status, on-demand [Q] QR code view (or inline QR on tall terminals), and
    instant [L] 11-language + keyboard switching.
  - Security invariant: Unauthenticated tty1 can ONLY view status, QR code [Q], refresh [R],
    and switch display language [L]. Any privileged action ([1] Network, [W] Wi-Fi,
    [2] Support Bundle, [3] Wizard, [P] OS Updates, [4] Shell) requires standard Linux
    authentication via PAM (/bin/login).
"""

from __future__ import annotations

import argparse
import importlib.util
import ipaddress
import json
import os
import pathlib
import re
import select
import shutil
import socket
import subprocess
import sys
import time
import unicodedata
from typing import Any, Dict, List, Optional, Tuple

try:
    import termios
    import tty
except ImportError:  # pragma: no cover - non-POSIX fallback
    termios = None  # type: ignore[assignment]
    tty = None  # type: ignore[assignment]

LOCALES_DIRS = [
    pathlib.Path("/etc/oscar/locales"),
    pathlib.Path(__file__).resolve().parent.parent / "locales",
    pathlib.Path(__file__).resolve().parent / "locales",
]
SITE_LANG_FILE = pathlib.Path("/etc/oscar/site-language")
SITE_KB_FILE = pathlib.Path("/etc/oscar/site-keyboard")
AUTOPROVISION_LOG = pathlib.Path("/var/log/oscar-autoprovision.log")
WIZARD_DONE_FILE = pathlib.Path("/etc/oscar/wizard-completed")
OSCAR_VERSION_FILE = pathlib.Path("/etc/oscar/version")

EXCLUDED_IFACE_PREFIXES = (
    "lo",
    "docker",
    "br-",
    "virbr",
    "veth",
    "cni",
    "flannel",
    "cali",
    "weave",
    "tailscale",
    "wg",
    "tun",
    "tap",
    "lxc",
    "incus",
    "podman",
    "vboxnet",
    "vmnet",
)
EXCLUDED_IPV4_NETS = (
    ipaddress.IPv4Network("127.0.0.0/8"),
    ipaddress.IPv4Network("169.254.0.0/16"),
    ipaddress.IPv4Network("172.16.0.0/12"),
    ipaddress.IPv4Network("192.168.122.0/24"),
    ipaddress.IPv4Network("192.168.125.0/24"),
)

DEFAULT_CONSOLE_STRINGS: Dict[str, str] = {
    "bannerTitle": "OSCAR APPLIANCE CONSOLE",
    "provisioningTitle": "OSCAR First-Boot Setup in Progress",
    "provisioningWait": "Please wait -- do not power off this computer.",
    "step1": "Step 1/4: Checking and unpacking offline OSCAR bundle",
    "step2": "Step 2/4: Installing Docker Engine and optimizing Ubuntu host",
    "step3": "Step 3/4: Initializing OSCAR database and starting services",
    "step4": "Step 4/4: Verifying OSCAR health and HTTPS certificates",
    "readyTitle": "OSCAR IS READY",
    "startingTitle": "STARTING / CHECKING...",
    "attentionTitle": "ATTENTION REQUIRED",
    "openBrowser": "Open this address in a web browser on your network:",
    "scanQr": "Scan QR code on a phone/tablet on the same LAN:",
    "hostname": "Hostname",
    "ipAddress": "IP Address",
    "status": "System Status",
    "osUpdates": "OS Updates",
    "osUpdatesUpToDate": "Up to date",
    "osUpdatesRebootRequired": "REBOOT REQUIRED (planned maintenance)",
    "osUpdatesPending": "{count} security update(s) pending",
    "osUpdatesCacheOld": "Offline/cache {days}d old (patch check recommended)",
    "osUpdatesLastPatched": "last patched {date}",
    "dhcpPending": "(DHCP pending -- connect Ethernet)",
    "healthy": "HEALTHY (all services running)",
    "starting": "STARTING / CHECKING...",
    "attention": "NEEDS ATTENTION -- select [2] Diagnostics",
    "menuHeading": "Actions (press a key):",
    "menu1": "[1] Configure Network / Static IP",
    "menuW": "[W] Configure / Disable Optional Wi-Fi (admin login)",
    "menu2": "[2] Diagnostics & Save Support Bundle to USB",
    "menu3": "[3] Launch OSCAR Provisioning / Restore Wizard",
    "menuP": "[P] Apply Ubuntu OS & Docker security updates (admin login)",
    "menuQ": "[Q] Show QR Code",
    "menuL": "[L] Switch Language & Keyboard (11 Languages)",
    "menu4": "[4] Open Administrator Shell",
    "menuR": "[R] Refresh Status",
    "qrHintCompact": "[Q] Show QR Code",
    "qrTitle": "OSCAR Web Console QR Code",
    "qrUnavailable": "QR renderer unavailable; open the URL above directly.",
    "authRequired": "Administrator authentication required.",
    "authPrompt": "Press [Enter] to sign in, or any other key to return to the console menu...",
    "afterSignIn": "After signing in, run:",
    "releaseDirLabel": "Release directory",
    "osPatchTitle": "Ubuntu OS & Docker Security Updates",
    "osPatchCheckLabel": "Check updates",
    "osPatchApplyLabel": "Apply updates",
    "chooseLangTitle": "Choose Language & Keyboard Layout",
    "langUpdated": "Language and keyboard updated!",
    "supportSaved": "Support bundle saved to USB:",
    "supportNoUsb": "Plug in a writable USB drive and try again.",
    "pressEnter": "Press Enter to return to the Appliance Console...",
    "pressAnyKey": "Press any key to return to the console menu...",
}


# Minimal inline fallback QR helper if oscar-installer-lib.py is not alongside
def _load_qr_fn():
    for base in (
        pathlib.Path("/usr/local/libexec"),
        pathlib.Path(__file__).resolve().parent.parent,
        pathlib.Path(__file__).resolve().parent,
    ):
        cand = base / "oscar-installer-lib.py"
        if cand.is_file():
            try:
                spec = importlib.util.spec_from_file_location("oscar_inst_lib", str(cand))
                mod = importlib.util.module_from_spec(spec)
                assert spec and spec.loader
                spec.loader.exec_module(mod)
                return mod.render_qr_lines
            except Exception:
                pass
    return None


QR_RENDER = _load_qr_fn()


def _char_width(ch: str) -> int:
    if not ch:
        return 0
    if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    if unicodedata.east_asian_width(ch) in ("W", "F"):
        return 2
    return 1


def display_width(text: str) -> int:
    return sum(_char_width(ch) for ch in text)


def fit_line(text: str, max_cols: int) -> str:
    if max_cols <= 0:
        return ""
    if display_width(text) <= max_cols:
        return text
    if max_cols <= 3:
        return "." * max_cols
    budget = max_cols - 3
    out: List[str] = []
    used = 0
    for ch in text:
        w = _char_width(ch)
        if used + w > budget:
            break
        out.append(ch)
        used += w
    return "".join(out).rstrip() + "..."


def get_terminal_dimensions() -> Tuple[int, int]:
    size = shutil.get_terminal_size((80, 24))
    cols = max(40, int(size.columns or 80))
    rows = max(16, int(size.lines or 24))
    return cols, rows


def find_locales_dir(override: str = "") -> pathlib.Path:
    if override and pathlib.Path(override).is_dir():
        return pathlib.Path(override)
    for d in LOCALES_DIRS:
        if (d / "index.json").is_file():
            return d
    return LOCALES_DIRS[0]


def load_locale_pack(loc_dir: pathlib.Path, code: str) -> Dict[str, Any]:
    for cand in (loc_dir / f"{code}.json", loc_dir / "en.json"):
        if cand.is_file():
            try:
                pack = json.loads(cand.read_text(encoding="utf-8"))
                merged = dict(DEFAULT_CONSOLE_STRINGS)
                merged.update(pack.get("console") or {})
                pack["console"] = merged
                return pack
            except Exception:
                pass
    return {
        "meta": {"code": "en", "nativeName": "English", "dir": "ltr"},
        "console": dict(DEFAULT_CONSOLE_STRINGS),
    }


def read_current_lang(override: str = "") -> str:
    if override:
        return override
    if SITE_LANG_FILE.is_file():
        v = SITE_LANG_FILE.read_text(encoding="utf-8", errors="ignore").strip().lower()
        if v:
            return v
    return "en"


def save_site_language(code: str, keyboard: str = "") -> None:
    try:
        SITE_LANG_FILE.parent.mkdir(parents=True, exist_ok=True)
        SITE_LANG_FILE.write_text(code + "\n", encoding="utf-8")
        if keyboard:
            SITE_KB_FILE.write_text(keyboard + "\n", encoding="utf-8")
            if shutil.which("localectl"):
                subprocess.run(
                    ["localectl", "set-keymap", keyboard],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
            elif shutil.which("loadkeys"):
                subprocess.run(
                    ["loadkeys", keyboard],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
    except Exception:
        pass


def find_oscar_release_dir() -> Optional[pathlib.Path]:
    for root in (pathlib.Path("/srv/oscar"), pathlib.Path("/opt/oscar")):
        if not root.is_dir():
            continue
        candidates = sorted(root.glob("oscar-*/oscar.sh"), reverse=True)
        if candidates:
            return candidates[0].parent
        if (root / "oscar.sh").is_file():
            return root
    return None


def _parse_version_token(raw: str) -> str:
    v = raw.strip().strip("\"'").lstrip("vV")
    if re.match(r"^\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?$", v):
        return v
    return ""


def _read_version_from_file(path: pathlib.Path, is_env: bool) -> str:
    if not path.is_file():
        return ""
    try:
        text = path.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return ""
    if not is_env:
        for line in text.splitlines():
            tok = _parse_version_token(line)
            if tok:
                return tok
        return ""
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("OSCAR_VERSION="):
            tok = _parse_version_token(stripped.split("=", 1)[1])
            if tok:
                return tok
    return ""


def get_oscar_version(rel_dir: Optional[pathlib.Path]) -> str:
    # 1. Explicit appliance version file (/etc/oscar/version)
    v = _read_version_from_file(OSCAR_VERSION_FILE, is_env=False)
    if v:
        return v

    # 2. Active release directory (.env, .env.example, VERSION, or directory name)
    if rel_dir:
        for fn, is_env in ((".env", True), (".env.example", True), ("VERSION", False)):
            v = _read_version_from_file(rel_dir / fn, is_env=is_env)
            if v:
                return v
        m = re.search(r"oscar-(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)", rel_dir.name)
        if m:
            return m.group(1)

    # 3. Nearby or standard deployment .env / .env.example locations
    script_dir = pathlib.Path(__file__).resolve().parent
    extra_env_paths: List[pathlib.Path] = [
        pathlib.Path("/etc/oscar/.env"),
        pathlib.Path("/srv/oscar/.env"),
        pathlib.Path("/srv/oscar/.env.example"),
        pathlib.Path("/opt/oscar/.env"),
        pathlib.Path("/opt/oscar/.env.example"),
        script_dir.parent.parent / ".env.example",
        script_dir.parent / ".env.example",
    ]
    for root in (pathlib.Path("/srv/oscar"), pathlib.Path("/opt/oscar")):
        if root.is_dir():
            extra_env_paths.extend(sorted(root.glob("oscar-*/.env"), reverse=True))
            extra_env_paths.extend(sorted(root.glob("oscar-*/.env.example"), reverse=True))
    for path in extra_env_paths:
        v = _read_version_from_file(path, is_env=True)
        if v:
            return v

    return ""


def _is_excluded_iface(iface: str) -> bool:
    name = iface.split("@", 1)[0].strip().lower()
    if not name:
        return True
    return any(name == pfx or name.startswith(pfx) for pfx in EXCLUDED_IFACE_PREFIXES)


def _is_excluded_ipv4(ip_str: str) -> bool:
    try:
        addr = ipaddress.IPv4Address(ip_str)
    except ValueError:
        return True
    if addr.is_loopback or addr.is_link_local or addr.is_multicast or addr.is_unspecified:
        return True
    return any(addr in net for net in EXCLUDED_IPV4_NETS)


def get_primary_ips(limit: int = 2) -> List[str]:
    ips: List[str] = []
    seen = set()
    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show", "scope", "global"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        for line in out.splitlines():
            parts = line.split()
            if len(parts) < 4:
                continue
            iface = parts[1]
            if _is_excluded_iface(iface):
                continue
            m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)/", line)
            if not m:
                continue
            ip = m.group(1)
            if ip in seen or _is_excluded_ipv4(ip):
                continue
            seen.add(ip)
            ips.append(ip)
            if len(ips) >= limit:
                break
    except Exception:
        pass
    return ips


def get_autoprovision_phase() -> int:
    """Return 0 if not running, or 1..4 for active autoprovision step."""
    if WIZARD_DONE_FILE.is_file():
        return 0
    try:
        r = subprocess.run(
            ["systemctl", "is-active", "--quiet", "oscar-autoprovision.service"],
            check=False,
        )
        if r.returncode != 0:
            return 0
    except Exception:
        return 0
    if not AUTOPROVISION_LOG.is_file():
        return 1
    try:
        tail = AUTOPROVISION_LOG.read_text(encoding="utf-8", errors="ignore")[-8192:].lower()
    except OSError:
        return 1
    if "verif" in tail or "health" in tail:
        return 4
    if "initializing" in tail or "oscar.sh init" in tail or "compose up" in tail:
        return 3
    if "prepare-host" in tail or "docker" in tail or "optimizing ubuntu" in tail:
        return 2
    return 1


def get_container_health() -> str:
    if not shutil.which("docker"):
        return "starting"
    try:
        out = subprocess.check_output(
            ["docker", "ps", "--filter", "label=com.docker.compose.project=oscar", "--format", "{{.Names}}|{{.Status}}"],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=5,
        ).strip()
        if not out:
            return "starting"
        rows = [ln for ln in out.splitlines() if ln.strip()]
        healthy = sum(1 for ln in rows if "(healthy)" in ln.lower())
        if len(rows) >= 3 and healthy >= 3:
            return "healthy"
        if any("unhealthy" in ln.lower() or "restarting" in ln.lower() for ln in rows):
            return "attention"
        return "starting"
    except Exception:
        return "starting"


def get_os_patch_summary(rel_dir: Optional[pathlib.Path], c: Optional[Dict[str, str]] = None) -> str:
    """Best-effort, non-blocking read-only summary of host OS patch & reboot state."""
    strings = c or DEFAULT_CONSOLE_STRINGS
    reboot_req = pathlib.Path("/var/run/reboot-required").is_file()
    pending_sec = None
    last_patched = None
    cache_age = None
    if rel_dir:
        hh = rel_dir / "host-health" / "status.json"
        if hh.is_file():
            try:
                doc = json.loads(hh.read_text(encoding="utf-8", errors="ignore"))
                if isinstance(doc.get("hostOsRebootRequired"), bool):
                    reboot_req = reboot_req or doc["hostOsRebootRequired"]
                if isinstance(doc.get("hostOsPendingSecurityUpdates"), int):
                    pending_sec = doc["hostOsPendingSecurityUpdates"]
                if isinstance(doc.get("hostOsLastPatchedAt"), str) and doc["hostOsLastPatchedAt"]:
                    last_patched = doc["hostOsLastPatchedAt"][:10]
                if isinstance(doc.get("hostOsAptCacheAgeDays"), int):
                    cache_age = doc["hostOsAptCacheAgeDays"]
            except Exception:
                pass
    parts: List[str] = []
    if reboot_req:
        parts.append(strings.get("osUpdatesRebootRequired", DEFAULT_CONSOLE_STRINGS["osUpdatesRebootRequired"]))
    elif pending_sec is not None and pending_sec > 0:
        tpl = strings.get("osUpdatesPending", DEFAULT_CONSOLE_STRINGS["osUpdatesPending"])
        parts.append(tpl.replace("{count}", str(pending_sec)))
    elif cache_age is not None and cache_age >= 90:
        tpl = strings.get("osUpdatesCacheOld", DEFAULT_CONSOLE_STRINGS["osUpdatesCacheOld"])
        parts.append(tpl.replace("{days}", str(cache_age)))
    else:
        parts.append(strings.get("osUpdatesUpToDate", DEFAULT_CONSOLE_STRINGS["osUpdatesUpToDate"]))
    if last_patched:
        tpl = strings.get("osUpdatesLastPatched", DEFAULT_CONSOLE_STRINGS["osUpdatesLastPatched"])
        parts.append(tpl.replace("{date}", last_patched))
    return " | ".join(parts)


def has_wifi_nic() -> bool:
    override = os.environ.get("OSCAR_CONSOLE_FORCE_WIFI", "").strip().lower()
    if override in ("1", "true", "yes"):
        return True
    if override in ("0", "false", "no"):
        return False
    net_dir = pathlib.Path("/sys/class/net")
    if not net_dir.is_dir():
        return False
    for dev in net_dir.iterdir():
        if (dev / "wireless").is_dir() or (dev / "phy80211").exists():
            return True
    return False


def _header_lines(c: Dict[str, str], ver: str, lang: str, cols: int) -> Tuple[str, List[str]]:
    bar = "=" * min(76, max(20, cols))
    if ver:
        title = f"  {c['bannerTitle']}  |  OSCAR v{ver}  |  [{lang.upper()}]"
    else:
        title = f"  {c['bannerTitle']}  |  [{lang.upper()}]"
    return bar, [bar, fit_line(title, cols), bar]


def _resolve_url() -> Tuple[str, List[str], str]:
    host = socket.gethostname()
    ips = get_primary_ips(limit=2)
    primary_ip = ips[0] if ips else f"{host}.local"
    return host, ips, f"https://{primary_ip}/"


def render_screen(
    loc_dir: pathlib.Path,
    lang: str,
    ascii_qr: bool = False,
    cols: Optional[int] = None,
    rows: Optional[int] = None,
) -> str:
    term_cols, term_rows = get_terminal_dimensions()
    if cols is None:
        cols = term_cols
    if rows is None:
        rows = term_rows

    pack = load_locale_pack(loc_dir, lang)
    c = pack["console"]
    rel_dir = find_oscar_release_dir()
    ver = get_oscar_version(rel_dir)
    host, ips, url = _resolve_url()
    phase = get_autoprovision_phase()

    bar, lines = _header_lines(c, ver, lang, cols)

    if phase > 0:
        lines.append("")
        lines.append(fit_line(f"  >>> {c['provisioningTitle']} <<<", cols))
        lines.append(fit_line(f"  {c['provisioningWait']}", cols))
        lines.append("")
        for idx, key in enumerate(("step1", "step2", "step3", "step4"), start=1):
            mark = "[OK]" if idx < phase else ("[..]" if idx == phase else "[  ]")
            lines.append(fit_line(f"    {mark} {c[key]}", cols))
        lines.append("")
        lines.append(fit_line(f"  {c['menuL']}", cols))
        lines.append(bar)
        return "\n".join(lines)

    health = get_container_health()
    if health in ("healthy", "ready"):
        banner_state = c["readyTitle"]
        health_str = c["healthy"]
    elif health == "attention":
        banner_state = c.get("attentionTitle", DEFAULT_CONSOLE_STRINGS["attentionTitle"])
        health_str = c["attention"]
    else:
        banner_state = c.get("startingTitle", c["starting"])
        health_str = c["starting"]

    ip_text = ", ".join(ips) if ips else c.get("dhcpPending", DEFAULT_CONSOLE_STRINGS["dhcpPending"])
    patch_summary = get_os_patch_summary(rel_dir, c)
    show_inline_qr = (
        QR_RENDER is not None
        and ((not ascii_qr and rows >= 43) or (ascii_qr and rows >= 58))
    )

    if show_inline_qr:
        lines.append("")

    lines.append(fit_line(f"  *** {banner_state} ***", cols))
    lines.append(fit_line(f"  {c['hostname']}: {host}", cols))
    lines.append(fit_line(f"  {c['ipAddress']}: {ip_text}", cols))
    lines.append(fit_line(f"  {c['status']}: {health_str}", cols))
    lines.append(fit_line(f"  {c['osUpdates']}: {patch_summary}", cols))

    if show_inline_qr:
        lines.append("")
        lines.append(fit_line(f"  {c['openBrowser']}", cols))
        lines.append(fit_line(f"      {url}", cols))
        lines.append("")
        try:
            qr_lines = QR_RENDER(url, ascii_only=ascii_qr)
            lines.append(fit_line(f"  {c['scanQr']}", cols))
            for ql in qr_lines:
                lines.append("      " + ql)
            lines.append("")
        except Exception:
            pass
    else:
        lines.append(fit_line(f"  {c['openBrowser']}", cols))
        lines.append(fit_line(f"    {url}  ({c['qrHintCompact']})", cols))
        lines.append("")

    indent = "    " if show_inline_qr else "  "
    lines.append(fit_line(f"  {c['menuHeading']}", cols))
    lines.append(fit_line(f"{indent}{c['menu1']}", cols))
    if has_wifi_nic():
        lines.append(fit_line(f"{indent}{c['menuW']}", cols))
    lines.append(fit_line(f"{indent}{c['menu2']}", cols))
    lines.append(fit_line(f"{indent}{c['menu3']}", cols))
    lines.append(fit_line(f"{indent}{c['menuP']}", cols))
    lines.append(fit_line(f"{indent}{c['menu4']}", cols))
    lines.append(fit_line(f"{indent}{c['menuQ']}", cols))
    lines.append(fit_line(f"{indent}{c['menuL']}", cols))
    lines.append(fit_line(f"{indent}{c['menuR']}", cols))
    lines.append(bar)
    return "\n".join(lines)


def read_single_key(timeout: Optional[float] = None) -> Optional[str]:
    """Read one keypress on an interactive TTY (cbreak), or one line when piped.

    Returns:
      - None when a non-None timeout expires without input.
      - "" when Enter is pressed (or blank line).
      - Lowercased single character key otherwise.
    Raises:
      - EOFError when EOF is reached on stdin.
      - KeyboardInterrupt on Ctrl-C.
    """
    if sys.stdin.isatty() and termios is not None and tty is not None:
        fd = sys.stdin.fileno()
        old_attrs = termios.tcgetattr(fd)
        try:
            tty.setcbreak(fd)
            if timeout is not None:
                ready, _, _ = select.select([fd], [], [], timeout)
                if not ready:
                    return None
            raw = os.read(fd, 1)
            if not raw:
                raise EOFError()
            # Drain multi-byte ANSI escape sequences (e.g. arrow keys) cleanly
            if raw == b"\x1b":
                while True:
                    more, _, _ = select.select([fd], [], [], 0.02)
                    if not more:
                        break
                    os.read(fd, 1)
                return "\x1b"
            # Read remaining UTF-8 continuation bytes if multi-byte character
            lead = raw[0]
            if lead >= 0xC0:
                extra = 1 if lead < 0xE0 else (2 if lead < 0xF0 else 3)
                more, _, _ = select.select([fd], [], [], 0.02)
                if more:
                    raw += os.read(fd, extra)
            ch = raw.decode("utf-8", errors="ignore")
            if ch in ("\r", "\n"):
                return ""
            return ch.lower()
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old_attrs)

    # Non-TTY / piped fallback
    if timeout is not None:
        ready, _, _ = select.select([sys.stdin], [], [], timeout)
        if not ready:
            return None
    line = sys.stdin.readline()
    if line == "":
        raise EOFError()
    stripped = line.strip().lower()
    return stripped[:1] if stripped else ""


def wait_for_any_key(prompt: str) -> None:
    print(f"  {prompt}", end="", flush=True)
    try:
        read_single_key()
    except (EOFError, KeyboardInterrupt):
        pass
    print("", flush=True)


def show_qr_screen(loc_dir: pathlib.Path, lang: str, ascii_qr: bool = False) -> None:
    cols, _rows = get_terminal_dimensions()
    pack = load_locale_pack(loc_dir, lang)
    c = pack["console"]
    _host, _ips, url = _resolve_url()
    bar = "=" * min(76, max(20, cols))

    print("\033[2J\033[H", end="", flush=True)
    print(bar)
    print(fit_line(f"  {c['qrTitle']}  |  {url}", cols))
    print(bar)
    if QR_RENDER is not None:
        try:
            for ql in QR_RENDER(url, ascii_only=ascii_qr):
                print("    " + ql)
        except Exception:
            print(fit_line(f"  {c['qrUnavailable']}", cols))
    else:
        print(fit_line(f"  {c['qrUnavailable']}", cols))
    print(bar)
    wait_for_any_key(c["pressAnyKey"])


def prompt_language_switch(loc_dir: pathlib.Path, current_lang: str) -> str:
    idx_file = loc_dir / "index.json"
    if not idx_file.is_file():
        return current_lang
    index = json.loads(idx_file.read_text(encoding="utf-8"))
    langs = index.get("languages") or []
    pack = load_locale_pack(loc_dir, current_lang)
    c = pack["console"]
    cols, _rows = get_terminal_dimensions()
    bar = "=" * min(70, max(20, cols))
    print("\033[2J\033[H", end="")
    print(bar)
    print(fit_line("  " + c["chooseLangTitle"], cols))
    print(bar)
    for i, item in enumerate(langs, start=1):
        mark = "*" if item["code"] == current_lang else " "
        row = f"  [{i:2d}] {mark} {item['nativeName']} ({item['englishName']})  [{item['code']} / kb:{item['defaultKeyboard']}]"
        print(fit_line(row, cols))
    print(bar)
    try:
        choice = input(f"  {c.get('chooseLangPrompt', 'Select 1-11 (or Enter to cancel):')} ").strip()
    except (EOFError, KeyboardInterrupt):
        return current_lang
    if choice.isdigit():
        idx = int(choice) - 1
        if 0 <= idx < len(langs):
            sel = langs[idx]
            save_site_language(sel["code"], sel.get("defaultKeyboard", "us"))
            new_c = load_locale_pack(loc_dir, sel["code"])["console"]
            print("\n  " + new_c["langUpdated"])
            time.sleep(1.0)
            return sel["code"]
    return current_lang


def run_authenticated_admin_action(
    command_hints: List[str],
    c: Dict[str, str],
    title: str = "",
    detail_lines: Optional[List[str]] = None,
) -> None:
    """Require standard Linux PAM authentication (/bin/login) before privileged console actions."""
    cols, _rows = get_terminal_dimensions()
    bar = "=" * min(76, max(20, cols))

    print("\033[2J\033[H", end="", flush=True)
    print(bar)
    print(fit_line(f"  {title or c['bannerTitle']}", cols))
    print(bar)
    print("")
    if detail_lines:
        for dl in detail_lines:
            print(fit_line(f"  {dl}", cols))
        print("")
    if command_hints:
        print(fit_line(f"  {c['afterSignIn']}", cols))
        for hint in command_hints:
            print(fit_line(f"    {hint}", cols))
        print("")

    print(fit_line(f"  {c['authRequired']}", cols))
    print(fit_line(f"  {c['authPrompt']}", cols), end="", flush=True)
    try:
        key = read_single_key()
    except (EOFError, KeyboardInterrupt):
        print("", flush=True)
        return
    print("", flush=True)

    # Return cleanly to console menu unless user explicitly confirms Enter to sign in
    if key != "":
        return

    login_bin = shutil.which("login") or ("/bin/login" if pathlib.Path("/bin/login").is_file() else "")
    if login_bin:
        print("", flush=True)
        try:
            subprocess.run([login_bin], check=False)
        except KeyboardInterrupt:
            print("", flush=True)
    else:
        print("  ERROR: /bin/login unavailable; refusing unauthenticated shell.", flush=True)

    print("", flush=True)
    wait_for_any_key(c["pressAnyKey"])


def handle_os_patch_action(loc_dir: pathlib.Path, lang: str) -> None:
    pack = load_locale_pack(loc_dir, lang)
    c = pack["console"]
    rel = find_oscar_release_dir()
    if rel:
        rel_display = str(rel)
        dir_cmd = str(rel)
    else:
        rel_display = f"/opt/oscar ({c.get('releaseDirDefaultHint', 'or your OSCAR release directory')})"
        dir_cmd = "/opt/oscar"

    detail = [f"{c['releaseDirLabel']}: {rel_display}"]
    hints = [
        f"cd {dir_cmd}",
        f"sudo bash oscar.sh os-patch check   # {c['osPatchCheckLabel']}",
        f"sudo bash oscar.sh os-patch apply   # {c['osPatchApplyLabel']}",
    ]
    run_authenticated_admin_action(
        command_hints=hints,
        c=c,
        title=c["osPatchTitle"],
        detail_lines=detail,
    )


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="OSCAR 11-Language Appliance Console")
    parser.add_argument("--render-once", action="store_true", help="Render status screen once and exit")
    parser.add_argument("--lang", default="", help="Override display language code")
    parser.add_argument("--locales-dir", default="", help="Override locales directory")
    parser.add_argument("--ascii-qr", action="store_true", help="Render ASCII QR instead of Unicode blocks")
    args = parser.parse_args(argv)

    loc_dir = find_locales_dir(args.locales_dir)
    lang = read_current_lang(args.lang)

    if args.render_once:
        print(render_screen(loc_dir, lang, ascii_qr=args.ascii_qr))
        return 0

    is_tty = sys.stdin.isatty()

    while True:
        print("\033[2J\033[H", end="", flush=True)
        print(render_screen(loc_dir, lang, ascii_qr=args.ascii_qr), flush=True)
        phase = get_autoprovision_phase()
        if phase > 0:
            # Non-blocking wait (3s) so provisioning progress updates automatically while still allowing [L]
            try:
                ch = read_single_key(timeout=3.0)
            except EOFError:
                if not is_tty:
                    return 0
                time.sleep(1.0)
                continue
            except KeyboardInterrupt:
                if not is_tty:
                    return 0
                continue
            if ch == "l":
                lang = prompt_language_switch(loc_dir, lang)
            continue

        print("  > ", end="", flush=True)
        try:
            ch = read_single_key()
        except EOFError:
            if not is_tty:
                return 0
            time.sleep(1.0)
            continue
        except KeyboardInterrupt:
            if not is_tty:
                return 0
            continue

        if ch is None or ch in ("r", ""):
            continue

        pack = load_locale_pack(loc_dir, lang)
        c = pack["console"]

        if ch == "l":
            lang = prompt_language_switch(loc_dir, lang)
        elif ch == "q":
            show_qr_screen(loc_dir, lang, ascii_qr=args.ascii_qr)
        elif ch == "1":
            rel = find_oscar_release_dir()
            hints = [f"cd {rel}", "sudo bash oscar.sh stage-site-network", "sudo bash oscar.sh apply-site-network"] if rel else ["sudo oscar-wizard"]
            run_authenticated_admin_action(hints, c=c, title=c["menu1"])
        elif ch == "w" and has_wifi_nic():
            rel = find_oscar_release_dir()
            hints = [f"cd {rel}", "sudo bash oscar.sh configure-wifi"] if rel else ["sudo oscar-wizard"]
            run_authenticated_admin_action(hints, c=c, title=c["menuW"])
        elif ch == "2":
            rel = find_oscar_release_dir()
            hints = [f"cd {rel}", "sudo bash oscar.sh support-bundle"] if rel else ["sudo oscar-wizard"]
            run_authenticated_admin_action(hints, c=c, title=c["menu2"])
        elif ch == "3":
            run_authenticated_admin_action(["sudo oscar-wizard"], c=c, title=c["menu3"])
        elif ch == "p":
            handle_os_patch_action(loc_dir, lang)
        elif ch == "4":
            run_authenticated_admin_action([], c=c, title=c["menu4"])


if __name__ == "__main__":
    raise SystemExit(main())
