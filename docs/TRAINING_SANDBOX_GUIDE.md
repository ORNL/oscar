# OSCAR 4.5.18 Guided Walkthrough Refresher (`:443`) & Ephemeral Hands-On Training Sandbox (`oscar-sandbox` `:8444`)

OSCAR 4.5.18 provides two complementary, built-in training and refresher experiences for gatehouse operators, shift supervisors, and system administrators:

1. **Anytime Live Console Guided Walkthrough (`:443` — Read-Only Refresher Mode):** Click **Guided Walkthrough** (*graduation-cap icon* in the top navigation bar, or inside **Help (`?`)** — *circled question-mark icon* — `-> Manual & Video Guides`) at any time during a live shift to open the side-by-side coach (`READ-ONLY REFRESHER` badge). Designed as a complete, self-contained primary learning path for operators, supervisors, and administrators, users can browse all **23 role-based labs** (100% localized across all **11 languages** — `en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur` including full RTL Arabic and Urdu — with per-lab **Plain-Language Key Terms** glossaries, **Watch Out / Common Pitfalls** callouts, role permission summaries, and track progress bars), watch offline `1080p` 11-language captioned videos, view annotated `1920×1080` reference screenshots, read inline visual symbol introductions for every navigation icon, navigate to pages, and click **Highlight [Page / Tool] Icon** with **zero** simulated alarm injections, **zero** `/stage-track` server mutations, and **zero** background polling when closed.
2. **Isolated Ephemeral Hands-On Practice Sandbox (`oscar-sandbox` on `:8444`):** Launch a completely isolated disposable practice stack (`1-click` from inside **Guided Walkthrough** or **Help (`?`)** when `enable-ui-bridge` is active on Ubuntu, or via `oscar.sh` / `oscar.bat sandbox start`) to inject simulated radiation alarms and detector faults, upload practice `.n42` / `.uff` / `.csv` / `.pmtiles` files, and practice **Native Split-Pane Admin Console (`/admin/`)** edits with 100% zero impact on live PostgreSQL, Parquet archives, `config.json`, or physical RPM relays.

---

## 1. Zero-Contamination Architectural Guarantee & What Users Need to Know When Launching

A core requirement of radiation portal operations is that training data, practice faults, test users, and simulated alarms **never** mix with evidentiary operational records or cold-tier Parquet archives. Both the **Guided Walkthrough** and **Help (`?`)** launcher clearly explain the exact rules and automatic shutdown behavior before and during every session:

### What Every User Sees & Should Know Before Launching `:8444`

- **Live Console (`:443`) vs. Practice Sandbox (`:8444`):**
  - Inside **Guided Walkthrough** on `:443` (`READ-ONLY REFRESHER`), reading steps, playing videos, and highlighting controls is 100% read-only; however, clicking actual operational controls on the underlying `:443` page acts on the live site.
  - Inside `:8444` (`TRAINING SANDBOX`), every lane (`DemoLane01` / `DemoLane02`), Rapiscan stream, camera feed, database table, and configuration file is disposable — you can freely inject alarms, test faults, and edit lanes without affecting the live portal.
- **Automatic 2-Hour Shutdown, 1-Click `+2h` Extension (8h Max) & Complete Data Wipe (`120 min` Default TTL):**
  - Once launched, `:8444` **automatically shuts down 120 minutes (2 hours) later** (configurable via `--ttl-minutes` / `-TtlMinutes` on CLI) so practice containers can never consume server memory overnight. Any authenticated trainee (`Viewer`, `Operator`, or `Administrator`) can click **Extend +2h** directly inside the `:8444` Training Coach countdown banner (or from `:443` `Help (?)` / `Guided Walkthrough`, or via `sudo bash oscar.sh sandbox extend --minutes 120` / `.\oscar.bat sandbox extend -Minutes 120`) to add `+2` hours in place without restarting or losing practice progress, bounded to a hard **8-hour (`480 min`)** ceiling from the current time. Expiration is enforced by two independent layers: the primary OS timer (`oscar-sandbox-expiry.timer` on Ubuntu Server 24.04 / 26.04 LTS; `OSCAR-Sandbox-Expiry` Scheduled Task with battery and missed-run resilience on Windows 11) plus a deterministic TTL backstop check inside the host bridge poller (`oscar-sandbox-agent` every `30 s` on Ubuntu; `OSCAR-SandboxAgent` every `20 s` on Windows).
  - Both the `:443` launcher card and the `:8444` top bar / Coach banner display a **live countdown and local shutdown clock time** (for example, `Auto-shutdown in 1h 58m (at 10:59 PM)`).
  - When the timer reaches `0` (or an Administrator clicks **Stop & Flush** / **Reset**), `docker compose down -v --remove-orphans` **permanently erases all `:8444` practice alarms, uploads, users, and lane edits in `< 2 s`** (`"storageMode": "PARQUET_PRIMARY"` with `"enabled": false` — `0` `.parquet` files written, `0` `osg_*` staging partitions, and `0` legacy GIN indexes). **Download your 1-page PDF Training Completion Record before the timer expires** if you want a completion record.
- **Sign-In Credentials, Remote Zero-Trust Subdomain (`<site>-sandbox.<hub>`) + Let's Encrypt & Shared Passkeys, and Export Watermarks:**
  - **Over Remote Zero-Trust Access (`https://<site>.<hub>`):** Clicking **Open Practice Sandbox** opens **`https://<site>-sandbox.<hub>`** over standard HTTPS `:443` using the Hub's public **Let's Encrypt TLS certificate** (zero self-signed browser prompts and zero inbound `:8444` firewall ports), **shared parent-domain WebAuthn Passkeys (`rpId = <hub>`)**, Authentik OIDC SSO, Verified Tunnel SSO, and all operational local user accounts seeded one-way at startup. When the sandbox is stopped, `<site>-sandbox.<hub>` displays a clean status page with a button returning to `<site>.<hub>` to launch it in 1 click.
  - **On Direct LAN / Tailscale / VPN (`https://<oscar-host>`):** Clicking **Open Practice Sandbox (`:8444`)** opens **`https://<oscar-host>:8444`** directly in a new browser tab (both access paths work simultaneously). If the site uses a local/self-signed TLS certificate on LAN, accept the browser's HTTPS prompt once on port `:8444`.
  - Sign in with **your existing OSCAR username/password, OIDC SSO, or WebAuthn Passkey** (`oscar-sandbox` performs a one-way read-only seed on startup; changes inside the sandbox never write back to `:443`).
  - Every `PDF`, `CSV`, `JSON`, `XLSX`, and `QR` file exported from the sandbox is stamped **`TRAINING SANDBOX — NON-OPERATIONAL`**.
- **Safe Multi-User Role Rules (`Start` vs. `Stop`/`Reset`) & Shared-Session Presence Awareness:**
  - Operational OSCAR servers keep `:8444` single-instance by default so live radiation monitoring is never starved of RAM or CPU.
  - Any signed-in user (`Viewer`, `Operator`, or `Administrator`) can view `:8444` status, see remaining TTL, and launch the sandbox when stopped. Launching while `:8444` is already active joins the shared session without resetting another trainee's work.
  - When multiple learners share the `:8444` sandbox simultaneously, OSCAR surfaces lightweight active-session presence so trainees know who else is practicing in the shared workspace. Only **Administrators** can trigger early **Stop & Flush** or **Reset**.
  - For classroom cohorts or remote Federation Hub onboarding where every trainee needs an isolated private sandbox, use the opt-in multi-tenant launcher documented in the [OSCAR Academy Multi-Tenant Onboarding Guide](OSCAR_ACADEMY_GUIDE.md).

| Dimension | Operational OSCAR (`compose.yaml`, `:443`) | Ephemeral Training Sandbox (`compose.sandbox.yaml`, `:8444`) |
| :--- | :--- | :--- |
| **Docker Compose Project** | `oscar` | `oscar-sandbox` |
| **Container Images** | `oscar:4.5.18`, `oscar-postgis:4.5.18`, `nginx-unprivileged:1.30.8-alpine` | Reuses the exact already-installed `4.5.10` images (`0 B` extra image download) |
| **PostgreSQL Volume** | `oscar_postgres_data:/var/lib/postgresql` (persistent PG 19.0 native versioned `PGDATA=/var/lib/postgresql/19/docker`, checksummed, `0` anonymous volumes) | `oscar_sandbox_pg:/var/lib/postgresql` (disposable PG 19.0 native versioned `PGDATA`, `0` anonymous volumes, wiped on `stop`/`reset`/TTL) |
| **Application State Volume** | `oscar_oscar_state` (persistent `config.json`, Passkeys, journals) | `oscar_sandbox_state` (disposable, wiped on `stop`/`reset`/TTL) |
| **Parquet Cold Archive** | Host bind-mount `OSCAR_ARCHIVE_DIR` (`"storageMode": "PARQUET_PRIMARY"`, `"enabled": true`) | **Zero host bind-mounts**; `tmpfs` `/var/lib/oscar/archive` + `"storageMode": "PARQUET_PRIMARY"` with `"enabled": false` (no `HOT_RETENTION` rewrite in `entrypoint.sh`, full ephemeral CRUD, `0` `.parquet` files, `0` `osg_*` stage partitions, `0` legacy GIN indexes) |
| **Export Watermarking** | Clean operational exports | All sandbox PDF, CSV, JSON, XLSX, and QR exports stamped with `TRAINING SANDBOX — NON-OPERATIONAL` |
| **Production Overhead When Stopped** | Normal operation + optional 0-polling **Guided Walkthrough** button | **`0` threads, `0` open sockets, and `0` sandbox containers/volumes** |
| **Host RAM & PostgreSQL 19 Tuning** | Full host allocation (`shared_buffers=512MB`, `work_mem=32MB`, `io_method=worker`, `wal_compression=lz4`) | Preflight check verifies `>= 3.5 GiB` (`3584 MiB`) available RAM + bounded `-Xmx2g` JVM & tuned PG 19 (`shared_buffers=128MB`, `work_mem=16MB`, `random_page_cost=1.1`, `effective_io_concurrency=32`, `wal_compression=lz4`) |
| **Automatic Idle Cleanup** | Runs `24/7` (`restart: unless-stopped`) | Automatic TTL shutdown timer (default `120 minutes`) + `< 2 s` `down -v --remove-orphans` wipe |

---

## 2. Launching, Resetting & Stopping the Sandbox

### 2.1 Ubuntu Server 24.04 & 26.04 LTS CLI

From the extracted OSCAR 4.5.18 release directory:

```bash
# Launch the isolated sandbox on HTTPS port 8444 (default 120-minute auto-expiry TTL)
sudo bash oscar.sh sandbox start

# Optional flags: custom port, custom TTL, or starting directly in Supervisor / Administrator track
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

From an Administrator PowerShell or Command Prompt in the OSCAR 4.5.18 release directory:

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

- **Seamless Existing Credentials & HSTS-Safe TLS:** When launched on an initialized OSCAR host, `oscar-sandbox` mounts the deployment's trusted TLS certificate and key (`tls/server.crt` + `tls/server.key`) **read-only directly into the unprivileged `sandbox-gateway` Nginx container** (never copying `tls/server.key` into `/run/oscar-sandbox` or `%ProgramData%\OSCAR\sandbox-runtime` and never exposing it to `sandbox-oscar` or `sandbox-postgres`, falling back to an ephemeral self-signed keypair only when no host deployment TLS exists) and performs a **one-way read-only seed** of the user identity store (`.moduledata/oscar-identity.json`) into `oscar_sandbox_state`. Administrators and operators open `https://<oscar-host>:8444` with zero HSTS browser lockout and sign in using their **existing username, password, or offline WebAuthn Passkey** — while any password changes, practice user invites, or deletions inside `:8444` never touch production `oscar_oscar_state`. (Pass `--admin-password <password>` / `-AdminPassword <password>` to use an independent password instead, or launch on an uninitialized host to receive an auto-generated `Sandbox-<hex>` password.)
- **Out-of-the-Box 1-Click Browser Launcher in `Guided Walkthrough` & `Help (?)`:** Standard `oscar init`, `start`, `restart`, and `upgrade` runs automatically install and enable the lightweight host queue watcher on both **Ubuntu Server 24.04 & 26.04 LTS** (`oscar-sandbox-agent.path` + `oscar-sandbox-agent.timer`) and **Windows 11** (`OSCAR-SandboxAgent` Scheduled Task) with zero `docker.sock` exposure inside the `oscar` container. Clicking **Guided Walkthrough** in the top bar or **Help (`?`) -> Manual & Video Guides** displays live `:8444` status, auto-shutdown countdown, and a **1-click `Launch Practice Sandbox (:8444)`** button available to any signed-in user (idempotent if already running), while early **Stop** and **Reset** remain Administrator-only. Administrators who prefer CLI-only `:8444` startup can opt out anytime via `sudo bash oscar.sh sandbox disable-ui-bridge` / `.\oscar.bat sandbox disable-ui-bridge` (or `OSCAR_SANDBOX_UI_BRIDGE=disabled` in `.env`, and re-enable via `enable-ui-bridge`).

![Hands-On Training Sandbox Coach and Operator Lab](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/51-training-sandbox-coach-and-operator-lab.png)

---

## 3. Built-In Loopback Micro-Emulator & Practice Sample Files

When `OSCAR_SANDBOX_MODE=true`, `TrainingSandboxManager` starts a zero-hardware loopback micro-emulator bound strictly to `127.0.0.1` inside the sandbox container:

1. **Wire-Exact Rapiscan ASCII RPM Loopback Servers (`127.0.0.1:10099` & `127.0.0.1:10100`):**
   - Publishes daily setup parameters (`SG1`–`SG3`, `SN1`–`SN2`, `TC`) and continuous 1 Hz background counts (`GB`, `NB`) so `RapiscanSensor` reports healthy `Online` SOH and realistic `NSIGMA` thresholds.
   - Supports instant 1-click scenario injection from the **Training Coach**:
     - `clean_pass`: Normal non-alarm vehicle occupancy (`GS` + `NS` + `SP` + `GX`).
     - `gamma_alarm`: Localized asymmetric point-source gamma spike (`GA`) requiring human operator adjudication.
     - `neutron_alarm`: Elevated neutron count (`NA`) — demonstrates that Neutron triggers **never** auto-release.
     - `gamma_neutron_alarm`: Combined `GA` + `NA` high-priority alarm.
     - `norm_eml`: Spatially uniform 4-panel distributed cargo profile evaluated by `SandboxEmlTrainingAlgorithm` as `RELEASE` -> automatic **`Code 9999: EML Non-Threat`** disposition (automatically opening **Events (`/event-log`)** with live occupancy transit progress and the **`Adjudication Code`** column visible while explaining why benign `Code 9999` passes remain suppressed from the active Dashboard `/` threat queue).
     - `extended_occupancy`: Holds a gamma-only occupancy past the sandbox extended-occupancy threshold (`8 s` accelerated threshold inside sandbox mode) to trigger live **`Fault - Extended Occupancy`** followed by **`Code 9998: Extended Occupancy Gamma Alarm`** auto-adjudication on exit (also opening `/event-log` with visible **`Code 9998`** disposition badges).
     - `fault_gamma_high` / `fault_tamper` / `clear_faults` / `stage_webrelay_demo`: Live `GH` and `TT`/`TC` state-of-health transitions and 1-click loopback `WebRelay-Quad` staging on **Status of Health (`/health`)**.
2. **Loopback ControlByWeb® `WebRelay-Quad` HTTP/XML Servers (`127.0.0.1:10180` Primary & `127.0.0.1:10181` Ancillary):**
   - Pure-Java `SandboxWebRelayLoopbackServer` (started strictly inside `OSCAR_SANDBOX_MODE=true`) serves `/stateFull.xml` and `/state.xml` with live `relay1State..relay4State=0|1|2` (`2` = hardware-timed pulse via `pulseTime1..4`), enabling the WebRelay Admin lab (`adm-5`) trainees to stage `DemoLane01` in 1 click, test HTTP/XML connectivity against `127.0.0.1:10180`, exercise `AUTO` / `MUTED` / `PASS_THROUGH` modes and timed beacon/siren pulses, and auto-verify `webRelayOnlineCount >= 1` with zero external relay hardware.
3. **Loopback RTSP Moving-Truck Container Camera (`rtsp://127.0.0.1:8554/tutorial-cam` & `/tutorial-cam-2`):**
   - Encodes deterministic `CC0-1.0` `1280×720` (`15 fps`, `0.33 s` GOP) `H.264` gatehouse tractor-trailer drive-through clips (`SCFU8572724` / `SWT03` on `DemoLane01` and `RSTU2402941` / `M50M1` on `DemoLane02`, Modulo-11 valid ISO 6346 container stencils) in-process via JavaCPP JNI (`libopenh264` / `libavformat`) and streams them into loopback `mediamtx` (`< 0.2%` CPU, zero external CLI binary dependencies).
   - Synchronizes each occupancy injection with a full end-to-end lane transit (empty portal -> tractor cab entering -> 40-ft container traversing between the RPM pillars -> rear doors & trailer bumper exiting -> empty portal) at true `1.0×` real-time RTP timestamps, exercising live HLS playback, progressive 5-JPEG alarm frame extraction (`frame-01.jpg`–`frame-05.jpg`), and asynchronous ONNX Container & License Plate OCR (`vehicleOcr`).
4. **Loopback RS-350 Backpack Walker Simulator (`127.0.0.1:10110`):**
   - Streams deterministic 1 Hz `STX (0x02) .. ETX (0x03)` framed ANSI N42.42-2011 XML telemetry bound strictly to `127.0.0.1:10110` inside `oscar-sandbox`, including 1,024-channel gamma spectra, neutron counts, dose rate, synthetic waypoint GPS coordinates, and `1/r²` `Cs-137` / `Co-60` hotspot `<RadAlarm>` excursions so trainees can configure a **Mobile Detector System** (`MobileDetectorConfigForm`) and verify live `/map` GPS breadcrumb trails and `/lane-view` spectroscopy with zero external hardware.
5. **Downloadable Practice Sample Files (`/sensorhub/oscar/sandbox/samples/*`):**
   - `tutorial-1-lane.csv`: Valid `SpreadsheetParser` V1 CSV pre-targeted at `127.0.0.1:10099` and `127.0.0.1:8554/tutorial-cam` (`archiveEnabled = false`).
   - `sample-cs137-co60.n42`: Synthetic ANSI N42.42 secondary-inspection gamma spectrum (`Cs-137` 662 keV + `Co-60` 1173/1332 keV).
   - `sample-cargo-uff3.uff`: `CC0-1.0` WCO `UFF 3.0.0` tractor-trailer truck NII package (`dfb985c4-eb26-41ab-938b-ad2a1f5966d4`, matching `SCFU8572724` / `SWT03`) containing a `2048×600` Deflate-compressed 16-bit `uint16` Beer-Lambert truck radiograph, 8-bit palettized **HEMD** effective-Z overlay (`Organic`, `Intermediate`, `Inorganic`, `High-Z Shielding`), Bill of Lading Trade Manifest `.pdf`, customs declaration, normalized High-Z bounding-box annotation (`94%`), matching optical camera crops, and embedded `.n42` spectrum (also pre-indexed at `/var/lib/oscar/sandbox-tutorial/uff-share` alongside `RSTU2402941` NORM and `SCFU8S72724` 1-character fuzzy OCR packages).
   - `sample-regional-map.pmtiles`: Compact Protomaps PMTiles v3 regional archive for testing air-gapped `/map` basemaps in **Runtime Extensions (`/extensions`)**.
   - `sample-policy-pack.json`: Agency Disposition Policy Pack (`Code 101` & `Code 102` localized across `en`, `es`, `fr`, `el`).

---

## 4. Multi-Modal Guided Academy Curriculum (Welcome Primer · Core Role Tracks · Optional Specialty Modules · 11 Languages)

Inside `:8444`, Multi-Tenant OSCAR Academy (`:8445` / Hub), and Read-Only Refresher Mode via **Guided Walkthrough** on `:443`, the collapsible **Training Coach** dock supports all `11` languages (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`, with RTL layout for `ar` and `ur`). It opens with a **30-second Welcome Primer** and organizes its **23 guided labs** into focused **Core Role Tracks** (**Operator Core**, **Supervisor Core**, and **Admin Core**) plus **Optional Specialty Modules** (Cargo X-Ray WCO UFF, Mobile Detectors, Per-Lane `WebRelay-Quad`, Custom Widget Dashboards, Multi-Node Federation, NMT Handoff, and USB NVMe DR). Trainees can also open the site's active **Organization SOP & Triage Playbook** (managed under **`/extensions?tab=sop`** and persisted at `/var/lib/oscar/extensions/sop/organization-sop.json`) directly from **Help (`?`)** and Academy practice labs. Every lab combines **five learning scaffolds** (`Do · Decode · Watch · Read · Auto-Verify`):

1. **Do & Troubleshoot:** Numbered step-by-step actions paired with 1-click **Inject Practice Event**, **Download Practice File**, **Copy Endpoint**, **Highlight Control on Screen**, **Split-Pane SensorHub Admin**, and per-lab **Watch Out / Common Pitfalls** tips.
2. **Decode (Key Terms Cheat Sheet):** Expandable plain-language glossary (`<dl>`) defining radiation portal and OSCAR terminology right where learners encounter it (`NSIGMA`, `NORM`, `EML`, `HEMD`, `Z_eff`, `PARQUET_PRIMARY`, `PGDATA`, `oscar_fed_...`, `SAFE_TO_UNPLUG`, etc.).
3. **Watch:** Inline click-to-play `1080p` workflow video guide (`/video-guides/videos/*.mp4`) with synchronized 4-language `.vtt` closed captions (`preload="none"`).
4. **Read:** Annotated `1920×1080` reference screenshot (`/manual-screenshots/*.png`) + plain-language **Operational Why**.
5. **Auto-Verify & Track Progress:** Native track + overall progress bar (`<progress>`) polling live ConSys, observation, command-status, bucket, and Runtime Extension APIs every `4 s` to mark each lab **Auto-Verified**, plus a **1-Page Vector PDF Training Completion Record** (`oscar-training-completion-record.pdf`).

![Split-Pane SensorHub Admin and Training Coach](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/52-training-sandbox-admin-split-pane.png)

### Customizing Your Site's Training Flow & Organization SOP (`/extensions?tab=sop`)

Not every facility deploys the same optional hardware or software capabilities. Administrators can tailor the Guided Walkthrough (`:443`), `:8444` Practice Sandbox, and Multi-Tenant OSCAR Academy curriculum without editing code under **`OSCAR Viewer -> Extensions -> Organization SOP`** (`/extensions?tab=sop`), stored upgrade-safely inside `organization-sop.json` (`trainingFlow`):

- **Point-and-Click Customize Training Flow Editor:** Assign optional modules—including Cargo X-Ray WCO UFF (`op-5`), Vehicle OCR / `.n42` / Offline QR Transfer (`op-4`), Mobile Detectors (`adm-mobile-detectors`), Per-Lane `WebRelay-Quad` (`adm-5`), EML / OCR / CAS Proxy (`adm-eml-ocr`), Multi-Node Federation (`sup-federation`), Runtime Extensions (`adm-4`), Custom Widget Dashboards (`op-custom-dashboards`), UPS / Offline Operations (`spec-ups-offline`), and site-specific Role-Scoped Views—to **`Optional Specialty`** (default), **`Promote to Core`** (`promotedSpecialtyLabIds`, surfacing site-mandatory modules inside the Core Role Track), or **`Hide from Site Training`** (`hiddenLabIds`, removing capabilities not used at the facility).
- **"Auto-hide labs for features disabled on this server" Switch (`trainingFlow.autoHideDisabledFeatures`):** Automatically suppresses labs whose underlying features are turned off on the active server while keeping core operational training focused.
- **Per-Lab Site Procedure Notes (`trainingFlow.siteNotesByLabId`):** Attach site-specific radio channels, escalation contacts, and gatehouse reminders to individual lab IDs so learners read local operational rules directly inside each Training Coach lab card.
- **Multi-Tenant Academy Distribution (`ACADEMY_ORG_SOP_FILE`):** Export your customized `organization-sop.json` from `/extensions?tab=sop` and configure `ACADEMY_ORG_SOP_FILE` (or `sudo bash oscar.sh academy init --org-sop-file <path>`) on Multi-Tenant Academy hosts to mount it read-only at `/var/lib/oscar/extensions/sop/organization-sop.json` inside every freshly spawned trainee container. See the [OSCAR Academy Multi-Tenant Onboarding Guide](OSCAR_ACADEMY_GUIDE.md) and [Pluggable Runtime Extensions Guide](PLUGGABLE_EXTENSIONS_GUIDE.md#10-organization-sop--triage-playbook-sop).

### Track 1 — Gatehouse Operator & Viewer (`operator`, 8 Labs)
*Automatically stages `DemoLane01` (`north-gate`) online with live Rapiscan, RTSP camera, OCR, and Cargo NII samples.*
- **Lab 1.1 (`op-0`) — OSCAR Fundamentals, Roles, Navigation & Shift Ergonomics:** Understand `Viewer` vs. `Operator` vs. `Administrator` permissions, Occupancy vs. Alarm vs. Fault vs. Adjudication, why Dashboard (`/`) shows only active unadjudicated alarms (`Gamma-Neutron > Neutron > Gamma`) while Events (`/event-log`) stores all traffic, Settings audio/banner/theme/language controls, and self-service Passkey/Password setup in `/users`.
- **Lab 1.2 (`op-1`) — Live Lane Monitoring, Status of Health & Fault Triage:** Verify `Online` RPM/camera health on `/health`, inject `Fault - Gamma High` (`GH`) and `Tamper` (`TT`), clear faults (`TC`), and observe a clean vehicle pass.
- **Lab 1.3 (`op-lane-map`) — Live Lane Waveforms, Accessibility Plots, Site Map & Mobile Patrols:** Inspect live 1 Hz waveforms and HLS video in `/lane-view`, toggle `Show Individual Detectors` and `Separate Plots (Accessibility)`, read raw Daily File lines (`GB`/`GS`/`GA`/`GX`), and track fixed portals and roving `RS-350`/`Kromek D5` mobile patrols on `/map`.
- **Lab 1.4 (`op-2`) — Priority Alarm Queue, Shared Read State & Disposition Codes (`1–11`):** Master shared read/unread state (`Acknowledge Selected`/`All`, `Unread only`, `15m/1h/24h/15d`), inspect 5 retained JPEG frames, choose the right built-in Disposition Code (`1–11`) and Secondary Inspection status (`None`/`Requested`/`Completed`), and submit an auditable adjudication.
- **Lab 1.5 (`op-3`) — NORM (`Code 9999`), Extended Occupancy (`Code 9998`) & Neutron Safety:** Compare spatially uniform NORM auto-release (`Code 9999`) and stalled gamma-only holds (`Code 9998`) against mandatory human review on Neutron alarms (`NA`).
- **Lab 1.6 (`op-4`) — Container OCR, Secondary Spectroscopy (`.n42`) & Offline QR Transfer:** Apply ISO 6346 OCR container chips (`SCFU8572724`), attach `sample-cs137-co60.n42` (Log/Linear + offline local WebID fallback), and verify air-gapped QR / `.oscar-alarm.json` transfers on `/alarm-transfer`.
- **Lab 1.7 (`op-5`) — 16-Bit WCO UFF Cargo X-Ray & HEMD Material Inspection:** Search by UFF UUID (`dfb985c4-eb26-41ab-938b-ad2a1f5966d4`) or container ID (`SCFU8572724`), adjust 16-bit TIFF Window/Level contrast, toggle HEMD High-Z (`Z_eff > 72`) shielding bands aligned with the RPM radiation strip, and link scans with zero duplication.
- **Lab 1.8 (`op-custom-dashboards`) — Build, Customize & Share Custom Widget Dashboards (`/dashboards`):** Assemble opt-in multi-widget workspaces from starter templates within the `<= 4` video and `<= 6` chart per-page guardrails while keeping canonical `/` untouched, and export/import validated JSON layouts (`<= 512 KiB`).

### Track 2 — Shift Supervisor & Analyst (`supervisor`, 6 Labs)
*Stages 2 lanes (`DemoLane01` `north-gate` & `DemoLane02` `south-gate`) and seeds multi-category `SNM`, `Medical`, `NORM`, and multi-pass container history.*
- **Lab 2.1 (`sup-1`) — Operational Views (`north-gate` / `south-gate`) & Multi-Pass Correlation:** Scope consoles fail-closed via `Scoped View` (`?view=<key>`), correlate multi-pass container `SCFU8572724` in `VehiclePassComparisonDialog`, and bookmark Saved Queries.
- **Lab 2.2 (`sup-audit`) — Deep Event Auditing, Bulk Adjudication, Spectroscopy & Legal Holds:** Audit `Code 9999`/`9998` vs. `Code 1` passes with composite filters, execute Bulk Adjudication safely, inspect raw Daily File & `.n42` evidence, and apply 30-day/365-day retention rules and Legal Holds (`oscar archive hold`).
- **Lab 2.3 (`sup-2`) — All 6 Report Types, 3 Scopes & UpSet `SNM` Co-Occurrence Analytics:** Master all 6 report types (`RDS_SITE`, `LANE`, `EVENT`, `ADJUDICATION` with `ALL_LANES` UpSet `SNM` chart, `ADJUDICATION_DETAILS`, and `VEHICLE_INCIDENT`), all 3 scopes (`Entire Node`, `Operational View`, `Specific Lanes`), and all 4 export formats (`PDF`, `CSV`, `JSON`, `.xlsx`).
- **Lab 2.4 (`sup-federation`) — Multi-Node Federation & Cross-Site Vehicle Investigation:** Connect federated OSCAR portals in `/servers` using least-privilege `oscar_fed_...` Bearer tokens, run cross-port vehicle searches in `/event-log`, record Linked Adjudications, and generate multi-node `VEHICLE_INCIDENT` reports.
- **Lab 2.5 (`sup-3`) — National Node Summary & Secret-Redacted Support Bundles:** Review aggregated KPIs on `/national-view` and export credential-scrubbed (`[REDACTED]`) Browser + Server Support Bundles from `Help (?)` or host CLI.
- **Lab 2.6 (`sup-health`) — Predictive Subsystem Health, Bulk Maintenance Triage & NMT Handoff:** Navigate the 4-tab **Status of Health (`/health`)** workspace (`Live Lanes`, `Maintenance Issues`, `Fleet Matrix & Mobile`, `Host, Power & Rules`), inspect `7d`–`365d` trend drawers and Rules & Advisors metadata, perform **Bulk Multi-Select Maintenance Triage** (`Defer to Maintenance`, `Snooze`, `Resolve` + Service Annotations), and practice air-gap-safe **NMT Maintenance Handoff** (`OSCAR-MH:1:` QR / signed `.oscar-handoff.json` tagged `sandboxMode: true`) and **Closed-Loop Service Receipt** (`OSCAR-SR:1:`) dry-run & apply workflows.

### Track 3 — System Administrator (`administrator`, 9 Labs)
*Resets to a Day-1 Blank Slate (`0` lanes configured) while loopback Rapiscan `127.0.0.1:10099`, loopback WebRelay `127.0.0.1:10180`, loopback RS-350 walker `127.0.0.1:10110`, and RTSP `127.0.0.1:8554/tutorial-cam` run in the background.*
- **Lab 3.1 (`adm-1`) — Manual Lane, Rapiscan RPM, Site Diagram & Loopback RTSP Setup:** Configure `DemoLane01` from scratch inside **Split-Pane Admin Console** (`/admin/`), set coordinates, and review georeferenced Site Diagram upload.
- **Lab 3.2 (`adm-2`) — 1-Click Bulk Lane Spreadsheet Import (`config.csv`):** Download `tutorial-1-lane.csv` and provision 1–50 lanes, cameras, coordinates, and `OperationalViews` in bulk via `Services -> OSCAR Service`.
- **Lab 3.3 (`adm-eml-ocr`) — EML Plugins, Per-Lane OCR, Extended Occupancy & CAS RPM Proxy:** Upload external EML `.jar` plugins & custom codes, right-size per-lane Container/Plate OCR (`<= 6` lanes on Windows WSL 2 vs. `50` on bare-metal Ubuntu), tune `extendedOccupancyThresholdMinutes`, and share single-client Rapiscan ports with a legacy CAS via `oscar-rpm-proxy`.
- **Lab 3.4 (`adm-3`) — Users, RBAC View Scoping, Bulk QR Invites, Passkeys & SSO:** Create `allowedViews`-scoped accounts, generate printable 1-tap QR enrollment invites or phone-free temporary passwords, configure Corporate/Federation Hub OIDC/Tunnel SSO, mint `oscar_fed_...` tokens, and use break-glass `reset-admin-password`.
- **Lab 3.5 (`adm-4`) — Runtime Extensions (`.pmtiles` Maps, Policy Packs, CAs & Cargo NII):** Upload `sample-regional-map.pmtiles`, `sample-policy-pack.json` (`Code 101`/`102`), regional OCR/spectroscopy packs, enterprise CAs, and read-only SMBv2/SMBv3 Cargo UFF shares in `/extensions`.
- **Lab 3.6 (`adm-5`) — Per-Lane Physical RPM Lights & Sound (`WebRelay-Quad`):** Stage `DemoLane01` + loopback ControlByWeb `WebRelay-Quad` (`127.0.0.1:10180`), test `/stateFull.xml`, verify `AUTO` EML suppression (`Code 9999`/`9998`), `PASS_THROUGH` `0,0,0,0` fail-safe, `MUTED`, and live timed `R3`/`R4` pulses.
- **Lab 3.7 (`adm-mobile-detectors`) — Configure & Monitor Mobile Radiation Detectors (`RS-350` & `Kromek D5`):** Add a `Mobile Detector System` in Split-Pane Admin connected to loopback `127.0.0.1:10110` and verify live GPS breadcrumb trails + `Cs-137` hotspots on `/map` and 1,024-channel spectra on `/lane-view`.
- **Lab 3.8 (`adm-backup-dr`) — Zero-Downtime USB NVMe Backups, Restore & Hardware Replacement:** Manage Continual (15-min) vs. Occasional `0.0 s`-downtime USB 3.x NVMe (`NTFS`) backups in `/usb-backups`, enforce `oscar-backup-key.txt` off-site escrow and `SAFE_TO_UNPLUG` safe eject, and perform bare-metal recovery with the Autoinstall USB Creator + Technician Handover One-Sheet PDF (Video `#31`) and `oscar usb-backup restore`.
- **Lab 3.9 (`adm-lifecycle`) — Zero-Login Updates, Release Channels & 10-Year Storage Lifecycle:** Manage zero-login GitHub & air-gapped `.zip` upgrades in `/users?tab=update`, choose default **Production (Stable — Latest)** vs. explicit opt-in **Development (Pre-release)** (`--channel dev`), leverage the `4.0.0+` continual in-place upgrade guarantee (including automated versioned PostgreSQL major-version upgrades with rollback), and oversee 10-year `PARQUET_PRIMARY` archives (`75%/85%/92%` disk guardrails, `archive status/verify/hold`, and `/health` TLS expiry checks).

---

## 5. Related Documentation

- [OSCAR Academy Multi-Tenant Onboarding Guide](OSCAR_ACADEMY_GUIDE.md)
- [Quick Start Guide](../dist/release/QUICKSTART.md)
- [Administrator Deployment Guide](../dist/release/DEPLOYMENT.md)
- [Operator & Administrator Manual (English)](https://github.com/ORNL/osh-oakridge-modules/blob/main/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/README.md)
- [How-To Video Guides (`#01`–`#37`)](VIDEO_GUIDES.md)
- [Status of Health & Predictive Subsystem Health Guide](STATUS_OF_HEALTH.md)
- [National Maintenance Tracker (NMT) Integration Guide](NMT_INTEGRATION_GUIDE.md)
- [Operational Views & Opt-In Custom Widget Dashboards (`/dashboards`)](OPERATIONAL_VIEWS.md)
- [Radiation Detector & Mobile Detector System Guide](RADIATION_DETECTOR_DRIVER_GUIDE.md)
- [Per-Lane Physical RPM Lights & Sound (`WebRelay-Quad`) Guide](LANE_WEBRELAY_GUIDE.md)
- [Cargo Non-Intrusive Inspection (WCO UFF 2.0 & 3.0) Guide](CARGO_UFF_INTEGRATION.md)
- [Pluggable Runtime Extensions & Regional Packs Guide](PLUGGABLE_EXTENSIONS_GUIDE.md)
