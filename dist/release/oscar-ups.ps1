#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Native UPS Monitoring Scheduled Task Installer & oscar-ctl Shim (Windows).
Manages the OSCAR-UPS-Monitor Windows Scheduled Task and delegates runtime UPS
polling, watch loop, simulation, config persistence, and ordered controlled
shutdown to `oscar-ctl ups`.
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

$UpsDir = Join-Path $ScriptRoot 'ups'
$StatusFile = Join-Path $UpsDir 'status.json'
$ProgramDataDir = if ($env:ProgramData) { $env:ProgramData } else { 'C:\ProgramData' }
$ConfigFile = if ($env:OSCAR_UPS_CONFIG_FILE) { $env:OSCAR_UPS_CONFIG_FILE } else { Join-Path $ProgramDataDir 'OSCAR\ups.json' }
$TaskName = 'OSCAR-UPS-Monitor'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Fail([string]$Message) {
    Write-Error $Message
    exit 1
}

function Assert-Administrator {
    if ($env:OSCAR_UPS_ALLOW_NONROOT -eq '1') { return }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Fail 'Run this command from an Administrator PowerShell window.'
    }
}

function Assert-UpsPathsSafe {
    foreach ($pair in @(@($ScriptRoot, 'Release directory'), @($UpsDir, 'UPS status directory'), @($StatusFile, 'UPS status file'))) {
        if (Test-Path -LiteralPath $pair[0]) {
            $item = Get-Item -LiteralPath $pair[0] -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                Fail "$($pair[1]) must not be a symlink or junction: $($pair[0])"
            }
        }
    }
}

function Test-UpsConfigEnabled {
    if (-not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) { return $false }
    $item = Get-Item -LiteralPath $ConfigFile -Force
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        Fail "UPS config file must not be a symlink or junction: $ConfigFile"
    }
    try {
        $raw = [System.IO.File]::ReadAllText($ConfigFile, $Utf8NoBom)
        $parsed = $raw | ConvertFrom-Json
        return [bool]($null -ne $parsed -and $parsed.enabled -is [bool] -and $parsed.enabled)
    } catch {
        return $false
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

function Invoke-UpsCtl([string[]]$CtlArgs, [switch]$IgnoreErrors) {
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

function Invoke-RemoveAgent([switch]$Quiet) {
    Assert-Administrator
    if ($env:OSCAR_UPS_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            try {
                Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                    Where-Object { $_.ProcessId -ne $PID -and $null -ne $_.CommandLine -and $_.CommandLine -match 'oscar-ups\.ps1' -and $_.CommandLine -match 'agent-watch' } |
                    ForEach-Object {
                        try {
                            & taskkill.exe /T /F /PID $_.ProcessId *> $null
                            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
                        } catch {}
                    }
            } catch {}
            try {
                Get-CimInstance Win32_Process -Filter "Name LIKE 'oscar-ctl%.exe'" -ErrorAction SilentlyContinue |
                    Where-Object { $_.ProcessId -ne $PID -and $null -ne $_.CommandLine -and $_.CommandLine -match '\bups\s+agent-watch\b' } |
                    ForEach-Object {
                        try {
                            & taskkill.exe /T /F /PID $_.ProcessId *> $null
                            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
                        } catch {}
                    }
            } catch {}
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
    }
    if (-not $Quiet) {
        Write-Host 'Removed OSCAR UPS monitoring Scheduled Task.' -ForegroundColor Green
    }
}

function Invoke-InstallAgent {
    Assert-Administrator
    Assert-UpsPathsSafe
    if (-not (Test-Path -LiteralPath $UpsDir -PathType Container)) {
        New-Item -ItemType Directory -Path $UpsDir -Force | Out-Null
    }

    if (-not (Test-UpsConfigEnabled)) {
        Invoke-RemoveAgent -Quiet
        if (-not (Test-Path -LiteralPath $StatusFile -PathType Leaf)) {
            try { Invoke-UpsCtl @('ups', 'poll', '--dir', $ScriptRoot, '--dry-run') -IgnoreErrors } catch {}
        }
        return
    }

    if ($env:OSCAR_UPS_SKIP_TASK -ne '1') {
        Invoke-RemoveAgent -Quiet
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $selfScript = Join-Path $ScriptRoot 'oscar-ups.ps1'
        $action = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$selfScript`" agent-watch" -WorkingDirectory $ScriptRoot
        $triggerBoot = New-ScheduledTaskTrigger -AtStartup
        $triggerKeepAlive = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 6
        $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($triggerBoot, $triggerKeepAlive) -Settings $settings -Principal $principal -Force | Out-Null
        Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Write-Host "Installed and started Scheduled Task '$TaskName' (10s polling loop)." -ForegroundColor Green
    }

    try { Invoke-UpsCtl @('ups', 'poll', '--dir', $ScriptRoot, '--dry-run') -IgnoreErrors } catch {}
}

function Invoke-Configure([string[]]$Tokens) {
    $disable = $false
    foreach ($tok in @($Tokens)) {
        if ($tok -match '^(-Help|--help|-h)$') { Show-Usage; return }
        if ($tok -match '^(-Disable|--disable)$') { $disable = $true }
    }
    Assert-Administrator
    Invoke-UpsCtl (@('ups', 'configure', '--dir', $ScriptRoot) + @($Tokens))
    if ($disable) {
        Invoke-RemoveAgent -Quiet
    } else {
        Invoke-InstallAgent
    }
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

$normCmd = if ($null -ne $Subcommand) { $Subcommand.Trim().ToLowerInvariant() } else { 'status' }
switch ($normCmd) {
    'configure'     { Invoke-Configure $RemainingArgs }
    'install-agent' { Invoke-InstallAgent }
    'remove-agent'  { Invoke-RemoveAgent }
    'poll'          { Invoke-UpsCtl (@('ups', 'poll', '--dir', $ScriptRoot) + @($RemainingArgs)) }
    'shutdown'      { Invoke-UpsCtl (@('ups', 'shutdown', '--dir', $ScriptRoot) + @($RemainingArgs)) }
    'status'        { Invoke-UpsCtl (@('ups', 'status', '--dir', $ScriptRoot) + @($RemainingArgs)) }
    'simulate'      { Invoke-UpsCtl (@('ups', 'simulate', '--dir', $ScriptRoot) + @($RemainingArgs)) }
    'agent-watch'   { Invoke-UpsCtl (@('ups', 'agent-watch', '--dir', $ScriptRoot) + @($RemainingArgs)) }
    'help'          { Show-Usage }
    '--help'        { Show-Usage }
    '-help'         { Show-Usage }
    '-h'            { Show-Usage }
    default         { Fail "Unknown ups subcommand: $Subcommand (run '.\oscar.bat ups help')" }
}
