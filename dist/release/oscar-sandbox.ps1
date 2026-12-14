#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Ephemeral Hands-On Training Sandbox & Guided Academy Manager (Windows 11 + WSL 2)
Launches an isolated :8444 training stack reusing the installed oscar:<version> and
oscar-postgis:<version> images with archive.enabled=false, disposable volumes, zero
writes to production PostgreSQL/Parquet/config.json, automatic TTL shutdown, and
instant complete wipe on stop or reset.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Action = 'help',
    [int]$Port = 8444,
    [int]$TtlMinutes = 120,
    [int]$Minutes = 120,
    [string]$Track = 'operator',
    [string]$AdminPassword = '',
    [switch]$AllowLowMemory,
    [switch]$Json,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ExtraArgs = @()
)

$ErrorActionPreference = 'Stop'
$ScriptRoot = (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath
$SelfScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    $rtHelperItem = Get-Item -LiteralPath $RuntimeHelperPath -Force
    if (($rtHelperItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Refusing reparse-point runtime helper: $RuntimeHelperPath"
    }
    . $RuntimeHelperPath
}
$SandboxProject = 'oscar-sandbox'
$AgentTaskName = 'OSCAR-SandboxAgent'
$DisabledMarker = Join-Path $env:ProgramData 'OSCAR\sandbox-bridge.disabled'
$RuntimeDir = if ($env:OSCAR_SANDBOX_RUNTIME_DIR) { $env:OSCAR_SANDBOX_RUNTIME_DIR } else { Join-Path $env:ProgramData 'OSCAR\sandbox-runtime' }
$MinAvailRamMib = 3584
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

for ($i = 0; $i -lt $ExtraArgs.Count; $i++) {
    switch ($ExtraArgs[$i].ToLowerInvariant()) {
        '--port' { if ($i + 1 -lt $ExtraArgs.Count) { $Port = [int]$ExtraArgs[++$i] } }
        '--ttl-minutes' { if ($i + 1 -lt $ExtraArgs.Count) { $TtlMinutes = [int]$ExtraArgs[++$i] } }
        '--minutes' { if ($i + 1 -lt $ExtraArgs.Count) { $Minutes = [int]$ExtraArgs[++$i] } }
        '--track' { if ($i + 1 -lt $ExtraArgs.Count) { $Track = [string]$ExtraArgs[++$i] } }
        '--admin-password' { if ($i + 1 -lt $ExtraArgs.Count) { $AdminPassword = [string]$ExtraArgs[++$i] } }
        '--allow-low-memory' { $AllowLowMemory = [switch]::Present }
        '--json' { $Json = [switch]::Present }
    }
}

function ConvertTo-ShellStdin([string]$InputText) {
    if ([string]::IsNullOrWhiteSpace($InputText) -or $Utf8NoBom.GetByteCount($InputText) -gt 1048576 -or $InputText.IndexOf([char]0) -ge 0) {
        throw 'Shell input must be nonempty, NUL-free, and at most 1048576 UTF-8 bytes.'
    }
    # Windows PowerShell 5.1 appends CRLF when piping one scalar to a native
    # process. Normalize executable lines, then put the appended CR on a final
    # shell-comment sentinel where it cannot alter syntax or data.
    $normalized = $InputText.Replace("`r`n", "`n").Replace("`r", "`n").TrimEnd([char[]]@([char]10))
    return "$normalized`n# oscar-powershell-stdin-terminator"
}

function Resolve-SandboxDockerInvocation([string[]]$DockerArgs) {
    if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
        return (Resolve-OscarDockerCommand -DockerArgs $DockerArgs)
    }
    return [pscustomobject]@{ FilePath = 'docker'; Arguments = @($DockerArgs); IsWslNative = $false }
}

function Resolve-SandboxHostIpcDir {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_SANDBOX_CONTROL_DIR)) {
        $full = [System.IO.Path]::GetFullPath($env:OSCAR_SANDBOX_CONTROL_DIR)
        $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        if ($item -and $item.PSIsContainer -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
            return $full
        }
        return $null
    }
    if (Get-Command Test-OscarHostIpcDirectory -ErrorAction SilentlyContinue) {
        return (Test-OscarHostIpcDirectory -DeploymentRoot $ScriptRoot -ControlName 'sandbox-control')
    }
    $ipcBase = Join-Path $ScriptRoot 'host-ipc'
    $ipcBaseItem = Get-Item -LiteralPath $ipcBase -Force -ErrorAction SilentlyContinue
    if (-not $ipcBaseItem) { return $null }
    if (-not $ipcBaseItem.PSIsContainer -or (($ipcBaseItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Refusing unsafe host-ipc directory: $ipcBase"
    }
    $ctrlDir = Join-Path $ipcBase 'sandbox-control'
    $ctrlItem = Get-Item -LiteralPath $ctrlDir -Force -ErrorAction SilentlyContinue
    if (-not $ctrlItem) { return $null }
    if (-not $ctrlItem.PSIsContainer -or (($ctrlItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Refusing unsafe host-ipc sandbox-control directory: $ctrlDir"
    }
    return [System.IO.Path]::GetFullPath($ctrlDir)
}

function Write-SandboxAtomicFile([string]$Path, [string]$Content) {
    if (Get-Command Write-OscarAtomicUtf8File -ErrorAction SilentlyContinue) {
        Write-OscarAtomicUtf8File -DestinationPath $Path -Content $Content
        return
    }
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $tmp = Join-Path $parent ('.sb-tmp-' + [Guid]::NewGuid().ToString('N'))
    try {
        [System.IO.File]::WriteAllText($tmp, $Content, $Utf8NoBom)
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-DockerSafe {
    param([string[]]$DockerArgs, [string]$StdinScript = '')
    $prev = $ErrorActionPreference
    $prevOutputEncoding = $OutputEncoding
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        $inv = Resolve-SandboxDockerInvocation $DockerArgs
        if ($StdinScript) {
            $OutputEncoding = $Utf8NoBom
            $invSplatArgs = @($inv.Arguments)
            $out = (ConvertTo-ShellStdin $StdinScript) | & $inv.FilePath @invSplatArgs 2>$null
        } else {
            $invSplatArgs = @($inv.Arguments)
            $out = & $inv.FilePath @invSplatArgs 2>$null
        }
        return @{ ExitCode = $LASTEXITCODE; Output = ($out -join "`n") }
    } finally {
        $OutputEncoding = $prevOutputEncoding
        $ErrorActionPreference = $prev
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

function Get-AvailableRamMib {
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        return [int][math]::Floor($os.FreePhysicalMemory / 1024)
    } catch {
        return 8192
    }
}

function Get-RunningOscarContainerId {
    try {
        $res = Invoke-DockerSafe @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar', '--filter', 'label=com.docker.compose.service=oscar', '--filter', 'status=running')
        if ($res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.Output)) { return '' }
        $first = ($res.Output -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 } | Select-Object -First 1)
        if ($null -eq $first) { return '' }
        return [string]$first
    } catch {
        return ''
    }
}

function Test-SandboxRunning {
    $res = Invoke-DockerSafe @('ps', '--filter', "label=com.docker.compose.project=$SandboxProject", '--filter', 'label=com.docker.compose.service=gateway', '--filter', 'status=running', '--format', '{{.ID}}')
    return [bool]($res.ExitCode -eq 0 -and $res.Output -and $res.Output.Trim().Length -gt 0)
}

function Get-RemoteSandboxInfo {
    $archiveDir = Get-EnvFileValue -Key 'OSCAR_ARCHIVE_DIR' -DefaultValue ''
    if (-not [string]::IsNullOrWhiteSpace($archiveDir)) {
        $storageRoot = Split-Path -Parent $archiveDir
    } else {
        $storageRoot = Join-Path (Split-Path -Parent $ScriptRoot) 'oscar-storage'
    }
    $tunnelFile = Join-Path $storageRoot 'remote-access\tunnel.env'
    $domain = ''
    $url = ''
    if (Test-Path -LiteralPath $tunnelFile) {
        $enabled = (Get-EnvFileValue -Key 'TUNNEL_ENABLED' -DefaultValue 'false' -FilePath $tunnelFile).ToLowerInvariant()
        if ($enabled -eq 'true') {
            $domain = Get-EnvFileValue -Key 'TUNNEL_DOMAIN' -DefaultValue '' -FilePath $tunnelFile
            $svc = Get-EnvFileValue -Key 'TUNNEL_SERVICE' -DefaultValue '' -FilePath $tunnelFile
            if (-not [string]::IsNullOrWhiteSpace($domain) -and -not [string]::IsNullOrWhiteSpace($svc)) {
                $url = "https://$svc-sandbox.$domain"
            }
        }
    }
    return @{ Domain = $domain; Url = $url }
}

function Resolve-SandboxTlsFiles {
    $hostCert = Join-Path $ScriptRoot 'tls\server.crt'
    $hostKey = Join-Path $ScriptRoot 'tls\server.key'
    $certItem = if (Test-Path -LiteralPath $hostCert -PathType Leaf) { Get-Item -LiteralPath $hostCert } else { $null }
    $keyItem = if (Test-Path -LiteralPath $hostKey -PathType Leaf) { Get-Item -LiteralPath $hostKey } else { $null }
    if ($null -ne $certItem -and $null -ne $keyItem -and
        (($certItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) -and
        (($keyItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) -and
        $certItem.Length -gt 0 -and $keyItem.Length -gt 0) {
        return @{ Cert = $hostCert; Key = $hostKey; UsingHostTls = $true }
    }
    return @{
        Cert = (Join-Path $RuntimeDir 'tls\certificate.pem')
        Key = (Join-Path $RuntimeDir 'tls\private-key.pem')
        UsingHostTls = $false
    }
}

function Invoke-SandboxCompose {
    param([string[]]$ComposeArgs)
    $ra = Get-RemoteSandboxInfo
    $tlsFiles = Resolve-SandboxTlsFiles
    $env:OSCAR_VERSION = Get-OscarVersion
    $env:OSCAR_TIMEZONE = Get-EnvFileValue -Key 'OSCAR_TIMEZONE' -DefaultValue 'UTC'
    $env:OSCAR_SANDBOX_RUNTIME_DIR = $RuntimeDir
    $env:OSCAR_SANDBOX_TLS_CERT_FILE = $tlsFiles.Cert
    $env:OSCAR_SANDBOX_TLS_KEY_FILE = $tlsFiles.Key
    $env:OSCAR_WEBAUTHN_RP_ID = $ra.Domain
    $inv = Resolve-SandboxDockerInvocation (@('compose', '--project-name', $SandboxProject, '--project-directory', $ScriptRoot, '--file', (Join-Path $ScriptRoot 'compose.sandbox.yaml')) + $ComposeArgs)
    $invSplatArgs = @($inv.Arguments)
    & $inv.FilePath @invSplatArgs
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose ($SandboxProject) exited with code $LASTEXITCODE"
    }
}

function New-RandomHex {
    param([int]$Bytes = 16)
    $buf = New-Object byte[] $Bytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf)
    $rng.Dispose()
    return ($buf | ForEach-Object { $_.ToString('x2') }) -join ''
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

function Invoke-SandboxProcessWithStdin {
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

function Invoke-SandboxControlSh {
    param([string]$ShCmd, [string]$StdinText = '', [switch]$TargetSandbox)
    $oscarCid = ''
    if ($TargetSandbox) {
        $cidRes = Invoke-DockerSafe @('ps', '--filter', "label=com.docker.compose.project=$SandboxProject", '--filter', 'label=com.docker.compose.service=oscar', '--filter', 'status=running', '--format', '{{.ID}}')
        if ($cidRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($cidRes.Output)) {
            $oscarCid = ($cidRes.Output -split '\r?\n' | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1).Trim()
        }
        if ([string]::IsNullOrWhiteSpace($oscarCid)) {
            return ''
        }
    } else {
        $oscarCid = Get-RunningOscarContainerId
    }
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if (-not [string]::IsNullOrWhiteSpace($oscarCid)) {
            if (-not [string]::IsNullOrEmpty($StdinText)) {
                $inv = Resolve-SandboxDockerInvocation @('exec', '-i', $oscarCid, 'sh', '-eu', '-c', $ShCmd)
                return (Invoke-SandboxProcessWithStdin -FilePath $inv.FilePath -Arguments $inv.Arguments -StdinText $StdinText)
            }
            $inv = Resolve-SandboxDockerInvocation @('exec', $oscarCid, 'sh', '-eu', '-c', $ShCmd)
            $invSplatArgs = @($inv.Arguments)
            return ([string](& $inv.FilePath @invSplatArgs 2>$null))
        }
        $ver = Get-OscarVersion
        if (-not [string]::IsNullOrEmpty($StdinText)) {
            $inv = Resolve-SandboxDockerInvocation @('run', '--rm', '--memory=256m', '--pids-limit=128', '--label', 'com.docker.compose.project=oscar-sandbox-bridge', '-i', '--network', 'none', '--user', '10001:10001', '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c', $ShCmd)
            return (Invoke-SandboxProcessWithStdin -FilePath $inv.FilePath -Arguments $inv.Arguments -StdinText $StdinText)
        }
        $inv = Resolve-SandboxDockerInvocation @('run', '--rm', '--memory=256m', '--pids-limit=128', '--label', 'com.docker.compose.project=oscar-sandbox-bridge', '--network', 'none', '--user', '10001:10001', '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c', $ShCmd)
        $invSplatArgs = @($inv.Arguments)
        return ([string](& $inv.FilePath @invSplatArgs 2>$null))
    } finally { $ErrorActionPreference = $prev }
}

function Test-BridgeAgentActive {
    try {
        $t = Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
        return [bool]($null -ne $t -and [string]$t.State -ne 'Disabled')
    } catch {
        return $false
    }
}

function Write-BridgeStatusJson {
    param($ActiveJob = $null, [switch]$SkipDockerProbeWhenNoMeta)
    try {
        $metaFile = Join-Path $RuntimeDir 'sandbox.meta'
        $hasMeta = Test-Path -LiteralPath $metaFile -PathType Leaf
        $running = if ($SkipDockerProbeWhenNoMeta -and (-not $hasMeta)) { $false } else { Test-SandboxRunning }
        $p = 8444
        $t = 120
        $exp = ''
        $expEpoch = $null
        if ($hasMeta) {
            $p = [int](Get-EnvFileValue -Key 'HTTPS_PORT' -DefaultValue '8444' -FilePath $metaFile)
            $t = [int](Get-EnvFileValue -Key 'TTL_MINUTES' -DefaultValue '120' -FilePath $metaFile)
            $exp = Get-EnvFileValue -Key 'EXPIRES_AT' -DefaultValue '' -FilePath $metaFile
        }
        if ($running) {
            $expEpoch = Get-SandboxExpiryEpoch
        }
        $ra = Get-RemoteSandboxInfo
        $statusObj = [ordered]@{
            agentActive     = (Test-BridgeAgentActive)
            sandboxRunning  = $running
            httpsPort       = $p
            ttlMinutes      = $t
            availableRamMib = (Get-AvailableRamMib)
        }
        if (-not [string]::IsNullOrWhiteSpace($ra.Domain)) {
            $statusObj['remoteDomain'] = $ra.Domain
        }
        if (-not [string]::IsNullOrWhiteSpace($ra.Url)) {
            $statusObj['remoteSandboxUrl'] = $ra.Url
        }
        if (-not [string]::IsNullOrWhiteSpace($exp)) {
            $statusObj['expiresAt'] = $exp
        }
        if ($null -ne $expEpoch -and $expEpoch -gt 0) {
            $statusObj['expiresEpochSeconds'] = [int64]$expEpoch
        }
        if ($null -ne $ActiveJob) {
            $statusObj['activeJob'] = $ActiveJob
        }
        $json = ($statusObj | ConvertTo-Json -Depth 5) + "`n"
        $ipcDir = Resolve-SandboxHostIpcDir
        if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
            Write-SandboxAtomicFile (Join-Path $ipcDir 'status.json') $json
            if ($running) {
                $writeSh = 'mkdir -p /var/lib/oscar/.moduledata/sandbox-control && chmod 0700 /var/lib/oscar/.moduledata/sandbox-control && cat >/var/lib/oscar/.moduledata/sandbox-control/.status.tmp && mv -f /var/lib/oscar/.moduledata/sandbox-control/.status.tmp /var/lib/oscar/.moduledata/sandbox-control/status.json'
                Invoke-SandboxControlSh $writeSh $json -TargetSandbox | Out-Null
            }
            return
        }
        $writeSh = 'mkdir -p /var/lib/oscar/.moduledata/sandbox-control && chmod 0700 /var/lib/oscar/.moduledata/sandbox-control && cat >/var/lib/oscar/.moduledata/sandbox-control/.status.tmp && mv -f /var/lib/oscar/.moduledata/sandbox-control/.status.tmp /var/lib/oscar/.moduledata/sandbox-control/status.json'
        if (-not [string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId))) {
            Invoke-SandboxControlSh $writeSh $json | Out-Null
        }
        if ($running) {
            Invoke-SandboxControlSh $writeSh $json -TargetSandbox | Out-Null
        }
    } catch {}
}

function Get-SandboxNowEpoch {
    if ($env:OSCAR_SANDBOX_NOW_EPOCH -and $env:OSCAR_SANDBOX_NOW_EPOCH -match '^\d+$') {
        return [int64]$env:OSCAR_SANDBOX_NOW_EPOCH
    }
    $epochOrigin = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    return [int64][Math]::Floor(([DateTime]::UtcNow - $epochOrigin).TotalSeconds)
}

function Get-SandboxExpiryEpoch {
    $metaFile = Join-Path $RuntimeDir 'sandbox.meta'
    if (Test-Path -LiteralPath $metaFile) {
        $expEpochRaw = Get-EnvFileValue -Key 'EXPIRES_EPOCH' -DefaultValue '' -FilePath $metaFile
        if ($expEpochRaw -match '^\d+$') {
            $epVal = [int64]$expEpochRaw
            if ($epVal -gt 0) {
                return $epVal
            }
        }
        $startedRaw = Get-EnvFileValue -Key 'STARTED_EPOCH' -DefaultValue '' -FilePath $metaFile
        $ttlRaw = Get-EnvFileValue -Key 'TTL_MINUTES' -DefaultValue '' -FilePath $metaFile
        if ($startedRaw -match '^\d+$' -and $ttlRaw -match '^\d+$') {
            $startedVal = [int64]$startedRaw
            $ttlVal = [int64]$ttlRaw
            if ($startedVal -gt 0 -and $ttlVal -gt 0) {
                return ($startedVal + ($ttlVal * 60))
            }
        }
        $expRaw = Get-EnvFileValue -Key 'EXPIRES_AT' -DefaultValue '' -FilePath $metaFile
        if (-not [string]::IsNullOrWhiteSpace($expRaw)) {
            try {
                $parsed = [DateTime]::Parse($expRaw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                $epochOrigin = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
                return [int64][Math]::Floor(($parsed.ToUniversalTime() - $epochOrigin).TotalSeconds)
            } catch {}
        }
    }

    # Fallback: read TTL metadata directly from the running oscar sandbox container
    $cidRes = Invoke-DockerSafe @('ps', '--filter', "label=com.docker.compose.project=$SandboxProject", '--filter', 'label=com.docker.compose.service=oscar', '--format', '{{.ID}}')
    if ($cidRes.ExitCode -eq 0 -and $cidRes.Output -and $cidRes.Output.Trim().Length -gt 0) {
        $cid = ($cidRes.Output -split '\r?\n' | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1).Trim()
        if ($cid) {
            $envRes = Invoke-DockerSafe @('inspect', '--format', '{{range .Config.Env}}{{println .}}{{end}}', $cid)
            if ($envRes.ExitCode -eq 0 -and $envRes.Output) {
                $startedVal = [int64]0
                $ttlVal = [int64]0
                foreach ($line in ($envRes.Output -split '\r?\n')) {
                    if ($line -match '^OSCAR_SANDBOX_STARTED_EPOCH_SEC=(\d+)$') { $startedVal = [int64]$Matches[1] }
                    elseif ($line -match '^OSCAR_SANDBOX_TTL_MINUTES=(\d+)$') { $ttlVal = [int64]$Matches[1] }
                }
                if ($startedVal -gt 0 -and $ttlVal -gt 0) {
                    return ($startedVal + ($ttlVal * 60))
                }
            }
        }
    }
    return $null
}

function Invoke-EnforceSandboxExpiry {
    if (-not (Test-SandboxRunning)) { return $false }
    $expEpoch = Get-SandboxExpiryEpoch
    if ($null -eq $expEpoch) { return $false }
    $nowEpoch = Get-SandboxNowEpoch
    if ($nowEpoch -ge $expEpoch) {
        Stop-SandboxStack -Reason 'Training Sandbox auto-shutdown TTL expired; ephemeral volumes flushed.'
        return $true
    }
    return $false
}

function Invoke-BridgeTick {
    param([switch]$StatusOnly)
    $ipcDir = Resolve-SandboxHostIpcDir
    $reqSource = 'prod'
    $reqRaw = ''
    $metaFile = Join-Path $RuntimeDir 'sandbox.meta'
    $hasMeta = Test-Path -LiteralPath $metaFile -PathType Leaf

    if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
        # Zero-idle-poll bind-mounted IPC path (./host-ipc/sandbox-control):
        # ZERO docker ps and ZERO docker exec processes spawned when idle!
        $reqPath = Join-Path $ipcDir 'request.json'
        $lockPath = Join-Path $ipcDir '.active-job.lock'
        $reqItem = Get-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
        if ($reqItem) {
            if ($reqItem.PSIsContainer -or (($reqItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or $reqItem.Length -gt 65536) {
                Remove-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
            } else {
                $procPath = Join-Path $ipcDir ('.processing-' + [Guid]::NewGuid().ToString('N') + '.json')
                try {
                    Move-Item -LiteralPath $reqPath -Destination $procPath -Force -ErrorAction Stop
                    try {
                        [System.IO.File]::WriteAllText($lockPath, "$PID`n", $Utf8NoBom)
                        $reqRaw = [System.IO.File]::ReadAllText($procPath, $Utf8NoBom)
                    } finally {
                        Remove-Item -LiteralPath $procPath -Force -ErrorAction SilentlyContinue
                    }
                } catch {}
            }
        }
        if ([string]::IsNullOrWhiteSpace($reqRaw) -and $hasMeta) {
            # Only inspect sandbox container control queue if sandbox.meta indicates an active sandbox.
            if (Test-SandboxRunning) {
                $popReqSh = 'if [ -f /var/lib/oscar/.moduledata/sandbox-control/request.json ]; then mv -f /var/lib/oscar/.moduledata/sandbox-control/request.json /var/lib/oscar/.moduledata/sandbox-control/.processing.json && touch /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock && cat /var/lib/oscar/.moduledata/sandbox-control/.processing.json && rm -f /var/lib/oscar/.moduledata/sandbox-control/.processing.json; fi'
                $sbReqRaw = Invoke-SandboxControlSh $popReqSh -TargetSandbox
                if (-not [string]::IsNullOrWhiteSpace($sbReqRaw)) {
                    $reqRaw = $sbReqRaw
                    $reqSource = 'sandbox'
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($reqRaw)) {
            if ($StatusOnly) {
                $isLocked = $false
                $lockItem = Get-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
                if ($lockItem -and (-not $lockItem.PSIsContainer)) {
                    $lockAge = ([DateTime]::UtcNow - $lockItem.LastWriteTimeUtc).TotalSeconds
                    if ($lockAge -ge 0 -and $lockAge -lt 180) {
                        $isLocked = $true
                    } else {
                        Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
                    }
                }
                if (-not $isLocked) {
                    if ($hasMeta) {
                        if (-not (Invoke-EnforceSandboxExpiry)) {
                            Write-BridgeStatusJson $null
                        }
                    } else {
                        Write-BridgeStatusJson $null -SkipDockerProbeWhenNoMeta
                    }
                }
            }
            return
        }
    } else {
        $prodRunning = -not [string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId))
        $sandboxRunning = Test-SandboxRunning
        if (-not $prodRunning -and -not $sandboxRunning) {
            return
        }
        $popReqSh = 'if [ -f /var/lib/oscar/.moduledata/sandbox-control/request.json ]; then mv -f /var/lib/oscar/.moduledata/sandbox-control/request.json /var/lib/oscar/.moduledata/sandbox-control/.processing.json && touch /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock && cat /var/lib/oscar/.moduledata/sandbox-control/.processing.json && rm -f /var/lib/oscar/.moduledata/sandbox-control/.processing.json; fi'
        if ($prodRunning) {
            $reqRaw = Invoke-SandboxControlSh $popReqSh
        }
        if ([string]::IsNullOrWhiteSpace($reqRaw) -and $sandboxRunning) {
            $sbReqRaw = Invoke-SandboxControlSh $popReqSh -TargetSandbox
            if (-not [string]::IsNullOrWhiteSpace($sbReqRaw)) {
                $reqRaw = $sbReqRaw
                $reqSource = 'sandbox'
            }
        }
        if ([string]::IsNullOrWhiteSpace($reqRaw)) {
            if ($StatusOnly) {
                $locked = ''
                if ($prodRunning) {
                    $locked = Invoke-SandboxControlSh 'if [ -f /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock ]; then age=$(( $(date +%s) - $(stat -c %Y /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock 2>/dev/null || echo 0) )); if [ "$age" -ge 0 ] && [ "$age" -lt 180 ]; then printf LOCKED; else rm -f /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock; fi; fi'
                }
                if ($locked -ne 'LOCKED') {
                    if (-not (Invoke-EnforceSandboxExpiry)) {
                        Write-BridgeStatusJson $null
                    }
                }
            }
            return
        }
    }
    $req = $reqRaw | ConvertFrom-Json
    $act = ([string]$req.action).ToLowerInvariant()
    $reqId = [string]$req.requestId
    $reqPort = if ($null -ne $req.PSObject.Properties['httpsPort'] -and $req.httpsPort) { [int]$req.httpsPort } else { 8444 }
    $reqTtl = if ($null -ne $req.PSObject.Properties['ttlMinutes'] -and $req.ttlMinutes) { [int]$req.ttlMinutes } else { 120 }
    $reqExtendMin = if ($null -ne $req.PSObject.Properties['extendMinutes'] -and $req.extendMinutes) { [int]$req.extendMinutes } else { 120 }
    $startedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    if ($reqSource -eq 'sandbox' -and $act -ne 'extend' -and $act -ne 'refresh-status') {
        Invoke-SandboxControlSh 'rm -f /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock' -TargetSandbox | Out-Null
        Write-BridgeStatusJson ([ordered]@{
            requestId = $reqId; action = $act; state = 'FAILED'; startedAt = $startedAt
            message = "Action '$act' is not permitted from inside the Training Sandbox."
        })
        return
    }

    Write-BridgeStatusJson ([ordered]@{
        requestId = $reqId
        action    = $act
        state     = 'RUNNING'
        startedAt = $startedAt
        message   = "Executing sandbox '$act'..."
    })

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        switch ($act) {
            'start' {
                if ((Test-SandboxRunning) -and (-not (Invoke-EnforceSandboxExpiry))) {
                    Write-BridgeStatusJson ([ordered]@{
                        requestId = $reqId; action = 'start'; state = 'COMPLETED'; startedAt = $startedAt
                        message = "Training Sandbox already running on port $reqPort."
                    })
                    return
                }
                $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                try {
                    & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $SelfScript start -Port $reqPort -TtlMinutes $reqTtl 2>&1 | Out-Null
                    $rc = $LASTEXITCODE
                } catch { $rc = 1 } finally { $ErrorActionPreference = $prev }
                $st = if ($rc -eq 0) { 'COMPLETED' } else { 'FAILED' }
                $msg = if ($rc -eq 0) { "Training Sandbox ready on port $reqPort." } else { 'Sandbox start failed; check free RAM or run .\oscar.bat sandbox start.' }
                Write-BridgeStatusJson ([ordered]@{ requestId = $reqId; action = 'start'; state = $st; startedAt = $startedAt; message = $msg })
            }
            'extend' {
                try {
                    $extMsg = Extend-SandboxStack -AddMinutes $reqExtendMin
                    Write-BridgeStatusJson ([ordered]@{ requestId = $reqId; action = 'extend'; state = 'COMPLETED'; startedAt = $startedAt; message = $extMsg })
                } catch {
                    Write-BridgeStatusJson ([ordered]@{ requestId = $reqId; action = 'extend'; state = 'FAILED'; startedAt = $startedAt; message = "Could not extend Training Sandbox: $($_.Exception.Message)" })
                }
            }
            'reset' {
                $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                try {
                    & $psExe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $SelfScript reset -Port $reqPort -TtlMinutes $reqTtl 2>&1 | Out-Null
                    $rc = $LASTEXITCODE
                } catch { $rc = 1 } finally { $ErrorActionPreference = $prev }
                $st = if ($rc -eq 0) { 'COMPLETED' } else { 'FAILED' }
                $msg = if ($rc -eq 0) { "Training Sandbox reset and ready on port $reqPort." } else { 'Sandbox reset failed.' }
                Write-BridgeStatusJson ([ordered]@{ requestId = $reqId; action = 'reset'; state = $st; startedAt = $startedAt; message = $msg })
            }
            'stop' {
                Stop-SandboxStack
                Write-BridgeStatusJson ([ordered]@{ requestId = $reqId; action = 'stop'; state = 'COMPLETED'; startedAt = $startedAt; message = 'Training Sandbox stopped and flushed.' })
            }
            default {
                Write-BridgeStatusJson ([ordered]@{ requestId = $reqId; action = $act; state = 'COMPLETED'; startedAt = $startedAt; message = 'Refreshed status.' })
            }
        }
    } finally {
        if ($reqSource -eq 'prod') {
            if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
                Remove-Item -LiteralPath (Join-Path $ipcDir '.active-job.lock') -Force -ErrorAction SilentlyContinue
            } elseif (-not [string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId))) {
                Invoke-SandboxControlSh 'rm -f /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock' | Out-Null
            }
        }
        if ($reqSource -eq 'sandbox') {
            Invoke-SandboxControlSh 'rm -f /var/lib/oscar/.moduledata/sandbox-control/.active-job.lock' -TargetSandbox | Out-Null
        }
    }
}

function Invoke-BridgeWatch {
    $pidLock = $null
    if (Get-Command Enter-OscarAgentPidLock -ErrorAction SilentlyContinue) {
        $pidLock = Enter-OscarAgentPidLock -AgentName 'oscar-sandbox-watch' -MatchPattern 'oscar-sandbox\.ps1.*agent-watch'
        if (-not $pidLock.Acquired) { return }
    }
    try {
        $lastStatusAt = [DateTime]::MinValue
        while ($true) {
            $ipcDir = Resolve-SandboxHostIpcDir
            if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
                $reqPath = Join-Path $ipcDir 'request.json'
                $metaPath = Join-Path $RuntimeDir 'sandbox.meta'
                $hasReq = Test-Path -LiteralPath $reqPath
                $hasMeta = Test-Path -LiteralPath $metaPath -PathType Leaf
                $doStatus = (((Get-Date) - $lastStatusAt).TotalSeconds -ge 30)
                if ($hasReq -or $hasMeta -or $doStatus) {
                    try {
                        Invoke-BridgeTick -StatusOnly:$doStatus
                        if ($doStatus) { $lastStatusAt = Get-Date }
                    } catch {}
                }
                if (Get-Command Wait-OscarDirectoryChange -ErrorAction SilentlyContinue) {
                    [void](Wait-OscarDirectoryChange -DirectoryPath $ipcDir -TimeoutMs 3000 -Filter '*.json')
                } else {
                    Start-Sleep -Seconds 3
                }
            } else {
                if (-not [string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId)) -or (Test-SandboxRunning)) {
                    $doStatus = (((Get-Date) - $lastStatusAt).TotalSeconds -ge 20)
                    try {
                        Invoke-BridgeTick -StatusOnly:$doStatus
                        if ($doStatus) { $lastStatusAt = Get-Date }
                    } catch {}
                }
                Start-Sleep -Seconds 3
            }
        }
    } finally {
        if ($null -ne $pidLock -and (Get-Command Exit-OscarAgentPidLock -ErrorAction SilentlyContinue)) {
            Exit-OscarAgentPidLock $pidLock.PidFile
        }
    }
}

function Enable-UiBridge {
    param([switch]$AutoInstall)
    if ($AutoInstall) {
        $pref = (Get-EnvFileValue -Key 'OSCAR_SANDBOX_UI_BRIDGE' -DefaultValue 'enabled').ToLowerInvariant()
        if ((Test-Path -LiteralPath $DisabledMarker) -or $pref -eq 'disabled' -or $env:OSCAR_SANDBOX_SKIP_TASK -eq '1') {
            Write-BridgeStatusJson $null
            return
        }
    } else {
        Remove-Item -LiteralPath $DisabledMarker -Force -ErrorAction SilentlyContinue
    }
    if ($env:OSCAR_SANDBOX_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $AgentTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        try {
            Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'oscar-sandbox\.ps1' -and $_.CommandLine -match 'agent-watch' } |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        } catch {}
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $actionObj = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$SelfScript`" agent-watch" -WorkingDirectory $ScriptRoot
        $triggerBoot = New-ScheduledTaskTrigger -AtStartup
        $triggerKeepAlive = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 8
        $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName $AgentTaskName -Action $actionObj -Trigger @($triggerBoot, $triggerKeepAlive) -Settings $settings -Principal $principal -Force | Out-Null
        Start-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
    }
    Write-BridgeStatusJson $null
    if (-not $AutoInstall) {
        Write-Host 'Enabled 1-click Training Sandbox launch in Guided Walkthrough & Help (?).' -ForegroundColor Green
    }
}

function Disable-UiBridge {
    $markerDir = Split-Path -Parent $DisabledMarker
    if (-not (Test-Path -LiteralPath $markerDir)) { New-Item -ItemType Directory -Path $markerDir -Force | Out-Null }
    [System.IO.File]::WriteAllText($DisabledMarker, "disabled`n", $Utf8NoBom)
    if (Get-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $AgentTaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $AgentTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
    }
    Write-BridgeStatusJson $null
    Write-Host 'Disabled Training Sandbox browser UI bridge.' -ForegroundColor Yellow
}

function Stop-SandboxStack {
    param([string]$Reason = '')
    try { Unregister-ScheduledTask -TaskName 'OSCAR-Sandbox-Expiry' -Confirm:$false -ErrorAction SilentlyContinue } catch {}
    if (Test-Path -LiteralPath $RuntimeDir) {
        $prev = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $ra = Get-RemoteSandboxInfo
            $tlsFiles = Resolve-SandboxTlsFiles
            $env:OSCAR_VERSION = Get-OscarVersion
            $env:OSCAR_TIMEZONE = Get-EnvFileValue -Key 'OSCAR_TIMEZONE' -DefaultValue 'UTC'
            $env:OSCAR_SANDBOX_RUNTIME_DIR = $RuntimeDir
            $env:OSCAR_SANDBOX_TLS_CERT_FILE = $tlsFiles.Cert
            $env:OSCAR_SANDBOX_TLS_KEY_FILE = $tlsFiles.Key
            $env:OSCAR_WEBAUTHN_RP_ID = $ra.Domain
            $downInv = Resolve-SandboxDockerInvocation @('compose', '--project-name', $SandboxProject, '--project-directory', $ScriptRoot, '--file', (Join-Path $ScriptRoot 'compose.sandbox.yaml'), 'down', '-v', '--remove-orphans')
            $downInvSplatArgs = @($downInv.Arguments)
            & $downInv.FilePath @downInvSplatArgs 2>$null | Out-Null
        } catch {} finally {
            $ErrorActionPreference = $prev
        }
    }
    $psRes = Invoke-DockerSafe @('ps', '-aq', '--filter', "label=com.docker.compose.project=$SandboxProject")
    if ($psRes.Output -and $psRes.Output.Trim().Length -gt 0) {
        $containerIds = @($psRes.Output -split '\r?\n' | Where-Object { $_.Trim().Length -gt 0 })
        [void](Invoke-DockerSafe (@('rm', '-f') + $containerIds))
    }
    [void](Invoke-DockerSafe @('volume', 'rm', '-f', 'oscar_sandbox_state', 'oscar_sandbox_pg'))
    [void](Invoke-DockerSafe @('network', 'rm', "${SandboxProject}_sandbox_frontend", "${SandboxProject}_sandbox_database"))
    if (Test-Path -LiteralPath $RuntimeDir) {
        Remove-Item -LiteralPath $RuntimeDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not [string]::IsNullOrWhiteSpace($Reason)) {
        Write-BridgeStatusJson ([ordered]@{
            requestId = ''
            action    = 'stop'
            state     = 'COMPLETED'
            message   = $Reason
        })
    } else {
        Write-BridgeStatusJson $null
    }
}

function Start-SandboxStack {
    if ($Port -lt 1024 -or $Port -gt 65535 -or $Port -eq 443 -or $Port -eq 8443) {
        throw "Sandbox HTTPS port must be between 1024 and 65535 (excluding 443 and 8443)."
    }
    if ($TtlMinutes -lt 5 -or $TtlMinutes -gt 1440) {
        throw "Sandbox -TtlMinutes must be between 5 and 1440."
    }
    $prodPort = [int](Get-EnvFileValue -Key 'OSCAR_HTTPS_PORT' -DefaultValue '443')
    if ($Port -eq $prodPort) {
        throw "Sandbox port ($Port) must not collide with operational OSCAR_HTTPS_PORT ($prodPort)."
    }

    $availMib = Get-AvailableRamMib
    if (-not $AllowLowMemory -and $availMib -lt $MinAvailRamMib) {
        throw "Insufficient free RAM for Training Sandbox (${availMib} MiB available; >= ${MinAvailRamMib} MiB required). Pass -AllowLowMemory to override."
    }

    $ver = Get-OscarVersion
    $imgCheck = Invoke-DockerSafe @('image', 'inspect', "oscar:$ver")
    if ($imgCheck.ExitCode -ne 0) {
        throw "Docker image oscar:$ver is not loaded yet. Run .\oscar.bat init first."
    }

    Stop-SandboxStack

    $secretsDir = Join-Path $RuntimeDir 'secrets'
    $tlsDir = Join-Path $RuntimeDir 'tls'
    New-Item -ItemType Directory -Path $RuntimeDir -Force | Out-Null
    Protect-OscarSecretPath -Path $RuntimeDir -DockerUsersAccess 'RX'
    New-Item -ItemType Directory -Path $secretsDir -Force | Out-Null
    New-Item -ItemType Directory -Path $tlsDir -Force | Out-Null
    Protect-OscarSecretPath -Path $secretsDir -DockerUsersAccess 'RX'
    Protect-OscarSecretPath -Path $tlsDir -DockerUsersAccess 'F'

    [System.IO.File]::WriteAllText((Join-Path $secretsDir 'oscar-db-password.txt'), (New-RandomHex 24) + "`n", $Utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $secretsDir 'postgres-bootstrap-password.txt'), (New-RandomHex 24) + "`n", $Utf8NoBom)

    $printedCreds = ''
    if ($AdminPassword) {
        [System.IO.File]::WriteAllText((Join-Path $secretsDir 'oscar-admin-password.txt'), $AdminPassword + "`n", $Utf8NoBom)
        $printedCreds = '(custom -AdminPassword supplied)'
    } else {
        # Extract existing BasicSecurityRealmConfig PBKDF2 hash from oscar_oscar_state via a tiny read-only oscar container probe
        $awkStdin = 'if [ -f /prod/config.json ]; then awk ''/"objClass":[ \t]*"org\.sensorhub\.impl\.security\.BasicSecurityRealmConfig"/ { f=1 } f && /"password":[ \t]*"/ { sub(/^.*"password":[ \t]*"/, ""); sub(/".*$/, ""); if ($0 != "" && $0 != "__INITIAL_ADMIN_PASSWORD__") { print; exit } }'' /prod/config.json; fi'
        $hashRes = Invoke-DockerSafe -DockerArgs @('run', '--rm', '--memory=256m', '--pids-limit=128', '-i', '-v', 'oscar_oscar_state:/prod:ro', '--user', 'root', '--entrypoint', '/bin/sh', "oscar:$ver") -StdinScript $awkStdin
        $extractedHash = $hashRes.Output
        if ($extractedHash -and $extractedHash.Trim().Length -gt 0) {
            [System.IO.File]::WriteAllText((Join-Path $secretsDir 'oscar-admin-password.txt'), "# PBKDF2_PREENCODED:$($extractedHash.Trim())`n", $Utf8NoBom)
            $printedCreds = '(same credentials & Passkeys as your operational OSCAR site)'
        } else {
            $genPw = "Sandbox-$(New-RandomHex 6)"
            [System.IO.File]::WriteAllText((Join-Path $secretsDir 'oscar-admin-password.txt'), "$genPw`n", $Utf8NoBom)
            $printedCreds = "admin / $genPw"
        }
    }

    # H-9: NEVER copy production tls\server.key into the disposable runtime dir.
    # When operational tls\server.crt + tls\server.key exist, Invoke-SandboxCompose
    # mounts them read-only directly into the unprivileged Nginx gateway container
    # so browsers trust :8444 under the portal's HSTS policy without duplicating
    # key material. Only generate an ephemeral self-signed fallback when absent.
    $tlsFiles = Resolve-SandboxTlsFiles
    if (-not $tlsFiles.UsingHostTls) {
        $rawHostCn = Get-EnvFileValue -Key 'OSCAR_HOSTNAME' -DefaultValue 'localhost'
        $hostCn = ($rawHostCn -replace '[^A-Za-z0-9._:-]', '')
        if ([string]::IsNullOrWhiteSpace($hostCn)) { $hostCn = 'localhost' }
        $parsedIp = $null
        $sanExt = if ([System.Net.IPAddress]::TryParse($hostCn, [ref]$parsedIp)) {
            "IP:$hostCn,DNS:localhost,IP:127.0.0.1"
        } else {
            "DNS:$hostCn,DNS:localhost,IP:127.0.0.1"
        }
        $tlsGen = Invoke-DockerSafe @(
            'run', '--rm', '--memory=256m', '--pids-limit=128', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges',
            '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '0:0',
            '--entrypoint', 'openssl', '--volume', "${tlsDir}:/out", "oscar:$ver",
            'req', '-x509', '-newkey', 'rsa:2048', '-sha256', '-nodes', '-days', '7',
            '-subj', "/CN=$hostCn", '-addext', "subjectAltName=$sanExt",
            '-keyout', '/out/private-key.pem', '-out', '/out/certificate.pem'
        )
        if ($tlsGen.ExitCode -ne 0 -or (-not (Test-Path -LiteralPath (Join-Path $tlsDir 'certificate.pem'))) -or (-not (Test-Path -LiteralPath (Join-Path $tlsDir 'private-key.pem')))) {
            throw 'Failed generating ephemeral self-signed TLS keypair for Training Sandbox.'
        }
        [void](Invoke-DockerSafe @(
            'run', '--rm', '--memory=256m', '--pids-limit=128', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges',
            '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '0:0',
            '--entrypoint', 'chmod', '--volume', "${tlsDir}:/tls", "oscar:$ver",
            '0444', '/tls/certificate.pem', '/tls/private-key.pem'
        ))
    }
    Protect-OscarSecretPath -Path $tlsDir -DockerUsersAccess 'RX'
    Protect-OscarSecretPath -Path $secretsDir -DockerUsersAccess 'RX'

    [void](Invoke-DockerSafe @('volume', 'create', 'oscar_sandbox_state'))
    [void](Invoke-DockerSafe @('volume', 'create', 'oscar_sandbox_pg'))
    [void](Invoke-DockerSafe @('run', '--rm', '--memory=256m', '--pids-limit=128', '-v', 'oscar_sandbox_state:/sb', '--user', 'root', '--entrypoint', '/bin/sh', "oscar:$ver", '-c', 'chown 10001:10001 /sb && chmod 0700 /sb'))
    if (-not $AdminPassword) {
        # Pipe via stdin (ConvertTo-ShellStdin) instead of -c argv: Windows PowerShell 5.1
        # strips inner double quotes from native arguments, which would unquote
        # "/opt/oscar/lib/*" and break SandboxAuthConfigSeeder classpath expansion.
        $seedStdin = @'
set -eu
chown 10001:10001 /sb && chmod 0700 /sb && install -d -m 0700 -o 10001 -g 10001 /sb/.moduledata
if [ -f /prod/.moduledata/oscar-identity.json ]; then
    cp -f /prod/.moduledata/oscar-identity.json /sb/.moduledata/oscar-identity.json
    chown 10001:10001 /sb/.moduledata/oscar-identity.json
    chmod 0600 /sb/.moduledata/oscar-identity.json
fi
if [ -f /prod/config.json ]; then
    java -classpath '/opt/oscar/lib/*' com.botts.impl.service.oscar.sandbox.SandboxAuthConfigSeeder extract /prod/config.json /sb/.moduledata/sandbox-auth-seed.json >/dev/null
    chown 10001:10001 /sb/.moduledata/sandbox-auth-seed.json
    chmod 0600 /sb/.moduledata/sandbox-auth-seed.json
fi
'@
        $seedRes = Invoke-DockerSafe -DockerArgs @('run', '--rm', '--memory=512m', '--pids-limit=256', '-i', '-v', 'oscar_oscar_state:/prod:ro', '-v', 'oscar_sandbox_state:/sb', '--user', 'root', '--entrypoint', '/bin/sh', "oscar:$ver") -StdinScript $seedStdin
        if ($seedRes.ExitCode -ne 0) {
            throw "Failed seeding sanitized sandbox authentication configuration from production state (exit $($seedRes.ExitCode))."
        }
    }

    $utcNow = [DateTime]::UtcNow
    $epochOrigin = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $nowEpoch = [int64][Math]::Floor(($utcNow - $epochOrigin).TotalSeconds)
    $expEpoch = $nowEpoch + ([int64]$TtlMinutes * 60)
    $expUtc = $utcNow.AddMinutes($TtlMinutes).ToString('yyyy-MM-ddTHH:mm:ssZ')
    [System.IO.File]::WriteAllLines(
        (Join-Path $RuntimeDir 'sandbox.meta'),
        @(
            "HTTPS_PORT=$Port",
            "TTL_MINUTES=$TtlMinutes",
            "STARTED_EPOCH=$nowEpoch",
            "EXPIRES_EPOCH=$expEpoch",
            "EXPIRES_AT=$expUtc",
            "INITIAL_TRACK=$Track"
        ),
        $Utf8NoBom
    )

    $env:OSCAR_SANDBOX_PORT = "$Port"
    $env:OSCAR_SANDBOX_TTL_MINUTES = "$TtlMinutes"
    $env:OSCAR_SANDBOX_STARTED_EPOCH_SEC = "$nowEpoch"
    $env:OSCAR_SANDBOX_INITIAL_TRACK = $Track
    Invoke-SandboxCompose @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '180')

    try {
        $expireAtLocal = $utcNow.AddMinutes($TtlMinutes).ToLocalTime()
        if ($expireAtLocal -le (Get-Date).AddSeconds(5)) {
            $expireAtLocal = (Get-Date).AddSeconds(5)
        }
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $taskAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$SelfScript`" stop" -WorkingDirectory $ScriptRoot
        $taskTrigger = New-ScheduledTaskTrigger -Once -At $expireAtLocal
        $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
        $taskPrincipal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName 'OSCAR-Sandbox-Expiry' -Action $taskAction -Trigger $taskTrigger -Settings $taskSettings -Principal $taskPrincipal -Force | Out-Null
    } catch {}
    Write-BridgeStatusJson $null

    $hostName = Get-EnvFileValue -Key 'OSCAR_HOSTNAME' -DefaultValue 'localhost'
    $ra = Get-RemoteSandboxInfo
    Write-Host "`n========================================================================" -ForegroundColor Yellow
    Write-Host "OSCAR $ver - Hands-On Training Sandbox & Guided Academy ACTIVE" -ForegroundColor Green
    Write-Host "========================================================================" -ForegroundColor Yellow
    Write-Host "  Sandbox URL:      https://${hostName}:${Port}"
    if (-not [string]::IsNullOrWhiteSpace($ra.Url)) {
        Write-Host "  Remote Tunnel:    $($ra.Url) (Let's Encrypt + Passkeys)"
    }
    Write-Host "  Credentials:      $printedCreds"
    Write-Host "  Initial Track:    $Track (switchable in-UI: Operator / Supervisor / Admin)"
    Write-Host "  Auto-Flush TTL:   $TtlMinutes minutes ($expUtc)"
    Write-Host "  Isolation:        ZERO mounts to oscar_postgres_data, oscar_oscar_state,"
    Write-Host "                    or Parquet archive (archive.enabled = false)"
    Write-Host "  Stop & Flush:     .\oscar.bat sandbox stop"
    Write-Host "  Extend Session:   .\oscar.bat sandbox extend -Minutes 120"
    Write-Host "========================================================================`n" -ForegroundColor Yellow
}

function Extend-SandboxStack {
    param([int]$AddMinutes = 120)
    if ($AddMinutes -lt 15 -or $AddMinutes -gt 240) {
        throw 'Extend duration must be between 15 and 240 minutes.'
    }
    if (-not (Test-SandboxRunning)) {
        throw 'Training Sandbox is not currently running.'
    }
    $nowEpoch = Get-SandboxNowEpoch
    $curExp = Get-SandboxExpiryEpoch
    $baseExp = if ($null -ne $curExp -and $curExp -gt $nowEpoch) { [int64]$curExp } else { $nowEpoch }
    $newExp = $baseExp + ([int64]$AddMinutes * 60)
    $maxExp = $nowEpoch + (480 * 60)
    if ($newExp -gt $maxExp) { $newExp = $maxExp }

    $metaFile = Join-Path $RuntimeDir 'sandbox.meta'
    $curPort = $Port
    $startedEpoch = $nowEpoch
    $curTrack = $Track
    if (Test-Path -LiteralPath $metaFile) {
        $curPort = [int](Get-EnvFileValue -Key 'HTTPS_PORT' -DefaultValue '8444' -FilePath $metaFile)
        $startedRaw = Get-EnvFileValue -Key 'STARTED_EPOCH' -DefaultValue "$nowEpoch" -FilePath $metaFile
        if ($startedRaw -match '^\d+$') { $startedEpoch = [int64]$startedRaw }
        $curTrack = Get-EnvFileValue -Key 'INITIAL_TRACK' -DefaultValue 'operator' -FilePath $metaFile
    }
    $newTtl = [int][Math]::Max(15, [Math]::Ceiling(($newExp - $startedEpoch) / 60.0))
    $remMin = [int][Math]::Max(1, [Math]::Ceiling(($newExp - $nowEpoch) / 60.0))
    $epochOrigin = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $newExpUtcDt = $epochOrigin.AddSeconds($newExp)
    $newExpUtc = $newExpUtcDt.ToString('yyyy-MM-ddTHH:mm:ssZ')

    New-Item -ItemType Directory -Path $RuntimeDir -Force | Out-Null
    Protect-OscarSecretPath -Path $RuntimeDir -DockerUsersAccess 'RX'
    [System.IO.File]::WriteAllLines(
        $metaFile,
        @(
            "HTTPS_PORT=$curPort",
            "TTL_MINUTES=$newTtl",
            "STARTED_EPOCH=$startedEpoch",
            "EXPIRES_EPOCH=$newExp",
            "EXPIRES_AT=$newExpUtc",
            "INITIAL_TRACK=$curTrack"
        ),
        $Utf8NoBom
    )
    try {
        $expireAtLocal = $newExpUtcDt.ToLocalTime()
        if ($expireAtLocal -le (Get-Date).AddSeconds(5)) {
            $expireAtLocal = (Get-Date).AddSeconds(5)
        }
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $taskAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$SelfScript`" stop" -WorkingDirectory $ScriptRoot
        $taskTrigger = New-ScheduledTaskTrigger -Once -At $expireAtLocal
        $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
        $taskPrincipal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName 'OSCAR-Sandbox-Expiry' -Action $taskAction -Trigger $taskTrigger -Settings $taskSettings -Principal $taskPrincipal -Force | Out-Null
    } catch {}
    $msg = "Extended Training Sandbox session (+$AddMinutes min; $remMin min remaining, expires $newExpUtc, max 8h cap)."
    Write-BridgeStatusJson ([ordered]@{ requestId = ''; action = 'extend'; state = 'COMPLETED'; startedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); message = $msg })
    return $msg
}

if ($env:OSCAR_SANDBOX_TEST_MODE -eq '1') {
    return
}

switch ($Action.ToLowerInvariant()) {
    'start' { Start-SandboxStack }
    'extend' {
        $extMsg = Extend-SandboxStack -AddMinutes $Minutes
        Write-Host $extMsg -ForegroundColor Green
    }
    'reset' { Start-SandboxStack }
    'stop' {
        Stop-SandboxStack
        Write-Host 'OSCAR Training Sandbox stopped and all ephemeral practice volumes were completely flushed.' -ForegroundColor Green
    }
    'status' {
        $running = Test-SandboxRunning
        $ra = Get-RemoteSandboxInfo
        $metaFile = Join-Path $RuntimeDir 'sandbox.meta'
        $p = $Port
        $t = $TtlMinutes
        $exp = ''
        if (Test-Path -LiteralPath $metaFile) {
            $p = [int](Get-EnvFileValue -Key 'HTTPS_PORT' -DefaultValue '8444' -FilePath $metaFile)
            $t = [int](Get-EnvFileValue -Key 'TTL_MINUTES' -DefaultValue '120' -FilePath $metaFile)
            $exp = Get-EnvFileValue -Key 'EXPIRES_AT' -DefaultValue '' -FilePath $metaFile
        }
        if ($Json) {
            $obj = @{
                sandboxRunning = $running
                httpsPort = $p
                ttlMinutes = $t
                expiresAt = $exp
                availableRamMib = (Get-AvailableRamMib)
                remoteSandboxUrl = $ra.Url
            }
            Write-Output ($obj | ConvertTo-Json -Compress)
        } elseif ($running) {
            Write-Host "Training Sandbox: RUNNING on HTTPS port $p (expires: $exp)" -ForegroundColor Green
            if (-not [string]::IsNullOrWhiteSpace($ra.Url)) {
                Write-Host "Remote Sandbox URL: $($ra.Url)" -ForegroundColor Cyan
            }
            $psInv = Resolve-SandboxDockerInvocation @('ps', '--filter', "label=com.docker.compose.project=$SandboxProject", '--format', "table {{.Names}}`t{{.Status}}`t{{.Ports}}")
            $psInvSplatArgs = @($psInv.Arguments)
            & $psInv.FilePath @psInvSplatArgs
        } else {
            Write-Host 'Training Sandbox: STOPPED (0 sandbox containers, 0 sandbox volumes)'
        }
    }
    'enable-ui-bridge' {
        Enable-UiBridge
    }
    'install-agent' {
        Enable-UiBridge -AutoInstall
    }
    'disable-ui-bridge' {
        Disable-UiBridge
    }
    'poll-bridge' {
        Invoke-BridgeTick -StatusOnly
    }
    'agent-watch' {
        Invoke-BridgeWatch
    }
    default {
        Write-Host 'Usage:'
        Write-Host '  .\oscar.bat sandbox start [-Port 8444] [-TtlMinutes 120] [-Track operator|supervisor|administrator]'
        Write-Host '  .\oscar.bat sandbox extend [-Minutes 120]'
        Write-Host '  .\oscar.bat sandbox stop'
        Write-Host '  .\oscar.bat sandbox reset [-Port 8444] [-TtlMinutes 120]'
        Write-Host '  .\oscar.bat sandbox status [-Json]'
        Write-Host '  .\oscar.bat sandbox enable-ui-bridge | disable-ui-bridge'
    }
}
