# OSCAR 4.5.21 National Maintenance Tracker (NMT) Integration Guide

**OSCAR 4.5.21** introduces a cryptographically authenticated, air-gap-safe **Maintenance Handoff & Closed-Loop Service Receipt** protocol connecting OSCAR's Predictive Subsystem Health engine on the Central Alarm Station (CAS) with external **National Maintenance Tracker (NMT)** / CMMS ticketing systems and **Local Maintenance Providers (LMPs)**—and **OSCAR 4.5.21** adds browser-uploadable **Predictive Maintenance** tuning packs and Java SPI rule/advisor plugins under **`OSCAR Viewer -> Extensions` (`/extensions?tab=diagnostics`)**.

This guide provides NMT backend engineers, mobile/scanner application developers, and field integration teams with the complete wire specification, Ed25519 verification contract, REST API reference, all **20 built-in `DIAG-*` work-order mappings**, security/sandbox rules, and drop-in multi-language receiver SDKs ([`tools/nmt-handoff-sdk/`](../tools/nmt-handoff-sdk/README.md)).

---

## 1. Executive Overview & Closed-Loop Workflow

Radiation portal monitoring (RPM) sites often operate on air-gapped or strictly segmented local networks where CAS operators monitor portal health inside OSCAR, while LMP technicians track spare parts, work orders, and SLA closures in an external NMT system. Historically, transferring diagnostic details required re-typing lane faults by hand and manually closing maintenance banners after service visits.

**OSCAR 4.5.21** closes that loop with three interoperable transport modes sharing one signed data model (`org.oscar.maintenance-handoff` v1 outbound; `org.oscar.service-receipt` v1 inbound):

| Transport Mode | Network Requirement | Outbound (OSCAR -> NMT) | Inbound (NMT -> OSCAR) | Primary Use Case |
| :--- | :--- | :--- | :--- | :--- |
| **1. Optical QR Transfer** | **100% Air-Gapped** (zero network, zero USB) | `OSCAR-MH:1:` multi-frame QR (`1..32` frames) scanned via NMT phone/tablet camera or PNG | `OSCAR-SR:1:` multi-frame QR scanned or uploaded in OSCAR `/health` | Strict air-gapped sites and LMP field visits |
| **2. Signed File Export / Import** | Sneakernet / controlled file transfer | `.oscar-handoff.json` (Ed25519 signed) or flat `.csv` spreadsheet export | `.oscar-service-receipt.json` upload in `/health` | Offline portals without barcode cameras or spreadsheet triage |
| **3. Authenticated REST API** | Site LAN, VPN, or Zero-Trust Federation | `GET /sensorhub/oscar/diagnostics/handoff/package` | `POST /sensorhub/oscar/diagnostics/handoff/import-receipt` | Automated NMT polling and programmatic work-order closure |

### End-to-End Closed-Loop Sequence

```mermaid
sequenceDiagram
    autonumber
    participant OSCAR as "OSCAR 4.5.21 CAS (/health)"
    participant CAS as "CAS Operator / Supervisor"
    participant LMP as "LMP Field Technician"
    participant NMT as "External NMT / CMMS"

    Note over OSCAR,NMT: One-Time Commissioning: Pin Site Ed25519 Public Key (GET /handoff/public-key?format=pem)
    OSCAR->>OSCAR: Predictive Subsystem Health detects DIAG-* issue (e.g. Lane 7 DIAG-GAMMA-DIURNAL)
    CAS->>OSCAR: Filter / select issues -> Export Maintenance Handoff (QR, JSON, CSV, or REST)
    OSCAR->>OSCAR: Serialize compact UTF-8 JSON -> Sign with Site Ed25519 key -> Zlib + Base45 -> OSCAR-MH:1:
    alt Air-Gapped Optical QR or File Handoff
        OSCAR-->>LMP: Display OSCAR-MH:1: QR frames (or save .oscar-handoff.json / .csv)
        LMP->>NMT: Scan QR frames (any order) or upload signed JSON
    else Connected LAN / Federated Pull
        NMT->>OSCAR: GET /sensorhub/oscar/diagnostics/handoff/package?format=json
        OSCAR-->>NMT: Signed org.oscar.maintenance-handoff v1 envelope
    end
    NMT->>NMT: Reassemble frames -> Check SHA-256 + Ed25519 against pinned site key -> Check sandboxMode == false
    NMT->>LMP: Open / update work order (WO-2026-0411) with DTC, observed metrics & field checks
    LMP->>LMP: Perform physical inspection / calibration / repair on Lane 7
    LMP->>NMT: Log workPerformed, partsReplaced, serviceCategory & resolutionAction (RESOLVE)
    NMT->>NMT: Build org.oscar.service-receipt v1 (unique receiptId) -> Encode OSCAR-SR:1: QR or JSON
    alt Air-Gapped Optical QR or File Return
        NMT-->>CAS: Display OSCAR-SR:1: QR frames (or export receipt JSON)
        CAS->>OSCAR: Import Service Receipt in /health -> Dry-Run Preview -> Apply
    else Connected REST Push
        NMT->>OSCAR: POST /sensorhub/oscar/diagnostics/handoff/import-receipt (?dryRun=true then apply)
    end
    OSCAR->>OSCAR: Verify receiptId idempotency -> Transition indicator (RESOLVE) + record Service Annotation
    OSCAR-->>CAS: Updated indicator state & post-service evaluation cutoff anchored
```

---

## 2. REST API Specification

All diagnostics and handoff endpoints are served beneath `/sensorhub/oscar/diagnostics/` over HTTPS and return `Cache-Control: no-store` and `X-Content-Type-Options: nosniff`.

**Authentication:** Supply an authenticated OSCAR session cookie or HTTP Basic credentials (replace `https://oscar.site.local` with your site hostname):

```bash
OSCAR_URL="https://oscar.site.local"
```

### 2.1 `GET /sensorhub/oscar/diagnostics/handoff/public-key`

Retrieves the deployment's persistent **Ed25519 site handoff signing public key** so NMT can pin the site's identity during commissioning or key audit.

- **RBAC:** Any authenticated OSCAR user (`Viewer`, `Operator`, `Administrator`).
- **Query Parameters:**
  - `format=json` *(default)* — Returns key metadata, raw base64url key, SPKI SHA-256 fingerprint, `keyId`, and SPKI PEM.
  - `format=pem` — Returns `application/x-pem-file` containing the standard 44-byte X.509 SPKI PEM (`-----BEGIN PUBLIC KEY-----`).

#### Example: Fetch JSON Metadata

```bash
curl -sS -u "operator:<password>" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/handoff/public-key"
```

```json
{
  "algorithm": "Ed25519",
  "keyId": "9f4b2c10e7d8a341",
  "keyFingerprintSha256": "9f4b2c10e7d8a341b6c5e4d3a2f10987654321fedcba0987654321abcdef1234",
  "publicKeyB64": "MCowBQYDK2VwAyEAexample32ByteRawEd25519Key0",
  "publicKeyPem": "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEA...\n-----END PUBLIC KEY-----\n",
  "deploymentName": "OSCAR 4.5.21",
  "oscarVersion": "4.2.0"
}
```

#### Example: Download SPKI PEM for Key Pinning

```bash
curl -sS -u "operator:<password>" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/handoff/public-key?format=pem" \
  -o site-handoff-pubkey.pem
```

---

### 2.2 `GET /sensorhub/oscar/diagnostics/handoff/package`

Builds, signs (Ed25519), and returns a scoped **Maintenance Handoff** package in JSON, CSV, or multi-frame QR transport format.

- **RBAC:** Any authenticated interactive OSCAR user (`Viewer`, `Operator`, `Administrator`), filtered automatically by the user's `allowedViews` when applicable.
- **Query Parameters:**

| Parameter | Default | Description |
| :--- | :--- | :--- |
| `format` | `json` | Output format: `json` (signed envelope with human-readable `payload` mirror), `qr` (JSON wrapper containing `OSCAR-MH:1:` Alphanumeric QR frames & compact signed envelope), or `csv` (flat RFC 4180 CSV summary table for spreadsheet triage). |
| `statuses` | `ACTIVE,DEFERRED_MAINTENANCE` | Comma-separated indicator states to include (`ACTIVE`, `DEFERRED_MAINTENANCE`, `SNOOZED`, `DISMISSED_AT_BASELINE`, `RESOLVED`). |
| `indicatorIds` | *(all matching)* | Optional comma-separated list of specific `indicatorId` values selected by the operator. |
| `view` | *(unscoped)* | Optional Operational View key (e.g., `north-gate`) to restrict the handoff to assigned lanes. Fails closed on unknown views. |
| `includeHistory` | `true` | Include `recentServiceHistory[]` (recent maintenance annotations for targets in scope) when `true`; pass `false` to shrink QR frame count on large sites. |
| `download` | `false` | When `true`, adds `Content-Disposition: attachment` with a timestamped filename (`.oscar-handoff.json` or `.csv`). |

#### Example: Pull Signed JSON Handoff Package

```bash
curl -sS -u "operator:<password>" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/handoff/package?format=json&statuses=ACTIVE,DEFERRED_MAINTENANCE&includeHistory=true"
```

```json
{
  "schema": "org.oscar.maintenance-handoff",
  "version": 1,
  "payloadEncoding": "utf8-json-base64url",
  "payloadB64": "eyJzY2hlbWEiOiJvcmcub3NjYXIubWFpbnRlbmFuY2UtaGFuZG9mZiIsInZlcnNpb24iOjEsLi4ufQ",
  "payloadSha256": "4f8d2a91c0b7e6543210fedcba9876543210abcdef0123456789abcdef012345",
  "signature": {
    "algorithm": "Ed25519",
    "keyId": "9f4b2c10e7d8a341",
    "keyFingerprintSha256": "9f4b2c10e7d8a341b6c5e4d3a2f10987654321fedcba0987654321abcdef1234",
    "publicKeyB64": "a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6q7r8s9t0u1v",
    "signatureB64": "z9y8x7w6v5u4t3s2r1q0p9o8n7m6l5k4j3i2h1g0f9e8d7c6b5a4z3y2x1w0v9u8t7s6r5q4p3o2n1m0l9k8j7"
  },
  "payload": {
    "schema": "org.oscar.maintenance-handoff",
    "version": 1,
    "handoffId": "mh-20261204-8b2f1c0e",
    "generatedAt": "2026-12-04T16:10:00Z",
    "site": {
      "deploymentName": "OSCAR 4.5.21",
      "oscarVersion": "4.2.0",
      "nodeId": "portal-node-01",
      "totalLanes": 8,
      "onlineLanes": 7,
      "degradedLanes": 1
    },
    "scope": {
      "statuses": ["ACTIVE", "DEFERRED_MAINTENANCE"],
      "operationalView": null,
      "filteredIndicatorIds": null
    },
    "summary": {
      "totalIssues": 1,
      "critical": 0,
      "maintenance": 1,
      "advisory": 0,
      "targetsNeedingService": 1
    },
    "issues": [
      {
        "indicatorId": "8f74d3d2-4a2b-4c6e-9c1d-123456789abc",
        "targetUid": "urn:osh:system:lane:lane-07",
        "targetLabel": "Lane 7",
        "domain": "SENSORS",
        "subsystemType": "GAMMA",
        "equipmentFamily": "RAPISCAN_RPM",
        "dtcCode": "DIAG-GAMMA-DIURNAL",
        "ruleId": "oscar.builtin.gamma.diurnal-oscillation",
        "ruleVersion": "4.1.1",
        "severity": "MAINTENANCE",
        "state": "ACTIVE",
        "observedText": "Gamma background diurnal amplitude is 34% of mean (3.4x site median) over 6 of the last 7 days, peaking 15:00-17:00 UTC.",
        "operatorImpact": "Detector sensitivity varies with afternoon temperature; screening remains active unless a Gamma High fault occurs.",
        "metrics": {
          "amplitudePct": 34.0,
          "peerRatio": 3.4,
          "flaggedDays": 6,
          "windowDays": 7
        },
        "possibleCauses": [
          "Possible photomultiplier tube (PMT) high-voltage thermal gain sensitivity",
          "Possible cabinet thermal insulation or ventilation degradation"
        ],
        "recommendedChecks": [
          "Perform an external visual check of cabinet sun-shielding, ventilation openings, and door seals.",
          "Coordinate with qualified maintenance personnel to evaluate detector gain stability."
        ],
        "firstSeenAt": "2026-11-28T09:14:22Z",
        "lastSeenAt": "2026-12-04T15:41:08Z",
        "occurrenceCount": 6,
        "ack": {
          "action": null,
          "byUser": null,
          "at": null,
          "until": null,
          "note": null,
          "baselineRate": null,
          "rearmCount": 0
        }
      }
    ],
    "recentServiceHistory": [
      {
        "annotationId": "2e91c4a0-1122-4334-8556-abcdef123456",
        "scopeType": "LANE",
        "targetUid": "urn:osh:system:lane:lane-02",
        "targetLabel": "Lane 2",
        "serviceTimeUtc": "2026-12-02T14:00:00Z",
        "category": "CLEANING_ALIGNMENT",
        "summary": "Cleaned Lane 2 camera housing and verified OCR focus.",
        "author": "supervisor",
        "linkedIndicatorIds": ["6c10e1b2-9988-4776-a554-987654321def"]
      }
    ],
    "sandboxMode": false
  }
}
```

#### Example: Pull QR Wire Frames (`format=qr`) & Flat CSV (`format=csv`)

```bash
# Multi-frame OSCAR-MH:1: QR wire payload (omits duplicate payload mirror to minimize frame count)
curl -sS -u "operator:<password>" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/handoff/package?format=qr&includeHistory=false"

# Download flat CSV for spreadsheet handoff
curl -sS -u "operator:<password>" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/handoff/package?format=csv&download=true" \
  -o oscar-maintenance-handoff.csv
```

Sample `format=qr` response:

```json
{
  "schema": "org.oscar.maintenance-handoff",
  "version": 1,
  "handoffId": "mh-20261204-8b2f1c0e",
  "msgId": "A4F19C02",
  "frameCount": 2,
  "qrFrames": [
    "OSCAR-MH:1:1/2/A4F19C02:6BF+8$...",
    "OSCAR-MH:1:2/2/A4F19C02:K92%L..."
  ],
  "qrTransport": "OSCAR-MH:1:1/2/A4F19C02:6BF+8$...\nOSCAR-MH:1:2/2/A4F19C02:K92%L..."
}
```

---

### 2.3 `POST /sensorhub/oscar/diagnostics/handoff/import-receipt`

Imports an NMT **Closed-Loop Service Receipt** (`org.oscar.service-receipt` v1) to update matched OSCAR diagnostic indicators and record Before/After Service Annotations.

- **RBAC:** **Operator or Administrator only** (`Viewer` receives `HTTP 403 Forbidden`).
- **Query Parameter:** `?dryRun=true` previews matched indicators, planned state transitions, and any unmatched entries **without** mutating indicator state, writing annotations, or recording `receiptId`.
- **Accepted Request Body Formats (all 4 supported):**
  1. **Wrapped Receipt JSON:** `{ "receipt": { ... }, "dryRun": true }`
  2. **QR Frames Array:** `{ "qrFrames": ["OSCAR-SR:1:1/1/..."], "dryRun": false }`
  3. **QR Multi-Line Transport String:** `{ "qrTransport": "OSCAR-SR:1:1/2/...\nOSCAR-SR:1:2/2/...", "dryRun": false }`
  4. **Raw `org.oscar.service-receipt` JSON:** Send the receipt object directly as the HTTP body with optional `?dryRun=true|false` query parameter.

#### Example: Dry-Run Preview Then Apply

```bash
# 1. Dry-run preview (zero state mutation)
curl -sS -X POST -u "operator:<password>" \
  -H "Content-Type: application/json" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/handoff/import-receipt" \
  -d '{
    "dryRun": true,
    "receipt": {
      "schema": "org.oscar.service-receipt",
      "version": 1,
      "receiptId": "rcpt-20261204-wo-0411",
      "sourceSystem": "NMT-Regional",
      "handoffId": "mh-20261204-8b2f1c0e",
      "completedAt": "2026-12-04T19:15:00Z",
      "technician": "LMP-Tech-04",
      "entries": [
        {
          "indicatorId": "8f74d3d2-4a2b-4c6e-9c1d-123456789abc",
          "targetUid": "urn:osh:system:lane:lane-07",
          "targetLabel": "Lane 7",
          "dtcCode": "DIAG-GAMMA-DIURNAL",
          "externalTicketId": "WO-2026-0411",
          "serviceCategory": "CALIBRATION",
          "workPerformed": "Cleared cabinet ventilation louvers and verified detector gain alignment across g1-g4.",
          "partsReplaced": ["Cabinet intake filter"],
          "resolutionAction": "RESOLVE",
          "serviceTimestamp": "2026-12-04T19:00:00Z"
        }
      ]
    }
  }'

# 2. Apply via raw receipt JSON (or QR frames payload)
curl -sS -X POST -u "operator:<password>" \
  -H "Content-Type: application/json" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/handoff/import-receipt?dryRun=false" \
  --data @service-receipt.json
```

Sample apply response:

```json
{
  "receiptId": "rcpt-20261204-wo-0411",
  "sourceSystem": "NMT-Regional",
  "handoffId": "mh-20261204-8b2f1c0e",
  "dryRun": false,
  "duplicate": false,
  "appliedCount": 1,
  "unmatchedCount": 0,
  "results": [
    {
      "entryIndex": 0,
      "status": "APPLIED",
      "matchedBy": "indicatorId",
      "indicatorId": "8f74d3d2-4a2b-4c6e-9c1d-123456789abc",
      "targetUid": "urn:osh:system:lane:lane-07",
      "targetLabel": "Lane 7",
      "dtcCode": "DIAG-GAMMA-DIURNAL",
      "previousState": "ACTIVE",
      "newState": "RESOLVED",
      "resolutionAction": "RESOLVE",
      "serviceCategory": "CALIBRATION",
      "annotationId": "7d12f0ab-3456-4789-9abc-def012345678"
    }
  ]
}
```

> **Idempotency:** Submitting an already-applied `receiptId` again returns `HTTP 200` with `"duplicate": true` and performs **zero** duplicate annotations or indicator mutations.

---

### 2.4 Companion Existing Diagnostics Endpoints

NMT integrators operating on a connected LAN can also inspect full live diagnostics or log standalone annotations using existing `/sensorhub/oscar/diagnostics/*` endpoints:

| Endpoint | Method | Role | Purpose |
| :--- | :--- | :--- | :--- |
| `/sensorhub/oscar/diagnostics/subsystems` | `GET` | Any OSCAR user | Full Predictive Subsystem Health snapshot (`?domain=ALL\|SENSORS\|NETWORK\|HOST`, `?view=`, `?includeDismissed=true\|false`, `?windowDays=30`). |
| `/sensorhub/oscar/diagnostics/rules` | `GET` | Any OSCAR user | Lists all active Layer 1 rules (`oscar.builtin.*`), priorities, enabled state, and clamped thresholds. |
| `/sensorhub/oscar/diagnostics/service-annotations` | `POST` | Operator / Admin | Logs a standalone Before/After maintenance annotation (`scopeType`, `targetUid`, `targetLabel`, `category`, `summary`, optional `linkedIndicatorIds`). |
| `/sensorhub/oscar/diagnostics/subsystems/acknowledge-batch` | `POST` | Operator / Admin | Atomically applies a shared acknowledgement action across up to `100` `indicatorIds` with grouped per-target service annotations. |

```bash
# Query current Predictive Subsystem Health indicators
curl -sS -u "operator:<password>" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/subsystems?domain=ALL&windowDays=30"

# Log a standalone Before/After service annotation
curl -sS -X POST -u "operator:<password>" \
  -H "Content-Type: application/json" \
  "${OSCAR_URL}/sensorhub/oscar/diagnostics/service-annotations" \
  -d '{
    "scopeType": "LANE",
    "targetUid": "urn:osh:system:lane:lane-04",
    "targetLabel": "Lane 4",
    "category": "CLEANING_ALIGNMENT",
    "summary": "Cleaned Lane 4 camera dome and realigned optical mount (WO-2026-0418)."
  }'
```

---

## 3. QR Wire Protocol Specification (`OSCAR-MH:1:` & `OSCAR-SR:1:`)

Both outbound Maintenance Handoffs (`OSCAR-MH:1:`) and inbound Service Receipts (`OSCAR-SR:1:`) share a strict **100% QR Alphanumeric Mode** framing grammar (`0-9`, `A-Z`, space, `$`, `%`, `*`, `+`, `-`, `.`, `/`, `:`). Staying strictly inside QR Alphanumeric Mode packs `5.5 bits/character` (~31% smaller QR matrices than binary/UTF-8 mode), making multi-frame codes fast and reliable to scan on ruggedized field tablets in bright outdoor lanes.

### 3.1 Frame Grammar

- **Outbound (OSCAR -> NMT):** `OSCAR-MH:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>`
- **Inbound (NMT -> OSCAR):** `OSCAR-SR:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>`

| Field | Normative Constraint |
| :--- | :--- |
| Prefix | Exact literal `OSCAR-MH:1:` (handoff) or `OSCAR-SR:1:` (receipt). |
| `<PART>` | 1-based decimal integer with no leading zeros: `1 <= PART <= TOTAL`. |
| `<TOTAL>` | Decimal integer with no leading zeros: `1 <= TOTAL <= 32`. |
| `<MSG_ID>` | Exact 8 uppercase hexadecimal characters (`^[0-9A-F]{8}$`): first 8 uppercase hex chars of `SHA-256(compressedBytes)`. |
| `<BASE45_CHUNK>` | `1..900` characters strictly from the RFC 9285 Base45 alphabet (`0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:`). |

> [!IMPORTANT]
> **Two critical parser pitfalls to avoid:**
> 1. **Colons inside `<BASE45_CHUNK>`:** `:` is symbol `44` in the RFC 9285 Base45 alphabet. **Never** parse frames with a naive `split(":")` assuming 4 segments — split strictly after the header's third colon (immediately following `<MSG_ID>`).
> 2. **Spaces at chunk edges:** ASCII space (`0x20`) is symbol `36` in RFC 9285 Base45. **Never** call `.trim()` on `<BASE45_CHUNK>` or individual QR lines — strip only `\r` and `\n` line endings!

### 3.2 Encoding Pipeline

1. Serialize the payload to compact UTF-8 JSON (no whitespace indentation). For outbound `OSCAR-MH:1:` QR frames, OSCAR omits the redundant human-readable `payload` mirror from the outer envelope (retaining `schema`, `version`, `payloadEncoding`, `payloadB64`, `payloadSha256`, and `signature`) to cut QR frame count roughly in half.
2. Enforce `utf8Bytes.length <= 262,144` bytes (`256 KiB`).
3. Compress with **RFC 1950 zlib** (DEFLATE with 2-byte zlib header and Adler-32 trailer). Enforce `compressedBytes.length <= 32,768` bytes (`32 KiB`).
4. Compute `MSG_ID = hex(SHA-256(compressedBytes))[0..8].toUpperCase()`.
5. Encode `compressedBytes` with **RFC 9285 Base45**.
6. Partition into chunks of `<= 900` characters (`TOTAL <= 32`) and emit `<PREFIX><PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>`.

### 3.3 Multi-Frame Collector State Machine & Safety Bounds

Receivers MUST implement a stateful collector enforcing:

1. **Out-of-order acceptance:** Frames `1..TOTAL` may arrive in any order (for example `3/4`, `1/4`, `4/4`, `2/4`).
2. **Prefix & message-identity locking:** The first valid frame locks `prefix`, `TOTAL`, and `MSG_ID`. Any subsequent frame with a different prefix, `TOTAL`, or `MSG_ID` MUST be rejected (or routed to a fresh collector after resetting).
3. **Duplicate idempotency & conflict rejection:** Scanning the same `<PART>` twice with identical `<BASE45_CHUNK>` is a safe no-op; scanning the same `<PART>` with different `<BASE45_CHUNK>` MUST fail immediately.
4. **Reassembly & integrity checks:** Once all `1..TOTAL` parts are present:
   - Concatenate parts `1..TOTAL` in ascending part order.
   - Decode RFC 9285 Base45, rejecting invalid characters, `length % 3 === 1`, uint16/uint8 overflows, or decoded size `> 32,768` bytes.
   - Compute `SHA-256(compressedBytes)` and constant-time verify its first 8 uppercase hex chars equal `<MSG_ID>`.
   - Stream-decompress RFC 1950 zlib with a **hard `262,144`-byte (`256 KiB`) output ceiling**, aborting immediately on overflow to neutralize zip bombs before full allocation.
   - Decode strictly as UTF-8 and parse JSON.

---

## 4. Ed25519 Envelope Verification & Site Key Pinning

Every outbound Maintenance Handoff (`org.oscar.maintenance-handoff` v1) — whether delivered via QR, JSON file download, or REST API — is wrapped in an Ed25519 cryptographic envelope:

```json
{
  "schema": "org.oscar.maintenance-handoff",
  "version": 1,
  "payloadEncoding": "utf8-json-base64url",
  "payloadB64": "<unpadded RFC 4648 base64url of compact UTF-8 JSON payload>",
  "payloadSha256": "<lowercase 64-hex SHA-256 of decoded payloadB64>",
  "signature": {
    "algorithm": "Ed25519",
    "keyId": "<lowercase hex prefix of keyFingerprintSha256>",
    "keyFingerprintSha256": "<lowercase 64-hex SHA-256 of 44-byte X.509 SPKI DER>",
    "publicKeyB64": "<unpadded RFC 4648 base64url of 32-byte raw Ed25519 public key>",
    "signatureB64": "<unpadded RFC 4648 base64url of 64-byte raw Ed25519 signature>"
  }
}
```

### 4.1 Mandatory 6-Step Verification Algorithm

Receivers MUST execute all six steps in order and **always parse the verified bytes decoded from `payloadB64`** (never trust any unverified human-readable `payload` mirror field):

1. **Base64url decode `payloadB64`:** Strictly decode unpadded RFC 4648 base64url -> `payloadBytes` (`<= 262,144` bytes).
2. **Constant-time payload digest check:** Verify `sha256Hex(payloadBytes) === payloadSha256` (lowercase 64-hex, constant-time compare).
3. **SPKI fingerprint & `keyId` binding:** Decode 32-byte raw public key from `signature.publicKeyB64`, prepend the 12-byte RFC 8410 Ed25519 X.509 SPKI DER header `302a300506032b6570032100` (44 bytes total), and constant-time verify `sha256Hex(spkiDer) === signature.keyFingerprintSha256` AND `signature.keyFingerprintSha256.startsWith(signature.keyId)`.
4. **Site public key pinning check (origin authenticity):** If the NMT deployment has pinned trusted public key(s) for this site (SPKI PEM, raw `publicKeyB64`, or `keyFingerprintSha256`), require a constant-time match against at least one trusted pin — otherwise **fail closed**.
5. **Ed25519 signature check:** Verify `Ed25519.verify(publicKey, payloadBytes, base64urlDecode(signature.signatureB64)) === true`.
6. **Payload schema validation:** Strictly decode `payloadBytes` as UTF-8, parse JSON, and verify `payload.schema === "org.oscar.maintenance-handoff"` and `payload.version === 1`.

### 4.2 Site Key Commissioning: Pinning vs. TOFU

- **Recommended Production Model (Out-of-Band Pinning):** During site commissioning, export the site's SPKI PEM via `GET /sensorhub/oscar/diagnostics/handoff/public-key?format=pem` (or record its 64-hex `keyFingerprintSha256` on the site handover record) and store it in NMT's site registry. Pass `trustedPublicKeys` on every verification call.
- **Trust-on-First-Use (TOFU) for Air-Gapped Field Onboarding:** On the first verified handoff from a newly commissioned site, an NMT administrator can verify `keyFingerprintSha256` verbally or against the site's `/health` Handoff modal, then pin that key for all future handoffs. Unpinned verification proves *tamper-free internal integrity* only; pinning proves *authentic site origin*.

---

## 5. Payload Schemas, Categories & Resolution Actions

Complete Draft 2020-12 JSON Schemas live in:
- [`tools/nmt-handoff-sdk/schemas/maintenance-handoff-v1.schema.json`](../tools/nmt-handoff-sdk/schemas/maintenance-handoff-v1.schema.json)
- [`tools/nmt-handoff-sdk/schemas/service-receipt-v1.schema.json`](../tools/nmt-handoff-sdk/schemas/service-receipt-v1.schema.json)

### 5.1 Canonical `serviceCategory` Values & Friendly Aliases

| Canonical `serviceCategory` | Meaning | Accepted Friendly Aliases |
| :--- | :--- | :--- |
| `HARDWARE_REPLACE` | Component, detector, PMT, battery, cable, camera, or drive replacement | `HARDWARE`, `REPLACE`, `REPLACEMENT`, `PARTS_REPLACEMENT`, `PARTS_REPLACED`, `COMPONENT_REPLACE` |
| `CALIBRATION` | Gain alignment, threshold/discriminator calibration, energy/K-40 check | `CAL`, `RECALIBRATION`, `GAIN_ALIGNMENT`, `DETECTOR_CALIBRATION` |
| `CLEANING_ALIGNMENT` | Lens/dome cleaning, louver/filter cleaning, photo-beam or camera alignment | `CLEANING`, `ALIGNMENT`, `OPTICS_CLEANING`, `SENSOR_ALIGNMENT`, `CLEAN_AND_ALIGN` |
| `NETWORK_FIX` | Ethernet switch, fiber uplink, PoE port, NTP, SMB, or Zero-Trust tunnel fix | `NETWORK`, `NETWORKING`, `CABLING`, `SWITCH_FIX`, `COMMS_FIX` |
| `FIRMWARE_UPDATE` | Controller setup restoration, firmware update, OS/TLS cert renewal | `FIRMWARE`, `SOFTWARE_UPDATE`, `PATCH`, `CONFIG_UPDATE` |
| `OTHER` | Inspection, non-hardware operational finding, or general triage | `GENERAL`, `INSPECTION`, `TRIAGE`, `MONITORING` |

### 5.2 Allowed `resolutionAction` Values & OSCAR State Transitions

| `resolutionAction` | Effect in OSCAR | Smart Re-Arming Behavior |
| :--- | :--- | :--- |
| `RESOLVE` | Marks indicator `RESOLVED` and records a Before/After Service Annotation. | Anchors future evaluation strictly to data recorded **after** `resolvedAt`; old pre-repair history never re-triggers the alert. Re-arms only if new post-repair data crosses thresholds again. |
| `DEFER_FOR_MAINTENANCE` | Sets state to `DEFERRED_MAINTENANCE` (hidden from `/` Dashboard exception strip, remains visibly tracked on `/health`). | Re-arms immediately to `ACTIVE` if severity escalates (e.g. `MAINTENANCE -> CRITICAL`) or observed rate doubles (`>= 2.0x`). Ideal when LMP diagnosed the issue and parts are on order. |
| `SNOOZE_24H` / `SNOOZE_7D` / `SNOOZE_30D` | Sets state to `SNOOZED` for the requested duration. | Re-arms automatically when the timer expires, or earlier on severity escalation / `>= 2.0x` rate doubling. |
| `DISMISS_AT_BASELINE` | Sets state to `DISMISSED_AT_BASELINE` acknowledging a known non-actionable local baseline (e.g., adjacent NII traffic). | Re-arms immediately on severity escalation or `>= 2.0x` rate doubling. |
| `ANNOTATION_ONLY` | Logs the Service Annotation on the target timeline **without** altering indicator state. | N/A — indicator retains its current state. |

### 5.3 Receipt Entry Matching Order

For each item in `entries[]`, OSCAR resolves the target indicator using:
1. **Exact `indicatorId`** *(preferred — copy directly from the handoff issue)*;
2. **Fallback `(targetUid` or `targetLabel)` + `dtcCode`** when `indicatorId` was not preserved by a legacy ticketing tool;
3. For `ANNOTATION_ONLY`, `targetUid` or `targetLabel` alone is sufficient to record a timeline service marker.

---

## 6. Complete 20-Code `DIAG-*` -> NMT Work-Order Mapping Table

All 20 built-in OSCAR Predictive Subsystem Health Diagnostic Trouble Codes (`oscar.builtin.*`), their default/escalated severities, recommended NMT `serviceCategory`, and safety-first LMP field checks:

| # | `dtcCode` | Domain / Subsystem | Default / Escalated Severity | Recommended `serviceCategory` | Typical LMP Field Check |
| ---: | :--- | :--- | :--- | :--- | :--- |
| 1 | `DIAG-GAMMA-DIURNAL` | `SENSORS` / `GAMMA` | `MAINTENANCE` | `CALIBRATION` | Inspect cabinet sun-shielding, ventilation louvers, and door seals; evaluate PMT HV thermal gain tracking and alignment with qualified maintenance. |
| 2 | `DIAG-GAMMA-SEASONAL` | `SENSORS` / `GAMMA` | `ADVISORY` / `MAINTENANCE` | `CALIBRATION` | Review multi-year quiet pre-dawn vs. afternoon peak seasonal chart and YoY within-hour Fano trend; inspect enclosure thermal insulation/HVAC, optical coupling, and schedule PMT/HV aging calibration check. |
| 3 | `DIAG-GAMMA-DRIFT` | `SENSORS` / `GAMMA` | `ADVISORY` / `MAINTENANCE` | `CALIBRATION` | Review whether drift followed cabinet access (`postTamper`); verify nearby shielded cargo/relocations and schedule detector gain/baseline calibration check. |
| 4 | `DIAG-GAMMA-ALIGNMENT` | `SENSORS` / `GAMMA` | `MAINTENANCE` | `CALIBRATION` | Compare diverging single gamma channel (`g1..g4`) or Master vs. Slave pillar against peers; check for external shielding obstruction and schedule channel alignment. |
| 5 | `DIAG-GAMMA-HV-SHORT` | `SENSORS` / `GAMMA` | `MAINTENANCE` / `CRITICAL` | `HARDWARE_REPLACE` | Inspect exterior enclosure seals for moisture ingress; escalate immediately to qualified technician for HV supply, cabling, or PMT/preamp replacement. |
| 6 | `DIAG-GAMMA-SUPPRESSION` | `SENSORS` / `GAMMA` | `ADVISORY` | `OTHER` | Check lane traffic flow for vehicles queueing near the portal during background updates (`Hold-In` suppression); verify occupancy sensor clearance zone. |
| 7 | `DIAG-GAMMA-HIGH-REPEAT` | `SENSORS` / `GAMMA` | `ADVISORY` | `OTHER` | Correlate clustered 8-hour UTC fault windows with adjacent cargo X-ray/NII operating schedules or nearby moving medical/industrial sources. |
| 8 | `DIAG-NEUTRON-CORONA` | `SENSORS` / `NEUTRON` | `MAINTENANCE` | `HARDWARE_REPLACE` | Inspect enclosure gaskets, desiccant packs, and heater strips for early-morning condensation; schedule He-3 HV connector/insulator and preamp inspection. |
| 9 | `DIAG-NEUTRON-DRIFT` | `SENSORS` / `NEUTRON` | `ADVISORY` / `MAINTENANCE` | `CALIBRATION` | Verify ambient neutron background stability and moderator/channel health; schedule neutron discriminator/HV verification if sustained or Fano abnormal. |
| 10 | `DIAG-RF-GAMMA-NEUTRON` | `SENSORS` / `NEUTRON` | `MAINTENANCE` | `HARDWARE_REPLACE` | Inspect Master-pillar alarm strobe/relay wiring, RF shielding, and protective ground bonding causing simultaneous gamma-to-neutron crosstalk. |
| 11 | `DIAG-WEATHER-RAINFALL` | `SENSORS` / `GAMMA` | `ADVISORY` | `OTHER` | Benign meteorological radon-washout notice (auto-suppresses false gamma hardware alerts); no hardware dispatch required unless elevation fails to decay. |
| 12 | `DIAG-TAMPER-FLAP` | `SENSORS` / `TAMPER` | `ADVISORY` | `CLEANING_ALIGNMENT` | Inspect cabinet door latch alignment, plunger micro-switch tension, and tamper wiring for vibration-induced intermittent chatter. |
| 13 | `DIAG-POWER-LOSS-TAMPER` | `HOST` / `UPS` | `CRITICAL` | `HARDWARE_REPLACE` | Verify facility AC distribution breaker feeding portals and load-test internal 12V portal backup batteries (replace batteries surviving `< 120 min`). |
| 14 | `DIAG-OCC-SPEED-ANOMALY` | `SENSORS` / `OCCUPANCY` | `ADVISORY` / `MAINTENANCE` | `CLEANING_ALIGNMENT` | Clean and realign optical photo-beams / reflectors, verify inductive loop/speed sensor wiring, and review lane speed-control signage (`> 16 kph` modal speed). |
| 15 | `DIAG-CAM-OPTICS-OCR` | `SENSORS` / `CAMERA` | `MAINTENANCE` | `CLEANING_ALIGNMENT` | Clean camera dome/lens, verify nighttime IR illuminator power and camera aim/focus, and inspect PoE switch port, cabling, or WebRelay connectivity. |
| 16 | `DIAG-MOBILE-STAB-BATT` | `SENSORS` / `MOBILE` | `ADVISORY` / `MAINTENANCE` | `CALIBRATION` | Load-test/replace aging handheld/backpack battery pack, verify `K-40` gain stabilization & FWHM calibration, sync device RTC, and check GPS sky view. |
| 17 | `DIAG-NET-CORRELATED-DROP` | `NETWORK` / `NETWORK` | `MAINTENANCE` / `CRITICAL` | `NETWORK_FIX` | Inspect shared lane Ethernet switch, fiber uplink, host NIC link speed (`1000 Mbps` vs. `100 Mbps` downgrade), NTP server sync, Cargo SMB share, or tunnel link. |
| 18 | `DIAG-HOST-STORAGE-THERMAL` | `HOST` / `STORAGE` | `MAINTENANCE` / `CRITICAL` | `HARDWARE_REPLACE` | Inspect server fan/dust filters on thermal throttling, plan SSD/USB replacement on high SMART wear or media errors, verify USB backup, or run `oscar refresh-tls`. |
| 19 | `DIAG-UPS-POWER-QUALITY` | `HOST` / `UPS` | `MAINTENANCE` / `CRITICAL` | `HARDWARE_REPLACE` | Replace host UPS battery cartridge when `replaceBattery=true` or runtime decays `>= 30%`, and investigate recurring site utility brownouts/outages. |
| 20 | `DIAG-CONFIG-OR-REBOOT` | `SENSORS` / `CONTROLLER` | `ADVISORY` / `MAINTENANCE` | `FIRMWARE_UPDATE` | Audit controller `SG2` detector channel masks and setup parameters against site baseline, sync controller clock (`> 15 min` skew), and inspect power supply on isolated reboots. |

---

## 7. Security, Air-Gap, RBAC, Idempotency & Training Sandbox Rules

1. **Zero Outbound Dependencies:** OSCAR never phones home to NMT. Air-gapped sites exchange signed `OSCAR-MH:1:` and `OSCAR-SR:1:` QR frames optically with zero network cabling and zero USB sticks.
2. **RBAC Enforcement:**
   - Exporting a site's public key or Maintenance Handoff package (`GET /handoff/public-key`, `GET /handoff/package`) is available to authenticated OSCAR users and strictly respects `allowedViews` Operational View boundaries.
   - Importing a Service Receipt (`POST /handoff/import-receipt`) is strictly limited to **`Operator`** and **`Administrator`** accounts (`Viewer` is denied with `HTTP 403`).
3. **Zip-Bomb & Size Caps:** Both OSCAR and the reference SDKs enforce hard transport limits (`<= 32` QR frames, `<= 900` Base45 chars/frame, `<= 32,768` compressed bytes, `<= 262,144` decompressed bytes with streaming abort) and reject conflicting duplicate frames.
4. **Idempotent Receipt Application (`receiptId`):** NMT MUST assign a unique `receiptId` per generated receipt (e.g., `rcpt-<uuid>` or `nmt-wo-0411-rev1`). Re-scanning or re-posting the same `receiptId` is guaranteed idempotent. If additional follow-up work occurs later, generate a **new** `receiptId`.
5. **Mandatory Training Sandbox Quarantine (`sandboxMode: true`):**
   - Handoff packages generated inside an ephemeral **OSCAR Training Sandbox (`:8444`)** always set `"sandboxMode": true` inside the **signed** `payloadB64` (cannot be stripped without breaking the Ed25519 signature).
   - NMT production receivers MUST inspect `verified.payload.sandboxMode` and **reject or route to a non-operational training queue** so practice drills never dispatch live LMP crews!

### 7.1 Cross-Language Field Operations (Multilingual Operator <-> Technician Handoff)

Every Maintenance Handoff package and Service Receipt is engineered so a **CAS operator working in one language** (for example Greek, Spanish, or French) and a **field technician / LMP using NMT in a completely different language** (for example English, French, Spanish, or Greek) can collaborate without ever parsing or translating free-form English error prose:

- **Universal Language-Invariant Identifiers on Every Issue (`OSCAR -> NMT`):**
  - `dtcCode` (all 20 built-in `DIAG-*` codes, e.g., `DIAG-GAMMA-DIURNAL`, `DIAG-GAMMA-SEASONAL`, `DIAG-NEUTRON-CORONA`, `DIAG-HOST-STORAGE-THERMAL`),
  - `ruleId` + `ruleVersion` (e.g., `oscar.builtin.gamma.diurnal-oscillation` @ `4.1.0`, stable even for custom `ServiceLoader` rules),
  - Canonical enum fields: `domain`, `subsystemType`, `equipmentFamily`, `severity`, `state`, and `ack.action`,
  - Language-neutral **structured `metrics`** (raw typed numeric measurements and explicit boolean trigger flags such as `thermalThrottle: true`, `thermalThrottleHours24h: 10`, `maxSwingPct: 24.3`).
- **Bundled 4-Language NMT Localization Catalog (`schemas/dtc-catalog-i18n.v1.json`):**
  - [`tools/nmt-handoff-sdk/schemas/dtc-catalog-i18n.v1.json`](../tools/nmt-handoff-sdk/schemas/dtc-catalog-i18n.v1.json) ships ready-to-use `en`, `es`, `fr`, and `el` translations for all **20 `DIAG-*` titles & rule summaries** plus all `severities`, `indicatorStates`, `serviceCategories`, and `resolutionActions`. NMT receivers should key their UI display on `dtcCode` + `metrics` (using `observedText` / `recommendedChecks` strictly as an English fallback for unknown third-party custom rules).
- **Universal Codes on Closed-Loop Receipts (`NMT -> OSCAR`):**
  - Returning receipts carry language-invariant `dtcCode`, `indicatorId` / `targetUid`, canonical `serviceCategory` (`HARDWARE_REPLACE`, `CALIBRATION`, `CLEANING_ALIGNMENT`, `NETWORK_FIX`, `FIRMWARE_UPDATE`, `OTHER`), and `resolutionAction` (`RESOLVE`, `DEFER_FOR_MAINTENANCE`, `SNOOZE_*`, `ANNOTATION_ONLY`), so OSCAR renders every status transition and service category automatically in the CAS operator's active browser language (`en`, `es`, `fr`, or `el`) while preserving the technician's exact `workPerformed` note verbatim.

---

## 8. Drop-In Multi-Language SDK Quick Start (`tools/nmt-handoff-sdk/`)

Ready-to-use, zero-bloat reference SDKs implementing every byte of this specification are bundled directly in [`tools/nmt-handoff-sdk/`](../tools/nmt-handoff-sdk/README.md):

### TypeScript / Node.js 22+ (Zero External Dependencies)

```js
import fs from "node:fs";
import {
  decodeHandoffQrFrames,
  buildServiceReceipt,
  encodeServiceReceiptQrFrames,
} from "./tools/nmt-handoff-sdk/typescript/oscarHandoffReceiver.mjs";

const sitePubKeyPem = fs.readFileSync("site-handoff-pubkey.pem", "utf8");
const verified = decodeHandoffQrFrames(scannedFrames, {
  trustedPublicKeys: sitePubKeyPem,
});

if (verified.sandboxMode) {
  throw new Error("Quarantined: Training Sandbox handoff package.");
}

const receipt = buildServiceReceipt({
  sourceSystem: "NMT-Regional",
  handoffId: verified.payload.handoffId,
  technician: "LMP-Tech-04",
  entries: verified.payload.issues.map((issue) => ({
    indicatorId: issue.indicatorId,
    targetUid: issue.targetUid,
    targetLabel: issue.targetLabel,
    dtcCode: issue.dtcCode,
    externalTicketId: "WO-2026-0411",
    serviceCategory: "CALIBRATION",
    workPerformed: "Completed field inspection and detector alignment.",
    resolutionAction: "RESOLVE",
  })),
});

const returnQrFrames = encodeServiceReceiptQrFrames(receipt);
```

Run tests:

```bash
node tools/nmt-handoff-sdk/typescript/test_oscar_handoff_sdk.mjs
```

### Python 3.10+ (Stdlib + Optional `cryptography` for Ed25519)

```python
from pathlib import Path
import oscar_handoff_receiver as sdk

site_pem = Path("site-handoff-pubkey.pem").read_text(encoding="utf-8")
verified = sdk.decode_handoff_qr_frames(scanned_frames, trusted_public_keys=site_pem)
assert not verified["sandbox_mode"], "Quarantine Training Sandbox drills!"

receipt = sdk.build_service_receipt(
    source_system="NMT-Regional",
    handoff_id=verified["payload"]["handoffId"],
    technician="LMP-Tech-04",
    entries=[{
        "indicatorId": verified["payload"]["issues"][0]["indicatorId"],
        "serviceCategory": "CALIBRATION",
        "workPerformed": "Verified cabinet cooling and gamma detector gain.",
        "resolutionAction": "RESOLVE",
    }],
)
sr_qr_frames = sdk.encode_service_receipt_qr_frames(receipt)
```

Run tests:

```bash
python3 -m unittest discover -s tools/nmt-handoff-sdk/python -v
```

### C# / .NET 8 & .NET 9

Copy [`tools/nmt-handoff-sdk/csharp/OscarHandoffReceiver.cs`](../tools/nmt-handoff-sdk/csharp/OscarHandoffReceiver.cs) into your .NET project and follow [`tools/nmt-handoff-sdk/csharp/README.md`](../tools/nmt-handoff-sdk/csharp/README.md) for drop-in `NSec.Cryptography` and `BouncyCastle.Cryptography` `IEd25519Verifier` adapters.

---

## 9. Related Documentation

- [Pluggable Runtime Extensions Guide — Section 9: Predictive Maintenance Rules & Equipment Advisors (`/extensions?tab=diagnostics`)](PLUGGABLE_EXTENSIONS_GUIDE.md#9-predictive-maintenance-rules--equipment-advisors-diagnostics)
- [Status of Health & Predictive Subsystem Health Guide](STATUS_OF_HEALTH.md)
- [Predictive Subsystem Health Architecture Specification](PREDICTIVE_SUBSYSTEM_HEALTH_SPEC.md)
- [Subsystem Health Developer Guide (`ORNL/osh-oakridge-modules`)](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/SUBSYSTEM_HEALTH_DEVELOPER_GUIDE.md)
- [Guided Walkthrough & Hands-On Training Sandbox Guide](TRAINING_SANDBOX_GUIDE.md)
- [OSCAR 4.5.21 Release Notes & Upgrade Guide](RELEASE_NOTES_AND_UPGRADE_GUIDE.md)
