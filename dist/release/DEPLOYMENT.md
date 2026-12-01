# OSCAR Administrator Guide

OSCAR runs as three core Docker Compose services: an HTTPS gateway, the non-root OSCAR application, and PostgreSQL/PostGIS (plus optional isolated Compose services for Zero-Trust remote access `compose.tunnel.yaml`, the ephemeral `:8444` training sandbox `compose.sandbox.yaml`, and the side-by-side Central Alarm Station Rapiscan RPM fan-out proxy `compose.rpm-proxy.yaml`; see [RPM_EDGE_PROXY_GUIDE.md](../../docs/RPM_EDGE_PROXY_GUIDE.md)). The selected HTTPS port is published to the host, and port 80 redirects requests to HTTPS. PostgreSQL has no host port.

Start with [QUICKSTART.md](QUICKSTART.md) for installation, and see [VIDEO_GUIDES.md](../../docs/VIDEO_GUIDES.md) for concise 1080p captioned screen recordings covering initialization ([Module 01](https://github.com/ORNL/oscar-video-guides/blob/main/videos/01-deployment-init-and-credentials.mp4)), clean-directory upgrades ([Module 02](https://github.com/ORNL/oscar-video-guides/blob/main/videos/02-clean-directory-upgrade.mp4)), archive/backup verification ([Module 03](https://github.com/ORNL/oscar-video-guides/blob/main/videos/03-archive-and-snapshot-backup.mp4)), and SensorHub Admin configuration ([Modules 04–07](../../docs/VIDEO_GUIDES.md#04-admin-oscar-service-and-custom-codes)). This guide documents deployment choices and routine administration.

## November 2026 NGINX security update

The gateway and optional remote-access tunnel now use `nginx/nginx-unprivileged:1.30.8-alpine`. NGINX identifies this version as fixed for the November 18 vulnerabilities, including HTTP/2 CVE-2026-123007 and CVE-2026-123633 and TLS 1.3 CVE-2026-118899. See the [upstream security advisories](https://nginx.org/en/security_advisories.html).

Build and distribute this change as a new release; do not replace an already published release or image tag. Regenerate offline bundles so their `offline-images.tar` contains the patched gateway. The offline builders use new cache filenames to avoid reusing archives from before this update.

For an existing installation, follow the supported clean-directory **Upgrade** procedure with that new release. Include the optional tunnel rebuild when it is enabled. Updating this source checkout or downloading a new image alone does not replace running containers. After the upgrade, run the following from the deployed release directory:

```sh
docker compose exec gateway nginx -v
docker compose exec gateway nginx -t
```

Confirm the running gateway reports `nginx/1.30.8` (or a newer patched version), passes its configuration check, and serves HTTPS, Viewer/Admin routes (with `gzip` compression across `application/json`, `application/om+json`, `application/sml+json`, GeoJSON/JS/CSS/SVG/XML — verified at `39.91×` compression on 50-lane `systems`, `200.6 KB -> 5.0 KB` in `12.6 ms` p50 — plus `keepalive 128` and unbuffered `/sensorhub/mqtt` WebSockets), and live video. HTTP/2 and TLS 1.3 remain enabled with the patched binary.

## Supported deployment and operation hosts

- Windows 11 x86-64 with Docker Desktop and WSL 2
- Ubuntu Server 24.04 LTS or 26.04 LTS x86-64 with Docker Engine and the Compose plugin

The 4.0.3 storage profile fails closed on macOS because Docker Desktop for Mac cannot satisfy this
release's tested bind-root ownership and recovery-media isolation contract. Use Ubuntu or Windows
for initialization and operation; a Mac may still be used for source inspection or non-deployment
development.

### Recommended hardware and capacity sizing

OSCAR resource consumption divides into **baseline steady-state ingest** and **simultaneous occupancy bursts**:

- **Steady-state RPM & H.264 camera ingest (network + sequential disk I/O bound):** Each RPM streams `5 Hz` radiation telemetry (`~10–30 Kbps` per lane), while RTSP cameras are ingested through the built-in loopback `mediamtx` proxy using **H.264 packet stream-copy (`-c copy`)** without CPU video re-encoding during monitoring or occupancy MP4 clip recording. Baseline camera load therefore scales primarily with **total camera bitrate and sequential NVMe write throughput**.
- **Simultaneous occupancy & operator review bursts (CPU + RAM bound):** CPU cores and memory headroom are consumed when multiple lanes enter occupancy concurrently (triggering asynchronous two-pass five-JPEG keyframe extraction in `VideoRetention`, `30`-minute `PARQUET_PRIMARY` ZSTD archive exports, active shared live HLS viewer streams, and optional per-lane Tier-0 oriented `CenterNet` ROI + native-frame deskew + `PP-OCRv3` CTC / INT8 `PARSeq` + Tier-1/2 `960px -> 1600px` DBNet container/license-plate OCR at `~1.13 s` mean clip latency).

#### Baseline reference hardware & scenario sizing matrix

Because **OSCAR 4.0.3 (Beignet)** cuts steady 50-lane `oscar` CPU by **`-71%`** (`160.3% -> 45.8%`), PostgreSQL CPU by **`-87%`** (`14.8% -> 0.26–1.88%`), `oscar` RAM by **`-21%`** (`2.98 GiB -> 2.36 GiB` with JDK 25 Compact Object Headers), PostgreSQL RAM by **`-46%`** (`681.3 MiB -> 365.6 MiB`), `RAW_TELEMETRY` Parquet rows by **`-35.4%`** (live-only `dailyFile`), and PostgreSQL archival temp-disk spills to **`0.00 MiB`** (`~22.4 TB` NVMe write savings over 10 years), a **Baseline Field Server** (`4–8` physical x86-64 cores / `8–16` threads, `16–32 GB` RAM, `1 TB` TLC/enterprise NVMe SSD, dual `1 GbE` NICs for operator LAN + dedicated sensor VLAN) comfortably powers a **5-lane OCR portal** on either **Ubuntu Server 24.04 / 26.04 LTS** or **Windows 11 + WSL 2**, and an **`8–12` physical P-core / `16–32 GB` RAM / `2 TB` NVMe** bare-metal Ubuntu 24.04 / 26.04 LTS server runs a full **50-lane portal** with wide headroom (including `50/50` continual OCR and the `:8444` Training Sandbox):

| Deployment Profile | RPM Count | Recommended Camera & OCR Stream Pairing (`2` Cameras/Lane Default) | Recommended Host OS | CPU (Physical x86-64 Cores) | System RAM | Primary Storage + Recommended External USB NVMe Backup | Sensor Network |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Type A — 5-Lane Gate / Regional Portal** *(covers `1–8` lanes @ `100%` OCR + optional mobile walkers)* | `5` RPMs (`1–8` range) | `10` cameras: `5× 1080p @ 15 fps` (`1 s` GOP, OCR angle) + `5× 720p @ 15 fps` (overview) — or `10× 1080p @ 15 fps` (`~18–35 Mbps` ingress) | Ubuntu Server 24.04 / 26.04 LTS or Windows 11 Pro + WSL 2 | `4–8` cores (`8–16` threads; `4` cores / `8` threads min) | `16 GB` baseline (`16–32 GB` on Windows 11 with `8–12 GB` `.wslconfig` cap) | `1 TB` internal NVMe SSD (`512 GB` min; `~80–110 GiB` over 10 yrs) **+ `1 TB` external USB 3.2 Gen 2 NVMe SSD (`OSCAR_BACKUP`)** | `1 GbE` dedicated sensor VLAN |
| **Intermediate / Medium Portal** | `9–24` RPMs | `18–48` cameras (`1× 1080p @ 15 fps` OCR + `1× 720p @ 15 fps` overview per lane) | Ubuntu Server 24.04 / 26.04 LTS (preferred; required when `> 8` lanes run OCR) | `6–8` physical cores (`12–16` threads) | `16–32 GB` (`16 GB` min; `32 GB` with continual OCR) | `1–2 TB` TLC / enterprise internal NVMe SSD **+ `1–2 TB` external USB 3.2 Gen 2 NVMe SSD (`OSCAR_BACKUP`)** | Dedicated `1 GbE` sensor VLAN |
| **Type B — 50-Lane Major Port of Entry** *(covers `25–50` lanes @ `100%` OCR + optional mobile walkers)* | `50` RPMs (`25–50` range) | `100` cameras: `50× 1080p @ 15 fps` (`1 s` GOP, OCR angle) + `50× 720p @ 15 fps` (overview) (`~175–300 Mbps` ingress) | **Ubuntu Server 24.04 / 26.04 LTS bare-metal strongly recommended** *(see OS comparison below)* | `8–12` physical P-cores (`4–8` cores sufficient for alarm-only or disabled OCR) | `16–32 GB` (`16 GB` min; `32 GB` recommended for `50/50` continual OCR + page cache) | `2 TB` high-endurance internal NVMe SSD (`2–4 TB` recommended; `~0.85–1.15 TiB` over 10 yrs, `0.00 MiB` PG temp spill) **+ `2 TB` external USB 3.2 Gen 2 NVMe SSD (`OSCAR_BACKUP` in `continual` mode)** | `1–2.5 GbE`+ dedicated sensor NIC |
| **Optional Central Federation Hub ([`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub))** | Multi-site Zero-Trust tunnel + SSO | Outbound HTTPS `443` from site `oscar-tunnel` connectors | Ubuntu 24.04 / 26.04 LTS VM (cloud or on-prem, public DNS + `443`) | `2+ vCPUs` | **`8 GB` RAM** for Mode A (`--with-authentik` browser SSO console; ~`2.8 GiB` active RSS); **`4 GB` RAM** for CLI-only Mode B | `40+ GB` SSD | Public IPv4 (`TCP 80/443`, `UDP 443`) |

> **Standard Bill-of-Materials Recommendation — Attach a Dedicated `1–2 TB` External USB 3.2 Gen 2 NVMe SSD (`OSCAR_BACKUP`) on Every Physical Portal:**
> Keeping a rugged `1–2 TB` external USB 3.2 Gen 2 NVMe SSD (for example, Samsung T7 Shield or Crucial X9/X10 Pro on a dedicated `15 W` USB-C port or powered USB 3.2 hub) plugged into the server in **`continual` (`15`-minute) mode** via `/usb-backups` is strongly recommended for all physical deployments—especially `9–50` lane sites:
> 1. **Hardware-failure isolation:** Stores `AES-256-CBC` encrypted secrets and `SHA-256`-verified PostgreSQL + Parquet + JPEG packs on physically separate flash media so an internal NVMe controller failure, power surge, or OS failure never loses multi-year portal history.
> 2. **Seconds-fast, `0.0 s`-downtime pre-upgrade backups:** Whenever an `OSCAR_BACKUP` USB NVMe drive is attached, the Zero-Login GUI System Updater (`/users?tab=update`) and `oscar update --backup-first` automatically run online incremental `usb-backup sync` (`~5–20 s`, `0.0 s` portal downtime) instead of stopping the portal to rebuild a multi-tens-of-gigabyte cold `oscar-state.tar.gz` snapshot.
> 3. **Turnkey bare-metal server swap:** Pairs directly with the `54 KB` `oscar-*-autoinstall-usb-creator.zip` installer stick—boot a replacement server from the Autoinstall USB, plug in the site's existing `OSCAR_BACKUP` NVMe SSD, and restore all lanes, users, Passkeys, `.pmtiles`, and multi-year Parquet archives in one command. See [`docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md`](../../docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md).

#### Camera H.264 resolution, frame rate, GOP, and OCR optical framing recommendations

Because the settled hybrid OCR pipeline (`sensorhub-process-ocr`) detects oriented stencil/plate boxes at `640×384` and then **extracts and `AffineTransform`-deskews crops directly from the native camera frame** before `48px` CTC / `32×128` `PARSeq` recognition and split/boxed check-digit recovery (with Tier-2 full-frame DBNet capped at `1600px`), **`1920×1080` (`1080p`) @ `15 fps` with a `1 s` closed GOP** is the optimal OCR camera stream profile, paired with **`1280×720` (`720p`) @ `15 fps`** on non-OCR situational-awareness cameras:

| Camera Stream Profile | Typical H.264 Bitrate (per Camera) | Aggregate Ingress (`5` Lanes = `10` Cams / `50` Lanes = `100` Cams) | Operational & OCR Guidance |
| --- | --- | --- | --- |
| **`1920×1080` (`1080p`) @ `15 fps`**, **`1 s` (`15`-frame) closed GOP** | `~2.5–4.0 Mbps` | `~25–40 Mbps` / `~250–400 Mbps` | **Recommended standard for all Container & License Plate OCR cameras** and primary evidentiary angles. Frame lens zoom so ISO 6346 owner/serial/boxed check-digit stencils measure **`>= 24–32 px` tall** (`>= 18–24 px` for license plates) with max exposure **`<= 1/500 s`** (`<= 2 ms`) to eliminate motion blur without doubling packet rate. Supports up to `8` cameras per lane. |
| **`1280×720` (`720p`) @ `15 fps`**, `1–2 s` closed GOP | `~1.0–2.0 Mbps` | `~10–20 Mbps` / `~100–200 Mbps` | **Recommended companion stream for non-OCR overview / side-profile cameras.** Pairing `1× 1080p @ 15 fps` (OCR) + `1× 720p @ 15 fps` (overview) per lane holds 50-lane/100-camera ingress to `~175–300 Mbps` (`< 30%` of `1 GbE`) and keeps average retained JPEG size near `~90–100 KiB/frame`. |
| **`1920×1080` (`1080p`) @ `30 fps`**, `1 s` (`30`-frame) closed GOP | `~4.0–8.0 Mbps` | `~40–80 Mbps` / `~400–800 Mbps` | Reserve for un-gated high-speed (`> 25 mph / 40 km/h`) free-flow OCR lanes; roughly doubles RTSP packet rate, 24-hour MP4 grace storage, and two-pass JPEG decode work compared to `15 fps`. |
| **`2560×1440` (`1440p`) @ `15 fps`**, `1 s` closed GOP | `~4.0–6.0 Mbps` | `~40–60 Mbps` / `~400–600 Mbps` | Optional wide-FOV OCR alternative when a single distant mast camera must cover both the upper container rear stencil and lower bumper plate while keeping character height `>= 24 px`. |
| **`3840×2160` (`4K`) @ `15–30 fps`** | `~12–25+ Mbps` | Not recommended above `8–16` total cameras | Supported (`writeQueueSize: 4096`), capped at `2` cameras per lane by the `120 MP` per-event gallery ceiling. Because Tier-2 DBNet downscales full frames above `1600px`, `4K` adds `4×` decode/disk cost without improving OCR over a properly framed `1080p` sub-stream. |

Always configure **H.264 (`Main` or `High` profile, CBR or capped VBR)** with a **`1–2` second closed GOP** (`1 s` / `15` frames recommended on OCR cameras) and disable camera Dynamic FPS / Smart Codec GOP stretching (`10+ s` keyframe gaps delay live HLS startup and short-occupancy keyframe capture). When `ocrConfig` is enabled on undersized hardware, `OcrResourceGovernor` automatically defers or sheds OCR inference above `85%` host CPU load or `< 15%` free JVM heap so radiation alarm capture and adjudication are never starved.

#### Projected multi-year storage & query latency (`5` Lanes vs. `50` Lanes, `4.0.3 Beignet` Split-at-Export, Sparse Catalog, Live-Only `dailyFile` & OCR enabled)

Under measured **OSCAR 4.0.3 (Beignet)** Split-at-Export (`RAW_TELEMETRY` write-once at `1.0x` write amplification + `oscar_archive_stream_set` sparse catalog cutting `oscar_archive_schema` by `99.9%` + event-only `RAW_EVENTS -> DAILY_EVENTS -> MONTHLY_EVENTS` Parquet V2 compaction across all `25` persisted streams with `"dailyFile"` short-circuited in `archive.liveOnlyOutputNames` for `-35.4%` telemetry rows and **`0.00 MiB` PostgreSQL temp-disk spills**, `100` occupancies/lane/day, `5%–10%` radiation alarm rate, `1× 1080p @ 15 fps` OCR + `1× 720p @ 15 fps` overview camera per lane, 24-hour MP4 grace, `secondaryFrameRetentionDays = 30` pruning 4 of 5 JPEGs down to `frame-03.jpg`, and `ocrCropRetentionDays = 365`):

| Reference Deployment | Steady `oscar` / `postgres` RAM & CPU | Hot Stage PG + Year-10 Full PostgreSQL Footprint | Net Annual Growth (`Parquet + frame-03.jpg + Catalog + CSVs`) | **Year 1** Total Disk | **Year 5** Total Disk | **Year 10** Total Disk | Certified Bounded Hot/Cold Query Latency (Year 1 → Year 10) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Type A — 5 Lanes / 10 Cameras (`5/5` OCR)** | `~1.8–2.1 GiB` / `~0.11–0.35 GiB` (`0.46%` PG CPU; `0.00 MiB` spill) | `< 0.6 GiB` hot + `< 5 MiB` `oscar_archive_schema` (`~0.4–0.9 GiB` total PG Yr-10) | **`~7.6–10.6 GiB / yr`** (`~5.1–6.2 GiB` write-once telemetry + `~0.3 GiB` monthly events + `~1.8–3.6 GiB` JPEGs + `~0.45 GiB` catalog/CSV) | **`~9.0–12.0 GiB`** | **`~39–54 GiB`** | **`~77–107 GiB`** | **`11–115 ms`** (`17.94×` Nginx gzip, `115 ms` live `dailyfile-slice`, `142–165 ms` filtered Event Log on Win 11 WSL 2); `365d` report `< 1–2 s` |
| **Type B — 50 Lanes / 100 Cameras (`50/50` OCR)** | **`2.36 GiB`** (`45.8%` CPU) / **`365.6–645.6 MiB`** (`0.26–1.88%` CPU; `0.00 MiB` spill) | `< 1.2 GiB` hot + `~13–25 MiB` `oscar_archive_schema` (`~1.5–4.0 GiB` total PG Yr-10 incl. `oscar_event_locator`) | **`~80–110 GiB / yr`** (`~56–68 GiB` write-once telemetry + `~1.5–2.0 GiB` monthly events + `~18–36 GiB` JPEGs + `~4.0 GiB` catalog/CSV) | **`~91–122 GiB`** | **`~413–564 GiB`** | **`~0.81–1.11 TiB`** | **`12.2–28.1 ms` ConSys p50**, **`39.91×` Nginx gzip**, **`11.0 ms` live `dailyfile-slice`**, **`265–332 ms` O(1) across `1.747M` alarms (`off=405..1.5M`)**, **`17 s` 31d `StatisticsOutput`** |
| **Per Mobile Detector (`RS-350` Backpack / `Kromek D5` Walker)** | `< 20 MiB` JVM incremental | `0` rows in `ONLY oscar.obs` (`PARQUET_PRIMARY` allowlisted) | **`~1.5–4.4 GiB / yr`** (`8h/day` patrol) or **`~4.4–13 GiB / yr`** (`24/7` continuous 1,024-ch spectra + 1 Hz GPS in `RAW_TELEMETRY`) | `~1.5–13 GiB` | `~7.5–65 GiB` | `~15–130 GiB` | Bounded `<= 24 h` `/map` patrol-track replay; `< 50 ms` live `/lane-view` spectrum |

*(See [`docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md`](../../docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md#3-multi-year-system-resources--performance-projections-5-lane--50-lane-reference-deployments-with-option-a-split-at-export--hybrid-ocr) for the full Day 1 → Year 10 subsystem breakdown.)*

#### Native Ubuntu Server 24.04 & 26.04 LTS vs. Windows 11 + WSL 2 at scale

Under sustained **50-lane + 100-camera** `PARQUET_PRIMARY` operation on **OSCAR 4.0.3 (Beignet)** (`JDK 25 LTS` + `-XX:+UseCompactObjectHeaders` + G1GC idle-heap uncommitting inside `-Xms1g -Xmx6g` + PostgreSQL 19.0 + `liveOnlyOutputNames: ["dailyFile"]`), the `oscar` container holds steady at **`2.36 GiB` RAM and `45.8%` CPU** (down `-71%` CPU and `-21%` RAM from `v3.12.2`) while `postgres` holds at **`365.6 MiB` RAM (`645.6 MiB` at `236.1M`-row 34-day staging scale) and `0.26–1.88%` CPU** with **`0.00 MiB` PostgreSQL temp-disk spills** (`0` spilling queries). Both host platforms pass full functional and endurance validation, with an important architectural difference at high lane counts:

- **Ubuntu Server 24.04 & 26.04 LTS (native Linux Docker bridge + native `ext4`/ZFS NVMe):** Delivers metronome-steady `200 ms` (`5 Hz`) RPM sample ingestion across all `50` lanes with zero TCP reader bunching (`45.8%` steady OSCAR CPU, `0.26–1.88%` PostgreSQL CPU, **`12.2–28.1 ms`** ConSys p50, **`39.91×`** Nginx gzip, **`11.0 ms`** live `dailyfile-slice`, **`265–332 ms`** O(1) deep-offset queries across `1.747M` alarms / `236.1M` rows, and **`17 s`** full 31-day `StatisticsOutput`). **Choose Ubuntu Server 24.04 or 26.04 LTS bare-metal for `25–50+` lane portals, `50–100` camera deployments, or `> 8` OCR lanes.**
- **Windows 11 + Docker Desktop / WSL 2:** Routes inbound sensor TCP streams through Docker Desktop's user-space network proxy and virtualized Hyper-V/`9p` storage layers (mitigated by `ParquetArchiveReader.isPathOn9pMount()` and `Local9pParquetCache`'s bounded `2–8 GiB` native `ext4` cache). **Windows 11 + WSL 2 is well-suited for Type A (`1–8` lane, e.g. `5–6` lane) portals with `100%` per-lane OCR (`2.08 GiB` `oscar` RAM, `114.8 MiB` `postgres` RAM at `0.46%` CPU, `0.00 MiB` temp spills, `-41%` lower peak CPU vs. `3.12.2`, `17.94×` Nginx gzip, and zero `5 Hz` RPM sample bunching)** while federating higher-density portals onto an Ubuntu Server 24.04 / 26.04 LTS bare-metal HQ node (`25–50` lanes @ `100%` OCR). If Windows 11 is required above `20` non-OCR lanes, use a desktop/workstation CPU with `8–12` physical performance cores, `32 GB` host RAM (`16–20 GB` assigned to `%USERPROFILE%\.wslconfig`), dedicated internal NVMe storage (never external USB drives for active volumes), and run `.\oscar.bat prepare-host`.

### Windows 11 unattended server preparation

Windows 11 desktops and mobile workstations ship with `Balanced` power defaults that can suspend
idle sessions, trigger S0 Low Power Idle (Modern Standby) when the display turns off, throttle AC
processor Energy Performance Preference (`PERFEPP > 0`), suspend
close-lid laptops, power down USB 3 buses/USB Gigabit Ethernet adapters/external USB SSDs, and
allow unbounded `vmmemWSL` memory/CPU growth. Before initializing a 24/7 OSCAR deployment on
Windows 11, assign the host's network-governed static IPv4 address (or configure a site router DHCP
reservation) so DHCP lease rotation cannot change the server IP embedded in `tls/server.crt`, then
run `configure-windows-host.ps1` (directly or through `oscar.bat`) from an Administrator Windows
PowerShell 5.1 window:

```powershell
.\oscar.bat host-check
.\oscar.bat prepare-host
```

Standalone invocation supports JSON output, strict non-zero audit exit codes, explicit `.wslconfig`
overrides (including opt-in `-WslNetworkingMode mirrored` on dedicated site LAN hosts without
conflicting corporate VPNs/Hyper-V switches), DHCP-reservation acknowledgement (`-AllowDhcpAddress`), and idempotent OpenSSH
`administrators_authorized_keys` public-key enrollment with `SYSTEM` + `Administrators` ACLs
(inheritance disabled):

```powershell
.\configure-windows-host.ps1 -Mode apply -ConfigureLanHttpsFirewall -AuthorizeSshPublicKeyFile C:\staging\operator.pub
.\configure-windows-host.ps1 -Mode check -Strict -Json
```

`-Mode apply` sets AC and DC sleep, unattended-sleep, hibernate, disk spin-down, and display-idle
timeouts to `0` (Never — preventing Windows S0 Modern Standby `Kernel-Power 506` entry on display
power-off), sets AC-only processor scheduling (`PROCTHROTTLEMIN=100%`, `PROCTHROTTLEMAX=100%`,
`PERFEPP=0` Maximum Performance, and boost enabled while leaving DC battery profiles untouched), disables hibernation and Fast Startup unless `-KeepHibernate` is requested, sets laptop
lid-close action to `Do nothing`, disables USB selective suspend and USB 3 Link Power Management,
turns off PCIe Link State Power Management (ASPM), clears WMI `MSPower_DeviceEnable` power-off flags
across USB controllers/storage/network devices, disables physical network-adapter power saving with
`-NoRestart` so active SSH sessions stay connected, enables `CrashControl` `AutoReboot=1` with
kernel/automatic crash dump retention (`CrashDumpEnabled=7` if disabled), configures `sshd` and
`w32time` for `Automatic` startup, sets `NoAutoRebootWithLoggedOnUsers=1`,
`AlwaysAutoRebootAtScheduledTime=0`, and `AUOptions=3` for Windows Update, sets Win32
`LongPathsEnabled=1` for tools that inspect deep retained-media paths, writes a hardware-proportional
`%USERPROFILE%\.wslconfig` (`memory`, `processors`, `swap=4GB`, `[experimental]` `sparseVhd=true` + `autoMemoryReclaim=gradual` so Docker Desktop automatically reclaims freed `ext4.vhdx` blocks back to Windows NTFS over multi-year runs, plus optional `networkingMode` when
`-WslNetworkingMode` is explicitly passed) when none exists so `vmmemWSL`
reserves CPU and RAM headroom for Windows/Hyper-V/drivers (existing `.wslconfig` files are preserved
unless `-ForceWslConfig`, `-WslMemoryGb`, `-WslProcessors`, or `-WslNetworkingMode` is supplied), disables Docker Desktop
idle Resource Saver (`UseResourceSaver=false`), and registers two Scheduled Tasks alongside
`AutoStart=true`:

- `OSCAR-DockerDesktop-BootStart` (`AtStartup` `+10s`, `LogonType=S4U`, `RunLevel=Highest`) invokes
  an ACL-protected `%ProgramData%\OSCAR\start-docker-prelogin.ps1` (`SYSTEM` and `Administrators`
  only, inheritance disabled) to launch the Docker Desktop engine (`docker desktop start --detach`)
  in Session 0 without storing credentials, allowing `restart: unless-stopped` OSCAR containers to
  recover automatically after a cold power-loss or crash reboot even before anyone signs in on the
  physical console.
- `OSCAR-DockerDesktop-AutoStart` (`AtLogOn`, `LogonType=Interactive`) complements Windows 11
  Automatic Restart Sign-On (ARSO) when maintenance restarts sign the installing administrator back
  in behind a locked screen.

First-time Docker Desktop installation and license acceptance still require an interactive
administrator desktop session once; after `prepare-host` is run under that administrator account,
both cold-boot pre-logon recovery and routine SSH administration operate without manual console
sign-in. `host-check` also audits primary physical LAN IPv4 `PrefixOrigin` (`network-address-stability`),
warning if DHCP is active unless `-AllowDhcpAddress` is passed for networks governed by router DHCP
reservations, as well as `wsl2-sparse-vhd` (`[experimental] sparseVhd=true`), `gateway-tls-cert` (`<= 30 d` WARN, `<= 7 d`/expired FAIL), and `postgres-xid-headroom` (`age(datfrozenxid)`). On trusted site LANs where newly connected USB or PCIe Ethernet adapters default to
Windows' `Public` firewall profile (which blocks inbound Docker Desktop port publishing on `443`),
pass `-ConfigureLanHttpsFirewall` (or `.\oscar.bat prepare-host -ConfigureLanHttpsFirewall`) to
switch connected wired `802.3` Ethernet adapters to `Private` and configure a scoped
`OSCAR-HTTPS-Gateway-In` rule (`TCP 443,80`, `Private,Domain`, `LocalSubnet` and the RFC 6598 Tailscale carrier-grade NAT range).

### Ubuntu 24.04 & 26.04 LTS unattended server preparation, hotel-room staging & air-gapped cutover

Ubuntu Server 24.04 and 26.04 LTS default to a `100 GiB` `ubuntu-lv` root logical volume even on multi-terabyte NVMe drives, offer a Snap-confined `docker` installer checkbox that breaks bind mounts, leave `unattended-upgrades` or desktop sleep targets unguarded, and can stall boot for 120 seconds on air-gapped multi-NIC portals without internet or DHCP. Run `configure-ubuntu-host.sh` through `oscar.sh` before or after `init` (and see [UBUNTU_FIELD_SETUP_GUIDE.md](../../docs/UBUNTU_FIELD_SETUP_GUIDE.md) plus `ubuntu/` for declarative `autoinstall`, Netplan, and Ansible templates, bootable USB links, and unknown-IP sensor discovery):

```sh
sudo bash oscar.sh host-check
sudo bash oscar.sh prepare-host --expand-lvm --configure-ufw
```

`host-check` audits Ubuntu LVM headroom, Docker/Compose health, `gateway-tls-cert` expiration (`<= 30 d` WARN, `<= 7 d`/expired FAIL), `postgres-xid-headroom` (`age(datfrozenxid)`), SSH hardening, and network stability. In `compose.yaml` and `.env.example`, OSCAR tunes PostgreSQL 19.0 (`shm_size: 256m`, `shared_buffers=512MB`, `work_mem=32MB`, `random_page_cost=1.1`, `effective_io_concurrency=64`, `io_method=worker`, `io_max_workers=6`, `io_combine_limit=256kB`, `wal_compression=lz4`, preventing parallel maintenance from exhausting `/dev/shm`), prunes `~112 MiB` of unused foreign-arch JavaCPP/FFmpeg native JARs (`oscar-4.0.3.zip`: `588 MiB -> 476 MiB`), and configures JDK 25 LTS `OSCAR_JAVA_OPTS` with compact object headers and G1GC concurrent periodic idle-heap uncommitting (`-XX:+UseCompactObjectHeaders -XX:G1PeriodicGCInterval=300000 -XX:+G1PeriodicGCInvokesConcurrent -XX:MinHeapFreeRatio=15 -XX:MaxHeapFreeRatio=35` — empirically selected over Generational ZGC after live 50-lane Ubuntu testing measured `2.36 GiB` RAM and `45.8%` CPU on G1GC vs. `6.54 GiB` RAM and `327.5%` CPU on ZGC, while `-XX:AOTCache` is omitted because OpenJDK 25 disables non-system class archiving under `org.sensorhub.utils.NativeClassLoader`).

When pre-staging a server off-site (for example, on hotel Wi-Fi/DHCP with the site schematic in hand before traveling to an offline, no-DHCP portal):

```sh
sudo bash oscar.sh identify-nics --watch      # plug/unplug a cable to label physical RJ45 ports
sudo bash oscar.sh stage-site-network         # stages /etc/oscar/staged-netplan/90-oscar-site.yaml without dropping hotel DHCP
sudo bash oscar.sh init                       # embeds both current & staged site static IPs into tls/server.crt
# ...after arriving on-site and connecting switch cables:
sudo bash oscar.sh apply-site-network         # backs up DHCP Netplan, applies static IPs, refreshes TLS SANs & verifies health
sudo bash oscar.sh discover-devices --interface enp2s0   # optional: scan wire for unknown camera/RPM IPs
```

## Administrative CLI

Use `oscar.bat` on Windows and `oscar.sh` on Ubuntu. The Windows launcher invokes Windows
PowerShell 5.1 (`powershell.exe`); PowerShell 7 is not required.

Opening either launcher with no arguments starts a persistent `oscar>` administration menu. On Windows, double-clicking `oscar.bat` requests UAC elevation automatically; an Administrator Windows PowerShell 5.1 window does not need to be opened first. On graphical Ubuntu, opening the executable `oscar.sh` starts the menu in a terminal. Desktop file-execution policy varies, so direct terminal commands remain the supported fallback. Ubuntu Server has no graphical launcher and is administered from its terminal.

The menu accepts the same command and options shown below. For example, enter `init`, `status`, `logs -Service postgres -Follow` on Windows, or `logs --service postgres --follow` on Ubuntu. Enter `exit` to close the menu. Supplying arguments directly bypasses the menu, preserving automation compatibility.

| Action | Windows | Ubuntu |
| --- | --- | --- |
| Initialize | `oscar.bat init` | `sudo bash oscar.sh init` |
| Check prerequisites | `oscar.bat check` | `sudo bash oscar.sh check` |
| Audit host power/LVM/NIC readiness | `oscar.bat host-check` | `sudo bash oscar.sh host-check` |
| Apply unattended server settings | `oscar.bat prepare-host` | `sudo bash oscar.sh prepare-host --expand-lvm` |
| Identify physical NIC ports | Not applicable | `sudo bash oscar.sh identify-nics --watch` |
| Stage / apply / roll back static site IPs | Not applicable | `sudo bash oscar.sh stage-site-network` / `apply-site-network` / `rollback-network` |
| Discover unknown RPM & camera IPs | Not applicable | `sudo bash oscar.sh discover-devices --interface NIC` |
| Refresh self-signed TLS SANs after IP change | Not applicable | `sudo bash oscar.sh refresh-tls` |
| Verify offline media | `oscar.bat verify` | `sudo bash oscar.sh verify` |
| Start | `oscar.bat start` | `sudo bash oscar.sh start` |
| Stop | `oscar.bat stop` | `sudo bash oscar.sh stop` |
| Restart | `oscar.bat restart` | `sudo bash oscar.sh restart` |
| Status | `oscar.bat status` | `sudo bash oscar.sh status` |
| Logs | `oscar.bat logs` | `sudo bash oscar.sh logs` |
| Upgrade | `oscar.bat upgrade` | `sudo bash oscar.sh upgrade` |
| Coordinated backup | `oscar.bat backup` | `sudo bash oscar.sh backup` |
| Verify backup | `oscar.bat backup-verify -BackupId ID` | `sudo bash oscar.sh backup-verify ID` |
| Archive status | `oscar.bat archive status` | `sudo bash oscar.sh archive status` |
| Archive integrity | `oscar.bat archive verify` | `sudo bash oscar.sh archive verify` |
| Retention holds | `oscar.bat archive hold list` | `sudo bash oscar.sh archive hold list` |
| Ephemeral Training Sandbox (`:8444`) | `oscar.bat sandbox start\|extend\|status\|reset\|stop` | `sudo bash oscar.sh sandbox start\|extend\|status\|reset\|stop` |

Directly invoked mutating commands require an elevated Windows PowerShell 5.1 window on Windows or root privileges on Ubuntu. The Windows menu obtains elevation through UAC, and the Ubuntu menu invokes `sudo` when a selected command requires it.

`start`, `stop`, and `restart` never build or download images. `init` and `upgrade` may prepare missing images for a connected release. After building the local OSCAR/PostGIS images, setup rechecks the complete inventory and pulls the gateway only if it is still absent; an already-cached pinned gateway therefore does not create an unnecessary registry or credential-helper dependency. If `offline-images.tar` is present, every mutating setup run re-verifies the exact bundle inventory against the co-packaged `SHA256SUMS` and loads that checksum-verified archive even when same-version tags already exist locally. It never substitutes a stale local image for the selected bundle and fails if any required image remains unavailable afterward. Because the manifest is bundled and unsigned, this is an integrity check, not publisher or release-origin authentication. Sites that require origin authentication must verify the outer ZIP against an independently trusted detached signature or provenance attestation before offline transfer.

On Windows, connected setup builds the two release-local images with explicit
`docker build` contexts after validating the deployment paths. This avoids the
Docker Compose 5.6/Buildx 0.37 filesystem-entitlement regression that can
misclassify an in-tree Dockerfile and request an unavailable `fs.read` approval.
OSCAR does not disable Bake filesystem checks globally or grant wildcard host
filesystem access; the image tags, release version argument, and PostgreSQL
platform remain identical to `compose.yaml`.

Use the launchers for a complete stop or restart rather than issuing an unscoped multi-service
`docker compose stop` or `docker compose restart`. The supported launchers stop the gateway first,
wait for OSCAR to finish its bounded journal/module shutdown while PostgreSQL remains available,
and stop PostgreSQL last. Restore uses the same dependency-safe order before replacing state.

Offline releases are published in two Windows x86-64 profiles:

- `offline-full` contains OSCAR images plus the approved Docker Desktop and WSL installers.
- `offline-images` contains OSCAR images only and requires Docker Desktop, WSL 2, and Docker Compose to be installed and running already.

Initialization defaults to `-Prerequisites auto`, which uses a working existing Docker installation and only launches bundled installers when Docker is unavailable. Use `-Prerequisites existing` to prohibit prerequisite installation, or `-Prerequisites bundled` to explicitly permit the bundled fallback. Official offline release media and bundled prerequisites are Windows-only. Supported Ubuntu deployments use a connected release with Docker Engine/Compose already installed; Bash `--prerequisites bundled` support is only for a separately qualified, site-prepared `.deb` set and is not built, validated, or published by the release workflow.

## Initial setup options

The defaults are hostname `oscar.local`, HTTPS port `443`, and a self-signed certificate. Setup asks for an administrator password of at least 14 characters, generates unique database credentials, validates TLS, and starts the deployment. For a new self-signed installation, setup automatically adds active non-container LAN IPv4 addresses, active Tailscale IPv4/IPv6 addresses, and the connected Tailscale MagicDNS name (when discoverable) to the certificate. It prints every covered client URL when initialization completes. Ordinary SLAAC privacy IPv6 addresses are intentionally excluded because they rotate before the certificate expires; add a site-stable IPv6 address explicitly when required.

With the default HTTPS port, entering the configured hostname without a scheme is supported: the gateway redirects the browser from HTTP to HTTPS while preserving the requested path. Deployments using a nonstandard HTTPS port must include that port in the URL printed by setup.

Windows example with an imported certificate:

```powershell
.\oscar.bat init -Hostname oscar.example.org -Port 443 `
    -TlsMode import -CertificatePath C:\certs\server.crt `
    -PrivateKeyPath C:\certs\server.key
```

Windows self-signed LAN/Tailscale example with additional stable names:

```powershell
.\oscar.bat init -Hostname oscar-site.example.org -Port 443 `
    -TlsSan 198.51.100.20,oscar-site.example-tailnet.ts.net
```

Ubuntu equivalent:

```sh
sudo bash oscar.sh init --hostname oscar.example.org --port 443 \
    --tls-mode import --certificate /secure/server.crt \
    --private-key /secure/server.key
```

Ubuntu self-signed LAN/Tailscale example with additional stable names:

```sh
sudo bash oscar.sh init --hostname oscar-site.example.org --port 443 \
    --tls-san 198.51.100.10 \
    --tls-san oscar-site.example-tailnet.ts.net
```

`--tls-san` is repeatable on Ubuntu. `-TlsSan` accepts a comma-separated list on Windows. Automatic
network SAN discovery is enabled only for newly generated self-signed certificates. Use
`--no-auto-network-sans` or `-NoAutoNetworkSans` when a deliberately hostname-only certificate is
required. Container bridge, Docker, WSL, loopback, and link-local addresses are excluded. If
Tailscale is enabled after initialization, replace the certificate through the controlled
certificate-renewal process or initialize with the expected stable Tailscale IP/MagicDNS name
explicitly; do not edit a certificate in place.

By default, setup maps the hostname only on the OSCAR host. Use `-SkipHostsEntry` or `--skip-hosts-entry` to leave local host resolution unchanged. Site DNS or a hosts entry is still required on every workstation that connects to OSCAR.

`server.crt` must be a PEM certificate or chain. `server.key` must be its matching unencrypted PEM private key. The certificate subject alternative names must contain every DNS name or IP address used to reach OSCAR.

For an isolated deployment, administrators may use a deployment-specific certificate authority and install only its public certificate on workstations. Never place the certificate-authority private key in this release directory, a container, or a diagnostic bundle.

### LAN and Tailscale client trust

The generated self-signed `tls/server.crt` is public and may be copied to operator workstations. An
imported certificate already chaining to a workstation-trusted issuer needs no additional import. Verify the certificate's
SHA-256 fingerprint against the value obtained directly from the OSCAR host before trusting it.
Never copy `tls/server.key`. Installing the public certificate trusts only this deployment's
self-signed identity; it does not make an unlisted hostname or IP valid.

- Windows client, from an elevated PowerShell window:
  `certutil -addstore -f Root .\server.crt`
- Ubuntu client: copy it to `/usr/local/share/ca-certificates/oscar-site.crt`, then run
  `sudo update-ca-certificates`. For Chrome or Chromium on Linux (which reads NSS `~/.pki/nssdb`
  rather than `/etc/ssl/certs`), also import it once per desktop user:
  `certutil -d "sql:$HOME/.pki/nssdb" -A -t "CT,C,C" -n "OSCAR Site" -i ./server.crt` (`libnss3-tools`).
- macOS client: run
  `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ./server.crt`
  (or use Keychain Access to add `server.crt` to the System keychain and mark it **Always Trust**),
  after verifying the fingerprint. Note that Apple macOS and iOS enforce a maximum `825`-day
  validity period on leaf TLS server certificates (`ERR_CERT_VALIDITY_TOO_LONG`); see the site
  Root CA snippet below whenever macOS/iOS browsers or Touch ID / Face ID Passkeys are used on a LAN.

### Enabling local and LAN WebAuthn Passkeys (multi-node hostnames, DNS/hosts & TLS trust)

Browser WebAuthn Passkeys (`navigator.credentials.create` / `navigator.credentials.get`) enforce two
strict browser-side prerequisites that do not apply to local PBKDF2 password sign-in:

1. **A domain name (not a raw IP literal):** Opening `https://198.51.100.10/` continues to support
   username + password sign-in (including phone-free facilities), but browsers disable WebAuthn on
   IPv4/IPv6 literals. Always open OSCAR via a domain name such as `https://oscar.local`,
   `https://gate-north.site.internal`, or `https://gate-south.site.internal`. When operating **multiple OSCAR servers on the
   same LAN**, give each node its own distinct hostname during `init` (for example,
   `sudo bash oscar.sh init --hostname gate-north.site.internal` on node 1 and
   `.\oscar.bat init -Hostname gate-south.site.internal` on node 2) so host entries, TLS certificates, and Passkey
   relying-party IDs (`rpId`) never collide.
2. **A trusted HTTPS certificate without bypassed browser warnings:** Clicking past an untrusted
   certificate warning puts Chrome, Edge, and Safari into a degraded TLS state that blocks Passkey
   registration and sign-in. Complete the three steps below once per site so Passkeys work both
   locally on the host and across every LAN workstation or phone:

- **Step 1 — Resolve the node's domain name locally and across the LAN:**
  - *On the OSCAR host itself (offline-ready):* `oscar init` automatically maps `127.0.0.1 <hostname>`
    in `/etc/hosts` (`C:\Windows\System32\drivers\etc\hosts` on Windows) so local Passkey sign-in works
    even when the LAN cable is unplugged.
  - *Whole-LAN (recommended for multiple laptops and phones):* Add Local DNS (`A`) records on the site
    router or internal DNS server mapping each node's hostname to its static LAN IP (for example,
    `gate-north.site.internal -> 198.51.100.10` and `gate-south.site.internal -> 198.51.100.20`).
  - *Per-workstation fallback (air-gapped LAN without router DNS access):* Map the hostname(s) in each
    client workstation's `hosts` file:
    - macOS / Linux: `printf '198.51.100.10\tgate-north.site.internal\n198.51.100.20\tgate-south.site.internal\n' | sudo tee -a /etc/hosts`
    - Windows (elevated PowerShell):
      `Add-Content -Path C:\Windows\System32\drivers\etc\hosts -Value "198.51.100.10`tgate-north.site.internal"; ipconfig /flushdns`
- **Step 2 — Issue an `<= 825`-day LAN Root-CA certificate when macOS/iOS clients or multiple nodes are present (optional on Windows/Linux-only single nodes):**
  Generate a one-time site Root CA (`oscar-lan-root-ca.crt`), sign an `820`-day leaf certificate
  containing all DNS and IP Subject Alternative Names (`SAN`s) for each node, and shred the Root CA
  private key immediately so no extra secret needs to be stored:
  ```sh
  openssl req -x509 -newkey rsa:4096 -sha256 -nodes -days 3650 \
    -subj "/O=OSCAR Local Deployment/CN=OSCAR Local LAN Root CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout ca.key -out oscar-lan-root-ca.crt
  openssl req -newkey rsa:3072 -nodes -subj "/CN=gate-north.site.internal" -keyout server.key -out server.csr
  printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:gate-north.site.internal,DNS:oscar.local,DNS:localhost,IP:198.51.100.10,IP:127.0.0.1\n' > server.ext
  openssl x509 -req -in server.csr -CA oscar-lan-root-ca.crt -CAkey ca.key -CAcreateserial \
    -out leaf.crt -days 820 -sha256 -extfile server.ext
  cat leaf.crt oscar-lan-root-ca.crt > server.crt
  shred -u ca.key 2>/dev/null || rm -f ca.key
  ```
  Pass `--tls-mode import --certificate server.crt --private-key server.key` during `init`, or to
  rename an **existing** deployment without re-initializing or losing data: update
  `OSCAR_HOSTNAME=gate-north.site.internal` in `.env`, copy `server.crt` and `server.key` into `tls/`, update
  `127.0.0.1 gate-north.site.internal` in the host's `hosts` file, and run
  `docker compose up -d --force-recreate gateway`.
- **Step 3 — Trust the public certificate (`oscar-lan-root-ca.crt` or `tls/server.crt`) once on each client device:**
  Use `certutil -addstore -f Root .\oscar-lan-root-ca.crt` on Windows, `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain oscar-lan-root-ca.crt` on macOS, `update-ca-certificates` + `certutil -d "sql:$HOME/.pki/nssdb"` on Linux, or on **Android (11–17 / Pixel & Samsung)** download `oscar-ca-certificate.crt` (must have `CA:TRUE`) to **Downloads**, install it under **Settings -> Security & privacy -> Other settings (if shown) -> More security & privacy -> Encryption & credentials -> Install a certificate -> CA certificate** (Samsung: **Install from device storage -> CA certificate**), and then open **Settings -> Apps -> Chrome -> Force stop** and reopen OSCAR in a new tab until the warning icon (`⚠️`) disappears. One shared `oscar-lan-root-ca.crt` trusts every OSCAR node signed by that batch. Because WebAuthn scopes Passkeys to the exact domain (`rpId`), a Passkey enrolled at `https://gate-north.site.internal` signs in locally and across the LAN via `https://gate-north.site.internal`; if the same user also connects through a public Zero-Trust tunnel domain (`https://site.example.org`), they simply click **Add a Passkey or Security Key** once on that tunnel URL under the same OSCAR account.

For ordinary LAN operation, create a site DNS record pointing the configured hostname at the
OSCAR host's static address. A per-workstation hosts entry is an acceptable isolated-test fallback,
but it does not scale and must map the same hostname that appears in the certificate. Direct access
such as `https://198.51.100.10/` requires that exact IP SAN; accepting a warning for a certificate
issued only to `oscar.local` is not a supported substitute.

The gateway publishes the configured HTTPS port on the host interfaces by default. Scope the host
and upstream firewalls to permit that TCP port from authorized LAN subnets and, when used, the
Tailscale interface/tailnet only; do not expose it through a WAN port-forward. TCP port 80 is used
only for the hostname-to-HTTPS redirect and may remain blocked when clients use the printed HTTPS
URLs directly. On Windows, approve Docker Desktop access only for the intended network profile.

For Tailscale access, prefer the stable MagicDNS name and include it explicitly when it is not
discoverable during setup. Direct Tailscale-IP access is supported when the printed certificate
URL contains that IP. Tailscale connectivity does not distribute OSCAR's certificate trust: each
client must still trust `server.crt`, or the deployment must import a certificate already trusted
by those clients. Restrict Tailscale ACLs separately so only authorized operators can reach the
OSCAR HTTPS port.

## Windows offline installation

Extract the offline ZIP into a local NTFS directory. From an Administrator Windows PowerShell 5.1
(`powershell.exe`) window:

```powershell
.\verify-bundle.ps1
.\oscar.bat init
```

The equivalent CLI command is `oscar.bat verify`. Verification requires the exact bundle inventory:
every allowed regular payload file appears once in `SHA256SUMS`, every listed digest matches, only
OSCAR's closed non-executable runtime state paths (`.env`, `.oscar-init-state`,
the four `secrets/*.txt` files, `tls/server.{crt,key}`, and
`pre-restore-<id>` credential backups) may exist outside `SHA256SUMS` after initialization, and no
extra, linked, reparse-point, aliased, or prefix-colliding path is accepted. OSCAR records a receipt
for audit, but every later mutating `init` or `upgrade` repeats the full pass before it can execute a
bundle payload. Routine non-setup commands do not perform full bundle verification; run `verify`
explicitly whenever post-installation tampering is suspected.

The full artifact can launch only the unique, allowlisted and checksum-covered installer paths named by its manifest
when WSL or Docker Desktop is missing. An extra wildcard-matching installer is rejected rather than
selected. The images-only artifact must be initialized with a working existing runtime:

```powershell
.\oscar.bat init -Prerequisites existing
```

If an installer requires a restart, restart Windows and run `oscar.bat init` again. When `init` runs
with `-NonInteractive` or from an OpenSSH Session-0 shell, OSCAR passes `--quiet` (never
`--accept-license`) to the bundled Docker Desktop installer so it cannot block on an unseen
Session-0 completion dialog, then stops cleanly whenever a Windows feature restart or interactive
desktop Docker Desktop launch/license acceptance is required.

The offline CLI does not contact package repositories or container registries. Docker Desktop
licensing must be reviewed and accepted independently by the deploying organization; OSCAR does not
accept that agreement. A required installer restart is also an explicit administrator acceptance
step before setup is resumed.

## Logs

The default displays the last 200 lines from all services and exits:

```powershell
.\oscar.bat logs
```

Select a service and optionally follow it:

```powershell
.\oscar.bat logs -Service oscar -Tail 500
.\oscar.bat logs -Service postgres -Follow
.\oscar.bat logs -Service gateway
```

Ubuntu uses `--service`, `--tail`, and `--follow`.

## Persistent state and secrets

Initialization creates:

```text
.env
secrets/oscar-admin-password.txt
secrets/oscar-db-password.txt
secrets/postgres-bootstrap-password.txt
secrets/backup-key.txt
tls/server.crt
tls/server.key
```

Docker Compose mounts secrets read-only. On Ubuntu, the setup CLI makes `secrets` and `tls` mode `0700`, with contained files readable by the deliberately non-root services. On Windows, it restricts the directories to the installing administrator and `SYSTEM` while preserving container-readable, read-only mounts. During a fresh `init`, as soon as OSCAR hashes the initial administrator password into `/var/lib/oscar/config.json` (`PBKDF2WithHmacSHA256`, 310,000 iterations), setup overwrites `secrets/oscar-admin-password.txt` with a non-empty `# CONSUMED_AT_INIT: <UTC>` marker so the plaintext bootstrap password does not remain on disk (unless `OSCAR_KEEP_BOOTSTRAP_SECRET=true` is explicitly exported for automated test harnesses).

### Authentication, offline Passkeys, persistent sessions, SSO & remote-access tunnel

OSCAR 4.0.3 manages operator and service identities without requiring command-line edits or external internet access:

1. **Persistent "Stay Signed In Until Logout" Sessions & High-Throughput Auth Hardening:** Fresh configurations default `idleTimeoutSeconds = 0`, `absoluteTimeoutSeconds = 0`, `persistSessions = true`, and `allowKeepSignedIn = true` (`persistentCookieMaxAgeSeconds = 31536000`). Only SHA-256 digests of active `OSCAR_SESSION` cookies are stored in `/var/lib/oscar/.moduledata/oscar-identity.json` (`0600`), bounded by an automatic per-user session cap so long-running headless/kiosk clients never cause unbounded identity-store growth, while a short-TTL verified Basic Auth credential cache eliminates redundant 310,000-iteration PBKDF2 hashing on burst API/MQTT polling without caching failed logins. Dedicated gatehouse workstations stay signed in across browser restarts, host reboots, and `oscar upgrade` until the user clicks **Log Out** or an administrator disables/revokes the account. Shared shift kiosks can switch to timed sessions (for example, `30m` idle / `8h` max) in **Users & Access -> Sign-In & SSO Policy**.
2. **Non-IT Users & Access Console (`/users` in OSCAR Viewer):**
   - **Self-Service Account, Offline Passkeys, Passwords & Tunnel Independence:** Every signed-in user can register phishing-resistant WebAuthn / FIDO2 Passkeys (`ES256` and `RS256` — Windows Hello, Touch ID, Face ID, or USB/NFC hardware security keys such as YubiKey) verified 100% locally by OSCAR with zero internet dependency, or update their local PBKDF2 password (`>= 14` characters) for phone-free facilities. **OSCAR local passwords and remote Zero-Trust WireGuard tunnel credentials are two separate, independent authentication layers**: changing a user's OSCAR password does not affect remote tunnel connectivity (`oscar-tunnel` maintains its own persistent WireGuard node key inside `$STORAGE_ROOT/remote-access/state/`). WebAuthn requires opening OSCAR via a domain name (`https://oscar.local` or your site DNS / Federation Hub hostname) rather than a raw IP address.
   - **Users, Roles, Bulk CSV Enrollment & 1-Tap QR Startup Invites:** Administrators create, disable, reset, sign out, or delete individual `Administrator`, `Operator`, and read-only `Viewer` accounts (with last-admin lockout protection), or click **Bulk Enroll (CSV / Paste)** to upload or paste a roster (`username, role, display_name, views`) of up to 500 users at once. For every enrolled user, OSCAR generates a ready-to-send startup text message, a printable handout card, a single-use QR code & setup link (`/login/enroll?token=oscar_inv_...` — read-only on `GET` so SMS/chat link-preview bots never burn the invite, letting the user register a 1-tap Passkey or set their private password and land directly in their assigned Operational View), AND a readable fallback code for phone-free workstations (`/login/password-change`). `Operator` and `Viewer` accounts can be restricted to specific **Operational Views** (enforced both in `BasicSessionAuthenticator` for `/view/<slug>` and in OSCAR Viewer).
   - **Scoped Federation Service Tokens (`oscar_fed_<shortId>_<secret>`) & Where to Use Them:** Administrators mint revocable `Viewer` or `Operator` tokens on the monitored node in **Users & Access -> Federation Tokens**, then open **Servers (`/servers?auth=bearer`)** on the monitoring/HQ OSCAR Viewer (or click **Open Servers Page (Federation Token Mode)** directly from the token banner) to paste the token into **Add Server -> Authentication Method: Federation Service Token** (`HTTPS`, port `443`), authenticating both ConSys/Bucket HTTP `Bearer` requests and HiveMQ WebSocket MQTT (`svc-fed-<shortId>`) without sharing human passwords.
   - **Optional Corporate OIDC + PKCE & Trusted Zero-Trust Tunnel SSO:** Sites connected to an enterprise IdP (Entra ID, Okta, Keycloak) or the turnkey self-hosted [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub) (Headscale WireGuard mesh + Caddy HTTPS + Authentik SSO on Docker Compose) can enable OIDC + PKCE (`Sign in with Organization SSO` on `/login`, JWKS signature validation, optional private-CA PEM trust via `oidcTrustedCaCertificatePath`, IdP group-to-role mapping for `oscar-admins` / `oscar-operators`, and an optional **External SSO Admin Console URL** surfaced as a 1-click **Open Federated User Console** shortcut on `/users`) while keeping local Passkeys and passwords active whenever WAN connectivity drops. Deployments behind the Hub's Caddy + Authentik forward-auth gateway (`oscar-remote-access.sh` / `oscar-remote-access.ps1`) can also enable Trusted Tunnel header SSO (`X-Authentik-Username` and `X-Authentik-Groups` gated by a `>= 16`-character `X-Oscar-Tunnel-Secret`, mapping `oscar-admins` -> `Administrator`, `oscar-operators` -> `Operator`, and fallback -> `Viewer` without overwriting `local` accounts). During `oscar upgrade`, setup automatically runs `oscar-remote-access sync --rebuild` whenever `$STORAGE_ROOT/remote-access/tunnel.env` is present so `oscar-tunnel:${OSCAR_VERSION}` is rebuilt and recreated in lockstep, and `oscar backup` / `oscar restore` encrypt and restore `remote-access/` (including the persistent WireGuard node state `tailscaled.state`) alongside `secrets/` and `tls/`.
   - **Host Break-Glass Password Recovery & Passkey-Only Hostname/IP Migration (`reset-admin-password`):** WebAuthn / FIDO2 Passkeys are cryptographically bound to the Relying Party domain (`rpId`, such as `oscar.local` or `hub.example.org`). If an existing installation is restored onto a server under a **brand-new domain** and all administrators previously enrolled Passkeys without remembering a local fallback password, an authenticated host OS administrator (`root` / `sudo` on Ubuntu, or elevated `Administrator` on Windows 11) can set a new local PBKDF2 password (`>= 14` characters) with **zero portal downtime**:
     ```sh
     # Ubuntu Server 24.04 (interactive hidden TTY prompt; zero-downtime live apply when OSCAR is running)
     sudo bash oscar.sh reset-admin-password [--user admin] [--must-change]
     ```
     ```powershell
     # Windows 11 + WSL 2 (Administrator PowerShell; SecureString prompt)
     .\oscar.bat reset-admin-password [-User admin] [-MustChange]
     ```
     For scripted break-glass automation, pipe the password over standard input (`--password-stdin` / `-PasswordStdin`); `reset-admin-password` intentionally **rejects** `--password` / `-Password` on the command line so plaintext secrets never leak into `ps`, `/proc/<pid>/cmdline`, or shell history. When `oscar` is running, `BreakGlassAdminResetTool` stages an atomic `0600` request consumed in-memory by `OscarIdentityStore`, immediately updating the PBKDF2 hash in `BasicSecurityRealmConfig`, clearing rate-limit lockouts, revoking all active sessions for that user, preserving all existing users, Operational Views, and Passkey records, and recording an indelible `BREAK_GLASS_PASSWORD_RESET` entry (with host actor `sudo:<user>@<host>` or `DOMAIN\Admin`) in `/var/lib/oscar/.moduledata/security-break-glass-audit.log`, OSCAR `WARN` logs, and host `syslog` / Windows Application Event Log. After signing in once with the recovered password on the new domain, open **Users & Access -> My Account** to enroll a new Passkey for the new domain (and optionally mint fresh 1-tap QR Passkey enrollment invites for operators).

#### Securing host privilege, at-rest storage & bare-metal autoinstall deployments

Because `reset-admin-password` and persistent state (`/var/lib/oscar/config.json`, `secrets/`, and `postgres_data`) sit inside the **host OS administrator / physical disk trust boundary**, production portals—especially turnkey **Bare-Metal Ubuntu 24.04 Autoinstall USB (`create-autoinstall-usb`)** deployments where the site controls the entire hardware and OS stack—must enforce all six defense-in-depth layers below:

1. **Physical & Pre-Boot Firmware Lock (`UEFI Supervisor Password` + `Secure Boot` + USB Sanitization):**
   - Keep **UEFI Secure Boot** enabled (preserved automatically by `create-autoinstall-usb`), set a **UEFI/BIOS Supervisor Password**, and disable external USB/PXE boot priority after initial OS installation so an unauthorized person with physical access cannot boot a live Linux USB stick to inspect raw disks.
   - Store or wipe the `create-autoinstall-usb` installer stick after commissioning, as its `CIDATA` / `OSCAR_MEDIA` partitions hold the initial provisioning profile and any pre-staged `seed/` files.
2. **Full-Disk Encryption at Rest (`LUKS2` on Ubuntu 24.04; `BitLocker` on Windows 11):**
   - Without full-disk encryption, anyone who removes the NVMe SSD or boots external media can mount the root filesystem offline and edit `/var/lib/docker/volumes/oscar_oscar_state/_data/config.json`.
   - When building a bare-metal Ubuntu 24.04 installer stick, pass `--luks-passphrase-file FILE` (Linux) or `-LuksPassphraseFile FILE` (Windows) to `create-autoinstall-usb` so Subiquity encrypts `100%` of the internal NVMe with **LUKS2 (`dm_crypt` -> `ubuntu-vg` -> `ubuntu-lv`)** from first boot.
   - On unattended 24/7 portals with a hardware **TPM 2.0** chip and **UEFI Secure Boot** enabled, you can optionally bind automatic hands-free power-outage reboot unlock to the signed UEFI boot chain (`PCR 0+7`) after first boot while retaining your recovery passphrase in a safe:
     ```sh
     sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7 /dev/nvme0n1p3
     ```
   - On Windows 11 hosts, enable **BitLocker** (`TPM` or `TPM + PIN`) on the OS and storage volumes before staging site credentials.
   - **Zero Impact on Cross-OS (`Ubuntu <-> Windows 11`) Transfers:** LUKS2 and BitLocker encrypt only each machine's **internal OS/storage drive** at the block layer. Portable external `OSCAR_BACKUP` USB NVMe drives (`oscar-usb-backup.sh` / `oscar-usb-backup.ps1`) remain formatted as standard cross-platform **`NTFS`** with OS-independent **AES-256-CBC + HMAC-SHA-256** credential encryption (`oscar-backup-key.txt`) and `linux/amd64` container-portable PostgreSQL + ZSTD Parquet archives—so **Ubuntu -> Windows 11** and **Windows 11 -> Ubuntu** backup restores continue to work identically without decrypting or reformatting internal OS disks.
3. **OS Account & `sudo` Privilege Separation (`--require-sudo-password` & Zero `docker` Group Membership):**
   - **Never share the Linux `oscaradmin` / Windows `Administrator` OS login with gatehouse operators.** Operators sign in exclusively through the HTTPS browser UI (`/users`) as `Operator` or `Viewer`, which grants **zero** OS shell, container, or `config.json` access.
   - **Always set a unique OS password** during `create-autoinstall-usb` (`--password-file` / `--password-hash` or interactive prompt)—never leave the template bootstrap password active (`sudo bash oscar.sh host-check` audits `/etc/shadow` and warns if the template hash is still present).
   - **Require `sudo` password re-entry (`--require-sudo-password`):** Pass `--require-sudo-password` (`-RequireSudoPassword` on Windows) when running `create-autoinstall-usb`, or run `sudo bash oscar.sh prepare-host --require-sudo-password` after installation, to remove passwordless `NOPASSWD:ALL` sudoers drop-ins so an unattended terminal cannot invoke `sudo bash oscar.sh reset-admin-password` without re-authenticating.
   - **Never add human users to the Linux `docker` group:** Membership in the `docker` group is root-equivalent (`docker run -v /:/host ...`) and bypasses `sudo` audit attribution. `prepare-host` intentionally keeps human users out of `docker` so every administrative command runs via `sudo bash oscar.sh ...`, recording `SUDO_USER` in both `/var/log/auth.log` and `security-break-glass-audit.log`.
4. **SSH & Management Network Hardening (`--ssh-keys-only`, `--ufw-ssh-cidr`, or `--ufw-disable-ssh`):**
   - `user-data.yaml` and `prepare-host` enforce `PermitRootLogin no`, `X11Forwarding no`, and `MaxAuthTries 4` in `/etc/ssh/sshd_config.d/90-oscar-hardening.conf`.
   - Provision Ed25519 or hardware FIDO2 YubiKey SSH public keys (`sk-ssh-ed25519@openssh.com`) via `--ssh-key-file` and pass **`--ssh-keys-only`** (in `create-autoinstall-usb` or `prepare-host --ssh-keys-only`, which verifies `authorized_keys` is non-empty before disabling SSH password authentication).
   - Restrict port `22/tcp` in UFW strictly to a dedicated management subnet/jump host (`sudo bash oscar.sh prepare-host --ufw-ssh-cidr 198.51.100.0/28`)—or close inbound SSH completely on local-console-only air-gapped portals (`sudo bash oscar.sh prepare-host --ufw-disable-ssh`) so network peers can reach only NGINX HTTPS (`443/tcp`) and HTTP redirect (`80/tcp`).
5. **Container Isolation & Bootstrap Secret Scrubbing:**
   - All OSCAR containers run unprivileged (`10001:10001`, `read_only: true`, `cap_drop: ALL`, `no-new-privileges: true`, zero `docker.sock` mounts), `init` overwrites `secrets/oscar-admin-password.txt` with `# CONSUMED_AT_INIT` immediately after PBKDF2 hashing, and `support-bundle` excludes `secrets/*`, `tls/*.key`, `oscar-identity.json`, and `.break-glass-reset.*` while redacting `config.json` password hashes.
6. **Continuous Posture Verification (`host-check --strict`) & Break-Glass Audit Review:**
   - Run `sudo bash oscar.sh host-check --strict` after commissioning to verify zero default OS password hashes, SSH root-login rejection, explicit `sudo` password policy, bounded logs, and static site networking, and monitor `/var/lib/oscar/.moduledata/security-break-glass-audit.log` and `/var/log/auth.log` (`oscar-security`) for any `BREAK_GLASS_PASSWORD_RESET` events.

#### Turnkey self-hosted federated remote access & SSO (`ORNL/oscar-federation-hub`)

Organizations that operate multiple firewalled or NATed OSCAR sites and want a simple, self-hosted way to reach sites remotely and add or revoke operator access from a single place—without requiring an external cloud IdP or opening inbound firewall ports at field portals—can deploy the companion [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub) stack on a central Linux VM or HQ server:

1. **Prepare the central Hub host:** Point `hub.example.org` and `*.hub.example.org` to a Linux host reachable on TCP `80`, TCP/UDP `443` (Caddy automatic HTTP-01 TLS + Headscale embedded DERP relay), and recommended UDP `3478` (Headscale STUN), then clone and initialize [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub):
   ```sh
   git clone https://github.com/ORNL/oscar-federation-hub.git
   cd oscar-federation-hub

   # Optional: install Docker Engine & Compose v2 on Ubuntu/Debian
   sudo ./oscar-hub.sh install-prereqs

   # Initialize Headscale (WireGuard mesh + strict ACL), Caddy (automatic HTTPS), and Authentik (SSO/Passkeys)
   sudo ./oscar-hub.sh init --domain hub.example.org --admin-email secops@example.org
   ```
   `oscar-hub.sh init` deploys pinned Headscale, Tailscale, Caddy, Authentik, and PostgreSQL containers (`versions.env`) with zero Kubernetes, zero Redis, and zero Docker socket mounts, applies a strict deny-by-default Hub-and-Spoke WireGuard ACL, and loads an Authentik Blueprint that pre-creates `oscar-admins`, `oscar-operators`, and `oscar-viewers`, configures domain-level forward-auth on Authentik's embedded outpost, and pre-wires 1-tap Passkey onboarding (`oscar-passkey-onboarding`).
2. **Register each OSCAR site & connect its outbound WireGuard sidecar:** On the Hub host, register the site and mint a single-use scoped Headscale enrollment key (`tag:oscar-site`):
   ```sh
   sudo ./oscar-hub.sh add-site north-gate --display-name "North Gate Portal"
   ```
   Copy `state/tokens/north-gate.key` securely to that OSCAR 4.0.3 host and run OSCAR's built-in remote-access helper (then delete the temporary key file):
   ```sh
   # Ubuntu Server 24.04
   sudo bash oscar.sh remote-access enable \
     --domain hub.example.org \
     --service north-gate \
     --auth-key-file /root/north-gate.key
   sudo shred -u /root/north-gate.key
   ```
   ```powershell
   # Windows 11 + WSL 2 (Administrator PowerShell)
   .\oscar.bat remote-access enable `
     -Domain hub.example.org `
     -Service north-gate `
     -AuthKeyFile C:\Users\Admin\north-gate.key
   Remove-Item -Force C:\Users\Admin\north-gate.key
   ```
3. **Wire centralized SSO in OSCAR (`Users & Access -> Sign-In & SSO Policy`):** Sign in to the OSCAR Viewer as an `Administrator`, open **Users & Access (`/users`) -> Sign-In & SSO Policy**, and paste the exact settings printed by `oscar-hub.sh`:
   - **Zero-Click Trusted Tunnel SSO (Authentik Forward-Auth via Caddy, Recommended):** Enable **Trusted Tunnel Header SSO** with **Verified User Header** `X-Authentik-Username`, **Verified Groups Header** `X-Authentik-Groups`, the `>= 16`-character `X-Oscar-Tunnel-Secret` from `state/secrets/oscar-tunnel-shared-secret.txt`, and **External SSO Admin Console URL** `https://auth.hub.example.org/if/admin/` so operators signed into Authentik with their Passkey open any connected OSCAR site or Practice Sandbox with zero second sign-in prompt—and disabling a user in Authentik revokes remote access across all sites immediately at Caddy.
   - **Optional Interactive OIDC SSO:** You may also enable **OIDC Single Sign-On** with **Issuer URL** `https://auth.hub.example.org/application/o/oscar-federation-sso/`, **Client ID** `oscar-federation-hub`, **Client Secret** from `state/secrets/oidc-client-secret.txt`, **Scopes** `openid profile email groups`, and **Admin / Operator Groups** `oscar-admins` / `oscar-operators`. If your Hub uses an internal PKI instead of Let's Encrypt, supply the mounted root CA PEM path in **OIDC Custom CA Certificate Path**.
   - **Coexistence with Local Offline Accounts & Node Data Federation:** Central `tunnel`/`oidc` accounts never overwrite local `authSource = "local"` accounts, so site-local Passkeys and PBKDF2 passwords continue working on the local LAN during WAN outages. For server-to-server alarm/video aggregation onto a Central OSCAR Viewer, mint a dedicated `oscar_fed_...` **Federation Service Token** on each site and add `north-gate.hub.example.org` (`HTTPS`, port `443`) on Central's **Servers** page so disabling a human employee never interrupts site-to-central telemetry.
   - **Zero-Trust Remote Practice Sandbox (`https://<site>-sandbox.<hub>`):** `oscar-hub.sh add-site` and `oscar.sh remote-access` automatically expose a companion **`<site>-sandbox.<hub>`** subdomain over the **same single unprivileged `oscar-tunnel` WireGuard node** (`tailscale serve --tcp=18444` -> loopback `127.0.0.1:18444` -> `https://host.docker.internal:8444`). Remote users click **Launch Practice Sandbox** inside **Guided Walkthrough** or **Help (`?`)** on `https://<site>.<hub>` and open **`https://<site>-sandbox.<hub>`** over standard HTTPS `:443` with automatic **Let's Encrypt TLS**, **shared parent-domain WebAuthn Passkeys (`rpId = <hub>`)**, Authentik Forward-Auth / OIDC SSO, and `/sensorhub/admin` split-pane training enabled inside `<site>-sandbox.<hub>`, alongside direct `https://<host>:8444` access on the local LAN.

The application configuration is copied into the `oscar_state` volume on first startup. Runtime configuration saves update only that persistent copy. Application libraries and viewer assets remain read-only in the image. PostgreSQL 19.0 + PostGIS 3.7.0 data is stored in the `postgres_data` volume mounted directly at `/var/lib/postgresql` using native versioned `PGDATA=/var/lib/postgresql/19/docker` (zero anonymous Docker volumes). OSCAR 4.0.3 uses a long-lived host bind for the primary Parquet cold tier (`OSCAR_ARCHIVE_DIR`) so multi-year archives can reside on a dedicated host volume, survive `docker compose down -v` or Docker Desktop resets, and undergo direct host-side ACL, `.oscar-storage-root`, and offline backup verification; on Windows WSL 2 `9p`/`drvfs` mounts, OSCAR automatically caches SHA-256-verified Parquet generations inside a disk-proportional (`2–8 GiB`, excluded from backups) native `ext4` cache (`/var/lib/oscar/.cache/oscar-9p-parquet-cache`) so repeat historical queries avoid cross-VM `9p` read amplification without giving up host-bind durability. Keep `OSCAR_JAVA_OPTS` aligned with `.env.example` (JDK 25 LTS with `-XX:+UseCompactObjectHeaders` and G1GC concurrent idle-heap uncommitting) rather than forcing oversized `ForkJoinPool.common.parallelism` values on 4–8 core hosts. The Nginx TLS gateway keeps `keepalive 128` to `oscar_backend` and serves `/sensorhub/mqtt` with explicit unbuffered WebSocket proxying (`proxy_buffering off; proxy_request_buffering off;`). PostgreSQL runs with `archive_mode=off`, no external archive command, and no WAL bind. Fresh deployments set `OSCAR_BACKUP_MODE=disabled`; after explicit `single` opt-in, `OSCAR_BACKUP_DIR` is an operator-selected safe absolute host path that does not overlap the release or archive roots and is never mounted into a long-running service. A separate physical drive is recommended for failure isolation but is not required. A Docker named-volume backup or Parquet copy alone is incomplete.

The OSCAR service keeps the general-purpose `/tmp` tmpfs `noexec`. Embedded Java native libraries,
including DuckDB JDBC and JavaCPP/FFmpeg, are extracted instead to a separate 256 MiB tmpfs at
`/run/oscar-native`. That mount is executable only because the JVM must map shared objects; it is
still ephemeral, `nosuid`, `nodev`, owned by the non-root OSCAR user, and mode `0700`. The entrypoint
forces `java.io.tmpdir` to that path after `OSCAR_JAVA_OPTS` and refuses to start unless `/tmp` is a
dedicated `noexec` tmpfs and the native mount has the expected type, ownership, permissions, and
execution behavior. User-supplied multipart and spectrum-conversion temporary files remain on
`/tmp` through the separately managed `oscar.data.tmpdir` property, so they never enter the
executable native directory. Do not override either mount or add `-Djava.io.tmpdir` or
`-Dorg.bytedeco.javacpp.cachedir` or `-Doscar.data.tmpdir` to `OSCAR_JAVA_OPTS`. The entrypoint
also rejects `_JAVA_OPTIONS`, which OpenJDK applies after command-line options; custom launchers
must reproduce this two-mount contract.

DuckDB query scratch is separate from both temporary mounts and the immutable archive. Every
archive connection is limited by the persisted database-module settings (shipping defaults:
256 MiB memory, two threads, and 4 GiB spill) and gets a private child below
`/var/lib/oscar/duckdb-tmp` in `oscar_state`. Normal connection close removes the child; coordinated
backups exclude this scratch parent. OSCAR holds an operating-system lease in the persistent
`.oscar-duckdb.lock` file for its process/classloader lifetime, so a second owner cannot clean live
spill. The first session after a crash, while holding the lease, automatically removes only direct
children matching the canonical `<operation>-<lowercase UUID>` form; it preserves unrelated entries
and never follows symbolic links. Streaming archive reads check shutdown cancellation between rows
as well as cancelling an active JDBC statement. The scratch and archive roots must be disjoint. In
the Linux container (on either Ubuntu or Windows hosts), OSCAR requires POSIX mode `0700` on the
parent and each operation child, and a real regular non-link lease with mode `0600`; broader or
unsafe existing permissions are rejected. A non-container/non-POSIX embedding must provide
equivalent owner-only ACLs. Manual cleanup is a fallback only: stop OSCAR first and remove only
confirmed abandoned canonical operation children, never the lease or unrelated entries while a
process may be active.
The backup exclusion is intentionally limited to the reserved `/var/lib/oscar/duckdb-tmp` path.
OSCAR therefore rejects any other scratch path inside `/var/lib/oscar`; a custom path must be
outside that persistent state tree and disjoint from the archive.

The backup key encrypts `.env`, deployment secrets, and TLS private material inside coordinated backups. The encrypted `secrets/` payload contains a recovery copy of the key file, but there is no usable plaintext key in the backup: store an external protected copy in an independent secret escrow or failure domain.

The gateway gives content-hashed Viewer files under `/_next/static/` a private, one-year immutable browser cache policy, while `/sw.js` is always revalidated. This prevents repeated full-route navigations from downloading the same application bundles again without allowing a shared proxy to cache an authenticated response. HTML and API responses keep their normal revalidation behavior.

`oscar stop` retains containers, named data volumes, the archive bind, preserved legacy data, and the external
backup root. Do not use `docker compose down --volumes` as a records-destruction procedure: Compose
skips OSCAR's external named volumes, and neither that command nor container removal deletes the
archive, legacy-WAL, or backup roots. Authorized permanent destruction therefore requires the documented,
explicit removal of every retained data location.

WebID is disabled by default. Failure to reach an optional configured WebID endpoint must not prevent OSCAR from starting.

### External EML runtime plugin upload (`Code 9999`) & extended occupancy gamma auto-adjudication (`Code 9998`)

OSCAR does not bundle or redistribute external Enhanced Machine Learning (EML) VM-250 JARs, models, or XML configuration files. Sites licensed to run EML upload their EML plugin `.jar` (or `.tar.gz`/`.tgz`/`.zip` bundle) once in SensorHub Admin under **Services -> OSCAR Service -> EML Plugin Path** (`emlPluginPath`), click **Apply Changes** and **Save Configuration**, and enable **Enable EML** (`emlEnabled`), **Lane Collimated** (`isCollimated`), and **Lane Width** (`laneWidth`) on each Rapiscan VM-250 lane (or via the `EMLEnabled`, `EMLCollimated`, and `LaneWidth` CSV columns). The uploaded archive is stored privately in `/var/lib/oscar/eml-plugin/` (`0700`/`0600`) inside `oscar_oscar_state` (preserved across restarts, upgrades, and schema-v2 backups and never exposed over HTTP `/sensorhub/buckets`), extracted at runtime onto `/tmp/oscar-eml-runtime` (`oscar.data.tmpdir`), and loaded in an isolated `URLClassLoader`. When EML classifies an alarm occupancy as non-threat (`RELEASE`, `fallback=false`), OSCAR suppresses it from the Dashboard alarm queue and browser notifications and automatically adjudicates it as **`Code 9999: EML Non-Threat`** with structured `EML_METADATA` JSON queryable in the **Events** page (`Adjudicated = EML Non-Threat` or `Adjudication Code = 9999: EML Non-Threat`) and inspectable in **Event Details**. Full packaging, upload, lane configuration, and query instructions are in [`../../docs/EML_INTEGRATION.md`](../../docs/EML_INTEGRATION.md).

In addition, each lane configures an **Extended Occupancy Threshold** (`extendedOccupancyThresholdMinutes`, `1`–`1440` minutes, default `1` minute) in SensorHub Admin (**Lane Sensor System -> Extended Occupancy Threshold (min)**) and via the `ExtendedOccupancyMinutes` CSV column. When a vehicle remains in a Rapiscan, Aspect, or RS350 lane past that threshold, OSCAR publishes an `occupancyStatus` fault observation (`extendedOccupancyFault = true`, `alarmState = "Fault - Extended Occupancy"`), activates the **Extended Occupancy** indicator on the Status of Health page and Dashboard lane card, and increments the lane's `Ext-Occ` fault count in National Statistics and Lane Reports until the lane clears. When that extended occupancy completes with a **gamma-only alarm** (`gammaAlarm = true` and `neutronAlarm = false`), OSCAR automatically adjudicates the event prior to publication with disposition **`Code 9998: Extended Occupancy Gamma Alarm`** (`username = "AUTO"`, `secondaryInspectionStatus = "NONE"`, stamping `"extended-occupancy-gamma"` and `"code:9998"` onto `occupancy.adjudicatedIds`), suppressing it from the live Dashboard queue and browser notifications at `t = 0` while keeping it searchable on the **Events** page (`Adjudication Code = 9998: Extended Occupancy Gamma Alarm`) and visible in **Event Details** and **Adjudication Reports**. Any extended occupancy that includes a **neutron alarm** (`Gamma-Neutron` or `Neutron`) is never auto-adjudicated and remains an active alarm requiring operator adjudication.

The OSCAR container health check is an application-readiness check, not merely an HTTP liveness
probe. It becomes healthy only after the web service and every top-level auto-start module are
`STARTED`, and after each nested RPM/camera member has completed its startup attempt. A device that
cannot connect may settle offline while OSCAR remains healthy so the Status of Health page can
report it. During a 50-lane startup,
`docker compose ps` may therefore show OSCAR as `starting` after the login endpoint begins to
respond. Do not chain another restart or storage-maintenance operation during that interval. The
launcher and storage commands wait for this stronger health signal automatically. An `unhealthy`
result means at least one required module failed to complete startup; inspect the OSCAR container
logs for that module.

### Troubleshooting support bundles (Viewer UI and host CLI)

OSCAR writes bounded rolling server logs inside `oscar_oscar_state` at `/var/lib/oscar/logs/oscar.log` (`10 MB` per file, `5` rotated archives, `50 MB` total cap) and provides two redacted `.zip` export paths so operators and administrators can collect diagnostics whether the web console is healthy or the stack cannot start:

1. **In-UI 1-click export (`Help (?) -> Export Support Bundle`):** Signed-in operators with `reports` read permission can select **Help (`?`)** in the OSCAR Viewer navigation bar and click **Export Support Bundle** (also available on the **Troubleshooting & FAQ** tab). The browser merges its bounded flight-recorder ring buffer (`client/client-diagnostics.json` — recent warnings/errors, uncaught exceptions, failed or slow `>= 2500 ms` `fetch` timings, and node connectivity summary) with `/sensorhub/buckets/reports/support-bundle` (`backend/oscar.log`, `backend/module-logs/*.log`, `backend/modules.json` including nested lane/RPM/camera driver states and stack traces, `backend/jvm-diagnostics.json`, `backend/storage-summary.json`, and `backend/config.redacted.json`) into `oscar-support-<UTC>.zip` (`<= 15 MB`). If the backend is unreachable, the Viewer automatically downloads `oscar-client-support-<UTC>.zip` with host CLI instructions.
2. **External host CLI (`support-bundle`):** Even if `.env` is incomplete or containers are stopped or crash-looping, run:

```powershell
.\oscar.bat support-bundle [-Tail 2500] [-Destination PATH]
```

```sh
sudo bash oscar.sh support-bundle [--tail 2500] [--output PATH]
```

   The CLI collects host OS/memory/disk/WSL 2 metadata (`host/system-info.txt`), redacted `.env` (`host/env.redacted.txt`), public X.509 certificate dates/SANs/SHA-256 fingerprint (`tls/certificate-info.txt`), `docker/compose-ps.txt`, `docker/volumes.txt`, sanitized `docker/inspect.redacted.json` (with `Config.Env` and `/run/secrets` mounts stripped), `logs/*.log`, read-only `oscar_oscar_state` volume logs and redacted `config.json` (`volume/*`), `archive/status.txt` when configured, `summary.json`, and `redaction-report.json` into `oscar-host-support-<UTC>.zip` (`<= 25 MB`, written outside the release directory by default so offline `SHA256SUMS` inventories remain untouched). Both export paths automatically mask passwords, tokens, URI credentials, `Authorization`/`Cookie` headers, query secrets, PEM private keys, and email addresses, and never collect `secrets/*`, `/run/secrets/*`, `tls/*.key`, or `.keystore/*`.

## Security verification

After startup:

```sh
docker compose ps
docker compose exec -T postgres sh -eu -c '
  PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password)
  export PGPASSWORD
  exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis "$@"
' psql-wrapper --command "SELECT rolname, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls FROM pg_roles WHERE rolname = 'oscar_app';"
```

Every reported privilege flag for `oscar_app` must be false. A host scan must show port `80` and the configured HTTPS port, and must not show ports `8282` or `5432`. Port `80` must return only an HTTPS redirect.

## Upgrade

### Zero-Login GUI & Single-Command Host System Update (`4.0.0+`, Production Stable & Opt-In Dev Channels)

Administrators on connected or air-gapped `4.0.0+` deployments (including `4.0.0` and newer) can upgrade directly from the browser console without any GitHub account, OAuth sign-in, or Personal Access Token:

1. Sign in to OSCAR Viewer as an **Administrator** and open **Users & Access -> System Update** (`/users?tab=update`), or open **Help (`?`) -> Open System Update**.
2. **Release Channel (`Production (Stable — Latest)` vs. `Development (Pre-release — Opt-in)`):** By default, every node tracks **`Production (Stable — Latest)`** (`https://github.com/ORNL/oscar/releases/latest`), ensuring production deployments never receive pre-release builds automatically. Sites evaluating upcoming builds can explicitly opt into **`Development (Pre-release — Opt-in)`** in the UI (persisted in `.moduledata/update-control/channel.json`, or via `sudo bash oscar.sh update channel dev` / `.\oscar.bat update channel dev`) to discover GitHub Pre-releases (`v4.0.0-dev.x`, `v4.1.0-dev.x`) zero-login via `releases.atom` alongside clear **Dev Pre-release** warnings. Switching back to **`Production (Stable — Latest)`** cleanly promotes the node in-place to the next stable GA release once published.
3. **Connected sites:** Click **Check GitHub for Updates** (resolves `releases/latest` or `releases.atom` and `.zip.sha256` anonymously with zero REST API rate-limit quota), review the release summary, channel badge, and SHA-256 digest, optionally enable **Create an encrypted backup snapshot before upgrading**, and click **Download & Install**.
4. **Air-gapped / offline sites:** Under **Air-Gapped / Offline Release `.zip` Upload**, select `oscar-<version>.zip` (or `oscar-<version>-ubuntu-x86_64-offline-full.zip` / `oscar-<version>-windows-x86_64-offline-images.zip`) and click **Upload & Install Bundle**.
5. Equivalent zero-login host CLI commands (`oscar-update.sh` / `oscar-update.ps1`, supporting `--channel stable|dev` and `update channel [stable|dev]`, registered automatically as a detached host agent during `init`, `start`, `restart`, and `upgrade`, or disabled via `OSCAR_GUI_UPDATE=disabled` in `.env`):

```sh
bash oscar.sh update check
sudo bash oscar.sh update apply
```

```powershell
.\oscar.bat update check
.\oscar.bat update apply
```

If container startup or HTTPS `/healthz` readiness fails during cutover, the host update agent automatically rolls back to the untouched previous release directory and restores service.

### Manual Clean-Directory Upgrade (`4.0.0+` Continual Upgrade Path)

For any `4.0.0`-or-newer in-place upgrade (`4.0.0 -> 4.x -> 5.x`), create and verify a coordinated snapshot first when the site has explicitly selected `OSCAR_BACKUP_MODE=single` (or sync an attached `OSCAR_BACKUP` USB NVMe drive). A disabled site must use its separately approved protection procedure or opt in through `upgrade` before invoking backup or restore. Pre-4.0 pilot releases (`3.5`–`3.12`) are outside the `4.0.0+` in-place upgrade floor and require a fresh `oscar init` installation on `4.0.0`; `upgrade` fails closed before mutating `.env` or images if `OSCAR_VERSION < 4.0.0`. Extract the new release into a clean sibling directory; do not overlay it on the previous release because removed files would otherwise remain in the image build context. Copy only `.env`, `secrets/`, and `tls/` from the existing deployment into the clean release directory. Preserve `OSCAR_BACKUP_MODE` and the absolute active `OSCAR_ARCHIVE_DIR` and `OSCAR_BACKUP_DIR` values; setup must never delete existing data while changing modes. Before starting services, use `docker compose config` to confirm the archive bind, the native `postgres_data:/var/lib/postgresql` mount, and the absence of a PostgreSQL WAL bind, then inspect the mode and backup-root entries in `.env`. Compose attaches the exact external volumes `oscar_oscar_state` and `oscar_postgres_data`; setup owns their creation and validates deployment identity. Then run:

```powershell
.\oscar.bat upgrade
```

```sh
sudo bash oscar.sh upgrade
```

The command enforces the fail-closed `>= 4.0.0` upgrade floor, preserves existing settings and data while validating deployment identity, exact backup mode, absolute external storage roots, and canonical credential bindings, updates `OSCAR_VERSION`, validates Compose, prepares the versioned images, stops `gateway` and `oscar` in dependency order under the deployment-scoped storage lock, performs an automatic side-by-side PostgreSQL major-version upgrade whenever the target `oscar-postgis` image advances the PostgreSQL major version (moving `/var/lib/postgresql/<old_major>` to `/var/lib/postgresql/.oscar-rollback-<old_major>` via atomic same-volume `rename(2)`, initializing `/var/lib/postgresql/<target_major>/docker` with `--data-checksums`, verifying exact per-table row-count parity, performing instant zero-copy rollback on any error including `compose up --wait`, and removing `.oscar-rollback-<old_major>` only after all services become healthy), and force-recreates all containers cleanly. The workflow retains the fixed `oscar_state` and `postgres_data` volumes plus the exact external archive and backup roots. Recreating every container is required even when an image and service model are unchanged: release-local secret, certificate, and gateway-config bind sources and the Compose `working_dir`/`config_files` provenance must point to the new clean release directory. It never removes volumes or external storage roots. OSCAR health includes complete recursive module readiness, so a successful command cannot return while lane RPM or camera initialization is still in flight.

Confirm the result with `oscar.bat status`
(Windows) or `sudo bash oscar.sh status` (Ubuntu).

Retire the previous extracted release directory only after all upgraded services are healthy and
`docker inspect` confirms that every container's release-local bind sources and Compose
`working_dir`/`config_files` labels refer to the new directory. The absolute archive and backup
roots intentionally continue to refer to the persistent paths copied in `.env`. Do not remove a
previous release's parent or sibling storage directory merely because its service containers were
replaced.

Setup creates both named volumes (`oscar_oscar_state` and `oscar_postgres_data`) with an
`OSCAR_DEPLOYMENT_ID` label and refuses missing, mixed, or foreign ownership. Compose treats those
exact names as external resources and never creates or relabels them. Each host-bound archive and
enabled-backup root likewise receives an administrator-owned `.oscar-storage-root` version-1 identity
bound to `OSCAR_DEPLOYMENT_ID` and the exact root kind. Setup rejects a foreign UUID, swapped kind,
unsafe marker, or unexpected nonempty root before claiming any path. Backups exclude these host-local
markers, and restore preserves and revalidates the target markers instead of accepting identities
from backup media.

The OSCAR application libraries and exported Viewer are part of the `oscar:<version>` image. A restart does not rebuild that image. To test OSCAR 4.0.3 from a connected release artifact, prepare the clean release directory as described above. Use `init` and fresh state for a new 4.0.0 deployment; use `upgrade` when upgrading an existing `4.0.0+` deployment in place. Confirm that `docker compose images` reports `oscar:4.0.3` before accepting the test result.

Release image tags are immutable once published. Connected `init` and `upgrade` rebuild both local image contexts (`oscar:4.0.3` and `oscar-postgis:4.0.3`) before recreating services, even when those tags already exist, so a pre-release same-tag iteration cannot silently retain an older application or restore helper. On Ubuntu this is equivalent to `OSCAR_VERSION=4.0.0 docker compose build oscar postgres`. The Windows setup performs two bounded `docker build` operations, including `docker build --platform linux/amd64 --build-arg OSCAR_VERSION=4.0.0 --tag oscar-postgis:4.0.3 --file postgis/Dockerfile postgis`; this avoids Docker Compose 5.6's in-tree Dockerfile entitlement regression without granting wildcard filesystem access. The regression platform check requires each packaged helper to match its deployed image byte-for-byte. Never replace a published `oscar:4.0.3` image with different contents.

The default configuration for a new installation is labeled `OSCAR 4.0.3`. An upgrade preserves `/var/lib/oscar/config.json`, including a customized deployment name, so the Admin UI may continue to display the prior or site-specific label. Do not overwrite that value merely to display a version number. Use `OSCAR_VERSION` in `.env` and `docker compose images` to verify the running release. The OSCAR image also stamps that value into the OCI `org.opencontainers.image.version` label; inspect it on PowerShell or a POSIX shell with `docker image inspect oscar:4.0.3 --format '{{json .Config.Labels}}'` and require the label value `4.0.0` before accepting the image.

On Windows, setup and storage administration stream every bounded shell body and direct `psql`
statement into the one-shot container over UTF-8 standard input. The direct `docker run` adapter owns
the required `--interactive` attachment, while Compose execution remains non-TTY with `exec -T`.
Setup relays storage-command parameters to its child PowerShell process through a bounded,
allowlisted Base64/JSON environment envelope and a fixed encoded command; operator text is never
forwarded as native executable arguments. These rules preserve multiline checks, SQL, paths, and
quoted values exactly under Windows PowerShell 5.1 native argument handling. A failed initialization
check leaves the receipt in `INITIALIZING`; correct the reported problem and rerun `oscar.bat init`
from the same release and protected runtime state rather than deleting the volumes.

### 4.0.0 clean-start baseline & forward upgrade contract

OSCAR 4.0.3 establishes the permanent clean-start global foundation: native versioned PostgreSQL 19.0 + PostGIS 3.7.0 (`PGDATA=/var/lib/postgresql/19/docker`, `--data-checksums`, zero anonymous volumes), JDK 25 LTS, Ubuntu 24.04 & 26.04 Dual-LTS support, and single-pass streaming `PARQUET_PRIMARY` with WGS-84 spatial catalog envelopes. Early pre-4.0 pilot installations (`3.5`–`3.12`) are replaced with a fresh `oscar init` installation on `4.0.0` (keep any prior pilot system read-only after export if local policy requires it), and every subsequent `4.0.0 -> 4.x -> 5.x` release — including future PostgreSQL major versions — upgrades cleanly in place without legacy adoption switches. Follow the parity, restore-drill, and bounded hot-deletion validation in [`../../docs/STORAGE_OPERATIONS.md`](../../docs/STORAGE_OPERATIONS.md).

The OSCAR container keeps `/var/lib/oscar/config.json` readable and writable only by the OSCAR runtime user (`0600`) and repairs older read-only copies during startup. After importing a lane CSV, wait for every lane to appear under **Sensors**, select the global **Save** action, restart OSCAR, and confirm that the same lanes reload. Historical systems in PostgreSQL are not proof that runtime sensor modules were saved; an empty **Sensors** tree after restart indicates that the module configuration was not persisted.

On Windows, OSCAR grants the local `docker-users` group read-only access to the protected `secrets` and `tls` directories so Docker Desktop can mount them. This is required when setup is elevated with a different administrator account than the signed-in account running Docker Desktop. The group receives temporary write access only while `init` generates or imports the certificate.

## Storage administration

The release implements an opt-in one-current-snapshot backup/verification/restore workflow (with automatic atomic `CURRENT` snapshot rotation),
retention holds, and archive status, integrity, portable export, and restartable tokenized deletion
commands. The full procedures are in:

- [`../../docs/STORAGE_ARCHITECTURE.md`](../../docs/STORAGE_ARCHITECTURE.md)
- [`../../docs/DATA_LIFECYCLE.md`](../../docs/DATA_LIFECYCLE.md)
- [`../../docs/ARCHIVE_FORMAT.md`](../../docs/ARCHIVE_FORMAT.md)
- [`../../docs/BACKUP_RESTORE.md`](../../docs/BACKUP_RESTORE.md)
- [`../../docs/STORAGE_OPERATIONS.md`](../../docs/STORAGE_OPERATIONS.md)

The hold list and creation result include `resolution_mode`. A
`COLD_RANGE_CONSERVATIVE` observation hold protects matching generation ranges but is not proof that
the exact ID exists in sparse Parquet; verify the event or use an exact generation hold for legal
certainty. `LEGACY_UNKNOWN` is a protective migration-only label for pre-3.11.0 observation holds
whose exact-vs-range provenance cannot be reconstructed; the CLI never creates it. Active
observation and generation holds are enforced inside the same transaction as
hot/cold logical removal and tombstone creation. Single removal fails on a hold; filtered bulk
removal skips protected rows and counts only rows actually removed.

The same files are under `documentation/` in the packaged release. `backup` verifies the newly
created schema-v2 snapshot automatically and authenticates its checksum inventory with the separately stored
backup key. It rejects unsafe tar members and any v2 `wal-archive.tar.gz`, atomically marks the recovery point `VERIFIED`, and,
while OSCAR remains stopped, confirms only exact published daily-file/segment sets captured by the
accepted authenticated snapshot. After confirmation, an atomic HMAC-authenticated `CURRENT`
replacement commits the one logical snapshot; only then can the previous non-current fully accepted
schema-v2 snapshot be cleaned. Confirmation failure leaves the old pointer authoritative. PostgreSQL remains
online for `pg_basebackup --wal-method=stream`; there is no cumulative WAL snapshot.
`backup-verify` runs `pg_verifybackup` in a dependency-free utility container, so the
live database and its catalog receipt are not recovery dependencies. Use `backup-verify` to recheck
it before every upgrade or retention reduction. Schema-v1 snapshots remain explicitly verifiable
and restorable and require their historical WAL payload for authentication; restore ignores that
external payload because streamed `postgres/pg_wal` is sufficient. OSCAR does not provide PITR.
One logical snapshot is the steady state, not the peak capacity requirement. A replacement keeps
the old snapshot while the complete new candidate is built, verified, accepted, and committed
through `CURRENT`, so size the backup root for both. The next locked storage command uses the
authenticated pointer to reconcile any non-current snapshot or private staging debris left by a
crash. Cleanup removes only candidates that independently pass complete schema-v2 core and
acceptance verification; schema-v1, failed, partial, unauthenticated, unaccepted, and incomplete
deletion candidates are preserved with warnings. If no `CURRENT` exists, one uniquely accepted
schema-v2 candidate is adopted by reconstructing authenticated `CURRENT`; multiple accepted
candidates are preserved and stop for operator review.
All storage-administration commands share one nonblocking, crash-released deployment lock; a
concurrent invocation fails rather than racing backup/archive state. The lock is keyed by
`OSCAR_DEPLOYMENT_ID` in `/run/lock/oscar-storage` on Ubuntu or
`%ProgramData%\OSCAR\StorageLocks` on Windows, so it
continues to coordinate old and new extracted releases. Live commands validate every root identity
and both named-volume ownership identities; only offline-capable `backup-verify` is exempt from
those live dependencies. Verification is still an acceptance mutation: it publishes/replaces
`VERIFIED` and normalizes backup permissions, and may update the live catalog only after proving
volume ownership.
Fresh deployments default to backup mode `disabled`; backup, verification, restore, and manual
pruning commands fail with opt-in guidance until setup changes the mode to `single`. For a fresh
database, `PARQUET_PRIMARY` is the sole supported storage mode (`StorageMode.HOT_RETENTION` is
`@Deprecated` and fails closed at startup; `:8444` `oscar-sandbox` runs `PARQUET_PRIMARY` with
`enabled=false`): all **25** persisted operational, evidentiary, and mobile outputs (`gammaCounts`,
`gammaThreshold`, `neutronCounts`, `setupGamma`, `setupNeutron`, `speed`, `backgroundReport`,
`foregroundReport`, `status`, `emlContextual`, `emlScanContextual`, `emlAnalysis`,
`connectionStatus`, `occupancyStatus`, `tamper`, `occupancy`, `adjudication`, `report`,
`siteStatistics`, `nationalSummary`, `vehicleOcr`, `location`, `alarm`,
`KromekDetectorRadiometricsV1Report`, `KromekSerialRadiometricStatusReport`) commit first via direct
child multi-row batched inserts to LOGGED, UTC-aligned 30-minute PostgreSQL staging children, while
`"dailyFile"` is short-circuited in `archive.liveOnlyOutputNames: ["dailyFile"]` (`0` PostgreSQL,
WAL, or Parquet rows, streaming live over ConSys MQTT and served for both live-today and historical
days via `DailyFileJournalService` `/buckets/dailyfiles/dailyfile-slice`). A one-minute worker makes
a closed child eligible after a five-minute safety delay and streams rows zero-spill off
`osg_*_time_id_asc_idx` (`0.00 MiB` temp spill); a detector timestamp more than five minutes ahead
of the database receipt clock is rejected. After zero-temp-table `UNNEST + sha256` manifest-last
activation, object re-hash, single-connection `verifyHotColdParity()` parity, and population of
`oscar_obs_latest`, **26** `oscar_archive_schema` summary counters, and `oscar_event_locator`, OSCAR
transactionally detaches and drops the complete child, retiring at most eight children per cycle. There is no three-day raw
PostgreSQL overlap in this mode. The normal staging budget is at most 60 minutes, but this is an
operational SLO rather than a hard deadline during backlog, failure, lock contention, or downtime.
Static singleton configuration streams (`sensorLocation`, `adjudicationCodes`, `siteInfo`) remain in
PostgreSQL `ONLY oscar.obs`, adjudications and re-adjudications of archived `occupancy` rows are
recorded in `oscar_obs_overlay` + `oscar_obs_latest`, and transient camera/HLS/statistics
commands (`cmd_commands` / `cmd_status` > 24h, excluding `%adjudicate%`) are pruned hourly;
fresh primary staging children omit generic payload and mutable-event indexes. After safe stage
retirement, Parquet and the independently published daily files are the durable long-term
representations; the compact staging-owner ledger is removed with its child.
Parquet is the primary cold tier, not a backup. Cold archive deletion always requires a reviewed
`archive dry-run` plan and its one-time token.

Certificate renewal and a site-specific migration of retained pre-3.11.0 history remain controlled administrator operations and must be validated before an upgrade is declared production-ready.

## Compatibility scripts

`setup.*`, `launch-all.*`, and `stop-all.*` remain as compatibility wrappers. New documentation and automation should use only `oscar.bat` or `oscar.sh`.

Offline map layers are not currently required. The CLI retains an explicit MBTiles import TODO for a future milestone.

## Local timezone and daily files

Initialization prompts for an IANA timezone such as `America/Chicago`, `America/New_York`, or `UTC`. Use `--timezone America/Chicago` on Linux/macOS or `-Timezone America/Chicago` on Windows to specify it on the command line. Windows timezone display names such as `Central Standard Time` are not accepted. Setup validates the name against the OSCAR image's timezone database.

The setting is saved as `OSCAR_TIMEZONE` in `.env`. A repeated initialization preserves the existing timezone by default; new deployments and non-interactive initialization without a timezone default to `UTC`.

OSCAR uses this timezone as its Java default, including dailyfile local timestamps and local-midnight file rollover. Daylight-saving transitions follow the selected region. Dailyfile UTC timestamps remain UTC. Other application features using the Java default timezone also follow this setting.

For an existing deployment, set `OSCAR_TIMEZONE=America/Chicago` in `.env` and run `docker compose up -d --no-build --pull never oscar` from the release directory to recreate the application container. A plain container restart does not apply changed environment variables. The release image must include the updated entrypoint.

Rapiscan and Aspect both write `dailyfiles/<fileId>_<YYYY-MM-DD>.csv`, using the final segment of the sensor UID as the file ID. Rows contain device-specific message values followed by local and UTC times in `HH-mm-ss.SSS` format, with CRLF line endings and no header. Their SWE output names are both `dailyFile` (label `Daily File`), with `samplingTime` as the first field. Their second field is `rpmMessage` (label `RPM Message`) for both drivers. These datastream messages contain the device payload; the appended local and UTC columns belong to the stored CSV files.

The `rpmMessage` field replaces `rapiscanMessage` and `aspectMessage`. External consumers selecting either old JSON property must use `rpmMessage` for new observations and retain support for the old names when reading historical data. On driver registration, OSH creates a new datastream version if the prior schema has observations; an empty datastream is updated in place. Consumers caching datastream IDs should rediscover the current `dailyFile` stream after upgrading. Stored CSV files have no field-name headers and are unaffected. The historical `test/staging-test-db.sql` snapshot retains its original field names.
