## Summary
<!-- Concise explanation of the capability or fix, why this design was chosen, and how it preserves 50-lane performance and multi-year stability. -->

## Related Roadmap Issues & Coordinated PRs
<!-- Link the ORNL/oscar Milestone/Issue and any matching-branch PRs in osh-core, osh-addons, osh-oakridge-modules, oscar-viewer, oscar-video-guides, or oscar-regression. -->
- Milestone / Tracking Issue:
- Coordinated Submodule PRs:

## Architectural & 50-Lane Scale Checklist (`AGENTS.md`)
- [ ] **Storage & DuckDB Concurrency:** Preserves exclusive `PARQUET_PRIMARY` (25 persisted streams + live-only `dailyFile`), sparse `oscar_archive_stream_set`, zero growing SQL indexes, native PG 19 `PGDATA` with zero anonymous volumes, and `<= 2` concurrent DuckDB sessions (`docs/STORAGE_ARCHITECTURE.md`).
- [ ] **Driver, EventBus & Stream Hygiene:** Zero per-tick SWE `DataComponent.copy()` cloning on `>= 1 Hz` streams; non-blocking reconnect/stop teardown; EventBus subscriptions cancelled in `doStop()`; every `IObsStore.select*` / `ISystemDescStore.select*` wrapped in `try-with-resources`.
- [ ] **Host-Agent & Academy Security Boundary:** Zero `docker.sock` inside any container; host orchestration crosses allowlisted control files or `SO_PEERCRED`-verified `oscar-academy-agent.py` admin verbs (`drain`/`resume`/`pool-status`).
- [ ] **Viewer Pagination-Scope, Safety & 4-Locale Parity:** Preserves canonical operator routes, global `AlarmAudio` singleton, server-wide pagination/filter-scoped counts & bulk actions (no Page-0-only aggregates or client-side sort on server-paginated grids), `<OverflowTabs>` navigation, and `en`/`es`/`fr`/`el` localization parity (including all 20 built-in Predictive Maintenance rules and operator manuals).
- [ ] **10-Year Seeder & Sanitization:** Updated `ten-year-seeder` if schemas/streams/artifacts changed; zero private RFC1918 lab IPs, private tailnet hostnames, internal `.local` hostnames, `.DS_Store`, credentials, or non-redistributable EML binaries.

## Verification
- [ ] `node tools/validate-release-metadata.js`
- [ ] `./tools/test-academy.sh` (when touching Academy proxy/agent/CLI)
- [ ] Gradle self-contained module tests & `installDist` packaging validation (`node tools/validate-packaged-release.js`)
