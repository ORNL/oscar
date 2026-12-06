#!/usr/bin/env node

import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import zlib from "node:zlib";

import {
    BASE45_ALPHABET,
    HANDOFF_QR_PREFIX,
    HANDOFF_SCHEMA,
    MAX_DECOMPRESSED_BYTES,
    RECEIPT_QR_PREFIX,
    RECEIPT_SCHEMA,
    QrFrameCollector,
    base45Decode,
    base45Encode,
    base64UrlDecode,
    base64UrlEncode,
    buildServiceReceipt,
    computeSpkiKeyFingerprintSha256,
    decodeHandoffQrFrames,
    decodeQrFrames,
    decodeServiceReceiptQrFrames,
    encodeQrFrames,
    encodeServiceReceiptQrFrames,
    normalizeServiceCategory,
    parseHandoffJson,
    rawPublicKeyB64ToSpkiPem,
    signHandoffPayload,
    spkiPemToRawPublicKeyB64,
    verifyHandoffEnvelope,
} from "./oscarHandoffReceiver.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const VECTORS_DIR = path.resolve(__dirname, "..", "vectors");
const QR_ALPHANUMERIC_REGEX = /^[0-9A-Z $%*+\-./:]+$/;

let passed = 0;

function runTest(name, fn) {
    fn();
    passed += 1;
    console.log(`  PASS  ${name}`);
}

function makeSampleHandoffPayload({ sandboxMode = false, issueCount = 2 } = {}) {
    const issues = [];
    for (let i = 0; i < issueCount; i += 1) {
        const laneNum = i === 0 ? 2 : i === 1 ? 7 : i + 1;
        issues.push({
            indicatorId: `ind-lane-${String(laneNum).padStart(2, "0")}-${i + 1}`,
            targetUid: `urn:osh:system:lane:lane-${String(laneNum).padStart(2, "0")}`,
            targetLabel: `Lane ${laneNum}`,
            domain: "SENSORS",
            subsystemType: i % 2 === 0 ? "GAMMA" : "CAMERA",
            equipmentFamily: i % 2 === 0 ? "RAPISCAN_RPM" : "RTSP_CAMERA",
            dtcCode: i % 2 === 0 ? "DIAG-GAMMA-DIURNAL" : "DIAG-CAM-OPTICS-OCR",
            ruleId: i % 2 === 0
                ? "oscar.builtin.gamma.diurnal-oscillation"
                : "oscar.builtin.camera.optics-rtsp-and-ocr",
            ruleVersion: "4.1.1",
            severity: i % 2 === 0 ? "MAINTENANCE" : "CRITICAL",
            state: "ACTIVE",
            observedText: i % 2 === 0
                ? `Lane ${laneNum} gamma diurnal amplitude 31.4% (3.2x site median) over 5 of 7 days.`
                : `Lane ${laneNum} OCR P50 confidence dropped to 0.62x baseline with 14 RTSP drops in 24h.`,
            operatorImpact: "Screening remains operational; schedule preventive LMP field check.",
            metrics: { amplitudePct: 31.4, peerRatio: 3.2, flaggedDays: 5 },
            possibleCauses: [
                "Possible cabinet ventilation restriction or thermal gain drift",
                "Possible optical fouling or IR illuminator degradation",
            ],
            recommendedChecks: [
                "Perform external cabinet ventilation and sun-shield inspection.",
                "Coordinate with qualified technician for detector gain check.",
            ],
            firstSeenAt: "2026-12-01T10:00:00Z",
            lastSeenAt: "2026-12-04T14:30:00Z",
            occurrenceCount: 5 + i,
            ack: {
                action: null,
                byUser: null,
                at: null,
                until: null,
                note: null,
                baselineRate: null,
                rearmCount: 0,
            },
        });
    }
    return {
        schema: HANDOFF_SCHEMA,
        version: 1,
        handoffId: "mh-20261204-0001",
        generatedAt: "2026-12-04T16:00:00Z",
        site: {
            deploymentName: "OSCAR 4.1.1",
            oscarVersion: "4.1.1",
            nodeId: "site-north-portal",
            totalLanes: 8,
            onlineLanes: 7,
            degradedLanes: 1,
        },
        scope: {
            statuses: ["ACTIVE", "DEFERRED_MAINTENANCE"],
            operationalView: null,
            filteredIndicatorIds: null,
        },
        summary: {
            totalIssues: issues.length,
            critical: issues.filter((it) => it.severity === "CRITICAL").length,
            maintenance: issues.filter((it) => it.severity === "MAINTENANCE").length,
            advisory: issues.filter((it) => it.severity === "ADVISORY").length,
            targetsNeedingService: issues.length,
        },
        issues,
        recentServiceHistory: [
            {
                annotationId: "ann-0001",
                scopeType: "LANE",
                targetUid: "urn:osh:system:lane:lane-04",
                targetLabel: "Lane 4",
                serviceTimeUtc: "2026-12-02T13:15:00Z",
                category: "CLEANING_ALIGNMENT",
                summary: "Cleaned Lane 4 camera dome and verified OCR focus.",
                author: "supervisor",
                linkedIndicatorIds: ["ind-lane-04-prev"],
            },
        ],
        sandboxMode,
    };
}

console.log("Running OSCAR 4.1.1 NMT Handoff SDK (Node.js ESM) test suite...");

runTest("Base45 RFC 9285 standard test vectors and binary round-trip", () => {
    assert.equal(base45Encode(Buffer.from("AB", "ascii")), "BB8");
    assert.equal(base45Encode(Buffer.from("Hello!!", "ascii")), "%69 VD92EX0");
    assert.equal(base45Encode(Buffer.from("base-45", "ascii")), "UJCLQE7W581");
    assert.equal(base45Encode(Buffer.from("ietf!", "ascii")), "QED8WEX0");
    assert.equal(base45Encode(new Uint8Array(0)), "");

    assert.equal(Buffer.from(base45Decode("BB8")).toString("ascii"), "AB");
    assert.equal(Buffer.from(base45Decode("%69 VD92EX0")).toString("ascii"), "Hello!!");
    assert.equal(Buffer.from(base45Decode("UJCLQE7W581")).toString("ascii"), "base-45");
    assert.equal(Buffer.from(base45Decode("QED8WEX0")).toString("ascii"), "ietf!");
    assert.equal(base45Decode("").length, 0);

    // Exhaustive single-byte and special alphabet symbols including space (36) and colon (44)
    const allBytes = Uint8Array.from({ length: 256 }, (_, i) => i);
    const encodedAll = base45Encode(allBytes);
    assert.match(encodedAll, QR_ALPHANUMERIC_REGEX);
    assert.deepEqual(base45Decode(encodedAll), allBytes);

    // Explicitly check leading/trailing spaces and colons survive Base45 decode
    // 36 = ' ', 44 = ':' -> single byte 36 -> " 0"; single byte 44 -> ":0"
    assert.equal(base45Encode(Uint8Array.of(36)), " 0");
    assert.deepEqual(base45Decode(" 0"), Uint8Array.of(36));
    assert.equal(base45Encode(Uint8Array.of(44)), ":0");
    assert.deepEqual(base45Decode(":0"), Uint8Array.of(44));
    // Byte pair encoding to trailing space: val = 0 + 0*45 + 36*2025 = 72900 > 65535;
    // Try val = 36 + 36*45 + 0*2025 = 1656 -> "  0"; val = 44 + 44*45 + 31*2025 = 64799 -> "::V"
    assert.equal(base45Encode(Uint8Array.of(0x06, 0x78)), "  0");
    assert.deepEqual(base45Decode("  0"), Uint8Array.of(0x06, 0x78));
    // Trailing space in 2-char tail: byte 36*45 + 1 = 1621 (too big), byte 0 + 5*45 = 225 -> "05";
    // Space at index 1 of 3-char triplet: val = 44 + 36*45 + 31*2025 = 64439 -> ": V"
    const specialPair = Uint8Array.of((64439 >> 8) & 0xff, 64439 & 0xff);
    assert.equal(base45Encode(specialPair), ": V");
    assert.deepEqual(base45Decode(": V"), specialPair);

    // Invalid Base45 cases
    assert.throws(() => base45Decode("A"), /Invalid Base45 length/);
    assert.throws(() => base45Decode("ab"), /Invalid Base45 character/);
    assert.throws(() => base45Decode(":::"), /overflows uint16/);
    assert.throws(() => base45Decode("06"), /overflows uint8/);
    assert.throws(() => base45Decode("BB8", { maxOutputBytes: 1 }), /exceeds maximum allowed/);
});

runTest("Ed25519 SPKI PEM <-> raw publicKeyB64 conversion and key pinning", () => {
    const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
    const pem = publicKey.export({ format: "pem", type: "spki" }).toString();
    const rawB64 = spkiPemToRawPublicKeyB64(pem);
    assert.equal(base64UrlDecode(rawB64).length, 32);
    const roundTrippedPem = rawPublicKeyB64ToSpkiPem(rawB64);
    assert.equal(roundTrippedPem.trim(), pem.trim());

    const fpFromPem = computeSpkiKeyFingerprintSha256(pem);
    const fpFromRaw = computeSpkiKeyFingerprintSha256(rawB64);
    assert.equal(fpFromPem, fpFromRaw);
    assert.match(fpFromPem, /^[0-9a-f]{64}$/);

    const payload = makeSampleHandoffPayload();
    const envelope = signHandoffPayload(payload, privateKey, { includeHumanPayload: true });

    // Unpinned verification
    const unpinned = verifyHandoffEnvelope(envelope);
    assert.equal(unpinned.valid, true);
    assert.equal(unpinned.pinnedKeyMatched, false);
    assert.equal(unpinned.keyFingerprintSha256, fpFromPem);
    assert.equal(unpinned.sandboxMode, false);
    assert.deepEqual(unpinned.payload, payload);

    // Pinned by PEM, raw base64url, fingerprint, and multi-PEM bundle
    const { publicKey: otherPub } = crypto.generateKeyPairSync("ed25519");
    const otherPem = otherPub.export({ format: "pem", type: "spki" }).toString();
    for (const pin of [pem, rawB64, fpFromPem.toUpperCase(), `${otherPem}\n${pem}`, [otherPem, rawB64]]) {
        const res = verifyHandoffEnvelope(envelope, { trustedPublicKeys: pin });
        assert.equal(res.pinnedKeyMatched, true);
        assert.deepEqual(res.payload, payload);
    }

    // Wrong pinned key and empty trustedPublicKeys must fail closed
    assert.throws(
        () => verifyHandoffEnvelope(envelope, { trustedPublicKeys: otherPem }),
        /Untrusted signing key/,
    );
    assert.throws(
        () => verifyHandoffEnvelope(envelope, { trustedPublicKeys: [] }),
        /failing closed/,
    );
});

runTest("Tampered envelope, mismatched digest, spoofed payload mirror, and key forgery rejection", () => {
    const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
    const pem = publicKey.export({ format: "pem", type: "spki" }).toString();
    const payload = makeSampleHandoffPayload();
    const envelope = signHandoffPayload(payload, privateKey, { includeHumanPayload: true });

    // 1. Tamper payloadB64 -> fails payloadSha256
    const tamperedPayload = { ...payload, handoffId: "mh-tampered" };
    const tamperedBytes = Buffer.from(JSON.stringify(tamperedPayload), "utf8");
    const envTamperedB64 = { ...envelope, payloadB64: base64UrlEncode(tamperedBytes) };
    assert.throws(() => verifyHandoffEnvelope(envTamperedB64), /SHA-256 digest mismatch/);

    // 2. Tamper payloadB64 AND payloadSha256 -> fails Ed25519 signature
    const envTamperedDigest = {
        ...envTamperedB64,
        payloadSha256: crypto.createHash("sha256").update(tamperedBytes).digest("hex"),
    };
    assert.throws(() => verifyHandoffEnvelope(envTamperedDigest), /signature verification failed/i);

    // 3. Flip 1 byte in signatureB64 -> fails Ed25519 signature
    const sigBytes = Buffer.from(base64UrlDecode(envelope.signature.signatureB64));
    sigBytes[0] ^= 0x01;
    const envBadSig = {
        ...envelope,
        signature: { ...envelope.signature, signatureB64: base64UrlEncode(sigBytes) },
    };
    assert.throws(() => verifyHandoffEnvelope(envBadSig), /signature verification failed/i);

    // 4. Mismatched keyId prefix
    const envBadKeyId = {
        ...envelope,
        signature: { ...envelope.signature, keyId: "0000000000000000" },
    };
    assert.throws(() => verifyHandoffEnvelope(envBadKeyId), /not a prefix/);

    // 5. Spoofed human-readable envelope.payload mirror MUST be ignored in favor of signed payloadB64
    const envSpoofedMirror = {
        ...envelope,
        payload: { ...payload, site: { ...payload.site, deploymentName: "SPOOFED SITE" } },
    };
    const verified = parseHandoffJson(JSON.stringify(envSpoofedMirror), { trustedPublicKeys: pem });
    assert.equal(verified.payload.site.deploymentName, "OSCAR 4.1.1");

    // 6. parseHandoffJson also accepts Uint8Array/Buffer
    const verifiedFromBuf = parseHandoffJson(Buffer.from(JSON.stringify(envelope), "utf8"), {
        trustedPublicKeys: pem,
    });
    assert.equal(verifiedFromBuf.payload.handoffId, payload.handoffId);
});

runTest("Single-frame and multi-frame out-of-order QR round-trip + Base45 space/colon safety", () => {
    const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
    const pem = publicKey.export({ format: "pem", type: "spki" }).toString();

    // True single-frame (1/1) QR handoff
    const minimalPayload = {
        schema: HANDOFF_SCHEMA,
        version: 1,
        handoffId: "mh-1",
        generatedAt: "2026-12-04T16:00:00Z",
        issues: [],
        sandboxMode: true,
    };
    const minimalEnv = signHandoffPayload(minimalPayload, privateKey, { includeHumanPayload: false });
    const singleFrames = encodeQrFrames(HANDOFF_QR_PREFIX, minimalEnv);
    assert.equal(singleFrames.length, 1);
    assert.match(singleFrames[0], QR_ALPHANUMERIC_REGEX);
    assert.ok(singleFrames[0].startsWith("OSCAR-MH:1:1/1/"));

    const decodedSingle = decodeHandoffQrFrames(singleFrames[0], { trustedPublicKeys: pem });
    assert.equal(decodedSingle.sandboxMode, true);
    assert.equal(decodedSingle.pinnedKeyMatched, true);
    assert.equal(decodedSingle.transport.frameCount, 1);
    assert.deepEqual(decodedSingle.payload, minimalPayload);

    // Full multi-frame QR handoff at default 900-char chunk size (omits human payload mirror per protocol)
    const realisticPayload = makeSampleHandoffPayload({ issueCount: 2, sandboxMode: true });
    const realisticEnv = signHandoffPayload(realisticPayload, privateKey, { includeHumanPayload: false });
    const realisticFrames = encodeQrFrames(HANDOFF_QR_PREFIX, realisticEnv);
    assert.ok(realisticFrames.length >= 2);
    const decodedRealistic = decodeHandoffQrFrames(realisticFrames, { trustedPublicKeys: pem });
    assert.equal(decodedRealistic.sandboxMode, true);
    assert.deepEqual(decodedRealistic.payload, realisticPayload);

    // Multi-frame QR handoff (force small chunkSize to produce >= 4 frames)
    const bigPayload = makeSampleHandoffPayload({ issueCount: 12 });
    const bigEnv = signHandoffPayload(bigPayload, privateKey, { includeHumanPayload: false });
    const multiFrames = encodeQrFrames(HANDOFF_QR_PREFIX, bigEnv, { maxChunkChars: 350 });
    assert.ok(multiFrames.length >= 4, `Expected >= 4 frames, got ${multiFrames.length}`);
    for (const frame of multiFrames) {
        assert.match(frame, QR_ALPHANUMERIC_REGEX);
    }

    // Feed frames in reverse/shuffled order + duplicate scan into QrFrameCollector
    const shuffled = [...multiFrames].reverse();
    const collector = new QrFrameCollector({ expectedPrefix: HANDOFF_QR_PREFIX });
    let lastStatus;
    for (const frame of shuffled) {
        lastStatus = collector.addFrame(frame);
    }
    assert.equal(lastStatus.complete, true);
    assert.equal(collector.isComplete(), true);
    const dupStatus = collector.addFrame(multiFrames[0]);
    assert.equal(dupStatus.duplicate, true);

    const decodedMulti = decodeHandoffQrFrames(shuffled.join("\n"), { trustedPublicKeys: pem });
    assert.equal(decodedMulti.transport.frameCount, multiFrames.length);
    assert.deepEqual(decodedMulti.payload, bigPayload);

    // Conflicting chunk on duplicate part index must fail
    const badCollector = new QrFrameCollector({ expectedPrefix: HANDOFF_QR_PREFIX });
    badCollector.addFrame(multiFrames[0]);
    const alteredChunkFrame = multiFrames[0].slice(0, -1) + (multiFrames[0].endsWith("A") ? "B" : "A");
    assert.throws(() => badCollector.addFrame(alteredChunkFrame), /Conflicting Base45 payload/);

    // Missing frame must fail
    assert.throws(() => decodeHandoffQrFrames(multiFrames.slice(1)), /Incomplete QR sequence/);

    // Verify Base45 chunk with trailing space survives transport splitting
    const spaceSensitiveBytes = zlib.deflateSync(Buffer.from("{\"k\":\"value\"}", "utf8"));
    const b45 = base45Encode(spaceSensitiveBytes);
    // Find a chunk boundary right after a space if any, or construct raw chunk test with trailing space
    const probePayload = { probe: "space-colon-boundary", values: Array.from({ length: 40 }, (_, i) => `val-${i * 7919}`) };
    const probeFrames = encodeQrFrames(HANDOFF_QR_PREFIX, probePayload, { maxChunkChars: 40 });
    const decodedProbe = decodeQrFrames(probeFrames.join("\r\n") + "\r\n", { expectedPrefix: HANDOFF_QR_PREFIX });
    assert.deepEqual(decodedProbe.json, probePayload);
    assert.ok(b45.length > 0);
});

runTest("Zip-bomb rejection aborts before allocating > 262,144 bytes", () => {
    // 400 KiB of zeros compresses to ~420 bytes (well under 32 KiB compressed cap),
    // but exceeds MAX_DECOMPRESSED_BYTES (262,144).
    const bombPlain = Buffer.alloc(MAX_DECOMPRESSED_BYTES + 131072, 0x41);
    const bombCompressed = zlib.deflateSync(bombPlain, { level: 9 });
    assert.ok(bombCompressed.length < 4096);

    const msgId = crypto.createHash("sha256").update(bombCompressed).digest("hex").slice(0, 8).toUpperCase();
    const b45 = base45Encode(bombCompressed);
    const total = Math.ceil(b45.length / 900);
    const frames = [];
    for (let i = 0; i < total; i += 1) {
        frames.push(`${HANDOFF_QR_PREFIX}${i + 1}/${total}/${msgId}:${b45.slice(i * 900, (i + 1) * 900)}`);
    }

    assert.throws(
        () => decodeQrFrames(frames, { expectedPrefix: HANDOFF_QR_PREFIX }),
        /zip-bomb limit/i,
    );
});

runTest("Service receipt builder, alias normalization, validation, and OSCAR-SR:1: QR round-trip", () => {
    assert.equal(normalizeServiceCategory("replacement"), "HARDWARE_REPLACE");
    assert.equal(normalizeServiceCategory("optics-cleaning"), "CLEANING_ALIGNMENT");
    assert.equal(normalizeServiceCategory("CAL"), "CALIBRATION");
    assert.equal(normalizeServiceCategory("switch fix"), "NETWORK_FIX");
    assert.equal(normalizeServiceCategory("patch"), "FIRMWARE_UPDATE");
    assert.equal(normalizeServiceCategory("inspection"), "OTHER");
    assert.throws(() => normalizeServiceCategory("UNKNOWN_TYPE"), /Unknown serviceCategory/);

    const receipt = buildServiceReceipt({
        receiptId: "rcpt-20261204-0099",
        sourceSystem: "NMT-Field-01",
        handoffId: "mh-20261204-0001",
        completedAt: "2026-12-04T19:00:00Z",
        technician: "LMP-Tech-04",
        entries: [
            {
                indicatorId: "ind-lane-02-1",
                targetUid: "urn:osh:system:lane:lane-02",
                targetLabel: "Lane 2",
                dtcCode: "DIAG-GAMMA-DIURNAL",
                externalTicketId: "WO-2026-0411",
                serviceCategory: "cal",
                workPerformed: "Cleaned cabinet louver filter and verified gamma gain alignment.",
                partsReplaced: ["Intake louver filter"],
                resolutionAction: "RESOLVE",
                serviceTimestamp: "2026-12-04T18:45:00Z",
            },
            {
                targetLabel: "Lane 7",
                dtcCode: "DIAG-CAM-OPTICS-OCR",
                externalTicketId: "WO-2026-0412",
                serviceCategory: "optics_cleaning",
                workPerformed: "Cleaned camera dome and re-seated PoE connector; awaiting replacement IR illuminator.",
                resolutionAction: "DEFER_FOR_MAINTENANCE",
            },
        ],
    });

    assert.equal(receipt.schema, RECEIPT_SCHEMA);
    assert.equal(receipt.version, 1);
    assert.equal(receipt.entries[0].serviceCategory, "CALIBRATION");
    assert.equal(receipt.entries[1].serviceCategory, "CLEANING_ALIGNMENT");

    // Single-frame QR round-trip at default 900-char chunk size
    const singleSrFrames = encodeServiceReceiptQrFrames(receipt);
    assert.equal(singleSrFrames.length, 1);
    assert.ok(singleSrFrames[0].startsWith("OSCAR-SR:1:1/1/"));
    assert.match(singleSrFrames[0], QR_ALPHANUMERIC_REGEX);
    assert.deepEqual(decodeServiceReceiptQrFrames(singleSrFrames[0]).receipt, receipt);

    // Multi-frame QR round-trip (out of order)
    const srFrames = encodeServiceReceiptQrFrames(receipt, { maxChunkChars: 180 });
    assert.ok(srFrames.length >= 2);
    for (const frame of srFrames) {
        assert.ok(frame.startsWith(RECEIPT_QR_PREFIX));
        assert.match(frame, QR_ALPHANUMERIC_REGEX);
    }

    // Wrong prefix rejection when feeding OSCAR-SR:1: into handoff decoder
    assert.throws(() => decodeHandoffQrFrames(srFrames), /Unexpected QR frame prefix/);

    const decoded = decodeServiceReceiptQrFrames([...srFrames].reverse());
    assert.equal(decoded.transport.prefix, RECEIPT_QR_PREFIX);
    assert.equal(decoded.transport.frameCount, srFrames.length);
    assert.deepEqual(decoded.receipt, receipt);

    // Invalid receipt entries rejected
    assert.throws(() => buildServiceReceipt({
        sourceSystem: "NMT-Field-01",
        entries: [{ serviceCategory: "OTHER", workPerformed: "Missing target", resolutionAction: "RESOLVE" }],
    }), /must include indicatorId/);
    assert.throws(() => buildServiceReceipt({
        sourceSystem: "NMT-Field-01",
        entries: [{ indicatorId: "x", serviceCategory: "OTHER", workPerformed: "Bad action", resolutionAction: "DELETE_ALL" }],
    }), /resolutionAction/);
});

runTest("11-language DTC catalog covers all 20 DIAG-* codes and enums", () => {
    const catalogPath = path.resolve(__dirname, "..", "schemas", "dtc-catalog-i18n.v1.json");
    const catalog = JSON.parse(fs.readFileSync(catalogPath, "utf8"));
    const expectedLanguages = ["en", "es", "fr", "el", "zh", "hi", "ar", "bn", "pt", "ru", "ur"];
    assert.deepEqual(catalog.languages, expectedLanguages);
    const dtcEntries = Object.entries(catalog.dtcCodes || {});
    assert.equal(dtcEntries.length, 20);
    for (const [code, entry] of dtcEntries) {
        assert.ok(code.startsWith("DIAG-"), `Unexpected DTC key: ${code}`);
        for (const lang of expectedLanguages) {
            assert.ok(entry.title?.[lang]?.trim(), `Missing ${code}.title.${lang}`);
            assert.ok(entry.summary?.[lang]?.trim(), `Missing ${code}.summary.${lang}`);
        }
    }
    for (const sectionName of ["severities", "indicatorStates", "serviceCategories", "resolutionActions"]) {
        const section = catalog[sectionName];
        assert.ok(section && Object.keys(section).length > 0, `Missing catalog section ${sectionName}`);
        for (const [key, labels] of Object.entries(section)) {
            for (const lang of expectedLanguages) {
                assert.ok(labels?.[lang]?.trim(), `Missing ${sectionName}.${key}.${lang}`);
            }
        }
    }
});

// Optional Golden Vectors verification (populated from Java OSCAR backend tests)
if (fs.existsSync(VECTORS_DIR)) {
    const files = fs.readdirSync(VECTORS_DIR).sort();
    const vectorFiles = files.filter((f) => /\.(json|pem|txt)$/i.test(f) && !/^readme/i.test(f));
    if (vectorFiles.length > 0) {
        runTest(`Golden vectors cross-language verification (${vectorFiles.length} files in vectors/)`, () => {
            const trustedKeys = [];
            for (const file of vectorFiles) {
                const fullPath = path.join(VECTORS_DIR, file);
                if (file.endsWith(".pem")) {
                    trustedKeys.push(fs.readFileSync(fullPath, "utf8"));
                } else if (/public[-_]?key.*\.json$/i.test(file)) {
                    const obj = JSON.parse(fs.readFileSync(fullPath, "utf8"));
                    if (obj.publicKeyPem) trustedKeys.push(obj.publicKeyPem);
                    else if (obj.publicKeyB64) trustedKeys.push(obj.publicKeyB64);
                    else if (obj.keyFingerprintSha256) trustedKeys.push(obj.keyFingerprintSha256);
                }
            }
            const verifyOpts = trustedKeys.length > 0 ? { trustedPublicKeys: trustedKeys } : {};
            let verifiedCount = 0;

            for (const file of vectorFiles) {
                const fullPath = path.join(VECTORS_DIR, file);
                if (file.endsWith(".pem") || /public[-_]?key.*\.json$/i.test(file)) {
                    continue;
                }
                if (file.endsWith(".txt")) {
                    const lines = fs.readFileSync(fullPath, "utf8")
                        .split(/\r?\n/)
                        .filter((line) => line.startsWith(HANDOFF_QR_PREFIX) || line.startsWith(RECEIPT_QR_PREFIX));
                    if (lines.length === 0) continue;
                    if (lines[0].startsWith(HANDOFF_QR_PREFIX)) {
                        const res = decodeHandoffQrFrames([...lines].reverse(), verifyOpts);
                        assert.equal(res.valid, true);
                        if (trustedKeys.length > 0) assert.equal(res.pinnedKeyMatched, true);
                        verifiedCount += 1;
                    } else {
                        const res = decodeServiceReceiptQrFrames([...lines].reverse());
                        assert.equal(res.receipt.schema, RECEIPT_SCHEMA);
                        verifiedCount += 1;
                    }
                    continue;
                }
                if (file.endsWith(".json")) {
                    const data = JSON.parse(fs.readFileSync(fullPath, "utf8"));
                    if (Array.isArray(data) && typeof data[0] === "string") {
                        if (data[0].startsWith(HANDOFF_QR_PREFIX)) {
                            const res = decodeHandoffQrFrames([...data].reverse(), verifyOpts);
                            assert.equal(res.valid, true);
                            verifiedCount += 1;
                        } else if (data[0].startsWith(RECEIPT_QR_PREFIX)) {
                            const res = decodeServiceReceiptQrFrames([...data].reverse());
                            assert.equal(res.receipt.schema, RECEIPT_SCHEMA);
                            verifiedCount += 1;
                        }
                    } else if (data && typeof data === "object") {
                        if (data.schema === HANDOFF_SCHEMA && data.payloadB64) {
                            const res = verifyHandoffEnvelope(data, verifyOpts);
                            assert.equal(res.valid, true);
                            if (trustedKeys.length > 0) assert.equal(res.pinnedKeyMatched, true);
                            verifiedCount += 1;
                        } else if (data.envelope && data.envelope.schema === HANDOFF_SCHEMA) {
                            const envRes = verifyHandoffEnvelope(data.envelope, verifyOpts);
                            assert.equal(envRes.valid, true);
                            if (Array.isArray(data.qrFrames) && data.qrFrames.length > 0) {
                                const qrRes = decodeHandoffQrFrames([...data.qrFrames].reverse(), verifyOpts);
                                assert.deepEqual(qrRes.payload, envRes.payload);
                            }
                            verifiedCount += 1;
                        } else if (Array.isArray(data.qrFrames) && data.qrFrames.length > 0) {
                            if (data.qrFrames[0].startsWith(HANDOFF_QR_PREFIX)) {
                                const qrRes = decodeHandoffQrFrames([...data.qrFrames].reverse(), verifyOpts);
                                assert.equal(qrRes.valid, true);
                                verifiedCount += 1;
                            } else if (data.qrFrames[0].startsWith(RECEIPT_QR_PREFIX)) {
                                const qrRes = decodeServiceReceiptQrFrames([...data.qrFrames].reverse());
                                assert.equal(qrRes.receipt.schema, RECEIPT_SCHEMA);
                                verifiedCount += 1;
                            }
                        } else if (data.schema === RECEIPT_SCHEMA) {
                            const built = buildServiceReceipt(data);
                            const roundTripped = decodeServiceReceiptQrFrames(encodeServiceReceiptQrFrames(built));
                            assert.deepEqual(roundTripped.receipt, built);
                            verifiedCount += 1;
                        }
                    }
                }
            }
            assert.ok(verifiedCount > 0, "Expected at least one golden vector artifact to be verified.");
            console.log(`        (Verified ${verifiedCount} Java-generated golden vector artifacts)`);
        });
    }
}

console.log(`All ${passed} TypeScript/Node SDK tests passed.`);
