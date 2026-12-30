#!/usr/bin/env node

'use strict';

const fs = require('node:fs');
const path = require('node:path');

const repositoryRoot = path.resolve(__dirname, '..');

const VALIDATED_ROOT_DOCS = [
    'README.md',
    'dist/release/DEPLOYMENT.md',
    'dist/release/QUICKSTART.md',
    'docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md',
    'docs/VIDEO_GUIDES.md',
    'docs/EML_INTEGRATION.md',
    'docs/ARCHIVE_FORMAT.md',
    'docs/BACKUP_RESTORE.md',
    'docs/DATA_LIFECYCLE.md',
    'docs/LIVE_VIDEO.md',
    'docs/STORAGE_ARCHITECTURE.md',
    'docs/STORAGE_OPERATIONS.md',
    'docs/STATUS_OF_HEALTH.md',
    'docs/DIAGNOSTICS_AND_FLIGHT_RECORDER.md',
    'docs/REGRESSION_AND_RELEASE_CERTIFICATION.md',
    'docs/UBUNTU_FIELD_SETUP_GUIDE.md',
    'docs/TROUBLESHOOTING_GUIDE.md',
    'docs/MACOS_DEPLOYMENT_GUIDE.md',
    'docs/CONTINUAL_AND_USB_BACKUP_GUIDE.md',
    'docs/PLUGGABLE_EXTENSIONS_GUIDE.md',
    'docs/CARGO_UFF_INTEGRATION.md',
    'docs/TRAINING_SANDBOX_GUIDE.md',
    'docs/OSCAR_ACADEMY_GUIDE.md',
    'docs/LANE_WEBRELAY_GUIDE.md',
    'docs/UPS_MONITORING_GUIDE.md',
    'docs/RPM_EDGE_PROXY_GUIDE.md',
    'docs/CUSTOM_WIDGET_DASHBOARDS_GUIDE.md',
    'docs/VEHICLE_OCR_GUIDE.md',
    'docs/IDENTITY_AND_FEDERATION_GUIDE.md',
    'docs/NMT_INTEGRATION_GUIDE.md',
];

function printUsage(output) {
    output.write(
        'Usage: node tools/update-version.js <version> [--dry-run] [--include-docs]\n' +
        '\n' +
        'Options:\n' +
        '  --dry-run       Preview planned file updates without modifying disk.\n' +
        '  --include-docs  Also update exact "OSCAR <prev>" labels across root/release/feature\n' +
        '                  docs validated by tools/validate-release-metadata.js while preserving\n' +
        '                  historical boundaries (e.g., pre-3.11.0, 4.0.0).\n',
    );
}

const rawArgs = process.argv.slice(2);
if (rawArgs.includes('--help') || rawArgs.includes('-h')) {
    printUsage(process.stdout);
    process.exit(0);
}

let dryRun = false;
let includeDocs = false;
const positional = [];
for (const arg of rawArgs) {
    if (arg === '--dry-run') {
        dryRun = true;
    } else if (arg === '--include-docs') {
        includeDocs = true;
    } else if (arg.startsWith('-')) {
        console.error(`Unknown option: ${arg}`);
        printUsage(process.stderr);
        process.exit(1);
    } else {
        positional.push(arg);
    }
}

if (positional.length !== 1) {
    printUsage(process.stderr);
    process.exit(1);
}

const version = positional[0];
const coreVersion = '(0|[1-9]\\d*)\\.(0|[1-9]\\d*)\\.(0|[1-9]\\d*)';
const prerelease = '(?:-[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*)?';
const semanticVersion = new RegExp(`^${coreVersion}${prerelease}$`);

if (!semanticVersion.test(version)) {
    console.error(`Invalid version "${version}". Use a semantic version such as 3.9.0 or 3.9.0-rc.1.`);
    process.exit(1);
}

function escapeRegExp(value) {
    return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

const buildGradlePath = path.join(repositoryRoot, 'build.gradle');
const currentBuildGradle = fs.readFileSync(buildGradlePath, 'utf8');
const previousVersion = currentBuildGradle.match(/^\s*version\s*=\s*"([^"]+)"\s*$/m)?.[1];
if (!previousVersion) {
    throw new Error('Could not resolve current version from build.gradle.');
}

const updates = [
    {
        file: 'build.gradle',
        pattern: /(^\s*version\s*=\s*")[^"]+("\s*$)/m,
        replacement: `$1${version}$2`,
    },
    {
        file: 'dist/config/standard/config.json',
        pattern: /(^\s*"deploymentName"\s*:\s*"OSCAR )[^"]+("\s*,?\s*$)/m,
        replacement: `$1${version}$2`,
    },
    {
        file: 'dist/release/.env.example',
        pattern: /(^OSCAR_VERSION=).*$/m,
        replacement: `$1${version}`,
    },
    {
        file: '.github/workflows/release.yml',
        pattern: /(^\s*RELEASE_VERSION:\s*')[^']+('\s*$)/m,
        replacement: `$1${version}$2`,
    },
    {
        file: 'oscar-ctl/pkg/version/version.go',
        pattern: /(^\s*Version\s*=\s*")[^"]+("\s*$)/m,
        replacement: `$1${version}$2`,
    },
];

const preparedUpdates = updates.map((update) => {
    const absolutePath = path.join(repositoryRoot, update.file);
    const original = fs.readFileSync(absolutePath, 'utf8');
    const matches = original.match(new RegExp(update.pattern.source, 'gm')) || [];

    if (matches.length !== 1) {
        throw new Error(`Expected exactly one version field in ${update.file}; found ${matches.length}.`);
    }

    return {
        file: update.file,
        absolutePath,
        original,
        updated: original.replace(update.pattern, update.replacement),
    };
});

if (includeDocs && previousVersion !== version) {
    const escapedPrev = escapeRegExp(previousVersion);
    const oscarLabelRe = new RegExp(`\\bOSCAR ${escapedPrev}(?![0-9A-Za-z]|-[0-9A-Za-z]|\\.[0-9])`, 'g');
    const deploymentProfileRe = new RegExp(`\\bThe ${escapedPrev} storage profile fails closed on macOS`, 'g');
    const mustReportRe = new RegExp(`(\\bmust report\\s+\`?)${escapedPrev}(\`?)(?![0-9A-Za-z.-])`, 'g');
    const releaseAssetRe = new RegExp(`\\b(oscar|OSCAR)-${escapedPrev}(?=(?:-[A-Za-z0-9._<>-]+)*\\.(?:zip|pdf|txt)\\b)`, 'g');
    const imagerAssetRe = new RegExp(`\\b(OSCAR-Imager-)${escapedPrev}(?=-[A-Za-z0-9._*{}]+)`, 'g');
    const imagerDebRe = new RegExp(`\\b(oscar-imager_)${escapedPrev}(?=_[A-Za-z0-9._*{}]+)`, 'g');
    const releaseDirRe = new RegExp(`((?:\\/srv\\/oscar\\/|\\bcd\\s+|\\\`)oscar-)${escapedPrev}(?=(?:\\/|-[A-Za-z0-9._-]+)*(?![0-9A-Za-z.-]))`, 'g');
    const imageTagRe = new RegExp(`\\b(oscar(?:-postgis)?:|OSCAR_VERSION=)${escapedPrev}(?![0-9A-Za-z.-])`, 'g');

    for (const docFile of VALIDATED_ROOT_DOCS) {
        const absolutePath = path.join(repositoryRoot, docFile);
        if (!fs.existsSync(absolutePath)) {
            continue;
        }
        const original = fs.readFileSync(absolutePath, 'utf8');
        let updated = original
            .replace(oscarLabelRe, `OSCAR ${version}`)
            .replace(releaseAssetRe, `$1-${version}`)
            .replace(releaseDirRe, `$1${version}`)
            .replace(imageTagRe, `$1${version}`);
        if (docFile === 'docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md') {
            updated = updated.replace(/^(?!\s*>).*$/gm, (line) =>
                line
                    .replace(imagerAssetRe, `$1${version}`)
                    .replace(imagerDebRe, `$1${version}`),
            );
        } else {
            updated = updated
                .replace(imagerAssetRe, `$1${version}`)
                .replace(imagerDebRe, `$1${version}`);
        }
        if (docFile === 'dist/release/DEPLOYMENT.md') {
            updated = updated
                .replace(
                    deploymentProfileRe,
                    `The ${version} storage profile fails closed on macOS`,
                )
                .replace(mustReportRe, `$1${version}$2`);
        }
        if (updated !== original) {
            preparedUpdates.push({
                file: docFile,
                absolutePath,
                original,
                updated,
            });
        }
    }
}

const changedUpdates = preparedUpdates.filter((update) => update.original !== update.updated);

if (changedUpdates.length === 0) {
    console.log(`OSCAR is already at version ${version}.`);
    process.exit(0);
}

if (dryRun) {
    console.log(`[dry-run] Would update OSCAR from ${previousVersion} to ${version}:`);
    for (const update of changedUpdates) {
        console.log(`  ${update.file}`);
    }
    process.exit(0);
}

const writtenUpdates = [];

try {
    for (const update of changedUpdates) {
        fs.writeFileSync(update.absolutePath, update.updated, 'utf8');
        writtenUpdates.push(update);
    }
} catch (error) {
    for (const update of writtenUpdates.reverse()) {
        fs.writeFileSync(update.absolutePath, update.original, 'utf8');
    }
    throw error;
}

console.log(`Updated OSCAR from ${previousVersion} to ${version}:`);
for (const update of changedUpdates) {
    console.log(`  ${update.file}`);
}
console.log(
    '\nNext manual release-metadata items before running `node tools/validate-release-metadata.js ' + version + '`:\n' +
    '  - changelog.md (add `## ' + version + ' YYYY-MM-DD` section)\n' +
    '  - web/oscar-viewer/package.json & web/oscar-viewer/changelog.md\n' +
    '  - include/osh-oakridge-modules READMEs and 4-locale i18n/README{,_es,_fr,_el}.md manuals',
);
