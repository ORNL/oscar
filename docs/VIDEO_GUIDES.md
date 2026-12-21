# OSCAR 4.5.23 (Gelato) How-To Video Guides

Concise, single-task `1920x1080` workflow screen recordings for **OSCAR 4.5.23**, published in [`ORNL/oscar-video-guides`](https://github.com/ORNL/oscar-video-guides) and mounted as a Git submodule at `docs/video-guides` in source checkouts (`git submodule update --init docs/video-guides`).

Every module starts immediately at `00:00` with the workflow action, runs under 2 minutes, includes embedded MP4 `mov_text` soft subtitles plus standalone WebVTT (`.vtt`) and SubRip (`.srt`) caption tracks in all **11 supported languages**, and pairs with a 3-to-4-step sequential reference block below.

## Technical Encoding Specification

| Parameter | Specification |
| --- | --- |
| Hardware Encoder | NVIDIA GeForce RTX 5060 Ti `h264_nvenc` (`High@L4.1`, `avc1`) |
| Container & Color | Universal `.mp4` (`+faststart`), `NV12` / `4:2:0` (`yuv420p`), `BT.709` |
| Compression & GOP | `8 s` forced IDR keyframe interval (`GOP 240 @ 30fps`) + NVENC `p7`/`hq` B-frame skip blocks |
| Resolution & Framerate | `1920x1080` (`1080p`) constant `30 FPS` (`CFR`) |
| Accessibility | Embedded MP4 `mov_text` soft captions + 11-language standalone `.vtt` and `.srt` files (`968` subtitle tracks) + 3-to-4-step Markdown blocks |

> **Interactive HTML5 Player & In-App Contextual Video Assistance:**
> - **Source checkouts:** With submodules initialized, open `docs/video-guides/index.html` in any browser to watch all 44 modules with synchronized closed captions enabled by default.
> - **Running OSCAR 4.5.23 deployments (offline-ready):** All 44 MP4 recordings and 11-language (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`) WebVTT/SRT captions (`968` subtitle tracks) are bundled directly in the OSCAR web root (`osh-node-oscar/web/video-guides/`) and served over TLS with HTTP byte-range streaming, automatic locale subtitle track selection, and zero idle network load:
>   - **OSCAR Viewer (`Guided Walkthrough` & `?` Help Dialog):** Click `Guided Walkthrough` or `?` on any console page to watch route-matched workflow videos inline with closed captions, trigger per-card/per-glossary video walkthroughs, or open the full local catalog at `/video-guides/index.html`.
>   - **Admin Console (`/admin/`):** Open any supported module's **Manual / README** drawer (`OSCAR Service`, `Lane Sensor System`, `Rapiscan RPM`, `FFmpeg Video`, or `Durable Daily File Journal`) and expand the collapsed `Video guide (#XX)` disclosures on demand.

## Workflow Catalog

| # | Workflow Guide | Track | Duration | Size | Captions |
| --- | --- | --- | --- | --- | --- |
| 01 | [Initialize OSCAR Deployment, Admin Credentials & TLS](#01-deployment-init-and-credentials) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/01-deployment-init-and-credentials.mp4)) | Track A | 27s | 600.1 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/01-deployment-init-and-credentials.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/01-deployment-init-and-credentials.srt) |
| 02 | [Upgrade OSCAR in a Clean Release Directory (4.0.0+ Continual Path)](#02-clean-directory-upgrade) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/02-clean-directory-upgrade.mp4)) | Track A | 31s | 557.5 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/02-clean-directory-upgrade.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/02-clean-directory-upgrade.srt) |
| 03 | [Verify Parquet Cold-Tier Archives & Single-Snapshot Backup](#03-archive-and-snapshot-backup) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/03-archive-and-snapshot-backup.mp4)) | Track A | 27s | 612.3 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/03-archive-and-snapshot-backup.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/03-archive-and-snapshot-backup.srt) |
| 04 | [Configure OSCAR Service, Custom Codes & Site Reference (/admin)](#04-admin-oscar-service-and-custom-codes) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/04-admin-oscar-service-and-custom-codes.mp4)) | Track B | 34s | 1297.3 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/04-admin-oscar-service-and-custom-codes.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/04-admin-oscar-service-and-custom-codes.srt) |
| 05 | [Sync Multi-Lane Spreadsheet Configuration (config.csv)](#05-admin-lane-spreadsheet-sync) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/05-admin-lane-spreadsheet-sync.mp4)) | Track B | 31.5s | 1873.2 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/05-admin-lane-spreadsheet-sync.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/05-admin-lane-spreadsheet-sync.srt) |
| 06 | [Configure a Lane System & Georeferenced Site Diagram](#06-admin-manual-lane-and-site-diagram) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/06-admin-manual-lane-and-site-diagram.mp4)) | Track B | 39s | 1421.8 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/06-admin-manual-lane-and-site-diagram.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/06-admin-manual-lane-and-site-diagram.srt) |
| 07 | [Upload External EML VM-250 Plugin & Enable Per-Lane EML](#07-admin-eml-plugin-setup) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/07-admin-eml-plugin-setup.mp4)) | Track B | 28.5s | 1892 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/07-admin-eml-plugin-setup.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/07-admin-eml-plugin-setup.srt) |
| 08 | [Sign In to OSCAR Viewer, Switch Language & Manage Nodes](#08-viewer-signin-language-and-nodes) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/08-viewer-signin-language-and-nodes.mp4)) | Track C | 31.5s | 3838.2 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/08-viewer-signin-language-and-nodes.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/08-viewer-signin-language-and-nodes.srt) |
| 09 | [Monitor Live 50-Lane Dashboard, Alarm Banner & Event Details](#09-dashboard-monitoring-and-quick-adjudication) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/09-dashboard-monitoring-and-quick-adjudication.mp4)) | Track C | 40s | 3079.7 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/09-dashboard-monitoring-and-quick-adjudication.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/09-dashboard-monitoring-and-quick-adjudication.srt) |
| 10 | [Scope Workstation Lanes with Fail-Closed Operational Views](#10-operational-views-scoping) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/10-operational-views-scoping.mp4)) | Track C | 29s | 1164.3 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/10-operational-views-scoping.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/10-operational-views-scoping.srt) |
| 11 | [Inspect Live Lane Camera Stream & Gamma/Neutron Waveforms](#11-live-lane-video-and-charts) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/11-live-lane-video-and-charts.mp4)) | Track C | 62s | 3584.1 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/11-live-lane-video-and-charts.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/11-live-lane-video-and-charts.srt) |
| 12 | [Filter Event Log by UpSet Categories, Vehicle ID, Adjudication Code & Event UUID](#12-event-log-filtering-and-adjudication-codes) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/12-event-log-filtering-and-adjudication-codes.mp4)) | Track C | 56.5s | 4116.8 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/12-event-log-filtering-and-adjudication-codes.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/12-event-log-filtering-and-adjudication-codes.srt) |
| 13 | [Switch Video/Pictures Media, Review Daily File Output & Adjudicate](#13-event-details-adjudication-and-daily-file) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/13-event-details-adjudication-and-daily-file.mp4)) | Track C | 40.5s | 2232.5 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/13-event-details-adjudication-and-daily-file.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/13-event-details-adjudication-and-daily-file.srt) |
| 14 | [Export Signed Alarm QR & Verify Offline on Air-Gapped Transfer](#14-airgapped-alarm-qr-transfer) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/14-airgapped-alarm-qr-transfer.mp4)) | Track C | 27s | 1628.5 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/14-airgapped-alarm-qr-transfer.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/14-airgapped-alarm-qr-transfer.srt) |
| 15 | [Monitor RPM/Camera Status of Health & Georeferenced Site Map](#15-status-of-health-and-site-map) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/15-status-of-health-and-site-map.mp4)) | Track C | 29.5s | 2176.5 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/15-status-of-health-and-site-map.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/15-status-of-health-and-site-map.srt) |
| 16 | [Analyze National View Statistics & Generate Multi-Format Reports](#16-national-statistics-and-reports) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/16-national-statistics-and-reports.mp4)) | Track C | 34.5s | 900.9 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/16-national-statistics-and-reports.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/16-national-statistics-and-reports.srt) |
| 17 | [Configure Vehicle OCR, Compare Multi-Pass Transits & Adjudicate](#17-vehicle-ocr-and-adjudication) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/17-vehicle-ocr-and-adjudication.mp4)) | Track C | 48s | 3033 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/17-vehicle-ocr-and-adjudication.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/17-vehicle-ocr-and-adjudication.srt) |
| 18 | [Use Flight Recorder, Help (?) & Redacted Support Bundles (UI & CLI)](#18-operator-help-and-support-bundle) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/18-operator-help-and-support-bundle.mp4)) | Track C | 45.5s | 3941.8 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/18-operator-help-and-support-bundle.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/18-operator-help-and-support-bundle.srt) |
| 19 | [Manage Users, Bulk QR Invites, Offline Passkeys & Federation Tokens](#19-viewer-users-passkeys-and-access) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/19-viewer-users-passkeys-and-access.mp4)) | Track C | 40s | 3052.1 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/19-viewer-users-passkeys-and-access.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/19-viewer-users-passkeys-and-access.srt) |
| 20 | [Federate Multi-Site Nodes, Search Vehicles Across Portals & Generate Reports](#20-multi-node-federation-vehicle-search-and-report) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/20-multi-node-federation-vehicle-search-and-report.mp4)) | Track C | 90s | 4423.5 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/20-multi-node-federation-vehicle-search-and-report.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/20-multi-node-federation-vehicle-search-and-report.srt) |
| 21 | [Onboard Authentik SSO Passkey Users & Revoke Access Across All Layers](#21-federated-sso-passkey-onboarding-and-revocation) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/21-federated-sso-passkey-onboarding-and-revocation.mp4)) | Track C | 60.5s | 2558.5 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/21-federated-sso-passkey-onboarding-and-revocation.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/21-federated-sso-passkey-onboarding-and-revocation.srt) |
| 22 | [Install, Configure & Run the End-to-End OSCAR Regression Suite](#22-regression-suite-setup-and-certification) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/22-regression-suite-setup-and-certification.mp4)) | Track D | 42.5s | 1748.3 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/22-regression-suite-setup-and-certification.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/22-regression-suite-setup-and-certification.srt) |
| 23 | [Prepare Windows 11 WSL 2 Hosts, Run GUI Maintenance & Right-Size 100% OCR](#23-windows-wsl2-host-readiness-and-ocr-scaling) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/23-windows-wsl2-host-readiness-and-ocr-scaling.mp4)) | Track D | 53s | 6057.2 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/23-windows-wsl2-host-readiness-and-ocr-scaling.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/23-windows-wsl2-host-readiness-and-ocr-scaling.srt) |
| 24 | [Manage Continual & Occasional USB NVMe Backups & Safe Field Eject](#24-continual-and-occasional-usb-backups) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/24-continual-and-occasional-usb-backups.mp4)) | Track C | 43.5s | 1570.8 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/24-continual-and-occasional-usb-backups.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/24-continual-and-occasional-usb-backups.srt) |
| 25 | [Swap Pluggable OCR Packs & Air-Gapped Regional .pmtiles Basemaps](#25-pluggable-runtime-extensions-and-pmtiles) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/25-pluggable-runtime-extensions-and-pmtiles.mp4)) | Track C | 56s | 2666.6 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/25-pluggable-runtime-extensions-and-pmtiles.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/25-pluggable-runtime-extensions-and-pmtiles.srt) |
| 26 | [Stage Ubuntu 24.04 Off-Site & Cut Over to Air-Gapped Portal Subnets](#26-ubuntu-hotel-staging-and-airgapped-cutover) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/26-ubuntu-hotel-staging-and-airgapped-cutover.mp4)) | Track D | 33.5s | 1007.3 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/26-ubuntu-hotel-staging-and-airgapped-cutover.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/26-ubuntu-hotel-staging-and-airgapped-cutover.srt) |
| 27 | [Connect Cargo NII (WCO UFF 2.0 & 3.0.0) SMB Shares & Inspect 16-Bit X-Rays](#27-cargo-uff-smb-and-xray-inspection) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/27-cargo-uff-smb-and-xray-inspection.mp4)) | Track D | 55s | 3599.7 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/27-cargo-uff-smb-and-xray-inspection.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/27-cargo-uff-smb-and-xray-inspection.srt) |
| 28 | [Master OSCAR in the 23-Lab Guided Academy & Isolated Training Sandbox](#28-hands-on-training-sandbox) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/28-hands-on-training-sandbox.mp4)) | Track D | 100.6s | 4151.4 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/28-hands-on-training-sandbox.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/28-hands-on-training-sandbox.srt) |
| 29 | [Configure & Control Per-Lane Physical RPM Lights & Sound (WebRelay-Quad)](#29-lane-webrelay-lights-and-sound) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/29-lane-webrelay-lights-and-sound.mp4)) | Track C | 44.5s | 2787.6 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/29-lane-webrelay-lights-and-sound.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/29-lane-webrelay-lights-and-sound.srt) |
| 30 | [Update OSCAR From the GUI & Choose Release Channels (GitHub & Offline .zip)](#30-zero-login-github-system-update) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/30-zero-login-github-system-update.mp4)) | Track C | 42s | 2080.7 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/30-zero-login-github-system-update.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/30-zero-login-github-system-update.srt) |
| 31 | [Build an Air-Gapped Ubuntu 24.04 / 26.04 LTS Autoinstall USB Drive (11-Language Guided Installer + Optional Wi-Fi)](#31-bare-metal-autoinstall-usb-creator) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/31-bare-metal-autoinstall-usb-creator.mp4)) | Track D | 57.1s | 1740.9 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/31-bare-metal-autoinstall-usb-creator.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/31-bare-metal-autoinstall-usb-creator.srt) |
| 32 | [Build, Customize & Share Custom Widget Dashboards](#32-custom-widget-dashboards) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/32-custom-widget-dashboards.mp4)) | Track C | 37.5s | 3974.2 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/32-custom-widget-dashboards.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/32-custom-widget-dashboards.srt) |
| 33 | [Configure & Monitor Mobile Radiation Detectors (RS-350 Backpack & OSCAR-MIKE Phone)](#33-mobile-radiation-detectors) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/33-mobile-radiation-detectors.mp4)) | Track C | 36s | 1373.6 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/33-mobile-radiation-detectors.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/33-mobile-radiation-detectors.srt) |
| 34 | [Launch the Training Sandbox & Start Your First Guided Academy Lab](#34-start-training-sandbox-and-academy) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/34-start-training-sandbox-and-academy.mp4)) | Track C | 47.5s | 3743.8 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/34-start-training-sandbox-and-academy.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/34-start-training-sandbox-and-academy.srt) |
| 35 | [Deploy, Connect & Manage the Zero-Trust Federation Hub](#35-federation-hub-setup-site-connect-and-patching) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/35-federation-hub-setup-site-connect-and-patching.mp4)) | Track A | 66.5s | 2393.1 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/35-federation-hub-setup-site-connect-and-patching.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/35-federation-hub-setup-site-connect-and-patching.srt) |
| 36 | [Configure Native UPS Monitoring, Power-Loss Alerts & Graceful Controlled Shutdown](#36-ups-monitoring-and-controlled-shutdown) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/36-ups-monitoring-and-controlled-shutdown.mp4)) | Track A | 57.5s | 2216.5 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/36-ups-monitoring-and-controlled-shutdown.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/36-ups-monitoring-and-controlled-shutdown.srt) |
| 37 | [Triage Predictive Subsystem Health, Post-Maintenance Verification & Fleet Matrix](#37-predictive-subsystem-health) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/37-predictive-subsystem-health.mp4)) | Track C | 70s | 5345.8 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/37-predictive-subsystem-health.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/37-predictive-subsystem-health.srt) |
| 38 | [Audit Operator Assessment, Bulk Adjudication Guardrails & Oversight Reports](#38-operator-assessment-and-bulk-oversight) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/38-operator-assessment-and-bulk-oversight.mp4)) | Track C | 44s | 2385.1 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/38-operator-assessment-and-bulk-oversight.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/38-operator-assessment-and-bulk-oversight.srt) |
| 39 | [Analyze Multi-Year Operational Analytics, Uptime SLAs & Cross-Site Fleet Benchmarks](#39-multi-year-operational-analytics-and-fleet-benchmarking) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/39-multi-year-operational-analytics-and-fleet-benchmarking.mp4)) | Track C | 51.5s | 2939 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/39-multi-year-operational-analytics-and-fleet-benchmarking.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/39-multi-year-operational-analytics-and-fleet-benchmarking.srt) |
| 40 | [Tune Predictive Maintenance Rules Visually & Run Zero-SSH Host Administration](#40-visual-diagnostic-rule-editor-and-host-admin-console) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/40-visual-diagnostic-rule-editor-and-host-admin-console.mp4)) | Track C | 69s | 3480 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/40-visual-diagnostic-rule-editor-and-host-admin-console.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/40-visual-diagnostic-rule-editor-and-host-admin-console.srt) |
| 41 | [Inspect & Export the 4-Level Zero-Secret Site Reference (UI & CLI)](#41-site-architecture-and-network-reference) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/41-site-architecture-and-network-reference.mp4)) | Track B | 42.5s | 1658.1 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/41-site-architecture-and-network-reference.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/41-site-architecture-and-network-reference.srt) |
| 42 | [Manage All Modules, Child Subsystems, Localized Docs & Storage Guardrails](#42-admin-modules-subsystems-and-guardrails) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/42-admin-modules-subsystems-and-guardrails.mp4)) | Track B | 53s | 2948.4 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/42-admin-modules-subsystems-and-guardrails.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/42-admin-modules-subsystems-and-guardrails.srt) |
| 43 | [Pair OSCAR-MIKE Phone Detectors with Lane-Bound QR Tokens & Hub Route](#43-oscar-mike-phone-detectors-and-mobile-ingest) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/43-oscar-mike-phone-detectors-and-mobile-ingest.mp4)) | Track B | 54.5s | 2952.9 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/43-oscar-mike-phone-detectors-and-mobile-ingest.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/43-oscar-mike-phone-detectors-and-mobile-ingest.srt) |
| 44 | [Use Admin Caution Notices, Danger Zones, Locked Fields & Settings Audit Log](#44-admin-danger-zone-locked-fields-and-audit-log) ([MP4](https://github.com/ORNL/oscar-video-guides/blob/main/videos/44-admin-danger-zone-locked-fields-and-audit-log.mp4)) | Track B | 55.5s | 3676.7 KiB | [VTT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/44-admin-danger-zone-locked-fields-and-audit-log.vtt) · [SRT](https://github.com/ORNL/oscar-video-guides/blob/main/captions/44-admin-danger-zone-locked-fields-and-audit-log.srt) |

## Track A — CLI Deployment, Upgrades & Storage Lifecycle

<a id="01-deployment-init-and-credentials"></a>
### 01. Initialize OSCAR Deployment, Admin Credentials & TLS

Extract a clean OSCAR 4.5.23 release archive on Ubuntu Server 24.04/26.04 LTS or Windows 11, initialize administrator credentials, TLS SAN certificates, JDK 25 LTS runtime, and native PostgreSQL 19.0 versioned PGDATA with oscar init, and verify healthy container startup.

- **Video:** [Watch `01-deployment-init-and-credentials.mp4` (27s, 600.1 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/01-deployment-init-and-credentials.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/01-deployment-init-and-credentials.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/01-deployment-init-and-credentials.srt)

1. Extract `oscar-4.5.23.zip` into a clean release directory on Ubuntu Server 24.04 / 26.04 LTS or Windows 11 and change into `oscar-4.5.23/`.
2. Run `sudo bash oscar.sh init` (or `.\oscar.bat init` on Windows 11) and supply the deployment hostname, IANA timezone, and administrator password (`>= 14` characters).
3. Allow `init` to generate deployment-bound PostgreSQL 19 secrets, TLS gateway certificates, native versioned `PGDATA=/var/lib/postgresql/19/docker`, and external `oscar_oscar_state` / `oscar_postgres_data` volumes.
4. Run `sudo bash oscar.sh status` (or `.\oscar.bat status`) to confirm `oscar-gateway`, `oscar`, and `oscar-postgis` report `running (healthy)`.

<a id="02-clean-directory-upgrade"></a>
### 02. Upgrade OSCAR in a Clean Release Directory (4.0.0+ Continual Path)

Verify a pre-upgrade snapshot, copy only .env, secrets/, and tls/ into a newly extracted sibling 4.0+ release folder with zero legacy adoption flags, and run oscar upgrade while preserving external volumes and side-by-side rollback safety.

- **Video:** [Watch `02-clean-directory-upgrade.mp4` (31s, 557.5 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/02-clean-directory-upgrade.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/02-clean-directory-upgrade.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/02-clean-directory-upgrade.srt)

1. When `single` backup mode is enabled, run `sudo bash oscar.sh backup` and `sudo bash oscar.sh backup-verify` from the active release directory before upgrading.
2. Extract the target `oscar-4.x.zip` archive into a separate sibling directory — never unzip over an existing release directory. (Pre-4.0 pilot deployments perform a one-time clean `init`.)
3. Copy only `.env`, `secrets/`, and `tls/` from the active `4.0.0+` directory into the newly extracted sibling directory (zero legacy adoption flags or receipts required).
4. Run `sudo bash oscar.sh upgrade` (or `.\oscar.bat upgrade`) and confirm all containers return `healthy` with preserved named volumes, archive roots, and versioned `PGDATA`.

<a id="03-archive-and-snapshot-backup"></a>
### 03. Verify Parquet Cold-Tier Archives & Single-Snapshot Backup

Inspect PARQUET_PRIMARY cold-tier generation status across all 25 persisted streams (with dailyFile in live-only journal mode), verify sealed Parquet SHA-256 parity receipts, and run a coordinated single-snapshot CURRENT backup and verification.

- **Video:** [Watch `03-archive-and-snapshot-backup.mp4` (27s, 612.3 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/03-archive-and-snapshot-backup.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/03-archive-and-snapshot-backup.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/03-archive-and-snapshot-backup.srt)

1. Run `sudo bash oscar.sh archive status` (or `.\oscar.bat archive status`) to inspect `PARQUET_PRIMARY` staging windows, single-pass sealed generation counts, and parity receipts.
2. Run `sudo bash oscar.sh archive verify` to validate manifest SHA-256 checksums and row-count parity across immutable Parquet files with parallel sharded workers.
3. Ensure `single` backup mode is configured with a non-overlapping absolute backup directory (`--backup-mode single --backup-dir <path>`).
4. Run `sudo bash oscar.sh backup` followed by `sudo bash oscar.sh backup-verify` to create a parallel `pigz`-accelerated `CURRENT` snapshot matching PostgreSQL 19 `PG_VERSION` and verify it in a single decompression pass.

## Track B — Unified Admin Console Configuration

<a id="04-admin-oscar-service-and-custom-codes"></a>
### 04. Configure OSCAR Service, Custom Codes & Site Reference (/admin)

Open the unified Next.js Admin Console (/admin/) to configure OSCAR Service media retention, storage guardrails, custom disposition codes, and export the built-in 4-level Zero-Secret Site Architecture & Network Reference.

- **Video:** [Watch `04-admin-oscar-service-and-custom-codes.mp4` (34s, 1297.3 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/04-admin-oscar-service-and-custom-codes.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/04-admin-oscar-service-and-custom-codes.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/04-admin-oscar-service-and-custom-codes.srt)

1. Open `https://oscar.local/admin/` and select the **OSCAR Service** tab.
2. Review **Video Retention Config** (`Age Before Five-Frame Retention`, `Video Query Period`), **Storage Pressure Retention Config**, and **Custom Disposition Codes**, then click **Save & Apply**.
3. Open the **Site Reference** tab (`/admin/?tab=siteReference`) to inspect the 4-level Zero-Secret Site Architecture & Network Reference, auto-generated SVG topology diagram, and 1-click HTML/JSON export.

<a id="05-admin-lane-spreadsheet-sync"></a>
### 05. Sync Multi-Lane Spreadsheet Configuration (config.csv)

Import or download the multi-lane config.csv spreadsheet on the Lanes & CSV tab in the unified Admin Console (/admin/) to provision RPM endpoints, RTSP cameras, and OperationalViews in bulk.

- **Video:** [Watch `05-admin-lane-spreadsheet-sync.mp4` (31.5s, 1873.2 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/05-admin-lane-spreadsheet-sync.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/05-admin-lane-spreadsheet-sync.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/05-admin-lane-spreadsheet-sync.srt)

1. Open the unified Admin Console (`https://oscar.local/admin/`) on the **Lanes & CSV** tab.
2. Use **Import CSV** or **Export CSV** in the toolbar to upload or download the site's multi-lane `config.csv` spreadsheet (including `OperationalViews` keys such as `east-gate;entrance`).
3. Filter and verify imported `Lane01`–`Lane50` rows, live statuses, RPM/camera counts, and assigned views directly in the Lanes table.

<a id="06-admin-manual-lane-and-site-diagram"></a>
### 06. Configure a Lane System & Georeferenced Site Diagram

Edit Lane01 settings (Extended Occupancy Threshold, Fixed Location, RPM, and RTSP cameras) on the Lanes & CSV tab, then configure georeferenced Site Diagram bounds on the Site Diagram tab in /admin/.

- **Video:** [Watch `06-admin-manual-lane-and-site-diagram.mp4` (39s, 1421.8 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/06-admin-manual-lane-and-site-diagram.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/06-admin-manual-lane-and-site-diagram.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/06-admin-manual-lane-and-site-diagram.srt)

1. Open the unified Admin Console (`https://oscar.local/admin/`) on **Lanes & CSV** and click **Edit** on **Lane01**.
2. Review **Extended Occupancy Threshold (min)**, **Operational View Keys**, **Fixed Location** coordinates, and RPM/RTSP camera parameters, then click **Save & Apply**.
3. Switch to the **Site Diagram** tab (`/admin/?tab=siteDiagram`), enter georeferenced Lower-Left and Upper-Right bounding coordinates, and click **Save & Apply**.

<a id="07-admin-eml-plugin-setup"></a>
### 07. Upload External EML VM-250 Plugin & Enable Per-Lane EML

Upload a separately licensed EML VM-250 .jar plugin in Runtime Extensions (/extensions?tab=eml), confirm live EML status and open the localized Manual drawer in /admin/?tab=service, and verify per-lane EML settings.

- **Video:** [Watch `07-admin-eml-plugin-setup.mp4` (28.5s, 1892 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/07-admin-eml-plugin-setup.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/07-admin-eml-plugin-setup.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/07-admin-eml-plugin-setup.srt)

1. Open **Runtime Extensions** (`https://oscar.local/extensions?tab=eml`) to upload or inspect the licensed external EML VM-250 `.jar` plugin.
2. Open **Admin Console → OSCAR Service** (`/admin/?tab=service`) to confirm active EML status and open the localized **Manual / README** drawer for `Code 9999` guidance.
3. Open **Lanes & CSV → Edit Lane01** to verify per-lane **EML Configuration** (`Enable EML Analysis`, `Lane Width (m)`, `Is Collimated`).

<a id="41-site-architecture-and-network-reference"></a>
### 41. Inspect & Export the 4-Level Zero-Secret Site Reference (UI & CLI)

Explore all 4 progressive levels of OSCAR's built-in Zero-Secret Site Architecture & Network Reference in /admin/?tab=siteReference (auto-generated SVG topology, Operational Views, complete sanitized RPM/camera/WebRelay/mobile/Cargo UFF network inventory, host & port boundary matrix, and accounts-by-role), export print-ready HTML or JSON in 1 click, and run oscar.sh / oscar.bat site-reference from the host CLI.

- **Video:** [Watch `41-site-architecture-and-network-reference.mp4` (42.5s, 1658.1 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/41-site-architecture-and-network-reference.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/41-site-architecture-and-network-reference.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/41-site-architecture-and-network-reference.srt)

1. Open **Admin Console → Site Reference** (`/admin/?tab=siteReference`) to verify the **Zero-Secret Verified** badge, Level 1 asset counters, and the live auto-generated **SVG Site Topology Diagram**.
2. Scroll through **Level 2 (Operational Views & Gate Mapping)** and **Level 3 (Complete Attached RPM, Camera, WebRelay, Mobile & Cargo UFF Network Inventory)** — with all RTSP `user:pass@` and SMB credentials stripped automatically.
3. Review **Level 4 (Host Infrastructure, Storage Geometry, Service Port Boundary Matrix, Accounts-by-Role & Localized Operator Quick-Reference)** and click **Print / Save PDF**, **Download HTML**, or **Download JSON** (also accessible from `/health` and **Help (?)**).
4. From the host shell, run `sudo bash oscar.sh site-reference` (Linux/macOS) or `.\oscar.bat site-reference` (Windows 11) to generate the same zero-secret JSON + printable HTML packet offline or on demand.

<a id="42-admin-modules-subsystems-and-guardrails"></a>
### 42. Manage All Modules, Child Subsystems, Localized Docs & Storage Guardrails

Use the All Modules tab in /admin/ to filter SensorHub modules by category, expand a lane's Subsystems accordion to configure or restart child RPM/camera drivers, open localized in-UI Docs drawers, inspect + Add Module (with obsolete H2 and un-tiered PostGIS drivers excluded), and verify PARQUET_PRIMARY/DuckDB and core-module protection guardrails.

- **Video:** [Watch `42-admin-modules-subsystems-and-guardrails.mp4` (53s, 2948.4 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/42-admin-modules-subsystems-and-guardrails.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/42-admin-modules-subsystems-and-guardrails.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/42-admin-modules-subsystems-and-guardrails.srt)

1. Open **Admin Console → All Modules** (`/admin/?tab=modules`) to browse all loaded modules by search or category and confirm protected core modules (`OSCAR Service Module`, `BasicSecurityRealmConfig`) block accidental stop or deletion.
2. Expand **Lane01 → Subsystems** to inspect and restart individual child RPM or RTSP camera drivers, and click **Docs** to open the localized in-UI manual drawer.
3. Click **+ Add Module** to inspect the curated top-layer module picker (obsolete H2, un-tiered PostGIS, duplicate singletons, and internal child processes are safely excluded).
4. Open **PostGIS Hot/Cold Database → Configure** to verify read-only **PARQUET_PRIMARY** and **DuckDB Max Concurrent Sessions (2)** storage guardrails enforced in both the UI and backend API.

<a id="43-oscar-mike-phone-detectors-and-mobile-ingest"></a>
### 43. Pair OSCAR-MIKE Phone Detectors with Lane-Bound QR Tokens & Hub Route

Provision an OSCAR-MIKE Android phone detector in /admin/?tab=mobile with fail-closed enforcement, click Pair Phone to mint a stateless lane-bound oscar_mob_* Bearer token with QR payload and LAN SPKI TLS pin, inspect live GPS, dose rate, battery, and alarm popups on /map, and review optional Zero-Trust Federation Hub phone routing.

- **Video:** [Watch `43-oscar-mike-phone-detectors-and-mobile-ingest.mp4` (54.5s, 2952.9 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/43-oscar-mike-phone-detectors-and-mobile-ingest.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/43-oscar-mike-phone-detectors-and-mobile-ingest.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/43-oscar-mike-phone-detectors-and-mobile-ingest.srt)

1. Open **Admin Console → Mobile Detectors** (`/admin/?tab=mobile`), click **+ Add Mobile Detector**, select **OSCAR-MIKE Phone** (host and port are omitted because the phone dials in), and verify the fail-closed notice and generated `/sensorhub/buckets/mobile/{laneKey}` upload endpoint.
2. Click **Pair Phone** on the lane row to generate a stateless, lane-bound **`oscar_mob_*`** Bearer token with QR pairing payload, automatic LAN SPKI TLS certificate pin, configurable expiry, and instant Disable/Revoke controls.
3. Open **Map** (`/map`) while the paired OSCAR-MIKE phone streams readings over `Authorization: Bearer oscar_mob_*` to track its live GPS marker, gamma/neutron rate, dose rate, battery levels, and alarm popups.
4. On sites behind the Zero-Trust Federation Hub, optionally enable `--enable-mobile-ingest` in `oscar-hub.sh add-site` so field phones upload over cellular HTTPS using lane-bound `oscar_mob_*` tokens without VPN access.

<a id="44-admin-danger-zone-locked-fields-and-audit-log"></a>
### 44. Use Admin Caution Notices, Danger Zones, Locked Fields & Settings Audit Log

Review Core Infrastructure Caution Notices and server-locked fields with padlock badges in /admin/?tab=modules, inspect the GitHub-style red Danger Zone and retired-lane history preservation on /admin/?tab=lanes, filter and expand redacted Field | Before | After diffs in the append-only Settings Audit Log (/admin/?tab=auditLog), and export CSV/JSON or Support Bundles with zero secrets.

- **Video:** [Watch `44-admin-danger-zone-locked-fields-and-audit-log.mp4` (55.5s, 3676.7 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/44-admin-danger-zone-locked-fields-and-audit-log.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/44-admin-danger-zone-locked-fields-and-audit-log.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/44-admin-danger-zone-locked-fields-and-audit-log.srt)

1. Open **Admin Console → All Modules** (`/admin/?tab=modules`) and edit **HTTP Server** to inspect the Core Infrastructure Caution Notice and server-locked fields (`HTTP Port`, `HTTPS Port`, `Static Content URL`) enforced on the backend.
2. Open **Admin Console → Lanes & CSV** (`/admin/?tab=lanes`), edit a lane, and review **Delete Data on Lane Removal** (off by default) plus the red-bordered **Danger Zone** confirming that retiring a lane hides it from live maps while preserving 100% of historical Event Log, N42, and report records.
3. Open **Admin Console → Audit Log** (`/admin/?tab=auditLog`) to filter the bounded, append-only **Settings Audit Log** and expand any recorded change to inspect its redacted `Field | Before | After` diff table.
4. Export CSV or JSON directly from the Settings Audit Log, or open **Operator Help (`?`) → Export Support Bundle** where `backend/admin-settings-audit.jsonl` is automatically bundled with zero secrets.

## Track C — OSCAR Viewer Console Operations

<a id="08-viewer-signin-language-and-nodes"></a>
### 08. Sign In to OSCAR Viewer, Switch Language & Manage Nodes

Authenticate at the OSCAR TLS gateway login page (with Keep me signed in until I log out and offline Passkey support), switch console UI localization live across 4 languages, open the Operator Quick Guide (?), and configure federated OSCAR nodes.

- **Video:** [Watch `08-viewer-signin-language-and-nodes.mp4` (31.5s, 3838.2 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/08-viewer-signin-language-and-nodes.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/08-viewer-signin-language-and-nodes.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/08-viewer-signin-language-and-nodes.srt)

1. Open `https://oscar.local`, enter the operator **Username** and **Password** (with **Keep me signed in until I log out** enabled, or click **Sign in with a passkey**), and click **Sign in**.
2. Click the top-bar language selector (**English**) to switch the console interface live between `English`, `Español`, `Français`, and `Ελληνικά`, and click the `?` help icon to open the **Operator Quick Guide & Glossary**.
3. Open **Servers** (`/servers`) from the navigation drawer to verify **Local Node** status or add federated OSCAR nodes using interactive browser sessions or scoped **Federation Service Tokens (`oscar_fed_...`)**.

<a id="09-dashboard-monitoring-and-quick-adjudication"></a>
### 09. Monitor Live 50-Lane Dashboard, Alarm Banner & Event Details

Monitor real-time 50-lane status tiles, the post-occupancy multi-pill Global Alarm Banner, and Dashboard Widgets, toggle the Alarm banner setting in Navbar Settings, and launch rapid alarm telemetry and adjudication review.

- **Video:** [Watch `09-dashboard-monitoring-and-quick-adjudication.mp4` (40s, 3079.7 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/09-dashboard-monitoring-and-quick-adjudication.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/09-dashboard-monitoring-and-quick-adjudication.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/09-dashboard-monitoring-and-quick-adjudication.srt)

1. Open the OSCAR **Dashboard** (`/`) to monitor the collapsed **Lane Status** exception strip, the **Unadjudicated Alarms** table, and the post-occupancy multi-pill **Global Alarm Banner** (sorted Neutron-first).
2. Open **Navbar Settings** (gear icon) to verify or toggle **Alarm banner** alongside **Desktop Notifications** and **Alarm Volume**.
3. Review incoming rows in **Unadjudicated Alarms** and open a row's action menu (`⋮` -> **Details**) to jump into **Event Details**.
4. Inspect the populated **Gamma** and **Neutron** count-rate waveforms alongside the **Adjudication Form** on **Event Details**.

<a id="10-operational-views-scoping"></a>
### 10. Scope Workstation Lanes with Fail-Closed Operational Views

Scope the Dashboard and Status of Health to an assigned workstation Operational View (?view=east-gate) and verify fail-closed protection on unassigned views.

- **Video:** [Watch `10-operational-views-scoping.mp4` (29s, 1164.3 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/10-operational-views-scoping.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/10-operational-views-scoping.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/10-operational-views-scoping.srt)

1. Open a workstation-scoped URL such as `https://oscar.local/?view=east-gate` and confirm the **`east-gate (10)`** scoped view indicator restricts visible lanes.
2. Navigate to **Status of Health** (`/health?view=east-gate`) to verify that only the `10` lanes assigned to `east-gate` are loaded.
3. Verify that unassigned or malformed `?view=` keys fail closed with an explicit warning banner and zero loaded lane data.

<a id="11-live-lane-video-and-charts"></a>
### 11. Inspect Live Lane Camera Stream & Gamma/Neutron Waveforms

Open Lane Details from the Dashboard to watch live RTSP/WebRTC camera video alongside multi-second real-time Gamma and Neutron count-rate waveforms across TOTALS, GAMMA DETECTORS, and NEUTRON DETECTORS views, plus lane occupancy history.

- **Video:** [Watch `11-live-lane-video-and-charts.mp4` (62s, 3584.1 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/11-live-lane-video-and-charts.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/11-live-lane-video-and-charts.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/11-live-lane-video-and-charts.srt)

1. Click **Lane01** under **Lane Status** on the Dashboard (`/`) to open **Lane Details** (`/lane-view`) and let live camera video and 5 Hz count-rate streams populate.
2. Monitor live camera video alongside multi-second **TOTALS** Gamma and Neutron waveforms, then switch between **GAMMA DETECTORS** (`G1`–`G4`) and **NEUTRON DETECTORS** (`N1`–`N4`).
3. Scroll to the lane occupancy table below the live charts to inspect historical occupancies recorded on that lane.

<a id="12-event-log-filtering-and-adjudication-codes"></a>
### 12. Filter Event Log by UpSet Categories, Vehicle ID, Adjudication Code & Event UUID

Correlate repeat occupancies by normalized Vehicle ID in Multi-Pass Vehicle Comparison, filter Event Log via Alarm Category Co-Occurrence (UpSet), build nested server-side Advanced Filters, and look up exact records by Event UUID.

- **Video:** [Watch `12-event-log-filtering-and-adjudication-codes.mp4` (56.5s, 4116.8 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/12-event-log-filtering-and-adjudication-codes.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/12-event-log-filtering-and-adjudication-codes.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/12-event-log-filtering-and-adjudication-codes.srt)

1. Navigate to **Event Log** (`/event-log`), enter a container or plate identifier in the **Vehicle / Container ID** search bar (ignoring case, spaces, and hyphens), click **SEARCH VEHICLE**, and click **COMPARE PASSES (`N`)** to inspect correlated transits.
2. Click **Alarm Category Co-Occurrence (UpSet)** (`Show`) to display populated main categories first (`Unknown`, `SNM`, `NORM`, `Medical`, `Industrial`, `Gamma`, `Neutron`), then click any populated category chip or combination bar to filter the table.
3. Click **ADVANCED FILTERS** and **ADD CONDITION** to filter server-side by date/time window, lane, alarm status, **Vehicle ID**, or **Adjudication Code** (`Code 9998`, `Code 9999`, built-in `1–11`, and custom codes).
4. Paste an occupancy observation identifier into **Event UUID** and click **FIND EVENT** to open that exact record on **Event Details**.

<a id="13-event-details-adjudication-and-daily-file"></a>
### 13. Switch Video/Pictures Media, Review Daily File Output & Adjudicate

Toggle between default Video playback and retained 5-frame Pictures (First, Middle, Last keyframes) in Event Details, switch detector waveform tabs, examine exact GS, GA, NS, and GX RPM Daily File Output records, and submit an append-only adjudication.

- **Video:** [Watch `13-event-details-adjudication-and-daily-file.mp4` (40.5s, 2232.5 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/13-event-details-adjudication-and-daily-file.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/13-event-details-adjudication-and-daily-file.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/13-event-details-adjudication-and-daily-file.srt)

1. Open **Event Details** (`/event-details?eventId=<id>`), verify the **Event UUID** header bar, and use the exclusive **Video | Pictures** toggle under **Retained camera evidence** to switch from default video playback to the five retained JPEG thumbnails (`First`, `Middle`, `Last`).
2. Switch between **TOTALS** and **GAMMA DETECTORS** / **NEUTRON DETECTORS** on the waveform charts and scroll to **Daily File Output** to inspect exact `GS`, `GA`, `NS`, and `GX` RPM daily-file records.
3. Complete **Vehicle ID**, **Adjudicate** disposition code, **Secondary Inspection**, and **Notes** under **Adjudication Form**.
4. Click **Submit** and confirm in **Confirm Adjudication Submission** (`Confirm & Submit`) to append the signed audit record while preserving prior adjudications.

<a id="14-airgapped-alarm-qr-transfer"></a>
### 14. Export Signed Alarm QR & Verify Offline on Air-Gapped Transfer

Export a SHA-256-authenticated Alarm QR image from Event Details, then import and verify its cryptographic integrity and reconstructed waveforms offline on Alarm Transfer.

- **Video:** [Watch `14-airgapped-alarm-qr-transfer.mp4` (27s, 1628.5 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/14-airgapped-alarm-qr-transfer.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/14-airgapped-alarm-qr-transfer.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/14-airgapped-alarm-qr-transfer.srt)

1. On **Event Details**, click **Export Alarm QR** to generate the `OSCAR-ALARM:1:` signed transfer payload and QR symbol.
2. Click **Download QR Image** (or **Download Alarm File**) to save the portable PNG QR symbol or JSON package.
3. Open **Alarm Transfer** (`/alarm-transfer`) on the receiving workstation and import the QR PNG image or scan via camera.
4. Confirm **`The alarm data passed its SHA-256 integrity check.`** and review the reconstructed occupancy UUID and Gamma/Neutron waveforms.

<a id="15-status-of-health-and-site-map"></a>
### 15. Monitor RPM/Camera Status of Health & Georeferenced Site Map

Track RPM connectivity, camera stream health, detector/tamper faults, and Extended occupancy: Clear status on Status of Health, then open live georeferenced portal lane marker popups on Site Map.

- **Video:** [Watch `15-status-of-health-and-site-map.mp4` (29.5s, 2176.5 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/15-status-of-health-and-site-map.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/15-status-of-health-and-site-map.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/15-status-of-health-and-site-map.srt)

1. Open **Status of Health** (`/health`) from the navigation drawer to inspect real-time `Online` RPM/camera pills and detector or tamper fault badges across every lane.
2. Review lane-level `Extended occupancy: Clear` / `Fault - Extended Occupancy` status (which suppresses gamma-only extended occupancy alarms from the Dashboard and auto-adjudicates them as `Code 9998: Extended Occupancy Gamma Alarm`).
3. Open **Map** (`/map`) and click any georeferenced portal lane marker to inspect its live telemetry popup alongside map layer and zoom controls.

<a id="16-national-statistics-and-reports"></a>
### 16. Analyze National View Statistics & Generate Multi-Format Reports

Review aggregated occupancy and alarm rows on National View, then configure and generate a populated Vehicle Incident Report preview inline with Open and Download controls.

- **Video:** [Watch `16-national-statistics-and-reports.mp4` (34.5s, 900.9 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/16-national-statistics-and-reports.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/16-national-statistics-and-reports.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/16-national-statistics-and-reports.srt)

1. Open **National View** (`/national-view`) to inspect aggregated occupancy totals, gamma/neutron alarm counts, and multi-lane trends.
2. Navigate to **Report Generator** (`/report`) and choose **Node Selector**, **Report Scope** (`Entire Node`, `Operational View`, or `Specific Lanes`), **Report Type** (`RDS_SITE`, `LANE`, `EVENT`, `ADJUDICATION`, `ADJUDICATION_DETAILS`, `VEHICLE_INCIDENT`, or `SUBSYSTEM_HEALTH`), **Export Format** (`PDF`, `CSV`, `JSON`, or `Excel (.xlsx)`), and **Time Range**.
3. Enter a normalized **Vehicle ID**, click **Generate Report**, and review the populated inline tabular preview alongside **Open** and **Download** controls.

<a id="17-vehicle-ocr-and-adjudication"></a>
### 17. Configure Vehicle OCR, Compare Multi-Pass Transits & Adjudicate

Inspect per-lane Vehicle OCR configuration on an OCR-enabled lane in the unified Admin Console (/admin/), open an alarm in Event Details to review ISO 6346 container auto-fill, OCR suggestion chips, and Multi-Pass Vehicle History, compare overlaid radiation traces across passes, and record an adjudication.

- **Video:** [Watch `17-vehicle-ocr-and-adjudication.mp4` (48s, 3033 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/17-vehicle-ocr-and-adjudication.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/17-vehicle-ocr-and-adjudication.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/17-vehicle-ocr-and-adjudication.srt)

1. Open **Admin Console → Lanes & CSV** (`https://oscar.local/admin/?tab=lanes`) and edit **Lane50** to review **Enable Vehicle OCR**, **Alarms Only**, **Frames Per Clip**, and confidence thresholds.
2. Open **Event Details** (`/event-details?eventId=<id>`) in OSCAR Viewer for an alarm occupancy on an OCR-enabled lane to verify ISO 6346 **Vehicle ID** auto-fill, clickable OCR suggestion chips, and the **Multi-Pass Vehicle History** correlation banner.
3. Click **COMPARE PASSES** and **LOAD RADIATION TRACES** to inspect chronological confirmation re-scans, visual continuity crops, and overlaid gamma/neutron radiation waveforms.
4. Select an **Adjudicate** disposition code and **Secondary Inspection** status, click **Submit**, and confirm in **Confirm Adjudication Submission** to append the signed audit decision.

<a id="18-operator-help-and-support-bundle"></a>
### 18. Use Flight Recorder, Help (?) & Redacted Support Bundles (UI & CLI)

Open Help (?) to browse the localized Operator Quick Guide & Glossary, export the built-in 400-event browser Flight Recorder + rolling server logs into oscar-support-<UTC>.zip, run oscar.sh / oscar.bat support-bundle offline, and inspect summary.json and redaction-report.json.

- **Video:** [Watch `18-operator-help-and-support-bundle.mp4` (45.5s, 3941.8 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/18-operator-help-and-support-bundle.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/18-operator-help-and-support-bundle.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/18-operator-help-and-support-bundle.srt)

1. Click the **Help (`?`)** button in the OSCAR Viewer top navigation bar to open the localized **OSCAR 4.5.23 Operator Quick Guide & Glossary** (`11` languages) and expand contextual **Common Troubleshooting** tips under **Console Pages**.
2. Open **Manual & Video Guides** to access `/admin/`, the 44 built-in workflow video guides, **Export Site Reference**, and **Export Support Bundle** (merging the 400-event browser Flight Recorder with rolling server logs into `oscar-support-<UTC>.zip`).
3. When containers are stopped or unreachable over HTTPS, run `sudo bash oscar.sh support-bundle` (Ubuntu 24.04 / 26.04 LTS) or `.\oscar.bat support-bundle` (Windows 11) on the host to capture `oscar-host-support-<UTC>.zip`.
4. Inspect `summary.json`, `client/client-diagnostics.json`, and `redaction-report.json` side-by-side to review recent events and confirm automatic `[REDACTED]` credential scrubbing.

<a id="19-viewer-users-passkeys-and-access"></a>
### 19. Manage Users, Bulk QR Invites, Offline Passkeys & Federation Tokens

Open Users & Access (/users) to enroll offline WebAuthn Passkeys, bulk-enroll a CSV user list with 1-tap setup QR codes, mint scoped Federation Service Tokens, and launch Servers (/servers?auth=bearer) in Federation Token mode.

- **Video:** [Watch `19-viewer-users-passkeys-and-access.mp4` (40s, 3052.1 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/19-viewer-users-passkeys-and-access.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/19-viewer-users-passkeys-and-access.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/19-viewer-users-passkeys-and-access.srt)

1. Open **Users & Access** (`/users`) from the navigation drawer to inspect persistent session status (`Stays signed in until you click Log Out`), register offline **Passkeys / YubiKeys**, or update a local OSCAR password (separate from Authentik Zero-Trust SSO credentials).
2. Switch to **Users & Roles** and click **Bulk Enroll (CSV / Paste)** to upload or paste a CSV/Excel user list (`username, role, display_name, views`), preview validated rows, and click **Enroll User(s) & Generate QR Pack**.
3. Copy or print the generated **Startup Messages & 1-Tap Setup QR Codes** (`/login/enroll?token=oscar_inv_...`, including fallback workstation codes for phone-free facilities).
4. Open **Federation Tokens**, mint a least-privilege `oscar_fed_...` token, inspect the minted token banner, and click **Open Servers Page (Federation Token Mode)** (`/servers?auth=bearer`) to paste the token into **Servers** (`HTTPS`, port `443`).

<a id="20-multi-node-federation-vehicle-search-and-report"></a>
### 20. Federate Multi-Site Nodes, Search Vehicles Across Portals & Generate Reports

Mint a scoped oscar_fed_* Federation Service Token on West Gate Portal, register the remote HTTPS node on Central HQ Node, correlate cross-portal container transits in Events -> Compare Passes, and export unified multi-node Vehicle Incident JSON and PDF reports.

- **Video:** [Watch `20-multi-node-federation-vehicle-search-and-report.mp4` (90s, 4423.5 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/20-multi-node-federation-vehicle-search-and-report.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/20-multi-node-federation-vehicle-search-and-report.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/20-multi-node-federation-vehicle-search-and-report.srt)

1. On the remote OSCAR portal (**West Gate Portal**), open **Users & Access (`/users`) -> Federation Tokens**, enter a descriptive node label, select `Viewer` or `Operator`, and click **Create Federation Token** to mint a revocable `oscar_fed_...` bearer credential.
2. On **Central HQ Node**, open **Servers (`/servers?auth=bearer`)**, enter **West Gate Portal**, its HTTPS address, and port `443`, paste the `oscar_fed_...` token, and click **Add Node**.
3. Open **Events (`/event-log`)**, enter an ISO 6346 container ID, click **SEARCH VEHICLE**, and click **COMPARE PASSES** + **LOAD RADIATION TRACES** to inspect cross-node crossings, OCR crops, and waveforms from both portals.
4. Open **Report Generator (`/report`)**, choose **Vehicle Incident Report** with **Include correlated passes from federated nodes** checked, and generate consolidated `JSON` and `PDF` reports spanning both federated portals.

<a id="21-federated-sso-passkey-onboarding-and-revocation"></a>
### 21. Onboard Authentik SSO Passkey Users & Revoke Access Across All Layers

Create centralized operator and viewer accounts in Authentik, map roles via oscar-admins, oscar-operators, and oscar-viewers, issue single-use 1-tap SSO Passkey enrollment links, and immediately revoke access across Authentik, Caddy Forward-Auth, and OSCAR /users.

- **Video:** [Watch `21-federated-sso-passkey-onboarding-and-revocation.mp4` (60.5s, 2558.5 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/21-federated-sso-passkey-onboarding-and-revocation.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/21-federated-sso-passkey-onboarding-and-revocation.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/21-federated-sso-passkey-onboarding-and-revocation.srt)

1. In **Authentik Admin (`https://auth.hub.example.org/if/admin/`) -> Directory -> Users**, click **Create**, enter the username, display name, and email address, and add the user to `oscar-admins`, `oscar-operators`, or `oscar-viewers`.
2. Open the user's **Overview** tab and click **Create Recovery Link** to copy a single-use `oscar-passkey-onboarding` URL so the recipient registers a FIDO2 Passkey in one tap.
3. To completely offboard a user, select the account in **Authentik -> Directory -> Users**, click **Delete**, and confirm permanent deletion (Caddy Forward-Auth blocks every hub and site URL immediately with zero sync lag), then verify `/users` on OSCAR nodes.

<a id="24-continual-and-occasional-usb-backups"></a>
### 24. Manage Continual & Occasional USB NVMe Backups & Safe Field Eject

Open USB Backups (/usb-backups) to inspect an attached NTFS external USB 3.x NVMe SSD, configure Continual vs. Occasional zero-downtime sync, run an on-demand incremental backup, download the off-site recovery key, and perform a 1-click Safely Eject USB Drive offload.

- **Video:** [Watch `24-continual-and-occasional-usb-backups.mp4` (43.5s, 1570.8 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/24-continual-and-occasional-usb-backups.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/24-continual-and-occasional-usb-backups.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/24-continual-and-occasional-usb-backups.srt)

1. Open **USB Backups (`/usb-backups`)** from the left navigation drawer to inspect the attached external USB 3.x NVMe SSD (`ATTACHED & ONLINE`), carrier capacity, PostgreSQL WAL LSN, and deduplicated Parquet/media pack counts.
2. Click **Sync Incremental Snapshot Now** to capture new sealed Parquet daily packs, retained media/OCR crops, and an encrypted PostgreSQL checkpoint, and click **Download Off-Site Recovery Key (`backup-key.txt`)** for off-site escrow.
3. Under **Backup Mode & Sync Schedule**, choose **Continual Background Sync** (`15 min` default, `0.0 s` portal outage with automatic USB reconnect catch-up) or **Occasional / On-Demand Visit Sync**, and click **Save Mode & Schedule**.
4. Before unplugging the drive for laptop offload (`COPY-TO-ANOTHER-DRIVE.bat` or `./copy-to-another-drive.sh`) or cold-iron recovery (`sudo bash oscar.sh usb-backup restore`), click **Safely Eject USB Drive** and confirm the green **SAFE TO UNPLUG** banner.

<a id="25-pluggable-runtime-extensions-and-pmtiles"></a>
### 25. Swap Pluggable OCR Packs & Air-Gapped Regional .pmtiles Basemaps

Open Runtime Extensions (/extensions) to inspect OSCAR's shipped built-in defaults, hot-swap a Unicode regional OCR plate-rule pack and an offline PMTiles v3 (.pmtiles) regional basemap, render live portal lane markers over regional corridor roads/waterways on Map (/map), and restore shipped defaults.

- **Video:** [Watch `25-pluggable-runtime-extensions-and-pmtiles.mp4` (56s, 2666.6 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/25-pluggable-runtime-extensions-and-pmtiles.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/25-pluggable-runtime-extensions-and-pmtiles.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/25-pluggable-runtime-extensions-and-pmtiles.srt)

1. Open **Runtime Extensions (`/extensions`)** from the left navigation drawer to review the upgrade-safe extension domains (`OCR Models & Engines`, `Offline Maps (.pmtiles)`, `Spectroscopy / Nuclide ID`, `Trusted CA Certificates`, `Adjudication Policy Packs`, `EML Alarm Assessment`, and `Cargo NII (WCO UFF)`).
2. On **OCR Models & Engines**, upload a compliant `plate-rules.json` or ONNX/SPI `.zip` package to activate regional non-Latin or numeric plate rules (`CUSTOM OVERRIDE (UPGRADE-SAFE)`) while inheriting OSCAR's shipped PP-OCRv3 + PARSeq models.
3. Switch to **Offline Maps (`.pmtiles`)**, enter `Regional Port Corridor`, upload a Protomaps **PMTiles v3** regional archive, and open **Map (`/map`)** to view all 50 portal lane markers over `Offline: Regional Port Corridor` via HTTP `206` byte-range serving.
4. Return to **Runtime Extensions (`/extensions`)**, inspect **EML Alarm Assessment** supply-chain verification (SHA-256 allowlist, Ed25519 signature, or custom SPI `.jar`), and click **Reset to Shipped Default** to revert OCR immediately (`SHIPPED DEFAULT ACTIVE`) with zero portal downtime.

<a id="29-lane-webrelay-lights-and-sound"></a>
### 29. Configure & Control Per-Lane Physical RPM Lights & Sound (WebRelay-Quad)

Configure per-lane ControlByWeb WebRelay-Quad HTTP/XML control in Status of Health (/health), inspect live R1-R4 coil telemetry and Code 9999 / Code 9998 suppression counts, fire timed commissioning pulses on Gamma Red + Siren (R3) and Neutron Blue (R4), and open the anytime Guided Walkthrough refresher.

- **Video:** [Watch `29-lane-webrelay-lights-and-sound.mp4` (44.5s, 2787.6 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/29-lane-webrelay-lights-and-sound.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/29-lane-webrelay-lights-and-sound.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/29-lane-webrelay-lights-and-sound.srt)

1. Sign in as an **Administrator**, open **Status of Health (`/health`)**, and click **Lights & Sound** on **Lane01** to open the native `<dialog>` WebRelay-Quad control modal.
2. Enter the lane's ControlByWeb `WebRelay-Quad` IPv4/hostname (`198.51.100.21`), port (`80`), pulse duration (`5 s`), and mode (`AUTO`), click **Test Connection**, and click **Save & Apply to Lane**.
3. Verify `R1=ARMED` and `R2=ARMED` intercept coils in `AUTO` mode, fire timed commissioning pulses on **Gamma Light + Sound (`R3=ACTIVE`)** and **Neutron Blue (`R4=ACTIVE`)**, and click **Silence** to re-arm `R1=ARMED, R2=ARMED`.
4. Close the dialog, verify **WebRelay (AUTO) · Online** on `/health`, and open **Guided Walkthrough** in the top bar anytime for a safe read-only refresher and `:8444` auto-shutdown details.

<a id="30-zero-login-github-system-update"></a>
### 30. Update OSCAR From the GUI & Choose Release Channels (GitHub & Offline .zip)

Open Users & Access -> System Update (/users?tab=update), keep production portals on Production (Stable — Latest) by default or opt into Development (Pre-release) on evaluation nodes, SHA-256-verify releases anonymously with zero GitHub account or token, confirm sibling-directory installation with automatic fail-safe rollback, and stage air-gapped .zip bundles on offline portals.

- **Video:** [Watch `30-zero-login-github-system-update.mp4` (42s, 2080.7 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/30-zero-login-github-system-update.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/30-zero-login-github-system-update.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/30-zero-login-github-system-update.srt)

1. Open **Users & Access -> System Update** (`/users?tab=update`) to verify `Zero GitHub Login Required`, `Host Update Agent: Active`, and the **Release Channel** toggle defaulting to **Production (Stable — Latest)**.
2. Optionally toggle **Development (Pre-release — Opt-in)** on evaluation/staging nodes to discover pre-releases (`v4.0.0-dev.*`) alongside stable releases, or return to **Production (Stable — Latest)** at any time, then click **Check GitHub Releases**.
3. Click **Download & Install** to open the native confirmation `<dialog>` (`Cancel` focused by default), review sibling-directory extraction and automatic fail-safe rollback, and confirm installation.
4. Monitor live host-agent download, SHA-256 verification, container rebuild, and `/healthz` readiness cutover—or upload an air-gapped `oscar-<version>.zip` bundle on offline portals.

<a id="32-custom-widget-dashboards"></a>
### 32. Build, Customize & Share Custom Widget Dashboards

Open Custom Dashboards (/dashboards) to launch starter templates such as Multi-Lane Wallboard, arrange widgets within the <= 4 live-video and <= 6 live-chart guardrails, and export or import validated JSON layouts without altering the 8 canonical routes.

- **Video:** [Watch `32-custom-widget-dashboards.mp4` (37.5s, 3974.2 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/32-custom-widget-dashboards.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/32-custom-widget-dashboards.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/32-custom-widget-dashboards.srt)

1. Open **Custom Dashboards** (`/dashboards`) from the navigation drawer and launch a starter template such as **Multi-Lane Wallboard** or **Alarm & Map Overview**.
2. Inspect live camera streams, real-time radiation waveforms, and lane health strips while all 8 canonical OSCAR routes remain untouched.
3. Click **Edit Layout** and **Add Widget** to verify the per-page `<= 4` live-video (`4/4`) and `<= 6` live-chart (`4/6`) browser stability guardrails.
4. Click **Done** to lock the view-scoped layout and use **Import / Export** to download or restore validated JSON layouts (`<= 512 KiB`).

<a id="33-mobile-radiation-detectors"></a>
### 33. Configure & Monitor Mobile Radiation Detectors (RS-350 Backpack & OSCAR-MIKE Phone)

Provision a Mobile Detector System (RS-350 Backpack or OSCAR-MIKE Phone) on the Mobile Detectors tab in the unified Admin Console (/admin/), track live GPS trails and hotspot popups on Map (/map), and inspect live gamma/neutron counts and 1,024-channel spectra in Lane View (/lane-view). Standalone handheld RIIDs (such as Kromek D5, RadComm Syclone, or IdentiFINDER) upload exported `.n42`/`.xml` files directly into Secondary Inspection.

- **Video:** [Watch `33-mobile-radiation-detectors.mp4` (36s, 1373.6 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/33-mobile-radiation-detectors.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/33-mobile-radiation-detectors.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/33-mobile-radiation-detectors.srt)

1. In the unified **Admin Console** (`/admin/?tab=mobile`), click **Add Mobile Detector** (`PatrolRS350`), select **RS-350 Backpack** (or **OSCAR-MIKE Phone**), enter the detector TCP host and port for backpack units, and click **Save & Apply** + **Start**.
2. Open **Map** (`/map`) to track the live roving walker marker, GPS breadcrumb trail, and spectroscopic alarm popups alongside fixed portal lanes.
3. Click the mobile unit marker to open **Lane View** (`/lane-view`) and inspect the **LIVE** telemetry card, GPS coordinates, real-time gamma/neutron count waveforms, and full-channel energy spectrum.

<a id="34-start-training-sandbox-and-academy"></a>
### 34. Launch the Training Sandbox & Start Your First Guided Academy Lab

First-time operator quick start: open Help (?) on OSCAR, launch the isolated Hands-On Training Sandbox (:8444 or remote tunnel subdomain) with zero impact on live data, open the Training Coach dock, review the 3 core tracks + Specialty Add-Ons (23 labs across 11 languages) and Role Permissions, and practice in Lab 1.2 (Health & Faults) with 1-click injectors, Watch Out tips, and Plain-Language Key Terms.

- **Video:** [Watch `34-start-training-sandbox-and-academy.mp4` (47.5s, 3743.8 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/34-start-training-sandbox-and-academy.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/34-start-training-sandbox-and-academy.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/34-start-training-sandbox-and-academy.srt)

1. Sign in to OSCAR and click **Help (`?`)** in the top navigation bar, then select **Manual & Video Guides** to find the **Hands-On Training Sandbox (`:8444`)** card.
2. Click **Launch Sandbox (`:8444`)** (automatically exposed at `https://<site>-sandbox.<hub>` over remote tunnels; auto-shuts down after 120 minutes with zero production writes), then click **Open Training Sandbox**.
3. Inside the sandbox (amber **TRAINING SANDBOX** banner), click **Training Coach** in the top bar and review the 23-lab 11-language Academy tracks plus **Role Permissions**.
4. Select **Lab 1.2 (Health & Faults)** to jump to Status of Health with 1-click practice fault injectors, expand **Plain-Language Key Terms** and **Watch Out** tips, and practice safely without touching operational records.

<a id="37-predictive-subsystem-health"></a>
### 37. Triage Predictive Subsystem Health, Post-Maintenance Verification & Fleet Matrix

Use OSCAR's 4-tab Status of Health console (/health) to filter Live Lanes, triage plain-language localized Maintenance Issues individually or in bulk, inspect automated 7-day Post-Maintenance Before/After Verification outcome chips and metric deltas, export signed NMT Maintenance Handoff QR/JSON/CSV packages, scan the 14-day Fleet Health Matrix, verify Host Hardware telemetry and all 20 built-in Assessment Rules, and review per-lane 10-year Seasonal & Year-over-Year Stability trends on /lane-view.

- **Video:** [Watch `37-predictive-subsystem-health.mp4` (70s, 5345.8 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/37-predictive-subsystem-health.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/37-predictive-subsystem-health.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/37-predictive-subsystem-health.srt)

1. Open **Status of Health (`/health`)** to inspect the summary posture strip, filter **Live Lanes** with clickable status pills, and jump from any lane's **Maintenance** badge straight to its active issues.
2. In **Maintenance Issues (`?tab=issues`)**, expand a plain-language issue row to review **Post-Maintenance Verification** outcome chips (`Verified Improved`, `Pending`) and **Before vs. After** metric deltas, check rows to bulk **Defer**, **Snooze**, or **Resolve**, or open **Maintenance Handoff (NMT)** to export a signed QR/JSON/CSV worklist.
3. Open **Fleet Matrix (`?tab=fleet`)** to scan 14-day health across all 50 lanes, then switch to **Host, Power & Rules (`?tab=infrastructure`)** to inspect read-only NVMe/thermal/NIC and Linux `/boot` telemetry, **Background Storage Maintenance** (Compaction, Storage Pressure, Retained Media), **Historical Rollup Backfill**, and all **20 built-in Assessment Rules**.
4. Open any lane's **Long-Term Health** panel on `/lane-view` to review **Seasonal & Year-over-Year Stability**—comparing quiet pre-dawn vs. midday solar-peak gamma baselines and Year-over-Year 1 Hz Fano noise stability across up to 10 years of closed monthly summaries.

<a id="38-operator-assessment-and-bulk-oversight"></a>
### 38. Audit Operator Assessment, Bulk Adjudication Guardrails & Oversight Reports

Use OSCAR's administrator-only Operator Oversight console (/national-view?tab=oversight and /users?tab=oversight) to audit per-operator triage latency, dwell times, bulk-adjudication ratios, rapid-burst clusters, Neutron bulk-clearance guardrails, monthly rollup backfill status, and streaming OPERATOR_ASSESSMENT audit reports in PDF, CSV, JSON, and Excel.

- **Video:** [Watch `38-operator-assessment-and-bulk-oversight.mp4` (44s, 2385.1 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/38-operator-assessment-and-bulk-oversight.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/38-operator-assessment-and-bulk-oversight.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/38-operator-assessment-and-bulk-oversight.srt)

1. Open **National (`/national-view`)** and select the administrator **Operator Oversight** tab (`?tab=oversight`, also available under **Users & Access**), then choose an evaluation window (`7d`, `30d`, `90d`, `1y`, or `All Time`).
2. Inspect the top KPI strip and **Per-Operator Scorecard** to audit active, historical, and automated (`EML`) accounts, P50/P90 triage latency, mean dwell time, bulk ratios, and attention flags (`Neutron Bulk Clearance`, `Rapid Burst`, `High Latency`).
3. Scroll to **Recent Bulk & Rapid-Burst Batches** to verify multi-lane bulk justification trails, Neutron bulk confirmation badges, and overlapping fault or weather context tags.
4. Click **Export Report (`/report`)** to launch the streaming **Operator Assessment & Oversight (`OPERATOR_ASSESSMENT`)** report generator and export audit packages in **PDF**, **CSV**, **JSON**, or **Excel (`.xlsx`)**.

<a id="39-multi-year-operational-analytics-and-fleet-benchmarking"></a>
### 39. Analyze Multi-Year Operational Analytics, Uptime SLAs & Cross-Site Fleet Benchmarks

Use OSCAR's Operational Analytics (?tab=analytics) and Fleet Benchmark (?tab=benchmark) tabs in National View (/national-view) to inspect sub-50 ms 10-year traffic and alarm-rate trends, 24×7 shift-staffing heatmaps, per-lane RPM and camera uptime SLAs, privacy-gated offline multi-site reliability aggregation, and live federated site reliability roll-ups.

- **Video:** [Watch `39-multi-year-operational-analytics-and-fleet-benchmarking.mp4` (51.5s, 2939 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/39-multi-year-operational-analytics-and-fleet-benchmarking.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/39-multi-year-operational-analytics-and-fleet-benchmarking.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/39-multi-year-operational-analytics-and-fleet-benchmarking.srt)

1. Open **National (`/national-view`)** and select **Operational Analytics (`?tab=analytics`)**, then switch across `30d`, `90d`, `1y`, `5y`, and `10y` horizons built directly from persisted hourly rollups.
2. Review the four KPI SLA scorecards (`Occupancies & Alarm Rate`, `RPM Uptime SLA`, `Camera Uptime SLA`, `Speed Compliance`), the 120-month **Occupancy & Alarm Rate Trend** chart, the **24×7 Shift-Staffing Heatmap**, and the sortable **Per-Lane Uptime SLA** table.
3. Switch to **Fleet Benchmark (`?tab=benchmark`)** and click **Include This Site's Voluntary Export** or upload peer `oscar-fleet-reliability-*.json` packages to pass the zero-PII **Privacy Redaction Gate**.
4. Compare normalized per-1,000-hour reliability across **Portal Equipment Models**, **Mobile Models & Firmware**, **Climate Bands**, **Pseudonymous Site Comparisons**, and the **Federated Live Site Reliability Roll-Up**.

<a id="40-visual-diagnostic-rule-editor-and-host-admin-console"></a>
### 40. Tune Predictive Maintenance Rules Visually & Run Zero-SSH Host Administration

Use OSCAR's Visual Predictive Maintenance Rule & Threshold Editor (/extensions?tab=diagnostics) to search, toggle, and tune bounded parameters across all 20 built-in diagnostic rules without hand-editing JSON. Then open Status of Health -> Host, Power & Rules (/health?tab=infrastructure) to inspect /boot telemetry, Background Storage Maintenance, Ubuntu OS & Docker Security Patching (or Windows WSL VHDX compaction), redacted System Logs, and recent host-admin task history.

- **Video:** [Watch `40-visual-diagnostic-rule-editor-and-host-admin-console.mp4` (69s, 3480 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/40-visual-diagnostic-rule-editor-and-host-admin-console.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/40-visual-diagnostic-rule-editor-and-host-admin-console.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/40-visual-diagnostic-rule-editor-and-host-admin-console.srt)

1. Open **Runtime Extensions (`/extensions`)** and select **Predictive Maintenance** to inspect all **20 built-in rules** inside the **Visual Predictive Maintenance Rule & Threshold Editor**.
2. Search or filter rules (`All`, `Modified`, `Disabled`), adjust enable toggles or bounded `[min, max]` numeric thresholds with live validation, and click **Save Rules** (or **Reset All to Defaults**) to store an upgrade-safe delta-only pack.
3. Open **Status of Health -> Host, Power & Rules (`/health?tab=infrastructure`)** to inspect **Host Hardware & Storage Health** (Linux `/boot` free space, LTS EOL, pending security updates, or Windows WSL VHDX slack) and the **Background Storage Maintenance** card (`Compaction`, `Storage Pressure`, `Retained Media`).
4. In the **Zero-SSH Host Administration Console**, verify **Connected** zero-`docker.sock` status, expand **Host Readiness, Hardware Telemetry & Redacted Container Logs** to run **Ubuntu OS & Docker Security Patching** (or Windows **Compact WSL Virtual Disk...**) and inspect redacted container logs, then audit **Recent Host-Admin Tasks**.

## Track D — End-to-End Regression & Multi-OS Capacity Scaling

<a id="22-regression-suite-setup-and-certification"></a>
### 22. Install, Configure & Run the End-to-End OSCAR Regression Suite

Install ORNL/oscar-regression, run all 530 offline unit tests, configure .env capability gates and 4-layer safety interlocks, execute smoke, full, release, restore-drill, and ui-endurance profiles across all 37 functional scenarios, and inspect summary.md and CSV evidence.

- **Video:** [Watch `22-regression-suite-setup-and-certification.mp4` (42.5s, 1748.3 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/22-regression-suite-setup-and-certification.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/22-regression-suite-setup-and-certification.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/22-regression-suite-setup-and-certification.srt)

1. Clone [`ORNL/oscar-regression`](https://github.com/ORNL/oscar-regression), run `npm ci` and `npm run install:browser`, and verify TypeScript compilation and all 530 offline unit tests with `npm run check && npm test`.
2. Copy `.env.example` to `.env` (`chmod 600 .env`), set target, emulator, `RPM_LANE_MAPPING_ACK`, and `DISPOSABLE-STORAGE` safety interlocks, and run `./scripts/rebind-active-release.sh --apply --build-label <label>` after clean-directory upgrades.
3. Execute `npm run test:smoke` (`13` read-only scenarios), `npm run test:full` (`23` scenarios including faults, alarms, Vehicle OCR, EML, Cargo UFF, Sandbox, WebRelay, and `PARQUET_PRIMARY` retirement), `npm run test:restore-drill`, or `./scripts/run-ui-endurance.sh`.
4. Review `results/<UTC-timestamp>-<runner>/summary.md`, `functional-results.csv`, `performance.csv`, `storage-performance.csv`, `errors.csv`, and `evidence/` screenshots (`exit 0` requires `0` incorrect checks).

<a id="23-windows-wsl2-host-readiness-and-ocr-scaling"></a>
### 23. Prepare Windows 11 WSL 2 Hosts, Run GUI Maintenance & Right-Size 100% OCR

Prepare unattended 24/7 Windows 11 hosts with native OSCAR-Linux WSL 2 (zero Docker Desktop), run guided maintenance and queued upgrades through the dedicated-admin OSCAR Maintenance Utility (with multi-admin S4U Broker support), and size 100% Container & License Plate OCR cleanly (1–8 lanes on Windows WSL 2 vs. 25–50 lanes on Ubuntu Server bare-metal).

- **Video:** [Watch `23-windows-wsl2-host-readiness-and-ocr-scaling.mp4` (53s, 6057.2 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/23-windows-wsl2-host-readiness-and-ocr-scaling.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/23-windows-wsl2-host-readiness-and-ocr-scaling.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/23-windows-wsl2-host-readiness-and-ocr-scaling.srt)

1. On Windows 11 x86-64 (Administrator PowerShell 5.1), run `.\oscar.bat host-check`, `.\oscar.bat prepare-host`, and `.\oscar.bat migrate-wsl` to provision dedicated non-sparse `OSCAR-Linux` WSL 2 with native Docker Engine (no Docker Desktop) and connect outbound TLS `443` via `.\oscar-remote-access.ps1 configure`.
2. Launch **OSCAR Maintenance Utility** from the All-Users Start Menu (UAC elevation) or `.\oscar.bat maintenance-gui` to patch the `OSCAR-Linux` guest OS, perform controlled restarts, compact the VHDX safely, run offline bundle upgrades with `WAITING_FOR_BACKUP` queuing, or export Support Bundles (including multi-admin `S4U` Broker execution via `OSCAR-Maintenance-Worker`).
3. When enabling `100%` per-lane Container & License Plate OCR (`ocrConfig.enabled = true`), size Windows 11 WSL 2 deployments to `1–8` lanes (`6` lanes validated) for smooth `200 ms` (`5 Hz`) radiation plots, and deploy `25–50` OCR lanes on Ubuntu Server 24.04/26.04 LTS bare-metal.
4. Verify smooth `5 Hz` Gamma and Neutron waveforms alongside live `1080p` camera video on a right-sized lane.

<a id="26-ubuntu-hotel-staging-and-airgapped-cutover"></a>
### 26. Stage Ubuntu 24.04 Off-Site & Cut Over to Air-Gapped Portal Subnets

Unpack the self-contained Ubuntu 24.04 offline bundle on hotel/office Wi-Fi, identify physical NICs by carrier blink, pre-stage the portal's static Netplan YAML without dropping SSH, expand Ubuntu LVM root storage and initialize OSCAR 4.5.23 offline, then cut over on-site and discover RPMs and RTSP cameras.

- **Video:** [Watch `26-ubuntu-hotel-staging-and-airgapped-cutover.mp4` (33.5s, 1007.3 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/26-ubuntu-hotel-staging-and-airgapped-cutover.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/26-ubuntu-hotel-staging-and-airgapped-cutover.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/26-ubuntu-hotel-staging-and-airgapped-cutover.srt)

1. Off-site (hotel or staging bench), extract `oscar-4.5.23-ubuntu-x86_64-offline-full.zip`, verify bundle checksums (`sudo bash verify-bundle.sh`), and run `sudo bash oscar.sh identify-nics --watch` while plugging a patch cord into the target NIC to confirm its Linux interface name (`enp2s0`).
2. Stage the portal's static IPv4 configuration safely without touching active Wi-Fi/SSH via `sudo bash oscar.sh stage-site-network --interface enp2s0 --ip 198.51.100.10/24 --gateway 198.51.100.1`.
3. Run `sudo bash oscar.sh prepare-host --offline --expand-lvm` to expand Ubuntu Server's default `100 GiB` LVM logical volume across the full NVMe disk and install offline `.deb` packages, then run `sudo bash oscar.sh init --offline` to load air-gapped container images and initialize credentials.
4. On-site inside the air-gapped portal rack, apply the pre-staged static subnet with `sudo bash oscar.sh apply-site-network` and scan the sensor LAN with `sudo bash oscar.sh discover-devices --interface enp2s0` to verify Rapiscan RPM (`10001–10050`) and RTSP camera (`554`/`8554`) endpoints.

<a id="27-cargo-uff-smb-and-xray-inspection"></a>
### 27. Connect Cargo NII (WCO UFF 2.0 & 3.0.0) SMB Shares & Inspect 16-Bit X-Rays

Enable an optional SMBv2/SMBv3 Cargo Non-Intrusive Inspection share in Runtime Extensions, browse scanner packages with 1-character fuzzy ISO 6346 OCR correlation in Event Details, inspect progressive 16-bit dual-energy HEMD radiographs aligned with the RPM gamma/neutron waveform, and stage a .uffref.json adjudication pointer.

- **Video:** [Watch `27-cargo-uff-smb-and-xray-inspection.mp4` (55s, 3599.7 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/27-cargo-uff-smb-and-xray-inspection.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/27-cargo-uff-smb-and-xray-inspection.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/27-cargo-uff-smb-and-xray-inspection.srt)

1. Open **Runtime Extensions** (`/extensions`), select **Cargo NII (WCO UFF)**, configure the read-only SMBv2/SMBv3 share (`\\nas.port.local\oscar-uff`), click **TEST CONNECTION**, and click **SAVE & INDEX** to index `160` `.uff` packages in place.
2. In **Event Details** (`/event-details`), click **Browse Cargo UFF** to search by ISO 6346 container ID (`EGHU3972694`, including **OCR ±1** 1-character fuzzy matching), scanner ID, customs HS code, or UFF UUID.
3. Click **Inspect 16-Bit X-Ray** to view full 16-bit Window/Level, **HEMD (`Z_eff`)** material coloration, **High-Z** `<Annotation>` bounding boxes, and the synchronized RPM Gamma/Neutron waveform alignment strip.
4. Click **Link to Adjudication** to stage a lightweight `.uffref.json` NAS pointer, manifest PDF, and embedded ANSI N42.42 spectrum in **Evidence Collection** without copying multi-megabyte `.uff` archives.

<a id="28-hands-on-training-sandbox"></a>
### 28. Master OSCAR in the 23-Lab Guided Academy & Isolated Training Sandbox

Launch the isolated ephemeral Training Sandbox (:8444) with zero production database or Parquet writes, explore the holistic 23-lab 11-language Guided Academy with role permissions, native progress bar, Common Pitfalls, and expandable Plain-Language Key Terms, inject live NORM Code 9999 until Lab 1.5 turns Auto-Verified, inspect the native Split-Pane Admin Console (/admin/) and Release Channels lab, and export a watermarked PDF Training Completion Record.

- **Video:** [Watch `28-hands-on-training-sandbox.mp4` (100.6s, 4151.4 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/28-hands-on-training-sandbox.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/28-hands-on-training-sandbox.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/28-hands-on-training-sandbox.srt)

1. Start the isolated sandbox (`sudo bash oscar.sh sandbox start` or `Help (?) -> Launch Hands-On Training Sandbox`), open `:8444`, and confirm the **TRAINING SANDBOX** badge plus the 23-lab **Guided Academy** dock with Role Permissions scope, native progress bar, Common Pitfalls, and Plain-Language Key Terms.
2. Select **Track 1 — Operator (`Lab 1.5`)** on `/event-log`, expand **Key Terms**, click **Inject Distributed NORM (Code 9999)**, and wait for the live loopback Rapiscan + EML pipeline to turn **Lab 1.5** green **`Auto-Verified`**.
3. Switch to **Track 3 — Administrator**, click **Open Split-Pane Admin Console**, and inspect **OSCAR Service** inside `/admin/` beside the Guided Coach.
4. Review **Release Channels, Continual Upgrades & 10-Year Storage**, enter the trainee name to download a watermarked 1-page PDF **Training Completion Record**, and run `oscar.sh sandbox stop` when finished to flush disposable sandbox volumes.

<a id="31-bare-metal-autoinstall-usb-creator"></a>
### 31. Build an Air-Gapped Ubuntu 24.04 / 26.04 LTS Autoinstall USB Drive (11-Language Guided Installer + Optional Wi-Fi)

Use the native 11-language **OSCAR Installer & Imager** (`.exe` / `.dmg` / `.deb` / `.AppImage`, or `oscar-ctl image`) on Windows 11, macOS, or Ubuntu to automatically download and Ed25519 + SHA-256 verify Ubuntu 26.04/24.04 LTS and OSCAR 4.5.23 (or use pre-staged local files offline), optionally pre-stage WPA2/WPA3 Wi-Fi for headless bench staging, write a protected 16+ GB UEFI Secure-Boot USB drive, and open the offline 11-language Interactive Handover Guide.

- **Video:** [Watch `31-bare-metal-autoinstall-usb-creator.mp4` (57.1s, 1740.9 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/31-bare-metal-autoinstall-usb-creator.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/31-bare-metal-autoinstall-usb-creator.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/31-bare-metal-autoinstall-usb-creator.srt)

1. Download the native **OSCAR Installer & Imager** (`.exe` / `.dmg` / `.deb` / `.AppImage`) from GitHub Releases, launch it, switch among 11 languages, and pick **Dedicated Server USB**, **Standalone Desktop Workstation USB**, or **Install OSCAR on This Computer**.
2. On Step 2 (**Get Files**), let the installer automatically download and Ed25519 + SHA-256 verify Ubuntu 26.04/24.04 LTS and OSCAR 4.5.23—or expand **Use local files instead (Offline / Air-Gapped / Custom)** for strictly offline staging.
3. On Step 3 (**Site Settings**), enter hostname, target language, keyboard, and hashed Linux/OSCAR credentials, and optionally expand **Site Configuration Kit** to pre-stage WPA2/WPA3 Wi-Fi (`SSID`, security mode, passphrase, regulatory country code) for headless bench staging.
4. On Step 4 (**Build & Verify**), review **BIOS & Boot Keys**, confirm your settings and protected 16+ GB removable USB drive (internal OS and `OSCAR_BACKUP` disks remain hidden), build the USB, and open the offline 11-language Interactive Handover Guide.

## Track A — Deployment & Lifecycle (CLI)

<a id="35-federation-hub-setup-site-connect-and-patching"></a>
### 35. Deploy, Connect & Manage the Zero-Trust Federation Hub

Initialize the self-hosted 7-container Docker Compose Zero-Trust Hub (Headscale + Caddy + Authentik + Hub Control Center), enroll an OSCAR site (with optional --enable-mobile-ingest for cellular phones), manage sites and 2-step Passkey invites in the Hub browser UI, run breaking-change-safe updates and atomic backups, and verify OSCAR Zero-Click SSO.

- **Video:** [Watch `35-federation-hub-setup-site-connect-and-patching.mp4` (66.5s, 2393.1 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/35-federation-hub-setup-site-connect-and-patching.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/35-federation-hub-setup-site-connect-and-patching.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/35-federation-hub-setup-site-connect-and-patching.srt)

1. Bootstrap the 7-container Hub once with `sudo ./oscar-hub.sh init --domain hub.example.org` and enroll each OSCAR site with `oscar.sh remote-access enable` (plus optional `--enable-mobile-ingest` for cellular OSCAR-MIKE phones).
2. Open the authenticated **Hub Control Center (`https://hub.example.org/`)** under **Sites & Tunnels** to monitor live WireGuard status, register new sites, or reveal Zero-Click SSO setup values.
3. Open **Users & Invites**, click **+ Invite User / Tester**, pick their OSCAR role, and copy or send the ready-to-send **2-step Passkey + Video #34 onboarding email**.
4. Open **Updates & Backups** to verify 7-container stack health, apply ORNL-tested security releases protected by the **Breaking-Change Guard & automatic rollback**, or download/restore atomic Hub backups — all reachable in 1 click from OSCAR `/users`.

<a id="36-ups-monitoring-and-controlled-shutdown"></a>
### 36. Configure Native UPS Monitoring, Power-Loss Alerts & Graceful Controlled Shutdown

Enable OSCAR's native host UPS monitor (NUT, apcupsd, USB HID sysfs, or Windows Win32_Battery) with read-only container telemetry, dry-run the PostgreSQL CHECKPOINT-protected ordered shutdown sequence, and verify live /health and global power-loss alert banners across OSCAR Viewer.

- **Video:** [Watch `36-ups-monitoring-and-controlled-shutdown.mp4` (57.5s, 2216.5 KiB)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/36-ups-monitoring-and-controlled-shutdown.mp4) · [WebVTT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/36-ups-monitoring-and-controlled-shutdown.vtt) · [SRT Captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/36-ups-monitoring-and-controlled-shutdown.srt)

1. Configure host UPS protection with `sudo bash oscar.sh ups configure --driver auto --min-battery-pct 20 --min-runtime-seconds 300` (or `oscar.bat ups configure` on Windows) and verify the ordered drain plan via `oscar.sh ups shutdown --dry-run`.
2. Open **Status of Health -> Host & Power (`/health?tab=infrastructure`)** to verify live read-only UPS telemetry (`ONLINE`, battery charge %, estimated runtime, and load %) and expand **UPS details & shutdown policy**.
3. During a utility outage (`ON_BATTERY`), OSCAR raises a compact single-row power-loss warning banner across every Viewer page while updating battery charge and runtime live.
4. When battery reaches the threshold (`LOW_BATTERY` / `SHUTTING_DOWN`), OSCAR escalates to a critical shutdown banner, stops `gateway` and `oscar`, flushes PostgreSQL with `CHECKPOINT;`, stops `postgres`, and syncs disks cleanly.
