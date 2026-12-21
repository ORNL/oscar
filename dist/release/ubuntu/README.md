# OSCAR 11-Language Installer & Ubuntu 26.04 / 24.04 LTS Bare-Metal Autoinstall Assets

**Ubuntu 26.04 LTS (recommended) / 24.04 LTS Bare-Metal Autoinstall USB** is the **preferred production deployment method** for OSCAR. Download the native **OSCAR Installer & Imager** app (`.exe` for Windows 11, `.dmg` for macOS Apple Silicon & Intel, `.deb` / `.AppImage` for Ubuntu Linux) — or use the bundled static **`oscar-ctl image`** (`oscar.sh create-autoinstall-usb` / `oscar.bat create-autoinstall-usb`) CLI. The native **11-language Installer & Imager** (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar` RTL, `bn`, `pt`, `ru`, `ur` RTL) automatically downloads and cryptographically verifies (`Ed25519` + `SHA-256`) the official Ubuntu LTS ISO and signed OSCAR release, or lets you pick local offline files.

All three host platforms build the exact same 3-partition UEFI Secure Boot GPT USB (`UBUNTU_LIVE` FAT32 with patched `grub.cfg`, `CIDATA` FAT32 with standalone staging helpers + 11 locale catalogs, and `OSCAR_MEDIA` exFAT). Target machines boot offline into a hardened appliance with Docker CE, UFW firewall, 100% LVM storage, optional LUKS2/SSH hardening, native UPS readiness, fail-soft offline staging, RFC 5280 2-tier Local Site Root CA TLS, a live **Headless Appliance Console** (`tty1` QR code + `[L]` live language/keyboard switch), self-healing USB failure diagnostics (`oscar-install-failure-<timestamp>.zip`), an **11-language Interactive Handover Guide HTML**, and a printable Technician Handover One-Sheet PDF.

For the full step-by-step field manual, read [UBUNTU_FIELD_SETUP_GUIDE.md](../../../docs/UBUNTU_FIELD_SETUP_GUIDE.md).

## Three Guided Setup Paths

| Path / Profile | Target Media | Best For & Key Behavior |
| --- | --- | --- |
| **Dedicated Server USB (`server`, Default — Preferred Production)** | `ubuntu-26.04.x-live-server-amd64.iso` *(recommended)* or `24.04.x` LTS | Dedicated production portals accessed from separate client browser workstations or tablets over HTTPS. Lowest CPU and RAM overhead (`ubuntu-server`, `networkd`), with a live `tty1` **Headless Appliance Console** displaying provisioning progress, HTTPS URL, scannable QR code, live health, `[L]` language/keyboard switching, and PAM-authenticated admin actions. |
| **Standalone Desktop Workstation USB (`desktop`)** | `ubuntu-26.04.x-desktop-amd64.iso` *(recommended)* or `24.04.x` Desktop LTS | Single-PC sites needing a local browser on the same machine (`ubuntu-desktop-minimal`, `NetworkManager`). Creates a non-`sudo`/non-`docker` local operator user (`oscarop`), installs pre-trusted 1-click **OSCAR First-Boot Setup** and **OSCAR Console** desktop launchers, enforces GNOME AC no-sleep policy, and configures automatic local Firefox Snap TLS trust (`/etc/firefox/policies/policies.json`) and language matching. |
| **Install OSCAR on This Computer (`local`)** | Signed `oscar-*.zip` (auto-downloaded & verified) | Installs and initializes OSCAR directly onto your current Windows 11 (WSL 2), macOS (Apple `vz` / Lima VM), or Ubuntu computer without creating a USB drive. |

## Quick Start (Native OSCAR Installer & Imager)

1. Download the native **OSCAR Installer & Imager** from [GitHub Releases](https://github.com/ORNL/oscar/releases):
   - **Windows 11:** **`OSCAR-Imager-*-windows-x86_64.exe`**
   - **macOS (Apple Silicon & Intel):** **`OSCAR-Imager-*-macos-universal.dmg`**
   - **Ubuntu Linux:** **`OSCAR-Imager-*-linux-amd64.deb`** or **`.AppImage`**
2. For USB installs, plug in a **16+ GiB external USB flash drive or USB SSD** (internal OS drives and `OSCAR_BACKUP` drives are automatically hidden and protected; drives `> 512 GB` display a large-drive caution badge).
3. Launch **OSCAR Installer & Imager** (privilege-separated — no admin rights are requested until the final USB write or local install step), pick your language at the top right, choose **Dedicated Server USB**, **Desktop Workstation USB**, or **Install on This Computer**, configure site settings, and click **Build USB Drive**. *(Expand **"Use local files instead (Offline / Custom)"** if staging strictly air-gapped without internet access.)*

### Headless / Scripted CLI Mode (`oscar-ctl image` / `create-autoinstall-usb`)

- **Windows 11 CLI:** `.\oscar.bat create-autoinstall-usb --profile server|desktop --iso C:\path\to\ubuntu.iso --offline-bundle C:\path\to\oscar-offline-full.zip --device 2 --hostname oscar-host --username oscaradmin --password-file ... --target-lang en --keyboard us --timezone UTC --oscar-admin-password-file ... --auto-init-oscar --confirm ERASE-USB` (PowerShell `-PascalCase` flags are also accepted automatically).
- **Ubuntu / macOS CLI:** `sudo bash oscar.sh create-autoinstall-usb --profile server|desktop --iso /path/to/ubuntu.iso --offline-bundle /path/to/oscar-offline-full.zip --device /dev/sdX --hostname oscar-host --username oscaradmin --password-file ... --target-lang en --keyboard us --timezone UTC --oscar-admin-password-file ... --auto-init-oscar --confirm ERASE-USB` (on macOS, pass `--device /dev/diskN` from `diskutil list external`).

### Turnkey Pre-Configuration, Independent Language Switching & Zero Plaintext Secrets on USB

- **Zero Plaintext Passwords on USB:** Linux passwords use salted SHA-512 `$6$` hashes and initial OSCAR Web `admin` passwords (`14+` chars) use PBKDF2-SHA256 (`# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:...`) computed in memory before writing to `OSCAR_MEDIA/seed/`.
- **Optional Wi-Fi Staging (Bench / Headless Setup):** Expand the optional **Site Kit & Advanced Options** drawer in Step 3 (or pass `--wifi-ssid` / `-WifiSsid`) to pre-stage a WPA2/WPA3-Personal Wi-Fi connection (`OSCAR_MEDIA/seed/wifi.env`) for headless mini-PC bring-up without Ethernet. Leave blank for shared/reusable USB drives. Default WPA2-Personal mode writes only a 64-hex PBKDF2-HMAC-SHA1 key (never your plaintext password), applies on first boot after `prepare-host --offline` installs `wpasupplicant` with `optional: true` and `route-metric: 600` (wired Ethernet always stays primary), and immediately scrubs `/srv/oscar/seed/wifi.env`. On machines with a Wi-Fi NIC, you can also configure or disable Wi-Fi anytime from the first-boot wizard, the Headless Appliance Console (`[W]`), or `sudo bash oscar.sh configure-wifi [--status | --disable]`.
- **11-Language Interactive Handover Guide HTML (`OSCAR-Handover-Guide-*.html`):** A zero-secret public copy is staged onto USB `OSCAR_MEDIA/` so an installer in another country can open it offline in any browser and switch instantly to any of the 11 languages (including RTL Arabic/Urdu) to follow vendor BIOS boot keys, safe BIOS settings, and first-boot instructions. A confidential local copy (`0600` / user-only ACL) plus the printable Technician Handover One-Sheet PDF are written strictly on the builder workstation (never written with secrets to USB).
- **Self-Healing Failure Diagnostics:** If Subiquity hits a hardware/BIOS issue (such as Intel VMD hiding the internal NVMe SSD), `early-commands` and `error-commands` automatically save a redacted zero-secret `oscar-install-failure-<timestamp>.zip` onto USB `OSCAR_MEDIA/` and print plain-language recovery steps on screen.

## Target-Appliance Contents (`dist/release/ubuntu/`)

| File | Purpose |
| --- | --- |
| `autoinstall/user-data.yaml`, `meta-data`, `stage-oscar.sh`, `oscar-unpack-bundle.py`, `oscar-appliance-console.py`, `oscar-capture-install-failure.sh`, `oscar-wizard` | Zero-touch declarative Ubuntu 26.04 / 24.04 LTS `cloud-init` installer config, fail-soft `exFAT` staging helpers, live `tty1` Headless Appliance Console (QR code + `[L]` language/keyboard switcher + PAM-gated admin actions), and automatic zero-secret USB failure diagnostics collector. |
| `oscar-installer-lib.py`, `locales/*.json` | Target-appliance QR code, Wi-Fi PBKDF2 seed helper, and 11 locale catalogs (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`) staged into `/usr/local/libexec/` and CIDATA for `oscar-appliance-console.py` and `oscar-wizard`. |
| `oscar-firstboot-wizard.sh` | Multilingual (`[L]` live language switch) post-autoinstall provisioning & recovery TUI (`sudo oscar-wizard`), handling offline Docker CE setup, USB NVMe Backup Restore, Single-Snapshot Restore, Fresh Install + Import, or Clean Site Init. |
| `site-network.example.env`, `netplan/*.yaml.example`, `ansible-site-hosts.yml` | Declarative off-site static-IP staging templates and optional multi-host Ansible convergence playbook. |
