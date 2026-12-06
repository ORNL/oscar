#!/usr/bin/env python3
"""Unit tests for the OSCAR 4.1.1 Maintenance Handoff & Service Receipt Python SDK."""

from __future__ import annotations

import hashlib
import io
import json
import re
import tempfile
import unittest
import zlib
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

import oscar_handoff_receiver as sdk

QR_ALPHANUMERIC_RE = re.compile(r"^[0-9A-Z $%*+\-./:]+$")
VECTORS_DIR = Path(__file__).resolve().parent.parent / "vectors"


def _sample_payload(*, sandbox_mode: bool = False, issue_count: int = 2) -> dict:
    issues = []
    for i in range(issue_count):
        lane_num = 2 if i == 0 else 7 if i == 1 else i + 1
        issues.append(
            {
                "indicatorId": f"ind-lane-{lane_num:02d}-{i + 1}",
                "targetUid": f"urn:osh:system:lane:lane-{lane_num:02d}",
                "targetLabel": f"Lane {lane_num}",
                "domain": "SENSORS",
                "subsystemType": "GAMMA" if i % 2 == 0 else "CAMERA",
                "equipmentFamily": "RAPISCAN_RPM" if i % 2 == 0 else "RTSP_CAMERA",
                "dtcCode": "DIAG-GAMMA-DIURNAL" if i % 2 == 0 else "DIAG-CAM-OPTICS-OCR",
                "ruleId": (
                    "oscar.builtin.gamma.diurnal-oscillation"
                    if i % 2 == 0
                    else "oscar.builtin.camera.optics-rtsp-and-ocr"
                ),
                "ruleVersion": "4.1.1",
                "severity": "MAINTENANCE" if i % 2 == 0 else "CRITICAL",
                "state": "ACTIVE",
                "observedText": f"Lane {lane_num} diagnostic trigger observed.",
                "operatorImpact": "Schedule preventive maintenance check.",
                "metrics": {"amplitudePct": 31.4, "peerRatio": 3.2},
                "possibleCauses": ["Possible thermal gain sensitivity"],
                "recommendedChecks": ["Inspect exterior cabinet ventilation"],
                "firstSeenAt": "2026-12-01T10:00:00Z",
                "lastSeenAt": "2026-12-04T14:30:00Z",
                "occurrenceCount": 5 + i,
                "ack": {
                    "action": None,
                    "byUser": None,
                    "at": None,
                    "until": None,
                    "note": None,
                    "baselineRate": None,
                    "rearmCount": 0,
                },
            }
        )
    return {
        "schema": sdk.HANDOFF_SCHEMA,
        "version": 1,
        "handoffId": "mh-20261204-py-0001",
        "generatedAt": "2026-12-04T16:00:00Z",
        "site": {
            "deploymentName": "OSCAR 4.1.1",
            "oscarVersion": "4.1.1",
            "nodeId": "site-north-portal",
            "totalLanes": 8,
            "onlineLanes": 7,
            "degradedLanes": 1,
        },
        "scope": {
            "statuses": ["ACTIVE", "DEFERRED_MAINTENANCE"],
            "operationalView": None,
            "filteredIndicatorIds": None,
        },
        "summary": {
            "totalIssues": len(issues),
            "critical": sum(1 for x in issues if x["severity"] == "CRITICAL"),
            "maintenance": sum(1 for x in issues if x["severity"] == "MAINTENANCE"),
            "advisory": sum(1 for x in issues if x["severity"] == "ADVISORY"),
            "targetsNeedingService": len(issues),
        },
        "issues": issues,
        "recentServiceHistory": [
            {
                "annotationId": "ann-0001",
                "scopeType": "LANE",
                "targetUid": "urn:osh:system:lane:lane-04",
                "targetLabel": "Lane 4",
                "serviceTimeUtc": "2026-12-02T13:15:00Z",
                "category": "CLEANING_ALIGNMENT",
                "summary": "Cleaned Lane 4 camera dome.",
                "author": "supervisor",
                "linkedIndicatorIds": [],
            }
        ],
        "sandboxMode": sandbox_mode,
    }


class TestOscarHandoffSdk(unittest.TestCase):
    def test_base45_rfc9285_vectors_and_edge_cases(self) -> None:
        self.assertEqual(sdk.base45_encode(b"AB"), "BB8")
        self.assertEqual(sdk.base45_encode(b"Hello!!"), "%69 VD92EX0")
        self.assertEqual(sdk.base45_encode(b"base-45"), "UJCLQE7W581")
        self.assertEqual(sdk.base45_encode(b"ietf!"), "QED8WEX0")
        self.assertEqual(sdk.base45_encode(b""), "")

        self.assertEqual(sdk.base45_decode("BB8"), b"AB")
        self.assertEqual(sdk.base45_decode("%69 VD92EX0"), b"Hello!!")
        self.assertEqual(sdk.base45_decode("UJCLQE7W581"), b"base-45")
        self.assertEqual(sdk.base45_decode("QED8WEX0"), b"ietf!")
        self.assertEqual(sdk.base45_decode(""), b"")

        all_bytes = bytes(range(256))
        encoded_all = sdk.base45_encode(all_bytes)
        self.assertRegex(encoded_all, QR_ALPHANUMERIC_RE)
        self.assertEqual(sdk.base45_decode(encoded_all), all_bytes)

        # Space (36) and colon (44) symbols must never be stripped or split away
        self.assertEqual(sdk.base45_encode(bytes([36])), " 0")
        self.assertEqual(sdk.base45_decode(" 0"), bytes([36]))
        self.assertEqual(sdk.base45_encode(bytes([44])), ":0")
        self.assertEqual(sdk.base45_decode(":0"), bytes([44]))

        with self.assertRaises(sdk.OscarHandoffError):
            sdk.base45_decode("A")
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.base45_decode("ab")
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.base45_decode(":::")
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.base45_decode("06")
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.base45_decode("BB8", max_output_bytes=1)

    @unittest.skipUnless(sdk.HAS_CRYPTOGRAPHY, "cryptography package not installed")
    def test_ed25519_sign_verify_pinning_and_tamper_rejection(self) -> None:
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

        priv = Ed25519PrivateKey.generate()
        other_priv = Ed25519PrivateKey.generate()
        pem = priv.public_key().public_bytes(
            serialization.Encoding.PEM,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        ).decode("ascii")
        other_pem = other_priv.public_key().public_bytes(
            serialization.Encoding.PEM,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        ).decode("ascii")

        raw_b64 = sdk.spki_pem_to_raw_public_key_b64(pem)
        self.assertEqual(len(sdk.base64url_decode(raw_b64)), 32)
        self.assertEqual(sdk.raw_public_key_b64_to_spki_pem(raw_b64).strip(), pem.strip())

        fp = sdk.compute_spki_key_fingerprint_sha256(pem)
        self.assertEqual(fp, sdk.compute_spki_key_fingerprint_sha256(raw_b64))

        payload = _sample_payload()
        envelope = sdk.sign_handoff_payload(payload, priv, include_human_payload=True)

        unpinned = sdk.verify_handoff_envelope(envelope)
        self.assertTrue(unpinned["valid"])
        self.assertTrue(unpinned["signature_verified"])
        self.assertFalse(unpinned["pinned_key_matched"])
        self.assertEqual(unpinned["payload"], payload)

        for pin in (pem, raw_b64, fp.upper(), f"{other_pem}\n{pem}", [other_pem, raw_b64]):
            res = sdk.verify_handoff_envelope(envelope, trusted_public_keys=pin)
            self.assertTrue(res["pinned_key_matched"])
            self.assertEqual(res["payload"], payload)

        with self.assertRaises(sdk.OscarHandoffError):
            sdk.verify_handoff_envelope(envelope, trusted_public_keys=other_pem)
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.verify_handoff_envelope(envelope, trusted_public_keys=[])

        # Tamper payloadB64 -> digest mismatch
        tampered_bytes = json.dumps({**payload, "handoffId": "tampered"}, separators=(",", ":")).encode("utf-8")
        env_tampered = {**envelope, "payloadB64": sdk.base64url_encode(tampered_bytes)}
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.verify_handoff_envelope(env_tampered)

        # Tamper payloadB64 + payloadSha256 -> Ed25519 verify fails
        env_tampered_digest = {**env_tampered, "payloadSha256": hashlib.sha256(tampered_bytes).hexdigest()}
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.verify_handoff_envelope(env_tampered_digest)

        # Flip 1 signature byte -> Ed25519 verify fails
        bad_sig = bytearray(sdk.base64url_decode(envelope["signature"]["signatureB64"]))
        bad_sig[0] ^= 0x01
        env_bad_sig = {
            **envelope,
            "signature": {**envelope["signature"], "signatureB64": sdk.base64url_encode(bytes(bad_sig))},
        }
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.verify_handoff_envelope(env_bad_sig)

        # Spoofed human-readable mirror payload is ignored in favor of signed payloadB64
        env_spoofed = {**envelope, "payload": {**payload, "handoffId": "SPOOFED"}}
        res_spoof = sdk.parse_handoff_json(json.dumps(env_spoofed), trusted_public_keys=pem)
        self.assertEqual(res_spoof["payload"]["handoffId"], payload["handoffId"])

        # Explicit opt-out verify_signature=False works even if cryptography is unavailable
        with mock.patch.object(sdk, "HAS_CRYPTOGRAPHY", False):
            with self.assertRaises(sdk.MissingCryptographyError):
                sdk.verify_handoff_envelope(envelope)
            inspected = sdk.verify_handoff_envelope(
                envelope,
                trusted_public_keys=pem,
                verify_signature=False,
            )
            self.assertFalse(inspected["valid"])
            self.assertFalse(inspected["signature_verified"])
            self.assertTrue(inspected["pinned_key_matched"])
            self.assertEqual(inspected["payload"], payload)

    @unittest.skipUnless(sdk.HAS_CRYPTOGRAPHY, "cryptography package not installed")
    def test_single_and_multiframe_out_of_order_qr_handoff(self) -> None:
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

        priv = Ed25519PrivateKey.generate()
        pem = priv.public_key().public_bytes(
            serialization.Encoding.PEM,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        ).decode("ascii")

        # Single-frame minimal handoff
        minimal = {
            "schema": sdk.HANDOFF_SCHEMA,
            "version": 1,
            "handoffId": "mh-1",
            "generatedAt": "2026-12-04T16:00:00Z",
            "issues": [],
            "sandboxMode": True,
        }
        min_env = sdk.sign_handoff_payload(minimal, priv)
        min_frames = sdk.encode_qr_frames(sdk.HANDOFF_QR_PREFIX, min_env)
        self.assertEqual(len(min_frames), 1)
        self.assertTrue(min_frames[0].startswith("OSCAR-MH:1:1/1/"))
        self.assertRegex(min_frames[0], QR_ALPHANUMERIC_RE)

        res_single = sdk.decode_handoff_qr_frames(min_frames[0], trusted_public_keys=pem)
        self.assertTrue(res_single["sandbox_mode"])
        self.assertEqual(res_single["transport"]["frame_count"], 1)
        self.assertEqual(res_single["payload"], minimal)

        # Multi-frame out-of-order + duplicate scan
        big_payload = _sample_payload(issue_count=10)
        big_env = sdk.sign_handoff_payload(big_payload, priv)
        frames = sdk.encode_qr_frames(sdk.HANDOFF_QR_PREFIX, big_env, max_chunk_chars=350)
        self.assertGreaterEqual(len(frames), 4)
        for frame in frames:
            self.assertRegex(frame, QR_ALPHANUMERIC_RE)

        collector = sdk.QrFrameCollector(expected_prefix=sdk.HANDOFF_QR_PREFIX)
        for frame in reversed(frames):
            collector.add_frame(frame)
        self.assertTrue(collector.is_complete())
        dup = collector.add_frame(frames[0])
        self.assertTrue(dup["duplicate"])

        decoded = sdk.decode_handoff_qr_frames("\n".join(reversed(frames)), trusted_public_keys=pem)
        self.assertEqual(decoded["transport"]["frame_count"], len(frames))
        self.assertEqual(decoded["payload"], big_payload)

        # Conflicting duplicate frame rejected
        bad_collector = sdk.QrFrameCollector(expected_prefix=sdk.HANDOFF_QR_PREFIX)
        bad_collector.add_frame(frames[0])
        mutated = frames[0][:-1] + ("B" if frames[0].endswith("A") else "A")
        with self.assertRaises(sdk.OscarHandoffError):
            bad_collector.add_frame(mutated)

        # Incomplete sequence rejected
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.decode_handoff_qr_frames(frames[1:])

    def test_zip_bomb_rejection(self) -> None:
        bomb_plain = b"A" * (sdk.MAX_DECOMPRESSED_BYTES + 131072)
        bomb_comp = zlib.compress(bomb_plain, level=9)
        self.assertLess(len(bomb_comp), 4096)

        msg_id = hashlib.sha256(bomb_comp).hexdigest()[:8].upper()
        b45 = sdk.base45_encode(bomb_comp)
        total = (len(b45) + 899) // 900
        frames = [
            f"{sdk.HANDOFF_QR_PREFIX}{i + 1}/{total}/{msg_id}:{b45[i * 900 : (i + 1) * 900]}"
            for i in range(total)
        ]
        with self.assertRaisesRegex(sdk.OscarHandoffError, "zip-bomb"):
            sdk.decode_qr_frames(frames, expected_prefix=sdk.HANDOFF_QR_PREFIX)

    def test_service_receipt_builder_qr_roundtrip_and_cli(self) -> None:
        self.assertEqual(sdk.normalize_service_category("parts_replaced"), "HARDWARE_REPLACE")
        self.assertEqual(sdk.normalize_service_category("optics cleaning"), "CLEANING_ALIGNMENT")
        self.assertEqual(sdk.normalize_service_category("cal"), "CALIBRATION")

        receipt = sdk.build_service_receipt(
            receipt_id="rcpt-20261204-py-1",
            source_system="NMT-Field-01",
            handoff_id="mh-20261204-py-0001",
            completed_at="2026-12-04T19:00:00Z",
            technician="LMP-Tech-04",
            entries=[
                {
                    "indicatorId": "ind-lane-02-1",
                    "targetUid": "urn:osh:system:lane:lane-02",
                    "targetLabel": "Lane 2",
                    "dtcCode": "DIAG-GAMMA-DIURNAL",
                    "externalTicketId": "WO-2026-0411",
                    "serviceCategory": "cal",
                    "workPerformed": "Verified cabinet ventilation and gamma detector alignment.",
                    "partsReplaced": ["Intake filter"],
                    "resolutionAction": "RESOLVE",
                    "serviceTimestamp": "2026-12-04T18:45:00Z",
                },
                {
                    "targetLabel": "Lane 7",
                    "dtcCode": "DIAG-CAM-OPTICS-OCR",
                    "serviceCategory": "cleaning",
                    "workPerformed": "Cleaned camera dome and verified OCR focus.",
                    "resolutionAction": "DEFER_FOR_MAINTENANCE",
                },
            ],
        )

        # Single-frame and multi-frame out-of-order QR round-trips
        single_sr = sdk.encode_service_receipt_qr_frames(receipt)
        self.assertEqual(len(single_sr), 1)
        self.assertTrue(single_sr[0].startswith("OSCAR-SR:1:1/1/"))
        self.assertEqual(sdk.decode_service_receipt_qr_frames(single_sr[0])["receipt"], receipt)

        multi_sr = sdk.encode_service_receipt_qr_frames(receipt, max_chunk_chars=160)
        self.assertGreaterEqual(len(multi_sr), 2)
        for frame in multi_sr:
            self.assertRegex(frame, QR_ALPHANUMERIC_RE)
        decoded_sr = sdk.decode_service_receipt_qr_frames(list(reversed(multi_sr)))
        self.assertEqual(decoded_sr["receipt"], receipt)

        # Wrong prefix rejected
        with self.assertRaises(sdk.OscarHandoffError):
            sdk.decode_handoff_qr_frames(multi_sr)

        # CLI end-to-end smoke test
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            rcpt_path = tmp / "receipt.json"
            qr_path = tmp / "receipt.qr.txt"

            entry_arg = json.dumps(
                {
                    "indicatorId": "ind-lane-02-1",
                    "serviceCategory": "CALIBRATION",
                    "workPerformed": "CLI test verification",
                    "resolutionAction": "RESOLVE",
                }
            )
            self.assertEqual(
                sdk.main(
                    [
                        "build-receipt",
                        "--source-system",
                        "NMT-CLI",
                        "--receipt-id",
                        "rcpt-cli-1",
                        "--completed-at",
                        "2026-12-04T20:00:00Z",
                        "--entry",
                        entry_arg,
                        "--out",
                        str(rcpt_path),
                    ]
                ),
                0,
            )
            self.assertEqual(
                sdk.main(["encode-receipt-qr", str(rcpt_path), "--out", str(qr_path)]),
                0,
            )
            qr_text = qr_path.read_text(encoding="utf-8")
            self.assertEqual(
                sdk.decode_service_receipt_qr_frames(qr_text)["receipt"]["receiptId"],
                "rcpt-cli-1",
            )

            if sdk.HAS_CRYPTOGRAPHY:
                from cryptography.hazmat.primitives import serialization
                from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

                priv = Ed25519PrivateKey.generate()
                pem_path = tmp / "site.pem"
                pem_path.write_bytes(
                    priv.public_key().public_bytes(
                        serialization.Encoding.PEM,
                        serialization.PublicFormat.SubjectPublicKeyInfo,
                    )
                )
                env = sdk.sign_handoff_payload(_sample_payload(issue_count=1), priv)
                env_path = tmp / "handoff.json"
                env_path.write_text(json.dumps(env), encoding="utf-8")
                handoff_qr_path = tmp / "handoff.qr.txt"
                handoff_qr_path.write_text(
                    "\n".join(sdk.encode_qr_frames(sdk.HANDOFF_QR_PREFIX, env)),
                    encoding="utf-8",
                )

                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = sdk.main(["verify-json", str(env_path), "--pin", str(pem_path)])
                self.assertEqual(rc, 0)
                self.assertTrue(json.loads(buf.getvalue())["pinned_key_matched"])

                buf2 = io.StringIO()
                with redirect_stdout(buf2):
                    rc2 = sdk.main(["verify-qr", str(handoff_qr_path), "--pin", str(pem_path)])
                self.assertEqual(rc2, 0)
                self.assertTrue(json.loads(buf2.getvalue())["pinned_key_matched"])

    def test_eleven_language_dtc_catalog_completeness(self) -> None:
        catalog_path = Path(__file__).resolve().parent.parent / "schemas" / "dtc-catalog-i18n.v1.json"
        catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
        expected_languages = ["en", "es", "fr", "el", "zh", "hi", "ar", "bn", "pt", "ru", "ur"]
        self.assertEqual(catalog["languages"], expected_languages)
        dtc_codes = catalog["dtcCodes"]
        self.assertEqual(len(dtc_codes), 20)
        for code, entry in dtc_codes.items():
            self.assertTrue(code.startswith("DIAG-"), code)
            for lang in expected_languages:
                self.assertTrue(entry["title"].get(lang, "").strip(), f"Missing {code}.title.{lang}")
                self.assertTrue(entry["summary"].get(lang, "").strip(), f"Missing {code}.summary.{lang}")
        for section_name in ("severities", "indicatorStates", "serviceCategories", "resolutionActions"):
            section = catalog[section_name]
            self.assertGreater(len(section), 0)
            for key, labels in section.items():
                for lang in expected_languages:
                    self.assertTrue(labels.get(lang, "").strip(), f"Missing {section_name}.{key}.{lang}")

    def test_golden_vectors_if_present(self) -> None:
        if not VECTORS_DIR.is_dir():
            return
        vector_files = sorted(
            p
            for p in VECTORS_DIR.iterdir()
            if p.is_file() and p.suffix.lower() in {".json", ".pem", ".txt"} and not p.name.lower().startswith("readme")
        )
        if not vector_files:
            return

        trusted_keys: list[str] = []
        for path in vector_files:
            if path.suffix.lower() == ".pem":
                trusted_keys.append(path.read_text(encoding="utf-8"))
            elif re.match(r"public[-_]?key.*\.json$", path.name, re.IGNORECASE):
                obj = json.loads(path.read_text(encoding="utf-8"))
                for key_field in ("publicKeyPem", "publicKeyB64", "keyFingerprintSha256"):
                    if obj.get(key_field):
                        trusted_keys.append(obj[key_field])
                        break

        pins = trusted_keys if trusted_keys else None
        verified_count = 0

        for path in vector_files:
            if path.suffix.lower() == ".pem" or re.match(r"public[-_]?key.*\.json$", path.name, re.IGNORECASE):
                continue
            if path.suffix.lower() == ".txt":
                lines = [
                    line
                    for line in path.read_text(encoding="utf-8").splitlines()
                    if line.startswith(sdk.HANDOFF_QR_PREFIX) or line.startswith(sdk.RECEIPT_QR_PREFIX)
                ]
                if not lines:
                    continue
                if lines[0].startswith(sdk.HANDOFF_QR_PREFIX):
                    res = sdk.decode_handoff_qr_frames(
                        list(reversed(lines)),
                        trusted_public_keys=pins,
                        verify_signature=sdk.HAS_CRYPTOGRAPHY,
                    )
                    if sdk.HAS_CRYPTOGRAPHY:
                        self.assertTrue(res["valid"])
                    if pins:
                        self.assertTrue(res["pinned_key_matched"])
                    verified_count += 1
                else:
                    res = sdk.decode_service_receipt_qr_frames(list(reversed(lines)))
                    self.assertEqual(res["receipt"]["schema"], sdk.RECEIPT_SCHEMA)
                    verified_count += 1
                continue

            if path.suffix.lower() == ".json":
                data = json.loads(path.read_text(encoding="utf-8"))
                if isinstance(data, list) and data and isinstance(data[0], str):
                    if data[0].startswith(sdk.HANDOFF_QR_PREFIX):
                        res = sdk.decode_handoff_qr_frames(
                            list(reversed(data)),
                            trusted_public_keys=pins,
                            verify_signature=sdk.HAS_CRYPTOGRAPHY,
                        )
                        if sdk.HAS_CRYPTOGRAPHY:
                            self.assertTrue(res["valid"])
                        verified_count += 1
                    elif data[0].startswith(sdk.RECEIPT_QR_PREFIX):
                        res = sdk.decode_service_receipt_qr_frames(list(reversed(data)))
                        self.assertEqual(res["receipt"]["schema"], sdk.RECEIPT_SCHEMA)
                        verified_count += 1
                elif isinstance(data, dict):
                    if data.get("schema") == sdk.HANDOFF_SCHEMA and "payloadB64" in data:
                        res = sdk.verify_handoff_envelope(
                            data,
                            trusted_public_keys=pins,
                            verify_signature=sdk.HAS_CRYPTOGRAPHY,
                        )
                        if sdk.HAS_CRYPTOGRAPHY:
                            self.assertTrue(res["valid"])
                        verified_count += 1
                    elif isinstance(data.get("envelope"), dict) and data["envelope"].get("schema") == sdk.HANDOFF_SCHEMA:
                        env_res = sdk.verify_handoff_envelope(
                            data["envelope"],
                            trusted_public_keys=pins,
                            verify_signature=sdk.HAS_CRYPTOGRAPHY,
                        )
                        if isinstance(data.get("qrFrames"), list) and data["qrFrames"]:
                            qr_res = sdk.decode_handoff_qr_frames(
                                list(reversed(data["qrFrames"])),
                                trusted_public_keys=pins,
                                verify_signature=sdk.HAS_CRYPTOGRAPHY,
                            )
                            self.assertEqual(qr_res["payload"], env_res["payload"])
                        verified_count += 1
                    elif isinstance(data.get("qrFrames"), list) and data["qrFrames"]:
                        first = data["qrFrames"][0]
                        if first.startswith(sdk.HANDOFF_QR_PREFIX):
                            sdk.decode_handoff_qr_frames(
                                list(reversed(data["qrFrames"])),
                                trusted_public_keys=pins,
                                verify_signature=sdk.HAS_CRYPTOGRAPHY,
                            )
                            verified_count += 1
                        elif first.startswith(sdk.RECEIPT_QR_PREFIX):
                            sdk.decode_service_receipt_qr_frames(list(reversed(data["qrFrames"])))
                            verified_count += 1
                    elif data.get("schema") == sdk.RECEIPT_SCHEMA:
                        validated = sdk.validate_service_receipt(data)
                        rt = sdk.decode_service_receipt_qr_frames(sdk.encode_service_receipt_qr_frames(validated))
                        self.assertEqual(rt["receipt"], validated)
                        verified_count += 1

        self.assertGreater(verified_count, 0)


if __name__ == "__main__":
    unittest.main()
