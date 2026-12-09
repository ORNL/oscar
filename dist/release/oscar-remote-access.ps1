[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Position = 0)]
    [string]$Subcommand = 'help',

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArgs = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    . $RuntimeHelperPath
}

function Resolve-RemoteAccessDockerCommand([string[]]$DockerArgs) {
    if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
        return (Resolve-OscarDockerCommand -DockerArgs $DockerArgs)
    }
    return [pscustomobject]@{
        FilePath    = 'docker'
        Arguments   = @($DockerArgs)
        IsWslNative = $false
    }
}

function Fail([string]$Message) {
    [Console]::Error.WriteLine("ERROR: $Message")
    exit 1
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

function Get-EnvFileValue([string]$FilePath, [string]$Key) {
    if (-not (Test-Path -LiteralPath $FilePath)) { return '' }
    foreach ($line in [System.IO.File]::ReadAllLines($FilePath)) {
        $idx = $line.IndexOf('=')
        if ($idx -gt 0 -and $line.Substring(0, $idx) -ceq $Key) {
            return $line.Substring($idx + 1)
        }
    }
    return ''
}

function Get-RemoteAccessDir {
    $envFile = Join-Path $ScriptRoot '.env'
    $archiveDir = Get-EnvFileValue $envFile 'OSCAR_ARCHIVE_DIR'
    if (-not [string]::IsNullOrWhiteSpace($archiveDir)) {
        $storageRoot = Split-Path -Parent $archiveDir
    } else {
        $parent = Split-Path -Parent $ScriptRoot
        $storageRoot = Join-Path $parent 'oscar-storage'
    }
    return (Join-Path $storageRoot 'remote-access')
}

function Ensure-TunnelImage([string]$OscarVersion, [bool]$ForceRebuild = $false) {
    $ver = if ([string]::IsNullOrWhiteSpace($OscarVersion)) { 'local' } else { $OscarVersion }
    $tag = "oscar-tunnel:$ver"
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $inspectCmd = Resolve-RemoteAccessDockerCommand @('image', 'inspect', $tag)
        $inspectArgs = @($inspectCmd.Arguments)
        & $inspectCmd.FilePath @inspectArgs 2>&1 | Out-Null
        $exists = ($LASTEXITCODE -eq 0)
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($ForceRebuild -or (-not $exists)) {
        Write-Host "Building $tag..."
        Push-Location $ScriptRoot
        $ErrorActionPreference = 'Continue'
        try {
            $dockerfilePath = Join-Path $ScriptRoot 'docker\tunnel\Dockerfile'
            $buildCmd = Resolve-RemoteAccessDockerCommand @('build', '--build-arg', "OSCAR_VERSION=$ver", '--tag', $tag, '--file', $dockerfilePath, $ScriptRoot)
            $buildArgs = @($buildCmd.Arguments)
            & $buildCmd.FilePath @buildArgs
            if ($LASTEXITCODE -ne 0 -and (-not $buildCmd.IsWslNative)) {
                # Non-interactive Windows SSH and SYSTEM Scheduled Task sessions (including the
                # in-app System Update agent) cannot access Docker Desktop's interactive desktop.exe
                # credential helper even when pulling public base images. Retry cleanly with an
                # ephemeral anonymous Docker config and DOCKER_BUILDKIT=0.
                $anonCfgDir = Join-Path ([System.IO.Path]::GetTempPath()) ("oscar-docker-anon-" + [guid]::NewGuid().ToString('N'))
                $prevBuildKit = $env:DOCKER_BUILDKIT
                try {
                    New-Item -ItemType Directory -Force -Path $anonCfgDir | Out-Null
                    [System.IO.File]::WriteAllText((Join-Path $anonCfgDir 'config.json'), '{"credsStore":"","auths":{}}', [System.Text.UTF8Encoding]::new($false))
                    $env:DOCKER_BUILDKIT = '0'
                    Write-Host "Retrying $tag build without interactive Docker Desktop credential helper..."
                    & docker --config $anonCfgDir build --build-arg "OSCAR_VERSION=$ver" --tag $tag --file 'docker/tunnel/Dockerfile' .
                } finally {
                    if ($null -eq $prevBuildKit) {
                        Remove-Item Env:DOCKER_BUILDKIT -ErrorAction SilentlyContinue
                    } else {
                        $env:DOCKER_BUILDKIT = $prevBuildKit
                    }
                    Remove-Item -LiteralPath $anonCfgDir -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            if ($LASTEXITCODE -ne 0) {
                if ($exists) {
                    Write-Warning "Could not rebuild $tag (offline or registry unreachable); retaining existing local tunnel image."
                } else {
                    Fail "Failed to build $tag."
                }
            }
        } finally {
            $ErrorActionPreference = $prevEap
            Pop-Location
        }
    }
}

function Invoke-TunnelCompose([string[]]$ComposeArgs) {
    $raDir = Get-RemoteAccessDir
    $cfgFile = Join-Path $raDir 'tunnel.env'
    if (-not (Test-Path -LiteralPath $cfgFile)) {
        Fail "Remote access is not configured ($cfgFile not found)."
    }
    $envFile = Join-Path $ScriptRoot '.env'
    $saved = @{}
    $keys = @(
        'OSCAR_VERSION', 'OSCAR_TIMEZONE', 'TUNNEL_DOMAIN', 'TUNNEL_SERVICE',
        'TUNNEL_LOGIN_URL', 'TUNNEL_AUTH_KEY_FILE', 'TUNNEL_STATE_DIR',
        'OSCAR_WEBAUTHN_RP_ID', 'OSCAR_SANDBOX_PORT'
    )
    foreach ($k in $keys) {
        if (Test-Path "Env:$k") { $saved[$k] = (Get-Item "Env:$k").Value }
    }

    $ver = Get-EnvFileValue $envFile 'OSCAR_VERSION'
    $tz  = Get-EnvFileValue $envFile 'OSCAR_TIMEZONE'
    $env:OSCAR_VERSION = if ($ver) { $ver } else { 'local' }
    $env:OSCAR_TIMEZONE = if ($tz) { $tz } else { 'UTC' }
    $env:TUNNEL_DOMAIN = Get-EnvFileValue $cfgFile 'TUNNEL_DOMAIN'
    $env:TUNNEL_SERVICE = Get-EnvFileValue $cfgFile 'TUNNEL_SERVICE'
    $loginUrl = Get-EnvFileValue $cfgFile 'TUNNEL_LOGIN_URL'
    $env:TUNNEL_LOGIN_URL = if ($loginUrl) { $loginUrl } else { "https://vpn.$($env:TUNNEL_DOMAIN)" }
    $env:OSCAR_WEBAUTHN_RP_ID = $env:TUNNEL_DOMAIN
    if (-not $env:OSCAR_SANDBOX_PORT) { $env:OSCAR_SANDBOX_PORT = '8444' }

    $keyFile = Get-EnvFileValue $cfgFile 'TUNNEL_AUTH_KEY_FILE'
    if ([string]::IsNullOrWhiteSpace($keyFile)) { $keyFile = Join-Path $raDir 'tunnel-auth-key.txt' }
    if (-not (Test-Path -LiteralPath $keyFile)) {
        [System.IO.File]::WriteAllText($keyFile, '', [System.Text.UTF8Encoding]::new($false))
        Protect-OscarSecretPath -Path $keyFile -DockerUsersAccess 'RX'
    }
    $stateDir = Get-EnvFileValue $cfgFile 'TUNNEL_STATE_DIR'
    if ([string]::IsNullOrWhiteSpace($stateDir)) { $stateDir = Join-Path $raDir 'state' }
    New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    Protect-OscarSecretPath -Path $raDir -DockerUsersAccess 'RX'
    Protect-OscarSecretPath -Path $stateDir -DockerUsersAccess 'F'

    $env:TUNNEL_AUTH_KEY_FILE = $keyFile -replace '\\', '/'
    $env:TUNNEL_STATE_DIR = $stateDir -replace '\\', '/'

    Push-Location $ScriptRoot
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $composeCmd = Resolve-RemoteAccessDockerCommand (@(
            'compose', '--project-name', 'oscar',
            '--project-directory', $ScriptRoot,
            '--env-file', (Join-Path $ScriptRoot '.env'),
            '--file', (Join-Path $ScriptRoot 'compose.yaml'),
            '--file', (Join-Path $ScriptRoot 'compose.tunnel.yaml')
        ) + $ComposeArgs)
        $composeSplatArgs = @($composeCmd.Arguments)
        & $composeCmd.FilePath @composeSplatArgs
        if ($LASTEXITCODE -ne 0) { Fail "Docker Compose tunnel command failed ($LASTEXITCODE)." }
    } finally {
        $ErrorActionPreference = $prevEap
        Pop-Location
        foreach ($k in $keys) {
            if ($saved.ContainsKey($k)) { Set-Item "Env:$k" -Value $saved[$k] }
            else { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
        }
    }
}

if ($env:OSCAR_STORAGE_TEST_MODE -eq '1' -and $env:OSCAR_REMOTE_ACCESS_TEST_ALLOW -ne '1') {
    if ($Subcommand.ToLowerInvariant() -in @('enable', 'configure', 'rotate-key', 'rotate-token', 'disable', 'sync', 'stop-if-enabled')) {
        exit 0
    }
}

switch ($Subcommand.ToLowerInvariant()) {
    { $_ -in @('help', '--help', '-h') } {
        Write-Host @'
OSCAR Remote Access Administration (Headscale / WireGuard Zero-Trust Sidecar)

  .\oscar.bat remote-access enable -Domain <HUB_DOMAIN> -Service <SITE_SLUG> -AuthKeyFile <PATH> [-LoginUrl https://vpn.<HUB_DOMAIN>]
  .\oscar.bat remote-access status
  .\oscar.bat remote-access logs [-Tail 200] [-Follow]
  .\oscar.bat remote-access rotate-key -AuthKeyFile <PATH>
  .\oscar.bat remote-access disable [-PurgeState]
'@
    }
    { $_ -in @('enable', 'configure') } {
        $domain = ''; $service = ''; $keyFile = ''; $loginUrl = ''
        for ($i = 0; $i -lt $RemainingArgs.Count; $i++) {
            switch -Regex ($RemainingArgs[$i]) {
                '^-{1,2}domain$'              { $i++; $domain = $RemainingArgs[$i] }
                '^-{1,2}service$'             { $i++; $service = $RemainingArgs[$i] }
                '^-{1,2}(auth-?key|token)-?file$' { $i++; $keyFile = $RemainingArgs[$i] }
                '^-{1,2}login-?url$'          { $i++; $loginUrl = $RemainingArgs[$i] }
                default                       { Fail "Unknown option for remote-access enable: $($RemainingArgs[$i])" }
            }
        }
        if ([string]::IsNullOrWhiteSpace($domain))  { Fail '-Domain is required.' }
        if ([string]::IsNullOrWhiteSpace($service)) { Fail '-Service is required.' }
        if ([string]::IsNullOrWhiteSpace($keyFile)) { Fail '-AuthKeyFile is required.' }
        if ($domain -notmatch '^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$') { Fail "Invalid domain: $domain" }
        if ($service -notmatch '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$') { Fail "Invalid service slug: $service" }
        if ([string]::IsNullOrWhiteSpace($loginUrl)) { $loginUrl = "https://vpn.$domain" }
        if ($loginUrl -notmatch '^https?://[A-Za-z0-9._:-]+(/.*)?$') { Fail "Invalid -LoginUrl: $loginUrl" }
        if (-not (Test-Path -LiteralPath $keyFile)) { Fail "Auth key file not found: $keyFile" }

        $rawKey = ([System.IO.File]::ReadAllText($keyFile) -replace '[\r\n\s]', '')
        if ([string]::IsNullOrWhiteSpace($rawKey)) { Fail 'Auth key file is empty.' }

        $raDir = Get-RemoteAccessDir
        $stateDir = Join-Path $raDir 'state'
        New-Item -ItemType Directory -Force -Path $raDir | Out-Null
        Protect-OscarSecretPath -Path $raDir -DockerUsersAccess 'RX'
        if (Test-Path -LiteralPath $stateDir) {
            Remove-Item -LiteralPath $stateDir -Recurse -Force
        }
        New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
        Protect-OscarSecretPath -Path $stateDir -DockerUsersAccess 'F'

        $keyDest = Join-Path $raDir 'tunnel-auth-key.txt'
        $cfgDest = Join-Path $raDir 'tunnel.env'

        [System.IO.File]::WriteAllText($keyDest, $rawKey, [System.Text.UTF8Encoding]::new($false))
        Protect-OscarSecretPath -Path $keyDest -DockerUsersAccess 'RX'
        $cfgLines = @(
            "TUNNEL_ENABLED=true",
            "TUNNEL_DOMAIN=$domain",
            "TUNNEL_SERVICE=$service",
            "TUNNEL_LOGIN_URL=$loginUrl",
            "TUNNEL_AUTH_KEY_FILE=$($keyDest -replace '\\', '/')",
            "TUNNEL_STATE_DIR=$($stateDir -replace '\\', '/')"
        )
        [System.IO.File]::WriteAllLines($cfgDest, $cfgLines, [System.Text.UTF8Encoding]::new($false))
        Protect-OscarSecretPath -Path $cfgDest -DockerUsersAccess 'None'

        $ver = Get-EnvFileValue (Join-Path $ScriptRoot '.env') 'OSCAR_VERSION'
        Ensure-TunnelImage $ver $true
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $psCmd = Resolve-RemoteAccessDockerCommand @('ps', '-a', '-q', '--filter', 'name=^/oscar-tunnel-1$')
            $psSplat = @($psCmd.Arguments)
            $existingId = (& $psCmd.FilePath @psSplat 2>$null)
            if ($existingId) {
                $rmCmd = Resolve-RemoteAccessDockerCommand @('rm', '-f', 'oscar-tunnel-1')
                $rmSplat = @($rmCmd.Arguments)
                & $rmCmd.FilePath @rmSplat *> $null
            }
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
        Invoke-TunnelCompose @('up', '--detach', '--force-recreate', '--no-build', 'tunnel')
        $sbScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
        if (Test-Path -LiteralPath $sbScript) {
            try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sbScript poll-bridge *> $null } catch {}
        }
        Write-Host "OSCAR WireGuard Zero-Trust tunnel enabled: https://$service.$domain"
        Write-Host "Practice Sandbox tunnel ready:             https://$service-sandbox.$domain"
    }
    { $_ -in @('rotate-key', 'rotate-token') } {
        $keyFile = ''
        for ($i = 0; $i -lt $RemainingArgs.Count; $i++) {
            if ($RemainingArgs[$i] -match '^-{1,2}(auth-?key|token)-?file$') { $i++; $keyFile = $RemainingArgs[$i] }
            else { Fail "Unknown option: $($RemainingArgs[$i])" }
        }
        if ([string]::IsNullOrWhiteSpace($keyFile) -or -not (Test-Path -LiteralPath $keyFile)) {
            Fail '-AuthKeyFile must point to an existing file.'
        }
        $raDir = Get-RemoteAccessDir
        $cfgFile = Join-Path $raDir 'tunnel.env'
        if (-not (Test-Path -LiteralPath $cfgFile)) { Fail 'Remote access is not configured yet.' }
        # Validate the replacement key before wiping the enrolled node state.
        $rawKey = ([System.IO.File]::ReadAllText($keyFile) -replace '[\r\n\s]', '')
        if ([string]::IsNullOrWhiteSpace($rawKey)) { Fail 'Auth key file is empty.' }
        $stateDir = Join-Path $raDir 'state'
        if (Test-Path -LiteralPath $stateDir) { Remove-Item -LiteralPath $stateDir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
        Protect-OscarSecretPath -Path $raDir -DockerUsersAccess 'RX'
        Protect-OscarSecretPath -Path $stateDir -DockerUsersAccess 'F'

        $rotKeyDest = Join-Path $raDir 'tunnel-auth-key.txt'
        [System.IO.File]::WriteAllText($rotKeyDest, $rawKey, [System.Text.UTF8Encoding]::new($false))
        Protect-OscarSecretPath -Path $rotKeyDest -DockerUsersAccess 'RX'
        if ((Get-EnvFileValue $cfgFile 'TUNNEL_ENABLED') -eq 'true') {
            Invoke-TunnelCompose @('up', '--detach', '--force-recreate', '--no-build', 'tunnel')
        }
        Write-Host 'Rotated WireGuard enrollment key and re-enrolled tunnel.'
    }
    'disable' {
        $purge = $false
        foreach ($arg in $RemainingArgs) {
            if ($arg -match '^-{1,2}purge-?(state|token)$') { $purge = $true }
        }
        $raDir = Get-RemoteAccessDir
        $cfgFile = Join-Path $raDir 'tunnel.env'
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $psCmd = Resolve-RemoteAccessDockerCommand @('ps', '-a', '-q', '--filter', 'name=^/oscar-tunnel-1$')
            $psSplat = @($psCmd.Arguments)
            $existingId = (& $psCmd.FilePath @psSplat 2>$null)
            if ($existingId) {
                $rmCmd = Resolve-RemoteAccessDockerCommand @('rm', '-f', 'oscar-tunnel-1')
                $rmSplat = @($rmCmd.Arguments)
                & $rmCmd.FilePath @rmSplat *> $null
            }
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
        if (Test-Path -LiteralPath $cfgFile) {
            $lines = [System.IO.File]::ReadAllLines($cfgFile) | ForEach-Object {
                if ($_ -match '^TUNNEL_ENABLED=') { 'TUNNEL_ENABLED=false' } else { $_ }
            }
            [System.IO.File]::WriteAllLines($cfgFile, $lines, [System.Text.UTF8Encoding]::new($false))
            if ($purge) {
                Remove-Item -LiteralPath (Join-Path $raDir 'tunnel-auth-key.txt') -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath (Join-Path $raDir 'state') -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        $sbScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
        if (Test-Path -LiteralPath $sbScript) {
            try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sbScript poll-bridge *> $null } catch {}
        }
        Write-Host 'OSCAR WireGuard remote-access tunnel disabled.'
    }
    'status' {
        $raDir = Get-RemoteAccessDir
        $cfgFile = Join-Path $raDir 'tunnel.env'
        if (-not (Test-Path -LiteralPath $cfgFile)) {
            Write-Host 'Remote Access (Headscale/WireGuard): disabled (not configured)'
            exit 0
        }
        $enabled  = Get-EnvFileValue $cfgFile 'TUNNEL_ENABLED'
        $domain   = Get-EnvFileValue $cfgFile 'TUNNEL_DOMAIN'
        $service  = Get-EnvFileValue $cfgFile 'TUNNEL_SERVICE'
        $loginUrl = Get-EnvFileValue $cfgFile 'TUNNEL_LOGIN_URL'
        if ([string]::IsNullOrWhiteSpace($loginUrl)) { $loginUrl = "https://vpn.$domain" }
        Write-Host "Remote Access (Headscale/WireGuard): $enabled"
        Write-Host "Control Plane URL:                   $loginUrl"
        Write-Host "Public Service URL:                  https://$service.$domain"
        Write-Host "Sandbox Service URL:                 https://$service-sandbox.$domain"
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $fmtCmd = Resolve-RemoteAccessDockerCommand @('ps', '--filter', 'name=^/oscar-tunnel-1$', '--format', 'Tunnel Container:                    {{.Names}} ({{.Status}})')
            $fmtSplat = @($fmtCmd.Arguments)
            & $fmtCmd.FilePath @fmtSplat
            $idCmd = Resolve-RemoteAccessDockerCommand @('ps', '-q', '--filter', 'name=^/oscar-tunnel-1$')
            $idSplat = @($idCmd.Arguments)
            $runningId = (& $idCmd.FilePath @idSplat 2>$null)
            if ($runningId) {
                Write-Host 'WireGuard Mesh Status:'
                $execCmd = Resolve-RemoteAccessDockerCommand @('exec', 'oscar-tunnel-1', 'tailscale', '--socket=/tmp/tunnel/tailscaled.sock', 'status')
                $execSplat = @($execCmd.Arguments)
                & $execCmd.FilePath @execSplat 2>$null
            }
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
    }
    'logs' {
        $tail = '200'; $follow = $false
        for ($i = 0; $i -lt $RemainingArgs.Count; $i++) {
            switch -Regex ($RemainingArgs[$i]) {
                '^-{1,2}tail$'       { $i++; $tail = $RemainingArgs[$i] }
                '^-{1,2}(follow|f)$' { $follow = $true }
            }
        }
        $cargs = @('logs', '--tail', $tail)
        if ($follow) { $cargs += '--follow' }
        $cargs += 'tunnel'
        Invoke-TunnelCompose $cargs
    }
    'sync' {
        $rebuild = $false
        foreach ($arg in $RemainingArgs) {
            if ($arg -match '^-{1,2}rebuild$') { $rebuild = $true }
        }
        $raDir = Get-RemoteAccessDir
        $cfgFile = Join-Path $raDir 'tunnel.env'
        if ((Test-Path -LiteralPath $cfgFile) -and (Get-EnvFileValue $cfgFile 'TUNNEL_ENABLED') -eq 'true') {
            $ver = Get-EnvFileValue (Join-Path $ScriptRoot '.env') 'OSCAR_VERSION'
            Ensure-TunnelImage $ver $rebuild
            Invoke-TunnelCompose @('up', '--detach', '--force-recreate', '--no-build', 'tunnel')
        }
        $sbScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
        if (Test-Path -LiteralPath $sbScript) {
            try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sbScript poll-bridge *> $null } catch {}
        }
    }
    'stop-if-enabled' {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $global:LASTEXITCODE = 0
            $psCmd = Resolve-RemoteAccessDockerCommand @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar', '--filter', 'label=com.docker.compose.service=tunnel', '--filter', 'status=running')
            $psSplat = @($psCmd.Arguments)
            $rawIds = @(& $psCmd.FilePath @psSplat 2>$null)
            $psExit = $LASTEXITCODE
            if ($psExit -eq 0) {
                $runningIds = @($rawIds | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' })
                if ($runningIds.Count -gt 0) {
                    $stopCmd = Resolve-RemoteAccessDockerCommand (@('stop') + $runningIds)
                    $stopSplat = @($stopCmd.Arguments)
                    & $stopCmd.FilePath @stopSplat *> $null
                }
            }
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
    }
    default {
        Fail "Unknown remote-access subcommand: $Subcommand"
    }
}
