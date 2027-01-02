# OSCAR Administrator Guide

OSCAR runs as three core Docker Compose services: an HTTPS gateway, the non-root OSCAR application, and PostgreSQL/PostGIS (plus optional isolated Compose services for Zero-Trust remote access `compose.tunnel.yaml`, the ephemeral `:8444` training sandbox `compose.sandbox.yaml`, and the side-by-side Central Alarm Station Rapiscan RPM fan-out proxy `compose.rpm-proxy.yaml`; see [RPM_EDGE_PROXY_GUIDE.md](../../docs/RPM_EDGE_PROXY_GUIDE.md)). The selected HTTPS port is published to the host, and port 80 redirects requests to HTTPS. PostgreSQL has no host port.

Start with [QUICKSTART.md](QUICKSTART.md) for installation, and see [VIDEO_GUIDES.md](../../docs/VIDEO_GUIDES.md) for 44 concise 1080p captioned screen recordings covering initialization ([Module 01](https://github.com/ORNL/oscar-video-guides/blob/main/videos/01-deployment-init-and-credentials.mp4)), clean-directory upgrades ([Module 02](https://github.com/ORNL/oscar-video-guides/blob/main/videos/02-clean-directory-upgrade.mp4)), archive/backup verification ([Module 03](https://github.com/ORNL/oscar-video-guides/blob/main/videos/03-archive-and-snapshot-backup.mp4)), and Admin Console configuration ([Modules 04–07, 41–44](../../docs/VIDEO_GUIDES.md#04-admin-oscar-service-and-custom-codes)). This guide documents deployment choices, host hardening, and routine administration.

## Supported deployment and operation hosts

| Priority | Deployment Method | Best For | Reference |
| --- | --- | --- | --- |
| **1. Preferred Production** | **OSCAR Installer & Imager (11-Language Native App) & Ubuntu 26.04 / 24.04 LTS Bare-Metal Autoinstall USB** (`OSCAR-Imager-4.6.10-*.{exe,dmg,AppImage}` / `oscar-imager_4.6.10_*.deb`, or `./oscar.sh` / `.\oscar.bat create-autoinstall-usb`) | **One native installer app** on Windows 11 (`.exe`/`.zip`), macOS (`.dmg`), or Ubuntu Linux (`oscar-imager_4.6.10_{amd64,arm64}.deb` / `OSCAR-Imager-4.6.10-linux-{x86_64,aarch64}.AppImage`) — plus headless CLI `./bin/oscar-ctl-<os>-<arch> image` from inside an extracted release folder — downloads and verifies (`Ed25519` + `SHA-256`) Ubuntu LTS + OSCAR (or uses local offline files) across all 11 languages. The GUI defaults to **Install OSCAR on This Computer (`local`)**; select USB modes in Step 1 (headless CLI `image` defaults to `--profile server`). **`server`:** Dedicated production portals (`1–50` lanes) with live `tty1` Headless Appliance Console (QR code + `[L]` language/keyboard switch), Docker CE, UFW, 100% LVM, optional LUKS2/SSH hardening, self-healing USB failure diagnostics, 11-language Interactive Handover HTML, and Technician One-Sheet PDF. **`desktop`:** Standalone single-PC workstation (`ubuntu-desktop-minimal`, `oscarop`, automatic Firefox TLS trust). | [`UBUNTU_FIELD_SETUP_GUIDE.md`](../../docs/UBUNTU_FIELD_SETUP_GUIDE.md) |
| **2. Supported Alternative** | **Existing Ubuntu Server or Ubuntu Desktop 24.04 / 26.04 LTS Host** (`oscar.sh` Docker Engine + Compose) | Deploying onto an already-provisioned Ubuntu Server or Desktop host (`prepare-host` + `init`) | [Ubuntu host preparation](#ubuntu-2404--2604-lts-unattended-server-preparation-hotel-room-staging--air-gapped-cutover) |
| **3. Supported Alternative** | **Windows 11 x86-64 + Docker Desktop / WSL 2** (`oscar.bat` / PowerShell 5.1) | Windows-standardized sites, single all-in-one Windows workstations, or evaluation laptops (`1–8` lanes with OCR; bare-metal Ubuntu strongly recommended for `9–50` lanes) | [Windows 11 host preparation](#windows-11-unattended-server-preparation) |
| **4. Supported Alternative** | **macOS Apple Silicon & Intel (`OSCAR-Linux` Headless `vz` / Lima `ext4` VM)** (`bash oscar.sh macos provision && bash oscar.sh init`) | Apple Silicon Mac Mini / Mac Studio / MacBook Pro portals with native `linux/arm64` execution, dedicated `ext4` virtual disk storage, and native `pmset` battery / USB-HID UPS bridging | [`MACOS_DEPLOYMENT_GUIDE.md`](../../docs/MACOS_DEPLOYMENT_GUIDE.md) |

The 4.6.10 storage profile fails closed on macOS Docker Desktop because its unprivileged host
bind-mount transport cannot satisfy this release's tested bind-root ownership and recovery-media
isolation contract. On macOS, deploy OSCAR 4.6.10 inside the dedicated headless Apple `vz` / Lima
`ext4` VM (`bash oscar.sh macos provision && bash oscar.sh init`) documented in
[`MACOS_DEPLOYMENT_GUIDE.md`](../../docs/MACOS_DEPLOYMENT_GUIDE.md).

### Recommended hardware and capacity sizing

OSCAR resource consumption divides into **baseline steady-state ingest** and **simultaneous occupancy bursts**:

- **Steady-state RPM & H.264 camera ingest (network + sequential disk I/O bound):** Each RPM streams `5 Hz` radiation telemetry (`~10–30 Kbps` per lane), while RTSP cameras are ingested through the built-in loopback `mediamtx` proxy using **H.264 packet stream-copy (`-c copy`)** without CPU video re-encoding during monitoring or occupancy MP4 clip recording. Baseline camera load therefore scales primarily with **total camera bitrate and sequential NVMe write throughput**.
- **Simultaneous occupancy & operator review bursts (CPU + RAM bound):** CPU cores and memory headroom are consumed when multiple lanes enter occupancy concurrently (triggering asynchronous two-pass five-JPEG keyframe extraction in `VideoRetention`, `30`-minute `PARQUET_PRIMARY` ZSTD archive exports, active shared live HLS viewer streams, and optional per-lane Tier-0 oriented `CenterNet` ROI + native-frame deskew + `PP-OCRv3` CTC / INT8 `PARSeq` + Tier-1/2 `960px -> 1600px` DBNet container/license-plate OCR at `~1.13 s` mean clip latency).

#### Baseline reference hardware & scenario sizing matrix

**OSCAR 4.6.10 (Empanada)** (`JDK 25 LTS` with `-XX:+UseCompactObjectHeaders` + G1GC idle-heap uncommitting, PostgreSQL 19.0 + PostGIS 3.7.0, Split-at-Export `PARQUET_PRIMARY`, and live-only `dailyFile`) keeps steady 10-year 50-lane anonymous RSS at **`2.65–3.04 GiB`** for `oscar` (`3.81–4.14 GiB` cgroup including OS file cache; bursts up to **`8.2 GiB` peak JVM + native RSS** during concurrent 30-minute DuckDB/OCR/Cargo UFF/multi-station retention peaks) and **`28–119 MiB`** anonymous RSS for `postgres` (`592–888 MiB` cgroup including shared buffers/cache), with **`0.00 MiB`** PostgreSQL temp-disk spills (`~22.4 TB` NVMe write savings over 10 years) and **`2.27–2.79 GiB`** total Year-10 PostgreSQL database size. Live-only `dailyFile` also cuts `RAW_TELEMETRY` Parquet rows by **`-35.4%`**. On steady baseline ingest, a 50-lane portal uses **`~0.66–1.20` cores** (`66%` Apple Silicon `arm64`, `120%` bare-metal x86-64 staging) for `oscar` and **`0.06–0.13` cores** for `postgres`; under heavy sustained 6-station continuous fast-drain adjudication + `50/50` live OCR, `oscar` averages **`~2.15` cores** and `postgres` **`~0.42` cores** (`~33.5%` host CPU). Size RAM explicitly by site tier: **`16 GiB` RAM** cleanly serves standard deployments (**`<= 16` lanes**), while **`32 GiB` RAM is recommended** for **`50`-lane** deployments running **Vehicle OCR + Cargo UFF + multi-station concurrent adjudication** so `8.2 GiB` peak JVM+native bursts never compete with PostgreSQL `shared_buffers`, Linux page cache, or the `:8444` Training Sandbox (on Windows 11 + WSL 2, use `32 GiB` host RAM with **`12–16 GiB` `.wslconfig`** for multi-year portals):

| Deployment Profile | RPM Count | Recommended Camera & OCR Stream Pairing (`2` Cameras/Lane Default) | Recommended Host OS | CPU (Physical x86-64 Cores) | System RAM | Primary Storage + Recommended External USB NVMe Backup | Sensor Network |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Type A — Standard Gate / Regional Portal** *(covers `1–16` lanes, e.g. `5`-lane @ `100%` OCR + optional mobile walkers)* | `1–16` RPMs (`5`-lane ref) | `2–32` cameras: `1× 1080p @ 15 fps` (`1 s` GOP, OCR angle) + `1× 720p @ 15 fps` (overview) per lane (`~18–35 Mbps` at `5` lanes) | Ubuntu Server 24.04 / 26.04 LTS (`1–16` lanes) or Windows 11 Pro + WSL 2 (`1–8` lanes w/ OCR) | `4–8` cores (`8–16` threads; `4` cores / `8` threads min) | **`16 GiB`** standard (`<= 16` lanes on Ubuntu; `32 GiB` host RAM with **`12–16 GiB` `.wslconfig`** recommended on multi-year Windows 11) | `1 TB` internal NVMe SSD (`512 GB` min; `~80–110 GiB` over 10 yrs at `5` lanes) **+ `1 TB` external USB 3.2 Gen 2 NVMe SSD (`OSCAR_BACKUP` in `continual` mode)** | `1 GbE` dedicated sensor VLAN |
| **Intermediate / Medium Portal** | `17–24` RPMs | `34–48` cameras (`1× 1080p @ 15 fps` OCR + `1× 720p @ 15 fps` overview per lane) | Ubuntu Server 24.04 / 26.04 LTS (bare-metal required above `8` OCR lanes) | `6–8` physical cores (`12–16` threads) | `16 GiB` minimum; **`32 GiB` recommended** with continual OCR, Cargo UFF, or multi-station adjudication | `1–2 TB` TLC / enterprise internal NVMe SSD **+ `1–2 TB` external USB 3.2 Gen 2 NVMe SSD (`OSCAR_BACKUP` in `continual` mode)** | Dedicated `1 GbE` sensor VLAN |
| **Type B — 50-Lane Major Port of Entry** *(covers `25–50` lanes @ `100%` OCR + Cargo UFF + multi-station adjudication + mobile walkers)* | `50` RPMs (`25–50` range) | `100` cameras: `50× 1080p @ 15 fps` (`1 s` GOP, OCR angle) + `50× 720p @ 15 fps` (overview) (`~175–300 Mbps` ingress) | **Ubuntu Server 24.04 / 26.04 LTS bare-metal strongly recommended** *(macOS Apple Silicon `OSCAR-Linux` `8 vCPU / 16–32 GiB` VM also certified)* | `8–12` physical P-cores (`4–8` cores sufficient for alarm-only or disabled OCR) | **`32 GiB` recommended** (`50`-lane + OCR + Cargo UFF + multi-station, giving comfortable margin above `8.2 GiB` peak JVM+native RSS; `16 GiB` minimum for baseline/no-UFF) | `2 TB` high-endurance internal NVMe SSD (`2–4 TB` recommended; `~0.81–1.11 TiB` over 10 yrs, `0.00 MiB` PG temp spill) **+ `2 TB` external USB 3.2 Gen 2 NVMe SSD (`OSCAR_BACKUP` in `continual` mode — strongly preferred over `single` for Year-3+ high-throughput sites)** | `1–2.5 GbE`+ dedicated sensor NIC |
| **Optional Central Federation Hub ([`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub))** | Multi-site Zero-Trust tunnel + SSO | Outbound HTTPS `443` from site `oscar-tunnel` connectors | Ubuntu 24.04 / 26.04 LTS VM (cloud or on-prem, public DNS + `443`) | `2+ vCPUs` | **`8 GiB` RAM** for Mode A (`--with-authentik` browser SSO console; ~`2.8 GiB` active RSS); **`4 GiB` RAM** for CLI-only Mode B | `40+ GB` SSD | Public IPv4 (`TCP 80/443`, `UDP 443`) |

> **Standard Bill-of-Materials Recommendation — Use `continual` USB NVMe Backup Mode Over `single` Snapshot Mode (Especially for Year-3+ High-Throughput Sites):**
> Keeping a rugged `1–2 TB` external USB 3.2 Gen 2 NVMe SSD (for example, Samsung T7 Shield or Crucial X9/X10 Pro on a dedicated `15 W` USB-C port or powered USB 3.2 hub) plugged into the server in **`continual` (`15`-minute) mode** via `/usb-backups` is strongly recommended over `OSCAR_BACKUP_MODE=single` for all physical deployments—and **essential for Year-3+ high-throughput (`9–50` lane) sites**:
> 1. **Hardware-failure isolation:** Stores `AES-256-CBC` encrypted secrets and `SHA-256`-verified PostgreSQL + Parquet + JPEG packs on physically separate flash media so an internal NVMe controller failure, power surge, or OS failure never loses multi-year portal history.
> 2. **Seconds-fast, `0.0 s`-downtime pre-upgrade backups:** Whenever an `OSCAR_BACKUP` USB NVMe drive is attached, the Zero-Login GUI System Updater (`/users?tab=update`), `sudo bash oscar.sh update apply --backup-first`, and `.\oscar.bat update apply --backup-first` automatically run online incremental `usb-backup sync` (`~5–20 s`, `0.0 s` portal downtime) instead of stopping the portal to rebuild a multi-tens-of-gigabyte cold `oscar-state.tar.gz` snapshot.
> 3. **Turnkey bare-metal server swap:** Pairs directly with the native 11-language **OSCAR Installer & Imager** app (and `./bin/oscar-ctl-<os>-<arch> image` from inside an extracted release folder) — boot a replacement server from the Autoinstall USB, plug in the site's existing `OSCAR_BACKUP` NVMe SSD, and restore all lanes, users, Passkeys, `.pmtiles`, and multi-year Parquet archives in one command via `sudo oscar-wizard`. See [`docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md`](../../docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md).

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

#### Projected multi-year storage & query latency (`5` Lanes vs. `50` Lanes, `4.5.19 Gelato` Split-at-Export, Sparse Catalog, Live-Only `dailyFile` & OCR enabled)

Under measured **OSCAR 4.6.10 (Empanada)** Split-at-Export (`RAW_TELEMETRY` write-once at `1.0x` write amplification + `oscar_archive_stream_set` sparse catalog cutting `oscar_archive_schema` by `99.9%` + event-only `RAW_EVENTS -> DAILY_EVENTS -> MONTHLY_EVENTS` Parquet V2 compaction across all `25` persisted streams with `"dailyFile"` short-circuited in `archive.liveOnlyOutputNames` for `-35.4%` telemetry rows and **`0.00 MiB` PostgreSQL temp-disk spills**, `100` occupancies/lane/day, `5%–10%` radiation alarm rate, `1× 1080p @ 15 fps` OCR + `1× 720p @ 15 fps` overview camera per lane, 24-hour MP4 grace, `secondaryFrameRetentionDays = 30` pruning 4 of 5 JPEGs down to `frame-03.jpg`, and `ocrCropRetentionDays = 365`):

| Reference Deployment | Steady `oscar` / `postgres` Anon RSS (Cgroup incl. Cache) & CPU | Hot Stage PG + Year-10 Full PostgreSQL Footprint | Net Annual Growth (`Parquet + frame-03.jpg + Catalog + CSVs`) | **Year 1** Total Disk | **Year 5** Total Disk | **Year 10** Total Disk | Certified Bounded Hot/Cold Query Latency (Year 1 → Year 10) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Type A — 5 Lanes / 10 Cameras (`5/5` OCR)** | `~1.8–2.9 GiB` (`~2.5–4.6 GiB` cgroup; `~49%` CPU) / `~65–120 MiB` (`~0.35–1.5 GiB` cgroup; `~1–11%` CPU; `0.00 MiB` spill) | `< 0.6 GiB` hot + `< 5 MiB` `oscar_archive_schema` (`~0.4–0.9 GiB` fresh 5L / `~2.36 GiB` on 10-yr 50L archive) | **`~7.6–10.6 GiB / yr`** (`~5.1–6.2 GiB` write-once telemetry + `~0.3 GiB` monthly events + `~1.8–3.6 GiB` JPEGs + `~0.45 GiB` catalog/CSV) | **`~9.0–12.0 GiB`** | **`~39–54 GiB`** | **`~77–107 GiB`** | **`15.3 ms` hot / `74.3 ms` cold / `67.7 ms` mixed** (`17.94×` Nginx gzip, `13.4 ms` HTTP on Win 11 WSL 2); `365d` report `< 1–2 s` |
| **Type B — 50 Lanes / 100 Cameras (`50/50` OCR)** | **`2.65–3.04 GiB`** (`3.81–4.14 GiB` cgroup; `66–120%` baseline / `~216%` 6-station swarm) / **`28–119 MiB`** (`592–888 MiB` cgroup; `5.6–42%` CPU; `0.00 MiB` spill) | `< 1.2 GiB` hot + `~13–25 MiB` `oscar_archive_schema` (**`2.27–2.79 GiB` measured Yr-10 PG DB** across `175.8k+` generations; `~1.5–4.0 GiB` band) | **`~80–110 GiB / yr`** (`~56–68 GiB` write-once telemetry + `~1.5–2.0 GiB` monthly events + `~18–36 GiB` JPEGs + `~4.0 GiB` catalog/CSV) | **`~91–122 GiB`** | **`~413–564 GiB`** | **`~0.81–1.11 TiB`** | **Ubuntu 50L:** **`12.3 ms` hot / `49.5 ms` cold / `62.8 ms` mixed** (`9.3 ms` HTTP); **macOS `arm64` 50L:** **`6.0 ms` hot / `25.6 ms` cold / `25.1 ms` mixed** (`8.5 ms` HTTP); `10-yr` `532k`-row reports `13–19 s` |
| **Per Mobile Detector (`RS-350` Backpack / `OSCAR-MIKE` Phone)** | `< 20 MiB` JVM incremental | `0` rows in `ONLY oscar.obs` (`PARQUET_PRIMARY` allowlisted) | **`~1.5–4.4 GiB / yr`** (`8h/day` patrol) or **`~4.4–13 GiB / yr`** (`24/7` continuous 1,024-ch spectra + 1 Hz GPS in `RAW_TELEMETRY`) | `~1.5–13 GiB` | `~7.5–65 GiB` | `~15–130 GiB` | Bounded `<= 24 h` `/map` patrol-track replay; `< 50 ms` live `/lane-view` spectrum |

*(See [`docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md`](../../docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md#3-multi-year-system-resources--performance-projections-5-lane--50-lane-reference-deployments) for the full Day 1 → Year 10 subsystem breakdown and live 4-platform telemetry.)*

#### Native Ubuntu Server 24.04 & 26.04 LTS vs. macOS Apple Silicon vs. Windows 11 + WSL 2 at scale

Under sustained **10-year 50-lane + 100-camera** `PARQUET_PRIMARY` operation on **OSCAR 4.6.10 (Empanada)** (`JDK 25 LTS` + `-XX:+UseCompactObjectHeaders` + G1GC idle-heap uncommitting inside `-Xms1g -Xmx6g` + PostgreSQL 19.0 + hybrid ONNX OCR + Predictive Subsystem Health), `oscar` holds steady at **`2.65–3.04 GiB` anonymous RSS** (`3.81–4.56 GiB` cgroup including OS file cache; bursts up to **`8.2 GiB` peak JVM + native RSS** during concurrent 30-minute DuckDB/OCR/Cargo UFF/retention cycles — making **`32 GiB` RAM** the recommended tier for 50-lane + OCR + Cargo UFF + multi-station sites vs. **`16 GiB`** for `<= 16`-lane standard sites). Over the same 24-hour window, `postgres` holds at **`28–119 MiB` anonymous RSS** (`592–888 MiB` cgroup on Linux/macOS; `1.50 GiB` avg / `2.25 GiB` peak on Windows WSL 2) with **`0.00 MiB` PostgreSQL temp-disk spills**, **`0` restarts**, and **`0` OOMs**:

- **Ubuntu Server 24.04 & 26.04 LTS (native Linux Docker bridge + native `ext4`/ZFS NVMe):** Delivers metronome-steady `200 ms` (`5 Hz`) RPM sample ingestion across all `50` lanes with zero TCP reader bunching (**`120%` OSCAR / `5.6%` PG CPU** on bare-metal OpenZFS staging baseline; **`216%` OSCAR / `42%` PG CPU** and `33.5%` host CPU under sustained 6-station continuous fast-drain adjudication + `50/50` OCR with `10.3 GiB` free on a `16 GB` host; **`9.3 ms` HTTP**, **`12.3 ms` hot / `49.5 ms` cold / `62.8 ms` mixed** Year-10 queries across `175.8k+` Parquet generations, **`39.91×`** Nginx gzip, and **`13–19 s`** 10-year `532k`-row reports). **Choose Ubuntu Server 24.04 or 26.04 LTS bare-metal for `25–50+` lane portals, `50–100` camera deployments, or `> 8` OCR lanes.**
- **macOS Apple Silicon (`OSCAR-Linux` headless `vz` / Lima native `ext4` `arm64` VM):** Certified at full **50-lane 10-year scale** (`8 vCPU / 16 GiB RAM`, `400 GiB` APFS-sparse `ext4` disk) under 6-station continuous adjudication at **`66.3%` OSCAR / `12.9%` PG CPU** (`14.5%` VM CPU, `10.5 GiB` VM RAM free), **`2.65 GiB` anon (`4.14 GiB` cgroup) `oscar` RAM**, **`119 MiB` anon (`841 MiB` cgroup) `postgres` RAM**, **`8.5 ms` HTTP**, and **`6.0 ms` hot / `25.6 ms` cold / `25.1 ms` mixed** Year-10 queries (`0` restarts, `0` OOMs).
- **Windows 11 + Headless `OSCAR-Linux` (WSL 2) / Docker Desktop:** Routes inbound sensor TCP streams through virtualized Hyper-V networking and WSL 2 storage (mitigated by `ParquetArchiveReader.isPathOn9pMount()` and `Local9pParquetCache`'s bounded `2–8 GiB` native `ext4` cache). **Windows 11 + WSL 2 is well-suited for Type A (`1–8` lane, e.g. `5–6` lane) portals with `100%` per-lane OCR** — empirically measured on a 10-year `175.9k`-generation archive with 6 live lanes + continuous adjudication at **`2.91 GiB` anon (`4.56 GiB` cgroup, `6.90 GiB` peak) `oscar` RAM**, **`65 MiB` anon (`1.50 GiB` cgroup, `2.25 GiB` peak) `postgres` RAM**, **`48.9%` OSCAR / `11.0%` PG CPU**, **`11.1–12.0 GiB` `vmmemWSL`**, **`13.4 ms` HTTP**, and **`15.3 ms` hot / `74.3 ms` cold / `67.7 ms` mixed** queries (`0` restarts, `0` OOMs). Size multi-year Windows 11 hosts with **`32 GB` host RAM and `12–16 GB` in `%USERPROFILE%\.wslconfig`** (`8–12 GB` minimum for fresh `16 GB` Type A hosts), use dedicated internal NVMe storage (never external USB drives for active volumes), and run `.\oscar.bat prepare-host`. Federate higher-density (`25–50` lane) portals onto an Ubuntu Server 24.04 / 26.04 LTS bare-metal HQ node.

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

`-Mode apply` hardens Windows 11 for unattended 24/7 operation:

- **Power & thermal stability:** Sets AC/DC sleep, unattended-sleep, hibernate, disk spin-down, and display-idle timeouts to `0` (preventing S0 Modern Standby `Kernel-Power 506` on monitor blank), locks AC processor scheduling to `PROCTHROTTLEMIN/MAX=100%` and `PERFEPP=0` (leaving DC battery untouched), disables hibernation/Fast Startup unless `-KeepHibernate` is passed, sets lid-close to `Do nothing`, disables USB selective suspend, USB 3 LPM, PCIe ASPM, and WMI `MSPower_DeviceEnable`, and disables NIC power saving with `-NoRestart` so active SSH stays up.
- **Recovery, updates & paths:** Enables `CrashControl` `AutoReboot=1` with kernel dump retention (`CrashDumpEnabled=7`), sets `sshd` and `w32time` to `Automatic`, configures Windows Update (`NoAutoRebootWithLoggedOnUsers=1`, `AlwaysAutoRebootAtScheduledTime=0`, `AUOptions=3`), and enables Win32 `LongPathsEnabled=1`.
- **WSL 2 & Docker Desktop tuning:** Non-destructively merges `%USERPROFILE%\.wslconfig` (preserving unrelated user keys while setting `memory`, `processors`, `swap=2GB`, `[experimental] autoMemoryReclaim=gradual`, and optional `networkingMode`, and automatically stripping unsafe `sparseVhd=true` which Microsoft disabled in WSL `2.5.6+` / `2.7.x` due to ext4/NTFS corruption), adds narrow Windows Defender and Windows Search (`WSearch`) exclusions for OSCAR storage and WSL VHDX folders, and registers `OSCAR-WslMaintenance` (6-hourly host fallback automatically refreshed on `init`, `start`, `restart`, and `upgrade`, paired with the 5-minute in-VM `oscar-wsl-mem-maintenance.timer` on `wsl-native` running `vm.vfs_cache_pressure=200`, `vm.swappiness=10`, `vm.compaction_proactiveness=40`, conditional slab-only `echo 2 >/proc/sys/vm/drop_caches` + `compact_memory` without `sync` when `SReclaimable > 2 GiB` or `Normal`-zone `order >= 7 < 32`, a rate-limited `1/hr` `echo 1` clean-page-cache fallback guarded by a `512 MiB` floor, and bounded conditional pre/post continual-backup compaction hooks so PostgreSQL and DuckDB OS page caches remain hot). On Docker Desktop hosts, it also hardens `settings-store.json` (`UseResourceSaver=false`, `EnableScout=false`) and registers `OSCAR-DockerDesktop-BootStart` (Session 0 S4U) plus `OSCAR-DockerDesktop-AutoStart` without performing risky unattended boot-time VHDX compaction.
- **Headless WSL 2 Native Docker Engine (`OSCAR-Linux`, optional Docker-Desktop-free runtime):** Windows 11 hosts can run native `docker-ce` directly inside an isolated Ubuntu 24.04 WSL 2 distro (`OSCAR-Linux`) backed by a safe non-sparse dynamic `ext4.vhdx` (`ext4` reuses freed rolling-ring blocks in place while 10-year Parquet archives live directly on NTFS), with `[interop] enabled=false`, SHA-256-verified rootfs and GPG-fingerprint-pinned Docker packages, `SYSTEM`/`Administrators`-only VHDX ACLs, Hyper-V Firewall inbound `Block` auditing, owning-Administrator `S4U` Scheduled Tasks, and `C:\ProgramData\OSCAR\runtime.json` (`wsl-native`) routing. `/health?tab=infrastructure` surfaces physical VHDX allocation alongside **Active `ext4`** (`wslVhdxExt4UsedBytes`) and **Reclaimable slack** (`wslVhdxSlackBytes`) so administrators can distinguish reclaimable VHDX slack from active data growth. To shrink VHDX slack during a scheduled maintenance window on AC power, administrators can either click **Compact WSL Virtual Disk...** (`wsl-vhdx-compact`) in `/health?tab=infrastructure` or run `-Mode compact -Confirm COMPACT` from PowerShell (both support bounded, cancelable wait-for-idle queueing via `-WaitForIdleSeconds` so compaction waits safely for any active `OSCAR-ContinualBackup` or maintenance lock to finish, allows **Cancel Wait** before stopping OSCAR, and fail-closed re-validates AC/UPS power, non-reparse VHDX safety, PostgreSQL `CHECKPOINT;`, ordered stop, on-demand `fstrim`, distro-scoped termination + exclusive handle check, legacy sparse-flag clear, `Optimize-VHD`/`diskpart` compaction, automatic restart, and `/healthz` + PostgreSQL parity):

```powershell
.\oscar-migrate-wsl.ps1 -Mode plan
.\oscar-migrate-wsl.ps1 -Mode provision
.\oscar-migrate-wsl.ps1 -Mode migrate
.\oscar-migrate-wsl.ps1 -Mode compact -Confirm COMPACT -WaitForIdleSeconds 1800
.\oscar-migrate-wsl.ps1 -Mode patch
.\oscar-migrate-wsl.ps1 -Mode patch -IncludeDocker
.\oscar-migrate-wsl.ps1 -Mode restart-guest -WaitForIdleSeconds 1800
.\oscar-migrate-wsl.ps1 -Mode reclaim-docker-desktop -Confirm RECLAIM
.\oscar.bat maintenance-gui
```

- **Dedicated-Admin Windows GUI Maintenance Utility (`oscar-maintenance-gui.ps1`, Start Menu -> OSCAR Maintenance Utility):** Installed automatically under the All-Users Start Menu with the `SLDF_RUNAS_USER` UAC flag (`0x20` at byte `0x15`) by `configure-windows-host.ps1 -Mode apply`, `oscar-migrate-wsl.ps1`, and `oscar-setup.ps1`. Any authorized Windows Administrator can click the Start Menu icon from a Standard operator desktop (or run `.\oscar.bat maintenance-gui`), elevate via native Windows UAC, and run host posture audits, online/air-gapped `OSCAR-Linux` security & Docker patching, controlled guest restarts, non-sparse VHDX compaction, USB NVMe backup sync, queued wait-for-backup upgrades (with live **Cancel Wait**), or Support Bundle export without memorizing CLI commands. If the elevated Administrator is the `OSCAR-Linux` `ownerSid`, actions run directly; if another local/domain Administrator elevates (optionally restricted via `OSCAR_MAINTENANCE_ADMIN_GROUP`), WSL-bound actions dispatch through the ACL-locked `C:\ProgramData\OSCAR\maintenance-queue` to the on-demand `OSCAR-Maintenance-Worker` `S4U` Scheduled Task running under `ownerSid` with zero shared password, automatic offline `.deb`/`.zip` staging, and per-admin `audit.jsonl` logging.
- **Queued Wait-for-Backup Upgrades (Linux & Windows):** System updates triggered via **Users & Access -> System Update**, `oscar.sh/oscar.bat update apply`, `oscar.sh/oscar.bat upgrade`, or **OSCAR Maintenance Utility** automatically pause new continual backups and wait cleanly (`--wait-for-backup-seconds` / `-WaitForBackupSeconds`, default `1800 s`, range `0..3600 s`) for any active backup or storage lock to finish while displaying live `WAITING_FOR_BACKUP` progress and an inline **Cancel Wait** button (`POST /sensorhub/oscar/system-update/cancel-wait` -> `CANCELLED`, safely restoring the backup schedule without touching running containers).

#### Windows 11 `wsl-native` (`OSCAR-Linux`) Security Posture, Account Separation & Ongoing Maintenance

Switching Windows 11 from Docker Desktop to headless `dockerd` inside `OSCAR-Linux` removes Docker Desktop's Electron UI, updater daemon, and `docker-users` pipe. However, it changes the host account boundary and splits Docker Desktop's bundled VM updates into explicit maintenance responsibilities:

- **Provision under a dedicated local Windows Administrator account:** WSL 2 distributions live per Windows user SID (`HKCU\Software\Microsoft\Windows\CurrentVersion\Lxss`), not under `SYSTEM`. Any unelevated process running under the owning Windows user can invoke `wsl.exe -d OSCAR-Linux -u root` without a UAC prompt and gain full Docker, PostgreSQL, and container secret access. Create a dedicated local Administrator service account (for example `oscar-svc`) solely for OSCAR administration, and never use it for web browsing, email, or daily desktop work.
- **Keep daily operators on a separate Standard Windows account:** Sign workstation operators into a Standard (non-Administrator) account (for example `oscar-operator`) and access OSCAR only through HTTPS in the browser. That Standard account cannot see `OSCAR-Linux` (`HKCU` isolation) and is blocked from `ext4.vhdx`, `C:\ProgramData\OSCAR\runtime.json`, and `C:\oscar` by `SYSTEM`/`Administrators`-only NTFS ACLs. Because all 8 OSCAR Scheduled Tasks run under the owning Administrator's elevated `S4U` principal, `oscar-svc` does not need to stay interactively signed in after provisioning.
- **BitLocker & NTFS mount hygiene:** Enable BitLocker full-disk encryption on `C:\` and any archive drive so `ext4.vhdx` and NTFS secrets remain encrypted at rest. `OSCAR-Linux` mounts NTFS with `[automount] options="metadata,dmask=000,fmask=111"` so non-root containers can write to bind-mounted archive and IPC folders, while Windows NTFS ACLs continue bounding access to the owning account's token.
- **Automated `host-check` security & patch audits:** On `wsl-native`, `.\oscar.bat host-check` audits `wsl-native-owner-account` (verifying the owning SID stays in local `Administrators` and flagging cloud/interactive logins) and `wsl-native-guest-patching` (verifying `apt-daily-upgrade.timer` is enabled, flagging `/var/run/reboot-required`, and reporting the held `docker-ce` version).

| Maintenance Responsibility | Owner | Required Cadence & Procedure |
| --- | --- | --- |
| **WSL 2 platform & Linux kernel (`wsl --update`)** | Site admin / Windows Update | Audit `wsl --version` quarterly or on kernel CVEs. During maintenance, run `oscar.bat stop`, `wsl --update` (or offline Microsoft WSL `.msi` on air-gapped sites), and `oscar.bat start`. |
| **`OSCAR-Linux` Ubuntu 24.04 security patches** | Automated (connected) / Admin (air-gapped) | Connected hosts apply security-only updates daily via `unattended-upgrades` (`Automatic-Reboot "false"`). Air-gapped sites patch offline via `-Mode patch`; if `host-check` flags `/var/run/reboot-required`, restart the distro during maintenance (`-Mode patch` or `oscar.bat stop` -> `wsl --terminate OSCAR-Linux` -> `oscar.bat start`). |
| **Docker Engine CE & `containerd.io` CVEs** | Site admin (deliberately held) | `docker-ce`, `docker-ce-cli`, `containerd.io`, and `docker-compose-plugin` are `apt-mark hold`-pinned so unattended upgrades never restart OSCAR mid-shift. Run `.\oscar-migrate-wsl.ps1 -Mode patch -IncludeDocker` (or pass `-DockerDebDir`, or use **OSCAR Maintenance Utility**) quarterly or on `runc`/`containerd`/`dockerd` CVEs. |
| **Windows 11 OS patches & planned reboots** | Site admin | Because `prepare-host` blocks surprise mid-shift Windows Update reboots (`NoAutoRebootWithLoggedOnUsers=1`), schedule planned monthly or quarterly Windows reboots. |
| **Owning admin account & BitLocker** | Site admin | Never delete, rename, or remove local Administrator rights from the owning `OSCAR-Linux` account (doing so breaks all 8 `S4U` Scheduled Tasks); keep BitLocker active on all storage volumes. |
| **WSL slab memory, image pruning & VHDX compaction** | Mostly automated / Admin on demand | Automated: 5-minute in-VM `oscar-wsl-mem-maintenance.timer`, bounded pre/post continual-backup compaction hooks, 6-hour host `OSCAR-WslMaintenance` fallback (refreshed on every upgrade), and `OSCAR_KEEP_PRIOR_RELEASES=1` image cleanup. On demand: inspect Active `ext4` vs. Reclaimable slack on `/health?tab=infrastructure` and compact only when needed on AC power. |
| **Ubuntu 24.04 guest LTS lifecycle (May 2029)** | Long-term OSCAR release / Admin | `OSCAR-Linux` runs Ubuntu 24.04 LTS (`noble`, standard security support through May 2029). Re-provisioning onto a newer LTS rootfs before 2029 leaves 10-year NTFS Parquet archives untouched. |

- **Zero-idle-poll host IPC & bounded lifecycle retention:** Host agents (`oscar-usb-backup`, `oscar-sandbox`, `oscar-host-admin`, `oscar-update`) watch bind-mounted `./host-ipc/` directories directly (`0` idle `docker` spawns on Windows and Linux). After verified upgrades, `oscar-update` retains the active release plus `OSCAR_KEEP_PRIOR_RELEASES` (default `1`) rollback release, pruning older release directories, unused OSCAR images, stale build cache, and orphaned backup staging volumes automatically.

First-time Docker Desktop installation and license acceptance require one interactive administrator desktop session; afterward, pre-logon cold recovery and SSH administration run unattended. `host-check` audits LAN IPv4 `PrefixOrigin` (`network-address-stability`; pass `-AllowDhcpAddress` for router DHCP reservations), `wsl2-sparse-vhd`, `gateway-tls-cert` (`<= 30 d` WARN, `<= 7 d`/expired FAIL), and `postgres-xid-headroom`. On trusted site LANs where new Ethernet adapters default to Windows' `Public` firewall profile, pass `-ConfigureLanHttpsFirewall` to switch wired `802.3` adapters to `Private` and add a scoped `OSCAR-HTTPS-Gateway-In` rule (`TCP 443,80`, `Private,Domain`, `LocalSubnet` + Tailscale CGNAT). For field deployments on unreliable utility power — especially hosts using consumer NVMe drives without capacitor-backed Power-Loss Protection (PLP) beneath Windows NTFS and Hyper-V VHDX — always attach a supported UPS, enable `oscar.bat ups configure` (`oscar-ups.ps1`), keep Windows disk write-cache buffer flushing intact, and prefer bare-metal Ubuntu Server LTS with `oscar-ups.sh` where possible (see [UPS_MONITORING_GUIDE.md](../../docs/UPS_MONITORING_GUIDE.md)).

### Ubuntu 24.04 & 26.04 LTS unattended server preparation, hotel-room staging & air-gapped cutover

Ubuntu Server 24.04 and 26.04 LTS default to a `100 GiB` `ubuntu-lv` root logical volume even on multi-terabyte NVMe drives, offer a Snap-confined `docker` installer checkbox that breaks bind mounts, leave `unattended-upgrades` or desktop sleep targets unguarded, and can stall boot for 120 seconds on air-gapped multi-NIC portals without internet or DHCP. Run `configure-ubuntu-host.sh` through `oscar.sh` before or after `init` (and see [UBUNTU_FIELD_SETUP_GUIDE.md](../../docs/UBUNTU_FIELD_SETUP_GUIDE.md) plus `ubuntu/` for declarative `autoinstall`, Netplan, and Ansible templates, bootable USB links, and unknown-IP sensor discovery):

```sh
sudo bash oscar.sh host-check
sudo bash oscar.sh prepare-host --expand-lvm --configure-ufw
```

`host-check` audits Ubuntu LVM headroom, Docker/Compose health, `gateway-tls-cert` expiration (`<= 30 d` WARN, `<= 7 d`/expired FAIL), `postgres-xid-headroom` (`age(datfrozenxid)`), SSH hardening, and network stability. In `compose.yaml` and `.env.example`, OSCAR tunes PostgreSQL 19.0 (`shm_size: 256m`, `shared_buffers=512MB`, `work_mem=32MB`, `random_page_cost=1.1`, `effective_io_concurrency=64`, `io_method=worker`, `io_max_workers=6`, `io_combine_limit=256kB`, `wal_compression=lz4`, preventing parallel maintenance from exhausting `/dev/shm`), prunes `~112 MiB` of unused foreign-arch JavaCPP/FFmpeg native JARs (`oscar-4.6.10.zip`: `588 MiB -> 476 MiB`), and configures JDK 25 LTS `OSCAR_JAVA_OPTS` with compact object headers and G1GC concurrent periodic idle-heap uncommitting (`-XX:+UseCompactObjectHeaders -XX:G1PeriodicGCInterval=300000 -XX:+G1PeriodicGCInvokesConcurrent -XX:MinHeapFreeRatio=15 -XX:MaxHeapFreeRatio=35` — empirically selected over Generational ZGC after live 50-lane Ubuntu testing measured `2.36 GiB` RAM and `45.8%` CPU on G1GC vs. `6.54 GiB` RAM and `327.5%` CPU on ZGC, while `-XX:AOTCache` is omitted because OpenJDK 25 disables non-system class archiving under `org.sensorhub.utils.NativeClassLoader`).

When pre-staging a server off-site (for example, on hotel Wi-Fi/DHCP with the site schematic in hand before traveling to an offline, no-DHCP portal):

```sh
sudo bash oscar.sh configure-wifi             # optional: join WPA2/WPA3-Personal Wi-Fi on bench/headless server (Ethernet always wins; --disable removes cleanly)
sudo bash oscar.sh identify-nics --watch      # plug/unplug a cable to label physical RJ45 ports
sudo bash oscar.sh stage-site-network         # stages /etc/oscar/staged-netplan/90-oscar-site.yaml without dropping hotel DHCP
sudo bash oscar.sh init                       # embeds both current & staged site static IPs into tls/server.crt
# ...after arriving on-site and connecting switch cables:
sudo bash oscar.sh apply-site-network         # backs up DHCP Netplan, applies static IPs, refreshes TLS SANs & verifies health
sudo bash oscar.sh discover-devices --interface enp2s0   # optional: scan wire for unknown camera/RPM IPs
```

#### Ubuntu Server Browser-Managed vs. CLI-Only Maintenance Matrix

Ubuntu Server deployments separate routine browser-driven administration (handled through OSCAR Viewer's detached, zero-`docker.sock` host agents) from bootstrap, destructive, and OS-level operations that intentionally remain host-CLI-only:

| Maintenance Area | Browser-Managed (`OSCAR Viewer`) | Host CLI-Only (`sudo bash oscar.sh` / Ubuntu Shell) |
| --- | --- | --- |
| **Lanes, Cameras, Users, SOP & Extensions** | Unified `/admin`, `/users`, `/extensions` (add/edit lanes, RPMs, cameras, CSV import/export, Passkeys/RBAC, Vehicle OCR, Cargo UFF, WebRelay, EML, 4-level Site Reference). | Break-glass admin recovery (`sudo bash oscar.sh reset-admin-password`) when all admin logins are lost. |
| **OSCAR Releases & Updates** | **Users & Access -> System Update** (`oscar-update-agent.timer`, Ed25519 signature verification, queued wait-for-backup with live **Cancel Wait**, automatic rollback on failed healthcheck). | First-time `init`, manual offline sibling `upgrade`, or explicit `--allow-unsigned` lab overrides (`sudo bash oscar.sh update apply ...`). |
| **Routine Host Health, Logs, TLS SANs, UPS & Archive Holds** | **Status of Health -> Infrastructure** (`/health?tab=infrastructure` via `oscar-host-admin-agent.timer`: `host-check`, host telemetry snapshot, redacted container logs, Root CA `.crt` download, TLS SAN refresh, UPS configuration & dry-run, archive status/verify & legal holds, read-only Sensor-LAN scan, Hub enrollment, CAS RPM Proxy lifecycle). | Initial host hardening (`sudo bash oscar.sh prepare-host --expand-lvm --configure-ufw`), UFW firewall or SSH policy changes, and destructive `archive purge`. |
| **Backups & Disaster Recovery** | **USB Backups (`/usb-backups`)** (`oscar-usb-backup-agent` / `oscar-continual-backup.timer`: status, incremental sync, safe eject, key-file verification). | Full bare-metal or single-snapshot restores (`sudo bash oscar.sh restore ...` / `sudo bash oscar.sh usb-backup restore ... --confirm RESTORE`) and offline `prepare-drive` formatting when required. |
| **Training Sandbox (`:8444`) & Support Bundles** | Start/extend/reset/stop ephemeral `:8444` Training Sandbox (`oscar-sandbox-agent.timer`) and download redacted Flight Recorder Support Bundles in `/health`. | Emergency terminal Support Bundle (`sudo bash oscar.sh support-bundle`) if the web gateway is unreachable; Multi-Tenant Academy orchestration (`sudo bash oscar.sh academy ...`). |
| **Networking, NIC Cutover & OS/Docker Patching** | View interface status, read-only Sensor-LAN discovery, `/boot` & OS patch telemetry, **Check OS Updates**, **Export Air-Gapped Manifest**, and confirmed **Apply OS Updates** (with optional controlled reboot & TPM2 guard) in `/health?tab=infrastructure`. | `identify-nics`, `configure-wifi`, `stage-site-network`, `apply-site-network`, `rollback-network`, air-gapped `oscar.sh os-patch build-bundle` / `--bundle <ZIP>`, Docker Engine major-version jumps (`--include-docker-major`), LUKS2/TPM2 recovery, and clean Ubuntu LTS reinstalls (`24.04 -> 26.04`). |

## Administrative CLI

Use `.\oscar.bat` on Windows and `./oscar.sh` on Ubuntu or macOS from inside the extracted release folder. The Windows launcher invokes Windows PowerShell 5.1 (`powershell.exe`); PowerShell 7 is not required.

Opening either launcher with no arguments starts a persistent `oscar>` administration menu. On Windows, double-clicking `oscar.bat` requests UAC elevation automatically; an Administrator Windows PowerShell 5.1 window does not need to be opened first. On graphical Ubuntu, opening the executable `oscar.sh` starts the menu in a terminal. Desktop file-execution policy varies, so direct terminal commands remain the supported fallback. Ubuntu Server has no graphical launcher and is administered from its terminal.

The menu accepts the same command and options shown below. For example, enter `init`, `status`, `logs -Service postgres -Follow` on Windows, or `logs --service postgres --follow` on Ubuntu. Enter `exit` to close the menu. Supplying arguments directly bypasses the menu, preserving automation compatibility.

| Action | Windows (from release folder) | Ubuntu / macOS (from release folder) |
| --- | --- | --- |
| Initialize | `.\oscar.bat init` | `sudo bash ./oscar.sh init` |
| Check prerequisites | `.\oscar.bat check` | `sudo bash ./oscar.sh check` |
| Audit host power/LVM/NIC readiness | `.\oscar.bat host-check` | `sudo bash ./oscar.sh host-check` |
| Ubuntu OS & Docker security patching | `.\oscar-migrate-wsl.ps1 -Mode patch` | `sudo bash ./oscar.sh os-patch status\|check\|apply\|export-manifest\|build-bundle\|verify-bundle` |
| Apply unattended server settings | `.\oscar.bat prepare-host` | `sudo bash ./oscar.sh prepare-host --expand-lvm` |
| Identify physical NIC ports | Not applicable | `sudo bash ./oscar.sh identify-nics --watch` |
| Stage / apply / roll back static site IPs | Not applicable | `sudo bash ./oscar.sh stage-site-network` / `apply-site-network` / `rollback-network` |
| Configure or disable optional bench/staging Wi-Fi | Not applicable | `sudo bash ./oscar.sh configure-wifi [--status \| --disable]` |
| Discover unknown RPM & camera IPs | Not applicable | `sudo bash ./oscar.sh discover-devices --interface NIC` |
| Refresh self-signed TLS SANs after IP change | `.\oscar.bat refresh-tls` | `sudo bash ./oscar.sh refresh-tls` |
| Break-glass admin password recovery | `.\oscar.bat reset-admin-password` | `sudo bash ./oscar.sh reset-admin-password` |
| Verify offline media | `.\oscar.bat verify` | `sudo bash ./oscar.sh verify` |
| Start / Stop / Restart | `.\oscar.bat start\|stop\|restart` | `sudo bash ./oscar.sh start\|stop\|restart` |
| Status / Logs / Support bundle | `.\oscar.bat status\|logs\|support-bundle` | `sudo bash ./oscar.sh status\|logs\|support-bundle` |
| Zero-secret 4-level Site Reference export | `.\oscar.bat site-reference [-Format html\|json] [-Lang en]` | `sudo bash ./oscar.sh site-reference [--format html\|json] [--lang en]` |
| Upgrade / Zero-login update | `.\oscar.bat upgrade` / `.\oscar.bat update check\|apply` | `sudo bash ./oscar.sh upgrade` / `sudo bash ./oscar.sh update check\|apply` |
| Coordinated single-snapshot backup & verify | `.\oscar.bat backup` / `.\oscar.bat backup-verify -BackupId ID` | `sudo bash ./oscar.sh backup` / `sudo bash ./oscar.sh backup-verify ID` |
| Single-snapshot restore (`single` mode) | `.\oscar.bat restore -BackupId ID -Confirm ID` | `sudo bash ./oscar.sh restore --backup ID --confirm ID` |
| Continual / occasional USB NVMe backup | `.\oscar.bat usb-backup status\|sync\|eject\|attach\|restore` | `sudo bash ./oscar.sh usb-backup status\|sync\|eject\|attach\|restore` |
| Zero-Trust remote access tunnel (`oscar-federation-hub`) | `.\oscar.bat remote-access enable\|status\|logs\|rotate-key\|disable` | `sudo bash ./oscar.sh remote-access enable\|status\|logs\|rotate-key\|disable` |
| Side-by-side CAS Rapiscan RPM edge proxy | `.\oscar.bat rpm-proxy configure\|start\|stop\|status\|logs\|validate\|disable` | `sudo bash ./oscar.sh rpm-proxy configure\|start\|stop\|restart\|upgrade\|status\|logs\|validate\|disable` |
| Native UPS monitoring & controlled shutdown | `.\oscar.bat ups configure\|status\|simulate\|shutdown` | `sudo bash ./oscar.sh ups configure\|status\|simulate\|shutdown` |
| Read-only host health telemetry (`SMART`/disk/CPU/RAM) | `.\oscar.bat host-health install\|snapshot\|status\|uninstall` | `sudo bash ./oscar.sh host-health install\|snapshot\|status\|uninstall` |
| Detached Zero-SSH host-admin bridge (`/health?tab=infrastructure`) | `.\oscar.bat host-admin status\|install-agent\|process-once\|uninstall-agent` | `sudo bash ./oscar.sh host-admin status\|install-agent\|process-once\|uninstall-agent` |
| Archive status, integrity & retention holds | `.\oscar.bat archive status\|verify\|hold list` | `sudo bash ./oscar.sh archive status\|verify\|hold list` |
| Ephemeral Training Sandbox (`:8444`) | `.\oscar.bat sandbox start\|extend\|status\|reset\|stop` | `sudo bash ./oscar.sh sandbox start\|extend\|status\|reset\|stop` |
| Multi-Tenant OSCAR Academy (`:8445`) | Not applicable | `sudo bash ./oscar.sh academy init\|start\|stop\|status\|sessions\|kick\|enable-tunnel\|disable-tunnel` |
| macOS headless Apple `vz` / Lima `ext4` VM | Not applicable | `bash ./oscar.sh macos check\|provision\|patch\|restart-vm\|compact\|ups-sync\|shell\|destroy` *(macOS)* |

Directly invoked mutating commands require an elevated Windows PowerShell 5.1 window on Windows or root privileges on Ubuntu. The Windows menu obtains elevation through UAC, and the Ubuntu menu invokes `sudo` when a selected command requires it.

### Detached Zero-SSH Host Administration Bridge (`oscar-host-admin.{sh,ps1}`)

OSCAR 4.6.10 provides browser-based host administration in **Status of Health -> Infrastructure (`/health?tab=infrastructure`)** without mounting `docker.sock` inside any container. During `init` and `upgrade`, OSCAR registers the detached host bridge (`oscar-host-admin.sh` via `oscar-host-admin-agent.timer` every `5 s` on Ubuntu; `oscar-host-admin.ps1` via the `OSCAR-HostAdminAgent` `SYSTEM` Scheduled Task on Windows 11). Administrators can also inspect or manage the agent manually with `sudo bash oscar.sh host-admin status|install-agent|uninstall-agent` or `.\oscar.bat host-admin status|install-agent|uninstall-agent`.

The bridge watches `./host-ipc/host-admin-control` (with legacy `.moduledata` fallback) and executes only strictly allowlisted, schema-validated actions requested by authenticated OSCAR Administrators (CSRF-protected). Supported operations include UPS configuration and dry-runs, TLS Root CA `.crt` download and SAN refresh, cold-tier archive status/verification and legal holds, `host-check`, host health snapshots, redacted container logs, read-only Sensor-LAN discovery, Zero-Trust Federation Hub enrollment, and CAS RPM Proxy lifecycle. On Windows 11 + WSL 2 hosts only, the bridge also exposes guided, cancelable wait-for-idle WSL 2 virtual disk compaction (`wsl-vhdx-compact`, cancelable via `POST /sensorhub/oscar/host-admin/cancel`). Destructive or bootstrap operations (`init`, `restore`, `archive purge`, `reset-admin-password`, and SSH/firewall hardening) intentionally remain host-CLI-only.

`start`, `stop`, and `restart` never build or download images. `init` and `upgrade` may prepare missing images for a connected release. After building the local OSCAR/PostGIS images, setup rechecks the complete inventory and pulls the gateway only if it is still absent; an already-cached pinned gateway therefore does not create an unnecessary registry or credential-helper dependency. If `offline-images.tar` is present, every mutating setup run re-verifies the exact bundle inventory against the co-packaged `SHA256SUMS` and loads that checksum-verified archive even when same-version tags already exist locally. It never substitutes a stale local image for the selected bundle and fails if any required image remains unavailable afterward. Because the manifest is bundled and unsigned, this is an integrity check, not publisher or release-origin authentication. Sites that require origin authentication must verify the outer ZIP against an independently trusted detached signature or provenance attestation before offline transfer.

On Windows, connected setup builds the two release-local images with explicit
`docker build` contexts after validating the deployment paths. This avoids the
Docker Compose 5.6/Buildx 0.37 filesystem-entitlement regression that can
misclassify an in-tree Dockerfile and request an unavailable `fs.read` approval.
OSCAR does not disable Bake filesystem checks globally or grant wildcard host
filesystem access; the image tags, release version argument, and PostgreSQL
platform remain identical to `compose.yaml`.

Use the launchers for a complete stop or restart rather than issuing an unscoped multi-service
`docker compose stop` or `docker compose restart`. The supported launchers stop the tunnel and
gateway first, wait for OSCAR to finish its bounded journal and module shutdown while PostgreSQL
remains available, stop PostgreSQL last, and sweep any remaining running `oscar` project containers.
Restore uses the same dependency-safe order before replacing state.

On Windows 11, background `SYSTEM` Scheduled Tasks (`OSCAR-UsbBackupAgent`, `OSCAR-SandboxAgent`,
`OSCAR-UpdateAgent`, and `OSCAR-HostAdminAgent`) stay quiescent while `oscar` is stopped. They
probe for a running `oscar` container with `docker ps` and never spawn ephemeral `docker run --rm`
containers while the stack is down. Scheduled `OSCAR-ContinualBackup` ticks (`sync -IfAttached -Scheduled`)
skip cleanly with exit `0` while PostgreSQL is stopped and resume automatically once `oscar.bat start`
brings the stack back online.

Offline releases are published in three official profiles:

- **Windows 11 x86-64 `offline-full`** (`oscar-4.6.10-windows-x86_64-offline-full.zip`): contains OSCAR images plus the approved WSL 2 / OSCAR-Linux runtime and prerequisite installers.
- **Windows 11 x86-64 `offline-images`** (`oscar-4.6.10-windows-x86_64-offline-images.zip`): contains OSCAR images only and requires WSL 2 / Docker Engine or Docker Desktop to be installed and running already.
- **Ubuntu 24.04 / 26.04 LTS x86-64 `offline-full`** (`oscar-4.6.10-ubuntu-x86_64-offline-full.zip`): contains OSCAR images plus official Ubuntu 24.04 (`noble`) and 26.04 (`resolute`) `.deb` bundles for Docker Engine, Compose v2, `chrony`, `ethtool`, `nmap`, and `arp-scan`. Run `sudo bash ./verify-bundle.sh` then `sudo bash ./oscar.sh prepare-host --offline --expand-lvm --configure-ufw` (or stage the bundle directly onto a bare-metal USB via `OSCAR Imager` / `oscar-ctl image --offline-bundle`).

On Windows, initialization defaults to `-Prerequisites auto`, which uses a working existing container runtime and only launches bundled installers when unavailable. Use `-Prerequisites existing` to prohibit prerequisite installation, or `-Prerequisites bundled` to explicitly permit the bundled fallback. On Ubuntu, use `prepare-host --offline` to install Docker Engine and field utilities strictly from the bundled `.deb` repository with zero internet access.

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

The generated Local Root CA certificate (`tls/local-ca.crt`, or `tls/server.crt` on legacy
single-certificate deployments) is public and may be copied to operator workstations. An
imported certificate already chaining to a workstation-trusted issuer needs no additional import. Verify the certificate's
SHA-256 fingerprint against the value obtained directly from the OSCAR host before trusting it.
Never copy `tls/local-ca.key` or `tls/server.key`. Installing `tls/local-ca.crt` trusts only this deployment's
local certificate authority (which signs the `CA:FALSE` server leaf `tls/server.crt` and survives `refresh-tls` renewals); it does not make an unlisted hostname or IP valid. Planned `refresh-tls` renewals also reuse the existing leaf `tls/server.key` by default so direct-LAN mobile clients pinned to `spkiSha256` remain paired across certificate renewals; pass `--rotate-key` (Linux/macOS) or `-RotateKey` (Windows) when rotating keys after a suspected key compromise.

- Windows client, from an elevated PowerShell window:
  `certutil -addstore -f Root .\local-ca.crt`
- Ubuntu client: copy it to `/usr/local/share/ca-certificates/oscar-site.crt`, then run
  `sudo update-ca-certificates`. For Chrome or Chromium on Linux (which reads NSS `~/.pki/nssdb`
  rather than `/etc/ssl/certs`), also import it once per desktop user:
  `certutil -d "sql:$HOME/.pki/nssdb" -A -t "CT,C,C" -n "OSCAR Site" -i ./local-ca.crt` (`libnss3-tools`).
- macOS client: run
  `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ./local-ca.crt`
  (or use Keychain Access to add `local-ca.crt` to the System keychain and mark it **Always Trust**),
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
  - *On the OSCAR host itself (offline-ready):* `sudo bash ./oscar.sh init` / `.\oscar.bat init` automatically maps `127.0.0.1 <hostname>`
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

OSCAR 4.6.10 manages operator and service identities without requiring command-line edits or external internet access:

1. **Persistent "Stay Signed In Until Logout" Sessions & High-Throughput Auth Hardening:** Fresh configurations default `idleTimeoutSeconds = 0`, `absoluteTimeoutSeconds = 0`, `persistSessions = true`, and `allowKeepSignedIn = true` (`persistentCookieMaxAgeSeconds = 31536000`). Only SHA-256 digests of active `OSCAR_SESSION` cookies are stored in `/var/lib/oscar/.moduledata/oscar-identity.json` (`0600`), bounded by an automatic per-user session cap so long-running headless/kiosk clients never cause unbounded identity-store growth, while a short-TTL verified Basic Auth credential cache eliminates redundant 310,000-iteration PBKDF2 hashing on burst API/MQTT polling without caching failed logins. Dedicated gatehouse workstations stay signed in across browser restarts, host reboots, and `sudo bash ./oscar.sh upgrade` / `.\oscar.bat upgrade` until the user clicks **Log Out** or an administrator disables/revokes the account. Shared shift kiosks can switch to timed sessions (for example, `30m` idle / `8h` max) in **Users & Access -> Sign-In & SSO Policy**.
2. **Non-IT Users & Access Console (`/users` in OSCAR Viewer):**
   - **Self-Service Account, Offline Passkeys, Passwords & Tunnel Independence:** Every signed-in user can register phishing-resistant WebAuthn / FIDO2 Passkeys (`ES256` and `RS256` — Windows Hello, Touch ID, Face ID, or USB/NFC hardware security keys such as YubiKey) verified 100% locally by OSCAR with zero internet dependency, or update their local PBKDF2 password (`>= 14` characters) for phone-free facilities. **OSCAR local passwords and remote Zero-Trust WireGuard tunnel credentials are two separate, independent authentication layers**: changing a user's OSCAR password does not affect remote tunnel connectivity (`oscar-tunnel` maintains its own persistent WireGuard node key inside `$STORAGE_ROOT/remote-access/state/`). WebAuthn requires opening OSCAR via a domain name (`https://oscar.local` or your site DNS / Federation Hub hostname) rather than a raw IP address.
   - **Users, Roles, Bulk CSV Enrollment & 1-Tap QR Startup Invites:** Administrators create, disable, reset, sign out, or delete individual `Administrator`, `Operator`, and read-only `Viewer` accounts (with last-admin lockout protection), or click **Bulk Enroll (CSV / Paste)** to upload or paste a roster (`username, role, display_name, views`) of up to 500 users at once. For every enrolled user, OSCAR generates a ready-to-send startup text message, a printable handout card, a single-use QR code & setup link (`/login/enroll?token=oscar_inv_...` — read-only on `GET` so SMS/chat link-preview bots never burn the invite, letting the user register a 1-tap Passkey or set their private password and land directly in their assigned Operational View), AND a readable fallback code for phone-free workstations (`/login/password-change`). `Operator` and `Viewer` accounts can be restricted to specific **Operational Views** (enforced both in `BasicSessionAuthenticator` for `/view/<slug>` and in OSCAR Viewer).
   - **Scoped Federation Service Tokens (`oscar_fed_<shortId>_<secret>`) & Where to Use Them:** Administrators mint revocable `Viewer` or `Operator` tokens on the monitored node in **Users & Access -> Federation Tokens**, then open **Servers (`/servers?auth=bearer`)** on the monitoring/HQ OSCAR Viewer (or click **Open Servers Page (Federation Token Mode)** directly from the token banner) to paste the token into **Add Server -> Authentication Method: Federation Service Token** (`HTTPS`, port `443`), authenticating both ConSys/Bucket HTTP `Bearer` requests and HiveMQ WebSocket MQTT (`svc-fed-<shortId>`) without sharing human passwords.
   - **Optional Corporate OIDC + PKCE & Trusted Zero-Trust Tunnel SSO:** Sites connected to an enterprise IdP (Entra ID, Okta, Keycloak) or the turnkey self-hosted [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub) (Headscale WireGuard mesh + Caddy HTTPS + Authentik SSO on Docker Compose) can enable OIDC + PKCE (`Sign in with Organization SSO` on `/login`, JWKS signature validation, optional private-CA PEM trust via `oidcTrustedCaCertificatePath`, IdP group-to-role mapping for `oscar-admins` / `oscar-operators`, and an optional **External SSO Admin Console URL** surfaced as a 1-click **Open Federated User Console** shortcut on `/users`) while keeping local Passkeys and passwords active whenever WAN connectivity drops. Deployments behind the Hub's Caddy + Authentik forward-auth gateway (`./oscar.sh remote-access` / `.\oscar.bat remote-access`) can also enable Trusted Tunnel header SSO (`X-Authentik-Username` and `X-Authentik-Groups` gated by a `>= 16`-character `X-Oscar-Tunnel-Secret`, mapping `oscar-admins` -> `Administrator`, `oscar-operators` -> `Operator`, and fallback -> `Viewer` without overwriting `local` accounts). During `sudo bash ./oscar.sh upgrade` / `.\oscar.bat upgrade`, setup automatically runs `./bin/oscar-ctl-<os>-<arch> remote-access sync --rebuild` whenever `$STORAGE_ROOT/remote-access/tunnel.env` is present so `oscar-tunnel:${OSCAR_VERSION}` is rebuilt and recreated in lockstep, and `./oscar.sh backup` / `.\oscar.bat backup` and `restore` encrypt and restore `remote-access/` (including the persistent WireGuard node state `tailscaled.state`) alongside `secrets/` and `tls/`.
   - **Host Break-Glass Password Recovery & Passkey-Only Hostname/IP Migration (`reset-admin-password`):** WebAuthn / FIDO2 Passkeys are cryptographically bound to the Relying Party domain (`rpId`, such as `oscar.local` or `hub.example.org`). If an existing installation is restored onto a server under a **brand-new domain** and all administrators previously enrolled Passkeys without remembering a local fallback password, an authenticated host OS administrator (`root` / `sudo` on Ubuntu, or elevated `Administrator` on Windows 11) can set a new local PBKDF2 password (`>= 14` characters) with **zero portal downtime**:
     ```sh
     # Ubuntu Server 24.04 / 26.04 LTS (interactive hidden TTY prompt; zero-downtime live apply when OSCAR is running)
     sudo bash oscar.sh reset-admin-password [--user admin] [--must-change]
     ```
     ```powershell
     # Windows 11 + WSL 2 (Administrator PowerShell; SecureString prompt)
     .\oscar.bat reset-admin-password [-User admin] [-MustChange]
     ```
     For scripted break-glass automation, pipe the password over standard input (`--password-stdin` / `-PasswordStdin`); `reset-admin-password` intentionally **rejects** `--password` / `-Password` on the command line so plaintext secrets never leak into `ps`, `/proc/<pid>/cmdline`, or shell history. When `oscar` is running, `BreakGlassAdminResetTool` stages an atomic `0600` request consumed in-memory by `OscarIdentityStore`, immediately updating the PBKDF2 hash in `BasicSecurityRealmConfig`, clearing rate-limit lockouts, revoking all active sessions for that user, preserving all existing users, Operational Views, and Passkey records, and recording an indelible `BREAK_GLASS_PASSWORD_RESET` entry (with host actor `sudo:<user>@<host>` or `DOMAIN\Admin`) in `/var/lib/oscar/.moduledata/security-break-glass-audit.log`, OSCAR `WARN` logs, and host `syslog` / Windows Application Event Log. After signing in once with the recovered password on the new domain, open **Users & Access -> My Account** to enroll a new Passkey for the new domain (and optionally mint fresh 1-tap QR Passkey enrollment invites for operators).

#### Securing host privilege, at-rest storage & bare-metal autoinstall deployments

Because `reset-admin-password` and persistent state (`/var/lib/oscar/config.json`, `secrets/`, and `postgres_data`) sit inside the **host OS administrator / physical disk trust boundary**, production portals—especially turnkey **Bare-Metal Ubuntu 26.04 / 24.04 LTS Autoinstall USB (`create-autoinstall-usb`)** deployments where the site controls the entire hardware and OS stack—must enforce all six defense-in-depth layers below:

1. **Physical & Pre-Boot Firmware Lock (`UEFI Supervisor Password` + `Secure Boot` + USB Sanitization):**
   - Keep **UEFI Secure Boot** enabled (preserved automatically by `create-autoinstall-usb`), set a **UEFI/BIOS Supervisor Password**, and disable external USB/PXE boot priority after initial OS installation so an unauthorized person with physical access cannot boot a live Linux USB stick to inspect raw disks.
   - Store or wipe the `create-autoinstall-usb` installer stick after commissioning, as its `CIDATA` / `OSCAR_MEDIA` partitions hold the initial provisioning profile and any pre-staged `seed/` files.
2. **Full-Disk Encryption at Rest (`LUKS2` on Ubuntu 26.04 / 24.04 LTS; `BitLocker` on Windows 11):**
   - Without full-disk encryption, anyone who removes the NVMe SSD or boots external media can mount the root filesystem offline and edit `/var/lib/docker/volumes/oscar_oscar_state/_data/config.json`.
   - When building a bare-metal Ubuntu 26.04 / 24.04 LTS installer stick, pass `--luks-passphrase-file FILE` (Linux) or `-LuksPassphraseFile FILE` (Windows) to `create-autoinstall-usb` so Subiquity encrypts `100%` of the internal NVMe with **LUKS2 (`dm_crypt` -> `ubuntu-vg` -> `ubuntu-lv`)** from first boot.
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
   Copy `state/tokens/north-gate.key` securely to that OSCAR 4.6.10 host and run OSCAR's built-in remote-access helper (then delete the temporary key file):
   ```sh
   # Ubuntu Server 24.04 / 26.04 LTS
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
   - **Zero-Click Trusted Tunnel SSO (Authentik Forward-Auth via Caddy, Recommended):** Enable **Trusted Tunnel Header SSO** with **Verified User Header** `X-Authentik-Username`, **Verified Groups Header** `X-Authentik-Groups`, the dedicated per-site `>= 16`-character `X-Oscar-Tunnel-Secret` from `state/secrets/site-tunnel-secrets/<slug>.txt` (also visible under **Reveal Shared Secrets** in the Hub Control Center; global shared secrets are retired), and **External SSO Admin Console URL** `https://auth.hub.example.org/if/admin/` so operators signed into Authentik with their Passkey open any connected OSCAR site or Practice Sandbox with zero second sign-in prompt—and disabling a user in Authentik revokes remote access across all sites immediately at Caddy.
   - **Optional OSCAR-MIKE Phone Mobile Ingest over Hub:** Run `sudo ./oscar-hub.sh mobile-ingest on <slug>` on the Hub to expose a strict Layer-7 allowlisted route limited solely to `GET`/`POST` on `/sensorhub/buckets/mobile/<lane>` for dedicated `mobile-ingest` phone accounts while keeping all other paths behind Authentik Forward-Auth.
   - **Optional Interactive OIDC SSO:** You may also enable **OIDC Single Sign-On** with **Issuer URL** `https://auth.hub.example.org/application/o/oscar-federation-sso/`, **Client ID** `oscar-federation-hub`, **Client Secret** from `state/secrets/oidc-client-secret.txt`, **Scopes** `openid profile email groups`, and **Admin / Operator Groups** `oscar-admins` / `oscar-operators`. If your Hub uses an internal PKI instead of Let's Encrypt, supply the mounted root CA PEM path in **OIDC Custom CA Certificate Path**.
   - **Coexistence with Local Offline Accounts & Node Data Federation:** Central `tunnel`/`oidc` accounts never overwrite local `authSource = "local"` accounts, so site-local Passkeys and PBKDF2 passwords continue working on the local LAN during WAN outages. For server-to-server alarm/video aggregation onto a Central OSCAR Viewer, mint a dedicated `oscar_fed_...` **Federation Service Token** on each site and add `north-gate.hub.example.org` (`HTTPS`, port `443`) on Central's **Servers** page so disabling a human employee never interrupts site-to-central telemetry.
   - **Zero-Trust Remote Practice Sandbox (`https://<site>-sandbox.<hub>`):** `oscar-hub.sh add-site` and `oscar.sh remote-access` automatically expose a companion **`<site>-sandbox.<hub>`** subdomain over the **same single unprivileged `oscar-tunnel` WireGuard node** (`tailscale serve --tcp=18444` -> loopback `127.0.0.1:18444` -> `https://host.docker.internal:8444`). Remote users click **Launch Practice Sandbox** inside **Guided Walkthrough** or **Help (`?`)** on `https://<site>.<hub>` and open **`https://<site>-sandbox.<hub>`** over standard HTTPS `:443` with automatic **Let's Encrypt TLS**, **shared parent-domain WebAuthn Passkeys (`rpId = <hub>`)**, Authentik Forward-Auth / OIDC SSO, and native `/admin/` split-pane training enabled inside `<site>-sandbox.<hub>`, alongside direct `https://<host>:8444` access on the local LAN.

Runtime storage, JVM, and proxy layout:
- **Application state & images:** The application configuration is copied into the `oscar_state` volume on first startup, and runtime saves update only that persistent copy. Application libraries and viewer assets remain read-only in the image.
- **PostgreSQL 19.0 + PostGIS 3.7.0:** Database state lives in the `postgres_data` volume mounted at `/var/lib/postgresql` using native versioned `PGDATA=/var/lib/postgresql/19/docker` (zero anonymous Docker volumes). PostgreSQL runs with `archive_mode=off`, no external archive command, and no WAL bind.
- **Primary Parquet cold tier (`OSCAR_ARCHIVE_DIR`):** OSCAR 4.6.10 uses a long-lived host bind so multi-year archives can reside on a dedicated host volume, survive `docker compose down -v` or Docker Desktop resets, and undergo direct host-side ACL, `.oscar-storage-root`, and offline backup verification. On Windows WSL 2 `9p`/`drvfs` mounts, OSCAR automatically caches SHA-256-verified Parquet generations inside a disk-proportional (`2–8 GiB`, excluded from backups) native `ext4` cache (`/var/lib/oscar/.cache/oscar-9p-parquet-cache`) so repeat historical queries avoid cross-VM `9p` read amplification without giving up host-bind durability.
- **JVM & Nginx gateway:** Keep `OSCAR_JAVA_OPTS` aligned with `.env.example` (JDK 25 LTS with `-XX:+UseCompactObjectHeaders` and G1GC concurrent idle-heap uncommitting) rather than forcing oversized `ForkJoinPool.common.parallelism` values on 4–8 core hosts. The Nginx TLS gateway keeps `keepalive 128` to `oscar_backend` and serves `/sensorhub/mqtt` with explicit unbuffered WebSocket proxying (`proxy_buffering off; proxy_request_buffering off;`).
- **Backups:** Fresh deployments set `OSCAR_BACKUP_MODE=disabled`. After explicit `single` opt-in, `OSCAR_BACKUP_DIR` is an operator-selected safe absolute host path that does not overlap the release or archive roots and is never mounted into a long-running service. A separate physical drive is recommended for failure isolation but is not required; a Docker named-volume backup or Parquet copy alone is incomplete.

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

`sudo bash ./oscar.sh stop` / `.\oscar.bat stop` retains containers, named data volumes, the archive bind, preserved legacy data, and the external
backup root. Do not use `docker compose down --volumes` as a records-destruction procedure: Compose
skips OSCAR's external named volumes, and neither that command nor container removal deletes the
archive, legacy-WAL, or backup roots. Authorized permanent destruction therefore requires the documented,
explicit removal of every retained data location.

WebID is disabled by default. Failure to reach an optional configured WebID endpoint must not prevent OSCAR from starting.

### External EML runtime plugin upload (`Code 9999`) & extended occupancy gamma auto-adjudication (`Code 9998`)

- **External Enhanced Machine Learning (EML) runtime plugin (`Code 9999: EML Non-Threat`):** OSCAR does not bundle non-redistributable LLNL Enhanced Machine Learning (EML) VM-250 JARs or models. Licensed sites upload their EML `.jar` (or custom `EmlAlarmAssessmentAlgorithm` plugin) in **Services -> OSCAR Service -> EML Plugin Path** (or **Extensions -> EML**), stored privately under `/var/lib/oscar/eml-plugin/` (`0700`/`0600` in `oscar_oscar_state`, never exposed via HTTP buckets) and extracted to `/tmp/oscar-eml-runtime`. Verified non-threat (`RELEASE`, `fallback=false`) occupancies are suppressed from the Dashboard queue and auto-adjudicated as **`Code 9999`** with `EML_METADATA`. See [EML_INTEGRATION.md](../../docs/EML_INTEGRATION.md).
- **Extended occupancy (`Fault - Extended Occupancy` & `Code 9998`):** Each lane sets `extendedOccupancyThresholdMinutes` (`1`–`1440` min, default `1` min). Exceeding the threshold raises `Fault - Extended Occupancy` on `/health`, Dashboard, and reports; if that occupancy finishes with a **gamma-only** alarm, OSCAR auto-adjudicates it as **`Code 9998: Extended Occupancy Gamma Alarm`** (`username = "AUTO"`). Any extended occupancy with a **neutron alarm** is never auto-adjudicated. See [STATUS_OF_HEALTH.md](../../docs/STATUS_OF_HEALTH.md).

The OSCAR container health check verifies full application readiness (HTTP service, all top-level auto-start modules `STARTED`, and every nested RPM/camera startup attempt complete; offline devices settle without hiding `/health`). On 50-lane startups, `docker compose ps` may show `starting` after `/login` responds; wait for the launcher's readiness check rather than chaining restarts, and inspect `oscar` logs if `unhealthy` appears.

### Troubleshooting support bundles (Viewer UI and host CLI)

OSCAR keeps bounded rolling server logs at `/var/lib/oscar/logs/oscar.log` (`10 MB × 5 = 50 MB` cap) and provides two secret-redacted `.zip` export paths (see [DIAGNOSTICS_AND_FLIGHT_RECORDER.md](../../docs/DIAGNOSTICS_AND_FLIGHT_RECORDER.md)):

1. **In-UI 1-click export (`Help (?) -> Export Support Bundle`):** Merges the 400-event browser flight recorder with `/sensorhub/buckets/reports/support-bundle` (module states, JVM/storage/UPS summaries, redacted `config.json`, and rolling logs) into `oscar-support-<UTC>.zip` (`<= 15 MB`), falling back to `oscar-client-support-<UTC>.zip` if the server is offline.
2. **External host CLI (`support-bundle`):** Works even when `.env` is incomplete or containers cannot boot, exporting `oscar-host-support-<UTC>.zip` (`<= 25 MB`, written outside the release directory) with redacted host/Docker/TLS/UPS/volume diagnostics:

```powershell
.\oscar.bat support-bundle [-Tail 2500] [-Destination PATH]
```

```sh
sudo bash oscar.sh support-bundle [--tail 2500] [--output PATH]
```

## Security verification

After initialization or upgrade, verify least-privilege database roles, published ports, and the hardened Nginx gateway (`nginx/nginx-unprivileged:1.30.8-alpine` with HTTP/2, TLS 1.3, `gzip` compression, and unbuffered `/sensorhub/mqtt` WebSockets):

```sh
docker compose ps
docker compose exec gateway nginx -v
docker compose exec gateway nginx -t
docker compose exec -T postgres sh -eu -c '
  PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password)
  export PGPASSWORD
  exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis "$@"
' psql-wrapper --command "SELECT rolname, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls FROM pg_roles WHERE rolname = 'oscar_app';"
```

Every privilege flag for `oscar_app` must be `f` (false), `nginx -v` must report `nginx/1.30.8` or newer, and a host port scan must expose only port `80` (HTTPS redirect) and the configured HTTPS port — never `8282` or `5432`.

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
# Optional CLI maintenance window on AC power: also compact WSL 2 VHDX slack after upgrade completes
.\oscar.bat update apply -CompactVhdx
```

After containers verify healthy, post-upgrade housekeeping automatically retains `<= 1` prior release and image, caps BuildKit cache at `4 GB`, vacuums Linux/macOS systemd journals, trims freed APFS blocks online on macOS Lima VMs, and refreshes host-health telemetry so `/health?tab=infrastructure` immediately reflects reclaimed disk headroom. If container startup or HTTPS `/healthz` readiness fails during cutover, the host update agent automatically rolls back to the untouched previous release directory and restores service.

### Manual Clean-Directory Upgrade (`4.0.0+` Continual Upgrade Path)

Pre-4.0 pilot releases (`3.5`–`3.12`) are outside the `4.0.0+` upgrade floor and require a clean `sudo bash ./oscar.sh init` / `.\oscar.bat init` install (`upgrade` fails closed before mutating `.env` or images if `OSCAR_VERSION < 4.0.0`). For any `4.0.0+` in-place upgrade (`4.0.0 -> 4.x -> 5.x`):

1. **Take a verified pre-upgrade backup** if `OSCAR_BACKUP_MODE=single` (`sudo bash ./oscar.sh backup` / `.\oscar.bat backup` + `backup-verify`) or sync an attached `OSCAR_BACKUP` USB NVMe drive (`sudo bash ./oscar.sh usb-backup sync` / `.\oscar.bat usb-backup sync`).
2. **Extract into a clean sibling directory** — never overlay a new ZIP onto an older release folder.
3. **Copy only `.env`, `secrets/`, and `tls/`** from the active release into the clean sibling directory, preserving `OSCAR_BACKUP_MODE` and absolute `OSCAR_ARCHIVE_DIR` / `OSCAR_BACKUP_DIR` paths.
4. **Verify mounts** (`docker compose config`) — confirm the archive bind, native `postgres_data:/var/lib/postgresql` mount, and absence of any WAL bind — then run:

```powershell
.\oscar.bat upgrade
```

```sh
sudo bash oscar.sh upgrade
```

What `upgrade` does automatically:

- Enforces the `>= 4.0.0` floor, validates external volume (`oscar_oscar_state`, `oscar_postgres_data`) and `.oscar-storage-root` ownership, updates `OSCAR_VERSION`, and prepares versioned images.
- Acquires the deployment-scoped storage lock and stops `gateway -> oscar` in dependency order.
- Executes any required side-by-side PostgreSQL major-version upgrade inside `oscar_postgres_data` (atomic rename to `.oscar-rollback-<old_major>`, `--data-checksums` init, exact per-table row-count parity, instant zero-copy rollback on any failure, removing `.oscar-rollback-*` only after all services pass health checks).
- Force-recreates every container so release-local secret, certificate, gateway-config, and Compose provenance labels point to the new release directory, then waits for full recursive module readiness.

Confirm health with `.\oscar.bat status` or `sudo bash oscar.sh status`. Retire the prior release directory only after `docker inspect` confirms all containers reference the new directory, and never remove a parent or sibling folder containing persistent external archive or backup roots.

The OSCAR application libraries and exported Viewer are part of the `oscar:<version>` image. A restart does not rebuild that image. To test OSCAR 4.6.10 from a connected release artifact, prepare the clean release directory as described above. Use `init` and fresh state for a new deployment; use `upgrade` when upgrading an existing `4.0.0+` deployment in place. Confirm that `docker compose images` reports `oscar:4.6.10` before accepting the test result.

Release image tags are immutable once published. Connected `init` and `upgrade` rebuild both local image contexts (`oscar:4.6.10` and `oscar-postgis:4.6.10`) before recreating services, even when those tags already exist, so a pre-release same-tag iteration cannot silently retain an older application or restore helper. On Ubuntu this is equivalent to `OSCAR_VERSION=4.6.10 docker compose build oscar postgres`. The Windows setup performs two bounded `docker build` operations, including `docker build --platform linux/amd64 --build-arg OSCAR_VERSION=4.6.10 --tag oscar-postgis:4.6.10 --file postgis/Dockerfile postgis`; this avoids Docker Compose 5.6's in-tree Dockerfile entitlement regression without granting wildcard filesystem access. Never replace a published `oscar:4.6.10` image with different contents.

The default configuration for a new installation is labeled `OSCAR 4.6.10`. An upgrade preserves `/var/lib/oscar/config.json`, including a customized deployment name, so the Admin UI may continue to display the prior or site-specific label. Use `OSCAR_VERSION` in `.env`, `docker compose images`, and the OCI `org.opencontainers.image.version` label (`docker image inspect oscar:4.6.10 --format '{{json .Config.Labels}}'` — must report `4.6.10`) to verify the running release.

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

OSCAR 4.6.10 establishes the permanent clean-start global foundation: native versioned PostgreSQL 19.0 + PostGIS 3.7.0 (`PGDATA=/var/lib/postgresql/19/docker`, `--data-checksums`, zero anonymous volumes), JDK 25 LTS, Ubuntu 24.04 & 26.04 Dual-LTS support, and single-pass streaming `PARQUET_PRIMARY` with WGS-84 spatial catalog envelopes. Early pre-4.0 pilot installations (`3.5`–`3.12`) are replaced with a fresh `sudo bash ./oscar.sh init` / `.\oscar.bat init` installation on `4.0.0` (keep any prior pilot system read-only after export if local policy requires it), and every subsequent `4.0.0 -> 4.x -> 5.x` release — including future PostgreSQL major versions — upgrades cleanly in place without legacy adoption switches. Follow the parity, restore-drill, and bounded hot-deletion validation in [`../../docs/STORAGE_OPERATIONS.md`](../../docs/STORAGE_OPERATIONS.md).

The OSCAR container keeps `/var/lib/oscar/config.json` readable and writable only by the OSCAR runtime user (`0600`) and repairs older read-only copies during startup. After importing a lane CSV, wait for every lane to appear under **Sensors**, select the global **Save** action, restart OSCAR, and confirm that the same lanes reload. Historical systems in PostgreSQL are not proof that runtime sensor modules were saved; an empty **Sensors** tree after restart indicates that the module configuration was not persisted.

On Windows, OSCAR grants the local `docker-users` group read-only access to the protected `secrets` and `tls` directories so Docker Desktop can mount them. This is required when setup is elevated with a different administrator account than the signed-in account running Docker Desktop. The group receives temporary write access only while `init` generates or imports the certificate.

### Host operating system patching & major OS upgrades

In-app OSCAR System Updates upgrade the OSCAR application, PostgreSQL/PostGIS container, gateway, and tunnel images, but **do not patch the underlying host operating system, kernel, or Docker Engine**. Maintain the host OS on a scheduled maintenance cadence:

1. **Routine security patches (Ubuntu 24.04 / 26.04 LTS & Windows 11 + WSL 2):**
   - *Ubuntu Server / Desktop 24.04 & 26.04 LTS (connected):* Use **Status of Health -> Infrastructure (`/health?tab=infrastructure`) -> Ubuntu Host OS & Docker Security Patching** (or run `sudo bash oscar.sh os-patch check --refresh-apt && sudo bash oscar.sh os-patch apply --reboot` via CLI / `tty1` Appliance Console `[P]`). `os-patch` automatically checks AC mains UPS power, verifies `/boot` (`>= 350 MiB`, pruning obsolete kernels beyond running + fallback) and `/` (`>= 2 GiB`), triggers an optional USB NVMe backup sync, cleanly stops OSCAR (PostgreSQL `CHECKPOINT`), installs Ubuntu and same-major Docker CE security patches, unconditionally restores Docker `apt-mark hold` on exit, and runs `oscar-post-patch-verify.service` after reboot to confirm all containers return `healthy` and `/login` returns HTTP `200`. Keep automatic unattended reboots disabled on 24/7 RPM portals.
   - *Ubuntu air-gapped / Mode 1:* Export a `~80 KiB` zero-secret manifest (`sudo bash oscar.sh os-patch export-manifest` or **Export Air-Gapped Manifest** in `/health?tab=infrastructure`), build a cryptographically verifiable delta patch ZIP on any connected Ubuntu/Docker host (`bash oscar.sh os-patch build-bundle --manifest <FILE> --output <ZIP>`), and apply offline (`sudo bash oscar.sh os-patch apply --bundle <ZIP> --reboot`). OSCAR verifies the complete `gpgv` `InRelease -> Packages -> .deb` SHA-256 chain against `/usr/share/keyrings/ubuntu-archive-keyring.gpg` and `/etc/apt/keyrings/docker.asc` offline (zero `[trusted=yes]`).
   - *Windows 11 + WSL 2 / Docker Desktop:* Use **OSCAR Maintenance Utility** from the Windows Start Menu (or `.\oscar-migrate-wsl.ps1 -Mode patch`) alongside Windows Cumulative Updates, reboot, confirm Docker reaches **Running**, and verify `/health` returns green.
2. **LUKS2 + TPM2 full-disk encryption guard (Ubuntu bare metal):** `oscar.sh os-patch` and `/health?tab=infrastructure` detect LUKS2 + TPM2 enrollment and **block reboot** whenever bootloader or Secure Boot updates (`shim-signed`, `grub-efi*`, `fwupd`, `mokutil`, `secureboot-db`) are queued until the administrator confirms the printed LUKS2 recovery passphrase is physically on hand at the server console (`--ack-tpm2-recovery-key`).
3. **Major OS version upgrades (for example, Ubuntu 24.04 LTS -> 26.04 LTS):**
   - Do **not** run an in-place `do-release-upgrade` on a production portal. Instead:
     1. Run a final verified USB NVMe backup (`sudo bash oscar.sh usb-backup sync && sudo bash oscar.sh usb-backup verify`) and confirm the offline backup key is stored safely.
     2. Re-image the server cleanly using the OSCAR Bare-Metal Autoinstall USB targeting the new Ubuntu LTS release (see [`../../docs/UBUNTU_FIELD_SETUP_GUIDE.md`](../../docs/UBUNTU_FIELD_SETUP_GUIDE.md)).
     3. Restore full state and 10-year archives in one command (`sudo bash oscar.sh usb-backup restore --from <USB_MOUNT> --backup-key <KEY_FILE> --confirm RESTORE`).

## Storage administration

OSCAR 4.6.10 runs exclusively in `PARQUET_PRIMARY` mode (`StorageMode.HOT_RETENTION` is retired fail-closed) across **25** persisted streams (`dailyFile` is live-only via `archive.liveOnlyOutputNames` + `DailyFileJournalService`), with opt-in `single`-snapshot backups (`OSCAR_BACKUP_MODE=disabled` by default) and zero-downtime continual/occasional USB NVMe backups. Full runbooks and invariants live in the dedicated storage guides (packaged under `documentation/`):

- [Storage Architecture](../../docs/STORAGE_ARCHITECTURE.md) — 30-min `osg_*` staging, Split-at-Export (`RAW_TELEMETRY` write-once + `MONTHLY_EVENTS` compaction), sparse `oscar_archive_stream_set` catalog, DuckDB `1.5.6.0` 2-session pool, and WGS-84 spatial envelopes
- [Data Lifecycle](../../docs/DATA_LIFECYCLE.md) — retention transitions, 5-JPEG media & Day-30 secondary pruning, `75%/85%/92%` storage-pressure cascade, and legal holds
- [Archive Format](../../docs/ARCHIVE_FORMAT.md) — portable Parquet V2 schema, manifest, and independent DuckDB queries
- [Backup, Restore, and Recovery](../../docs/BACKUP_RESTORE.md) — opt-in `single` mode, `--hard-dereference` tar parity & `0`-hardlink validation, `CURRENT` atomic commit, crash reconciliation, and restore drills (no PITR; `archive_mode=off`)
- [Continual & Occasional USB NVMe Backup Guide](../../docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md) — `0.0 s`-downtime external USB 3.2 NVMe backups, pure-append `catalog.tsv`, safe field eject, and bare-metal restore
- [Storage Operations](../../docs/STORAGE_OPERATIONS.md) — `O(N)` batched `archive verify` (`~51 s` / 525k files), retention holds (`GENERATION_EXACT`, `HOT_EXACT`, `COLD_RANGE_CONSERVATIVE`), two-step tokenized `archive dry-run` / `archive purge`, `archive export`, and Year-10 scale hardening

Key site-administrator boundaries:

- **Deployment-wide storage lock:** All storage commands (including offline-capable `backup-verify`) acquire one nonblocking, crash-released lock keyed by `OSCAR_DEPLOYMENT_ID` (`/run/lock/oscar-storage` on Ubuntu; `%ProgramData%\OSCAR\StorageLocks` on Windows) and validate volume/`.oscar-storage-root` ownership.
- **No automatic cold-archive deletion:** Parquet is the primary cold tier, not a backup. Deleting cold generations requires an explicit reviewed `archive dry-run` plan and one-time confirmation token (`archive purge`). Active holds block both cold purge and API/Viewer deletion.
- **Certificate renewal & CA protection:** `sudo bash ./oscar.sh refresh-tls` / `.\oscar.bat refresh-tls` inspects existing certificates with fail-closed key/expiry validation on both Ubuntu and Windows (`oscar-setup.{sh,ps1}`), refusing to silently overwrite a CA-issued certificate with self-signed TLS unless `--tls-mode self-signed` / `-TlsMode self-signed` is explicitly specified.

## Host entrypoints & offline maps

- `./oscar.sh` (Ubuntu and macOS) and `.\oscar.bat` (Windows) are the sole host CLI entrypoints in the release bundle; legacy `setup.*`, `launch-all.*`, and `stop-all.*` wrappers were retired.
- Offline regional vector/raster basemaps (`.pmtiles` v3) are managed directly in **OSCAR Viewer -> Extensions (`/extensions`)** without rebuilding containers; see [PLUGGABLE_EXTENSIONS_GUIDE.md](../../docs/PLUGGABLE_EXTENSIONS_GUIDE.md).

## Local timezone and daily files

Initialization prompts for an IANA timezone such as `America/Chicago`, `America/New_York`, or `UTC`. Use `--timezone America/Chicago` on Linux/macOS or `-Timezone America/Chicago` on Windows to specify it on the command line. Windows timezone display names such as `Central Standard Time` are not accepted. Setup validates the name against the OSCAR image's timezone database.

The setting is saved as `OSCAR_TIMEZONE` in `.env`. A repeated initialization preserves the existing timezone by default; new deployments and non-interactive initialization without a timezone default to `UTC`.

OSCAR uses this timezone as its Java default, including dailyfile local timestamps and local-midnight file rollover. Daylight-saving transitions follow the selected region. Dailyfile UTC timestamps remain UTC. Other application features using the Java default timezone also follow this setting.

For an existing deployment, set `OSCAR_TIMEZONE=America/Chicago` in `.env` and run `docker compose up -d --no-build --pull never oscar` from the release directory to recreate the application container. A plain container restart does not apply changed environment variables. The release image must include the updated entrypoint.

Rapiscan and Aspect both write `dailyfiles/<fileId>_<YYYY-MM-DD>.csv`, using the final segment of the sensor UID as the file ID. Rows contain device-specific message values followed by local and UTC times in `HH-mm-ss.SSS` format, with CRLF line endings and no header. Their SWE output names are both `dailyFile` (label `Daily File`), with `samplingTime` as the first field. Their second field is `rpmMessage` (label `RPM Message`) for both drivers. These datastream messages contain the device payload; the appended local and UTC columns belong to the stored CSV files.

The `rpmMessage` field replaces `rapiscanMessage` and `aspectMessage`. External consumers selecting either old JSON property must use `rpmMessage` for new observations and retain support for the old names when reading historical data. On driver registration, OSH creates a new datastream version if the prior schema has observations; an empty datastream is updated in place. Consumers caching datastream IDs should rediscover the current `dailyFile` stream after upgrading. Stored CSV files have no field-name headers and are unaffected. The historical `test/staging-test-db.sql` snapshot retains its original field names.
