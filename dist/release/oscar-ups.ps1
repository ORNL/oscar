# OSCAR Native UPS Monitoring & Graceful Controlled-Shutdown Host Agent (Windows)
#
# Polls local Windows USB HID UPS (Win32_Battery), NUT (upsc.exe), or apcupsd
# (apcaccess.exe) telemetry, publishes an atomic read-only JSON snapshot at
# .\ups\status.json for the OSCAR container (/run/oscar-ups/status.json), and
# executes an ordered, database-safe controlled shutdown before battery exhaustion.
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Subcommand = 'status',
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArgs = @()
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent $MyInvocation.MyCommand.Path))
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    . $RuntimeHelperPath
}
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Resolve-UpsDockerCommand([string[]]$DockerArgs) {
    if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
        return (Resolve-OscarDockerCommand -DockerArgs $DockerArgs)
    }
    return [pscustomobject]@{
        FilePath    = 'docker'
        Arguments   = @($DockerArgs)
        IsWslNative = $false
    }
}
$UpsDir = Join-Path $ScriptRoot 'ups'
$StatusFile = Join-Path $UpsDir 'status.json'
$ProgramDataRoot = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
$ConfigFile = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_UPS_CONFIG_FILE)) { $env:OSCAR_UPS_CONFIG_FILE } else { Join-Path $ProgramDataRoot 'OSCAR\ups.json' }
$TaskName = 'OSCAR-UPS-Monitor'
$ShutdownMutexName = 'Global\OSCAR-UPS-ControlledShutdown'

function Fail([string]$Message) {
    Write-Error "ERROR: $Message"
    exit 1
}

function Write-Heading([string]$Text) {
    Write-Host "`n== $Text ==" -ForegroundColor Cyan
}

function Test-Administrator {
    if ($env:OSCAR_UPS_ALLOW_NONROOT -eq '1') { return $true }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator {
    if (-not (Test-Administrator)) {
        Fail 'Run this command from an Administrator PowerShell window.'
    }
}

function Initialize-UpsNativeMethods {
    if ('OscarUpsNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarUpsNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool MoveFileEx(string existingName, string newName, uint flags);
}
'@
}

function Assert-NoReparseComponents([string]$TargetPath) {
    $full = [System.IO.Path]::GetFullPath($TargetPath)
    $rootPart = [System.IO.Path]::GetPathRoot($full)
    $current = $rootPart
    foreach ($part in @($full.Substring($rootPart.Length) -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $part
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if (-not $item) { break }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "Path must not contain a reparse point or symbolic link: $current"
        }
        if (-not $item.PSIsContainer) {
            Fail "Directory path component is not a directory: $current"
        }
    }
}

function Assert-UpsPathsSafe {
    Assert-NoReparseComponents $ScriptRoot
    $dirItem = Get-Item -LiteralPath $UpsDir -Force -ErrorAction SilentlyContinue
    if ($dirItem) {
        if (-not $dirItem.PSIsContainer -or ($dirItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "UPS status directory must be a real directory, not a reparse point: $UpsDir"
        }
    }
    $fileItem = Get-Item -LiteralPath $StatusFile -Force -ErrorAction SilentlyContinue
    if ($fileItem) {
        if ($fileItem.PSIsContainer -or ($fileItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "UPS status file must be a regular, non-reparse-point file: $StatusFile"
        }
    }
}

function Ensure-UpsDirectory {
    Assert-UpsPathsSafe
    if (-not (Test-Path -LiteralPath $UpsDir -PathType Container)) {
        New-Item -ItemType Directory -Path $UpsDir -Force | Out-Null
    }
    Assert-UpsPathsSafe
    if (Test-Administrator) {
        $prev = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'SilentlyContinue'
            & net.exe localgroup docker-users *> $null
            if ($LASTEXITCODE -eq 0) {
                & icacls.exe $UpsDir /grant 'docker-users:(OI)(CI)RX' /Q *> $null
            }
        } catch {} finally {
            $ErrorActionPreference = $prev
        }
    }
}

function Write-AtomicUtf8File([string]$DestinationPath, [string]$Content) {
    $parentDir = Split-Path -Parent $DestinationPath
    Assert-NoReparseComponents $parentDir
    if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }
    $existing = Get-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.PSIsContainer -or ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "Destination file is unsafe (directory or reparse point): $DestinationPath"
        }
    }
    $leaf = Split-Path -Leaf $DestinationPath
    $tmpPath = Join-Path $parentDir (".$leaf.tmp." + [Guid]::NewGuid().ToString('N'))
    try {
        $bytes = $Utf8NoBom.GetBytes($Content)
        $stream = [System.IO.FileStream]::new(
            $tmpPath,
            [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None,
            4096,
            [System.IO.FileOptions]::WriteThrough
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        $existingNow = Get-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
        if ($existingNow -and ($existingNow.PSIsContainer -or ($existingNow.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            Fail "Destination path became unsafe before atomic publish: $DestinationPath"
        }
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            Initialize-UpsNativeMethods
            $moveFlags = if ($existingNow) { [uint32]0x9 } else { [uint32]0x8 }
            if (-not [OscarUpsNative]::MoveFileEx($tmpPath, $DestinationPath, $moveFlags)) {
                $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                Fail "Atomic file publish failed for $DestinationPath (Win32 error $code)."
            }
        } else {
            Move-Item -LiteralPath $tmpPath -Destination $DestinationPath -Force
        }
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-ValidTarget([string]$Value) {
    if ([string]::IsNullOrEmpty($Value)) { return $true }
    if ($Value.Length -gt 256) { return $false }
    if ($Value -cnotmatch '^[A-Za-z0-9._:@/+-]+$') { return $false }
    if ($Value.Contains('..')) { return $false }
    return $true
}

function ConvertTo-BoolOption([string]$Value, [string]$OptionName) {
    $low = $Value.Trim().ToLowerInvariant()
    if ($low -ceq 'true') { return $true }
    if ($low -ceq 'false') { return $false }
    Fail "$OptionName must be true or false."
}

function Read-UpsConfig {
    $cfg = [ordered]@{
        enabled           = $false
        driver            = 'auto'
        target            = ''
        autoShutdown      = $true
        minBatteryPct     = 20
        minRuntimeSeconds = 300
        powerOffHost      = $true
    }
    $item = Get-Item -LiteralPath $ConfigFile -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $cfg
    }
    try {
        $raw = [System.IO.File]::ReadAllText($ConfigFile, $Utf8NoBom)
        $parsed = $raw | ConvertFrom-Json
        if ($null -ne $parsed) {
            if ($null -ne $parsed.PSObject.Properties['enabled'] -and $parsed.enabled -is [bool]) {
                $cfg.enabled = [bool]$parsed.enabled
            }
            if ($null -ne $parsed.PSObject.Properties['driver']) {
                $drv = ([string]$parsed.driver).Trim().ToLowerInvariant()
                if ($drv -in @('auto', 'win32', 'nut', 'apcupsd')) { $cfg.driver = $drv }
            }
            if ($null -ne $parsed.PSObject.Properties['target'] -and $null -ne $parsed.target) {
                $tgt = [string]$parsed.target
                if (Test-ValidTarget $tgt) { $cfg.target = $tgt }
            }
            if ($null -ne $parsed.PSObject.Properties['autoShutdown'] -and $parsed.autoShutdown -is [bool]) {
                $cfg.autoShutdown = [bool]$parsed.autoShutdown
            }
            if ($null -ne $parsed.PSObject.Properties['minBatteryPct']) {
                $mp = [int]$parsed.minBatteryPct
                if ($mp -ge 5 -and $mp -le 95) { $cfg.minBatteryPct = $mp }
            }
            if ($null -ne $parsed.PSObject.Properties['minRuntimeSeconds']) {
                $mr = [int]$parsed.minRuntimeSeconds
                if ($mr -ge 60 -and $mr -le 7200) { $cfg.minRuntimeSeconds = $mr }
            }
            if ($null -ne $parsed.PSObject.Properties['powerOffHost'] -and $parsed.powerOffHost -is [bool]) {
                $cfg.powerOffHost = [bool]$parsed.powerOffHost
            }
        }
    } catch {}
    return $cfg
}

function Save-UpsConfig([System.Collections.IDictionary]$Config) {
    $payload = ([ordered]@{
        schemaVersion     = 1
        enabled           = [bool]$Config.enabled
        driver            = [string]$Config.driver
        target            = [string]$Config.target
        autoShutdown      = [bool]$Config.autoShutdown
        minBatteryPct     = [int]$Config.minBatteryPct
        minRuntimeSeconds = [int]$Config.minRuntimeSeconds
        powerOffHost      = [bool]$Config.powerOffHost
        updatedAt         = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    } | ConvertTo-Json -Depth 4) + "`n"
    Write-AtomicUtf8File $ConfigFile $payload
}

function Write-UpsStatusJson([System.Collections.IDictionary]$Snapshot, [System.Collections.IDictionary]$Config) {
    Ensure-UpsDirectory
    $doc = [ordered]@{
        schemaVersion         = 1
        configured            = [bool]$Snapshot.configured
        driver                = if ([string]::IsNullOrEmpty([string]$Snapshot.driver)) { $null } else { [string]$Snapshot.driver }
        upsName               = if ([string]::IsNullOrEmpty([string]$Snapshot.upsName)) { $null } else { [string]$Snapshot.upsName }
        model                 = if ([string]::IsNullOrEmpty([string]$Snapshot.model)) { $null } else { [string]$Snapshot.model }
        status                = [string]$Snapshot.status
        rawStatus             = if ([string]::IsNullOrEmpty([string]$Snapshot.rawStatus)) { $null } else { [string]$Snapshot.rawStatus }
        onBattery             = [bool]$Snapshot.onBattery
        lowBattery            = [bool]$Snapshot.lowBattery
        replaceBattery        = [bool]$Snapshot.replaceBattery
        overload              = [bool]$Snapshot.overload
        shutdownInProgress    = [bool]$Snapshot.shutdownInProgress
        batteryChargePct      = $Snapshot.batteryChargePct
        batteryRuntimeSeconds = $Snapshot.batteryRuntimeSeconds
        loadPct               = $Snapshot.loadPct
        inputVoltage          = $Snapshot.inputVoltage
        shutdownPolicy        = [ordered]@{
            autoShutdownEnabled = [bool]$Config.autoShutdown
            minBatteryPct       = [int]$Config.minBatteryPct
            minRuntimeSeconds   = [int]$Config.minRuntimeSeconds
            powerOffHost        = [bool]$Config.powerOffHost
        }
        updatedAt             = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        message               = [string]$Snapshot.message
    }
    $json = ($doc | ConvertTo-Json -Depth 6) + "`n"
    Write-AtomicUtf8File $StatusFile $json
}

function Format-WindowsArg([string]$Value) {
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bsCount = 0
    for ($i = 0; $i -lt $Value.Length; $i++) {
        $ch = $Value[$i]
        if ($ch -eq '\') {
            $bsCount++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', ($bsCount * 2) + 1)
            [void]$sb.Append('"')
            $bsCount = 0
        } else {
            if ($bsCount -gt 0) {
                [void]$sb.Append('\', $bsCount)
                $bsCount = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($bsCount -gt 0) {
        [void]$sb.Append('\', $bsCount * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-ProcessWithTimeout {
    param(
        [string]$FileName,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 10000,
        [string]$StdinText = $null,
        [string]$WorkingDirectory = $ScriptRoot
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = ((@($Arguments | ForEach-Object { Format-WindowsArg ([string]$_) })) -join ' ')
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = ($null -ne $StdinText)

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($null -ne $StdinText) {
            $bytes = $Utf8NoBom.GetBytes($StdinText)
            $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $proc.StandardInput.BaseStream.Flush()
            $proc.StandardInput.Close()
        }
        $exited = $proc.WaitForExit($TimeoutMs)
        if (-not $exited) {
            try { $proc.Kill() } catch {}
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $true; StdOut = ''; StdErr = 'Timed out' }
        }
        [void]$outTask.Wait(5000)
        [void]$errTask.Wait(5000)
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            TimedOut = $false
            StdOut   = if ($outTask.IsCompleted) { $outTask.Result } else { '' }
            StdErr   = if ($errTask.IsCompleted) { $errTask.Result } else { '' }
        }
    } catch {
        return [pscustomobject]@{ ExitCode = -1; TimedOut = $false; StdOut = ''; StdErr = $_.Exception.Message }
    } finally {
        $proc.Dispose()
    }
}

function New-EmptySnapshot {
    return [ordered]@{
        configured            = $true
        driver                = ''
        upsName               = ''
        model                 = ''
        status                = 'COMMS_LOST'
        rawStatus             = ''
        onBattery             = $false
        lowBattery            = $false
        replaceBattery        = $false
        overload              = $false
        shutdownInProgress    = $false
        batteryChargePct      = $null
        batteryRuntimeSeconds = $null
        loadPct               = $null
        inputVoltage          = $null
        message               = ''
    }
}

function Invoke-ProbeWin32([string]$Target) {
    try {
        $batteries = @(Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop)
    } catch {
        return $null
    }
    if ($batteries.Count -eq 0) { return $null }
    $selected = $null
    if (-not [string]::IsNullOrWhiteSpace($Target)) {
        foreach ($b in $batteries) {
            if ([string]$b.DeviceID -ieq $Target -or [string]$b.Name -ieq $Target) {
                $selected = $b
                break
            }
        }
    }
    if ($null -eq $selected) { $selected = $batteries[0] }

    $snap = New-EmptySnapshot
    $snap.driver = 'win32'
    $snap.upsName = if ($selected.DeviceID) { [string]$selected.DeviceID } else { 'Win32_Battery' }
    $snap.model = if ($selected.Name) { [string]$selected.Name } elseif ($selected.Caption) { [string]$selected.Caption } else { 'Windows HID UPS' }

    $bStatus = if ($null -ne $selected.BatteryStatus) { [int]$selected.BatteryStatus } else { 0 }
    $snap.rawStatus = "Win32_BatteryStatus=$bStatus"

    # Win32_Battery BatteryStatus:
    # 1 = Discharging (Other/On Battery), 2 = AC Power, 3 = Fully Charged,
    # 4 = Low, 5 = Critical, 6 = Charging, 7 = Charging and High,
    # 8 = Charging and Low, 9 = Charging and Critical, 11 = Partially Charged
    if ($bStatus -in @(1, 4, 5)) {
        $snap.onBattery = $true
    }
    if ($bStatus -in @(4, 5)) {
        $snap.lowBattery = $true
    }
    if ($null -ne $selected.EstimatedChargeRemaining) {
        $pct = [int]$selected.EstimatedChargeRemaining
        if ($pct -ge 0 -and $pct -le 100) { $snap.batteryChargePct = $pct }
    }
    if ($null -ne $selected.EstimatedRunTime) {
        $rtMin = [int64]$selected.EstimatedRunTime
        # Windows returns 71582788 minutes (UINT32_MAX / 60) when on AC / unknown.
        if ($rtMin -ge 0 -and $rtMin -lt 1000000) {
            $snap.batteryRuntimeSeconds = [int]($rtMin * 60)
        }
    }
    if ($selected.Status -and ([string]$selected.Status -ieq 'Pred Fail' -or [string]$selected.Status -ieq 'Error')) {
        $snap.replaceBattery = $true
    }

    if ($snap.onBattery -and $snap.lowBattery) {
        $snap.status = 'LOW_BATTERY'
        $snap.message = "Windows HID UPS on battery with low charge ($($snap.model))."
    } elseif ($snap.onBattery) {
        $snap.status = 'ON_BATTERY'
        $snap.message = "Windows HID UPS running on battery power ($($snap.model))."
    } elseif ($bStatus -in @(2, 3, 6, 7, 8, 9, 11)) {
        $snap.status = 'ONLINE'
        $snap.message = 'UPS is online (AC utility power).'
    } else {
        $snap.status = 'COMMS_LOST'
        $snap.message = "Windows HID UPS reported unknown battery status ($bStatus)."
    }
    return $snap
}

function Find-ExternalExe([string]$Name, [string[]]$FallbackPaths) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in $FallbackPaths) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    }
    return $null
}

function Invoke-ProbeNut([string]$Target) {
    $upsc = Find-ExternalExe 'upsc.exe' @(
        'C:\Program Files (x86)\NUT\bin\upsc.exe',
        'C:\Program Files\NUT\bin\upsc.exe'
    )
    if (-not $upsc) { return $null }
    $effectiveTarget = $Target
    if ([string]::IsNullOrWhiteSpace($effectiveTarget)) {
        $listRes = Invoke-ProcessWithTimeout -FileName $upsc -Arguments @('-l') -TimeoutMs 5000
        if ($listRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($listRes.StdOut)) {
            $first = @($listRes.StdOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -First 1
            if ($first) { $effectiveTarget = "$($first.Trim())@localhost" }
        }
        if ([string]::IsNullOrWhiteSpace($effectiveTarget)) { $effectiveTarget = 'ups@localhost' }
    }
    $res = Invoke-ProcessWithTimeout -FileName $upsc -Arguments @($effectiveTarget) -TimeoutMs 10000
    if ($res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.StdOut)) { return $null }

    $snap = New-EmptySnapshot
    $snap.driver = 'nut'
    $snap.upsName = $effectiveTarget
    $mfr = ''
    $mdl = ''
    foreach ($line in ($res.StdOut -split "`r?`n")) {
        $idx = $line.IndexOf(':')
        if ($idx -le 0) { continue }
        $key = $line.Substring(0, $idx).Trim()
        $val = $line.Substring($idx + 1).Trim()
        switch ($key) {
            'ups.status'      { $snap.rawStatus = $val }
            'battery.charge'  { $d = 0.0; if ([double]::TryParse($val, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.batteryChargePct = [Math]::Round($d, 2) } }
            'battery.runtime' { $d = 0.0; if ([double]::TryParse($val, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.batteryRuntimeSeconds = [int][Math]::Round($d) } }
            'ups.load'        { $d = 0.0; if ([double]::TryParse($val, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.loadPct = [Math]::Round($d, 2) } }
            'input.voltage'   { $d = 0.0; if ([double]::TryParse($val, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.inputVoltage = [Math]::Round($d, 2) } }
            'ups.mfr'         { if (-not $mfr) { $mfr = $val } }
            'device.mfr'      { if (-not $mfr) { $mfr = $val } }
            'ups.model'       { if (-not $mdl) { $mdl = $val } }
            'device.model'    { if (-not $mdl) { $mdl = $val } }
        }
    }
    if ($mfr -and $mdl) {
        $snap.model = if ($mdl.StartsWith($mfr, [StringComparison]::OrdinalIgnoreCase)) { $mdl } else { "$mfr $mdl" }
    } elseif ($mdl) {
        $snap.model = $mdl
    } elseif ($mfr) {
        $snap.model = $mfr
    }

    $sawOl = $false
    $sawBad = $false
    $fsd = $false
    foreach ($tok in ($snap.rawStatus -split '\s+' | Where-Object { $_ })) {
        switch ($tok.ToUpperInvariant()) {
            'OL'      { $sawOl = $true }
            'OB'      { $snap.onBattery = $true }
            'DISCHRG' { $snap.onBattery = $true }
            'LB'      { $snap.lowBattery = $true }
            'RB'      { $snap.replaceBattery = $true }
            'OVER'    { $snap.overload = $true }
            'FSD'     { $fsd = $true }
            'COMMBAD' { $sawBad = $true }
            'NOCOMM'  { $sawBad = $true }
            'OFF'     { $sawBad = $true }
        }
    }
    if ($fsd) {
        $snap.status = 'SHUTTING_DOWN'
        $snap.shutdownInProgress = $true
        $snap.message = "UPS forced shutdown (FSD) signaled by NUT ($effectiveTarget)."
    } elseif ($sawBad -or [string]::IsNullOrWhiteSpace($snap.rawStatus)) {
        $snap.status = 'COMMS_LOST'
        $snap.message = "NUT reported communication loss with UPS ($effectiveTarget)."
    } elseif ($snap.onBattery -and $snap.lowBattery) {
        $snap.status = 'LOW_BATTERY'
        $snap.message = "UPS on battery with LOW BATTERY warning ($effectiveTarget)."
    } elseif ($snap.onBattery) {
        $snap.status = 'ON_BATTERY'
        $snap.message = "UPS running on battery power ($effectiveTarget)."
    } elseif ($sawOl) {
        $snap.status = 'ONLINE'
        $snap.message = 'UPS is online (AC utility power).'
    } else {
        $snap.status = 'ONLINE'
        $snap.message = "UPS reporting status: $($snap.rawStatus)."
    }
    return $snap
}

function Invoke-ProbeApcupsd([string]$Target) {
    $apc = Find-ExternalExe 'apcaccess.exe' @(
        'C:\apcupsd\bin\apcaccess.exe',
        'C:\Program Files\apcupsd\bin\apcaccess.exe',
        'C:\Program Files (x86)\apcupsd\bin\apcaccess.exe'
    )
    if (-not $apc) { return $null }
    $effectiveTarget = if ([string]::IsNullOrWhiteSpace($Target)) { '127.0.0.1:3551' } else { $Target }
    $res = Invoke-ProcessWithTimeout -FileName $apc -Arguments @('status', $effectiveTarget) -TimeoutMs 10000
    if ($res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.StdOut)) { return $null }

    $snap = New-EmptySnapshot
    $snap.driver = 'apcupsd'
    $snap.upsName = $effectiveTarget
    foreach ($line in ($res.StdOut -split "`r?`n")) {
        $idx = $line.IndexOf(':')
        if ($idx -le 0) { continue }
        $key = $line.Substring(0, $idx).Trim().ToUpperInvariant()
        $val = $line.Substring($idx + 1).Trim()
        $firstTok = ($val -split '\s+')[0]
        $d = 0.0
        switch ($key) {
            'STATUS'   { $snap.rawStatus = $val }
            'UPSNAME'  { if ($val) { $snap.upsName = $val } }
            'MODEL'    { $snap.model = $val }
            'BCHARGE'  { if ([double]::TryParse($firstTok, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.batteryChargePct = [Math]::Round($d, 2) } }
            'TIMELEFT' { if ([double]::TryParse($firstTok, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.batteryRuntimeSeconds = [int][Math]::Round($d * 60.0) } }
            'LOADPCT'  { if ([double]::TryParse($firstTok, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.loadPct = [Math]::Round($d, 2) } }
            'LINEV'    { if ([double]::TryParse($firstTok, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { $snap.inputVoltage = [Math]::Round($d, 2) } }
        }
    }
    $upper = ([string]$snap.rawStatus).ToUpperInvariant()
    if ($upper.Contains('ONBATT')) { $snap.onBattery = $true }
    if ($upper.Contains('LOWBATT')) { $snap.lowBattery = $true }
    if ($upper.Contains('REPLACEBATT')) { $snap.replaceBattery = $true }
    if ($upper.Contains('OVERLOAD')) { $snap.overload = $true }
    $fsd = $upper.Contains('SHUTTING DOWN')

    if ($fsd) {
        $snap.status = 'SHUTTING_DOWN'
        $snap.shutdownInProgress = $true
        $snap.message = "UPS shutdown signaled by apcupsd ($($snap.upsName))."
    } elseif ($upper.Contains('COMMLOST') -or [string]::IsNullOrWhiteSpace($upper)) {
        $snap.status = 'COMMS_LOST'
        $snap.message = "apcupsd reported communication loss with UPS ($($snap.upsName))."
    } elseif ($snap.onBattery -and $snap.lowBattery) {
        $snap.status = 'LOW_BATTERY'
        $snap.message = "UPS on battery with LOW BATTERY warning ($($snap.upsName))."
    } elseif ($snap.onBattery) {
        $snap.status = 'ON_BATTERY'
        $snap.message = "UPS running on battery power ($($snap.upsName))."
    } elseif ($upper.Contains('ONLINE')) {
        $snap.status = 'ONLINE'
        $snap.message = 'UPS is online (AC utility power).'
    } else {
        $snap.status = 'ONLINE'
        $snap.message = "UPS reporting status: $($snap.rawStatus)."
    }
    return $snap
}

function Test-ComposeServiceRunning([string]$ServiceName) {
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf) -or -not (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        return $false
    }
    $cmd = Resolve-UpsDockerCommand @(
        'compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile,
        'ps', '--status', 'running', '--services'
    )
    if (-not $cmd.IsWslNative -and (-not (Get-Command docker -ErrorAction SilentlyContinue))) { return $false }
    $res = Invoke-ProcessWithTimeout -FileName $cmd.FilePath -Arguments $cmd.Arguments -TimeoutMs 10000
    if ($res.ExitCode -ne 0) { return $false }
    foreach ($line in ($res.StdOut -split "`r?`n")) {
        if ($line.Trim() -ceq $ServiceName) { return $true }
    }
    return $false
}

function Invoke-UpsComposeStop([string]$ServiceName, [int]$TimeoutMs) {
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf) -or -not (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        return
    }
    $cmd = Resolve-UpsDockerCommand @(
        'compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile,
        'stop', $ServiceName
    )
    $res = Invoke-ProcessWithTimeout -FileName $cmd.FilePath -Arguments $cmd.Arguments -TimeoutMs $TimeoutMs
    if ($res.ExitCode -ne 0) {
        Write-Warning "docker compose stop $ServiceName exited $($res.ExitCode); continuing shutdown."
    }
}

function Invoke-PostgresCheckpointBounded {
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf) -or -not (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        return
    }
    # Read secret via POSIX IFS= read -r stdin redirection inside the container.
    $checkpointScript = "IFS= read -r PGPASSWORD </run/secrets/postgres_bootstrap_password || true`nexport PGPASSWORD`nexec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis -c 'CHECKPOINT;'`n# oscar-powershell-stdin-terminator`n"
    $cmd = Resolve-UpsDockerCommand @(
        'compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile,
        'exec', '-T', 'postgres', 'sh', '-seu'
    )
    $res = Invoke-ProcessWithTimeout -FileName $cmd.FilePath -Arguments $cmd.Arguments -TimeoutMs 30000 -StdinText $checkpointScript
    if ($res.ExitCode -ne 0) {
        Write-Warning "PostgreSQL CHECKPOINT timed out or failed (exit $($res.ExitCode)); proceeding to stop postgres."
    }
}

function Invoke-Poll([string[]]$Tokens) {
    $dryRun = $false
    foreach ($t in $Tokens) {
        if ($t -match '^(-DryRun|--dry-run)$') { $dryRun = $true }
        elseif ($t -match '^(-Help|--help|-h)$') { Show-Usage; return }
        else { Fail "Unknown poll option: $t" }
    }

    $cfg = Read-UpsConfig
    if (-not $cfg.enabled) {
        $unconf = New-EmptySnapshot
        $unconf.configured = $false
        $unconf.status = 'UNCONFIGURED'
        $unconf.message = 'UPS monitoring is not configured.'
        Write-UpsStatusJson $unconf $cfg
        return
    }

    $snap = $null
    switch ($cfg.driver) {
        'win32'   { $snap = Invoke-ProbeWin32 $cfg.target }
        'nut'     { $snap = Invoke-ProbeNut $cfg.target }
        'apcupsd' { $snap = Invoke-ProbeApcupsd $cfg.target }
        'auto' {
            if ($cfg.target.Contains('@')) {
                $snap = Invoke-ProbeNut $cfg.target
                if ($null -eq $snap) { $snap = Invoke-ProbeWin32 '' }
                if ($null -eq $snap) { $snap = Invoke-ProbeApcupsd '' }
            } elseif ($cfg.target.Contains(':')) {
                $snap = Invoke-ProbeApcupsd $cfg.target
                if ($null -eq $snap) { $snap = Invoke-ProbeWin32 '' }
                if ($null -eq $snap) { $snap = Invoke-ProbeNut '' }
            } else {
                $snap = Invoke-ProbeWin32 $cfg.target
                if ($null -eq $snap) { $snap = Invoke-ProbeNut $cfg.target }
                if ($null -eq $snap) { $snap = Invoke-ProbeApcupsd $cfg.target }
            }
        }
    }

    if ($null -eq $snap) {
        $snap = New-EmptySnapshot
        $snap.driver = $cfg.driver
        $snap.upsName = if ($cfg.target) { $cfg.target } else { 'auto' }
        $snap.status = 'COMMS_LOST'
        $snap.message = "Unable to communicate with UPS via driver '$($cfg.driver)'."
    }

    $thresholdReason = ''
    if ($snap.status -ceq 'SHUTTING_DOWN') {
        $thresholdReason = 'UPS signaled forced shutdown'
    } elseif ($snap.onBattery) {
        if ($snap.lowBattery) {
            $thresholdReason = 'UPS reported low battery'
        } elseif ($null -ne $snap.batteryChargePct -and [double]$snap.batteryChargePct -le [double]$cfg.minBatteryPct) {
            $snap.lowBattery = $true
            $snap.status = 'LOW_BATTERY'
            $thresholdReason = "battery charge $($snap.batteryChargePct)% <= threshold $($cfg.minBatteryPct)%"
        } elseif ($null -ne $snap.batteryRuntimeSeconds -and [int]$snap.batteryRuntimeSeconds -le [int]$cfg.minRuntimeSeconds) {
            $snap.lowBattery = $true
            $snap.status = 'LOW_BATTERY'
            $thresholdReason = "estimated runtime $($snap.batteryRuntimeSeconds)s <= threshold $($cfg.minRuntimeSeconds)s"
        }
    }

    $shouldShutdown = (-not [string]::IsNullOrEmpty($thresholdReason)) -and [bool]$cfg.autoShutdown
    if ($shouldShutdown -and $snap.status -cne 'SHUTTING_DOWN') {
        $snap.message = "UPS threshold reached ($thresholdReason)."
    }

    Write-UpsStatusJson $snap $cfg

    if ($shouldShutdown) {
        if ($dryRun) {
            Write-Host "[DRY-RUN] UPS shutdown threshold breached ($thresholdReason). Would execute controlled OSCAR shutdown (powerOffHost=$($cfg.powerOffHost))." -ForegroundColor Yellow
            return
        }
        Invoke-ControlledShutdown @('-Reason', $thresholdReason)
    }
}

function Invoke-ControlledShutdown([string[]]$Tokens) {
    $dryRun = $false
    $noHostPowerOff = $false
    $reason = 'UPS critical battery threshold reached'
    $i = 0
    while ($i -lt $Tokens.Count) {
        $tok = $Tokens[$i]
        if ($tok -match '^(-DryRun|--dry-run)$') { $dryRun = $true; $i++; continue }
        if ($tok -match '^(-NoHostPowerOff|--no-host-poweroff)$') { $noHostPowerOff = $true; $i++; continue }
        if ($tok -match '^(-Reason|--reason)$') {
            if ($i + 1 -ge $Tokens.Count) { Fail 'Missing value for -Reason.' }
            $reason = $Tokens[$i + 1]; $i += 2; continue
        }
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        Fail "Unknown shutdown option: $tok"
    }

    if (-not $dryRun) { Assert-Administrator }
    $cfg = Read-UpsConfig
    $effectivePowerOff = [bool]$cfg.powerOffHost -and (-not $noHostPowerOff)

    if ($dryRun) {
        Write-Heading 'OSCAR UPS Controlled Shutdown - Dry-Run Verification'
        Write-Host "Reason:             $reason"
        Write-Host "Release directory:  $ScriptRoot"
        Write-Host "Config file:        $ConfigFile (enabled=$($cfg.enabled), driver=$($cfg.driver))"
        Write-Host "Host power-off:     $effectivePowerOff (config=$($cfg.powerOffHost), -NoHostPowerOff=$noHostPowerOff)"
        Assert-UpsPathsSafe
        Write-Host "`nPrecondition checks:"
        Write-Host "  [check] UPS status directory safe ($UpsDir): True"
        Write-Host "  [check] compose.yaml present: $(Test-Path -LiteralPath (Join-Path $ScriptRoot 'compose.yaml') -PathType Leaf)"
        Write-Host "  [check] .env present: $(Test-Path -LiteralPath (Join-Path $ScriptRoot '.env') -PathType Leaf)"
        $dockerOk = $false
        $infoCmd = Resolve-UpsDockerCommand @('info')
        if ($infoCmd.IsWslNative -or (Get-Command docker -ErrorAction SilentlyContinue)) {
            $dRes = Invoke-ProcessWithTimeout -FileName $infoCmd.FilePath -Arguments $infoCmd.Arguments -TimeoutMs 5000
            $dockerOk = ($dRes.ExitCode -eq 0)
        }
        Write-Host "  [check] Docker daemon reachable: $dockerOk"
        if ($dockerOk) {
            foreach ($svc in @('gateway', 'oscar', 'postgres')) {
                Write-Host ("  [check] Service {0,-8} running: {1}" -f $svc, (Test-ComposeServiceRunning $svc))
            }
        }
        Write-Host "`nOrdered shutdown plan (not executed in -DryRun mode):"
        Write-Host "  1. Publish $StatusFile with status='SHUTTING_DOWN', shutdownInProgress=true."
        Write-Host "  2. Stop oscar-sandbox (if active), oscar-remote-access (stop-if-enabled), and gateway."
        Write-Host "  3. Stop oscar (45s grace period to drain SensorHub modules, Parquet writers, and DB writes)."
        Write-Host "  4. Run PostgreSQL CHECKPOINT; via bootstrap psql (30s bounded timeout, POSIX IFS= read -r)."
        Write-Host "  5. Stop postgres (60s grace period)."
        if ($effectivePowerOff) {
            Write-Host "  6. Power off Windows host via Stop-Computer -Force."
        } else {
            Write-Host "  6. Host power-off skipped (powerOffHost=false or -NoHostPowerOff)."
        }
        return
    }

    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($true, $ShutdownMutexName, [ref]$createdNew)
    if (-not $createdNew) {
        $mutex.Dispose()
        Write-Warning 'UPS controlled shutdown is already in progress; exiting.'
        return
    }
    try {
        try {
            Write-EventLog -LogName Application -Source 'Application' -EntryType Warning -EventId 6006 `
                -Message "OSCAR UPS controlled shutdown initiated: $reason" -ErrorAction SilentlyContinue
        } catch {}

        Write-Heading "OSCAR UPS Controlled Shutdown ($reason)"

        # Step 1: Publish SHUTTING_DOWN telemetry snapshot before stopping gateway.
        Write-Host '[1/6] Publishing SHUTTING_DOWN telemetry snapshot...'
        $snap = New-EmptySnapshot
        $snap.driver = $cfg.driver
        $snap.upsName = if ($cfg.target) { $cfg.target } else { 'ups' }
        if (Test-Path -LiteralPath $StatusFile -PathType Leaf) {
            try {
                $prev = [System.IO.File]::ReadAllText($StatusFile, $Utf8NoBom) | ConvertFrom-Json
                if ($prev.driver) { $snap.driver = [string]$prev.driver }
                if ($prev.upsName) { $snap.upsName = [string]$prev.upsName }
                if ($prev.model) { $snap.model = [string]$prev.model }
                if ($null -ne $prev.batteryChargePct) { $snap.batteryChargePct = $prev.batteryChargePct }
                if ($null -ne $prev.batteryRuntimeSeconds) { $snap.batteryRuntimeSeconds = $prev.batteryRuntimeSeconds }
                if ($null -ne $prev.loadPct) { $snap.loadPct = $prev.loadPct }
                if ($null -ne $prev.inputVoltage) { $snap.inputVoltage = $prev.inputVoltage }
                if ($prev.replaceBattery -is [bool]) { $snap.replaceBattery = [bool]$prev.replaceBattery }
                if ($prev.overload -is [bool]) { $snap.overload = [bool]$prev.overload }
            } catch {}
        }
        $snap.status = 'SHUTTING_DOWN'
        $snap.rawStatus = 'OB LB FSD'
        $snap.onBattery = $true
        $snap.lowBattery = $true
        $snap.shutdownInProgress = $true
        $snap.message = "Controlled OSCAR shutdown in progress: $reason"
        $policyForSnap = [ordered]@{
            autoShutdown      = $cfg.autoShutdown
            minBatteryPct     = $cfg.minBatteryPct
            minRuntimeSeconds = $cfg.minRuntimeSeconds
            powerOffHost      = $effectivePowerOff
        }
        Write-UpsStatusJson $snap $policyForSnap

        if (Test-ComposeServiceRunning 'gateway') {
            Start-Sleep -Seconds 2
        }

        # Step 2: Stop oscar-sandbox, oscar-remote-access, and gateway.
        Write-Host '[2/6] Stopping oscar-sandbox, remote-access, and gateway...'
        $sandboxScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
        if (Test-Path -LiteralPath $sandboxScript -PathType Leaf) {
            $sbCmd = Resolve-UpsDockerCommand @('ps', '-q', '--filter', 'label=com.docker.compose.project=oscar-sandbox')
            $sbCheck = Invoke-ProcessWithTimeout -FileName $sbCmd.FilePath -Arguments $sbCmd.Arguments -TimeoutMs 5000
            if ($sbCheck.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($sbCheck.StdOut)) {
                [void](Invoke-ProcessWithTimeout -FileName 'powershell.exe' -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $sandboxScript, 'stop') -TimeoutMs 30000)
            }
        }
        $remoteScript = Join-Path $ScriptRoot 'oscar-remote-access.ps1'
        if (Test-Path -LiteralPath $remoteScript -PathType Leaf) {
            [void](Invoke-ProcessWithTimeout -FileName 'powershell.exe' -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $remoteScript, 'stop-if-enabled') -TimeoutMs 20000)
        }
        if (Test-ComposeServiceRunning 'gateway') {
            Invoke-UpsComposeStop 'gateway' 30000
        }

        # Step 3: Stop OSCAR JVM cleanly while PostgreSQL stays up.
        Write-Host '[3/6] Stopping oscar application container (draining writers while PostgreSQL stays up)...'
        if (Test-ComposeServiceRunning 'oscar') {
            Invoke-UpsComposeStop 'oscar' 60000
        }

        # Step 4: Execute bounded PostgreSQL CHECKPOINT.
        Write-Host '[4/6] Executing PostgreSQL CHECKPOINT (bounded 30s timeout)...'
        if (Test-ComposeServiceRunning 'postgres') {
            Invoke-PostgresCheckpointBounded
        }

        # Step 5: Stop PostgreSQL cleanly.
        Write-Host '[5/6] Stopping postgres container...'
        if (Test-ComposeServiceRunning 'postgres') {
            Invoke-UpsComposeStop 'postgres' 75000
        }

        # Step 6: Optional Windows host power-off.
        Write-Host '[6/6] Finalizing shutdown...'
        if ($effectivePowerOff) {
            Write-Host 'Powering off Windows host now...' -ForegroundColor Yellow
            Stop-Computer -Force
        } else {
            Write-Host "OSCAR services stopped cleanly. Host power-off skipped (powerOffHost=$effectivePowerOff)." -ForegroundColor Green
        }
    } finally {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
}

function Invoke-RemoveAgent([switch]$Quiet) {
    if (-not $Quiet) { Assert-Administrator }
    if ($env:OSCAR_UPS_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        try {
            Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'oscar-ups\.ps1' -and $_.CommandLine -match 'agent-watch' } |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        } catch {}
    }
    if (-not $Quiet) {
        Write-Host 'Removed OSCAR UPS monitoring Scheduled Task.' -ForegroundColor Green
    }
}

function Invoke-InstallAgent {
    Assert-Administrator
    $cfg = Read-UpsConfig
    Ensure-UpsDirectory

    if (-not $cfg.enabled) {
        Invoke-RemoveAgent -Quiet
        if (-not (Test-Path -LiteralPath $StatusFile -PathType Leaf)) {
            $unconf = New-EmptySnapshot
            $unconf.configured = $false
            $unconf.status = 'UNCONFIGURED'
            $unconf.message = 'UPS monitoring is not configured.'
            Write-UpsStatusJson $unconf $cfg
        }
        return
    }

    if ($env:OSCAR_UPS_SKIP_TASK -ne '1') {
        Invoke-RemoveAgent -Quiet
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $selfScript = Join-Path $ScriptRoot 'oscar-ups.ps1'
        $action = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$selfScript`" agent-watch" -WorkingDirectory $ScriptRoot
        $triggerBoot = New-ScheduledTaskTrigger -AtStartup
        $triggerKeepAlive = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 6
        $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($triggerBoot, $triggerKeepAlive) -Settings $settings -Principal $principal -Force | Out-Null
        Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Write-Host "Installed and started Scheduled Task '$TaskName' (10s polling loop)." -ForegroundColor Green
    }

    try { Invoke-Poll @('-DryRun') | Out-Null } catch {}
}

function Invoke-AgentWatch {
    Assert-Administrator
    while ($true) {
        $cfg = Read-UpsConfig
        if (-not $cfg.enabled) { return }
        try { Invoke-Poll @() } catch {}
        Start-Sleep -Seconds 10
    }
}

function Invoke-Configure([string[]]$Tokens) {
    Assert-Administrator
    $cfg = Read-UpsConfig
    $disable = $false
    $driver = [string]$cfg.driver
    $target = [string]$cfg.target
    $autoSd = [bool]$cfg.autoShutdown
    $minPct = [int]$cfg.minBatteryPct
    $minRt = [int]$cfg.minRuntimeSeconds
    $powerOff = [bool]$cfg.powerOffHost

    $i = 0
    while ($i -lt $Tokens.Count) {
        $tok = $Tokens[$i]
        if ($tok -match '^(-Disable|--disable)$') { $disable = $true; $i++; continue }
        if ($tok -match '^(-Driver|--driver)$') {
            if ($i + 1 -ge $Tokens.Count) { Fail 'Missing value for -Driver.' }
            $driver = $Tokens[$i + 1].Trim().ToLowerInvariant(); $i += 2; continue
        }
        if ($tok -match '^(-Target|--target)$') {
            if ($i + 1 -ge $Tokens.Count) { Fail 'Missing value for -Target.' }
            $target = $Tokens[$i + 1].Trim(); $i += 2; continue
        }
        if ($tok -match '^(-MinBatteryPct|--min-battery-pct)$') {
            if ($i + 1 -ge $Tokens.Count) { Fail 'Missing value for -MinBatteryPct.' }
            $v = 0
            if (-not [int]::TryParse($Tokens[$i + 1], [ref]$v) -or $v -lt 5 -or $v -gt 95) {
                Fail '-MinBatteryPct must be an integer between 5 and 95.'
            }
            $minPct = $v; $i += 2; continue
        }
        if ($tok -match '^(-MinRuntimeSeconds|--min-runtime-seconds)$') {
            if ($i + 1 -ge $Tokens.Count) { Fail 'Missing value for -MinRuntimeSeconds.' }
            $v = 0
            if (-not [int]::TryParse($Tokens[$i + 1], [ref]$v) -or $v -lt 60 -or $v -gt 7200) {
                Fail '-MinRuntimeSeconds must be an integer between 60 and 7200.'
            }
            $minRt = $v; $i += 2; continue
        }
        if ($tok -match '^(-AutoShutdown|--auto-shutdown)$') {
            if ($i + 1 -ge $Tokens.Count) { Fail 'Missing value for -AutoShutdown.' }
            $autoSd = ConvertTo-BoolOption $Tokens[$i + 1] '-AutoShutdown'; $i += 2; continue
        }
        if ($tok -match '^(-PowerOffHost|--poweroff-host)$') {
            if ($i + 1 -ge $Tokens.Count) { Fail 'Missing value for -PowerOffHost.' }
            $powerOff = ConvertTo-BoolOption $Tokens[$i + 1] '-PowerOffHost'; $i += 2; continue
        }
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        Fail "Unknown configure option: $tok"
    }

    if ($driver -cnotin @('auto', 'win32', 'nut', 'apcupsd')) {
        Fail '-Driver must be one of: auto, win32, nut, apcupsd.'
    }
    if (-not (Test-ValidTarget $target)) {
        Fail "Invalid -Target value: $target"
    }

    $newCfg = [ordered]@{
        enabled           = (-not $disable)
        driver            = $driver
        target            = $target
        autoShutdown      = $autoSd
        minBatteryPct     = $minPct
        minRuntimeSeconds = $minRt
        powerOffHost      = $powerOff
    }
    Save-UpsConfig $newCfg

    if ($disable) {
        Invoke-RemoveAgent -Quiet
        $unconf = New-EmptySnapshot
        $unconf.configured = $false
        $unconf.status = 'UNCONFIGURED'
        $unconf.message = 'UPS monitoring is disabled.'
        Write-UpsStatusJson $unconf $newCfg
        Write-Host "UPS monitoring disabled (saved $ConfigFile)." -ForegroundColor Yellow
        return
    }

    Invoke-InstallAgent
    Invoke-Poll @('-DryRun')
    $displayTarget = if ($target) { $target } else { 'auto' }
    Write-Host "UPS monitoring configured (driver=$driver, target=$displayTarget, autoShutdown=$autoSd, minBattery=$minPct%, minRuntime=${minRt}s, powerOffHost=$powerOff)." -ForegroundColor Green
}

function Invoke-Simulate([string[]]$Tokens) {
    $state = 'ONLINE'
    $batteryPct = $null
    $runtimeSec = $null
    $loadPct = $null
    $inputVoltage = $null
    $model = 'Simulated UPS 1500VA'
    $upsName = 'sim-ups@localhost'
    $driver = 'simulated'
    $replaceBattery = $false
    $overload = $false
    $message = ''

    $i = 0
    while ($i -lt $Tokens.Count) {
        $tok = $Tokens[$i]
        if ($tok -match '^(-State|--state)$') { $state = $Tokens[$i + 1].Trim().ToUpperInvariant(); $i += 2; continue }
        if ($tok -match '^(-BatteryPct|--battery-pct)$') {
            $d = 0.0
            if (-not [double]::TryParse($Tokens[$i + 1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -or $d -lt 0 -or $d -gt 100) {
                Fail '-BatteryPct must be between 0 and 100.'
            }
            $batteryPct = [Math]::Round($d, 2); $i += 2; continue
        }
        if ($tok -match '^(-RuntimeSeconds|--runtime-seconds)$') {
            $v = 0
            if (-not [int]::TryParse($Tokens[$i + 1], [ref]$v) -or $v -lt 0) {
                Fail '-RuntimeSeconds must be a non-negative integer.'
            }
            $runtimeSec = $v; $i += 2; continue
        }
        if ($tok -match '^(-LoadPct|--load-pct)$') {
            $d = 0.0
            if (-not [double]::TryParse($Tokens[$i + 1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -or $d -lt 0 -or $d -gt 100) {
                Fail '-LoadPct must be between 0 and 100.'
            }
            $loadPct = [Math]::Round($d, 2); $i += 2; continue
        }
        if ($tok -match '^(-InputVoltage|--input-voltage)$') {
            $d = 0.0
            if (-not [double]::TryParse($Tokens[$i + 1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -or $d -lt 0) {
                Fail '-InputVoltage must be a non-negative number.'
            }
            $inputVoltage = [Math]::Round($d, 2); $i += 2; continue
        }
        if ($tok -match '^(-Model|--model)$') { $model = $Tokens[$i + 1]; $i += 2; continue }
        if ($tok -match '^(-UpsName|--ups-name)$') { $upsName = $Tokens[$i + 1]; $i += 2; continue }
        if ($tok -match '^(-Driver|--driver)$') { $driver = $Tokens[$i + 1]; $i += 2; continue }
        if ($tok -match '^(-ReplaceBattery|--replace-battery)$') { $replaceBattery = $true; $i++; continue }
        if ($tok -match '^(-Overload|--overload)$') { $overload = $true; $i++; continue }
        if ($tok -match '^(-Message|--message)$') { $message = $Tokens[$i + 1]; $i += 2; continue }
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        Fail "Unknown simulate option: $tok"
    }

    if ($state -cnotin @('ONLINE', 'ON_BATTERY', 'LOW_BATTERY', 'SHUTTING_DOWN', 'COMMS_LOST', 'UNCONFIGURED')) {
        Fail '-State must be one of: ONLINE, ON_BATTERY, LOW_BATTERY, SHUTTING_DOWN, COMMS_LOST, UNCONFIGURED.'
    }

    $cfg = Read-UpsConfig
    $snap = New-EmptySnapshot
    $snap.driver = $driver
    $snap.upsName = $upsName
    $snap.model = $model
    $snap.status = $state
    $snap.replaceBattery = $replaceBattery
    $snap.overload = $overload

    switch ($state) {
        'UNCONFIGURED' {
            $snap.configured = $false; $snap.driver = ''; $snap.upsName = ''; $snap.model = ''; $snap.rawStatus = ''
            if (-not $message) { $message = 'UPS monitoring is not configured.' }
        }
        'ONLINE' {
            $snap.rawStatus = 'OL'
            if ($null -eq $batteryPct) { $batteryPct = 100 }
            if ($null -eq $runtimeSec) { $runtimeSec = 2400 }
            if ($null -eq $loadPct) { $loadPct = 24 }
            if ($null -eq $inputVoltage) { $inputVoltage = 120.0 }
            if (-not $message) { $message = 'Simulated UPS is online (AC utility power).' }
        }
        'ON_BATTERY' {
            $snap.onBattery = $true; $snap.rawStatus = 'OB DISCHRG'
            if ($null -eq $batteryPct) { $batteryPct = 72 }
            if ($null -eq $runtimeSec) { $runtimeSec = 900 }
            if ($null -eq $loadPct) { $loadPct = 28 }
            if ($null -eq $inputVoltage) { $inputVoltage = 0.0 }
            if (-not $message) { $message = 'Simulated utility power outage: UPS running on battery.' }
        }
        'LOW_BATTERY' {
            $snap.onBattery = $true; $snap.lowBattery = $true; $snap.rawStatus = 'OB LB'
            if ($null -eq $batteryPct) { $batteryPct = 15 }
            if ($null -eq $runtimeSec) { $runtimeSec = 180 }
            if ($null -eq $loadPct) { $loadPct = 30 }
            if ($null -eq $inputVoltage) { $inputVoltage = 0.0 }
            if (-not $message) { $message = 'Simulated UPS low battery warning.' }
        }
        'SHUTTING_DOWN' {
            $snap.onBattery = $true; $snap.lowBattery = $true; $snap.shutdownInProgress = $true; $snap.rawStatus = 'OB LB FSD'
            if ($null -eq $batteryPct) { $batteryPct = 10 }
            if ($null -eq $runtimeSec) { $runtimeSec = 90 }
            if ($null -eq $loadPct) { $loadPct = 30 }
            if ($null -eq $inputVoltage) { $inputVoltage = 0.0 }
            if (-not $message) { $message = 'Simulated controlled OSCAR shutdown in progress (no containers stopped).' }
        }
        'COMMS_LOST' {
            $snap.rawStatus = 'COMMBAD'
            if (-not $message) { $message = 'Simulated UPS communication loss.' }
        }
    }
    $snap.batteryChargePct = $batteryPct
    $snap.batteryRuntimeSeconds = $runtimeSec
    $snap.loadPct = $loadPct
    $snap.inputVoltage = $inputVoltage
    $snap.message = $message

    Write-UpsStatusJson $snap $cfg
    Write-Host "Published simulated UPS state $state to $StatusFile (no shutdown triggered)." -ForegroundColor Green
}

function Invoke-Status([string[]]$Tokens) {
    $jsonMode = $false
    foreach ($t in $Tokens) {
        if ($t -match '^(-Json|--json)$') { $jsonMode = $true }
        elseif ($t -match '^(-Help|--help|-h)$') { Show-Usage; return }
        else { Fail "Unknown status option: $t" }
    }

    Assert-UpsPathsSafe
    $cfg = Read-UpsConfig

    if ($jsonMode) {
        if (Test-Path -LiteralPath $StatusFile -PathType Leaf) {
            Write-Output ([System.IO.File]::ReadAllText($StatusFile, $Utf8NoBom).TrimEnd())
        } else {
            Write-Output '{"schemaVersion":1,"configured":false,"status":"UNCONFIGURED","message":"UPS monitoring is not configured."}'
        }
        return
    }

    $parsed = $null
    if (Test-Path -LiteralPath $StatusFile -PathType Leaf) {
        try { $parsed = [System.IO.File]::ReadAllText($StatusFile, $Utf8NoBom) | ConvertFrom-Json } catch { $parsed = $null }
    }
    $fileConfigured = ($null -ne $parsed -and $parsed.configured -is [bool] -and [bool]$parsed.configured)
    if (-not $cfg.enabled -and -not $fileConfigured) {
        Write-Host 'UPS monitoring: not configured'
        return
    }

    $st = if ($parsed -and $parsed.status) { [string]$parsed.status } else { 'UNKNOWN' }
    $drv = if ($parsed -and $parsed.driver) { [string]$parsed.driver } else { [string]$cfg.driver }
    $uname = if ($parsed -and $parsed.upsName) { [string]$parsed.upsName } elseif ($cfg.target) { [string]$cfg.target } else { 'auto' }
    $mdlSuffix = if ($parsed -and $parsed.model) { ", model=$($parsed.model)" } else { '' }
    $pct = if ($parsed -and $null -ne $parsed.batteryChargePct) { [string]$parsed.batteryChargePct } else { 'n/a' }
    $rt = if ($parsed -and $null -ne $parsed.batteryRuntimeSeconds) { [string]$parsed.batteryRuntimeSeconds } else { 'n/a' }
    $ld = if ($parsed -and $null -ne $parsed.loadPct) { [string]$parsed.loadPct } else { 'n/a' }
    $volt = if ($parsed -and $null -ne $parsed.inputVoltage) { [string]$parsed.inputVoltage } else { 'n/a' }

    Write-Host "UPS monitoring: $st (driver=$drv, ups=$uname$mdlSuffix)"
    Write-Host "  Battery: ${pct}% | Runtime: ${rt}s | Load: ${ld}% | Input: ${volt}V"
    Write-Host "  Policy:  autoShutdown=$($cfg.autoShutdown), minBattery=$($cfg.minBatteryPct)%, minRuntime=$($cfg.minRuntimeSeconds)s, powerOffHost=$($cfg.powerOffHost)"
    if ($parsed -and $parsed.updatedAt) { Write-Host "  Updated: $($parsed.updatedAt)" }
    if ($parsed -and $parsed.message) { Write-Host "  Message: $($parsed.message)" }
}

function Show-Usage {
    @'
OSCAR Native UPS Monitoring & Controlled Shutdown (Windows)

Usage:
  .\oscar.bat ups configure [-Driver auto|win32|nut|apcupsd] [-Target TARGET]
      [-MinBatteryPct 20] [-MinRuntimeSeconds 300]
      [-AutoShutdown true|false] [-PowerOffHost true|false]
  .\oscar.bat ups configure -Disable
  .\oscar.bat ups poll [-DryRun]
  .\oscar.bat ups shutdown [-DryRun] [-NoHostPowerOff] [-Reason TEXT]
  .\oscar.bat ups status [-Json]
  .\oscar.bat ups install-agent
  .\oscar.bat ups remove-agent
  .\oscar.bat ups simulate -State ONLINE|ON_BATTERY|LOW_BATTERY|SHUTTING_DOWN|COMMS_LOST|UNCONFIGURED
      [-BatteryPct N] [-RuntimeSeconds N] [-LoadPct N] [-InputVoltage N]
      [-Model TEXT] [-UpsName TEXT] [-ReplaceBattery] [-Overload] [-Message TEXT]
'@ | Write-Host
}

switch ($Subcommand.ToLowerInvariant()) {
    'configure'     { Invoke-Configure $RemainingArgs }
    'poll'          { Invoke-Poll $RemainingArgs }
    'shutdown'      { Invoke-ControlledShutdown $RemainingArgs }
    'status'        { Invoke-Status $RemainingArgs }
    'install-agent' { Invoke-InstallAgent }
    'remove-agent'  { Invoke-RemoveAgent }
    'agent-watch'   { Invoke-AgentWatch }
    'simulate'      { Invoke-Simulate $RemainingArgs }
    'help'          { Show-Usage }
    '--help'        { Show-Usage }
    '-h'            { Show-Usage }
    default         { Fail "Unknown ups subcommand: $Subcommand (run '.\oscar.bat ups help')" }
}
