# OSCAR 4.5.21 macOS Deployment Guide (Apple Silicon & Intel via Headless `OSCAR-Linux` `vz` VM)

> [!IMPORTANT]
> **Active Development Notice:** OSCAR is an open-source research and development project from Oak Ridge National Laboratory (ORNL) that is **still under active development**. Features, APIs, workflows, and configuration defaults may evolve between releases, and sites should evaluate releases in a non-operational test environment and validate them against local operational requirements before field use. Please report bugs or share feedback via [GitHub Issues](https://github.com/ORNL/oscar/issues).

OSCAR 4.5.21 supports first-class deployment on **Apple Silicon (`arm64`: M1, M2, M3, M4)** and **Intel (`x86_64`)** macOS hosts using a dedicated, headless Ubuntu LTS Linux virtual machine (`oscar-linux`) powered by **Apple `Virtualization.framework` (`vz`)** and open-source **Lima (`limactl`)**, backed by a dedicated native Linux **`ext4`** virtual disk (`/srv/oscar`).

---

## 1. Architecture & Why Raw Docker Desktop Bind Mounts Remain Blocked

Raw **Docker Desktop for Mac** host-folder bind mounts (`virtiofs` / gRPC-FUSE) run under a single macOS user account and cannot enforce separate Linux owners inside the same directory (`root:root 0700` for `.env`, `secrets/`, `tls/`, and `.oscar-storage-root` versus UID `10001` write access for `oscar` on `/var/lib/oscar/archive`). For that reason, invoking `oscar-setup.sh` directly against Docker Desktop for Mac still **fails closed**.

`oscar-macos-vm.sh` solves this cleanly using the exact same architecture as Windows 11's headless `OSCAR-Linux` (`wsl-native`) runtime:

- **Zero host macOS filesystem mounts (`mounts: []`):** Neither `$HOME` nor APFS folders are exposed over `virtiofs` into the OSCAR VM.
- **Dedicated native `ext4` storage disk (`oscar-data` / `/srv/oscar`):** Stored as an APFS-sparse raw virtual disk (`--format raw`), giving PostgreSQL 19.0 + PostGIS 3.7.0 (`UID 999`), OSCAR Java 25 (`UID 10001`), and host secrets (`root:root 0700`) authentic Linux POSIX ownership, `fsync`, and atomic rename durability. Provisioning orders `containerd` and Docker behind Lima's `cloud-final.service` disk mount via `oscar-vm-boot.service` (`WantedBy=cloud-init.target`) and fail-closed `docker.service.d/require-oscar-data.conf` + `containerd.service.d/require-oscar-data.conf` (`ExecStartPre=/usr/local/libexec/oscar-docker-storage-mount.sh`) drop-ins that verify `/srv/oscar` is mounted on the dedicated `ext4` block device before bind-mounting both `/srv/oscar/docker -> /var/lib/docker` and `/srv/oscar/containerd -> /var/lib/containerd`, ensuring Docker volumes, images, and BuildKit/containerd caches scale cleanly on `oscar-data` (including 10-year 50-lane archives) without exhausting the VM root disk across repeated upgrades or cold VM reboots.
- **Cold-boot storage lock readiness:** Provisioning installs `/etc/tmpfiles.d/oscar-storage.conf` (`0700 root:root /run/lock/oscar-storage`) and runs `/usr/local/libexec/oscar-storage-lock-init.sh` inside `oscar-vm-boot.service` (paired with `oscar-setup.sh`'s startup lock initialization and per-deployment `tmpfiles.d` rule), ensuring `/run/lock/oscar-storage/<deployment_id>.lock` is recreated automatically on cold VM boot before Docker starts or any backup/storage-health probe runs.
- **Native `linux/arm64` execution on Apple Silicon (zero emulation):** Rosetta is explicitly disabled (`rosetta.enabled: false`). All containers — `oscar` (Java 25 LTS, DuckDB `1.5.6.0`, ONNX Runtime `1.32.0`, FFmpeg `8.1.2` + `libva-drm2`, `mediamtx v1.12.2`, compiled C helpers), `oscar-postgis` (hardened multi-arch `postgres:19-trixie` + PGDG PostGIS 3.7, `0` SUID/SGID binaries), and `nginx/nginx-unprivileged` — execute natively on `aarch64`.
- **Automated zero-downtime disk maintenance & online `fstrim`:** Provisioning and upgrades automatically install and enable a weekly systemd timer (`oscar-macos-maintenance.timer`) inside `oscar-linux` that enforces `<= 1` previous OSCAR release image, caps Docker BuildKit cache (`until=24h` + `4 GB`), vacuums systemd journals, and runs online `fstrim` on `/srv/oscar` and `/` (reclaiming macOS host APFS sparse `datadisk` blocks live without stopping OSCAR or PostgreSQL). In-place `bash oscar.sh upgrade` runs online `fstrim` immediately after pruning as well.
- **Zero Docker Desktop license required:** Runs official open-source Docker Engine (`docker-ce` + Compose v2) inside the Ubuntu LTS VM via Apache-2.0 Lima.
- **Strict port-forwarding allowlist:** Only OSCAR HTTPS (default `0.0.0.0:443`), HTTP-to-HTTPS redirect (`0.0.0.0:80`), and the loopback Training Sandbox (`127.0.0.1:8444`) are forwarded to macOS; all other guest ports (including PostgreSQL `5432` and internal `8282`) are explicitly blocked (`ignore: true`).
- **Native macOS battery & USB-HID UPS protection:** `oscar.sh macos ups-sync` reads macOS `pmset -g batt` — supporting both MacBook built-in batteries and external APC/CyberPower/Eaton USB-HID UPS units natively recognized by macOS — and publishes live `schemaVersion: 1` telemetry to `/run/oscar-ups/status.json` with automatic PostgreSQL `CHECKPOINT;` and controlled shutdown before battery exhaustion.

---

## 2. Prerequisites

1. **macOS 14 Sonoma or newer** on Apple Silicon (recommended) or Intel x86-64.
2. **Homebrew + Lima (`>= 2.0`):**
   ```bash
   brew install lima
   ```
3. **Download and extract the signed OSCAR connected release ZIP** (`oscar-<version>.zip`) from [GitHub Releases](https://github.com/ORNL/oscar/releases), verifying its Ed25519 signature against `release-signing-pubkey.pem`.

---

## 3. Quick Start (Fresh Installation)

Run from the extracted `oscar-<version>/` directory using macOS's built-in `/bin/bash`:

```bash
# 1. Inspect host readiness (macOS version, Lima, free disk, pmset power/UPS)
bash oscar.sh macos check

# 2. Provision the dedicated ext4 storage disk (100 GiB APFS-sparse raw) and Ubuntu 24.04 ARM64 vz VM
#    (Optional flags: --cpus 4 --memory 8 --disk-size 100 --https-port 443 --ubuntu 24.04;
#     for 50-lane 10-year Apple Silicon portals, use --cpus 8 --memory 16 --disk-size 400 —
#     certified at 66% OSCAR CPU, 2.65 GiB anon / 4.14 GiB cgroup RAM, 6.0 ms hot / 25.6 ms cold queries)
bash oscar.sh macos provision

# 3. Initialize OSCAR 4.5.21 natively inside the ext4 VM
#    Standard oscar.sh commands automatically delegate into the OSCAR Linux VM on macOS.
bash oscar.sh init --hostname oscar-portal.local --timezone America/New_York

# 4. (Recommended for 24/7 portals) Install headless LaunchDaemons and harden AC power sleep settings
sudo bash oscar.sh macos install-daemon --harden-power
```

Once `init` completes, open `https://<your-mac-hostname-or-ip>/` (or trust `tls/local-ca.crt` on client workstations using `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ./local-ca.crt`; see [`DEPLOYMENT.md`](../dist/release/DEPLOYMENT.md#tls-trust)).

---

## 4. Day-to-Day Operations & Lifecycle Commands

On macOS, every standard `bash oscar.sh <command>` transparently delegates into the active release inside `/srv/oscar/oscar-<version>` on native `ext4`:

| Task | Command on macOS |
| :--- | :--- |
| Check VM, `ext4` disk, sparse APFS usage, maintenance timer, and power/UPS posture | `bash oscar.sh macos check` |
| Check container & service status | `bash oscar.sh status` |
| View redacted container logs | `bash oscar.sh logs --service oscar --tail 200` |
| Run full host readiness audit inside VM | `bash oscar.sh host-check` |
| Export redacted Support Bundle to current macOS directory | `bash oscar.sh support-bundle` |
| Create & verify a single-snapshot backup (`--backup-mode single`) | `bash oscar.sh backup` · `bash oscar.sh backup-verify <BACKUP_ID>` |
| Copy and SHA-256-verify a backup snapshot to an external macOS drive | `bash oscar.sh macos export-backup --backup <BACKUP_ID> --dest /Volumes/OSCAR-Backup` |
| Start / stop / restart OSCAR containers | `bash oscar.sh start` · `bash oscar.sh stop` · `bash oscar.sh restart` |
| Upgrade in place to a newer OSCAR release | Extract the new ZIP and run `bash oscar.sh upgrade` |
| Patch Ubuntu & Docker CE security updates inside the VM | `bash oscar.sh macos patch` (followed by `bash oscar.sh macos restart-vm` if reboot required) |
| Reclaim stale Docker BuildKit cache and sparse APFS blocks (`fstrim`) | `bash oscar.sh macos compact --confirm COMPACT` |
| Sync macOS battery / USB-HID UPS telemetry once (or inspect JSON) | `bash oscar.sh macos ups-sync` (`--print-only` to inspect JSON) |
| Open an interactive shell inside the `oscar-linux` VM | `bash oscar.sh macos shell` |
| Install / remove headless boot-before-login & 15s UPS LaunchDaemons | `sudo bash oscar.sh macos install-daemon --harden-power` · `sudo bash oscar.sh macos uninstall-daemon` |
| Destroy the VM (preserves `ext4` disk unless `--delete-storage` is added) | `bash oscar.sh macos destroy --confirm DESTROY` |

---

## 5. Headless 24/7 Operation & Native macOS UPS Protection

Running `sudo bash oscar.sh macos install-daemon --harden-power` configures:

1. **`/Library/LaunchDaemons/com.oscar.macos-vm.plist`:** Runs as the owning non-root macOS user (`UserName=<owner>`) at boot before GUI login, ensuring the `oscar-linux` `vz` VM starts automatically after power restoration (Docker's `restart: unless-stopped` brings PostgreSQL, OSCAR, and the TLS gateway back online automatically).
2. **`/Library/LaunchDaemons/com.oscar.macos-ups.plist`:** Runs `oscar-macos-vm.sh ups-sync --auto-shutdown` every `15` seconds, bridging live `pmset -g batt` battery or USB-HID UPS telemetry into `/run/oscar-ups/status.json` (displayed on `/health?tab=infrastructure` and via the global active-power-loss banner in OSCAR Viewer). When charge falls to `<= 20%` or remaining runtime drops to `<= 300 s` on battery/UPS power, OSCAR runs `CHECKPOINT;` on PostgreSQL, stops all containers cleanly, and shuts down the VM before power loss.
3. **AC power hardening (`--harden-power`):** Applies `pmset -c sleep 0 disksleep 0 standby 0 powernap 0 womp 1 autorestart 1` so the Mac never sleeps while connected to AC power and automatically restarts after a power outage.

---

## 6. Standalone Multi-Arch PostGIS Image for macOS Developers

If you only need a native Apple Silicon `linux/arm64` PostgreSQL 19 + PostGIS 3.7 database container outside OSCAR (for local development or integration testing with Colima, OrbStack, or Docker Desktop), ORNL publishes a hardened public drop-in image on GitHub Container Registry:

```bash
docker pull ghcr.io/ornl/postgis:19-3.7
```

See [`docker/postgis-base/README.md`](https://github.com/ORNL/oscar/blob/main/docker/postgis-base/README.md) for usage examples and tag details.
