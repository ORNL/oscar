#!/usr/bin/env node

'use strict';

const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

function createFixture() {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'oscar-version-update-'));
    const write = (relativePath, contents) => {
        const absolutePath = path.join(root, relativePath);
        fs.mkdirSync(path.dirname(absolutePath), {recursive: true});
        fs.writeFileSync(absolutePath, contents, 'utf8');
    };
    fs.mkdirSync(path.join(root, 'tools'), {recursive: true});
    fs.copyFileSync(path.join(__dirname, 'update-version.js'), path.join(root, 'tools/update-version.js'));
    write('build.gradle', 'allprojects {\n    version = "4.3.0"\n}\n');
    write('dist/config/standard/config.json', '{\n  "deploymentName": "OSCAR 4.3.0"\n}\n');
    write('dist/release/.env.example', 'OSCAR_VERSION=4.3.0\n');
    write('.github/workflows/release.yml', "env:\n  RELEASE_VERSION: '4.3.0'\n");
    write('oscar-ctl/pkg/version/version.go', 'package version\n\nvar (\n\tVersion   = "4.3.0"\n\tCommit    = "none"\n\tBuildDate = "unknown"\n)\n');
    write('changelog.md', '# Change log\n## 4.3.0 2026-12-06\n## 4.2.0 2026-12-05\n');
    write('web/oscar-viewer/changelog.md', '# Viewer change log\n## 4.3.0\n## 4.2.0\n');
    write('README.md', 'OSCAR 4.3.0 storage-profile deployment is intentionally blocked on macOS.\nThe storage migration boundary remains pre-3.11.0.\nDownload `OSCAR-Imager-4.3.0-*.{exe,dmg,AppImage}` / `oscar-imager_4.3.0_*.deb`.\n');
    write('dist/release/QUICKSTART.md', 'Windows: `OSCAR-Imager-4.3.0-windows-x86_64-setup.exe`\nLinux: `oscar-imager_4.3.0_amd64.deb` / `OSCAR-Imager-4.3.0-linux-x86_64.AppImage`\n');
    write('dist/release/DEPLOYMENT.md', 'The 4.3.0 storage profile fails closed on macOS.\nTo test OSCAR 4.3.0 from a connected release artifact.\n`nginx -v` must report `nginx/1.30.8` or newer.\n`org.opencontainers.image.version` — must report `4.3.0`.\n');
    write('docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md', '> - Historical: Builds `OSCAR-Imager-4.3.0-windows-x86_64-setup.exe`.\nDownload `OSCAR-Imager-4.3.0-*.{exe,dmg,AppImage}` / `oscar-imager_4.3.0_*.deb`.\n');
    write('docs/OSCAR_ACADEMY_GUIDE.md', '# OSCAR 4.3.0 Multi-Tenant Academy Remote Onboarding Guide\nBuilt on the OSCAR 4.0.0 baseline.\n');
    return { root, write };
}

test('updates canonical release metadata without rewriting historical guide boundaries', () => {
    const { root } = createFixture();
    try {
        execFileSync(process.execPath, [path.join(root, 'tools/update-version.js'), '4.3.1']);

        assert.match(fs.readFileSync(path.join(root, 'build.gradle'), 'utf8'), /version = "4\.3\.1"/);
        assert.match(fs.readFileSync(path.join(root, 'dist/config/standard/config.json'), 'utf8'), /OSCAR 4\.3\.1/);
        assert.equal(fs.readFileSync(path.join(root, 'dist/release/.env.example'), 'utf8'), 'OSCAR_VERSION=4.3.1\n');
        assert.match(fs.readFileSync(path.join(root, '.github/workflows/release.yml'), 'utf8'), /RELEASE_VERSION: '4\.3\.1'/);
        assert.match(fs.readFileSync(path.join(root, 'oscar-ctl/pkg/version/version.go'), 'utf8'), /Version\s+=\s+"4\.3\.1"/);
        assert.equal(
            fs.readFileSync(path.join(root, 'changelog.md'), 'utf8'),
            '# Change log\n## 4.3.0 2026-12-06\n## 4.2.0 2026-12-05\n',
        );
        assert.equal(
            fs.readFileSync(path.join(root, 'web/oscar-viewer/changelog.md'), 'utf8'),
            '# Viewer change log\n## 4.3.0\n## 4.2.0\n',
        );
        assert.equal(
            fs.readFileSync(path.join(root, 'README.md'), 'utf8'),
            'OSCAR 4.3.0 storage-profile deployment is intentionally blocked on macOS.\nThe storage migration boundary remains pre-3.11.0.\nDownload `OSCAR-Imager-4.3.0-*.{exe,dmg,AppImage}` / `oscar-imager_4.3.0_*.deb`.\n',
        );
    } finally {
        fs.rmSync(root, {recursive: true, force: true});
    }
});

test('--dry-run reports planned updates without modifying any files', () => {
    const { root } = createFixture();
    try {
        const output = execFileSync(
            process.execPath,
            [path.join(root, 'tools/update-version.js'), '4.3.1', '--include-docs', '--dry-run'],
            { encoding: 'utf8' },
        );
        assert.match(output, /\[dry-run\] Would update OSCAR from 4\.3\.0 to 4\.3\.1:/);
        assert.match(output, /oscar-ctl\/pkg\/version\/version\.go/);
        assert.match(output, /docs\/OSCAR_ACADEMY_GUIDE\.md/);
        assert.match(fs.readFileSync(path.join(root, 'build.gradle'), 'utf8'), /version = "4\.3\.0"/);
        assert.match(fs.readFileSync(path.join(root, 'oscar-ctl/pkg/version/version.go'), 'utf8'), /Version\s+=\s+"4\.3\.0"/);
        assert.match(fs.readFileSync(path.join(root, 'docs/OSCAR_ACADEMY_GUIDE.md'), 'utf8'), /# OSCAR 4\.3\.0/);
    } finally {
        fs.rmSync(root, {recursive: true, force: true});
    }
});

test('--include-docs updates current release doc labels including OSCAR_ACADEMY_GUIDE while preserving historical versions', () => {
    const { root } = createFixture();
    try {
        execFileSync(
            process.execPath,
            [path.join(root, 'tools/update-version.js'), '4.3.1', '--include-docs'],
        );

        assert.equal(
            fs.readFileSync(path.join(root, 'README.md'), 'utf8'),
            'OSCAR 4.3.1 storage-profile deployment is intentionally blocked on macOS.\nThe storage migration boundary remains pre-3.11.0.\nDownload `OSCAR-Imager-4.3.1-*.{exe,dmg,AppImage}` / `oscar-imager_4.3.1_*.deb`.\n',
        );
        assert.equal(
            fs.readFileSync(path.join(root, 'dist/release/QUICKSTART.md'), 'utf8'),
            'Windows: `OSCAR-Imager-4.3.1-windows-x86_64-setup.exe`\nLinux: `oscar-imager_4.3.1_amd64.deb` / `OSCAR-Imager-4.3.1-linux-x86_64.AppImage`\n',
        );
        assert.equal(
            fs.readFileSync(path.join(root, 'dist/release/DEPLOYMENT.md'), 'utf8'),
            'The 4.3.1 storage profile fails closed on macOS.\nTo test OSCAR 4.3.1 from a connected release artifact.\n`nginx -v` must report `nginx/1.30.8` or newer.\n`org.opencontainers.image.version` — must report `4.3.1`.\n',
        );
        assert.equal(
            fs.readFileSync(path.join(root, 'docs/RELEASE_NOTES_AND_UPGRADE_GUIDE.md'), 'utf8'),
            '> - Historical: Builds `OSCAR-Imager-4.3.0-windows-x86_64-setup.exe`.\nDownload `OSCAR-Imager-4.3.1-*.{exe,dmg,AppImage}` / `oscar-imager_4.3.1_*.deb`.\n',
        );
        assert.equal(
            fs.readFileSync(path.join(root, 'docs/OSCAR_ACADEMY_GUIDE.md'), 'utf8'),
            '# OSCAR 4.3.1 Multi-Tenant Academy Remote Onboarding Guide\nBuilt on the OSCAR 4.0.0 baseline.\n',
        );
    } finally {
        fs.rmSync(root, {recursive: true, force: true});
    }
});
