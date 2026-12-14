#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Maintenance Utility (Windows 11 Dedicated-Admin & Multi-Admin S4U GUI)

Provides a guided, zero-CLI Windows Forms utility for recurring Windows 11
wsl-native (OSCAR-Linux) host maintenance:
  - System & Security Posture Audit (configure-windows-host.ps1 -Mode check)
  - OSCAR-Linux Security Patching (online or air-gapped -DockerDebDir)
  - Controlled OSCAR-Linux Guest Restart (with wait-for-backup & Cancel Wait)
  - Safe Non-Sparse WSL 2 VHDX Compaction (with live slack preview & Cancel Wait)
  - USB NVMe Backup Status & Manual Sync
  - Queued OSCAR Upgrade (GitHub zero-login or offline .zip with WAITING_FOR_BACKUP & Cancel Wait)
  - Support Bundle Export & Runtime Status

Security Architecture:
  - Installed under All-Users Start Menu with SLDF_RUNAS_USER (triggers native Windows UAC).
  - Direct Path: When the elevated Administrator SID matches ownerSid in
    C:\ProgramData\OSCAR\runtime.json, executes actions directly.
  - Multi-Admin S4U Broker Path: When another authorized member of
    BUILTIN\Administrators (or OSCAR_MAINTENANCE_ADMIN_GROUP) elevates, host-only
    checks run directly while WSL-bound actions dispatch through the Admin-only
    queue (C:\ProgramData\OSCAR\maintenance-queue) to the on-demand
    OSCAR-Maintenance-Worker S4U Scheduled Task owned by ownerSid with zero
    shared password and per-admin audit logging.
#>
[CmdletBinding()]
param(
    [switch]$WorkerProcessQueue,
    [switch]$InstallShortcut,
    [switch]$StatusJson,
    [string]$DispatchAction = '',
    [string]$ActionParamsJson = '{}',
    [string]$ActionParamsBase64 = '',
    [switch]$DryRun,
    [switch]$NoElevate
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$SelfScript = $MyInvocation.MyCommand.Path
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    $rtItem = Get-Item -LiteralPath $RuntimeHelperPath -Force
    if (($rtItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing reparse-point runtime helper: $RuntimeHelperPath"
    }
    . $RuntimeHelperPath
}

$AllowedBrokerActions = @(
    'patch',
    'restart-guest',
    'compact',
    'usb-backup-status',
    'usb-backup-sync',
    'upgrade',
    'support-bundle',
    'host-status'
)

$HostOnlyActions = @(
    'host-posture',
    'host-status'
)

function Get-OscarMaintenanceVersion {
    $envPath = Join-Path $ScriptRoot '.env'
    foreach ($candidate in @($envPath, (Join-Path $ScriptRoot '.env.example'))) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            foreach ($line in [IO.File]::ReadAllLines($candidate)) {
                if ($line -cmatch '^OSCAR_VERSION=(.+)$') {
                    return $Matches[1].Trim()
                }
            }
        }
    }
    return 'unknown'
}

function Read-SafeJsonFile([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        return $null
    }
    try {
        $raw = [IO.File]::ReadAllText($Path, $Utf8NoBom).TrimStart([char]0xFEFF)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Get-PropSafe($Obj, [string]$Name, $DefaultValue = $null) {
    if ($null -eq $Obj) { return $DefaultValue }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $DefaultValue }
    return $p.Value
}

function Format-BytesGib([object]$Bytes) {
    if ($null -eq $Bytes) { return 'n/a' }
    $val = 0.0
    if (-not [double]::TryParse([string]$Bytes, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$val)) {
        return 'n/a'
    }
    return ('{0:N1} GiB' -f ($val / 1073741824.0))
}

function Get-OscarMaintenanceStatusSummary {
    $rt = if (Get-Command Get-OscarWindowsRuntime -ErrorAction SilentlyContinue) {
        Get-OscarWindowsRuntime
    } else {
        [pscustomobject]@{ Runtime = 'docker-desktop'; WslDistro = 'OSCAR-Linux'; OwnerSid = ''; InstallDir = '' }
    }
    $auth = if (Get-Command Test-OscarMaintenanceAdminAuthorized -ErrorAction SilentlyContinue) {
        Test-OscarMaintenanceAdminAuthorized
    } else {
        [pscustomobject]@{ Authorized = $false; Reason = 'Runtime helper missing'; IsOwner = $false; AccountName = ''; Sid = '' }
    }

    $healthDoc = Read-SafeJsonFile (Join-Path $ScriptRoot 'host-health\status.json')
    $updateStatus = $null
    $ipcUpdate = Join-Path $ScriptRoot 'host-ipc\update-control\status.json'
    if (Test-Path -LiteralPath $ipcUpdate -PathType Leaf) {
        $updateStatus = Read-SafeJsonFile $ipcUpdate
    }

    $execMode = if ($rt.Runtime -cne 'wsl-native' -or $auth.IsOwner -or [string]::IsNullOrWhiteSpace($rt.OwnerSid)) {
        'direct'
    } else {
        's4u-broker'
    }

    $workerInstalled = $false
    if (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue) {
        $wt = Get-ScheduledTask -TaskName 'OSCAR-Maintenance-Worker' -ErrorAction SilentlyContinue
        $workerInstalled = ($null -ne $wt)
    }

    $shortcutPath = if (Get-Command Get-OscarMaintenanceShortcutPath -ErrorAction SilentlyContinue) {
        Get-OscarMaintenanceShortcutPath
    } else {
        ''
    }

    return [ordered]@{
        version                        = Get-OscarMaintenanceVersion
        releaseDir                     = $ScriptRoot
        runtime                        = $rt.Runtime
        wslDistro                      = $rt.WslDistro
        ownerSid                       = $rt.OwnerSid
        currentAccount                 = $auth.AccountName
        currentSid                     = $auth.Sid
        authorized                     = [bool]$auth.Authorized
        authorizationReason            = $auth.Reason
        isOwner                        = [bool]$auth.IsOwner
        executionMode                  = $execMode
        workerTaskInstalled            = $workerInstalled
        shortcutInstalled              = (-not [string]::IsNullOrWhiteSpace($shortcutPath) -and (Test-Path -LiteralPath $shortcutPath -PathType Leaf))
        diskUsedPct                    = Get-PropSafe $healthDoc 'diskUsedPct' $null
        ntpSynced                      = Get-PropSafe $healthDoc 'ntpSynced' $null
        hostWatchdogActive             = Get-PropSafe $healthDoc 'hostWatchdogActive' $null
        backupEnabled                  = Get-PropSafe $healthDoc 'backupEnabled' $null
        hoursSinceVerifiedBackup       = Get-PropSafe $healthDoc 'hoursSinceVerifiedBackup' $null
        backupVerifyPassed             = Get-PropSafe $healthDoc 'backupVerifyPassed' $null
        wslVhdxBytes                   = Get-PropSafe $healthDoc 'wslVhdxBytes' $null
        wslVhdxExt4UsedBytes           = Get-PropSafe $healthDoc 'wslVhdxExt4UsedBytes' $null
        wslVhdxSlackBytes              = Get-PropSafe $healthDoc 'wslVhdxSlackBytes' $null
        wslGuestRebootRequired         = Get-PropSafe $healthDoc 'wslGuestRebootRequired' $null
        wslGuestPendingSecurityUpdates = Get-PropSafe $healthDoc 'wslGuestPendingSecurityUpdates' $null
        wslGuestLastPatchedAt          = Get-PropSafe $healthDoc 'wslGuestLastPatchedAt' $null
        updateState                    = Get-PropSafe $updateStatus 'state' 'IDLE'
        healthUpdatedAt                = Get-PropSafe $healthDoc 'updatedAt' $null
    }
}

function Write-MaintenanceAuditRecord {
    param(
        [string]$QueueDir,
        [hashtable]$Record
    )
    try {
        $auditPath = Join-Path $QueueDir 'audit.jsonl'
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) {
            Assert-OscarRuntimeNoReparse $auditPath
        }
        $line = ($Record | ConvertTo-Json -Depth 5 -Compress) + "`n"
        [IO.File]::AppendAllText($auditPath, $line, $Utf8NoBom)
    } catch {}
    try {
        $msg = "OSCAR Maintenance Utility audit: action=$($Record.action) req=$($Record.requestId) submittedBy=$($Record.submittedByAccount) status=$($Record.status) exitCode=$($Record.exitCode)"
        Write-EventLog -LogName Application -Source 'Application' -EventId 4450 -EntryType Information -Message $msg -ErrorAction SilentlyContinue
    } catch {}
}

function Build-ActionCommandSpec {
    param(
        [Parameter(Mandatory = $true)][string]$ActionName,
        [hashtable]$Params = @{},
        [string]$CancelFilePath = '',
        [string]$ProgressFilePath = ''
    )
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $waitSec = 1800
    if ($Params.ContainsKey('waitForBackupSeconds') -and $null -ne $Params['waitForBackupSeconds']) {
        $parsedW = 0
        if ([int]::TryParse([string]$Params['waitForBackupSeconds'], [ref]$parsedW) -and $parsedW -ge 0 -and $parsedW -le 3600) {
            $waitSec = $parsedW
        }
    }

    switch ($ActionName) {
        'host-posture' {
            $cfgScript = Join-Path $ScriptRoot 'configure-windows-host.ps1'
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $cfgScript, '-Mode', 'check')
                WaitCapable = $false
                UsesUpdateCancel = $false
            }
        }
        'host-status' {
            $setupScript = Join-Path $ScriptRoot 'oscar-setup.ps1'
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $setupScript, 'status')
                WaitCapable = $false
                UsesUpdateCancel = $false
            }
        }
        'patch' {
            $migScript = Join-Path $ScriptRoot 'oscar-migrate-wsl.ps1'
            $argsList = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $migScript, '-Mode', 'patch')
            if ($Params.ContainsKey('includeDocker') -and [bool]$Params['includeDocker']) {
                $argsList += '-IncludeDocker'
            }
            if ($Params.ContainsKey('dockerDebDir') -and -not [string]::IsNullOrWhiteSpace([string]$Params['dockerDebDir'])) {
                $argsList += @('-DockerDebDir', [string]$Params['dockerDebDir'])
            }
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = $argsList
                WaitCapable = $false
                UsesUpdateCancel = $false
            }
        }
        'restart-guest' {
            $migScript = Join-Path $ScriptRoot 'oscar-migrate-wsl.ps1'
            $argsList = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $migScript, '-Mode', 'restart-guest', '-WaitForIdleSeconds', [string]$waitSec)
            if (-not [string]::IsNullOrWhiteSpace($CancelFilePath)) { $argsList += @('-CancelFile', $CancelFilePath) }
            if (-not [string]::IsNullOrWhiteSpace($ProgressFilePath)) { $argsList += @('-ProgressFile', $ProgressFilePath) }
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = $argsList
                WaitCapable = $true
                UsesUpdateCancel = $false
            }
        }
        'compact' {
            $migScript = Join-Path $ScriptRoot 'oscar-migrate-wsl.ps1'
            $argsList = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $migScript, '-Mode', 'compact', '-Confirm', 'COMPACT', '-WaitForIdleSeconds', [string]$waitSec)
            if (-not [string]::IsNullOrWhiteSpace($CancelFilePath)) { $argsList += @('-CancelFile', $CancelFilePath) }
            if (-not [string]::IsNullOrWhiteSpace($ProgressFilePath)) { $argsList += @('-ProgressFile', $ProgressFilePath) }
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = $argsList
                WaitCapable = $true
                UsesUpdateCancel = $false
            }
        }
        'usb-backup-status' {
            $usbScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $usbScript, 'status')
                WaitCapable = $false
                UsesUpdateCancel = $false
            }
        }
        'usb-backup-sync' {
            $usbScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $usbScript, 'sync')
                WaitCapable = $false
                UsesUpdateCancel = $false
            }
        }
        'upgrade' {
            $updScript = Join-Path $ScriptRoot 'oscar-update.ps1'
            $argsList = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $updScript, 'apply', '-WaitForBackupSeconds', [string]$waitSec)
            if ($Params.ContainsKey('fromZip') -and -not [string]::IsNullOrWhiteSpace([string]$Params['fromZip'])) {
                $argsList += @('-FromZip', [string]$Params['fromZip'])
            }
            if ($Params.ContainsKey('sha256') -and -not [string]::IsNullOrWhiteSpace([string]$Params['sha256'])) {
                $argsList += @('-Sha256', [string]$Params['sha256'])
            }
            if ($Params.ContainsKey('backupFirst') -and [bool]$Params['backupFirst']) {
                $argsList += '-BackupFirst'
            }
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = $argsList
                WaitCapable = $true
                UsesUpdateCancel = $true
            }
        }
        'support-bundle' {
            $setupScript = Join-Path $ScriptRoot 'oscar-setup.ps1'
            $argsList = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $setupScript, 'support-bundle')
            if ($Params.ContainsKey('destination') -and -not [string]::IsNullOrWhiteSpace([string]$Params['destination'])) {
                $argsList += @('-Destination', [string]$Params['destination'])
            }
            return [pscustomobject]@{
                FilePath = $psExe
                Arguments = $argsList
                WaitCapable = $false
                UsesUpdateCancel = $false
            }
        }
        default {
            throw "Unsupported maintenance action: $ActionName"
        }
    }
}

function Copy-OfflineArtifactsToQueueStaging {
    param(
        [Parameter(Mandatory = $true)][string]$QueueDir,
        [Parameter(Mandatory = $true)][string]$RequestId,
        [Parameter(Mandatory = $true)][hashtable]$Params
    )
    $outParams = @{}
    foreach ($k in $Params.Keys) { $outParams[$k] = $Params[$k] }
    $stageRoot = Join-Path (Join-Path $QueueDir 'staging') $RequestId

    if ($outParams.ContainsKey('dockerDebDir') -and -not [string]::IsNullOrWhiteSpace([string]$outParams['dockerDebDir'])) {
        $srcDir = [IO.Path]::GetFullPath([string]$outParams['dockerDebDir'])
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) { Assert-OscarRuntimeNoReparse $srcDir }
        if (-not (Test-Path -LiteralPath $srcDir -PathType Container)) {
            throw "Offline package folder not found: $srcDir"
        }
        $dstDebDir = Join-Path $stageRoot 'debs'
        New-Item -ItemType Directory -Path $dstDebDir -Force | Out-Null
        $debs = @(Get-ChildItem -LiteralPath $srcDir -Filter '*.deb' -File -ErrorAction Stop)
        if ($debs.Count -eq 0) {
            throw "No .deb files found in selected offline folder: $srcDir"
        }
        foreach ($d in $debs) {
            if (($d.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            Copy-Item -LiteralPath $d.FullName -Destination (Join-Path $dstDebDir $d.Name) -Force
        }
        $outParams['dockerDebDir'] = $dstDebDir
    }

    if ($outParams.ContainsKey('fromZip') -and -not [string]::IsNullOrWhiteSpace([string]$outParams['fromZip'])) {
        $srcZip = [IO.Path]::GetFullPath([string]$outParams['fromZip'])
        if (Get-Command Assert-OscarRuntimeNoReparse -ErrorAction SilentlyContinue) { Assert-OscarRuntimeNoReparse $srcZip }
        $zipItem = Get-Item -LiteralPath $srcZip -Force -ErrorAction Stop
        if ($zipItem.PSIsContainer -or (($zipItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Unsafe offline release archive path: $srcZip"
        }
        $dstZipDir = Join-Path $stageRoot 'bundle'
        New-Item -ItemType Directory -Path $dstZipDir -Force | Out-Null
        $dstZip = Join-Path $dstZipDir $zipItem.Name
        Copy-Item -LiteralPath $srcZip -Destination $dstZip -Force
        foreach ($ext in @('.sig', '.sha256', '.minisig')) {
            $sidecar = "$srcZip$ext"
            if (Test-Path -LiteralPath $sidecar -PathType Leaf) {
                Copy-Item -LiteralPath $sidecar -Destination "$dstZip$ext" -Force
            }
        }
        $outParams['fromZip'] = $dstZip
    }

    return $outParams
}

function Submit-BrokerMaintenanceRequest {
    param(
        [Parameter(Mandatory = $true)][string]$ActionName,
        [hashtable]$Params = @{},
        [switch]$DryRunMode
    )
    if ($AllowedBrokerActions -cnotcontains $ActionName) {
        throw "Action '$ActionName' is not allowlisted for Multi-Admin S4U Broker dispatch."
    }
    $auth = Test-OscarMaintenanceAdminAuthorized
    if (-not $auth.Authorized) {
        throw $auth.Reason
    }
    $rt = Get-OscarWindowsRuntime
    $queueDir = Initialize-OscarMaintenanceQueueDirectory -OwnerSid $rt.OwnerSid
    $reqId = [Guid]::NewGuid().ToString('D')
    $stagedParams = Copy-OfflineArtifactsToQueueStaging -QueueDir $queueDir -RequestId $reqId -Params $Params

    $reqDoc = [ordered]@{
        schemaVersion      = 1
        requestId          = $reqId
        action             = $ActionName
        params             = $stagedParams
        releaseDir         = $ScriptRoot
        submittedAtUtc     = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        submittedByAccount = $auth.AccountName
        submittedBySid     = $auth.Sid
    }
    $reqFile = Join-Path (Join-Path $queueDir 'requests') "$reqId.json"
    Write-OscarAtomicUtf8File -DestinationPath $reqFile -Content (($reqDoc | ConvertTo-Json -Depth 6) + "`n")

    if (-not $DryRunMode) {
        if (-not (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue)) {
            throw 'Windows ScheduledTasks module unavailable; cannot wake OSCAR-Maintenance-Worker.'
        }
        $task = Get-ScheduledTask -TaskName 'OSCAR-Maintenance-Worker' -ErrorAction SilentlyContinue
        if ($null -eq $task) {
            throw "Multi-Admin S4U task 'OSCAR-Maintenance-Worker' is not installed. Run '.\configure-windows-host.ps1 -Mode apply' once under the OSCAR owning Administrator account."
        }
        Start-ScheduledTask -TaskName 'OSCAR-Maintenance-Worker'
    }

    return [pscustomobject]@{
        RequestId    = $reqId
        QueueDir     = $queueDir
        LogFile      = Join-Path (Join-Path $queueDir 'logs') "$reqId.log"
        ProgressFile = Join-Path (Join-Path $queueDir 'logs') "$reqId.progress.json"
        ResultFile   = Join-Path (Join-Path $queueDir 'results') "$reqId.json"
        CancelFile   = Join-Path (Join-Path $queueDir 'requests') "$reqId.cancel"
    }
}

function Invoke-BrokerWorkerQueueOnce {
    $rt = Get-OscarWindowsRuntime
    $queueDir = Initialize-OscarMaintenanceQueueDirectory -OwnerSid $rt.OwnerSid
    $reqDir = Join-Path $queueDir 'requests'
    $resDir = Join-Path $queueDir 'results'
    $logDir = Join-Path $queueDir 'logs'
    $stageRoot = Join-Path $queueDir 'staging'

    $curId = [Security.Principal.WindowsIdentity]::GetCurrent()
    $execSid = if ($null -ne $curId -and $null -ne $curId.User) { [string]$curId.User.Value } else { '' }
    if ($rt.Runtime -ceq 'wsl-native' -and -not [string]::IsNullOrWhiteSpace($rt.OwnerSid) -and
        -not [String]::Equals($execSid, $rt.OwnerSid, [StringComparison]::OrdinalIgnoreCase)) {
        throw "OSCAR-Maintenance-Worker must execute under ownerSid $($rt.OwnerSid) (current SID: $execSid)."
    }

    $processedCount = 0
    while ($processedCount -lt 32) {
        $pendingFiles = @(Get-ChildItem -LiteralPath $reqDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object CreationTimeUtc)
        if ($pendingFiles.Count -eq 0) { break }
        $batchHandled = 0
        foreach ($pf in $pendingFiles) {
            if (($pf.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            $reqDoc = Read-SafeJsonFile $pf.FullName
            Remove-Item -LiteralPath $pf.FullName -Force -ErrorAction SilentlyContinue
            $batchHandled++
            $processedCount++
            if ($null -eq $reqDoc) { continue }

            $reqId = ([string](Get-PropSafe $reqDoc 'requestId' '')).Trim()
            if ($reqId -cnotmatch '^[0-9a-fA-F-]{36}$') { continue }
            $actionName = ([string](Get-PropSafe $reqDoc 'action' '')).Trim()
            $submittedByAcct = [string](Get-PropSafe $reqDoc 'submittedByAccount' '')
            $submittedBySid = [string](Get-PropSafe $reqDoc 'submittedBySid' '')
            $startedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)

            $logFile = Join-Path $logDir "$reqId.log"
            $progFile = Join-Path $logDir "$reqId.progress.json"
            $resFile = Join-Path $resDir "$reqId.json"
            $cancelFile = Join-Path $reqDir "$reqId.cancel"
            $reqStageDir = Join-Path $stageRoot $reqId

            $exitCode = 1
            $statusStr = 'FAILED'
            $summaryMsg = ''

            try {
                if ($AllowedBrokerActions -cnotcontains $actionName) {
                    throw "Rejected non-allowlisted maintenance action '$actionName'."
                }
                $paramsHash = @{}
                $rawParams = Get-PropSafe $reqDoc 'params' $null
                if ($null -ne $rawParams) {
                    foreach ($prop in $rawParams.PSObject.Properties) {
                        $paramsHash[$prop.Name] = $prop.Value
                    }
                }

                $spec = Build-ActionCommandSpec -ActionName $actionName -Params $paramsHash -CancelFilePath $cancelFile -ProgressFilePath $progFile
                [IO.File]::WriteAllText($logFile, "[$startedAtUtc] Multi-Admin S4U Worker executing '$actionName' requested by $submittedByAcct ($submittedBySid)`r`n", $Utf8NoBom)

                if ($DryRun) {
                    [IO.File]::AppendAllText($logFile, "DRY_RUN command: $($spec.FilePath) $($spec.Arguments -join ' ')`r`n", $Utf8NoBom)
                    $exitCode = 0
                    $statusStr = 'COMPLETED'
                    $summaryMsg = 'Dry-run validated.'
                } else {
                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName = $spec.FilePath
                    $quotedArgs = @($spec.Arguments | ForEach-Object { Format-OscarWindowsArg ([string]$_) })
                    $psi.Arguments = ($quotedArgs -join ' ')
                    $psi.WorkingDirectory = $ScriptRoot
                    $psi.UseShellExecute = $false
                    $psi.CreateNoWindow = $true
                    $psi.RedirectStandardOutput = $true
                    $psi.RedirectStandardError = $true

                    $proc = New-Object System.Diagnostics.Process
                    $proc.StartInfo = $psi
                    $outWriter = New-Object System.IO.StreamWriter($logFile, $true, $Utf8NoBom)
                    $outWriter.AutoFlush = $true
                    try {
                        [void]$proc.Start()
                        $stdOutTask = $proc.StandardOutput.ReadLineAsync()
                        $stdErrTask = $proc.StandardError.ReadLineAsync()
                        while (-not $proc.HasExited -or (-not $stdOutTask.IsCompleted) -or (-not $stdErrTask.IsCompleted)) {
                            if ($stdOutTask.IsCompleted) {
                                $ol = $stdOutTask.Result
                                if ($null -ne $ol) {
                                    $outWriter.WriteLine($ol)
                                    $stdOutTask = $proc.StandardOutput.ReadLineAsync()
                                }
                            }
                            if ($stdErrTask.IsCompleted) {
                                $el = $stdErrTask.Result
                                if ($null -ne $el) {
                                    $outWriter.WriteLine($el)
                                    $stdErrTask = $proc.StandardError.ReadLineAsync()
                                }
                            }
                            if ($spec.UsesUpdateCancel -and (Test-Path -LiteralPath $cancelFile -PathType Leaf)) {
                                $ipcCancel = Join-Path $ScriptRoot 'host-ipc\update-control\cancel-wait.json'
                                $ipcParent = Split-Path -Parent $ipcCancel
                                if (Test-Path -LiteralPath $ipcParent -PathType Container) {
                                    Write-OscarAtomicUtf8File -DestinationPath $ipcCancel -Content ('{"requestId":"active","requestedBy":"maintenance-gui"}' + "`n")
                                }
                                Remove-Item -LiteralPath $cancelFile -Force -ErrorAction SilentlyContinue
                            }
                            if (-not $proc.HasExited) {
                                Start-Sleep -Milliseconds 150
                            } else {
                                $remOut = $proc.StandardOutput.ReadToEnd()
                                if ($remOut) { $outWriter.Write($remOut) }
                                $remErr = $proc.StandardError.ReadToEnd()
                                if ($remErr) { $outWriter.Write($remErr) }
                                break
                            }
                        }
                        $proc.WaitForExit()
                        $exitCode = [int]$proc.ExitCode
                    } finally {
                        $outWriter.Dispose()
                        $proc.Dispose()
                    }
                    if ($exitCode -eq 0) {
                        $statusStr = 'COMPLETED'
                        $summaryMsg = "Action '$actionName' completed successfully."
                    } elseif ($exitCode -eq 130) {
                        $statusStr = 'CANCELLED'
                        $summaryMsg = "Action '$actionName' cancelled while waiting for active backup."
                    } else {
                        $statusStr = 'FAILED'
                        $summaryMsg = "Action '$actionName' failed with exit code $exitCode."
                    }
                }
            } catch {
                $exitCode = 1
                $statusStr = 'FAILED'
                $summaryMsg = $_.Exception.Message
                try { [IO.File]::AppendAllText($logFile, "ERROR: $summaryMsg`r`n", $Utf8NoBom) } catch {}
            } finally {
                if (Test-Path -LiteralPath $reqStageDir) {
                    Remove-Item -LiteralPath $reqStageDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                Remove-Item -LiteralPath $cancelFile -Force -ErrorAction SilentlyContinue
            }

            $completedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
            $resDoc = [ordered]@{
                schemaVersion      = 1
                requestId          = $reqId
                action             = $actionName
                status             = $statusStr
                exitCode           = $exitCode
                summary            = $summaryMsg
                submittedByAccount = $submittedByAcct
                submittedBySid     = $submittedBySid
                executedBySid      = $execSid
                startedAtUtc       = $startedAtUtc
                completedAtUtc     = $completedAtUtc
            }
            Write-OscarAtomicUtf8File -DestinationPath $resFile -Content (($resDoc | ConvertTo-Json -Depth 5) + "`n")
            Write-MaintenanceAuditRecord -QueueDir $queueDir -Record $resDoc
        }
        if ($batchHandled -eq 0) { break }
    }
}

# ---------------------------------------------------------------------------
# Headless CLI Switches (-InstallShortcut, -StatusJson, -WorkerProcessQueue, -DispatchAction)
# ---------------------------------------------------------------------------
if ($InstallShortcut) {
    $workerOk = if (Get-Command Install-OscarMaintenanceWorkerTask -ErrorAction SilentlyContinue) {
        Install-OscarMaintenanceWorkerTask -ReleaseDir $ScriptRoot
    } else { $false }
    $lnk = if (Get-Command Install-OscarMaintenanceShortcut -ErrorAction SilentlyContinue) {
        Install-OscarMaintenanceShortcut -ReleaseDir $ScriptRoot
    } else { '' }
    Write-Output "OSCAR Maintenance Utility shortcut=$lnk workerTaskInstalled=$workerOk"
    exit 0
}

if ($StatusJson) {
    $summary = Get-OscarMaintenanceStatusSummary
    Write-Output ($summary | ConvertTo-Json -Depth 5)
    exit 0
}

if ($WorkerProcessQueue) {
    Invoke-BrokerWorkerQueueOnce
    exit 0
}

if (-not [string]::IsNullOrWhiteSpace($DispatchAction)) {
    $rawActionJson = $ActionParamsJson
    if (-not [string]::IsNullOrWhiteSpace($ActionParamsBase64)) {
        $rawActionJson = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ActionParamsBase64))
    }
    $parsedObj = $rawActionJson | ConvertFrom-Json
    $paramsMap = @{}
    if ($null -ne $parsedObj) {
        foreach ($p in $parsedObj.PSObject.Properties) { $paramsMap[$p.Name] = $p.Value }
    }
    $ticket = Submit-BrokerMaintenanceRequest -ActionName $DispatchAction -Params $paramsMap -DryRunMode:$DryRun
    Write-Output ($ticket | ConvertTo-Json -Depth 4)
    exit 0
}

# ---------------------------------------------------------------------------
# Interactive GUI Self-Elevation (Native Windows UAC Prompt)
# ---------------------------------------------------------------------------
if (-not $NoElevate) {
    $curPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $curPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        try {
            Start-Process -FilePath $psExe -Verb RunAs -ArgumentList @('-NoLogo', '-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$SelfScript`"")
            exit 0
        } catch {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.MessageBox]::Show(
                "Windows Administrator elevation (UAC) is required to run OSCAR Maintenance Utility.`n`n$($_.Exception.Message)",
                'OSCAR Maintenance Utility',
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Warning
            ) | Out-Null
            exit 1
        }
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$initialStatus = Get-OscarMaintenanceStatusSummary
if (-not $initialStatus.authorized) {
    [System.Windows.Forms.MessageBox]::Show(
        "Access denied: $($initialStatus.authorizationReason)",
        'OSCAR Maintenance Utility',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    exit 1
}

# ---------------------------------------------------------------------------
# WinForms Guided Maintenance Console
# ---------------------------------------------------------------------------
$form = New-Object System.Windows.Forms.Form
$form.Text = "OSCAR Maintenance Utility (v$($initialStatus.version))"
$form.Size = New-Object System.Drawing.Size(960, 740)
$form.MinimumSize = New-Object System.Drawing.Size(860, 660)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9.5)

$headerPanel = New-Object System.Windows.Forms.Panel
$headerPanel.Dock = [System.Windows.Forms.DockStyle]::Top
$headerPanel.Height = 68
$headerPanel.BackColor = [System.Drawing.Color]::FromArgb(15, 39, 68)
$headerPanel.Padding = New-Object System.Windows.Forms.Padding(16, 10, 16, 8)
$form.Controls.Add($headerPanel)

$titleLbl = New-Object System.Windows.Forms.Label
$titleLbl.Text = "OSCAR Maintenance Utility  |  OSCAR $($initialStatus.version)"
$titleLbl.ForeColor = [System.Drawing.Color]::White
$titleLbl.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
$titleLbl.AutoSize = $true
$titleLbl.Location = New-Object System.Drawing.Point(16, 10)
$headerPanel.Controls.Add($titleLbl)

$modeLabelText = if ($initialStatus.executionMode -ceq 's4u-broker') {
    "Account: $($initialStatus.currentAccount)  |  Mode: Multi-Admin S4U Broker (ownerSid delegated, zero shared password)"
} else {
    "Account: $($initialStatus.currentAccount)  |  Mode: Direct Owner Administrator"
}
$subLbl = New-Object System.Windows.Forms.Label
$subLbl.Text = $modeLabelText
$subLbl.ForeColor = [System.Drawing.Color]::FromArgb(203, 213, 225)
$subLbl.Font = New-Object System.Drawing.Font('Segoe UI', 8.75)
$subLbl.AutoSize = $true
$subLbl.Location = New-Object System.Drawing.Point(16, 38)
$headerPanel.Controls.Add($subLbl)

$refreshBtn = New-Object System.Windows.Forms.Button
$refreshBtn.Text = 'Refresh Status'
$refreshBtn.Size = New-Object System.Drawing.Size(115, 30)
$refreshBtn.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right)
$refreshBtn.Location = New-Object System.Drawing.Point(812, 18)
$refreshBtn.BackColor = [System.Drawing.Color]::White
$refreshBtn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$headerPanel.Controls.Add($refreshBtn)

# Live Host Posture Summary Box
$statusGroup = New-Object System.Windows.Forms.GroupBox
$statusGroup.Text = 'Current Windows Host && OSCAR-Linux Posture'
$statusGroup.Dock = [System.Windows.Forms.DockStyle]::Top
$statusGroup.Height = 96
$statusGroup.Padding = New-Object System.Windows.Forms.Padding(12, 6, 12, 6)
$form.Controls.Add($statusGroup)
$statusGroup.BringToFront()

$statusTextLbl = New-Object System.Windows.Forms.Label
$statusTextLbl.Dock = [System.Windows.Forms.DockStyle]::Fill
$statusTextLbl.Font = New-Object System.Drawing.Font('Segoe UI', 9.25)
$statusGroup.Controls.Add($statusTextLbl)

# Waiting-for-Backup Banner (visible only while WAITING_FOR_BACKUP / WAITING_FOR_IDLE)
$waitBanner = New-Object System.Windows.Forms.Panel
$waitBanner.Dock = [System.Windows.Forms.DockStyle]::Top
$waitBanner.Height = 46
$waitBanner.BackColor = [System.Drawing.Color]::FromArgb(254, 243, 199)
$waitBanner.Visible = $false
$form.Controls.Add($waitBanner)
$waitBanner.BringToFront()

$waitBannerLbl = New-Object System.Windows.Forms.Label
$waitBannerLbl.Text = 'Waiting for active backup to complete before starting...'
$waitBannerLbl.ForeColor = [System.Drawing.Color]::FromArgb(146, 64, 14)
$waitBannerLbl.Font = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)
$waitBannerLbl.Location = New-Object System.Drawing.Point(14, 13)
$waitBannerLbl.Size = New-Object System.Drawing.Size(760, 22)
$waitBannerLbl.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right)
$waitBanner.Controls.Add($waitBannerLbl)

$cancelWaitBtn = New-Object System.Windows.Forms.Button
$cancelWaitBtn.Text = 'Cancel Wait'
$cancelWaitBtn.Size = New-Object System.Drawing.Size(110, 28)
$cancelWaitBtn.Location = New-Object System.Drawing.Point(816, 9)
$cancelWaitBtn.Anchor = ([System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right)
$cancelWaitBtn.BackColor = [System.Drawing.Color]::FromArgb(217, 119, 6)
$cancelWaitBtn.ForeColor = [System.Drawing.Color]::White
$cancelWaitBtn.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$waitBanner.Controls.Add($cancelWaitBtn)

# Guided Action Buttons Grid
$actionsGroup = New-Object System.Windows.Forms.GroupBox
$actionsGroup.Text = 'Guided Maintenance Actions'
$actionsGroup.Dock = [System.Windows.Forms.DockStyle]::Top
$actionsGroup.Height = 148
$form.Controls.Add($actionsGroup)
$actionsGroup.BringToFront()

$btnFlow = New-Object System.Windows.Forms.FlowLayoutPanel
$btnFlow.Dock = [System.Windows.Forms.DockStyle]::Fill
$btnFlow.Padding = New-Object System.Windows.Forms.Padding(10, 8, 10, 6)
$btnFlow.WrapContents = $true
$actionsGroup.Controls.Add($btnFlow)

function New-ActionButton([string]$Caption, [int]$Width = 216) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Caption
    $b.Size = New-Object System.Drawing.Size($Width, 44)
    $b.Margin = New-Object System.Windows.Forms.Padding(5)
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::System
    $btnFlow.Controls.Add($b)
    return $b
}

$btnPosture  = New-ActionButton 'Check System && Security Posture'
$btnPatch    = New-ActionButton 'Install OSCAR-Linux Updates'
$btnRestart  = New-ActionButton 'Restart OSCAR-Linux Safely'
$btnCompact  = New-ActionButton 'Compact WSL Virtual Disk'
$btnUsb      = New-ActionButton 'USB Backup Status / Sync'
$btnUpgrade  = New-ActionButton 'Apply Queued OSCAR Upgrade'
$btnSupport  = New-ActionButton 'Export Support Bundle'
$btnStatus   = New-ActionButton 'View Runtime Status'

$allActionButtons = @($btnPosture, $btnPatch, $btnRestart, $btnCompact, $btnUsb, $btnUpgrade, $btnSupport, $btnStatus)

# Live Output Log Console + Progress Bar
$logGroup = New-Object System.Windows.Forms.GroupBox
$logGroup.Text = 'Live Maintenance Output'
$logGroup.Dock = [System.Windows.Forms.DockStyle]::Fill
$logGroup.Padding = New-Object System.Windows.Forms.Padding(10, 6, 10, 10)
$form.Controls.Add($logGroup)
$logGroup.BringToFront()

$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.Dock = [System.Windows.Forms.DockStyle]::Bottom
$progressBar.Height = 18
$progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
$logGroup.Controls.Add($progressBar)

$outputBox = New-Object System.Windows.Forms.TextBox
$outputBox.Dock = [System.Windows.Forms.DockStyle]::Fill
$outputBox.Multiline = $true
$outputBox.ReadOnly = $true
$outputBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
$outputBox.WordWrap = $false
$outputBox.Font = New-Object System.Drawing.Font('Consolas', 9.0)
$outputBox.BackColor = [System.Drawing.Color]::FromArgb(15, 23, 42)
$outputBox.ForeColor = [System.Drawing.Color]::FromArgb(226, 232, 240)
$logGroup.Controls.Add($outputBox)
$outputBox.BringToFront()

# Active Execution State (shared with WinForms Timer)
$script:ActiveJob = $null

function Append-GuiLog([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return }
    $outputBox.AppendText($Text)
    $outputBox.SelectionStart = $outputBox.TextLength
    $outputBox.ScrollToCaret()
}

function Set-ButtonsEnabled([bool]$Enabled) {
    foreach ($b in $allActionButtons) { $b.Enabled = $Enabled }
    $refreshBtn.Enabled = $Enabled
}

function Refresh-StatusBanner {
    $st = Get-OscarMaintenanceStatusSummary
    $guestTxt = if ($st.wslGuestRebootRequired -eq $true) {
        'Restart Required (/var/run/reboot-required)'
    } elseif ($null -ne $st.wslGuestPendingSecurityUpdates -and [int]$st.wslGuestPendingSecurityUpdates -gt 0) {
        "$($st.wslGuestPendingSecurityUpdates) security update(s) pending"
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$st.wslGuestLastPatchedAt)) {
        "Up to date (last patched $($st.wslGuestLastPatchedAt))"
    } else {
        'Healthy / No pending alert'
    }
    $vhdxTxt = "$(Format-BytesGib $st.wslVhdxBytes) allocated (active ext4: $(Format-BytesGib $st.wslVhdxExt4UsedBytes), reclaimable slack: $(Format-BytesGib $st.wslVhdxSlackBytes))"
    $diskTxt = if ($null -ne $st.diskUsedPct) { "$($st.diskUsedPct)% used" } else { 'n/a' }
    $backupTxt = if ($st.backupEnabled -eq $true) {
        $age = if ($null -ne $st.hoursSinceVerifiedBackup) { "$($st.hoursSinceVerifiedBackup)h ago" } else { 'pending' }
        "Enabled (verified $age)"
    } else { 'Disabled' }
    $statusTextLbl.Text = "Runtime: $($st.runtime) ($($st.wslDistro))   |   Host Disk: $diskTxt   |   Backup: $backupTxt`r`n" +
        "OSCAR-Linux Guest OS: $guestTxt`r`n" +
        "WSL Virtual Disk (VHDX): $vhdxTxt"
}

function Start-GuidedAction {
    param(
        [Parameter(Mandatory = $true)][string]$ActionName,
        [Parameter(Mandatory = $true)][string]$Title,
        [hashtable]$Params = @{}
    )
    if ($null -ne $script:ActiveJob) { return }
    $st = Get-OscarMaintenanceStatusSummary
    $useBroker = ($st.executionMode -ceq 's4u-broker') -and ($HostOnlyActions -cnotcontains $ActionName)

    $outputBox.Clear()
    Append-GuiLog "=== $Title ===`r`n"
    Set-ButtonsEnabled $false
    $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
    $waitBanner.Visible = $false
    $cancelWaitBtn.Enabled = $true

    if ($useBroker) {
        try {
            Append-GuiLog "Dispatching via Multi-Admin S4U Broker (OSCAR-Maintenance-Worker under ownerSid)...`r`n"
            $ticket = Submit-BrokerMaintenanceRequest -ActionName $ActionName -Params $Params
            $script:ActiveJob = [pscustomobject]@{
                Mode             = 'broker'
                ActionName       = $ActionName
                Title            = $Title
                LogFile          = $ticket.LogFile
                ProgressFile     = $ticket.ProgressFile
                ResultFile       = $ticket.ResultFile
                CancelFile       = $ticket.CancelFile
                UsesUpdateCancel = ($ActionName -ceq 'upgrade')
                LastOffset       = 0L
                Process          = $null
                StartedAt        = [DateTime]::UtcNow
            }
        } catch {
            Append-GuiLog "ERROR: $($_.Exception.Message)`r`n"
            $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
            Set-ButtonsEnabled $true
        }
        return
    }

    # Direct elevated execution in ownerSid session
    $logStream = $null
    try {
        $tmpBase = Join-Path $env:TEMP ("oscar-maint-" + [Guid]::NewGuid().ToString('N'))
        $logFile = "$tmpBase.log"
        $progFile = "$tmpBase.progress.json"
        $cancelFile = "$tmpBase.cancel"
        [IO.File]::WriteAllText($logFile, '', $Utf8NoBom)

        $spec = Build-ActionCommandSpec -ActionName $ActionName -Params $Params -CancelFilePath $cancelFile -ProgressFilePath $progFile
        $quotedArgs = @($spec.Arguments | ForEach-Object { Format-OscarWindowsArg ([string]$_) })
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $spec.FilePath
        $psi.Arguments = ($quotedArgs -join ' ')
        $psi.WorkingDirectory = $ScriptRoot
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $logStream = New-Object System.IO.FileStream($logFile, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite, 256)
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdOutCopyTask = $proc.StandardOutput.BaseStream.CopyToAsync($logStream, 256)
        $stdErrReadTask = $proc.StandardError.ReadToEndAsync()

        $script:ActiveJob = [pscustomobject]@{
            Mode             = 'direct'
            ActionName       = $ActionName
            Title            = $Title
            LogFile          = $logFile
            ProgressFile     = $progFile
            ResultFile       = ''
            CancelFile       = $cancelFile
            UsesUpdateCancel = [bool]$spec.UsesUpdateCancel
            LastOffset       = 0L
            Process          = $proc
            LogStream        = $logStream
            StdOutCopyTask   = $stdOutCopyTask
            StdErrReadTask   = $stdErrReadTask
            StartedAt        = [DateTime]::UtcNow
        }
        $logStream = $null
    } catch {
        if ($null -ne $logStream) { try { $logStream.Dispose() } catch {} }
        Append-GuiLog "ERROR: $($_.Exception.Message)`r`n"
        $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
        Set-ButtonsEnabled $true
    }
}

$pollTimer = New-Object System.Windows.Forms.Timer
$pollTimer.Interval = 500
$pollTimer.Add_Tick({
    $job = $script:ActiveJob
    if ($null -eq $job) { return }

    # Stream incremental log output without locking writer
    if (Test-Path -LiteralPath $job.LogFile -PathType Leaf) {
        try {
            $fs = [IO.File]::Open($job.LogFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                if ($fs.Length -gt $job.LastOffset) {
                    [void]$fs.Seek($job.LastOffset, [IO.SeekOrigin]::Begin)
                    $buf = New-Object byte[] ($fs.Length - $job.LastOffset)
                    $read = $fs.Read($buf, 0, $buf.Length)
                    if ($read -gt 0) {
                        $job.LastOffset += $read
                        Append-GuiLog ([Text.Encoding]::UTF8.GetString($buf, 0, $read))
                    }
                }
            } finally { $fs.Dispose() }
        } catch {}
    }

    # Check live waiting-for-backup / waiting-for-idle state
    $waitMsg = ''
    if ($job.UsesUpdateCancel) {
        $updDoc = Read-SafeJsonFile (Join-Path $ScriptRoot 'host-ipc\update-control\status.json')
        $uState = [string](Get-PropSafe $updDoc 'state' '')
        if ($uState -ceq 'WAITING_FOR_BACKUP') {
            $waitMsg = [string](Get-PropSafe $updDoc 'message' 'Waiting for active backup to complete before starting upgrade...')
        }
    } else {
        $progDoc = Read-SafeJsonFile $job.ProgressFile
        $pState = [string](Get-PropSafe $progDoc 'state' '')
        if ($pState -ceq 'WAITING_FOR_BACKUP' -or $pState -ceq 'WAITING_FOR_IDLE') {
            $waitMsg = [string](Get-PropSafe $progDoc 'summary' 'Waiting for active backup to complete before starting...')
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($waitMsg)) {
        $waitBannerLbl.Text = $waitMsg
        $waitBanner.Visible = $true
    } else {
        $waitBanner.Visible = $false
    }

    # Check completion
    $finished = $false
    $finalStatus = ''
    if ($job.Mode -ceq 'broker') {
        $resDoc = Read-SafeJsonFile $job.ResultFile
        if ($null -ne $resDoc) {
            $finished = $true
            $finalStatus = "$(Get-PropSafe $resDoc 'status' 'DONE') (exit $(Get-PropSafe $resDoc 'exitCode' 0)): $(Get-PropSafe $resDoc 'summary' '')"
        }
    } elseif ($null -ne $job.Process -and $job.Process.HasExited) {
        if ($null -ne $job.StdOutCopyTask) { try { [void]$job.StdOutCopyTask.Wait(2000) } catch {} }
        if ($null -ne $job.LogStream) { try { $job.LogStream.Flush(); $job.LogStream.Dispose() } catch {} }
        if ($null -ne $job.StdErrReadTask) {
            try {
                [void]$job.StdErrReadTask.Wait(2000)
                if ($job.StdErrReadTask.IsCompleted -and -not [string]::IsNullOrEmpty($job.StdErrReadTask.Result)) {
                    [IO.File]::AppendAllText($job.LogFile, $job.StdErrReadTask.Result, $Utf8NoBom)
                }
            } catch {}
        }
        if (Test-Path -LiteralPath $job.LogFile -PathType Leaf) {
            try {
                $fsFin = [IO.File]::Open($job.LogFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                try {
                    if ($fsFin.Length -gt $job.LastOffset) {
                        [void]$fsFin.Seek($job.LastOffset, [IO.SeekOrigin]::Begin)
                        $bufFin = New-Object byte[] ($fsFin.Length - $job.LastOffset)
                        $readFin = $fsFin.Read($bufFin, 0, $bufFin.Length)
                        if ($readFin -gt 0) {
                            $job.LastOffset += $readFin
                            Append-GuiLog ([Text.Encoding]::UTF8.GetString($bufFin, 0, $readFin))
                        }
                    }
                } finally { $fsFin.Dispose() }
            } catch {}
        }
        $finished = $true
        $code = [int]$job.Process.ExitCode
        $finalStatus = if ($code -eq 0) { 'COMPLETED (exit 0)' } elseif ($code -eq 130) { 'CANCELLED (exit 130)' } else { "FAILED (exit $code)" }
        try { $job.Process.Dispose() } catch {}
        Remove-Item -LiteralPath $job.ProgressFile, $job.CancelFile -Force -ErrorAction SilentlyContinue
    }

    if ($finished) {
        $waitBanner.Visible = $false
        $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
        $progressBar.Value = 100
        Append-GuiLog "`r`n=== Finished: $finalStatus ===`r`n"
        $script:ActiveJob = $null
        Set-ButtonsEnabled $true
        Refresh-StatusBanner
    }
})
$pollTimer.Start()

$cancelWaitBtn.Add_Click({
    $job = $script:ActiveJob
    if ($null -eq $job) { return }
    $cancelWaitBtn.Enabled = $false
    try {
        if ($job.UsesUpdateCancel) {
            $ipcCancel = Join-Path $ScriptRoot 'host-ipc\update-control\cancel-wait.json'
            $ipcParent = Split-Path -Parent $ipcCancel
            if (Test-Path -LiteralPath $ipcParent -PathType Container) {
                Write-OscarAtomicUtf8File -DestinationPath $ipcCancel -Content ('{"requestId":"active","requestedBy":"maintenance-gui"}' + "`n")
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($job.CancelFile)) {
            Write-OscarAtomicUtf8File -DestinationPath $job.CancelFile -Content "cancelledAtUtc=$([DateTime]::UtcNow.ToString('o'))`n"
        }
        Append-GuiLog "`r`n[Cancel Wait requested; waiting for clean abort before stopping containers...] `r`n"
    } catch {
        Append-GuiLog "`r`nCould not write cancel signal: $($_.Exception.Message)`r`n"
    }
})

$refreshBtn.Add_Click({ Refresh-StatusBanner })

$btnPosture.Add_Click({
    Start-GuidedAction -ActionName 'host-posture' -Title 'System & Security Posture Check'
})

$btnStatus.Add_Click({
    Start-GuidedAction -ActionName 'host-status' -Title 'OSCAR Runtime Status'
})

$btnPatch.Add_Click({
    $choice = [System.Windows.Forms.MessageBox]::Show(
        "Install Ubuntu security updates inside OSCAR-Linux?`n`nClick YES to update online from Ubuntu security repositories.`nClick NO to select a local offline folder containing .deb packages (air-gapped mode).`nClick CANCEL to abort.",
        'Install OSCAR-Linux Security Updates',
        [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($choice -eq [System.Windows.Forms.DialogResult]::Cancel) { return }
    $p = @{}
    if ($choice -eq [System.Windows.Forms.DialogResult]::No) {
        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
        $fbd.Description = 'Select offline folder containing Ubuntu .deb security update packages'
        if ($fbd.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $p['dockerDebDir'] = $fbd.SelectedPath
    }
    Start-GuidedAction -ActionName 'patch' -Title 'Install OSCAR-Linux Security Updates' -Params $p
})

$btnRestart.Add_Click({
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "Restart OSCAR-Linux safely?`n`nOSCAR will temporarily pause scheduled backups, wait cleanly if a backup is currently running (cancelable while waiting), gracefully stop containers, reboot OSCAR-Linux, and verify HTTPS + PostgreSQL return healthy.",
        'Restart OSCAR-Linux Safely',
        [System.Windows.Forms.MessageBoxButtons]::OKCancel,
        [System.Windows.Forms.MessageBoxIcon]::Warning
    )
    if ($confirm -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Start-GuidedAction -ActionName 'restart-guest' -Title 'Restart OSCAR-Linux Safely' -Params @{ waitForBackupSeconds = 1800 }
})

$btnCompact.Add_Click({
    $st = Get-OscarMaintenanceStatusSummary
    $preview = "Current VHDX: $(Format-BytesGib $st.wslVhdxBytes)`nActive ext4 data: $(Format-BytesGib $st.wslVhdxExt4UsedBytes)`nReclaimable slack: $(Format-BytesGib $st.wslVhdxSlackBytes)"
    $confirm = [System.Windows.Forms.MessageBox]::Show(
        "Compact the OSCAR-Linux WSL Virtual Disk (VHDX)?`n`n$preview`n`nEnsure the host is on AC/UPS power. If a backup is running, OSCAR will wait cleanly (cancelable while waiting) before stopping containers for compaction.",
        'Compact WSL Virtual Disk (VHDX)',
        [System.Windows.Forms.MessageBoxButtons]::OKCancel,
        [System.Windows.Forms.MessageBoxIcon]::Warning
    )
    if ($confirm -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Start-GuidedAction -ActionName 'compact' -Title 'Compact WSL Virtual Disk (VHDX)' -Params @{ waitForBackupSeconds = 1800 }
})

$btnUsb.Add_Click({
    $choice = [System.Windows.Forms.MessageBox]::Show(
        "Click YES to run an immediate zero-downtime incremental USB backup sync.`nClick NO to inspect USB backup status only.`nClick CANCEL to abort.",
        'USB NVMe Backup',
        [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($choice -eq [System.Windows.Forms.DialogResult]::Cancel) { return }
    if ($choice -eq [System.Windows.Forms.DialogResult]::Yes) {
        Start-GuidedAction -ActionName 'usb-backup-sync' -Title 'USB Backup Incremental Sync'
    } else {
        Start-GuidedAction -ActionName 'usb-backup-status' -Title 'USB Backup Status'
    }
})

$btnUpgrade.Add_Click({
    $choice = [System.Windows.Forms.MessageBox]::Show(
        "Apply a queued OSCAR upgrade?`n`nIf a backup is currently running, OSCAR will automatically wait until the backup finishes (and you can press Cancel Wait at any time before cutover).`n`nClick YES to pull the latest official release from GitHub (no login required).`nClick NO to select a local offline oscar-<version>.zip release bundle.`nClick CANCEL to abort.",
        'Apply Queued OSCAR Upgrade',
        [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($choice -eq [System.Windows.Forms.DialogResult]::Cancel) { return }
    $p = @{ waitForBackupSeconds = 1800 }
    if ($choice -eq [System.Windows.Forms.DialogResult]::No) {
        $ofd = New-Object System.Windows.Forms.OpenFileDialog
        $ofd.Title = 'Select official OSCAR release bundle (.zip)'
        $ofd.Filter = 'OSCAR Release Archive (*.zip)|*.zip'
        if ($ofd.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
        $p['fromZip'] = $ofd.FileName
    }
    Start-GuidedAction -ActionName 'upgrade' -Title 'Apply Queued OSCAR Upgrade' -Params $p
})

$btnSupport.Add_Click({
    $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
    $fbd.Description = 'Select destination folder for the OSCAR Support Bundle'
    if ($fbd.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Start-GuidedAction -ActionName 'support-bundle' -Title 'Export OSCAR Support Bundle' -Params @{ destination = $fbd.SelectedPath }
})

Refresh-StatusBanner
Append-GuiLog "OSCAR Maintenance Utility ready. Select a guided action above.`r`n"
[void]$form.ShowDialog()
