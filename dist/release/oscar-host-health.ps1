#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Read-Only Host Health Telemetry Scheduled Task Installer & oscar-ctl Shim (Windows).
Manages the OSCAR-HostHealth Windows Scheduled Task and delegates runtime telemetry
collection and status inspection (`snapshot`, `status`) to `oscar-ctl host-health`.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Subcommand = 'status',
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArgs = @()
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    $rtHelperItem = Get-Item -LiteralPath $RuntimeHelperPath -Force
    if (($rtHelperItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing reparse-point runtime helper: $RuntimeHelperPath"
    }
    . $RuntimeHelperPath
}

$HostHealthDir = Join-Path $ScriptRoot 'host-health'
$StatusFile = Join-Path $HostHealthDir 'status.json'
$TaskName = 'OSCAR-HostHealth'
$LegacyTaskNames = @('OSCAR-Host-Health-Monitor')

function Remove-LegacyHostHealthTasks {
    foreach ($legacyName in $LegacyTaskNames) {
        if (Get-ScheduledTask -TaskName $legacyName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $legacyName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $legacyName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
    }
}

function Fail([string]$Message) {
    Write-Error $Message
    exit 1
}

function Assert-Administrator {
    if ($env:OSCAR_HOST_HEALTH_ALLOW_NONADMIN -eq '1' -or $env:OSCAR_HOST_HEALTH_ALLOW_NONROOT -eq '1') { return }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Fail 'Run this command from an Administrator PowerShell window.'
    }
}

function Assert-NotReparsePoint([string]$PathToCheck, [string]$Label) {
    if (Test-Path -LiteralPath $PathToCheck) {
        $item = Get-Item -LiteralPath $PathToCheck -Force
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "$Label must not be a symlink or junction: $PathToCheck"
        }
    }
}

function Assert-HostHealthPathsSafe {
    Assert-NotReparsePoint $ScriptRoot 'Release directory'
    Assert-NotReparsePoint $HostHealthDir 'Host health directory'
    Assert-NotReparsePoint $StatusFile 'Host health status file'
}

function Ensure-HostHealthDirectory {
    Assert-HostHealthPathsSafe
    if (-not (Test-Path -LiteralPath $HostHealthDir -PathType Container)) {
        New-Item -ItemType Directory -Path $HostHealthDir -Force | Out-Null
    }
}

function Resolve-LocalOscarCtl {
    if (Get-Command Resolve-OscarCtlBinary -ErrorAction SilentlyContinue) {
        return (Resolve-OscarCtlBinary -BaseDir $ScriptRoot)
    }
    $cands = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_CTL_BIN)) {
        [void]$cands.Add($env:OSCAR_CTL_BIN.Trim())
    } else {
        [void]$cands.Add((Join-Path $ScriptRoot 'bin\oscar-ctl-windows-amd64.exe'))
        try { [void]$cands.Add([System.IO.Path]::GetFullPath((Join-Path $ScriptRoot '..\..\build\oscar-ctl\bin\oscar-ctl-windows-amd64.exe'))) } catch {}
    }
    foreach ($c in $cands) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path -LiteralPath $c -PathType Leaf)) {
            $fi = Get-Item -LiteralPath $c -Force -ErrorAction SilentlyContinue
            if ($null -ne $fi -and (-not $fi.PSIsContainer) -and (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                return $fi.FullName
            }
        }
    }
    Fail "oscar-ctl binary not found under $ScriptRoot\bin\ or repo build output."
}

function Invoke-HostHealthCtl([string[]]$CtlArgs, [switch]$IgnoreErrors) {
    $ctlExe = Resolve-LocalOscarCtl
    $prevRelDir = $env:OSCAR_RELEASE_DIR
    $prevEap = $ErrorActionPreference
    try {
        $env:OSCAR_RELEASE_DIR = $ScriptRoot
        $ErrorActionPreference = 'Continue'
        if ($IgnoreErrors) {
            & $ctlExe @CtlArgs *> $null
            $global:LASTEXITCODE = 0
            return
        }
        & $ctlExe @CtlArgs
        $rc = [int]$LASTEXITCODE
        if ($rc -ne 0) { exit $rc }
    } finally {
        $ErrorActionPreference = $prevEap
        if ($null -eq $prevRelDir) { Remove-Item Env:OSCAR_RELEASE_DIR -ErrorAction SilentlyContinue } else { $env:OSCAR_RELEASE_DIR = $prevRelDir }
    }
}

function Show-Usage {
    @'
OSCAR Read-Only Host Health Telemetry (Windows)

Usage:
  .\oscar.bat host-health snapshot [-Json] [-Quiet]  Collect and publish .\host-health\status.json
  .\oscar.bat host-health status [-Json]             Display the latest published host health snapshot
  .\oscar.bat host-health install [-Quiet]           Install 5-minute Scheduled Task (OSCAR-HostHealth)
  .\oscar.bat host-health uninstall [-PurgeSnapshot] Remove Scheduled Task and optionally delete status.json
  .\oscar.bat host-health help                       Show this usage message
'@ | Write-Host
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
        Remove-LegacyHostHealthTasks
        if (-not $quiet) {
            Write-Host "Installed Scheduled Task '$TaskName' (5-minute host health snapshot)." -ForegroundColor Green
        }
    }

    if ($quiet) {
        try { Invoke-HostHealthCtl @('host-health', 'snapshot', '--dir', $ScriptRoot, '--quiet') -IgnoreErrors } catch {}
    } else {
        Invoke-HostHealthCtl @('host-health', 'snapshot', '--dir', $ScriptRoot)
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

    Assert-Administrator
    if ($env:OSCAR_HOST_HEALTH_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        Remove-LegacyHostHealthTasks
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
    'snapshot'      { Invoke-HostHealthCtl (@('host-health', 'snapshot', '--dir', $ScriptRoot) + @($RemainingArgs)) }
    'status'        { Invoke-HostHealthCtl (@('host-health', 'status', '--dir', $ScriptRoot) + @($RemainingArgs)) }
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
