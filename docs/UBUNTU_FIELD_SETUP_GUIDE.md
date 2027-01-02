# Ubuntu 26.04 & 24.04 LTS Bare-Metal Autoinstall, Field Setup & Air-Gapped Staging Guide

**Ubuntu 26.04 LTS (recommended) / 24.04 LTS Bare-Metal Autoinstall USB** (built by the native 11-language **OSCAR Installer & Imager** app or `oscar-ctl image`) is the **preferred production deployment method** for **OSCAR 4.6.10**. Download the native installer package for Windows 11 (`.exe`), macOS (`.dmg`), or Ubuntu Linux (`.deb` / `.AppImage`) — or run `oscar.sh` / `oscar.bat create-autoinstall-usb` from any release bundle: the native wizard automatically downloads and cryptographically verifies (`Ed25519` + `SHA-256`) the official Ubuntu LTS ISO and signed OSCAR release (with an optional offline local-file override), supports independent live switching across all **11 languages** (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar` RTL, `bn`, `pt`, `ru`, `ur` RTL), and builds a unified 3-partition UEFI Secure Boot GPT USB (`UBUNTU_LIVE` FAT32, `CIDATA` FAT32 with standalone staging helpers + locales, and `OSCAR_MEDIA` exFAT):

1. **`local` (GUI Default — Install OSCAR on This Computer):** Downloads, verifies, and initializes or upgrades OSCAR directly onto your current Windows 11 (WSL 2), macOS (Apple `vz` / Lima VM), or Ubuntu computer without creating a USB drive.
2. **`server` (Preferred Production for Dedicated Portals; CLI `--profile server` Default):** Select **Dedicated Server USB** in Step 1 of the GUI (or run CLI `create-autoinstall-usb` / `./bin/oscar-ctl-<os>-<arch> image`). Installs headless Ubuntu Server 26.04 LTS (recommended) or 24.04 LTS (`ubuntu-*-live-server-amd64.iso`) with minimal CPU/RAM overhead, a live `tty1` **Headless Appliance Console** (live 1/4–4/4 provisioning progress, `https://<IP>`, scannable QR code, live health, `[L]` live language/keyboard switcher, and PAM-authenticated admin actions), and automatic USB failure-diagnostic ZIP capture if BIOS storage settings block installation.
3. **`desktop` (Standalone All-in-One Workstation — Single-PC Sites):** Select **Standalone Desktop Workstation USB** in Step 1 of the GUI (or pass `--profile desktop`). Installs lightweight Ubuntu Desktop 26.04 LTS (recommended) or 24.04 LTS (`ubuntu-*-desktop-amd64.iso`, `ubuntu-desktop-minimal`) with a dedicated non-`sudo`/non-`docker` local browser user (`oscarop`), pre-trusted 1-click **OSCAR First-Boot Setup** and **OSCAR Console** desktop launchers, GNOME AC no-sleep policy, and automatic local Firefox Snap TLS trust (`/etc/firefox/policies/policies.json`) and language matching.

Both USB profiles install Docker CE, UFW firewall, 100% LVM storage, optional LUKS2 full-disk encryption and SSH key hardening, native UPS readiness, fail-soft offline bundle staging, an offline **11-language Interactive Handover Guide HTML** (`OSCAR-Handover-Guide-*.html`), and a printable Technician Handover One-Sheet PDF. For existing hosts, you can also deploy directly via `oscar.sh` on Ubuntu/macOS or `oscar.bat` on Windows 11 + WSL 2.

This guide walks step-by-step through setting up an Ubuntu 24.04 or 26.04 LTS host from scratch — **even if you have never used Ubuntu Linux or OSCAR before** — and also covers deploying onto an existing Ubuntu host or pre-staging off-site:

- **[Preferred Production — Bare-Metal Autoinstall USB (`create-autoinstall-usb` + `oscar-wizard`)](#option-3a--preferred-production-declarative-zero-touch-bare-metal-autoinstall-usb-create-autoinstall-usb--oscar-wizard):** Build a single deterministic installer stick on Windows 11, macOS, or Ubuntu, boot the target server offline (~4 minutes, zero prompts), and finish site initialization or USB NVMe restore cleanly.
- **[Scenario A — Hotel-Room / Off-Site Pre-Staging](#4-scenario-a--hotel-room--off-site-staging-dhcpwi-fi-now--static-ip-on-site-later):** Install and pre-configure lanes/users over hotel Wi-Fi or DHCP, stage static site IPs **without dropping hotel internet**, and cut over on-site in one command (`sudo bash oscar.sh apply-site-network`).
- **[Scenario B — Manual Bare-Metal Air-Gapped Setup](#5-scenario-b--bare-metal-from-scratch-on-site-with-zero-internet--zero-dhcp):** Install Ubuntu interactively on a blank machine with zero internet and zero DHCP, then deploy `oscar-4.6.10-ubuntu-x86_64-offline-full.zip` off USB.
- **[Scenario C — Discovering Unknown RPM & Camera IPs On-Site](#6-scenario-c--when-rpm-or-camera-ip-addresses-are-unknown-on-site):** Use `sudo bash oscar.sh discover-devices` to find every live camera and RPM controller on an undocumented or no-DHCP subnet.

> **Captioned Video Walkthrough (`#26`, `15.6s`):** Watch **[Stage Ubuntu 24.04 Off-Site & Cut Over to Air-Gapped Portal Subnets](VIDEO_GUIDES.md#26-ubuntu-hotel-staging-and-airgapped-cutover)** ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/26-ubuntu-hotel-staging-and-airgapped-cutover.mp4) · [WebVTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/26-ubuntu-hotel-staging-and-airgapped-cutover.vtt), also bundled offline inside OSCAR at `/video-guides/index.html` and **Help (`?`)**).

---

## 1. Pre-Trip USB Kit & Direct Official Download Links

Before traveling to a hotel or air-gapped site, prepare a compact **two-drive field kit**:
1. **One `32 GB+` USB 3.0 flash drive** for the **OSCAR Bare-Metal Ubuntu 24.04 Autoinstall USB** (or **Ventoy** multi-ISO installer stick holding the Ubuntu `.iso`, OSCAR `.zip`, and pre-staged `lanes.csv`).
2. **One rugged `1–2 TB` External USB 3.2 Gen 2 NVMe SSD** (for example, Samsung T7 Shield or Crucial X9/X10 Pro) dedicated to **`OSCAR_BACKUP` (`continual` 15-minute incremental backup)**—leave this NVMe SSD plugged into the server on-site for hardware-isolated disaster recovery, **`0.0 s`-downtime `~5–20 s` pre-upgrade syncs** during future system updates, and 1-command bare-metal replacement (or bring an existing site's `OSCAR_BACKUP` NVMe SSD when restoring onto new hardware).

### 1.1 Official Operating System & Bootable USB Tool Links

| Tool / Media | Official Download URL | Which File to Pick & Why |
| --- | --- | --- |
| **Ubuntu Server 26.04 LTS ISO** *(Recommended — `server` profile for dedicated 24/7 portals; 24.04 LTS also supported)* | [https://releases.ubuntu.com/26.04/](https://releases.ubuntu.com/26.04/) *(or [24.04](https://releases.ubuntu.com/24.04/))* | Download **`ubuntu-26.04.1-live-server-amd64.iso`** (or latest `26.04.x`/`24.04.x-live-server-amd64.iso`, ~`2.8 GB`). Lowest memory/CPU overhead for 24/7 portals; newer kernel hardware support and security lifecycle through 2031. |
| **Ubuntu Desktop 26.04 LTS ISO** *(Recommended — `desktop` profile for standalone single-PC sites; 24.04 LTS also supported)* | [https://releases.ubuntu.com/26.04/](https://releases.ubuntu.com/26.04/) *(or [24.04](https://releases.ubuntu.com/24.04/))* | Download **`ubuntu-26.04.1-desktop-amd64.iso`** (or latest `26.04.x`/`24.04.x-desktop-amd64.iso`, ~`6.1 GB`). Pair with `-InstallProfile desktop` / `--profile desktop` on a retail `16 GB+` (`>= 13 GiB` usable) USB drive for a standalone workstation with local Firefox. |
| **Ventoy Multi-File Bootable USB Creator** *(Strongly Recommended)* | [https://www.ventoy.net/en/download.html](https://www.ventoy.net/en/download.html) | Install Ventoy once onto a 32 GB+ USB stick, then **drag-and-drop** the Ubuntu `.iso` *plus* the OSCAR `.zip` *plus* your `site-network.env` file straight onto the same USB stick like a normal folder! |
| **Rufus** *(Alternative single-ISO USB flasher for Windows)* | [https://rufus.ie/](https://rufus.ie/) | Download `rufus-<version>p.exe` (Portable). Writes one `.iso` to one USB stick; put the OSCAR `.zip` on a second USB stick. |
| **balenaEtcher** *(Alternative USB flasher for macOS / Windows)* | [https://etcher.balena.io/](https://etcher.balena.io/) | Simple 3-click `.iso` USB writer (use a second USB stick for the OSCAR `.zip`). |

### 1.2 Which OSCAR 4.6.10 Release File Should You Put on the USB Stick?

Download from **[GitHub Releases — `ORNL/oscar`](https://github.com/ORNL/oscar/releases)**:

| OSCAR Release Asset | Size | When to Use |
| --- | --- | --- |
| **`OSCAR-Imager-4.6.10-*.{exe,dmg,AppImage}` / `oscar-imager_4.6.10_*.deb`** *(Native 11-Language OSCAR Installer & Imager — Recommended)* | `~12–18 MiB` | **The only file most users need to download.** Launch on Windows 11 (`.exe`/`.zip`), macOS (`.dmg`), or Ubuntu Linux (`oscar-imager_4.6.10_{amd64,arm64}.deb` / `OSCAR-Imager-4.6.10-linux-{x86_64,aarch64}.AppImage`) — or run CLI `./bin/oscar-ctl-<os>-<arch> image` (`./oscar.sh` / `.\oscar.bat create-autoinstall-usb`) from inside an extracted release folder — to download and verify (`Ed25519` + `SHA-256`) the matching Ubuntu 26.04 / 24.04 LTS ISO and signed OSCAR archive (or choose local offline files). The GUI defaults to **Install OSCAR on This Computer**; select **Dedicated Server USB** or **Standalone Desktop Workstation USB** in Step 1 to build a bare-metal installer stick. Ships with mandatory Ed25519 `.sig` + SHA-256 verification and privilege-separated elevation. |
| **`oscar-4.6.10-ubuntu-x86_64-offline-full.zip`** *(Best all-around field choice)* | `~1.2 GB` | **Works BOTH completely offline on-site AND in a hotel room.** Includes OSCAR 4.6.10, pre-built `oscar`, `oscar-postgis`, and `nginx` Docker images (`offline-images.tar`), *plus* official Ubuntu **26.04 LTS (`resolute`)** and **24.04 LTS (`noble`)** `.deb` installers for Docker Engine, Compose v2, `chrony`, `ethtool`, `nmap`, and `arp-scan`. **Zero hotel Wi-Fi downloads needed!** |
| **`oscar-4.6.10.zip`** *(Connected release)* | `~476 MiB` | Smaller native-pruned download when you know you will run `prepare-host` and `init` over fast internet (for example, in the office or hotel room). |

Also download your site's localized operator manual PDF (**`OSCAR-4.6.10-Administrator-Operator-Manual-<lang>.pdf`**, available for all 11 languages: `en`, `es`, `fr`, `el`, `pt`, `ru`, `zh`, `hi`, `bn`, `ar`, `ur`) and **`OSCAR-4.6.10-SHA256SUMS.txt`** onto the USB stick so you have offline manuals and checksum verification on-site.

> **Captioned Video Walkthrough (`#31`, `58.5s`):** Watch **[Deploy OSCAR Locally or Build a Bare-Metal Autoinstall USB (Native 11-Language OSCAR Installer & Imager)](VIDEO_GUIDES.md#31-bare-metal-autoinstall-usb-creator)** ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/31-bare-metal-autoinstall-usb-creator.mp4) · [WebVTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/31-bare-metal-autoinstall-usb-creator.vtt)).

![OSCAR Installer & Imager (11-Language Native Local Host Installer & Bare-Metal Autoinstall USB Imager)](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/55-bare-metal-autoinstall-usb-creator.png)

### 1.3 Helpful Laptop Apps (If Administering From Your Windows/Mac Laptop)

- **SSH & Terminal:** Built into Windows 11 (**Windows Terminal** / PowerShell: `ssh oscaradmin@<IP>`) and macOS (**Terminal**).
- **Drag-and-Drop File Transfer over SSH:** **[WinSCP](https://winscp.net/eng/download.php)** (Windows) or **[Cyberduck](https://cyberduck.io/download/)** (Windows/macOS) — lets you copy Lane CSVs, TLS certificates, or backups to/from the Ubuntu server visually without typing `scp` commands.

### 1.4 Pre-Boot BIOS / UEFI Checklist (Safe Settings vs. Do Not Change)

Most x86-64 PCs and servers boot the OSCAR Autoinstall USB with zero BIOS edits. If the target machine fails to boot from USB or the Ubuntu installer reports **"No disk found"**, review these safe settings (also printed automatically on **Page 2** of the Technician Handover One-Sheet PDF and detailed in [docs/TROUBLESHOOTING_GUIDE.md](TROUBLESHOOTING_GUIDE.md)):

> [!CAUTION]
> **Do Not Change:** Never switch Boot Mode from **UEFI** to **Legacy / CSM**, never clear Secure Boot **Platform Keys (`PK`)** or enter Custom Key Mode, never clear TPM keys while an active Windows BitLocker partition is needed without a recovery key, and never alter CPU/memory voltage settings.

- **UEFI Secure Boot:** Keep **Enabled** (Ubuntu 26.04 and 24.04 LTS use a Microsoft-signed UEFI shim).
- **USB Boot & One-Time Boot Menu:** Enable USB Boot if disabled, then use the vendor Boot Menu key at power-on (**Dell / Lenovo:** `F12`, **HP:** `F9`, **ASUS:** `F8`/`Esc`, **Supermicro / Intel:** `F11`) and pick **`UEFI: <USB Drive>`**.
- **Storage Controller (ONLY if "No disk found"):** Some Dell, HP, and ASUS machines ship with **Intel VMD** or **RAID On**, which hides the internal NVMe SSD from Linux. Switch strictly to **AHCI / NVMe** (reversible), save, and reboot the USB.
- **Windows Fast Startup & BitLocker:** Shut down Windows completely (`Shift + Shut Down`) before booting USB; an existing BitLocker partition does not block a fresh wipe-and-install once the SSD is visible in AHCI/NVMe mode.
- **Wired Ethernet & External Drives:** Use wired Gigabit Ethernet for air-gapped installs and unplug any extra external backup/data drives before booting the installer USB.

---

## 2. Two-Minute Ubuntu Survival Cheat Sheet (For First-Time Linux Users)

If you have never touched an Ubuntu terminal before, these **7 commands** are all you need:

| What You Want to Do | Exact Command to Type |
| --- | --- |
| Run an administrator command (`sudo` prompts once for your Ubuntu login password; **characters do not show as stars while typing** — just type the password and press `Enter`) | `sudo bash oscar.sh status` |
| Open OSCAR's interactive text menu so you don't have to remember flags | `sudo bash oscar.sh` |
| Edit a simple text/config file (`Ctrl+O` then `Enter` saves; `Ctrl+X` exits) | `nano site-network.env` |
| See all physical network ports, MAC addresses, and which cables are plugged in | `sudo bash oscar.sh identify-nics` |
| Watch live as you plug/unplug Ethernet cables to label Port 1 vs. Port 2 | `sudo bash oscar.sh identify-nics --watch` |
| Mount and copy files from a USB thumb drive on Ubuntu Server (no desktop) | See [Section 5.2](#52-copy-the-oscar-offline-bundle-off-your-usb-stick) below (4 copy-paste lines) |
| Safely shut down the server before unplugging power in the hotel room | `sudo poweroff` |

---

## 3. Installing Ubuntu 24.04 / 26.04 LTS on Bare Metal

Use **Option 3A (Bare-Metal Autoinstall USB)** for all new production deployments — it builds a deterministic, hardened appliance automatically and avoids Ubuntu's two manual installer traps. Use **Option 3B (Interactive Manual Install)** only if you must step through Subiquity manually.

### Option 3A — Preferred Production: Declarative Zero-Touch Bare-Metal Autoinstall USB (`create-autoinstall-usb` + `oscar-wizard`)

Builds a **single-stick unattended bare-metal installer** (via native **OSCAR Installer & Imager** or `oscar-ctl image` / `create-autoinstall-usb`) for either **Ubuntu Server (`server`, default)** or **Ubuntu Desktop + Local Firefox (`desktop`, standalone single-PC workstation)** on a unified 3-partition UEFI Secure Boot GPT layout (`UBUNTU_LIVE` FAT32 + patched `grub.cfg`, `CIDATA` FAT32 with standalone staging helpers, and `OSCAR_MEDIA` exFAT). Both profiles allocate `100%` LVM capacity on the internal NVMe/SSD (never touching USB drives), bake in USB-to-NVMe stability quirks, fail-soft copy `oscar-4.6.10-ubuntu-x86_64-offline-full.zip` and seed files into `/srv/oscar/` during Subiquity (logging to `/var/log/oscar-media-stage.log` so removable-media hiccups never abort OS installation), and verify/extract the archive cleanly on first boot inside `oscar-wizard`:

1. **Launch the 11-Language Native OSCAR Installer & Imager** on **Windows 11**, **macOS**, or **Ubuntu Linux**:
   - **Windows 11:** Run **`OSCAR-Imager-4.6.10-windows-x86_64-setup.exe`** or portable **`OSCAR-Imager-4.6.10-windows-x86_64-portable.zip`** (CLI from inside an extracted release folder: `.\oscar.bat create-autoinstall-usb` or `.\bin\oscar-ctl-windows-amd64.exe image`). No admin rights are requested until you click **Build USB Drive**.
   - **macOS (Apple Silicon & Intel):** Open **`OSCAR-Imager-4.6.10-macos-universal.dmg`** and launch **OSCAR Imager** (native Touch ID / admin prompt only when writing the USB), or run CLI `sudo bash ./oscar.sh create-autoinstall-usb` / `./bin/oscar-ctl-darwin-<arch> image` from inside an extracted release folder.
   - **Ubuntu Linux:** Install **`oscar-imager_4.6.10_amd64.deb`** / **`oscar-imager_4.6.10_arm64.deb`** or run **`OSCAR-Imager-4.6.10-linux-x86_64.AppImage`** / **`OSCAR-Imager-4.6.10-linux-aarch64.AppImage`** (CLI from inside an extracted release folder: `sudo bash ./oscar.sh create-autoinstall-usb` or `./bin/oscar-ctl-linux-<arch> image`).
   - **Select Your Language & Setup Path:** Switch between all **11 languages** anytime in the top-right selector. The GUI defaults to **Install OSCAR on This Computer** (local WSL 2 / macOS Lima / Ubuntu install or upgrade); select **Dedicated Server USB (`server`)** or **Standalone Desktop Workstation USB (`desktop`)** in Step 1 to build a bare-metal installer USB (headless CLI `image` defaults to `--profile server`). Connected builder PCs automatically download and verify (`Ed25519` + `SHA-256`) the official Ubuntu 26.04 / 24.04 LTS ISO and signed OSCAR offline bundle into a reusable local cache; expand **"Use local files instead (Offline / Custom)"** if staging air-gapped.
   - **Configure Target Language, Credentials & Optional Hardening:** Choose the target machine's initial language, keyboard layout, and timezone (independent of the builder's language — technicians on site can also switch languages live anytime via `[L]` on the Server Console / `oscar-wizard` or inside the offline Handover Guide HTML). Set a strong Linux admin password, initial OSCAR web `admin` password (`14+` chars, PBKDF2-hashed in memory), optional `lanes.csv` / `config.json`, optional static site IP, and keep **Auto-Initialize OSCAR on First Boot** enabled. For production security hardening, enable **LUKS2 Full-Disk Encryption** (optionally binding TPM 2.0 `PCR 0+7` after first boot via `sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7 /dev/nvme0n1p3`), require sudo passwords, and inject SSH keys (`--ssh-keys-only`).
   - **Offline 11-Language Interactive Handover Guide HTML & Technician One-Sheet PDF:** The builder automatically places a zero-secret **11-language Interactive Handover Guide (`OSCAR-Handover-Guide.html`)** onto the USB drive (so an installer in another country can open it offline and switch to their own language) and writes both a confidential local HTML copy and printable Letter **Technician Handover One-Sheet PDF** (`0600` / user-only ACL — **never** written with secrets to USB) onto your builder workstation.
2. **Boot the Target Machine Offline (2-Step Safe-Default GRUB Confirmation):** Follow the visual BIOS / UEFI boot instructions in the Handover Guide (or Page 2 of the One-Sheet PDF). Insert the USB drive and pick **`UEFI: <USB Drive>`** from the one-time boot menu (`F9`/`F11`/`F12`). By default, the signed UEFI Secure Boot GRUB menu highlights **`Cancel - Boot Existing OS (Safe Default)`** (30-second countdown, exiting cleanly back to the internal OS so an accidental reboot with the stick plugged in can never wipe a drive). To begin installation, select **`INSTALL OSCAR (ERASES Internal NVMe/SSD) ->`** and confirm **`CONFIRM: ERASE Internal NVMe/SSD & Install OSCAR`** (scripted CI/bench workflows can opt into immediate 5-second boot via CLI `--unattended`), wait ~4–6 minutes with zero prompts, remove the USB stick when prompted, and press `Enter`. If a BIOS setting (such as **Intel VMD**) prevents installation, the installer automatically saves a redacted diagnostic archive (`oscar-install-failure-<timestamp>.zip`) directly onto the USB drive and displays plain-language recovery steps.
3. **Zero-Touch First Boot, Headless Appliance Console & Workstation Handoff:**
   - **Dedicated Server (`server`):** On first boot, the local monitor (`tty1`) displays the **OSCAR Headless Appliance Console** showing live 1/4–4/4 provisioning progress. Once ready, it displays the exact `https://<IP>/` address, a scannable **QR code**, live container health, **`[L]`** to switch console/keyboard language live (no login required), and PAM-authenticated admin actions (`[1]` Network, `[2]` Diagnostics/Support ZIP, `[3]` `oscar-wizard`, `[4]` Shell).
   - **Standalone Desktop (`desktop`):** Sign in as `oscaradmin` (if auto-init was skipped, double-click **`OSCAR-First-Boot-Setup`** or run `sudo oscar-wizard`), then sign out and sign operators in as non-privileged `oscarop` (no `sudo` or `docker` access). Double-click **`OSCAR Console`** on the Desktop — Firefox opens `https://<hostname>/` with OSCAR's TLS certificate trusted automatically and GNOME AC sleep disabled.
   - **Disaster Recovery / Restores (`sudo oscar-wizard`):** Launch `sudo oscar-wizard` anytime (with `[L]` live 11-language switching) to restore from an attached `OSCAR_BACKUP` USB NVMe drive (with optional **Safe Bench / DR Clone Isolation**), restore a Single-Snapshot Backup, import `lanes.csv`/`config.json`/`.pmtiles`, or run a clean init.

> **Hardware Power Tip When Restoring from `1–4 TB` M.2 NVMe USB Enclosures on Laptops:** High-capacity M.2 PCIe NVMe SSDs in USB 3.2 bridge enclosures draw **`6–8 W` (`1.1–1.6 A`)** at spin-up. Standard laptop USB-A ports (`4.5 W`) or shared dual Thunderbolt/USB-C ports that already have a USB-C Ethernet dongle plugged in first can brown out the drive (`state=not attached` / enclosure LED off). Connect `1–4 TB` NVMe backup enclosures through a **mains-powered USB 3.2 Gen 2 hub/dock** (or plug the NVMe enclosure into a dedicated `15 W` USB-C port *before* plugging in low-power USB Ethernet adapters).

### Option 3B — Interactive Manual Bare-Metal Install (Fallback)

> **CRITICAL — Avoid These Two Manual Ubuntu Installer Traps:**
> 1. **Trap #1 (The `100 GiB` Disk Cap):** On *Guided storage configuration*, Ubuntu Server defaults to allocating **only `100 GB`** to `ubuntu-lv` even on `2–4 TB` NVMe SSDs. Expand `ubuntu-lv` to full size during install **or** run `sudo bash oscar.sh prepare-host --expand-lvm` afterward.
> 2. **Trap #2 (The `docker` Snap Checkbox):** On **Featured Server Snaps**, **DO NOT CHECK `docker`!** Leave all snaps unchecked — Snap Docker breaks bind mounts; `prepare-host` installs official Docker Engine (`docker-ce`).

1. Plug your Ventoy/Rufus USB stick, monitor, and keyboard into the server, power on, and press the boot-menu key (`F12` on Dell/Lenovo, `F11` on Supermicro/ASRock, `F7` on Intel/ASUS NUC, `F9` on HP).
2. Select your **UEFI USB drive** -> **Boot in normal mode** -> **Try or Install Ubuntu Server**.
3. Step through the screens:
   - **Language / Keyboard / Install type:** `English` / `US` / `Ubuntu Server`.
   - **Network connections:** Plug in hotel Ethernet/Wi-Fi (or select **Continue without network** on offline sites).
   - **Proxy / Mirror:** Leave blank / default (`Done`).
   - **Guided storage configuration:** Keep `[X] Use an entire disk` and `[X] Set up this disk as an LVM group`, expand `ubuntu-lv` to full free size (or run `prepare-host --expand-lvm` later).
   - **Profile setup:** Server name `oscar-host`, username `oscaradmin`, strong password.
   - **Ubuntu Pro:** Skip (`Continue`).
   - **SSH Setup:** Check **`[X] Install OpenSSH server`**.
   - **Featured Server Snaps:** **Leave EVERYTHING UNCHECKED (do NOT check `docker`)!**
4. Wait ~3 minutes -> **Reboot Now** -> remove the USB stick and press `Enter`.

---

## 4. Scenario A — Hotel-Room / Off-Site Staging (DHCP/Wi-Fi Now → Static IP On-Site Later)

This is the recommended workflow whenever you receive the server hardware and the **site network schematic** before arriving at the portal.

### Step A1 — Connect to Hotel Internet & Extract OSCAR

Log into Ubuntu (`oscaradmin`) and create the `/srv/oscar` directory:

```bash
sudo mkdir -p /srv/oscar
sudo chown "$USER:$USER" /srv/oscar
cd /srv/oscar
```

Copy `oscar-4.6.10-ubuntu-x86_64-offline-full.zip` (or `oscar-4.6.10.zip` if downloading over hotel Wi-Fi) into `/srv/oscar` and extract it:

```bash
unzip oscar-4.6.10-ubuntu-x86_64-offline-full.zip
cd oscar-4.6.10-ubuntu-x86_64-offline-full
# (Or if using the connected zip: unzip oscar-4.6.10.zip && cd oscar-4.6.10)
```

### Step A2 — Run `prepare-host` (Installs Docker, Expands Disk, Disables Sleep & 2 AM Reboots)

```bash
sudo bash oscar.sh prepare-host --expand-lvm --configure-ufw
```

What this single command configures automatically:
- Installs official **Docker Engine + Docker Compose v2** (`docker-ce`, using bundled `.deb`s automatically if you extracted `offline-full`, or official APT over hotel internet if you extracted `oscar-4.6.10.zip`).
- Expands Ubuntu's `100 GiB` LVM root volume (`--expand-lvm`) so 100% of your NVMe SSD is available.
- Configures `/etc/docker/daemon.json` log rotation (`50m` × `5`), masks `sleep`/`suspend`/`hibernate`/lid-close, disables `unattended-upgrades` automatic reboots, tunes RTSP/PostgreSQL kernel socket buffers (`/etc/sysctl.d/90-oscar.conf`), bounds boot network wait to `10s` so offline sites never stall at boot, configures `chrony` offline clock stability, and opens `22/tcp`, `80/tcp`, and `443/tcp` in `ufw`.
- Companion `sudo bash oscar.sh host-check` verifies LVM capacity, Docker health, `gateway-tls-cert` expiration (`<= 30 d` WARN, `<= 7 d` / expired FAIL), `postgres-xid-headroom` (`age(datfrozenxid)`), and network address stability, while `compose.yaml` pairs `shm_size: 256m` on `oscar-postgres-1` with G1GC concurrent periodic idle-heap uncommit (`-XX:G1PeriodicGCInterval=300000`) for sustained multi-year headroom.

### Step A2b — Optional Bench / Headless Wi-Fi (`configure-wifi`)

Wired Ethernet is always preferred for production RPM/camera traffic. If you are staging a headless mini-PC where Ethernet is not yet available (or pulling OS updates on a bench), you can either pre-stage optional WPA2/WPA3-Personal Wi-Fi in Step 3 of the Guided USB Creator (leaving it blank on shared USB drives — WPA2 stores only a 64-hex PBKDF2 key, applied and scrubbed automatically on first boot) or configure/disable Wi-Fi interactively anytime via `[W]` on the Headless Appliance Console or:

```bash
sudo bash oscar.sh configure-wifi           # interactive scan + WPA2/WPA3-Personal setup
sudo bash oscar.sh configure-wifi --status  # inspect active Wi-Fi interface and IP
sudo bash oscar.sh configure-wifi --disable # remove /etc/netplan/95-oscar-wifi.yaml before site handoff
```

OSCAR writes `/etc/netplan/95-oscar-wifi.yaml` (`chmod 0600`) with `optional: true` and `route-metric: 600` so wired Ethernet (`metric 100`) always wins whenever plugged in and air-gapped boots never hang.

### Step A3 — Physically Identify & Label the Server's Ethernet Ports (`identify-nics`)

Mini-PCs and 1U servers often have 2 or 4 RJ45 ports whose Linux names (`enp1s0`, `enp2s0`, `eno1`, `eno2`) do not match the numbers printed on the chassis. Run:

```bash
sudo bash oscar.sh identify-nics --watch
```

Plug a short patch cable (or your laptop's Ethernet port) into **Port 1**, watch the terminal print `>>> enp1s0 changed to PLUGGED_IN <<<`, and put a piece of label tape on that physical jack (`enp1s0 — SITE LAN`). Repeat for **Port 2** (`enp2s0 — SENSORS`), then press `Ctrl+C`.

### Step A4 — Pre-Stage the Site Static IPs *Without* Losing Hotel Internet (`stage-site-network`)

Run the interactive staging wizard:

```bash
sudo bash oscar.sh stage-site-network
```

*(Or fill out `cp ubuntu/site-network.example.env site-network.env && nano site-network.env` from your site schematic and run `sudo bash oscar.sh stage-site-network --config site-network.env`.)*

- Enter your on-site **Primary / Operator LAN port** (e.g. `enp1s0`), **Static IP** (accepts either `198.51.100.10/24` *or* `198.51.100.10` + subnet mask `255.255.255.0`), and **Gateway / DNS** (press `Enter` to leave blank if the site is an isolated offline switch with no router!).
- If your server has a **2nd Ethernet port for RPMs & Cameras**, answer `y` and enter e.g. `enp2s0` and `203.0.113.10/24` (OSCAR automatically sets `optional: true` and **omits** any gateway on the sensor port so sensor traffic never hijacks default routing).
- **Your hotel Wi-Fi / DHCP stays 100% connected!** OSCAR validates the YAML with `netplan generate` and stages it safely in `/etc/oscar/staged-netplan/90-oscar-site.yaml` for on-site activation.

### Step A5 — Initialize OSCAR & Pre-Configure Lanes and Users in the Hotel Room

Now run `init`:

```bash
sudo bash oscar.sh init
```

- Because you ran `stage-site-network` first, `oscar.sh init` **automatically embeds BOTH your current hotel IP and your staged future on-site static IPs** into `tls/server.crt`!
- Open `https://<HOTEL_OR_LOCALHOST_IP>/` in your browser, sign in with your administrator password, and complete all configuration in the comfort of the hotel room:
  1. **Users & Access (`/users`):** Create operator accounts or run **Bulk Enroll (CSV)**.
  2. **Unified Admin Console (`/admin/`) / Lane CSV Import:** Add all RPM lanes and RTSP camera IPs from your site schematic. *(It is completely normal for lanes to show disconnected/red while in the hotel room — OSCAR persists every lane driver and automatically connects as soon as the physical sensors are reachable on-site!)*
- Verify everything is saved (`sudo bash oscar.sh status`), then power down cleanly for transport to the site:

```bash
sudo poweroff
```

### Step A6 — On-Site Arrival Cutover (Takes Under 60 Seconds, Zero Internet Needed!)

When you arrive at the site:
1. Rack/place the server, plug the site Ethernet cables into your labeled ports (`SITE LAN` and `SENSORS`), and power on the machine.
   - Because `docker.service` is enabled and OSCAR uses `restart: unless-stopped`, **OSCAR starts automatically on power-up**!
2. Log in at the server keyboard/monitor (or via hotel/laptop link) and activate your staged static IP plan with **one command**:

```bash
cd /srv/oscar/oscar-4.6.10-ubuntu-x86_64-offline-full   # (or /srv/oscar/oscar-4.6.10)
sudo bash oscar.sh apply-site-network
```

`apply-site-network` automatically:
1. Backs up your previous DHCP Netplan files to `/etc/oscar/netplan-backups/<timestamp>/` (so `sudo bash oscar.sh rollback-network` can undo it in 2 seconds if needed),
2. Switches the NICs from dynamic DHCP to your exact static site IPs (`dhcp4: false`, `optional: true` — works on 100% offline switches with **no DHCP and no router**),
3. Prints live `PLUGGED_IN` / `unplugged` cable verification so you immediately see if a patch cord is loose,
4. Refreshes `tls/server.crt` SANs (`refresh-tls`) if any IP changed and verifies `gateway`, `oscar`, and `postgres` are all **`Up (healthy)`**!

---

## 5. Scenario B — Bare-Metal From Scratch On-Site With Zero Internet & Zero DHCP

When you must build a blank machine inside an air-gapped facility with **no internet and no DHCP**:

### 5.1 Install Ubuntu 24.04 Offline From Your USB Drive

Follow **[Option 3B — Interactive Manual Bare-Metal Install](#option-3b--interactive-manual-bare-metal-install-fallback)** above (or build a zero-touch stick via **[Option 3A](#option-3a--preferred-production-declarative-zero-touch-bare-metal-autoinstall-usb-create-autoinstall-usb--oscar-wizard)**):
- On the **Network connections** installer screen, select **Continue without network** (do not wait for DHCP).
- Remember: check **`[X] Install OpenSSH server`** and leave **Featured Server Snaps completely unchecked**.
- Reboot into your fresh Ubuntu system and log in as `oscaradmin`.

### 5.2 Copy the OSCAR Offline Bundle Off Your USB Stick

Plug in the USB stick containing **`oscar-4.6.10-ubuntu-x86_64-offline-full.zip`** and run these 4 commands to mount the USB drive and extract the bundle:

```bash
# 1. List attached disks/USB partitions (look for TYPE="part" on a removable USB drive, e.g. sdb1 or sdc1):
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS

# 2. Mount the USB partition (replace /dev/sdb1 below with your USB partition from lsblk):
sudo mkdir -p /mnt/usb /srv/oscar
sudo mount -o ro /dev/sdb1 /mnt/usb

# 3. Copy and extract the offline bundle onto the server's internal NVMe SSD:
sudo chown "$USER:$USER" /srv/oscar
unzip /mnt/usb/oscar-4.6.10-ubuntu-x86_64-offline-full.zip -d /srv/oscar
sudo umount /mnt/usb

# 4. Enter the extracted release directory and verify every SHA-256 checksum offline:
cd /srv/oscar/oscar-4.6.10-ubuntu-x86_64-offline-full
sudo bash verify-bundle.sh
```

### 5.3 Install Docker & Tune Ubuntu 100% Offline, Configure Static NICs, and Initialize OSCAR

```bash
# 1. Install bundled Docker Engine .debs + chrony + nmap + ethtool + expand 100 GiB LVM (zero internet):
sudo bash oscar.sh prepare-host --offline --expand-lvm --configure-ufw

# 2. Identify physical NIC ports by plugging in cables one at a time:
sudo bash oscar.sh identify-nics --watch

# 3. Configure and activate your on-site static IPv4 addresses (no DHCP required):
sudo bash oscar.sh stage-site-network
sudo bash oscar.sh apply-site-network

# 4. Initialize OSCAR from the bundled offline-images.tar (zero internet):
sudo bash oscar.sh init
```

OSCAR loads `oscar:4.6.10`, `oscar-postgis:4.6.10`, and `nginx/nginx-unprivileged:1.30.8-alpine` directly from `offline-images.tar`, generates your TLS certificate covering the static NIC IPs, initializes PostgreSQL 19.0 + PostGIS 3.7.0 (`PGDATA=/var/lib/postgresql/19/docker`, `data_checksums=on`), and starts all services cleanly offline.

---

## 6. Scenario C — When RPM or Camera IP Addresses Are Unknown On-Site

Sometimes you arrive on-site and the camera installer or site electrician did not leave an IP sheet — or cameras/RPMs are sitting on an isolated PoE switch with **no DHCP server**.

### 6.1 Scan the Attached Sensor Subnet (`discover-devices`)

If your sensor NIC (`enp2s0`) already has its static IP (for example `203.0.113.10/24`), scan that wire directly:

```bash
sudo bash oscar.sh discover-devices --interface enp2s0
```

OSCAR scans the subnet via ARP + TCP port probes and prints a table classifying every live device (and saves `/tmp/oscar-discovered-devices.csv`):
- **`554` / `8554` open:** `Likely IP Camera (RTSP)`
- **`10001` / `2101` / `4001` / `4002` / `502` open:** `Likely RPM / Serial-Ethernet Controller` (Moxa NPort, Lantronix, Rapiscan, Aspect)
- **`80` / `443` / `8000` / `8080` open:** `Web-Managed Device / Camera / Switch`

### 6.2 Probe Common Factory-Default Subnets on a No-DHCP Switch (`--temp-ip`)

If `discover-devices` finds `0` devices on your planned subnet, unconfigured cameras or serial adapters may still be sitting on their **vendor factory-default static subnet** (check the camera or serial-adapter datasheet — for example, a separate `/24` management subnet such as `192.0.2.0/24` or `198.51.100.0/24`).

Use `--temp-ip` to temporarily attach a non-disruptive probe address on the device's factory subnet during the scan (OSCAR automatically removes the temporary IP as soon as the scan finishes!):

```bash
sudo bash oscar.sh discover-devices --interface enp2s0 --temp-ip 192.0.2.250/24
sudo bash oscar.sh discover-devices --interface enp2s0 --temp-ip 198.51.100.250/24
sudo bash oscar.sh discover-devices --interface enp2s0 --temp-ip 203.0.113.250/24
```

### 6.3 Verify a Discovered RTSP Stream Before Adding to a Lane

Once you find a camera IP (e.g. `203.0.113.51`), you can test its RTSP URL right from the Ubuntu server using `ffprobe` inside the running `oscar` container:

```bash
sudo docker exec oscar-oscar-1 ffprobe -v error -rtsp_transport tcp \
  -show_entries stream=codec_name,width,height,r_frame_rate \
  -of default=noprint_wrappers=1 \
  "rtsp://USER:PASSWORD@203.0.113.51:554/Streaming/Channels/101"
```

Confirm the output shows `codec_name=h264` (recommended `1280x720` or `1920x1080` @ `15/1` fps), then enter that IP/URL in **Admin Console (`/admin/` → Lanes & CSV)** and click **Save & Apply**!

---

## 7. Declarative Templates & Emergency Recovery Reference

All declarative templates are packaged in [`ubuntu/`](../dist/release/ubuntu/README.md) inside every release archive:

| Template / Command | Purpose |
| --- | --- |
| [`ubuntu/site-network.example.env`](../dist/release/ubuntu/site-network.example.env) | Simple `KEY=VALUE` worksheet for `sudo bash oscar.sh stage-site-network --config site-network.env`. |
| [`ubuntu/netplan/01-single-nic-static.yaml.example`](../dist/release/ubuntu/netplan/01-single-nic-static.yaml.example) | Single-NIC static IPv4 Netplan v2 YAML (`optional: true`). |
| [`ubuntu/netplan/02-dual-nic-operator-and-sensor-vlan.yaml.example`](../dist/release/ubuntu/netplan/02-dual-nic-operator-and-sensor-vlan.yaml.example) | Dual-NIC Operator LAN + Isolated Sensor VLAN Netplan v2 YAML (no gateway on sensor NIC). |
| [`ubuntu/autoinstall/user-data.yaml`](../dist/release/ubuntu/autoinstall/user-data.yaml) | Bare-metal zero-touch Ubuntu Server 24.04 `cloud-init` installer config (`CIDATA`). |
| [`ubuntu/ansible-site-hosts.yml`](../dist/release/ubuntu/ansible-site-hosts.yml) | Single-file Ansible playbook for remote multi-host hotel/site staging over SSH. |
| `sudo bash oscar.sh host-check` | Runs 12 automated readiness checks (`--json` and `--strict` supported). |
| `sudo bash oscar.sh refresh-tls --tls-san <NEW_IP>` | Re-issues `tls/server.crt` + reloads `gateway` in 3 seconds if the site changes your server IP after arrival. |
| `sudo bash oscar.sh rollback-network` | Immediately restores your pre-cutover DHCP `/etc/netplan` backup if a static IP had a typo. |
| `sudo bash oscar.sh support-bundle` | Exports a redacted `.zip` diagnostic bundle from the terminal even if the browser UI is unreachable. |

---

## 8. Routine Host OS Patching & Major Ubuntu LTS Upgrades

### Browser-Managed vs. CLI-Only Maintenance Matrix

Once OSCAR is initialized on Ubuntu Server, day-to-day administration is handled in OSCAR Viewer through detached host agents (zero `docker.sock` inside any container), while bootstrap, destructive, network-cutover, and host OS operations intentionally remain CLI-only:

| Maintenance Area | Browser-Managed (`OSCAR Viewer`) | Host CLI-Only (`sudo bash oscar.sh` / Ubuntu Shell) |
| --- | --- | --- |
| **Lanes, Cameras, Users, SOP & Extensions** | Unified `/admin`, `/users`, `/extensions` (lane/RPM/camera setup, CSV import/export, Passkeys/RBAC, Vehicle OCR, Cargo UFF, WebRelay, EML, 4-level Site Reference). | Break-glass admin recovery (`sudo bash oscar.sh reset-admin-password`). |
| **OSCAR Releases & Updates** | **Users & Access -> System Update** (Ed25519 signature verification, queued wait-for-backup with live **Cancel Wait**, automatic rollback). | Initial `init`, manual offline sibling `upgrade`, or explicit `--allow-unsigned` lab overrides. |
| **Host Health, Logs, TLS SANs, UPS & Archive Holds** | **Status of Health -> Infrastructure** (`/health?tab=infrastructure`: `host-check`, telemetry snapshots, redacted logs, Root CA `.crt` download, TLS SAN refresh, UPS config/dry-run, archive verify & legal holds, Sensor-LAN scan, Hub enrollment, CAS RPM Proxy). | `prepare-host --expand-lvm --configure-ufw`, SSH/UFW firewall hardening, and destructive `archive purge`. |
| **Backups & Disaster Recovery** | **USB Backups (`/usb-backups`)** (drive status, incremental sync, safe eject, backup verification). | Full restore (`sudo bash oscar.sh restore ...` / `sudo bash oscar.sh usb-backup restore ... --confirm RESTORE`). |
| **Training Sandbox (`:8444`) & Diagnostics** | Start/extend/reset/stop `:8444` Training Sandbox and download Support Bundles in `/health`. | Terminal fallback `sudo bash oscar.sh support-bundle` and Multi-Tenant Academy management (`sudo bash oscar.sh academy ...`). |
| **Networking, OS & Docker Patching** | View interface status, read-only Sensor-LAN discovery, `/boot` & OS patch telemetry, **Check OS Updates**, **Export Air-Gapped Manifest**, and confirmed **Apply OS Updates** (with optional controlled reboot and TPM2/LUKS2 recovery-key check) in `/health?tab=infrastructure`. | `identify-nics`, `stage/apply/rollback-network`, `oscar.sh os-patch build-bundle` & `--bundle <ZIP>` air-gapped patching, Docker major-version jumps (`--include-docker-major`), LUKS2/TPM2 recovery, and clean Ubuntu LTS reinstalls (`24.04 -> 26.04`). |


![Ubuntu Host OS & Docker Security Patching inside the Zero-SSH Host Administration Console showing /boot free space, pending security updates, Docker package holds, LTS EOL, Check OS Updates, Export Air-Gapped Manifest, Apply OS Updates, and Redacted Container Logs](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/75-ubuntu-os-docker-security-patching.png)

OSCAR's in-app System Update upgrades OSCAR containers, while **`oscar.sh os-patch`** (CLI, `/health?tab=infrastructure` browser controls, and the PAM-authenticated `tty1` Appliance Console `[P]` option) orchestrates safe, SCADA-hardened Ubuntu kernel, security library, and Docker CE patching on a planned maintenance schedule:

1. **Connected Ubuntu 24.04 / 26.04 LTS security & Docker CE patching:**
   - **Browser (Zero-SSH):** Open **Status of Health -> Infrastructure (`/health?tab=infrastructure`)**, expand **Host Readiness & Logs**, click **Check OS Updates**, review pending Ubuntu security and same-major Docker CE updates, optionally select **Perform controlled reboot if `/var/run/reboot-required` is set**, and click **Apply OS Updates** (requires typing `PATCH`; refuses to run on UPS battery power).
   - **CLI / `tty1` Console:**
     ```bash
     # 1. Inspect pending Ubuntu security, kernel, bootloader, and held Docker CE updates
     sudo bash oscar.sh os-patch check --refresh-apt

     # 2. Stop OSCAR cleanly (PostgreSQL CHECKPOINT), patch OS + same-major Docker CE,
     #    restore Docker apt-mark holds automatically, protect /boot kernels, and reboot if required
     sudo bash oscar.sh os-patch apply --reboot
     ```
   - **Built-in 10-year SCADA guards:**
     - Refuses to start while running on **UPS battery power** (`/run/oscar-ups/status.json`).
     - Verifies `>= 350 MiB` free on `/boot` and `>= 2 GiB` free on `/`, safely pruning obsolete kernels strictly beyond the running kernel plus one fallback kernel so `/boot` never fills up over 10 years.
     - Separates same-major Docker CE security patches (included by default and unconditionally re-held in an `EXIT` trap) from Docker major-version jumps (kept held unless `--include-docker-major` is explicitly passed).
     - Runs an automatic post-reboot verifier (`oscar-post-patch-verify.service`) that confirms all 3 containers reach `healthy`, `/login` returns HTTP `200`, and refreshes `/health` telemetry automatically.
     - Keep unattended automatic reboots disabled on 24/7 operational portals so kernel updates never interrupt live vehicle screening unexpectedly. On standalone Ubuntu Desktop installs, GNOME `update-notifier` popups are silenced for the non-admin `oscarop` user so screening and Training Sandbox operators are never interrupted.
2. **Air-gapped (Mode 1) Ubuntu security patching (zero `[trusted=yes]` shortcuts):**
   - **Step 1 (Air-gapped portal):** Click **Export Air-Gapped Manifest** in `/health?tab=infrastructure` or run `sudo bash oscar.sh os-patch export-manifest` to save a tiny `~80 KiB` zero-secret `dpkg` status manifest (`oscar-os-manifest-*.json.gz`) to a USB stick.
   - **Step 2 (Any internet-connected Ubuntu or Docker host):** Build a self-contained delta patch ZIP against official Ubuntu and Docker CE repositories:
     ```bash
     bash oscar.sh os-patch build-bundle \
       --manifest /path/to/oscar-os-manifest-*.json.gz \
       --output oscar-ubuntu-os-patch-bundle.zip
     ```
   - **Step 3 (Air-gapped portal):** Carry the ZIP onto the portal and apply completely offline:
     ```bash
     sudo bash oscar.sh os-patch apply --bundle /path/to/oscar-ubuntu-os-patch-bundle.zip --reboot
     ```
     Before stopping OSCAR or touching `dpkg`, OSCAR verifies the complete cryptographic chain completely offline (`gpgv` against `/usr/share/keyrings/ubuntu-archive-keyring.gpg` and `/etc/apt/keyrings/docker.asc` -> signed `InRelease` -> `Packages` SHA-256 -> 100% of `.deb` SHA-256 checksums) and rejects any tampered or untrusted package.
   - `/health?tab=infrastructure` and `oscar.sh host-check` also track local APT cache age and last-patched age (`>= 90` days reminder) plus Ubuntu LTS standard-support EOL countdowns (`24.04`: `2029-05-31`, `26.04`: `2031-04-30`) so offline portals never display a false "Up to date" status for years.
3. **TPM2 / LUKS2 bootloader & firmware protection:** When LUKS2 full-disk encryption with TPM2 auto-unlock is detected and bootloader/Secure-Boot updates (`shim-signed`, `grub-efi*`, `fwupd`, `mokutil`, `secureboot-db`) are queued, `os-patch apply --reboot` and the browser UI **block reboot** until the administrator confirms the printed LUKS2 recovery passphrase is physically on hand at the server console (`--ack-tpm2-recovery-key`).
4. **Major Ubuntu LTS upgrades (`24.04 LTS -> 26.04 LTS`):** Avoid in-place `do-release-upgrade` on operational portals. Instead, run `sudo bash oscar.sh usb-backup sync && sudo bash oscar.sh usb-backup verify`, perform a clean Ubuntu 26.04 LTS installation using the OSCAR Autoinstall USB, and restore full state and archives with `sudo bash oscar.sh usb-backup restore --from <USB_MOUNT> --backup-key <KEY_FILE> --confirm RESTORE` (see [`CONTINUAL_AND_USB_BACKUP_GUIDE.md`](CONTINUAL_AND_USB_BACKUP_GUIDE.md) and [`../dist/release/DEPLOYMENT.md`](../dist/release/DEPLOYMENT.md#host-operating-system-patching--major-os-upgrades)).
