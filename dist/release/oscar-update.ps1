#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Zero-Login GitHub & Offline Bundle System Update Manager (Windows 11 + WSL 2)
Discovers, SHA-256 verifies, extracts to a clean sibling release directory, and
upgrades OSCAR in place (with automatic fail-safe rollback on failure) without
requiring a GitHub account, Personal Access Token, or docker.sock inside containers.
#>
[CmdletBinding()]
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
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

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
$DisabledMarker = Join-Path $env:ProgramData 'OSCAR\update-bridge.disabled'
$DefaultGitHubBase = 'https://github.com/ORNL/oscar'
$GitHubBase = if ($env:OSCAR_UPDATE_GITHUB_BASE_URL) { $env:OSCAR_UPDATE_GITHUB_BASE_URL.TrimEnd('/') } else { $DefaultGitHubBase }
$MinFreeDiskGib = 4.0
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

for ($i = 0; $i -lt $ExtraArgs.Count; $i++) {
    switch ($ExtraArgs[$i].ToLowerInvariant()) {
        '--version' { if ($i + 1 -lt $ExtraArgs.Count) { $Version = [string]$ExtraArgs[++$i] } }
        '-version' { if ($i + 1 -lt $ExtraArgs.Count) { $Version = [string]$ExtraArgs[++$i] } }
        '--channel' { if ($i + 1 -lt $ExtraArgs.Count) { $Channel = [string]$ExtraArgs[++$i] } }
        '-channel' { if ($i + 1 -lt $ExtraArgs.Count) { $Channel = [string]$ExtraArgs[++$i] } }
        '--from-zip' { if ($i + 1 -lt $ExtraArgs.Count) { $FromZip = [string]$ExtraArgs[++$i] } }
        '-fromzip' { if ($i + 1 -lt $ExtraArgs.Count) { $FromZip = [string]$ExtraArgs[++$i] } }
        '--sha256' { if ($i + 1 -lt $ExtraArgs.Count) { $Sha256 = [string]$ExtraArgs[++$i] } }
        '-sha256' { if ($i + 1 -lt $ExtraArgs.Count) { $Sha256 = [string]$ExtraArgs[++$i] } }
        '--staged' { $Staged = [switch]::Present }
        '-staged' { $Staged = [switch]::Present }
        '--backup-first' { $BackupFirst = [switch]::Present }
        '-backupfirst' { $BackupFirst = [switch]::Present }
        '--allow-unsigned' { $AllowUnsigned = [switch]::Present }
        '-allowunsigned' { $AllowUnsigned = [switch]::Present }
        '--allow-downgrade' { $AllowDowngrade = [switch]::Present }
        '-allowdowngrade' { $AllowDowngrade = [switch]::Present }
        '--compact-vhdx' { $CompactVhdx = [switch]::Present }
        '-compactvhdx' { $CompactVhdx = [switch]::Present }
        '--json' { $Json = [switch]::Present }
        '-json' { $Json = [switch]::Present }
        '--yes' { }
        '-yes' { }
        '-y' { }
        default {
            if ($Action.ToLowerInvariant() -eq 'channel' -and (-not $Channel)) {
                $Channel = [string]$ExtraArgs[$i]
            }
        }
    }
}

function Assert-Administrator {
    if ($env:OSCAR_UPDATE_ALLOW_NONADMIN -eq '1') { return }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this command from an Administrator PowerShell / Command Prompt.'
    }
}

function Assert-AllowedGitHubOrigin {
    if ($env:OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL -eq '1') { return }
    if ($GitHubBase -ne $DefaultGitHubBase) {
        throw "Refusing untrusted GitHub release origin: $GitHubBase (expected $DefaultGitHubBase)."
    }
}

function Get-EnvFileValue {
    param([string]$Key, [string]$DefaultValue = '', [string]$FilePath = (Join-Path $ScriptRoot '.env'))
    if (-not (Test-Path -LiteralPath $FilePath)) { return $DefaultValue }
    $lines = Get-Content -LiteralPath $FilePath -ErrorAction SilentlyContinue
    $val = $DefaultValue
    foreach ($line in $lines) {
        if ($line -match "^\s*$([regex]::Escape($Key))=(.*)$") {
            $candidate = $Matches[1].Trim()
            if ($candidate.Length -gt 0) { $val = $candidate }
        }
    }
    return $val
}

function Get-OscarVersion {
    $v = Get-EnvFileValue -Key 'OSCAR_VERSION' -DefaultValue ''
    if (-not $v) {
        $v = Get-EnvFileValue -Key 'OSCAR_VERSION' -DefaultValue 'local' -FilePath (Join-Path $ScriptRoot '.env.example')
    }
    return $v
}

function Assert-SemVerFormat {
    param([string]$Ver)
    if ($Ver -notmatch '^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$') {
        throw "Invalid release version format: $Ver"
    }
}

function Assert-SemVer40 {
    param([string]$Ver)
    if ($Ver -notmatch '^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$') {
        throw "Invalid release version format: $Ver"
    }
    $maj = [int]$Matches[1]
    if ($maj -lt 4) {
        throw "In-place system update requires OSCAR 4.0.0 or newer (received $Ver)."
    }
}

function Resolve-ReleaseChannel {
    param([string]$Raw = '')
    switch ($Raw.Trim().ToLowerInvariant()) {
        'dev' { return 'dev' }
        'prerelease' { return 'dev' }
        'pre-release' { return 'dev' }
        'development' { return 'dev' }
        default { return 'stable' }
    }
}

function Assert-ChannelArg {
    param([string]$Raw)
    $norm = $Raw.Trim().ToLowerInvariant()
    if ($norm -ne 'stable' -and $norm -ne 'dev') {
        throw "Unsupported release channel: $Raw (expected stable or dev)."
    }
    return $norm
}

function Resolve-UpdateDockerInvocation([string[]]$DockerArgs) {
    if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
        return (Resolve-OscarDockerCommand -DockerArgs $DockerArgs)
    }
    return [pscustomobject]@{ FilePath = 'docker'; Arguments = @($DockerArgs); IsWslNative = $false }
}

function Resolve-UpdateHostIpcDir {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_UPDATE_CONTROL_DIR)) {
        $full = [System.IO.Path]::GetFullPath($env:OSCAR_UPDATE_CONTROL_DIR)
        $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        if ($item -and $item.PSIsContainer -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
            return $full
        }
        return $null
    }
    if (Get-Command Test-OscarHostIpcDirectory -ErrorAction SilentlyContinue) {
        return (Test-OscarHostIpcDirectory -DeploymentRoot $ScriptRoot -ControlName 'update-control')
    }
    $ipcBase = Join-Path $ScriptRoot 'host-ipc'
    $ipcBaseItem = Get-Item -LiteralPath $ipcBase -Force -ErrorAction SilentlyContinue
    if (-not $ipcBaseItem) { return $null }
    if (-not $ipcBaseItem.PSIsContainer -or (($ipcBaseItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Refusing unsafe host-ipc directory: $ipcBase"
    }
    $ctrlDir = Join-Path $ipcBase 'update-control'
    $ctrlItem = Get-Item -LiteralPath $ctrlDir -Force -ErrorAction SilentlyContinue
    if (-not $ctrlItem) { return $null }
    if (-not $ctrlItem.PSIsContainer -or (($ctrlItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Refusing unsafe host-ipc update-control directory: $ctrlDir"
    }
    return [System.IO.Path]::GetFullPath($ctrlDir)
}

function Write-UpdateAtomicFile([string]$Path, [string]$Content) {
    if (Get-Command Write-OscarAtomicUtf8File -ErrorAction SilentlyContinue) {
        Write-OscarAtomicUtf8File -DestinationPath $Path -Content $Content
        return
    }
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $tmp = Join-Path $parent ('.upd-tmp-' + [Guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($tmp, $Content, $Utf8NoBom)
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Get-PersistedReleaseChannel {
    try {
        $ipcDir = Resolve-UpdateHostIpcDir
        $raw = ''
        if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
            $chPath = Join-Path $ipcDir 'channel.json'
            $chItem = Get-Item -LiteralPath $chPath -Force -ErrorAction SilentlyContinue
            if ($chItem -and (-not $chItem.PSIsContainer) -and (($chItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) -and $chItem.Length -le 16384) {
                $raw = [System.IO.File]::ReadAllText($chPath, $Utf8NoBom)
            }
        } else {
            $raw = Invoke-UpdateControlSh 'cat /var/lib/oscar/.moduledata/update-control/channel.json 2>/dev/null || true'
        }
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $parsed = $raw | ConvertFrom-Json
            if ($null -ne $parsed -and $parsed.channel) {
                return (Resolve-ReleaseChannel ([string]$parsed.channel))
            }
        }
    } catch {}
    if ($env:OSCAR_UPDATE_CHANNEL) {
        return (Resolve-ReleaseChannel $env:OSCAR_UPDATE_CHANNEL)
    }
    return 'stable'
}

function Set-PersistedReleaseChannel {
    param([string]$Requested)
    $ch = Assert-ChannelArg $Requested
    $payload = [ordered]@{
        channel = $ch
        updatedAt = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        updatedBy = 'cli'
    }
    $jsonText = ($payload | ConvertTo-Json -Compress) + "`n"
    $ipcDir = Resolve-UpdateHostIpcDir
    if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
        $stagedDir = Join-Path $ipcDir 'staged'
        if (-not (Test-Path -LiteralPath $stagedDir -PathType Container)) {
            New-Item -ItemType Directory -Path $stagedDir -Force | Out-Null
        }
        Write-UpdateAtomicFile (Join-Path $ipcDir 'channel.json') $jsonText
        return $ch
    }
    [void](Invoke-UpdateControlSh 'mkdir -p /var/lib/oscar/.moduledata/update-control/staged && cat > /var/lib/oscar/.moduledata/update-control/channel.json.tmp && mv -f /var/lib/oscar/.moduledata/update-control/channel.json.tmp /var/lib/oscar/.moduledata/update-control/channel.json' $jsonText)
    return $ch
}

function Test-SemVerGreater {
    param([string]$A, [string]$B)
    $idxA = $A.IndexOf('-')
    $idxB = $B.IndexOf('-')
    $coreA = if ($idxA -ge 0) { $A.Substring(0, $idxA) } else { $A }
    $coreB = if ($idxB -ge 0) { $B.Substring(0, $idxB) } else { $B }
    $preA = if ($idxA -ge 0) { $A.Substring($idxA + 1) } else { '' }
    $preB = if ($idxB -ge 0) { $B.Substring($idxB + 1) } else { '' }
    $pa = $coreA -split '\.'
    $pb = $coreB -split '\.'
    for ($k = 0; $k -lt 3; $k++) {
        $va = if ($k -lt $pa.Count) { [int]$pa[$k] } else { 0 }
        $vb = if ($k -lt $pb.Count) { [int]$pb[$k] } else { 0 }
        if ($va -gt $vb) { return $true }
        if ($va -lt $vb) { return $false }
    }
    if (-not $preA -and -not $preB) { return $false }
    if (-not $preA -and $preB) { return $true }
    if ($preA -and -not $preB) { return $false }
    $ida = $preA -split '\.'
    $idb = $preB -split '\.'
    $len = [Math]::Min($ida.Count, $idb.Count)
    for ($k = 0; $k -lt $len; $k++) {
        if ($ida[$k] -ceq $idb[$k]) { continue }
        $numA = $ida[$k] -match '^\d+$'
        $numB = $idb[$k] -match '^\d+$'
        if ($numA -and $numB) {
            return ([long]$ida[$k] -gt [long]$idb[$k])
        }
        if ($numA) { return $false }
        if ($numB) { return $true }
        return ([string]::CompareOrdinal($ida[$k], $idb[$k]) -gt 0)
    }
    return ($ida.Count -gt $idb.Count)
}

function Get-AvailableDiskGib {
    try {
        $rootDrive = [System.IO.Path]::GetPathRoot($ScriptRoot)
        $di = New-Object System.IO.DriveInfo($rootDrive)
        return [math]::Round(($di.AvailableFreeSpace / 1GB), 1)
    } catch {
        return 32.0
    }
}

function Get-RunningOscarContainerId {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        $inv = Resolve-UpdateDockerInvocation @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar', '--filter', 'label=com.docker.compose.service=oscar', '--filter', 'status=running')
        $invSplatArgs = @($inv.Arguments)
        $lines = @(& $inv.FilePath @invSplatArgs 2>$null)
        if ($LASTEXITCODE -ne 0) { return '' }
        $first = $lines | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' } | Select-Object -First 1
        if ($null -eq $first) { return '' }
        return [string]$first
    } catch {
        return ''
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Invoke-UpdateProcessWithStdin {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [string]$StdinText = ''
    )
    if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
        $res = Invoke-OscarProcessDirect -FileName $FilePath -Arguments $Arguments -WorkingDirectory $ScriptRoot -StdinText $StdinText -TimeoutMs 30000
        return [string]$res.StdOut
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $quoted = @($Arguments | ForEach-Object {
        $v = [string]$_
        if ([string]::IsNullOrEmpty($v)) { '""' }
        elseif ($v -notmatch '[\s"]') { $v }
        else { '"' + ($v -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }
    })
    $psi.Arguments = ($quoted -join ' ')
    $psi.WorkingDirectory = $ScriptRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = (-not [string]::IsNullOrEmpty($StdinText))
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($psi.RedirectStandardInput) {
            try {
                $bytes = $Utf8NoBom.GetBytes($StdinText)
                $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
                $proc.StandardInput.BaseStream.Flush()
            } catch {} finally {
                try { $proc.StandardInput.Close() } catch {}
            }
        }
        [void]$proc.WaitForExit(30000)
        [void]$outTask.Wait(3000)
        [void]$errTask.Wait(3000)
        if ($outTask.IsCompleted) { return [string]$outTask.Result }
        return ''
    } finally {
        $proc.Dispose()
    }
}

function Invoke-UpdateControlSh {
    param([string]$ShCmd, [string]$StdinText = '')
    $oscarCid = Get-RunningOscarContainerId
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if (-not [string]::IsNullOrWhiteSpace($oscarCid)) {
            if (-not [string]::IsNullOrEmpty($StdinText)) {
                $inv = Resolve-UpdateDockerInvocation @('exec', '-i', $oscarCid, 'sh', '-eu', '-c', $ShCmd)
                return (Invoke-UpdateProcessWithStdin -FilePath $inv.FilePath -Arguments $inv.Arguments -StdinText $StdinText)
            }
            $inv = Resolve-UpdateDockerInvocation @('exec', $oscarCid, 'sh', '-eu', '-c', $ShCmd)
            $invSplatArgs = @($inv.Arguments)
            return ([string](& $inv.FilePath @invSplatArgs 2>$null))
        }
        $ver = Get-OscarVersion
        if (-not [string]::IsNullOrEmpty($StdinText)) {
            $inv = Resolve-UpdateDockerInvocation @('run', '--rm', '--memory=256m', '--pids-limit=128', '--label', 'com.docker.compose.project=oscar-update-bridge', '-i', '--network', 'none', '--user', '10001:10001', '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c', $ShCmd)
            return (Invoke-UpdateProcessWithStdin -FilePath $inv.FilePath -Arguments $inv.Arguments -StdinText $StdinText)
        }
        $inv = Resolve-UpdateDockerInvocation @('run', '--rm', '--memory=256m', '--pids-limit=128', '--label', 'com.docker.compose.project=oscar-update-bridge', '--network', 'none', '--user', '10001:10001', '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c', $ShCmd)
        $invSplatArgs = @($inv.Arguments)
        return ([string](& $inv.FilePath @invSplatArgs 2>$null))
    } finally { $ErrorActionPreference = $prev }
}

function Test-BridgeAgentActive {
    try {
        $t = Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
        return [bool]($null -ne $t -and $t.State -ne 'Disabled')
    } catch {
        return $false
    }
}

function Test-UsbBackupAttached {
    try {
        $usbCfgPath = if ($env:OSCAR_USB_BACKUP_CONFIG) {
            $env:OSCAR_USB_BACKUP_CONFIG
        } else {
            Join-Path $env:ProgramData 'OSCAR\usb-backup.json'
        }
        if (-not (Test-Path -LiteralPath $usbCfgPath)) { return $false }
        $cfg = Get-Content -LiteralPath $usbCfgPath -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($null -eq $cfg) { return $false }
        $p = [string]$cfg.targetPath
        if ([string]::IsNullOrWhiteSpace($p) -or (-not (Test-Path -LiteralPath $p))) { return $false }
        if (Test-Path -LiteralPath (Join-Path $p '.oscar-ejected')) { return $false }
        return (Test-Path -LiteralPath (Join-Path $p 'OSCAR-Backup\.oscar-usb-backup-root'))
    } catch {
        return $false
    }
}

function Write-BridgeStatusJson {
    param(
        [string]$State = 'IDLE',
        [string]$Stage = 'IDLE',
        [int]$Pct = 0,
        [string]$TargetVer = '',
        [string]$ReqId = '',
        [string]$JobAction = '',
        [string]$Message = '',
        [string]$LogTail = '',
        [object]$Cancellable = $null,
        [object]$WaitElapsedSeconds = $null,
        [object]$WaitBudgetSeconds = $null,
        [string]$WaitReason = ''
    )
    $guiPref = (Get-EnvFileValue -Key 'OSCAR_GUI_UPDATE' -DefaultValue 'enabled').ToLowerInvariant()
    $guiEnabled = (-not (Test-Path -LiteralPath $DisabledMarker)) -and ($guiPref -ne 'disabled') -and ($guiPref -ne 'false')
    $bmode = Get-EnvFileValue -Key 'OSCAR_BACKUP_MODE' -DefaultValue 'disabled'
    $usbAttached = Test-UsbBackupAttached
    $nowIso = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')

    $payload = [ordered]@{
        agentActive = (Test-BridgeAgentActive)
        guiUpdateEnabled = $guiEnabled
        backupPossible = ($usbAttached -or ($bmode -eq 'single'))
        state = $State
        stage = $Stage
        progressPercent = $Pct
        currentVersion = (Get-OscarVersion)
        releaseDir = $ScriptRoot
        availableDiskGib = (Get-AvailableDiskGib)
        updatedAt = $nowIso
    }
    if ($null -ne $Cancellable) { $payload['cancellable'] = [bool]$Cancellable }
    if ($null -ne $WaitElapsedSeconds) { $payload['waitElapsedSeconds'] = [int]$WaitElapsedSeconds }
    if ($null -ne $WaitBudgetSeconds) { $payload['waitBudgetSeconds'] = [int]$WaitBudgetSeconds }
    if (-not [string]::IsNullOrWhiteSpace($WaitReason)) { $payload['waitReason'] = $WaitReason }
    if ($TargetVer) { $payload['targetVersion'] = $TargetVer }
    if ($Message) { $payload['message'] = $Message }
    if ($LogTail) { $payload['logTail'] = $LogTail }
    if ($ReqId) {
        $payload['activeJob'] = [ordered]@{
            requestId = $ReqId
            action = $JobAction
            state = $State
            stage = $Stage
            progressPercent = $Pct
            targetVersion = $TargetVer
            message = $Message
            updatedAt = $nowIso
        }
    }
    $jsonText = ($payload | ConvertTo-Json -Depth 5 -Compress) + "`n"
    $ipcDir = Resolve-UpdateHostIpcDir
    if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
        $stagedDir = Join-Path $ipcDir 'staged'
        if (-not (Test-Path -LiteralPath $stagedDir -PathType Container)) {
            New-Item -ItemType Directory -Path $stagedDir -Force | Out-Null
        }
        Write-UpdateAtomicFile (Join-Path $ipcDir 'status.json') $jsonText
        return
    }
    [void](Invoke-UpdateControlSh 'mkdir -p /var/lib/oscar/.moduledata/update-control/staged && cat > /var/lib/oscar/.moduledata/update-control/status.json.tmp && mv -f /var/lib/oscar/.moduledata/update-control/status.json.tmp /var/lib/oscar/.moduledata/update-control/status.json' $jsonText)
}

function Test-UpdateCancelWaitRequested {
    param([string]$ExpectedReqId = '')
    try {
        $ipcDir = Resolve-UpdateHostIpcDir
        $raw = ''
        $cancelPath = ''
        if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
            $cancelPath = Join-Path $ipcDir 'cancel-wait.json'
            $item = Get-Item -LiteralPath $cancelPath -Force -ErrorAction SilentlyContinue
            if (-not $item -or $item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
                return $false
            }
            $raw = [IO.File]::ReadAllText($cancelPath, $Utf8NoBom)
        } else {
            $raw = Invoke-UpdateControlSh 'if [ -f /var/lib/oscar/.moduledata/update-control/cancel-wait.json ] && [ ! -L /var/lib/oscar/.moduledata/update-control/cancel-wait.json ]; then cat /var/lib/oscar/.moduledata/update-control/cancel-wait.json; fi' ''
            if ([string]::IsNullOrWhiteSpace($raw)) { return $false }
        }
        $parsed = $null
        try { $parsed = $raw.TrimStart([char]0xFEFF) | ConvertFrom-Json } catch {}
        $cancelReqId = ''
        if ($null -ne $parsed -and $null -ne $parsed.PSObject.Properties['requestId']) {
            $cancelReqId = ([string]$parsed.requestId).Trim()
        }
        if ([string]::IsNullOrWhiteSpace($ExpectedReqId) -or [string]::IsNullOrWhiteSpace($cancelReqId) -or ($cancelReqId -ceq $ExpectedReqId) -or ($cancelReqId -ceq 'active')) {
            if ($cancelPath) {
                Remove-Item -LiteralPath $cancelPath -Force -ErrorAction SilentlyContinue
            } else {
                [void](Invoke-UpdateControlSh 'rm -f /var/lib/oscar/.moduledata/update-control/cancel-wait.json' '')
            }
            return $true
        }
    } catch {}
    return $false
}

function Get-ActiveBackupBusyReason {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_UPDATE_SIMULATE_BUSY_FILE) -and (Test-Path -LiteralPath $env:OSCAR_UPDATE_SIMULATE_BUSY_FILE)) {
        return 'simulated-backup-busy'
    }
    try {
        $curTask = Get-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue
        if ($null -ne $curTask -and [string]$curTask.State -eq 'Running') {
            return 'continual-backup'
        }
    } catch {}
    try {
        $depId = Get-EnvFileValue -Key 'OSCAR_DEPLOYMENT_ID' -DefaultValue ''
        if (-not [string]::IsNullOrWhiteSpace($depId) -and ($depId -cmatch '^[A-Za-z0-9._-]+$')) {
            $lockDir = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_STORAGE_LOCK_DIR)) {
                [IO.Path]::GetFullPath($env:OSCAR_STORAGE_LOCK_DIR)
            } else {
                Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)) 'OSCAR\StorageLocks'
            }
            $lockPath = Join-Path $lockDir "$depId.lock"
            $lockItem = Get-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
            if ($lockItem -and (-not $lockItem.PSIsContainer) -and (($lockItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                try {
                    $probeStream = [IO.File]::Open($lockPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
                    $probeStream.Dispose()
                } catch [IO.IOException] {
                    return 'storage-backup-lock'
                }
            }
        }
    } catch {}
    if ($env:OSCAR_UPDATE_DRY_RUN_UPGRADE -ne '1') {
        try {
            $dockerCmd = if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
                Resolve-OscarDockerCommand -DockerArgs @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar-usb-backup', '--filter', 'status=running')
            } else {
                [pscustomobject]@{ FilePath = 'docker'; Arguments = @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar-usb-backup', '--filter', 'status=running') }
            }
            $prevD = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try {
                $dArgs = @($dockerCmd.Arguments)
                $usbCids = @(& $dockerCmd.FilePath @dArgs 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                if ($LASTEXITCODE -eq 0 -and $usbCids.Count -gt 0) {
                    return 'usb-backup-container'
                }
            } finally { $ErrorActionPreference = $prevD }
        } catch {}
    }
    return ''
}

function Get-LatestGitHubRelease {
    param([string]$TargetChannel = '')
    Assert-AllowedGitHubOrigin
    $chan = if ($TargetChannel) { Resolve-ReleaseChannel $TargetChannel } else { Get-PersistedReleaseChannel }
    $stableVer = ''
    $discoveredVer = ''

    try {
        $req = [System.Net.HttpWebRequest]::Create("$GitHubBase/releases/latest")
        $req.Method = 'GET'
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'OSCAR-SystemUpdater/4.0'
        $req.Timeout = 10000
        try {
            $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        } catch [System.Net.WebException] {
            $resp = [System.Net.HttpWebResponse]$_.Exception.Response
        }
        if ($null -ne $resp) {
            $loc = [string]$resp.Headers['Location']
            $resp.Close()
            if ($loc -match '/releases/tag/v([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)(?:[/?#]|$)') {
                $stableVer = $Matches[1]
            }
        }
    } catch {}

    if ($chan -eq 'dev') {
        $best = ''
        try {
            $atomResp = Invoke-WebRequest -UseBasicParsing -Uri "$GitHubBase/releases.atom" -Headers @{ 'User-Agent' = 'OSCAR-SystemUpdater/4.0' } -TimeoutSec 15
            $matchesAll = [regex]::Matches([string]$atomResp.Content, '/releases/tag/v([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)["/?<]')
            foreach ($m in $matchesAll) {
                $cand = $m.Groups[1].Value
                if (-not $best -or (Test-SemVerGreater -A $cand -B $best)) {
                    $best = $cand
                }
            }
        } catch {}
        if ($best -and ((-not $stableVer) -or (-not (Test-SemVerGreater -A $stableVer -B $best)))) {
            $discoveredVer = $best
        } elseif ($stableVer) {
            $discoveredVer = $stableVer
        }
    } else {
        $discoveredVer = $stableVer
        if (-not $discoveredVer) {
            $atomResp = Invoke-WebRequest -UseBasicParsing -Uri "$GitHubBase/releases.atom" -Headers @{ 'User-Agent' = 'OSCAR-SystemUpdater/4.0' } -TimeoutSec 15
            if ($atomResp.Content -match '/releases/tag/v([0-9]+\.[0-9]+\.[0-9]+)["/?<]') {
                $discoveredVer = $Matches[1]
            }
        }
    }

    if (-not $discoveredVer) {
        throw "Unable to reach GitHub Releases at $GitHubBase (host may be offline; use -FromZip or GUI Offline Bundle Upload)."
    }
    Assert-SemVerFormat $discoveredVer

    $dlUrl = "$GitHubBase/releases/download/v$discoveredVer/oscar-$discoveredVer.zip"
    $expectedSha = ''
    try {
        $shaResp = Invoke-WebRequest -UseBasicParsing -Uri "$dlUrl.sha256" -Headers @{ 'User-Agent' = 'OSCAR-SystemUpdater/4.0' } -TimeoutSec 15
        $shaText = if ($shaResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($shaResp.Content) } else { [string]$shaResp.Content }
        if ($shaText -match '\b([0-9a-fA-F]{64})\b') {
            $expectedSha = $Matches[1].ToLowerInvariant()
        }
    } catch {}

    return @{
        Version = $discoveredVer
        Channel = $chan
        IsPrerelease = $discoveredVer.Contains('-')
        DownloadUrl = $dlUrl
        ExpectedSha256 = $expectedSha
    }
}

function Resolve-SiblingTargetDir {
    param([string]$TargetVer)
    $parentDir = Split-Path -Parent $ScriptRoot
    $parentLeaf = Split-Path -Leaf $parentDir
    if ($parentLeaf -match '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') {
        $grandDir = Split-Path -Parent $parentDir
        $verParent = Join-Path $grandDir $TargetVer
        New-Item -ItemType Directory -Path $verParent -Force | Out-Null
        $candidate = Join-Path $verParent "oscar-$TargetVer"
    } else {
        $candidate = Join-Path $parentDir "oscar-$TargetVer"
    }
    if ($candidate -ieq $ScriptRoot) {
        $stamp = [DateTime]::UtcNow.ToString('yyyyMMddHHmmss')
        $candidate = "$candidate-r$stamp"
    }
    return $candidate
}

function Resolve-UpdateWorkRoot {
    # Stage temporary update archives and Ed25519 verification bundles under a non-dot
    # directory beneath the OSCAR deployment root rather than %TEMP% (AppData\Local\Temp),
    # because Docker Desktop WSL 2 bind mounts reliably share the OSCAR deployment tree
    # whereas interactive user %TEMP% paths can mount empty or fail container verification.
    $parentDir = Split-Path -Parent $ScriptRoot
    $parentLeaf = Split-Path -Leaf $parentDir
    $baseRoot = if ($parentLeaf -match '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') {
        Split-Path -Parent $parentDir
    } else {
        $parentDir
    }
    if (-not [string]::IsNullOrWhiteSpace($baseRoot) -and (Test-Path -LiteralPath $baseRoot -PathType Container)) {
        $candidate = Join-Path $baseRoot 'oscar-update-work'
        try {
            New-Item -ItemType Directory -Path $candidate -Force | Out-Null
            return $candidate
        } catch {}
    }
    return $env:TEMP
}

function Protect-OscarSecretPath {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('None', 'RX', 'F')][string]$DockerUsersAccess = 'None'
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $isDir = Test-Path -LiteralPath $Path -PathType Container
    $inherit = if ($isDir) { '(OI)(CI)' } else { '' }
    $grants = @(
        $Path,
        '/inheritance:r',
        '/grant:r',
        "*S-1-5-18:${inherit}F",
        "*S-1-5-32-544:${inherit}F"
    )
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $curSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $grants += "*${curSid}:${inherit}F"
        }
    } catch {}
    if ($DockerUsersAccess -ne 'None') {
        $prevNet = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & net.exe localgroup docker-users *> $null
            if ($LASTEXITCODE -eq 0) {
                $grants += "docker-users:${inherit}${DockerUsersAccess}"
            }
        } catch {} finally { $ErrorActionPreference = $prevNet }
    }
    $grants += '/Q'
    $prevAcl = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        & icacls.exe @grants *> $null
        if ($LASTEXITCODE -ne 0) {
            throw "icacls.exe failed protecting $Path (exit $LASTEXITCODE)."
        }
    } finally { $ErrorActionPreference = $prevAcl }
}

function Test-ValidSha256Hex {
    param([string]$Value)
    return [bool]((-not [string]::IsNullOrWhiteSpace($Value)) -and ($Value.Trim() -match '^[0-9a-fA-F]{64}$'))
}

function Test-SignedUpdatesRequired {
    param([string]$DefaultValue = 'true')
    $raw = $env:OSCAR_REQUIRE_SIGNED_UPDATES
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $raw = Get-EnvFileValue -Key 'OSCAR_REQUIRE_SIGNED_UPDATES' -DefaultValue $DefaultValue
    }
    switch ($raw.Trim().ToLowerInvariant()) {
        '1' { return $true }
        'true' { return $true }
        'yes' { return $true }
        'required' { return $true }
        default { return $false }
    }
}

function Resolve-ReleaseSigningPubKey {
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_RELEASE_SIGNING_PUBKEY)) {
        $candidates += $env:OSCAR_RELEASE_SIGNING_PUBKEY
    }
    $candidates += (Join-Path $ScriptRoot 'secrets\release-signing-pubkey.pem')
    $candidates += (Join-Path $ScriptRoot 'release-signing-pubkey.pem')
    $candidates += (Join-Path $env:ProgramData 'OSCAR\release-signing-pubkey.pem')
    foreach ($cand in $candidates) {
        if (-not (Test-Path -LiteralPath $cand)) { continue }
        $item = Get-Item -LiteralPath $cand -Force -ErrorAction Stop
        if ($item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Release signing public key must be a regular non-reparse file: $cand"
        }
        return $item.FullName
    }
    return ''
}

function Initialize-OscarEd25519Verifier {
    if ('OscarEd25519Verifier' -as [type]) { return }
    Add-Type -ReferencedAssemblies 'System.Numerics', 'System.Core' -ErrorAction Stop -TypeDefinition @'
using System;
using System.Globalization;
using System.IO;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;

public static class OscarEd25519Verifier
{
    private static readonly BigInteger P = BigInteger.Parse(
        "57896044618658097711785492504343953926634992332820282019728792003956564819949",
        CultureInfo.InvariantCulture);
    private static readonly BigInteger L = BigInteger.Parse(
        "7237005577332262213973186563042994240857116359379907606001950938285454250989",
        CultureInfo.InvariantCulture);
    private static readonly BigInteger D = BigInteger.Parse(
        "37095705934669439343138083508754565189542113879843219016388785533085940283555",
        CultureInfo.InvariantCulture);
    private static readonly BigInteger TwoD = BigInteger.Parse(
        "16295367250680780974490674513165176452449235426866156013048779062215315747161",
        CultureInfo.InvariantCulture);
    private static readonly BigInteger SqrtM1 = BigInteger.Parse(
        "19681161376707505956807079304988542015446066515923890162744021073123829784752",
        CultureInfo.InvariantCulture);
    private static readonly BigInteger PMinus5Div8 = (P - new BigInteger(5)) / new BigInteger(8);
    private static readonly BigInteger BaseX = BigInteger.Parse(
        "15112221349535400772501151409588531511454012693041857206046113283949847762202",
        CultureInfo.InvariantCulture);
    private static readonly BigInteger BaseY = BigInteger.Parse(
        "46316835694926478169428394003475163141307993866256225615783033603165251855960",
        CultureInfo.InvariantCulture);
    private static readonly ExtPoint BasePoint = new ExtPoint(BaseX, BaseY, BigInteger.One, ModP(BaseX * BaseY));
    private static readonly ExtPoint IdentityPoint = new ExtPoint(BigInteger.Zero, BigInteger.One, BigInteger.One, BigInteger.Zero);
    private static readonly byte[] SpkiPrefix = new byte[] {
        0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00
    };

    private struct ExtPoint
    {
        public readonly BigInteger X;
        public readonly BigInteger Y;
        public readonly BigInteger Z;
        public readonly BigInteger T;

        public ExtPoint(BigInteger x, BigInteger y, BigInteger z, BigInteger t)
        {
            X = x;
            Y = y;
            Z = z;
            T = t;
        }
    }

    private static BigInteger ModP(BigInteger v)
    {
        BigInteger r = v % P;
        return r.Sign < 0 ? r + P : r;
    }

    private static BigInteger FromUnsignedLittleEndian(byte[] data, int offset, int count)
    {
        byte[] buf = new byte[count + 1];
        Buffer.BlockCopy(data, offset, buf, 0, count);
        buf[count] = 0;
        return new BigInteger(buf);
    }

    private static bool TryDecodePoint(byte[] enc, out ExtPoint point)
    {
        point = IdentityPoint;
        if (enc == null || enc.Length != 32)
        {
            return false;
        }
        int sign = (enc[31] >> 7) & 1;
        byte[] yBytes = new byte[33];
        Buffer.BlockCopy(enc, 0, yBytes, 0, 32);
        yBytes[31] &= 0x7F;
        yBytes[32] = 0;
        BigInteger y = new BigInteger(yBytes);
        if (y.Sign < 0 || y >= P)
        {
            return false;
        }

        BigInteger y2 = ModP(y * y);
        BigInteger u = ModP(y2 - BigInteger.One);
        BigInteger v = ModP(D * y2 + BigInteger.One);
        if (v.IsZero)
        {
            return false;
        }

        BigInteger v3 = ModP(ModP(v * v) * v);
        BigInteger v7 = ModP(ModP(v3 * v3) * v);
        BigInteger uv7 = ModP(u * v7);
        BigInteger x = ModP(ModP(u * v3) * BigInteger.ModPow(uv7, PMinus5Div8, P));

        BigInteger x2 = ModP(x * x);
        BigInteger vx2 = ModP(v * x2);
        if (vx2 != u)
        {
            if (vx2 == ModP(-u))
            {
                x = ModP(x * SqrtM1);
                x2 = ModP(x * x);
            }
            else
            {
                return false;
            }
        }

        // Explicitly confirm twisted Edwards curve equation: -x^2 + y^2 == 1 + d*x^2*y^2 (mod p).
        if (ModP(y2 - x2) != ModP(BigInteger.One + ModP(ModP(D * x2) * y2)))
        {
            return false;
        }

        // Strict RFC 8032 Section 5.1.3 canonical check: reject x == 0 with sign bit == 1.
        if (x.IsZero && sign == 1)
        {
            return false;
        }

        int xParity = x.IsEven ? 0 : 1;
        if (xParity != sign)
        {
            x = P - x;
        }

        point = new ExtPoint(x, y, BigInteger.One, ModP(x * y));
        return true;
    }

    private static ExtPoint Add(ExtPoint p1, ExtPoint p2)
    {
        BigInteger a = ModP((p1.Y - p1.X) * (p2.Y - p2.X));
        BigInteger b = ModP((p1.Y + p1.X) * (p2.Y + p2.X));
        BigInteger c = ModP(ModP(p1.T * TwoD) * p2.T);
        BigInteger d = ModP(ModP(p1.Z * 2) * p2.Z);
        BigInteger e = ModP(b - a);
        BigInteger f = ModP(d - c);
        BigInteger g = ModP(d + c);
        BigInteger h = ModP(b + a);
        return new ExtPoint(ModP(e * f), ModP(g * h), ModP(f * g), ModP(e * h));
    }

    private static ExtPoint Double(ExtPoint p1)
    {
        BigInteger a = ModP(p1.X * p1.X);
        BigInteger b = ModP(p1.Y * p1.Y);
        BigInteger c = ModP(2 * ModP(p1.Z * p1.Z));
        BigInteger h = ModP(a + b);
        BigInteger xy = ModP(p1.X + p1.Y);
        BigInteger e = ModP(h - ModP(xy * xy));
        BigInteger g = ModP(a - b);
        BigInteger f = ModP(c + g);
        return new ExtPoint(ModP(e * f), ModP(g * h), ModP(f * g), ModP(e * h));
    }

    private static ExtPoint Mul8(ExtPoint p)
    {
        return Double(Double(Double(p)));
    }

    private static ExtPoint ScalarMul(ExtPoint point, BigInteger scalar)
    {
        ExtPoint result = IdentityPoint;
        if (scalar.IsZero)
        {
            return result;
        }
        ExtPoint addend = point;
        byte[] bytes = scalar.ToByteArray();
        int top = bytes.Length - 1;
        while (top > 0 && bytes[top] == 0)
        {
            top--;
        }
        for (int i = 0; i <= top; i++)
        {
            byte b = bytes[i];
            for (int bit = 0; bit < 8; bit++)
            {
                if ((b & (1 << bit)) != 0)
                {
                    result = Add(result, addend);
                }
                if (i < top || (b >> (bit + 1)) != 0)
                {
                    addend = Double(addend);
                }
                else
                {
                    break;
                }
            }
        }
        return result;
    }

    private static bool PointsEqual(ExtPoint p1, ExtPoint p2)
    {
        if (p1.Z.IsZero || p2.Z.IsZero)
        {
            return false;
        }
        return ModP(p1.X * p2.Z) == ModP(p2.X * p1.Z)
            && ModP(p1.Y * p2.Z) == ModP(p2.Y * p1.Z);
    }

    public static bool TryParseSpkiPublicKeyPem(string pemBlock, out byte[] rawPublicKey)
    {
        rawPublicKey = null;
        if (string.IsNullOrWhiteSpace(pemBlock))
        {
            return false;
        }
        const string beginHeader = "-----BEGIN PUBLIC KEY-----";
        const string endFooter = "-----END PUBLIC KEY-----";
        int start = pemBlock.IndexOf(beginHeader, StringComparison.Ordinal);
        if (start < 0)
        {
            return false;
        }
        start += beginHeader.Length;
        int end = pemBlock.IndexOf(endFooter, start, StringComparison.Ordinal);
        if (end < 0)
        {
            return false;
        }
        StringBuilder sb = new StringBuilder(end - start);
        for (int i = start; i < end; i++)
        {
            char ch = pemBlock[i];
            if (!char.IsWhiteSpace(ch))
            {
                sb.Append(ch);
            }
        }
        byte[] der;
        try
        {
            der = Convert.FromBase64String(sb.ToString());
        }
        catch (FormatException)
        {
            return false;
        }
        if (der.Length != 44)
        {
            return false;
        }
        for (int i = 0; i < SpkiPrefix.Length; i++)
        {
            if (der[i] != SpkiPrefix[i])
            {
                return false;
            }
        }
        rawPublicKey = new byte[32];
        Buffer.BlockCopy(der, 12, rawPublicKey, 0, 32);
        return true;
    }

    public static bool VerifyFileWithPem(string filePath, byte[] signature, string pemBlock)
    {
        byte[] rawPublicKey;
        if (!TryParseSpkiPublicKeyPem(pemBlock, out rawPublicKey))
        {
            return false;
        }
        return VerifyFile(filePath, signature, rawPublicKey);
    }

    private static SHA512 CreateSha512()
    {
        try
        {
            return new SHA512Cng();
        }
        catch (PlatformNotSupportedException)
        {
            return SHA512.Create();
        }
    }

    public static bool VerifyFile(string filePath, byte[] signature, byte[] publicKeyRaw)
    {
        if (string.IsNullOrEmpty(filePath) || signature == null || publicKeyRaw == null)
        {
            return false;
        }
        if (signature.Length != 64 || publicKeyRaw.Length != 32 || !File.Exists(filePath))
        {
            return false;
        }

        // Strict RFC 8032 Section 5.1.7 scalar bound: 0 <= S < L (rejects malleable signatures).
        BigInteger s = FromUnsignedLittleEndian(signature, 32, 32);
        if (s.Sign < 0 || s >= L)
        {
            return false;
        }

        byte[] rBytes = new byte[32];
        Buffer.BlockCopy(signature, 0, rBytes, 0, 32);

        ExtPoint aPoint;
        if (!TryDecodePoint(publicKeyRaw, out aPoint))
        {
            return false;
        }
        ExtPoint rPoint;
        if (!TryDecodePoint(rBytes, out rPoint))
        {
            return false;
        }

        byte[] digest;
        using (SHA512 sha = CreateSha512())
        {
            sha.TransformBlock(rBytes, 0, 32, null, 0);
            sha.TransformBlock(publicKeyRaw, 0, 32, null, 0);
            byte[] buffer = new byte[1048576];
            using (FileStream fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read, 1048576, FileOptions.SequentialScan))
            {
                int read;
                while ((read = fs.Read(buffer, 0, buffer.Length)) > 0)
                {
                    sha.TransformBlock(buffer, 0, read, null, 0);
                }
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            digest = sha.Hash;
        }

        if (digest == null || digest.Length != 64)
        {
            return false;
        }

        BigInteger k = FromUnsignedLittleEndian(digest, 0, 64) % L;
        ExtPoint lhs = Mul8(ScalarMul(BasePoint, s));
        ExtPoint rhs = Add(Mul8(rPoint), Mul8(ScalarMul(aPoint, k)));
        return PointsEqual(lhs, rhs);
    }
}
'@
}

function Test-NativeEd25519FileSignature {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][byte[]]$SignatureBytes,
        [Parameter(Mandatory = $true)][string[]]$PublicKeyPems
    )
    if ($null -eq $SignatureBytes -or $SignatureBytes.Length -ne 64) {
        return $false
    }
    Initialize-OscarEd25519Verifier
    foreach ($entry in $PublicKeyPems) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $blocks = [regex]::Matches($entry, '-----BEGIN PUBLIC KEY-----\r?\n[\s\S]*?-----END PUBLIC KEY-----')
        foreach ($m in $blocks) {
            if ([OscarEd25519Verifier]::VerifyFileWithPem($FilePath, $SignatureBytes, $m.Value)) {
                return $true
            }
        }
    }
    return $false
}

function Invoke-ContainerOpensslVerifyStdin {
    param(
        [Parameter(Mandatory = $true)][string]$OscarVersion,
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string]$PublicKeyPemB64,
        [Parameter(Mandatory = $true)][string]$SignatureB64
    )
    if ($OscarVersion -notmatch '^[0-9A-Za-z._-]+$' -or
        $PublicKeyPemB64 -notmatch '^[A-Za-z0-9+/=]+$' -or
        $SignatureB64 -notmatch '^[A-Za-z0-9+/=]+$') {
        return @{ ExitCode = -1; Diag = 'Invalid container stdin verification parameters.' }
    }
    $shCmd = 'printf %s $OSCAR_PUB_B64 | base64 -d > /tmp/pub.pem && printf %s $OSCAR_SIG_B64 | base64 -d > /tmp/sig.bin && cat > /tmp/bundle.zip && exec openssl pkeyutl -verify -pubin -inkey /tmp/pub.pem -rawin -in /tmp/bundle.zip -sigfile /tmp/sig.bin'
    $dockerArgs = @('run', '--rm', '--memory=256m', '--pids-limit=128', '-i', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '10001:10001', '-e', 'OSCAR_PUB_B64', '-e', 'OSCAR_SIG_B64', '--entrypoint', 'sh', "oscar:$OscarVersion", '-eu', '-c', $shCmd)
    $inv = Resolve-UpdateDockerInvocation $dockerArgs
    $quotedArgs = @($inv.Arguments | ForEach-Object {
        $v = [string]$_
        if ([string]::IsNullOrEmpty($v)) { '""' }
        elseif ($v -notmatch '[\s"]') { $v }
        else { '"' + ($v -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }
    })
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $inv.FilePath
        $psi.Arguments = ($quotedArgs -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['OSCAR_PUB_B64'] = $PublicKeyPemB64
        $psi.EnvironmentVariables['OSCAR_SIG_B64'] = $SignatureB64
        if ($inv.IsWslNative) {
            $prevWslEnv = $psi.EnvironmentVariables['WSLENV']
            $psi.EnvironmentVariables['WSLENV'] = if ([string]::IsNullOrWhiteSpace($prevWslEnv)) { 'OSCAR_PUB_B64:OSCAR_SIG_B64' } else { "${prevWslEnv}:OSCAR_PUB_B64:OSCAR_SIG_B64" }
        }
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try {
            [void]$proc.Start()
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $inFs = [IO.File]::Open($ZipPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            try {
                try {
                    $inFs.CopyTo($proc.StandardInput.BaseStream, 1048576)
                    $proc.StandardInput.BaseStream.Flush()
                } catch [IO.IOException] {}
            } finally {
                $inFs.Dispose()
                try { $proc.StandardInput.Close() } catch {}
            }
            $proc.WaitForExit()
            [void]$outTask.Wait(10000)
            [void]$errTask.Wait(10000)
            $combined = ((@(
                if ($outTask.IsCompleted) { $outTask.Result }
                if ($errTask.IsCompleted) { $errTask.Result }
            ) -join ' ') -replace '\s+', ' ').Trim()
            if ($combined.Length -gt 240) { $combined = $combined.Substring(0, 240) }
            return @{ ExitCode = $proc.ExitCode; Diag = $combined }
        } finally {
            $proc.Dispose()
        }
    } catch {
        return @{ ExitCode = -1; Diag = "Container stdin verification failed: $($_.Exception.Message)" }
    }
}

function Assert-ReleaseSignature {
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string]$WorkTmp,
        [string]$DownloadUrl = '',
        [bool]$AllowUnsigned = $false
    )
    $required = if ($AllowUnsigned) { $false } else { Test-SignedUpdatesRequired -DefaultValue 'true' }
    $pubKey = Resolve-ReleaseSigningPubKey
    if ([string]::IsNullOrWhiteSpace($pubKey)) {
        if ($required) {
            throw 'Signed release verification is required by default (pass CLI -AllowUnsigned or set OSCAR_REQUIRE_SIGNED_UPDATES=false to opt out), but no release signing public key was found at secrets\release-signing-pubkey.pem, release-signing-pubkey.pem, or %ProgramData%\OSCAR\release-signing-pubkey.pem.'
        }
        return
    }
    if ($AllowUnsigned) {
        Write-Warning 'Proceeding without release signature verification due to explicit CLI -AllowUnsigned opt-out.'
        return
    }

    $sigPath = ''
    $sigKind = ''
    foreach ($pair in @(@{ Ext = '.sig'; Kind = 'ed25519' }, @{ Ext = '.minisig'; Kind = 'minisign' })) {
        $candSig = "$ZipPath$($pair.Ext)"
        if (Test-Path -LiteralPath $candSig) {
            $sigItem = Get-Item -LiteralPath $candSig -Force
            if ($sigItem.PSIsContainer -or (($sigItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
                throw "Refused unsafe release signature path: $candSig"
            }
            $sigPath = $sigItem.FullName
            $sigKind = $pair.Kind
            break
        }
    }
    if (-not $sigPath -and -not [string]::IsNullOrWhiteSpace($DownloadUrl)) {
        $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
        foreach ($pair in @(@{ Ext = '.sig'; Kind = 'ed25519' }, @{ Ext = '.minisig'; Kind = 'minisign' })) {
            $dlSig = Join-Path $WorkTmp ("release.zip" + $pair.Ext)
            $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            $curlProtoArgs = if ($env:OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL -eq '1') { @() } else { @('--proto', '=https', '--proto-redir', '=https') }
            try {
                if (Test-Path -LiteralPath $curlExe) {
                    & $curlExe @curlProtoArgs -fsSL --connect-timeout 8 --max-time 15 -A 'OSCAR-SystemUpdater/4.0' -o $dlSig "$DownloadUrl$($pair.Ext)" *> $null
                    if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $dlSig) -and (Get-Item -LiteralPath $dlSig).Length -gt 0) {
                        $sigPath = $dlSig
                        $sigKind = $pair.Kind
                        break
                    }
                } else {
                    Invoke-WebRequest -UseBasicParsing -Uri "$DownloadUrl$($pair.Ext)" -OutFile $dlSig -Headers @{ 'User-Agent' = 'OSCAR-SystemUpdater/4.0' } -TimeoutSec 15 -ErrorAction Stop
                    if ((Test-Path -LiteralPath $dlSig) -and (Get-Item -LiteralPath $dlSig).Length -gt 0) {
                        $sigPath = $dlSig
                        $sigKind = $pair.Kind
                        break
                    }
                }
            } catch {} finally { $ErrorActionPreference = $prev }
        }
    }

    if ([string]::IsNullOrWhiteSpace($sigPath)) {
        throw "Missing detached release signature (.sig or .minisig) required by $pubKey."
    }

    $pubFirstLine = (Get-Content -LiteralPath $pubKey -TotalCount 1 -ErrorAction SilentlyContinue)
    if ($sigKind -eq 'minisign' -or ($pubFirstLine -and $pubFirstLine.StartsWith('untrusted comment:'))) {
        $minisignCmd = Get-Command 'minisign' -ErrorAction SilentlyContinue
        if (-not $minisignCmd) {
            throw "minisign is required to verify detached release signature $sigPath."
        }
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & $minisignCmd.Source -V -p $pubKey -m $ZipPath -x $sigPath *> $null
            if ($LASTEXITCODE -ne 0) {
                throw "Detached minisign release signature verification failed for $ZipPath."
            }
        } finally { $ErrorActionPreference = $prev }
        return
    }

    # Normalize raw 64-byte Ed25519 signature or Base64-encoded 64-byte signature.
    $sigRaw = [IO.File]::ReadAllBytes($sigPath)
    if ($sigRaw.Length -ne 64) {
        $sigText = [Text.Encoding]::ASCII.GetString($sigRaw).Trim()
        $sigRaw = [Convert]::FromBase64String($sigText)
        if ($sigRaw.Length -ne 64) {
            throw "Invalid Ed25519 signature length ($($sigRaw.Length) bytes; expected 64)."
        }
    }

    # Extract 1..16 PEM PUBLIC KEY blocks to support zero-downtime key rotation.
    $pubText = [IO.File]::ReadAllText($pubKey)
    $pemMatches = [regex]::Matches($pubText, '-----BEGIN PUBLIC KEY-----\r?\n[\s\S]*?-----END PUBLIC KEY-----')
    if ($pemMatches.Count -eq 0) {
        throw "No valid PEM PUBLIC KEY block found in $pubKey."
    }
    if ($pemMatches.Count -gt 16) {
        throw "Refused release signing key bundle with $($pemMatches.Count) keys (max 16): $pubKey."
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $pemBlocks = New-Object 'System.Collections.Generic.List[string]'
    for ($idx = 0; $idx -lt $pemMatches.Count; $idx++) {
        $normalizedPem = (($pemMatches[$idx].Value -replace "`r`n", "`n").Trim()) + "`n"
        $pemBlocks.Add($normalizedPem)
    }

    # Tier 1: Host OpenSSL (if installed on PATH).
    $skipHostOpenssl = ($env:OSCAR_UPDATE_TEST_MODE -eq '1' -and $env:OSCAR_UPDATE_SKIP_HOST_OPENSSL -eq '1')
    $opensslCmd = if ($skipHostOpenssl) { $null } else { Get-Command 'openssl' -ErrorAction SilentlyContinue }
    if ($opensslCmd) {
        $verifyDir = Join-Path $WorkTmp 'sig-verify'
        if (Test-Path -LiteralPath $verifyDir) {
            Remove-Item -LiteralPath $verifyDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        New-Item -ItemType Directory -Path $verifyDir -Force | Out-Null
        Protect-OscarSecretPath -Path $verifyDir -DockerUsersAccess 'None'
        $rawSigFile = Join-Path $verifyDir 'release.sig.bin'
        [IO.File]::WriteAllBytes($rawSigFile, $sigRaw)
        $keyFiles = @()
        for ($idx = 0; $idx -lt $pemBlocks.Count; $idx++) {
            $keyLeaf = ('key-{0:D2}.pem' -f ($idx + 1))
            $keyPath = Join-Path $verifyDir $keyLeaf
            [IO.File]::WriteAllText($keyPath, $pemBlocks[$idx], $utf8NoBom)
            $keyFiles += $keyPath
        }
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            foreach ($keyPath in $keyFiles) {
                & $opensslCmd.Source pkeyutl -verify -pubin -inkey $keyPath -rawin -in $ZipPath -sigfile $rawSigFile *> $null
                if ($LASTEXITCODE -eq 0) {
                    return
                }
            }
            throw "Detached Ed25519 release signature verification failed for $ZipPath against all $($keyFiles.Count) pinned key(s) in $pubKey."
        } finally { $ErrorActionPreference = $prev }
    }

    # Tier 2: Native PowerShell 5.1 / C# RFC 8032 Ed25519 verifier (zero Docker, zero WSL 2 9p,
    # zero docker-users ACLs, constant 1 MiB streaming SHA-512 buffer).
    $nativeCompiled = $false
    $nativeCompileErr = ''
    try {
        Initialize-OscarEd25519Verifier
        $nativeCompiled = $true
    } catch {
        $nativeCompileErr = $_.Exception.Message
    }
    if ($nativeCompiled) {
        if (Test-NativeEd25519FileSignature -FilePath $ZipPath -SignatureBytes $sigRaw -PublicKeyPems ($pemBlocks.ToArray())) {
            return
        }
        throw "Detached Ed25519 release signature verification failed for $ZipPath against all $($pemBlocks.Count) pinned key(s) in $pubKey (native RFC 8032 verifier)."
    }

    # Tier 3: Containerized OpenSSL fallback ONLY if native C# compilation fails
    # (e.g., Constrained Language Mode). Retries via zero-9p stdin pipe if WSL 2 9p
    # returns ENOMEM ("Cannot allocate memory").
    Write-Warning "Native C# Ed25519 verifier unavailable ($nativeCompileErr); falling back to containerized OpenSSL."
    $verifyDir = Join-Path $WorkTmp 'sig-verify'
    if (Test-Path -LiteralPath $verifyDir) {
        Remove-Item -LiteralPath $verifyDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Path $verifyDir -Force | Out-Null
    Protect-OscarSecretPath -Path $verifyDir -DockerUsersAccess 'RX'
    $rawSigFile = Join-Path $verifyDir 'release.sig.bin'
    [IO.File]::WriteAllBytes($rawSigFile, $sigRaw)
    $keyFiles = @()
    for ($idx = 0; $idx -lt $pemBlocks.Count; $idx++) {
        $keyLeaf = ('key-{0:D2}.pem' -f ($idx + 1))
        $keyPath = Join-Path $verifyDir $keyLeaf
        [IO.File]::WriteAllText($keyPath, $pemBlocks[$idx], $utf8NoBom)
        $keyFiles += $keyPath
    }

    $ver = Get-OscarVersion
    $zipDir = Split-Path -Parent $ZipPath
    $zipLeaf = Split-Path -Leaf $ZipPath
    Protect-OscarSecretPath -Path $zipDir -DockerUsersAccess 'RX'
    Protect-OscarSecretPath -Path $ZipPath -DockerUsersAccess 'RX'
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $lastExit = -1
    $lastDiag = ''
    $hit9pEnomem = $false
    try {
        foreach ($keyPath in $keyFiles) {
            $keyLeaf = Split-Path -Leaf $keyPath
            $verifyInv = Resolve-UpdateDockerInvocation @(
                'run', '--rm', '--memory=256m', '--pids-limit=128', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges',
                '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '10001:10001',
                '-v', "${verifyDir}:/verify:ro", '-v', "${zipDir}:/bundle:ro",
                '--entrypoint', 'openssl', "oscar:$ver",
                'pkeyutl', '-verify', '-pubin', '-inkey', "/verify/$keyLeaf", '-rawin', '-in', "/bundle/$zipLeaf", '-sigfile', '/verify/release.sig.bin'
            )
            $verifyInvSplatArgs = @($verifyInv.Arguments)
            $verifyOut = & $verifyInv.FilePath @verifyInvSplatArgs 2>&1
            $lastExit = $LASTEXITCODE
            if ($lastExit -eq 0) {
                return
            }
            $diagText = (($verifyOut | ForEach-Object { [string]$_ }) -join ' ').Trim()
            if ($diagText -match 'Cannot allocate memory') {
                $hit9pEnomem = $true
            }
            if ($diagText.Length -gt 240) { $diagText = $diagText.Substring(0, 240) }
            if (-not [string]::IsNullOrWhiteSpace($diagText)) {
                $lastDiag = $diagText
            }
        }
        if ($hit9pEnomem) {
            $sigB64 = [Convert]::ToBase64String($sigRaw)
            foreach ($pemBlock in $pemBlocks) {
                $pubB64 = [Convert]::ToBase64String($utf8NoBom.GetBytes($pemBlock))
                $pipeRes = Invoke-ContainerOpensslVerifyStdin -OscarVersion $ver -ZipPath $ZipPath -PublicKeyPemB64 $pubB64 -SignatureB64 $sigB64
                $lastExit = $pipeRes.ExitCode
                if ($lastExit -eq 0) {
                    return
                }
                if (-not [string]::IsNullOrWhiteSpace($pipeRes.Diag)) {
                    $lastDiag = $pipeRes.Diag
                }
            }
        }
        $diagSuffix = if ($lastDiag) { " (openssl exit $lastExit`: $lastDiag)" } else { " (openssl exit $lastExit)" }
        throw "Detached Ed25519 release signature verification failed for $ZipPath against all $($keyFiles.Count) pinned key(s) in $pubKey$diagSuffix."
    } finally { $ErrorActionPreference = $prev }
}

function Get-ValidatedReleaseZipVersion {
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $maxEntries = 100000
    $maxEnvBytes = 65536
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        if ($zip.Entries.Count -eq 0 -or $zip.Entries.Count -gt $maxEntries) {
            throw "Rejected release archive with invalid entry count ($($zip.Entries.Count))."
        }

        # Pass 1: strictly pre-validate EVERY archive entry before reading any payload.
        $envCandidate = $null
        foreach ($entry in $zip.Entries) {
            $rawName = [string]$entry.FullName
            if ([string]::IsNullOrEmpty($rawName) -or $rawName.IndexOf([char]0) -ge 0) {
                throw 'Rejected archive entry with empty or NUL name.'
            }
            if ($rawName.StartsWith('/') -or $rawName.StartsWith('\') -or $rawName -match '^[A-Za-z]:') {
                throw "Rejected absolute or drive-qualified path in release zip: $rawName"
            }
            $norm = $rawName -replace '\\', '/'
            $segments = @($norm.Split('/', [StringSplitOptions]::RemoveEmptyEntries))
            if ($segments.Count -eq 0) {
                throw "Rejected empty path entry in release zip: $rawName"
            }
            foreach ($seg in $segments) {
                if ($seg -eq '.' -or $seg -eq '..' -or $seg -match '^[A-Za-z]:') {
                    throw "Rejected Zip-Slip path traversal entry in release zip: $rawName"
                }
            }
            $unixMode = (([int]$entry.ExternalAttributes) -shr 16) -band 0xFFFF
            $unixType = $unixMode -band 0xF000
            if ($unixType -ne 0 -and $unixType -ne 0x8000 -and $unixType -ne 0x4000) {
                throw "Rejected symbolic link or special file entry in release zip: $rawName"
            }
            if ($null -eq $envCandidate -and (-not $norm.EndsWith('/')) -and ([int64]$entry.Length -lt $maxEnvBytes)) {
                if (($segments.Count -eq 1 -and $segments[0] -ceq '.env.example') -or
                    ($segments.Count -eq 2 -and $segments[1] -ceq '.env.example')) {
                    $envCandidate = $entry
                }
            }
        }

        if ($null -eq $envCandidate) {
            throw "Release archive is missing a valid .env.example entry: $ZipPath"
        }

        $bufSize = $maxEnvBytes + 1
        $inStream = $envCandidate.Open()
        try {
            $buf = New-Object byte[] $bufSize
            $total = 0
            while ($total -lt $buf.Length) {
                $read = $inStream.Read($buf, $total, $buf.Length - $total)
                if ($read -le 0) { break }
                $total += $read
            }
            if ($total -ge $maxEnvBytes) {
                throw "Rejected oversized .env.example entry in release archive: $ZipPath"
            }
            $content = ([System.Text.Encoding]::UTF8.GetString($buf, 0, $total)).TrimStart([char]0xFEFF)
        } finally {
            $inStream.Dispose()
        }

        foreach ($line in ($content -split "`r?`n")) {
            if ($line -match '^\s*OSCAR_VERSION=(.*)$') {
                $ver = $Matches[1].Trim()
                if ($ver.Length -gt 0) {
                    Assert-SemVer40 $ver
                    return $ver
                }
            }
        }
        throw "Release archive .env.example is missing a valid OSCAR_VERSION entry: $ZipPath"
    } finally {
        $zip.Dispose()
    }
}

function Expand-ValidatedReleaseZip {
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string]$DestinationDir
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    New-Item -ItemType Directory -Path $DestinationDir -Force | Out-Null
    $dstRoot = [IO.Path]::GetFullPath($DestinationDir).TrimEnd('\', '/')
    $dstPrefix = $dstRoot + [IO.Path]::DirectorySeparatorChar
    $maxEntries = 100000
    $maxTotalBytes = [int64]8 * 1024 * 1024 * 1024

    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        if ($zip.Entries.Count -eq 0 -or $zip.Entries.Count -gt $maxEntries) {
            throw "Rejected release archive with invalid entry count ($($zip.Entries.Count))."
        }
        $totalBytes = [int64]0
        $topRoots = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

        # Pass 1: strictly pre-validate EVERY archive entry before creating any files.
        foreach ($entry in $zip.Entries) {
            $rawName = [string]$entry.FullName
            if ([string]::IsNullOrEmpty($rawName) -or $rawName.IndexOf([char]0) -ge 0) {
                throw "Rejected archive entry with empty or NUL name."
            }
            if ($rawName.StartsWith('/') -or $rawName.StartsWith('\') -or $rawName -match '^[A-Za-z]:') {
                throw "Rejected absolute or drive-qualified path in release zip: $rawName"
            }
            $norm = $rawName -replace '\\', '/'
            $segments = @($norm.Split('/', [StringSplitOptions]::RemoveEmptyEntries))
            if ($segments.Count -eq 0) {
                throw "Rejected empty path entry in release zip: $rawName"
            }
            foreach ($seg in $segments) {
                if ($seg -eq '.' -or $seg -eq '..' -or $seg -match '^[A-Za-z]:') {
                    throw "Rejected Zip-Slip path traversal entry in release zip: $rawName"
                }
            }
            $unixMode = (([int]$entry.ExternalAttributes) -shr 16) -band 0xFFFF
            $unixType = $unixMode -band 0xF000
            if ($unixType -ne 0 -and $unixType -ne 0x8000 -and $unixType -ne 0x4000) {
                throw "Rejected symbolic link or special file entry in release zip: $rawName"
            }
            [void]$topRoots.Add($segments[0])
            $relOsPath = $segments -join [IO.Path]::DirectorySeparatorChar
            $targetFull = [IO.Path]::GetFullPath((Join-Path $dstRoot $relOsPath))
            if (-not $targetFull.StartsWith($dstPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Rejected Zip-Slip traversal entry escaping staging directory: $rawName"
            }
            $totalBytes += [Math]::Max([int64]0, [int64]$entry.Length)
            if ($totalBytes -gt $maxTotalBytes) {
                throw 'Rejected release archive exceeding 8 GiB uncompressed safety ceiling.'
            }
        }

        if ($topRoots.Count -ne 1) {
            throw 'OSCAR release archive must expand to a single top-level directory.'
        }

        # Pass 2: extract validated entries safely with actual decompressed byte ceiling.
        $writtenBytes = [int64]0
        $copyBuf = New-Object byte[] 1048576
        foreach ($entry in $zip.Entries) {
            $norm = ([string]$entry.FullName) -replace '\\', '/'
            $segments = @($norm.Split('/', [StringSplitOptions]::RemoveEmptyEntries))
            $relOsPath = $segments -join [IO.Path]::DirectorySeparatorChar
            $targetFull = [IO.Path]::GetFullPath((Join-Path $dstRoot $relOsPath))
            if ($norm.EndsWith('/')) {
                New-Item -ItemType Directory -Path $targetFull -Force | Out-Null
                continue
            }
            $parentDir = Split-Path -Parent $targetFull
            if (-not (Test-Path -LiteralPath $parentDir)) {
                New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
            }
            $parentItem = Get-Item -LiteralPath $parentDir -Force
            if (($parentItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refused reparse point parent directory during extraction: $parentDir"
            }
            $inStream = $entry.Open()
            try {
                $outStream = [IO.File]::Open($targetFull, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try {
                    while ($true) {
                        $n = $inStream.Read($copyBuf, 0, $copyBuf.Length)
                        if ($n -le 0) { break }
                        $writtenBytes += $n
                        if ($writtenBytes -gt $maxTotalBytes) {
                            throw 'Rejected release archive exceeding 8 GiB decompressed byte limit.'
                        }
                        $outStream.Write($copyBuf, 0, $n)
                    }
                } finally {
                    $outStream.Dispose()
                }
            } finally {
                $inStream.Dispose()
            }
        }
    } finally {
        $zip.Dispose()
    }
}

function Copy-DeploymentStateToTarget {
    param([string]$SrcDir, [string]$DstDir)
    $srcEnv = Join-Path $SrcDir '.env'
    if (-not (Test-Path -LiteralPath $srcEnv)) {
        throw "Active release directory $SrcDir is missing .env (run init before upgrading)."
    }
    $dstEnv = Join-Path $DstDir '.env'
    Copy-Item -LiteralPath $srcEnv -Destination $dstEnv -Force
    Protect-OscarSecretPath -Path $dstEnv -DockerUsersAccess 'None'
    foreach ($sub in @('secrets', 'tls')) {
        $s = Join-Path $SrcDir $sub
        $d = Join-Path $DstDir $sub
        if (Test-Path -LiteralPath $s) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            Protect-OscarSecretPath -Path $d -DockerUsersAccess 'RX'
            Copy-Item -Path (Join-Path $s '*') -Destination $d -Force -ErrorAction SilentlyContinue
            Protect-OscarSecretPath -Path $d -DockerUsersAccess 'RX'
        }
    }
    foreach ($receipt in @('.oscar-init-state')) {
        $rPath = Join-Path $SrcDir $receipt
        if (Test-Path -LiteralPath $rPath) {
            Copy-Item -LiteralPath $rPath -Destination (Join-Path $DstDir $receipt) -Force
        }
    }
}

function Sync-UsbBackupReleaseRoot {
    param([Parameter(Mandatory = $true)][string]$NewReleaseDir)
    $usbCfgPath = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_USB_BACKUP_CONFIG)) {
        $env:OSCAR_USB_BACKUP_CONFIG
    } else {
        Join-Path $env:ProgramData 'OSCAR\usb-backup.json'
    }
    $item = Get-Item -LiteralPath $usbCfgPath -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        return $false
    }
    try {
        $raw = [IO.File]::ReadAllText($usbCfgPath, $Utf8NoBom)
        $cfg = $raw | ConvertFrom-Json
        if ($null -eq $cfg) { return $false }
        $resolvedNew = [IO.Path]::GetFullPath($NewReleaseDir)
        $updated = [ordered]@{}
        foreach ($prop in @($cfg.PSObject.Properties)) {
            $updated[[string]$prop.Name] = $prop.Value
        }
        $updated['releaseRoot'] = $resolvedNew
        $updated['updatedAt'] = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $json = ($updated | ConvertTo-Json -Depth 6) + "`n"
        Write-UpdateAtomicFile $usbCfgPath $json
        return $true
    } catch {
        Write-Warning "Could not sync usb-backup.json releaseRoot to ${NewReleaseDir}: $($_.Exception.Message)"
        return $false
    }
}

function Get-KeepPriorReleasesCount([string]$EnvDir) {
    $raw = $env:OSCAR_KEEP_PRIOR_RELEASES
    if ([string]::IsNullOrWhiteSpace($raw) -and (-not [string]::IsNullOrWhiteSpace($EnvDir))) {
        $raw = Get-EnvFileValue -Key 'OSCAR_KEEP_PRIOR_RELEASES' -DefaultValue '1' -FilePath (Join-Path $EnvDir '.env')
    }
    $val = 1
    if (-not [string]::IsNullOrWhiteSpace($raw) -and [int]::TryParse($raw.Trim(), [ref]$val)) {
        if ($val -lt 0) { $val = 0 }
        if ($val -gt 10) { $val = 10 }
    }
    return $val
}

function Test-PathEqualsOrOverlaps([string]$PathA, [string]$PathB) {
    if ([string]::IsNullOrWhiteSpace($PathA) -or [string]::IsNullOrWhiteSpace($PathB)) { return $false }
    $a = [IO.Path]::GetFullPath($PathA).TrimEnd('\', '/')
    $b = [IO.Path]::GetFullPath($PathB).TrimEnd('\', '/')
    if ($a.Equals($b, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($a.StartsWith($b + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($b.StartsWith($a + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function Get-ReleaseCleanupCandidates {
    param(
        [Parameter(Mandatory = $true)][string]$ActiveReleaseDir,
        [string]$PreviousReleaseDir = '',
        [int]$KeepPrior = 1
    )
    $activeFull = [IO.Path]::GetFullPath($ActiveReleaseDir)
    $parentDir = Split-Path -Parent $activeFull
    $parentLeaf = Split-Path -Leaf $parentDir
    $isNestedLayout = ($parentLeaf -match '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$')
    $scanRoot = if ($isNestedLayout) { Split-Path -Parent $parentDir } else { $parentDir }
    if ([string]::IsNullOrWhiteSpace($scanRoot) -or (-not (Test-Path -LiteralPath $scanRoot -PathType Container))) {
        return [pscustomobject]@{ KeepDirs = @($activeFull); PruneDirs = @() }
    }

    $protectedRoots = New-Object 'System.Collections.Generic.List[string]'
    [void]$protectedRoots.Add($activeFull)
    if ($isNestedLayout) { [void]$protectedRoots.Add([IO.Path]::GetFullPath($parentDir)) }
    foreach ($envKey in @('OSCAR_ARCHIVE_DIR', 'OSCAR_BACKUP_DIR')) {
        $ev = Get-EnvFileValue -Key $envKey -DefaultValue '' -FilePath (Join-Path $activeFull '.env')
        if (-not [string]::IsNullOrWhiteSpace($ev)) {
            $resolvedEv = if ([IO.Path]::IsPathRooted($ev)) { [IO.Path]::GetFullPath($ev) } else { [IO.Path]::GetFullPath((Join-Path $activeFull $ev)) }
            [void]$protectedRoots.Add($resolvedEv)
            $evParent = Split-Path -Parent $resolvedEv
            if (-not [string]::IsNullOrWhiteSpace($evParent)) { [void]$protectedRoots.Add($evParent) }
        }
    }
    $protectedNames = @('oscar-storage', 'archive', 'backups', 'secrets', 'tls', 'oscar-update-work', 'remote-access', 'host-ipc', 'host-health', 'ups')

    $priorCandidates = New-Object 'System.Collections.Generic.List[object]'
    foreach ($entry in @(Get-ChildItem -LiteralPath $scanRoot -Directory -Force -ErrorAction SilentlyContinue)) {
        if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        if ($protectedNames -contains $entry.Name.ToLowerInvariant()) { continue }
        if (Test-Path -LiteralPath (Join-Path $entry.FullName '.oscar-storage-root')) { continue }

        $releaseDir = $null
        $deleteTarget = $null
        $verStr = ''
        if ($entry.Name -cmatch '^oscar-(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)(?:-r[0-9]+)?$') {
            if (Test-Path -LiteralPath (Join-Path $entry.FullName 'oscar-setup.ps1') -PathType Leaf) {
                $releaseDir = [IO.Path]::GetFullPath($entry.FullName)
                $deleteTarget = $releaseDir
                $verStr = $Matches[1]
            }
        } elseif ($entry.Name -cmatch '^(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$') {
            $verStr = $Matches[1]
            $nestedChild = Join-Path $entry.FullName ("oscar-" + $verStr)
            if ((Test-Path -LiteralPath $nestedChild -PathType Container) -and
                (Test-Path -LiteralPath (Join-Path $nestedChild 'oscar-setup.ps1') -PathType Leaf)) {
                $releaseDir = [IO.Path]::GetFullPath($nestedChild)
                $childItems = @(Get-ChildItem -LiteralPath $entry.FullName -Force -ErrorAction SilentlyContinue)
                if ($childItems.Count -eq 1) {
                    $deleteTarget = [IO.Path]::GetFullPath($entry.FullName)
                } else {
                    $deleteTarget = $releaseDir
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($releaseDir)) { continue }
        if ($releaseDir.Equals($activeFull, [StringComparison]::OrdinalIgnoreCase)) { continue }

        $overlapsProtected = $false
        foreach ($pr in $protectedRoots) {
            if (Test-PathEqualsOrOverlaps $deleteTarget $pr) {
                $overlapsProtected = $true
                break
            }
        }
        if ($overlapsProtected) { continue }

        $isPrev = (-not [string]::IsNullOrWhiteSpace($PreviousReleaseDir)) -and
            $releaseDir.Equals([IO.Path]::GetFullPath($PreviousReleaseDir), [StringComparison]::OrdinalIgnoreCase)
        [void]$priorCandidates.Add([pscustomobject]@{
            ReleaseDir   = $releaseDir
            DeleteTarget = $deleteTarget
            Version      = $verStr
            IsPrevious   = $isPrev
            LastWriteUtc = $entry.LastWriteTimeUtc
        })
    }

    $sortedPrior = @($priorCandidates.ToArray() | Sort-Object -Property @{ Expression = 'IsPrevious'; Descending = $true }, @{ Expression = 'LastWriteUtc'; Descending = $true })
    $keepDirs = New-Object 'System.Collections.Generic.List[string]'
    [void]$keepDirs.Add($activeFull)
    $pruneDirs = New-Object 'System.Collections.Generic.List[string]'
    for ($idx = 0; $idx -lt $sortedPrior.Count; $idx++) {
        if ($idx -lt $KeepPrior) {
            [void]$keepDirs.Add($sortedPrior[$idx].ReleaseDir)
        } else {
            [void]$pruneDirs.Add($sortedPrior[$idx].DeleteTarget)
        }
    }
    return [pscustomobject]@{
        KeepDirs  = @($keepDirs.ToArray())
        PruneDirs = @($pruneDirs.ToArray())
    }
}

function Invoke-PostUpgradeCleanup {
    param(
        [Parameter(Mandatory = $true)][string]$ActiveReleaseDir,
        [string]$PreviousReleaseDir = ''
    )
    if ($env:OSCAR_UPDATE_SKIP_PRUNE -eq '1') { return }
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $activeVer = Get-EnvFileValue -Key 'OSCAR_VERSION' -DefaultValue '' -FilePath (Join-Path $ActiveReleaseDir '.env')
        # Guard: refuse cleanup if a PostgreSQL side-by-side rollback directory is still present.
        # Use --entrypoint find directly (no sh -c / $var / inner quotes) so Windows PowerShell 5.1 -> wsl.exe
        # argument marshaling can never corrupt quoting or falsely trigger the rollback guard.
        if (-not [string]::IsNullOrWhiteSpace($activeVer)) {
            $rbCheckInv = Resolve-UpdateDockerInvocation @(
                'run', '--rm', '--memory=128m', '--pids-limit=64', '--network', 'none', '--read-only',
                '--user', '999:999', '-v', 'oscar_postgres_data:/var/lib/postgresql:ro',
                '--entrypoint', 'find', "oscar-postgis:$activeVer",
                '/var/lib/postgresql', '-maxdepth', '1', '-name', '.oscar-rollback-*'
            )
            $rbCheckInvSplatArgs = @($rbCheckInv.Arguments)
            $rbOut = (@(& $rbCheckInv.FilePath @rbCheckInvSplatArgs 2>$null) -join "`n").Trim()
            if ($rbOut -match '(?m)^/var/lib/postgresql/\.oscar-rollback-') {
                Write-Warning 'Skipping post-upgrade cleanup because a PostgreSQL .oscar-rollback-* directory is still present.'
                return
            }
        }

        $keepPrior = Get-KeepPriorReleasesCount $ActiveReleaseDir
        $plan = Get-ReleaseCleanupCandidates -ActiveReleaseDir $ActiveReleaseDir -PreviousReleaseDir $PreviousReleaseDir -KeepPrior $keepPrior

        # 1. Collect Docker images referenced by active + retained prior releases plus running containers.
        $protectedImages = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($relDir in @($plan.KeepDirs)) {
            $composePath = Join-Path $relDir 'compose.yaml'
            $envPath = Join-Path $relDir '.env'
            if ((Test-Path -LiteralPath $composePath -PathType Leaf) -and (Test-Path -LiteralPath $envPath -PathType Leaf)) {
                $cfgInv = Resolve-UpdateDockerInvocation @('compose', '--project-name', 'oscar', '--project-directory', $relDir, '--env-file', $envPath, '--file', $composePath, 'config', '--images')
                $cfgInvSplatArgs = @($cfgInv.Arguments)
                foreach ($imgLine in @(& $cfgInv.FilePath @cfgInvSplatArgs 2>$null)) {
                    $trimmed = ([string]$imgLine).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($trimmed)) { [void]$protectedImages.Add($trimmed) }
                }
            }
            $rVer = Get-EnvFileValue -Key 'OSCAR_VERSION' -DefaultValue '' -FilePath $envPath
            if (-not [string]::IsNullOrWhiteSpace($rVer)) {
                foreach ($repo in @('oscar', 'oscar-postgis', 'oscar-gateway', 'oscar-tunnel', 'oscar-rpm-proxy', 'oscar-academy-proxy', 'oscar-sandbox', 'ghcr.io/ornl/oscar', 'ghcr.io/ornl/oscar-postgis')) {
                    [void]$protectedImages.Add("${repo}:${rVer}")
                }
            }
        }
        # If no sibling prior release directory exists on disk (e.g. direct single-dir upgrade),
        # still protect the newest $keepPrior non-active semver image version(s) for rollback safety.
        if ($keepPrior -gt 0 -and @($plan.KeepDirs).Count -le 1) {
            $oscarTagInv = Resolve-UpdateDockerInvocation @('images', 'oscar', '--format', '{{.Tag}}')
            $oscarTagArgs = @($oscarTagInv.Arguments)
            $priorSemVers = New-Object 'System.Collections.Generic.List[string]'
            foreach ($tLine in @(& $oscarTagInv.FilePath @oscarTagArgs 2>$null)) {
                $tVal = ([string]$tLine).Trim()
                if ($tVal -cmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$' -and $tVal -cne $activeVer -and (-not ($priorSemVers -ccontains $tVal))) {
                    [void]$priorSemVers.Add($tVal)
                }
            }
            $keptExtra = 0
            foreach ($pv in @($priorSemVers.ToArray())) {
                if ($keptExtra -ge $keepPrior) { break }
                foreach ($repo in @('oscar', 'oscar-postgis', 'oscar-gateway', 'oscar-tunnel', 'oscar-rpm-proxy', 'oscar-academy-proxy', 'oscar-sandbox', 'ghcr.io/ornl/oscar', 'ghcr.io/ornl/oscar-postgis')) {
                    [void]$protectedImages.Add("${repo}:${pv}")
                }
                $keptExtra++
            }
        }
        $psInv = Resolve-UpdateDockerInvocation @('ps', '-a', '--format', '{{.Image}}')
        $psInvSplatArgs = @($psInv.Arguments)
        foreach ($runImg in @(& $psInv.FilePath @psInvSplatArgs 2>$null)) {
            $trimmed = ([string]$runImg).Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) { [void]$protectedImages.Add($trimmed) }
        }

        # 2. Prune older unpacked release folders beyond KeepPrior (never touching oscar-storage/secrets/backups).
        foreach ($pruneDir in @($plan.PruneDirs)) {
            if (Test-Path -LiteralPath $pruneDir -PathType Container) {
                $pItem = Get-Item -LiteralPath $pruneDir -Force -ErrorAction SilentlyContinue
                if ($pItem -and (($pItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                    Write-Host "Pruning superseded OSCAR release directory: $pruneDir"
                    Remove-Item -LiteralPath $pruneDir -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }

        # 3. Prune older unreferenced semver OSCAR-repo images and superseded bundled base tags ONLY
        # (never custom/baseline/third-party images; keeps active + at most $keepPrior prior version).
        $oscarRepos = @('oscar', 'oscar-postgis', 'oscar-gateway', 'oscar-tunnel', 'oscar-rpm-proxy', 'oscar-academy-proxy', 'oscar-sandbox')
        $bundledBaseRepos = @('nginx/nginx-unprivileged', 'postgis/postgis', 'ghcr.io/ornl/postgis')
        $imgListInv = Resolve-UpdateDockerInvocation @('images', '--format', '{{.Repository}}:{{.Tag}}')
        $imgListInvSplatArgs = @($imgListInv.Arguments)
        foreach ($imgRef in @(& $imgListInv.FilePath @imgListInvSplatArgs 2>$null)) {
            $ref = ([string]$imgRef).Trim()
            if ([string]::IsNullOrWhiteSpace($ref) -or $ref -match ':<none>$') { continue }
            $colonIdx = $ref.LastIndexOf(':')
            if ($colonIdx -le 0) { continue }
            $repoName = $ref.Substring(0, $colonIdx)
            $tagName = $ref.Substring($colonIdx + 1)
            $leafRepo = if ($repoName.Contains('/')) { $repoName.Substring($repoName.LastIndexOf('/') + 1) } else { $repoName }
            $isOscarRepo = ($oscarRepos -contains $leafRepo)
            $isBundledBase = ($bundledBaseRepos -contains $repoName.ToLowerInvariant())
            if ($isOscarRepo) {
                if ($tagName -cnotmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') { continue }
            } elseif (-not $isBundledBase) {
                continue
            }
            if ($protectedImages.Contains($ref)) { continue }
            $rmiInv = Resolve-UpdateDockerInvocation @('image', 'rm', $ref)
            $rmiInvSplatArgs = @($rmiInv.Arguments)
            & $rmiInv.FilePath @rmiInvSplatArgs *> $null
        }

        # 4. Prune dangling layers immediately and cap Docker BuildKit cache at 4GB (plus >24h stale layers).
        $imgPruneInv = Resolve-UpdateDockerInvocation @('image', 'prune', '--force', '--filter', 'dangling=true')
        $imgPruneInvSplatArgs = @($imgPruneInv.Arguments)
        & $imgPruneInv.FilePath @imgPruneInvSplatArgs *> $null
        $bcCap = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_BUILD_CACHE_KEEP_STORAGE)) { $env:OSCAR_BUILD_CACHE_KEEP_STORAGE.Trim() } else { '4GB' }
        $builderAgeInv = Resolve-UpdateDockerInvocation @('builder', 'prune', '--force', '--filter', 'until=24h')
        $builderAgeArgs = @($builderAgeInv.Arguments)
        & $builderAgeInv.FilePath @builderAgeArgs *> $null
        $builderCapInv = Resolve-UpdateDockerInvocation @('builder', 'prune', '--force', '--reserved-space', $bcCap)
        $builderCapArgs = @($builderCapInv.Arguments)
        & $builderCapInv.FilePath @builderCapArgs *> $null
        if ($LASTEXITCODE -ne 0) {
            $builderLegacyInv = Resolve-UpdateDockerInvocation @('builder', 'prune', '--force', '--keep-storage', $bcCap)
            $builderLegacyArgs = @($builderLegacyInv.Arguments)
            & $builderLegacyInv.FilePath @builderLegacyArgs *> $null
        }

        # 5. Sweep orphaned ephemeral USB backup staging volumes older than 24h.
        $volListInv = Resolve-UpdateDockerInvocation @('volume', 'ls', '--quiet')
        $cutoffUtc = [DateTime]::UtcNow.AddHours(-24)
        $volListInvSplatArgs = @($volListInv.Arguments)
        foreach ($volLine in @(& $volListInv.FilePath @volListInvSplatArgs 2>$null)) {
            $volName = ([string]$volLine).Trim()
            if ($volName -cnotmatch '^oscar_usb_(?:pg|state)stage_[0-9a-f]+$' -and
                $volName -cnotmatch '^oscar_usb_(?:pgverify|rscratch)_[0-9a-f]+$') { continue }
            $inspInv = Resolve-UpdateDockerInvocation @('volume', 'inspect', '--format', '{{.CreatedAt}}', $volName)
            $inspInvSplatArgs = @($inspInv.Arguments)
            $createdRaw = ((@(& $inspInv.FilePath @inspInvSplatArgs 2>$null)) -join '').Trim()
            $parsedDt = [DateTimeOffset]::MinValue
            if (-not [string]::IsNullOrWhiteSpace($createdRaw) -and
                [DateTimeOffset]::TryParse($createdRaw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsedDt)) {
                if ($parsedDt.UtcDateTime -lt $cutoffUtc) {
                    $rmVolInv = Resolve-UpdateDockerInvocation @('volume', 'rm', '-f', $volName)
                    $rmVolInvSplatArgs = @($rmVolInv.Arguments)
                    & $rmVolInv.FilePath @rmVolInvSplatArgs *> $null
                }
            }
        }

        # 6. Remove any stale pre-4.4.2 offline VHDX compaction marker (never arm boot-time sparse/compaction).
        $staleVhdxMarker = Join-Path (Join-Path $env:ProgramData 'OSCAR') 'compact-docker-vhdx.pending'
        if (Test-Path -LiteralPath $staleVhdxMarker -PathType Leaf) {
            Remove-Item -LiteralPath $staleVhdxMarker -Force -ErrorAction SilentlyContinue
        }

        # 6b. Re-compact WSL 2 Normal-zone contiguous memory after post-upgrade Docker image/BuildKit
        # pruning so heavy build/prune page cache never leaves order>=7 headroom depleted.
        if ($env:OSCAR_UPDATE_DRY_RUN_UPGRADE -ne '1') {
            $wslMemInv = Resolve-UpdateDockerInvocation @('info')
            if ($wslMemInv -and $wslMemInv.IsWslNative) {
                $wslDistroName = if ($wslMemInv.Runtime -and -not [string]::IsNullOrWhiteSpace([string]$wslMemInv.Runtime.WslDistro)) {
                    [string]$wslMemInv.Runtime.WslDistro
                } else {
                    'OSCAR-Linux'
                }
                $wslCompactScript = (@'
sysctl -w vm.min_free_kbytes=131072 >/dev/null 2>&1 || true
sysctl -w vm.watermark_scale_factor=200 >/dev/null 2>&1 || true
[ -w /proc/sys/vm/drop_caches ] && echo 2 >/proc/sys/vm/drop_caches 2>/dev/null || true
[ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
hi_order=$(awk '$4 == "Normal" { n = $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print (has_n ? n : t) + 0 }' /proc/buddyinfo 2>/dev/null || echo 16)
if [ "${hi_order:-16}" -lt 16 ]; then
    [ -w /proc/sys/vm/drop_caches ] && echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
    [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
fi
'@).Replace("`r`n", "`n") + "`n"
                if (Get-Command Invoke-OscarWslCommand -ErrorAction SilentlyContinue) {
                    [void](Invoke-OscarWslCommand -WslExe ([string]$wslMemInv.FilePath) -Arguments @('-d', $wslDistroName, '-u', 'root', '--', 'sh', '-s') -StdinText $wslCompactScript -Quiet)
                } else {
                    $prevMemEap = $ErrorActionPreference
                    $ErrorActionPreference = 'Continue'
                    try {
                        $wslCompactScript | & $wslMemInv.FilePath -d $wslDistroName -u root -- sh -s *> $null
                    } finally {
                        $ErrorActionPreference = $prevMemEap
                    }
                }
            }
        }

        # 7. Refresh host-health telemetry immediately so /health?tab=infrastructure reflects
        # post-prune disk headroom, active ext4 usage, and reclaimable VHDX slack.
        if ($env:OSCAR_UPDATE_DRY_RUN_UPGRADE -ne '1') {
            $hostHealthScript = Join-Path $ActiveReleaseDir 'oscar-host-health.ps1'
            if (Test-Path -LiteralPath $hostHealthScript -PathType Leaf) {
                $hhItem = Get-Item -LiteralPath $hostHealthScript -Force -ErrorAction SilentlyContinue
                if ($null -ne $hhItem -and (($hhItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                    $psHealthExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                    if (Test-Path -LiteralPath $psHealthExe -PathType Leaf) {
                        & $psHealthExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hostHealthScript snapshot -Quiet *> $null
                    }
                }
            }
        }
    } catch {
        Write-Warning "Post-upgrade cleanup encountered a non-fatal warning: $($_.Exception.Message)"
    } finally {
        $ErrorActionPreference = $prevPref
    }
}

function Test-LocalHttpsReady {
    param([string]$TargetDir)
    $port = Get-EnvFileValue -Key 'OSCAR_HTTPS_PORT' -DefaultValue '443' -FilePath (Join-Path $TargetDir '.env')
    $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not (Test-Path -LiteralPath $curlExe)) { return $true }
    for ($i = 0; $i -lt 30; $i++) {
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & $curlExe -fsSk --connect-timeout 3 --max-time 5 "https://127.0.0.1:$port/healthz" >$null 2>$null
            if ($LASTEXITCODE -eq 0) { return $true }
        } finally { $ErrorActionPreference = $prev }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Invoke-SystemUpgrade {
    param(
        [string]$TargetVer = '',
        [string]$ZipSource = '',
        [string]$ExpectedSha = '',
        [bool]$CreateBackupFirst = $false,
        [string]$ReqId = 'cli',
        [string]$JobAction = 'upgrade',
        [string]$TargetChannel = '',
        [int]$WaitBudgetSeconds = 1800,
        [bool]$AllowUnsigned = $false,
        [bool]$AllowDowngrade = $false,
        [bool]$CompactVhdx = $false
    )
    if ($JobAction -notlike 'cli-*') {
        $AllowUnsigned = $false
        $AllowDowngrade = $false
        $CompactVhdx = $false
    }
    if ($WaitBudgetSeconds -lt 0 -or $WaitBudgetSeconds -gt 3600) {
        throw "WaitForBackupSeconds must be between 0 and 3600 (received $WaitBudgetSeconds)."
    }
    Assert-Administrator
    $workRoot = $null
    $workTmp = $null
    $pausedContinualBackup = $false
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $dlUrl = ''

    try {
        if (-not (Test-Path -LiteralPath (Join-Path $ScriptRoot '.env'))) {
            throw 'Current OSCAR directory is not initialized (.env not found).'
        }
        if ((Get-AvailableDiskGib) -lt $MinFreeDiskGib) {
            throw "Insufficient free disk space ($(Get-AvailableDiskGib) GiB available; >= $MinFreeDiskGib GiB required)."
        }

        $workRoot = Resolve-UpdateWorkRoot
        $workTmp = Join-Path $workRoot "oscar-update-$([Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $workTmp -Force | Out-Null
        Protect-OscarSecretPath -Path $workTmp -DockerUsersAccess 'None'

        # Pause any scheduled OSCAR-ContinualBackup task so no new cycle starts while waiting/upgrading.
        try {
            $cbTask = Get-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue
            if ($null -ne $cbTask -and $cbTask.State -ne 'Disabled') {
                Disable-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue | Out-Null
                $pausedContinualBackup = $true
            }
        } catch {}

        # Queued wait-for-backup gate: wait cleanly for any in-flight continual backup,
        # storage backup lock, or USB backup container while reporting live WAITING_FOR_BACKUP
        # progress and honoring administrator Cancel Wait requests.
        $waitStart = [DateTime]::UtcNow
        $waitPollSec = 2
        if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_UPDATE_WAIT_POLL_SECONDS)) {
            $parsedPoll = 0
            if ([int]::TryParse($env:OSCAR_UPDATE_WAIT_POLL_SECONDS, [ref]$parsedPoll) -and $parsedPoll -gt 0) {
                $waitPollSec = $parsedPoll
            }
        }
        $lastLogSec = -999
        while ($true) {
            if (Test-UpdateCancelWaitRequested -ExpectedReqId $ReqId) {
                Write-BridgeStatusJson -State 'CANCELLED' -Stage 'CANCELLED' -Pct 0 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message 'Queued upgrade wait was cancelled before modifying containers.' -Cancellable $false
                Write-Host 'Queued upgrade wait cancelled by administrator before modifying containers.' -ForegroundColor Yellow
                if ($JobAction -like 'cli-*') { exit 130 }
                return
            }
            $busyReason = Get-ActiveBackupBusyReason
            if ([string]::IsNullOrWhiteSpace($busyReason)) {
                break
            }
            $elapsedSec = [int][Math]::Floor(([DateTime]::UtcNow - $waitStart).TotalSeconds)
            if ($WaitBudgetSeconds -eq 0 -or $elapsedSec -ge $WaitBudgetSeconds) {
                $timeoutMsg = "Timed out after ${elapsedSec}s waiting for active backup ($busyReason) to finish before starting upgrade."
                Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message $timeoutMsg -Cancellable $false -WaitElapsedSeconds $elapsedSec -WaitBudgetSeconds $WaitBudgetSeconds -WaitReason $busyReason
                throw $timeoutMsg
            }
            $waitMsg = "Waiting for active backup to complete before starting upgrade (${elapsedSec}s / ${WaitBudgetSeconds}s; $busyReason)..."
            if (($elapsedSec - $lastLogSec) -ge 15) {
                Write-Host $waitMsg -ForegroundColor Yellow
                $lastLogSec = $elapsedSec
            }
            Write-BridgeStatusJson -State 'WAITING_FOR_BACKUP' -Stage 'WAITING_FOR_BACKUP' -Pct 8 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message $waitMsg -Cancellable $true -WaitElapsedSeconds $elapsedSec -WaitBudgetSeconds $WaitBudgetSeconds -WaitReason $busyReason
            Start-Sleep -Seconds $waitPollSec
        }

        if (Test-UpdateCancelWaitRequested -ExpectedReqId $ReqId) {
            Write-BridgeStatusJson -State 'CANCELLED' -Stage 'CANCELLED' -Pct 0 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message 'Queued upgrade wait was cancelled before modifying containers.' -Cancellable $false
            Write-Host 'Queued upgrade wait cancelled by administrator right before starting upgrade.' -ForegroundColor Yellow
            if ($JobAction -like 'cli-*') { exit 130 }
            return
        }

        $curVer = Get-OscarVersion
        $curIsSemVer40 = $false
        try { Assert-SemVer40 $curVer; $curIsSemVer40 = $true } catch { $curIsSemVer40 = $false }
        $curlProtoArgs = if ($env:OSCAR_UPDATE_ALLOW_CUSTOM_BASE_URL -eq '1') { @() } else { @('--proto', '=https', '--proto-redir', '=https') }

        if (-not $ZipSource) {
            Write-BridgeStatusJson -State 'RUNNING' -Stage 'CHECKING' -Pct 10 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message 'Checking GitHub Releases (no login required)...'
            Assert-AllowedGitHubOrigin
            if (-not $TargetVer) {
                $rel = Get-LatestGitHubRelease -TargetChannel $TargetChannel
                $TargetVer = $rel.Version
                if (-not $ExpectedSha) { $ExpectedSha = $rel.ExpectedSha256 }
            }
            Assert-SemVer40 $TargetVer
            if ((-not $AllowDowngrade) -and $curIsSemVer40 -and (Test-SemVerGreater -A $curVer -B $TargetVer)) {
                throw "Refusing downgrade from installed OSCAR $curVer to $TargetVer (pass CLI -AllowDowngrade to override)."
            }
            if (-not $ExpectedSha) {
                $shaUrl = "$GitHubBase/releases/download/v$TargetVer/oscar-$TargetVer.zip.sha256"
                $shaResp = Invoke-WebRequest -UseBasicParsing -Uri $shaUrl -Headers @{ 'User-Agent' = 'OSCAR-SystemUpdater/4.0' } -TimeoutSec 15
                $shaTxt = if ($shaResp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($shaResp.Content) } else { [string]$shaResp.Content }
                if ($shaTxt -match '\b([0-9a-fA-F]{64})\b') { $ExpectedSha = $Matches[1].ToLowerInvariant() }
            }
            if (-not (Test-ValidSha256Hex $ExpectedSha)) {
                throw "Could not retrieve a valid 64-character SHA-256 checksum for oscar-$TargetVer.zip."
            }
        } else {
            if (-not (Test-Path -LiteralPath $ZipSource)) { throw "Bundle zip file not found: $ZipSource" }
            $zipItem = Get-Item -LiteralPath $ZipSource -Force
            if ($zipItem.PSIsContainer -or (($zipItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
                throw "Refused unsafe release bundle path: $ZipSource"
            }
            # Require valid 64-hex SHA-256 on ALL staged updates (never allow blank expectedSha256).
            if ([string]::IsNullOrWhiteSpace($ExpectedSha) -and ($JobAction -ne 'upgrade-staged') -and (Test-Path -LiteralPath "$ZipSource.sha256")) {
                $sidecarItem = Get-Item -LiteralPath "$ZipSource.sha256" -Force
                if (-not $sidecarItem.PSIsContainer -and (($sidecarItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                    $sidecarTxt = [IO.File]::ReadAllText($sidecarItem.FullName)
                    if ($sidecarTxt -match '\b([0-9a-fA-F]{64})\b') { $ExpectedSha = $Matches[1].ToLowerInvariant() }
                }
            }
            if (-not (Test-ValidSha256Hex $ExpectedSha)) {
                if (($JobAction -eq 'upgrade-staged') -or ($env:OSCAR_UPDATE_ALLOW_UNVERIFIED_CLI_ZIP -ne '1')) {
                    throw 'Rejected update bundle: a valid 64-character hexadecimal expectedSha256 is required before extraction.'
                }
            }
            # Copy caller-supplied bundle into private workTmp before verifying digest, signature, or ZIP headers.
            $stagedInput = Join-Path $workTmp 'input-bundle.zip'
            Copy-Item -LiteralPath $ZipSource -Destination $stagedInput -Force
            foreach ($sigExt in @('.sig', '.minisig')) {
                $candSig = "$ZipSource$sigExt"
                if (Test-Path -LiteralPath $candSig) {
                    $sItem = Get-Item -LiteralPath $candSig -Force
                    if ((-not $sItem.PSIsContainer) -and (($sItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                        Copy-Item -LiteralPath $candSig -Destination "$stagedInput$sigExt" -Force
                    }
                }
            }
            $ZipSource = $stagedInput
            if ($TargetVer) {
                Assert-SemVer40 $TargetVer
            }
        }

        if ($CreateBackupFirst) {
            $usbBackupScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
            $bmode = Get-EnvFileValue -Key 'OSCAR_BACKUP_MODE' -DefaultValue 'disabled'
            if ((Test-UsbBackupAttached) -and (Test-Path -LiteralPath $usbBackupScript)) {
                Write-BridgeStatusJson -State 'RUNNING' -Stage 'BACKING_UP' -Pct 22 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message 'Running zero-downtime incremental pre-upgrade sync to attached USB NVMe backup drive...'
                & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $usbBackupScript sync
                if ($LASTEXITCODE -ne 0) { throw 'Pre-upgrade USB NVMe backup sync failed; deployment was left untouched.' }
            } elseif ($bmode -eq 'single') {
                Write-BridgeStatusJson -State 'RUNNING' -Stage 'BACKING_UP' -Pct 22 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message 'Creating pre-upgrade encrypted backup snapshot...'
                & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $ScriptRoot 'oscar-setup.ps1') backup
                if ($LASTEXITCODE -ne 0) { throw 'Pre-upgrade backup failed; deployment was left untouched.' }
            }
        }

        if (-not $ZipSource) {
            $dlUrl = "$GitHubBase/releases/download/v$TargetVer/oscar-$TargetVer.zip"
            $dlDest = Join-Path $workTmp "oscar-$TargetVer.zip"
            Write-BridgeStatusJson -State 'RUNNING' -Stage 'DOWNLOADING' -Pct 38 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message "Downloading oscar-$TargetVer.zip from GitHub Releases..."
            $curlExe = Join-Path $env:SystemRoot 'System32\curl.exe'
            if (Test-Path -LiteralPath $curlExe) {
                & $curlExe @curlProtoArgs -fL --retry 2 --connect-timeout 15 -A 'OSCAR-SystemUpdater/4.0' -o $dlDest $dlUrl
                if ($LASTEXITCODE -ne 0) { throw "Download failed for $dlUrl" }
            } else {
                $prevProgress = $ProgressPreference
                $ProgressPreference = 'SilentlyContinue'
                try {
                    Invoke-WebRequest -UseBasicParsing -Uri $dlUrl -OutFile $dlDest -Headers @{ 'User-Agent' = 'OSCAR-SystemUpdater/4.0' }
                } finally {
                    $ProgressPreference = $prevProgress
                }
            }
            $ZipSource = $dlDest
        }

        Write-BridgeStatusJson -State 'RUNNING' -Stage 'VERIFYING_SHA256' -Pct 52 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message 'Verifying SHA-256 cryptographic digest of release archive...'
        $actualSha = (Get-FileHash -LiteralPath $ZipSource -Algorithm SHA256).Hash.ToLowerInvariant()
        if ((-not (Test-ValidSha256Hex $ExpectedSha)) -or ($ExpectedSha.Trim().ToLowerInvariant() -cne $actualSha)) {
            throw "SHA-256 verification failed on $ZipSource (expected $ExpectedSha, computed $actualSha)."
        }

        Assert-ReleaseSignature -ZipPath $ZipSource -WorkTmp $workTmp -DownloadUrl $dlUrl -AllowUnsigned $AllowUnsigned

        # Inspect embedded .env.example version AFTER digest + signature verification and enforce version match & monotonicity.
        $embeddedVer = Get-ValidatedReleaseZipVersion -ZipPath $ZipSource
        if (-not $TargetVer) {
            $TargetVer = $embeddedVer
        } elseif ($embeddedVer -cne $TargetVer) {
            throw "Release archive version mismatch: requested $TargetVer, archive contains $embeddedVer."
        }
        Assert-SemVer40 $TargetVer
        if ((-not $AllowDowngrade) -and $curIsSemVer40 -and (Test-SemVerGreater -A $curVer -B $TargetVer)) {
            throw "Refusing downgrade from installed OSCAR $curVer to $TargetVer (pass CLI -AllowDowngrade to override)."
        }

        Write-BridgeStatusJson -State 'RUNNING' -Stage 'EXTRACTING' -Pct 64 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message 'Extracting verified release into clean sibling directory...'
        $expandDir = Join-Path $workTmp 'expanded'
        Expand-ValidatedReleaseZip -ZipPath $ZipSource -DestinationDir $expandDir
        $topDirs = @(Get-ChildItem -LiteralPath $expandDir -Directory)
        if ($topDirs.Count -ne 1) {
            throw 'OSCAR release archive did not expand to a single top-level directory.'
        }
        $extractedRoot = $topDirs[0].FullName
        if (-not (Test-Path -LiteralPath (Join-Path $extractedRoot 'oscar-setup.ps1'))) {
            throw 'Extracted archive is missing oscar-setup.ps1.'
        }

        $targetDir = Resolve-SiblingTargetDir -TargetVer $TargetVer
        $prevBackup = ''
        if (Test-Path -LiteralPath $targetDir) {
            $prevBackup = "$targetDir.prev-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
            Move-Item -LiteralPath $targetDir -Destination $prevBackup -Force
        }
        New-Item -ItemType Directory -Path (Split-Path -Parent $targetDir) -Force | Out-Null
        Move-Item -LiteralPath $extractedRoot -Destination $targetDir -Force

        Copy-DeploymentStateToTarget -SrcDir $ScriptRoot -DstDir $targetDir

        Write-BridgeStatusJson -State 'RUNNING' -Stage 'UPGRADING_CONTAINERS' -Pct 78 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message "Building/loading OSCAR $TargetVer images and upgrading containers (persistent volumes retained)..."

        $upgradeOk = $false
        $prevPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $prevManaged = $env:OSCAR_UPDATE_MANAGED
        try {
            $env:OSCAR_UPDATE_MANAGED = '1'
            & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $targetDir 'oscar-setup.ps1') upgrade
            if ($LASTEXITCODE -eq 0) {
                Write-BridgeStatusJson -State 'RUNNING' -Stage 'WAITING_HEALTHY' -Pct 92 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message "Verifying HTTPS gateway readiness on OSCAR $TargetVer..."
                if (Test-LocalHttpsReady -TargetDir $targetDir) {
                    $upgradeOk = $true
                }
            }
        } finally {
            if ($null -eq $prevManaged) { Remove-Item Env:OSCAR_UPDATE_MANAGED -ErrorAction SilentlyContinue } else { $env:OSCAR_UPDATE_MANAGED = $prevManaged }
            $ErrorActionPreference = $prevPref
        }

        if ($upgradeOk) {
            if ($prevBackup -and (Test-Path -LiteralPath $prevBackup)) {
                Remove-Item -LiteralPath $prevBackup -Recurse -Force -ErrorAction SilentlyContinue
            }
            [void](Sync-UsbBackupReleaseRoot -NewReleaseDir $targetDir)
            Invoke-PostUpgradeCleanup -ActiveReleaseDir $targetDir -PreviousReleaseDir $ScriptRoot
            $newUpdateScript = Join-Path $targetDir 'oscar-update.ps1'
            if (Test-Path -LiteralPath $newUpdateScript) {
                & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $newUpdateScript write-completed-status -Version $TargetVer | Out-Null
            } else {
                Write-BridgeStatusJson -State 'COMPLETED' -Stage 'COMPLETED' -Pct 100 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message "Successfully upgraded OSCAR to $TargetVer."
            }
            Write-Host "OSCAR successfully upgraded to $TargetVer in $targetDir" -ForegroundColor Green
            if ($CompactVhdx) {
                $migrateScript = Join-Path $targetDir 'oscar-migrate-wsl.ps1'
                if (Test-Path -LiteralPath $migrateScript -PathType Leaf) {
                    $mItem = Get-Item -LiteralPath $migrateScript -Force -ErrorAction SilentlyContinue
                    if ($null -ne $mItem -and (($mItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                        Write-Host 'Running opt-in CLI post-upgrade WSL 2 VHDX compaction (AC power & wait-for-idle guarded)...' -ForegroundColor Cyan
                        $prevCompactPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                        try {
                            & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $migrateScript -Mode compact -Confirm COMPACT -WaitForIdleSeconds 600
                            if ($LASTEXITCODE -ne 0) {
                                Write-Warning "Post-upgrade VHDX compaction exited with code $LASTEXITCODE; OSCAR $TargetVer upgrade itself succeeded."
                            }
                            $postCompactHealth = Join-Path $targetDir 'oscar-host-health.ps1'
                            if (Test-Path -LiteralPath $postCompactHealth -PathType Leaf) {
                                & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $postCompactHealth snapshot -Quiet *> $null
                            }
                        } finally {
                            $ErrorActionPreference = $prevCompactPref
                        }
                    }
                }
            }
            return
        }

        Write-BridgeStatusJson -State 'RUNNING' -Stage 'ROLLING_BACK' -Pct 88 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message "Upgrade failed; automatically rolling back to previous OSCAR $(Get-OscarVersion) release..."
        $prevPref = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $prevManagedRb = $env:OSCAR_UPDATE_MANAGED
        try {
            $env:OSCAR_UPDATE_MANAGED = '1'
            & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $ScriptRoot 'oscar-setup.ps1') upgrade | Out-Null
            if ($LASTEXITCODE -ne 0) {
                & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $ScriptRoot 'oscar-setup.ps1') start | Out-Null
            }
        } finally {
            if ($null -eq $prevManagedRb) { Remove-Item Env:OSCAR_UPDATE_MANAGED -ErrorAction SilentlyContinue } else { $env:OSCAR_UPDATE_MANAGED = $prevManagedRb }
            $ErrorActionPreference = $prevPref
        }
        Remove-Item -LiteralPath $targetDir -Recurse -Force -ErrorAction SilentlyContinue
        if ($prevBackup -and (Test-Path -LiteralPath $prevBackup)) {
            Move-Item -LiteralPath $prevBackup -Destination $targetDir -Force -ErrorAction SilentlyContinue
        }
        Write-BridgeStatusJson -State 'ROLLED_BACK' -Stage 'ROLLED_BACK' -Pct 0 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message "Upgrade to $TargetVer failed; automatically restored previous OSCAR $(Get-OscarVersion) deployment."
        throw "Upgrade to $TargetVer failed; rolled back to $(Get-OscarVersion)."
    } catch {
        $errMsg = $_.Exception.Message
        if ($errMsg -notmatch 'rolled back to') {
            Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer $TargetVer -ReqId $ReqId -JobAction $JobAction -Message $errMsg
        }
        throw
    } finally {
        if ($pausedContinualBackup) {
            try {
                Enable-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue | Out-Null
            } catch {}
        }
        if ($workTmp) {
            Remove-Item -LiteralPath $workTmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($workRoot -and ($workRoot -ne $env:TEMP) -and (Test-Path -LiteralPath $workRoot -PathType Container)) {
            $remaining = @(Get-ChildItem -LiteralPath $workRoot -Force -ErrorAction SilentlyContinue)
            if ($remaining.Count -eq 0) {
                Remove-Item -LiteralPath $workRoot -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Enable-UiBridge {
    param([switch]$AutoInstall)
    Assert-Administrator
    $guiPref = (Get-EnvFileValue -Key 'OSCAR_GUI_UPDATE' -DefaultValue 'enabled').ToLowerInvariant()
    if ($AutoInstall -and ((Test-Path -LiteralPath $DisabledMarker) -or ($guiPref -eq 'disabled') -or ($guiPref -eq 'false'))) {
        Write-BridgeStatusJson -State 'IDLE' -Stage 'IDLE' -Pct 0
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
    $ipcDir = Resolve-UpdateHostIpcDir
    $existingStatus = ''
    if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
        $stPath = Join-Path $ipcDir 'status.json'
        $stItem = Get-Item -LiteralPath $stPath -Force -ErrorAction SilentlyContinue
        if ($stItem -and (-not $stItem.PSIsContainer) -and (($stItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
            $existingStatus = [IO.File]::ReadAllText($stPath, $Utf8NoBom)
        }
    } else {
        $existingStatus = Invoke-UpdateControlSh 'cat /var/lib/oscar/.moduledata/update-control/status.json 2>/dev/null || true'
    }
    if (-not $AutoInstall -or [string]::IsNullOrWhiteSpace($existingStatus) -or $existingStatus -notmatch '"state"\s*:\s*"(RUNNING|COMPLETED|FAILED|ROLLED_BACK)"') {
        Write-BridgeStatusJson -State 'IDLE' -Stage 'IDLE' -Pct 0 -Message 'GUI System Update agent active.'
    }
    if (-not $AutoInstall) {
        Write-Host 'Enabled zero-login GUI System Update bridge (OSCAR-UpdateAgent).' -ForegroundColor Green
    }
}

function Disable-UiBridge {
    Assert-Administrator
    New-Item -ItemType Directory -Path (Split-Path -Parent $DisabledMarker) -Force | Out-Null
    [System.IO.File]::WriteAllText($DisabledMarker, 'disabled', $Utf8NoBom)
    Unregister-ScheduledTask -TaskName $AgentTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-BridgeStatusJson -State 'IDLE' -Stage 'IDLE' -Pct 0 -Message 'GUI System Update bridge disabled.'
    Write-Host 'Disabled OSCAR GUI System Update host bridge.'
}

function Invoke-PollBridge {
    Assert-Administrator
    $pidLock = $null
    if (Get-Command Enter-OscarAgentPidLock -ErrorAction SilentlyContinue) {
        $pidLock = Enter-OscarAgentPidLock -AgentName 'oscar-update-poll' -MatchPattern 'oscar-update\.ps1.*(?:poll-bridge|run-once)'
        if (-not $pidLock.Acquired) { return }
    }
    try {
        $ipcDir = Resolve-UpdateHostIpcDir
        $raw = ''
        if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
            # Zero-idle-poll bind-mounted IPC path (./host-ipc/update-control):
            # ZERO docker ps and ZERO docker exec calls when idle!
            $reqPath = Join-Path $ipcDir 'request.json'
            $reqItem = Get-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
            if ($reqItem) {
                if ($reqItem.PSIsContainer -or (($reqItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) -or $reqItem.Length -gt 65536) {
                    Remove-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
                    Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer '' -ReqId '' -JobAction 'poll-bridge' -Message 'Rejected unsafe or oversized update request.'
                    return
                }
                $procPath = Join-Path $ipcDir ('.request-processing-' + [Guid]::NewGuid().ToString('N'))
                try {
                    Move-Item -LiteralPath $reqPath -Destination $procPath -Force -ErrorAction Stop
                    try {
                        $raw = [IO.File]::ReadAllText($procPath, $Utf8NoBom)
                    } finally {
                        Remove-Item -LiteralPath $procPath -Force -ErrorAction SilentlyContinue
                    }
                } catch {}
            }
            if ([string]::IsNullOrWhiteSpace($raw)) {
                $statusPath = Join-Path $ipcDir 'status.json'
                if (-not (Test-Path -LiteralPath $statusPath -PathType Leaf)) {
                    Write-BridgeStatusJson -State 'IDLE' -Stage 'IDLE' -Pct 0
                }
                return
            }
        } else {
            if ([string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId))) {
                return
            }
            $raw = Invoke-UpdateControlSh 'if [ -f /var/lib/oscar/.moduledata/update-control/request.json ]; then mv -f /var/lib/oscar/.moduledata/update-control/request.json /var/lib/oscar/.moduledata/update-control/request.processing && cat /var/lib/oscar/.moduledata/update-control/request.processing && rm -f /var/lib/oscar/.moduledata/update-control/request.processing; fi'
            if ([string]::IsNullOrWhiteSpace($raw)) {
                $hasStatus = Invoke-UpdateControlSh 'if [ -f /var/lib/oscar/.moduledata/update-control/status.json ]; then echo yes; fi'
                if ($hasStatus.Trim() -ne 'yes') {
                    Write-BridgeStatusJson -State 'IDLE' -Stage 'IDLE' -Pct 0
                }
                return
            }
        }
        $reqId = ''
        $reqAction = 'poll-bridge'
        $targetVer = ''
        $jsonValidated = $false
        $statusWritten = $false

        try {
            $trimmedRaw = $raw.TrimStart([char]0xFEFF).TrimStart()
            $req = $trimmedRaw | ConvertFrom-Json
            if (-not $trimmedRaw.StartsWith('{') -or $null -eq $req -or -not ($req -is [System.Management.Automation.PSCustomObject])) {
                $statusWritten = $true
                Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer '' -ReqId '' -JobAction 'poll-bridge' -Message 'Rejected malformed JSON update request.'
                throw 'Rejected malformed JSON update request.'
            }

            $reqIdProp = $req.PSObject.Properties['requestId']
            $reqActionProp = $req.PSObject.Properties['action']
            $targetVerProp = $req.PSObject.Properties['targetVersion']
            $expectedShaProp = $req.PSObject.Properties['expectedSha256']
            $backupFirstProp = $req.PSObject.Properties['createBackupFirst']
            $waitSecProp = $req.PSObject.Properties['waitForBackupSeconds']

            $reqId = if ($null -ne $reqIdProp -and $null -ne $reqIdProp.Value -and ($reqIdProp.Value -is [string] -or $reqIdProp.Value -is [ValueType])) { ([string]$reqIdProp.Value) -replace '[\r\n]', '' } else { '' }
            $reqAction = if ($null -ne $reqActionProp -and $null -ne $reqActionProp.Value -and ($reqActionProp.Value -is [string] -or $reqActionProp.Value -is [ValueType])) { ([string]$reqActionProp.Value) -replace '[\r\n]', '' } else { '' }
            $targetVer = if ($null -ne $targetVerProp -and $null -ne $targetVerProp.Value -and ($targetVerProp.Value -is [string] -or $targetVerProp.Value -is [ValueType])) { ([string]$targetVerProp.Value) -replace '[\r\n]', '' } else { '' }
            $expectedSha = if ($null -ne $expectedShaProp -and $null -ne $expectedShaProp.Value -and ($expectedShaProp.Value -is [string] -or $expectedShaProp.Value -is [ValueType])) { ([string]$expectedShaProp.Value) -replace '[\r\n]', '' } else { '' }
            $backupFirst = ($null -ne $backupFirstProp -and ($backupFirstProp.Value -is [bool]) -and $backupFirstProp.Value)
            $reqWaitSec = 1800
            if ($null -ne $waitSecProp -and $null -ne $waitSecProp.Value) {
                $parsedW = 0
                if ([int]::TryParse([string]$waitSecProp.Value, [ref]$parsedW) -and $parsedW -ge 0 -and $parsedW -le 3600) {
                    $reqWaitSec = $parsedW
                }
            }
            $jsonValidated = $true

            if ($reqAction -eq 'upgrade-github') {
                $statusWritten = $true
                Invoke-SystemUpgrade -TargetVer $targetVer -ExpectedSha $expectedSha -CreateBackupFirst $backupFirst -ReqId $reqId -JobAction $reqAction -WaitBudgetSeconds $reqWaitSec
            } elseif ($reqAction -eq 'upgrade-staged') {
                $bundleProp = $req.PSObject.Properties['bundleFileName']
                $rawBundleName = if ($null -ne $bundleProp -and $null -ne $bundleProp.Value -and ($bundleProp.Value -is [string] -or $bundleProp.Value -is [ValueType])) { ([string]$bundleProp.Value) -replace '[\r\n]', '' } else { '' }
                if ([string]::IsNullOrWhiteSpace($rawBundleName) -or ($rawBundleName -cnotmatch '^oscar-[0-9A-Za-z._-]+\.zip$') -or $rawBundleName.Contains('..')) {
                    $statusWritten = $true
                    Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer $targetVer -ReqId $reqId -JobAction $reqAction -Message 'Rejected invalid staged bundle filename.'
                    throw "Rejected invalid staged bundle filename: $rawBundleName"
                }
                if (-not (Test-ValidSha256Hex $expectedSha)) {
                    $statusWritten = $true
                    Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer $targetVer -ReqId $reqId -JobAction $reqAction -Message 'Staged update rejected: a valid 64-character SHA-256 expectedSha256 is required.'
                    throw 'Staged update rejected: a valid 64-character hexadecimal expectedSha256 is required.'
                }
                $bundleLeaf = $rawBundleName
                $stagedTmpDir = Join-Path (Resolve-UpdateWorkRoot) "oscar-staged-$([Guid]::NewGuid().ToString('N'))"
                New-Item -ItemType Directory -Path $stagedTmpDir -Force | Out-Null
                Protect-OscarSecretPath -Path $stagedTmpDir -DockerUsersAccess 'F'
                $tmpStaged = Join-Path $stagedTmpDir $bundleLeaf
                try {
                    $copiedLocally = $false
                    if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
                        $localStagedSrc = Join-Path (Join-Path $ipcDir 'staged') $bundleLeaf
                        $lsItem = Get-Item -LiteralPath $localStagedSrc -Force -ErrorAction SilentlyContinue
                        if ($lsItem -and (-not $lsItem.PSIsContainer) -and (($lsItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                            Copy-Item -LiteralPath $localStagedSrc -Destination $tmpStaged -Force
                            foreach ($ext in @('sig', 'minisig')) {
                                $sigSrc = "$localStagedSrc.$ext"
                                $sigItem = Get-Item -LiteralPath $sigSrc -Force -ErrorAction SilentlyContinue
                                if ($sigItem -and (-not $sigItem.PSIsContainer) -and (($sigItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                                    Copy-Item -LiteralPath $sigSrc -Destination "$tmpStaged.$ext" -Force
                                }
                            }
                            $copiedLocally = $true
                        }
                    }
                    $copyExitCode = 0
                    if (-not $copiedLocally) {
                        $ver = Get-OscarVersion
                        $copyScript = @'
set -eu
bundle_leaf="$1"
src="/var/lib/oscar/.moduledata/update-control/staged/${bundle_leaf}"
[ -f "$src" ] && [ ! -L "$src" ] || exit 1
cp -- "$src" "/hosttmp/${bundle_leaf}"
for ext in sig minisig; do
    if [ -f "${src}.${ext}" ] && [ ! -L "${src}.${ext}" ]; then
        cp -- "${src}.${ext}" "/hosttmp/${bundle_leaf}.${ext}"
    fi
done
'@ -replace "`r`n", "`n"
                        $copyInv = Resolve-UpdateDockerInvocation @(
                            'run', '--rm', '--memory=256m', '--pids-limit=128', '--network', 'none', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--user', '10001:10001',
                            '-v', 'oscar_oscar_state:/var/lib/oscar:ro', '-v', "${stagedTmpDir}:/hosttmp",
                            '--entrypoint', 'sh', "oscar:$ver", '-c', $copyScript, '--', $bundleLeaf
                        )
                        $copyRes = Invoke-OscarResolvedDockerCommand -ResolvedCommand $copyInv -PassThruOutput
                        $copyExitCode = $copyRes.ExitCode
                    }
                    if ((-not $copiedLocally -and $copyExitCode -ne 0) -or (-not (Test-Path -LiteralPath $tmpStaged))) {
                        $statusWritten = $true
                        Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer $targetVer -ReqId $reqId -JobAction $reqAction -Message "Staged bundle not found: $bundleLeaf"
                        throw "Staged bundle not found: $bundleLeaf"
                    }
                    Protect-OscarSecretPath -Path $stagedTmpDir -DockerUsersAccess 'RX'
                    $statusWritten = $true
                    Invoke-SystemUpgrade -TargetVer $targetVer -ZipSource $tmpStaged -ExpectedSha $expectedSha -CreateBackupFirst $backupFirst -ReqId $reqId -JobAction $reqAction -WaitBudgetSeconds $reqWaitSec
                } finally {
                    Remove-Item -LiteralPath $stagedTmpDir -Recurse -Force -ErrorAction SilentlyContinue
                }
            } else {
                $statusWritten = $true
                $effectiveAction = if ([string]::IsNullOrWhiteSpace($reqAction)) { 'poll-bridge' } else { $reqAction }
                Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer $targetVer -ReqId $reqId -JobAction $effectiveAction -Message 'Rejected malformed or unsupported JSON update request.'
                throw "Rejected malformed or unsupported JSON update request (action='$reqAction')."
            }
        } catch {
            if (-not $statusWritten) {
                $effectiveAction = if ([string]::IsNullOrWhiteSpace($reqAction)) { 'poll-bridge' } else { $reqAction }
                $failMsg = if (-not $jsonValidated) { 'Rejected malformed JSON update request.' } else { $_.Exception.Message }
                Write-BridgeStatusJson -State 'FAILED' -Stage 'FAILED' -Pct 0 -TargetVer $targetVer -ReqId $reqId -JobAction $effectiveAction -Message $failMsg
            }
            Write-Warning "Poll-bridge job $reqId ended with failure: $($_.Exception.Message)"
        }
    } finally {
        if ($null -ne $pidLock -and (Get-Command Exit-OscarAgentPidLock -ErrorAction SilentlyContinue)) {
            Exit-OscarAgentPidLock $pidLock.PidFile
        }
    }
}

if ($env:OSCAR_UPDATE_TEST_MODE -eq '1') {
    return
}

switch ($Action.ToLowerInvariant()) {
    'check' {
        $cur = Get-OscarVersion
        $reqChan = if ($Channel) { Assert-ChannelArg $Channel } else { Get-PersistedReleaseChannel }
        $rel = Get-LatestGitHubRelease -TargetChannel $reqChan
        $avail = Test-SemVerGreater -A $rel.Version -B $cur
        if ($Json) {
            $out = [ordered]@{
                currentVersion = $cur
                channel = $rel.Channel
                isPrerelease = $rel.IsPrerelease
                latestVersion = $rel.Version
                updateAvailable = $avail
                requiresGitHubLogin = $false
                downloadUrl = $rel.DownloadUrl
                expectedSha256 = $rel.ExpectedSha256
            }
            Write-Output ($out | ConvertTo-Json -Compress)
        } else {
            Write-Host "Current installed version: $cur"
            Write-Host "Release channel:           $($rel.Channel)"
            Write-Host "Latest GitHub release:     $($rel.Version) (zero GitHub login required)"
            if ($rel.ExpectedSha256) { Write-Host "Expected SHA-256:          $($rel.ExpectedSha256)" }
            if ($avail) {
                Write-Host "Status:                    UPDATE AVAILABLE ($cur -> $($rel.Version))" -ForegroundColor Yellow
                $chanSuffix = if ($rel.Channel -eq 'dev') { ' --channel dev' } else { '' }
                Write-Host "Apply upgrade:             .\oscar.bat update apply$chanSuffix"
            } else {
                Write-Host 'Status:                    UP TO DATE' -ForegroundColor Green
            }
        }
    }
    'apply' {
        $zipPath = $FromZip
        $reqChan = if ($Channel) { Assert-ChannelArg $Channel } else { '' }
        if ($Staged -and (-not $zipPath)) {
            throw 'Use GUI Apply on staged bundles or specify -FromZip <path-to-oscar.zip>.'
        }
        $unixNow = [int64][Math]::Floor(([DateTime]::UtcNow - [DateTime]::SpecifyKind([DateTime]'1970-01-01', [DateTimeKind]::Utc)).TotalSeconds)
        Invoke-SystemUpgrade -TargetVer $Version -ZipSource $zipPath -ExpectedSha $Sha256 -CreateBackupFirst ([bool]$BackupFirst) -ReqId "cli-$unixNow" -JobAction 'cli-upgrade' -TargetChannel $reqChan -WaitBudgetSeconds $WaitForBackupSeconds -AllowUnsigned ([bool]$AllowUnsigned) -AllowDowngrade ([bool]$AllowDowngrade) -CompactVhdx ([bool]$CompactVhdx)
    }
    'upgrade' {
        $reqChan = if ($Channel) { Assert-ChannelArg $Channel } else { '' }
        Invoke-SystemUpgrade -TargetVer $Version -ZipSource $FromZip -ExpectedSha $Sha256 -CreateBackupFirst ([bool]$BackupFirst) -ReqId 'cli' -JobAction 'cli-upgrade' -TargetChannel $reqChan -WaitBudgetSeconds $WaitForBackupSeconds -AllowUnsigned ([bool]$AllowUnsigned) -AllowDowngrade ([bool]$AllowDowngrade) -CompactVhdx ([bool]$CompactVhdx)
    }
    'channel' {
        if (-not $Channel) {
            Write-Output (Get-PersistedReleaseChannel)
        } else {
            Assert-Administrator
            $saved = Set-PersistedReleaseChannel -Requested $Channel
            Write-Host "OSCAR release channel set to: $saved" -ForegroundColor Green
        }
    }
    'status' {
        $cur = Get-OscarVersion
        $active = Test-BridgeAgentActive
        $ch = Get-PersistedReleaseChannel
        if ($Json) {
            $out = [ordered]@{
                currentVersion = $cur
                releaseChannel = $ch
                agentActive = $active
                releaseDir = $ScriptRoot
                availableDiskGib = (Get-AvailableDiskGib)
            }
            Write-Output ($out | ConvertTo-Json -Compress)
        } else {
            Write-Host 'OSCAR System Update Status'
            Write-Host "  Installed Version: $cur"
            Write-Host "  Release Channel:   $ch"
            Write-Host "  Release Directory: $ScriptRoot"
            Write-Host ("  GUI Update Agent:  " + $(if ($active) { 'ACTIVE' } else { 'DISABLED' }))
            Write-Host "  Free Disk Space:   $(Get-AvailableDiskGib) GiB"
        }
    }
    'enable-ui-bridge' { Enable-UiBridge }
    'install-agent' { Enable-UiBridge -AutoInstall }
    'disable-ui-bridge' { Disable-UiBridge }
    'poll-bridge' { Invoke-PollBridge }
    'run-once' { Invoke-PollBridge }
    'write-completed-status' {
        $v = if ($Version) { $Version } else { Get-OscarVersion }
        Write-BridgeStatusJson -State 'COMPLETED' -Stage 'COMPLETED' -Pct 100 -TargetVer $v -Message "Successfully upgraded OSCAR to $v."
    }
    'prune-after-upgrade' {
        Assert-Administrator
        Invoke-PostUpgradeCleanup -ActiveReleaseDir $ScriptRoot
    }
    default {
        Write-Host 'Usage:'
        Write-Host '  .\oscar.bat update check [--channel stable|dev] [-Json]'
        Write-Host '  .\oscar.bat update apply [--channel stable|dev] [-Version X.Y.Z] [-FromZip FILE] [-Sha256 HEX] [-BackupFirst] [-WaitForBackupSeconds 0..3600] [-AllowUnsigned] [-AllowDowngrade] [-CompactVhdx]'
        Write-Host '  .\oscar.bat update channel [stable|dev]'
        Write-Host '  .\oscar.bat update status [-Json]'
        Write-Host '  .\oscar.bat update enable-ui-bridge | disable-ui-bridge'
    }
}
