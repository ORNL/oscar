# OSCAR-MIKE phone detectors

An Android phone running OSCAR-MIKE reads a radiation detector (Kromek D3S, an STE or
Polimaster pager, or an RS-350), runs its own alarm and identification, and can push what it
sees to this node. Each phone is one lane: it moves on the map with its GPS position, shows its
counts and alarm state live, and each of its alarms becomes an event, with the gamma spectrum in
Event Details when the detector has one.

The phone dials the node over HTTPS; the node never dials the phone, so the phone can be on
cellular data or joined to an RS-350's own Wi-Fi. On the phone the link is off until it is set up
(Settings → Data and map → OSCAR server); with it off, nothing leaves the phone.

*(Not sure whether a detector belongs on a direct fixed/backpack driver, an OSCAR-MIKE phone lane, or offline `.n42`/`.xml` Secondary Inspection upload? See the 1-table [Detector Integration Decision Matrix](RADIATION_DETECTOR_DRIVER_GUIDE.md#1-detector-integration-decision-matrix).)*

## What the node needs

The standard `config.json` (`dist/config/standard/config.json`) has both additions phones need:

- the bucket `mobile` in the Bucket Storage Service's `initialBuckets` (phones upload there);
- the role `mobile-ingest` in the Users realm, allowed only `bucketservice[*]/create/mobile` and
  `bucketservice[*]/get/mobile`. The bucket service checks a request on a named bucket against
  that bucket's own permission, so this role reaches the `mobile` bucket and nothing else.

The `location` output that carries the phone's GPS track is already archived, so the storage
lists need nothing.

Upgraded nodes (`4.0.0+` -> `4.5.4+`) automatically register the `mobile` bucket on startup
(`OSCARServiceModule`) and seed the least-privilege `mobile-ingest` realm role (while denying
`operator` writes/deletes on `mobile`), so existing deployments do not need to edit `config.json`
by hand.

## A lane per phone

In the viewer's admin console (`/admin`, OSCAR 4.5 and later), **Mobile Detectors** → **Add Mobile
Detector**:

- **Name**: 12 characters or fewer, as for every lane. The console makes the lane's UniqueID from
  it ("Phone 1" becomes `phone-1`); that is the phone's lane key, the text for "Lane id on the
  server" in the phone's OSCAR settings. After you create the lane, the console says the key, and
  the table shows the upload path `/sensorhub/buckets/mobile/<key>`. A lane key is 1–64 letters,
  digits, `.`, `_` or `-`, starting with a letter or digit. The lane's system UID becomes
  `urn:osh:system:lane:<key>` and its phone driver `urn:osh:sensor:phone:<key>`.
- **Detector type**: **OSCAR-MIKE Phone**. There is no host or port.

Then **Pair Phone** (or **Edit**) on the new lane:

- **Pairing (`oscar_mob_*` Device Token — Recommended):** Immediately after creating an
  OSCAR-MIKE Phone lane, OSCAR opens the **Pair OSCAR-MIKE Phone** dialog. Generate a
  lane-bound, stateless **`oscar_mob_*`** Bearer token (with expiry selector and instant
  Enable/Disable/Revoke) and scan or paste the compact QR / JSON pairing payload
  (`{"v":1,"type":"oscar-mobile-pair","url":"...","lane":"...","token":"oscar_mob_...","spkiSha256":"..."}`)
  in OSCAR-MIKE. When accessed directly over a self-signed LAN gateway certificate, OSCAR
  automatically includes `spkiSha256` so the Android app verifies the exact gateway certificate
  without disabling TLS checks; when accessed through a CA-terminated Federation Hub, `spkiSha256`
  is omitted so Android uses the system CA trust store.
- **Fail-Closed Access Control:** Starting in **OSCAR 4.5.20**, phone lanes **fail closed**
  (HTTP `403 Forbidden`) whenever a lane has no matching active `oscar_mob_*` token and empty
  **Allowed Users**. The Admin table flags any unpaired phone lane with an
  **Unpaired — uploads blocked** badge until paired.

![Pair OSCAR-MIKE Phone QR Code and Lane-Bound oscar_mob_* Bearer Token Lifecycle](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/76-phone-qr-pairing-and-token-lifecycle.png)

![OSCAR-MIKE Phone Detector Provisioning in /admin and Live Telemetry Popup on /map](https://raw.githubusercontent.com/ORNL/osh-oakridge-modules/main/docs/oscar-operator-manual/images/72-oscar-mike-phone-admin-and-map.png)
- **Allowed Users (Optional Legacy Fallback):** Explicit local `mobile-ingest` usernames permitted
  to upload via HTTP Basic when not using a lane-bound `oscar_mob_*` token.
- **Silence Timeout (s):** how long without a live upload before the lane shows offline (30).
- **Automatic Web-ID** and **Web-ID DRF:** send each alarm spectrum to Web-ID. Off by default;
  the node needs internet access for it. External Web-ID transmission is controlled strictly by this
  lane setting (when off, client per-event Web-ID flags are ignored so air-gapped or restricted
  sites never initiate outbound Web-ID traffic; when on, the phone's `webId.drf` hint is used if
  the lane DRF is blank).

The lane needs no occupancy process and no cameras: the phone sends its alarms as finished events.

## Standardized device tokens (`oscar_mob_*`) & optional legacy Basic accounts

**Recommended (OSCAR 4.5.20+):** Use stateless, SHA-256-hashed, lane-bound **`oscar_mob_*`**
Bearer tokens managed in `/admin` → **Mobile Detectors** → **Pair Phone** or `/users` →
**Tokens** (right beside `oscar_fed_*` Federation tokens). Each token:
- Authorizes **only** `GET`/`POST` on `/sensorhub/buckets/mobile/<boundLaneKey>` (and its `/live`
  and `/event` subpaths); requests to any other lane, bucket, or `/sensorhub/api/*` return `403`.
- Is strictly stateless (never sets `OSCAR_SESSION` cookies, cannot sign in via `/login` or Basic,
  and is encrypted at rest in Android Keystore AES-256-GCM inside OSCAR-MIKE).
- Supports configurable expiry (`30`/`90`/`365` days or non-expiring), `lastUsedAt` visibility,
  temporary Disable/Enable, and one-click instant Revocation.

**Legacy fallback (`mobile-ingest` Basic account):** If an older phone client must use HTTP Basic,
create a dedicated **OSCAR-MIKE Phone Upload** (`mobile-ingest`) account on `/users` (no
operational views, no web sign-in invites, no self-service password change or Passkey enrollment)
and explicitly add its username to that lane's **Allowed Users**.

## Rate limits, N42 validation, quotas & raw-spool hygiene

OSCAR 4.5.20 enforces multi-layer abuse protection at every ingest boundary:
- **Edge body caps & rate limits:** Federation Hub Caddy (`@mobile_ingest`) caps request bodies at
  `18MB` and strips `Cookie` / `Set-Cookie` alongside `X-Authentik-*` / `X-Oscar-Tunnel-Secret` /
  `X-Hub-Internal-Secret`; OSCAR Gateway Nginx enforces a dedicated `/sensorhub/buckets/mobile/`
  `client_max_body_size 18m` and `limit_req` (`20r/s`, `burst=40`, HTTP `429`).
- **Application token buckets (`IngestRateLimiter`):** Per-`(principal, laneKey)` bounded token
  buckets (`POST /live`: `10 req/s`, burst `30`; `POST /event`: `30 events/min`, burst `15`) return
  HTTP `429 Too Many Requests` with `Retry-After` and rate-limited `WARN` logs.
- **Strict validate-before-persist:** `RADHelper.validateN42Xml()` validates every uploaded `.n42`
  with XXE/DOCTYPE disabled, required `RadInstrumentData`/`N42InstrumentData` root, and max nesting
  depth `<= 64` **before** writing any file to disk or inserting an occupancy (`400 Bad Request`
  leaves zero files written).
- **First-principles storage quotas (`507 Insufficient Storage`):** Configurable in `.env`:
  - Per phone lane: **`1 GiB`** (`OSCAR_MOBILE_LANE_QUOTA_MB=1024`)
  - Total `mobile` bucket: **`8 GiB`** (`OSCAR_MOBILE_BUCKET_QUOTA_MB=8192`)
  - Host free-space floor for untrusted/external buckets: **`max(2 GiB, 5% of volume)`**
    (`OSCAR_UPLOAD_MIN_FREE_MB=2048`)
  - Automatic linked raw-spool hygiene: **`90` days** (`OSCAR_MOBILE_SPOOL_RETENTION_DAYS=90`)
    prunes aged `LINKED` raw `.n42` spool files while keeping the compact `2 KiB` JSON idempotency
    receipt intact and never touching authoritative ConSys PostgreSQL/Parquet archive records.

## Network transport by deployment mode

OSCAR does not install or require Tailscale for phone detectors—the phone simply uses HTTPS. Choose
the transport that matches your facility's security boundary:

### 1. Mode 1 (Air-Gapped / Facility Private Wi-Fi or Private LTE — Recommended for fixed facilities)

Place OSCAR-MIKE phones on a dedicated **Mobile Client Wi-Fi or Private LTE VLAN** that is strictly
firewalled from the Sensor VLAN and administrative hosts:
- Allow **only TCP `:443`** from the mobile client VLAN to the OSCAR HTTPS gateway.
- Block SSH (`:22`), host management ports, Sensor VLAN access, and lateral phone-to-phone traffic.
- Install OSCAR's site CA certificate on managed Android phones (via MDM or Android User CA trust
  configuration) so the app validates the node's TLS certificate without internet access.

### 2. Mode 3 (Self-Hosted `ORNL/oscar-federation-hub` — Recommended for cellular / remote patrols)

Sites connected to an [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub)
(Headscale WireGuard + Caddy HTTPS + Authentik SSO) can route OSCAR-MIKE live uplinks directly over
`https://<site>.<hub-domain>` **with no VPN client on the phones, no flat tailnet access, no host
SSH exposure, and automatic Android-trusted HTTPS certificates**:

```sh
# On the Hub server — opt-in per site (disabled by default on every site)
sudo ./oscar-hub.sh mobile-ingest on <site-slug>
```

When enabled for a site, Caddy exposes **only** `GET`/`POST` on
`/sensorhub/buckets/mobile/<lane>[/live|/event[/<eventId>]]` over the site's isolated `oscar-tunnel`
WireGuard sidecar, explicitly strips `X-Authentik-*`, `X-Oscar-Tunnel-Secret`, and
`X-Hub-Internal-Secret` headers, respects Hub Maintenance Mode (`503`), and keeps every other route
(`/`, `/login`, `/admin`, `/sensorhub/api/*`, other buckets) locked behind Authentik Zero-Trust
Forward-Auth at the Hub edge. Secondary inspection calls (`/sensorhub/api/*`) stay on local
facility Wi-Fi/Private LTE or a strictly ACL'd private VPN rather than opening `/sensorhub/api/*`
to public Basic auth.

### 3. Mode 2 (Locked-Down Tailscale / WireGuard — Optional alternative)

If a site uses Tailscale over cellular instead of `ORNL/oscar-federation-hub`, **never leave
Tailscale's default allow-all ACL (`* -> *:*`) active**—a default flat tailnet lets every enrolled
phone reach SSH (`:22`), host services, and other devices. Enforce all of the following:

- **Deny-by-default per-site ACLs:** Tag phones and nodes per site (for example
  `tag:oscar-phone-<site>` -> `tag:oscar-node-<site>:443` or `:8443` only). Block phone-to-phone
  traffic, block SSH (`:22`), and **never** run `--advertise-routes` (subnet routing) on an OSCAR
  server.
- **Host firewall on `tailscale0`:** Allow only the single OSCAR HTTPS port on `tailscale0` in
  `ufw`/`nftables` and drop all other inbound ports (including `:22`).
- **Trusted TLS certificate:** Android apps do not trust a self-signed certificate. Either:
  - **`tailscale cert`** writes a 90-day publicly trusted certificate for the node's MagicDNS name:

    ```sh
    sudo tailscale cert --cert-file server.crt --key-file server.key <node>.<tailnet>.ts.net
    ```

    Use it at `init` with `--tls-mode import --certificate server.crt --private-key server.key`, or
    copy both files into `tls/` and run `docker compose up -d --force-recreate gateway` (see
    `dist/release/DEPLOYMENT.md`). Renew before 90 days.
  - **`tailscale serve`** keeps the node's own certificate and terminates Tailscale HTTPS on the
    tailnet only, for example
    `sudo tailscale serve --bg --https=8443 https+insecure://127.0.0.1:443`; the phone then uses
    `https://<node>.<tailnet>.ts.net:8443`. Pick a port the gateway does not already hold.
- **Lost-device revocation:** Immediately revoke both the phone's Tailscale device key and its
  dedicated `mobile-ingest` account in `/users`.

## What to expect

- **Map**: the phone is a walker that follows its fixes without re-centring the map. It turns red
  while the phone's alarm is on, goes grey after 15 s with neither counts nor fixes, and says
  "Position as of …" when counts keep coming but the last fix is old (indoors). Its popup shows
  gamma rate, dose rate, neutron rate, detector model and battery levels.
- **Events**: each alarm is an event at the place it began. For a D3S or RS-350 the alarm spectrum
  and its background open in Event Details; a pager's events have counts and no spectrum. The
  event arrives when the alarm ends.
- **Outages**: the phone keeps up to an hour of readings and sends them in order when it is back;
  an event is sent once, however often the phone retries.

## Trying it without a phone

`tools/mobile-detector-mocks/phone_mock.py` posts what the app posts: a walking track at 1 Hz, an
alarm every 150 s followed by its event (with an N42 fixture, or no file with `--mode pager`), and a
40 s GPS gap while counts continue. Create a phone lane and a phone user first, then run it with
the lane key, user and password (see `tools/mobile-detector-mocks/README.md`).

## The upload endpoint

`/sensorhub/buckets/mobile/<lane>`:

| Request | Answer |
|---|---|
| `GET` | `{laneUid, laneKey, started, connected, serverTime, lastLiveAt}` |
| `POST /live`, JSON, ≤ 512 KiB, ≤ 600 samples | `{accepted, dropped, serverTime, laneUid}`; samples at or before the last accepted time, or more than 5 min ahead of the node's clock, are dropped |
| `POST /event`, multipart: field `event` (≤ 64 KiB, nesting depth ≤ 16), optional file `foreground` (`<eventId>.n42`, ≤ 8 MiB) | 201 `{status: "linked", eventId, occupancyObsId, laneUid, n42, webId}`; a retry of the same event gets 200 and the same body; the same ID with a different summary gets 409 |
| `GET /event/<eventId>` | the node's record of that event |

401 means the sign-in or device token failed (invalid, disabled, expired, or revoked); 403 that the
token/user may not post to that lane (or the lane is unpaired); 404 that the lane does not exist or
is stopped; 429 that the rate limit was exceeded (with `Retry-After`); 507 that the lane, mobile
bucket, or host upload storage headroom quota was reached. The server side is `MobileIngestHandler`
and `PhonePushSensor` in `include/osh-oakridge-modules`.

## The contract with the app

The phone app (OSCAR-MIKE) and the node agree on the messages above and on a few stock OSCAR
calls. This section is the list to check when either side changes.

**Source of truth.** Example messages live in `include/osh-oakridge-modules`, under
`sensors/sensorhub-driver-phone/src/test/resources/phone/contract/v1/` (see its `README.md`):
the live batch, the event, every reply, a secondary-inspection adjudication command, and
`stock-api.json`. Three tests read them:

- `PhoneContractFixturesTest` (modules): the node parses every fixture.
- `test_phone_mock.py` (here): everything `phone_mock.py` sends is in the fixtures.
- OSCAR-MIKE's `OscarContractTest`: the app writes the fixtures, from a byte-for-byte copy
  that its `tools/check-oscar-contract.sh` compares with this one.

**Versions.** Every phone body carries `v`. The node reads `v: 1` and refuses anything else with
a 400. A breaking change gets a `v2/` folder, and the node reads both versions for one release
before the app stops sending the old one.

**What the phone lane needs from the node (the phone-detector change):**

| Piece | Node | App |
|---|---|---|
| Upload endpoint and replies | `MobileIngestHandler`, `MobileEventLedger` | `OscarClient`, `OscarUplink`, `UplinkStore` |
| Live batch | `PhoneLiveBatch` | `OscarFeed` (`liveBatch`) |
| Event | `PhoneEvent` | `OscarExport.event` |
| Sign-in | `mobile-ingest` role, `BucketHandler`'s per-bucket check, the `OSCAR_SESSION` cookie | `OscarSession` |
| Lane | `PhonePushSensor`, UID `urn:osh:sensor:phone:<lane>` | lane id `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$` |

**What secondary inspection needs from stock OSCAR** (no phone-detector code; `stock-api.json`
has the exact list):

- ConSys `/api/systems`, `/api/datastreams`, `/api/observations` and
  `/api/controlstreams/{id}/commands`
- `POST /buckets/adjudication` with `occupancyObsId`, `laneUid` and `webIdEnabled`
- the adjudication command's fields, in `RADHelper`'s order: `feedback`, `adjudicationCode`,
  `isotopesCount`, `isotopes`, `secondaryInspectionStatus`, `filePathCount`, `filePaths`,
  `occupancyObsId`, `vehicleId`
- the codes 1-11 of the viewer's `AdjudicationConstants.ts`, and the definitions
  `PillarOccupancyCount`, `Feedback` and `urn:osh:def:property:CustomAdjudicationCodes`

A change to any of those breaks the phone's inspections even though no phone code changed.

**Checklist for a change on either side:**

1. Does it change a message, a reply, a status code, the sign-in, or one of the stock calls
   above? If not, nothing more to do.
2. Update the fixtures first, then both sides' code, in the same piece of work.
3. Copy the fixtures into OSCAR-MIKE (`core/src/test/resources/oscar-contract/v1/`) and record
   the modules commit in its `SOURCE` file.
4. Run `PhoneContractFixturesTest`, `test_phone_mock.py` and OSCAR-MIKE's `OscarContractTest`.
5. If old phones would break, bump `v` instead.
