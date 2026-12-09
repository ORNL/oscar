[CmdletBinding()]
param(
    [ValidateSet('plan', 'provision', 'migrate', 'patch', 'reclaim-docker-desktop', 'rollback', 'status', 'help')]
    [string]$Mode = 'status',
    [string]$WslDistro = 'OSCAR-Linux',
    [string]$InstallDir = '',
    [string]$RootfsTarPath = '',
    [string]$RootfsSha256 = '',
    [string]$DockerDebDir = '',
    [string]$Confirm = '',
    [switch]$IncludeDocker,
    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    . $RuntimeHelperPath
}

$ProgramDataOscarDir = [System.IO.Path]::Combine($(if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }), 'OSCAR')
$MigrationStatePath = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_WSL_MIGRATION_STATE_PATH)) {
    [IO.Path]::GetFullPath($env:OSCAR_WSL_MIGRATION_STATE_PATH)
} else {
    Join-Path $ProgramDataOscarDir 'wsl-migration-state.json'
}
$DefaultUbuntuRootfsFileName = 'ubuntu-noble-wsl-amd64-24.04lts.rootfs.tar.gz'
$DefaultUbuntuRootfsUrl = "https://cloud-images.ubuntu.com/wsl/releases/24.04/current/$DefaultUbuntuRootfsFileName"
$DefaultUbuntuRootfsSha256Url = 'https://cloud-images.ubuntu.com/wsl/releases/24.04/current/SHA256SUMS'
$DockerAptGpgFingerprint = '9DC858229FC7DD38854AE2D88D81803C0EBFCD88'

function Show-MigrateWslHelp {
    @'
OSCAR Windows 11 Headless WSL 2 Runtime Manager (OSCAR-Linux)

Usage:
  .\oscar-migrate-wsl.ps1 -Mode plan [-WslDistro OSCAR-Linux] [-InstallDir PATH] [-Json]
  .\oscar-migrate-wsl.ps1 -Mode provision [-WslDistro OSCAR-Linux] [-InstallDir PATH] [-RootfsTarPath FILE] [-RootfsSha256 HEX64] [-DockerDebDir DIR]
  .\oscar-migrate-wsl.ps1 -Mode migrate [-WslDistro OSCAR-Linux] [-InstallDir PATH] [-RootfsTarPath FILE] [-RootfsSha256 HEX64] [-DockerDebDir DIR]
  .\oscar-migrate-wsl.ps1 -Mode patch [-WslDistro OSCAR-Linux] [-IncludeDocker] [-DockerDebDir DIR]
  .\oscar-migrate-wsl.ps1 -Mode reclaim-docker-desktop -Confirm RECLAIM
  .\oscar-migrate-wsl.ps1 -Mode rollback
  .\oscar-migrate-wsl.ps1 -Mode status [-Json]

Modes:
  plan                   Read-only pre-flight audit of WSL 2 version, free NTFS space,
                         existing WSL distros (never modifying user distros), .wslconfig,
                         and active container runtime.
  provision              Provision a dedicated headless Ubuntu 24.04 WSL 2 distro (OSCAR-Linux)
                         with systemd, interop disabled, native docker-ce (verified GPG key,
                         icc=false, live-restore), security-only unattended-upgrades, Docker
                         package hold, fstrim.timer, admin-only ACLs, and a sparse-from-birth
                         ext4.vhdx, and write runtime.json (wsl-native).
  migrate                Cleanly checkpoint and migrate an existing Docker Desktop OSCAR
                         deployment to headless OSCAR-Linux with verification parity checks
                         and conflict-free Docker Desktop quiescence (non-destructive; keeps
                         Docker Desktop VHDX intact for rollback until reclaimed).
  patch                  Apply Ubuntu security updates inside OSCAR-Linux (online APT or
                         offline -DockerDebDir). Docker Engine packages stay held unless
                         -IncludeDocker is explicitly passed during a maintenance window.
  reclaim-docker-desktop Verification-gated reclamation of retired Docker Desktop VHDX space.
                         Requires -Confirm RECLAIM, verified migration receipt, and healthy
                         OSCAR-Linux containers. Never touches unrelated user WSL distros.
  rollback               Revert runtime.json and boot tasks back to Docker Desktop before
                         reclamation has been run.
  status                 Display active Windows runtime, distro state, VHDX sparse status,
                         and migration verification receipt.
'@ | Write-Host
}

function Assert-ValidDistroName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -cnotmatch '^[A-Za-z0-9._-]{1,64}$') {
        throw "Invalid WSL distro name '$Name'. Use 1-64 characters matching [A-Za-z0-9._-]."
    }
    if ($Name -ieq 'docker-desktop' -or $Name -ieq 'docker-desktop-data') {
        throw "Refusing to target Docker Desktop internal distro '$Name'."
    }
}

function Assert-NonSystemAdministrator {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'oscar-migrate-wsl.ps1 requires Windows 11 x86-64.'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run oscar-migrate-wsl.ps1 from an elevated Administrator Windows PowerShell 5.1 window.'
    }
    if ($null -ne $identity.User -and $identity.User.Value -eq 'S-1-5-18') {
        throw 'Refusing to provision or migrate OSCAR-Linux under SYSTEM (S-1-5-18); run interactively as the owning Windows administrator so WSL uses a single vmmemWSL VM.'
    }
    return $identity
}

function Resolve-TargetInstallDir([string]$ExplicitDir, [string]$DistroName) {
    $raw = if (-not [string]::IsNullOrWhiteSpace($ExplicitDir)) {
        $ExplicitDir
    } else {
        Join-Path (Join-Path $ProgramDataOscarDir 'wsl') $DistroName
    }
    $full = [IO.Path]::GetFullPath($raw)
    if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
        Assert-OscarRuntimeNoReparse $full
    }
    return $full
}

function Get-WslBinaryPath {
    $p = Join-Path $env:SystemRoot 'System32\wsl.exe'
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    return 'wsl.exe'
}

function Get-WslDistroInventory([string[]]$RawNames = $null) {
    $names = New-Object 'System.Collections.Generic.List[string]'
    if ($null -ne $RawNames) {
        foreach ($r in $RawNames) {
            $clean = ([string]$r).Replace([string][char]0, '').Trim()
            if (-not [string]::IsNullOrWhiteSpace($clean)) { [void]$names.Add($clean) }
        }
    } else {
        $wslExe = Get-WslBinaryPath
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $raw = @(& $wslExe --list --quiet 2>$null)
            if ($LASTEXITCODE -eq 0) {
                foreach ($r in $raw) {
                    $clean = ([string]$r).Replace([string][char]0, '').Trim()
                    if (-not [string]::IsNullOrWhiteSpace($clean)) { [void]$names.Add($clean) }
                }
            }
        } catch {} finally { $ErrorActionPreference = $prev }
    }

    $dockerDesktopDistros = New-Object 'System.Collections.Generic.List[string]'
    $userDistros = New-Object 'System.Collections.Generic.List[string]'
    $oscarPresent = $false
    foreach ($n in $names) {
        if ($n -ieq 'docker-desktop' -or $n -ieq 'docker-desktop-data') {
            [void]$dockerDesktopDistros.Add($n)
        } elseif ($n -ieq $WslDistro) {
            $oscarPresent = $true
        } else {
            [void]$userDistros.Add($n)
        }
    }
    return [pscustomobject]@{
        AllDistros           = @($names.ToArray())
        DockerDesktopDistros = @($dockerDesktopDistros.ToArray())
        OscarDistroPresent   = $oscarPresent
        UserDistros          = @($userDistros.ToArray())
    }
}

function Get-WslVersionInfo {
    $wslExe = Get-WslBinaryPath
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& $wslExe --version 2>$null)
        if ($LASTEXITCODE -ne 0) {
            return [pscustomobject]@{ Available = $false; VersionString = ''; Major = 0; Minor = 0; MeetsMinimum = $false }
        }
        $joined = ($out | ForEach-Object { ([string]$_).Replace([string][char]0, '') }) -join "`n"
        if ($joined -match 'WSL\s+version:\s*([0-9]+)\.([0-9]+)(?:\.([0-9]+))?') {
            $maj = [int]$Matches[1]
            $min = [int]$Matches[2]
            $verStr = if ($Matches[3]) { "$maj.$min.$($Matches[3])" } else { "$maj.$min" }
            return [pscustomobject]@{
                Available     = $true
                VersionString = $verStr
                Major         = $maj
                Minor         = $min
                MeetsMinimum  = ($maj -ge 2)
            }
        }
        return [pscustomobject]@{ Available = $true; VersionString = 'unknown'; Major = 0; Minor = 0; MeetsMinimum = $false }
    } catch {
        return [pscustomobject]@{ Available = $false; VersionString = ''; Major = 0; Minor = 0; MeetsMinimum = $false }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Get-EnvKeyFromFile([string]$FilePath, [string]$Key, [string]$DefaultValue = '') {
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $DefaultValue }
    foreach ($line in [IO.File]::ReadAllLines($FilePath)) {
        $t = $line.TrimEnd("`r")
        $idx = $t.IndexOf('=')
        if ($idx -gt 0 -and $t.Substring(0, $idx) -ceq $Key) {
            $val = $t.Substring($idx + 1).Trim()
            if (-not [string]::IsNullOrWhiteSpace($val)) { return $val }
        }
    }
    return $DefaultValue
}

function Get-FreeBytesForPath([string]$TargetPath) {
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($TargetPath))
        if ([string]::IsNullOrWhiteSpace($root)) { return -1L }
        $drive = New-Object System.IO.DriveInfo($root)
        return [long]$drive.AvailableFreeSpace
    } catch {
        return -1L
    }
}

function Get-DockerDesktopLiveVolumeEstimate {
    param([int]$PerVolumeDuTimeoutSeconds = 5)
    $total = 0L
    $dfUpper = 0L
    $usedFallback = $false
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Bytes = 0L; Method = 'exact-du' }
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $ver = Get-EnvKeyFromFile (Join-Path $ScriptRoot '.env') 'OSCAR_VERSION' ''
        if ([string]::IsNullOrWhiteSpace($ver)) {
            $ver = Get-EnvKeyFromFile (Join-Path $ScriptRoot '.env.example') 'OSCAR_VERSION' 'local'
        }
        $timeoutSec = [Math]::Max(1, [Math]::Min(60, $PerVolumeDuTimeoutSeconds))
        $probeSh = "if out=`$(timeout -k 2 $timeoutSec du -sb /data 2>/dev/null); then printf 'EXACT:%s\n' `"`$(printf '%s\n' `"`$out`" | cut -f1)`"; else printf 'DF_UPPER:%s\n' `"`$(df -B1 -P /data 2>/dev/null | awk 'NR==2 {print `$3}')`"; fi"
        foreach ($vol in @('oscar_postgres_data', 'oscar_oscar_state')) {
            & docker volume inspect $vol *> $null
            if ($LASTEXITCODE -ne 0) { continue }
            $probeOut = ([string](& docker run --rm --network none --memory=256m --pids-limit=128 --user 0:0 -v "${vol}:/data:ro" --entrypoint sh "oscar:$ver" -c $probeSh 2>$null)).Trim()
            if ($LASTEXITCODE -eq 0 -and $probeOut -cmatch '^EXACT:([0-9]+)$') {
                $total += [long]$Matches[1]
            } elseif ($LASTEXITCODE -eq 0 -and $probeOut -cmatch '^DF_UPPER:([0-9]+)$') {
                $usedFallback = $true
                $cand = [long]$Matches[1]
                if ($cand -gt $dfUpper) { $dfUpper = $cand }
            }
        }
    } catch {} finally { $ErrorActionPreference = $prev }
    if ($usedFallback -and $dfUpper -gt 0L) {
        $est = [Math]::Max($total, $dfUpper)
        return [pscustomobject]@{ Bytes = $est; Method = 'df-upper-bound' }
    }
    return [pscustomobject]@{ Bytes = $total; Method = 'exact-du' }
}

function Get-DockerDesktopLiveVolumeBytes {
    return (Get-DockerDesktopLiveVolumeEstimate).Bytes
}

function Test-WslMigrationPreFlight {
    param(
        [string]$DistroName = $WslDistro,
        [string]$TargetInstallDir = '',
        [long]$LiveVolumeBytes = -1L,
        [string]$LiveVolumeSizeMethod = '',
        [long]$AvailableFreeBytes = -1L,
        [object]$WslVersionOverride = $null,
        [object]$InventoryOverride = $null
    )
    Assert-ValidDistroName $DistroName
    $resolvedDir = Resolve-TargetInstallDir $TargetInstallDir $DistroName
    $wslVer = if ($null -ne $WslVersionOverride) { $WslVersionOverride } else { Get-WslVersionInfo }
    $inv = if ($null -ne $InventoryOverride) { $InventoryOverride } else { Get-WslDistroInventory }
    $sizeMethod = $LiveVolumeSizeMethod
    if ($LiveVolumeBytes -ge 0L) {
        $liveBytes = $LiveVolumeBytes
        if ([string]::IsNullOrWhiteSpace($sizeMethod)) { $sizeMethod = 'exact-du' }
    } else {
        $est = Get-DockerDesktopLiveVolumeEstimate
        $liveBytes = [long]$est.Bytes
        $sizeMethod = [string]$est.Method
    }
    $freeBytes = if ($AvailableFreeBytes -ge 0L) { $AvailableFreeBytes } else { Get-FreeBytesForPath $resolvedDir }

    # Streamed tar migration writes ~1.15x live volume bytes directly into sparse
    # ext4.vhdx with zero intermediate NTFS tarballs. When the fast df-upper-bound
    # fallback is used (covering the entire Docker Desktop ext4 disk including images
    # and build cache), require 1.15x + 12 GiB headroom; for exact volume sums, keep
    # the conservative 2.2x + 4 GiB margin.
    $minRequiredBytes = if ($sizeMethod -ceq 'df-upper-bound') {
        [long][Math]::Max(10737418240L, [Math]::Ceiling([double]$liveBytes * 1.15) + 12884901888L)
    } else {
        [long][Math]::Max(10737418240L, [Math]::Ceiling([double]$liveBytes * 2.2) + 4294967296L)
    }
    $issues = New-Object 'System.Collections.Generic.List[string]'
    $warnings = New-Object 'System.Collections.Generic.List[string]'

    if (-not $wslVer.Available -or (-not $wslVer.MeetsMinimum)) {
        [void]$issues.Add("WSL 2 >= 2.0 is required (detected: $($wslVer.VersionString)). Update WSL via 'wsl --update' or bundled MSI first.")
    }
    if ($freeBytes -ge 0L -and $freeBytes -lt $minRequiredBytes) {
        $freeGiB = [Math]::Round($freeBytes / 1GB, 2)
        $reqGiB = [Math]::Round($minRequiredBytes / 1GB, 2)
        [void]$issues.Add("Insufficient free NTFS space on target drive for $resolvedDir (free=${freeGiB} GiB, required>=${reqGiB} GiB for safe copy + rollback safety).")
    }
    if ($inv.UserDistros.Count -gt 0) {
        [void]$warnings.Add("Non-OSCAR WSL distros detected ($($inv.UserDistros -join ', ')). They will NEVER be modified or removed, but all WSL 2 distros share one vmmemWSL memory cap in .wslconfig.")
    }

    $osBuild = 0
    try { $osBuild = [int][Environment]::OSVersion.Version.Build } catch {}
    $recommendedNetMode = if ($osBuild -ge 22621) { 'mirrored' } else { 'nat' }

    $rt = if (Get-Command Get-OscarWindowsRuntime -ErrorAction SilentlyContinue) {
        try { Get-OscarWindowsRuntime } catch { $null }
    } else { $null }

    return [pscustomobject]@{
        Passed                  = ($issues.Count -eq 0)
        Issues                  = @($issues.ToArray())
        Warnings                = @($warnings.ToArray())
        WslVersion              = $wslVer.VersionString
        WslMeetsMinimum         = [bool]$wslVer.MeetsMinimum
        OsBuild                 = $osBuild
        RecommendedNetworkMode  = $recommendedNetMode
        TargetDistro            = $DistroName
        TargetInstallDir        = $resolvedDir
        ActiveRuntime           = if ($null -ne $rt) { $rt.Runtime } else { 'docker-desktop' }
        OscarDistroExists       = [bool]$inv.OscarDistroPresent
        DockerDesktopDistros    = @($inv.DockerDesktopDistros)
        UserDistros             = @($inv.UserDistros)
        LiveVolumeBytes         = $liveBytes
        LiveVolumeSizeMethod    = $sizeMethod
        RequiredFreeBytes       = $minRequiredBytes
        AvailableFreeBytes      = $freeBytes
    }
}

function Protect-AdminOnlyPath {
    param(
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [bool]$IsDirectory = $false,
        [string]$OwnerSid = ''
    )
    $full = [IO.Path]::GetFullPath($TargetPath)
    if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
        Assert-OscarRuntimeNoReparse $full
    }
    if ($IsDirectory) {
        if (-not (Test-Path -LiteralPath $full -PathType Container)) {
            New-Item -ItemType Directory -Path $full -Force | Out-Null
        }
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
            Assert-OscarRuntimeNoReparse $full
        }
    } elseif (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw "Cannot apply admin-only ACL: file does not exist ($full)."
    }

    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $adminsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $extraOwnerSid = $null
    if (-not [string]::IsNullOrWhiteSpace($OwnerSid)) {
        try {
            $parsedSid = New-Object Security.Principal.SecurityIdentifier($OwnerSid)
            if ($parsedSid.Value -ne 'S-1-5-18' -and $parsedSid.Value -ne 'S-1-5-32-544') {
                $extraOwnerSid = $parsedSid
            }
        } catch {}
    } else {
        try {
            $curId = [Security.Principal.WindowsIdentity]::GetCurrent()
            if ($null -ne $curId -and $null -ne $curId.User -and
                $curId.User.Value -ne 'S-1-5-18' -and $curId.User.Value -ne 'S-1-5-32-544') {
                $extraOwnerSid = $curId.User
            }
        } catch {}
    }

    $fullControl = [Security.AccessControl.FileSystemRights]::FullControl
    $allow = [Security.AccessControl.AccessControlType]::Allow
    if ($IsDirectory) {
        $acl = New-Object Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false)
        $acl.SetOwner($adminsSid)
        $inheritFlags = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
        $propFlags = [Security.AccessControl.PropagationFlags]::None
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $fullControl, $inheritFlags, $propFlags, $allow)))
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($adminsSid, $fullControl, $inheritFlags, $propFlags, $allow)))
        if ($null -ne $extraOwnerSid) {
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($extraOwnerSid, $fullControl, $inheritFlags, $propFlags, $allow)))
        }
    } else {
        $acl = New-Object Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $acl.SetOwner($adminsSid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $fullControl, $allow)))
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($adminsSid, $fullControl, $allow)))
        if ($null -ne $extraOwnerSid) {
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($extraOwnerSid, $fullControl, $allow)))
        }
    }
    Set-Acl -LiteralPath $full -AclObject $acl
}

function Parse-UbuntuWslSha256Sums {
    param(
        [Parameter(Mandatory = $true)][string]$SumsContent,
        [string]$ExpectedFileName = $DefaultUbuntuRootfsFileName
    )
    if ([string]::IsNullOrWhiteSpace($SumsContent)) {
        throw "Official Ubuntu SHA256SUMS payload was empty; refusing unverified rootfs download."
    }
    foreach ($rawLine in ($SumsContent -split "`n")) {
        $line = $rawLine.TrimEnd("`r").Trim()
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) { continue }
        if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
            $hex = $Matches[1].ToLowerInvariant()
            $entryName = $Matches[2].Trim()
            $slashIdx = $entryName.LastIndexOf('/')
            $leaf = if ($slashIdx -ge 0) { $entryName.Substring($slashIdx + 1) } else { $entryName }
            if ($entryName.Equals($ExpectedFileName, [StringComparison]::OrdinalIgnoreCase) -or
                $leaf.Equals($ExpectedFileName, [StringComparison]::OrdinalIgnoreCase)) {
                return $hex
            }
        }
    }
    throw "Official Ubuntu SHA256SUMS did not contain a valid SHA-256 entry for '$ExpectedFileName'."
}

function Assert-FileSha256Match {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$ExpectedSha256,
        [string]$Label = 'file'
    )
    $trimmedExpected = $ExpectedSha256.Trim()
    if ($trimmedExpected -cnotmatch '^[0-9a-fA-F]{64}$') {
        throw "Invalid SHA-256 format for $Label ('$trimmedExpected'): expected exactly 64 hexadecimal characters."
    }
    $expectedLower = $trimmedExpected.ToLowerInvariant()
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
        throw "Cannot verify SHA-256 for ${Label}: file does not exist ($FilePath)."
    }
    $actualLower = (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualLower -cne $expectedLower) {
        throw "SHA-256 verification failed for $Label ($FilePath): expected $expectedLower, got $actualLower."
    }
    return $actualLower
}

function Read-MigrationState {
    if (-not (Test-Path -LiteralPath $MigrationStatePath -PathType Leaf)) { return $null }
    if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
        Assert-OscarRuntimeNoReparse $MigrationStatePath
    }
    return ([IO.File]::ReadAllText($MigrationStatePath, $Utf8NoBom) | ConvertFrom-Json)
}

function Write-MigrationState($StateObject, [string]$OwnerSid = '') {
    $dir = Split-Path -Parent $MigrationStatePath
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json = ($StateObject | ConvertTo-Json -Depth 8).Replace("`r`n", "`n") + "`n"
    if (Get-Command Write-OscarAtomicUtf8File -ErrorAction SilentlyContinue) {
        Write-OscarAtomicUtf8File -DestinationPath $MigrationStatePath -Content $json
    } else {
        [IO.File]::WriteAllText($MigrationStatePath, $json, $Utf8NoBom)
    }
    Protect-AdminOnlyPath -TargetPath $MigrationStatePath -IsDirectory $false -OwnerSid $OwnerSid
}

function Test-ReclaimGateSatisfied {
    param(
        [string]$ConfirmToken = '',
        [string]$ActiveRuntime = '',
        [object]$MigrationState = $null,
        [bool]$OscarLinuxHealthy = $false
    )
    if ($ConfirmToken -cne 'RECLAIM') {
        return [pscustomobject]@{ Allowed = $false; Reason = 'Reclaiming Docker Desktop VHDX deletes the pre-cutover Docker Desktop image/volume store. Re-run with -Confirm RECLAIM.' }
    }
    if ($ActiveRuntime -cne 'wsl-native') {
        return [pscustomobject]@{ Allowed = $false; Reason = "Active runtime is '$ActiveRuntime' (expected 'wsl-native'). Complete -Mode migrate before reclaiming Docker Desktop." }
    }
    if ($null -eq $MigrationState) {
        return [pscustomobject]@{ Allowed = $false; Reason = "Migration verification receipt missing ($MigrationStatePath). Refusing to reclaim Docker Desktop without verified cutover state." }
    }
    $verifiedProp = $MigrationState.PSObject.Properties['verified']
    if ($null -eq $verifiedProp -or (-not [bool]$verifiedProp.Value)) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'Migration receipt is not marked verified=true. Refusing to reclaim Docker Desktop.' }
    }
    if (-not $OscarLinuxHealthy) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'OSCAR containers are not currently healthy inside OSCAR-Linux. Verify OSCAR health before reclaiming Docker Desktop.' }
    }
    return [pscustomobject]@{ Allowed = $true; Reason = 'All reclamation safety gates satisfied.' }
}

function Invoke-WslStdinBash([string]$DistroName, [string]$BashScript) {
    $wslExe = Get-WslBinaryPath
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $wslExe
    $psi.Arguments = "-d $DistroName -u root -- bash -s"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $bytes = $Utf8NoBom.GetBytes($BashScript.Replace("`r`n", "`n"))
    $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $proc.StandardInput.BaseStream.Flush()
    $proc.StandardInput.Close()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
}

function Invoke-BinaryStreamTransfer {
    param(
        [Parameter(Mandatory = $true)][string]$SrcFileName,
        [Parameter(Mandatory = $true)][string]$SrcArguments,
        [Parameter(Mandatory = $true)][string]$DstFileName,
        [Parameter(Mandatory = $true)][string]$DstArguments
    )
    $srcPsi = New-Object System.Diagnostics.ProcessStartInfo
    $srcPsi.FileName = $SrcFileName
    $srcPsi.Arguments = $SrcArguments
    $srcPsi.UseShellExecute = $false
    $srcPsi.RedirectStandardOutput = $true
    $srcPsi.RedirectStandardError = $true
    $srcPsi.CreateNoWindow = $true

    $dstPsi = New-Object System.Diagnostics.ProcessStartInfo
    $dstPsi.FileName = $DstFileName
    $dstPsi.Arguments = $DstArguments
    $dstPsi.UseShellExecute = $false
    $dstPsi.RedirectStandardInput = $true
    $dstPsi.RedirectStandardOutput = $true
    $dstPsi.RedirectStandardError = $true
    $dstPsi.CreateNoWindow = $true

    $srcProc = New-Object System.Diagnostics.Process
    $srcProc.StartInfo = $srcPsi
    $dstProc = New-Object System.Diagnostics.Process
    $dstProc.StartInfo = $dstPsi

    [void]$srcProc.Start()
    [void]$dstProc.Start()
    try {
        $srcErrTask = $srcProc.StandardError.ReadToEndAsync()
        $dstOutTask = $dstProc.StandardOutput.ReadToEndAsync()
        $dstErrTask = $dstProc.StandardError.ReadToEndAsync()

        $buf = New-Object byte[] 131072
        while ($true) {
            $n = $srcProc.StandardOutput.BaseStream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $dstProc.StandardInput.BaseStream.Write($buf, 0, $n)
        }
        $dstProc.StandardInput.BaseStream.Flush()
        $dstProc.StandardInput.Close()

        $srcProc.WaitForExit()
        $dstProc.WaitForExit()
        return [pscustomobject]@{
            SourceExitCode = $srcProc.ExitCode
            DestExitCode   = $dstProc.ExitCode
            SourceStdErr   = $srcErrTask.GetAwaiter().GetResult()
            DestStdErr     = $dstErrTask.GetAwaiter().GetResult()
            DestStdOut     = $dstOutTask.GetAwaiter().GetResult()
        }
    } finally {
        try { if (-not $srcProc.HasExited) { $srcProc.Kill() } } catch {}
        try { if (-not $dstProc.HasExited) { $dstProc.Kill() } } catch {}
        $srcProc.Dispose()
        $dstProc.Dispose()
    }
}

function Ensure-WslConfigBeforeImport([string]$TargetRuntime = 'wsl-native') {
    $hostPrepScript = Join-Path $ScriptRoot 'configure-windows-host.ps1'
    if (Test-Path -LiteralPath $hostPrepScript -PathType Leaf) {
        . $hostPrepScript -Mode help | Out-Null
        $Runtime = $TargetRuntime
        $res = Ensure-BoundedWslConfig $true
        Write-Host "Prepared .wslconfig before WSL import ($($res.Detail))." -ForegroundColor Cyan
        return
    }
    if (Get-Command Merge-WslConfigIniContent -ErrorAction SilentlyContinue) {
        $profilePath = $env:USERPROFILE
        if (-not [string]::IsNullOrWhiteSpace($profilePath)) {
            $cfgPath = Join-Path $profilePath '.wslconfig'
            $existing = if (Test-Path -LiteralPath $cfgPath -PathType Leaf) { [IO.File]::ReadAllText($cfgPath) } else { '' }
            $osBuild = 0
            try { $osBuild = [int][Environment]::OSVersion.Version.Build } catch {}
            $wsl2Map = [ordered]@{ memory = '8GB'; processors = '4'; swap = '2GB' }
            if ($osBuild -ge 22621) { $wsl2Map['networkingMode'] = 'mirrored' }
            $merged = Merge-WslConfigIniContent -ExistingContent $existing -Wsl2Values $wsl2Map -ExperimentalValues ([ordered]@{ sparseVhd = 'true'; autoMemoryReclaim = 'gradual' })
            if ($merged.Changed) {
                Write-OscarAtomicUtf8File -DestinationPath $cfgPath -Content $merged.Content
            }
        }
    }
}

function Resolve-UbuntuRootfsTarball([string]$ExplicitPath, [string]$ExpectedSha256 = '', [string]$OwnerSid = '') {
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        if ($ExpectedSha256.Trim() -cnotmatch '^[0-9a-fA-F]{64}$') {
            throw "Invalid -RootfsSha256 format ('$ExpectedSha256'): expected exactly 64 hexadecimal characters."
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        $full = [IO.Path]::GetFullPath($ExplicitPath)
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) { Assert-OscarRuntimeNoReparse $full }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "Specified -RootfsTarPath does not exist: $full"
        }
        if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            [void](Assert-FileSha256Match -FilePath $full -ExpectedSha256 $ExpectedSha256 -Label 'Ubuntu 24.04 WSL rootfs')
            Write-Host "Verified SHA-256 of local Ubuntu WSL rootfs ($full)." -ForegroundColor Green
        }
        return $full
    }
    $cacheDir = Join-Path $ProgramDataOscarDir 'cache'
    $bundledCandidates = @(
        (Join-Path $ScriptRoot 'prerequisites\ubuntu-24.04-wsl-amd64.tar.gz'),
        (Join-Path $ScriptRoot ("prerequisites\" + $DefaultUbuntuRootfsFileName)),
        (Join-Path $cacheDir $DefaultUbuntuRootfsFileName)
    )
    foreach ($c in $bundledCandidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) {
            if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) { Assert-OscarRuntimeNoReparse $c }
            if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
                [void](Assert-FileSha256Match -FilePath $c -ExpectedSha256 $ExpectedSha256 -Label 'Ubuntu 24.04 WSL rootfs')
            }
            return $c
        }
    }
    Protect-AdminOnlyPath -TargetPath $cacheDir -IsDirectory $true -OwnerSid $OwnerSid
    $downloadTarget = Join-Path $cacheDir $DefaultUbuntuRootfsFileName
    $tmpDownload = "$downloadTarget.tmp.$([Guid]::NewGuid().ToString('N'))"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try {
        $expectedHash = ''
        if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            $expectedHash = $ExpectedSha256.Trim().ToLowerInvariant()
        } else {
            Write-Host "Fetching official Ubuntu 24.04 LTS WSL SHA256SUMS manifest..." -ForegroundColor Cyan
            $sumsResp = Invoke-WebRequest -Uri $DefaultUbuntuRootfsSha256Url -UseBasicParsing -ErrorAction Stop
            $expectedHash = Parse-UbuntuWslSha256Sums -SumsContent ([string]$sumsResp.Content) -ExpectedFileName $DefaultUbuntuRootfsFileName
        }
        Write-Host "Downloading official Ubuntu 24.04 LTS WSL rootfs to $downloadTarget ..." -ForegroundColor Cyan
        Invoke-WebRequest -Uri $DefaultUbuntuRootfsUrl -OutFile $tmpDownload -UseBasicParsing -ErrorAction Stop
        [void](Assert-FileSha256Match -FilePath $tmpDownload -ExpectedSha256 $expectedHash -Label 'downloaded Ubuntu 24.04 WSL rootfs')
        if (Test-Path -LiteralPath $downloadTarget -PathType Leaf) {
            Remove-Item -LiteralPath $downloadTarget -Force -ErrorAction SilentlyContinue
        }
        Move-Item -LiteralPath $tmpDownload -Destination $downloadTarget -Force
        Protect-AdminOnlyPath -TargetPath $downloadTarget -IsDirectory $false -OwnerSid $OwnerSid
        Write-Host "Verified SHA-256 ($expectedHash) of downloaded Ubuntu 24.04 LTS WSL rootfs." -ForegroundColor Green
    } catch {
        if (Test-Path -LiteralPath $tmpDownload -PathType Leaf) {
            Remove-Item -LiteralPath $tmpDownload -Force -ErrorAction SilentlyContinue
        }
        throw "Could not download/verify Ubuntu 24.04 WSL rootfs (air-gapped host? Provide -RootfsTarPath <local-tar.gz> [-RootfsSha256 <hex64>]): $($_.Exception.Message)"
    }
    return $downloadTarget
}

function Sync-OscarInstalledAgentTasks {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return }
    if (-not (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue)) { return }
    $principal = Get-OscarAgentTaskPrincipal
    $longRunningWatchers = @('OSCAR-HostAdminAgent', 'OSCAR-SandboxAgent', 'OSCAR-UPS-Monitor', 'OSCAR-UsbBackupAgent')
    $allTasks = @(
        'OSCAR-HostAdminAgent', 'OSCAR-HostHealth', 'OSCAR-SandboxAgent', 'OSCAR-Sandbox-Expiry',
        'OSCAR-SystemUpdateAgent', 'OSCAR-UPS-Monitor', 'OSCAR-UsbBackupAgent', 'OSCAR-ContinualBackup'
    )
    foreach ($tn in $allTasks) {
        try {
            $existing = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
            if ($null -eq $existing) { continue }
            $wasWatcher = ($longRunningWatchers -ccontains $tn)
            if ($wasWatcher) {
                try { Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue } catch {}
                Start-Sleep -Milliseconds 300
            }
            Set-ScheduledTask -TaskName $tn -Principal $principal | Out-Null
            if ($wasWatcher) {
                try { Start-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue } catch {}
            }
        } catch {
            Write-Warning "Could not synchronize Scheduled Task '$tn' principal: $($_.Exception.Message)"
        }
    }
}

function Invoke-ProvisionWslDistro([bool]$WriteRuntimeManifest = $true) {
    $identity = Assert-NonSystemAdministrator
    $ownerSid = $identity.User.Value
    Assert-ValidDistroName $WslDistro
    $resolvedDir = Resolve-TargetInstallDir $InstallDir $WslDistro

    $plan = Test-WslMigrationPreFlight -DistroName $WslDistro -TargetInstallDir $resolvedDir -LiveVolumeBytes 0L
    if (-not $plan.Passed) {
        throw ("Pre-flight failed:`n - " + ($plan.Issues -join "`n - "))
    }
    foreach ($w in $plan.Warnings) {
        Write-Host "WARNING: $w" -ForegroundColor Yellow
    }

    # CRITICAL: Merge .wslconfig with sparseVhd=true BEFORE wsl --import so ext4.vhdx is born sparse!
    Ensure-WslConfigBeforeImport 'wsl-native'

    $defaultWslParent = [IO.Path]::GetFullPath((Join-Path $ProgramDataOscarDir 'wsl'))
    if ($resolvedDir.StartsWith($defaultWslParent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $resolvedDir.Equals($defaultWslParent, [StringComparison]::OrdinalIgnoreCase)) {
        Protect-AdminOnlyPath -TargetPath $defaultWslParent -IsDirectory $true -OwnerSid $ownerSid
    }

    $wslExe = Get-WslBinaryPath
    $vhdxPath = Join-Path $resolvedDir 'ext4.vhdx'
    if (-not $plan.OscarDistroExists) {
        $rootfsTar = Resolve-UbuntuRootfsTarball -ExplicitPath $RootfsTarPath -ExpectedSha256 $RootfsSha256 -OwnerSid $ownerSid
        Protect-AdminOnlyPath -TargetPath $resolvedDir -IsDirectory $true -OwnerSid $ownerSid
        Write-Host "Importing WSL 2 distro '$WslDistro' into $resolvedDir ..." -ForegroundColor Cyan
        & $wslExe --import $WslDistro $resolvedDir $rootfsTar --version 2
        if ($LASTEXITCODE -ne 0) {
            throw "wsl --import $WslDistro failed with exit code $LASTEXITCODE."
        }
        Protect-AdminOnlyPath -TargetPath $resolvedDir -IsDirectory $true -OwnerSid $ownerSid
        if (Test-Path -LiteralPath $vhdxPath -PathType Leaf) {
            Protect-AdminOnlyPath -TargetPath $vhdxPath -IsDirectory $false -OwnerSid $ownerSid
            $isSparse = if (Get-Command Test-OscarVhdxSparseFlag -ErrorAction SilentlyContinue) { Test-OscarVhdxSparseFlag $vhdxPath } else { $false }
            if (-not $isSparse) {
                & $wslExe --terminate $WslDistro *> $null
                Start-Sleep -Seconds 2
                $fsutilExe = Join-Path $env:SystemRoot 'System32\fsutil.exe'
                if (Test-Path -LiteralPath $fsutilExe -PathType Leaf) {
                    & $fsutilExe sparse setflag $vhdxPath 1 *> $null
                }
            }
        }
    } else {
        Write-Host "WSL 2 distro '$WslDistro' already exists; verifying hardening, systemd, and native Docker Engine..." -ForegroundColor Cyan
        if (Test-Path -LiteralPath $resolvedDir -PathType Container) {
            Protect-AdminOnlyPath -TargetPath $resolvedDir -IsDirectory $true -OwnerSid $ownerSid
        }
        if (Test-Path -LiteralPath $vhdxPath -PathType Leaf) {
            Protect-AdminOnlyPath -TargetPath $vhdxPath -IsDirectory $false -OwnerSid $ownerSid
        }
    }

    $offlineDebWslPath = ''
    if (-not [string]::IsNullOrWhiteSpace($DockerDebDir)) {
        $debFull = [IO.Path]::GetFullPath($DockerDebDir)
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) { Assert-OscarRuntimeNoReparse $debFull }
        if (-not (Test-Path -LiteralPath $debFull -PathType Container)) {
            throw "Specified -DockerDebDir does not exist: $debFull"
        }
        if (Get-Command Convert-WindowsPathToWslPath -ErrorAction SilentlyContinue) {
            $offlineDebWslPath = (Convert-WindowsPathToWslPath $debFull).Replace("'", "'\''")
        }
    }

    $bootstrapScript = @'
set -Eeuo pipefail
cat >/etc/wsl.conf <<'EOF'
[boot]
systemd=true

[automount]
enabled=true
options="metadata,dmask=000,fmask=111"

[interop]
enabled=false
appendWindowsPath=false
EOF

mkdir -p /etc/sysctl.d /etc/docker /etc/apt/apt.conf.d
cat >/etc/sysctl.d/99-oscar.conf <<'EOF'
vm.vfs_cache_pressure=200
vm.swappiness=10
EOF

cat >/etc/docker/daemon.json <<'EOF'
{
  "icc": false,
  "live-restore": true,
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  }
}
EOF

cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
chmod 0644 /etc/apt/apt.conf.d/20auto-upgrades

cat >/etc/apt/apt.conf.d/51oscar-unattended-upgrades <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::SyslogEnable "true";
EOF
chmod 0644 /etc/apt/apt.conf.d/51oscar-unattended-upgrades

OFFLINE_DEB_DIR='__OSCAR_OFFLINE_DEB_DIR__'
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    if [[ -n "$OFFLINE_DEB_DIR" && -d "$OFFLINE_DEB_DIR" ]]; then
        dpkg -i "$OFFLINE_DEB_DIR"/*.deb || apt-get install -y -f --no-download
    else
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq ca-certificates curl gnupg util-linux unattended-upgrades
        install -m 0755 -d /etc/apt/keyrings
        DOCKER_EXPECTED_FPR="__OSCAR_DOCKER_GPG_FPR__"
        if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
            curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc.tmp
            DOCKER_ACTUAL_FPR="$(gpg --show-keys --with-colons /etc/apt/keyrings/docker.asc.tmp 2>/dev/null | awk -F: '$1 == "fpr" { print toupper($10); exit }')"
            if [[ "$DOCKER_ACTUAL_FPR" != "$DOCKER_EXPECTED_FPR" ]]; then
                rm -f /etc/apt/keyrings/docker.asc.tmp /etc/apt/keyrings/docker.asc
                echo "ERROR: Docker APT GPG key fingerprint mismatch (expected ${DOCKER_EXPECTED_FPR}, got ${DOCKER_ACTUAL_FPR:-<empty>})." >&2
                exit 1
            fi
            mv -f /etc/apt/keyrings/docker.asc.tmp /etc/apt/keyrings/docker.asc
            chmod 0644 /etc/apt/keyrings/docker.asc
        else
            DOCKER_ACTUAL_FPR="$(gpg --show-keys --with-colons /etc/apt/keyrings/docker.asc 2>/dev/null | awk -F: '$1 == "fpr" { print toupper($10); exit }')"
            if [[ "$DOCKER_ACTUAL_FPR" != "$DOCKER_EXPECTED_FPR" ]]; then
                rm -f /etc/apt/keyrings/docker.asc
                echo "ERROR: Existing /etc/apt/keyrings/docker.asc fingerprint mismatch (expected ${DOCKER_EXPECTED_FPR}, got ${DOCKER_ACTUAL_FPR:-<empty>})." >&2
                exit 1
            fi
        fi
        . /etc/os-release
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME:-noble} stable" >/etc/apt/sources.list.d/docker.list
        apt-get update -qq
        apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
    fi
elif [[ -z "$OFFLINE_DEB_DIR" ]]; then
    if ! dpkg -s unattended-upgrades >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq && apt-get install -y -qq unattended-upgrades || true
    fi
fi

apt-mark hold docker-ce docker-ce-cli containerd.io >/dev/null 2>&1 || true
apt-mark hold docker-compose-plugin >/dev/null 2>&1 || true

systemctl enable docker.service containerd.service >/dev/null 2>&1 || true
systemctl enable fstrim.timer >/dev/null 2>&1 || true
systemctl enable apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
'@.Replace('__OSCAR_OFFLINE_DEB_DIR__', $offlineDebWslPath).Replace('__OSCAR_DOCKER_GPG_FPR__', $DockerAptGpgFingerprint)

    Write-Host "Configuring systemd, sysctl, fstrim.timer, and native docker-ce inside $WslDistro ..." -ForegroundColor Cyan
    $bootRes = Invoke-WslStdinBash -DistroName $WslDistro -BashScript $bootstrapScript
    if ($bootRes.ExitCode -ne 0) {
        throw "Failed provisioning Docker Engine inside $WslDistro (exit $($bootRes.ExitCode)): $($bootRes.StdErr)"
    }

    # Restart distro once so systemd activates /etc/wsl.conf cleanly.
    & $wslExe --terminate $WslDistro *> $null
    Start-Sleep -Seconds 2
    & $wslExe -d $WslDistro -u root -- systemctl start docker *> $null

    $ready = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while ([DateTime]::UtcNow -lt $deadline) {
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & $wslExe -d $WslDistro -u root -- docker info *> $null
            if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        } finally { $ErrorActionPreference = $prev }
        Start-Sleep -Seconds 2
    }
    if (-not $ready) {
        throw "Native dockerd inside $WslDistro did not become reachable within 90 seconds."
    }
    Write-Host "Native Docker Engine inside $WslDistro is online and verified." -ForegroundColor Green

    if ($WriteRuntimeManifest) {
        $ownerSid = $identity.User.Value
        [void](Write-OscarWindowsRuntime -Runtime 'wsl-native' -WslDistro $WslDistro -OwnerSid $ownerSid -InstallDir $resolvedDir)
        $hostPrep = Join-Path $ScriptRoot 'configure-windows-host.ps1'
        if (Test-Path -LiteralPath $hostPrep -PathType Leaf) {
            & $hostPrep -Mode apply -Runtime 'wsl-native'
        }
        Sync-OscarInstalledAgentTasks
    }
    return $resolvedDir
}

function Get-PostgresParitySnapshot([string]$RuntimeMode, [string]$DistroName) {
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    $wslExe = Get-WslBinaryPath
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $pgCid = if ($RuntimeMode -ceq 'wsl-native') {
            $cmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'ps', '--status', 'running', '--quiet', 'postgres')
            $cmdSplatArgs = @($cmd.Arguments)
            ([string](& $cmd.FilePath @cmdSplatArgs 2>$null)).Trim()
        } else {
            ([string](& docker compose --project-name oscar --project-directory $ScriptRoot --env-file $envFile --file $composeFile ps --status running --quiet postgres 2>$null)).Trim()
        }
        if ([string]::IsNullOrWhiteSpace($pgCid)) { return $null }
        $sql = "SELECT pg_database_size('gis')::text, (SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public')::text;"
        $outLine = if ($RuntimeMode -ceq 'wsl-native') {
            ([string]($sql | & $wslExe -d $DistroName -u root -- docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -tA' 2>$null)).Trim()
        } else {
            ([string]($sql | & docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -tA' 2>$null)).Trim()
        }
        if ($outLine -match '^([0-9]+)\|([0-9]+)$') {
            return [pscustomobject]@{
                DatabaseBytes = [long]$Matches[1]
                TableCount    = [int]$Matches[2]
            }
        }
    } catch {} finally { $ErrorActionPreference = $prev }
    return $null
}

function Invoke-QuiesceDockerDesktopForCutover {
    $backup = [ordered]@{
        settingsPath    = ''
        priorAutoStart  = $null
        priorRunKey     = ''
        bootTaskExisted = $false
        autoTaskExisted = $false
    }
    foreach ($tn in @('OSCAR-DockerDesktop-BootStart', 'OSCAR-DockerDesktop-AutoStart')) {
        $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
        if ($null -ne $t) {
            if ($tn -ceq 'OSCAR-DockerDesktop-BootStart') { $backup['bootTaskExisted'] = $true }
            else { $backup['autoTaskExisted'] = $true }
            try { Disable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null } catch {}
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $settingsPath = Join-Path $env:APPDATA 'Docker\settings-store.json'
        if (Test-Path -LiteralPath $settingsPath -PathType Leaf) {
            try {
                $obj = [IO.File]::ReadAllText($settingsPath) | ConvertFrom-Json
                $prop = if ($null -ne $obj.PSObject.Properties['AutoStart']) { 'AutoStart' } elseif ($null -ne $obj.PSObject.Properties['autoStart']) { 'autoStart' } else { 'AutoStart' }
                $backup['settingsPath'] = $settingsPath
                $backup['priorAutoStart'] = if ($null -ne $obj.PSObject.Properties[$prop]) { [bool]$obj.$prop } else { $true }
                if ($null -ne $obj.PSObject.Properties[$prop]) { $obj.$prop = $false }
                else { $obj | Add-Member -NotePropertyName $prop -NotePropertyValue $false }
                $json = ($obj | ConvertTo-Json -Depth 10) + "`n"
                if (Get-Command Write-OscarAtomicUtf8File -ErrorAction SilentlyContinue) {
                    Write-OscarAtomicUtf8File -DestinationPath $settingsPath -Content $json
                } else {
                    [IO.File]::WriteAllText($settingsPath, $json, $Utf8NoBom)
                }
            } catch {}
        }
    }
    try {
        $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        if (Test-Path -LiteralPath $runKey) {
            $props = Get-ItemProperty -LiteralPath $runKey -ErrorAction SilentlyContinue
            if ($null -ne $props -and $null -ne $props.PSObject.Properties['Docker Desktop']) {
                $backup['priorRunKey'] = [string]$props.'Docker Desktop'
                Remove-ItemProperty -LiteralPath $runKey -Name 'Docker Desktop' -ErrorAction SilentlyContinue
            }
        }
    } catch {}
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $wslExe = Get-WslBinaryPath
        & $wslExe --terminate docker-desktop *> $null
        & $wslExe --terminate docker-desktop-data *> $null
        foreach ($pname in @('Docker Desktop', 'com.docker.backend', 'com.docker.proxy')) {
            Get-Process -Name $pname -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        }
        $svc = Get-Service -Name 'com.docker.service' -ErrorAction SilentlyContinue
        if ($null -ne $svc) {
            Set-Service -Name 'com.docker.service' -StartupType Manual -ErrorAction SilentlyContinue
            if ($svc.Status -eq 'Running') { Stop-Service -Name 'com.docker.service' -Force -ErrorAction SilentlyContinue }
        }
    } finally { $ErrorActionPreference = $prev }
    return $backup
}

function Invoke-MigrateFromDockerDesktop {
    $identity = Assert-NonSystemAdministrator
    Assert-ValidDistroName $WslDistro
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf) -or -not (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        throw "OSCAR release directory ($ScriptRoot) must contain initialized .env and compose.yaml before migration."
    }

    $rt = Get-OscarWindowsRuntime
    if ($rt.Runtime -ceq 'wsl-native') {
        throw "Active runtime is already 'wsl-native' ($($rt.WslDistro)). Use -Mode status to inspect."
    }

    $plan = Test-WslMigrationPreFlight -DistroName $WslDistro -TargetInstallDir $InstallDir
    if (-not $plan.Passed) {
        throw ("Migration pre-flight failed:`n - " + ($plan.Issues -join "`n - "))
    }
    foreach ($w in $plan.Warnings) {
        Write-Host "WARNING: $w" -ForegroundColor Yellow
    }

    # Step 1: Provision OSCAR-Linux without switching runtime.json yet.
    $resolvedDir = Invoke-ProvisionWslDistro -WriteRuntimeManifest $false

    $depId = Get-EnvKeyFromFile $envFile 'OSCAR_DEPLOYMENT_ID' ''
    $ver = Get-EnvKeyFromFile $envFile 'OSCAR_VERSION' ''
    if ([string]::IsNullOrWhiteSpace($depId)) { throw 'OSCAR_DEPLOYMENT_ID is missing from .env.' }
    if ([string]::IsNullOrWhiteSpace($ver)) { $ver = Get-EnvKeyFromFile (Join-Path $ScriptRoot '.env.example') 'OSCAR_VERSION' 'local' }

    $sourceParity = Get-PostgresParitySnapshot 'docker-desktop' ''

    # Step 2: Checkpoint PostgreSQL and cleanly stop OSCAR on Docker Desktop.
    Write-Host 'Checkpointing PostgreSQL and stopping OSCAR on Docker Desktop...' -ForegroundColor Cyan
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $pgCid = ([string](& docker compose --project-name oscar --project-directory $ScriptRoot --env-file $envFile --file $composeFile ps --status running --quiet postgres 2>$null)).Trim()
        if (-not [string]::IsNullOrWhiteSpace($pgCid)) {
            'CHECKPOINT;' | & docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -q' *> $null
        }
    } finally { $ErrorActionPreference = $prev }
    $remoteStopScript = Join-Path $ScriptRoot 'oscar-remote-access.ps1'
    if (Test-Path -LiteralPath $remoteStopScript -PathType Leaf) {
        try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $remoteStopScript stop-if-enabled *> $null } catch {}
    }
    & docker compose --project-name oscar --project-directory $ScriptRoot --env-file $envFile --file $composeFile stop
    if ($LASTEXITCODE -ne 0) { throw "Failed stopping OSCAR Compose stack on Docker Desktop (exit $LASTEXITCODE)." }

    # Step 3: Load OSCAR container images into OSCAR-Linux.
    $wslExe = Get-WslBinaryPath
    $offlineTar = Join-Path $ScriptRoot 'offline-images.tar'
    if (Test-Path -LiteralPath $offlineTar -PathType Leaf) {
        Write-Host "Loading bundled offline-images.tar into $WslDistro ..." -ForegroundColor Cyan
        $wslOfflineTar = Convert-WindowsPathToWslPath $offlineTar
        & $wslExe -d $WslDistro -u root -- docker load --input $wslOfflineTar
        if ($LASTEXITCODE -ne 0) { throw "Failed loading offline-images.tar inside $WslDistro (exit $LASTEXITCODE)." }
    } else {
        Write-Host "Streaming local OSCAR images from Docker Desktop to $WslDistro ..." -ForegroundColor Cyan
        $imgList = New-Object 'System.Collections.Generic.List[string]'
        foreach ($img in @(& docker compose --project-name oscar --project-directory $ScriptRoot --env-file $envFile --file $composeFile config --images 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
            [void]$imgList.Add(([string]$img).Trim())
        }
        $prevOptImg = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            foreach ($optImg in @("oscar-tunnel:$ver", "oscar-rpm-proxy:$ver")) {
                & docker image inspect $optImg *> $null
                if ($LASTEXITCODE -eq 0 -and (-not ($imgList -ccontains $optImg))) {
                    [void]$imgList.Add($optImg)
                }
            }
        } finally { $ErrorActionPreference = $prevOptImg }
        foreach ($imgName in $imgList) {
            $imgTrim = ([string]$imgName).Trim()
            $saveRes = Invoke-BinaryStreamTransfer `
                -SrcFileName 'docker' -SrcArguments "save $imgTrim" `
                -DstFileName $wslExe -DstArguments "-d $WslDistro -u root -- docker load"
            if ($saveRes.SourceExitCode -ne 0 -or $saveRes.DestExitCode -ne 0) {
                throw "Failed transferring image $imgTrim into $WslDistro (src=$($saveRes.SourceExitCode), dst=$($saveRes.DestExitCode))."
            }
        }
    }

    # Step 4: Create deployment-labeled volumes in OSCAR-Linux and stream oscar_postgres_data + oscar_oscar_state.
    foreach ($volName in @('oscar_postgres_data', 'oscar_oscar_state')) {
        Write-Host "Migrating Docker volume $volName -> $WslDistro ..." -ForegroundColor Cyan
        $prevV = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { & $wslExe -d $WslDistro -u root -- docker volume rm -f $volName *> $null } finally { $ErrorActionPreference = $prevV }
        & $wslExe -d $WslDistro -u root -- docker volume create --label "com.botts.oscar.deployment-id=$depId" $volName | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Failed creating volume $volName in $WslDistro." }

        $streamRes = Invoke-BinaryStreamTransfer `
            -SrcFileName 'docker' -SrcArguments "run --rm --network none --memory=512m --pids-limit=256 --user 0:0 -v ${volName}:/src:ro --entrypoint tar oscar:$ver -C /src --numeric-owner -cf - ." `
            -DstFileName $wslExe -DstArguments "-d $WslDistro -u root -- docker run --rm -i --network none --memory=512m --pids-limit=256 --user 0:0 -v ${volName}:/dst --entrypoint tar oscar:$ver -C /dst --numeric-owner -xf -"
        if ($streamRes.SourceExitCode -ne 0 -or $streamRes.DestExitCode -ne 0) {
            throw "Failed streaming volume $volName into $WslDistro (src=$($streamRes.SourceExitCode), dst=$($streamRes.DestExitCode); dstErr=$($streamRes.DestStdErr))."
        }
    }

    # Step 5: Conflict-free Docker Desktop quiescence + flip runtime.json atomically.
    Write-Host 'Quiescing Docker Desktop and activating headless OSCAR-Linux runtime...' -ForegroundColor Cyan
    $ddBackup = Invoke-QuiesceDockerDesktopForCutover
    $ownerSid = $identity.User.Value
    [void](Write-OscarWindowsRuntime -Runtime 'wsl-native' -WslDistro $WslDistro -OwnerSid $ownerSid -InstallDir $resolvedDir)

    $hostPrep = Join-Path $ScriptRoot 'configure-windows-host.ps1'
    if (Test-Path -LiteralPath $hostPrep -PathType Leaf) {
        & $hostPrep -Mode apply -Runtime 'wsl-native'
    }
    Sync-OscarInstalledAgentTasks

    # Step 6: Start OSCAR stack inside OSCAR-Linux and verify live health + PostgreSQL parity.
    Write-Host "Starting OSCAR inside $WslDistro ..." -ForegroundColor Cyan
    $upCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300')
    $upCmdSplatArgs = @($upCmd.Arguments)
    & $upCmd.FilePath @upCmdSplatArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Failed starting OSCAR Compose stack inside $WslDistro (exit $LASTEXITCODE). Run '.\oscar-migrate-wsl.ps1 -Mode rollback' to revert to Docker Desktop."
    }

    $targetParity = Get-PostgresParitySnapshot 'wsl-native' $WslDistro
    $parityOk = ($null -ne $targetParity -and $targetParity.DatabaseBytes -gt 0L -and
        ($null -eq $sourceParity -or $targetParity.TableCount -ge $sourceParity.TableCount))

    $stateDoc = [ordered]@{
        schemaVersion       = 1
        migratedAtUtc       = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        wslDistro           = $WslDistro
        installDir          = $resolvedDir
        ownerSid            = $ownerSid
        deploymentId        = $depId
        verified            = $parityOk
        verifiedAtUtc       = if ($parityOk) { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) } else { '' }
        sourceParity        = $sourceParity
        targetParity        = $targetParity
        dockerDesktopBackup = $ddBackup
        reclaimedAtUtc      = ''
    }
    Write-MigrationState $stateDoc

    if (-not $parityOk) {
        throw "PostgreSQL parity verification failed after cutover into $WslDistro. Docker Desktop data is untouched; inspect logs or run '.\oscar-migrate-wsl.ps1 -Mode rollback'."
    }

    # Re-sync optional WireGuard remote-access sidecar and refresh host-health telemetry
    # so the migrated OSCAR-Linux stack comes back online with full parity.
    $remoteAccessScript = Join-Path $ScriptRoot 'oscar-remote-access.ps1'
    if (Test-Path -LiteralPath $remoteAccessScript -PathType Leaf) {
        try {
            & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $remoteAccessScript sync
        } catch {
            Write-Warning "Remote-access tunnel sync reported a warning after migration: $($_.Exception.Message)"
        }
    }
    $hostHealthScript = Join-Path $ScriptRoot 'oscar-host-health.ps1'
    if (Test-Path -LiteralPath $hostHealthScript -PathType Leaf) {
        try {
            & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hostHealthScript snapshot *> $null
        } catch {}
    }

    Write-Host @"

MIGRATION COMPLETE AND VERIFIED:
  Active Runtime: wsl-native ($WslDistro)
  Install Dir:    $resolvedDir
  Archive Root:   Preserved in place on NTFS (zero archive duplication)
  Rollback Ready: Docker Desktop VHDX was NOT deleted.
                  After 24-72 hours of verified operation, optionally reclaim VHDX space with:
                    .\oscar-migrate-wsl.ps1 -Mode reclaim-docker-desktop -Confirm RECLAIM
                  Or revert cleanly at any time beforehand with:
                    .\oscar-migrate-wsl.ps1 -Mode rollback
"@ -ForegroundColor Green
}

function Invoke-PatchOscarLinux {
    [void](Assert-NonSystemAdministrator)
    Assert-ValidDistroName $WslDistro
    $inv = Get-WslDistroInventory
    if (-not $inv.OscarDistroPresent) {
        throw "WSL distro '$WslDistro' is not provisioned. Run '.\oscar-migrate-wsl.ps1 -Mode provision' first."
    }

    $offlineDebWslPath = ''
    if (-not [string]::IsNullOrWhiteSpace($DockerDebDir)) {
        $debFull = [IO.Path]::GetFullPath($DockerDebDir)
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) { Assert-OscarRuntimeNoReparse $debFull }
        if (-not (Test-Path -LiteralPath $debFull -PathType Container)) {
            throw "Specified -DockerDebDir does not exist: $debFull"
        }
        if (Get-Command Convert-WindowsPathToWslPath -ErrorAction SilentlyContinue) {
            $offlineDebWslPath = (Convert-WindowsPathToWslPath $debFull).Replace("'", "'\''")
        }
    }

    $includeDockerFlag = if ($IncludeDocker) { '1' } else { '0' }
    $patchScript = @'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
OFFLINE_DEB_DIR='__OSCAR_OFFLINE_DEB_DIR__'
INCLUDE_DOCKER='__OSCAR_INCLUDE_DOCKER__'

mkdir -p /etc/apt/apt.conf.d
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
chmod 0644 /etc/apt/apt.conf.d/20auto-upgrades

cat >/etc/apt/apt.conf.d/51oscar-unattended-upgrades <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::SyslogEnable "true";
EOF
chmod 0644 /etc/apt/apt.conf.d/51oscar-unattended-upgrades

if [[ -n "$OFFLINE_DEB_DIR" && -d "$OFFLINE_DEB_DIR" ]]; then
    if [[ "$INCLUDE_DOCKER" == "1" ]] || compgen -G "$OFFLINE_DEB_DIR/docker-*.deb" >/dev/null || compgen -G "$OFFLINE_DEB_DIR/containerd.io*.deb" >/dev/null; then
        apt-mark unhold docker-ce docker-ce-cli containerd.io docker-compose-plugin >/dev/null 2>&1 || true
    fi
    dpkg -i "$OFFLINE_DEB_DIR"/*.deb || apt-get install -y -f --no-download
    apt-mark hold docker-ce docker-ce-cli containerd.io >/dev/null 2>&1 || true
    apt-mark hold docker-compose-plugin >/dev/null 2>&1 || true
else
    if [[ "$INCLUDE_DOCKER" == "1" ]]; then
        apt-mark unhold docker-ce docker-ce-cli containerd.io docker-compose-plugin >/dev/null 2>&1 || true
    else
        apt-mark hold docker-ce docker-ce-cli containerd.io >/dev/null 2>&1 || true
        apt-mark hold docker-compose-plugin >/dev/null 2>&1 || true
    fi
    apt-get update -qq
    apt-get upgrade -y -qq
    apt-get autoremove -y -qq || true
    apt-mark hold docker-ce docker-ce-cli containerd.io >/dev/null 2>&1 || true
    apt-mark hold docker-compose-plugin >/dev/null 2>&1 || true
fi

if [[ -f /var/run/reboot-required ]]; then
    echo "OSCAR_PATCH_REBOOT_REQUIRED=1"
else
    echo "OSCAR_PATCH_REBOOT_REQUIRED=0"
fi
'@.Replace('__OSCAR_OFFLINE_DEB_DIR__', $offlineDebWslPath).Replace('__OSCAR_INCLUDE_DOCKER__', $includeDockerFlag)

    Write-Host "Applying Ubuntu security patches inside $WslDistro (includeDocker=$IncludeDocker, offline=$(-not [string]::IsNullOrWhiteSpace($offlineDebWslPath)))..." -ForegroundColor Cyan
    $patchRes = Invoke-WslStdinBash -DistroName $WslDistro -BashScript $patchScript
    if ($patchRes.ExitCode -ne 0) {
        throw "Patching inside $WslDistro failed (exit $($patchRes.ExitCode)): $($patchRes.StdErr)"
    }

    $wslExe = Get-WslBinaryPath
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        & $wslExe -d $WslDistro -u root -- docker info *> $null
        if ($LASTEXITCODE -ne 0) {
            throw "Docker Engine inside $WslDistro did not respond to 'docker info' after patching."
        }
    } finally { $ErrorActionPreference = $prev }

    if ($patchRes.StdOut -match 'OSCAR_PATCH_REBOOT_REQUIRED=1') {
        Write-Host "Patching succeeded. Ubuntu flagged /var/run/reboot-required; schedule a clean WSL restart (.\oscar.bat stop; wsl --terminate $WslDistro; .\oscar.bat start) during a maintenance window." -ForegroundColor Yellow
    } else {
        Write-Host "Patching inside $WslDistro completed cleanly and Docker Engine is healthy (docker-ce/containerd.io held)." -ForegroundColor Green
    }
}

function Invoke-ReclaimDockerDesktop {
    [void](Assert-NonSystemAdministrator)
    $rt = Get-OscarWindowsRuntime
    $state = Read-MigrationState
    $wslExe = Get-WslBinaryPath
    $healthy = $false
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $running = @(& $wslExe -d $rt.WslDistro -u root -- docker ps --quiet --filter 'label=com.docker.compose.project=oscar' --filter 'status=running' 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($LASTEXITCODE -eq 0 -and $running.Count -ge 2) { $healthy = $true }
    } finally { $ErrorActionPreference = $prev }

    $gate = Test-ReclaimGateSatisfied -ConfirmToken $Confirm -ActiveRuntime $rt.Runtime -MigrationState $state -OscarLinuxHealthy $healthy
    if (-not $gate.Allowed) {
        throw $gate.Reason
    }

    $inv = Get-WslDistroInventory
    foreach ($ddDistro in $inv.DockerDesktopDistros) {
        Write-Host "Unregistering retired Docker Desktop WSL distro '$ddDistro'..." -ForegroundColor Yellow
        & $wslExe --terminate $ddDistro *> $null
        & $wslExe --unregister $ddDistro
        if ($LASTEXITCODE -ne 0) {
            throw "Failed unregistering '$ddDistro' (exit $LASTEXITCODE)."
        }
    }
    $state.reclaimedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    Write-MigrationState $state
    Write-Host 'Reclaimed retired Docker Desktop WSL VHDX storage. User WSL distros and OSCAR-Linux were untouched.' -ForegroundColor Green
}

function Invoke-RollbackToDockerDesktop {
    $identity = Assert-NonSystemAdministrator
    $state = Read-MigrationState
    if ($null -ne $state -and $state.PSObject.Properties['reclaimedAtUtc'] -and -not [string]::IsNullOrWhiteSpace([string]$state.reclaimedAtUtc)) {
        throw "Cannot roll back automatically: Docker Desktop VHDX was already reclaimed at $($state.reclaimedAtUtc)."
    }

    $rt = Get-OscarWindowsRuntime
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    if ($rt.Runtime -ceq 'wsl-native' -and (Test-Path -LiteralPath $envFile -PathType Leaf) -and (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        Write-Host "Stopping OSCAR inside $($rt.WslDistro)..." -ForegroundColor Cyan
        $stopCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'stop')
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $stopCmdSplatArgs = @($stopCmd.Arguments); & $stopCmd.FilePath @stopCmdSplatArgs *> $null } finally { $ErrorActionPreference = $prev }
    }

    try { Disable-ScheduledTask -TaskName 'OSCAR-WSL-BootStart' -ErrorAction SilentlyContinue | Out-Null } catch {}

    [void](Write-OscarWindowsRuntime -Runtime 'docker-desktop' -WslDistro $rt.WslDistro -OwnerSid $identity.User.Value -InstallDir $rt.InstallDir)

    if ($null -ne $state -and $state.PSObject.Properties['dockerDesktopBackup'] -and $null -ne $state.dockerDesktopBackup) {
        $b = $state.dockerDesktopBackup
        if ($b.PSObject.Properties['settingsPath'] -and -not [string]::IsNullOrWhiteSpace([string]$b.settingsPath) -and (Test-Path -LiteralPath ([string]$b.settingsPath) -PathType Leaf)) {
            try {
                $obj = [IO.File]::ReadAllText([string]$b.settingsPath) | ConvertFrom-Json
                $prop = if ($null -ne $obj.PSObject.Properties['AutoStart']) { 'AutoStart' } elseif ($null -ne $obj.PSObject.Properties['autoStart']) { 'autoStart' } else { 'AutoStart' }
                $val = if ($null -ne $b.priorAutoStart) { [bool]$b.priorAutoStart } else { $true }
                if ($null -ne $obj.PSObject.Properties[$prop]) { $obj.$prop = $val } else { $obj | Add-Member -NotePropertyName $prop -NotePropertyValue $val }
                Write-OscarAtomicUtf8File -DestinationPath ([string]$b.settingsPath) -Content (($obj | ConvertTo-Json -Depth 10) + "`n")
            } catch {}
        }
        if ($b.PSObject.Properties['priorRunKey'] -and -not [string]::IsNullOrWhiteSpace([string]$b.priorRunKey)) {
            try { Set-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Docker Desktop' -Value ([string]$b.priorRunKey) } catch {}
        }
    }
    foreach ($tn in @('OSCAR-DockerDesktop-BootStart', 'OSCAR-DockerDesktop-AutoStart')) {
        try { Enable-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue | Out-Null } catch {}
    }
    $svc = Get-Service -Name 'com.docker.service' -ErrorAction SilentlyContinue
    if ($null -ne $svc) {
        Set-Service -Name 'com.docker.service' -StartupType Automatic -ErrorAction SilentlyContinue
        if ($svc.Status -ne 'Running') { Start-Service -Name 'com.docker.service' -ErrorAction SilentlyContinue }
    }
    $hostPrep = Join-Path $ScriptRoot 'configure-windows-host.ps1'
    if (Test-Path -LiteralPath $hostPrep -PathType Leaf) {
        & $hostPrep -Mode apply -Runtime 'docker-desktop'
    }
    Sync-OscarInstalledAgentTasks
    Write-Host 'Rolled back Windows runtime manifest and boot tasks to docker-desktop. Start OSCAR with .\oscar.bat start.' -ForegroundColor Green
}

function Invoke-StatusView {
    $rt = if (Get-Command Get-OscarWindowsRuntime -ErrorAction SilentlyContinue) { Get-OscarWindowsRuntime } else { $null }
    $vhdx = if (Get-Command Get-OscarActiveVhdxInfo -ErrorAction SilentlyContinue -and $null -ne $rt) {
        Get-OscarActiveVhdxInfo -Runtime $rt.Runtime -WslDistro $rt.WslDistro -OwnerSid $rt.OwnerSid
    } else { $null }
    $inv = Get-WslDistroInventory
    $state = Read-MigrationState
    $statusObj = [ordered]@{
        activeRuntime        = if ($null -ne $rt) { $rt.Runtime } else { 'docker-desktop' }
        wslDistro            = if ($null -ne $rt) { $rt.WslDistro } else { 'OSCAR-Linux' }
        ownerSid             = if ($null -ne $rt) { $rt.OwnerSid } else { '' }
        manifestPath         = if ($null -ne $rt) { $rt.ManifestPath } else { '' }
        manifestPresent      = if ($null -ne $rt) { [bool]$rt.ManifestPresent } else { $false }
        oscarDistroPresent   = [bool]$inv.OscarDistroPresent
        dockerDesktopDistros = @($inv.DockerDesktopDistros)
        userDistros          = @($inv.UserDistros)
        activeVhdxPath       = if ($null -ne $vhdx) { $vhdx.Path } else { '' }
        activeVhdxBytes      = if ($null -ne $vhdx) { $vhdx.SizeBytes } else { $null }
        activeVhdxSparse     = if ($null -ne $vhdx) { $vhdx.Sparse } else { $null }
        migrationVerified    = if ($null -ne $state -and $state.PSObject.Properties['verified']) { [bool]$state.verified } else { $false }
        reclaimedAtUtc       = if ($null -ne $state -and $state.PSObject.Properties['reclaimedAtUtc']) { [string]$state.reclaimedAtUtc } else { '' }
    }
    if ($Json) {
        ($statusObj | ConvertTo-Json -Depth 6) | Write-Output
        return
    }
    Write-Host "`n== OSCAR Windows Container Runtime Status ==" -ForegroundColor Cyan
    Write-Host "Active Runtime:      $($statusObj.activeRuntime)"
    Write-Host "WSL Distro:          $($statusObj.wslDistro) (present=$($statusObj.oscarDistroPresent))"
    Write-Host "Runtime Manifest:    $($statusObj.manifestPath) (present=$($statusObj.manifestPresent))"
    if (-not [string]::IsNullOrWhiteSpace($statusObj.activeVhdxPath)) {
        $gb = if ($null -ne $statusObj.activeVhdxBytes) { [Math]::Round([double]$statusObj.activeVhdxBytes / 1GB, 2) } else { 0 }
        Write-Host "Active VHDX:         $($statusObj.activeVhdxPath) (${gb} GiB, sparse=$($statusObj.activeVhdxSparse))"
    }
    Write-Host "User WSL Distros:    $(if ($statusObj.userDistros.Count -gt 0) { $statusObj.userDistros -join ', ' } else { 'none' })"
    Write-Host "Migration Verified:  $($statusObj.migrationVerified)"
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        switch ($Mode) {
            'help' { Show-MigrateWslHelp; exit 0 }
            'status' { Invoke-StatusView; exit 0 }
            'plan' {
                $planObj = Test-WslMigrationPreFlight -DistroName $WslDistro -TargetInstallDir $InstallDir
                if ($Json) {
                    ($planObj | ConvertTo-Json -Depth 6) | Write-Output
                } else {
                    Write-Host "`n== OSCAR Headless WSL 2 Migration Plan ==" -ForegroundColor Cyan
                    Write-Host "Pre-Flight Passed:   $($planObj.Passed)"
                    Write-Host "Active Runtime:      $($planObj.ActiveRuntime)"
                    Write-Host "WSL Version:         $($planObj.WslVersion) (meets >=2.0: $($planObj.WslMeetsMinimum))"
                    Write-Host "Target Distro:       $($planObj.TargetDistro) (exists=$($planObj.OscarDistroExists))"
                    Write-Host "Target Install Dir:  $($planObj.TargetInstallDir)"
                    Write-Host "Network Mode:        $($planObj.RecommendedNetworkMode)"
                    Write-Host "Free Space:          $([Math]::Round($planObj.AvailableFreeBytes / 1GB, 2)) GiB (required >= $([Math]::Round($planObj.RequiredFreeBytes / 1GB, 2)) GiB)"
                    Write-Host "User WSL Distros:    $(if ($planObj.UserDistros.Count -gt 0) { $planObj.UserDistros -join ', ' } else { 'none' })"
                    foreach ($w in $planObj.Warnings) { Write-Host "WARNING: $w" -ForegroundColor Yellow }
                    foreach ($iss in $planObj.Issues) { Write-Host "ISSUE:   $iss" -ForegroundColor Red }
                }
                if (-not $planObj.Passed) { exit 1 }
                exit 0
            }
            'provision' {
                [void](Invoke-ProvisionWslDistro -WriteRuntimeManifest $true)
                exit 0
            }
            'migrate' {
                Invoke-MigrateFromDockerDesktop
                exit 0
            }
            'patch' {
                Invoke-PatchOscarLinux
                exit 0
            }
            'reclaim-docker-desktop' {
                Invoke-ReclaimDockerDesktop
                exit 0
            }
            'rollback' {
                Invoke-RollbackToDockerDesktop
                exit 0
            }
        }
    } catch {
        Write-Error $_.Exception.Message
        exit 1
    }
}
