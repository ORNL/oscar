# OSCAR 11-Language Guided Installer & Ubuntu 26.04 / 24.04 LTS Bare-Metal Autoinstall USB Creator

**Ubuntu 26.04 LTS (recommended) / 24.04 LTS Bare-Metal Autoinstall USB** is the **preferred production deployment method** for OSCAR. You only need to download **one small file** (`oscar-*-autoinstall-usb-creator.zip`, `~250 KiB`) on Windows 11, macOS, or Ubuntu Linux. Double-clicking the launcher opens a self-contained **11-language Guided Installer** (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar` RTL, `bn`, `pt`, `ru`, `ur` RTL) that automatically downloads and cryptographically verifies (`Ed25519` + `SHA-256`) the official Ubuntu LTS ISO and signed OSCAR release, or lets you pick local offline files.

All three host platforms build the exact same 3-partition UEFI Secure Boot GPT USB (`UBUNTU_LIVE` FAT32 with patched `grub.cfg`, `CIDATA` FAT32 with standalone staging helpers + 11 locale catalogs, and `OSCAR_MEDIA` exFAT). Target machines boot offline into a hardened appliance with Docker CE, UFW firewall, 100% LVM storage, optional LUKS2/SSH hardening, native UPS readiness, fail-soft offline staging, RFC 5280 2-tier Local Site Root CA TLS, a live **Headless Appliance Console** (`tty1` QR code + `[L]` live language/keyboard switch), self-healing USB failure diagnostics (`oscar-install-failure-<timestamp>.zip`), an **11-language Interactive Handover Guide HTML**, and a printable Technician Handover One-Sheet PDF.

For the full step-by-step field manual, read [UBUNTU_FIELD_SETUP_GUIDE.md](../../../docs/UBUNTU_FIELD_SETUP_GUIDE.md).

## Three Guided Setup Paths

| Path / Profile | Target Media | Best For & Key Behavior |
| --- | --- | --- |
| **Dedicated Server USB (`server`, Default — Preferred Production)** | `ubuntu-26.04.x-live-server-amd64.iso` *(recommended)* or `24.04.x` LTS | Dedicated production portals accessed from separate client browser workstations or tablets over HTTPS. Lowest CPU and RAM overhead (`ubuntu-server`, `networkd`), with a live `tty1` **Headless Appliance Console** displaying provisioning progress, HTTPS URL, scannable QR code, live health, `[L]` language/keyboard switching, and PAM-authenticated admin actions. |
| **Standalone Desktop Workstation USB (`desktop`)** | `ubuntu-26.04.x-desktop-amd64.iso` *(recommended)* or `24.04.x` Desktop LTS | Single-PC sites needing a local browser on the same machine (`ubuntu-desktop-minimal`, `NetworkManager`). Creates a non-`sudo`/non-`docker` local operator user (`oscarop`), installs pre-trusted 1-click **OSCAR First-Boot Setup** and **OSCAR Console** desktop launchers, enforces GNOME AC no-sleep policy, and configures automatic local Firefox Snap TLS trust (`/etc/firefox/policies/policies.json`) and language matching. |
| **Install OSCAR on This Computer (`local`)** | Signed `oscar-*.zip` (auto-downloaded & verified) | Installs and initializes OSCAR directly onto your current Windows 11 (WSL 2), macOS (Apple `vz` / Lima VM), or Ubuntu computer without creating a USB drive. |

## Quick Start (Single-Download Guided Installer)

1. Download **`oscar-*-autoinstall-usb-creator.zip`** (`~250 KiB`) from [GitHub Releases](https://github.com/ORNL/oscar/releases) and extract it.
2. For USB installs, plug in a **16+ GiB external USB flash drive or USB SSD** (internal OS drives and `OSCAR_BACKUP` drives are automatically hidden and protected; drives `> 512 GB` display a large-drive caution badge).
3. Launch the **11-Language Guided Installer** (zero third-party runtime dependencies; no admin rights required until the final USB write or local install step):
   - **Windows 11:** Double-click **`Install-OSCAR.bat`** (or `create-autoinstall-usb.bat` with no arguments). Pure PowerShell 5.1 with zero runtime `csc.exe` compilation, built-in RFC 8032 Ed25519 + SHA-512 verification, enterprise proxy/CA support, AV-lock retries, and automatic `-Tui` terminal fallback.
   - **macOS (Apple Silicon & Intel):** Double-click **`Install-OSCAR.command`** (or run `bash Install-OSCAR.command`). Uses native `curl` (macOS Keychain CAs + proxy), pure-Python RFC 8032 Ed25519, `diskutil`, and native Touch ID / administrator authentication.
   - **Ubuntu Linux:** Run **`./Install-OSCAR.sh`** (or double-click in Files).
4. Pick your language at the top right, choose **Dedicated Server USB**, **Desktop Workstation USB**, or **Install on This Computer**, set your site name, passwords, and optional target language (which can also be switched independently on the target PC at any time), and click **Build USB Drive**. *(Expand **"Use local files instead (Offline / Custom)"** if staging strictly air-gapped without internet access.)*

### Scripted CLI & Terminal TUI Modes (Unchanged Backwards Compatibility)

- **Windows 11 TUI / CLI:** Run `.\create-autoinstall-usb.bat -Tui`, or scripted CLI with `-Download` (auto-fetch & verify) or local `-IsoPath` + `-OfflineBundlePath`:
  `.\create-autoinstall-usb.ps1 -InstallProfile server|desktop -Download -UbuntuVersion 26.04 -DiskNumber 2 -Hostname oscar-host -Username oscaradmin -PasswordFile ... -TargetLanguage en -KeyboardLayout us -Timezone UTC -OscarAdminPasswordFile ... -AutoInitOscar -ConfirmToken ERASE-USB`
- **Ubuntu / macOS TUI / CLI:** Run `sudo bash create-autoinstall-usb.sh --tui`, or scripted CLI with `--download` or local `--iso` + `--offline-bundle`:
  `sudo bash create-autoinstall-usb.sh --profile server|desktop --download --ubuntu-version 26.04 --device /dev/sdX --hostname oscar-host --username oscaradmin --password-file ... --target-lang en --keyboard us --timezone UTC --oscar-admin-password-file ... --auto-init-oscar --confirm ERASE-USB` (on macOS, pass `--device /dev/diskN` from `diskutil list external`).

### Turnkey Pre-Configuration, Independent Language Switching & Zero Plaintext Secrets on USB

- **Zero Plaintext Passwords on USB:** Linux passwords use salted SHA-512 `$6$` hashes and initial OSCAR Web `admin` passwords (`14+` chars) use PBKDF2-SHA256 (`# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:...`) computed in memory before writing to `OSCAR_MEDIA/seed/`.
- **Optional Wi-Fi Staging (Bench / Headless Setup):** Expand the optional **Site Kit & Advanced Options** drawer in Step 3 (or pass `--wifi-ssid` / `-WifiSsid`) to pre-stage a WPA2/WPA3-Personal Wi-Fi connection (`OSCAR_MEDIA/seed/wifi.env`) for headless mini-PC bring-up without Ethernet. Leave blank for shared/reusable USB drives. Default WPA2-Personal mode writes only a 64-hex PBKDF2-HMAC-SHA1 key (never your plaintext password), applies on first boot after `prepare-host --offline` installs `wpasupplicant` with `optional: true` and `route-metric: 600` (wired Ethernet always stays primary), and immediately scrubs `/srv/oscar/seed/wifi.env`. On machines with a Wi-Fi NIC, you can also configure or disable Wi-Fi anytime from the first-boot wizard, the Headless Appliance Console (`[W]`), or `sudo bash oscar.sh configure-wifi [--status | --disable]`.
- **11-Language Interactive Handover Guide HTML (`OSCAR-Handover-Guide-*.html`):** A zero-secret public copy is staged onto USB `OSCAR_MEDIA/` so an installer in another country can open it offline in any browser and switch instantly to any of the 11 languages (including RTL Arabic/Urdu) to follow vendor BIOS boot keys, safe BIOS settings, and first-boot instructions. A confidential local copy (`0600` / user-only ACL) plus the printable Technician Handover One-Sheet PDF are written strictly on the builder workstation (never written with secrets to USB).
- **Self-Healing Failure Diagnostics:** If Subiquity hits a hardware/BIOS issue (such as Intel VMD hiding the internal NVMe SSD), `early-commands` and `error-commands` automatically save a redacted zero-secret `oscar-install-failure-<timestamp>.zip` onto USB `OSCAR_MEDIA/` and print plain-language recovery steps on screen.

## Contents

| File | When to Use |
| --- | --- |
| `Install-OSCAR.bat`, `Install-OSCAR.command`, `Install-OSCAR.sh` | Double-click 11-language Guided Installer launchers for Windows 11, macOS, and Ubuntu Linux (binds strictly to `127.0.0.1:0` with a 256-bit session token; falls back automatically to terminal TUI if host security blocks loopback). |
| `oscar-installer-server.py`, `oscar-installer-lib.py`, `oscar-installer-win.ps1`, `oscar-installer-win-lib.ps1`, `installer-ui/index.html`, `locales/*.json` | Zero-dependency loopback guided wizard, pure-Python / pure-PowerShell RFC 8032 Ed25519 verifiers, enterprise-proxy-aware resumable downloader, offline 11-language Handover Guide HTML generator, and 11 locale catalogs (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`). |
| `create-autoinstall-usb.bat`, `create-autoinstall-usb.ps1` & `create-autoinstall-usb.sh` | Cross-platform bare-metal Ubuntu 26.04 / 24.04 LTS autoinstall USB builder engines (**GUI + TUI + CLI**) for Windows 11, macOS, and Ubuntu Linux. |
| `oscar-firstboot-wizard.sh` | Multilingual (`[L]` live language switch) post-autoinstall provisioning & recovery TUI (`sudo oscar-wizard`), handling offline Docker CE setup, USB NVMe Backup Restore, Single-Snapshot Restore, Fresh Install + Import, or Clean Site Init. |
| `autoinstall/user-data.yaml`, `meta-data`, `stage-oscar.sh`, `oscar-unpack-bundle.py`, `oscar-appliance-console.py`, `oscar-capture-install-failure.sh`, `oscar-wizard` | Zero-touch declarative Ubuntu 26.04 / 24.04 LTS `cloud-init` installer config, fail-soft `exFAT` staging helpers, live `tty1` Headless Appliance Console (QR code + `[L]` language/keyboard switcher + PAM-gated admin actions), and automatic zero-secret USB failure diagnostics collector. |
| `site-network.example.env`, `netplan/*.yaml.example`, `ansible-site-hosts.yml` | Declarative off-site static-IP staging templates and optional multi-host Ansible convergence playbook. |
