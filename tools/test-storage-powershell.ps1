[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or $PSVersionTable.PSVersion.Major -ne 5) {
    throw 'This gate must run under Windows PowerShell 5.1 (powershell.exe).'
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '..'))
$storageScript = Join-Path $repoRoot 'dist\release\oscar-storage.ps1'
$usbBackupScript = Join-Path $repoRoot 'dist\release\oscar-usb-backup.ps1'
$sandboxScript = Join-Path $repoRoot 'dist\release\oscar-sandbox.ps1'
$updateScript = Join-Path $repoRoot 'dist\release\oscar-update.ps1'
$remoteAccessScript = Join-Path $repoRoot 'dist\release\oscar-remote-access.ps1'
$rpmProxyScript = Join-Path $repoRoot 'dist\release\oscar-rpm-proxy.ps1'
$upsScript = Join-Path $repoRoot 'dist\release\oscar-ups.ps1'
$hostHealthScript = Join-Path $repoRoot 'dist\release\oscar-host-health.ps1'
$hostAdminScript = Join-Path $repoRoot 'dist\release\oscar-host-admin.ps1'
$setupScript = Join-Path $repoRoot 'dist\release\oscar-setup.ps1'
$hostPrepScript = Join-Path $repoRoot 'dist\release\configure-windows-host.ps1'
$verifyScript = Join-Path $repoRoot 'dist\release\verify-bundle.ps1'
$windowsRuntimeScript = Join-Path $repoRoot 'dist\release\oscar-windows-runtime.ps1'
$migrateWslScript = Join-Path $repoRoot 'dist\release\oscar-migrate-wsl.ps1'
$maintenanceGuiScript = Join-Path $repoRoot 'dist\release\oscar-maintenance-gui.ps1'
$autoinstallUsbScript = Join-Path $repoRoot 'dist\release\ubuntu\create-autoinstall-usb.ps1'
$installerWinLibScript = Join-Path $repoRoot 'dist\release\ubuntu\oscar-installer-win-lib.ps1'
$installerWinScript = Join-Path $repoRoot 'dist\release\ubuntu\oscar-installer-win.ps1'
$offlineBuilderScript = Join-Path $repoRoot 'tools\offline\build-offline-bundle.ps1'
$composeFile = Join-Path $repoRoot 'dist\release\compose.yaml'
$oscarDockerfile = Join-Path $repoRoot 'dist\release\docker\oscar\Dockerfile'
$oscarEntrypoint = Join-Path $repoRoot 'dist\release\docker\oscar\entrypoint.sh'
$releasePowerShellScripts = @($storageScript, $usbBackupScript, $sandboxScript, $updateScript, $remoteAccessScript, $rpmProxyScript, $upsScript, $hostHealthScript, $hostAdminScript, $setupScript, $hostPrepScript, $verifyScript, $windowsRuntimeScript, $migrateWslScript, $maintenanceGuiScript, $autoinstallUsbScript, $installerWinLibScript, $installerWinScript, $offlineBuilderScript)
$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('oscar-storage-ps5-' + [Guid]::NewGuid().ToString('N'))
$createdDockerGroup = $false
$savedRuntimeManifestEnv = $env:OSCAR_RUNTIME_MANIFEST_PATH
$env:OSCAR_RUNTIME_MANIFEST_PATH = Join-Path $temporaryRoot 'isolated-runtime.json'

$expectedDisabledBackupGuidance = 'OSCAR backups are disabled. Re-run upgrade with -BackupMode single -BackupDir <safe-absolute-backup-path> before using backup, verification, pruning, or restore.'
if (-not [IO.File]::ReadAllText($storageScript).Contains($expectedDisabledBackupGuidance)) {
    throw 'PowerShell disabled-backup guidance does not use the supported upgrade parameter names.'
}

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-ScriptParses([string]$Path) {
    $tokens = $null
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) {
        throw "PowerShell 5.1 parser rejected $Path`: $($errors[0].Message)"
    }
}

function Invoke-Verifier([string]$Root) {
    $process = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', (Join-Path $Root 'verify-bundle.ps1')) -Wait -PassThru -WindowStyle Hidden
    return $process.ExitCode
}

function Invoke-StorageLauncher([string]$Path) {
    $process = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $Path, '-Command', 'help') -Wait -PassThru -WindowStyle Hidden
    return $process.ExitCode
}

function Write-TestManifest([string]$Root) {
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('payload.txt', 'verify-bundle.ps1')) {
        $hash = (Get-FileHash -LiteralPath (Join-Path $Root $name) -Algorithm SHA256).Hash.ToLowerInvariant()
        $lines.Add("$hash *$name")
    }
    [IO.File]::WriteAllLines((Join-Path $Root 'SHA256SUMS'), $lines, (New-Object Text.UTF8Encoding($false)))
}

try {
    New-Item -ItemType Directory -Path $temporaryRoot | Out-Null

    foreach ($script in $releasePowerShellScripts) { Assert-ScriptParses $script }
    foreach ($forbidden in @('Path]::GetRelativePath', 'Path]::IsPathFullyQualified')) {
        foreach ($script in $releasePowerShellScripts) {
            Assert-True (-not ([IO.File]::ReadAllText($script).Contains($forbidden))) "$script uses a .NET API absent from Windows PowerShell 5.1: $forbidden"
        }
    }

    # Verify Windows 11 Bare-Metal Autoinstall USB Builder renders LF UTF-8 user-data with USB-NVMe quirks
    $sshPubFixture = Join-Path $temporaryRoot 'id_ed25519.pub'
    [IO.File]::WriteAllText($sshPubFixture, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey fixture@oscar`r`n")
    $renderedUserData = Join-Path $temporaryRoot 'rendered-user-data'
    & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
        -File $autoinstallUsbScript `
        -Hostname 'portal-node-07' `
        -Username 'siteadmin' `
        -SshKeyFile $sshPubFixture `
        -RenderUserDataOnly $renderedUserData | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) 'create-autoinstall-usb.ps1 -RenderUserDataOnly exited non-zero.'
    $renderedBytes = [IO.File]::ReadAllBytes($renderedUserData)
    Assert-True (-not ($renderedBytes -contains [byte]13)) 'Rendered cloud-init user-data must use pure LF line endings (no CR).'
    $renderedText = [IO.File]::ReadAllText($renderedUserData)
    Assert-True ($renderedText.Contains('hostname: portal-node-07')) 'Rendered user-data did not apply custom hostname.'
    Assert-True ($renderedText.Contains('username: siteadmin')) 'Rendered user-data did not apply custom username.'
    Assert-True ($renderedText.Contains('siteadmin ALL=(ALL) NOPASSWD:ALL')) 'Rendered user-data did not update sudoers username.'
    Assert-True ($renderedText.Contains('ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey fixture@oscar')) 'Rendered user-data did not inject SSH authorized_keys.'
    Assert-True ($renderedText.Contains('0bda:9210:u') -and $renderedText.Contains('0bda:9210:k')) 'Rendered user-data is missing USB-NVMe BOT + No-LPM quirks.'
    Assert-True ($renderedText.Contains('/usr/local/bin/oscar-wizard')) 'Rendered user-data is missing first-boot oscar-wizard installer.'
    Assert-True ($renderedText.Contains('stage-oscar.sh" "siteadmin"')) 'Rendered user-data did not pass custom username to stage-oscar.sh.'

    $luksPassFixture = Join-Path $temporaryRoot 'luks-passphrase.txt'
    $adminPassFixture = Join-Path $temporaryRoot 'admin-password.txt'
    [IO.File]::WriteAllText($luksPassFixture, "StrongBareMetalLuks!2026`r`n")
    [IO.File]::WriteAllText($adminPassFixture, "MyStrongPass!2026`r`n")
    $hardenedUserData = Join-Path $temporaryRoot 'rendered-user-data-hardened'
    & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
        -File $autoinstallUsbScript `
        -Hostname 'portal-hardened-01' `
        -Username 'siteadmin' `
        -PasswordFile $adminPassFixture `
        -LuksPassphraseFile $luksPassFixture `
        -RequireSudoPassword `
        -SshKeyFile $sshPubFixture `
        -SshKeysOnly `
        -RenderUserDataOnly $hardenedUserData | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) 'create-autoinstall-usb.ps1 hardened -RenderUserDataOnly exited non-zero.'
    $hardenedText = [IO.File]::ReadAllText($hardenedUserData)
    Assert-True (-not $hardenedText.Contains('NOPASSWD:ALL')) 'Hardened rendered user-data must omit NOPASSWD:ALL when -RequireSudoPassword is set.'
    Assert-True ($hardenedText.Contains('allow-pw: false') -and $hardenedText.Contains('PasswordAuthentication no')) 'Hardened rendered user-data did not enforce SSH keys only.'
    Assert-True ($hardenedText.Contains('"StrongBareMetalLuks!2026"')) 'Hardened rendered user-data did not inject LUKS2 full-disk encryption passphrase.'
    Assert-True ($hardenedText -match 'password:\s*"\$6\$[./0-9A-Za-z]{16}\$[./0-9A-Za-z]{86}"') 'Hardened rendered user-data did not inject a valid SHA-512 ($6$) password hash from -PasswordFile.'

    # Verify Standalone Ubuntu Desktop + Local Firefox Workstation autoinstall profile & GRUB patcher
    $opPassFixture = Join-Path $temporaryRoot 'operator-password.txt'
    [IO.File]::WriteAllText($opPassFixture, "LocalOpPass!2026`r`n")
    $desktopUserData = Join-Path $temporaryRoot 'rendered-user-data-desktop'
    & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
        -File $autoinstallUsbScript `
        -InstallProfile 'desktop' `
        -Hostname 'workstation-01' `
        -Username 'siteadmin' `
        -PasswordFile $adminPassFixture `
        -OperatorUser 'oscarop' `
        -OperatorPasswordFile $opPassFixture `
        -SshKeyFile $sshPubFixture `
        -RenderUserDataOnly $desktopUserData | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) 'create-autoinstall-usb.ps1 desktop -RenderUserDataOnly exited non-zero.'
    $desktopBytes = [IO.File]::ReadAllBytes($desktopUserData)
    Assert-True (-not ($desktopBytes -contains [byte]13)) 'Desktop rendered cloud-init user-data must use pure LF line endings (no CR).'
    $desktopText = [IO.File]::ReadAllText($desktopUserData)
    Assert-True ($desktopText.Contains('id: ubuntu-desktop-minimal') -and -not $desktopText.Contains('id: ubuntu-server')) 'Desktop rendered user-data did not switch source id to ubuntu-desktop-minimal.'
    Assert-True ($desktopText.Contains('renderer: NetworkManager')) 'Desktop rendered user-data is missing NetworkManager renderer.'
    Assert-True ($desktopText.Contains('install-server: false') -and -not $desktopText.Contains('install-server: true')) 'Desktop rendered user-data did not set ssh.install-server: false.'
    Assert-True ($desktopText.Contains('/etc/oscar/install-profile')) 'Desktop rendered user-data is missing /etc/oscar/install-profile marker.'
    Assert-True ($desktopText.Contains('useradd -m -s /bin/bash -c "OSCAR Local Operator" "oscarop"')) 'Desktop rendered user-data did not create non-privileged oscarop user.'
    Assert-True ($desktopText -match 'oscarop:\$6\$[./0-9A-Za-z]{16}\$[./0-9A-Za-z]{86}') 'Desktop rendered user-data did not embed SHA-512 hash for oscarop via chpasswd -e.'
    $desktopTextWithoutOpHash = [regex]::Replace($desktopText, 'oscarop:\$6\$[./0-9A-Za-z]{16}\$[./0-9A-Za-z]{86}', 'oscarop:<SHA512_HASH>')
    Assert-True (-not ($desktopTextWithoutOpHash -match 'usermod[^\n]*oscarop|oscarop[^\n]*(sudo|docker|adm)|NOPASSWD:[^\n]*oscarop')) 'Desktop rendered user-data must never grant sudo, adm, or docker privileges to oscarop.'
    Assert-True ($desktopText.Contains('/home/siteadmin/.ssh/authorized_keys')) 'Desktop rendered user-data did not install admin SSH authorized_keys.'
    Assert-True ($desktopText.Contains('/usr/local/bin/oscar-open-console')) 'Desktop rendered user-data is missing oscar-open-console launcher.'
    Assert-True ($desktopText.Contains('/usr/share/applications/oscar-console.desktop') -and $desktopText.Contains('/etc/skel/Desktop/OSCAR-Console.desktop') -and $desktopText.Contains('/home/oscarop/Desktop/OSCAR-Console.desktop') -and $desktopText.Contains('/home/siteadmin/Desktop/OSCAR-First-Boot-Setup.desktop')) 'Desktop rendered user-data is missing required desktop launcher files.'
    Assert-True ($desktopText.Contains('/usr/local/libexec/oscar-trust-desktop-launchers.sh') -and $desktopText.Contains('/etc/xdg/autostart/oscar-trust-desktop-launchers.desktop') -and $desktopText.Contains('metadata::trusted true') -and $desktopText.Contains('gnome-initial-setup-done') -and $desktopText.Contains('upgrade-26.04-done')) 'Desktop rendered user-data is missing GNOME launcher auto-trust or initial-setup suppression.'
    Assert-True ($desktopText.Contains('/etc/dconf/profile/user') -and $desktopText.Contains('/etc/dconf/db/local.d/00-oscar-workstation') -and $desktopText.Contains("sleep-inactive-ac-type='nothing'") -and $desktopText.Contains('sleep-inactive-ac-timeout=0')) 'Desktop rendered user-data is missing GNOME AC no-sleep dconf policy.'
    Assert-True ($desktopText.Contains('/etc/firefox/policies/policies.json') -and $desktopText.Contains('"OverrideFirstRunPage": ""') -and $desktopText.Contains('"DontCheckDefaultBrowser": true') -and $desktopText.Contains('"ManagedBookmarks"')) 'Desktop rendered user-data is missing baseline Firefox policies.json.'

    $desktopSameUserOut = Join-Path $temporaryRoot 'rendered-user-data-desktop-collide'
    $desktopCollideProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $autoinstallUsbScript,
        '-InstallProfile', 'desktop',
        '-OperatorUser', 'oscaradmin',
        '-RenderUserDataOnly', $desktopSameUserOut) -Wait -PassThru -WindowStyle Hidden
    Assert-True ($desktopCollideProc.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $desktopSameUserOut)) 'create-autoinstall-usb.ps1 -InstallProfile desktop accepted -OperatorUser colliding with Linux admin oscaradmin.'

    $serverGrubPath = Join-Path $temporaryRoot 'server-grub.cfg'
    $desktopGrubPath = Join-Path $temporaryRoot 'desktop-grub.cfg'
    [IO.File]::WriteAllText($serverGrubPath, "set timeout=30`nmenuentry `"Ubuntu Server`" {`n    linux /casper/vmlinuz ---`n    initrd /casper/initrd`n}`nmenuentry `"HWE`" {`n    linux /casper/hwe-vmlinuz ---`n}`n", (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($desktopGrubPath, "set timeout=30`nmenuentry `"Try or Install Ubuntu`" {`n    linux /casper/vmlinuz quiet splash ---`n    initrd /casper/initrd`n}`nmenuentry `"Try or Install Ubuntu 26.04`" {`n    linux /casper/vmlinuz --- quiet splash`n    initrd /casper/initrd`n}`n", (New-Object Text.UTF8Encoding($false)))
    foreach ($gp in @($serverGrubPath, $desktopGrubPath)) {
        & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
            -File $autoinstallUsbScript -PatchGrubCfgOnly $gp | Out-Null
        Assert-True ($LASTEXITCODE -eq 0) "create-autoinstall-usb.ps1 -PatchGrubCfgOnly failed on $gp."
    }
    $serverGrubOnce = [IO.File]::ReadAllText($serverGrubPath)
    $desktopGrubOnce = [IO.File]::ReadAllText($desktopGrubPath)
    Assert-True ($serverGrubOnce.Contains('set timeout=5') -and -not $serverGrubOnce.Contains('set timeout=30')) 'Server grub.cfg timeout was not updated to 5.'
    Assert-True ($serverGrubOnce.Contains('linux /casper/vmlinuz autoinstall ds=nocloud usb-storage.quirks=0bda:9210:u') -and $serverGrubOnce.Contains('linux /casper/hwe-vmlinuz autoinstall ds=nocloud usb-storage.quirks=0bda:9210:u')) 'Server grub.cfg kernel lines were not patched with autoinstall ds=nocloud and USB quirks.'
    Assert-True ($desktopGrubOnce.Contains('set timeout=5') -and $desktopGrubOnce.Contains('linux /casper/vmlinuz quiet splash autoinstall ds=nocloud usb-storage.quirks=0bda:9210:u') -and $desktopGrubOnce.Contains('linux /casper/vmlinuz autoinstall ds=nocloud usb-storage.quirks=0bda:9210:u') -and $desktopGrubOnce.Contains('--- quiet splash') -and $desktopGrubOnce.Contains('usbcore.quirks=0bda:9210:k')) 'Desktop grub.cfg quiet splash / Ubuntu 26.04 --- quiet splash lines were not patched with autoinstall ds=nocloud and USB quirks.'
    foreach ($gp in @($serverGrubPath, $desktopGrubPath)) {
        & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
            -File $autoinstallUsbScript -PatchGrubCfgOnly $gp | Out-Null
        Assert-True ($LASTEXITCODE -eq 0) "Second idempotent -PatchGrubCfgOnly run failed on $gp."
    }
    Assert-True (([IO.File]::ReadAllText($serverGrubPath)) -ceq $serverGrubOnce) 'Server grub.cfg patching is not idempotent.'
    Assert-True (([IO.File]::ReadAllText($desktopGrubPath)) -ceq $desktopGrubOnce) 'Desktop grub.cfg patching is not idempotent.'

    $resetCliRejectProcess = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $setupScript, '-Command', 'reset-admin-password', '-Password', 'LeakedCliPassword!2026') -Wait -PassThru -WindowStyle Hidden
    Assert-True ($resetCliRejectProcess.ExitCode -ne 0) 'oscar-setup.ps1 reset-admin-password accepted a plaintext -Password on the command line.'

    # Regression gate: oscar-setup.ps1 must never reference undefined Get-EnvValue / Get-EnvironmentValue (use Get-ConfiguredEnvValue)
    $setupRawText = [IO.File]::ReadAllText($setupScript)
    Assert-True ($setupRawText -notmatch '\bGet-EnvValue\b' -and $setupRawText -notmatch '\bGet-EnvironmentValue\b') `
        'oscar-setup.ps1 contains undefined Get-EnvValue or Get-EnvironmentValue call; use Get-ConfiguredEnvValue.'
    $setupTokens = $null; $setupParseErrors = $null
    $setupAst = [System.Management.Automation.Language.Parser]::ParseFile($setupScript, [ref]$setupTokens, [ref]$setupParseErrors)
    Assert-True ($setupParseErrors.Count -eq 0) 'oscar-setup.ps1 failed PowerShell AST syntax parsing.'
    $setupFunctions = @{}
    foreach ($fnAst in $setupAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $setupFunctions[$fnAst.Name] = $true
    }
    Assert-True ($setupFunctions.ContainsKey('Get-ConfiguredEnvValue')) 'oscar-setup.ps1 is missing Get-ConfiguredEnvValue.'

    # Verify oscar-rpm-proxy.ps1 status exits 0 cleanly when unconfigured
    $rpmStatusDir = Join-Path $temporaryRoot 'rpm-proxy-unconfigured'
    $prevRpmStateDir = $env:OSCAR_RPM_PROXY_STATE_DIR
    try {
        $env:OSCAR_RPM_PROXY_STATE_DIR = $rpmStatusDir
        $rpmStatusProcess = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $rpmProxyScript, 'status') -Wait -PassThru -WindowStyle Hidden
        Assert-True ($rpmStatusProcess.ExitCode -eq 0) 'oscar-rpm-proxy.ps1 status failed when unconfigured.'
    } finally {
        $env:OSCAR_RPM_PROXY_STATE_DIR = $prevRpmStateDir
    }

    . $setupScript -Command help -TlsSan @('192.168.0.61,oscar-site.example-tailnet.ts.net', '192.168.0.61') -NoAutoNetworkSans | Out-Null
    $resolvedTlsSans = @(Get-TlsSubjectAlternativeNames 'oscar.local')
    Assert-True (($resolvedTlsSans -join '|') -ceq 'oscar.local|192.168.0.61|oscar-site.example-tailnet.ts.net') `
        'Windows TLS SAN resolution did not deduplicate the configured LAN/Tailscale names.'
    Assert-True ((Get-TlsSanExtension $resolvedTlsSans) -ceq 'DNS:oscar.local,IP:192.168.0.61,DNS:oscar-site.example-tailnet.ts.net') `
        'Windows TLS SAN resolution did not classify DNS and IP certificate names correctly.'
    $invalidTlsSanRejected = $false
    try {
        $TlsSan = @('invalid SAN')
        [void](Get-TlsSubjectAlternativeNames 'oscar.local')
    } catch { $invalidTlsSanRejected = $true }
    Assert-True $invalidTlsSanRejected 'Windows TLS SAN resolution accepted an invalid name.'

    $TlsSan = @()
    $TlsMode = 'self-signed'
    $NoAutoNetworkSans = $false
    function Get-OscarNetworkIpAddresses {
        @(
            [pscustomobject]@{ AddressState='Preferred'; InterfaceAlias='Tailscale'; IPAddress='100.86.149.49' },
            [pscustomobject]@{ AddressState='Preferred'; InterfaceAlias='Tailscale'; IPAddress='fd7a:115c:a1e0::f139:9532' },
            [pscustomobject]@{ AddressState='Preferred'; InterfaceAlias='Ethernet'; IPAddress='192.168.0.61' },
            [pscustomobject]@{ AddressState='Preferred'; InterfaceAlias='Ethernet'; IPAddress='fd5b:ad6:c937:50f1::1234' },
            [pscustomobject]@{ AddressState='Preferred'; InterfaceAlias='vEthernet (WSL)'; IPAddress='172.20.0.1' }
        )
    }
    function Get-OscarTailscaleDnsName { 'node.example-tailnet.ts.net.' }
    $autoTlsSans = @(Get-TlsSubjectAlternativeNames 'oscar.local')
    Assert-True (($autoTlsSans -join '|') -ceq 'oscar.local|100.86.149.49|fd7a:115c:a1e0::f139:9532|192.168.0.61|node.example-tailnet.ts.net') `
        'Windows automatic TLS SAN discovery included a container/temporary address or missed LAN/Tailscale identity.'
    Remove-Item Function:\Get-OscarNetworkIpAddresses, Function:\Get-OscarTailscaleDnsName -Force

    $physicalRelease = Join-Path $temporaryRoot 'release-physical'
    $aliasRelease = Join-Path $temporaryRoot 'release-junction'
    New-Item -ItemType Directory -Path $physicalRelease | Out-Null
    Copy-Item -LiteralPath $storageScript -Destination (Join-Path $physicalRelease 'oscar-storage.ps1')
    Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\.env.example') -Destination (Join-Path $physicalRelease '.env.example')
    New-Item -ItemType Junction -Path $aliasRelease -Target $physicalRelease | Out-Null
    Assert-True ((Invoke-StorageLauncher (Join-Path $physicalRelease 'oscar-storage.ps1')) -eq 0) `
        'The physical Windows storage launcher fixture did not start.'
    Assert-True ((Invoke-StorageLauncher (Join-Path $aliasRelease 'oscar-storage.ps1')) -ne 0) `
        'The Windows storage launcher accepted a junction/reparse release alias.'

    # Windows packaging consumes the same Linux Compose contract. Validate it
    # here as plain text so PowerShell release builds cannot silently weaken it.
    $compose = [IO.File]::ReadAllText($composeFile)
    $oscarService = [Text.RegularExpressions.Regex]::Match(
        $compose, '^  oscar:\r?\n.*?(?=^  postgres:)',
        [Text.RegularExpressions.RegexOptions]::Multiline -bor [Text.RegularExpressions.RegexOptions]::Singleline).Value
    $nativeTmpfs = '/run/oscar-native:rw,exec,nosuid,nodev,size=256m,mode=0700,uid=10001,gid=10001'
    Assert-True ($oscarService.Contains('- /tmp:rw,noexec,nosuid,nodev')) 'Compose does not keep OSCAR /tmp noexec.'
    Assert-True ($oscarService.Contains("- $nativeTmpfs")) 'Compose is missing the bounded owner-only executable native tmpfs.'
    Assert-True (([Text.RegularExpressions.Regex]::Matches($compose, [Text.RegularExpressions.Regex]::Escape($nativeTmpfs))).Count -eq 1) 'The executable native tmpfs must be scoped to OSCAR only.'
    Assert-True ($oscarService.Contains('test -f /tmp/oscar-ready && curl --silent --show-error --fail --output /dev/null http://127.0.0.1:8282/login')) `
        'Compose health must require application readiness and fail on HTTP errors against /login.'
    $sandboxCompose = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\compose.sandbox.yaml'))
    Assert-True ($sandboxCompose.Contains('test -f /tmp/oscar-ready && curl --silent --show-error --fail --output /dev/null http://127.0.0.1:8282/login')) `
        'Sandbox compose health must require application readiness and fail on HTTP errors against /login.'
    foreach ($g1Flag in @(
        '-XX:+UseCompactObjectHeaders',
        '-XX:G1PeriodicGCInterval=300000',
        '-XX:+G1PeriodicGCInvokesConcurrent',
        '-XX:MinHeapFreeRatio=15',
        '-XX:MaxHeapFreeRatio=35')) {
        Assert-True ($oscarService.Contains($g1Flag)) "Compose oscar service is missing G1GC/JDK25 flag: $g1Flag"
    }
    $postgresService = [Text.RegularExpressions.Regex]::Match(
        $compose, '^  postgres:\r?\n.*?(?=^volumes:)',
        [Text.RegularExpressions.RegexOptions]::Multiline -bor [Text.RegularExpressions.RegexOptions]::Singleline).Value
    Assert-True ($postgresService.Contains('    shm_size: 256m')) `
        'Compose postgres service must configure shm_size: 256m so PostgreSQL 16 parallel maintenance cannot exhaust default 64 MiB /dev/shm.'

    $dockerfile = [IO.File]::ReadAllText($oscarDockerfile)
    Assert-True ($dockerfile.Contains('/var/lib/oscar /run/oscar-native')) 'The OSCAR image is missing its private native-tmpfs mount point.'
    Assert-True ($dockerfile -match 'apt-get install --yes --no-install-recommends [^\r\n]*\bpigz\b') `
        'The OSCAR image Dockerfile must install pigz for parallel backup compression and decompression.'
    Assert-True ($dockerfile -notmatch 'apt-get purge [^\r\n]*\bpigz\b') `
        'The OSCAR image Dockerfile must retain pigz after purging compiler packages.'
    $entrypoint = [IO.File]::ReadAllText($oscarEntrypoint)
    Assert-True ($entrypoint.Contains('READY_FILE=/tmp/oscar-ready')) 'The OSCAR entrypoint is missing the application-readiness path.'
    Assert-True ($entrypoint.Contains('rm -f -- "${READY_FILE}" "${READY_FILE}.tmp"')) `
        'The OSCAR entrypoint does not clear stale readiness before JVM startup.'
    $javaOptionsIndex = $entrypoint.IndexOf('exec java ${JAVA_OPTS:-}')
    Assert-True ($javaOptionsIndex -ge 0) 'The OSCAR entrypoint is missing its managed Java launch.'
    foreach ($managedProperty in @(
        '-Djava.io.tmpdir="${NATIVE_TMP_DIR}"',
        '-Dorg.bytedeco.javacpp.cachedir="${NATIVE_TMP_DIR}/javacpp"',
        '-Doscar.data.tmpdir=/tmp')) {
        Assert-True ($entrypoint.IndexOf($managedProperty) -gt $javaOptionsIndex) "Managed JVM property must follow JAVA_OPTS: $managedProperty"
    }
    Assert-True ($entrypoint.Contains('if [ -n "${_JAVA_OPTIONS:-}" ]')) 'The OSCAR entrypoint must reject late _JAVA_OPTIONS overrides.'

    $bundle = Join-Path $temporaryRoot 'bundle'
    New-Item -ItemType Directory -Path $bundle | Out-Null
    Copy-Item -LiteralPath $verifyScript -Destination (Join-Path $bundle 'verify-bundle.ps1')
    [IO.File]::WriteAllText((Join-Path $bundle 'payload.txt'), "verified payload`n", (New-Object Text.UTF8Encoding($false)))
    Write-TestManifest $bundle
    Assert-True ((Invoke-Verifier $bundle) -eq 0) 'The exact bundle inventory failed verification under Windows PowerShell 5.1.'
    [IO.File]::WriteAllText((Join-Path $bundle 'payload.txt'), "modified after receipt`n", (New-Object Text.UTF8Encoding($false)))
    Assert-True ((Invoke-Verifier $bundle) -ne 0) 'The Windows verifier trusted a stale receipt after payload mutation.'
    [IO.File]::WriteAllText((Join-Path $bundle 'payload.txt'), "verified payload`n", (New-Object Text.UTF8Encoding($false)))
    Write-TestManifest $bundle
    [IO.File]::WriteAllText((Join-Path $bundle 'extra.msi'), 'unmanifested', (New-Object Text.UTF8Encoding($false)))
    Assert-True ((Invoke-Verifier $bundle) -ne 0) 'The Windows verifier accepted an unmanifested installer.'
    Remove-Item -LiteralPath (Join-Path $bundle 'extra.msi') -Force
    New-Item -ItemType Directory -Path (Join-Path $bundle 'secrets'), (Join-Path $bundle 'tls'), (Join-Path $bundle 'pre-restore-20261030T010000Z-deadbeef\secrets'), (Join-Path $bundle 'pre-restore-20261030T010000Z-deadbeef\tls') -Force | Out-Null
    foreach ($runtimeFile in @(
        '.env',
        '.oscar-init-state',
        'secrets\oscar-admin-password.txt',
        'secrets\oscar-db-password.txt',
        'secrets\postgres-bootstrap-password.txt',
        'secrets\backup-key.txt',
        'tls\server.crt',
        'tls\server.key',
        'pre-restore-20261030T010000Z-deadbeef\.env',
        'pre-restore-20261030T010000Z-deadbeef\secrets\backup-key.txt',
        'pre-restore-20261030T010000Z-deadbeef\tls\server.crt'
    )) {
        [IO.File]::WriteAllText((Join-Path $bundle $runtimeFile), "state`n", (New-Object Text.UTF8Encoding($false)))
    }
    Assert-True ((Invoke-Verifier $bundle) -eq 0) 'The Windows verifier rejected initialized OSCAR runtime state during post-init verify/upgrade.'
    [IO.File]::WriteAllText((Join-Path $bundle 'secrets\extra.exe'), 'unmanifested', (New-Object Text.UTF8Encoding($false)))
    Assert-True ((Invoke-Verifier $bundle) -ne 0) 'The Windows verifier accepted an unmanifested file inside secrets.'
    Remove-Item -LiteralPath (Join-Path $bundle 'secrets\extra.exe') -Force
    Add-Content -LiteralPath (Join-Path $bundle 'SHA256SUMS') -Value ([IO.File]::ReadAllLines((Join-Path $bundle 'SHA256SUMS'))[0])
    Assert-True ((Invoke-Verifier $bundle) -ne 0) 'The Windows verifier accepted a duplicate manifest path.'

    $env:OSCAR_STORAGE_TEST_MODE = '1'
    . $storageScript -Command help | Out-Null

    $storageStopOrder = & {
        $captured = New-Object System.Collections.Generic.List[string]
        function Invoke-Compose([string[]]$Arguments) {
            [void]$captured.Add([string]::Join(' ', $Arguments))
        }
        Stop-DeploymentOrdered
        [string]::Join(';', $captured)
    }
    Assert-True ($storageStopOrder -ceq 'stop gateway;stop oscar;stop postgres') `
        'Windows storage stop is not dependency ordered.'

    # Exercise the real Windows volume-handle durability barrier. This catches
    # PS 5.1 native-argument binding regressions that a parser/static gate
    # cannot see (notably the signed interpretation of 0x80000000).
    Sync-DurableMetadata $temporaryRoot

    $storageSource = [IO.File]::ReadAllText($storageScript)
    $setupSource = [IO.File]::ReadAllText($setupScript)
    foreach ($restoreCommand in @(
        'tar --no-same-owner --no-overwrite-dir --strip-components=1 -C /state -I "$gz_dec" -xf /restore-state.tar.gz',
        'tar --no-same-owner --no-overwrite-dir --strip-components=1 -C /archive -I "$gz_dec" -xf /restore-archive.tar.gz')) {
        Assert-True (([Text.RegularExpressions.Regex]::Matches(
            $storageSource, [Text.RegularExpressions.Regex]::Escape($restoreCommand))).Count -eq 1) `
            "Restore extraction can overwrite mounted-root metadata or lacks pigz/gzip decompression parity: $restoreCommand"
    }
    foreach ($compressionToken in @(
        'gz_comp="pigz -1 -p $procs"',
        'gz_comp="pigz -0 -p $procs"',
        '/state/files/videos/retained-media',
        "gz_comp='gzip -1'",
        'tar --hard-dereference --exclude=''./archive''',
        'tar --hard-dereference --exclude=''./.oscar-storage-root''',
        '-I "$gz_comp" -cf - .',
        'if tee /output.tar.gz; then')) {
        Assert-True ($storageSource.Contains($compressionToken)) `
            "Windows backup creation is missing parallel pigz/gzip streaming compression token: $compressionToken"
    }
    Assert-True ($storageSource.Contains('for entry in lib web rules models documentation trusted_certificates config logback.xml; do') -and
        $storageSource.Contains("--exclude='./rules' --exclude='./models' --exclude='./documentation'")) `
        'Windows state backup must validate and exclude the image-owned /state/models symlink.'
    $prepareImagesStart = $setupSource.IndexOf('function Prepare-DeploymentImages', [StringComparison]::Ordinal)
    $prepareImagesEnd = $setupSource.IndexOf('function Initialize-Tls', $prepareImagesStart, [StringComparison]::Ordinal)
    Assert-True ($prepareImagesStart -ge 0 -and $prepareImagesEnd -gt $prepareImagesStart) `
        'Could not isolate Windows connected image preparation.'
    $prepareImagesSource = $setupSource.Substring($prepareImagesStart, $prepareImagesEnd - $prepareImagesStart)
    & {
        $ScriptRoot = Join-Path $temporaryRoot 'connected-image-preparation'
        New-Item -ItemType Directory -Path $ScriptRoot | Out-Null
        $script:ImagesBuilt = $false
        $script:GatewayPresent = $true
        $script:ImagePreparationActions = New-Object System.Collections.Generic.List[string]
        function Get-RequiredImages { return @('oscar:test', 'oscar-postgis:test', 'gateway:test') }
        function Test-ContainerImage([string]$Image) {
            switch ($Image) {
                'oscar:test' { return $script:ImagesBuilt }
                'oscar-postgis:test' { return $script:ImagesBuilt }
                'gateway:test' { return $script:GatewayPresent }
                default { return $false }
            }
        }
        function Write-Heading([string]$Message) {}
        function Invoke-External([string]$Program, [string[]]$Arguments) { throw 'Offline import was not expected.' }
        function Build-ConnectedDeploymentImages {
            $script:ImagePreparationActions.Add('build-local')
            $script:ImagesBuilt = $true
        }
        function Invoke-Compose([string[]]$Arguments) {
            $action = [string]::Join('|', $Arguments)
            $script:ImagePreparationActions.Add($action)
            switch ($action) {
                'pull|gateway' { $script:GatewayPresent = $true }
                default { throw "Unexpected Compose action: $action" }
            }
        }
        Invoke-Expression $prepareImagesSource

        Prepare-DeploymentImages
        Assert-True ($script:ImagePreparationActions.Count -eq 1 -and
            $script:ImagePreparationActions[0] -ceq 'build-local') `
            'Windows connected image preparation pulled an already-cached gateway image.'

        $script:ImagesBuilt = $false
        $script:GatewayPresent = $false
        $script:ImagePreparationActions.Clear()
        Prepare-DeploymentImages
        Assert-True ($script:ImagePreparationActions.Count -eq 2 -and
            $script:ImagePreparationActions[0] -ceq 'build-local' -and
            $script:ImagePreparationActions[1] -ceq 'pull|gateway') `
            'Windows connected image preparation did not pull a genuinely missing gateway image.'

        $script:ImagesBuilt = $true
        $script:GatewayPresent = $true
        $script:ImagePreparationActions.Clear()
        Prepare-DeploymentImages
        Assert-True ($script:ImagePreparationActions.Count -eq 1 -and
            $script:ImagePreparationActions[0] -ceq 'build-local') `
            'Windows connected image preparation trusted stale mutable local image tags.'
    }
    Assert-True ($setupSource.Contains("'build', '--build-arg', `"OSCAR_VERSION=`$version`", '--tag', `"oscar:`$version`"")) `
        'Windows connected setup does not build the OSCAR image from its exact local release context.'
    Assert-True ($setupSource.Contains("'build', '--platform', `$postgisPlatform, '--build-arg', `"OSCAR_VERSION=`$version`"")) `
        'Windows connected setup does not preserve the configured PostgreSQL build platform.'
    Assert-True (-not $setupSource.Contains('BUILDX_BAKE_ENTITLEMENTS_FS')) `
        'Windows setup disables Bake filesystem checks instead of using bounded build contexts.'
    # The storage launcher has 19 bounded shell adapters after retiring both
    # the cumulative WAL-archive tar helper and its prune-intent helper, then
    # adding the authenticated CURRENT-pointer helper plus the locked legacy
    # cleanup and config-aware journal migration. Setup retains 4 bounded adapters (TLS expiry check, 2-tier Local Site
    # Root CA + leaf certificate generation, TLS key-pair match check, and
    # support-bundle offline state extraction). Keep these exact counts so
    # every future native-shell call still receives an explicit safety review.
    foreach ($astFixture in @(
        @{ Path = $setupScript; ExpectedShellRuns = 4 },
        @{ Path = $hostPrepScript; ExpectedShellRuns = 0 },
        @{ Path = $storageScript; ExpectedShellRuns = 26 })) {
        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($astFixture.Path, [ref]$tokens, [ref]$parseErrors)
        Assert-True ($parseErrors.Count -eq 0) "Could not build the PowerShell AST inventory for $($astFixture.Path)."
        $literalValues = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.StringConstantExpressionAst] -or
                $node -is [Management.Automation.Language.ExpandableStringExpressionAst]
        }, $true) | ForEach-Object { [string]$_.Value })
        foreach ($forbiddenValue in @('-c', '--command', '$@')) {
            Assert-True (-not ($literalValues -ccontains $forbiddenValue)) `
                "$($astFixture.Path) contains a forbidden native shell/SQL argv literal: $forbiddenValue"
        }
        $shellRuns = @($ast.FindAll({
            param($node)
            if ($node -isnot [Management.Automation.Language.CommandAst]) { return $false }
            $values = @($node.FindAll({
                param($child)
                $child -is [Management.Automation.Language.StringConstantExpressionAst]
            }, $true) | ForEach-Object { [string]$_.Value })
            return ($values -ccontains '--entrypoint' -and $values -ccontains 'sh')
        }, $true))
        Assert-True ($shellRuns.Count -eq $astFixture.ExpectedShellRuns) `
            "$($astFixture.Path) entrypoint-sh inventory changed: expected $($astFixture.ExpectedShellRuns), found $($shellRuns.Count)."
        foreach ($shellRun in $shellRuns) {
            Assert-True ($shellRun.GetCommandName() -cin @('Get-DockerShellInputOutput', 'Get-ComposeShellInputOutput', 'Invoke-DockerShellInput')) `
                "$($astFixture.Path) has an entrypoint-sh call outside the bounded stdin adapters: $($shellRun.GetCommandName())"
        }
    }

    # Exercise native Windows PowerShell array binding for the OSCAR 4.0.0 locked
    # upgrade transition: ordered stops precede the side-by-side PostgreSQL major
    # upgrade check, config validation, and Compose up; superseded PG directories
    # are removed ONLY after Compose up succeeds, and any startup failure after a
    # PG major upgrade triggers instant zero-copy rollback.
    & {
        $actions = New-Object System.Collections.Generic.List[string]
        function Invoke-Compose([string[]]$Arguments) {
            $joined = [string]::Join(' ', $Arguments)
            switch -CaseSensitive ($joined) {
                'stop gateway' { [void]$actions.Add('stop-gateway'); return }
                'stop oscar' { [void]$actions.Add('stop-oscar'); return }
                'config --quiet' { [void]$actions.Add('config'); return }
                'up --detach --force-recreate --no-build --pull never --wait --wait-timeout 240' {
                    [void]$actions.Add('start'); return
                }
                default { throw "Unexpected Windows upgrade Compose action: $joined" }
            }
        }
        function Invoke-PostgresMajorUpgradeIfNeeded {
            [void]$actions.Add('pg-upgrade-check')
            return $null
        }
        Invoke-UpgradePersistentState | Out-Null
        Assert-True (($actions -join '|') -ceq 'stop-gateway|stop-oscar|pg-upgrade-check|config|start') `
            "Windows locked upgrade transition ordering is incorrect: $($actions -join '|')"
    }
    & {
        $actions = New-Object System.Collections.Generic.List[string]
        function Invoke-Compose([string[]]$Arguments) {
            $joined = [string]::Join(' ', $Arguments)
            switch -CaseSensitive ($joined) {
                'stop gateway' { [void]$actions.Add('stop-gateway'); return }
                'stop oscar' { [void]$actions.Add('stop-oscar'); return }
                'config --quiet' { [void]$actions.Add('config'); return }
                'up --detach --force-recreate --no-build --pull never --wait --wait-timeout 240' {
                    [void]$actions.Add('start'); return
                }
                default { throw "Unexpected Windows major-upgrade Compose action: $joined" }
            }
        }
        function Invoke-PostgresMajorUpgradeIfNeeded {
            [void]$actions.Add('pg-upgrade-check')
            return [pscustomobject]@{
                SourceMajor = '16'
                TargetMajor = '19'
                PostgresImage = 'oscar-postgis:test'
                StageVolume = 'oscar_pg_stage_mock'
            }
        }
        function Remove-SupersededPostgresMajorDir([string]$SourceMajor, [string]$TargetMajor, [string]$PostgresImage, [string]$VolumeName) {
            [void]$actions.Add("pg-cleanup:$SourceMajor->$TargetMajor")
        }
        function docker { return }
        Invoke-UpgradePersistentState | Out-Null
        Assert-True (($actions -join '|') -ceq 'stop-gateway|stop-oscar|pg-upgrade-check|config|start|pg-cleanup:16->19') `
            "Windows side-by-side PG major upgrade cleanup ordering is incorrect: $($actions -join '|')"
    }
    & {
        $actions = New-Object System.Collections.Generic.List[string]
        function Invoke-PostgresMajorUpgradeIfNeeded {
            [void]$actions.Add('pg-upgrade-failed'); throw 'injected pg major upgrade failure'
        }
        function Invoke-Compose([string[]]$Arguments) {
            $joined = [string]::Join(' ', $Arguments)
            if ($joined -ceq 'stop gateway') { [void]$actions.Add('stop-gateway'); return }
            if ($joined -ceq 'stop oscar') { [void]$actions.Add('stop-oscar'); return }
            if ($joined.StartsWith('up ')) { [void]$actions.Add('UNSAFE-START'); return }
            throw "Unexpected Windows failure-path Compose action: $joined"
        }
        $failed = $false
        try { Invoke-UpgradePersistentState | Out-Null } catch { $failed = $true }
        Assert-True $failed 'Windows locked upgrade transition ignored PostgreSQL major upgrade failure.'
        Assert-True (-not $actions.Contains('UNSAFE-START')) `
            'Windows locked upgrade transition restarted after PostgreSQL major upgrade failure.'
    }
    & {
        $actions = New-Object System.Collections.Generic.List[string]
        function Invoke-PostgresMajorUpgradeIfNeeded {
            [void]$actions.Add('pg-upgrade-check')
            return [pscustomobject]@{
                SourceMajor = '16'
                TargetMajor = '19'
                PostgresImage = 'oscar-postgis:test'
                StageVolume = 'oscar_pg_stage_mock'
            }
        }
        function Invoke-Compose([string[]]$Arguments) {
            $joined = [string]::Join(' ', $Arguments)
            switch -CaseSensitive ($joined) {
                'stop gateway' { [void]$actions.Add('stop-gateway'); return }
                'stop oscar' { [void]$actions.Add('stop-oscar'); return }
                'config --quiet' { [void]$actions.Add('config'); return }
                'up --detach --force-recreate --no-build --pull never --wait --wait-timeout 240' {
                    [void]$actions.Add('start-failed'); throw 'injected compose up failure'
                }
                default { throw "Unexpected Windows rollback Compose action: $joined" }
            }
        }
        function Stop-DeploymentOrdered { [void]$actions.Add('rollback-stop') }
        function Invoke-RollbackSideBySidePostgresUpgrade([string]$TargetMajor, [string]$SourceMajor, [string]$PostgresImage, [string]$VolumeName) {
            [void]$actions.Add("pg-rollback:$TargetMajor->$SourceMajor")
        }
        function Remove-SupersededPostgresMajorDir { [void]$actions.Add('UNSAFE-CLEANUP') }
        function docker { return }
        $failed = $false
        try { Invoke-UpgradePersistentState | Out-Null } catch { $failed = $true }
        Assert-True $failed 'Windows upgrade swallowed compose up failure after PG major upgrade.'
        Assert-True (($actions -join '|') -ceq 'stop-gateway|stop-oscar|pg-upgrade-check|config|start-failed|rollback-stop|pg-rollback:19->16') `
            "Windows side-by-side PG rollback ordering is incorrect: $($actions -join '|')"
    }
    Assert-True ($storageSource.Contains('$writeThroughFlag = [uint32]2147483648')) `
        'The Windows durability barrier does not construct FILE_FLAG_WRITE_THROUGH as an unsigned value.'
    Assert-True (-not $storageSource.Contains(', 0x80000000,')) `
        'A signed high-bit CreateFile flag is still passed directly under Windows PowerShell 5.1.'
    foreach ($source in @($storageSource, $setupSource)) {
        Assert-True (-not $source.Contains('{{ index ')) `
            'A Windows launcher still passes a quoted Go-template index expression through PowerShell 5 native argument marshalling.'
    }
    # UID0 cannot safely inherit the OSCAR image's mode-0700 /var/lib/oscar
    # workdir. Require every root helper in both Windows launchers to select a
    # neutral cwd explicitly. The setup inventory includes the read-only TLS
    # fingerprint helper; all helpers are capability-free except the read-only
    # backup verifier's single DAC_READ_SEARCH bridge.
    $rootHelperLines = @(
        @($setupSource, $storageSource) |
            ForEach-Object { $_ -split "`r?`n" } |
            Where-Object { $_.Contains("'--user', '0'") -or $_.Contains("'--user', '0:0'") })
    Assert-True ($rootHelperLines.Count -eq 17) 'Windows root-helper inventory changed unexpectedly.'
    foreach ($rootHelperLine in $rootHelperLines) {
        Assert-True ($rootHelperLine.Contains("'--workdir', '/'") ) `
            'A Windows root helper inherited an image-owned working directory.'
    }
    $postgresVerifierStart = $storageSource.IndexOf('function Confirm-PostgresBaseBackup', [StringComparison]::Ordinal)
    $postgresVerifierEnd = $storageSource.IndexOf('function Confirm-Backup(', $postgresVerifierStart, [StringComparison]::Ordinal)
    Assert-True ($postgresVerifierStart -ge 0 -and $postgresVerifierEnd -gt $postgresVerifierStart) `
        'Could not isolate the Windows PostgreSQL backup verifier.'
    $postgresVerifierSource = $storageSource.Substring($postgresVerifierStart, $postgresVerifierEnd - $postgresVerifierStart)
    Assert-True ($postgresVerifierSource.Contains("'--cap-drop', 'ALL', '--cap-add', 'DAC_READ_SEARCH'") -and
        $postgresVerifierSource.Contains("'--workdir', '/', '--user', '0:0', '--entrypoint', 'pg_verifybackup'") -and
        -not $postgresVerifierSource.Contains("'--user', '999:999', '--entrypoint', 'pg_verifybackup'")) `
        'Windows pg_verifybackup must use only the read/search bridge for private cross-host backup ownership.'
    & {
        $script:CapturedPostgresVerifierProgram = $null
        $script:CapturedPostgresVerifierArguments = @()
        function Invoke-External([string]$Program, [string[]]$Arguments) {
            $script:CapturedPostgresVerifierProgram = $Program
            $script:CapturedPostgresVerifierArguments = @($Arguments)
        }
        Confirm-PostgresBaseBackup 'C:\backup root' 'oscar-postgis:test'
        $captured = [string]::Join('|', $script:CapturedPostgresVerifierArguments)
        Assert-True ($script:CapturedPostgresVerifierProgram -ceq 'docker' -and
            $captured.Contains('run|--rm|--network|none|--read-only|--cap-drop|ALL|--cap-add|DAC_READ_SEARCH|--security-opt|no-new-privileges|--workdir|/|--user|0:0|--entrypoint|pg_verifybackup') -and
            $captured.Contains('C:\backup root\postgres:/backup:ro|oscar-postgis:test|/backup')) `
            'Native PowerShell 5.1 did not preserve the least-privilege pg_verifybackup bridge or spaced read-only mount argv.'
    }
    $tlsStart = $setupSource.IndexOf('function Initialize-Tls', [StringComparison]::Ordinal)
    $tlsEnd = $setupSource.IndexOf('function Add-LocalHostsMapping', $tlsStart, [StringComparison]::Ordinal)
    Assert-True ($tlsStart -ge 0 -and $tlsEnd -gt $tlsStart) 'Could not isolate Windows TLS initialization.'
    $tlsSource = $setupSource.Substring($tlsStart, $tlsEnd - $tlsStart)
    Assert-True (-not $tlsSource.Contains('$nameCommand') -and
        $tlsSource.Contains('$nameOutput = Get-DockerOutput @(') -and
        $tlsSource.Contains("'--entrypoint', 'openssl'") -and
        $tlsSource.Contains("'x509', '-in', '/tls/server.crt', '-noout', `$nameCheck, `$sanName")) `
        'Windows TLS name validation is not a direct, format-stable OpenSSL invocation.'
    foreach ($expected in @('IP $sanName does match certificate', 'Hostname $sanName does match certificate')) {
        Assert-True ($tlsSource.Contains($expected)) "Windows TLS name validation is missing its exact success result: $expected"
    }
    Assert-True ($tlsSource.Contains('if ($nameOutput -cne $expectedNameOutput)')) `
        'Windows TLS name validation does not fail closed on any noncanonical OpenSSL result.'
    $composeInputStart = $setupSource.IndexOf('function Get-ComposeInputOutput', [StringComparison]::Ordinal)
    $composeInputEnd = $setupSource.IndexOf('function ConvertFrom-DockerInspectJson', $composeInputStart, [StringComparison]::Ordinal)
    Assert-True ($composeInputStart -ge 0 -and $composeInputEnd -gt $composeInputStart) 'Could not isolate Windows Compose stdin execution.'
    $composeInputSource = $setupSource.Substring($composeInputStart, $composeInputEnd - $composeInputStart)
    Assert-True ($composeInputSource.Contains('$OutputEncoding = $Utf8NoBom') -and
        $composeInputSource.Contains('$InputText | & docker @pinned') -and
        $composeInputSource.Contains('$OutputEncoding = $previousOutputEncoding') -and
        $composeInputSource.Contains('function Get-ComposeShellInputOutput') -and
        $setupSource.Contains('# oscar-powershell-stdin-terminator') -and
        $setupSource.Contains('.Replace("`r`n", "`n").Replace("`r", "`n")')) `
        'Windows Compose stdin execution does not preserve UTF-8 shell input with Unix line endings and restore its encoding.'
    $bootstrapStart = $setupSource.IndexOf('function Invoke-BootstrapSql', [StringComparison]::Ordinal)
    $bootstrapEnd = $setupSource.IndexOf('function Enable-StorageDatabaseFeatures', $bootstrapStart, [StringComparison]::Ordinal)
    Assert-True ($bootstrapStart -ge 0 -and $bootstrapEnd -gt $bootstrapStart) 'Could not isolate Windows bootstrap SQL execution.'
    $bootstrapSource = $setupSource.Substring($bootstrapStart, $bootstrapEnd - $bootstrapStart)
    Assert-True ($bootstrapSource.Contains('Get-ComposeShellInputOutput $shellInput') -and
        $bootstrapSource.Contains('exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis --tuples-only --no-align --file=-') -and
        $bootstrapSource.Contains("<<'`$delimiter'") -and
        $bootstrapSource.Contains('[string]::IsNullOrWhiteSpace($Sql)') -and
        -not $bootstrapSource.Contains('$@') -and -not $bootstrapSource.Contains("'-c'") -and
        -not $bootstrapSource.Contains("'--command'")) `
        'Windows bootstrap SQL and credential wrapper are not one bounded stdin stream to direct psql.'
    $completionStart = $setupSource.IndexOf('function Complete-PendingFreshInit', [StringComparison]::Ordinal)
    $completionEnd = $setupSource.IndexOf('function Get-ConfiguredEndpoint', $completionStart, [StringComparison]::Ordinal)
    Assert-True ($completionStart -ge 0 -and $completionEnd -gt $completionStart) 'Could not isolate Windows fresh-init completion checks.'
    $completionSource = $setupSource.Substring($completionStart, $completionEnd - $completionStart)
    Assert-True ($completionSource.Contains("Get-ComposeShellInputOutput `$markerCheck @('exec', '-T', 'postgres', 'sh', '-seu', `$expectedVersion)") -and
        $completionSource.Contains("Get-ComposeShellInputOutput `$configCheck @('exec', '-T', 'oscar', 'sh', '-seu')") -and
        $completionSource.Contains('With sh -s, arguments after the options begin at $1') -and
        -not $completionSource.Contains("'-c', `$markerCheck") -and
        -not $completionSource.Contains("'-c', `$configCheck")) `
        'Windows fresh-init marker/config validation is not streamed intact over stdin.'
    foreach ($requiredBody in @(
        'test "$(wc -l <"$marker" | tr -d "[:space:]")" = 4',
        'grep -Fq ''"frameRetentionCount": 5'' "$config"')) {
        Assert-True ($completionSource.Contains($requiredBody)) "Windows fresh-init validation lost its multiline contract: $requiredBody"
    }

    # Execute the exact shell-input adapter in a native PS5 scope with a mock
    # Compose sink. This proves CRLF/CR normalization, the comment sentinel,
    # multiline preservation, and argv ordering independently of source text.
    $shellNormalizerStart = $setupSource.IndexOf('function ConvertTo-ShellStdin', [StringComparison]::Ordinal)
    $shellNormalizerEnd = $setupSource.IndexOf('function Invoke-ExternalProbe', $shellNormalizerStart, [StringComparison]::Ordinal)
    $shellHelperStart = $setupSource.IndexOf('function Get-ComposeShellInputOutput', [StringComparison]::Ordinal)
    $shellHelperEnd = $setupSource.IndexOf('function ConvertFrom-DockerInspectJson', $shellHelperStart, [StringComparison]::Ordinal)
    Assert-True ($shellNormalizerStart -ge 0 -and $shellNormalizerEnd -gt $shellNormalizerStart -and
        $shellHelperStart -ge 0 -and $shellHelperEnd -gt $shellHelperStart) 'Could not isolate Windows shell-input adapters.'
    $shellHelperSource = $setupSource.Substring($shellNormalizerStart, $shellNormalizerEnd - $shellNormalizerStart) + "`n" +
        $setupSource.Substring($shellHelperStart, $shellHelperEnd - $shellHelperStart)
    $shellFixture = & {
        $Utf8NoBom = New-Object Text.UTF8Encoding($false)
        $script:capturedShellInput = $null
        $script:capturedShellArguments = $null
        function Get-ComposeInputOutput([string]$InputText, [string[]]$Arguments) {
            $script:capturedShellInput = $InputText
            $script:capturedShellArguments = @($Arguments)
            return @('accepted')
        }
        Invoke-Expression $shellHelperSource
        function Get-ExternalInputOutput([string]$InputText, [string]$Program, [string[]]$Arguments) {
            $script:capturedDockerShellInput = $InputText
            $script:capturedDockerShellProgram = $Program
            $script:capturedDockerShellArguments = @($Arguments)
            return @('docker-accepted')
        }
        $dockerResult = @(Get-DockerShellInputOutput 'test -f /state/marker' @('run', '--rm', '--entrypoint', 'sh', 'oscar:test', '-seu'))
        $rejectedInteractiveCaller = $false
        try { [void](Get-DockerShellInputOutput 'true' @('run', '--interactive', '--entrypoint', 'sh', 'oscar:test', '-seu')) }
        catch { $rejectedInteractiveCaller = $_.Exception.Message -like '*helper owns --interactive*' }
        $markerFixture = "marker=/data/marker`r`ntest `"`$(grep -Fxc `"version=`$1`" `"`$marker`")`" = 1`r`n"
        $markerResult = @(Get-ComposeShellInputOutput $markerFixture @('exec', '-T', 'postgres', 'sh', '-seu', '3.11.0'))
        $markerInput = $script:capturedShellInput
        $markerArguments = @($script:capturedShellArguments)
        $configFixture = "config=/var/lib/oscar/config.json`r`ntest -f `"`$config`"`r`ngrep -Fq `"frameRetentionCount`" `"`$config`"`r`n"
        $configResult = @(Get-ComposeShellInputOutput $configFixture @('exec', '-T', 'oscar', 'sh', '-seu'))
        return [pscustomobject]@{
            MarkerInput = $markerInput
            MarkerArguments = $markerArguments
            MarkerResult = @($markerResult)
            ConfigInput = $script:capturedShellInput
            ConfigArguments = @($script:capturedShellArguments)
            ConfigResult = @($configResult)
            DockerInput = $script:capturedDockerShellInput
            DockerProgram = $script:capturedDockerShellProgram
            DockerArguments = @($script:capturedDockerShellArguments)
            DockerResult = @($dockerResult)
            RejectedInteractiveCaller = $rejectedInteractiveCaller
        }
    }
    $expectedMarkerInput = "marker=/data/marker`ntest `"`$(grep -Fxc `"version=`$1`" `"`$marker`")`" = 1`n# oscar-powershell-stdin-terminator"
    $expectedConfigInput = "config=/var/lib/oscar/config.json`ntest -f `"`$config`"`ngrep -Fq `"frameRetentionCount`" `"`$config`"`n# oscar-powershell-stdin-terminator"
    Assert-True ($shellFixture.MarkerInput -ceq $expectedMarkerInput) 'Windows shell-input adapter did not deterministically preserve the multiline marker body with Unix line endings.'
    Assert-True ($shellFixture.ConfigInput -ceq $expectedConfigInput) 'Windows shell-input adapter did not deterministically preserve the multiline config body with Unix line endings.'
    Assert-True (($shellFixture.MarkerArguments -join [char]0) -ceq (@('exec', '-T', 'postgres', 'sh', '-seu', '3.11.0') -join [char]0)) `
        'Windows shell-input adapter did not keep the release version at shell positional parameter $1.'
    Assert-True (($shellFixture.ConfigArguments -join [char]0) -ceq (@('exec', '-T', 'oscar', 'sh', '-seu') -join [char]0)) `
        'Windows shell-input adapter changed the config-check shell arguments.'
    Assert-True (($shellFixture.MarkerResult.Count -eq 1) -and ($shellFixture.MarkerResult[0] -ceq 'accepted') -and
        ($shellFixture.ConfigResult.Count -eq 1) -and ($shellFixture.ConfigResult[0] -ceq 'accepted')) `
        'Windows shell-input adapter did not return Compose output for both multiline checks.'
    Assert-True ($shellFixture.DockerProgram -ceq 'docker' -and
        ($shellFixture.DockerArguments -join [char]0) -ceq (@('run', '--interactive', '--rm', '--entrypoint', 'sh', 'oscar:test', '-seu') -join [char]0) -and
        $shellFixture.DockerInput.EndsWith('# oscar-powershell-stdin-terminator') -and
        $shellFixture.DockerResult[0] -ceq 'docker-accepted') `
        'Windows direct docker shell-input adapter did not own the required interactive stdin attachment.'
    Assert-True $shellFixture.RejectedInteractiveCaller 'Windows direct docker shell-input adapter accepted caller-owned interactive mode.'
    Assert-True (-not $setupSource.Contains("'-c'") -and -not $storageSource.Contains("'-c'") -and
        -not $setupSource.Contains("'--command'") -and -not $storageSource.Contains("'--command'") -and
        -not $setupSource.Contains('$@') -and -not $storageSource.Contains('$@')) `
        'A PowerShell release script still forwards executable shell/SQL text through a native argv.'

    # Run the exact setup-to-storage relay through native Windows PowerShell.
    # Quotes, newlines, dollar syntax, spaces, and option-looking text must
    # arrive as one typed parameter value while native argv remains fixed.
    $storageRelayStart = $setupSource.IndexOf('function Invoke-StorageCommand', [StringComparison]::Ordinal)
    $storageRelayEnd = $setupSource.IndexOf('function Clear-ComposeOverrideEnvironment', $storageRelayStart, [StringComparison]::Ordinal)
    Assert-True ($storageRelayStart -ge 0 -and $storageRelayEnd -gt $storageRelayStart) 'Could not isolate the Windows setup-to-storage relay.'
    $storageRelaySource = $setupSource.Substring($storageRelayStart, $storageRelayEnd - $storageRelayStart)
    $relayFixture = & {
        $ScriptRoot = Join-Path $temporaryRoot 'storage-relay'
        New-Item -ItemType Directory -Path $ScriptRoot | Out-Null
        $capturePath = Join-Path $ScriptRoot 'capture.json'
        $fakeStorageScript = @'
param(
    [string]$Command,
    [string]$Action,
    [string]$HoldAction,
    [string]$Reason,
    [string]$Destination
)
if ($Reason -ceq 'deliberate-child-failure') { throw 'deliberate nested storage failure' }
$result = [ordered]@{
    Command = $Command
    Action = $Action
    HoldAction = $HoldAction
    Reason = $Reason
    Destination = $Destination
}
[IO.File]::WriteAllText($env:OSCAR_STORAGE_RELAY_CAPTURE, ($result | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false)))
'@
        [IO.File]::WriteAllText((Join-Path $ScriptRoot 'oscar-storage.ps1'), $fakeStorageScript, $Utf8NoBom)
        Invoke-Expression $storageRelaySource
        $script:CapturedRelayProgram = $null
        $script:CapturedRelayArguments = @()
        $script:RelayInvocationCount = 0
        function Invoke-External([string]$Program, [string[]]$Arguments) {
            $script:RelayInvocationCount++
            $script:CapturedRelayProgram = $Program
            $script:CapturedRelayArguments = @($Arguments)
            $previousErrorPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & $Program @Arguments
                if ($LASTEXITCODE -ne 0) { throw "$Program exited with code $LASTEXITCODE." }
            } finally { $ErrorActionPreference = $previousErrorPreference }
        }
        $Command = 'status'
        $HoldAction = 'create'
        $BackupId = $null; $Confirm = $null; $Before = $null; $RequestedBy = $null
        $Plan = $null; $Token = $null; $Generation = $null
        $Observation = $null; $StoreKey = $null; $IdScope = $null; $HoldId = $null
        $CreatedBy = $null; $ReleasedBy = $null
        $Reason = "quoted `"value`"`r`nwith `$@ --command -c"
        $Destination = 'C:\relay path\folder with spaces'
        $positiveReason = $Reason
        $positiveDestination = $Destination
        $env:OSCAR_STORAGE_RELAY_CAPTURE = $capturePath
        [Environment]::SetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', 'preserved-parent-value', 'Process')
        try {
            Invoke-StorageCommand 'archive' 'hold'
            $captured = [IO.File]::ReadAllText($capturePath) | ConvertFrom-Json
            $restoredRelay = [Environment]::GetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', 'Process')
            $encodedArguments = @($script:CapturedRelayArguments)
            $badPayload = [ordered]@{
                ScriptPath = (Join-Path $ScriptRoot 'oscar-storage.ps1')
                Parameters = [ordered]@{ Command = 'help'; Unexpected = 'rejected' }
            }
            $badJson = $badPayload | ConvertTo-Json -Compress -Depth 4
            $badEnvelope = [Convert]::ToBase64String($Utf8NoBom.GetBytes($badJson))
            [Environment]::SetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', $badEnvelope, 'Process')
            $savedErrorPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & powershell.exe @encodedArguments 2>$null
                $schemaRejected = ($LASTEXITCODE -ne 0)
            } finally { $ErrorActionPreference = $savedErrorPreference }
            $Reason = 'deliberate-child-failure'
            [Environment]::SetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', 'negative-parent-value', 'Process')
            $childFailurePropagated = $false
            try { Invoke-StorageCommand 'archive' 'hold' }
            catch { $childFailurePropagated = $_.Exception.Message -like 'powershell.exe exited with code *' }
            $negativeRelayRestored = [Environment]::GetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', 'Process')
            $Reason = $positiveReason
            $Destination = ('x' * 20000)
            [Environment]::SetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', 'oversize-parent-value', 'Process')
            $oversizeRejected = $false
            try { Invoke-StorageCommand 'archive' 'hold' }
            catch { $oversizeRejected = $_.Exception.Message -like '*24576-character bound*' }
            $oversizeRelayPreserved = [Environment]::GetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', 'Process')
        } finally {
            Remove-Item Env:OSCAR_STORAGE_RELAY_CAPTURE -ErrorAction SilentlyContinue
            [Environment]::SetEnvironmentVariable('OSCAR_STORAGE_RELAY_PAYLOAD', $null, 'Process')
        }
        return [pscustomobject]@{
            Captured = $captured
            Program = $script:CapturedRelayProgram
            Arguments = @($script:CapturedRelayArguments)
            Reason = $positiveReason
            Destination = $positiveDestination
            RestoredRelay = $restoredRelay
            SchemaRejected = $schemaRejected
            ChildFailurePropagated = $childFailurePropagated
            NegativeRelayRestored = $negativeRelayRestored
            OversizeRejected = $oversizeRejected
            OversizeRelayPreserved = $oversizeRelayPreserved
            InvocationCount = $script:RelayInvocationCount
        }
    }
    Assert-True ($relayFixture.Program -ceq 'powershell.exe' -and
        $relayFixture.Arguments.Count -eq 9 -and
        (($relayFixture.Arguments[0..7] -join [char]0) -ceq
            (@('-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text', '-ExecutionPolicy', 'Bypass', '-EncodedCommand') -join [char]0)) -and
        -not ($relayFixture.Arguments -contains '-File') -and
        -not (($relayFixture.Arguments -join [char]0).Contains($relayFixture.Reason)) -and
        -not (($relayFixture.Arguments -join [char]0).Contains($relayFixture.Destination))) `
        'Windows setup still exposes dynamic storage values to native argv.'
    Assert-True ($relayFixture.Captured.Command -ceq 'archive' -and
        $relayFixture.Captured.Action -ceq 'hold' -and
        $relayFixture.Captured.HoldAction -ceq 'create' -and
        $relayFixture.Captured.Reason -ceq $relayFixture.Reason -and
        $relayFixture.Captured.Destination -ceq $relayFixture.Destination -and
        $relayFixture.RestoredRelay -ceq 'preserved-parent-value') `
        'Windows setup-to-storage Base64/JSON relay did not preserve exact typed values or restore its environment.'
    Assert-True ($relayFixture.SchemaRejected -and $relayFixture.ChildFailurePropagated -and
        $relayFixture.NegativeRelayRestored -ceq 'negative-parent-value' -and
        $relayFixture.OversizeRejected -and
        $relayFixture.OversizeRelayPreserved -ceq 'oversize-parent-value' -and
        $relayFixture.InvocationCount -eq 2) `
        'Windows setup-to-storage relay hid a nested failure, leaked its environment, or launched an oversized payload.'

    $bootstrapCollisionFixture = & {
        $script:BootstrapDelimiterCalls = 0
        $script:CapturedBootstrapInput = $null
        $script:CapturedBootstrapArguments = @()
        function Get-BootstrapDelimiterToken {
            $script:BootstrapDelimiterCalls++
            if ($script:BootstrapDelimiterCalls -eq 1) { return ('3' * 32) }
            return ('4' * 32)
        }
        function Get-ComposeShellInputOutput([string]$InputText, [string[]]$Arguments) {
            $script:CapturedBootstrapInput = $InputText
            $script:CapturedBootstrapArguments = @($Arguments)
            return @('bootstrap-ok')
        }
        $testSource = $bootstrapSource.Replace("[Guid]::NewGuid().ToString('N')", '(Get-BootstrapDelimiterToken)')
        Invoke-Expression $testSource
        $firstDelimiter = 'OSCAR_SQL_' + ('3' * 32)
        $secondDelimiter = 'OSCAR_SQL_' + ('4' * 32)
        $sql = "SELECT '`$@ --command -c';`r`n$firstDelimiter`r`nSELECT 'quote '' preserved';"
        $result = Invoke-BootstrapSql $sql
        return [pscustomobject]@{
            Calls = $script:BootstrapDelimiterCalls
            Input = $script:CapturedBootstrapInput
            Arguments = @($script:CapturedBootstrapArguments)
            Result = $result
            Sql = $sql.Replace("`r`n", "`n")
            Delimiter = $secondDelimiter
        }
    }
    $bootstrapLines = @($bootstrapCollisionFixture.Input.Split([char]10))
    Assert-True ($bootstrapCollisionFixture.Calls -eq 2 -and
        $bootstrapCollisionFixture.Result -ceq 'bootstrap-ok' -and
        ($bootstrapCollisionFixture.Arguments -join [char]0) -ceq (@('exec', '-T', 'postgres', 'sh', '-seu') -join [char]0) -and
        $bootstrapLines[0].EndsWith("<<'$($bootstrapCollisionFixture.Delimiter)'") -and
        $bootstrapLines[$bootstrapLines.Count - 1] -ceq $bootstrapCollisionFixture.Delimiter -and
        ([string]::Join("`n", $bootstrapLines[1..($bootstrapLines.Count - 2)]) -ceq $bootstrapCollisionFixture.Sql)) `
        'Windows bootstrap SQL did not retry a delimiter collision and preserve quoted multiline SQL exactly.'

    # Prove the direct psql adapter preserves shell-looking SQL as inert
    # heredoc data and quotes its unique delimiter. Then substitute a
    # deterministic two-value delimiter source into the exact production
    # function to force and verify its standalone-line collision retry.
    $quotedSql = @'
SELECT '$@', '--command', '-c';
SELECT 'single quote '' and $dollar';
'@
    $quotedShellInput = New-PsqlShellInput $quotedSql
    $quotedLines = @($quotedShellInput.Split([char]10))
    $quotedDelimiter = $quotedLines[$quotedLines.Count - 1]
    Assert-True ($quotedDelimiter -match '^OSCAR_SQL_[0-9a-f]{32}$' -and
        $quotedLines[0].EndsWith("<<'$quotedDelimiter'") -and
        $quotedLines[0].Contains('exec psql ') -and
        $quotedLines[0].Contains(' --file=-') -and
        -not $quotedLines[0].Contains(' --command ')) `
        'Windows psql stdin does not use one quoted, direct-psql heredoc delimiter.'
    $quotedRoundTrip = [string]::Join("`n", $quotedLines[1..($quotedLines.Count - 2)])
    $expectedQuotedSql = $quotedSql.Replace("`r`n", "`n").Replace("`r", "`n").TrimEnd([char[]]@([char]10))
    Assert-True ($quotedRoundTrip -ceq $expectedQuotedSql) `
        'Windows psql stdin changed SQL containing shell-looking text or quotes.'
    $psqlInputStart = $storageSource.IndexOf('function New-PsqlShellInput', [StringComparison]::Ordinal)
    $psqlInputEnd = $storageSource.IndexOf('function Invoke-Psql', $psqlInputStart, [StringComparison]::Ordinal)
    Assert-True ($psqlInputStart -ge 0 -and $psqlInputEnd -gt $psqlInputStart) 'Could not isolate the Windows psql stdin adapter.'
    $psqlInputSource = $storageSource.Substring($psqlInputStart, $psqlInputEnd - $psqlInputStart)
    $collisionFixture = & {
        $script:TestDelimiterCalls = 0
        function Get-TestDelimiterToken {
            $script:TestDelimiterCalls++
            if ($script:TestDelimiterCalls -eq 1) { return ('1' * 32) }
            return ('2' * 32)
        }
        $testSource = $psqlInputSource.Replace("[Guid]::NewGuid().ToString('N')", '(Get-TestDelimiterToken)')
        Invoke-Expression $testSource
        $firstDelimiter = 'OSCAR_SQL_' + ('1' * 32)
        $secondDelimiter = 'OSCAR_SQL_' + ('2' * 32)
        $sql = "SELECT 1;`n$firstDelimiter`nSELECT 2;"
        $shellInput = New-PsqlShellInput $sql
        return [pscustomobject]@{
            Calls = $script:TestDelimiterCalls
            First = $firstDelimiter
            Second = $secondDelimiter
            ShellInput = $shellInput
            Sql = $sql
        }
    }
    $collisionLines = @($collisionFixture.ShellInput.Split([char]10))
    Assert-True ($collisionFixture.Calls -eq 2 -and
        $collisionLines[0].EndsWith("<<'$($collisionFixture.Second)'") -and
        $collisionLines[$collisionLines.Count - 1] -ceq $collisionFixture.Second -and
        ([string]::Join("`n", $collisionLines[1..($collisionLines.Count - 2)]) -ceq $collisionFixture.Sql)) `
        'Windows psql stdin did not retry a colliding heredoc delimiter while preserving SQL exactly.'

    # Exercise the actual file-streaming helper with a native-command-shaped
    # pipeline sink. A nonzero docker status must survive the pipeline and
    # prevent callers from treating a partial output file as success.
    & {
        $savedScriptRoot = $ScriptRoot
        $ScriptRoot = $temporaryRoot
        $capturePath = Join-Path $temporaryRoot 'failed-psql-stream.txt'
        $script:CapturedDockerPipelineInput = $null
        $script:CapturedDockerPipelineArguments = @()
        function docker {
            process {
                $script:CapturedDockerPipelineInput = [string]$_
                $script:CapturedDockerPipelineArguments = @($args)
                'partial-row'
                $global:LASTEXITCODE = 23
            }
        }
        $failurePropagated = $false
        try {
            Write-ComposeShellInputOutputToFile 'printf ''row\n''' @('exec', '-T', 'postgres', 'sh', '-seu') $capturePath
        } catch {
            $failurePropagated = $_.Exception.Message -like '*exited with code 23*'
        } finally {
            $ScriptRoot = $savedScriptRoot
        }
        Assert-True $failurePropagated 'Windows Compose shell-to-file streaming hid a nonzero docker exit code.'
        Assert-True ($script:CapturedDockerPipelineInput.EndsWith('# oscar-powershell-stdin-terminator') -and
            ($script:CapturedDockerPipelineArguments -join [char]0).Contains('compose')) `
            'Windows Compose shell-to-file failure test did not exercise the real stdin/argv pipeline.'
    }
    $volumeJson = '[{"Name":"oscar_oscar_state","CreatedAt":"2026-10-18T13:45:03Z","Labels":{"com.botts.oscar.deployment-id":"12345678-1234-4234-8234-123456789abc"}}]'
    $volumeRecord = ConvertFrom-DockerInspectJson @($volumeJson) 'volume' 'oscar_oscar_state'
    Assert-True ((Get-DockerInspectLabel $volumeRecord $false 'com.botts.oscar.deployment-id') -ceq '12345678-1234-4234-8234-123456789abc') `
        'The PowerShell 5 Docker JSON parser did not preserve a dotted/hyphenated volume label key.'
    $rejectedMultiple = $false
    try { [void](ConvertFrom-DockerInspectJson @('[{"Name":"oscar_oscar_state"},{"Name":"oscar_oscar_state"}]') 'volume' 'oscar_oscar_state') }
    catch { $rejectedMultiple = $true }
    Assert-True $rejectedMultiple 'The Docker JSON parser accepted multiple inspect records for one exact volume.'
    $rejectedOversized = $false
    try { [void](ConvertFrom-DockerInspectJson @((' ' * ($MaxDockerInspectJsonBytes + 1))) 'volume' 'oscar_oscar_state') }
    catch { $rejectedOversized = $_.Exception.Message -like '*oversized*' }
    Assert-True $rejectedOversized 'The Docker JSON parser accepted output above its fixed memory bound.'
    & {
        $script:CapturedDockerInspectArguments = @()
        $imageJson = '[{"Id":"sha256:' + ('a' * 64) + '","RepoDigests":["oscar@sha256:' + ('b' * 64) + '"],"Config":{"Labels":{"org.opencontainers.image.version":"3.11.0"}}}]'
        function Get-ExternalOutput([string]$Program, [string[]]$Arguments) {
            $script:CapturedDockerInspectArguments = @($Arguments)
            return @($imageJson)
        }
        Assert-True ((Get-ImageInspectValue 'oscar:3.11.0' 'org.opencontainers.image.version') -ceq '3.11.0') `
            'The image JSON parser did not read the required OCI version label.'
        Assert-True (($script:CapturedDockerInspectArguments -join '|') -ceq 'image|inspect|oscar:3.11.0') `
            'Windows image inspection did not use the exact format-free JSON command.'
    }
    & {
        $savedBackupDirectory = $BackupDirectory
        $BackupDirectory = Join-Path $temporaryRoot 'journal-confirmation'
        New-Item -ItemType Directory -Path $BackupDirectory | Out-Null
        $calls = New-Object System.Collections.Generic.List[object]
        function Protect-DockerStorageDirectory([string]$Path, [string]$Mode) {}
        function Protect-DockerReadableAdministratorFile([string]$Path) {}
        function Get-ComposeOutput([string[]]$Arguments) { return @('postgres') }
        function Invoke-Compose([string[]]$Arguments) {}
        function Get-DockerShellInputOutput([string]$InputText, [string[]]$Arguments) {
            return @('files', 'files/.dailyfile-journal', 'files/.dailyfile-journal/*', 'files/dailyfiles')
        }
        function Invoke-DockerShellInput([string]$InputText, [string[]]$Arguments) {
            $calls.Add([pscustomobject]@{ Program = 'docker'; Arguments = @($Arguments); InputText = $InputText })
        }
        function Invoke-External([string]$Program, [string[]]$Arguments) {
            $calls.Add([pscustomobject]@{ Program = $Program; Arguments = @($Arguments); InputText = $null })
        }
        try {
            $id = '20261018T120000Z-1234abcd'
            $root = Join-Path $BackupDirectory $id
            New-Item -ItemType Directory -Path $root | Out-Null
            Confirm-DailyJournalBackup $id $root 'oscar:test' ('a' * 64)
        } finally {
            $BackupDirectory = $savedBackupDirectory
        }
        Assert-True ($calls.Count -eq 4) 'Daily journal confirmation did not run volume-create, single-pass validate+extract, Java verifier, and volume-rm steps.'
        $volumeCreateArgs = [string]::Join('|', $calls[0].Arguments)
        $singlePassArgs = [string]::Join('|', $calls[1].Arguments)
        $javaArgs = [string]::Join('|', $calls[2].Arguments)
        $volumeRemoveArgs = [string]::Join('|', $calls[3].Arguments)
        Assert-True ($volumeCreateArgs -cmatch '^volume\|create\|(oscar_journal_confirm_[0-9a-f]{32})$') `
            'Daily journal confirmation did not create an isolated Docker named volume for snapshot extraction.'
        $snapshotVolumeName = $Matches[1]
        foreach ($required in @('--cap-drop|ALL|--cap-add|CHOWN', '--workdir|/|--user|0|--entrypoint|sh', "--volume|${snapshotVolumeName}:/snapshot")) {
            Assert-True ($singlePassArgs.Contains($required)) "Daily journal single-pass validate+extract is missing its constrained root ownership bridge or Docker volume mount: $required"
        }
        $singlePassCommand = [string]$calls[1].InputText
        Assert-True ($singlePassCommand.Contains('/validate-storage-archive.sh --expected-sha256') -and
            $singlePassCommand.Contains('--extract-allowlist /extract-allowlist.txt --extract-dir /snapshot oscar-state /oscar-state.tar.gz')) `
            "Daily journal single-pass confirmation must validate SHA-256 + structure and extract only the active allowlist: $singlePassCommand"
        $validateIndex = $singlePassCommand.IndexOf('/validate-storage-archive.sh', [StringComparison]::Ordinal)
        $ownerIndex = $singlePassCommand.IndexOf('find /snapshot -depth -exec chown 10001:10001 {} +', [StringComparison]::Ordinal)
        Assert-True ($validateIndex -ge 0 -and $ownerIndex -gt $validateIndex) `
            'Daily journal single-pass extraction does not validate before handing the private snapshot to UID 10001.'
        Assert-True ($javaArgs.Contains('--user|10001:10001|--entrypoint|java') -and
            $javaArgs.Contains("--volume|${snapshotVolumeName}:/verified-snapshot:ro")) `
            'Daily journal Java confirmation does not remain an unprivileged read-only consumer over the isolated snapshot volume.'
        Assert-True ($volumeRemoveArgs -ceq "volume|rm|--force|${snapshotVolumeName}") `
            'Daily journal confirmation did not remove the temporary Docker snapshot volume in finally.'

        # Exercise real tar.exe extraction on both ./-prefixed and bare state archives
        # to prove the exact exclusion set skips heavy trees while preserving journal/dailyfiles.
        $scopedTarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
        Assert-True (Test-Path -LiteralPath $scopedTarExe -PathType Leaf) 'Windows System32\tar.exe is required for scoped journal extraction verification.'
        $scopedFixtureRoot = Join-Path $temporaryRoot 'journal-scoped-extract'
        $scopedSrc = Join-Path $scopedFixtureRoot 'src'
        foreach ($relDir in @(
            'files\.dailyfile-journal\ledger\lane1',
            'files\.dailyfile-journal\segments\lane1',
            'files\dailyfiles',
            'files\videos\retained-media\v1\events\ev0001',
            'subsystem-health\2026-10',
            'extensions\maps-storage',
            'files\cargo-uff\2026-10')) {
            New-Item -ItemType Directory -Path (Join-Path $scopedSrc $relDir) -Force | Out-Null
        }
        [IO.File]::WriteAllText((Join-Path $scopedSrc 'files\.dailyfile-journal\ledger\lane1\2026-10-18.json'), '{"state":"PUBLISHED"}' + "`n", (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $scopedSrc 'files\.dailyfile-journal\segments\lane1\lane.id'), 'urn:osh:lane:1', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $scopedSrc 'files\dailyfiles\lane1_2026-10-18.csv'), "row1`n", (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $scopedSrc 'files\videos\retained-media\v1\events\ev0001\frame-01.jpg'), "jpeg`n", (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $scopedSrc 'subsystem-health\2026-10\shard.ndjson'), "health`n", (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $scopedSrc 'extensions\maps-storage\tile.png'), "ext`n", (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $scopedSrc 'files\cargo-uff\2026-10\shard.ndjson.gz'), "uff`n", (New-Object Text.UTF8Encoding($false)))
        $dotArchive = Join-Path $scopedFixtureRoot 'dot.tar.gz'
        $nodotArchive = Join-Path $scopedFixtureRoot 'nodot.tar.gz'
        & $scopedTarExe -C $scopedSrc -czf $dotArchive '.'
        Assert-True ($LASTEXITCODE -eq 0) 'Failed creating ./-prefixed daily-journal tar.gz fixture.'
        & $scopedTarExe -C $scopedSrc -czf $nodotArchive 'files' 'subsystem-health' 'extensions'
        Assert-True ($LASTEXITCODE -eq 0) 'Failed creating bare daily-journal tar.gz fixture.'
        foreach ($variant in @(@{ Name = 'dot'; Archive = $dotArchive }, @{ Name = 'nodot'; Archive = $nodotArchive })) {
            $outDir = Join-Path $scopedFixtureRoot ("out-" + $variant.Name)
            New-Item -ItemType Directory -Path $outDir -Force | Out-Null
            & $scopedTarExe --no-same-owner -C $outDir -xzf $variant.Archive `
                '--exclude=./files/videos' '--exclude=files/videos' `
                '--exclude=./subsystem-health' '--exclude=subsystem-health' `
                '--exclude=./extensions' '--exclude=extensions' `
                '--exclude=./files/cargo-uff' '--exclude=files/cargo-uff'
            Assert-True ($LASTEXITCODE -eq 0) "Scoped daily-journal tar.exe extraction failed on $($variant.Name) fixture."
            Assert-True (Test-Path -LiteralPath (Join-Path $outDir 'files\.dailyfile-journal\ledger\lane1\2026-10-18.json') -PathType Leaf) `
                "Scoped daily-journal extraction ($($variant.Name)) dropped journal ledger."
            Assert-True (Test-Path -LiteralPath (Join-Path $outDir 'files\.dailyfile-journal\segments\lane1\lane.id') -PathType Leaf) `
                "Scoped daily-journal extraction ($($variant.Name)) dropped journal segment lane identity."
            Assert-True (Test-Path -LiteralPath (Join-Path $outDir 'files\dailyfiles\lane1_2026-10-18.csv') -PathType Leaf) `
                "Scoped daily-journal extraction ($($variant.Name)) dropped dailyfiles CSV."
            foreach ($blocked in @('files\videos', 'subsystem-health', 'extensions', 'files\cargo-uff')) {
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $outDir $blocked))) `
                    "Scoped daily-journal extraction ($($variant.Name)) unexpectedly extracted excluded path: $blocked"
            }
        }

        # Verify validate-storage-archive.sh preserves single-pass pigz/gzip + FIFO + tee
        # fan-out with fail-closed status checks and reader draining (no double pass).
        $validatorSource = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\validate-storage-archive.sh'))
        foreach ($requiredValidatorToken in @(
            'mkfifo "$tar_fifo"',
            'command -v pigz',
            'pigz -dc "$archive"',
            'gzip -dc "$archive"',
            'tee "$tar_fifo"',
            'tar -tf - >"$names"',
            'tar -tvf -',
            'cat >/dev/null 2>&1 || true',
            '"$(cat "$gz_status")" = 0',
            '"$(cat "$tf_status")" = 0',
            '"$(cat "$tv_status")" = 0')) {
            Assert-True ($validatorSource.Contains($requiredValidatorToken)) `
                "validate-storage-archive.sh is missing single-pass token: $requiredValidatorToken"
        }
        Assert-True ((-not $validatorSource.Contains('tar -tzf')) -and (-not $validatorSource.Contains('tar -tvzf'))) `
            'validate-storage-archive.sh must not decompress archives twice with tar -tzf / tar -tvzf.'
    }
    $statusStart = $storageSource.IndexOf('function Show-ArchiveStatus', [StringComparison]::Ordinal)
    $statusEnd = $storageSource.IndexOf('function Invoke-RetentionHold', $statusStart, [StringComparison]::Ordinal)
    Assert-True ($statusStart -ge 0 -and $statusEnd -gt $statusStart) 'Could not isolate the PowerShell archive-status query.'
    $statusSource = $storageSource.Substring($statusStart, $statusEnd - $statusStart)
    foreach ($qualified in @(
        'SELECT g.store_key,g.id_scope,g.state,g.profile',
        'coalesce(sum(g.row_count),0)',
        'GROUP BY g.store_key,g.id_scope,g.state,g.profile',
        'ORDER BY g.store_key,g.id_scope,g.state,g.profile')) {
        Assert-True ($statusSource.Contains($qualified)) "PowerShell archive status is missing qualified generation columns: $qualified"
    }
    $launcherCheck = $storageSource.IndexOf('Assert-NoReparseComponents $StorageScriptPath', [StringComparison]::Ordinal)
    $templateRead = $storageSource.IndexOf("Join-Path `$ScriptRoot '.env.example'", [StringComparison]::Ordinal)
    Assert-True ($launcherCheck -ge 0 -and $templateRead -gt $launcherCheck -and
        $storageSource.Contains('Resolve-PhysicalContainmentPath $ScriptRoot')) `
        'Windows release-path canonicalization/reparse checks do not run before release configuration is read.'
    $validObject = 'datasets/observations/date=2026-10-17/profile=RAW_GATED/generation-11111111-1111-4111-8111-111111111111.parquet'
    Assert-True (Test-ArchiveObjectPath $validObject) 'PowerShell rejected an approved archive object path.'
    Assert-True (-not (Test-ArchiveObjectPath 'foreign/file')) 'PowerShell accepted an archive path outside the approved layout.'
    & {
        function Write-PsqlLinesToFile([string]$Sql, [string]$Path) {
            [IO.File]::WriteAllText($Path, "foreign/file`n", $Utf8NoBom)
        }
        $invalidCatalog = Join-Path $temporaryRoot 'invalid-catalog-paths.txt'
        $rejectedInvalidCatalog = $false
        try { Write-RegisteredArchivePaths $invalidCatalog } catch { $rejectedInvalidCatalog = $true }
        Assert-True $rejectedInvalidCatalog 'PowerShell accepted an absent catalog object outside the approved layout.'
    }
    $inventoryStart = $storageSource.IndexOf('function Get-ArchiveGenerationInventory', [StringComparison]::Ordinal)
    $inventoryEnd = $storageSource.IndexOf('function Write-ArchiveGenerationInventory', $inventoryStart, [StringComparison]::Ordinal)
    Assert-True ($inventoryStart -ge 0 -and $inventoryEnd -gt $inventoryStart) 'Could not isolate the streaming archive-generation validator.'
    $inventorySource = $storageSource.Substring($inventoryStart, $inventoryEnd - $inventoryStart)
    foreach ($forbidden in @('ReadAllBytes', 'ReadAllLines', ' -split ', ' -join ', 'Invoke-PsqlLines', 'uuid[]')) {
        Assert-True (-not $inventorySource.Contains($forbidden)) "Archive-generation validation materializes its bounded inventory: $forbidden"
    }
    Assert-True ($inventorySource.Contains('[IO.File]::Open(') -and
        $inventorySource.Contains('[Security.Cryptography.SHA256]::Create()') -and
        $inventorySource.Contains('$bytesRead -ne ($count * 37)')) `
        'Archive-generation validation is not a framed, streaming count/hash/bytes receipt.'
    Assert-True ($inventorySource.IndexOf('Get-Item -LiteralPath $path', [StringComparison]::Ordinal) -lt
        $inventorySource.IndexOf('[IO.File]::Open(', [StringComparison]::Ordinal)) `
        'Archive-generation validation does not reject an oversized file before opening its content stream.'
    Assert-True ($storageSource.Contains('ORDER BY id LIMIT $($MaxBackupArchiveGenerationIds + 1)')) `
        'Archive-generation capture is not bounded to the advertised entry limit plus one sentinel.'
    Assert-True (-not $storageSource.Contains('archive_generation_ids')) `
        'The PowerShell storage launcher still embeds archive-generation UUIDs in PostgreSQL.'
    $captureStart = $inventoryEnd
    $captureEnd = $storageSource.IndexOf('function Set-VerifiedBackupEpochReceipt', $captureStart, [StringComparison]::Ordinal)
    $captureSource = $storageSource.Substring($captureStart, $captureEnd - $captureStart)
    Assert-True ($captureSource.Contains('Write-PsqlLinesToFile') -and
        -not $captureSource.Contains('Invoke-PsqlLines') -and
        -not $captureSource.Contains('ReadAllBytes') -and
        -not $captureSource.Contains('ReadAllLines') -and
        -not $captureSource.Contains(' -join ')) `
        'PowerShell archive-generation capture does not stream PostgreSQL output directly to its file.'
    Assert-True (-not $storageSource.Contains('function Get-RegisteredArchivePaths')) `
        'The Windows archive audit still exposes the full catalog as an in-memory collection.'
    $auditStart = $storageSource.IndexOf('function Test-ArchiveFilesystemRegistration', [StringComparison]::Ordinal)
    $auditEnd = $storageSource.IndexOf('function Protect-PrivateDirectory', $auditStart, [StringComparison]::Ordinal)
    Assert-True ($auditStart -ge 0 -and $auditEnd -gt $auditStart) 'Could not isolate the Windows archive reconciliation implementation.'
    $auditSource = $storageSource.Substring($auditStart, $auditEnd - $auditStart)
    foreach ($forbidden in @('Collections.Generic.HashSet', 'New-Object System.Collections.Generic.List[string]', 'Invoke-PsqlLines', 'Get-Item ')) {
        Assert-True (-not $auditSource.Contains($forbidden)) "Windows archive reconciliation materializes an unbounded catalog/candidate collection or uses per-entry Get-Item: $forbidden"
    }
    foreach ($required in @(
        'Write-RegisteredArchivePaths $catalogFirstRaw',
        'Write-RegisteredArchivePaths $catalogSecondRaw',
        'ConvertTo-ArchiveAuditSortedUniqueFile $candidateRaw $candidateSorted',
        'Compare-ArchiveAuditSortedFiles $candidateSorted $catalogMerged',
        '[OscarArchiveFsWalker]::WalkArchiveTree')) {
        Assert-True ($auditSource.Contains($required)) "Windows archive reconciliation is missing its bounded file-backed operation: $required"
    }
    Assert-True ($storageSource.Contains('$ArchiveAuditSortChunkLines = 4096') -and
        $storageSource.Contains('EnumerateFileSystemInfos()') -and
        $storageSource.Contains('buffer.Count >= chunkLineLimit')) `
        'The Windows archive reconciliation walker/sort does not enforce streaming enumeration and fixed-size memory chunks.'

    # Force five input records through three chunks, then exercise pairwise
    # merging and the streaming candidate-minus-catalog comparison.
    $sortFixture = Join-Path $temporaryRoot 'archive-sort'
    New-Item -ItemType Directory -Path $sortFixture | Out-Null
    $rawCandidates = Join-Path $sortFixture 'candidates.raw'
    $sortedCandidates = Join-Path $sortFixture 'candidates.sorted'
    [IO.File]::WriteAllLines($rawCandidates, @('delta','alpha','gamma','alpha','beta'), $Utf8NoBom)
    ConvertTo-ArchiveAuditSortedUniqueFile $rawCandidates $sortedCandidates 2
    Assert-True (([IO.File]::ReadAllLines($sortedCandidates) -join ',') -ceq 'alpha,beta,delta,gamma') `
        'The bounded Windows archive audit sort did not order and deduplicate across chunk boundaries.'
    $catalogFirstRaw = Join-Path $sortFixture 'catalog-first.raw'
    $catalogSecondRaw = Join-Path $sortFixture 'catalog-second.raw'
    $catalogFirst = Join-Path $sortFixture 'catalog-first.sorted'
    $catalogSecond = Join-Path $sortFixture 'catalog-second.sorted'
    $catalogMerged = Join-Path $sortFixture 'catalog-merged.sorted'
    [IO.File]::WriteAllLines($catalogFirstRaw, @('gamma','alpha'), $Utf8NoBom)
    [IO.File]::WriteAllLines($catalogSecondRaw, @('epsilon','beta','alpha'), $Utf8NoBom)
    ConvertTo-ArchiveAuditSortedUniqueFile $catalogFirstRaw $catalogFirst 1
    ConvertTo-ArchiveAuditSortedUniqueFile $catalogSecondRaw $catalogSecond 1
    Merge-ArchiveAuditSortedFiles $catalogFirst $catalogSecond $catalogMerged
    Assert-True (([IO.File]::ReadAllLines($catalogMerged) -join ',') -ceq 'alpha,beta,epsilon,gamma') `
        'The Windows archive audit did not merge and deduplicate its two catalog snapshots.'
    $missing = Compare-ArchiveAuditSortedFiles $sortedCandidates $catalogMerged 2>$null
    Assert-True ($missing -eq 1) 'The Windows archive audit streaming comparison did not identify exactly the unregistered delta candidate.'

    & {
        $objectPath = Join-Path $temporaryRoot 'archive-completeness-object'
        [IO.File]::WriteAllText($objectPath, "object`n", (New-Object Text.UTF8Encoding($false)))
        $objectSha = (Get-FileHash -LiteralPath $objectPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $generation = '12345678-1234-4234-8234-123456789abc'
        $secondGeneration = '87654321-4321-4234-8234-cba987654321'
        $script:ArchiveObjectMode = 'valid'
        $script:ArchiveSnapshotCalls = 0
        function Assert-Configured {}
        function Resolve-ConfinedArchivePath([string]$Relative, [switch]$AllowMissing) { return $objectPath }
        function Test-ArchiveFilesystemRegistration([switch]$RejectPartials) {}
        function Invoke-PsqlLines([string]$Sql) {
            if (-not $Sql.Contains('CROSS JOIN required')) { return @() }
            Assert-True ($Sql.Contains('CROSS JOIN required') -and
                $Sql.Contains("g.state IN ('ACTIVE','SEALED')") -and $Sql.Contains('chr(31)') -and
                $Sql.Contains('invalid_owner_rows') -and
                $Sql.Contains('block.min_id=g.min_id AND block.max_id=g.max_id') -and
                $Sql.Contains('(SELECT count(*)::text FROM oscar_archive_schema schema_row') -and
                $Sql.Contains("'ID_BLOCK_AND_SCHEMAS'::text")) `
                'PowerShell archive verification did not require one exact min/max ID block plus schema metadata for every query-visible generation.'
            $script:ArchiveSnapshotCalls++
            switch ($script:ArchiveObjectMode) {
                'valid' {
                    return @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t1`tACTIVE`tdatasets/a.manifest.json`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "ADDITIONAL`t$generation`tAUDIT_SIDECAR`t1`tACTIVE`tdatasets/a.audit`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "RELATIONAL`t$generation`tID_BLOCK_AND_SCHEMAS`t1`tMATCH`t1`t`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json")
                }
                'missing' {
                    return @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t0`tMISSING`tmissing`tbad`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json")
                }
                'duplicate' {
                    return @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t2`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t1`tACTIVE`tdatasets/a.manifest.json`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json")
                }
                'stale-path' {
                    return @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/stale.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t1`tACTIVE`tdatasets/a.manifest.json`t$objectSha`tdatasets/stale.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/stale.parquet`t$objectSha`tdatasets/a.manifest.json")
                }
                'stale-hash' {
                    $staleSha = 'b' * 64
                    return @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/a.parquet`t$staleSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t1`tACTIVE`tdatasets/a.manifest.json`t$objectSha`tdatasets/a.parquet`t$staleSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/a.parquet`t$staleSha`tdatasets/a.manifest.json")
                }
                'relational' {
                    return @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t1`tACTIVE`tdatasets/a.manifest.json`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "RELATIONAL`t$generation`tID_BLOCK_AND_SCHEMAS`t2`tMISMATCH`t0`t`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json")
                }
                'inactive-owner' {
                    return @("INVALID_OWNER`t$generation`tAUDIT_SIDECAR`t1`tACTIVE`tdatasets/a.audit`t$objectSha`t`t`t")
                }
                'activation' {
                    $rows = @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t1`tACTIVE`tdatasets/a.manifest.json`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "RELATIONAL`t$generation`tID_BLOCK_AND_SCHEMAS`t1`tMATCH`t1`t`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json")
                    if ($script:ArchiveSnapshotCalls -gt 1) {
                        $rows += "REQUIRED`t$secondGeneration`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/b.parquet`t$objectSha`tdatasets/b.parquet`t$objectSha`tdatasets/b.manifest.json"
                    }
                    return $rows
                }
                'purge' {
                    if ($script:ArchiveSnapshotCalls -gt 1) { return @() }
                    return @(
                        "REQUIRED`t$generation`tOBSERVATIONS_PARQUET`t1`tACTIVE`tdatasets/a.parquet`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tGENERATION_MANIFEST`t1`tACTIVE`tdatasets/a.manifest.json`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "REQUIRED`t$generation`tDATASTREAM_SCHEMAS`t1`tACTIVE`tdatasets/a.schemas.json.gz`t$objectSha`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json",
                        "RELATIONAL`t$generation`tID_BLOCK_AND_SCHEMAS`t1`tMATCH`t1`t`tdatasets/a.parquet`t$objectSha`tdatasets/a.manifest.json")
                }
            }
        }
        function Write-PsqlLinesToFile([string]$Sql, [string]$Path) {
            $rows = @(Invoke-PsqlLines $Sql | ForEach-Object { ([string]$_).Replace("`t", [string][char]31) })
            [IO.File]::WriteAllLines($Path, $rows, $Utf8NoBom)
        }

        Confirm-ArchiveObjects
        foreach ($invalidMode in @('missing','duplicate','stale-path','stale-hash','relational','inactive-owner')) {
            $script:ArchiveObjectMode = $invalidMode
            $script:ArchiveSnapshotCalls = 0
            $rejected = $false
            try { Confirm-ArchiveObjects } catch { $rejected = $true }
            Assert-True $rejected "PowerShell archive verification accepted a $invalidMode required-object catalog."
        }
        foreach ($changeMode in @('activation','purge')) {
            $script:ArchiveObjectMode = $changeMode
            $script:ArchiveSnapshotCalls = 0
            $rejected = $false
            try { Confirm-ArchiveObjects } catch { $rejected = $true }
            Assert-True $rejected "PowerShell archive verification accepted a concurrent catalog $changeMode."
        }
    }

    # Verify the compiled parallel C# catalog + SHA-256 verifier path used in production
    # (when Resolve-ConfinedArchivePath is unmodified) against real files, bad hashes,
    # missing objects, and directory traversal paths.
    & {
        $compiledRoot = Join-Path $temporaryRoot 'compiled-archive-verify'
        $compiledDir = Join-Path $compiledRoot 'datasets\observations\date=2026-04-12\profile=raw'
        New-Item -ItemType Directory -Path $compiledDir -Force | Out-Null
        $gen = '12345678-1234-4234-8234-123456789abc'
        $pqRel = "datasets/observations/date=2026-04-12/profile=raw/generation-$gen.parquet"
        $manRel = "datasets/observations/date=2026-04-12/profile=raw/generation-$gen.manifest.json"
        $schRel = "datasets/observations/date=2026-04-12/profile=raw/generation-$gen.schemas.json.gz"
        $pqPath = Join-Path $compiledDir "generation-$gen.parquet"
        $manPath = Join-Path $compiledDir "generation-$gen.manifest.json"
        $schPath = Join-Path $compiledDir "generation-$gen.schemas.json.gz"
        [IO.File]::WriteAllText($pqPath, "parquet-bytes`n", $Utf8NoBom)
        [IO.File]::WriteAllText($manPath, "{}`n", $Utf8NoBom)
        [IO.File]::WriteAllText($schPath, "schema-bytes`n", $Utf8NoBom)
        $pqSha = (Get-FileHash -LiteralPath $pqPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $manSha = (Get-FileHash -LiteralPath $manPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $schSha = (Get-FileHash -LiteralPath $schPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $savedArchiveDir = $ArchiveDirectory
        $ArchiveDirectory = $compiledRoot
        try {
            $script:CompiledVerifyMode = 'valid'
            function Assert-Configured {}
            function Invoke-PsqlLines([string]$Sql) { return @('1') }
            function Test-ArchiveFilesystemRegistration([switch]$RejectPartials) {}
            function Write-PsqlLinesToFile([string]$Sql, [string]$Path) {
                $sep = [string][char]31
                $rows = switch ($script:CompiledVerifyMode) {
                    'valid' {
                        @(
                            "REQUIRED$sep$gen${sep}OBSERVATIONS_PARQUET${sep}1${sep}ACTIVE$sep$pqRel$sep$pqSha$sep$pqRel$sep$pqSha$sep$manRel",
                            "REQUIRED$sep$gen${sep}GENERATION_MANIFEST${sep}1${sep}ACTIVE$sep$manRel$sep$manSha$sep$pqRel$sep$pqSha$sep$manRel",
                            "REQUIRED$sep$gen${sep}DATASTREAM_SCHEMAS${sep}1${sep}ACTIVE$sep$schRel$sep$schSha$sep$pqRel$sep$pqSha$sep$manRel",
                            "RELATIONAL$sep$gen${sep}ID_BLOCK_AND_SCHEMAS${sep}1${sep}MATCH${sep}1$sep$sep$pqRel$sep$pqSha$sep$manRel"
                        )
                    }
                    'bad-hash' {
                        $badSha = '0' * 64
                        @(
                            "REQUIRED$sep$gen${sep}OBSERVATIONS_PARQUET${sep}1${sep}ACTIVE$sep$pqRel$sep$badSha$sep$pqRel$sep$badSha$sep$manRel",
                            "REQUIRED$sep$gen${sep}GENERATION_MANIFEST${sep}1${sep}ACTIVE$sep$manRel$sep$manSha$sep$pqRel$sep$badSha$sep$manRel",
                            "REQUIRED$sep$gen${sep}DATASTREAM_SCHEMAS${sep}1${sep}ACTIVE$sep$schRel$sep$schSha$sep$pqRel$sep$badSha$sep$manRel",
                            "RELATIONAL$sep$gen${sep}ID_BLOCK_AND_SCHEMAS${sep}1${sep}MATCH${sep}1$sep$sep$pqRel$sep$badSha$sep$manRel"
                        )
                    }
                    'missing-file' {
                        $missRel = "datasets/observations/date=2026-04-12/profile=raw/generation-$gen.missing"
                        @(
                            "ADDITIONAL$sep$gen${sep}EXTRA${sep}1${sep}ACTIVE$sep$missRel$sep$pqSha$sep$pqRel$sep$pqSha$sep$manRel"
                        )
                    }
                    'traversal' {
                        @(
                            "ADDITIONAL$sep$gen${sep}EXTRA${sep}1${sep}ACTIVE${sep}datasets/../escape.parquet$sep$pqSha$sep$pqRel$sep$pqSha$sep$manRel"
                        )
                    }
                }
                [IO.File]::WriteAllLines($Path, $rows, $Utf8NoBom)
            }
            Confirm-ArchiveObjects
            foreach ($negMode in @('bad-hash', 'missing-file', 'traversal')) {
                $script:CompiledVerifyMode = $negMode
                $rejected = $false
                try { Confirm-ArchiveObjects } catch { $rejected = $true }
                Assert-True $rejected "Compiled C# archive verifier accepted $negMode."
            }
        } finally {
            $ArchiveDirectory = $savedArchiveDir
        }
    }

    Assert-True (-not (Test-FullyQualifiedDeploymentPath '\\server\share\archive')) 'UNC storage roots must be rejected before mutation.'
    Assert-True (Test-FullyQualifiedDeploymentPath 'D:\oscar-storage\archive') 'A local drive-rooted storage path was rejected.'

    $envFixture = Join-Path $temporaryRoot 'unc-preflight'
    New-Item -ItemType Directory -Path $envFixture | Out-Null
    [IO.File]::WriteAllLines((Join-Path $envFixture '.env'), @(
        'OSCAR_VERSION=3.11.0',
        'OSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555',
        'OSCAR_ARCHIVE_DIR=\\server\share\archive',
        'OSCAR_BACKUP_DIR=D:\oscar-storage\backups',
        'OSCAR_WAL_ARCHIVE_DIR=D:\oscar-storage\wal-archive',
        'OSCAR_SECRETS_DIR=.\secrets',
        'OSCAR_TLS_DIR=.\tls',
        'OSCAR_BACKUP_KEY_FILE=.\secrets\backup-key.txt'
    ), (New-Object Text.UTF8Encoding($false)))
    $originalScriptRoot = $ScriptRoot
    $ScriptRoot = $envFixture
    $rejectedUnc = $false
    try { Assert-ManagedEnvironmentBindings } catch { $rejectedUnc = $true }
    $ScriptRoot = $originalScriptRoot
    Assert-True $rejectedUnc 'Managed-environment preflight accepted a UNC storage root.'

    # Windows PowerShell 5 promotes stderr from a nonzero native command to a
    # terminating NativeCommandError while ErrorActionPreference is Stop.  A
    # missing group is the expected probe result on clean hosted runners, so
    # capture only the native exit code without weakening the rest of the test.
    $savedErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & net.exe localgroup docker-users *> $null
        $dockerGroupExists = ($LASTEXITCODE -eq 0)
    } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
    if (-not $dockerGroupExists) {
        try {
            $ErrorActionPreference = 'Continue'
            & net.exe localgroup docker-users /add *> $null
            $dockerGroupCreated = ($LASTEXITCODE -eq 0)
        } finally {
            $ErrorActionPreference = $savedErrorPreference
        }
        if (-not $dockerGroupCreated) { throw 'Could not create the temporary docker-users group for ACL validation.' }
        $createdDockerGroup = $true
    }

    Assert-Administrator
    $aclRoot = Join-Path $temporaryRoot 'acl-root'
    New-Item -ItemType Directory -Path $aclRoot | Out-Null
    Protect-DockerStorageDirectory $aclRoot 'ReadWrite'
    Assert-DockerStorageDirectory $aclRoot 'test storage root' 'ReadWrite'
    $acl = Get-Acl -LiteralPath $aclRoot
    $everyone = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
    [void]$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $everyone,
        [Security.AccessControl.FileSystemRights]::FullControl,
        [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
        [Security.AccessControl.PropagationFlags]::None,
        [Security.AccessControl.AccessControlType]::Allow))
    Set-Acl -LiteralPath $aclRoot -AclObject $acl
    $rejectedEveryone = $false
    try { Assert-DockerStorageDirectory $aclRoot 'test storage root' 'ReadWrite' } catch { $rejectedEveryone = $true }
    Assert-True $rejectedEveryone 'Storage ACL validation accepted Everyone:FullControl.'

    Protect-DockerStorageDirectory $aclRoot 'ReadOnly'
    Assert-DockerStorageDirectory $aclRoot 'test backup root' 'ReadOnly'
    $source = Join-Path $aclRoot 'durable-source'
    $destination = Join-Path $aclRoot 'durable-destination'
    [IO.File]::WriteAllText($source, 'durable', (New-Object Text.UTF8Encoding($false)))
    Move-DurableNoReplace $source $destination
    Assert-True (Test-Path -LiteralPath $destination -PathType Leaf) 'Win32 durable no-replace move did not publish the file.'
    [IO.File]::WriteAllText($source, 'collision', (New-Object Text.UTF8Encoding($false)))
    $rejectedCollision = $false
    try { Move-DurableNoReplace $source $destination } catch { $rejectedCollision = $true }
    Assert-True $rejectedCollision 'Win32 durable no-replace move overwrote an existing destination.'

    $catalogRoot = Join-Path $temporaryRoot 'catalog-receipt'
    New-Item -ItemType Directory -Path $catalogRoot | Out-Null
    [IO.File]::WriteAllText((Join-Path $catalogRoot 'epoch.json'), "{}`n", (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $catalogRoot 'archive-generation-ids.txt'),
        "11111111-1111-4111-8111-111111111111`n22222222-2222-4222-8222-222222222222`n",
        (New-Object Text.UTF8Encoding($false)))
    $inventoryPath = Join-Path $catalogRoot 'archive-generation-ids.txt'
    $inventoryHash = (Get-FileHash -LiteralPath $inventoryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $inventoryReceipt = Get-ArchiveGenerationInventory $catalogRoot
    Assert-True ($inventoryReceipt.Count -eq 2 -and $inventoryReceipt.Bytes -eq 74 -and
        $inventoryReceipt.Sha256 -ceq $inventoryHash) 'PowerShell did not produce the compact authenticated archive-generation receipt.'
    [IO.File]::WriteAllBytes($inventoryPath, [byte[]]@())
    $emptyReceipt = Get-ArchiveGenerationInventory $catalogRoot
    Assert-True ($emptyReceipt.Count -eq 0 -and $emptyReceipt.Bytes -eq 0 -and
        $emptyReceipt.Sha256 -ceq 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855') `
        'PowerShell rejected the canonical zero-generation inventory receipt.'
    [IO.File]::WriteAllText($inventoryPath,
        "11111111-1111-4111-8111-111111111111`n22222222-2222-4222-8222-222222222222`n",
        (New-Object Text.UTF8Encoding($false)))
    $catalogId = '12345678-1234-4234-8234-123456789abc'
    $catalogBackup = '20261017T120000Z-1234abcd'
    $script:CapturedCatalogSql = ''
    function Assert-DeploymentVolumeOwnership {}
    function Invoke-PsqlScript([string]$Sql) {
        $script:CapturedCatalogSql = $Sql
        return "$catalogId|VERIFIED"
    }
    Set-VerifiedBackupEpochReceipt $catalogRoot $catalogBackup $catalogId '0/12345678'
    Assert-True ($script:CapturedCatalogSql.Contains("oscar_backup_epoch.state IN ('CREATED','VERIFIED')") -and
        $script:CapturedCatalogSql.Contains('postgres_lsn IS NOT DISTINCT FROM EXCLUDED.postgres_lsn') -and
        $script:CapturedCatalogSql.Contains('archive_generation_count IS NOT DISTINCT FROM EXCLUDED.archive_generation_count') -and
        $script:CapturedCatalogSql.Contains('archive_generation_inventory_sha256 IS NOT DISTINCT FROM EXCLUDED.archive_generation_inventory_sha256') -and
        $script:CapturedCatalogSql.Contains('archive_generation_inventory_bytes IS NOT DISTINCT FROM EXCLUDED.archive_generation_inventory_bytes') -and
        $script:CapturedCatalogSql.Contains(",2,'$inventoryHash',74,") -and
        -not $script:CapturedCatalogSql.Contains('archive_generation_ids') -and
        -not $script:CapturedCatalogSql.Contains('11111111-1111-4111-8111-111111111111') -and
        -not $script:CapturedCatalogSql.Contains('FROM oscar_archive_generation') -and
        $script:CapturedCatalogSql.Contains('sha256 IS NOT DISTINCT FROM EXCLUDED.sha256')) 'PowerShell VERIFIED epoch upsert is not bound to the compact authenticated backup-time generation receipt.'
    function Invoke-PsqlScript([string]$Sql) { return '' }
    $rejectedForeignEpoch = $false
    try { Set-VerifiedBackupEpochReceipt $catalogRoot $catalogBackup $catalogId '0/12345678' } catch { $rejectedForeignEpoch = $true }
    Assert-True $rejectedForeignEpoch 'PowerShell accepted a foreign same-UUID backup epoch collision.'

    foreach ($invalidInventory in @(
        "11111111-1111-4111-8111-111111111111`r`n",
        "11111111-1111-4111-8111-111111111111",
        "11111111-1111-4111-8111-111111111111`n11111111-1111-4111-8111-111111111111`n",
        "22222222-2222-4222-8222-222222222222`n11111111-1111-4111-8111-111111111111`n")) {
        [IO.File]::WriteAllText($inventoryPath, $invalidInventory, $Utf8NoBom)
        $rejectedInventory = $false
        try { [void](Get-ArchiveGenerationInventory $catalogRoot) } catch { $rejectedInventory = $true }
        Assert-True $rejectedInventory 'PowerShell accepted a noncanonical archive-generation inventory.'
    }
    $bom = [byte[]](0xef,0xbb,0xbf) + [Text.Encoding]::ASCII.GetBytes("11111111-1111-4111-8111-111111111111`n")
    [IO.File]::WriteAllBytes($inventoryPath, $bom)
    $rejectedBom = $false
    try { [void](Get-ArchiveGenerationInventory $catalogRoot) } catch { $rejectedBom = $true }
    Assert-True $rejectedBom 'PowerShell accepted a UTF-8 BOM in the archive-generation inventory.'

    $largeWriter = [IO.StreamWriter]::new($inventoryPath, $false, $Utf8NoBom)
    $largeWriter.NewLine = "`n"
    try {
        for ($index = 0; $index -lt 10000; $index++) {
            $largeWriter.WriteLine(("00000000-0000-4000-8000-{0:D12}" -f $index))
        }
    } finally { $largeWriter.Dispose() }
    $largeHash = (Get-FileHash -LiteralPath $inventoryPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $largeReceipt = Get-ArchiveGenerationInventory $catalogRoot
    Assert-True ($largeReceipt.Count -eq 10000 -and $largeReceipt.Bytes -eq 370000 -and
        $largeReceipt.Sha256 -ceq $largeHash) 'PowerShell failed the practical streaming archive-generation boundary fixture.'
    $oversizedInventory = [IO.File]::Open($inventoryPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $oversizedInventory.SetLength(37000001) } finally { $oversizedInventory.Dispose() }
    $rejectedOversized = $false
    try { [void](Get-ArchiveGenerationInventory $catalogRoot) } catch { $rejectedOversized = $true }
    Assert-True $rejectedOversized 'PowerShell accepted an archive-generation inventory above 37,000,000 bytes.'

    . $setupScript -Command help | Out-Null
    $tunnelSentinelDir = Join-Path $temporaryRoot 'tunnel-sentinel-bin'
    $tunnelSentinelLog = Join-Path $temporaryRoot 'tunnel-docker-invoked.log'
    New-Item -ItemType Directory -Path $tunnelSentinelDir | Out-Null
    Set-Content -LiteralPath (Join-Path $tunnelSentinelDir 'docker.cmd') -Encoding ASCII -Value "@echo invoked %*>>`"$tunnelSentinelLog`"`r`n@exit /b 99`r`n"
    $savedPath = $env:PATH
    try {
        $env:PATH = "$tunnelSentinelDir;$savedPath"
        $setupStopOrder = & {
            $captured = New-Object System.Collections.Generic.List[string]
            function Invoke-Compose([string[]]$Arguments) {
                [void]$captured.Add([string]::Join(' ', $Arguments))
            }
            Stop-DeploymentOrdered
            [string]::Join(';', $captured)
        }
        Assert-True ($setupStopOrder -ceq 'stop gateway;stop oscar;stop postgres') `
            'Windows setup stop/restart is not dependency ordered.'
        & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path (Split-Path -Parent $setupScript) 'oscar-remote-access.ps1') stop-if-enabled
        Assert-True ($LASTEXITCODE -eq 0) 'oscar-remote-access.ps1 stop-if-enabled failed under OSCAR_STORAGE_TEST_MODE=1.'
        Assert-True (-not (Test-Path -LiteralPath $tunnelSentinelLog)) `
            'Setup/remote-access test mode leaked a real docker invocation (risk of stopping live oscar-tunnel-1).'
    } finally {
        $env:PATH = $savedPath
    }
    Assert-True (-not (Test-FullyQualifiedDeploymentPath '\\server\share\archive')) 'Setup accepted a UNC storage root.'

    $wslCandidates = Join-Path $temporaryRoot 'wsl-candidates'
    New-Item -ItemType Directory -Path $wslCandidates | Out-Null
    $rejectedZero = $false
    try { [void](Get-BundledWslInstaller $wslCandidates) } catch { $rejectedZero = $true }
    Assert-True $rejectedZero 'Setup accepted zero WSL installer candidates.'
    $wslOne = Join-Path $wslCandidates 'wsl.2.4.0.x64.msi'
    [IO.File]::WriteAllText($wslOne, 'fixture', (New-Object Text.UTF8Encoding($false)))
    Assert-True ((Get-BundledWslInstaller $wslCandidates).FullName -ceq $wslOne) 'Setup rejected the one regular allowlisted WSL MSI.'
    $wslTwo = Join-Path $wslCandidates 'wsl.2.4.1.x64.msi'
    [IO.File]::WriteAllText($wslTwo, 'fixture', (New-Object Text.UTF8Encoding($false)))
    $rejectedMultiple = $false
    try { [void](Get-BundledWslInstaller $wslCandidates) } catch { $rejectedMultiple = $true }
    Assert-True $rejectedMultiple 'Setup selected one of multiple WSL installer candidates.'
    Remove-Item -LiteralPath $wslOne, $wslTwo -Force
    $junctionTarget = Join-Path $temporaryRoot 'wsl-junction-target'
    New-Item -ItemType Directory -Path $junctionTarget | Out-Null
    $junction = Join-Path $wslCandidates 'wsl-linked.msi'
    New-Item -ItemType Junction -Path $junction -Target $junctionTarget | Out-Null
    $rejectedLinked = $false
    try { [void](Get-BundledWslInstaller $wslCandidates) } catch { $rejectedLinked = $true }
    Assert-True $rejectedLinked 'Setup accepted a linked/reparse WSL installer candidate.'

    # Archive ID blocks are coarse ranges. Sparse generations produced from
    # interleaved eligible/ineligible streams can span an unrelated exact hot
    # row, so the command must branch on exact-row existence before consulting
    # the conservative cold-only range fallback.
    $storageSource = [IO.File]::ReadAllText($storageScript)
    $holdStart = $storageSource.IndexOf('function Invoke-RetentionHold', [StringComparison]::Ordinal)
    Assert-True ($holdStart -ge 0) 'Could not find the PowerShell retention-hold implementation.'
    $holdEnd = $storageSource.IndexOf('function Confirm-ArchiveObjects', $holdStart, [StringComparison]::Ordinal)
    Assert-True ($holdEnd -gt $holdStart) 'Could not isolate the PowerShell retention-hold implementation.'
    $holdSource = $storageSource.Substring($holdStart, $holdEnd - $holdStart)
    Assert-True (Test-ObservationId '1') 'PowerShell rejected the minimum positive observation ID.'
    Assert-True (Test-ObservationId '9223372036854775807') 'PowerShell rejected the signed-BIGINT maximum observation ID.'
    Assert-True (-not (Test-ObservationId '0')) 'PowerShell accepted zero as an observation ID.'
    Assert-True (-not (Test-ObservationId '9223372036854775808')) 'PowerShell accepted an observation ID above signed-BIGINT maximum.'
    Assert-True (([regex]::Matches($holdSource, '::bigint')).Count -eq 4 -and
        -not $holdSource.Contains('::numeric')) 'PowerShell observation-hold SQL does not preserve bigint index operands.'
    $holdTerms = @(
        'SELECT 1 FROM oscar_tombstone',
        'THEN CASE',
        'SELECT 1 FROM "$StoreKey" any_hot_row',
        'THEN CASE WHEN EXISTS (',
        'SELECT 1 FROM "$StoreKey" exact_hot_row',
        'SELECT 1 FROM oscar_archive_generation exact_owner',
        "exact_owner.state IN ('ACTIVE','SEALED')",
        "THEN 'HOT_EXACT'",
        'WHEN EXISTS (',
        'SELECT 1 FROM oscar_archive_id_block active_block',
        'AND NOT EXISTS (',
        'SELECT 1 FROM oscar_archive_id_block retired_block',
        "THEN 'COLD_RANGE_CONSERVATIVE'",
        'END AS resolution_mode'
    )
    $holdOffset = 0
    foreach ($term in $holdTerms) {
        $nextOffset = $holdSource.IndexOf($term, $holdOffset, [StringComparison]::Ordinal)
        Assert-True ($nextOffset -ge $holdOffset) "Observation-hold SQL is missing or misorders its exact/range precedence term: $term"
        $holdOffset = $nextOffset + $term.Length
    }

    function Test-ObservationHoldFixture(
        [bool]$ExactPresent,
        [bool]$ExactEligible,
        [bool]$ActiveRange,
        [bool]$RetiredRange,
        [bool]$Tombstoned) {
        if ($Tombstoned) { return 'REJECTED' }
        if ($ExactPresent) {
            if ($ExactEligible) { return 'HOT_EXACT' }
            return 'REJECTED'
        }
        if ($ActiveRange -and -not $RetiredRange) { return 'COLD_RANGE_CONSERVATIVE' }
        return 'REJECTED'
    }
    # A retired generation contains sparse IDs 100/104, so its [100,104]
    # block also spans unrelated exact rows 102/103 and cold-only ID 101.
    $holdFixtures = @(
        @{ Name = 'exact hot over retired range'; Expected = 'HOT_EXACT'; Values = @($true, $true, $true, $true, $false) },
        @{ Name = 'exact ACTIVE-owned over retired range'; Expected = 'HOT_EXACT'; Values = @($true, $true, $true, $true, $false) },
        @{ Name = 'exact SEALED-owned over retired range'; Expected = 'HOT_EXACT'; Values = @($true, $true, $true, $true, $false) },
        @{ Name = 'exact retired-owned'; Expected = 'REJECTED'; Values = @($true, $false, $true, $true, $false) },
        @{ Name = 'cold active/retired ambiguous'; Expected = 'REJECTED'; Values = @($false, $false, $true, $true, $false) },
        @{ Name = 'cold active only'; Expected = 'COLD_RANGE_CONSERVATIVE'; Values = @($false, $false, $true, $false, $false) },
        @{ Name = 'cold retired only'; Expected = 'REJECTED'; Values = @($false, $false, $false, $true, $false) },
        @{ Name = 'exact hot tombstoned'; Expected = 'REJECTED'; Values = @($true, $true, $true, $true, $true) },
        @{ Name = 'unknown'; Expected = 'REJECTED'; Values = @($false, $false, $false, $false, $false) }
    )
    foreach ($fixture in $holdFixtures) {
        $holdValues = $fixture.Values
        $actual = Test-ObservationHoldFixture @holdValues
        Assert-True ($actual -eq $fixture.Expected) "Observation-hold sparse/interleaved fixture failed: $($fixture.Name)"
    }

    . $hostPrepScript -Mode help | Out-Null
    $parsedPowerCfg = Parse-PowerCfgSettingIndices @(
        'Power Scheme GUID: 381b4222-f694-41f0-9685-ff5bb260df2e  (Balanced)',
        '    Current AC Power Setting Index: 0x00000000',
        '    Current DC Power Setting Index: 0x0000003c'
    )
    Assert-True ($null -ne $parsedPowerCfg -and $parsedPowerCfg.AcValue -eq 0 -and $parsedPowerCfg.DcValue -eq 60) `
        'Windows host readiness powercfg parser did not decode hex AC/DC indices.'
    Assert-True (Test-ValidSshPublicKeyLine 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAFb7a4HsF13SLXjLbIgHKKUU6GMub+FyULTeA+QWuKY runner') `
        'Windows host readiness rejected a valid ssh-ed25519 public key.'
    Assert-True (-not (Test-ValidSshPublicKeyLine 'command="evil" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAFb7a4HsF13SLXjLbIgHKKUU6GMub+FyULTeA+QWuKY')) `
        'Windows host readiness accepted an authorized_keys options prefix.'
    $testAuthKeysPath = Join-Path $temporaryRoot 'ssh\administrators_authorized_keys'
    $sampleKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAFb7a4HsF13SLXjLbIgHKKUU6GMub+FyULTeA+QWuKY runner'
    Set-ProtectedAdministratorsAuthorizedKeys $testAuthKeysPath @($sampleKey, $sampleKey)
    $aclStatus = Test-ProtectedAdministratorsAuthorizedKeysAcl $testAuthKeysPath
    Assert-True ($aclStatus.Present -and $aclStatus.Compliant) `
        "Windows host readiness did not apply strict SYSTEM+Administrators ACLs: $($aclStatus.Detail)"
    Assert-True (@([IO.File]::ReadAllLines($testAuthKeysPath)).Count -eq 1) `
        'Windows host readiness did not deduplicate administrators_authorized_keys entries.'
    $savedAppData = $env:APPDATA
    try {
        $fakeAppData = Join-Path $temporaryRoot 'appdata'
        $fakeDockerDir = Join-Path $fakeAppData 'Docker'
        New-Item -ItemType Directory -Path $fakeDockerDir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $fakeDockerDir 'settings-store.json'), '{"AutoStart":false,"UseResourceSaver":true,"EnableScout":true,"OpenUIOnStartupDisabled":false,"AnalyticsEnabled":true,"CustomUserKey":"keep-me"}', [Text.UTF8Encoding]::new($false))
        $env:APPDATA = $fakeAppData
        $appliedSettings = Ensure-DockerDesktopAutoStart $true
        Assert-True ($appliedSettings.Present -and $appliedSettings.AutoStart -and $appliedSettings.ResourceSaverOff) `
            'Windows host readiness did not enforce AutoStart=true and UseResourceSaver=false in settings-store.json.'
        $settingsAfter = ([IO.File]::ReadAllText((Join-Path $fakeDockerDir 'settings-store.json'))) | ConvertFrom-Json
        Assert-True ((-not [bool]$settingsAfter.EnableScout) -and [bool]$settingsAfter.OpenUIOnStartupDisabled -and (-not [bool]$settingsAfter.AnalyticsEnabled) -and $settingsAfter.CustomUserKey -ceq 'keep-me') `
            'Ensure-DockerDesktopAutoStart did not harden EnableScout/OpenUIOnStartupDisabled/AnalyticsEnabled while preserving custom user keys.'
    } finally {
        $env:APPDATA = $savedAppData
    }

    $limits32g8c = Get-RecommendedWslResourceLimits 31.78 8
    Assert-True ($limits32g8c.MemoryGb -eq 12 -and $limits32g8c.Processors -eq 6 -and $limits32g8c.SwapGb -eq 2) `
        "Unexpected WSL sizing for 32 GiB / 8 logical CPUs: $($limits32g8c | ConvertTo-Json -Compress)"
    $limits64g16c = Get-RecommendedWslResourceLimits 64.0 16
    Assert-True ($limits64g16c.MemoryGb -eq 24 -and $limits64g16c.Processors -eq 14) `
        "Unexpected WSL sizing for 64 GiB / 16 logical CPUs: $($limits64g16c | ConvertTo-Json -Compress)"
    $limits16g8c = Get-RecommendedWslResourceLimits 15.8 8
    Assert-True ($limits16g8c.MemoryGb -eq 7 -and $limits16g8c.Processors -eq 6) `
        "Unexpected WSL sizing for 16 GiB / 8 logical CPUs: $($limits16g8c | ConvertTo-Json -Compress)"
    $limits8g4c = Get-RecommendedWslResourceLimits 8.0 4
    Assert-True ($limits8g4c.MemoryGb -eq 4 -and $limits8g4c.Processors -eq 3) `
        "Unexpected WSL sizing for 8 GiB / 4 logical CPUs: $($limits8g4c | ConvertTo-Json -Compress)"

    $wslFixtureDir = Join-Path $temporaryRoot 'wsl-profile'
    $wslFixturePath = Join-Path $wslFixtureDir '.wslconfig'
    $createdWslCfg = Ensure-BoundedWslConfig $true $wslFixturePath
    Assert-True ($createdWslCfg.Present -and $createdWslCfg.Bounded -and $createdWslCfg.WroteFile -and
        (-not $createdWslCfg.SparseVhdEnabled) -and $createdWslCfg.AutoMemoryReclaim -ceq 'gradual') `
        "Ensure-BoundedWslConfig did not create a bounded non-sparse .wslconfig with autoMemoryReclaim=gradual when absent: $($createdWslCfg.Detail)"
    # Non-destructive INI merge: preserve custom comments, sections, and operator memory/processors while stripping unsafe sparseVhd=true and ensuring autoMemoryReclaim=gradual.
    [IO.File]::WriteAllText($wslFixturePath, "# operator custom comment`r`n[wsl2]`r`nmemory=10GB`r`nprocessors=5`r`n`r`n[experimental]`r`nsparseVhd=true`r`n`r`n[user]`r`ncustomFlag=keep`r`n", [Text.UTF8Encoding]::new($false))
    $mergedWslCfg = Ensure-BoundedWslConfig $true $wslFixturePath
    $mergedWslRaw = [IO.File]::ReadAllText($wslFixturePath)
    Assert-True ($mergedWslCfg.Bounded -and $mergedWslCfg.WroteFile -and (-not $mergedWslCfg.SparseVhdEnabled) -and
        (-not ($mergedWslRaw -match '(?im)^\s*sparseVhd\s*=')) -and
        ($mergedWslRaw -match '(?im)^\s*vmIdleTimeout\s*=\s*-1\s*$') -and
        $mergedWslCfg.AutoMemoryReclaim -ceq 'gradual' -and
        $mergedWslCfg.Memory -ceq '10GB' -and $mergedWslCfg.Processors -ceq '5' -and
        $mergedWslRaw.Contains('# operator custom comment') -and $mergedWslRaw.Contains('[user]') -and $mergedWslRaw.Contains('customFlag=keep')) `
        "Ensure-BoundedWslConfig did not strip unsafe sparseVhd=true while preserving operator limits/comments/sections: $mergedWslRaw"
    $idempotentWslCfg = Ensure-BoundedWslConfig $true $wslFixturePath
    Assert-True ($idempotentWslCfg.Bounded -and (-not $idempotentWslCfg.WroteFile)) `
        'Ensure-BoundedWslConfig was not idempotent on second apply run.'
    [IO.File]::WriteAllText($wslFixturePath, "[wsl2]`r`nnetworkingMode=nat`r`n[experimental]`r`nsparseVhd=true`r`n", [Text.UTF8Encoding]::new($false))
    $unboundedWslCfg = Ensure-BoundedWslConfig $false $wslFixturePath
    Assert-True ($unboundedWslCfg.Present -and (-not $unboundedWslCfg.Bounded) -and $unboundedWslCfg.SparseVhdEnabled) `
        'Ensure-BoundedWslConfig did not detect unbounded .wslconfig with unsafe sparseVhd=true.'
    $ForceWslConfig = $true
    try {
        $forcedWslCfg = Ensure-BoundedWslConfig $true $wslFixturePath
        Assert-True ($forcedWslCfg.Bounded -and $forcedWslCfg.WroteFile -and (-not $forcedWslCfg.SparseVhdEnabled) -and $forcedWslCfg.AutoMemoryReclaim -ceq 'gradual') `
            'Ensure-BoundedWslConfig did not rewrite an unbounded .wslconfig cleanly without sparseVhd=true under -ForceWslConfig.'
    } finally {
        $ForceWslConfig = $false
    }
    $WslNetworkingMode = 'mirrored'
    try {
        $mirroredWslCfg = Ensure-BoundedWslConfig $true $wslFixturePath
        Assert-True ($mirroredWslCfg.Bounded -and $mirroredWslCfg.WroteFile -and $mirroredWslCfg.NetworkingMode -ceq 'mirrored') `
            "Ensure-BoundedWslConfig did not apply explicit -WslNetworkingMode mirrored: $($mirroredWslCfg.Detail)"
    } finally {
        $WslNetworkingMode = ''
    }
    $wslReparseLink = Join-Path $temporaryRoot 'wsl-profile-junction'
    New-Item -ItemType Junction -Path $wslReparseLink -Target $wslFixtureDir | Out-Null
    $rejectedReparseWsl = $false
    try {
        [void](Ensure-BoundedWslConfig $true (Join-Path $wslReparseLink '.wslconfig'))
    } catch {
        $rejectedReparseWsl = $true
    }
    Assert-True $rejectedReparseWsl 'Ensure-BoundedWslConfig accepted a junction/reparse .wslconfig path.'

    $preloginScriptDir = Join-Path $temporaryRoot 'programdata-oscar'
    $preloginScriptPath = Join-Path $preloginScriptDir 'start-docker-prelogin.ps1'
    $preloginContent = Get-DockerPreloginScriptContent
    Assert-True ($preloginContent.Contains('desktop start --detach')) `
        'Pre-login Session-0 Docker script does not use docker desktop start --detach.'
    Assert-True ((-not $preloginContent.Contains('fsutil')) -and (-not $preloginContent.Contains('Optimize-VHD')) -and (-not $preloginContent.Contains('diskpart'))) `
        'Pre-login Session-0 Docker script must never run automatic sparse activation or boot-time VHDX compaction.'
    Set-ProtectedSystemAdminScript $preloginScriptPath $preloginContent
    Assert-ScriptParses $preloginScriptPath
    $wslMaintTestPath = Join-Path $preloginScriptDir 'wsl-maintenance.ps1'
    $wslMaintContent = Get-WslMaintenanceScriptContent
    Assert-True ($wslMaintContent.Contains('SReclaimable') -and $wslMaintContent.Contains('/proc/buddyinfo') -and
        $wslMaintContent.Contains('$4 == "Normal"') -and
        $wslMaintContent.Contains('vm.min_free_kbytes=131072') -and
        $wslMaintContent.Contains('vm.watermark_scale_factor=200') -and
        $wslMaintContent.Contains('echo 2 >/proc/sys/vm/drop_caches') -and
        $wslMaintContent.Contains('echo 1 >/proc/sys/vm/compact_memory') -and
        (-not $wslMaintContent.Contains('echo 3 >/proc/sys/vm/drop_caches')) -and
        (-not $wslMaintContent.Contains('sync;')) -and
        (-not $wslMaintContent.Contains('fstrim'))) `
        'WslMaintenance script must check Normal-zone buddyinfo and reclaim slab caches via echo 2 + compact_memory without sync, echo 3, or daily fstrim.'
    Set-ProtectedSystemAdminScript $wslMaintTestPath $wslMaintContent
    Assert-ScriptParses $wslMaintTestPath
    $wslBootTestPath = Join-Path $preloginScriptDir 'start-oscar-wsl-boot.ps1'
    $wslBootContent = Get-WslBootStartScriptContent 'OSCAR-Linux'
    Assert-True ($wslBootContent.Contains('exec sleep infinity # oscar-wsl-keepalive') -and
        $wslBootContent.Contains('wsl-keepalive.paused') -and
        $wslBootContent.Contains('runtime.json') -and
        $wslBootContent.Contains('systemctl start docker')) `
        'WSL boot script must hold a zero-CPU oscar-wsl-keepalive session while honoring wsl-keepalive.paused and runtime.json.'
    Set-ProtectedSystemAdminScript $wslBootTestPath $wslBootContent
    Assert-ScriptParses $wslBootTestPath
    $preloginDirAcl = Test-ProtectedSystemAdminAcl $preloginScriptDir $true
    $preloginFileAcl = Test-ProtectedSystemAdminAcl $preloginScriptPath $false
    Assert-True ($preloginDirAcl.Present -and $preloginDirAcl.Compliant -and
        $preloginFileAcl.Present -and $preloginFileAcl.Compliant) `
        "Pre-login Session-0 Docker script or directory ACL is not locked to SYSTEM+Administrators: dir=$($preloginDirAcl.Detail); file=$($preloginFileAcl.Detail)"
    $tamperedDirAcl = Get-Acl -LiteralPath $preloginScriptDir
    $everyoneSid = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
    [void]$tamperedDirAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $everyoneSid,
        [Security.AccessControl.FileSystemRights]::ReadAndExecute,
        [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
        [Security.AccessControl.PropagationFlags]::None,
        [Security.AccessControl.AccessControlType]::Allow))
    Set-Acl -LiteralPath $preloginScriptDir -AclObject $tamperedDirAcl
    Assert-True (-not (Test-ProtectedSystemAdminAcl $preloginScriptDir $true).Compliant) `
        'Test-ProtectedSystemAdminAcl accepted Everyone access on the pre-login script directory.'

    try {
        function Get-ActivePhysicalServerIpRecords {
            @([pscustomobject]@{
                InterfaceName = 'Ethernet'
                MediaType = '802.3'
                IPAddress = '192.0.2.10'
                PrefixLength = 24
                PrefixOrigin = 'Manual'
            })
        }
        $manualNetStatus = Get-NetworkAddressStabilityStatus $false
        Assert-True ($manualNetStatus.Status -ceq 'PASS') `
            "Static physical LAN IPv4 did not pass network-address-stability: $($manualNetStatus.Summary)"

        function Get-ActivePhysicalServerIpRecords {
            @([pscustomobject]@{
                InterfaceName = 'Ethernet'
                MediaType = '802.3'
                IPAddress = '192.0.2.50'
                PrefixLength = 24
                PrefixOrigin = 'Dhcp'
            })
        }
        $dhcpWarnStatus = Get-NetworkAddressStabilityStatus $false
        Assert-True ($dhcpWarnStatus.Status -ceq 'WARN') `
            'Unacknowledged DHCP LAN IPv4 did not warn in network-address-stability.'
        $dhcpAllowedStatus = Get-NetworkAddressStabilityStatus $true
        Assert-True ($dhcpAllowedStatus.Status -ceq 'PASS') `
            '-AllowDhcpAddress did not satisfy network-address-stability for router-reserved DHCP.'
    } finally {
        Remove-Item Function:\Get-ActivePhysicalServerIpRecords -Force -ErrorAction SilentlyContinue
    }

    $crashTestKey = 'HKCU:\Software\OSCARHostPrepCrashTest-' + [Guid]::NewGuid().ToString('N')
    try {
        New-Item -Path $crashTestKey -Force | Out-Null
        Set-ItemProperty -LiteralPath $crashTestKey -Name 'AutoReboot' -Value 0 -Type DWord
        Set-ItemProperty -LiteralPath $crashTestKey -Name 'CrashDumpEnabled' -Value 0 -Type DWord
        Assert-True (-not (Ensure-CrashAutoReboot $false $crashTestKey).Compliant) `
            'Ensure-CrashAutoReboot accepted AutoReboot=0 and CrashDumpEnabled=0.'
        $appliedCrash = Ensure-CrashAutoReboot $true $crashTestKey
        Assert-True ($appliedCrash.Compliant -and $appliedCrash.AutoReboot -eq 1 -and $appliedCrash.CrashDumpEnabled -eq 7) `
            "Ensure-CrashAutoReboot did not enforce AutoReboot=1 and CrashDumpEnabled=7: $($appliedCrash.Detail)"
        Set-ItemProperty -LiteralPath $crashTestKey -Name 'CrashDumpEnabled' -Value 2 -Type DWord
        $preservedKernelDump = Ensure-CrashAutoReboot $true $crashTestKey
        Assert-True ($preservedKernelDump.Compliant -and $preservedKernelDump.CrashDumpEnabled -eq 2) `
            'Ensure-CrashAutoReboot overwrote an existing valid kernel crash dump mode.'
    } finally {
        Remove-Item -LiteralPath $crashTestKey -Recurse -Force -ErrorAction SilentlyContinue
    }

    $hostPrepSource = [IO.File]::ReadAllText($hostPrepScript)
    foreach ($requiredCheckId in @(
        "'display-timeout'",
        "'crash-autoreboot'",
        "'network-address-stability'",
        "'wsl2-resource-cap'",
        "'wsl2-vhdx-sparse-flag'",
        "'wsl2-hyperv-firewall'",
        "'wsl2-vm-ownership'",
        "'wsl-maintenance-task'",
        "'defender-exclusions'",
        "'search-indexer-exclusions'",
        'OSCAR-DockerDesktop-BootStart',
        'OSCAR-WSL-BootStart',
        'OSCAR-WslMaintenance')) {
        Assert-True ($hostPrepSource.Contains($requiredCheckId)) `
            "configure-windows-host.ps1 is missing required unattended server safeguard: $requiredCheckId"
    }

    $hvNat = Test-WslMirroredHyperVFirewall -NetworkingMode 'nat'
    Assert-True ($hvNat.Status -ceq 'PASS') "Test-WslMirroredHyperVFirewall did not PASS under nat mode: $($hvNat.Summary)"
    $hvBlock = Test-WslMirroredHyperVFirewall -NetworkingMode 'mirrored' -VmSettingOverride ([pscustomobject]@{ DefaultInboundAction = 'Block' })
    Assert-True ($hvBlock.Status -ceq 'PASS') "Test-WslMirroredHyperVFirewall did not PASS when DefaultInboundAction=Block: $($hvBlock.Summary)"
    $hvAllow = Test-WslMirroredHyperVFirewall -NetworkingMode 'mirrored' -VmSettingOverride ([pscustomobject]@{ DefaultInboundAction = 'Allow' })
    Assert-True (($hvAllow.Status -ceq 'WARN') -and $hvAllow.Summary.Contains('Set-NetFirewallHyperVVMSetting')) `
        "Test-WslMirroredHyperVFirewall did not WARN with hardening guidance when DefaultInboundAction=Allow: $($hvAllow.Summary)"

    Assert-True (-not $setupSource.Contains('--accept-license')) `
        'Windows setup must never auto-accept the Docker Desktop license.'
    Assert-True ($setupSource.Contains("if (`$NonInteractive -or (Test-SessionZeroProcess))") -and
        $setupSource.Contains("`$dockerInstallArgs += '--quiet'") -and
        $setupSource.Contains('Test-WindowsRebootPending')) `
        'Windows setup does not guard bundled Docker Desktop installation against Session 0 GUI hangs and pending feature restarts.'

    # Verify Windows PowerShell 5.1 backup scratch cleanup handles >260-character
    # retained-media paths (.publication-commit.json) even when LongPathsEnabled=0,
    # while still rejecting nested reparse points before deleting anything outside.
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        Initialize-NativeStorageMethods
        $longRoot = Join-Path $temporaryRoot '.journal-confirm-20261030T012635Z-a6ec4c7a-7e62d1297dae41eabc7566ffa86a8d8b'
        New-Item -ItemType Directory -Path $longRoot | Out-Null
        $segments = @(
            'files', 'videos', 'retained-media', 'v1', 'events', 'MGkwNWE',
            'lanes', 'dXJuOm9zaDpzeXN0ZW06bGFuZTpsYW5lLTMy',
            'cameras', 'dXJuOm9zaDpzZW5zb3I6ZmZtcGVnOmxhbmU6bGFuZS0zMjow'
        )
        $extendedCurrent = [OscarStorageNative]::ToExtendedPath($longRoot)
        if (-not ('OscarLongPathTestHelper' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarLongPathTestHelper {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CreateDirectoryW(string lpPathName, IntPtr lpSecurityAttributes);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr hObject);
}
'@
        }
        foreach ($seg in $segments) {
            $extendedCurrent = "$extendedCurrent\$seg"
            Assert-True ([OscarLongPathTestHelper]::CreateDirectoryW($extendedCurrent, [IntPtr]::Zero)) "Failed to create long-path directory segment: $seg"
        }
        $deepFile = "$extendedCurrent\.publication-commit.json"
        Assert-True (($deepFile.Length - 4) -gt 270) "Expected synthetic retained-media scratch path >270 chars, got $($deepFile.Length - 4)."
        $fileHandle = [OscarLongPathTestHelper]::CreateFileW($deepFile, [uint32]0x40000000, [uint32]0, [IntPtr]::Zero, [uint32]2, [uint32]0x80, [IntPtr]::Zero)
        Assert-True ($fileHandle -ne [IntPtr](-1)) 'Failed to create >270-char .publication-commit.json fixture.'
        [void][OscarLongPathTestHelper]::CloseHandle($fileHandle)

        Assert-RegularDirectoryTree $longRoot 'long-path backup scratch fixture'
        Remove-DirectoryTreeLongPathSafe $longRoot 'long-path backup scratch fixture'
        Assert-True (-not (Test-Path -LiteralPath $longRoot)) 'Remove-DirectoryTreeLongPathSafe did not remove the >270-char backup scratch tree.'

        $junctionParent = Join-Path $temporaryRoot 'reparse-guard-root'
        $junctionTarget = Join-Path $temporaryRoot 'reparse-outside-target'
        New-Item -ItemType Directory -Path $junctionParent | Out-Null
        New-Item -ItemType Directory -Path $junctionTarget | Out-Null
        [IO.File]::WriteAllText((Join-Path $junctionTarget 'keep.txt'), "keep`n", $Utf8NoBom)
        $junctionLink = Join-Path $junctionParent 'nested-junction'
        & cmd.exe /c "mklink /J `"$junctionLink`" `"$junctionTarget`"" *> $null
        $junctionRejected = $false
        try {
            Remove-DirectoryTreeLongPathSafe $junctionParent 'reparse guard fixture'
        } catch {
            $junctionRejected = $_.Exception.Message.Contains('contains a reparse point')
        }
        Assert-True $junctionRejected 'Remove-DirectoryTreeLongPathSafe did not reject a nested junction reparse point.'
        Assert-True (Test-Path -LiteralPath (Join-Path $junctionTarget 'keep.txt') -PathType Leaf) 'Reparse guard deleted a file inside an external junction target.'
        & cmd.exe /c "rmdir `"$junctionLink`"" *> $null
        Remove-DirectoryTreeLongPathSafe $junctionParent 'reparse guard fixture'
    }

    # Verify Autoinstall USB Creator PBKDF2-SHA256 (310,000 iters) web admin password hashing & user-data rendering under PS 5.1
    $pbkdf2TestPw = 'TurnkeyPortal!2026#Admin'
    $pbkdf2Out = (& (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
        -File $autoinstallUsbScript -TestOscarPbkdf2Only $pbkdf2TestPw | Select-Object -First 1).Trim()
    Assert-True ($pbkdf2Out.StartsWith('# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:')) "Unexpected PBKDF2 output: $pbkdf2Out"
    Assert-True (-not $pbkdf2Out.Contains($pbkdf2TestPw)) 'Plaintext OSCAR web admin password leaked into PBKDF2 output.'
    $pbkdf2Parts = $pbkdf2Out -split ':'
    Assert-True ($pbkdf2Parts.Count -eq 5) "Expected 5 colon-separated PBKDF2 segments, got $($pbkdf2Parts.Count)."
    $saltBytes = [Convert]::FromBase64String($pbkdf2Parts[3])
    $dkBytes = [Convert]::FromBase64String($pbkdf2Parts[4])
    Assert-True ($saltBytes.Length -eq 16 -and $dkBytes.Length -eq 32) "Expected 16-byte salt and 32-byte PBKDF2-SHA256 derived key."
    $verifyKdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes([byte[]]([Text.Encoding]::UTF8.GetBytes($pbkdf2TestPw)), $saltBytes, 310000, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $expectedDk = [Convert]::ToBase64String($verifyKdf.GetBytes(32))
    $verifyKdf.Dispose()
    Assert-True ($pbkdf2Parts[4] -ceq $expectedDk) 'PowerShell 5.1 PBKDF2-SHA256 derived key did not match expected RFC2898 SHA256 key.'

    # Verify Training Sandbox TTL auto-shutdown hardening in oscar-sandbox.ps1
    $sandboxSource = [IO.File]::ReadAllText($sandboxScript)
    foreach ($requiredSandboxToken in @(
        'function Get-SandboxExpiryEpoch',
        'function Invoke-EnforceSandboxExpiry',
        'Invoke-EnforceSandboxExpiry',
        '-AllowStartIfOnBatteries',
        '-DontStopIfGoingOnBatteries',
        '-StartWhenAvailable',
        '-RunLevel Highest')) {
        Assert-True ($sandboxSource.Contains($requiredSandboxToken)) `
            "oscar-sandbox.ps1 is missing required TTL auto-shutdown safeguard: $requiredSandboxToken"
    }

    # Verify Autoinstall USB Creator printable Technician Handover One-Sheet PDF under PS 5.1
    $pdfTestDir = Join-Path $temporaryRoot 'onesheet-pdf-test'
    $pdfSeedDir = Join-Path $pdfTestDir 'seed'
    New-Item -ItemType Directory -Path $pdfSeedDir -Force | Out-Null
    $pdfLinuxPwFile = Join-Path $pdfTestDir 'linux-pw.txt'
    $pdfLuksFile = Join-Path $pdfTestDir 'luks.txt'
    $pdfWebPwFile = Join-Path $pdfTestDir 'web-pw.txt'
    $pdfSshKeyFile = Join-Path $pdfTestDir 'id_ed25519.pub'
    $pdfLanesFile = Join-Path $pdfTestDir 'lanes.csv'
    $pdfIsoFile = Join-Path $pdfTestDir 'ubuntu-24.04.5-live-server-amd64.iso'
    $pdfBundleFile = Join-Path $pdfTestDir 'oscar-3.12.0-ubuntu-x86_64-offline-full.zip'
    $pdfOutFile = Join-Path $pdfTestDir 'handover-onesheet.pdf'
    [IO.File]::WriteAllText($pdfLinuxPwFile, "P@ss(word)\#2026!Lin`n", $Utf8NoBom)
    [IO.File]::WriteAllText($pdfLuksFile, "Luks(Disk)\Passphrase!2026`n", $Utf8NoBom)
    [IO.File]::WriteAllText($pdfWebPwFile, "OscarWeb(Admin)\#2026!`n", $Utf8NoBom)
    [IO.File]::WriteAllText($pdfSshKeyFile, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestWinOneSheet tech@portal`n", $Utf8NoBom)
    [IO.File]::WriteAllText($pdfLanesFile, "Name,UniqueID,AutoStart`nLane 01,lane-01,true`n", $Utf8NoBom)
    [IO.File]::WriteAllText((Join-Path $pdfSeedDir 'backup-key.txt'), "BackupVault(Key)\2026!Sec`n", $Utf8NoBom)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\ubuntu\site-network.example.env') -Destination (Join-Path $pdfSeedDir 'site-network.env') -Force
    [IO.File]::WriteAllText($pdfIsoFile, "mock-iso`n", $Utf8NoBom)
    [IO.File]::WriteAllText($pdfBundleFile, "mock-bundle`n", $Utf8NoBom)
    $expectedWinSha = (Get-FileHash -LiteralPath $pdfBundleFile -Algorithm SHA256).Hash.ToLowerInvariant()

    & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
        -File $autoinstallUsbScript `
        -IsoPath $pdfIsoFile `
        -OfflineBundlePath $pdfBundleFile `
        -Hostname 'portal-gate-01' `
        -Username 'siteadmin' `
        -PasswordFile $pdfLinuxPwFile `
        -LuksPassphraseFile $pdfLuksFile `
        -RequireSudoPassword `
        -SshKeyFile $pdfSshKeyFile `
        -SshKeysOnly `
        -OscarAdminPasswordFile $pdfWebPwFile `
        -LanesFile $pdfLanesFile `
        -AutoInitOscar `
        -SeedDirectory $pdfSeedDir `
        -RenderOneSheetPdfOnly $pdfOutFile | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "create-autoinstall-usb.ps1 -RenderOneSheetPdfOnly failed with exit code $LASTEXITCODE."
    Assert-True (Test-Path -LiteralPath $pdfOutFile -PathType Leaf) 'Technician Handover One-Sheet PDF was not created.'
    $pdfBytes = [IO.File]::ReadAllBytes($pdfOutFile)
    $pdfLatin1 = [Text.Encoding]::GetEncoding(28591).GetString($pdfBytes)
    Assert-True ($pdfLatin1.StartsWith("%PDF-1.4`n")) 'Generated Windows One-Sheet PDF is missing %PDF-1.4 header.'
    Assert-True ($pdfLatin1.Contains("xref`n") -and $pdfLatin1.Contains("startxref`n") -and $pdfLatin1.EndsWith("%%EOF`n")) 'Generated Windows One-Sheet PDF is missing xref/EOF structure.'
    foreach ($expectedPdfToken in @(
        'TECHNICIAN ONE-SHEET',
        'portal-gate-01',
        'siteadmin',
        'P@ss\(word\)\\#2026!Lin',
        'Luks\(Disk\)\\Passphrase!2026',
        'OscarWeb\(Admin\)\\#2026!',
        'BackupVault\(Key\)\\2026!Sec',
        '198.51.100.10/24',
        '203.0.113.10/24',
        $expectedWinSha,
        'lanes.csv',
        'NEVER written to the USB drive',
        'FIELD DEPLOYMENT SIGN-OFF',
        '/Count 2',
        'DO NOT CHANGE THESE BIOS / UEFI SETTINGS',
        'PRE-BOOT BIOS / UEFI CHECKLIST',
        'Intel VMD',
        'H.265/HEVC',
        'Compact WSL 2 VHDX')) {
        Assert-True ($pdfLatin1.Contains($expectedPdfToken)) "Generated Windows One-Sheet PDF is missing expected token: $expectedPdfToken"
    }

    # Verify Desktop Standalone Workstation Technician Handover One-Sheet PDF rendering
    $pdfDeskIsoFile = Join-Path $pdfTestDir 'ubuntu-24.04.5-desktop-amd64.iso'
    $pdfOpPwFile = Join-Path $pdfTestDir 'op-pw.txt'
    $pdfDeskOutFile = Join-Path $pdfTestDir 'handover-onesheet-desktop.pdf'
    [IO.File]::WriteAllText($pdfDeskIsoFile, "mock-desktop-iso`n", $Utf8NoBom)
    [IO.File]::WriteAllText($pdfOpPwFile, "OpDesk(Pass)\2026!`n", $Utf8NoBom)
    & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
        -File $autoinstallUsbScript `
        -InstallProfile 'desktop' `
        -OperatorUser 'oscarop' `
        -OperatorPasswordFile $pdfOpPwFile `
        -IsoPath $pdfDeskIsoFile `
        -OfflineBundlePath $pdfBundleFile `
        -Hostname 'workstation-01' `
        -Username 'siteadmin' `
        -PasswordFile $pdfLinuxPwFile `
        -RenderOneSheetPdfOnly $pdfDeskOutFile | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "create-autoinstall-usb.ps1 desktop -RenderOneSheetPdfOnly failed with exit code $LASTEXITCODE."
    Assert-True (Test-Path -LiteralPath $pdfDeskOutFile -PathType Leaf) 'Desktop Technician Handover One-Sheet PDF was not created.'
    $pdfDeskLatin1 = [Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($pdfDeskOutFile))
    Assert-True ($pdfDeskLatin1.StartsWith("%PDF-1.4`n") -and $pdfDeskLatin1.Contains("xref`n") -and $pdfDeskLatin1.Contains("startxref`n") -and $pdfDeskLatin1.EndsWith("%%EOF`n")) 'Generated Desktop Windows One-Sheet PDF is missing valid PDF 1.4 structure.'
    foreach ($expectedDeskPdfToken in @(
        'Ubuntu Desktop + Local Firefox \(Standalone Workstation\)',
        'workstation-01',
        'oscarop',
        'OpDesk\(Pass\)\\2026!',
        'Local Firefox auto-trusts OSCAR TLS',
        'NEVER written to the USB drive',
        'FIELD DEPLOYMENT SIGN-OFF',
        '/Count 2',
        'DO NOT CHANGE THESE BIOS / UEFI SETTINGS',
        'PRE-BOOT BIOS / UEFI CHECKLIST',
        'Intel VMD',
        'H.265/HEVC',
        'Compact WSL 2 VHDX')) {
        Assert-True ($pdfDeskLatin1.Contains($expectedDeskPdfToken)) "Generated Desktop Windows One-Sheet PDF is missing expected token: $expectedDeskPdfToken"
    }

    # Verify ten-year scale hardening in compose.yaml and Windows USB backup / host-check scripts.
    $composeText = [IO.File]::ReadAllText($composeFile)
    $oscarSvcMatch = [regex]::Match($composeText, '(?ms)^  oscar:\r?\n(.*?)(?=^  postgres:\r?\n)')
    Assert-True $oscarSvcMatch.Success 'Could not locate oscar service block in compose.yaml.'
    $oscarSvcBlock = $oscarSvcMatch.Groups[1].Value
    Assert-True ($oscarSvcBlock.Contains('source: tls_certificate') -and $oscarSvcBlock.Contains('target: tls_certificate.pem')) 'compose.yaml oscar service must mount public tls_certificate secret.'
    Assert-True (-not $oscarSvcBlock.Contains('tls_private_key')) 'compose.yaml oscar service must NEVER mount tls_private_key.'

    $usbPsText = [IO.File]::ReadAllText($usbBackupScript)
    foreach ($expectedToken in @(
        'sync -IfAttached -Scheduled',
        'Resolve-SnapshotPostgresTarPath',
        'Get-AdaptivePgBaseBackupIntervalMinutes',
        'packs/postgres/pg-',
        '.last-full-scan-epoch',
        '"stateScanMode":')) {
        Assert-True ($usbPsText.Contains($expectedToken)) "oscar-usb-backup.ps1 is missing expected ten-year hardening token: $expectedToken"
    }

    $hostPrepText = [IO.File]::ReadAllText($hostPrepScript)
    Assert-True ($hostPrepText.Contains('gateway-tls-cert')) 'configure-windows-host.ps1 is missing gateway-tls-cert readiness check.'
    Assert-True ($hostPrepText.Contains('postgres-xid-headroom')) 'configure-windows-host.ps1 is missing postgres-xid-headroom advisory check.'
    Assert-True ($hostPrepText.Contains('$xidSql | & docker exec -i $pgCid sh -c')) 'configure-windows-host.ps1 must pipe XID SQL via stdin so PowerShell 5.1 native argument quoting cannot strip embedded quotes.'
    Assert-True (-not $hostPrepText.Contains('cat /run/secrets/')) 'configure-windows-host.ps1 must not invoke GNU cat on /run/secrets/ under Docker Desktop WSL 2 9p; use POSIX shell read -r instead.'
    Assert-True ($hostPrepText.Contains('IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password')) 'configure-windows-host.ps1 must read postgres_bootstrap_password via POSIX built-in read -r.'

    # Verify PostgreSQL 19 + PostGIS 3.7 native versioned PGDATA layout, gateway MQTT streaming,
    # and side-by-side major-upgrade guards in PowerShell 5.1.
    $postgisDockerfileText = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\postgis\Dockerfile'))
    $initExtText = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\postgis\init-extensions.sql'))
    $gatewayConfText = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\docker\gateway\default.conf'))
    Assert-True ($postgisDockerfileText.Contains('FROM postgres:19-trixie@sha256:')) 'postgis/Dockerfile must pin multi-arch postgres:19-trixie by digest.'
    Assert-True ($postgisDockerfileText.Contains('POSTGIS_MAJOR=3') -and $postgisDockerfileText.Contains('postgresql-${PG_MAJOR}-postgis-${POSTGIS_MAJOR}')) 'postgis/Dockerfile must set POSTGIS_MAJOR=3 and install PGDG PostGIS 3.7.'
    Assert-True ($postgisDockerfileText.Contains('ENV PGDATA=/var/lib/postgresql/19/docker')) 'postgis/Dockerfile must use native versioned PGDATA=/var/lib/postgresql/19/docker.'
    Assert-True ($postgisDockerfileText.Contains('/usr/local/bin/oscar-upgrade-pg-cluster')) 'postgis/Dockerfile must install /usr/local/bin/oscar-upgrade-pg-cluster.'
    Assert-True (-not $initExtText.Contains('postgis_tiger_geocoder')) 'postgis/init-extensions.sql must not install retired postgis_tiger_geocoder.'
    Assert-True ($composeText.Contains('- postgres_data:/var/lib/postgresql')) 'compose.yaml must mount postgres_data directly at /var/lib/postgresql.'
    Assert-True (-not $composeText.Contains('postgres_data:/var/lib/postgresql/data')) 'compose.yaml must not keep pre-4.0 flat /var/lib/postgresql/data mount.'
    Assert-True (-not $composeText.Contains('/var/lib/postgresql:rw,noexec,nosuid,nodev')) 'compose.yaml must not keep obsolete /var/lib/postgresql tmpfs mask.'
    Assert-True ($gatewayConfText.Contains('location ^~ /sensorhub/mqtt')) 'gateway default.conf must declare explicit unbuffered /sensorhub/mqtt WebSocket location.'
    Assert-True ($gatewayConfText.Contains('keepalive 128;')) 'gateway default.conf must configure keepalive 128 on oscar_backend.'

    function Get-PostgresImage { return 'oscar-postgis:test' }
    function Assert-LocalImage([string]$Image) { }
    function Get-PostgresImageMajorVersion([string]$Image) { return '19' }
    function Get-PostgresVolumeMajorVersion([string]$HelperImage, [string]$VolumeName = 'oscar_postgres_data') { return '19' }
    $noopResult = Invoke-PostgresMajorUpgradeIfNeeded
    Assert-True ($null -eq $noopResult) 'Invoke-PostgresMajorUpgradeIfNeeded must return null no-op when already at target major version.'
    function Get-PostgresVolumeMajorVersion([string]$HelperImage, [string]$VolumeName = 'oscar_postgres_data') { return '20' }
    $downgradeRejected = $false
    try {
        [void](Invoke-PostgresMajorUpgradeIfNeeded)
    } catch {
        $downgradeRejected = $_.Exception.Message.Contains('Refusing downgrade')
    }
    Assert-True $downgradeRejected 'Invoke-PostgresMajorUpgradeIfNeeded must fail closed when PG_VERSION is newer than target image.'
    function Get-PostgresVolumeMajorVersion([string]$HelperImage, [string]$VolumeName = 'oscar_postgres_data') { return 'LEGACY_FLAT_LAYOUT' }
    $flatLayoutRejected = $false
    try {
        [void](Invoke-PostgresMajorUpgradeIfNeeded)
    } catch {
        $flatLayoutRejected = $_.Exception.Message.Contains('pre-4.0 flat layout')
    }
    Assert-True $flatLayoutRejected 'Invoke-PostgresMajorUpgradeIfNeeded must fail closed on pre-4.0 flat PGDATA layouts.'

    # Verify OSCAR 4.0.0 >= 4.0.0 upgrade floor guard in oscar-setup.ps1
    & {
        $script:MockSourceVersion = '3.12.2'
        function Get-ConfiguredEnvValue([string]$Key) { return $script:MockSourceVersion }
        function Get-ReleaseVersion { return '4.0.0' }
        foreach ($unsupported in @('3.5.0', '3.8.0', '3.12.2', '')) {
            $script:MockSourceVersion = $unsupported
            $rejected = $false
            try { Assert-UpgradeSourceVersionSupported } catch { $rejected = $_.Exception.Message.Contains('require an existing OSCAR 4.0.0 or newer deployment') }
            Assert-True $rejected "Assert-UpgradeSourceVersionSupported did not reject pre-4.0 version '$unsupported'."
        }
        foreach ($supported in @('4.0.0', '4.1.0', '5.0.0')) {
            $script:MockSourceVersion = $supported
            Assert-UpgradeSourceVersionSupported
        }
    }

    # Verify oscar-update.ps1 SemVer & 4.0+ floor guards under strict-mode Windows PowerShell 5.1
    # (guards against cross-function $Matches scoping failures under Set-StrictMode).
    & {
        $env:OSCAR_UPDATE_TEST_MODE = '1'
        try {
            . $updateScript -Action help
            foreach ($valid40 in @('4.0.0', '4.0.0-dev.1', '4.1.2-rc.1', '5.0.0')) {
                Assert-SemVerFormat $valid40
                Assert-SemVer40 $valid40
            }
            foreach ($pre40 in @('3.12.2', '3.9.2', '0.9.0')) {
                Assert-SemVerFormat $pre40
                $rejected = $false
                try { Assert-SemVer40 $pre40 } catch { $rejected = $_.Exception.Message.Contains('requires OSCAR 4.0.0 or newer') }
                Assert-True $rejected "oscar-update.ps1 Assert-SemVer40 did not reject pre-4.0 version '$pre40'."
            }
            foreach ($invalidVer in @('', '4.0', 'v4.0.0', 'latest')) {
                $rejected = $false
                try { Assert-SemVer40 $invalidVer } catch { $rejected = $_.Exception.Message.Contains('Invalid release version format') }
                Assert-True $rejected "oscar-update.ps1 Assert-SemVer40 did not reject invalid version '$invalidVer'."
            }
            Assert-True (Test-SemVerGreater -A '4.0.0' -B '4.0.0-dev.1') 'Test-SemVerGreater must treat GA 4.0.0 as newer than 4.0.0-dev.1.'
            Assert-True (-not (Test-SemVerGreater -A '4.0.0-dev.1' -B '4.0.0')) 'Test-SemVerGreater must not treat 4.0.0-dev.1 as newer than GA 4.0.0.'
            Assert-True ((Assert-ChannelArg 'stable') -ceq 'stable') 'Assert-ChannelArg failed for stable.'
            Assert-True ((Assert-ChannelArg 'dev') -ceq 'dev') 'Assert-ChannelArg failed for dev.'

            # Verify Expand-ValidatedReleaseZip handles signed negative Int32 POSIX ExternalAttributes
            # (e.g. 0o100644 << 16 = 0x81A40000 = -2119958528 on Linux-built Gradle release ZIPs)
            # without overflowing [uint32] in Windows PowerShell 5.1, while still rejecting POSIX symlinks.
            Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
            $zipTestRoot = Join-Path $temporaryRoot 'update-zip-test'
            New-Item -ItemType Directory -Path $zipTestRoot -Force | Out-Null
            $validZip = Join-Path $zipTestRoot 'valid-posix.zip'
            $validOut = Join-Path $zipTestRoot 'valid-out'
            $za = [System.IO.Compression.ZipFile]::Open($validZip, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e = $za.CreateEntry('oscar-4.0.2/hello.txt')
                # 0o100644 << 16 = 0x81A40000 = -2119958528 (signed Int32)
                $e.ExternalAttributes = [int](-2119958528)
                $sw = New-Object System.IO.StreamWriter($e.Open())
                try { $sw.Write('ok') } finally { $sw.Dispose() }
            } finally { $za.Dispose() }
            Expand-ValidatedReleaseZip -ZipPath $validZip -DestinationDir $validOut
            Assert-True (Test-Path -LiteralPath (Join-Path $validOut 'oscar-4.0.2\hello.txt')) 'Expand-ValidatedReleaseZip failed to extract valid POSIX regular file.'

            $symZip = Join-Path $zipTestRoot 'symlink-posix.zip'
            $symOut = Join-Path $zipTestRoot 'symlink-out'
            $za = [System.IO.Compression.ZipFile]::Open($symZip, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e = $za.CreateEntry('oscar-4.0.2/evil-link')
                # 0o120777 << 16 = 0xA1FF0000 = -1577123840 (signed Int32)
                $e.ExternalAttributes = [int](-1577123840)
                $sw = New-Object System.IO.StreamWriter($e.Open())
                try { $sw.Write('/etc/passwd') } finally { $sw.Dispose() }
            } finally { $za.Dispose() }
            $symRejected = $false
            try { Expand-ValidatedReleaseZip -ZipPath $symZip -DestinationDir $symOut | Out-Null } catch { $symRejected = $_.Exception.Message.Contains('symbolic link') }
            Assert-True $symRejected 'Expand-ValidatedReleaseZip must reject POSIX symlink entries (0xA000).'

            # ORNL/oscar#139: Verify Get-ValidatedReleaseZipVersion derives version from
            # .env.example inside validated ZIPs (not filename regex scraping).
            $prereleaseZip = Join-Path $zipTestRoot 'oscar-4.1.0-rc.1.zip'
            $za = [System.IO.Compression.ZipFile]::Open($prereleaseZip, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e = $za.CreateEntry('oscar-4.1.0-rc.1/.env.example')
                $e.ExternalAttributes = [int](-2119958528)
                $sw = New-Object System.IO.StreamWriter($e.Open())
                try { $sw.Write("OSCAR_VERSION=4.1.0-rc.1`nOSCAR_HTTPS_PORT=443`n") } finally { $sw.Dispose() }
            } finally { $za.Dispose() }
            Assert-True ((Get-ValidatedReleaseZipVersion -ZipPath $prereleaseZip) -ceq '4.1.0-rc.1') `
                'Get-ValidatedReleaseZipVersion failed to extract 4.1.0-rc.1 from oscar-4.1.0-rc.1.zip.'

            $offlineZip = Join-Path $zipTestRoot 'oscar-4.0.2-windows-x86_64-offline-full.zip'
            $za = [System.IO.Compression.ZipFile]::Open($offlineZip, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e = $za.CreateEntry('oscar-4.0.2/.env.example')
                $e.ExternalAttributes = [int](-2119958528)
                $sw = New-Object System.IO.StreamWriter($e.Open())
                try { $sw.Write("OSCAR_VERSION=4.0.2`r`n") } finally { $sw.Dispose() }
            } finally { $za.Dispose() }
            Assert-True ((Get-ValidatedReleaseZipVersion -ZipPath $offlineZip) -ceq '4.0.2') `
                'Get-ValidatedReleaseZipVersion failed to extract 4.0.2 from offline-full zip filename.'

            $rootEnvZip = Join-Path $zipTestRoot 'root-env-bundle.zip'
            $za = [System.IO.Compression.ZipFile]::Open($rootEnvZip, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e = $za.CreateEntry('.env.example')
                $sw = New-Object System.IO.StreamWriter($e.Open())
                try { $sw.Write("OSCAR_VERSION=4.2.0`n") } finally { $sw.Dispose() }
            } finally { $za.Dispose() }
            Assert-True ((Get-ValidatedReleaseZipVersion -ZipPath $rootEnvZip) -ceq '4.2.0') `
                'Get-ValidatedReleaseZipVersion failed on root-level .env.example.'

            $missingEnvRejected = $false
            try { Get-ValidatedReleaseZipVersion -ZipPath $validZip | Out-Null } catch { $missingEnvRejected = $_.Exception.Message.Contains('.env.example') }
            Assert-True $missingEnvRejected 'Get-ValidatedReleaseZipVersion must reject zips missing .env.example.'

            $pre40Zip = Join-Path $zipTestRoot 'oscar-3.12.2.zip'
            $za = [System.IO.Compression.ZipFile]::Open($pre40Zip, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e = $za.CreateEntry('oscar-3.12.2/.env.example')
                $sw = New-Object System.IO.StreamWriter($e.Open())
                try { $sw.Write("OSCAR_VERSION=3.12.2`n") } finally { $sw.Dispose() }
            } finally { $za.Dispose() }
            $pre40ZipRejected = $false
            try { Get-ValidatedReleaseZipVersion -ZipPath $pre40Zip | Out-Null } catch { $pre40ZipRejected = $_.Exception.Message.Contains('requires OSCAR 4.0.0 or newer') }
            Assert-True $pre40ZipRejected 'Get-ValidatedReleaseZipVersion must reject pre-4.0 OSCAR_VERSION.'

            $zipSlipVerZip = Join-Path $zipTestRoot 'zipslip-ver.zip'
            $za = [System.IO.Compression.ZipFile]::Open($zipSlipVerZip, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                $e1 = $za.CreateEntry('oscar-4.1.0/.env.example')
                $sw1 = New-Object System.IO.StreamWriter($e1.Open())
                try { $sw1.Write("OSCAR_VERSION=4.1.0`n") } finally { $sw1.Dispose() }
                $e2 = $za.CreateEntry('../evil.txt')
                $sw2 = New-Object System.IO.StreamWriter($e2.Open())
                try { $sw2.Write('x') } finally { $sw2.Dispose() }
            } finally { $za.Dispose() }
            $slipVerRejected = $false
            try { Get-ValidatedReleaseZipVersion -ZipPath $zipSlipVerZip | Out-Null } catch { $slipVerRejected = $_.Exception.Message.Contains('Zip-Slip') }
            Assert-True $slipVerRejected 'Get-ValidatedReleaseZipVersion must reject Zip-Slip entries before reading .env.example.'

            # ORNL/oscar#139: Verify Invoke-PollBridge handles malformed JSON and missing
            # properties under Set-StrictMode -Version 2.0 by always writing FAILED status.
            $script:mockBridgeRaw = ''
            $script:mockBridgeStatuses = New-Object System.Collections.ArrayList
            $script:mockUpgradeCalls = New-Object System.Collections.ArrayList
            function Assert-Administrator { }
            function Get-RunningOscarContainerId { return 'mock-oscar-cid' }
            function Invoke-UpdateControlSh {
                param([string]$ShCmd, [string]$StdinText = '')
                if ($ShCmd -like '*request.json*') { return $script:mockBridgeRaw }
                return 'yes'
            }
            function Write-BridgeStatusJson {
                param(
                    [string]$State,
                    [string]$Stage = '',
                    [int]$Pct = 0,
                    [string]$TargetVer = '',
                    [string]$ReqId = '',
                    [string]$JobAction = '',
                    [string]$Message = ''
                )
                [void]$script:mockBridgeStatuses.Add([pscustomobject]@{
                    State = $State; Stage = $Stage; TargetVer = $TargetVer; ReqId = $ReqId; JobAction = $JobAction; Message = $Message
                })
            }
            function Invoke-SystemUpgrade {
                param(
                    [string]$TargetVer = '',
                    [string]$ZipSource = '',
                    [string]$ExpectedSha = '',
                    [bool]$CreateBackupFirst = $false,
                    [string]$ReqId = 'cli',
                    [string]$JobAction = 'upgrade',
                    [string]$TargetChannel = ''
                )
                [void]$script:mockUpgradeCalls.Add([pscustomobject]@{
                    TargetVer = $TargetVer; ExpectedSha = $ExpectedSha; CreateBackupFirst = $CreateBackupFirst; ReqId = $ReqId; JobAction = $JobAction
                })
            }

            $prevWarnPref = $WarningPreference
            $WarningPreference = 'SilentlyContinue'
            try {
                $script:mockBridgeStatuses.Clear()
                $script:mockBridgeRaw = '{broken json'
                Invoke-PollBridge
                Assert-True ($script:mockBridgeStatuses.Count -eq 1 -and $script:mockBridgeStatuses[0].State -ceq 'FAILED' -and $script:mockBridgeStatuses[0].Message.Contains('malformed JSON')) `
                    'Invoke-PollBridge must write FAILED status on invalid JSON.'

                $script:mockBridgeStatuses.Clear()
                $script:mockBridgeRaw = '["not-an-object"]'
                Invoke-PollBridge
                Assert-True ($script:mockBridgeStatuses.Count -eq 1 -and $script:mockBridgeStatuses[0].State -ceq 'FAILED') `
                    'Invoke-PollBridge must write FAILED status on non-object JSON.'

                $script:mockBridgeStatuses.Clear()
                $script:mockBridgeRaw = '{"requestId":"req-no-action"}'
                Invoke-PollBridge
                Assert-True ($script:mockBridgeStatuses.Count -eq 1 -and $script:mockBridgeStatuses[0].State -ceq 'FAILED') `
                    'Invoke-PollBridge must write FAILED status when action is missing.'

                $script:mockBridgeStatuses.Clear()
                $script:mockUpgradeCalls.Clear()
                $script:mockBridgeRaw = '{"requestId":"req-omit-backup","action":"upgrade-github","targetVersion":"4.1.0"}'
                Invoke-PollBridge
                Assert-True ($script:mockUpgradeCalls.Count -eq 1 -and $script:mockUpgradeCalls[0].CreateBackupFirst -eq $false -and $script:mockUpgradeCalls[0].ExpectedSha -ceq '') `
                    'Invoke-PollBridge must handle omitted optional fields (createBackupFirst/expectedSha256) cleanly under StrictMode.'

                $script:mockBridgeStatuses.Clear()
                $script:mockBridgeRaw = '{"requestId":"req-staged-missing","action":"upgrade-staged","targetVersion":"4.1.0"}'
                Invoke-PollBridge
                Assert-True ($script:mockBridgeStatuses.Count -eq 1 -and $script:mockBridgeStatuses[0].State -ceq 'FAILED' -and $script:mockBridgeStatuses[0].Message.Contains('staged bundle filename')) `
                    'Invoke-PollBridge must write FAILED status when staged bundleFileName is omitted.'
            } finally {
                $WarningPreference = $prevWarnPref
            }
        } finally {
            Remove-Item Env:OSCAR_UPDATE_TEST_MODE -ErrorAction SilentlyContinue
        }
    }

    # Verify native PowerShell 5.1 / C# RFC 8032 Ed25519 verifier (OscarEd25519Verifier,
    # Test-NativeEd25519FileSignature, and Assert-ReleaseSignature) with official RFC 8032
    # Section 7.1 test vectors, multi-chunk (> 1 MiB) streaming, tamper rejection, strict
    # S < L non-malleability, canonical point decoding, and multi-key rotation bundles.
    & {
        $prevTestMode = $env:OSCAR_UPDATE_TEST_MODE
        $prevSkipSsl = $env:OSCAR_UPDATE_SKIP_HOST_OPENSSL
        $prevPubKey = $env:OSCAR_RELEASE_SIGNING_PUBKEY
        $prevReqSigned = $env:OSCAR_REQUIRE_SIGNED_UPDATES
        $env:OSCAR_UPDATE_TEST_MODE = '1'
        $env:OSCAR_UPDATE_SKIP_HOST_OPENSSL = '1'
        $env:OSCAR_REQUIRE_SIGNED_UPDATES = 'true'
        try {
            . $updateScript -Action help
            function ConvertFrom-TestHex([string]$Hex) {
                $clean = ($Hex -replace '\s+', '')
                $bytes = New-Object byte[] ($clean.Length / 2)
                for ($hi = 0; $hi -lt $bytes.Length; $hi++) {
                    $bytes[$hi] = [Convert]::ToByte($clean.Substring($hi * 2, 2), 16)
                }
                return ,$bytes
            }

            $edDir = Join-Path $temporaryRoot 'ed25519-rfc8032-suite'
            $edWork = Join-Path $edDir 'work'
            New-Item -ItemType Directory -Path $edDir, $edWork -Force | Out-Null

            $pemKey1 = "-----BEGIN PUBLIC KEY-----`nMCowBQYDK2VwAyEA11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=`n-----END PUBLIC KEY-----`n"
            $pemKey2 = "-----BEGIN PUBLIC KEY-----`nMCowBQYDK2VwAyEAPUAXw+hDiVqStwqnTRt+vJyYLM8uxJaMwM1V8Sr0Zgw=`n-----END PUBLIC KEY-----`n"
            $pemKey3 = "-----BEGIN PUBLIC KEY-----`nMCowBQYDK2VwAyEA/FHNjmIYoaONpH7QAjDwWAgW7RO6MwOsXeuRFUiQgCU=`n-----END PUBLIC KEY-----`n"

            $sig1 = ConvertFrom-TestHex 'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b'
            $sig2 = ConvertFrom-TestHex '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00'
            $sig3 = ConvertFrom-TestHex '6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a'
            $sigBig = ConvertFrom-TestHex '9261b4d4a131685e6a9f77c843f49d10aa1b0e84a526ca63b1a798ce790a7193be08ede489c8baaa0c92401ce50e23733ea15591d746d53d23003076254d5b04'
            # Malleable TEST 2 signature with S' = S + L >= L (satisfies group equation without S < L bound)
            $sig2Malleable = ConvertFrom-TestHex '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69daf52db7415978abc61b2c2eb6aeebfca0387b2eaeb4302aeeb00d291612bb0c10'

            $msg1Path = Join-Path $edDir 'rfc8032-test1.bin'
            $msg2Path = Join-Path $edDir 'rfc8032-test2.bin'
            $msg3Path = Join-Path $edDir 'rfc8032-test3.bin'
            $msgBigPath = Join-Path $edDir 'multi-chunk-1mib.bin'

            [IO.File]::WriteAllBytes($msg1Path, [byte[]]@())
            [IO.File]::WriteAllBytes($msg2Path, [byte[]]@(0x72))
            [IO.File]::WriteAllBytes($msg3Path, [byte[]]@(0xAF, 0x82))

            $bigLen = 1048576 + 12345
            $bigBytes = New-Object byte[] $bigLen
            $pat = New-Object byte[] 251
            for ($pi = 0; $pi -lt 251; $pi++) { $pat[$pi] = [byte]$pi }
            $pos = 0
            while ($pos -lt $bigLen) {
                $chunk = [Math]::Min(251, $bigLen - $pos)
                [Buffer]::BlockCopy($pat, 0, $bigBytes, $pos, $chunk)
                $pos += $chunk
            }
            [IO.File]::WriteAllBytes($msgBigPath, $bigBytes)

            # 1. RFC 8032 Section 7.1 TEST 1, TEST 2, TEST 3 + >1 MiB streaming chunk boundary
            Assert-True (Test-NativeEd25519FileSignature -FilePath $msg1Path -SignatureBytes $sig1 -PublicKeyPems @($pemKey1)) `
                'Native Ed25519 verifier failed RFC 8032 TEST 1 (empty message).'
            Assert-True (Test-NativeEd25519FileSignature -FilePath $msg2Path -SignatureBytes $sig2 -PublicKeyPems @($pemKey2)) `
                'Native Ed25519 verifier failed RFC 8032 TEST 2 (0x72).'
            Assert-True (Test-NativeEd25519FileSignature -FilePath $msg3Path -SignatureBytes $sig3 -PublicKeyPems @($pemKey3)) `
                'Native Ed25519 verifier failed RFC 8032 TEST 3 (0xaf82).'
            Assert-True (Test-NativeEd25519FileSignature -FilePath $msgBigPath -SignatureBytes $sigBig -PublicKeyPems @($pemKey1)) `
                'Native Ed25519 verifier failed >1 MiB multi-chunk streaming payload.'

            # 2. Tampered payload (1 bit flipped) MUST fail
            $tamperedMsg3Path = Join-Path $edDir 'rfc8032-test3-tampered.bin'
            [IO.File]::WriteAllBytes($tamperedMsg3Path, [byte[]]@(0xAF, 0x83))
            Assert-True (-not (Test-NativeEd25519FileSignature -FilePath $tamperedMsg3Path -SignatureBytes $sig3 -PublicKeyPems @($pemKey3))) `
                'Native Ed25519 verifier accepted 1-bit tampered payload.'

            $tamperedBigPath = Join-Path $edDir 'multi-chunk-1mib-tampered.bin'
            $bigBytes[$bigLen - 1] = [byte]($bigBytes[$bigLen - 1] -bxor 1)
            [IO.File]::WriteAllBytes($tamperedBigPath, $bigBytes)
            Assert-True (-not (Test-NativeEd25519FileSignature -FilePath $tamperedBigPath -SignatureBytes $sigBig -PublicKeyPems @($pemKey1))) `
                'Native Ed25519 verifier accepted >1 MiB payload with 1 bit flipped in final chunk.'

            # 3. Tampered signature (1 bit flipped) MUST fail
            $badSig2 = [byte[]]$sig2.Clone()
            $badSig2[0] = [byte]($badSig2[0] -bxor 1)
            Assert-True (-not (Test-NativeEd25519FileSignature -FilePath $msg2Path -SignatureBytes $badSig2 -PublicKeyPems @($pemKey2))) `
                'Native Ed25519 verifier accepted 1-bit tampered signature.'

            # 4. Wrong public key MUST fail
            Assert-True (-not (Test-NativeEd25519FileSignature -FilePath $msg2Path -SignatureBytes $sig2 -PublicKeyPems @($pemKey1))) `
                'Native Ed25519 verifier accepted wrong public key.'

            # 5. Non-canonical malleable signature (S >= L) MUST fail
            Assert-True (-not (Test-NativeEd25519FileSignature -FilePath $msg2Path -SignatureBytes $sig2Malleable -PublicKeyPems @($pemKey2))) `
                'Native Ed25519 verifier accepted non-canonical malleable signature (S >= L).'

            # 6. Non-canonical point encodings (y >= P, and x == 0 with sign == 1) MUST fail
            $nonCanonY = ConvertFrom-TestHex 'edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f0000000000000000000000000000000000000000000000000000000000000000'
            $nonCanonXZeroSign1 = ConvertFrom-TestHex '01000000000000000000000000000000000000000000000000000000000000800000000000000000000000000000000000000000000000000000000000000000'
            Assert-True (-not (Test-NativeEd25519FileSignature -FilePath $msg1Path -SignatureBytes $nonCanonY -PublicKeyPems @($pemKey1))) `
                'Native Ed25519 verifier accepted non-canonical y >= P point encoding.'
            Assert-True (-not (Test-NativeEd25519FileSignature -FilePath $msg1Path -SignatureBytes $nonCanonXZeroSign1 -PublicKeyPems @($pemKey1))) `
                'Native Ed25519 verifier accepted non-canonical x == 0 with sign == 1 point encoding.'

            # 7. Multi-key rotation PEM bundle (valid key as key #2) MUST pass
            Assert-True (Test-NativeEd25519FileSignature -FilePath $msg3Path -SignatureBytes $sig3 -PublicKeyPems @($pemKey1, $pemKey3)) `
                'Native Ed25519 verifier failed multi-key rotation array with valid key as key #2.'

            # 8. End-to-end Assert-ReleaseSignature through Tier 2 native verifier (raw + Base64 .sig,
            #    multi-key rotation bundle, tampered payload/sig, wrong key, and malleable S >= L)
            $pubSinglePath = Join-Path $edDir 'pub-key1.pem'
            $pubKey2Path = Join-Path $edDir 'pub-key2.pem'
            $pubRotPath = Join-Path $edDir 'pub-rotation.pem'
            [IO.File]::WriteAllText($pubSinglePath, $pemKey1, $Utf8NoBom)
            [IO.File]::WriteAllText($pubKey2Path, $pemKey2, $Utf8NoBom)
            [IO.File]::WriteAllText($pubRotPath, ($pemKey1 + "`n" + $pemKey3), $Utf8NoBom)

            # Raw binary .sig on >1 MiB payload
            [IO.File]::WriteAllBytes("$msgBigPath.sig", $sigBig)
            $env:OSCAR_RELEASE_SIGNING_PUBKEY = $pubSinglePath
            Assert-ReleaseSignature -ZipPath $msgBigPath -WorkTmp $edWork

            # Base64-encoded .sig on empty TEST 1 payload
            [IO.File]::WriteAllText("$msg1Path.sig", ([Convert]::ToBase64String($sig1) + "`n"), $Utf8NoBom)
            Assert-ReleaseSignature -ZipPath $msg1Path -WorkTmp $edWork

            # Multi-key rotation PEM bundle (valid key is key #2)
            [IO.File]::WriteAllBytes("$msg3Path.sig", $sig3)
            $env:OSCAR_RELEASE_SIGNING_PUBKEY = $pubRotPath
            Assert-ReleaseSignature -ZipPath $msg3Path -WorkTmp $edWork

            # Assert-ReleaseSignature MUST throw on tampered payload
            [IO.File]::WriteAllBytes("$tamperedMsg3Path.sig", $sig3)
            $tamperThrew = $false
            try { Assert-ReleaseSignature -ZipPath $tamperedMsg3Path -WorkTmp $edWork } catch { $tamperThrew = $_.Exception.Message.Contains('native RFC 8032 verifier') }
            Assert-True $tamperThrew 'Assert-ReleaseSignature did not reject tampered payload via native RFC 8032 verifier.'

            # Assert-ReleaseSignature MUST throw on tampered signature
            [IO.File]::WriteAllBytes("$msg2Path.sig", $badSig2)
            $env:OSCAR_RELEASE_SIGNING_PUBKEY = $pubKey2Path
            $badSigThrew = $false
            try { Assert-ReleaseSignature -ZipPath $msg2Path -WorkTmp $edWork } catch { $badSigThrew = $_.Exception.Message.Contains('native RFC 8032 verifier') }
            Assert-True $badSigThrew 'Assert-ReleaseSignature did not reject 1-bit tampered signature.'

            # Assert-ReleaseSignature MUST throw on wrong public key
            [IO.File]::WriteAllBytes("$msg2Path.sig", $sig2)
            $env:OSCAR_RELEASE_SIGNING_PUBKEY = $pubSinglePath
            $wrongKeyThrew = $false
            try { Assert-ReleaseSignature -ZipPath $msg2Path -WorkTmp $edWork } catch { $wrongKeyThrew = $_.Exception.Message.Contains('native RFC 8032 verifier') }
            Assert-True $wrongKeyThrew 'Assert-ReleaseSignature did not reject wrong public key.'

            # Assert-ReleaseSignature MUST throw on malleable S >= L signature
            [IO.File]::WriteAllBytes("$msg2Path.sig", $sig2Malleable)
            $env:OSCAR_RELEASE_SIGNING_PUBKEY = $pubKey2Path
            $malThrew = $false
            try { Assert-ReleaseSignature -ZipPath $msg2Path -WorkTmp $edWork } catch { $malThrew = $_.Exception.Message.Contains('native RFC 8032 verifier') }
            Assert-True $malThrew 'Assert-ReleaseSignature did not reject malleable S >= L signature.'

            # 9. Signed updates default to required when OSCAR_REQUIRE_SIGNED_UPDATES is unset; CLI -AllowUnsigned opts out cleanly
            Remove-Item Env:OSCAR_REQUIRE_SIGNED_UPDATES -ErrorAction SilentlyContinue
            Assert-True (Test-SignedUpdatesRequired) 'Test-SignedUpdatesRequired must default to $true when OSCAR_REQUIRE_SIGNED_UPDATES is unset.'
            $env:OSCAR_RELEASE_SIGNING_PUBKEY = ''
            Assert-ReleaseSignature -ZipPath $msg2Path -WorkTmp $edWork -AllowUnsigned $true
        } finally {
            if ($null -eq $prevTestMode) { Remove-Item Env:OSCAR_UPDATE_TEST_MODE -ErrorAction SilentlyContinue } else { $env:OSCAR_UPDATE_TEST_MODE = $prevTestMode }
            if ($null -eq $prevSkipSsl) { Remove-Item Env:OSCAR_UPDATE_SKIP_HOST_OPENSSL -ErrorAction SilentlyContinue } else { $env:OSCAR_UPDATE_SKIP_HOST_OPENSSL = $prevSkipSsl }
            if ($null -eq $prevPubKey) { Remove-Item Env:OSCAR_RELEASE_SIGNING_PUBKEY -ErrorAction SilentlyContinue } else { $env:OSCAR_RELEASE_SIGNING_PUBKEY = $prevPubKey }
            if ($null -eq $prevReqSigned) { Remove-Item Env:OSCAR_REQUIRE_SIGNED_UPDATES -ErrorAction SilentlyContinue } else { $env:OSCAR_REQUIRE_SIGNED_UPDATES = $prevReqSigned }
        }
    }

    # Regression checks for PR #120 (multi-SSH-key preservation in Read-SshKeysFromFiles
    # and rotate-key validating non-empty key before deleting tunnel state)
    $autoinstallPs1 = Join-Path $repoRoot 'dist\release\ubuntu\create-autoinstall-usb.ps1'
    $autoinstallSrc = [IO.File]::ReadAllText($autoinstallPs1)
    $fnStart = $autoinstallSrc.IndexOf('function Read-SshKeysFromFiles')
    $fnEnd = $autoinstallSrc.IndexOf('function New-RandomUsbPassword', $fnStart)
    Assert-True ($fnStart -ge 0 -and $fnEnd -gt $fnStart) 'Could not locate Read-SshKeysFromFiles in create-autoinstall-usb.ps1.'
    $readKeysDef = $autoinstallSrc.Substring($fnStart, $fnEnd - $fnStart)
    & {
        Invoke-Expression $readKeysDef
        $sshTestDir = Join-Path $temporaryRoot 'ssh-multi-key-test'
        New-Item -ItemType Directory -Path $sshTestDir -Force | Out-Null
        $k1 = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyOne111111111111111111111111111111111 admin1@example.test'
        $k2 = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyTwo222222222222222222222222222222222 admin2@example.test'
        $multiFile = Join-Path $sshTestDir 'multi.pub'
        [IO.File]::WriteAllText($multiFile, "# comment`n$k1`n`n$k2`n", [Text.UTF8Encoding]::new($false))
        $collected = @(Read-SshKeysFromFiles @($multiFile))
        Assert-True ($collected.Count -eq 2) "Read-SshKeysFromFiles collapsed 2 keys into $($collected.Count) element(s)."
        Assert-True ($collected[0] -is [string] -and $collected[0] -ceq $k1) 'First SSH key mismatch.'
        Assert-True ($collected[1] -is [string] -and $collected[1] -ceq $k2) 'Second SSH key mismatch.'
        $emptyFile = Join-Path $sshTestDir 'empty.pub'
        [IO.File]::WriteAllText($emptyFile, "# comment only`n", [Text.UTF8Encoding]::new($false))
        $emptyCollected = @(Read-SshKeysFromFiles @($emptyFile))
        Assert-True ($emptyCollected.Count -eq 0) "Expected 0 keys from comment-only file, got $($emptyCollected.Count)."
    }

    $raPs1Path = Join-Path $repoRoot 'dist\release\oscar-remote-access.ps1'
    $raPs1Src = [IO.File]::ReadAllText($raPs1Path)
    $rotIdx = $raPs1Src.IndexOf("'rotate-key'")
    $rawKeyIdx = $raPs1Src.IndexOf('Auth key file is empty.', $rotIdx)
    $rmStateIdx = $raPs1Src.IndexOf('Remove-Item -LiteralPath $stateDir', $rotIdx)
    Assert-True ($rotIdx -ge 0 -and $rawKeyIdx -gt $rotIdx -and $rmStateIdx -gt $rawKeyIdx) `
        'oscar-remote-access.ps1 rotate-key must reject an empty key file before removing $stateDir.'

    # Regression checks for interrupted PG major upgrade probe & Windows oscar-usb-backup.ps1 hardening
    $pgProbeStart = $storageSource.IndexOf('function Get-PostgresVolumeMajorVersion', [StringComparison]::Ordinal)
    $pgProbeEnd = $storageSource.IndexOf('function Find-LocalPostgresImageForMajor', $pgProbeStart, [StringComparison]::Ordinal)
    Assert-True ($pgProbeStart -ge 0 -and $pgProbeEnd -gt $pgProbeStart) 'Could not locate Get-PostgresVolumeMajorVersion in oscar-storage.ps1.'
    $pgProbeSrc = $storageSource.Substring($pgProbeStart, $pgProbeEnd - $pgProbeStart)
    $rbProbeIdx = $pgProbeSrc.IndexOf('for rb_dir in /var/lib/postgresql/.oscar-rollback-[0-9]*', [StringComparison]::Ordinal)
    $countEq1Idx = $pgProbeSrc.IndexOf('elif [ "$count" -eq 1 ]', [StringComparison]::Ordinal)
    Assert-True ($rbProbeIdx -ge 0 -and $countEq1Idx -gt $rbProbeIdx -and
        $pgProbeSrc.Contains('INTERRUPTED_UPGRADE_INCOMPLETE:') -and
        $pgProbeSrc.Contains('MISMATCH:.oscar-rollback-')) `
        'Windows Get-PostgresVolumeMajorVersion must check .oscar-rollback-* before count -eq 1 and validate rollback PG_VERSION.'
    Assert-True ($storageSource.Contains("if (`$clusterMajor -like 'INTERRUPTED_UPGRADE:*')")) `
        'Windows Invoke-PostgresMajorUpgradeIfNeeded must fail closed on INTERRUPTED_UPGRADE:*.'

    $usbBackupPs1 = Join-Path $repoRoot 'dist\release\oscar-usb-backup.ps1'
    $usbBackupSrc = [IO.File]::ReadAllText($usbBackupPs1)
    Assert-True (-not $usbBackupSrc.Contains('cmd.exe')) 'oscar-usb-backup.ps1 must not invoke cmd.exe /c.'
    Assert-True (-not $usbBackupSrc.Contains('tar -C /tmp/h -cf - .')) 'oscar-usb-backup.ps1 helper pipeline must not archive root . directory entry.'
    Assert-True ($usbBackupSrc.Contains('tar -C /tmp/h -cf - README-DATA-ADMIN.txt COPY-TO-ANOTHER-DRIVE.bat copy-to-another-drive.sh')) 'oscar-usb-backup.ps1 helper pipeline must explicitly archive laptop helper scripts.'
    Assert-True (-not $usbBackupSrc.Contains('tar -C /tmp/s -cf - .')) 'oscar-usb-backup.ps1 credential decrypt pipeline must not archive root . directory entry.'
    Assert-True ($usbBackupSrc.Contains("--exclude='./.javacpp'")) 'oscar-usb-backup.ps1 inline state tar must exclude ./.javacpp.'
    Assert-True ($storageSource.Contains("--exclude='./.javacpp'")) 'oscar-storage.ps1 state backup tar must exclude ./.javacpp.'
    $tarFmtStart = $usbBackupSrc.IndexOf('function Format-TarDirectoryArg', [StringComparison]::Ordinal)
    $tarFmtEnd = $usbBackupSrc.IndexOf('function Assert-SafeOperatorPath', $tarFmtStart, [StringComparison]::Ordinal)
    $safePathEnd = $usbBackupSrc.IndexOf('function Initialize-BinaryPipeHelper', $tarFmtEnd, [StringComparison]::Ordinal)
    $pipeEnd = $usbBackupSrc.IndexOf('function Get-FileSha256Lower', $safePathEnd, [StringComparison]::Ordinal)
    Assert-True ($tarFmtStart -ge 0 -and $tarFmtEnd -gt $tarFmtStart -and $safePathEnd -gt $tarFmtEnd -and $pipeEnd -gt $safePathEnd) `
        'Could not isolate Format-TarDirectoryArg / Assert-SafeOperatorPath / Invoke-ProcessPipeline in oscar-usb-backup.ps1.'
    $usbHelpersDef = $usbBackupSrc.Substring($tarFmtStart, $pipeEnd - $tarFmtStart)
    & {
        function Fail([string]$Message) { throw $Message }
        Invoke-Expression $usbHelpersDef
        Assert-True ((Format-TarDirectoryArg 'R:\') -ceq 'R:\.') 'Format-TarDirectoryArg did not normalize drive root R:\ to R:\..'
        Assert-True ((Format-TarDirectoryArg 'D:\OSCAR-Backup\') -ceq 'D:\OSCAR-Backup\.') 'Format-TarDirectoryArg did not normalize trailing backslash.'
        Assert-True ((Format-TarDirectoryArg 'D:\OSCAR-Backup') -ceq 'D:\OSCAR-Backup\.') 'Format-TarDirectoryArg did not append \. to normal path.'
        $ctrlRejected = $false
        try { Assert-SafeOperatorPath "C:\safe`npath" '-Path' | Out-Null } catch { $ctrlRejected = $_.Exception.Message.Contains('control characters') }
        Assert-True $ctrlRejected 'Assert-SafeOperatorPath must reject control characters.'

        # Exercise real Windows System32\tar.exe extraction onto a bare Windows drive root (subst X:\)
        # using explicit file entries (no root ./ entry) via OscarUsbBinaryPipe::RunPipeline.
        $tarExePath = Join-Path $env:SystemRoot 'System32\tar.exe'
        $helperSrcDir = Join-Path $temporaryRoot 'usb-helper-src'
        $bareRootBacking = Join-Path $temporaryRoot 'usb-bare-root'
        $nestedSrcDir = Join-Path $temporaryRoot 'usb-nested-src'
        New-Item -ItemType Directory -Path $helperSrcDir, $bareRootBacking, (Join-Path $nestedSrcDir 'datasets\observations\date=2026-01-01\profile=default') -Force | Out-Null
        $utf8NoBomLocal = New-Object Text.UTF8Encoding($false)
        [IO.File]::WriteAllText((Join-Path $helperSrcDir 'README-DATA-ADMIN.txt'), "OSCAR USB README`n", $utf8NoBomLocal)
        [IO.File]::WriteAllText((Join-Path $helperSrcDir 'COPY-TO-ANOTHER-DRIVE.bat'), "@echo off`r`necho ok`r`n", $utf8NoBomLocal)
        [IO.File]::WriteAllText((Join-Path $helperSrcDir 'copy-to-another-drive.sh'), "#!/usr/bin/env bash`necho ok`n", $utf8NoBomLocal)
        [IO.File]::WriteAllText((Join-Path $nestedSrcDir 'datasets\observations\date=2026-01-01\profile=default\gen.parquet'), "parquet-bytes`n", $utf8NoBomLocal)

        $testDrive = $null
        foreach ($cand in @('Z','Y','X','W','V','U','T','S','R','Q','P','O','N','M')) {
            if (-not [IO.Directory]::Exists("${cand}:\")) { $testDrive = $cand; break }
        }
        Assert-True ($null -ne $testDrive) 'No unused Windows drive letter available for bare drive-root tar.exe test.'
        $substExe = Join-Path $env:SystemRoot 'System32\subst.exe'
        & $substExe "${testDrive}:" $bareRootBacking
        Assert-True ($LASTEXITCODE -eq 0) "subst.exe failed mapping ${testDrive}: to $bareRootBacking."
        try {
            $bareRoot = "${testDrive}:\"

            # Verify OscarUsbBinaryPipe preserves exact binary stdin/stdout bytes with zero
            # UTF-8 BOM (EF BB BF) injection even under chcp 65001 / UTF-8 consoles in PS 5.1.
            $helperTarArchive = Join-Path $temporaryRoot 'helper-stream.tar'
            $createTarRc = Invoke-ProcessToFile $tarExePath @('-C', (Format-TarDirectoryArg $helperSrcDir), '-cf', '-', 'README-DATA-ADMIN.txt', 'COPY-TO-ANOTHER-DRIVE.bat', 'copy-to-another-drive.sh') $helperTarArchive
            Assert-True ($createTarRc -eq 0 -and (Test-Path -LiteralPath $helperTarArchive)) "Invoke-ProcessToFile tar.exe -cf - failed (exit $createTarRc)."
            $roundtripFile = Join-Path $temporaryRoot 'stdin-roundtrip.tar'
            $rtRes = Invoke-FileToProcess $helperTarArchive (Join-Path $PSHOME 'powershell.exe') @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-Command',
                "`$s = [Console]::OpenStandardInput(); `$o = [IO.File]::Create('$roundtripFile'); try { `$s.CopyTo(`$o) } finally { `$o.Dispose() }"
            ) -CaptureStdout -SuppressStderr
            Assert-True ($rtRes.ExitCode -eq 0) "Invoke-FileToProcess binary stdin roundtrip exited $($rtRes.ExitCode): $($rtRes.StdErr)"
            $origSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $helperTarArchive).Hash.ToLowerInvariant()
            $rtSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $roundtripFile).Hash.ToLowerInvariant()
            Assert-True ($origSha -ceq $rtSha) "OscarUsbBinaryPipe corrupted binary stdin stream (orig=$origSha, roundtrip=$rtSha)."

            $filePipeRes = Invoke-FileToProcess $helperTarArchive $tarExePath @('-C', (Format-TarDirectoryArg $bareRoot), '-xf', '-') -CaptureStdout -SuppressStderr
            Assert-True ($filePipeRes.ExitCode -eq 0) "Invoke-FileToProcess tar.exe -C $bareRoot -xf - failed (exit $($filePipeRes.ExitCode)): $($filePipeRes.StdErr)"

            foreach ($pass in @(1, 2)) {
                $bareRc = Invoke-ProcessPipeline @($tarExePath, $tarExePath) @(
                    @('-C', (Format-TarDirectoryArg $helperSrcDir), '-cf', '-', 'README-DATA-ADMIN.txt', 'COPY-TO-ANOTHER-DRIVE.bat', 'copy-to-another-drive.sh'),
                    @('-C', (Format-TarDirectoryArg $bareRoot), '-xf', '-')
                )
                Assert-True ($bareRc -eq 0) "Windows tar.exe failed extracting explicit helper scripts onto bare drive root $bareRoot (pass $pass, exit $bareRc)."
            }
            Assert-True (([IO.File]::ReadAllText("${testDrive}:\README-DATA-ADMIN.txt")) -ceq "OSCAR USB README`n") 'README-DATA-ADMIN.txt missing or corrupted on bare drive root.'
            Assert-True (([IO.File]::ReadAllText("${testDrive}:\COPY-TO-ANOTHER-DRIVE.bat")) -ceq "@echo off`r`necho ok`r`n") 'COPY-TO-ANOTHER-DRIVE.bat missing or corrupted on bare drive root.'
            Assert-True (([IO.File]::ReadAllText("${testDrive}:\copy-to-another-drive.sh")) -ceq "#!/usr/bin/env bash`necho ok`n") 'copy-to-another-drive.sh missing or corrupted on bare drive root.'

            $nestedPackTar = Join-Path $temporaryRoot 'archive-2026-01-01.tar'
            & $tarExePath -C (Format-TarDirectoryArg $nestedSrcDir) -cf $nestedPackTar 'datasets/observations/date=2026-01-01'
            Assert-True ($LASTEXITCODE -eq 0) 'Failed creating nested archive pack tar fixture.'
            # Bare drive-root restore requires datasets\observations parent pre-created (as Invoke-Restore does)
            # because Windows bsdtar's recursive parent mkdir cannot walk back past a volume root.
            New-Item -ItemType Directory -Path (Join-Path $bareRoot 'datasets\observations') -Force | Out-Null
            & $tarExePath -C (Format-TarDirectoryArg $bareRoot) -xf $nestedPackTar
            Assert-True ($LASTEXITCODE -eq 0) "Windows tar.exe failed extracting nested archive pack onto bare drive root $bareRoot."
            Assert-True (([IO.File]::ReadAllText("${testDrive}:\datasets\observations\date=2026-01-01\profile=default\gen.parquet")) -ceq "parquet-bytes`n") 'Nested archive pack file missing on bare drive root.'
            $nestedSubTarget = Join-Path $temporaryRoot 'usb-nested-sub-target'
            New-Item -ItemType Directory -Path $nestedSubTarget -Force | Out-Null
            & $tarExePath -C (Format-TarDirectoryArg $nestedSubTarget) -xf $nestedPackTar
            Assert-True ($LASTEXITCODE -eq 0) 'Windows tar.exe failed extracting nested archive pack into subdirectory.'
            Assert-True (([IO.File]::ReadAllText((Join-Path $nestedSubTarget 'datasets\observations\date=2026-01-01\profile=default\gen.parquet'))) -ceq "parquet-bytes`n") 'Nested archive pack file missing in subdirectory.'
        } finally {
            $prevSubstEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { & $substExe "${testDrive}:" /D *> $null } finally { $ErrorActionPreference = $prevSubstEap }
        }
    }

    # Verify oscar-usb-backup.ps1 fails cleanly with ERROR: Missing value / Invalid integer instead of IndexOutOfRangeException
    & {
        $usbCliStage = Join-Path $temporaryRoot 'usb-cli-arg-hardening'
        New-Item -ItemType Directory -Path $usbCliStage -Force | Out-Null
        $stagedUsbScript = Join-Path $usbCliStage 'oscar-usb-backup.ps1'
        Copy-Item -LiteralPath $usbBackupPs1 -Destination $stagedUsbScript -Force
        $utf8NoBomCli = New-Object Text.UTF8Encoding($false)
        [IO.File]::WriteAllText((Join-Path $usbCliStage '.env'), "OSCAR_VERSION=4.0.4`nOSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555`n", $utf8NoBomCli)
        $usbCfgFixture = Join-Path $usbCliStage 'usb-backup.json'
        [IO.File]::WriteAllText($usbCfgFixture, '{"targetPath":"C:\\oscar-unused","mode":"continual","intervalMinutes":15,"driveLetter":"","diskNumber":-1}', $utf8NoBomCli)

        function Invoke-StagedUsbBackup([string[]]$ScriptArgs) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = Join-Path $PSHOME 'powershell.exe'
            $quotedArgs = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$stagedUsbScript`"") + @($ScriptArgs | ForEach-Object {
                if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
            })
            $psi.Arguments = ($quotedArgs -join ' ')
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.EnvironmentVariables['OSCAR_USB_BACKUP_ALLOW_NONADMIN'] = '1'
            $psi.EnvironmentVariables['OSCAR_USB_BACKUP_CONFIG'] = $usbCfgFixture
            $proc = [System.Diagnostics.Process]::Start($psi)
            try {
                $outTask = $proc.StandardOutput.ReadToEndAsync()
                $errText = $proc.StandardError.ReadToEnd()
                $proc.WaitForExit()
                $outText = $outTask.GetAwaiter().GetResult()
                return [pscustomobject]@{ ExitCode = $proc.ExitCode; StdOut = $outText; StdErr = $errText }
            } finally {
                $proc.Dispose()
            }
        }

        $argCases = @(
            @{ Args = @('prepare-drive', '-DriveLetter', 'D', '-Format', '-Confirm', 'FORMAT', '-Mode', 'continual', '-IntervalMinutes'); Expected = 'ERROR: Missing value for -IntervalMinutes' },
            @{ Args = @('prepare-drive', '-DriveLetter'); Expected = 'ERROR: Missing value for -DriveLetter' },
            @{ Args = @('prepare-drive', '-DriveLetter', 'D', '-IntervalMinutes', 'notanumber'); Expected = 'ERROR: Invalid integer value for -IntervalMinutes: notanumber' },
            @{ Args = @('mode', 'continual', '-IntervalMinutes'); Expected = 'ERROR: Missing value for -IntervalMinutes' },
            @{ Args = @('verify', '-From'); Expected = 'ERROR: Missing value for -From' },
            @{ Args = @('restore', '-BackupKey'); Expected = 'ERROR: Missing value for -BackupKey' },
            @{ Args = @('authorize-key-export', '-TtlSeconds'); Expected = 'ERROR: Missing value for -TtlSeconds' }
        )
        foreach ($c in $argCases) {
            $res = Invoke-StagedUsbBackup $c.Args
            Assert-True ($res.ExitCode -eq 1) "Expected exit 1 for oscar-usb-backup.ps1 $($c.Args -join ' '), got $($res.ExitCode)."
            Assert-True ($res.StdErr.Contains($c.Expected)) "Expected stderr '$($c.Expected)' for $($c.Args -join ' '), got: $($res.StdErr)"
            Assert-True (-not $res.StdErr.Contains('IndexOutOfRangeException')) "oscar-usb-backup.ps1 leaked raw IndexOutOfRangeException for $($c.Args -join ' ')."
        }
    }

    # Verify Windows refresh-tls parity: static/AST checks, real CLI fail-fast,
    # Get-ExistingTlsCertificateInfo parsing, CA-issued protection (9a-9i),
    # unparseable cert, rollback on failure, and running vs stopped gateway.
    Assert-True ($setupFunctions.ContainsKey('Get-ExistingTlsCertificateInfo')) 'oscar-setup.ps1 is missing Get-ExistingTlsCertificateInfo.'
    Assert-True ($setupFunctions.ContainsKey('Invoke-RefreshTls')) 'oscar-setup.ps1 is missing Invoke-RefreshTls.'
    Assert-True ($setupSource.Contains("'refresh-tls'") -and
        $setupSource.Contains('.\oscar.bat refresh-tls') -and
        $setupSource.Contains('-RotateKey') -and
        $setupSource.Contains('Invoke-RefreshTls')) `
        'oscar-setup.ps1 is missing refresh-tls parameter validation, -RotateKey, help, or dispatch.'
    $inspectTlsStart = $setupSource.IndexOf('function Get-ExistingTlsCertificateInfo', [StringComparison]::Ordinal)
    $inspectTlsEnd = $setupSource.IndexOf('function Set-EnvValue', $inspectTlsStart, [StringComparison]::Ordinal)
    Assert-True ($inspectTlsStart -ge 0 -and $inspectTlsEnd -gt $inspectTlsStart) 'Could not isolate Get-ExistingTlsCertificateInfo in oscar-setup.ps1.'
    $inspectTlsSource = $setupSource.Substring($inspectTlsStart, $inspectTlsEnd - $inspectTlsStart)
    foreach ($requiredInspectToken in @(
        'CERT_PARSE=missing',
        'CERT_PARSE=fail',
        'CERT_PARSE=ok',
        'ORIGIN=self-signed',
        'ORIGIN=ca-issued',
        'ORIGIN=unknown',
        'KEY_MATCH=yes',
        'MISSING_SANS=',
        'while [ "$#" -gt 0 ]',
        '-checkip',
        '-checkhost',
        ' does match certificate')) {
        Assert-True ($inspectTlsSource.Contains($requiredInspectToken)) "Get-ExistingTlsCertificateInfo is missing expected token: $requiredInspectToken"
    }

    $batBytes = [IO.File]::ReadAllBytes((Join-Path $repoRoot 'dist\release\oscar.bat'))
    $batText = [Text.Encoding]::ASCII.GetString($batBytes)
    Assert-True ($batText.Contains("echo   refresh-tls`r`n")) 'oscar.bat menu is missing refresh-tls.'
    Assert-True ($batText.Contains("echo   refresh-tls -RotateKey`r`n")) 'oscar.bat menu is missing refresh-tls -RotateKey.'
    Assert-True (-not $batText.Replace("`r`n", '').Contains("`n")) 'oscar.bat must preserve strict CRLF line endings.'
    Assert-True (-not $batText.Contains('%1 %2 %3 %4 %5 %6 %7 %8 %9')) 'oscar.bat must not truncate subcommand arguments past %9.'
    & {
        $batStage = Join-Path $temporaryRoot 'oscar-bat-dispatch'
        New-Item -ItemType Directory -Path $batStage -Force | Out-Null
        $stagedBat = Join-Path $batStage 'oscar.bat'
        Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\oscar.bat') -Destination $stagedBat -Force
        $batArgLog = Join-Path $batStage 'captured-args.txt'
        $utf8NoBomBat = New-Object Text.UTF8Encoding($false)
        $stubPs1Body = @'
$logPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'captured-args.txt'
$scriptName = Split-Path -Leaf $MyInvocation.MyCommand.Path
[IO.File]::WriteAllText($logPath, ("$scriptName|" + ($args.Count) + '|' + ($args -join '|')), (New-Object Text.UTF8Encoding($false)))
if ($args -contains '-FailExit') { exit 42 }
exit 0
'@
        foreach ($stubName in @('oscar-usb-backup.ps1', 'oscar-remote-access.ps1', 'oscar-sandbox.ps1', 'oscar-update.ps1', 'oscar-host-health.ps1')) {
            [IO.File]::WriteAllText((Join-Path $batStage $stubName), $stubPs1Body, $utf8NoBomBat)
        }
        function Invoke-StagedBat([string]$ArgLine) {
            if (Test-Path -LiteralPath $batArgLog) { Remove-Item -LiteralPath $batArgLog -Force }
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
            $psi.Arguments = "/d /c `"`"$stagedBat`" $ArgLine`""
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            try {
                $outTask = $proc.StandardOutput.ReadToEndAsync()
                $errText = $proc.StandardError.ReadToEnd()
                $proc.WaitForExit()
                $outText = $outTask.GetAwaiter().GetResult()
                $captured = if (Test-Path -LiteralPath $batArgLog) { [IO.File]::ReadAllText($batArgLog) } else { '' }
                return [pscustomobject]@{ ExitCode = $proc.ExitCode; Captured = $captured; StdOut = $outText; StdErr = $errText }
            } finally {
                $proc.Dispose()
            }
        }

        $batCases = @(
            @{ ArgLine = 'usb-backup prepare-drive -DriveLetter D -Format -Confirm FORMAT -Mode continual -IntervalMinutes 30'; Expected = 'oscar-usb-backup.ps1|10|prepare-drive|-DriveLetter|D|-Format|-Confirm|FORMAT|-Mode|continual|-IntervalMinutes|30'; ExitCode = 0 },
            @{ ArgLine = 'continual-backup'; Expected = 'oscar-usb-backup.ps1|0|'; ExitCode = 0 },
            @{ ArgLine = 'usb-backup'; Expected = 'oscar-usb-backup.ps1|0|'; ExitCode = 0 },
            @{ ArgLine = 'remote-access'; Expected = 'oscar-remote-access.ps1|0|'; ExitCode = 0 },
            @{ ArgLine = 'remote-access a1 a2 a3 a4 a5 a6 a7 a8 a9 a10 "arg eleven"'; Expected = 'oscar-remote-access.ps1|11|a1|a2|a3|a4|a5|a6|a7|a8|a9|a10|arg eleven'; ExitCode = 0 },
            @{ ArgLine = 'sandbox'; Expected = 'oscar-sandbox.ps1|0|'; ExitCode = 0 },
            @{ ArgLine = 'training-sandbox s1 s2 s3 s4 s5 s6 s7 s8 s9 s10'; Expected = 'oscar-sandbox.ps1|10|s1|s2|s3|s4|s5|s6|s7|s8|s9|s10'; ExitCode = 0 },
            @{ ArgLine = 'update'; Expected = 'oscar-update.ps1|0|'; ExitCode = 0 },
            @{ ArgLine = 'self-update u1 u2 u3 u4 u5 u6 u7 u8 u9 u10'; Expected = 'oscar-update.ps1|10|u1|u2|u3|u4|u5|u6|u7|u8|u9|u10'; ExitCode = 0 },
            @{ ArgLine = 'host-health'; Expected = 'oscar-host-health.ps1|0|'; ExitCode = 0 },
            @{ ArgLine = 'host-health status -Json'; Expected = 'oscar-host-health.ps1|2|status|-Json'; ExitCode = 0 },
            @{ ArgLine = 'host-health h1 h2 h3 h4 h5 h6 h7 h8 h9 h10'; Expected = 'oscar-host-health.ps1|10|h1|h2|h3|h4|h5|h6|h7|h8|h9|h10'; ExitCode = 0 },
            @{ ArgLine = 'host-health status -FailExit'; Expected = 'oscar-host-health.ps1|2|status|-FailExit'; ExitCode = 42 },
            @{ ArgLine = 'usb-backup status -FailExit'; Expected = 'oscar-usb-backup.ps1|2|status|-FailExit'; ExitCode = 42 }
        )
        foreach ($bc in $batCases) {
            $res = Invoke-StagedBat $bc.ArgLine
            Assert-True ($res.ExitCode -eq $bc.ExitCode) "oscar.bat '$($bc.ArgLine)' returned exit $($res.ExitCode), expected $($bc.ExitCode) (stderr=$($res.StdErr))."
            Assert-True ($res.Captured -ceq $bc.Expected) "oscar.bat '$($bc.ArgLine)' forwarded '$($res.Captured)', expected '$($bc.Expected)'."
        }
    }
    $deploymentDoc = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\DEPLOYMENT.md'))
    Assert-True ($deploymentDoc.Contains('| Refresh self-signed TLS SANs after IP change | `.\oscar.bat refresh-tls` |')) `
        'DEPLOYMENT.md is missing Windows refresh-tls table parity.'

    $refreshFailFastProcess = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $setupScript, '-Command', 'refresh-tls', '-CertificatePath', 'C:\nonexistent\server.crt') -Wait -PassThru -WindowStyle Hidden
    Assert-True ($refreshFailFastProcess.ExitCode -ne 0) 'oscar-setup.ps1 refresh-tls accepted -CertificatePath without -TlsMode import.'

    $refreshRotateImportProcess = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $setupScript, '-Command', 'refresh-tls', '-TlsMode', 'import', '-RotateKey') -Wait -PassThru -WindowStyle Hidden
    Assert-True ($refreshRotateImportProcess.ExitCode -ne 0) 'oscar-setup.ps1 refresh-tls accepted -RotateKey with -TlsMode import.'

    & {
        . $setupScript -Command help | Out-Null

        $refreshRoot = Join-Path $temporaryRoot 'refresh-tls-fixture'
        $refreshTlsDir = Join-Path $refreshRoot 'tls'
        $refreshSecretsDir = Join-Path $refreshRoot 'secrets'
        $refreshImportDir = Join-Path $refreshRoot 'import-certs'
        New-Item -ItemType Directory -Path $refreshTlsDir, $refreshSecretsDir, $refreshImportDir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $refreshRoot '.env.example'), "OSCAR_VERSION=4.0.3`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $refreshSecretsDir 'oscar-admin-password.txt'), "admin-pw-123456`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $refreshSecretsDir 'oscar-db-password.txt'), "db-pw-123456`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $refreshSecretsDir 'postgres-bootstrap-password.txt'), "pg-pw-123456`n", $Utf8NoBom)
        $importCrtFile = Join-Path $refreshImportDir 'import-ca.crt'
        $importKeyFile = Join-Path $refreshImportDir 'import-ca.key'
        [IO.File]::WriteAllText($importCrtFile, "IMPORTED-CA-CERT-V2`n", $Utf8NoBom)
        [IO.File]::WriteAllText($importKeyFile, "IMPORTED-CA-KEY-V2`n", $Utf8NoBom)

        $ScriptRoot = $refreshRoot
        $NonInteractive = $true
        $NoAutoNetworkSans = $true
        $TlsSan = @()

        $script:MockInspectLines = @()
        $script:MockInspectCalls = 0
        $script:LastInspectArgs = @()
        $script:MockAclCalls = New-Object System.Collections.Generic.List[string]
        $script:MockHostsCalls = New-Object System.Collections.Generic.List[string]
        $script:MockComposeCalls = New-Object System.Collections.Generic.List[string]
        $script:MockGatewayRunning = $false
        $script:MockFailKeyPairCheck = $false
        $script:RefreshMessages = New-Object System.Collections.Generic.List[string]
        $script:RefreshWarnings = New-Object System.Collections.Generic.List[string]

        function Reset-RefreshFixture([string]$CrtBody, [string]$KeyBody, [string]$EnvHostname = 'oscar-site.local', [string]$EnvPort = '8443') {
            $envContent = @(
                'OSCAR_VERSION=4.0.3',
                'OSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555',
                "OSCAR_HOSTNAME=$EnvHostname",
                "OSCAR_HTTPS_PORT=$EnvPort",
                'OSCAR_TIMEZONE=UTC',
                'OSCAR_ARCHIVE_DIR=C:\oscar-storage\archive',
                'OSCAR_BACKUP_MODE=disabled',
                'OSCAR_SECRETS_DIR=./secrets',
                'OSCAR_TLS_DIR=./tls'
            ) -join "`n"
            [IO.File]::WriteAllText((Join-Path $refreshRoot '.env'), "$envContent`n", $Utf8NoBom)
            $crtPath = Join-Path $refreshTlsDir 'server.crt'
            $keyPath = Join-Path $refreshTlsDir 'server.key'
            if (Test-Path -LiteralPath $crtPath) { Remove-Item -LiteralPath $crtPath -Force }
            if (Test-Path -LiteralPath $keyPath) { Remove-Item -LiteralPath $keyPath -Force }
            [IO.File]::WriteAllText($crtPath, $CrtBody, $Utf8NoBom)
            [IO.File]::WriteAllText($keyPath, $KeyBody, $Utf8NoBom)
            (Get-Item -LiteralPath $crtPath).IsReadOnly = $true
            (Get-Item -LiteralPath $keyPath).IsReadOnly = $true
            Set-Variable -Name RotateKey -Value $false -Scope 1
            $script:MockInspectCalls = 0
            $script:LastInspectArgs = @()
            $script:MockAclCalls.Clear()
            $script:MockHostsCalls.Clear()
            $script:MockComposeCalls.Clear()
            $script:MockGatewayRunning = $false
            $script:MockFailKeyPairCheck = $false
            $script:RefreshMessages.Clear()
            $script:RefreshWarnings.Clear()
        }

        function Assert-Administrator {}
        function Assert-Docker {}
        function Enable-SetupDockerFileAccess { [void]$script:MockAclCalls.Add('enable') }
        function Protect-DeploymentFiles { [void]$script:MockAclCalls.Add('protect') }
        function Add-LocalHostsMapping([string]$Name) { [void]$script:MockHostsCalls.Add($Name) }
        function Write-Host {
            param([Parameter(Position = 0)]$Object, [ConsoleColor]$ForegroundColor)
            [void]$script:RefreshMessages.Add([string]$Object)
        }
        function Write-Warning([string]$Message) { [void]$script:RefreshWarnings.Add($Message) }
        function Get-ComposeOutput([string[]]$Arguments) {
            if ($script:MockGatewayRunning) {
                return @('NAME                SERVICE             STATUS', 'oscar-gateway-1     gateway             Up 2 minutes (healthy)')
            }
            return @('NAME                SERVICE             STATUS')
        }
        function Invoke-Compose([string[]]$Arguments) {
            [void]$script:MockComposeCalls.Add([string]::Join(' ', $Arguments))
        }
        function Get-DockerShellInputOutput([string]$InputText, [string[]]$Arguments) {
            if ($InputText.Contains('CERT_PARSE=')) {
                $script:MockInspectCalls++
                $script:LastInspectArgs = @($Arguments)
                return @($script:MockInspectLines)
            }
            if ($InputText.Contains('cmp -s /tmp/cert.pub /tmp/key.pub')) {
                if ($script:MockFailKeyPairCheck) { throw 'Injected TLS key-pair mismatch failure.' }
                return @()
            }
            if ($InputText.Contains('basicConstraints=critical,CA:FALSE')) {
                $dashIdx = [Array]::IndexOf($Arguments, '--')
                $cnVal = if ($dashIdx -ge 0 -and ($dashIdx + 1) -lt $Arguments.Length) { $Arguments[$dashIdx + 1] } else { 'unknown' }
                $rotateVal = if ($dashIdx -ge 0 -and ($dashIdx + 3) -lt $Arguments.Length) { $Arguments[$dashIdx + 3] } else { 'false' }
                [IO.File]::WriteAllText((Join-Path $refreshTlsDir 'server.crt'), "GENERATED-SELF-SIGNED:/CN=$cnVal`n", $Utf8NoBom)
                $keyTarget = Join-Path $refreshTlsDir 'server.key'
                if (($rotateVal -ceq 'true') -or (-not (Test-Path -LiteralPath $keyTarget -PathType Leaf))) {
                    [IO.File]::WriteAllText($keyTarget, "GENERATED-SELF-KEY:/CN=$cnVal`n", $Utf8NoBom)
                }
                if (-not (Test-Path -LiteralPath (Join-Path $refreshTlsDir 'local-ca.crt'))) {
                    [IO.File]::WriteAllText((Join-Path $refreshTlsDir 'local-ca.crt'), "GENERATED-LOCAL-CA:/CN=$cnVal`n", $Utf8NoBom)
                    [IO.File]::WriteAllText((Join-Path $refreshTlsDir 'local-ca.key'), "GENERATED-LOCAL-CA-KEY:/CN=$cnVal`n", $Utf8NoBom)
                }
                return @()
            }
            throw "Unexpected Get-DockerShellInputOutput in refresh-tls test: $InputText"
        }
        function Invoke-External([string]$Program, [string[]]$Arguments) {
            if ($Program -ceq 'docker' -and ($Arguments -contains 'req') -and ($Arguments -contains '-x509')) {
                $subjIdx = [Array]::IndexOf($Arguments, '-subj')
                $subjVal = if ($subjIdx -ge 0) { $Arguments[$subjIdx + 1] } else { '/CN=unknown' }
                [IO.File]::WriteAllText((Join-Path $refreshTlsDir 'server.crt'), "GENERATED-SELF-SIGNED:$subjVal`n", $Utf8NoBom)
                [IO.File]::WriteAllText((Join-Path $refreshTlsDir 'server.key'), "GENERATED-SELF-KEY:$subjVal`n", $Utf8NoBom)
                return
            }
            if ($Program -ceq 'docker' -and ($Arguments -contains 'chmod') -and ($Arguments -contains '0444')) {
                (Get-Item -LiteralPath (Join-Path $refreshTlsDir 'server.crt')).IsReadOnly = $true
                (Get-Item -LiteralPath (Join-Path $refreshTlsDir 'server.key')).IsReadOnly = $true
                return
            }
            throw "Unexpected Invoke-External in refresh-tls test: $Program $($Arguments -join ' ')"
        }
        function Get-DockerOutput([string[]]$Arguments) {
            if ($Arguments -contains '-fingerprint') { return 'sha256 Fingerprint=AA:BB:CC:DD' }
            if ($Arguments -contains '-checkip') {
                $idx = [Array]::IndexOf($Arguments, '-checkip')
                return "IP $($Arguments[$idx + 1]) does match certificate"
            }
            if ($Arguments -contains '-checkhost') {
                $idx = [Array]::IndexOf($Arguments, '-checkhost')
                return "Hostname $($Arguments[$idx + 1]) does match certificate"
            }
            throw "Unexpected Get-DockerOutput in refresh-tls test: $($Arguments -join ' ')"
        }

        # Unit test: Get-ExistingTlsCertificateInfo parses RFC 2253 DNs (with embedded '='), SANs, missing, and fail
        $script:MockInspectLines = @(
            'CERT_PARSE=ok',
            'SUBJECT=CN=oscar-site.local,O=ORNL',
            'ISSUER=CN=Test Site CA,O=ORNL',
            'NOT_AFTER=Dec 31 23:59:59 2030 GMT',
            'ORIGIN=ca-issued',
            'EXPIRED=no',
            'KEY_MATCH=yes',
            'MISSING_SANS=other-host.local,10.0.0.5'
        )
        $parsedInfo = Get-ExistingTlsCertificateInfo $refreshTlsDir 'oscar:4.0.3' @('oscar-site.local', 'other-host.local', '10.0.0.5')
        Assert-True ($parsedInfo.ParseOk -and $parsedInfo.Origin -ceq 'ca-issued' -and -not $parsedInfo.Expired -and $parsedInfo.KeyMatch -and
            $parsedInfo.Subject -ceq 'CN=oscar-site.local,O=ORNL' -and $parsedInfo.Issuer -ceq 'CN=Test Site CA,O=ORNL' -and
            $parsedInfo.NotAfter -ceq 'Dec 31 23:59:59 2030 GMT' -and
            (($parsedInfo.MissingSans -join ',') -ceq 'other-host.local,10.0.0.5')) `
            'Get-ExistingTlsCertificateInfo did not parse certificate metadata accurately.'
        Assert-True ((($script:LastInspectArgs -join '|').Contains('-seu|--|oscar-site.local|other-host.local|10.0.0.5'))) `
            'Get-ExistingTlsCertificateInfo did not pass requested SANs after sh -seu --.'

        # 9a. -CertificatePath/-PrivateKeyPath without -TlsMode import fails fast without touching .env or tls/
        Reset-RefreshFixture "CA-CERT-9A`n" "CA-KEY-9A`n"
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'other-host.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $CertificatePath = $importCrtFile; $PrivateKeyPath = $importKeyFile; $SkipHostsEntry = $true
        $rejected9a = $false
        try { Invoke-RefreshTls } catch { $rejected9a = $_.Exception.Message.Contains('-TlsMode import') }
        Assert-True ($rejected9a -and $script:MockInspectCalls -eq 0 -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "CA-CERT-9A`n")) `
            '9a: -CertificatePath without -TlsMode import did not fail fast cleanly.'

        # 9a-rotate. -RotateKey with -TlsMode import fails fast without touching .env or tls/
        Reset-RefreshFixture "CA-CERT-9A-ROT`n" "CA-KEY-9A-ROT`n"
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'other-host.local'; $TlsMode = 'import'; $TlsModeExplicit = $true; $RotateKey = $true
        $CertificatePath = $importCrtFile; $PrivateKeyPath = $importKeyFile; $SkipHostsEntry = $true
        $rejected9aRotate = $false
        try { Invoke-RefreshTls } catch { $rejected9aRotate = $_.Exception.Message.Contains('-RotateKey') }
        Assert-True ($rejected9aRotate -and $script:MockInspectCalls -eq 0 -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "CA-CERT-9A-ROT`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.key')) -ceq "CA-KEY-9A-ROT`n")) `
            '9a-rotate: -RotateKey with -TlsMode import did not fail fast cleanly.'

        # 9b. Valid CA-issued cert preserved untouched, 1 inspect call, warns on uncovered SAN, never mutates .env or calls compose
        Reset-RefreshFixture "CA-CERT-9B`n" "CA-KEY-9B`n"
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'other-host.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $CertificatePath = ''; $PrivateKeyPath = ''; $SkipHostsEntry = $false
        $script:MockGatewayRunning = $true
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=oscar-site.local', 'ISSUER=CN=Test Site CA,O=ORNL',
            'NOT_AFTER=Dec 31 23:59:59 2030 GMT', 'ORIGIN=ca-issued', 'EXPIRED=no', 'KEY_MATCH=yes',
            'MISSING_SANS=other-host.local'
        )
        Invoke-RefreshTls
        $msg9b = $script:RefreshMessages -join "`n"
        $warn9b = $script:RefreshWarnings -join "`n"
        Assert-True ($script:MockInspectCalls -eq 1 -and
            $script:MockAclCalls.Count -eq 0 -and $script:MockComposeCalls.Count -eq 0 -and $script:MockHostsCalls.Count -eq 0 -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "CA-CERT-9B`n") -and
            $msg9b.Contains('preserving it untouched') -and
            $msg9b.Contains('.\oscar.bat refresh-tls -Hostname other-host.local -TlsMode import') -and
            $msg9b.Contains('-TlsMode self-signed') -and
            $warn9b.Contains('other-host.local')) `
            '9b: Valid CA-issued cert was not preserved cleanly with SAN warning and Windows renewal instructions.'

        # 9c. RFC 5280 empty-Subject SAN-only CA-issued cert detected as ca-issued and preserved untouched
        Reset-RefreshFixture "EMPTY-SUBJ-CA-9C`n" "EMPTY-SUBJ-KEY-9C`n"
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'another.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $CertificatePath = ''; $PrivateKeyPath = ''; $SkipHostsEntry = $true
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=', 'ISSUER=CN=Test Site CA,O=ORNL',
            'NOT_AFTER=Dec 31 23:59:59 2030 GMT', 'ORIGIN=ca-issued', 'EXPIRED=no', 'KEY_MATCH=yes', 'MISSING_SANS=another.local'
        )
        Invoke-RefreshTls
        Assert-True (([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "EMPTY-SUBJ-CA-9C`n") -and
            ($script:RefreshMessages -join "`n").Contains('CA-issued')) `
            '9c: Empty-Subject RFC 5280 SAN-only CA-issued cert was not preserved.'

        # 9d. Expired CA-issued cert fails closed without mutating .env or tls/
        Reset-RefreshFixture "EXPIRED-CA-9D`n" "EXPIRED-KEY-9D`n"
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'another.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=oscar-site.local', 'ISSUER=CN=Test Site CA,O=ORNL',
            'NOT_AFTER=Jan  1 00:00:00 2021 GMT', 'ORIGIN=ca-issued', 'EXPIRED=yes', 'KEY_MATCH=yes', 'MISSING_SANS='
        )
        $err9d = ''
        try { Invoke-RefreshTls } catch { $err9d = $_.Exception.Message }
        Assert-True ($err9d.Contains('expired') -and $err9d.Contains('Jan  1 00:00:00 2021 GMT') -and
            $script:MockAclCalls.Count -eq 0 -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "EXPIRED-CA-9D`n")) `
            "9d: Expired CA-issued cert did not fail closed without mutations: $err9d"

        # 9e. Valid CA-issued cert with mismatched key (and combined expired+mismatched) fails closed without mutating .env or tls/
        Reset-RefreshFixture "MISMATCH-CA-9E`n" "WRONG-KEY-9E`n"
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'another.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $CertificatePath = ''; $PrivateKeyPath = ''; $SkipHostsEntry = $true
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=oscar-site.local', 'ISSUER=CN=Test Site CA,O=ORNL',
            'NOT_AFTER=Dec 31 23:59:59 2030 GMT', 'ORIGIN=ca-issued', 'EXPIRED=no', 'KEY_MATCH=no', 'MISSING_SANS='
        )
        $err9e = ''
        try { Invoke-RefreshTls } catch { $err9e = $_.Exception.Message }
        Assert-True ($err9e.Contains('public key does not match') -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "MISMATCH-CA-9E`n")) `
            "9e: Mismatched CA key did not fail closed without mutations: $err9e"

        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=oscar-site.local', 'ISSUER=CN=Test Site CA,O=ORNL',
            'NOT_AFTER=Jan  1 00:00:00 2021 GMT', 'ORIGIN=ca-issued', 'EXPIRED=yes', 'KEY_MATCH=no', 'MISSING_SANS='
        )
        $err9eBoth = ''
        try { Invoke-RefreshTls } catch { $err9eBoth = $_.Exception.Message }
        Assert-True ($err9eBoth.Contains('expired') -and $err9eBoth.Contains('public key does not match') -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore)) `
            "9e: Combined expired+mismatched CA cert did not name both problems: $err9eBoth"

        # Unparseable cert fails closed without mutating .env or tls/
        Reset-RefreshFixture "CORRUPT-CERT`n" "CORRUPT-KEY`n"
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'another.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $CertificatePath = ''; $PrivateKeyPath = ''; $SkipHostsEntry = $true
        $script:MockInspectLines = @('CERT_PARSE=fail')
        $errUnparseable = ''
        try { Invoke-RefreshTls } catch { $errUnparseable = $_.Exception.Message }
        Assert-True ($errUnparseable.Contains('could not be parsed') -and
            $script:MockAclCalls.Count -eq 0 -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "CORRUPT-CERT`n")) `
            "Unparseable cert did not fail closed without mutations: $errUnparseable"

        # 9f. Explicit -TlsMode import replaces ReadOnly CA cert/key, updates .env, uses OSCAR_HTTPS_PORT=8443
        Reset-RefreshFixture "OLD-CA-9F`n" "OLD-KEY-9F`n" 'oscar-site.local' '8443'
        $Hostname = 'new-import.local'; $TlsMode = 'import'; $TlsModeExplicit = $true
        $CertificatePath = $importCrtFile; $PrivateKeyPath = $importKeyFile; $SkipHostsEntry = $true
        $script:MockGatewayRunning = $false
        Invoke-RefreshTls
        Assert-True (([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "IMPORTED-CA-CERT-V2`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.key')) -ceq "IMPORTED-CA-KEY-V2`n") -and
            ((Get-ConfiguredEnvValue 'OSCAR_HOSTNAME') -ceq 'new-import.local') -and
            ($script:MockAclCalls -join '|') -ceq 'enable|protect' -and
            $script:MockComposeCalls.Count -eq 0 -and
            ($script:RefreshMessages -join "`n").Contains('https://new-import.local:8443/')) `
            '9f: Explicit -TlsMode import did not replace ReadOnly CA cert, update .env, and respect OSCAR_HTTPS_PORT.'

        # 9g. Explicit -TlsMode self-signed replaces CA cert with self-signed cert and updates .env
        Reset-RefreshFixture "OLD-CA-9G`n" "OLD-KEY-9G`n"
        $Hostname = 'reverted-self.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $true
        $CertificatePath = ''; $PrivateKeyPath = ''; $SkipHostsEntry = $true
        Invoke-RefreshTls
        Assert-True (([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "GENERATED-SELF-SIGNED:/CN=reverted-self.local`n") -and
            ((Get-ConfiguredEnvValue 'OSCAR_HOSTNAME') -ceq 'reverted-self.local')) `
            '9g: Explicit -TlsMode self-signed did not replace CA cert and update .env.'

        # 9h + running gateway: Existing self-signed cert refreshes without -TlsMode, preserves server.key + local-ca.crt, falls back to OSCAR_HOSTNAME, adds hosts entry, recreates running gateway
        Reset-RefreshFixture "OLD-SELF-9H`n" "OLD-SELF-KEY-9H`n" 'persisted-host.local' '443'
        $caBefore9h = [IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.crt'))
        $Hostname = ''; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $CertificatePath = ''; $PrivateKeyPath = ''; $SkipHostsEntry = $false
        $script:MockGatewayRunning = $true
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=persisted-host.local', 'ISSUER=CN=persisted-host.local',
            'NOT_AFTER=Dec 31 23:59:59 2030 GMT', 'ORIGIN=self-signed', 'EXPIRED=no', 'KEY_MATCH=yes', 'MISSING_SANS='
        )
        Invoke-RefreshTls
        Assert-True (([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "GENERATED-SELF-SIGNED:/CN=persisted-host.local`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.key')) -ceq "OLD-SELF-KEY-9H`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.crt')) -ceq $caBefore9h) -and
            ((Get-ConfiguredEnvValue 'OSCAR_HOSTNAME') -ceq 'persisted-host.local') -and
            ($script:MockHostsCalls -join '|') -ceq 'persisted-host.local' -and
            $script:MockComposeCalls.Count -eq 1 -and
            $script:MockComposeCalls[0] -ceq 'up --detach --force-recreate --no-deps --no-build --pull never --wait gateway') `
            '9h: Existing self-signed refresh did not preserve server.key/local-ca.crt, fall back to OSCAR_HOSTNAME, update hosts, and force-recreate running gateway.'

        # 9h-rotate: -RotateKey rotates server.key while still reusing valid local-ca.crt
        Reset-RefreshFixture "OLD-SELF-9H-ROT`n" "OLD-SELF-KEY-9H-ROT`n" 'persisted-host.local' '443'
        $caBeforeRotate = [IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.crt'))
        $Hostname = 'rotated-host.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false; $RotateKey = $true
        $CertificatePath = ''; $PrivateKeyPath = ''; $SkipHostsEntry = $true
        $script:MockGatewayRunning = $false
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=persisted-host.local', 'ISSUER=CN=OSCAR Local Root CA (persisted-host.local)',
            'NOT_AFTER=Dec 31 23:59:59 2030 GMT', 'ORIGIN=self-signed', 'EXPIRED=no', 'KEY_MATCH=yes', 'MISSING_SANS='
        )
        Invoke-RefreshTls
        Assert-True (([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "GENERATED-SELF-SIGNED:/CN=rotated-host.local`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.key')) -ceq "GENERATED-SELF-KEY:/CN=rotated-host.local`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.crt')) -ceq $caBeforeRotate) -and
            ((Get-ConfiguredEnvValue 'OSCAR_HOSTNAME') -ceq 'rotated-host.local')) `
            '9h-rotate: -RotateKey did not rotate server.key while reusing local-ca.crt and updating .env.'

        # Stopped gateway: self-signed refresh does NOT invoke compose up when gateway is stopped
        Reset-RefreshFixture "OLD-SELF-STOPPED`n" "OLD-SELF-KEY-STOPPED`n" 'stopped-host.local' '443'
        $Hostname = 'stopped-host.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $SkipHostsEntry = $true; $script:MockGatewayRunning = $false
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=stopped-host.local', 'ISSUER=CN=stopped-host.local',
            'NOT_AFTER=Dec 31 23:59:59 2030 GMT', 'ORIGIN=self-signed', 'EXPIRED=no', 'KEY_MATCH=yes', 'MISSING_SANS='
        )
        Invoke-RefreshTls
        Assert-True ($script:MockComposeCalls.Count -eq 0 -and $script:MockHostsCalls.Count -eq 0) `
            'Stopped-gateway refresh-tls unexpectedly called compose or Add-LocalHostsMapping.'

        # Rollback on failure: failure after partial ReadOnly 0444 writes restores exact previous cert/key/local-ca, protects files, and leaves .env untouched
        Reset-RefreshFixture "ORIGINAL-CERT-ROLLBACK`n" "ORIGINAL-KEY-ROLLBACK`n" 'before-fail.local' '443'
        $caBeforeRollback = [IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.crt'))
        $caKeyBeforeRollback = [IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.key'))
        $envBefore = [IO.File]::ReadAllText((Join-Path $refreshRoot '.env'))
        $Hostname = 'after-fail.local'; $TlsMode = 'self-signed'; $TlsModeExplicit = $true
        $SkipHostsEntry = $true; $script:MockFailKeyPairCheck = $true
        $rollbackErr = ''
        try { Invoke-RefreshTls } catch { $rollbackErr = $_.Exception.Message }
        Assert-True ($rollbackErr.Contains('restored previous certificate/key') -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "ORIGINAL-CERT-ROLLBACK`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.key')) -ceq "ORIGINAL-KEY-ROLLBACK`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.crt')) -ceq $caBeforeRollback) -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'local-ca.key')) -ceq $caKeyBeforeRollback) -and
            ([IO.File]::ReadAllText((Join-Path $refreshRoot '.env')) -ceq $envBefore) -and
            ($script:MockAclCalls -join '|') -ceq 'enable|protect' -and
            $script:MockComposeCalls.Count -eq 0) `
            "Rollback on refresh-tls failure did not restore ReadOnly cert/key/local-ca and preserve .env: $rollbackErr"

        # 9i. Initialize-Tls refuses to silently replace expired CA-issued cert, but regenerates expired self-signed cert while preserving server.key
        Reset-RefreshFixture "EXPIRED-CA-INIT-9I`n" "EXPIRED-CA-KEY-9I`n"
        $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=oscar-site.local', 'ISSUER=CN=Test Site CA,O=ORNL',
            'NOT_AFTER=Jan  1 00:00:00 2021 GMT', 'ORIGIN=ca-issued', 'EXPIRED=yes', 'KEY_MATCH=yes', 'MISSING_SANS='
        )
        $initCaRejected = $false
        try { Initialize-Tls 'oscar-site.local' @('oscar-site.local') } catch { $initCaRejected = $_.Exception.Message.Contains('Refusing to replace it silently') }
        Assert-True ($initCaRejected -and ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "EXPIRED-CA-INIT-9I`n")) `
            '9i: Initialize-Tls silently replaced an expired CA-issued certificate.'

        Reset-RefreshFixture "EXPIRED-SELF-INIT-9I`n" "EXPIRED-SELF-KEY-9I`n"
        $TlsMode = 'self-signed'; $TlsModeExplicit = $false
        $script:MockInspectLines = @(
            'CERT_PARSE=ok', 'SUBJECT=CN=oscar-site.local', 'ISSUER=CN=oscar-site.local',
            'NOT_AFTER=Jan  1 00:00:00 2021 GMT', 'ORIGIN=self-signed', 'EXPIRED=yes', 'KEY_MATCH=yes', 'MISSING_SANS='
        )
        Initialize-Tls 'oscar-site.local' @('oscar-site.local')
        Assert-True (([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.crt')) -ceq "GENERATED-SELF-SIGNED:/CN=oscar-site.local`n") -and
            ([IO.File]::ReadAllText((Join-Path $refreshTlsDir 'server.key')) -ceq "EXPIRED-SELF-KEY-9I`n")) `
            '9i: Initialize-Tls did not regenerate an expired self-signed certificate while preserving server.key.'
    }

    # Verify OSCAR v4.1.0 Read-Only Host Health Telemetry Agent (Windows PowerShell 5.1)
    & {
        $hhSourceText = [IO.File]::ReadAllText($hostHealthScript)
        $forbiddenSock = 'docker' + '.sock'
        Assert-True (-not $hhSourceText.Contains($forbiddenSock)) 'oscar-host-health.ps1 must never reference container daemon sockets.'
        Assert-True (-not $hhSourceText.Contains('cmd.exe /c')) 'oscar-host-health.ps1 must never invoke cmd.exe /c.'

        $hhStage = Join-Path $temporaryRoot 'host-health-stage'
        $hhUsbRoot = Join-Path $temporaryRoot 'host-health-usb'
        $hhSnapDir = Join-Path $hhUsbRoot 'OSCAR-Backup\snapshots\snap-20261203T013000Z'
        New-Item -ItemType Directory -Path $hhStage, $hhSnapDir -Force | Out-Null
        $stagedHh = Join-Path $hhStage 'oscar-host-health.ps1'
        Copy-Item -LiteralPath $hostHealthScript -Destination $stagedHh -Force

        $utf8NoBomHh = New-Object Text.UTF8Encoding($false)
        $hhUsbCfg = Join-Path $temporaryRoot 'usb-backup-hh.json'
        $recentIso = [DateTimeOffset]::UtcNow.AddMinutes(-30).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
        [IO.File]::WriteAllText((Join-Path $hhUsbRoot 'OSCAR-Backup\LATEST'), "snapshot_id=snap-20261203T013000Z`n", $utf8NoBomHh)
        [IO.File]::WriteAllText((Join-Path $hhSnapDir 'epoch.json'), "{`"snapshotId`":`"snap-20261203T013000Z`",`"createdAt`":`"$recentIso`"}`n", $utf8NoBomHh)
        [IO.File]::WriteAllText((Join-Path $hhUsbRoot 'OSCAR-Backup\last-verify.json'), "{`"schemaVersion`":1,`"verifiedAt`":`"$recentIso`",`"snapshotId`":`"snap-20261203T013000Z`",`"passed`":true,`"mode`":`"sync`",`"message`":`"Verified OK`"}`n", $utf8NoBomHh)
        $usbCfgJson = ([ordered]@{ mode = 'continual'; targetPath = $hhUsbRoot; diskNumber = -1 } | ConvertTo-Json -Compress)
        [IO.File]::WriteAllText($hhUsbCfg, $usbCfgJson, $utf8NoBomHh)

        $prevAllow = $env:OSCAR_HOST_HEALTH_ALLOW_NONROOT
        $prevSkip = $env:OSCAR_HOST_HEALTH_SKIP_TASK
        $prevUsb = $env:OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG
        $prevDisk = $env:OSCAR_HOST_HEALTH_DISK_PATH
        try {
            $env:OSCAR_HOST_HEALTH_ALLOW_NONROOT = '1'
            $env:OSCAR_HOST_HEALTH_SKIP_TASK = '1'
            $env:OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG = $hhUsbCfg
            $env:OSCAR_HOST_HEALTH_DISK_PATH = $hhStage

            $snapProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', $stagedHh, 'snapshot', '-Quiet') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($snapProc.ExitCode -eq 0) "oscar-host-health.ps1 snapshot failed with exit code $($snapProc.ExitCode)."

            $hhStatusFile = Join-Path $hhStage 'host-health\status.json'
            Assert-True (Test-Path -LiteralPath $hhStatusFile -PathType Leaf) 'oscar-host-health.ps1 snapshot did not create host-health\status.json.'
            $leftoverTmps = @(Get-ChildItem -LiteralPath (Join-Path $hhStage 'host-health') -Force -Filter '.status.json.tmp.*' -ErrorAction SilentlyContinue)
            Assert-True ($leftoverTmps.Count -eq 0) 'oscar-host-health.ps1 left temporary files behind after atomic publish.'

            $parsedHh = ([IO.File]::ReadAllText($hhStatusFile, $utf8NoBomHh)) | ConvertFrom-Json
            $expectedHhKeys = @(
                'schemaVersion', 'updatedAt', 'osFamily', 'ssdModel',
                'nvmeWearPctUsed', 'nvmeAvailableSparePct', 'nvmeMediaErrors',
                'nvmeUnsafeShutdowns', 'nvmeTempCMax', 'nvmeProjectedEnduranceYrs',
                'usbBackupWearPctUsed', 'hoursSinceVerifiedBackup', 'backupEnabled',
                'diskUsedPct', 'diskUsedBytes', 'diskTotalBytes',
                'cpuTempCMax', 'cpuThermalThrottleCount',
                'nicLinkSpeedMbps', 'nicRxTxErrors', 'nicRxDropped', 'nicCarrierChanges',
                'ntpOffsetMs', 'ntpSynced',
                'inodeUsedPct', 'inodeUsedCount', 'inodeTotalCount', 'maxFlatDirEntries',
                'backupLastVerifiedAt', 'backupVerifyPassed', 'backupVerifyMessage',
                'containerRuntime', 'wslVhdxBytes', 'wslVhdxSparse',
                'wslVhdxExt4UsedBytes', 'wslVhdxSlackBytes',
                'wslGuestRebootRequired', 'wslGuestPendingSecurityUpdates', 'wslGuestLastPatchedAt',
                'dockerBackendRssBytes', 'vmmemWslBytes', 'hostWatchdogActive',
                'hostOsPrettyName', 'hostArchitecture', 'hostCpuModel', 'hostCpuCores',
                'hostMemoryTotalBytes', 'hostShmBytes', 'usbBackupMode', 'usbBackupTargetLabel'
            )
            $actualHhKeys = @($parsedHh.PSObject.Properties | ForEach-Object { $_.Name })
            Assert-True ($actualHhKeys.Count -eq $expectedHhKeys.Count) "Host health snapshot expected $($expectedHhKeys.Count) keys, found $($actualHhKeys.Count)."
            foreach ($k in $expectedHhKeys) {
                Assert-True ($actualHhKeys -contains $k) "Host health snapshot missing required key '$k'."
            }
            Assert-True ([int]$parsedHh.schemaVersion -eq 1) "Expected schemaVersion=1, got $($parsedHh.schemaVersion)."
            Assert-True ([string]$parsedHh.updatedAt -cmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$') "Invalid updatedAt: $($parsedHh.updatedAt)."
            Assert-True (-not [string]::IsNullOrWhiteSpace([string]$parsedHh.osFamily)) 'Host health osFamily was empty.'
            Assert-True ([bool]$parsedHh.backupEnabled -eq $true) 'Host health backupEnabled should be true for continual USB backup fixture.'
            Assert-True ($null -ne $parsedHh.hoursSinceVerifiedBackup -and [double]$parsedHh.hoursSinceVerifiedBackup -ge 0.2 -and [double]$parsedHh.hoursSinceVerifiedBackup -le 1.0) "Unexpected hoursSinceVerifiedBackup: $($parsedHh.hoursSinceVerifiedBackup)."
            Assert-True ([string]$parsedHh.backupLastVerifiedAt -ceq $recentIso -and $parsedHh.backupVerifyPassed -eq $true -and [string]$parsedHh.backupVerifyMessage -ceq 'Verified OK') 'Host health did not surface last-verify.json closed-loop backup verification fields.'
            Assert-True ([string]$parsedHh.containerRuntime -in @('windows-docker-desktop', 'windows-wsl-native')) "Unexpected host health containerRuntime: $($parsedHh.containerRuntime)."
            Assert-True ([int64]$parsedHh.diskTotalBytes -gt 0 -and [int64]$parsedHh.diskUsedBytes -ge 0) 'Host health disk byte totals were not populated.'
            Assert-True ([double]$parsedHh.diskUsedPct -ge 0.0 -and [double]$parsedHh.diskUsedPct -le 100.0) "Invalid diskUsedPct: $($parsedHh.diskUsedPct)."
            Assert-True ($parsedHh.ntpSynced -is [bool]) 'Host health ntpSynced must be a boolean.'

            $statusJsonOut = (& (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $stagedHh status -Json) -join "`n"
            Assert-True ($LASTEXITCODE -eq 0) 'oscar-host-health.ps1 status -Json failed.'
            $statusReparsed = $statusJsonOut | ConvertFrom-Json
            Assert-True ([int]$statusReparsed.schemaVersion -eq 1) 'status -Json output was not valid host-health JSON.'

            # Verify install + uninstall -PurgeSnapshot lifecycle
            $instProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', $stagedHh, 'install', '-Quiet') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($instProc.ExitCode -eq 0 -and (Test-Path -LiteralPath $hhStatusFile -PathType Leaf)) 'oscar-host-health.ps1 install failed.'

            $uninstProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', $stagedHh, 'uninstall', '-PurgeSnapshot', '-Quiet') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($uninstProc.ExitCode -eq 0 -and -not (Test-Path -LiteralPath $hhStatusFile)) 'oscar-host-health.ps1 uninstall -PurgeSnapshot did not remove status.json.'

            # Verify reparse-point / junction refusal on host-health directory
            $hhOutside = Join-Path $temporaryRoot 'host-health-outside'
            New-Item -ItemType Directory -Path $hhOutside -Force | Out-Null
            Remove-Item -LiteralPath (Join-Path $hhStage 'host-health') -Recurse -Force
            New-Item -ItemType Junction -Path (Join-Path $hhStage 'host-health') -Target $hhOutside | Out-Null
            $juncProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', $stagedHh, 'snapshot', '-Quiet') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($juncProc.ExitCode -ne 0) 'oscar-host-health.ps1 followed a junctioned host-health directory!'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $hhOutside 'status.json'))) 'oscar-host-health.ps1 wrote status.json through a directory junction!'
        } finally {
            $env:OSCAR_HOST_HEALTH_ALLOW_NONROOT = $prevAllow
            $env:OSCAR_HOST_HEALTH_SKIP_TASK = $prevSkip
            $env:OSCAR_HOST_HEALTH_USB_BACKUP_CONFIG = $prevUsb
            $env:OSCAR_HOST_HEALTH_DISK_PATH = $prevDisk
        }
    }

    # Regression checks for ORNL/oscar#135 (separated EXIT/signal traps in oscar-storage.ps1)
    # and ORNL/oscar#140 (oscar-sandbox.ps1 PS 5.1 CRLF sentinel & stdin SandboxAuthConfigSeeder)
    Assert-True (-not $storageSource.Contains("trap 'rm -f -- `"`$secret_archive`"' EXIT HUP INT TERM")) `
        'oscar-storage.ps1 Confirm-BackupArchiveMembers still combines EXIT HUP INT TERM in one trap.'
    Assert-True ($storageSource.Contains("trap 'rm -f -- `"`$secret_archive`"' EXIT") -and
        $storageSource.Contains("trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM")) `
        'oscar-storage.ps1 Confirm-BackupArchiveMembers must separate EXIT from HUP/INT/TERM traps.'

    $sandboxSource = [IO.File]::ReadAllText($sandboxScript)
    Assert-True ($sandboxSource.Contains('function ConvertTo-ShellStdin') -and
        $sandboxSource.Contains('$OutputEncoding = $Utf8NoBom') -and
        $sandboxSource.Contains('(ConvertTo-ShellStdin $StdinScript)')) `
        'oscar-sandbox.ps1 Invoke-DockerSafe must normalize stdin with UTF-8 no-BOM and ConvertTo-ShellStdin.'
    Assert-True ((-not $sandboxSource.Contains('java -classpath "/opt/oscar/lib/*"')) -and
        $sandboxSource.Contains("java -classpath '/opt/oscar/lib/*' com.botts.impl.service.oscar.sandbox.SandboxAuthConfigSeeder extract") -and
        $sandboxSource.Contains('-StdinScript $seedStdin')) `
        'oscar-sandbox.ps1 must invoke SandboxAuthConfigSeeder extract via -StdinScript rather than -c argv.'
    & {
        $env:OSCAR_SANDBOX_TEST_MODE = '1'
        try {
            . $sandboxScript -Action help
            $normalized = ConvertTo-ShellStdin "if [ -f /prod/config.json ]; then`r`n  echo ok`r`nfi`r`n"
            Assert-True (-not $normalized.Contains("`r")) 'oscar-sandbox.ps1 ConvertTo-ShellStdin left CR in output.'
            Assert-True ($normalized.EndsWith("`n# oscar-powershell-stdin-terminator")) `
                'oscar-sandbox.ps1 ConvertTo-ShellStdin must append the trailing shell-comment terminator.'
            $nulRejected = $false
            try { ConvertTo-ShellStdin ("echo a" + [char]0 + "b") | Out-Null } catch { $nulRejected = $true }
            Assert-True $nulRejected 'oscar-sandbox.ps1 ConvertTo-ShellStdin must reject NUL bytes.'
        } finally {
            Remove-Item Env:OSCAR_SANDBOX_TEST_MODE -ErrorAction SilentlyContinue
        }
    }

    # Verify cross-release single-backup CURRENT handover (e.g. 4.1.3 -> 4.2.0)
    # under Windows PowerShell 5.1 with real SHA-256 and HMAC-SHA-256 verification.
    & {
        $crossRoot = Join-Path $temporaryRoot 'cross-release-handover'
        $crossBackups = Join-Path $crossRoot 'backups'
        New-Item -ItemType Directory -Path $crossBackups -Force | Out-Null
        $crossKey = Join-Path $crossRoot 'backup-key.txt'
        $utf8NoBomCross = New-Object Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($crossKey, "cross-release-ps5-backup-key-0123456789abcdef`n", $utf8NoBomCross)

        $curVer = $RequiredReleaseVersion
        $priorVer = if ($curVer -ceq '4.1.3') { '4.0.9' } else { '4.1.3' }
        $priorId = '20261101T120000Z-1111aaaa'
        $staleCurrentId = '20261201T120000Z-2222bbbb'
        $newCurrentId = '20261205T120000Z-3333cccc'

        function Get-TestHmacBase64([byte[]]$DataBytes, [string]$KeyPath) {
            $keyBytes = [IO.File]::ReadAllBytes($KeyPath)
            $hmac = [System.Security.Cryptography.HMACSHA256]::new($keyBytes)
            try {
                return [Convert]::ToBase64String($hmac.ComputeHash($DataBytes))
            } finally {
                $hmac.Dispose()
            }
        }

        function New-SignedV2Snapshot(
            [string]$RootBackupDir,
            [string]$BackupIdValue,
            [string]$EpochVersion,
            [string]$InventoryVersion = '',
            [int]$SchemaVersion = 2
        ) {
            if ([string]::IsNullOrEmpty($InventoryVersion)) { $InventoryVersion = $EpochVersion }
            $snap = Join-Path $RootBackupDir $BackupIdValue
            if (Test-Path -LiteralPath $snap) { Remove-Item -LiteralPath $snap -Recurse -Force }
            New-Item -ItemType Directory -Path (Join-Path $snap 'postgres') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $snap 'oscar-state.tar.gz'), "state-$BackupIdValue`n", $utf8NoBomCross)
            [IO.File]::WriteAllText((Join-Path $snap 'archive.tar.gz'), "archive-$BackupIdValue`n", $utf8NoBomCross)
            [IO.File]::WriteAllText((Join-Path $snap 'archive-generation-ids.txt'), "11111111-1111-4111-8111-111111111111`n", $utf8NoBomCross)
            [IO.File]::WriteAllText((Join-Path $snap 'deployment-secrets.tar.gz.enc'), "secrets-$BackupIdValue`n", $utf8NoBomCross)
            [IO.File]::WriteAllText((Join-Path $snap 'release-config.tar.gz'), "release-config-$BackupIdValue`n", $utf8NoBomCross)
            [IO.File]::WriteAllText((Join-Path $snap 'postgres\PG_VERSION'), "19`n", $utf8NoBomCross)
            $epochLines = @(
                '{',
                '  "format": "oscar-backup-epoch",',
                "  `"version`": $SchemaVersion,",
                '  "backupEpochId": "11111111-2222-4333-8444-555555555555",',
                "  `"backupId`": `"$BackupIdValue`",",
                '  "createdAt": "2026-11-01T12:00:00Z",',
                "  `"oscarVersion`": `"$EpochVersion`",",
                '  "postgresLsn": "0/1A000000",',
                '  "archiveRoot": "/var/lib/oscar/archive",',
                '  "secrets": "AES-256-CBC/PBKDF2 with HMAC-SHA-256 manifest authentication; key stored separately",',
                '  "state": "CREATED"',
                '}'
            )
            [IO.File]::WriteAllText((Join-Path $snap 'epoch.json'), ($epochLines -join "`n") + "`n", $utf8NoBomCross)
            $invLines = @(
                'format=oscar-image-inventory',
                'version=1',
                "application_name=oscar:$InventoryVersion",
                'application_id=sha256:1111111111111111111111111111111111111111111111111111111111111111',
                'application_repo_digests=null',
                "application_version_label=$InventoryVersion",
                "postgres_name=oscar-postgis:$InventoryVersion",
                'postgres_id=sha256:2222222222222222222222222222222222222222222222222222222222222222',
                'postgres_repo_digests=null',
                "postgres_version_label=$InventoryVersion",
                "postgres_storage_profile_label=$InventoryVersion",
                'gateway_name=nginxinc/nginx-unprivileged:1.27-alpine',
                'gateway_id=sha256:3333333333333333333333333333333333333333333333333333333333333333',
                'gateway_repo_digests=null',
                'created_at=2026-11-01T12:00:00Z'
            )
            [IO.File]::WriteAllText((Join-Path $snap 'image-inventory.txt'), ($invLines -join "`n") + "`n", $utf8NoBomCross)
            $sumLines = New-Object System.Collections.Generic.List[string]
            $stateSha = ''
            foreach ($f in @(Get-ChildItem -LiteralPath $snap -File -Recurse | Sort-Object FullName)) {
                $rel = $f.FullName.Substring($snap.Length).TrimStart('\', '/').Replace('\', '/')
                $h = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($rel -ceq 'oscar-state.tar.gz') { $stateSha = $h }
                $sumLines.Add("$h  ./$rel")
            }
            [IO.File]::WriteAllText((Join-Path $snap 'SHA256SUMS'), ($sumLines -join "`n") + "`n", $utf8NoBomCross)
            $sumTag = Get-TestHmacBase64 ([IO.File]::ReadAllBytes((Join-Path $snap 'SHA256SUMS'))) $crossKey
            [IO.File]::WriteAllText((Join-Path $snap 'SHA256SUMS.hmac'), "$sumTag`n", $utf8NoBomCross)
            [IO.File]::WriteAllText((Join-Path $snap 'VERIFIED'), "2026-11-01T12:05:00Z`n", $utf8NoBomCross)
            $jPrefix = "format=oscar-journal-backup-confirmation`nversion=2`nbackup_id=$BackupIdValue`noscar_state_sha256=$stateSha`n"
            $jTag = Get-TestHmacBase64 ($utf8NoBomCross.GetBytes($jPrefix)) $crossKey
            [IO.File]::WriteAllText((Join-Path $snap 'JOURNAL_CONFIRMED'), "${jPrefix}hmac_sha256=$jTag`n", $utf8NoBomCross)
        }

        function Write-SignedCurrentPointer([string]$RootBackupDir, [string]$BackupIdValue) {
            $cPrefix = "format=oscar-current-backup`nversion=1`nbackup_id=$BackupIdValue`n"
            $cTag = Get-TestHmacBase64 ($utf8NoBomCross.GetBytes($cPrefix)) $crossKey
            [IO.File]::WriteAllText((Join-Path $RootBackupDir 'CURRENT'), "${cPrefix}hmac_sha256=$cTag`n", $utf8NoBomCross)
        }

        $BackupDirectory = $crossBackups
        $BackupKeyFile = $crossKey
        function Assert-Administrator {}
        function Assert-Configured {}
        function Assert-BackupKey {}
        function Assert-BackupModeEnabled {}
        function Assert-StorageRootIdentity([string]$Root, [string]$Kind) {}
        function Assert-LocalImage([string]$Image) {}
        function Assert-BackupCleanupAcl([string]$Path, [string]$Description) {}
        function Assert-ProtectedAdministratorAcl([string]$Path, [string]$Description, [string[]]$AllowedAdditionalWriteSids = @()) {}
        function Sync-DurableMetadata([string]$Path) {}
        function Get-OscarImage { return "oscar:$curVer" }
        function Get-PostgresImage { return "oscar-postgis:$curVer" }
        function Confirm-PostgresBaseBackup([string]$Root, [string]$PostgresImage) {}
        function Confirm-ReleaseConfigArchive([string]$Root, [string]$Image) {}
        function Confirm-BackupArchiveMembers([string]$Root, [string]$Image, [int]$SchemaVersion) {}
        function Get-EnvValue([string]$Name, [string]$Fallback) { if ($Name -ceq 'OSCAR_VERSION') { return $curVer }; return $Fallback }
        function Get-ReleaseConfigVersion([string]$Root, [string]$Image) { return $priorVer }
        function Get-ChecksumHmac([string]$Root, [string]$Image, [switch]$ReadOnly) {
            return Get-TestHmacBase64 ([IO.File]::ReadAllBytes((Join-Path $Root 'SHA256SUMS'))) $BackupKeyFile
        }
        function Get-CurrentPointerHmac([string]$PointerPath, [string]$Image) {
            $lines = @([IO.File]::ReadAllLines($PointerPath))
            $prefix = ($lines[0..2] -join "`n") + "`n"
            return Get-TestHmacBase64 ($utf8NoBomCross.GetBytes($prefix)) $BackupKeyFile
        }
        function Get-JournalConfirmationHmac([string]$ReceiptPath, [string]$Image) {
            $lines = @([IO.File]::ReadAllLines($ReceiptPath))
            $prefix = ($lines[0..3] -join "`n") + "`n"
            return Get-TestHmacBase64 ($utf8NoBomCross.GetBytes($prefix)) $BackupKeyFile
        }

        New-SignedV2Snapshot $crossBackups $priorId $priorVer
        New-SignedV2Snapshot $crossBackups $staleCurrentId $curVer
        Write-SignedCurrentPointer $crossBackups $priorId
        $abandonedPointerTemp = Join-Path $crossBackups '.CURRENT.tmp.0123456789abcdef0123456789abcdef'
        [IO.File]::WriteAllText($abandonedPointerTemp, "abandoned`n", $utf8NoBomCross)

        $priorDisposition = Get-BackupCleanupDisposition $priorId (Join-Path $crossBackups $priorId)
        Assert-True ($priorDisposition.State -ceq 'PriorRelease' -and $priorDisposition.Version -ceq $priorVer) `
            "Expected PriorRelease ($priorVer) disposition, got $($priorDisposition.State) / $($priorDisposition.Reason)."

        $handoverWarnings = @(Invoke-SingleBackupRecoveryCleanup -AllowPriorReleaseCurrent 3>&1 | ForEach-Object { [string]$_ })
        Assert-True ((($handoverWarnings -join "`n").Contains("Existing CURRENT snapshot $priorId belongs to prior OSCAR release $priorVer; preserving it untouched until the new $curVer recovery point commits."))) `
            "Windows pre-backup prior-release handover did not emit expected warning: $($handoverWarnings -join ' | ')"
        Assert-True ((Test-Path -LiteralPath (Join-Path $crossBackups $priorId) -PathType Container) -and
            (Test-Path -LiteralPath (Join-Path $crossBackups $staleCurrentId) -PathType Container) -and
            (-not (Test-Path -LiteralPath $abandonedPointerTemp))) `
            'Windows pre-backup prior-release handover mutated snapshots or skipped abandoned CURRENT temp cleanup.'

        $restoreCleanupRejected = $false
        try { Invoke-SingleBackupRecoveryCleanup 3>$null } catch { $restoreCleanupRejected = $true }
        Assert-True $restoreCleanupRejected 'Invoke-SingleBackupRecoveryCleanup without -AllowPriorReleaseCurrent accepted a prior-release CURRENT.'

        $confirmPriorRejected = $false
        try { Confirm-Backup $priorId -ReadOnly } catch { $confirmPriorRejected = $true }
        Assert-True $confirmPriorRejected 'Confirm-Backup unexpectedly accepted a prior-release snapshot.'

        $restoreCompatRejected = $false
        try { Assert-RestoreCompatibility (Join-Path $crossBackups $priorId) } catch { $restoreCompatRejected = $true }
        Assert-True $restoreCompatRejected 'Assert-RestoreCompatibility unexpectedly accepted a prior-release snapshot.'

        New-SignedV2Snapshot $crossBackups $newCurrentId $curVer
        Write-SignedCurrentPointer $crossBackups $newCurrentId
        $postCommitOutput = @(Invoke-SingleBackupRecoveryCleanup 3>&1 6>&1 | ForEach-Object { [string]$_ })
        Assert-True ((Test-Path -LiteralPath (Join-Path $crossBackups $newCurrentId) -PathType Container) -and
            (-not (Test-Path -LiteralPath (Join-Path $crossBackups $priorId))) -and
            (-not (Test-Path -LiteralPath (Join-Path $crossBackups $staleCurrentId)))) `
            'Windows post-commit cleanup failed to remove superseded prior-release and stale same-release snapshots while preserving CURRENT.'
        Assert-True ((($postCommitOutput -join "`n").Contains("Removed superseded authenticated prior-release ($priorVer) schema-version-2 backup: $priorId"))) `
            "Windows post-commit cleanup did not emit expected superseded prior-release removal notice: $($postCommitOutput -join ' | ')"

        # When CURRENT is missing, an authenticated prior-release snapshot must still be preserved with a warning.
        $noCurDir = Join-Path $crossRoot 'missing-current-prior'
        New-Item -ItemType Directory -Path $noCurDir -Force | Out-Null
        New-SignedV2Snapshot $noCurDir $priorId $priorVer
        $savedBackupDir = $BackupDirectory
        try {
            $BackupDirectory = $noCurDir
            $noCurWarnings = @(Invoke-SingleBackupRecoveryCleanup 3>&1 | ForEach-Object { [string]$_ })
            Assert-True (Test-Path -LiteralPath (Join-Path $noCurDir $priorId) -PathType Container) `
                'Windows missing-CURRENT cleanup unexpectedly deleted an authenticated prior-release snapshot.'
            Assert-True ((($noCurWarnings -join "`n").Contains("Preserving authenticated prior-release ($priorVer) schema-version-2 recovery point for operator review/archival:"))) `
                "Windows missing-CURRENT cleanup did not emit expected prior-release preservation warning: $($noCurWarnings -join ' | ')"
        } finally {
            $BackupDirectory = $savedBackupDir
        }

        # Verify CleanupMetadataOnly fast-path: established CURRENT + superseded snapshot cleanup
        # must NOT invoke Confirm-BackupArchiveMembers, Confirm-ReleaseConfigArchive, or Confirm-PostgresBaseBackup,
        # while still rejecting tampered small payloads, empty state archives, or invalid mode combinations.
        & {
            $fastRoot = Join-Path $crossRoot 'cleanup-fast-path'
            $fastBackups = Join-Path $fastRoot 'backups'
            New-Item -ItemType Directory -Path $fastBackups -Force | Out-Null
            $fastCurId = '20261211T050000Z-aaaa1111'
            $fastOldId = '20261211T040000Z-bbbb2222'
            $fastOrphanId = '20261211T030000Z-cccc3333'
            New-SignedV2Snapshot $fastBackups $fastCurId $curVer
            New-SignedV2Snapshot $fastBackups $fastOldId $curVer
            Write-SignedCurrentPointer $fastBackups $fastCurId

            $script:FastDeepCalls = 0
            function Confirm-PostgresBaseBackup([string]$Root, [string]$PostgresImage) { $script:FastDeepCalls++ }
            function Confirm-ReleaseConfigArchive([string]$Root, [string]$Image) { $script:FastDeepCalls++ }
            function Confirm-BackupArchiveMembers([string]$Root, [string]$Image, [int]$SchemaVersion) { $script:FastDeepCalls++ }

            $BackupDirectory = $fastBackups
            Invoke-SingleBackupRecoveryCleanup 3>$null
            Assert-True ($script:FastDeepCalls -eq 0) "Windows cleanup fast-path unexpectedly invoked deep verification ($($script:FastDeepCalls) calls)."
            Assert-True ((Test-Path -LiteralPath (Join-Path $fastBackups $fastCurId) -PathType Container) -and
                (-not (Test-Path -LiteralPath (Join-Path $fastBackups $fastOldId)))) `
                'Windows cleanup fast-path did not preserve CURRENT and delete superseded same-release snapshot.'

            # Missing CURRENT (orphan adoption) MUST still run full deep verification
            $orphanBackups = Join-Path $fastRoot 'orphan'
            New-Item -ItemType Directory -Path $orphanBackups -Force | Out-Null
            New-SignedV2Snapshot $orphanBackups $fastOrphanId $curVer
            $BackupDirectory = $orphanBackups
            $script:FastDeepCalls = 0
            Invoke-SingleBackupRecoveryCleanup 3>$null
            Assert-True ($script:FastDeepCalls -ge 2) "Windows orphan adoption without CURRENT did not invoke full deep verification (calls=$($script:FastDeepCalls))."

            # Guard rejections: -CleanupMetadataOnly without -ReadOnly or on .partial must fail closed
            $BackupDirectory = $fastBackups
            $nonRoRejected = $false
            try { Confirm-Backup $fastCurId -CleanupMetadataOnly } catch { $nonRoRejected = $true }
            Assert-True $nonRoRejected 'Confirm-Backup allowed -CleanupMetadataOnly without -ReadOnly.'
            $partialPath = Join-Path $fastBackups "$fastCurId.partial"
            New-Item -ItemType Directory -Path $partialPath -Force | Out-Null
            $partialRejected = $false
            try { Confirm-Backup $fastCurId -ReadOnly -RootOverride $partialPath -CleanupMetadataOnly } catch { $partialRejected = $true }
            Assert-True $partialRejected 'Confirm-Backup allowed -CleanupMetadataOnly on a .partial directory.'
            Remove-Item -LiteralPath $partialPath -Recurse -Force

            # Tampered small payload & empty oscar-state.tar.gz must fail closed under -CleanupMetadataOnly
            foreach ($sameTamper in @('tampered_secrets', 'empty_state_tar')) {
                $stDir = Join-Path $fastRoot $sameTamper
                New-Item -ItemType Directory -Path $stDir -Force | Out-Null
                $stId = '20261211T020000Z-dddd4444'
                New-SignedV2Snapshot $stDir $stId $curVer
                $stSnap = Join-Path $stDir $stId
                if ($sameTamper -ceq 'tampered_secrets') {
                    [IO.File]::WriteAllText((Join-Path $stSnap 'deployment-secrets.tar.gz.enc'), "tampered`n", $utf8NoBomCross)
                } else {
                    [IO.File]::WriteAllBytes((Join-Path $stSnap 'oscar-state.tar.gz'), [byte[]]@())
                }
                $BackupDirectory = $stDir
                $disp = Get-BackupCleanupDisposition $stId $stSnap -CleanupMetadataOnly
                Assert-True ($disp.State -ceq 'Preserve') "Windows -CleanupMetadataOnly failed to reject $sameTamper (got $($disp.State))."
            }
            $BackupDirectory = $crossBackups
        }

        foreach ($tamperCase in @('tampered_epoch', 'tampered_img_inv', 'mismatched_img_labels', 'missing_verified', 'missing_journal', 'forged_journal', 'forged_hmac', 'schema_v1', 'extra_file')) {
            $tdir = Join-Path $crossRoot "tamper-$tamperCase"
            New-Item -ItemType Directory -Path $tdir -Force | Out-Null
            $tid = '20261102T120000Z-dead1234'
            if ($tamperCase -ceq 'mismatched_img_labels') {
                New-SignedV2Snapshot $tdir $tid $priorVer '4.0.1' 2
            } elseif ($tamperCase -ceq 'schema_v1') {
                New-SignedV2Snapshot $tdir $tid $priorVer $priorVer 1
            } else {
                New-SignedV2Snapshot $tdir $tid $priorVer
            }
            $tsnap = Join-Path $tdir $tid
            switch -CaseSensitive ($tamperCase) {
                'tampered_epoch' {
                    $raw = [IO.File]::ReadAllText((Join-Path $tsnap 'epoch.json')).Replace("`"oscarVersion`": `"$priorVer`"", '"oscarVersion": "4.0.2"')
                    [IO.File]::WriteAllText((Join-Path $tsnap 'epoch.json'), $raw, $utf8NoBomCross)
                }
                'tampered_img_inv' {
                    $raw = [IO.File]::ReadAllText((Join-Path $tsnap 'image-inventory.txt')).Replace("application_version_label=$priorVer", 'application_version_label=4.0.2')
                    [IO.File]::WriteAllText((Join-Path $tsnap 'image-inventory.txt'), $raw, $utf8NoBomCross)
                }
                'missing_verified' { Remove-Item -LiteralPath (Join-Path $tsnap 'VERIFIED') -Force }
                'missing_journal' { Remove-Item -LiteralPath (Join-Path $tsnap 'JOURNAL_CONFIRMED') -Force }
                'forged_journal' {
                    $jLines = @([IO.File]::ReadAllLines((Join-Path $tsnap 'JOURNAL_CONFIRMED')))
                    $jLines[4] = 'hmac_sha256=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
                    [IO.File]::WriteAllText((Join-Path $tsnap 'JOURNAL_CONFIRMED'), ($jLines -join "`n") + "`n", $utf8NoBomCross)
                }
                'forged_hmac' {
                    [IO.File]::WriteAllText((Join-Path $tsnap 'SHA256SUMS.hmac'), "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=`n", $utf8NoBomCross)
                }
                'extra_file' {
                    [IO.File]::WriteAllText((Join-Path $tsnap 'untracked.txt'), "injected`n", $utf8NoBomCross)
                }
            }
            Write-SignedCurrentPointer $tdir $tid
            $BackupDirectory = $tdir
            $tamperDisp = Get-BackupCleanupDisposition $tid $tsnap
            Assert-True ($tamperDisp.State -cne 'PriorRelease' -and $tamperDisp.State -cne 'Accepted') `
                "Windows tamper case '$tamperCase' was erroneously classified as $($tamperDisp.State)."
            $tamperRejected = $false
            try { Invoke-SingleBackupRecoveryCleanup -AllowPriorReleaseCurrent 3>$null } catch { $tamperRejected = $true }
            Assert-True $tamperRejected "Windows Invoke-SingleBackupRecoveryCleanup -AllowPriorReleaseCurrent failed to reject tampered case '$tamperCase'."
        }
    }

    # Verify compiled C# OscarArchiveFsWalker security invariants, error/warning
    # parity, and multi-thousand-file 10-year scale performance on Windows 11.
    & {
        Initialize-ArchiveFsWalker
        $walkerRoot = Join-Path $temporaryRoot 'walker-suite'
        New-Item -ItemType Directory -Path $walkerRoot -Force | Out-Null

        # 1. Valid archive tree + root .oscar-storage-root + fresh .partial handling
        $validArchive = Join-Path $walkerRoot 'valid-archive'
        $validProfileDir = Join-Path $validArchive 'datasets\observations\date=2026-10-17\profile=RAW_GATED'
        New-Item -ItemType Directory -Path $validProfileDir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $validArchive '.oscar-storage-root'), "root-id`n", $Utf8NoBom)
        $gen1 = '11111111-1111-4111-8111-111111111111'
        $gen2 = '22222222-2222-4222-8222-222222222222'
        $validParquet = "datasets/observations/date=2026-10-17/profile=RAW_GATED/generation-$gen1.parquet"
        $validSchemas = "datasets/observations/date=2026-10-17/profile=RAW_GATED/generation-$gen1.schemas.json.gz"
        $validManifest = "datasets/observations/date=2026-10-17/profile=RAW_GATED/generation-$gen1.manifest.json"
        $freshPartial = "datasets/observations/date=2026-10-17/profile=RAW_GATED/generation-$gen2.parquet.partial.tmp1"
        foreach ($rel in @($validParquet, $validSchemas, $validManifest, $freshPartial)) {
            [IO.File]::WriteAllText((Join-Path $validArchive ($rel.Replace('/', '\'))), "payload`n", $Utf8NoBom)
        }
        $candOut = Join-Path $walkerRoot 'valid-candidates.raw'
        $walkOk = [OscarArchiveFsWalker]::WalkArchiveTree($validArchive, $candOut, $false)
        Assert-True ($walkOk.Failures -eq 0 -and $walkOk.FreshPartials -eq 1 -and
            $walkOk.Warnings.Count -eq 1 -and $walkOk.Warnings[0].Contains('two-hour in-progress window')) `
            "OscarArchiveFsWalker failed on valid archive tree with fresh partial (failures=$($walkOk.Failures), fresh=$($walkOk.FreshPartials))."
        $walkedLines = @([IO.File]::ReadAllLines($candOut) | Sort-Object)
        Assert-True (($walkedLines -join '|') -ceq (@($validManifest, $validParquet, $validSchemas) -join '|')) `
            "OscarArchiveFsWalker emitted unexpected candidate objects: $($walkedLines -join '|')"

        $walkQuiesced = [OscarArchiveFsWalker]::WalkArchiveTree($validArchive, $candOut, $true)
        Assert-True ($walkQuiesced.Failures -eq 1 -and $walkQuiesced.Errors[0].Contains('Archive partial exists while writers are quiesced')) `
            'OscarArchiveFsWalker did not reject fresh .partial when RejectPartials is true.'

        # 2. Stale .partial (>= 2 hours old) must fail even when RejectPartials is false
        $partialPath = Join-Path $validArchive ($freshPartial.Replace('/', '\'))
        [IO.File]::SetLastWriteTimeUtc($partialPath, [DateTime]::UtcNow.AddHours(-3))
        $walkStale = [OscarArchiveFsWalker]::WalkArchiveTree($validArchive, $candOut, $false)
        Assert-True ($walkStale.Failures -eq 1 -and $walkStale.FreshPartials -eq 0 -and
            $walkStale.Errors[0].Contains('Stale archive partial (at least two hours old)')) `
            'OscarArchiveFsWalker did not reject a 3-hour-old stale .partial file.'
        Remove-Item -LiteralPath $partialPath -Force

        # 3. Reparse point (NTFS Junction) must be rejected and NEVER recursed into
        $outsideTarget = Join-Path $walkerRoot 'outside-target'
        New-Item -ItemType Directory -Path $outsideTarget -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $outsideTarget 'poison-unvisited.txt'), "must-not-recurse`n", $Utf8NoBom)
        $junctionArchive = Join-Path $walkerRoot 'junction-archive'
        New-Item -ItemType Directory -Path (Join-Path $junctionArchive 'datasets\observations') -Force | Out-Null
        $junctionPath = Join-Path $junctionArchive 'datasets\observations\date=2026-10-18'
        New-Item -ItemType Junction -Path $junctionPath -Target $outsideTarget | Out-Null
        try {
            $walkJunction = [OscarArchiveFsWalker]::WalkArchiveTree($junctionArchive, $candOut, $false)
            Assert-True ($walkJunction.Failures -eq 1 -and
                $walkJunction.Errors[0].Contains('Unsafe reparse-point archive entry: datasets/observations/date=2026-10-18')) `
                "OscarArchiveFsWalker did not reject or stop recursing at NTFS junction (failures=$($walkJunction.Failures): $($walkJunction.Errors -join '; '))."
        } finally {
            if (Test-Path -LiteralPath $junctionPath) { [IO.Directory]::Delete($junctionPath) }
        }

        # 4. .oscar-storage-root as directory, nested marker, bad directory, bad file, unsafe path, bad partial
        $badArchive = Join-Path $walkerRoot 'bad-archive'
        New-Item -ItemType Directory -Path (Join-Path $badArchive '.oscar-storage-root') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $badArchive 'datasets\rogue-dir') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $badArchive 'datasets\observations\date=2026-10-17\profile=RAW_GATED') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $badArchive 'datasets\.oscar-storage-root'), "nested`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $badArchive 'datasets\observations\bad space.txt'), "unsafe`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $badArchive 'datasets\observations\stray.partial'), "bad-partial`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $badArchive 'datasets\observations\date=2026-10-17\profile=RAW_GATED\notes.txt'), "bad-file`n", $Utf8NoBom)
        $walkBad = [OscarArchiveFsWalker]::WalkArchiveTree($badArchive, $candOut, $false)
        $badJoined = $walkBad.Errors -join "`n"
        Assert-True ($walkBad.Failures -eq 6 -and
            $badJoined.Contains('Archive root identity marker is not a regular file: .oscar-storage-root') -and
            $badJoined.Contains('Archive directory is outside the approved datasets layout: datasets/rogue-dir') -and
            $badJoined.Contains('Archive file is outside the approved generation-object layout: datasets/.oscar-storage-root') -and
            $badJoined.Contains('Unsafe archive filesystem path: datasets/observations/bad space.txt') -and
            $badJoined.Contains('Archive partial is outside the approved generation-object layout: datasets/observations/stray.partial') -and
            $badJoined.Contains('Archive file is outside the approved generation-object layout: datasets/observations/date=2026-10-17/profile=RAW_GATED/notes.txt')) `
            "OscarArchiveFsWalker missed expected diagnostic(s) (failures=$($walkBad.Failures)): $badJoined"

        # 5. End-to-end Test-ArchiveFilesystemRegistration performance & scale sanity (4,500 files across 30 days)
        $scaleArchive = Join-Path $walkerRoot 'scale-archive'
        New-Item -ItemType Directory -Path $scaleArchive -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $scaleArchive '.oscar-storage-root'), "scale-root`n", $Utf8NoBom)
        $scaleCatalog = New-Object 'System.Collections.Generic.List[string]'
        $baseDate = [DateTime]::SpecifyKind([DateTime]::Parse('2026-01-01'), [DateTimeKind]::Utc)
        for ($d = 0; $d -lt 30; $d++) {
            $dayStr = $baseDate.AddDays($d).ToString('yyyy-MM-dd')
            $profDir = Join-Path $scaleArchive "datasets\observations\date=$dayStr\profile=RAW_GATED"
            [void][IO.Directory]::CreateDirectory($profDir)
            for ($g = 0; $g -lt 50; $g++) {
                $uuid = '{0:x8}-0000-4000-8000-{1:x12}' -f ($d + 1), ($g + 1)
                foreach ($ext in @('parquet', 'schemas.json.gz', 'manifest.json')) {
                    $fileName = "generation-$uuid.$ext"
                    [IO.File]::WriteAllBytes((Join-Path $profDir $fileName), [byte[]]@())
                    $scaleCatalog.Add("datasets/observations/date=$dayStr/profile=RAW_GATED/$fileName")
                }
            }
        }
        $savedArchiveDirectory = $ArchiveDirectory
        try {
            $ArchiveDirectory = $scaleArchive
            function Write-PsqlLinesToFile([string]$Sql, [string]$Path) {
                [IO.File]::WriteAllLines($Path, $scaleCatalog, $Utf8NoBom)
            }
            $scaleTimer = [System.Diagnostics.Stopwatch]::StartNew()
            Test-ArchiveFilesystemRegistration
            $scaleTimer.Stop()
            Assert-True ($scaleTimer.Elapsed.TotalSeconds -lt 15.0) `
                "Test-ArchiveFilesystemRegistration took $($scaleTimer.Elapsed.TotalSeconds)s for 4,500 files (expected < 15s)."

            # Inject 1 unregistered orphan and verify Test-ArchiveFilesystemRegistration fails
            $orphanRel = 'datasets/observations/date=2026-01-01/profile=RAW_GATED/generation-deadbeef-0000-4000-8000-000000009999.parquet'
            [IO.File]::WriteAllBytes((Join-Path $scaleArchive ($orphanRel.Replace('/', '\'))), [byte[]]@())
            $orphanRejected = $false
            try { Test-ArchiveFilesystemRegistration 2>$null } catch { $orphanRejected = $_.Exception.Message -like '*1 archive filesystem reconciliation failure*' }
            Assert-True $orphanRejected 'Test-ArchiveFilesystemRegistration did not fail on a single unregistered orphan in a 4,500-file archive.'
        } finally {
            $ArchiveDirectory = $savedArchiveDirectory
        }
    }

    # Verify Windows Detached Host-Agent Admin Bridge (oscar-host-admin.ps1):
    # async stdout/stderr pipe draining (no multi-MB deadlock), live heartbeat
    # refresh during long-running actions, per-action timeout with process-tree
    # cleanup, and non-wedging recovery for subsequent requests.
    & {
        $haWork = Join-Path $temporaryRoot 'host-admin-ps5-suite'
        $haRel = Join-Path $haWork 'release'
        $haCtrl = Join-Path $haWork 'control'
        New-Item -ItemType Directory -Path $haRel, $haCtrl -Force | Out-Null
        Copy-Item -LiteralPath $hostAdminScript -Destination (Join-Path $haRel 'oscar-host-admin.ps1')
        [IO.File]::WriteAllText((Join-Path $haRel '.env'), "OSCAR_VERSION=4.2.0-test`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $haRel '.env.example'), "OSCAR_VERSION=4.2.0-test`n", $Utf8NoBom)

        # Stub scripts for Invoke-HostPowerShellScript direct unit tests
        [IO.File]::WriteAllText((Join-Path $haRel 'stub-noisy.ps1'), @'
param([string]$Tag = '')
Write-Output "TAG=$Tag"
$chunk = 'X' * 200
for ($i = 0; $i -lt 900; $i++) {
    Write-Output "OUT-$i-$chunk"
    if (($i % 3) -eq 0) { [Console]::Error.WriteLine("ERR-$i-$chunk") }
}
Write-Output 'NOISY-DONE'
'@, $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $haRel 'stub-slow.ps1'), @'
Write-Output 'SLOW-START'
Start-Sleep -Seconds 4
Write-Output 'SLOW-DONE'
'@, $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $haRel 'stub-hang.ps1'), @'
Write-Output 'HANG-START'
[Console]::Out.Flush()
$child = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @('-NoLogo', '-NoProfile', '-Command', 'Start-Sleep -Seconds 60') -PassThru -WindowStyle Hidden
Start-Sleep -Seconds 60
'@, $Utf8NoBom)

        # Stub oscar-setup.ps1 and oscar-ups.ps1 for end-to-end process-once tests
        [IO.File]::WriteAllText((Join-Path $haRel 'oscar-setup.ps1'), @'
param(
    [string]$Command = '',
    [string]$StorageAction = ''
)
if ($env:OSCAR_TEST_SETUP_MODE -ceq 'slow') {
    Write-Output 'Slow archive status running...'
    Start-Sleep -Seconds 4
    Write-Output 'Archive status OK after slow walk.'
    exit 0
}
if ($env:OSCAR_TEST_SETUP_MODE -ceq 'hang') {
    Write-Output 'Simulated hung archive status...'
    [Console]::Out.Flush()
    Start-Sleep -Seconds 60
    exit 0
}
Write-Output "Stub setup $Command $StorageAction OK"
'@, $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $haRel 'oscar-ups.ps1'), @'
param([string]$Sub = 'status')
Write-Output "UPS monitoring: ONLINE ($Sub)"
'@, $Utf8NoBom)

        # Direct function tests in isolated child scope
        & {
            . (Join-Path $haRel 'oscar-host-admin.ps1') help | Out-Null
            Assert-True ((ConvertTo-Win32ArgString @('plain', 'two words', 'quote"here', 'C:\dir space\', '')) -ceq 'plain "two words" "quote\"here" "C:\dir space\\" ""') `
                'ConvertTo-Win32ArgString did not encode Win32 argv edge cases cleanly.'
            Assert-True ((Get-ActionTimeoutSeconds 'archive-verify') -eq 1800) 'archive-verify timeout must default to 1800s.'
            Assert-True ((Get-ActionTimeoutSeconds 'archive-status') -eq 300) 'archive-status timeout must default to 300s.'
            Assert-True ((Get-ActionTimeoutSeconds 'wsl-vhdx-compact' 600) -eq 2400) 'wsl-vhdx-compact timeout must include waitForIdleSeconds (1800 + 600 = 2400).'

            $noisyRes = Invoke-HostPowerShellScript -ScriptName 'stub-noisy.ps1' -Arguments @('space "arg" test') -TimeoutSeconds 30
            Assert-True ($noisyRes.ExitCode -eq 0 -and (-not $noisyRes.TimedOut) -and
                $noisyRes.Output.Contains('TAG=space "arg" test') -and
                $noisyRes.Output.Contains('OUT-0-') -and $noisyRes.Output.Contains('ERR-0-')) `
                "Invoke-HostPowerShellScript failed or deadlocked on multi-hundred-KiB stdout/stderr (rc=$($noisyRes.ExitCode))."

            $script:HaHeartbeatTicks = 0
            $slowRes = Invoke-HostPowerShellScript -ScriptName 'stub-slow.ps1' -TimeoutSeconds 15 -HeartbeatIntervalSeconds 1 -OnHeartbeat { $script:HaHeartbeatTicks++ }
            Assert-True ($slowRes.ExitCode -eq 0 -and (-not $slowRes.TimedOut) -and
                $slowRes.Output.Contains('SLOW-DONE') -and $script:HaHeartbeatTicks -ge 2) `
                "Invoke-HostPowerShellScript did not refresh heartbeats during slow execution (rc=$($slowRes.ExitCode), ticks=$($script:HaHeartbeatTicks))."

            $hangTimer = [System.Diagnostics.Stopwatch]::StartNew()
            $hangRes = Invoke-HostPowerShellScript -ScriptName 'stub-hang.ps1' -TimeoutSeconds 2 -HeartbeatIntervalSeconds 1
            $hangTimer.Stop()
            Assert-True ($hangRes.ExitCode -eq 124 -and $hangRes.TimedOut -and
                $hangRes.Output.Contains('timed out after 2s') -and $hangTimer.Elapsed.TotalSeconds -lt 12.0) `
                "Invoke-HostPowerShellScript did not terminate hung child process tree promptly (rc=$($hangRes.ExitCode), elapsed=$($hangTimer.Elapsed.TotalSeconds)s)."
        }

        # End-to-end process-once heartbeat refresh + timeout recovery (non-wedging!)
        $savedHaEnv = @{
            OSCAR_HOST_ADMIN_ALLOW_NONADMIN         = $env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN
            OSCAR_HOST_ADMIN_CONTROL_DIR            = $env:OSCAR_HOST_ADMIN_CONTROL_DIR
            OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC        = $env:OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC
            OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC = $env:OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC
            OSCAR_TEST_SETUP_MODE                   = $env:OSCAR_TEST_SETUP_MODE
        }
        try {
            $env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN = '1'
            $env:OSCAR_HOST_ADMIN_CONTROL_DIR = $haCtrl
            $env:OSCAR_HOST_ADMIN_HEARTBEAT_INTERVAL_SEC = '1'
            $env:OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC = '15'
            $env:OSCAR_TEST_SETUP_MODE = 'slow'

            [IO.File]::WriteAllText((Join-Path $haCtrl 'request.json'), '{"schemaVersion":1,"requestId":"req-ps-slow","action":"archive-status","requestedBy":"admin","requestedAtUtc":"2026-12-06T00:00:00Z","params":{}}', $Utf8NoBom)
            $bgSlow = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $haRel 'oscar-host-admin.ps1'), 'process-once') -PassThru -WindowStyle Hidden
            $seenBusyHeartbeats = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
            $pollSw = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not $bgSlow.HasExited -and $pollSw.Elapsed.TotalSeconds -lt 15) {
                $stFile = Join-Path $haCtrl 'status.json'
                if (Test-Path -LiteralPath $stFile -PathType Leaf) {
                    try {
                        $stObj = [IO.File]::ReadAllText($stFile, $Utf8NoBom) | ConvertFrom-Json
                        if ($stObj.busy -and $stObj.activeRequestId -ceq 'req-ps-slow' -and $stObj.activeAction -ceq 'archive-status') {
                            [void]$seenBusyHeartbeats.Add([string]$stObj.lastHeartbeatUtc)
                        }
                    } catch {}
                }
                Start-Sleep -Milliseconds 300
            }
            $bgSlow.WaitForExit()
            Assert-True ($bgSlow.ExitCode -eq 0) "oscar-host-admin.ps1 slow process-once exited $($bgSlow.ExitCode)."
            Assert-True ($seenBusyHeartbeats.Count -ge 2) "Windows Host-Admin bridge did not refresh status.json lastHeartbeatUtc while busy (distinct timestamps=$($seenBusyHeartbeats.Count))."
            $slowResultDoc = [IO.File]::ReadAllText((Join-Path $haCtrl 'results\req-ps-slow.json'), $Utf8NoBom) | ConvertFrom-Json
            $slowStatusDoc = [IO.File]::ReadAllText((Join-Path $haCtrl 'status.json'), $Utf8NoBom) | ConvertFrom-Json
            Assert-True ($slowResultDoc.state -ceq 'SUCCEEDED' -and $slowResultDoc.exitCode -eq 0 -and (-not $slowStatusDoc.busy)) `
                'Windows Host-Admin bridge did not transition cleanly from busy=true to SUCCEEDED / busy=false.'

            # Now test hung action timeout (2s) -> exitCode=124, busy=false, and follow-up ups-status succeeds!
            $env:OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC = '2'
            $env:OSCAR_TEST_SETUP_MODE = 'hang'
            [IO.File]::WriteAllText((Join-Path $haCtrl 'request.json'), '{"schemaVersion":1,"requestId":"req-ps-hang","action":"archive-status","requestedBy":"admin","requestedAtUtc":"2026-12-06T00:00:10Z","params":{}}', $Utf8NoBom)
            $hangProcSw = [System.Diagnostics.Stopwatch]::StartNew()
            $hangProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $haRel 'oscar-host-admin.ps1'), 'process-once') -Wait -PassThru -WindowStyle Hidden
            $hangProcSw.Stop()
            Assert-True ($hangProc.ExitCode -eq 0 -and $hangProcSw.Elapsed.TotalSeconds -lt 12.0) `
                "oscar-host-admin.ps1 hung-action process-once failed or stalled (rc=$($hangProc.ExitCode), elapsed=$($hangProcSw.Elapsed.TotalSeconds)s)."
            $hangResultDoc = [IO.File]::ReadAllText((Join-Path $haCtrl 'results\req-ps-hang.json'), $Utf8NoBom) | ConvertFrom-Json
            $hangStatusDoc = [IO.File]::ReadAllText((Join-Path $haCtrl 'status.json'), $Utf8NoBom) | ConvertFrom-Json
            Assert-True ($hangResultDoc.state -ceq 'FAILED' -and $hangResultDoc.exitCode -eq 124 -and
                $hangResultDoc.redactedOutput.Contains('timed out after 2s') -and (-not $hangStatusDoc.busy)) `
                "Windows Host-Admin bridge did not record exitCode=124 / busy=false after action timeout: $($hangResultDoc | ConvertTo-Json -Compress)"

            $env:OSCAR_HOST_ADMIN_CMD_TIMEOUT_SEC = '15'
            $env:OSCAR_TEST_SETUP_MODE = ''
            [IO.File]::WriteAllText((Join-Path $haCtrl 'request.json'), '{"schemaVersion":1,"requestId":"req-ps-after-timeout","action":"ups-status","requestedBy":"admin","requestedAtUtc":"2026-12-06T00:00:20Z","params":{}}', $Utf8NoBom)
            $recoverProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $haRel 'oscar-host-admin.ps1'), 'process-once') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($recoverProc.ExitCode -eq 0) 'oscar-host-admin.ps1 recovery process-once exited non-zero.'
            $recoverDoc = [IO.File]::ReadAllText((Join-Path $haCtrl 'results\req-ps-after-timeout.json'), $Utf8NoBom) | ConvertFrom-Json
            Assert-True ($recoverDoc.state -ceq 'SUCCEEDED' -and $recoverDoc.exitCode -eq 0 -and $recoverDoc.redactedOutput.Contains('ONLINE')) `
                'Windows Host-Admin bridge remained wedged after child script timeout.'
        } finally {
            foreach ($ek in $savedHaEnv.Keys) {
                if ($null -eq $savedHaEnv[$ek]) {
                    Remove-Item "Env:$ek" -ErrorAction SilentlyContinue
                } else {
                    Set-Item "Env:$ek" -Value $savedHaEnv[$ek]
                }
            }
        }
    }

    # Verify Issue #234: Windows stopped-stack host-agent quiescence (ZERO docker run
    # across usb-backup, sandbox, update, and host-admin pollers when oscar is stopped),
    # sandbox TTL expiry + -TargetSandbox handling while production oscar is stopped,
    # tunnel stop-if-enabled without tunnel.env, and Stop-DeploymentOrdered sweep.
    & {
        $qWork = Join-Path $temporaryRoot 'stop-quiescence-234'
        $qBin = Join-Path $qWork 'bin'
        $qRel = Join-Path $qWork 'release'
        $qArch = Join-Path $qWork 'oscar-storage\archive'
        $qSbRt = Join-Path $qWork 'sandbox-runtime'
        $qLog = Join-Path $qWork 'docker-invocations.log'
        New-Item -ItemType Directory -Path $qBin, $qRel, $qArch, $qSbRt -Force | Out-Null

        foreach ($scriptSrcPath in @($usbBackupScript, $sandboxScript, $updateScript, $hostAdminScript, $remoteAccessScript, $setupScript)) {
            Copy-Item -LiteralPath $scriptSrcPath -Destination (Join-Path $qRel (Split-Path -Leaf $scriptSrcPath)) -Force
        }
        [IO.File]::WriteAllText((Join-Path $qRel '.env'), "OSCAR_VERSION=4.3.7`nOSCAR_ARCHIVE_DIR=$qArch`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $qRel '.env.example'), "OSCAR_VERSION=4.3.7`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $qRel 'compose.yaml'), "services:`n  oscar:`n    image: oscar:4.3.7`n", $Utf8NoBom)

        $qDockerExe = Join-Path $qBin 'docker.exe'
        Add-Type -OutputAssembly $qDockerExe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;

public static class Program {
    public static int Main(string[] args) {
        string logPath = Environment.GetEnvironmentVariable("OSCAR_MOCK_DOCKER_LOG");
        if (!string.IsNullOrEmpty(logPath)) {
            File.AppendAllText(logPath, string.Join(" ", args) + Environment.NewLine);
        }
        if (args.Length == 0) {
            return 0;
        }
        string cmd = args[0];
        if (cmd == "run") {
            return 99;
        }
        if (cmd == "ps") {
            var filters = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 1; i < args.Length - 1; i++) {
                if (args[i] == "--filter" || args[i] == "-f") {
                    filters.Add(args[i + 1]);
                }
            }
            if (filters.Contains("label=com.docker.compose.project=oscar") && filters.Contains("label=com.docker.compose.service=oscar")) {
                string cid = Environment.GetEnvironmentVariable("OSCAR_MOCK_OSCAR_CID");
                if (!string.IsNullOrEmpty(cid)) { Console.WriteLine(cid); }
                return 0;
            }
            if (filters.Contains("label=com.docker.compose.project=oscar") && filters.Contains("label=com.docker.compose.service=tunnel")) {
                string cid = Environment.GetEnvironmentVariable("OSCAR_MOCK_TUNNEL_CID");
                if (!string.IsNullOrEmpty(cid)) { Console.WriteLine(cid); }
                return 0;
            }
            if (filters.Contains("label=com.docker.compose.project=oscar-sandbox") && filters.Contains("label=com.docker.compose.service=gateway")) {
                string cid = Environment.GetEnvironmentVariable("OSCAR_MOCK_SANDBOX_GW_CID");
                if (!string.IsNullOrEmpty(cid)) { Console.WriteLine(cid); }
                return 0;
            }
            if (filters.Contains("label=com.docker.compose.project=oscar-sandbox") && filters.Contains("label=com.docker.compose.service=oscar")) {
                string cid = Environment.GetEnvironmentVariable("OSCAR_MOCK_SANDBOX_OSCAR_CID");
                if (!string.IsNullOrEmpty(cid)) { Console.WriteLine(cid); }
                return 0;
            }
            if (filters.Contains("label=com.docker.compose.project=oscar") && filters.Contains("status=running")) {
                string raw = Environment.GetEnvironmentVariable("OSCAR_MOCK_PROJECT_CIDS");
                if (!string.IsNullOrEmpty(raw)) {
                    foreach (string part in raw.Split(',')) {
                        string trimmed = part.Trim();
                        if (trimmed.Length > 0) { Console.WriteLine(trimmed); }
                    }
                }
                return 0;
            }
            return 0;
        }
        return 0;
    }
}
'@

        $savedQEnv = @{
            PATH                                 = $env:PATH
            OSCAR_MOCK_DOCKER_LOG                = $env:OSCAR_MOCK_DOCKER_LOG
            OSCAR_MOCK_OSCAR_CID                 = $env:OSCAR_MOCK_OSCAR_CID
            OSCAR_MOCK_TUNNEL_CID                = $env:OSCAR_MOCK_TUNNEL_CID
            OSCAR_MOCK_SANDBOX_GW_CID            = $env:OSCAR_MOCK_SANDBOX_GW_CID
            OSCAR_MOCK_SANDBOX_OSCAR_CID         = $env:OSCAR_MOCK_SANDBOX_OSCAR_CID
            OSCAR_MOCK_PROJECT_CIDS              = $env:OSCAR_MOCK_PROJECT_CIDS
            OSCAR_USB_BACKUP_ALLOW_NONADMIN      = $env:OSCAR_USB_BACKUP_ALLOW_NONADMIN
            OSCAR_UPDATE_ALLOW_NONADMIN          = $env:OSCAR_UPDATE_ALLOW_NONADMIN
            OSCAR_HOST_ADMIN_ALLOW_NONADMIN      = $env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN
            OSCAR_HOST_ADMIN_CONTROL_DIR         = $env:OSCAR_HOST_ADMIN_CONTROL_DIR
            OSCAR_SANDBOX_RUNTIME_DIR            = $env:OSCAR_SANDBOX_RUNTIME_DIR
            OSCAR_SANDBOX_NOW_EPOCH              = $env:OSCAR_SANDBOX_NOW_EPOCH
            OSCAR_REMOTE_ACCESS_TEST_ALLOW       = $env:OSCAR_REMOTE_ACCESS_TEST_ALLOW
            OSCAR_STOP_PROJECT_SWEEP_TEST_ALLOW  = $env:OSCAR_STOP_PROJECT_SWEEP_TEST_ALLOW
        }
        try {
            $env:PATH = "$qBin;$($savedQEnv.PATH)"
            $env:OSCAR_MOCK_DOCKER_LOG = $qLog
            $env:OSCAR_MOCK_OSCAR_CID = ''
            $env:OSCAR_MOCK_TUNNEL_CID = ''
            $env:OSCAR_MOCK_SANDBOX_GW_CID = ''
            $env:OSCAR_MOCK_SANDBOX_OSCAR_CID = ''
            $env:OSCAR_MOCK_PROJECT_CIDS = ''
            $env:OSCAR_USB_BACKUP_ALLOW_NONADMIN = '1'
            $env:OSCAR_UPDATE_ALLOW_NONADMIN = '1'
            $env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN = '1'
            Remove-Item Env:OSCAR_HOST_ADMIN_CONTROL_DIR -ErrorAction SilentlyContinue
            $env:OSCAR_SANDBOX_RUNTIME_DIR = $qSbRt

            $agentChecks = @(
                @{ Name = 'oscar-usb-backup.ps1'; Args = @('agent-tick', '-StatusOnly') },
                @{ Name = 'oscar-sandbox.ps1';    Args = @('poll-bridge') },
                @{ Name = 'oscar-update.ps1';     Args = @('poll-bridge') },
                @{ Name = 'oscar-host-admin.ps1'; Args = @('process-once') }
            )
            foreach ($ac in $agentChecks) {
                if (Test-Path -LiteralPath $qLog) { Remove-Item -LiteralPath $qLog -Force }
                $proc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList (@(
                    '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                    '-File', (Join-Path $qRel $ac.Name)) + $ac.Args) -Wait -PassThru -WindowStyle Hidden
                Assert-True ($proc.ExitCode -eq 0) "$($ac.Name) ($($ac.Args -join ' ')) exited $($proc.ExitCode) while oscar was stopped."
                $lines = @(if (Test-Path -LiteralPath $qLog) { [IO.File]::ReadAllLines($qLog) })
                Assert-True ($lines.Count -ge 1 -and (@($lines | Where-Object { $_ -match '^ps --quiet --filter label=com\.docker\.compose\.project=oscar --filter label=com\.docker\.compose\.service=oscar --filter status=running$' }).Count -ge 1)) `
                    "$($ac.Name) did not probe running oscar container via exact docker ps label/status filters: $($lines -join '; ')"
                Assert-True (@($lines | Where-Object { $_ -match '^run(\s|$)' }).Count -eq 0) `
                    "$($ac.Name) spawned an ephemeral docker run container while oscar was stopped: $($lines -join '; ')"
                Assert-True (@($lines | Where-Object { $_ -match '^compose(\s|$)' }).Count -eq 0) `
                    "$($ac.Name) invoked docker compose during idle stopped-stack poll: $($lines -join '; ')"
            }

            # Sandbox running while production oscar is stopped: -TargetSandbox exec works, expiry triggers, ZERO docker run
            $sbMetaFile = Join-Path $qSbRt 'sandbox.meta'
            [IO.File]::WriteAllText($sbMetaFile, "HTTPS_PORT=8444`nTTL_MINUTES=120`nSTARTED_EPOCH=1999990000`nEXPIRES_EPOCH=2000000000`nEXPIRES_AT=2033-05-18T03:33:20Z`n", $Utf8NoBom)
            $env:OSCAR_MOCK_SANDBOX_GW_CID = 'sb-gw-1'
            $env:OSCAR_MOCK_SANDBOX_OSCAR_CID = 'sb-oscar-1'
            $env:OSCAR_SANDBOX_NOW_EPOCH = '1999995000'
            if (Test-Path -LiteralPath $qLog) { Remove-Item -LiteralPath $qLog -Force }
            $sbActiveProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $qRel 'oscar-sandbox.ps1'), 'poll-bridge') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($sbActiveProc.ExitCode -eq 0) "oscar-sandbox.ps1 poll-bridge exited $($sbActiveProc.ExitCode) with sandbox active and prod oscar stopped."
            $sbActiveLines = @(if (Test-Path -LiteralPath $qLog) { [IO.File]::ReadAllLines($qLog) })
            Assert-True (@($sbActiveLines | Where-Object { $_ -match '^run(\s|$)' }).Count -eq 0) `
                "oscar-sandbox.ps1 spawned docker run while prod oscar was stopped and sandbox was active: $($sbActiveLines -join '; ')"
            Assert-True (@($sbActiveLines | Where-Object { $_ -match '^exec .*sb-oscar-1' }).Count -ge 1) `
                "oscar-sandbox.ps1 did not exec into active sandbox container (-TargetSandbox): $($sbActiveLines -join '; ')"

            $env:OSCAR_SANDBOX_NOW_EPOCH = '2000000100'
            if (Test-Path -LiteralPath $qLog) { Remove-Item -LiteralPath $qLog -Force }
            $sbExpProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $qRel 'oscar-sandbox.ps1'), 'poll-bridge') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($sbExpProc.ExitCode -eq 0) "oscar-sandbox.ps1 expired poll-bridge exited $($sbExpProc.ExitCode)."
            Assert-True (-not (Test-Path -LiteralPath $sbMetaFile)) 'oscar-sandbox.ps1 did not enforce TTL expiry when production oscar was stopped.'
            $sbExpLines = @(if (Test-Path -LiteralPath $qLog) { [IO.File]::ReadAllLines($qLog) })
            Assert-True (@($sbExpLines | Where-Object { $_ -match '^run(\s|$)' }).Count -eq 0) `
                "oscar-sandbox.ps1 spawned docker run while enforcing sandbox expiry with prod oscar stopped: $($sbExpLines -join '; ')"

            # oscar-remote-access.ps1 stop-if-enabled must stop running tunnel container even when tunnel.env is absent
            $env:OSCAR_MOCK_SANDBOX_GW_CID = ''
            $env:OSCAR_MOCK_SANDBOX_OSCAR_CID = ''
            $env:OSCAR_REMOTE_ACCESS_TEST_ALLOW = '1'
            $env:OSCAR_MOCK_TUNNEL_CID = 'cid-tunnel-no-env'
            if (Test-Path -LiteralPath $qLog) { Remove-Item -LiteralPath $qLog -Force }
            $raStopProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $qRel 'oscar-remote-access.ps1'), 'stop-if-enabled') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($raStopProc.ExitCode -eq 0) "oscar-remote-access.ps1 stop-if-enabled exited $($raStopProc.ExitCode)."
            $raLines = @(if (Test-Path -LiteralPath $qLog) { [IO.File]::ReadAllLines($qLog) })
            Assert-True (@($raLines | Where-Object { $_ -ceq 'stop cid-tunnel-no-env' }).Count -eq 1) `
                "oscar-remote-access.ps1 stop-if-enabled did not stop running tunnel container when tunnel.env was absent: $($raLines -join '; ')"

            # Stop-DeploymentOrdered must sweep any remaining running com.docker.compose.project=oscar containers
            $env:OSCAR_STOP_PROJECT_SWEEP_TEST_ALLOW = '1'
            $env:OSCAR_MOCK_TUNNEL_CID = 'cid-tunnel-ordered'
            $env:OSCAR_MOCK_PROJECT_CIDS = 'cid-leftover-a,cid-leftover-b'
            if (Test-Path -LiteralPath $qLog) { Remove-Item -LiteralPath $qLog -Force }
            $sweepOrder = & {
                . (Join-Path $qRel 'oscar-setup.ps1') -Command help | Out-Null
                $captured = New-Object System.Collections.Generic.List[string]
                function Invoke-Compose([string[]]$Arguments) {
                    [void]$captured.Add([string]::Join(' ', $Arguments))
                }
                Stop-DeploymentOrdered
                [string]::Join(';', $captured)
            }
            Assert-True ($sweepOrder -ceq 'stop gateway;stop oscar;stop postgres') "Stop-DeploymentOrdered altered compose stop order: $sweepOrder"
            $sweepLines = @(if (Test-Path -LiteralPath $qLog) { [IO.File]::ReadAllLines($qLog) })
            Assert-True (@($sweepLines | Where-Object { $_ -ceq 'stop cid-tunnel-ordered' }).Count -eq 1) `
                "Stop-DeploymentOrdered did not stop tunnel container via remote-access stop-if-enabled: $($sweepLines -join '; ')"
            Assert-True (@($sweepLines | Where-Object { $_ -ceq 'stop cid-leftover-a cid-leftover-b' }).Count -eq 1) `
                "Stop-DeploymentOrdered did not sweep leftover running com.docker.compose.project=oscar containers: $($sweepLines -join '; ')"
        } finally {
            foreach ($ek in $savedQEnv.Keys) {
                if ($null -eq $savedQEnv[$ek]) {
                    Remove-Item "Env:$ek" -ErrorAction SilentlyContinue
                } else {
                    Set-Item "Env:$ek" -Value $savedQEnv[$ek]
                }
            }
        }
    }

    # Issue #247: Suppress oscar-tunnel-1 orphan warning during Invoke-Compose up when Remote Access is enabled
    # without altering core service lifecycle order, failure isolation, stop quiescence, or genuine orphan warnings.
    & {
        $orphanRoot = Join-Path $temporaryRoot 'tunnel-orphan-awareness'
        $orphanRel = Join-Path $orphanRoot 'release'
        $orphanStorage = Join-Path $orphanRoot 'storage'
        $orphanRa = Join-Path $orphanStorage 'remote-access'
        New-Item -ItemType Directory -Force -Path $orphanRel, (Join-Path $orphanStorage 'archive'), (Join-Path $orphanRa 'state') | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\compose.yaml') -Destination (Join-Path $orphanRel 'compose.yaml')
        Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\compose.tunnel.yaml') -Destination (Join-Path $orphanRel 'compose.tunnel.yaml')
        Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\.env.example') -Destination (Join-Path $orphanRel '.env.example')
        Copy-Item -LiteralPath $setupScript -Destination (Join-Path $orphanRel 'oscar-setup.ps1')
        Copy-Item -LiteralPath $storageScript -Destination (Join-Path $orphanRel 'oscar-storage.ps1')
        [IO.File]::WriteAllText((Join-Path $orphanRel '.env'), "OSCAR_VERSION=4.3.8`nOSCAR_ARCHIVE_DIR=$(Join-Path $orphanStorage 'archive')`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $orphanRa 'tunnel-auth-key.txt'), '', $Utf8NoBom)
        $tunnelEnvPath = Join-Path $orphanRa 'tunnel.env'

        foreach ($probe in @(
            @{ Name = 'setup'; Script = (Join-Path $orphanRel 'oscar-setup.ps1') },
            @{ Name = 'storage'; Script = (Join-Path $orphanRel 'oscar-storage.ps1') }
        )) {
            $runProbe = {
                param([string]$ScriptPath, [string]$Mode, [string[]]$ComposeArgs)
                $captured = $null
                & {
                    if ($Mode -ceq 'setup') {
                        . $ScriptPath -Command help | Out-Null
                        function Assert-DeploymentPathsSafe {}
                        function Assert-ManagedEnvironmentBindings {}
                    } else {
                        . $ScriptPath -Command help | Out-Null
                    }
                    function Invoke-External([string]$FilePath, [string[]]$Arguments) {
                        $script:CapturedCall = @{
                            Args   = ($Arguments -join ' ')
                            RpId   = [string]$env:OSCAR_WEBAUTHN_RP_ID
                            Domain = [string]$env:TUNNEL_DOMAIN
                            Svc    = [string]$env:TUNNEL_SERVICE
                            Key    = [string]$env:TUNNEL_AUTH_KEY_FILE
                            State  = [string]$env:TUNNEL_STATE_DIR
                        }
                    }
                    Invoke-Compose $ComposeArgs
                    return $script:CapturedCall
                }
            }

            # Case A: tunnel.env absent -> compose.yaml only, no core-service suffix
            if (Test-Path -LiteralPath $tunnelEnvPath) { Remove-Item -LiteralPath $tunnelEnvPath -Force }
            $res = & $runProbe $probe.Script $probe.Name @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240')
            Assert-True (-not $res.Args.Contains('compose.tunnel.yaml') -and -not $res.Args.Contains('postgres oscar gateway') -and [string]::IsNullOrEmpty($res.RpId)) `
                "[$($probe.Name)] tunnel-absent start unexpectedly included tunnel overlay: $($res.Args)"

            # Case B: TUNNEL_ENABLED=false -> compose.yaml only
            [IO.File]::WriteAllLines($tunnelEnvPath, @(
                'TUNNEL_ENABLED=false',
                'TUNNEL_DOMAIN=hub.example.org',
                'TUNNEL_SERVICE=site-alpha',
                'TUNNEL_LOGIN_URL=https://vpn.hub.example.org',
                "TUNNEL_AUTH_KEY_FILE=$((Join-Path $orphanRa 'tunnel-auth-key.txt') -replace '\\', '/')",
                "TUNNEL_STATE_DIR=$((Join-Path $orphanRa 'state') -replace '\\', '/')"
            ), $Utf8NoBom)
            $res = & $runProbe $probe.Script $probe.Name @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240')
            Assert-True (-not $res.Args.Contains('compose.tunnel.yaml') -and -not $res.Args.Contains('postgres oscar gateway') -and [string]::IsNullOrEmpty($res.RpId)) `
                "[$($probe.Name)] tunnel-disabled start unexpectedly included tunnel overlay: $($res.Args)"

            # Case C: TUNNEL_ENABLED=true -> includes compose.tunnel.yaml, sets tunnel env vars, and targets core services only
            [IO.File]::WriteAllLines($tunnelEnvPath, @(
                'TUNNEL_ENABLED=true',
                'TUNNEL_DOMAIN=hub.example.org',
                'TUNNEL_SERVICE=site-alpha',
                'TUNNEL_LOGIN_URL=https://vpn.hub.example.org',
                "TUNNEL_AUTH_KEY_FILE=$((Join-Path $orphanRa 'tunnel-auth-key.txt') -replace '\\', '/')",
                "TUNNEL_STATE_DIR=$((Join-Path $orphanRa 'state') -replace '\\', '/')"
            ), $Utf8NoBom)
            $res = & $runProbe $probe.Script $probe.Name @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240')
            Assert-True ($res.Args.Contains('compose.tunnel.yaml') -and $res.Args.EndsWith('up --detach --no-build --pull never --wait --wait-timeout 240 postgres oscar gateway') -and $res.RpId -ceq 'hub.example.org' -and $res.Domain -ceq 'hub.example.org' -and $res.Svc -ceq 'site-alpha') `
                "[$($probe.Name)] tunnel-enabled start did not include tunnel overlay + core services: $($res.Args) (RpId=$($res.RpId), Domain=$($res.Domain), Svc=$($res.Svc))"

            # Case D: explicit single-service up (e.g., refresh-tls gateway) preserves explicit target
            $res = & $runProbe $probe.Script $probe.Name @('up', '--detach', '--force-recreate', '--no-deps', '--no-build', '--pull', 'never', '--wait', 'gateway')
            Assert-True ($res.Args.Contains('compose.tunnel.yaml') -and $res.Args.EndsWith('up --detach --force-recreate --no-deps --no-build --pull never --wait gateway') -and -not $res.Args.Contains('postgres oscar gateway')) `
                "[$($probe.Name)] tunnel-enabled single-service up altered service list: $($res.Args)"

            # Case E: non-up commands (config --images, stop gateway) stay strictly on compose.yaml
            $res = & $runProbe $probe.Script $probe.Name @('config', '--images')
            Assert-True (-not $res.Args.Contains('compose.tunnel.yaml')) "[$($probe.Name)] config --images must not include compose.tunnel.yaml: $($res.Args)"
            $res = & $runProbe $probe.Script $probe.Name @('stop', 'gateway')
            Assert-True (-not $res.Args.Contains('compose.tunnel.yaml')) "[$($probe.Name)] compose stop must not include compose.tunnel.yaml: $($res.Args)"
        }
    }

    # --------------------------------------------------------------------------
    # v4.4.0 (Gelato): Windows runtime helper, zero-idle-poll ./host-ipc/ agents,
    # post-upgrade cleanup safety, headless OSCAR-Linux cutover gates, verify-bundle
    # host-ipc/host-health allowlist, and shard-legacy-buckets / vacuumdb guards.
    # --------------------------------------------------------------------------
    & {
        $utf8NoBomV440 = New-Object Text.UTF8Encoding($false)

        # A. Pure 7-bit ASCII, no BOM, and zero cmd.exe /c across all v4.4.0 Windows runtime/agent scripts
        foreach ($strictScript in @($windowsRuntimeScript, $migrateWslScript, $hostHealthScript, $hostAdminScript, $sandboxScript, $updateScript)) {
            $sBytes = [IO.File]::ReadAllBytes($strictScript)
            Assert-True (-not ($sBytes.Length -ge 3 -and $sBytes[0] -eq 0xEF -and $sBytes[1] -eq 0xBB -and $sBytes[2] -eq 0xBF)) "$strictScript must not have a UTF-8 BOM."
            foreach ($b in $sBytes) {
                Assert-True ($b -lt 128) "$strictScript must be pure 7-bit ASCII."
            }
            $sTxt = [IO.File]::ReadAllText($strictScript)
            Assert-True (-not $sTxt.Contains('cmd.exe /c')) "$strictScript must never invoke cmd.exe /c."
        }

        # B. oscar-windows-runtime.ps1 manifest round-trip, WSL path translation, INI merge, PID lockfile
        . $windowsRuntimeScript
        $rtManifestTest = Join-Path $temporaryRoot 'v440-runtime\runtime.json'
        $defRt = Get-OscarWindowsRuntime -ManifestPath $rtManifestTest
        Assert-True ($defRt.Runtime -ceq 'docker-desktop' -and (-not $defRt.ManifestPresent)) 'Default missing runtime.json must resolve to docker-desktop.'
        $writtenRt = Write-OscarWindowsRuntime -Runtime 'wsl-native' -WslDistro 'OSCAR-Linux' -OwnerSid 'S-1-5-21-1000-2000-3000-1001' -InstallDir (Join-Path $temporaryRoot 'v440-wsl') -ManifestPath $rtManifestTest
        Assert-True ($writtenRt.ManifestPresent -and $writtenRt.Runtime -ceq 'wsl-native' -and $writtenRt.WslDistro -ceq 'OSCAR-Linux' -and $writtenRt.OwnerSid -ceq 'S-1-5-21-1000-2000-3000-1001') 'Write-OscarWindowsRuntime round-trip failed.'

        $wslSpec = Resolve-OscarDockerCommand -DockerArgs @('compose', '--env-file', 'C:\oscar\.env', '--file', 'C:\oscar\compose.yaml', 'run', '-v', 'D:\Data\dir:/mnt/data:ro', '-v', 'oscar_postgres_data:/var/lib/postgresql', 'oscar') -ManifestPath $rtManifestTest
        Assert-True ($wslSpec.IsWslNative -and $wslSpec.FilePath -match 'wsl\.exe$' -and
            ($wslSpec.Arguments -contains '/mnt/c/oscar/.env') -and
            ($wslSpec.Arguments -contains '/mnt/c/oscar/compose.yaml') -and
            ($wslSpec.Arguments -contains '/mnt/d/Data/dir:/mnt/data:ro') -and
            ($wslSpec.Arguments -contains 'oscar_postgres_data:/var/lib/postgresql')) `
            "Resolve-OscarDockerCommand failed wsl-native path translation: $($wslSpec.Arguments -join ' ')"

        # B2. Translate Windows drive-letter paths inside .env and forward caller-set Compose env vars into WSL
        $wslEnvFile = Join-Path $temporaryRoot 'v441-wsl.env'
        [IO.File]::WriteAllText($wslEnvFile, "OSCAR_VERSION=4.4.1`nOSCAR_ARCHIVE_DIR=C:\oscar\oscar-storage\archive`nOSCAR_BACKUP_DIR=..\oscar-storage\backups`n", $utf8NoBomV440)
        $savedWslEnv = @{
            TUNNEL_DOMAIN = $env:TUNNEL_DOMAIN
            TUNNEL_STATE_DIR = $env:TUNNEL_STATE_DIR
            TUNNEL_AUTH_KEY_FILE = $env:TUNNEL_AUTH_KEY_FILE
            OSCAR_SANDBOX_RUNTIME_DIR = $env:OSCAR_SANDBOX_RUNTIME_DIR
            OSCAR_SANDBOX_INITIAL_TRACK = $env:OSCAR_SANDBOX_INITIAL_TRACK
            OSCAR_SANDBOX_TTL_MINUTES = $env:OSCAR_SANDBOX_TTL_MINUTES
            OSCAR_RPM_PROXY_WATCHDOG_SECONDS = $env:OSCAR_RPM_PROXY_WATCHDOG_SECONDS
        }
        try {
            $env:TUNNEL_DOMAIN = 'hub.example.test'
            $env:TUNNEL_STATE_DIR = 'C:\oscar\oscar-storage\remote-access\state'
            $env:TUNNEL_AUTH_KEY_FILE = 'C:\oscar\oscar-storage\remote-access\tunnel-auth-key.txt'
            $env:OSCAR_SANDBOX_RUNTIME_DIR = 'C:\ProgramData\OSCAR\sandbox-runtime'
            $env:OSCAR_SANDBOX_INITIAL_TRACK = 'operator'
            $env:OSCAR_SANDBOX_TTL_MINUTES = '90'
            $env:OSCAR_RPM_PROXY_WATCHDOG_SECONDS = '45'
            $wslComposeEnvSpec = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--env-file', $wslEnvFile, '--file', 'C:\oscar\compose.yaml', 'up', '-d') -ManifestPath $rtManifestTest
            Assert-True ($wslComposeEnvSpec.IsWslNative -and
                ($wslComposeEnvSpec.Arguments -contains 'env') -and
                ($wslComposeEnvSpec.Arguments -contains 'OSCAR_ARCHIVE_DIR=/mnt/c/oscar/oscar-storage/archive') -and
                ($wslComposeEnvSpec.Arguments -contains 'OSCAR_BACKUP_DIR=../oscar-storage/backups') -and
                ($wslComposeEnvSpec.Arguments -contains 'TUNNEL_DOMAIN=hub.example.test') -and
                ($wslComposeEnvSpec.Arguments -contains 'TUNNEL_STATE_DIR=/mnt/c/oscar/oscar-storage/remote-access/state') -and
                ($wslComposeEnvSpec.Arguments -contains 'TUNNEL_AUTH_KEY_FILE=/mnt/c/oscar/oscar-storage/remote-access/tunnel-auth-key.txt') -and
                ($wslComposeEnvSpec.Arguments -contains 'OSCAR_SANDBOX_RUNTIME_DIR=/mnt/c/ProgramData/OSCAR/sandbox-runtime') -and
                ($wslComposeEnvSpec.Arguments -contains 'OSCAR_SANDBOX_INITIAL_TRACK=operator') -and
                ($wslComposeEnvSpec.Arguments -contains 'OSCAR_SANDBOX_TTL_MINUTES=90') -and
                ($wslComposeEnvSpec.Arguments -contains 'OSCAR_RPM_PROXY_WATCHDOG_SECONDS=45')) `
                "Resolve-OscarDockerCommand failed WSL compose env translation/forwarding: $($wslComposeEnvSpec.Arguments -join ' ')"
        } finally {
            foreach ($k in $savedWslEnv.Keys) {
                if ($null -eq $savedWslEnv[$k]) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue }
                else { Set-Item "Env:$k" -Value $savedWslEnv[$k] }
            }
        }

        # B3. Runtime-aware Scheduled Task principal selection: docker-desktop -> SYSTEM; wsl-native -> owning Admin S4U
        $ddPrincipalSpec = Resolve-OscarAgentTaskPrincipalSpec -ManifestPath (Join-Path $temporaryRoot 'absent-rt-manifest.json')
        Assert-True ($ddPrincipalSpec.Runtime -ceq 'docker-desktop' -and $ddPrincipalSpec.UserId -ceq 'SYSTEM' -and $ddPrincipalSpec.LogonType -ceq 'ServiceAccount') 'docker-desktop agent principal must stay SYSTEM ServiceAccount.'
        $wslPrincipalSpec = Resolve-OscarAgentTaskPrincipalSpec -ManifestPath $rtManifestTest
        Assert-True ($wslPrincipalSpec.Runtime -ceq 'wsl-native' -and $wslPrincipalSpec.LogonType -ceq 'S4U' -and $wslPrincipalSpec.RunLevel -ceq 'Highest' -and (-not [string]::IsNullOrWhiteSpace($wslPrincipalSpec.UserId)) -and $wslPrincipalSpec.UserId -cne 'SYSTEM') "wsl-native agent principal must resolve to owning non-SYSTEM Admin S4U: $($wslPrincipalSpec | ConvertTo-Json -Compress)"

        foreach ($agentTaskScript in @($hostAdminScript, $hostHealthScript, $sandboxScript, $updateScript, (Join-Path $repoRoot 'dist\release\oscar-ups.ps1'), (Join-Path $repoRoot 'dist\release\oscar-usb-backup.ps1'))) {
            $atTxt = [IO.File]::ReadAllText($agentTaskScript)
            Assert-True ($atTxt.Contains('Get-OscarAgentTaskPrincipal')) "$agentTaskScript must use Get-OscarAgentTaskPrincipal so Scheduled Tasks work under wsl-native."
        }

        $wslBuildSpec = Resolve-OscarDockerCommand -DockerArgs @('build', '--tag', 'oscar:4.4.1', '--file', 'C:\oscar\docker\oscar\Dockerfile', 'C:\oscar') -ManifestPath $rtManifestTest
        Assert-True (($wslBuildSpec.Arguments -contains '/mnt/c/oscar/docker/oscar/Dockerfile') -and ($wslBuildSpec.Arguments -contains '/mnt/c/oscar')) `
            "Resolve-OscarDockerCommand failed WSL docker build context path translation: $($wslBuildSpec.Arguments -join ' ')"

        foreach ($wiredScript in @(
            (Join-Path $repoRoot 'dist\release\oscar-remote-access.ps1'),
            (Join-Path $repoRoot 'dist\release\oscar-ups.ps1'),
            (Join-Path $repoRoot 'dist\release\oscar-rpm-proxy.ps1')
        )) {
            $wBytes = [IO.File]::ReadAllBytes($wiredScript)
            foreach ($wb in $wBytes) { Assert-True ($wb -lt 128) "$wiredScript must be pure 7-bit ASCII." }
            $wTxt = [IO.File]::ReadAllText($wiredScript)
            Assert-True ($wTxt.Contains('oscar-windows-runtime.ps1') -and $wTxt.Contains('Resolve-OscarDockerCommand')) "$wiredScript must route Docker calls via oscar-windows-runtime.ps1."
            Assert-True (-not $wTxt.Contains('cmd.exe /c')) "$wiredScript must never invoke cmd.exe /c."
        }

        $pidLockDir = Join-Path $temporaryRoot 'v440-locks'
        $prevAgentLockDir = $env:OSCAR_AGENT_LOCK_DIR
        $env:OSCAR_AGENT_LOCK_DIR = $pidLockDir
        try {
            $lk1 = Enter-OscarAgentPidLock -AgentName 'v440-test-agent'
            Assert-True ($lk1.Acquired -and (Test-Path -LiteralPath $lk1.PidFile -PathType Leaf)) 'Enter-OscarAgentPidLock failed initial acquisition.'
            Exit-OscarAgentPidLock $lk1.PidFile
            Assert-True (-not (Test-Path -LiteralPath $lk1.PidFile)) 'Exit-OscarAgentPidLock did not remove PID file.'
        } finally {
            if ($null -eq $prevAgentLockDir) { Remove-Item Env:OSCAR_AGENT_LOCK_DIR -ErrorAction SilentlyContinue }
            else { $env:OSCAR_AGENT_LOCK_DIR = $prevAgentLockDir }
        }

        # C. Zero-idle-poll ./host-ipc/ test across host-admin, sandbox, and update with compiled failing mock docker.exe
        $zeroRoot = Join-Path $temporaryRoot 'v440-zero-poll'
        $zeroBin = Join-Path $zeroRoot 'bin'
        $zeroRel = Join-Path $zeroRoot 'release'
        $zeroLog = Join-Path $zeroRoot 'docker.log'
        New-Item -ItemType Directory -Path $zeroBin, $zeroRel, `
            (Join-Path $zeroRel 'host-ipc\host-admin-control'), `
            (Join-Path $zeroRel 'host-ipc\sandbox-control'), `
            (Join-Path $zeroRel 'host-ipc\update-control\staged'), `
            (Join-Path $zeroRel 'secrets') -Force | Out-Null
        foreach ($srcFile in @($windowsRuntimeScript, $hostAdminScript, $sandboxScript, $updateScript)) {
            Copy-Item -LiteralPath $srcFile -Destination (Join-Path $zeroRel (Split-Path -Leaf $srcFile)) -Force
        }
        [IO.File]::WriteAllText((Join-Path $zeroRel '.env'), "OSCAR_VERSION=4.4.0`nOSCAR_HTTPS_PORT=443`nOSCAR_HOSTNAME=oscar.local`n", $utf8NoBomV440)
        [IO.File]::WriteAllText((Join-Path $zeroRel '.env.example'), "OSCAR_VERSION=4.4.0`n", $utf8NoBomV440)
        [IO.File]::WriteAllText((Join-Path $zeroRel 'compose.yaml'), "services:`n  oscar:`n    image: oscar:4.4.0`n", $utf8NoBomV440)

        $failDockerExe = Join-Path $zeroBin 'docker.exe'
        Add-Type -OutputAssembly $failDockerExe -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
public static class ZeroPollMockDocker {
    public static int Main(string[] args) {
        string logPath = Environment.GetEnvironmentVariable("OSCAR_ZERO_POLL_DOCKER_LOG");
        if (!string.IsNullOrEmpty(logPath)) {
            File.AppendAllText(logPath, string.Join(" ", args) + Environment.NewLine);
        }
        return 99;
    }
}
'@
        $savedZeroEnv = @{
            PATH                             = $env:PATH
            OSCAR_ZERO_POLL_DOCKER_LOG       = $env:OSCAR_ZERO_POLL_DOCKER_LOG
            OSCAR_HOST_ADMIN_ALLOW_NONADMIN  = $env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN
            OSCAR_HOST_ADMIN_SKIP_TASK       = $env:OSCAR_HOST_ADMIN_SKIP_TASK
            OSCAR_SANDBOX_ALLOW_NONADMIN     = $env:OSCAR_SANDBOX_ALLOW_NONADMIN
            OSCAR_SANDBOX_RUNTIME_DIR        = $env:OSCAR_SANDBOX_RUNTIME_DIR
            OSCAR_UPDATE_ALLOW_NONADMIN      = $env:OSCAR_UPDATE_ALLOW_NONADMIN
            OSCAR_AGENT_LOCK_DIR             = $env:OSCAR_AGENT_LOCK_DIR
            OSCAR_RUNTIME_MANIFEST_PATH      = $env:OSCAR_RUNTIME_MANIFEST_PATH
        }
        try {
            $env:PATH = "$zeroBin;$($savedZeroEnv.PATH)"
            $env:OSCAR_ZERO_POLL_DOCKER_LOG = $zeroLog
            $env:OSCAR_HOST_ADMIN_ALLOW_NONADMIN = '1'
            $env:OSCAR_HOST_ADMIN_SKIP_TASK = '1'
            $env:OSCAR_SANDBOX_ALLOW_NONADMIN = '1'
            $env:OSCAR_SANDBOX_RUNTIME_DIR = Join-Path $zeroRoot 'sandbox-runtime'
            $env:OSCAR_UPDATE_ALLOW_NONADMIN = '1'
            $env:OSCAR_AGENT_LOCK_DIR = Join-Path $zeroRoot 'locks'
            $env:OSCAR_RUNTIME_MANIFEST_PATH = Join-Path $zeroRoot 'absent-runtime.json'

            # C1: oscar-host-admin.ps1 process-once via ./host-ipc/host-admin-control -> 0 docker spawns
            if (Test-Path -LiteralPath $zeroLog) { Remove-Item -LiteralPath $zeroLog -Force }
            $pHa = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $zeroRel 'oscar-host-admin.ps1'), 'process-once') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($pHa.ExitCode -eq 0) "oscar-host-admin.ps1 process-once exited $($pHa.ExitCode) under ./host-ipc/."
            Assert-True (-not (Test-Path -LiteralPath $zeroLog)) "oscar-host-admin.ps1 spawned docker while idle on ./host-ipc/: $(if (Test-Path -LiteralPath $zeroLog) { [IO.File]::ReadAllText($zeroLog) })"
            Assert-True (Test-Path -LiteralPath (Join-Path $zeroRel 'host-ipc\host-admin-control\status.json') -PathType Leaf) 'oscar-host-admin.ps1 did not write host-ipc status.json.'

            # C2: oscar-sandbox.ps1 poll-bridge via ./host-ipc/sandbox-control -> 0 docker spawns
            if (Test-Path -LiteralPath $zeroLog) { Remove-Item -LiteralPath $zeroLog -Force }
            $pSb = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $zeroRel 'oscar-sandbox.ps1'), 'poll-bridge') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($pSb.ExitCode -eq 0) "oscar-sandbox.ps1 poll-bridge exited $($pSb.ExitCode) under ./host-ipc/."
            Assert-True (-not (Test-Path -LiteralPath $zeroLog)) "oscar-sandbox.ps1 spawned docker while idle on ./host-ipc/: $(if (Test-Path -LiteralPath $zeroLog) { [IO.File]::ReadAllText($zeroLog) })"
            Assert-True (Test-Path -LiteralPath (Join-Path $zeroRel 'host-ipc\sandbox-control\status.json') -PathType Leaf) 'oscar-sandbox.ps1 did not write host-ipc status.json.'

            # C3: oscar-update.ps1 poll-bridge via ./host-ipc/update-control -> 0 docker spawns
            if (Test-Path -LiteralPath $zeroLog) { Remove-Item -LiteralPath $zeroLog -Force }
            $pUp = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $zeroRel 'oscar-update.ps1'), 'poll-bridge') -Wait -PassThru -WindowStyle Hidden
            Assert-True ($pUp.ExitCode -eq 0) "oscar-update.ps1 poll-bridge exited $($pUp.ExitCode) under ./host-ipc/."
            Assert-True (-not (Test-Path -LiteralPath $zeroLog)) "oscar-update.ps1 spawned docker while idle on ./host-ipc/: $(if (Test-Path -LiteralPath $zeroLog) { [IO.File]::ReadAllText($zeroLog) })"
            Assert-True (Test-Path -LiteralPath (Join-Path $zeroRel 'host-ipc\update-control\status.json') -PathType Leaf) 'oscar-update.ps1 did not write host-ipc status.json.'
        } finally {
            foreach ($ek in $savedZeroEnv.Keys) {
                if ($null -eq $savedZeroEnv[$ek]) { Remove-Item "Env:$ek" -ErrorAction SilentlyContinue }
                else { Set-Item "Env:$ek" -Value $savedZeroEnv[$ek] }
            }
        }

        # D. oscar-update.ps1 post-upgrade cleanup candidate protection & usb-backup.json releaseRoot sync
        $updTokens = $null; $updErrors = $null
        $updAst = [Management.Automation.Language.Parser]::ParseFile($updateScript, [ref]$updTokens, [ref]$updErrors)
        Assert-True ($updErrors.Count -eq 0) 'oscar-update.ps1 AST parse failed.'
        $updCleanupSrc = @('Get-EnvFileValue', 'Get-KeepPriorReleasesCount', 'Test-PathEqualsOrOverlaps', 'Get-ReleaseCleanupCandidates', 'Sync-UsbBackupReleaseRoot') | ForEach-Object {
            $name = $_
            ($updAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $name }, $true) | Select-Object -First 1).Extent.Text
        }
        & {
            $Utf8NoBom = $utf8NoBomV440
            $relParent = Join-Path $temporaryRoot 'v440-cleanup-parent'
            $ScriptRoot = Join-Path $relParent 'oscar-4.4.0'
            function Write-UpdateAtomicFile([string]$Path, [string]$Content) { [IO.File]::WriteAllText($Path, $Content, $Utf8NoBom) }
            Invoke-Expression ($updCleanupSrc -join "`n")

            foreach ($d in @('oscar-4.3.7', 'oscar-4.3.8', 'oscar-4.3.9', 'oscar-4.4.0', 'oscar-storage', 'archive', 'backups', 'secrets', 'oscar-4.3.5')) {
                New-Item -ItemType Directory -Path (Join-Path $relParent $d) -Force | Out-Null
            }
            # Mark oscar-4.3.5 with .oscar-storage-root so it is protected even though its name matches a release folder.
            [IO.File]::WriteAllText((Join-Path $relParent 'oscar-4.3.5\.oscar-storage-root'), "storage`n", $utf8NoBomV440)
            [IO.File]::WriteAllText((Join-Path $relParent 'oscar-4.3.5\oscar-setup.ps1'), "# marker`n", $utf8NoBomV440)
            $baseTime = [DateTime]::UtcNow.AddDays(-10)
            $offset = 0
            foreach ($d in @('oscar-4.3.7', 'oscar-4.3.8', 'oscar-4.3.9', 'oscar-4.4.0')) {
                $p = Join-Path $relParent $d
                [IO.File]::WriteAllText((Join-Path $p 'oscar-setup.ps1'), "# setup`n", $utf8NoBomV440)
                [IO.File]::WriteAllText((Join-Path $p 'compose.yaml'), "services: {}`n", $utf8NoBomV440)
                [IO.File]::WriteAllText((Join-Path $p '.env.example'), "OSCAR_VERSION=4.4.0`n", $utf8NoBomV440)
                (Get-Item -LiteralPath $p).LastWriteTimeUtc = $baseTime.AddDays($offset)
                $offset += 2
            }
            $juncPath = Join-Path $relParent 'oscar-4.3.6'
            New-Item -ItemType Junction -Path $juncPath -Target (Join-Path $relParent 'oscar-4.3.7') | Out-Null
            try {
                $cands = Get-ReleaseCleanupCandidates -ActiveReleaseDir (Join-Path $relParent 'oscar-4.4.0') -KeepPrior 1
                $pruneNames = @($cands.PruneDirs | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object)
                $keepNames = @($cands.KeepDirs | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object)
                Assert-True (($pruneNames -join ',') -ceq 'oscar-4.3.7,oscar-4.3.8') "Unexpected release cleanup PruneDirs (must keep active + 1 prior + storage markers + junctions): $($pruneNames -join ',')"
                Assert-True (($keepNames -join ',') -ceq 'oscar-4.3.9,oscar-4.4.0') "Unexpected release cleanup KeepDirs: $($keepNames -join ',')"
            } finally {
                if (Test-Path -LiteralPath $juncPath) { [IO.Directory]::Delete($juncPath) }
            }

            $usbSyncCfg = Join-Path $temporaryRoot 'v440-sync-usb.json'
            [IO.File]::WriteAllText($usbSyncCfg, (@{ targetPath = 'R:\'; mode = 'continual'; releaseRoot = 'C:\oscar\oscar-4.3.9' } | ConvertTo-Json -Compress), $utf8NoBomV440)
            $prevUsbEnv = $env:OSCAR_USB_BACKUP_CONFIG
            $env:OSCAR_USB_BACKUP_CONFIG = $usbSyncCfg
            try {
                $syncOk = Sync-UsbBackupReleaseRoot -NewReleaseDir 'C:\oscar\oscar-4.4.0'
                Assert-True $syncOk 'Sync-UsbBackupReleaseRoot returned false.'
                $synced = ([IO.File]::ReadAllText($usbSyncCfg)) | ConvertFrom-Json
                Assert-True ($synced.releaseRoot -ceq 'C:\oscar\oscar-4.4.0') "Sync-UsbBackupReleaseRoot did not update releaseRoot: $($synced.releaseRoot)"
            } finally {
                if ($null -eq $prevUsbEnv) { Remove-Item Env:OSCAR_USB_BACKUP_CONFIG -ErrorAction SilentlyContinue }
                else { $env:OSCAR_USB_BACKUP_CONFIG = $prevUsbEnv }
            }
        }

        # E. oscar-migrate-wsl.ps1 distro inventory, pre-flight, fail-closed reclaim gates, and defense-in-depth hardenings
        . $migrateWslScript -Mode help | Out-Null
        $invTest = Get-WslDistroInventory -RawNames @('docker-desktop', 'docker-desktop-data', 'OSCAR-Linux', 'Ubuntu-24.04', 'Debian')
        Assert-True ($invTest.OscarDistroPresent -and ($invTest.DockerDesktopDistros.Count -eq 2) -and (($invTest.UserDistros -join ',') -ceq 'Ubuntu-24.04,Debian')) 'Get-WslDistroInventory did not isolate user distros from Docker Desktop / OSCAR-Linux.'

        $badPlan = Test-WslMigrationPreFlight -DistroName 'OSCAR-Linux' -TargetInstallDir (Join-Path $temporaryRoot 'wsl-plan') -LiveVolumeBytes 20GB -AvailableFreeBytes 5GB -WslVersionOverride ([pscustomobject]@{ Available = $true; VersionString = '2.4.0'; Major = 2; Minor = 4; MeetsMinimum = $true }) -InventoryOverride $invTest
        Assert-True (-not $badPlan.Passed -and $badPlan.Warnings.Count -ge 1) 'Test-WslMigrationPreFlight accepted insufficient free space or missed user-distro warning.'

        $goodPlan = Test-WslMigrationPreFlight -DistroName 'OSCAR-Linux' -TargetInstallDir (Join-Path $temporaryRoot 'wsl-plan') -LiveVolumeBytes 2GB -AvailableFreeBytes 100GB -WslVersionOverride ([pscustomobject]@{ Available = $true; VersionString = '2.4.0'; Major = 2; Minor = 4; MeetsMinimum = $true }) -InventoryOverride $invTest
        Assert-True ($goodPlan.Passed -and $goodPlan.LiveVolumeSizeMethod -ceq 'exact-du') "Test-WslMigrationPreFlight rejected valid plan: $($goodPlan.Issues -join '; ')"

        $dfUpperPlan = Test-WslMigrationPreFlight -DistroName 'OSCAR-Linux' -TargetInstallDir (Join-Path $temporaryRoot 'wsl-plan') -LiveVolumeBytes 180GB -LiveVolumeSizeMethod 'df-upper-bound' -AvailableFreeBytes 300GB -WslVersionOverride ([pscustomobject]@{ Available = $true; VersionString = '2.4.0'; Major = 2; Minor = 4; MeetsMinimum = $true }) -InventoryOverride $invTest
        Assert-True ($dfUpperPlan.Passed -and $dfUpperPlan.LiveVolumeSizeMethod -ceq 'df-upper-bound' -and $dfUpperPlan.RequiredFreeBytes -lt 250GB) "Test-WslMigrationPreFlight df-upper-bound check failed: req=$($dfUpperPlan.RequiredFreeBytes)"
        $dfUpperTight = Test-WslMigrationPreFlight -DistroName 'OSCAR-Linux' -TargetInstallDir (Join-Path $temporaryRoot 'wsl-plan') -LiveVolumeBytes 180GB -LiveVolumeSizeMethod 'df-upper-bound' -AvailableFreeBytes 100GB -WslVersionOverride ([pscustomobject]@{ Available = $true; VersionString = '2.4.0'; Major = 2; Minor = 4; MeetsMinimum = $true }) -InventoryOverride $invTest
        Assert-True (-not $dfUpperTight.Passed) 'Test-WslMigrationPreFlight df-upper-bound must fail closed when free space is below upper bound.'

        $verifiedState = [pscustomobject]@{ verified = $true }
        $unverifiedState = [pscustomobject]@{ verified = $false }
        Assert-True (-not (Test-ReclaimGateSatisfied -ConfirmToken 'WRONG' -ActiveRuntime 'wsl-native' -MigrationState $verifiedState -OscarLinuxHealthy $true).Allowed) 'Reclaim gate accepted wrong confirmation token.'
        Assert-True (-not (Test-ReclaimGateSatisfied -ConfirmToken 'RECLAIM' -ActiveRuntime 'docker-desktop' -MigrationState $verifiedState -OscarLinuxHealthy $true).Allowed) 'Reclaim gate allowed reclaim while active runtime is docker-desktop.'
        Assert-True (-not (Test-ReclaimGateSatisfied -ConfirmToken 'RECLAIM' -ActiveRuntime 'wsl-native' -MigrationState $unverifiedState -OscarLinuxHealthy $true).Allowed) 'Reclaim gate allowed reclaim with unverified migration state.'
        Assert-True (-not (Test-ReclaimGateSatisfied -ConfirmToken 'RECLAIM' -ActiveRuntime 'wsl-native' -MigrationState $verifiedState -OscarLinuxHealthy $false).Allowed) 'Reclaim gate allowed reclaim when OSCAR-Linux is unhealthy.'
        Assert-True ((Test-ReclaimGateSatisfied -ConfirmToken 'RECLAIM' -ActiveRuntime 'wsl-native' -MigrationState $verifiedState -OscarLinuxHealthy $true).Allowed) 'Reclaim gate rejected fully verified cutover state.'

        # E2. Defense-in-depth hardenings on oscar-migrate-wsl.ps1:
        # (1) [interop] enabled=false, (2) Rootfs SHA-256 + Docker GPG fingerprint pin,
        # (3) Admin-only NTFS ACL stripping inherited Users, (4) daemon.json icc=false without hosts,
        # (5) Security-only unattended-upgrades + docker apt-mark hold + -Mode patch.
        $migrateWslTxt = [IO.File]::ReadAllText($migrateWslScript)
        foreach ($secToken in @(
            "enabled=false",
            "appendWindowsPath=false",
            '[automount]',
            'options="metadata,dmask=000,fmask=111"',
            '9DC858229FC7DD38854AE2D88D81803C0EBFCD88',
            'gpg --show-keys --with-colons',
            '"icc": false',
            '/etc/apt/apt.conf.d/20auto-upgrades',
            '/etc/apt/apt.conf.d/51oscar-unattended-upgrades',
            'Unattended-Upgrade::Automatic-Reboot "false";',
            'apt-mark hold docker-ce docker-ce-cli containerd.io',
            'function Invoke-PatchOscarLinux',
            'function Invoke-CompactWslVhdx',
            "ValidateSet('plan', 'provision', 'migrate', 'compact', 'patch', 'restart-guest', 'reclaim-docker-desktop', 'rollback', 'status', 'help')"
        )) {
            Assert-True ($migrateWslTxt.Contains($secToken)) "oscar-migrate-wsl.ps1 missing security hardening token: $secToken"
        }
        Assert-True (-not ($migrateWslTxt -match '(?s)\[interop\]\s*\r?\n\s*enabled=true')) 'oscar-migrate-wsl.ps1 must disable Linux-to-Windows [interop] execution (enabled=false).'
        $daemonJsonMatch = [regex]::Match($migrateWslTxt, '(?s)/etc/docker/daemon\.json <<''EOF''(.*?)\r?\nEOF')
        Assert-True ($daemonJsonMatch.Success -and (-not ($daemonJsonMatch.Groups[1].Value -match '"hosts"\s*:'))) 'oscar-migrate-wsl.ps1 daemon.json must not configure TCP/explicit hosts (keep systemd Unix socket only).'
        Assert-True ((-not $migrateWslTxt.Contains('sparse setflag $vhdxPath 1')) -and (-not ($migrateWslTxt -match '(?m)^[^#\r\n]*--allow-unsafe')) -and (-not $migrateWslTxt.Contains('systemctl enable fstrim.timer'))) `
            'oscar-migrate-wsl.ps1 must never enable NTFS sparse flag, pass --allow-unsafe, or enable fstrim.timer.'
        $managedTasks = @(Get-OscarManagedAgentTaskNames)
        Assert-True (($managedTasks -ccontains 'OSCAR-Host-Health-Monitor') -and ($managedTasks -ccontains 'OSCAR-UpdateAgent')) `
            'Get-OscarManagedAgentTaskNames must include live canonical tasks OSCAR-Host-Health-Monitor and OSCAR-UpdateAgent.'
        $probeScriptTest = Get-VolumeEstimateProbeScript 5
        Assert-True ($probeScriptTest.Contains('EXACT:%s') -and $probeScriptTest.Contains('DF_UPPER:%s')) `
            'Get-VolumeEstimateProbeScript did not emit expected EXACT/DF_UPPER probe script.'
        Assert-True ($migrateWslTxt.Contains("'-s'") -and (-not $migrateWslTxt.Contains("'-c', `$probeSh"))) `
            'Get-DockerDesktopLiveVolumeEstimate must stream its probe over stdin sh -s rather than double-quoted -c argv.'
        Assert-True ($migrateWslTxt.Contains('Reset-WslVmIfIdleAfterCutover') -and $migrateWslTxt.Contains('Wait-WslDockerEngineReady')) `
            'oscar-migrate-wsl.ps1 must cleanly reset an idle WSL 2 VM after Docker Desktop quiescence and wait for dockerd readiness before compose up.'
        Assert-True ($migrateWslTxt.Contains('systemctl mask --now wsl-pro.service') -and
            $migrateWslTxt.Contains('Start-OscarWslKeepalive') -and
            $migrateWslTxt.Contains('Stop-OscarWslKeepalive')) `
            'oscar-migrate-wsl.ps1 must mask wsl-pro.service and coordinate Start/Stop-OscarWslKeepalive across cutover, compaction, and rollback.'
        $runtimeHelperTxt = [IO.File]::ReadAllText($windowsRuntimeScript)
        Assert-True ($runtimeHelperTxt.Contains('function Start-OscarWslKeepalive') -and
            $runtimeHelperTxt.Contains('function Stop-OscarWslKeepalive') -and
            $runtimeHelperTxt.Contains('oscar-wsl-keepalive')) `
            'oscar-windows-runtime.ps1 must export Start/Stop-OscarWslKeepalive helpers scoped strictly to oscar-wsl-keepalive.'
        $hostPrepTxtV442 = [IO.File]::ReadAllText($hostPrepScript)
        Assert-True ($hostPrepTxtV442.Contains("vmIdleTimeout") -and
            $hostPrepTxtV442.Contains('ExecutionTimeLimit ([TimeSpan]::Zero)') -and
            $hostPrepTxtV442.Contains('Start-OscarWslKeepalive')) `
            'configure-windows-host.ps1 must set vmIdleTimeout=-1, unlimited OSCAR-WSL-BootStart ExecutionTimeLimit, and start the keepalive task on apply.'
        $setupTxtV442 = [IO.File]::ReadAllText($setupScript)
        Assert-True ($setupTxtV442.Contains('Start-OscarWslKeepalive') -and $setupTxtV442.Contains('Stop-OscarWslKeepalive')) `
            'oscar-setup.ps1 must wire Start-OscarWslKeepalive and Stop-OscarWslKeepalive into lifecycle commands.'
        Assert-True ($setupTxtV442.Contains('Invoke-SetupDefragmentWslKernel') -and
            $setupTxtV442.Contains('Sync-SetupWslGuestMemoryMaintenance') -and
            $setupTxtV442.Contains('oscar-wsl-mem-maintenance.timer') -and
            $setupTxtV442.Contains('$cmd.IsWslNative -and $LASTEXITCODE -eq -1')) `
            'oscar-setup.ps1 must compact WSL memory around upgrade image operations, sync the 15-min in-VM timer, and retry transient -1 WSL probe timeouts once.'
        Assert-True ($migrateWslTxt.Contains('oscar-wsl-mem-maintenance.timer') -and
            $migrateWslTxt.Contains('vm.min_free_kbytes=131072') -and
            $hostPrepTxtV442.Contains('function Ensure-WslGuestMemoryTimer') -and
            $hostPrepTxtV442.Contains('oscar-wsl-mem-maintenance.timer')) `
            'oscar-migrate-wsl.ps1 and configure-windows-host.ps1 must configure vm.min_free_kbytes=131072 and the 15-min in-VM oscar-wsl-mem-maintenance.timer.'
        Assert-True ($setupTxtV442.Contains('prune-after-upgrade') -and $setupTxtV442.Contains('OSCAR_UPDATE_MANAGED')) `
            'oscar-setup.ps1 upgrade must invoke oscar-update.ps1 prune-after-upgrade on direct CLI upgrades.'
        $updTxtV442 = [IO.File]::ReadAllText($updateScript)
        Assert-True ($updTxtV442.Contains("'prune-after-upgrade'") -and $updTxtV442.Contains('OSCAR_UPDATE_MANAGED')) `
            'oscar-update.ps1 must expose prune-after-upgrade and set OSCAR_UPDATE_MANAGED around oscar-setup.ps1 upgrade.'
        Assert-True ($updTxtV442.Contains("'--entrypoint', 'find'") -and (-not $updTxtV442.Contains('ROLLBACK_PRESENT')) -and $updTxtV442.Contains("'--reserved-space'") -and $updTxtV442.Contains("'until=24h'") -and $updTxtV442.Contains("'dangling=true'")) `
            'oscar-update.ps1 must use shell-free --entrypoint find for the PostgreSQL rollback guard and enforce immediate dangling prune plus 4GB-capped BuildKit cache pruning.'
        Assert-True ((ConvertTo-UnsignedDword ([int]-1)) -eq [uint32]::MaxValue) `
            'ConvertTo-UnsignedDword must convert signed REG_DWORD -1 (0xFFFFFFFF) without throwing on Windows PowerShell 5.1.'
        Assert-True ((ConvertTo-UnsignedDword ([int]3600)) -eq [uint32]3600) `
            'ConvertTo-UnsignedDword must preserve positive DWORD values.'

        # E3. Explicit operator-only -Mode compact safety gates (confirmation token, VHDX presence, fail-closed UPS/battery AC-power gate)
        Assert-True (-not (Test-CompactVhdxGateSatisfied -ConfirmToken 'WRONG' -VhdxPath 'C:\ProgramData\OSCAR\wsl\OSCAR-Linux\ext4.vhdx' -OnBatteryOverride $false).Allowed) 'Compact gate accepted wrong confirmation token.'
        Assert-True (-not (Test-CompactVhdxGateSatisfied -ConfirmToken 'COMPACT' -VhdxPath '' -OnBatteryOverride $false).Allowed) 'Compact gate allowed empty VHDX path.'
        Assert-True (-not (Test-CompactVhdxGateSatisfied -ConfirmToken 'COMPACT' -VhdxPath 'C:\ProgramData\OSCAR\wsl\OSCAR-Linux\ext4.vhdx' -OnBatteryOverride $true).Allowed) 'Compact gate allowed compaction while on battery.'
        Assert-True (-not (Test-CompactVhdxGateSatisfied -ConfirmToken 'COMPACT' -VhdxPath 'C:\ProgramData\OSCAR\wsl\OSCAR-Linux\ext4.vhdx' -UpsStatusObject ([pscustomobject]@{ configured = $true; available = $true; onBattery = $true; status = 'ON_BATTERY' })).Allowed) 'Compact gate allowed compaction when UPS reports ON_BATTERY.'
        Assert-True (-not (Test-CompactVhdxGateSatisfied -ConfirmToken 'COMPACT' -VhdxPath 'C:\ProgramData\OSCAR\wsl\OSCAR-Linux\ext4.vhdx' -UpsStatusObject ([pscustomobject]@{ configured = $true; available = $false; onBattery = $false; status = 'UNKNOWN' })).Allowed) 'Compact gate did not fail closed when configured UPS telemetry is unavailable.'
        Assert-True ((Test-CompactVhdxGateSatisfied -ConfirmToken 'COMPACT' -VhdxPath 'C:\ProgramData\OSCAR\wsl\OSCAR-Linux\ext4.vhdx' -UpsStatusObject ([pscustomobject]@{ configured = $true; available = $true; onBattery = $false; lowBattery = $false; shutdownInProgress = $false; status = 'ONLINE' })).Allowed) 'Compact gate rejected valid AC-powered confirmation.'

        # Behavioral test: PS 5.1 byte[] SHA256SUMS decoding + Parse-UbuntuWslSha256Sums & Assert-FileSha256Match
        $sampleSums = @"
1111111111111111111111111111111111111111111111111111111111111111 *ubuntu-noble-wsl-arm64-24.04lts.rootfs.tar.gz
aAbBcCdDeEfF00112233445566778899aAbBcCdDeEfF00112233445566778899 *ubuntu-noble-wsl-amd64-24.04lts.rootfs.tar.gz
"@
        $sampleSumsBytes = $utf8NoBomV440.GetBytes($sampleSums)
        $decodedSumsFromBytes = Convert-WebResponseContentToUtf8Text $sampleSumsBytes
        Assert-True ((Parse-UbuntuWslSha256Sums -SumsContent $decodedSumsFromBytes) -ceq 'aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899') 'Convert-WebResponseContentToUtf8Text failed decoding PS 5.1 byte[] SHA256SUMS payload.'
        $parsedSum = Parse-UbuntuWslSha256Sums -SumsContent $sampleSums
        Assert-True ($parsedSum -ceq 'aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899') "Parse-UbuntuWslSha256Sums returned unexpected hash: $parsedSum"
        $missingSumThrew = $false
        try { [void](Parse-UbuntuWslSha256Sums -SumsContent "1111111111111111111111111111111111111111111111111111111111111111 *other.tar.gz") } catch { $missingSumThrew = $true }
        Assert-True $missingSumThrew 'Parse-UbuntuWslSha256Sums did not fail closed when expected filename was absent.'

        $rootfsTestFile = Join-Path $temporaryRoot 'v440-rootfs-test.tar.gz'
        [IO.File]::WriteAllText($rootfsTestFile, "oscar-rootfs-integrity-test`n", $utf8NoBomV440)
        $goodRootfsSha = (Get-FileHash -LiteralPath $rootfsTestFile -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-True ((Assert-FileSha256Match -FilePath $rootfsTestFile -ExpectedSha256 $goodRootfsSha.ToUpperInvariant() -Label 'test-rootfs') -ceq $goodRootfsSha) 'Assert-FileSha256Match failed on matching SHA-256.'
        Assert-True ((Resolve-UbuntuRootfsTarball -ExplicitPath $rootfsTestFile -ExpectedSha256 $goodRootfsSha) -ceq [IO.Path]::GetFullPath($rootfsTestFile)) 'Resolve-UbuntuRootfsTarball failed on valid local tarball + matching SHA-256.'
        $wrongShaThrew = $false
        try { [void](Resolve-UbuntuRootfsTarball -ExplicitPath $rootfsTestFile -ExpectedSha256 ('0' * 64)) } catch { $wrongShaThrew = $true }
        Assert-True $wrongShaThrew 'Resolve-UbuntuRootfsTarball did not fail closed on SHA-256 mismatch.'
        $badFmtThrew = $false
        try { [void](Assert-FileSha256Match -FilePath $rootfsTestFile -ExpectedSha256 'not-a-sha256') } catch { $badFmtThrew = $true }
        Assert-True $badFmtThrew 'Assert-FileSha256Match accepted a non-64-hex SHA-256 string.'

        # Behavioral test: Protect-AdminOnlyPath strips inherited BUILTIN\Users (S-1-5-32-545) ACEs from both directories and files
        $aclTestDir = Join-Path $temporaryRoot 'v440-admin-only-wsl'
        $aclTestFile = Join-Path $aclTestDir 'wsl-migration-state.json'
        New-Item -ItemType Directory -Path $aclTestDir -Force | Out-Null
        [IO.File]::WriteAllText($aclTestFile, "{}`n", $utf8NoBomV440)
        $usersSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
        $seedDirAcl = Get-Acl -LiteralPath $aclTestDir
        $seedDirAcl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
            $usersSid,
            [Security.AccessControl.FileSystemRights]::ReadAndExecute,
            [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow)))
        Set-Acl -LiteralPath $aclTestDir -AclObject $seedDirAcl

        Protect-AdminOnlyPath -TargetPath $aclTestDir -IsDirectory $true
        Protect-AdminOnlyPath -TargetPath $aclTestFile -IsDirectory $false
        $curTestSid = ([Security.Principal.WindowsIdentity]::GetCurrent()).User.Value
        $allowedAdminSids = @('S-1-5-18', 'S-1-5-32-544', $curTestSid)
        foreach ($protectedTarget in @($aclTestDir, $aclTestFile)) {
            $verifiedAcl = Get-Acl -LiteralPath $protectedTarget
            Assert-True $verifiedAcl.AreAccessRulesProtected "Protect-AdminOnlyPath left ACL inheritance enabled on $protectedTarget"
            $allowRules = @($verifiedAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow })
            Assert-True ($allowRules.Count -ge 2) "Protect-AdminOnlyPath left fewer than 2 Allow ACEs on $protectedTarget"
            foreach ($ar in $allowRules) {
                Assert-True ($allowedAdminSids -ccontains $ar.IdentityReference.Value) "Protect-AdminOnlyPath left unexpected principal '$($ar.IdentityReference.Value)' on $protectedTarget"
                Assert-True ($ar.IdentityReference.Value -cne 'S-1-5-32-545') "Protect-AdminOnlyPath did not strip BUILTIN\Users (S-1-5-32-545) from $protectedTarget"
            }
        }

        # F. verify-bundle.ps1 allows post-init host-health/ and host-ipc/ runtime files on disk while rejecting them in SHA256SUMS
        $vbRoot = Join-Path $temporaryRoot 'v440-verify-bundle'
        New-Item -ItemType Directory -Path $vbRoot, (Join-Path $vbRoot 'host-health'), (Join-Path $vbRoot 'host-ipc\usb-backup-control') -Force | Out-Null
        Copy-Item -LiteralPath $verifyScript -Destination (Join-Path $vbRoot 'verify-bundle.ps1') -Force
        [IO.File]::WriteAllText((Join-Path $vbRoot 'payload.txt'), "ok`n", $utf8NoBomV440)
        Write-TestManifest $vbRoot
        [IO.File]::WriteAllText((Join-Path $vbRoot 'host-health\status.json'), "{}`n", $utf8NoBomV440)
        [IO.File]::WriteAllText((Join-Path $vbRoot 'host-ipc\usb-backup-control\status.json'), "{}`n", $utf8NoBomV440)
        Assert-True ((Invoke-Verifier $vbRoot) -eq 0) 'verify-bundle.ps1 rejected post-init host-health/ or host-ipc/ runtime files.'
        $badSha = (Get-FileHash -LiteralPath (Join-Path $vbRoot 'host-ipc\usb-backup-control\status.json') -Algorithm SHA256).Hash.ToLowerInvariant()
        [IO.File]::AppendAllText((Join-Path $vbRoot 'SHA256SUMS'), "$badSha *host-ipc/usb-backup-control/status.json`n", $utf8NoBomV440)
        Assert-True ((Invoke-Verifier $vbRoot) -ne 0) 'verify-bundle.ps1 accepted a reserved host-ipc/ path declared inside SHA256SUMS.'

        # G. oscar-storage.ps1 v4.4.0 guards (post-restore vacuumdb + shard-legacy-buckets)
        $storageTxtV440 = [IO.File]::ReadAllText($storageScript)
        foreach ($tok in @('Invoke-PostRestorePostgresAnalyze', 'vacuumdb --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2', 'Invoke-ShardLegacyBuckets', 'shard-legacy-buckets')) {
            Assert-True ($storageTxtV440.Contains($tok)) "oscar-storage.ps1 missing v4.4.0 feature token: $tok"
        }

        # H. v4.4.3 guards (ORNL/oscar#271 VHDX storage reality, wait-for-idle queue, indefinite triggers, no -cnewer)
        $runtimeTxt443 = [IO.File]::ReadAllText($windowsRuntimeScript)
        foreach ($tok in @('Ext4UsedBytes', 'Ext4TotalBytes', 'Remove-StaleVhdxPendingMarker', 'df -P -k', '-TimeoutMs 8000', '-TimeoutMs 12000', '$runningRes.TimedOut', '$dfRes.TimedOut')) {
            Assert-True ($runtimeTxt443.Contains($tok)) "oscar-windows-runtime.ps1 missing v4.4.3/VHDX-resilience token: $tok"
        }
        $healthTxt443 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-host-health.ps1'))
        foreach ($tok in @('wslVhdxExt4UsedBytes', 'wslVhdxSlackBytes', 'Carry forward recent (<60 min) WSL ext4/inode telemetry')) {
            Assert-True ($healthTxt443.Contains($tok)) "oscar-host-health.ps1 missing v4.4.3/VHDX-resilience token: $tok"
        }
        $migrateTxt443 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-migrate-wsl.ps1'))
        foreach ($tok in @('$WaitForIdleSeconds', '$CancelFile', '$ProgressFile', 'Test-CompactCancelRequested', 'Write-CompactProgressState', 'WAITING_FOR_IDLE', 'Get-OscarWslOwnerAccountSummary', 'Write-OscarWslOwnerAccountSecurityNotice')) {
            Assert-True ($migrateTxt443.Contains($tok)) "oscar-migrate-wsl.ps1 missing v4.4.3 token: $tok"
        }
        $localOwner = Get-OscarWslOwnerAccountSummary -AccountName 'WINHOST\oscar-svc' -SidValue 'S-1-5-21-1-2-3-1001'
        Assert-True (-not $localOwner.IsCloudInteractive -and $localOwner.AccountName -ceq 'WINHOST\oscar-svc') 'Local admin service account must not trigger cloud-interactive warning.'
        $cloudOwner = Get-OscarWslOwnerAccountSummary -AccountName 'MicrosoftAccount\user@example.com' -SidValue 'S-1-5-21-1-2-3-1002'
        Assert-True ($cloudOwner.IsCloudInteractive) 'MicrosoftAccount login must trigger cloud-interactive account warning.'
        $aadOwner = Get-OscarWslOwnerAccountSummary -AccountName 'AzureAD\Operator' -SidValue 'S-1-5-21-1-2-3-1003'
        Assert-True ($aadOwner.IsCloudInteractive) 'AzureAD login must trigger cloud-interactive account warning.'
        $cfgWinTxt443 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\configure-windows-host.ps1'))
        foreach ($tok in @('Test-WslNativeOwnerAccount', 'Test-WslNativeGuestPatchPosture', 'wsl-native-owner-account', 'wsl-native-guest-patching')) {
            Assert-True ($cfgWinTxt443.Contains($tok)) "configure-windows-host.ps1 missing v4.4.3 token: $tok"
        }
        $hostAdminTxt443 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-host-admin.ps1'))
        foreach ($tok in @("'wsl-vhdx-compact'", 'waitForIdleSeconds', 'cancel-', 'CANCELLED', 'WAITING_FOR_IDLE')) {
            Assert-True ($hostAdminTxt443.Contains($tok)) "oscar-host-admin.ps1 missing v4.4.3 token: $tok"
        }
        # Ban hardcoded 10-year scheduled task repetition caps across all release PowerShell scripts
        foreach ($psFile in @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'dist\release') -Filter '*.ps1' -File)) {
            $txt = [IO.File]::ReadAllText($psFile.FullName)
            Assert-True (-not $txt.Contains('New-TimeSpan -Days 3650')) "$($psFile.Name) must omit -RepetitionDuration instead of hardcoding a 3650-day cap."
        }
        $usbPs1Txt443 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-usb-backup.ps1'))
        Assert-True (-not $usbPs1Txt443.Contains('-cnewer')) 'oscar-usb-backup.ps1 must use -newer (not -cnewer) for immutable roots to prevent 5M-file rescans after WSL migration/restore.'

        # I. v4.4.4 guards (ORNL/oscar#277 single-pass streaming backup/verify, tar-validate.c, allowlisted journal confirm)
        foreach ($tok in @('Write-DailyJournalExtractAllowlist', 'Complete-NewBackupAcceptance', '-AcceptPreverified', '--expected-sha256', '--extract-allowlist', '--extract-dir', 'docker/oscar/tar-validate.c')) {
            Assert-True ($storageTxtV440.Contains($tok)) "oscar-storage.ps1 missing v4.4.4 streaming token: $tok"
        }
        $tarValidateSource = Join-Path $repoRoot 'dist\release\docker\oscar\tar-validate.c'
        Assert-True (Test-Path -LiteralPath $tarValidateSource) 'dist\release\docker\oscar\tar-validate.c is missing.'

        # J. v4.4.5 guards (ORNL/oscar#274 Windows GUI Maintenance Utility, S4U Broker, SLDF_RUNAS_USER shortcut,
        # additive WSL guest maintenance telemetry, restart-guest mode, and queued WAITING_FOR_BACKUP / Cancel Wait UX)
        $maintGuiScript = Join-Path $repoRoot 'dist\release\oscar-maintenance-gui.ps1'
        Assert-True (Test-Path -LiteralPath $maintGuiScript -PathType Leaf) 'dist\release\oscar-maintenance-gui.ps1 is missing.'
        foreach ($psFile in @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'dist\release') -Filter '*.ps1' -File)) {
            $rawBytes = [IO.File]::ReadAllBytes($psFile.FullName)
            $nonAscii = @($rawBytes | Where-Object { $_ -gt 127 })
            Assert-True ($nonAscii.Count -eq 0) "$($psFile.Name) must be pure 7-bit ASCII for Windows PowerShell 5.1 (found $($nonAscii.Count) non-ASCII byte(s))."
            $parseErrors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($psFile.FullName, [ref]$null, [ref]$parseErrors)
            Assert-True ($null -eq $parseErrors -or $parseErrors.Count -eq 0) "$($psFile.Name) has PowerShell syntax error(s): $($parseErrors | Out-String)"
        }

        $hostHealthTxt445 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-host-health.ps1'))
        foreach ($tok in @('wslGuestRebootRequired', 'wslGuestPendingSecurityUpdates', 'wslGuestLastPatchedAt')) {
            Assert-True ($hostHealthTxt445.Contains($tok)) "oscar-host-health.ps1 missing v4.4.5 guest maintenance field: $tok"
        }
        $migrateTxt445 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-migrate-wsl.ps1'))
        foreach ($tok in @("'restart-guest'", 'OSCAR-Maintenance-Worker', 'Install-OscarMaintenanceWorkerTask', 'Install-OscarMaintenanceShortcut', 'last-patched-at', 'pending-security-updates')) {
            Assert-True ($migrateTxt445.Contains($tok)) "oscar-migrate-wsl.ps1 missing v4.4.5 token: $tok"
        }
        $updateTxt445 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-update.ps1'))
        foreach ($tok in @('WAITING_FOR_BACKUP', 'CANCELLED', 'cancel-wait.json', 'WaitForBackupSeconds', 'OSCAR_UPDATE_SIMULATE_BUSY_FILE')) {
            Assert-True ($updateTxt445.Contains($tok)) "oscar-update.ps1 missing v4.4.5 wait-for-backup token: $tok"
        }
        $setupTxt445 = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-setup.ps1'))
        foreach ($tok in @('WaitForBackupSeconds', 'Wait-OscarActiveBackupsBeforeUpgrade', 'Install-OscarMaintenanceShortcut')) {
            Assert-True ($setupTxt445.Contains($tok)) "oscar-setup.ps1 missing v4.4.5 token: $tok"
        }

        # Functional test: oscar-maintenance-gui.ps1 -StatusJson, Start Menu SLDF_RUNAS_USER shortcut bit (0x20 at 0x15),
        # S4U Broker queue/worker dry-run + offline .deb/.zip staging + audit.jsonl + non-allowlisted action rejection.
        $maintTestRoot = Join-Path $temporaryRoot 'v445-maint-gui'
        $maintRelDir = Join-Path $maintTestRoot 'release'
        $maintQueueDir = Join-Path $maintTestRoot 'queue'
        $maintLnkPath = Join-Path $maintTestRoot 'StartMenu\OSCAR Maintenance Utility.lnk'
        $maintDebSrc = Join-Path $maintTestRoot 'offline-debs'
        $maintZipSrc = Join-Path $maintTestRoot 'offline-zip\oscar-4.4.5.zip'
        New-Item -ItemType Directory -Path $maintRelDir, $maintDebSrc, (Split-Path -Parent $maintZipSrc) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\oscar-windows-runtime.ps1') -Destination $maintRelDir -Force
        Copy-Item -LiteralPath $maintGuiScript -Destination $maintRelDir -Force
        Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\oscar-update.ps1') -Destination $maintRelDir -Force
        [IO.File]::WriteAllText((Join-Path $maintRelDir '.env'), "OSCAR_VERSION=4.4.5`nOSCAR_DEPLOYMENT_ID=test-win-wait-01`nOSCAR_BACKUP_MODE=disabled`n", (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $maintDebSrc 'docker-ce_test.deb'), 'dummy-deb', (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText($maintZipSrc, 'dummy-zip', (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText("$maintZipSrc.sig", 'dummy-sig', (New-Object System.Text.UTF8Encoding($false)))

        $prevMaintQueue = $env:OSCAR_MAINTENANCE_QUEUE_DIR
        $prevMaintLnk = $env:OSCAR_MAINTENANCE_SHORTCUT_PATH
        $prevMaintSkipTask = $env:OSCAR_MAINTENANCE_SKIP_TASK
        try {
            $env:OSCAR_MAINTENANCE_QUEUE_DIR = $maintQueueDir
            $env:OSCAR_MAINTENANCE_SHORTCUT_PATH = $maintLnkPath
            $env:OSCAR_MAINTENANCE_SKIP_TASK = '1'

            $statusRaw = & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $maintRelDir 'oscar-maintenance-gui.ps1') -StatusJson -NoElevate
            Assert-True ($LASTEXITCODE -eq 0) "oscar-maintenance-gui.ps1 -StatusJson failed (exit $LASTEXITCODE)."
            $statusObj = ($statusRaw -join "`n") | ConvertFrom-Json
            Assert-True ($statusObj.version -eq '4.4.5') "Expected maintenance status version 4.4.5, got $($statusObj.version)."
            Assert-True ($statusObj.PSObject.Properties.Name -contains 'wslGuestRebootRequired') 'StatusJson missing wslGuestRebootRequired.'
            Assert-True ($statusObj.PSObject.Properties.Name -contains 'executionMode') 'StatusJson missing executionMode.'

            # Verify Start Menu shortcut sets SLDF_RUNAS_USER bit 0x20 at offset 0x15
            & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $maintRelDir 'oscar-maintenance-gui.ps1') -InstallShortcut -NoElevate | Out-Null
            Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $maintLnkPath -PathType Leaf)) 'InstallShortcut did not create .lnk file.'
            $lnkBytes = [IO.File]::ReadAllBytes($maintLnkPath)
            Assert-True ($lnkBytes.Length -gt 0x15 -and (($lnkBytes[0x15] -band 0x20) -eq 0x20)) 'Maintenance .lnk is missing SLDF_RUNAS_USER (0x20 at offset 0x15).'

            # Verify S4U Broker dry-run submission + offline .deb & .zip staging + worker execution + audit.jsonl
            $patchParams = (@{ includeDocker = $true; dockerDebDir = $maintDebSrc; fromZip = $maintZipSrc } | ConvertTo-Json -Compress)
            $patchParamsB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($patchParams))
            $subOut = & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $maintRelDir 'oscar-maintenance-gui.ps1') -DispatchAction patch -ActionParamsBase64 $patchParamsB64 -DryRun -NoElevate
            Assert-True ($LASTEXITCODE -eq 0) "Broker dry-run patch submission failed: $($subOut -join ' ')"
            $subObj = ($subOut -join "`n") | ConvertFrom-Json
            Assert-True (-not [string]::IsNullOrWhiteSpace($subObj.RequestId)) 'Broker submission did not return RequestId.'
            $stagedDeb = Join-Path $maintQueueDir ("staging\" + $subObj.RequestId + "\debs\docker-ce_test.deb")
            $stagedZip = Join-Path $maintQueueDir ("staging\" + $subObj.RequestId + "\bundle\oscar-4.4.5.zip")
            $stagedSig = "$stagedZip.sig"
            Assert-True (Test-Path -LiteralPath $stagedDeb -PathType Leaf) "Broker did not stage offline .deb into admin queue staging: $stagedDeb"
            Assert-True ((Test-Path -LiteralPath $stagedZip -PathType Leaf) -and (Test-Path -LiteralPath $stagedSig -PathType Leaf)) "Broker did not stage offline .zip + .sig into admin queue staging: $stagedZip"

            # Inject a non-allowlisted evil request directly into requests/ to verify worker rejects it cleanly
            $evilId = [Guid]::NewGuid().ToString('D')
            $evilReqPath = Join-Path $maintQueueDir "requests\$evilId.json"
            $evilJson = (@{ schemaVersion = 1; requestId = $evilId; action = 'arbitrary-shell'; params = @{}; submittedByAccount = 'TEST\Admin'; submittedBySid = 'S-1-5-21-1-2-3-500' } | ConvertTo-Json -Compress)
            [IO.File]::WriteAllText($evilReqPath, $evilJson, (New-Object System.Text.UTF8Encoding($false)))

            & powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $maintRelDir 'oscar-maintenance-gui.ps1') -WorkerProcessQueue -DryRun -NoElevate | Out-Null
            Assert-True ($LASTEXITCODE -eq 0) "Broker worker -WorkerProcessQueue -DryRun failed (exit $LASTEXITCODE)."

            $goodRes = ([IO.File]::ReadAllText((Join-Path $maintQueueDir "results\$($subObj.RequestId).json"))) | ConvertFrom-Json
            Assert-True ($goodRes.status -eq 'COMPLETED' -and $goodRes.exitCode -eq 0) "Expected good broker result COMPLETED/0, got $($goodRes | ConvertTo-Json -Compress)."
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $maintQueueDir "staging\$($subObj.RequestId)"))) 'Worker did not clean up per-request staging directory after execution.'

            $evilRes = ([IO.File]::ReadAllText((Join-Path $maintQueueDir "results\$evilId.json"))) | ConvertFrom-Json
            Assert-True ($evilRes.status -eq 'FAILED' -and $evilRes.summary -like '*non-allowlisted*') "Worker failed to reject non-allowlisted action: $($evilRes | ConvertTo-Json -Compress)."

            $auditFile = Join-Path $maintQueueDir 'audit.jsonl'
            Assert-True (Test-Path -LiteralPath $auditFile -PathType Leaf) 'Broker worker did not write audit.jsonl.'
            $auditLines = @([IO.File]::ReadAllLines($auditFile) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            Assert-True ($auditLines.Count -ge 2) "Expected >= 2 audit records in audit.jsonl, found $($auditLines.Count)."

            # Functional test: oscar-update.ps1 WAITING_FOR_BACKUP + cancel-wait.json -> CANCELLED
            $updIpc = Join-Path $maintRelDir 'host-ipc\update-control'
            New-Item -ItemType Directory -Path $updIpc -Force | Out-Null
            $busyFile = Join-Path $maintTestRoot 'win-backup.busy'
            [IO.File]::WriteAllText($busyFile, "active`n", (New-Object System.Text.UTF8Encoding($false)))
            $prevUpdBusy = $env:OSCAR_UPDATE_SIMULATE_BUSY_FILE
            $prevUpdPoll = $env:OSCAR_UPDATE_WAIT_POLL_SECONDS
            $prevUpdCtrl = $env:OSCAR_UPDATE_CONTROL_DIR
            try {
                $env:OSCAR_UPDATE_SIMULATE_BUSY_FILE = $busyFile
                $env:OSCAR_UPDATE_WAIT_POLL_SECONDS = '1'
                $env:OSCAR_UPDATE_CONTROL_DIR = $updIpc
                $updProc = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $maintRelDir 'oscar-update.ps1'), 'apply', '-Version', '4.4.5', '-WaitForBackupSeconds', '30') -PassThru -WindowStyle Hidden
                $sawWait = $false
                for ($wi = 0; $wi -lt 40; $wi++) {
                    Start-Sleep -Milliseconds 250
                    $stPath = Join-Path $updIpc 'status.json'
                    if (Test-Path -LiteralPath $stPath -PathType Leaf) {
                        $stTxt = [IO.File]::ReadAllText($stPath)
                        if ($stTxt -like '*"WAITING_FOR_BACKUP"*') {
                            $sawWait = $true
                            [IO.File]::WriteAllText((Join-Path $updIpc 'cancel-wait.json'), '{"requestId":"active","requestedBy":"test-admin"}', (New-Object System.Text.UTF8Encoding($false)))
                            break
                        }
                    }
                }
                Assert-True $sawWait 'oscar-update.ps1 did not enter WAITING_FOR_BACKUP while busy marker was present.'
                $exited = $updProc.WaitForExit(15000)
                Assert-True ($exited -and $updProc.ExitCode -eq 130) "oscar-update.ps1 did not exit with cancellation code 130 after cancel-wait.json (exited=$exited code=$($updProc.ExitCode))."
                $finalSt = ([IO.File]::ReadAllText((Join-Path $updIpc 'status.json'))) | ConvertFrom-Json
                Assert-True ($finalSt.state -eq 'CANCELLED' -and $finalSt.cancellable -eq $false) "Expected final state CANCELLED/cancellable=false, got $($finalSt | ConvertTo-Json -Compress)."
            } finally {
                $env:OSCAR_UPDATE_SIMULATE_BUSY_FILE = $prevUpdBusy
                $env:OSCAR_UPDATE_WAIT_POLL_SECONDS = $prevUpdPoll
                $env:OSCAR_UPDATE_CONTROL_DIR = $prevUpdCtrl
            }
        } finally {
            $env:OSCAR_MAINTENANCE_QUEUE_DIR = $prevMaintQueue
            $env:OSCAR_MAINTENANCE_SHORTCUT_PATH = $prevMaintLnk
            $env:OSCAR_MAINTENANCE_SKIP_TASK = $prevMaintSkipTask
        }
    }

    # Post-upgrade zero-downtime host-health refresh & opt-in CLI -CompactVhdx guards
    $updatePs1Txt = [IO.File]::ReadAllText((Join-Path $repoRoot 'dist\release\oscar-update.ps1'))
    foreach ($tok in @('[switch]$CompactVhdx', '--compact-vhdx', '$CompactVhdx = $false', 'oscar-host-health.ps1', '-Mode compact -Confirm COMPACT -WaitForIdleSeconds 600')) {
        Assert-True ($updatePs1Txt.Contains($tok)) "oscar-update.ps1 missing post-upgrade housekeeping/CompactVhdx token: $tok"
    }

    # v4.5.16 11-Language Guided Installer + Enterprise Security-Software Hardening tests (zero csc.exe)
    & {
        foreach ($psPath in @($autoinstallUsbScript, $installerWinLibScript, $installerWinScript)) {
            $rawBytes = [IO.File]::ReadAllBytes($psPath)
            foreach ($b in $rawBytes) {
                Assert-True ($b -le 127) "Non-ASCII byte ($b) found in $psPath; Windows PowerShell 5.1 scripts must stay strict 7-bit ASCII."
            }
        }
        foreach ($edrPath in @($installerWinLibScript, $installerWinScript)) {
            $edrTxt = [IO.File]::ReadAllText($edrPath)
            foreach ($badPat in @('Add-Type -TypeDefinition', 'Invoke-Expression', 'EncodedCommand', 'WindowStyle Hidden', 'DownloadString', 'run-usb.ps1')) {
                Assert-True (-not $edrTxt.Contains($badPat)) "EDR-hostile pattern '$badPat' found in $edrPath."
            }
        }
        $usbRawTxt = [IO.File]::ReadAllText($autoinstallUsbScript)
        Assert-True (-not $usbRawTxt.Contains('class OscarSha512Crypt')) 'create-autoinstall-usb.ps1 must use pure-PowerShell SHA-512 crypt instead of inline C# OscarSha512Crypt.'

        # Load pure-PowerShell installer library and verify exact RFC/glibc cryptographic parity
        . $installerWinLibScript
        $shaVec = ConvertTo-OscarSha512CryptPure -Password 'OscarTest!2026' -Salt 'saltsalt12345678'
        $shaExpected = '$6$saltsalt12345678$Hl3UO7AaykAjCegnrlz7Al2prrmXuZgbCEXElQX3Jk/iG4bEbOZjafhc7.CJsylBx3oRgQwxd42XUa1fXhGuI0'
        Assert-True ($shaVec -ceq $shaExpected) "Pure-PowerShell SHA-512 crypt vector mismatch: got '$shaVec'."

        $edDir = Join-Path $temporaryRoot 'ed25519-test'
        New-Item -ItemType Directory -Path $edDir -Force | Out-Null
        $edMsg = Join-Path $edDir 'msg.txt'
        $edPub = Join-Path $edDir 'pub.pem'
        $edSig = Join-Path $edDir 'msg.sig'
        $utf8NB = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($edMsg, "OSCAR-RFC8032-WINDOWS-TEST-VECTOR`n", $utf8NB)
        [IO.File]::WriteAllText($edPub, "-----BEGIN PUBLIC KEY-----`nMCowBQYDK2VwAyEAVwJ7YBHL5WjkTdmX2/cI+oQ4h7CvWxyz8bkUA81oOxM=`n-----END PUBLIC KEY-----`n", $utf8NB)
        [IO.File]::WriteAllBytes($edSig, [Convert]::FromBase64String('c0Eh9AhkkOZy/4b786iLVv4kNQ+5noov7AwzSkZqEfluZMGt1iQuzfL2keiNJBRmqmAjTYOaKVKjPrfRjVqKBQ=='))

        $edPass = Test-OscarEd25519File -FilePath $edMsg -SigPath $edSig -PubKeyPemPath $edPub
        Assert-True $edPass 'Pure-PowerShell RFC 8032 Ed25519 verification failed on valid signature vector.'
        & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
            -File $installerWinScript -SelfTestCrypto -VerifyFile $edMsg -VerifySig $edSig -VerifyPubKey $edPub | Out-Null
        Assert-True ($LASTEXITCODE -eq 0) 'oscar-installer-win.ps1 -SelfTestCrypto failed on valid signature.'

        # Tamper rejection check
        [IO.File]::WriteAllText($edMsg, "OSCAR-RFC8032-WINDOWS-TEST-TAMPER`n", $utf8NB)
        $edTamper = Test-OscarEd25519File -FilePath $edMsg -SigPath $edSig -PubKeyPemPath $edPub
        Assert-True (-not $edTamper) 'Pure-PowerShell RFC 8032 Ed25519 verifier accepted a tampered message!'

        # Offline 11-language Interactive Handover HTML generation (public zero-secret + confidential)
        $pubHtml = Join-Path $edDir 'handover-public.html'
        $privHtml = Join-Path $edDir 'handover-private.html'
        $locDirWin = Join-Path $repoRoot 'dist\release\ubuntu\locales'
        $handoverTestData = @{
            hostname = 'site-win-01'; installProfile = 'desktop'; targetLanguage = 'ar';
            username = 'oscaradmin'; operatorUser = 'oscarop';
            oscarVersion = '4.5.16'; ubuntuVersion = '26.04';
            linuxPasswordPlain = 'SuperSecretLinux!2026'; oscarWebPasswordPlain = 'SuperSecretOscar!2026'
        }
        [void](Write-OscarHandoverHtml -OutputPath $pubHtml -LocalesDir $locDirWin -Data $handoverTestData)
        [void](Write-OscarHandoverHtml -OutputPath $privHtml -LocalesDir $locDirWin -Data $handoverTestData -IncludeSecrets)
        $pubTxt = [IO.File]::ReadAllText($pubHtml, $utf8NB)
        $privTxt = [IO.File]::ReadAllText($privHtml, $utf8NB)
        Assert-True (-not $pubTxt.Contains('SuperSecretLinux!2026') -and -not $pubTxt.Contains('SuperSecretOscar!2026')) 'Public USB Handover HTML leaked secrets!'
        Assert-True ($privTxt.Contains('SuperSecretLinux!2026') -and $privTxt.Contains('SuperSecretOscar!2026') -and $pubTxt.Contains('"ar"') -and $pubTxt.Contains('"ur"')) 'Handover HTML missing expected secrets or 11-language bundle.'

        # Live Windows loopback TcpListener security & 11-language /api/bootstrap verification
        $urlOutFile = Join-Path $edDir 'loopback-url.txt'
        $srvProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $installerWinScript, '-NoBrowser', '-PrintUrlFile', $urlOutFile
        ) -PassThru -WindowStyle Hidden
        try {
            $srvUrl = ''
            for ($wi = 0; $wi -lt 40; $wi++) {
                Start-Sleep -Milliseconds 250
                if (Test-Path -LiteralPath $urlOutFile -PathType Leaf) {
                    $srvUrl = ([IO.File]::ReadAllText($urlOutFile, $utf8NB)).Trim()
                    if ($srvUrl) { break }
                }
            }
            Assert-True ($srvUrl -match '^http://127\.0\.0\.1:\d+/$') "oscar-installer-win.ps1 did not bind strictly to 127.0.0.1 ephemeral port (got '$srvUrl')."

            $wc = New-Object System.Net.WebClient
            $wc.Proxy = $null
            $htmlPage = $wc.DownloadString($srvUrl)
            Assert-True ($htmlPage -match 'name="oscar-token"\s+content="([^"]+)"') 'Loopback installer HTML did not inject session token.'
            $sessTok = $Matches[1]
            Assert-True ($sessTok.Length -ge 32) 'Loopback session token too short.'

            # Unauthenticated /api/bootstrap MUST return 403
            $unauthRejected = $false
            try {
                $wcBad = New-Object System.Net.WebClient
                $wcBad.Proxy = $null
                [void]$wcBad.DownloadString($srvUrl + 'api/bootstrap')
            } catch [System.Net.WebException] {
                if ($null -ne $_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 403) {
                    $unauthRejected = $true
                }
            }
            Assert-True $unauthRejected 'oscar-installer-win.ps1 /api/bootstrap did not reject request without X-OSCAR-Installer-Token!'

            # Authenticated /api/bootstrap MUST return 200 with all 11 languages
            $wcGood = New-Object System.Net.WebClient
            $wcGood.Proxy = $null
            $wcGood.Encoding = $utf8NB
            $wcGood.Headers.Add('X-OSCAR-Installer-Token', $sessTok)
            $bootJson = $wcGood.DownloadString($srvUrl + 'api/bootstrap') | ConvertFrom-Json
            Assert-True ($bootJson.hostOs -eq 'win32') "Expected hostOs=win32, got $($bootJson.hostOs)."
            Assert-True ($bootJson.locales.index.languages.Count -eq 11) "Expected 11 languages in /api/bootstrap, got $($bootJson.locales.index.languages.Count)."
        } finally {
            if ($null -ne $srvProc -and -not $srvProc.HasExited) {
                try { $srvProc.Kill() } catch {}
            }
        }
    }

    # Verify Invoke-OscarWslCommand isolates benign cold-boot stderr under $ErrorActionPreference = 'Stop' (v4.5.18)
    . $windowsRuntimeScript
    $psExe = Join-Path $PSHOME 'powershell.exe'
    $wslChildDir = Join-Path $temporaryRoot 'wsl-guard-test'
    New-Item -ItemType Directory -Path $wslChildDir -Force | Out-Null
    $childOkScript = Join-Path $wslChildDir 'emit-benign-stderr.ps1'
    $childFailScript = Join-Path $wslChildDir 'emit-fail-stderr.ps1'
    $childStdinScript = Join-Path $wslChildDir 'echo-stdin.ps1'
    $utf8NBGuard = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($childOkScript, "[Console]::Error.WriteLine('wsl: Failed to translate C:\Windows\System32')`r`n[Console]::Error.WriteLine('System has not been booted with systemd as init system')`r`n[Console]::Out.WriteLine('stdout-ready-ok')`r`nexit 0`r`n", $utf8NBGuard)
    [IO.File]::WriteAllText($childFailScript, "[Console]::Error.WriteLine('fatal: docker daemon unavailable')`r`nexit 42`r`n", $utf8NBGuard)
    [IO.File]::WriteAllText($childStdinScript, "[Console]::Error.WriteLine('wsl: benign warning')`r`n`$in = [Console]::In.ReadToEnd()`r`n[Console]::Out.WriteLine('ECHO:' + `$in.Trim())`r`nexit 0`r`n", $utf8NBGuard)

    $ErrorActionPreference = 'Stop'
    $resOk = Invoke-OscarWslCommand -WslExe $psExe -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $childOkScript)
    Assert-True ($ErrorActionPreference -ceq 'Stop') 'Invoke-OscarWslCommand did not restore ErrorActionPreference=Stop after benign stderr.'
    Assert-True ($resOk.ExitCode -eq 0) "Expected ExitCode=0 for benign stderr, got $($resOk.ExitCode)."
    Assert-True (($resOk.Output -join "`n").Contains('stdout-ready-ok')) 'Invoke-OscarWslCommand did not capture stdout when stderr was emitted.'

    $resQuiet = Invoke-OscarWslCommand -WslExe $psExe -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $childOkScript) -Quiet
    Assert-True ($ErrorActionPreference -ceq 'Stop') 'Invoke-OscarWslCommand -Quiet did not restore ErrorActionPreference=Stop.'
    Assert-True ($resQuiet.ExitCode -eq 0) "Expected ExitCode=0 for -Quiet benign stderr, got $($resQuiet.ExitCode)."

    $resMerged = Invoke-OscarWslCommand -WslExe $psExe -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $childOkScript) -MergeStderr
    Assert-True ($ErrorActionPreference -ceq 'Stop') 'Invoke-OscarWslCommand -MergeStderr did not restore ErrorActionPreference=Stop.'
    Assert-True ($resMerged.ExitCode -eq 0) "Expected ExitCode=0 for -MergeStderr benign stderr, got $($resMerged.ExitCode)."
    $mergedText = ($resMerged.Output -join "`n")
    Assert-True ($mergedText.Contains('stdout-ready-ok') -and $mergedText.Contains('Failed to translate')) 'Invoke-OscarWslCommand -MergeStderr did not capture both stdout and stderr.'

    $resFail = Invoke-OscarWslCommand -WslExe $psExe -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $childFailScript) -MergeStderr
    Assert-True ($ErrorActionPreference -ceq 'Stop') 'Invoke-OscarWslCommand did not restore ErrorActionPreference=Stop on non-zero exit.'
    Assert-True ($resFail.ExitCode -eq 42) "Expected ExitCode=42 on failing command, got $($resFail.ExitCode)."

    $resPassThru = Invoke-OscarWslCommand -WslExe $psExe -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $childOkScript) -PassThruOutput
    Assert-True ($ErrorActionPreference -ceq 'Stop') 'Invoke-OscarWslCommand -PassThruOutput did not restore ErrorActionPreference=Stop.'
    Assert-True ($resPassThru -isnot [Array] -and $resPassThru.ExitCode -eq 0) "Expected scalar result with ExitCode=0 for -PassThruOutput, got $($resPassThru.GetType().FullName)."
    Assert-True (($resPassThru.Output -join "`n").Contains('stdout-ready-ok')) 'Invoke-OscarWslCommand -PassThruOutput did not capture stdout alongside host pass-through.'

    $threwOnNonZero = $false
    try {
        [void](Invoke-OscarWslCommand -WslExe $psExe -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $childFailScript) -ThrowOnNonZero -ErrorMessagePrefix 'Simulated WSL failure')
    } catch {
        if ($_.Exception.Message -like '*Simulated WSL failure*' -and $_.Exception.Message -like '*42*') {
            $threwOnNonZero = $true
        }
    }
    Assert-True $threwOnNonZero 'Invoke-OscarWslCommand -ThrowOnNonZero did not throw with ErrorMessagePrefix and exit code.'
    Assert-True ($ErrorActionPreference -ceq 'Stop') 'Invoke-OscarWslCommand -ThrowOnNonZero did not restore ErrorActionPreference=Stop.'

    $resStdin = Invoke-OscarWslCommand -WslExe $psExe -Arguments @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $childStdinScript) -StdinText "hello-from-stdin`n"
    Assert-True ($ErrorActionPreference -ceq 'Stop') 'Invoke-OscarWslCommand -StdinText did not restore ErrorActionPreference=Stop.'
    Assert-True ($resStdin.ExitCode -eq 0) "Expected ExitCode=0 for -StdinText with benign stderr, got $($resStdin.ExitCode)."
    Assert-True (($resStdin.Output -join "`n").Contains('ECHO:hello-from-stdin')) "Invoke-OscarWslCommand -StdinText output unexpected: $($resStdin.Output -join '; ')"

    # Static regression guard across all release PowerShell scripts:
    # 1. Zero cat /run/secrets or cmd.exe /c regressions
    # 2. Zero unguarded bare & $wslExe / & wsl.exe / & $...FilePath invocations outside a Continue/SilentlyContinue guard
    $releasePsDir = Join-Path $repoRoot 'dist\release'
    foreach ($psFile in @(Get-ChildItem -LiteralPath $releasePsDir -Filter '*.ps1' -File)) {
        $psText = [IO.File]::ReadAllText($psFile.FullName)
        Assert-True (-not $psText.Contains('cat /run/secrets')) "$($psFile.Name) must never invoke 'cat /run/secrets'."
        Assert-True (-not $psText.Contains('cmd.exe /c')) "$($psFile.Name) must never invoke 'cmd.exe /c'."
        $psLines = $psText -split "`r?`n"
        for ($li = 0; $li -lt $psLines.Count; $li++) {
            $ln = $psLines[$li]
            if ($ln -match '&\s+(\$wsl\w*|wsl\.exe|\$\w+\.FilePath)\b') {
                # Walk back to the enclosing function header (at most 180 lines) to confirm an ErrorActionPreference guard.
                $winStart = [Math]::Max(0, $li - 180)
                for ($bj = $li - 1; $bj -ge $winStart; $bj--) {
                    if ($psLines[$bj] -match '^function\s+') {
                        $winStart = $bj
                        break
                    }
                }
                $ctxText = ($psLines[$winStart..$li] -join "`n")
                $isGuarded = ($ctxText -match "ErrorActionPreference\s*=\s*'(Continue|SilentlyContinue)'") -or
                             ($ctxText -match 'ErrorActionPreference\s*=\s*"(Continue|SilentlyContinue)"') -or
                             ($ln.Contains('$runCapture')) -or
                             ($ln.Contains('Invoke-ExternalProbe'))
                Assert-True $isGuarded "$($psFile.Name):$($li + 1) invokes wsl.exe or resolved Docker FilePath without an ErrorActionPreference Continue/SilentlyContinue guard: $($ln.Trim())"
            }
        }
    }

    Write-Host 'OSCAR Windows PowerShell 5.1 storage safety tests passed.' -ForegroundColor Green
} finally {
    if ($null -eq $savedRuntimeManifestEnv) { Remove-Item Env:OSCAR_RUNTIME_MANIFEST_PATH -ErrorAction SilentlyContinue } else { $env:OSCAR_RUNTIME_MANIFEST_PATH = $savedRuntimeManifestEnv }
    Remove-Item Env:OSCAR_STORAGE_TEST_MODE -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $temporaryRoot) { Remove-Item -LiteralPath $temporaryRoot -Recurse -Force -ErrorAction SilentlyContinue }
    if ($createdDockerGroup) { & net.exe localgroup docker-users /delete *> $null }
}
