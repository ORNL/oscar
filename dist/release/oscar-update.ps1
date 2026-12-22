#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Signed System Updater Scheduled Task Installer & oscar-ctl Shim (Windows).
Manages the OSCAR-UpdateAgent Windows Scheduled Task and delegates runtime update
discovery, Ed25519 signature verification, staging, apply/rollback, bridge polling,
and post-upgrade pruning to `oscar-ctl update`.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Position = 0)]
    [string]$Action = 'help',
    [string]$Version = '',
    [string]$Channel = '',
    [string]$FromZip = '',
    [string]$Sha256 = '',
    [switch]$Staged,
    [switch]$BackupFirst,
    [switch]$AllowUnsigned,
    [switch]$AllowDowngrade,
    [switch]$CompactVhdx,
    [ValidateRange(0, 3600)]
    [int]$WaitForBackupSeconds = 1800,
    [switch]$Json,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ExtraArgs = @()
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath
$SelfScript = Join-Path $ScriptRoot 'oscar-update.ps1'
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    $rtHelperItem = Get-Item -LiteralPath $RuntimeHelperPath -Force
    if (($rtHelperItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing reparse-point runtime helper: $RuntimeHelperPath"
    }
    . $RuntimeHelperPath
}

$AgentTaskName = 'OSCAR-UpdateAgent'
$ProgramDataRoot = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
$DisabledMarker = Join-Path $ProgramDataRoot 'OSCAR\update-bridge.disabled'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Assert-Administrator {
    if ($env:OSCAR_UPDATE_ALLOW_NONADMIN -eq '1') { return }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this command from an Administrator PowerShell window.'
    }
}

function Get-EnvFileValue([string]$Key, [string]$DefaultValue = '') {
    $envPath = Join-Path $ScriptRoot '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) { return $DefaultValue }
    $item = Get-Item -LiteralPath $envPath -Force
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $DefaultValue }
    foreach ($line in [System.IO.File]::ReadAllLines($envPath)) {
        if ($line -match "^\s*$([regex]::Escape($Key))\s*=(.*)$") {
            return $Matches[1].Trim()
        }
    }
    return $DefaultValue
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
    throw "ERROR: oscar-ctl binary not found under $ScriptRoot\bin\ or repo build output."
}

function Invoke-UpdateCtl([string[]]$CtlArgs, [switch]$IgnoreErrors) {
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

function Enable-UiBridge {
    param([switch]$AutoInstall)
    Assert-Administrator
    $guiPref = (Get-EnvFileValue -Key 'OSCAR_GUI_UPDATE' -DefaultValue 'enabled').ToLowerInvariant()
    if ($AutoInstall -and ((Test-Path -LiteralPath $DisabledMarker) -or ($guiPref -eq 'disabled') -or ($guiPref -eq 'false'))) {
        try { Invoke-UpdateCtl @('update', 'write-idle-status', '--dir', $ScriptRoot, '--preserve-terminal') -IgnoreErrors } catch {}
        return
    }
    if (-not $AutoInstall) {
        Remove-Item -LiteralPath $DisabledMarker -Force -ErrorAction SilentlyContinue
    }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $taskAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$SelfScript`" poll-bridge"
    $triggerBoot = New-ScheduledTaskTrigger -AtStartup
    $triggerRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
    # Register-ScheduledTask -Force updates the definition cleanly without killing any currently running upgrade process.
    Register-ScheduledTask -TaskName $AgentTaskName -Action $taskAction -Trigger @($triggerBoot, $triggerRepeat) -Settings $settings -Principal $principal -Force | Out-Null

    $statusArgs = @('update', 'write-idle-status', '--dir', $ScriptRoot, '--action', 'enable-ui-bridge', '--message', 'GUI System Update agent active.')
    if ($AutoInstall) { $statusArgs += '--preserve-terminal' }
    try { Invoke-UpdateCtl $statusArgs -IgnoreErrors } catch {}
    if (-not $AutoInstall) {
        Write-Host 'Enabled zero-login GUI System Update bridge (OSCAR-UpdateAgent).' -ForegroundColor Green
    }
}

function Disable-UiBridge {
    Assert-Administrator
    New-Item -ItemType Directory -Path (Split-Path -Parent $DisabledMarker) -Force | Out-Null
    [System.IO.File]::WriteAllText($DisabledMarker, 'disabled', $Utf8NoBom)
    Unregister-ScheduledTask -TaskName $AgentTaskName -Confirm:$false -ErrorAction SilentlyContinue
    try { Invoke-UpdateCtl @('update', 'write-idle-status', '--dir', $ScriptRoot, '--action', 'disable-ui-bridge', '--message', 'GUI System Update bridge disabled.') -IgnoreErrors } catch {}
    Write-Host 'Disabled OSCAR GUI System Update host bridge.'
}

function Show-Usage {
    Write-Host 'Usage:'
    Write-Host '  .\oscar.bat update check [--channel stable|dev] [-Json]'
    Write-Host '  .\oscar.bat update apply [--channel stable|dev] [-Version X.Y.Z] [-FromZip FILE] [-Sha256 HEX] [-BackupFirst] [-WaitForBackupSeconds 0..3600] [-AllowUnsigned] [-AllowDowngrade] [-CompactVhdx]'
    Write-Host '  .\oscar.bat update channel [stable|dev]'
    Write-Host '  .\oscar.bat update status [-Json]'
    Write-Host '  .\oscar.bat update enable-ui-bridge | disable-ui-bridge'
}

if ($env:OSCAR_UPDATE_TEST_MODE -eq '1') {
    return
}

$normAction = if ($null -ne $Action) { $Action.Trim().ToLowerInvariant() } else { 'help' }
switch ($normAction) {
    'enable-ui-bridge'  { Enable-UiBridge }
    'install-agent'     { Enable-UiBridge -AutoInstall }
    'disable-ui-bridge' { Disable-UiBridge }
    'help'              { Show-Usage }
    '--help'            { Show-Usage }
    '-help'             { Show-Usage }
    '-h'                { Show-Usage }
    default {
        $ctlArgs = New-Object 'System.Collections.Generic.List[string]'
        [void]$ctlArgs.Add('update')
        [void]$ctlArgs.Add($normAction)
        [void]$ctlArgs.Add('--dir')
        [void]$ctlArgs.Add($ScriptRoot)
        if ($normAction -eq 'channel') {
            if (-not [string]::IsNullOrWhiteSpace($Channel)) {
                [void]$ctlArgs.Add($Channel)
            }
        } else {
            if (-not [string]::IsNullOrWhiteSpace($Channel)) { [void]$ctlArgs.Add('--channel'); [void]$ctlArgs.Add($Channel) }
            if (-not [string]::IsNullOrWhiteSpace($Version)) { [void]$ctlArgs.Add('--version'); [void]$ctlArgs.Add($Version) }
            if (-not [string]::IsNullOrWhiteSpace($FromZip)) { [void]$ctlArgs.Add('--from-zip'); [void]$ctlArgs.Add($FromZip) }
            if (-not [string]::IsNullOrWhiteSpace($Sha256)) { [void]$ctlArgs.Add('--sha256'); [void]$ctlArgs.Add($Sha256) }
            if ($Staged) { [void]$ctlArgs.Add('--staged') }
            if ($BackupFirst) { [void]$ctlArgs.Add('--backup-first') }
            if ($AllowUnsigned) { [void]$ctlArgs.Add('--allow-unsigned') }
            if ($AllowDowngrade) { [void]$ctlArgs.Add('--allow-downgrade') }
            if ($CompactVhdx) { [void]$ctlArgs.Add('--compact-vhdx') }
            if ($PSBoundParameters.ContainsKey('WaitForBackupSeconds')) {
                [void]$ctlArgs.Add('--wait-for-backup-seconds')
                [void]$ctlArgs.Add([string]$WaitForBackupSeconds)
            }
            if ($Json) { [void]$ctlArgs.Add('--json') }
        }
        foreach ($extra in @($ExtraArgs)) {
            if ($null -ne $extra) { [void]$ctlArgs.Add([string]$extra) }
        }
        Invoke-UpdateCtl @($ctlArgs.ToArray())
    }
}
