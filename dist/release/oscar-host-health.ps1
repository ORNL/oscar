# OSCAR Read-Only Host Health Telemetry Collector (Windows)
#
# Collects best-effort host NVMe/SSD SMART reliability, USB backup status/wear,
# disk utilization, CPU thermal zone temperature, primary NIC link/error
# counters, and Windows Time (w32tm) clock synchronization, then atomically
# publishes a read-only JSON snapshot at .\host-health\status.json for the
# OSCAR container (/run/oscar-host-health/status.json).
#
# Security guarantees:
#   - Strictly PowerShell 5.1 compatible (Set-StrictMode -Version 2.0).
#   - Zero container daemon socket access and zero shell-wrapper piping.
#   - Refuses reparse points / symbolic links on output directory and target file.
#   - Publishes atomically via WriteThrough temp file + Win32 MoveFileEx.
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
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$HostHealthDir = Join-Path $ScriptRoot 'host-health'
$StatusFile = Join-Path $HostHealthDir 'status.json'
$ProgramDataRoot = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
$UsbBackupConfigFile = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG)) {
    $env:OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG
} else {
    Join-Path $ProgramDataRoot 'OSCAR\usb-backup.json'
}
$TaskName = 'OSCAR-Host-Health-Monitor'
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    $rtHelperItem = Get-Item -LiteralPath $RuntimeHelperPath -Force
    if (($rtHelperItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        Write-Error "ERROR: Refusing reparse-point runtime helper: $RuntimeHelperPath"
        exit 1
    }
    . $RuntimeHelperPath
}

function Fail([string]$Message) {
    Write-Error "ERROR: $Message"
    exit 1
}

function Test-Administrator {
    if ($env:OSCAR_HOST_HEALTH_ALLOW_NONROOT -eq '1') { return $true }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator {
    if (-not (Test-Administrator)) {
        Fail 'Run this command from an Administrator PowerShell window.'
    }
}

function Initialize-HostHealthNativeMethods {
    if ('OscarHostHealthNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarHostHealthNative {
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

function Assert-HostHealthPathsSafe {
    Assert-NoReparseComponents $ScriptRoot
    $dirItem = Get-Item -LiteralPath $HostHealthDir -Force -ErrorAction SilentlyContinue
    if ($dirItem) {
        if (-not $dirItem.PSIsContainer -or ($dirItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "Host health directory must be a real directory, not a reparse point: $HostHealthDir"
        }
    }
    $fileItem = Get-Item -LiteralPath $StatusFile -Force -ErrorAction SilentlyContinue
    if ($fileItem) {
        if ($fileItem.PSIsContainer -or ($fileItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "Host health status file must be a regular, non-reparse-point file: $StatusFile"
        }
    }
}

function Ensure-HostHealthDirectory {
    Assert-HostHealthPathsSafe
    if (-not (Test-Path -LiteralPath $HostHealthDir -PathType Container)) {
        New-Item -ItemType Directory -Path $HostHealthDir -Force | Out-Null
    }
    Assert-HostHealthPathsSafe
    if (Test-Administrator -and $env:OSCAR_HOST_HEALTH_ALLOW_NONROOT -ne '1') {
        $prev = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'SilentlyContinue'
            & net.exe localgroup docker-users *> $null
            if ($LASTEXITCODE -eq 0) {
                & icacls.exe $HostHealthDir /grant 'docker-users:(OI)(CI)RX' /Q *> $null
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
            Initialize-HostHealthNativeMethods
            $moveFlags = if ($existingNow) { [uint32]0x9 } else { [uint32]0x8 }
            if (-not [OscarHostHealthNative]::MoveFileEx($tmpPath, $DestinationPath, $moveFlags)) {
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

function Get-SafePropValue($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-EnvFileValue([string]$FilePath, [string]$Key, [string]$DefaultValue = '') {
    $item = Get-Item -LiteralPath $FilePath -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $DefaultValue
    }
    try {
        foreach ($line in [System.IO.File]::ReadAllLines($FilePath, $Utf8NoBom)) {
            if ($line -match ("^" + [regex]::Escape($Key) + "=(.*)$")) {
                return $Matches[1].Trim()
            }
        }
    } catch {}
    return $DefaultValue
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
        [int]$TimeoutMs = 5000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = ((@($Arguments | ForEach-Object { Format-WindowsArg ([string]$_) })) -join ' ')
    $psi.WorkingDirectory = $ScriptRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $false

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit($TimeoutMs)
        if (-not $exited) {
            try { $proc.Kill() } catch {}
            return [pscustomobject]@{ ExitCode = -1; TimedOut = $true; StdOut = ''; StdErr = 'Timed out' }
        }
        [void]$outTask.Wait(3000)
        [void]$errTask.Wait(3000)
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

# ---------------------------------------------------------------------------
# Telemetry collection helpers (all best-effort, non-blocking)
# ---------------------------------------------------------------------------
function Resolve-TargetDiskPath {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_HOST_HEALTH_DISK_PATH) -and (Test-Path -LiteralPath $env:OSCAR_HOST_HEALTH_DISK_PATH -PathType Container)) {
        return [System.IO.Path]::GetFullPath($env:OSCAR_HOST_HEALTH_DISK_PATH)
    }
    $archiveDir = Get-EnvFileValue (Join-Path $ScriptRoot '.env') 'OSCAR_ARCHIVE_DIR' ''
    if (-not [string]::IsNullOrWhiteSpace($archiveDir)) {
        $candidate = if ([System.IO.Path]::IsPathRooted($archiveDir)) { $archiveDir } else { Join-Path $ScriptRoot $archiveDir }
        if (Test-Path -LiteralPath $candidate -PathType Container) {
            return [System.IO.Path]::GetFullPath($candidate)
        }
    }
    return $ScriptRoot
}

function Get-DriveLetterFromPath([string]$TargetPath) {
    $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($TargetPath))
    if ($root -match '^([A-Za-z]):') {
        return $Matches[1].ToUpperInvariant()
    }
    return 'C'
}

function Get-HostHealthRuntimeInfo {
    if (Get-Command Get-OscarWindowsRuntime -ErrorAction SilentlyContinue) {
        try { return (Get-OscarWindowsRuntime) } catch {}
    }
    return [pscustomobject]@{
        SchemaVersion   = 1
        Runtime         = 'docker-desktop'
        WslDistro       = 'OSCAR-Linux'
        InstallDir      = ''
        OwnerSid        = ''
        ManifestPresent = $false
    }
}

function Read-SafeRegularJsonFile([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $null
    }
    if ($item.Length -le 0 -or $item.Length -gt 65536) { return $null }
    try {
        return (([System.IO.File]::ReadAllText($Path, $Utf8NoBom)) | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Collect-HostHealthSnapshot {
    $rtInfo = Get-HostHealthRuntimeInfo
    $containerRuntimeLabel = if ($rtInfo.Runtime -ceq 'wsl-native') { 'windows-wsl-native' } else { 'windows-docker-desktop' }

    $snapshot = [ordered]@{
        schemaVersion             = 1
        updatedAt                 = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        osFamily                  = $null
        ssdModel                  = $null
        nvmeWearPctUsed           = $null
        nvmeAvailableSparePct     = $null
        nvmeMediaErrors           = $null
        nvmeUnsafeShutdowns       = $null
        nvmeTempCMax              = $null
        nvmeProjectedEnduranceYrs = $null
        usbBackupWearPctUsed      = $null
        hoursSinceVerifiedBackup  = $null
        backupEnabled             = $false
        diskUsedPct               = $null
        diskUsedBytes             = $null
        diskTotalBytes            = $null
        cpuTempCMax               = $null
        cpuThermalThrottleCount   = $null
        nicLinkSpeedMbps          = $null
        nicRxTxErrors             = $null
        nicRxDropped              = $null
        nicCarrierChanges         = $null
        ntpOffsetMs               = $null
        ntpSynced                 = $false
        inodeUsedPct              = $null
        inodeUsedCount            = $null
        inodeTotalCount           = $null
        maxFlatDirEntries         = $null
        backupLastVerifiedAt      = $null
        backupVerifyPassed        = $null
        backupVerifyMessage       = $null
        containerRuntime               = $containerRuntimeLabel
        wslVhdxBytes                   = $null
        wslVhdxSparse                  = $null
        wslVhdxExt4UsedBytes           = $null
        wslVhdxSlackBytes              = $null
        wslGuestRebootRequired         = $null
        wslGuestPendingSecurityUpdates = $null
        wslGuestLastPatchedAt          = $null
        dockerBackendRssBytes          = $null
        vmmemWslBytes                  = $null
        hostWatchdogActive             = $false
        hostOsPrettyName               = $null
        hostArchitecture               = $null
        hostCpuModel                   = $null
        hostCpuCores                   = $null
        hostMemoryTotalBytes           = $null
        hostShmBytes                   = $null
        usbBackupMode                  = $null
        usbBackupTargetLabel           = $null
    }

    # 1. OS family & host hardware metadata (read-only WMI/CIM, zero secrets)
    try {
        $osInfo = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $caption = [string](Get-SafePropValue $osInfo 'Caption')
        if (-not [string]::IsNullOrWhiteSpace($caption)) {
            $snapshot.osFamily = ($caption.Trim() -replace '\s+', ' ')
            $snapshot.hostOsPrettyName = $snapshot.osFamily
        }
        $osArch = [string](Get-SafePropValue $osInfo 'OSArchitecture')
        if (-not [string]::IsNullOrWhiteSpace($osArch)) {
            $snapshot.hostArchitecture = ($osArch.Trim() -replace '\s+', ' ')
        }
    } catch {}
    if ($null -eq $snapshot.osFamily) {
        $snapshot.osFamily = [System.Environment]::OSVersion.VersionString
        $snapshot.hostOsPrettyName = $snapshot.osFamily
    }
    if ($null -eq $snapshot.hostArchitecture) {
        $snapshot.hostArchitecture = if ([Environment]::Is64BitOperatingSystem) { 'x86_64' } else { 'x86' }
    }
    try {
        $cpuInfo = Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $cpuInfo) {
            $cpuName = [string](Get-SafePropValue $cpuInfo 'Name')
            if (-not [string]::IsNullOrWhiteSpace($cpuName)) {
                $cleanCpu = ($cpuName.Trim() -replace '\s+', ' ')
                if ($cleanCpu.Length -gt 120) { $cleanCpu = $cleanCpu.Substring(0, 120) }
                $snapshot.hostCpuModel = $cleanCpu
            }
        }
    } catch {}
    try {
        $lp = [Environment]::ProcessorCount
        if ($lp -gt 0) { $snapshot.hostCpuCores = [int]$lp }
    } catch {}
    try {
        $csInfo = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $csInfo) {
            $totMem = Get-SafePropValue $csInfo 'TotalPhysicalMemory'
            if ($null -ne $totMem -and [int64]$totMem -gt 0) {
                $snapshot.hostMemoryTotalBytes = [int64]$totMem
            }
        }
    } catch {}

    # 2. Target disk usage (Get-Volume with DriveInfo fallback)
    $targetPath = Resolve-TargetDiskPath
    $driveLetter = Get-DriveLetterFromPath $targetPath
    try {
        $vol = Get-Volume -DriveLetter $driveLetter -ErrorAction Stop
        $volSize = Get-SafePropValue $vol 'Size'
        $volRem = Get-SafePropValue $vol 'SizeRemaining'
        if ($null -ne $volSize -and [int64]$volSize -gt 0 -and $null -ne $volRem) {
            $totalB = [int64]$volSize
            $usedB = [int64]([Math]::Max([int64]0, $totalB - [int64]$volRem))
            $snapshot.diskTotalBytes = $totalB
            $snapshot.diskUsedBytes = $usedB
            $snapshot.diskUsedPct = [Math]::Round(([double]$usedB / [double]$totalB) * 100.0, 1)
        }
    } catch {
        try {
            $di = New-Object System.IO.DriveInfo($driveLetter)
            if ($di.IsReady -and $di.TotalSize -gt 0) {
                $totalB = [int64]$di.TotalSize
                $usedB = [int64]([Math]::Max([int64]0, $totalB - [int64]$di.AvailableFreeSpace))
                $snapshot.diskTotalBytes = $totalB
                $snapshot.diskUsedBytes = $usedB
                $snapshot.diskUsedPct = [Math]::Round(([double]$usedB / [double]$totalB) * 100.0, 1)
            }
        } catch {}
    }

    # 3. Physical disk SMART / storage reliability counters
    $targetDiskNumber = $null
    try {
        $part = Get-Partition -DriveLetter $driveLetter -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $part) {
            $disk = Get-Disk -Partition $part -ErrorAction Stop | Select-Object -First 1
            if ($null -ne $disk) {
                $targetDiskNumber = [string](Get-SafePropValue $disk 'Number')
            }
        }
    } catch {}

    $allPhysical = @()
    try {
        $allPhysical = @(Get-PhysicalDisk -ErrorAction Stop)
        $phys = $null
        if (-not [string]::IsNullOrWhiteSpace($targetDiskNumber)) {
            $phys = $allPhysical | Where-Object { [string](Get-SafePropValue $_ 'DeviceId') -eq $targetDiskNumber } | Select-Object -First 1
        }
        if ($null -eq $phys) {
            $phys = $allPhysical | Where-Object { ([string](Get-SafePropValue $_ 'BusType') -eq 'NVMe') -or ([string](Get-SafePropValue $_ 'MediaType') -eq 'SSD') } | Select-Object -First 1
        }
        if ($null -eq $phys -and $allPhysical.Count -gt 0) {
            $phys = $allPhysical[0]
        }
        if ($null -ne $phys) {
            $mdl = [string](Get-SafePropValue $phys 'FriendlyName')
            if ([string]::IsNullOrWhiteSpace($mdl)) { $mdl = [string](Get-SafePropValue $phys 'Model') }
            if (-not [string]::IsNullOrWhiteSpace($mdl)) {
                $snapshot.ssdModel = ($mdl.Trim() -replace '\s+', ' ')
            }
            try {
                $rel = Get-StorageReliabilityCounter -PhysicalDisk $phys -ErrorAction Stop
                if ($null -ne $rel) {
                    $wear = Get-SafePropValue $rel 'Wear'
                    if ($null -ne $wear -and [double]$wear -ge 0 -and [double]$wear -le 100) {
                        $snapshot.nvmeWearPctUsed = [Math]::Round([double]$wear, 1)
                    }
                    $tMax = Get-SafePropValue $rel 'TemperatureMax'
                    $tCur = Get-SafePropValue $rel 'Temperature'
                    $bestT = $null
                    foreach ($cand in @($tCur, $tMax)) {
                        if ($null -ne $cand) {
                            $tv = [double]$cand
                            if ($tv -gt 0 -and $tv -le 150) {
                                if ($null -eq $bestT -or $tv -gt $bestT) { $bestT = $tv }
                            }
                        }
                    }
                    if ($null -ne $bestT) {
                        $snapshot.nvmeTempCMax = [Math]::Round($bestT, 1)
                    }
                    $readUnc = Get-SafePropValue $rel 'ReadErrorsUncorrected'
                    $writeUnc = Get-SafePropValue $rel 'WriteErrorsUncorrected'
                    if ($null -ne $readUnc -or $null -ne $writeUnc) {
                        $rVal = if ($null -ne $readUnc) { [int64]$readUnc } else { [int64]0 }
                        $wVal = if ($null -ne $writeUnc) { [int64]$writeUnc } else { [int64]0 }
                        $snapshot.nvmeMediaErrors = [int64]($rVal + $wVal)
                    }
                    $poh = Get-SafePropValue $rel 'PowerOnHours'
                    if ($null -ne $snapshot.nvmeWearPctUsed) {
                        if ($snapshot.nvmeWearPctUsed -ge 100.0) {
                            $snapshot.nvmeProjectedEnduranceYrs = 0.0
                        } elseif ($snapshot.nvmeWearPctUsed -gt 0.0 -and $null -ne $poh -and [double]$poh -gt 0.0) {
                            $yrs = ((100.0 - $snapshot.nvmeWearPctUsed) / $snapshot.nvmeWearPctUsed) * ([double]$poh / 8760.0)
                            $snapshot.nvmeProjectedEnduranceYrs = [Math]::Round([Math]::Min($yrs, 99.9), 1)
                        }
                    }
                }
            } catch {}
        }
    } catch {}

    # 4. USB backup verified age & wear
    $singleBackupMode = Get-EnvFileValue (Join-Path $ScriptRoot '.env') 'OSCAR_BACKUP_MODE' 'disabled'
    if ($singleBackupMode -ceq 'single') {
        $snapshot.backupEnabled = $true
        $snapshot.usbBackupMode = 'single'
    }
    $usbCfgItem = Get-Item -LiteralPath $UsbBackupConfigFile -Force -ErrorAction SilentlyContinue
    if ($usbCfgItem -and -not $usbCfgItem.PSIsContainer -and ($usbCfgItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
        try {
            $usbCfg = ([System.IO.File]::ReadAllText($UsbBackupConfigFile, $Utf8NoBom)) | ConvertFrom-Json
            if ($null -ne $usbCfg) {
                $usbMode = ([string](Get-SafePropValue $usbCfg 'mode')).Trim().ToLowerInvariant()
                if ($usbMode -in @('continual', 'occasional')) {
                    $snapshot.backupEnabled = $true
                    $snapshot.usbBackupMode = $usbMode
                }
                $usbLabel = [string](Get-SafePropValue $usbCfg 'volumeLabel')
                if (-not [string]::IsNullOrWhiteSpace($usbLabel)) {
                    $snapshot.usbBackupTargetLabel = $usbLabel.Trim()
                }
                $snapTsStr = $null
                $usbTarget = [string](Get-SafePropValue $usbCfg 'targetPath')
                if ([string]::IsNullOrWhiteSpace($snapshot.usbBackupTargetLabel) -and -not [string]::IsNullOrWhiteSpace($usbTarget)) {
                    $snapshot.usbBackupTargetLabel = (Split-Path -Leaf ($usbTarget.TrimEnd('\', '/')))
                }
                if (-not [string]::IsNullOrWhiteSpace($usbTarget)) {
                    $backupRoot = Join-Path $usbTarget 'OSCAR-Backup'
                    $backupRootItem = Get-Item -LiteralPath $backupRoot -Force -ErrorAction SilentlyContinue
                    if ($backupRootItem -and $backupRootItem.PSIsContainer -and ($backupRootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $latestPath = Join-Path $backupRoot 'LATEST'
                        $snapId = Get-EnvFileValue $latestPath 'snapshot_id' ''
                        if (-not [string]::IsNullOrWhiteSpace($snapId) -and $snapId -cmatch '^[A-Za-z0-9._-]+$' -and -not $snapId.Contains('..')) {
                            $epochPath = Join-Path $backupRoot ("snapshots\$snapId\epoch.json")
                            $epochItem = Get-Item -LiteralPath $epochPath -Force -ErrorAction SilentlyContinue
                            if ($epochItem -and -not $epochItem.PSIsContainer -and ($epochItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                                $ep = ([System.IO.File]::ReadAllText($epochPath, $Utf8NoBom)) | ConvertFrom-Json
                                foreach ($tsKey in @('verifiedAt', 'createdAt', 'completedAt', 'updatedAt')) {
                                    $v = Get-SafePropValue $ep $tsKey
                                    if ($null -ne $v -and -not [string]::IsNullOrWhiteSpace([string]$v)) {
                                        $snapTsStr = ([string]$v).Trim()
                                        break
                                    }
                                }
                            }
                        }
                    }
                }
                if ([string]::IsNullOrWhiteSpace($snapTsStr)) {
                    $cachePath = Join-Path (Split-Path -Parent $UsbBackupConfigFile) 'usb-backup-last-snapshot.json'
                    $cacheItem = Get-Item -LiteralPath $cachePath -Force -ErrorAction SilentlyContinue
                    if ($cacheItem -and -not $cacheItem.PSIsContainer -and ($cacheItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $epCache = ([System.IO.File]::ReadAllText($cachePath, $Utf8NoBom)) | ConvertFrom-Json
                        foreach ($tsKey in @('verifiedAt', 'createdAt', 'completedAt', 'updatedAt')) {
                            $v = Get-SafePropValue $epCache $tsKey
                            if ($null -ne $v -and -not [string]::IsNullOrWhiteSpace([string]$v)) {
                                $snapTsStr = ([string]$v).Trim()
                                break
                            }
                        }
                    }
                }
                if (-not [string]::IsNullOrWhiteSpace($snapTsStr)) {
                    $parsedTs = [DateTimeOffset]::MinValue
                    if ([DateTimeOffset]::TryParse($snapTsStr, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsedTs)) {
                        $ageHrs = ([DateTimeOffset]::UtcNow - $parsedTs.ToUniversalTime()).TotalHours
                        if ($ageHrs -lt 0.0) { $ageHrs = 0.0 }
                        $snapshot.hoursSinceVerifiedBackup = [Math]::Round($ageHrs, 2)
                    }
                }
                $usbDiskNum = Get-SafePropValue $usbCfg 'diskNumber'
                if ($null -ne $usbDiskNum -and [int]$usbDiskNum -ge 0 -and $allPhysical.Count -gt 0) {
                    try {
                        $usbPhys = $allPhysical | Where-Object { [string](Get-SafePropValue $_ 'DeviceId') -eq [string]$usbDiskNum } | Select-Object -First 1
                        if ($null -ne $usbPhys) {
                            $usbRel = Get-StorageReliabilityCounter -PhysicalDisk $usbPhys -ErrorAction Stop
                            $usbWear = Get-SafePropValue $usbRel 'Wear'
                            if ($null -ne $usbWear -and [double]$usbWear -ge 0 -and [double]$usbWear -le 100) {
                                $snapshot.usbBackupWearPctUsed = [Math]::Round([double]$usbWear, 1)
                            }
                        }
                    } catch {}
                }
                # Closed-loop post-backup verification receipt (last-verify.json)
                $verifyDoc = $null
                if (-not [string]::IsNullOrWhiteSpace($usbTarget)) {
                    $verifyDoc = Read-SafeRegularJsonFile (Join-Path $usbTarget 'OSCAR-Backup\last-verify.json')
                }
                if ($null -eq $verifyDoc) {
                    $verifyDoc = Read-SafeRegularJsonFile (Join-Path (Split-Path -Parent $UsbBackupConfigFile) 'usb-backup-last-verify.json')
                }
                if ($null -ne $verifyDoc) {
                    $vAt = Get-SafePropValue $verifyDoc 'verifiedAt'
                    if ($null -ne $vAt -and -not [string]::IsNullOrWhiteSpace([string]$vAt)) {
                        $snapshot.backupLastVerifiedAt = ([string]$vAt).Trim()
                    }
                    $vPass = Get-SafePropValue $verifyDoc 'passed'
                    if ($null -ne $vPass) {
                        $snapshot.backupVerifyPassed = [bool]$vPass
                    }
                    $vMsg = Get-SafePropValue $verifyDoc 'message'
                    if ($null -ne $vMsg -and -not [string]::IsNullOrWhiteSpace([string]$vMsg)) {
                        $trimmedMsg = ([string]$vMsg).Trim()
                        if ($trimmedMsg.Length -gt 256) { $trimmedMsg = $trimmedMsg.Substring(0, 256) }
                        $snapshot.backupVerifyMessage = $trimmedMsg
                    }
                }
            }
        } catch {}
    }

    # 5. CPU thermal zone temperature (best-effort ACPI WMI)
    try {
        $zones = @(Get-CimInstance -Namespace 'root/WMI' -ClassName 'MSAcpi_ThermalZoneTemperature' -ErrorAction Stop)
        $maxCpuC = $null
        foreach ($z in $zones) {
            $rawT = Get-SafePropValue $z 'CurrentTemperature'
            if ($null -ne $rawT) {
                $c = ([double]$rawT / 10.0) - 273.15
                if ($c -ge -40.0 -and $c -le 150.0) {
                    if ($null -eq $maxCpuC -or $c -gt $maxCpuC) { $maxCpuC = $c }
                }
            }
        }
        if ($null -ne $maxCpuC) {
            $snapshot.cpuTempCMax = [Math]::Round($maxCpuC, 1)
        }
    } catch {}

    # 6. Primary NIC link speed & packet counters
    try {
        $adapter = $null
        try {
            $defaultRoute = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
                Sort-Object -Property @{ Expression = { [int]$_.RouteMetric + [int]$_.InterfaceMetric } } |
                Select-Object -First 1
            if ($null -ne $defaultRoute) {
                $adapter = Get-NetAdapter -InterfaceIndex $defaultRoute.InterfaceIndex -ErrorAction SilentlyContinue | Select-Object -First 1
            }
        } catch {}
        if ($null -eq $adapter) {
            $adapter = Get-NetAdapter -ErrorAction Stop |
                Where-Object { $_.Status -eq 'Up' -and $_.Name -notmatch 'Loopback|vEthernet|WSL|Tailscale' } |
                Select-Object -First 1
        }
        if ($null -ne $adapter) {
            $spd = Get-SafePropValue $adapter 'Speed'
            if ($null -ne $spd -and [double]$spd -gt 0) {
                $mbps = [int64][Math]::Round([double]$spd / 1000000.0)
                if ($mbps -gt 0) { $snapshot.nicLinkSpeedMbps = $mbps }
            }
            try {
                $stats = Get-NetAdapterStatistics -Name $adapter.Name -ErrorAction Stop
                if ($null -ne $stats) {
                    $rxErr = Get-SafePropValue $stats 'ReceivedPacketErrors'
                    $txErr = Get-SafePropValue $stats 'OutboundPacketErrors'
                    if ($null -ne $rxErr -or $null -ne $txErr) {
                        $rE = if ($null -ne $rxErr) { [int64]$rxErr } else { [int64]0 }
                        $tE = if ($null -ne $txErr) { [int64]$txErr } else { [int64]0 }
                        $snapshot.nicRxTxErrors = [int64]($rE + $tE)
                    }
                    $rxDrop = Get-SafePropValue $stats 'ReceivedDiscardedPackets'
                    if ($null -ne $rxDrop) {
                        $snapshot.nicRxDropped = [int64]$rxDrop
                    }
                }
            } catch {}
        }
    } catch {}

    # 7. NTP clock offset & sync status via direct w32tm.exe execution
    try {
        $w32tmExe = Join-Path $env:SystemRoot 'System32\w32tm.exe'
        if (-not (Test-Path -LiteralPath $w32tmExe -PathType Leaf)) { $w32tmExe = 'w32tm.exe' }
        $res = Invoke-ProcessWithTimeout -FileName $w32tmExe -Arguments @('/query', '/status') -TimeoutMs 5000
        if (-not $res.TimedOut -and $res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($res.StdOut)) {
            $stratum = $null
            $source = ''
            foreach ($line in ($res.StdOut -split '\r?\n')) {
                if ($line -match '^\s*Phase Offset\s*:\s*([+-]?[0-9]+(?:\.[0-9]+)?)s\s*$') {
                    $sec = 0.0
                    if ([double]::TryParse($Matches[1], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$sec)) {
                        $snapshot.ntpOffsetMs = [Math]::Round([Math]::Abs($sec) * 1000.0, 2)
                    }
                } elseif ($line -match '^\s*Stratum\s*:\s*([0-9]+)') {
                    $sVal = 0
                    if ([int]::TryParse($Matches[1], [ref]$sVal)) { $stratum = $sVal }
                } elseif ($line -match '^\s*Source\s*:\s*(.+)$') {
                    $source = $Matches[1].Trim()
                }
            }
            if ($null -ne $stratum -and $stratum -ge 1 -and $stratum -le 15 -and
                -not [string]::IsNullOrWhiteSpace($source) -and
                $source -notmatch 'Local CMOS Clock|Free-running System Clock|Unspecified') {
                $snapshot.ntpSynced = $true
            }
        }
    } catch {}

    # 8. WSL 2 inode and ext4 block utilization (only when active WSL distro is already running; never cold-starts WSL)
    try {
        if (Get-Command Get-OscarWslInodeStats -ErrorAction SilentlyContinue) {
            $inodeStats = Get-OscarWslInodeStats
            if ($null -ne $inodeStats) {
                $snapshot.inodeUsedPct = $inodeStats.UsedPct
                $snapshot.inodeUsedCount = $inodeStats.UsedCount
                $snapshot.inodeTotalCount = $inodeStats.TotalCount
                if ($null -ne $inodeStats.PSObject.Properties['Ext4UsedBytes'] -and $null -ne $inodeStats.Ext4UsedBytes) {
                    $snapshot.wslVhdxExt4UsedBytes = [int64]$inodeStats.Ext4UsedBytes
                }
                if ($null -ne $inodeStats.PSObject.Properties['GuestRebootRequired'] -and $null -ne $inodeStats.GuestRebootRequired) {
                    $snapshot.wslGuestRebootRequired = [bool]$inodeStats.GuestRebootRequired
                }
                if ($null -ne $inodeStats.PSObject.Properties['GuestPendingSecurityUpdates'] -and $null -ne $inodeStats.GuestPendingSecurityUpdates) {
                    $snapshot.wslGuestPendingSecurityUpdates = [int]$inodeStats.GuestPendingSecurityUpdates
                }
                if ($null -ne $inodeStats.PSObject.Properties['GuestLastPatchedAt'] -and -not [string]::IsNullOrWhiteSpace([string]$inodeStats.GuestLastPatchedAt)) {
                    $snapshot.wslGuestLastPatchedAt = ([string]$inodeStats.GuestLastPatchedAt).Trim()
                }
            }
        }
    } catch {}

    # 9. Active WSL VHDX physical size, real NTFS sparse flag & reclaimable slack
    try {
        if (Get-Command Get-OscarActiveVhdxInfo -ErrorAction SilentlyContinue) {
            $vhdxInfo = Get-OscarActiveVhdxInfo
            if ($null -ne $vhdxInfo -and $vhdxInfo.Found) {
                $snapshot.wslVhdxBytes = $vhdxInfo.Bytes
                $snapshot.wslVhdxSparse = $vhdxInfo.Sparse
            }
        } elseif (-not [string]::IsNullOrWhiteSpace($env:OSCAR_WSL_VHDX_PATH) -and (Test-Path -LiteralPath $env:OSCAR_WSL_VHDX_PATH -PathType Leaf)) {
            $vItem = Get-Item -LiteralPath $env:OSCAR_WSL_VHDX_PATH -Force -ErrorAction SilentlyContinue
            if ($vItem -and (-not $vItem.PSIsContainer) -and (($vItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                $snapshot.wslVhdxBytes = if (Get-Command Get-OscarFilePhysicalBytes -ErrorAction SilentlyContinue) {
                    Get-OscarFilePhysicalBytes $vItem.FullName ([int64]$vItem.Length)
                } else {
                    [int64]$vItem.Length
                }
                $fsutilExe = Join-Path $env:SystemRoot 'System32\fsutil.exe'
                if (-not (Test-Path -LiteralPath $fsutilExe -PathType Leaf)) { $fsutilExe = 'fsutil.exe' }
                $fsRes = Invoke-ProcessWithTimeout -FileName $fsutilExe -Arguments @('sparse', 'queryflag', $vItem.FullName) -TimeoutMs 5000
                if (-not $fsRes.TimedOut -and $fsRes.ExitCode -eq 0) {
                    if ($fsRes.StdOut -match 'NOT\s+set\s+as\s+sparse') { $snapshot.wslVhdxSparse = $false }
                    elseif ($fsRes.StdOut -match 'is\s+set\s+as\s+sparse') { $snapshot.wslVhdxSparse = $true }
                }
            }
        }
        if ($null -ne $snapshot.wslVhdxBytes -and $null -ne $snapshot.wslVhdxExt4UsedBytes) {
            $snapshot.wslVhdxSlackBytes = [Math]::Max([int64]0, [int64]$snapshot.wslVhdxBytes - [int64]$snapshot.wslVhdxExt4UsedBytes)
        }
    } catch {}

    # 10. Windows container runtime memory footprint (vmmemWSL + com.docker.backend)
    try {
        $vmmemProcs = @(Get-Process -Name 'vmmemWSL', 'vmmem' -ErrorAction SilentlyContinue)
        if ($vmmemProcs.Count -gt 0) {
            $vmmemSum = [int64]0
            foreach ($vp in $vmmemProcs) {
                $ws = Get-SafePropValue $vp 'WorkingSet64'
                if ($null -ne $ws -and [int64]$ws -gt 0) { $vmmemSum += [int64]$ws }
            }
            if ($vmmemSum -gt 0) { $snapshot.vmmemWslBytes = $vmmemSum }
        }
    } catch {}
    # Carry forward recent (<60 min) WSL ext4/inode telemetry if wsl.exe timed out
    # transiently while vmmemWSL is confirmed running, preventing null slack flickers.
    if ($null -eq $snapshot.wslVhdxExt4UsedBytes -and
        $null -ne $snapshot.vmmemWslBytes -and [int64]$snapshot.vmmemWslBytes -gt 0 -and
        (Test-Path -LiteralPath $StatusFile -PathType Leaf)) {
        try {
            $prevItem = Get-Item -LiteralPath $StatusFile -Force -ErrorAction Stop
            if ((-not $prevItem.PSIsContainer) -and (($prevItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                $prevSnap = ([System.IO.File]::ReadAllText($StatusFile, $Utf8NoBom)) | ConvertFrom-Json
                $prevTsRaw = [string](Get-SafePropValue $prevSnap 'updatedAt')
                $prevDto = [DateTimeOffset]::MinValue
                if (-not [string]::IsNullOrWhiteSpace($prevTsRaw) -and
                    [DateTimeOffset]::TryParse($prevTsRaw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$prevDto) -and
                    ([DateTimeOffset]::UtcNow - $prevDto.ToUniversalTime()).TotalMinutes -ge -5 -and
                    ([DateTimeOffset]::UtcNow - $prevDto.ToUniversalTime()).TotalMinutes -le 60) {
                    $prevExt4 = Get-SafePropValue $prevSnap 'wslVhdxExt4UsedBytes'
                    if ($null -ne $prevExt4 -and [int64]$prevExt4 -gt 0) {
                        $snapshot.wslVhdxExt4UsedBytes = [int64]$prevExt4
                        if ($null -ne $snapshot.wslVhdxBytes) {
                            $snapshot.wslVhdxSlackBytes = [Math]::Max([int64]0, [int64]$snapshot.wslVhdxBytes - [int64]$snapshot.wslVhdxExt4UsedBytes)
                        }
                    }
                    if ($null -eq $snapshot.inodeUsedPct) {
                        $prevInodePct = Get-SafePropValue $prevSnap 'inodeUsedPct'
                        if ($null -ne $prevInodePct) { $snapshot.inodeUsedPct = $prevInodePct }
                    }
                    if ($null -eq $snapshot.inodeUsedCount) {
                        $prevInodeUsed = Get-SafePropValue $prevSnap 'inodeUsedCount'
                        if ($null -ne $prevInodeUsed) { $snapshot.inodeUsedCount = [int64]$prevInodeUsed }
                    }
                    if ($null -eq $snapshot.inodeTotalCount) {
                        $prevInodeTot = Get-SafePropValue $prevSnap 'inodeTotalCount'
                        if ($null -ne $prevInodeTot) { $snapshot.inodeTotalCount = [int64]$prevInodeTot }
                    }
                }
            }
        } catch {}
    }
    if ($rtInfo.Runtime -cne 'wsl-native') {
        try {
            $backendProcs = @(Get-Process -Name 'com.docker.backend' -ErrorAction SilentlyContinue)
            if ($backendProcs.Count -gt 0) {
                $backendSum = [int64]0
                foreach ($bp in $backendProcs) {
                    $ws = Get-SafePropValue $bp 'WorkingSet64'
                    if ($null -ne $ws -and [int64]$ws -gt 0) { $backendSum += [int64]$ws }
                }
                if ($backendSum -gt 0) { $snapshot.dockerBackendRssBytes = $backendSum }
            }
        } catch {}
    }

    # 11. Host crash auto-reboot watchdog (CrashControl\AutoReboot == 1)
    try {
        $ccKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl'
        if (Test-Path -LiteralPath $ccKey) {
            $ccProps = Get-ItemProperty -LiteralPath $ccKey -ErrorAction SilentlyContinue
            $arVal = Get-SafePropValue $ccProps 'AutoReboot'
            if ($null -ne $arVal -and [int]$arVal -eq 1) {
                $snapshot.hostWatchdogActive = $true
            }
        }
    } catch {}

    return $snapshot
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------
function Show-Usage {
    @'
OSCAR Read-Only Host Health Telemetry Agent (Windows)

Usage:
  .\oscar.bat host-health snapshot [-Json] [-Quiet]
      Collect host disk/SMART, USB backup, thermal, NIC, and NTP metrics
      and publish atomically to .\host-health\status.json.

  .\oscar.bat host-health status [-Json]
      Display the latest host health telemetry snapshot.

  .\oscar.bat host-health install
      Install the 5-minute SYSTEM Scheduled Task (OSCAR-Host-Health-Monitor)
      and publish an immediate snapshot.

  .\oscar.bat host-health uninstall [-PurgeSnapshot]
  .\oscar.bat host-health remove [-PurgeSnapshot]
      Remove the OSCAR-Host-Health-Monitor Scheduled Task (and optionally
      delete .\host-health\status.json).
'@ | Write-Host
}

function Invoke-Snapshot([string[]]$Tokens = @()) {
    $printJson = $false
    $quiet = $false
    foreach ($tok in @($Tokens)) {
        if ([string]::IsNullOrEmpty($tok)) { continue }
        if ($tok -match '^(-Json|--json)$') { $printJson = $true; continue }
        if ($tok -match '^(-Quiet|--quiet)$') { $quiet = $true; continue }
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        Fail "Unknown snapshot option: $tok"
    }

    Ensure-HostHealthDirectory
    $snapshot = Collect-HostHealthSnapshot
    $json = ($snapshot | ConvertTo-Json -Depth 4) + "`n"
    Write-AtomicUtf8File $StatusFile $json

    if ($printJson) {
        Write-Output $json.TrimEnd("`r", "`n")
    } elseif (-not $quiet) {
        $diskDisp = if ($null -ne $snapshot.diskUsedPct) { "$($snapshot.diskUsedPct)%" } else { 'n/a' }
        Write-Host "Host health snapshot written to $StatusFile (os=$($snapshot.osFamily), diskUsed=$diskDisp, ntpSynced=$($snapshot.ntpSynced))"
    }
}

function Invoke-Status([string[]]$Tokens = @()) {
    $printJson = $false
    foreach ($tok in @($Tokens)) {
        if ([string]::IsNullOrEmpty($tok)) { continue }
        if ($tok -match '^(-Json|--json)$') { $printJson = $true; continue }
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        Fail "Unknown status option: $tok"
    }

    Assert-HostHealthPathsSafe
    if (-not (Test-Path -LiteralPath $StatusFile -PathType Leaf)) {
        if ($printJson) {
            $missing = [ordered]@{ schemaVersion = 1; available = $false; statusFile = $StatusFile }
            Write-Output ($missing | ConvertTo-Json -Compress)
        } else {
            Write-Host "Host health telemetry: no snapshot found at $StatusFile (run '.\oscar.bat host-health snapshot')."
        }
        return
    }

    $raw = [System.IO.File]::ReadAllText($StatusFile, $Utf8NoBom)
    if ($printJson) {
        Write-Output $raw.TrimEnd("`r", "`n")
        return
    }

    $d = $raw | ConvertFrom-Json
    function FmtVal($Val, [string]$Suffix = '') {
        if ($null -eq $Val) { return 'n/a' }
        return "$Val$Suffix"
    }
    Write-Host 'OSCAR Host Health Telemetry Snapshot'
    Write-Host '===================================='
    Write-Host "Snapshot File:      $StatusFile"
    Write-Host "Updated (UTC):      $(FmtVal (Get-SafePropValue $d 'updatedAt'))"
    Write-Host "OS Family:          $(FmtVal (Get-SafePropValue $d 'osFamily'))"
    Write-Host "SSD / NVMe Model:   $(FmtVal (Get-SafePropValue $d 'ssdModel'))"
    Write-Host "NVMe Wear / Spare:  $(FmtVal (Get-SafePropValue $d 'nvmeWearPctUsed') '%') used / $(FmtVal (Get-SafePropValue $d 'nvmeAvailableSparePct') '%') spare"
    Write-Host "NVMe Errors/Temp:   mediaErrors=$(FmtVal (Get-SafePropValue $d 'nvmeMediaErrors')), unsafeShutdowns=$(FmtVal (Get-SafePropValue $d 'nvmeUnsafeShutdowns')), maxTemp=$(FmtVal (Get-SafePropValue $d 'nvmeTempCMax') ' C'), endurance=$(FmtVal (Get-SafePropValue $d 'nvmeProjectedEnduranceYrs') ' yrs')"
    Write-Host "Backup Status:      enabled=$(Get-SafePropValue $d 'backupEnabled'), verifiedAge=$(FmtVal (Get-SafePropValue $d 'hoursSinceVerifiedBackup') ' h'), usbWear=$(FmtVal (Get-SafePropValue $d 'usbBackupWearPctUsed') '%')"
    Write-Host "Disk Usage:         $(FmtVal (Get-SafePropValue $d 'diskUsedPct') '%') ($(FmtVal (Get-SafePropValue $d 'diskUsedBytes')) / $(FmtVal (Get-SafePropValue $d 'diskTotalBytes')) bytes)"
    Write-Host "CPU Thermal:        maxTemp=$(FmtVal (Get-SafePropValue $d 'cpuTempCMax') ' C'), throttleCount=$(FmtVal (Get-SafePropValue $d 'cpuThermalThrottleCount'))"
    Write-Host "Primary NIC:        speed=$(FmtVal (Get-SafePropValue $d 'nicLinkSpeedMbps') ' Mbps'), rxTxErrors=$(FmtVal (Get-SafePropValue $d 'nicRxTxErrors')), rxDropped=$(FmtVal (Get-SafePropValue $d 'nicRxDropped')), carrierChanges=$(FmtVal (Get-SafePropValue $d 'nicCarrierChanges'))"
    Write-Host "NTP Sync:           synced=$(Get-SafePropValue $d 'ntpSynced'), offset=$(FmtVal (Get-SafePropValue $d 'ntpOffsetMs') ' ms')"
    Write-Host "Container Runtime:  $(FmtVal (Get-SafePropValue $d 'containerRuntime'))"
    Write-Host "WSL VHDX:           bytes=$(FmtVal (Get-SafePropValue $d 'wslVhdxBytes')), ext4Used=$(FmtVal (Get-SafePropValue $d 'wslVhdxExt4UsedBytes')), slack=$(FmtVal (Get-SafePropValue $d 'wslVhdxSlackBytes')), sparse=$(FmtVal (Get-SafePropValue $d 'wslVhdxSparse'))"
    Write-Host "WSL Guest Maint:    rebootRequired=$(FmtVal (Get-SafePropValue $d 'wslGuestRebootRequired')), pendingSecurityUpdates=$(FmtVal (Get-SafePropValue $d 'wslGuestPendingSecurityUpdates')), lastPatchedAt=$(FmtVal (Get-SafePropValue $d 'wslGuestLastPatchedAt'))"
    Write-Host "Runtime RAM:        vmmemWSL=$(FmtVal (Get-SafePropValue $d 'vmmemWslBytes')) bytes, dockerBackend=$(FmtVal (Get-SafePropValue $d 'dockerBackendRssBytes')) bytes"
    Write-Host "WSL Inodes:         usedPct=$(FmtVal (Get-SafePropValue $d 'inodeUsedPct') '%') ($(FmtVal (Get-SafePropValue $d 'inodeUsedCount')) / $(FmtVal (Get-SafePropValue $d 'inodeTotalCount')))"
    Write-Host "Backup Verify:      passed=$(FmtVal (Get-SafePropValue $d 'backupVerifyPassed')), at=$(FmtVal (Get-SafePropValue $d 'backupLastVerifiedAt')), msg=$(FmtVal (Get-SafePropValue $d 'backupVerifyMessage'))"
    Write-Host "Host Watchdog:      autoReboot=$(Get-SafePropValue $d 'hostWatchdogActive')"
}

function Invoke-Install([string[]]$Tokens = @()) {
    $quiet = $false
    foreach ($tok in @($Tokens)) {
        if ([string]::IsNullOrEmpty($tok)) { continue }
        if ($tok -match '^(-Quiet|--quiet)$') { $quiet = $true; continue }
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        Fail "Unknown install option: $tok"
    }

    Assert-Administrator
    Ensure-HostHealthDirectory

    if ($env:OSCAR_HOST_HEALTH_SKIP_TASK -ne '1') {
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $selfScript = Join-Path $ScriptRoot 'oscar-host-health.ps1'
        $action = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$selfScript`" snapshot -Quiet" -WorkingDirectory $ScriptRoot
        $triggerBoot = New-ScheduledTaskTrigger -AtStartup
        $triggerPeriodic = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -Priority 7
        $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($triggerBoot, $triggerPeriodic) -Settings $settings -Principal $principal -Force | Out-Null
        if (-not $quiet) {
            Write-Host "Installed Scheduled Task '$TaskName' (5-minute host health snapshot)." -ForegroundColor Green
        }
    }

    if ($quiet) {
        try { Invoke-Snapshot @('-Quiet') | Out-Null } catch {}
    } else {
        Invoke-Snapshot @()
    }
}

function Invoke-Uninstall([string[]]$Tokens = @()) {
    $quiet = $false
    $purgeSnapshot = $false
    foreach ($tok in @($Tokens)) {
        if ([string]::IsNullOrEmpty($tok)) { continue }
        if ($tok -match '^(-Quiet|--quiet)$') { $quiet = $true; continue }
        if ($tok -match '^(-PurgeSnapshot|--purge-snapshot|-RemoveSnapshot|--remove-snapshot)$') { $purgeSnapshot = $true; continue }
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        Fail "Unknown uninstall option: $tok"
    }

    if (-not $quiet) { Assert-Administrator }
    if ($env:OSCAR_HOST_HEALTH_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
    }

    if ($purgeSnapshot) {
        Assert-HostHealthPathsSafe
        if (Test-Path -LiteralPath $StatusFile -PathType Leaf) {
            Remove-Item -LiteralPath $StatusFile -Force
        }
    }

    if (-not $quiet) {
        Write-Host "Removed OSCAR host health Scheduled Task '$TaskName'." -ForegroundColor Green
    }
}

$normalized = if ($null -ne $Subcommand) { $Subcommand.Trim().ToLowerInvariant() } else { 'status' }
switch ($normalized) {
    'snapshot'      { Invoke-Snapshot $RemainingArgs }
    'status'        { Invoke-Status $RemainingArgs }
    'install'       { Invoke-Install $RemainingArgs }
    'install-agent' { Invoke-Install $RemainingArgs }
    'uninstall'     { Invoke-Uninstall $RemainingArgs }
    'remove'        { Invoke-Uninstall $RemainingArgs }
    'remove-agent'  { Invoke-Uninstall $RemainingArgs }
    'help'          { Show-Usage }
    '-help'         { Show-Usage }
    '--help'        { Show-Usage }
    '-h'            { Show-Usage }
    default         { Fail "Unknown host-health subcommand: $Subcommand (expected: snapshot, status, install, uninstall, remove, help)" }
}
