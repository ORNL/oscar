#!/usr/bin/env node

'use strict';

const fs = require('node:fs');
const path = require('node:path');

const repositoryRoot = path.resolve(__dirname, '..');

const failures = [];
function fail(check, message) {
    failures.push(`[${check}] ${message}`);
}

function walkFiles(dir, options = {}) {
    const { excludeDirs = new Set() } = options;
    const results = [];
    if (!fs.existsSync(dir)) {
        return results;
    }
    const stack = [dir];
    while (stack.length > 0) {
        const current = stack.pop();
        for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
            if (entry.isDirectory()) {
                if (!excludeDirs.has(entry.name)) {
                    stack.push(path.join(current, entry.name));
                }
            } else if (entry.isFile()) {
                results.push(path.join(current, entry.name));
            }
        }
    }
    return results.sort();
}

function rel(absolutePath) {
    return path.relative(repositoryRoot, absolutePath).split(path.sep).join('/');
}

/**
 * Extract a balanced `{ ... }` substring starting at `openBraceIndex`.
 * Respects single-quoted, double-quoted, template strings, and line/block comments.
 */
function extractBalancedBraces(source, openBraceIndex) {
    let depth = 0;
    let inSingle = false;
    let inDouble = false;
    let inTemplate = false;
    let inLineComment = false;
    let inBlockComment = false;

    for (let i = openBraceIndex; i < source.length; i += 1) {
        const ch = source[i];
        const next = source[i + 1];

        if (inLineComment) {
            if (ch === '\n') inLineComment = false;
            continue;
        }
        if (inBlockComment) {
            if (ch === '*' && next === '/') {
                inBlockComment = false;
                i += 1;
            }
            continue;
        }
        if (inSingle) {
            if (ch === '\\') { i += 1; continue; }
            if (ch === '\'') inSingle = false;
            continue;
        }
        if (inDouble) {
            if (ch === '\\') { i += 1; continue; }
            if (ch === '"') inDouble = false;
            continue;
        }
        if (inTemplate) {
            if (ch === '\\') { i += 1; continue; }
            if (ch === '`') inTemplate = false;
            continue;
        }

        if (ch === '/' && next === '/') {
            inLineComment = true;
            i += 1;
            continue;
        }
        if (ch === '/' && next === '*') {
            inBlockComment = true;
            i += 1;
            continue;
        }
        if (ch === '\'') { inSingle = true; continue; }
        if (ch === '"') { inDouble = true; continue; }
        if (ch === '`') { inTemplate = true; continue; }

        if (ch === '{') {
            depth += 1;
        } else if (ch === '}') {
            depth -= 1;
            if (depth === 0) {
                return source.slice(openBraceIndex, i + 1);
            }
        }
    }
    return null;
}

/**
 * Find the balanced `{ ... }` block assigned to a named JS/TS object property inside `objectBody`.
 */
function findPropertyObjectBlock(objectBody, propertyKey) {
    const escaped = propertyKey.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const keyRe = new RegExp(`(?:^|[\\s,{])(?:'${escaped}'|"${escaped}"|${escaped})\\s*:\\s*\\{`, 'm');
    const match = keyRe.exec(objectBody);
    if (!match) {
        return null;
    }
    const openBrace = match.index + match[0].length - 1;
    return extractBalancedBraces(objectBody, openBrace);
}

// =============================================================================
// Check 1: Zero docker.sock inside any Compose file or Dockerfile
// =============================================================================
function checkZeroDockerSock() {
    const releaseDir = path.join(repositoryRoot, 'dist/release');
    const candidates = walkFiles(releaseDir, { excludeDirs: new Set(['__pycache__']) })
        .filter((filePath) => {
            const base = path.basename(filePath);
            return /^compose(?:\.[^/]+)?\.ya?ml$/i.test(base) || /^Dockerfile(?:\.[^/]+)?$/i.test(base);
        });

    if (candidates.length === 0) {
        fail('docker-sock', 'No Compose files or Dockerfiles found under dist/release.');
        return 0;
    }

    for (const filePath of candidates) {
        const lines = fs.readFileSync(filePath, 'utf8').split(/\r?\n/);
        lines.forEach((line, index) => {
            const trimmed = line.trim();
            if (!trimmed || trimmed.startsWith('#')) {
                return;
            }
            if (/docker\.sock/i.test(trimmed)) {
                fail('docker-sock', `${rel(filePath)}:${index + 1} references docker.sock: ${trimmed}`);
            }
        });
    }
    return candidates.length;
}

// =============================================================================
// Check 2: Cross-Repo 20-Rule Registry-Aware Locale Parity (Java <-> Viewer <-> NMT DTC JSON)
// =============================================================================
const DEFAULT_LOCALE_CODES = ['en', 'es', 'fr', 'el'];

function loadLocaleRegistry() {
    const registryPath = path.join(repositoryRoot, 'web/oscar-viewer/src/locales/registry.json');
    if (!fs.existsSync(registryPath)) {
        return {
            fromRegistry: false,
            allLocales: [...DEFAULT_LOCALE_CODES],
            nonEnglishLocales: DEFAULT_LOCALE_CODES.filter((c) => c !== 'en'),
        };
    }

    let parsed;
    try {
        parsed = JSON.parse(fs.readFileSync(registryPath, 'utf8'));
    } catch (err) {
        fail('rules-i18n', `Failed to parse ${rel(registryPath)}: ${err.message}`);
        return {
            fromRegistry: false,
            allLocales: [...DEFAULT_LOCALE_CODES],
            nonEnglishLocales: DEFAULT_LOCALE_CODES.filter((c) => c !== 'en'),
        };
    }

    const rawEntries = Array.isArray(parsed)
        ? parsed
        : Array.isArray(parsed?.locales)
            ? parsed.locales
            : [];
    const seen = new Set();
    const allLocales = [];
    for (const entry of rawEntries) {
        const code = typeof entry?.code === 'string' ? entry.code.trim().toLowerCase() : '';
        if (!code) {
            fail('rules-i18n', `${rel(registryPath)} contains an entry with missing/empty "code".`);
            continue;
        }
        if (entry.dir && entry.dir !== 'ltr' && entry.dir !== 'rtl') {
            fail('rules-i18n', `${rel(registryPath)} locale "${code}" has invalid dir "${entry.dir}" (expected "ltr" or "rtl").`);
        }
        if (!seen.has(code)) {
            seen.add(code);
            allLocales.push(code);
        }
    }
    if (!seen.has('en')) {
        fail('rules-i18n', `${rel(registryPath)} must include canonical locale "en".`);
    }
    if (allLocales.length < 4) {
        fail('rules-i18n', `${rel(registryPath)} must declare at least the 4 baseline locales (found ${allLocales.length}).`);
    }
    return {
        fromRegistry: true,
        allLocales,
        nonEnglishLocales: allLocales.filter((c) => c !== 'en'),
    };
}

function parseJavaBuiltinRules(healthDir) {
    const javaFiles = walkFiles(healthDir).filter((f) => f.endsWith('.java'));
    const ruleConstants = new Map();
    const rules = new Map();
    const units = new Set();

    // Pass 1: Collect all RULE_* constants across diagnostics/health/**/*.java
    for (const filePath of javaFiles) {
        const src = fs.readFileSync(filePath, 'utf8');
        for (const m of src.matchAll(/\b(?:public\s+)?static\s+final\s+String\s+(RULE_[A-Z0-9_]+)\s*=\s*"(oscar\.builtin\.[a-z0-9.-]+)"\s*;/g)) {
            ruleConstants.set(m[1], m[2]);
        }
    }

    const extractParamsFromText = (text) => {
        const params = [];
        const paramRe = /(?:RuleParameterDescriptor\.of(?:Double|Int|Boolean|String)|new\s+RuleParameterDescriptor)\s*\(\s*"([^"]+)"\s*,[^,]+,[^,]+,[^,]+,\s*"([^"]*)"/g;
        for (const pm of text.matchAll(paramRe)) {
            params.push({ key: pm[1], unit: pm[2] });
            if (pm[2]) units.add(pm[2]);
        }
        return params;
    };

    // Pass 2a: Parse inline builtin(...) declarations (current BuiltinSubsystemAssessmentRules.java)
    for (const filePath of javaFiles) {
        const src = fs.readFileSync(filePath, 'utf8');
        if (src.includes('builtin(')) {
            const blocks = src.split(/\bbuiltin\s*\(/).slice(1);
            for (const block of blocks) {
                const idMatch = block.match(/^\s*(?:[A-Za-z0-9_]+\.)?(RULE_[A-Z0-9_]+)|^\s*"(oscar\.builtin\.[a-z0-9.-]+)"/);
                if (!idMatch) continue;
                const ruleId = idMatch[2] || ruleConstants.get(idMatch[1]);
                if (!ruleId) continue;
                const params = extractParamsFromText(block);
                if (!rules.has(ruleId) || params.length > rules.get(ruleId).length) {
                    rules.set(ruleId, params);
                }
            }
        }

        // Pass 2b: Parse standalone per-rule SPI classes (future #196 extraction under rule/ or rules/)
        const ruleIdMethod = src.match(/public\s+String\s+ruleId\s*\(\s*\)\s*\{\s*return\s+(?:(?:[A-Za-z0-9_]+\.)?(RULE_[A-Z0-9_]+)|"(oscar\.builtin\.[a-z0-9.-]+)")\s*;/);
        if (ruleIdMethod) {
            const ruleId = ruleIdMethod[2] || ruleConstants.get(ruleIdMethod[1]);
            if (ruleId) {
                const params = extractParamsFromText(src);
                if (!rules.has(ruleId) || params.length > rules.get(ruleId).length) {
                    rules.set(ruleId, params);
                }
            }
        }
    }

    // Pass 3: Collect all DIAG-* codes from SubsystemHealthModels.java
    const modelsPath = path.join(healthDir, 'SubsystemHealthModels.java');
    const dtcCodes = [];
    if (fs.existsSync(modelsPath)) {
        const modelsSrc = fs.readFileSync(modelsPath, 'utf8');
        for (const m of modelsSrc.matchAll(/DIAG_[A-Z0-9_]+\s*\(\s*"(DIAG-[A-Z0-9-]+)"/g)) {
            dtcCodes.push(m[1]);
        }
    }

    return { rules, units, dtcCodes };
}

function loadViewerRuleTranslations(registry) {
    const localesDir = path.join(repositoryRoot, 'web/oscar-viewer/src/locales');
    const { fromRegistry, allLocales, nonEnglishLocales } = registry;

    // Registry-driven per-locale JSON packs (src/locales/<lang>/rules.json)
    const nonEnglishPackPaths = nonEnglishLocales.map((loc) => path.join(localesDir, loc, 'rules.json'));
    const hasAnyJsonPack = nonEnglishPackPaths.some((p) => fs.existsSync(p))
        || fs.existsSync(path.join(localesDir, 'en', 'rules.json'));

    if (fromRegistry || hasAnyJsonPack) {
        const localesToCheck = fs.existsSync(path.join(localesDir, 'en', 'rules.json'))
            ? allLocales
            : nonEnglishLocales;
        const byLocale = {};
        const unitsByLocale = {};
        for (const loc of localesToCheck) {
            const packPath = path.join(localesDir, loc, 'rules.json');
            if (!fs.existsSync(packPath)) {
                fail('rules-i18n', `Missing Viewer rule translation pack: ${rel(packPath)}`);
                continue;
            }
            const pack = JSON.parse(fs.readFileSync(packPath, 'utf8'));
            byLocale[loc] = pack.rules || pack;
            unitsByLocale[loc] = pack.units || null;
        }
        return { source: 'json-packs', localesToCheck, byLocale, unitsByLocale };
    }

    // Pre-#198 inline TypeScript catalog (DiagnosticsRuleTranslations.ts)
    const tsPath = path.join(repositoryRoot, 'web/oscar-viewer/src/lib/data/oscar/DiagnosticsRuleTranslations.ts');
    if (!fs.existsSync(tsPath)) {
        fail('rules-i18n', `Missing Viewer rule translations file: ${rel(tsPath)}`);
        return null;
    }
    const tsSrc = fs.readFileSync(tsPath, 'utf8');

    const rulesMarker = tsSrc.indexOf('BUILTIN_RULE_TRANSLATIONS');
    const rulesOpenBrace = rulesMarker >= 0 ? tsSrc.indexOf('{', tsSrc.indexOf('=', rulesMarker)) : -1;
    const rulesBody = rulesOpenBrace >= 0 ? extractBalancedBraces(tsSrc, rulesOpenBrace) : null;
    if (!rulesBody) {
        fail('rules-i18n', `Could not parse BUILTIN_RULE_TRANSLATIONS in ${rel(tsPath)}`);
        return null;
    }

    const unitsMarker = tsSrc.indexOf('BUILTIN_UNIT_TRANSLATIONS');
    const unitsOpenBrace = unitsMarker >= 0 ? tsSrc.indexOf('{', tsSrc.indexOf('=', unitsMarker)) : -1;
    const unitsBody = unitsOpenBrace >= 0 ? extractBalancedBraces(tsSrc, unitsOpenBrace) : null;
    if (!unitsBody) {
        fail('rules-i18n', `Could not parse BUILTIN_UNIT_TRANSLATIONS in ${rel(tsPath)}`);
        return null;
    }

    return { source: 'ts-inline', localesToCheck: nonEnglishLocales, tsPath, rulesBody, unitsBody };
}

function checkBuiltinRulesAndDtcParity() {
    const healthDir = path.join(
        repositoryRoot,
        'include/osh-oakridge-modules/services/sensorhub-service-oscar/src/main/java/com/botts/impl/service/oscar/diagnostics/health',
    );
    if (!fs.existsSync(healthDir)) {
        fail('rules-i18n', `Missing submodule directory: ${rel(healthDir)} (checkout with submodules: recursive)`);
        return null;
    }

    const { rules, units, dtcCodes } = parseJavaBuiltinRules(healthDir);
    if (rules.size < 20) {
        fail('rules-i18n', `Expected >= 20 built-in oscar.builtin.* rules in Java, parsed ${rules.size}.`);
    }
    if (dtcCodes.length < 20) {
        fail('rules-i18n', `Expected >= 20 DIAG-* codes in SubsystemHealthModels.java, parsed ${dtcCodes.length}.`);
    }

    const registry = loadLocaleRegistry();
    const viewerRules = loadViewerRuleTranslations(registry);
    const { allLocales, nonEnglishLocales } = registry;
    let totalParams = 0;

    if (viewerRules && viewerRules.source === 'ts-inline') {
        for (const [ruleId, params] of rules) {
            totalParams += params.length;
            const ruleObj = findPropertyObjectBlock(viewerRules.rulesBody, ruleId);
            if (!ruleObj) {
                fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing rule "${ruleId}".`);
                continue;
            }
            for (const loc of nonEnglishLocales) {
                const locObj = findPropertyObjectBlock(ruleObj, loc);
                if (!locObj) {
                    fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing locale "${loc}" for rule "${ruleId}".`);
                    continue;
                }
                if (!/\bdisplayName\s*:\s*\n?\s*['"`][^'"`]+['"`]/.test(locObj)) {
                    fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing non-empty displayName for "${ruleId}" (${loc}).`);
                }
                if (!/\bdescription\s*:\s*\n?\s*['"`][^'"`]+['"`]/.test(locObj)) {
                    fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing non-empty description for "${ruleId}" (${loc}).`);
                }
                const paramsObj = findPropertyObjectBlock(locObj, 'params');
                if (!paramsObj) {
                    fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing params block for "${ruleId}" (${loc}).`);
                    continue;
                }
                for (const p of params) {
                    const pEsc = p.key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
                    const pRe = new RegExp(`(?:^|[\\s,{])(?:'${pEsc}'|"${pEsc}"|${pEsc})\\s*:\\s*\\n?\\s*['"\`][^'"\`]+['"\`]`, 'm');
                    if (!pRe.test(paramsObj)) {
                        fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing parameter "${p.key}" for "${ruleId}" (${loc}).`);
                    }
                }
            }
        }

        for (const loc of nonEnglishLocales) {
            const locUnitsObj = findPropertyObjectBlock(viewerRules.unitsBody, loc);
            if (!locUnitsObj) {
                fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing BUILTIN_UNIT_TRANSLATIONS.${loc}.`);
                continue;
            }
            for (const unit of units) {
                const uEsc = unit.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
                const uRe = new RegExp(`(?:^|[\\s,{])(?:'${uEsc}'|"${uEsc}"|${uEsc})\\s*:\\s*['"\`][^'"\`]+['"\`]`, 'm');
                if (!uRe.test(locUnitsObj)) {
                    fail('rules-i18n', `DiagnosticsRuleTranslations.ts is missing unit "${unit}" in BUILTIN_UNIT_TRANSLATIONS.${loc}.`);
                }
            }
        }
    } else if (viewerRules && viewerRules.source === 'json-packs') {
        const packLocales = viewerRules.localesToCheck;
        for (const [ruleId, params] of rules) {
            totalParams += params.length;
            for (const loc of packLocales) {
                if (!viewerRules.byLocale[loc]) continue;
                const entry = viewerRules.byLocale[loc]?.[ruleId];
                if (!entry) {
                    fail('rules-i18n', `src/locales/${loc}/rules.json is missing rule "${ruleId}".`);
                    continue;
                }
                if (!entry.displayName?.trim()) {
                    fail('rules-i18n', `src/locales/${loc}/rules.json is missing displayName for "${ruleId}".`);
                }
                if (!entry.description?.trim()) {
                    fail('rules-i18n', `src/locales/${loc}/rules.json is missing description for "${ruleId}".`);
                }
                for (const p of params) {
                    if (!entry.params?.[p.key]?.trim()) {
                        fail('rules-i18n', `src/locales/${loc}/rules.json is missing parameter "${p.key}" for "${ruleId}".`);
                    }
                }
            }
        }
        for (const loc of packLocales) {
            if (!viewerRules.byLocale[loc]) continue;
            if (!viewerRules.unitsByLocale[loc]) {
                if (loc !== 'en') {
                    fail('rules-i18n', `src/locales/${loc}/rules.json is missing top-level "units" map.`);
                }
                continue;
            }
            for (const unit of units) {
                if (!viewerRules.unitsByLocale[loc]?.[unit]?.trim()) {
                    fail('rules-i18n', `src/locales/${loc}/rules.json is missing unit "${unit}".`);
                }
            }
        }
    }

    // Verify NMT DTC catalog across all registered locales plus all catalog-declared languages
    const dtcCatalogPath = path.join(repositoryRoot, 'tools/nmt-handoff-sdk/schemas/dtc-catalog-i18n.v1.json');
    let dtcLocaleCount = allLocales.length;
    if (!fs.existsSync(dtcCatalogPath)) {
        fail('rules-i18n', `Missing NMT DTC catalog: ${rel(dtcCatalogPath)}`);
    } else {
        const catalog = JSON.parse(fs.readFileSync(dtcCatalogPath, 'utf8'));
        const declaredLanguages = Array.isArray(catalog.languages)
            ? catalog.languages.map((c) => String(c).trim().toLowerCase()).filter(Boolean)
            : [];
        const dtcLocales = [...new Set([...allLocales, ...declaredLanguages])];
        dtcLocaleCount = dtcLocales.length;

        for (const loc of allLocales) {
            if (declaredLanguages.length > 0 && !declaredLanguages.includes(loc)) {
                fail('rules-i18n', `dtc-catalog-i18n.v1.json "languages" list is missing registered locale "${loc}".`);
            }
        }

        const catalogRuleIds = new Set();
        for (const dtcCode of dtcCodes) {
            const entry = catalog.dtcCodes?.[dtcCode];
            if (!entry) {
                fail('rules-i18n', `dtc-catalog-i18n.v1.json is missing DTC code "${dtcCode}".`);
                continue;
            }
            if (entry.ruleId) catalogRuleIds.add(entry.ruleId);
            for (const loc of dtcLocales) {
                if (!entry.title?.[loc]?.trim()) {
                    fail('rules-i18n', `dtc-catalog-i18n.v1.json is missing title.${loc} for "${dtcCode}".`);
                }
                if (!entry.summary?.[loc]?.trim()) {
                    fail('rules-i18n', `dtc-catalog-i18n.v1.json is missing summary.${loc} for "${dtcCode}".`);
                }
            }
        }
        for (const sectionName of ['severities', 'indicatorStates', 'serviceCategories', 'resolutionActions']) {
            const section = catalog[sectionName];
            if (!section || typeof section !== 'object') {
                fail('rules-i18n', `dtc-catalog-i18n.v1.json is missing section "${sectionName}".`);
                continue;
            }
            for (const [key, labels] of Object.entries(section)) {
                for (const loc of dtcLocales) {
                    if (!labels?.[loc]?.trim()) {
                        fail('rules-i18n', `dtc-catalog-i18n.v1.json is missing ${sectionName}.${key}.${loc}.`);
                    }
                }
            }
        }
        for (const ruleId of rules.keys()) {
            if (!catalogRuleIds.has(ruleId)) {
                fail('rules-i18n', `dtc-catalog-i18n.v1.json has no DTC entry referencing ruleId "${ruleId}".`);
            }
        }
    }

    return {
        ruleCount: rules.size,
        paramCount: totalParams,
        unitCount: units.size,
        dtcCount: dtcCodes.length,
        viewerLocaleCount: allLocales.length,
        dtcLocaleCount,
    };
}

// =============================================================================
// Check 3: Linux <-> Windows CLI Subcommand Parity
// =============================================================================
const LINUX_ONLY_SUBCOMMANDS = new Set([
    'academy',             // Linux SO_PEERCRED multi-tenant Academy host stack
    'apply-site-network',  // Ubuntu netplan site-network transition
    'configure-wifi',      // Ubuntu optional WPA2/WPA3-Personal Wi-Fi helper (Ethernet stays primary)
    'discover-devices',    // Linux ethtool/arp-scan sensor-LAN discovery
    'firstboot-wizard',    // Ubuntu Server bare-metal first-boot TUI wizard
    'identify-nics',       // Linux ethtool physical NIC identification
    'macos',               // macOS Apple vz/Lima headless ext4 VM runtime (oscar-macos-vm.sh)
    'os-patch',            // Ubuntu Linux SCADA host OS & Docker security patching (connected + air-gapped)
    'rollback-network',    // Ubuntu netplan rollback helper
    'stage-site-network',  // Ubuntu netplan staging helper
    'wizard',              // Alias for firstboot-wizard
]);

const WINDOWS_ONLY_SUBCOMMANDS = new Set([
    'maintenance-gui',     // Windows WinForms GUI Maintenance Utility (Start Menu + S4U broker)
]);

function checkCliSubcommandParity() {
    const oscarSh = fs.readFileSync(path.join(repositoryRoot, 'dist/release/oscar.sh'), 'utf8');
    const setupSh = fs.readFileSync(path.join(repositoryRoot, 'dist/release/oscar-setup.sh'), 'utf8');
    const oscarBat = fs.readFileSync(path.join(repositoryRoot, 'dist/release/oscar.bat'), 'utf8');
    const setupPs1 = fs.readFileSync(path.join(repositoryRoot, 'dist/release/oscar-setup.ps1'), 'utf8');

    // 1. oscar.sh interactive menu commands
    const menuStart = oscarSh.indexOf('run_menu_command()');
    const menuEnd = oscarSh.indexOf('interactive_menu()');
    if (menuStart < 0 || menuEnd < 0 || menuEnd <= menuStart) {
        fail('cli-parity', 'Could not locate run_menu_command() in dist/release/oscar.sh.');
        return null;
    }
    const shMenuCmds = new Set();
    for (const m of oscarSh.slice(menuStart, menuEnd).matchAll(/^\s{8}([a-z0-9|-]+)\)/gm)) {
        for (const cmd of m[1].split('|')) {
            if (cmd !== 'exit' && cmd !== 'quit') shMenuCmds.add(cmd);
        }
    }

    // 2. oscar-setup.sh top-level commands (early dispatch + final case "$command_name")
    const setupShCmds = new Set();
    const usageStart = setupSh.indexOf('usage()');
    if (usageStart > 0) {
        for (const m of setupSh.slice(0, usageStart).matchAll(/^\s{4}([a-z0-9|-]+)\)/gm)) {
            for (const cmd of m[1].split('|')) {
                if (!cmd.startsWith('-')) setupShCmds.add(cmd);
            }
        }
    }
    const finalCaseIdx = setupSh.lastIndexOf('case "$command_name" in');
    if (finalCaseIdx < 0) {
        fail('cli-parity', 'Could not locate `case "$command_name" in` in dist/release/oscar-setup.sh.');
        return null;
    }
    for (const m of setupSh.slice(finalCaseIdx).matchAll(/^\s{4}([a-z0-9|-]+)\)/gm)) {
        for (const cmd of m[1].split('|')) {
            if (!cmd.startsWith('-')) setupShCmds.add(cmd);
        }
    }

    // 2b. Native oscar-ctl dispatch commands in oscar.sh (create-autoinstall-usb + all resolve_oscar_ctl blocks)
    const shCtlCmds = new Set();
    if (/if \[\[ \$\{1:-\} == create-autoinstall-usb \]\]; then[\s\S]*?exec "\$oscar_ctl_bin" image/.test(oscarSh)) {
        shCtlCmds.add('create-autoinstall-usb');
    }
    for (const shCtlBlock of oscarSh.matchAll(/if oscar_ctl_bin=\$\(resolve_oscar_ctl\); then([\s\S]*?)^fi\b/gm)) {
        for (const m of shCtlBlock[1].matchAll(/^\s{8}([a-z0-9|-]+)\)/gm)) {
            for (const cmd of m[1].split('|')) {
                if (!cmd.startsWith('-') && cmd !== '*') shCtlCmds.add(cmd);
            }
        }
    }

    // Check oscar.sh <-> oscar-setup.sh lockstep
    for (const cmd of setupShCmds) {
        if (!shMenuCmds.has(cmd)) {
            fail('cli-parity', `Linux subcommand "${cmd}" exists in dist/release/oscar-setup.sh but is missing from dist/release/oscar.sh menu.`);
        }
    }
    for (const cmd of shMenuCmds) {
        if (!setupShCmds.has(cmd)) {
            fail('cli-parity', `Linux subcommand "${cmd}" exists in dist/release/oscar.sh menu but is missing from dist/release/oscar-setup.sh.`);
        }
    }

    // 3. Windows commands (oscar.bat dispatch + oscar-setup.ps1 ValidateSet)
    const winCmds = new Set();
    const batCtlCmds = new Set();
    const batLabelDispatchesCtl = (labelName) => {
        if (!labelName) return false;
        const re = new RegExp(`(?:^|\\r?\\n):${labelName}\\r?\\n([\\s\\S]*?)(?=\\r?\\n:\\w|$)`, 'i');
        const lm = oscarBat.match(re);
        return Boolean(lm && /goto\s+run_oscar_ctl\b/i.test(lm[1]));
    };
    for (const m of oscarBat.matchAll(/if \/I "%~1"=="([^"]+)"(?:\s+goto\s+(\w+))?/g)) {
        const cmd = m[1].toLowerCase();
        const target = (m[2] || '').toLowerCase();
        if (cmd === '--menu') continue;
        winCmds.add(cmd);
        if (
            target === 'run_oscar_ctl'
            || (cmd === 'create-autoinstall-usb' && target === 'autoinstall_usb' && /:autoinstall_usb[\s\S]*?"%OSCAR_CTL%"/.test(oscarBat))
            || batLabelDispatchesCtl(target)
        ) {
            batCtlCmds.add(cmd);
        }
    }
    const vsMatch = setupPs1.match(/\[ValidateSet\(([^)]+)\)\]\s*\r?\n\s*\[string\]\$Command/i)
        || setupPs1.match(/\[ValidateSet\(([^)]+)\)\]/);
    if (!vsMatch) {
        fail('cli-parity', 'Could not parse [ValidateSet(...)] for $Command in dist/release/oscar-setup.ps1.');
        return null;
    }
    for (const m of vsMatch[1].matchAll(/'([^']+)'/g)) {
        winCmds.add(m[1].toLowerCase());
    }

    // Native oscar-ctl dispatch lockstep (oscar.sh <-> oscar.bat)
    for (const cmd of shCtlCmds) {
        if (!batCtlCmds.has(cmd)) {
            fail('cli-parity', `Native oscar-ctl subcommand "${cmd}" is dispatched in dist/release/oscar.sh but missing in dist/release/oscar.bat.`);
        }
    }
    for (const cmd of batCtlCmds) {
        if (!shCtlCmds.has(cmd)) {
            fail('cli-parity', `Native oscar-ctl subcommand "${cmd}" is dispatched in dist/release/oscar.bat but missing in dist/release/oscar.sh.`);
        }
    }

    const linuxAllCmds = new Set([...setupShCmds, ...shCtlCmds]);

    // Bidirectional parity check
    for (const cmd of linuxAllCmds) {
        if (!LINUX_ONLY_SUBCOMMANDS.has(cmd) && !winCmds.has(cmd)) {
            fail(
                'cli-parity',
                `Cross-platform subcommand "${cmd}" exists in Linux (oscar.sh/oscar-setup.sh) but is missing in Windows (oscar.bat/oscar-setup.ps1). ` +
                'Implement Windows parity or document it explicitly in LINUX_ONLY_SUBCOMMANDS if Linux-only.',
            );
        }
    }
    for (const cmd of winCmds) {
        if (!WINDOWS_ONLY_SUBCOMMANDS.has(cmd) && !linuxAllCmds.has(cmd)) {
            fail('cli-parity', `Subcommand "${cmd}" exists in Windows (oscar.bat/oscar-setup.ps1) but is missing in Linux (oscar.sh/oscar-setup.sh).`);
        }
    }
    for (const cmd of WINDOWS_ONLY_SUBCOMMANDS) {
        if (!winCmds.has(cmd)) {
            fail('cli-parity', `WINDOWS_ONLY_SUBCOMMANDS contains stale entry "${cmd}" not present in oscar.bat/oscar-setup.ps1.`);
        }
    }
    for (const cmd of LINUX_ONLY_SUBCOMMANDS) {
        if (!setupShCmds.has(cmd)) {
            fail('cli-parity', `LINUX_ONLY_SUBCOMMANDS contains stale entry "${cmd}" not present in oscar-setup.sh.`);
        }
    }

    const sharedCount = [...linuxAllCmds].filter((cmd) => winCmds.has(cmd)).length;
    return { sharedCount, linuxOnlyCount: LINUX_ONLY_SUBCOMMANDS.size };
}

// =============================================================================
// Check 4: update-version.js <-> validate-release-metadata.js Doc List Lockstep
// =============================================================================
function checkVersionToolDocLockstep() {
    const vrmSrc = fs.readFileSync(path.join(repositoryRoot, 'tools/validate-release-metadata.js'), 'utf8');
    const uvSrc = fs.readFileSync(path.join(repositoryRoot, 'tools/update-version.js'), 'utf8');

    const vrmBlockMatch = vrmSrc.match(/for \(const relativePath of \[([^\]]*)\]\) \{\s*requireOnlyOscarVersion/);
    const uvBlockMatch = uvSrc.match(/const VALIDATED_ROOT_DOCS = \[([\s\S]*?)\];/);
    if (!vrmBlockMatch || !uvBlockMatch) {
        fail('version-docs', 'Could not parse validated doc lists in validate-release-metadata.js / update-version.js.');
        return 0;
    }

    const vrmRootDocs = [...vrmBlockMatch[1].matchAll(/'([^']+)'/g)]
        .map((m) => m[1])
        .filter((p) => !p.startsWith('include/') && !p.startsWith('web/'));
    const uvDocs = new Set([...uvBlockMatch[1].matchAll(/'([^']+)'/g)].map((m) => m[1]));

    for (const docPath of vrmRootDocs) {
        if (!uvDocs.has(docPath)) {
            fail('version-docs', `tools/update-version.js VALIDATED_ROOT_DOCS is missing "${docPath}" enforced by validate-release-metadata.js.`);
        }
    }
    return vrmRootDocs.length;
}

// =============================================================================
// Check 5: Repository Sanitization Guard (zero private tailnets, CGNAT host IPs, keys, .DS_Store)
// =============================================================================
const ALLOWED_TAILNET_PLACEHOLDERS = new Set([
    'example-tailnet.ts.net',
    'your-tailnet.ts.net',
    'example.ts.net',
    'tailnet.ts.net',
]);

function checkRepositorySanitization() {
    const scanRoots = [
        path.join(repositoryRoot, 'dist/release'),
        path.join(repositoryRoot, 'docs'),
        path.join(repositoryRoot, '.github'),
    ];
    const extraFiles = [
        path.join(repositoryRoot, 'README.md'),
        path.join(repositoryRoot, 'AGENTS.md'),
    ].filter((p) => fs.existsSync(p));

    const excludeDirs = new Set(['__pycache__', 'video-guides', '.git', 'node_modules']);
    const textExtensions = new Set([
        '.md', '.sh', '.ps1', '.bat', '.py', '.go', '.yaml', '.yml', '.json',
        '.conf', '.env', '.example', '.sql', '.txt', '.c', '.js', '.mjs', '.ts',
    ]);

    const filesToScan = [...extraFiles];
    for (const rootDir of scanRoots) {
        for (const filePath of walkFiles(rootDir, { excludeDirs })) {
            const base = path.basename(filePath);
            if (base === '.DS_Store') {
                fail('sanitization', `Tracked/present .DS_Store file found: ${rel(filePath)}`);
                continue;
            }
            const ext = path.extname(base).toLowerCase();
            if (textExtensions.has(ext) || base === 'Dockerfile' || base === '.env.example' || base === 'CODEOWNERS') {
                filesToScan.push(filePath);
            }
        }
    }

    // Also verify no .DS_Store exists at repository root or tools/
    for (const checkDir of [repositoryRoot, path.join(repositoryRoot, 'tools')]) {
        if (fs.existsSync(path.join(checkDir, '.DS_Store'))) {
            fail('sanitization', `Stray .DS_Store found in ${rel(checkDir) || '.'}`);
        }
    }

    const tailnetRe = /\b([a-z0-9-]+(?:\.[a-z0-9-]+)*\.ts\.net)\b/gi;
    const cgnatHostRe = /\b100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}(?:\/\d{1,2})?\b/g;
    const tailscaleUlaRe = /\bfd7a:115c:a1e0:[0-9a-f:]*/gi;
    const pemPrivKeyBodyRe = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----\r?\n[A-Za-z0-9+/=]{20,}/;
    const ghTokenRe = /\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b/;

    for (const filePath of filesToScan) {
        const text = fs.readFileSync(filePath, 'utf8');
        const relPath = rel(filePath);

        for (const m of text.matchAll(tailnetRe)) {
            const domain = m[1].toLowerCase();
            const isPlaceholder = [...ALLOWED_TAILNET_PLACEHOLDERS].some(
                (suffix) => domain === suffix || domain.endsWith(`.${suffix}`),
            );
            if (!isPlaceholder) {
                fail('sanitization', `${relPath} contains non-placeholder Tailscale domain "${m[1]}".`);
            }
        }

        for (const m of text.matchAll(cgnatHostRe)) {
            if (m[0] !== '100.64.0.0/10') {
                fail('sanitization', `${relPath} contains private CGNAT/Tailscale host IP "${m[0]}".`);
            }
        }

        if (tailscaleUlaRe.test(text)) {
            fail('sanitization', `${relPath} contains a private Tailscale IPv6 ULA address (fd7a:115c:a1e0::).`);
        }

        if (pemPrivKeyBodyRe.test(text)) {
            fail('sanitization', `${relPath} contains embedded PEM private key material.`);
        }

        if (ghTokenRe.test(text)) {
            fail('sanitization', `${relPath} contains a GitHub personal access token literal.`);
        }
    }

    return filesToScan.length;
}

// =============================================================================
// Check 6: Cross-Repo Predictive Diagnostics Metric Contract Guard (Java <-> Viewer)
// =============================================================================
function checkDiagnosticsMetricContract() {
    const healthDir = path.join(
        repositoryRoot,
        'include/osh-oakridge-modules/services/sensorhub-service-oscar/src/main/java/com/botts/impl/service/oscar/diagnostics/health',
    );
    const evaluatorPath = path.join(healthDir, 'SubsystemHealthEvaluator.java');
    const viewerI18nPath = path.join(repositoryRoot, 'web/oscar-viewer/src/lib/data/oscar/diagnosticsI18n.ts');

    if (!fs.existsSync(evaluatorPath) || !fs.existsSync(viewerI18nPath)) {
        return { strippedCount: 0, viewerKeyCount: 0, skipped: true };
    }

    const evaluatorSrc = fs.readFileSync(evaluatorPath, 'utf8');
    const strippedMatch = evaluatorSrc.match(/INTERNAL_ADVISOR_ONLY_METRIC_KEYS\s*=\s*Set\.of\(([\s\S]*?)\)\s*;/);
    if (!strippedMatch) {
        fail('diag-metrics', `Could not parse INTERNAL_ADVISOR_ONLY_METRIC_KEYS in ${rel(evaluatorPath)}.`);
        return { strippedCount: 0, viewerKeyCount: 0, skipped: false };
    }
    const strippedKeys = new Set([...strippedMatch[1].matchAll(/"([^"]+)"/g)].map((m) => m[1]));
    if (strippedKeys.size === 0) {
        fail('diag-metrics', `INTERNAL_ADVISOR_ONLY_METRIC_KEYS in ${rel(evaluatorPath)} parsed as empty.`);
    }

    // Collect every metric key emitted across diagnostics/health/**/*.java (metrics.put + Map.of)
    const emittedKeys = new Set();
    const javaFiles = walkFiles(healthDir).filter((f) => f.endsWith('.java'));
    for (const filePath of javaFiles) {
        const src = fs.readFileSync(filePath, 'utf8');
        for (const m of src.matchAll(/metrics\.put\s*\(\s*"([^"]+)"/g)) {
            emittedKeys.add(m[1]);
        }
        for (const m of src.matchAll(/Map\.of\s*\(([\s\S]*?)\)/g)) {
            const args = m[1].split(',');
            for (let i = 0; i < args.length; i += 2) {
                const keyMatch = args[i].match(/"([A-Za-z][A-Za-z0-9_]*)"/);
                if (keyMatch) {
                    emittedKeys.add(keyMatch[1]);
                }
            }
        }
    }
    for (const stripped of strippedKeys) {
        emittedKeys.delete(stripped);
    }

    const tsLines = fs.readFileSync(viewerI18nPath, 'utf8').split(/\r?\n/);
    const lookupRe = /(triggerActive|numMetric|boolMetric|strMetric)\s*\(\s*metrics\s*,\s*"([^"]+)"/g;
    const seenKeys = new Set();

    tsLines.forEach((line, idx) => {
        const lineNo = idx + 1;
        for (const m of line.matchAll(lookupRe)) {
            const fnName = m[1];
            const key = m[2];
            seenKeys.add(key);

            if (strippedKeys.has(key)) {
                fail(
                    'diag-metrics',
                    `${rel(viewerI18nPath)}:${lineNo} calls ${fnName}(metrics, "${key}"), ` +
                    `which is stripped from REST responses by SubsystemHealthEvaluator.INTERNAL_ADVISOR_ONLY_METRIC_KEYS.`,
                );
                continue;
            }

            if (fnName === 'triggerActive' && !emittedKeys.has(key)) {
                // Allow fallback-chained triggerActive only when gated by `!hasSpecificToken` for legacy seasonal payloads
                if (!line.includes('!hasSpecificToken')) {
                    fail(
                        'diag-metrics',
                        `${rel(viewerI18nPath)}:${lineNo} calls triggerActive(metrics, "${key}"), ` +
                        `which is not emitted as a serialized REST metric key by diagnostics/health/**/*.java.`,
                    );
                }
            }
        }
    });

    return { strippedCount: strippedKeys.size, viewerKeyCount: seenKeys.size, skipped: false };
}

// =============================================================================
// Check 7: Zero EOL Vaadin 8 / sensorhub-webui Dependencies & Config Guard
// =============================================================================
function checkZeroVaadinLegacy() {
    const gradleFiles = [
        path.join(repositoryRoot, 'build.gradle'),
    ];
    for (const filePath of gradleFiles) {
        if (!fs.existsSync(filePath)) continue;
        const src = fs.readFileSync(filePath, 'utf8');
        if (/sensorhub-webui-(?:core|oscar)|com\.vaadin/i.test(src)) {
            fail('zero-vaadin', `${rel(filePath)} still declares a retired Vaadin 8 / sensorhub-webui dependency.`);
        }
    }

    const retiredDirs = [
        path.join(repositoryRoot, 'include/osh-oakridge-modules/tools/sensorhub-webui-oscar'),
        path.join(repositoryRoot, 'include/osh-oakridge-modules/processing/sensorhub-process-occupancy'),
        path.join(repositoryRoot, 'include/osh-oakridge-modules/processing/sensorhub-process-d5-occupancy'),
        path.join(repositoryRoot, 'include/osh-oakridge-modules/sensors/sensorhub-driver-proximity'),
        path.join(repositoryRoot, 'include/osh-oakridge-modules/sensors/sensorhub-driver-tstar'),
        path.join(repositoryRoot, 'include/osh-oakridge-modules/sensors/sensorhub-driver-kromek-d3s'),
        path.join(repositoryRoot, 'include/osh-oakridge-modules/sensors/sensorhub-driver-kromek-d5'),
        path.join(repositoryRoot, 'include/osh-oakridge-modules/sensors/zwave'),
        path.join(repositoryRoot, 'include/osh-core/sensorhub-webui-core'),
        path.join(repositoryRoot, 'tools/sensorhub-test'),
        path.join(repositoryRoot, 'tools/postgis-test'),
    ];
    for (const retiredDir of retiredDirs) {
        if (fs.existsSync(retiredDir)) {
            fail('zero-vaadin', `Retired legacy module directory still exists: ${rel(retiredDir)}`);
        }
    }

    const rootSettingsGradle = path.join(repositoryRoot, 'settings.gradle');
    if (fs.existsSync(rootSettingsGradle)) {
        const settingsSrc = fs.readFileSync(rootSettingsGradle, 'utf8');
        if (/\bfileTree\s*\(/.test(settingsSrc)) {
            fail('zero-vaadin', `${rel(rootSettingsGradle)} must use an explicit active subproject allowlist (no wildcard fileTree auto-discovery).`);
        }
    }

    const rootBuildGradle = path.join(repositoryRoot, 'build.gradle');
    if (fs.existsSync(rootBuildGradle)) {
        const rootBuildSrc = fs.readFileSync(rootBuildGradle, 'utf8');
        if (/sensorhub-datastore-h2|sensorhub-service-video|sensorhub-driver-rtpcam|sensorhub-process-occupancy|sensorhub-process-d5-occupancy|sensorhub-driver-proximity|sensorhub-driver-tstar|sensorhub-driver-kromek-d3s|sensorhub-driver-kromek-d5|sensorhub-zwave-/i.test(rootBuildSrc)) {
            fail('zero-vaadin', `${rel(rootBuildGradle)} still declares a retired runtime dependency.`);
        }
    }

    const standardConfigPath = path.join(repositoryRoot, 'dist/config/standard/config.json');
    if (fs.existsSync(standardConfigPath)) {
        const cfg = fs.readFileSync(standardConfigPath, 'utf8');
        if (/org\.sensorhub\.ui\.AdminUI(?:Config|Module)/i.test(cfg)) {
            fail('zero-vaadin', `${rel(standardConfigPath)} still contains retired Vaadin 8 AdminUIConfig/AdminUIModule.`);
        }
    }

    const gatewayConfPath = path.join(repositoryRoot, 'dist/release/docker/gateway/default.conf');
    if (fs.existsSync(gatewayConfPath)) {
        const conf = fs.readFileSync(gatewayConfPath, 'utf8');
        if (!conf.includes('location ^~ /sensorhub/oscar/admin/')) {
            fail('zero-vaadin', `${rel(gatewayConfPath)} is missing /sensorhub/oscar/admin/ route.`);
        }
        if (!conf.includes('location = /sensorhub/admin') || !conf.includes('return 302 /admin/;')) {
            fail('zero-vaadin', `${rel(gatewayConfPath)} must redirect retired /sensorhub/admin bookmarks to /admin/.`);
        }
    }
    return true;
}

// =============================================================================
// Main
// =============================================================================
const containerManifestCount = checkZeroDockerSock();
const ruleStats = checkBuiltinRulesAndDtcParity();
const cliStats = checkCliSubcommandParity();
const syncedDocCount = checkVersionToolDocLockstep();
const sanitizedFileCount = checkRepositorySanitization();
const diagMetricStats = checkDiagnosticsMetricContract();
checkZeroVaadinLegacy();

if (failures.length > 0) {
    console.error(`OSCAR architectural invariant validation failed (${failures.length} violation(s)):`);
    for (const msg of failures) {
        console.error(`  - ${msg}`);
    }
    process.exit(1);
}

console.log(
    `OSCAR architectural invariants passed: ` +
    `${containerManifestCount} Compose/Dockerfiles (0 docker.sock), ` +
    `${ruleStats.ruleCount} rules / ${ruleStats.paramCount} params / ${ruleStats.unitCount} units / ${ruleStats.dtcCount} DTCs (${ruleStats.viewerLocaleCount}-locale viewer, ${ruleStats.dtcLocaleCount}-locale DTC parity), ` +
    `${cliStats.sharedCount} cross-platform CLI commands (+${cliStats.linuxOnlyCount} Linux-only), ` +
    `${syncedDocCount} versioned docs in lockstep, ` +
    `${sanitizedFileCount} sanitized release/doc files` +
    (diagMetricStats.skipped
        ? '.'
        : `, ${diagMetricStats.viewerKeyCount} Viewer diagnostic metric lookups (0/${diagMetricStats.strippedCount} stripped keys).`),
);
