# OSCAR 4.5.12 Native UPS Monitoring & Graceful Controlled Shutdown Guide

OSCAR 4.5.12 includes a native host **Uninterruptible Power Supply (UPS)** monitoring and database-safe controlled shutdown subsystem for **Ubuntu Server 24.04 / 26.04 LTS**, **Windows 11 + WSL 2**, and **macOS Apple Silicon & Intel** (`oscar.sh macos ups-sync` / `com.oscar.macos-ups` LaunchDaemon bridging `pmset -g batt` for MacBook built-in batteries and macOS-recognized USB-HID UPS units; see [`MACOS_DEPLOYMENT_GUIDE.md`](MACOS_DEPLOYMENT_GUIDE.md)). It monitors utility power transitions, battery charge, estimated runtime, load, and input voltage directly on the deployment host, surfaces live power alerts inside **OSCAR Viewer**, and executes an ordered **PostgreSQL `CHECKPOINT;`-protected shutdown** before battery exhaustion.

> **Companion Video Guide:** Watch [Module 36 — Configure Native UPS Monitoring, Power-Loss Alerts & Graceful Controlled Shutdown (`36-ups-monitoring-and-controlled-shutdown.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/36-ups-monitoring-and-controlled-shutdown.mp4) ([WebVTT captions](https://github.com/ORNL/oscar-video-guides/blob/main/captions/36-ups-monitoring-and-controlled-shutdown.vtt)) in [VIDEO_GUIDES.md](VIDEO_GUIDES.md#36-ups-monitoring-and-controlled-shutdown).
>
> **Zero-Clutter Shipped Default:** UPS monitoring ships **unconfigured** (`enabled = false`). Until an administrator enables it on the host, **zero** host polling timers run, **zero** extra JVM background threads are started, `GET /sensorhub/oscar/diagnostics/ups-status` returns `200 OK` with `"configured": false`, and **OSCAR Viewer** renders nothing on `/health` or in the global navigation bar.
>
> **Storage Power-Loss Durability & Hardware Guidance:** PostgreSQL WAL (`fsync=on`, `full_page_writes=on`, `data_checksums=on`), atomic Parquet/state publication, and `ext4` journaling protect against sudden power cuts only as far as the underlying storage hardware honors disk flushes. On consumer or client NVMe drives lacking capacitor-backed Power-Loss Protection (PLP), an abrupt power pull during heavy writes — particularly through Windows' extra NTFS and Hyper-V VHDX translation layers — carries higher corruption risk than bare-metal Linux. For harsh or unreliable-power field deployments, always pair OSCAR with a supported UPS, prefer bare-metal Ubuntu Server LTS with `oscar-ups.sh` where possible, and on Windows 11 enable `oscar-ups.ps1` while keeping disk write-cache buffer flushing intact.

---

## 1. Architecture & Zero-`docker.sock` Security Boundary

OSCAR deliberately keeps host power control outside all Docker containers and exposes UPS telemetry to the application strictly over a unidirectional read-only filesystem boundary:

1. **Zero `docker.sock` Inside Containers (`./ups:/run/oscar-ups:ro`):**
   - The privileged host agent (`oscar-ups.sh` on Ubuntu; `oscar-ups.ps1` on Windows) polls local UPS drivers and publishes a single JSON telemetry snapshot atomically to `./ups/status.json` (`mktemp` + `chmod 0644` + `sync` + `mv -fT` on Linux; `WriteThrough` + Win32 `MoveFileEx` + `docker-users:(OI)(CI)RX` ACL on Windows), rejecting symbolic links, junctions, and NTFS reparse points on every path component.
   - `dist/release/compose.yaml` bind-mounts `./ups:/run/oscar-ups:ro` read-only into the non-root `oscar` container (where `/run/oscar-ups` is pre-created mode `0555` in `dist/release/docker/oscar/Dockerfile`).
   - Because neither `oscar` nor `gateway` mounts `/var/run/docker.sock` or writes to `/run/oscar-ups`, a compromised JVM or browser session can never forge UPS telemetry or trigger a host shutdown.
2. **Hardened JVM Inspection & Staleness Detection (`UpsStatusInspector`):**
   - Reads `/run/oscar-ups/status.json` (overridable in tests via `-Doscar.ups.status.path` or `OSCAR_UPS_STATUS_FILE`) on demand with **zero** background threads.
   - Enforces `Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)` and a strict **`64 KiB` (`65,536`-byte) file-size cap**. Missing, unreadable, symlinked, oversized, or malformed JSON files safely degrade to `UNCONFIGURED` (`HTTP 200`, never `HTTP 500`).
   - Evaluates the snapshot's `updatedAt` UTC timestamp against the server clock: whenever `configured` is `true` and `ageSeconds > 90` (the default `90 s` staleness threshold), `UpsStatusInspector` sets `stale: true` and elevates `status` to `STALE`—except when `status` is already `SHUTTING_DOWN`, which is always preserved so operators continue seeing the critical shutdown notice.
3. **Upgrade-Safe Persistent Configuration:**
   - Host UPS settings live **outside** the versioned release directory (`/etc/oscar/ups.env` mode `0600` on Linux; `%ProgramData%\OSCAR\ups.json` on Windows), so clean-directory `4.0.0+` in-place upgrades (`oscar upgrade`) preserve UPS thresholds and automatically re-register the host polling agent for the new release path.

---

## 2. Host Configuration & CLI Operations

### 2.1 Ubuntu Server 24.04 & 26.04 LTS (`oscar.sh ups ...`)

The Linux agent (`dist/release/oscar-ups.sh`, invoked through `oscar.sh ups`) supports three native telemetry backends:

| `--driver` Value | Backend Utility / Interface | Default `--target` | Notes |
| --- | --- | --- | --- |
| `auto` *(default)* | Probes `nut` -> `apcupsd` -> `sysfs` in order | Driver default | Recommended for standard USB or networked UPS deployments |
| `nut` | Network UPS Tools (`upsc`) | First UPS from `upsc -l` (`<name>@localhost`) or `ups@localhost` | Supports local USB and remote NUT servers (`ups@198.51.100.5`) |
| `apcupsd` | APC UPS Daemon (`apcaccess status`) | `127.0.0.1:3551` | Reads `STATUS`, `BCHARGE`, `TIMELEFT`, `LOADPCT`, `LINEV`, `MODEL` |
| `sysfs` | Linux kernel USB HID power supply (`/sys/class/power_supply`) | First `type=UPS` or USB HID `hid-*` battery | Zero third-party daemon required for kernel-supported USB HID UPS units |

#### Configuration & Agent Lifecycle (Linux)

```sh
# 1. Enable UPS monitoring, save /etc/oscar/ups.env (0600), and start oscar-ups-monitor.timer (10 s)
sudo bash oscar.sh ups configure \
  --driver auto \
  --min-battery-pct 20 \
  --min-runtime-seconds 300 \
  --auto-shutdown true \
  --poweroff-host true

# Optional: target a specific NUT or apcupsd endpoint
sudo bash oscar.sh ups configure --driver nut --target rack-ups@127.0.0.1

# 2. Check current UPS status (human-readable or raw JSON)
./oscar.sh ups status
./oscar.sh ups status --json

# 3. Trigger a one-shot poll without executing shutdown (or live poll)
sudo bash oscar.sh ups poll --dry-run
sudo bash oscar.sh ups poll

# 4. Reinstall or remove the systemd polling units (oscar-ups-monitor.service + .timer)
sudo bash oscar.sh ups install-agent
sudo bash oscar.sh ups remove-agent

# 5. Disable UPS monitoring and return OSCAR Viewer to zero-clutter UNCONFIGURED state
sudo bash oscar.sh ups configure --disable
```

- **Configurable Policy Bounds:** `--min-battery-pct` accepts integers `5`–`95` (default `20`), `--min-runtime-seconds` accepts integers `60`–`7200` (default `300`), `--auto-shutdown` accepts `true|false` (default `true`), and `--poweroff-host` accepts `true|false` (default `true`).
- **Systemd Polling Units:** `install-agent` writes `/etc/systemd/system/oscar-ups-monitor.service` (`Type=oneshot`, `Nice=10`) and `/etc/systemd/system/oscar-ups-monitor.timer` (`OnBootSec=10s`, `OnUnitActiveSec=10s`, `AccuracySec=2s`), then executes an immediate non-destructive dry-run poll to populate `./ups/status.json`.

### 2.2 Windows 11 + WSL 2 (`oscar.bat ups ...`)

The Windows PowerShell 5.1 agent (`dist/release/oscar-ups.ps1`, invoked through `oscar.bat ups` from an Administrator PowerShell window) supports both PowerShell `-Option` and POSIX `--option` flags and persists policy in `%ProgramData%\OSCAR\ups.json`:

| `-Driver` Value | Backend Utility / Interface | Default `-Target` | Notes |
| --- | --- | --- | --- |
| `auto` *(default)* | Probes `win32` -> `nut` -> `apcupsd` (or routes `@` to `nut`, `:` to `apcupsd`) | Driver default | Works out of the box with standard Windows USB HID UPS devices |
| `win32` | Windows CIM `Win32_Battery` | First detected HID UPS / battery | Zero extra software required when Windows recognizes the USB UPS battery |
| `nut` | NUT for Windows (`upsc.exe`) | First UPS from `upsc.exe -l` or `ups@localhost` | Searches `PATH` and standard `Program Files\NUT\bin` paths |
| `apcupsd` | `apcupsd` for Windows (`apcaccess.exe`) | `127.0.0.1:3551` | Searches `PATH` and standard `C:\apcupsd\bin` / `Program Files\apcupsd\bin` paths |

#### Configuration & Agent Lifecycle (Windows 11)

```powershell
# 1. Enable UPS monitoring, save %ProgramData%\OSCAR\ups.json, and register Scheduled Task OSCAR-UPS-Monitor
.\oscar.bat ups configure `
  -Driver auto `
  -MinBatteryPct 20 `
  -MinRuntimeSeconds 300 `
  -AutoShutdown true `
  -PowerOffHost true

# 2. Check current UPS status (human-readable or raw JSON)
.\oscar.bat ups status
.\oscar.bat ups status -Json

# 3. Run a single poll (dry-run or live)
.\oscar.bat ups poll -DryRun
.\oscar.bat ups poll

# 4. Reinstall or remove the SYSTEM Scheduled Task (OSCAR-UPS-Monitor, 10 s agent-watch loop)
.\oscar.bat ups install-agent
.\oscar.bat ups remove-agent

# 5. Disable UPS monitoring and return OSCAR Viewer to zero-clutter UNCONFIGURED state
.\oscar.bat ups configure -Disable
```

- **Scheduled Task Design:** `install-agent` registers `OSCAR-UPS-Monitor` as `SYSTEM` (`RunLevel Highest`) with both `-AtStartup` and a `5`-minute keep-alive trigger (`AllowStartIfOnBatteries`, `DontStopIfGoingOnBatteries`, `MultipleInstances IgnoreNew`) running `oscar-ups.ps1 agent-watch` on a `10 s` loop.

---

## 3. PostgreSQL `CHECKPOINT;`-Protected Controlled Shutdown & Safe Testing

When `autoShutdown` is `true` and a poll observes either an explicit UPS forced-shutdown signal (`FSD` / `SHUTTING DOWN`), a hardware low-battery flag (`LB` / `LOWBATT` / `Win32_Battery` Low/Critical), or an on-battery reading at or below `minBatteryPct` or `minRuntimeSeconds`, the host agent acquires a single-instance shutdown lock (`/run/lock/oscar-ups-shutdown.lock` on Linux; `Global\OSCAR-UPS-ControlledShutdown` mutex on Windows) and executes the **6-step ordered shutdown sequence**:

| Step | Action | Data-Integrity Purpose |
| :---: | --- | --- |
| **1** | Publish `./ups/status.json` with `status: "SHUTTING_DOWN"`, `shutdownInProgress: true`, and pause `2 s` if `gateway` is running | Notifies connected OSCAR Viewer browsers immediately with the red critical shutdown banner before closing HTTPS connections |
| **2** | Stop `oscar-sandbox` (if active), `oscar-remote-access` (`stop-if-enabled`), and `gateway` (`30 s` timeout) | Halts incoming browser/API mutations and tears down ephemeral training/tunnel containers cleanly |
| **3** | Stop `oscar` (`45 s` graceful drain, `60 s` wrapper timeout) while `postgres` remains running | Allows OpenSensorHub drivers, `DailyFileJournalService`, Parquet exporters, and HikariCP connections to flush cleanly without DB disconnect errors |
| **4** | Execute bounded `30 s` PostgreSQL `CHECKPOINT;` via `oscar_bootstrap` `psql` (`IFS= read -r` from `/run/secrets/postgres_bootstrap_password`) | Flushes all PostgreSQL dirty shared buffers to disk before container shutdown (`oscar-ups.sh` wraps every Docker/psql call in `timeout --kill-after=10s "${seconds}s" "$@" </dev/null` so GNU `timeout`'s process group can never stall on `SIGTTIN` when invoked from an interactive TTY/SSH session) |
| **5** | Stop `postgres` (`60 s` graceful drain, `75 s` wrapper timeout) | Performs a fast, clean PostgreSQL shutdown with zero crash-recovery replay required on next boot |
| **6** | Flush host filesystems (`sync` on Linux) and power off host (`systemctl poweroff` / `shutdown -h now` on Linux; `Stop-Computer -Force` on Windows) | Completes orderly host power-off unless `powerOffHost=false` or `--no-host-poweroff` / `-NoHostPowerOff` is supplied |

> **Verified Live 50-Lane Mid-Write & Interactive PTY Protection:** On Linux, `oscar-ups.sh` runs every bounded shutdown command via `timeout --kill-after=10s "${seconds}s" "$@" </dev/null`, guaranteeing both TTY `SIGTTIN` immunity (exercised by a live PTY regression test in `tools/test-ups-monitoring.sh`) and hard `SIGKILL` escalation if a child ignores `SIGTERM`. Under live 50-lane mid-write ingestion load, `oscar-ups.sh shutdown --no-host-poweroff` completes in **`~9.0 s`** with a clean PostgreSQL `CHECKPOINT;` (`checksum_failures = 0`), `0` stuck archive jobs, `0` CRC32C dailyfile errors, and full `archive verify` parity on restart.

### Safe Non-Destructive Verification (`shutdown --dry-run` & `simulate`)

Always verify UPS alerting and shutdown preconditions **without** stopping containers or powering off the host:

```sh
# Linux: verify paths, compose.yaml, .env, Docker daemon, service states, and 6-step plan (zero mutation)
./oscar.sh ups shutdown --dry-run

# Linux: test UI banners and /health rendering across every UPS state (NEVER triggers shutdown)
./oscar.sh ups simulate --state ONLINE --battery-pct 100 --runtime-seconds 2400 --load-pct 28
./oscar.sh ups simulate --state ON_BATTERY --battery-pct 72 --runtime-seconds 1140 --load-pct 31
./oscar.sh ups simulate --state LOW_BATTERY --battery-pct 14 --runtime-seconds 180 --load-pct 34
./oscar.sh ups simulate --state SHUTTING_DOWN --battery-pct 12 --runtime-seconds 140 --load-pct 29
./oscar.sh ups simulate --state COMMS_LOST

# Return to unconfigured state (or run 'sudo bash oscar.sh ups poll' if real UPS hardware is attached)
./oscar.sh ups simulate --state UNCONFIGURED
```

Windows equivalents:

```powershell
.\oscar.bat ups shutdown -DryRun
.\oscar.bat ups simulate -State ON_BATTERY -BatteryPct 68 -RuntimeSeconds 960 -LoadPct 32
.\oscar.bat ups simulate -State LOW_BATTERY -BatteryPct 14 -RuntimeSeconds 180 -LoadPct 34
.\oscar.bat ups simulate -State UNCONFIGURED
```

> **Important:** `ups simulate` writes a synthetic snapshot directly to `./ups/status.json` and **never** stops containers or powers off the host. If the systemd timer or Windows Scheduled Task is actively running against a real UPS, its next `10 s` poll will overwrite the simulated snapshot with live telemetry. To test container draining without powering off a lab host, pass `--no-host-poweroff` (Linux) or `-NoHostPowerOff` (Windows) to `ups shutdown`.

---

## 4. Diagnostics API, Support Bundles & OSCAR Viewer UI

### 4.1 `GET /sensorhub/oscar/diagnostics/ups-status` JSON Contract

- **Authentication & Authorization:** Requires an authenticated interactive OSCAR session or Basic Auth credential with a valid interactive role (`admin`, `operator`, or `viewer` enforced by `OscarServletSecurity.hasValidInteractiveUserRole`). Returns `401 Unauthorized` if unauthenticated and `403 Forbidden` otherwise.
- **HTTP Response Headers:** `Content-Type: application/json; charset=UTF-8`, `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`.
- **Status Codes:** Always returns `200 OK` for authorized callers (even when unconfigured or when `./ups/status.json` is missing).

| Normalized `status` Value | Meaning | Triggers Global Alert Banner? | Severity |
| --- | --- | :---: | --- |
| `UNCONFIGURED` | UPS monitoring is disabled or no valid status snapshot exists | No *(UI hidden)* | None |
| `ONLINE` | Utility AC power normal (unless `replaceBattery` or `overload` is `true`) | No *(only on `/health`)* | Healthy (`success`) |
| `ON_BATTERY` | Utility power lost; host running on UPS battery | **Yes** | Warning (`warning`) |
| `LOW_BATTERY` | On battery and below threshold or UPS low-battery flag active | **Yes** | Critical (`error`) |
| `SHUTTING_DOWN` | Ordered OSCAR controlled shutdown in progress (`shutdownInProgress: true`) | **Yes** | Critical (`error`) |
| `COMMS_LOST` | Host agent could not communicate with the configured UPS driver | **Yes** | Warning (`warning`) |
| `STALE` | Snapshot `updatedAt` exceeds `staleThresholdSeconds` (`90 s`) | **Yes** | Warning (`warning`) |

Example response when unconfigured:

```json
{
  "configured": false,
  "available": false,
  "stale": false,
  "status": "UNCONFIGURED",
  "checkedAt": "2026-12-01T18:30:00Z"
}
```

Example response during an active utility power outage (`ON_BATTERY`):

```json
{
  "configured": true,
  "available": true,
  "stale": false,
  "staleThresholdSeconds": 90,
  "ageSeconds": 4,
  "status": "ON_BATTERY",
  "driver": "nut",
  "upsName": "ups@localhost",
  "model": "APC Smart-UPS 1500",
  "rawStatus": "OB DISCHRG",
  "onBattery": true,
  "lowBattery": false,
  "replaceBattery": false,
  "overload": false,
  "shutdownInProgress": false,
  "batteryChargePct": 72.0,
  "batteryRuntimeSeconds": 1140,
  "loadPct": 31.0,
  "inputVoltage": 0.0,
  "shutdownPolicy": {
    "autoShutdownEnabled": true,
    "minBatteryPct": 20,
    "minRuntimeSeconds": 300,
    "powerOffHost": true
  },
  "updatedAt": "2026-12-01T18:29:56Z",
  "checkedAt": "2026-12-01T18:30:00Z",
  "message": "UPS running on battery power (ups@localhost)."
}
```

### 4.2 Support Bundle Integration

- **In-UI Support Bundle (`SupportBundleHandler`):** Automatically includes redacted UPS telemetry in both **`backend/ups-status.json`** and inside **`backend/storage-summary.json`** under the **`storage.ups`** field.
- **Host CLI Support Bundle (`oscar.sh support-bundle` / `oscar.bat support-bundle`):** Captures redacted **`ups/status.json`** directly from the release directory even when Docker containers are stopped or after an automated UPS shutdown.

### 4.3 OSCAR Viewer Experience (`/health` Panel & Global Power-Loss Alert Banner)

All UPS indicators are localized across all four supported OSCAR Viewer languages (`en`, `es`, `fr`, `el`) and pause polling automatically while the browser tab is hidden (`document.visibilityState === "hidden"`):

1. **Status of Health UPS Panel (`/health` — `UpsStatusPanel`):**
   - Polls `GET /sensorhub/oscar/diagnostics/ups-status` every **`15 s`**.
   - Renders **nothing** (`null`) when `configured` is `false`.
   - When configured, displays a compact strip showing the normalized UPS state chip, battery charge %, estimated runtime, UPS load %, operator message, and a collapsible native `<details>/<summary>` disclosure (**UPS details & shutdown policy**) listing model, UPS name, driver, input voltage, auto-shutdown status, configured thresholds, host power-off policy, and last update timestamp.

   ![UPS Power & Battery Status Panel on Status of Health](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/60-ups-health-status-panel.png)

2. **Global Active Power-Loss Alert Banner (`UpsGlobalAlertBanner` in `Navbar`):**
   - Polls every **`15 s`** at rest and accelerates to **`5 s`** while an alert state is active.
   - Renders **nothing** when unconfigured or healthy `ONLINE`.
   - On any active alert state (`ON_BATTERY`, `LOW_BATTERY`, `SHUTTING_DOWN`, `COMMS_LOST`, `STALE`, `replaceBattery`, or `overload`), renders a compact, single-row `role="alert"` (`aria-live="assertive"`) warning or critical banner at the top of every OSCAR Viewer page with live battery charge % and remaining runtime so console operators never miss an outage or imminent controlled shutdown.

   ![Global Active UPS Power-Loss Alert Banner in OSCAR Viewer](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/61-ups-power-loss-alert-banner.png)

---

## 5. Troubleshooting

| Symptom | Checks & Resolution |
| --- | --- |
| UPS panel does not appear on `/health` | Confirm UPS monitoring was configured (`./oscar.sh ups status` or `.\oscar.bat ups status`) and that `configured` is `true` in `./ups/status.json`. Unconfigured sites intentionally hide the panel. |
| Status shows `STALE` (`ageSeconds > 90`) | Verify the host polling agent is running: `systemctl status oscar-ups-monitor.timer` (Linux) or `Get-ScheduledTask -TaskName OSCAR-UPS-Monitor` (Windows). Re-register with `ups install-agent` if needed. |
| Status shows `COMMS_LOST` | Check USB cable/network reachability and verify the underlying backend directly (`upsc -l`, `apcaccess status`, `/sys/class/power_supply`, or `Get-CimInstance Win32_Battery`). Confirm `--driver` and `--target` match the installed daemon. |
| Agent refuses to write `./ups/status.json` | Both agents and `UpsStatusInspector` reject symlinks, junctions, and NTFS reparse points for security. Ensure the release directory, `./ups`, and `./ups/status.json` are real local directories/files. |
| Want to verify shutdown behavior safely on a live host | Run `./oscar.sh ups shutdown --dry-run` (or `.\oscar.bat ups shutdown -DryRun`) to validate Compose/Docker preconditions and print the 6-step plan without stopping services or powering off. |

---

## 6. Related Documentation

- [Status of Health Guide](STATUS_OF_HEALTH.md)
- [Diagnostic Flight Recorder & Redacted Support Bundle Guide](DIAGNOSTICS_AND_FLIGHT_RECORDER.md)
- [Storage Operations Runbook](STORAGE_OPERATIONS.md)
- [OSCAR Administrator Guide](../dist/release/DEPLOYMENT.md)
- [How-To Video Guides (`#36`: Native UPS Monitoring & Controlled Shutdown)](VIDEO_GUIDES.md#36-ups-monitoring-and-controlled-shutdown)
