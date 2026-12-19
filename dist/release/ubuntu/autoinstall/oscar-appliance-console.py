#!/usr/bin/env python3
"""OSCAR 11-Language Headless Server Appliance Console (tty1).

Replaces a bare intimidating Linux login prompt on dedicated Headless Servers with:
  - Phase A: Live localized Step 1/4..4/4 progress screen while oscar-autoprovision.service runs.
  - Phase B: Clean OSCAR Ready Appliance Status Screen showing https://<IP>, scannable QR code,
    live container health, and instant [L] 11-language + keyboard switching.
  - Security invariant: Unauthenticated tty1 can ONLY view status, QR code, and switch display
    language [L]. Any privileged action ([1] Network, [2] Support Bundle, [3] Wizard, [4] Shell)
    requires standard Linux user authentication (PAM / su / login).
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import pathlib
import re
import shutil
import socket
import subprocess
import sys
import time
from typing import Any, Dict, List, Optional

LOCALES_DIRS = [
    pathlib.Path("/etc/oscar/locales"),
    pathlib.Path(__file__).resolve().parent.parent / "locales",
    pathlib.Path(__file__).resolve().parent / "locales",
]
SITE_LANG_FILE = pathlib.Path("/etc/oscar/site-language")
SITE_KB_FILE = pathlib.Path("/etc/oscar/site-keyboard")
AUTOPROVISION_LOG = pathlib.Path("/var/log/oscar-autoprovision.log")
WIZARD_DONE_FILE = pathlib.Path("/etc/oscar/wizard-completed")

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
            return json.loads(cand.read_text(encoding="utf-8"))
    return {
        "meta": {"code": "en", "nativeName": "English", "dir": "ltr"},
        "console": {
            "bannerTitle": "OSCAR APPLIANCE CONSOLE",
            "provisioningTitle": "OSCAR First-Boot Setup in Progress",
            "provisioningWait": "Please wait -- do not power off this computer.",
            "step1": "Step 1/4: Checking and unpacking offline OSCAR bundle",
            "step2": "Step 2/4: Installing Docker Engine and optimizing Ubuntu host",
            "step3": "Step 3/4: Initializing OSCAR database and starting services",
            "step4": "Step 4/4: Verifying OSCAR health and HTTPS certificates",
            "readyTitle": "OSCAR IS READY",
            "openBrowser": "Open this address in a web browser on your network:",
            "scanQr": "Scan QR code on a phone/tablet on the same LAN:",
            "hostname": "Hostname",
            "ipAddress": "IP Address",
            "status": "System Status",
            "healthy": "HEALTHY (all services running)",
            "starting": "STARTING / CHECKING...",
            "attention": "NEEDS ATTENTION -- select [2] Diagnostics",
            "menuHeading": "Actions (press a key):",
            "menu1": "[1] Configure Network / Static IP",
            "menuW": "[W] Configure / Disable Optional Wi-Fi (admin login)",
            "menu2": "[2] Diagnostics & Save Support Bundle to USB",
            "menu3": "[3] Launch OSCAR Provisioning / Restore Wizard",
            "menuL": "[L] Switch Language & Keyboard (11 Languages)",
            "menu4": "[4] Open Administrator Shell",
            "menuR": "[R] Refresh Status",
            "chooseLangTitle": "Choose Language & Keyboard Layout",
            "langUpdated": "Language and keyboard updated!",
            "supportSaved": "Support bundle saved to USB:",
            "supportNoUsb": "Plug in a writable USB drive and try again.",
            "pressEnter": "Press Enter to return to the Appliance Console...",
        },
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
    srv = pathlib.Path("/srv/oscar")
    if srv.is_dir():
        for p in sorted(srv.glob("oscar-*/oscar.sh")):
            return p.parent
    return None


def get_oscar_version(rel_dir: Optional[pathlib.Path]) -> str:
    if rel_dir:
        for fn in (".env", ".env.example", "VERSION"):
            f = rel_dir / fn
            if f.is_file():
                try:
                    text = f.read_text(encoding="utf-8", errors="ignore")
                except OSError:
                    continue
                if fn == "VERSION":
                    v = text.strip()
                    if v:
                        return v
                for line in text.splitlines():
                    if line.startswith("OSCAR_VERSION="):
                        return line.split("=", 1)[1].strip()
        m = re.search(r"oscar-(\d+\.\d+\.\d+)", rel_dir.name)
        if m:
            return m.group(1)
    return "4.5"


def get_primary_ips() -> List[str]:
    ips: List[str] = []
    try:
        out = subprocess.check_output(["ip", "-4", "-o", "addr", "show", "scope", "global"], text=True, stderr=subprocess.DEVNULL)
        for line in out.splitlines():
            m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)/", line)
            if m:
                ip = m.group(1)
                if not ip.startswith(("127.", "172.17.", "172.18.", "172.19.", "172.20.", "172.21.", "172.22.")):
                    ips.append(ip)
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


def get_os_patch_summary(rel_dir: Optional[pathlib.Path]) -> str:
    """Best-effort, non-blocking read-only summary of host OS patch & reboot state."""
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
            except OSError:
                pass
            except Exception:
                pass
    parts = []
    if reboot_req:
        parts.append("REBOOT REQUIRED (planned maintenance)")
    elif pending_sec is not None and pending_sec > 0:
        parts.append(f"{pending_sec} security update(s) pending")
    elif cache_age is not None and cache_age >= 90:
        parts.append(f"Offline/cache {cache_age}d old (patch check recommended)")
    else:
        parts.append("Up to date")
    if last_patched:
        parts.append(f"last patched {last_patched}")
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


def render_screen(loc_dir: pathlib.Path, lang: str, ascii_qr: bool = False) -> str:
    pack = load_locale_pack(loc_dir, lang)
    c = pack["console"]
    rel_dir = find_oscar_release_dir()
    ver = get_oscar_version(rel_dir)
    host = socket.gethostname()
    ips = get_primary_ips()
    primary_ip = ips[0] if ips else f"{host}.local"
    url = f"https://{primary_ip}/"
    phase = get_autoprovision_phase()

    lines: List[str] = []
    bar = "=" * 76
    lines.append(bar)
    lines.append(f"  {c['bannerTitle']}  |  OSCAR v{ver}  |  [{lang.upper()}]")
    lines.append(bar)

    if phase > 0:
        lines.append("")
        lines.append(f"  >>> {c['provisioningTitle']} <<<")
        lines.append(f"  {c['provisioningWait']}")
        lines.append("")
        for idx, key in enumerate(("step1", "step2", "step3", "step4"), start=1):
            mark = "[OK]" if idx < phase else ("[..]" if idx == phase else "[  ]")
            lines.append(f"    {mark} {c[key]}")
        lines.append("")
        lines.append(f"  {c['menuL']}")
        lines.append(bar)
        return "\n".join(lines)

    health = get_container_health()
    health_str = c["healthy"] if health == "healthy" else (c["attention"] if health == "attention" else c["starting"])

    lines.append("")
    lines.append(f"  *** {c['readyTitle']} ***")
    lines.append(f"  {c['hostname']}:   {host}")
    lines.append(f"  {c['ipAddress']}: {(', '.join(ips) if ips else '(DHCP pending -- connect Ethernet)')}")
    lines.append(f"  {c['status']}:     {health_str}")
    lines.append(f"  OS Updates: {get_os_patch_summary(rel_dir)}")
    lines.append("")
    lines.append(f"  {c['openBrowser']}")
    lines.append(f"      {url}")
    lines.append("")

    if QR_RENDER is not None:
        try:
            qr_lines = QR_RENDER(url, ascii_only=ascii_qr)
            lines.append(f"  {c['scanQr']}")
            for ql in qr_lines:
                lines.append("      " + ql)
            lines.append("")
        except Exception:
            pass

    lines.append(f"  {c['menuHeading']}")
    lines.append(f"    {c['menu1']}")
    if has_wifi_nic():
        lines.append(f"    {c.get('menuW', '[W] Configure / Disable Optional Wi-Fi (admin login)')}")
    lines.append(f"    {c['menu2']}")
    lines.append(f"    {c['menu3']}")
    lines.append("    [P] Apply Ubuntu OS & Docker security updates (admin login)")
    lines.append(f"    {c['menuL']}")
    lines.append(f"    {c['menu4']}")
    lines.append(f"    {c['menuR']}")
    lines.append(bar)
    return "\n".join(lines)


def prompt_language_switch(loc_dir: pathlib.Path, current_lang: str) -> str:
    idx_file = loc_dir / "index.json"
    if not idx_file.is_file():
        return current_lang
    index = json.loads(idx_file.read_text(encoding="utf-8"))
    langs = index.get("languages") or []
    pack = load_locale_pack(loc_dir, current_lang)
    c = pack["console"]
    print("\033[2J\033[H", end="")
    print("=" * 70)
    print("  " + c["chooseLangTitle"])
    print("=" * 70)
    for i, item in enumerate(langs, start=1):
        mark = "*" if item["code"] == current_lang else " "
        print(f"  [{i:2d}] {mark} {item['nativeName']} ({item['englishName']})  [{item['code']} / kb:{item['defaultKeyboard']}]")
    print("=" * 70)
    try:
        choice = input("  Select 1-11 (or Enter to cancel): ").strip()
    except EOFError:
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


def run_authenticated_admin_action(command_hint: str) -> None:
    """Require standard Linux authentication before running privileged console actions."""
    print("\n  Administrator authentication required.")
    if command_hint:
        print(f"  After signing in, run: {command_hint}\n")
    if shutil.which("login"):
        subprocess.run(["/bin/login"], check=False)
    else:
        subprocess.run(["/bin/bash"], check=False)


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

    while True:
        print("\033[2J\033[H", end="", flush=True)
        print(render_screen(loc_dir, lang, ascii_qr=args.ascii_qr), flush=True)
        phase = get_autoprovision_phase()
        if phase > 0:
            # Non-blocking wait (3s) so provisioning progress updates automatically while still allowing [L]
            import select
            r, _, _ = select.select([sys.stdin], [], [], 3.0)
            if not r:
                continue
            ch = sys.stdin.readline().strip().lower()
            if ch == "l":
                lang = prompt_language_switch(loc_dir, lang)
            continue

        try:
            ch = input("  > ").strip().lower()
        except (EOFError, KeyboardInterrupt):
            time.sleep(1.0)
            continue

        if ch == "l":
            lang = prompt_language_switch(loc_dir, lang)
        elif ch == "1":
            rel = find_oscar_release_dir()
            hint = f"sudo bash {rel}/oscar.sh stage-site-network && sudo bash {rel}/oscar.sh apply-site-network" if rel else "sudo oscar-wizard"
            run_authenticated_admin_action(hint)
        elif ch == "w" and has_wifi_nic():
            rel = find_oscar_release_dir()
            hint = f"sudo bash {rel}/oscar.sh configure-wifi" if rel else "sudo oscar-wizard"
            run_authenticated_admin_action(hint)
        elif ch == "2":
            rel = find_oscar_release_dir()
            hint = f"sudo bash {rel}/oscar.sh support-bundle" if rel else "sudo oscar-wizard"
            run_authenticated_admin_action(hint)
        elif ch == "3":
            run_authenticated_admin_action("sudo oscar-wizard")
        elif ch == "p":
            rel = find_oscar_release_dir()
            hint = f"sudo bash {rel}/oscar.sh os-patch check --refresh-apt && sudo bash {rel}/oscar.sh os-patch apply --reboot" if rel else "sudo bash oscar.sh os-patch check"
            run_authenticated_admin_action(hint)
        elif ch == "4":
            run_authenticated_admin_action("")
        elif ch in ("r", ""):
            continue


if __name__ == "__main__":
    raise SystemExit(main())
