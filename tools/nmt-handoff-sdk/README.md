# OSCAR 4.2.0 NMT Maintenance Handoff & Closed-Loop Service Receipt SDK

Drop-in, zero-bloat reference receivers, QR reassemblers, Ed25519 verifiers, Service Receipt builders, and Draft 2020-12 JSON Schemas for integrating external **National Maintenance Tracker (NMT)**, CMMS, or Local Maintenance Provider (LMP) tools with **OSCAR 4.2.0**.

See the complete architecture, REST API, wire grammar, and 20-code `DIAG-*` work-order mapping in [`docs/NMT_INTEGRATION_GUIDE.md`](../../docs/NMT_INTEGRATION_GUIDE.md).

## Contents

| Path | Language / Format | Runtime Dependencies | Capabilities |
| :--- | :--- | :--- | :--- |
| [`schemas/maintenance-handoff-v1.schema.json`](schemas/maintenance-handoff-v1.schema.json) | JSON Schema (Draft 2020-12) | None | Validates `org.oscar.maintenance-handoff` v1 signed envelopes and payloads |
| [`schemas/service-receipt-v1.schema.json`](schemas/service-receipt-v1.schema.json) | JSON Schema (Draft 2020-12) | None | Validates `org.oscar.service-receipt` v1 receipts |
| [`schemas/dtc-catalog-i18n.v1.json`](schemas/dtc-catalog-i18n.v1.json) | 11-Language JSON Localization Catalog (`en`/`es`/`fr`/`el`/`zh`/`hi`/`ar`/`bn`/`pt`/`ru`/`ur`) | None | Universal `dtcCode`, `ruleId`, `severity`, `state`, `serviceCategory`, and `resolutionAction` translations for multilingual operator <-> technician workflows |
| [`typescript/oscarHandoffReceiver.mjs`](typescript/oscarHandoffReceiver.mjs) + [`.d.ts`](typescript/oscarHandoffReceiver.d.ts) | Node.js 22+ ESM / TypeScript | **Zero** (`node:crypto`, `node:zlib`) | Full Base45, `QrFrameCollector`, Ed25519 verification + key pinning, JSON/QR decoding, Service Receipt builder & `OSCAR-SR:1:` QR encoder |
| [`python/oscar_handoff_receiver.py`](python/oscar_handoff_receiver.py) | Python 3.10+ (module + CLI) | **Zero mandatory** (stdlib); optional `cryptography` for Ed25519 verification | Same full protocol + CLI (`verify-json`, `verify-qr`, `build-receipt`, `encode-receipt-qr`) |
| [`csharp/OscarHandoffReceiver.cs`](csharp/OscarHandoffReceiver.cs) + [`csharp/README.md`](csharp/README.md) | C# / .NET 8 & .NET 9 | **Zero mandatory** (BCL); pluggable `IEd25519Verifier` (NSec / BouncyCastle) | `Base45`, `QrFrameCollector`, Ed25519 envelope verification, `ServiceReceipt` QR encoder/decoder |

## Quick-Start Verification Commands

### TypeScript / Node.js (Zero Dependencies)

```bash
node tools/nmt-handoff-sdk/typescript/test_oscar_handoff_sdk.mjs
```

### Python 3.10+

```bash
python3 -m unittest discover -s tools/nmt-handoff-sdk/python -v
```

*(Install `pip install cryptography` to enable Ed25519 signature verification in Python; without `cryptography`, verification fails closed unless `--unsafe-skip-signature` / `verify_signature=False` is explicitly requested.)*

### Python CLI Examples

```bash
# Verify a signed handoff JSON file against a pinned site Ed25519 SPKI PEM key
python3 tools/nmt-handoff-sdk/python/oscar_handoff_receiver.py verify-json handoff.oscar-handoff.json --pin site-pubkey.pem

# Decode and verify multi-frame OSCAR-MH:1: QR text in any frame order
python3 tools/nmt-handoff-sdk/python/oscar_handoff_receiver.py verify-qr scanned-frames.txt --pin site-pubkey.pem

# Build a Service Receipt JSON and encode into OSCAR-SR:1: QR Alphanumeric frames
python3 tools/nmt-handoff-sdk/python/oscar_handoff_receiver.py build-receipt \
  --source-system NMT-Regional \
  --handoff-id mh-20261204-0001 \
  --technician LMP-Tech-04 \
  --entry '{"indicatorId":"ind-lane-02-1","serviceCategory":"CALIBRATION","workPerformed":"Verified detector gain alignment","resolutionAction":"RESOLVE"}' \
  --out receipt.json

python3 tools/nmt-handoff-sdk/python/oscar_handoff_receiver.py encode-receipt-qr receipt.json --out receipt-qr.txt
```

### Cross-Language Golden Vectors (`vectors/`)

When Java-generated golden test vectors (`public-key.pem`, signed handoff JSON envelopes, `OSCAR-MH:1:` QR frame files, and `OSCAR-SR:1:` receipt vectors) are placed in `tools/nmt-handoff-sdk/vectors/`, both the Node.js and Python test suites automatically discover and verify every vector — including out-of-order QR frame reassembly and SPKI public-key pinning.
