#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR 11-Language Guided Installer Loopback Web Server for Windows 11.
Strict 7-bit ASCII, zero runtime C# compilation, zero dynamic eval,
bound strictly to 127.0.0.1:0 via TcpListener (no firewall prompt, works non-admin).
#>
[CmdletBinding()]
param(
    [switch]$NoBrowser,
    [switch]$Tui,
    [int]$Port = 0,
    [string]$PrintUrlFile = '',
    [switch]$SelfTestCrypto,
    [string]$VerifyFile = '',
    [string]$VerifySig = '',
    [string]$VerifyPubKey = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host '========================================================================' -ForegroundColor Yellow
    Write-Host 'OSCAR Guided Installer Notice: PowerShell Constrained Language Mode' -ForegroundColor Yellow
    Write-Host '========================================================================' -ForegroundColor Yellow
    Write-Host 'Your organization enforces WDAC / AppLocker Constrained Language Mode on'
    Write-Host 'this computer. Ask IT to allowlist or sign this folder, or run the'
    Write-Host 'OSCAR Guided Installer on an approved staging PC, Linux, or macOS.'
    exit 2
}

$ScriptDir = (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath
$WinLibPath = Join-Path $ScriptDir 'oscar-installer-win-lib.ps1'
$LocalesDir = Join-Path $ScriptDir 'locales'
$UiHtmlPath = Join-Path $ScriptDir 'installer-ui\index.html'
$CreateUsbPs1 = Join-Path $ScriptDir 'create-autoinstall-usb.ps1'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

. $WinLibPath
Enable-OscarEnterpriseNetworking

if ($Tui) {
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $CreateUsbPs1 -Tui
    exit $LASTEXITCODE
}

if ($SelfTestCrypto) {
    if (-not $VerifyFile -or -not $VerifySig -or -not $VerifyPubKey) {
        throw 'SelfTestCrypto requires -VerifyFile, -VerifySig, and -VerifyPubKey.'
    }
    $ok = Test-OscarEd25519File -FilePath $VerifyFile -SigPath $VerifySig -PubKeyPemPath $VerifyPubKey
    if ($ok) {
        Write-Host 'OK: Pure-PowerShell RFC 8032 Ed25519 signature verified (zero csc.exe).'
        exit 0
    } else {
        Write-Error 'FAIL: Ed25519 signature verification failed.'
        exit 1
    }
}

function Get-SafeUsbDrives {
    $out = @()
    try {
        $disks = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsBoot -and -not $_.IsSystem -and $_.Size -ge 2GB })
        foreach ($d in $disks) {
            $hasBackup = $false
            try {
                $vols = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue)
                foreach ($v in $vols) {
                    if ($v.FileSystemLabel -eq 'OSCAR_BACKUP') { $hasBackup = $true }
                }
            } catch {}
            if ($hasBackup) { continue }
            $szGb = [math]::Round($d.Size / 1GB, 1)
            $roNote = if ($d.IsReadOnly) { ' [READ-ONLY / DLP BLOCKED]' } else { '' }
            $out += [ordered]@{
                id = [string]$d.Number
                label = ($d.FriendlyName + $roNote).Trim()
                sizeBytes = [long]$d.Size
                sizeHuman = "$szGb GB"
                bus = [string]$d.BusType
                isReadOnly = [bool]$d.IsReadOnly
            }
        }
    } catch {}
    return $out
}

function Open-NativePicker([string]$Kind) {
    Add-Type -AssemblyName System.Windows.Forms
    if ($Kind -eq 'dir') {
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.SelectedPath }
        return ''
    }
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    switch ($Kind) {
        'iso' { $dlg.Filter = 'Ubuntu ISO (*.iso)|*.iso|All files (*.*)|*.*' }
        'zip' { $dlg.Filter = 'OSCAR Archive (*.zip)|*.zip|All files (*.*)|*.*' }
        'lanes' { $dlg.Filter = 'Lanes / Config (*.csv;*.json)|*.csv;*.json|All files (*.*)|*.*' }
        'pubkey' { $dlg.Filter = 'SSH Public Key (*.pub)|*.pub|All files (*.*)|*.*' }
    }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.FileName }
    return ''
}

function New-SessionToken {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ([Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_'))
}

function Test-IsAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

$SessionToken = New-SessionToken
$LocalesBundle = Get-OscarLocalesBundle $LocalesDir
$BundledVersion = Get-OscarBundledVersion $ScriptDir
$UiLangCode = 'en'
try {
    $twoLetter = [Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName.ToLowerInvariant()
    if ($LocalesBundle.packs.Contains($twoLetter)) { $UiLangCode = $twoLetter }
} catch {}

$PreflightWarn = ''
try {
    $mp = Get-ExecutionPolicy -Scope MachinePolicy
    if ($mp -eq 'AllSigned') {
        $PreflightWarn = 'Group Policy ExecutionPolicy is AllSigned. If sub-scripts are blocked, ask IT to sign or approve this folder.'
    }
} catch {}

$HtmlTemplate = ([IO.File]::ReadAllText($UiHtmlPath, $Utf8NoBom)).Replace('__OSCAR_TOKEN__', $SessionToken)
$HtmlBytes = $Utf8NoBom.GetBytes($HtmlTemplate)

$JobState = [hashtable]::Synchronized(@{
    status = 'idle'
    phaseIndex = 0
    percent = 0
    message = ''
    metrics = ''
    error = ''
    logs = (New-Object System.Collections.ArrayList)
    result = @{}
    allowedArtifacts = @{}
    worker = $null
})

function Start-BackgroundJob([hashtable]$Payload) {
    $JobState.status = 'running'
    $JobState.phaseIndex = 0
    $JobState.percent = 5
    $JobState.message = 'Starting...'
    $JobState.metrics = ''
    $JobState.error = ''
    $JobState.logs.Clear()
    $JobState.result = @{}
    $JobState.allowedArtifacts = @{}

    $isAdminNow = Test-IsAdmin
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript({
        param($State, $Req, $LibPath, $CreatePs1, $ScriptRootDir, $AlreadyAdmin)
        $ErrorActionPreference = 'Stop'
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('oscar-inst-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

        function Add-Log([string]$Line) {
            $safe = [regex]::Replace($Line, '(?i)(password|passphrase|secret|token|key)\s*[:=]\s*\S+', '$1=[REDACTED]')
            [void]$State.logs.Add($safe)
            while ($State.logs.Count -gt 400) { $State.logs.RemoveAt(0) }
        }

        function Write-SecretTmp([string]$Name, [string]$Val) {
            $p = Join-Path $tmpDir $Name
            [IO.File]::WriteAllText($p, $Val + "`n", $utf8)
            return $p
        }

        function Format-WinArg([string]$Arg) {
            if ($null -eq $Arg) { return '""' }
            if ($Arg.Length -eq 0 -or $Arg -match '[\s"]') {
                return '"' + ($Arg -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
            }
            return $Arg
        }

        try {
            . $LibPath
            Enable-OscarEnterpriseNetworking

            $cacheDir = Get-OscarCacheDir
            $mode = [string]($Req['mode'])
            $onProg = {
                param($done, $total, $spd)
                $pct = if ($total -gt 0) { [int][Math]::Min(45, ($done / $total) * 45) } else { 15 }
                $mbDone = [math]::Round($done / 1MB, 1)
                $mbTot = if ($total -gt 0) { [math]::Round($total / 1MB, 1) } else { 0 }
                $mbSpd = if ($spd -gt 1024) { "$([math]::Round($spd / 1MB, 1)) MB/s" } else { '' }
                $State.percent = [Math]::Max(5, $pct)
                $State.metrics = "$mbDone MB / $mbTot MB $mbSpd".Trim()
            }

            if ($mode -eq 'local') {
                $State.message = 'Downloading and verifying signed OSCAR archive...'
                $zipPath = [string]($Req['localZipPath'])
                if (-not $zipPath) {
                    $info = Get-OscarVerifiedAsset -BaseDir $ScriptRootDir -AssetKind 'standard' -CacheDir $cacheDir -OnProgress $onProg
                    $zipPath = $info.path
                    Add-Log "Verified OSCAR archive (Ed25519 + SHA-256): $($info.filename)"
                }
                $State.phaseIndex = 1
                $State.percent = 55
                $State.metrics = ''
                $State.message = 'Extracting and initializing OSCAR locally (Windows 11 + WSL 2)...'
                $instDir = if ($Req['installDir']) { [string]$Req['installDir'] } else { 'C:\OSCAR' }
                $relDir = Expand-OscarZipSafe -ZipPath $zipPath -DestDir $instDir
                Add-Log "Extracted OSCAR to $relDir"

                $webPw = [string]($Req['oscarWebPassword'])
                if ($webPw) {
                    $secDir = Join-Path $relDir 'secrets'
                    New-Item -ItemType Directory -Path $secDir -Force | Out-Null
                    $salt = New-Object byte[] 16
                    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
                    try { $rng.GetBytes($salt) } finally { $rng.Dispose() }
                    $pwBytes = $utf8.GetBytes($webPw)
                    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($pwBytes, $salt, 310000, [Security.Cryptography.HashAlgorithmName]::SHA256)
                    try { $dk = $kdf.GetBytes(32) } finally { $kdf.Dispose() }
                    $line = '# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:' + [Convert]::ToBase64String($salt) + ':' + [Convert]::ToBase64String($dk) + "`n"
                    [IO.File]::WriteAllText((Join-Path $secDir 'oscar-admin-password.txt'), $line, $utf8)
                }

                $setupPs1 = Join-Path $relDir 'oscar-setup.ps1'
                $setupArgStr = (
                    @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $setupPs1, 'init', '-Hostname', 'localhost', '-NonInteractive') |
                    ForEach-Object { Format-WinArg $_ }
                ) -join ' '
                $startP = @{
                    FilePath = 'powershell.exe'
                    ArgumentList = $setupArgStr
                    WorkingDirectory = $relDir
                    PassThru = $true
                    Wait = $true
                }
                if (-not $AlreadyAdmin) { $startP.Verb = 'RunAs' } else { $startP.NoNewWindow = $true }
                $proc = Start-Process @startP
                if ($proc.ExitCode -ne 0) {
                    throw "OSCAR local initialization failed (exit $($proc.ExitCode)). Ensure Windows 11 WSL 2 is enabled and inspect Technical Details."
                }
                $State.allowedArtifacts = @{ oscarUrl = 'https://localhost/' }
                $State.result = @{ oscarUrl = 'https://localhost/' }
                $State.phaseIndex = 2
                $State.percent = 100
                $State.status = 'done'
                return
            }

            $State.message = 'Downloading and verifying Ubuntu LTS ISO and signed OSCAR bundle...'
            $isoPath = [string]($Req['isoPath'])
            $bundlePath = [string]($Req['bundlePath'])
            $series = if ($Req['ubuntuSeries']) { [string]$Req['ubuntuSeries'] } else { '26.04' }
            if (-not $isoPath) {
                $uInfo = Find-OscarLatestUbuntuIso -Series $series -Profile $mode
                Add-Log "Resolved official Ubuntu ISO: $($uInfo.filename)"
                $isoPath = Invoke-OscarResumableDownload -Url $uInfo.url -DestPath (Join-Path $cacheDir $uInfo.filename) -ExpectedSha256 $uInfo.sha256 -OnProgress $onProg
                Add-Log "Verified Ubuntu ISO SHA-256: $($uInfo.filename)"
            }
            if (-not $bundlePath) {
                $oInfo = Get-OscarVerifiedAsset -BaseDir $ScriptRootDir -AssetKind 'offline-full' -CacheDir $cacheDir -OnProgress $onProg
                $bundlePath = $oInfo.path
                Add-Log "Verified OSCAR offline bundle (Ed25519 + SHA-256): $($oInfo.filename)"
            }

            $linPwFile = Write-SecretTmp 'linux-pw.txt' ([string]($Req['linuxPassword']))
            $oscPwFile = Write-SecretTmp 'oscar-pw.txt' ([string]($Req['oscarWebPassword']))
            $hn = if ($Req['hostname']) { [string]$Req['hostname'] } else { 'oscar-host' }
            $ts = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
            $desk = [Environment]::GetFolderPath('Desktop')
            $pdfOut = Join-Path $desk "OSCAR-Install-OneSheet-$hn-$ts.pdf"
            $htmlOut = Join-Path $desk "OSCAR-Handover-Guide-$hn-$ts.html"

            $psArgs = @(
                '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $CreatePs1,
                '-InstallProfile', $mode,
                '-IsoPath', $isoPath,
                '-OfflineBundlePath', $bundlePath,
                '-DiskNumber', ([string]($Req['deviceId'])),
                '-Hostname', $hn,
                '-Username', $(if ($Req['username']) { [string]$Req['username'] } else { 'oscaradmin' }),
                '-PasswordFile', $linPwFile,
                '-OscarAdminPasswordFile', $oscPwFile,
                '-TargetLanguage', $(if ($Req['targetLanguage']) { [string]$Req['targetLanguage'] } else { 'en' }),
                '-KeyboardLayout', $(if ($Req['keyboardLayout']) { [string]$Req['keyboardLayout'] } else { 'us' }),
                '-Timezone', $(if ($Req['timezone']) { [string]$Req['timezone'] } else { 'UTC' }),
                '-OneSheetPdfPath', $pdfOut,
                '-HandoverHtmlPath', $htmlOut,
                '-ConfirmToken', 'ERASE-USB'
            )
            if ($mode -eq 'desktop') {
                $psArgs += @('-OperatorUser', $(if ($Req['operatorUser']) { [string]$Req['operatorUser'] } else { 'oscarop' }))
                if ($Req['operatorPassword']) {
                    $opPwFile = Write-SecretTmp 'op-pw.txt' ([string]$Req['operatorPassword'])
                    $psArgs += @('-OperatorPasswordFile', $opPwFile)
                }
            }
            if ($Req['autoInitOscar']) { $psArgs += '-AutoInitOscar' }
            if ($Req['requireSudoPassword']) { $psArgs += '-RequireSudoPassword' }
            if ($Req['luksPassphrase']) {
                $luksFile = Write-SecretTmp 'luks.txt' ([string]$Req['luksPassphrase'])
                $psArgs += @('-LuksPassphraseFile', $luksFile)
            }
            if ($Req['lanesFile']) { $psArgs += @('-LanesFile', ([string]$Req['lanesFile'])) }
            if ($Req['sshKeyFile']) { $psArgs += @('-SshKeyFile', ([string]$Req['sshKeyFile'])) }
            if ($Req['sshKeysOnly']) { $psArgs += '-SshKeysOnly' }
            if ($Req['seedDir']) { $psArgs += @('-SeedDirectory', ([string]$Req['seedDir'])) }
            if ($Req['staticIp']) {
                $netEnv = Join-Path $tmpDir 'site-network.env'
                $netLines = @("PRIMARY_IP_CIDR=`"$($Req['staticIp'])`"")
                if ($Req['gateway']) { $netLines += "PRIMARY_GATEWAY=`"$($Req['gateway'])`"" }
                if ($Req['dns']) { $netLines += "PRIMARY_DNS=`"$($Req['dns'])`"" }
                if ($Req['ntp']) { $netLines += "LOCAL_NTP_SERVERS=`"$($Req['ntp'])`"" }
                $netLines += "OSCAR_SITE_HOSTNAME=`"$hn`""
                [IO.File]::WriteAllText($netEnv, ($netLines -join "`n") + "`n", $utf8)
                $psArgs += @('-SeedFile', $netEnv)
            }
            if ($Req['wifiSsid'] -and ([string]$Req['wifiSsid']).Trim()) {
                $wifiEnv = Join-Path $tmpDir 'wifi.env'
                $wifiSec = if ($Req['wifiSecurity']) { [string]$Req['wifiSecurity'] } else { 'wpa2-psk' }
                $wifiCc = if ($Req['wifiCountry']) { [string]$Req['wifiCountry'] } else { 'US' }
                $wifiContent = New-OscarWifiSeedContent `
                    -Ssid ([string]$Req['wifiSsid']) `
                    -Password ([string]$Req['wifiPassword']) `
                    -Security $wifiSec `
                    -Country $wifiCc `
                    -Hidden ([bool]$Req['wifiHidden'])
                [IO.File]::WriteAllText($wifiEnv, $wifiContent, $utf8)
                $psArgs += @('-SeedFile', $wifiEnv)
            }

            $State.phaseIndex = 1
            $State.percent = 50
            $State.metrics = ''
            $State.message = 'Partitioning USB drive and writing verified files...'

            $buildLog = Join-Path $tmpDir 'usb-build.log'
            $psArgs += @('-ProgressLogPath', $buildLog)
            $argLine = ($psArgs | ForEach-Object { Format-WinArg $_ }) -join ' '

            $startParams = @{
                FilePath = 'powershell.exe'
                ArgumentList = $argLine
                PassThru = $true
            }
            if (-not $AlreadyAdmin) { $startParams.Verb = 'RunAs' } else { $startParams.NoNewWindow = $true }
            $proc = Start-Process @startParams
            $seenLines = 0
            while (-not $proc.HasExited) {
                Start-Sleep -Milliseconds 600
                if (Test-Path -LiteralPath $buildLog) {
                    $all = @(Get-Content -LiteralPath $buildLog -ErrorAction SilentlyContinue)
                    for ($i = $seenLines; $i -lt $all.Count; $i++) {
                        Add-Log $all[$i]
                        $low = $all[$i].ToLowerInvariant()
                        if ($low.Contains('copying signed ubuntu iso')) { $State.percent = 65 }
                        elseif ($low.Contains('verifying sha-256 on usb')) { $State.phaseIndex = 2; $State.percent = 85 }
                        elseif ($low.Contains('handover') -or $low.Contains('one-sheet')) { $State.phaseIndex = 2; $State.percent = 95 }
                    }
                    $seenLines = $all.Count
                }
            }
            if (Test-Path -LiteralPath $buildLog) {
                $all = @(Get-Content -LiteralPath $buildLog -ErrorAction SilentlyContinue)
                for ($i = $seenLines; $i -lt $all.Count; $i++) { Add-Log $all[$i] }
            }
            if ($proc.ExitCode -ne 0) {
                throw "USB creation failed (exit $($proc.ExitCode)). Check Technical Details (note: corporate USB DLP policies may block removable disk writes)."
            }

            $resObj = @{}
            if (Test-Path -LiteralPath $htmlOut) { $resObj.handoverHtml = $htmlOut }
            if (Test-Path -LiteralPath $pdfOut) { $resObj.handoverPdf = $pdfOut }
            $State.allowedArtifacts = $resObj
            $State.result = $resObj
            $State.phaseIndex = 3
            $State.percent = 100
            $State.status = 'done'
        } catch {
            Add-Log ('ERROR: ' + $_.Exception.Message)
            $State.error = $_.Exception.Message
            $State.status = 'failed'
        } finally {
            try {
                Get-ChildItem -LiteralPath $tmpDir -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
                    try { [IO.File]::WriteAllBytes($_.FullName, (New-Object byte[] $_.Length)) } catch {}
                }
                Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
            } catch {}
        }
    }).AddArgument($JobState).AddArgument($Payload).AddArgument($WinLibPath).AddArgument($CreateUsbPs1).AddArgument($ScriptDir).AddArgument($isAdminNow)

    $JobState.worker = $ps.BeginInvoke()
}

$Listener = $null
try {
    $Listener = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $Port)
    $Listener.Start()
} catch {
    Write-Warning "Local loopback web UI could not bind ($($_.Exception.Message)). Falling back to interactive terminal wizard..."
    & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $CreateUsbPs1 -Tui
    exit $LASTEXITCODE
}

$BoundPort = ([Net.IPEndPoint]$Listener.LocalEndpoint).Port
$Url = "http://127.0.0.1:$BoundPort/"
$AllowedHosts = @("127.0.0.1:$BoundPort", "localhost:$BoundPort")

if ($PrintUrlFile) {
    [IO.File]::WriteAllText($PrintUrlFile, $Url + "`n", $Utf8NoBom)
}

Write-Host '========================================================================'
Write-Host '  OSCAR Guided Installer (Windows 11)'
Write-Host "  Open in browser: $Url"
Write-Host '  Keep this window open until finished (press Ctrl+C to exit).'
Write-Host '========================================================================'

if (-not $NoBrowser) {
    Start-Process $Url | Out-Null
}

function Send-HttpResponse($Stream, [int]$StatusCode, [string]$StatusText, [string]$ContentType, [byte[]]$BodyBytes, [string]$ExtraHeaders = '') {
    $hdr = "HTTP/1.1 $StatusCode $StatusText`r`n" +
           "Content-Type: $ContentType`r`n" +
           "Content-Length: $($BodyBytes.Length)`r`n" +
           "Cache-Control: no-store`r`n" +
           "Connection: close`r`n" +
           $ExtraHeaders + "`r`n"
    $hdrBytes = [Text.Encoding]::ASCII.GetBytes($hdr)
    $Stream.Write($hdrBytes, 0, $hdrBytes.Length)
    if ($BodyBytes.Length -gt 0) { $Stream.Write($BodyBytes, 0, $BodyBytes.Length) }
    $Stream.Flush()
}

function Send-JsonResponse($Stream, [int]$Code, $Obj) {
    $json = ($Obj | ConvertTo-Json -Depth 12 -Compress)
    $bytes = $Utf8NoBom.GetBytes($json)
    $txt = if ($Code -eq 200) { 'OK' } elseif ($Code -eq 202) { 'Accepted' } elseif ($Code -eq 403) { 'Forbidden' } else { 'Error' }
    Send-HttpResponse $Stream $Code $txt 'application/json; charset=utf-8' $bytes
}

try {
    while ($true) {
        $client = $Listener.AcceptTcpClient()
        try {
            $client.ReceiveTimeout = 10000
            $stream = $client.GetStream()
            $buf = New-Object byte[] 262144
            $ms = New-Object IO.MemoryStream
            $headerEnd = -1
            $contentLen = 0
            while ($true) {
                $n = $stream.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                $ms.Write($buf, 0, $n)
                $rawSoFar = [Text.Encoding]::ASCII.GetString($ms.ToArray())
                if ($headerEnd -lt 0) {
                    $idx = $rawSoFar.IndexOf("`r`n`r`n")
                    if ($idx -ge 0) {
                        $headerEnd = $idx + 4
                        if ($rawSoFar.Substring(0, $idx) -match '(?im)^Content-Length:\s*(\d+)') {
                            $contentLen = [int]$Matches[1]
                        }
                    }
                }
                if ($headerEnd -ge 0 -and $ms.Length -ge ($headerEnd + $contentLen)) { break }
                if ($ms.Length -gt 524288) { break }
            }
            if ($headerEnd -lt 0) { continue }
            $allBytes = $ms.ToArray()
            $headText = [Text.Encoding]::ASCII.GetString($allBytes, 0, $headerEnd - 4)
            $lines = $headText -split "`r`n"
            $reqParts = $lines[0].Split(' ')
            if ($reqParts.Length -lt 2) { continue }
            $method = $reqParts[0].ToUpperInvariant()
            $rawPath = $reqParts[1]
            $headers = @{}
            for ($i = 1; $i -lt $lines.Length; $i++) {
                $colon = $lines[$i].IndexOf(':')
                if ($colon -gt 0) {
                    $headers[$lines[$i].Substring(0, $colon).Trim().ToLowerInvariant()] = $lines[$i].Substring($colon + 1).Trim()
                }
            }

            $hostHdr = if ($headers.ContainsKey('host')) { $headers['host'].ToLowerInvariant() } else { '' }
            if ($AllowedHosts -notcontains $hostHdr) {
                Send-JsonResponse $stream 403 @{ error = 'Invalid Host header' }
                continue
            }
            if ($headers.ContainsKey('origin')) {
                $orig = $headers['origin'].ToLowerInvariant()
                if ($orig -ne "http://127.0.0.1:$BoundPort" -and $orig -ne "http://localhost:$BoundPort") {
                    Send-JsonResponse $stream 403 @{ error = 'Cross-origin request rejected' }
                    continue
                }
            }

            $qIdx = $rawPath.IndexOf('?')
            $pathOnly = if ($qIdx -ge 0) { $rawPath.Substring(0, $qIdx) } else { $rawPath }
            $queryStr = if ($qIdx -ge 0) { $rawPath.Substring($qIdx + 1) } else { '' }

            if ($method -eq 'GET' -and ($pathOnly -eq '/' -or $pathOnly -eq '/index.html')) {
                $secHdrs = "Content-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'`r`nX-Frame-Options: DENY`r`nX-Content-Type-Options: nosniff`r`n"
                Send-HttpResponse $stream 200 'OK' 'text/html; charset=utf-8' $HtmlBytes $secHdrs
                continue
            }

            $tok = if ($headers.ContainsKey('x-oscar-installer-token')) { $headers['x-oscar-installer-token'] } else { '' }
            if ($tok -cne $SessionToken) {
                Send-JsonResponse $stream 403 @{ error = 'Missing or invalid installer session token' }
                continue
            }

            if ($method -eq 'GET' -and $pathOnly -eq '/api/bootstrap') {
                Send-JsonResponse $stream 200 ([ordered]@{
                    hostOs = 'win32'
                    version = $BundledVersion
                    detectedLang = $UiLangCode
                    detectedTimezone = 'UTC'
                    defaultInstallDir = 'C:\OSCAR'
                    preflightWarning = $PreflightWarn
                    locales = $LocalesBundle
                })
                continue
            }

            if ($method -eq 'GET' -and $pathOnly -eq '/api/drives') {
                Send-JsonResponse $stream 200 @{ drives = @(Get-SafeUsbDrives) }
                continue
            }

            if ($method -eq 'GET' -and $pathOnly -eq '/api/cache') {
                $cdir = Get-OscarCacheDir
                $prof = if ($queryStr -match 'profile=desktop') { 'desktop' } else { 'server' }
                $ser = if ($queryStr -match 'ubuntu=24\.04') { '24.04' } else { '26.04' }
                $flav = if ($prof -eq 'desktop') { 'desktop' } else { 'live-server' }
                $isoHit = Get-ChildItem -LiteralPath $cdir -Filter "ubuntu-$ser*-$flav-amd64.iso" -File -ErrorAction SilentlyContinue |
                    Where-Object { Test-Path -LiteralPath ($_.FullName + '.verified.sha256') } | Select-Object -First 1
                $bunPath = Join-Path $cdir "oscar-$BundledVersion-ubuntu-x86_64-offline-full.zip"
                $bunOk = (Test-Path -LiteralPath $bunPath) -and (Test-Path -LiteralPath "$bunPath.verified.sha256")
                Send-JsonResponse $stream 200 @{ readyForUsb = ($null -ne $isoHit -and $bunOk); cacheDir = $cdir }
                continue
            }

            if ($method -eq 'GET' -and $pathOnly -eq '/api/status') {
                Send-JsonResponse $stream 200 ([ordered]@{
                    status = $JobState.status
                    phaseIndex = $JobState.phaseIndex
                    percent = $JobState.percent
                    message = $JobState.message
                    metrics = $JobState.metrics
                    error = $JobState.error
                    logs = @($JobState.logs)
                    result = $JobState.result
                })
                continue
            }

            if ($method -eq 'POST') {
                $bodyText = if ($contentLen -gt 0) { $Utf8NoBom.GetString($allBytes, $headerEnd, [Math]::Min($contentLen, $allBytes.Length - $headerEnd)) } else { '{}' }
                $bodyObj = $bodyText | ConvertFrom-Json
                if ($pathOnly -eq '/api/browse') {
                    $picked = Open-NativePicker ([string]$bodyObj.kind)
                    Send-JsonResponse $stream 200 @{ path = $picked }
                    continue
                }
                if ($pathOnly -eq '/api/start') {
                    if ($JobState.status -eq 'running') {
                        Send-JsonResponse $stream 409 @{ error = 'Job already running' }
                        continue
                    }
                    $ht = @{}
                    foreach ($p in $bodyObj.PSObject.Properties) { $ht[$p.Name] = $p.Value }
                    Start-BackgroundJob $ht
                    Send-JsonResponse $stream 202 @{ started = $true }
                    continue
                }
                if ($pathOnly -eq '/api/open-artifact') {
                    $k = [string]$bodyObj.kind
                    if ($JobState.allowedArtifacts.ContainsKey($k)) {
                        Start-Process ([string]$JobState.allowedArtifacts[$k]) | Out-Null
                        Send-JsonResponse $stream 200 @{ opened = $true }
                    } else {
                        Send-JsonResponse $stream 404 @{ error = 'Artifact not available' }
                    }
                    continue
                }
            }

            Send-JsonResponse $stream 404 @{ error = 'Not found' }
        } catch {} finally {
            $client.Close()
        }
    }
} finally {
    if ($null -ne $Listener) { $Listener.Stop() }
}
