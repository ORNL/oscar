#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Detached Host-Agent Admin Bridge Scheduled Task Installer & oscar-ctl Shim (Windows).
Manages the OSCAR-HostAdminAgent Windows Scheduled Task and delegates runtime request
brokering, heartbeat publishing, watch loops, and status inspection to `oscar-ctl host-admin`.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Subcommand = 'help',
    [switch]$Json,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ExtraArgs = @()
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$SelfScriptPath = $MyInvocation.MyCommand.Path
$SelfItem = Get-Item -LiteralPath $SelfScriptPath -Force -ErrorAction Stop
if (($SelfItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
    Write-Error "ERROR: Refusing to execute symlinked or reparse-point script: $SelfScriptPath"
    exit 1
}

$ScriptRoot = [System.IO.Path]::GetFullPath((Split-Path -Parent $SelfScriptPath))
$SelfScript = Join-Path $ScriptRoot 'oscar-host-admin.ps1'
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    $rtHelperItem = Get-Item -LiteralPath $RuntimeHelperPath -Force
    if (($rtHelperItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        Write-Error "ERROR: Refusing reparse-point runtime helper: $RuntimeHelperPath"
        exit 1
    }
    . $RuntimeHelperPath
}

$ProgramDataRoot = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
$AgentTaskName = 'OSCAR-HostAdminAgent'
$DisabledMarker = Join-Path $ProgramDataRoot 'OSCAR\host-admin-bridge.disabled'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Fail([string]$Message) {
    Write-Error $Message
    exit 1
}

function Assert-Administrator {
    if ($env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN -eq '1') { return }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Fail 'Run this command from an Administrator PowerShell window.'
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
    Fail "oscar-ctl binary not found under $ScriptRoot\bin\ or repo build output."
}

function Invoke-HostAdminCtl([string[]]$CtlArgs, [switch]$IgnoreErrors) {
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

function Stop-RunningHostAdminWatchers {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        try {
            Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessId -ne $PID -and $null -ne $_.CommandLine -and $_.CommandLine -match 'oscar-host-admin\.ps1' -and $_.CommandLine -match 'agent-watch' } |
                ForEach-Object {
                    try {
                        & taskkill.exe /T /F /PID $_.ProcessId *> $null
                        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
                    } catch {}
                }
        } catch {}
        try {
            Get-CimInstance Win32_Process -Filter "Name LIKE 'oscar-ctl%.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessId -ne $PID -and $null -ne $_.CommandLine -and $_.CommandLine -match '\bhost-admin\s+agent-watch\b' } |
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

function Invoke-InstallAgent {
    Assert-Administrator
    $bridgePref = (Get-EnvFileValue -Key 'OSCAR_HOST_ADMIN_BRIDGE' -DefaultValue 'enabled').ToLowerInvariant()
    if ($bridgePref -eq 'disabled') {
        try { Invoke-HostAdminCtl @('host-admin', 'heartbeat', '--dir', $ScriptRoot, '--inactive', '--allow-offline') -IgnoreErrors } catch {}
        Write-Host 'OSCAR host-admin bridge is disabled via OSCAR_HOST_ADMIN_BRIDGE=disabled.' -ForegroundColor Yellow
        return
    }
    Remove-Item -LiteralPath $DisabledMarker -Force -ErrorAction SilentlyContinue

    if ($env:OSCAR_HOST_ADMIN_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $AgentTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        Stop-RunningHostAdminWatchers
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $taskAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$SelfScript`" agent-watch" -WorkingDirectory $ScriptRoot
        $triggerBoot = New-ScheduledTaskTrigger -AtStartup
        $triggerKeepAlive = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 7
        $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName $AgentTaskName -Action $taskAction -Trigger @($triggerBoot, $triggerKeepAlive) -Settings $settings -Principal $principal -Force | Out-Null
        Start-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
        Write-Host "Installed and started Scheduled Task '$AgentTaskName' (5s detached host-admin bridge)." -ForegroundColor Green
    }

    try { Invoke-HostAdminCtl @('host-admin', 'heartbeat', '--dir', $ScriptRoot) -IgnoreErrors } catch {}
}

function Invoke-UninstallAgent {
    Assert-Administrator
    $markerDir = Split-Path -Parent $DisabledMarker
    if (-not (Test-Path -LiteralPath $markerDir -PathType Container)) {
        New-Item -ItemType Directory -Path $markerDir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($DisabledMarker, "disabled`n", $Utf8NoBom)

    if ($env:OSCAR_HOST_ADMIN_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $AgentTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        Stop-RunningHostAdminWatchers
    }

    try { Invoke-HostAdminCtl @('host-admin', 'heartbeat', '--dir', $ScriptRoot, '--inactive', '--allow-offline') -IgnoreErrors } catch {}
    Write-Host "Removed OSCAR Detached Host-Agent Admin Bridge task '$AgentTaskName'." -ForegroundColor Yellow
}

function Show-Usage {
    @'
OSCAR Detached Host-Agent Admin Bridge (Windows 11 + WSL 2)

Usage:
  .\oscar.bat host-admin install-agent     Install and start the OSCAR-HostAdminAgent Scheduled Task (5s loop)
  .\oscar.bat host-admin uninstall-agent   Stop and remove the OSCAR-HostAdminAgent Scheduled Task
  .\oscar.bat host-admin process-once      Process at most one queued request and publish heartbeat
  .\oscar.bat host-admin status [-Json]    Display bridge agent status and recent task summaries
  .\oscar.bat host-admin help              Show this usage message
'@ | Write-Host
}

$normCmd = if ($null -ne $Subcommand) { $Subcommand.Trim().ToLowerInvariant() } else { 'help' }
$forwardArgs = New-Object 'System.Collections.Generic.List[string]'
if ($Json) { [void]$forwardArgs.Add('--json') }
foreach ($a in @($ExtraArgs)) {
    if ($null -ne $a) { [void]$forwardArgs.Add([string]$a) }
}

switch ($normCmd) {
    'status'          { Invoke-HostAdminCtl (@('host-admin', 'status', '--dir', $ScriptRoot) + @($forwardArgs.ToArray())) }
    'process-once'    { Invoke-HostAdminCtl (@('host-admin', 'process-once', '--dir', $ScriptRoot) + @($forwardArgs.ToArray())) }
    'heartbeat'       { Invoke-HostAdminCtl (@('host-admin', 'heartbeat', '--dir', $ScriptRoot) + @($forwardArgs.ToArray())) }
    'agent-watch'     { Invoke-HostAdminCtl (@('host-admin', 'agent-watch', '--dir', $ScriptRoot) + @($forwardArgs.ToArray())) }
    'install-agent'   { Invoke-InstallAgent }
    'uninstall-agent' { Invoke-UninstallAgent }
    'help'            { Show-Usage }
    '--help'          { Show-Usage }
    '-help'           { Show-Usage }
    '-h'              { Show-Usage }
    default           { Show-Usage; Fail "Unknown host-admin subcommand: $Subcommand" }
}
