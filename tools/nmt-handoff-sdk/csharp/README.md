# OSCAR 4.1.1 NMT Handoff SDK — C# / .NET 8 & .NET 9

Drop [`OscarHandoffReceiver.cs`](OscarHandoffReceiver.cs) directly into any .NET 8 or .NET 9 backend, desktop, or handheld scanner project (`namespace Oscar.NmtHandoff`). It uses only BCL types (`System.IO.Compression.ZLibStream`, `System.Security.Cryptography.SHA256`, `System.Text.Json`) and exposes a minimal [`IEd25519Verifier`](OscarHandoffReceiver.cs) interface so your NMT codebase can plug in whichever Ed25519 NuGet package it already standardizes on (**NSec.Cryptography** or **BouncyCastle.Cryptography**).

## 1. Implement `IEd25519Verifier`

### Option A — `NSec.Cryptography` (Recommended, libsodium-backed)

```csharp
// dotnet add package NSec.Cryptography
using NSec.Cryptography;
using Oscar.NmtHandoff;

public sealed class NSecEd25519Verifier : IEd25519Verifier
{
    public bool Verify(ReadOnlySpan<byte> publicKey32Bytes, ReadOnlySpan<byte> message, ReadOnlySpan<byte> signature64Bytes)
    {
        if (!PublicKey.TryImport(SignatureAlgorithm.Ed25519, publicKey32Bytes, KeyBlobFormat.RawPublicKey, out PublicKey? key))
        {
            return false;
        }
        return SignatureAlgorithm.Ed25519.Verify(key, message, signature64Bytes);
    }
}
```

### Option B — `BouncyCastle.Cryptography` (100% Managed C#)

```csharp
// dotnet add package BouncyCastle.Cryptography
using Org.BouncyCastle.Crypto.Parameters;
using Org.BouncyCastle.Crypto.Signers;
using Oscar.NmtHandoff;

public sealed class BouncyCastleEd25519Verifier : IEd25519Verifier
{
    public bool Verify(ReadOnlySpan<byte> publicKey32Bytes, ReadOnlySpan<byte> message, ReadOnlySpan<byte> signature64Bytes)
    {
        var pubKey = new Ed25519PublicKeyParameters(publicKey32Bytes.ToArray(), 0);
        var signer = new Ed25519Signer();
        signer.Init(forSigning: false, pubKey);
        signer.BlockUpdate(message.ToArray(), 0, message.Length);
        return signer.VerifySignature(signature64Bytes.ToArray());
    }
}
```

## 2. Receive & Verify Outbound OSCAR QR Frames (or JSON)

```csharp
using Oscar.NmtHandoff;

var verifier = new NSecEd25519Verifier();
string pinnedSitePem = File.ReadAllText("site-handoff-pubkey.pem");

// QR path (frames may arrive in any order from a camera or handheld barcode scanner)
VerifiedHandoffResult qrResult = OscarHandoffReceiver.DecodeAndVerifyHandoffQr(
    scannedFrames,
    verifier,
    trustedPublicKeys: new[] { pinnedSitePem });

// Or JSON file / REST GET /sensorhub/oscar/diagnostics/handoff/package?format=json
// VerifiedHandoffResult jsonResult = OscarHandoffReceiver.ParseAndVerifyHandoffJson(
//     jsonText, verifier, trustedPublicKeys: new[] { pinnedSitePem });

if (qrResult.SandboxMode)
{
    // Non-operational OSCAR Training Sandbox (:8444) drill — quarantine / never open live work orders!
    Console.WriteLine("WARNING: Sandbox drill handoff — ignoring for production work orders.");
    return;
}

foreach (HandoffIssue issue in qrResult.Payload.Issues)
{
    Console.WriteLine($"{issue.TargetLabel} | {issue.DtcCode} | {issue.Severity} | {issue.ObservedText}");
}
```

## 3. Generate Inbound Service Receipt QR Frames (`OSCAR-SR:1:`)

```csharp
using Oscar.NmtHandoff;

var receipt = new ServiceReceipt
{
    ReceiptId = "rcpt-20261204-0042",
    SourceSystem = "NMT-Regional",
    HandoffId = qrResult.Payload.HandoffId,
    CompletedAt = DateTimeOffset.UtcNow.ToString("O"),
    Technician = "LMP-Tech-04",
    Entries =
    {
        new ServiceReceiptEntry
        {
            IndicatorId = qrResult.Payload.Issues[0].IndicatorId,
            TargetUid = qrResult.Payload.Issues[0].TargetUid,
            TargetLabel = qrResult.Payload.Issues[0].TargetLabel,
            DtcCode = qrResult.Payload.Issues[0].DtcCode,
            ExternalTicketId = "WO-2026-0411",
            ServiceCategory = "CALIBRATION",
            WorkPerformed = "Cleaned cabinet air louvers and verified detector gain alignment.",
            PartsReplaced = new List<string> { "Cabinet intake filter" },
            ResolutionAction = "RESOLVE",
            ServiceTimestamp = DateTimeOffset.UtcNow.ToString("O"),
        },
    },
};

IReadOnlyList<string> srFrames = OscarHandoffReceiver.EncodeServiceReceiptQrFrames(receipt);
// Render each srFrames[i] as a QR code (Alphanumeric mode) for CAS import,
// or POST receipt JSON directly to /sensorhub/oscar/diagnostics/handoff/import-receipt.
```
