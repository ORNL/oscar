# Status of Health

The OSCAR 4.5.18 Status of Health page gives operators one current-status row for every lane visible in the current Viewer scope. Open it with the **Status of Health** navigation item — identified by the **heart-pulse monitor icon** in the left navigation rail (or click **Highlight Status of Health Icon** inside **Guided Walkthrough** / **Help (`?`)** to spotlight it on screen).

> **Companion Video Guides:** Watch [Module 15 — Monitor Status of Health & Georeferenced Site Map (`15-status-of-health-and-site-map.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/15-status-of-health-and-site-map.mp4), [Module 37 — Triage Predictive Subsystem Health, Post-Maintenance Verification & Fleet Matrix (`37-predictive-subsystem-health.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/37-predictive-subsystem-health.mp4) ([WebVTT captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/37-predictive-subsystem-health.vtt)), and [Module 40 — Tune Predictive Maintenance Rules Visually & Run Zero-SSH Host Administration (`40-visual-diagnostic-rule-editor-and-host-admin-console.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/40-visual-diagnostic-rule-editor-and-host-admin-console.mp4) in [VIDEO_GUIDES.md](VIDEO_GUIDES.md#37-predictive-subsystem-health).

## Lane scope

- `/health/` lists every lane discovered from the configured nodes.
- `/health/?view=<key>` lists every lane assigned to that operational view.
- Invalid operational-view keys and views with no assigned lanes fail closed and show no lane telemetry.

Operational views are a presentation boundary, not an authorization mechanism. See [OPERATIONAL_VIEWS.md](OPERATIONAL_VIEWS.md) for configuration and security guidance.

## What each row shows

| Group | Meaning |
| --- | --- |
| RPM connection | **Online** or **Offline** from the RPM connection-status stream. **Waiting** means that the Viewer has not received a usable current value. |
| Camera connections | One indicator per configured FFmpeg camera. OSCAR 4.5.18 publishes an explicit connection value immediately on stream startup (with post-connect confirmation), reconnection failure, and shutdown, then coalesces unchanged background heartbeats to every 15 minutes while the driver is running. |
| Optional WebRelay lights & sound | Hidden when `webRelayConfig.enabled = false` (default). On enabled lanes, displays read-only `WebRelay (<mode>)` / `Offline` health chips for operators and a per-lane **Lights & Sound** control button for Administrators (see [LANE_WEBRELAY_GUIDE.md](LANE_WEBRELAY_GUIDE.md)). |
| Gamma high / gamma low / neutron high | **Fault**, **Clear**, or **Unknown** from the corresponding detector alarm-state telemetry. Missing or failed telemetry remains Unknown rather than appearing clear. |
| Tamper | **Fault**, **Clear**, or **Unknown** from the lane's tamper telemetry. |
| Extended occupancy | Active when the lane's canonical `occupancyStatus` remains occupied longer than the configured threshold. This status is model-independent across Rapiscan, Aspect, and RS350 RPMs. |
| Current occupancy | Elapsed time from the stable start timestamp in `occupancyStatus` for the occupancy currently in progress. |
| Last update | Local browser time at which the row last received connection or fault telemetry. |

Unknown or waiting connection or fault telemetry is intentionally not counted as healthy. A lane is healthy only when every expected RPM and camera has an explicit online value and each expected fault source has explicitly reported clear.

## Dashboard indicators

The dashboard shows a compact version of the same health snapshot beside every lane name:

| Indicator | Meaning |
| --- | --- |
| Antenna | RPM connection. Green is Online, red with a slash is Offline, and gray is Unknown. |
| Video camera | One icon for each configured camera, in camera-name order. Green is Online, red with a slash is Offline, and gray is Unknown. |
| `γ↑` / `γ↓` / `n↑` | Gamma-high, gamma-low, and neutron-high state. Red means active and gray means the current state is Unknown. Clear radiation faults are hidden to keep the lane card compact. |
| Warning triangle | Tamper state. Red means active and gray means Unknown. An active tamper also shows the existing clear-tamper action. |
| Timer | Extended occupancy. Red means the configured threshold has been exceeded and gray means occupancy telemetry is Unknown. |

Hover over a lane name or indicator for its label; assistive technology receives the same labels directly. The icons use both shapes and colors so color alone is not required. Selecting the card still opens Lane Details; keyboard users can select it with Enter or Space.

### Rapiscan tamper startup state

Rapiscan tamper messages are transition events, not a periodically repeated snapshot. A unit sends `TT` when a monitored door or power condition enters tamper and `TC` when that condition clears. The [DOE/PNNL Rapiscan maintenance guide](https://d5.pnnl.gov/sites/default/files/2023-02/RPM_Maint_Guide_Drawings.pdf) specifies that each is sent once for the corresponding power or cabinet-door transition.

By OSCAR policy, every newly established Rapiscan connection publishes a **Clear** tamper baseline before the driver begins processing device messages. This applies to initial startup and automatic reconnects. A subsequent `TT` from the RPM immediately replaces that baseline with **Fault**; a later `TC` restores **Clear**. The Viewer still treats a missing or unreadable tamper stream as **Unknown**. Test emulators may also send the protocol-valid current-state line on connection, but OSCAR no longer depends on that behavior to initialize tamper status.

## Current values and refresh interval

After lane discovery completes, Status of Health and Dashboard share one visibility-aware polling loop (mounted only on the active route and paused when `document.visibilityState === "hidden"`):

- **Bounded latest-state batching:** Fetches latest observations in batches of up to **50 health streams** (`HEALTH_QUERY_BATCH_SIZE = 50`) every **30 seconds** with at most **two concurrent requests** across configured nodes, scheduled round-robin. On a 50-lane / 100-camera site, that requires roughly 8 bounded requests every 30 seconds instead of per-stream MQTT feeds.
- **Fast index probes & request deadlines:** PostgreSQL resolves each eligible batch via `oscar_obs_latest` / indexed latest-row probes bounded by batch size rather than history depth. Each batch enforces a 10-second browser deadline; failed batches or missing observations transition to **Waiting**, and older observations cannot overwrite a newer state.
- **Minimal real-time listeners:** Dashboard retains only the gamma and neutron MQTT listeners needed for alarm audio (cleaned up on unmount). Extended occupancy schedules timers for the next exact threshold crossing rather than re-rendering every lane once per second, and clearing tamper queues an immediate post-command refresh.
- **Camera heartbeat cadence:** `FFMPEGSensor` publishes state transitions (connect, post-connect confirmation, disconnect) immediately and coalesces unchanged background heartbeats to once every **15 minutes** (30 ticks at 30-second intervals, emitting its first tick at 30 seconds) so every 30-minute staging window receives a fresh sample without high-rate heartbeat churn.
- **Detector data liveness (`30 s` silence window):** For radiation detectors (`gammaCounts`/`neutronCounts` on portals, or GPS/radiometric streams on mobile detectors), if a stopped or silent detector emits no frames for more than 30 seconds while its last `connectionStatus` still reads `true`, the lane transitions to **Offline** (lanes with no `connectionStatus` or data remain **Waiting**). Server-to-browser clock drift exceeding `2 s` is compensated from each node's HTTP `Date` header.

Connection, fault, and occupancy changes can take up to one 30-second refresh interval to appear. Once an active occupancy is observed, its elapsed timer advances locally between refreshes.

## Gateway TLS certificate expiration banner

The Status of Health page checks `GET /sensorhub/oscar/diagnostics/tls-status` on load and renders a localized (`en`, `es`, `fr`, `el`) warning banner at the top of `/health` **only** when the active gateway HTTPS certificate (`/run/secrets/tls_certificate.pem`) requires renewal:

- **Healthy (`> 30 days` remaining):** No banner is rendered so daily operations stay uncluttered.
- **Warning (`<= 30 days` remaining):** Amber advisory banner naming the exact expiration date and remaining days.
- **Critical (`<= 7 days` remaining or expired):** Red alert banner directing administrators to run `sudo bash oscar.sh refresh-tls` (Ubuntu Server 24.04) or `.\oscar.bat refresh-tls` (Windows 11).

Host-level `oscar.sh host-check` / `oscar.bat host-check` runs the matching `gateway-tls-cert` audit from the shell as well.

## Native UPS power status panel & global power-loss alert banner

When host UPS monitoring is enabled (`oscar.sh ups configure` on Ubuntu or `oscar.bat ups configure` on Windows), the Status of Health page polls `GET /sensorhub/oscar/diagnostics/ups-status` every `15 s` (visibility-aware) and renders a localized (`en`, `es`, `fr`, `el`) **UPS Status Panel** showing live power state (`ONLINE`, `ON_BATTERY`, `LOW_BATTERY`, `SHUTTING_DOWN`, `COMMS_LOST`, or `STALE`), battery charge %, estimated runtime, load %, and an expandable shutdown-policy summary. During any active outage, low-battery, shutdown, battery-fault, overload, communication-loss, or stale state, OSCAR Viewer also displays a compact single-row global `role="alert"` banner across every console route (polling every `5 s` while active). When UPS monitoring is unconfigured (`configured: false`), neither the `/health` panel nor the global banner renders anything. See [UPS_MONITORING_GUIDE.md](UPS_MONITORING_GUIDE.md) and [Video Guide #36](VIDEO_GUIDES.md#36-ups-monitoring-and-controlled-shutdown) for setup, dry-run verification, and `simulate` testing.

## Extended-occupancy threshold and automated `Code 9998` gamma alarm adjudication

Each lane configures a server-side **Extended Occupancy Threshold** (`extendedOccupancyThresholdMinutes`, `1` through `1440` minutes, default `1` minute) in Admin Console (`/admin/`) (**Lane Sensor System -> Extended Occupancy Threshold (min)**):

1. **Fault behavior (`Fault - Extended Occupancy`):** When a vehicle occupies a Rapiscan, Aspect, or RS350 lane for at least `extendedOccupancyThresholdMinutes`, the lane's `OccupancyStatusOutput` immediately publishes an `occupancyStatus` observation with `extendedOccupancyFault = true` and `alarmState = "Fault - Extended Occupancy"`. This activates the **Extended occupancy** indicator on the Status of Health page and Dashboard lane card and increments the lane's `Ext-Occ` fault count in National Statistics and Lane Reports. When the vehicle exits the lane, `occupancyStatus` returns to `Clear` (`isOccupied = false`, `extendedOccupancyFault = false`).
2. **Automatic adjudication of extended occupancy gamma alarms (`Code 9998: Extended Occupancy Gamma Alarm`):** When an occupancy that exceeded `extendedOccupancyThresholdMinutes` (or triggered an `Extended Occupancy` fault) completes with a **gamma-only alarm** (`gammaAlarm = true` and `neutronAlarm = false`), OSCAR automatically adjudicates the event prior to publication with disposition **`Code 9998: Extended Occupancy Gamma Alarm`** (`username = "AUTO"`, `secondaryInspectionStatus = "NONE"`, stamping `"extended-occupancy-gamma"` and `"code:9998"` onto `occupancy.adjudicatedIds`). The gamma-only extended occupancy alarm is suppressed from the active Dashboard alarm queue and browser notifications at `t = 0` while remaining fully searchable on the **Events** page (`Adjudication Code = 9998: Extended Occupancy Gamma Alarm`) and visible in **Event Details** and **Adjudication Reports**. Any extended occupancy that includes a **neutron alarm** (`Gamma-Neutron` or `Neutron`) is **never** auto-adjudicated and remains an active alarm requiring operator adjudication.

Operators can also adjust the local display threshold (`1` through `1440` minutes, default `1` minute) in **Extended occupancy threshold** on the Status of Health page for browser-side elapsed-timer highlighting without modifying server configuration, detector observations, adjudications, or reports.

## Predictive Subsystem Health ("Long-Term Status of Health")

Starting in OSCAR `v4.1.0`, the Status of Health page (`/health`) pairs real-time lane connectivity and active faults with a **Predictive Subsystem Health** console that tracks multi-day and multi-month degradation trends across portal detectors, cameras, OCR, mobile spectroscopic units, site networking, host hardware/storage, UPS power, and portal controllers.

- **How data is collected without slowing down OSCAR:** OSCAR aggregates bounded `O(1)` hourly statistics (mean, Welford variance / Fano ratio, streaming quantiles, fault counts, occupancy/speed summaries, and host/UPS snapshots) into compressed monthly shards under `<stateDir>/subsystem-health/`. Loading `/`, `/health`, `/lane-view`, or generating `SUBSYSTEM_HEALTH` reports opens **`0` DuckDB sessions** and adds **`0` PostgreSQL migrations or SQL indexes**. On upgraded multi-year sites, a single-threaded, memory-capped (`256 MB`, `<= 16 MiB` batches) background backfill worker hydrates historical months newest-first automatically while yielding to interactive queries.
- **Calm, Management-by-Exception `/lane-view` & Local-Time Diurnal Curve:** On individual lane views (`/lane-view`), Lane Events and Faults appear directly beneath Live Video and Charts while `Long-Term Subsystem Health` stays collapsed into a single quiet status bar whenever the lane is nominal (`0` active `MAINTENANCE`/`CRITICAL` issues). When an active maintenance or critical issue exists, a compact single-row warning strip appears above Events with one-click expansion to the trend charts. Diurnal stability renders as a plain-language conclusion chip plus a 24-hour **Local-Time Average Day Curve** over a `±10%` nominal band (with a `Local | UTC` toggle and an optional collapsed `Advanced: Day-by-Day Matrix` for multi-day inspection).
- **Automated Post-Maintenance Before/After Verification:** Logging a service annotation on `/health?tab=issues` or `/lane-view` (or importing an NMT Service Receipt) automatically pairs the repair timestamp against trailing 7-day pre-service and post-service rollups across `LANE`, `MOBILE`, `HOST`, and `NETWORK` scopes. Outcome chips (`Improved`, `Unchanged — Escalate`, `Worsened — Escalate`, `Pending 7d Window`) appear on `/health?tab=issues`, `/lane-view`, and `SUBSYSTEM_HEALTH` reports.
- **Cross-Site Fleet Benchmarking & Zero-SSH Host Administration (`/health?tab=fleet`, `/health?tab=infrastructure`):** Administrators compare voluntary de-identified `oscar-fleet-health-export-*.json` bundles offline (with a mandatory `HTTP 422` privacy redaction gate) alongside federated reliability roll-ups on `/health?tab=fleet` and `/national-view?tab=benchmark`. On `/health?tab=infrastructure`, the detached zero-`docker.sock` **Host Administration Console** (`oscar-host-admin.{sh,ps1}`) runs allowlisted UPS, TLS, archive, `host-check`, redacted container-log, device-discovery, Federation Hub, and CAS RPM Proxy actions directly from the browser. On Windows 11 + WSL 2 hosts, `/health?tab=infrastructure` also displays **Active `ext4`** and **Reclaimable slack** beneath the WSL VHDX allocation metric and exposes a Windows-only, cancelable **Compact WSL Virtual Disk...** (`wsl-vhdx-compact`) maintenance control that waits safely for active backups or locks to finish before compacting on AC power. On Ubuntu Linux hosts, `/health?tab=infrastructure` additionally surfaces `/boot` free space, pending Ubuntu OS and Docker CE security updates, reboot-required state, APT metadata staleness (preventing false-green status on air-gapped sites), and Ubuntu LTS EOL countdowns, and exposes Linux-only **Ubuntu OS & Docker Security Patching** actions (`os-patch-check`, cancelable wait-for-idle `os-patch-apply` with typed `PATCH` and TPM2/LUKS2 recovery-key guards, and `os-patch-export-manifest` for air-gapped offline bundles).
- **Inspecting active rules and parameters:** Open **Assessment Rules & Advisors** on `/health` (backed by `GET /sensorhub/oscar/diagnostics/rules`) to see every registered Layer 1 rule, its version, priority, enabled status, and each parameter's default, valid `[min, max]` range, unit, and active value.
- **Tuning, disabling, or hot-swapping rules & advisors (browser or Admin Console (`/admin/`)):** Administrators can upload upgrade-safe no-code **`diagnostics-rules.json`** tuning/toggle packs, custom Java **`SubsystemAssessmentRule` / `EquipmentDiagnosticAdvisor`** SPI `.jar` plugins, or combined `.zip` bundles directly in **`OSCAR Viewer -> Extensions -> Predictive Maintenance`** (`/extensions?tab=diagnostics`, persisted in `/var/lib/oscar/extensions/diagnostics/` across `oscar upgrade` with 1-click **Reset to Shipped Default**; see [Pluggable Runtime Extensions Guide](PLUGGABLE_EXTENSIONS_GUIDE.md#9-predictive-maintenance-rules--equipment-advisors-diagnostics)). Site admins can also set base overrides in Admin Console (`/admin/`) under **OSCAR Service -> `subsystemDiagnosticsConfig`** via `ruleParameterOverridesJson` and `disabledRuleIds`. For custom SPI plugin templates and driver telemetry contracts, see [`SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md) and [`PREDICTIVE_SUBSYSTEM_HEALTH_SPEC.md`](PREDICTIVE_SUBSYSTEM_HEALTH_SPEC.md).

### Shared Logic, False-Positive Guards & Smart Re-Arming

- **Cross-Lane Peer Normalization:** When at least `peerNormalizationMinLanes` (default `4`, clamped `2..20`) portal lanes have gamma data, OSCAR compares each lane against the site's hourly median (`p50`) and interquartile band (`p25–p75`) plus each day's site-median diurnal swing. Smaller sites fall back automatically to a rolling 7-day self-baseline.
- **Automatic False-Positive Suppressions:**
  - Hours tagged as benign rainfall washout (`DIAG-WEATHER-RAINFALL`) are excluded automatically from gamma diurnal, drift, alignment, and repeat Gamma High alerts.
  - Lanes involved in a site-wide AC power outage (`DIAG-POWER-LOSS-TAMPER`) are suppressed from single-lane tamper switch chatter (`DIAG-TAMPER-FLAP`).
  - Simultaneous multi-lane counter resets in the same UTC hour (`>= siteRolloverMinLanes`, default `3`) are treated as normal midnight rollovers or planned restarts rather than isolated controller faults.
- **Smart Re-Arming, Bulk Multi-Select Triage & Universal 4-Language Diagnostics:** Operators and administrators can **Snooze** (`24h`, `7d`, `30d`), **Defer to Maintenance (Hide from Dashboard)** (`DEFER_FOR_MAINTENANCE`), **Dismiss at Baseline**, or **Mark Resolved** (optionally logging a Before/After Service Annotation) either on a single indicator or across up to **`100` indicators atomically** via **Bulk Multi-Select Maintenance Triage** (`POST /sensorhub/oscar/diagnostics/subsystems/acknowledge-batch`) using row/group checkboxes, a sticky action toolbar, and grouped per-target service annotations. Every built-in maintenance headline, observed telemetry readout, operator impact, possible cause, recommended check, advisor label, weather notice, and Rules & Advisors entry is localized across all four OSCAR UI languages (`en`, `es`, `fr`, `el`).
  - **Defer to Maintenance (`DEFERRED_MAINTENANCE`):** Removes the indicator from the main Dashboard (`/`) exception strip indefinitely so gatehouse operators are not distracted while waiting on parts or scheduled service, while keeping the issue visibly open on `/health` until maintenance repairs it.
  - **Snooze & Dismiss at Baseline:** Snoozed indicators re-arm automatically when the timer expires. Snoozed, Deferred-to-Maintenance, and Dismissed indicators all immediately re-arm to `ACTIVE` (returning to the main Dashboard) if severity escalates (for example `ADVISORY -> MAINTENANCE` or `MAINTENANCE -> CRITICAL`) or if the observed rate doubles (`>= 2.0x` acknowledged baseline).
  - **Mark Resolved (`RESOLVE`):** Anchors future evaluation for that `(target, DTC)` strictly to new data recorded after `resolvedAt`. Pre-resolution history will not immediately re-trigger the alert; the indicator reappears (`RESOLVED -> ACTIVE`) only if the behavior returns in new post-resolution data and crosses the rule threshold again.

### How Each Long-Term Maintenance Indicator Works

#### Gamma Detectors & Weather

1. **Rainfall Radon Washout (`DIAG-WEATHER-RAINFALL` · `oscar.builtin.weather.rainfall-washout` · `ADVISORY`):**
   - **Logic:** Compares each hour against the median of up to `6` prior clean hours (`>= 2` required). Tags a rainfall event when gamma rises by at least `gammaRiseFactor` (`1.15x`) cohesively across all 4 channels (each channel `>= 1.10x`, max/min channel ratio `<= 1.35`) while neutrons remain flat (`|delta| < neutronFlatTolerancePct`, or `<= 0.4 nps` at low counts), and the elevation decays back below `1.05x` within `<= 8` hours (or is an active onset within `<= 4` hours). Separates temporary rain washout from permanent hardware drift and displays an informational weather banner on `/health` when rain occurred in the trailing `6` hours.
   - **Parameters:** `gammaRiseFactor` (`1.15`, `1.05..2.0`, `ratio`); `neutronFlatTolerancePct` (`10.0`, `2.0..50.0`, `%`).

2. **Gamma Diurnal Oscillation (`DIAG-GAMMA-DIURNAL` · `oscar.builtin.gamma.diurnal-oscillation` · `MAINTENANCE`):**
   - **Logic:** Across clean non-rainfall days in the trailing `7` days (`>= 12` valid hours/day), computes each day's peak-to-mean gamma swing `((max - mean) / mean) * 100` for gross gamma and each detector `g1..g4`, taking the largest swing. Flags a day when the swing exceeds `diurnalAmplitudeThresholdPct` **or** is `>= 3x` the site peer median swing (with a `>= 10%` floor). Fires when flagged days reach `minConsecutiveDays` consecutively or `minFlaggedDays` total in 7 days.
   - **Parameters:** `diurnalAmplitudeThresholdPct` (`20.0`, `5.0..80.0`, `%`); `minConsecutiveDays` (`3`, `1..7`, `days`); `minFlaggedDays` (`5`, `1..7`, `days`).

3. **Gamma Baseline Drift & Multi-Month Aging Ramp (`DIAG-GAMMA-DRIFT` · `oscar.builtin.gamma.baseline-drift` · `ADVISORY` / `MAINTENANCE`):**
   - **Logic (Two Horizons, clean non-rainfall hours only):**
     - *14-Day Step Shift:* Compares the recent 24h median (`>= 20` hours) against the prior 13-day median (`>= 12` hours). Fires when the shift reaches `shortTermShiftThresholdPct` (`15%`, `MAINTENANCE` at `maintenanceShiftThresholdPct` = `25%`) and holds across at least `75%` of recent 24h hours. Uses a two-sided Page-Hinkley onset detector to flag `postTamper = true` if a cabinet tamper occurred within `6` hours prior.
     - *45–180-Day Gradual PMT/HV Aging Ramp:* Normalizes each hour against the site's concurrent peer median (`gamma / p50`) over up to `180` days (`>= longTermMinCleanDays` clean days required). Compares earliest vs. latest 7-day medians (`>= longTermRampThresholdPct` = `8%`, `MAINTENANCE` at `>= 15%`) and splits the span into **4 contiguous quartiles** (`q0..q3`), requiring at least `2/3` monotonic steps in the drift direction with low reversal (`<= max(2%, 20% of shift)`) and progressive divergence by `q2`/`q3` so one-time steps and seasonal waves are rejected.
   - **Parameters:** `shortTermShiftThresholdPct` (`15.0`, `5.0..60.0`, `%`); `maintenanceShiftThresholdPct` (`25.0`, `10.0..80.0`, `%`); `longTermRampThresholdPct` (`8.0`, `3.0..40.0`, `%`); `longTermMinCleanDays` (`45`, `30..150`, `days`).

4. **Gamma Channel & Pillar Alignment (`DIAG-GAMMA-ALIGNMENT` · `oscar.builtin.gamma.channel-alignment` · `MAINTENANCE`):**
   - **Logic:** Over clean non-rainfall hours in the trailing `24` hours, checks each detector `g1..g4` against the median of its 3 sibling channels, and separately compares Master (`g1+g2`) against Slave (`g3+g4`). Fires when any single detector or pillar pair diverges by more than `gammaAlignmentDivergencePct` for at least `minDivergentHours24h` hours.
   - **Parameters:** `gammaAlignmentDivergencePct` (`20.0`, `5.0..75.0`, `%`); `minDivergentHours24h` (`12`, `3..24`, `hours`).

5. **Gamma HV Arcing, Ground Short & Repeated Gamma Low (`DIAG-GAMMA-HV-SHORT` · `oscar.builtin.gamma.hv-short-and-gl` · `MAINTENANCE` / `CRITICAL`):**
   - **Logic:** Evaluates trailing 24h hours (`>= 5` samples) for (a) bidirectional channel spikes (`> 1.5x` and `< 0.5x` mean in the same hour), (b) excess Fano variance-to-mean ratio (`> highFanoThreshold` standalone, or `> pairedFanoThreshold` paired with spikes), and (c) peer-gated stuck/dead scalers (channel `< 10%` of sibling median, or flat Fano `< 0.05` when siblings or site peers show normal Poisson variance `>= 0.35`). Also counts Gamma Low (`GL`) faults over `7d` and `24h`. Fires if abnormal hours reach `minBadHours24h` or `GL` faults reach `gammaLow7dThreshold` / `gammaLow24hThreshold`. Escalates to `CRITICAL` if stuck/dead `>= 3h`, bad `>= 12h`, Fano `> highFanoThreshold`, or `GL >= 6` in 24h.
   - **Parameters:** `highFanoThreshold` (`6.0`, `2.0..25.0`, `ratio`); `pairedFanoThreshold` (`3.0`, `1.5..15.0`, `ratio`); `minBadHours24h` (`6`, `1..24`, `hours`); `gammaLow7dThreshold` (`5`, `1..50`, `faults`); `gammaLow24hThreshold` (`3`, `1..30`, `faults`).

6. **Gamma Background Suppression (`DIAG-GAMMA-SUPPRESSION` · `oscar.builtin.gamma.background-suppression` · `ADVISORY`):**
   - **Logic:** Counts background suppression dips (`>= 10%` below running nominal EMA or 7-day rolling median) and sub-threshold gamma alarms (occupancy peak gamma below nominal alarm threshold) over `7` days. Fires only when **both** counts meet or exceed their thresholds, pointing to vehicle queueing/shielding depressing background updates.
   - **Parameters:** `minDipEvents7d` (`3`, `1..50`, `events`); `minSubThresholdAlarms7d` (`3`, `1..50`, `alarms`).

7. **Repeated Non-Rainfall Gamma High Faults (`DIAG-GAMMA-HIGH-REPEAT` · `oscar.builtin.gamma.high-fault-repeat` · `ADVISORY`):**
   - **Logic:** Excludes rainfall hours and counts quick-recovery Gamma High faults (returning within `+-5%` of nominal within 5 min; falls back to total Gamma High counts) over `7d` and `24h`. Fires when either threshold is met and calculates the dominant 8-hour UTC shift window (`00-08`, `08-16`, `16-24 UTC`) to reveal external X-ray/NII operating patterns.
   - **Parameters:** `gammaHigh7dThreshold` (`5`, `1..50`, `faults`); `gammaHigh24hThreshold` (`3`, `1..30`, `faults`).

8. **Seasonal & Year-over-Year Detector Stability (`DIAG-GAMMA-SEASONAL` · `oscar.builtin.gamma.seasonal-and-yoy` · `ADVISORY` / `MAINTENANCE`):**
   - **Logic (Multi-Year Bounded Closed-Month Cache, clean non-rainfall hours only):** Summarizes up to `120` monthly shards (`10` years) one closed month at a time (~`1.2 MiB` RAM for 50 lanes) into local **quiet pre-dawn (`02:00–05:00`)** and **midday/afternoon solar-peak (`12:00–16:00`)** monthly medians plus stationary **within-hour 1 Hz Fano** medians (never cross-year raw `Var/Mean`). Automatically stays silent on short-history deployments (`< 9` months) and evaluates 3 peer-gated pathways:
     - *Same-Month YoY Quiet Baseline Drift (`YOY_BASELINE_DRIFT`):* Compares `>= 2` matched calendar months `>= 12` months apart (`>= yoyBaselineDriftThresholdPct` = `10%`, `MAINTENANCE` at `>= 18%`; peer-suppressed on `>= 4`-lane sites when peers shift together).
     - *Annual Seasonal Amplitude & YoY Thermal Widening (`SEASONAL_AMPLITUDE` / `SEASONAL_AMPLITUDE_GROWTH`):* Measures annual peak-to-trough swing across `>= minMonthsForSeasonal` (`9`) clean months (`> seasonalAmplitudeThresholdPct` = `25%` and peer ratio `>= 2.0x` on multi-lane sites; `MAINTENANCE` at `>= 35%` or `>= 3.0x`) or `>= seasonalGrowthThresholdPct` (`8` percentage points) YoY widening.
     - *YoY Within-Hour 1 Hz Fano Degradation (`YOY_FANO_DEGRADATION`):* Detects rising summer/afternoon within-hour Fano (`>= yoyFanoAbsoluteFloor` = `1.60` AND YoY increase `>= yoyFanoDeltaThreshold` = `0.40` across `>= 2` matched months; `MAINTENANCE` at `>= 2.50` or delta `>= 0.80`).
   - **UI:** Rendered alongside the 24-hour Local-Time Diurnal Curve inside **Long-Term Subsystem Health** on `/lane-view` (`Seasonal & Year-over-Year Analysis`, with multi-year quiet-vs-peak baseline & YoY Fano SVG charts and Same-Month YoY table).
   - **Parameters:** `yoyBaselineDriftThresholdPct` (`10.0`, `4.0..40.0`, `%`); `seasonalAmplitudeThresholdPct` (`25.0`, `8.0..80.0`, `%`); `seasonalGrowthThresholdPct` (`8.0`, `3.0..30.0`, `%`); `yoyFanoDeltaThreshold` (`0.40`, `0.15..2.0`, `ratio`); `yoyFanoAbsoluteFloor` (`1.60`, `1.20..5.0`, `ratio`); `minMonthsForSeasonal` (`9`, `6..12`, `months`).

#### Neutron Detectors

9. **Neutron HV Corona & Moisture Discharge (`DIAG-NEUTRON-CORONA` · `oscar.builtin.neutron.corona-and-spikes` · `MAINTENANCE`):**
   - **Logic:** Over the trailing `7` days, triggers via either (a) single-channel neutron spike bursts (`>= 5x` siblings and `>= 5 nps`: at least `minChannelSpikes7d` across `>= 2` hours, or `singleHourSpikeThreshold` in one hour) or (b) anti-phase early-morning (`04:00–08:00 UTC`) peak neutron elevation exceeding `max(middayMean * morningCoronaRatio, middayMean + 0.8 nps)` across at least `minMorningCoronaDays` days (classic condensation/HV corona pattern).
   - **Parameters:** `minChannelSpikes7d` (`5`, `2..50`, `spikes`); `singleHourSpikeThreshold` (`8`, `3..50`, `spikes`); `morningCoronaRatio` (`1.35`, `1.1..5.0`, `ratio`); `minMorningCoronaDays` (`2`, `1..7`, `days`).

10. **Neutron Baseline & Fano Drift (`DIAG-NEUTRON-DRIFT` · `oscar.builtin.neutron.baseline-drift` · `ADVISORY` / `MAINTENANCE`):**
    - **Logic:** Over `14` days, triggers if either (a) recent 24h median (`>= 20h`) shifts from prior baseline (`>= 12h`, `> 0.1 nps`) by both `>= shiftThresholdPct` **and** `>= minAbsoluteDeltaNps` (filtering low-count integer noise), or (b) abnormal neutron Fano ratio (`> 3.0` or `< 0.15` when `mean >= 0.5 nps` and `>= 10` samples/h) persists for `>= abnormalFanoHoursThreshold` hours. Escalates to `MAINTENANCE` at `>= 40%` shift or Fano `> 5.0`.
    - **Parameters:** `shiftThresholdPct` (`25.0`, `10.0..100.0`, `%`); `minAbsoluteDeltaNps` (`0.30`, `0.05..5.0`, `nps`); `abnormalFanoHoursThreshold` (`24`, `6..168`, `hours`).

11. **Master-Pillar RF Gamma-to-Neutron Crosstalk (`DIAG-RF-GAMMA-NEUTRON` · `oscar.builtin.neutron.rf-gamma-crosstalk` · `MAINTENANCE`):**
    - **Logic:** Counts simultaneous (`<= 5 s`) gamma + neutron alarms over `7` days where Master-pillar neutron counts dominate Slave-pillar counts (`(n1 + n2) >= 4 * max(1, n3 + n4)`), indicating relay/strobe RF coupling rather than a real neutron source. Fires at `>= minEvents7d`.
    - **Parameters:** `minEvents7d` (`3`, `1..30`, `events`).

#### Tamper, Power, Occupancy, Camera & Mobile Units

12. **Cabinet Tamper Switch Chatter (`DIAG-TAMPER-FLAP` · `oscar.builtin.tamper.switch-chatter` · `ADVISORY`):**
    - **Logic:** Skips lanes experiencing site AC power loss (`DIAG-POWER-LOSS-TAMPER`). Fires when a single lane logs `>= minTransitions24h` tamper transitions in 24h with median active dwell `< maxMedianDwellSec` (separating loose switch chatter from multi-minute technician service).
    - **Parameters:** `minTransitions24h` (`5`, `2..100`, `transitions`); `maxMedianDwellSec` (`30.0`, `1.0..300.0`, `s`).

13. **Site AC Power Loss & Portal Backup Battery Survival (`DIAG-POWER-LOSS-TAMPER` · `oscar.builtin.power.tamper-and-battery-survival` · `CRITICAL`):**
    - **Logic:** Over `7` days, triggers `CRITICAL` on `site:power` when (a) `>= minSimultaneousLanes` lanes enter tamper within `<= 30 s`, (b) any lane sustains tamper `>= 1h` followed `5–9h` later by RPM comm loss (normal ~8h backup depletion), or (c) measured tamper-to-offline survival is `< shortBatterySurvivalThresholdMin` (aging backup battery).
    - **Parameters:** `minSimultaneousLanes` (`2`, `2..20`, `lanes`); `shortBatterySurvivalThresholdMin` (`120.0`, `15.0..360.0`, `min`).

14. **Occupancy, Speed Sensor & Alarm Rate Anomaly (`DIAG-OCC-SPEED-ANOMALY` · `oscar.builtin.occupancy.speed-and-alarm-anomaly` · `ADVISORY` / `MAINTENANCE`):**
    - **Logic:** Evaluates six lane checks: (1) dead occupancy sensor (online `>= 40h` over `48h`, `< 5%` offline, `0` occupancies while peer lanes averaged `>= 10/d`); (2) stuck every-occupancy alarming (`>= 5` occs/24h and alarming fraction `>= stuckAlarmRatio24h` — escalates to `MAINTENANCE`); (3) `< 1 s` ghost occupancies (`>= ghostOccupancy24hThreshold` in 24h and either `< 5/d` prior baseline or `>= 3x` baseline); (4) peer-gated missing speed (`>= 20` occs/7d and missing fraction `>= missingSpeedRatioThreshold`, suppressed on sites without speed sensors); (5) modal transit speed `> modalSpeedThresholdKph` (`>= 20` samples/7d, excluding `> 100 kph` photo-beam window artifacts); and (6) peer NORM-normalized 7d gamma alarm rate (`>= 50` occs and rate exceeds `min(25%, max(gammaAlarmRateThresholdPct, 2.2 * sitePeerMedian))`).
    - **Parameters:** `modalSpeedThresholdKph` (`16.0`, `5.0..60.0`, `kph`); `gammaAlarmRateThresholdPct` (`3.0`, `0.5..25.0`, `%`); `ghostOccupancy24hThreshold` (`20`, `5..200`, `occupancies`); `missingSpeedRatioThreshold` (`0.40`, `0.10..0.95`, `ratio`); `stuckAlarmRatio24h` (`0.85`, `0.50..1.00`, `ratio`).

15. **Camera RTSP Churn, Nighttime Optics & OCR Confidence (`DIAG-CAM-OPTICS-OCR` · `oscar.builtin.camera.optics-rtsp-and-ocr` · `MAINTENANCE`):**
    - **Logic:** Fires per lane when any of four conditions holds: (a) RTSP drops `>= cameraDrops24hThreshold` or offline seconds `>= cameraOfflineSec24hThreshold` in 24h; (b) nighttime `lowLumaPct >= 80%` across `>= 2` UTC nights in 7d; (c) recent 24h OCR P50 confidence drops to `<= ocrConfidenceDropRatio * prior6dMedian` (`>= 20` attempts, prior median `> 0.10`); or (d) WebRelay errors `>= webrelayErrors24hThreshold` in 24h.
    - **Parameters:** `cameraDrops24hThreshold` (`6`, `2..100`, `drops`); `cameraOfflineSec24hThreshold` (`900`, `60..43200`, `s`); `ocrConfidenceDropRatio` (`0.75`, `0.30..0.95`, `ratio`); `webrelayErrors24hThreshold` (`5`, `1..100`, `errors`).

16. **Mobile Spectroscopic Battery, Stabilization & Calibration (`DIAG-MOBILE-STAB-BATT` · `oscar.builtin.mobile.stabilization-and-battery` · `ADVISORY` / `MAINTENANCE`):**
    - **Logic:** Per mobile unit (`RS-350`, `Kromek D5`, etc.) over `30d`/`7d`, flags: (a) full-charge runtime `< minEstimatedRuntimeMin` or 30d decline `>= runtimeDecay30dThresholdPct`; (b) cold-start stabilization `p95 > maxStabilizationP95Sec`, `> 2x` prior baseline, or `>= 3` lock losses in 7d; (c) `|K-40 drift| >= maxK40DriftPct` or FWHM widening `>= 1.5` percentage points; or (d) `|RTC skew| > maxRtcSkewSec` or GPS fix loss `>= 50%` (`>= 20` samples). Escalates to `MAINTENANCE` at `< 360 min` runtime, `>= 35%` decay, `>= 5` lock losses, or `|K-40| >= 3%`.
    - **Parameters:** `minEstimatedRuntimeMin` (`480.0`, `60.0..1440.0`, `min`); `runtimeDecay30dThresholdPct` (`30.0`, `10.0..80.0`, `%`); `maxStabilizationP95Sec` (`300.0`, `30.0..1800.0`, `s`); `maxK40DriftPct` (`2.0`, `0.5..10.0`, `%`); `maxRtcSkewSec` (`30.0`, `5.0..600.0`, `s`).

#### Network, Host Server, UPS & Portal Controllers

17. **Correlated Multi-Lane Network Outage & Uplink Health (`DIAG-NET-CORRELATED-DROP` · `oscar.builtin.network.correlated-outage-and-uplink` · `MAINTENANCE` / `CRITICAL`):**
    - **Logic:** Site-wide (`site:network`) check triggering on: (a) `>= 3` lanes dropping offline within `<= 3 s` (7d); (b) host NIC speed drop (`>= 1000` to `<= 100 Mbps`), RX/TX errors+drops `>= nicErrors24hThreshold`, or `>= 3` carrier changes in 24h; (c) NTP offset `> ntpOffsetMsThreshold`; (d) Cargo UFF SMB `>= 5` errors or P95 latency `> uffSmbLatencyMsThreshold`; or (e) Zero-Trust tunnel drops `>= tunnelDrops24hThreshold` in 24h. Escalates to `CRITICAL` if `>= 5` lanes dropped together or a burst coincides with NIC degradation.
    - **Parameters:** `nicErrors24hThreshold` (`100`, `10..100000`, `packets`); `ntpOffsetMsThreshold` (`500.0`, `50.0..10000.0`, `ms`); `uffSmbLatencyMsThreshold` (`5000.0`, `500.0..60000.0`, `ms`); `tunnelDrops24hThreshold` (`6`, `2..100`, `drops`).

18. **Host SMART Wear, Thermal Throttling, Disk Burn & TLS Expiry (`DIAG-HOST-STORAGE-THERMAL` · `oscar.builtin.host.storage-thermal-and-tls` · `MAINTENANCE` / `CRITICAL`):**
    - **Logic:** Reads `/run/oscar-host-health/status.json`, gateway TLS status, and host disk history (least-squares linear burn projection to `85%`, requiring at least **`3.0 days` (`72 h`)** of trailing history over the 30-day window before projecting so short Day-1 upgrade/test deltas never trigger premature countdowns while immediate `>= 85%` capacity alerts remain active). Triggers on: (a) NVMe/USB wear `>= nvmeWearThresholdPct`, spare `<= 15%`, or media errors `> 0`; (b) CPU thermal throttling in `>= thermalThrottleHours24h` hours in 24h; (c) disk usage `>= diskUsedThresholdPct` or projected days to `85%` `<= diskProjectionDaysThreshold`; (d) verified backup age `> 48h` (when backup enabled); or (e) TLS expiry `<= tlsExpiryDaysThreshold`. Escalates to `CRITICAL` on media errors, wear `>= 90%`, spare `<= 10%`, disk `>= 90%` or `<= 7d` to 85%, or TLS `<= 7d`.
    - **Parameters:** `nvmeWearThresholdPct` (`80.0`, `50.0..99.0`, `%`); `diskUsedThresholdPct` (`85.0`, `60.0..98.0`, `%`); `diskProjectionDaysThreshold` (`30.0`, `3.0..180.0`, `days`); `thermalThrottleHours24h` (`3`, `1..24`, `hours`); `tlsExpiryDaysThreshold` (`30`, `3..90`, `days`).

19. **Host UPS Power Quality & Battery Runtime Decay (`DIAG-UPS-POWER-QUALITY` · `oscar.builtin.ups.power-quality-and-runtime` · `MAINTENANCE` / `CRITICAL`):**
    - **Logic:** Evaluates `/run/oscar-ups/status.json` and 30d host rollups for: (a) UPS `replaceBattery = true`; (b) brownouts (`< 105 V`) `>= brownouts30dThreshold` in 30d; (c) on-battery transfers `>= outages7dThreshold` in 7d or `>= 5` in 30d; or (d) 30d decline in full-charge (`>= 95%` charge) runtime `>= runtimeDecay30dThresholdPct`. Escalates to `CRITICAL` on `replaceBattery` or `>= 50%` runtime decay.
    - **Parameters:** `brownouts30dThreshold` (`5`, `1..100`, `events`); `outages7dThreshold` (`3`, `1..50`, `events`); `runtimeDecay30dThresholdPct` (`30.0`, `10.0..80.0`, `%`).

20. **Controller Configuration Drift, Mask Drop & Isolated Reboot (`DIAG-CONFIG-OR-REBOOT` · `oscar.builtin.controller.config-and-reboot` · `ADVISORY` / `MAINTENANCE`):**
    - **Logic:** Inspects `setupGamma`/`setupNeutron`, legacy `SG1..SN2`/`GX` daily files, and daily occupancy counters over `7` days for: (a) `SG2` detector channel mask reductions; (b) setup parameter changes (`nSigma`, fault limits, discriminators, hold-in, etc.); (c) isolated mid-day power cycles / counter resets (`> 120 min` from UTC midnight); and (d) controller midnight clock skew (`clockSkewMinutesThreshold`..`120 min` from UTC midnight on same-day resets). Explicitly ignores scrambled streams, normal first-vehicle arrivals on a new UTC day, and simultaneous resets across `>= siteRolloverMinLanes` lanes in the same UTC hour. Escalates to `MAINTENANCE` on any detector mask drop or `>= maintenanceReboots7dThreshold` isolated reboots in 7 days.
    - **Parameters:** `siteRolloverMinLanes` (`3`, `2..50`, `lanes`); `clockSkewMinutesThreshold` (`15.0`, `5.0..120.0`, `min`); `maintenanceReboots7dThreshold` (`3`, `2..20`, `reboots`).

### Maintenance Handoff & Closed-Loop Service Receipt (NMT)

OSCAR 4.5.18 provides an air-gap-safe **Maintenance Handoff & Closed-Loop Service Receipt** workflow directly inside the **Maintenance Issues** tab on `/health` so Central Alarm Station (CAS) operators, Local Maintenance Providers (LMPs), and external **National Maintenance Tracker (NMT)** systems can exchange structured diagnostic packages and repair closures without manual re-typing:

- **Outbound Maintenance Handoff (`org.oscar.maintenance-handoff` v1):** Export active, deferred, or individually selected issues as **multi-frame Alphanumeric QR codes (`OSCAR-MH:1:`)**, an **Ed25519-signed `.oscar-handoff.json` package**, a **flat `.csv` summary**, or via `GET /sensorhub/oscar/diagnostics/handoff/package`. Every handoff payload is cryptographically signed with the site's persistent Ed25519 key (`GET /sensorhub/oscar/diagnostics/handoff/public-key?format=pem`) and tags Training Sandbox (`:8444`) exports with `"sandboxMode": true` inside the signed payload so NMT receivers never open production work orders from practice drills.
- **Inbound Closed-Loop Service Receipt (`org.oscar.service-receipt` v1):** After LMP service is complete, operators and administrators import the NMT return receipt via **multi-frame QR (`OSCAR-SR:1:`)**, `.json` file upload, or `POST /sensorhub/oscar/diagnostics/handoff/import-receipt`. OSCAR runs a **Dry-Run Preview** showing every matched indicator and planned transition (`RESOLVE`, `DEFER_FOR_MAINTENANCE`, `SNOOZE_*`, `DISMISS_AT_BASELINE`, or `ANNOTATION_ONLY`) before applying, records Before/After Service Annotations, anchors post-repair evaluation cutoffs on `RESOLVE`, and guarantees safe idempotency via `receiptId`.
- **Developer Specification & Drop-In SDKs:** See [`NMT_INTEGRATION_GUIDE.md`](NMT_INTEGRATION_GUIDE.md) for the complete REST API, `OSCAR-MH:1:` / `OSCAR-SR:1:` QR wire protocol, Ed25519 pinning algorithm, all 20 `DIAG-*` work-order mappings, and drop-in TypeScript/Node.js, Python, and C#/.NET receiver SDKs in [`tools/nmt-handoff-sdk/`](../tools/nmt-handoff-sdk/README.md).

## Acceptance test

1. Open the unscoped `/health/` page and confirm every expected lane is present.
2. Open each required operational-view URL and confirm that only its assigned lanes are present.
3. Confirm the RPM and every configured camera become **Online** within one refresh interval after their modules start.
4. Stop and restart a test camera stream; verify **Offline** is reported during failure and **Online** returns within one refresh interval after reconnection.
5. Exercise approved detector test inputs for gamma high, gamma low, neutron high, and tamper, then verify each indicator moves from Clear to Fault and back within one refresh interval. Confirm unavailable fault telemetry shows Unknown, never Clear.
6. Set the extended-occupancy threshold to one minute, run a controlled occupancy beyond one minute on each installed RPM model, and verify the elapsed timer and fault indicator use the canonical lane occupancy status.
7. Reload the browser and verify the threshold persists and periodic status updates resume.
8. Confirm that an unavailable node or missing telemetry is shown as waiting/offline rather than healthy.
9. Repeat steps 3 through 8 using the compact indicators beside each lane on the dashboard. Confirm every expected camera has its own icon, clear fault icons remain hidden, active and Unknown states are distinguishable, and the lane card still opens Lane Details.
10. Leave the dashboard and then the Status of Health page open for at least two minutes each while watching server logs and container CPU. Expect requests containing no more than 50 health stream IDs, with no more than two health requests in flight, on entry and approximately every 30 seconds; confirm there are no per-stream latest-observation bursts or health-page MQTT feeds, no health listeners accumulate after navigating between pages, CPU returns to the site's normal steady state, and a controlled status change appears within one refresh interval.
11. For release validation, confirm a newly connected camera publishes an immediate `Online` status (with post-connect confirmation) and refreshes on the coalesced 15-minute background heartbeat cadence, while a stopped driver stops publishing and disconnects transition immediately to `Offline`.

Hardware fault tests must follow the site's approved procedures. Do not create an uncontrolled radiation, tamper, or traffic condition solely to exercise the interface.

## Troubleshooting

| Symptom | Checks |
| --- | --- |
| Lane is missing | Check node reachability, lane discovery, operational-view assignment, and the exact `?view=` key. |
| RPM remains Waiting | Verify the RPM driver exposes `connectionStatus`, the stream is reachable, and the Viewer can query its latest observation. |
| Camera remains Waiting | Confirm the lane generated the FFmpeg child, its `connectionStatus` datastream was discovered, and the initial connect / post-connect confirmation published. Check FFmpeg reconnect/heartbeat logs and deployed image if no observation exists. |
| Camera shows Offline | Verify RTSP host, port, credentials, codec/path, network reachability, and FFmpeg reconnect logs. |
| Fault remains Unknown | Confirm the expected detector or tamper datastream exists, its latest observation is readable, and the next per-node refresh completes. Unknown is deliberately not treated as Clear. |
| Rapiscan tamper remains Unknown while other values update | A current Rapiscan driver publishes Clear whenever it establishes the RPM connection. Confirm the child driver actually reconnected, its tamper datastream exists, the baseline observation is readable, and the deployment includes the connection-baseline fix. A later device `TT` must still change the state to Fault. |
| Fault never clears | Inspect the latest detector/tamper observations and confirm the source published the corresponding cleared state. |
| A recent change is not shown immediately | Wait for the next 30-second refresh. Health status can lag the source by up to one refresh interval. |
| Occupancy duration is missing or unexpected | Verify system clocks, confirm the Lane System publishes `occupancyStatus`, and check that the RPM's daily-file/status input reports both occupancy entry and exit. |
| Page is empty in a scoped URL | Confirm at least one lane carries that operational-view key. Empty and invalid views intentionally fail closed. |
| CPU remains high or every lane remains Waiting while the page is open | Check server logs for latest-observation batches of at most 50 stream IDs (`HEALTH_QUERY_BATCH_SIZE = 50`), no more than two concurrent health requests, a 10-second deadline for a stalled batch, and a refresh approximately every 30 seconds. Confirm `resultTime=latest` resolves through `oscar_obs_latest` / bounded index probes rather than full-history scans or per-stream health MQTT feeds. |
| CPU or thread count grows after RPM disconnects or reconnects | Confirm the deployment contains the current Rapiscan reader lifecycle. Each lane must have only one `Rapiscan-MessageReader`, the old reader must terminate before reconnect completes, and an end-of-stream must exit rather than repeatedly reopen the same input. Repeated unnamed `Thread-N` readers in `MessageHandler` indicate the older orphaned-reader implementation. |
