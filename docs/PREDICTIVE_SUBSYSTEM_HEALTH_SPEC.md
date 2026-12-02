# OSCAR `v4.1.0` Engineering Specification: Predictive Subsystem Health ("Check Engine Light" Diagnostics), Collapsed Exception Strip & Privacy-Preserving Fleet Reliability Export

- **Status:** Planned Blueprint (`v4.1.0`) — Not Yet Implemented in `v4.0.x`
- **Tracking:** [Milestone `#11`](https://github.com/ORNL/oscar/milestone/11) · [`ORNL/oscar#146`](https://github.com/ORNL/oscar/issues/146) · Parent Roadmap: [`ARCHITECTURAL_ROADMAP.md`](ARCHITECTURAL_ROADMAP.md#81-planned-v410-track--predictive-subsystem-health-check-engine-light-diagnostics--collapsed-dashboard-exception-strip)
- **Target Repositories:** `ORNL/osh-oakridge-modules`, `ORNL/oscar-viewer`, `ORNL/oscar`, `ORNL/oscar-regression`, `ORNL/oscar-video-guides`

This document is the complete, implementation-ready engineering specification for OSCAR's long-term predictive maintenance and diagnostic layer. It is structured so human developers and AI coding agents can implement each phase directly without ambiguity while preserving OSCAR's non-negotiable 50-lane / 10-year performance, storage, and security invariants.

---

## 1. Operational Goals & Non-Negotiable Architecture Invariants

### 1.1 Operational Problems Solved
Point-in-time faults (RPM offline, Tamper active, Gamma High) disappear the instant a transient glitch resolves, hiding slow-burn hardware and infrastructure failures across multi-year deployments:
1. **Radiation Portal Sensors:** PMTs or HV power supplies whose average gamma background tracks diurnal/seasonal ambient temperature, slow PMT gain aging or step shifts after service, abnormal electronic noise or stuck scalers, elevated lane nuisance-alarm rates, flapping tamper reed switches, dirty/misaligned occupancy photo-eyes causing sub-1-second ghost occupancies, missing speed radar reads, and recurring external X-ray/NII interference triggering repeated Gamma High faults.
2. **Cameras, OCR & Edge Hardware:** Intermittent RTSP streams, dead IR illuminators or dirty lenses causing nighttime luminance collapse, bumped/out-of-focus cameras causing abrupt OCR confidence drops, and flaky WebRelay gate/alarm boards.
3. **Mobile Spectroscopic Devices (`RS-350` & `Kromek D5`):** Lengthening cold-start stabilization times, mid-shift gain-lock drops, natural `K-40` (`1461 keV`) peak calibration drift, FWHM resolution broadening, aging Li-ion battery runtime decay, RTC clock skew, and GPS antenna/fix degradation.
4. **Site Network & External Integrations:** Correlated multi-lane dropouts caused by a shared Ethernet switch, fiber uplink, or power circuit (instead of spamming `N` separate RPM faults), silent NIC speed downgrades (`1000 -> 100 Mb/s`), rising packet errors, NTP clock drift, Cargo UFF SMB share latency/truncation, Zero-Trust tunnel churn, and expired/failing federated peer tokens.
5. **Host Computer, Storage & Power Electronics:** NVMe and USB backup SSD SMART wear and projected TBW endurance exhaustion, CPU thermal throttling inside hot guard booths, archive disk days-to-85% burn-rate forecasting, stale backups, expiring TLS certificates, UPS utility brownouts and full-charge battery runtime decay, and internal PostgreSQL/Parquet/JVM/DuckDB vital signs.

### 1.2 Non-Negotiable 50-Lane / 10-Year Scale & Security Invariants
Every PR in `v4.1.0` must satisfy all six invariants:
1. **Zero Growing SQL Indexes on Observation Tables:** Never add indexes to `oscar.obs` or `osg_*`. Rollup tables hold bounded hot rings (`90` days for hourly rollups; cold rollup history retires to compact Parquet) with fixed tiny primary keys only.
2. **Zero Interactive DuckDB Scans on UI Loads:** Loading `/`, `/health`, `/lane-view` (default `<= 90 d` trend), or `/national-view` must open **`0` DuckDB sessions** (`DuckDbResourcePolicy` 2-session cap remains exclusively for historical cold queries and background archival).
3. **Zero `docker.sock` Exposure:** Host-level SMART, CPU thermal, NIC statistics, and NTP offset telemetry follow `v4.0.3`'s unidirectional, read-only container mount pattern (`./host-health:/run/oscar-host-health:ro`, `LinkOption.NOFOLLOW_LINKS`, `128 KiB` hard cap).
4. **Evidence-First, Non-Definitive Copy:** Every Diagnostic Trouble Code (DTC) separates **Observed Telemetry** from **Possible Causes** and **Recommended Check**—never claiming a definitive physical fault OSCAR cannot directly measure (e.g., *"possible external X-ray/NII interference or detector electronics malfunction"*).
5. **Zero-Clutter Default UX & Collapsed-by-Default Lane Status:** Nominal sites see zero banners or gauge clutter. On `/`, the **Lane Status** widget defaults to **collapsed (`oscar.dashboardWidgetVisibility` default)** so the **Active Alarm Table** sits immediately above the fold on 50-lane portals, while `CollapsedLaneExceptionStrip` renders live issue icons + counts right in the collapsed header bar with 1-click expand (persisted per browser).
6. **Air-Gap Safe, Zero-Phone-Home Privacy:** The Voluntary Fleet Reliability Export is strictly administrator-initiated, offline-exportable, allowlist-serialized, and human-inspectable before saving.

---

## 2. End-to-End Data Flow

```mermaid
flowchart TB
    subgraph Sources["Telemetry Sources (Zero Extra Polling)"]
        RPM["50 Portal Lanes<br/>(Gamma, Neutron, Occ, Tamper, Speed, EML)"]
        CAM["Cameras, OCR & WebRelay<br/>(RTSP, Luma, ISO Confidence, Relay Latency)"]
        MOB["Mobile Spectroscopic Units<br/>(RS-350 / Kromek D5: Battery, Stab, K-40, FWHM, RTC, GPS)"]
        HOST["Read-Only Host Agent<br/>(/run/oscar-host-health/status.json + /run/oscar-ups/status.json)"]
        ENG["OSCAR Engine & Network<br/>(Archive Lag, PG XID, JVM Heap, SMB/Tunnel/Peer)"]
    end

    subgraph Accum["In-Memory O(1) Hourly Accumulators (OSCARServiceModule)"]
        A1["Per-Lane Welford + P2 Quantile Accumulator"]
        A2["Per-Mobile Session/Hour Accumulator"]
        A3["Host/Network/Correlated-Drop Accumulator"]
    end

    subgraph Store["Bounded 90-Day Hot Ring + Compact Cold Parquet (~37 MiB / 10 yr)"]
        T1["oscar_lane_hourly_health"]
        T2["oscar_mobile_hourly_health"]
        T3["oscar_host_hourly_health"]
        T4["oscar_diagnostic_indicator (DTC State & Smart Re-Arm)"]
        T5["oscar_service_annotation (Before/After Service Markers)"]
    end

    subgraph Eval["Diagnostic Trouble Code Evaluator (5-Min + Hourly)"]
        E1["Cross-Lane Peer-Median Normalizer"]
        E2["Diurnal / Page-Hinkley / Fano / Flap / Correlated-Drop Rules"]
        E3["Smart Re-Arming State Machine"]
    end

    subgraph Outputs["Unified Authenticated API -> 5 UI Surfaces + 3 Audience Exports"]
        UI1["/ Collapsed Lane Status Exception Strip (Operators)"]
        UI2["/health Check-Engine Console + Fleet Matrix Heatmap (Technicians)"]
        UI3["/lane-view Peer-Envelope & 24h Diurnal Heatmap + Service Markers"]
        UI4["/national-view Roll-Ups & /dashboards Maintenance Widget"]
        RPT["/report Work-Order Packet (PDF/CSV/JSON)"]
        EXP["Voluntary De-Identified Fleet Reliability Export (NSDD / Vendors)"]
    end

    RPM & CAM --> A1
    MOB --> A2
    HOST & ENG --> A3
    A1 --> T1
    A2 --> T2
    A3 --> T3
    T1 & T2 & T3 --> Eval
    Eval --> T4
    T1 & T2 & T3 & T4 & T5 --> Outputs
```

### 2.1 Ten-Year Storage Budget

| Dataset | Granularity | Rows / Year (50 Lanes + 10 Mobile) | 90-Day Hot PG Ring | 10-Year Cold Parquet (Zstd) |
| --- | --- | ---: | ---: | ---: |
| `oscar_lane_hourly_health` | 1 row / lane / UTC hour | `438,000` | `108,000` rows (`~18 MiB`) | `~36 MiB` |
| `oscar_mobile_hourly_health` | 1 row / active mobile / UTC hour | `~29,200` | `~7,200` rows (`~1.2 MiB`) | `~2.4 MiB` |
| `oscar_host_hourly_health` | 1 row / host / UTC hour | `8,760` | `2,160` rows (`~0.5 MiB`) | `~0.9 MiB` |
| `oscar_diagnostic_indicator` | 1 row / active or historical DTC | `~200–2,000` | Retained in PG (`< 2 MiB`) | Included in PG backup |
| `oscar_service_annotation` | 1 row / logged maintenance action | `~100–500` | Retained in PG (`< 1 MiB`) | Included in PG backup |

---

## 3. Exact Data Schemas & Read-Only Host Telemetry Contract

### 3.1 `oscar_lane_hourly_health` (Hot 90-Day PG Ring + Monthly Parquet Archive)
Computed incrementally in memory using **Welford's online algorithm** (exact mean & variance in `O(1)` RAM) and **P2 streaming quantile estimators** (`p50`, `p95` in `O(1)` RAM—zero raw sample buffering).

```sql
CREATE TABLE IF NOT EXISTS oscar.oscar_lane_hourly_health (
    lane_uid                   TEXT NOT NULL,
    bucket_hour_utc            TIMESTAMPTZ NOT NULL, -- truncated to UTC hour
    sample_count               INTEGER NOT NULL DEFAULT 0,
    -- Radiometric baseline & dispersion (background-only samples excluding active alarms)
    gamma_bg_mean              DOUBLE PRECISION,
    gamma_bg_p50               DOUBLE PRECISION,
    gamma_bg_p95               DOUBLE PRECISION,
    gamma_bg_stddev            DOUBLE PRECISION,
    gamma_fano_ratio           DOUBLE PRECISION,     -- variance / mean (Poisson ~= 1.0)
    neutron_bg_mean            DOUBLE PRECISION,
    neutron_bg_stddev          DOUBLE PRECISION,
    -- Alarm rate & EML mix
    occupancy_count            INTEGER NOT NULL DEFAULT 0,
    gamma_alarm_count          INTEGER NOT NULL DEFAULT 0,
    neutron_alarm_count        INTEGER NOT NULL DEFAULT 0,
    gamma_neutron_alarm_count  INTEGER NOT NULL DEFAULT 0,
    eml_code_9999_count        INTEGER NOT NULL DEFAULT 0,
    -- Switch, occupancy & speed dynamics
    occupancy_duration_p50_s   REAL,
    occupancy_duration_p95_s   REAL,
    ghost_occupancy_lt_1s      INTEGER NOT NULL DEFAULT 0,
    extended_occupancy_count   INTEGER NOT NULL DEFAULT 0,
    speed_valid_count          INTEGER NOT NULL DEFAULT 0,
    speed_missing_or_zero      INTEGER NOT NULL DEFAULT 0,
    tamper_transition_count    INTEGER NOT NULL DEFAULT 0,
    tamper_active_seconds      INTEGER NOT NULL DEFAULT 0,
    -- Faults, connectivity, camera, OCR & WebRelay
    gamma_high_count           INTEGER NOT NULL DEFAULT 0,
    gamma_low_count            INTEGER NOT NULL DEFAULT 0,
    neutron_high_count         INTEGER NOT NULL DEFAULT 0,
    neutron_low_count          INTEGER NOT NULL DEFAULT 0,
    rpm_disconnect_count       INTEGER NOT NULL DEFAULT 0,
    rpm_offline_seconds        INTEGER NOT NULL DEFAULT 0,
    camera_drop_count          INTEGER NOT NULL DEFAULT 0,
    camera_offline_seconds     INTEGER NOT NULL DEFAULT 0,
    rtsp_reconnect_count       INTEGER NOT NULL DEFAULT 0,
    clip_timeout_count         INTEGER NOT NULL DEFAULT 0,
    camera_low_luma_pct        REAL,                 -- % sampled frames below IR/dark threshold
    ocr_attempted_count        INTEGER NOT NULL DEFAULT 0,
    ocr_valid_iso_count        INTEGER NOT NULL DEFAULT 0,
    ocr_confidence_p50         REAL,
    webrelay_error_count       INTEGER NOT NULL DEFAULT 0,
    webrelay_latency_p95_ms    INTEGER,
    PRIMARY KEY (lane_uid, bucket_hour_utc)
);
```

### 3.2 `oscar_mobile_hourly_health` (`RS-350` & `Kromek D5`)

```sql
CREATE TABLE IF NOT EXISTS oscar.oscar_mobile_hourly_health (
    device_uid                   TEXT NOT NULL,
    bucket_hour_utc              TIMESTAMPTZ NOT NULL,
    device_model                 TEXT NOT NULL,      -- e.g. RS-350, Kromek-D5
    firmware_version             TEXT,
    active_seconds               INTEGER NOT NULL DEFAULT 0,
    -- Battery & power aging
    battery_pct_start            REAL,
    battery_pct_end              REAL,
    discharge_rate_pct_per_hr    REAL,               -- computed over discharging intervals only
    estimated_full_runtime_min   INTEGER,            -- 100 / discharge_rate * 60
    charge_cycle_count           INTEGER,
    power_brownout_resets        INTEGER NOT NULL DEFAULT 0,
    -- Spectroscopic stabilization, calibration & resolution
    cold_start_count             INTEGER NOT NULL DEFAULT 0,
    cold_start_stab_p50_sec      INTEGER,            -- boot to locked gain / valid spectrum
    cold_start_stab_p95_sec      INTEGER,
    stab_lock_loss_count         INTEGER NOT NULL DEFAULT 0,
    k40_peak_channel_drift_pct   REAL,               -- % shift from nominal 1461 keV calibration
    energy_resolution_fwhm_pct   REAL,               -- FWHM % (crystal / SiPM / PMT health)
    detector_temp_c_mean         REAL,
    detector_temp_c_max          REAL,
    -- Clock & GPS integrity
    rtc_clock_skew_max_sec       REAL,               -- |device_utc - host_utc|
    gps_fix_loss_pct             REAL,
    gps_hdop_p95                 REAL,
    PRIMARY KEY (device_uid, bucket_hour_utc)
);
```

### 3.3 `oscar_host_hourly_health` (Host, Network, SMART, UPS & Engine)

```sql
CREATE TABLE IF NOT EXISTS oscar.oscar_host_hourly_health (
    bucket_hour_utc                TIMESTAMPTZ PRIMARY KEY,
    -- Site network fabric & clock
    correlated_lane_drop_bursts    INTEGER NOT NULL DEFAULT 0, -- >=3 lanes dropping within <=3s
    correlated_drop_max_lanes      INTEGER NOT NULL DEFAULT 0,
    nic_link_speed_mbps            INTEGER,
    nic_rx_tx_errors_delta         BIGINT NOT NULL DEFAULT 0,
    nic_rx_dropped_delta           BIGINT NOT NULL DEFAULT 0,
    nic_carrier_changes_delta      INTEGER NOT NULL DEFAULT 0,
    ntp_max_offset_ms              REAL,
    ntp_unsynced_minutes           INTEGER NOT NULL DEFAULT 0,
    -- External integrations
    uff_smb_error_count            INTEGER NOT NULL DEFAULT 0,
    uff_smb_latency_p95_ms         INTEGER,
    uff_index_truncation_pct       REAL,
    tunnel_reconnect_count         INTEGER NOT NULL DEFAULT 0,
    tunnel_rtt_p95_ms              INTEGER,
    federation_peer_error_count    INTEGER NOT NULL DEFAULT 0,
    webid_timeout_count            INTEGER NOT NULL DEFAULT 0,
    -- Host hardware, SMART storage & UPS power quality
    nvme_wear_pct_used             REAL,
    nvme_available_spare_pct       REAL,
    nvme_media_errors              BIGINT,
    nvme_unsafe_shutdowns          BIGINT,
    nvme_temp_c_max                REAL,
    nvme_projected_endurance_yrs   REAL,
    usb_backup_wear_pct_used       REAL,
    hours_since_verified_backup    REAL,
    disk_used_pct                  REAL,
    projected_days_to_85pct_disk   INTEGER,
    cpu_temp_c_max                 REAL,
    cpu_thermal_throttle_delta     INTEGER NOT NULL DEFAULT 0,
    ups_on_battery_events          INTEGER NOT NULL DEFAULT 0,
    ups_outage_seconds             INTEGER NOT NULL DEFAULT 0,
    ups_input_voltage_min_v        REAL,
    ups_brownout_count             INTEGER NOT NULL DEFAULT 0,
    ups_full_charge_runtime_min    INTEGER,
    tls_cert_days_remaining        INTEGER,
    -- OSCAR engine vital signs
    archive_oldest_stage_min       INTEGER,
    archive_parity_retry_count     INTEGER NOT NULL DEFAULT 0,
    pg_xid_headroom_pct            REAL,
    pg_dead_tuple_ratio            REAL,
    overlay_table_mb               REAL,
    jvm_post_gc_heap_floor_mb      INTEGER,
    jvm_gc_pause_p95_ms            INTEGER,
    duckdb_wait_timeout_count      INTEGER NOT NULL DEFAULT 0
);
```

### 3.4 `oscar_diagnostic_indicator` (Unified Check-Engine DTC State) & `oscar_service_annotation`

```sql
CREATE TABLE IF NOT EXISTS oscar.oscar_diagnostic_indicator (
    indicator_id              UUID PRIMARY KEY,
    dtc_code                  TEXT NOT NULL,       -- e.g. DIAG-GAMMA-DIURNAL
    domain                    TEXT NOT NULL,       -- SENSORS | NETWORK | HOST
    severity                  TEXT NOT NULL,       -- ADVISORY | MAINTENANCE | CRITICAL
    subsystem_type            TEXT NOT NULL,       -- GAMMA | NEUTRON | TAMPER | OCCUPANCY | CAMERA | OCR | MOBILE | NETWORK | HOST | UPS | STORAGE
    target_uid                TEXT NOT NULL,       -- lane_uid, device_uid, camera_uid, or 'host:local'
    target_label              TEXT NOT NULL,       -- e.g. 'Lane07', 'RS350-Unit02', 'Host NVMe'
    state                     TEXT NOT NULL,       -- ACTIVE | SNOOZED | DISMISSED_AT_BASELINE | RESOLVED
    first_seen_at             TIMESTAMPTZ NOT NULL,
    last_seen_at              TIMESTAMPTZ NOT NULL,
    resolved_at               TIMESTAMPTZ,
    occurrence_count          INTEGER NOT NULL DEFAULT 1,
    window_days               INTEGER NOT NULL DEFAULT 7,
    current_rate_metric       DOUBLE PRECISION NOT NULL,
    observed_summary_key      TEXT NOT NULL,       -- i18n message key
    observed_params_json      JSONB NOT NULL,      -- structured params for 4-locale rendering
    evidence_json             JSONB NOT NULL,      -- compact timestamps / linked filter queries / peer delta
    -- Smart Re-Arming & Operator Workflow
    ack_action                TEXT,                -- SNOOZE_24H | SNOOZE_7D | SNOOZE_30D | DISMISS_AT_BASELINE
    ack_by_user               TEXT,
    ack_at                    TIMESTAMPTZ,
    ack_until                 TIMESTAMPTZ,         -- non-null for SNOOZED
    ack_note                  TEXT,
    ack_baseline_rate         DOUBLE PRECISION,    -- auto-rearm when current_rate >= 2.0 * ack_baseline_rate
    ack_severity              TEXT,                -- auto-rearm when severity escalates
    rearm_count               INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS oscar.oscar_service_annotation (
    annotation_id             UUID PRIMARY KEY,
    scope_type                TEXT NOT NULL,       -- LANE | MOBILE | NETWORK | HOST
    target_uid                TEXT NOT NULL,
    service_time_utc          TIMESTAMPTZ NOT NULL,
    category                  TEXT NOT NULL,       -- HARDWARE_REPLACE | CALIBRATION | CLEANING_ALIGNMENT | NETWORK_FIX | FIRMWARE_UPDATE | OTHER
    summary                   TEXT NOT NULL,       -- short technician note (e.g. "Replaced Lane07 PMT & recalibrated HV")
    author                    TEXT NOT NULL,
    linked_indicator_ids      UUID[] NOT NULL DEFAULT '{}'
);
```

### 3.5 Read-Only Host Telemetry Contract (`/run/oscar-host-health/status.json`)
Mirrors `v4.0.3`'s hardened `./ups:/run/oscar-ups:ro` architecture (`dist/release/oscar-host-health.sh` via 5-minute `systemd` timer on Ubuntu 24.04/26.04 LTS; `dist/release/oscar-host-health.ps1` via 5-minute `SYSTEM` Scheduled Task on Windows 11):
- **Zero `docker.sock`**, unidirectional read-only mount `./host-health:/run/oscar-host-health:ro`, atomic temp+`rename()` publish, `LinkOption.NOFOLLOW_LINKS`, `128 KiB` max read cap, `15 min` staleness threshold.
- **Linux data sources:** `nvme smart-log -o json` / `smartctl -j` (non-blocking), `/sys/devices/system/cpu/cpu*/thermal_throttle/*`, `/sys/class/thermal/thermal_zone*`, `/sys/class/net/<iface>/statistics/*` + `speed`, `chronyc tracking` / `timedatectl show-timesync`, `df -B1`.
- **Windows data sources:** `Get-PhysicalDisk | Get-StorageReliabilityCounter`, `Get-NetAdapterStatistics`, `w32tm /query /status`, `Get-CimInstance MSAcpi_ThermalZoneTemperature` (best-effort), `Get-Volume`.

---

## 4. Exact Detection Algorithms & Threshold Defaults

All thresholds are configurable under `OSCARServiceConfig.diagnosticsConfig` with conservative, field-tested defaults designed to keep false positives near zero:

1. **Cross-Lane Peer-Median Normalization (`PeerBaselineNormalizer`):**
   - For each UTC hour $h$, compute the site-wide median $M_h = \text{median}_{l \in \text{active}}(\mu_{l,h})$ and interquartile band $[Q_{25,h}, Q_{75,h}]$ across all online portal lanes at the site.
   - *Small-site fallback (`< 4` active lanes):* Automatically fall back to each lane's own trailing `30–90 d` self-baseline so 1–3 lane deployments still catch step changes, thermal oscillations, and flapping without requiring sibling peers.
2. **Diurnal Thermal Tracking (`DIAG-GAMMA-DIURNAL`):**
   - For each 24-hour UTC day $d$ and lane $l$, compute the residual series $r_{l,h} = \mu_{l,h} - M_h$ and diurnal amplitude $A_{l,d} = \max_{h \in d}(r_{l,h}) - \min_{h \in d}(r_{l,h})$, plus the peer amplitude median $A_{\text{site},d} = \text{median}_k(\max_{h \in d}\mu_{k,h} - \min_{h \in d}\mu_{k,h})$.
   - Trigger `MAINTENANCE` when $A_{l,d} \ge 3.0 \times \max(A_{\text{site},d}, 3.0\ \text{cps})$ for `>= 3` consecutive days (or `>= 5` of the last `7` days).
3. **Sustained Baseline Drift / Step Change (`DIAG-GAMMA-DRIFT`, `DIAG-NEUTRON-DRIFT`):**
   - Run a two-sided **Page-Hinkley** change-point detector on hourly peer-normalized residuals $r_{l,h}$ against the lane's rolling `30–90 d` reference median $B_l$.
   - Trigger `ADVISORY` at `>= 15%` sustained shift over `>= 24 h`; escalate to `MAINTENANCE` at `>= 25%` or monotonic drift trending toward configured High/Low fault thresholds.
4. **Electronic Noise / Dead Scaler (`DIAG-GAMMA-NOISE`):**
   - Track hourly Fano factor $F_{l,h} = \sigma^2_{l,h} / \mu_{l,h}$.
   - Trigger `MAINTENANCE` if $F_{l,h} > 3.0$ (excess non-Poisson noise/arcing) or $F_{l,h} < 0.15$ (stuck/clipped scaler) across `>= 6` hours in a rolling `24 h` window (excluding active occupancy alarms).
5. **Repeated Gamma High (`DIAG-GAMMA-HIGH-REPEAT`):**
   - Trigger `ADVISORY` at `>= 5` `Gamma High` faults in `7 d` (or `>= 3` in `24 h`) where `gamma_bg_mean` returns to within `5%` of nominal within 5 minutes.
   - Compute a shift-hour clustering index (e.g., `>= 75%` occurring inside a consistent 10-hour daytime/shift band) to inform the hedged message: *"Repeated Gamma High faults (14× in 7 days, clustered 08:00–17:00) — possible external X-ray/NII interference or detector electronics malfunction; inspect fault history and adjacent scanning activity."*
6. **Flapping Switches & Correlated Multi-Lane Dropouts (`DIAG-TAMPER-FLAP`, `DIAG-OCC-FLAP`, `DIAG-NET-CORRELATED-DROP`):**
   - *Tamper flapping:* `>= 5` open/close transitions in `24 h` with median active dwell `< 30 s`.
   - *Occupancy/speed flapping:* `ghost_occupancy_lt_1s >= 20` in `24 h` (and `>= 3×` lane's 30-day median) OR `speed_missing_or_zero / occupancy_count >= 0.40` across `>= 20` occupancies when the lane previously reported valid speed.
   - *Correlated multi-lane dropout:* Whenever `>= 3` distinct lanes transition `ONLINE -> OFFLINE` within a sliding `<= 3 s` window, emit **one** `DIAG-NET-CORRELATED-DROP` incident (listing the affected lane group and exact UTC burst timestamps) and suppress redundant per-lane `DIAG-RPM-FLAP` notifications for that burst.
7. **Camera Optics & OCR Degradation (`DIAG-CAM-OPTICS-OCR`):**
   - Trigger on `>= 6` camera drops in `24 h`, prolonged offline `>= 15 min`, nighttime `camera_low_luma_pct >= 80%` across `>= 2` consecutive nights (dead IR/blocked lens), or `ocr_confidence_p50` dropping `>= 25%` relative to the lane's 30-day median across `>= 20` OCR attempts.
8. **Mobile Spectroscopic Stabilization & Battery Aging (`DIAG-MOBILE-STAB-BATT`):**
   - *Battery decay:* Fit a rolling OLS slope over `estimated_full_runtime_min` across discharging sessions; trigger `ADVISORY` when runtime falls `>= 30%` below initial baseline (or `< 480 min` / 8-hour shift), `MAINTENANCE` below `360 min`.
   - *Stabilization & calibration:* Trigger when `cold_start_stab_p95_sec` exceeds `2×` baseline (or `> 300 s`), `stab_lock_loss_count >= 3/week`, `|k40_peak_channel_drift_pct| >= 2.0%`, `energy_resolution_fwhm_pct` degrades `>= 1.5` percentage points, or `rtc_clock_skew_max_sec > 30 s`.
9. **Host Storage, Thermal, Backup, TLS & UPS (`DIAG-HOST-STORAGE-THERMAL`):**
   - Trigger on `nvme_wear_pct_used >= 80%`, `nvme_available_spare_pct <= 15%`, `nvme_media_errors > 0`, `cpu_thermal_throttle_delta > 0` across `>= 3` hours/day, `projected_days_to_85pct_disk <= 30`, `hours_since_verified_backup > 48` (when backup mode is enabled), `tls_cert_days_remaining <= 30`, `ups_brownout_count >= 5/30d`, or `ups_full_charge_runtime_min` dropping `>= 30%` below baseline.
10. **Smart Re-Arming Predicate:**
    - A `SNOOZED` indicator returns to `ACTIVE` automatically when `now >= ack_until`.
    - Both `SNOOZED` and `DISMISSED_AT_BASELINE` indicators **immediately re-arm to `ACTIVE`** (incrementing `rearm_count`) if:
      - `current_rate_metric >= 2.0 * max(ack_baseline_rate, 1.0)`, OR
      - `severityRank(current_severity) > severityRank(ack_severity)`.
    - Distinct DTC codes on the same lane are tracked independently, so dismissing `DIAG-GAMMA-HIGH-REPEAT` on `Lane07` **never** suppresses a new `DIAG-GAMMA-DIURNAL` or `DIAG-TAMPER-FLAP` on `Lane07`.

---

## 5. Exact REST API Contracts (`ORNL/osh-oakridge-modules`)

All endpoints require an authenticated OSCAR session or Bearer Federation Token (for read-only national roll-ups), enforce `Cache-Control: no-store`, respect `?view=<scope>` operational-view filtering, and enforce RBAC (`viewer` read-only; `operator`/`admin` acknowledge & service annotations; `admin` fleet export).

### 5.1 `GET /sensorhub/oscar/diagnostics/subsystems`
Query params: `domain=ALL|SENSORS|NETWORK|HOST`, `view=<scope>`, `includeDismissed=false|true`, `windowDays=30`.

```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-12-02T20:00:00Z",
  "exceptionStrip": {
    "camerasDown": 2,
    "rpmsOffline": 0,
    "tampersActive": 1,
    "activeMaintenanceCount": 3,
    "criticalMaintenanceCount": 1,
    "mobileWarningsCount": 1,
    "hostWarningsCount": 0,
    "affectedSummary": [
      { "type": "CAMERA_DOWN", "targetUid": "urn:osh:system:lane:lane-04", "label": "Lane04 - Camera 0", "since": "2026-12-02T18:12:00Z" },
      { "type": "CAMERA_DOWN", "targetUid": "urn:osh:system:lane:lane-19", "label": "Lane19 - Camera 0", "since": "2026-12-02T19:40:00Z" }
    ]
  },
  "fleetMatrix": {
    "days": ["2026-11-19", "...2026-12-02"],
    "rows": [
      {
        "targetUid": "urn:osh:system:lane:lane-07",
        "label": "Lane07",
        "domain": "SENSORS",
        "dailyStates": ["OK", "OK", "ADVISORY", "MAINTENANCE"]
      }
    ]
  },
  "indicators": [
    {
      "indicatorId": "8f74d3d2-...",
      "dtcCode": "DIAG-GAMMA-HIGH-REPEAT",
      "domain": "SENSORS",
      "severity": "ADVISORY",
      "subsystemType": "GAMMA",
      "targetUid": "urn:osh:system:lane:lane-07",
      "targetLabel": "Lane07",
      "state": "ACTIVE",
      "firstSeenAt": "2026-11-26T09:14:22Z",
      "lastSeenAt": "2026-12-02T15:41:08Z",
      "occurrenceCount": 14,
      "windowDays": 7,
      "observedText": "14 Gamma High faults in 7 days (86% between 08:00–17:00), returning to nominal background within 2 min.",
      "possibleCauses": [
        "Possible external X-ray / NII cargo scanner interference",
        "Possible gamma detector electronics or HV board malfunction"
      ],
      "recommendedAction": "Review linked fault timestamps against adjacent NII scan logs; inspect detector HV/cabling if faults occur outside X-ray hours.",
      "operatorImpact": "Brief Gamma High fault interrupts screening during spikes; normal baseline resumes immediately.",
      "sparkline": {
        "laneValues": [121.2, 122.0, 120.8],
        "siteMedianValues": [120.5, 121.1, 120.2]
      },
      "recentFaultTimestamps": ["2026-12-02T15:41:08Z", "2026-12-02T11:22:41Z"],
      "drilldownLinks": {
        "laneView": "/lane-view?name=Lane07",
        "eventLog": "/event-log?lane=Lane07&status=Fault"
      }
    }
  ]
}
```

### 5.2 Trend, Acknowledgement & Service Annotation Endpoints
- `GET /sensorhub/oscar/diagnostics/lanes/{laneUid}/trends?days=30` — returns hourly `laneSeries`, `sitePeerRibbon` (`p25`/`p50`/`p75`), `diurnalMatrix` (`24 × days` delta grid), `faultBarcodeTicks[]`, and `serviceAnnotations[]`.
- `GET /sensorhub/oscar/diagnostics/mobile/{deviceUid}/trends?days=90` — returns `batteryRuntimeSeries`, `stabilizationHistogram`, `k40AndFwhmSeries`, `rtcSkewSeries`, and `serviceAnnotations[]`.
- `GET /sensorhub/oscar/diagnostics/host/trends?days=30` — returns `smartWearSeries`, `cpuThermalSeries`, `upsPowerQualitySeries`, `diskForecast`, `correlatedOutageBursts[]`, and `engineVitalSeries`.
- `POST /sensorhub/oscar/diagnostics/subsystems/{indicatorId}/acknowledge` — `{ "action": "SNOOZE_7D" | "DISMISS_AT_BASELINE" | "RESOLVE", "note": "...", "createServiceAnnotation": true, "serviceCategory": "CALIBRATION" }`.
- `POST /sensorhub/oscar/diagnostics/service-annotations` — logs a Before/After maintenance marker directly on any lane, mobile unit, network element, or host.

---

## 6. Voluntary Privacy-Preserving Fleet Reliability Export (`schemaVersion: 1`)

Designed so any site can **voluntarily** share fleet reliability telemetry with NSDD, a national government authority, or an equipment vendor to uncover systemic model/firmware/climate failure modes with **zero compromise to site privacy or operational security**.

### 6.1 Hard Allowlist-Only De-Identification Contract
The serializer constructs output exclusively from an **explicit field allowlist** (never by subtracting fields from operational objects) and passes every generated JSON payload through an automated **Privacy Redaction Gate** before download:

| Strictly Prohibited (Must NEVER Appear Anywhere in Export) | Retained Engineering Fields (Explicit Allowlist) |
| --- | --- |
| Site / port / border names, lane names containing facility identifiers | Salted non-reversible pseudonyms (`site_hash`, `unit_hash`, optionally ephemeral per export) |
| GPS latitude/longitude, street addresses, timezones with city names (UTC only) | Operator-selected coarse **Climate/Environment Tags** (`HOT_ARID`, `HUMID_COASTAL`, `FREEZE_THAW`, `INDOOR_COVERED`, `ADJACENT_NII`) |
| IP addresses, hostnames, MAC addresses, DNS names, TLS cert subjects | Operator-selected coarse **Daily Throughput Tier** (`UNDER_100`, `100_TO_1K`, `1K_TO_5K`, `OVER_5K`) |
| Usernames, emails, operator free-text notes, adjudication notes | Equipment BOM: vendor, model, hardware revision, firmware version, OSCAR version, OS family, SSD model, UPS model |
| Vehicle/container IDs, license plates, OCR crops, video, images, `.n42`/`.uff`/daily files | Normalized reliability statistics: operating hours, DTC rates per `1,000` hours, diurnal drift ratios, Fano excursion rates, MTBF, mobile battery decay slope (`min/30d`), cold-start stabilization `p50/p95`, FWHM & `K-40` drift distributions, SMART wear %, UPS brownout rate |

### 6.2 Example Voluntary Fleet Export JSON (`oscar-fleet-health-export.json`)

```json
{
  "schemaVersion": 1,
  "exportType": "OSCAR_VOLUNTARY_FLEET_RELIABILITY",
  "exportedAtUtc": "2026-12-02T20:00:00Z",
  "windowDays": 90,
  "privacyAttestation": {
    "allowlistSerialized": true,
    "containsSiteIdentity": false,
    "containsLocationOrIp": false,
    "containsVehicleOrMediaData": false,
    "containsOperatorFreeText": false,
    "pseudonymMode": "EPHEMERAL_PER_EXPORT"
  },
  "siteProfile": {
    "siteHash": "sha256:9d4a...e12f",
    "oscarVersion": "4.1.0",
    "osFamily": "Ubuntu 24.04 LTS",
    "laneCountTier": "25_TO_50",
    "mobileUnitCount": 6,
    "climateTags": ["HUMID_COASTAL", "ADJACENT_NII"],
    "dailyThroughputTier": "1K_TO_5K"
  },
  "portalModels": [
    {
      "equipmentType": "RPM_PORTAL",
      "vendor": "Rapiscan",
      "model": "TS-500",
      "firmwareVersion": "4.82",
      "unitCount": 50,
      "totalOperatingHours": 108000,
      "uptimePct": 99.84,
      "dtcRatesPer1000Hours": {
        "DIAG-GAMMA-DIURNAL": 0.04,
        "DIAG-GAMMA-HIGH-REPEAT": 0.19,
        "DIAG-TAMPER-FLAP": 0.02,
        "DIAG-OCC-FLAP": 0.06
      },
      "diurnalAmplitudeRatioP50": 1.02,
      "diurnalAmplitudeRatioP95": 3.41,
      "fanoRatioP95": 1.38
    }
  ],
  "mobileModels": [
    {
      "equipmentType": "MOBILE_SPECTROSCOPIC",
      "vendor": "RSI",
      "model": "RS-350",
      "firmwareVersion": "2.4.1",
      "unitCount": 4,
      "totalOperatingHours": 1920,
      "coldStartStabilizationSecP50": 78,
      "coldStartStabilizationSecP95": 185,
      "batteryFullRuntimeDecayMinPer30d": -11.4,
      "k40PeakDriftPctP95": 0.85,
      "fwhmPctP50": 7.1,
      "rtcSkewGt30sRatePer1000Hours": 0.52
    }
  ],
  "hostAndPowerProfile": {
    "ssdModel": "Samsung PM9A3",
    "ssdWearPctUsed": 4.0,
    "upsModel": "APC Smart-UPS 1500",
    "upsBrownoutsPer30d": 1.2,
    "upsRuntimeDecayPctPerYear": -6.5,
    "correlatedMultiLaneDropBurstsPer30d": 0.3
  }
}
```

### 6.3 Interactive Pre-Export Privacy Preview (`FleetReliabilityExportDialog.tsx`)
Before writing a single byte to disk:
1. Admin selects window (`30 d` / `90 d` / `365 d`), pseudonym mode (`Ephemeral per export` vs. `Longitudinal site hash`), and optional coarse Climate & Throughput tags.
2. Backend generates a preview via `POST /sensorhub/oscar/diagnostics/fleet-export/preview` and runs the automated PII/IP/hostname regex & allowlist verifier.
3. Dialog displays a clean **Privacy Checklist** (`0` site names, `0` IPs, `0` GPS, `0` vehicle IDs, `0` free-text notes) alongside a collapsible read-only JSON viewer of the exact payload.
4. Clicking **Download Verified JSON** saves `oscar-fleet-health-export-<date>.json` locally for voluntary sharing.

---

## 7. Modern UI Components, Visualizations & Reports (`ORNL/oscar-viewer`)

All visual components follow a **high-signal, zero-clutter** design language with full keyboard accessibility, dark-mode contrast parity, and 4-locale (`en`, `es`, `fr`, `el`) catalogs:

| Component / Route | Audience | Visual Design & Interactive Behavior | Stable `data-testid` Contract |
| --- | --- | --- | --- |
| `CollapsedLaneExceptionStrip.tsx` on `/` | General Operator | **Lane Status defaults to collapsed on `/`** (placing the Active Alarm Table immediately above the fold on 50-lane sites, with 1-click expand persisted in `oscar.dashboardWidgetVisibility`). Rendered inside the collapsed **Lane Status** header bar, it shows **only non-zero issue pills** (`[📷 2]` red cameras down, `[📡 1]` red RPM offline, `[🔒 1]` tamper, `[🔧 3]` amber Check-Engine DTCs), or a muted green `[✓ Nominal]` badge when all counts are `0`. Clicking a pill opens an accessible popover listing affected lanes with 1-click links to `/health` or `/lane-view`. | `collapsed-lane-exception-strip`, `exception-pill-cameras`, `exception-pill-rpms`, `exception-pill-tampers`, `exception-pill-maintenance` |
| `SubsystemDiagnosticsConsole.tsx` on `/health` | Local Technician | Three domain pills (**Detectors & Lanes**, **Network & Integrations**, **Host & Storage**), active vs. dismissed toggle, correlated multi-lane outage grouping card, inline `7 d / 30 d / 90 d` lane-vs.-median sparklines, and RBAC-gated **Snooze / Dismiss at Baseline / Mark Resolved (+ Service Marker)** dialog. | `diagnostics-console`, `diagnostics-domain-tabs`, `dtc-card-<code-and-target>`, `dtc-acknowledge-btn` |
| `FleetHealthMatrixHeatmap.tsx` on `/health` | Local Technician | Compact `N lanes × 14/30 days` color grid (Nominal / Advisory / Maintenance / Offline) enabling 2-second visual scan of 50 lanes to distinguish a single drifting lane from a vertical site-wide network stripe. | `fleet-health-matrix` |
| `LanePeerEnvelopeChart.tsx` on `/lane-view` | Local Technician | Hourly gamma/neutron baseline line plotted over a soft shaded `25th–75th` percentile site-peer ribbon, with vertical dashed **Before/After Service Annotation** markers (`ServiceAnnotationMarkers.tsx`). | `lane-peer-envelope-chart`, `service-annotation-marker` |
| `DiurnalClockHeatmap.tsx` on `/lane-view` | Local Technician | `Date (X) × Hour-of-Day 00–23 (Y)` heatmap colored by delta from site peer median—makes afternoon thermal PMT tracking and shift-hour X-ray interference unmistakable. | `lane-diurnal-heatmap` |
| `EventBurstBarcode.tsx` on `/health` & `/lane-view` | Local Technician | Ultra-compact horizontal barcode/rug strip plotting vertical fault ticks across `7 d / 30 d` to expose chattering switch bursts vs. sparse anomalies. | `event-burst-barcode` |
| `MobileHealthStrip.tsx` on `/health` & mobile view | Technician / Field Lead | Per-unit cards for `RS-350` / `Kromek D5` showing **Battery Full-Charge Runtime Decay** sparkline, **Cold-Start Stabilization p50/p95** badge, and **K-40 / FWHM Calibration** status. | `mobile-health-strip` |
| `FleetReliabilityExportDialog.tsx` on `/health` & `/report` | Admin / Reachback | Voluntary opt-in export wizard with coarse Climate/Throughput selectors, automated privacy checklist, and full JSON preview before download. | `fleet-reliability-export-dialog`, `fleet-export-preview-json` |
| `Report Generator` (`/report`) | Technician / Supervisor | Streaming **Subsystem Health & Maintenance History** (`PDF` / `CSV` / `JSON`) work-order packet bundling active/resolved DTCs, uptime, flapping counts, baseline-vs.-peer charts, SMART/UPS wear, and technician service notes. | `report-type-subsystem-health` |
| `/national-view` & `/dashboards` | Fleet Coordinator | Adds compact per-site `Active Maintenance` & `Offline Subsystems` columns to `nationalSummary` (zero raw telemetry over federation) + opt-in `SubsystemMaintenanceWidget` on `/dashboards`. | `national-maintenance-count`, `widget-subsystem-maintenance` |

---

## 8. Phased Multi-Repository Implementation Plan

Implement `v4.1.0` in four clean, independently testable PR waves so every wave stays reviewable and preserves 50-lane certification:

1. **Wave 1 — Storage Rollups, Host Health Agent & Core DTC Evaluator (`ORNL/osh-oakridge-modules` + `ORNL/oscar`):**
   - Add `oscar_lane_hourly_health`, `oscar_mobile_hourly_health`, `oscar_host_hourly_health`, `oscar_diagnostic_indicator`, and `oscar_service_annotation` schema migrations (90-day hot PG ring + Parquet cold archival).
   - Wire `O(1)` Welford/P2 in-memory hourly accumulators in `OSCARServiceModule` and add read-only host telemetry collectors (`oscar-host-health.{sh,ps1}` + `./host-health:/run/oscar-host-health:ro`).
   - Implement `PeerBaselineNormalizer`, the 13-code DTC evaluator, correlated multi-lane dropout clustering, and smart re-arming workflow API + JUnit suites.
2. **Wave 2 — Collapsed Dashboard Exception Strip, `/health` Check-Engine Console & `/lane-view` Plots (`ORNL/oscar-viewer`):**
   - Build `CollapsedLaneExceptionStrip`, `SubsystemDiagnosticsConsole`, `FleetHealthMatrixHeatmap`, `LanePeerEnvelopeChart`, `DiurnalClockHeatmap`, `EventBurstBarcode`, `ServiceAnnotationMarkers`, `MobileHealthStrip`, `/national-view` roll-up columns, and `/dashboards` widget with full 4-locale catalogs (`en`/`es`/`fr`/`el`) and Cypress component tests.
3. **Wave 3 — Work-Order Maintenance Reports & Voluntary Privacy-Preserving Fleet Export (`ORNL/osh-oakridge-modules` + `ORNL/oscar-viewer`):**
   - Implement streaming **Subsystem Health & Maintenance History** reports (`PDF`/`CSV`/`JSON`) and the allowlist-only **Voluntary Fleet Reliability Export** API + `FleetReliabilityExportDialog` + adversarial PII/IP/secret redaction JUnit & Cypress suites.
4. **Wave 4 — 10-Year Seeder Modeling, Regression Certification, Manuals & Video Guide (`ORNL/oscar-regression` + `ORNL/oscar-video-guides` + `ORNL/oscar`):**
   - Model synthetic diurnal PMT drift, flapping tamper/occupancy switches, correlated multi-lane switch drops, recurring X-ray Gamma High bursts, mobile battery/stabilization decay, and NVMe/UPS wear in `ORNL/oscar-regression/tools/ten-year-seeder/`.
   - Add end-to-end `subsystem-diagnostics` regression checks (`0` DuckDB opens on `/` & `/health`, smart re-arming, redaction verification), update `dashboard-health` / `viewer-navigation` to verify the **collapsed-by-default Lane Status Exception Strip** before expanding the full per-lane grid, refresh localized operator manuals & screenshots, and record a dedicated workflow video guide.
