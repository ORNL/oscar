# OSCAR Storage Engine Code Map (`PARQUET_PRIMARY` Internals)

This engineering code map indexes the four core Java classes that implement OSCAR's 10-year, 50-lane `PARQUET_PRIMARY` tiered storage engine inside [`ORNL/osh-addons`](https://github.com/ORNL/osh-addons) (`include/osh-addons/persistence/sensorhub-datastore-postgis/src/main/java/org/sensorhub/impl/datastore/postgis/`):

1. [`archive/ArchiveCatalog.java`](https://github.com/ORNL/osh-addons/blob/OSCAR/persistence/sensorhub-datastore-postgis/src/main/java/org/sensorhub/impl/datastore/postgis/archive/ArchiveCatalog.java) (`~1,574` lines facade + `9` package-private collaborators: `ArchiveCatalogLocks`, `ArchiveCatalogMigration`, `ArchiveCatalogActivation`, `ArchiveCatalogCandidateQueries`, `ArchiveCatalogBackfill`, `ArchiveCatalogSchemas`, `ArchiveCatalogMutations`, `ArchiveCatalogSummaries`, `ArchiveCatalogCompaction`) — PostgreSQL catalog DDL, advisory locks, streaming activation, sparse telemetry stream sets, summary/spatial candidate pruning, overlays, tombstones, retention holds, and compaction swaps.
2. [`store/obs/OscarTieredObsStore.java`](https://github.com/ORNL/osh-addons/blob/OSCAR/persistence/sensorhub-datastore-postgis/src/main/java/org/sensorhub/impl/datastore/postgis/store/obs/OscarTieredObsStore.java) (`~1,018` lines facade + `8` package-private collaborators: `OscarTieredObsWritePath`, `OscarTieredObsWindowSelection`, `OscarTieredObsReadPath`, `OscarTieredObsLazyStreaming`, `OscarTieredObsIterators`, `OscarTieredObsMetadata`, `OscarTieredObsMutations`, `OscarTieredObsCounting`) — Tiered `IObsStore` facade coordinating live-only short-circuits, direct child-partition batch writes, lazy hot+overlay+cold merging, exact tiered counts, point/filtered mutations, and background summary backfills.
3. [`archive/ParquetArchiveReader.java`](https://github.com/ORNL/osh-addons/blob/OSCAR/persistence/sensorhub-datastore-postgis/src/main/java/org/sensorhub/impl/datastore/postgis/archive/ParquetArchiveReader.java) (`~818` lines facade + `6` package-private collaborators: `ParquetGenerationPinRegistry`, `Local9pParquetCache`, `ParquetClusterSlicer`, `ParquetCqlCountEngine`, `ParquetObjectVerifier`, `ParquetQueryCursors`) — SHA-256-verified Parquet reader, DuckDB query planning, `9p`-only local cache staging, `O(N log N)` overlapping cluster slicing, generation pinning, and overlay-fingerprinted CQL count caching.
4. [`builder/filter/JsonCqlEvaluator.java`](https://github.com/ORNL/osh-addons/blob/OSCAR/persistence/sensorhub-datastore-postgis/src/main/java/org/sensorhub/impl/datastore/postgis/builder/filter/JsonCqlEvaluator.java) (`~3,527` lines) — CQL2-to-SQL summary counter compiler (`SummaryCounterSpec`), DuckDB exact/prefilter pushdown, `BIT_MASK_V2` summary bitmask evaluator, OCR Bloom & WGS-84 spatial extractor, and compiled in-memory JSON matcher.

> **Characterization-Guarded Modular Decomposition (`v4.5.23`):** These classes have been battle-tested across 6 Round-2 10-year 50-lane Btrfs torture phases (`175k+` generations, `~10M` occupancies, `532k+` permanent adjudications, `0.00 MiB` PostgreSQL temp spill, `~13–25 MiB` 10-year `oscar_archive_schema` footprint) and live dual-host Ubuntu + Windows WSL 2 soaks. In `v4.5.23` (`ORNL/osh-addons#56`), `ArchiveCatalog`, `OscarTieredObsStore`, and `ParquetArchiveReader` were incrementally decomposed into package-private single-responsibility collaborators guarded by dedicated characterization tests (`TestArchiveCatalogCharacterization`, `TestOscarTieredObsStoreCharacterization`, `TestParquetArchiveReaderCharacterization`) while preserving every lock, stream-closure, SQL literal, and catalog invariant verbatim. Use this map to navigate straight to the exact method and collaborator.

For high-level design rationale and operator workflows, pair this document with [`STORAGE_ARCHITECTURE.md`](STORAGE_ARCHITECTURE.md), [`DATA_LIFECYCLE.md`](DATA_LIFECYCLE.md), [`ARCHIVE_FORMAT.md`](ARCHIVE_FORMAT.md), and [`STORAGE_OPERATIONS.md`](STORAGE_OPERATIONS.md).

---

## 1. End-to-End Write, Export, Compaction & Lazy Read Flow

```mermaid
flowchart TD
    subgraph WritePath["1. Hot Ingestion Path (1 Hz / 50 Lanes)"]
        Add["OscarTieredObsStore.add()"] --> LiveOnly{"In archive.liveOnlyOutputNames?<br/>(e.g. dailyFile)"}
        LiveOnly -- Yes --> ShortCircuit["O(1) No-Op (0 PG/WAL/Parquet rows)<br/>MQTT live + DailyFileJournalService"]
        LiveOnly -- No --> BatchFlush["PostgisBatchObsStoreImpl flush<br/>beforeObservationWrite() -> prepareWriteBatch()"]
        BatchFlush --> StageChild["Direct multi-row INSERT INTO osg_*<br/>30-min LOGGED stage partition<br/>(ONLY oscar.obs stays ~52 singleton rows)"]
    end

    subgraph ExportPath["2. Zero-Spill Split-at-Export (5 min after window close)"]
        StageChild --> Claim["ArchiveLifecycleManager -> ArchiveCatalog.claimJob()"]
        Claim --> Export["ArchiveExporter.exportWindow()<br/>Direct pruned osg_* query on osg_*_time_id_asc_idx<br/>File-backed DuckDB 1.5.6.0 + native DuckDBAppender<br/>(0.00 MiB PG temp spill)"]
        Export --> RawTel["RAW_TELEMETRY (16 streams, 11 cols)<br/>Write-once, 1.0x amp, NEVER compacted"]
        Export --> RawEvt["RAW_EVENTS (9 streams, 20 cols + Bloom)<br/>9 projected scalar cols + ocr_bloom"]
        RawTel --> Activate["ArchiveCatalog.activate()<br/>Single-pass ArchiveStreamStatsAccumulator<br/>5,000-row UNNEST + sha256 parity (0 temp tables)<br/>oscar_archive_stream_set + sparse oscar_archive_schema<br/>+ oscar_archive_stream_catalog + oscar_obs_latest"]
        RawEvt --> Activate
        Activate --> Retire["ImmutableObservationStageManager.retireVerifiedPartitions()<br/>Verify parity + SHA-256 -> DETACH & DROP osg_* in O(1)"]
    end

    subgraph CompactPath["3. Event-Only Multi-Tier Compaction"]
        RawEvt --> DailyEvt["ArchiveCompactionManager.compactUtcDay()<br/>RAW_EVENTS + settled overlays (>=2h) -> DAILY_EVENTS<br/>(Day-1, chunk-spilled ScratchDirectory)"]
        DailyEvt --> MonthlyEvt["consolidateUtcMonth() / defragmentMonthlyGeneration()<br/>DAILY_EVENTS -> MONTHLY_EVENTS (Month+15d)<br/>Defrag when >=256 settled overlays (>=7d)"]
        MonthlyEvt --> Swap["ArchiveCatalog.activateCompactionSwap()<br/>Atomic swap + 15m DELETING unlink grace<br/>drainDeletingGenerations()"]
    end

    subgraph ReadPath["4. Lazy Tiered Read & Exact Count Path"]
        Query["selectEntries() / countMatchingEntries()"] --> CqlPlan["JsonCqlEvaluator.summaryCounterSpec()<br/>+ extractSpatialBounds() + extractOcrGenerationMatcher()"]
        CqlPlan --> CatalogPrune["ArchiveCatalog<br/>loadVerifiedColdLatestByDataStream (O(1))<br/>selectSummaryMatchedCandidates / candidatesNextChunk<br/>pruneDisjointSpatialGenerationsAndStreams"]
        CatalogPrune --> ZeroDuck{"Exact SQL summary /<br/>hot-only / latest hit?"}
        ZeroDuck -- Yes --> FastReturn["Return in < 1–50 ms (0 DuckDB sessions)"]
        ZeroDuck -- No --> LazyOpen["OscarTieredObsStore.lazyStream()<br/>Defers DuckDB permit until cold iteration"]
        LazyOpen --> Reader["ParquetArchiveReader<br/>DuckDbResourcePolicy (max 2 sessions, 2-slot read pool)<br/>9p-only Local9pParquetCache + sliceWideCluster<br/>Overlay-fingerprinted CqlGenerationCountKey"]
        Reader --> Merge["MergingIterator + MutationFilteringIterator<br/>Hot osg_* + oscar_obs_overlay + oscar_tombstone + Cold Parquet"]
    end
```

---

## 2. Core PostgreSQL Catalog Tables & Bounded Indexes

Every catalog table is maintained by `ArchiveCatalog.migrate()` (currently `v5`-gated) and `ImmutableObservationStageManager.initialize()`. **None** of these tables create growing B-tree or GIN indexes over unbounded observation JSON payloads:

| Table | Purpose & 10-Year Growth Profile | Key Indexes / Notes |
| :--- | :--- | :--- |
| `oscar_archive_job` | Export/compaction job state machine (`EXPORTING`, `ACTIVE`, `FAILED`, `SUPERSEDED`) | `oscar_archive_job_window_revision_idx` (unique per store/profile/window/revision) |
| `oscar_archive_generation` | One row per sealed Parquet file (`~175k` rows at Year 10 / 50 lanes); stores `profile`, `window_start/end`, `min/max_result_time`, `summary_backfill_flags`, `telemetry_stream_set_id`, `telemetry_summary_complete` | `oscar_archive_generation_time_idx`, `oscar_archive_generation_window_idx`, `oscar_archive_generation_window_end_desc_idx` (keyset & `latest`), `*_result_time_idx` |
| `oscar_archive_stream_set` | Content-addressed `(datastream_ids[], schema_sha256s[])` deduplication for write-once `RAW_TELEMETRY` (`~1–5` rows over 10 years) | Referenced by 4-byte FK `telemetry_stream_set_id` |
| `oscar_archive_stream_catalog` | Fixed-size per-datastream cold bounds (`min_window_start`, `max_window_end`, `has_telemetry_profile`, `~1,067` rows at 50 lanes) | Powers `O(1)` cold-latest short-circuit even for 18-month-offline lanes |
| `oscar_archive_schema_blob` | Deduplicated SWE schema JSON keyed by `schema_sha256` (`~50–100` rows) | Avoids repeating schema JSON per generation or overlay |
| `oscar_archive_schema` | Sparse per-(generation, datastream) `26` summary counters + `ocr_bloom` + WGS-84 `min/max_lat/lon`. All-zero non-spatial `RAW_TELEMETRY` streams are omitted (`~99.93%` smaller -> `~13–25 MiB` at Year 10) | `oscar_archive_schema_datastream_idx`; bloat-gated `REINDEX TABLE CONCURRENTLY` above `256 MiB` |
| `oscar_archive_object` / `oscar_archive_id_block` | Relative Parquet/manifest/sidecar paths + SHA-256 + `(min_id, max_id)` point-lookup ranges | `oscar_archive_object_relative_path_idx`, `oscar_archive_id_lookup_idx` |
| `oscar_obs_latest` | One row per datastream holding latest archived observation + `latest_lat/lon/alt` (`~1,067` rows) | Powers `< 0.5 ms` cold `latest` and `selectLatestSpatialPositions` |
| `oscar_event_locator` | Compact `(event_id -> generation_id, observation_id)` index for O(1) UUID lookup | Direct UUID jump without scanning Parquet |
| `oscar_obs_overlay` / `oscar_tombstone` | Retroactive mutations (e.g., cold adjudication `adjudicatedIds`) and logical deletions on sealed generations; folded during `DAILY_EVENTS`/`MONTHLY_EVENTS` compaction | `oscar_obs_overlay_stream_result_idx`, `oscar_obs_overlay_generation_idx`, `oscar_obs_overlay_query_idx`, `oscar_tombstone_generation_idx`, `oscar_tombstone_datastream_idx` |
| `oscar_retention_hold` | Evidentiary/legal holds (`OBSERVATION` or `ARCHIVE_GENERATION`) blocking purge & API removal | `oscar_retention_hold_active_idx`; locked in `SHARE MODE` by removers vs `SHARE ROW EXCLUSIVE` by CLI hold mutations |
| `oscar_obs_storage_route` / `oscar_obs_stage_partition` / `oscar_obs_stage_owner` | `PARQUET_PRIMARY` route allowlist, 30-min `osg_*` child partition registry, and verified archive ownership receipts | `oscar_obs_stage_one_attached_window`; each `osg_*` child is dropped whole after parity |
| `oscar_mutable_stream_counts*` | Trigger-maintained delta/compacted counters for mutable streams remaining in `ONLY oscar.obs` | Keeps mutable stream counts exact without table scans |

---

## 3. Method-by-Method Navigation Maps

Line numbers below correspond to the `ORNL/osh-addons` `OSCAR` branch pinned in OSCAR `4.3.0` (`4.3.x` baseline) and serve as section landmarks.

### 3.1 `ArchiveCatalog.java` (`archive/ArchiveCatalog.java`, `9,980` lines)

| Line Region | Key Methods / Types | Responsibility |
| :--- | :--- | :--- |
| `L102–L248` | `invalidateGenerationCaches`, `invalidateMutationBreakdownCache`, `cachedMaxActivatedWindowEnd` | Process-local epoch-keyed TTL caches for max activated window end, mutation counts, and sidecar schemas |
| `L249–L385` | `lockForActivation`, `lockForMutation`, `lockActiveRemovalHolds`, `requireRemovalAllowed` | PostgreSQL transactional advisory locks (`storeMutationLockKey` exclusive vs shared + sorted `WITH ORDINALITY` per-ID locks) and `oscar_retention_hold` `SHARE MODE` gate |
| `L386–L1190` | `migrate`, `requireRecordedSchemaChecksum`, `migrateLegacyBackupGenerationInventory` | Idempotent `v5`-gated catalog DDL migration, autovacuum reloptions, bounded inline backfill gating (`<= 64` generations), and `oscar_archive_stream_catalog` initialization |
| `L1191–L1347` | `reclaimInterruptedExportingJobsOnStartup`, `nextRetryableJobWindow`, `claimJob` | Crash recovery for stale `EXPORTING` jobs and serialized window job claiming |
| `L1348–L2380` | `activate`, `executeActivationBatches`, `markParquetPrimaryStageOwners`, `stageExportedRows`, `insertGenerationSchemasWithSummariesAndLatest`, `resolveOrCreateStreamSetId`, `upsertArchiveStreamCatalog`, `upsertStreamingLocatorsAndLatest`, `failJob`, `supersedeEmptyJob` | Zero-temp-table streaming activation: single-pass `ArchiveStreamStatsAccumulator`, `5,000`-row `UNNEST + sha256` optimistic verification, content-addressed `oscar_archive_stream_set` dedup, sparse `oscar_archive_schema` writes, and `oscar_obs_latest`/`oscar_event_locator` upserts |
| `L2403–L3061` | `candidates`, `candidatesForObservationIds`, `candidatesPotentiallyNewerThanResultTime`, `candidatesInitialClusters`, `candidatesNextChunk` | Time/profile/ID-block candidate generation selection plus lazy `32–64`-generation keyset chunking (`CandidateCursor` / `CandidateChunk`) over `oscar_archive_generation_window_end_desc_idx` |
| `L3062–L3200` | `reindexMutableTables`, `compactDrainedParentTable`, `deduplicateSingletonParentRows` | Bloat-gated (`>= 256 MiB`) online `REINDEX TABLE CONCURRENTLY` and parent-table housekeeping |
| `L3201–L4092` | `hasAtMostGenerations`, `backfillPendingSchemaUpgradeColumnsBatch`, `backfillGenerationSummariesBatch`, `backfillExtendedSummaryCountersBatch` | `O(N)` keyset-cursor background upgrade backfills using `summary_backfill_flags` bitmask so steady-state ticks do zero scans |
| `L4093–L4481` | `filterPresentDataStreams`, `dataStreamsWithTelemetryProfiles`, `latestWindowEnd`, `maximumObservationId`, `recordVerification`, `markSealed`, `hasObservationHold` | Stream-presence pruning, verification receipt recording, generation sealing, and hold probes |
| `L4482–L4860` | `schemaReference`, `loadSchemaReferences`, `loadSidecarSchemaMaps`, `readSchemaSnapshotSidecar`, `computeSchemaSha256` | Schema resolution via `oscar_archive_schema_blob` + `oscar_archive_stream_set` with SHA-256-verified `.schemas.json.gz` sidecar fallback |
| `L4861–L5477` | `lookupOverlayOrTombstone`, `overlayWithGeneration`, `upsertOverlaysBatch`, `upsertOverlay`, `isTombstoned`, `countObservationMutationBreakdownCached` | Point and batched overlay/tombstone CRUD + cached mutation-breakdown counters |
| `L5478–L6584` | `loadVerifiedColdLatestByDataStream`, `pruneZeroMatchSummaryCandidates`, `loadSparseCompleteTelemetryGenerationIds`, `selectSummaryMatchedCandidates`, `summarizeColdCandidates` | `O(1)`/`O(log N)` cold `latest` lookup, `2,048`-UUID chunked `ANY(?::uuid[])` summary pruning, sparse `RAW_TELEMETRY` omitted-row semantics, and exact SQL `ColdSummaryPlan` aggregation |
| `L6585–L7463` | `mutatedObservationIds`, `tombstonedObservationIds`, `streamOverlays`, `countMatchingOverlays`, `mutatedObservationIdsByGeneration`, `OverlayCursor`, `tombstoneIfAbsent` | Streaming JDBC overlay cursor (with `JsonCqlEvaluator` PG prefilter pushdown) and idempotent tombstoning |
| `L7470–L7881` | `loadMutatedBaseSummariesByGeneration`, `backfillMutatedBaseSummaries`, `findMutatedGenerationsMissingBaseSummary`, `generationSummaries`, `pruneOcrCandidates` | Mutated-base `BIT_MASK_V2` tracking and `ocr_bloom` + `ocr_min_norm`/`ocr_max_norm` generation pruning |
| `L7882–L8433` | `listGenerationsIntersectingBbox`, `pruneDisjointSpatialGenerations`, `pruneDisjointSpatialGenerationsAndStreams`, `selectLatestSpatialPositions` | Zero-index WGS-84 spatial catalog pruning and latest-position lookup for mobile detectors |
| `L8434–L9880` | `findEligibleUtcDaysForCompaction`, `findEligibleUtcMonthsForConsolidation`, `findEligibleMonthlyGenerationsForDefrag`, `loadSettledOverlaysForFolding`, `activateCompactionSwap`, `listDrainableDeletingGenerations`, `finalizeDeletedGeneration`, `retireOldestUnheldTelemetryGenerationsForPressure` | Event-tier compaction eligibility, atomic multi-part generation swap + overlay folding, `15 m` `DELETING` finalization, and storage-pressure `RAW_TELEMETRY` retirement |

### 3.2 `OscarTieredObsStore.java` (`store/obs/OscarTieredObsStore.java`, `6,397` lines)

| Line Region | Key Methods / Types | Responsibility |
| :--- | :--- | :--- |
| `L272–L497` | `close`, `isParquetPrimary`, `add`, `isLiveOnlyDataStream`, `maintainArchiveLifecycle`, `runCompactionCycle`, `drainDeletingGenerations`, `enforceTelemetryStoragePressure` | Store lifecycle, `O(1)` live-only short-circuit (`dailyFile`), and background lifecycle/compaction entry points |
| `L498–L828` | `archiveWindow`, `beforeObservationWrite`, `executeObservationUpsertBatch`, `afterObservationWriteCommitted`, `updateImmutableDataStreamRanges`, `getStoredPhenomenonTimeHighWater` | Direct child `osg_*` multi-row batched upsert (`~1.49 ms` / 64 rows) and `55 s`-throttled `obs_datastreams` range updates |
| `L829–L1052` | `reconcileProtectedObservations`, `findArchivedNaturalKey`, `isArchiveTombstoned` | Protects archived/tombstoned rows from silent hot-tier natural-key collisions by routing corrections into `oscar_obs_overlay` |
| `L1053–L1261` | `nextArchiveWindowStart`, `measureArchiveCandidates`, `selectArchiveWindowEnd`, `bisectArchiveWindowEnd` | Pruned direct-child next-window discovery and dense/byte-heavy window bisection |
| `L1262–L1718` | `selectEntries`, `selectTieredEntriesWithOffset`, `streamColdBasesWithSkip`, `countPrecedingNonCold`, `selectTieredEntries` | Main query router: offset pushdown, shallow-offset non-cold completeness, `latest` short-circuit, and lazy cold/overlay stream assembly |
| `L1719–L2768` | `streamColdBasesForLatest`, `streamColdBases`, `ChunkedColdCandidateIterator`, `streamColdBasesFromCandidates`, `pruneSpatialCandidatesAndStreams`, `preloadGenerationSchemas`, `streamOverlays` | Lazy keyset-paginated `32–64`-generation cold chunking, spatial pruning, bulk schema preloading, and overlay streaming |
| `L2769–L3196` | `resolveDataStreams`, `resolveFois`, `archiveBounds`, `matchesObservation`, `toLazyObservation`, `LazyArchivedObsData`, `applyLatestAndOrder`, `mergeSorted` | Filter/bounds resolution, lazy SWE `DataBlock` + `phenomenonLocation` decoding (decoding only rows that survive merge/limit), and sorted merge |
| `L3197–L3685` | `resolveAllowedProfilesForQuery`, `lazyStream`, `excludeMutated`, `excludeTombstoned`, `MergingIterator`, `MutationFilteringIterator`, `ClosingLimitIterator` | Profile scoping (`EVENT_QUERY_PROFILES`), deferred cold-stream acquisition (`lazyStream`), batched mutation filtering, and deterministic cursor closure on limit exhaustion |
| `L3686–L4033` | `supportsMetadataScan`, `scanHotMetadata`, `getStatistics`, `StatsAccumulator` | Fast metadata/histogram scans across hot partitions and cold Parquet metadata |
| `L4034–L4654` | `get`, `getColdByPointId`, `put`, `putAll`, `putSingleDirect`, `putBatchDirect`, `resolveColdBasesOutsideTransaction`, `remove`, `flushPendingForMutation` | Point reads (with `ColdPointReadCoalescer`), batched overlay puts (resolving cold bases *outside* the PG write transaction to prevent lock+DuckDB deadlocks), and transactional deletes |
| `L4655–L5728` | `removeEntries`, `RemovalCandidateSpool`, `removeRevalidatedBatch`, `lockHotLogicalObservations`, `lockOverlaysBatch`, `ColdPointReadCoalescer`, `OverlayWriteCoalescer` | Filtered cold/hot removal: disk-spooled candidate IDs, batch lock + retention-hold check + predicate revalidation + atomic tombstone/delete |
| `L5729–L6397` | `countMatchingEntries`, `supportsDirectTieredCount`, `countDirectTiered`, `countMutatedSummaryBaseMatchesByGeneration`, `runBackgroundBaseSummaryBackfill`, `countHotRows` | Exact tiered count engine combining PostgreSQL `ColdSummaryPlan`, mutated-base `BIT_MASK_V2` deltas, hot unowned rows, overlays, and bounded `oscar-base-summary-backfill` daemon |

### 3.3 `ParquetArchiveReader.java` (`archive/ParquetArchiveReader.java`, `4,613` lines)

| Line Region | Key Methods / Types | Responsibility |
| :--- | :--- | :--- |
| `L89–L274` | `GenerationSummary`, `CqlGenerationCountKey`, `PinnedGenerations`, `pinGenerations`, `invalidateGenerations` | Generation pinning (prevents `drainDeletingGenerations` from unlinking an in-flight Parquet file) and cache invalidation |
| `L403–L545` | `activeLocalStageCache`, `resolveSharedLocal9pCache`, `computeLocal9pCacheMaxBytes`, `shouldProactivelyStage`, `isArchiveOn9pMount` | Gates local file staging strictly on WSL 2 `9p` mounts (`Local9pParquetCache`, `2–8 GiB` native `ext4`), eliminating `3×–4×` Linux NVMe write amplification |
| `L580–L1127` | `read`, `stream`, `streamWindowClusters`, `ClusterStep`, `ElementarySlice`, `streamLatestAcrossWindowClusters` | Overlapping generation clustering, `O(N log N)` sweep-line slicing (`<= 16` files/batch, bypassed for homogeneous bounded Top-N `LIMIT <= 1_024`), and descending `latest` sweeps |
| `L1128–L1384` | `generationsPotentiallyNewerThanResultTime`, `populateMaxResultTimes`, `openRowStreamWithPins` | Legacy `max_result_time` backfill helper and DuckDB row-cursor creation under `PinnedGenerations` |
| `L1385–L1542` | `forEachMetadata`, `count`, `countMatchingIds` | Batched metadata scans and non-CQL exact Parquet row/ID counts |
| `L1543–L2668` | `countCql`, `partitionAndBatchForCountCql`, `countCqlUnboundedWithCache`, `computeExcludedIdsDigest`, `countMatchingIdsCqlByGeneration`, `cqlExactAggregateCountPlan`, `populateTempExcludedIds` | Overlay-fingerprinted per-generation CQL count cache (`CqlGenerationCountKey` includes `excludedIdsDigest` so EML-mutated generations stay `99.9%+` cache-eligible) and DuckDB exact-aggregate SQL count execution |
| `L2712–L3214` | `stageAuthorizedObjectsLocally`, `copyAndVerifyParquet`, `batchWindowClusters`, `authorize` | SHA-256 verification stamps (with symlink/traversal rejection via `ArchivePathPolicy`), bounded parallel verification slices, and `9p` fault-recovery staging |
| `L3215–L3586` | `queryPlan`, `bind`, `verifyLeafObject`, `verifyGenerationObject`, `verifyOnceWithAttributes` | DuckDB SQL query builder (`union_by_name=true`, projected V2 columns vs V1 JSON fallback, `JsonCqlEvaluator` pushdown) and cached file-identity/SHA-256 verification |
| `L3587–L4613` | `Local9pParquetCache`, `WindowClusterCursor`, `RowCursor`, `ClosingLimitIterator` | Bounded LRU `ext4` cache for `9p`, cancellable `ResultSet` iteration (`nextCancellable`), and guaranteed DuckDB session + pin release on close |

### 3.4 `JsonCqlEvaluator.java` (`builder/filter/JsonCqlEvaluator.java`, `3,527` lines)

| Line Region | Key Methods / Types | Responsibility |
| :--- | :--- | :--- |
| `L53–L168` | `EXACT_DUCKDB_SCALAR_KEYS`, `ProjectedColumnMode`, `matches`, `compileMatcher`, `appendDuckDbPrefilter` | Public CQL evaluation entry points and safe DuckDB prefilter pushdown |
| `L169–L405` | `extractOcrGenerationMatcher`, `CqlSpatialBounds`, `extractSpatialBounds` | Extracts `OcrBloomFilter` + min/max matchers for `vehicleOcr` and WGS-84 `min/max_lat/lon` bounding boxes from conjunctive CQL |
| `L406–L485` | `appendPostgresOverlayPrefilter`, `hasSelectiveDuckDbPrefilter` | PostgreSQL JSONB prefilter pushdown for `oscar_obs_overlay` (using `jsonb_typeof` — never raw `?` operators!) |
| `L486–L1423` | `SummaryCounterSpec`, `isZeroOnOmittedTelemetryRow`, `isZeroExprOnOmittedTelemetryRow`, `summaryCounterSpec`, `timeContainedSummarySpec`, `extractCqlPhenomenonTimeBounds`, `tamperOrFaultSummarySpec`, `extractExactEventIdFilter` | Compiles CQL ASTs into exact SQL expressions over `oscar_archive_schema`'s 26 summary counters, enforces omitted sparse-telemetry row safety, and extracts exact `eventId` / `startTime` / `endTime` pushdowns |
| `L1424–L2434` | `tryBuildExactDuckDbPredicate`, `buildFastStrposGuard`, `tryBuildV2ProjectedComparisonPredicate`, `buildV1JsonComparisonPredicate`, `buildExactDuckDbLikeNode` | Exact DuckDB SQL predicate translator supporting projected V2 `RAW_EVENTS` scalar columns, `union_by_name=true` V1+V2 mixes, RFC-3339 timestamps, `DECIMAL(38,9)` exact numeric comparisons, and escaped `LIKE` |
| `L2435–L3014` | `evaluate`, `compileNode`, `parseProjectedJsonObject`, `canonicalCacheKey` | Streaming projected-key Gson compiler (avoids parsing unused JSON subtrees) and deterministic length-prefixed AST cache key for `CqlGenerationCountKey` |
| `L3015–L3394` | `BIT_MASK_V2`, `computeSummaryMask`, `tryEvaluateSummaryMask`, `requiresSummaryMaskV2`, `isGuaranteedZeroMatchBySummary` | Per-row 32-bit summary bitmask (`BIT_MASK_V2 = 1 << 30`) for mutated-generation exact counting and `GenerationSummary` numeric upper-bound zero-match pruning |
| `L3395–L3527` | `canMatchRecordSchema`, `canMatchPropertySchema` | SWE `DataComponent` schema pruning (skips datastreams whose schema cannot contain the queried CQL property path) |

### 3.5 Companion Storage Engine Classes

| Class | Lines | Core Role |
| :--- | :--- | :--- |
| `archive/ImmutableObservationStageManager.java` | `1,491` | Manages `oscar_obs_storage_route`, 30-min `osg_*` child partition DDL, `directChildUpsertQuery`, `retireVerifiedPartitions` (`DETACH`/`DROP`), and `oscar_mutable_stream_counts*` |
| `archive/ArchiveExporter.java` | `671` | Streams pruned `osg_*` windows via file-backed DuckDB + native `DuckDBAppender` into `RAW_TELEMETRY` / `RAW_EVENTS`, verifies row/SHA-256 parity, and writes manifests |
| `archive/ArchiveCompactionManager.java` | `1,938` | Event-only `RAW_EVENTS -> DAILY_EVENTS -> MONTHLY_EVENTS` compaction + monthly overlay defrag (`1M` rows / `192 MiB` rollover, chunk-spilled `ScratchDirectory`), `6 h`-throttled `.partial` cleanup, and storage-pressure telemetry retirement |
| `archive/DuckDbResourcePolicy.java` | `1,061` | Enforces max `2` concurrent DuckDB sessions (`30 s` timeout, `5 s` anti-starvation aging, interactive permit reservation across background/export classes), `2`-slot `90 s` TTL read-connection pool, and `0700` per-operation scratch directories |

---

## 4. "Do Not Break" Concurrency, Lock-Order & Scale Invariants

Before editing any class in `sensorhub-datastore-postgis`, verify every invariant below:

0. **Bounded Compaction Catch-Up, Disk Headroom Guard & In-Memory Health Telemetry (`ArchiveCompactionManager`):**
   - `compactUtcDay()` and `consolidateOrDefragMonthly()` cap per-cycle work (`512` source files / `512 MiB` default) and verify free disk headroom (`max(256 MiB, 2× input bytes)` capped at `2 GiB`) on both the archive root and DuckDB scratch directory before starting work, deferring safely when free space is tight.
   - Consecutive failures, last error timestamps, disk-headroom skips, and pending uncompacted generation counts are exposed lock-free via `CompactionHealthSnapshot` -> `GET /sensorhub/oscar/diagnostics/storage-maintenance`, `/health`, and Support Bundles without adding SQL indexes or querying DuckDB.

1. **PostgreSQL Advisory Lock & Hold Lock Hierarchy (Deadlock Prevention):**
   - **Activation / Compaction Swap (`lockForActivation`):** Acquires exclusive `pg_advisory_xact_lock(hashtextextended(storeMutationLockKey, 0))`. Because this store-level exclusive lock already strictly excludes all concurrent `lockForMutation` calls, `activateCompactionSwap` must **never** acquire redundant per-observation advisory locks on compacted locator IDs.
   - **Direct / Batched Mutation (`lockForMutation`):** For batches with `<= 1,024` distinct observation IDs (`OBSERVATION_LOCK_ESCALATION_THRESHOLD = 1024`), acquires **shared** `pg_advisory_xact_lock_shared(hashtextextended(storeMutationLockKey, 0))` **first**, then acquires per-observation `pg_advisory_xact_lock` in **strictly ascending sorted ID order** via `unnest(?::bigint[]) WITH ORDINALITY ... ORDER BY ordinal` in one round trip. For batches with `> 1,024` distinct observation IDs, escalates directly to a single exclusive `lockForActivation(connection)` **before** taking any shared lock so large batches cannot deadlock or exhaust PostgreSQL's `max_locks_per_transaction` shared-memory lock table (`ERROR: out of shared memory`).
   - **Retention Hold Serialization (`lockActiveRemovalHolds`):** Must be called **only after** `lockForMutation` inside the same open transaction; takes `LOCK TABLE oscar_retention_hold IN SHARE MODE` (compatible across concurrent removers, mutually exclusive with CLI `SHARE ROW EXCLUSIVE` hold create/release).
   - **Never hold a PostgreSQL mutation transaction open while opening a DuckDB cold read:** Always resolve cold bases *before* entering the PG write transaction (`resolveColdBasesOutsideTransaction`), then re-verify under locks inside the transaction.
2. **DuckDB 2-Session Ceiling, Read-Pool Purity & Lazy Acquisition:**
   - Never open DuckDB eagerly inside `selectEntries(...)` / `selectKeys(...)` before terminal iteration reaches the cold tier — keep cold and overlay streams wrapped in `OscarTieredObsStore.lazyStream(...)` and deferred inside `MergingIterator` / `MutationFilteringIterator` / `ClosingLimitIterator`.
   - Verification and pre-commit activation operations (`export-verify`, `compaction-verify`, `activation-stage`, `parity-verify`) **must** remain in `DuckDbResourcePolicy.bypassesReadPool(...)` so `parquet_metadata_cache` never masks mutable `.partial` or retried generation files.
   - Every caller of `IObsStore.select*` or `ISystemDescStore.select*` **must** use `try-with-resources`, and single-record lookups **must** pass `.withLimit(1)`.
3. **Sparse `RAW_TELEMETRY` Omitted-Row & `SummaryCounterSpec` Correctness:**
   - Clean non-spatial `RAW_TELEMETRY` streams are intentionally omitted from `oscar_archive_schema` when `telemetry_summary_complete = true`. **Never** treat an omitted row as `0` for `row_count`-dependent expressions (`Filter.INCLUDE`, unqualified `adjudicatedIdsCount = 0`, non-alarm telemetry CQL) — always guard via `JsonCqlEvaluator.isZeroExprOnOmittedTelemetryRow(...)`.
   - Every new nullable counter column added to `oscar_archive_schema` must use `COALESCE(s.<col>, COALESCE(s.row_count, 0))` for `upperBoundExpr` (never `COALESCE(s.<col>, 0)`), gate `exactReadyExpr` on `IS NOT NULL`, and gate new `base_summary_mask` bits behind `JsonCqlEvaluator.BIT_MASK_V2` (`1 << 30`).
   - Always keep `s.generation_id = ANY (?::uuid[])` chunked in `2,048`-UUID batches (never omit generation filtering for `> 64` generations).
4. **Startup `< 60 s` Timeout & Zero Growing SQL Indexes:**
   - OpenSensorHub's `ModuleRegistry.loadAllModules` enforces a hard `60 s` startup timeout. Never execute unbounded full-table `UPDATE oscar_archive_schema` or synchronous multi-file DuckDB backfills inside `ArchiveCatalog.migrate()` — cap inline migration work to `<= 64` generations and drain larger upgrades newest-first in bounded batches via `backfillPendingSchemaUpgradeColumnsBatch(128)` + `oscar-base-summary-backfill` (`summary_backfill_flags`).
   - **Never** add B-tree or GIN indexes over unbounded historical observations (`obs` / JSONB), and **never** use raw `?` JSONB operators inside JDBC `PreparedStatement` SQL (pgJDBC interprets `?` as a bind parameter; use `jsonb_typeof(col->'key')`).
   - **Never** remove `PinnedGenerations` around Parquet reads or shorten the `15 m` `DELETING` file-unlink grace window.
5. **Autovacuum & Monthly Defragmentation Non-Goals (Permanent Write-Amplification Guards, `v4.5.18`):**
   - **Never** apply tightened autovacuum reloptions (`autovacuum_vacuum_scale_factor = 0.02` or `0.05`) to `oscar_event_locator`: at 10-year 50-lane scale (`~20M+` append-mostly rows), aggressive autovacuum on `oscar_event_locator` triggers sustained unnecessary vacuum I/O storms with zero steady-state query-plan benefit. `ArchiveCatalog.ensureAutovacuumReloptions()` must only tighten the 3 small/hot churn tables (`oscar_archive_overlay`, `oscar_archive_tombstone`, `oscar_archive_generation`) while leaving `oscar_event_locator` on PostgreSQL defaults (enforced by `TestYear10ScaleHardeningUnit.monthlyDefragAndAutovacuumReloptionsEnforceWriteAmplificationInvariants`).
   - **Never** lower `ArchiveCompactionManager.MONTHLY_DEFRAG_OVERLAY_THRESHOLD` below `256` or `MONTHLY_DEFRAG_OVERLAY_SETTLED_AGE` below `72h` (set to `Duration.ofDays(7)` vs. `DAILY_DEFRAG_OVERLAY_SETTLED_AGE = Duration.ofHours(24)`): rewriting a ~30-day multi-million-row `MONTHLY_EVENTS` Parquet file (~`44 MiB`) to absorb a handful of late ~`16 KiB` adjudication overlays incurs up to `~2,750×` write amplification (`64` overlays @ `24h` rewrites monthly archives prematurely).
   - **Never** rewrite `ArchiveCatalog.findEligibleGenerationsForDefrag` to gate on `MAX(ov.updated_at) <= settledCutoff`: a steady trickle of late adjudications would starve defragmentation forever, whereas checking `g0.activated_at <= settledCutoff` is clock-skew-safe and guarantees bounded eventual convergence.

---

## 5. Exact Verification & Integration Test Commands

Run the fast unit/invariant suite locally (no Docker/PostgreSQL required) before any storage PR:

```bash
./gradlew --no-parallel :sensorhub-datastore-postgis:test \
  --tests org.sensorhub.impl.datastore.postgis.TestTieredArchiveConfiguration \
  --tests org.sensorhub.impl.datastore.postgis.TestParquetArchiveReader \
  --tests org.sensorhub.impl.datastore.postgis.archive.TestDuckDbResourcePolicy \
  --tests org.sensorhub.impl.datastore.postgis.archive.TestArchiveLifecycleInvariants \
  --tests org.sensorhub.impl.datastore.postgis.database.TestOscarTieredModuleProvider \
  --tests org.sensorhub.impl.datastore.postgis.TestParameterizedQueryBuilder \
  --tests org.sensorhub.impl.datastore.postgis.store.obs.TestObservationKeysetIterator \
  --tests org.sensorhub.impl.datastore.postgis.store.obs.TestLazyTieredStreamLifecycle \
  --tests org.sensorhub.impl.datastore.postgis.connection.TestCancellableConnectionScope \
  --tests org.sensorhub.impl.datastore.postgis.archive.TestCqlMutatedGenerationCountCache
```

Run the real-PostgreSQL tiered storage & multi-tier compaction integration suites against a disposable multi-architecture (`linux/amd64` + `linux/arm64`) PostGIS 19 + 3.7 container:

```bash
# 1. Start a disposable PostgreSQL 19 + PostGIS 3.7 container on localhost:5432
docker run -d --rm --name oscar-pg-it \
  -e POSTGRES_DB=gis -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=postgres \
  -p 127.0.0.1:5432:5432 \
  ghcr.io/ornl/postgis:19-3.7

# 2. Execute the disposable PostgreSQL & multi-tier Parquet compaction suites
TZ=UTC OSCAR_IT_EXPECTED_ZONE=UTC OSCAR_IT_ARCHIVE_DIR=/tmp/oscar-tiered-it \
  ./gradlew --no-parallel :sensorhub-datastore-postgis:test \
    --tests org.sensorhub.impl.datastore.postgis.TestDisposableTieredPostgresIntegration \
    --tests org.sensorhub.impl.datastore.postgis.TestMultiTierParquetCompactionIntegration

# 3. Clean up the disposable container and archive scratch directory
docker stop oscar-pg-it && rm -rf /tmp/oscar-tiered-it
```
