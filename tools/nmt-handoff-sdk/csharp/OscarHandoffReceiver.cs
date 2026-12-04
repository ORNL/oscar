// OSCAR 4.1.1 Maintenance Handoff & Closed-Loop Service Receipt SDK (.NET 8 / .NET 9)
//
// Self-contained single-file C# implementation with zero mandatory NuGet dependencies.
// Plug in any Ed25519 verifier (NSec.Cryptography or BouncyCastle.Cryptography) via IEd25519Verifier.
//
// Locked protocol contract:
//   - Outbound QR framing:  OSCAR-MH:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>
//   - Inbound QR framing:   OSCAR-SR:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK>
//   - Compression:          RFC 1950 zlib (compressed <= 32,768 B, decompressed <= 262,144 B)
//   - Transport encoding:   RFC 9285 Base45 (100% QR Alphanumeric mode)
//   - Envelope signature:   Ed25519 over exact UTF-8 compact JSON payload bytes + X.509 SPKI SHA-256 pinning
//   - Schemas:              org.oscar.maintenance-handoff (v1) & org.oscar.service-receipt (v1)

#nullable enable

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Oscar.NmtHandoff;

/// <summary>
/// Pluggable Ed25519 signature verifier adapter (e.g. NSec.Cryptography or BouncyCastle.Cryptography).
/// </summary>
public interface IEd25519Verifier
{
    /// <summary>
    /// Verifies a 64-byte raw Ed25519 signature over <paramref name="message"/> using the 32-byte raw public key.
    /// </summary>
    bool Verify(ReadOnlySpan<byte> publicKey32Bytes, ReadOnlySpan<byte> message, ReadOnlySpan<byte> signature64Bytes);
}

public sealed class OscarHandoffException : Exception
{
    public OscarHandoffException(string message) : base(message) { }
    public OscarHandoffException(string message, Exception innerException) : base(message, innerException) { }
}

/// <summary>
/// RFC 9285 Base45 encoder/decoder (100% QR Alphanumeric mode: 0-9A-Z $%*+-./:).
/// Never trims ASCII spaces, as space (0x20) is alphabet value 36.
/// </summary>
public static class Base45
{
    public const string Alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:";
    private static readonly sbyte[] DecodeTable = BuildDecodeTable();

    private static sbyte[] BuildDecodeTable()
    {
        var table = new sbyte[128];
        Array.Fill(table, (sbyte)-1);
        for (int i = 0; i < Alphabet.Length; i++)
        {
            table[Alphabet[i]] = (sbyte)i;
        }
        return table;
    }

    public static bool IsValidChar(char ch) => ch < 128 && DecodeTable[ch] >= 0;

    public static string Encode(ReadOnlySpan<byte> bytes)
    {
        if (bytes.IsEmpty)
        {
            return string.Empty;
        }
        var sb = new StringBuilder((bytes.Length / 2) * 3 + (bytes.Length % 2 == 1 ? 2 : 0));
        for (int i = 0; i < bytes.Length; i += 2)
        {
            if (i + 1 < bytes.Length)
            {
                int x = (bytes[i] << 8) | bytes[i + 1];
                int c = x % 45;
                int d = (x / 45) % 45;
                int e = x / 2025;
                sb.Append(Alphabet[c]).Append(Alphabet[d]).Append(Alphabet[e]);
            }
            else
            {
                int x = bytes[i];
                sb.Append(Alphabet[x % 45]).Append(Alphabet[x / 45]);
            }
        }
        return sb.ToString();
    }

    public static byte[] Decode(string encoded, int maxOutputBytes = OscarProtocol.MaxCompressedBytes)
    {
        if (encoded is null)
        {
            throw new ArgumentNullException(nameof(encoded));
        }
        if (encoded.Length % 3 == 1)
        {
            throw new OscarHandoffException("Invalid Base45 length (length % 3 == 1).");
        }
        int expectedBytes = (encoded.Length / 3) * 2 + (encoded.Length % 3 == 2 ? 1 : 0);
        if (expectedBytes > maxOutputBytes)
        {
            throw new OscarHandoffException(
                $"Decoded Base45 payload ({expectedBytes} bytes) exceeds maximum allowed ({maxOutputBytes} bytes).");
        }

        var output = new byte[expectedBytes];
        int outIdx = 0;
        for (int i = 0; i < encoded.Length;)
        {
            int remaining = encoded.Length - i;
            int v0 = Lookup(encoded[i], i);
            int v1 = Lookup(encoded[i + 1], i + 1);
            if (remaining >= 3)
            {
                int v2 = Lookup(encoded[i + 2], i + 2);
                int val = v0 + v1 * 45 + v2 * 2025;
                if (val > 0xFFFF)
                {
                    throw new OscarHandoffException($"Base45 triplet overflows uint16 at offset {i}.");
                }
                output[outIdx++] = (byte)((val >> 8) & 0xFF);
                output[outIdx++] = (byte)(val & 0xFF);
                i += 3;
            }
            else
            {
                int val = v0 + v1 * 45;
                if (val > 0xFF)
                {
                    throw new OscarHandoffException($"Base45 pair overflows uint8 at offset {i}.");
                }
                output[outIdx++] = (byte)val;
                i += 2;
            }
        }
        return output;
    }

    private static int Lookup(char ch, int offset)
    {
        if (ch >= 128 || DecodeTable[ch] < 0)
        {
            throw new OscarHandoffException($"Invalid Base45 character at offset {offset}.");
        }
        return DecodeTable[ch];
    }
}

public static class OscarProtocol
{
    public const string HandoffSchema = "org.oscar.maintenance-handoff";
    public const string ReceiptSchema = "org.oscar.service-receipt";
    public const int Version = 1;
    public const string PayloadEncoding = "utf8-json-base64url";

    public const string HandoffQrPrefix = "OSCAR-MH:1:";
    public const string ReceiptQrPrefix = "OSCAR-SR:1:";

    public const int MaxQrFrames = 32;
    public const int MaxQrChunkChars = 900;
    public const int MaxCompressedBytes = 32_768;
    public const int MaxDecompressedBytes = 262_144;

    // RFC 8410 Ed25519 X.509 SPKI 12-byte DER prefix
    internal static readonly byte[] Ed25519SpkiPrefix = Convert.FromHexString("302a300506032b6570032100");

    public static readonly IReadOnlyList<string> CanonicalServiceCategories = new[]
    {
        "HARDWARE_REPLACE",
        "CALIBRATION",
        "CLEANING_ALIGNMENT",
        "NETWORK_FIX",
        "FIRMWARE_UPDATE",
        "OTHER",
    };

    public static readonly IReadOnlySet<string> AllowedResolutionActions = new HashSet<string>(StringComparer.Ordinal)
    {
        "RESOLVE",
        "DEFER_FOR_MAINTENANCE",
        "SNOOZE_24H",
        "SNOOZE_7D",
        "SNOOZE_30D",
        "DISMISS_AT_BASELINE",
        "ANNOTATION_ONLY",
    };

    internal static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = false,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        WriteIndented = false,
    };
}

public sealed record QrFrameHeader(string Prefix, int Part, int Total, string MsgId, string Chunk);

public sealed record QrTransportMetadata(
    string Prefix,
    string MsgId,
    int FrameCount,
    int CompressedBytes,
    int DecompressedBytes);

public sealed record QrCollectorStatus(
    string? Prefix,
    string? MsgId,
    int? Total,
    int ReceivedCount,
    IReadOnlyList<int> MissingParts,
    bool Complete,
    int? LastPart = null,
    bool Duplicate = false);

/// <summary>
/// Stateful out-of-order QR frame collector with duplicate idempotency, conflict rejection,
/// SHA-256 MSG_ID integrity verification, and bounded streaming zlib decompression.
/// </summary>
public sealed class QrFrameCollector
{
    private static readonly Regex FrameRegex = new(
        @"^(OSCAR-(?:MH|SR):1:)([1-9]\d*)/([1-9]\d*)/([0-9A-F]{8}):(.+)$",
        RegexOptions.Compiled | RegexOptions.Singleline);

    private readonly string? _expectedPrefix;
    private readonly Dictionary<int, string> _parts = new();

    public string? Prefix { get; private set; }
    public int? Total { get; private set; }
    public string? MsgId { get; private set; }
    public bool IsComplete => Total.HasValue && _parts.Count == Total.Value;

    public QrFrameCollector(string? expectedPrefix = null)
    {
        if (expectedPrefix is not null
            && expectedPrefix != OscarProtocol.HandoffQrPrefix
            && expectedPrefix != OscarProtocol.ReceiptQrPrefix)
        {
            throw new OscarHandoffException($"Unsupported expectedPrefix: {expectedPrefix}");
        }
        _expectedPrefix = expectedPrefix;
        Prefix = expectedPrefix;
    }

    public void Reset()
    {
        Prefix = _expectedPrefix;
        Total = null;
        MsgId = null;
        _parts.Clear();
    }

    public static QrFrameHeader ParseFrame(string rawFrame)
    {
        if (rawFrame is null)
        {
            throw new ArgumentNullException(nameof(rawFrame));
        }
        // Strip only CR/LF line endings; never strip spaces (valid Base45 symbol 36).
        string cleaned = rawFrame.Replace("\r", string.Empty, StringComparison.Ordinal)
                                 .Replace("\n", string.Empty, StringComparison.Ordinal);
        Match m = FrameRegex.Match(cleaned);
        if (!m.Success)
        {
            throw new OscarHandoffException(
                "Invalid OSCAR QR frame format. Expected OSCAR-MH:1:<PART>/<TOTAL>/<MSG_ID>:<BASE45_CHUNK> or OSCAR-SR:1:...");
        }

        string prefix = m.Groups[1].Value;
        if (!int.TryParse(m.Groups[2].Value, NumberStyles.None, CultureInfo.InvariantCulture, out int part)
            || !int.TryParse(m.Groups[3].Value, NumberStyles.None, CultureInfo.InvariantCulture, out int total))
        {
            throw new OscarHandoffException("Invalid QR frame part/total integers.");
        }
        string msgId = m.Groups[4].Value;
        string chunk = m.Groups[5].Value;

        if (total < 1 || total > OscarProtocol.MaxQrFrames)
        {
            throw new OscarHandoffException($"Invalid QR frame total {total} (must be 1..{OscarProtocol.MaxQrFrames}).");
        }
        if (part < 1 || part > total)
        {
            throw new OscarHandoffException($"Invalid QR frame part {part}/{total}.");
        }
        if (chunk.Length < 1 || chunk.Length > OscarProtocol.MaxQrChunkChars)
        {
            throw new OscarHandoffException(
                $"QR Base45 chunk length {chunk.Length} exceeds allowed 1..{OscarProtocol.MaxQrChunkChars} characters.");
        }
        for (int i = 0; i < chunk.Length; i++)
        {
            if (!Base45.IsValidChar(chunk[i]))
            {
                throw new OscarHandoffException($"QR Base45 chunk contains non-Base45 character at offset {i}.");
            }
        }
        return new QrFrameHeader(prefix, part, total, msgId, chunk);
    }

    public QrCollectorStatus AddFrame(string rawFrame)
    {
        QrFrameHeader parsed = ParseFrame(rawFrame);
        if (_expectedPrefix is not null && parsed.Prefix != _expectedPrefix)
        {
            throw new OscarHandoffException(
                $"Unexpected QR frame prefix {parsed.Prefix}; expected {_expectedPrefix}.");
        }

        if (!Total.HasValue)
        {
            Prefix = parsed.Prefix;
            Total = parsed.Total;
            MsgId = parsed.MsgId;
        }
        else
        {
            if (parsed.Prefix != Prefix)
            {
                throw new OscarHandoffException($"Mixed QR frame prefixes: expected {Prefix}, got {parsed.Prefix}.");
            }
            if (parsed.MsgId != MsgId)
            {
                throw new OscarHandoffException($"QR MSG_ID mismatch: expected {MsgId}, got {parsed.MsgId}.");
            }
            if (parsed.Total != Total.Value)
            {
                throw new OscarHandoffException($"QR frame total mismatch: expected {Total.Value}, got {parsed.Total}.");
            }
        }

        bool duplicate = false;
        if (_parts.TryGetValue(parsed.Part, out string? existing))
        {
            if (!string.Equals(existing, parsed.Chunk, StringComparison.Ordinal))
            {
                throw new OscarHandoffException(
                    $"Conflicting Base45 payload for QR frame {parsed.Part}/{parsed.Total}.");
            }
            duplicate = true;
        }
        else
        {
            _parts[parsed.Part] = parsed.Chunk;
        }

        return new QrCollectorStatus(
            Prefix,
            MsgId,
            Total,
            _parts.Count,
            GetMissingParts(),
            IsComplete,
            parsed.Part,
            duplicate);
    }

    public IReadOnlyList<int> GetMissingParts()
    {
        if (!Total.HasValue)
        {
            return Array.Empty<int>();
        }
        var missing = new List<int>();
        for (int i = 1; i <= Total.Value; i++)
        {
            if (!_parts.ContainsKey(i))
            {
                missing.Add(i);
            }
        }
        return missing;
    }

    public (byte[] Bytes, QrTransportMetadata Transport) AssembleBytes()
    {
        if (!IsComplete || !Total.HasValue || MsgId is null || Prefix is null)
        {
            if (!Total.HasValue)
            {
                throw new OscarHandoffException("No QR frames have been collected.");
            }
            throw new OscarHandoffException(
                $"Incomplete QR sequence ({_parts.Count}/{Total.Value}); missing parts: {string.Join(", ", GetMissingParts())}.");
        }

        var combined = new StringBuilder();
        for (int i = 1; i <= Total.Value; i++)
        {
            combined.Append(_parts[i]);
        }

        byte[] compressed = Base45.Decode(combined.ToString(), OscarProtocol.MaxCompressedBytes);
        string computedMsgId = Convert.ToHexString(SHA256.HashData(compressed))[..8];
        if (!CryptographicOperations.FixedTimeEquals(
                Encoding.ASCII.GetBytes(computedMsgId),
                Encoding.ASCII.GetBytes(MsgId)))
        {
            throw new OscarHandoffException(
                $"QR MSG_ID checksum mismatch: expected {MsgId}, computed {computedMsgId}.");
        }

        byte[] decompressed = SafeDecompressZlib(compressed);
        var transport = new QrTransportMetadata(
            Prefix,
            MsgId,
            Total.Value,
            compressed.Length,
            decompressed.Length);
        return (decompressed, transport);
    }

    private static byte[] SafeDecompressZlib(byte[] compressed)
    {
        if (compressed.Length == 0)
        {
            throw new OscarHandoffException("Compressed QR payload is empty.");
        }
        if (compressed.Length > OscarProtocol.MaxCompressedBytes)
        {
            throw new OscarHandoffException(
                $"Compressed QR payload ({compressed.Length} bytes) exceeds {OscarProtocol.MaxCompressedBytes} byte limit.");
        }

        try
        {
            using var input = new MemoryStream(compressed, writable: false);
            using var zlib = new ZLibStream(input, CompressionMode.Decompress);
            using var output = new MemoryStream();
            var buffer = new byte[4096];
            int totalRead = 0;
            int read;
            while ((read = zlib.Read(buffer, 0, buffer.Length)) > 0)
            {
                totalRead += read;
                if (totalRead > OscarProtocol.MaxDecompressedBytes)
                {
                    throw new OscarHandoffException(
                        $"Decompressed QR payload exceeds {OscarProtocol.MaxDecompressedBytes} byte zip-bomb limit.");
                }
                output.Write(buffer, 0, read);
            }
            return output.ToArray();
        }
        catch (OscarHandoffException)
        {
            throw;
        }
        catch (Exception ex) when (ex is InvalidDataException or IOException)
        {
            throw new OscarHandoffException($"Failed to zlib-decompress QR payload: {ex.Message}", ex);
        }
    }
}

public sealed class MaintenanceHandoffEnvelope
{
    [JsonPropertyName("schema")]
    public string Schema { get; set; } = string.Empty;

    [JsonPropertyName("version")]
    public int Version { get; set; }

    [JsonPropertyName("payloadEncoding")]
    public string PayloadEncoding { get; set; } = string.Empty;

    [JsonPropertyName("payloadB64")]
    public string PayloadB64 { get; set; } = string.Empty;

    [JsonPropertyName("payloadSha256")]
    public string PayloadSha256 { get; set; } = string.Empty;

    [JsonPropertyName("signature")]
    public MaintenanceHandoffSignature? Signature { get; set; }

    /// <summary>
    /// Optional human-readable mirror in JSON/REST responses. Always ignored during verification;
    /// callers must rely strictly on the verified payload decoded from <see cref="PayloadB64"/>.
    /// </summary>
    [JsonPropertyName("payload")]
    public JsonElement? UnverifiedPayloadMirror { get; set; }
}

public sealed class MaintenanceHandoffSignature
{
    [JsonPropertyName("algorithm")]
    public string Algorithm { get; set; } = string.Empty;

    [JsonPropertyName("keyId")]
    public string KeyId { get; set; } = string.Empty;

    [JsonPropertyName("keyFingerprintSha256")]
    public string KeyFingerprintSha256 { get; set; } = string.Empty;

    [JsonPropertyName("publicKeyB64")]
    public string PublicKeyB64 { get; set; } = string.Empty;

    [JsonPropertyName("signatureB64")]
    public string SignatureB64 { get; set; } = string.Empty;
}

public sealed class MaintenanceHandoffPayload
{
    [JsonPropertyName("schema")]
    public string Schema { get; set; } = string.Empty;

    [JsonPropertyName("version")]
    public int Version { get; set; }

    [JsonPropertyName("handoffId")]
    public string HandoffId { get; set; } = string.Empty;

    [JsonPropertyName("generatedAt")]
    public string GeneratedAt { get; set; } = string.Empty;

    [JsonPropertyName("site")]
    public HandoffSiteMetadata? Site { get; set; }

    [JsonPropertyName("scope")]
    public HandoffScope? Scope { get; set; }

    [JsonPropertyName("summary")]
    public HandoffSummary? Summary { get; set; }

    [JsonPropertyName("issues")]
    public List<HandoffIssue> Issues { get; set; } = new();

    [JsonPropertyName("recentServiceHistory")]
    public List<HandoffServiceHistoryEntry> RecentServiceHistory { get; set; } = new();

    [JsonPropertyName("sandboxMode")]
    public bool SandboxMode { get; set; }
}

public sealed class HandoffSiteMetadata
{
    [JsonPropertyName("deploymentName")]
    public string DeploymentName { get; set; } = string.Empty;

    [JsonPropertyName("oscarVersion")]
    public string OscarVersion { get; set; } = string.Empty;

    [JsonPropertyName("nodeId")]
    public string NodeId { get; set; } = string.Empty;

    [JsonPropertyName("totalLanes")]
    public int TotalLanes { get; set; }

    [JsonPropertyName("onlineLanes")]
    public int OnlineLanes { get; set; }

    [JsonPropertyName("degradedLanes")]
    public int DegradedLanes { get; set; }
}

public sealed class HandoffScope
{
    [JsonPropertyName("statuses")]
    public List<string> Statuses { get; set; } = new();

    [JsonPropertyName("operationalView")]
    public string? OperationalView { get; set; }

    [JsonPropertyName("filteredIndicatorIds")]
    public List<string>? FilteredIndicatorIds { get; set; }
}

public sealed class HandoffSummary
{
    [JsonPropertyName("totalIssues")]
    public int TotalIssues { get; set; }

    [JsonPropertyName("critical")]
    public int Critical { get; set; }

    [JsonPropertyName("maintenance")]
    public int Maintenance { get; set; }

    [JsonPropertyName("advisory")]
    public int Advisory { get; set; }

    [JsonPropertyName("targetsNeedingService")]
    public int TargetsNeedingService { get; set; }
}

public sealed class HandoffIssueAck
{
    [JsonPropertyName("action")]
    public string? Action { get; set; }

    [JsonPropertyName("byUser")]
    public string? ByUser { get; set; }

    [JsonPropertyName("at")]
    public string? At { get; set; }

    [JsonPropertyName("until")]
    public string? Until { get; set; }

    [JsonPropertyName("note")]
    public string? Note { get; set; }

    [JsonPropertyName("baselineRate")]
    public double? BaselineRate { get; set; }

    [JsonPropertyName("rearmCount")]
    public int RearmCount { get; set; }
}

public sealed class HandoffIssue
{
    [JsonPropertyName("indicatorId")]
    public string IndicatorId { get; set; } = string.Empty;

    [JsonPropertyName("targetUid")]
    public string TargetUid { get; set; } = string.Empty;

    [JsonPropertyName("targetLabel")]
    public string TargetLabel { get; set; } = string.Empty;

    [JsonPropertyName("domain")]
    public string Domain { get; set; } = string.Empty;

    [JsonPropertyName("subsystemType")]
    public string SubsystemType { get; set; } = string.Empty;

    [JsonPropertyName("equipmentFamily")]
    public string? EquipmentFamily { get; set; }

    [JsonPropertyName("dtcCode")]
    public string DtcCode { get; set; } = string.Empty;

    [JsonPropertyName("ruleId")]
    public string RuleId { get; set; } = string.Empty;

    [JsonPropertyName("ruleVersion")]
    public string RuleVersion { get; set; } = string.Empty;

    [JsonPropertyName("severity")]
    public string Severity { get; set; } = string.Empty;

    [JsonPropertyName("state")]
    public string State { get; set; } = string.Empty;

    [JsonPropertyName("observedText")]
    public string ObservedText { get; set; } = string.Empty;

    [JsonPropertyName("operatorImpact")]
    public string? OperatorImpact { get; set; }

    [JsonPropertyName("metrics")]
    public Dictionary<string, JsonElement>? Metrics { get; set; }

    [JsonPropertyName("possibleCauses")]
    public List<string> PossibleCauses { get; set; } = new();

    [JsonPropertyName("recommendedChecks")]
    public List<string> RecommendedChecks { get; set; } = new();

    [JsonPropertyName("firstSeenAt")]
    public string? FirstSeenAt { get; set; }

    [JsonPropertyName("lastSeenAt")]
    public string? LastSeenAt { get; set; }

    [JsonPropertyName("occurrenceCount")]
    public int OccurrenceCount { get; set; }

    [JsonPropertyName("ack")]
    public HandoffIssueAck? Ack { get; set; }
}

public sealed class HandoffServiceHistoryEntry
{
    [JsonPropertyName("annotationId")]
    public string? AnnotationId { get; set; }

    [JsonPropertyName("scopeType")]
    public string? ScopeType { get; set; }

    [JsonPropertyName("targetUid")]
    public string? TargetUid { get; set; }

    [JsonPropertyName("targetLabel")]
    public string? TargetLabel { get; set; }

    [JsonPropertyName("serviceTimeUtc")]
    public string? ServiceTimeUtc { get; set; }

    [JsonPropertyName("category")]
    public string? Category { get; set; }

    [JsonPropertyName("summary")]
    public string? Summary { get; set; }

    [JsonPropertyName("author")]
    public string? Author { get; set; }

    [JsonPropertyName("linkedIndicatorIds")]
    public List<string>? LinkedIndicatorIds { get; set; }
}

public sealed class ServiceReceipt
{
    [JsonPropertyName("schema")]
    public string Schema { get; set; } = OscarProtocol.ReceiptSchema;

    [JsonPropertyName("version")]
    public int Version { get; set; } = OscarProtocol.Version;

    [JsonPropertyName("receiptId")]
    public string ReceiptId { get; set; } = string.Empty;

    [JsonPropertyName("sourceSystem")]
    public string SourceSystem { get; set; } = string.Empty;

    [JsonPropertyName("handoffId")]
    public string? HandoffId { get; set; }

    [JsonPropertyName("completedAt")]
    public string? CompletedAt { get; set; }

    [JsonPropertyName("technician")]
    public string? Technician { get; set; }

    [JsonPropertyName("entries")]
    public List<ServiceReceiptEntry> Entries { get; set; } = new();
}

public sealed class ServiceReceiptEntry
{
    [JsonPropertyName("indicatorId")]
    public string? IndicatorId { get; set; }

    [JsonPropertyName("targetUid")]
    public string? TargetUid { get; set; }

    [JsonPropertyName("targetLabel")]
    public string? TargetLabel { get; set; }

    [JsonPropertyName("dtcCode")]
    public string? DtcCode { get; set; }

    [JsonPropertyName("externalTicketId")]
    public string? ExternalTicketId { get; set; }

    [JsonPropertyName("serviceCategory")]
    public string ServiceCategory { get; set; } = "OTHER";

    [JsonPropertyName("workPerformed")]
    public string WorkPerformed { get; set; } = string.Empty;

    [JsonPropertyName("partsReplaced")]
    public List<string>? PartsReplaced { get; set; }

    [JsonPropertyName("resolutionAction")]
    public string ResolutionAction { get; set; } = "RESOLVE";

    [JsonPropertyName("serviceTimestamp")]
    public string? ServiceTimestamp { get; set; }
}

public sealed record VerifiedHandoffResult(
    bool Valid,
    bool PinnedKeyMatched,
    string KeyId,
    string KeyFingerprintSha256,
    string PublicKeyB64,
    string PublicKeyPem,
    string PayloadSha256,
    bool SandboxMode,
    MaintenanceHandoffPayload Payload,
    QrTransportMetadata? Transport = null);

public static class OscarHandoffReceiver
{
    private static readonly Regex Hex64Regex = new(@"^[0-9a-f]{64}$", RegexOptions.Compiled);
    private static readonly Regex KeyIdRegex = new(@"^[0-9a-f]{8,64}$", RegexOptions.Compiled);
    private static readonly Regex Base64UrlRegex = new(@"^[A-Za-z0-9_-]+$", RegexOptions.Compiled);
    private static readonly Regex PemBlockRegex = new(
        @"-----BEGIN PUBLIC KEY-----[\s\S]*?-----END PUBLIC KEY-----",
        RegexOptions.Compiled);

    private static readonly Dictionary<string, string> CategoryAliases = new(StringComparer.Ordinal)
    {
        ["HARDWARE_REPLACE"] = "HARDWARE_REPLACE",
        ["HARDWARE"] = "HARDWARE_REPLACE",
        ["REPAIR"] = "HARDWARE_REPLACE",
        ["REPLACE"] = "HARDWARE_REPLACE",
        ["REPLACEMENT"] = "HARDWARE_REPLACE",
        ["PART_REPLACEMENT"] = "HARDWARE_REPLACE",
        ["PARTS_REPLACEMENT"] = "HARDWARE_REPLACE",
        ["PARTS_REPLACED"] = "HARDWARE_REPLACE",
        ["PMT_REPLACEMENT"] = "HARDWARE_REPLACE",
        ["DETECTOR_REPLACEMENT"] = "HARDWARE_REPLACE",
        ["COMPONENT_REPLACE"] = "HARDWARE_REPLACE",
        ["CALIBRATION"] = "CALIBRATION",
        ["CAL"] = "CALIBRATION",
        ["RECALIBRATION"] = "CALIBRATION",
        ["GAIN_ALIGNMENT"] = "CALIBRATION",
        ["DETECTOR_CALIBRATION"] = "CALIBRATION",
        ["CLEANING_ALIGNMENT"] = "CLEANING_ALIGNMENT",
        ["CLEANING"] = "CLEANING_ALIGNMENT",
        ["ALIGNMENT"] = "CLEANING_ALIGNMENT",
        ["OPTICS"] = "CLEANING_ALIGNMENT",
        ["OPTICS_CLEANING"] = "CLEANING_ALIGNMENT",
        ["SENSOR_ALIGNMENT"] = "CLEANING_ALIGNMENT",
        ["CLEAN_AND_ALIGN"] = "CLEANING_ALIGNMENT",
        ["NETWORK_FIX"] = "NETWORK_FIX",
        ["NETWORK"] = "NETWORK_FIX",
        ["NETWORKING"] = "NETWORK_FIX",
        ["UPLINK"] = "NETWORK_FIX",
        ["SWITCH"] = "NETWORK_FIX",
        ["CABLING"] = "NETWORK_FIX",
        ["SWITCH_FIX"] = "NETWORK_FIX",
        ["COMMS_FIX"] = "NETWORK_FIX",
        ["FIRMWARE_UPDATE"] = "FIRMWARE_UPDATE",
        ["FIRMWARE"] = "FIRMWARE_UPDATE",
        ["SOFTWARE"] = "FIRMWARE_UPDATE",
        ["SOFTWARE_UPDATE"] = "FIRMWARE_UPDATE",
        ["PATCH"] = "FIRMWARE_UPDATE",
        ["CONFIG"] = "FIRMWARE_UPDATE",
        ["CONFIG_UPDATE"] = "FIRMWARE_UPDATE",
        ["OTHER"] = "OTHER",
        ["GENERAL"] = "OTHER",
        ["INSPECTION"] = "OTHER",
        ["PARTS_ORDERED"] = "OTHER",
        ["DEFERRED"] = "OTHER",
        ["TRIAGE"] = "OTHER",
        ["MONITORING"] = "OTHER",
    };

    public static string Base64UrlEncode(ReadOnlySpan<byte> bytes)
        => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public static byte[] Base64UrlDecode(string value)
    {
        if (string.IsNullOrEmpty(value) || value.Length % 4 == 1 || !Base64UrlRegex.IsMatch(value))
        {
            throw new OscarHandoffException("Invalid unpadded RFC 4648 base64url string.");
        }
        string padded = value.Replace('-', '+').Replace('_', '/');
        padded = (padded.Length % 4) switch
        {
            2 => padded + "==",
            3 => padded + "=",
            _ => padded,
        };
        byte[] decoded = Convert.FromBase64String(padded);
        if (!string.Equals(Base64UrlEncode(decoded), value, StringComparison.Ordinal))
        {
            throw new OscarHandoffException("Non-canonical base64url encoding.");
        }
        return decoded;
    }

    public static string RawPublicKeyB64ToSpkiPem(string publicKeyB64)
    {
        byte[] spkiDer = BuildSpkiDer(publicKeyB64);
        string b64 = Convert.ToBase64String(spkiDer);
        var sb = new StringBuilder();
        sb.Append("-----BEGIN PUBLIC KEY-----\n");
        for (int i = 0; i < b64.Length; i += 64)
        {
            sb.Append(b64.AsSpan(i, Math.Min(64, b64.Length - i))).Append('\n');
        }
        sb.Append("-----END PUBLIC KEY-----\n");
        return sb.ToString();
    }

    public static string SpkiPemToRawPublicKeyB64(string pem)
    {
        if (string.IsNullOrWhiteSpace(pem) || !pem.Contains("-----BEGIN PUBLIC KEY-----", StringComparison.Ordinal))
        {
            throw new OscarHandoffException("Expected an X.509 SPKI PEM public key.");
        }
        MatchCollection matches = PemBlockRegex.Matches(pem);
        if (matches.Count != 1)
        {
            throw new OscarHandoffException($"Expected exactly one SPKI PEM block (found {matches.Count}).");
        }
        string body = matches[0].Value
            .Replace("-----BEGIN PUBLIC KEY-----", string.Empty, StringComparison.Ordinal)
            .Replace("-----END PUBLIC KEY-----", string.Empty, StringComparison.Ordinal);
        body = Regex.Replace(body, @"\s+", string.Empty);
        byte[] der = Convert.FromBase64String(body);
        if (der.Length != 44 || !der.AsSpan(0, 12).SequenceEqual(OscarProtocol.Ed25519SpkiPrefix))
        {
            throw new OscarHandoffException("SPKI PEM is not a valid 44-byte Ed25519 SubjectPublicKeyInfo key.");
        }
        return Base64UrlEncode(der.AsSpan(12, 32));
    }

    public static string ComputeSpkiKeyFingerprintSha256(string keyOrFingerprint)
    {
        if (string.IsNullOrWhiteSpace(keyOrFingerprint))
        {
            throw new OscarHandoffException("Trusted public key or fingerprint must be non-empty.");
        }
        string trimmed = keyOrFingerprint.Trim();
        if (trimmed.Contains("-----BEGIN PUBLIC KEY-----", StringComparison.Ordinal))
        {
            string rawB64 = SpkiPemToRawPublicKeyB64(trimmed);
            return Sha256HexLower(BuildSpkiDer(rawB64));
        }
        if (Regex.IsMatch(trimmed, @"^[0-9a-fA-F]{64}$"))
        {
            return trimmed.ToLowerInvariant();
        }
        return Sha256HexLower(BuildSpkiDer(trimmed));
    }

    public static string NormalizeServiceCategory(string category)
    {
        if (string.IsNullOrWhiteSpace(category))
        {
            throw new OscarHandoffException("serviceCategory is required.");
        }
        string normalizedKey = Regex.Replace(category.Trim().ToUpperInvariant(), @"[\s/-]+", "_");
        if (!CategoryAliases.TryGetValue(normalizedKey, out string? canonical))
        {
            throw new OscarHandoffException(
                $"Unknown serviceCategory '{category}'. Allowed: {string.Join(", ", OscarProtocol.CanonicalServiceCategories)}.");
        }
        return canonical;
    }

    /// <summary>
    /// Parses a JSON Maintenance Handoff envelope (file or REST body) and cryptographically verifies it.
    /// </summary>
    public static VerifiedHandoffResult ParseAndVerifyHandoffJson(
        string json,
        IEd25519Verifier verifier,
        IEnumerable<string>? trustedPublicKeys = null)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            throw new OscarHandoffException("Handoff JSON input is empty.");
        }
        MaintenanceHandoffEnvelope envelope = JsonSerializer.Deserialize<MaintenanceHandoffEnvelope>(
            json,
            OscarProtocol.JsonOptions)
            ?? throw new OscarHandoffException("Handoff JSON deserialized to null.");
        return VerifyHandoffEnvelope(envelope, verifier, trustedPublicKeys);
    }

    /// <summary>
    /// Decodes 1..32 outbound OSCAR-MH:1: QR frames (in any order) and verifies the Ed25519 handoff envelope.
    /// </summary>
    public static VerifiedHandoffResult DecodeAndVerifyHandoffQr(
        IEnumerable<string> qrFrames,
        IEd25519Verifier verifier,
        IEnumerable<string>? trustedPublicKeys = null)
    {
        var collector = new QrFrameCollector(OscarProtocol.HandoffQrPrefix);
        int count = 0;
        foreach (string frame in qrFrames)
        {
            if (string.IsNullOrEmpty(frame))
            {
                continue;
            }
            collector.AddFrame(frame);
            count++;
        }
        if (count == 0)
        {
            throw new OscarHandoffException("No QR frames supplied.");
        }

        (byte[] jsonBytes, QrTransportMetadata transport) = collector.AssembleBytes();
        string jsonText = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true)
            .GetString(jsonBytes);
        VerifiedHandoffResult verified = ParseAndVerifyHandoffJson(jsonText, verifier, trustedPublicKeys);
        return verified with { Transport = transport };
    }

    /// <summary>
    /// Overload accepting a newline-delimited QR transport string (never trims Base45 spaces).
    /// </summary>
    public static VerifiedHandoffResult DecodeAndVerifyHandoffQr(
        string qrTransport,
        IEd25519Verifier verifier,
        IEnumerable<string>? trustedPublicKeys = null)
    {
        string[] lines = qrTransport.Split(new[] { "\r\n", "\n", "\r" }, StringSplitOptions.RemoveEmptyEntries);
        return DecodeAndVerifyHandoffQr(lines, verifier, trustedPublicKeys);
    }

    public static VerifiedHandoffResult VerifyHandoffEnvelope(
        MaintenanceHandoffEnvelope envelope,
        IEd25519Verifier verifier,
        IEnumerable<string>? trustedPublicKeys = null)
    {
        if (envelope is null) throw new ArgumentNullException(nameof(envelope));
        if (verifier is null) throw new ArgumentNullException(nameof(verifier));

        if (!string.Equals(envelope.Schema, OscarProtocol.HandoffSchema, StringComparison.Ordinal))
        {
            throw new OscarHandoffException($"Unexpected envelope schema '{envelope.Schema}'.");
        }
        if (envelope.Version != OscarProtocol.Version)
        {
            throw new OscarHandoffException($"Unsupported envelope version {envelope.Version}.");
        }
        if (!string.Equals(envelope.PayloadEncoding, OscarProtocol.PayloadEncoding, StringComparison.Ordinal))
        {
            throw new OscarHandoffException($"Unsupported payloadEncoding '{envelope.PayloadEncoding}'.");
        }
        if (!Hex64Regex.IsMatch(envelope.PayloadSha256 ?? string.Empty))
        {
            throw new OscarHandoffException("payloadSha256 must be a 64-character lowercase hex digest.");
        }

        MaintenanceHandoffSignature sig = envelope.Signature
            ?? throw new OscarHandoffException("Envelope signature is required.");
        if (!string.Equals(sig.Algorithm, "Ed25519", StringComparison.Ordinal))
        {
            throw new OscarHandoffException($"Unsupported signature algorithm '{sig.Algorithm}'.");
        }
        if (!Hex64Regex.IsMatch(sig.KeyFingerprintSha256 ?? string.Empty))
        {
            throw new OscarHandoffException("signature.keyFingerprintSha256 must be a 64-character lowercase hex digest.");
        }
        if (!KeyIdRegex.IsMatch(sig.KeyId ?? string.Empty))
        {
            throw new OscarHandoffException("signature.keyId must be an 8..64 character lowercase hex prefix.");
        }

        // Step 1: Decode exact signed payload bytes
        byte[] payloadBytes = Base64UrlDecode(envelope.PayloadB64);
        if (payloadBytes.Length > OscarProtocol.MaxDecompressedBytes)
        {
            throw new OscarHandoffException(
                $"Decoded payloadB64 ({payloadBytes.Length} bytes) exceeds {OscarProtocol.MaxDecompressedBytes} byte limit.");
        }

        // Step 2: Constant-time SHA-256 verification of payloadBytes
        string computedPayloadSha256 = Sha256HexLower(payloadBytes);
        if (!FixedTimeStringEquals(computedPayloadSha256, envelope.PayloadSha256!))
        {
            throw new OscarHandoffException("Payload SHA-256 digest mismatch.");
        }

        // Step 3: Reconstruct 44-byte X.509 SPKI DER & verify fingerprint + keyId prefix
        byte[] spkiDer = BuildSpkiDer(sig.PublicKeyB64);
        byte[] rawPublicKey = spkiDer[12..];
        string computedFingerprint = Sha256HexLower(spkiDer);
        if (!FixedTimeStringEquals(computedFingerprint, sig.KeyFingerprintSha256!))
        {
            throw new OscarHandoffException("Ed25519 public key SPKI SHA-256 fingerprint mismatch.");
        }
        if (!computedFingerprint.StartsWith(sig.KeyId!, StringComparison.Ordinal))
        {
            throw new OscarHandoffException($"signature.keyId ({sig.KeyId}) is not a prefix of keyFingerprintSha256.");
        }

        // Step 4: Enforce pinned site public keys if supplied
        bool pinnedKeyMatched = false;
        if (trustedPublicKeys is not null)
        {
            List<string> trustedFps = NormalizeTrustedKeys(trustedPublicKeys);
            if (trustedFps.Count == 0)
            {
                throw new OscarHandoffException("trustedPublicKeys was supplied but empty; failing closed.");
            }
            pinnedKeyMatched = trustedFps.Any(fp => FixedTimeStringEquals(fp, computedFingerprint));
            if (!pinnedKeyMatched)
            {
                throw new OscarHandoffException(
                    $"Untrusted signing key: keyFingerprintSha256 ({computedFingerprint}) did not match any pinned site key.");
            }
        }

        // Step 5: Verify Ed25519 signature over exact payloadBytes
        byte[] signatureBytes = Base64UrlDecode(sig.SignatureB64);
        if (signatureBytes.Length != 64)
        {
            throw new OscarHandoffException($"Ed25519 signature must be 64 bytes (got {signatureBytes.Length}).");
        }
        if (!verifier.Verify(rawPublicKey, payloadBytes, signatureBytes))
        {
            throw new OscarHandoffException("Ed25519 signature verification failed.");
        }

        // Step 6: Strict UTF-8 decode & inner payload schema validation
        string payloadJson = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true)
            .GetString(payloadBytes);
        MaintenanceHandoffPayload payload = JsonSerializer.Deserialize<MaintenanceHandoffPayload>(
            payloadJson,
            OscarProtocol.JsonOptions)
            ?? throw new OscarHandoffException("Verified payload deserialized to null.");

        if (!string.Equals(payload.Schema, OscarProtocol.HandoffSchema, StringComparison.Ordinal)
            || payload.Version != OscarProtocol.Version)
        {
            throw new OscarHandoffException(
                $"Inner payload schema/version mismatch: got {payload.Schema} v{payload.Version}.");
        }
        if (payload.Issues is null)
        {
            throw new OscarHandoffException("Verified handoff payload is missing required issues array.");
        }

        return new VerifiedHandoffResult(
            Valid: true,
            PinnedKeyMatched: pinnedKeyMatched,
            KeyId: sig.KeyId!,
            KeyFingerprintSha256: computedFingerprint,
            PublicKeyB64: sig.PublicKeyB64,
            PublicKeyPem: RawPublicKeyB64ToSpkiPem(sig.PublicKeyB64),
            PayloadSha256: computedPayloadSha256,
            SandboxMode: payload.SandboxMode,
            Payload: payload);
    }

    /// <summary>
    /// Validates a ServiceReceipt and encodes it into 1..32 inbound OSCAR-SR:1: QR Alphanumeric frames.
    /// </summary>
    public static IReadOnlyList<string> EncodeServiceReceiptQrFrames(
        ServiceReceipt receipt,
        int maxChunkChars = OscarProtocol.MaxQrChunkChars)
    {
        if (receipt is null) throw new ArgumentNullException(nameof(receipt));
        if (maxChunkChars < 1 || maxChunkChars > OscarProtocol.MaxQrChunkChars)
        {
            throw new OscarHandoffException($"maxChunkChars must be 1..{OscarProtocol.MaxQrChunkChars}.");
        }

        ServiceReceipt normalized = ValidateAndNormalizeReceipt(receipt);
        byte[] utf8 = JsonSerializer.SerializeToUtf8Bytes(normalized, OscarProtocol.JsonOptions);
        if (utf8.Length > OscarProtocol.MaxDecompressedBytes)
        {
            throw new OscarHandoffException(
                $"Service receipt ({utf8.Length} bytes) exceeds {OscarProtocol.MaxDecompressedBytes} byte limit.");
        }

        byte[] compressed;
        using (var ms = new MemoryStream())
        {
            using (var zlib = new ZLibStream(ms, CompressionLevel.SmallestSize, leaveOpen: true))
            {
                zlib.Write(utf8, 0, utf8.Length);
            }
            compressed = ms.ToArray();
        }
        if (compressed.Length > OscarProtocol.MaxCompressedBytes)
        {
            throw new OscarHandoffException(
                $"Compressed service receipt ({compressed.Length} bytes) exceeds {OscarProtocol.MaxCompressedBytes} byte limit.");
        }

        string msgId = Convert.ToHexString(SHA256.HashData(compressed))[..8];
        string encoded = Base45.Encode(compressed);
        int total = Math.Max(1, (encoded.Length + maxChunkChars - 1) / maxChunkChars);
        if (total > OscarProtocol.MaxQrFrames)
        {
            throw new OscarHandoffException(
                $"Service receipt requires {total} QR frames, exceeding maximum {OscarProtocol.MaxQrFrames}.");
        }

        var frames = new List<string>(total);
        for (int i = 0; i < total; i++)
        {
            int start = i * maxChunkChars;
            int len = Math.Min(maxChunkChars, encoded.Length - start);
            frames.Add($"{OscarProtocol.ReceiptQrPrefix}{i + 1}/{total}/{msgId}:{encoded.Substring(start, len)}");
        }
        return frames;
    }

    public static (ServiceReceipt Receipt, QrTransportMetadata Transport) DecodeServiceReceiptQrFrames(
        IEnumerable<string> qrFrames)
    {
        var collector = new QrFrameCollector(OscarProtocol.ReceiptQrPrefix);
        int count = 0;
        foreach (string frame in qrFrames)
        {
            if (string.IsNullOrEmpty(frame)) continue;
            collector.AddFrame(frame);
            count++;
        }
        if (count == 0)
        {
            throw new OscarHandoffException("No QR frames supplied.");
        }

        (byte[] jsonBytes, QrTransportMetadata transport) = collector.AssembleBytes();
        ServiceReceipt receipt = JsonSerializer.Deserialize<ServiceReceipt>(jsonBytes, OscarProtocol.JsonOptions)
            ?? throw new OscarHandoffException("Decoded service receipt is null.");
        return (ValidateAndNormalizeReceipt(receipt), transport);
    }

    private static ServiceReceipt ValidateAndNormalizeReceipt(ServiceReceipt input)
    {
        if (!string.Equals(input.Schema, OscarProtocol.ReceiptSchema, StringComparison.Ordinal)
            || input.Version != OscarProtocol.Version)
        {
            throw new OscarHandoffException(
                $"Service receipt schema/version must be {OscarProtocol.ReceiptSchema} v{OscarProtocol.Version}.");
        }
        if (string.IsNullOrWhiteSpace(input.SourceSystem))
        {
            throw new OscarHandoffException("Service receipt sourceSystem is required.");
        }
        if (input.Entries is null || input.Entries.Count == 0)
        {
            throw new OscarHandoffException("Service receipt must contain at least one entry.");
        }

        string receiptId = string.IsNullOrWhiteSpace(input.ReceiptId)
            ? $"rcpt-{Guid.NewGuid():D}"
            : input.ReceiptId.Trim();

        var normalizedEntries = new List<ServiceReceiptEntry>(input.Entries.Count);
        for (int i = 0; i < input.Entries.Count; i++)
        {
            ServiceReceiptEntry entry = input.Entries[i]
                ?? throw new OscarHandoffException($"entries[{i}] cannot be null.");

            string action = (entry.ResolutionAction ?? string.Empty).Trim().ToUpperInvariant();
            if (!OscarProtocol.AllowedResolutionActions.Contains(action))
            {
                throw new OscarHandoffException($"entries[{i}].resolutionAction '{entry.ResolutionAction}' is invalid.");
            }
            string category = NormalizeServiceCategory(entry.ServiceCategory);
            if (string.IsNullOrWhiteSpace(entry.WorkPerformed))
            {
                throw new OscarHandoffException($"entries[{i}].workPerformed must be non-empty.");
            }

            bool hasIndicator = !string.IsNullOrWhiteSpace(entry.IndicatorId);
            bool hasTarget = !string.IsNullOrWhiteSpace(entry.TargetUid) || !string.IsNullOrWhiteSpace(entry.TargetLabel);
            bool hasDtc = !string.IsNullOrWhiteSpace(entry.DtcCode);
            bool validLookup = hasIndicator || (hasTarget && hasDtc) || (action == "ANNOTATION_ONLY" && hasTarget);
            if (!validLookup)
            {
                throw new OscarHandoffException(
                    $"entries[{i}] must include indicatorId OR (targetUid/targetLabel + dtcCode).");
            }

            List<string>? parts = entry.PartsReplaced?
                .Where(p => !string.IsNullOrWhiteSpace(p))
                .Select(p => p.Trim())
                .ToList();

            normalizedEntries.Add(new ServiceReceiptEntry
            {
                IndicatorId = string.IsNullOrWhiteSpace(entry.IndicatorId) ? null : entry.IndicatorId.Trim(),
                TargetUid = string.IsNullOrWhiteSpace(entry.TargetUid) ? null : entry.TargetUid.Trim(),
                TargetLabel = string.IsNullOrWhiteSpace(entry.TargetLabel) ? null : entry.TargetLabel.Trim(),
                DtcCode = string.IsNullOrWhiteSpace(entry.DtcCode) ? null : entry.DtcCode.Trim(),
                ExternalTicketId = string.IsNullOrWhiteSpace(entry.ExternalTicketId) ? null : entry.ExternalTicketId.Trim(),
                ServiceCategory = category,
                WorkPerformed = entry.WorkPerformed.Trim(),
                PartsReplaced = parts is { Count: > 0 } ? parts : null,
                ResolutionAction = action,
                ServiceTimestamp = string.IsNullOrWhiteSpace(entry.ServiceTimestamp) ? null : entry.ServiceTimestamp.Trim(),
            });
        }

        return new ServiceReceipt
        {
            Schema = OscarProtocol.ReceiptSchema,
            Version = OscarProtocol.Version,
            ReceiptId = receiptId,
            SourceSystem = input.SourceSystem.Trim(),
            HandoffId = string.IsNullOrWhiteSpace(input.HandoffId) ? null : input.HandoffId.Trim(),
            CompletedAt = string.IsNullOrWhiteSpace(input.CompletedAt) ? null : input.CompletedAt.Trim(),
            Technician = string.IsNullOrWhiteSpace(input.Technician) ? null : input.Technician.Trim(),
            Entries = normalizedEntries,
        };
    }

    private static byte[] BuildSpkiDer(string publicKeyB64)
    {
        byte[] raw = Base64UrlDecode(publicKeyB64);
        if (raw.Length != 32)
        {
            throw new OscarHandoffException($"Ed25519 raw public key must be 32 bytes (got {raw.Length}).");
        }
        var spki = new byte[44];
        OscarProtocol.Ed25519SpkiPrefix.CopyTo(spki, 0);
        raw.CopyTo(spki, 12);
        return spki;
    }

    private static List<string> NormalizeTrustedKeys(IEnumerable<string> trustedPublicKeys)
    {
        var result = new List<string>();
        foreach (string item in trustedPublicKeys)
        {
            if (string.IsNullOrWhiteSpace(item))
            {
                throw new OscarHandoffException("Every trustedPublicKeys entry must be non-empty.");
            }
            string trimmed = item.Trim();
            if (trimmed.Contains("-----BEGIN PUBLIC KEY-----", StringComparison.Ordinal))
            {
                MatchCollection matches = PemBlockRegex.Matches(trimmed);
                if (matches.Count == 0)
                {
                    throw new OscarHandoffException("Malformed SPKI PEM block in trustedPublicKeys.");
                }
                foreach (Match match in matches)
                {
                    result.Add(ComputeSpkiKeyFingerprintSha256(match.Value));
                }
            }
            else
            {
                result.Add(ComputeSpkiKeyFingerprintSha256(trimmed));
            }
        }
        return result;
    }

    private static string Sha256HexLower(ReadOnlySpan<byte> data)
        => Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();

    private static bool FixedTimeStringEquals(string left, string right)
    {
        if (left.Length != right.Length) return false;
        return CryptographicOperations.FixedTimeEquals(
            Encoding.UTF8.GetBytes(left),
            Encoding.UTF8.GetBytes(right));
    }
}
