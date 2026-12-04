/**
 * OSCAR 4.1.1 Maintenance Handoff & Closed-Loop Service Receipt SDK (Node.js / TypeScript ESM)
 *
 * Zero external runtime dependencies — built strictly on standard Node.js `node:crypto` and `node:zlib`.
 *
 * Implements the locked OSCAR 4.1.1 wire & cryptographic protocol:
 *   - Outbound QR framing:  OSCAR-MH:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>
 *   - Inbound QR framing:   OSCAR-SR:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>
 *   - Compression:          RFC 1950 zlib (compressed <= 32,768 B, decompressed <= 262,144 B)
 *   - Transport encoding:   RFC 9285 Base45 (100% QR Alphanumeric mode)
 *   - Envelope signature:   Ed25519 over exact UTF-8 compact JSON payload bytes + X.509 SPKI SHA-256 pinning
 *   - Schemas:              org.oscar.maintenance-handoff (v1) & org.oscar.service-receipt (v1)
 */

import crypto from "node:crypto";
import zlib from "node:zlib";

export const HANDOFF_SCHEMA = "org.oscar.maintenance-handoff";
export const RECEIPT_SCHEMA = "org.oscar.service-receipt";
export const PROTOCOL_VERSION = 1;
export const PAYLOAD_ENCODING = "utf8-json-base64url";

export const HANDOFF_QR_PREFIX = "OSCAR-MH:1:";
export const RECEIPT_QR_PREFIX = "OSCAR-SR:1:";

export const BASE45_ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:";
const BASE45_DECODE_TABLE = new Int16Array(128).fill(-1);
for (let i = 0; i < BASE45_ALPHABET.length; i += 1) {
    BASE45_DECODE_TABLE[BASE45_ALPHABET.charCodeAt(i)] = i;
}

export const MAX_QR_FRAMES = 32;
export const MAX_QR_CHUNK_CHARS = 900;
export const MAX_COMPRESSED_BYTES = 32768;
export const MAX_DECOMPRESSED_BYTES = 262144;

// RFC 8410 Ed25519 X.509 SubjectPublicKeyInfo (SPKI) 12-byte DER header
const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");

export const SERVICE_CATEGORIES = Object.freeze([
    "HARDWARE_REPLACE",
    "CALIBRATION",
    "CLEANING_ALIGNMENT",
    "NETWORK_FIX",
    "FIRMWARE_UPDATE",
    "OTHER",
]);

const SERVICE_CATEGORY_ALIASES = Object.freeze({
    HARDWARE_REPLACE: "HARDWARE_REPLACE",
    HARDWARE: "HARDWARE_REPLACE",
    REPAIR: "HARDWARE_REPLACE",
    REPLACE: "HARDWARE_REPLACE",
    REPLACEMENT: "HARDWARE_REPLACE",
    PART_REPLACEMENT: "HARDWARE_REPLACE",
    PARTS_REPLACEMENT: "HARDWARE_REPLACE",
    PARTS_REPLACED: "HARDWARE_REPLACE",
    PMT_REPLACEMENT: "HARDWARE_REPLACE",
    DETECTOR_REPLACEMENT: "HARDWARE_REPLACE",
    COMPONENT_REPLACE: "HARDWARE_REPLACE",
    CALIBRATION: "CALIBRATION",
    CAL: "CALIBRATION",
    RECALIBRATION: "CALIBRATION",
    GAIN_ALIGNMENT: "CALIBRATION",
    DETECTOR_CALIBRATION: "CALIBRATION",
    CLEANING_ALIGNMENT: "CLEANING_ALIGNMENT",
    CLEANING: "CLEANING_ALIGNMENT",
    ALIGNMENT: "CLEANING_ALIGNMENT",
    OPTICS: "CLEANING_ALIGNMENT",
    OPTICS_CLEANING: "CLEANING_ALIGNMENT",
    SENSOR_ALIGNMENT: "CLEANING_ALIGNMENT",
    CLEAN_AND_ALIGN: "CLEANING_ALIGNMENT",
    NETWORK_FIX: "NETWORK_FIX",
    NETWORK: "NETWORK_FIX",
    NETWORKING: "NETWORK_FIX",
    UPLINK: "NETWORK_FIX",
    SWITCH: "NETWORK_FIX",
    CABLING: "NETWORK_FIX",
    SWITCH_FIX: "NETWORK_FIX",
    COMMS_FIX: "NETWORK_FIX",
    FIRMWARE_UPDATE: "FIRMWARE_UPDATE",
    FIRMWARE: "FIRMWARE_UPDATE",
    SOFTWARE: "FIRMWARE_UPDATE",
    SOFTWARE_UPDATE: "FIRMWARE_UPDATE",
    PATCH: "FIRMWARE_UPDATE",
    CONFIG: "FIRMWARE_UPDATE",
    CONFIG_UPDATE: "FIRMWARE_UPDATE",
    OTHER: "OTHER",
    GENERAL: "OTHER",
    INSPECTION: "OTHER",
    PARTS_ORDERED: "OTHER",
    DEFERRED: "OTHER",
    TRIAGE: "OTHER",
    MONITORING: "OTHER",
});

export const RESOLUTION_ACTIONS = Object.freeze([
    "RESOLVE",
    "DEFER_FOR_MAINTENANCE",
    "SNOOZE_24H",
    "SNOOZE_7D",
    "SNOOZE_30D",
    "DISMISS_AT_BASELINE",
    "ANNOTATION_ONLY",
]);

const RESOLUTION_ACTION_SET = new Set(RESOLUTION_ACTIONS);
const STRICT_UTF8_DECODER = new TextDecoder("utf-8", { fatal: true });
const HEX64_REGEX = /^[0-9a-f]{64}$/;
const HEX_KEY_ID_REGEX = /^[0-9a-f]{8,64}$/;
const BASE64URL_REGEX = /^[A-Za-z0-9_-]+$/;
const QR_FRAME_REGEX = /^(OSCAR-(?:MH|SR):1:)([1-9]\d*)\/([1-9]\d*)\/([0-9A-F]{8}):([\s\S]+)$/;

function toUint8Array(input, label = "input") {
    if (input instanceof Uint8Array) {
        return input;
    }
    if (input instanceof ArrayBuffer) {
        return new Uint8Array(input);
    }
    throw new TypeError(`${label} must be a Uint8Array or Buffer.`);
}

function sha256Hex(bytes) {
    return crypto.createHash("sha256").update(bytes).digest("hex");
}

function constantTimeHexEqual(left, right) {
    if (typeof left !== "string" || typeof right !== "string" || left.length !== right.length) {
        return false;
    }
    const leftBuf = Buffer.from(left, "utf8");
    const rightBuf = Buffer.from(right, "utf8");
    return leftBuf.length === rightBuf.length && crypto.timingSafeEqual(leftBuf, rightBuf);
}

/**
 * Encodes bytes as unpadded RFC 4648 base64url.
 * @param {Uint8Array} bytes
 * @returns {string}
 */
export function base64UrlEncode(bytes) {
    const view = toUint8Array(bytes, "bytes");
    return Buffer.from(view.buffer, view.byteOffset, view.byteLength).toString("base64url");
}

/**
 * Strictly decodes unpadded RFC 4648 base64url into a Uint8Array.
 * @param {string} value
 * @returns {Uint8Array}
 */
export function base64UrlDecode(value) {
    if (typeof value !== "string" || value.length === 0 || value.length % 4 === 1 || !BASE64URL_REGEX.test(value)) {
        throw new Error("Invalid unpadded RFC 4648 base64url string.");
    }
    const decoded = Buffer.from(value, "base64url");
    if (decoded.toString("base64url") !== value) {
        throw new Error("Non-canonical base64url encoding.");
    }
    return new Uint8Array(decoded.buffer, decoded.byteOffset, decoded.byteLength);
}

/**
 * Encodes arbitrary bytes using RFC 9285 Base45 (100% QR Alphanumeric mode).
 * @param {Uint8Array} bytes
 * @returns {string}
 */
export function base45Encode(bytes) {
    const view = toUint8Array(bytes, "bytes");
    let output = "";
    for (let i = 0; i < view.length; i += 2) {
        if (i + 1 < view.length) {
            const x = (view[i] << 8) | view[i + 1];
            const c = x % 45;
            const d = Math.floor(x / 45) % 45;
            const e = Math.floor(x / 2025);
            output += BASE45_ALPHABET[c] + BASE45_ALPHABET[d] + BASE45_ALPHABET[e];
        } else {
            const x = view[i];
            const c = x % 45;
            const d = Math.floor(x / 45);
            output += BASE45_ALPHABET[c] + BASE45_ALPHABET[d];
        }
    }
    return output;
}

/**
 * Decodes an RFC 9285 Base45 string into bytes.
 * Never trims spaces, since space (0x20) is a valid Base45 alphabet symbol (value 36).
 * @param {string} encoded
 * @param {{ maxOutputBytes?: number }} [options]
 * @returns {Uint8Array}
 */
export function base45Decode(encoded, options = {}) {
    if (typeof encoded !== "string") {
        throw new TypeError("Base45 input must be a string.");
    }
    const maxOutputBytes = options.maxOutputBytes ?? MAX_COMPRESSED_BYTES;
    if (encoded.length % 3 === 1) {
        throw new Error("Invalid Base45 length (length % 3 === 1).");
    }
    const expectedBytes = Math.floor(encoded.length / 3) * 2 + (encoded.length % 3 === 2 ? 1 : 0);
    if (expectedBytes > maxOutputBytes) {
        throw new Error(`Decoded Base45 payload (${expectedBytes} bytes) exceeds maximum allowed (${maxOutputBytes} bytes).`);
    }

    const out = new Uint8Array(expectedBytes);
    let outIdx = 0;
    for (let i = 0; i < encoded.length;) {
        const remaining = encoded.length - i;
        const c0 = encoded.charCodeAt(i);
        const c1 = encoded.charCodeAt(i + 1);
        const v0 = c0 < 128 ? BASE45_DECODE_TABLE[c0] : -1;
        const v1 = c1 < 128 ? BASE45_DECODE_TABLE[c1] : -1;
        if (v0 < 0 || v1 < 0) {
            throw new Error(`Invalid Base45 character at offset ${v0 < 0 ? i : i + 1}.`);
        }

        if (remaining >= 3) {
            const c2 = encoded.charCodeAt(i + 2);
            const v2 = c2 < 128 ? BASE45_DECODE_TABLE[c2] : -1;
            if (v2 < 0) {
                throw new Error(`Invalid Base45 character at offset ${i + 2}.`);
            }
            const value = v0 + v1 * 45 + v2 * 2025;
            if (value > 0xffff) {
                throw new Error(`Base45 triplet overflows uint16 at offset ${i}.`);
            }
            out[outIdx++] = (value >> 8) & 0xff;
            out[outIdx++] = value & 0xff;
            i += 3;
        } else {
            const value = v0 + v1 * 45;
            if (value > 0xff) {
                throw new Error(`Base45 pair overflows uint8 at offset ${i}.`);
            }
            out[outIdx++] = value;
            i += 2;
        }
    }
    return out;
}

/**
 * Converts a 32-byte raw Ed25519 public key (base64url) into a 44-byte X.509 SPKI DER Buffer.
 * @param {string} publicKeyB64
 * @returns {Buffer}
 */
function rawPublicKeyB64ToSpkiDer(publicKeyB64) {
    const raw = base64UrlDecode(publicKeyB64);
    if (raw.length !== 32) {
        throw new Error(`Ed25519 raw public key must be exactly 32 bytes (got ${raw.length}).`);
    }
    return Buffer.concat([ED25519_SPKI_PREFIX, Buffer.from(raw.buffer, raw.byteOffset, raw.byteLength)]);
}

/**
 * Converts a 32-byte raw Ed25519 public key (unpadded base64url) to standard X.509 SPKI PEM.
 * @param {string} publicKeyB64
 * @returns {string}
 */
export function rawPublicKeyB64ToSpkiPem(publicKeyB64) {
    const spkiDer = rawPublicKeyB64ToSpkiDer(publicKeyB64);
    const b64 = spkiDer.toString("base64");
    const lines = b64.match(/.{1,64}/g) ?? [b64];
    return `-----BEGIN PUBLIC KEY-----\n${lines.join("\n")}\n-----END PUBLIC KEY-----\n`;
}

/**
 * Extracts the 32-byte raw Ed25519 public key (unpadded base64url) from an X.509 SPKI PEM string.
 * @param {string} pem
 * @returns {string}
 */
export function spkiPemToRawPublicKeyB64(pem) {
    if (typeof pem !== "string" || !pem.includes("-----BEGIN PUBLIC KEY-----")) {
        throw new Error("Expected an X.509 SPKI PEM public key (-----BEGIN PUBLIC KEY-----).");
    }
    const matches = [...pem.matchAll(/-----BEGIN PUBLIC KEY-----([\s\S]*?)-----END PUBLIC KEY-----/g)];
    if (matches.length !== 1) {
        throw new Error(`Expected exactly one SPKI PEM block (found ${matches.length}).`);
    }
    const b64 = matches[0][1].replace(/\s+/g, "");
    const der = Buffer.from(b64, "base64");
    if (der.length !== 44 || !der.subarray(0, 12).equals(ED25519_SPKI_PREFIX)) {
        throw new Error("SPKI PEM is not a valid 44-byte Ed25519 X.509 SubjectPublicKeyInfo key.");
    }
    return base64UrlEncode(der.subarray(12));
}

/**
 * Computes the lowercase 64-hex SHA-256 fingerprint of the 44-byte X.509 SPKI DER for an Ed25519 public key.
 * Accepts SPKI PEM, 43-char raw base64url public key, or an existing 64-hex SPKI SHA-256 fingerprint.
 * @param {string} keyOrFingerprint
 * @returns {string}
 */
export function computeSpkiKeyFingerprintSha256(keyOrFingerprint) {
    if (typeof keyOrFingerprint !== "string" || keyOrFingerprint.trim().length === 0) {
        throw new Error("Trusted public key or fingerprint must be a non-empty string.");
    }
    const trimmed = keyOrFingerprint.trim();
    if (trimmed.includes("-----BEGIN PUBLIC KEY-----")) {
        const rawB64 = spkiPemToRawPublicKeyB64(trimmed);
        return sha256Hex(rawPublicKeyB64ToSpkiDer(rawB64));
    }
    if (/^[0-9a-fA-F]{64}$/.test(trimmed)) {
        return trimmed.toLowerCase();
    }
    return sha256Hex(rawPublicKeyB64ToSpkiDer(trimmed));
}

function normalizeTrustedKeyFingerprints(trustedPublicKeys) {
    const entries = Array.isArray(trustedPublicKeys) ? trustedPublicKeys : [trustedPublicKeys];
    if (entries.length === 0) {
        throw new Error("trustedPublicKeys was supplied but is empty; failing closed.");
    }
    const fingerprints = [];
    for (const item of entries) {
        if (typeof item !== "string" || item.trim().length === 0) {
            throw new Error("Every trustedPublicKeys entry must be a non-empty PEM, base64url key, or SHA-256 fingerprint.");
        }
        const trimmed = item.trim();
        if (trimmed.includes("-----BEGIN PUBLIC KEY-----")) {
            const blocks = [...trimmed.matchAll(/-----BEGIN PUBLIC KEY-----[\s\S]*?-----END PUBLIC KEY-----/g)];
            if (blocks.length === 0) {
                throw new Error("Malformed SPKI PEM block in trustedPublicKeys.");
            }
            for (const block of blocks) {
                fingerprints.push(computeSpkiKeyFingerprintSha256(block[0]));
            }
        } else {
            fingerprints.push(computeSpkiKeyFingerprintSha256(trimmed));
        }
    }
    return fingerprints;
}

/**
 * Splits a multi-line QR transport string (or returns a cloned array of frames) without stripping valid Base45 spaces.
 * @param {string | string[]} framesOrTransport
 * @returns {string[]}
 */
export function splitQrTransport(framesOrTransport) {
    if (Array.isArray(framesOrTransport)) {
        return framesOrTransport.map((line) => {
            if (typeof line !== "string") {
                throw new TypeError("Every QR frame must be a string.");
            }
            return line.replace(/[\r\n]+/g, "");
        }).filter((line) => line.length > 0);
    }
    if (typeof framesOrTransport === "string") {
        return framesOrTransport
            .split(/\r?\n/)
            .filter((line) => line.length > 0);
    }
    throw new TypeError("QR input must be a string or an array of frame strings.");
}

/**
 * Parses and validates a single OSCAR-MH:1: or OSCAR-SR:1: QR frame without trimming Base45 spaces.
 * @param {string} rawFrame
 */
export function parseQrFrame(rawFrame) {
    if (typeof rawFrame !== "string") {
        throw new TypeError("QR frame must be a string.");
    }
    const cleaned = rawFrame.replace(/[\r\n]+/g, "");
    const match = QR_FRAME_REGEX.exec(cleaned);
    if (!match) {
        throw new Error("Invalid OSCAR QR frame format. Expected OSCAR-MH:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK> or OSCAR-SR:1:...");
    }
    const prefix = match[1];
    const part = Number.parseInt(match[2], 10);
    const total = Number.parseInt(match[3], 10);
    const msgId = match[4];
    const chunk = match[5];

    if (!Number.isInteger(total) || total < 1 || total > MAX_QR_FRAMES) {
        throw new Error(`Invalid QR frame total ${total} (must be 1..${MAX_QR_FRAMES}).`);
    }
    if (!Number.isInteger(part) || part < 1 || part > total) {
        throw new Error(`Invalid QR frame part ${part}/${total}.`);
    }
    if (chunk.length < 1 || chunk.length > MAX_QR_CHUNK_CHARS) {
        throw new Error(`QR Base45 chunk length ${chunk.length} exceeds allowed 1..${MAX_QR_CHUNK_CHARS} characters.`);
    }
    for (let i = 0; i < chunk.length; i += 1) {
        const code = chunk.charCodeAt(i);
        if (code >= 128 || BASE45_DECODE_TABLE[code] < 0) {
            throw new Error(`QR Base45 chunk contains non-Base45 character at offset ${i}.`);
        }
    }
    return { prefix, part, total, msgId, chunk };
}

function safeInflateZlib(compressedBytes) {
    if (compressedBytes.length === 0) {
        throw new Error("Compressed payload is empty.");
    }
    if (compressedBytes.length > MAX_COMPRESSED_BYTES) {
        throw new Error(`Compressed payload (${compressedBytes.length} bytes) exceeds ${MAX_COMPRESSED_BYTES} byte limit.`);
    }
    try {
        const inflated = zlib.inflateSync(compressedBytes, {
            maxOutputLength: MAX_DECOMPRESSED_BYTES,
        });
        if (inflated.length > MAX_DECOMPRESSED_BYTES) {
            throw new Error(`Decompressed payload exceeds ${MAX_DECOMPRESSED_BYTES} byte zip-bomb limit.`);
        }
        return new Uint8Array(inflated.buffer, inflated.byteOffset, inflated.byteLength);
    } catch (err) {
        if (err && (err.code === "ERR_BUFFER_TOO_LARGE" || err instanceof RangeError)) {
            throw new Error(`Decompressed payload exceeds ${MAX_DECOMPRESSED_BYTES} byte zip-bomb limit.`);
        }
        throw new Error(`Failed to zlib-decompress QR payload: ${err?.message ?? err}`);
    }
}

/**
 * Stateful multi-frame QR collector supporting out-of-order scans, duplicate frame idempotency,
 * conflict detection, SHA-256 MSG_ID verification, and streaming zip-bomb bounds.
 */
export class QrFrameCollector {
    /**
     * @param {{ expectedPrefix?: "OSCAR-MH:1:" | "OSCAR-SR:1:" }} [options]
     */
    constructor(options = {}) {
        const expectedPrefix = options.expectedPrefix ?? null;
        if (expectedPrefix !== null && expectedPrefix !== HANDOFF_QR_PREFIX && expectedPrefix !== RECEIPT_QR_PREFIX) {
            throw new Error(`Unsupported expectedPrefix: ${expectedPrefix}`);
        }
        this.expectedPrefix = expectedPrefix;
        this.reset();
    }

    reset() {
        this.prefix = this.expectedPrefix;
        this.total = null;
        this.msgId = null;
        this.parts = new Map();
    }

    /**
     * Adds one scanned QR frame in any order.
     * @param {string} rawFrame
     */
    addFrame(rawFrame) {
        const parsed = parseQrFrame(rawFrame);
        if (this.expectedPrefix && parsed.prefix !== this.expectedPrefix) {
            throw new Error(`Unexpected QR frame prefix ${parsed.prefix}; expected ${this.expectedPrefix}.`);
        }
        if (this.total === null) {
            this.prefix = parsed.prefix;
            this.total = parsed.total;
            this.msgId = parsed.msgId;
        } else {
            if (parsed.prefix !== this.prefix) {
                throw new Error(`Mixed QR frame prefixes: expected ${this.prefix}, got ${parsed.prefix}.`);
            }
            if (parsed.msgId !== this.msgId) {
                throw new Error(`QR MSG_ID mismatch: expected ${this.msgId}, got ${parsed.msgId}.`);
            }
            if (parsed.total !== this.total) {
                throw new Error(`QR frame total mismatch: expected ${this.total}, got ${parsed.total}.`);
            }
        }

        let duplicate = false;
        if (this.parts.has(parsed.part)) {
            if (this.parts.get(parsed.part) !== parsed.chunk) {
                throw new Error(`Conflicting Base45 payload for QR frame ${parsed.part}/${parsed.total}.`);
            }
            duplicate = true;
        } else {
            this.parts.set(parsed.part, parsed.chunk);
        }

        return {
            ...this.getStatus(),
            part: parsed.part,
            duplicate,
        };
    }

    isComplete() {
        return this.total !== null && this.parts.size === this.total;
    }

    getMissingParts() {
        if (this.total === null) {
            return [];
        }
        const missing = [];
        for (let i = 1; i <= this.total; i += 1) {
            if (!this.parts.has(i)) {
                missing.push(i);
            }
        }
        return missing;
    }

    getStatus() {
        return {
            prefix: this.prefix,
            msgId: this.msgId,
            total: this.total,
            receivedCount: this.parts.size,
            missingParts: this.getMissingParts(),
            complete: this.isComplete(),
        };
    }

    /**
     * Reassembles, Base45-decodes, verifies MSG_ID against SHA-256(compressed), and zlib-decompresses bytes.
     */
    assembleBytes() {
        if (!this.isComplete()) {
            const missing = this.getMissingParts();
            throw new Error(
                this.total === null
                    ? "No QR frames have been collected."
                    : `Incomplete QR sequence (${this.parts.size}/${this.total}); missing parts: ${missing.join(", ")}.`,
            );
        }
        let combinedBase45 = "";
        for (let i = 1; i <= this.total; i += 1) {
            combinedBase45 += this.parts.get(i);
        }
        const compressed = base45Decode(combinedBase45, { maxOutputBytes: MAX_COMPRESSED_BYTES });
        const computedMsgId = sha256Hex(compressed).slice(0, 8).toUpperCase();
        if (!constantTimeHexEqual(computedMsgId, this.msgId)) {
            throw new Error(`QR MSG_ID checksum mismatch: expected ${this.msgId}, computed ${computedMsgId}.`);
        }
        const decompressed = safeInflateZlib(compressed);
        return {
            prefix: this.prefix,
            msgId: this.msgId,
            frameCount: this.total,
            compressedBytes: compressed.length,
            decompressedBytes: decompressed.length,
            bytes: decompressed,
        };
    }

    /**
     * Reassembles and parses the decompressed UTF-8 JSON document.
     */
    assembleJson() {
        const result = this.assembleBytes();
        const text = STRICT_UTF8_DECODER.decode(result.bytes);
        let json;
        try {
            json = JSON.parse(text);
        } catch (err) {
            throw new Error(`Decompressed QR payload is not valid JSON: ${err?.message ?? err}`);
        }
        return {
            prefix: result.prefix,
            msgId: result.msgId,
            frameCount: result.frameCount,
            compressedBytes: result.compressedBytes,
            decompressedBytes: result.decompressedBytes,
            json,
        };
    }
}

/**
 * Encodes a JSON value or UTF-8 bytes into 1..32 OSCAR QR Alphanumeric frames.
 * @param {"OSCAR-MH:1:" | "OSCAR-SR:1:"} prefix
 * @param {unknown} payload
 * @param {{ maxChunkChars?: number, compressionLevel?: number }} [options]
 * @returns {string[]}
 */
export function encodeQrFrames(prefix, payload, options = {}) {
    if (prefix !== HANDOFF_QR_PREFIX && prefix !== RECEIPT_QR_PREFIX) {
        throw new Error(`Unsupported QR prefix: ${prefix}`);
    }
    const maxChunkChars = options.maxChunkChars ?? MAX_QR_CHUNK_CHARS;
    if (!Number.isInteger(maxChunkChars) || maxChunkChars < 1 || maxChunkChars > MAX_QR_CHUNK_CHARS) {
        throw new Error(`maxChunkChars must be an integer between 1 and ${MAX_QR_CHUNK_CHARS}.`);
    }

    let utf8Bytes;
    if (payload instanceof Uint8Array) {
        utf8Bytes = payload;
    } else if (typeof payload === "string") {
        utf8Bytes = Buffer.from(payload, "utf8");
    } else {
        utf8Bytes = Buffer.from(JSON.stringify(payload), "utf8");
    }

    if (utf8Bytes.length > MAX_DECOMPRESSED_BYTES) {
        throw new Error(`Payload size (${utf8Bytes.length} bytes) exceeds ${MAX_DECOMPRESSED_BYTES} byte limit.`);
    }

    const compressed = zlib.deflateSync(utf8Bytes, {
        level: options.compressionLevel ?? zlib.constants.Z_BEST_COMPRESSION,
    });
    if (compressed.length > MAX_COMPRESSED_BYTES) {
        throw new Error(`Compressed QR payload (${compressed.length} bytes) exceeds ${MAX_COMPRESSED_BYTES} byte limit.`);
    }

    const msgId = sha256Hex(compressed).slice(0, 8).toUpperCase();
    const encoded = base45Encode(compressed);
    const total = Math.max(1, Math.ceil(encoded.length / maxChunkChars));
    if (total > MAX_QR_FRAMES) {
        throw new Error(`Payload requires ${total} QR frames, exceeding maximum of ${MAX_QR_FRAMES}.`);
    }

    const frames = [];
    for (let i = 0; i < total; i += 1) {
        const chunk = encoded.slice(i * maxChunkChars, (i + 1) * maxChunkChars);
        frames.push(`${prefix}${i + 1}/${total}/${msgId}:${chunk}`);
    }
    return frames;
}

/**
 * Decodes an array of QR frames (or newline-separated transport string) in any order.
 * @param {string | string[]} framesOrTransport
 * @param {{ expectedPrefix?: "OSCAR-MH:1:" | "OSCAR-SR:1:" }} [options]
 */
export function decodeQrFrames(framesOrTransport, options = {}) {
    const frames = splitQrTransport(framesOrTransport);
    if (frames.length === 0) {
        throw new Error("No QR frames supplied.");
    }
    const collector = new QrFrameCollector({ expectedPrefix: options.expectedPrefix ?? null });
    for (const frame of frames) {
        collector.addFrame(frame);
    }
    return collector.assembleJson();
}

/**
 * Signs a Maintenance Handoff payload with an Ed25519 private key (utility for mock emitters & self-tests).
 * @param {object} payload
 * @param {crypto.KeyObject | string} privateKey
 * @param {{ includeHumanPayload?: boolean, keyIdLength?: number }} [options]
 */
export function signHandoffPayload(payload, privateKey, options = {}) {
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
        throw new TypeError("Handoff payload must be a JSON object.");
    }
    if (payload.schema !== HANDOFF_SCHEMA || payload.version !== PROTOCOL_VERSION) {
        throw new Error(`Payload must declare schema="${HANDOFF_SCHEMA}" and version=${PROTOCOL_VERSION}.`);
    }
    const privKeyObj = typeof privateKey === "string"
        ? crypto.createPrivateKey(privateKey)
        : privateKey;
    const pubKeyObj = crypto.createPublicKey(privKeyObj);
    const spkiDer = pubKeyObj.export({ format: "der", type: "spki" });
    if (spkiDer.length !== 44 || !spkiDer.subarray(0, 12).equals(ED25519_SPKI_PREFIX)) {
        throw new Error("Private key must be an Ed25519 key.");
    }

    const rawPublicKey = spkiDer.subarray(12);
    const keyFingerprintSha256 = sha256Hex(spkiDer);
    const keyIdLength = options.keyIdLength ?? 16;
    const keyId = keyFingerprintSha256.slice(0, keyIdLength);

    const payloadBytes = Buffer.from(JSON.stringify(payload), "utf8");
    const payloadB64 = base64UrlEncode(payloadBytes);
    const payloadSha256 = sha256Hex(payloadBytes);
    const signatureBytes = crypto.sign(null, payloadBytes, privKeyObj);

    const envelope = {
        schema: HANDOFF_SCHEMA,
        version: PROTOCOL_VERSION,
        payloadEncoding: PAYLOAD_ENCODING,
        payloadB64,
        payloadSha256,
        signature: {
            algorithm: "Ed25519",
            keyId,
            keyFingerprintSha256,
            publicKeyB64: base64UrlEncode(rawPublicKey),
            signatureB64: base64UrlEncode(signatureBytes),
        },
    };
    if (options.includeHumanPayload) {
        envelope.payload = JSON.parse(payloadBytes.toString("utf8"));
    }
    return envelope;
}

/**
 * Cryptographically verifies an `org.oscar.maintenance-handoff` v1 Ed25519 envelope.
 * Always verifies and parses `payloadB64` as the sole authenticated payload (ignoring any unverified `payload` mirror).
 *
 * @param {object} envelope
 * @param {{ trustedPublicKeys?: string | string[] }} [options]
 */
export function verifyHandoffEnvelope(envelope, options = {}) {
    if (!envelope || typeof envelope !== "object" || Array.isArray(envelope)) {
        throw new Error("Handoff envelope must be a JSON object.");
    }
    if (envelope.schema !== HANDOFF_SCHEMA) {
        throw new Error(`Unexpected envelope schema "${envelope.schema}" (expected "${HANDOFF_SCHEMA}").`);
    }
    if (envelope.version !== PROTOCOL_VERSION) {
        throw new Error(`Unsupported envelope version ${envelope.version} (expected ${PROTOCOL_VERSION}).`);
    }
    if (envelope.payloadEncoding !== PAYLOAD_ENCODING) {
        throw new Error(`Unsupported payloadEncoding "${envelope.payloadEncoding}" (expected "${PAYLOAD_ENCODING}").`);
    }
    if (typeof envelope.payloadSha256 !== "string" || !HEX64_REGEX.test(envelope.payloadSha256)) {
        throw new Error("Envelope payloadSha256 must be a 64-character lowercase hex SHA-256 digest.");
    }

    const sig = envelope.signature;
    if (!sig || typeof sig !== "object" || Array.isArray(sig)) {
        throw new Error("Envelope signature object is required.");
    }
    if (sig.algorithm !== "Ed25519") {
        throw new Error(`Unsupported signature algorithm "${sig.algorithm}" (expected "Ed25519").`);
    }
    if (typeof sig.keyFingerprintSha256 !== "string" || !HEX64_REGEX.test(sig.keyFingerprintSha256)) {
        throw new Error("signature.keyFingerprintSha256 must be a 64-character lowercase hex digest.");
    }
    if (typeof sig.keyId !== "string" || !HEX_KEY_ID_REGEX.test(sig.keyId)) {
        throw new Error("signature.keyId must be an 8..64 character lowercase hex prefix.");
    }

    // Step 1: Decode exact signed payload bytes
    const payloadBytes = base64UrlDecode(envelope.payloadB64);
    if (payloadBytes.length > MAX_DECOMPRESSED_BYTES) {
        throw new Error(`Decoded payloadB64 (${payloadBytes.length} bytes) exceeds ${MAX_DECOMPRESSED_BYTES} byte limit.`);
    }

    // Step 2: Constant-time SHA-256 payload digest check
    const computedPayloadSha256 = sha256Hex(payloadBytes);
    if (!constantTimeHexEqual(computedPayloadSha256, envelope.payloadSha256)) {
        throw new Error("Payload SHA-256 digest mismatch (payloadB64 has been modified or corrupted).");
    }

    // Step 3: Reconstruct 44-byte Ed25519 SPKI DER & verify keyFingerprintSha256 + keyId prefix
    const spkiDer = rawPublicKeyB64ToSpkiDer(sig.publicKeyB64);
    const computedFingerprint = sha256Hex(spkiDer);
    if (!constantTimeHexEqual(computedFingerprint, sig.keyFingerprintSha256)) {
        throw new Error("Ed25519 public key SPKI SHA-256 fingerprint mismatch.");
    }
    if (!computedFingerprint.startsWith(sig.keyId)) {
        throw new Error(`signature.keyId (${sig.keyId}) is not a prefix of keyFingerprintSha256.`);
    }

    // Step 4: Enforce caller-supplied pinned site public key(s) if provided
    let pinnedKeyMatched = false;
    if (options.trustedPublicKeys !== undefined && options.trustedPublicKeys !== null) {
        const trustedFingerprints = normalizeTrustedKeyFingerprints(options.trustedPublicKeys);
        pinnedKeyMatched = trustedFingerprints.some((fp) => constantTimeHexEqual(fp, computedFingerprint));
        if (!pinnedKeyMatched) {
            throw new Error(
                `Untrusted signing key: envelope keyFingerprintSha256 (${computedFingerprint}) does not match any pinned site key.`,
            );
        }
    }

    // Step 5: Cryptographic Ed25519 signature verification over exact payloadBytes
    const signatureBytes = base64UrlDecode(sig.signatureB64);
    if (signatureBytes.length !== 64) {
        throw new Error(`Ed25519 signature must be exactly 64 bytes (got ${signatureBytes.length}).`);
    }
    const publicKeyObj = crypto.createPublicKey({ key: spkiDer, format: "der", type: "spki" });
    const verified = crypto.verify(null, payloadBytes, publicKeyObj, signatureBytes);
    if (!verified) {
        throw new Error("Ed25519 signature verification failed.");
    }

    // Step 6: Strict UTF-8 decode & inner payload schema validation
    const payloadText = STRICT_UTF8_DECODER.decode(payloadBytes);
    let payload;
    try {
        payload = JSON.parse(payloadText);
    } catch (err) {
        throw new Error(`Verified payloadBytes is not valid JSON: ${err?.message ?? err}`);
    }
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
        throw new Error("Verified handoff payload must be a JSON object.");
    }
    if (payload.schema !== HANDOFF_SCHEMA || payload.version !== PROTOCOL_VERSION) {
        throw new Error(
            `Inner payload schema/version mismatch: got ${payload.schema} v${payload.version}, expected ${HANDOFF_SCHEMA} v${PROTOCOL_VERSION}.`,
        );
    }
    if (!Array.isArray(payload.issues)) {
        throw new Error("Verified handoff payload is missing required issues[] array.");
    }

    return {
        valid: true,
        pinnedKeyMatched,
        keyId: sig.keyId,
        keyFingerprintSha256: computedFingerprint,
        publicKeyB64: sig.publicKeyB64,
        publicKeyPem: rawPublicKeyB64ToSpkiPem(sig.publicKeyB64),
        payloadSha256: computedPayloadSha256,
        sandboxMode: Boolean(payload.sandboxMode),
        payload,
    };
}

/**
 * Parses a JSON file or REST API body (string, Uint8Array, or object) and cryptographically verifies the handoff envelope.
 * @param {string | Uint8Array | object} jsonInput
 * @param {{ trustedPublicKeys?: string | string[] }} [options]
 */
export function parseHandoffJson(jsonInput, options = {}) {
    let parsed;
    if (typeof jsonInput === "string") {
        parsed = JSON.parse(jsonInput);
    } else if (jsonInput instanceof Uint8Array) {
        parsed = JSON.parse(STRICT_UTF8_DECODER.decode(jsonInput));
    } else if (jsonInput && typeof jsonInput === "object") {
        parsed = jsonInput;
    } else {
        throw new TypeError("parseHandoffJson expects a JSON string, Uint8Array, or parsed object.");
    }
    return verifyHandoffEnvelope(parsed, options);
}

/**
 * Decodes 1..32 outbound `OSCAR-MH:1:` QR frames (in any order) and verifies the Ed25519 handoff envelope.
 * @param {string | string[]} framesOrTransport
 * @param {{ trustedPublicKeys?: string | string[] }} [options]
 */
export function decodeHandoffQrFrames(framesOrTransport, options = {}) {
    const decoded = decodeQrFrames(framesOrTransport, { expectedPrefix: HANDOFF_QR_PREFIX });
    const verified = verifyHandoffEnvelope(decoded.json, options);
    return {
        ...verified,
        transport: {
            prefix: decoded.prefix,
            msgId: decoded.msgId,
            frameCount: decoded.frameCount,
            compressedBytes: decoded.compressedBytes,
            decompressedBytes: decoded.decompressedBytes,
        },
    };
}

/**
 * Normalizes a canonical or friendly alias serviceCategory into one of OSCAR's 6 canonical ServiceCategory values.
 * @param {string} category
 * @returns {"HARDWARE_REPLACE" | "CALIBRATION" | "CLEANING_ALIGNMENT" | "NETWORK_FIX" | "FIRMWARE_UPDATE" | "OTHER"}
 */
export function normalizeServiceCategory(category) {
    if (typeof category !== "string" || category.trim().length === 0) {
        throw new Error("serviceCategory is required.");
    }
    const key = category.trim().toUpperCase().replace(/[\s/-]+/g, "_");
    const canonical = SERVICE_CATEGORY_ALIASES[key];
    if (!canonical) {
        throw new Error(
            `Unknown serviceCategory "${category}". Allowed canonical values: ${SERVICE_CATEGORIES.join(", ")}.`,
        );
    }
    return canonical;
}

function validateAndNormalizeReceiptEntry(entry, index) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
        throw new Error(`entries[${index}] must be an object.`);
    }
    const resolutionAction = typeof entry.resolutionAction === "string"
        ? entry.resolutionAction.trim().toUpperCase()
        : "";
    if (!RESOLUTION_ACTION_SET.has(resolutionAction)) {
        throw new Error(
            `entries[${index}].resolutionAction "${entry.resolutionAction}" is invalid. Allowed: ${RESOLUTION_ACTIONS.join(", ")}.`,
        );
    }

    const serviceCategory = normalizeServiceCategory(entry.serviceCategory);
    const workPerformed = typeof entry.workPerformed === "string" ? entry.workPerformed.trim() : "";
    if (workPerformed.length === 0) {
        throw new Error(`entries[${index}].workPerformed must be a non-empty string.`);
    }

    const indicatorId = typeof entry.indicatorId === "string" && entry.indicatorId.trim().length > 0
        ? entry.indicatorId.trim()
        : undefined;
    const targetUid = typeof entry.targetUid === "string" && entry.targetUid.trim().length > 0
        ? entry.targetUid.trim()
        : undefined;
    const targetLabel = typeof entry.targetLabel === "string" && entry.targetLabel.trim().length > 0
        ? entry.targetLabel.trim()
        : undefined;
    const dtcCode = typeof entry.dtcCode === "string" && entry.dtcCode.trim().length > 0
        ? entry.dtcCode.trim()
        : undefined;

    const hasTarget = Boolean(targetUid || targetLabel);
    const validLookup = Boolean(
        indicatorId
        || (hasTarget && dtcCode)
        || (resolutionAction === "ANNOTATION_ONLY" && hasTarget),
    );
    if (!validLookup) {
        throw new Error(
            `entries[${index}] must include indicatorId OR (targetUid/targetLabel + dtcCode)`
            + " (or targetUid/targetLabel for ANNOTATION_ONLY).",
        );
    }

    const normalized = {};
    if (indicatorId !== undefined) normalized.indicatorId = indicatorId;
    if (targetUid !== undefined) normalized.targetUid = targetUid;
    if (targetLabel !== undefined) normalized.targetLabel = targetLabel;
    if (dtcCode !== undefined) normalized.dtcCode = dtcCode;
    if (typeof entry.externalTicketId === "string" && entry.externalTicketId.trim().length > 0) {
        normalized.externalTicketId = entry.externalTicketId.trim();
    }
    normalized.serviceCategory = serviceCategory;
    normalized.workPerformed = workPerformed;
    if (entry.partsReplaced !== undefined && entry.partsReplaced !== null) {
        if (!Array.isArray(entry.partsReplaced)) {
            throw new Error(`entries[${index}].partsReplaced must be an array of strings.`);
        }
        const cleanedParts = entry.partsReplaced
            .map((part) => (typeof part === "string" ? part.trim() : ""))
            .filter((part) => part.length > 0);
        if (cleanedParts.length > 0) {
            normalized.partsReplaced = cleanedParts;
        }
    }
    normalized.resolutionAction = resolutionAction;
    if (typeof entry.serviceTimestamp === "string" && entry.serviceTimestamp.trim().length > 0) {
        normalized.serviceTimestamp = entry.serviceTimestamp.trim();
    }
    return normalized;
}

/**
 * Builds and validates a canonical `org.oscar.service-receipt` v1 payload for import into OSCAR.
 * @param {{
 *   receiptId?: string,
 *   sourceSystem: string,
 *   handoffId?: string | null,
 *   completedAt?: string | null,
 *   technician?: string | null,
 *   entries: Array<object>
 * }} input
 */
export function buildServiceReceipt(input) {
    if (!input || typeof input !== "object" || Array.isArray(input)) {
        throw new TypeError("Service receipt input must be an object.");
    }
    if (input.schema !== undefined && input.schema !== RECEIPT_SCHEMA) {
        throw new Error(`Unexpected receipt schema "${input.schema}" (expected "${RECEIPT_SCHEMA}").`);
    }
    if (input.version !== undefined && input.version !== PROTOCOL_VERSION) {
        throw new Error(`Unsupported receipt version ${input.version} (expected ${PROTOCOL_VERSION}).`);
    }

    const receiptId = typeof input.receiptId === "string" && input.receiptId.trim().length > 0
        ? input.receiptId.trim()
        : `rcpt-${crypto.randomUUID()}`;
    const sourceSystem = typeof input.sourceSystem === "string" ? input.sourceSystem.trim() : "";
    if (sourceSystem.length === 0) {
        throw new Error("sourceSystem must be a non-empty string.");
    }
    if (!Array.isArray(input.entries) || input.entries.length === 0) {
        throw new Error("entries must be a non-empty array.");
    }

    const receipt = {
        schema: RECEIPT_SCHEMA,
        version: PROTOCOL_VERSION,
        receiptId,
        sourceSystem,
    };
    if (typeof input.handoffId === "string" && input.handoffId.trim().length > 0) {
        receipt.handoffId = input.handoffId.trim();
    }
    if (input.completedAt !== null) {
        receipt.completedAt = typeof input.completedAt === "string" && input.completedAt.trim().length > 0
            ? input.completedAt.trim()
            : new Date().toISOString();
    }
    if (typeof input.technician === "string" && input.technician.trim().length > 0) {
        receipt.technician = input.technician.trim();
    }
    receipt.entries = input.entries.map((entry, idx) => validateAndNormalizeReceiptEntry(entry, idx));
    return receipt;
}

/**
 * Validates a service receipt and encodes it into 1..32 inbound `OSCAR-SR:1:` QR frames.
 * @param {object} receipt
 * @param {{ maxChunkChars?: number, compressionLevel?: number }} [options]
 * @returns {string[]}
 */
export function encodeServiceReceiptQrFrames(receipt, options = {}) {
    const validated = buildServiceReceipt(receipt);
    return encodeQrFrames(RECEIPT_QR_PREFIX, validated, options);
}

/**
 * Decodes 1..32 inbound `OSCAR-SR:1:` QR frames (in any order) and validates the service receipt.
 * @param {string | string[]} framesOrTransport
 */
export function decodeServiceReceiptQrFrames(framesOrTransport) {
    const decoded = decodeQrFrames(framesOrTransport, { expectedPrefix: RECEIPT_QR_PREFIX });
    const raw = decoded.json;
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
        throw new Error("Decoded service receipt QR payload must be a JSON object.");
    }
    if (raw.schema !== RECEIPT_SCHEMA || raw.version !== PROTOCOL_VERSION) {
        throw new Error(
            `Service receipt schema/version mismatch: got ${raw.schema} v${raw.version}, expected ${RECEIPT_SCHEMA} v${PROTOCOL_VERSION}.`,
        );
    }
    if (typeof raw.receiptId !== "string" || raw.receiptId.trim().length === 0) {
        throw new Error("Decoded service receipt is missing required receiptId.");
    }
    const receipt = buildServiceReceipt({
        ...raw,
        completedAt: raw.completedAt ?? null,
    });
    return {
        receipt,
        transport: {
            prefix: decoded.prefix,
            msgId: decoded.msgId,
            frameCount: decoded.frameCount,
            compressedBytes: decoded.compressedBytes,
            decompressedBytes: decoded.decompressedBytes,
        },
    };
}
