#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Detached Host-Agent Admin Bridge (Windows 11 + WSL 2)
Executes strictly allowlisted, schema-validated day-to-day host administration
tasks requested by OSCAR Administrator users over the volume-backed bridge
directory (/var/lib/oscar/.moduledata/host-admin-control) with ZERO container
daemon socket inside any container and ZERO arbitrary shell execution.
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

$MaxRequestBytes = 65536
$MaxSecretKeyBytes = 4096
$MaxOutputBytes = 131072
$MaxRecentTasks = 20
$MaxRetainedResults = 50
$StaleSecretAgeSeconds = 300

foreach ($arg in @($ExtraArgs)) {
    if ($null -eq $arg) { continue }
    $norm = ([string]$arg).Trim().ToLowerInvariant()
    if ($norm -eq '--json' -or $norm -eq '-json') {
        $Json = [switch]::Present
    }
}

$SupportedActions = @(
    'ups-status',
    'ups-configure',
    'ups-disable',
    'ups-dry-run',
    'tls-refresh',
    'archive-status',
    'archive-verify',
    'archive-hold-list',
    'archive-hold-create',
    'archive-hold-release',
    'host-check',
    'host-health-refresh',
    'container-logs',
    'discover-devices',
    'remote-access-status',
    'remote-access-enroll',
    'rpm-proxy-status',
    'rpm-proxy-restart',
    'rpm-proxy-stop',
    'wsl-vhdx-compact'
)

$HostCliOnlyActions = @(
    'init',
    'prepare-host',
    'create-autoinstall-usb',
    'firstboot-wizard',
    'wizard',
    'reset-admin-password',
    'identify-nics',
    'stage-site-network',
    'apply-site-network',
    'rollback-network',
    'stop',
    'restore',
    'usb-backup',
    'continual-backup',
    'archive-purge',
    'archive-dry-run',
    'ups-shutdown'
)

$UuidRegex = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
$RequestIdRegex = '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
$UpsNameRegex = '^[A-Za-z0-9._:@/-]{1,64}$'
$SanRegex = '^[A-Za-z0-9._:-]{1,253}$'
$StoreKeyRegex = '^[A-Za-z0-9._:-]{1,128}$'
$IfaceRegex = '^[A-Za-z0-9._:-]{1,32}$'
$DomainRegex = '^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$'
$ServiceSlugRegex = '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
$LoginUrlRegex = '^https://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/%-]*)?$'
$AuditUserRegex = '^[A-Za-z0-9_.@-]{1,128}$'
$UpsDrivers = @('auto', 'nut', 'apcupsd', 'sysfs', 'win32')
$LogServices = @('oscar', 'postgres', 'gateway')

function Fail([string]$Message) {
    Write-Error "ERROR: $Message"
    exit 1
}

function Test-Administrator {
    if ($env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN -eq '1') { return $true }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator {
    if (-not (Test-Administrator)) {
        Fail 'Run this command from an Administrator PowerShell window.'
    }
}

function Get-NowUtcIso {
    return ([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture))
}

function Get-HostArch {
    $arch = [string]$env:PROCESSOR_ARCHITECTURE
    if ($env:PROCESSOR_ARCHITEW6432) { $arch = [string]$env:PROCESSOR_ARCHITEW6432 }
    switch ($arch.ToUpperInvariant()) {
        'AMD64' { return 'x86_64' }
        'X86_64' { return 'x86_64' }
        'ARM64' { return 'arm64' }
        'X86' { return 'x86' }
        default { if ($arch) { return $arch.ToLowerInvariant() } else { return 'x86_64' } }
    }
}

function Get-EnvFileValue {
    param(
        [string]$Key,
        [string]$DefaultValue = '',
        [string]$FilePath = (Join-Path $ScriptRoot '.env')
    )
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $DefaultValue }
    $item = Get-Item -LiteralPath $FilePath -Force -ErrorAction SilentlyContinue
    if (-not $item -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        return $DefaultValue
    }
    $lines = Get-Content -LiteralPath $FilePath -ErrorAction SilentlyContinue
    $val = $DefaultValue
    foreach ($line in $lines) {
        if ($line -cmatch "^\s*$([regex]::Escape($Key))=(.*)$") {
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

function Initialize-HostAdminNativeMethods {
    if (('OscarHostAdminNative' -as [type]) -and ('OscarHostAdminProcessCapture' -as [type])) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class OscarHostAdminNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool MoveFileEx(string existingName, string newName, uint flags);
}

public sealed class OscarHostAdminProcessCapture : IDisposable {
    private readonly object _sync = new object();
    private readonly StringBuilder _sb = new StringBuilder();
    private readonly int _maxChars;
    private bool _truncated = false;
    private readonly ManualResetEvent _stdoutEof = new ManualResetEvent(false);
    private readonly ManualResetEvent _stderrEof = new ManualResetEvent(false);
    private bool _disposed = false;

    public OscarHostAdminProcessCapture(int maxChars) {
        _maxChars = maxChars > 0 ? maxChars : 262144;
    }

    public void Attach(Process proc) {
        proc.OutputDataReceived += OnStdout;
        proc.ErrorDataReceived += OnStderr;
        proc.BeginOutputReadLine();
        proc.BeginErrorReadLine();
    }

    private void OnStdout(object sender, DataReceivedEventArgs e) {
        if (e == null || e.Data == null) {
            SignalEvent(_stdoutEof);
            return;
        }
        AppendLine(e.Data);
    }

    private void OnStderr(object sender, DataReceivedEventArgs e) {
        if (e == null || e.Data == null) {
            SignalEvent(_stderrEof);
            return;
        }
        AppendLine(e.Data);
    }

    private void SignalEvent(ManualResetEvent ev) {
        lock (_sync) {
            if (_disposed) return;
            try { ev.Set(); } catch { }
        }
    }

    private void AppendLine(string line) {
        lock (_sync) {
            if (_truncated) return;
            if (_sb.Length > 0) {
                if (_sb.Length + 1 > _maxChars) {
                    _truncated = true;
                    return;
                }
                _sb.Append('\n');
            }
            int remaining = _maxChars - _sb.Length;
            if (line.Length <= remaining) {
                _sb.Append(line);
            } else {
                if (remaining > 0) {
                    _sb.Append(line, 0, remaining);
                }
                _truncated = true;
            }
        }
    }

    public void WaitForDrain(int timeoutMs) {
        int bounded = timeoutMs > 0 ? timeoutMs : 1000;
        try { _stdoutEof.WaitOne(bounded); } catch { }
        try { _stderrEof.WaitOne(bounded); } catch { }
    }

    public string GetOutput() {
        lock (_sync) {
            return _sb.ToString();
        }
    }

    public void Dispose() {
        lock (_sync) {
            if (_disposed) return;
            _disposed = true;
            try { _stdoutEof.Close(); } catch { }
            try { _stderrEof.Close(); } catch { }
        }
    }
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
            throw "Refusing reparse point or symbolic link component: $current"
        }
    }
}

function Assert-LeafNameSafe([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name) -or $Name -eq '.' -or $Name -eq '..' -or
        $Name.IndexOf('/') -ge 0 -or $Name.IndexOf('\') -ge 0 -or $Name.IndexOf([char]0) -ge 0) {
        throw "Unsafe leaf filename: $Name"
    }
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
    } finally { $ErrorActionPreference = $prevAcl }
}

function Write-AtomicLocalUtf8File([string]$Directory, [string]$FileName, [string]$Content) {
    Assert-LeafNameSafe $FileName
    Assert-NoReparseComponents $Directory
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) {
        New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    }
    Assert-NoReparseComponents $Directory
    $destPath = Join-Path $Directory $FileName
    $tmpPath = Join-Path $Directory ('.host-tmp-' + [Guid]::NewGuid().ToString('N'))
    $bytes = $Utf8NoBom.GetBytes($Content)
    try {
        $fs = New-Object System.IO.FileStream(
            $tmpPath,
            [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None,
            4096,
            [System.IO.FileOptions]::WriteThrough
        )
        try {
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush($true)
        } finally {
            $fs.Dispose()
        }
        Initialize-HostAdminNativeMethods
        if (-not [OscarHostAdminNative]::MoveFileEx($tmpPath, $destPath, 9)) {
            $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw "MoveFileEx failed replacing $destPath (Win32 error $err)."
        }
    } catch {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Remove-LocalSecretFileSecure([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return }
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0 -and (-not $item.PSIsContainer)) {
        try {
            $len = [int][Math]::Min([Math]::Max($item.Length, 64), $MaxSecretKeyBytes)
            $zeros = New-Object byte[] $len
            [System.IO.File]::WriteAllBytes($Path, $zeros)
        } catch {}
    }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

function Resolve-HostAdminLocalControlDir {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_HOST_ADMIN_CONTROL_DIR)) {
        return [System.IO.Path]::GetFullPath($env:OSCAR_HOST_ADMIN_CONTROL_DIR)
    }
    if (Get-Command Test-OscarHostIpcDirectory -ErrorAction SilentlyContinue) {
        return (Test-OscarHostIpcDirectory -DeploymentRoot $ScriptRoot -ControlName 'host-admin-control')
    }
    $ipcBase = Join-Path $ScriptRoot 'host-ipc'
    $ipcBaseItem = Get-Item -LiteralPath $ipcBase -Force -ErrorAction SilentlyContinue
    if (-not $ipcBaseItem) { return $null }
    if (-not $ipcBaseItem.PSIsContainer -or ($ipcBaseItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing unsafe host-ipc root: $ipcBase"
    }
    $ctrlPath = Join-Path $ipcBase 'host-admin-control'
    $ctrlItem = Get-Item -LiteralPath $ctrlPath -Force -ErrorAction SilentlyContinue
    if (-not $ctrlItem) { return $null }
    if (-not $ctrlItem.PSIsContainer -or ($ctrlItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing unsafe host-ipc control directory: $ctrlPath"
    }
    Assert-NoReparseComponents $ctrlPath
    return [System.IO.Path]::GetFullPath($ctrlPath)
}

function Test-LocalControlDirMode {
    return (-not [string]::IsNullOrWhiteSpace((Resolve-HostAdminLocalControlDir)))
}

function Get-LocalControlDir {
    $resolved = Resolve-HostAdminLocalControlDir
    if ([string]::IsNullOrWhiteSpace($resolved)) {
        throw 'Local host-admin control directory is not available.'
    }
    return $resolved
}

function Resolve-HostAdminDockerInvocation([string[]]$DockerArgs) {
    if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
        return (Resolve-OscarDockerCommand -DockerArgs $DockerArgs)
    }
    return [pscustomobject]@{ FilePath = 'docker'; Arguments = @($DockerArgs); IsWslNative = $false }
}

function Get-RunningOscarContainerId {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        $cmd = Resolve-HostAdminDockerInvocation @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar', '--filter', 'label=com.docker.compose.service=oscar', '--filter', 'status=running')
        $cmdSplatArgs = @($cmd.Arguments)
        $lines = @(& $cmd.FilePath @cmdSplatArgs 2>$null)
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

function Invoke-HostAdminControlSh {
    param(
        [Parameter(Mandatory = $true)][string]$ShCmd,
        [string]$StdinBase64 = ''
    )
    $oscarCid = Get-RunningOscarContainerId
    $prev = $ErrorActionPreference
    $prevOutEnc = $OutputEncoding
    try {
        $ErrorActionPreference = 'Continue'
        $OutputEncoding = $Utf8NoBom
        if (-not [string]::IsNullOrWhiteSpace($oscarCid)) {
            if (-not [string]::IsNullOrEmpty($StdinBase64)) {
                $cmd = Resolve-HostAdminDockerInvocation @('exec', '-i', $oscarCid, 'sh', '-eu', '-c', $ShCmd)
                $cmdSplatArgs = @($cmd.Arguments)
                $out = $StdinBase64 | & $cmd.FilePath @cmdSplatArgs 2>$null
            } else {
                $cmd = Resolve-HostAdminDockerInvocation @('exec', $oscarCid, 'sh', '-eu', '-c', $ShCmd)
                $cmdSplatArgs = @($cmd.Arguments)
                $out = & $cmd.FilePath @cmdSplatArgs 2>$null
            }
            return @{ ExitCode = $LASTEXITCODE; Output = ($out -join "`n") }
        }
        $ver = Get-OscarVersion
        $imgCmd = Resolve-HostAdminDockerInvocation @('image', 'inspect', "oscar:$ver")
        $imgCmdSplatArgs = @($imgCmd.Arguments)
        $imgCheck = & $imgCmd.FilePath @imgCmdSplatArgs 2>$null
        if ($LASTEXITCODE -ne 0) {
            return @{ ExitCode = 2; Output = '' }
        }
        if (-not [string]::IsNullOrEmpty($StdinBase64)) {
            $cmd = Resolve-HostAdminDockerInvocation @('run', '--rm', '--label', 'com.docker.compose.project=oscar-host-admin-bridge', '-i', '--network', 'none', '--user', '10001:10001', '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c', $ShCmd)
            $cmdSplatArgs = @($cmd.Arguments)
            $out = $StdinBase64 | & $cmd.FilePath @cmdSplatArgs 2>$null
        } else {
            $cmd = Resolve-HostAdminDockerInvocation @('run', '--rm', '--label', 'com.docker.compose.project=oscar-host-admin-bridge', '--network', 'none', '--user', '10001:10001', '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c', $ShCmd)
            $cmdSplatArgs = @($cmd.Arguments)
            $out = & $cmd.FilePath @cmdSplatArgs 2>$null
        }
        return @{ ExitCode = $LASTEXITCODE; Output = ($out -join "`n") }
    } finally {
        $OutputEncoding = $prevOutEnc
        $ErrorActionPreference = $prev
    }
}

function Get-Utf8CappedText([string]$Text, [int]$MaxBytes) {
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    if ($Utf8NoBom.GetByteCount($Text) -le $MaxBytes) { return $Text }
    $suffix = "`n...[truncated to 128 KiB]"
    $suffixBytes = $Utf8NoBom.GetByteCount($suffix)
    $budget = [Math]::Max(0, $MaxBytes - $suffixBytes)
    $low = 0
    $high = $Text.Length
    while ($low -lt $high) {
        $mid = [int][Math]::Ceiling(($low + $high) / 2.0)
        $sub = $Text.Substring(0, $mid)
        if ($Utf8NoBom.GetByteCount($sub) -le $budget) {
            $low = $mid
        } else {
            $high = $mid - 1
        }
    }
    if ($low -gt 0 -and [char]::IsHighSurrogate($Text[$low - 1])) {
        $low--
    }
    return ($Text.Substring(0, $low) + $suffix)
}

function Invoke-RedactOutput {
    param(
        [string]$Text,
        [string[]]$ExtraSecrets = @()
    )
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $out = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    foreach ($sec in @($ExtraSecrets)) {
        if (-not [string]::IsNullOrEmpty($sec) -and $sec.Length -ge 4) {
            $out = $out.Replace($sec, '[REDACTED_SECRET]')
        }
    }
    $out = [regex]::Replace($out, '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----', '[REDACTED PRIVATE KEY]')
    $out = [regex]::Replace($out, '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*$', '[REDACTED PRIVATE KEY]')
    $out = [regex]::Replace($out, '(?i)(\bAuthorization\s*:\s*Bearer\s+|\bBearer\s+)[^\s"'',;\]})]+', '$1[REDACTED]')
    $out = [regex]::Replace($out, '(?i)(\bAuthorization\s*:\s*Basic\s+|\bBasic\s+)[A-Za-z0-9+/=._:-]+', '$1[REDACTED]')
    $out = [regex]::Replace($out, '(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|auth[_-]?key|pre[_-]?auth[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|private[_-]?key|pgpassword|cookie|set-cookie)\b(\s*[:=]\s*)(?:"[^"]*"|''[^'']*''|[^\s,;&"''\r\n\]})]+)', '$1$2[REDACTED]')
    $out = [regex]::Replace($out, '(?i)((?:https?|rtsp|postgres(?:ql)?)://[^/\s:@]+:)([^@\s/]+)(@)', '$1[REDACTED]$3')
    $out = [regex]::Replace($out, '\b(?:tskey|hskey)-[A-Za-z0-9_-]{8,}\b', '[REDACTED_KEY]')
    return (Get-Utf8CappedText $out $MaxOutputBytes)
}

function Get-SafePropValue($Obj, [string]$PropName, $DefaultValue = $null) {
    if ($null -eq $Obj) { return $DefaultValue }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($PropName)) { return $Obj[$PropName] }
        return $DefaultValue
    }
    $prop = $Obj.PSObject.Properties[$PropName]
    if ($null -eq $prop) { return $DefaultValue }
    return $prop.Value
}

function Test-HasProp($Obj, [string]$PropName) {
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [System.Collections.IDictionary]) { return $Obj.Contains($PropName) }
    return ($null -ne $Obj.PSObject.Properties[$PropName])
}

function Test-ExactInt($Val) {
    if ($null -eq $Val -or ($Val -is [bool])) { return $false }
    return ($Val -is [int] -or $Val -is [long] -or $Val -is [int16] -or $Val -is [byte])
}

function Test-AllowedKeys($ParamsObj, [string[]]$Allowed) {
    if ($null -eq $ParamsObj) { return $null }
    $keys = @()
    if ($ParamsObj -is [System.Collections.IDictionary]) {
        $keys = @($ParamsObj.Keys | ForEach-Object { [string]$_ })
    } else {
        $keys = @($ParamsObj.PSObject.Properties | ForEach-Object { [string]$_.Name })
    }
    $extra = New-Object System.Collections.Generic.List[string]
    foreach ($k in $keys) {
        if ($k -cnotin $Allowed) { $extra.Add($k) }
    }
    if ($extra.Count -gt 0) {
        return "Unexpected parameter(s): $($extra -join ', ')."
    }
    return $null
}

function ConvertTo-TaskSummaryView($Doc) {
    return [ordered]@{
        requestId      = (Get-SafePropValue $Doc 'requestId' $null)
        action         = (Get-SafePropValue $Doc 'action' $null)
        state          = (Get-SafePropValue $Doc 'state' $null)
        requestedBy    = (Get-SafePropValue $Doc 'requestedBy' $null)
        requestedAtUtc = (Get-SafePropValue $Doc 'requestedAtUtc' $null)
        startedAtUtc   = (Get-SafePropValue $Doc 'startedAtUtc' $null)
        completedAtUtc = (Get-SafePropValue $Doc 'completedAtUtc' $null)
        exitCode       = (Get-SafePropValue $Doc 'exitCode' $null)
        summary        = (Get-SafePropValue $Doc 'summary' $null)
    }
}

function Ensure-ControlStorageAndSweepSecrets {
    if (Test-LocalControlDirMode) {
        $ctrlDir = Get-LocalControlDir
        Assert-NoReparseComponents $ctrlDir
        $resDir = Join-Path $ctrlDir 'results'
        $secDir = Join-Path $ctrlDir 'secrets'
        if (-not (Test-Path -LiteralPath $ctrlDir -PathType Container)) { New-Item -ItemType Directory -Path $ctrlDir -Force | Out-Null }
        if (-not (Test-Path -LiteralPath $resDir -PathType Container)) { New-Item -ItemType Directory -Path $resDir -Force | Out-Null }
        if (-not (Test-Path -LiteralPath $secDir -PathType Container)) { New-Item -ItemType Directory -Path $secDir -Force | Out-Null }
        Assert-NoReparseComponents $resDir
        Assert-NoReparseComponents $secDir
        $nowUtc = [DateTime]::UtcNow
        foreach ($entry in @(Get-ChildItem -LiteralPath $secDir -Force -ErrorAction SilentlyContinue)) {
            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                Remove-Item -LiteralPath $entry.FullName -Force -ErrorAction SilentlyContinue
                continue
            }
            if ($entry.PSIsContainer) { continue }
            if ($entry.Name.EndsWith('.key', [StringComparison]::OrdinalIgnoreCase)) {
                $ageSec = ($nowUtc - $entry.LastWriteTimeUtc).TotalSeconds
                if ($ageSec -ge $StaleSecretAgeSeconds -or $ageSec -lt -60) {
                    Remove-LocalSecretFileSecure $entry.FullName
                }
            }
        }
        return $true
    }

    $initSh = 'set -eu; [ -f /var/lib/oscar/config.json ] || exit 2; B=/var/lib/oscar/.moduledata/host-admin-control; [ ! -L /var/lib/oscar/.moduledata ] || exit 3; [ ! -L $B ] || exit 3; mkdir -p $B/results $B/secrets; [ ! -L $B/results ] && [ -d $B/results ] || exit 3; [ ! -L $B/secrets ] && [ -d $B/secrets ] || exit 3; chmod 0755 $B $B/results; chmod 0700 $B/secrets; find $B/secrets -maxdepth 1 -type l -delete 2>/dev/null || true; find $B/secrets -maxdepth 1 -type f -name ''*.key'' -mmin +5 -delete 2>/dev/null || true'
    $res = Invoke-HostAdminControlSh -ShCmd $initSh
    return ($res.ExitCode -eq 0)
}

function Read-BridgeStatusRaw {
    if (Test-LocalControlDirMode) {
        $ctrlDir = Get-LocalControlDir
        $statusPath = Join-Path $ctrlDir 'status.json'
        if (-not (Test-Path -LiteralPath $statusPath -PathType Leaf)) { return '' }
        $item = Get-Item -LiteralPath $statusPath -Force -ErrorAction SilentlyContinue
        if (-not $item -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) { return '' }
        return [System.IO.File]::ReadAllText($statusPath, $Utf8NoBom)
    }
    $readSh = 'P=/var/lib/oscar/.moduledata/host-admin-control/status.json; if [ -f $P ] && [ ! -L $P ]; then cat $P; fi'
    $res = Invoke-HostAdminControlSh -ShCmd $readSh
    if ($res.ExitCode -eq 0) { return $res.Output }
    return ''
}

function Write-ResultDoc([string]$RequestId, $ResultObj) {
    Assert-LeafNameSafe "$RequestId.json"
    $json = ($ResultObj | ConvertTo-Json -Depth 8) + "`n"
    if (Test-LocalControlDirMode) {
        $resDir = Join-Path (Get-LocalControlDir) 'results'
        Write-AtomicLocalUtf8File $resDir "$RequestId.json" $json
        return
    }
    $b64 = [Convert]::ToBase64String($Utf8NoBom.GetBytes($json))
    $writeSh = 'set -eu; B=/var/lib/oscar/.moduledata/host-admin-control; R=$B/results; mkdir -p $R; chmod 0755 $B $R; T=$(mktemp $R/.host-tmp.XXXXXX); tr -d ''\r\n'' | base64 -d > $T; chmod 0644 $T; mv -f $T $R/' + $RequestId + '.json; ls -1t $R/*.json 2>/dev/null | tail -n +51 | xargs -r rm -f -- 2>/dev/null || true'
    [void](Invoke-HostAdminControlSh -ShCmd $writeSh -StdinBase64 $b64)
}

function Write-StatusDoc {
    param(
        [bool]$AgentActive,
        [bool]$Busy,
        $ActiveRequestId = $null,
        $ActiveAction = $null,
        $UpdatedTaskSummary = $null
    )
    $recentTasks = New-Object System.Collections.Generic.List[object]
    $latestByAction = [ordered]@{}

    if (Test-LocalControlDirMode) {
        $ctrlDir = Get-LocalControlDir
        $resDir = Join-Path $ctrlDir 'results'
        $records = New-Object System.Collections.Generic.List[object]
        foreach ($f in @(Get-ChildItem -LiteralPath $resDir -Filter '*.json' -Force -ErrorAction SilentlyContinue)) {
            if ($f.Name.StartsWith('.')) { continue }
            if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or $f.PSIsContainer) { continue }
            if ($f.Length -gt ($MaxOutputBytes + 65536)) { continue }
            try {
                $doc = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom) | ConvertFrom-Json
                $rid = Get-SafePropValue $doc 'requestId' ''
                if ([string]::IsNullOrWhiteSpace([string]$rid)) { continue }
                $sortTs = [string](Get-SafePropValue $doc 'completedAtUtc' '')
                if (-not $sortTs) { $sortTs = [string](Get-SafePropValue $doc 'startedAtUtc' '') }
                if (-not $sortTs) { $sortTs = [string](Get-SafePropValue $doc 'requestedAtUtc' '') }
                $records.Add([pscustomobject]@{
                    SortTs = $sortTs
                    Ticks  = $f.LastWriteTimeUtc.Ticks
                    File   = $f.FullName
                    ReqId  = [string]$rid
                    Doc    = $doc
                })
            } catch {}
        }
        $sorted = @($records | Sort-Object -Property @{ Expression = 'SortTs'; Descending = $true }, @{ Expression = 'Ticks'; Descending = $true })
        if ($sorted.Count -gt $MaxRetainedResults) {
            for ($idx = $MaxRetainedResults; $idx -lt $sorted.Count; $idx++) {
                if ($ActiveRequestId -and $sorted[$idx].ReqId -ceq [string]$ActiveRequestId) { continue }
                Remove-Item -LiteralPath $sorted[$idx].File -Force -ErrorAction SilentlyContinue
            }
            $sorted = @($sorted[0..($MaxRetainedResults - 1)])
        }
        $count = 0
        foreach ($rec in $sorted) {
            $summaryObj = ConvertTo-TaskSummaryView $rec.Doc
            if ($count -lt $MaxRecentTasks) {
                $recentTasks.Add($summaryObj)
                $count++
            }
            $actName = [string](Get-SafePropValue $rec.Doc 'action' '')
            if (-not [string]::IsNullOrWhiteSpace($actName) -and (-not $latestByAction.Contains($actName))) {
                $latestByAction[$actName] = $summaryObj
            }
        }
    } else {
        $prevRaw = Read-BridgeStatusRaw
        $prevDoc = $null
        if (-not [string]::IsNullOrWhiteSpace($prevRaw)) {
            try { $prevDoc = $prevRaw | ConvertFrom-Json } catch { $prevDoc = $null }
        }
        $seenIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        if ($null -ne $UpdatedTaskSummary) {
            $uId = [string](Get-SafePropValue $UpdatedTaskSummary 'requestId' '')
            if ($uId) { [void]$seenIds.Add($uId) }
            $recentTasks.Add($UpdatedTaskSummary)
            $uAct = [string](Get-SafePropValue $UpdatedTaskSummary 'action' '')
            if ($uAct) { $latestByAction[$uAct] = $UpdatedTaskSummary }
        }
        if ($null -ne $prevDoc) {
            $prevRecent = Get-SafePropValue $prevDoc 'recentTasks' @()
            foreach ($item in @($prevRecent)) {
                if ($null -eq $item) { continue }
                $iid = [string](Get-SafePropValue $item 'requestId' '')
                if ($iid -and $seenIds.Contains($iid)) { continue }
                if ($iid) { [void]$seenIds.Add($iid) }
                if ($recentTasks.Count -lt $MaxRecentTasks) {
                    $recentTasks.Add((ConvertTo-TaskSummaryView $item))
                }
            }
            $prevLatest = Get-SafePropValue $prevDoc 'latestByAction' $null
            if ($null -ne $prevLatest) {
                foreach ($prop in @($prevLatest.PSObject.Properties)) {
                    $an = [string]$prop.Name
                    if ($an -and (-not $latestByAction.Contains($an)) -and ($null -ne $prop.Value)) {
                        $latestByAction[$an] = ConvertTo-TaskSummaryView $prop.Value
                    }
                }
            }
        }
    }

    $statusDoc = [ordered]@{
        schemaVersion    = 1
        agentActive      = $AgentActive
        hostOs           = 'windows'
        hostArch         = (Get-HostArch)
        oscarVersion     = (Get-OscarVersion)
        lastHeartbeatUtc = (Get-NowUtcIso)
        busy             = $Busy
        activeRequestId  = $ActiveRequestId
        activeAction     = $ActiveAction
        supportedActions = @($SupportedActions)
        recentTasks      = @($recentTasks.ToArray())
        latestByAction   = $latestByAction
    }
    $json = ($statusDoc | ConvertTo-Json -Depth 8) + "`n"

    if (Test-LocalControlDirMode) {
        Write-AtomicLocalUtf8File (Get-LocalControlDir) 'status.json' $json
        return
    }
    $b64 = [Convert]::ToBase64String($Utf8NoBom.GetBytes($json))
    $writeSh = 'set -eu; B=/var/lib/oscar/.moduledata/host-admin-control; mkdir -p $B; chmod 0755 $B; T=$(mktemp $B/.status-tmp.XXXXXX); tr -d ''\r\n'' | base64 -d > $T; chmod 0644 $T; mv -f $T $B/status.json'
    [void](Invoke-HostAdminControlSh -ShCmd $writeSh -StdinBase64 $b64)
}

function Pop-ControlRequest {
    if (Test-LocalControlDirMode) {
        $ctrlDir = Get-LocalControlDir
        $reqPath = Join-Path $ctrlDir 'request.json'
        $item = Get-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
        if (-not $item) { return @{ State = 'NONE'; Raw = '' } }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or $item.PSIsContainer) {
            Remove-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
            return @{ State = 'UNSAFE'; Raw = '' }
        }
        $claimedPath = Join-Path $ctrlDir ('.claimed-' + [Guid]::NewGuid().ToString('N'))
        try {
            Move-Item -LiteralPath $reqPath -Destination $claimedPath -Force -ErrorAction Stop
        } catch {
            return @{ State = 'NONE'; Raw = '' }
        }
        try {
            $claimedItem = Get-Item -LiteralPath $claimedPath -Force -ErrorAction Stop
            if (($claimedItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or
                $claimedItem.PSIsContainer -or $claimedItem.Length -gt $MaxRequestBytes) {
                return @{ State = 'UNSAFE'; Raw = '' }
            }
            $raw = [System.IO.File]::ReadAllText($claimedPath, $Utf8NoBom)
            return @{ State = 'OK'; Raw = $raw }
        } finally {
            Remove-Item -LiteralPath $claimedPath -Force -ErrorAction SilentlyContinue
        }
    }

    $popSh = 'set -eu; B=/var/lib/oscar/.moduledata/host-admin-control; Q=$B/request.json; if [ ! -e $Q ] && [ ! -L $Q ]; then exit 2; fi; C=$(mktemp -u $B/.claimed.XXXXXX); mv -f $Q $C 2>/dev/null || exit 2; trap ''rm -f -- $C'' EXIT; if [ -L $C ] || [ ! -f $C ]; then exit 3; fi; SZ=$(wc -c < $C | tr -d ''[:space:]''); if [ $SZ -gt 65536 ]; then exit 3; fi; cat $C'
    $res = Invoke-HostAdminControlSh -ShCmd $popSh
    if ($res.ExitCode -eq 2) { return @{ State = 'NONE'; Raw = '' } }
    if ($res.ExitCode -ne 0) { return @{ State = 'UNSAFE'; Raw = '' } }
    return @{ State = 'OK'; Raw = $res.Output }
}

function Remove-ControlSecretKey([string]$RequestId) {
    if ([string]::IsNullOrWhiteSpace($RequestId) -or ($RequestId -cnotmatch $RequestIdRegex) -or $RequestId.Contains('..')) {
        return
    }
    $leaf = "$RequestId.key"
    if (Test-LocalControlDirMode) {
        $secPath = Join-Path (Join-Path (Get-LocalControlDir) 'secrets') $leaf
        Remove-LocalSecretFileSecure $secPath
        return
    }
    $delSh = "rm -f -- /var/lib/oscar/.moduledata/host-admin-control/secrets/$leaf"
    [void](Invoke-HostAdminControlSh -ShCmd $delSh)
}

function Read-AndConsumeSecretKey([string]$RequestId) {
    Assert-LeafNameSafe "$RequestId.key"
    $leaf = "$RequestId.key"
    $rawText = ''
    if (Test-LocalControlDirMode) {
        $secPath = Join-Path (Join-Path (Get-LocalControlDir) 'secrets') $leaf
        $item = Get-Item -LiteralPath $secPath -Force -ErrorAction SilentlyContinue
        if (-not $item) { return @{ Key = $null; Error = 'Missing ephemeral pre-auth key file.' } }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or
            $item.PSIsContainer -or $item.Length -gt $MaxSecretKeyBytes) {
            Remove-LocalSecretFileSecure $secPath
            return @{ Key = $null; Error = 'Rejected unsafe, symlinked, or oversized ephemeral pre-auth key file.' }
        }
        try {
            $rawText = [System.IO.File]::ReadAllText($secPath, $Utf8NoBom)
        } finally {
            Remove-LocalSecretFileSecure $secPath
        }
    } else {
        $readKeySh = 'set -eu; P=/var/lib/oscar/.moduledata/host-admin-control/secrets/' + $leaf + '; if [ ! -e $P ] && [ ! -L $P ]; then exit 2; fi; trap ''rm -f -- $P'' EXIT; if [ -L $P ] || [ ! -f $P ]; then exit 3; fi; SZ=$(wc -c < $P | tr -d ''[:space:]''); if [ $SZ -gt 4096 ]; then exit 3; fi; cat $P'
        $res = Invoke-HostAdminControlSh -ShCmd $readKeySh
        if ($res.ExitCode -eq 2) { return @{ Key = $null; Error = 'Missing ephemeral pre-auth key file.' } }
        if ($res.ExitCode -ne 0) { return @{ Key = $null; Error = 'Rejected unsafe, symlinked, or oversized ephemeral pre-auth key file.' } }
        $rawText = $res.Output
    }
    $cleanKey = ($rawText -replace '[\r\n\s]', '')
    if ([string]::IsNullOrWhiteSpace($cleanKey)) {
        return @{ Key = $null; Error = 'Ephemeral pre-auth key file is empty.' }
    }
    if ($cleanKey -match '[\x00-\x1F\x7F]') {
        return @{ Key = $null; Error = 'Ephemeral pre-auth key contains control characters.' }
    }
    return @{ Key = $cleanKey; Error = $null }
}

function Get-ActionTimeoutSeconds([string]$ActionName, [int]$WaitForIdleSeconds = 0) {
    $override = $env:OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC
    if (-not [string]::IsNullOrWhiteSpace($override) -and ($override -cmatch '^[1-9][0-9]*$')) {
        $parsed = 0
        if ([int]::TryParse($override, [ref]$parsed) -and $parsed -gt 0) {
            return $parsed
        }
    }
    if ($ActionName -ceq 'wsl-vhdx-compact') {
        $waitSec = [Math]::Max(0, [Math]::Min(3600, $WaitForIdleSeconds))
        return [Math]::Min(5400, 1800 + $waitSec)
    }
    if ($ActionName -ceq 'archive-verify') { return 1800 }
    return 300
}

function Get-HeartbeatIntervalSeconds {
    $override = $env:OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC
    if (-not [string]::IsNullOrWhiteSpace($override) -and ($override -cmatch '^[1-9][0-9]*$')) {
        $parsed = 0
        if ([int]::TryParse($override, [ref]$parsed) -and $parsed -gt 0 -and $parsed -le 60) {
            return $parsed
        }
    }
    return 10
}

function ConvertTo-Win32ArgString([string[]]$ArgList) {
    $quoted = New-Object System.Collections.Generic.List[string]
    foreach ($arg in @($ArgList)) {
        if ($null -eq $arg -or $arg.Length -eq 0) {
            $quoted.Add('""')
            continue
        }
        if ($arg -notmatch '[\s"]') {
            $quoted.Add($arg)
            continue
        }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('"')
        $backslashes = 0
        for ($i = 0; $i -lt $arg.Length; $i++) {
            $ch = $arg[$i]
            if ($ch -eq '\') {
                $backslashes++
            } elseif ($ch -eq '"') {
                if ($backslashes -gt 0) { [void]$sb.Append([char]'\', $backslashes * 2) }
                [void]$sb.Append('\"')
                $backslashes = 0
            } else {
                if ($backslashes -gt 0) { [void]$sb.Append([char]'\', $backslashes) }
                [void]$sb.Append($ch)
                $backslashes = 0
            }
        }
        if ($backslashes -gt 0) { [void]$sb.Append([char]'\', $backslashes * 2) }
        [void]$sb.Append('"')
        $quoted.Add($sb.ToString())
    }
    return ($quoted.ToArray() -join ' ')
}

function Stop-ProcessTreeSafe([System.Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return }
    $childPid = 0
    try { $childPid = $Process.Id } catch { return }
    $taskkillExe = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    if (Test-Path -LiteralPath $taskkillExe -PathType Leaf) {
        $tkProc = $null
        try {
            $tkPsi = New-Object System.Diagnostics.ProcessStartInfo
            $tkPsi.FileName = $taskkillExe
            $tkPsi.Arguments = "/T /F /PID $childPid"
            $tkPsi.UseShellExecute = $false
            $tkPsi.CreateNoWindow = $true
            $tkPsi.RedirectStandardOutput = $true
            $tkPsi.RedirectStandardError = $true
            $tkProc = [System.Diagnostics.Process]::Start($tkPsi)
            if ($null -ne $tkProc) {
                [void]$tkProc.StandardOutput.ReadToEndAsync()
                [void]$tkProc.StandardError.ReadToEndAsync()
                [void]$tkProc.WaitForExit(5000)
            }
        } catch {} finally {
            if ($null -ne $tkProc) { try { $tkProc.Dispose() } catch {} }
        }
    }
    try {
        if (-not $Process.HasExited) { $Process.Kill() }
    } catch {}
    try { [void]$Process.WaitForExit(2000) } catch {}
}

function Invoke-HostManagedProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = $ScriptRoot,
        [int]$TimeoutSeconds = 300,
        [scriptblock]$OnHeartbeat = $null,
        [int]$HeartbeatIntervalSeconds = 10,
        [string]$DisplayName = ''
    )
    Initialize-HostAdminNativeMethods
    $effectiveTimeout = if ($TimeoutSeconds -gt 0) { $TimeoutSeconds } else { 300 }
    $effectiveHbInterval = if ($HeartbeatIntervalSeconds -gt 0) { $HeartbeatIntervalSeconds } else { 10 }
    $timeoutMs = ([long]$effectiveTimeout) * ([long]1000)
    $hbIntervalMs = ([long]$effectiveHbInterval) * ([long]1000)
    $label = if (-not [string]::IsNullOrWhiteSpace($DisplayName)) { $DisplayName } else { $FilePath }

    $proc = $null
    $capture = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FilePath
        $psi.Arguments = (ConvertTo-Win32ArgString $Arguments)
        if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory) -and (Test-Path -LiteralPath $WorkingDirectory -PathType Container)) {
            $psi.WorkingDirectory = $WorkingDirectory
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $capture = New-Object OscarHostAdminProcessCapture(262144)
        [void]$proc.Start()
        try { $proc.StandardInput.Close() } catch {}
        $capture.Attach($proc)

        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $lastHeartbeatMs = [long]0
        $didTimeout = $false
        while (-not $proc.WaitForExit(1000)) {
            $elapsedMs = $stopwatch.ElapsedMilliseconds
            if ($elapsedMs -ge $timeoutMs) {
                $didTimeout = $true
                break
            }
            if ($null -ne $OnHeartbeat -and ($elapsedMs - $lastHeartbeatMs) -ge $hbIntervalMs) {
                $lastHeartbeatMs = $elapsedMs
                try { & $OnHeartbeat } catch {}
            }
        }

        if ($didTimeout) {
            Stop-ProcessTreeSafe $proc
            try { $proc.CancelOutputRead() } catch {}
            try { $proc.CancelErrorRead() } catch {}
            $capture.WaitForDrain(1000)
            $partialOut = $capture.GetOutput()
            $timeoutMsg = "ERROR: Host command '$label' timed out after ${effectiveTimeout}s and was terminated."
            $combinedOut = if ([string]::IsNullOrEmpty($partialOut)) { $timeoutMsg } else { "$partialOut`n$timeoutMsg" }
            return @{ ExitCode = 124; Output = $combinedOut; TimedOut = $true }
        }

        $capture.WaitForDrain(5000)
        return @{ ExitCode = [int]$proc.ExitCode; Output = $capture.GetOutput(); TimedOut = $false }
    } catch {
        if ($null -ne $proc) {
            try {
                if (-not $proc.HasExited) { Stop-ProcessTreeSafe $proc }
            } catch {}
        }
        return @{ ExitCode = 1; Output = "ERROR: $($_.Exception.Message)"; TimedOut = $false }
    } finally {
        if ($null -ne $capture) { try { $capture.Dispose() } catch {} }
        if ($null -ne $proc) { try { $proc.Dispose() } catch {} }
    }
}

function Invoke-HostPowerShellScript {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptName,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 300,
        [scriptblock]$OnHeartbeat = $null,
        [int]$HeartbeatIntervalSeconds = 10
    )
    $targetPath = Join-Path $ScriptRoot $ScriptName
    $item = Get-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        return @{ ExitCode = 1; Output = "ERROR: Host script missing or unsafe symlink: $ScriptName"; TimedOut = $false }
    }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $cliArgs = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $targetPath) + @($Arguments)
    return (Invoke-HostManagedProcess -FilePath $psExe -Arguments $cliArgs -WorkingDirectory $ScriptRoot -TimeoutSeconds $TimeoutSeconds -OnHeartbeat $OnHeartbeat -HeartbeatIntervalSeconds $HeartbeatIntervalSeconds -DisplayName $ScriptName)
}

function Invoke-WindowsDiscoverDevices([string]$InterfaceName = '') {
    $devices = New-Object System.Collections.Generic.List[object]
    $lines = New-Object System.Collections.Generic.List[string]
    try {
        $ifaces = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
            $_.IPAddress -ne '127.0.0.1' -and
            $_.IPAddress -notlike '169.254.*' -and
            $_.InterfaceAlias -notmatch '^(Loopback|vEthernet|Docker|WSL|Default Switch)'
        })
        if (-not [string]::IsNullOrWhiteSpace($InterfaceName)) {
            $ifaces = @($ifaces | Where-Object { $_.InterfaceAlias -eq $InterfaceName })
        }
        $ifIndexes = @($ifaces | ForEach-Object { $_.InterfaceIndex } | Select-Object -Unique)
        $lines.Add('OSCAR Read-Only Sensor LAN Discovery (Windows)')
        $lines.Add('==============================================')
        if ($ifIndexes.Count -eq 0) {
            $lines.Add('No matching active IPv4 network interfaces found.')
            return @{ ExitCode = 0; Output = ($lines -join "`n"); Devices = @() }
        }
        $neighbors = @(Get-NetNeighbor -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
            ($_.InterfaceIndex -in $ifIndexes) -and
            ($_.State -in @('Reachable', 'Stale', 'Delay', 'Probe')) -and
            ($_.IPAddress -notlike '224.*') -and
            ($_.IPAddress -notlike '239.*') -and
            ($_.IPAddress -ne '255.255.255.255')
        } | Select-Object -First 64)
        $probePorts = @(554, 1601, 80, 443)
        foreach ($nb in $neighbors) {
            $openPorts = New-Object System.Collections.Generic.List[int]
            foreach ($p in $probePorts) {
                $client = $null
                try {
                    $client = New-Object System.Net.Sockets.TcpClient
                    $ar = $client.BeginConnect($nb.IPAddress, $p, $null, $null)
                    if ($ar.AsyncWaitHandle.WaitOne(250, $false) -and $client.Connected) {
                        $client.EndConnect($ar)
                        $openPorts.Add($p)
                    }
                } catch {} finally {
                    if ($null -ne $client) { try { $client.Close() } catch {} }
                }
            }
            $classification = 'Active Network Device'
            if ($openPorts.Contains(1601)) { $classification = 'Rapiscan / Aspect RPM Controller' }
            elseif ($openPorts.Contains(554)) { $classification = 'RTSP IP Camera' }
            elseif ($openPorts.Contains(80) -or $openPorts.Contains(443)) { $classification = 'Web-Managed Device / Camera / Switch' }
            $dev = [ordered]@{
                ip             = [string]$nb.IPAddress
                mac            = [string]$nb.LinkLayerAddress
                interfaceAlias = [string]$nb.InterfaceAlias
                openPorts      = @($openPorts.ToArray())
                classification = $classification
            }
            $devices.Add($dev)
            $portStr = if ($openPorts.Count -gt 0) { ($openPorts.ToArray() -join ',') } else { 'none' }
            $lines.Add(("{0,-16} {1,-18} ports=[{2}] {3}" -f $dev.ip, $dev.mac, $portStr, $classification))
        }
        $lines.Add("Discovered $($devices.Count) neighbor device(s).")
        return @{ ExitCode = 0; Output = ($lines -join "`n"); Devices = @($devices.ToArray()) }
    } catch {
        return @{ ExitCode = 1; Output = "ERROR: Windows device discovery failed: $($_.Exception.Message)"; Devices = @() }
    }
}

function Test-ValidateActionParams([string]$ActionName, $ParamsObj, [string]$RequestedBy) {
    if ($null -eq $ParamsObj) { $ParamsObj = [pscustomobject]@{} }
    if (($ParamsObj -is [string]) -or ($ParamsObj -is [Array]) -or ($ParamsObj -is [ValueType])) {
        return @{ Error = "Request 'params' must be a JSON object." }
    }

    switch ($ActionName) {
        'ups-status' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-ups.ps1'; Args = @('status') }); Meta = [ordered]@{} }
        }
        'ups-configure' {
            $err = Test-AllowedKeys $ParamsObj @('driver', 'minBatteryPct', 'minRuntimeSeconds', 'autoShutdown', 'poweroffHost', 'powerOffHost', 'upsName')
            if ($err) { return @{ Error = $err } }
            $driver = Get-SafePropValue $ParamsObj 'driver' $null
            if (-not ($driver -is [string]) -or ($driver -cnotin $UpsDrivers)) {
                return @{ Error = 'driver must be one of: auto, nut, apcupsd, sysfs, win32.' }
            }
            $minPct = Get-SafePropValue $ParamsObj 'minBatteryPct' $null
            if (-not (Test-ExactInt $minPct) -or [int]$minPct -lt 10 -or [int]$minPct -gt 80) {
                return @{ Error = 'minBatteryPct must be an integer between 10 and 80.' }
            }
            $minRt = Get-SafePropValue $ParamsObj 'minRuntimeSeconds' $null
            if (-not (Test-ExactInt $minRt) -or [int]$minRt -lt 60 -or [int]$minRt -gt 3600) {
                return @{ Error = 'minRuntimeSeconds must be an integer between 60 and 3600.' }
            }
            $autoSd = Get-SafePropValue $ParamsObj 'autoShutdown' $null
            if (-not ($autoSd -is [bool])) {
                return @{ Error = 'autoShutdown must be a boolean.' }
            }
            $hasLower = Test-HasProp $ParamsObj 'poweroffHost'
            $hasCamel = Test-HasProp $ParamsObj 'powerOffHost'
            if ($hasLower -and $hasCamel -and ((Get-SafePropValue $ParamsObj 'poweroffHost') -ne (Get-SafePropValue $ParamsObj 'powerOffHost'))) {
                return @{ Error = 'Conflicting poweroffHost and powerOffHost values.' }
            }
            $poweroff = if ($hasLower) { Get-SafePropValue $ParamsObj 'poweroffHost' } else { Get-SafePropValue $ParamsObj 'powerOffHost' $null }
            if (-not ($poweroff -is [bool])) {
                return @{ Error = 'poweroffHost must be a boolean.' }
            }
            if ($poweroff) {
                return @{ Error = 'Enabling physical host power-off (poweroffHost=true) is restricted to the host CLI (.\oscar.bat ups configure -PowerOffHost true).' }
            }
            $upsName = Get-SafePropValue $ParamsObj 'upsName' $null
            $upsNameStr = ''
            if ($null -ne $upsName -and ([string]$upsName).Length -gt 0) {
                if (-not ($upsName -is [string]) -or $upsName.StartsWith('-') -or ($upsName -cnotmatch $UpsNameRegex)) {
                    return @{ Error = "upsName must match ^[A-Za-z0-9._:@/-]{1,64}$ and not start with '-'." }
                }
                $isLocalTarget = $true
                $checkHost = ''
                if ($driver -ceq 'apcupsd') {
                    $checkHost = $upsName
                } elseif ($driver -ceq 'nut' -or $driver -ceq 'auto') {
                    if ($upsName.Contains('@')) {
                        $checkHost = $upsName.Substring($upsName.IndexOf('@') + 1)
                    } elseif ($upsName.Contains(':')) {
                        $checkHost = $upsName
                    }
                } elseif ($upsName.Contains('@') -or $upsName.Contains(':')) {
                    $isLocalTarget = $false
                }
                if ($isLocalTarget -and -not [string]::IsNullOrWhiteSpace($checkHost)) {
                    $h = $checkHost.Trim().ToLowerInvariant()
                    if ($h.StartsWith('[') -and $h.Contains(']')) {
                        $h = $h.Substring(1, $h.IndexOf(']') - 1)
                    } elseif (($h.Split(':').Length - 1) -eq 1) {
                        $h = $h.Split(':')[0]
                    }
                    if ($h -cnotin @('localhost', '127.0.0.1', '::1')) {
                        $isLocalTarget = $false
                    }
                }
                if (-not $isLocalTarget) {
                    return @{ Error = 'Remote network UPS targets must be configured on the host CLI; the browser bridge accepts local or loopback targets only.' }
                }
                $upsNameStr = $upsName
            }
            $argsList = New-Object System.Collections.Generic.List[string]
            foreach ($tok in @(
                'configure',
                '-Driver', $driver,
                '-MinBatteryPct', ([string][int]$minPct),
                '-MinRuntimeSeconds', ([string][int]$minRt),
                '-AutoShutdown', $(if ($autoSd) { 'true' } else { 'false' }),
                '-PowerOffHost', $(if ($poweroff) { 'true' } else { 'false' })
            )) { $argsList.Add($tok) }
            if ($upsNameStr) {
                $argsList.Add('-Target')
                $argsList.Add($upsNameStr)
            }
            return @{
                Steps = @(@{ Kind = 'script'; Script = 'oscar-ups.ps1'; Args = @($argsList.ToArray()) })
                Meta  = [ordered]@{
                    driver            = $driver
                    minBatteryPct     = [int]$minPct
                    minRuntimeSeconds = [int]$minRt
                    autoShutdown      = [bool]$autoSd
                    poweroffHost      = [bool]$poweroff
                    upsName           = $(if ($upsNameStr) { $upsNameStr } else { $null })
                }
            }
        }
        'ups-disable' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-ups.ps1'; Args = @('configure', '-Disable') }); Meta = [ordered]@{} }
        }
        'ups-dry-run' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-ups.ps1'; Args = @('shutdown', '-DryRun') }); Meta = [ordered]@{} }
        }
        'tls-refresh' {
            $err = Test-AllowedKeys $ParamsObj @('sanList')
            if ($err) { return @{ Error = $err } }
            $sanRaw = Get-SafePropValue $ParamsObj 'sanList' $null
            $validSans = New-Object System.Collections.Generic.List[string]
            if ($null -ne $sanRaw) {
                if (($sanRaw -is [string]) -or -not ($sanRaw -is [System.Collections.IEnumerable])) {
                    return @{ Error = 'sanList must be an array of DNS/IP strings.' }
                }
                $sanArr = @($sanRaw)
                if ($sanArr.Count -gt 16) {
                    return @{ Error = 'sanList must contain at most 16 entries.' }
                }
                foreach ($s in $sanArr) {
                    if (-not ($s -is [string]) -or $s.StartsWith('-') -or $s.Contains('..') -or ($s -cnotmatch $SanRegex)) {
                        return @{ Error = "Each sanList entry must match ^[A-Za-z0-9._:-]{1,253}$ and not start with '-'." }
                    }
                    $validSans.Add($s)
                }
            }
            $argsList = New-Object System.Collections.Generic.List[string]
            $argsList.Add('-Command')
            $argsList.Add('refresh-tls')
            if ($validSans.Count -gt 0) {
                $argsList.Add('-TlsSan')
                $argsList.Add(($validSans.ToArray() -join ','))
            }
            return @{
                Steps = @(@{ Kind = 'script'; Script = 'oscar-setup.ps1'; Args = @($argsList.ToArray()) })
                Meta  = [ordered]@{ sanList = @($validSans.ToArray()) }
            }
        }
        'archive-status' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-setup.ps1'; Args = @('-Command', 'archive', '-StorageAction', 'status') }); Meta = [ordered]@{} }
        }
        'archive-verify' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-setup.ps1'; Args = @('-Command', 'archive', '-StorageAction', 'verify') }); Meta = [ordered]@{} }
        }
        'archive-hold-list' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-setup.ps1'; Args = @('-Command', 'archive', '-StorageAction', 'hold', '-HoldAction', 'list') }); Meta = [ordered]@{} }
        }
        'archive-hold-create' {
            $err = Test-AllowedKeys $ParamsObj @('storeKey', 'idScope', 'generation', 'reason')
            if ($err) { return @{ Error = $err } }
            $storeKey = Get-SafePropValue $ParamsObj 'storeKey' $null
            if (-not ($storeKey -is [string]) -or $storeKey.StartsWith('-') -or ($storeKey -cnotmatch $StoreKeyRegex)) {
                return @{ Error = "storeKey must match ^[A-Za-z0-9._:-]{1,128}$ and not start with '-'." }
            }
            $idScope = Get-SafePropValue $ParamsObj 'idScope' $null
            if (-not (Test-ExactInt $idScope) -or [long]$idScope -lt 0 -or [long]$idScope -gt 2147483647) {
                return @{ Error = 'idScope must be a non-negative 32-bit integer.' }
            }
            $generation = Get-SafePropValue $ParamsObj 'generation' $null
            if (-not ($generation -is [string]) -or ($generation -cnotmatch $UuidRegex)) {
                return @{ Error = 'generation must be a valid UUID.' }
            }
            $reason = Get-SafePropValue $ParamsObj 'reason' $null
            if (-not ($reason -is [string]) -or $reason.Length -lt 1 -or $reason.Length -gt 200 -or
                [string]::IsNullOrWhiteSpace($reason) -or $reason.StartsWith('-') -or
                ($reason -match '[\x00-\x1F\x7F-\x9F`$;&|<>\\''"!\*?\{\}\[\]~]')) {
                return @{ Error = 'reason must be 1..200 printable characters without control characters or shell metacharacters.' }
            }
            $argsList = New-Object System.Collections.Generic.List[string]
            foreach ($tok in @(
                '-Command', 'archive', '-StorageAction', 'hold', '-HoldAction', 'create',
                '-StoreKey', $storeKey, '-IdScope', ([string][int]$idScope),
                '-Generation', $generation, '-Reason', $reason
            )) { $argsList.Add($tok) }
            if ($RequestedBy -and ($RequestedBy -cmatch $AuditUserRegex)) {
                $argsList.Add('-CreatedBy')
                $argsList.Add($RequestedBy)
            }
            return @{
                Steps = @(@{ Kind = 'script'; Script = 'oscar-setup.ps1'; Args = @($argsList.ToArray()) })
                Meta  = [ordered]@{ storeKey = $storeKey; idScope = [int]$idScope; generation = $generation }
            }
        }
        'archive-hold-release' {
            $err = Test-AllowedKeys $ParamsObj @('holdId')
            if ($err) { return @{ Error = $err } }
            $holdId = Get-SafePropValue $ParamsObj 'holdId' $null
            if (-not ($holdId -is [string]) -or ($holdId -cnotmatch $UuidRegex)) {
                return @{ Error = 'holdId must be a valid UUID.' }
            }
            $argsList = New-Object System.Collections.Generic.List[string]
            foreach ($tok in @('-Command', 'archive', '-StorageAction', 'hold', '-HoldAction', 'release', '-HoldId', $holdId)) {
                $argsList.Add($tok)
            }
            if ($RequestedBy -and ($RequestedBy -cmatch $AuditUserRegex)) {
                $argsList.Add('-ReleasedBy')
                $argsList.Add($RequestedBy)
            }
            return @{
                Steps = @(@{ Kind = 'script'; Script = 'oscar-setup.ps1'; Args = @($argsList.ToArray()) })
                Meta  = [ordered]@{ holdId = $holdId }
            }
        }
        'host-check' {
            $err = Test-AllowedKeys $ParamsObj @('allowDhcp')
            if ($err) { return @{ Error = $err } }
            $allowDhcp = Get-SafePropValue $ParamsObj 'allowDhcp' $false
            if (-not ($allowDhcp -is [bool])) {
                return @{ Error = 'allowDhcp must be a boolean.' }
            }
            $argsList = @('-Command', 'host-check')
            if ($allowDhcp) { $argsList += '-AllowDhcpAddress' }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-setup.ps1'; Args = $argsList }); Meta = [ordered]@{} }
        }
        'host-health-refresh' {
            $err = Test-AllowedKeys $ParamsObj @('ensureInstalled')
            if ($err) { return @{ Error = $err } }
            $ensureInstalled = Get-SafePropValue $ParamsObj 'ensureInstalled' $false
            if (-not ($ensureInstalled -is [bool])) {
                return @{ Error = 'ensureInstalled must be a boolean.' }
            }
            $steps = New-Object System.Collections.Generic.List[object]
            if ($ensureInstalled) {
                $steps.Add(@{ Kind = 'script'; Script = 'oscar-host-health.ps1'; Args = @('install', '-Quiet') })
            }
            $steps.Add(@{ Kind = 'script'; Script = 'oscar-host-health.ps1'; Args = @('snapshot') })
            $steps.Add(@{ Kind = 'script'; Script = 'oscar-host-health.ps1'; Args = @('status') })
            return @{ Steps = @($steps.ToArray()); Meta = [ordered]@{ ensureInstalled = [bool]$ensureInstalled } }
        }
        'container-logs' {
            $err = Test-AllowedKeys $ParamsObj @('service', 'tail')
            if ($err) { return @{ Error = $err } }
            $service = Get-SafePropValue $ParamsObj 'service' $null
            if (-not ($service -is [string]) -or ($service -cnotin $LogServices)) {
                return @{ Error = 'service must be one of: oscar, postgres, gateway.' }
            }
            $tail = Get-SafePropValue $ParamsObj 'tail' 100
            if (-not (Test-ExactInt $tail) -or [int]$tail -lt 1 -or [int]$tail -gt 200) {
                return @{ Error = 'tail must be an integer between 1 and 200.' }
            }
            return @{
                Steps = @(@{ Kind = 'compose-logs'; Service = $service; Tail = [int]$tail })
                Meta  = [ordered]@{ service = $service; tail = [int]$tail }
            }
        }
        'discover-devices' {
            $err = Test-AllowedKeys $ParamsObj @('interfaceName')
            if ($err) { return @{ Error = $err } }
            $iface = Get-SafePropValue $ParamsObj 'interfaceName' $null
            $ifaceStr = ''
            $meta = [ordered]@{}
            if ($null -ne $iface -and ([string]$iface).Length -gt 0) {
                if (-not ($iface -is [string]) -or $iface.StartsWith('-') -or ($iface -cnotmatch $IfaceRegex)) {
                    return @{ Error = "interfaceName must match ^[A-Za-z0-9._:-]{1,32}$ and not start with '-'." }
                }
                $ifaceStr = $iface
                $meta['interfaceName'] = $ifaceStr
            }
            return @{ Steps = @(@{ Kind = 'discover-devices'; InterfaceName = $ifaceStr }); Meta = $meta }
        }
        'remote-access-status' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-remote-access.ps1'; Args = @('status') }); Meta = [ordered]@{} }
        }
        'remote-access-enroll' {
            $err = Test-AllowedKeys $ParamsObj @('domain', 'service', 'loginUrl')
            if ($err) { return @{ Error = $err } }
            $domain = Get-SafePropValue $ParamsObj 'domain' $null
            if (-not ($domain -is [string]) -or ($domain -cnotmatch $DomainRegex)) {
                return @{ Error = 'domain must be a valid DNS hostname.' }
            }
            $service = Get-SafePropValue $ParamsObj 'service' $null
            if (-not ($service -is [string]) -or ($service -cnotmatch $ServiceSlugRegex)) {
                return @{ Error = 'service must be a lowercase DNS slug (1..63 chars).' }
            }
            $loginUrl = Get-SafePropValue $ParamsObj 'loginUrl' $null
            $loginUrlStr = ''
            if ($null -ne $loginUrl -and ([string]$loginUrl).Length -gt 0) {
                if (-not ($loginUrl -is [string]) -or ($loginUrl -cnotmatch $LoginUrlRegex)) {
                    return @{ Error = 'loginUrl must be a valid https:// URL.' }
                }
                $loginUrlStr = $loginUrl
            }
            $effLogin = if ($loginUrlStr) { $loginUrlStr } else { "https://vpn.$domain" }
            return @{
                Steps = @(@{ Kind = 'remote-access-enroll'; Domain = $domain; Service = $service; LoginUrl = $loginUrlStr })
                Meta  = [ordered]@{ domain = $domain; service = $service; loginUrl = $effLogin }
            }
        }
        'rpm-proxy-status' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-rpm-proxy.ps1'; Args = @('status') }); Meta = [ordered]@{} }
        }
        'rpm-proxy-restart' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-rpm-proxy.ps1'; Args = @('restart') }); Meta = [ordered]@{} }
        }
        'rpm-proxy-stop' {
            $err = Test-AllowedKeys $ParamsObj @()
            if ($err) { return @{ Error = $err } }
            return @{ Steps = @(@{ Kind = 'script'; Script = 'oscar-rpm-proxy.ps1'; Args = @('stop') }); Meta = [ordered]@{} }
        }
        'wsl-vhdx-compact' {
            $err = Test-AllowedKeys $ParamsObj @('confirm', 'waitForIdleSeconds')
            if ($err) { return @{ Error = $err } }
            $confirmVal = Get-SafePropValue $ParamsObj 'confirm' $null
            if (-not ($confirmVal -is [string]) -or ($confirmVal -cne 'COMPACT')) {
                return @{ Error = "confirm must equal 'COMPACT' to authorize WSL 2 VHDX compaction." }
            }
            $waitSec = 0
            if (Test-HasProp $ParamsObj 'waitForIdleSeconds') {
                $rawWait = $ParamsObj.waitForIdleSeconds
                if ($null -ne $rawWait) {
                    if (-not (Test-ExactInt $rawWait) -or ([int]$rawWait -lt 0) -or ([int]$rawWait -gt 3600)) {
                        return @{ Error = 'waitForIdleSeconds must be an integer between 0 and 3600.' }
                    }
                    $waitSec = [int]$rawWait
                }
            }
            return @{
                Steps = @(@{ Kind = 'wsl-vhdx-compact'; WaitForIdleSeconds = $waitSec })
                Meta  = [ordered]@{ waitForIdleSeconds = $waitSec }
            }
        }
        default {
            return @{ Error = "Unsupported action: $ActionName" }
        }
    }
}

function Parse-HostCheckLines([string]$OutputText) {
    $checks = New-Object System.Collections.Generic.List[object]
    $passCount = 0; $warnCount = 0; $failCount = 0
    foreach ($line in ($OutputText -split "`n")) {
        if ($line -cmatch '^\s*(?:\[\s*(PASS|WARN|FAIL)\s*\]|(PASS|WARN|FAIL)\s*[:|-]?)\s+(.+?)\s*$') {
            $st = if ($Matches.ContainsKey(1) -and $Matches[1]) { $Matches[1] } else { $Matches[2] }
            $msg = $Matches[3].Trim()
            $checks.Add([ordered]@{ status = $st; message = $msg })
            switch ($st) {
                'PASS' { $passCount++ }
                'WARN' { $warnCount++ }
                'FAIL' { $failCount++ }
            }
        }
    }
    return [ordered]@{
        checks    = @($checks.ToArray())
        passCount = $passCount
        warnCount = $warnCount
        failCount = $failCount
    }
}

function Get-ResultSummary([string]$ActionName, [string]$State, [int]$ExitCode, [string]$RedactedOutput, [string]$Fallback = '') {
    if (-not [string]::IsNullOrWhiteSpace($Fallback)) {
        return (Get-Utf8CappedText ($Fallback.Replace("`n", ' ').Trim()) 300)
    }
    $lines = @($RedactedOutput -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
    if ($State -ceq 'SUCCEEDED') {
        if ($lines.Count -gt 0) { return (Get-Utf8CappedText $lines[$lines.Count - 1] 300) }
        return "Action '$ActionName' completed successfully."
    }
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        if ($lines[$i].ToUpperInvariant().Contains('ERROR') -or $lines[$i].ToUpperInvariant().Contains('FAIL')) {
            return (Get-Utf8CappedText $lines[$i] 300)
        }
    }
    if ($lines.Count -gt 0) { return (Get-Utf8CappedText $lines[$lines.Count - 1] 300) }
    return "Action '$ActionName' failed with exit code $ExitCode."
}

function Publish-RejectedRequest {
    param(
        [string]$RequestId,
        [string]$ActionName,
        [string]$RequestedBy,
        [string]$RequestedAtUtc,
        [int]$ExitCode,
        [string]$Message,
        [string]$ReasonCode,
        [bool]$AgentActive = $true
    )
    $ts = Get-NowUtcIso
    $cleanMsg = Invoke-RedactOutput -Text $Message
    $doc = [ordered]@{
        schemaVersion  = 1
        requestId      = $RequestId
        action         = $ActionName
        state          = 'FAILED'
        requestedBy    = $RequestedBy
        requestedAtUtc = $RequestedAtUtc
        startedAtUtc   = $ts
        completedAtUtc = $ts
        exitCode       = $ExitCode
        summary        = (Get-Utf8CappedText $cleanMsg 300)
        data           = [ordered]@{ rejected = $true; reason = $ReasonCode }
        redactedOutput = $cleanMsg
    }
    Write-ResultDoc $RequestId $doc
    Write-StatusDoc -AgentActive $AgentActive -Busy $false -ActiveRequestId $null -ActiveAction $null -UpdatedTaskSummary (ConvertTo-TaskSummaryView $doc)
}

function Invoke-BridgeTick {
    param(
        [bool]$HeartbeatOnly = $false,
        [bool]$AgentActive = $true,
        [switch]$AllowOfflineStatusWrite
    )
    if (-not (Test-LocalControlDirMode) -and (-not $AllowOfflineStatusWrite) -and [string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId))) {
        return
    }
    $mutexName = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_HOST_ADMIN_CONTROL_DIR)) {
        'Local\OSCAR-HostAdminAgent-Test'
    } elseif (Test-Administrator) {
        'Global\OSCAR-HostAdminAgent'
    } else {
        'Local\OSCAR-HostAdminAgent'
    }
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)
    $acquired = $false
    try {
        try {
            $acquired = $mutex.WaitOne(0)
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }
        if (-not $acquired) { return }

        if (-not (Ensure-ControlStorageAndSweepSecrets)) { return }

        if ($HeartbeatOnly) {
            Write-StatusDoc -AgentActive $AgentActive -Busy $false -ActiveRequestId $null -ActiveAction $null
            return
        }

        $pop = Pop-ControlRequest
        if ($pop.State -ceq 'NONE') {
            Write-StatusDoc -AgentActive $AgentActive -Busy $false -ActiveRequestId $null -ActiveAction $null
            return
        }
        if ($pop.State -ceq 'UNSAFE') {
            $rejId = 'rejected-' + [Guid]::NewGuid().ToString()
            Publish-RejectedRequest -RequestId $rejId -ActionName 'unknown' -RequestedBy 'unknown' -RequestedAtUtc (Get-NowUtcIso) -ExitCode 126 -Message 'Security boundary violation: rejected symlinked, non-regular, or oversized request.json.' -ReasonCode 'unsafe_request_file' -AgentActive $AgentActive
            return
        }

        $req = $null
        try {
            $req = $pop.Raw | ConvertFrom-Json
        } catch {
            $rejId = 'rejected-' + [Guid]::NewGuid().ToString()
            Publish-RejectedRequest -RequestId $rejId -ActionName 'unknown' -RequestedBy 'unknown' -RequestedAtUtc (Get-NowUtcIso) -ExitCode 2 -Message 'Rejected malformed JSON host-admin request.' -ReasonCode 'malformed_json' -AgentActive $AgentActive
            return
        }
        if ($null -eq $req -or ($req -is [string]) -or ($req -is [Array]) -or ($req -is [ValueType])) {
            $rejId = 'rejected-' + [Guid]::NewGuid().ToString()
            Publish-RejectedRequest -RequestId $rejId -ActionName 'unknown' -RequestedBy 'unknown' -RequestedAtUtc (Get-NowUtcIso) -ExitCode 2 -Message 'Rejected non-object host-admin request payload.' -ReasonCode 'malformed_request' -AgentActive $AgentActive
            return
        }

        $rawReqId = Get-SafePropValue $req 'requestId' $null
        $validReqId = ($rawReqId -is [string]) -and (-not $rawReqId.Contains('..')) -and ($rawReqId -cmatch $RequestIdRegex)
        $safeReqId = if ($validReqId) { $rawReqId } else { 'rejected-' + [Guid]::NewGuid().ToString() }

        $rawAction = Get-SafePropValue $req 'action' $null
        $actionDisplay = if (($rawAction -is [string]) -and $rawAction.Length -le 128) { ($rawAction -replace '[\x00-\x1F\x7F]', '') } else { 'invalid' }

        $rawUser = Get-SafePropValue $req 'requestedBy' $null
        $requestedBy = if (($rawUser -is [string]) -and -not [string]::IsNullOrWhiteSpace($rawUser)) {
            $u = ($rawUser.Trim() -replace '[\x00-\x1F\x7F]', '')
            if ($u.Length -gt 128) { $u.Substring(0, 128) } else { $u }
        } else { 'unknown' }

        $rawReqAt = Get-SafePropValue $req 'requestedAtUtc' $null
        $requestedAt = if (($rawReqAt -is [string]) -and -not [string]::IsNullOrWhiteSpace($rawReqAt)) {
            $t = ($rawReqAt.Trim() -replace '[\x00-\x1F\x7F]', '')
            if ($t.Length -gt 64) { $t.Substring(0, 64) } else { $t }
        } else { Get-NowUtcIso }

        if (-not $validReqId) {
            Publish-RejectedRequest -RequestId $safeReqId -ActionName $actionDisplay -RequestedBy $requestedBy -RequestedAtUtc $requestedAt -ExitCode 2 -Message 'Rejected host-admin request: invalid or missing requestId.' -ReasonCode 'invalid_request_id' -AgentActive $AgentActive
            return
        }

        $schemaVer = Get-SafePropValue $req 'schemaVersion' 1
        if (-not (Test-ExactInt $schemaVer) -or [int]$schemaVer -ne 1) {
            Remove-ControlSecretKey $safeReqId
            Publish-RejectedRequest -RequestId $safeReqId -ActionName $actionDisplay -RequestedBy $requestedBy -RequestedAtUtc $requestedAt -ExitCode 2 -Message "Rejected host-admin request: unsupported schemaVersion '$schemaVer'." -ReasonCode 'unsupported_schema' -AgentActive $AgentActive
            return
        }

        if (-not ($rawAction -is [string]) -or ($rawAction -cnotin $SupportedActions)) {
            Remove-ControlSecretKey $safeReqId
            $msg = if (($rawAction -is [string]) -and ($rawAction -cin $HostCliOnlyActions)) {
                "Security boundary violation: action '$actionDisplay' is restricted to the host CLI and is strictly refused by the Detached Host-Agent Bridge."
            } else {
                "Security boundary violation: action '$actionDisplay' is not in the allowlisted host-agent action set."
            }
            Publish-RejectedRequest -RequestId $safeReqId -ActionName $actionDisplay -RequestedBy $requestedBy -RequestedAtUtc $requestedAt -ExitCode 126 -Message $msg -ReasonCode 'action_not_allowed' -AgentActive $AgentActive
            return
        }

        $validation = Test-ValidateActionParams $rawAction (Get-SafePropValue $req 'params' $null) $requestedBy
        if (Test-HasProp $validation 'Error') {
            Remove-ControlSecretKey $safeReqId
            Publish-RejectedRequest -RequestId $safeReqId -ActionName $rawAction -RequestedBy $requestedBy -RequestedAtUtc $requestedAt -ExitCode 2 -Message "Security validation failed for '$rawAction': $($validation.Error)" -ReasonCode 'invalid_params' -AgentActive $AgentActive
            return
        }

        $ephemeralSecret = $null
        if ($rawAction -ceq 'remote-access-enroll') {
            $keyRes = Read-AndConsumeSecretKey $safeReqId
            if ($keyRes.Error) {
                Publish-RejectedRequest -RequestId $safeReqId -ActionName $rawAction -RequestedBy $requestedBy -RequestedAtUtc $requestedAt -ExitCode 2 -Message "Enrollment rejected: $($keyRes.Error)" -ReasonCode 'missing_or_invalid_auth_key' -AgentActive $AgentActive
                return
            }
            $ephemeralSecret = $keyRes.Key
        } else {
            Remove-ControlSecretKey $safeReqId
        }

        $startedAt = Get-NowUtcIso
        $runningDoc = [ordered]@{
            schemaVersion  = 1
            requestId      = $safeReqId
            action         = $rawAction
            state          = 'RUNNING'
            requestedBy    = $requestedBy
            requestedAtUtc = $requestedAt
            startedAtUtc   = $startedAt
            completedAtUtc = $null
            exitCode       = $null
            summary        = "Executing $rawAction..."
            data           = [ordered]@{}
            redactedOutput = ''
        }
        Write-ResultDoc $safeReqId $runningDoc
        Write-StatusDoc -AgentActive $AgentActive -Busy $true -ActiveRequestId $safeReqId -ActiveAction $rawAction -UpdatedTaskSummary (ConvertTo-TaskSummaryView $runningDoc)

        $chunks = New-Object System.Collections.Generic.List[string]
        $exitCode = 0
        $timedOut = $false
        $secretsToScrub = @()
        $extraData = [ordered]@{}
        foreach ($k in $validation.Meta.Keys) { $extraData[$k] = $validation.Meta[$k] }
        $waitParamSec = if ($extraData.Contains('waitForIdleSeconds')) { [int]$extraData['waitForIdleSeconds'] } else { 0 }
        $actionTimeoutSec = Get-ActionTimeoutSeconds $rawAction $waitParamSec
        $heartbeatIntervalSec = if ($rawAction -ceq 'wsl-vhdx-compact') { 3 } else { Get-HeartbeatIntervalSeconds }
        $resolvedLocalCtrlDir = Resolve-HostAdminLocalControlDir
        $cancelFlagPath = if (-not [string]::IsNullOrWhiteSpace($resolvedLocalCtrlDir)) { Join-Path $resolvedLocalCtrlDir "cancel-$safeReqId.flag" } else { '' }
        $progressFilePath = if (-not [string]::IsNullOrWhiteSpace($resolvedLocalCtrlDir)) { Join-Path $resolvedLocalCtrlDir "progress-$safeReqId.json" } else { '' }
        $heartbeatCallback = {
            if (-not [string]::IsNullOrWhiteSpace($progressFilePath) -and (Test-Path -LiteralPath $progressFilePath -PathType Leaf)) {
                try {
                    $pItem = Get-Item -LiteralPath $progressFilePath -Force -ErrorAction SilentlyContinue
                    if ($pItem -and (-not $pItem.PSIsContainer) -and (($pItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                        $pObj = [System.IO.File]::ReadAllText($progressFilePath, $Utf8NoBom) | ConvertFrom-Json
                        $pState = Get-SafePropValue $pObj 'state' 'RUNNING'
                        $pSummary = Get-SafePropValue $pObj 'summary' "Executing $rawAction..."
                        $pCancellable = [bool](Get-SafePropValue $pObj 'cancellable' $false)
                        if ($pState -in @('WAITING_FOR_IDLE', 'RUNNING')) {
                            $progDoc = [ordered]@{
                                schemaVersion  = 1
                                requestId      = $safeReqId
                                action         = $rawAction
                                state          = $pState
                                cancellable    = $pCancellable
                                requestedBy    = $requestedBy
                                requestedAtUtc = $requestedAt
                                startedAtUtc   = $startedAt
                                completedAtUtc = $null
                                exitCode       = $null
                                summary        = $pSummary
                                data           = $extraData
                                redactedOutput = ''
                            }
                            Write-ResultDoc $safeReqId $progDoc
                        }
                    }
                } catch {}
            }
            Write-StatusDoc -AgentActive $AgentActive -Busy $true -ActiveRequestId $safeReqId -ActiveAction $rawAction
        }

        try {
            foreach ($step in @($validation.Steps)) {
                $stepOut = ''
                $stepRc = 0
                switch ($step.Kind) {
                    'script' {
                        $r = Invoke-HostPowerShellScript -ScriptName $step.Script -Arguments $step.Args -TimeoutSeconds $actionTimeoutSec -OnHeartbeat $heartbeatCallback -HeartbeatIntervalSeconds $heartbeatIntervalSec
                        $stepRc = $r.ExitCode
                        $stepOut = $r.Output
                        if ($r.TimedOut) { $timedOut = $true }
                    }
                    'compose-logs' {
                        $savedEnv = @{}
                        foreach ($ek in @('COMPOSE_FILE', 'COMPOSE_PROJECT_NAME', 'COMPOSE_ENV_FILES', 'COMPOSE_PROFILES')) {
                            if (Test-Path "Env:$ek") { $savedEnv[$ek] = (Get-Item "Env:$ek").Value; Remove-Item "Env:$ek" -ErrorAction SilentlyContinue }
                        }
                        try {
                            $composeArgs = @('compose', '--project-name', 'oscar', '--env-file', (Join-Path $ScriptRoot '.env'), '--file', (Join-Path $ScriptRoot 'compose.yaml'), 'logs', '--no-color', '--tail', ([string]$step.Tail), $step.Service)
                            $dockerInv = Resolve-HostAdminDockerInvocation $composeArgs
                            $execFile = if ($dockerInv.IsWslNative) {
                                $dockerInv.FilePath
                            } else {
                                $dockerCmd = Get-Command docker -CommandType Application -ErrorAction SilentlyContinue
                                if ($dockerCmd) { $dockerCmd.Source } else { 'docker.exe' }
                            }
                            $r = Invoke-HostManagedProcess -FilePath $execFile -Arguments $dockerInv.Arguments -WorkingDirectory $ScriptRoot -TimeoutSeconds $actionTimeoutSec -OnHeartbeat $heartbeatCallback -HeartbeatIntervalSeconds $heartbeatIntervalSec -DisplayName 'docker compose logs'
                            $stepRc = $r.ExitCode
                            $stepOut = $r.Output
                            if ($r.TimedOut) { $timedOut = $true }
                        } finally {
                            foreach ($ek in $savedEnv.Keys) { Set-Item "Env:$ek" -Value $savedEnv[$ek] }
                        }
                    }
                    'discover-devices' {
                        $dr = Invoke-WindowsDiscoverDevices -InterfaceName $step.InterfaceName
                        $stepRc = $dr.ExitCode
                        $stepOut = $dr.Output
                        $extraData['devices'] = $dr.Devices
                    }
                    'remote-access-enroll' {
                        $tmpKeyDir = Join-Path ([System.IO.Path]::GetTempPath()) ('oscar-host-admin-key-' + [Guid]::NewGuid().ToString('N'))
                        $tmpKeyFile = Join-Path $tmpKeyDir 'auth.key'
                        New-Item -ItemType Directory -Path $tmpKeyDir -Force | Out-Null
                        Protect-OscarSecretPath -Path $tmpKeyDir -DockerUsersAccess 'None'
                        try {
                            [System.IO.File]::WriteAllText($tmpKeyFile, $ephemeralSecret, $Utf8NoBom)
                            Protect-OscarSecretPath -Path $tmpKeyFile -DockerUsersAccess 'None'
                            $raArgs = @('enable', '-Domain', $step.Domain, '-Service', $step.Service, '-AuthKeyFile', $tmpKeyFile)
                            if (-not [string]::IsNullOrWhiteSpace($step.LoginUrl)) {
                                $raArgs += @('-LoginUrl', $step.LoginUrl)
                            }
                            $r = Invoke-HostPowerShellScript -ScriptName 'oscar-remote-access.ps1' -Arguments $raArgs -TimeoutSeconds $actionTimeoutSec -OnHeartbeat $heartbeatCallback -HeartbeatIntervalSeconds $heartbeatIntervalSec
                            $stepRc = $r.ExitCode
                            $stepOut = $r.Output
                            if ($r.TimedOut) { $timedOut = $true }
                        } finally {
                            Remove-LocalSecretFileSecure $tmpKeyFile
                            Remove-Item -LiteralPath $tmpKeyDir -Recurse -Force -ErrorAction SilentlyContinue
                        }
                    }
                    'wsl-vhdx-compact' {
                        $compactArgs = @(
                            '-Mode', 'compact',
                            '-Confirm', 'COMPACT',
                            '-WaitForIdleSeconds', ([string]$step.WaitForIdleSeconds),
                            '-Json'
                        )
                        if (-not [string]::IsNullOrWhiteSpace($cancelFlagPath)) {
                            $compactArgs += @('-CancelFile', $cancelFlagPath)
                        }
                        if (-not [string]::IsNullOrWhiteSpace($progressFilePath)) {
                            $compactArgs += @('-ProgressFile', $progressFilePath)
                        }
                        $r = Invoke-HostPowerShellScript -ScriptName 'oscar-migrate-wsl.ps1' -Arguments $compactArgs -TimeoutSeconds $actionTimeoutSec -OnHeartbeat $heartbeatCallback -HeartbeatIntervalSeconds $heartbeatIntervalSec
                        $stepRc = $r.ExitCode
                        $stepOut = $r.Output
                        if ($r.TimedOut) { $timedOut = $true }
                    }
                }
                if (-not [string]::IsNullOrEmpty($stepOut)) { $chunks.Add($stepOut.TrimEnd("`r", "`n")) }
                $exitCode = $stepRc
                if ($exitCode -ne 0) { break }
            }
        } catch {
            $exitCode = 1
            $chunks.Add("ERROR: $($_.Exception.Message)")
        } finally {
            $secretsToScrub = if ($ephemeralSecret) { @($ephemeralSecret) } else { @() }
            $ephemeralSecret = $null
            Remove-ControlSecretKey $safeReqId
            if (-not [string]::IsNullOrWhiteSpace($cancelFlagPath)) {
                Remove-Item -LiteralPath $cancelFlagPath -Force -ErrorAction SilentlyContinue
            }
            if (-not [string]::IsNullOrWhiteSpace($progressFilePath)) {
                Remove-Item -LiteralPath $progressFilePath -Force -ErrorAction SilentlyContinue
            }
        }

        $combined = ($chunks.ToArray() -join "`n")
        $redacted = Invoke-RedactOutput -Text $combined -ExtraSecrets $secretsToScrub
        $finalState = if ($exitCode -eq 0) {
            'SUCCEEDED'
        } elseif ($rawAction -ceq 'wsl-vhdx-compact' -and $exitCode -eq 130) {
            'CANCELLED'
        } else {
            'FAILED'
        }
        $completedAt = Get-NowUtcIso

        if ($rawAction -ceq 'host-check') {
            $parsedChecks = Parse-HostCheckLines $redacted
            foreach ($ck in $parsedChecks.Keys) { $extraData[$ck] = $parsedChecks[$ck] }
        } elseif ($rawAction -ceq 'container-logs') {
            $extraData['lineCount'] = if ([string]::IsNullOrEmpty($redacted)) { 0 } else { @($redacted -split "`n").Count }
        } elseif ($rawAction -ceq 'archive-hold-create') {
            if ($redacted -match 'Retention hold created:\s*([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
                $extraData['holdId'] = $Matches[1]
            }
        } elseif ($rawAction -ceq 'wsl-vhdx-compact' -and $finalState -ceq 'SUCCEEDED') {
            try {
                $jsonStart = $redacted.LastIndexOf('{')
                if ($jsonStart -ge 0) {
                    $cObj = $redacted.Substring($jsonStart) | ConvertFrom-Json
                    if ($null -ne $cObj) {
                        foreach ($ck in @('beforeBytes', 'afterBytes', 'reclaimedBytes', 'beforeGiB', 'afterGiB', 'reclaimedGiB', 'healthzOk', 'pgParityOk')) {
                            if (Test-HasProp $cObj $ck) { $extraData[$ck] = $cObj.$ck }
                        }
                    }
                }
            } catch {}
        }

        $fallbackSummary = if ($timedOut) {
            "Action '$rawAction' timed out after ${actionTimeoutSec}s."
        } elseif ($finalState -ceq 'CANCELLED') {
            'WSL 2 VHDX compaction was cancelled before OSCAR shutdown.'
        } elseif ($rawAction -ceq 'wsl-vhdx-compact' -and $finalState -ceq 'SUCCEEDED' -and $extraData.Contains('beforeGiB') -and $extraData.Contains('afterGiB') -and $extraData.Contains('reclaimedGiB')) {
            "Compacted WSL 2 VHDX: $($extraData['beforeGiB']) GiB -> $($extraData['afterGiB']) GiB (reclaimed $($extraData['reclaimedGiB']) GiB)."
        } else {
            ''
        }
        $summary = Get-ResultSummary $rawAction $finalState $exitCode $redacted $fallbackSummary
        $finalDoc = [ordered]@{
            schemaVersion  = 1
            requestId      = $safeReqId
            action         = $rawAction
            state          = $finalState
            requestedBy    = $requestedBy
            requestedAtUtc = $requestedAt
            startedAtUtc   = $startedAt
            completedAtUtc = $completedAt
            exitCode       = $exitCode
            summary        = $summary
            data           = $extraData
            redactedOutput = $redacted
        }
        Write-ResultDoc $safeReqId $finalDoc
        Write-StatusDoc -AgentActive $AgentActive -Busy $false -ActiveRequestId $null -ActiveAction $null -UpdatedTaskSummary (ConvertTo-TaskSummaryView $finalDoc)
    } finally {
        if ($acquired) { try { $mutex.ReleaseMutex() } catch {} }
        $mutex.Dispose()
    }
}

function Invoke-AgentWatch {
    Assert-Administrator
    $pidLock = $null
    if (Get-Command Enter-OscarAgentPidLock -ErrorAction SilentlyContinue) {
        $pidLock = Enter-OscarAgentPidLock -AgentName 'oscar-host-admin-watch' -MatchPattern 'oscar-host-admin\.ps1.*agent-watch'
        if (-not $pidLock.Acquired) { return }
    }
    try {
        $lastHeartbeatAt = [DateTime]::MinValue
        while ($true) {
            if (Test-Path -LiteralPath $DisabledMarker -PathType Leaf) { return }
            $localDir = Resolve-HostAdminLocalControlDir
            if (-not [string]::IsNullOrWhiteSpace($localDir)) {
                $reqPath = Join-Path $localDir 'request.json'
                $hasReq = Test-Path -LiteralPath $reqPath
                $needHeartbeat = (((Get-Date) - $lastHeartbeatAt).TotalSeconds -ge 30)
                if ($hasReq -or $needHeartbeat) {
                    try {
                        Invoke-BridgeTick -HeartbeatOnly:$false -AgentActive:$true
                        $lastHeartbeatAt = Get-Date
                    } catch {}
                }
                if (Get-Command Wait-OscarDirectoryChange -ErrorAction SilentlyContinue) {
                    [void](Wait-OscarDirectoryChange -DirectoryPath $localDir -TimeoutMs 5000 -Filter '*.json')
                } else {
                    Start-Sleep -Seconds 5
                }
            } else {
                try {
                    Invoke-BridgeTick -HeartbeatOnly:$false -AgentActive:$true
                } catch {}
                Start-Sleep -Seconds 5
            }
        }
    } finally {
        if ($null -ne $pidLock -and (Get-Command Exit-OscarAgentPidLock -ErrorAction SilentlyContinue)) {
            Exit-OscarAgentPidLock $pidLock.PidFile
        }
    }
}

function Invoke-InstallAgent {
    Assert-Administrator
    $bridgePref = (Get-EnvFileValue -Key 'OSCAR_HOST_ADMIN_BRIDGE' -DefaultValue 'enabled').ToLowerInvariant()
    if ($bridgePref -eq 'disabled') {
        Invoke-BridgeTick -HeartbeatOnly:$true -AgentActive:$false
        Write-Host 'OSCAR host-admin bridge is disabled via OSCAR_HOST_ADMIN_BRIDGE=disabled.' -ForegroundColor Yellow
        return
    }
    Remove-Item -LiteralPath $DisabledMarker -Force -ErrorAction SilentlyContinue

    if ($env:OSCAR_HOST_ADMIN_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $AgentTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        try {
            Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'oscar-host-admin\.ps1' -and $_.CommandLine -match 'agent-watch' } |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        } catch {}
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

    Invoke-BridgeTick -HeartbeatOnly:$true -AgentActive:$true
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
        try {
            Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'oscar-host-admin\.ps1' -and $_.CommandLine -match 'agent-watch' } |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        } catch {}
    }

    try { Invoke-BridgeTick -HeartbeatOnly:$true -AgentActive:$false -AllowOfflineStatusWrite } catch {}
    Write-Host "Removed OSCAR Detached Host-Agent Admin Bridge task '$AgentTaskName'." -ForegroundColor Yellow
}

function Invoke-Status {
    $raw = Read-BridgeStatusRaw
    $taskActive = $false
    try {
        $t = Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
        $taskActive = [bool]($null -ne $t -and [string]$t.State -ne 'Disabled')
    } catch {}

    if ($Json) {
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            Write-Output $raw.TrimEnd("`r", "`n")
        } else {
            $fallback = [ordered]@{
                schemaVersion   = 1
                agentActive     = $taskActive
                hostOs          = 'windows'
                hostArch        = (Get-HostArch)
                oscarVersion    = (Get-OscarVersion)
                statusAvailable = $false
            }
            Write-Output ($fallback | ConvertTo-Json -Compress)
        }
        return
    }

    Write-Host 'OSCAR Detached Host-Agent Admin Bridge (Windows)'
    Write-Host '================================================'
    Write-Host "Scheduled Task:  $(if ($taskActive) { 'active' } else { 'inactive' }) ($AgentTaskName)"
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        try {
            $d = $raw | ConvertFrom-Json
            Write-Host "Agent Active:    $(Get-SafePropValue $d 'agentActive' $false)"
            Write-Host "OSCAR Version:   $(Get-SafePropValue $d 'oscarVersion' 'local')"
            Write-Host "Last Heartbeat:  $(Get-SafePropValue $d 'lastHeartbeatUtc' 'n/a')"
            Write-Host "Busy:            $(Get-SafePropValue $d 'busy' $false) (activeAction=$(Get-SafePropValue $d 'activeAction' 'none'))"
            $acts = @(Get-SafePropValue $d 'supportedActions' @())
            Write-Host "Allowlisted Ops: $($acts.Count)"
            $recents = @(Get-SafePropValue $d 'recentTasks' @())
            Write-Host "Recent Tasks:    $($recents.Count)"
            foreach ($rt in @($recents | Select-Object -First 5)) {
                Write-Host "  - [$($rt.state)] $($rt.action) ($($rt.requestId)) rc=$($rt.exitCode): $($rt.summary)"
            }
        } catch {
            Write-Host 'Status Snapshot: unreadable JSON'
        }
    } else {
        Write-Host "Status Snapshot: not yet published (run '.\oscar.bat host-admin install-agent')"
    }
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
switch ($normCmd) {
    'status'          { Invoke-Status }
    'process-once'    { Assert-Administrator; Invoke-BridgeTick -HeartbeatOnly:$false -AgentActive:$true }
    'heartbeat'       { Assert-Administrator; Invoke-BridgeTick -HeartbeatOnly:$true -AgentActive:$true }
    'agent-watch'     { Invoke-AgentWatch }
    'install-agent'   { Invoke-InstallAgent }
    'uninstall-agent' { Invoke-UninstallAgent }
    'help'            { Show-Usage }
    '--help'          { Show-Usage }
    '-help'           { Show-Usage }
    '-h'              { Show-Usage }
    default           { Show-Usage; Fail "Unknown host-admin subcommand: $Subcommand" }
}
