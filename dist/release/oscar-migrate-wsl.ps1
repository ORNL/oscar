[CmdletBinding()]
param(
    [ValidateSet('plan', 'provision', 'migrate', 'compact', 'patch', 'restart-guest', 'reclaim-docker-desktop', 'rollback', 'status', 'help')]
    [string]$Mode = 'status',
    [string]$WslDistro = 'OSCAR-Linux',
    [string]$InstallDir = '',
    [string]$RootfsTarPath = '',
    [string]$RootfsSha256 = '',
    [string]$DockerDebDir = '',
    [string]$Confirm = '',
    [ValidateRange(0, 3600)]
    [int]$WaitForIdleSeconds = 0,
    [string]$CancelFile = '',
    [string]$ProgressFile = '',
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
  .\oscar-migrate-wsl.ps1 -Mode compact -Confirm COMPACT [-WaitForIdleSeconds 0..3600] [-WslDistro OSCAR-Linux] [-Json]
  .\oscar-migrate-wsl.ps1 -Mode patch [-WslDistro OSCAR-Linux] [-IncludeDocker] [-DockerDebDir DIR]
  .\oscar-migrate-wsl.ps1 -Mode restart-guest [-WaitForIdleSeconds 0..3600] [-WslDistro OSCAR-Linux] [-Json]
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
                         package hold, admin-only ACLs, and a safe non-sparse dynamic
                         ext4.vhdx, and write runtime.json (wsl-native).
  migrate                Cleanly checkpoint and migrate an existing Docker Desktop OSCAR
                         deployment to headless OSCAR-Linux with verification parity checks
                         and conflict-free Docker Desktop quiescence (non-destructive; keeps
                         Docker Desktop VHDX intact for rollback until reclaimed).
  compact                Explicit operator-only maintenance compaction of the active OSCAR
                         WSL 2 VHDX on AC power. Requires -Confirm COMPACT, enforces the
                         UPS/AC power gate and deployment lock, runs PostgreSQL CHECKPOINT,
                         stops OSCAR cleanly, runs on-demand fstrim, compacts the VHDX,
                         restarts OSCAR, and verifies /healthz and PostgreSQL parity.
  patch                  Apply Ubuntu security updates inside OSCAR-Linux (online APT or
                         offline -DockerDebDir). Docker Engine packages stay held unless
                         -IncludeDocker is explicitly passed during a maintenance window.
  reclaim-docker-desktop Verification-gated reclamation of retired Docker Desktop VHDX space.
                         Requires -Confirm RECLAIM, verified migration receipt, and healthy
                         OSCAR-Linux containers. Never touches unrelated user WSL distros.
  rollback               Revert runtime.json and boot tasks back to Docker Desktop before
                         reclamation has been run.
  status                 Display active Windows runtime, distro state, VHDX size/mode,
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

function Get-OscarWslOwnerAccountSummary([string]$AccountName = '', [string]$SidValue = '') {
    $resolvedName = $AccountName
    $resolvedSid = $SidValue
    if ([string]::IsNullOrWhiteSpace($resolvedName) -or [string]::IsNullOrWhiteSpace($resolvedSid)) {
        try {
            $id = [Security.Principal.WindowsIdentity]::GetCurrent()
            if ([string]::IsNullOrWhiteSpace($resolvedName) -and -not [string]::IsNullOrWhiteSpace($id.Name)) {
                $resolvedName = [string]$id.Name
            }
            if ([string]::IsNullOrWhiteSpace($resolvedSid) -and $null -ne $id.User) {
                $resolvedSid = [string]$id.User.Value
            }
        } catch {}
    }
    $isCloud = $false
    if (-not [string]::IsNullOrWhiteSpace($resolvedName)) {
        if ($resolvedName -match '^(MicrosoftAccount|AzureAD)\\') {
            $isCloud = $true
        }
    }
    $guidance = 'Use a dedicated local Administrator service account (for example oscar-svc) for OSCAR-Linux and sign daily operators into a separate Standard (non-admin) Windows account.'
    return [pscustomobject]@{
        AccountName        = $resolvedName
        Sid                = $resolvedSid
        IsCloudInteractive = $isCloud
        Guidance           = $guidance
    }
}

function Write-OscarWslOwnerAccountSecurityNotice([object]$Identity = $null) {
    $acctName = if ($null -ne $Identity -and -not [string]::IsNullOrWhiteSpace([string]$Identity.Name)) { [string]$Identity.Name } else { '' }
    $sidVal = if ($null -ne $Identity -and $null -ne $Identity.User) { [string]$Identity.User.Value } else { '' }
    $summary = Get-OscarWslOwnerAccountSummary -AccountName $acctName -SidValue $sidVal
    Write-Host ''
    Write-Host '== Windows wsl-native Security & Maintenance Notice ==' -ForegroundColor Cyan
    Write-Host "Owning Account:      $($summary.AccountName) ($($summary.Sid))"
    Write-Host 'Security Posture:    WSL 2 distros are registered per Windows user SID. Any unelevated process under this account can invoke wsl.exe -d OSCAR-Linux -u root without a UAC prompt.'
    Write-Host "Recommendation:      $($summary.Guidance)"
    Write-Host 'Ongoing Maintenance: Enable BitLocker, run wsl --update and oscar-migrate-wsl.ps1 -Mode patch -IncludeDocker quarterly, and keep this owning Administrator account active.'
    if ($summary.IsCloudInteractive) {
        Write-Host "WARNING: '$($summary.AccountName)' appears to be a cloud/interactive user account rather than a dedicated local Administrator service account." -ForegroundColor Yellow
    }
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
    $timedOut = $false
    $listFailed = $false
    if ($null -ne $RawNames) {
        foreach ($r in $RawNames) {
            $clean = ([string]$r).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim()
            if (-not [string]::IsNullOrWhiteSpace($clean)) { [void]$names.Add($clean) }
        }
    } else {
        $wslExe = Get-WslBinaryPath
        if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
            $listRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--list', '--quiet') -TimeoutMs 15000
            $timedOut = [bool]$listRes.TimedOut
            $listFailed = ($listRes.TimedOut -or $listRes.ExitCode -ne 0)
            if ((-not $listRes.TimedOut) -and ($listRes.ExitCode -eq 0)) {
                foreach ($r in ([string]$listRes.StdOut -split "`r?`n")) {
                    $clean = ([string]$r).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim()
                    if (-not [string]::IsNullOrWhiteSpace($clean)) { [void]$names.Add($clean) }
                }
            }
        } else {
            $prev = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $raw = @(& $wslExe --list --quiet 2>$null)
                if ($LASTEXITCODE -eq 0) {
                    foreach ($r in $raw) {
                        $clean = ([string]$r).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim()
                        if (-not [string]::IsNullOrWhiteSpace($clean)) { [void]$names.Add($clean) }
                    }
                } else {
                    $listFailed = $true
                }
            } catch { $listFailed = $true } finally { $ErrorActionPreference = $prev }
        }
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
        TimedOut             = $timedOut
        ListFailed           = $listFailed
    }
}

function Get-WslVersionInfo {
    $wslExe = Get-WslBinaryPath
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $joined = ''
        if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
            $verRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--version') -TimeoutMs 15000
            if ($verRes.TimedOut -or $verRes.ExitCode -ne 0) {
                return [pscustomobject]@{ Available = $false; VersionString = ''; Major = 0; Minor = 0; MeetsMinimum = $false }
            }
            $joined = ([string]$verRes.StdOut).Replace([string][char]0, '').Replace([string][char]0xFEFF, '')
        } else {
            $out = @(& $wslExe --version 2>$null)
            if ($LASTEXITCODE -ne 0) {
                return [pscustomobject]@{ Available = $false; VersionString = ''; Major = 0; Minor = 0; MeetsMinimum = $false }
            }
            $joined = ($out | ForEach-Object { ([string]$_).Replace([string][char]0, '').Replace([string][char]0xFEFF, '') }) -join "`n"
        }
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

function Get-VolumeEstimateProbeScript([int]$TimeoutSeconds = 5) {
    $t = [Math]::Max(1, [Math]::Min(60, $TimeoutSeconds))
    return (@"
out=`$(timeout -k 2 $t du -sb /data 2>/dev/null || true)
val=`$(printf '%s\n' "`$out" | awk 'NR==1 {print `$1}')
case "`$val" in
    ''|*[!0-9]*)
        dfval=`$(df -B1 -P /data 2>/dev/null | awk 'NR==2 {print `$3}')
        printf 'DF_UPPER:%s\n' "`$dfval"
        ;;
    *)
        printf 'EXACT:%s\n' "`$val"
        ;;
esac
"@).Replace("`r`n", "`n") + "`n"
}

function Format-TrimmedOutput($RawOutput) {
    if ($null -eq $RawOutput) { return '' }
    return ((@($RawOutput) -join "`n").Replace([string][char]0, '').Trim())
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
        $probeScript = Get-VolumeEstimateProbeScript $PerVolumeDuTimeoutSeconds
        foreach ($vol in @('oscar_postgres_data', 'oscar_oscar_state')) {
            & docker volume inspect $vol *> $null
            if ($LASTEXITCODE -ne 0) { continue }
            $probeOut = ''
            if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
                $dockerExe = (Get-Command docker -ErrorAction SilentlyContinue).Source
                if ([string]::IsNullOrWhiteSpace($dockerExe)) { $dockerExe = 'docker' }
                $res = Invoke-OscarProcessDirect -FileName $dockerExe -Arguments @(
                    'run', '--rm', '-i', '--network', 'none', '--memory=256m', '--pids-limit=128',
                    '--user', '0:0', '-v', "${vol}:/data:ro", '--entrypoint', 'sh', "oscar:$ver", '-s'
                ) -StdinText $probeScript -TimeoutMs (([Math]::Max(5, $PerVolumeDuTimeoutSeconds) + 20) * 1000)
                if (-not $res.TimedOut -and $res.ExitCode -eq 0) {
                    $probeOut = ([string]$res.StdOut).Trim()
                }
            } else {
                $probeOut = Format-TrimmedOutput ($probeScript | & docker run --rm -i --network none --memory=256m --pids-limit=128 --user 0:0 -v "${vol}:/data:ro" --entrypoint sh "oscar:$ver" -s 2>$null)
                if ($LASTEXITCODE -ne 0) { $probeOut = '' }
            }
            if ($probeOut -cmatch '^EXACT:([0-9]+)$') {
                $total += [long]$Matches[1]
            } elseif ($probeOut -cmatch '^DF_UPPER:([0-9]+)$') {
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
    $stdout = ($proc.StandardOutput.ReadToEnd()).Replace([string][char]0, '')
    $stderr = ($proc.StandardError.ReadToEnd()).Replace([string][char]0, '')
    $proc.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
}

function Invoke-DefragmentRunningWslKernel {
    param([bool]$DropFileCache = $false)
    # Long-running WSL 2 VMs or multi-GiB tar/image transfers can fragment order-7 (512 KiB)
    # blocks, causing vmbus_alloc_ring / Wsl/Service/0x8007274c on new wsl.exe invocations.
    # Reclaim slab caches (echo 2 when live; echo 3 only when OSCAR/PostgreSQL are stopped)
    # and compact kernel memory via any already-running distro.
    $wslExe = Get-WslBinaryPath
    $hasDirect = [bool](Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $runningDistros = @()
        if ($hasDirect) {
            $listRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--list', '--running', '--quiet') -TimeoutMs 15000
            if ($listRes.TimedOut -or $listRes.ExitCode -ne 0) { return }
            $runningDistros = @(([string]$listRes.StdOut -split "`r?`n") | ForEach-Object { ([string]$_).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        } else {
            $runningRaw = @(& $wslExe --list --running --quiet 2>$null)
            if ($LASTEXITCODE -ne 0) { return }
            $runningDistros = @($runningRaw | ForEach-Object { ([string]$_).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
        if ($runningDistros.Count -eq 0) { return }
        $dropLevel = if ($DropFileCache) { '3' } else { '2' }
        $cmd = "sysctl -w vm.min_free_kbytes=131072 >/dev/null 2>&1 || true; sysctl -w vm.watermark_scale_factor=200 >/dev/null 2>&1 || true; sysctl -w vm.compaction_proactiveness=40 >/dev/null 2>&1 || true; echo $dropLevel >/proc/sys/vm/drop_caches 2>/dev/null || true; echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true`n"
        foreach ($probeDistro in $runningDistros) {
            if ($hasDirect) {
                $dfRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $probeDistro, '-u', 'root', '--', 'sh', '-s') -StdinText $cmd -TimeoutMs 30000
                if ((-not $dfRes.TimedOut) -and ($dfRes.ExitCode -eq 0)) { break }
            } else {
                $cmd | & $wslExe -d $probeDistro -u root -- sh -s *> $null
                if ($LASTEXITCODE -eq 0) { break }
            }
        }
    } catch {} finally { $ErrorActionPreference = $prev }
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

function Convert-WebResponseContentToUtf8Text($RawContent) {
    if ($null -eq $RawContent) { return '' }
    if ($RawContent -is [byte[]]) {
        return [Text.Encoding]::UTF8.GetString($RawContent)
    }
    return [string]$RawContent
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
            $wsl2Map = [ordered]@{ memory = '8GB'; processors = '4'; swap = '2GB'; vmIdleTimeout = '-1' }
            if ($osBuild -ge 22621) { $wsl2Map['networkingMode'] = 'mirrored' }
            $merged = Merge-WslConfigIniContent -ExistingContent $existing -Wsl2Values $wsl2Map -ExperimentalValues ([ordered]@{ autoMemoryReclaim = 'gradual' }) -RemoveExperimentalKeys @('sparseVhd')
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
            $sumsText = Convert-WebResponseContentToUtf8Text $sumsResp.Content
            $expectedHash = Parse-UbuntuWslSha256Sums -SumsContent $sumsText -ExpectedFileName $DefaultUbuntuRootfsFileName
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

function Get-OscarManagedAgentTaskNames {
    return @(
        'OSCAR-HostAdminAgent', 'OSCAR-Host-Health-Monitor', 'OSCAR-HostHealth',
        'OSCAR-SandboxAgent', 'OSCAR-Sandbox-Expiry',
        'OSCAR-UpdateAgent', 'OSCAR-SystemUpdateAgent',
        'OSCAR-UPS-Monitor', 'OSCAR-UsbBackupAgent', 'OSCAR-ContinualBackup',
        'OSCAR-Maintenance-Worker'
    )
}

function Sync-OscarInstalledAgentTasks {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return }
    if (-not (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue)) { return }
    $principal = Get-OscarAgentTaskPrincipal
    $longRunningWatchers = @('OSCAR-HostAdminAgent', 'OSCAR-SandboxAgent', 'OSCAR-UPS-Monitor', 'OSCAR-UsbBackupAgent')
    $allTasks = @(Get-OscarManagedAgentTaskNames)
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
    if (Get-Command Install-OscarMaintenanceWorkerTask -ErrorAction SilentlyContinue) {
        try { [void](Install-OscarMaintenanceWorkerTask -ReleaseDir $ScriptRoot) } catch {}
    }
    if (Get-Command Install-OscarMaintenanceShortcut -ErrorAction SilentlyContinue) {
        try { [void](Install-OscarMaintenanceShortcut -ReleaseDir $ScriptRoot) } catch {}
    }
}

function Invoke-ProvisionWslDistro([bool]$WriteRuntimeManifest = $true) {
    $identity = Assert-NonSystemAdministrator
    Write-OscarWslOwnerAccountSecurityNotice -Identity $identity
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

    # CRITICAL: Strip any unsafe sparseVhd=true from .wslconfig BEFORE wsl --import so
    # WSL 2.5.6+/2.7.x creates a safe non-sparse dynamic ext4.vhdx without --allow-unsafe.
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
        $importRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('--import', $WslDistro, $resolvedDir, $rootfsTar, '--version', '2') -PassThruOutput
        if ($importRes.ExitCode -ne 0) {
            throw "wsl --import $WslDistro failed with exit code $($importRes.ExitCode)."
        }
        Protect-AdminOnlyPath -TargetPath $resolvedDir -IsDirectory $true -OwnerSid $ownerSid
        if (Test-Path -LiteralPath $vhdxPath -PathType Leaf) {
            Protect-AdminOnlyPath -TargetPath $vhdxPath -IsDirectory $false -OwnerSid $ownerSid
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
vm.min_free_kbytes=131072
vm.watermark_scale_factor=200
vm.compaction_proactiveness=40
EOF

mkdir -p /usr/local/sbin /etc/systemd/system
cat >/usr/local/sbin/oscar-wsl-mem-maintenance <<'EOF'
#!/bin/sh
set -u
sysctl -w vm.vfs_cache_pressure=200 >/dev/null 2>&1 || true
sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
sysctl -w vm.min_free_kbytes=131072 >/dev/null 2>&1 || true
sysctl -w vm.watermark_scale_factor=200 >/dev/null 2>&1 || true
sysctl -w vm.compaction_proactiveness=40 >/dev/null 2>&1 || true
if command -v flock >/dev/null 2>&1 && [ -d /run ] && [ -w /run ]; then
    exec 9>/run/oscar-wsl-mem-maintenance.lock
    flock -n 9 || exit 0
fi
min_hi_order="${OSCAR_WSL_MIN_HIGH_ORDER:-32}"
case "$min_hi_order" in ''|*[!0-9]*) min_hi_order=32 ;; esac
if [ "${#min_hi_order}" -gt 4 ]; then
    min_hi_order=32
else
    min_hi_order="${min_hi_order#"${min_hi_order%%[!0]*}"}"
    [ -n "$min_hi_order" ] || min_hi_order=32
fi
if [ "$min_hi_order" -lt 16 ] || [ "$min_hi_order" -gt 256 ]; then min_hi_order=32; fi
sreclaim_kb=$(awk '/^SReclaimable:/ { print int($2 + 0); exit }' /proc/meminfo 2>/dev/null || echo 0)
hi_order=$(awk '$4 == "Normal" { n += $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print int((has_n ? n : t) + 0) }' /proc/buddyinfo 2>/dev/null || echo "$min_hi_order")
if [ "${sreclaim_kb:-0}" -gt 2097152 ] || [ "${hi_order:-$min_hi_order}" -lt "$min_hi_order" ]; then
    [ -w /proc/sys/vm/drop_caches ] && echo 2 >/proc/sys/vm/drop_caches 2>/dev/null || true
    [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
    hi_after=$(awk '$4 == "Normal" { n += $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print int((has_n ? n : t) + 0) }' /proc/buddyinfo 2>/dev/null || echo "$min_hi_order")
    if [ "${hi_after:-$min_hi_order}" -lt "$min_hi_order" ]; then
        clean_file_kb=$(awk '/^Cached:/ { c = $2 } /^Buffers:/ { b = $2 } /^Shmem:/ { s = $2 } /^Dirty:/ { d = $2 } /^Writeback:/ { w = $2 } END { v = c + b - s - d - w; print int(v > 0 ? v : 0) }' /proc/meminfo 2>/dev/null || echo 0)
        now_s=$(date +%s 2>/dev/null || echo 0)
        case "$now_s" in ''|*[!0-9]*) now_s=0 ;; esac
        if [ "${#now_s}" -gt 12 ]; then
            now_s=0
        else
            now_s="${now_s#"${now_s%%[!0]*}"}"
            [ -n "$now_s" ] || now_s=0
        fi
        last_drop=0
        [ -f /run/oscar-wsl-pagecache-drop.ts ] && last_drop=$(tr -d '\r\n' </run/oscar-wsl-pagecache-drop.ts 2>/dev/null || echo 0)
        case "$last_drop" in ''|*[!0-9]*) last_drop=0 ;; esac
        if [ "${#last_drop}" -gt 12 ]; then
            last_drop=0
        else
            last_drop="${last_drop#"${last_drop%%[!0]*}"}"
            [ -n "$last_drop" ] || last_drop=0
        fi
        if [ "$last_drop" -gt "$now_s" ]; then last_drop=0; fi
        if [ "${clean_file_kb:-0}" -ge 524288 ] && [ $((now_s - last_drop)) -ge 3600 ]; then
            [ -w /proc/sys/vm/drop_caches ] && echo 1 >/proc/sys/vm/drop_caches 2>/dev/null || true
            [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
            ts_tmp="/run/oscar-wsl-pagecache-drop.ts.$$"
            if printf '%s\n' "$now_s" >"$ts_tmp" 2>/dev/null; then
                mv -f "$ts_tmp" /run/oscar-wsl-pagecache-drop.ts 2>/dev/null || rm -f "$ts_tmp" 2>/dev/null || true
            fi
        fi
    fi
fi
exit 0
EOF
chmod 0755 /usr/local/sbin/oscar-wsl-mem-maintenance

cat >/etc/systemd/system/oscar-wsl-mem-maintenance.service <<'EOF'
[Unit]
Description=OSCAR WSL 2 slab reclaim and contiguous-memory compaction

[Service]
Type=oneshot
TimeoutStartSec=120
ExecStart=/usr/local/sbin/oscar-wsl-mem-maintenance
EOF

cat >/etc/systemd/system/oscar-wsl-mem-maintenance.timer <<'EOF'
[Unit]
Description=Run OSCAR WSL 2 slab reclaim and compaction every 5 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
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
systemctl disable --now fstrim.timer >/dev/null 2>&1 || true
systemctl mask --now wsl-pro.service >/dev/null 2>&1 || true
systemctl enable apt-daily.timer apt-daily-upgrade.timer oscar-wsl-mem-maintenance.timer >/dev/null 2>&1 || true
'@.Replace('__OSCAR_OFFLINE_DEB_DIR__', $offlineDebWslPath).Replace('__OSCAR_DOCKER_GPG_FPR__', $DockerAptGpgFingerprint)

    Write-Host "Configuring systemd, sysctl, and native docker-ce inside $WslDistro ..." -ForegroundColor Cyan
    Invoke-DefragmentRunningWslKernel
    $bootRes = Invoke-WslStdinBash -DistroName $WslDistro -BashScript $bootstrapScript
    if ($bootRes.ExitCode -ne 0) {
        $detail = (@($bootRes.StdErr.Trim(), $bootRes.StdOut.Trim()) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' | '
        throw "Failed provisioning Docker Engine inside $WslDistro (exit $($bootRes.ExitCode)): $detail"
    }

    # Restart distro once so systemd activates /etc/wsl.conf cleanly.
    [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('--terminate', $WslDistro) -Quiet)
    Start-Sleep -Seconds 2
    [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'systemctl', 'start', 'docker') -Quiet)

    $ready = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while ([DateTime]::UtcNow -lt $deadline) {
        $infoRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'docker', 'info') -Quiet
        if ($infoRes.ExitCode -eq 0) { $ready = $true; break }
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
            Format-TrimmedOutput (& $cmd.FilePath @cmdSplatArgs 2>$null)
        } else {
            Format-TrimmedOutput (& docker compose --project-name oscar --project-directory $ScriptRoot --env-file $envFile --file $composeFile ps --status running --quiet postgres 2>$null)
        }
        if ([string]::IsNullOrWhiteSpace($pgCid)) { return $null }
        $sql = "SELECT pg_database_size('gis')::text, (SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public')::text;"
        $outLine = if ($RuntimeMode -ceq 'wsl-native') {
            Format-TrimmedOutput ($sql | & $wslExe -d $DistroName -u root -- docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -tA' 2>$null)
        } else {
            Format-TrimmedOutput ($sql | & docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -tA' 2>$null)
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

function Reset-WslVmIfIdleAfterCutover([string]$DistroName) {
    $wslExe = Get-WslBinaryPath
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if (Get-Command Stop-OscarWslKeepalive -ErrorAction SilentlyContinue) {
            [void](Stop-OscarWslKeepalive -SetPause $true)
        }
        & $wslExe --terminate $DistroName *> $null
        Start-Sleep -Seconds 2
        $runningRaw = & $wslExe --list --running --quiet 2>$null
        $running = @()
        foreach ($line in @($runningRaw)) {
            $clean = ([string]$line).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim()
            if (-not [string]::IsNullOrWhiteSpace($clean)) {
                $running += $clean
            }
        }
        if ($running.Count -eq 0) {
            Write-Host 'Resetting idle WSL 2 VM so updated .wslconfig and unfragmented kernel memory take effect immediately...' -ForegroundColor Cyan
            & $wslExe --shutdown *> $null
            for ($i = 0; $i -lt 12; $i++) {
                $vm = Get-Process -Name 'vmmemWSL' -ErrorAction SilentlyContinue
                if ($null -eq $vm) { break }
                Start-Sleep -Seconds 1
            }
        }
    } finally { $ErrorActionPreference = $prev }
}

function Wait-WslDockerEngineReady([string]$DistroName, [int]$TimeoutSeconds = 60) {
    $wslExe = Get-WslBinaryPath
    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(10, $TimeoutSeconds))
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        while ([DateTime]::UtcNow -lt $deadline) {
            & $wslExe -d $DistroName -u root -- docker info *> $null
            if ($LASTEXITCODE -eq 0) { return }
            Start-Sleep -Seconds 2
        }
    } finally { $ErrorActionPreference = $prev }
    throw "Docker Engine inside WSL 2 distro '$DistroName' did not become ready within ${TimeoutSeconds}s."
}

function Invoke-MigrateFromDockerDesktop {
    $identity = Assert-NonSystemAdministrator
    Write-OscarWslOwnerAccountSecurityNotice -Identity $identity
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

    # Refuse to interrupt an in-flight USB backup container on Docker Desktop.
    $prevUsb = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $activeUsb = @(& docker ps --quiet --filter 'label=com.docker.compose.project=oscar-usb-backup' --filter 'status=running' 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($LASTEXITCODE -eq 0 -and $activeUsb.Count -gt 0) {
            throw "An OSCAR USB backup container ($($activeUsb -join ', ')) is currently running on Docker Desktop. Wait for the backup to complete before running -Mode migrate."
        }
    } finally { $ErrorActionPreference = $prevUsb }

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
        $pgCid = Format-TrimmedOutput (& docker compose --project-name oscar --project-directory $ScriptRoot --env-file $envFile --file $composeFile ps --status running --quiet postgres 2>$null)
        if (-not [string]::IsNullOrWhiteSpace($pgCid)) {
            'CHECKPOINT;' | & docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -q' *> $null
        }
    } finally { $ErrorActionPreference = $prev }
    if (Get-Command Invoke-OscarCtl -ErrorAction SilentlyContinue) {
        try { [void](Invoke-OscarCtl -ReleaseDir $ScriptRoot -Arguments @('remote-access', 'stop-if-enabled', '--dir', $ScriptRoot) -IgnoreErrors) } catch {}
    }
    & docker compose --project-name oscar --project-directory $ScriptRoot --env-file $envFile --file $composeFile stop
    if ($LASTEXITCODE -ne 0) { throw "Failed stopping OSCAR Compose stack on Docker Desktop (exit $LASTEXITCODE)." }

    # Step 3: Load OSCAR container images into OSCAR-Linux.
    $wslExe = Get-WslBinaryPath
    $offlineTar = Join-Path $ScriptRoot 'offline-images.tar'
    if (Test-Path -LiteralPath $offlineTar -PathType Leaf) {
        Write-Host "Loading bundled offline-images.tar into $WslDistro ..." -ForegroundColor Cyan
        $wslOfflineTar = Convert-WindowsPathToWslPath $offlineTar
        $loadRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'docker', 'load', '--input', $wslOfflineTar) -PassThruOutput
        if ($loadRes.ExitCode -ne 0) { throw "Failed loading offline-images.tar inside $WslDistro (exit $($loadRes.ExitCode))." }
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
        Invoke-DefragmentRunningWslKernel -DropFileCache $true
        $missingImgs = New-Object 'System.Collections.Generic.List[string]'
        $prevImgChk = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            foreach ($imgName in $imgList) {
                $imgTrim = ([string]$imgName).Trim()
                if ([string]::IsNullOrWhiteSpace($imgTrim)) { continue }
                & $wslExe -d $WslDistro -u root -- docker image inspect $imgTrim *> $null
                if ($LASTEXITCODE -ne 0) {
                    [void]$missingImgs.Add($imgTrim)
                }
            }
        } finally { $ErrorActionPreference = $prevImgChk }
        if ($missingImgs.Count -gt 0) {
            Invoke-DefragmentRunningWslKernel -DropFileCache $true
            $saveArgs = 'save ' + ($missingImgs.ToArray() -join ' ')
            Write-Host "Transferring $($missingImgs.Count) image(s) ($($missingImgs.ToArray() -join ', ')) into $WslDistro ..." -ForegroundColor Cyan
            $saveRes = Invoke-BinaryStreamTransfer `
                -SrcFileName 'docker' -SrcArguments $saveArgs `
                -DstFileName $wslExe -DstArguments "-d $WslDistro -u root -- docker load"
            if ($saveRes.SourceExitCode -ne 0 -or $saveRes.DestExitCode -ne 0) {
                $errDetail = (@(
                    ([string]$saveRes.SourceStdErr).Replace([string][char]0, '').Trim(),
                    ([string]$saveRes.DestStdErr).Replace([string][char]0, '').Trim(),
                    ([string]$saveRes.DestStdOut).Replace([string][char]0, '').Trim()
                ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' | '
                throw "Failed transferring images ($($missingImgs.ToArray() -join ', ')) into $WslDistro (src=$($saveRes.SourceExitCode), dst=$($saveRes.DestExitCode)): $errDetail"
            }
        } else {
            Write-Host "All $($imgList.Count) OSCAR image(s) are already present inside $WslDistro." -ForegroundColor Green
        }
    }

    # Step 4: Create deployment-labeled volumes in OSCAR-Linux and stream oscar_postgres_data + oscar_oscar_state.
    foreach ($volName in @('oscar_postgres_data', 'oscar_oscar_state')) {
        Invoke-DefragmentRunningWslKernel -DropFileCache $true
        Write-Host "Migrating Docker volume $volName -> $WslDistro ..." -ForegroundColor Cyan
        [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'docker', 'volume', 'rm', '-f', $volName) -Quiet)
        $volCreateRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'docker', 'volume', 'create', '--label', "com.botts.oscar.deployment-id=$depId", $volName) -Quiet
        if ($volCreateRes.ExitCode -ne 0) { throw "Failed creating volume $volName in $WslDistro." }

        $streamRes = Invoke-BinaryStreamTransfer `
            -SrcFileName 'docker' -SrcArguments "run --rm --network none --memory=512m --pids-limit=256 --user 0:0 -v ${volName}:/src:ro --entrypoint tar oscar:$ver -C /src --numeric-owner -cf - ." `
            -DstFileName $wslExe -DstArguments "-d $WslDistro -u root -- docker run --rm -i --network none --memory=512m --pids-limit=256 --user 0:0 -v ${volName}:/dst --entrypoint tar oscar:$ver -C /dst --numeric-owner -xf -"
        if ($streamRes.SourceExitCode -ne 0 -or $streamRes.DestExitCode -ne 0) {
            $vErr = (@(
                ([string]$streamRes.SourceStdErr).Replace([string][char]0, '').Trim(),
                ([string]$streamRes.DestStdErr).Replace([string][char]0, '').Trim(),
                ([string]$streamRes.DestStdOut).Replace([string][char]0, '').Trim()
            ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' | '
            throw "Failed streaming volume $volName into $WslDistro (src=$($streamRes.SourceExitCode), dst=$($streamRes.DestExitCode)): $vErr"
        }
    }
    Invoke-DefragmentRunningWslKernel -DropFileCache $true

    # Step 5: Conflict-free Docker Desktop quiescence + flip runtime.json atomically.
    Write-Host 'Quiescing Docker Desktop and activating headless OSCAR-Linux runtime...' -ForegroundColor Cyan
    $ddBackup = Invoke-QuiesceDockerDesktopForCutover
    Reset-WslVmIfIdleAfterCutover $WslDistro
    $ownerSid = $identity.User.Value
    [void](Write-OscarWindowsRuntime -Runtime 'wsl-native' -WslDistro $WslDistro -OwnerSid $ownerSid -InstallDir $resolvedDir)

    $hostPrep = Join-Path $ScriptRoot 'configure-windows-host.ps1'
    if (Test-Path -LiteralPath $hostPrep -PathType Leaf) {
        & $hostPrep -Mode apply -Runtime 'wsl-native'
    }
    Sync-OscarInstalledAgentTasks

    # Step 6: Start OSCAR stack inside OSCAR-Linux and verify live health + PostgreSQL parity.
    Write-Host "Starting OSCAR inside $WslDistro ..." -ForegroundColor Cyan
    if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) {
        [void](Start-OscarWslKeepalive -ClearPause $true)
    }
    Wait-WslDockerEngineReady -DistroName $WslDistro -TimeoutSeconds 60
    $upCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300')
    $upCutoverRes = Invoke-OscarResolvedDockerCommand -ResolvedCommand $upCmd -PassThruOutput
    if ($upCutoverRes.ExitCode -ne 0) {
        throw "Failed starting OSCAR Compose stack inside $WslDistro (exit $($upCutoverRes.ExitCode)). Run '.\oscar-migrate-wsl.ps1 -Mode rollback' to revert to Docker Desktop."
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
    if (Get-Command Resolve-OscarCtlBinary -ErrorAction SilentlyContinue) {
        $raCtl = Resolve-OscarCtlBinary -BaseDir $ScriptRoot -Optional
        if (-not [string]::IsNullOrWhiteSpace($raCtl)) {
            try {
                $raRc = Invoke-OscarCtl -ReleaseDir $ScriptRoot -Arguments @('remote-access', 'sync', '--dir', $ScriptRoot)
                if ($raRc -ne 0) { Write-Warning "Remote-access tunnel sync reported exit code $raRc after migration." }
            } catch {
                Write-Warning "Remote-access tunnel sync reported a warning after migration: $($_.Exception.Message)"
            }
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

function Test-HostAcPowerForCompaction {
    param(
        [object]$UpsStatusObject = $null,
        [Nullable[bool]]$OnBatteryOverride = $null
    )
    if ($null -ne $OnBatteryOverride) {
        if ($OnBatteryOverride -eq $true) {
            return [pscustomobject]@{ Allowed = $false; Reason = 'Host power source is on battery; connect AC mains before running VHDX compaction.' }
        }
        return [pscustomobject]@{ Allowed = $true; Reason = 'AC power confirmed (override).' }
    }

    $upsObj = $UpsStatusObject
    if ($null -eq $upsObj) {
        $upsStatusPath = Join-Path (Join-Path $ScriptRoot 'ups') 'status.json'
        if (Test-Path -LiteralPath $upsStatusPath -PathType Leaf) {
            if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
                Assert-OscarRuntimeNoReparse $upsStatusPath
            }
            try {
                $upsObj = [IO.File]::ReadAllText($upsStatusPath, $Utf8NoBom) | ConvertFrom-Json
            } catch {
                return [pscustomobject]@{ Allowed = $false; Reason = "Configured UPS status file ($upsStatusPath) could not be parsed; failing closed and refusing VHDX compaction." }
            }
        }
    }

    if ($null -ne $upsObj) {
        $configured = ($null -ne $upsObj.PSObject.Properties['configured'] -and [bool]$upsObj.configured)
        $available = ($null -eq $upsObj.PSObject.Properties['available'] -or [bool]$upsObj.available)
        if ($configured -and (-not $available)) {
            return [pscustomobject]@{ Allowed = $false; Reason = 'Configured UPS telemetry is currently unavailable; verify AC power and UPS communications before running VHDX compaction.' }
        }
        $onBatt = ($null -ne $upsObj.PSObject.Properties['onBattery'] -and [bool]$upsObj.onBattery)
        $lowBatt = ($null -ne $upsObj.PSObject.Properties['lowBattery'] -and [bool]$upsObj.lowBattery)
        $shuttingDown = ($null -ne $upsObj.PSObject.Properties['shutdownInProgress'] -and [bool]$upsObj.shutdownInProgress)
        $statusStr = if ($null -ne $upsObj.PSObject.Properties['status']) { ([string]$upsObj.status).Trim().ToUpperInvariant() } else { '' }
        if ($onBatt -or $lowBatt -or $shuttingDown -or ($statusStr -cmatch '^(ON_BATTERY|LOW_BATTERY|SHUTTING_DOWN)$')) {
            return [pscustomobject]@{ Allowed = $false; Reason = "UPS reports non-AC power state (status='$statusStr', onBattery=$onBatt, lowBattery=$lowBatt); refusing VHDX compaction until AC mains power is restored." }
        }
    }

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) {
        try {
            $batteries = @(Get-CimInstance -ClassName Win32_Battery -ErrorAction Stop)
            foreach ($bat in $batteries) {
                if ($null -ne $bat -and $null -ne $bat.BatteryStatus -and [int]$bat.BatteryStatus -eq 1) {
                    return [pscustomobject]@{ Allowed = $false; Reason = 'Windows host battery/UPS reports discharging (Win32_Battery BatteryStatus=1); connect AC mains before running VHDX compaction.' }
                }
            }
        } catch {}
    }

    return [pscustomobject]@{ Allowed = $true; Reason = 'Host AC mains power confirmed.' }
}

function Test-CompactVhdxGateSatisfied {
    param(
        [string]$ConfirmToken = '',
        [string]$VhdxPath = '',
        [object]$UpsStatusObject = $null,
        [Nullable[bool]]$OnBatteryOverride = $null
    )
    if ($ConfirmToken -cne 'COMPACT') {
        return [pscustomobject]@{ Allowed = $false; Reason = 'VHDX compaction requires scheduled maintenance downtime (PostgreSQL checkpoint, stack stop, offline VHDX compaction, restart). Re-run with -Confirm COMPACT.' }
    }
    if ([string]::IsNullOrWhiteSpace($VhdxPath)) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'Could not locate an active WSL 2 VHDX file for OSCAR.' }
    }
    $powerGate = Test-HostAcPowerForCompaction -UpsStatusObject $UpsStatusObject -OnBatteryOverride $OnBatteryOverride
    if (-not $powerGate.Allowed) {
        return $powerGate
    }
    return [pscustomobject]@{ Allowed = $true; Reason = 'All VHDX compaction safety gates satisfied.' }
}

function Enter-MigrateDeploymentLock([string]$DeploymentId, [string]$OwnerSid = '') {
    if ([string]::IsNullOrWhiteSpace($DeploymentId) -or $DeploymentId -cnotmatch '^[A-Za-z0-9._-]{4,128}$') {
        throw 'OSCAR_DEPLOYMENT_ID is missing or invalid; cannot acquire deployment lock.'
    }
    $lockDir = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_STORAGE_LOCK_DIR)) {
        [IO.Path]::GetFullPath($env:OSCAR_STORAGE_LOCK_DIR)
    } else {
        Join-Path $ProgramDataOscarDir 'StorageLocks'
    }
    if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) { Assert-OscarRuntimeNoReparse $lockDir }
    Protect-AdminOnlyPath -TargetPath $lockDir -IsDirectory $true -OwnerSid $OwnerSid
    $lockPath = Join-Path $lockDir "$DeploymentId.lock"
    if (Test-Path -LiteralPath $lockPath) {
        $item = Get-Item -LiteralPath $lockPath -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Deployment lock path is unsafe: $lockPath"
        }
    } else {
        [IO.File]::WriteAllBytes($lockPath, [byte[]]@())
        Protect-AdminOnlyPath -TargetPath $lockPath -IsDirectory $false -OwnerSid $OwnerSid
    }
    try {
        $stream = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $ownerBytes = $Utf8NoBom.GetBytes("pid=$PID mode=compact acquired=$([DateTime]::UtcNow.ToString('o'))`n")
        $stream.SetLength(0)
        $stream.Write($ownerBytes, 0, $ownerBytes.Length)
        $stream.Flush($true)
        return $stream
    } catch {
        throw "Another OSCAR storage, backup, or update operation holds deployment lock ($lockPath); retry when idle."
    }
}

function Exit-MigrateDeploymentLock($LockStream) {
    if ($null -ne $LockStream) {
        try { $LockStream.Dispose() } catch {}
    }
}

function Wait-VhdxExclusiveAccess([string]$VhdxPath, [int]$TimeoutSeconds = 30) {
    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(1, $TimeoutSeconds))
    while ([DateTime]::UtcNow -lt $deadline) {
        $stream = $null
        try {
            $stream = [IO.File]::Open($VhdxPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            return $true
        } catch {
            Start-Sleep -Milliseconds 1000
        } finally {
            if ($null -ne $stream) {
                try { $stream.Dispose() } catch {}
            }
        }
    }
    return $false
}

function Test-CompactLocalHealthz([string]$EnvFilePath, [int]$TimeoutSeconds = 90) {
    $port = Get-EnvKeyFromFile $EnvFilePath 'OSCAR_HTTPS_PORT' '443'
    $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not (Test-Path -LiteralPath $curlExe -PathType Leaf)) { return $true }
    $deadline = [DateTime]::UtcNow.AddSeconds([Math]::Max(10, $TimeoutSeconds))
    while ([DateTime]::UtcNow -lt $deadline) {
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & $curlExe -fsSk --connect-timeout 3 --max-time 5 "https://127.0.0.1:$port/healthz" *> $null
            if ($LASTEXITCODE -eq 0) { return $true }
        } finally { $ErrorActionPreference = $prev }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Test-CompactCancelRequested([string]$CancelFilePath) {
    if ([string]::IsNullOrWhiteSpace($CancelFilePath)) { return $false }
    try {
        $item = Get-Item -LiteralPath $CancelFilePath -Force -ErrorAction SilentlyContinue
        if ($item -and (-not $item.PSIsContainer) -and (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
            return $true
        }
    } catch {}
    return $false
}

function Write-CompactProgressState {
    param(
        [string]$ProgressFilePath,
        [string]$State,
        [bool]$Cancellable,
        [string]$Summary
    )
    if ([string]::IsNullOrWhiteSpace($ProgressFilePath)) { return }
    try {
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
            Assert-OscarRuntimeNoReparse $ProgressFilePath
        }
        $parentDir = Split-Path -Parent $ProgressFilePath
        if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (Test-Path -LiteralPath $parentDir -PathType Container)) {
            $doc = [ordered]@{
                state       = $State
                cancellable = $Cancellable
                summary     = $Summary
                updatedAt   = [DateTime]::UtcNow.ToString('o')
            }
            $tmp = "$ProgressFilePath.tmp.$([Guid]::NewGuid().ToString('N'))"
            [IO.File]::WriteAllText($tmp, (($doc | ConvertTo-Json -Depth 4 -Compress) + "`n"), $Utf8NoBom)
            if (Test-Path -LiteralPath $ProgressFilePath) {
                Remove-Item -LiteralPath $ProgressFilePath -Force -ErrorAction SilentlyContinue
            }
            Move-Item -LiteralPath $tmp -Destination $ProgressFilePath -Force
        }
    } catch {}
}

function Get-ActiveUsbBackupContainerProbe {
    param([int]$TimeoutMs = 15000)
    $usbCheckCmd = Resolve-OscarDockerCommand -DockerArgs @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar-usb-backup', '--filter', 'status=running')
    $usbArgs = @($usbCheckCmd.Arguments)
    if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
        $res = Invoke-OscarProcessDirect -FileName ([string]$usbCheckCmd.FilePath) -Arguments $usbArgs -TimeoutMs $TimeoutMs
        if ($res.TimedOut) {
            return [pscustomobject]@{ Succeeded = $false; TimedOut = $true; ExitCode = 124; ContainerIds = @(); ErrorDetail = [string]$res.StdErr }
        }
        if ($res.ExitCode -ne 0) {
            return [pscustomobject]@{ Succeeded = $false; TimedOut = $false; ExitCode = [int]$res.ExitCode; ContainerIds = @(); ErrorDetail = ([string]$res.StdErr).Trim() }
        }
        $ids = @(([string]$res.StdOut -split "`r?`n") | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        return [pscustomobject]@{ Succeeded = $true; TimedOut = $false; ExitCode = 0; ContainerIds = $ids; ErrorDetail = '' }
    }
    $prevUsb = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $activeUsb = @(& $usbCheckCmd.FilePath @usbArgs 2>$null | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($LASTEXITCODE -eq 0) {
            return [pscustomobject]@{ Succeeded = $true; TimedOut = $false; ExitCode = 0; ContainerIds = $activeUsb; ErrorDetail = '' }
        }
        return [pscustomobject]@{ Succeeded = $false; TimedOut = $false; ExitCode = [int]$LASTEXITCODE; ContainerIds = @(); ErrorDetail = "docker ps exited $LASTEXITCODE" }
    } catch {
        return [pscustomobject]@{ Succeeded = $false; TimedOut = $false; ExitCode = -1; ContainerIds = @(); ErrorDetail = $_.Exception.Message }
    } finally { $ErrorActionPreference = $prevUsb }
}

function Get-ActiveUsbBackupContainerIds {
    $probe = Get-ActiveUsbBackupContainerProbe
    if ($probe.Succeeded) {
        return @($probe.ContainerIds)
    }
    return @()
}

function Invoke-CompactWslVhdx {
    $identity = Assert-NonSystemAdministrator
    $ownerSid = $identity.User.Value
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf) -or -not (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        throw "OSCAR release directory ($ScriptRoot) must contain initialized .env and compose.yaml before VHDX compaction."
    }

    if (-not [string]::IsNullOrWhiteSpace($CancelFile) -and (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue)) {
        Assert-OscarRuntimeNoReparse $CancelFile
    }
    if (-not [string]::IsNullOrWhiteSpace($ProgressFile) -and (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue)) {
        Assert-OscarRuntimeNoReparse $ProgressFile
    }
    if (Get-Command Remove-StaleVhdxPendingMarker -ErrorAction SilentlyContinue) {
        [void](Remove-StaleVhdxPendingMarker)
    }

    $rt = Get-OscarWindowsRuntime
    $targetDistro = if ($rt.Runtime -ceq 'wsl-native') { $rt.WslDistro } else { 'docker-desktop' }
    $vhdxInfo = Get-OscarActiveVhdxInfo -Runtime $rt.Runtime -WslDistro $rt.WslDistro -OwnerSid $rt.OwnerSid
    $vhdxPath = if ($null -ne $vhdxInfo -and $vhdxInfo.Found) { [string]$vhdxInfo.Path } else { '' }

    $gate = Test-CompactVhdxGateSatisfied -ConfirmToken $Confirm -VhdxPath $vhdxPath
    if (-not $gate.Allowed) {
        throw $gate.Reason
    }
    if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
        Assert-OscarRuntimeNoReparse $vhdxPath
    }

    $depId = Get-EnvKeyFromFile $envFile 'OSCAR_DEPLOYMENT_ID' ''
    $lockStream = $null
    $waitStart = [DateTime]::UtcNow
    $waitDeadline = $waitStart.AddSeconds([Math]::Max(0, $WaitForIdleSeconds))
    $lastWaitLog = [DateTime]::MinValue
    $waitedSeconds = 0

    while ($true) {
        if (Test-CompactCancelRequested $CancelFile) {
            Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'CANCELLED' -Cancellable $false -Summary 'WSL 2 VHDX compaction was cancelled before OSCAR shutdown.'
            if ($Json) {
                ([ordered]@{ status = 'CANCELLED'; reason = 'Cancelled by administrator while waiting for idle.'; waitedSeconds = [int][Math]::Round(([DateTime]::UtcNow - $waitStart).TotalSeconds) } | ConvertTo-Json -Depth 4) | Write-Output
            } else {
                Write-Host 'WSL 2 VHDX compaction cancelled before OSCAR shutdown.' -ForegroundColor Yellow
            }
            exit 130
        }

        $busyReason = ''
        $usbProbe = Get-ActiveUsbBackupContainerProbe
        if (-not $usbProbe.Succeeded) {
            $busyReason = "Cannot verify active USB backup containers before compaction (exit=$($usbProbe.ExitCode), timedOut=$($usbProbe.TimedOut)): $($usbProbe.ErrorDetail)"
        } elseif ($usbProbe.ContainerIds.Count -gt 0) {
            $busyReason = "Active OSCAR USB backup container ($($usbProbe.ContainerIds -join ', ')) is running"
        } else {
            try {
                $lockStream = Enter-MigrateDeploymentLock -DeploymentId $depId -OwnerSid $ownerSid
                # Re-check active USB backup right after acquiring lock to eliminate race window.
                $usbProbeAfter = Get-ActiveUsbBackupContainerProbe
                if (-not $usbProbeAfter.Succeeded) {
                    Exit-MigrateDeploymentLock $lockStream
                    $lockStream = $null
                    $busyReason = "Cannot verify active USB backup containers after lock (exit=$($usbProbeAfter.ExitCode), timedOut=$($usbProbeAfter.TimedOut)): $($usbProbeAfter.ErrorDetail)"
                } elseif ($usbProbeAfter.ContainerIds.Count -gt 0) {
                    Exit-MigrateDeploymentLock $lockStream
                    $lockStream = $null
                    $busyReason = "Active OSCAR USB backup container ($($usbProbeAfter.ContainerIds -join ', ')) is running"
                } else {
                    break
                }
            } catch {
                $busyReason = $_.Exception.Message
            }
        }

        $nowUtc = [DateTime]::UtcNow
        $waitedSeconds = [int][Math]::Floor(($nowUtc - $waitStart).TotalSeconds)
        if ($WaitForIdleSeconds -le 0 -or $nowUtc -ge $waitDeadline) {
            if ($WaitForIdleSeconds -gt 0) {
                throw "Timed out after ${WaitForIdleSeconds}s waiting for active backup/storage task to finish: $busyReason"
            }
            throw $busyReason
        }

        $waitMsg = "Waiting for active backup/storage task to finish before starting compaction (${waitedSeconds}s / ${WaitForIdleSeconds}s): $busyReason"
        Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'WAITING_FOR_IDLE' -Cancellable $true -Summary $waitMsg
        if (($nowUtc - $lastWaitLog).TotalSeconds -ge 15) {
            Write-Host $waitMsg -ForegroundColor Yellow
            $lastWaitLog = $nowUtc
        }
        Start-Sleep -Seconds 3
    }

    $wslExe = Get-WslBinaryPath
    $beforeBytes = if (Get-Command Get-OscarFilePhysicalBytes -ErrorAction SilentlyContinue) {
        Get-OscarFilePhysicalBytes $vhdxPath ([int64]$vhdxInfo.Bytes)
    } else {
        [int64]$vhdxInfo.Bytes
    }
    $sourceParity = $null
    $stackStopped = $false

    try {
        # Mandatory fail-closed re-validation immediately after acquiring idle lock and BEFORE stopping OSCAR.
        if (Test-CompactCancelRequested $CancelFile) {
            Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'CANCELLED' -Cancellable $false -Summary 'WSL 2 VHDX compaction was cancelled before OSCAR shutdown.'
            if ($Json) {
                ([ordered]@{ status = 'CANCELLED'; reason = 'Cancelled by administrator before OSCAR shutdown.'; waitedSeconds = $waitedSeconds } | ConvertTo-Json -Depth 4) | Write-Output
            } else {
                Write-Host 'WSL 2 VHDX compaction cancelled before OSCAR shutdown.' -ForegroundColor Yellow
            }
            exit 130
        }
        $recheckGate = Test-CompactVhdxGateSatisfied -ConfirmToken $Confirm -VhdxPath $vhdxPath
        if (-not $recheckGate.Allowed) {
            throw "Compaction safety gate failed on re-validation after waiting: $($recheckGate.Reason)"
        }
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
            Assert-OscarRuntimeNoReparse $vhdxPath
        }
        $finalUsbProbe = Get-ActiveUsbBackupContainerProbe
        if (-not $finalUsbProbe.Succeeded) {
            throw "Cannot verify active USB backup containers before compaction (exit=$($finalUsbProbe.ExitCode), timedOut=$($finalUsbProbe.TimedOut)): $($finalUsbProbe.ErrorDetail)"
        }
        if ($finalUsbProbe.ContainerIds.Count -gt 0) {
            throw "An OSCAR USB backup container ($($finalUsbProbe.ContainerIds -join ', ')) started before compaction could begin; aborting without stopping OSCAR."
        }

        # Point of no return: mark RUNNING (non-cancellable) before stopping OSCAR.
        Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'RUNNING' -Cancellable $false -Summary 'Checkpointing PostgreSQL and compacting WSL 2 VHDX...'

        $sourceParity = Get-PostgresParitySnapshot $rt.Runtime $rt.WslDistro

        # Step 1: PostgreSQL CHECKPOINT and clean ordered stack stop.
        Write-Host "Running PostgreSQL CHECKPOINT and stopping OSCAR ($($rt.Runtime)) for maintenance compaction..." -ForegroundColor Cyan
        $prevPg = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $pgPsCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'ps', '--status', 'running', '--quiet', 'postgres')
            $pgPsArgs = @($pgPsCmd.Arguments)
            $pgCid = Format-TrimmedOutput (& $pgPsCmd.FilePath @pgPsArgs 2>$null)
            if (-not [string]::IsNullOrWhiteSpace($pgCid)) {
                if ($rt.Runtime -ceq 'wsl-native') {
                    'CHECKPOINT;' | & $wslExe -d $rt.WslDistro -u root -- docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -q' *> $null
                } else {
                    'CHECKPOINT;' | & docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -q' *> $null
                }
            }
        } finally { $ErrorActionPreference = $prevPg }

        if (Get-Command Invoke-OscarCtl -ErrorAction SilentlyContinue) {
            try { [void](Invoke-OscarCtl -ReleaseDir $ScriptRoot -Arguments @('remote-access', 'stop-if-enabled', '--dir', $ScriptRoot) -IgnoreErrors) } catch {}
        }
        $stopCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'stop')
        $stopRes = Invoke-OscarResolvedDockerCommand -ResolvedCommand $stopCmd -PassThruOutput
        if ($stopRes.ExitCode -ne 0) {
            throw "Failed stopping OSCAR Compose stack prior to compaction (exit $($stopRes.ExitCode))."
        }
        $stackStopped = $true

        # Step 2: Run on-demand fstrim inside the target OSCAR distro so ext4 zeroes free blocks.
        Write-Host "Running on-demand fstrim inside '$targetDistro'..." -ForegroundColor Cyan
        $trimScript = "if command -v fstrim >/dev/null 2>&1; then fstrim -v /var/lib/docker 2>/dev/null || fstrim -v /mnt/host/wsl/docker-desktop-data 2>/dev/null || fstrim -av 2>/dev/null || true; fi`n"
        $prevTrim = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $trimScript | & $wslExe -d $targetDistro -u root -- sh -s *> $null
        } finally { $ErrorActionPreference = $prevTrim }

        # Step 3: Terminate ONLY the OSCAR WSL distro (only shutting down vmmemWSL if zero other distros remain running so Hyper-V releases the VHDX handle) and wait for exclusive VHDX lock.
        Write-Host "Terminating WSL distro '$targetDistro' and waiting for exclusive VHDX lock..." -ForegroundColor Cyan
        $prevTerm = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            if ($rt.Runtime -ceq 'wsl-native') {
                Reset-WslVmIfIdleAfterCutover $rt.WslDistro
            } else {
                foreach ($pname in @('Docker Desktop', 'com.docker.backend', 'com.docker.proxy')) {
                    Get-Process -Name $pname -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                }
                & $wslExe --terminate docker-desktop *> $null
                Reset-WslVmIfIdleAfterCutover 'docker-desktop-data'
            }
        } finally { $ErrorActionPreference = $prevTerm }

        if (-not (Wait-VhdxExclusiveAccess -VhdxPath $vhdxPath -TimeoutSeconds 30)) {
            throw "VHDX file ($vhdxPath) remained locked by another process after 30s; aborting compaction cleanly and restarting OSCAR."
        }

        # Step 4: Clear legacy NTFS sparse flag if set so Optimize-VHD / diskpart never fails with 0xC03A001A.
        if ((Test-OscarVhdxSparseFlag $vhdxPath) -eq $true) {
            Write-Host "Clearing legacy NTFS sparse flag on $vhdxPath before compaction..." -ForegroundColor Yellow
            $fsutilExe = Join-Path $env:SystemRoot 'System32\fsutil.exe'
            if (-not (Test-Path -LiteralPath $fsutilExe -PathType Leaf)) { $fsutilExe = 'fsutil.exe' }
            $clearRes = Invoke-OscarProcessDirect -FileName $fsutilExe -Arguments @('sparse', 'setflag', $vhdxPath, '0') -TimeoutMs 15000
            if ($clearRes.TimedOut -or $clearRes.ExitCode -ne 0) {
                throw "Failed clearing legacy NTFS sparse flag on ${vhdxPath}: $($clearRes.StdOut) $($clearRes.StdErr)"
            }
        }

        # Step 5: Compact VHDX via Hyper-V Optimize-VHD -Mode Full, falling back to diskpart with strict error verification.
        Write-Host "Compacting $vhdxPath (before=$([Math]::Round($beforeBytes / 1GB, 2)) GiB)..." -ForegroundColor Cyan
        $compacted = $false
        if (Get-Command Optimize-VHD -ErrorAction SilentlyContinue) {
            try {
                Optimize-VHD -Path $vhdxPath -Mode Full -ErrorAction Stop
                $compacted = $true
            } catch {
                Write-Warning "Optimize-VHD failed ($($_.Exception.Message)); falling back to diskpart compact vdisk..."
            }
        }
        if (-not $compacted) {
            $diskpartExe = Join-Path $env:SystemRoot 'System32\diskpart.exe'
            if (-not (Test-Path -LiteralPath $diskpartExe -PathType Leaf)) {
                throw 'Neither Optimize-VHD nor diskpart.exe is available on this Windows host.'
            }
            $dpDir = Join-Path $ProgramDataOscarDir 'tmp'
            Protect-AdminOnlyPath -TargetPath $dpDir -IsDirectory $true -OwnerSid $ownerSid
            $dpScript = Join-Path $dpDir ("compact-vhdx-" + [Guid]::NewGuid().ToString('N') + '.dp')
            $safeVhdx = $vhdxPath.Replace('"', '')
            $dpBody = "select vdisk file=`"$safeVhdx`"`r`nattach vdisk readonly`r`ncompact vdisk`r`ndetach vdisk`r`nexit`r`n"
            [IO.File]::WriteAllText($dpScript, $dpBody, $Utf8NoBom)
            try {
                $dpRes = Invoke-OscarProcessDirect -FileName $diskpartExe -Arguments @('/s', $dpScript) -TimeoutMs 1800000
                $dpCombined = "$($dpRes.StdOut)`n$($dpRes.StdErr)"
                if ($dpRes.TimedOut -or $dpRes.ExitCode -ne 0 -or
                    $dpCombined -match 'DiskPart has encountered an error|0xC03A001A|cannot find the file|Access is denied') {
                    throw "diskpart VHDX compaction failed (exit=$($dpRes.ExitCode)): $($dpCombined.Trim())"
                }
                $compacted = $true
            } finally {
                if (Test-Path -LiteralPath $dpScript -PathType Leaf) {
                    Remove-Item -LiteralPath $dpScript -Force -ErrorAction SilentlyContinue
                }
            }
        }

        $afterBytes = if (Get-Command Get-OscarFilePhysicalBytes -ErrorAction SilentlyContinue) {
            Get-OscarFilePhysicalBytes -FilePath $vhdxPath -FallbackLength (-1L)
        } else {
            [int64](Get-Item -LiteralPath $vhdxPath -Force).Length
        }
        $reclaimedBytes = [Math]::Max(0L, $beforeBytes - $afterBytes)

        # Step 6: Restart WSL runtime + OSCAR stack and verify /healthz + PostgreSQL parity.
        Write-Host "Restarting OSCAR stack inside '$($rt.Runtime)'..." -ForegroundColor Cyan
        if ($rt.Runtime -ceq 'wsl-native') {
            if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) {
                [void](Start-OscarWslKeepalive -ClearPause $true)
            }
            [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $rt.WslDistro, '-u', 'root', '--', 'systemctl', 'start', 'docker') -Quiet)
            $dkDeadline = [DateTime]::UtcNow.AddSeconds(90)
            $dkReady = $false
            while ([DateTime]::UtcNow -lt $dkDeadline) {
                $dkInfoRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $rt.WslDistro, '-u', 'root', '--', 'docker', 'info') -Quiet
                if ($dkInfoRes.ExitCode -eq 0) { $dkReady = $true; break }
                Start-Sleep -Seconds 2
            }
            if (-not $dkReady) { throw "Docker Engine inside $($rt.WslDistro) did not come back online after compaction." }
        } else {
            $preloginScript = Join-Path $ProgramDataOscarDir 'start-docker-prelogin.ps1'
            if (Test-Path -LiteralPath $preloginScript -PathType Leaf) {
                & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $preloginScript
            } else {
                & docker desktop start --detach *> $null
            }
        }

        $upCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300')
        $upRes = Invoke-OscarResolvedDockerCommand -ResolvedCommand $upCmd -PassThruOutput
        if ($upRes.ExitCode -ne 0) {
            throw "Failed starting OSCAR Compose stack after VHDX compaction (exit $($upRes.ExitCode))."
        }
        $stackStopped = $false

        $healthzOk = Test-CompactLocalHealthz -EnvFilePath $envFile -TimeoutSeconds 90
        $targetParity = Get-PostgresParitySnapshot $rt.Runtime $rt.WslDistro
        $parityOk = ($null -ne $targetParity -and $targetParity.DatabaseBytes -gt 0L -and
            ($null -eq $sourceParity -or $targetParity.TableCount -ge $sourceParity.TableCount))

        if (Get-Command Invoke-OscarCtl -ErrorAction SilentlyContinue) {
            try { [void](Invoke-OscarCtl -ReleaseDir $ScriptRoot -Arguments @('remote-access', 'sync', '--dir', $ScriptRoot) -IgnoreErrors) } catch {}
        }
        $hostHealthScript = Join-Path $ScriptRoot 'oscar-host-health.ps1'
        if (Test-Path -LiteralPath $hostHealthScript -PathType Leaf) {
            try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hostHealthScript snapshot *> $null } catch {}
        }

        if (-not $healthzOk -or -not $parityOk) {
            throw "Post-compaction verification failed (healthz=$healthzOk, pgParity=$parityOk)."
        }

        $beforeGiB = [Math]::Round($beforeBytes / 1GB, 2)
        $afterGiB = [Math]::Round($afterBytes / 1GB, 2)
        $reclaimedGiB = [Math]::Round($reclaimedBytes / 1GB, 2)
        $summary = [ordered]@{
            vhdxPath       = $vhdxPath
            runtime        = $rt.Runtime
            beforeBytes    = $beforeBytes
            afterBytes     = $afterBytes
            reclaimedBytes = $reclaimedBytes
            beforeGiB      = $beforeGiB
            afterGiB       = $afterGiB
            reclaimedGiB   = $reclaimedGiB
            healthzOk      = $healthzOk
            pgParityOk     = $parityOk
        }
        if ($Json) {
            ($summary | ConvertTo-Json -Depth 4) | Write-Output
        } else {
            Write-Host @"

VHDX COMPACTION COMPLETE AND VERIFIED:
  VHDX Path:    $vhdxPath
  Before:       ${beforeGiB} GiB
  After:        ${afterGiB} GiB
  Reclaimed:    ${reclaimedGiB} GiB
  Healthz:      PASS
  PG Parity:    PASS (tables=$($targetParity.TableCount))
"@ -ForegroundColor Green
        }
    } catch {
        if ($stackStopped) {
            Write-Warning "Compaction aborted; attempting to bring OSCAR stack back online..."
            try {
                if ($rt.Runtime -ceq 'wsl-native') {
                    if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) {
                        [void](Start-OscarWslKeepalive -ClearPause $true)
                    }
                    [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $rt.WslDistro, '-u', 'root', '--', 'systemctl', 'start', 'docker') -Quiet)
                    Wait-WslDockerEngineReady -DistroName $rt.WslDistro -TimeoutSeconds 60
                }
                $recoverCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile, 'up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300')
                [void](Invoke-OscarResolvedDockerCommand -ResolvedCommand $recoverCmd -Quiet)
                if (Get-Command Invoke-OscarCtl -ErrorAction SilentlyContinue) {
                    try { [void](Invoke-OscarCtl -ReleaseDir $ScriptRoot -Arguments @('remote-access', 'sync', '--dir', $ScriptRoot) -IgnoreErrors) } catch {}
                }
            } catch {}
        }
        throw
    } finally {
        Exit-MigrateDeploymentLock $lockStream
    }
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

mkdir -p /var/lib/oscar-host
date -u +%Y-%m-%dT%H:%M:%SZ > /var/lib/oscar-host/last-patched-at
printf '0\n' > /var/lib/oscar-host/pending-security-updates
chmod 0644 /var/lib/oscar-host/last-patched-at /var/lib/oscar-host/pending-security-updates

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
        Write-Host "Patching succeeded. Ubuntu flagged /var/run/reboot-required; run '.\oscar-migrate-wsl.ps1 -Mode restart-guest -WaitForIdleSeconds 1800' (or Restart OSCAR-Linux Safely in OSCAR Maintenance Utility) during a maintenance window." -ForegroundColor Yellow
    } else {
        Write-Host "Patching inside $WslDistro completed cleanly and Docker Engine is healthy (docker-ce/containerd.io held)." -ForegroundColor Green
    }
}

function Invoke-RestartOscarLinuxGuest {
    $identity = Assert-NonSystemAdministrator
    $ownerSid = $identity.User.Value
    Assert-ValidDistroName $WslDistro
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf) -or -not (Test-Path -LiteralPath $composeFile -PathType Leaf)) {
        throw "OSCAR release directory ($ScriptRoot) must contain initialized .env and compose.yaml before restarting $WslDistro."
    }

    if (-not [string]::IsNullOrWhiteSpace($CancelFile) -and (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue)) {
        Assert-OscarRuntimeNoReparse $CancelFile
    }
    if (-not [string]::IsNullOrWhiteSpace($ProgressFile) -and (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue)) {
        Assert-OscarRuntimeNoReparse $ProgressFile
    }

    $inv = Get-WslDistroInventory
    if (-not $inv.OscarDistroPresent) {
        $fallbackProvisioned = $false
        if ($inv.TimedOut -or $inv.ListFailed) {
            $rtFallback = if (Get-Command Get-OscarWindowsRuntime -ErrorAction SilentlyContinue) { Get-OscarWindowsRuntime } else { $null }
            $expectedVhdx = Join-Path (Join-Path (Join-Path $env:ProgramData 'OSCAR') 'wsl') (Join-Path $WslDistro 'ext4.vhdx')
            if (($null -ne $rtFallback -and $rtFallback.Runtime -ceq 'wsl-native' -and $rtFallback.WslDistro -ieq $WslDistro) -or (Test-Path -LiteralPath $expectedVhdx -PathType Leaf)) {
                Write-Warning "wsl --list failed/timed out (WSL transport appears wedged); proceeding with recovery for provisioned distro '$WslDistro'."
                $fallbackProvisioned = $true
            }
        }
        if (-not $fallbackProvisioned) {
            throw "WSL distro '$WslDistro' is not provisioned."
        }
    }

    $pausedContinual = $false
    $depId = Get-EnvKeyFromFile $envFile 'OSCAR_DEPLOYMENT_ID' ''
    $lockStream = $null
    $waitStart = [DateTime]::UtcNow
    $waitDeadline = $waitStart.AddSeconds([Math]::Max(0, $WaitForIdleSeconds))
    $lastWaitLog = [DateTime]::MinValue
    $waitedSeconds = 0
    $stackStopped = $false

    try {
        try {
            $cbTask = Get-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue
            if ($null -ne $cbTask -and [string]$cbTask.State -ne 'Disabled') {
                Disable-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue | Out-Null
                $pausedContinual = $true
            }
        } catch {}

        while ($true) {
            if (Test-CompactCancelRequested $CancelFile) {
                Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'CANCELLED' -Cancellable $false -Summary 'OSCAR-Linux guest restart was cancelled before stopping OSCAR.'
                if ($Json) {
                    ([ordered]@{ status = 'CANCELLED'; reason = 'Cancelled by administrator while waiting for active backup.'; waitedSeconds = [int][Math]::Round(([DateTime]::UtcNow - $waitStart).TotalSeconds) } | ConvertTo-Json -Depth 4) | Write-Output
                } else {
                    Write-Host 'OSCAR-Linux guest restart cancelled before stopping OSCAR.' -ForegroundColor Yellow
                }
                exit 130
            }

            $busyReason = ''
            $usbProbe = Get-ActiveUsbBackupContainerProbe -TimeoutMs 15000
            if (-not $usbProbe.Succeeded) {
                Write-Warning "USB backup container probe failed/timed out before restart (exit=$($usbProbe.ExitCode), timedOut=$($usbProbe.TimedOut)); relying on scheduled-task check and deployment lock so wedged WSL can recover."
            }
            $activeUsb = if ($usbProbe.Succeeded) { @($usbProbe.ContainerIds) } else { @() }
            $cbRunning = $false
            try {
                $curCb = Get-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue
                if ($null -ne $curCb -and [string]$curCb.State -eq 'Running') { $cbRunning = $true }
            } catch {}

            if ($cbRunning) {
                $busyReason = 'Scheduled OSCAR-ContinualBackup task is currently running'
            } elseif ($activeUsb.Count -gt 0) {
                $busyReason = "Active OSCAR USB backup container ($($activeUsb -join ', ')) is running"
            } else {
                try {
                    $lockStream = Enter-MigrateDeploymentLock -DeploymentId $depId -OwnerSid $ownerSid
                    $usbProbeAfter = Get-ActiveUsbBackupContainerProbe -TimeoutMs 15000
                    $activeUsbAfter = if ($usbProbeAfter.Succeeded) { @($usbProbeAfter.ContainerIds) } else { @() }
                    if ($activeUsbAfter.Count -gt 0) {
                        Exit-MigrateDeploymentLock $lockStream
                        $lockStream = $null
                        $busyReason = "Active OSCAR USB backup container ($($activeUsbAfter -join ', ')) is running"
                    } else {
                        break
                    }
                } catch {
                    $busyReason = $_.Exception.Message
                }
            }

            $nowUtc = [DateTime]::UtcNow
            $waitedSeconds = [int][Math]::Floor(($nowUtc - $waitStart).TotalSeconds)
            if ($WaitForIdleSeconds -le 0 -or $nowUtc -ge $waitDeadline) {
                if ($WaitForIdleSeconds -gt 0) {
                    throw "Timed out after ${WaitForIdleSeconds}s waiting for active backup/storage task to finish: $busyReason"
                }
                throw $busyReason
            }

            $waitMsg = "Waiting for active backup to complete before restarting $WslDistro (${waitedSeconds}s / ${WaitForIdleSeconds}s): $busyReason"
            Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'WAITING_FOR_BACKUP' -Cancellable $true -Summary $waitMsg
            if (($nowUtc - $lastWaitLog).TotalSeconds -ge 10) {
                Write-Host $waitMsg -ForegroundColor Yellow
                $lastWaitLog = $nowUtc
            }
            Start-Sleep -Seconds 2
        }

        if (Test-CompactCancelRequested $CancelFile) {
            Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'CANCELLED' -Cancellable $false -Summary 'OSCAR-Linux guest restart was cancelled before stopping OSCAR.'
            exit 130
        }

        Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'RUNNING' -Cancellable $false -Summary "Stopping OSCAR stack gracefully before restarting $WslDistro..."
        Write-Host "Stopping OSCAR stack gracefully before restarting $WslDistro..." -ForegroundColor Cyan
        $setupScript = Join-Path $ScriptRoot 'oscar-setup.ps1'
        $hasDirectProc = [bool](Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue)
        if ($hasDirectProc) {
            $stopRes = Invoke-OscarProcessDirect -FileName 'powershell.exe' -Arguments @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $setupScript, 'stop') -TimeoutMs 240000
            if ($stopRes.TimedOut -or $stopRes.ExitCode -ne 0) {
                Write-Warning "Graceful oscar-setup.ps1 stop did not complete cleanly (exit=$($stopRes.ExitCode), timedOut=$($stopRes.TimedOut)); proceeding to bounded WSL termination/WslService recovery."
            }
        } else {
            try {
                & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $setupScript stop
                if ($LASTEXITCODE -ne 0) {
                    Write-Warning "Graceful oscar-setup.ps1 stop exited $LASTEXITCODE; proceeding to WSL termination/WslService recovery."
                }
            } catch {
                Write-Warning "Graceful oscar-setup.ps1 stop failed ($($_.Exception.Message)); proceeding to WSL termination/WslService recovery."
            }
        }
        $stackStopped = $true

        if (Get-Command Stop-OscarWslKeepalive -ErrorAction SilentlyContinue) {
            [void](Stop-OscarWslKeepalive -SetPause $true)
        }
        $wslExe = Get-WslBinaryPath
        Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'RUNNING' -Cancellable $false -Summary "Terminating and rebooting $WslDistro..."
        Write-Host "Terminating $WslDistro..." -ForegroundColor Cyan
        $termOk = $false
        if ($hasDirectProc) {
            $termRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--terminate', $WslDistro) -TimeoutMs 30000
            $termOk = ((-not $termRes.TimedOut) -and ($termRes.ExitCode -eq 0))
        } else {
            $termRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('--terminate', $WslDistro) -Quiet
            $termOk = ($termRes.ExitCode -eq 0)
        }
        Start-Sleep -Seconds 3

        $needWslServiceReset = (-not $termOk)
        if (-not $needWslServiceReset) {
            if ($hasDirectProc) {
                $bootProbe = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'true') -TimeoutMs 30000
                if ($bootProbe.TimedOut -or $bootProbe.ExitCode -ne 0) {
                    $needWslServiceReset = $true
                }
            }
        }
        if ($needWslServiceReset) {
            Write-Host "WSL 2 transport did not recover cleanly from --terminate; cycling wsl --shutdown and WslService..." -ForegroundColor Yellow
            if ($hasDirectProc) {
                [void](Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--shutdown') -TimeoutMs 30000)
            } else {
                [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('--shutdown') -Quiet)
            }
            Start-Sleep -Seconds 2
            $wslSvc = Get-Service -Name 'WslService' -ErrorAction SilentlyContinue
            if ($null -ne $wslSvc) {
                try {
                    Restart-Service -Name 'WslService' -Force -ErrorAction Stop
                    Start-Sleep -Seconds 3
                } catch {
                    Write-Warning "Restart-Service WslService failed: $($_.Exception.Message)"
                }
            }
        }

        Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'RUNNING' -Cancellable $false -Summary "Starting $WslDistro and waiting for Docker Engine..."
        if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) {
            [void](Start-OscarWslKeepalive -ClearPause $true -ForceRestart $true)
        }
        if ($hasDirectProc) {
            [void](Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'systemctl', 'start', 'docker') -TimeoutMs 30000)
        } else {
            [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'systemctl', 'start', 'docker') -Quiet)
        }
        $dockerReady = $false
        $dockerDeadline = [DateTime]::UtcNow.AddSeconds(90)
        while ([DateTime]::UtcNow -lt $dockerDeadline) {
            if ($hasDirectProc) {
                $dkInfoRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'docker', 'info') -TimeoutMs 15000
                if ((-not $dkInfoRes.TimedOut) -and ($dkInfoRes.ExitCode -eq 0)) { $dockerReady = $true; break }
            } else {
                $dkInfoRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'docker', 'info') -Quiet
                if ($dkInfoRes.ExitCode -eq 0) { $dockerReady = $true; break }
            }
            Start-Sleep -Seconds 2
        }
        if (-not $dockerReady) {
            throw "Docker Engine inside $WslDistro did not become ready within 90s after guest restart."
        }

        Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'RUNNING' -Cancellable $false -Summary 'Starting OSCAR stack and verifying HTTPS gateway + PostgreSQL readiness...'
        if ($hasDirectProc) {
            $startRes = Invoke-OscarProcessDirect -FileName (Join-Path $PSHOME 'powershell.exe') -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $setupScript, 'start') -TimeoutMs 480000
            if ($startRes.TimedOut) {
                throw 'oscar-setup.ps1 start timed out after 480s following guest restart.'
            }
            if ($startRes.ExitCode -ne 0) {
                throw "oscar-setup.ps1 start failed with exit code $($startRes.ExitCode)"
            }
        } else {
            & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $setupScript start
            if ($LASTEXITCODE -ne 0) {
                throw "oscar-setup.ps1 start failed with exit code $LASTEXITCODE"
            }
        }
        $stackStopped = $false

        $gwOk = Test-CompactLocalHealthz -EnvFilePath $envFile -TimeoutSeconds 120
        $rebootCleared = $true
        if ($hasDirectProc) {
            $rbRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'test', '-f', '/var/run/reboot-required') -TimeoutMs 15000
            if ((-not $rbRes.TimedOut) -and ($rbRes.ExitCode -eq 0)) { $rebootCleared = $false }
        } else {
            $prevR = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try {
                & $wslExe -d $WslDistro -u root -- test -f /var/run/reboot-required *> $null
                if ($LASTEXITCODE -eq 0) { $rebootCleared = $false }
            } finally { $ErrorActionPreference = $prevR }
        }

        $hostHealthScript = Join-Path $ScriptRoot 'oscar-host-health.ps1'
        if (Test-Path -LiteralPath $hostHealthScript -PathType Leaf) {
            try {
                if ($hasDirectProc) {
                    [void](Invoke-OscarProcessDirect -FileName (Join-Path $PSHOME 'powershell.exe') -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $hostHealthScript, 'snapshot', '-Quiet') -TimeoutMs 60000)
                } else {
                    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $hostHealthScript snapshot -Quiet *> $null
                }
            } catch {}
        }

        Write-CompactProgressState -ProgressFilePath $ProgressFile -State 'COMPLETED' -Cancellable $false -Summary "$WslDistro restarted cleanly and OSCAR is healthy."
        if ($Json) {
            ([ordered]@{
                status        = 'COMPLETED'
                distro        = $WslDistro
                waitedSeconds = $waitedSeconds
                gatewayOk     = $gwOk
                rebootCleared = $rebootCleared
            } | ConvertTo-Json -Depth 4) | Write-Output
        } else {
            Write-Host "$WslDistro restarted cleanly (gatewayHealthy=$gwOk, rebootFlagCleared=$rebootCleared)." -ForegroundColor Green
        }
    } finally {
        if ($stackStopped) {
            try {
                if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) { [void](Start-OscarWslKeepalive -ClearPause $true) }
                if ($hasDirectProc) {
                    $fallbackStart = Invoke-OscarProcessDirect -FileName (Join-Path $PSHOME 'powershell.exe') -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $ScriptRoot 'oscar-setup.ps1'), 'start') -TimeoutMs 480000
                    if ($fallbackStart.TimedOut) {
                        Write-Warning 'Fallback oscar-setup.ps1 start timed out after 480s during guest-restart cleanup; releasing deployment lock.'
                    }
                } else {
                    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ScriptRoot 'oscar-setup.ps1') start *> $null
                }
            } catch {}
        }
        if ($null -ne $lockStream) {
            Exit-MigrateDeploymentLock $lockStream
        }
        if ($pausedContinual) {
            try { Enable-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue | Out-Null } catch {}
        }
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
        [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('--terminate', $ddDistro) -Quiet)
        $unregRes = Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('--unregister', $ddDistro) -PassThruOutput
        if ($unregRes.ExitCode -ne 0) {
            throw "Failed unregistering '$ddDistro' (exit $($unregRes.ExitCode))."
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

    if (Get-Command Stop-OscarWslKeepalive -ErrorAction SilentlyContinue) {
        [void](Stop-OscarWslKeepalive -SetPause $true)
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
                    Write-OscarWslOwnerAccountSecurityNotice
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
            'compact' {
                Invoke-CompactWslVhdx
                exit 0
            }
            'patch' {
                Invoke-PatchOscarLinux
                exit 0
            }
            'restart-guest' {
                Invoke-RestartOscarLinuxGuest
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
        $pos = if ($null -ne $_.InvocationInfo) { $_.InvocationInfo.PositionMessage } else { '' }
        Write-Error "$($_.Exception.Message)`n$pos"
        exit 1
    }
}
