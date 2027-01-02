# OSCAR 4.6.10 Multi-Tenant Academy Remote Onboarding Guide (`oscar.sh academy`)

OSCAR Academy is an opt-in multi-tenant training launcher for classroom cohorts and remote Federation Hub onboarding. Each authenticated trainee receives an isolated, short-lived OSCAR sandbox backed by private containers, a private zero-egress network, and disposable storage volumes.

Operational portal deployments remain unaffected because live `compose.yaml` is never modified. Run OSCAR Academy on a dedicated Ubuntu Server 24.04 or 26.04 LTS training host, or on a high-memory server with explicit RAM headroom reserved for live operations.

---

## 1. Built-In `:8444` Sandbox vs. Opt-In Multi-Tenant Academy

Choose the training mode that matches your team size and host resources:

| Capability | Built-In Practice Sandbox (`:8444`) | Opt-In Multi-Tenant Academy (`:8445` / Hub) |
| :--- | :--- | :--- |
| **Primary Use Case** | Shift refreshers and 1-click practice on live site hosts | Classroom cohorts and remote multi-user onboarding |
| **Concurrency Model** | Single shared disposable stack with active-session presence | Hard-capped pool of private per-trainee stacks (`ACADEMY_MAX_SESSIONS`) |
| **Curriculum & Emulators** | 30-second Welcome Primer, Core Role Tracks (`Operator Core`, `Supervisor Core`, `Admin Core`) + Optional Specialty Modules (`11` languages, RTL for `ar`/`ur`), loopback emulators, and active Organization SOP quick reference | Identical Core Role Tracks + Optional Specialty Modules (`11` languages, RTL for `ar`/`ur`), loopback emulators, and active Organization SOP quick reference |
| **Network Isolation** | Dedicated `oscar-sandbox` bridge | One `--internal` zero-egress bridge (`oscar_academy_s_<hash>`) per trainee |
| **Authentication** | Operational accounts / Passkeys / OIDC seeded one-way | Standalone Class Access Code, Federation Hub Authentik SSO, or Custom Proxy |
| **Default Expiration** | `120 min` fixed TTL (extendable to `8 h`) | `30 min` idle TTL and `240 min` hard maximum TTL (`15 s` reaper) |
| **Live Stack Overhead** | Zero when stopped (`compose.sandbox.yaml`) | Zero unless explicitly initialized (`compose.academy.yaml`) |

See the [Training Sandbox Guide](TRAINING_SANDBOX_GUIDE.md) for the single-instance `:8444` workflow and full 23-lab curriculum syllabus.

---

## 2. Architecture & Security Boundaries

OSCAR Academy splits traffic routing from Docker container orchestration across a strict privilege boundary:

```mermaid
flowchart LR
  Trainee["Trainee Browser (HTTPS)"] --> Edge["oscar-academy-proxy (UID 10004, FROM scratch, read_only)"]
  Edge -- "5-verb JSON over Unix socket" --> Agent["oscar-academy-agent.py (Root host systemd service)"]
  Agent -- "Spawns & reaps" --> NetA["--internal bridge oscar_academy_s_<hashA>"]
  Agent -- "Spawns & reaps" --> NetB["--internal bridge oscar_academy_s_<hashB>"]
  Edge -. "Outbound HTTP/WS :8282 only" .-> NetA
  Edge -. "Outbound HTTP/WS :8282 only" .-> NetB
  NetA --> OscA["oscar-academy-oscar-<hashA> + PG 19"]
  NetB --> OscB["oscar-academy-oscar-<hashB> + PG 19"]
```

Non-negotiable isolation guarantees enforced on every deployment:

1. **Zero `docker.sock` in Any Container:** Neither `oscar-academy-proxy`, `oscar-academy-tunnel`, operational `oscar`, nor any trainee container mounts `/var/run/docker.sock`. Only the host-side `oscar-academy-agent.service` talks to Docker.
2. **Hardened Zero-Dependency Edge Proxy:** `oscar-academy-proxy` is a static Go standard-library binary running inside `FROM scratch` as non-root `UID 10004` with `read_only: true`, `cap_drop: ALL`, and `no-new-privileges:true`.
3. **Edge-Only Listener Binding:** `oscar-academy-proxy` binds strictly to its `academy_edge_net` IP (`ACADEMY_LISTEN_ADDR=edge:8445`). Trainee containers attached to per-user `--internal` bridges cannot connect inbound to the proxy listener.
4. **Strict 5-Verb Unix Socket Control Plane:** The host socket (`/run/oscar-academy/control/agent.sock`, mode `0660`, group `10004`) accepts only `ensure`, `reset`, `stop`, `status`, and `touch` for validated 12-hex `userHash` identifiers.
5. **Per-Trainee Zero-Egress Bridges & Disposable Volumes:** Every trainee session runs on its own `--internal` Docker network (`oscar_academy_s_<hash>`) with zero LAN/WAN egress and zero lateral movement between trainees. Each session uses disposable named volumes (`oscar_academy_state_<hash>` and `oscar_academy_pg_<hash>` with native PostgreSQL 19 `PGDATA=/var/lib/postgresql/19/docker`), zero anonymous volumes, and zero production mounts.
6. **Per-Session Ephemeral Secrets:** Each trainee container receives a unique 64-hex `/run/secrets/academy_tunnel_secret` wired by `entrypoint.sh` via `SandboxAuthConfigSeeder configure-academy`. All session secrets are zero-overwritten and deleted on session teardown.

---

## 3. Multi-Resource Capacity Gauge, FIFO Waiting Room & Host Sizing

Each active trainee session runs a right-sized JDK 25 OSCAR sandbox (`-Xms128m -Xmx1024m`, `-XX:ActiveProcessorCount=2`, `-XX:+UseCompactObjectHeaders`, `OSCAR_MEDIAMTX_ENABLED=false`, `MALLOC_ARENA_MAX=2`, `1,408 MiB` container cap, lazy-loaded PARSeq OCR, and version-keyed `:ro` host clip & ONNX native caches at `/var/lib/oscar-academy/{clips,onnx-native}/<version>`) paired with a disposable tuned PostgreSQL 19 instance (`320 MiB` cap, `shared_buffers=48MB`, `fsync=off`, `synchronous_commit=off`).

Before admitting a new trainee, `oscar-academy-agent.py` evaluates a deterministic multi-resource `CapacityGauge` (also exposed via `--probe-capacity --json` and `oscar.sh academy init --max-sessions auto`):

- **RAM + OpenZFS ARC:** Reads `/proc/meminfo` `MemAvailable` plus reclaimable OpenZFS ARC (`size - c_min`) and accounts for `ACADEMY_RESERVE_RAM_MIB + (starting + 1) * ACADEMY_PER_SESSION_RAM_MIB` (`3,072 + 1,536 = 4,608 MiB` default floor).
- **CPU Core Budget:** Computes `cpu_max = max(1, (logical_cpus * 1000 - 500) // 750)` so multi-tenant hosts never thrash CPU cores during classroom bursts.
- **Docker Volume Disk Floor:** Checks `os.statvfs` on Docker storage (`ACADEMY_RESERVE_DISK_MIB=4096`, `ACADEMY_PER_SESSION_DISK_MIB=1024`) plus a `16 MiB` minimum on `ACADEMY_RUNTIME_DIR`.
- **Self-Expiring FIFO Waiting Room & Live Seat Visibility:** When `activeSessions >= effectiveMaxSessions`, authenticated trainees see a localized 11-language (+ RTL) HTTP `503` waiting room showing `Seats in use: X / Y`, the host-resource or seat-cap reason, and their live FIFO queue position (`Your position in line: #1 (N waiting)`), polling `GET /_academy/api/status?ensure=1` every `5 s` and launching automatically the moment a seat opens. Active trainees also see live seat usage, 5-minute pre-expiry warnings, and graceful maintenance drain countdowns inside the Training Coach dock (while `/_academy/login` and `/_academy/healthz` expose strictly zero pre-login telemetry).
- **Air-Gapped Offline Bundling & Operational Management:** `oscar-academy-proxy:4.6.6` (`~3.5 MiB` `FROM scratch` binary) is bundled directly inside `offline-images.tar` for air-gapped classrooms. Administrators can update individual settings without clobbering defaults via `sudo bash oscar.sh academy configure ...`, rotate standalone class access codes without restarting active trainee sessions via `sudo bash oscar.sh academy rotate-code`, support all four `--trainee-role` modes (`admin | operator | viewer | mirror-groups`), inspect true Docker proxy/tunnel health via `oscar.sh academy status --json`, and optionally publish read-only zero-PII capacity & drain badges to `ORNL/oscar-federation-hub v4.1.2` via secret-authenticated `GET /_academy/api/pool`.

| Dedicated Academy Host RAM | Recommended `ACADEMY_MAX_SESSIONS` (4C+ CPU) | Suggested `ACADEMY_RESERVE_RAM_MIB` |
| :--- | :---: | :---: |
| `16 GiB` | `7` (or `auto`) | `3072` |
| `32 GiB` | `16` (or `auto`) | `4096` |
| `64 GiB` | `32` (or `auto`) | `6144` |
| `128 GiB` | `64` (or `auto`) | `8192` |

---

## 4. Deployment Mode A — Standalone Classroom / LAN Server

Use `standalone` mode for local training labs, workshops, and air-gapped classrooms without an external Identity Provider.

1. Initialize Academy configuration and generate a Class Access Code (`>= 12` characters), 32-byte HMAC cookie key, and dedicated self-signed TLS certificate:
   ```bash
   sudo bash oscar.sh academy init \
     --mode standalone \
     --port 8445 \
     --max-sessions 4 \
     --idle-ttl-minutes 30 \
     --max-ttl-minutes 240
   ```
   Pass `--tls-cert /path/to/academy.crt --tls-key /path/to/academy.key` to import a CA-issued TLS certificate instead of generating a self-signed keypair. Academy never copies operational `tls/server.key`.
2. Install the root host orchestrator systemd service and launch the edge proxy:
   ```bash
   sudo bash oscar.sh academy install-agent
   sudo bash oscar.sh academy start
   ```
3. Share the HTTPS URL (`https://<training-host>:8445`) and the Class Access Code printed by `academy init`.
4. Trainees open `/_academy/login` (localized across all `11` supported languages — `en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur` — with full RTL layout for `ar` and `ur`), enter their Trainee ID (`2–32` alphanumeric, `.`, `_`, or `-` characters) and Class Access Code, and receive an `HttpOnly; Secure; SameSite=Lax` HMAC-SHA256 `OSCAR_ACADEMY_SESSION` cookie. Only *failed* login attempts are rate-limited (`5` per minute per client IP by default, configurable via `--login-rate-limit`), so entire classrooms sharing one Wi-Fi NAT router can sign in simultaneously without HTTP `429` lockouts. Auto-generated self-signed standalone certificates suppress `Strict-Transport-Security` to avoid locking out other ports on the same host.

---

## 5. Deployment Mode B — Zero-Trust Federation Hub Publishing

Use `hub` mode to publish OSCAR Academy through an `ORNL/oscar-federation-hub` Caddy + Authentik + Headscale gateway with zero inbound firewall ports.

1. Initialize Academy in `hub` mode. By default, `hub` mode binds the proxy listener to `127.0.0.1:8445` on the host while keeping `academy_edge_net` reachable by the companion WireGuard tunnel:
   ```bash
   sudo bash oscar.sh academy init \
     --mode hub \
     --max-sessions 8 \
     --idle-ttl-minutes 30 \
     --max-ttl-minutes 240
   ```
2. Copy the generated shared secret from `<storage-root>/academy/secrets/hub-secret.txt` into your Federation Hub Caddy route (`X-Oscar-Academy-Secret`). On every request, `oscar-academy-proxy` strips spoofable headers, verifies `X-Oscar-Academy-Secret` in constant time, and maps `X-Authentik-Uid` / `X-Authentik-Username` / `X-Authentik-Groups` to a deterministic private trainee session.
3. Install the host agent and start Academy:
   ```bash
   sudo bash oscar.sh academy install-agent
   sudo bash oscar.sh academy start
   ```
4. Enroll the dedicated Zero-Trust tunnel sidecar (`oscar-tunnel`, serving `tcp://academy-proxy:8445` on WireGuard port `:18445`; pre-tagged Headscale preauth keys supply `tag:oscar-academy` automatically, so pass `--tags` only if your control plane requires explicit client-advertised tags):
   ```bash
   sudo bash oscar.sh academy enable-tunnel \
     --domain hub.example.org \
     --service academy \
     --auth-key-file /root/academy-headscale-preauth.key
   ```
   `oscar-academy-agent.service` sets `RuntimeDirectoryPreserve=yes` so restarting the host agent preserves `/run/oscar-academy/control` without orphaning `oscar-academy-proxy`'s socket mount.
5. Disable the tunnel at any time without removing Academy settings:
   ```bash
   sudo bash oscar.sh academy disable-tunnel
   ```

---

## 6. Deployment Mode C — Custom Enterprise Reverse Proxy

Use `proxy-headers` mode when terminating TLS and SSO behind an existing enterprise reverse proxy (Nginx, Traefik, Apache, or Envoy).

```bash
sudo bash oscar.sh academy init \
  --mode proxy-headers \
  --bind-host 127.0.0.1 \
  --port 8445 \
  --proxy-secret-header X-Oscar-Academy-Secret \
  --proxy-user-header X-Forwarded-User \
  --proxy-groups-header X-Forwarded-Groups \
  --hub-secret-file /root/academy-proxy-secret.txt
```

Your upstream reverse proxy must terminate HTTPS, strip untrusted client headers, inject the configured shared secret header (`>= 16` characters), and forward WebSocket upgrades for `/sensorhub/mqtt`.

---

## 7. Trainee Experience, Curriculum Structure, Controls & Automatic Reaping

- **30-Second Welcome Primer, Core Role Tracks & Optional Specialty Modules:** New trainees start with a concise **30-second Welcome Primer** introducing the sandbox safety guarantees and core workspace navigation before selecting a focused **Core Role Track** — **Operator Core**, **Supervisor Core**, or **Admin Core** — covering essential day-one duties. Specialized site capabilities (such as Cargo X-Ray WCO UFF, Mobile Detectors, Per-Lane `WebRelay-Quad`, Custom Widget Dashboards, Multi-Node Federation, NMT Maintenance Handoff, and USB NVMe Disaster Recovery) are organized as **Optional Specialty Modules** so trainees can master core shift tasks first and add specialty labs as needed.
- **Organization SOP & Customizable Training Flow (`ACADEMY_ORG_SOP_FILE` & `/extensions?tab=sop`):** Trainees automatically see the site's active **Organization SOP & Triage Playbook** and tailored curriculum (`trainingFlow`) from **Help (`?`)** and inside the Training Coach dock. Administrators can configure an organization-wide `organization-sop.json` (exported from **`/extensions?tab=sop`**, including the point-and-click **Customize Training Flow** assignments—`Optional Specialty`, `Promote to Core`, or `Hide from Site Training` for optional modules such as Cargo X-Ray WCO UFF `op-5`, Vehicle OCR `op-4`, Mobile Detectors, `WebRelay-Quad`, Custom Dashboards, Offline QR Transfer, Role-Scoped Views, Runtime Extensions, and UPS/Offline—the **"Auto-hide labs for features disabled on this server"** switch, and per-lab **Site Procedure Notes** `siteNotesByLabId`) once on the Academy host:
  1. **At initialization:** Pass `--org-sop-file /etc/oscar/organization-sop.json` to `sudo bash oscar.sh academy init ...`, **or** set `ACADEMY_ORG_SOP_FILE=/etc/oscar/organization-sop.json` in `<storage-root>/academy/academy.env` (blank by default) and restart Academy (`sudo bash oscar.sh academy start`). Ensure the file is readable by the non-root `oscar` container (`UID 10001`, e.g., `chmod 0644 /etc/oscar/organization-sop.json`).
  2. **Read-Only Per-Trainee Mount & Fail-Safe Validation:** Before spawning each per-trainee `oscar` container, `oscar-academy-agent.py` verifies that `ACADEMY_ORG_SOP_FILE` resolves to a readable regular `.json` file (`<= 256 KiB`, valid UTF-8 JSON object) and mounts it read-only at `/var/lib/oscar/extensions/sop/organization-sop.json:ro` (pre-initializing `/var/lib/oscar/extensions/sop` as `10001:10001` so other practice extensions remain writable). If the file is missing, oversized, non-JSON, or malformed, the agent logs a warning and skips the mount fail-safe so trainee containers still boot cleanly with OSCAR's shipped baseline SOP. `oscar.sh academy status [--json]` and agent status expose a boolean `orgSopConfigured` flag without ever leaking host filesystem paths. See the [Pluggable Extensions & Regional Packs Guide](PLUGGABLE_EXTENSIONS_GUIDE.md#10-organization-sop--triage-playbook-sop) for the complete JSON schema.
- **Boot Splash (`/_academy/starting`):** When a trainee signs in for the first time (or clicks **Start Fresh Session** / triggers a reset), `oscar-academy-proxy` serves an inline 11-language Boot Splash page (`en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur` with RTL layout for `ar`/`ur`) that polls `GET /_academy/api/status?ensure=1` every `1.5 s`, shows startup progress phases, and redirects to `/` as soon as the container is ready. Non-HTML API/XHR callers receive HTTP `503` with `Retry-After: 2` during startup.
- **Reset My Sandbox (`POST /_academy/api/session/reset`):** Protected by same-origin and `X-Requested-With` CSRF validation. Tears down the caller's containers, volumes, and secrets, clears `OSCAR_SESSION`, and spawns a clean sandbox.
- **Hardened Non-Respawning End Session (`POST /_academy/api/session/end`):** Protected by the same CSRF checks. Before stopping the trainee's containers, volumes, and secrets, `oscar-academy-proxy` evicts the cached route and records a `15 s` in-memory post-end cooldown. Only interactive top-level HTML document navigations (`GET` document loads — never `/sensorhub/*` API/XHR, `Sec-Fetch-Dest: empty`, Next.js RSC/prefetch, or WebSocket reconnects) may call the host agent's `ensure` verb; all non-HTML requests with no cached route call read-only `status` and receive `HTTP 503` (`{"status":"session_ended","error":"session_not_active"}`, `Cache-Control: no-store`) once stopped, preventing in-flight SPA unload traffic from ever respawning a ghost container pair. Clicking **Start Fresh Session** on `/_academy/ended` links explicitly to `/_academy/starting` (or `/_academy/login` in standalone mode), immediately clearing the cooldown on deliberate user action.
- **15-Second Idle & Max TTL Reaper:** Active proxied requests debounce `touch` heartbeats every `30 s`. Every `15 s`, `oscar-academy-agent.py` reaps any session exceeding `ACADEMY_IDLE_TTL_MINUTES` or `ACADEMY_MAX_TTL_MINUTES` and wipes all disposable resources with zero residue.

---

## 8. Administrator CLI Reference

Run all Academy commands from the OSCAR release directory:

```bash
# Initialize or reconfigure Academy settings, secrets, and optional host-mounted Organization SOP
sudo bash oscar.sh academy init [--mode standalone|hub|proxy-headers] [--max-sessions N] [--org-sop-file /etc/oscar/organization-sop.json]

# Install or remove the host orchestrator systemd service
sudo bash oscar.sh academy install-agent
sudo bash oscar.sh academy uninstall-agent

# Start or stop Academy (stop wipes all active trainee sessions and secrets)
sudo bash oscar.sh academy start
sudo bash oscar.sh academy stop

# Inspect proxy, host agent, tunnel, session capacity, and OpenZFS-aware RAM
sudo bash oscar.sh academy status [--json]

# List active trainee sessions and remaining idle/max TTL
sudo bash oscar.sh academy sessions [--json]

# Immediately terminate and wipe one trainee session or all sessions
sudo bash oscar.sh academy kick <12-hex-userHash>
sudo bash oscar.sh academy kick --all

# Pause new Academy sessions cleanly for staging/maintenance while letting active trainees finish
sudo bash oscar.sh academy drain --reason "Scheduled 50-lane staging certification" --wait --timeout 2700 [--force]
sudo bash oscar.sh academy resume

# Enable or disable the optional Headscale WireGuard Hub tunnel (:18445)
sudo bash oscar.sh academy enable-tunnel --domain <HUB_DOMAIN> --service <SLUG> --auth-key-file <PATH>
sudo bash oscar.sh academy disable-tunnel [--purge-state]
```

> **Time-sharing Academy with a staging/certification server:** When hosting Multi-Tenant Academy on an isolated staging or staging-support host, call `sudo bash oscar.sh academy drain --reason "Scheduled staging validation" --wait --timeout 2700` before starting a certification run and register `trap 'sudo bash oscar.sh academy resume' EXIT`. New logins immediately see a localized `503` maintenance notice, existing trainees keep working uninterrupted until they finish (or hit the drain timeout), and `SO_PEERCRED` ensures only root host administration can issue `drain`/`resume` over the host control socket.

---

## 9. Related Documentation

- [Training Sandbox & Guided Walkthrough Guide](TRAINING_SANDBOX_GUIDE.md)
- [Pluggable Runtime Extensions & Regional Packs Guide](PLUGGABLE_EXTENSIONS_GUIDE.md)
- [Identity & Federation Guide](IDENTITY_AND_FEDERATION_GUIDE.md)
- [Administrator Deployment Guide](../dist/release/DEPLOYMENT.md)
- [Quick Start Guide](../dist/release/QUICKSTART.md)
