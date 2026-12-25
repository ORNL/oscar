# OSCAR Day-1 Lead Maintainer Handover Runbook

This runbook equips a new ORNL lead maintainer to govern all 9 `ORNL/*` repositories, cut and sign verified releases, rebuild 50-lane staging and 10-year scale certification infrastructure from scratch, maintain the vendored `ORNL/osh-js` SDK, and execute annual LTS platform upgrades without tribal knowledge.

Pair this document with:
- [`../AGENTS.md`](../AGENTS.md) — Non-negotiable 50-lane scale, security, localization, and UI invariants.
- [`ARCHITECTURAL_ROADMAP.md`](ARCHITECTURAL_ROADMAP.md) — Release ledger, Milestones, and multi-repo governance.
- [`STORAGE_INTERNALS.md`](STORAGE_INTERNALS.md) — Code map and lock/concurrency invariants for the `PARQUET_PRIMARY` storage engine.
- [`REGRESSION_AND_RELEASE_CERTIFICATION.md`](REGRESSION_AND_RELEASE_CERTIFICATION.md) — Full 28-scenario E2E certification, manual `workflow_dispatch` staging runs, and 10-year torture suite.
- [`RELEASE_NOTES_AND_UPGRADE_GUIDE.md`](RELEASE_NOTES_AND_UPGRADE_GUIDE.md) — End-user release overview, `>= 4.0.0` upgrade contract, and hardware sizing reference.

---

## 1. Repository Map, Branch Rulesets & Team `CODEOWNERS` Transition

### 1.1 Nine-Repository Topology

`ORNL/oscar` is the composite Gradle root, Docker/Compose packaging repository, and release orchestrator spanning 9 repositories:

| Repository | Path in `ORNL/oscar` | Default Branch | Primary Responsibility | PR CI Workflow |
| :--- | :--- | :--- | :--- | :--- |
| `ORNL/oscar` | `.` (root) | `main` | Composite build, Docker/Compose, host CLIs, offline bundles, docs, roadmap | `.github/workflows/ci.yml` |
| `ORNL/osh-core` | `include/osh-core` | `OSCAR` | OpenSensorHub core runtime, Jetty HTTP server, ConSys API, `FederatedObsStore` | Built via root composite |
| `ORNL/osh-addons` | `include/osh-addons` | `OSCAR` | `OscarTieredObsStore` (`PARQUET_PRIMARY`), PostGIS hot store, DuckDB Parquet, FFmpeg/HLS | `.github/workflows/ci.yml` |
| `ORNL/osh-oakridge-modules` | `include/osh-oakridge-modules` | `main` | `LaneSystem`, Rapiscan/Aspect/RS-350/D5 drivers, EML, OCR, UFF, Diagnostics, BasicSession, Admin UI | `.github/workflows/ci.yml` |
| `ORNL/oscar-viewer` | `web/oscar-viewer` | `main` | Next.js 16 / React 19 / TypeScript operator console (`npm run validate:locales`, lint, Cypress, build) | `.github/workflows/ci.yml` |
| `ORNL/osh-js` | *(npm tarball pin in `web/oscar-viewer/package.json`)* | `add-consys` | Connected Systems REST / MQTT / WebSocket JavaScript client SDK | Tested via `oscar-viewer` build |
| `ORNL/oscar-video-guides` | *(bundled into `docs/video-guides/`)* | `main` | 42 localized (`en`/`es`/`fr`/`el`) `< 2 min` 1080p MP4 workflow guides + WebVTT/SRT captions | Packaging verification |
| `ORNL/oscar-regression` | *(standalone runner)* | `main` | 28 Playwright + TypeScript E2E scenarios + `tools/ten-year-seeder` 10-year Btrfs/ZFS torture harness | `npm run check && npm test` |
| `ORNL/oscar-federation-hub` | *(standalone hub)* | `main` | Turnkey Zero-Trust Headscale + Caddy + Authentik multi-site federation hub | Hub CI |

### 1.2 Shared-Branch (`Write`) vs. Protected Default-Branch (`Admin`) Governance

1. **Coordinated Cross-Repo Branch Naming:** When a change spans multiple repositories (for example, `ORNL/osh-oakridge-modules` + `ORNL/osh-addons` + `ORNL/oscar`), create the **exact same branch name** across every affected repo (such as `feat/v4.4.0-new-capability`). Submodule CI workflows resolve `refs/heads/<branch>` in `ORNL/oscar` automatically when present, falling back to `main` otherwise.
2. **Active Repository Rulesets (All 9 Repos):**
   - **`Protect default branch`** (`main`, `OSCAR`, or `add-consys`): Blocks direct pushes, force-pushes, and branch deletions; requires PR approval and green status checks; restricts default-branch merges to Repository Admins.
   - **`Protect release tags`** (`refs/tags/v*`): Restricts creation, update, and deletion of `v*` release tags to Repository Admins so `.github/workflows/release.yml` can only be triggered by certified releases.
3. **GitHub Environment Gate (`oscar-release-acceptance`) & Draft-Signed Release Publication:** Configured on `ORNL/oscar` with required reviewers. `.github/workflows/release.yml` pauses after pre-approval automated checks and waits for explicit reviewer attestation before running the `Build Release` + Ed25519 signing + Draft GitHub Release upload job (`draft: true`, `make_latest: false`). Releases are promoted to public `Latest` (`gh release edit vX.Y.Z --draft=false --latest`) only after signed-artifact verification and the 1-hour dual-host soak pass.
4. **GitHub Projects v2 Kanban Board:** Synchronize `OSCAR Platform Roadmap & Release Tracker` deterministically after roadmap/PR changes:
   ```bash
   gh auth refresh -h github.com -s project,read:project
   node tools/sync-project-board.mjs --dry-run
   node tools/sync-project-board.mjs
   ```

### 1.3 Transitioning `CODEOWNERS` from a Single Maintainer to `@ORNL/oscar-maintainers`

Currently `.github/CODEOWNERS` points to a single lead account. To eliminate single-person review bottlenecks and enable seamless institutional handoff:

1. **Create / Verify the ORNL GitHub Team:**
   - In GitHub Organization settings (`https://github.com/orgs/ORNL/teams`), create (or reuse) `@ORNL/oscar-maintainers` with at least two active ORNL engineers.
   - Grant `@ORNL/oscar-maintainers` **Write** (or **Maintain** / **Admin** for designated release leads) access across all 9 `ORNL/*` repositories listed in Section 1.1.
2. **Add Team Members to the Release Acceptance Environment:**
   - In `ORNL/oscar -> Settings -> Environments -> oscar-release-acceptance`, add `@ORNL/oscar-maintainers` (or at least two named leads) as Required Reviewers so release approvals never stall during leave or transition.
3. **Update `.github/CODEOWNERS` Across Repositories:**
   Replace the single-user rule in `.github/CODEOWNERS` in each repository (`ORNL/oscar`, `ORNL/osh-addons`, `ORNL/osh-oakridge-modules`, `ORNL/oscar-viewer`, and any remaining repos):
   ```text
   * @ORNL/oscar-maintainers
   ```
   Optionally add domain-specific overrides once multiple sub-teams exist (for example, `persistence/sensorhub-datastore-postgis/ @ORNL/oscar-storage-leads`).
4. **Verify Ruleset Integration:**
   - Confirm each repo's `Protect default branch` ruleset has **Require review from Code Owners** enabled and that GitHub displays zero `Unknown owner` warnings in the `.github/CODEOWNERS` file view (GitHub silently ignores a team in `CODEOWNERS` if that team lacks explicit write access to the repository).
5. **Confirm Secret & Vault Continuity:**
   - Ensure at least two `@ORNL/oscar-maintainers` leads have access to the ORNL shared secret vault containing the escrowed Ed25519 release-signing private key backup (Section 2.3) and staging runner administration credentials (Section 3).

---

## 2. End-to-End Release Cutting & Ed25519 Signing Key Management

### 2.1 Multi-Repository Release Cut Sequence

Always merge and pin from the leaves upward so `ORNL/oscar` never references an unmerged submodule commit:

1. **Merge Submodule PRs First (in dependency order):**
   `ORNL/osh-js` (if updated, see Section 4) → `ORNL/osh-core` (`OSCAR`) → `ORNL/osh-addons` (`OSCAR`) → `ORNL/osh-oakridge-modules` (`main`) → `ORNL/oscar-viewer` (`main`) → `ORNL/oscar-video-guides` (`main`).
2. **Pin Submodules in `ORNL/oscar` on a Release Prep Branch:**
   ```bash
   git checkout main && git pull --ff-only
   git checkout -b chore/vX.Y.Z-release-prep
   git submodule update --remote include/osh-core include/osh-addons include/osh-oakridge-modules web/oscar-viewer
   ```
3. **Bump Version Metadata Deterministically (`tools/update-version.js`):**
   - Preview canonical metadata + root documentation changes without writing:
     ```bash
     node tools/update-version.js X.Y.Z --include-docs --dry-run
     ```
   - Apply the canonical metadata bump (`build.gradle`, `dist/config/standard/config.json`, `dist/release/.env.example`, `.github/workflows/release.yml`):
     ```bash
     node tools/update-version.js X.Y.Z
     ```
   - To also advance exact `OSCAR <prev>` labels across the root/release/feature docs validated by `tools/validate-release-metadata.js` (including `docs/OSCAR_ACADEMY_GUIDE.md`) while preserving historical migration boundaries such as `pre-3.11.0` and `OSCAR 4.0.0`, pass `--include-docs`:
     ```bash
     node tools/update-version.js X.Y.Z --include-docs
     ```
   - Manually update the multi-repo narrative/manual artifacts (these carry release prose and localized copy that must be authored and reviewed, never blindly find-and-replaced):
     - `changelog.md` (add `## X.Y.Z YYYY-MM-DD` section — `.github/workflows/release.yml` extracts release notes verbatim from this section and appends contributor credits via `tools/collect-release-contributors.js`).
     - `web/oscar-viewer/package.json` (`"version"`) and `web/oscar-viewer/changelog.md` (`## X.Y.Z`).
     - `include/osh-oakridge-modules/README.md`, `include/osh-oakridge-modules/docs/oscar-operator-manual/README.md`, `include/osh-oakridge-modules/services/sensorhub-service-oscar/src/main/resources/README.md`, and all 4 localized manuals (`README.md`, `README_es.md`, `README_fr.md`, `README_el.md`) under `include/osh-oakridge-modules/services/sensorhub-service-oscar/src/main/resources/com/botts/impl/service/oscar/i18n/`.
     - Optional: update `RELEASE_CODENAME` in `.github/workflows/release.yml` on new minor/major series.
4. **Run All Local Validators & Build Gates:**
   ```bash
   # Ensure no stray runtime pgdata exists in the release template
   test ! -d dist/release/postgis/pgdata

   # Validate version lockstep, storage defaults, and architectural invariants
   node tools/validate-release-metadata.js X.Y.Z
   node tools/validate-architecture-invariants.js
   node --test tools/update-version.test.js tools/collect-release-contributors.test.js tools/build-all-parity.test.js

   # Run full connected build, unit tests, and packaged artifact validation
   ./build-all.sh
   ./gradlew --no-parallel installRelDist
   node tools/validate-packaged-release.js --expected-version=X.Y.Z
   ```
5. **Execute Local Isolated Pre-Certification & Hardware-First PR Branch Verification (Hold Merge to `main` and Hold the Tag):**
   - **Default Step 1 — Local Isolated 10-Year 50-Lane Btrfs Pre-Certification:** Run the isolated loopback 10-year 50-lane Btrfs fixture (`ORNL/oscar-regression/tools/ten-year-seeder`) first on the candidate `oscar-X.Y.Z.zip` (`--cold-cache`, `--suite full`) to catch packaging, backend, Viewer, OCR, Cargo UFF, WebRelay, EML, Predictive Subsystem Health, and 10-year scale defects quickly without disturbing shared portals.
   - **Universal Hardware-First Pre-Merge / Pre-Tag Verification Rule (Non-Negotiable):** Before merging release PRs into `main` or cutting any `v*` release tag that touches OS-specific host scripts, container runtimes, migration/compaction tools, upgrades, storage, backups, watchdogs, or lifecycle workflows, stage and verify the exact candidate branch code live end-to-end on **real target hardware for every affected OS** (Windows 11 + WSL 2 and/or Ubuntu Server LTS bare metal / 50-lane staging via `deploy_branch=true`). Unit tests, static checks, and green Linux runs never substitute for live target-OS hardware verification prior to merging to `main` and tagging.
   - Confirm all 4 CI jobs on the `ORNL/oscar` release PR are green (`Windows PowerShell 5.1 storage safety`, `PostgreSQL restore timeline and WAL proof`, `Connected release build and unit tests`, `Complete tiered-storage PostgreSQL integration`), **holding the merge into `main` and holding the `vX.Y.Z` tag** until Step 6 passes across every lab host.
6. **Certify Candidate PR Branch Build on All Lab Hosts Before Merging to `main`:**
   - Build the candidate release artifacts from the green release PR branch (`./build-all.sh` + `./gradlew --no-parallel installRelDist` + container images), deploy across the authorized Windows 11 + WSL 2 (`OSCAR-Linux` / `wsl-native`) portal, bare-metal 50-lane OpenZFS staging environment (`deploy_branch=true`), and 50-lane Ubuntu Server LTS portal, and complete the unfiltered `./scripts/run-regression.sh full` (`0` incorrect checks, `0` restarts, `0` OOMs) sequentially on Windows 11 + WSL 2 and Ubuntu Server LTS plus full 50-lane Staging certification (see [`REGRESSION_AND_RELEASE_CERTIFICATION.md`](REGRESSION_AND_RELEASE_CERTIFICATION.md#3-execution-profiles--all-28-functional-scenarios)).
   - Never merge uncertified release code into `main` or push a `vX.Y.Z` tag while any host certification is pending or failing; fix regressions on the PR branch first so `main` stays continuously certified and immutable tags are never burned prematurely.
7. **Merge Certified Release PR to `main`, Cut the Signed Tag & Approve `oscar-release-acceptance` (Draft GitHub Release):**
   - Only after Step 6 passes 100% across every lab host and all PR CI checks are green, merge the release PR into `main`, fast-forward local `main`, and tag `vX.Y.Z` (or `vX.Y.Z-rc.1` for a Dev pre-release channel tag; stable tags must be an ancestor of `origin/main`):
     ```bash
     git checkout main && git pull --ff-only
     git tag -a vX.Y.Z -m "OSCAR vX.Y.Z"
     git push origin vX.Y.Z
     ```
   - Once `Validate Release`, `Tiered Storage / PostgreSQL`, `Windows PowerShell 5.1`, and `PostgreSQL restore timeline and WAL proof` turn green in `.github/workflows/release.yml`, approve the `oscar-release-acceptance` deployment environment.
   - `.github/workflows/release.yml` builds, signs with Ed25519, and uploads all assets to a **Draft** GitHub Release (`draft: true`, `make_latest: false` — invisible to external sites and `oscar-update.{sh,ps1}` `releases/latest`). Confirm the Draft release contains:
     - `oscar-X.Y.Z.zip`, `.sha256`, `.sig`
     - `oscar-X.Y.Z-source.zip`, `.sha256`, `.sig`
     - `OSCAR-Imager-X.Y.Z-*.{exe,dmg,deb,AppImage}`, `.sha256`, `.sig`, and `imager-manifest.json`, `.sig`
     - `oscar-X.Y.Z-ubuntu-x86_64-offline-full.zip`, `.sha256`, `.sig`
     - `oscar-X.Y.Z-windows-x86_64-offline-full.zip`, `.sha256`, `.sig`
     - `oscar-X.Y.Z-windows-x86_64-offline-images.zip`, `.sha256`, `.sig`
     - `OSCAR-X.Y.Z-Administrator-Operator-Manual-{en,es,fr,el,pt,ru,zh,hi,bn,ar,ur}.pdf` (all 11 standalone PDFs covered by `SHA256SUMS.txt.sig`; `en,es,fr,el` bundled inside ZIPs to preserve 2 GiB headroom on `windows-x86_64-offline-full.zip`)
     - `OSCAR-X.Y.Z-SHA256SUMS.txt`, `OSCAR-X.Y.Z-SHA256SUMS.txt.sig`, and `release-signing-pubkey.pem`
8. **Verify Exact Signed Draft Artifacts, Complete 1-Hour Dual-Host Soak & Promote Draft to `Latest`:**
   - Download the exact Ed25519-signed Draft release archives (`gh release download vX.Y.Z -R ORNL/oscar`), verify `OSCAR-X.Y.Z-SHA256SUMS.txt.sig` against `dist/release/release-signing-pubkey.pem` with OpenSSL, upgrade all lab hosts onto those exact signed release zips, confirm post-upgrade smoke health (`4/4` healthy, `0` restarts, `0` OOMs), and execute the mandatory `>= 60`-minute continuous dual-host read-only soak.
   - Only after signed-artifact verification and the 1-hour dual-host soak pass 100%, publish the Draft release as `Latest`:
     ```bash
     gh release edit vX.Y.Z -R ORNL/oscar --draft=false --latest
     ```

### 2.2 Ed25519 Signing Key Architecture & Escrow

OSCAR signs release archives and `OSCAR-<version>-SHA256SUMS.txt` inside `.github/workflows/release.yml` using an organization-owned persistent Ed25519 keypair:

- **Private Key Secret:** Stored exclusively in GitHub Actions Repository Secret `OSCAR_RELEASE_SIGNING_PRIVATE_KEY` (raw PKCS#8 PEM or Base64-encoded PEM) and backed up encrypted in ORNL's institutional secret vault. Never commit a private key to Git or leave an unencrypted copy on a workstation.
- **Pinned Public Key Bundle:** Committed at [`../dist/release/release-signing-pubkey.pem`](../dist/release/release-signing-pubkey.pem) (1 to 16 Ed25519 `PUBLIC KEY` PEM blocks). Every connected and offline release bundle automatically embeds this file so `oscar-update.{sh,ps1}` and `oscar-setup.{sh,ps1}` verify signatures offline.
- **CI Fail-Closed Verification:** Before signing a single archive, `.github/workflows/release.yml` derives the public key from `OSCAR_RELEASE_SIGNING_PRIVATE_KEY`, validates every PEM block in `dist/release/release-signing-pubkey.pem` is valid Ed25519 (`<= 16` keys), fails closed if the secret does not match any pinned public key, signs every ZIP + checksum manifest via `openssl pkeyutl -sign -rawin`, and round-trip verifies every `.sig` before uploading.

### 2.3 Zero-Downtime 2-Release Bridge Key Rotation (`--rotate`)

Use [`../tools/init-release-signing-key.sh`](../tools/init-release-signing-key.sh) for routine rotation (for example, annual key hygiene or maintainer departure) without breaking automated `oscar update apply` on deployed fleets:

```mermaid
flowchart LR
    K1["Step 1: Off-repo keygen<br/>tools/init-release-signing-key.sh --rotate<br/>Bundle becomes [old_pub, new_pub]"] --> B1["Step 2: Bridge Release N<br/>Signed by EXISTING old_priv secret<br/>Fleets verify with old_pub & adopt [old_pub, new_pub]"]
    B1 --> S1["Step 3: Rotate GitHub Secret<br/>gh secret set OSCAR_RELEASE_SIGNING_PRIVATE_KEY<br/>Escrow new_priv in org vault & shred local file"]
    S1 --> B2["Step 4: Release N+1<br/>Signed automatically by new_priv<br/>Fleets on N verify cleanly with new_pub"]
    B2 --> C1["Step 5 (Optional, Release N+2)<br/>Remove retired old_pub PEM block<br/>from dist/release/release-signing-pubkey.pem"]
```

Exact operator commands:

```bash
# 1. Generate new Ed25519 keypair OUTSIDE the git checkout and append pubkey to bundle
#    (script refuses any --out-dir inside the git repository and writes private key mode 0600)
tools/init-release-signing-key.sh --rotate --out-dir "$HOME/.oscar-release-keys"

# 2. Escrow the generated private key in the ORNL shared secret vault immediately,
#    then commit ONLY the public key bundle for Bridge Release N:
git add dist/release/release-signing-pubkey.pem
git commit -m "chore(release): append bridge Ed25519 release signing public key"
git push

# 3. Cut & publish Bridge Release N (still signed by the PREVIOUS secret).
#    Wait until fleet deployments can bridge through Release N.

# 4. Rotate the GitHub Actions repository secret to the NEW private key:
gh secret set OSCAR_RELEASE_SIGNING_PRIVATE_KEY --repo ORNL/oscar \
  < "$HOME/.oscar-release-keys/oscar-release-signing-<UTC-STAMP>.key.pem"

# 5. Shred the local workstation private key once vault escrow + secret upload are verified:
shred -u "$HOME/.oscar-release-keys/oscar-release-signing-<UTC-STAMP>.key.pem"

# 6. Cut Release N+1 (signed with the new key). Optionally prune the retired first PEM block in N+2.
```

> **Emergency Compromise / Break-Glass Rotation:** If the private key is ever suspected compromised, run `tools/init-release-signing-key.sh --force` to replace `dist/release/release-signing-pubkey.pem` immediately, update `OSCAR_RELEASE_SIGNING_PRIVATE_KEY`, publish an emergency security release, and instruct site administrators to replace `secrets/release-signing-pubkey.pem` (or `/etc/oscar/release-signing-pubkey.pem` / `%ProgramData%\OSCAR\release-signing-pubkey.pem`) out of band before applying the emergency bundle.

---

## 3. Rebuilding a 50-Lane Staging Runner & 10-Year Torture Fixture from Scratch

All examples below use RFC 5737 documentation IP addresses (`198.51.100.0/24`, `203.0.113.0/24`) and placeholder hostnames (`*.example.org`). Never commit real site IPs, internal hostnames, or private tailnet domains to any repository.

### 3.1 Rebuilding a Bare-Metal 50-Lane Staging Certification Host

A self-contained 50-lane staging node certifies both `main` baselines and isolated contributor branches via [`.github/workflows/staging-50-lane-certification.yml`](../.github/workflows/staging-50-lane-certification.yml) without giving contributors SSH or LAN access.

**Recommended Hardware:**
- Bare-metal x86-64 host (`12–16` physical cores, `32–64 GiB` RAM, `2 TB+` NVMe SSD dedicated to OpenZFS or Btrfs snapshots) running Ubuntu Server 24.04 or 26.04 LTS.

**Build Steps:**
1. **Provision OS & Snapshot Storage Pool:**
   - Install Ubuntu Server 24.04/26.04 LTS and run `sudo bash oscar.sh prepare-host --configure-ufw` from the baseline OSCAR release bundle.
   - Place the OSCAR staging storage root (e.g., `/srv/oscar-test/oscar-storage` and Docker volume backing store) on an **OpenZFS dataset** (or Btrfs subvolume) so `@pre-test` snapshots and rollbacks complete in `< 2 s`.
2. **Deploy Co-Located Emulators & Network Egress Isolation:**
   - Run the isolated simulator stack on the staging host:
     - `NSDDSiteSim` (50 simulated Rapiscan RPM lanes on loopback/private simulator bridge, e.g., `http://198.51.100.10:8000`)
     - `Camera-emulator` (50+ synthetic RTSP H.264 camera streams + OCR test reels)
     - `oscar-nii-smb-share` (read-only SMBv3 share hosting WCO UFF 2.0/3.0.0 test archives)
   - Apply `DOCKER-USER` iptables/nftables rules blocking outbound container egress to the lab LAN while permitting loopback/bridge simulator traffic.
   - Initialize the baseline 50-lane OSCAR deployment (`sudo bash oscar.sh init --hostname oscar-staging.example.org`), import the canonical 50-lane CSV (`ORNL/oscar-regression/fixtures/oscar-50-lane-config.csv`), verify `50/50` online lanes & cameras, and record the clean baseline snapshot.
3. **Install `ORNL/oscar-regression` & Root-Owned `/usr/local/bin/oscar-self-test` Wrapper:**
   - Clone `ORNL/oscar-regression` into a root-managed directory (e.g., `/opt/oscar-regression`), install Node.js 22 LTS + Playwright Chromium (`npm ci && npm run install:browser`), and create a `0600` root-owned `.env` with all 4 safety interlocks (`OSCAR_TEST_TARGET_ACK`, `RPM_EMULATOR_TARGET_ACK`, `RPM_LANE_MAPPING_ACK`, `OSCAR_STORAGE_TARGET_ACK`).
   - Install `/usr/local/bin/oscar-self-test` (`root:root`, `0755`) supporting only the fixed subcommands invoked by `.github/workflows/staging-50-lane-certification.yml`: `run-smoke`, `run-full`, `run-branch-test` (which snapshots `@pre-test`, verifies the downloaded branch ZIP SHA-256 with zip-slip protection, upgrades staging ephemerally, runs the suite, and **always** rolls back `@pre-test` + restores baseline Docker image tags in a `finally` trap), and redacted report export (`export-redacted-report`).
4. **Configure the Four-Layer Non-Admin Self-Hosted GitHub Runner (`oscar-50-lane-staging`):**
   - Create a dedicated unprivileged OS user (`oscar-runner`, `/usr/sbin/nologin`, **NOT** in `docker`, `sudo`, or `adm` groups, with zero read access to `.env`, `secrets/`, `tls/`, ZFS, or raw `results/`).
   - Register the GitHub Actions runner on `ORNL/oscar` with label `oscar-50-lane-staging` running under `oscar-runner`.
   - Install a root-owned immutable `ACTIONS_RUNNER_HOOK_JOB_STARTED` script (referenced in the runner `.env`) that inspects `GITHUB_REPOSITORY`, `GITHUB_EVENT_NAME`, `GITHUB_REF`, and `GITHUB_WORKFLOW_REF` before step 0 and exits non-zero unless the job is a `workflow_dispatch` on `ORNL/oscar` from `refs/heads/main`.
   - Add `/etc/sudoers.d/95-oscar-runner` (`0440`) granting `NOPASSWD` strictly to `/usr/local/bin/oscar-self-test` (disallowing `--no-rollback` and disallowing arbitrary file paths).
   - Smoke-test via `gh workflow run staging-50-lane-certification.yml -R ORNL/oscar -f suite=smoke` (Admin) and verify a non-Admin `Write` account is blocked on baseline runs (`authorize-dispatch`) while succeeding on `deploy_branch=true` with a feature branch.

### 3.2 Rebuilding the Portable 10-Year 50-Lane Torture Fixture (`ten-year-seeder`)

All 10-year scale certification relies on the reproducible Btrfs loop-image generator in [`ORNL/oscar-regression/tools/ten-year-seeder`](https://github.com/ORNL/oscar-regression/tree/main/tools/ten-year-seeder) (never hand-crafted databases):

1. **Provision a Btrfs Backing Disk / Loop Image (`>= 120 GiB` free):**
   - Format an external NVMe SSD or sparse loop image with Btrfs (`mkfs.btrfs`) and create a `@baseline` subvolume so `snapshot-10yr.sh` can clone disposable read-write test runs in `< 2 s` (`btrfs subvolume snapshot`).
2. **Generate the 10-Year 50-Lane Dataset:**
   - From `ORNL/oscar-regression/tools/ten-year-seeder/`, run the Java seeder (`OscarTenYearSeeder`) followed by the Round-2 Cargo UFF & adjudication expander (`expand_round2_uff_and_adj.py`) against a clean OSCAR PostgreSQL 19 + archive target:
     - Seeds `50` fixed RPM lanes (`1,067` datastreams) + mobile `RS-350` & `Kromek D5` units across 10 years (`175k+` `oscar_archive_generation` rows, `~9.7M` occupancies, `~580k` alarms, `3.67M` `oscar_event_locator` rows, `532k+` permanent `adjudicationControl` records, `563k+` retained 5-JPEG media sets, `12,000` reports, `55,000` Cargo UFF SMBv3 archives, `181` users, and synthetic Predictive Subsystem Health drift/flapping/outage profiles).
     - **Non-negotiable inode invariant:** Seeded files MUST use `Files.copy` / Btrfs `FICLONE` reflinks (`nlink = 1`), **never** POSIX hardlinks (`Files.createLink`), so `dist/release/validate-storage-archive.sh` passes fail-closed hardlink checks during backup/restore phases.
3. **Freeze Golden Snapshot & Run All 6 Round-2 Torture Phases:**
   - Snapshot the seeded subvolume read-only (`@baseline`).
   - Run `run-round2-torture.sh` across all 6 phases (`1` Cargo UFF 55k index/truncation, `2` 48 reports + 18 Playwright UI checks, `3` coordinated backup/verify/restore + 4-tick continual USB backup, `4` 35-min live 50-lane Rapiscan churn across two `:05`/`:35` boundaries with `0.00 MiB` PG temp spill, `5` live mid-write UPS controlled shutdown, `fed` 2-node federation) and confirm `0` errors.
4. **Keep Seeder Synchronized With New Features:**
   - Whenever a release adds new PostgreSQL tables/columns, Parquet profiles, datastreams/controlstreams, bucket artifacts, reports, or Viewer pages, update `ORNL/oscar-regression/tools/ten-year-seeder` and re-freeze `@baseline` before signing off on the release (see [`REGRESSION_AND_RELEASE_CERTIFICATION.md`](REGRESSION_AND_RELEASE_CERTIFICATION.md#6-multi-repo-developer-checklist-adding-a-new-datastream-or-config-field-safely) item 6.7).

---

## 4. Updating, Testing & Vendoring `ORNL/osh-js`

`ORNL/oscar-viewer` consumes ORNL's Connected Systems fork [`ORNL/osh-js`](https://github.com/ORNL/osh-js) (default branch: `add-consys`) as an immutable GitHub commit tarball in [`ORNL/oscar-viewer/package.json`](https://github.com/ORNL/oscar-viewer/blob/main/package.json):

```json
"osh-js": "https://codeload.github.com/ORNL/osh-js/tar.gz/<40-char-commit-sha>"
```

### 4.1 Safe Update & Vendoring Procedure

1. **Develop & Merge in `ORNL/osh-js` (`add-consys`):**
   - Branch off `add-consys`, implement changes, run `osh-js` tests locally, open a PR targeting `add-consys`, and merge to obtain the permanent 40-character commit SHA.
   - **Never** pin a floating branch URL (`/tar.gz/add-consys`) or mutable tag in `web/oscar-viewer/package.json` — always pin the full 40-character SHA so `npm ci` and offline builds remain reproducible and verifiable.
2. **Update the Pin in `ORNL/oscar-viewer`:**
   ```bash
   cd web/oscar-viewer
   # Update "osh-js" in package.json to the new codeload tarball SHA, then refresh package-lock.json:
   npm install --package-lock-only
   npm ci
   ```
3. **Run All Mandatory `oscar-viewer` Bundle & Regression Checks:**
   ```bash
   cd web/oscar-viewer
   npm run validate:dependencies   # Fails on deprecated packages in package-lock.json
   npm run audit:dependencies      # Fails on disallowed high/critical advisories
   npm run validate:locales        # 4-locale parity check
   npm run lint                    # Strict tsc --noEmit
   npm run build                   # Runs postbuild scripts/verify-mqtt-bundle.js + verify-pwa-manifest.js!
   npm run test:component          # Cypress component suite
   ```
   > **MQTT Multiplexing Gate (`scripts/verify-mqtt-bundle.js`):** Every `npm run build` automatically inspects the compiled production chunks in `web/_next/static/chunks` to prove single-socket MQTT `MessagePort` multiplexing (`registerMessagePort`, `sharedMqttConnector`, `new MessageChannel`, and `messagePort` in `.worker.js`) is intact and that zero verbose MQTT subscribe/cache debug strings leaked into production bundles. If an `osh-js` refactor breaks these markers, fix it before merging.

### 4.2 Critical `osh-js` Query & Connection Gotchas (Do Not Regress!)

1. **`phenomenonTime` Stripping in `DataStream.streamObservations(...)` vs. `searchObservations(...)`:**
   - Inside `osh-js` (`source/core/consysapi/datastream/DataStream.js` line 58 and `source/core/sweapi/datastream/DataStream.js` line 58), `DataStream.streamObservations(...)` hardcodes:
     ```js
     observationFilter.toQueryString([], ['phenomenonTime'])
     ```
     which **silently strips `phenomenonTime`** from the outgoing query string!
   - By contrast, `DataStream.searchObservations(...)` returns an `ObservationsCollection` (`source/core/consysapi/Collection.js`) calling `this.filter.toQueryString()` with an empty exclusion list, preserving both `phenomenonTime` and `resultTime` on the pinned `add-consys` commit (`3a1521b66d55ffebc1898c456cda9c411f9fc72b`).
   - **Operational rule for maintainers:** Never pass `phenomenonTime`-only filters through `streamObservations`, never alter `Collection.js` / `DataStream.js` in a way that strips `phenomenonTime` or `resultTime` from `searchObservations`, and always pass bounded `phenomenonTime` / `resultTime` windows (preferring `resultTime` when targeting cross-version `DataStream` helpers or `/observations/count` fallbacks) so `OscarTieredObsStore` prunes historical Parquet generations in PostgreSQL instead of opening a multi-year DuckDB scan.
2. **Raw Unencoded `filter` Parameter in `Filter.toQueryString()`:**
   - `source/core/consysapi/Filter.js` appends `queryParameter + '=' + this.props[queryParameter]` **without** calling `encodeURIComponent(...)` (except replacing `+` with `%2B` on format fields). Every caller passing a CQL `filter` string into `new ObservationFilter({ filter: ... })` **must** pre-encode it with `encodeURIComponent(cql)`!
3. **Single-Socket Shared Realtime Leases (`SharedConnectionPool`):**
   - Never call `source.connect()` / `source.disconnect()` directly on shared lane `osh-js` datasources in React components; always acquire and release via `web/oscar-viewer/src/lib/data/oscar/SharedConnectionPool.ts` so 50-lane portals hold one multiplexed WebSocket instead of 100+ sockets.

---

## 5. Annual LTS & Dependency Maintenance Calendar

OSCAR `4.x` targets a **2031+ platform horizon** with continual in-place upgrades (`4.0.0 -> 4.x -> 5.x`). Follow this predictable maintenance cadence so security patches and LTS transitions never pile up into risky big-bang rewrites:

| Cadence | Maintenance Task | Target Repos / Files | Verification Gate |
| :--- | :--- | :--- | :--- |
| **Weekly** | Triage automated Dependabot PRs (`github-actions`, `docker`, `gomod`, `npm`, `gradle`). **Keep `bluenviron/mediamtx` pinned at `1.12.2`** in `dist/release/docker/oscar/Dockerfile` (newer `gortsplib` triggers TCP interleaved RTP corruption on physical Reolink RTSP cameras) until physically re-certified. | `.github/dependabot.yml` across `ORNL/oscar`, `osh-addons`, `osh-oakridge-modules`, `oscar-viewer` | All PR CI checks + `npm run audit:dependencies` |
| **Monthly** | Review CVE advisories on `eclipse-temurin:25-jre`, `postgres:19-trixie` (+ PGDG PostGIS 3.7 published to `ghcr.io/ornl/postgis:19-3.7`), `nginx/nginx-unprivileged`, `golang`, `python:alpine`, `tailscale/tailscale`, DuckDB JDBC, and Next.js / React. Refresh SHA-256 base-image digests in Dockerfiles when upstream security rebuilds land. | `dist/release/docker/**/Dockerfile`, `dist/release/postgis/Dockerfile`, `docker/postgis-base/Dockerfile`, `dist/release/compose*.yaml`, `web/oscar-viewer/package.json` | `./build-all.sh` + `staging-50-lane-certification.yml` (`smoke`) |
| **Quarterly** | Run a full 10-year torture check (`run-round2-torture.sh`), verify `oscar-ups` dry-run/controlled shutdown, run a destructive backup/restore drill, confirm Ed25519 signing key vault escrow access across >= 2 `@ORNL/oscar-maintainers`, and audit GitHub Actions runner OS patches on `oscar-50-lane-staging`. | `ORNL/oscar-regression/tools/ten-year-seeder`, staging runner, org secret vault | Round-2 phases `1–5, fed` `PASS`, `0` OOMs/restarts |
| **Annual (Q1/Q2)** | **JDK & Gradle Maintenance:** Update JDK 25 LTS patch digest (`eclipse-temurin:25.*`), evaluate Gradle minor releases (`./gradlew wrapper`), and re-verify JNI compatibility (`NativeClassLoader`, DuckDB JNI, JavaCPP/FFmpeg, OpenCV/ONNX PP-OCRv3, `SpecUtilsNativeLoader`). Before ever changing GC defaults, benchmark against G1GC + `-XX:+UseCompactObjectHeaders` + `-XX:G1PeriodicGCInterval=300000` on 50 lanes. | `dist/release/docker/oscar/Dockerfile`, `.github/workflows/{ci,release}.yml`, `gradle/wrapper/gradle-wrapper.properties` | `test-duckdb-native-temp.sh`, full Gradle tests, 1h 50-lane soak |
| **Annual (Q3/Q4)** | **PostgreSQL / PostGIS Major-Version Upgrade Drill:** When adopting a new PostgreSQL major release (e.g., `19 -> 20`), update `dist/release/postgis/Dockerfile` (`ENV PGDATA=/var/lib/postgresql/<major>/docker`), `dist/release/postgis/upgrade-pg-cluster.sh`, and `tools/test-postgres-major-upgrade.sh`, proving side-by-side atomic `.oscar-rollback-<old_major>` zero-copy rollback and exact per-table parity before releasing. | `dist/release/postgis/*`, `dist/release/oscar-storage.{sh,ps1}`, `tools/test-postgres-major-upgrade.sh` | `./tools/test-postgres-major-upgrade.sh` + live 10-year upgrade/rollback drill |
| **Annual (Q4)** | **Ed25519 Signing Key Hygiene Review:** Decide whether to execute a planned 2-release bridge rotation (`tools/init-release-signing-key.sh --rotate`, Section 2.3) and confirm retired keys are pruned after the fleet transitions. | `dist/release/release-signing-pubkey.pem`, `OSCAR_RELEASE_SIGNING_PRIVATE_KEY` | `./tools/test-system-update.sh` + signed release verification |
| **Biennial (Even Years)** | **Ubuntu LTS & Node.js LTS Certification:** Certify the new Ubuntu LTS release alongside the previous LTS across `configure-ubuntu-host.sh`, `oscar-setup.sh`, offline `.deb` closure builders (`tools/offline/`), and Bare-Metal Autoinstall USB Creator (`server` & `desktop` profiles). Advance `NODE_VERSION` in CI/release workflows and `engines.node` in `web/oscar-viewer/package.json`. | `dist/release/configure-ubuntu-host.sh`, `dist/release/ubuntu/*`, `tools/offline/*`, `.github/workflows/*` | Bare-metal Autoinstall USB boot test + dual-host `full` regression |

---

## 6. Quick Day-1 Verification Checklist for a New Lead Maintainer

Run this checklist on your first week to verify you hold every capability needed to ship an OSCAR release independently:

- [ ] Verified membership in `@ORNL/oscar-maintainers` with expected permissions across all 9 `ORNL/*` repositories.
- [ ] Verified required-reviewer permissions on `ORNL/oscar`'s `oscar-release-acceptance` GitHub Environment.
- [ ] Confirmed read access to the ORNL shared secret vault backup of `OSCAR_RELEASE_SIGNING_PRIVATE_KEY` (without copying it onto a laptop).
- [ ] Triggered a manual `smoke` run on `.github/workflows/staging-50-lane-certification.yml` and inspected the downloaded redacted report bundle.
- [ ] Executed `node tools/validate-release-metadata.js`, `node tools/validate-architecture-invariants.js`, and `./tools/test-academy.sh` locally with zero failures.
- [ ] Read [`STORAGE_INTERNALS.md`](STORAGE_INTERNALS.md), [`LIVE_VIDEO.md`](LIVE_VIDEO.md), and [`../AGENTS.md`](../AGENTS.md) so the 10-year `PARQUET_PRIMARY`, 2-session DuckDB, instant GOP-seeded HLS / zero-transcode ABR, zero-`docker.sock`, and 11-language invariants are second nature.
