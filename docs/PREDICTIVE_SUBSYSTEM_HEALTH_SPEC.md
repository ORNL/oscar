# OSCAR `v4.1.0` Engineering Specification: Predictive Subsystem Health ("Check Engine Light" Diagnostics), Collapsed Exception Strip & Privacy-Preserving Fleet Reliability Export

- **Status:** Implemented Architecture Specification (`v4.1.0`)
- **Tracking:** [Milestone `#11`](https://github.com/ORNL/oscar/milestone/11) · [`ORNL/oscar#146`](https://github.com/ORNL/oscar/issues/146) · Parent Roadmap: [`ARCHITECTURAL_ROADMAP.md`](https://github.com/ORNL/oscar/blob/main/docs/ARCHITECTURAL_ROADMAP.md#81-planned-v410-track--predictive-subsystem-health-check-engine-light-diagnostics--collapsed-dashboard-exception-strip)
- **Developer & Driver Telemetry Contract Guide:** [`SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md) (`ORNL/osh-oakridge-modules`)
- **Target Repositories:** `ORNL/osh-oakridge-modules`, `ORNL/oscar-viewer`, `ORNL/oscar`, `ORNL/oscar-regression`, `ORNL/oscar-video-guides`

This document is the unified cross-repository engineering specification for OSCAR's `v4.1.0` holistic predictive maintenance and diagnostic layer. It defines the storage shards, bounded newest-first historical backfill worker, two-layer pluggable SPIs (`SubsystemAssessmentRule` + `EquipmentDiagnosticAdvisor`), 19-code Diagnostic Trouble Code (DTC) catalog, read-only host telemetry contract, REST API, streaming `SUBSYSTEM_HEALTH` report formats, voluntary privacy-preserving fleet reliability export, and UI `data-testid` contracts while preserving OSCAR's 50-lane / 10-year performance, storage, and security invariants.

---

## 1. Operational Goals & Non-Negotiable Architecture Invariants

### 1.1 Operational Problems Solved
Point-in-time faults (RPM offline, Tamper active, Gamma High) disappear the instant a transient glitch resolves, hiding slow-burn hardware and infrastructure failures across multi-year deployments:
1. **Radiation Portal Sensors (Rapiscan/TSA, Aspect Yantar, & Generic RPMs):** PMTs or HV power supplies whose gamma background tracks diurnal/seasonal ambient temperature, single-pillar/channel alignment divergence, slow PMT gain aging or post-tamper step shifts, HV arcing/voltage-divider shorts or stuck scalers, background suppression dips from vehicle queueing (`Hold-In`), neutron corona discharges and early-morning condensation oscillations, RF-induced Master-pillar simultaneous gamma+neutron alarms (red-strobe relay noise), benign rainfall (`Rn-222 -> Pb-214`) washout separation, flapping tamper switches vs. site-wide AC power loss / battery depletion, dirty/misaligned occupancy photo-eyes causing sub-1-second ghost occupancies, missing speed break-beam reads, excessive lane transit speed (`> 16 kph`), elevated nuisance gamma alarm rates (`> 3%`), and recurring external X-ray/NII interference triggering repeated Gamma High faults.
2. **Cameras, OCR & Edge Hardware:** Intermittent RTSP streams, dead IR illuminators or dirty lenses causing nighttime luminance collapse, bumped/out-of-focus cameras causing abrupt OCR confidence drops, and flaky WebRelay gate/alarm boards.
3. **Mobile Spectroscopic Devices (`RS-350`, `Kromek D5`/`D3S`, & `MDS`):** Lengthening cold-start stabilization times, mid-shift gain-lock drops, natural `K-40` (`1461 keV`) peak calibration drift, FWHM resolution broadening, aging Li-ion / MDS AGM battery runtime decay and LVD cutoffs, RTC clock skew, and GPS antenna/fix degradation.
4. **Site Network & External Integrations:** Correlated multi-lane dropouts caused by a shared Ethernet switch, fiber uplink, or power circuit (instead of spamming `N` separate RPM faults), silent NIC speed downgrades (`1000 -> 100 Mb/s`), rising packet errors, NTP clock drift, Cargo UFF SMB share latency/truncation, Zero-Trust tunnel churn, and expired/failing federated peer tokens.
5. **Host Computer, Storage & Power Electronics:** NVMe and USB backup SSD SMART wear and projected TBW endurance exhaustion, CPU thermal throttling inside hot guard booths, archive disk days-to-85% burn-rate forecasting, stale verified backups, expiring TLS certificates, UPS utility brownouts and full-charge battery runtime decay, and internal PostgreSQL/Parquet/JVM/DuckDB vital signs.

### 1.2 Non-Negotiable 50-Lane / 10-Year Scale & Security Invariants
Every implementation across `v4.1.0` enforces all eight invariants:
1. **Zero PostgreSQL Migrations & Zero Growing SQL Indexes:** Never add SQL tables or indexes to `oscar.obs` or `osg_*`. Persist bounded hourly rollups, DTC state, service annotations, and backfill checkpoints inside OSCAR's own state directory using atomic monthly compressed NDJSON shards (`<stateDir>/subsystem-health/rollups/{lanes,mobile,host}/YYYY-MM.ndjson.gz`) plus atomic JSON state files (`indicators.v1.json`, `annotations.v1.json`, `backfill-state.v1.json`) written via `0600` temp file + `ATOMIC_MOVE` (mirroring `UffShardIndexStore` and `DashboardAlarmReadStateStore`). Works identically across PostgreSQL, H2, Linux, Windows, Training Sandbox, and `oscar-usb-backup`.
2. **Zero Interactive DuckDB Sessions & Bounded Background Backfill:** Loading `/`, `/health`, `/lane-view`, `/national-view`, `/dashboards`, or generating `SUBSYSTEM_HEALTH` reports opens **`0` DuckDB sessions**. Historical cold-archive hydration runs strictly inside `SubsystemHealthBackfillWorker` on a single dedicated background daemon thread using single-parse read-only DuckDB (`threads=1`, `memory_limit='256MB'`, `preserve_insertion_order=false`) coordinated through `DuckDbResourcePolicy`'s background `"summary-backfill"` permit class, leaving 1 interactive DuckDB slot permanently reserved across 30-minute archive export boundaries.
3. **Bounded Memory (`O(1)` per lane/hour):** In-memory hourly accumulators use Welford's online mean/variance and streaming P2 quantile estimators (zero raw sample buffering). The hot RAM ring caches only the trailing `90` days of hourly buckets (`~12–18 MiB` for 50 lanes), paired with a bounded 4-month cold-shard LRU cache (invalidated automatically on write and mtime change) so periodic `180`-day drift evaluations never re-parse immutable closed months; older buckets stay on disk in compact `(laneUid, hour)`-sorted `.ndjson.gz` shards (`~2.4 MiB/month`, `~288 MiB` per 10 years at 50 lanes—`< 0.6%` of the raw `~50 GiB` Parquet archive—with raw-line UID pre-filtering for single-lane cold queries).
4. **Zero Container Daemon Socket Exposure:** Host SMART, CPU thermal, NIC, NTP, USB backup, and disk telemetry follow OSCAR's unidirectional, read-only bind-mount pattern (`./host-health:/run/oscar-host-health:ro`, overridable via `oscar.host.health.status.path` / `OSCAR_HOST_HEALTH_STATUS_FILE`) read with `LinkOption.NOFOLLOW_LINKS`, a `128 KiB` hard byte cap, and a `15 min` staleness threshold—mirroring `UpsStatusInspector` (`./ups:/run/oscar-ups:ro`).
5. **Evidence-First, Non-Definitive Copy:** Every DTC separates **Observed Telemetry** (`observedText`), **Possible Causes** (`possibleCauses[]`), **Recommended Checks** (`recommendedChecks[]`), **Operator Impact** (`operatorImpact`), and optional **Reachback Notes** (`reachbackNotes`)—never stating certainty for unmeasured physical causes.
6. **Two-Layer Pluggable Diagnostic Architecture:**
   - **Layer 1 (`SubsystemAssessmentRule` SPI & `SubsystemAssessmentRegistry`):** Equipment-agnostic detection rules (disconnects, correlated multi-lane dropouts, diurnal/thermal oscillations, benign rainfall `Rn-222 -> Pb-214` washout suppression, baseline drift/step changes, background suppression, tamper chatter vs. site-wide AC power loss, occupancy/speed/alarm-rate anomalies, camera/OCR/WebRelay, mobile spectroscopic, host/SMART/UPS/network) registered via built-in rules plus `java.util.ServiceLoader<SubsystemAssessmentRule>`. External plugins with `priority < 100` override built-in rules cleanly, administrators can suppress individual rules via `disabledRuleIds` or tune clamped thresholds via `ruleParameterOverridesJson`, and every emitted indicator records `ruleId` and `ruleVersion` provenance.
   - **Layer 2 (`EquipmentDiagnosticAdvisor` SPI):** Pluggable per-driver/equipment knowledge packs loaded via an explicit registry + `java.util.ServiceLoader<EquipmentDiagnosticAdvisor>` so any new or third-party sensor driver can attach concise hardware-aware checks without turning OSCAR into a single-vendor CMMS.
7. **Zero-Clutter Default UX & Collapsed-by-Default Lane Status:** Nominal sites see zero warning banners or gauge clutter. On `/`, `DEFAULT_DASHBOARD_WIDGET_VISIBILITY.laneStatus` defaults to **`false`** (collapsed), putting the **Active Alarm Table** immediately above the fold on 50-lane portals, while `CollapsedLaneExceptionStrip` renders live issue count pills (`camerasDown`, `rpmsOffline`, `tampersActive`, `activeMaintenanceCount`) inside the compact Lane Status header bar with 1-click expand (persisted per browser via `oscar.dashboardWidgetVisibility`).
8. **Air-Gap Safe, Zero-Phone-Home Privacy:** The Voluntary Fleet Reliability Export is strictly administrator-initiated, offline-exportable, allowlist-serialized, verified by an automated PII/IP/hostname/free-text redaction gate, and previewed before saving.

---

## 2. End-to-End Data Flow

```mermaid
flowchart TB
    subgraph Sources["Telemetry Sources (Zero Extra Polling)"]
        RPM["50 Portal Lanes<br/>(Gamma g1..g4, Neutron n1..n4, Occ, Tamper, Speed, EML)"]
        CAM["Cameras, OCR & WebRelay<br/>(RTSP, Luma, ISO Confidence, Relay Latency)"]
        MOB["Mobile Spectroscopic Units<br/>(RS-350 / Kromek D5 / D3S / MDS: Battery, Stab, K-40, FWHM, RTC, GPS)"]
        HOST["Read-Only Host Agents<br/>(/run/oscar-host-health/status.json + /run/oscar-ups/status.json)"]
        ENG["OSCAR Engine & Network<br/>(Archive Lag, PG XID, JVM Heap, SMB/Tunnel/Peer)"]
    end

    subgraph Accum["In-Memory O(1) Hourly Accumulators & Background Backfill"]
        A1["Per-Lane Welford + P2 Quantile Accumulator"]
        A2["Per-Mobile Session/Hour Accumulator"]
        A3["Host / Network / Correlated-Drop Accumulator"]
        BF["SubsystemHealthBackfillWorker<br/>(1 thread, 256MB DuckDB, summary-backfill permit)"]
    end

    subgraph Store["State-Dir Shards + 90-Day RAM Ring (Zero PG Migrations, Zero Interactive DuckDB)"]
        S1["rollups/lanes/YYYY-MM.ndjson.gz"]
        S2["rollups/mobile/YYYY-MM.ndjson.gz"]
        S3["rollups/host/YYYY-MM.ndjson.gz"]
        S4["indicators.v1.json (DTC State & Smart Re-Arm)"]
        S5["annotations.v1.json (Before/After Service Markers)"]
        S6["backfill-state.v1.json (Resumable Month Checkpoint)"]
    end

    subgraph Eval["Two-Layer Pluggable Evaluator (5-Min + Hourly)"]
        E1["Layer 1: SubsystemAssessmentRule SPI & Registry (Built-In + ServiceLoader)"]
        E2["Layer 2: EquipmentDiagnosticAdvisor SPI (6 Built-In + ServiceLoader)"]
        E3["Smart Re-Arming State Machine"]
    end

    subgraph Outputs["Unified Authenticated API -> 5 UI Surfaces + 3 Audience Exports"]
        UI1["/ Collapsed Lane Status Exception Strip (Operators)"]
        UI2["/health Check-Engine Console + Fleet Matrix Heatmap (Technicians)"]
        UI3["/lane-view Peer-Envelope & 24h Diurnal Heatmap + Service Markers"]
        UI4["/national-view Roll-Ups & /dashboards Maintenance Widget"]
        RPT["/report Streaming SUBSYSTEM_HEALTH Packet (PDF/CSV/JSON/XLSX)"]
        EXP["Voluntary De-Identified Fleet Reliability Export (NSDD / Vendors)"]
    end

    RPM & CAM --> A1
    MOB --> A2
    HOST & ENG --> A3
    A1 & BF --> S1
    A2 & BF --> S2
    A3 --> S3
    BF --> S6
    S1 & S2 & S3 --> Eval
    Eval --> S4
    S1 & S2 & S3 & S4 & S5 & S6 --> Outputs
```

### 2.1 Ten-Year Storage & Memory Budget

| Artifact (`<stateDir>/subsystem-health/...`) | Granularity | Records / Year (50 Lanes + 10 Mobile) | Hot 90-Day RAM Ring | 10-Year Disk Footprint (`.ndjson.gz`) |
| --- | --- | ---: | ---: | ---: |
| `rollups/lanes/YYYY-MM.ndjson.gz` | 1 compact JSON line / lane / UTC hour (sorted `(laneUid, hour)`, 3-decimal floats, zero defaults omitted) | `438,000` | `~108,000` buckets (`~12–18 MiB`) + bounded 4-month cold LRU | `~250–300 MiB` (`~2.4 MiB/mo`, `< 0.6%` of 10-yr Parquet) |
| `rollups/mobile/YYYY-MM.ndjson.gz` | 1 JSON line / active mobile / UTC hour | `~29,200` | `~7,200` buckets (`~1.2 MiB`) | `~1.5–3.0 MiB` |
| `rollups/host/YYYY-MM.ndjson.gz` | 1 JSON line / host / UTC hour | `8,760` | `2,160` buckets (`~0.5 MiB`) | `~0.8–1.5 MiB` |
| `indicators.v1.json` | Atomic JSON snapshot of active & historical DTCs | `~200–2,000` | `< 1 MiB` | `< 1 MiB` (backed up with state dir) |
| `annotations.v1.json` | Atomic JSON list of technician service annotations | `~100–500` | `< 0.5 MiB` | `< 0.5 MiB` (backed up with state dir) |
| `backfill-state.v1.json` | Atomic resumable checkpoint for newest-first historical backfill | `1` state file (`<= 120` month entries) | `< 64 KiB` | `< 64 KiB` (backed up with state dir) |

> **Zero PostgreSQL Impact:** `0` new tables, `0` schema migrations, `0` growing SQL indexes, `0` WAL amplification, and `0` interactive DuckDB sessions across all 10 years. Background historical backfill uses at most `1` single-threaded `256MB` DuckDB `"summary-backfill"` permit while running.

---

## 3. Exact Storage Shards & Read-Only Host Telemetry Contract

All persisted files under `<stateDir>/subsystem-health/` are written atomically using a sibling temp file (`0600`) followed by `Files.move(..., ATOMIC_MOVE, REPLACE_EXISTING)` with symlink rejection (`LinkOption.NOFOLLOW_LINKS`).

### 3.1 Lane Hourly Rollup Shards (`rollups/lanes/YYYY-MM.ndjson.gz`)
Computed incrementally in memory using **Welford's online algorithm** (exact mean & variance in `O(1)` RAM) and **P2 streaming quantile estimators** (`p50`, `p95` in `O(1)` RAM—zero raw sample buffering). Each gzipped NDJSON line records one lane-hour:

```json
{
  "schemaVersion": 1,
  "laneUid": "urn:osh:system:lane:lane-07",
  "laneLabel": "Lane07",
  "equipmentFamily": "RAPISCAN_RPM",
  "bucketHourUtc": "2026-12-02T15:00:00Z",
  "sampleCount": 3600,
  "gammaBgMean": 148.2,
  "gammaBgP50": 147.8,
  "gammaBgP95": 156.4,
  "gammaBgStddev": 12.9,
  "gammaFanoRatio": 1.12,
  "gammaChannelMeans": [122.0, 168.5, 121.4, 152.1],
  "neutronBgMean": 1.4,
  "neutronBgStddev": 1.18,
  "neutronChannelMeans": [0.35, 0.36, 0.34, 0.35],
  "occupancyCount": 42,
  "gammaAlarmCount": 1,
  "neutronAlarmCount": 0,
  "gammaNeutronAlarmCount": 0,
  "emlCode9999Count": 0,
  "occupancyDurationP50Sec": 7.4,
  "occupancyDurationP95Sec": 18.2,
  "ghostOccupancyLt1s": 0,
  "extendedOccupancyCount": 0,
  "speedModeKph": 11.0,
  "speedValidCount": 41,
  "speedMissingOrZero": 1,
  "speedMissingRatio": 0.02,
  "tamperTransitionCount": 0,
  "tamperActiveSeconds": 0,
  "gammaHighCount": 0,
  "gammaLowCount": 0,
  "neutronHighCount": 0,
  "neutronLowCount": 0,
  "rpmDisconnectCount": 0,
  "rpmOfflineSeconds": 0,
  "cameraDropCount": 0,
  "cameraOfflineSeconds": 0,
  "rtspReconnectCount": 0,
  "clipTimeoutCount": 0,
  "cameraLowLumaPct": 0.0,
  "ocrAttemptedCount": 38,
  "ocrValidIsoCount": 36,
  "ocrConfidenceP50": 0.94,
  "webrelayErrorCount": 0,
  "webrelayLatencyP95Ms": 14
}
```

### 3.2 Mobile Spectroscopic Rollup Shards (`rollups/mobile/YYYY-MM.ndjson.gz`)
Captures `RS-350`, `Kromek D5`/`D3S`, and `MDS` mobile detector hourly health:
- Identity: `deviceUid`, `label`, `deviceModel`, `firmwareVersion`, `bucketHourUtc`, `activeSeconds`.
- Battery & power aging: `batteryPctStart`, `batteryPctEnd`, `dischargeRatePctPerHr`, `estimatedFullRuntimeMin`, `chargeCycleCount`, `powerBrownoutResets`.
- Spectroscopic stabilization & calibration: `coldStartCount`, `coldStartStabP50Sec`, `coldStartStabP95Sec`, `stabLockLossCount`, `k40PeakDriftPct`, `energyResolutionFwhmPct`, `detectorTempCMean`, `detectorTempCMax`.
- Clock & GPS integrity: `rtcClockSkewMaxSec`, `gpsFixLossPct`, `gpsHdopP95`.

### 3.3 Host, Network, SMART, UPS & Engine Shards (`rollups/host/YYYY-MM.ndjson.gz`)
Captures one host-level record per UTC hour:
- Site network & clock: `correlatedLaneDropBursts`, `correlatedDropMaxLanes`, `nicLinkSpeedMbps`, `nicRxTxErrorsDelta`, `nicRxDroppedDelta`, `nicCarrierChangesDelta`, `ntpMaxOffsetMs`, `ntpUnsyncedMinutes`.
- External integrations: `uffSmbErrorCount`, `uffSmbLatencyP95Ms`, `uffIndexTruncationPct`, `tunnelReconnectCount`, `tunnelRttP95Ms`, `federationPeerErrorCount`, `webIdTimeoutCount`.
- Host hardware, SMART storage & UPS: `nvmeWearPctUsed`, `nvmeAvailableSparePct`, `nvmeMediaErrors`, `nvmeUnsafeShutdowns`, `nvmeTempCMax`, `nvmeProjectedEnduranceYrs`, `usbBackupWearPctUsed`, `hoursSinceVerifiedBackup`, `backupEnabled`, `diskUsedPct`, `projectedDaysTo85PctDisk`, `cpuTempCMax`, `cpuThermalThrottleDelta`, `upsOnBatteryEvents`, `upsOutageSeconds`, `upsInputVoltageMinV`, `upsBrownoutCount`, `upsFullChargeRuntimeMin`, `tlsCertDaysRemaining`.
- Engine vital signs: `archiveOldestStageMin`, `archiveParityRetryCount`, `pgXidHeadroomPct`, `pgDeadTupleRatio`, `overlayTableMb`, `jvmPostGcHeapFloorMb`, `jvmGcPauseP95Ms`, `duckdbWaitTimeoutCount`.

### 3.4 Atomic Indicator, Annotation & Backfill Checkpoint State
- **`indicators.v1.json`:** Stores active, snoozed, dismissed-at-baseline, and resolved DTC entries (`indicatorId`, `dtcCode`, `domain`, `severity`, `subsystemType`, `targetUid`, `targetLabel`, `equipmentFamily`, `ruleId`, `ruleVersion`, `advisorId`, `state`, `firstSeenAt`, `lastSeenAt`, `resolvedAt`, `occurrenceCount`, `windowDays`, `currentRateMetric`, `observedText`, `operatorImpact`, `possibleCauses[]`, `recommendedChecks[]`, `reachbackNotes`, `referenceTags[]`, `ack` metadata with `action`, `byUser`, `at`, `until`, `note`, `baselineRate`, `ackSeverity`, `rearmCount`, plus compact `sparkline` and `recentFaultTimestamps`).
- **`annotations.v1.json`:** Stores technician Before/After service records (`annotationId`, `scopeType`, `targetUid`, `targetLabel`, `serviceTimeUtc`, `category`, `summary`, `author`, `linkedIndicatorIds[]`).
- **`backfill-state.v1.json`:** Stores the resumable historical backfill checkpoint (`state`, `newestFirst`, `currentMonth`, `completedMonths[]`, `monthsCompleted`, `monthsTotal`, `observationsScanned`, `rollupsWritten`, `startedAt`, `updatedAt`, `completedAt`, `lastError`) so restarts or pauses never re-scan already completed UTC months.

### 3.5 Read-Only Host Telemetry Contract (`/run/oscar-host-health/status.json`)
Mirrors OSCAR's hardened `./ups:/run/oscar-ups:ro` unidirectional telemetry architecture:
- **Linux Collector (`dist/release/oscar-host-health.sh`):** Managed via `./oscar.sh host-health snapshot|status|install|uninstall|remove`. Installs a 5-minute `systemd` oneshot service + timer (`oscar-host-health.service` / `oscar-host-health.timer`) and atomically publishes `0644` JSON into `<installDir>/host-health/status.json` (`mktemp` + `chmod 0644` + `sync` + `mv -fT`, rejecting any symlink component). Probes `nvme smart-log -o json` / `smartctl -j` (timeout-bounded, non-blocking), `oscar-usb-backup` verified snapshot age & USB drive wear, `df -B1`, `/sys/class/thermal/thermal_zone*` + `/sys/class/hwmon/hwmon*`, `/sys/devices/system/cpu/cpu*/thermal_throttle/*`, `/sys/class/net/<iface>`, `chronyc tracking` / `timedatectl show-timesync` / `ntpq`, and `/etc/os-release`.
- **Windows Collector (`dist/release/oscar-host-health.ps1`):** Strict PowerShell 5.1 (`Set-StrictMode -Version 2.0`), managed via `.\oscar.bat host-health snapshot|status|install|uninstall|remove`. Installs a 5-minute `NT AUTHORITY\SYSTEM` Scheduled Task (`OSCAR-HostHealth`, automatically unregistering the legacy pre-4.6 `OSCAR-Host-Health-Monitor` task on upgrade/uninstall) and atomically publishes UTF-8 (no BOM) JSON via `WriteThrough` temp file + Win32 `MoveFileEx` (refusing reparse points, zero `cmd.exe /c` shell piping). Probes `Get-PhysicalDisk | Get-StorageReliabilityCounter`, `Get-Volume`, `Get-NetAdapter` / `Get-NetAdapterStatistics`, `w32tm /query /status`, best-effort `MSAcpi_ThermalZoneTemperature`, and USB backup verified snapshot age.
- **Container Mount & Reader Safety:** Mounted read-only into the `oscar` service as `./host-health:/run/oscar-host-health:ro` (with `/run/oscar-host-health` baked at `0555` in `dist/release/docker/oscar/Dockerfile` and `./host-health` pre-created by `oscar-setup.{sh,ps1}` on `init`/`start`/`restart`/`upgrade`). The JVM reads exclusively via `LinkOption.NOFOLLOW_LINKS` with a `128 KiB` hard byte cap and `15 min` staleness threshold—zero container daemon socket access.

Exact 24-field JSON snapshot schema (`/run/oscar-host-health/status.json`):
```json
{
  "schemaVersion": 1,
  "updatedAt": "2026-12-03T02:00:00Z",
  "osFamily": "Ubuntu 24.04 LTS",
  "ssdModel": "Samsung PM9A3",
  "nvmeWearPctUsed": 4.0,
  "nvmeAvailableSparePct": 100.0,
  "nvmeMediaErrors": 0,
  "nvmeUnsafeShutdowns": 2,
  "nvmeTempCMax": 39.0,
  "nvmeProjectedEnduranceYrs": 12.5,
  "usbBackupWearPctUsed": 1.0,
  "hoursSinceVerifiedBackup": 0.4,
  "backupEnabled": true,
  "diskUsedPct": 28.4,
  "diskUsedBytes": 140000000000,
  "diskTotalBytes": 500000000000,
  "cpuTempCMax": 52.0,
  "cpuThermalThrottleCount": 0,
  "nicLinkSpeedMbps": 1000,
  "nicRxTxErrors": 0,
  "nicRxDropped": 0,
  "nicCarrierChanges": 0,
  "ntpOffsetMs": 1.2,
  "ntpSynced": true
}
```

### 3.6 Bounded, Resumable, Newest-First Historical Rollup Backfill Worker
Upgraded multi-year `PARQUET_PRIMARY` deployments hydrate long-term diagnostic baselines automatically via `SubsystemHealthBackfillWorker` without blocking startup or starving interactive queries:
- **Single-Thread, Memory-Capped DuckDB Budget:** Runs strictly on one dedicated background daemon thread using single-parse read-only DuckDB queries configured with `SET threads = 1; SET memory_limit = '256MB'; SET preserve_insertion_order = false;`. Interactive HTTP requests (`/`, `/health`, `/lane-view`, `/national-view`, `/dashboards`, `/report`) still open **`0` DuckDB sessions**.
- **`DuckDbResourcePolicy` Coordination:** Acquires the background `"summary-backfill"` permit class whenever `sensorhub-datastore-postgis` is active, ensuring 1 interactive DuckDB slot stays permanently reserved across 30-minute archive export boundaries and yielding cleanly under contention.
- **Newest-First Bounded Batches & Resumable Checkpoints:** Processes sealed Parquet archives in descending UTC calendar-month order (`YYYY-MM`, capped by `backfillMaxMonths`, default `120` = 10 years, clamped `1..240`) so trailing 30–90 day trends appear first. Each DuckDB batch is capped at `<= 64` files and `~16 MiB` compressed Parquet bytes with `backfillInterBatchPauseMs` (`750 ms` default, clamped `0..10,000`) pauses and a startup warmup delay (`backfillInitialDelaySeconds`, `45 s` default, overridable via `oscar.subsystem.backfill.delay.sec` / `OSCAR_SUBSYSTEM_BACKFILL_DELAY_SEC`).
- **Non-Destructive Merge & Operator Control:** Checkpoints every completed month atomically to `backfill-state.v1.json`, preserves richer live-accumulated hourly rollups without overwriting them, seeds recent disconnect/tamper events for correlated outage evaluation, and supports administrator lifecycle control (`start`, `pause`, `resume`, `rebuild`) via `POST /sensorhub/oscar/diagnostics/backfill`.

---

## 4. Two-Layer Modular SPIs (`SubsystemAssessmentRule` & `EquipmentDiagnosticAdvisor`) & 19-Code DTC Catalog

For complete SPI authoring walkthroughs, driver telemetry field contracts, step-by-step plain-text indicator detection logic, tunable parameter bounds, and example plugins, see:
- **Developer & Algorithm Reference:** [`SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md) (`ORNL/osh-oakridge-modules`)
- **Operator & Technician Logic Guide:** [`STATUS_OF_HEALTH.md`](STATUS_OF_HEALTH.md#predictive-subsystem-health-long-term-status-of-health) (`ORNL/oscar`)

### 4.1 Layer 1: Pluggable `SubsystemAssessmentRule` SPI & `SubsystemAssessmentRegistry`
Package: `com.botts.impl.service.oscar.diagnostics.health.rule`

Layer 1 statistical detection logic is modularized behind the `SubsystemAssessmentRule` SPI and managed by `SubsystemAssessmentRegistry` so research teams, site engineers, and future sensor packs can tune, override, or add detection algorithms cleanly without forking OSCAR core:
- **Discovery & Priority Overrides:** Built-in rules register in `SubsystemAssessmentRegistry` at default priority `100`, supplemented at startup via `java.util.ServiceLoader<SubsystemAssessmentRule>`. Any external plugin registering with `priority < 100` overrides a built-in rule for the same `ruleId` or DTC code cleanly.
- **Safe Admin Tuning & Suppression (`SubsystemDiagnosticsConfig`):**
  - `disabledRuleIds`: disables specific built-in or plugin rules by `ruleId` without uninstalling JARs.
  - `ruleParameterOverridesJson`: applies per-rule numeric threshold overrides that are strictly validated and **clamped** within each rule's declared safe min/max bounds (out-of-range or malformed overrides fall back safely to clamped bounds or defaults).
- **End-to-End Provenance & Introspection:** Every emitted indicator carries `ruleId` and `ruleVersion` alongside Layer 2 `advisorId`. Authenticated users can inspect active rules, priorities, override status, and effective clamped parameters via `GET /sensorhub/oscar/diagnostics/rules`.

### 4.2 Layer 2: `EquipmentDiagnosticAdvisor` SPI
Package: `com.botts.impl.service.oscar.diagnostics.health.advisor`

```java
public interface EquipmentDiagnosticAdvisor {
    String advisorId();              // e.g. "rapiscan-rpm", "aspect-yantar", "mobile-spectroscopic", "camera-ocr", "host-ups", "generic-fallback"
    String displayName();            // human-readable advisor name
    List<String> supportedFamilies();// e.g. ["RAPISCAN_RPM", "TSA_RPM"]
    int priority();                  // lower wins; GenericEquipmentDiagnosticAdvisor uses Integer.MAX_VALUE
    boolean supports(EquipmentProfile profile);
    Optional<AdvisorGuidance> advise(DiagnosticContext ctx);
}
```

Advisors are loaded via an explicit built-in registry supplemented by `java.util.ServiceLoader<EquipmentDiagnosticAdvisor>` so external or third-party sensor drivers can register equipment-specific maintenance guidance cleanly:

| Priority | Built-In Advisor | `advisorId` | Matched Families / Signatures | Hardware-Aware Check Guidance |
| ---: | --- | --- | --- | --- |
| `10` | `RapiscanDiagnosticAdvisor` | `rapiscan-rpm` | `rapiscan`, `tsa`, `vm-250`, `pm-700`, `tm-850`, `ts-500`, Rapiscan RPM | Safety-first non-invasive operational awareness and qualified-technician escalation for gross-counting RPM portals: diurnal thermal gain swing & cabinet environment checks; post-tamper/slow baseline drift & channel balance review; exterior enclosure moisture/door-seal & high-voltage stability escalation; `Hold-In` vehicle-queue background suppression checks; early-morning condensation/corona awareness & secondary-inspection SOP reminders; Master-pillar strobe/relay RF crosstalk triage; 12V backup battery hold-up monitoring (~8h nominal, `< 2h` rapid dropout alert); occupancy/speed photo-beam obstruction, `> 16 kph` transit speed (`8 kph` target), `> 3%` gamma alarm review; adjacent X-ray/NII interference checks; and controller setup/mask/clock/reboot review. |
| `20` | `AspectDiagnosticAdvisor` | `aspect-yantar` | `aspect`, `yantar`, `tsm` | RS-485 bus / COM-port adapter / cable shielding & latency; `PVC-01M` control panel parameters (`VAR/BCGR` discriminators), `BDS-G`/`BDN` amplitude spectra & protective grounding loop; `Yantar-1A`/`1Zh`/`2P2` occupancy sensor alignment; internal backup battery capacity (`>= 75%`). |
| `30` | `MobileSpectroscopicDiagnosticAdvisor` | `mobile-spectroscopic` | `rs350`, `rs-350`, `kromek`, `d5`, `d3s`, `mds`, `mobile` | Li-ion pack / MDS AGM battery capacity & LVD cutoff; crystal/SiPM/PMT thermal equilibrium, gain stabilization lock & `K-40`/FWHM calibration; NTP/host clock sync & GPS antenna sky view. |
| `40` | `CameraAndOcrDiagnosticAdvisor` | `camera-ocr` | `camera`, `ffmpeg`, `rtsp`, `ocr`, `webrelay` | IR illuminator & lens fouling/obstruction checks on nighttime luminance collapse; camera aim/focus/mount movement & lighting on OCR confidence drops; PoE switch port, cabling & WebRelay controller health. |
| `50` | `HostAndUpsDiagnosticAdvisor` | `host-ups` | `host`, `ups`, `storage`, `network` | Shared Ethernet switch, fiber uplink, or lane power circuit triage on correlated multi-lane drops; NVMe/USB SMART wear, thermal throttling, disk burn rate, stale backups, TLS expiry, UPS brownouts & runtime decay. |
| `MAX` | `GenericEquipmentDiagnosticAdvisor` | `generic-fallback` | Always matches (`supports == true`) | Clean, equipment-agnostic telemetry guidance for any unrecognized or third-party sensor driver. |

### 4.3 Complete 19-Code DTC Catalog

Each DTC maps 1:1 to a built-in Layer 1 `SubsystemAssessmentRule` (`version = 4.1.0`, `priority = 100`) whose parameters can be inspected via `GET /sensorhub/oscar/diagnostics/rules` and tuned via `SubsystemDiagnosticsConfig.ruleParameterOverridesJson` (clamped safely to declared bounds). For the complete step-by-step plain-text explanation of every indicator's logic, suppression rules, and parameters, see [`STATUS_OF_HEALTH.md`](STATUS_OF_HEALTH.md#how-each-long-term-maintenance-indicator-works) and [`SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md#how-each-long-term-maintenance-indicator-works-logic-gating--parameters).

| DTC Code | Domain | Default / Escalated Severity | SubsystemType | Trigger Logic & Key Tunable Parameters |
| --- | --- | --- | --- | --- |
| `DIAG-GAMMA-DIURNAL` | `SENSORS` | `MAINTENANCE` | `GAMMA` | Clean non-rainfall daily peak-to-mean gamma swing `> 20%` (`diurnalAmplitudeThresholdPct`) OR `>= 3x` site peer median (`>= 10%` floor) across `>= 3` consecutive days (`minConsecutiveDays`) or `>= 5/7` days (`minFlaggedDays`), reporting peak UTC hours and affected channels. |
| `DIAG-GAMMA-DRIFT` | `SENSORS` | `ADVISORY` / `MAINTENANCE` | `GAMMA` | Dual-horizon clean-hour detector: (1) 14d sustained step shift `>= 15%` (`shortTermShiftThresholdPct`) / `>= 25%` (`maintenanceShiftThresholdPct`) across `>= 75%` of recent 24h with Page-Hinkley onset localization and 6h `postTamper` correlation; (2) 45–180d (`longTermMinCleanDays = 45`) peer-normalized slow aging ramp `>= 8%` (`longTermRampThresholdPct`, `MAINTENANCE >= 15%`) verified across 4 contiguous quartile intervals. |
| `DIAG-GAMMA-ALIGNMENT` | `SENSORS` | `MAINTENANCE` | `GAMMA` | Single gamma detector (`g1..g4`) diverges `> 20%` (`gammaAlignmentDivergencePct`) from its 3 siblings' median OR Master (`g1+g2`) vs. Slave (`g3+g4`) diverges `> 20%` across `>= 12h` (`minDivergentHours24h`) in 24h (rainfall hours excluded). |
| `DIAG-GAMMA-HV-SHORT` | `SENSORS` | `MAINTENANCE` / `CRITICAL` | `GAMMA` | Bidirectional channel spikes (`>1.5x` and `<0.5x`), excess Fano (`> 6.0` `highFanoThreshold`, or `> 3.0` `pairedFanoThreshold` with spikes), peer-gated stuck/dead scaler (`< 10%` of siblings or flat Fano `< 0.05` vs. Poisson peers) across `>= 6h/24h` (`minBadHours24h`), OR repeated Gamma Low faults (`>= 5/7d` `gammaLow7dThreshold`, `>= 3/24h` `gammaLow24hThreshold`). `CRITICAL` if stuck `>= 3h`, bad `>= 12h`, Fano `> 6.0`, or `GL >= 6/24h`. |
| `DIAG-GAMMA-SUPPRESSION` | `SENSORS` | `ADVISORY` | `GAMMA` | Repeated `>= 10%` background suppression dips (`minDipEvents7d = 3`) paired with `>= 3` sub-threshold gamma alarms (`minSubThresholdAlarms7d = 3`) in 7d. |
| `DIAG-GAMMA-HIGH-REPEAT` | `SENSORS` | `ADVISORY` | `GAMMA` | `>= 5` (`gammaHigh7dThreshold`) non-rainfall quick-recovery Gamma High faults in 7d (or `>= 3` in 24h `gammaHigh24hThreshold`) returning within `+-5%` of nominal within 5 min, with 8-hour UTC shift-window clustering %. |
| `DIAG-NEUTRON-CORONA` | `SENSORS` | `MAINTENANCE` | `NEUTRON` | Single-channel He-3 spike bursts (`>= 5x` siblings: `minChannelSpikes7d = 5` across `>= 2h`, or `singleHourSpikeThreshold = 8` in 1h) OR early-morning (`04:00–08:00 UTC`) anti-phase elevation `>= 1.35x` midday (`morningCoronaRatio`, `+0.8 nps` floor) across `>= 2` days (`minMorningCoronaDays`). |
| `DIAG-NEUTRON-DRIFT` | `SENSORS` | `ADVISORY` / `MAINTENANCE` | `NEUTRON` | Sustained 14d neutron shift `>= 25%` (`shiftThresholdPct`) with `>= 0.30 nps` floor (`minAbsoluteDeltaNps`) OR abnormal Fano (`> 3.0` or `< 0.15`) across `>= 24h` (`abnormalFanoHoursThreshold`). `MAINTENANCE` at `>= 40%` shift or Fano `> 5.0`. |
| `DIAG-RF-GAMMA-NEUTRON` | `SENSORS` | `MAINTENANCE` | `NEUTRON` | `>= 3` (`minEvents7d`) simultaneous (`<= 5 s`) gamma+neutron alarms in 7d where Master-pillar neutron counts dominate (`(n1+n2) >= 4 * max(1, n3+n4)`). |
| `DIAG-WEATHER-RAINFALL` | `SENSORS` | `ADVISORY` | `GAMMA` | All-channel cohesive gamma rise `>= 1.15x` (`gammaRiseFactor`) with flat neutrons (`\|delta\| < 10%` `neutronFlatTolerancePct`) and `<= 8h` decay tail (or active `<= 4h` onset); suppresses false hardware drift/diurnal/alignment/GH alerts during rain. |
| `DIAG-TAMPER-FLAP` | `SENSORS` | `ADVISORY` | `TAMPER` | Single-lane `>= 5` tamper transitions in 24h (`minTransitions24h`) with median dwell `< 30 s` (`maxMedianDwellSec`); automatically suppressed on lanes experiencing site AC power loss. |
| `DIAG-POWER-LOSS-TAMPER` | `HOST` | `CRITICAL` | `UPS` | Simultaneous tampers across `>= 2` lanes (`minSimultaneousLanes`) within `<= 30 s`, sustained tamper (`>= 1h`) followed 5–9h later by RPM comm loss, OR measured backup survival `< 120 min` (`shortBatterySurvivalThresholdMin`). |
| `DIAG-OCC-SPEED-ANOMALY` | `SENSORS` | `ADVISORY` / `MAINTENANCE` | `OCCUPANCY` | Dead occupancy sensor (`0` occ/48h online vs. active peers `>= 10/d`), stuck every-occupancy alarming (`>= 85%` `stuckAlarmRatio24h` -> `MAINTENANCE`), ghost `< 1 s` (`>= 20/24h` `ghostOccupancy24hThreshold`), peer-gated missing speed (`>= 40%` `missingSpeedRatioThreshold`), modal speed `> 16 kph` (`modalSpeedThresholdKph`, `> 100 kph` excluded), or peer NORM-scaled gamma alarm rate (`> 3%` `gammaAlarmRateThresholdPct`). |
| `DIAG-CAM-OPTICS-OCR` | `SENSORS` | `MAINTENANCE` | `CAMERA` | `>= 6` camera drops/24h (`cameraDrops24hThreshold`), offline `>= 900 s` (`cameraOfflineSec24hThreshold`), nighttime `lowLumaPct >= 80%` across `>= 2` nights, OCR P50 drop to `<= 0.75x` baseline (`ocrConfidenceDropRatio`, `>= 20` attempts), or `>= 5` WebRelay errors/24h (`webrelayErrors24hThreshold`). |
| `DIAG-MOBILE-STAB-BATT` | `SENSORS` | `ADVISORY` / `MAINTENANCE` | `MOBILE` | Mobile runtime `< 480m` (`minEstimatedRuntimeMin`) or `>= 30%` 30d decay (`runtimeDecay30dThresholdPct`), stabilization `p95 > 300 s` (`maxStabilizationP95Sec`) / `> 2x` baseline / `>= 3` lock losses, `\|K-40\| >= 2.0%` (`maxK40DriftPct`), FWHM `+1.5pp`, `RTC > 30 s` (`maxRtcSkewSec`), or GPS loss `>= 50%`. `MAINTENANCE` at `< 360m`, `>= 35%` decay, `>= 5` lock losses, or `\|K-40\| >= 3%`. |
| `DIAG-NET-CORRELATED-DROP` | `NETWORK` | `MAINTENANCE` / `CRITICAL` | `NETWORK` | `>= 3` lanes dropping offline within `<= 3 s`, NIC downgrade (`1000 -> 100 Mbps`) / `>= 100` errors (`nicErrors24hThreshold`) / `>= 3` carrier changes, NTP `> 500 ms` (`ntpOffsetMsThreshold`), Cargo UFF SMB `>= 5` errors / `> 5000 ms` (`uffSmbLatencyMsThreshold`), or `>= 6` tunnel drops/24h (`tunnelDrops24hThreshold`). `CRITICAL` if `>= 5` lanes or burst + NIC failure. |
| `DIAG-HOST-STORAGE-THERMAL` | `HOST` | `MAINTENANCE` / `CRITICAL` | `STORAGE` | NVMe/USB wear `>= 80%` (`nvmeWearThresholdPct`) / spare `<= 15%` / media errors `> 0`, CPU throttle `>= 3h/24h` (`thermalThrottleHours24h`), disk `>= 85%` (`diskUsedThresholdPct`) or projected `<= 30d` to 85% (`diskProjectionDaysThreshold`, requiring `>= 3.0d` / `72h` trailing history before projecting), stale verified backup `> 48h`, or TLS `<= 30d` (`tlsExpiryDaysThreshold`). `CRITICAL` on media errors, wear `>= 90%`, spare `<= 10%`, disk `>= 90%` / `<= 7d`, or TLS `<= 7d`. |
| `DIAG-UPS-POWER-QUALITY` | `HOST` | `MAINTENANCE` / `CRITICAL` | `UPS` | UPS `replaceBattery=true`, brownouts `>= 5/30d` (`brownouts30dThreshold`), on-battery transfers `>= 3/7d` (`outages7dThreshold`) or `>= 5/30d`, or full-charge runtime decay `>= 30%` (`runtimeDecay30dThresholdPct`). `CRITICAL` on `replaceBattery` or `>= 50%` decay. |
| `DIAG-CONFIG-OR-REBOOT` | `SENSORS` | `ADVISORY` / `MAINTENANCE` | `CONTROLLER` | `SG2` detector mask reduction, controller setup parameter edits, isolated mid-day power cycle / counter reset (`> 120m` from UTC midnight), or controller midnight clock skew `> 15m` (`clockSkewMinutesThreshold`); filters scrambled streams, normal dawn arrivals, and simultaneous `>= 3`-lane rollovers (`siteRolloverMinLanes`). `MAINTENANCE` on mask drop or `>= 3` isolated reboots/7d (`maintenanceReboots7dThreshold`). |

### 4.4 Core Detection Algorithms & Smart Re-Arming Predicate
All thresholds live under `OSCARServiceConfig.diagnosticsConfig` with conservative, field-tested defaults:
1. **Cross-Lane Peer-Median Normalization (`PeerBaselineNormalizer`):** Computes site-wide hourly median $M_h$ and interquartile band $[Q_{25,h}, Q_{75,h}]$ across online portal lanes; automatically falls back to each lane's own trailing `30–90 d` self-baseline (`peerMode: "SELF_BASELINE"`) on small sites (`< 4` active lanes).
2. **Benign Rainfall Washout Filter (`DIAG-WEATHER-RAINFALL`):** Detects site-wide concerted gamma rise (`>= 15%`) with `~2–4 h` `Rn-222 -> Pb-214` decay tail and flat neutrons (`|delta| < 10%`), emitting an informational `activeWeatherNotice` and suppressing false `DIAG-GAMMA-DRIFT` / `DIAG-GAMMA-HIGH-REPEAT` hardware maintenance alerts during the precipitation window.
3. **Diurnal Thermal Tracking, Alignment & Page-Hinkley Drift:** Separates whole-lane diurnal thermal oscillations (`DIAG-GAMMA-DIURNAL`), single-detector/pillar divergence (`DIAG-GAMMA-ALIGNMENT`), and two-sided Page-Hinkley step changes (`DIAG-GAMMA-DRIFT`, annotating `postTamper=true` when preceded within 6h by cabinet tamper).
4. **Smart Re-Arming Predicate:**
   - `SNOOZED` indicators automatically return to `ACTIVE` once `now >= ack.until`.
   - Both `SNOOZED` and `DISMISSED_AT_BASELINE` indicators immediately re-arm to `ACTIVE` (incrementing `ack.rearmCount`) whenever `currentRateMetric >= 2.0 * max(ack.baselineRate, 1.0)` OR `severityRank(currentSeverity) > severityRank(ackSeverity)`.
   - Distinct DTC codes on the same lane are tracked independently so dismissing one code never masks another.

---

## 5. Exact REST API & Streaming Report Contracts (`ORNL/osh-oakridge-modules`)

All `/sensorhub/oscar/diagnostics/*` endpoints enforce `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Content-Type: application/json; charset=UTF-8`, `?view=<scope>` operational-view filtering, and RBAC (`viewer` read-only; `operator`/`admin` acknowledge & service annotations; `admin` historical backfill control & fleet export).

### 5.1 `GET /sensorhub/oscar/diagnostics/subsystems`
Query params: `domain=ALL|SENSORS|NETWORK|HOST`, `view=<scope>`, `includeDismissed=false|true`, `windowDays=30` (clamped `1..365`). Auth: `hasValidInteractiveUserRole`.

```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-12-03T02:00:00Z",
  "windowDays": 30,
  "activeWeatherNotice": null,
  "exceptionStrip": {
    "camerasDown": 0,
    "rpmsOffline": 0,
    "tampersActive": 0,
    "activeMaintenanceCount": 1,
    "criticalMaintenanceCount": 0,
    "advisoryCount": 0,
    "mobileWarningsCount": 0,
    "hostWarningsCount": 0,
    "affectedSummary": [
      {
        "type": "MAINTENANCE_DTC",
        "targetUid": "urn:osh:system:lane:lane-07",
        "label": "Lane07",
        "domain": "SENSORS",
        "subsystemType": "GAMMA",
        "laneView": "/lane-view?name=Lane07",
        "severity": "MAINTENANCE",
        "dtcCode": "DIAG-GAMMA-DIURNAL",
        "since": "2026-12-02T18:12:00Z"
      }
    ]
  },
  "fleetMatrix": {
    "days": ["2026-11-19", "..."],
    "rows": [
      {
        "targetUid": "urn:osh:system:lane:lane-07",
        "label": "Lane07",
        "domain": "SENSORS",
        "equipmentFamily": "RAPISCAN_RPM",
        "dailyStates": ["OK", "OK", "ADVISORY", "MAINTENANCE"]
      }
    ]
  },
  "correlatedOutageGroups": [
    {
      "groupId": "burst-2026-12-02T14:22:01Z",
      "occurredAt": "2026-12-02T14:22:01Z",
      "affectedLaneUids": ["urn:osh:system:lane:lane-01", "..."],
      "affectedLaneLabels": ["Lane01", "Lane02", "Lane03"],
      "durationSeconds": 18,
      "summary": "3 lanes dropped offline within 2s — check shared Ethernet switch, fiber uplink, or lane power circuit."
    }
  ],
  "mobileUnits": [
    {
      "deviceUid": "urn:osh:mobile:rs350-01",
      "label": "RS350-Unit01",
      "deviceModel": "RS-350",
      "firmwareVersion": "2.4.1",
      "status": "OK",
      "estimatedFullRuntimeMin": 510,
      "batteryDecayMinPer30d": -8.2,
      "coldStartStabP50Sec": 72,
      "coldStartStabP95Sec": 140,
      "k40PeakDriftPct": 0.4,
      "energyResolutionFwhmPct": 7.1,
      "rtcClockSkewMaxSec": 1.2,
      "gpsFixLossPct": 0.0,
      "runtimeSparkline": [540, 532, 525, 518, 510]
    }
  ],
  "hostSnapshot": {
    "configured": true,
    "available": true,
    "stale": false,
    "updatedAt": "2026-12-03T02:00:00Z",
    "nvmeWearPctUsed": 4.0,
    "nvmeAvailableSparePct": 100.0,
    "nvmeMediaErrors": 0,
    "usbBackupWearPctUsed": 1.0,
    "hoursSinceVerifiedBackup": 0.4,
    "diskUsedPct": 28.4,
    "projectedDaysTo85PctDisk": 412,
    "cpuTempCMax": 52.0,
    "cpuThermalThrottleDelta": 0,
    "nicLinkSpeedMbps": 1000,
    "ntpMaxOffsetMs": 1.2,
    "tlsCertDaysRemaining": 240,
    "upsStatus": "ONLINE"
  },
  "indicators": [
    {
      "indicatorId": "8f74d3d2-...",
      "dtcCode": "DIAG-GAMMA-DIURNAL",
      "domain": "SENSORS",
      "severity": "MAINTENANCE",
      "subsystemType": "GAMMA",
      "targetUid": "urn:osh:system:lane:lane-07",
      "targetLabel": "Lane07",
      "equipmentFamily": "RAPISCAN_RPM",
      "ruleId": "oscar.builtin.gamma.diurnal-oscillation",
      "ruleVersion": "4.1.0",
      "advisorId": "rapiscan-rpm",
      "state": "ACTIVE",
      "firstSeenAt": "2026-11-26T09:14:22Z",
      "lastSeenAt": "2026-12-02T15:41:08Z",
      "resolvedAt": null,
      "occurrenceCount": 6,
      "windowDays": 7,
      "currentRateMetric": 3.4,
      "metrics": {
        "amplitudePct": 34.0,
        "peerRatio": 3.4,
        "flaggedDays": 6,
        "windowDays": 7,
        "peakHours": "15:00-17:00"
      },
      "observedText": "Gamma background diurnal amplitude is 34% of mean (3.4x site median) over 6 of the last 7 days, peaking 15:00–17:00.",
      "operatorImpact": "Detector sensitivity varies with afternoon temperature; screening remains active unless a Gamma High fault occurs.",
      "possibleCauses": [
        "Possible photomultiplier tube (PMT) high-voltage thermal gain sensitivity",
        "Possible cabinet thermal insulation or ventilation degradation"
      ],
      "recommendedChecks": [
        "Perform an external visual check of cabinet sun-shielding, ventilation openings, and door seals for heat buildup or obstruction.",
        "Coordinate with qualified maintenance or reachback personnel to evaluate detector gain stability and whether an alignment check is warranted before adjusting internal electronics."
      ],
      "reachbackNotes": "Detector g2 (38% swing) and g4 (29% swing) show asymmetric thermal tracking compared to site peer median.",
      "referenceTags": ["THERMAL-SWING", "CABINET-ENVIRONMENT", "QUALIFIED-TECH-REVIEW"],
      "ack": {
        "action": null,
        "byUser": null,
        "at": null,
        "until": null,
        "note": null,
        "baselineRate": null,
        "rearmCount": 0
      },
      "sparkline": {
        "timestamps": ["2026-11-26T00:00:00Z", "..."],
        "laneValues": [121.2, 148.0, 120.8],
        "siteMedianValues": [120.5, 121.1, 120.2]
      },
      "recentFaultTimestamps": ["2026-12-02T15:41:08Z"],
      "drilldownLinks": {
        "laneView": "/lane-view?name=Lane07",
        "eventLog": "/event-log?lane=Lane07&status=Fault"
      }
    }
  ],
  "serviceAnnotations": [
    {
      "annotationId": "2e91c4a0-...",
      "scopeType": "LANE",
      "targetUid": "urn:osh:system:lane:lane-07",
      "targetLabel": "Lane07",
      "serviceTimeUtc": "2026-12-01T14:00:00Z",
      "category": "CALIBRATION",
      "summary": "Aligned Lane07 g2/g4 via MCA8000D",
      "author": "admin",
      "linkedIndicatorIds": []
    }
  ],
  "advisors": [
    {
      "advisorId": "rapiscan-rpm",
      "displayName": "Rapiscan / TSA RPM Advisor",
      "supportedFamilies": ["RAPISCAN_RPM", "TSA_RPM"]
    }
  ],
  "backfill": {
    "state": "COMPLETED",
    "enabled": true,
    "newestFirst": true,
    "currentMonth": null,
    "oldestArchiveMonth": "2017-01",
    "newestArchiveMonth": "2026-12",
    "monthsCompleted": 120,
    "monthsTotal": 120,
    "percentComplete": 100.0,
    "observationsScanned": 184250000,
    "rollupsWritten": 4380000,
    "startedAt": "2026-12-03T01:40:00Z",
    "updatedAt": "2026-12-03T01:58:42Z",
    "completedAt": "2026-12-03T01:58:42Z",
    "lastError": null
  }
}
```

### 5.2 `GET /sensorhub/oscar/diagnostics/national-summary`
Auth: `hasAnyRole(..., ROLES_ANY_OSCAR_USER)` (allows both interactive users and federated `svc-fed-*` read tokens so `/national-view` rolls up remote sites without transferring raw telemetry):
```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-12-03T02:00:00Z",
  "activeMaintenanceCount": 2,
  "criticalMaintenanceCount": 0,
  "advisoryCount": 1,
  "offlineSubsystemsCount": 1,
  "camerasDown": 1,
  "rpmsOffline": 0,
  "tampersActive": 0,
  "mobileWarningsCount": 0,
  "hostWarningsCount": 0,
  "topDtcCodes": ["DIAG-GAMMA-DIURNAL", "DIAG-CAM-OPTICS-OCR"]
}
```

### 5.3 Trend, SPI Introspection, Backfill Control, Acknowledgement & Service Annotation Endpoints
- `GET /sensorhub/oscar/diagnostics/lanes/{laneUid}/trends?days=30` (`days` clamped `1..365`) — returns `laneUid`, `laneLabel`, `equipmentFamily`, `peerMode` (`SITE_MEDIAN|SELF_BASELINE`), `laneSeries[]` (including `gammaChannelMeans`, `neutronChannelMeans`, `speedModeKph`, `speedMissingRatio`), `sitePeerRibbon[]` (`p25`/`p50`/`p75`), `diurnalMatrix` (`dates`, `hoursUtc`, `deltaPctGrid`), `faultBarcodeTicks[]`, `serviceAnnotations[]`, and `indicators[]`.
- `GET /sensorhub/oscar/diagnostics/mobile/{deviceUid}/trends?days=90` — returns `batteryRuntimeSeries[]`, `stabilizationSeries[]`, `k40AndFwhmSeries[]`, `rtcSkewSeries[]`, `serviceAnnotations[]`, and `indicators[]`.
- `GET /sensorhub/oscar/diagnostics/host/trends?days=30` — returns `smartWearSeries[]`, `cpuThermalSeries[]`, `upsPowerQualitySeries[]`, `diskForecast`, `correlatedOutageBursts[]`, `engineVitalSeries[]`, `serviceAnnotations[]`, and `indicators[]`.
- `GET /sensorhub/oscar/diagnostics/rules` (Auth: `hasValidInteractiveUserRole`) — lists all registered Layer 1 `SubsystemAssessmentRule` plugins (built-in and `ServiceLoader`), priority order (`priority < 100` overrides built-ins), enabled/disabled status (`disabledRuleIds`), and effective clamped parameter overrides (`ruleParameterOverridesJson`).
- `GET /sensorhub/oscar/diagnostics/advisors` (Auth: `hasValidInteractiveUserRole`) — lists all registered Layer 2 `EquipmentDiagnosticAdvisor` plugins and supported equipment families.
- `POST /sensorhub/oscar/diagnostics/backfill` (Auth: `isAdmin`, body capped `<= 64 KiB`) — accepts `{ "action": "start|pause|resume|rebuild" }` to control the bounded newest-first `SubsystemHealthBackfillWorker` and returns the updated `BackfillStatus` JSON object (same schema as `GET /subsystems` `backfill`).
- `POST /sensorhub/oscar/diagnostics/subsystems/{indicatorId}/acknowledge` (Auth: `isOperatorOrAdmin`, body capped `<= 64 KiB`) — accepts `{ "action": "SNOOZE_24H|SNOOZE_7D|SNOOZE_30D|DEFER_FOR_MAINTENANCE|DISMISS_AT_BASELINE|RESOLVE|REOPEN", "note": "...", "createServiceAnnotation": true, "serviceCategory": "CALIBRATION" }`; returns updated `indicator` (and `serviceAnnotation` if created). `DEFER_FOR_MAINTENANCE` sets `state = DEFERRED_MAINTENANCE`, hiding the issue from the Dashboard exception strip indefinitely while keeping it visibly tracked on `/health` (subject to Smart Re-Arming on severity escalation or `>= 2.0x` rate doubling). `RESOLVE` anchors subsequent evaluation for that `(targetUid, dtcCode)` strictly to rollups and events recorded after `resolvedAt`, re-arming only if new post-resolution data crosses the threshold again.
- `POST /sensorhub/oscar/diagnostics/subsystems/acknowledge-batch` (Auth: `isOperatorOrAdmin`, body capped `<= 64 KiB`) — atomically applies a shared acknowledgement action (`SNOOZE_24H|SNOOZE_7D|SNOOZE_30D|DEFER_FOR_MAINTENANCE|DISMISS_AT_BASELINE|RESOLVE|REOPEN`) and optional shared note/grouped per-target service annotations across up to `100` `indicatorIds` under a single `evalMutationLock` pass, returning `{ "updatedCount", "indicators": [...], "serviceAnnotations": [...], "notFoundIds": [...] }`.
- `POST /sensorhub/oscar/diagnostics/service-annotations` (Auth: `isOperatorOrAdmin`) — logs a Before/After maintenance marker (`scopeType`: `LANE|MOBILE|NETWORK|HOST`, `category`: `HARDWARE_REPLACE|CALIBRATION|CLEANING_ALIGNMENT|NETWORK_FIX|FIRMWARE_UPDATE|OTHER`).

Non-lane indicators (`HOST`, `NETWORK`, `UPS`, `STORAGE`, `MOBILE`, and site-wide weather/power) always emit `drilldownLinks.laneView = null` and `exceptionStrip.affectedSummary[].laneView = null` so the Dashboard popover routes operators to `/health?tab=infrastructure`, `/health?tab=fleet`, or `/health?tab=issues` rather than `/lane-view`. Structured `metrics` maps on built-in indicators enable full client-side localization (`en`, `es`, `fr`, `el`) of plain-language issue headlines, observed telemetry readouts, impact, causes, checks, advisor metadata, and action states while preserving custom third-party plugin text verbatim.

### 5.4 Streaming `SUBSYSTEM_HEALTH` Report Contract (`ReportCmdType`)
Added to `ReportCmdType`:
- `SUBSYSTEM_HEALTH`
- `SUBSYSTEM_HEALTH_PDF`
- `SUBSYSTEM_HEALTH_CSV`
- `SUBSYSTEM_HEALTH_JSON`
- `SUBSYSTEM_HEALTH_XLSX`

Generated by `SubsystemHealthReport.java` directly from `SubsystemHealthManager` (zero DuckDB scans, bounded `O(1)` streaming memory), bundling active and resolved DTCs, Layer 2 advisor check pointers (`recommendedChecks`, `referenceTags`), lane uptime/flapping/diurnal summaries, mobile health, host SMART/UPS summary, and technician service annotations.

---

## 6. Voluntary Privacy-Preserving Fleet Reliability Export (`schemaVersion: 1`)

Designed so any site can **voluntarily** share fleet reliability telemetry with NSDD, a national government authority, or an equipment vendor to uncover systemic model/firmware/climate failure modes with **zero compromise to site privacy or operational security**.

### 6.1 Hard Allowlist-Only De-Identification Contract
The serializer constructs output exclusively from an **explicit field allowlist** (never by subtracting fields from operational objects) and passes every generated JSON payload through an automated **Privacy Redaction Gate** before download:

| Strictly Prohibited (Must NEVER Appear Anywhere in Export) | Retained Engineering Fields (Explicit Allowlist) |
| --- | --- |
| Site / port / border names, lane names containing facility identifiers | Salted non-reversible pseudonyms (`siteHash`, unit counts, optionally `EPHEMERAL_PER_EXPORT` vs `LONGITUDINAL_SITE_HASH`) |
| GPS latitude/longitude, street addresses, timezones with city names (UTC only) | Operator-selected coarse **Climate/Environment Tags** (`HOT_ARID`, `HUMID_COASTAL`, `FREEZE_THAW`, `INDOOR_COVERED`, `ADJACENT_NII`) |
| IP addresses, hostnames, MAC addresses, DNS names, TLS cert subjects | Operator-selected coarse **Daily Throughput Tier** (`UNDER_100`, `100_TO_1K`, `1K_TO_5K`, `OVER_5K`) |
| Usernames, emails, operator free-text notes, adjudication notes | Equipment BOM: vendor, model, hardware revision, firmware version, OSCAR version, OS family, SSD model, UPS model |
| Vehicle/container IDs, license plates, OCR crops, video, images, `.n42`/`.uff`/daily files | Normalized reliability statistics: operating hours, DTC rates per `1,000` hours, diurnal drift ratios, Fano excursion rates, MTBF, mobile battery decay slope (`min/30d`), cold-start stabilization `p50/p95`, FWHM & `K-40` drift distributions, SMART wear %, UPS brownout rate |

### 6.2 Interactive Preview & Download API (`admin` only)
- `POST /sensorhub/oscar/diagnostics/fleet-export/preview` — accepts `{ "windowDays": 90, "pseudonymMode": "EPHEMERAL_PER_EXPORT|LONGITUDINAL_SITE_HASH", "climateTags": [...], "dailyThroughputTier": "1K_TO_5K" }`, runs the automated PII/IP/hostname/free-text verifier, and returns `{ "schemaVersion": 1, "privacyChecklist": { "passed": true, "siteIdentityCount": 0, "ipOrHostnameCount": 0, "gpsCoordinateCount": 0, "vehicleOrMediaCount": 0, "operatorFreeTextCount": 0, "violations": [] }, "exportPayload": { ... } }`.
- `POST /sensorhub/oscar/diagnostics/fleet-export/download` — re-validates the payload through the privacy gate and streams `oscar-fleet-health-export-<date>.json` for voluntary offline sharing.

---

## 7. Modern UI Components, Visualizations & Stable `data-testid` Contract (`ORNL/oscar-viewer`)

All visual components follow a **high-signal, zero-clutter** design language with full keyboard accessibility, dark-mode contrast parity, and 4-locale (`en`, `es`, `fr`, `el`) catalogs:

| Component / Route | Audience | Visual Design & Interactive Behavior | Stable `data-testid` Contract |
| --- | --- | --- | --- |
| `CollapsedLaneExceptionStrip.tsx` on `/` | General Operator | `DEFAULT_DASHBOARD_WIDGET_VISIBILITY.laneStatus` defaults to **`false`** (collapsed), placing the Active Alarm Table immediately above the fold on 50-lane portals, with 1-click expand persisted in `oscar.dashboardWidgetVisibility`. Shows **only non-zero issue pills** (cameras down, RPMs offline, tampers, Check-Engine DTCs), or a muted green Nominal badge when all counts are `0`. | `collapsed-lane-exception-strip`, `exception-pill-cameras`, `exception-pill-rpms`, `exception-pill-tampers`, `exception-pill-maintenance`, `exception-pill-nominal`, `collapsed-lane-expand-btn` |
| `SubsystemDiagnosticsConsole.tsx` on `/health` | Local Technician | Three domain tabs (**Detectors & Lanes**, **Network & Integrations**, **Host & Storage**), active vs. dismissed toggle, correlated multi-lane outage grouping card, 4-language localized plain-language issue titles & Layer 2 advisor guidance (`metrics`, `observedText`, `possibleCauses`, `recommendedChecks`, `referenceTags`), inline `7 d / 30 d / 90 d` sparklines, RBAC-gated **Defer / Snooze / Dismiss at Baseline / Resolve (+ Service Marker)** dialog, and multi-select **Bulk Triage** checkboxes + sticky action toolbar. | `diagnostics-console`, `diagnostics-domain-tabs`, `diagnostics-include-dismissed-toggle`, `diagnostics-open-fleet-export-btn`, `dtc-card-<dtcCode>-<sanitizedTarget>`, `dtc-acknowledge-btn`, `dtc-select-<indicatorId>`, `dtc-group-select-<groupKey>`, `diagnostics-bulk-action-bar`, `diagnostics-bulk-dialog`, `correlated-outage-card` |
| `FleetHealthMatrixHeatmap.tsx` on `/health` | Local Technician | Compact `N lanes × 14/30 days` color grid (Nominal / Advisory / Maintenance / Offline) enabling 2-second visual triage of 50 lanes to separate a single drifting lane from a vertical site-wide network stripe. | `fleet-health-matrix` |
| `LanePeerEnvelopeChart.tsx` & `DiurnalClockHeatmap.tsx` on `/lane-view` | Local Technician | Hourly gamma/neutron baseline plotted over the shaded `25th–75th` percentile site-peer ribbon with Before/After service markers, paired with a `Date × Hour (00–23)` diurnal heatmap and `EventBurstBarcode`. | `lane-long-term-health-section`, `lane-peer-envelope-chart`, `lane-diurnal-heatmap`, `event-burst-barcode`, `service-annotation-marker`, `log-service-annotation-btn` |
| `MobileHealthStrip.tsx` on `/health` | Technician / Field Lead | Per-unit cards for `RS-350` / `Kromek D5` / `MDS` showing battery runtime decay sparkline, cold-start stabilization `p50/p95`, and `K-40` / FWHM calibration status. | `mobile-health-strip` |
| `FleetReliabilityExportDialog.tsx` on `/health` & `/report` | Admin / Reachback | Voluntary opt-in export wizard with coarse Climate/Throughput selectors, automated Privacy Checklist, and full read-only JSON preview before download. | `fleet-reliability-export-dialog`, `fleet-export-privacy-checklist`, `fleet-export-preview-json`, `fleet-export-download-btn` |
| `Report Generator` (`/report`) | Technician / Supervisor | Streaming **Subsystem Health & Maintenance History** (`PDF` / `CSV` / `JSON` / `XLSX`) work-order packet bundling active/resolved DTCs, advisor check pointers, lane uptime/flapping/diurnal metrics, mobile & host/UPS summaries, and service annotations. | `report-type-subsystem-health` |
| `/national-view` & `/dashboards` | Fleet Coordinator | Compact per-site `Active Maintenance` & `Offline Subsystems` roll-ups backed by `/diagnostics/national-summary` (zero raw telemetry over federation) + opt-in `SubsystemMaintenanceWidget` on `/dashboards`. | `national-maintenance-count`, `national-offline-subsystems-count`, `widget-subsystem-maintenance` |

---

## 8. Multi-Repository Implementation Architecture (`v4.1.0`)

1. **Read-Only Host Health Agent, OpenZFS Sandbox Memory Guard & Deployment Wiring (`ORNL/oscar`):**
   - `dist/release/oscar-host-health.sh` (Linux 5-minute `oscar-host-health.timer`) and `dist/release/oscar-host-health.ps1` (Windows 5-minute `SYSTEM` Scheduled Task `OSCAR-HostHealth`, cleaning up legacy pre-4.6 `OSCAR-Host-Health-Monitor`) writing atomic Section 3.5 JSON to `./host-health/status.json`.
   - Read-only bind mount `./host-health:/run/oscar-host-health:ro` in `dist/release/compose.yaml`, `/run/oscar-host-health` (`0555`) mountpoint in `dist/release/docker/oscar/Dockerfile`, CLI dispatch (`oscar.sh` / `oscar.bat` / `oscar-setup.{sh,ps1}`), OpenZFS ARC reclaimable cache awareness (`max(0, size - c_min)` from `/proc/spl/kstat/zfs/arcstats`) in `dist/release/oscar-sandbox.sh`, release packaging allowlists, and Linux/Windows CI tests (`tools/test-host-health.sh`, `tools/test-storage-scripts.sh`, `tools/test-storage-powershell.ps1`).
2. **Backend Accumulators, Historical Backfill Worker, Two-Layer SPIs, REST API & Reports (`ORNL/osh-oakridge-modules`):**
   - `O(1)` Welford/P2 hourly accumulators persisting atomic monthly `.ndjson.gz` shards (`<stateDir>/subsystem-health/rollups/{lanes,mobile,host}/YYYY-MM.ndjson.gz`) and atomic `indicators.v1.json`, `annotations.v1.json`, and `backfill-state.v1.json` state files (zero PG migrations, zero interactive DuckDB scans).
   - Bounded, resumable, newest-first `SubsystemHealthBackfillWorker` using single-parse DuckDB (`threads=1`, `memory_limit='256MB'`, `DuckDbResourcePolicy` `"summary-backfill"` permit class) and admin-only `POST /sensorhub/oscar/diagnostics/backfill`.
   - Layer 1 pluggable `SubsystemAssessmentRule` SPI & `SubsystemAssessmentRegistry` (`ServiceLoader`, `priority < 100` overrides, `GET /sensorhub/oscar/diagnostics/rules`, `disabledRuleIds`, clamped `ruleParameterOverridesJson`, `ruleId`/`ruleVersion` provenance) paired with 6 built-in Layer 2 `EquipmentDiagnosticAdvisor` packs + `ServiceLoader` SPI, 19-code DTC catalog, streaming `SubsystemHealthReport` (`PDF`/`CSV`/`JSON`/`XLSX`), allowlist-only Voluntary Fleet Reliability Export, and the canonical [`SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md).
3. **Zero-Clutter Operator & Technician UI (`ORNL/oscar-viewer`):**
   - Collapsed-by-default Lane Status + `CollapsedLaneExceptionStrip` on `/`, `SubsystemDiagnosticsConsole`, `FleetHealthMatrixHeatmap`, `MobileHealthStrip`, `FleetReliabilityExportDialog`, `/lane-view` long-term charts (`LanePeerEnvelopeChart`, `DiurnalClockHeatmap`, `EventBurstBarcode`, `ServiceAnnotationMarkers`), `/report` `SUBSYSTEM_HEALTH`, `/national-view` maintenance columns, `/dashboards` widget, and full 4-locale catalogs (`en`/`es`/`fr`/`el`).
4. **10-Year Health Signal Enricher, Regression Certification & Documentation (`ORNL/oscar-regression` + `ORNL/oscar-video-guides` + `ORNL/oscar`):**
   - Portable, idempotent, reversible **10-Year Health Signal Enricher (`ORNL/oscar-regression/tools/ten-year-seeder/enrich-health-signals.sh`)**: discovers a live `PARQUET_PRIMARY` deployment's `obs_datastreams`, `foi`, schema SHA-256s, and `MAX(id)` ceiling (via `--container` or direct `--oscar-lib` host mode across Ubuntu, Staging OpenZFS, and Windows 11 + WSL 2), then writes compact SHA-256-verified Parquet V2 ZSTD `RAW_TELEMETRY` & `RAW_EVENTS` generations (`~20–45 MB`, `~10–60 s`) covering trailing `45` days (`7..90`) plus `2024`/`2025` 7-day recurrence windows and optional host shards. Supports `--revert` for clean removal and `--self-test` for zero-PostgreSQL verification, enabling `SubsystemHealthBackfillWorker` to derive rollups and trigger all target DTC signatures (diurnal PMT swing, alignment divergence, HV shorting, neutron corona, RF Master-pillar crosstalk, rainfall washout, tamper flap, correlated switch drops, camera/OCR decay, and host SMART/UPS wear) without rebuilding a 50+ GiB 10-year archive.
   - End-to-end `subsystem-diagnostics` regression checks verifying `0` interactive DuckDB opens on `/` & `/health`, live newest-first historical backfill hydration, collapsed-by-default Exception Strip behavior, smart re-arming, privacy export redaction, and multi-format `SUBSYSTEM_HEALTH` report generation.
