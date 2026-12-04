#!/usr/bin/env python3
"""
OSCAR 4.1.1 Maintenance Handoff & Closed-Loop Service Receipt SDK (Python 3.10+)

Zero mandatory external dependencies for Base45, RFC 1950 zlib framing, SHA-256 integrity,
SPKI key fingerprinting, and Service Receipt generation/QR encoding.
Ed25519 signature verification uses the optional `cryptography` package (`pip install cryptography`),
failing closed by default unless the caller explicitly passes `verify_signature=False`.

Protocol specification:
  - Outbound QR framing:  OSCAR-MH:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>
  - Inbound QR framing:   OSCAR-SR:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>
  - Compression:          RFC 1950 zlib (compressed <= 32,768 B, decompressed <= 262,144 B)
  - Transport encoding:   RFC 9285 Base45 (100% QR Alphanumeric mode)
  - Schemas:              org.oscar.maintenance-handoff (v1) & org.oscar.service-receipt (v1)
"""

from __future__ import annotations

import argparse
import base64
import datetime as _dt
import hashlib
import hmac
import json
import re
import sys
import uuid
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable, Sequence

try:
    from cryptography.exceptions import InvalidSignature as _InvalidSignature
    from cryptography.hazmat.primitives import serialization as _serialization
    from cryptography.hazmat.primitives.asymmetric.ed25519 import (
        Ed25519PrivateKey as _Ed25519PrivateKey,
        Ed25519PublicKey as _Ed25519PublicKey,
    )

    HAS_CRYPTOGRAPHY = True
except ImportError:  # pragma: no cover - tested via mock/fallback path
    _InvalidSignature = Exception  # type: ignore[assignment,misc]
    _serialization = None  # type: ignore[assignment]
    _Ed25519PrivateKey = None  # type: ignore[assignment,misc]
    _Ed25519PublicKey = None  # type: ignore[assignment,misc]
    HAS_CRYPTOGRAPHY = False

HANDOFF_SCHEMA = "org.oscar.maintenance-handoff"
RECEIPT_SCHEMA = "org.oscar.service-receipt"
PROTOCOL_VERSION = 1
PAYLOAD_ENCODING = "utf8-json-base64url"

HANDOFF_QR_PREFIX = "OSCAR-MH:1:"
RECEIPT_QR_PREFIX = "OSCAR-SR:1:"

BASE45_ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:"
_BASE45_DECODE = {ch: idx for idx, ch in enumerate(BASE45_ALPHABET)}

MAX_QR_FRAMES = 32
MAX_QR_CHUNK_CHARS = 900
MAX_COMPRESSED_BYTES = 32768
MAX_DECOMPRESSED_BYTES = 262144

# RFC 8410 Ed25519 X.509 SubjectPublicKeyInfo (SPKI) 12-byte DER header
ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")

SERVICE_CATEGORIES = (
    "HARDWARE_REPLACE",
    "CALIBRATION",
    "CLEANING_ALIGNMENT",
    "NETWORK_FIX",
    "FIRMWARE_UPDATE",
    "OTHER",
)

_SERVICE_CATEGORY_ALIASES = {
    "HARDWARE_REPLACE": "HARDWARE_REPLACE",
    "HARDWARE": "HARDWARE_REPLACE",
    "REPAIR": "HARDWARE_REPLACE",
    "REPLACE": "HARDWARE_REPLACE",
    "REPLACEMENT": "HARDWARE_REPLACE",
    "PART_REPLACEMENT": "HARDWARE_REPLACE",
    "PARTS_REPLACEMENT": "HARDWARE_REPLACE",
    "PARTS_REPLACED": "HARDWARE_REPLACE",
    "PMT_REPLACEMENT": "HARDWARE_REPLACE",
    "DETECTOR_REPLACEMENT": "HARDWARE_REPLACE",
    "COMPONENT_REPLACE": "HARDWARE_REPLACE",
    "CALIBRATION": "CALIBRATION",
    "CAL": "CALIBRATION",
    "RECALIBRATION": "CALIBRATION",
    "GAIN_ALIGNMENT": "CALIBRATION",
    "DETECTOR_CALIBRATION": "CALIBRATION",
    "CLEANING_ALIGNMENT": "CLEANING_ALIGNMENT",
    "CLEANING": "CLEANING_ALIGNMENT",
    "ALIGNMENT": "CLEANING_ALIGNMENT",
    "OPTICS": "CLEANING_ALIGNMENT",
    "OPTICS_CLEANING": "CLEANING_ALIGNMENT",
    "SENSOR_ALIGNMENT": "CLEANING_ALIGNMENT",
    "CLEAN_AND_ALIGN": "CLEANING_ALIGNMENT",
    "NETWORK_FIX": "NETWORK_FIX",
    "NETWORK": "NETWORK_FIX",
    "NETWORKING": "NETWORK_FIX",
    "UPLINK": "NETWORK_FIX",
    "SWITCH": "NETWORK_FIX",
    "CABLING": "NETWORK_FIX",
    "SWITCH_FIX": "NETWORK_FIX",
    "COMMS_FIX": "NETWORK_FIX",
    "FIRMWARE_UPDATE": "FIRMWARE_UPDATE",
    "FIRMWARE": "FIRMWARE_UPDATE",
    "SOFTWARE": "FIRMWARE_UPDATE",
    "SOFTWARE_UPDATE": "FIRMWARE_UPDATE",
    "PATCH": "FIRMWARE_UPDATE",
    "CONFIG": "FIRMWARE_UPDATE",
    "CONFIG_UPDATE": "FIRMWARE_UPDATE",
    "OTHER": "OTHER",
    "GENERAL": "OTHER",
    "INSPECTION": "OTHER",
    "PARTS_ORDERED": "OTHER",
    "DEFERRED": "OTHER",
    "TRIAGE": "OTHER",
    "MONITORING": "OTHER",
}

RESOLUTION_ACTIONS = (
    "RESOLVE",
    "DEFER_FOR_MAINTENANCE",
    "SNOOZE_24H",
    "SNOOZE_7D",
    "SNOOZE_30D",
    "DISMISS_AT_BASELINE",
    "ANNOTATION_ONLY",
)
_RESOLUTION_ACTION_SET = frozenset(RESOLUTION_ACTIONS)

_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_HEX_KEY_ID_RE = re.compile(r"^[0-9a-f]{8,64}$")
_BASE64URL_RE = re.compile(r"^[A-Za-z0-9_-]+$")
_QR_FRAME_RE = re.compile(r"^(OSCAR-(?:MH|SR):1:)([1-9]\d*)/([1-9]\d*)/([0-9A-F]{8}):(.+)$", re.DOTALL)
_PEM_BLOCK_RE = re.compile(r"-----BEGIN PUBLIC KEY-----[\s\S]*?-----END PUBLIC KEY-----")


class OscarHandoffError(ValueError):
    """Raised when OSCAR Maintenance Handoff / Service Receipt framing or verification fails."""


class MissingCryptographyError(RuntimeError):
    """Raised when Ed25519 signature verification is requested without `cryptography` installed."""


@dataclass(frozen=True)
class QrFrameHeader:
    prefix: str
    part: int
    total: int
    msg_id: str
    chunk: str


def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def base64url_encode(data: bytes) -> str:
    """Encodes raw bytes as unpadded RFC 4648 base64url."""
    if not isinstance(data, (bytes, bytearray, memoryview)):
        raise TypeError("data must be bytes-like")
    return base64.urlsafe_b64encode(bytes(data)).rstrip(b"=").decode("ascii")


def base64url_decode(value: str) -> bytes:
    """Strictly decodes unpadded RFC 4648 base64url into raw bytes."""
    if not isinstance(value, str) or not value or len(value) % 4 == 1 or not _BASE64URL_RE.match(value):
        raise OscarHandoffError("Invalid unpadded RFC 4648 base64url string.")
    padded = value + ("=" * ((4 - len(value) % 4) % 4))
    raw = base64.urlsafe_b64decode(padded.encode("ascii"))
    if base64url_encode(raw) != value:
        raise OscarHandoffError("Non-canonical base64url encoding.")
    return raw


def base45_encode(data: bytes) -> str:
    """Encodes arbitrary bytes using RFC 9285 Base45 (100% QR Alphanumeric mode)."""
    if not isinstance(data, (bytes, bytearray, memoryview)):
        raise TypeError("data must be bytes-like")
    buf = bytes(data)
    out: list[str] = []
    n = len(buf)
    i = 0
    while i < n:
        if i + 1 < n:
            x = (buf[i] << 8) | buf[i + 1]
            c = x % 45
            d = (x // 45) % 45
            e = x // 2025
            out.append(BASE45_ALPHABET[c])
            out.append(BASE45_ALPHABET[d])
            out.append(BASE45_ALPHABET[e])
            i += 2
        else:
            x = buf[i]
            c = x % 45
            d = x // 45
            out.append(BASE45_ALPHABET[c])
            out.append(BASE45_ALPHABET[d])
            i += 1
    return "".join(out)


def base45_decode(encoded: str, *, max_output_bytes: int = MAX_COMPRESSED_BYTES) -> bytes:
    """
    Decodes an RFC 9285 Base45 string into bytes.
    Never strips spaces because ASCII space (0x20) is a valid Base45 alphabet symbol (index 36).
    """
    if not isinstance(encoded, str):
        raise TypeError("encoded must be a string")
    length = len(encoded)
    if length % 3 == 1:
        raise OscarHandoffError("Invalid Base45 length (length % 3 == 1).")
    expected_bytes = (length // 3) * 2 + (1 if length % 3 == 2 else 0)
    if expected_bytes > max_output_bytes:
        raise OscarHandoffError(
            f"Decoded Base45 payload ({expected_bytes} bytes) exceeds maximum allowed ({max_output_bytes} bytes)."
        )

    out = bytearray(expected_bytes)
    out_idx = 0
    i = 0
    while i < length:
        remaining = length - i
        v0 = _BASE45_DECODE.get(encoded[i], -1)
        v1 = _BASE45_DECODE.get(encoded[i + 1], -1)
        if v0 < 0 or v1 < 0:
            bad = i if v0 < 0 else i + 1
            raise OscarHandoffError(f"Invalid Base45 character at offset {bad}.")
        if remaining >= 3:
            v2 = _BASE45_DECODE.get(encoded[i + 2], -1)
            if v2 < 0:
                raise OscarHandoffError(f"Invalid Base45 character at offset {i + 2}.")
            val = v0 + v1 * 45 + v2 * 2025
            if val > 0xFFFF:
                raise OscarHandoffError(f"Base45 triplet overflows uint16 at offset {i}.")
            out[out_idx] = (val >> 8) & 0xFF
            out[out_idx + 1] = val & 0xFF
            out_idx += 2
            i += 3
        else:
            val = v0 + v1 * 45
            if val > 0xFF:
                raise OscarHandoffError(f"Base45 pair overflows uint8 at offset {i}.")
            out[out_idx] = val
            out_idx += 1
            i += 2
    return bytes(out)


def _raw_public_key_b64_to_spki_der(public_key_b64: str) -> bytes:
    raw = base64url_decode(public_key_b64)
    if len(raw) != 32:
        raise OscarHandoffError(f"Ed25519 raw public key must be exactly 32 bytes (got {len(raw)}).")
    return ED25519_SPKI_PREFIX + raw


def raw_public_key_b64_to_spki_pem(public_key_b64: str) -> str:
    """Converts a 32-byte raw Ed25519 public key (unpadded base64url) to X.509 SPKI PEM."""
    spki_der = _raw_public_key_b64_to_spki_der(public_key_b64)
    b64 = base64.b64encode(spki_der).decode("ascii")
    lines = [b64[i : i + 64] for i in range(0, len(b64), 64)]
    return "-----BEGIN PUBLIC KEY-----\n" + "\n".join(lines) + "\n-----END PUBLIC KEY-----\n"


def spki_pem_to_raw_public_key_b64(pem: str) -> str:
    """Extracts the 32-byte raw Ed25519 public key (unpadded base64url) from an X.509 SPKI PEM."""
    if not isinstance(pem, str) or "-----BEGIN PUBLIC KEY-----" not in pem:
        raise OscarHandoffError("Expected an X.509 SPKI PEM public key (-----BEGIN PUBLIC KEY-----).")
    blocks = _PEM_BLOCK_RE.findall(pem)
    if len(blocks) != 1:
        raise OscarHandoffError(f"Expected exactly one SPKI PEM block (found {len(blocks)}).")
    body = re.sub(r"-----BEGIN PUBLIC KEY-----|-----END PUBLIC KEY-----|\s+", "", blocks[0])
    der = base64.b64decode(body.encode("ascii"), validate=True)
    if len(der) != 44 or der[:12] != ED25519_SPKI_PREFIX:
        raise OscarHandoffError("SPKI PEM is not a valid 44-byte Ed25519 X.509 SubjectPublicKeyInfo key.")
    return base64url_encode(der[12:])


def compute_spki_key_fingerprint_sha256(key_or_fingerprint: str) -> str:
    """
    Computes the lowercase 64-hex SHA-256 fingerprint of the 44-byte Ed25519 X.509 SPKI DER.
    Accepts an X.509 SPKI PEM, a 43-char raw base64url public key, or an existing 64-hex fingerprint.
    """
    if not isinstance(key_or_fingerprint, str) or not key_or_fingerprint.strip():
        raise OscarHandoffError("Trusted public key or fingerprint must be a non-empty string.")
    trimmed = key_or_fingerprint.strip()
    if "-----BEGIN PUBLIC KEY-----" in trimmed:
        raw_b64 = spki_pem_to_raw_public_key_b64(trimmed)
        return _sha256_hex(_raw_public_key_b64_to_spki_der(raw_b64))
    if re.fullmatch(r"[0-9a-fA-F]{64}", trimmed):
        return trimmed.lower()
    return _sha256_hex(_raw_public_key_b64_to_spki_der(trimmed))


def _normalize_trusted_key_fingerprints(trusted_public_keys: str | Sequence[str]) -> list[str]:
    entries = [trusted_public_keys] if isinstance(trusted_public_keys, str) else list(trusted_public_keys)
    if not entries:
        raise OscarHandoffError("trusted_public_keys was supplied but is empty; failing closed.")
    fingerprints: list[str] = []
    for entry in entries:
        if not isinstance(entry, str) or not entry.strip():
            raise OscarHandoffError("Every trusted_public_keys entry must be a non-empty string.")
        trimmed = entry.strip()
        if "-----BEGIN PUBLIC KEY-----" in trimmed:
            blocks = _PEM_BLOCK_RE.findall(trimmed)
            if not blocks:
                raise OscarHandoffError("Malformed SPKI PEM block in trusted_public_keys.")
            for block in blocks:
                fingerprints.append(compute_spki_key_fingerprint_sha256(block))
        else:
            fingerprints.append(compute_spki_key_fingerprint_sha256(trimmed))
    return fingerprints


def split_qr_transport(frames_or_transport: str | Sequence[str]) -> list[str]:
    """Splits a multi-line QR transport string into frames without trimming valid Base45 spaces."""
    if isinstance(frames_or_transport, str):
        return [line for line in frames_or_transport.splitlines() if line]
    if isinstance(frames_or_transport, (list, tuple)):
        out: list[str] = []
        for item in frames_or_transport:
            if not isinstance(item, str):
                raise TypeError("Every QR frame must be a string.")
            cleaned = item.replace("\r", "").replace("\n", "")
            if cleaned:
                out.append(cleaned)
        return out
    raise TypeError("QR input must be a string or a sequence of frame strings.")


def parse_qr_frame(raw_frame: str) -> QrFrameHeader:
    """Parses and validates a single OSCAR-MH:1: or OSCAR-SR:1: QR frame without trimming spaces."""
    if not isinstance(raw_frame, str):
        raise TypeError("QR frame must be a string.")
    cleaned = raw_frame.replace("\r", "").replace("\n", "")
    match = _QR_FRAME_RE.match(cleaned)
    if not match:
        raise OscarHandoffError(
            "Invalid OSCAR QR frame format. Expected OSCAR-MH:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK> or OSCAR-SR:1:..."
        )
    prefix, part_s, total_s, msg_id, chunk = match.groups()
    part = int(part_s)
    total = int(total_s)
    if total < 1 or total > MAX_QR_FRAMES:
        raise OscarHandoffError(f"Invalid QR frame total {total} (must be 1..{MAX_QR_FRAMES}).")
    if part < 1 or part > total:
        raise OscarHandoffError(f"Invalid QR frame part {part}/{total}.")
    if not (1 <= len(chunk) <= MAX_QR_CHUNK_CHARS):
        raise OscarHandoffError(
            f"QR Base45 chunk length {len(chunk)} exceeds allowed 1..{MAX_QR_CHUNK_CHARS} characters."
        )
    for idx, ch in enumerate(chunk):
        if ch not in _BASE45_DECODE:
            raise OscarHandoffError(f"QR Base45 chunk contains non-Base45 character at offset {idx}.")
    return QrFrameHeader(prefix=prefix, part=part, total=total, msg_id=msg_id, chunk=chunk)


def _safe_inflate_zlib(compressed: bytes) -> bytes:
    if not compressed:
        raise OscarHandoffError("Compressed QR payload is empty.")
    if len(compressed) > MAX_COMPRESSED_BYTES:
        raise OscarHandoffError(
            f"Compressed QR payload ({len(compressed)} bytes) exceeds {MAX_COMPRESSED_BYTES} byte limit."
        )
    try:
        decomp = zlib.decompressobj()
        out = decomp.decompress(compressed, MAX_DECOMPRESSED_BYTES + 1)
        if len(out) > MAX_DECOMPRESSED_BYTES or decomp.unconsumed_tail:
            raise OscarHandoffError(
                f"Decompressed QR payload exceeds {MAX_DECOMPRESSED_BYTES} byte zip-bomb limit."
            )
        remaining = MAX_DECOMPRESSED_BYTES + 1 - len(out)
        flushed = decomp.flush(remaining)
        if len(out) + len(flushed) > MAX_DECOMPRESSED_BYTES:
            raise OscarHandoffError(
                f"Decompressed QR payload exceeds {MAX_DECOMPRESSED_BYTES} byte zip-bomb limit."
            )
        if not decomp.eof:
            raise OscarHandoffError("Truncated RFC 1950 zlib stream in QR payload.")
        if decomp.unused_data:
            raise OscarHandoffError("Unexpected trailing data after RFC 1950 zlib stream.")
        return out + flushed
    except OscarHandoffError:
        raise
    except zlib.error as exc:
        raise OscarHandoffError(f"Failed to zlib-decompress QR payload: {exc}") from exc


class QrFrameCollector:
    """
    Stateful multi-frame QR collector supporting out-of-order scans, duplicate idempotency,
    conflict rejection, SHA-256 MSG_ID verification, and streaming zip-bomb bounds.
    """

    def __init__(self, *, expected_prefix: str | None = None) -> None:
        if expected_prefix is not None and expected_prefix not in (HANDOFF_QR_PREFIX, RECEIPT_QR_PREFIX):
            raise OscarHandoffError(f"Unsupported expected_prefix: {expected_prefix}")
        self.expected_prefix = expected_prefix
        self.reset()

    def reset(self) -> None:
        self.prefix: str | None = self.expected_prefix
        self.total: int | None = None
        self.msg_id: str | None = None
        self.parts: dict[int, str] = {}

    def add_frame(self, raw_frame: str) -> dict[str, Any]:
        parsed = parse_qr_frame(raw_frame)
        if self.expected_prefix and parsed.prefix != self.expected_prefix:
            raise OscarHandoffError(
                f"Unexpected QR frame prefix {parsed.prefix}; expected {self.expected_prefix}."
            )
        if self.total is None:
            self.prefix = parsed.prefix
            self.total = parsed.total
            self.msg_id = parsed.msg_id
        else:
            if parsed.prefix != self.prefix:
                raise OscarHandoffError(f"Mixed QR frame prefixes: expected {self.prefix}, got {parsed.prefix}.")
            if parsed.msg_id != self.msg_id:
                raise OscarHandoffError(f"QR MSG_ID mismatch: expected {self.msg_id}, got {parsed.msg_id}.")
            if parsed.total != self.total:
                raise OscarHandoffError(f"QR frame total mismatch: expected {self.total}, got {parsed.total}.")

        duplicate = False
        if parsed.part in self.parts:
            if self.parts[parsed.part] != parsed.chunk:
                raise OscarHandoffError(f"Conflicting Base45 payload for QR frame {parsed.part}/{parsed.total}.")
            duplicate = True
        else:
            self.parts[parsed.part] = parsed.chunk

        status = self.get_status()
        status["part"] = parsed.part
        status["duplicate"] = duplicate
        return status

    def is_complete(self) -> bool:
        return self.total is not None and len(self.parts) == self.total

    def get_missing_parts(self) -> list[int]:
        if self.total is None:
            return []
        return [i for i in range(1, self.total + 1) if i not in self.parts]

    def get_status(self) -> dict[str, Any]:
        return {
            "prefix": self.prefix,
            "msg_id": self.msg_id,
            "total": self.total,
            "received_count": len(self.parts),
            "missing_parts": self.get_missing_parts(),
            "complete": self.is_complete(),
        }

    def assemble_bytes(self) -> dict[str, Any]:
        if not self.is_complete() or self.total is None or self.msg_id is None or self.prefix is None:
            missing = self.get_missing_parts()
            if self.total is None:
                raise OscarHandoffError("No QR frames have been collected.")
            raise OscarHandoffError(
                f"Incomplete QR sequence ({len(self.parts)}/{self.total}); missing parts: {missing}."
            )
        combined = "".join(self.parts[i] for i in range(1, self.total + 1))
        compressed = base45_decode(combined, max_output_bytes=MAX_COMPRESSED_BYTES)
        computed_msg_id = _sha256_hex(compressed)[:8].upper()
        if not hmac.compare_digest(computed_msg_id, self.msg_id):
            raise OscarHandoffError(
                f"QR MSG_ID checksum mismatch: expected {self.msg_id}, computed {computed_msg_id}."
            )
        decompressed = _safe_inflate_zlib(compressed)
        return {
            "prefix": self.prefix,
            "msg_id": self.msg_id,
            "frame_count": self.total,
            "compressed_bytes": len(compressed),
            "decompressed_bytes": len(decompressed),
            "bytes": decompressed,
        }

    def assemble_json(self) -> dict[str, Any]:
        assembled = self.assemble_bytes()
        try:
            text = assembled["bytes"].decode("utf-8", errors="strict")
            parsed = json.loads(text)
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise OscarHandoffError(f"Decompressed QR payload is not valid UTF-8 JSON: {exc}") from exc
        return {
            "prefix": assembled["prefix"],
            "msg_id": assembled["msg_id"],
            "frame_count": assembled["frame_count"],
            "compressed_bytes": assembled["compressed_bytes"],
            "decompressed_bytes": assembled["decompressed_bytes"],
            "json": parsed,
        }


def encode_qr_frames(
    prefix: str,
    payload: Any,
    *,
    max_chunk_chars: int = MAX_QR_CHUNK_CHARS,
    compression_level: int = 9,
) -> list[str]:
    """Encodes a JSON value or UTF-8 bytes into 1..32 OSCAR QR Alphanumeric frames."""
    if prefix not in (HANDOFF_QR_PREFIX, RECEIPT_QR_PREFIX):
        raise OscarHandoffError(f"Unsupported QR prefix: {prefix}")
    if not isinstance(max_chunk_chars, int) or not (1 <= max_chunk_chars <= MAX_QR_CHUNK_CHARS):
        raise OscarHandoffError(f"max_chunk_chars must be an int between 1 and {MAX_QR_CHUNK_CHARS}.")

    if isinstance(payload, (bytes, bytearray, memoryview)):
        utf8_bytes = bytes(payload)
    elif isinstance(payload, str):
        utf8_bytes = payload.encode("utf-8")
    else:
        utf8_bytes = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")

    if len(utf8_bytes) > MAX_DECOMPRESSED_BYTES:
        raise OscarHandoffError(
            f"Payload size ({len(utf8_bytes)} bytes) exceeds {MAX_DECOMPRESSED_BYTES} byte limit."
        )

    compressed = zlib.compress(utf8_bytes, level=compression_level)
    if len(compressed) > MAX_COMPRESSED_BYTES:
        raise OscarHandoffError(
            f"Compressed QR payload ({len(compressed)} bytes) exceeds {MAX_COMPRESSED_BYTES} byte limit."
        )

    msg_id = _sha256_hex(compressed)[:8].upper()
    b45 = base45_encode(compressed)
    total = max(1, (len(b45) + max_chunk_chars - 1) // max_chunk_chars)
    if total > MAX_QR_FRAMES:
        raise OscarHandoffError(f"Payload requires {total} QR frames, exceeding maximum of {MAX_QR_FRAMES}.")

    frames: list[str] = []
    for idx in range(total):
        chunk = b45[idx * max_chunk_chars : (idx + 1) * max_chunk_chars]
        frames.append(f"{prefix}{idx + 1}/{total}/{msg_id}:{chunk}")
    return frames


def decode_qr_frames(
    frames_or_transport: str | Sequence[str],
    *,
    expected_prefix: str | None = None,
) -> dict[str, Any]:
    """Decodes 1..32 QR frames (in any order) into parsed JSON + transport metadata."""
    frames = split_qr_transport(frames_or_transport)
    if not frames:
        raise OscarHandoffError("No QR frames supplied.")
    collector = QrFrameCollector(expected_prefix=expected_prefix)
    for frame in frames:
        collector.add_frame(frame)
    return collector.assemble_json()


def sign_handoff_payload(
    payload: dict[str, Any],
    private_key: Any,
    *,
    include_human_payload: bool = False,
    key_id_length: int = 16,
) -> dict[str, Any]:
    """Signs a Maintenance Handoff payload using an Ed25519 private key (requires `cryptography`)."""
    if not HAS_CRYPTOGRAPHY or _Ed25519PrivateKey is None or _serialization is None:
        raise MissingCryptographyError(
            "Signing requires the optional `cryptography` package (`pip install cryptography`)."
        )
    if not isinstance(payload, dict):
        raise TypeError("payload must be a dict")
    if payload.get("schema") != HANDOFF_SCHEMA or payload.get("version") != PROTOCOL_VERSION:
        raise OscarHandoffError(f"Payload must declare schema='{HANDOFF_SCHEMA}' and version={PROTOCOL_VERSION}.")

    if isinstance(private_key, (str, bytes)):
        pem_bytes = private_key.encode("utf-8") if isinstance(private_key, str) else private_key
        priv = _serialization.load_pem_private_key(pem_bytes, password=None)
    else:
        priv = private_key

    if not isinstance(priv, _Ed25519PrivateKey):
        raise OscarHandoffError("private_key must be an Ed25519PrivateKey.")

    pub = priv.public_key()
    raw_pub = pub.public_bytes(
        encoding=_serialization.Encoding.Raw,
        format=_serialization.PublicFormat.Raw,
    )
    spki_der = ED25519_SPKI_PREFIX + raw_pub
    key_fingerprint = _sha256_hex(spki_der)
    key_id = key_fingerprint[:key_id_length]

    payload_bytes = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    signature_bytes = priv.sign(payload_bytes)

    envelope: dict[str, Any] = {
        "schema": HANDOFF_SCHEMA,
        "version": PROTOCOL_VERSION,
        "payloadEncoding": PAYLOAD_ENCODING,
        "payloadB64": base64url_encode(payload_bytes),
        "payloadSha256": _sha256_hex(payload_bytes),
        "signature": {
            "algorithm": "Ed25519",
            "keyId": key_id,
            "keyFingerprintSha256": key_fingerprint,
            "publicKeyB64": base64url_encode(raw_pub),
            "signatureB64": base64url_encode(signature_bytes),
        },
    }
    if include_human_payload:
        envelope["payload"] = json.loads(payload_bytes.decode("utf-8"))
    return envelope


def verify_handoff_envelope(
    envelope: dict[str, Any],
    *,
    trusted_public_keys: str | Sequence[str] | None = None,
    verify_signature: bool = True,
) -> dict[str, Any]:
    """
    Verifies an `org.oscar.maintenance-handoff` v1 Ed25519 envelope.
    Always verifies and parses `payloadB64` as the sole authenticated payload (ignoring any `payload` mirror).
    """
    if not isinstance(envelope, dict):
        raise OscarHandoffError("Handoff envelope must be a JSON object.")
    if envelope.get("schema") != HANDOFF_SCHEMA:
        raise OscarHandoffError(f"Unexpected envelope schema '{envelope.get('schema')}' (expected '{HANDOFF_SCHEMA}').")
    if envelope.get("version") != PROTOCOL_VERSION:
        raise OscarHandoffError(f"Unsupported envelope version {envelope.get('version')} (expected {PROTOCOL_VERSION}).")
    if envelope.get("payloadEncoding") != PAYLOAD_ENCODING:
        raise OscarHandoffError(
            f"Unsupported payloadEncoding '{envelope.get('payloadEncoding')}' (expected '{PAYLOAD_ENCODING}')."
        )

    payload_sha256 = envelope.get("payloadSha256")
    if not isinstance(payload_sha256, str) or not _HEX64_RE.match(payload_sha256):
        raise OscarHandoffError("Envelope payloadSha256 must be a 64-character lowercase hex digest.")

    sig = envelope.get("signature")
    if not isinstance(sig, dict):
        raise OscarHandoffError("Envelope signature object is required.")
    if sig.get("algorithm") != "Ed25519":
        raise OscarHandoffError(f"Unsupported signature algorithm '{sig.get('algorithm')}' (expected 'Ed25519').")

    key_fingerprint = sig.get("keyFingerprintSha256")
    key_id = sig.get("keyId")
    public_key_b64 = sig.get("publicKeyB64")
    signature_b64 = sig.get("signatureB64")

    if not isinstance(key_fingerprint, str) or not _HEX64_RE.match(key_fingerprint):
        raise OscarHandoffError("signature.keyFingerprintSha256 must be a 64-character lowercase hex digest.")
    if not isinstance(key_id, str) or not _HEX_KEY_ID_RE.match(key_id):
        raise OscarHandoffError("signature.keyId must be an 8..64 character lowercase hex prefix.")
    if not isinstance(public_key_b64, str) or not isinstance(signature_b64, str):
        raise OscarHandoffError("signature.publicKeyB64 and signature.signatureB64 must be strings.")

    # Step 1: Decode exact signed payload bytes
    payload_bytes = base64url_decode(envelope.get("payloadB64", ""))
    if len(payload_bytes) > MAX_DECOMPRESSED_BYTES:
        raise OscarHandoffError(
            f"Decoded payloadB64 ({len(payload_bytes)} bytes) exceeds {MAX_DECOMPRESSED_BYTES} byte limit."
        )

    # Step 2: Constant-time SHA-256 payload digest check
    computed_payload_sha256 = _sha256_hex(payload_bytes)
    if not hmac.compare_digest(computed_payload_sha256, payload_sha256):
        raise OscarHandoffError("Payload SHA-256 digest mismatch (payloadB64 has been modified or corrupted).")

    # Step 3: Reconstruct 44-byte Ed25519 SPKI DER & verify fingerprint + keyId prefix
    spki_der = _raw_public_key_b64_to_spki_der(public_key_b64)
    raw_public_key = spki_der[12:]
    computed_fingerprint = _sha256_hex(spki_der)
    if not hmac.compare_digest(computed_fingerprint, key_fingerprint):
        raise OscarHandoffError("Ed25519 public key SPKI SHA-256 fingerprint mismatch.")
    if not computed_fingerprint.startswith(key_id):
        raise OscarHandoffError(f"signature.keyId ({key_id}) is not a prefix of keyFingerprintSha256.")

    # Step 4: Enforce caller-supplied pinned site public key(s) if provided
    pinned_key_matched = False
    if trusted_public_keys is not None:
        trusted_fps = _normalize_trusted_key_fingerprints(trusted_public_keys)
        pinned_key_matched = any(hmac.compare_digest(fp, computed_fingerprint) for fp in trusted_fps)
        if not pinned_key_matched:
            raise OscarHandoffError(
                f"Untrusted signing key: envelope keyFingerprintSha256 ({computed_fingerprint}) "
                "does not match any pinned site key."
            )

    # Step 5: Ed25519 cryptographic signature verification
    signature_bytes = base64url_decode(signature_b64)
    if len(signature_bytes) != 64:
        raise OscarHandoffError(f"Ed25519 signature must be exactly 64 bytes (got {len(signature_bytes)}).")

    signature_verified = False
    if verify_signature:
        if not HAS_CRYPTOGRAPHY or _Ed25519PublicKey is None:
            raise MissingCryptographyError(
                "Ed25519 cryptographic verification requires the optional `cryptography` package "
                "(`pip install cryptography`). Pass verify_signature=False only for explicit unverified inspection."
            )
        pub_key = _Ed25519PublicKey.from_public_bytes(raw_public_key)
        try:
            pub_key.verify(signature_bytes, payload_bytes)
        except _InvalidSignature as exc:
            raise OscarHandoffError("Ed25519 signature verification failed.") from exc
        signature_verified = True

    # Step 6: Strict UTF-8 decode & inner payload schema validation
    try:
        payload_text = payload_bytes.decode("utf-8", errors="strict")
        payload = json.loads(payload_text)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise OscarHandoffError(f"Verified payloadBytes is not valid UTF-8 JSON: {exc}") from exc

    if not isinstance(payload, dict):
        raise OscarHandoffError("Verified handoff payload must be a JSON object.")
    if payload.get("schema") != HANDOFF_SCHEMA or payload.get("version") != PROTOCOL_VERSION:
        raise OscarHandoffError(
            f"Inner payload schema/version mismatch: got {payload.get('schema')} v{payload.get('version')}, "
            f"expected {HANDOFF_SCHEMA} v{PROTOCOL_VERSION}."
        )
    if not isinstance(payload.get("issues"), list):
        raise OscarHandoffError("Verified handoff payload is missing required issues[] list.")

    return {
        "valid": signature_verified,
        "signature_verified": signature_verified,
        "pinned_key_matched": pinned_key_matched,
        "key_id": key_id,
        "key_fingerprint_sha256": computed_fingerprint,
        "public_key_b64": public_key_b64,
        "public_key_pem": raw_public_key_b64_to_spki_pem(public_key_b64),
        "payload_sha256": computed_payload_sha256,
        "sandbox_mode": bool(payload.get("sandboxMode", False)),
        "payload": payload,
    }


def parse_handoff_json(
    json_input: str | bytes | dict[str, Any],
    *,
    trusted_public_keys: str | Sequence[str] | None = None,
    verify_signature: bool = True,
) -> dict[str, Any]:
    """Parses JSON text/bytes/dict and verifies the Maintenance Handoff envelope."""
    if isinstance(json_input, bytes):
        envelope = json.loads(json_input.decode("utf-8", errors="strict"))
    elif isinstance(json_input, str):
        envelope = json.loads(json_input)
    elif isinstance(json_input, dict):
        envelope = json_input
    else:
        raise TypeError("parse_handoff_json expects str, bytes, or dict.")
    return verify_handoff_envelope(
        envelope,
        trusted_public_keys=trusted_public_keys,
        verify_signature=verify_signature,
    )


def decode_handoff_qr_frames(
    frames_or_transport: str | Sequence[str],
    *,
    trusted_public_keys: str | Sequence[str] | None = None,
    verify_signature: bool = True,
) -> dict[str, Any]:
    """Decodes 1..32 outbound `OSCAR-MH:1:` QR frames (any order) and verifies the handoff envelope."""
    decoded = decode_qr_frames(frames_or_transport, expected_prefix=HANDOFF_QR_PREFIX)
    verified = verify_handoff_envelope(
        decoded["json"],
        trusted_public_keys=trusted_public_keys,
        verify_signature=verify_signature,
    )
    verified["transport"] = {
        "prefix": decoded["prefix"],
        "msg_id": decoded["msg_id"],
        "frame_count": decoded["frame_count"],
        "compressed_bytes": decoded["compressed_bytes"],
        "decompressed_bytes": decoded["decompressed_bytes"],
    }
    return verified


def normalize_service_category(category: str) -> str:
    """Normalizes a canonical or friendly alias serviceCategory to one of OSCAR's 6 canonical values."""
    if not isinstance(category, str) or not category.strip():
        raise OscarHandoffError("serviceCategory is required.")
    key = re.sub(r"[\s/-]+", "_", category.strip().upper())
    canonical = _SERVICE_CATEGORY_ALIASES.get(key)
    if canonical is None:
        raise OscarHandoffError(
            f"Unknown serviceCategory '{category}'. Allowed canonical values: {', '.join(SERVICE_CATEGORIES)}."
        )
    return canonical


def _validate_receipt_entry(entry: dict[str, Any], index: int) -> dict[str, Any]:
    if not isinstance(entry, dict):
        raise OscarHandoffError(f"entries[{index}] must be an object.")
    raw_action = entry.get("resolutionAction")
    action = raw_action.strip().upper() if isinstance(raw_action, str) else ""
    if action not in _RESOLUTION_ACTION_SET:
        raise OscarHandoffError(
            f"entries[{index}].resolutionAction '{raw_action}' is invalid. "
            f"Allowed: {', '.join(RESOLUTION_ACTIONS)}."
        )

    category = normalize_service_category(entry.get("serviceCategory", ""))
    work = entry.get("workPerformed")
    work_clean = work.strip() if isinstance(work, str) else ""
    if not work_clean:
        raise OscarHandoffError(f"entries[{index}].workPerformed must be a non-empty string.")

    def _opt_str(field: str) -> str | None:
        val = entry.get(field)
        if isinstance(val, str) and val.strip():
            return val.strip()
        return None

    indicator_id = _opt_str("indicatorId")
    target_uid = _opt_str("targetUid")
    target_label = _opt_str("targetLabel")
    dtc_code = _opt_str("dtcCode")
    external_ticket_id = _opt_str("externalTicketId")
    service_timestamp = _opt_str("serviceTimestamp")

    has_target = bool(target_uid or target_label)
    valid_lookup = bool(
        indicator_id
        or (has_target and dtc_code)
        or (action == "ANNOTATION_ONLY" and has_target)
    )
    if not valid_lookup:
        raise OscarHandoffError(
            f"entries[{index}] must include indicatorId OR (targetUid/targetLabel + dtcCode) "
            "(or targetUid/targetLabel for ANNOTATION_ONLY)."
        )

    normalized: dict[str, Any] = {}
    if indicator_id is not None:
        normalized["indicatorId"] = indicator_id
    if target_uid is not None:
        normalized["targetUid"] = target_uid
    if target_label is not None:
        normalized["targetLabel"] = target_label
    if dtc_code is not None:
        normalized["dtcCode"] = dtc_code
    if external_ticket_id is not None:
        normalized["externalTicketId"] = external_ticket_id
    normalized["serviceCategory"] = category
    normalized["workPerformed"] = work_clean

    parts = entry.get("partsReplaced")
    if parts is not None:
        if not isinstance(parts, list):
            raise OscarHandoffError(f"entries[{index}].partsReplaced must be a list of strings.")
        cleaned_parts = [p.strip() for p in parts if isinstance(p, str) and p.strip()]
        if cleaned_parts:
            normalized["partsReplaced"] = cleaned_parts

    normalized["resolutionAction"] = action
    if service_timestamp is not None:
        normalized["serviceTimestamp"] = service_timestamp
    return normalized


def build_service_receipt(
    *,
    source_system: str,
    entries: Sequence[dict[str, Any]],
    receipt_id: str | None = None,
    handoff_id: str | None = None,
    completed_at: str | None = ...,  # type: ignore[assignment]
    technician: str | None = None,
) -> dict[str, Any]:
    """Builds and validates a canonical `org.oscar.service-receipt` v1 payload."""
    if not isinstance(source_system, str) or not source_system.strip():
        raise OscarHandoffError("source_system must be a non-empty string.")
    if not isinstance(entries, (list, tuple)) or len(entries) == 0:
        raise OscarHandoffError("entries must be a non-empty list.")

    rid = receipt_id.strip() if isinstance(receipt_id, str) and receipt_id.strip() else f"rcpt-{uuid.uuid4()}"
    receipt: dict[str, Any] = {
        "schema": RECEIPT_SCHEMA,
        "version": PROTOCOL_VERSION,
        "receiptId": rid,
        "sourceSystem": source_system.strip(),
    }
    if isinstance(handoff_id, str) and handoff_id.strip():
        receipt["handoffId"] = handoff_id.strip()
    if completed_at is ...:
        receipt["completedAt"] = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    elif isinstance(completed_at, str) and completed_at.strip():
        receipt["completedAt"] = completed_at.strip()
    if isinstance(technician, str) and technician.strip():
        receipt["technician"] = technician.strip()
    receipt["entries"] = [_validate_receipt_entry(item, idx) for idx, item in enumerate(entries)]
    return receipt


def validate_service_receipt(receipt: dict[str, Any]) -> dict[str, Any]:
    """Validates an existing `org.oscar.service-receipt` v1 dict and returns normalized form."""
    if not isinstance(receipt, dict):
        raise OscarHandoffError("Service receipt must be a JSON object.")
    if receipt.get("schema") != RECEIPT_SCHEMA or receipt.get("version") != PROTOCOL_VERSION:
        raise OscarHandoffError(
            f"Service receipt schema/version mismatch: got {receipt.get('schema')} v{receipt.get('version')}, "
            f"expected {RECEIPT_SCHEMA} v{PROTOCOL_VERSION}."
        )
    rid = receipt.get("receiptId")
    if not isinstance(rid, str) or not rid.strip():
        raise OscarHandoffError("Service receipt is missing required receiptId.")
    return build_service_receipt(
        receipt_id=rid,
        source_system=receipt.get("sourceSystem", ""),
        handoff_id=receipt.get("handoffId"),
        completed_at=receipt.get("completedAt"),
        technician=receipt.get("technician"),
        entries=receipt.get("entries", []),
    )


def encode_service_receipt_qr_frames(
    receipt: dict[str, Any],
    *,
    max_chunk_chars: int = MAX_QR_CHUNK_CHARS,
    compression_level: int = 9,
) -> list[str]:
    """Validates a service receipt and encodes it into 1..32 inbound `OSCAR-SR:1:` QR frames."""
    validated = validate_service_receipt(receipt)
    return encode_qr_frames(
        RECEIPT_QR_PREFIX,
        validated,
        max_chunk_chars=max_chunk_chars,
        compression_level=compression_level,
    )


def decode_service_receipt_qr_frames(frames_or_transport: str | Sequence[str]) -> dict[str, Any]:
    """Decodes 1..32 inbound `OSCAR-SR:1:` QR frames (any order) and validates the service receipt."""
    decoded = decode_qr_frames(frames_or_transport, expected_prefix=RECEIPT_QR_PREFIX)
    receipt = validate_service_receipt(decoded["json"])
    return {
        "receipt": receipt,
        "transport": {
            "prefix": decoded["prefix"],
            "msg_id": decoded["msg_id"],
            "frame_count": decoded["frame_count"],
            "compressed_bytes": decoded["compressed_bytes"],
            "decompressed_bytes": decoded["decompressed_bytes"],
        },
    }


def _load_pins(pin_args: Iterable[str] | None) -> list[str] | None:
    if not pin_args:
        return None
    pins: list[str] = []
    for item in pin_args:
        path = Path(item)
        if path.is_file():
            pins.append(path.read_text(encoding="utf-8"))
        else:
            pins.append(item)
    return pins


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="oscar_handoff_receiver.py",
        description="OSCAR 4.1.1 Maintenance Handoff verifier and Service Receipt QR encoder.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_vjson = sub.add_parser("verify-json", help="Verify a signed .oscar-handoff.json file.")
    p_vjson.add_argument("file", help="Path to signed handoff JSON file ('-' for stdin).")
    p_vjson.add_argument("--pin", action="append", help="Pinned site public key PEM file, base64url key, or SHA-256 fingerprint.")
    p_vjson.add_argument("--unsafe-skip-signature", action="store_true", help="Skip Ed25519 signature check (inspection only).")

    p_vqr = sub.add_parser("verify-qr", help="Decode and verify OSCAR-MH:1: QR frames from a text or JSON file.")
    p_vqr.add_argument("file", help="Path to newline-delimited QR frames or JSON array file ('-' for stdin).")
    p_vqr.add_argument("--pin", action="append", help="Pinned site public key PEM file, base64url key, or SHA-256 fingerprint.")
    p_vqr.add_argument("--unsafe-skip-signature", action="store_true", help="Skip Ed25519 signature check (inspection only).")

    p_build = sub.add_parser("build-receipt", help="Build a validated org.oscar.service-receipt JSON file.")
    p_build.add_argument("--source-system", required=True, help="External NMT system identifier.")
    p_build.add_argument("--receipt-id", help="Optional idempotency receiptId (defaults to rcpt-<uuid>).")
    p_build.add_argument("--handoff-id", help="Optional originating handoffId.")
    p_build.add_argument("--completed-at", help="Optional UTC ISO-8601 timestamp.")
    p_build.add_argument("--technician", help="Optional technician name or badge ID.")
    p_build.add_argument("--entry", action="append", required=True, help="JSON object for one receipt entry (repeatable).")
    p_build.add_argument("--out", help="Write receipt JSON to file instead of stdout.")

    p_enc = sub.add_parser("encode-receipt-qr", help="Encode a service receipt JSON file into OSCAR-SR:1: QR frames.")
    p_enc.add_argument("file", help="Path to service receipt JSON file ('-' for stdin).")
    p_enc.add_argument("--max-chunk-chars", type=int, default=MAX_QR_CHUNK_CHARS, help="Max Base45 chars per QR frame (1..900).")
    p_enc.add_argument("--out", help="Write newline-delimited QR frames to file instead of stdout.")

    args = parser.parse_args(argv)

    try:
        if args.command == "verify-json":
            raw = sys.stdin.read() if args.file == "-" else Path(args.file).read_text(encoding="utf-8")
            result = parse_handoff_json(
                raw,
                trusted_public_keys=_load_pins(args.pin),
                verify_signature=not args.unsafe_skip_signature,
            )
            print(json.dumps(result, indent=2))
            return 0

        if args.command == "verify-qr":
            raw = sys.stdin.read() if args.file == "-" else Path(args.file).read_text(encoding="utf-8")
            stripped = raw.lstrip()
            frames: str | list[str]
            if stripped.startswith("[") or stripped.startswith("{"):
                parsed = json.loads(raw)
                frames = parsed["qrFrames"] if isinstance(parsed, dict) and "qrFrames" in parsed else parsed
            else:
                frames = raw
            result = decode_handoff_qr_frames(
                frames,
                trusted_public_keys=_load_pins(args.pin),
                verify_signature=not args.unsafe_skip_signature,
            )
            print(json.dumps(result, indent=2))
            return 0

        if args.command == "build-receipt":
            entries = [json.loads(item) for item in args.entry]
            kwargs: dict[str, Any] = {
                "source_system": args.source_system,
                "entries": entries,
                "receipt_id": args.receipt_id,
                "handoff_id": args.handoff_id,
                "technician": args.technician,
            }
            if args.completed_at is not None:
                kwargs["completed_at"] = args.completed_at
            receipt = build_service_receipt(**kwargs)
            output = json.dumps(receipt, indent=2) + "\n"
            if args.out:
                Path(args.out).write_text(output, encoding="utf-8")
            else:
                sys.stdout.write(output)
            return 0

        if args.command == "encode-receipt-qr":
            raw = sys.stdin.read() if args.file == "-" else Path(args.file).read_text(encoding="utf-8")
            receipt = json.loads(raw)
            frames = encode_service_receipt_qr_frames(receipt, max_chunk_chars=args.max_chunk_chars)
            output = "\n".join(frames) + "\n"
            if args.out:
                Path(args.out).write_text(output, encoding="utf-8")
            else:
                sys.stdout.write(output)
            return 0
    except (OscarHandoffError, MissingCryptographyError, json.JSONDecodeError, OSError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
