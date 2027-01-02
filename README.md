# OSCAR

> [!IMPORTANT]
> **Active Development Notice:** OSCAR is an open-source research and development project from Oak Ridge National Laboratory (ORNL) that is **still under active development**. Features, APIs, workflows, and configuration defaults may evolve between releases, and sites should evaluate releases in a non-operational test environment and validate them against local operational requirements before field use. Please report bugs or share feedback via [GitHub Issues](https://github.com/ORNL/oscar/issues).

OSCAR (Open Source Central Alarm and Response) is a radiation portal monitoring and central alarm station platform ([`ORNL/oscar`](https://github.com/ORNL/oscar)), developed on OpenSensorHub. It combines OpenSensorHub modules, the OSCAR viewer, PostgreSQL/PostGIS, and a TLS gateway into a hardened Docker Compose deployment.

The configured HTTPS port and a port 80 HTTPS redirect are published. PostgreSQL and the OSCAR application port remain on private Compose networks. Java 25 LTS is included in the OSCAR container image and is not required on deployment hosts.

## Official repositories

| Repository | Role |
| --- | --- |
| [`ORNL/oscar`](https://github.com/ORNL/oscar) | Top-level release packaging, Docker Compose runtime, storage/backup tooling, documentation, and CI/release pipelines |
| [`ORNL/osh-oakridge-modules`](https://github.com/ORNL/osh-oakridge-modules) | OSCAR OpenSensorHub drivers, services, storage/media lifecycle modules, and localized operator manuals |
| [`ORNL/oscar-viewer`](https://github.com/ORNL/oscar-viewer) | Next.js / React OSCAR web client (`11` in-software languages, built-in RTL) |
| [`ORNL/osh-core`](https://github.com/ORNL/osh-core) | OpenSensorHub core fork (`OSCAR` branch) |
| [`ORNL/osh-addons`](https://github.com/ORNL/osh-addons) | OpenSensorHub addons & tiered PostGIS/Parquet storage (`OSCAR` branch) |
| [`ORNL/osh-js`](https://github.com/ORNL/osh-js) | OpenSensorHub JavaScript ConSys/MQTT client (`add-consys` branch) |
| [`ORNL/oscar-regression`](https://github.com/ORNL/oscar-regression) | End-to-end Playwright, ConSys API, emulator fault-injection, and 50-lane regression suite |
| [`ORNL/oscar-video-guides`](https://github.com/ORNL/oscar-video-guides) | Concise 1080p NVENC H.264 how-to workflow screen recordings, WebVTT/SRT captions, and sequential step guides (mounted at `docs/video-guides`) |
| [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub) | Optional turnkey self-hosted Docker Compose Zero-Trust remote-access hub (Headscale WireGuard mesh + Caddy automatic HTTPS + Authentik SSO/Passkey console) for federated multi-site deployments |

## Deployment methods (recommended priority)

| Priority | Deployment Method | Best For | Primary Guide |
| --- | --- | --- | --- |
| **1. Preferred Production** | **OSCAR Installer & Imager (11-Language Native App) & Ubuntu 26.04 / 24.04 LTS Bare-Metal Autoinstall USB** (`OSCAR-Imager-4.6.10-*.{exe,dmg,AppImage}` / `oscar-imager_4.6.10_*.deb`, or `./oscar.sh` / `.\oscar.bat create-autoinstall-usb`) | **One native installer app** on Windows 11 (`.exe`/`.zip`), macOS (`.dmg`), or Ubuntu Linux (`oscar-imager_4.6.10_{amd64,arm64}.deb` / `OSCAR-Imager-4.6.10-linux-{x86_64,aarch64}.AppImage`) — plus headless CLI `./bin/oscar-ctl-<os>-<arch> image` — downloads and verifies (`Ed25519` + `SHA-256`) Ubuntu LTS + OSCAR (or uses local offline files) across all 11 languages. The GUI defaults to **Install OSCAR on This Computer (`local`)**; select USB modes in Step 1 (headless CLI `image` defaults to `--profile server`). **`server`:** Dedicated portals (`1–50` lanes) with live `tty1` Headless Appliance Console (QR + `[L]` language switch), Docker CE, UFW, 100% LVM, optional LUKS2/SSH hardening, self-healing USB failure diagnostics, 11-language Interactive Handover HTML, and Technician One-Sheet PDF. **`desktop`:** Standalone single-PC workstation (`oscarop`, automatic Firefox TLS trust). | [Ubuntu Bare-Metal & Field Setup Guide](docs/UBUNTU_FIELD_SETUP_GUIDE.md) · [`dist/release/ubuntu/README.md`](https://github.com/ORNL/oscar/blob/main/dist/release/ubuntu/README.md) |
| **2. Supported Alternative** | **Existing Ubuntu Server or Ubuntu Desktop 24.04 / 26.04 LTS Host** (`oscar.sh`) | Deploying onto an already-provisioned Ubuntu Server or Desktop host (`prepare-host` + `init`) | [Quick Start](dist/release/QUICKSTART.md) · [Administrator Guide](dist/release/DEPLOYMENT.md) |
| **3. Supported Alternative** | **Windows 11 x86-64 + Docker Desktop / WSL 2** (`oscar.bat`) | Windows-standardized sites, single all-in-one Windows workstations, or evaluation laptops (`1–8` lanes with OCR; bare-metal Ubuntu strongly recommended for `9–50` lanes) | [Quick Start](dist/release/QUICKSTART.md) · [Administrator Guide](dist/release/DEPLOYMENT.md) |
| **4. Supported Alternative** | **macOS Apple Silicon & Intel (`OSCAR-Linux` Headless `vz` / Lima `ext4` VM)** (`bash oscar.sh macos provision && bash oscar.sh init`) | Apple Silicon Mac Mini / Mac Studio / MacBook Pro portals, evaluation hosts, and native `linux/arm64` deployments with dedicated `ext4` storage and native `pmset` battery / USB-HID UPS bridging (zero Docker Desktop license) | [macOS Deployment Guide](docs/MACOS_DEPLOYMENT_GUIDE.md) |

OSCAR 4.6.10 storage-profile deployment is intentionally blocked on macOS Docker Desktop because its
unprivileged bind-mount transport cannot satisfy the tested bind-root ownership and recovery-media
isolation contract. On macOS, deploy OSCAR 4.6.10 via the dedicated headless Apple `vz` / Lima `ext4`
VM (`bash oscar.sh macos provision && bash oscar.sh init`; see [macOS Deployment Guide](docs/MACOS_DEPLOYMENT_GUIDE.md)).
ORNL also publishes standalone multi-architecture (`linux/amd64` + `linux/arm64`) PostgreSQL 19 +
PostGIS 3.7 images at `ghcr.io/ornl/postgis:19-3.7` (see [`docker/postgis-base/README.md`](https://github.com/ORNL/oscar/blob/main/docker/postgis-base/README.md)).

There is no default administrator password. The administrator supplies it during `oscar init` (or pre-hashes it in memory via the Autoinstall USB Creator), and deployment-specific database credentials are generated automatically.

## Key operational & administration capabilities (`OSCAR 4.6.10 Empanada`)

- **Zero-SSH Host Administration Console (`/health?tab=infrastructure`):** Day-to-day host tasks run from the browser through the detached `oscar-host-admin.sh` / `oscar-host-admin.ps1` (`oscar host-admin`) bridge with zero `docker.sock` inside containers. Administrators manage UPS policy and dry-runs, TLS Root CA download and SAN refresh, archive verification and legal holds, `host-check`, host health, redacted container logs, read-only sensor discovery, Federation Hub enrollment, and CAS RPM Proxy status while destructive or bootstrap operations remain host-CLI-only.
- **Visual 20-Rule Predictive Maintenance Editor (`/extensions?tab=diagnostics`):** Administrators toggle rules and adjust `[min, max]`-bounded thresholds visually across all 20 built-in and custom diagnostic rules, saving upgrade-safe delta-only packs without hand-editing JSON.
- **Instant Multi-Year Operational Analytics (`/national-view?tab=analytics` & `/dashboards`):** Sub-50 ms 1-year, 5-year, and 10-year dashboards and streaming `OPERATIONAL_ANALYTICS` reports (`PDF`/`CSV`/`JSON`/`XLSX`) surface throughput, alarm rates, 24×7 shift heatmaps, RPM/camera uptime SLAs, and `> 8 kph` speed compliance directly from hourly rollups with zero DuckDB scans.
- **Automated Post-Maintenance Verification & Cross-Site Fleet Benchmarking (`/health` & `/national-view`):** Service annotations automatically compute 7-day before/after telemetry deltas (`Improved`, `Unchanged — Escalate`, `Worsened — Escalate`). Offline `oscar-fleet-health-export-*.json` aggregation (with a mandatory privacy redaction gate) and federated reliability roll-ups compare detector models and firmware across sites.
- **Operator Assessment & Multi-Port Oversight (`/national-view?tab=oversight` & `/users?tab=oversight`):** Compact monthly operator rollups, streaming `OPERATOR_ASSESSMENT` reports, adjudication provenance badges, and bulk-adjudication guardrails (mandatory written justification at `>= 5` alarms and explicit Neutron confirmation) support quality assurance across sites.
- **Unified Next.js Admin Console (`/admin/`), Guardrails & Append-Only Settings Audit Log:** Native 11-language administration (`Lanes & CSV`, `OSCAR Service`, `Mobile Detectors` including **OSCAR-MIKE Android Phones**, `Site Diagram`, `All Modules`, 4-Level Zero-Secret **Site Reference**, and bounded append-only **Settings Audit Log**) with GitHub-style **Caution Notices**, red-bordered **Danger Zones**, server-locked infrastructure fields, automatic retired-lane hiding on live maps (preserving 100% of historical Event Log records), and Ed25519 signed-update verification by default.
- **Role-Focused Guided Academy & Pluggable Organization SOP (`/extensions?tab=sop` & Help `?`):** A 30-second Welcome Primer leads into streamlined **Core Role Tracks** (**Operator Core**, **Supervisor Core**, **Admin Core**) plus **Optional Specialty Modules** across all 11 languages, paired with an upgrade-safe **Organization SOP & Triage Playbook** runtime extension (`/var/lib/oscar/extensions/sop/organization-sop.json`) accessible from **Help (`?`)** and Academy practice labs, and a hardened non-respawning Multi-Tenant Academy session lifecycle ([`OSCAR_ACADEMY_GUIDE.md`](docs/OSCAR_ACADEMY_GUIDE.md)).

## Installation and user guides

| Topic | Guide |
| --- | --- |
| **Release Overview & Upgrade Path** | [OSCAR 4.6.10 (Empanada) Release Overview & Upgrade Guide](docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md) — cumulative architecture since `3.8`/`3.9`, 10-year projections, fresh installs, and `4.0.0+` in-place GUI/CLI upgrades |
| **New Installations (Fastest Path)** | [Quick Start](dist/release/QUICKSTART.md) — Bare-Metal Autoinstall USB (preferred), existing Ubuntu Server, and Windows 11 setup from [GitHub Releases](https://github.com/ORNL/oscar/releases) |
| **Site, Sizing & Administration** | [Administrator Guide](dist/release/DEPLOYMENT.md) — hardware/camera sizing (`5`-lane vs. `50`-lane), `prepare-host`/`host-check`, TLS trust, offline installs, lifecycle CLI, security verification, and upgrades |
| **Localized Operator Manuals (11 Languages)** | [English](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README.md) · [Español](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_es.md) · [Français](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_fr.md) · [Ελληνικά](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_el.md) · [Português](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_pt.md) · [Русский](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_ru.md) · [中文](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_zh.md) · [हिन्दी](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_hi.md) · [বাংলা](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_bn.md) · [العربية](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_ar.md) · [اردو](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README_ur.md) (all 11 also published as standalone signed Typst PDFs on [GitHub Releases](https://github.com/ORNL/oscar/releases)) |
| **Guided Walkthrough, Training Sandbox & Academy** | [Guided Walkthrough & Training Sandbox Guide](docs/TRAINING_SANDBOX_GUIDE.md) · [Multi-Tenant OSCAR Academy Guide](docs/OSCAR_ACADEMY_GUIDE.md) — 30-second Welcome Primer, Core Role Tracks (`Operator Core`, `Supervisor Core`, `Admin Core`) + Optional Specialty Modules, active Organization SOP quick reference, 1-click disposable `:8444` sandbox, and isolated multi-tenant `:8445` / Hub Academy |
| **44 Captioned How-To Video Guides** | [How-To Video Guides Catalog](docs/VIDEO_GUIDES.md) ([`ORNL/oscar-video-guides`](https://github.com/ORNL/oscar-video-guides)) — `< 2 min` `1080p` recordings with 11-language captions (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`), also bundled offline inside `/video-guides/` |
| **Multi-Site Remote Access & SSO** | [Identity & Federation Guide](docs/IDENTITY_AND_FEDERATION_GUIDE.md) and [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub) — offline Passkeys, bulk QR invites, `oscar_fed_*` tokens, OIDC, and turnkey Headscale + Caddy + Authentik Zero-Trust access |
| **Optional Hardware & Port Integrations** | [NMT Maintenance Handoff & Service Receipt Integration](docs/NMT_INTEGRATION_GUIDE.md) ([SDK](tools/nmt-handoff-sdk/README.md)) · [CAS Rapiscan RPM Edge Proxy](docs/RPM_EDGE_PROXY_GUIDE.md) (`oscar-rpm-proxy`) · [Per-Lane RPM Lights & Sound (`WebRelay-Quad`)](docs/LANE_WEBRELAY_GUIDE.md) · [Native UPS Monitoring & Controlled Shutdown](docs/UPS_MONITORING_GUIDE.md) · [Cargo NII (`WCO UFF 2.0` & `3.0.0`)](docs/CARGO_UFF_INTEGRATION.md) |
| **Roadmap & Contributor Guardrails** | [`AGENTS.md`](https://github.com/ORNL/oscar/blob/main/AGENTS.md) · [Architectural Roadmap](https://github.com/ORNL/oscar/blob/main/docs/ARCHITECTURAL_ROADMAP.md) · [GitHub Milestones](https://github.com/ORNL/oscar/milestones) |

## Build from source

Clone all submodules:

```sh
git clone --recursive https://github.com/ORNL/oscar.git
cd oscar
```

The canonical connected-release builds are:

```bat
build-all.bat
```

```sh
./build-all.sh
```

Both scripts use the locked Node.js dependency set, reject any npm advisory, test release-version updates, run the Viewer component suite and the Java software-only storage/media suites, compile the Java modules, and create:

```text
build/distributions/oscar-<version>.zip
```

The Windows build uses Cypress's bundled headless Electron for component tests. Set `CYPRESS_BROWSER` before running the build to choose another browser.

Hardware-dependent tests remain outside these packaging scripts and must be run in an appropriately equipped test environment. The Unix build also runs `tools/test-storage-scripts.sh` (portable Bash/PowerShell storage safety guards). CI and tagged release builds additionally run `tools/test-live-deployment-regression.sh` (validating [`ORNL/oscar-regression`](https://github.com/ORNL/oscar-regression), TLS routing, ConSys auth, headless Chromium, and live archive/backup integrity) and `tools/test-storage-powershell.ps1` under native Windows PowerShell 5.1.

### Test a source-built release

The Viewer bundle and Java modules are built into the versioned `oscar` container image; rebuilding the ZIP does not update a running deployment, and `oscar restart` reuses the existing image.

- **Fresh test deployment:** Extract `build/distributions/oscar-<version>.zip` (`~476 MiB`) into a clean directory and run `oscar init`. OSCAR 4.6.10 therefore runs the tiered database (`PARQUET_PRIMARY` across 25 persisted streams + live-only `dailyFile`, sparse `oscar_archive_stream_set` catalog, DuckDB `1.5.6.0` read-session pool, and WGS-84 spatial catalog envelopes), direct daily-file journal, native versioned PostgreSQL 19.0 + PostGIS 3.7.0 (`PGDATA=/var/lib/postgresql/19/docker`, `archive_mode=off`, no PITR), Next.js 16 Rust SWC Viewer, `gzip`-compressed Nginx TLS gateway, and optional USB NVMe (`continual`/`occasional`) or opt-in `single`-snapshot backups (`OSCAR_BACKUP_MODE=disabled` by default).
- **In-place `4.0.0+` upgrade test:** Take and verify a snapshot if backup mode is enabled, extract the new ZIP into a clean sibling directory, copy only `.env`, `secrets/`, and `tls/`, and run `oscar upgrade`. Setup enforces the fail-closed `>= 4.0.0` floor, validates external volumes (`oscar_oscar_state`, `oscar_postgres_data`) and `.oscar-storage-root` identities, runs any PostgreSQL major-version upgrade side-by-side with `.oscar-rollback-*` zero-copy rollback safety, and force-recreates every container. Pre-4.0 pilot sites (`3.5`–`3.12`) perform a one-time clean `oscar init` (legacy adoption switches are retired). See [DEPLOYMENT.md](dist/release/DEPLOYMENT.md#upgrade).
- **Tag immutability & rebuild behavior:** Never replace a published version tag with different image contents. Connected `init` and `upgrade` rebuild `oscar:<version>` and `oscar-postgis:<version>` even when cached tags exist (Windows uses bounded explicit `docker build` contexts to avoid the Docker Compose 5.6 entitlement regression).
- **Isolated Viewer iteration:** Requires Node.js `22.12+` (even release line `22`, `24`, or `26`). Run `cd web/oscar-viewer && npm ci && npm run audit:dependencies && npm run dev` for UI iteration, then validate final changes using the packaged release ZIP.

## Developer and feature documentation

| Area | Guides |
| --- | --- |
| **Storage, Lifecycle & Backups** | [Storage Architecture](docs/STORAGE_ARCHITECTURE.md) · [Data Lifecycle](docs/DATA_LIFECYCLE.md) · [Archive Format](docs/ARCHIVE_FORMAT.md) · [Storage Operations](docs/STORAGE_OPERATIONS.md) · [Backup & Restore](docs/BACKUP_RESTORE.md) · [Continual & USB NVMe Backups](docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md) |
| **Monitoring, Views & Media** | [Status of Health](docs/STATUS_OF_HEALTH.md) · [NMT Maintenance Handoff Integration & SDK](docs/NMT_INTEGRATION_GUIDE.md) ([`tools/nmt-handoff-sdk/`](tools/nmt-handoff-sdk/README.md)) · [Predictive Subsystem Health Specification](docs/PREDICTIVE_SUBSYSTEM_HEALTH_SPEC.md) · [Subsystem Health Developer Guide](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md) · [Operational Views](docs/OPERATIONAL_VIEWS.md) · [Custom Widget Dashboards](docs/CUSTOM_WIDGET_DASHBOARDS_GUIDE.md) · [Live Video](docs/LIVE_VIDEO.md) · [Diagnostic Flight Recorder & Support Bundles](docs/DIAGNOSTICS_AND_FLIGHT_RECORDER.md) |
| **Detection, OCR & Extensions** | [Vehicle OCR](docs/VEHICLE_OCR_GUIDE.md) · [Enhanced Machine Learning (EML) Integration](docs/EML_INTEGRATION.md) · [Pluggable Extensions & Regional Packs](docs/PLUGGABLE_EXTENSIONS_GUIDE.md) · [Cargo NII (`WCO UFF`)](docs/CARGO_UFF_INTEGRATION.md) · [Radiation Detector Driver Guide & Decision Matrix](docs/RADIATION_DETECTOR_DRIVER_GUIDE.md) · [OSCAR-MIKE Phone Detectors](docs/PHONE_DETECTORS.md) |
| **Identity, Field Ops & Hardware** | [Identity, Passkeys, SSO & Federation](docs/IDENTITY_AND_FEDERATION_GUIDE.md) · [Ubuntu 24.04 & 26.04 LTS Bare-Metal & Field Setup](docs/UBUNTU_FIELD_SETUP_GUIDE.md) · [Field Installation, BIOS & Troubleshooting Guide](docs/TROUBLESHOOTING_GUIDE.md) · [macOS Apple Silicon & Intel (`vz` / Lima)](docs/MACOS_DEPLOYMENT_GUIDE.md) · [CAS Rapiscan RPM Edge Proxy](docs/RPM_EDGE_PROXY_GUIDE.md) · [Per-Lane WebRelay-Quad](docs/LANE_WEBRELAY_GUIDE.md) · [Native UPS Monitoring](docs/UPS_MONITORING_GUIDE.md) |
| **Localization & Certification** | [Adding a Language (LTR & RTL Partner Guide)](docs/ADDING_A_LANGUAGE.md) · [Translation System](docs/TRANSLATION_SYSTEM.md) · [Regression Suite & Release Certification](docs/REGRESSION_AND_RELEASE_CERTIFICATION.md) |

## Build Windows offline media

On a connected Windows x86-64 build workstation with Docker available, run the builder with Windows
PowerShell 5.1 (`powershell.exe`):

```powershell
powershell -File tools/offline/build-offline-bundle.ps1 -CreateArchive
```

The default `Both` profile invokes `build-all.bat`, downloads checksum-pinned official Windows prerequisites, exports the required images, creates `SHA256SUMS`, and produces two artifacts:

```text
build/offline/oscar-<version>-windows-x86_64-offline-full.zip
build/offline/oscar-<version>-windows-x86_64-offline-images.zip
```

The `full` artifact includes the pinned Docker Desktop and WSL prerequisites. The smaller `images` artifact requires Docker Desktop and WSL 2 to be installed and running already. Neither offline deployment path performs downloads.
Every offline `init` or `upgrade` re-verifies that the exact payload set and bytes match the
co-packaged `SHA256SUMS`, then reloads the checksum-verified image archive even when matching tags
already exist. This detects corruption and changes relative to that manifest, but the manifest is
bundled and unsigned: it does not authenticate the publisher or release origin. If origin
authentication is required, verify the outer ZIP against an independently trusted detached
signature or provenance attestation before transferring it into the offline environment.

## Release checklist

Before tagging a release:

1. Run `node tools/update-version.js <version> --include-docs` to update `build.gradle`, `oscar-ctl/pkg/version/version.go`, the release-workflow pin, the deployment name, `OSCAR_VERSION`, and versioned root/release/feature docs.
2. Write the parent and Viewer changelog entries. Review every current-release label enforced by `tools/validate-release-metadata.js` in the root/release/feature guides, Modules documentation wrappers, and all four localized manuals. Update current-release labels and translated content together, but preserve historical introduction versions and migration boundaries such as `pre-3.11.0` unless the compatibility policy itself changed.
3. Run `node tools/validate-release-metadata.js <version>` and confirm `dist/release/postgis/pgdata` does not exist.
4. Run the appropriate canonical build script.
5. Run `tools/test-storage-powershell.ps1` under Windows PowerShell 5.1 and complete the manual acceptance matrix on both **Windows 11 x86-64 (Docker Desktop/WSL 2 + local NTFS)** and **Ubuntu Server 24.04 / 26.04 LTS x86-64** (confirming macOS deployment fails closed): fresh initialization, in-place upgrade, backup/verification, isolated restore, archive status/verify/export, tokenized purge, zero-day five-JPEG retention + `< 5`-frame fallback, and offline profiles. Record version, image IDs, test results, and approver (Docker Desktop license acceptance and restarts remain administrator actions).

### Automated release gates (`v*` tags)

Configure the GitHub `oscar-release-acceptance` environment with required reviewers. Tagging `v*` triggers `.github/workflows/release.yml`:

- **Pre-approval automated gates:** Direct tiered-storage integration suite against pinned disposable PostgreSQL 19/PostGIS, destructive self-contained base-backup restore/timeline drill (`archive_mode=off`, no WAL volume), disposable Compose external-volume identity check, and native Windows PowerShell 5.1 script validation (`tools/test-storage-powershell.ps1`). Ordinary `build-all.sh` runs remain software-only without requiring Docker or PostgreSQL.
- **Post-approval publication:** After reviewer sign-off attests the manual matrix passed, the workflow runs `build-all.sh`, signs artifacts with Ed25519 (when `OSCAR_RELEASE_SIGNING_PRIVATE_KEY` is configured), and publishes the connected ZIP, localized operator-manual PDFs, source archive, and structurally validated Ubuntu (`ubuntu-x86_64-offline-full`) and Windows (`windows-x86_64-offline-full`, `windows-x86_64-offline-images`) offline bundles.
