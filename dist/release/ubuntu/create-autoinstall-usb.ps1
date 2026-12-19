[CmdletBinding()]
param(
    [switch]$Gui,
    [switch]$Tui,
    [switch]$ListDrives,
    [switch]$Help,
    [string]$IsoPath,
    [string]$OfflineBundlePath,
    [int]$DiskNumber = -1,
    [string]$Hostname = 'oscar-host',
    [string]$Username = 'oscaradmin',
    [string]$PasswordHash = '',
    [string]$PasswordFile = '',
    [string]$LuksPassphraseFile = '',
    [switch]$RequireSudoPassword,
    [switch]$SshKeysOnly,
    [string[]]$SshKeyFile = @(),
    [string]$OscarAdminPassword = '',
    [string]$OscarAdminPasswordFile = '',
    [string]$OscarAdminPasswordHash = '',
    [string]$LanesFile = '',
    [switch]$AutoInitOscar,
    [string]$SeedDirectory = '',
    [string[]]$SeedFile = @(),
    [string]$WifiSsid = '',
    [string]$WifiPasswordFile = '',
    [ValidateSet('wpa2-psk', 'wpa3-sae', 'open')][string]$WifiSecurity = 'wpa2-psk',
    [string]$WifiCountry = 'US',
    [switch]$WifiHidden,
    [string]$OneSheetPdfPath = '',
    [switch]$NoOneSheetPdf,
    [string]$ConfirmToken = '',
    [string]$RenderUserDataOnly = '',
    [string]$RenderOneSheetPdfOnly = '',
    [string]$TestOscarPbkdf2Only = '',
    [ValidateSet('server', 'desktop')][string]$InstallProfile = 'server',
    [string]$OperatorUser = 'oscarop',
    [string]$OperatorPasswordFile = '',
    [string]$OperatorPasswordHash = '',
    [string]$PatchGrubCfgOnly = '',
    [switch]$AllowVirtualDisk,
    [switch]$Download,
    [ValidateSet('26.04', '24.04')][string]$UbuntuVersion = '26.04',
    [ValidateSet('en', 'es', 'fr', 'el', 'zh', 'hi', 'ar', 'bn', 'pt', 'ru', 'ur')][string]$TargetLanguage = 'en',
    [string]$KeyboardLayout = 'us',
    [string]$Timezone = 'UTC',
    [string]$HandoverHtmlPath = '',
    [switch]$NoHandoverHtml,
    [switch]$LegacyGui,
    [string]$ProgressLogPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$WinLibHelperPath = Join-Path $PSScriptRoot 'oscar-installer-win-lib.ps1'
if (Test-Path -LiteralPath $WinLibHelperPath -PathType Leaf) {
    . $WinLibHelperPath
    Enable-OscarEnterpriseNetworking
}

function Invoke-OscarSha512Crypt([string]$Password, [string]$Salt = '') {
    if (Get-Command ConvertTo-OscarSha512CryptPure -ErrorAction SilentlyContinue) {
        return (ConvertTo-OscarSha512CryptPure -Password $Password -Salt $Salt)
    }
    throw 'oscar-installer-win-lib.ps1 is required for pure-PowerShell SHA-512 password hashing.'
}

function Invoke-OscarPbkdf2Credential([string]$Password) {
    if ([string]::IsNullOrEmpty($Password) -or $Password.Length -lt 14) {
        throw 'Initial OSCAR Web administrator password must contain at least 14 characters.'
    }
    $salt = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($salt) } finally { $rng.Dispose() }
    $pwBytes = $Utf8NoBom.GetBytes($Password)
    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($pwBytes, $salt, 310000, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try { $dk = $kdf.GetBytes(32) } finally { $kdf.Dispose() }
    return ('# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:' + [Convert]::ToBase64String($salt) + ':' + [Convert]::ToBase64String($dk))
}

function Initialize-OscarOneSheetPdfWriter {
    if ('OscarOneSheetPdfWriter' -as [type]) { return $true }
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

public sealed class OscarOneSheetSpec {
    public string Hostname;
    public string Username;
    public string LinuxPasswordPlain;
    public bool LinuxPasswordHashedOnly;
    public bool RequireSudoPassword;
    public string LuksPassphrase;
    public bool SshKeysOnly;
    public string[] SshKeys;
    public string OscarWebPasswordPlain;
    public bool OscarWebPasswordHashedOnly;
    public bool AutoInitOscar;
    public string IsoPath;
    public string BundlePath;
    public string BundleSha256;
    public string LanesFile;
    public string SeedDir;
    public string[] SeedFiles;
    public string TargetDesc;
    public string GeneratedUtc;
    public string GeneratedLocal;
    public string[] BundledManuals;
    public string InstallProfile;
    public string OperatorUser;
    public string OperatorPasswordPlain;
    public bool OperatorPasswordHashedOnly;

    public OscarOneSheetSpec() {
        Hostname = "oscar-host";
        Username = "oscaradmin";
        LinuxPasswordPlain = "";
        LuksPassphrase = "";
        SshKeys = new string[0];
        OscarWebPasswordPlain = "";
        IsoPath = "";
        BundlePath = "";
        BundleSha256 = "";
        LanesFile = "";
        SeedDir = "";
        SeedFiles = new string[0];
        TargetDesc = "Removable USB Drive";
        GeneratedUtc = "";
        GeneratedLocal = "";
        BundledManuals = new string[0];
        InstallProfile = "server";
        OperatorUser = "oscarop";
        OperatorPasswordPlain = "";
        OperatorPasswordHashedOnly = false;
    }
}

public static class OscarOneSheetPdfWriter {
    private static readonly CultureInfo Inv = CultureInfo.InvariantCulture;

    private static string ToAscii(string val) {
        if (string.IsNullOrEmpty(val)) return "";
        StringBuilder sb = new StringBuilder(val.Length);
        for (int i = 0; i < val.Length; i++) {
            char c = val[i];
            if (c == '\u2014') { sb.Append("--"); continue; }
            if (c == '\u2013') { sb.Append('-'); continue; }
            if (c == '\u2018' || c == '\u2019') { sb.Append('\''); continue; }
            if (c == '\u201c' || c == '\u201d') { sb.Append('"'); continue; }
            if (c == '\u2022') { sb.Append('*'); continue; }
            if (c == '\u00a0') { sb.Append(' '); continue; }
            sb.Append((c >= 32 && c <= 126) ? c : '?');
        }
        return sb.ToString();
    }

    private static string PdfEscape(string s) {
        string a = ToAscii(s);
        return a.Replace("\\", "\\\\").Replace("(", "\\(").Replace(")", "\\)");
    }

    private static List<string> WrapLine(string text, int maxChars, int maxLines) {
        List<string> lines = new List<string>();
        string clean = ToAscii(text).Trim();
        if (clean.Length == 0) {
            lines.Add("-");
            return lines;
        }
        if (clean.Length <= maxChars) {
            lines.Add(clean);
            return lines;
        }
        string remaining = clean;
        while (remaining.Length > 0 && lines.Count < maxLines) {
            if (remaining.Length <= maxChars) {
                lines.Add(remaining);
                remaining = "";
                break;
            }
            int splitAt = remaining.LastIndexOf(' ', maxChars);
            if (splitAt < maxChars / 3) splitAt = maxChars;
            lines.Add(remaining.Substring(0, splitAt).TrimEnd());
            remaining = remaining.Substring(splitAt).TrimStart();
        }
        if (remaining.Length > 0 && lines.Count > 0) {
            string last = lines[lines.Count - 1];
            int keep = Math.Max(1, maxChars - 3);
            if (last.Length > keep) last = last.Substring(0, keep).TrimEnd();
            lines[lines.Count - 1] = last + "...";
        }
        return lines;
    }

    private static string FormatSize(string path) {
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return "";
        long sz = new FileInfo(path).Length;
        if (sz >= 1073741824L) return string.Format(Inv, "{0:0.00} GiB", sz / 1073741824.0);
        if (sz >= 1048576L) return string.Format(Inv, "{0:0.0} MiB", sz / 1048576.0);
        if (sz >= 1024L) return string.Format(Inv, "{0:0.0} KiB", sz / 1024.0);
        return string.Format(Inv, "{0} B", sz);
    }

    private static string ParseSiteNetworkSummary(string path) {
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return "";
        Dictionary<string, string> kv = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        try {
            foreach (string raw in File.ReadAllLines(path)) {
                string line = raw.Trim();
                if (line.Length == 0 || line.StartsWith("#")) continue;
                int eq = line.IndexOf('=');
                if (eq <= 0) continue;
                string k = line.Substring(0, eq).Trim();
                string v = line.Substring(eq + 1).Trim().Trim('"', '\'');
                kv[k] = v;
            }
        } catch {
            return "";
        }
        List<string> parts = new List<string>();
        string pCidr;
        if (kv.TryGetValue("PRIMARY_IP_CIDR", out pCidr) && pCidr.Length > 0) {
            string pNic;
            if (!kv.TryGetValue("PRIMARY_NIC", out pNic) || pNic.Length == 0) pNic = "NIC1";
            string s = "Primary " + pNic + ": " + pCidr;
            string gw;
            if (kv.TryGetValue("PRIMARY_GATEWAY", out gw) && gw.Length > 0) s += " (GW " + gw + ")";
            string dns;
            if (kv.TryGetValue("PRIMARY_DNS", out dns) && dns.Length > 0) s += " DNS " + dns;
            parts.Add(s);
        }
        string sCidr;
        if (kv.TryGetValue("SENSOR_IP_CIDR", out sCidr) && sCidr.Length > 0) {
            string sNic;
            if (!kv.TryGetValue("SENSOR_NIC", out sNic) || sNic.Length == 0) sNic = "NIC2";
            parts.Add("Sensor " + sNic + ": " + sCidr);
        }
        string siteHost;
        if (kv.TryGetValue("OSCAR_SITE_HOSTNAME", out siteHost) && siteHost.Length > 0) {
            parts.Add("Site Host: " + siteHost);
        }
        return string.Join(" | ", parts.ToArray());
    }

    private static string ReadBackupKeySummary(string path) {
        if (string.IsNullOrEmpty(path) || !File.Exists(path)) return "";
        string name = Path.GetFileName(path);
        List<string> nonEmpty = new List<string>();
        try {
            foreach (string raw in File.ReadAllLines(path)) {
                string t = raw.Trim();
                if (t.Length > 0 && !t.StartsWith("#")) nonEmpty.Add(t);
            }
        } catch {
            return "Staged at /srv/oscar/seed/" + name;
        }
        if (nonEmpty.Count == 1 && nonEmpty[0].Length <= 128) {
            bool printable = true;
            for (int i = 0; i < nonEmpty[0].Length; i++) {
                char c = nonEmpty[0][i];
                if (c < 32 || c > 126) { printable = false; break; }
            }
            if (printable) return nonEmpty[0] + "  (file: /srv/oscar/seed/" + name + ")";
        }
        return string.Format(Inv, "Key file staged at /srv/oscar/seed/{0} ({1} line(s))", name, nonEmpty.Count);
    }

    private sealed class RowDef {
        public string Label;
        public string Value;
        public bool IsMono;
        public int MaxLines;
        public RowDef(string label, string value, bool isMono, int maxLines) {
            Label = label; Value = value; IsMono = isMono; MaxLines = maxLines;
        }
    }

    private sealed class PdfCanvas {
        public List<string> Cmds = new List<string>();
        public double CurY = 758.0;
        public const double MarginL = 36.0;
        public const double ContentW = 540.0;

        public void Rect(double x, double y, double w, double h, double[] fill, double[] stroke, double lw) {
            Cmds.Add("q");
            if (stroke != null) {
                Cmds.Add(string.Format(Inv, "{0:0.00} w", lw));
                Cmds.Add(string.Format(Inv, "{0:0.000} {1:0.000} {2:0.000} RG", stroke[0], stroke[1], stroke[2]));
            }
            if (fill != null) {
                Cmds.Add(string.Format(Inv, "{0:0.000} {1:0.000} {2:0.000} rg", fill[0], fill[1], fill[2]));
            }
            string op = (fill != null && stroke != null) ? "B" : (fill != null ? "f" : "S");
            Cmds.Add(string.Format(Inv, "{0:0.00} {1:0.00} {2:0.00} {3:0.00} re {4}", x, y, w, h, op));
            Cmds.Add("Q");
        }

        public void Line(double x1, double y1, double x2, double y2, double[] stroke, double lw) {
            Cmds.Add("q");
            Cmds.Add(string.Format(Inv, "{0:0.00} w", lw));
            Cmds.Add(string.Format(Inv, "{0:0.000} {1:0.000} {2:0.000} RG", stroke[0], stroke[1], stroke[2]));
            Cmds.Add(string.Format(Inv, "{0:0.00} {1:0.00} m {2:0.00} {3:0.00} l S", x1, y1, x2, y2));
            Cmds.Add("Q");
        }

        public void Text(double x, double y, string text, string font, double size, double[] color) {
            Cmds.Add("q");
            Cmds.Add(string.Format(Inv, "{0:0.000} {1:0.000} {2:0.000} rg", color[0], color[1], color[2]));
            Cmds.Add(string.Format(Inv, "BT /{0} {1:0.0} Tf 1 0 0 1 {2:0.00} {3:0.00} Tm ({4}) Tj ET", font, size, x, y, PdfEscape(text)));
            Cmds.Add("Q");
        }
    }

    public static void WritePdf(string outputPath, OscarOneSheetSpec spec) {
        string hostname = string.IsNullOrEmpty(spec.Hostname) ? "oscar-host" : spec.Hostname;
        string username = string.IsNullOrEmpty(spec.Username) ? "oscaradmin" : spec.Username;

        List<string> stagedSeedNames = new List<string>();
        string siteNetPath = "";
        string backupKeyPath = "";

        Action<string, string> considerSeed = delegate(string fullPath, string relName) {
            if (!stagedSeedNames.Contains(relName)) stagedSeedNames.Add(relName);
            string lower = Path.GetFileName(relName).ToLowerInvariant();
            if (lower == "site-network.env" && siteNetPath.Length == 0) siteNetPath = fullPath;
            if (lower.Contains("backup") && lower.Contains("key") && lower.EndsWith(".txt") && backupKeyPath.Length == 0) backupKeyPath = fullPath;
        };

        if (!string.IsNullOrEmpty(spec.SeedDir) && Directory.Exists(spec.SeedDir)) {
            string[] allFiles = Directory.GetFiles(spec.SeedDir, "*", SearchOption.AllDirectories);
            Array.Sort(allFiles, StringComparer.OrdinalIgnoreCase);
            string rootNorm = Path.GetFullPath(spec.SeedDir).TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
            foreach (string fp in allFiles) {
                string fullNorm = Path.GetFullPath(fp);
                string rel = fullNorm.StartsWith(rootNorm, StringComparison.OrdinalIgnoreCase)
                    ? fullNorm.Substring(rootNorm.Length).Replace('\\', '/')
                    : Path.GetFileName(fp);
                considerSeed(fp, rel);
            }
        }
        if (spec.SeedFiles != null) {
            foreach (string sf in spec.SeedFiles) {
                if (!string.IsNullOrEmpty(sf) && File.Exists(sf)) considerSeed(sf, Path.GetFileName(sf));
            }
        }
        if (!string.IsNullOrEmpty(spec.LanesFile) && File.Exists(spec.LanesFile)) {
            considerSeed(spec.LanesFile, Path.GetFileName(spec.LanesFile));
        }
        if (!string.IsNullOrEmpty(spec.OscarWebPasswordPlain) || spec.OscarWebPasswordHashedOnly) {
            if (!stagedSeedNames.Contains("oscar-admin-password.txt (PBKDF2 hash)")) stagedSeedNames.Add("oscar-admin-password.txt (PBKDF2 hash)");
        }
        if (spec.AutoInitOscar) {
            if (!stagedSeedNames.Contains("auto-provision.env")) stagedSeedNames.Add("auto-provision.env");
        }

        string siteNetSummary = ParseSiteNetworkSummary(siteNetPath);
        string backupKeySummary = ReadBackupKeySummary(backupKeyPath);

        string oscarVersion = "OS-Only USB";
        if (!string.IsNullOrEmpty(spec.BundlePath)) {
            string bName = Path.GetFileName(spec.BundlePath);
            Match m = Regex.Match(bName, @"oscar-([0-9]+\.[0-9]+\.[0-9]+[^\s/\\]*?)-ubuntu", RegexOptions.IgnoreCase);
            oscarVersion = m.Success ? ("v" + m.Groups[1].Value) : bName;
        }

        string linuxPwDisplay;
        bool linuxPwMono;
        if (!string.IsNullOrEmpty(spec.LinuxPasswordPlain)) {
            linuxPwDisplay = spec.LinuxPasswordPlain;
            linuxPwMono = true;
        } else if (spec.LinuxPasswordHashedOnly) {
            linuxPwDisplay = "[Pre-hashed SHA-512 supplied; plaintext unavailable]";
            linuxPwMono = false;
        } else {
            linuxPwDisplay = "[Random per-USB password generated; rotate after first boot via: passwd " + username + "]";
            linuxPwMono = false;
        }

        string oscarWebDisplay;
        bool oscarWebMono;
        if (!string.IsNullOrEmpty(spec.OscarWebPasswordPlain)) {
            oscarWebDisplay = "User: admin   |   Pass: " + spec.OscarWebPasswordPlain;
            oscarWebMono = true;
        } else if (spec.OscarWebPasswordHashedOnly) {
            oscarWebDisplay = "User: admin   |   Pass: [Pre-encoded PBKDF2 hash supplied]";
            oscarWebMono = false;
        } else {
            oscarWebDisplay = "User: admin   |   Pass: [Set 14+ char password during first-boot wizard]";
            oscarWebMono = false;
        }

        string luksDisplay = !string.IsNullOrEmpty(spec.LuksPassphrase)
            ? ("ENABLED -- Passphrase: " + spec.LuksPassphrase)
            : "Disabled (unencrypted 100% internal NVMe/SSD LVM)";
        bool luksMono = !string.IsNullOrEmpty(spec.LuksPassphrase);

        string[] keysArr = spec.SshKeys ?? new string[0];
        List<string> sshLabels = new List<string>();
        int shownKeys = Math.Min(4, keysArr.Length);
        for (int i = 0; i < shownKeys; i++) {
            string[] parts = keysArr[i].Trim().Split(new char[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length >= 3) sshLabels.Add(parts[0] + " (" + parts[2] + ")");
            else if (parts.Length >= 1) {
                string tail = parts[parts.Length - 1];
                if (tail.Length > 12) tail = tail.Substring(tail.Length - 12);
                sshLabels.Add(parts[0] + " (..." + tail + ")");
            }
        }
        if (keysArr.Length > 4) sshLabels.Add("+" + (keysArr.Length - 4).ToString(Inv) + " more");
        string sshPolicy = spec.SshKeysOnly ? "SSH keys ONLY (password login disabled)" : "Password + SSH key login allowed";
        string sshDisplay = keysArr.Length > 0
            ? (sshPolicy + " | " + keysArr.Length.ToString(Inv) + " key(s): " + string.Join(", ", sshLabels.ToArray()))
            : (sshPolicy + " | No SSH public keys staged");

        bool isDesktop = string.Equals(spec.InstallProfile, "desktop", StringComparison.OrdinalIgnoreCase);
        string profileDisplay = isDesktop
            ? "Ubuntu Desktop + Local Firefox (Standalone Workstation)"
            : "Ubuntu Server (Headless - Dedicated Portal)";
        string opUser = string.IsNullOrEmpty(spec.OperatorUser) ? "oscarop" : spec.OperatorUser;
        string opDisplay;
        bool opMono;
        if (!string.IsNullOrEmpty(spec.OperatorPasswordPlain)) {
            opDisplay = "User: " + opUser + " (non-sudo/non-docker) | Pass: " + spec.OperatorPasswordPlain + " | Local Firefox auto-trusts OSCAR TLS";
            opMono = true;
        } else if (spec.OperatorPasswordHashedOnly) {
            opDisplay = "User: " + opUser + " (non-sudo/non-docker) | Pass: [Pre-hashed SHA-512 supplied] | Local Firefox auto-trusts OSCAR TLS";
            opMono = false;
        } else {
            opDisplay = "User: " + opUser + " (non-sudo/non-docker) | Pass: [Random per-USB password generated] | Local Firefox auto-trusts OSCAR TLS";
            opMono = false;
        }

        string isoDisplay = !string.IsNullOrEmpty(spec.IsoPath)
            ? (Path.GetFileName(spec.IsoPath) + " (" + FormatSize(spec.IsoPath) + ")")
            : "Not specified";
        string bundleDisplay = !string.IsNullOrEmpty(spec.BundlePath)
            ? (Path.GetFileName(spec.BundlePath) + " (" + FormatSize(spec.BundlePath) + ") -> /srv/oscar/")
            : (isDesktop ? "None (OS-only Ubuntu Desktop LTS autoinstall USB)" : "None (OS-only Ubuntu Server LTS autoinstall USB)");
        string shaDisplay = !string.IsNullOrEmpty(spec.BundleSha256)
            ? spec.BundleSha256
            : (!string.IsNullOrEmpty(spec.BundlePath) ? "Verified during USB write" : "N/A (no offline bundle)");
        string lanesDisplay = !string.IsNullOrEmpty(spec.LanesFile)
            ? (Path.GetFileName(spec.LanesFile) + " -> /srv/oscar/seed/" + Path.GetFileName(spec.LanesFile))
            : "None pre-staged (configure in OSCAR UI or wizard)";
        string seedsDisplay = stagedSeedNames.Count > 0 ? string.Join(", ", stagedSeedNames.ToArray()) : "None";
        string manualsDisplay = (spec.BundledManuals != null && spec.BundledManuals.Length > 0)
            ? string.Join(", ", spec.BundledManuals)
            : "Included inside offline bundle (/srv/oscar/)";
        string modeDisplay = spec.AutoInitOscar
            ? "Turnkey Unattended Auto-Init (oscar-autoprovision.service)"
            : "Interactive First-Boot Wizard (auto-opens on login, or: sudo oscar-wizard)";

        double[] NAVY = new double[] { 0.059, 0.153, 0.267 };
        double[] SLATE = new double[] { 0.118, 0.227, 0.373 };
        double[] TEAL = new double[] { 0.051, 0.580, 0.533 };
        double[] BADGE_DARK = new double[] { 0.200, 0.255, 0.333 };
        double[] AMBER_BG = new double[] { 0.996, 0.953, 0.780 };
        double[] AMBER_BORDER = new double[] { 0.851, 0.467, 0.024 };
        double[] AMBER_TEXT = new double[] { 0.573, 0.251, 0.055 };
        double[] RED_BG = new double[] { 0.996, 0.929, 0.929 };
        double[] RED_BORDER = new double[] { 0.780, 0.145, 0.145 };
        double[] RED_TEXT = new double[] { 0.549, 0.090, 0.090 };
        double[] ROW_ALT = new double[] { 0.969, 0.980, 0.988 };
        double[] WHITE = new double[] { 1.0, 1.0, 1.0 };
        double[] BORDER = new double[] { 0.796, 0.835, 0.882 };
        double[] TEXT_DARK = new double[] { 0.086, 0.125, 0.184 };
        double[] TEXT_MUTED = new double[] { 0.278, 0.333, 0.412 };
        double[] SUB_COLOR = new double[] { 0.820, 0.870, 0.930 };
        double[] CODE_BG = new double[] { 0.945, 0.961, 0.976 };

        PdfCanvas c = new PdfCanvas();

        // Header Banner
        double headerH = 48.0;
        c.Rect(PdfCanvas.MarginL, c.CurY - headerH, PdfCanvas.ContentW, headerH, NAVY, null, 0.0);
        c.Text(PdfCanvas.MarginL + 12, c.CurY - 19, "OSCAR BARE-METAL DEPLOYMENT -- TECHNICIAN ONE-SHEET", "F2", 12.5, WHITE);
        string tsShown = !string.IsNullOrEmpty(spec.GeneratedUtc) ? spec.GeneratedUtc : spec.GeneratedLocal;
        string subLine = "Target Host: " + hostname + "   |   OSCAR: " + oscarVersion + "   |   Generated: " + tsShown;
        if (subLine.Length > 95) subLine = subLine.Substring(0, 95);
        c.Text(PdfCanvas.MarginL + 12, c.CurY - 36, subLine, "F1", 8.5, SUB_COLOR);

        string badgeTxt = spec.AutoInitOscar ? "TURNKEY AUTO-INIT" : "INTERACTIVE WIZARD";
        double badgeW = spec.AutoInitOscar ? 100.0 : 106.0;
        double badgeX = PdfCanvas.MarginL + PdfCanvas.ContentW - badgeW - 10.0;
        c.Rect(badgeX, c.CurY - 33.0, badgeW, 19.0, spec.AutoInitOscar ? TEAL : BADGE_DARK, null, 0.0);
        c.Text(badgeX + (spec.AutoInitOscar ? 11.0 : 9.0), c.CurY - 26.5, badgeTxt, "F2", 7.8, WHITE);
        c.CurY -= (headerH + 6.0);

        // Security Notice Callout Strip
        double warnH = 24.0;
        c.Rect(PdfCanvas.MarginL, c.CurY - warnH, PdfCanvas.ContentW, warnH, AMBER_BG, AMBER_BORDER, 0.9);
        c.Text(PdfCanvas.MarginL + 8, c.CurY - 10.5, "SENSITIVE CREDENTIALS -- PRINT FOR SITE SECURITY BINDER & HANDOVER (LOCAL WORKSTATION COPY ONLY)", "F2", 7.6, AMBER_TEXT);
        c.Text(PdfCanvas.MarginL + 8, c.CurY - 20.0, "This one-sheet is NEVER written to the USB drive. Print now for field setup, then securely delete this PDF after site handover.", "F1", 7.4, AMBER_TEXT);
        c.CurY -= (warnH + (isDesktop ? 5.0 : 7.0));

        Action<string> drawSectionHeader = delegate(string title) {
            double h = isDesktop ? 15.0 : 16.5;
            c.Rect(PdfCanvas.MarginL, c.CurY - h, PdfCanvas.ContentW, h, SLATE, null, 0.0);
            c.Text(PdfCanvas.MarginL + 8, c.CurY - (isDesktop ? 10.5 : 11.5), title, "F2", 8.5, WHITE);
            c.CurY -= h;
        };

        Action<RowDef[]> drawKvTable = delegate(RowDef[] rows) {
            double labelW = 142.0;
            double valX = PdfCanvas.MarginL + labelW + 6.0;
            double topY = c.CurY;
            double rowLineH = isDesktop ? 9.1 : 10.0;
            double rowMinH = isDesktop ? 13.0 : 14.2;
            double rowPad = isDesktop ? 3.5 : 4.2;
            double rowTextOffset = isDesktop ? 9.4 : 10.3;
            for (int i = 0; i < rows.Length; i++) {
                RowDef r = rows[i];
                string fn = r.IsMono ? "F4" : "F1";
                double fs = r.IsMono ? (isDesktop ? 7.8 : 8.1) : (isDesktop ? 7.9 : 8.2);
                int mc = r.IsMono ? 68 : 82;
                List<string> wrapped = WrapLine(r.Value, mc, r.MaxLines);
                double rowH = Math.Max(rowMinH, rowPad + wrapped.Count * rowLineH);
                c.Rect(PdfCanvas.MarginL, c.CurY - rowH, PdfCanvas.ContentW, rowH, (i % 2 == 1) ? ROW_ALT : WHITE, null, 0.0);
                c.Line(PdfCanvas.MarginL, c.CurY - rowH, PdfCanvas.MarginL + PdfCanvas.ContentW, c.CurY - rowH, BORDER, 0.45);
                c.Text(PdfCanvas.MarginL + 7, c.CurY - rowTextOffset, r.Label, "F2", isDesktop ? 7.8 : 8.0, TEXT_MUTED);
                double ly = c.CurY - rowTextOffset;
                foreach (string wl in wrapped) {
                    c.Text(valX, ly, wl, fn, fs, TEXT_DARK);
                    ly -= rowLineH;
                }
                c.CurY -= rowH;
            }
            c.Line(PdfCanvas.MarginL + labelW, topY, PdfCanvas.MarginL + labelW, c.CurY, BORDER, 0.5);
            c.Rect(PdfCanvas.MarginL, c.CurY, PdfCanvas.ContentW, topY - c.CurY, null, BORDER, 0.6);
            c.CurY -= (isDesktop ? 5.0 : 6.5);
        };

        drawSectionHeader("1. SYSTEM IDENTITY, PASSWORDS & PASSPHRASES");
        List<RowDef> sec1Rows = new List<RowDef>();
        sec1Rows.Add(new RowDef("Install Profile", profileDisplay, false, 1));
        sec1Rows.Add(new RowDef("Target Hostname / URLs", hostname + "  |  https://" + hostname + "/  |  /admin/", true, 2));
        sec1Rows.Add(new RowDef("Linux Admin Username", username + "   (SSH: ssh " + username + "@" + hostname + ")", true, 1));
        sec1Rows.Add(new RowDef("Linux Admin Password", linuxPwDisplay, linuxPwMono, 2));
        if (isDesktop) {
            sec1Rows.Add(new RowDef("Local Operator Login", opDisplay, opMono, 3));
        }
        sec1Rows.Add(new RowDef("Sudo Privilege Policy", spec.RequireSudoPassword ? "Password required for sudo" : "Passwordless sudo (NOPASSWD enabled)", false, 1));
        sec1Rows.Add(new RowDef("LUKS2 Disk Encryption", luksDisplay, luksMono, 2));
        sec1Rows.Add(new RowDef("SSH Access & Keys", sshDisplay, false, 2));
        sec1Rows.Add(new RowDef("OSCAR Web Admin Login", oscarWebDisplay, oscarWebMono, 2));
        sec1Rows.Add(new RowDef("Backup Encryption Key", backupKeySummary.Length > 0 ? backupKeySummary : "Not pre-staged (configure during USB backup setup)", backupKeySummary.Length > 0, 2));
        sec1Rows.Add(new RowDef("Staged Site Network", siteNetSummary.Length > 0 ? siteNetSummary : "Non-blocking DHCP (configure static IP in First-Boot Wizard)", siteNetSummary.Length > 0, 2));
        drawKvTable(sec1Rows.ToArray());

        drawSectionHeader("2. INSTALLATION MEDIA, VERIFIED CHECKSUMS & PRE-STAGED FILES");
        drawKvTable(new RowDef[] {
            new RowDef("Target USB / Image", string.IsNullOrEmpty(spec.TargetDesc) ? "Removable USB Drive" : spec.TargetDesc, false, 1),
            new RowDef("Ubuntu LTS Live ISO", isoDisplay, false, 1),
            new RowDef("OSCAR Offline Bundle", bundleDisplay, false, 2),
            new RowDef("Verified Bundle SHA-256", shaDisplay, true, 2),
            new RowDef("Pre-Staged Lanes/Config", lanesDisplay, false, 2),
            new RowDef("Staged Seed Files", seedsDisplay, false, 2),
            new RowDef("Bundled Manuals / Docs", manualsDisplay, false, 2),
            new RowDef("First-Boot Mode", modeDisplay, false, 1)
        });

        drawSectionHeader("3. POST-AUTOINSTALL FIELD SETUP & ACCESS CHECKLIST");
        string step4 = spec.AutoInitOscar
            ? ("4. Verify Turnkey OSCAR: Run 'sudo bash /srv/oscar/oscar-*/oscar.sh status' (log: /var/log/oscar-autoprovision.log). Open https://" + hostname + "/ as 'admin', register site users/Passkeys, and upload .pmtiles or site diagram if not pre-staged.")
            : (isDesktop
                ? "4. Run First-Boot Wizard: Sign in as '" + username + "' and open OSCAR-First-Boot-Setup (or run 'sudo oscar-wizard') to optimize host offline, install OpenSSH/Docker, and initialize OSCAR (auto-configures Firefox TLS trust)."
                : "4. Run First-Boot Wizard: The OSCAR Provisioning Wizard auto-launches on first login (or run 'sudo oscar-wizard') to optimize host offline, apply static IP, restore a backup, or initialize OSCAR.");

        string step1 = isDesktop
            ? "1. Boot Target Workstation: Insert this USB into the target x86-64 PC (no internet needed) and select USB in UEFI Boot Menu."
            : "1. Boot Target Server: Insert this USB into the target x86-64 machine (no internet needed) and select USB in UEFI Boot Menu.";
        string step2 = isDesktop
            ? "2. Complete Unattended Install: Ubuntu Desktop LTS installs onto internal NVMe/SSD (100% LVM; USB drives protected), creates non-privileged '" + opUser + "', and stages OSCAR into /srv/oscar/ (verified & unpacked on first boot). Remove USB when prompted and press Enter."
            : "2. Complete Unattended Install: Ubuntu Server LTS installs onto internal NVMe/SSD (100% LVM; USB drives protected) and stages OSCAR into /srv/oscar/ (verified & unpacked on first boot). Remove USB when prompted and press Enter.";
        string step3 = isDesktop
            ? ("3. Unlock & Sign In: " + (!string.IsNullOrEmpty(spec.LuksPassphrase) ? "Enter the LUKS2 Boot Passphrase above when prompted. " : "") + "Sign in as admin '" + username + "' for first-boot setup, then use '" + opUser + "' + OSCAR Console desktop icon (Local Firefox auto-trusts OSCAR TLS).")
            : ("3. Unlock & Sign In: " + (!string.IsNullOrEmpty(spec.LuksPassphrase) ? "Enter the LUKS2 Boot Passphrase above when prompted. " : "") + "Log in on console or SSH as '" + username + "'.");

        string[] steps = new string[] {
            step1,
            step2,
            step3,
            step4,
            "5. Hardware & Ops Check: Verify Admin Console (/admin/), time sync, and lanes. Power 1-4 TB M.2 NVMe USB backup drives via a mains-powered USB 3.2 Gen 2 hub or 15W USB-C port (USB-NVMe quirks pre-installed).",
            "6. Handover & Cleanup: Record the assigned site IP below, file this printed one-sheet in the site binder, and securely delete the local PDF copy from the staging workstation."
        };

        List<List<string>> wrappedSteps = new List<List<string>>();
        int totalStepLines = 0;
        foreach (string st in steps) {
            List<string> ws = WrapLine(st, 126, 3);
            wrappedSteps.Add(ws);
            totalStepLines += ws.Count;
        }
        double panelTop = c.CurY;
        double quickCmdH = 25.0;
        double lineStep = 9.2;
        double stepGap = 2.2;
        double stepFontSize = 7.7;
        double panelH = 8.0 + totalStepLines * lineStep + wrappedSteps.Count * stepGap + quickCmdH + 6.0;
        if (panelTop - panelH < 92.0) {
            lineStep = 8.2;
            stepGap = 1.4;
            stepFontSize = 7.4;
            quickCmdH = 23.5;
            panelH = 6.0 + totalStepLines * lineStep + wrappedSteps.Count * stepGap + quickCmdH + 5.0;
        }
        if (panelTop - panelH < 88.0) {
            lineStep = 7.5;
            stepGap = 1.0;
            stepFontSize = 7.1;
            quickCmdH = 22.0;
            panelH = 5.0 + totalStepLines * lineStep + wrappedSteps.Count * stepGap + quickCmdH + 4.0;
        }

        c.Rect(PdfCanvas.MarginL, panelTop - panelH, PdfCanvas.ContentW, panelH, WHITE, BORDER, 0.6);
        double cy = panelTop - 10.5;
        foreach (List<string> ws in wrappedSteps) {
            c.Rect(PdfCanvas.MarginL + 8, cy - 1.0, 6.2, 6.2, WHITE, SLATE, 0.6);
            foreach (string sl in ws) {
                c.Text(PdfCanvas.MarginL + 19, cy, sl, "F1", stepFontSize, TEXT_DARK);
                cy -= lineStep;
            }
            cy -= stepGap;
        }

        double cmdBoxY = panelTop - panelH + 4.0;
        c.Rect(PdfCanvas.MarginL + 6, cmdBoxY, PdfCanvas.ContentW - 12, quickCmdH, CODE_BG, BORDER, 0.5);
        c.Text(PdfCanvas.MarginL + 12, cmdBoxY + (quickCmdH - 10.0), "Commands:  sudo bash /srv/oscar/oscar-*/oscar.sh status   |   sudo oscar-wizard   |   oscar.sh reset-admin-password", "F3", 7.2, NAVY);
        c.Text(PdfCanvas.MarginL + 12, cmdBoxY + 4.5, "Paths:     Release: /srv/oscar/   |   Seeds: /srv/oscar/seed/   |   Auto-Init Log: /var/log/oscar-autoprovision.log", "F3", 7.2, NAVY);

        double signTop = Math.Min(panelTop - panelH - 6.0, 86.0);
        double signH = 44.0;
        double signY = Math.Max(38.0, signTop - signH);
        c.Rect(PdfCanvas.MarginL, signY, PdfCanvas.ContentW, signH, ROW_ALT, BORDER, 0.6);
        c.Text(PdfCanvas.MarginL + 8, signY + 33.5, "FIELD DEPLOYMENT SIGN-OFF", "F2", 7.8, SLATE);
        c.Text(PdfCanvas.MarginL + 8, signY + 20.5, "Site / Facility: _____________________________________   Assigned IP: _________________________   Date: __________________", "F1", 8.0, TEXT_DARK);
        c.Text(PdfCanvas.MarginL + 8, signY + 7.5, "Technician: __________________________________________   Signature: ___________________________   Binder Ref: ____________", "F1", 8.0, TEXT_DARK);

        c.Text(PdfCanvas.MarginL, 24.0, "OSCAR Bare-Metal Autoinstall USB Creator   |   Host: " + hostname + "   |   Page 1 of 2 (Turn over for BIOS Checklist & Troubleshooting)   |   Local copy only", "F1", 7.0, TEXT_MUTED);

        byte[] streamBytes = Encoding.GetEncoding(28591).GetBytes(string.Join("\n", c.Cmds.ToArray()) + "\n");

        // Page 2 (Back Side -- Print Double-Sided): Pre-Boot Safe BIOS Checklist & Field Troubleshooting
        PdfCanvas p2 = new PdfCanvas();
        double p2HeaderH = 44.0;
        p2.Rect(PdfCanvas.MarginL, p2.CurY - p2HeaderH, PdfCanvas.ContentW, p2HeaderH, NAVY, null, 0.0);
        p2.Text(PdfCanvas.MarginL + 12, p2.CurY - 18, "OSCAR FIELD REFERENCE -- PRE-BOOT BIOS CHECKLIST & QUICK TROUBLESHOOTING", "F2", 11.5, WHITE);
        string p2Sub = "Target Host: " + hostname + "   |   OSCAR: " + oscarVersion + "   |   Page 2 of 2 (Back Side -- Site Binder)";
        if (p2Sub.Length > 115) p2Sub = p2Sub.Substring(0, 115);
        p2.Text(PdfCanvas.MarginL + 12, p2.CurY - 34, p2Sub, "F1", 8.4, SUB_COLOR);
        p2.CurY -= (p2HeaderH + 7.0);

        double redH = 44.0;
        p2.Rect(PdfCanvas.MarginL, p2.CurY - redH, PdfCanvas.ContentW, redH, RED_BG, RED_BORDER, 1.0);
        p2.Text(PdfCanvas.MarginL + 8, p2.CurY - 11.5, "DO NOT CHANGE THESE BIOS / UEFI SETTINGS (RISK OF MAKING COMPUTER UNBOOTABLE)", "F2", 8.0, RED_TEXT);
        p2.Text(PdfCanvas.MarginL + 8, p2.CurY - 22.5, "1) NEVER switch Boot Mode from UEFI to Legacy / CSM.   2) NEVER clear Secure Boot Platform Keys (PK) or enter Custom Key Mode.", "F1", 7.5, RED_TEXT);
        p2.Text(PdfCanvas.MarginL + 8, p2.CurY - 33.0, "3) NEVER clear TPM keys while Windows BitLocker is active without a recovery key.   4) NEVER change CPU voltage or RAM overclocking.", "F1", 7.5, RED_TEXT);
        p2.CurY -= (redH + 8.0);

        Action<string> drawP2Header = delegate(string title) {
            double h = 16.5;
            p2.Rect(PdfCanvas.MarginL, p2.CurY - h, PdfCanvas.ContentW, h, SLATE, null, 0.0);
            p2.Text(PdfCanvas.MarginL + 8, p2.CurY - 11.5, title, "F2", 8.6, WHITE);
            p2.CurY -= h;
        };

        drawP2Header("4. PRE-BOOT BIOS / UEFI CHECKLIST (SAFE & REVERSIBLE SETTINGS ONLY)");
        string[] biosSteps = new string[] {
            "UEFI Secure Boot -- Keep ENABLED: Ubuntu 26.04 / 24.04 LTS uses a Microsoft-signed UEFI shim; do not disable Secure Boot.",
            "USB Boot & One-Time Boot Menu -- Enable USB Boot if disabled, then press the vendor Boot Menu key at power-on (Dell/Lenovo: F12, HP: F9, ASUS: F8/Esc, Supermicro/Intel: F11) and choose UEFI: <USB Drive>.",
            "Storage Controller (ONLY if Ubuntu reports 'No disk found') -- Some Dell/HP/ASUS PCs ship set to Intel VMD or RAID On, hiding the NVMe SSD from Linux. Switch strictly to AHCI / NVMe (reversible), save, and reboot USB.",
            "Windows Fast Startup & Existing BitLocker -- Fully shut down Windows (Shift + Shut Down) before booting USB. Existing BitLocker on an old Windows drive does not block a fresh OSCAR wipe-and-install once the SSD is visible.",
            "Wired Ethernet for Air-Gapped Installs -- Connect wired Gigabit Ethernet (inbox Linux drivers). Avoid exotic Wi-Fi 7 or unverified USB-Ethernet dongles during air-gapped provisioning.",
            "Unplug Extra External Drives -- Disconnect backup or data USB drives before booting the installer USB so only the internal target NVMe/SSD and installer USB are attached."
        };
        List<List<string>> biosWrapped = new List<List<string>>();
        int biosLines = 0;
        foreach (string bs in biosSteps) {
            List<string> ws = WrapLine(bs, 120, 3);
            biosWrapped.Add(ws);
            biosLines += ws.Count;
        }
        double biosLineStep = 9.4;
        double biosGap = 3.0;
        double biosPanelH = 10.0 + biosLines * biosLineStep + biosWrapped.Count * biosGap + 4.0;
        p2.Rect(PdfCanvas.MarginL, p2.CurY - biosPanelH, PdfCanvas.ContentW, biosPanelH, WHITE, BORDER, 0.6);
        double by = p2.CurY - 12.0;
        foreach (List<string> ws in biosWrapped) {
            p2.Rect(PdfCanvas.MarginL + 8, by - 1.0, 6.2, 6.2, WHITE, SLATE, 0.6);
            foreach (string sl in ws) {
                p2.Text(PdfCanvas.MarginL + 19, by, sl, "F1", 7.8, TEXT_DARK);
                by -= biosLineStep;
            }
            by -= biosGap;
        }
        p2.CurY -= (biosPanelH + 9.0);

        drawP2Header("5. FIELD INSTALL, NETWORK/TLS, CAMERA & DETECTOR QUICK TROUBLESHOOTING");
        RowDef[] tRows = new RowDef[] {
            new RowDef("Installer reports 'No disk found'", "Enter BIOS -> Storage Controller -> change Intel VMD / RAID On to AHCI / NVMe (keep UEFI + Secure Boot ON), save, and reboot USB.", false, 3),
            new RowDef("USB copy warning / slow USB stick", "Fail-soft staging still completes Ubuntu OS. After reboot, re-insert USB, sign in as admin, run 'sudo oscar-wizard', and check /var/log/oscar-media-stage.log.", false, 3),
            new RowDef("Browser TLS warning (:443 / :8444)", "Desktop: open OSCAR Console in Firefox (auto-trusts tls/local-ca.crt). Chrome or other LAN PCs: open /health?tab=infrastructure -> Download Local Root CA and import once.", false, 3),
            new RowDef("Server LAN IP changed (DHCP / move)", "If UI is reachable: /health?tab=infrastructure -> TLS Certificate -> enter new IP SAN -> Refresh TLS (~3s). To change the host OS NIC IP itself: sudo bash oscar.sh apply-site-network.", false, 3),
            new RowDef("Camera blank / 'Preparing live video'", "OSCAR requires H.264 (codec_name=h264). If a camera defaults to H.265/HEVC, switch Primary Stream (and optional Substream) to H.264, 15 fps, 1-2s keyframe interval in camera UI.", false, 3),
            new RowDef("RS-350 / Aspect / Kromek / Phone offline", "Confirm static IP & port reachability from the server (Rapiscan :1600, Aspect Modbus :502, RS-350 TCP/HTTP, OSCAR-MIKE mobile-ingest account) and inspect /admin/ + /health.", false, 3),
            new RowDef("USB NVMe backup drive disconnects", "Power 1-4 TB M.2 NVMe enclosures through a mains-powered USB 3.2 Gen 2 hub or 15W USB-C port (avoid unpowered front USB 2.0). Verify under /usb-backups.", false, 3),
            new RowDef("Windows WSL 2 disk / Support Bundle", "On Windows 11, reclaim WSL 2 space in-browser via /health?tab=infrastructure -> Compact WSL 2 VHDX (type COMPACT). Export a redacted Support Bundle anytime from Help (?) or /health.", false, 3)
        };
        double tLabelW = 152.0;
        double tValX = PdfCanvas.MarginL + tLabelW + 6.0;
        double tTopY = p2.CurY;
        for (int i = 0; i < tRows.Length; i++) {
            List<string> symLines = WrapLine(tRows[i].Label, 29, 2);
            List<string> fixLines = WrapLine(tRows[i].Value, 84, 3);
            int nLines = Math.Max(symLines.Count, fixLines.Count);
            double rowH = Math.Max(16.0, 6.0 + nLines * 9.3);
            p2.Rect(PdfCanvas.MarginL, p2.CurY - rowH, PdfCanvas.ContentW, rowH, (i % 2 == 1) ? ROW_ALT : WHITE, null, 0.0);
            p2.Line(PdfCanvas.MarginL, p2.CurY - rowH, PdfCanvas.MarginL + PdfCanvas.ContentW, p2.CurY - rowH, BORDER, 0.45);
            double sy = p2.CurY - 10.0;
            foreach (string sl in symLines) {
                p2.Text(PdfCanvas.MarginL + 7, sy, sl, "F2", 7.6, TEXT_MUTED);
                sy -= 9.3;
            }
            double fy = p2.CurY - 10.0;
            foreach (string fl in fixLines) {
                p2.Text(tValX, fy, fl, "F1", 7.8, TEXT_DARK);
                fy -= 9.3;
            }
            p2.CurY -= rowH;
        }
        p2.Line(PdfCanvas.MarginL + tLabelW, tTopY, PdfCanvas.MarginL + tLabelW, p2.CurY, BORDER, 0.5);
        p2.Rect(PdfCanvas.MarginL, p2.CurY, PdfCanvas.ContentW, tTopY - p2.CurY, null, BORDER, 0.6);
        p2.CurY -= 10.0;

        drawP2Header("6. FIELD DIAGNOSTIC & RECOVERY COMMAND REFERENCE (RUN ON HOST CONSOLE / SSH)");
        double diagBoxH = 66.0;
        p2.Rect(PdfCanvas.MarginL, p2.CurY - diagBoxH, PdfCanvas.ContentW, diagBoxH, CODE_BG, BORDER, 0.6);
        p2.Text(PdfCanvas.MarginL + 10, p2.CurY - 12.5, "Host & Stack Check:  sudo bash /srv/oscar/oscar-*/oscar.sh host-check   |   sudo bash /srv/oscar/oscar-*/oscar.sh status", "F3", 7.2, NAVY);
        p2.Text(PdfCanvas.MarginL + 10, p2.CurY - 24.0, "Network & TLS:       sudo bash /srv/oscar/oscar-*/oscar.sh apply-site-network   |   oscar.sh refresh-tls --tls-san <IP>", "F3", 7.2, NAVY);
        p2.Text(PdfCanvas.MarginL + 10, p2.CurY - 35.5, "Camera Codec Check:  ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height rtsp://<CAM_IP>/...", "F3", 7.2, NAVY);
        p2.Text(PdfCanvas.MarginL + 10, p2.CurY - 47.0, "Install Logs:        /var/log/oscar-media-stage.log   |   /var/log/oscar-autoprovision.log   |   sudo oscar-wizard", "F3", 7.2, NAVY);
        p2.Text(PdfCanvas.MarginL + 10, p2.CurY - 58.5, "Support Bundle:      sudo bash /srv/oscar/oscar-*/oscar.sh support-bundle   (or Help (?) / /health in browser)", "F3", 7.2, NAVY);

        p2.Text(PdfCanvas.MarginL, 24.0, "OSCAR Bare-Metal Autoinstall USB Creator   |   Host: " + hostname + "   |   Page 2 of 2 (Back: BIOS & Troubleshooting)   |   In-App Help (?) & docs/TROUBLESHOOTING_GUIDE.md", "F1", 7.0, TEXT_MUTED);

        byte[] p2StreamBytes = Encoding.GetEncoding(28591).GetBytes(string.Join("\n", p2.Cmds.ToArray()) + "\n");
        Encoding ascii = Encoding.ASCII;

        List<byte[]> objects = new List<byte[]>();
        objects.Add(ascii.GetBytes("<< /Type /Catalog /Pages 2 0 R >>"));
        objects.Add(ascii.GetBytes("<< /Type /Pages /Kids [3 0 R 9 0 R] /Count 2 >>"));
        objects.Add(ascii.GetBytes("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R /F2 5 0 R /F3 6 0 R /F4 7 0 R >> >> /Contents 8 0 R >>"));
        objects.Add(ascii.GetBytes("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"));
        objects.Add(ascii.GetBytes("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>"));
        objects.Add(ascii.GetBytes("<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>"));
        objects.Add(ascii.GetBytes("<< /Type /Font /Subtype /Type1 /BaseFont /Courier-Bold /Encoding /WinAnsiEncoding >>"));

        using (MemoryStream stObj = new MemoryStream()) {
            byte[] hdr = ascii.GetBytes(string.Format(Inv, "<< /Length {0} >>\nstream\n", streamBytes.Length));
            byte[] ftr = ascii.GetBytes("endstream");
            stObj.Write(hdr, 0, hdr.Length);
            stObj.Write(streamBytes, 0, streamBytes.Length);
            stObj.Write(ftr, 0, ftr.Length);
            objects.Add(stObj.ToArray());
        }

        objects.Add(ascii.GetBytes("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R /F2 5 0 R /F3 6 0 R /F4 7 0 R >> >> /Contents 10 0 R >>"));

        using (MemoryStream stObj2 = new MemoryStream()) {
            byte[] hdr = ascii.GetBytes(string.Format(Inv, "<< /Length {0} >>\nstream\n", p2StreamBytes.Length));
            byte[] ftr = ascii.GetBytes("endstream");
            stObj2.Write(hdr, 0, hdr.Length);
            stObj2.Write(p2StreamBytes, 0, p2StreamBytes.Length);
            stObj2.Write(ftr, 0, ftr.Length);
            objects.Add(stObj2.ToArray());
        }

        string parentDir = Path.GetDirectoryName(Path.GetFullPath(outputPath));
        if (!string.IsNullOrEmpty(parentDir) && !Directory.Exists(parentDir)) {
            Directory.CreateDirectory(parentDir);
        }

        using (MemoryStream ms = new MemoryStream()) {
            byte[] pdfHeader = new byte[] { 0x25, 0x50, 0x44, 0x46, 0x2d, 0x31, 0x2e, 0x34, 0x0a, 0x25, 0xe2, 0xe3, 0xcf, 0xd3, 0x0a };
            ms.Write(pdfHeader, 0, pdfHeader.Length);
            List<long> offsets = new List<long>();
            offsets.Add(0);
            for (int i = 0; i < objects.Count; i++) {
                offsets.Add(ms.Position);
                byte[] obHdr = ascii.GetBytes(string.Format(Inv, "{0} 0 obj\n", i + 1));
                byte[] obFtr = ascii.GetBytes("\nendobj\n");
                ms.Write(obHdr, 0, obHdr.Length);
                ms.Write(objects[i], 0, objects[i].Length);
                ms.Write(obFtr, 0, obFtr.Length);
            }
            long xrefPos = ms.Position;
            StringBuilder xref = new StringBuilder();
            xref.AppendFormat(Inv, "xref\n0 {0}\n", objects.Count + 1);
            xref.Append("0000000000 65535 f \n");
            for (int i = 1; i < offsets.Count; i++) {
                xref.AppendFormat(Inv, "{0:0000000000} 00000 n \n", offsets[i]);
            }
            xref.AppendFormat(Inv, "trailer\n<< /Size {0} /Root 1 0 R >>\nstartxref\n{1}\n%%EOF\n", objects.Count + 1, xrefPos);
            byte[] xrefBytes = ascii.GetBytes(xref.ToString());
            ms.Write(xrefBytes, 0, xrefBytes.Length);
            File.WriteAllBytes(outputPath, ms.ToArray());
        }
    }
}
'@
        return $true
    } catch {
        Write-Warning "Local PDF writer unavailable under endpoint policy ($($_.Exception.Message)); use the 11-language Interactive Handover HTML (Print -> Save as PDF) instead."
        return $false
    }
}

function Assert-NoReparsePoint([string]$CandidatePath) {
    $current = [IO.Path]::GetFullPath($CandidatePath)
    while ($current) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to execute through a symlink or junction reparse point: $current"
            }
        }
        $parent = Split-Path -Parent $current
        if (-not $parent -or $parent -eq $current) { break }
        $current = $parent
    }
}

$ScriptFilePath = $MyInvocation.MyCommand.Path
Assert-NoReparsePoint $ScriptFilePath
$UbuntuDir = Split-Path -Parent ([IO.Path]::GetFullPath($ScriptFilePath))
$ReleaseDir = Split-Path -Parent $UbuntuDir
$TemplateUserData = Join-Path (Join-Path $UbuntuDir 'autoinstall') 'user-data.yaml'
$TemplateMetaData = Join-Path (Join-Path $UbuntuDir 'autoinstall') 'meta-data'
$TemplateStageOscar = Join-Path (Join-Path $UbuntuDir 'autoinstall') 'stage-oscar.sh'
$TemplateUnpackBundle = Join-Path (Join-Path $UbuntuDir 'autoinstall') 'oscar-unpack-bundle.py'
$TemplateOscarWizard = Join-Path (Join-Path $UbuntuDir 'autoinstall') 'oscar-wizard'
$TemplateApplianceConsole = Join-Path (Join-Path $UbuntuDir 'autoinstall') 'oscar-appliance-console.py'
$TemplateCaptureFailure = Join-Path (Join-Path $UbuntuDir 'autoinstall') 'oscar-capture-install-failure.sh'
$TemplateInstallerLib = Join-Path $UbuntuDir 'oscar-installer-lib.py'
$TemplateLocalesDir = Join-Path $UbuntuDir 'locales'

function Show-Usage {
    Write-Host @'
Usage (run from create-autoinstall-usb.bat, Administrator PowerShell, or .\oscar.bat):
  .\create-autoinstall-usb.bat                                    (Desktop GUI window with UAC prompt)
  .\create-autoinstall-usb.bat -Tui                               (Interactive terminal wizard / TUI)
  .\create-autoinstall-usb.bat -ListDrives                        (List safe external USB drives)
  .\create-autoinstall-usb.ps1 `
      -InstallProfile server `
      -IsoPath C:\Downloads\ubuntu-26.04.1-live-server-amd64.iso `
      -OfflineBundlePath C:\Downloads\oscar-4.5.12-ubuntu-x86_64-offline-full.zip `
      -DiskNumber 2 `
      -Hostname oscar-host `
      -Username oscaradmin `
      -PasswordFile C:\oscar-seed\admin-password.txt `
      -LuksPassphraseFile C:\oscar-seed\luks-passphrase.txt `
      -RequireSudoPassword `
      -SshKeyFile "$HOME\.ssh\id_ed25519.pub" -SshKeysOnly `
      -OscarAdminPasswordFile C:\oscar-seed\oscar-web-admin-password.txt `
      -LanesFile C:\oscar-seed\lanes.csv `
      -AutoInitOscar `
      -SeedDirectory C:\oscar-seed `
      -OneSheetPdfPath "$HOME\Desktop\OSCAR-Install-OneSheet.pdf" `
      -ConfirmToken ERASE-USB

Install Profiles (-InstallProfile):
  server (default)  Headless Ubuntu Server 24.04/26.04 LTS (preferred for dedicated portals).
  desktop           Standalone All-in-One Ubuntu Desktop 24.04/26.04 LTS workstation with
                    dedicated non-sudo/non-docker local operator user (-OperatorUser, default
                    oscarop; optional -OperatorPasswordFile / -OperatorPasswordHash), 1-click
                    OSCAR Console launcher, GNOME AC no-sleep policy, and automatic local
                    Firefox TLS trust (requires 16+ GiB USB drive and Ubuntu Desktop LTS ISO).

Modes:
  -Gui           Open the native Windows desktop GUI (default via create-autoinstall-usb.bat).
  -Tui           Run the step-by-step interactive terminal wizard (default in PowerShell consoles).
  CLI flags      Run 100% non-interactively for automated staging.
  -NoOneSheetPdf Skip generating the local printable Technician Handover One-Sheet PDF.

Safety guarantees:
  - Strictly blocks internal NVMe/SATA/SAS OS drives, system/boot disks, the drive
    hosting Windows or OSCAR, and any USB drive containing an OSCAR_BACKUP volume.
  - Requires ZERO third-party tools (no Rufus, OpenSSL, or 7-Zip needed): hashes Linux
    SHA-512 ($6$) passwords natively and builds a 3-partition GPT UEFI (Secure Boot
    compatible) USB drive with UBUNTU_LIVE, CIDATA, and OSCAR_MEDIA + verified SHA-256.
  - Generates a printable 1-page Technician Handover One-Sheet PDF strictly on this
    local workstation (restricted user-only NTFS ACL, NEVER written to the USB drive)
    containing usernames, passwords, passphrases, SHA-256 checksums, staged files,
    and post-autoinstall setup steps.
'@
}

function Test-ValidHostname([string]$Value) {
    return ($Value -match '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$')
}

function Test-ValidLinuxUsername([string]$Value) {
    return ($Value -match '^[a-z_][a-z0-9_-]{0,30}$')
}

function ConvertFrom-SecureStringPlain([System.Security.SecureString]$Secure) {
    if (-not $Secure) { return '' }
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function ConvertTo-JsonEscapedScalar([string]$Val) {
    $escaped = $Val.Replace('\', '\\').Replace('"', '\"')
    return "`"$escaped`""
}

function Find-DefaultFile([string]$FilterPattern) {
    $downloadsDir = Join-Path $HOME 'Downloads'
    $searchDirs = @(
        (Get-Location).Path,
        $UbuntuDir,
        $ReleaseDir,
        (Split-Path -Parent $ReleaseDir),
        $downloadsDir
    )
    foreach ($dir in $searchDirs) {
        if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
            $found = Get-ChildItem -LiteralPath $dir -Filter $FilterPattern -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1
            if ($found) { return $found.FullName }
        }
    }
    return ''
}

function Find-DefaultUbuntuIso([string]$Profile = 'server') {
    if ($Profile -eq 'desktop') {
        $iso26 = Find-DefaultFile 'ubuntu-26.04*-desktop-amd64.iso'
        if ($iso26) { return $iso26 }
        return (Find-DefaultFile 'ubuntu-24.04*-desktop-amd64.iso')
    }
    $iso26 = Find-DefaultFile 'ubuntu-26.04*-live-server-amd64.iso'
    if ($iso26) { return $iso26 }
    return (Find-DefaultFile 'ubuntu-24.04*-live-server-amd64.iso')
}

function Read-SshKeysFromFiles([string[]]$KeyPaths) {
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($kf in $KeyPaths) {
        if (-not $kf) { continue }
        if (-not (Test-Path -LiteralPath $kf -PathType Leaf)) {
            throw "SSH public key file not found: $kf"
        }
        foreach ($line in @(Get-Content -LiteralPath $kf)) {
            $trimmed = $line.Trim()
            if ($trimmed -and -not $trimmed.StartsWith('#')) {
                $keys.Add($trimmed)
            }
        }
    }
    # Emit keys one per pipeline object. Both callers collect with @(...); returning the array wrapped
    # (",$array") made them see a single element and join every key into one authorized-keys line.
    return [string[]]$keys.ToArray()
}

function New-RandomUsbPassword([int]$Length = 20) {
    $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#%+=_-'
    $chars = New-Object char[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $buf = New-Object byte[] 1
        $limit = [int](256 - (256 % $alphabet.Length))
        for ($i = 0; $i -lt $Length; $i++) {
            do { $rng.GetBytes($buf) } while ($buf[0] -ge $limit)
            $chars[$i] = $alphabet[$buf[0] % $alphabet.Length]
        }
    } finally {
        $rng.Dispose()
    }
    return (-join $chars)
}

function Build-CustomUserData(
    [string]$TemplatePath,
    [string]$HostVal,
    [string]$UserVal,
    [string]$PassHash,
    [string]$LuksPass,
    [bool]$ReqSudoPw,
    [bool]$KeysOnly,
    [string[]]$AuthorizedKeys,
    [string]$Profile = 'server',
    [string]$OpUser = 'oscarop',
    [string]$OpPassHash = '',
    [string]$TargetLang = 'en',
    [string]$KbLayout = 'us',
    [string]$TzVal = 'UTC'
) {
    if (-not (Test-Path -LiteralPath $TemplatePath -PathType Leaf)) {
        throw "Missing autoinstall template: $TemplatePath"
    }
    if ($Profile -ne 'server' -and $Profile -ne 'desktop') {
        throw "Unsupported install profile '$Profile' (expected 'server' or 'desktop')."
    }
    if ($Profile -eq 'desktop') {
        if (-not (Test-ValidLinuxUsername $OpUser)) {
            throw "Invalid Local Operator Username '$OpUser' (use lowercase letters, digits, underscore, or hyphen)."
        }
        if ($OpUser -eq 'root' -or $OpUser -eq $UserVal) {
            throw "Local Operator Username '$OpUser' must differ from 'root' and Linux Admin Username '$UserVal'."
        }
        if ($OpPassHash -and ($OpPassHash -match '[\x00-\x1F\x7F]' -or $OpPassHash -notmatch '^\$[0-9a-z]+\$[A-Za-z0-9./=$+-]+$')) {
            throw 'Invalid SHA-512 password hash format for Local Operator user.'
        }
    }
    $cleanAuthKeys = New-Object System.Collections.Generic.List[string]
    if ($AuthorizedKeys) {
        foreach ($ak in $AuthorizedKeys) {
            if (-not $ak) { continue }
            $trimmedAk = $ak.Trim()
            if (-not $trimmedAk) { continue }
            if ($trimmedAk -match '[\x00-\x1F\x7F]') {
                throw 'SSH authorized key contains forbidden control characters.'
            }
            if ($trimmedAk -eq 'OSCAR_AUTHKEYS_EOF' -or $trimmedAk -eq 'OSCAR_DESKTOP_EOF') {
                throw 'SSH authorized key contains a forbidden heredoc delimiter.'
            }
            $cleanAuthKeys.Add($trimmedAk)
        }
    }

    $raw = [IO.File]::ReadAllText($TemplatePath, $Utf8NoBom) -replace "`r`n", "`n"
    if ($Profile -eq 'desktop') {
        if (-not $raw.Contains("  source:`n    id: ubuntu-server")) {
            throw 'Autoinstall template is missing expected source id: ubuntu-server.'
        }
        $raw = $raw.Replace("  source:`n    id: ubuntu-server", "  source:`n    id: ubuntu-desktop-minimal")
        if (-not $raw.Contains("  ssh:`n    install-server: true")) {
            throw 'Autoinstall template is missing expected ssh install-server: true.'
        }
        $raw = $raw.Replace("  ssh:`n    install-server: true", "  ssh:`n    install-server: false")
        if (-not $raw.Contains("  network:`n    version: 2`n")) {
            throw 'Autoinstall template is missing expected network version: 2 block.'
        }
        $raw = $raw.Replace("  network:`n    version: 2`n", "  network:`n    version: 2`n    renderer: NetworkManager`n")
    }
    if ($KeysOnly) {
        $raw = $raw.Replace('allow-pw: true', 'allow-pw: false')
        $raw = $raw.Replace(
            'PermitRootLogin no\nX11Forwarding no\nMaxAuthTries 4\n',
            'PermitRootLogin no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nX11Forwarding no\nMaxAuthTries 4\n')
    }
    if ($LuksPass) {
        $luksLiteral = ConvertTo-JsonEscapedScalar $LuksPass
        $raw = $raw.Replace(
            "`"sizing-policy`": `"all`",`n          `"match`": {`"path`": target_disk},",
            "`"sizing-policy`": `"all`",`n          `"password`": $luksLiteral,`n          `"match`": {`"path`": target_disk},")
        $raw = $raw.Replace(
            "    layout:`n      name: lvm`n      sizing-policy: all",
            "    layout:`n      name: lvm`n      sizing-policy: all`n      password: $luksLiteral")
    }
    $lines = $raw -split "`n"
    $outLines = New-Object System.Collections.Generic.List[string]
    $localeMap = @{
        'en' = 'en_US.UTF-8'; 'es' = 'es_ES.UTF-8'; 'fr' = 'fr_FR.UTF-8'; 'el' = 'el_GR.UTF-8'
        'zh' = 'zh_CN.UTF-8'; 'hi' = 'hi_IN.UTF-8'; 'ar' = 'ar_EG.UTF-8'; 'bn' = 'bn_BD.UTF-8'
        'pt' = 'pt_BR.UTF-8'; 'ru' = 'ru_RU.UTF-8'; 'ur' = 'ur_PK.UTF-8'
    }
    $targetLoc = if ($localeMap.ContainsKey($TargetLang)) { $localeMap[$TargetLang] } else { 'en_US.UTF-8' }
    $replacedLocale = $false
    $replacedTz = $false
    $replacedKb = $false
    $replacedHost = $false
    $replacedUser = $false
    $replacedPass = $false
    $replacedKeys = $false

    foreach ($line in $lines) {
        if (-not $replacedLocale -and $line -match '^(\s*locale:\s*).*$') {
            $outLines.Add("$($Matches[1])$targetLoc")
            $replacedLocale = $true
            continue
        }
        if (-not $replacedTz -and $line -match '^(\s*timezone:\s*).*$') {
            $outLines.Add("$($Matches[1])$TzVal")
            $replacedTz = $true
            continue
        }
        if (-not $replacedKb -and $line -match '^(\s*layout:\s*).*$') {
            $outLines.Add("$($Matches[1])$KbLayout")
            $replacedKb = $true
            continue
        }
        if (-not $replacedHost -and $line -match '^(\s*hostname:\s*).*$') {
            $outLines.Add("$($Matches[1])$HostVal")
            $replacedHost = $true
            continue
        }
        if (-not $replacedUser -and $line -match '^(\s*username:\s*).*$') {
            $outLines.Add("$($Matches[1])$UserVal")
            $replacedUser = $true
            continue
        }
        if ($PassHash -and -not $replacedPass -and $line -match '^(\s*password:\s*).*$') {
            $outLines.Add("$($Matches[1])`"$PassHash`"")
            $replacedPass = $true
            continue
        }
        if ($cleanAuthKeys.Count -gt 0 -and -not $replacedKeys -and $line -match '^\s*authorized-keys:\s*\[\]\s*$') {
            $outLines.Add('    authorized-keys:')
            foreach ($trimmedKey in $cleanAuthKeys) {
                $quotedKey = ConvertTo-JsonEscapedScalar $trimmedKey
                $outLines.Add("      - $quotedKey")
            }
            $replacedKeys = $true
            continue
        }
        if ($ReqSudoPw -and $line.Contains('oscaradmin ALL=(ALL) NOPASSWD:ALL')) {
            continue
        }
        $modLine = $line
        if ($UserVal -ne 'oscaradmin') {
            $modLine = $modLine.Replace('oscaradmin ALL=(ALL) NOPASSWD:ALL', "$UserVal ALL=(ALL) NOPASSWD:ALL")
            $modLine = $modLine.Replace('90-oscaradmin', "90-$UserVal")
            $modLine = $modLine.Replace('stage-oscar.sh" "oscaradmin"', "stage-oscar.sh`" `"$UserVal`"")
        }
        $outLines.Add($modLine)
    }

    if ($Profile -eq 'desktop') {
        while ($outLines.Count -gt 0 -and $outLines[$outLines.Count - 1] -eq '') {
            $outLines.RemoveAt($outLines.Count - 1)
        }
        $authKeysBlock = '      # No SSH public keys pre-staged'
        if ($cleanAuthKeys.Count -gt 0) {
            $akLines = New-Object System.Collections.Generic.List[string]
            $akLines.Add("      if id -u `"$UserVal`" >/dev/null 2>&1; then")
            $akLines.Add("        install -d -m 0700 -o `"$UserVal`" -g `"$UserVal`" `"/home/$UserVal/.ssh`"")
            $akLines.Add("        cat >`"/home/$UserVal/.ssh/authorized_keys`" <<'OSCAR_AUTHKEYS_EOF'")
            foreach ($ak in $cleanAuthKeys) {
                $akLines.Add("      $ak")
            }
            $akLines.Add('      OSCAR_AUTHKEYS_EOF')
            $akLines.Add("        chown `"${UserVal}:${UserVal}`" `"/home/$UserVal/.ssh/authorized_keys`"")
            $akLines.Add("        chmod 0600 `"/home/$UserVal/.ssh/authorized_keys`"")
            $akLines.Add('      fi')
            $authKeysBlock = ($akLines -join "`n")
        }
        $opPwBlock = '      # Local operator password hash not supplied'
        if ($OpPassHash) {
            $opPwLines = @(
                "      chpasswd -e <<'OSCAR_OP_PW_EOF'",
                "      ${OpUser}:${OpPassHash}",
                '      OSCAR_OP_PW_EOF'
            )
            $opPwBlock = ($opPwLines -join "`n")
        }

        $desktopLateCmd = @'
    # Standalone Ubuntu Desktop + Local Firefox Workstation profile
    - |
      cat >/target/tmp/oscar-desktop-postinstall.sh <<'OSCAR_DESKTOP_EOF'
      #!/usr/bin/env bash
      set -Eeuo pipefail
      mkdir -p /etc/oscar
      printf 'desktop\n' >/etc/oscar/install-profile
      touch /etc/oscar/desktop-profile
      chmod 0644 /etc/oscar/install-profile /etc/oscar/desktop-profile
__AUTH_KEYS_BLOCK__
      if ! id -u "__OP_USER__" >/dev/null 2>&1; then
        useradd -m -s /bin/bash -c "OSCAR Local Operator" "__OP_USER__"
      fi
__OP_PW_BLOCK__
      cat >/usr/local/bin/oscar-open-console <<'OSCAR_OPEN_EOF'
      #!/usr/bin/env bash
      set -Eeuo pipefail
      host="__HOST_VAL__"
      port="443"
      for env_file in /srv/oscar/oscar-*-ubuntu-x86_64-offline-full/.env /srv/oscar/oscar-*/.env; do
        if [ -r "$env_file" ]; then
          h=$(awk -F= '$1 == "OSCAR_HOSTNAME" { print substr($0, index($0, "=") + 1); exit }' "$env_file" | tr -d '"\r\n[:space:]')
          p=$(awk -F= '$1 == "OSCAR_HTTPS_PORT" { print substr($0, index($0, "=") + 1); exit }' "$env_file" | tr -d '"\r\n[:space:]')
          [ -n "$h" ] && host="$h"
          [ -n "$p" ] && port="$p"
          break
        fi
      done
      if [ "$port" = "443" ]; then
        url="https://${host}/"
      else
        url="https://${host}:${port}/"
      fi
      if [ "${1:-}" = "--admin" ]; then
        url="${url}admin/"
      fi
      if command -v firefox >/dev/null 2>&1; then
        exec firefox "$url"
      elif [ -x /snap/bin/firefox ]; then
        exec /snap/bin/firefox "$url"
      elif command -v xdg-open >/dev/null 2>&1; then
        exec xdg-open "$url"
      else
        printf 'Open %s in a web browser.\n' "$url" >&2
        exit 1
      fi
      OSCAR_OPEN_EOF
      chmod 0755 /usr/local/bin/oscar-open-console
      mkdir -p /usr/share/applications /etc/skel/Desktop
      cat >/usr/share/applications/oscar-console.desktop <<'OSCAR_DESKTOP_ENTRY_EOF'
      [Desktop Entry]
      Type=Application
      Version=1.0
      Name=OSCAR Console
      Comment=Open the local OSCAR Radiation Portal Monitoring Console in Firefox
      Exec=/usr/local/bin/oscar-open-console
      Icon=web-browser
      Terminal=false
      Categories=Network;WebBrowser;
      OSCAR_DESKTOP_ENTRY_EOF
      chmod 0644 /usr/share/applications/oscar-console.desktop
      cp -f /usr/share/applications/oscar-console.desktop /etc/skel/Desktop/OSCAR-Console.desktop
      chmod 0755 /etc/skel/Desktop/OSCAR-Console.desktop
      install -d -m 0755 -o "__OP_USER__" -g "__OP_USER__" "/home/__OP_USER__/Desktop"
      cp -f /usr/share/applications/oscar-console.desktop "/home/__OP_USER__/Desktop/OSCAR-Console.desktop"
      chown "__OP_USER__:__OP_USER__" "/home/__OP_USER__/Desktop/OSCAR-Console.desktop"
      chmod 0755 "/home/__OP_USER__/Desktop/OSCAR-Console.desktop"
      cat >/usr/share/applications/oscar-first-boot-setup.desktop <<'OSCAR_SETUP_ENTRY_EOF'
      [Desktop Entry]
      Type=Application
      Version=1.0
      Name=OSCAR First-Boot Setup
      Comment=Launch the OSCAR First-Boot Provisioning Wizard in a terminal
      Exec=/bin/bash -lc "if command -v gnome-terminal >/dev/null 2>&1; then exec gnome-terminal -- /usr/local/bin/oscar-wizard; elif command -v ptyxis >/dev/null 2>&1; then exec ptyxis -- /usr/local/bin/oscar-wizard; elif command -v xdg-terminal-exec >/dev/null 2>&1; then exec xdg-terminal-exec /usr/local/bin/oscar-wizard; else exec x-terminal-emulator -e /usr/local/bin/oscar-wizard; fi"
      Icon=utilities-terminal
      Terminal=false
      Categories=System;Settings;
      OSCAR_SETUP_ENTRY_EOF
      chmod 0755 /usr/share/applications/oscar-first-boot-setup.desktop
      if id -u "__ADMIN_USER__" >/dev/null 2>&1; then
        install -d -m 0755 -o "__ADMIN_USER__" -g "__ADMIN_USER__" "/home/__ADMIN_USER__/Desktop"
        cp -f /usr/share/applications/oscar-first-boot-setup.desktop "/home/__ADMIN_USER__/Desktop/OSCAR-First-Boot-Setup.desktop"
        chown "__ADMIN_USER__:__ADMIN_USER__" "/home/__ADMIN_USER__/Desktop/OSCAR-First-Boot-Setup.desktop"
        chmod 0755 "/home/__ADMIN_USER__/Desktop/OSCAR-First-Boot-Setup.desktop"
      fi
      mkdir -p /usr/local/libexec /etc/xdg/autostart /etc/skel/.config/gnome-initial-setup
      cat >/usr/local/libexec/oscar-trust-desktop-launchers.sh <<'OSCAR_TRUST_LAUNCHERS_EOF'
      #!/usr/bin/env bash
      set -u
      if id -Gn 2>/dev/null | tr ' ' '\n' | grep -Fxq sudo; then
        if [ -f /usr/share/applications/oscar-first-boot-setup.desktop ] && [ ! -f /etc/oscar/wizard-completed ] && [ ! -f "$HOME/Desktop/OSCAR-First-Boot-Setup.desktop" ]; then
          mkdir -p "$HOME/Desktop" 2>/dev/null || true
          cp -f /usr/share/applications/oscar-first-boot-setup.desktop "$HOME/Desktop/OSCAR-First-Boot-Setup.desktop" 2>/dev/null || true
        fi
      fi
      command -v gio >/dev/null 2>&1 || exit 0
      for _attempt in 1 2 3 4 5; do
        _ok=true
        for _f in "$HOME/Desktop"/OSCAR-*.desktop; do
          [ -f "$_f" ] || continue
          chmod 0755 "$_f" 2>/dev/null || true
          if ! gio set -t string "$_f" metadata::trusted true 2>/dev/null; then
            _ok=false
          fi
        done
        $_ok && exit 0
        sleep 1
      done
      exit 0
      OSCAR_TRUST_LAUNCHERS_EOF
      chmod 0755 /usr/local/libexec/oscar-trust-desktop-launchers.sh
      cat >/etc/xdg/autostart/oscar-trust-desktop-launchers.desktop <<'OSCAR_TRUST_AUTOSTART_EOF'
      [Desktop Entry]
      Type=Application
      Version=1.0
      Name=Trust OSCAR Desktop Launchers
      Exec=/usr/local/libexec/oscar-trust-desktop-launchers.sh
      OnlyShowIn=GNOME;
      NoDisplay=true
      X-GNOME-Autostart-enabled=true
      OSCAR_TRUST_AUTOSTART_EOF
      chmod 0644 /etc/xdg/autostart/oscar-trust-desktop-launchers.desktop
      printf 'yes\n' >/etc/skel/.config/gnome-initial-setup-done
      printf 'yes\n' >/etc/skel/.config/gnome-initial-setup/upgrade-26.04-done
      chmod 0644 /etc/skel/.config/gnome-initial-setup-done /etc/skel/.config/gnome-initial-setup/upgrade-26.04-done
      for _gis_user in "__ADMIN_USER__" "__OP_USER__"; do
        if id -u "$_gis_user" >/dev/null 2>&1; then
          install -d -m 0755 -o "$_gis_user" -g "$_gis_user" "/home/$_gis_user/.config" "/home/$_gis_user/.config/gnome-initial-setup"
          printf 'yes\n' >"/home/$_gis_user/.config/gnome-initial-setup-done"
          printf 'yes\n' >"/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
          chown "$_gis_user:$_gis_user" "/home/$_gis_user/.config/gnome-initial-setup-done" "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
          chmod 0644 "/home/$_gis_user/.config/gnome-initial-setup-done" "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
        fi
      done
      if id -u "__OP_USER__" >/dev/null 2>&1; then
        install -d -m 0755 -o "__OP_USER__" -g "__OP_USER__" "/home/__OP_USER__/.config/autostart"
        cat >"/home/__OP_USER__/.config/autostart/update-notifier.desktop" <<'OSCAR_NO_UPDATENOTIFIER_EOF'
      [Desktop Entry]
      Type=Application
      Name=Update Notifier
      Hidden=true
      X-GNOME-Autostart-enabled=false
      OSCAR_NO_UPDATENOTIFIER_EOF
        chown "__OP_USER__:__OP_USER__" "/home/__OP_USER__/.config/autostart/update-notifier.desktop"
        chmod 0644 "/home/__OP_USER__/.config/autostart/update-notifier.desktop"
      fi
      mkdir -p /etc/dconf/profile /etc/dconf/db/local.d
      cat >/etc/dconf/profile/user <<'OSCAR_DCONF_PROFILE_EOF'
      user-db:user
      system-db:local
      OSCAR_DCONF_PROFILE_EOF
      chmod 0644 /etc/dconf/profile/user
      cat >/etc/dconf/db/local.d/00-oscar-workstation <<'OSCAR_DCONF_WORKSTATION_EOF'
      [org/gnome/settings-daemon/plugins/power]
      sleep-inactive-ac-type='nothing'
      sleep-inactive-ac-timeout=0
      power-button-action='interactive'

      [org/gnome/desktop/session]
      idle-delay=uint32 0

      [com/ubuntu/update-notifier]
      no-show-notifications=true
      OSCAR_DCONF_WORKSTATION_EOF
      chmod 0644 /etc/dconf/db/local.d/00-oscar-workstation
      dconf update || true
      mkdir -p /etc/firefox/policies
      cat >/etc/firefox/policies/policies.json <<'OSCAR_FF_POLICY_EOF'
      {
        "policies": {
          "OverrideFirstRunPage": "",
          "DontCheckDefaultBrowser": true,
          "DisableTelemetry": true,
          "Certificates": {
            "ImportEnterpriseRoots": true
          },
          "ManagedBookmarks": [
            {
              "toplevel_name": "OSCAR"
            },
            {
              "name": "OSCAR Console",
              "url": "https://__HOST_VAL__/"
            },
            {
              "name": "OSCAR Admin",
              "url": "https://__HOST_VAL__/admin/"
            }
          ]
        }
      }
      OSCAR_FF_POLICY_EOF
      chmod 0644 /etc/firefox/policies/policies.json
      OSCAR_DESKTOP_EOF
      chmod 0700 /target/tmp/oscar-desktop-postinstall.sh
      curtin in-target --target=/target -- bash /tmp/oscar-desktop-postinstall.sh
      rm -f /target/tmp/oscar-desktop-postinstall.sh
'@
        $desktopLateCmd = ($desktopLateCmd -replace "`r`n", "`n").Replace('__HOST_VAL__', $HostVal).Replace('__ADMIN_USER__', $UserVal).Replace('__OP_USER__', $OpUser).Replace('__AUTH_KEYS_BLOCK__', $authKeysBlock).Replace('__OP_PW_BLOCK__', $opPwBlock)
        $outLines.Add($desktopLateCmd)
    }
    return (($outLines -join "`n") + "`n")
}

function Update-AutoinstallGrubCfg([string]$GrubPath) {
    if (-not $GrubPath -or -not (Test-Path -LiteralPath $GrubPath -PathType Leaf)) {
        throw "GRUB configuration file not found: $GrubPath"
    }
    $quirkArgs = 'autoinstall ds=nocloud usb-storage.quirks=0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u usbcore.quirks=0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k'
    $rawText = [IO.File]::ReadAllText($GrubPath, $Utf8NoBom) -replace "`r`n", "`n"
    $hasTrailingNl = $rawText.EndsWith("`n")
    $lines = $rawText -split "`n"
    $outLines = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        $mod = $line -replace 'set timeout=30', 'set timeout=5'
        if ($mod -match '^(\s*linux(?:efi)?\s+/casper/(?:hwe-)?vmlinuz\b.*?)\s+---(\s*.*)$' -and $mod -notmatch '(?<!\S)autoinstall(?!\S)') {
            $prefix = $Matches[1].TrimEnd()
            $suffix = $Matches[2]
            $mod = "$prefix $quirkArgs ---$suffix"
        }
        $outLines.Add($mod)
    }
    $result = $outLines -join "`n"
    if ($hasTrailingNl -and -not $result.EndsWith("`n")) {
        $result += "`n"
    }
    Set-ItemProperty -LiteralPath $GrubPath -Name IsReadOnly -Value $false -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($GrubPath, $result, $Utf8NoBom)
}

function Test-IsoMatchesInstallProfile([string]$IsoRoot, [string]$Profile, [string]$IsoFilePath) {
    $casperDir = Join-Path $IsoRoot 'casper'
    $diskInfoPath = Join-Path (Join-Path $IsoRoot '.disk') 'info'
    $diskInfo = ''
    if (Test-Path -LiteralPath $diskInfoPath -PathType Leaf) {
        try { $diskInfo = ([IO.File]::ReadAllText($diskInfoPath, $Utf8NoBom)).Trim() } catch {}
    }
    $hasServerSquash = $false
    $hasDesktopSquash = $false
    if (Test-Path -LiteralPath $casperDir -PathType Container) {
        $squashFiles = @(Get-ChildItem -LiteralPath $casperDir -Filter '*.squashfs' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLowerInvariant() })
        foreach ($sf in $squashFiles) {
            if ($sf -like 'ubuntu-server*') { $hasServerSquash = $true }
            if ($sf -like 'minimal.standard*' -or $sf -eq 'minimal.squashfs' -or $sf -eq 'filesystem.squashfs') { $hasDesktopSquash = $true }
        }
    }
    $isServerIso = $hasServerSquash -or ($diskInfo -match 'Ubuntu-Server')
    $isDesktopIso = (-not $isServerIso) -and ($hasDesktopSquash -or ($diskInfo -match '^Ubuntu\s+\d+\.\d+' -and $diskInfo -notmatch 'Server'))

    if ($Profile -eq 'desktop' -and $isServerIso) {
        throw "Selected ISO '$(Split-Path -Leaf $IsoFilePath)' is an Ubuntu Server ISO ($diskInfo), which cannot be used with -InstallProfile desktop. Download ubuntu-24.04.x-desktop-amd64.iso (or 26.04 Desktop LTS) or switch to -InstallProfile server."
    }
    if ($Profile -eq 'server' -and $isDesktopIso) {
        throw "Selected ISO '$(Split-Path -Leaf $IsoFilePath)' is an Ubuntu Desktop ISO ($diskInfo), which cannot be used with -InstallProfile server. Download ubuntu-24.04.x-live-server-amd64.iso (or 26.04 Live Server LTS) or switch to -InstallProfile desktop."
    }
}

function Get-ProtectedDiskNumbers {
    $protected = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($d in @(Get-Disk)) {
        $isAllowedBus = ($d.BusType -eq 'USB') -or ($AllowVirtualDisk -and $d.BusType -eq 'File Backed Virtual')
        if ($d.IsBoot -or $d.IsSystem -or -not $isAllowedBus) {
            [void]$protected.Add([int]$d.Number)
        }
    }
    $sysDriveLetter = ($env:SystemDrive -replace ':', '').Trim()
    $releaseRootLetter = ([IO.Path]::GetPathRoot($ReleaseDir) -replace '[:\\]', '').Trim()
    foreach ($dl in @($sysDriveLetter, $releaseRootLetter)) {
        if ($dl -match '^[A-Za-z]$') {
            $part = Get-Partition -DriveLetter $dl -ErrorAction SilentlyContinue
            if ($part) { [void]$protected.Add([int]$part.DiskNumber) }
        }
    }
    foreach ($vol in @(Get-Volume -ErrorAction SilentlyContinue)) {
        if ($vol.FileSystemLabel -eq 'OSCAR_BACKUP' -and $vol.DriveLetter) {
            $part = Get-Partition -DriveLetter $vol.DriveLetter -ErrorAction SilentlyContinue
            if ($part) { [void]$protected.Add([int]$part.DiskNumber) }
        }
    }
    return @($protected)
}

function Get-CandidateUsbDisks {
    $protected = @(Get-ProtectedDiskNumbers)
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($d in @(Get-Disk | Sort-Object Number)) {
        if ($protected -contains [int]$d.Number) { continue }
        $isAllowedBus = ($d.BusType -eq 'USB') -or ($AllowVirtualDisk -and $d.BusType -eq 'File Backed Virtual')
        if (-not $isAllowedBus) { continue }
        if ($d.Size -lt 8GB) { continue }
        $hasBackupLabel = $false
        foreach ($p in @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue)) {
            $v = $p | Get-Volume -ErrorAction SilentlyContinue
            if ($v -and $v.FileSystemLabel -eq 'OSCAR_BACKUP') {
                $hasBackupLabel = $true
            }
        }
        if ($hasBackupLabel) { continue }
        $results.Add([pscustomobject]@{
            DiskNumber     = [int]$d.Number
            FriendlyName   = [string]$d.FriendlyName
            SerialNumber   = [string]$d.SerialNumber
            SizeGiB        = [Math]::Round(($d.Size / 1GB), 1)
            PartitionStyle = [string]$d.PartitionStyle
        })
    }
    return $results
}

function Resolve-DefaultOneSheetPdfPath([string]$HostVal) {
    $slug = [Regex]::Replace($HostVal, '[^A-Za-z0-9._-]', '_')
    if (-not $slug) { $slug = 'oscar-host' }
    $ts = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
    $baseDir = [Environment]::GetFolderPath('Desktop')
    if (-not $baseDir -or -not (Test-Path -LiteralPath $baseDir -PathType Container)) {
        $baseDir = [Environment]::GetFolderPath('MyDocuments')
    }
    if (-not $baseDir -or -not (Test-Path -LiteralPath $baseDir -PathType Container)) {
        $baseDir = (Get-Location).Path
    }
    return (Join-Path $baseDir "OSCAR-Install-OneSheet-$slug-$ts.pdf")
}

function Protect-LocalOneSheetPdfAcl([string]$PdfPath) {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    if (-not (Test-Path -LiteralPath $PdfPath -PathType Leaf)) { return }
    try {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $sysSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
        $adminSid = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
        foreach ($sid in @($currentSid, $sysSid, $adminSid)) {
            if ($sid) {
                $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $sid,
                    [System.Security.AccessControl.FileSystemRights]::FullControl,
                    [System.Security.AccessControl.AccessControlType]::Allow
                )
                $acl.AddAccessRule($rule)
            }
        }
        [System.IO.File]::SetAccessControl($PdfPath, $acl)
    } catch {}
}

function New-TechnicianOneSheetPdf(
    [string]$OutputPath,
    [string]$HostVal,
    [string]$UserVal,
    [string]$LinuxPasswordPlain,
    [bool]$LinuxPasswordHashedOnly,
    [bool]$ReqSudoPw,
    [string]$LuksPass,
    [bool]$KeysOnly,
    [string[]]$AuthorizedKeys,
    [string]$OscarWebPasswordPlain,
    [bool]$OscarWebPasswordHashedOnly,
    [bool]$AutoInitFirstBoot,
    [string]$UbuntuIso,
    [string]$BundleZip,
    [string]$BundleSha256,
    [string]$PreconfiguredLanesFile,
    [string]$SeedDir,
    [string[]]$ExtraSeedFiles,
    [string]$TargetDesc,
    [string[]]$BundledManuals,
    [string]$InstallProfile = 'server',
    [string]$OperatorUser = 'oscarop',
    [string]$OperatorPasswordPlain = '',
    [bool]$OperatorPasswordHashedOnly = $false
) {
    $fullOut = [IO.Path]::GetFullPath($OutputPath)
    if (-not (Initialize-OscarOneSheetPdfWriter)) { return '' }
    $spec = New-Object OscarOneSheetSpec
    $spec.Hostname = $HostVal
    $spec.Username = $UserVal
    $spec.LinuxPasswordPlain = $LinuxPasswordPlain
    $spec.LinuxPasswordHashedOnly = $LinuxPasswordHashedOnly
    $spec.RequireSudoPassword = $ReqSudoPw
    $spec.LuksPassphrase = $LuksPass
    $spec.SshKeysOnly = $KeysOnly
    $spec.SshKeys = if ($AuthorizedKeys) { [string[]]$AuthorizedKeys } else { @() }
    $spec.OscarWebPasswordPlain = $OscarWebPasswordPlain
    $spec.OscarWebPasswordHashedOnly = $OscarWebPasswordHashedOnly
    $spec.AutoInitOscar = $AutoInitFirstBoot
    $spec.IsoPath = $UbuntuIso
    $spec.BundlePath = $BundleZip
    $spec.BundleSha256 = $BundleSha256
    $spec.LanesFile = $PreconfiguredLanesFile
    $spec.SeedDir = $SeedDir
    $spec.SeedFiles = if ($ExtraSeedFiles) { [string[]]$ExtraSeedFiles } else { @() }
    $spec.TargetDesc = $TargetDesc
    $spec.GeneratedUtc = [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm UTC')
    $spec.GeneratedLocal = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm')
    $spec.BundledManuals = if ($BundledManuals) { [string[]]$BundledManuals } else { @() }
    $spec.InstallProfile = if ($InstallProfile) { $InstallProfile } else { 'server' }
    $spec.OperatorUser = if ($OperatorUser) { $OperatorUser } else { 'oscarop' }
    $spec.OperatorPasswordPlain = $OperatorPasswordPlain
    $spec.OperatorPasswordHashedOnly = $OperatorPasswordHashedOnly

    [OscarOneSheetPdfWriter]::WritePdf($fullOut, $spec)
    Protect-LocalOneSheetPdfAcl $fullOut
    return $fullOut
}

function Invoke-BuildAutoinstallUsb(
    [int]$TargetDiskNumber,
    [string]$UbuntuIso,
    [string]$BundleZip,
    [string]$HostVal,
    [string]$UserVal,
    [string]$PassHash,
    [string]$LinuxPasswordPlain,
    [string]$LuksPass,
    [bool]$ReqSudoPw,
    [bool]$KeysOnly,
    [string[]]$AuthorizedKeys,
    [string]$OscarWebPassHash,
    [string]$OscarWebPasswordPlain,
    [string]$PreconfiguredLanesFile,
    [bool]$AutoInitFirstBoot,
    [string]$SeedDir,
    [string[]]$ExtraSeedFiles,
    [string]$OneSheetPdfOutPath,
    [bool]$SkipOneSheetPdf,
    [scriptblock]$Logger,
    [string]$InstallProfile = 'server',
    [string]$OperatorUser = 'oscarop',
    [string]$OperatorPassHash = '',
    [string]$OperatorPasswordPlain = '',
    [string]$TargetLang = 'en',
    [string]$KbLayout = 'us',
    [string]$TzVal = 'UTC',
    [string]$HandoverHtmlOutPath = '',
    [bool]$SkipHandoverHtml = $false
) {
    $emit = {
        param([string]$Msg, [int]$Pct)
        if ($Logger) { & $Logger $Msg $Pct }
        else { Write-Host "==> $Msg" -ForegroundColor Cyan }
    }

    if ($InstallProfile -ne 'server' -and $InstallProfile -ne 'desktop') {
        throw "Unsupported InstallProfile '$InstallProfile' (expected 'server' or 'desktop')."
    }
    if (-not (Test-ValidHostname $HostVal)) {
        throw "Invalid Hostname '$HostVal' (use letters, digits, and hyphens)."
    }
    if (-not (Test-ValidLinuxUsername $UserVal)) {
        throw "Invalid Linux Username '$UserVal' (use lowercase letters, digits, underscore, or hyphen)."
    }
    if ($InstallProfile -eq 'desktop') {
        if (-not (Test-ValidLinuxUsername $OperatorUser)) {
            throw "Invalid Local Operator Username '$OperatorUser' (use lowercase letters, digits, underscore, or hyphen)."
        }
        if ($OperatorUser -eq 'root' -or $OperatorUser -eq $UserVal) {
            throw "Local Operator Username '$OperatorUser' must differ from 'root' and Linux Admin Username '$UserVal'."
        }
    }
    if (-not $PassHash) {
        $generatedLinuxPw = New-RandomUsbPassword 20
        $PassHash = Invoke-OscarSha512Crypt $generatedLinuxPw ''
        if (-not $SkipOneSheetPdf) { $LinuxPasswordPlain = $generatedLinuxPw }
        & $emit "No Linux password provided; generated a unique random per-USB initial password for '$UserVal'." 3
        $generatedLinuxPw = ''
    }
    if ($InstallProfile -eq 'desktop' -and -not $OperatorPassHash) {
        $generatedOpPw = New-RandomUsbPassword 20
        $OperatorPassHash = Invoke-OscarSha512Crypt $generatedOpPw ''
        if (-not $SkipOneSheetPdf) { $OperatorPasswordPlain = $generatedOpPw }
        & $emit "No local operator password provided; generated a unique random per-USB initial password for '$OperatorUser'." 4
        $generatedOpPw = ''
    }
    $isoFlavorLabel = if ($InstallProfile -eq 'desktop') { 'Ubuntu 24.04 / 26.04 Desktop LTS ISO' } else { 'Ubuntu 24.04 / 26.04 Live Server LTS ISO' }
    if (-not $UbuntuIso -or -not (Test-Path -LiteralPath $UbuntuIso -PathType Leaf)) {
        throw "$isoFlavorLabel not found: $UbuntuIso"
    }
    $UbuntuIso = [IO.Path]::GetFullPath($UbuntuIso)

    $candidates = @(Get-CandidateUsbDisks)
    $selectedCandidate = $candidates | Where-Object { $_.DiskNumber -eq $TargetDiskNumber } | Select-Object -First 1
    if (-not $selectedCandidate) {
        throw "DiskNumber $TargetDiskNumber is missing, internal/non-USB, smaller than 8 GiB, or protected (OS / OSCAR_BACKUP)."
    }

    if ($InstallProfile -eq 'desktop' -and $selectedCandidate.SizeGiB -lt 14) {
        throw "Selected USB drive ($($selectedCandidate.SizeGiB) GiB) is too small for the Ubuntu Desktop autoinstall profile (requires a 16+ GiB USB drive for the 8 GiB UBUNTU_LIVE partition plus OSCAR_MEDIA)."
    }
    if ($BundleZip) {
        if (-not (Test-Path -LiteralPath $BundleZip -PathType Leaf)) {
            throw "Ubuntu offline bundle ZIP not found: $BundleZip"
        }
        $BundleZip = [IO.Path]::GetFullPath($BundleZip)
        if ($selectedCandidate.SizeGiB -lt 14) {
            throw "Selected USB drive ($($selectedCandidate.SizeGiB) GiB) is too small to hold both Ubuntu LTS Live ISO and the OSCAR offline bundle (use a 16+ GiB USB drive)."
        }
    }
    if ($LuksPass -and $LuksPass.Length -lt 12) {
        throw 'LUKS2 full-disk encryption passphrase must contain at least 12 characters.'
    }
    if ($KeysOnly -and $AuthorizedKeys.Count -eq 0) {
        throw 'SSH keys only mode requires at least one SSH public key so SSH access is not locked out.'
    }
    if ($SeedDir -and -not (Test-Path -LiteralPath $SeedDir -PathType Container)) {
        throw "Seed directory not found: $SeedDir"
    }
    if ($PreconfiguredLanesFile) {
        if (-not (Test-Path -LiteralPath $PreconfiguredLanesFile -PathType Leaf)) {
            throw "Pre-configured lanes file not found: $PreconfiguredLanesFile"
        }
        $ext = ([IO.Path]::GetExtension($PreconfiguredLanesFile)).ToLowerInvariant()
        if ($ext -ne '.csv' -and $ext -ne '.json') {
            throw "-LanesFile must be a .csv lane spreadsheet or .json SensorHub/OSCAR configuration: $PreconfiguredLanesFile"
        }
    }
    if ($AutoInitFirstBoot) {
        if (-not $BundleZip) {
            throw '-AutoInitOscar requires -OfflineBundlePath (oscar-*-ubuntu-x86_64-offline-full.zip).'
        }
        if (-not $OscarWebPassHash) {
            throw '-AutoInitOscar requires an initial OSCAR Web admin password (-OscarAdminPasswordFile or GUI/TUI entry).'
        }
    }
    foreach ($sf in $ExtraSeedFiles) {
        if ($sf -and -not (Test-Path -LiteralPath $sf -PathType Leaf)) {
            throw "Seed file not found: $sf"
        }
    }

    & $emit "Rendering cloud-init autoinstall profile '$InstallProfile' for '$HostVal' (admin '$UserVal', lang '$TargetLang', kb '$KbLayout')..." 5
    $userDataContent = Build-CustomUserData $TemplateUserData $HostVal $UserVal $PassHash $LuksPass $ReqSudoPw $KeysOnly $AuthorizedKeys $InstallProfile $OperatorUser $OperatorPassHash $TargetLang $KbLayout $TzVal
    $metaDataContent = [IO.File]::ReadAllText($TemplateMetaData, $Utf8NoBom) -replace "`r`n", "`n"
    foreach ($helperPath in @($TemplateStageOscar, $TemplateUnpackBundle, $TemplateOscarWizard)) {
        if (-not (Test-Path -LiteralPath $helperPath -PathType Leaf)) {
            throw "Missing autoinstall CIDATA helper: $helperPath"
        }
    }
    $stageOscarContent = [IO.File]::ReadAllText($TemplateStageOscar, $Utf8NoBom) -replace "`r`n", "`n"
    $unpackBundleContent = [IO.File]::ReadAllText($TemplateUnpackBundle, $Utf8NoBom) -replace "`r`n", "`n"
    $oscarWizardContent = [IO.File]::ReadAllText($TemplateOscarWizard, $Utf8NoBom) -replace "`r`n", "`n"

    $mountedIso = $null
    try {
        & $emit "Mounting $isoFlavorLabel ($UbuntuIso)..." 10
        $mountedIso = Mount-DiskImage -ImagePath $UbuntuIso -StorageType ISO -Access ReadOnly -PassThru
        $isoVol = $mountedIso | Get-Volume
        if (-not $isoVol -or -not $isoVol.DriveLetter) {
            throw "Windows mounted $UbuntuIso without assigning a drive letter."
        }
        $isoRoot = "$($isoVol.DriveLetter):\"
        if (-not (Test-Path -LiteralPath (Join-Path $isoRoot 'EFI\boot\bootx64.efi'))) {
            throw "Mounted ISO at $isoRoot does not contain EFI\boot\bootx64.efi (verify it is an x86-64 $isoFlavorLabel)."
        }
        Test-IsoMatchesInstallProfile $isoRoot $InstallProfile $UbuntuIso

        & $emit "Clearing and initializing USB Disk $TargetDiskNumber ($($selectedCandidate.SizeGiB) GiB $($selectedCandidate.FriendlyName)) as GPT..." 18
        $preDiskObj = Get-Disk -Number $TargetDiskNumber
        if ($preDiskObj.IsReadOnly) {
            throw "USB Disk $TargetDiskNumber is read-only (likely blocked by a hardware write-protect switch or corporate USB DLP policy). Use an approved staging PC or unlock the drive."
        }
        Clear-Disk -Number $TargetDiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction SilentlyContinue
        $diskObj = Get-Disk -Number $TargetDiskNumber
        if ($diskObj.PartitionStyle -eq 'RAW') {
            Initialize-Disk -Number $TargetDiskNumber -PartitionStyle GPT
        } else {
            Set-Disk -Number $TargetDiskNumber -PartitionStyle GPT
        }

        $liveSizeBytes = if ($InstallProfile -eq 'desktop') { 8GB } else { 6GB }
        $liveSizeLabel = if ($InstallProfile -eq 'desktop') { '8 GiB' } else { '6 GiB' }
        & $emit "Creating UBUNTU_LIVE ($liveSizeLabel FAT32), CIDATA (64 MiB FAT32), and OSCAR_MEDIA (exFAT) partitions..." 28
        $pLive = New-Partition -DiskNumber $TargetDiskNumber -Size $liveSizeBytes -AssignDriveLetter
        Format-Volume -Partition $pLive -FileSystem FAT32 -NewFileSystemLabel 'UBUNTU_LIVE' -Confirm:$false | Out-Null

        $pCidata = New-Partition -DiskNumber $TargetDiskNumber -Size 64MB -AssignDriveLetter
        Format-Volume -Partition $pCidata -FileSystem FAT32 -NewFileSystemLabel 'CIDATA' -Confirm:$false | Out-Null

        $pMedia = New-Partition -DiskNumber $TargetDiskNumber -UseMaximumSize -AssignDriveLetter
        Format-Volume -Partition $pMedia -FileSystem exFAT -NewFileSystemLabel 'OSCAR_MEDIA' -Confirm:$false | Out-Null

        $liveDrive = "$((Get-Partition -DiskNumber $TargetDiskNumber -PartitionNumber $pLive.PartitionNumber).DriveLetter):\"
        $cidataDrive = "$((Get-Partition -DiskNumber $TargetDiskNumber -PartitionNumber $pCidata.PartitionNumber).DriveLetter):\"
        $mediaDrive = "$((Get-Partition -DiskNumber $TargetDiskNumber -PartitionNumber $pMedia.PartitionNumber).DriveLetter):\"

        & $emit "Copying $isoFlavorLabel files to $liveDrive (preserving signed UEFI Secure Boot binaries)..." 42
        & robocopy.exe $isoRoot $liveDrive /E /COPY:DAT /R:2 /W:1 /NFL /NDL /NJH /NJS | Out-Null
        if ($LASTEXITCODE -ge 8) {
            throw "robocopy failed copying Ubuntu ISO files to $liveDrive (exit code $LASTEXITCODE)."
        }

        $grubCfgPath = Join-Path $liveDrive 'boot\grub\grub.cfg'
        if (Test-Path -LiteralPath $grubCfgPath -PathType Leaf) {
            Update-AutoinstallGrubCfg $grubCfgPath
        }

        & $emit "Writing cloud-init autoinstall profile and staging helpers to $cidataDrive (CIDATA)..." 68
        [IO.File]::WriteAllText((Join-Path $cidataDrive 'user-data'), $userDataContent, $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $cidataDrive 'meta-data'), $metaDataContent, $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $cidataDrive 'stage-oscar.sh'), $stageOscarContent, $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $cidataDrive 'oscar-unpack-bundle.py'), $unpackBundleContent, $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $cidataDrive 'oscar-wizard'), $oscarWizardContent, $Utf8NoBom)
        foreach ($extraTuple in @(
            @($TemplateApplianceConsole, 'oscar-appliance-console.py'),
            @($TemplateCaptureFailure, 'oscar-capture-install-failure.sh'),
            @($TemplateInstallerLib, 'oscar-installer-lib.py')
        )) {
            if (Test-Path -LiteralPath $extraTuple[0] -PathType Leaf) {
                $txt = ([IO.File]::ReadAllText($extraTuple[0], $Utf8NoBom)) -replace "`r`n", "`n"
                [IO.File]::WriteAllText((Join-Path $cidataDrive $extraTuple[1]), $txt, $Utf8NoBom)
            }
        }
        if (Test-Path -LiteralPath $TemplateLocalesDir -PathType Container) {
            $ciLocDir = Join-Path $cidataDrive 'locales'
            New-Item -ItemType Directory -Force -Path $ciLocDir | Out-Null
            Get-ChildItem -LiteralPath $TemplateLocalesDir -Filter '*.json' -File | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $ciLocDir $_.Name) -Force
            }
        }
        [IO.File]::WriteAllText((Join-Path $cidataDrive 'site-language'), "$TargetLang`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $cidataDrive 'site-keyboard'), "$KbLayout`n", $Utf8NoBom)

        $seedOutDir = Join-Path $mediaDrive 'seed'
        New-Item -ItemType Directory -Force -Path $seedOutDir | Out-Null

        $verifiedBundleSha = ''
        $bundledManualNames = New-Object System.Collections.Generic.List[string]
        if ($BundleZip) {
            $bundleLeaf = Split-Path -Leaf $BundleZip
            $destBundle = Join-Path $mediaDrive $bundleLeaf
            $destShaFile = "$destBundle.sha256"
            & $emit "Copying $bundleLeaf to $mediaDrive (OSCAR_MEDIA) and verifying SHA-256..." 78
            if (Get-Command Invoke-OscarRetryIo -ErrorAction SilentlyContinue) {
                Invoke-OscarRetryIo -OperationName "copy $bundleLeaf" -Action { Copy-Item -LiteralPath $BundleZip -Destination $destBundle -Force }
            } else {
                Copy-Item -LiteralPath $BundleZip -Destination $destBundle -Force
            }
            $expectedSha = ''
            if (Test-Path -LiteralPath "$BundleZip.sha256" -PathType Leaf) {
                $shaLine = (Get-Content -LiteralPath "$BundleZip.sha256" | Select-Object -First 1).Trim()
                $expectedSha = ($shaLine -split '\s+')[0].ToLowerInvariant()
            }
            $actualUsbSha = (Get-FileHash -LiteralPath $destBundle -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($expectedSha -and $actualUsbSha -cne $expectedSha) {
                throw "SHA-256 mismatch on USB copy ($destBundle): expected $expectedSha, got $actualUsbSha"
            }
            $verifiedBundleSha = $actualUsbSha
            [IO.File]::WriteAllText($destShaFile, "$actualUsbSha *$bundleLeaf`n", $Utf8NoBom)
            $bundleParentDir = Split-Path -Parent $BundleZip
            foreach ($searchDir in @($bundleParentDir, (Join-Path (Join-Path $ReleaseDir 'documentation') 'operator-manual'))) {
                if ($searchDir -and (Test-Path -LiteralPath $searchDir -PathType Container)) {
                    Get-ChildItem -LiteralPath $searchDir -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -like 'OSCAR-*-Administrator-Operator-Manual-*.pdf' -or $_.Name -like 'OSCAR-*-SHA256SUMS.txt' } |
                        ForEach-Object {
                            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $mediaDrive $_.Name) -Force
                            if (-not $bundledManualNames.Contains($_.Name)) { $bundledManualNames.Add($_.Name) }
                        }
                }
            }
        }

        if ($SeedDir) {
            & $emit "Staging seed directory ($SeedDir) onto OSCAR_MEDIA\seed..." 92
            Copy-Item -Path (Join-Path $SeedDir '*') -Destination $seedOutDir -Recurse -Force
        }
        foreach ($sf in $ExtraSeedFiles) {
            if ($sf) {
                Copy-Item -LiteralPath $sf -Destination (Join-Path $seedOutDir (Split-Path -Leaf $sf)) -Force
            }
        }
        if ($PreconfiguredLanesFile) {
            & $emit "Staging pre-configured lanes ($(Split-Path -Leaf $PreconfiguredLanesFile)) onto OSCAR_MEDIA\seed..." 94
            Copy-Item -LiteralPath $PreconfiguredLanesFile -Destination (Join-Path $seedOutDir (Split-Path -Leaf $PreconfiguredLanesFile)) -Force
        }
        if ($OscarWebPassHash) {
            [IO.File]::WriteAllText((Join-Path $seedOutDir 'oscar-admin-password.txt'), "$OscarWebPassHash`n", $Utf8NoBom)
        }
        if ($AutoInitFirstBoot) {
            $autoEnvText = "AUTO_INIT_OSCAR=true`nOSCAR_HOSTNAME=$HostVal`nOSCAR_HTTPS_PORT=443`n"
            [IO.File]::WriteAllText((Join-Path $seedOutDir 'auto-provision.env'), $autoEnvText, $Utf8NoBom)
        }

        if ($InstallProfile -eq 'desktop') {
            $readmeText = @"
OSCAR Bare-Metal Ubuntu Desktop 24.04 / 26.04 LTS Standalone Workstation USB
============================================================================
Generated UTC:   $([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))
Install Profile: Ubuntu Desktop + Local Firefox (Standalone Workstation)
Target Hostname: $HostVal
Admin Username:  $UserVal
Local Operator:  $OperatorUser (non-sudo/non-docker local browser user)

How to Install on Bare-Metal Standalone Workstation PC:
  1. Insert this USB drive into the target UEFI x86-64 PC (no internet needed).
  2. Power on and select this USB drive from the UEFI One-Time Boot Menu.
  3. Ubuntu Desktop LTS (ubuntu-desktop-minimal) installs automatically onto the
     internal NVMe/SSD (100% LVM capacity, USB drives excluded, USB-NVMe quirks
     and GNOME AC no-sleep policy enabled) and stages OSCAR into /srv/oscar/
     (verified and unpacked on first boot).
  4. Remove this USB drive when prompted at the end of installation and press Enter.
  5. Sign in as administrator '$UserVal' and double-click OSCAR-First-Boot-Setup
     on the Desktop (or open a terminal and run: sudo oscar-wizard) to finish
     offline host setup (Docker CE, OpenSSH, UFW, Firefox TLS trust) and initialize
     or restore OSCAR.
  6. For daily operations, sign in as non-privileged local operator '$OperatorUser'
     and double-click the OSCAR Console desktop icon (local Firefox automatically
     trusts OSCAR HTTPS via /etc/firefox/policies/policies.json).

Hardware Power Tip for 1-4 TB M.2 NVMe USB Backup Enclosures:
  High-capacity PCIe NVMe USB enclosures draw 6-8W inrush at spin-up. Connect them
  via a mains-powered USB 3.2 Gen 2 hub/dock or a dedicated rear/15W USB-C port
  rather than a 4.5W laptop USB-A port or a shared dual USB-C port next to another
  USB-C dongle.
"@
        } else {
            $readmeText = @"
OSCAR Bare-Metal Ubuntu Server 24.04 / 26.04 LTS Offline Autoinstall USB
========================================================================
Generated UTC:   $([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))
Install Profile: Ubuntu Server (Headless - Dedicated Portal)
Target Hostname: $HostVal
Admin Username:  $UserVal

How to Install on Bare-Metal Server / Laptop:
  1. Insert this USB drive into the target UEFI x86-64 machine (no internet needed).
  2. Power on and select this USB drive from the UEFI One-Time Boot Menu.
  3. Ubuntu Server LTS installs automatically onto the internal NVMe/SSD
     (100% LVM capacity, USB drives excluded, USB-NVMe stability quirks enabled)
     and stages OSCAR into /srv/oscar/ (verified and unpacked on first boot).
  4. Remove this USB drive when prompted at the end of installation and press Enter.
  5. Log in as '$UserVal' - the interactive OSCAR First-Boot Provisioning Wizard
     launches automatically (or run: sudo oscar-wizard), including optional
     Safe Bench / DR Clone Isolation when testing a backup while a live portal runs.

Hardware Power Tip for 1-4 TB M.2 NVMe USB Backup Enclosures:
  High-capacity PCIe NVMe USB enclosures draw 6-8W inrush at spin-up. Connect them
  via a mains-powered USB 3.2 Gen 2 hub/dock or a dedicated rear/15W USB-C port
  rather than a 4.5W laptop USB-A port or a shared dual USB-C port next to another
  USB-C dongle.
"@
        }
        [IO.File]::WriteAllText((Join-Path $mediaDrive 'README-BARE-METAL-INSTALL.txt'), ($readmeText -replace "`r`n", "`n"), $Utf8NoBom)

        $handoverData = @{
            hostname = $HostVal
            installProfile = $InstallProfile
            username = $UserVal
            operatorUser = $OperatorUser
            oscarVersion = $(if (Get-Command Get-OscarBundledVersion -ErrorAction SilentlyContinue) { Get-OscarBundledVersion $UbuntuDir } else { '4.5' })
            ubuntuVersion = $UbuntuVersion
            targetLanguage = $TargetLang
            keyboardLayout = $KbLayout
            timezone = $TzVal
            autoInitOscar = [bool]$AutoInitFirstBoot
            bundleName = $(if ($BundleZip) { Split-Path -Leaf $BundleZip } else { '' })
            bundleSha256 = $verifiedBundleSha
            isoName = $(if ($UbuntuIso) { Split-Path -Leaf $UbuntuIso } else { '' })
            lanesFile = $(if ($PreconfiguredLanesFile) { Split-Path -Leaf $PreconfiguredLanesFile } else { '' })
            staticNetwork = ''
            linuxPasswordPlain = $LinuxPasswordPlain
            oscarWebPasswordPlain = $OscarWebPasswordPlain
            operatorPasswordPlain = $OperatorPasswordPlain
            luksPassphrase = $LuksPass
        }
        if (-not $SkipHandoverHtml -and (Get-Command Write-OscarHandoverHtml -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $TemplateLocalesDir -PathType Container)) {
            [void](Write-OscarHandoverHtml -OutputPath (Join-Path $mediaDrive 'OSCAR-Handover-Guide.html') -LocalesDir $TemplateLocalesDir -Data $handoverData)
        }

        & $emit 'Flushing volume caches to USB media...' 96
        foreach ($dl in @($liveDrive[0], $cidataDrive[0], $mediaDrive[0])) {
            Write-VolumeCache -DriveLetter $dl -ErrorAction SilentlyContinue
        }

        $savedPdfPath = ''
        if (-not $SkipOneSheetPdf) {
            $pdfTarget = if ($OneSheetPdfOutPath) { $OneSheetPdfOutPath } else { Resolve-DefaultOneSheetPdfPath $HostVal }
            $usbSummary = "Disk $TargetDiskNumber ($($selectedCandidate.SizeGiB) GiB $($selectedCandidate.FriendlyName), Serial: $($selectedCandidate.SerialNumber))"
            & $emit "Generating printable Technician Handover One-Sheet PDF on local workstation (never stored on USB)..." 98
            $savedPdfPath = New-TechnicianOneSheetPdf `
                -OutputPath $pdfTarget `
                -HostVal $HostVal `
                -UserVal $UserVal `
                -LinuxPasswordPlain $LinuxPasswordPlain `
                -LinuxPasswordHashedOnly ([bool]($PassHash -and -not $LinuxPasswordPlain)) `
                -ReqSudoPw $ReqSudoPw `
                -LuksPass $LuksPass `
                -KeysOnly $KeysOnly `
                -AuthorizedKeys $AuthorizedKeys `
                -OscarWebPasswordPlain $OscarWebPasswordPlain `
                -OscarWebPasswordHashedOnly ([bool]($OscarWebPassHash -and -not $OscarWebPasswordPlain)) `
                -AutoInitFirstBoot $AutoInitFirstBoot `
                -UbuntuIso $UbuntuIso `
                -BundleZip $BundleZip `
                -BundleSha256 $verifiedBundleSha `
                -PreconfiguredLanesFile $PreconfiguredLanesFile `
                -SeedDir $SeedDir `
                -ExtraSeedFiles $ExtraSeedFiles `
                -TargetDesc $usbSummary `
                -BundledManuals $bundledManualNames.ToArray() `
                -InstallProfile $InstallProfile `
                -OperatorUser $OperatorUser `
                -OperatorPasswordPlain $OperatorPasswordPlain `
                -OperatorPasswordHashedOnly ([bool]($OperatorPassHash -and -not $OperatorPasswordPlain))
            & $emit "TECHNICIAN ONE-SHEET PDF (local only, NEVER stored on USB): $savedPdfPath" 99
        }
        if (-not $SkipHandoverHtml -and (Get-Command Write-OscarHandoverHtml -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $TemplateLocalesDir -PathType Container)) {
            $htmlTarget = if ($HandoverHtmlOutPath) { $HandoverHtmlOutPath } elseif ($savedPdfPath) { [IO.Path]::ChangeExtension($savedPdfPath, '.html') } else { '' }
            if ($htmlTarget) {
                [void](Write-OscarHandoverHtml -OutputPath $htmlTarget -LocalesDir $TemplateLocalesDir -Data $handoverData -IncludeSecrets)
                & $emit "11-LANGUAGE HANDOVER GUIDE HTML (local only, NEVER stored on USB): $htmlTarget" 99
            }
        }

        & $emit "SUCCESS: OSCAR Bare-Metal Autoinstall USB ready on Disk $TargetDiskNumber ($($selectedCandidate.FriendlyName)). Safe to eject and boot!" 100
        return $savedPdfPath
    } finally {
        if ($mountedIso) {
            Dismount-DiskImage -ImagePath $UbuntuIso -ErrorAction SilentlyContinue | Out-Null
        }
    }
}

function Show-AutoinstallUsbGui(
    [string]$InitialIso,
    [string]$InitialBundle,
    [string]$InitialHost,
    [string]$InitialUser,
    [string]$InitialLanesFile,
    [string]$InitialSeedDir,
    [string]$InitialProfile = 'server',
    [string]$InitialOperatorUser = 'oscarop'
) {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $startProfile = if ($InitialProfile -eq 'desktop') { 'desktop' } else { 'server' }
    $defaultIso = if ($InitialIso) { $InitialIso } else { Find-DefaultUbuntuIso $startProfile }
    $defaultBundle = if ($InitialBundle) { $InitialBundle } else { Find-DefaultFile 'oscar-*-ubuntu-x86_64-offline-full.zip' }
    $defaultPubKey = ''
    $sshDir = Join-Path $HOME '.ssh'
    if (Test-Path -LiteralPath $sshDir -PathType Container) {
        $foundPub = Get-ChildItem -LiteralPath $sshDir -Filter '*.pub' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($foundPub) { $defaultPubKey = $foundPub.FullName }
    }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'OSCAR Bare-Metal Ubuntu 24.04 / 26.04 LTS Offline Autoinstall USB Creator'
    $form.ClientSize = New-Object System.Drawing.Size(760, 944)
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $workArea = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    if ($workArea.Height -lt 980) {
        $form.AutoScroll = $true
        $form.ClientSize = New-Object System.Drawing.Size(778, [Math]::Max(680, $workArea.Height - 60))
    }

    $lblBanner = New-Object System.Windows.Forms.Label
    $lblBanner.Text = 'Build a UEFI Secure-Boot Ubuntu Server 24.04 / 26.04 LTS + Air-Gapped OSCAR Autoinstall USB Drive'
    $lblBanner.Font = New-Object System.Drawing.Font('Segoe UI', 10.5, [System.Drawing.FontStyle]::Bold)
    $lblBanner.Location = New-Object System.Drawing.Point(16, 10)
    $lblBanner.Size = New-Object System.Drawing.Size(728, 22)
    $form.Controls.Add($lblBanner)

    # 1. Install Profile Selection
    $lblProfile = New-Object System.Windows.Forms.Label
    $lblProfile.Text = '1. Install Profile:'
    $lblProfile.Location = New-Object System.Drawing.Point(16, 38)
    $lblProfile.Size = New-Object System.Drawing.Size(728, 18)
    $form.Controls.Add($lblProfile)

    $cmbProfile = New-Object System.Windows.Forms.ComboBox
    $cmbProfile.DropDownStyle = 'DropDownList'
    $cmbProfile.Location = New-Object System.Drawing.Point(16, 58)
    $cmbProfile.Size = New-Object System.Drawing.Size(728, 26)
    [void]$cmbProfile.Items.Add('Ubuntu Server (Headless - Preferred for Dedicated Portals)')
    [void]$cmbProfile.Items.Add('Ubuntu Desktop + Local Browser (Standalone Single-PC Workstation)')
    $cmbProfile.SelectedIndex = if ($startProfile -eq 'desktop') { 1 } else { 0 }
    $form.Controls.Add($cmbProfile)

    $getSelectedProfile = {
        if ($cmbProfile.SelectedIndex -eq 1) { return 'desktop' }
        return 'server'
    }

    # 2. USB Drive Selection
    $lblUsb = New-Object System.Windows.Forms.Label
    $lblUsb.Text = '2. Removable USB Drive (16+ GiB recommended; internal OS & OSCAR_BACKUP drives are hidden):'
    $lblUsb.Location = New-Object System.Drawing.Point(16, 90)
    $lblUsb.Size = New-Object System.Drawing.Size(620, 18)
    $form.Controls.Add($lblUsb)

    $cmbUsb = New-Object System.Windows.Forms.ComboBox
    $cmbUsb.DropDownStyle = 'DropDownList'
    $cmbUsb.Location = New-Object System.Drawing.Point(16, 110)
    $cmbUsb.Size = New-Object System.Drawing.Size(610, 26)
    $form.Controls.Add($cmbUsb)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = 'Refresh Drives'
    $btnRefresh.Location = New-Object System.Drawing.Point(634, 109)
    $btnRefresh.Size = New-Object System.Drawing.Size(110, 27)
    $form.Controls.Add($btnRefresh)

    # 3. Source Files
    $lblIso = New-Object System.Windows.Forms.Label
    $lblIso.Text = '3. Ubuntu Server 24.04 / 26.04 LTS ISO (ubuntu-*-live-server-amd64.iso):'
    $lblIso.Location = New-Object System.Drawing.Point(16, 142)
    $lblIso.Size = New-Object System.Drawing.Size(610, 18)
    $form.Controls.Add($lblIso)

    $txtIso = New-Object System.Windows.Forms.TextBox
    $txtIso.Text = $defaultIso
    $txtIso.Location = New-Object System.Drawing.Point(16, 162)
    $txtIso.Size = New-Object System.Drawing.Size(610, 24)
    $form.Controls.Add($txtIso)

    $btnIso = New-Object System.Windows.Forms.Button
    $btnIso.Text = 'Browse...'
    $btnIso.Location = New-Object System.Drawing.Point(634, 160)
    $btnIso.Size = New-Object System.Drawing.Size(110, 26)
    $btnIso.Add_Click({
        $prof = & $getSelectedProfile
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        if ($prof -eq 'desktop') {
            $dlg.Title = 'Select Ubuntu 24.04 / 26.04 Desktop LTS ISO'
            $dlg.Filter = 'Ubuntu Desktop LTS ISO (*.iso)|*desktop*.iso;*.iso|All Files (*.*)|*.*'
        } else {
            $dlg.Title = 'Select Ubuntu 24.04 / 26.04 Live Server LTS ISO'
            $dlg.Filter = 'Ubuntu Live Server ISO (*.iso)|*live-server*.iso;*.iso|All Files (*.*)|*.*'
        }
        if ($dlg.ShowDialog() -eq 'OK') { $txtIso.Text = $dlg.FileName }
    })
    $form.Controls.Add($btnIso)

    $lblBundle = New-Object System.Windows.Forms.Label
    $lblBundle.Text = '4. OSCAR Ubuntu Offline Full Archive (oscar-*-ubuntu-x86_64-offline-full.zip):'
    $lblBundle.Location = New-Object System.Drawing.Point(16, 192)
    $lblBundle.Size = New-Object System.Drawing.Size(610, 18)
    $form.Controls.Add($lblBundle)

    $txtBundle = New-Object System.Windows.Forms.TextBox
    $txtBundle.Text = $defaultBundle
    $txtBundle.Location = New-Object System.Drawing.Point(16, 212)
    $txtBundle.Size = New-Object System.Drawing.Size(610, 24)
    $form.Controls.Add($txtBundle)

    $btnBundle = New-Object System.Windows.Forms.Button
    $btnBundle.Text = 'Browse...'
    $btnBundle.Location = New-Object System.Drawing.Point(634, 210)
    $btnBundle.Size = New-Object System.Drawing.Size(110, 26)
    $btnBundle.Add_Click({
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Title = 'Select oscar-*-ubuntu-x86_64-offline-full.zip'
        $dlg.Filter = 'OSCAR Ubuntu Offline Bundle (*.zip)|*ubuntu*offline-full*.zip;*.zip|All Files (*.*)|*.*'
        if ($dlg.ShowDialog() -eq 'OK') { $txtBundle.Text = $dlg.FileName }
    })
    $form.Controls.Add($btnBundle)

    # 5. Identity & Security GroupBox
    $grpSec = New-Object System.Windows.Forms.GroupBox
    $grpSec.Text = '5. Target Server Identity & Hardening'
    $grpSec.Location = New-Object System.Drawing.Point(16, 244)
    $grpSec.Size = New-Object System.Drawing.Size(728, 254)
    $form.Controls.Add($grpSec)

    $lblHost = New-Object System.Windows.Forms.Label
    $lblHost.Text = 'Target Hostname:'
    $lblHost.Location = New-Object System.Drawing.Point(14, 24)
    $lblHost.Size = New-Object System.Drawing.Size(120, 20)
    $grpSec.Controls.Add($lblHost)

    $txtHost = New-Object System.Windows.Forms.TextBox
    $txtHost.Text = $InitialHost
    $txtHost.Location = New-Object System.Drawing.Point(140, 21)
    $txtHost.Size = New-Object System.Drawing.Size(200, 24)
    $grpSec.Controls.Add($txtHost)

    $lblUser = New-Object System.Windows.Forms.Label
    $lblUser.Text = 'Linux Admin User:'
    $lblUser.Location = New-Object System.Drawing.Point(364, 24)
    $lblUser.Size = New-Object System.Drawing.Size(125, 20)
    $grpSec.Controls.Add($lblUser)

    $txtUser = New-Object System.Windows.Forms.TextBox
    $txtUser.Text = $InitialUser
    $txtUser.Location = New-Object System.Drawing.Point(495, 21)
    $txtUser.Size = New-Object System.Drawing.Size(215, 24)
    $grpSec.Controls.Add($txtUser)

    $lblPw1 = New-Object System.Windows.Forms.Label
    $lblPw1.Text = 'Admin Password:'
    $lblPw1.Location = New-Object System.Drawing.Point(14, 55)
    $lblPw1.Size = New-Object System.Drawing.Size(120, 20)
    $grpSec.Controls.Add($lblPw1)

    $txtPw1 = New-Object System.Windows.Forms.TextBox
    $txtPw1.UseSystemPasswordChar = $true
    $txtPw1.Location = New-Object System.Drawing.Point(140, 52)
    $txtPw1.Size = New-Object System.Drawing.Size(200, 24)
    $grpSec.Controls.Add($txtPw1)

    $lblPw2 = New-Object System.Windows.Forms.Label
    $lblPw2.Text = 'Confirm Password:'
    $lblPw2.Location = New-Object System.Drawing.Point(364, 55)
    $lblPw2.Size = New-Object System.Drawing.Size(125, 20)
    $grpSec.Controls.Add($lblPw2)

    $txtPw2 = New-Object System.Windows.Forms.TextBox
    $txtPw2.UseSystemPasswordChar = $true
    $txtPw2.Location = New-Object System.Drawing.Point(495, 52)
    $txtPw2.Size = New-Object System.Drawing.Size(215, 24)
    $grpSec.Controls.Add($txtPw2)

    $chkSudo = New-Object System.Windows.Forms.CheckBox
    $chkSudo.Text = 'Require password for sudo (recommended when setting an Admin Password)'
    $chkSudo.Checked = $true
    $chkSudo.Location = New-Object System.Drawing.Point(14, 82)
    $chkSudo.Size = New-Object System.Drawing.Size(690, 22)
    $grpSec.Controls.Add($chkSudo)

    $chkLuks = New-Object System.Windows.Forms.CheckBox
    $chkLuks.Text = 'Enable LUKS2 Full-Disk Encryption (12+ chars):'
    $chkLuks.Location = New-Object System.Drawing.Point(14, 110)
    $chkLuks.Size = New-Object System.Drawing.Size(326, 22)
    $grpSec.Controls.Add($chkLuks)

    $txtLuks1 = New-Object System.Windows.Forms.TextBox
    $txtLuks1.UseSystemPasswordChar = $true
    $txtLuks1.Enabled = $false
    $txtLuks1.Location = New-Object System.Drawing.Point(346, 109)
    $txtLuks1.Size = New-Object System.Drawing.Size(175, 24)
    $grpSec.Controls.Add($txtLuks1)

    $txtLuks2 = New-Object System.Windows.Forms.TextBox
    $txtLuks2.UseSystemPasswordChar = $true
    $txtLuks2.Enabled = $false
    $txtLuks2.Location = New-Object System.Drawing.Point(535, 109)
    $txtLuks2.Size = New-Object System.Drawing.Size(175, 24)
    $grpSec.Controls.Add($txtLuks2)

    $chkLuks.Add_CheckedChanged({
        $txtLuks1.Enabled = $chkLuks.Checked
        $txtLuks2.Enabled = $chkLuks.Checked
    })

    $lblSsh = New-Object System.Windows.Forms.Label
    $lblSsh.Text = 'SSH Key (.pub):'
    $lblSsh.Location = New-Object System.Drawing.Point(14, 143)
    $lblSsh.Size = New-Object System.Drawing.Size(120, 20)
    $grpSec.Controls.Add($lblSsh)

    $txtSsh = New-Object System.Windows.Forms.TextBox
    $txtSsh.Text = $defaultPubKey
    $txtSsh.Location = New-Object System.Drawing.Point(140, 140)
    $txtSsh.Size = New-Object System.Drawing.Size(465, 24)
    $grpSec.Controls.Add($txtSsh)

    $btnSsh = New-Object System.Windows.Forms.Button
    $btnSsh.Text = 'Browse...'
    $btnSsh.Location = New-Object System.Drawing.Point(612, 138)
    $btnSsh.Size = New-Object System.Drawing.Size(98, 26)
    $btnSsh.Add_Click({
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Title = 'Select SSH Public Key (.pub)'
        $dlg.Filter = 'SSH Public Key (*.pub)|*.pub|All Files (*.*)|*.*'
        if ($dlg.ShowDialog() -eq 'OK') { $txtSsh.Text = $dlg.FileName }
    })
    $grpSec.Controls.Add($btnSsh)

    $chkKeysOnly = New-Object System.Windows.Forms.CheckBox
    $chkKeysOnly.Text = 'Disable SSH password login (SSH keys only)'
    $chkKeysOnly.Location = New-Object System.Drawing.Point(140, 169)
    $chkKeysOnly.Size = New-Object System.Drawing.Size(340, 22)
    $grpSec.Controls.Add($chkKeysOnly)

    # Local Operator Desktop User row (enabled only in Desktop profile)
    $lblOpUser = New-Object System.Windows.Forms.Label
    $lblOpUser.Text = 'Local Operator User:'
    $lblOpUser.Location = New-Object System.Drawing.Point(14, 200)
    $lblOpUser.Size = New-Object System.Drawing.Size(124, 20)
    $grpSec.Controls.Add($lblOpUser)

    $txtOpUser = New-Object System.Windows.Forms.TextBox
    $txtOpUser.Text = if ($InitialOperatorUser) { $InitialOperatorUser } else { 'oscarop' }
    $txtOpUser.Location = New-Object System.Drawing.Point(140, 197)
    $txtOpUser.Size = New-Object System.Drawing.Size(130, 24)
    $grpSec.Controls.Add($txtOpUser)

    $lblOpPw = New-Object System.Windows.Forms.Label
    $lblOpPw.Text = 'Operator Pw (blank=auto):'
    $lblOpPw.Location = New-Object System.Drawing.Point(280, 200)
    $lblOpPw.Size = New-Object System.Drawing.Size(165, 20)
    $grpSec.Controls.Add($lblOpPw)

    $txtOpPw1 = New-Object System.Windows.Forms.TextBox
    $txtOpPw1.UseSystemPasswordChar = $true
    $txtOpPw1.Location = New-Object System.Drawing.Point(448, 197)
    $txtOpPw1.Size = New-Object System.Drawing.Size(126, 24)
    $grpSec.Controls.Add($txtOpPw1)

    $txtOpPw2 = New-Object System.Windows.Forms.TextBox
    $txtOpPw2.UseSystemPasswordChar = $true
    $txtOpPw2.Location = New-Object System.Drawing.Point(584, 197)
    $txtOpPw2.Size = New-Object System.Drawing.Size(126, 24)
    $grpSec.Controls.Add($txtOpPw2)

    $lblOpHint = New-Object System.Windows.Forms.Label
    $lblOpHint.Text = 'Desktop profile only: non-sudo/non-docker local Firefox user (blank auto-generates onto One-Sheet PDF).'
    $lblOpHint.Font = New-Object System.Drawing.Font('Segoe UI', 8)
    $lblOpHint.ForeColor = [System.Drawing.Color]::DimGray
    $lblOpHint.Location = New-Object System.Drawing.Point(140, 225)
    $lblOpHint.Size = New-Object System.Drawing.Size(570, 18)
    $grpSec.Controls.Add($lblOpHint)

    # 6. Turnkey OSCAR Site Pre-Configuration (Fresh Install)
    $grpOscar = New-Object System.Windows.Forms.GroupBox
    $grpOscar.Text = '6. Turnkey OSCAR Site Pre-Configuration (Optional - Fresh Install)'
    $grpOscar.Location = New-Object System.Drawing.Point(16, 506)
    $grpOscar.Size = New-Object System.Drawing.Size(728, 118)
    $form.Controls.Add($grpOscar)

    $lblOPw1 = New-Object System.Windows.Forms.Label
    $lblOPw1.Text = 'OSCAR Web Password:'
    $lblOPw1.Location = New-Object System.Drawing.Point(14, 24)
    $lblOPw1.Size = New-Object System.Drawing.Size(124, 20)
    $grpOscar.Controls.Add($lblOPw1)

    $txtOPw1 = New-Object System.Windows.Forms.TextBox
    $txtOPw1.UseSystemPasswordChar = $true
    $txtOPw1.Location = New-Object System.Drawing.Point(140, 21)
    $txtOPw1.Size = New-Object System.Drawing.Size(200, 24)
    $grpOscar.Controls.Add($txtOPw1)

    $lblOPw2 = New-Object System.Windows.Forms.Label
    $lblOPw2.Text = 'Confirm (14+ chars):'
    $lblOPw2.Location = New-Object System.Drawing.Point(364, 24)
    $lblOPw2.Size = New-Object System.Drawing.Size(125, 20)
    $grpOscar.Controls.Add($lblOPw2)

    $txtOPw2 = New-Object System.Windows.Forms.TextBox
    $txtOPw2.UseSystemPasswordChar = $true
    $txtOPw2.Location = New-Object System.Drawing.Point(495, 21)
    $txtOPw2.Size = New-Object System.Drawing.Size(215, 24)
    $grpOscar.Controls.Add($txtOPw2)

    $lblLanes = New-Object System.Windows.Forms.Label
    $lblLanes.Text = 'Lanes CSV / JSON:'
    $lblLanes.Location = New-Object System.Drawing.Point(14, 56)
    $lblLanes.Size = New-Object System.Drawing.Size(124, 20)
    $grpOscar.Controls.Add($lblLanes)

    $txtLanes = New-Object System.Windows.Forms.TextBox
    $txtLanes.Text = $InitialLanesFile
    $txtLanes.Location = New-Object System.Drawing.Point(140, 53)
    $txtLanes.Size = New-Object System.Drawing.Size(465, 24)
    $grpOscar.Controls.Add($txtLanes)

    $btnLanes = New-Object System.Windows.Forms.Button
    $btnLanes.Text = 'Browse...'
    $btnLanes.Location = New-Object System.Drawing.Point(612, 51)
    $btnLanes.Size = New-Object System.Drawing.Size(98, 26)
    $btnLanes.Add_Click({
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Title = 'Select Pre-Configured Lanes CSV Spreadsheet or SensorHub config.json'
        $dlg.Filter = 'OSCAR Lanes CSV or JSON (*.csv;*.json)|*.csv;*.json|All Files (*.*)|*.*'
        if ($dlg.ShowDialog() -eq 'OK') { $txtLanes.Text = $dlg.FileName }
    })
    $grpOscar.Controls.Add($btnLanes)

    $chkAutoInit = New-Object System.Windows.Forms.CheckBox
    $chkAutoInit.Text = 'Auto-initialize OSCAR & pre-staged lanes on first boot (only add users & .pmtiles / diagram on site)'
    $chkAutoInit.Enabled = $false
    $chkAutoInit.Location = New-Object System.Drawing.Point(14, 86)
    $chkAutoInit.Size = New-Object System.Drawing.Size(698, 22)
    $grpOscar.Controls.Add($chkAutoInit)

    $syncAutoInitState = {
        $canAuto = ([bool]$txtOPw1.Text -and [bool]$txtBundle.Text.Trim())
        $wasEnabled = $chkAutoInit.Enabled
        $chkAutoInit.Enabled = $canAuto
        if ($canAuto -and -not $wasEnabled) {
            $chkAutoInit.Checked = $true
        } elseif (-not $canAuto) {
            $chkAutoInit.Checked = $false
        }
    }
    $txtOPw1.Add_TextChanged($syncAutoInitState)
    $txtBundle.Add_TextChanged($syncAutoInitState)

    # 7. Optional Extra Seed Directory
    $lblSeed = New-Object System.Windows.Forms.Label
    $lblSeed.Text = '7. Optional Extra Seed Folder (site-network.env, *.pmtiles, backup-key.txt):'
    $lblSeed.Location = New-Object System.Drawing.Point(16, 632)
    $lblSeed.Size = New-Object System.Drawing.Size(610, 18)
    $form.Controls.Add($lblSeed)

    $txtSeed = New-Object System.Windows.Forms.TextBox
    $txtSeed.Text = $InitialSeedDir
    $txtSeed.Location = New-Object System.Drawing.Point(16, 652)
    $txtSeed.Size = New-Object System.Drawing.Size(610, 24)
    $form.Controls.Add($txtSeed)

    $btnSeed = New-Object System.Windows.Forms.Button
    $btnSeed.Text = 'Browse...'
    $btnSeed.Location = New-Object System.Drawing.Point(634, 650)
    $btnSeed.Size = New-Object System.Drawing.Size(110, 26)
    $btnSeed.Add_Click({
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Select optional extra seed folder containing site-network.env / *.pmtiles / backup-key.txt'
        if ($dlg.ShowDialog() -eq 'OK') { $txtSeed.Text = $dlg.SelectedPath }
    })
    $form.Controls.Add($btnSeed)

    # 8. Printable Technician Handover One-Sheet PDF (Local Workstation Only)
    $chkOneSheet = New-Object System.Windows.Forms.CheckBox
    $chkOneSheet.Text = '8. Save printable Technician Handover One-Sheet PDF locally (NEVER written to USB):'
    $chkOneSheet.Checked = $true
    $chkOneSheet.Location = New-Object System.Drawing.Point(16, 684)
    $chkOneSheet.Size = New-Object System.Drawing.Size(610, 20)
    $form.Controls.Add($chkOneSheet)

    $txtOneSheet = New-Object System.Windows.Forms.TextBox
    $txtOneSheet.Text = Resolve-DefaultOneSheetPdfPath $InitialHost
    $txtOneSheet.Location = New-Object System.Drawing.Point(16, 706)
    $txtOneSheet.Size = New-Object System.Drawing.Size(610, 24)
    $form.Controls.Add($txtOneSheet)

    $btnOneSheet = New-Object System.Windows.Forms.Button
    $btnOneSheet.Text = 'Save As...'
    $btnOneSheet.Location = New-Object System.Drawing.Point(634, 704)
    $btnOneSheet.Size = New-Object System.Drawing.Size(110, 26)
    $btnOneSheet.Add_Click({
        $dlg = New-Object System.Windows.Forms.SaveFileDialog
        $dlg.Title = 'Save Printable Technician Handover One-Sheet PDF (Local Workstation Only)'
        $dlg.Filter = 'PDF Document (*.pdf)|*.pdf|All Files (*.*)|*.*'
        $dlg.DefaultExt = 'pdf'
        $dlg.FileName = Split-Path -Leaf (Resolve-DefaultOneSheetPdfPath ($txtHost.Text.Trim()))
        if ($dlg.ShowDialog() -eq 'OK') { $txtOneSheet.Text = $dlg.FileName }
    })
    $form.Controls.Add($btnOneSheet)

    $chkOneSheet.Add_CheckedChanged({
        $txtOneSheet.Enabled = $chkOneSheet.Checked
        $btnOneSheet.Enabled = $chkOneSheet.Checked
    })

    # Destructive Confirmation & Action Bar
    $lblConfirm = New-Object System.Windows.Forms.Label
    $lblConfirm.Text = 'Type ERASE-USB to unlock:'
    $lblConfirm.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    $lblConfirm.Location = New-Object System.Drawing.Point(16, 744)
    $lblConfirm.Size = New-Object System.Drawing.Size(175, 22)
    $form.Controls.Add($lblConfirm)

    $txtConfirm = New-Object System.Windows.Forms.TextBox
    $txtConfirm.Location = New-Object System.Drawing.Point(195, 742)
    $txtConfirm.Size = New-Object System.Drawing.Size(130, 24)
    $form.Controls.Add($txtConfirm)

    $btnBuild = New-Object System.Windows.Forms.Button
    $btnBuild.Text = 'Create Bootable Autoinstall USB'
    $btnBuild.Font = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $btnBuild.Enabled = $false
    $btnBuild.Location = New-Object System.Drawing.Point(340, 738)
    $btnBuild.Size = New-Object System.Drawing.Size(286, 32)
    $form.Controls.Add($btnBuild)

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = 'Close'
    $btnClose.Location = New-Object System.Drawing.Point(634, 738)
    $btnClose.Size = New-Object System.Drawing.Size(110, 32)
    $btnClose.Add_Click({ $form.Close() })
    $form.Controls.Add($btnClose)

    $progressBar = New-Object System.Windows.Forms.ProgressBar
    $progressBar.Minimum = 0
    $progressBar.Maximum = 100
    $progressBar.Location = New-Object System.Drawing.Point(16, 778)
    $progressBar.Size = New-Object System.Drawing.Size(728, 18)
    $form.Controls.Add($progressBar)

    $txtLog = New-Object System.Windows.Forms.TextBox
    $txtLog.Multiline = $true
    $txtLog.ReadOnly = $true
    $txtLog.ScrollBars = 'Vertical'
    $txtLog.Font = New-Object System.Drawing.Font('Consolas', 8.5)
    $txtLog.Location = New-Object System.Drawing.Point(16, 802)
    $txtLog.Size = New-Object System.Drawing.Size(728, 128)
    $form.Controls.Add($txtLog)

    $syncProfileState = {
        $prof = & $getSelectedProfile
        $isDesk = ($prof -eq 'desktop')
        $lblOpUser.Enabled = $isDesk
        $txtOpUser.Enabled = $isDesk
        $lblOpPw.Enabled = $isDesk
        $txtOpPw1.Enabled = $isDesk
        $txtOpPw2.Enabled = $isDesk
        $lblOpHint.Enabled = $isDesk
        $curIso = $txtIso.Text.Trim()
        if ($isDesk) {
            $lblBanner.Text = 'Build a UEFI Secure-Boot Ubuntu Desktop 24.04 / 26.04 LTS Standalone Workstation + OSCAR USB Drive'
            $lblUsb.Text = '2. Removable USB Drive (16+ GiB required for Desktop; internal OS & OSCAR_BACKUP drives are hidden):'
            $lblIso.Text = '3. Ubuntu Desktop 24.04 / 26.04 LTS ISO (ubuntu-*-desktop-amd64.iso):'
            $grpSec.Text = '5. Target Workstation Identity, Local Operator & Hardening'
            if (-not $curIso -or $curIso -match 'live-server') {
                $autoDesk = Find-DefaultUbuntuIso 'desktop'
                if ($autoDesk) { $txtIso.Text = $autoDesk }
                elseif ($curIso -match 'live-server') { $txtIso.Text = '' }
            }
        } else {
            $lblBanner.Text = 'Build a UEFI Secure-Boot Ubuntu Server 24.04 / 26.04 LTS + Air-Gapped OSCAR Autoinstall USB Drive'
            $lblUsb.Text = '2. Removable USB Drive (16+ GiB recommended; internal OS & OSCAR_BACKUP drives are hidden):'
            $lblIso.Text = '3. Ubuntu Server 24.04 / 26.04 LTS ISO (ubuntu-*-live-server-amd64.iso):'
            $grpSec.Text = '5. Target Server Identity & Hardening'
            if (-not $curIso -or ($curIso -match 'desktop' -and $curIso -notmatch 'live-server')) {
                $autoSrv = Find-DefaultUbuntuIso 'server'
                if ($autoSrv) { $txtIso.Text = $autoSrv }
                elseif ($curIso -match 'desktop' -and $curIso -notmatch 'live-server') { $txtIso.Text = '' }
            }
        }
    }
    $cmbProfile.Add_SelectedIndexChanged($syncProfileState)
    & $syncProfileState

    $script:guiDiskList = @()
    $refreshUsbList = {
        $cmbUsb.Items.Clear()
        $script:guiDiskList = @(Get-CandidateUsbDisks)
        if ($script:guiDiskList.Count -eq 0) {
            [void]$cmbUsb.Items.Add('No external USB drives (>= 8 GiB) detected - insert a USB drive and click Refresh')
            $cmbUsb.SelectedIndex = 0
        } else {
            foreach ($d in $script:guiDiskList) {
                [void]$cmbUsb.Items.Add(("Disk {0} - {1} GiB - {2} (Serial: {3})" -f $d.DiskNumber, $d.SizeGiB, $d.FriendlyName, $d.SerialNumber))
            }
            $cmbUsb.SelectedIndex = 0
        }
        $btnBuild.Enabled = ($script:guiDiskList.Count -gt 0 -and $txtConfirm.Text -ceq 'ERASE-USB')
    }
    $btnRefresh.Add_Click($refreshUsbList)
    $txtConfirm.Add_TextChanged({
        $btnBuild.Enabled = ($script:guiDiskList.Count -gt 0 -and $txtConfirm.Text -ceq 'ERASE-USB')
    })
    & $refreshUsbList

    $btnBuild.Add_Click({
        if ($script:guiDiskList.Count -eq 0 -or $cmbUsb.SelectedIndex -lt 0) { return }
        $chosenDisk = $script:guiDiskList[$cmbUsb.SelectedIndex]
        $selectedProfile = & $getSelectedProfile
        if ($txtPw1.Text -cne $txtPw2.Text) {
            [System.Windows.Forms.MessageBox]::Show('Admin passwords do not match.', 'Validation Error', 'OK', 'Warning') | Out-Null
            return
        }
        $opUserVal = $txtOpUser.Text.Trim()
        $opPwHashVal = ''
        $opPwPlainVal = ''
        if ($selectedProfile -eq 'desktop') {
            if (-not (Test-ValidLinuxUsername $opUserVal)) {
                [System.Windows.Forms.MessageBox]::Show("Invalid Local Operator Username '$opUserVal' (use lowercase letters, digits, underscore, or hyphen).", 'Validation Error', 'OK', 'Warning') | Out-Null
                return
            }
            if ($opUserVal -eq 'root' -or $opUserVal -eq $txtUser.Text.Trim()) {
                [System.Windows.Forms.MessageBox]::Show("Local Operator Username '$opUserVal' must differ from 'root' and Linux Admin User '$($txtUser.Text.Trim())'.", 'Validation Error', 'OK', 'Warning') | Out-Null
                return
            }
            if ($txtOpPw1.Text -cne $txtOpPw2.Text) {
                [System.Windows.Forms.MessageBox]::Show('Local Operator passwords do not match.', 'Validation Error', 'OK', 'Warning') | Out-Null
                return
            }
            if ($txtOpPw1.Text) {
                $opPwHashVal = Invoke-OscarSha512Crypt $txtOpPw1.Text ''
                $opPwPlainVal = $txtOpPw1.Text
            }
        }
        if ($chkLuks.Checked) {
            if ($txtLuks1.Text.Length -lt 12) {
                [System.Windows.Forms.MessageBox]::Show('LUKS2 passphrase must be at least 12 characters.', 'Validation Error', 'OK', 'Warning') | Out-Null
                return
            }
            if ($txtLuks1.Text -cne $txtLuks2.Text) {
                [System.Windows.Forms.MessageBox]::Show('LUKS2 passphrases do not match.', 'Validation Error', 'OK', 'Warning') | Out-Null
                return
            }
        }
        if ($txtOPw1.Text -or $txtOPw2.Text) {
            if ($txtOPw1.Text.Length -lt 14) {
                [System.Windows.Forms.MessageBox]::Show('Initial OSCAR Web administrator password must contain at least 14 characters.', 'Validation Error', 'OK', 'Warning') | Out-Null
                return
            }
            if ($txtOPw1.Text -cne $txtOPw2.Text) {
                [System.Windows.Forms.MessageBox]::Show('OSCAR Web administrator passwords do not match.', 'Validation Error', 'OK', 'Warning') | Out-Null
                return
            }
        }
        $oscarWebHashVal = if ($txtOPw1.Text) { Invoke-OscarPbkdf2Credential $txtOPw1.Text } else { '' }
        $pwHashVal = ''
        $reqSudo = [bool]$chkSudo.Checked
        if ($txtPw1.Text) {
            $pwHashVal = Invoke-OscarSha512Crypt $txtPw1.Text ''
        } else {
            $reqSudo = $false
        }
        $luksVal = if ($chkLuks.Checked) { $txtLuks1.Text } else { '' }
        $authKeys = @()
        if ($txtSsh.Text.Trim()) {
            try {
                $authKeys = @(Read-SshKeysFromFiles @($txtSsh.Text.Trim()))
            } catch {
                [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'SSH Key Error', 'OK', 'Error') | Out-Null
                return
            }
        }

        $btnBuild.Enabled = $false
        $btnRefresh.Enabled = $false
        $txtLog.Clear()
        $progressBar.Value = 0

        $guiLogger = {
            param([string]$Msg, [int]$Pct)
            $ts = [DateTime]::Now.ToString('HH:mm:ss')
            $txtLog.AppendText("[$ts] $Msg`r`n")
            if ($Pct -ge 0 -and $Pct -le 100) { $progressBar.Value = $Pct }
            [System.Windows.Forms.Application]::DoEvents()
        }

        try {
            $savedPdf = Invoke-BuildAutoinstallUsb `
                -TargetDiskNumber $chosenDisk.DiskNumber `
                -UbuntuIso $txtIso.Text.Trim('" ') `
                -BundleZip $txtBundle.Text.Trim('" ') `
                -HostVal $txtHost.Text.Trim() `
                -UserVal $txtUser.Text.Trim() `
                -PassHash $pwHashVal `
                -LinuxPasswordPlain $txtPw1.Text `
                -LuksPass $luksVal `
                -ReqSudoPw $reqSudo `
                -KeysOnly ([bool]$chkKeysOnly.Checked) `
                -AuthorizedKeys $authKeys `
                -OscarWebPassHash $oscarWebHashVal `
                -OscarWebPasswordPlain $txtOPw1.Text `
                -PreconfiguredLanesFile $txtLanes.Text.Trim('" ') `
                -AutoInitFirstBoot ([bool]$chkAutoInit.Checked) `
                -SeedDir $txtSeed.Text.Trim('" ') `
                -ExtraSeedFiles @() `
                -OneSheetPdfOutPath $txtOneSheet.Text.Trim('" ') `
                -SkipOneSheetPdf (-not $chkOneSheet.Checked) `
                -Logger $guiLogger `
                -InstallProfile $selectedProfile `
                -OperatorUser $opUserVal `
                -OperatorPassHash $opPwHashVal `
                -OperatorPasswordPlain $opPwPlainVal
            $txtConfirm.Text = ''
            if ($savedPdf -and (Test-Path -LiteralPath $savedPdf -PathType Leaf)) {
                $openChoice = [System.Windows.Forms.MessageBox]::Show(
                    "Autoinstall USB created and verified on Disk $($chosenDisk.DiskNumber) ($($chosenDisk.FriendlyName)).`n`nPrintable Technician Handover One-Sheet PDF saved locally (NEVER written to USB):`n$savedPdf`n`nOpen the One-Sheet PDF now to print for site handover?",
                    'OSCAR Autoinstall USB Ready', 'YesNo', 'Information')
                if ($openChoice -eq [System.Windows.Forms.DialogResult]::Yes) {
                    Start-Process -FilePath $savedPdf | Out-Null
                }
            } else {
                [System.Windows.Forms.MessageBox]::Show(
                    "Autoinstall USB created and verified on Disk $($chosenDisk.DiskNumber) ($($chosenDisk.FriendlyName)).`n`nSafe to eject and boot on the target x86-64 machine.",
                    'OSCAR Autoinstall USB Ready', 'OK', 'Information') | Out-Null
            }
        } catch {
            $txtLog.AppendText("ERROR: $($_.Exception.Message)`r`n")
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Autoinstall USB Creation Failed', 'OK', 'Error') | Out-Null
        } finally {
            $btnRefresh.Enabled = $true
            $btnBuild.Enabled = ($script:guiDiskList.Count -gt 0 -and $txtConfirm.Text -ceq 'ERASE-USB')
        }
    })

    [void]$form.ShowDialog()
}

if ($Help) {
    Show-Usage
    exit 0
}

if ($TestOscarPbkdf2Only) {
    if ($TestOscarPbkdf2Only.Length -lt 14) {
        throw 'Initial OSCAR Web administrator password must contain at least 14 characters.'
    }
    Write-Output (Invoke-OscarPbkdf2Credential $TestOscarPbkdf2Only)
    exit 0
}

if ($PatchGrubCfgOnly) {
    Update-AutoinstallGrubCfg $PatchGrubCfgOnly
    Write-Host "Patched autoinstall GRUB configuration at $PatchGrubCfgOnly"
    exit 0
}

if (-not (Test-ValidHostname $Hostname)) {
    throw "Invalid -Hostname '$Hostname' (use letters, digits, and hyphens)."
}
if (-not (Test-ValidLinuxUsername $Username)) {
    throw "Invalid Linux -Username '$Username' (use lowercase letters, digits, underscore, or hyphen)."
}
if ($InstallProfile -eq 'desktop') {
    if (-not (Test-ValidLinuxUsername $OperatorUser)) {
        throw "Invalid Local Operator -OperatorUser '$OperatorUser' (use lowercase letters, digits, underscore, or hyphen)."
    }
    if ($OperatorUser -eq 'root' -or $OperatorUser -eq $Username) {
        throw "Local Operator -OperatorUser '$OperatorUser' must differ from 'root' and Linux Admin -Username '$Username'."
    }
}

$resolvedSshKeys = New-Object System.Collections.Generic.List[string]
foreach ($rk in @(Read-SshKeysFromFiles $SshKeyFile)) {
    if ($rk) { $resolvedSshKeys.Add([string]$rk) }
}

$linuxPwForSheet = ''
if ($PasswordFile) {
    if (-not (Test-Path -LiteralPath $PasswordFile -PathType Leaf)) {
        throw "Password file not found: $PasswordFile"
    }
    $plainFromFile = ([IO.File]::ReadAllLines($PasswordFile)[0]).TrimEnd([char[]]@([char]13, [char]10))
    if (-not $plainFromFile) {
        throw "Password file is empty: $PasswordFile"
    }
    $PasswordHash = Invoke-OscarSha512Crypt $plainFromFile ''
    if (-not $NoOneSheetPdf) { $linuxPwForSheet = $plainFromFile }
    $plainFromFile = ''
}

$operatorPwForSheet = ''
if ($OperatorPasswordFile) {
    if (-not (Test-Path -LiteralPath $OperatorPasswordFile -PathType Leaf)) {
        throw "Operator password file not found: $OperatorPasswordFile"
    }
    $opPlainFromFile = ([IO.File]::ReadAllLines($OperatorPasswordFile)[0]).TrimEnd([char[]]@([char]13, [char]10))
    if (-not $opPlainFromFile) {
        throw "Operator password file is empty: $OperatorPasswordFile"
    }
    $OperatorPasswordHash = Invoke-OscarSha512Crypt $opPlainFromFile ''
    if (-not $NoOneSheetPdf) { $operatorPwForSheet = $opPlainFromFile }
    $opPlainFromFile = ''
}

$luksPassphrase = ''
if ($LuksPassphraseFile) {
    if (-not (Test-Path -LiteralPath $LuksPassphraseFile -PathType Leaf)) {
        throw "LUKS passphrase file not found: $LuksPassphraseFile"
    }
    $luksPassphrase = ([IO.File]::ReadAllLines($LuksPassphraseFile)[0]).TrimEnd([char[]]@([char]13, [char]10))
    if ($luksPassphrase.Length -lt 12) {
        throw 'LUKS full-disk encryption passphrase must contain at least 12 characters.'
    }
}

$oscarWebPwForSheet = ''
if ($OscarAdminPasswordFile) {
    if (-not (Test-Path -LiteralPath $OscarAdminPasswordFile -PathType Leaf)) {
        throw "OSCAR admin password file not found: $OscarAdminPasswordFile"
    }
    $opwFromFile = ([IO.File]::ReadAllLines($OscarAdminPasswordFile)[0]).TrimEnd([char[]]@([char]13, [char]10))
    if (-not $opwFromFile) {
        throw "OSCAR admin password file is empty: $OscarAdminPasswordFile"
    }
    if ($opwFromFile.StartsWith('# PBKDF2_PREENCODED:')) {
        $OscarAdminPasswordHash = $opwFromFile
    } elseif ($opwFromFile.StartsWith('PBKDF2WithHmacSHA256:') -or $opwFromFile.StartsWith('PBKDF2WithHmacSHA1:')) {
        $OscarAdminPasswordHash = "# PBKDF2_PREENCODED:$opwFromFile"
    } else {
        if ($opwFromFile.Length -lt 14) {
            throw 'Initial OSCAR Web administrator password must contain at least 14 characters.'
        }
        $OscarAdminPasswordHash = Invoke-OscarPbkdf2Credential $opwFromFile
        if (-not $NoOneSheetPdf) { $oscarWebPwForSheet = $opwFromFile }
    }
    $opwFromFile = ''
} elseif ($OscarAdminPassword) {
    Write-Warning 'Passing -OscarAdminPassword on the command line may expose it in process history; prefer -OscarAdminPasswordFile.'
    if ($OscarAdminPassword.Length -lt 14) {
        throw 'Initial OSCAR Web administrator password must contain at least 14 characters.'
    }
    $OscarAdminPasswordHash = Invoke-OscarPbkdf2Credential $OscarAdminPassword
    if (-not $NoOneSheetPdf) { $oscarWebPwForSheet = $OscarAdminPassword }
    $OscarAdminPassword = ''
} elseif ($OscarAdminPasswordHash -and -not $OscarAdminPasswordHash.StartsWith('# PBKDF2_PREENCODED:')) {
    if (-not ($OscarAdminPasswordHash.StartsWith('PBKDF2WithHmacSHA256:') -or $OscarAdminPasswordHash.StartsWith('PBKDF2WithHmacSHA1:'))) {
        throw '-OscarAdminPasswordHash must start with PBKDF2WithHmacSHA256:, PBKDF2WithHmacSHA1:, or # PBKDF2_PREENCODED:.'
    }
    $OscarAdminPasswordHash = "# PBKDF2_PREENCODED:$OscarAdminPasswordHash"
}

# Offline unit-test mode: render Technician Handover One-Sheet PDF cleanly without touching disks
if ($RenderOneSheetPdfOnly) {
    $previewSha = ''
    if ($OfflineBundlePath -and (Test-Path -LiteralPath $OfflineBundlePath -PathType Leaf)) {
        $previewSha = (Get-FileHash -LiteralPath $OfflineBundlePath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    $savedPreview = New-TechnicianOneSheetPdf `
        -OutputPath $RenderOneSheetPdfOnly `
        -HostVal $Hostname `
        -UserVal $Username `
        -LinuxPasswordPlain $linuxPwForSheet `
        -LinuxPasswordHashedOnly ([bool]($PasswordHash -and -not $linuxPwForSheet)) `
        -ReqSudoPw ([bool]$RequireSudoPassword) `
        -LuksPass $luksPassphrase `
        -KeysOnly ([bool]$SshKeysOnly) `
        -AuthorizedKeys $resolvedSshKeys.ToArray() `
        -OscarWebPasswordPlain $oscarWebPwForSheet `
        -OscarWebPasswordHashedOnly ([bool]($OscarAdminPasswordHash -and -not $oscarWebPwForSheet)) `
        -AutoInitFirstBoot ([bool]$AutoInitOscar) `
        -UbuntuIso $IsoPath `
        -BundleZip $OfflineBundlePath `
        -BundleSha256 $previewSha `
        -PreconfiguredLanesFile $LanesFile `
        -SeedDir $SeedDirectory `
        -ExtraSeedFiles $SeedFile `
        -TargetDesc 'Preview / Dry-Run' `
        -BundledManuals @() `
        -InstallProfile $InstallProfile `
        -OperatorUser $OperatorUser `
        -OperatorPasswordPlain $operatorPwForSheet `
        -OperatorPasswordHashedOnly ([bool]($OperatorPasswordHash -and -not $operatorPwForSheet))
    $linuxPwForSheet = ''; $operatorPwForSheet = ''; $oscarWebPwForSheet = ''; $luksPassphrase = ''
    Write-Host "Rendered Technician Handover One-Sheet PDF to $savedPreview"
    exit 0
}

# Offline unit-test mode: render user-data cleanly with LF endings without touching disks
if ($RenderUserDataOnly) {
    if ($SshKeysOnly -and $resolvedSshKeys.Count -eq 0) {
        throw '-SshKeysOnly requires at least one -SshKeyFile so SSH access is not locked out.'
    }
    if (-not $PasswordHash) {
        $generatedRenderPw = New-RandomUsbPassword 20
        $PasswordHash = Invoke-OscarSha512Crypt $generatedRenderPw ''
        $generatedRenderPw = ''
    }
    if ($InstallProfile -eq 'desktop' -and -not $OperatorPasswordHash) {
        $generatedRenderOpPw = New-RandomUsbPassword 20
        $OperatorPasswordHash = Invoke-OscarSha512Crypt $generatedRenderOpPw ''
        $generatedRenderOpPw = ''
    }
    $rendered = Build-CustomUserData $TemplateUserData $Hostname $Username $PasswordHash $luksPassphrase ([bool]$RequireSudoPassword) ([bool]$SshKeysOnly) $resolvedSshKeys.ToArray() $InstallProfile $OperatorUser $OperatorPasswordHash $TargetLanguage $KeyboardLayout $Timezone
    [IO.File]::WriteAllText([IO.Path]::GetFullPath($RenderUserDataOnly), $rendered, $Utf8NoBom)
    Write-Host "Rendered cloud-init autoinstall user-data to $RenderUserDataOnly"
    exit 0
}

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'create-autoinstall-usb.ps1 must run on Windows 11 (on Ubuntu, run: sudo bash create-autoinstall-usb.sh).'
}

if ($ListDrives) {
    $prot = @(Get-ProtectedDiskNumbers | Sort-Object)
    Write-Host "Protected internal / OS / backup DiskNumbers (NEVER touched): $($prot -join ', ')"
    $cands = @(Get-CandidateUsbDisks)
    if ($cands.Count -eq 0) {
        Write-Host 'No candidate external USB drives (>= 8 GiB) detected.'
    } else {
        $cands | Format-Table -AutoSize
    }
    exit 0
}

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrator privileges are required to partition and format a bootable USB drive. Run create-autoinstall-usb.bat or launch from an elevated PowerShell prompt.'
}

if ($Gui -and -not $Tui) {
    Show-AutoinstallUsbGui $IsoPath $OfflineBundlePath $Hostname $Username $LanesFile $SeedDirectory $InstallProfile $OperatorUser
    exit 0
}

$isInteractiveWizard = ($Tui -or ($ConfirmToken -cne 'ERASE-USB' -and ($DiskNumber -lt 0 -or -not $IsoPath)))

if ($isInteractiveWizard -and -not $PSBoundParameters.ContainsKey('InstallProfile')) {
    Write-Host "`n=== OSCAR Bare-Metal Ubuntu 24.04 / 26.04 LTS Autoinstall USB Wizard ===" -ForegroundColor Cyan
    Write-Host "`nSelect Install Profile:" -ForegroundColor Cyan
    Write-Host '  [1] Ubuntu Server (Headless - Preferred for Dedicated Portals) [default]'
    Write-Host '  [2] Ubuntu Desktop + Local Browser (Standalone Single-PC Workstation)'
    $replyProf = (Read-Host 'Install profile [1-2] (Enter for 1)').Trim()
    if ($replyProf -eq '2' -or $replyProf -match '^desktop$') {
        $InstallProfile = 'desktop'
    } elseif ($replyProf -and $replyProf -ne '1' -and $replyProf -notmatch '^server$') {
        throw "Invalid install profile selection '$replyProf' (enter 1 or 2)."
    }
}

$candidates = @(Get-CandidateUsbDisks)
if ($DiskNumber -lt 0) {
    if ($candidates.Count -eq 0) {
        throw 'No safe removable USB drives (>= 8 GiB) detected. Plug in an external USB drive and try again.'
    }
    Write-Host "`nCandidate External USB Drives:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $c = $candidates[$i]
        Write-Host ("  [{0}] Disk {1} - {2} GiB - {3} (Serial: {4})" -f ($i + 1), $c.DiskNumber, $c.SizeGiB, $c.FriendlyName, $c.SerialNumber)
    }
    $sel = Read-Host "Select USB drive [1-$($candidates.Count)]"
    $selIdx = 0
    if (-not [int]::TryParse($sel, [ref]$selIdx) -or $selIdx -lt 1 -or $selIdx -gt $candidates.Count) {
        throw 'Invalid drive selection.'
    }
    $DiskNumber = $candidates[$selIdx - 1].DiskNumber
}

$selectedCandidate = $candidates | Where-Object { $_.DiskNumber -eq $DiskNumber } | Select-Object -First 1
if (-not $selectedCandidate) {
    throw "DiskNumber $DiskNumber is either missing, internal/non-USB, smaller than 8 GiB, or protected (OS / OSCAR_BACKUP)."
}

if (-not $IsoPath) {
    $defaultIso = Find-DefaultUbuntuIso $InstallProfile
    $isoPatternHint = if ($InstallProfile -eq 'desktop') { 'ubuntu-26.04.x/24.04.x-desktop-amd64.iso' } else { 'ubuntu-26.04.x/24.04.x-live-server-amd64.iso' }
    $promptIso = if ($defaultIso) { "Path to $isoPatternHint [$defaultIso]" } else { "Path to $isoPatternHint" }
    $replyIso = Read-Host $promptIso
    $IsoPath = if ($replyIso) { $replyIso.Trim('"') } else { $defaultIso }
}

if (-not $OfflineBundlePath -and $isInteractiveWizard) {
    $defaultBundle = Find-DefaultFile 'oscar-*-ubuntu-x86_64-offline-full.zip'
    $promptBundle = if ($defaultBundle) { "Path to oscar-*-ubuntu-x86_64-offline-full.zip (Enter for default, or 'skip') [$defaultBundle]" } else { 'Path to oscar-*-ubuntu-x86_64-offline-full.zip (blank to skip)' }
    $replyBundle = Read-Host $promptBundle
    if ($replyBundle -eq 'skip') {
        $OfflineBundlePath = ''
    } elseif ($replyBundle) {
        $OfflineBundlePath = $replyBundle.Trim('"')
    } else {
        $OfflineBundlePath = $defaultBundle
    }
}

if ($isInteractiveWizard) {
    if (-not $PSBoundParameters.ContainsKey('Hostname')) {
        $replyHost = Read-Host "Target hostname [$Hostname]"
        if ($replyHost) { $Hostname = $replyHost.Trim() }
    }
    if (-not $PSBoundParameters.ContainsKey('Username')) {
        $replyUser = Read-Host "Linux admin username [$Username]"
        if ($replyUser) { $Username = $replyUser.Trim() }
    }
    if (-not $PasswordHash) {
        $secPw1 = Read-Host "Set Linux password for '$Username' (Enter to auto-generate onto One-Sheet PDF)" -AsSecureString
        $plainPw1 = ConvertFrom-SecureStringPlain $secPw1
        if ($plainPw1) {
            $secPw2 = Read-Host "Confirm Linux password for '$Username'" -AsSecureString
            $plainPw2 = ConvertFrom-SecureStringPlain $secPw2
            if ($plainPw1 -cne $plainPw2) {
                throw 'Linux admin passwords did not match.'
            }
            $PasswordHash = Invoke-OscarSha512Crypt $plainPw1 ''
            if (-not $NoOneSheetPdf) { $linuxPwForSheet = $plainPw1 }
            $plainPw1 = ''; $plainPw2 = ''
            if (-not $PSBoundParameters.ContainsKey('RequireSudoPassword')) {
                $replySudo = Read-Host 'Require password for sudo? [Y/n]'
                if (-not $replySudo -or $replySudo -match '^[Yy]') {
                    $RequireSudoPassword = $true
                }
            }
        }
    }
    if ($InstallProfile -eq 'desktop') {
        if (-not $PSBoundParameters.ContainsKey('OperatorUser')) {
            $replyOpUser = Read-Host "Local operator desktop username (non-sudo/non-docker) [$OperatorUser]"
            if ($replyOpUser) { $OperatorUser = $replyOpUser.Trim() }
        }
        if (-not (Test-ValidLinuxUsername $OperatorUser)) {
            throw "Invalid Local Operator Username '$OperatorUser' (use lowercase letters, digits, underscore, or hyphen)."
        }
        if ($OperatorUser -eq 'root' -or $OperatorUser -eq $Username) {
            throw "Local Operator Username '$OperatorUser' must differ from 'root' and Linux Admin Username '$Username'."
        }
        if (-not $OperatorPasswordHash) {
            $secOp1 = Read-Host "Set local operator password for '$OperatorUser' (Enter to auto-generate onto One-Sheet PDF)" -AsSecureString
            $plainOp1 = ConvertFrom-SecureStringPlain $secOp1
            if ($plainOp1) {
                $secOp2 = Read-Host "Confirm local operator password for '$OperatorUser'" -AsSecureString
                $plainOp2 = ConvertFrom-SecureStringPlain $secOp2
                if ($plainOp1 -cne $plainOp2) {
                    throw 'Local operator passwords did not match.'
                }
                $OperatorPasswordHash = Invoke-OscarSha512Crypt $plainOp1 ''
                if (-not $NoOneSheetPdf) { $operatorPwForSheet = $plainOp1 }
                $plainOp1 = ''; $plainOp2 = ''
            }
        }
    }
    if (-not $luksPassphrase) {
        $replyLuks = Read-Host 'Enable LUKS2 full-disk encryption on the target machine? [y/N]'
        if ($replyLuks -match '^[Yy]') {
            $secL1 = Read-Host 'Enter LUKS2 passphrase (12+ characters)' -AsSecureString
            $plainL1 = ConvertFrom-SecureStringPlain $secL1
            if ($plainL1.Length -lt 12) {
                throw 'LUKS2 passphrase must contain at least 12 characters.'
            }
            $secL2 = Read-Host 'Confirm LUKS2 passphrase' -AsSecureString
            $plainL2 = ConvertFrom-SecureStringPlain $secL2
            if ($plainL1 -cne $plainL2) {
                throw 'LUKS2 passphrases did not match.'
            }
            $luksPassphrase = $plainL1
            $plainL1 = ''; $plainL2 = ''
        }
    }
}

if ($resolvedSshKeys.Count -eq 0) {
    $sshDir = Join-Path $HOME '.ssh'
    if (Test-Path -LiteralPath $sshDir) {
        foreach ($pub in @(Get-ChildItem -LiteralPath $sshDir -Filter '*.pub' -File -ErrorAction SilentlyContinue)) {
            foreach ($line in @(Get-Content -LiteralPath $pub.FullName)) {
                $trimmed = $line.Trim()
                if ($trimmed -and -not $trimmed.StartsWith('#')) { $resolvedSshKeys.Add($trimmed) }
            }
        }
    }
}
if ($isInteractiveWizard -and $resolvedSshKeys.Count -gt 0 -and -not $PSBoundParameters.ContainsKey('SshKeysOnly')) {
    $replyKeysOnly = Read-Host "Detected $($resolvedSshKeys.Count) SSH public key(s) in ~/.ssh. Disable SSH password login (SSH keys only)? [y/N]"
    if ($replyKeysOnly -match '^[Yy]') {
        $SshKeysOnly = $true
    }
}

if ($isInteractiveWizard -and $OfflineBundlePath) {
    if (-not $OscarAdminPasswordHash) {
        $secOPw1 = Read-Host "Set initial OSCAR Web 'admin' password (14+ chars; Enter to set on site)" -AsSecureString
        $plainOPw1 = ConvertFrom-SecureStringPlain $secOPw1
        if ($plainOPw1) {
            if ($plainOPw1.Length -lt 14) {
                throw 'Initial OSCAR Web administrator password must contain at least 14 characters.'
            }
            $secOPw2 = Read-Host "Confirm initial OSCAR Web 'admin' password" -AsSecureString
            $plainOPw2 = ConvertFrom-SecureStringPlain $secOPw2
            if ($plainOPw1 -cne $plainOPw2) {
                throw 'OSCAR Web administrator passwords did not match.'
            }
            $OscarAdminPasswordHash = Invoke-OscarPbkdf2Credential $plainOPw1
            if (-not $NoOneSheetPdf) { $oscarWebPwForSheet = $plainOPw1 }
            $plainOPw1 = ''; $plainOPw2 = ''
        }
    }
    if (-not $LanesFile) {
        $replyLanes = Read-Host 'Optional pre-configured lanes file (lanes.csv or config.json; Enter to skip)'
        if ($replyLanes) { $LanesFile = $replyLanes.Trim('"') }
    }
    if ($OscarAdminPasswordHash -and -not $PSBoundParameters.ContainsKey('AutoInitOscar')) {
        $replyAuto = Read-Host 'Automatically initialize OSCAR & pre-staged lanes on first boot? [Y/n]'
        if (-not $replyAuto -or $replyAuto -match '^[Yy]') {
            $AutoInitOscar = $true
        }
    }
}

if (-not $SeedDirectory -and $SeedFile.Count -eq 0 -and $isInteractiveWizard) {
    $replySeed = Read-Host 'Optional extra seed folder (site-network.env, *.pmtiles, backup-key.txt; Enter to skip)'
    if ($replySeed) { $SeedDirectory = $replySeed.Trim('"') }
}

$wifiSeedTempDir = ''
if (-not [string]::IsNullOrWhiteSpace($WifiSsid)) {
    if (-not (Get-Command New-OscarWifiSeedContent -ErrorAction SilentlyContinue)) {
        throw 'oscar-installer-win-lib.ps1 is required for -WifiSsid seed generation.'
    }
    $wifiPwVal = ''
    if (-not [string]::IsNullOrWhiteSpace($WifiPasswordFile)) {
        if (-not (Test-Path -LiteralPath $WifiPasswordFile -PathType Leaf)) {
            throw "Wi-Fi password file not found: $WifiPasswordFile"
        }
        $wifiPwVal = (Get-Content -LiteralPath $WifiPasswordFile -TotalCount 1 -ErrorAction Stop).TrimEnd("`r", "`n")
    }
    $wifiContent = New-OscarWifiSeedContent -Ssid $WifiSsid -Password $wifiPwVal -Security $WifiSecurity -Country $WifiCountry -Hidden ([bool]$WifiHidden)
    $wifiSeedTempDir = Join-Path ([IO.Path]::GetTempPath()) ('oscar-wifi-seed-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $wifiSeedTempDir -Force | Out-Null
    $wifiSeedPath = Join-Path $wifiSeedTempDir 'wifi.env'
    [IO.File]::WriteAllText($wifiSeedPath, $wifiContent, $Utf8NoBom)
    $SeedFile = @($SeedFile) + @($wifiSeedPath)
}

if ($ConfirmToken -cne 'ERASE-USB') {
    Write-Host "`nWARNING: ALL DATA ON USB DISK $DiskNumber ($($selectedCandidate.SizeGiB) GiB $($selectedCandidate.FriendlyName)) WILL BE ERASED!" -ForegroundColor Yellow
    $ConfirmToken = Read-Host 'Type ERASE-USB to proceed'
    if ($ConfirmToken -cne 'ERASE-USB') {
        throw 'Cancelled (expected exact confirmation token ERASE-USB).'
    }
}

if ($Download -and (Get-Command Find-OscarLatestUbuntuIso -ErrorAction SilentlyContinue)) {
    $dlCache = Get-OscarCacheDir
    if (-not $IsoPath) {
        Write-Host "==> Auto-downloading and verifying Ubuntu $UbuntuVersion LTS ($InstallProfile) ISO..." -ForegroundColor Cyan
        $uInfo = Find-OscarLatestUbuntuIso -Series $UbuntuVersion -Profile $InstallProfile
        $IsoPath = Invoke-OscarResumableDownload -Url $uInfo.url -DestPath (Join-Path $dlCache $uInfo.filename) -ExpectedSha256 $uInfo.sha256
    }
    if (-not $OfflineBundlePath) {
        Write-Host '==> Auto-downloading and verifying signed OSCAR offline bundle (Ed25519 + SHA-256)...' -ForegroundColor Cyan
        $oInfo = Get-OscarVerifiedAsset -BaseDir $UbuntuDir -AssetKind 'offline-full' -CacheDir $dlCache
        $OfflineBundlePath = $oInfo.path
    }
}

if (-not $PasswordHash) {
    $generatedCliPw = New-RandomUsbPassword 20
    $PasswordHash = Invoke-OscarSha512Crypt $generatedCliPw ''
    if (-not $NoOneSheetPdf) { $linuxPwForSheet = $generatedCliPw }
    Write-Warning "No custom password supplied for '$Username'; generated a unique random per-USB initial password (recorded on the Technician Handover One-Sheet PDF). Rotate it via 'passwd $Username' after first boot."
    $generatedCliPw = ''
}
if ($InstallProfile -eq 'desktop' -and -not $OperatorPasswordHash) {
    $generatedCliOpPw = New-RandomUsbPassword 20
    $OperatorPasswordHash = Invoke-OscarSha512Crypt $generatedCliOpPw ''
    if (-not $NoOneSheetPdf) { $operatorPwForSheet = $generatedCliOpPw }
    Write-Warning "No custom password supplied for local operator '$OperatorUser'; generated a unique random per-USB initial password (recorded on the Technician Handover One-Sheet PDF)."
    $generatedCliOpPw = ''
}

$progressLogger = $null
if (-not [string]::IsNullOrWhiteSpace($ProgressLogPath)) {
    $progressLogger = {
        param([string]$msg)
        Write-Host $msg
        try { [IO.File]::AppendAllText($ProgressLogPath, "$msg`n", $Utf8NoBom) } catch {}
    }
}

try {
    $savedCliPdf = Invoke-BuildAutoinstallUsb `
        -TargetDiskNumber $DiskNumber `
        -UbuntuIso $IsoPath `
        -BundleZip $OfflineBundlePath `
        -HostVal $Hostname `
        -UserVal $Username `
        -PassHash $PasswordHash `
        -LinuxPasswordPlain $linuxPwForSheet `
        -LuksPass $luksPassphrase `
        -ReqSudoPw ([bool]$RequireSudoPassword) `
        -KeysOnly ([bool]$SshKeysOnly) `
        -AuthorizedKeys $resolvedSshKeys.ToArray() `
        -OscarWebPassHash $OscarAdminPasswordHash `
        -OscarWebPasswordPlain $oscarWebPwForSheet `
        -PreconfiguredLanesFile $LanesFile `
        -AutoInitFirstBoot ([bool]$AutoInitOscar) `
        -SeedDir $SeedDirectory `
        -ExtraSeedFiles $SeedFile `
        -OneSheetPdfOutPath $OneSheetPdfPath `
        -SkipOneSheetPdf ([bool]$NoOneSheetPdf) `
        -Logger $progressLogger `
        -InstallProfile $InstallProfile `
        -OperatorUser $OperatorUser `
        -OperatorPassHash $OperatorPasswordHash `
        -OperatorPasswordPlain $operatorPwForSheet `
        -TargetLang $TargetLanguage `
        -KbLayout $KeyboardLayout `
        -TzVal $Timezone `
        -HandoverHtmlOutPath $HandoverHtmlPath `
        -SkipHandoverHtml ([bool]$NoHandoverHtml)
} catch {
    if (-not [string]::IsNullOrWhiteSpace($ProgressLogPath)) {
        try { [IO.File]::AppendAllText($ProgressLogPath, "ERROR: $($_.Exception.Message)`n", $Utf8NoBom) } catch {}
    }
    throw
} finally {
    if ($wifiSeedTempDir -and (Test-Path -LiteralPath $wifiSeedTempDir)) {
        try {
            Get-ChildItem -LiteralPath $wifiSeedTempDir -File -ErrorAction SilentlyContinue | ForEach-Object {
                try { [IO.File]::WriteAllBytes($_.FullName, (New-Object byte[] $_.Length)) } catch {}
            }
            Remove-Item -LiteralPath $wifiSeedTempDir -Recurse -Force -ErrorAction SilentlyContinue
        } catch {}
    }
}
$linuxPwForSheet = ''; $operatorPwForSheet = ''; $oscarWebPwForSheet = ''; $luksPassphrase = ''
if ($savedCliPdf -and (Test-Path -LiteralPath $savedCliPdf -PathType Leaf)) {
    Write-Host "Print this Technician Handover One-Sheet PDF for site handover and securely delete the digital copy afterwards: $savedCliPdf" -ForegroundColor Yellow
}
$global:LASTEXITCODE = 0
