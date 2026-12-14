# Contributing to OSCAR

Thank you for contributing to **OSCAR (Open Source Central Alarm and Response)** at [`https://github.com/ORNL/oscar`](https://github.com/ORNL/oscar).

## Repository Architecture

OSCAR is composed of coordinated repositories under the `ORNL` GitHub organization:

| Repository | Default Branch | Purpose |
| --- | --- | --- |
| [`ORNL/oscar`](https://github.com/ORNL/oscar) | `main` | Top-level Gradle build root, Docker Compose deployment, storage/backup/Academy CLI, release packaging, and documentation ([`AGENTS.md`](AGENTS.md)) |
| [`ORNL/osh-oakridge-modules`](https://github.com/ORNL/osh-oakridge-modules) | `main` | Submodule (`include/osh-oakridge-modules`): OSCAR OpenSensorHub drivers, services, diagnostics, media/journal lifecycle, and localized operator manuals ([`AGENTS.md`](https://github.com/ORNL/osh-oakridge-modules/blob/main/AGENTS.md)) |
| [`ORNL/oscar-viewer`](https://github.com/ORNL/oscar-viewer) | `main` | Submodule (`web/oscar-viewer`): Next.js / TypeScript web interface ([`AGENTS.md`](https://github.com/ORNL/oscar-viewer/blob/main/AGENTS.md)) |
| [`ORNL/osh-core`](https://github.com/ORNL/osh-core) | `OSCAR` | Submodule (`include/osh-core`): OpenSensorHub core fork |
| [`ORNL/osh-addons`](https://github.com/ORNL/osh-addons) | `OSCAR` | Submodule (`include/osh-addons`): OpenSensorHub addons & tiered PostGIS/Parquet datastore ([`AGENTS.md`](https://github.com/ORNL/osh-addons/blob/OSCAR/AGENTS.md)) |
| [`ORNL/osh-js`](https://github.com/ORNL/osh-js) | `add-consys` | Locked tarball dependency in `ORNL/oscar-viewer` |
| [`ORNL/oscar-regression`](https://github.com/ORNL/oscar-regression) | `main` | Automated Playwright, ConSys API, emulator fault-injection, Academy, and 50-lane 10-year end-to-end regression suite |
| [`ORNL/oscar-federation-hub`](https://github.com/ORNL/oscar-federation-hub) | `main` | Standalone Zero-Trust multi-site federation gateway & Academy routing console |

## Mandatory Architectural Invariants (Read Before Coding)

OSCAR is engineered for **continuous 10-year, 50-lane operation** without database bloat, query degradation, or container privilege escalation. Before opening a pull request, read [`AGENTS.md`](AGENTS.md) and the target repository's `AGENTS.md`, and confirm your change preserves:

1. **Zero growing SQL indexes & exclusive `PARQUET_PRIMARY`** (25 persisted streams + live-only `dailyFile`, sparse `oscar_archive_stream_set`, `0.00 MiB` export temp spill, native PG 19 versioned `PGDATA`, zero anonymous Docker volumes).
2. **Bounded DuckDB cold-tier concurrency (`<= 2` sessions/JVM)** and mandatory `try-with-resources` + `.withLimit(1)` on all Java observation/system store streams; zero DuckDB sessions on interactive `/`, `/health`, `/lane-view`, `/national-view`, `/dashboards`, or analytics endpoints.
3. **Zero `docker.sock` inside any container** — all host admin, UPS, update, host-health, and Multi-Tenant Academy orchestration crosses strictly allowlisted host-agent / `SO_PEERCRED` boundaries.
4. **Pagination-scope & aggregate truth in OSCAR Viewer** — never compute multi-page totals, bulk-action confirmations, or badges from only Page 0 rows; use `<OverflowTabs>` for all tab strips and maintain 4-locale (`en`, `es`, `fr`, `el`) parity across UI strings, built-in diagnostic rules, and operator manuals.
5. **10-year fixture lockstep** — any new table/column, Parquet profile, datastream, bucket artifact, report, or operational script must also update `ORNL/oscar-regression/tools/ten-year-seeder` and its verifiers.

## Fork & Pull Request Workflow

All contributors—including partner engineering teams (such as Botts Innovative Research) and external open-source contributors—contribute via fork-and-pull-request:

1. **Fork the target `ORNL/*` repository** under your personal or organization GitHub account.
2. **Create a focused feature or fix branch** from the repository's default branch (`main`, `OSCAR`, or `add-consys`).
3. **Coordinate cross-repository changes cleanly:**
   - Merge submodule or `osh-js` changes into their respective `ORNL/*` repositories first.
   - Then open a pull request on [`ORNL/oscar`](https://github.com/ORNL/oscar) updating the submodule commit pointer(s) so `ORNL/oscar` CI tests the integrated release end-to-end.
4. **Verify locally before opening a PR:**
   - Run `node tools/validate-release-metadata.js` when modifying versioned documentation, manuals, or configuration.
   - Run `./build-all.sh` (or `build-all.bat` on Windows) and confirm unit, storage-script, dependency-lock, and locale checks pass.
   - Never commit credentials, TLS private keys, `.env` runtime files, internal hostnames/IPs, or generated build outputs.
5. **Submit a Pull Request** targeting the `ORNL/*` default branch:
   - Protected branch rules require passing GitHub Actions status checks and code-owner review (`@tyronechrisharris`) before merge.

## Testing Branches on the 50-Lane Staging Node

Maintainers with **Write** (or higher) access on `ORNL/oscar` can run automated 50-lane `smoke` or `full` regression tests against the isolated bare-metal staging node directly through GitHub Actions (**no SSH, VPN, or Tailscale access required**):

1. Push your feature or fix branch to `ORNL/oscar`, `ORNL/osh-oakridge-modules`, `ORNL/oscar-viewer`, and/or `ORNL/osh-addons`.
2. Open **Actions → [Staging 50-Lane Certification (Manual)](https://github.com/ORNL/oscar/actions/workflows/staging-50-lane-certification.yml)** and click **Run workflow** with **`Use workflow from: Branch: main`**.
3. Set **`deploy_branch=true`**, keep **`rollback_after_test=true`**, and specify at least one named non-default branch in `oscar_ref`, `modules_branch`, `viewer_branch`, or `addons_branch`.

See [Section 5 of `docs/REGRESSION_AND_RELEASE_CERTIFICATION.md`](docs/REGRESSION_AND_RELEASE_CERTIFICATION.md#5-self-contained-50-lane-staging-node--manual-workflow_dispatch-certification) for the full input reference, `gh workflow run` CLI examples, single-queue serialization rules, and redacted report download commands.
