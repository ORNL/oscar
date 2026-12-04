import type { KeyObject } from "node:crypto";

export const HANDOFF_SCHEMA: "org.oscar.maintenance-handoff";
export const RECEIPT_SCHEMA: "org.oscar.service-receipt";
export const PROTOCOL_VERSION: 1;
export const PAYLOAD_ENCODING: "utf8-json-base64url";

export const HANDOFF_QR_PREFIX: "OSCAR-MH:1:";
export const RECEIPT_QR_PREFIX: "OSCAR-SR:1:";
export const BASE45_ALPHABET: string;

export const MAX_QR_FRAMES: 32;
export const MAX_QR_CHUNK_CHARS: 900;
export const MAX_COMPRESSED_BYTES: 32768;
export const MAX_DECOMPRESSED_BYTES: 262144;

export type QrPrefix = "OSCAR-MH:1:" | "OSCAR-SR:1:";

export type ServiceCategory =
    | "HARDWARE_REPLACE"
    | "CALIBRATION"
    | "CLEANING_ALIGNMENT"
    | "NETWORK_FIX"
    | "FIRMWARE_UPDATE"
    | "OTHER";

export type ResolutionAction =
    | "RESOLVE"
    | "DEFER_FOR_MAINTENANCE"
    | "SNOOZE_24H"
    | "SNOOZE_7D"
    | "SNOOZE_30D"
    | "DISMISS_AT_BASELINE"
    | "ANNOTATION_ONLY";

export const SERVICE_CATEGORIES: readonly ServiceCategory[];
export const RESOLUTION_ACTIONS: readonly ResolutionAction[];

export interface MaintenanceHandoffSignature {
    algorithm: "Ed25519";
    keyId: string;
    keyFingerprintSha256: string;
    publicKeyB64: string;
    signatureB64: string;
}

export interface HandoffSiteMetadata {
    deploymentName: string;
    oscarVersion: string;
    nodeId: string;
    totalLanes: number;
    onlineLanes: number;
    degradedLanes: number;
}

export interface HandoffScope {
    statuses: string[];
    operationalView: string | null;
    filteredIndicatorIds: string[] | null;
}

export interface HandoffSummary {
    totalIssues: number;
    critical: number;
    maintenance: number;
    advisory: number;
    targetsNeedingService: number;
}

export interface HandoffIssueAck {
    action: string | null;
    byUser: string | null;
    at: string | null;
    until: string | null;
    note: string | null;
    baselineRate: number | null;
    rearmCount: number;
}

export interface HandoffIssue {
    indicatorId: string;
    targetUid: string;
    targetLabel: string;
    domain: "SENSORS" | "NETWORK" | "HOST";
    subsystemType: string;
    equipmentFamily: string | null;
    dtcCode: string;
    ruleId: string;
    ruleVersion: string;
    severity: "ADVISORY" | "MAINTENANCE" | "CRITICAL";
    state: "ACTIVE" | "SNOOZED" | "DEFERRED_MAINTENANCE" | "DISMISSED_AT_BASELINE" | "RESOLVED";
    observedText: string;
    operatorImpact: string | null;
    metrics: Record<string, number | string | boolean | null> | null;
    possibleCauses: string[];
    recommendedChecks: string[];
    firstSeenAt: string | null;
    lastSeenAt: string | null;
    occurrenceCount: number;
    ack: HandoffIssueAck | null;
}

export interface HandoffServiceHistoryEntry {
    annotationId?: string;
    scopeType?: string;
    targetUid?: string;
    targetLabel?: string;
    serviceTimeUtc?: string;
    category?: string;
    summary?: string;
    author?: string;
    linkedIndicatorIds?: string[];
}

export interface MaintenanceHandoffPayload {
    schema: "org.oscar.maintenance-handoff";
    version: 1;
    handoffId: string;
    generatedAt: string;
    site: HandoffSiteMetadata;
    scope: HandoffScope;
    summary: HandoffSummary;
    issues: HandoffIssue[];
    recentServiceHistory: HandoffServiceHistoryEntry[];
    sandboxMode: boolean;
}

export interface MaintenanceHandoffEnvelope {
    schema: "org.oscar.maintenance-handoff";
    version: 1;
    payloadEncoding: "utf8-json-base64url";
    payloadB64: string;
    payloadSha256: string;
    signature: MaintenanceHandoffSignature;
    payload?: MaintenanceHandoffPayload | null;
}

export interface QrTransportMetadata {
    prefix: QrPrefix;
    msgId: string;
    frameCount: number;
    compressedBytes: number;
    decompressedBytes: number;
}

export interface VerifiedHandoffResult {
    valid: true;
    pinnedKeyMatched: boolean;
    keyId: string;
    keyFingerprintSha256: string;
    publicKeyB64: string;
    publicKeyPem: string;
    payloadSha256: string;
    sandboxMode: boolean;
    payload: MaintenanceHandoffPayload;
}

export interface VerifiedQrHandoffResult extends VerifiedHandoffResult {
    transport: QrTransportMetadata;
}

export interface VerifyHandoffOptions {
    /**
     * Pinned site Ed25519 public key(s) accepted for origin authentication.
     * Each entry may be an X.509 SPKI PEM string (single or multi-PEM bundle),
     * a 43-char unpadded base64url raw 32-byte public key, or a 64-hex SPKI SHA-256 fingerprint.
     */
    trustedPublicKeys?: string | string[];
}

export interface ServiceReceiptEntryInput {
    indicatorId?: string | null;
    targetUid?: string | null;
    targetLabel?: string | null;
    dtcCode?: string | null;
    externalTicketId?: string | null;
    serviceCategory: ServiceCategory | string;
    workPerformed: string;
    partsReplaced?: string[] | null;
    resolutionAction: ResolutionAction;
    serviceTimestamp?: string | null;
}

export interface ServiceReceiptEntry {
    indicatorId?: string;
    targetUid?: string;
    targetLabel?: string;
    dtcCode?: string;
    externalTicketId?: string;
    serviceCategory: ServiceCategory;
    workPerformed: string;
    partsReplaced?: string[];
    resolutionAction: ResolutionAction;
    serviceTimestamp?: string;
}

export interface ServiceReceiptInput {
    schema?: "org.oscar.service-receipt";
    version?: 1;
    receiptId?: string;
    sourceSystem: string;
    handoffId?: string | null;
    completedAt?: string | null;
    technician?: string | null;
    entries: ServiceReceiptEntryInput[];
}

export interface ServiceReceipt {
    schema: "org.oscar.service-receipt";
    version: 1;
    receiptId: string;
    sourceSystem: string;
    handoffId?: string;
    completedAt?: string;
    technician?: string;
    entries: ServiceReceiptEntry[];
}

export interface DecodedServiceReceiptResult {
    receipt: ServiceReceipt;
    transport: QrTransportMetadata;
}

export interface QrFrameHeader {
    prefix: QrPrefix;
    part: number;
    total: number;
    msgId: string;
    chunk: string;
}

export interface QrCollectorStatus {
    prefix: QrPrefix | null;
    msgId: string | null;
    total: number | null;
    receivedCount: number;
    missingParts: number[];
    complete: boolean;
}

export interface QrAddFrameResult extends QrCollectorStatus {
    part: number;
    duplicate: boolean;
}

export interface DecodedQrBytesResult extends QrTransportMetadata {
    bytes: Uint8Array;
}

export interface DecodedQrJsonResult<T = unknown> extends QrTransportMetadata {
    json: T;
}

export function base64UrlEncode(bytes: Uint8Array): string;
export function base64UrlDecode(value: string): Uint8Array;
export function base45Encode(bytes: Uint8Array): string;
export function base45Decode(encoded: string, options?: { maxOutputBytes?: number }): Uint8Array;
export function rawPublicKeyB64ToSpkiPem(publicKeyB64: string): string;
export function spkiPemToRawPublicKeyB64(pem: string): string;
export function computeSpkiKeyFingerprintSha256(keyOrFingerprint: string): string;
export function splitQrTransport(framesOrTransport: string | string[]): string[];
export function parseQrFrame(rawFrame: string): QrFrameHeader;

export class QrFrameCollector {
    readonly expectedPrefix: QrPrefix | null;
    prefix: QrPrefix | null;
    total: number | null;
    msgId: string | null;
    constructor(options?: { expectedPrefix?: QrPrefix | null });
    reset(): void;
    addFrame(rawFrame: string): QrAddFrameResult;
    isComplete(): boolean;
    getMissingParts(): number[];
    getStatus(): QrCollectorStatus;
    assembleBytes(): DecodedQrBytesResult;
    assembleJson<T = unknown>(): DecodedQrJsonResult<T>;
}

export function encodeQrFrames(
    prefix: QrPrefix,
    payload: unknown,
    options?: { maxChunkChars?: number; compressionLevel?: number },
): string[];

export function decodeQrFrames<T = unknown>(
    framesOrTransport: string | string[],
    options?: { expectedPrefix?: QrPrefix | null },
): DecodedQrJsonResult<T>;

export function signHandoffPayload(
    payload: MaintenanceHandoffPayload,
    privateKey: KeyObject | string,
    options?: { includeHumanPayload?: boolean; keyIdLength?: number },
): MaintenanceHandoffEnvelope;

export function verifyHandoffEnvelope(
    envelope: MaintenanceHandoffEnvelope | unknown,
    options?: VerifyHandoffOptions,
): VerifiedHandoffResult;

export function parseHandoffJson(
    jsonInput: string | Uint8Array | MaintenanceHandoffEnvelope,
    options?: VerifyHandoffOptions,
): VerifiedHandoffResult;

export function decodeHandoffQrFrames(
    framesOrTransport: string | string[],
    options?: VerifyHandoffOptions,
): VerifiedQrHandoffResult;

export function normalizeServiceCategory(category: string): ServiceCategory;
export function buildServiceReceipt(input: ServiceReceiptInput): ServiceReceipt;

export function encodeServiceReceiptQrFrames(
    receipt: ServiceReceiptInput,
    options?: { maxChunkChars?: number; compressionLevel?: number },
): string[];

export function decodeServiceReceiptQrFrames(
    framesOrTransport: string | string[],
): DecodedServiceReceiptResult;
