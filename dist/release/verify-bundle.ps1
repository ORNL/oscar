[CmdletBinding()]
param(
    [Alias('h')]
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ExtraArgs
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Show-Usage {
    @'
OSCAR Offline Bundle Integrity Verifier (verify-bundle.ps1)

Usage:
  .\verify-bundle.ps1 [-Help | -h | --help]

Verifies every file in an extracted OSCAR offline bundle directory
(*-offline-full.zip or *-offline-images.zip) against its SHA256SUMS
manifest and writes the .bundle-verified receipt.

To verify a downloaded connected release archive (oscar-X.Y.Z.zip), run:
  .\bin\oscar-ctl-windows-amd64.exe verify-signature --file <archive> --sig <archive>.sig --pubkey release-signing-pubkey.pem
'@ | Write-Output
}

$extraList = @()
if ($null -ne $ExtraArgs) {
    $extraList = @($ExtraArgs | Where-Object { $null -ne $_ })
}
if ($Help) {
    if ($extraList.Count -gt 0) {
        Write-Error ("Unexpected argument(s): $($extraList -join ' '). Run '.\verify-bundle.ps1 -Help' for usage.")
        exit 1
    }
    Show-Usage
    exit 0
}
if ($extraList.Count -eq 1 -and ($extraList[0] -eq '--help' -or $extraList[0] -eq '-h' -or $extraList[0] -eq '-?' -or $extraList[0] -ieq 'help')) {
    Show-Usage
    exit 0
}
if ($extraList.Count -gt 0) {
    Write-Error ("Unexpected argument(s): $($extraList -join ' '). Run '.\verify-bundle.ps1 -Help' for usage.")
    exit 1
}
$root = [IO.Path]::GetFullPath((Split-Path -Parent $MyInvocation.MyCommand.Path))
function Assert-NoReparseComponents([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $rootPart = [IO.Path]::GetPathRoot($full)
    $current = $rootPart
    foreach ($component in $full.Substring($rootPart.Length).Split([IO.Path]::DirectorySeparatorChar, [StringSplitOptions]::RemoveEmptyEntries)) {
        $current = Join-Path $current $component
        $item = Get-Item -LiteralPath $current -Force
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or -not $item.PSIsContainer) {
            throw "Bundle path has an unsafe reparse/non-directory component: $current"
        }
    }
}
function Initialize-BundleReceiptMethods {
    if ('OscarVerifyBundleNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarVerifyBundleNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool MoveFileEx(string existingName, string newName, uint flags);
}
'@
}
function Test-ReservedBundleRuntimePath([string]$RelativePath, [switch]$IgnoreCase) {
    $exactPattern = '^(?:SHA256SUMS|\.bundle-verified|\.bundle-verified\.tmp\.[A-Za-z0-9._-]+|\.env|\.oscar-init-state|\.oscar-init-state\.tmp\.[A-Za-z0-9._-]+|secrets/(?:(?:oscar-admin-password|oscar-db-password|postgres-bootstrap-password|backup-key)\.txt|release-signing-pubkey\.pem)|tls/(?:server|local-ca)\.(?:crt|key)|ups/(?:status\.json|\.status\.json\.tmp\.[A-Za-z0-9._-]+)|host-health/(?:status\.json|\.status\.json\.tmp\.[A-Za-z0-9._-]+)|host-ipc/(?:usb-backup-control|sandbox-control|host-admin-control|update-control)/(?:[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*)|pre-restore-(?:usb-)?[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}(?:-[0-9]{8}T[0-9]{6}Z)?/(?:\.env|secrets/(?:(?:oscar-admin-password|oscar-db-password|postgres-bootstrap-password|backup-key)\.txt|release-signing-pubkey\.pem)|tls/(?:server|local-ca)\.(?:crt|key)))$'
    if ($IgnoreCase) {
        if ($RelativePath -imatch '^(?:secrets|tls|ups|host-health|host-ipc|pre-restore-[^/]+)/') { return $true }
        return ($RelativePath -imatch $exactPattern)
    }
    return ($RelativePath -cmatch $exactPattern)
}
Assert-NoReparseComponents $root
$checksumFile = Join-Path $root 'SHA256SUMS'
$checksumItem = Get-Item -LiteralPath $checksumFile -Force -ErrorAction SilentlyContinue
if (-not $checksumItem -or $checksumItem.PSIsContainer -or ($checksumItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
    Write-Error ("SHA256SUMS is missing in $root. verify-bundle.ps1 checks an extracted offline bundle directory (*-offline-full.zip or *-offline-images.zip) containing SHA256SUMS. To verify a connected oscar-X.Y.Z.zip archive, run: .\bin\oscar-ctl-windows-amd64.exe verify-signature --file <archive> --sig <archive>.sig --pubkey release-signing-pubkey.pem")
    exit 1
}
$manifestHash = (Get-FileHash -LiteralPath $checksumFile -Algorithm SHA256).Hash.ToLowerInvariant()

$verified = 0
$declared = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$entries = New-Object System.Collections.Generic.List[object]
foreach ($line in [IO.File]::ReadAllLines($checksumFile)) {
    if (-not $line.Trim()) { continue }
    if ($line -notmatch '^([0-9a-fA-F]{64}) [ *](.+)$') { throw "Invalid SHA256SUMS entry: $line" }
    $expected = $Matches[1].ToLowerInvariant()
    $manifestRelative = $Matches[2]
    if (-not $manifestRelative -or $manifestRelative.StartsWith('/') -or $manifestRelative.Contains('\') -or
        $manifestRelative.Contains('//') -or $manifestRelative -match '(^|/)\.{1,2}(/|$)' -or
        (Test-ReservedBundleRuntimePath $manifestRelative -IgnoreCase)) {
        throw "Unsafe or reserved SHA256SUMS path: $manifestRelative"
    }
    if (-not $declared.Add($manifestRelative)) { throw "Duplicate or case-colliding SHA256SUMS path: $manifestRelative" }
    $relative = $manifestRelative.Replace('/', [IO.Path]::DirectorySeparatorChar)
    $path = [IO.Path]::GetFullPath((Join-Path $root $relative))
    if (-not $path.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe bundle path: $relative" }
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or $item -isnot [IO.FileInfo] -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Bundle file is missing or unsafe: $relative" }
    $entries.Add([pscustomobject]@{ Path = $path; Relative = $manifestRelative; Expected = $expected })
}
if ($declared.Count -eq 0) { throw 'SHA256SUMS is empty.' }

$actual = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$pending = New-Object System.Collections.Generic.Stack[string]
$pending.Push($root)
$rootPrefix = $root.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
while ($pending.Count -gt 0) {
    $directory = $pending.Pop()
    foreach ($item in @(Get-ChildItem -LiteralPath $directory -Force)) {
        $fullItemPath = [IO.Path]::GetFullPath($item.FullName)
        if (-not $fullItemPath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Offline bundle entry escapes the package root: $fullItemPath"
        }
        $relative = $fullItemPath.Substring($rootPrefix.Length).Replace('\', '/')
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Offline bundle contains a reparse point: $relative"
        }
        if ($item.PSIsContainer) { $pending.Push($item.FullName); continue }
        if ($item -isnot [IO.FileInfo]) { throw "Offline bundle contains a non-regular entry: $relative" }
        if (Test-ReservedBundleRuntimePath $relative) { continue }
        if (-not $actual.Add($relative)) { throw "Offline bundle contains case-colliding paths: $relative" }
    }
}
if ($actual.Count -ne $declared.Count -or @($actual | Where-Object { -not $declared.Contains($_) }).Count -ne 0) {
    throw 'SHA256SUMS does not exactly cover the offline bundle payload.'
}

foreach ($entry in $entries) {
    $actualHash = (Get-FileHash -LiteralPath $entry.Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -cne $entry.Expected) { throw "Checksum mismatch: $($entry.Relative)" }
    $verified++
}

$receiptPath = Join-Path $root '.bundle-verified'
$temporaryReceipt = Join-Path $root ('.bundle-verified.tmp.' + [Guid]::NewGuid().ToString('N'))
try {
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $bytes = $utf8.GetBytes("$manifestHash`n")
    $stream = [IO.FileStream]::new($temporaryReceipt, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough)
    try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    $existing = Get-Item -LiteralPath $receiptPath -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Offline verification receipt is not a regular, non-reparse-point file: $receiptPath"
        }
    }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        Initialize-BundleReceiptMethods
        $moveFlags = if ($existing) { 0x9 } else { 0x8 }
        if (-not [OscarVerifyBundleNative]::MoveFileEx($temporaryReceipt, $receiptPath, $moveFlags)) {
            $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw "Durable offline-verification receipt publication failed (Win32 $code)."
        }
    } else {
        if ($existing) { [IO.File]::Move($temporaryReceipt, $receiptPath, $true) }
        else { [IO.File]::Move($temporaryReceipt, $receiptPath) }
    }
} finally {
    if (Test-Path -LiteralPath $temporaryReceipt) { Remove-Item -LiteralPath $temporaryReceipt -Force -ErrorAction SilentlyContinue }
}
Write-Host "Bundle integrity verified: $verified files." -ForegroundColor Green
