[CmdletBinding()]
param(
    [ValidateSet('init', 'check', 'host-check', 'prepare-host', 'verify', 'start', 'stop', 'restart', 'status', 'logs', 'support-bundle', 'site-reference', 'refresh-tls', 'reset-admin-password', 'upgrade', 'backup', 'backup-verify', 'restore', 'archive', 'ups', 'host-health', 'host-admin', 'help')]
    [string]$Command = 'help',
    [string]$StorageAction,
    [string]$HoldAction,
    [string]$Hostname,
    [string]$Timezone,
    [ValidateRange(1, 65535)]
    [int]$Port = 443,
    [ValidateSet('self-signed', 'import')]
    [string]$TlsMode = 'self-signed',
    [string]$CertificatePath,
    [string]$PrivateKeyPath,
    [string[]]$TlsSan = @(),
    [switch]$NoAutoNetworkSans,
    [switch]$RotateKey,
    [switch]$AddHostsEntry,
    [switch]$SkipHostsEntry,
    [switch]$NonInteractive,
    [switch]$SkipStart,
    [ValidateSet('disabled', 'single')]
    [string]$BackupMode,
    [string]$BackupDir,
    [ValidateRange(0, 3600)]
    [int]$WaitForBackupSeconds = 1800,
    [ValidateSet('auto', 'existing', 'bundled')]
    [string]$Prerequisites = 'auto',
    [ValidateSet('all', 'oscar', 'postgres', 'gateway')]
    [string]$Service = 'all',
    [ValidateRange(1, 10000)]
    [int]$Tail = 200,
    [switch]$Follow,
    [string]$BackupId,
    [string]$Confirm,
    [string]$Before,
    [string]$RequestedBy,
    [string]$Plan,
    [string]$Token,
    [string]$Generation,
    [Alias('Output', 'OutputPath')]
    [string]$Destination,
    [ValidateSet('html', 'json')]
    [string]$Format = 'html',
    [string]$Lang = 'en',
    [string]$Observation,
    [string]$StoreKey,
    [string]$IdScope,
    [string]$HoldId,
    [string]$Reason,
    [string]$CreatedBy,
    [string]$ReleasedBy,
    [switch]$ConfigureLanHttpsFirewall,
    [switch]$AllowDhcpAddress,
    [ValidateRange(0, 1024)]
    [int]$WslMemoryGb = 0,
    [ValidateRange(0, 512)]
    [int]$WslProcessors = 0,
    [ValidateSet('', 'nat', 'mirrored')]
    [string]$WslNetworkingMode = '',
    [ValidateSet('', 'docker-desktop', 'wsl-native')]
    [string]$Runtime = '',
    [switch]$DryRun,
    [switch]$ForceWslConfig,
    [switch]$SkipWslConfig,
    [switch]$Json,
    [switch]$Strict,
    [string]$User = 'admin',
    [switch]$MustChange,
    [switch]$PasswordStdin,
    [string]$Password,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArgs = @()
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$TlsModeExplicit = $PSBoundParameters.ContainsKey('TlsMode')
$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$MaxDockerInspectJsonBytes = 1048576

$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    . $RuntimeHelperPath
}

function Write-Heading([string]$Text) {
    Write-Host "`n== $Text ==" -ForegroundColor Cyan
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator {
    if (-not (Test-Administrator)) {
        throw 'Run this command from an Administrator PowerShell window.'
    }
}

function Get-OfflineBundleManifestHash {
    $checksumPath = Join-Path $ScriptRoot 'SHA256SUMS'
    if (-not (Test-Path -LiteralPath $checksumPath -PathType Leaf)) { return $null }
    return (Get-FileHash -LiteralPath $checksumPath -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-OfflineBundleVerificationStatus {
    $manifestHash = Get-OfflineBundleManifestHash
    if (-not $manifestHash) { return 'not an offline bundle' }
    $receiptPath = Join-Path $ScriptRoot '.bundle-verified'
    if (-not (Test-Path -LiteralPath $receiptPath -PathType Leaf)) { return 'not verified' }
    $verifiedHash = [IO.File]::ReadAllText($receiptPath).Trim().ToLowerInvariant()
    if ($verifiedHash -ceq $manifestHash) { return 'verified' }
    return 'verification required (bundle changed)'
}

function Initialize-BundleReceiptMethods {
    if ('OscarBundleReceiptNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarBundleReceiptNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool MoveFileEx(string existingName, string newName, uint flags);
}
'@
}

function Write-DurableBundleReceipt([string]$ManifestHash) {
    $receiptPath = Join-Path $ScriptRoot '.bundle-verified'
    $temporaryReceipt = Join-Path $ScriptRoot ('.bundle-verified.tmp.' + [Guid]::NewGuid().ToString('N'))
    try {
        $bytes = $Utf8NoBom.GetBytes("$ManifestHash`n")
        $stream = [IO.FileStream]::new($temporaryReceipt, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough)
        try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
        $existing = Get-Item -LiteralPath $receiptPath -Force -ErrorAction SilentlyContinue
        if ($existing) {
            if ($existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Offline verification receipt is not a regular, non-reparse-point file: $receiptPath"
            }
        }
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            Initialize-BundleReceiptMethods
            $moveFlags = if ($existing) { 0x9 } else { 0x8 }
            if (-not [OscarBundleReceiptNative]::MoveFileEx($temporaryReceipt, $receiptPath, $moveFlags)) {
                $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                throw "Durable offline-verification receipt publication failed (Win32 $code)."
            }
        } else {
            if ($existing) { [IO.File]::Move($temporaryReceipt, $receiptPath, $true) }
            else { [IO.File]::Move($temporaryReceipt, $receiptPath) }
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryReceipt) { Remove-Item -LiteralPath $temporaryReceipt -Force -ErrorAction SilentlyContinue }
    }
}

function Assert-OfflineBundleIntegrity([switch]$Force) {
    $manifestHash = Get-OfflineBundleManifestHash
    if (-not $manifestHash) { return }
    $receiptPath = Join-Path $ScriptRoot '.bundle-verified'
    Write-Heading 'Offline bundle integrity'
    $verifier = Join-Path $ScriptRoot 'verify-bundle.ps1'
    if (-not (Test-Path -LiteralPath $verifier -PathType Leaf)) { throw 'The offline bundle verifier is missing.' }
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $verifier
    if ($LASTEXITCODE -ne 0) { throw 'Offline bundle integrity verification failed.' }
    Write-DurableBundleReceipt $manifestHash
}

function Resolve-SetupDockerCommand([string[]]$DockerArgs) {
    if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
        return (Resolve-OscarDockerCommand -DockerArgs $DockerArgs)
    }
    return [pscustomobject]@{
        FilePath    = 'docker'
        Arguments   = @($DockerArgs)
        IsWslNative = $false
        Runtime     = $null
    }
}

function Invoke-External([string]$Program, [string[]]$Arguments) {
    $execProgram = $Program
    $execArgs = $Arguments
    if ($Program -ceq 'docker') {
        $cmd = Resolve-SetupDockerCommand $Arguments
        if ($cmd.IsWslNative) {
            $execProgram = $cmd.FilePath
            $execArgs = [string[]]$cmd.Arguments
        }
    }
    & $execProgram @execArgs
    if ($LASTEXITCODE -ne 0) {
        throw "$Program exited with code $LASTEXITCODE."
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

function Get-ExternalInputOutput([string]$InputText, [string]$Program, [string[]]$Arguments) {
    $execProgram = $Program
    $execArgs = $Arguments
    if ($Program -ceq 'docker') {
        $cmd = Resolve-SetupDockerCommand $Arguments
        if ($cmd.IsWslNative) {
            $execProgram = $cmd.FilePath
            $execArgs = [string[]]$cmd.Arguments
        }
    }
    $previousErrorPreference = $ErrorActionPreference
    $previousOutputEncoding = $OutputEncoding
    try {
        $ErrorActionPreference = 'Continue'
        $OutputEncoding = $Utf8NoBom
        $output = @($InputText | & $execProgram @execArgs)
        if ($LASTEXITCODE -ne 0) { throw "$Program exited with code $LASTEXITCODE." }
        return $output
    } finally {
        $OutputEncoding = $previousOutputEncoding
        $ErrorActionPreference = $previousErrorPreference
    }
}

function Get-DockerShellInputOutput([string]$InputText, [string[]]$Arguments) {
    if ($Arguments.Count -lt 2 -or $Arguments[0] -cne 'run' -or $Arguments -contains '--interactive' -or $Arguments -contains '-i') {
        throw 'Docker shell-stdin execution requires one noninteractive run argument vector; the helper owns --interactive.'
    }
    $pinned = @('run', '--interactive') + @($Arguments[1..($Arguments.Count - 1)])
    return @(Get-ExternalInputOutput (ConvertTo-ShellStdin $InputText) 'docker' $pinned)
}

function Invoke-ExternalProbe([scriptblock]$Action) {
    $previousErrorPreference = $ErrorActionPreference
    try {
        # Windows PowerShell can promote expected native stderr (such as an
        # image-inspect miss) into a terminating error when Stop is active.
        $ErrorActionPreference = 'SilentlyContinue'
        & $Action *> $null
        return ($LASTEXITCODE -eq 0)
    } finally {
        $ErrorActionPreference = $previousErrorPreference
    }
}

function Invoke-SetupDefragmentWslKernel([bool]$AllowPageCacheFallback = $false) {
    $cmd = Resolve-SetupDockerCommand @('info')
    if (-not $cmd.IsWslNative) { return }
    $distro = if ($cmd.Runtime -and -not [string]::IsNullOrWhiteSpace([string]$cmd.Runtime.WslDistro)) {
        [string]$cmd.Runtime.WslDistro
    } else {
        'OSCAR-Linux'
    }
    $fallbackFlag = if ($AllowPageCacheFallback) { '1' } else { '0' }
    $script = (@"
sysctl -w vm.min_free_kbytes=131072 >/dev/null 2>&1 || true
sysctl -w vm.watermark_scale_factor=200 >/dev/null 2>&1 || true
[ -w /proc/sys/vm/drop_caches ] && echo 2 >/proc/sys/vm/drop_caches 2>/dev/null || true
[ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
if [ "$fallbackFlag" = "1" ]; then
    hi_order=`$(awk '`$4 == "Normal" { n = `$12 + `$13 + `$14 + `$15; has_n = 1 } { t += `$12 + `$13 + `$14 + `$15 } END { print (has_n ? n : t) + 0 }' /proc/buddyinfo 2>/dev/null || echo 16)
    if [ "`${hi_order:-16}" -lt 16 ]; then
        [ -w /proc/sys/vm/drop_caches ] && echo 3 >/proc/sys/vm/drop_caches 2>/dev/null || true
        [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
    fi
fi
"@).Replace("`r`n", "`n") + "`n"
    $previousErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'SilentlyContinue'
        $script | & $cmd.FilePath -d $distro -u root -- sh -s *> $null
    } catch {} finally {
        $ErrorActionPreference = $previousErrorPreference
    }
}

function Sync-SetupWslGuestMemoryMaintenance {
    $cmd = Resolve-SetupDockerCommand @('info')
    if (-not $cmd.IsWslNative) { return }
    $distro = if ($cmd.Runtime -and -not [string]::IsNullOrWhiteSpace([string]$cmd.Runtime.WslDistro)) {
        [string]$cmd.Runtime.WslDistro
    } else {
        'OSCAR-Linux'
    }
    $script = (@'
mkdir -p /etc/sysctl.d /usr/local/sbin /etc/systemd/system
cat >/etc/sysctl.d/99-oscar.conf <<'OSCAR_EOF'
vm.vfs_cache_pressure=200
vm.swappiness=10
vm.min_free_kbytes=131072
vm.watermark_scale_factor=200
OSCAR_EOF
sysctl -p /etc/sysctl.d/99-oscar.conf >/dev/null 2>&1 || true

cat >/usr/local/sbin/oscar-wsl-mem-maintenance <<'OSCAR_EOF'
#!/bin/sh
set -u
sysctl -w vm.vfs_cache_pressure=200 >/dev/null 2>&1 || true
sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
sysctl -w vm.min_free_kbytes=131072 >/dev/null 2>&1 || true
sysctl -w vm.watermark_scale_factor=200 >/dev/null 2>&1 || true
sreclaim_kb=$(awk '/^SReclaimable:/ { print $2 + 0; exit }' /proc/meminfo 2>/dev/null || echo 0)
hi_order=$(awk '$4 == "Normal" { n = $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print (has_n ? n : t) + 0 }' /proc/buddyinfo 2>/dev/null || echo 16)
if [ "${sreclaim_kb:-0}" -gt 2097152 ] || [ "${hi_order:-16}" -lt 16 ]; then
    [ -w /proc/sys/vm/drop_caches ] && echo 2 >/proc/sys/vm/drop_caches 2>/dev/null || true
    [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
fi
exit 0
OSCAR_EOF
chmod 0755 /usr/local/sbin/oscar-wsl-mem-maintenance

cat >/etc/systemd/system/oscar-wsl-mem-maintenance.service <<'OSCAR_EOF'
[Unit]
Description=OSCAR WSL 2 slab reclaim and contiguous-memory compaction

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/oscar-wsl-mem-maintenance
OSCAR_EOF

cat >/etc/systemd/system/oscar-wsl-mem-maintenance.timer <<'OSCAR_EOF'
[Unit]
Description=Run OSCAR WSL 2 slab reclaim and compaction every 15 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
AccuracySec=1min

[Install]
WantedBy=timers.target
OSCAR_EOF

systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable --now oscar-wsl-mem-maintenance.timer >/dev/null 2>&1 || true
'@).Replace("`r`n", "`n") + "`n"
    $previousErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'SilentlyContinue'
        $script | & $cmd.FilePath -d $distro -u root -- sh -s *> $null
    } catch {} finally {
        $ErrorActionPreference = $previousErrorPreference
    }
}

function Test-DockerProbe([string[]]$Arguments) {
    $cmd = Resolve-SetupDockerCommand $Arguments
    $ok = Invoke-ExternalProbe { $cmdSplatArgs = @($cmd.Arguments); & $cmd.FilePath @cmdSplatArgs }
    if ($ok) { return $true }
    # Retry once when wsl.exe returns transport exit code -1 (e.g. Wsl/Service/0x8007274c
    # after heavy multi-GiB image I/O); do not retry normal Docker exit code 1 ("not found").
    if ($cmd.IsWslNative -and $LASTEXITCODE -eq -1) {
        Invoke-SetupDefragmentWslKernel -AllowPageCacheFallback $false
        Start-Sleep -Seconds 2
        return (Invoke-ExternalProbe { $cmdSplatArgs = @($cmd.Arguments); & $cmd.FilePath @cmdSplatArgs })
    }
    return $false
}

function Get-DockerOutput([string[]]$Arguments) {
    $cmd = Resolve-SetupDockerCommand $Arguments
    $previousErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $cmdSplatArgs = @($cmd.Arguments)
        $output = @(& $cmd.FilePath @cmdSplatArgs 2>$null)
        if ($LASTEXITCODE -ne 0) { throw "docker exited with code $LASTEXITCODE." }
        return (($output -join "`n").Trim())
    } finally {
        $ErrorActionPreference = $previousErrorPreference
    }
}

function Test-DockerReady {
    $cmdInfo = Resolve-SetupDockerCommand @('info')
    if ($cmdInfo.IsWslNative) {
        if (-not (Get-Command $cmdInfo.FilePath -ErrorAction SilentlyContinue)) { return $false }
        if (-not (Test-DockerProbe @('compose', 'version'))) { return $false }
        return (Test-DockerProbe @('info'))
    }
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { return $false }
    if (-not (Invoke-ExternalProbe { docker compose version })) { return $false }
    return (Invoke-ExternalProbe { docker info })
}

function Test-WslReady {
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return $false }
    return (Invoke-ExternalProbe { wsl.exe --status })
}

function Test-SessionZeroProcess {
    return ([Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0)
}

function Test-WindowsRebootPending {
    foreach ($registryPath in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')) {
        if (Test-Path -LiteralPath $registryPath) { return $true }
    }
    return $false
}

function Get-BundledWslInstaller([string]$InstallerRoot) {
    $candidates = @(Get-ChildItem -LiteralPath $InstallerRoot -Filter 'wsl*.msi' -Force -ErrorAction SilentlyContinue)
    if ($candidates.Count -ne 1) {
        throw "Expected exactly one allowlisted WSL x64 MSI in $InstallerRoot; found $($candidates.Count)."
    }
    $candidate = $candidates[0]
    if ($candidate.PSIsContainer -or $candidate -isnot [IO.FileInfo] -or
        ($candidate.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
        $candidate.Name -notmatch '^wsl(?:[._-][A-Za-z0-9.-]+)?\.msi$') {
        throw "The WSL installer candidate must be one regular, non-reparse, allowlisted MSI directly in $InstallerRoot."
    }
    return $candidate
}

function Install-BundledPrerequisites {
    Write-Heading 'Docker and WSL prerequisites'
    $installerRoot = Join-Path $ScriptRoot 'installers\windows-x86_64'

    if (-not (Test-WslReady)) {
        # Resolve the single checksum-covered inventory member before enabling any
        # Windows feature. Never execute a lexically first wildcard match.
        $wslInstaller = Get-BundledWslInstaller $installerRoot
        foreach ($feature in @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform')) {
            & dism.exe /Online /Enable-Feature "/FeatureName:$feature" /All /NoRestart | Out-Host
            if ($LASTEXITCODE -notin @(0, 3010)) { throw "Could not enable required Windows feature: $feature" }
        }
        Write-Host "Launching official WSL installer: $($wslInstaller.Name)"
        $process = Start-Process msiexec.exe -ArgumentList @('/i', "`"$($wslInstaller.FullName)`"", '/passive', '/norestart') -Wait -PassThru
        if ($process.ExitCode -notin @(0, 3010)) { throw "WSL installer exited with code $($process.ExitCode)." }
        if ($process.ExitCode -eq 3010 -or -not (Test-WslReady)) { throw 'WSL installation requires a restart. Restart Windows, then run this command again.' }
    }

    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        $dockerInstaller = Join-Path $installerRoot 'Docker Desktop Installer.exe'
        if (-not (Test-Path -LiteralPath $dockerInstaller -PathType Leaf)) {
            throw "Docker is unavailable. Place the official Docker Desktop installer at '$dockerInstaller' and run setup again."
        }
        Write-Host 'Launching the official Docker Desktop installer. Setup will resume when it exits.'
        Write-Host 'The administrator must review and accept the Docker Desktop license in the official installer or application.'
        $dockerInstallArgs = @('install', '--backend=wsl-2', '--no-windows-containers')
        if ($NonInteractive -or (Test-SessionZeroProcess)) {
            $dockerInstallArgs += '--quiet'
        }
        $process = Start-Process -FilePath $dockerInstaller -ArgumentList $dockerInstallArgs -Wait -PassThru
        if ($process.ExitCode -notin @(0, 3010)) { throw "Docker Desktop installer exited with code $($process.ExitCode)." }
        $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $env:Path = "$machinePath;$userPath"
        if ($process.ExitCode -eq 3010 -or (Test-WindowsRebootPending)) {
            throw 'Docker Desktop prerequisite installation requires a Windows restart. Restart Windows, sign in to the interactive desktop session to start Docker Desktop (and accept its license on first launch), then run this command again.'
        }
    }

    if (-not (Test-DockerReady)) {
        if (Test-WindowsRebootPending) {
            throw 'A pending Windows feature restart must complete before Docker Desktop can start. Restart Windows, sign in to the interactive desktop session to start Docker Desktop, then run setup again.'
        }
        if (Test-SessionZeroProcess) {
            throw 'Docker Desktop is installed, but its engine is not running and cannot be started from a non-interactive SSH/service session (Session 0). Sign in to the Windows desktop session, start Docker Desktop (and accept its license on first launch), then run setup again.'
        }
        $dockerDesktop = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
        if (Test-Path -LiteralPath $dockerDesktop) {
            Write-Host 'Starting Docker Desktop and waiting for its engine...'
            Start-Process -FilePath $dockerDesktop | Out-Null
            for ($attempt = 0; $attempt -lt 60; $attempt++) {
                Start-Sleep -Seconds 2
                if (Test-DockerReady) { return }
            }
        }
        throw 'Docker is installed but its engine is not ready. Start Docker Desktop, then run setup again.'
    }
}

function Assert-Docker {
    if (Test-DockerReady) { return }
    $cmdInfo = Resolve-SetupDockerCommand @('info')
    if ($cmdInfo.IsWslNative) {
        $distroName = if ($null -ne $cmdInfo.Runtime) { $cmdInfo.Runtime.WslDistro } else { 'OSCAR-Linux' }
        $wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
        if (Test-Path -LiteralPath $wslExe -PathType Leaf) {
            if (Get-Command Invoke-OscarWslCommand -ErrorAction SilentlyContinue) {
                try { [void](Invoke-OscarWslCommand -WslExe $wslExe -Arguments @('-d', $distroName, '-u', 'root', '--', 'systemctl', 'start', 'docker') -Quiet) } catch {}
            } else {
                $prevPref = $ErrorActionPreference
                try {
                    $ErrorActionPreference = 'Continue'
                    & $wslExe -d $distroName -u root -- systemctl start docker *> $null
                } catch {} finally {
                    $ErrorActionPreference = $prevPref
                }
            }
            $deadline = [DateTime]::UtcNow.AddSeconds(45)
            while ([DateTime]::UtcNow -lt $deadline) {
                if (Test-DockerReady) { return }
                Start-Sleep -Seconds 2
            }
        }
        throw "Headless WSL 2 Docker Engine inside '$distroName' is unavailable. Start it with 'wsl.exe -d $distroName -u root -- systemctl start docker' or check '.\oscar-migrate-wsl.ps1 -Mode status'."
    }
    if ($Prerequisites -eq 'existing') {
        throw "The existing Docker installation is unavailable or not ready. Start Docker and ensure 'docker compose' works, or rerun init with -Prerequisites auto."
    }
    Install-BundledPrerequisites
    if (-not (Test-DockerReady)) { throw 'Docker Engine and Docker Compose are required.' }
}

function Read-RequiredValue([string]$Prompt, [string]$Current) {
    if ($Current) { return $Current.Trim() }
    if ($NonInteractive) { throw "$Prompt is required in non-interactive mode." }
    do { $value = (Read-Host $Prompt).Trim() } until ($value)
    return $value
}

function Test-ValidHostname([string]$Value) {
    $parsedIp = $null
    if ([Net.IPAddress]::TryParse($Value, [ref]$parsedIp)) { return $true }
    return $Value -match '^(?=.{1,253}$)(?!-)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'
}

function Get-OscarNetworkIpAddresses {
    if (-not (Get-Command Get-NetIPAddress -ErrorAction SilentlyContinue)) { return @() }
    return @(Get-NetIPAddress -ErrorAction SilentlyContinue)
}

function Get-OscarTailscaleDnsName {
    $tailscale = Get-Command tailscale.exe -ErrorAction SilentlyContinue
    if (-not $tailscale) { $tailscale = Get-Command tailscale -ErrorAction SilentlyContinue }
    if (-not $tailscale) { return $null }

    try {
        $executable = if ($tailscale.Source) { $tailscale.Source } else { $tailscale.Name }
        $status = ((& $executable status --json 2>$null) -join "`n") | ConvertFrom-Json
        if ($status.Self.DNSName) { return ([string]$status.Self.DNSName) }
    } catch {
        Write-Verbose "Tailscale MagicDNS discovery was unavailable: $($_.Exception.Message)"
    }
    return $null
}

function Get-TlsSubjectAlternativeNames([string]$PrimaryName) {
    $names = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $addName = {
        param([string]$Candidate)
        $Candidate = $Candidate.Trim().TrimEnd('.')
        if (-not (Test-ValidHostname $Candidate)) { throw "Invalid TLS subject alternative name: $Candidate" }
        if ($seen.Add($Candidate)) { $names.Add($Candidate) }
    }

    & $addName $PrimaryName
    foreach ($entry in @($TlsSan)) {
        foreach ($candidate in @($entry -split ',')) {
            if ($candidate.Trim()) { & $addName $candidate }
        }
    }

    if ($TlsMode -eq 'self-signed' -and -not $NoAutoNetworkSans) {
        foreach ($item in @(Get-OscarNetworkIpAddresses | Where-Object {
                $_.AddressState -eq 'Preferred' -and
                $_.InterfaceAlias -notmatch '^(Loopback|vEthernet|Docker|WSL|Default Switch|Teredo|isatap)' })) {
            $parsed = $null
            if (-not [Net.IPAddress]::TryParse($item.IPAddress, [ref]$parsed)) { continue }
            if ([Net.IPAddress]::IsLoopback($parsed) -or $parsed.IsIPv6LinkLocal -or $parsed.IsIPv6Multicast) { continue }
            # Ordinary SLAAC privacy addresses rotate far sooner than the
            # certificate. Tailscale node IPv6 is stable; other site-stable
            # IPv6 addresses can be supplied explicitly with -TlsSan.
            if ($parsed.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6 -and
                $item.InterfaceAlias -notmatch '^Tailscale') { continue }
            if ($parsed.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork -and
                ($item.IPAddress -eq '0.0.0.0' -or $item.IPAddress.StartsWith('169.254.'))) { continue }
            & $addName $item.IPAddress
        }

        $tailscaleDnsName = Get-OscarTailscaleDnsName
        if ($tailscaleDnsName) { & $addName $tailscaleDnsName }
    }

    return @($names)
}

function Get-TlsSanExtension([string[]]$Names) {
    $entries = foreach ($name in $Names) {
        $parsed = $null
        if ([Net.IPAddress]::TryParse($name, [ref]$parsed)) { "IP:$name" } else { "DNS:$name" }
    }
    return [string]::Join(',', $entries)
}

function Format-TlsUrlHost([string]$Name) {
    $parsed = $null
    if ([Net.IPAddress]::TryParse($Name, [ref]$parsed) -and
        $parsed.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) { return "[$Name]" }
    return $Name
}

function Write-ClientAccessInstructions([string[]]$Names) {
    Write-Host "`nOSCAR client URLs covered by this certificate:"
    foreach ($name in $Names) { Write-Host "  https://$(Format-TlsUrlHost $name):$Port/" }
    $trustCertName = 'server.crt'
    $localCaPath = Join-Path $ScriptRoot 'tls\local-ca.crt'
    if ($TlsMode -eq 'self-signed') {
        if (Test-Path -LiteralPath $localCaPath -PathType Leaf) {
            $trustCertName = 'local-ca.crt'
            Write-Host "LAN/Tailscale clients must trust the local Root CA certificate: $localCaPath"
        } else {
            Write-Host "LAN/Tailscale clients must trust the public certificate: $(Join-Path $ScriptRoot 'tls\server.crt')"
        }
    } else {
        Write-Host "LAN/Tailscale clients must trust the imported certificate issuer chain presented by: $(Join-Path $ScriptRoot 'tls\server.crt')"
    }
    $fingerprint = Get-DockerOutput @('run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--workdir', '/', '--user', '0:0', '--entrypoint', 'openssl', '--volume', "$(Join-Path $ScriptRoot 'tls'):/tls:ro", (Get-OscarImage),
        'x509', '-in', "/tls/$trustCertName", '-noout', '-fingerprint', '-sha256')
    Write-Host "Verify before trusting: $fingerprint"
    if ($trustCertName -ceq 'local-ca.crt') {
        Write-Host 'Copy only local-ca.crt to clients; never copy tls\local-ca.key or tls\server.key.'
    } else {
        Write-Host 'Copy only server.crt to clients; never copy tls\server.key.'
    }
    Write-Host 'DNS names must resolve to this host on each client. Direct IP URLs require that IP in the list above.'
    Write-Host "The gateway listens on host interfaces. Permit inbound TCP $Port only from approved LAN/Tailscale clients; permit TCP 80 only when the hostname redirect is required."
}

function Get-ExistingTlsCertificateInfo([string]$TlsDirectory, [string]$Image, [string[]]$RequestedSans = @()) {
    $certInspectScript = @'
if [ ! -f /tls/server.crt ] || [ ! -f /tls/server.key ]; then
    printf 'CERT_PARSE=missing\n'
    exit 0
fi
if ! openssl x509 -in /tls/server.crt -noout >/dev/null 2>&1; then
    printf 'CERT_PARSE=fail\n'
    exit 0
fi
printf 'CERT_PARSE=ok\n'
subject=$(openssl x509 -in /tls/server.crt -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=[[:space:]]*//')
issuer=$(openssl x509 -in /tls/server.crt -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=[[:space:]]*//')
not_after=$(openssl x509 -in /tls/server.crt -noout -enddate 2>/dev/null | sed 's/^notAfter=[[:space:]]*//')
printf 'SUBJECT=%s\n' "$subject"
printf 'ISSUER=%s\n' "$issuer"
printf 'NOT_AFTER=%s\n' "$not_after"
# Treat any certificate with a non-empty issuer that differs from its subject
# (including RFC 5280 SAN-only certificates with an empty Subject DN) as CA-issued.
if [ -n "$issuer" ] && [ "$subject" = "$issuer" ]; then
    printf 'ORIGIN=self-signed\n'
elif [ -f /tls/local-ca.crt ] && openssl verify -CAfile /tls/local-ca.crt /tls/server.crt >/dev/null 2>&1; then
    printf 'ORIGIN=self-signed\n'
elif [ -n "$issuer" ]; then
    printf 'ORIGIN=ca-issued\n'
else
    printf 'ORIGIN=unknown\n'
fi
if openssl x509 -in /tls/server.crt -noout -checkend 0 >/dev/null 2>&1; then
    printf 'EXPIRED=no\n'
else
    printf 'EXPIRED=yes\n'
fi
if openssl x509 -in /tls/server.crt -pubkey -noout >/tmp/cert.pub 2>/dev/null &&
   openssl pkey -in /tls/server.key -pubout >/tmp/key.pub 2>/dev/null &&
   cmp -s /tmp/cert.pub /tmp/key.pub; then
    printf 'KEY_MATCH=yes\n'
else
    printf 'KEY_MATCH=no\n'
fi
missing=''
while [ "$#" -gt 0 ]; do
    san=$1
    shift
    [ -n "$san" ] || continue
    case "$san" in
        *:*) check_flag=-checkip ;;
        *)
            if printf '%s' "$san" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
                check_flag=-checkip
            else
                check_flag=-checkhost
            fi
            ;;
    esac
    res=$(openssl x509 -in /tls/server.crt -noout "$check_flag" "$san" 2>/dev/null || true)
    case "$res" in
        *' does match certificate') ;;
        *)
            if [ -z "$missing" ]; then missing=$san; else missing="$missing,$san"; fi
            ;;
    esac
done
printf 'MISSING_SANS=%s\n' "$missing"
'@
    $sanArgs = @($RequestedSans | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $inspectLines = @(Get-DockerShellInputOutput $certInspectScript (@('run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '0:0', '--entrypoint', 'sh', '--volume', "${TlsDirectory}:/tls:ro", $Image, '-seu', '--') + $sanArgs))
    $parseState = 'fail'
    $origin = 'unknown'
    $expired = $true
    $keyMatch = $false
    $subject = ''
    $issuer = ''
    $notAfter = ''
    $missingSans = @()

    foreach ($inspLine in $inspectLines) {
        $trimmedLine = ([string]$inspLine).TrimEnd([char[]]@([char]13, [char]10))
        $eqIdx = $trimmedLine.IndexOf('=')
        if ($eqIdx -lt 1) { continue }
        $key = $trimmedLine.Substring(0, $eqIdx)
        $val = $trimmedLine.Substring($eqIdx + 1)
        switch -CaseSensitive ($key) {
            'CERT_PARSE' { $parseState = $val }
            'ORIGIN' { $origin = $val }
            'EXPIRED' { $expired = ($val -cne 'no') }
            'KEY_MATCH' { $keyMatch = ($val -ceq 'yes') }
            'SUBJECT' { $subject = $val }
            'ISSUER' { $issuer = $val }
            'NOT_AFTER' { $notAfter = $val }
            'MISSING_SANS' {
                if (-not [string]::IsNullOrWhiteSpace($val)) {
                    $missingSans = @($val -split ',' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                } else {
                    $missingSans = @()
                }
            }
        }
    }

    return [pscustomobject]@{
        ParseOk     = ($parseState -ceq 'ok')
        ParseState  = $parseState
        Origin      = $origin
        Expired     = $expired
        KeyMatch    = $keyMatch
        Subject     = $subject
        Issuer      = $issuer
        NotAfter    = $notAfter
        MissingSans = @($missingSans)
    }
}

function Set-EnvValue([string]$Name, [string]$Value) {
    $envPath = Join-Path $ScriptRoot '.env'
    $lines = if (Test-Path -LiteralPath $envPath) { [IO.File]::ReadAllLines($envPath) } else { [IO.File]::ReadAllLines((Join-Path $ScriptRoot '.env.example')) }
    $replacement = "$Name=$Value"
    $found = $false
    for ($index = 0; $index -lt $lines.Length; $index++) {
        if ($lines[$index] -match "^$([Regex]::Escape($Name))=") { $lines[$index] = $replacement; $found = $true }
    }
    if (-not $found) { $lines += $replacement }
    [IO.File]::WriteAllLines($envPath, $lines, $Utf8NoBom)
}

function Get-ConfiguredEnvValue([string]$Name) {
    $envPath = Join-Path $ScriptRoot '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) { return $null }
    foreach ($line in [IO.File]::ReadAllLines($envPath)) {
        if ($line -match "^$([Regex]::Escape($Name))=(.*)$") { return $Matches[1] }
    }
    return $null
}

function Get-ValidatedBackupMode([switch]$AllowMissing) {
    $envPath = Join-Path $ScriptRoot '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) {
        if ($AllowMissing) { return $null }
        throw 'Deployment .env is missing OSCAR_BACKUP_MODE.'
    }
    $matches = @([IO.File]::ReadAllLines($envPath) | Where-Object { $_.StartsWith('OSCAR_BACKUP_MODE=', [StringComparison]::Ordinal) })
    if ($matches.Count -eq 0 -and $AllowMissing) { return $null }
    if ($matches.Count -ne 1) { throw 'Deployment .env must contain exactly one literal OSCAR_BACKUP_MODE binding.' }
    $value = $matches[0].Substring('OSCAR_BACKUP_MODE='.Length)
    if ($value -cnotin @('disabled', 'single')) {
        throw 'OSCAR_BACKUP_MODE must be the literal lowercase value disabled or single.'
    }
    return $value
}

function Test-FullyQualifiedDeploymentPath([string]$Value) {
    if (-not $Value -or -not [IO.Path]::IsPathRooted($Value)) { return $false }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        # The storage profile relies on local-volume durable rename/flush
        # semantics. Reject UNC roots before setup creates or mutates them.
        return $Value -cmatch '^[A-Za-z]:[\\/]'
    }
    return $Value.StartsWith('/', [StringComparison]::Ordinal)
}

function Assert-UniqueLiteralEnvironmentKeys {
    $envPath = Join-Path $ScriptRoot '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf) -or
        ((Get-Item -LiteralPath $envPath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Deployment .env must be a regular, non-reparse-point file.'
    }
    $lines = [IO.File]::ReadAllLines($envPath)
    $mode = Get-ValidatedBackupMode
    $required = @('OSCAR_VERSION', 'OSCAR_DEPLOYMENT_ID', 'OSCAR_ARCHIVE_DIR', 'OSCAR_BACKUP_MODE')
    if ($mode -ceq 'single') { $required += 'OSCAR_BACKUP_DIR' }
    foreach ($name in $required) {
        $matches = @($lines | Where-Object { $_.StartsWith("$name=", [StringComparison]::Ordinal) })
        if ($matches.Count -ne 1) { throw "Deployment .env must contain exactly one literal $name binding." }
        $value = $matches[0].Substring($name.Length + 1)
        $interpreted = $value.IndexOfAny([char[]]@('$', '#', '"', "'")) -ge 0
        if (-not $value -or $interpreted -or @($value.ToCharArray() | Where-Object { [char]::IsWhiteSpace($_) }).Count -ne 0) {
            throw "Deployment .env contains a Compose-interpreted or nonliteral $name value."
        }
    }
}

function Assert-UpgradeableEnvironmentBindings {
    $envPath = Join-Path $ScriptRoot '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf) -or
        ((Get-Item -LiteralPath $envPath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Deployment .env must be a regular, non-reparse-point file.'
    }
    $lines = [IO.File]::ReadAllLines($envPath)
    foreach ($name in @('OSCAR_VERSION', 'OSCAR_DEPLOYMENT_ID', 'OSCAR_ARCHIVE_DIR', 'OSCAR_BACKUP_DIR', 'OSCAR_WAL_ARCHIVE_DIR', 'OSCAR_BACKUP_MODE')) {
        $matches = @($lines | Where-Object { $_.StartsWith("$name=", [StringComparison]::Ordinal) })
        if ($name -ceq 'OSCAR_VERSION') {
            if ($matches.Count -ne 1) { throw 'Upgrade source .env must contain exactly one literal OSCAR_VERSION binding.' }
        } elseif ($matches.Count -gt 1) {
            throw "Upgrade source .env contains duplicate $name bindings."
        }
        if ($matches.Count -eq 1) {
            $value = $matches[0].Substring($name.Length + 1)
            $interpreted = $value.IndexOfAny([char[]]@('$', '#', '"', "'")) -ge 0
            if (-not $value -or $interpreted -or @($value.ToCharArray() | Where-Object { [char]::IsWhiteSpace($_) }).Count -ne 0) {
                throw "Upgrade source .env contains a Compose-interpreted or nonliteral $name value."
            }
            if ($name -ceq 'OSCAR_BACKUP_MODE' -and $value -cnotin @('disabled', 'single')) {
                throw 'OSCAR_BACKUP_MODE must be the literal lowercase value disabled or single.'
            }
        }
    }
}

function Assert-ManagedEnvironmentBindings {
    Assert-UniqueLiteralEnvironmentKeys
    Assert-CanonicalCredentialBindings
    $pathNames = @('OSCAR_ARCHIVE_DIR')
    if ((Get-ValidatedBackupMode) -ceq 'single') { $pathNames += 'OSCAR_BACKUP_DIR' }
    foreach ($name in $pathNames) {
        $value = Get-ConfiguredEnvValue $name
        if (-not (Test-FullyQualifiedDeploymentPath $value)) { throw "$name must be an absolute stable storage-root path." }
    }
}

function Initialize-UpgradeBackupMode {
    $mode = Get-ValidatedBackupMode -AllowMissing
    if (-not $mode) {
        Set-EnvValue 'OSCAR_BACKUP_MODE' 'single'
        Write-Host 'Normalized the legacy deployment to OSCAR_BACKUP_MODE=single so its existing backup policy is preserved.'
        return 'missing'
    }
    return $mode
}

function Set-RequestedBackupConfiguration([string]$SourceMode, [switch]$Fresh) {
    $targetMode = if ($BackupMode) { $BackupMode } elseif ($Fresh) { 'disabled' } elseif ($SourceMode -ceq 'missing') { 'single' } else { $SourceMode }
    if ($targetMode -cnotin @('disabled', 'single')) { throw 'OSCAR_BACKUP_MODE must be disabled or single.' }
    if ($BackupDir -and $targetMode -cne 'single') { throw '-BackupDir may be used only with -BackupMode single.' }
    if (($Fresh -and $targetMode -ceq 'single') -or ($SourceMode -ceq 'disabled' -and $targetMode -ceq 'single')) {
        if (-not $BackupDir) { throw 'Enabling single-backup mode requires -BackupDir with a safe absolute path that does not overlap the release or archive roots.' }
    }
    if ($BackupDir) {
        if (-not (Test-FullyQualifiedDeploymentPath $BackupDir)) { throw '-BackupDir must be an absolute path on a local volume.' }
        Set-EnvValue 'OSCAR_BACKUP_DIR' ([IO.Path]::GetFullPath($BackupDir))
    }
    Set-EnvValue 'OSCAR_BACKUP_MODE' $targetMode
}

function Assert-UpgradeSourceVersionSupported {
    $sourceVersion = Get-ConfiguredEnvValue 'OSCAR_VERSION'
    $targetVersion = Get-ReleaseVersion
    if ($sourceVersion -ceq 'local' -and $targetVersion -ceq 'local') { return }
    if ($sourceVersion -cmatch '^([0-9]+)\.([0-9]+)\.([0-9]+)(?:-[0-9A-Za-z.-]+)?$' -and [int]$Matches[1] -ge 4) { return }
    $found = if ($sourceVersion) { $sourceVersion } else { 'missing' }
    throw "In-place upgrades to OSCAR $targetVersion require an existing OSCAR 4.0.0 or newer deployment (found $found). Pre-4.0 pilot installations must perform a fresh OSCAR 4.0.0 install ('oscar.bat init'); all future 4.x and 5.x upgrades are supported in place."
}

function Assert-CanonicalCredentialBindings {
    $envPath = Join-Path $ScriptRoot '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf) -or
        ((Get-Item -LiteralPath $envPath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Deployment .env must be a regular file.'
    }
    $lines = [IO.File]::ReadAllLines($envPath)
    $expectedBindings = [ordered]@{
        OSCAR_SECRETS_DIR = './secrets'
        OSCAR_TLS_DIR = './tls'
    }
    if ((Get-ValidatedBackupMode) -ceq 'single') { $expectedBindings['OSCAR_BACKUP_KEY_FILE'] = './secrets/backup-key.txt' }
    foreach ($entry in $expectedBindings.GetEnumerator()) {
        $matches = @($lines | Where-Object { $_ -match "^$([Regex]::Escape($entry.Key))=" })
        $value = if ($matches.Count -eq 1) { $matches[0].Substring($entry.Key.Length + 1) } else { $null }
        if ($matches.Count -ne 1 -or $value -cne $entry.Value) {
            throw "$($entry.Key) must use the canonical supported binding $($entry.Value). Custom credential paths are not supported."
        }
    }
}

function Initialize-StoragePaths {
    # Storage must outlive a versioned release directory. Persist absolute
    # sibling paths in .env so moving to a clean release cannot silently attach
    # empty archive/backup directories.
    $stableRoot = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $ScriptRoot) 'oscar-storage'))
    $entries = ,@('OSCAR_ARCHIVE_DIR', 'archive', @('../oscar-storage/archive'))
    if ((Get-ValidatedBackupMode) -ceq 'single') {
        $entries += ,@('OSCAR_BACKUP_DIR', 'backups', @('../oscar-storage/backups'))
    }
    foreach ($entry in $entries) {
        $name = [string]$entry[0]
        $suffix = [string]$entry[1]
        $defaults = @($entry[2])
        $value = Get-ConfiguredEnvValue $name
        $normalized = if ($value) { $value.Replace('\', '/') } else { '' }
        if (-not $value -or $defaults -contains $normalized) {
            Set-EnvValue $name ([IO.Path]::GetFullPath((Join-Path $stableRoot $suffix)))
        } elseif ([IO.Path]::IsPathRooted($value)) {
            Set-EnvValue $name ([IO.Path]::GetFullPath($value))
        } else {
            throw "$name must be an absolute path. Relative custom storage paths cannot be relocated safely during an upgrade: $value"
        }
    }
}

function Test-ValidDeploymentId([string]$Value) {
    return $Value -cmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

function Initialize-DeploymentIdentity {
    $deploymentId = Get-ConfiguredEnvValue 'OSCAR_DEPLOYMENT_ID'
    if (-not $deploymentId) {
        $deploymentId = [Guid]::NewGuid().ToString('D').ToLowerInvariant()
        Set-EnvValue 'OSCAR_DEPLOYMENT_ID' $deploymentId
    }
    if (-not (Test-ValidDeploymentId $deploymentId)) { throw 'OSCAR_DEPLOYMENT_ID in .env is missing or invalid.' }
    return $deploymentId
}

function Get-VolumeDeploymentLabel([string]$Volume) {
    $record = Get-DockerInspectObject 'volume' $Volume
    return Get-DockerInspectLabel $record $false 'com.botts.oscar.deployment-id'
}

function Write-InitReceipt([string]$DeploymentId, [ValidateSet('INITIALIZING', 'COMPLETE')][string]$State) {
    $receiptPath = Join-Path $ScriptRoot '.oscar-init-state'
    $temporaryPath = "$receiptPath.tmp.$([Guid]::NewGuid().ToString('N'))"
    $content = @(
        'format=oscar-init-state',
        'version=1',
        "deployment_id=$DeploymentId",
        "state=$State"
    ) -join "`n"
    [IO.File]::WriteAllText($temporaryPath, "$content`n", $Utf8NoBom)
    Move-Item -LiteralPath $temporaryPath -Destination $receiptPath -Force
}

function Get-InitReceiptValue([string]$Name) {
    $receiptPath = Join-Path $ScriptRoot '.oscar-init-state'
    if (-not (Test-Path -LiteralPath $receiptPath -PathType Leaf)) { return $null }
    $matches = @([IO.File]::ReadAllLines($receiptPath) | Where-Object { $_ -match "^$([Regex]::Escape($Name))=" })
    if ($matches.Count -ne 1) { return $null }
    return $matches[0].Substring($matches[0].IndexOf('=') + 1)
}

function Assert-InitReceipt {
    $receiptPath = Join-Path $ScriptRoot '.oscar-init-state'
    if (-not (Test-Path -LiteralPath $receiptPath -PathType Leaf) -or (Get-Item -LiteralPath $receiptPath -Force).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        throw 'The OSCAR initialization receipt is missing, is not a regular file, or is a reparse point.'
    }
    $lines = @([IO.File]::ReadAllLines($receiptPath))
    if ($lines.Count -ne 4 -or @($lines | Where-Object { $_ -ceq 'format=oscar-init-state' }).Count -ne 1 -or
        @($lines | Where-Object { $_ -ceq 'version=1' }).Count -ne 1) {
        throw 'The OSCAR initialization receipt format or version is invalid.'
    }
    $deploymentId = Get-InitReceiptValue 'deployment_id'
    $state = Get-InitReceiptValue 'state'
    if (-not (Test-ValidDeploymentId $deploymentId) -or $state -notin @('INITIALIZING', 'COMPLETE')) {
        throw 'The OSCAR initialization receipt identity or state is invalid.'
    }
}

function Assert-DeploymentVolumeOwnership {
    $deploymentId = Get-ConfiguredEnvValue 'OSCAR_DEPLOYMENT_ID'
    if (-not (Test-ValidDeploymentId $deploymentId)) {
        throw 'OSCAR_DEPLOYMENT_ID is missing or invalid in .env.'
    }
    foreach ($volume in @('oscar_oscar_state', 'oscar_postgres_data')) {
        if (-not (Test-DockerProbe @('volume', 'inspect', $volume))) { throw "Required Docker volume is missing: $volume." }
    }
    $stateLabel = Get-VolumeDeploymentLabel 'oscar_oscar_state'
    $postgresLabel = Get-VolumeDeploymentLabel 'oscar_postgres_data'
    if ($stateLabel -ceq $deploymentId -and $postgresLabel -ceq $deploymentId) { return }
    throw 'OSCAR named volumes do not match this deployment identity (missing, mixed, or foreign com.botts.oscar.deployment-id labels). Refusing to attach or mutate them.'
}

function Invoke-FreshInitPreflight {
    $deploymentId = Initialize-DeploymentIdentity
    $stateExists = $false
    foreach ($volume in @('oscar_oscar_state', 'oscar_postgres_data')) {
        if (Test-DockerProbe @('volume', 'inspect', $volume)) { $stateExists = $true }
    }
    $containers = Get-DockerOutput @('ps', '-aq', '--filter', 'label=com.docker.compose.project=oscar')
    if ($containers) { $stateExists = $true }

    $receiptPath = Join-Path $ScriptRoot '.oscar-init-state'
    if (Test-Path -LiteralPath $receiptPath) {
        Assert-InitReceipt
        if ((Get-InitReceiptValue 'deployment_id') -cne $deploymentId) { throw 'The local OSCAR initialization receipt does not match .env.' }
    } elseif ($stateExists) {
        throw 'Existing Docker state for project oscar was found, but this directory did not initialize it. Use upgrade to retain that deployment. On an explicitly disposable test host, stop OSCAR and remove the old oscar project volumes before init.'
    } else {
        Write-InitReceipt $deploymentId 'INITIALIZING'
    }

    if ((Get-InitReceiptValue 'state') -ceq 'COMPLETE') {
        foreach ($volume in @('oscar_oscar_state', 'oscar_postgres_data')) {
            if (-not (Test-DockerProbe @('volume', 'inspect', $volume))) { throw "Initialized OSCAR volume is missing: $volume. Refusing to replace it silently." }
        }
    }
    foreach ($volume in @('oscar_oscar_state', 'oscar_postgres_data')) {
        if (Test-DockerProbe @('volume', 'inspect', $volume)) {
            $label = Get-VolumeDeploymentLabel $volume
            if ($label -cne $deploymentId) { throw "Docker volume $volume belongs to another or unlabelled deployment. Use upgrade, or explicitly reset this disposable test deployment." }
        }
    }
}

function Initialize-FreshDeploymentVolumes {
    Assert-InitReceipt
    $deploymentId = Initialize-DeploymentIdentity
    if ((Get-InitReceiptValue 'deployment_id') -cne $deploymentId) { throw 'The OSCAR initialization receipt does not match .env.' }
    $receiptState = Get-InitReceiptValue 'state'
    if ($receiptState -notin @('INITIALIZING', 'COMPLETE')) { throw 'The OSCAR initialization receipt state is invalid.' }
    if ($receiptState -ceq 'INITIALIZING' -and (Get-Command Stop-ScheduledTask -ErrorAction SilentlyContinue)) {
        # Stop any lingering host bridge tasks from a prior installation before
        # creating fresh oscar_oscar_state so background pollers cannot touch the
        # brand-new volume before Docker's first-mount UID 10001 copy-up.
        foreach ($taskName in @('OSCAR-SandboxAgent', 'OSCAR-UpdateAgent', 'OSCAR-HostAdminAgent', 'OSCAR-ContinualBackup', 'OSCAR-UsbBackupAgent')) {
            try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch {}
        }
    }
    foreach ($volume in @('oscar_oscar_state', 'oscar_postgres_data')) {
        if (-not (Test-DockerProbe @('volume', 'inspect', $volume))) {
            if ($receiptState -cne 'INITIALIZING') { throw "Initialized OSCAR volume is missing: $volume. Refusing to replace it silently." }
            Invoke-External 'docker' @('volume', 'create', '--label', "com.botts.oscar.deployment-id=$deploymentId", $volume)
        }
        if ((Get-VolumeDeploymentLabel $volume) -cne $deploymentId) {
            throw "Docker volume $volume does not belong to this OSCAR initialization."
        }
    }
}

function New-RandomPassword {
    $bytes = New-Object byte[] 32
    $generator = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $generator.GetBytes($bytes) } finally { $generator.Dispose() }
    return [Convert]::ToBase64String($bytes)
}

function Read-AdminPassword {
    $fromEnvironment = [Environment]::GetEnvironmentVariable('OSCAR_SETUP_ADMIN_PASSWORD')
    if ($fromEnvironment) {
        if ($fromEnvironment.Length -lt 14) { throw 'OSCAR_SETUP_ADMIN_PASSWORD must contain at least 14 characters.' }
        return $fromEnvironment
    }
    if ($NonInteractive) { throw 'Set OSCAR_SETUP_ADMIN_PASSWORD for non-interactive initialization.' }
    Write-Host 'The administrator password must contain at least 14 characters. Input is hidden.'
    while ($true) {
        $first = Read-Host 'Initial OSCAR administrator password' -AsSecureString
        $second = Read-Host 'Confirm administrator password' -AsSecureString
        $firstPtr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($first)
        $secondPtr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($second)
        try {
            $firstText = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($firstPtr)
            $secondText = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($secondPtr)
            if ($firstText.Length -lt 14) { Write-Warning 'Use at least 14 characters.'; continue }
            if ($firstText -cne $secondText) { Write-Warning 'Passwords do not match.'; continue }
            return $firstText
        } finally {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($firstPtr)
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($secondPtr)
        }
    }
}

function Write-SecretFile([string]$Path, [string]$Value) {
    if (Test-Path -LiteralPath $Path) { return }
    $bytes = $Utf8NoBom.GetBytes($Value)
    try {
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough)
        try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
    } catch {
        throw "Could not create secret without replacing an existing path: $Path. $($_.Exception.Message)"
    }
}

function Clear-BootstrapAdminSecret([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Deployment credential file is unsafe: $Path"
    }
    [System.IO.File]::WriteAllText($Path, '# CONSUMED_AT_INIT: Initial bootstrap password hashed into OSCAR state; manage accounts in OSCAR Viewer -> Users & Access.', $Utf8NoBom)
}

function Assert-DeploymentPathsSafe {
    $paths = @(
        $ScriptRoot,
        (Join-Path $ScriptRoot 'secrets'),
        (Join-Path $ScriptRoot 'tls'),
        (Join-Path $ScriptRoot 'ups'),
        (Join-Path $ScriptRoot 'host-health'),
        (Join-Path $ScriptRoot 'host-ipc'),
        (Join-Path $ScriptRoot 'host-ipc\usb-backup-control'),
        (Join-Path $ScriptRoot 'host-ipc\sandbox-control'),
        (Join-Path $ScriptRoot 'host-ipc\host-admin-control'),
        (Join-Path $ScriptRoot 'host-ipc\update-control')
    )
    foreach ($path in $paths) {
        $full = [IO.Path]::GetFullPath($path)
        $volume = [IO.Path]::GetPathRoot($full)
        $current = $volume
        foreach ($part in @($full.Substring($volume.Length) -split '[\\/]' | Where-Object { $_ })) {
            $current = Join-Path $current $part
            $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
            if (-not $item) { break }
            if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Deployment directory path is unsafe: $current"
            }
        }
    }
    foreach ($leaf in @(
        (Join-Path $ScriptRoot '.env'),
        (Join-Path $ScriptRoot 'secrets\oscar-admin-password.txt'),
        (Join-Path $ScriptRoot 'secrets\oscar-db-password.txt'),
        (Join-Path $ScriptRoot 'secrets\postgres-bootstrap-password.txt'),
        (Join-Path $ScriptRoot 'secrets\backup-key.txt'),
        (Join-Path $ScriptRoot 'secrets\release-signing-pubkey.pem'),
        (Join-Path $ScriptRoot 'release-signing-pubkey.pem'),
        (Join-Path $ScriptRoot 'tls\server.crt'),
        (Join-Path $ScriptRoot 'tls\server.key'),
        (Join-Path $ScriptRoot 'ups\status.json'),
        (Join-Path $ScriptRoot 'host-health\status.json'))) {
        $item = Get-Item -LiteralPath $leaf -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Deployment credential file is unsafe: $leaf"
        }
    }
}

function Initialize-HostIpcDirectories {
    if (Get-Command Initialize-OscarHostIpcDirectories -ErrorAction SilentlyContinue) {
        [void](Initialize-OscarHostIpcDirectories -DeploymentRoot $ScriptRoot)
        return
    }
    $ipcBase = Join-Path $ScriptRoot 'host-ipc'
    foreach ($sub in @('usb-backup-control', 'sandbox-control', 'host-admin-control', 'update-control', 'update-control\staged')) {
        $full = Join-Path $ipcBase $sub
        if (-not (Test-Path -LiteralPath $full -PathType Container)) {
            New-Item -ItemType Directory -Path $full -Force | Out-Null
        }
    }
}

function Test-DockerUsersGroup {
    return (Invoke-ExternalProbe { net.exe localgroup docker-users })
}

function Set-DeploymentDirectoryAccess([string]$DockerUsersPermission) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $hasDockerUsers = Test-DockerUsersGroup
    foreach ($directory in @((Join-Path $ScriptRoot 'secrets'), (Join-Path $ScriptRoot 'tls'))) {
        $grants = @($directory, '/inheritance:r', '/grant:r', "${identity}:(OI)(CI)F", 'SYSTEM:(OI)(CI)F')
        if ($hasDockerUsers) {
            # Docker Desktop may run as the signed-in user even when OSCAR setup
            # was elevated with a different administrator account. Members of
            # docker-users already control Docker, so this does not grant Docker
            # capability to an otherwise unprivileged account.
            $grants += "docker-users:(OI)(CI)$DockerUsersPermission"
        }
        $grants += '/Q'
        Invoke-External 'icacls.exe' $grants
    }
    foreach ($roDir in @((Join-Path $ScriptRoot 'ups'), (Join-Path $ScriptRoot 'host-health'))) {
        if (Test-Path -LiteralPath $roDir -PathType Container) {
            $roGrants = @($roDir, '/inheritance:r', '/grant:r', "${identity}:(OI)(CI)F", 'SYSTEM:(OI)(CI)F')
            if ($hasDockerUsers) {
                # Container mounts ./ups and ./host-health read-only; grant RX only.
                $roGrants += 'docker-users:(OI)(CI)RX'
            }
            $roGrants += '/Q'
            Invoke-External 'icacls.exe' $roGrants
        }
    }
    $ipcDir = Join-Path $ScriptRoot 'host-ipc'
    if (Test-Path -LiteralPath $ipcDir -PathType Container) {
        $ipcGrants = @($ipcDir, '/inheritance:r', '/grant:r', "${identity}:(OI)(CI)F", 'SYSTEM:(OI)(CI)F', 'Administrators:(OI)(CI)F')
        if ($hasDockerUsers) {
            # Parent directory is RX-only for docker-users so the container cannot rename or swap control subdirectories.
            $ipcGrants += 'docker-users:RX'
        }
        $ipcGrants += '/Q'
        Invoke-External 'icacls.exe' $ipcGrants
        if ($hasDockerUsers) {
            foreach ($ipcSub in @('usb-backup-control', 'sandbox-control', 'host-admin-control', 'update-control')) {
                $subPath = Join-Path $ipcDir $ipcSub
                if (Test-Path -LiteralPath $subPath -PathType Container) {
                    Invoke-External 'icacls.exe' @($subPath, '/inheritance:r', '/grant:r', "${identity}:(OI)(CI)F", 'SYSTEM:(OI)(CI)F', 'Administrators:(OI)(CI)F', 'docker-users:(OI)(CI)M', '/Q')
                }
            }
        }
    }
}

function Enable-SetupDockerFileAccess {
    # Certificate generation writes through a Docker bind mount. Allow the
    # Docker Desktop group to write only while the administrator runs setup;
    # Protect-DeploymentFiles reduces this to read/execute before startup.
    Set-DeploymentDirectoryAccess 'F'
}

function Protect-DeploymentFiles {
    Set-DeploymentDirectoryAccess 'RX'
}

function Get-ReleaseVersion {
    $templatePath = Join-Path $ScriptRoot '.env.example'
    if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) { throw 'The release version file .env.example is missing.' }
    $match = [IO.File]::ReadAllLines($templatePath) | Where-Object { $_ -match '^OSCAR_VERSION=' } | Select-Object -First 1
    if (-not $match -or -not $match.Substring('OSCAR_VERSION='.Length).Trim()) { throw 'OSCAR_VERSION is missing from .env.example.' }
    return $match.Substring('OSCAR_VERSION='.Length).Trim()
}

function Get-OscarImage {
    $envPath = Join-Path $ScriptRoot '.env'
    $version = 'local'
    if (Test-Path -LiteralPath $envPath) {
        $match = [IO.File]::ReadAllLines($envPath) | Where-Object { $_ -match '^OSCAR_VERSION=' } | Select-Object -First 1
        if ($match) { $version = $match.Substring('OSCAR_VERSION='.Length) }
    }
    return "oscar:$version"
}

function Test-ContainerImage([string]$Image) {
    return (Test-DockerProbe @('image', 'inspect', $Image))
}

function Get-RequiredImages {
    return @(Get-ComposeOutput @('config', '--images') | Where-Object { $_ } | Select-Object -Unique)
}

function Assert-DeploymentImagesAvailable {
    $missingImages = @(Get-RequiredImages | Where-Object { -not (Test-ContainerImage $_) })
    if ($missingImages.Count -gt 0) {
        throw "Required container images are unavailable: $($missingImages -join ', '). Run 'oscar init' or 'oscar upgrade'."
    }
}

function Update-BuildContextTimestamps {
    # Gradle 9 reproducible release ZIPs stamp every entry with 1980-02-01 00:00:00.
    # Docker BuildKit's incremental local context transfer (fsutil) skips sending
    # files whose (path, size, mtime, mode) match a previously cached build context,
    # even when --no-cache is passed. Refreshing regular-file mtimes before building
    # guarantees BuildKit transfers this release's exact bytes for same-size HTML/JS/JARs.
    $nowUtc = [DateTime]::UtcNow
    foreach ($relCtx in @('osh-node-oscar', 'docker', 'postgis')) {
        $ctxPath = Join-Path $ScriptRoot $relCtx
        if (-not (Test-Path -LiteralPath $ctxPath -PathType Container)) { continue }
        $ctxDirItem = Get-Item -LiteralPath $ctxPath -Force
        if (($ctxDirItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        Get-ChildItem -LiteralPath $ctxPath -Recurse -File -Force | ForEach-Object {
            if (($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
                if ($_.IsReadOnly) { $_.IsReadOnly = $false }
                $_.LastWriteTimeUtc = $nowUtc
            }
        }
    }
}

function Build-ConnectedDeploymentImages {
    Assert-DeploymentPathsSafe
    Update-BuildContextTimestamps
    $version = Get-ReleaseVersion
    $postgisPlatform = Get-ConfiguredEnvValue 'OSCAR_POSTGIS_PLATFORM'
    if (-not $postgisPlatform) { $postgisPlatform = 'linux/amd64' }
    if ($postgisPlatform -cnotmatch '^linux/(amd64|arm64)$') {
        throw "Unsupported OSCAR_POSTGIS_PLATFORM for a connected build: $postgisPlatform"
    }

    # Compose 5 uses Bake by default. Buildx 0.37.2 on Windows can misclassify
    # an in-context Dockerfile as external and demand a broad fs.read
    # entitlement that `docker compose build` cannot pass. These two explicit
    # builds use only the validated release directories and preserve the same
    # tags, version argument, and PostgreSQL platform as compose.yaml.
    Invoke-External 'docker' @(
        'build', '--build-arg', "OSCAR_VERSION=$version", '--tag', "oscar:$version",
        '--file', (Join-Path $ScriptRoot 'docker\oscar\Dockerfile'), $ScriptRoot)
    $postgisRoot = Join-Path $ScriptRoot 'postgis'
    Invoke-External 'docker' @(
        'build', '--platform', $postgisPlatform, '--build-arg', "OSCAR_VERSION=$version",
        '--tag', "oscar-postgis:$version", '--file', (Join-Path $postgisRoot 'Dockerfile'),
        $postgisRoot)
}

function Prepare-DeploymentImages {
    $requiredImages = @(Get-RequiredImages)
    $offlineArchive = Join-Path $ScriptRoot 'offline-images.tar'
    if (Test-Path -LiteralPath $offlineArchive -PathType Leaf) {
        # A local tag does not authenticate its image bytes. The bundle was
        # checksum-verified for this mutating setup run, so always load its
        # image archive before checking the required inventory.
        Write-Heading 'Importing offline container images'
        Invoke-External 'docker' @('load', '--input', $offlineArchive)
        Invoke-SetupDefragmentWslKernel -AllowPageCacheFallback $true
    } else {
        # Connected releases build both local contexts on every mutating init/
        # upgrade. A matching mutable pre-release tag is not proof that its
        # bytes came from this extracted release (and can otherwise leave an
        # older PostGIS restore helper paired with a newer OSCAR image).
        Write-Heading 'Building deployment images'
        Build-ConnectedDeploymentImages
        Invoke-SetupDefragmentWslKernel -AllowPageCacheFallback $true

        # Recheck the complete inventory after building the two local images.
        # If the pinned gateway tag is already present, pulling it again is
        # unnecessary and can make an otherwise offline-capable upgrade depend
        # on a registry credential helper. Pull only when an image is still
        # missing after the local builds have completed.
        $missingImages = @($requiredImages | Where-Object { -not (Test-ContainerImage $_) })
        if ($missingImages.Count -gt 0) { Invoke-Compose @('pull', 'gateway') }
    }

    $missingImages = @($requiredImages | Where-Object { -not (Test-ContainerImage $_) })
    if ($missingImages.Count -gt 0) { throw "Required container images are unavailable: $($missingImages -join ', ')" }
}

function Initialize-Tls([string]$Name, [string[]]$Names, [switch]$AllowExistingKey) {
    $tlsDirectory = Join-Path $ScriptRoot 'tls'
    $certificate = Join-Path $tlsDirectory 'server.crt'
    $privateKey = Join-Path $tlsDirectory 'server.key'
    $hasCertificate = Test-Path -LiteralPath $certificate
    $hasPrivateKey = Test-Path -LiteralPath $privateKey
    $shouldRotate = [bool]$RotateKey
    $allowKeyOnly = $AllowExistingKey -and ($TlsMode -ceq 'self-signed') -and (-not $shouldRotate)
    if (($hasCertificate -and -not $hasPrivateKey) -or (-not $hasCertificate -and $hasPrivateKey -and -not $allowKeyOnly)) {
        throw 'TLS setup is incomplete. Remove the partial certificate/key pair or provide both files.'
    }

    if ($hasCertificate -and ($TlsMode -eq 'self-signed')) {
        $image = Get-OscarImage
        $certInfo = Get-ExistingTlsCertificateInfo $tlsDirectory $image
        if (-not $certInfo.ParseOk) {
            if ($TlsModeExplicit) {
                Write-Host 'Existing TLS certificate is unreadable; regenerating a new 10-year self-signed certificate per explicit -TlsMode self-signed.'
                Remove-Item -LiteralPath $certificate, $privateKey -Force
                $hasCertificate = $false
                $hasPrivateKey = $false
            } else {
                throw 'Existing TLS certificate could not be parsed. Import a valid CA certificate (-TlsMode import -CertificatePath FILE -PrivateKeyPath FILE) or pass -TlsMode self-signed explicitly to replace it.'
            }
        } elseif ($certInfo.Expired) {
            if ($certInfo.Origin -ceq 'self-signed') {
                Write-Host 'Existing self-signed TLS certificate has expired; regenerating a new 10-year certificate.'
                if ($shouldRotate) {
                    Remove-Item -LiteralPath $certificate, $privateKey -Force
                    $hasPrivateKey = $false
                } else {
                    $existingKeyItem = Get-Item -LiteralPath $privateKey -Force
                    if (($existingKeyItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                        Remove-Item -LiteralPath $certificate, $privateKey -Force
                        $hasPrivateKey = $false
                    } else {
                        if ($existingKeyItem.IsReadOnly) { $existingKeyItem.IsReadOnly = $false }
                        Remove-Item -LiteralPath $certificate -Force
                    }
                }
                $hasCertificate = $false
            } elseif ($TlsModeExplicit) {
                Write-Host 'Existing CA-issued TLS certificate has expired; replacing with a new 10-year self-signed certificate per explicit -TlsMode self-signed.'
                Remove-Item -LiteralPath $certificate, $privateKey -Force
                $hasCertificate = $false
                $hasPrivateKey = $false
            } else {
                $issuerDisplay = if ($certInfo.Issuer) { $certInfo.Issuer } else { 'unknown' }
                $notAfterDisplay = if ($certInfo.NotAfter) { $certInfo.NotAfter } else { 'unknown' }
                throw "Existing CA-issued TLS certificate (issuer: $issuerDisplay, notAfter: $notAfterDisplay) has expired. Refusing to replace it silently with a self-signed certificate. Renew via '-TlsMode import -CertificatePath FILE -PrivateKeyPath FILE' or pass '-TlsMode self-signed' explicitly to revert."
            }
        }
    }

    if (-not $hasCertificate) {
        if ($TlsMode -eq 'import') {
            $sourceCertificate = Read-RequiredValue 'Certificate PEM path' $CertificatePath
            $sourceKey = Read-RequiredValue 'Unencrypted private-key PEM path' $PrivateKeyPath
            foreach ($staleCa in @((Join-Path $tlsDirectory 'local-ca.crt'), (Join-Path $tlsDirectory 'local-ca.key'))) {
                if (Test-Path -LiteralPath $staleCa) { Remove-Item -LiteralPath $staleCa -Force }
            }
            Copy-Item -LiteralPath $sourceCertificate -Destination $certificate
            Copy-Item -LiteralPath $sourceKey -Destination $privateKey
        } else {
            $image = Get-OscarImage
            $sanExt = Get-TlsSanExtension $Names
            $rotateArg = if ($shouldRotate) { 'true' } else { 'false' }
            $tlsGenScript = @'
cn=$1
san_ext=$2
rotate_leaf_key=${3:-false}
reuse_ca=false
if [ -f /out/local-ca.crt ] && [ -f /out/local-ca.key ] \
    && openssl x509 -in /out/local-ca.crt -noout -checkend 86400 >/dev/null 2>&1 \
    && openssl x509 -in /out/local-ca.crt -pubkey -noout >/tmp/ca.pub 2>/dev/null \
    && openssl pkey -in /out/local-ca.key -pubout >/tmp/cakey.pub 2>/dev/null \
    && cmp -s /tmp/ca.pub /tmp/cakey.pub; then
    reuse_ca=true
fi
if [ "$reuse_ca" != true ]; then
    openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 3650 \
        -subj "/CN=OSCAR Local Root CA ($cn)" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -keyout /out/local-ca.key -out /out/local-ca.crt
fi
reuse_leaf_key=false
if [ "$rotate_leaf_key" != true ] && [ -f /out/server.key ] && [ ! -L /out/server.key ] \
    && openssl pkey -in /out/server.key -passin pass: -noout </dev/null >/dev/null 2>&1; then
    reuse_leaf_key=true
fi
if [ "$reuse_leaf_key" = true ]; then
    openssl req -new -key /out/server.key -sha256 -subj "/CN=$cn" \
        -out /tmp/server.csr
else
    rm -f /out/server.key
    openssl req -newkey rsa:3072 -sha256 -nodes -subj "/CN=$cn" \
        -keyout /out/server.key -out /tmp/server.csr
fi
cat >/tmp/leaf.ext <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=${san_ext}
EOF
openssl x509 -req -in /tmp/server.csr -CA /out/local-ca.crt -CAkey /out/local-ca.key \
    -CAcreateserial -CAserial /tmp/local-ca.srl -days 3650 -sha256 \
    -extfile /tmp/leaf.ext -out /out/server.crt
chmod 0644 /out/local-ca.crt
chmod 0600 /out/local-ca.key
'@
            [void](Get-DockerShellInputOutput $tlsGenScript @('run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '0:0', '--entrypoint', 'sh', '--volume', "${tlsDirectory}:/out", $image, '-seu', '--', $Name, $sanExt, $rotateArg))
        }
    }

    $image = Get-OscarImage
    # OpenSSL creates private keys as root with mode 0600. Docker Compose file
    # secrets are consumed by deliberately non-root services, so normalize the
    # container-visible mode after generation or import. The protected Windows
    # parent-directory ACL still limits host access to the administrator and
    # Docker service.
    Invoke-External 'docker' @('run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '0:0', '--entrypoint', 'chmod', '--volume', "${tlsDirectory}:/tls", $image,
        '0444', '/tls/server.crt', '/tls/server.key')
    $keyPairCheck = 'openssl x509 -in /tls/server.crt -pubkey -noout >/tmp/cert.pub && openssl pkey -in /tls/server.key -pubout >/tmp/key.pub && cmp -s /tmp/cert.pub /tmp/key.pub'
    [void](Get-DockerShellInputOutput $keyPairCheck @('run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '0:0', '--entrypoint', 'sh', '--volume', "${tlsDirectory}:/tls:ro", $image, '-seu'))
    foreach ($sanName in $Names) {
        $parsedIp = $null
        $nameCheck = if ([Net.IPAddress]::TryParse($sanName, [ref]$parsedIp)) { '-checkip' } else { '-checkhost' }
        # openssl x509 -checkhost/-checkip exits zero even when its text reports
        # a mismatch. Require its one exact success line for every requested SAN.
        $nameOutput = Get-DockerOutput @('run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/', '--user', '0:0', '--entrypoint', 'openssl', '--volume', "${tlsDirectory}:/tls:ro", $image,
            'x509', '-in', '/tls/server.crt', '-noout', $nameCheck, $sanName)
        $expectedNameOutput = if ($nameCheck -ceq '-checkip') { "IP $sanName does match certificate" } else { "Hostname $sanName does match certificate" }
        if ($nameOutput -cne $expectedNameOutput) { throw "TLS certificate does not match the configured hostname or IP address: $sanName" }
    }
}

function Add-LocalHostsMapping([string]$Name) {
    $parsedIp = $null
    if ([Net.IPAddress]::TryParse($Name, [ref]$parsedIp)) { return }
    $hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $existing = [IO.File]::ReadAllText($hostsPath)
    if ($existing -match "(?m)^\s*127\.0\.0\.1\s+.*\b$([Regex]::Escape($Name))\b") { return }
    [IO.File]::AppendAllText($hostsPath, "`r`n127.0.0.1`t$Name`t# OSCAR setup`r`n", $Utf8NoBom)
}

function Assert-BaseConfigured {
    foreach ($relativePath in @('secrets\oscar-admin-password.txt', 'secrets\oscar-db-password.txt', 'secrets\postgres-bootstrap-password.txt', 'tls\server.crt', 'tls\server.key', '.env')) {
        $path = Join-Path $ScriptRoot $relativePath
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -eq 0) { throw "Missing required setup file: $relativePath" }
    }
}

function Assert-Configured {
    Assert-BaseConfigured
    Assert-ManagedEnvironmentBindings
    if ((Get-ValidatedBackupMode) -ceq 'single') {
        $backupKey = Join-Path $ScriptRoot 'secrets\backup-key.txt'
        if (-not (Test-Path -LiteralPath $backupKey -PathType Leaf) -or (Get-Item -LiteralPath $backupKey).Length -eq 0) {
            throw "Missing required setup file: secrets\backup-key.txt. Run upgrade to initialize $(Get-ReleaseVersion) storage protection."
        }
    }
}

function Invoke-StorageCommand([string]$StorageCommand, [string]$StorageSubcommand) {
    $storageScript = Join-Path $ScriptRoot 'oscar-storage.ps1'
    if (-not (Test-Path -LiteralPath $storageScript -PathType Leaf)) { throw 'The OSCAR storage administration script is missing.' }
    $parameters = [ordered]@{ Command = $StorageCommand }
    if ($StorageCommand -eq 'archive') {
        $parameters.Action = $(if ($StorageSubcommand) { $StorageSubcommand } else { 'status' })
        if ($HoldAction) { $parameters.HoldAction = $HoldAction }
    }
    foreach ($pair in @(
        @('BackupId', $BackupId), @('Confirm', $Confirm), @('Before', $Before), @('RequestedBy', $RequestedBy),
        @('Plan', $Plan), @('Token', $Token), @('Generation', $Generation), @('Destination', $Destination),
        @('Observation', $Observation), @('StoreKey', $StoreKey), @('IdScope', $IdScope),
        @('HoldId', $HoldId), @('Reason', $Reason), @('CreatedBy', $CreatedBy),
        @('ReleasedBy', $ReleasedBy))) {
        if ($pair[1]) { $parameters[$pair[0]] = $pair[1] }
    }
    if ($DryRun) { $parameters['DryRun'] = $true }

    # Windows PowerShell 5.1 rewrites embedded quotes while marshalling native
    # argv. Keep every operator value out of the child process command line:
    # the fixed encoded command reads one bounded Base64/JSON environment
    # envelope, enforces an exact parameter schema, and splats typed values.
    $payload = [ordered]@{ ScriptPath = $storageScript; Parameters = $parameters }
    $payloadJson = $payload | ConvertTo-Json -Compress -Depth 4
    $payloadBase64 = [Convert]::ToBase64String($Utf8NoBom.GetBytes($payloadJson))
    if ($payloadBase64.Length -gt 24576) { throw 'Storage launcher relay payload exceeds its 24576-character bound.' }
    $childCommand = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$relayName = 'OSCAR_STORAGE_RELAY_PAYLOAD'
$encodedPayload = [Environment]::GetEnvironmentVariable($relayName, 'Process')
if ([string]::IsNullOrWhiteSpace($encodedPayload) -or $encodedPayload.Length -gt 24576) { throw 'Storage relay payload is missing or oversized.' }
[Environment]::SetEnvironmentVariable($relayName, $null, 'Process')
$json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encodedPayload))
$payload = $json | ConvertFrom-Json
$rootNames = @($payload.PSObject.Properties.Name | Sort-Object)
if (($rootNames -join '|') -cne 'Parameters|ScriptPath' -or [string]::IsNullOrWhiteSpace([string]$payload.ScriptPath) -or $null -eq $payload.Parameters) {
    throw 'Storage relay payload has an invalid root schema.'
}
$allowed = @('Action','BackupId','Before','Command','Confirm','CreatedBy','Destination','DryRun','Generation','HoldAction','HoldId','IdScope','Observation','Plan','Reason','ReleasedBy','RequestedBy','StoreKey','Token')
$parameters = @{}
foreach ($property in @($payload.Parameters.PSObject.Properties)) {
    if ([string]$property.Name -cnotin $allowed) { throw "Storage relay payload has an unsupported parameter: $($property.Name)" }
    $parameters[[string]$property.Name] = $property.Value
}
if (-not $parameters.ContainsKey('Command')) { throw 'Storage relay payload is missing Command.' }
& ([string]$payload.ScriptPath) @parameters
'@
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childCommand))
    $relayName = 'OSCAR_STORAGE_RELAY_PAYLOAD'
    $previousRelay = [Environment]::GetEnvironmentVariable($relayName, 'Process')
    try {
        [Environment]::SetEnvironmentVariable($relayName, $payloadBase64, 'Process')
        Invoke-External 'powershell.exe' @('-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedCommand)
    } finally {
        [Environment]::SetEnvironmentVariable($relayName, $previousRelay, 'Process')
    }
}

function Clear-ComposeOverrideEnvironment {
    $saved = @{}
    foreach ($name in @(
        'COMPOSE_FILE', 'COMPOSE_PROJECT_NAME', 'COMPOSE_ENV_FILES', 'COMPOSE_PROFILES',
        'OSCAR_VERSION', 'OSCAR_DEPLOYMENT_ID', 'OSCAR_ARCHIVE_DIR', 'OSCAR_BACKUP_MODE', 'OSCAR_BACKUP_DIR',
        'OSCAR_WAL_ARCHIVE_DIR', 'OSCAR_SECRETS_DIR', 'OSCAR_TLS_DIR', 'OSCAR_BACKUP_KEY_FILE',
        'OSCAR_HTTPS_PORT', 'OSCAR_TIMEZONE', 'OSCAR_JAVA_OPTS', 'OSCAR_POSTGIS_PLATFORM')) {
        if (Test-Path -LiteralPath "Env:$name") {
            $saved[$name] = (Get-Item -LiteralPath "Env:$name").Value
            Remove-Item -LiteralPath "Env:$name"
        }
    }
    return $saved
}

function Restore-ComposeOverrideEnvironment([hashtable]$Saved) {
    foreach ($name in $Saved.Keys) { Set-Item -LiteralPath "Env:$name" -Value $Saved[$name] }
}

function Test-ComposeUpHasExplicitServices([string[]]$Arguments) {
    $valueFlags = @('--pull', '--wait-timeout', '--timeout', '-t', '--scale', '--exit-code-from', '--attach', '--no-attach')
    for ($i = 1; $i -lt $Arguments.Count; $i++) {
        $arg = [string]$Arguments[$i]
        if ($arg -ceq '--') {
            return (($i + 1) -lt $Arguments.Count)
        }
        if ($valueFlags -ccontains $arg) {
            $i++
            continue
        }
        if ($arg.StartsWith('-')) {
            continue
        }
        return $true
    }
    return $false
}

function Invoke-Compose([string[]]$Arguments) {
    Assert-DeploymentPathsSafe
    Assert-ManagedEnvironmentBindings
    Push-Location $ScriptRoot
    $saved = Clear-ComposeOverrideEnvironment
    $tunnelEnvKeys = @('OSCAR_WEBAUTHN_RP_ID', 'TUNNEL_DOMAIN', 'TUNNEL_SERVICE', 'TUNNEL_LOGIN_URL', 'TUNNEL_AUTH_KEY_FILE', 'TUNNEL_STATE_DIR')
    $savedTunnelEnv = @{}
    foreach ($k in $tunnelEnvKeys) {
        if (Test-Path -LiteralPath "Env:$k") {
            $savedTunnelEnv[$k] = (Get-Item -LiteralPath "Env:$k").Value
            Remove-Item -LiteralPath "Env:$k"
        }
    }
    try {
        $tunnelRpId = ''
        $tunnelEnabled = ''
        $tunnelDomain = ''
        $tunnelService = ''
        $tunnelLoginUrl = ''
        $tunnelAuthKeyFile = ''
        $tunnelStateDir = ''
        $archiveDir = Get-ConfiguredEnvValue 'OSCAR_ARCHIVE_DIR'
        $storageRoot = if (-not [string]::IsNullOrWhiteSpace($archiveDir)) { Split-Path -Parent $archiveDir } else { Join-Path (Split-Path -Parent $ScriptRoot) 'oscar-storage' }
        $remoteAccessDir = Join-Path $storageRoot 'remote-access'
        $tunnelEnv = Join-Path $remoteAccessDir 'tunnel.env'
        if (Test-Path -LiteralPath $tunnelEnv) {
            foreach ($line in [System.IO.File]::ReadAllLines($tunnelEnv)) {
                if ($line -cmatch '^TUNNEL_ENABLED=(.*)$') { $tunnelEnabled = $Matches[1].Trim() }
                elseif ($line -cmatch '^TUNNEL_DOMAIN=(.*)$') { $tunnelDomain = $Matches[1].Trim() }
                elseif ($line -cmatch '^TUNNEL_SERVICE=(.*)$') { $tunnelService = $Matches[1].Trim() }
                elseif ($line -cmatch '^TUNNEL_LOGIN_URL=(.*)$') { $tunnelLoginUrl = $Matches[1].Trim() }
                elseif ($line -cmatch '^TUNNEL_AUTH_KEY_FILE=(.*)$') { $tunnelAuthKeyFile = $Matches[1].Trim() }
                elseif ($line -cmatch '^TUNNEL_STATE_DIR=(.*)$') { $tunnelStateDir = $Matches[1].Trim() }
            }
            if ($tunnelEnabled -ceq 'true' -and -not [string]::IsNullOrWhiteSpace($tunnelDomain)) {
                $tunnelRpId = $tunnelDomain
            }
        }
        $env:OSCAR_WEBAUTHN_RP_ID = $tunnelRpId
        $composePrefix = @(
            'compose', '--project-name', 'oscar', '--env-file', (Join-Path $ScriptRoot '.env'),
            '--file', (Join-Path $ScriptRoot 'compose.yaml'))
        $effectiveArgs = @($Arguments)
        $tunnelComposeFile = Join-Path $ScriptRoot 'compose.tunnel.yaml'
        # Include compose.tunnel.yaml on `compose up` when Remote Access is enabled so Docker Compose
        # recognizes oscar-tunnel-1 without warning that it is an orphan, while targeting only core
        # services so tunnel startup/failure remains isolated inside oscar-remote-access.ps1 sync
        # and genuine unexpected orphan containers are still reported.
        if ($tunnelEnabled -ceq 'true' -and $effectiveArgs.Count -gt 0 -and $effectiveArgs[0] -ceq 'up' -and
            (Test-Path -LiteralPath $tunnelComposeFile -PathType Leaf) -and
            -not [string]::IsNullOrWhiteSpace($tunnelDomain) -and -not [string]::IsNullOrWhiteSpace($tunnelService)) {
            if ([string]::IsNullOrWhiteSpace($tunnelLoginUrl)) { $tunnelLoginUrl = "https://vpn.$tunnelDomain" }
            if ([string]::IsNullOrWhiteSpace($tunnelAuthKeyFile)) { $tunnelAuthKeyFile = Join-Path $remoteAccessDir 'tunnel-auth-key.txt' }
            if ([string]::IsNullOrWhiteSpace($tunnelStateDir)) { $tunnelStateDir = Join-Path $remoteAccessDir 'state' }
            $env:TUNNEL_DOMAIN = $tunnelDomain
            $env:TUNNEL_SERVICE = $tunnelService
            $env:TUNNEL_LOGIN_URL = $tunnelLoginUrl
            $env:TUNNEL_AUTH_KEY_FILE = $tunnelAuthKeyFile -replace '\\', '/'
            $env:TUNNEL_STATE_DIR = $tunnelStateDir -replace '\\', '/'
            $composePrefix += @('--file', $tunnelComposeFile)
            if (-not (Test-ComposeUpHasExplicitServices $effectiveArgs)) {
                $effectiveArgs += @('postgres', 'oscar', 'gateway')
            }
        }
        Invoke-External 'docker' ($composePrefix + $effectiveArgs)
    } finally {
        foreach ($k in $tunnelEnvKeys) {
            if ($savedTunnelEnv.ContainsKey($k)) {
                Set-Item -LiteralPath "Env:$k" -Value $savedTunnelEnv[$k]
            } else {
                Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue
            }
        }
        Restore-ComposeOverrideEnvironment $saved
        Pop-Location
    }
}

function Invoke-RemoteAccessSubcommand([string[]]$Arguments, [bool]$IgnoreErrors = $false) {
    if ($env:OSCAR_STORAGE_TEST_MODE -eq '1' -and $env:OSCAR_REMOTE_ACCESS_TEST_ALLOW -ne '1') {
        return
    }
    $remoteAccessScript = Join-Path $ScriptRoot 'oscar-remote-access.ps1'
    if (-not (Test-Path -LiteralPath $remoteAccessScript)) {
        return
    }
    if ($IgnoreErrors) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $remoteAccessScript @Arguments *> $null
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } else {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $remoteAccessScript @Arguments
    }
}

function Invoke-RpmProxySubcommand([string[]]$Arguments, [bool]$IgnoreErrors = $false) {
    if ($env:OSCAR_STORAGE_TEST_MODE -eq '1' -and $env:OSCAR_RPM_PROXY_TEST_ALLOW -ne '1') {
        return
    }
    $rpmProxyScript = Join-Path $ScriptRoot 'oscar-rpm-proxy.ps1'
    if (-not (Test-Path -LiteralPath $rpmProxyScript)) {
        return
    }
    if ($IgnoreErrors) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $rpmProxyScript @Arguments *> $null
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } else {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $rpmProxyScript @Arguments
    }
}

function Invoke-UpsSubcommand([string[]]$Arguments, [bool]$IgnoreErrors = $false) {
    if ($env:OSCAR_STORAGE_TEST_MODE -eq '1' -and $env:OSCAR_UPS_TEST_ALLOW -ne '1') {
        return
    }
    $upsScript = Join-Path $ScriptRoot 'oscar-ups.ps1'
    if (-not (Test-Path -LiteralPath $upsScript)) {
        return
    }
    if ($IgnoreErrors) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $upsScript @Arguments *> $null
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } else {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $upsScript @Arguments
    }
}

function Invoke-HostHealthSubcommand([string[]]$Arguments, [bool]$IgnoreErrors = $false) {
    if ($env:OSCAR_STORAGE_TEST_MODE -eq '1' -and $env:OSCAR_HOST_HEALTH_TEST_ALLOW -ne '1') {
        return
    }
    $hhScript = Join-Path $ScriptRoot 'oscar-host-health.ps1'
    if (-not (Test-Path -LiteralPath $hhScript)) {
        return
    }
    if ($IgnoreErrors) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hhScript @Arguments *> $null
            $global:LASTEXITCODE = 0
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } else {
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $hhScript @Arguments
    }
}

function Stop-ApplicationTierOrdered {
    # Compose does not reverse depends_on for stop/restart. A single
    # multi-service stop signals every container concurrently, which can take
    # PostgreSQL away while OSCAR is still draining writers. Preserve the
    # service stop_grace_period deadlines while enforcing dependency order.
    Invoke-RemoteAccessSubcommand @('stop-if-enabled') $true
    Invoke-Compose @('stop', 'gateway')
    Invoke-Compose @('stop', 'oscar')
}

function Stop-RemainingProjectContainers {
    if ($env:OSCAR_STORAGE_TEST_MODE -eq '1' -and $env:OSCAR_STOP_PROJECT_SWEEP_TEST_ALLOW -ne '1') {
        return
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        $psCmd = Resolve-SetupDockerCommand @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar', '--filter', 'status=running')
        $psCmdSplatArgs = @($psCmd.Arguments)
        $rawIds = @(& $psCmd.FilePath @psCmdSplatArgs 2>$null)
        $psExit = $LASTEXITCODE
        if ($psExit -eq 0) {
            $remaining = @($rawIds | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' })
            if ($remaining.Count -gt 0) {
                $stopCmd = Resolve-SetupDockerCommand (@('stop') + $remaining)
                $stopCmdSplatArgs = @($stopCmd.Arguments)
                & $stopCmd.FilePath @stopCmdSplatArgs *> $null
            }
        }
        $global:LASTEXITCODE = 0
    } catch {
        # Best-effort sweep after ordered Compose shutdown.
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Stop-DeploymentOrdered {
    Stop-ApplicationTierOrdered
    Invoke-Compose @('stop', 'postgres')
    Stop-RemainingProjectContainers
}

function Get-ComposeOutput([string[]]$Arguments) {
    Assert-DeploymentPathsSafe
    Assert-ManagedEnvironmentBindings
    Push-Location $ScriptRoot
    $saved = Clear-ComposeOverrideEnvironment
    try {
        $pinned = @(
            'compose', '--project-name', 'oscar', '--env-file', (Join-Path $ScriptRoot '.env'),
            '--file', (Join-Path $ScriptRoot 'compose.yaml')) + $Arguments
        $cmd = Resolve-SetupDockerCommand $pinned
        $composeRes = Invoke-OscarResolvedDockerCommand -ResolvedCommand $cmd -ThrowOnNonZero -ErrorMessagePrefix 'docker compose exited'
        return @($composeRes.Output)
    } finally {
        Restore-ComposeOverrideEnvironment $saved
        Pop-Location
    }
}

function Get-ComposeInputOutput([string]$InputText, [string[]]$Arguments) {
    Assert-DeploymentPathsSafe
    Assert-ManagedEnvironmentBindings
    Push-Location $ScriptRoot
    $saved = Clear-ComposeOverrideEnvironment
    $previousErrorPreference = $ErrorActionPreference
    $previousOutputEncoding = $OutputEncoding
    try {
        $ErrorActionPreference = 'Continue'
        $OutputEncoding = $Utf8NoBom
        $pinned = @(
            'compose', '--project-name', 'oscar', '--env-file', (Join-Path $ScriptRoot '.env'),
            '--file', (Join-Path $ScriptRoot 'compose.yaml')) + $Arguments
        $cmd = Resolve-SetupDockerCommand $pinned
        $output = if ($cmd.IsWslNative) {
            $cmdSplatArgs = @($cmd.Arguments)
            @($InputText | & $cmd.FilePath @cmdSplatArgs)
        } else {
            @($InputText | & docker @pinned)
        }
        if ($LASTEXITCODE -ne 0) { throw "docker compose exited with code $LASTEXITCODE." }
        return $output
    } finally {
        $OutputEncoding = $previousOutputEncoding
        $ErrorActionPreference = $previousErrorPreference
        Restore-ComposeOverrideEnvironment $saved
        Pop-Location
    }
}

function Get-ComposeShellInputOutput([string]$InputText, [string[]]$Arguments) {
    return @(Get-ComposeInputOutput (ConvertTo-ShellStdin $InputText) $Arguments)
}

function ConvertFrom-DockerInspectJson([string[]]$Lines, [ValidateSet('image', 'volume')][string]$Kind, [string]$Name) {
    $rawJson = $Lines -join "`n"
    $byteCount = $Utf8NoBom.GetByteCount($rawJson)
    if ($byteCount -gt $MaxDockerInspectJsonBytes) {
        throw "Docker returned oversized $Kind inspection data for: $Name"
    }
    $json = $rawJson.Trim()
    if (-not $json) { throw "Docker returned no $Kind inspection data for: $Name" }
    try { $parsed = $json | ConvertFrom-Json }
    catch { throw "Docker returned invalid JSON while inspecting ${Kind}: $Name" }
    # Windows PowerShell 5.1 emits a top-level JSON array as one Object[]
    # pipeline object. Assign first, then enumerate exactly once so PS5 and
    # modern PowerShell enforce the same single-record contract.
    $records = @($parsed)
    if ($records.Count -ne 1) { throw "Docker did not return exactly one $Kind inspection record for: $Name" }
    $record = $records[0]
    if ($Kind -ceq 'volume') {
        $actualName = [string](Get-DockerInspectProperty $record 'Name')
        if ($actualName -cne $Name) { throw "Docker volume inspection identity mismatch for: $Name" }
    } else {
        $imageId = [string](Get-DockerInspectProperty $record 'Id')
        if ($imageId -cnotmatch '^sha256:[0-9a-f]{64}$') { throw "Docker image inspection returned an invalid immutable ID for: $Name" }
    }
    return $record
}

function Get-DockerInspectObject([ValidateSet('image', 'volume')][string]$Kind, [string]$Name) {
    if (-not $Name -or $Name.Length -gt 512 -or $Name -match '[\x00-\x20]') {
        throw "Invalid Docker $Kind inspection name."
    }
    $output = @(Get-DockerOutput @($Kind, 'inspect', $Name))
    return ConvertFrom-DockerInspectJson $output $Kind $Name
}

function Get-DockerInspectProperty([object]$Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-DockerInspectLabel([object]$Record, [bool]$Image, [string]$Key) {
    $labelOwner = $Record
    if ($Image) {
        $labelOwner = Get-DockerInspectProperty $Record 'Config'
        if ($null -eq $labelOwner) { throw 'Docker image inspection omitted Config metadata.' }
    }
    $labels = Get-DockerInspectProperty $labelOwner 'Labels'
    if ($null -eq $labels) { return '' }
    $value = Get-DockerInspectProperty $labels $Key
    if ($null -eq $value) { return '' }
    $text = [string]$value
    if ($text.Length -gt 4096 -or $text -match '[\x00-\x1f]') { throw "Docker inspection returned an invalid label value: $Key" }
    return $text
}

function Get-DockerImageLabel([string]$Image, [string]$Key) {
    $record = Get-DockerInspectObject 'image' $Image
    return Get-DockerInspectLabel $record $true $Key
}

function Get-DockerVolumeCreatedAt([string]$Volume) {
    $record = Get-DockerInspectObject 'volume' $Volume
    $createdValue = Get-DockerInspectProperty $record 'CreatedAt'
    $createdAt = if ($createdValue -is [DateTime]) {
        $createdValue.ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture).Replace('+00:00', 'Z')
    } else { [string]$createdValue }
    if (-not $createdAt -or $createdAt.Length -gt 128 -or $createdAt -notmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T') {
        throw "Docker volume inspection returned an invalid creation identity for: $Volume"
    }
    return $createdAt
}

function Invoke-BootstrapSql([string]$Sql) {
    if ([string]::IsNullOrWhiteSpace($Sql) -or $Utf8NoBom.GetByteCount($Sql) -gt 65536 -or $Sql.IndexOf([char]0) -ge 0) {
        throw 'Bootstrap SQL must be nonempty, NUL-free, and at most 65536 UTF-8 bytes.'
    }
    # Stream both the credential wrapper and SQL over stdin. The quoted,
    # per-call delimiter makes psql consume SQL from its own heredoc without
    # exposing a password or forwarding executable text in a native argv.
    $normalizedSql = $Sql.Replace("`r`n", "`n").Replace("`r", "`n").TrimEnd([char[]]@([char]10))
    do { $delimiter = 'OSCAR_SQL_' + [Guid]::NewGuid().ToString('N') }
    while ($normalizedSql -match "(?m)^$([Regex]::Escape($delimiter))$")
    $wrapper = 'PGPASSWORD=$(dd if=/run/secrets/postgres_bootstrap_password bs=4096 status=none); export PGPASSWORD; exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis --tuples-only --no-align --file=-'
    $shellInput = "$wrapper <<'$delimiter'`n$normalizedSql`n$delimiter"
    $output = Get-ComposeShellInputOutput $shellInput @('exec', '-T', 'postgres', 'sh', '-seu')
    return (($output -join "`n").Trim())
}

function Enable-StorageDatabaseFeatures {
    Invoke-BootstrapSql 'CREATE EXTENSION IF NOT EXISTS pg_stat_statements;' | Out-Null
    $checksums = Invoke-BootstrapSql 'SHOW data_checksums;'
    if ($checksums -cne 'on') {
        Write-Warning "PostgreSQL data checksums are disabled. OSCAR $(Get-ReleaseVersion) enables them on fresh databases; rebuild this test/production database before relying on checksum protection."
    }
}

function Complete-PendingFreshInit {
    $receiptPath = Join-Path $ScriptRoot '.oscar-init-state'
    if (-not (Test-Path -LiteralPath $receiptPath)) { return }
    Assert-InitReceipt
    $deploymentId = Initialize-DeploymentIdentity
    if ((Get-InitReceiptValue 'deployment_id') -cne $deploymentId) { throw 'The OSCAR initialization receipt does not match .env.' }
    if ((Get-InitReceiptValue 'state') -cne 'INITIALIZING') { return }

    foreach ($volume in @('oscar_oscar_state', 'oscar_postgres_data')) {
        if (-not (Test-DockerProbe @('volume', 'inspect', $volume))) { throw "Fresh initialization did not create required Docker volume: $volume" }
        $label = Get-VolumeDeploymentLabel $volume
        if ($label -cne $deploymentId) { throw "Docker volume $volume does not belong to this OSCAR initialization." }
    }

    $expectedVersion = Get-ReleaseVersion
    if ((Invoke-BootstrapSql 'SHOW data_checksums;') -cne 'on') { throw "Fresh OSCAR $expectedVersion initialization requires PostgreSQL data checksums." }
    $markerCheck = @'
marker="${PGDATA:?PGDATA is required}/.oscar-data-checksum-init"
test -f "$marker" && test ! -L "$marker"
test "$(wc -l <"$marker" | tr -d "[:space:]")" = 4
test "$(grep -Fxc format=oscar-storage-profile "$marker")" = 1
test "$(grep -Fxc "version=$1" "$marker")" = 1
test "$(grep -Fxc data_checksums=on "$marker")" = 1
test "$(grep -Ec '^initialized_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$marker")" = 1
'@
    # With sh -s, arguments after the options begin at $1; $0 remains the
    # shell name. Pass the expected release directly because markerCheck reads $1.
    [void](Get-ComposeShellInputOutput $markerCheck @('exec', '-T', 'postgres', 'sh', '-seu', $expectedVersion))
    $configCheck = @'
config=/var/lib/oscar/config.json
test -f "$config" && test ! -L "$config"
grep -Fq '"objClass": "com.botts.impl.service.dailyfile.DailyFileJournalServiceConfig"' "$config"
grep -Fq '"objClass": "org.sensorhub.impl.datastore.postgis.database.OscarTieredObsSystemDatabaseConfig"' "$config"
grep -Fq '"frameRetentionCount": 5' "$config"
'@
    $configReady = $false
    for ($attempt = 1; $attempt -le 30; $attempt++) {
        try {
            [void](Get-ComposeShellInputOutput $configCheck @('exec', '-T', 'oscar', 'sh', '-seu'))
            $configReady = $true
        } catch { $configReady = $false }
        if ($configReady) { break }
        if ($attempt -lt 30) { Start-Sleep -Seconds 1 }
    }
    if (-not $configReady) { throw "The saved OSCAR configuration does not contain the complete $expectedVersion storage profile after 30 seconds." }
    $imageLabel = Get-DockerImageLabel (Get-OscarImage) 'org.opencontainers.image.version'
    if ($imageLabel -cne $expectedVersion) { throw "The selected OSCAR image is not labeled $expectedVersion (received: $(if ($imageLabel) { $imageLabel } else { 'missing' }))." }
    $postgresImage = @(Get-RequiredImages | Where-Object { $_ -match '(^|/)oscar-postgis:' } | Select-Object -First 1)
    if ($postgresImage.Count -ne 1) { throw 'The Compose model does not identify exactly one OSCAR PostGIS image.' }
    $postgresLabel = Get-DockerImageLabel $postgresImage[0] 'org.opencontainers.image.version'
    $postgresProfile = Get-DockerImageLabel $postgresImage[0] 'com.botts.oscar.storage-profile'
    if ($postgresLabel -cne $expectedVersion -or $postgresProfile -cne $expectedVersion) { throw "The selected PostGIS image does not carry the OSCAR $expectedVersion storage-profile labels." }
    Write-InitReceipt $deploymentId 'COMPLETE'
}

function Get-ConfiguredEndpoint {
    $hostnameValue = 'oscar.local'
    $portValue = '443'
    $envPath = Join-Path $ScriptRoot '.env'
    if (Test-Path -LiteralPath $envPath -PathType Leaf) {
        foreach ($line in [IO.File]::ReadAllLines($envPath)) {
            if ($line -match '^OSCAR_HOSTNAME=(.*)$' -and $Matches[1]) { $hostnameValue = $Matches[1] }
            if ($line -match '^OSCAR_HTTPS_PORT=(.*)$' -and $Matches[1]) { $portValue = $Matches[1] }
        }
    }
    return "https://${hostnameValue}:$portValue/admin/"
}

function Export-SiteReference {
    $fmt = if ([string]::IsNullOrWhiteSpace($Format)) { 'html' } else { $Format.Trim().ToLowerInvariant() }
    if ($fmt -notin @('html', 'json')) {
        throw '-Format must be html or json.'
    }
    $langCode = if ([string]::IsNullOrWhiteSpace($Lang)) { 'en' } else { $Lang.Trim() }
    if ($langCode -cnotmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})?$') {
        throw "Invalid -Lang code: $langCode"
    }

    Assert-Docker
    Assert-Configured
    Assert-DeploymentPathsSafe

    $imageRef = Get-OscarImage
    if (-not (Test-ContainerImage $imageRef)) {
        throw "Required OSCAR image is not available locally: $imageRef"
    }
    $releaseVer = ''
    try { $releaseVer = Get-ReleaseVersion } catch { $releaseVer = '' }

    $tsCompact = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ', [Globalization.CultureInfo]::InvariantCulture)
    $scriptRootFull = [IO.Path]::GetFullPath($ScriptRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if ([string]::IsNullOrWhiteSpace($Destination)) {
        $defaultDir = Split-Path -Parent $scriptRootFull
        if ([string]::IsNullOrWhiteSpace($defaultDir)) { $defaultDir = [IO.Path]::GetTempPath() }
        $targetPath = [IO.Path]::GetFullPath((Join-Path $defaultDir "oscar-site-reference-$langCode-$tsCompact.$fmt"))
    } elseif (Test-Path -LiteralPath $Destination -PathType Container) {
        $targetPath = [IO.Path]::GetFullPath((Join-Path $Destination "oscar-site-reference-$langCode-$tsCompact.$fmt"))
    } else {
        $targetPath = [IO.Path]::GetFullPath($Destination)
    }

    if ((Test-Path -LiteralPath (Join-Path $ScriptRoot 'SHA256SUMS') -PathType Leaf) -and
        ($targetPath.Equals($scriptRootFull, [StringComparison]::OrdinalIgnoreCase) -or
         $targetPath.StartsWith($scriptRootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase))) {
        throw 'Choose a -Destination path outside the offline bundle directory so SHA256SUMS verification remains intact.'
    }
    $targetParent = Split-Path -Parent $targetPath
    if ($targetParent -and -not (Test-Path -LiteralPath $targetParent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $targetParent | Out-Null
    }
    $existingTarget = Get-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue
    if ($existingTarget -and ($existingTarget.PSIsContainer -or ($existingTarget.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Site reference output path must be a regular non-reparse file path: $targetPath"
    }

    Write-Heading 'Generating zero-secret Site Architecture & Network Reference'

    $dockerArgs = New-Object System.Collections.Generic.List[string]
    foreach ($tok in @(
        'run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges',
        '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--workdir', '/tmp', '--entrypoint', 'java',
        '--volume', 'oscar_oscar_state:/var/lib/oscar:ro'
    )) { [void]$dockerArgs.Add($tok) }

    $cliArgs = New-Object System.Collections.Generic.List[string]
    foreach ($tok in @(
        '-Xms32m', '-Xmx256m', '-Djava.io.tmpdir=/tmp',
        '-cp', '/opt/oscar/lib/*',
        'com.botts.impl.service.oscar.admin.siteref.SiteReferenceCli',
        '--config', '/var/lib/oscar/config.json',
        '--format', $fmt,
        '--lang', $langCode
    )) { [void]$cliArgs.Add($tok) }

    if (-not [string]::IsNullOrWhiteSpace($releaseVer)) {
        [void]$cliArgs.Add('--version')
        [void]$cliArgs.Add($releaseVer)
    }

    $hhDir = Join-Path $ScriptRoot 'host-health'
    $hhItem = Get-Item -LiteralPath $hhDir -Force -ErrorAction SilentlyContinue
    if ($hhItem -and $hhItem.PSIsContainer -and ($hhItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        [void]$dockerArgs.Add('--volume')
        [void]$dockerArgs.Add("${hhDir}:/run/oscar-host-health:ro")
        [void]$cliArgs.Add('--host-health')
        [void]$cliArgs.Add('/run/oscar-host-health/status.json')
    }
    $upsDir = Join-Path $ScriptRoot 'ups'
    $upsItem = Get-Item -LiteralPath $upsDir -Force -ErrorAction SilentlyContinue
    if ($upsItem -and $upsItem.PSIsContainer -and ($upsItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        [void]$dockerArgs.Add('--volume')
        [void]$dockerArgs.Add("${upsDir}:/run/oscar-ups:ro")
        [void]$cliArgs.Add('--ups-status')
        [void]$cliArgs.Add('/run/oscar-ups/status.json')
    }
    $tlsDir = Join-Path $ScriptRoot 'tls'
    $tlsCert = Join-Path $tlsDir 'server.crt'
    $tlsCertItem = Get-Item -LiteralPath $tlsCert -Force -ErrorAction SilentlyContinue
    if ($tlsCertItem -and -not $tlsCertItem.PSIsContainer -and ($tlsCertItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        [void]$dockerArgs.Add('--volume')
        [void]$dockerArgs.Add("${tlsCert}:/tls/server.crt:ro")
        [void]$cliArgs.Add('--tls-cert')
        [void]$cliArgs.Add('/tls/server.crt')
    }

    [void]$dockerArgs.Add($imageRef)
    foreach ($tok in $cliArgs) { [void]$dockerArgs.Add($tok) }

    $resolved = Resolve-SetupDockerCommand ($dockerArgs.ToArray())
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $resolved.FilePath
    $quotedArgs = @($resolved.Arguments | ForEach-Object {
        $s = [string]$_
        if ($s.Length -eq 0) { '""' }
        elseif ($s -notmatch '[\s"]') { $s }
        else { '"' + ($s -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }
    })
    $psi.Arguments = ($quotedArgs -join ' ')
    $psi.WorkingDirectory = $ScriptRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $Utf8NoBom
    $psi.StandardErrorEncoding = $Utf8NoBom

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $stdoutText = ''
    $stderrText = ''
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $stdoutText = $outTask.Result
        $stderrText = $errTask.Result
        if ($proc.ExitCode -ne 0) {
            throw "Site reference generation failed (exit $($proc.ExitCode)): $($stderrText.Trim())"
        }
    } finally {
        $proc.Dispose()
    }

    if ([string]::IsNullOrWhiteSpace($stdoutText)) {
        throw 'Site Architecture & Network Reference output was empty.'
    }
    $tmpFile = Join-Path $targetParent ('.oscar-site-reference-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($tmpFile, $stdoutText, $Utf8NoBom)
        Move-Item -LiteralPath $tmpFile -Destination $targetPath -Force
    } finally {
        if (Test-Path -LiteralPath $tmpFile) {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host "Site Architecture & Network Reference written to: $targetPath" -ForegroundColor Green
    Write-Host 'Redaction status: verified zero secrets (credentials, passwords, tokens, private keys, and RTSP userinfo excluded).'
}

function Export-HostSupportBundle([int]$EffectiveTail, [bool]$ExplicitDestination) {
    if ($EffectiveTail -lt 1 -or $EffectiveTail -gt 10000) {
        throw '-Tail must be between 1 and 10000.'
    }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $tsCompact = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ', [Globalization.CultureInfo]::InvariantCulture)
    $generatedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $scriptRootFull = [IO.Path]::GetFullPath($ScriptRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)

    if ([string]::IsNullOrWhiteSpace($Destination)) {
        $defaultDir = Split-Path -Parent $scriptRootFull
        if ([string]::IsNullOrWhiteSpace($defaultDir)) { $defaultDir = [IO.Path]::GetTempPath() }
        $targetZip = [IO.Path]::GetFullPath((Join-Path $defaultDir "oscar-host-support-$tsCompact.zip"))
    } elseif (Test-Path -LiteralPath $Destination -PathType Container) {
        $targetZip = [IO.Path]::GetFullPath((Join-Path $Destination "oscar-host-support-$tsCompact.zip"))
    } else {
        $targetZip = [IO.Path]::GetFullPath($Destination)
    }

    if ((Test-Path -LiteralPath (Join-Path $ScriptRoot 'SHA256SUMS') -PathType Leaf) -and
        ($targetZip.Equals($scriptRootFull, [StringComparison]::OrdinalIgnoreCase) -or
         $targetZip.StartsWith($scriptRootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase))) {
        throw 'Choose a -Destination path outside the offline bundle directory so SHA256SUMS verification remains intact.'
    }

    $targetParent = Split-Path -Parent $targetZip
    if ($targetParent -and -not (Test-Path -LiteralPath $targetParent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $targetParent | Out-Null
    }
    $existingTarget = Get-Item -LiteralPath $targetZip -Force -ErrorAction SilentlyContinue
    if ($existingTarget -and ($existingTarget.PSIsContainer -or ($existingTarget.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
        throw "Support bundle output path must be a regular non-reparse file path: $targetZip"
    }

    Write-Heading 'Collecting OSCAR host support bundle'

    $redacted = '[REDACTED]'
    $redactedSecretFile = '[REDACTED_SECRET_FILE]'
    $redactedPrivateKey = '[REDACTED_PRIVATE_KEY]'
    $maxZipBytes = 25 * 1024 * 1024

    $safeKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($k in @('cookiename', 'keyalias', 'idprovidertype', 'authmethod', 'securecookie')) { [void]$safeKeys.Add($k) }

    $secretFileKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($k in @('passwordfile', 'secretfile', 'privatekeyfile', 'keystorepath', 'truststorepath')) { [void]$secretFileKeys.Add($k) }

    $sensitiveExact = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($k in @(
        'password', 'passwd', 'pwd', 'secret', 'token', 'accesstoken', 'access_token',
        'refreshtoken', 'refresh_token', 'idtoken', 'id_token', 'apikey', 'api_key',
        'authorization', 'cookie', 'cookies', 'set-cookie', 'sessioncookie', 'oscar_session',
        'jsessionid', 'privatekey', 'private_key', 'passphrase', 'credentials',
        'clientsecret', 'client_secret', 'keystorepassword', 'truststorepassword', 'hmac'
    )) { [void]$sensitiveExact.Add($k) }

    $pemRegex = [regex]::new('-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----')
    $uriRegex = [regex]::new('((?:jdbc:)?[a-zA-Z][a-zA-Z0-9+.-]*://)([^/@\s"''<>]+)@')
    $authHdrRegex = [regex]::new('(?i)(\bAuthorization\s*[:=]\s*(?:Basic|Bearer|Digest|Token)\s+)([^\s,;"'']+)')
    $authSchemeRegex = [regex]::new('(?i)\b(Bearer|Basic)\s+([A-Za-z0-9._~+/=-]{12,})')
    $cookieHdrRegex = [regex]::new('(?i)(\b(?:Cookie|Set-Cookie)\s*:\s*)([A-Za-z0-9._-]+)=([^;\s"'',]+)((?:\s*;\s*[A-Za-z0-9._-]+=[^;\s"'',]+)*)')
    $cookiePairRegex = [regex]::new('([A-Za-z0-9._-]+)=([^;\s"'',]+)')
    $sessionRegex = [regex]::new('(?i)\b(OSCAR_SESSION|JSESSIONID)\s*=\s*([^;\s"'',]+)')
    $queryRegex = [regex]::new('(?i)([?&](?:password|passwd|pwd|token|access_token|refresh_token|api_key|apikey|secret|auth|session|sig|signature)=)([^&\s"''#]+)')
    $kvRegex = [regex]::new('(?i)("?\b(?:password|passwd|pwd|secret|api[_-]?key|(?:(?:access|refresh|id|auth|session|csrf|api)[_-]?)?token|private[_-]?key|passphrase|db_password|admin_password)\b"?\s*[:=]\s*)("[^"]*"|''[^'']*''|[^\s,;}\]\"]+)')
    $emailRegex = [regex]::new('\b([A-Za-z0-9._%+-])[A-Za-z0-9._%+-]*@([A-Za-z0-9.-]+\.[A-Za-z]{2,})\b')

    $stats = [ordered]@{
        jsonFieldsRedacted     = 0
        uriCredentialsRedacted = 0
        authHeadersRedacted    = 0
        cookiesRedacted        = 0
        querySecretsRedacted   = 0
        keyValueSecretsRedacted = 0
        pemBlocksRedacted      = 0
        emailsMasked           = 0
        containerEnvStripped   = 0
    }

    $testSensitiveKey = {
        param([string]$KeyName)
        if ([string]::IsNullOrWhiteSpace($KeyName)) { return $false }
        $trimmed = $KeyName.Trim().ToLowerInvariant()
        if ($safeKeys.Contains($trimmed)) { return $false }
        if ($sensitiveExact.Contains($trimmed)) { return $true }
        foreach ($suffix in @('password', 'passwd', 'secret', 'token', 'apikey', 'api_key', 'privatekey', 'private_key', 'passphrase')) {
            if ($trimmed.EndsWith($suffix, [StringComparison]::Ordinal)) { return $true }
        }
        return $false
    }

    $redactText = {
        param([string]$InputText)
        if ([string]::IsNullOrEmpty($InputText)) { return '' }
        $out = $pemRegex.Replace($InputText, {
            param($m)
            $stats['pemBlocksRedacted'] = [int]$stats['pemBlocksRedacted'] + 1
            return $redactedPrivateKey
        })
        $out = $uriRegex.Replace($out, {
            param($m)
            $stats['uriCredentialsRedacted'] = [int]$stats['uriCredentialsRedacted'] + 1
            return "$($m.Groups[1].Value)$redacted@"
        })
        $out = $authHdrRegex.Replace($out, {
            param($m)
            $stats['authHeadersRedacted'] = [int]$stats['authHeadersRedacted'] + 1
            return "$($m.Groups[1].Value)$redacted"
        })
        $out = $authSchemeRegex.Replace($out, {
            param($m)
            $stats['authHeadersRedacted'] = [int]$stats['authHeadersRedacted'] + 1
            return "$($m.Groups[1].Value) $redacted"
        })
        $out = $cookieHdrRegex.Replace($out, {
            param($m)
            $stats['cookiesRedacted'] = [int]$stats['cookiesRedacted'] + 1
            $tailPart = $m.Groups[4].Value
            if ($tailPart) {
                $tailPart = $cookiePairRegex.Replace($tailPart, "`$1=$redacted")
            }
            return "$($m.Groups[1].Value)$($m.Groups[2].Value)=$redacted$tailPart"
        })
        $out = $sessionRegex.Replace($out, {
            param($m)
            $stats['cookiesRedacted'] = [int]$stats['cookiesRedacted'] + 1
            return "$($m.Groups[1].Value)=$redacted"
        })
        $out = $queryRegex.Replace($out, {
            param($m)
            $stats['querySecretsRedacted'] = [int]$stats['querySecretsRedacted'] + 1
            return "$($m.Groups[1].Value)$redacted"
        })
        $out = $kvRegex.Replace($out, {
            param($m)
            $val = $m.Groups[2].Value
            if ([string]::IsNullOrEmpty($val) -or $val -ceq '""' -or $val -ceq "''" -or $val.Contains($redacted)) {
                return $m.Value
            }
            $stats['keyValueSecretsRedacted'] = [int]$stats['keyValueSecretsRedacted'] + 1
            if ($val.Length -ge 2 -and $val[0] -eq $val[$val.Length - 1] -and ($val[0] -eq '"' -or $val[0] -eq "'")) {
                $q = $val[0]
                return "$($m.Groups[1].Value)$q$redacted$q"
            }
            return "$($m.Groups[1].Value)$redacted"
        })
        $out = $emailRegex.Replace($out, {
            param($m)
            $stats['emailsMasked'] = [int]$stats['emailsMasked'] + 1
            return "$($m.Groups[1].Value)***@$($m.Groups[2].Value)"
        })
        return $out
    }

    $redactObject = $null
    $redactObject = {
        param($Node)
        if ($null -eq $Node) { return $null }
        if ($Node -is [string]) { return (& $redactText $Node) }
        if ($Node -is [bool] -or $Node -is [ValueType]) { return $Node }
        if ($Node -is [Collections.IDictionary]) {
            $mapped = [ordered]@{}
            foreach ($key in @($Node.Keys)) {
                $keyStr = [string]$key
                $val = $Node[$key]
                if ($secretFileKeys.Contains($keyStr.Trim())) {
                    if ($val -is [string] -and -not [string]::IsNullOrWhiteSpace($val)) {
                        $stats['jsonFieldsRedacted'] = [int]$stats['jsonFieldsRedacted'] + 1
                        $mapped[$keyStr] = $redactedSecretFile
                    } else {
                        $mapped[$keyStr] = $val
                    }
                } elseif (& $testSensitiveKey $keyStr) {
                    if ($null -eq $val -or ($val -is [string] -and $val.Length -eq 0)) {
                        $mapped[$keyStr] = $val
                    } else {
                        $stats['jsonFieldsRedacted'] = [int]$stats['jsonFieldsRedacted'] + 1
                        $mapped[$keyStr] = $redacted
                    }
                } else {
                    $mapped[$keyStr] = (& $redactObject $val)
                }
            }
            return $mapped
        }
        if ($Node -is [Collections.IEnumerable]) {
            $list = New-Object System.Collections.Generic.List[object]
            foreach ($elem in $Node) {
                $list.Add((& $redactObject $elem))
            }
            return ,$list.ToArray()
        }
        if ($null -ne $Node.PSObject -and $Node.PSObject.Properties) {
            $mapped = [ordered]@{}
            foreach ($prop in @($Node.PSObject.Properties)) {
                $keyStr = [string]$prop.Name
                $val = $prop.Value
                if ($secretFileKeys.Contains($keyStr.Trim())) {
                    if ($val -is [string] -and -not [string]::IsNullOrWhiteSpace($val)) {
                        $stats['jsonFieldsRedacted'] = [int]$stats['jsonFieldsRedacted'] + 1
                        $mapped[$keyStr] = $redactedSecretFile
                    } else {
                        $mapped[$keyStr] = $val
                    }
                } elseif (& $testSensitiveKey $keyStr) {
                    if ($null -eq $val -or ($val -is [string] -and $val.Length -eq 0)) {
                        $mapped[$keyStr] = $val
                    } else {
                        $stats['jsonFieldsRedacted'] = [int]$stats['jsonFieldsRedacted'] + 1
                        $mapped[$keyStr] = $redacted
                    }
                } else {
                    $mapped[$keyStr] = (& $redactObject $val)
                }
            }
            return $mapped
        }
        return (& $redactText ([string]$Node))
    }

    $entries = [ordered]@{}
    $script:supportErrorLines = 0
    $script:supportWarnLines = 0
    $highlights = New-Object System.Collections.Generic.List[string]

    $addTextEntry = {
        param([string]$ZipPath, [string]$Text, [bool]$ScanHighlights = $false)
        $normalized = if ($null -eq $Text) { '' } else { $Text.Replace("`r`n", "`n").Replace("`r", "`n") }
        $sanitized = (& $redactText $normalized)
        if ($ScanHighlights -and $sanitized) {
            foreach ($line in ($sanitized -split "`n")) {
                if ($line.Contains(' ERROR ') -or $line.StartsWith('ERROR') -or $line.Contains('Exception:') -or $line.Contains('FATAL')) {
                    $script:supportErrorLines++
                    $snippet = if ($line.Length -gt 360) { $line.Substring(0, 360) } else { $line }
                    $highlights.Add("[$ZipPath] $snippet")
                    if ($highlights.Count -gt 30) { $highlights.RemoveAt(0) }
                } elseif ($line.Contains(' WARN ') -or $line.StartsWith('WARN')) {
                    $script:supportWarnLines++
                    $snippet = if ($line.Length -gt 360) { $line.Substring(0, 360) } else { $line }
                    $highlights.Add("[$ZipPath] $snippet")
                    if ($highlights.Count -gt 30) { $highlights.RemoveAt(0) }
                }
            }
        }
        $entries[$ZipPath] = $Utf8NoBom.GetBytes($sanitized.TrimEnd([char]10) + "`n")
    }

    $runCapture = {
        param([scriptblock]$Action)
        $prevPref = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $lines = @(& $Action 2>&1 | ForEach-Object { [string]$_ })
            return ((($lines -join "`n") -replace "`0", '').TrimEnd())
        } catch {
            return "Command failed: $($_.Exception.Message)"
        } finally {
            $ErrorActionPreference = $prevPref
        }
    }

    $releaseVer = 'unknown'
    try { $releaseVer = Get-ReleaseVersion } catch { $releaseVer = 'unknown' }

    $sysLines = New-Object System.Collections.Generic.List[string]
    $sysLines.Add("Generated (UTC): $generatedAt")
    $sysLines.Add("Release directory: $ScriptRoot")
    $sysLines.Add("Release version (.env.example): $releaseVer")
    $sysLines.Add("Administrator: $(Test-Administrator)")
    $sysLines.Add("Session 0 process: $(Test-SessionZeroProcess)")
    $sysLines.Add("Reboot pending: $(Test-WindowsRebootPending)")
    $sysLines.Add("OS version: $([Environment]::OSVersion.VersionString)")
    $sysLines.Add("Processor count: $([Environment]::ProcessorCount)")
    try {
        $osInfo = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $totalGb = [Math]::Round($osInfo.TotalVisibleMemorySize / 1048576.0, 2)
        $freeGb = [Math]::Round($osInfo.FreePhysicalMemory / 1048576.0, 2)
        $sysLines.Add("Windows caption: $($osInfo.Caption) ($($osInfo.BuildNumber))")
        $sysLines.Add("Physical memory: ${freeGb} GiB free / ${totalGb} GiB total")
        $sysLines.Add("Last boot (UTC): $($osInfo.LastBootUpTime.ToUniversalTime().ToString('o'))")
    } catch {
        $sysLines.Add("Win32_OperatingSystem query unavailable: $($_.Exception.Message)")
    }
    try {
        $sysLines.Add('')
        $sysLines.Add('--- Logical disks ---')
        foreach ($disk in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
            $sizeGb = if ($disk.Size) { [Math]::Round($disk.Size / 1GB, 2) } else { 0 }
            $availGb = if ($disk.FreeSpace) { [Math]::Round($disk.FreeSpace / 1GB, 2) } else { 0 }
            $sysLines.Add("$($disk.DeviceID) free=${availGb}GiB total=${sizeGb}GiB fs=$($disk.FileSystem)")
        }
    } catch {
        $sysLines.Add("Win32_LogicalDisk query unavailable: $($_.Exception.Message)")
    }
    if ($env:USERPROFILE) {
        $wslConfigPath = Join-Path $env:USERPROFILE '.wslconfig'
        $wslConfigItem = Get-Item -LiteralPath $wslConfigPath -Force -ErrorAction SilentlyContinue
        if ($wslConfigItem -and -not $wslConfigItem.PSIsContainer -and ($wslConfigItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
            $sysLines.Add('')
            $sysLines.Add('--- .wslconfig ---')
            $sysLines.Add([IO.File]::ReadAllText($wslConfigPath))
        }
    }
    if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
        $sysLines.Add('')
        $sysLines.Add('--- wsl.exe --status ---')
        $sysLines.Add((& $runCapture { wsl.exe --status }))
        $sysLines.Add('')
        $sysLines.Add('--- wsl.exe -l -v ---')
        $sysLines.Add((& $runCapture { wsl.exe -l -v }))
    } else {
        $sysLines.Add('')
        $sysLines.Add('WSL CLI: not installed')
    }
    $runDockerCapture = {
        param([string[]]$DockerArgs)
        $resolved = Resolve-SetupDockerCommand $DockerArgs
        return (& $runCapture { $a = @($resolved.Arguments); & $resolved.FilePath @a })
    }
    $dockerProbeInfo = Resolve-SetupDockerCommand @('version')
    if ($dockerProbeInfo.IsWslNative -or (Get-Command docker -ErrorAction SilentlyContinue)) {
        $sysLines.Add('')
        $sysLines.Add('--- docker version ---')
        $sysLines.Add((& $runDockerCapture @('version')))
        $sysLines.Add('')
        $sysLines.Add('--- docker compose version ---')
        $sysLines.Add((& $runDockerCapture @('compose', 'version')))
    } else {
        $sysLines.Add('')
        $sysLines.Add('Docker CLI: not installed')
    }
    & $addTextEntry 'host/system-info.txt' ($sysLines -join "`n") $false

    $configuredVer = $null
    $envPath = Join-Path $ScriptRoot '.env'
    $envItem = Get-Item -LiteralPath $envPath -Force -ErrorAction SilentlyContinue
    if ($envItem -and -not $envItem.PSIsContainer -and ($envItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        try {
            $envOut = New-Object System.Collections.Generic.List[string]
            foreach ($rawLine in [IO.File]::ReadAllLines($envPath)) {
                $trimmed = $rawLine.Trim()
                $eqIdx = $rawLine.IndexOf('=')
                if (-not $trimmed -or $trimmed.StartsWith('#') -or $eqIdx -lt 0) {
                    $envOut.Add((& $redactText $rawLine))
                    continue
                }
                $k = $rawLine.Substring(0, $eqIdx)
                $v = $rawLine.Substring($eqIdx + 1)
                if ($k.Trim() -ceq 'OSCAR_VERSION' -and $v.Trim()) {
                    $configuredVer = $v.Trim()
                }
                $upperKey = $k.ToUpperInvariant()
                if ((& $testSensitiveKey $k) -or $upperKey.Contains('SECRET') -or ($upperKey.Contains('KEY') -and -not $upperKey.Contains('BACKUP_MODE'))) {
                    if ($v.Trim()) {
                        $stats['keyValueSecretsRedacted'] = [int]$stats['keyValueSecretsRedacted'] + 1
                        $envOut.Add("$k=$redacted")
                    } else {
                        $envOut.Add("$k=")
                    }
                } else {
                    $envOut.Add("$k=$(& $redactText $v)")
                }
            }
            $entries['host/env.redacted.txt'] = $Utf8NoBom.GetBytes(($envOut -join "`n") + "`n")
        } catch {
            & $addTextEntry 'host/env.error.txt' $_.Exception.Message $false
        }
    }

    $initStatePath = Join-Path $ScriptRoot '.oscar-init-state'
    $initStateItem = Get-Item -LiteralPath $initStatePath -Force -ErrorAction SilentlyContinue
    if ($initStateItem -and -not $initStateItem.PSIsContainer -and ($initStateItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        try {
            & $addTextEntry 'host/init-state.txt' ([IO.File]::ReadAllText($initStatePath)) $false
        } catch { }
    }

    $certPath = Join-Path $ScriptRoot 'tls\server.crt'
    $certItem = Get-Item -LiteralPath $certPath -Force -ErrorAction SilentlyContinue
    if ($certItem -and -not $certItem.PSIsContainer -and ($certItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
        try {
            $pemText = [IO.File]::ReadAllText($certPath)
            $certMatch = [regex]::Match($pemText, '-----BEGIN CERTIFICATE-----\s*([A-Za-z0-9+/=\r\n]+?)\s*-----END CERTIFICATE-----')
            $certBytes = if ($certMatch.Success) {
                [Convert]::FromBase64String(($certMatch.Groups[1].Value -replace '\s+', ''))
            } else {
                [IO.File]::ReadAllBytes($certPath)
            }
            $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 (,$certBytes)
            try {
                $sha256 = [Security.Cryptography.SHA256]::Create()
                try {
                    $fpSha256 = [BitConverter]::ToString($sha256.ComputeHash($cert.RawData)) -replace '-', ':'
                } finally {
                    $sha256.Dispose()
                }
                $certLines = New-Object System.Collections.Generic.List[string]
                $certLines.Add("subject=$($cert.Subject)")
                $certLines.Add("issuer=$($cert.Issuer)")
                $certLines.Add("notBefore=$($cert.NotBefore.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))")
                $certLines.Add("notAfter=$($cert.NotAfter.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))")
                $certLines.Add("serial=$($cert.SerialNumber)")
                $certLines.Add("sha256 Fingerprint=$fpSha256")
                foreach ($ext in @($cert.Extensions)) {
                    if ($ext.Oid -and $ext.Oid.Value -ceq '2.5.29.17') {
                        $certLines.Add('X509v3 Subject Alternative Name:')
                        $certLines.Add("    $($ext.Format($false))")
                    }
                }
                & $addTextEntry 'tls/certificate-info.txt' ($certLines -join "`n") $false
            } finally {
                $cert.Dispose()
            }
        } catch {
            & $addTextEntry 'tls/certificate-info.txt' "Certificate metadata parse error: $($_.Exception.Message)" $false
        }
    }

    $containerSummaries = New-Object System.Collections.Generic.List[object]
    if (Test-DockerReady) {
        & $addTextEntry 'docker/compose-ps.txt' (& $runDockerCapture @('ps', '-a', '--no-trunc', '--filter', 'label=com.docker.compose.project=oscar')) $false
        & $addTextEntry 'docker/volumes.txt' (& $runDockerCapture @('volume', 'ls', '--filter', 'name=oscar')) $false

        $containerIdsRaw = & $runDockerCapture @('ps', '-aq', '--filter', 'label=com.docker.compose.project=oscar')
        $containerIds = @($containerIdsRaw -split '\s+' | Where-Object { $_ -match '^[0-9a-fA-F]{12,64}$' })
        if ($containerIds.Count -gt 0) {
            try {
                $inspectJsonText = & $runDockerCapture (@('inspect') + @($containerIds))
                $parsedRaw = $inspectJsonText | ConvertFrom-Json
                $parsedInspect = if ($null -ne $parsedRaw) { @($parsedRaw) } else { @() }
                foreach ($item in $parsedInspect) {
                    if ($null -eq $item) { continue }
                    $cfg = Get-DockerInspectProperty $item 'Config'
                    $rawEnv = if ($cfg) { Get-DockerInspectProperty $cfg 'Env' } else { $null }
                    $envList = if ($null -ne $rawEnv) { @($rawEnv) } else { @() }
                    if ($envList.Count -gt 0) {
                        $stats['containerEnvStripped'] = [int]$stats['containerEnvStripped'] + $envList.Count
                    }
                    $stateObj = Get-DockerInspectProperty $item 'State'
                    $healthObj = if ($stateObj) { Get-DockerInspectProperty $stateObj 'Health' } else { $null }
                    $mountItems = New-Object System.Collections.Generic.List[object]
                    $rawMounts = Get-DockerInspectProperty $item 'Mounts'
                    foreach ($m in $(if ($null -ne $rawMounts) { @($rawMounts) } else { @() })) {
                        if ($null -eq $m) { continue }
                        $destStr = [string](Get-DockerInspectProperty $m 'Destination')
                        if ($destStr.StartsWith('/run/secrets', [StringComparison]::Ordinal)) { continue }
                        $mountItems.Add([ordered]@{
                            type        = Get-DockerInspectProperty $m 'Type'
                            name        = Get-DockerInspectProperty $m 'Name'
                            destination = $destStr
                            rw          = Get-DockerInspectProperty $m 'RW'
                        })
                    }
                    $rawName = [string](Get-DockerInspectProperty $item 'Name')
                    $summaryObj = [ordered]@{
                        name         = $rawName.TrimStart('/')
                        image        = if ($cfg) { Get-DockerInspectProperty $cfg 'Image' } else { $null }
                        created      = Get-DockerInspectProperty $item 'Created'
                        status       = if ($stateObj) { Get-DockerInspectProperty $stateObj 'Status' } else { $null }
                        running      = if ($stateObj) { Get-DockerInspectProperty $stateObj 'Running' } else { $null }
                        restarting   = if ($stateObj) { Get-DockerInspectProperty $stateObj 'Restarting' } else { $null }
                        oomKilled    = if ($stateObj) { Get-DockerInspectProperty $stateObj 'OOMKilled' } else { $null }
                        exitCode     = if ($stateObj) { Get-DockerInspectProperty $stateObj 'ExitCode' } else { $null }
                        error        = & $redactText ([string]$(if ($stateObj) { Get-DockerInspectProperty $stateObj 'Error' } else { '' }))
                        startedAt    = if ($stateObj) { Get-DockerInspectProperty $stateObj 'StartedAt' } else { $null }
                        finishedAt   = if ($stateObj) { Get-DockerInspectProperty $stateObj 'FinishedAt' } else { $null }
                        restartCount = Get-DockerInspectProperty $item 'RestartCount'
                        health       = if ($healthObj) { & $redactObject $healthObj } else { $null }
                        mounts       = @($mountItems.ToArray())
                    }
                    $containerSummaries.Add($summaryObj)
                }
                $entries['docker/inspect.redacted.json'] = $Utf8NoBom.GetBytes(((ConvertTo-Json -InputObject @($containerSummaries.ToArray()) -Depth 16) + "`n"))
            } catch {
                & $addTextEntry 'docker/inspect.error.txt' $_.Exception.Message $false
            }

            foreach ($cid in $containerIds) {
                $cnameRaw = (& $runDockerCapture @('inspect', '--format', '{{.Name}}', $cid)).TrimStart('/')
                $cname = if ($cnameRaw) { ($cnameRaw -replace '[^A-Za-z0-9._-]', '_') } else { $cid }
                $logOut = & $runDockerCapture @('logs', '--timestamps', '--tail', "$EffectiveTail", $cid)
                & $addTextEntry "logs/$cname.log" $logOut $true
            }
        }

        if (Test-DockerProbe @('volume', 'inspect', 'oscar_oscar_state')) {
            $helperImage = Get-OscarImage
            if (-not (Test-ContainerImage $helperImage)) {
                $fallbackLines = (& $runDockerCapture @('images', '--format', '{{.Repository}}:{{.Tag}}')) -split "`n"
                $firstOscar = @($fallbackLines | Where-Object { $_ -match '^oscar:' } | Select-Object -First 1)
                if ($firstOscar.Count -eq 1) { $helperImage = $firstOscar[0].Trim() }
            }
            if ($helperImage -and (Test-ContainerImage $helperImage)) {
                $extractScript = @'
tail_count=$1
if [ -f /state/config.json ] && [ ! -L /state/config.json ]; then
    printf "FILE:config.raw.json:"
    head -c 4194304 /state/config.json | base64 | tr -d "\r\n"
    printf "\n"
fi
if [ -f /state/logs/oscar.log ] && [ ! -L /state/logs/oscar.log ]; then
    printf "FILE:oscar.log:"
    tail -n "$tail_count" /state/logs/oscar.log | base64 | tr -d "\r\n"
    printf "\n"
fi
if [ -d /state/.moduledata ]; then
    count=0
    for mod_log in /state/.moduledata/*/log.txt; do
        [ -f "$mod_log" ] && [ ! -L "$mod_log" ] || continue
        mod_name=$(basename "$(dirname "$mod_log")" | tr -c "A-Za-z0-9._-" "_")
        printf "FILE:module-logs/%s.log:" "$mod_name"
        tail -n 200 "$mod_log" | base64 | tr -d "\r\n"
        printf "\n"
        count=$((count + 1))
        [ "$count" -lt 10 ] || break
    done
fi
'@
                try {
                    $b64Lines = Get-DockerShellInputOutput $extractScript @(
                        'run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL',
                        '--security-opt', 'no-new-privileges', '--workdir', '/', '--user', '10001:10001',
                        '--volume', 'oscar_oscar_state:/state:ro', '--entrypoint', 'sh',
                        $helperImage, '-seu', "$EffectiveTail"
                    )
                    foreach ($b64Line in @($b64Lines)) {
                        $lineStr = [string]$b64Line
                        if (-not $lineStr.StartsWith('FILE:', [StringComparison]::Ordinal)) { continue }
                        $parts = @($lineStr -split ':', 3)
                        if ($parts.Length -ne 3) { continue }
                        $relName = $parts[1]
                        $decodedText = $Utf8NoBom.GetString([Convert]::FromBase64String($parts[2]))
                        if ($relName -ceq 'config.raw.json') {
                            try {
                                $parsedCfg = $decodedText | ConvertFrom-Json
                                $redactedCfg = & $redactObject $parsedCfg
                                $entries['volume/config.redacted.json'] = $Utf8NoBom.GetBytes((($redactedCfg | ConvertTo-Json -Depth 32) + "`n"))
                            } catch {
                                & $addTextEntry 'volume/config.error.txt' $_.Exception.Message $false
                            }
                        } elseif ($relName -ceq 'oscar.log') {
                            & $addTextEntry 'volume/oscar.log' $decodedText $true
                        } elseif ($relName -match '^module-logs/[A-Za-z0-9._-]+\.log$') {
                            & $addTextEntry "volume/$relName" $decodedText $true
                        }
                    }
                } catch {
                    & $addTextEntry 'volume/extract.error.txt' $_.Exception.Message $false
                }
            }
        }

        $isConfiguredForArchive = $false
        if (Test-Administrator) {
            try { Assert-Configured; $isConfiguredForArchive = $true } catch { $isConfiguredForArchive = $false }
        }
        if ($isConfiguredForArchive) {
            $storageScript = Join-Path $ScriptRoot 'oscar-storage.ps1'
            if (Test-Path -LiteralPath $storageScript -PathType Leaf) {
                $archOut = & $runCapture {
                    powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $storageScript -Command archive -Action status
                }
                if ($archOut) {
                    & $addTextEntry 'archive/status.txt' $archOut $false
                }
            }
        }
    }

    $upsStatusPath = Join-Path $ScriptRoot 'ups\status.json'
    $upsStatusItem = Get-Item -LiteralPath $upsStatusPath -Force -ErrorAction SilentlyContinue
    if ($upsStatusItem -and -not $upsStatusItem.PSIsContainer -and ($upsStatusItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 -and $upsStatusItem.Length -gt 0) {
        try {
            $upsRawText = [IO.File]::ReadAllText($upsStatusPath, $Utf8NoBom)
            try {
                $upsParsed = $upsRawText | ConvertFrom-Json
                $upsRedacted = & $redactObject $upsParsed
                $entries['ups/status.json'] = $Utf8NoBom.GetBytes((($upsRedacted | ConvertTo-Json -Depth 16) + "`n"))
            } catch {
                & $addTextEntry 'ups/status.json' $upsRawText $false
            }
        } catch {}
    }

    $hhStatusPath = Join-Path $ScriptRoot 'host-health\status.json'
    $hhStatusItem = Get-Item -LiteralPath $hhStatusPath -Force -ErrorAction SilentlyContinue
    if ($hhStatusItem -and -not $hhStatusItem.PSIsContainer -and ($hhStatusItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0 -and $hhStatusItem.Length -gt 0) {
        try {
            $hhRawText = [IO.File]::ReadAllText($hhStatusPath, $Utf8NoBom)
            try {
                $hhParsed = $hhRawText | ConvertFrom-Json
                $hhRedacted = & $redactObject $hhParsed
                $entries['host-health/status.json'] = $Utf8NoBom.GetBytes((($hhRedacted | ConvertTo-Json -Depth 16) + "`n"))
            } catch {
                & $addTextEntry 'host-health/status.json' $hhRawText $false
            }
        } catch {}
    }

    $totalRedactions = 0
    foreach ($cnt in @($stats.Values)) { $totalRedactions += [int]$cnt }

    $redactionReport = [ordered]@{
        schemaVersion  = 1
        generatedAt    = $generatedAt
        policy         = 'automatic-edge-redaction'
        bundleSource   = 'host-cli'
        neverCollected = @('secrets/*', '/run/secrets/*', 'tls/*.key', '.keystore/*', 'hivemq-data/*', '.moduledata/oscar-identity.json', '.moduledata/.break-glass-reset.*', 'remote-access/*')
        counts         = [ordered]@{
            jsonFieldsRedacted      = [int]$stats['jsonFieldsRedacted']
            uriCredentialsRedacted  = [int]$stats['uriCredentialsRedacted']
            authHeadersRedacted     = [int]$stats['authHeadersRedacted']
            cookiesRedacted         = [int]$stats['cookiesRedacted']
            querySecretsRedacted    = [int]$stats['querySecretsRedacted']
            keyValueSecretsRedacted = [int]$stats['keyValueSecretsRedacted']
            pemBlocksRedacted       = [int]$stats['pemBlocksRedacted']
            emailsMasked            = [int]$stats['emailsMasked']
            containerEnvStripped    = [int]$stats['containerEnvStripped']
            totalRedactions         = $totalRedactions
        }
    }

    $summary = [ordered]@{
        schemaVersion     = 1
        bundleType        = 'oscar-support-bundle'
        bundleSource      = 'host-cli'
        platform          = 'windows'
        generatedAt       = $generatedAt
        releaseVersion    = $releaseVer
        configuredVersion = if ($configuredVer) { $configuredVer } else { $releaseVer }
        tailLinesRequested = $EffectiveTail
        containers        = @($containerSummaries.ToArray())
        logs              = [ordered]@{
            errorLineCount   = [int]$script:supportErrorLines
            warnLineCount    = [int]$script:supportWarnLines
            recentHighlights = @($highlights.ToArray())
        }
        redaction         = [ordered]@{
            applied         = $true
            totalRedactions = $totalRedactions
        }
    }

    $tmpZip = "$targetZip.tmp.$([Guid]::NewGuid().ToString('N'))"
    try {
        try {
            $zipStream = [IO.FileStream]::new($tmpZip, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch [UnauthorizedAccessException] {
            if ($ExplicitDestination) { throw }
            $targetZip = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) "oscar-host-support-$tsCompact.zip"))
            $tmpZip = "$targetZip.tmp.$([Guid]::NewGuid().ToString('N'))"
            $zipStream = [IO.FileStream]::new($tmpZip, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        }
        try {
            $archive = [IO.Compression.ZipArchive]::new($zipStream, [IO.Compression.ZipArchiveMode]::Create, $false, $Utf8NoBom)
            try {
                $writeZipEntry = {
                    param([string]$EntryName, [byte[]]$Payload)
                    $entry = $archive.CreateEntry($EntryName, [IO.Compression.CompressionLevel]::Optimal)
                    $entryStream = $entry.Open()
                    try {
                        $entryStream.Write($Payload, 0, $Payload.Length)
                    } finally {
                        $entryStream.Dispose()
                    }
                }
                & $writeZipEntry 'summary.json' ($Utf8NoBom.GetBytes((($summary | ConvertTo-Json -Depth 16) + "`n")))
                & $writeZipEntry 'redaction-report.json' ($Utf8NoBom.GetBytes((($redactionReport | ConvertTo-Json -Depth 8) + "`n")))
                foreach ($entryName in @($entries.Keys)) {
                    $payload = [byte[]]$entries[$entryName]
                    $zipStream.Flush()
                    if (($zipStream.Length + [Math]::Floor($payload.Length / 2)) -gt ($maxZipBytes - 65536)) {
                        break
                    }
                    & $writeZipEntry ([string]$entryName) $payload
                }
            } finally {
                $archive.Dispose()
            }
        } finally {
            $zipStream.Dispose()
        }
        Move-Item -LiteralPath $tmpZip -Destination $targetZip -Force
    } finally {
        if (Test-Path -LiteralPath $tmpZip) {
            Remove-Item -LiteralPath $tmpZip -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host "Support bundle written to: $targetZip" -ForegroundColor Green
}

function Invoke-RefreshTls {
    if ((-not [string]::IsNullOrWhiteSpace($CertificatePath) -or -not [string]::IsNullOrWhiteSpace($PrivateKeyPath)) -and ($TlsMode -cne 'import')) {
        throw '-CertificatePath and -PrivateKeyPath require -TlsMode import.'
    }
    if ($RotateKey -and ($TlsMode -ceq 'import')) {
        throw '-RotateKey cannot be used with -TlsMode import (provide the replacement key via -PrivateKeyPath).'
    }
    Assert-Administrator
    Assert-DeploymentPathsSafe
    Assert-Docker
    try {
        Assert-Configured
    } catch {
        throw "Run init before refreshing the TLS certificate. $($_.Exception.Message)"
    }

    $effectiveHostname = if (-not [string]::IsNullOrWhiteSpace($Hostname)) { $Hostname.Trim() } else { Get-ConfiguredEnvValue 'OSCAR_HOSTNAME' }
    if ([string]::IsNullOrWhiteSpace($effectiveHostname)) { $effectiveHostname = 'oscar.local' }
    if (-not (Test-ValidHostname $effectiveHostname)) {
        throw "Invalid hostname or IP address: $effectiveHostname"
    }

    $configuredPortText = Get-ConfiguredEnvValue 'OSCAR_HTTPS_PORT'
    $parsedPort = 0
    if (-not [string]::IsNullOrWhiteSpace($configuredPortText) -and [int]::TryParse($configuredPortText.Trim(), [ref]$parsedPort) -and $parsedPort -ge 1 -and $parsedPort -le 65535) {
        $Port = $parsedPort
    } else {
        $Port = 443
    }

    $resolvedTlsSans = @(Get-TlsSubjectAlternativeNames $effectiveHostname)
    $tlsDirectory = Join-Path $ScriptRoot 'tls'
    $tlsCertFile = Join-Path $tlsDirectory 'server.crt'
    $tlsKeyFile = Join-Path $tlsDirectory 'server.key'

    # Protect CA-issued certificates before mutating .env, ACLs, or tls/ files.
    if (-not $TlsModeExplicit) {
        try {
            $certInfo = Get-ExistingTlsCertificateInfo $tlsDirectory (Get-OscarImage) $resolvedTlsSans
        } catch {
            throw "Could not inspect the existing TLS certificate: $($_.Exception.Message)"
        }
        if (-not $certInfo.ParseOk) {
            throw 'Existing TLS certificate could not be parsed. Import a replacement with -TlsMode import -CertificatePath FILE -PrivateKeyPath FILE or pass -TlsMode self-signed explicitly.'
        }
        if ($certInfo.Origin -ceq 'ca-issued') {
            $issuerDisplay = if ($certInfo.Issuer) { $certInfo.Issuer } else { 'unknown' }
            $notAfterDisplay = if ($certInfo.NotAfter) { $certInfo.NotAfter } else { 'unknown' }
            if ($certInfo.Expired -or -not $certInfo.KeyMatch) {
                $caProblems = New-Object System.Collections.Generic.List[string]
                if ($certInfo.Expired) {
                    $caProblems.Add("certificate is expired (notAfter: $notAfterDisplay)")
                }
                if (-not $certInfo.KeyMatch) {
                    $caProblems.Add('certificate public key does not match tls\server.key')
                }
                $caProblemSummary = [string]::Join('; ', $caProblems.ToArray())
                throw "Existing CA-issued TLS certificate (issuer: $issuerDisplay) cannot be preserved because ${caProblemSummary}. Refusing to overwrite a CA-issued certificate automatically. Renew with '-TlsMode import -CertificatePath FILE -PrivateKeyPath FILE', or pass '-TlsMode self-signed' explicitly to revert to a self-signed certificate."
            }
            Write-Host "Existing TLS certificate is CA-issued (issuer: $issuerDisplay, expires: $notAfterDisplay); preserving it untouched."
            if (@($certInfo.MissingSans).Count -gt 0) {
                Write-Warning "Existing CA-issued TLS certificate does not cover requested SAN(s): $($certInfo.MissingSans -join ',')"
            }
            Write-Host 'To replace it with a renewed CA certificate, run:'
            Write-Host "  .\oscar.bat refresh-tls -Hostname $effectiveHostname -TlsMode import -CertificatePath C:\path\to\fullchain.pem -PrivateKeyPath C:\path\to\privkey.pem"
            Write-Host 'To intentionally revert to a self-signed certificate, pass -TlsMode self-signed explicitly.'
            return
        }
    }

    $tlsLocalCaCertFile = Join-Path $tlsDirectory 'local-ca.crt'
    $tlsLocalCaKeyFile = Join-Path $tlsDirectory 'local-ca.key'
    $backupDirectory = Join-Path ([IO.Path]::GetTempPath()) ('oscar-tls-refresh-' + [Guid]::NewGuid().ToString('N'))
    $backupCertFile = Join-Path $backupDirectory 'server.crt'
    $backupKeyFile = Join-Path $backupDirectory 'server.key'
    $backupLocalCaCertFile = Join-Path $backupDirectory 'local-ca.crt'
    $backupLocalCaKeyFile = Join-Path $backupDirectory 'local-ca.key'
    try {
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $administrators = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
            $acl = New-Object Security.AccessControl.DirectorySecurity
            $acl.SetAccessRuleProtection($true, $false)
            $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
            $propagation = [Security.AccessControl.PropagationFlags]::None
            $allow = [Security.AccessControl.AccessControlType]::Allow
            $full = [Security.AccessControl.FileSystemRights]::FullControl
            foreach ($principal in @($identity.User, $systemSid, $administrators)) {
                [void]$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($principal, $full, $inheritance, $propagation, $allow)))
            }
            [void][IO.Directory]::CreateDirectory($backupDirectory, $acl)
        } else {
            New-Item -ItemType Directory -Path $backupDirectory | Out-Null
        }
        Copy-Item -LiteralPath $tlsCertFile -Destination $backupCertFile -Force
        Copy-Item -LiteralPath $tlsKeyFile -Destination $backupKeyFile -Force
        if (Test-Path -LiteralPath $tlsLocalCaCertFile -PathType Leaf) {
            Copy-Item -LiteralPath $tlsLocalCaCertFile -Destination $backupLocalCaCertFile -Force
        }
        if (Test-Path -LiteralPath $tlsLocalCaKeyFile -PathType Leaf) {
            Copy-Item -LiteralPath $tlsLocalCaKeyFile -Destination $backupLocalCaKeyFile -Force
        }
        Enable-SetupDockerFileAccess
        try {
            $preserveLeafKey = ($TlsMode -ceq 'self-signed') -and (-not $RotateKey) -and (Test-Path -LiteralPath $tlsKeyFile -PathType Leaf)
            if ($preserveLeafKey) {
                $keyItem = Get-Item -LiteralPath $tlsKeyFile -Force
                if (($keyItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $preserveLeafKey = $false
                } elseif ($keyItem.IsReadOnly) {
                    $keyItem.IsReadOnly = $false
                }
            }
            if ($preserveLeafKey) {
                Remove-Item -LiteralPath $tlsCertFile -Force
                Initialize-Tls $effectiveHostname $resolvedTlsSans -AllowExistingKey
            } else {
                Remove-Item -LiteralPath $tlsCertFile, $tlsKeyFile -Force
                Initialize-Tls $effectiveHostname $resolvedTlsSans
            }
        } catch {
            $refreshError = $_.Exception.Message
            if (Test-Path -LiteralPath $tlsCertFile) { Remove-Item -LiteralPath $tlsCertFile -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $tlsKeyFile) { Remove-Item -LiteralPath $tlsKeyFile -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $tlsLocalCaCertFile) { Remove-Item -LiteralPath $tlsLocalCaCertFile -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $tlsLocalCaKeyFile) { Remove-Item -LiteralPath $tlsLocalCaKeyFile -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $backupCertFile) { Copy-Item -LiteralPath $backupCertFile -Destination $tlsCertFile -Force }
            if (Test-Path -LiteralPath $backupKeyFile) { Copy-Item -LiteralPath $backupKeyFile -Destination $tlsKeyFile -Force }
            if (Test-Path -LiteralPath $backupLocalCaCertFile) { Copy-Item -LiteralPath $backupLocalCaCertFile -Destination $tlsLocalCaCertFile -Force }
            if (Test-Path -LiteralPath $backupLocalCaKeyFile) { Copy-Item -LiteralPath $backupLocalCaKeyFile -Destination $tlsLocalCaKeyFile -Force }
            try { Protect-DeploymentFiles } catch {}
            throw "Failed to refresh TLS certificate; restored previous certificate/key. $refreshError"
        }
    } finally {
        if (Test-Path -LiteralPath $backupDirectory) {
            Remove-Item -LiteralPath $backupDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Set-EnvValue 'OSCAR_HOSTNAME' $effectiveHostname
    Protect-DeploymentFiles
    if (-not $SkipHostsEntry) { Add-LocalHostsMapping $effectiveHostname }
    $gatewayRunningCheck = @()
    try { $gatewayRunningCheck = @(Get-ComposeOutput @('ps', '--status', 'running', 'gateway')) } catch { $gatewayRunningCheck = @() }
    if ([bool]($gatewayRunningCheck | Where-Object { $_ -match '\bgateway\b' })) {
        Invoke-Compose @('up', '--detach', '--force-recreate', '--no-deps', '--no-build', '--pull', 'never', '--wait', 'gateway')
    }
    Write-Host "TLS certificate refreshed for $effectiveHostname." -ForegroundColor Green
    Write-ClientAccessInstructions $resolvedTlsSans
}

function Show-Help {
    @'
OSCAR deployment administration

  .\oscar.bat init [-Hostname oscar.local] [-Port 443] [-Timezone America/Chicago]
      [-Runtime docker-desktop|wsl-native]
      [-TlsMode self-signed|import] [-CertificatePath FILE -PrivateKeyPath FILE]
      [-TlsSan DNS_OR_IP[,DNS_OR_IP...]] [-NoAutoNetworkSans]
      [-AddHostsEntry] [-SkipHostsEntry] [-SkipStart]
      [-BackupMode disabled|single] [-BackupDir ABSOLUTE_PATH]
      [-Prerequisites auto|existing|bundled]
  .\oscar.bat check|verify|start|stop|restart|status
  .\oscar.bat host-check [-Runtime docker-desktop|wsl-native] [-AllowDhcpAddress] [-Strict] [-Json]
  .\oscar.bat prepare-host [-Runtime docker-desktop|wsl-native] [-ConfigureLanHttpsFirewall] [-AllowDhcpAddress]
      [-WslMemoryGb INT] [-WslProcessors INT] [-ForceWslConfig] [-SkipWslConfig]
      [-Strict] [-Json]
  .\oscar.bat upgrade [-BackupMode disabled|single] [-BackupDir ABSOLUTE_PATH]
  .\oscar.bat logs [-Service all|oscar|postgres|gateway] [-Tail 200] [-Follow]
  .\oscar.bat support-bundle [-Tail 2500] [-Destination PATH]
  .\oscar.bat site-reference [-Format html|json] [-Lang en] [-Destination PATH]
  .\oscar.bat refresh-tls [-Hostname oscar.local] [-TlsMode self-signed|import]
      [-CertificatePath FILE -PrivateKeyPath FILE] [-TlsSan DNS_OR_IP[,DNS_OR_IP...]]
      [-NoAutoNetworkSans] [-RotateKey] [-AddHostsEntry] [-SkipHostsEntry]
  .\oscar.bat reset-admin-password [-User admin] [-MustChange] [-PasswordStdin]
  .\oscar.bat backup
  .\oscar.bat backup-verify -BackupId ID
  .\oscar.bat restore -BackupId ID -Confirm ID
  .\oscar.bat usb-backup list-drives|status|attach|eject|sync
  .\oscar.bat usb-backup prepare-drive (-DriveLetter R [-Format -Confirm FORMAT] | -Path DIR) [-Mode continual|occasional]
  .\oscar.bat usb-backup mode continual|occasional|disabled [-IntervalMinutes 15]
  .\oscar.bat usb-backup verify [-From PATH] [-BackupKey FILE] [-Deep]
  .\oscar.bat usb-backup restore [-From PATH] [-BackupKey FILE] -Confirm RESTORE
  .\oscar.bat rpm-proxy configure -FromCsv LANES_CSV [-Mode port-map] [-Start]
  .\oscar.bat rpm-proxy start|stop|restart|upgrade|status|logs|validate|disable
  .\oscar.bat ups configure [-Driver auto|win32|nut|apcupsd] [-Target TARGET] [-MinBatteryPct 20] [-MinRuntimeSeconds 300]
  .\oscar.bat ups status|poll|shutdown|install-agent|remove-agent|simulate
  .\oscar.bat host-health snapshot|status|install|uninstall|remove
  .\oscar.bat host-admin install-agent|uninstall-agent|process-once|status|help
  .\oscar.bat archive status|verify|shard-legacy-buckets [-DryRun]
  .\oscar.bat archive hold list
  .\oscar.bat archive hold create -StoreKey KEY -IdScope INT (-Generation UUID | -Observation ID) -Reason TEXT
  .\oscar.bat archive hold release -HoldId UUID
  .\oscar.bat archive dry-run -StoreKey KEY -IdScope INT -Before YYYY-MM-DDTHH:MM:SSZ
  .\oscar.bat archive purge -StoreKey KEY -IdScope INT -Plan UUID -Token TOKEN
  .\oscar.bat archive export -StoreKey KEY -IdScope INT -Generation UUID -Destination PATH

Double-click oscar.bat with no arguments for the elevated interactive menu.
Direct mutating commands require an Administrator PowerShell window. For automated
setup, use -NonInteractive and provide OSCAR_SETUP_ADMIN_PASSWORD in the environment.
'@ | Write-Host
}

$script:UpgradePausedContinualBackup = $false

function Restore-OscarContinualBackupAfterUpgrade {
    if ($script:UpgradePausedContinualBackup) {
        $script:UpgradePausedContinualBackup = $false
        try { Enable-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue | Out-Null } catch {}
    }
}

function Wait-OscarActiveBackupsBeforeUpgrade {
    param([int]$BudgetSeconds = 1800)
    if ($env:OSCAR_UPDATE_MANAGED -eq '1') { return }
    try {
        $cbUpgradeTask = Get-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue
        if ($null -ne $cbUpgradeTask -and $cbUpgradeTask.State -ne 'Disabled') {
            Disable-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue | Out-Null
            $script:UpgradePausedContinualBackup = $true
        }
    } catch {}
    $waitStartUtc = [DateTime]::UtcNow
    $lastWaitLogSec = -999
    $pollSec = 2
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_UPDATE_WAIT_POLL_SECONDS)) {
        $parsedP = 0
        if ([int]::TryParse($env:OSCAR_UPDATE_WAIT_POLL_SECONDS, [ref]$parsedP) -and $parsedP -gt 0) { $pollSec = $parsedP }
    }
    $depIdWait = [string](Get-ConfiguredEnvValue 'OSCAR_DEPLOYMENT_ID')
    $lockDirWait = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_STORAGE_LOCK_DIR)) {
        [IO.Path]::GetFullPath($env:OSCAR_STORAGE_LOCK_DIR)
    } else {
        Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)) 'OSCAR\StorageLocks'
    }
    $lockPathWait = if (-not [string]::IsNullOrWhiteSpace($depIdWait)) { Join-Path $lockDirWait "$depIdWait.lock" } else { '' }
    while ($true) {
        $busyWhy = ''
        if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_UPDATE_SIMULATE_BUSY_FILE) -and (Test-Path -LiteralPath $env:OSCAR_UPDATE_SIMULATE_BUSY_FILE)) {
            $busyWhy = 'simulated-backup-busy'
        } else {
            try {
                $curCb = Get-ScheduledTask -TaskName 'OSCAR-ContinualBackup' -ErrorAction SilentlyContinue
                if ($null -ne $curCb -and [string]$curCb.State -eq 'Running') { $busyWhy = 'continual-backup' }
            } catch {}
            if (-not $busyWhy -and -not [string]::IsNullOrWhiteSpace($lockPathWait)) {
                $li = Get-Item -LiteralPath $lockPathWait -Force -ErrorAction SilentlyContinue
                if ($li -and (-not $li.PSIsContainer) -and (($li.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                    try {
                        $ps = [IO.File]::Open($lockPathWait, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
                        $ps.Dispose()
                    } catch [IO.IOException] {
                        $busyWhy = 'storage-backup-lock'
                    }
                }
            }
            if (-not $busyWhy) {
                try {
                    $usbCids = @(Get-DockerOutput @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar-usb-backup', '--filter', 'status=running') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                    if ($usbCids.Count -gt 0) { $busyWhy = 'usb-backup-container' }
                } catch {}
            }
        }
        if ([string]::IsNullOrWhiteSpace($busyWhy)) { break }
        $elapsedWait = [int][Math]::Floor(([DateTime]::UtcNow - $waitStartUtc).TotalSeconds)
        if ($BudgetSeconds -eq 0 -or $elapsedWait -ge $BudgetSeconds) {
            throw "Timed out after ${elapsedWait}s waiting for active backup ($busyWhy) to finish before starting upgrade."
        }
        if (($elapsedWait - $lastWaitLogSec) -ge 15) {
            Write-Host "Waiting for active backup to complete before starting upgrade (${elapsedWait}s / ${BudgetSeconds}s; $busyWhy)... Press Ctrl+C to cancel." -ForegroundColor Yellow
            $lastWaitLogSec = $elapsedWait
        }
        Start-Sleep -Seconds $pollSec
    }
}

try {
    switch ($Command) {
        'help' { Show-Help }
        'check' {
            Write-Heading 'Prerequisite check'
            Write-Host "Administrator: $(Test-Administrator)"
            Write-Host "Docker CLI: $([bool](Get-Command docker -ErrorAction SilentlyContinue))"
            Write-Host "Docker ready: $(Test-DockerReady)"
            Write-Host "WSL ready: $(Test-WslReady)"
            Write-Host "Offline bundle: $(Test-Path -LiteralPath (Join-Path $ScriptRoot 'offline-images.tar') -PathType Leaf)"
            Write-Host "Bundle verification: $(Get-OfflineBundleVerificationStatus)"
            Write-Host "Configured: $(try { Assert-Configured; $true } catch { $false })"
            # TODO(offline-maps): add MBTiles validation/import after deployment requirements are defined.
        }
        'host-check' {
            Assert-DeploymentPathsSafe
            $hostPrepScript = Join-Path $ScriptRoot 'configure-windows-host.ps1'
            if (-not (Test-Path -LiteralPath $hostPrepScript -PathType Leaf)) { throw 'The Windows host readiness script is missing.' }
            $hostPrepArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hostPrepScript, '-Mode', 'check')
            if (-not [string]::IsNullOrWhiteSpace($Runtime)) { $hostPrepArgs += @('-Runtime', $Runtime) }
            if ($AllowDhcpAddress) { $hostPrepArgs += '-AllowDhcpAddress' }
            if ($Json) { $hostPrepArgs += '-Json' }
            if ($Strict) { $hostPrepArgs += '-Strict' }
            Invoke-External 'powershell.exe' $hostPrepArgs
        }
        'prepare-host' {
            Assert-Administrator
            Assert-DeploymentPathsSafe
            $hostPrepScript = Join-Path $ScriptRoot 'configure-windows-host.ps1'
            if (-not (Test-Path -LiteralPath $hostPrepScript -PathType Leaf)) { throw 'The Windows host readiness script is missing.' }
            $hostPrepArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hostPrepScript, '-Mode', 'apply')
            if (-not [string]::IsNullOrWhiteSpace($Runtime)) { $hostPrepArgs += @('-Runtime', $Runtime) }
            if ($ConfigureLanHttpsFirewall) { $hostPrepArgs += '-ConfigureLanHttpsFirewall' }
            if ($AllowDhcpAddress) { $hostPrepArgs += '-AllowDhcpAddress' }
            if ($WslMemoryGb -gt 0) { $hostPrepArgs += @('-WslMemoryGb', [string]$WslMemoryGb) }
            if ($WslProcessors -gt 0) { $hostPrepArgs += @('-WslProcessors', [string]$WslProcessors) }
            if (-not [string]::IsNullOrWhiteSpace($WslNetworkingMode)) { $hostPrepArgs += @('-WslNetworkingMode', $WslNetworkingMode) }
            if ($ForceWslConfig) { $hostPrepArgs += '-ForceWslConfig' }
            if ($SkipWslConfig) { $hostPrepArgs += '-SkipWslConfig' }
            if ($Json) { $hostPrepArgs += '-Json' }
            if ($Strict) { $hostPrepArgs += '-Strict' }
            Invoke-External 'powershell.exe' $hostPrepArgs
        }
        'verify' {
            Assert-Administrator
            Assert-DeploymentPathsSafe
            if (-not (Get-OfflineBundleManifestHash)) { throw 'SHA256SUMS is missing. This is not a complete offline bundle.' }
            Assert-OfflineBundleIntegrity -Force
        }
        'init' {
            Assert-Administrator
            Assert-DeploymentPathsSafe
            Assert-OfflineBundleIntegrity
            if ($Runtime -ceq 'wsl-native') {
                $migrateScript = Join-Path $ScriptRoot 'oscar-migrate-wsl.ps1'
                if (-not (Test-Path -LiteralPath $migrateScript -PathType Leaf)) {
                    throw 'oscar-migrate-wsl.ps1 is missing; cannot provision headless OSCAR-Linux runtime.'
                }
                Invoke-External 'powershell.exe' @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $migrateScript, '-Mode', 'provision')
            } elseif ($Runtime -ceq 'docker-desktop' -and (Get-Command Write-OscarWindowsRuntime -ErrorAction SilentlyContinue)) {
                [void](Write-OscarWindowsRuntime -Runtime 'docker-desktop')
            }
            Assert-Docker
            if (-not $Hostname) {
                if ($NonInteractive) { throw 'Hostname is required in non-interactive mode.' }
                $Hostname = (Read-Host 'Hostname or IP address [oscar.local]').Trim()
                if (-not $Hostname) { $Hostname = 'oscar.local' }
            }
            if (-not $Timezone) {
                $timezoneDefault = 'UTC'
                $envPath = Join-Path $ScriptRoot '.env'
                if (Test-Path -LiteralPath $envPath) {
                    foreach ($line in [IO.File]::ReadAllLines($envPath)) {
                        if ($line -match '^OSCAR_TIMEZONE=(.+)$') { $timezoneDefault = $Matches[1] }
                    }
                }
                if (-not $NonInteractive) {
                    $Timezone = (Read-Host "Local IANA timezone (e.g. America/Chicago) [$timezoneDefault]").Trim()
                }
                if (-not $Timezone) { $Timezone = $timezoneDefault }
            }
            if ($Timezone -cnotmatch '^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$') {
                throw 'Use an IANA timezone such as America/Chicago or UTC.'
            }
            if (-not (Test-ValidHostname $Hostname)) { throw "Invalid hostname or IP address: $Hostname" }
            $resolvedTlsSans = @(Get-TlsSubjectAlternativeNames $Hostname)
            if ((-not [string]::IsNullOrWhiteSpace($CertificatePath) -or -not [string]::IsNullOrWhiteSpace($PrivateKeyPath)) -and ($TlsMode -cne 'import')) {
                throw '-CertificatePath and -PrivateKeyPath require -TlsMode import.'
            }
            if ($RotateKey -and ($TlsMode -ceq 'import')) {
                throw '-RotateKey cannot be used with -TlsMode import (provide the replacement key via -PrivateKeyPath).'
            }
            if ($Port -eq 80) { throw 'Port 80 is reserved for the HTTP-to-HTTPS redirect.' }
            New-Item -ItemType Directory -Force -Path (Join-Path $ScriptRoot 'secrets'), (Join-Path $ScriptRoot 'tls'), (Join-Path $ScriptRoot 'ups'), (Join-Path $ScriptRoot 'host-health') | Out-Null
            Initialize-HostIpcDirectories
            Set-EnvValue 'OSCAR_VERSION' (Get-ReleaseVersion)
            Set-EnvValue 'OSCAR_HTTPS_PORT' $Port
            Set-EnvValue 'OSCAR_HOSTNAME' $Hostname
            Set-RequestedBackupConfiguration 'disabled' -Fresh
            Assert-CanonicalCredentialBindings
            Initialize-StoragePaths
            Invoke-FreshInitPreflight
            Initialize-FreshDeploymentVolumes
            Assert-ManagedEnvironmentBindings
            $adminSecretPath = Join-Path $ScriptRoot 'secrets\oscar-admin-password.txt'
            $databaseSecretPath = Join-Path $ScriptRoot 'secrets\oscar-db-password.txt'
            $bootstrapSecretPath = Join-Path $ScriptRoot 'secrets\postgres-bootstrap-password.txt'
            $backupKeyPath = Join-Path $ScriptRoot 'secrets\backup-key.txt'
            if (-not (Test-Path -LiteralPath $adminSecretPath)) { Write-SecretFile $adminSecretPath (Read-AdminPassword) }
            if (-not (Test-Path -LiteralPath $databaseSecretPath)) { Write-SecretFile $databaseSecretPath (New-RandomPassword) }
            if (-not (Test-Path -LiteralPath $bootstrapSecretPath)) { Write-SecretFile $bootstrapSecretPath (New-RandomPassword) }
            if ((Get-ValidatedBackupMode) -ceq 'single' -and -not (Test-Path -LiteralPath $backupKeyPath)) {
                Write-SecretFile $backupKeyPath "$(New-RandomPassword)$(New-RandomPassword)"
            }
            Enable-SetupDockerFileAccess
            Prepare-DeploymentImages
            if (-not (Test-DockerProbe @('run', '--rm', '--entrypoint', 'test', (Get-OscarImage), '-f', "/usr/share/zoneinfo/$Timezone"))) {
                throw "Unknown IANA timezone: $Timezone"
            }
            Set-EnvValue 'OSCAR_TIMEZONE' $Timezone
            Invoke-StorageCommand 'prepare-directories' $null
            Initialize-Tls $Hostname $resolvedTlsSans
            Protect-DeploymentFiles
            if (-not $SkipHostsEntry) { Add-LocalHostsMapping $Hostname }
            Assert-Configured
            if (-not $SkipStart) {
                Invoke-Compose @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240')
                Enable-StorageDatabaseFeatures
                Complete-PendingFreshInit
                if ($env:OSCAR_KEEP_BOOTSTRAP_SECRET -cne 'true') {
                    # Write-SecretFile never replaces an existing file, so overwrite the bootstrap password in place after verifying the leaf is not a reparse point.
                    Clear-BootstrapAdminSecret $adminSecretPath
                    Protect-DeploymentFiles
                }
                $usbScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
                if (Test-Path -LiteralPath $usbScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $usbScript install-agent | Out-Null } catch {} }
                $sandboxScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
                if (Test-Path -LiteralPath $sandboxScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sandboxScript install-agent | Out-Null } catch {} }
                $updateScript = Join-Path $ScriptRoot 'oscar-update.ps1'
                if (Test-Path -LiteralPath $updateScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $updateScript install-agent | Out-Null } catch {} }
                $hostAdminScript = Join-Path $ScriptRoot 'oscar-host-admin.ps1'
                if (Test-Path -LiteralPath $hostAdminScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hostAdminScript install-agent | Out-Null } catch {} }
                Invoke-UpsSubcommand @('install-agent') $true
                Invoke-HostHealthSubcommand @('install', '-Quiet') $true
                if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) { [void](Start-OscarWslKeepalive -ClearPause $true) }
            if (Get-Command Remove-StaleVhdxPendingMarker -ErrorAction SilentlyContinue) { [void](Remove-StaleVhdxPendingMarker) }
                if (Get-Command Install-OscarMaintenanceWorkerTask -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceWorkerTask -ReleaseDir $ScriptRoot) } catch {} }
                if (Get-Command Install-OscarMaintenanceShortcut -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceShortcut -ReleaseDir $ScriptRoot) } catch {} }
            }
            Write-Host "`nOSCAR setup complete: https://${Hostname}:$Port/admin/" -ForegroundColor Green
            Write-ClientAccessInstructions $resolvedTlsSans
        }
        'start' {
            Assert-Administrator; Assert-Docker; Assert-Configured
            Assert-DeploymentPathsSafe
            New-Item -ItemType Directory -Force -Path (Join-Path $ScriptRoot 'ups'), (Join-Path $ScriptRoot 'host-health') | Out-Null
            Initialize-HostIpcDirectories
            Protect-DeploymentFiles
            Assert-DeploymentVolumeOwnership
            Assert-DeploymentImagesAvailable
            Invoke-Compose @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240')
            Enable-StorageDatabaseFeatures
            Complete-PendingFreshInit
            $usbScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
            if (Test-Path -LiteralPath $usbScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $usbScript install-agent | Out-Null } catch {} }
            $sandboxScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
            if (Test-Path -LiteralPath $sandboxScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sandboxScript install-agent | Out-Null } catch {} }
            $updateScript = Join-Path $ScriptRoot 'oscar-update.ps1'
            if (Test-Path -LiteralPath $updateScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $updateScript install-agent | Out-Null } catch {} }
            $hostAdminScript = Join-Path $ScriptRoot 'oscar-host-admin.ps1'
            if (Test-Path -LiteralPath $hostAdminScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hostAdminScript install-agent | Out-Null } catch {} }
            Invoke-UpsSubcommand @('install-agent') $true
            Invoke-HostHealthSubcommand @('install', '-Quiet') $true
            Sync-SetupWslGuestMemoryMaintenance
            Invoke-RemoteAccessSubcommand @('sync')
            if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) { [void](Start-OscarWslKeepalive -ClearPause $true) }
            if (Get-Command Remove-StaleVhdxPendingMarker -ErrorAction SilentlyContinue) { [void](Remove-StaleVhdxPendingMarker) }
            if (Get-Command Install-OscarMaintenanceWorkerTask -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceWorkerTask -ReleaseDir $ScriptRoot) } catch {} }
            if (Get-Command Install-OscarMaintenanceShortcut -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceShortcut -ReleaseDir $ScriptRoot) } catch {} }
        }
        'stop' {
            Assert-Administrator; Assert-Docker; Assert-Configured
            Stop-DeploymentOrdered
            if (Get-Command Stop-OscarWslKeepalive -ErrorAction SilentlyContinue) { [void](Stop-OscarWslKeepalive -SetPause $true) }
            Write-Host 'OSCAR stopped. Persistent application and database data were retained.' -ForegroundColor Green
        }
        'restart' {
            Assert-Administrator; Assert-Docker; Assert-Configured; Assert-DeploymentImagesAvailable
            Assert-DeploymentPathsSafe
            New-Item -ItemType Directory -Force -Path (Join-Path $ScriptRoot 'ups'), (Join-Path $ScriptRoot 'host-health') | Out-Null
            Initialize-HostIpcDirectories
            Protect-DeploymentFiles
            Assert-DeploymentVolumeOwnership
            Stop-DeploymentOrdered
            Invoke-Compose @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240')
            Enable-StorageDatabaseFeatures
            Complete-PendingFreshInit
            $usbScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
            if (Test-Path -LiteralPath $usbScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $usbScript install-agent | Out-Null } catch {} }
            $sandboxScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
            if (Test-Path -LiteralPath $sandboxScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sandboxScript install-agent | Out-Null } catch {} }
            $updateScript = Join-Path $ScriptRoot 'oscar-update.ps1'
            if (Test-Path -LiteralPath $updateScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $updateScript install-agent | Out-Null } catch {} }
            $hostAdminScript = Join-Path $ScriptRoot 'oscar-host-admin.ps1'
            if (Test-Path -LiteralPath $hostAdminScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hostAdminScript install-agent | Out-Null } catch {} }
            Invoke-UpsSubcommand @('install-agent') $true
            Invoke-HostHealthSubcommand @('install', '-Quiet') $true
            Sync-SetupWslGuestMemoryMaintenance
            Invoke-RemoteAccessSubcommand @('sync')
            if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) { [void](Start-OscarWslKeepalive -ClearPause $true) }
            if (Get-Command Remove-StaleVhdxPendingMarker -ErrorAction SilentlyContinue) { [void](Remove-StaleVhdxPendingMarker) }
            if (Get-Command Install-OscarMaintenanceWorkerTask -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceWorkerTask -ReleaseDir $ScriptRoot) } catch {} }
            if (Get-Command Install-OscarMaintenanceShortcut -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceShortcut -ReleaseDir $ScriptRoot) } catch {} }
        }
        'status' {
            Assert-Docker
            Invoke-Compose @('ps')
            $isConfigured = $true
            try { Assert-Configured } catch { $isConfigured = $false }
            if ($isConfigured) {
                Write-Host "OSCAR URL: $(Get-ConfiguredEndpoint)"
                Invoke-RemoteAccessSubcommand @('status')
                Invoke-RpmProxySubcommand @('status') $true
                try { Invoke-UpsSubcommand @('status') $false } catch {}
            }
        }
        'logs' {
            Assert-Docker; Assert-Configured
            $logArguments = @('logs', '--tail', "$Tail")
            if ($Follow) { $logArguments += '--follow' }
            if ($Service -ne 'all') { $logArguments += $Service }
            Invoke-Compose $logArguments
        }
        'support-bundle' {
            $effectiveSupportTail = if ($PSBoundParameters.ContainsKey('Tail')) { $Tail } else { 2500 }
            Export-HostSupportBundle $effectiveSupportTail (-not [string]::IsNullOrWhiteSpace($Destination))
        }
        'site-reference' {
            Export-SiteReference
        }
        'refresh-tls' {
            Invoke-RefreshTls
        }
        'reset-admin-password' {
            if ($PSBoundParameters.ContainsKey('Password') -or -not [string]::IsNullOrEmpty($Password)) {
                throw 'Never pass -Password on the command line (visible in process listings and command history). Prompt interactively or pipe via -PasswordStdin.'
            }
            Assert-Administrator
            Assert-DeploymentPathsSafe
            Assert-Docker
            Assert-BaseConfigured
            Assert-DeploymentVolumeOwnership
            $targetUser = if ($User) { $User.Trim() } else { 'admin' }
            if ($targetUser -cnotmatch '^[A-Za-z0-9._@-]{2,64}$') {
                throw "Invalid -User value: $targetUser"
            }
            if ($targetUser.ToLowerInvariant().StartsWith('svc-fed-')) {
                throw "Cannot reset password on federation service user: $targetUser"
            }

            $newResetPassword = $null
            if ($PasswordStdin) {
                $stdinLine = [Console]::In.ReadLine()
                if ([string]::IsNullOrEmpty($stdinLine)) {
                    throw 'No password supplied on standard input.'
                }
                $newResetPassword = $stdinLine.TrimEnd([char[]]@([char]13, [char]10))
                if ($newResetPassword.Length -lt 14) {
                    throw 'Break-glass password must contain at least 14 characters.'
                }
            } else {
                if ($NonInteractive) {
                    throw 'Use -PasswordStdin for non-interactive break-glass password resets.'
                }
                Write-Host "Break-glass local password recovery for OSCAR user '$targetUser' (>= 14 characters; input is hidden)."
                while ($true) {
                    $firstSec = Read-Host "New password for '$targetUser'" -AsSecureString
                    $secondSec = Read-Host "Confirm password for '$targetUser'" -AsSecureString
                    $firstPtr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($firstSec)
                    $secondPtr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secondSec)
                    try {
                        $firstPlain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($firstPtr)
                        $secondPlain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($secondPtr)
                        if ($firstPlain.Length -lt 14) {
                            Write-Warning 'Use at least 14 characters.'
                            continue
                        }
                        if ($firstPlain -cne $secondPlain) {
                            Write-Warning 'Passwords do not match.'
                            continue
                        }
                        $newResetPassword = $firstPlain
                        break
                    } finally {
                        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($firstPtr)
                        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($secondPtr)
                    }
                }
            }

            $resetActor = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            if ([string]::IsNullOrWhiteSpace($resetActor)) {
                $resetActor = "windows-admin@$env:COMPUTERNAME"
            }
            $toolArgs = @('--state-dir', '/var/lib/oscar', '--user', $targetUser, '--actor', $resetActor)
            if ($MustChange) { $toolArgs += '--must-change' }

            $runningCheck = @()
            try { $runningCheck = @(Get-ComposeOutput @('ps', '--status', 'running', 'oscar')) } catch { $runningCheck = @() }
            $oscarIsRunning = [bool]($runningCheck | Where-Object { $_ -match '\boscar\b' })
            $receiptRaw = ''
            try {
                if ($oscarIsRunning) {
                    try {
                        $liveOut = @(Get-ComposeInputOutput "$newResetPassword`n" (@(
                            'exec', '-T', 'oscar', 'java', '-classpath', '/opt/oscar/lib/*',
                            'org.sensorhub.impl.security.session.BreakGlassAdminResetTool', 'apply-live') + $toolArgs))
                        $receiptRaw = ($liveOut -join "`n").Trim()
                    } catch {
                        $stillRunning = @()
                        try { $stillRunning = @(Get-ComposeOutput @('ps', '--status', 'running', 'oscar')) } catch { $stillRunning = @() }
                        if (-not [bool]($stillRunning | Where-Object { $_ -match '\boscar\b' })) {
                            $offlineOut = @(Get-ExternalInputOutput "$newResetPassword`n" 'docker' (@(
                                'run', '--rm', '--interactive', '--network', 'none', '--cap-drop', 'ALL',
                                '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev',
                                '--workdir', '/var/lib/oscar', '--user', '10001:10001', '--entrypoint', 'java',
                                '--volume', 'oscar_oscar_state:/var/lib/oscar', (Get-OscarImage),
                                '-classpath', '/opt/oscar/lib/*',
                                'org.sensorhub.impl.security.session.BreakGlassAdminResetTool', 'apply-offline') + $toolArgs))
                            $receiptRaw = ($offlineOut -join "`n").Trim()
                        } else {
                            throw "Break-glass live password reset failed: $($_.Exception.Message)"
                        }
                    }
                } else {
                    if (-not (Test-ContainerImage (Get-OscarImage))) {
                        throw "OSCAR container image $(Get-OscarImage) is not loaded."
                    }
                    $offlineOut = @(Get-ExternalInputOutput "$newResetPassword`n" 'docker' (@(
                        'run', '--rm', '--interactive', '--network', 'none', '--cap-drop', 'ALL',
                        '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev',
                        '--workdir', '/var/lib/oscar', '--user', '10001:10001', '--entrypoint', 'java',
                        '--volume', 'oscar_oscar_state:/var/lib/oscar', (Get-OscarImage),
                        '-classpath', '/opt/oscar/lib/*',
                        'org.sensorhub.impl.security.session.BreakGlassAdminResetTool', 'apply-offline') + $toolArgs))
                    $receiptRaw = ($offlineOut -join "`n").Trim()
                }
            } finally {
                $newResetPassword = $null
            }

            try {
                Write-EventLog -LogName Application -Source 'Application' -EntryType Warning -EventId 4724 `
                    -Message "OSCAR BREAK_GLASS_PASSWORD_RESET applied for user '$targetUser' by '$resetActor'." -ErrorAction SilentlyContinue
            } catch {}

            $parsedReceipt = $null
            try { $parsedReceipt = $receiptRaw | ConvertFrom-Json } catch {}
            $appliedMode = if ($parsedReceipt -and $parsedReceipt.mode) { $parsedReceipt.mode } else { 'applied' }
            $revokedCnt = if ($parsedReceipt -and $null -ne $parsedReceipt.revokedSessions) { $parsedReceipt.revokedSessions } else { 0 }
            Write-Host "`nBreak-glass password reset applied for '$targetUser' (mode=$appliedMode, revokedSessions=$revokedCnt, actor=$resetActor)." -ForegroundColor Green
            Write-Host 'Audit trail recorded in /var/lib/oscar/.moduledata/security-break-glass-audit.log and Windows Application Event Log.'
            Write-Host 'Sign in at the browser login page, then enroll a new Passkey for the current domain under Users & Access -> My Account.'
        }
        'upgrade' {
            Assert-Administrator
            Assert-DeploymentPathsSafe
            Assert-OfflineBundleIntegrity
            Assert-Docker; Assert-BaseConfigured
            Assert-UpgradeableEnvironmentBindings
            Assert-UpgradeSourceVersionSupported
            Write-Heading 'Upgrade preflight'
            Invoke-SetupDefragmentWslKernel -AllowPageCacheFallback $false
            $sourceBackupMode = Initialize-UpgradeBackupMode
            Set-RequestedBackupConfiguration $sourceBackupMode
            Assert-CanonicalCredentialBindings
            Assert-DeploymentVolumeOwnership
            Initialize-StoragePaths
            Assert-UniqueLiteralEnvironmentKeys
            $releaseVersion = Get-ReleaseVersion
            Set-EnvValue 'OSCAR_VERSION' $releaseVersion
            Assert-ManagedEnvironmentBindings
            $backupKeyPath = Join-Path $ScriptRoot 'secrets\backup-key.txt'
            if ((Get-ValidatedBackupMode) -ceq 'single' -and -not (Test-Path -LiteralPath $backupKeyPath)) {
                Write-SecretFile $backupKeyPath "$(New-RandomPassword)$(New-RandomPassword)"
            }
            New-Item -ItemType Directory -Force -Path (Join-Path $ScriptRoot 'ups'), (Join-Path $ScriptRoot 'host-health') | Out-Null
            Initialize-HostIpcDirectories
            Protect-DeploymentFiles
            Write-Host "Preparing OSCAR $releaseVersion"
            Prepare-DeploymentImages
            Wait-OscarActiveBackupsBeforeUpgrade $WaitForBackupSeconds
            Invoke-StorageCommand 'prepare-directories' $null
            # The storage workflow keeps its deployment-scoped lock across the
            # ordered stop, PostgreSQL major-version upgrade (when needed), and
            # force-recreated restart. Persistent named volumes are retained throughout.
            Invoke-StorageCommand 'upgrade-state' $null
            Restore-OscarContinualBackupAfterUpgrade
            Enable-StorageDatabaseFeatures
            Complete-PendingFreshInit
            $usbScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
            if (Test-Path -LiteralPath $usbScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $usbScript install-agent | Out-Null } catch {} }
            $sandboxScript = Join-Path $ScriptRoot 'oscar-sandbox.ps1'
            if (Test-Path -LiteralPath $sandboxScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sandboxScript install-agent | Out-Null } catch {} }
            $updateScript = Join-Path $ScriptRoot 'oscar-update.ps1'
            if (Test-Path -LiteralPath $updateScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $updateScript install-agent | Out-Null } catch {} }
            $hostAdminScript = Join-Path $ScriptRoot 'oscar-host-admin.ps1'
            if (Test-Path -LiteralPath $hostAdminScript) { try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $hostAdminScript install-agent | Out-Null } catch {} }
            Invoke-UpsSubcommand @('install-agent') $true
            Invoke-HostHealthSubcommand @('install', '-Quiet') $true
            Sync-SetupWslGuestMemoryMaintenance
            if (Test-Path -LiteralPath (Join-Path $ScriptRoot 'offline-images.tar')) {
                Invoke-RemoteAccessSubcommand @('sync')
            } else {
                Invoke-RemoteAccessSubcommand @('sync', '-Rebuild')
            }
            Invoke-RpmProxySubcommand @('build-image-only') $true
            Invoke-SetupDefragmentWslKernel -AllowPageCacheFallback $true
            if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) { [void](Start-OscarWslKeepalive -ClearPause $true) }
            if (Get-Command Remove-StaleVhdxPendingMarker -ErrorAction SilentlyContinue) { [void](Remove-StaleVhdxPendingMarker) }
            if (Get-Command Install-OscarMaintenanceWorkerTask -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceWorkerTask -ReleaseDir $ScriptRoot) } catch {} }
            if (Get-Command Install-OscarMaintenanceShortcut -ErrorAction SilentlyContinue) { try { [void](Install-OscarMaintenanceShortcut -ReleaseDir $ScriptRoot) } catch {} }
            if ($env:OSCAR_UPDATE_MANAGED -ne '1' -and $env:OSCAR_UPDATE_SKIP_PRUNE -ne '1' -and $env:OSCAR_STORAGE_TEST_MODE -ne '1' -and (Test-Path -LiteralPath $updateScript)) {
                try { & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $updateScript prune-after-upgrade | Out-Null } catch {}
            }
            Write-Host 'Upgrade deployment completed. Persistent OSCAR and PostgreSQL volumes were retained.' -ForegroundColor Green
        }
        'backup' { Invoke-StorageCommand 'backup' $null }
        'backup-verify' {
            if (-not $BackupId -and $StorageAction) { $BackupId = $StorageAction }
            Invoke-StorageCommand 'backup-verify' $null
        }
        'restore' { Invoke-StorageCommand 'restore' $null }
        'archive' { Invoke-StorageCommand 'archive' $StorageAction }
        'ups' {
            $upsForward = New-Object System.Collections.Generic.List[string]
            if (-not [string]::IsNullOrWhiteSpace($StorageAction)) { $upsForward.Add($StorageAction) }
            if (-not [string]::IsNullOrWhiteSpace($HoldAction)) { $upsForward.Add($HoldAction) }
            foreach ($extra in @($RemainingArgs)) {
                if ($null -ne $extra) { $upsForward.Add([string]$extra) }
            }
            $upsScript = Join-Path $ScriptRoot 'oscar-ups.ps1'
            if (-not (Test-Path -LiteralPath $upsScript -PathType Leaf)) { throw 'The OSCAR UPS monitoring script is missing.' }
            $upsCliArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $upsScript) + @($upsForward.ToArray())
            Invoke-External 'powershell.exe' $upsCliArgs
        }
        'host-health' {
            $hhForward = New-Object System.Collections.Generic.List[string]
            if (-not [string]::IsNullOrWhiteSpace($StorageAction)) { $hhForward.Add($StorageAction) }
            if (-not [string]::IsNullOrWhiteSpace($HoldAction)) { $hhForward.Add($HoldAction) }
            foreach ($extra in @($RemainingArgs)) {
                if ($null -ne $extra) { $hhForward.Add([string]$extra) }
            }
            $hhScript = Join-Path $ScriptRoot 'oscar-host-health.ps1'
            if (-not (Test-Path -LiteralPath $hhScript -PathType Leaf)) { throw 'The OSCAR host health telemetry script is missing.' }
            $hhCliArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hhScript) + @($hhForward.ToArray())
            Invoke-External 'powershell.exe' $hhCliArgs
        }
        'host-admin' {
            $haForward = New-Object System.Collections.Generic.List[string]
            if (-not [string]::IsNullOrWhiteSpace($StorageAction)) { $haForward.Add($StorageAction) }
            if (-not [string]::IsNullOrWhiteSpace($HoldAction)) { $haForward.Add($HoldAction) }
            if ($Json) { $haForward.Add('-Json') }
            foreach ($extra in @($RemainingArgs)) {
                if ($null -ne $extra) { $haForward.Add([string]$extra) }
            }
            $haScript = Join-Path $ScriptRoot 'oscar-host-admin.ps1'
            if (-not (Test-Path -LiteralPath $haScript -PathType Leaf)) { throw 'The OSCAR detached host-admin bridge script is missing.' }
            $haCliArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $haScript) + @($haForward.ToArray())
            Invoke-External 'powershell.exe' $haCliArgs
        }
    }
} catch {
    Write-Error $_.Exception.Message
    exit 1
} finally {
    Restore-OscarContinualBackupAfterUpgrade
}
