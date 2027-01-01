#!/usr/bin/env bash
set -Eeuo pipefail

# OSCAR SCADA-Grade Ubuntu Host OS & Docker Patch Orchestrator
#
# Provides deterministic, zero-surprise OS & Docker CE security patching for
# connected and air-gapped (Mode 1) Ubuntu 24.04 / 26.04 LTS OSCAR appliances:
#   - Hard preflight gates: UPS on-battery refusal, /boot & / free-space floor
#     with safe obsolete-kernel pruning (always retaining uname -r + fallback),
#     active backup/update wait-for-idle with cancellation, dpkg health check.
#   - LUKS2 + TPM2 bootloader protection: blocks unattended/remote reboot when
#     shim/grub/Secure Boot/firmware updates are pending unless recovery key
#     availability is explicitly acknowledged.
#   - Docker Engine safety: separates same-major security patches from major-
#     version jumps and guarantees Docker package holds are restored via trap.
#   - Air-gapped cryptographic trust: exports zero-secret dpkg status manifests,
#     builds delta patch bundles using official Ubuntu + Docker repos, and
#     verifies the complete offline chain (official host keyrings -> gpgv
#     InRelease -> Packages SHA-256 -> every .deb SHA-256) with zero
#     [trusted=yes] shortcuts before apt-get --no-download touches dpkg.
#   - Post-reboot verification: installs a one-shot systemd unit that verifies
#     Docker + 3/3 healthy OSCAR containers + /login HTTP 200 after reboot.

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)
if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
    # shellcheck source=oscar-common.sh
    source "$script_dir/oscar-common.sh"
fi

STATE_DIR=${OSCAR_OS_PATCH_STATE_DIR:-/var/lib/oscar}
STATE_FILE="$STATE_DIR/os-patch-state.json"
PRE_VERSIONS_FILE="$STATE_DIR/os-patch-pre-versions.txt"
LOG_DIR=${OSCAR_OS_PATCH_LOG_DIR:-/var/log/oscar}
LOG_FILE="$LOG_DIR/os-patch.log"
LOCK_DIR=${OSCAR_OS_PATCH_LOCK_DIR:-/run/oscar}
PATCH_LOCK_FILE="$LOCK_DIR/oscar-os-patch.lock"
STORAGE_LOCK_FILE="$LOCK_DIR/oscar-storage.lock"
UPS_STATUS_FILE=${OSCAR_OS_PATCH_UPS_FILE:-/run/oscar-ups/status.json}
DPKG_STATUS_FILE=${OSCAR_OS_PATCH_DPKG_STATUS:-/var/lib/dpkg/status}
BOOT_MIN_MIB=${OSCAR_OS_PATCH_BOOT_MIN_MIB:-350}
ROOT_MIN_MIB=${OSCAR_OS_PATCH_ROOT_MIN_MIB:-2048}
DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

usage() {
    cat <<'EOF'
OSCAR Ubuntu Host OS & Docker Patch Orchestrator

Usage:
  sudo bash oscar.sh os-patch status [--json]
  sudo bash oscar.sh os-patch check [--json] [--refresh-apt] [--bundle ZIP]
  sudo bash oscar.sh os-patch apply [OPTIONS]
      [--bundle ZIP]                Apply cryptographically verified offline patch bundle (zero internet)
      [--include-docker]            Include same-major Docker CE security patches (default)
      [--no-docker]                 Skip Docker CE packages (Ubuntu OS packages only)
      [--include-docker-major]      Allow Docker CE major-version upgrades (blocked by default)
      [--reboot]                    Perform controlled reboot if /var/run/reboot-required is set
      [--force-reboot]              Reboot after patching even if reboot-required was not flagged
      [--ack-tpm2-recovery-key]     Acknowledge LUKS2/TPM2 recovery passphrase is physically on hand
      [--wait-for-idle-seconds N]   Wait up to N seconds (0-3600) for active backups/updates (default: 600)
      [--cancel-file PATH]          Optional cancel-marker path honored during wait-for-idle
      [--skip-backup-sync]          Skip optional pre-patch incremental USB NVMe backup sync
      [--skip-host-check]           Skip post-patch oscar.sh host-check verification
      [--yes]                       Non-interactive confirmation
      [--json]                      Emit structured JSON result
  sudo bash oscar.sh os-patch export-manifest [--output PATH] [--json]
  bash oscar.sh os-patch build-bundle --manifest FILE --output ZIP [--include-docker] [--include-docker-major] [--use-docker]
  bash oscar.sh os-patch verify-bundle --bundle ZIP [--json]
  sudo bash oscar.sh os-patch verify-after-reboot

Safety invariants:
  - Refuses to patch while running on UPS battery power.
  - Refuses to patch if /boot has < 350 MiB free (after safe obsolete-kernel cleanup) or / has < 2 GiB free.
  - Always preserves the running kernel plus at least one fallback kernel in GRUB.
  - Always restores apt-mark hold on Docker runtime packages on exit or abort.
  - Blocks remote/automated reboot on LUKS2+TPM2 hosts with pending bootloader/Secure-Boot updates
    unless --ack-tpm2-recovery-key is explicitly provided.
EOF
}

log_msg() {
    local ts msg
    ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    msg="[$ts] $*"
    printf '%s\n' "$msg" >&2
    if [[ -d $LOG_DIR || $(id -u) -eq 0 ]]; then
        mkdir -p "$LOG_DIR" 2>/dev/null || true
        if [[ ! -L $LOG_FILE ]] && { [[ -w $LOG_FILE ]] || [[ ! -e $LOG_FILE && -w $(dirname "$LOG_FILE") ]]; }; then
            { printf '%s\n' "$msg" >> "$LOG_FILE"; } 2>/dev/null || true
        fi
    fi
}

die() {
    log_msg "ERROR: $*"
    exit 1
}

require_root() {
    if [[ ${OSCAR_OS_PATCH_ALLOW_NONROOT:-0} == 1 ]]; then
        return 0
    fi
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        die "This command requires root privileges. Run with sudo."
    fi
}

require_linux() {
    if [[ $(uname -s) != Linux ]]; then
        die "oscar.sh os-patch is supported on Ubuntu/Linux hosts only (use 'oscar.sh macos patch' on macOS or 'oscar-migrate-wsl.ps1 -Mode patch' on Windows)."
    fi
}

# ---------------------------------------------------------------------------
# Python helper engine (pure stdlib: metadata, UPS/TPM2/boot checks,
# cryptographic offline bundle verification, and safe JSON generation)
# ---------------------------------------------------------------------------
run_patch_py() {
    OSCAR_OS_PATCH_SCRIPT_DIR="$script_dir" python3 - "$@" <<'PY'
import base64
import datetime
import gzip
import hashlib
import json
import os
import pathlib
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

DOCKER_PKGS = [
    "docker-ce",
    "docker-ce-cli",
    "containerd.io",
    "docker-buildx-plugin",
    "docker-compose-plugin",
]

BOOTLOADER_RE = re.compile(
    r"^(shim-signed|shim|grub-efi|grub-pc|grub2-common|grub-common|fwupd|mokutil|secureboot-db|systemd-boot|tpm2-)"
)
KERNEL_RE = re.compile(r"^(linux-image-|linux-generic|linux-signed-|linux-headers-|linux-modules-)")

# Official Ubuntu LTS standard security support EOL dates (5-year standard window)
UBUNTU_LTS_EOL = {
    "22.04": "2027-06-01",
    "24.04": "2029-05-31",
    "26.04": "2031-04-30",
    "28.04": "2033-04-30",
    "30.04": "2035-04-30",
}

ALLOWED_APT_HOSTS = frozenset([
    "archive.ubuntu.com",
    "security.ubuntu.com",
    "ports.ubuntu.com",
    "download.docker.com",
])

MAX_BUNDLE_FILES = 5000
MAX_BUNDLE_UNCOMPRESSED_BYTES = 4 * 1024 * 1024 * 1024  # 4 GiB

DPKG_KEEP_FIELDS = frozenset([
    "Package",
    "Status",
    "Priority",
    "Section",
    "Installed-Size",
    "Architecture",
    "Multi-Arch",
    "Source",
    "Version",
    "Replaces",
    "Provides",
    "Depends",
    "Pre-Depends",
    "Recommends",
    "Conflicts",
    "Breaks",
    "Essential",
])


def utc_now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_os_release() -> dict:
    info = {}
    p = pathlib.Path(os.environ.get("OSCAR_OS_PATCH_OS_RELEASE", "/etc/os-release"))
    if p.is_file():
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            v = v.strip().strip('"').strip("'")
            info[k] = v
    return info


def parse_upstream_major(ver: str):
    if not ver:
        return None
    s = ver.strip()
    if ":" in s:
        s = s.split(":", 1)[1]
    m = re.match(r"^(\d+)", s)
    return int(m.group(1)) if m else None


def get_fs_stats(path_str: str) -> dict:
    sim_boot = os.environ.get("OSCAR_OS_PATCH_SIMULATE_BOOT_FREE_MIB", "").strip()
    if path_str == "/boot" and sim_boot:
        free_mib = int(sim_boot)
        total_mib = max(2048, free_mib + 1024)
        used_mib = max(0, total_mib - free_mib)
        used_pct = round((used_mib / total_mib) * 100.0, 1) if total_mib > 0 else 0.0
        return {
            "path": path_str,
            "totalBytes": total_mib * 1024 * 1024,
            "freeBytes": free_mib * 1024 * 1024,
            "freeMiB": free_mib,
            "usedPct": used_pct,
        }
    target = path_str if os.path.exists(path_str) else "/"
    st = os.statvfs(target)
    total = st.f_frsize * st.f_blocks
    avail = st.f_frsize * st.f_bavail
    used = max(0, total - st.f_frsize * st.f_bfree)
    used_pct = round((used / total) * 100.0, 1) if total > 0 else 0.0
    return {
        "path": target,
        "totalBytes": int(total),
        "freeBytes": int(avail),
        "freeMiB": int(avail // (1024 * 1024)),
        "usedPct": used_pct,
    }


def check_ups_battery() -> dict:
    ups_path = pathlib.Path(os.environ.get("OSCAR_OS_PATCH_UPS_FILE", "/run/oscar-ups/status.json"))
    if not ups_path.is_file() or ups_path.is_symlink():
        return {"available": False, "onBattery": False, "status": "UNCONFIGURED", "batteryChargePct": None}
    try:
        doc = json.loads(ups_path.read_text(encoding="utf-8", errors="replace"))
    except Exception:
        return {"available": False, "onBattery": False, "status": "UNREADABLE", "batteryChargePct": None}
    status_str = str(doc.get("status") or doc.get("upsStatus") or "").upper()
    on_batt = bool(doc.get("onBattery")) or ("OB" in status_str.split()) or (status_str in ("ON_BATTERY", "LOW_BATTERY", "OB", "LB"))
    return {
        "available": True,
        "onBattery": on_batt,
        "status": status_str or "UNKNOWN",
        "batteryChargePct": doc.get("batteryChargePct"),
    }


def detect_tpm2_luks() -> dict:
    if os.environ.get("OSCAR_OS_PATCH_SIMULATE_TPM2", "") == "1":
        return {"luksActive": True, "tpm2Active": True, "reason": "simulated-tpm2-luks"}
    luks_active = False
    tpm2_active = False
    reasons = []
    crypttab = pathlib.Path("/etc/crypttab")
    if crypttab.is_file():
        for line in crypttab.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            luks_active = True
            if "tpm2-device" in s or "tpm2-pcrs" in s or "clevis" in s:
                tpm2_active = True
                reasons.append("crypttab-tpm2")
    try:
        out = subprocess.check_output(
            ["lsblk", "-rn", "-o", "NAME,FSTYPE,PATH"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        )
        luks_devs = []
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[1] == "crypto_LUKS":
                luks_active = True
                luks_devs.append(parts[2])
        if luks_devs and os.geteuid() == 0 and shutil.which("cryptsetup") and not tpm2_active:
            for dev in luks_devs[:4]:
                try:
                    dump = subprocess.check_output(
                        ["cryptsetup", "luksDump", dev],
                        stderr=subprocess.DEVNULL,
                        text=True,
                        timeout=5,
                    )
                    if "systemd-tpm2" in dump or "clevis" in dump:
                        tpm2_active = True
                        reasons.append(f"luksDump:{dev}")
                        break
                except Exception:
                    pass
    except Exception:
        pass
    return {"luksActive": luks_active, "tpm2Active": tpm2_active, "reason": ",".join(reasons) if reasons else None}


def get_held_packages() -> set:
    if not shutil.which("apt-mark"):
        return set()
    try:
        out = subprocess.check_output(["apt-mark", "showhold"], stderr=subprocess.DEVNULL, text=True, timeout=10)
        return {line.strip() for line in out.splitlines() if line.strip()}
    except Exception:
        return set()


def get_installed_package_versions(pkgs=None) -> dict:
    if not shutil.which("dpkg-query"):
        return {}
    cmd = ["dpkg-query", "-W", "-f=${Package}\t${Status}\t${Version}\n"]
    if pkgs:
        cmd.extend(pkgs)
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=15)
    versions = {}
    for line in res.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) >= 3 and parts[1].strip().endswith(" ok installed"):
            versions[parts[0]] = parts[2]
    return versions


def get_apt_cache_age_days():
    lists_dir = pathlib.Path(os.environ.get("OSCAR_OS_PATCH_APT_LISTS_DIR", "/var/lib/apt/lists"))
    if not lists_dir.is_dir():
        return None
    newest = None
    try:
        for entry in lists_dir.iterdir():
            if entry.is_file() and (entry.name.endswith("InRelease") or entry.name.endswith("Release") or entry.name.endswith("Packages")):
                mt = entry.stat().st_mtime
                if newest is None or mt > newest:
                    newest = mt
    except Exception:
        return None
    if newest is None:
        return None
    age_days = max(0, int((datetime.datetime.now(datetime.timezone.utc).timestamp() - newest) // 86400))
    return age_days


def get_last_patched_iso(state_doc: dict):
    if state_doc and isinstance(state_doc.get("lastPatchedAt"), str) and state_doc["lastPatchedAt"].strip():
        return state_doc["lastPatchedAt"].strip()
    candidates = [
        pathlib.Path("/var/lib/apt/periodic/upgrade-stamp"),
        pathlib.Path("/var/log/unattended-upgrades/unattended-upgrades-dpkg.log"),
        pathlib.Path("/var/log/dpkg.log"),
    ]
    newest = None
    for p in candidates:
        try:
            if p.is_file():
                mt = p.stat().st_mtime
                if newest is None or mt > newest:
                    newest = mt
        except Exception:
            pass
    if newest is None:
        return None
    return datetime.datetime.fromtimestamp(newest, tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_state(state_file: str) -> dict:
    p = pathlib.Path(state_file)
    if not p.is_file() or p.is_symlink():
        return {}
    try:
        return json.loads(p.read_text(encoding="utf-8", errors="replace"))
    except Exception:
        return {}


def write_state(state_file: str, updates: dict):
    p = pathlib.Path(state_file)
    p.parent.mkdir(parents=True, exist_ok=True)
    cur = read_state(state_file)
    cur.update(updates)
    cur["updatedAt"] = utc_now_iso()
    tmp = p.parent / f".{p.name}.tmp.{os.getpid()}"
    tmp.write_text(json.dumps(cur, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o644)
    os.replace(tmp, p)


def get_reboot_required() -> dict:
    rr = pathlib.Path(os.environ.get("OSCAR_OS_PATCH_REBOOT_FILE", "/var/run/reboot-required"))
    rr_pkgs = pathlib.Path(os.environ.get("OSCAR_OS_PATCH_REBOOT_PKGS_FILE", "/var/run/reboot-required.pkgs"))
    required = rr.is_file()
    pkgs = []
    if required and rr_pkgs.is_file():
        for line in rr_pkgs.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if s and s not in pkgs:
                pkgs.append(s)
            if len(pkgs) >= 32:
                break
    return {"rebootRequired": required, "rebootRequiredPackages": pkgs}


def compute_lts_eol(version_id: str) -> dict:
    eol_str = UBUNTU_LTS_EOL.get(version_id)
    if not eol_str:
        return {"ltsEolDate": None, "ltsEolDaysRemaining": None}
    eol_dt = datetime.datetime.strptime(eol_str, "%Y-%m-%d").replace(tzinfo=datetime.timezone.utc)
    days = int((eol_dt - datetime.datetime.now(datetime.timezone.utc)).total_seconds() // 86400)
    return {"ltsEolDate": eol_str, "ltsEolDaysRemaining": days}


def inspect_upgradable_packages(apt_opts=None) -> dict:
    """Uses apt-get -s upgrade (zero mutations) + apt-cache policy to classify upgrades."""
    apt_opts = list(apt_opts or [])
    installed_docker = get_installed_package_versions(DOCKER_PKGS)
    held = get_held_packages()

    ubuntu_security = []
    ubuntu_other = []
    docker_updates = []
    bootloader_updates = []
    kernel_updates = []

    if not shutil.which("apt-get"):
        return {
            "ubuntuSecurityPackages": [],
            "ubuntuOtherPackages": [],
            "dockerUpdates": [],
            "bootloaderPackages": [],
            "kernelPackages": [],
            "pendingSecurityCount": 0,
            "pendingTotalCount": 0,
            "pendingDockerCount": 0,
            "dockerMajorBump": False,
            "rebootLikely": False,
        }

    # 1. Inspect standard upgradable non-held packages via apt-get -s upgrade --with-new-pkgs
    #    (--with-new-pkgs captures Ubuntu kernel security updates without ever removing packages).
    #    Use Debug::NoLocking=true so non-root read-only checks work cleanly.
    sim_cmd = [
        "apt-get", "-s", "-o", "Debug::NoLocking=true", "-o", "APT::Get::Show-Upgraded=true",
        *apt_opts, "upgrade", "--with-new-pkgs",
    ]
    res = subprocess.run(sim_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
    # Parse Inst lines: Inst <pkg> [<old>] (<new> <origin>)
    inst_re = re.compile(r"^Inst\s+(\S+)\s+(?:\[([^\]]+)\]\s+)?\(([^ ]+)\s+([^)]+)\)")
    seen = set()
    for line in res.stdout.splitlines():
        m = inst_re.match(line.strip())
        if not m:
            continue
        pkg, old_v, new_v, origin = m.group(1), (m.group(2) or ""), m.group(3), m.group(4)
        seen.add(pkg)
        is_sec = ("-security" in origin.lower()) or ("security.ubuntu.com" in origin.lower())
        entry = {"package": pkg, "installed": old_v, "candidate": new_v, "origin": origin}
        if pkg in DOCKER_PKGS:
            im = parse_upstream_major(old_v)
            cm = parse_upstream_major(new_v)
            entry["installedMajor"] = im
            entry["candidateMajor"] = cm
            entry["majorBump"] = (im is not None and cm is not None and cm > im)
            entry["held"] = pkg in held
            docker_updates.append(entry)
        elif is_sec:
            ubuntu_security.append(entry)
        else:
            ubuntu_other.append(entry)
        if BOOTLOADER_RE.match(pkg):
            bootloader_updates.append(pkg)
        if KERNEL_RE.match(pkg):
            kernel_updates.append(pkg)

    # 2. Explicitly check held Docker packages via apt-cache policy so operators see held Docker updates too!
    if installed_docker and shutil.which("apt-cache"):
        for pkg, inst_v in installed_docker.items():
            if pkg in seen:
                continue
            p_cmd = ["apt-cache", *apt_opts, "policy", pkg]
            pr = subprocess.run(p_cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=20)
            cand_v = None
            for pl in pr.stdout.splitlines():
                s = pl.strip()
                if s.startswith("Candidate:"):
                    cand_v = s.split(":", 1)[1].strip()
                    break
            if cand_v and cand_v != "(none)" and cand_v != inst_v:
                # Confirm candidate > installed via dpkg --compare-versions
                cmp_rc = subprocess.run(["dpkg", "--compare-versions", cand_v, "gt", inst_v]).returncode
                if cmp_rc == 0:
                    im = parse_upstream_major(inst_v)
                    cm = parse_upstream_major(cand_v)
                    docker_updates.append({
                        "package": pkg,
                        "installed": inst_v,
                        "candidate": cand_v,
                        "origin": "download.docker.com",
                        "installedMajor": im,
                        "candidateMajor": cm,
                        "majorBump": (im is not None and cm is not None and cm > im),
                        "held": pkg in held,
                    })

    # Optional simulated bootloader candidate for negative TPM2 testing
    sim_bl = os.environ.get("OSCAR_OS_PATCH_SIMULATE_BOOTLOADER_CANDIDATE", "").strip()
    if sim_bl:
        if sim_bl not in bootloader_updates:
            bootloader_updates.append(sim_bl)
        ubuntu_security.append({"package": sim_bl, "installed": "1.0", "candidate": "1.1", "origin": "Ubuntu:security"})

    docker_major_bump = any(d.get("majorBump") for d in docker_updates)
    reboot_likely = bool(kernel_updates or bootloader_updates or any(
        p["package"] in ("libc6", "systemd", "dbus", "openssl", "libssl3", "libssl3t64")
        for p in (ubuntu_security + ubuntu_other)
    ))
    return {
        "ubuntuSecurityPackages": ubuntu_security,
        "ubuntuOtherPackages": ubuntu_other,
        "dockerUpdates": docker_updates,
        "bootloaderPackages": sorted(set(bootloader_updates)),
        "kernelPackages": sorted(set(kernel_updates)),
        "pendingSecurityCount": len(ubuntu_security),
        "pendingTotalCount": len(ubuntu_security) + len(ubuntu_other) + len(docker_updates),
        "pendingDockerCount": len(docker_updates),
        "dockerMajorBump": docker_major_bump,
        "rebootLikely": reboot_likely,
    }


def dearmor_pgp_key(src_path: pathlib.Path, dst_path: pathlib.Path):
    raw = src_path.read_bytes()
    if b"-----BEGIN PGP PUBLIC KEY BLOCK-----" not in raw:
        dst_path.write_bytes(raw)
        return
    lines = raw.decode("ascii", errors="strict").splitlines()
    in_body = False
    b64_lines = []
    for line in lines:
        s = line.strip()
        if s.startswith("-----BEGIN PGP PUBLIC KEY BLOCK-----"):
            in_body = False
            continue
        if s.startswith("-----END PGP PUBLIC KEY BLOCK-----"):
            break
        if not in_body:
            if s == "":
                in_body = True
            continue
        if s.startswith("="):  # CRC24 footer
            break
        b64_lines.append(s)
    decoded = base64.b64decode("".join(b64_lines), validate=True)
    if not decoded:
        raise ValueError(f"Empty ASCII-armored PGP keyring: {src_path}")
    dst_path.write_bytes(decoded)


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def safe_extract_zip(zip_path: pathlib.Path, dst_root: pathlib.Path):
    if not zip_path.is_file() or zip_path.is_symlink():
        raise ValueError(f"Offline patch bundle not found or unsafe symlink: {zip_path}")
    dst_resolved = dst_root.resolve()
    total_size = 0
    drive_re = re.compile(r"^[A-Za-z]:")
    with zipfile.ZipFile(zip_path, "r") as zf:
        infos = zf.infolist()
        if not infos or len(infos) > MAX_BUNDLE_FILES:
            raise ValueError(f"Rejected offline patch bundle with invalid entry count: {len(infos)}")
        for info in infos:
            raw = info.filename
            if not raw or "\x00" in raw or "\\" in raw or raw.startswith("/") or drive_re.match(raw):
                raise ValueError(f"Rejected unsafe archive path: {raw!r}")
            parts = [p for p in raw.split("/") if p != ""]
            if not parts or any(p in (".", "..") for p in parts):
                raise ValueError(f"Rejected Zip-Slip traversal entry: {raw!r}")
            unix_mode = info.external_attr >> 16
            ftype = stat.S_IFMT(unix_mode)
            if ftype and ftype not in (stat.S_IFREG, stat.S_IFDIR):
                raise ValueError(f"Rejected symlink or special file in bundle: {raw!r}")
            total_size += max(0, info.file_size)
            if total_size > MAX_BUNDLE_UNCOMPRESSED_BYTES:
                raise ValueError("Rejected offline patch bundle exceeding 4 GiB uncompressed limit")
            target = (dst_resolved / pathlib.PurePosixPath(*parts)).resolve()
            if dst_resolved not in target.parents and target != dst_resolved:
                raise ValueError(f"Rejected Zip-Slip target escape: {raw!r}")
        for info in infos:
            parts = [p for p in info.filename.split("/") if p != ""]
            target = dst_resolved.joinpath(*parts)
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            if target.is_symlink():
                raise ValueError(f"Refused pre-existing symlink during extraction: {target}")
            with zf.open(info, "r") as src_fh, target.open("wb") as dst_fh:
                shutil.copyfileobj(src_fh, dst_fh, 1024 * 1024)


def parse_clearsigned_inrelease_sha256(inrelease_path: pathlib.Path) -> dict:
    """Extracts relative-path -> (sha256, size) strictly from the signed PGP message body."""
    text = inrelease_path.read_text(encoding="utf-8", errors="replace")
    lines = text.splitlines()
    in_msg = False
    seen_header_blank = False
    in_sha256 = False
    entries = {}
    for line in lines:
        if line.startswith("-----BEGIN PGP SIGNED MESSAGE-----"):
            in_msg = True
            seen_header_blank = False
            continue
        if line.startswith("-----BEGIN PGP SIGNATURE-----"):
            break
        if not in_msg:
            continue
        if not seen_header_blank:
            if line.strip() == "":
                seen_header_blank = True
            continue
        # Handle RFC 4880 dash-escaping
        if line.startswith("- "):
            line = line[2:]
        if not line.startswith(" ") and not line.startswith("\t"):
            in_sha256 = line.strip() == "SHA256:"
            continue
        if in_sha256:
            parts = line.strip().split()
            if len(parts) == 3 and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0]):
                entries[parts[2]] = (parts[0].lower(), int(parts[1]))
    return entries


def parse_packages_sha256(packages_path: pathlib.Path) -> dict:
    """Maps deb basename -> set of allowed SHA-256 digests from a verified Packages index."""
    allowed = {}
    cur_fn = None
    cur_sha = None
    cur_pkg = None
    cur_ver = None

    def flush():
        nonlocal cur_fn, cur_sha, cur_pkg, cur_ver
        if cur_fn and cur_sha:
            bname = pathlib.PurePosixPath(cur_fn).name
            # APT caches downloaded debs using URL-encoded colons (%3a) in basename!
            apt_name = f"{cur_pkg}_{cur_ver.replace(':', '%3a')}_" if (cur_pkg and cur_ver) else ""
            allowed.setdefault(bname, set()).add(cur_sha.lower())
            if apt_name:
                # Also map the exact APT archive filename (<pkg>_<ver-encoded>_<arch>.deb)
                arch_part = bname.rsplit("_", 1)[-1] if "_" in bname else ""
                if arch_part:
                    allowed.setdefault(apt_name + arch_part, set()).add(cur_sha.lower())
        cur_fn = cur_sha = cur_pkg = cur_ver = None

    with packages_path.open("r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            line = raw_line.rstrip("\r\n")
            if line == "":
                flush()
                continue
            if line.startswith("Filename:"):
                cur_fn = line.split(":", 1)[1].strip()
            elif line.startswith("SHA256:"):
                cur_sha = line.split(":", 1)[1].strip()
            elif line.startswith("Package:"):
                cur_pkg = line.split(":", 1)[1].strip()
            elif line.startswith("Version:"):
                cur_ver = line.split(":", 1)[1].strip()
        flush()
    return allowed


def verify_offline_bundle(zip_path_str: str, extract_to: str = None) -> dict:
    """
    Verifies the complete offline cryptographic chain with ZERO [trusted=yes]:
      1. Safe ZIP extraction (Zip-Slip / symlink / size caps)
      2. Strict allowlist on apt-sources.list origins (Ubuntu + Docker official only)
      3. gpgv verification of every *_InRelease against official host keyrings
      4. SHA-256 verification of every *_Packages against its GPG-verified InRelease
      5. SHA-256 verification of 100% of bundled .deb files against verified Packages
    """
    if not shutil.which("gpgv"):
        raise RuntimeError("gpgv is required to cryptographically verify offline Ubuntu/Docker InRelease signatures.")

    tmp_cleanup = None
    if extract_to:
        work = pathlib.Path(extract_to)
        work.mkdir(parents=True, exist_ok=True)
    else:
        tmp_cleanup = tempfile.mkdtemp(prefix="oscar-ospatch-verify-")
        work = pathlib.Path(tmp_cleanup)

    try:
        safe_extract_zip(pathlib.Path(zip_path_str), work)
        meta_path = work / "meta" / "manifest.json"
        sources_path = work / "meta" / "apt-sources.list"
        lists_dir = work / "apt-lists"
        debs_dir = work / "debs"
        for req in (meta_path, sources_path, lists_dir, debs_dir):
            if not req.exists():
                raise ValueError(f"Offline patch bundle is missing required component: {req.name}")

        manifest = json.loads(meta_path.read_text(encoding="utf-8"))
        # Validate sources.list strictly against official allowlist (NO [trusted=yes], NO file://)
        sources_lines = []
        for raw_line in sources_path.read_text(encoding="utf-8").splitlines():
            s = raw_line.strip()
            if not s or s.startswith("#"):
                continue
            if "trusted=yes" in s.lower() or "allow-insecure" in s.lower():
                raise ValueError(f"Rejected insecure APT option in bundle sources.list: {s}")
            m = re.match(r"^deb\s+(?:\[[^\]]+\]\s+)?(https?://([^/\s]+)/\S+)\s+(\S+)\s+(.+)$", s)
            if not m:
                raise ValueError(f"Rejected malformed APT source line in bundle: {s}")
            host = m.group(2).lower()
            if host not in ALLOWED_APT_HOSTS:
                raise ValueError(f"Rejected untrusted APT repository host in bundle: {host}")
            sources_lines.append((host, m.group(1), m.group(3), m.group(4)))
        if not sources_lines:
            raise ValueError("Offline patch bundle contains zero APT source entries.")

        # Prepare official host keyrings (binary .gpg for gpgv; dearmor docker.asc cleanly in pure Python)
        keyring_dir = work / ".keyrings"
        keyring_dir.mkdir(mode=0o755, exist_ok=True)
        os.chmod(keyring_dir, 0o755)
        override_kr = os.environ.get("OSCAR_OS_PATCH_KEYRINGS", "").strip()
        script_dir_env = os.environ.get("OSCAR_OS_PATCH_SCRIPT_DIR", "").strip()
        ubuntu_keyrings = []
        docker_keyrings = []
        if override_kr:
            for idx, kp in enumerate(override_kr.split(":")):
                p = pathlib.Path(kp)
                if p.is_file():
                    out_kr = keyring_dir / f"override-{idx}.gpg"
                    dearmor_pgp_key(p, out_kr)
                    os.chmod(out_kr, 0o644)
                    ubuntu_keyrings.append(out_kr)
                    docker_keyrings.append(out_kr)
        else:
            for idx, kp in enumerate([
                "/usr/share/keyrings/ubuntu-archive-keyring.gpg",
                "/etc/apt/trusted.gpg.d/ubuntu-keyring-2018-archive.gpg",
            ]):
                p = pathlib.Path(kp)
                if p.is_file():
                    out_kr = keyring_dir / f"ubuntu-{idx}.gpg"
                    dearmor_pgp_key(p, out_kr)
                    os.chmod(out_kr, 0o644)
                    ubuntu_keyrings.append(out_kr)
            docker_candidates = [
                "/etc/apt/keyrings/docker.asc",
                "/etc/apt/keyrings/docker.gpg",
                "/usr/share/keyrings/docker-archive-keyring.gpg",
            ]
            if script_dir_env:
                docker_candidates.append(str(pathlib.Path(script_dir_env) / "docker-archive-keyring.asc"))
            for idx, kp in enumerate(docker_candidates):
                p = pathlib.Path(kp)
                if p.is_file():
                    out_kr = keyring_dir / f"docker-{idx}.gpg"
                    dearmor_pgp_key(p, out_kr)
                    os.chmod(out_kr, 0o644)
                    docker_keyrings.append(out_kr)

        if not ubuntu_keyrings:
            raise RuntimeError("No official Ubuntu archive keyring found on host (/usr/share/keyrings/ubuntu-archive-keyring.gpg).")

        inrelease_files = sorted(lists_dir.glob("*_InRelease"))
        if not inrelease_files:
            raise ValueError("Offline patch bundle contains no GPG-signed *_InRelease metadata files.")

        verified_inreleases = []
        verified_packages_files = set()
        allowed_deb_sha256 = {}

        # Verify every InRelease via gpgv and verify every Packages file belonging to it
        for ir in inrelease_files:
            is_docker_ir = ir.name.startswith("download.docker.com_")
            is_ubuntu_ir = any(ir.name.startswith(h + "_") for h in ("archive.ubuntu.com", "security.ubuntu.com", "ports.ubuntu.com"))
            if not (is_docker_ir or is_ubuntu_ir):
                raise ValueError(f"Rejected InRelease from unrecognized origin: {ir.name}")
            krs = docker_keyrings if is_docker_ir else ubuntu_keyrings
            if not krs:
                raise RuntimeError(f"Bundle contains Docker repo {ir.name} but host has no Docker keyring (/etc/apt/keyrings/docker.asc).")
            gpg_cmd = ["gpgv"]
            for kr in krs:
                gpg_cmd.extend(["--keyring", str(kr)])
            gpg_cmd.append(str(ir))
            gr = subprocess.run(gpg_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=20)
            if gr.returncode != 0:
                raise ValueError(f"GPG signature verification FAILED for {ir.name}: {gr.stderr.strip()}")
            verified_inreleases.append(ir.name)

            # Map prefix: e.g. archive.ubuntu.com_ubuntu_dists_resolute_InRelease -> prefix archive.ubuntu.com_ubuntu_dists_resolute_
            prefix = ir.name[:-len("InRelease")]
            ir_digests = parse_clearsigned_inrelease_sha256(ir)
            if not ir_digests:
                raise ValueError(f"No SHA256 index entries found inside verified {ir.name}")

            # Find all Packages files matching this prefix
            for pf in sorted(lists_dir.glob(prefix + "*_Packages")):
                rel_name = pf.name[len(prefix):].replace("_", "/")
                if rel_name not in ir_digests:
                    raise ValueError(f"Bundled Packages index {pf.name} ({rel_name}) is not listed in signed {ir.name}")
                expected_sha, expected_size = ir_digests[rel_name]
                actual_size = pf.stat().st_size
                actual_sha = sha256_file(pf)
                if actual_size != expected_size or actual_sha != expected_sha:
                    raise ValueError(
                        f"Tampered Packages index detected ({pf.name}): expected sha256={expected_sha} size={expected_size}, "
                        f"got sha256={actual_sha} size={actual_size}"
                    )
                verified_packages_files.add(pf.name)
                pkg_map = parse_packages_sha256(pf)
                for bname, shas in pkg_map.items():
                    allowed_deb_sha256.setdefault(bname, set()).update(shas)

        if not verified_packages_files:
            raise ValueError("Offline patch bundle contains zero verified *_Packages indexes.")

        # Ensure NO unverified or orphan files exist in apt-lists/
        for lf in lists_dir.iterdir():
            if not lf.is_file():
                raise ValueError(f"Unexpected non-file entry in apt-lists/: {lf.name}")
            if lf.name.endswith("_InRelease"):
                if lf.name not in verified_inreleases:
                    raise ValueError(f"Unverified InRelease in apt-lists/: {lf.name}")
            elif lf.name.endswith("_Packages"):
                if lf.name not in verified_packages_files:
                    raise ValueError(f"Orphan Packages index not covered by any verified InRelease: {lf.name}")
            else:
                raise ValueError(f"Unexpected unverified file in apt-lists/: {lf.name}")

        verified_packages_count = len(verified_packages_files)

        # Verify 100% of .deb files in debs/ against GPG-verified Packages SHA-256 entries
        deb_files = sorted(debs_dir.iterdir())
        verified_debs = []
        for df in deb_files:
            if df.name == "partial" or df.name == "lock":
                continue
            if not df.is_file() or not df.name.endswith(".deb"):
                raise ValueError(f"Unexpected non-.deb entry in debs/: {df.name}")
            actual_sha = sha256_file(df)
            expected_set = allowed_deb_sha256.get(df.name)
            if not expected_set or actual_sha not in expected_set:
                raise ValueError(
                    f"Tampered or unverified .deb rejected ({df.name}): sha256={actual_sha} not present in GPG-verified Ubuntu/Docker Packages index!"
                )
            verified_debs.append({"file": df.name, "sha256": actual_sha, "size": df.stat().st_size})

        # Rewrite extracted apt-sources.list to reference our verified local keyrings (zero [trusted=yes])
        if extract_to:
            rewritten_sources = []
            target_arch = manifest.get("arch") or "amd64"
            for host, uri, suite, comps in sources_lines:
                kr_path = docker_keyrings[0] if host == "download.docker.com" and docker_keyrings else ubuntu_keyrings[0]
                rewritten_sources.append(f"deb [arch={target_arch} signed-by={kr_path}] {uri} {suite} {comps}")
            sources_path.write_text("\n".join(rewritten_sources) + "\n", encoding="utf-8")

        return {
            "verified": True,
            "codename": manifest.get("codename"),
            "arch": manifest.get("arch"),
            "builtAt": manifest.get("builtAt"),
            "verifiedInReleaseCount": len(verified_inreleases),
            "verifiedInReleases": verified_inreleases,
            "verifiedPackagesCount": verified_packages_count,
            "verifiedDebCount": len(verified_debs),
            "totalDebBytes": sum(d["size"] for d in verified_debs),
            "extractDir": str(work) if extract_to else None,
        }
    finally:
        if tmp_cleanup:
            shutil.rmtree(tmp_cleanup, ignore_errors=True)


def export_manifest(output_path: str) -> dict:
    osr = read_os_release()
    arch = subprocess.check_output(["dpkg", "--print-architecture"], text=True, timeout=5).strip()
    dpkg_path = pathlib.Path(os.environ.get("OSCAR_OS_PATCH_DPKG_STATUS", "/var/lib/dpkg/status"))
    if not dpkg_path.is_file():
        raise FileNotFoundError(f"dpkg status file not found: {dpkg_path}")

    # Strip descriptions/conffiles/local data -> keep ONLY package dependency metadata (zero secrets)
    sanitized_stanzas = []
    cur_lines = []
    skip_continuation = False
    pkg_count = 0
    with dpkg_path.open("r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            line = raw_line.rstrip("\r\n")
            if line == "":
                if cur_lines:
                    sanitized_stanzas.append("\n".join(cur_lines))
                    pkg_count += 1
                    cur_lines = []
                skip_continuation = False
                continue
            if line[0] in (" ", "\t"):
                if not skip_continuation:
                    cur_lines.append(line)
                continue
            if ":" in line:
                field = line.split(":", 1)[0].strip()
                if field in DPKG_KEEP_FIELDS:
                    cur_lines.append(line)
                    skip_continuation = False
                else:
                    skip_continuation = True
            else:
                skip_continuation = True
        if cur_lines:
            sanitized_stanzas.append("\n".join(cur_lines))
            pkg_count += 1

    docker_installed = get_installed_package_versions(DOCKER_PKGS)
    manifest_doc = {
        "schemaVersion": 1,
        "exportedAt": utc_now_iso(),
        "osId": osr.get("ID", "ubuntu"),
        "versionId": osr.get("VERSION_ID", ""),
        "codename": osr.get("VERSION_CODENAME", ""),
        "prettyName": osr.get("PRETTY_NAME", ""),
        "arch": arch,
        "kernel": platform.release(),
        "dockerInstalled": docker_installed,
        "dockerHeld": sorted(get_held_packages().intersection(DOCKER_PKGS)),
        "packageCount": pkg_count,
        "dpkgStatus": "\n\n".join(sanitized_stanzas) + "\n",
    }
    out = pathlib.Path(output_path)
    out.parent.mkdir(parents=True, exist_ok=True)
    raw_bytes = json.dumps(manifest_doc, separators=(",", ":")).encode("utf-8")
    if out.name.endswith(".gz"):
        with gzip.open(out, "wb", compresslevel=9) as gz:
            gz.write(raw_bytes)
    else:
        out.write_bytes(raw_bytes)
    os.chmod(out, 0o644)
    return {
        "outputPath": str(out),
        "bytes": out.stat().st_size,
        "sha256": sha256_file(out),
        "codename": manifest_doc["codename"],
        "arch": arch,
        "packageCount": pkg_count,
        "dockerInstalledCount": len(docker_installed),
    }


def list_prunable_kernels() -> dict:
    running = platform.release()
    installed = get_installed_package_versions()
    img_re = re.compile(r"^linux-image-(\d+\.\d+\.\d+-\d+-[a-z0-9-]+)$")
    kernels = []
    for pkg in installed:
        m = img_re.match(pkg)
        if m:
            kernels.append((m.group(1), pkg))
    # Sort descending using dpkg --compare-versions
    def sort_key(item):
        ver = item[0]
        parts = re.split(r"[.-]", ver)
        return tuple((0, int(p)) if p.isdigit() else (1, p) for p in parts)

    kernels.sort(key=sort_key, reverse=True)
    protected = set()
    # Always protect running kernel
    for kver, pkg in kernels:
        if kver == running:
            protected.add(kver)
    # Always protect newest installed kernel, and keep at least 2 total kernels if >= 2 installed
    for kver, pkg in kernels:
        if len(protected) < 2:
            protected.add(kver)
    prunable_vers = [kver for kver, _ in kernels if kver not in protected]
    prunable_pkgs = []
    for kver in prunable_vers:
        for prefix in (
            f"linux-image-{kver}",
            f"linux-modules-{kver}",
            f"linux-modules-extra-{kver}",
            f"linux-headers-{kver}",
        ):
            if prefix in installed:
                prunable_pkgs.append(prefix)
    return {
        "runningKernel": running,
        "installedKernels": [k for k, _ in kernels],
        "protectedKernels": sorted(protected),
        "prunableKernels": prunable_vers,
        "prunablePackages": prunable_pkgs,
    }


def cmd_status(state_file: str):
    osr = read_os_release()
    state_doc = read_state(state_file)
    boot_fs = get_fs_stats("/boot")
    root_fs = get_fs_stats("/")
    ups = check_ups_battery()
    tpm2 = detect_tpm2_luks()
    rr = get_reboot_required()
    held = get_held_packages()
    docker_inst = get_installed_package_versions(DOCKER_PKGS)
    docker_held = bool(docker_inst) and all(p in held for p in docker_inst)
    apt_cache_age = get_apt_cache_age_days()
    last_patched = get_last_patched_iso(state_doc)
    eol = compute_lts_eol(osr.get("VERSION_ID", ""))
    upgradable = inspect_upgradable_packages()

    out = {
        "schemaVersion": 1,
        "checkedAt": utc_now_iso(),
        "osPrettyName": osr.get("PRETTY_NAME", "Ubuntu Linux"),
        "versionId": osr.get("VERSION_ID", ""),
        "codename": osr.get("VERSION_CODENAME", ""),
        "kernelRunning": platform.release(),
        "boot": boot_fs,
        "root": root_fs,
        "ups": ups,
        "tpm2Luks": tpm2,
        "rebootRequired": rr["rebootRequired"],
        "rebootRequiredPackages": rr["rebootRequiredPackages"],
        "dockerInstalled": docker_inst,
        "dockerPackagesHeld": docker_held,
        "aptCacheAgeDays": apt_cache_age,
        "lastPatchedAt": last_patched,
        "lastPatchState": state_doc.get("state"),
        "lastPatchVerifiedAt": state_doc.get("verifiedAt"),
        "ltsEolDate": eol["ltsEolDate"],
        "ltsEolDaysRemaining": eol["ltsEolDaysRemaining"],
        "pendingSecurityCount": upgradable["pendingSecurityCount"],
        "pendingTotalCount": upgradable["pendingTotalCount"],
        "pendingDockerCount": upgradable["pendingDockerCount"],
        "dockerMajorBump": upgradable["dockerMajorBump"],
        "bootloaderPackages": upgradable["bootloaderPackages"],
        "kernelPackages": upgradable["kernelPackages"],
        "rebootLikely": upgradable["rebootLikely"] or rr["rebootRequired"],
        "tpm2BootloaderWarning": bool(tpm2["tpm2Active"] and upgradable["bootloaderPackages"]),
        "ubuntuSecurityPackages": upgradable["ubuntuSecurityPackages"],
        "ubuntuOtherPackages": upgradable["ubuntuOtherPackages"],
        "dockerUpdates": upgradable["dockerUpdates"],
    }
    print(json.dumps(out, indent=2))


def main():
    mode = sys.argv[1]
    if mode == "status":
        cmd_status(sys.argv[2])
    elif mode == "check-with-apt-opts":
        state_file = sys.argv[2]
        apt_opts = sys.argv[3:]
        osr = read_os_release()
        state_doc = read_state(state_file)
        boot_fs = get_fs_stats("/boot")
        root_fs = get_fs_stats("/")
        ups = check_ups_battery()
        tpm2 = detect_tpm2_luks()
        rr = get_reboot_required()
        held = get_held_packages()
        docker_inst = get_installed_package_versions(DOCKER_PKGS)
        docker_held = bool(docker_inst) and all(p in held for p in docker_inst)
        eol = compute_lts_eol(osr.get("VERSION_ID", ""))
        upgradable = inspect_upgradable_packages(apt_opts=apt_opts)
        out = {
            "schemaVersion": 1,
            "checkedAt": utc_now_iso(),
            "osPrettyName": osr.get("PRETTY_NAME", "Ubuntu Linux"),
            "versionId": osr.get("VERSION_ID", ""),
            "codename": osr.get("VERSION_CODENAME", ""),
            "kernelRunning": platform.release(),
            "boot": boot_fs,
            "root": root_fs,
            "ups": ups,
            "tpm2Luks": tpm2,
            "rebootRequired": rr["rebootRequired"],
            "rebootRequiredPackages": rr["rebootRequiredPackages"],
            "dockerInstalled": docker_inst,
            "dockerPackagesHeld": docker_held,
            "aptCacheAgeDays": get_apt_cache_age_days(),
            "lastPatchedAt": get_last_patched_iso(state_doc),
            "lastPatchState": state_doc.get("state"),
            "ltsEolDate": eol["ltsEolDate"],
            "ltsEolDaysRemaining": eol["ltsEolDaysRemaining"],
            "tpm2BootloaderWarning": bool(tpm2["tpm2Active"] and upgradable["bootloaderPackages"]),
            **upgradable,
        }
        print(json.dumps(out, indent=2))
    elif mode == "verify-bundle":
        zip_path = sys.argv[2]
        extract_to = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else None
        res = verify_offline_bundle(zip_path, extract_to=extract_to)
        print(json.dumps(res, indent=2))
    elif mode == "export-manifest":
        res = export_manifest(sys.argv[2])
        print(json.dumps(res, indent=2))
    elif mode == "prunable-kernels":
        print(json.dumps(list_prunable_kernels(), indent=2))
    elif mode == "write-state":
        state_file = sys.argv[2]
        payload = json.loads(sys.argv[3])
        write_state(state_file, payload)
    else:
        raise SystemExit(f"Unknown helper mode: {mode}")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        if os.environ.get("OSCAR_OS_PATCH_JSON_ERRORS") == "1":
            print(json.dumps({"error": str(exc)}), file=sys.stderr)
        else:
            msg = str(exc)
            print(f"ERROR: {msg}", file=sys.stderr)
            if "File is not a zip file" in msg:
                print(
                    "HINT: Pass a .zip offline OS patch bundle built by "
                    "'bash oscar.sh os-patch build-bundle --manifest <manifest.json.gz> --output <bundle.zip>'.",
                    file=sys.stderr,
                )
        sys.exit(1)
PY
}

# ---------------------------------------------------------------------------
# Subcommand: status / check
# ---------------------------------------------------------------------------
cmd_status() {
    local as_json=false
    while (($#)); do
        case "$1" in
            --json) as_json=true ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for status: $1" ;;
        esac
        shift
    done
    [[ $as_json == true ]] && export OSCAR_OS_PATCH_JSON_ERRORS=1
    local payload
    payload=$(run_patch_py status "$STATE_FILE")
    if [[ $as_json == true ]]; then
        printf '%s\n' "$payload"
        return 0
    fi
    python3 - "$payload" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
print(f"OS:                    {d['osPrettyName']} (kernel {d['kernelRunning']})")
print(f"Pending Updates:       {d['pendingSecurityCount']} security, {d['pendingDockerCount']} Docker, {d['pendingTotalCount']} total")
print(f"Reboot Required:       {'YES (' + ', '.join(d['rebootRequiredPackages']) + ')' if d['rebootRequired'] else 'no'}")
print(f"/boot Free Space:      {d['boot']['freeMiB']} MiB ({d['boot']['usedPct']}% used)")
print(f"/ Free Space:          {d['root']['freeMiB']} MiB ({d['root']['usedPct']}% used)")
print(f"Docker Hold Guard:     {'HELD' if d['dockerPackagesHeld'] else 'UNHELD'}")
print(f"UPS Power State:       {d['ups']['status']} (onBattery={d['ups']['onBattery']})")
print(f"LUKS2 + TPM2 Active:   {d['tpm2Luks']['tpm2Active']}")
print(f"Last Patched:          {d.get('lastPatchedAt') or 'unknown'} (state={d.get('lastPatchState') or 'none'})")
print(f"APT Cache Age:         {d.get('aptCacheAgeDays') if d.get('aptCacheAgeDays') is not None else 'unknown'} day(s)")
if d.get("ltsEolDate"):
    print(f"Ubuntu LTS Std EOL:    {d['ltsEolDate']} ({d['ltsEolDaysRemaining']} days remaining)")
if d.get("dockerMajorBump"):
    print("WARNING:               Docker CE major-version jump available (held by default; pass --include-docker-major to allow).")
if d.get("tpm2BootloaderWarning"):
    print(f"WARNING:               TPM2 + LUKS2 active with bootloader updates ({', '.join(d['bootloaderPackages'])}). Have recovery key ready before reboot!")
PY
}

cmd_check() {
    local as_json=false
    local refresh_apt=false
    local bundle_path=''
    while (($#)); do
        case "$1" in
            --json) as_json=true ;;
            --refresh-apt) refresh_apt=true ;;
            --bundle) shift; bundle_path=${1:-}; [[ -n $bundle_path ]] || die "--bundle requires a path" ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for check: $1" ;;
        esac
        shift
    done
    [[ $as_json == true ]] && export OSCAR_OS_PATCH_JSON_ERRORS=1

    _OS_PATCH_CHECK_TMP_DIR=''
    cleanup_check() {
        [[ -n ${_OS_PATCH_CHECK_TMP_DIR:-} && -d ${_OS_PATCH_CHECK_TMP_DIR} ]] && rm -rf "${_OS_PATCH_CHECK_TMP_DIR}" || true
    }
    trap cleanup_check EXIT

    local payload
    if [[ -n $bundle_path ]]; then
        _OS_PATCH_CHECK_TMP_DIR=$(mktemp -d /tmp/oscar-ospatch-check.XXXXXX)
        chmod 0755 "$_OS_PATCH_CHECK_TMP_DIR"
        local vjson
        vjson=$(run_patch_py verify-bundle "$bundle_path" "$_OS_PATCH_CHECK_TMP_DIR")
        mkdir -p "$_OS_PATCH_CHECK_TMP_DIR/debs/partial" "$_OS_PATCH_CHECK_TMP_DIR/apt-lists/partial"
        payload=$(run_patch_py check-with-apt-opts "$STATE_FILE" \
            -o "Dir::Etc::sourcelist=$_OS_PATCH_CHECK_TMP_DIR/meta/apt-sources.list" \
            -o "Dir::Etc::sourceparts=-" \
            -o "Dir::State::lists=$_OS_PATCH_CHECK_TMP_DIR/apt-lists" \
            -o "Dir::Cache::archives=$_OS_PATCH_CHECK_TMP_DIR/debs" \
            -o "APT::Get::List-Cleanup=0")
        payload=$(python3 - "$payload" "$vjson" <<'PY'
import json, sys
p = json.loads(sys.argv[1])
v = json.loads(sys.argv[2])
p["offlineBundle"] = v
print(json.dumps(p, indent=2))
PY
)
    else
        if [[ $refresh_apt == true ]]; then
            require_root
            log_msg "Refreshing local APT package indexes (apt-get update)..."
            DEBIAN_FRONTEND=noninteractive apt-get update -qq </dev/null || die "apt-get update failed (is this host connected to Ubuntu/Docker repositories? For air-gapped sites, use --bundle ZIP)."
        fi
        payload=$(run_patch_py status "$STATE_FILE")
    fi

    if [[ $as_json == true ]]; then
        printf '%s\n' "$payload"
        return 0
    fi
    python3 - "$payload" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
print(f"OSCAR Host OS Patch Check ({d['osPrettyName']}, kernel {d['kernelRunning']})")
if d.get("offlineBundle"):
    b = d["offlineBundle"]
    print(f"Offline Bundle:        VERIFIED ({b['verifiedInReleaseCount']} GPG InRelease, {b['verifiedDebCount']} verified .deb files)")
print(f"Ubuntu Security:       {d['pendingSecurityCount']} package(s)")
print(f"Ubuntu Other:          {len(d.get('ubuntuOtherPackages', []))} package(s)")
print(f"Docker CE Runtime:     {d['pendingDockerCount']} package(s){' [MAJOR VERSION JUMP DETECTED]' if d.get('dockerMajorBump') else ''}")
print(f"Reboot Required/Likely:{' YES' if (d.get('rebootRequired') or d.get('rebootLikely')) else ' no'}")
print(f"/boot Free Space:      {d['boot']['freeMiB']} MiB ({d['boot']['usedPct']}% used)")
if d.get("tpm2BootloaderWarning"):
    print(f"TPM2+LUKS2 WARNING:    Bootloader/Secure Boot updates queued ({', '.join(d['bootloaderPackages'])}). Physical recovery passphrase required before reboot!")
for label, key in [("Security Updates", "ubuntuSecurityPackages"), ("Docker Updates", "dockerUpdates")]:
    items = d.get(key) or []
    if items:
        print(f"\n{label}:")
        for it in items[:25]:
            maj = " [MAJOR JUMP - HELD]" if it.get("majorBump") else ""
            print(f"  - {it['package']}: {it.get('installed') or '?'} -> {it.get('candidate') or '?'}{maj}")
        if len(items) > 25:
            print(f"  ... and {len(items) - 25} more")
PY
}

# ---------------------------------------------------------------------------
# Subcommand: export-manifest / verify-bundle / build-bundle
# ---------------------------------------------------------------------------
cmd_export_manifest() {
    local out_path=''
    local as_json=false
    while (($#)); do
        case "$1" in
            --output) shift; out_path=${1:-}; [[ -n $out_path ]] || die "--output requires a path" ;;
            --json) as_json=true ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for export-manifest: $1" ;;
        esac
        shift
    done
    [[ $as_json == true ]] && export OSCAR_OS_PATCH_JSON_ERRORS=1
    if [[ -z $out_path ]]; then
        local host_slug date_slug
        host_slug=$(hostname -s 2>/dev/null | tr -cd 'A-Za-z0-9._-' || printf 'oscar-host')
        date_slug=$(date -u +%Y%m%dT%H%M%SZ)
        mkdir -p "$STATE_DIR/manifests" 2>/dev/null || true
        if [[ -w "$STATE_DIR/manifests" ]]; then
            out_path="$STATE_DIR/manifests/oscar-os-manifest-${host_slug}-${date_slug}.json.gz"
        else
            out_path="/tmp/oscar-os-manifest-${host_slug}-${date_slug}.json.gz"
        fi
    fi
    local res
    res=$(run_patch_py export-manifest "$out_path")
    if [[ $as_json == true ]]; then
        printf '%s\n' "$res"
    else
        python3 - "$res" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
print(f"Exported zero-secret OS patch manifest: {d['outputPath']}")
print(f"  OS:       Ubuntu {d['codename']} ({d['arch']})")
print(f"  Packages: {d['packageCount']} installed ({d['dockerInstalledCount']} Docker runtime)")
print(f"  Size:     {d['bytes']} bytes (SHA-256: {d['sha256']})")
print("Copy this file to an internet-connected Ubuntu or Docker host and run:")
print(f"  bash oscar.sh os-patch build-bundle --manifest {d['outputPath']} --output oscar-ubuntu-patch-bundle.zip")
PY
    fi
}

cmd_verify_bundle() {
    local bundle_path=''
    local as_json=false
    while (($#)); do
        case "$1" in
            --bundle) shift; bundle_path=${1:-} ;;
            --json) as_json=true ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for verify-bundle: $1" ;;
        esac
        shift
    done
    [[ $as_json == true ]] && export OSCAR_OS_PATCH_JSON_ERRORS=1
    [[ -n $bundle_path ]] || die "verify-bundle requires --bundle ZIP"
    local res
    res=$(run_patch_py verify-bundle "$bundle_path")
    if [[ $as_json == true ]]; then
        printf '%s\n' "$res"
    else
        python3 - "$res" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
print("OFFLINE PATCH BUNDLE VERIFIED (GPG InRelease -> Packages -> .deb SHA-256)")
print(f"  Target:      Ubuntu {d['codename']} ({d['arch']})")
print(f"  Built:       {d['builtAt']}")
print(f"  InRelease:   {d['verifiedInReleaseCount']} GPG-verified")
print(f"  Packages:    {d['verifiedPackagesCount']} SHA-256-verified")
print(f"  .deb files:  {d['verifiedDebCount']} verified ({d['totalDebBytes'] / (1024*1024):.1f} MiB)")
PY
    fi
}

cmd_build_bundle() {
    local manifest_path=''
    local output_zip=''
    local include_docker=true
    local include_docker_major=false
    local use_docker=false
    while (($#)); do
        case "$1" in
            --manifest) shift; manifest_path=${1:-} ;;
            --output) shift; output_zip=${1:-} ;;
            --include-docker) include_docker=true ;;
            --no-docker) include_docker=false ;;
            --include-docker-major) include_docker=true; include_docker_major=true ;;
            --use-docker) use_docker=true ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for build-bundle: $1" ;;
        esac
        shift
    done
    [[ -n $manifest_path && -f $manifest_path ]] || die "build-bundle requires an existing --manifest FILE"
    [[ -n $output_zip ]] || die "build-bundle requires --output ZIP"

    local work_dir
    work_dir=$(mktemp -d /tmp/oscar-ospatch-build.XXXXXX)
    chmod 0755 "$work_dir"
    _OS_PATCH_BUILD_DIR="$work_dir"
    cleanup_build() {
        [[ -n ${_OS_PATCH_BUILD_DIR:-} && -d ${_OS_PATCH_BUILD_DIR} ]] && rm -rf "${_OS_PATCH_BUILD_DIR}" || true
    }
    trap cleanup_build EXIT

    # Unpack manifest metadata and dpkg status (temporarily unholding Docker in the build copy if --include-docker)
    local meta_json
    meta_json=$(python3 - "$manifest_path" "$work_dir" "$([[ $include_docker == true ]] && echo 1 || echo 0)" <<'PY'
import gzip, json, pathlib, sys
src = pathlib.Path(sys.argv[1])
work = pathlib.Path(sys.argv[2])
unhold_docker = sys.argv[3] == "1"
DOCKER_PKGS = {"docker-ce", "docker-ce-cli", "containerd.io", "docker-buildx-plugin", "docker-compose-plugin"}
raw = gzip.open(src, "rb").read() if src.name.endswith(".gz") else src.read_bytes()
doc = json.loads(raw.decode("utf-8"))
codename = doc.get("codename", "").strip()
arch = doc.get("arch", "amd64").strip()
if not codename or not arch:
    raise SystemExit("Manifest missing codename or arch")
dpkg_status = doc["dpkgStatus"]
if unhold_docker:
    stanzas = dpkg_status.split("\n\n")
    rewritten = []
    for st in stanzas:
        lines = st.splitlines()
        pkg_name = ""
        for ln in lines:
            if ln.startswith("Package:"):
                pkg_name = ln.split(":", 1)[1].strip()
                break
        if pkg_name in DOCKER_PKGS:
            lines = [
                ("Status: install ok installed" if ln.startswith("Status: hold ") else ln)
                for ln in lines
            ]
        rewritten.append("\n".join(lines))
    dpkg_status = "\n\n".join(rewritten)
(work / "dpkg-status").write_text(dpkg_status, encoding="utf-8")
meta = {
    "codename": codename,
    "versionId": doc.get("versionId", ""),
    "arch": arch,
    "dockerInstalled": doc.get("dockerInstalled") or {},
    "exportedAt": doc.get("exportedAt", ""),
}
(work / "manifest-in.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")
print(json.dumps(meta))
PY
)
    local codename arch has_docker
    codename=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["codename"])' "$meta_json")
    arch=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["arch"])' "$meta_json")
    has_docker=$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1])["dockerInstalled"] else "0")' "$meta_json")

    local host_codename=''
    if [[ -f /etc/os-release ]]; then
        host_codename=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")
    fi

    # Prefer isolated official Ubuntu container when Docker is available and either --use-docker or codename differs
    if [[ $use_docker == true || $host_codename != "$codename" || ! -x /usr/bin/apt-get ]]; then
        command -v docker >/dev/null 2>&1 || die "Building a bundle for Ubuntu '$codename' on this host ('$host_codename') requires Docker."
        log_msg "Building verified offline patch bundle for Ubuntu $codename ($arch) inside ephemeral official ubuntu:$codename container..."
        cat > "$work_dir/build-inside.sh" <<'INNER'
#!/usr/bin/env bash
set -Eeuo pipefail
CODENAME="$1"
ARCH="$2"
HAS_DOCKER="$3"
INCLUDE_DOCKER="$4"
INCLUDE_DOCKER_MAJOR="$5"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends ca-certificates curl gnupg python3 >/dev/null

mkdir -p /work/stage/apt-lists/partial /work/stage/debs/partial /work/stage/meta /work/etc/apt/keyrings /work/etc/apt/preferences.d

# Build canonical official APT sources (uncompressed Packages so InRelease SHA256 matches directly)
if [ "$ARCH" = "amd64" ] || [ "$ARCH" = "i386" ]; then
    UBU_URI="http://archive.ubuntu.com/ubuntu"
    SEC_URI="http://security.ubuntu.com/ubuntu"
else
    UBU_URI="http://ports.ubuntu.com/ubuntu-ports"
    SEC_URI="http://ports.ubuntu.com/ubuntu-ports"
fi

cat > /work/stage/meta/apt-sources.list <<EOF
deb [arch=${ARCH} signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] ${UBU_URI} ${CODENAME} main restricted universe multiverse
deb [arch=${ARCH} signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] ${UBU_URI} ${CODENAME}-updates main restricted universe multiverse
deb [arch=${ARCH} signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] ${SEC_URI} ${CODENAME}-security main restricted universe multiverse
EOF

if [ "$HAS_DOCKER" = "1" ] && [ "$INCLUDE_DOCKER" = "1" ]; then
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod 0644 /etc/apt/keyrings/docker.asc
    echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${CODENAME} stable" >> /work/stage/meta/apt-sources.list
fi

touch /work/extended_states
APT_OPTS=(
    -o "APT::Architecture=${ARCH}"
    -o "Dir::Etc::sourcelist=/work/stage/meta/apt-sources.list"
    -o "Dir::Etc::sourceparts=-"
    -o "Dir::State::status=/work/dpkg-status"
    -o "Dir::State::extended_states=/work/extended_states"
    -o "Dir::State::lists=/work/stage/apt-lists"
    -o "Dir::Cache=/work/cache"
    -o "Dir::Cache::archives=/work/stage/debs"
    -o "Dir::Cache::pkgcache="
    -o "Dir::Cache::srcpkgcache="
    -o "Acquire::GzipIndexes=false"
    -o "Acquire::Languages=none"
    -o "Acquire::By-Hash=no"
    -o "APT::Get::List-Cleanup=1"
)
mkdir -p /work/cache

apt-get "${APT_OPTS[@]}" update -qq

# If Docker major-version upgrades are NOT authorized, pin Docker packages strictly to their installed major version
if [ "$HAS_DOCKER" = "1" ] && [ "$INCLUDE_DOCKER" = "1" ] && [ "$INCLUDE_DOCKER_MAJOR" != "1" ]; then
    python3 - <<'PY'
import json, pathlib, re
meta = json.loads(pathlib.Path("/work/manifest-in.json").read_text())
lines = []
for pkg, ver in (meta.get("dockerInstalled") or {}).items():
    s = ver.split(":", 1)[1] if ":" in ver else ver
    m = re.match(r"^(\d+)", s)
    if m:
        maj = m.group(1)
        epoch = ver.split(":", 1)[0] + ":" if ":" in ver else ""
        lines.append(f"Package: {pkg}\nPin: version {epoch}{maj}.*\nPin-Priority: 1001\n")
if lines:
    pathlib.Path("/work/etc/apt/preferences.d/99-oscar-docker-major").write_text("\n".join(lines))
PY
    APT_OPTS+=(-o "Dir::Etc::preferencesparts=/work/etc/apt/preferences.d")
fi

# Download ONLY exact required upgrade .debs against the air-gapped portal's dpkg/status!
# (--with-new-pkgs includes Ubuntu kernel security updates without removing any existing package)
apt-get "${APT_OPTS[@]}" upgrade --with-new-pkgs --download-only -y

# Remove auxiliary apt files so only verified *_InRelease, *_Packages, and *.deb remain
find /work/stage/apt-lists -maxdepth 1 -type f ! -name '*_InRelease' ! -name '*_Packages' -delete
rm -rf /work/stage/apt-lists/partial /work/stage/apt-lists/lock /work/stage/apt-lists/auxfiles
rm -rf /work/stage/debs/partial /work/stage/debs/lock

python3 - "$CODENAME" "$ARCH" <<'PY'
import datetime, hashlib, json, pathlib, sys
codename, arch = sys.argv[1], sys.argv[2]
debs = sorted(p.name for p in pathlib.Path("/work/stage/debs").glob("*.deb"))
manifest = {
    "schemaVersion": 1,
    "codename": codename,
    "arch": arch,
    "builtAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "debCount": len(debs),
    "debs": debs,
}
pathlib.Path("/work/stage/meta/manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
PY
INNER
        chmod 0755 "$work_dir/build-inside.sh"
        docker run --rm --platform "linux/${arch}" \
            -v "$work_dir:/work" \
            "ubuntu:${codename}" \
            /bin/bash /work/build-inside.sh \
            "$codename" "$arch" "$has_docker" \
            "$([[ $include_docker == true ]] && echo 1 || echo 0)" \
            "$([[ $include_docker_major == true ]] && echo 1 || echo 0)"
    else
        # Native Ubuntu matching codename path (fast, zero Docker pull needed)
        log_msg "Building verified offline patch bundle natively on matching Ubuntu $codename ($arch)..."
        mkdir -p "$work_dir/stage/apt-lists/partial" "$work_dir/stage/debs/partial" "$work_dir/stage/meta" "$work_dir/etc/apt/preferences.d"
        if [[ $(id -u) -eq 0 ]] && id -u _apt >/dev/null 2>&1; then
            chown _apt:root "$work_dir/stage/apt-lists" "$work_dir/stage/apt-lists/partial" "$work_dir/stage/debs" "$work_dir/stage/debs/partial" || true
        fi
        local ubu_uri="http://archive.ubuntu.com/ubuntu"
        local sec_uri="http://security.ubuntu.com/ubuntu"
        if [[ $arch != amd64 && $arch != i386 ]]; then
            ubu_uri="http://ports.ubuntu.com/ubuntu-ports"
            sec_uri="http://ports.ubuntu.com/ubuntu-ports"
        fi
        cat > "$work_dir/stage/meta/apt-sources.list" <<EOF
deb [arch=${arch} signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] ${ubu_uri} ${codename} main restricted universe multiverse
deb [arch=${arch} signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] ${ubu_uri} ${codename}-updates main restricted universe multiverse
deb [arch=${arch} signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] ${sec_uri} ${codename}-security main restricted universe multiverse
EOF
        if [[ $has_docker == 1 && $include_docker == true ]]; then
            local docker_kr=''
            for cand in /etc/apt/keyrings/docker.asc /etc/apt/keyrings/docker.gpg "$script_dir/docker-archive-keyring.asc"; do
                [[ -f $cand ]] && { docker_kr=$cand; break; }
            done
            if [[ -n $docker_kr ]]; then
                echo "deb [arch=${arch} signed-by=${docker_kr}] https://download.docker.com/linux/ubuntu ${codename} stable" >> "$work_dir/stage/meta/apt-sources.list"
            fi
        fi
        mkdir -p "$work_dir/cache"
        touch "$work_dir/extended_states"
        local apt_opts=(
            -o "APT::Architecture=${arch}"
            -o "Dir::Etc::sourcelist=${work_dir}/stage/meta/apt-sources.list"
            -o "Dir::Etc::sourceparts=-"
            -o "Dir::State::status=${work_dir}/dpkg-status"
            -o "Dir::State::extended_states=${work_dir}/extended_states"
            -o "Dir::State::lists=${work_dir}/stage/apt-lists"
            -o "Dir::Cache=${work_dir}/cache"
            -o "Dir::Cache::archives=${work_dir}/stage/debs"
            -o "Dir::Cache::pkgcache="
            -o "Dir::Cache::srcpkgcache="
            -o "Acquire::GzipIndexes=false"
            -o "Acquire::Languages=none"
            -o "Acquire::By-Hash=no"
            -o "Debug::NoLocking=true"
        )
        if [[ $has_docker == 1 && $include_docker == true && $include_docker_major == false ]]; then
            python3 - "$work_dir" <<'PY'
import json, pathlib, re, sys
work = pathlib.Path(sys.argv[1])
meta = json.loads((work / "manifest-in.json").read_text())
lines = []
for pkg, ver in (meta.get("dockerInstalled") or {}).items():
    s = ver.split(":", 1)[1] if ":" in ver else ver
    m = re.match(r"^(\d+)", s)
    if m:
        maj = m.group(1)
        epoch = ver.split(":", 1)[0] + ":" if ":" in ver else ""
        lines.append(f"Package: {pkg}\nPin: version {epoch}{maj}.*\nPin-Priority: 1001\n")
if lines:
    (work / "etc" / "apt" / "preferences.d" / "99-oscar-docker-major").write_text("\n".join(lines))
PY
            apt_opts+=(-o "Dir::Etc::preferencesparts=${work_dir}/etc/apt/preferences.d")
        fi
        DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" update -qq </dev/null
        DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" upgrade --with-new-pkgs --download-only -y </dev/null
        find "$work_dir/stage/apt-lists" -maxdepth 1 -type f ! -name '*_InRelease' ! -name '*_Packages' -delete
        rm -rf "$work_dir/stage/apt-lists/partial" "$work_dir/stage/apt-lists/lock" "$work_dir/stage/apt-lists/auxfiles"
        rm -rf "$work_dir/stage/debs/partial" "$work_dir/stage/debs/lock"
        python3 - "$work_dir" "$codename" "$arch" <<'PY'
import datetime, json, pathlib, sys
work, codename, arch = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
debs = sorted(p.name for p in (work / "stage" / "debs").glob("*.deb"))
manifest = {
    "schemaVersion": 1,
    "codename": codename,
    "arch": arch,
    "builtAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "debCount": len(debs),
    "debs": debs,
}
(work / "stage" / "meta" / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
PY
    fi

    # Package cleanly into output ZIP + .sha256
    local out_abs
    out_abs=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).resolve())' "$output_zip")
    mkdir -p "$(dirname "$out_abs")"
    python3 - "$work_dir/stage" "$out_abs" <<'PY'
import pathlib, sys, zipfile
src = pathlib.Path(sys.argv[1])
out_zip = pathlib.Path(sys.argv[2])
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for p in sorted(src.rglob("*")):
        if p.is_file():
            zf.write(p, p.relative_to(src).as_posix())
PY
    sha256sum "$out_abs" | awk -v fn="$(basename "$out_abs")" '{print $1 "  " fn}' > "${out_abs}.sha256"
    # Self-verify bundle right after build if Ubuntu archive keyring is present on build host
    if [[ -f /usr/share/keyrings/ubuntu-archive-keyring.gpg ]] && command -v gpgv >/dev/null 2>&1; then
        run_patch_py verify-bundle "$out_abs" >/dev/null
        log_msg "Self-verified built offline patch bundle via GPG InRelease -> Packages -> .deb SHA-256."
    fi
    printf 'Built offline Ubuntu OS patch bundle: %s\n' "$out_abs"
    cat "${out_abs}.sha256"
}

# ---------------------------------------------------------------------------
# Subcommand: apply (Full SCADA maintenance sequence)
# ---------------------------------------------------------------------------
rehold_docker_packages() {
    local installed=()
    local pkg
    for pkg in "${DOCKER_PACKAGES[@]}"; do
        if dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -qE "(install|hold) ok installed"; then
            installed+=("$pkg")
        fi
    done
    if ((${#installed[@]} > 0)); then
        apt-mark hold "${installed[@]}" >/dev/null 2>&1 || true
    fi
}

wait_for_idle_locks() {
    local wait_secs="$1"
    local cancel_file="$2"
    local deadline=$(($(date +%s) + wait_secs))
    while true; do
        if [[ -n $cancel_file && -f $cancel_file ]]; then
            log_msg "Cancel requested via $cancel_file while waiting for idle maintenance window."
            return 130
        fi
        local busy_reason=''
        if command -v systemctl >/dev/null 2>&1; then
            if systemctl is-active --quiet oscar-continual-backup.service 2>/dev/null; then
                busy_reason="oscar-continual-backup.service is active"
            elif systemctl is-active --quiet oscar-update-agent.service 2>/dev/null; then
                busy_reason="oscar-update-agent.service is active"
            fi
        fi
        if [[ -z $busy_reason && -e $STORAGE_LOCK_FILE ]] && command -v flock >/dev/null 2>&1; then
            if ! flock -n "$STORAGE_LOCK_FILE" true 2>/dev/null; then
                busy_reason="OSCAR storage lock ($STORAGE_LOCK_FILE) is held"
            fi
        fi
        if [[ -z $busy_reason && -e /var/lib/dpkg/lock-frontend ]] && command -v fuser >/dev/null 2>&1; then
            if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then
                busy_reason="APT/dpkg frontend lock is held (e.g. unattended-upgrades)"
            fi
        fi
        if [[ -z $busy_reason ]]; then
            return 0
        fi
        local now
        now=$(date +%s)
        if ((now >= deadline)); then
            die "Timed out waiting for maintenance window to become idle ($busy_reason)."
        fi
        log_msg "Waiting for maintenance window ($busy_reason; $((deadline - now))s remaining)..."
        sleep 5
    done
}

install_post_reboot_verifier() {
    local unit_path="/etc/systemd/system/oscar-post-patch-verify.service"
    cat > "$unit_path" <<EOF
[Unit]
Description=OSCAR Post-OS-Patch Boot Health Verifier
After=docker.service network-online.target
Wants=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash ${script_dir}/oscar-os-patch.sh verify-after-reboot
TimeoutStartSec=780

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$unit_path"
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable oscar-post-patch-verify.service >/dev/null 2>&1 || true
}

cmd_verify_after_reboot() {
    while (($#)); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for verify-after-reboot: $1" ;;
        esac
        shift
    done
    require_root
    log_msg "Running post-reboot OSCAR health verification..."
    rehold_docker_packages

    # Because pre-patch maintenance ran `oscar-setup.sh stop` (explicit stop clears
    # Docker `unless-stopped` auto-restart), explicitly start OSCAR on the new kernel.
    if [[ -f "$script_dir/oscar-setup.sh" && -f "$script_dir/.env" ]]; then
        log_msg "Starting OSCAR containers after controlled OS maintenance reboot..."
        bash "$script_dir/oscar-setup.sh" start </dev/null || log_msg "WARNING: oscar-setup.sh start returned non-zero; continuing health wait..."
    fi

    local deadline=$(($(date +%s) + 300))
    local healthy_ok=false
    while (($(date +%s) < deadline)); do
        local pg_h osc_h gw_h http_code
        pg_h=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' oscar-postgres-1 2>/dev/null || echo missing)
        osc_h=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' oscar-oscar-1 2>/dev/null || echo missing)
        gw_h=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' oscar-gateway-1 2>/dev/null || echo missing)
        http_code=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' https://127.0.0.1/login 2>/dev/null || echo 000)
        if [[ $pg_h == healthy && $osc_h == healthy && $gw_h == healthy && $http_code == 200 ]]; then
            healthy_ok=true
            break
        fi
        sleep 5
    done

    local kver now_iso
    kver=$(uname -r)
    now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [[ $healthy_ok == true ]]; then
        run_patch_py write-state "$STATE_FILE" "$(python3 - "$kver" "$now_iso" <<'PY'
import json, sys
print(json.dumps({
    "state": "VERIFIED_AFTER_REBOOT",
    "verifiedAt": sys.argv[2],
    "verifiedKernel": sys.argv[1],
    "error": None,
}))
PY
)"
        log_msg "Post-reboot OSCAR verification PASSED (kernel=$kver, 3/3 containers healthy, /login HTTP 200)."
    else
        run_patch_py write-state "$STATE_FILE" "$(python3 - "$kver" "$now_iso" <<'PY'
import json, sys
print(json.dumps({
    "state": "POST_REBOOT_VERIFY_FAILED",
    "verifiedAt": sys.argv[2],
    "verifiedKernel": sys.argv[1],
    "error": "OSCAR containers did not report healthy + HTTP 200 within 300s after reboot",
}))
PY
)"
        log_msg "WARNING: Post-reboot OSCAR verification FAILED after 300s."
    fi

    if [[ -f "$script_dir/oscar-host-health.sh" ]]; then
        bash "$script_dir/oscar-host-health.sh" snapshot --quiet >/dev/null 2>&1 || true
    fi
    systemctl disable oscar-post-patch-verify.service >/dev/null 2>&1 || true
    [[ $healthy_ok == true ]]
}

cmd_apply() {
    local bundle_path=''
    local include_docker=true
    local include_docker_major=false
    local do_reboot=false
    local force_reboot=false
    local ack_tpm2=false
    local wait_secs=600
    local cancel_file=''
    local skip_backup_sync=false
    local skip_host_check=false
    local non_interactive=false
    local as_json=false

    while (($#)); do
        case "$1" in
            --bundle) shift; bundle_path=${1:-}; [[ -n $bundle_path ]] || die "--bundle requires a path" ;;
            --include-docker) include_docker=true ;;
            --no-docker) include_docker=false ;;
            --include-docker-major) include_docker=true; include_docker_major=true ;;
            --reboot) do_reboot=true ;;
            --force-reboot) do_reboot=true; force_reboot=true ;;
            --ack-tpm2-recovery-key) ack_tpm2=true ;;
            --wait-for-idle-seconds)
                shift
                wait_secs=${1:-}
                [[ $wait_secs =~ ^[0-9]+$ ]] && ((wait_secs >= 0 && wait_secs <= 3600)) || die "--wait-for-idle-seconds must be 0..3600"
                ;;
            --cancel-file) shift; cancel_file=${1:-} ;;
            --skip-backup-sync) skip_backup_sync=true ;;
            --skip-host-check) skip_host_check=true ;;
            --yes|-y) non_interactive=true ;;
            --json) as_json=true ;;
            -h|--help) usage; exit 0 ;;
            *) die "Unknown option for apply: $1" ;;
        esac
        shift
    done
    [[ $as_json == true ]] && export OSCAR_OS_PATCH_JSON_ERRORS=1
    require_root

    mkdir -p "$LOCK_DIR" "$STATE_DIR"
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    chmod 0700 "$LOCK_DIR" 2>/dev/null || true

    # 1. Wait for active backups / OSCAR updates / unattended-upgrades (cancelable)
    wait_for_idle_locks "$wait_secs" "$cancel_file"

    # Acquire exclusive OS patch lock
    exec 9>"$PATCH_LOCK_FILE"
    flock -n 9 || die "Another oscar.sh os-patch operation is already running."

    # Script-global state read by EXIT trap (must NOT be function-local under set -u)
    _OS_PATCH_BUNDLE_DIR=''
    _OS_PATCH_OSCAR_STOPPED=false
    _OS_PATCH_REBOOT_SCHEDULED=false
    _OS_PATCH_BACKUP_TIMER_ACTIVE=0
    _OS_PATCH_UPDATE_TIMER_ACTIVE=0

    cleanup_apply() {
        local rc=$?
        set +e
        trap '' HUP INT TERM
        # ALWAYS restore Docker holds even on failure or interruption!
        rehold_docker_packages
        if [[ ${_OS_PATCH_OSCAR_STOPPED:-false} == true && ${_OS_PATCH_REBOOT_SCHEDULED:-false} == false ]]; then
            log_msg "Ensuring OSCAR containers are restarted after maintenance..."
            if [[ -f "$script_dir/oscar-setup.sh" ]]; then
                bash "$script_dir/oscar-setup.sh" start >/dev/null 2>&1 </dev/null || true
            fi
        fi
        if declare -F oscar_maintenance_resume_backup_timer >/dev/null 2>&1; then
            oscar_maintenance_resume_backup_timer "$$" "${_OS_PATCH_REBOOT_SCHEDULED:-false}" || true
        elif [[ ${_OS_PATCH_BACKUP_TIMER_ACTIVE:-0} -eq 1 && ${_OS_PATCH_REBOOT_SCHEDULED:-false} == false ]]; then
            systemctl start oscar-continual-backup.timer >/dev/null 2>&1 </dev/null || true
        fi
        if [[ ${_OS_PATCH_UPDATE_TIMER_ACTIVE:-0} -eq 1 && ${_OS_PATCH_REBOOT_SCHEDULED:-false} == false ]]; then
            systemctl start oscar-update-agent.timer >/dev/null 2>&1 </dev/null || true
        fi
        [[ -n ${_OS_PATCH_BUNDLE_DIR:-} && -d ${_OS_PATCH_BUNDLE_DIR} ]] && rm -rf "${_OS_PATCH_BUNDLE_DIR}" || true
        if [[ $rc -ne 0 && ${_OS_PATCH_REBOOT_SCHEDULED:-false} == false ]]; then
            run_patch_py write-state "$STATE_FILE" '{"state":"FAILED"}' >/dev/null 2>&1 || true
        fi
        return "$rc"
    }
    trap cleanup_apply EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # 2. Hard UPS on-battery refusal gate
    local pre_status
    pre_status=$(run_patch_py status "$STATE_FILE")
    local on_batt ups_status_str
    on_batt=$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1])["ups"]["onBattery"] else "0")' "$pre_status")
    ups_status_str=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["ups"]["status"])' "$pre_status")
    if [[ $on_batt == 1 ]]; then
        die "Refused OS patch while host is running on UPS battery power (UPS status: $ups_status_str). Restore AC mains power before patching."
    fi

    # 3. Root & /boot free space gates (+ safe obsolete-kernel pruning beyond running + fallback)
    local root_free_mib boot_free_mib
    root_free_mib=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["root"]["freeMiB"])' "$pre_status")
    boot_free_mib=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["boot"]["freeMiB"])' "$pre_status")
    if ((root_free_mib < ROOT_MIN_MIB)); then
        die "Insufficient free space on / (${root_free_mib} MiB free; minimum ${ROOT_MIN_MIB} MiB required before OS patching)."
    fi
    if ((boot_free_mib < BOOT_MIN_MIB)); then
        log_msg "/boot free space is low (${boot_free_mib} MiB < ${BOOT_MIN_MIB} MiB); checking for obsolete kernels beyond running + fallback..."
        if [[ -z ${OSCAR_OS_PATCH_SIMULATE_BOOT_FREE_MIB:-} ]]; then
            local prunable_json prunable_pkgs
            prunable_json=$(run_patch_py prunable-kernels)
            mapfile -t prunable_pkgs < <(python3 -c 'import json,sys; [print(p) for p in json.loads(sys.argv[1])["prunablePackages"]]' "$prunable_json")
            if ((${#prunable_pkgs[@]} > 0)); then
                log_msg "Pruning obsolete kernel packages while preserving running + fallback kernels: ${prunable_pkgs[*]}"
                NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get purge -y "${prunable_pkgs[@]}" </dev/null || true
                pre_status=$(run_patch_py status "$STATE_FILE")
                boot_free_mib=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["boot"]["freeMiB"])' "$pre_status")
            fi
        fi
        if ((boot_free_mib < BOOT_MIN_MIB)); then
            die "Insufficient free space on /boot (${boot_free_mib} MiB free; minimum ${BOOT_MIN_MIB} MiB required) even after checking obsolete kernels. Free space in /boot before patching."
        fi
    fi

    # 4. Verify dpkg health before mutating
    if [[ -n $(dpkg --audit 2>/dev/null || true) ]]; then
        die "dpkg reports unfinished/broken package state (dpkg --audit non-empty). Resolve via 'sudo dpkg --configure -a' before running oscar.sh os-patch."
    fi

    # 5. Prepare APT source options (offline GPG-verified bundle OR connected host)
    local apt_opts=()
    local check_json
    if [[ -n $bundle_path ]]; then
        log_msg "Cryptographically verifying offline OS patch bundle: $bundle_path"
        _OS_PATCH_BUNDLE_DIR=$(mktemp -d /tmp/oscar-ospatch-apply.XXXXXX)
        chmod 0755 "$_OS_PATCH_BUNDLE_DIR"
        local bundle_vjson
        bundle_vjson=$(run_patch_py verify-bundle "$bundle_path" "$_OS_PATCH_BUNDLE_DIR")
        # Enforce strict target OS codename & architecture match before touching dpkg
        python3 - "$bundle_vjson" "$pre_status" <<'PY'
import json, subprocess, sys
b = json.loads(sys.argv[1])
h = json.loads(sys.argv[2])
host_arch = subprocess.check_output(["dpkg", "--print-architecture"], text=True).strip()
if b.get("codename") and h.get("codename") and b["codename"] != h["codename"]:
    raise SystemExit(f"Offline patch bundle codename mismatch: bundle is '{b['codename']}', host is '{h['codename']}'.")
if b.get("arch") and b["arch"] != host_arch:
    raise SystemExit(f"Offline patch bundle architecture mismatch: bundle is '{b['arch']}', host is '{host_arch}'.")
PY
        mkdir -p "$_OS_PATCH_BUNDLE_DIR/debs/partial" "$_OS_PATCH_BUNDLE_DIR/apt-lists/partial"
        apt_opts=(
            -o "Dir::Etc::sourcelist=$_OS_PATCH_BUNDLE_DIR/meta/apt-sources.list"
            -o "Dir::Etc::sourceparts=-"
            -o "Dir::State::lists=$_OS_PATCH_BUNDLE_DIR/apt-lists"
            -o "Dir::Cache::archives=$_OS_PATCH_BUNDLE_DIR/debs"
            -o "APT::Get::List-Cleanup=0"
        )
        check_json=$(run_patch_py check-with-apt-opts "$STATE_FILE" "${apt_opts[@]}")
    else
        log_msg "Refreshing APT metadata from configured repositories..."
        DEBIAN_FRONTEND=noninteractive apt-get update -qq </dev/null || die "apt-get update failed."
        check_json=$(run_patch_py status "$STATE_FILE")
    fi

    # 6. Check LUKS2 + TPM2 bootloader reboot safety gate BEFORE stopping OSCAR
    local tpm2_warn bootloader_list docker_major_bump pending_total pending_docker
    tpm2_warn=$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1]).get("tpm2BootloaderWarning") else "0")' "$check_json")
    bootloader_list=$(python3 -c 'import json,sys; print(", ".join(json.loads(sys.argv[1]).get("bootloaderPackages") or []))' "$check_json")
    docker_major_bump=$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1]).get("dockerMajorBump") else "0")' "$check_json")
    pending_total=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("pendingTotalCount", 0))' "$check_json")
    pending_docker=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("pendingDockerCount", 0))' "$check_json")

    if [[ $tpm2_warn == 1 && $do_reboot == true && $ack_tpm2 == false ]]; then
        log_msg "BLOCKED: LUKS2 + TPM2 is active and bootloader/Secure-Boot updates are pending ($bootloader_list)."
        log_msg "Re-run with --ack-tpm2-recovery-key ONLY after confirming your printed LUKS recovery passphrase is physically on hand at the server console."
        exit 4
    fi

    if [[ $non_interactive == false && -t 0 ]]; then
        printf 'Pending updates: %s total (%s Docker). Stop OSCAR and apply now? [y/N]: ' "$pending_total" "$pending_docker"
        local ans=''
        read -r ans || true
        [[ $ans =~ ^[Yy]$ ]] || die "Aborted by administrator."
    fi

    # 7. Pause background timers during maintenance window (restored by trap + PID marker self-heal)
    if declare -F oscar_maintenance_pause_backup_timer >/dev/null 2>&1; then
        oscar_maintenance_pause_backup_timer "os-patch" "$$" "${OSCAR_UPDATE_SYSTEMD_RUNTIME_DIR:-/run/systemd/system}"
    elif command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet oscar-continual-backup.timer 2>/dev/null; then
            _OS_PATCH_BACKUP_TIMER_ACTIVE=1
            systemctl stop oscar-continual-backup.timer </dev/null || true
        fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet oscar-update-agent.timer 2>/dev/null; then
            _OS_PATCH_UPDATE_TIMER_ACTIVE=1
            systemctl stop oscar-update-agent.timer </dev/null || true
        fi
    fi

    # 8. Optional pre-patch incremental USB NVMe backup sync
    if [[ $skip_backup_sync == false && -f "$script_dir/oscar-usb-backup.sh" ]]; then
        if bash "$script_dir/oscar-usb-backup.sh" status --json 2>/dev/null | grep -q '"driveMounted": *true'; then
            log_msg "Attached USB NVMe backup drive detected; running quick pre-patch incremental sync..."
            bash "$script_dir/oscar-usb-backup.sh" sync </dev/null || log_msg "WARNING: Pre-patch USB backup sync returned non-zero; continuing with existing verified snapshot."
        fi
    fi

    # 9. Save pre-patch package versions audit snapshot & write IN_PROGRESS state
    dpkg-query -W -f='${Package}=${Version}\n' > "$PRE_VERSIONS_FILE"
    chmod 0644 "$PRE_VERSIONS_FILE"
    local started_at prev_kernel
    started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    prev_kernel=$(uname -r)
    run_patch_py write-state "$STATE_FILE" "$(python3 - "$started_at" "$prev_kernel" "$pending_total" <<'PY'
import json, sys
print(json.dumps({
    "state": "IN_PROGRESS",
    "startedAt": sys.argv[1],
    "previousKernel": sys.argv[2],
    "candidateCount": int(sys.argv[3]),
}))
PY
)"

    # 10. Cleanly stop OSCAR (PostgreSQL CHECKPOINT) BEFORE touching Docker or system libraries
    if [[ -f "$script_dir/oscar-setup.sh" && -f "$script_dir/.env" ]]; then
        log_msg "Stopping OSCAR containers cleanly (PostgreSQL CHECKPOINT)..."
        bash "$script_dir/oscar-setup.sh" stop </dev/null
        _OS_PATCH_OSCAR_STOPPED=true
    fi

    # 11. Unhold Docker packages ONLY when authorized (and never on major jump unless --include-docker-major)
    local unheld_docker=false
    if [[ $include_docker == true && $pending_docker -gt 0 ]]; then
        if [[ $docker_major_bump == 1 && $include_docker_major == false ]]; then
            log_msg "Skipping Docker CE major-version jump (kept held; pass --include-docker-major to authorize)."
        else
            log_msg "Temporarily unholding Docker runtime packages for planned maintenance patch..."
            apt-mark unhold "${DOCKER_PACKAGES[@]}" >/dev/null 2>&1 || true
            unheld_docker=true
        fi
    fi

    # 12. Apply upgrades non-interactively, preserving OSCAR config files & blocking needrestart restarts
    local extra_upgrade_flags=()
    if [[ -n $bundle_path ]]; then
        extra_upgrade_flags+=(--no-download)
    fi
    log_msg "Applying verified OS/security updates..."
    local upgrade_cmd=(
        env
        DEBIAN_FRONTEND=noninteractive
        NEEDRESTART_MODE=l
        NEEDRESTART_SUSPEND=1
        apt-get
        "${apt_opts[@]}"
        -o Dpkg::Options::=--force-confdef
        -o Dpkg::Options::=--force-confold
        "${extra_upgrade_flags[@]}"
        upgrade --with-new-pkgs -y
    )
    if command -v systemd-inhibit >/dev/null 2>&1; then
        systemd-inhibit --what=shutdown:sleep:idle --who="oscar-os-patch" --why="OSCAR planned Ubuntu OS maintenance" "${upgrade_cmd[@]}" </dev/null
    else
        "${upgrade_cmd[@]}" </dev/null
    fi

    # 13. Immediately re-hold Docker packages and clean APT archive cache (zero 10-year cache bloat)
    if [[ $unheld_docker == true ]]; then
        rehold_docker_packages
    fi
    apt-get clean >/dev/null 2>&1 || true

    # Write kernel retention config protecting current + newest fallback kernel
    cat > /etc/apt/apt.conf.d/01autoremove-oscar-kernels <<'EOF'
APT::NeverAutoRemove {
  "^linux-image-.*";
  "^linux-headers-.*";
};
EOF
    chmod 0644 /etc/apt/apt.conf.d/01autoremove-oscar-kernels

    # 14. Ensure Docker daemon is running, verify OSCAR hardening invariants, and either reboot or restart
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files docker.service >/dev/null 2>&1; then
        systemctl start docker.service >/dev/null 2>&1 || true
    fi

    local host_check_ok=true
    if [[ $skip_host_check == false && -f "$script_dir/configure-ubuntu-host.sh" ]]; then
        log_msg "Verifying post-patch OSCAR host hardening invariants (host-check)..."
        if ! bash "$script_dir/configure-ubuntu-host.sh" host-check --allow-dhcp >/dev/null 2>&1; then
            host_check_ok=false
            log_msg "WARNING: Post-patch host-check reported warnings/failures; inspect via 'sudo bash oscar.sh host-check'."
        fi
    fi

    local finished_at reboot_needed
    finished_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    reboot_needed=false
    if [[ -f /var/run/reboot-required || $force_reboot == true ]]; then
        reboot_needed=true
    fi

    if [[ $do_reboot == true && $reboot_needed == true ]]; then
        log_msg "Reboot required and --reboot authorized; installing post-reboot verifier and scheduling controlled reboot in 5s..."
        install_post_reboot_verifier
        run_patch_py write-state "$STATE_FILE" "$(python3 - "$finished_at" "$prev_kernel" "$pending_total" "$host_check_ok" <<'PY'
import json, sys
print(json.dumps({
    "state": "REBOOTING_FOR_VERIFY",
    "lastPatchedAt": sys.argv[1],
    "previousKernel": sys.argv[2],
    "appliedCount": int(sys.argv[3]),
    "hostCheckPassed": sys.argv[4] == "true",
    "rebootScheduled": True,
    "error": None,
}))
PY
)"
        _OS_PATCH_REBOOT_SCHEDULED=true
        if [[ $as_json == true ]]; then
            printf '{"state":"REBOOTING_FOR_VERIFY","lastPatchedAt":"%s","rebootScheduled":true,"hostCheckPassed":%s}\n' "$finished_at" "$host_check_ok"
        else
            printf 'OS updates applied successfully. Controlled reboot starting in 5 seconds (post-reboot verifier enabled).\n'
        fi
        # Schedule delayed reboot cleanly so detached host-admin agent can flush SUCCEEDED result before reboot
        if command -v systemd-run >/dev/null 2>&1; then
            systemd-run --on-active=5s --unit=oscar-os-patch-reboot --description="OSCAR controlled post-patch reboot" /usr/bin/systemctl reboot >/dev/null 2>&1 || true
        else
            (sleep 5; systemctl reboot || reboot) >/dev/null 2>&1 &
        fi
        return 0
    fi

    # No reboot requested/required -> restart OSCAR and verify /login 200
    if [[ ${_OS_PATCH_OSCAR_STOPPED:-false} == true && -f "$script_dir/oscar-setup.sh" ]]; then
        log_msg "Starting OSCAR containers and verifying readiness..."
        bash "$script_dir/oscar-setup.sh" start </dev/null
        _OS_PATCH_OSCAR_STOPPED=false
    fi

    if [[ -f "$script_dir/oscar-host-health.sh" ]]; then
        bash "$script_dir/oscar-host-health.sh" snapshot --quiet >/dev/null 2>&1 || true
    fi

    run_patch_py write-state "$STATE_FILE" "$(python3 - "$finished_at" "$prev_kernel" "$pending_total" "$host_check_ok" "$reboot_needed" <<'PY'
import json, sys
print(json.dumps({
    "state": "VERIFIED",
    "lastPatchedAt": sys.argv[1],
    "verifiedAt": sys.argv[1],
    "verifiedKernel": sys.argv[2],
    "appliedCount": int(sys.argv[3]),
    "hostCheckPassed": sys.argv[4] == "true",
    "rebootStillPending": sys.argv[5] == "true",
    "error": None,
}))
PY
)"
    if [[ $as_json == true ]]; then
        printf '{"state":"VERIFIED","lastPatchedAt":"%s","rebootScheduled":false,"rebootStillPending":%s,"hostCheckPassed":%s}\n' "$finished_at" "$reboot_needed" "$host_check_ok"
    else
        printf 'OS updates applied and OSCAR restarted cleanly (rebootPending=%s, hostCheckPassed=%s).\n' "$reboot_needed" "$host_check_ok"
    fi
}

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
main() {
    require_linux
    local subcmd=${1:-status}
    if (($#)); then shift; fi
    case "$subcmd" in
        status) cmd_status "$@" ;;
        check) cmd_check "$@" ;;
        apply) cmd_apply "$@" ;;
        export-manifest) cmd_export_manifest "$@" ;;
        build-bundle) cmd_build_bundle "$@" ;;
        verify-bundle) cmd_verify_bundle "$@" ;;
        verify-after-reboot) cmd_verify_after_reboot "$@" ;;
        -h|--help|help) usage ;;
        *) die "Unknown os-patch subcommand: $subcmd (run 'oscar.sh os-patch --help')" ;;
    esac
}

main "$@"
