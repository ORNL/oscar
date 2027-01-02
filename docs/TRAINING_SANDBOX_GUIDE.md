# OSCAR 4.6.10 Guided Walkthrough Refresher (`:443`) & Ephemeral Hands-On Training Sandbox (`oscar-sandbox` `:8444`)

OSCAR 4.6.10 provides two complementary, built-in training and refresher experiences for gatehouse operators, shift supervisors, and system administrators:

1. **Anytime Live Console Guided Walkthrough (`:443` — Read-Only Refresher Mode):** Click **Guided Walkthrough** (*graduation-cap icon* in the top navigation bar, or inside **Help (`?`)** — *circled question-mark icon* — `-> Manual & Video Guides`) at any time during a live shift to open the side-by-side coach (`READ-ONLY REFRESHER` badge). Designed as a complete, self-contained learning path, users can browse all **23 role-based labs** organized into **3 Core Role Tracks** (`Operator Core`, `Supervisor Core`, `Admin Core`) plus **Optional Specialty Modules** — 100% localized across all **11 full-tier languages** (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`, including full RTL Arabic and Urdu and native Typst PDF manuals) with per-lab **Plain-Language Key Terms** glossaries, **Watch Out / Common Pitfalls** callouts, role permission summaries, and track progress bars — watch offline `1080p` 11-language captioned video guides (`#01`–`#44`, with multi-video switcher chips), view annotated `1920×1080` reference screenshots, navigate to pages, and highlight controls with **zero** simulated alarm injections, **zero** `/stage-track` server mutations, and **zero** background polling when closed.
2. **Isolated Ephemeral Hands-On Practice Sandbox (`oscar-sandbox` on `:8444`):** Launch a completely isolated disposable practice stack (`1-click` from inside **Guided Walkthrough** or **Help (`?`)** when `enable-ui-bridge` is active on Ubuntu, or via `oscar.sh` / `oscar.bat sandbox start`) to inject simulated radiation alarms, Blind Mystery Alarm Triage drills, UPS battery-loss drills, 24-hour Supervisor Health diagnostic alerts, and detector faults, upload practice `.n42` / `.uff` / `.csv` / `.pmtiles` / `sample-organization-sop.json` files, and practice **Native Split-Pane Admin Console (`/admin/`)** edits with 100% zero impact on live PostgreSQL, Parquet archives, `config.json`, or physical RPM relays.

---

## 1. Zero-Contamination Architectural Guarantee & What Users Need to Know When Launching

A core requirement of radiation portal operations is that training data, practice faults, test users, and simulated alarms **never** mix with evidentiary operational records or cold-tier Parquet archives. Both the **Guided Walkthrough** and **Help (`?`)** launcher clearly explain the exact rules and automatic shutdown behavior before and during every session:

### What Every User Sees & Should Know Before Launching `:8444`

- **Live Console (`:443`) vs. Practice Sandbox (`:8444`):**
  - Inside **Guided Walkthrough** on `:443` (`READ-ONLY REFRESHER`), reading steps, playing videos, and highlighting controls is 100% read-only; however, clicking actual operational controls on the underlying `:443` page acts on the live site.
  - Inside `:8444` (`TRAINING SANDBOX`), every lane (`DemoLane01` / `DemoLane02`), Rapiscan stream, camera feed, database table, and configuration file is disposable — you can freely inject alarms, test faults, trigger simulated UPS power-loss banners, and edit lanes in `/admin/` without affecting the live portal.
- **Automatic 2-Hour Shutdown, 1-Click `+2h` Extension (8h Max), Session-Keyed Progress Persistence & Complete Data Wipe (`120 min` Default TTL):**
  - Once launched, `:8444` **automatically shuts down 120 minutes (2 hours) later** (configurable via `--ttl-minutes` / `-TtlMinutes` on CLI) so practice containers can never consume server memory overnight. Any authenticated trainee (`Viewer`, `Operator`, or `Administrator`) can click **Extend +2h** directly inside the `:8444` Training Coach countdown banner (or from `:443` `Help (?)` / `Guided Walkthrough`, or via `sudo bash oscar.sh sandbox extend --minutes 120` / `.\oscar.bat sandbox extend -Minutes 120`) to add `+2` hours in place without restarting or losing practice progress, bounded to a hard **8-hour (`480 min`)** ceiling from the current time.
  - Progress survives accidental browser tab closures or reloads within the same active sandbox session (keyed to the session's `startedEpochSeconds` + owner, automatically cleared on every fresh boot) and can be exported/imported anytime as a portable JSON progress file.
  - When the timer reaches `0` (or an Administrator clicks **Stop & Flush** / **Reset**), `docker compose down -v --remove-orphans` **permanently erases all `:8444` practice alarms, uploads, users, and lane edits in `< 2 s`** (`"storageMode": "PARQUET_PRIMARY"` with `"enabled": false` — `0` `.parquet` files written, `0` `osg_*` staging partitions, and `0` legacy GIN indexes). **Download your Tamper-Evident Completion Record PDF (with 64-hex SHA-256 verification digest) or 1-click Localized Print Certificate before the timer expires.**
- **Sign-In Credentials, Remote Zero-Trust Subdomain (`<site>-sandbox.<hub>`) + Let's Encrypt & Shared Passkeys, and Export Watermarks:**
  - **Over Remote Zero-Trust Access (`https://<site>.<hub>`):** Clicking **Open Practice Sandbox** opens **`https://<site>-sandbox.<hub>`** over standard HTTPS `:443` using the Hub's public **Let's Encrypt TLS certificate** (zero self-signed browser prompts and zero inbound `:8444` firewall ports), **shared parent-domain WebAuthn Passkeys (`rpId = <hub>`)**, Authentik OIDC SSO, Verified Tunnel SSO, and all operational local user accounts seeded one-way at startup.
  - **On Direct LAN / Tailscale / VPN (`https://<oscar-host>`):** Clicking **Open Practice Sandbox (`:8444`)** opens **`https://<oscar-host>:8444`** directly in a new browser tab (both access paths work simultaneously).
  - Sign in with **your existing OSCAR username/password, OIDC SSO, or WebAuthn Passkey** (`oscar-sandbox` performs a one-way read-only seed on startup; changes inside the sandbox never write back to `:443`).
  - Every `PDF`, `CSV`, `JSON`, `XLSX`, and `QR` file exported from the sandbox is stamped **`TRAINING SANDBOX — NON-OPERATIONAL`**.
- **Safe Multi-User Role Rules (`Start` vs. `Stop`/`Reset`) & Shared-Session Presence Awareness:**
  - Operational OSCAR servers keep `:8444` single-instance by default so live radiation monitoring is never starved of RAM or CPU.
  - Any signed-in user (`Viewer`, `Operator`, or `Administrator`) can view `:8444` status, see remaining TTL, and launch the sandbox when stopped. Launching while `:8444` is already active joins the shared session without resetting another trainee's work. Only **Administrators** can trigger early **Stop & Flush** or **Reset**.
  - For classroom cohorts or remote Federation Hub onboarding where every trainee needs an isolated private sandbox with dynamic resource gating and a FIFO full-seat waiting room, use the opt-in multi-tenant launcher documented in the [OSCAR Academy Multi-Tenant Onboarding Guide](OSCAR_ACADEMY_GUIDE.md).

| Dimension | Operational OSCAR (`compose.yaml`, `:443`) | Ephemeral Training Sandbox (`compose.sandbox.yaml`, `:8444`) |
| :--- | :--- | :--- |
| **Docker Compose Project** | `oscar` | `oscar-sandbox` |
| **Container Images** | `oscar:4.6.10`, `oscar-postgis:4.6.10`, `nginx-unprivileged:1.30.8-alpine` | Reuses the exact already-installed `4.6.6` images (`0 B` extra image download) |
| **PostgreSQL Volume** | `oscar_postgres_data:/var/lib/postgresql` (persistent PG 19 native versioned `PGDATA=/var/lib/postgresql/19/docker`, checksummed, `0` anonymous volumes) | `oscar_sandbox_pg:/var/lib/postgresql` (disposable PG 19 native versioned `PGDATA`, non-fsync ephemeral tuning, `0` anonymous volumes, wiped on `stop`/`reset`/TTL) |
| **Application State Volume** | `oscar_oscar_state` (persistent `config.json`, Passkeys, journals) | `oscar_sandbox_state` (disposable, wiped on `stop`/`reset`/TTL) |
| **Parquet Cold Archive** | Host bind-mount `OSCAR_ARCHIVE_DIR` (`"storageMode": "PARQUET_PRIMARY"`, `"enabled": true`) | **Zero host bind-mounts**; `tmpfs` `/var/lib/oscar/archive` + `"storageMode": "PARQUET_PRIMARY"` with `"enabled": false` (`0` `.parquet` files, `0` `osg_*` partitions, `0` legacy GIN indexes) |
| **Export Watermarking** | Clean operational exports | All sandbox PDF, CSV, JSON, XLSX, and QR exports stamped with `TRAINING SANDBOX — NON-OPERATIONAL` |
| **Production Overhead When Stopped** | Normal operation + optional 0-polling **Guided Walkthrough** (lazy-loaded training pack) | **`0` threads, `0` open sockets, and `0` sandbox containers/volumes** |
| **Host RAM & PostgreSQL 19 Tuning** | Full host allocation (`shared_buffers=512MB`, `work_mem=32MB`, `io_method=worker`, `wal_compression=lz4`) | Preflight check + bounded JDK 25 JVM (`-XX:+UseCompactObjectHeaders`, `OSCAR_MEDIAMTX_ENABLED=false`, `MALLOC_ARENA_MAX=2`) & disposable PG 19 (`shared_buffers=48MB`, `work_mem=4MB`, `fsync=off`, `synchronous_commit=off`, `wal_compression=lz4`) |
| **Automatic Idle Cleanup** | Runs `24/7` (`restart: unless-stopped`) | Automatic TTL shutdown timer (default `120 minutes`) + `< 2 s` `down -v --remove-orphans` wipe |

---

## 2. Launching, Resetting & Stopping the Sandbox

### 2.1 Ubuntu Server 24.04 & 26.04 LTS CLI

From the extracted OSCAR 4.6.10 release directory:

```bash
# Launch the isolated sandbox on HTTPS port 8444 (default 120-minute auto-expiry TTL)
sudo bash oscar.sh sandbox start

# Optional flags: custom port, custom TTL, or starting directly in Supervisor / Administrator / Specialty track
sudo bash oscar.sh sandbox start --port 8444 --ttl-minutes 120 --track operator

# Check sandbox container status and remaining TTL
sudo bash oscar.sh sandbox status

# Extend an active sandbox session by +120 minutes in place (capped at 8h from now)
sudo bash oscar.sh sandbox extend --minutes 120

# Reset all sandbox volumes back to a clean slate in seconds
sudo bash oscar.sh sandbox reset --track administrator

# Stop the sandbox and flush 100% of ephemeral volumes and runtime secrets
sudo bash oscar.sh sandbox stop
```

### 2.2 Windows 11 + Docker Desktop (WSL 2) CLI

From an Administrator PowerShell or Command Prompt in the OSCAR 4.6.10 release directory:

```powershell
# Launch the isolated sandbox on HTTPS port 8444
.\oscar.bat sandbox start

# Optional parameters
.\oscar.bat sandbox start -Port 8444 -TtlMinutes 120 -Track operator

# Inspect status or stop and flush all practice volumes
.\oscar.bat sandbox status
.\oscar.bat sandbox stop
```

### 2.3 Sign-In Convenience & Built-In 1-Click Browser Launch (`Guided Walkthrough` & `Help (?)`)

- **Seamless Existing Credentials & HSTS-Safe TLS:** When launched on an initialized OSCAR host, `oscar-sandbox` mounts the deployment's trusted TLS certificate and key (`tls/server.crt` + `tls/server.key`) **read-only directly into the unprivileged `sandbox-gateway` Nginx container** (never copying `tls/server.key` into `/run/oscar-sandbox` or `%ProgramData%\OSCAR\sandbox-runtime` and never exposing it to `sandbox-oscar` or `sandbox-postgres`, falling back to an ephemeral self-signed keypair only when no host deployment TLS exists) and performs a **one-way read-only seed** of the user identity store (`.moduledata/oscar-identity.json`) into `oscar_sandbox_state`. Administrators and operators open `https://<oscar-host>:8444` with zero HSTS browser lockout and sign in using their **existing username, password, or offline WebAuthn Passkey** — while any changes inside `:8444` never touch production `oscar_oscar_state`.
- **Out-of-the-Box 1-Click Browser Launcher in `Guided Walkthrough` & `Help (?)`:** Standard `oscar init`, `start`, `restart`, and `upgrade` runs automatically install and enable the lightweight host queue watcher on both **Ubuntu Server 24.04 & 26.04 LTS** (`oscar-sandbox-agent.path` + `oscar-sandbox-agent.timer`) and **Windows 11** (`OSCAR-SandboxAgent` Scheduled Task) with zero `docker.sock` exposure inside the `oscar` container. Clicking **Guided Walkthrough** in the top bar or **Help (`?`) -> Manual & Video Guides** displays live `:8444` status, auto-shutdown countdown, and a **1-click `Launch Practice Sandbox (:8444)`** button available to any signed-in user (idempotent if already running), while early **Stop** and **Reset** remain Administrator-only.

![Hands-On Training Sandbox Coach and Operator Lab](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/51-training-sandbox-coach-and-operator-lab.png)

---

## 3. Built-In Loopback Micro-Emulator, Interactive Drills & Practice Sample Files

When `OSCAR_SANDBOX_MODE=true`, `TrainingSandboxManager` starts a zero-hardware loopback micro-emulator bound strictly to `127.0.0.1` inside the sandbox container:

1. **Wire-Exact Rapiscan ASCII RPM Loopback Servers (`127.0.0.1:10099` & `127.0.0.1:10100`):**
   - Publishes daily setup parameters (`SG1`–`SG3`, `SN1`–`SN2`, `TC`) and continuous 1 Hz background counts (`GB`, `NB`) so `RapiscanSensor` reports healthy `Online` SOH and realistic `NSIGMA` thresholds.
   - Supports instant 1-click scenario injection from the **Training Coach**:
     - `clean_pass`: Normal non-alarm vehicle occupancy (`GS` + `NS` + `SP` + `GX`).
     - `gamma_alarm`: Localized asymmetric point-source gamma spike (`GA`) requiring human operator adjudication.
     - `medical_alarm`: Broad-profile low-energy medical isotope gamma transit (`Tc-99m` / `I-131`).
     - `neutron_alarm`: Elevated neutron count (`NA`) — demonstrates that Neutron triggers **never** auto-release.
     - `gamma_neutron_alarm`: Combined `GA` + `NA` high-priority alarm.
     - `norm_eml`: Spatially uniform 4-panel distributed cargo profile evaluated by `SandboxEmlTrainingAlgorithm` as `RELEASE` -> automatic **`Code 9999: EML Non-Threat`** disposition.
     - `extended_occupancy`: Holds a gamma-only occupancy past the sandbox extended-occupancy threshold (`8 s` accelerated threshold inside sandbox mode) to trigger live **`Fault - Extended Occupancy`** followed by **`Code 9998: Extended Occupancy Gamma Alarm`** auto-adjudication on exit.
     - `mystery_triage` (**Track 1 Blind Mystery Alarm Triage Drill**): Injects a randomized unseen scenario (`gamma_alarm`, `medical_alarm`, `norm_eml`, or `neutron_alarm`), hides the scenario identity while the trainee inspects counts/frames, and grades the learner's chosen Disposition Code & Secondary Inspection status against Org SOP via `POST /sensorhub/oscar/sandbox/mystery-grade` (zero LMS database).
     - `fault_gamma_high` / `fault_tamper` / `clear_faults` / `stage_webrelay_demo`: Live `GH` and `TT`/`TC` state-of-health transitions and 1-click loopback `WebRelay-Quad` staging on **Status of Health (`/health`)**.
     - `seed_health_demo` (**Lab 2.4 Live Predictive Health Drill**): Seeds deterministic 24-hour sandbox-only health rollups on `DemoLane01`/`DemoLane02` triggering genuine `DIAG-GAMMA-ALIGNMENT`, `DIAG-GAMMA-HIGH-REPEAT`, and `DIAG-CAM-OPTICS-OCR` maintenance issues in `/health?tab=issues` for hands-on Bulk Maintenance Triage and NMT Handoff (`OSCAR-MH:1:` / `OSCAR-SR:1:`).
     - `ups_on_battery` / `ups_low_battery` / `ups_restore` (**Lab S.9 Live UPS Power-Loss Drill**): Drives strictly sandbox-only in-memory UPS telemetry into `UpsStatusInspector` / `/ups-status` so trainees experience the live global UPS Power-Loss alert banner and `/health?tab=infrastructure` controlled-shutdown countdown with zero host `/run/oscar-ups` mutation (100% inert when `sandboxMode=false`).
2. **Loopback ControlByWeb® `WebRelay-Quad` HTTP/XML Servers (`127.0.0.1:10180` Primary & `127.0.0.1:10181` Ancillary):**
   - Pure-Java `SandboxWebRelayLoopbackServer` serves `/stateFull.xml` and `/state.xml` with live `relay1State..relay4State=0|1|2` (`2` = hardware-timed pulse), enabling hands-on `AUTO` / `MUTED` / `PASS_THROUGH` and beacon/siren verification with zero physical hardware.
3. **Loopback RTSP Moving-Truck Container Camera (`rtsp://127.0.0.1:8554/tutorial-cam` & `/tutorial-cam-2`):**
   - Uses deterministic `CC0-1.0` `1280×720` (`15 fps`, `0.33 s` GOP) `H.264` gatehouse tractor-trailer drive-through clips (`SCFU8572724` / `SWT03` on `DemoLane01` and `RSTU2402941` / `M50M1` on `DemoLane02`, Modulo-11 valid ISO 6346 container stencils) served via loopback `mediamtx 1.12.2` (`OSCAR_SANDBOX_CLIP_CACHE_DIR` optional `:ro` shared clip cache in Academy mode and persistent seek-rewind streaming for minimal CPU overhead).
   - Synchronizes each occupancy injection with a full end-to-end lane transit at `1.0×` real-time RTP timestamps, exercising live HLS playback, progressive 5-JPEG alarm frame extraction (`frame-01.jpg`–`frame-05.jpg`), and asynchronous ONNX Container & License Plate OCR (`vehicleOcr`, with lazy-loaded PARSeq fallback).
4. **Loopback RS-350 Backpack Walker Simulator (`127.0.0.1:10110`):**
   - Streams deterministic 1 Hz `STX (0x02) .. ETX (0x03)` framed ANSI N42.42-2011 XML telemetry bound strictly to `127.0.0.1:10110` (emitting zero CPU load when no mobile client is connected), including 1,024-channel gamma spectra, neutron counts, dose rate, synthetic waypoint GPS coordinates, and `1/r²` `Cs-137` / `Co-60` hotspot `<RadAlarm>` excursions.
5. **Downloadable Practice Sample Files (`/sensorhub/oscar/sandbox/samples/*`):**
   - `tutorial-1-lane.csv`: Valid `SpreadsheetParser` V1 CSV pre-targeted at `127.0.0.1:10099` and `127.0.0.1:8554/tutorial-cam` (`archiveEnabled = false`).
   - `sample-cs137-co60.n42`: Synthetic ANSI N42.42 secondary-inspection gamma spectrum (`Cs-137` 662 keV + `Co-60` 1173/1332 keV).
   - `sample-cargo-uff3.uff`: `CC0-1.0` WCO `UFF 3.0.0` tractor-trailer truck NII package (`dfb985c4-eb26-41ab-938b-ad2a1f5966d4`, matching `SCFU8572724` / `SWT03`) containing a `2048×600` Deflate-compressed 16-bit `uint16` Beer-Lambert truck radiograph, 8-bit palettized **HEMD** effective-Z overlay (`Organic`, `Intermediate`, `Inorganic`, `High-Z Shielding`), Bill of Lading Trade Manifest `.pdf`, customs declaration, normalized High-Z bounding-box annotation (`94%`), matching optical camera crops, and embedded `.n42` spectrum (deferred to background seeding and indexed at `/var/lib/oscar/sandbox-tutorial/uff-share` alongside `RSTU2402941` NORM and `SCFU8S72724` 1-character fuzzy OCR packages).
   - `sample-regional-map.pmtiles`: Compact Protomaps PMTiles v3 regional archive for testing air-gapped `/map` basemaps in **Runtime Extensions (`/extensions`)**.
   - `sample-policy-pack.json`: Agency Disposition Policy Pack (`Code 101` & `Code 102`).
   - `sample-organization-sop.json`: Sample Organization SOP & Training Flow JSON pack for practicing `/extensions?tab=sop` customization (`adm-4`).

---

## 4. Multi-Modal Guided Academy Curriculum (3 Core Tracks + Optional Specialty · 23 Labs · 11 Languages)

Inside `:8444`, Multi-Tenant OSCAR Academy (`:8445` / Hub), and Read-Only Refresher Mode via **Guided Walkthrough** on `:443`, the collapsible **Training Coach** dock supports all **`11` full-tier languages** (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`, with full RTL layout for `ar` and `ur` and lazy-loaded training packs keeping initial console routes lean). It opens with a **30-second Welcome Primer** and organizes its **23 guided labs** into **3 Core Role Tracks** (**Operator Core**, **Supervisor Core**, **Admin Core**) plus **Optional Specialty Modules** (`specialty`):

1. **Do & Troubleshoot:** Numbered step-by-step actions paired with 1-click **Inject Practice Event**, **Download Practice File**, **Copy Endpoint**, **Highlight Control on Screen**, **Split-Pane Admin Console (`/admin/`)**, interactive drills (Blind Mystery Alarm Triage, Live UPS Power-Loss, 24-Hour Supervisor Health Seeder), and per-lab **Watch Out / Common Pitfalls** tips.
2. **Decode (Key Terms Cheat Sheet):** Expandable plain-language glossary (`<dl>`) defining radiation portal and OSCAR terminology right where learners encounter it.
3. **Watch:** Inline click-to-play `1080p` workflow video guides (`/video-guides/videos/*.mp4`, all **`44` guides `#01`–`#44`** via primary + secondary switcher chips) with synchronized **11-language** `.vtt` closed captions (`preload="none"`).
4. **Read:** Annotated `1920×1080` reference screenshot (`/manual-screenshots/*.png`) + plain-language **Operational Why**.
5. **Auto-Verify, Portable Progress & Certificates:** Live API auto-verification every `4 s`, session-keyed progress persistence with 1-click **JSON Export / Import**, a canonical **1-Page Vector PDF Completion Record** (`oscar-training-completion-record.pdf`) stamped with server cross-check counts, active Org SOP revision, and a tamper-evident **64-hex SHA-256 verification digest** (rendered cleanly in ASCII/Latin without `???????` on CJK/Indic/Arabic locales), plus a **1-click Localized Print Certificate** using native browser HarfBuzz/RTL shaping across all 11 languages.

![Split-Pane Admin Console and Training Coach](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/52-training-sandbox-admin-split-pane.png)

### Customizing Your Site's Training Flow & Organization SOP (`/extensions?tab=sop`)

Administrators can tailor the Guided Walkthrough (`:443`), `:8444` Practice Sandbox, and Multi-Tenant OSCAR Academy curriculum without editing code under **`OSCAR Viewer -> Extensions -> Organization SOP`** (`/extensions?tab=sop`), stored upgrade-safely inside `organization-sop.json` (`trainingFlow`):

- **Point-and-Click Customize Training Flow Editor:** Assign optional modules to **`Optional Specialty`** (default), **`Promote to Core`** (`promotedSpecialtyLabIds`), or **`Hide from Site Training`** (`hiddenLabIds`).
- **"Auto-hide labs for features disabled on this server" Switch (`trainingFlow.autoHideDisabledFeatures`):** Automatically suppresses optional labs across `cargoUffEnabled`, `webRelayConfigured`, `mobileDetectorConfigured`, and `upsConfigured` when those features are not active on the server.
- **Per-Lab Site Procedure Notes (`trainingFlow.siteNotesByLabId`):** Attach site-specific radio channels, escalation contacts, and gatehouse reminders directly inside each Training Coach lab card.
- **Multi-Tenant Academy Distribution (`ACADEMY_ORG_SOP_FILE`):** Export your customized `organization-sop.json` from `/extensions?tab=sop` and configure `ACADEMY_ORG_SOP_FILE` (via `oscar.sh academy init --org-sop-file <path>` or `oscar.sh academy configure --org-sop-file <path>`) to mount it read-only at `/var/lib/oscar/extensions/sop/organization-sop.json` inside every trainee container.

### Track 1 — Operator Core (`operator`, 5 Core Labs)
*Automatically stages `DemoLane01` (`north-gate`) online with live Rapiscan, RTSP camera, OCR, and Cargo NII samples.*
- **Lab 1.1 (`op-0`) — OSCAR Fundamentals, Roles, Navigation & Shift Ergonomics:** Master `Viewer` vs. `Operator` vs. `Administrator` permissions, Dashboard (`/`) active unadjudicated alarm priority (`Gamma-Neutron > Neutron > Gamma`), Settings audio/banner/theme/language controls, and self-service Passkey/Password setup in `/users`.
- **Lab 1.2 (`op-1`) — Live Lane Monitoring, Status of Health & Fault Triage:** Verify `Online` RPM/camera health on `/health`, inject `Fault - Gamma High` (`GH`) and `Tamper` (`TT`), clear faults (`TC`), and observe a clean vehicle pass.
- **Lab 1.3 (`op-lane-map`) — Live Lane Waveforms, Accessibility Plots, Site Map & Mobile Patrols:** Inspect live 1 Hz waveforms and HLS video in `/lane-view`, toggle `Show Individual Detectors` and `Separate Plots (Accessibility)`, read raw Daily File lines (`GB`/`GS`/`GA`/`GX`), and track fixed portals and roving `RS-350` / `OSCAR-MIKE` mobile patrols on `/map`.
- **Lab 1.4 (`op-2`) — Priority Alarm Queue, Shared Read State, Disposition Codes (`1–11`) & Blind Mystery Alarm Triage:** Master shared read/unread state (`Acknowledge Selected`/`All`, `Unread only`, `15m/1h/24h/15d`), inspect 5 retained JPEG frames, submit auditable adjudications, and complete the randomized **Blind Mystery Alarm Triage Drill** (`mystery_triage` -> `POST /mystery-grade`).
- **Lab 1.5 (`op-3`) — NORM (`Code 9999`), Extended Occupancy (`Code 9998`) & Neutron Safety:** Compare spatially uniform NORM auto-release (`Code 9999`) and stalled gamma-only holds (`Code 9998`) against mandatory human review on Neutron alarms (`NA`).

### Track 2 — Supervisor Core (`supervisor`, 5 Core Labs)
*Stages 2 lanes (`DemoLane01` `north-gate` & `DemoLane02` `south-gate`), seeds multi-category `SNM`/`Medical`/`NORM` history, and seeds 24-hour synthetic predictive health diagnostics.*
- **Lab 2.1 (`sup-1`) — Operational Views (`north-gate` / `south-gate`) & Multi-Pass Correlation:** Scope consoles fail-closed via `Scoped View` (`?view=<key>`), correlate multi-pass container `SCFU8572724` in `VehiclePassComparisonDialog`, and bookmark Saved Queries.
- **Lab 2.2 (`sup-audit`) — Deep Event Auditing, Bulk Adjudication, Operator Assessment (`#38`), Spectroscopy & Legal Holds:** Audit `Code 9999`/`9998` vs. `Code 1` passes with composite filters, review Operator Assessment & Bulk Oversight (`/users?tab=oversight`), execute Bulk Adjudication safely, and apply 30-day/365-day retention rules and Legal Holds.
- **Lab 2.3 (`sup-2`) — All 9 Report Types, 3 Scopes, Multi-Year Analytics & Fleet Benchmarking (`#39`):** Master all **9 report types** (`RDS_SITE`, `LANE`, `EVENT`, `ADJUDICATION` with `ALL_LANES` UpSet `SNM` chart, `ADJUDICATION_DETAILS`, `VEHICLE_INCIDENT`, `OPERATOR_ASSESSMENT`, `MAINTENANCE_HEALTH`, and `FLEET_RELIABILITY`), all 3 scopes (`Entire Node`, `Operational View`, `Specific Lanes`), Multi-Year Analytics (`/national-view?tab=analytics`), and all 4 export formats (`PDF`, `CSV`, `JSON`, `.xlsx`).
- **Lab 2.4 (`sup-3`) — National Node Summary & Secret-Redacted Support Bundles:** Review aggregated KPIs on `/national-view` and export credential-scrubbed (`[REDACTED]`) Browser + Server Support Bundles from `Help (?)` or host CLI.
- **Lab 2.5 (`sup-health`) — Predictive Subsystem Health, Live Diagnostic Seeding, Bulk Maintenance Triage & NMT Handoff:** Inject deterministic 24-hour maintenance indicators (`seed_health_demo`) on `DemoLane01`/`DemoLane02`, triage issues in `/health?tab=issues` (`Defer to Maintenance`, `Snooze`, `Resolve` + Service Annotations), and practice air-gap-safe **NMT Maintenance Handoff** (`OSCAR-MH:1:`) and **Closed-Loop Service Receipt** (`OSCAR-SR:1:`) workflows.

### Track 3 — Admin Core (`administrator`, 4 Core Labs)
*Resets to a Day-1 Blank Slate (`0` lanes configured) while loopback Rapiscan `127.0.0.1:10099`, loopback WebRelay `127.0.0.1:10180`, loopback RS-350 walker `127.0.0.1:10110`, and RTSP `127.0.0.1:8554/tutorial-cam` run in the background.*
- **Lab 3.1 (`adm-1`) — Native Admin Console (`/admin/`), Manual Lane Setup, Site Diagram, Caution/Danger Zones & 4-Level Site Architecture Reference (`#41`, `#42`, `#44`):** Configure `DemoLane01` inside **Split-Pane Admin Console (`/admin/`)**, set coordinates, review Safe Lane Retirement & Settings Audit Log (`#42`/`#44`), and inspect the zero-secret 4-Level Site Architecture Reference (`#41`).
- **Lab 3.2 (`adm-2`) — 1-Click Bulk Lane Spreadsheet Import (`config.csv`):** Download `tutorial-1-lane.csv` and provision 1–50 lanes, cameras, coordinates, and `OperationalViews` in bulk via `/admin/` -> Lanes & CSV Sync.
- **Lab 3.3 (`adm-3`) — Users, RBAC View Scoping, Bulk QR Invites, Passkeys, SSO & Audit Log (`#44`):** Create `allowedViews`-scoped accounts or service tokens (auto-verified live via `practiceUserOrTokenCount`), generate printable 1-tap QR enrollment invites or phone-free temporary passwords, configure Corporate/Federation Hub OIDC/Tunnel SSO, and use break-glass `reset-admin-password`.
- **Lab 3.4 (`adm-lifecycle`) — Zero-Login Updates, Release Channels & 10-Year Storage Lifecycle:** Manage zero-login GitHub & air-gapped `.zip` upgrades in `/users?tab=update`, leverage the `4.0.0+` continual in-place upgrade guarantee, and oversee 10-year `PARQUET_PRIMARY` archives (`75%/85%/92%` disk guardrails and `/health` TLS expiry checks).

### Track 4 — Optional Specialty Modules (`specialty`, 9 Modules — Promotable to Core or Auto-Hidden via Org SOP)
- **Lab S.1 (`op-4`) — Container OCR, Secondary Spectroscopy (`.n42`) & Offline QR Transfer**
- **Lab S.2 (`op-5`) — 16-Bit WCO UFF Cargo X-Ray & HEMD Material Inspection**
- **Lab S.3 (`op-custom-dashboards`) — Build, Customize & Share Custom Widget Dashboards (`/dashboards`)**
- **Lab S.4 (`sup-federation`) — Multi-Node Federation & Cross-Site Vehicle Investigation (`/servers`)**
- **Lab S.5 (`adm-eml-ocr`) — EML Plugins, Per-Lane OCR, Extended Occupancy & CAS RPM Proxy**
- **Lab S.6 (`adm-4`) — Runtime Extensions (`.pmtiles`, Policy Packs, Org SOP `sample-organization-sop.json`, Visual 20-Rule Diagnostic Editor `#40`, CAs & Cargo NII)**
- **Lab S.7 (`adm-5`) — Per-Lane Physical RPM Lights & Sound (`WebRelay-Quad` Loopback `127.0.0.1:10180`)**
- **Lab S.8 (`adm-mobile-detectors`) — Mobile Radiation Detectors (`RS-350` Backpack Loopback `127.0.0.1:10110` & `OSCAR-MIKE` Phone QR/SPKI Pairing `#43`)**
- **Lab S.9 (`adm-backup-dr` & `spec-ups-offline`) — Zero-Downtime USB NVMe Backups, Hardware Recovery & Live Sandbox UPS Power-Loss Drill (`ups_on_battery` / `ups_low_battery` / `ups_restore`)**

---

## 5. Related Documentation

- [OSCAR Academy Multi-Tenant Onboarding Guide](OSCAR_ACADEMY_GUIDE.md)
- [Quick Start Guide](../dist/release/QUICKSTART.md)
- [Administrator Deployment Guide](../dist/release/DEPLOYMENT.md)
- [Operator & Administrator Manual (English)](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README.md)
- [How-To Video Guides (`#01`–`#44`, 11 Languages)](VIDEO_GUIDES.md)
- [Status of Health & Predictive Subsystem Health Guide](STATUS_OF_HEALTH.md)
- [National Maintenance Tracker (NMT) Integration Guide](NMT_INTEGRATION_GUIDE.md)
- [Operational Views & Opt-In Custom Widget Dashboards (`/dashboards`)](OPERATIONAL_VIEWS.md)
- [Radiation Detector & Mobile Detector System Guide](RADIATION_DETECTOR_DRIVER_GUIDE.md)
- [Per-Lane Physical RPM Lights & Sound (`WebRelay-Quad`) Guide](LANE_WEBRELAY_GUIDE.md)
- [Cargo Non-Intrusive Inspection (WCO UFF 2.0 & 3.0) Guide](CARGO_UFF_INTEGRATION.md)
- [Pluggable Runtime Extensions & Regional Packs Guide](PLUGGABLE_EXTENSIONS_GUIDE.md)
