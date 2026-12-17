# Ubuntu 26.04 & 24.04 LTS Bare-Metal Autoinstall USB Creator & Declarative Templates

**Ubuntu 26.04 LTS (recommended) / 24.04 LTS Bare-Metal Autoinstall USB** is the **preferred production deployment method** for OSCAR. The Windows 11, macOS, and Linux creators all build the same 3-partition UEFI Secure Boot GPT USB (`UBUNTU_LIVE` FAT32 with patched `grub.cfg`, `CIDATA` FAT32 with standalone staging helpers, and `OSCAR_MEDIA` exFAT) delivering a deterministic, hardened, air-gap-ready appliance with Docker CE, UFW firewall, 100% LVM storage, optional LUKS2/SSH hardening, native UPS readiness, fail-soft offline bundle staging (verified and unpacked on first boot in `oscar-wizard`), RFC 5280 2-tier Local Site Root CA TLS (`tls/local-ca.crt` + `CA:FALSE` leaf `tls/server.crt`), and a local printable Technician Handover One-Sheet PDF.

This directory provides the cross-platform **OSCAR Bare-Metal Autoinstall USB Creator** (**GUI + TUI + CLI** for **Windows 11**, **macOS**, and **Ubuntu Linux**) plus declarative templates for off-site staging and air-gapped sites. For the full step-by-step field manual, read [UBUNTU_FIELD_SETUP_GUIDE.md](../../../docs/UBUNTU_FIELD_SETUP_GUIDE.md).

## Install Profiles (`-InstallProfile` / `--profile`)

| Profile | Ubuntu LTS ISO | Best For & Key Behavior |
| --- | --- | --- |
| **`server`** *(Default — Preferred Production)* | `ubuntu-26.04.x-live-server-amd64.iso` *(recommended)* or `24.04.x` LTS | Dedicated production portals accessed from separate client browser workstations or tablets over HTTPS. Lowest CPU and RAM overhead (`ubuntu-server`, `networkd`). |
| **`desktop`** *(Standalone All-in-One Workstation)* | `ubuntu-26.04.x-desktop-amd64.iso` *(recommended)* or `24.04.x` Desktop LTS | Single-PC sites needing a local browser on the same machine (`ubuntu-desktop-minimal`, `NetworkManager`). Creates a dedicated non-`sudo`/non-`docker` local operator user (`oscarop`), installs pre-trusted 1-click **OSCAR First-Boot Setup** and **OSCAR Console** desktop launchers (suppressing the GNOME Welcome popup and untrusted badge), enforces GNOME AC no-sleep policy, and configures automatic local Firefox Snap TLS trust (`/etc/firefox/policies/policies.json`). |

## Quick Start (Standalone `oscar-*-autoinstall-usb-creator.zip` or Bundled `ubuntu/`)

1. Download **`oscar-*-ubuntu-x86_64-offline-full.zip`** (keep zipped) and your matching Ubuntu LTS ISO (`live-server-amd64.iso` for `server` mode, or `desktop-amd64.iso` for `desktop` mode) into `Downloads` or this folder.
2. Insert a **16+ GiB external USB flash drive or USB SSD** (required for offline bundles and `desktop` mode; internal OS drives and `OSCAR_BACKUP` drives are automatically hidden and protected).
3. Launch your preferred interface:
   - **Windows 11 Desktop GUI:** Double-click **`create-autoinstall-usb.bat`** (auto-elevates via UAC; select **Ubuntu Server** or **Ubuntu Desktop + Local Browser** at the top of the window).
   - **Windows 11 Terminal TUI:** Run `.\create-autoinstall-usb.bat -Tui` from an Administrator PowerShell prompt.
   - **Windows 11 Scripted CLI (Server default):** Run `.\create-autoinstall-usb.ps1 -IsoPath ... -OfflineBundlePath ... -DiskNumber 2 -Hostname oscar-host -Username oscaradmin -PasswordFile ... -RequireSudoPassword -OscarAdminPasswordFile ... -LanesFile lanes.csv -AutoInitOscar -ConfirmToken ERASE-USB`.
   - **Windows 11 Scripted CLI (Standalone Desktop):** Add `-InstallProfile desktop -OperatorUser oscarop` (and optional `-OperatorPasswordFile ...`, or leave blank to auto-generate onto the local One-Sheet PDF) with a Desktop ISO.
   - **Ubuntu Desktop GUI / TUI:** Run `sudo bash create-autoinstall-usb.sh --gui` (GTK `zenity` or `whiptail` fallback) or `sudo bash create-autoinstall-usb.sh --tui`.
   - **Ubuntu / macOS Scripted CLI:** Run `sudo bash create-autoinstall-usb.sh --profile server|desktop --iso ... --offline-bundle ... --device /dev/sdX --hostname oscar-host --username oscaradmin [--operator-user oscarop] --password-file ... --require-sudo-password --oscar-admin-password-file ... --lanes-file lanes.csv --auto-init-oscar --confirm ERASE-USB` (on macOS, pass `--device /dev/diskN` from `diskutil list external` — requires zero third-party tools and runs natively on stock `/bin/bash`).

### Turnkey Fresh-Site Pre-Configuration (Zero Plaintext Secrets on USB)

When building the USB stick, you can optionally supply:
- **Initial OSCAR Web `admin` Password (`14+` chars):** Salted and PBKDF2-SHA256 hashed in memory (`# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:...`) before writing to `OSCAR_MEDIA/seed/oscar-admin-password.txt`. Plaintext passwords never touch the USB stick, and the seed hash is deleted after initialization.
- **Pre-Configured Site Lanes (`lanes.csv` or `config.json`):** Stages your lane spreadsheet or SensorHub configuration directly into `OSCAR_MEDIA/seed/`.
- **Auto-Initialize OSCAR on First Boot (`-AutoInitOscar` / `--auto-init-oscar`):** Runs `prepare-host`, `oscar init`, lane import, Firefox TLS policy updates (in `desktop` mode), and HTTPS verification unattended on first boot (`oscar-autoprovision.service`).
- **Printable Technician Handover One-Sheet PDF (`--one-sheet-pdf` / `-OneSheetPdfPath`):** Writes a single-page Letter PDF strictly on the staging workstation (`0600` on Linux, current-user NTFS ACL on Windows; **never** written to USB). Captures profile, hostname, URLs, Linux admin and local operator credentials, LUKS2 passphrase, SSH/sudo policy, staged network summary, verified bundle SHA-256, and sign-off checklist (skip with `--no-one-sheet-pdf` / `-NoOneSheetPdf`).

## Contents

| File | When to Use |
| --- | --- |
| `create-autoinstall-usb.bat`, `create-autoinstall-usb.ps1` & `create-autoinstall-usb.sh` | Cross-platform bare-metal Ubuntu 24.04 / 26.04 LTS autoinstall USB creator (**GUI + TUI + CLI**) for **Windows 11** (`create-autoinstall-usb.bat` / `.\oscar.bat create-autoinstall-usb`), **macOS** (`sudo bash create-autoinstall-usb.sh` using native `diskutil` + `hdiutil`, zero third-party tools), and **Ubuntu Linux** (`sudo bash create-autoinstall-usb.sh` / `sudo bash oscar.sh create-autoinstall-usb`). Supports both headless `server` (default) and standalone `desktop` profiles while protecting internal OS and `OSCAR_BACKUP` disks. |
| `oscar-firstboot-wizard.sh` | Interactive post-autoinstall provisioning & recovery TUI (`sudo bash oscar.sh wizard` / `sudo oscar-wizard`, auto-launched on first login): optimizes the Ubuntu host offline, mounts attached USB drives read-only (`-o ro`), and lets you choose USB NVMe Backup Restore, Single-Snapshot Restore, Fresh Install + Import, or Clean Site Init. |
| `site-network.example.env` | Fill-in-the-blanks worksheet for staging site static IPs off-site (`sudo bash oscar.sh stage-site-network --config ubuntu/site-network.env`) without dropping hotel Wi-Fi/DHCP. |
| `netplan/01-single-nic-static.yaml.example` | Netplan v2 template when Operator PCs, RPMs, and cameras share a single Ethernet switch (with or without a default gateway). |
| `netplan/02-dual-nic-operator-and-sensor-vlan.yaml.example` | Netplan v2 template for 2-NIC portal servers: Port 1 = Operator/Site LAN, Port 2 = Isolated air-gapped RPM & camera switch (`optional: true`, no gateway). |
| `autoinstall/user-data.yaml`, `meta-data`, `stage-oscar.sh`, `oscar-unpack-bundle.py` & `oscar-wizard` | Zero-touch declarative Ubuntu 26.04 / 24.04 LTS `cloud-init` installer config and standalone `CIDATA` staging helpers: allocates `100%` of the NVMe (`sizing-policy: all`), skips Snap Docker, configures USB-NVMe quirks, fail-soft copies `OSCAR_MEDIA` (`exFAT` default, dirty-NTFS fallback) into `/target/srv/oscar` without unpacking inside Subiquity, and runs SHA-256 verification and Zip-Slip-safe extraction on first boot inside `/usr/local/bin/oscar-wizard`. |
| `ansible-site-hosts.yml` | Optional single-file Ansible playbook to converge one or multiple Ubuntu hosts remotely over SSH from a laptop. |
