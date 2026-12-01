# OSCAR 4.0.3 storage architecture

OSCAR 4.0.3 separates live operational data, durable RPM source records, retained media, and
long-term observation history. PostgreSQL 19.0 + PostGIS 3.7.0 (native versioned
`PGDATA=/var/lib/postgresql/19/docker` inside `oscar_postgres_data:/var/lib/postgresql`, zero
anonymous Docker volumes) remains the authoritative hot store and metadata catalog; immutable Apache
Parquet V2 files carry the high-volume history using a **Single-Pass Streaming Split-at-Export +
Event-Only Multi-Tier Compaction** design with **WGS-84 spatial catalog envelopes**. This keeps
normal Open Sensor Hub (OSH) reads and identities intact while eliminating telemetry write
amplification (`1.0x` write-once storage for `98.77%` of ingested rows), eliminating multi-pass
PostgreSQL activation temp spills, and keeping searchable operational and future geospatial queries
fast across multi-year archives with **zero growing SQL indexes**.

This guide describes the architecture. See [Data lifecycle](DATA_LIFECYCLE.md) for retention rules,
[archive format](ARCHIVE_FORMAT.md) for the portable file contract,
[backup and restore](BACKUP_RESTORE.md) for protection procedures, and
[storage operations](STORAGE_OPERATIONS.md) for the operator runbook.

Deployment and storage operation are supported only on Ubuntu Server 24.04 or 26.04 LTS x86-64 and
Windows 11 x86-64 with Docker Desktop/WSL 2. macOS is source/build-inspection only for this storage
profile; deployment and storage commands fail closed there.

## Design goals

- Preserve OSH system, datastream, feature-of-interest, and observation identities.
- Keep mutable/transactional records in PostgreSQL, and use PostgreSQL as bounded commit-durable
  staging for the allowlisted immutable detector outputs.
- Copy closed 30-minute batches of those eligible outputs to queryable ZSTD Parquet generations
  without locking the live tables or pausing ingestion.
- Capture the exact RPM input needed for a daily file before parsing can reject it.
- Retain exactly five independently decodable JPEGs from an aging alarm video, while keeping the
  legacy `videoPaths` field and source video during a rollback grace period.
- Make publication restartable and integrity-checkable by using immutable objects, checksums,
  durable job/catalog state, and commit markers.
- Make backup, restore, archival export, and irreversible deletion explicit operator workflows.

## Components and ownership

| Data | Primary location | Owner | Default lifecycle |
| --- | --- | --- | --- |
| Transactional records, OSH metadata, and 30-minute observation staging | PostgreSQL 19.0 + PostGIS 3.7.0 `postgres_data` volume (`/var/lib/postgresql/19/docker`) | Tiered OSH database | `PARQUET_PRIMARY` is the sole supported storage mode (`StorageMode.HOT_RETENTION` is `@Deprecated` and fails closed at startup; `:8444` `oscar-sandbox` runs `PARQUET_PRIMARY` with `enabled: false`). All **25** persisted operational, evidentiary, mobile, OCR, and EML streams (`gammaCounts`, `gammaThreshold`, `neutronCounts`, `setupGamma`, `setupNeutron`, `speed`, `backgroundReport`, `foregroundReport`, `status`, `emlContextual`, `emlScanContextual`, `emlAnalysis`, `connectionStatus`, `occupancyStatus`, `tamper`, `occupancy`, `adjudication`, `report`, `siteStatistics`, `nationalSummary`, `vehicleOcr`, `location`, `alarm`, `KromekDetectorRadiometricsV1Report`, `KromekSerialRadiometricStatusReport`) commit first via direct child multi-row batched inserts (`~1.49 ms` / 64-row batch) to short-lived LOGGED 30-minute child relations (`osg_*`), while `"dailyFile"` is configured in `archive.liveOnlyOutputNames` (`0` PostgreSQL rows, `0` WAL, `0` Parquet rows — cutting 50-lane telemetry row volume by `~35%` while streaming live over ConSys MQTT and persisting in `DailyFileJournalService`). During zero-spill export activation (`0.00 MiB` PostgreSQL temp spill off `osg_*_time_id_asc_idx`), the shared single-pass `ArchiveStreamStatsAccumulator` + `SpatialEnvelopeExtractor` compute all **26** summary counters, OCR Bloom filters, event locators, and nullable WGS-84 spatial bounds (`oscar_archive_schema.min_lat/max_lat/min_lon/max_lon` and `oscar_obs_latest.latest_lat/latest_lon/latest_alt`, zero growing SQL indexes) in Java, while activation marks ownership via bounded `5,000`-row `UNNEST` batches with built-in PostgreSQL `sha256` payload verification (zero temporary tables and zero idle-in-transaction PostgreSQL connection held during DuckDB staging); after single-connection `verifyHotColdParity()` checks, the whole child is dropped, while `oscar_obs_latest` (deduplicating schemas via `oscar_obs_schema_catalog`), `oscar_archive_schema`, `oscar_event_locator`, `oscar_obs_overlay`, and datastream-scoped `oscar_tombstone` remain in PostgreSQL alongside static singleton configuration streams (`sensorLocation`, `adjudicationCodes`, `siteInfo`, ~52 rows total in `ONLY oscar.obs`) |
| Cold detector observations | `${OSCAR_ARCHIVE_DIR}` bind mount | Tiered OSH database and archive catalog | Immutable Parquet generation plus manifest and schema snapshot on an explicit host bind mount (preserving dedicated-disk attachability, `docker compose down -v` survival, and offline host backup/ACL verification); on Windows WSL 2 `9p`/`drvfs` mounts, `ParquetArchiveReader` maintains a disk-proportional (`2–8 GiB`) native `ext4` cache (`/var/lib/oscar/.cache/oscar-9p-parquet-cache`, excluded from backups) to avoid repeated `9p` read amplification |
| Daily-file source journal & Rapiscan daily setup sync | `files/.dailyfile-journal` and `config.json` in `oscar_state` | Daily File Journal service & `RapiscanConfigSaver` | Per-lane framed segments and publication ledger; private sealed segments expire after 30 days only after immutable-publication validation and exact frozen replay, with an optional additional backup gate. Rapiscan daily `SG1`–`SG3` and `SN1`–`SN2` setup records update `RapiscanConfig` in memory and coalesce changes into `config.json` asynchronously |
| Published daily files | `files/dailyfiles` in `oscar_state` | Daily File Journal service | Immutable legacy CSV plus versioned SHA-256 manifest |
| Current alarm video | `files/videos` in `oscar_state` | Bucket and OSCAR services | Five-JPEG conversion is immediately eligible after completion and begins asynchronously on a retention scan; source MP4 remains for 24 hours after verified publication (non-alarm clips are discarded immediately, or immediately after OCR when `alarmsOnly=false`) |
| Retained alarm media | `files/videos/retained-media/v1` in `oscar_state` | Retained-media backend | Exactly five JPEGs, manifest, and job ledger |
| Vehicle OCR evidence crops | `files/ocr/crops` in `oscar_state` | `VehicleOcrProcessor` & `StoragePressureRetention` | Optional per-lane OCR (`enabled=false` by default); date-partitioned JPEG crops (`files/ocr/crops/YYYY-MM-DD/`, ~2.3 KiB median) retained alongside `frame-03.jpg` (`ocrCropRetentionDays = 365` default, preserving held and operator-adjudicated occupancies and reclaiming eligible oldest crops under `85% -> 80%` storage pressure) |
| Reports, adjudication artifacts, sitemap | Bucket directories in `oscar_state` | Bucket and OSCAR services | Not deleted by cold-observation or storage-pressure maintenance |
| Legacy PostgreSQL WAL root | Preserved `${OSCAR_WAL_ARCHIVE_DIR}` host path, when present | Administrator legacy data | Not mounted or read by current restore; retained unchanged only to avoid destructive upgrade behavior, not a current PITR chain |
| Coordinated snapshot | Administrator-owned `${OSCAR_BACKUP_DIR}` host root | OSCAR storage CLI | Disabled by default; `single` mode uses an operator-selected safe absolute non-overlapping path and commits one verified snapshot through authenticated `CURRENT`; a separate physical drive is recommended, not required; never mounted into a long-running service |
| Container logs | Docker `json-file` storage | Docker | Size-rotated per service by Compose |

Paths beginning with `files/` are relative to OSCAR's persistent application directory inside the
container. Initialization writes absolute host paths under a stable sibling `oscar-storage`
directory into `.env`; a clean version-directory upgrade therefore reuses the same archive and
backup trees instead of silently attaching empty replacements. A legacy-WAL binding is retained
only so upgrades preserve an already existing compatibility tree. Site-specific alternatives must
also be absolute. The OSCAR service mounts only its cold archive at `/var/lib/oscar/archive`;
recovery media are deliberately not exposed to the long-running application. PostgreSQL uses
`archive_mode=off` and has no external WAL bind; a network-scoped one-shot `pg_basebackup` client
receives only the fresh staging directory for the recovery point it is creating. The administrator CLI otherwise accesses
backups through narrowly scoped one-shot containers, so no long-running service can modify the
backup root and none of these large trees is hidden in a Docker named volume.

The managed host roots are not interchangeable. Archive is the live service bind; backup storage is
exposed only to scoped one-shot helpers after manual `single`-mode opt-in. A pre-existing WAL root is
preserved as inactive compatibility data, but current setup does not create or claim it. Each active root carries an administrator-owned, no-follow
`.oscar-storage-root` version-1 identity binding its root kind to `OSCAR_DEPLOYMENT_ID` and recording
new creation or explicit legacy adoption. Live storage commands validate the applicable identities and
both deployment-owned named volumes before accessing data; the only exception is genuinely offline
`backup-verify` while mode is `single`. On Ubuntu, the archive root is root-owned mode `1770`; the
sticky bit prevents replacement of the root-owned marker. Backup storage
is root-only. Backups exclude these host-local identities, and
restore preserves and revalidates the target identities instead of trusting source markers.

Setup creates the exact named volumes `oscar_oscar_state` and `oscar_postgres_data` and labels new
volumes with the deployment UUID. The supported administration workflow validates ownership before
invoking Compose. Compose declares those names as external resources, so it does not create,
relabel, or offer to recreate them. Mounting `oscar_postgres_data` directly at `/var/lib/postgresql`
(with `PGDATA=/var/lib/postgresql/<major>/docker`) eliminates anonymous Docker volumes and allows
future PostgreSQL major-version upgrades to execute side-by-side inside the same named volume with
atomic `.oscar-rollback-<old_major>` zero-copy rollback.

Catalog-level geospatial primitives (`ArchiveCatalog.listGenerationsIntersectingBbox`, including
antimeridian wrap, and `ArchiveCatalog.selectLatestSpatialPositions`, excluding tombstones) query
the nullable WGS-84 spatial envelope columns on `oscar_archive_schema` and `oscar_obs_latest` in
sub-millisecond SQL time with zero growing SQL indexes, pruning non-spatial fixed-portal streams
before opening DuckDB and preparing the storage layer for future mobile PWA and tactical
situational-awareness integrations.

PostgreSQL does not continuously archive WAL in this profile. Schema-v2 snapshots stream all WAL
needed by the online backup into `postgres/pg_wal`; `pg_verifybackup` validates that range.
Historical WAL publisher/merge helper files remain packaged only as unchanged contents of the
legacy release configuration. Verification authenticates a schema-v1 recovery point's required WAL
payload, but restore ignores it because streamed `postgres/pg_wal` is sufficient; no current flow
invokes a legacy publisher or merge helper, and OSCAR does not provide PITR.

## Write and query path

```mermaid
flowchart TD
    RPM["RPM / Camera / OCR / Mobile Detector Record"] --> JRN["Per-lane Daily File Journal (CRC32C framed + dailyfile-slice)"]
    RPM -->|"liveOnlyOutputNames: ['dailyFile'] (0 PG / 0 WAL / 0 Parquet rows)"| MQTT["Live ConSys MQTT Stream"]
    RPM -->|"25 Persisted Streams (direct child multi-row INSERT)"| PG["PostgreSQL 19 30-Min LOGGED Stage Partition (osg_*)"]
    PG -->|"Window closed + 5m delay (zero-spill osg_*_time_id_asc_idx + DuckDBAppender)"| SPLIT{"Split-at-Export Partition"}
    SPLIT -->|"9 Searchable Event Streams (~150k rows/day @ 50 lanes)"| RE["RAW_EVENTS (Parquet V2, 20 cols, RG 8192, Bloom 0.01 FPR)"]
    SPLIT -->|"16 High-Rate 1 Hz Telemetry & Status Streams (~165k rows/30m window @ 50 lanes)"| RT["RAW_TELEMETRY (Parquet V2, 11 cols, RG 65536, 128 MiB cap, NEVER rewritten)"]
    RE --> ACT["Zero-Temp-Table UNNEST+sha256 Activation + Parity Verify"]
    RT --> ACT
    ACT --> DROP["Transactional Detach + Whole-Child DROP TABLE (Zero Row DELETEs)"]
    RE -->|"Day-1 (window_end & activated_at <= now - 2h, folds overlays >= 2h)"| DE["DAILY_EVENTS (Parquet V2, 20 cols, RG 8192, 1M row / 192 MiB rollover)"]
    DE -->|"Month+15d (activated_at <= now - 7d, folds overlays >= 7d)"| ME["MONTHLY_EVENTS (Parquet V2, 20 cols, RG 16384, independent per-part defrag >= 64 overlays)"]
```

```text
Viewer/OSH query --> PostgreSQL hot stage + catalog-authorized Parquet V2/V1 candidates
                    --> overlays/tombstones --> de-duplicate (hot wins) --> order/limit
```

Catalog activation makes an `ACTIVE` generation queryable. In the shipping `PARQUET_PRIMARY`
profile, the worker re-hashes the Parquet object, proves exact row and UUID parity, and then
transactionally detaches and drops the complete staging child. There is no three-day duplicate-raw
overlap or row-wise staging deletion in this mode. The normal window, delay, clock-skew, and worker
budget totals at most 60 minutes, but this is an operational SLO rather than a hard deadline:
resource backlog, publication/parity failure, or an outage can extend PostgreSQL residency. The
generation then becomes `SEALED`;
both `ACTIVE` and `SEALED` generations are online query candidates. Confirmed cold purge first makes
a `SEALED` generation `DELETING` and non-queryable, then removes its files and ends in `PURGED`.

The direct journal and PostgreSQL observation path are deliberately separate. A journal append is
the durable source for a daily file; a parsed observation remains available to OSH clients. This
avoids reconstructing a regulatory/source artifact from an already-purged database.

### PostgreSQL hot store

The 4.0.0 database configuration uses sequential observation IDs, snapshots mutable OSH `DataBlock`
values via single-pass `SerializerUtils.readDataBlockFromJson()` when accepted, short-circuits
`archive.liveOnlyOutputNames` (`["dailyFile"]`) in `O(1)` inside `OscarTieredObsStore.add()` before
`BigId` allocation or JSON serialization, and commits a prepared-statement batch at 10,000 rows or
the configured `autoCommitPeriod` (one second in the standard configuration). Confirmed routing
entries in `oscar_obs_storage_route` are cached in memory, multi-row live batches insert directly
into target `osg_*` child relations (`~1.49 ms` per 64-row batch, bypassing per-row PL/pgSQL parent
routing triggers), strictly-new live batches skip `reconcileProtectedObservations()`, Java throttles
`obs_datastreams` range updates (`55 s` cadence), and pgJDBC HikariCP connections enable
server-prepared statement caching (`prepareThreshold=3`, `preparedStatementCacheQueries=256`,
`preparedStatementCacheSizeMiB=5`). In Docker Compose (`compose.yaml`), PostgreSQL 19.0 runs with
SSD/NVMe-tuned asynchronous worker I/O and LZ4 WAL compression (`shm_size: 256m`,
`shared_buffers=512MB`, `work_mem=32MB`, `random_page_cost=1.1`, `effective_io_concurrency=64`,
`io_method=worker`, `io_max_workers=6`, `io_combine_limit=256kB`, `max_wal_size=4GB`,
`checkpoint_timeout=15min`, `wal_compression=lz4`, `archive_mode=off`, `track_io_timing=on`, and
`shared_preload_libraries=pg_stat_statements`; `:8444` `compose.sandbox.yaml` uses
`shared_buffers=128MB`, `work_mem=16MB`, `random_page_cost=1.1`, `effective_io_concurrency=32`, and
`wal_compression=lz4`). A persisted observation becomes durable staging only after that database
commit succeeds; the primary profile is not a direct-to-Parquet acknowledgement path.

`PARQUET_PRIMARY` is the sole supported tiered storage mode in OSCAR 4.0.3:
`StorageMode.HOT_RETENTION` is `@Deprecated` and fails closed at startup in
`TieredArchiveConfig.validate()` and `archiveCutoff()`. When `archive.enabled=true`, persisted
detector rows route into short-lived LOGGED children keeping only lean routing, export
(`osg_*_time_id_asc_idx`), and parity indexes (omitting generic payload GIN and mutable-event
indexes). When `archive.enabled=false` under `PARQUET_PRIMARY` (as in the `:8444` Hands-On Training
Sandbox), OSCAR supports full ephemeral CRUD without creating staging partitions or legacy GIN
indexes. Ordinary non-tiered PostGIS stores remain unaffected.

The allocator raises its startup high-water from both live rows and every cataloged archive state
for the same store/scope. Archive activation and sealing take an exclusive transaction-scoped store
lock; observation batches and logical mutations take its shared form and then acquire affected
observation locks in ascending numeric order. File export stays outside that critical section. This
preserves public IDs and makes a hot-to-cold ownership transition atomic with concurrent writes,
overlays, tombstones, and stage retirement without introducing a global runtime mutex.

PostgreSQL remains the catalog of record for systems, datastreams, schemas, event locators,
archive generations, integrity receipts, overlays, tombstones, retention holds, deletion plans,
media references, and backup epochs. An archive object is not query-visible merely because a file
exists; it must be `ACTIVE` or `SEALED` in this catalog.

Each backup epoch stores only the canonical generation inventory's count, byte length, and
SHA-256. The exact sorted UUID list remains an HMAC-authenticated file in that recovery point.
Backup creation and verification stream the bounded list rather than constructing a PostgreSQL
UUID array, avoiding unbounded launcher memory and permanent per-backup TOAST growth while retaining
collision-safe identity and portable inspection.

New recovery points use backup schema v2 and omit the former cumulative WAL archive. They are built
as `<id>.partial`, verified before publication, and committed only when the launcher atomically
replaces the four-line HMAC-authenticated `CURRENT` pointer. The previous current snapshot remains
authoritative until that commit. Schema-v1 media retain an explicit compatibility verifier/restore
path and are never silently treated as v2.
The one-snapshot invariant is steady state: replacement temporarily needs space for old and new,
and the next locked command reconciles non-current debris only after authenticating both `CURRENT`
and the accepted schema-v2 contents selected for deletion. A finalized name or deletion-tombstone
name is not authorization by itself. Legacy schema-v1, failed, partial, unauthenticated, unaccepted,
and partially removed candidates are preserved with warnings. If no pointer exists, one uniquely
accepted schema-v2 recovery point is adopted by reconstructing authenticated `CURRENT`; multiple
accepted candidates are preserved and require operator review. Interrupted legacy deletion
tombstones are restored, while old uncommitted-v2 or incomplete deletion tombstones are preserved
because their remaining contents cannot prove deletion authorization. Unsafe or acceptance-invalid
`CURRENT` entries fail closed before cleanup.

Catalog schema v5 adds content-addressed `DataRecord` schema deduplication (`oscar_obs_schema_catalog`,
referenced via `schema_sha256` with `schema_json = NULL` in `oscar_obs_overlay` and
`oscar_obs_latest`), durable retention-hold resolution provenance, and makes holds part of the
logical mutation boundary. A removal holds the shared store/per-observation locks, takes a shared
hold-table lock in the same transaction, and materializes only exact observation holds plus held
generations whose ID blocks are candidates for that bounded ID set. CLI hold creation/release uses
a conflicting table-writer lock. This prevents archived tombstoning or cold purge from
racing a successful hold without loading every generation hold in the store.

### Parquet cold tier

Parquet is OSCAR's primary cold observation tier, not a backup. It depends on the PostgreSQL catalog,
overlays, tombstones, and application state and therefore must be captured with those components in
a coordinated snapshot. All **25** persisted operational and evidentiary observation streams in
`archive.outputNames` (`gammaCounts`, `gammaThreshold`, `neutronCounts`, `setupGamma`,
`setupNeutron`, `speed`, `backgroundReport`, `foregroundReport`, `status`, `emlContextual`,
`emlScanContextual`, `emlAnalysis`, `connectionStatus`, `occupancyStatus`, `tamper`, `occupancy`,
`adjudication`, `report`, `siteStatistics`, `nationalSummary`, `vehicleOcr`, `location`, `alarm`,
`KromekDetectorRadiometricsV1Report`, `KromekSerialRadiometricStatusReport` — while `"dailyFile"`
lives in `archive.liveOnlyOutputNames: ["dailyFile"]`, with automatic in-memory startup upgrade of
unmodified pre-`4.0` 26-output lists in `TieredArchiveConfig.validate()` and 100% read compatibility
for historical `dailyFile` and `RAW_GATED` Parquet archives) are routed through 30-minute `osg_*`
stage partitions and cold-tiered to ZSTD Parquet, leaving only static singleton configuration
streams (`sensorLocation`, `adjudicationCodes`, `siteInfo`, ~52 rows total) in `ONLY oscar.obs`. When an archived `occupancy` is adjudicated, `AdjudicationControl` appends a new
`adjudication` observation and updates the archived `occupancy` via `oscar_obs_overlay` +
`oscar_obs_latest` without rewriting Parquet, while `oscar_tombstone` scopes tombstones by
`datastream_id` (with startup backfill of legacy `NULL` tombstones) so `resultTime=latest` pushdown
applies to any datastream without active overlays or tombstones. Meanwhile, `oscar_obs_latest` serves `< 0.5 ms` `resultTime=latest` / `phenomenonTime=latest` queries for sparse and high-rate streams alike, backed by the fixed-size `O(datastreams)` `oscar_archive_stream_catalog` (`min_window_start`, `max_window_end`, `has_telemetry_profile`) and the partial descending index `oscar_archive_generation_window_end_desc_idx (store_key, id_scope, window_end DESC, id) WHERE state IN ('ACTIVE','SEALED')`. Whenever `oscar_obs_latest` points to a stream's newest generation (`sc.max_window_end <= g.window_end`), `loadVerifiedColdLatestByDataStream` short-circuits both catalog anti-joins to **`0` generation rows scanned** (`~0.3 ms` across 51 active + long-offline streams over 17,520 generations), while `latestWindowEnd` (`~0.095 ms`) and descending `candidatesInitialClusters` pagination (`~0.032 ms`) seek `oscar_archive_generation_window_end_desc_idx` directly.

To keep PostgreSQL catalog and index growth flat across 10+ years of write-once `RAW_TELEMETRY` (`48` files/day = `175,200` generations over 10 years on 50 lanes), `oscar_archive_schema` is **sparse-signal** for `RAW_TELEMETRY`:
- **Deduplicated Stream Sets (`oscar_archive_stream_set`):** At `RAW_TELEMETRY` activation, the sorted `(datastream_id[], schema_sha256[])` tuple is content-addressed into `oscar_archive_stream_set` (~1–5 rows total over 10 years, `< 48 KiB`), referenced by a 4-byte `oscar_archive_generation.telemetry_stream_set_id` FK plus `telemetry_summary_complete = true`. PostgreSQL evaluates stream-set membership **once per query** (`InitPlan`, `< 0.01 ms`) and resolves cold telemetry schemas purely in PostgreSQL via `oscar_archive_stream_set` + `oscar_archive_schema_blob` (**zero `schemas.json.gz` disk opens** on normal reads, while retaining `generation-<uuid>.schemas.json.gz` on disk as an immutable, SHA-256-verified recovery sidecar).
- **Sparse Fault & Spatial Rows (`oscar_archive_schema`):** All-zero, non-spatial `RAW_TELEMETRY` streams (~99.93% of telemetry stream-generation pairs) write **zero rows** to `oscar_archive_schema`, cutting 10-year `oscar_archive_schema` + index size by **~99.9%** (`~18 GiB` -> `~13–25 MiB`, fitting permanently inside `shared_buffers`). Any telemetry stream carrying a non-zero alarm/fault/tamper/occupancy signal or WGS-84 spatial envelope still writes a sparse `summary_version = 2` row, and `oscar_archive_schema` retains full rows for all `RAW_EVENTS`, `DAILY_EVENTS`, `MONTHLY_EVENTS`, and legacy generations. As a result, `StatisticsOutput`, `ReportDataAggregator`, and Dashboard/Event Log/StatusTable alarm, tamper, & fault counts (`26` counters including `Fault - Neutron High` and RS-350 `alarmCategoryCode`) still sum interior unmutated generations in SQL in `< 1 ms` with **0 DuckDB opens** across 10 years (including exact disjoint cross-property `tamperStatus = true OR alarmState = 'Fault - ...'` pushdown), while `row_count`-dependent expressions (`Filter.INCLUDE`, unqualified `adjudicatedIdsCount = 0`, and non-alarm telemetry CQL) are guarded by `JsonCqlEvaluator.isZeroExprOnOmittedTelemetryRow(...)` so omitted telemetry rows are never falsely pruned.

Every summary lookup keeps `s.generation_id = ANY (?::uuid[])` chunked in `2,048`-UUID batches so bounded `7d`/`15d`/`30d` windows stay strictly `O(window_size)` across 10 years (`175,200+` `RAW_TELEMETRY` generations); pure event-stream queries restrict catalog scans via `oscar_archive_generation_time_idx` to `EVENT_QUERY_PROFILES` (`RAW_GATED`, `RAW_EVENTS`, `DAILY_EVENTS`, `MONTHLY_EVENTS`, verified in `O(1)` via `oscar_archive_stream_catalog.has_telemetry_profile`); plain unfiltered `LIMIT`-bounded reads slice `candidatesInitialClusters` by `row_count` so DuckDB opens only the minimum prefix of Parquet files needed; nightly `reindexMutableTables()` bloat-gates `oscar_archive_schema` once it exceeds `256 MiB` (`>= 50,000` dead tuples or `>= 10%` dead ratio); and `PostgisCommandStoreImpl` prunes all completed non-`adjudicationControl` transient commands (`fileControl`, `hlsControl`, `requestReport`, `statsRequest`, relay controls, etc.) older than 24 hours.

### Multi-Year PostgreSQL Catalog Footprint (50-Lane Measured Reference)

Developers modifying archive catalog tables or queries should maintain these growth bounds (measured on PostgreSQL 19.0 + PostGIS 3.7.0 across `17,520` `RAW_TELEMETRY` generations × `370` streams = 1 full year):

| Catalog Table(s) (+ All Indexes) | Growth Complexity | Measured 1-Year (50 Lanes) | Projected 10-Year (50 Lanes) | Purpose |
| :--- | :--- | :---: | :---: | :--- |
| `oscar.obs` + 30-min `osg_*` children | **`O(1)`** | ~1–2 h hot + ~52 rows | **`O(1)`** (flat forever) | Short-lived LOGGED staging partitions retired via `NO INHERIT` + `DROP TABLE` |
| `oscar_obs_latest`, `oscar_archive_schema_blob`, `oscar_archive_stream_catalog`, `oscar_archive_stream_set` | **`O(datastreams)`** | `~350 KiB` combined | **`< 3 MiB`** (flat forever) | Latest per-stream observation, content-addressed schemas, stream time bounds/profile flags, deduplicated telemetry stream sets |
| `oscar_archive_schema` (+ PK & `datastream_idx`) | **`O(months + sparse faults/GPS)`** | **`1.27 MiB`** (down from `~1.8 GiB`) | **`~13–25 MiB`** (**99.9% smaller**) | Compacted event summaries + ~0.07% sparse telemetry fault/GPS rows (`0` DuckDB opens on 10-year fault counts) |
| `oscar_archive_generation` (+ indexes incl. `window_end_desc_idx`) | **`O(files)`** (48/day) | **`13 MiB`** | **`~130 MiB`** | 1 row per immutable Parquet file (`4`-byte `telemetry_stream_set_id`, zero inline `bigint[]` TOAST) |
| `oscar_archive_object`, `oscar_archive_job`, `oscar_archive_id_block`, `oscar_archive_verification` | **`O(files)`** | `~32 MiB` | **`~310–350 MiB`** | Immutable file SHA-256 registry, job audit, coarse ID blocks, and parity receipts |
| `oscar_obs_overlay` / `oscar_tombstone` | **`O(recent cold edits)`** | `< 2 MiB` | **`< 5 MiB`** | Cold adjudications/edits (folded into `DAILY_EVENTS` / `MONTHLY_EVENTS` and deleted from SQL) |
| `oscar_event_locator` | **`O(events)`** | `~50–250 MiB` | `~0.5–2.5 GiB` | Direct `eventId` UUID -> generation lookup (`< 0.5 ms` PK lookup; never grows with 1 Hz telemetry) |

On startup, `ArchiveCatalog.migrate()` is gated by catalog schema version `v5` (and performs a one-time idempotent backfill of `oscar_archive_stream_catalog` when upgrading existing archives), OSCAR reconciles existing `oscar_obs_storage_route` entries for all 25 persisted outputs to `immutable=true`, reclaims empty expired or retired `osg_*` stage partitions, latches `stageLegacyAllowlistedRowsBatch()` once caught up, and drains any pending pre-upgrade summary backfills asynchronously in bounded newest-first batches.

An asynchronous single-worker cycle starts immediately when the database module starts, then runs
every minute. In `PARQUET_PRIMARY`, allowlisted observations route to UTC-aligned, LOGGED 30-minute
staging children. A closed window becomes eligible after the five-minute safety delay. Detector
phenomenon times more than five minutes ahead of PostgreSQL's transaction clock are rejected so a
bad device clock cannot pin a future partition indefinitely. Ingestion always commits PostgreSQL
first and never waits for Parquet work; there is no direct-to-Parquet write path or
one-object-per-observation behavior. The 30 + 5 + 1 + 5 minute nominal window/delay/worker/skew
budget is at most 41 minutes and is required to remain at or below 60 minutes, but it is not a hard
deadline: resource admission, backlog, failure, and retry can delay publication. To catch up
without monopolizing the host, a cycle starts at most two generations, verifies at most two, retires
at most eight complete stage partitions, and stops starting new work after 15 minutes by default;
in-progress publication is allowed to finish safely. The exporter orders eligible unowned rows by phenomenon
time and observation ID and publishes deterministic bounded prefixes of that window. A prefix is
limited by `maximumRowsPerGeneration` (2,000,000 by default) and the lower of the operator's
`maximumUncompressedBytesPerGeneration` setting (2 GiB by default) or one eighth of the configured
DuckDB session memory (32 MiB with the standard 256 MiB session). Remaining rows are published as
same-window revisions during the current or a later cycle. If one row alone exceeds the effective
limit, the cycle fails closed and retains it in the LOGGED stage for operator action.

Before selecting new full-hour work, each cycle reclaims the exact bounds of the oldest eligible
latest-revision failed job (or an export left stale for two hours). This preserves retry identity
for sub-hour jobs produced by earlier releases and clears their durable failure state on upgrade.
An exact retry that has become empty is recorded as `SUPERSEDED`, so it cannot starve later windows.

The exporter uses a read-only PostgreSQL `REPEATABLE READ` transaction and does not update or lock
the selected rows while producing the files. Both `ArchiveExporter` and `nextArchiveWindowStart`
query pruned `osg_*` child tables directly (without `UNION ALL` or `LEFT JOIN obs_datastreams`),
filtering by `o.datastreamid = ANY (ARRAY(SELECT id FROM obs_datastreams ...))` and ordering by
`o.phenomenontime ASC NULLS FIRST, o.id ASC` so PostgreSQL 19 streams straight off
`osg_*_time_id_asc_idx` in 5,000-row pages with **`0.00 MiB` temporary spill** (`12.3×` fewer buffer
hits) into a file-backed DuckDB `1.5.6.0` session via native `DuckDBAppender`, avoiding JDBC
multi-row SQL construction overhead and keeping Java heap bounded. In `PARQUET_PRIMARY` mode,
`OscarTieredObsSystemDatabase.runArchiveCycle()` first drains any pre-upgrade retryable `RAW_GATED`
job, then processes closed 30-minute UTC windows oldest-first by exporting each window's
complementary `RAW_EVENTS` and `RAW_TELEMETRY` generations back-to-back before advancing to the next
window (ensuring every staging child completes both profiles and retires immediately even during
backlog catch-up). Because `RAW_EVENTS` selects the 9 searchable event/summary datastream IDs and
`RAW_TELEMETRY` selects the exact complement of non-event persisted datastream IDs,
every staged row belongs to exactly one profile even if a datastream label is renamed later.
Each generation sorts observations by `(datastream_id, phenomenon_time, result_time, id_value)`,
writes ZSTD Parquet V2, verifies row count, ID range, and (for event profiles) projected columns
through DuckDB, writes a compressed datastream schema snapshot, and publishes the manifest last.
Catalog activation records exact ownership in `oscar_obs_stage_owner` via bounded `5,000`-row
`UNNEST + sha256` batches (zero temporary tables) and requires the owned count
and UUID set to equal the manifest. After every row in a stage child has an active, single-connection
`verifyHotColdParity()`-verified owner, the worker re-hashes the authoritative Parquet objects,
transactionally detaches and drops the complete child, clears its temporary ownership entries, and
seals fully retired generations. PostgreSQL therefore performs no large row-wise raw-data delete in
`PARQUET_PRIMARY` mode.

Normal reads merge PostgreSQL staging and all catalog-authorized Parquet generations. PostgreSQL
wins during the brief verified transition when the same ID exists in both tiers. Archived updates are stored as small
PostgreSQL overlays, and archived deletes become PostgreSQL tombstones; immutable Parquet files are
not rewritten for individual mutations. If a live datastream schema is no longer present, the
generation's schema snapshot is used to decode its observations.

### Split-at-Export & Event-Only Multi-Tier Compaction

Measured 50-lane live production traffic on Ubuntu Server 24.04/26.04 LTS (`~165k` persisted rows per 30-minute window after moving `dailyFile` to `liveOnlyOutputNames`, down `~35%` from `255.6k`) is sharply bimodal:

| Workload Tier | Streams | Measured 50-Lane Volume (`6`-Lane Type A) | Typical Query Pattern | Storage Strategy |
| :--- | :--- | :--- | :--- | :--- |
| **High-rate telemetry, status & mobile (`RAW_TELEMETRY`)** | 16 streams: `gammaCounts`, `gammaThreshold`, `neutronCounts`, `connectionStatus`, `occupancyStatus`, `emlScanContextual`, `emlContextual`, `setupGamma`, `setupNeutron`, `speed`, `backgroundReport`, `foregroundReport`, `status`, `location`, `KromekDetectorRadiometricsV1Report`, `KromekSerialRadiometricStatusReport` | **`~98.1%` of persisted rows** (`~7.9M` rows/day, `~165k` rows per 30-min window on 50 lanes; `dailyFile` adds `0` rows via `liveOnlyOutputNames`) | Narrow 15-second to 5-minute lane-inspection windows (`1–2` files opened) | **Write-once Parquet V2 + Deduplicated Stream Sets & Sparse Catalog Rows** (`archive_version = 2`, 11 base columns, `ROW_GROUP_SIZE = 65536`, `effectiveTelemetryExportUncompressedBytes = 128 MiB` at `256 MiB` DuckDB limit, `ocr_bloom = NULL`). **Exactly `1` file per 30m window (`48` files/day), `1.0x` write amplification, NEVER rewritten.** All-zero non-spatial streams (~99.93%) are omitted from `oscar_archive_schema` and deduplicated into `oscar_archive_stream_set` (4-byte `telemetry_stream_set_id` FK), while faulted/GPS streams keep sparse `oscar_archive_schema` rows. |
| **Searchable events & summaries (`RAW_EVENTS` -> `DAILY_EVENTS` -> `MONTHLY_EVENTS`)** | 9 streams: `occupancy`, `alarm`, `adjudication`, `report`, `vehicleOcr`, `emlAnalysis`, `tamper`, `siteStatistics`, `nationalSummary` | **`~1.9%` of persisted rows** (`156.9k` rows/day, **`7.0 MiB/day` raw -> `~1.5–2.0 GiB/yr` compacted**)<br>*(6-lane: `17.3k` rows/day, `1.0 MiB/day` raw -> `~0.25–0.36 GiB/yr` compacted)* | Multi-week/multi-year Event Log, Dashboard, OCR container search, and adjudication queries | **Parquet V2 + Bloom + Event-Only LSM Compaction** (`archive_version = 2`, 20 columns = 11 base + 9 pre-extracted projected scalar columns `ocr_norm`, `occ_obs_id`, `event_id`, `adj_code`, `adj_count`, `gamma_alarm`, `neutron_alarm`, `max_gamma`, `max_neutron`, Split-Block Bloom filters at `0.01` FPR, 26 `oscar_archive_schema` summary counters, selective 256-byte `ocr_bloom` + `[ocr_min_norm, ocr_max_norm]` on `vehicleOcr`). |

Re-compacting `1 Hz` telemetry creates `2.0x` write amplification (`~560–680 GiB` of unnecessary NVMe rewrites over 10 years on 50 lanes), heavy background CPU/disk/WSL 2 `9p` I/O contention, and zero query-latency gain for 15-second event charts. Splitting at export time (and keeping `"dailyFile"` in `liveOnlyOutputNames`, eliminating `-35.4%` of telemetry rows and `~250 GiB` of 10-year Parquet writes) leaves telemetry permanent at `1.0x` write amplification while `ArchiveCompactionManager` compacts ONLY the compact `~1.9%` event tier:

1. **Tier-1 Live 30-Minute Split Export (`RAW_EVENTS` + `RAW_TELEMETRY`, `archive_version = 2`):**
   Keeps live PostgreSQL `osg_*` staging bounded under the `< 60` minute SLO while immediately
   giving recent `RAW_EVENTS` full Parquet V2 projected columns, Split-Block Bloom filters
   (`ROW_GROUP_SIZE = 8192`), and catalog OCR Bloom pruning before Day-1 compaction even runs.
2. **Tier-2 Day-1 Event Compaction (`RAW_EVENTS` -> `DAILY_EVENTS`, `archive_version = 2`):**
   Once a prior UTC day's `RAW_EVENTS` generations have both `window_end <= now - 2h` and
   `activated_at <= now - 2h` (with zero active retention holds, deletion plans, or unretired stage
   partitions), `ArchiveCompactionManager` compacts those `48` tiny event files (`~60 KiB` each)
   into `DAILY_EVENTS` (`ROW_GROUP_SIZE = 8192`, `~1.8 MiB` ZSTD on 50 lanes), folding settled
   `oscar_obs_overlay` rows (`updated_at <= now - 2h`) and recomputing exact summary counters,
   `oscar_obs_latest`, and `oscar_event_locator` mappings under 576-bit SHA-256 multiset parity.
3. **Tier-3 Mature Monthly Event Consolidation & Per-Part Defragmentation (`DAILY_EVENTS` -> `MONTHLY_EVENTS`, `archive_version = 2`):**
   Fifteen days after a UTC calendar month closes (with `DAILY_EVENTS.activated_at <= now - 7d`),
   OSCAR consolidates that month's `DAILY_EVENTS` files into `date=YYYY-MM-01/profile=MONTHLY_EVENTS/`
   (`ROW_GROUP_SIZE = 16384`, `~12` event files/year instead of `17,520`), and independently
   defragments any single `MONTHLY_EVENTS` part that accumulates `>= 64` settled overlays (`>= 7d` old).
4. **Explicit Rollover Ceilings, Bounded Memory, & Disjoint Windows:**
   Every compacted `DAILY_EVENTS` and `MONTHLY_EVENTS` part enforces explicit rollover ceilings
   (`effectiveCompactionPartMaxRows() = 1,000,000` rows and
   `effectiveCompactionPartUncompressedBytes() = 192 MiB` uncompressed = `~16–32 MiB` ZSTD Parquet,
   with a `2x` hard cap for pathological equal-timestamp bursts). Overlapping source generations are
   grouped (`clusterOverlappingSources`), streamed in `50,000`-row chunks, and spilled through
   `DuckDbResourcePolicy.ScratchDirectory` so JVM heap stays `< 20 MiB` and at most `1` DuckDB
   session is held at any instant. Rollovers cut on strict `phenomenon_time` boundaries so multi-part
   days or months receive strictly disjoint `[window_start, window_end)` intervals, preserving
   temporal catalog pruning and independent per-part defragmentation.
5. **Online-Backup Safety, Legacy Read-Only Compatibility, & Stale `.partial` Self-Healing:**
   Superseded event generations transition atomically to `DELETING` with `row_count = 0` and remain
   on disk for `compactionUnlinkGraceMinutes` (default `15` minutes) plus zero active reader pins so
   online `pg_basebackup` snapshots remain race-free. Legacy `3.11.x` `RAW_GATED` and pre-split
   `DAILY_TELEMETRY` generations remain transparently readable via `union_by_name = true` without
   triggering an upgrade rewrite storm. During `drainDeletingGenerations`, when no `EXPORTING` job
   is active, `sweepStaleUnregisteredPartials` removes unregistered `.partial` artifacts older than
   `2` hours (`7200` seconds) and prunes empty `profile=` / `date=` directories (failing closed on
   any UUID present in `oscar_archive_generation`) so `oscar.sh archive verify` stays self-healing.

#### Projected 50-Lane Steady-State Footprint (1-Year, 5-Year & 10-Year Horizon)

| Metric | Legacy Unsplit (`RAW_GATED` 30m) | `4.0.3 (Beignet)` Split-at-Export + Sparse Catalog + Live-Only `dailyFile` + Zero-Spill (Measured & Projected) |
| :--- | :--- | :--- |
| Telemetry write amplification & PG temp spills | `1.0x` (or `2.0x` if re-compacted); `~128 MiB/30m` PG spill (`~22.4 TB` / 10 yrs) | **`1.0x` (written once, never rewritten — saves `~560–680 GiB` rewrites) + `0.00 MiB` PG temp spill (saves `~22.4 TB` NVMe spill writes over 10 yrs)** |
| Event files per year (50 lanes) | `17,520` mixed files/year | **`~12` `MONTHLY_EVENTS` + `~30` `DAILY_EVENTS` + `<= 48` `RAW_EVENTS`** |
| Event files over 5 / 10 years (50 lanes) | `87,600` / `175,200` mixed files | **`~60` (`~8–10 GiB`) / `~120` `MONTHLY_EVENTS` (`~15–20 GiB` ZSTD total, all Bloom-indexed; `<= 198` event catalog rows via `EVENT_QUERY_PROFILES`)** |
| Telemetry files per day / 10-yr size (50 lanes) | `66–141` size-capped fragments/day | **`48` right-sized `3.25 MiB` `RAW_TELEMETRY` files/day (`156 MiB/day`, `~56 GiB/yr` measured -> `~560–680 GiB` over 10 yrs; `~54–66 GiB` over 10 yrs on 5 lanes, `-35.4%` rows via live-only `dailyFile`)** |
| `oscar_archive_schema` annual / 10-yr growth | High churn + dead-tuple bloat (`~18–36 GiB` / 10 yrs pre-`4.0.3`) | **Sparse-signal telemetry + `oscar_archive_stream_set` (`-99.9%`): `1.27 MiB/yr` (`~13–25 MiB` over 10 yrs on 50 lanes; `< 5 MiB` over 10 yrs on 5–6 lanes)** — fits permanently inside `shared_buffers`, with `ocr_bloom = NULL` on telemetry, bloat-gated nightly reindex `>= 256 MiB`, and chunked `ANY(?::uuid[])` at `<= 2,048` |
| Certified 50-lane latencies (`236.1M`-row staging / live 50L) | `40–150 ms` latest/cold; `329 s` `StatisticsOutput`; `580 ms` `off=1.5M` | **`12.2–28.1 ms` ConSys p50 (`15.5–31.7 ms` p95), `39.91×` Nginx gzip, `11.0 ms` live `dailyfile-slice`, `265–332 ms` O(1) across `1.747M` alarms (`off=405..1.5M`), `26 ms` scoped `off=300`, `17 s` 31-day `StatisticsOutput`** |

#### Developer Anti-Regression Rules for Summary Pushdown & Cold Queries

When extending CQL filters, statistics, reports, or Parquet archive code:

- **Keep CQL strings and summary counters in strict lockstep:** Every CQL predicate executed by
  `StatisticsOutput` or `ReportDataAggregator` over high-volume streams (`gammaCounts`,
  `neutronCounts`, `occupancyStatus`, `alarm`) must resolve to an exact
  `JsonCqlEvaluator.SummaryCounterSpec` populated by both `ArchiveCatalog` and
  `ArchiveCompactionManager` and covered by unit tests in `TestArchiveLifecycleInvariants`. Even a
  single string mismatch (such as `"Fault - Neutron"` vs `"Fault - Neutron High"`) breaks summary
  pushdown for the entire `OR` filter (`faultCQL`), triggering 5-minute DuckDB full scans of 30 days
  of telemetry.
- **Guard nullable upgrade columns & keep `migrate()` / startup $O(1)$ (`< 60 s` datastore timeout):**
  Any new nullable column added to `oscar_archive_schema` must use
  `COALESCE(s.<col>, COALESCE(s.row_count, 0))` as its `upperBoundExpr` and
  `(s.summary_populated AND s.<col> IS NOT NULL)` as its `exactReadyExpr`.
  Because `ModuleRegistry.loadAllModules` enforces a hard `60-second` datastore
  startup timeout, **never** run unbounded full-table `UPDATE oscar_archive_schema`
  or multi-generation DuckDB scans synchronously inside `ArchiveCatalog.migrate()`
  or `OscarTieredObsStore` startup: gate inline backfills to `<= 64` generations
  and drain larger multi-week/multi-year upgrades newest-first in bounded committed
  batches (`backfillPendingSchemaUpgradeColumnsBatch(128)` combining schema-blob
  zero-fills into one pass per batch, then targeted DuckDB
  `read_parquet(..., filename=true, union_by_name=true)` registered in
  `DuckDbResourcePolicy.AdmissionController.isBackgroundCountOperation`) on the
  `oscar-base-summary-backfill` daemon thread, latching completed phases via the additive
  `summary_backfill_flags` bitmask on `oscar_archive_generation` (`SCHEMA_VERSION = 5`, zero
  growing indexes, `< 1 ms` caught-up steady-state probe) and writing compact
  `summary_version = 2` metadata without full-table rescans.
- **Keep DuckDB interactive headroom, overlay maintenance, and PostgreSQL `/dev/shm` bounded:**
  During archive export and background scans, `DuckDbResourcePolicy` reserves one interactive
  DuckDB permit (`activeLifecycleCount` capped below the 2-session global ceiling) so user queries
  are never starved behind background jobs; bloat-gated online `oscar_obs_overlay` maintenance and
  tightened catalog/overlay autovacuum keep hot tables compact without `ACCESS EXCLUSIVE` locks;
  all programmatic `VACUUM` statements emit `VACUUM (ANALYZE, PARALLEL 0)` paired with
  `shm_size: 256m` on `oscar-postgres-1` so PostgreSQL 19 parallel maintenance never exhausts
  Docker's default `64 MiB` `/dev/shm`.
- **Cold-archive telemetry storage-pressure protection (`telemetryPressureEnabled = true`):**
  When archive filesystem usage reaches `85%` (target `80%`), the lifecycle worker reclaims oldest
  write-once `RAW_TELEMETRY` / `DAILY_TELEMETRY` generations older than `365 days` (or `30 days`
  at `>= 92%` critical usage, up to `24` generations/cycle, subtracting pending `DELETING` bytes)
  through reader-pin-safe `DELETING -> drainDeletingGenerations()`, while preserving **100%** of
  `RAW_EVENTS`, `DAILY_EVENTS`, `MONTHLY_EVENTS`, `RAW_GATED`, active `oscar_retention_hold` rows,
  and `oscar_obs_latest`.
- **Version persisted `base_summary_mask` bits:** New `JsonCqlEvaluator.computeSummaryMask` bits
  must be gated behind a version bit (`BIT_MASK_V2 = 1 << 30`) so pre-upgrade persisted masks on
  `oscar_obs_overlay` and `oscar_tombstone` never silently mis-evaluate new predicates.
- **Always pass `union_by_name=true` across mixed generations:** Multi-file DuckDB reads can combine
  11-column (`RAW_GATED`, `RAW_TELEMETRY`) and 20-column (`RAW_EVENTS`, `DAILY_EVENTS`,
  `MONTHLY_EVENTS`) Parquet files in the same batch.
- **Gate `9p`/`drvfs` Parquet staging strictly on `isPathOn9pMount(...)`:** Every DuckDB path
  reading `/var/lib/oscar/archive` must check `ParquetArchiveReader.isPathOn9pMount(...)`: on
  Windows 11 + WSL 2 `9p` mounts, stage into the local Linux `ext4` `operationDirectory` (or
  `Local9pParquetCache`, via 16 KiB bounded reads in `ArchiveExporter.stageToLocalDirectory`) so
  DuckDB native `pread` never hits WSL 2 `9p` `ENOMEM`; on native Linux `ext4`/`xfs`/`zfs` NVMe,
  read the verified archive file directly after symlink-escape checks to avoid `3×–4×` write
  amplification.

For an explicit set of datastreams with `resultTime=latest` and no sparse mutation records, OSCAR
pushes latest-per-stream selection into both tiers before the union. PostgreSQL performs one
backward index probe per requested stream and DuckDB returns one catalog-authorized cold candidate
per stream; the union then chooses the newer candidate. The PostgreSQL probe treats a null result
time as older than every non-null result time and uses the greatest observation ID as the stable
tie-breaker, matching the cold reader and final union without scanning the stream's history. The
fallback deliberately reads the full eligible history when overlays or tombstones exist, because
dropping an invalidated newest row must reveal the preceding observation rather than incorrectly
reporting no state. The Viewer (`useLaneHealth`) batches health requests at 50 stream IDs with
`document.visibilityState === "hidden"` polling guards, avoiding waterfall bursts while keeping lane
status updates crisp across 50 lanes.

DuckDB `1.5.6.0` is embedded in OSCAR for archive reads. There is no required FDW, archive server,
or external query service. An exported generation can also be inspected with ordinary DuckDB or other
Parquet tools; see [Archive format](ARCHIVE_FORMAT.md).

Every embedded DuckDB connection—export, post-write verification, activation staging, hot/cold
parity, cold result streaming, metadata scans, and counts—uses the same bounded
resource policy. The 4.0.0 production defaults are 256 MiB of DuckDB memory, two worker threads,
and 4 GiB (`4,096 MiB`) of spill per operation, with at most two embedded sessions admitted
process-wide. Inside that hard 2-session cap, `DuckDbResourcePolicy` maintains a bounded 2-slot
reusable read-session pool (`90 s` idle TTL) for interactive and background cold reads, automatically
discarding and recreating any session that encounters cancellation, `SQLException`, or dirty temp
state while keeping export and compaction writes on dedicated `openFileBacked(...)` sessions. A
fair first-in/first-out gate waits up to 30 seconds and then fails busy; all independently
configured archive stores share the gate, and the smallest cap registered by an active or waiting
store governs admission. This prevents overlapping queries and background jobs from multiplying
the per-session native-memory and spill envelopes without bound. Each admitted operation receives
a new unguessable child beneath `/var/lib/oscar/duckdb-tmp`; the connection is closed before that
child is recursively removed. The first embedded DuckDB session in a process also acquires and
holds an operating-system lease at `/var/lib/oscar/duckdb-tmp/.oscar-duckdb.lock`. The lease is a
real, non-symbolic-link regular file with POSIX mode `0600`; it prevents a second process or
classloader from treating live operation directories as abandoned. While holding that lease,
first-open recovery removes only direct child directories whose names match OSCAR's canonical
`<operation>-<lowercase UUID>` form. It never follows symbolic links or removes unrelated entries.
Streaming archive readers check cancellation between rows as well as cancelling the active JDBC
statement, so shutdown can interrupt both a blocked DuckDB call and result iteration. A hard process
failure can leave operation children, but the next successful owner reclaims those recognized
children before opening a session.
OSCAR rejects a scratch root that contains, equals, or is contained by the immutable archive root.
On POSIX filesystems both the scratch parent and operation child must be mode `0700`; the lease must
be mode `0600`. Existing broader permissions are rejected instead of silently changing
administrator-managed permissions. The
Linux container used on both Ubuntu and Windows supplies these POSIX semantics. A non-container,
non-POSIX embedding must enforce an equivalent owner-only ACL. The spill directory is excluded
from coordinated backups. Because that exclusion is deliberately exact, the only permitted scratch
path inside persistent `/var/lib/oscar` state is `/var/lib/oscar/duckdb-tmp`; a custom scratch path
must be outside `/var/lib/oscar` and remain disjoint from the archive.

### Direct daily-file journal

Rapiscan data is journaled before CSV parsing, RS350 N42 data before XML normalization/parsing, and
Aspect data immediately after its register snapshot is rendered. Each record is appended
synchronously to its lane's `.open` segment as a length, CRC32C, timestamp, and exact UTF-8 payload.
The default durability bounds are one second, 128 records, or 1 MiB between forces, whichever is
reached first.

Driver capture is enabled and required by default. If the journal service cannot start, a required
driver does not start. If a required append fails, the driver stops its reader instead of silently
continuing without the source record. At day rollover, the service publishes the legacy CSV and a
SHA-256 manifest atomically and marks the ledger `PUBLISHED` only after both verify.

Journal service readiness is independent of historical backlog size. Current-day crash recovery is
performed before that lane's first new append; older days are recovered in bounded background
batches, including for lanes already receiving a newer day. Complete durable publications are not
re-rendered during a normal restart, avoiding the prior startup CPU/I/O spike and RPM timeout race.

Because `"dailyFile"` is configured in `archive.liveOnlyOutputNames: ["dailyFile"]`,
`OscarTieredObsStore.add()` short-circuits `dailyFile` observations in `O(1)` before `BigId`
allocation, JSON serialization, or PostgreSQL writes (`0` PostgreSQL rows, `0` WAL, `0` Parquet
rows), while `DataStreamTransactionHandler` continues publishing live `dailyFile` events over ConSys
MQTT to `OccupancyWrapper` and connected browsers. For both today's live unsealed journal and
historical published days, `DailyFileJournalService` serves authenticated range slices via
`GET /sensorhub/buckets/dailyfiles/dailyfile-slice` (`~11 ms` live latency), and OSCAR Viewer's
`DailyFileMessage.tsx` silently falls back to `/buckets/dailyfiles/dailyfile-slice` whenever ConSys
returns `0` persisted rows, merging the newest 15 live-today journal lines behind live MQTT streams
with zero console noise.

The full journal contract is maintained in the modules repository at
[`include/osh-oakridge-modules/docs/daily-file-journal-v1.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/daily-file-journal-v1.md).

### Five-frame retained media

With the standard zero-day retention age, a completed camera clip is immediately eligible and is
processed asynchronously by the next bounded retained-media lifecycle cycle. It is decoded and
sampled at `FIRST`, `QUARTER`, `MIDDLE`, `THREE_QUARTERS`, and `LAST`. The five selections must be
distinct decoded frame ordinals. Each output is an opaque baseline sRGB JPEG; default quality is
85. Frames are written, forced, decoded and verified independently, then a typed manifest is
published as the set's commit marker.

The manifest lane identity is always the containing OSH lane-system UID
(`urn:osh:system:lane:*`), not the child RPM UID that owns the occupancy datastream. Resolution
walks the standard OSH system-parent relationship supplied by the active datastore and fails closed
if no authoritative lane is available; OSCAR does not publish an `unknown-lane` or child-system
substitute.

New OSCAR camera recordings are published only after at least five video packets have been muxed.
If an alarm ends sooner, the recorder collects a bounded post-roll before closing its hidden
partial. This preserves the distinct-frame evidence contract without lengthening the occupancy.

The source MP4 is kept for 24 hours by default after successful publication. A later idempotent pass
deletes it only if the complete media set still verifies and no hold is active. A corrupt clip, a
legacy or externally supplied clip with fewer than five decoded frames, or any write/verification
failure leaves the MP4 intact.
The occupancy's legacy `videoPaths` value is not rewritten. The Viewer asks the authenticated media
API for the five-frame set and falls back to legacy video playback on `404`. Before decoding images,
the Viewer applies a 1 MiB streaming catalog limit plus bounded camera-count, frame-byte, dimension,
pixel, and event-wide budgets. Asset bodies are also stopped at their manifest byte limit. It
then fetches only each camera's selected frame and admits at most three frame requests concurrently,
so an event with several cameras does not create an eager memory or network burst.

The complete media contract is maintained at
[`include/osh-oakridge-modules/docs/retained-media-v1.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/docs/retained-media-v1.md).

## Integrity and failure boundaries

The storage layers use the same publication pattern:

1. Write a hidden or `.partial` object in the destination directory.
2. Force file contents to stable storage.
3. Reopen and verify structure, counts, dimensions, or checksum as appropriate.
4. Rename into place; daily-file and media stores require same-directory atomic rename.
5. Publish the manifest or catalog transition last.

Incomplete files are therefore not normal read candidates. Complete corruption is fail-visible:
the system preserves the original source or staging data and records/logs the failure. Archive readers
also verify a Parquet object's SHA-256 before first use in the process. Operators must investigate a
missing or mismatched catalog object; they must not remove its catalog row to hide the error.

## Performance characteristics

The design reduces the two largest historical sources of PostgreSQL work: individual insert
transactions/range-trigger updates and indefinite storage of high-frequency detector counts.
Batching lowers transaction and WAL overhead, while Parquet provides columnar compression and
min/max row-group pruning for bounded archive searches. Event, adjudication, reporting, and recent
telemetry workflows remain on the hot path.

Archiving and media conversion are intentionally background work and still consume CPU and I/O.
Each archive generation is bounded, and a catch-up cycle starts no more than two generations or 15
minutes of new work by default; parity verification is bounded at two generations and physical
stage retirement at eight partitions per cycle. Media extraction decodes one source twice to make time-positioned,
independently decodable JPEGs. Provision spare capacity and measure the site under
its real lane/camera rate before accepting whole-stage retirement. See
[Storage operations](STORAGE_OPERATIONS.md#capacity-and-performance-monitoring).
The media scanner opens its PostgreSQL reads inside a worker-scoped cancellation boundary and
checks interruption between bounded maintenance entries. A supported stop therefore cancels only
that scanner's statements and waits for its thread to finish before PostgreSQL is stopped.

## Security and privacy

Detector observations, vehicle/alarm images, adjudications, reports, and daily records may be
sensitive operational data. Apply the same access, retention, incident-response, and legal-hold
policy to hot, cold, exported, and backup copies.

- The archive directory is a long-lived service bind. The opt-in backup directory is an
  administrator-owned host root used only through scoped one-shot helpers. Preserve any legacy WAL
  root without mounting it into PostgreSQL. Restrict host access and include the applicable roots in
  disk encryption, monitoring, and endpoint protection.
- The retained-media API is authenticated, read-only, enforces the `videos` bucket GET permission,
  and does not expose internal job/catalog paths. It is not a public image server.
- Deployment credentials and TLS private material are encrypted in a coordinated backup with
  AES-256-CBC/PBKDF2. The encrypted `secrets/` payload contains a recovery copy of the backup-key
  file, but there is no usable plaintext key in the backup: an independently protected external
  copy is still required to decrypt that payload.
- Parquet exports and copied JPEGs are intentionally portable. A copy outside OSCAR no longer has
  OSCAR authorization controls; encrypt it, control recipients, and record its destruction.
- Do not include secrets, full manifests, raw records, or images in ordinary support tickets or
  unredacted diagnostic bundles.

## 4.0.0 clean-start baseline & forward compatibility boundary

OSCAR 4.0.3 establishes the permanent clean-start storage profile:

- `OscarTieredObsSystemDatabaseConfig` with exclusive `PARQUET_PRIMARY` (`StorageMode.HOT_RETENTION`
  is `@Deprecated` and fails closed at startup), sequential IDs, batched commit-durable PostgreSQL
  staging across the **25** persisted outputs, and `liveOnlyOutputNames: ["dailyFile"]`;
- zero-temp-table `UNNEST + sha256` stage ownership activation, zero-spill `osg_*_time_id_asc_idx`
  export streaming, and catalog schema `v5` with content-addressed `oscar_obs_schema_catalog`;
- a required direct daily-file journal (`DailyFileJournalService`) serving both live unsealed today
  and historical published CSVs via `/buckets/dailyfiles/dailyfile-slice`;
- exact-five JPEG retained media rather than keyframe-only MP4 reduction; and
- native versioned PostgreSQL 19.0 + PostGIS 3.7.0 (`PGDATA=/var/lib/postgresql/19/docker`,
  `--data-checksums`, `wal_compression=lz4`, `archive_mode=off`, zero anonymous volumes), an
  external Parquet archive bind, and optional continual/occasional USB NVMe or single-snapshot
  backups.

The legacy occupancy `videoPaths` field, legacy daily CSV syntax, OSH identities, and read-only
compatibility with historical `RAW_GATED` and `dailyFile` Parquet generations (`union_by_name=true`)
are retained, and `TieredArchiveConfig.validate()` automatically upgrades unmodified pre-`4.0`
26-output `config.json` lists in memory at startup. Natural-key verification uses the
same `COALESCE` expressions as the unique index, including for null fields, so PostgreSQL generic
prepared plans can probe the complete key instead of scanning every row for a datastream.
Exact natural-key replays are no-ops, while corrected values retain the original OSH observation
ID. If the observation is already archive-owned, OSCAR writes the correction to the immutable
generation's PostgreSQL overlay—both during the brief verified staging transition and after the staging child has been dropped—
instead of modifying Parquet or inserting a duplicate hot identity.

Early pre-`4.0` pilot deployments (`3.5`–`3.12`) perform a one-time clean `oscar init` installation
onto `4.0.0`, after which every `4.0.0 -> 4.x -> 5.x` release — including future PostgreSQL major
versions — upgrades cleanly in place. For a pre-`4.0` pilot system whose history must be preserved,
keep the prior pilot read-only, export required records separately, and initialize a clean `4.0.0`
deployment. The staged rollout in [Storage operations](STORAGE_OPERATIONS.md#production-rollout)
validates whole-partition retirement only after archive parity and a restore drill pass.
