# OSCAR Quick Start

> [!IMPORTANT]
> **Active Development Notice:** OSCAR is an open-source research and development project from Oak Ridge National Laboratory (ORNL) that is **still under active development**. Features, APIs, workflows, and configuration defaults may evolve between releases, and sites should evaluate releases in a non-operational test environment and validate them against local operational requirements before field use. Please report bugs or share feedback via [GitHub Issues](https://github.com/ORNL/oscar/issues).

OSCAR 4.6.10 supports deployment and storage operation on Windows 11 x86-64 (Docker Desktop or headless `OSCAR-Linux` WSL 2), Ubuntu Server 24.04 LTS or 26.04 LTS x86-64/ARM64 (Docker Engine/Compose), and macOS Apple Silicon or Intel via the dedicated headless `OSCAR-Linux` Apple `vz` / Lima `ext4` VM (`bash oscar.sh macos provision && bash oscar.sh init`; see [`MACOS_DEPLOYMENT_GUIDE.md`](../../docs/MACOS_DEPLOYMENT_GUIDE.md)). Raw Docker Desktop for Mac host bind mounts remain blocked fail-closed. Before sizing a host or configuring camera H.264 resolution, frame
rate, and keyframe intervals for `1–50` RPMs and `2–100` cameras (or optional per-lane OCR and
federation hub VMs), review *Recommended hardware and capacity sizing* in
[`DEPLOYMENT.md`](DEPLOYMENT.md#recommended-hardware-and-capacity-sizing).

## Choose your deployment method

| Priority | Deployment Method | When to Use |
| --- | --- | --- |
| **1. Preferred Production** | **Ubuntu 24.04 / 26.04 LTS Bare-Metal Autoinstall USB** (**OSCAR Installer & Imager** `.exe`/`.dmg`/`.deb`/`.AppImage` or `./oscar.sh` / `.\oscar.bat create-autoinstall-usb`) | **`server` (USB/CLI default):** Dedicated production portals (`1–50` lanes) accessed from separate client browser workstations/tablets over HTTPS — headless, lowest overhead, Docker CE, UFW, 100% LVM, optional LUKS2/SSH hardening, UPS readiness, and local Technician Handover One-Sheet PDF. **`desktop` (standalone single-PC sites):** Lightweight `ubuntu-desktop-minimal` workstation with non-`sudo`/non-`docker` `oscarop`, 1-click **OSCAR Console** launcher, GNOME AC no-sleep, and automatic local Firefox Snap TLS trust (`/etc/firefox/policies/policies.json`). |
| **2. Supported Alternative** | **Existing Ubuntu Server or Ubuntu Desktop 24.04 / 26.04 LTS Host** (`oscar.sh`) | Deploying onto an already-provisioned Ubuntu Server or Desktop host (`prepare-host` + `init`). |
| **3. Supported Alternative** | **Windows 11 x86-64 + Docker Desktop / WSL 2** (`oscar.bat`) | Windows-standardized sites, single all-in-one Windows workstations, or evaluation laptops (`1–8` lanes with OCR; bare-metal Ubuntu strongly recommended for `9–50` lanes). |

> **Companion Video Guides:** Watch [Module 31 — Build an Air-Gapped Ubuntu Bare-Metal Autoinstall USB (`31-bare-metal-autoinstall-usb-creator.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/31-bare-metal-autoinstall-usb-creator.mp4) and [Module 01 — Initialize OSCAR Deployment, Admin Credentials & TLS (`01-deployment-init-and-credentials.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/01-deployment-init-and-credentials.mp4), or browse all 44 captioned workflow guides across 11 languages (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`) in [`docs/VIDEO_GUIDES.md`](https://github.com/ORNL/oscar/blob/main/docs/VIDEO_GUIDES.md).
>
> **Try Everything Safely First (`oscar-sandbox`):** After initialization, click **Guided Walkthrough** (*graduation-cap icon*) or **Help (`?`)** to highlight console icons or launch the isolated **Hands-On Training Sandbox** on `:8444` (`sudo bash oscar.sh sandbox start` / `.\oscar.bat sandbox start`) with zero writes to production PostgreSQL or Parquet archives, then wipe all practice data with `sandbox stop`. See [`TRAINING_SANDBOX_GUIDE.md`](../../docs/TRAINING_SANDBOX_GUIDE.md).
>
> **Side-by-Side Central Alarm Station (CAS) Rapiscan RPM Installations (`oscar-rpm-proxy`):** When installing OSCAR alongside an existing CAS across `1–50+` single-client Rapiscan `:1600` RPMs, run `sudo bash oscar.sh rpm-proxy configure --from-csv <lanes.csv> --start` (Ubuntu recommended for `10–50` lanes or Virtual-IP `:1600`; `.\oscar.bat rpm-proxy` supported for small Port-Mapped sites). See [`RPM_EDGE_PROXY_GUIDE.md`](../../docs/RPM_EDGE_PROXY_GUIDE.md).

## 1. Preferred Production: 11-Language Guided Installer & Ubuntu 26.04 / 24.04 LTS Bare-Metal Autoinstall USB

Build a single air-gap-ready appliance installer stick (or install OSCAR directly onto your current computer) from **Windows 11**, **macOS**, or **Ubuntu Linux** with **one small download**:

1. Download the native **OSCAR Installer & Imager** for your operating system from [GitHub Releases](https://github.com/ORNL/oscar/releases) (all packages include mandatory Ed25519 `.sig` and SHA-256 verification):
   - **Windows 11:** **`OSCAR-Imager-4.6.10-windows-x86_64-setup.exe`** or portable **`OSCAR-Imager-4.6.10-windows-x86_64-portable.zip`** (CLI from inside an extracted release folder: `.\oscar.bat create-autoinstall-usb` or `.\bin\oscar-ctl-windows-amd64.exe image`).
   - **macOS (Apple Silicon & Intel):** **`OSCAR-Imager-4.6.10-macos-universal.dmg`** (CLI from inside an extracted release folder: `sudo bash ./oscar.sh create-autoinstall-usb` or `./bin/oscar-ctl-darwin-<arch> image`).
   - **Ubuntu Linux:** **`oscar-imager_4.6.10_amd64.deb`** / **`oscar-imager_4.6.10_arm64.deb`** or **`OSCAR-Imager-4.6.10-linux-x86_64.AppImage`** / **`OSCAR-Imager-4.6.10-linux-aarch64.AppImage`** (CLI from inside an extracted release folder: `sudo bash ./oscar.sh create-autoinstall-usb` or `./bin/oscar-ctl-linux-<arch> image`).
2. Insert a `16+ GiB` USB drive (for Server or Desktop USB installs) and launch **OSCAR Installer & Imager**.
3. Choose your language (all 11 languages supported live, including RTL Arabic and Urdu). The GUI defaults to **Install OSCAR on This Computer** (local host install/upgrade); select **Dedicated Server USB (`server`)** or **Standalone Desktop Workstation USB (`desktop`)** in Step 1 to create a bare-metal USB drive (headless CLI `image` defaults to `--profile server`). Set your site name, credentials, and optional target language. The wizard automatically downloads and verifies (`Ed25519` + `SHA-256`) the official Ubuntu 26.04 / 24.04 LTS ISO and signed OSCAR release (or expand *"Use local files instead"* for offline staging), and writes an offline **11-language Interactive Handover Guide HTML** plus a local printable **Technician Handover One-Sheet PDF**.
4. Boot the target machine from the USB stick (~4–6 minutes, zero prompts), remove the USB stick on reboot, and confirm the live **Headless Appliance Console** (`https://<IP>/` + QR code + `[L]` language/keyboard switcher) on `server` portals — or sign in as `oscarop` and double-click **OSCAR Console** on `desktop` workstations.

See [`UBUNTU_FIELD_SETUP_GUIDE.md`](../../docs/UBUNTU_FIELD_SETUP_GUIDE.md) for full USB creation options, LUKS2 + TPM 2.0 hardening, hotel-room staging, and unknown sensor discovery.

## 2. Existing Ubuntu Server 24.04 & 26.04 LTS Host (`oscar.sh`)

For full hotel-room Wi-Fi/DHCP staging, static-IP cutover, and unknown camera/RPM discovery walkthroughs, read [`UBUNTU_FIELD_SETUP_GUIDE.md`](../../docs/UBUNTU_FIELD_SETUP_GUIDE.md).

1. Choose `oscar-4.6.10-ubuntu-x86_64-offline-full.zip` for air-gapped sites (or slow Wi-Fi), or `oscar-4.6.10.zip` over fast internet.
2. Prepare the host (installs Docker Engine + Compose v2 from bundled `.deb`s or APT, expands Ubuntu's default `100 GiB` LVM root volume, configures UFW, masks sleep/suspend, disables unattended reboots, and tunes socket buffers):

```sh
sudo bash verify-bundle.sh   # when using ubuntu-x86_64-offline-full
sudo bash oscar.sh prepare-host --expand-lvm --configure-ufw
```

3. **If staging off-site (hotel DHCP -> on-site static IPs):** identify ports, stage site static IPs without dropping hotel internet, and initialize OSCAR (automatically embedding staged IPs into `tls/server.crt`), then activate on-site:

```sh
sudo bash oscar.sh identify-nics --watch
sudo bash oscar.sh stage-site-network
sudo bash oscar.sh init
# After arriving on-site and plugging in site switches:
sudo bash oscar.sh apply-site-network
```

4. **If already on-site with static IPs configured:**

```sh
sudo bash oscar.sh init
```

On a graphical Ubuntu installation, double-click `oscar.sh` to open the interactive menu. Run `sudo bash oscar.sh discover-devices --interface <NIC>` if RPM or camera IPs are unknown.

## 3. Windows 11 x86-64 + WSL 2 (`oscar.bat`)

1. Choose `oscar-4.6.10-windows-x86_64-offline-full.zip` when Docker Desktop or WSL may need installation, `oscar-4.6.10-windows-x86_64-offline-images.zip` when Docker Desktop + WSL 2 are already running, or `oscar-4.6.10.zip` for connected installs.
2. Extract the ZIP to a local NTFS directory.
3. Assign a static IPv4 address (or router DHCP reservation) so DHCP lease renewals cannot invalidate `tls/server.crt` IP SANs, then apply unattended 24/7 host settings from an Administrator Windows PowerShell 5.1 window:

```powershell
.\oscar.bat prepare-host
.\oscar.bat host-check
```

   Pass `-ConfigureLanHttpsFirewall` for trusted LANs where remote workstations connect to HTTPS `443`, and `-AllowDhcpAddress` when using router DHCP reservations. When running headless `wsl-native` (`OSCAR-Linux`) instead of Docker Desktop, provision under a dedicated local Administrator service account (separated from daily Standard operator logins), enable BitLocker, and review the ongoing patching checklist in [`DEPLOYMENT.md`](DEPLOYMENT.md#windows-11-wsl-native-oscar-linux-security-posture-account-separation--ongoing-maintenance).

4. For offline media, verify the bundle before initializing (`init` and `upgrade` re-hash `SHA256SUMS` on every mutating run and reload `offline-images.tar`; for publisher authenticity, verify the detached `.sig` against `release-signing-pubkey.pem` before transfer):

```powershell
.\verify-bundle.ps1
.\oscar.bat init               # add -Prerequisites existing for offline-images
```

   (Or double-click `oscar.bat`, approve UAC, and enter `init` at the `oscar>` prompt.) If a prerequisite installer requires a Windows restart, reboot, sign in once so Docker Desktop initializes and you accept its license, re-run `.\oscar.bat prepare-host` to register Session-0 pre-login startup, and run `.\oscar.bat init` again.

## First sign-in & initialization notes (all hosts)

During `init`, enter the deployment hostname, local IANA timezone (e.g., `America/Chicago`), and an administrator password (`>= 14` characters):

- New self-signed installations automatically embed active non-container LAN IPv4 and Tailscale IPv4/IPv6 addresses in `tls/server.crt`; pass `--tls-san` (Ubuntu) or `-TlsSan` (Windows) for extra DNS or MagicDNS names.
- After first-boot PBKDF2 hashing completes, `init` scrubs the plaintext bootstrap password from `secrets/oscar-admin-password.txt` (replacing it with `# CONSUMED_AT_INIT` unless `OSCAR_KEEP_BOOTSTRAP_SECRET=true`).
- Setup creates deployment-specific database credentials, defaults `OSCAR_BACKUP_MODE=disabled`, configures PostgreSQL with `archive_mode=off` (no external WAL bind), persists absolute storage paths outside the release tree (`../oscar-storage`, protected by `.oscar-storage-root` markers), configures TLS, and starts OSCAR automatically. Do not run a separate launch script afterward.
- Open the printed HTTPS URL — normally `https://oscar.local/` (OSCAR Viewer) or `https://oscar.local/admin/` (Unified Admin Console; legacy `/sensorhub/admin` redirects `302 -> /admin/`).
  - **Users, Passkeys & Federation (`/users`):** Persistent sessions stay signed in until explicit **Log Out** or revocation. Add `Administrator`/`Operator`/`Viewer`/`mobile-ingest` (`OSCAR-MIKE Phone Upload`) accounts, bulk-enroll CSV rosters with 1-tap QR invites, enroll local offline WebAuthn Passkeys, or mint revocable `oscar_fed_*` Federation Service Tokens (`/servers?auth=bearer`).
  - **Passkey prerequisites & recovery:** Password login works over domain names or raw LAN IPs; Passkeys require a domain name (mapped via local DNS or `hosts`) and a trusted HTTPS certificate without browser warnings (see [DEPLOYMENT.md](DEPLOYMENT.md#lan-and-tailscale-client-trust) and [IDENTITY_AND_FEDERATION_GUIDE.md](../../docs/IDENTITY_AND_FEDERATION_GUIDE.md)). If a Passkey-only site moves to a new domain without a fallback password, run `sudo bash oscar.sh reset-admin-password` or `.\oscar.bat reset-admin-password` with zero downtime.
  - **Optional multi-site Zero-Trust remote access & SSO:** Deploy [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub) on a central Linux VM and connect sites via `./oscar.sh remote-access` / `.\oscar.bat remote-access` while keeping local offline Passkeys active (see [DEPLOYMENT.md](DEPLOYMENT.md#turnkey-self-hosted-federated-remote-access--sso-ornloscar-federation-hub)).

## Console Navigation Bar & Visual Icon Guide

Every page and global tool in OSCAR Viewer pairs its text title with a consistent visual icon symbol (spotlightable live on screen from **Guided Walkthrough** — *graduation-cap icon* — or **Help (`?`)** — *circled question-mark icon*):

| Page / Tool | Route | Visual Icon Symbol | Purpose |
| :--- | :--- | :--- | :--- |
| **Dashboard** | `/` | **Four-tile grid icon** | Live priority alarm queue, collapsed lane exception strip (expandable to all lane cards), site map & quick adjudication |
| **Custom Dashboards** | `/dashboards` | **Customizable layout icon** | Opt-in multi-widget wallboards (`<= 4` live videos, `<= 6` live charts) with JSON import/export |
| **Events** | `/event-log` | **Warning-triangle (`!`) icon** | Full-database historical event search, CQL filters, Saved Queries & UpSet analytics |
| **Status of Health** | `/health` | **Heart-pulse monitor icon** | Live RPM/camera status, tamper (`TT`/`TC`), UPS, Long-Term Status of Health (`20` indicators, Post-Maintenance Verification, Fleet Benchmarking), and Zero-SSH Host Administration Console (`/health?tab=infrastructure`) |
| **Site Map** | `/map` | **Map-pin icon** | Georeferenced portal lane markers, roving mobile detector trails & offline `.pmtiles` basemaps |
| **National Summary** | `/national-view` | **Connected-nodes icon** | Multi-lane/multi-site totals, Instant Multi-Year Operational Analytics (`?tab=analytics`), Cross-Site Fleet Benchmarking (`?tab=benchmark`), and Admin Operator Oversight (`?tab=oversight`) |
| **Reports & Analytics** | `/report` | **Bar-chart icon** | 9 streaming report types (including `SUBSYSTEM_HEALTH`, `OPERATIONAL_ANALYTICS`, and `OPERATOR_ASSESSMENT`) across `PDF`, `CSV`, `JSON`, `XLSX`, plus UpSet analytics |
| **Alarm Transfer** | `/alarm-transfer` | **QR-viewfinder icon** | Offline camera/file import and export of air-gapped QR alarm handoff packages |
| **Users & Access** | `/users` | **Person-and-gear icon** | Administrator user/role management, bulk enrollment QR invites, Passkeys, SSO, System Update, and Operator Oversight (`?tab=oversight`) |
| **USB Backups** | `/usb-backups` | **USB-trident icon** | Zero-downtime continual/occasional USB NVMe incremental backups and safe eject |
| **Runtime Extensions** | `/extensions` | **Puzzle-piece icon** | Hot-swappable OCR rules/models, `.pmtiles` maps, isotope libraries, CAs, policy packs, Enhanced Machine Learning (EML), Cargo UFF, and Visual 20-Rule Threshold Editor (`?tab=diagnostics`) |
| **Servers & Nodes** | `/servers` | **Cloud icon** | Local and federated remote OSCAR nodes (`oscar_fed_...` bearer or same-origin session) |
| **Admin Console** | `/admin` | **Shield-and-gear icon** | Unified 11-language administrator console: Lanes & CSV, OSCAR Service, Mobile Detectors (`RS-350`, `OSCAR-MIKE Phone`), Site Diagram, All Modules, 4-Level Zero-Secret Site Reference, Caution Notices / Danger Zone, and append-only Settings Audit Log |
| **Guided Walkthrough** | Top bar | **Graduation-cap icon** | Anytime read-only live refresher (`:443`) and 1-click `:8444` Practice Sandbox launcher |
| **Help (`?`)** | Top bar | **Circled question-mark icon** | 11-language operator quick guide, What's New, glossary, 44 captioned videos, icon spotlights & Support Bundle export |
| **Settings** | Top bar | **Gear icon** | Language selector (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`), Light/Dark theme, and alarm audio preferences |

## Routine administration

Run `oscar.sh` (Ubuntu) or `oscar.bat` (Windows) with no arguments for the interactive `oscar>` menu, or pass subcommands directly:

Ubuntu:

```sh
sudo bash oscar.sh status
sudo bash oscar.sh start
sudo bash oscar.sh stop
sudo bash oscar.sh restart
sudo bash oscar.sh logs --service oscar
sudo bash oscar.sh host-admin status
sudo bash oscar.sh support-bundle
```

Windows:

```powershell
.\oscar.bat status
.\oscar.bat start
.\oscar.bat stop
.\oscar.bat restart
.\oscar.bat logs -Service oscar
.\oscar.bat host-admin status
.\oscar.bat support-bundle
```

Administrators can also run routine host tasks (UPS policy/dry-run, TLS Root CA download & SAN refresh, archive verification & legal holds, `host-check`, redacted container logs, read-only device discovery, Federation Hub enrollment, and CAS RPM Proxy status) directly in **Status of Health -> Infrastructure (`/health?tab=infrastructure`)** via the detached `oscar-host-admin.{sh,ps1}` bridge (zero `docker.sock` inside containers). When the web UI is reachable, operators can also export a redacted `.zip` diagnostic archive via **Help (`?`) -> Export Support Bundle**; use host CLI `support-bundle` whenever containers are stopped or degraded.

The launcher stops services in dependency order (`gateway -> oscar -> postgres`) so OSCAR drains journals and database modules cleanly. Never substitute an unscoped multi-service `docker compose restart`.

### Backups, archives & legal holds (key rules)

- **Zero-downtime continual USB NVMe backups (strongly recommended for Year-3+ high-throughput portals over `single` mode):** Configure an external USB 3.2 NVMe SSD via **USB Backups (`/usb-backups`)** or from inside the extracted release folder with `sudo bash ./oscar.sh usb-backup` / `.\oscar.bat usb-backup` for `0.0 s`-downtime incremental syncs (`~10–30 s`, `~1.03×` disk overhead), safe field eject, and bare-metal recovery. Avoid relying on quiesced `single`-snapshot mode for Year-3+ high-throughput sites where monolithic `.tar.gz` rewrites require multi-hour downtime and `2.5–3×` disk space; see [`CONTINUAL_AND_USB_BACKUP_GUIDE.md`](../../docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md).
- **Opt-in single-snapshot backup (`OSCAR_BACKUP_MODE=single`):** Fresh deployments default to `disabled`. Opt in via setup on a safe absolute path (at least two components below the drive/filesystem root, non-overlapping with release or archive roots), escrow `secrets/backup-key.txt` separately, then create and verify snapshots:

```sh
sudo bash oscar.sh upgrade --backup-mode single --backup-dir /srv/oscar-backups
sudo bash oscar.sh backup
sudo bash oscar.sh backup-verify <ID-printed-by-backup>
sudo bash oscar.sh archive status
sudo bash oscar.sh archive verify
```

```powershell
.\oscar.bat upgrade -BackupMode single -BackupDir D:\oscar-storage\backups
.\oscar.bat backup
.\oscar.bat backup-verify -BackupId <ID-printed-by-backup>
.\oscar.bat archive status
.\oscar.bat archive verify
```

  `backup` quiesces `gateway` and `oscar`, verifies the Parquet archive (`O(N)` batched `archive_verify`), streams `pg_basebackup --wal-method=stream` (`archive_mode=off`, no PITR), archives state/cold data with `--hard-dereference`, HMAC-verifies every payload, confirms sealed daily-file segments (`JOURNAL_CONFIRMED`), and atomically replaces `CURRENT` before cleaning the prior accepted snapshot. Size `${OSCAR_BACKUP_DIR}` for both the current snapshot and its replacement during rotation. See [`BACKUP_RESTORE.md`](../../docs/BACKUP_RESTORE.md).
- **Exclusive lock & retention holds:** Storage commands share a nonblocking deployment-ID lock (`/run/lock/oscar-storage` on Ubuntu; `%ProgramData%\OSCAR\StorageLocks` on Windows) — wait for active commands instead of bypassing locks. Retention holds (`archive hold create`) block both cold purge and API/Viewer deletion (`GENERATION_EXACT` / `HOT_EXACT` are exact matches; `COLD_RANGE_CONSERVATIVE` protects candidate ranges without proving sparse ID existence). See [`STORAGE_OPERATIONS.md`](../../docs/STORAGE_OPERATIONS.md).

### Upgrades & workstation trust

- **Continual `4.0.0+` in-place upgrades:** Pre-4.0 pilot sites (`3.5`–`3.12`) perform a one-time clean `sudo bash ./oscar.sh init` / `.\oscar.bat init` onto OSCAR 4.6.10 (preserving any required pilot export separately). Every `4.0.0+` deployment upgrades cleanly in place via **Users & Access -> System Update** (`/users?tab=update`), or from inside the extracted release folder via `sudo bash ./oscar.sh update apply` / `.\oscar.bat update apply`, or clean-directory `sudo bash ./oscar.sh upgrade` / `.\oscar.bat upgrade` — never direct `docker compose up`. Setup enforces the `>= 4.0.0` floor, validates volumes (`oscar_oscar_state`, `oscar_postgres_data`) and `.oscar-storage-root` markers, performs any future PostgreSQL major upgrade side-by-side with zero-copy rollback, and waits for full recursive module startup readiness. Delete a prior release folder only after verifying container health and mount sources, and never delete persistent external archive or backup roots.
- **Workstation HTTPS trust:** Setup maps `oscar.local` on the OSCAR host and prints all SAN-covered URLs (port `80` redirects to HTTPS). Other workstations must resolve a printed hostname via DNS/`hosts` (or use a printed IP URL) and trust public `tls/server.crt` — **never** copy `tls/server.key`. See [`DEPLOYMENT.md`](DEPLOYMENT.md) for certificate trust, firewalls, security checks, and full upgrade steps.

The release `documentation/` folder includes all deployment, operational, storage, and backup guides plus all eleven localized operator manuals (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`). Official GitHub releases also publish version-labeled operator manual PDFs.
