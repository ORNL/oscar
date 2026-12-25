# Adding a Language to OSCAR (LTR & RTL Partner Guide)

This 1-page mechanical runbook explains how any maintainer or international partner site can add a new language — left-to-right (**LTR**) or right-to-left (**RTL**) — to OSCAR without editing React/TypeScript components, bloating the initial client JS bundle, or hitting hardcoded locale barriers.

For deep architectural internals of the unified Next.js Viewer + Admin (`osh-language` cookie & backend `ModuleI18nResolver` bridge), see [OSCAR Translation System](TRANSLATION_SYSTEM.md).

---

## 1. Two-Tier Locale Registry Model (`registry.json`)

All enabled locales are declared in a single source of truth: `web/oscar-viewer/src/locales/registry.json`. Each entry declares:

```json
{
  "code": "ar",
  "nativeName": "العربية",
  "englishName": "Arabic",
  "dir": "rtl",
  "tier": "full",
  "dayjsLocale": "ar",
  "hasManual": true,
  "hasVideoCaptions": true,
  "hasPdfManual": true
}
```

| Tier | Flags | What Ships | Current Languages |
| :--- | :--- | :--- | :--- |
| **`tier: "full"`** | `hasManual: true`, `hasVideoCaptions: true`, `hasPdfManual: true` | 100% in-software UI, Admin Console (`/admin/`) forms & in-UI manuals, 44 WebVTT video captions, **plus** release-built printable `typst` PDF manuals (all 11 published as standalone GitHub Release assets covered by Ed25519-signed `SHA256SUMS.txt(.sig)`; the 4 baseline PDFs `en/es/fr/el` plus all 11 Markdown manuals are bundled inside release ZIPs to keep `windows-x86_64-offline-full.zip` safely under GitHub's 2 GiB per-asset ceiling). | `en`, `es`, `fr`, `el`, `zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur` (`11`) |
| **`tier: "ui"`** | `hasManual: true`, `hasVideoCaptions: true`, `hasPdfManual: false` | Entry tier for newly scaffolded partner languages (`>= 95%` UI coverage with graceful English fallback, zero unknown keys, exact `{placeholder}` parity) before printable `typst` PDF generation is wired up. | *(available for new languages)* |

> **Operational Review Note:** All 11 built-in locales are verified for 100% key parity, `{placeholder}` integrity, LTR/RTL layout safety, and zero-overflow Typst PDF compilation out of the box. Partner sites deploying community- and AI-assisted packs (`zh`, `hi`, `ar`, `bn`, `pt`, `ru`, `ur`) should still conduct a native radiation-safety and operational terminology review (gamma/neutron alarm language, adjudication categories, and safety warnings) with local radiation protection officers before formal field sign-off.

### Promoting a Language to `hasPdfManual: true` Later

When a partner site wants printable `typst` release PDFs for a `"tier": "ui"` language:
1. Update the locale entry in `web/oscar-viewer/src/locales/registry.json` to `"tier": "full"` and `"hasPdfManual": true`.
2. Add the locale's title, language label, TOC heading, `expected_text` check, and required Noto/script font package in `tools/documentation/build-operator-manual-pdfs.sh`, `tools/documentation/operator-manual-template.typ`, and `.github/workflows/release.yml`.
3. Run `./tools/documentation/build-operator-manual-pdfs.sh <version>` and confirm zero page-edge bounding-box violations and zero `U+200B` text-layer artifacts.

---

## 2. Step-by-Step Mechanical Workflow

### Step 1 — Scaffold the Locale (Zero TypeScript Edits)

Run the one-command scaffolder from `web/oscar-viewer`:

```bash
cd web/oscar-viewer
npm run locale:add -- \
  --code <code> \
  --native "<Native Name>" \
  --english "<English Name>" \
  --dir <ltr|rtl> \
  --tier <ui|full> \
  --dayjs <dayjs-locale>
```

**Examples:**
- LTR (Japanese): `npm run locale:add -- --code ja --native "日本語" --english "Japanese" --dir ltr --tier ui --dayjs ja`
- RTL (Hebrew): `npm run locale:add -- --code he --native "עברית" --english "Hebrew" --dir rtl --tier ui --dayjs he`

The scaffolder registers the language in `src/locales/registry.json` and generates English-seeded skeletons for all **6 lazy per-locale JSON packs** (`4,121` total translation leaves):

```text
web/oscar-viewer/src/locales/<lang>/
├── ui.json           # Core console navigation, dashboard, event log, lane view, reports, settings
├── diagnostics.json  # Predictive subsystem health headlines, causes, checks & flight recorder
├── rules.json        # All 20 built-in oscar.builtin.* rule titles, descriptions, 67 params & 22 units
├── help.json         # In-app operator help drawer, glossary & field explanations
├── training.json     # Guided walkthrough & 23 interactive Training Sandbox lab scripts
└── admin.json        # Zero-SSH Host Administration, extensions & federation controls
```

Because `LanguageContext.tsx` keeps only `en` in the initial bundle and dynamically `import()`s the 6 packs for every non-English locale on demand, adding any number of languages keeps the initial client JS bundle size flat (**O(1)**).

### Step 2 — Translate All Resource Families Across Repositories

Translate display strings only (preserve JSON keys, `{0}` / `{placeholder}` tokens, `DIAG-*` codes, URLs, and enum constants; save all files as UTF-8):

| Surface | Repository & Paths | Scope |
| :--- | :--- | :--- |
| **OSCAR Viewer UI & Rules** | `ORNL/oscar-viewer`: `src/locales/<lang>/{ui,diagnostics,rules,help,training,admin}.json` | `6` lazy JSON packs (`4,121` leaves) + `registry.json` |
| **Java Admin & Module Forms** | `ORNL/osh-core`, `ORNL/osh-addons`, `ORNL/osh-oakridge-modules`: `ConfigMessages_<lang>.properties` (`30` files), `AdminMessages_<lang>.properties`, and `BasicSessionAuthenticator` `/login` strings | `30` `ConfigMessages_*.properties` bundles + Admin UI + `/login` |
| **In-UI Admin Console (`/admin/`) Manuals** | `ORNL/osh-core`, `ORNL/osh-addons`, `ORNL/osh-oakridge-modules`: package-local `README_<lang>.md` (`24` files, including the main operator manual under `sensorhub-service-oscar/.../i18n/README_<lang>.md`) | `24` in-UI Markdown help files (keep `# ... OSCAR <version>` H1 and Section `4.3` numeric defaults table intact) |
| **Multi-Tenant Academy Proxy** | `ORNL/oscar`: `dist/release/docker/academy-proxy/ui.go` (`academyLocales` + `academyLocaleNav`) and `main_test.go` | Sign-in, boot splash, ended, capacity, session error, and `503` maintenance pages (`Dir: "ltr"` or `"rtl"`) |
| **NMT Maintenance DTC Catalog** | `ORNL/oscar`: `tools/nmt-handoff-sdk/schemas/dtc-catalog-i18n.v1.json` | All `20` `DIAG-*` titles & summaries + `severities`, `indicatorStates`, `serviceCategories`, `resolutionActions` |
| **How-To Video Captions** | `ORNL/oscar-video-guides`: `captions/<lang>/01-*.vtt` … `44-*.vtt` | `44` WebVTT caption tracks (SRT optional) |

---

## 3. Built-In RTL (`dir="rtl"`) Foundation

Right-to-left scripts (such as Arabic `ar`, Urdu `ur`, Hebrew `he`, and Persian `fa`) work out of the box once `"dir": "rtl"` is declared in `registry.json`:

- **OSCAR Viewer:** `LanguageContext.tsx` updates `document.documentElement.dir = localeMeta.dir` and `document.documentElement.lang = localeMeta.code`, switches MUI `theme.direction`, and conditionally mounts an Emotion cache with `stylis-plugin-rtl` (zero runtime cost for LTR locales). Layout spacing across `<OverflowTabs>`, side drawers, navigation, and tables uses CSS logical properties (`margin-inline-start`, `padding-inline-end`, `inset-inline-end`).
- **Automated RTL Guard:** `web/oscar-viewer/src/app/_components/common/RtlLayout.cy.tsx` (Cypress component suite) verifies RTL document direction, mirrored layout alignment, and zero clipped controls.
- **Academy Proxy:** Setting `Dir: "rtl"` on a `localeStrings` entry in `dist/release/docker/academy-proxy/ui.go` automatically renders `<html lang="<code>" dir="rtl">` across sign-in, boot splash, ended, capacity, session error, and `503` maintenance templates.

---

## 4. Mandatory Verification Commands

Run every check below before opening coordinated pull requests (use matching branch names across repositories):

```bash
# 1. OSCAR Viewer: exact key + {placeholder} parity across all registered locales, invariants, lint, build & RTL/component tests
(cd web/oscar-viewer \
  && npm run validate:locales \
  && npm run validate:invariants \
  && npm run lint \
  && npm run build \
  && npm run test:component)

# 2. Root OSCAR: cross-repo 20-rule / 67-param / 20-DTC parity across all registered locales & release metadata checks
node tools/validate-architecture-invariants.js
node tools/validate-release-metadata.js

# 3. Multi-Tenant Academy Proxy: all localized templates + RTL dir="rtl" assertions
./tools/test-academy.sh

# 4. NMT Maintenance Handoff SDK (TypeScript/Node.js + Python)
node tools/nmt-handoff-sdk/typescript/test_oscar_handoff_sdk.mjs
python3 -m unittest discover -s tools/nmt-handoff-sdk/python -v

# 5. Java Admin, ConfigMessages & /login i18n unit tests
./gradlew --no-parallel :sensorhub-security-basic-session:test
```
