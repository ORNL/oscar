'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

// Inspect the entry points without executing builds or requiring their dependencies.
function commands(filename, executable) {
    const script = fs.readFileSync(path.join(__dirname, '..', filename), 'utf8')
        .replace(/(?:\\|\^)\r?\n/g, ' ');
    return script.split(/\r?\n/)
        .map(line => line.trim())
        .filter(line => line.startsWith(`${executable} `))
        .map(line => line.slice(executable.length).split('||')[0].trim()
            .replace(/\\/g, '/').split(/\s+/));
}

test('Windows and Linux build entry points run the same Node test suites', () => {
    const linux = commands('build-all.sh', 'node').filter(args => args[0] === '--test');
    const windows = commands('build-all.bat', 'node').filter(args => args[0] === '--test');
    assert.ok(linux.length > 0, 'Linux entry point must declare Node tests');
    assert.deepEqual(windows, linux);
    assert.ok(linux.flat().includes('tools/build-all-parity.test.js'),
        'Both entry points must run this parity check');
});

test('Windows and Linux build entry points run the same Gradle tasks and scoped filters', () => {
    const linux = commands('build-all.sh', './gradlew');
    const windows = commands('build-all.bat', 'call gradlew.bat');
    assert.ok(linux.length > 0, 'Linux entry point must declare Gradle tasks');
    // Compare each invocation in order: --tests applies to the preceding task.
    assert.deepEqual(windows, linux);
});
