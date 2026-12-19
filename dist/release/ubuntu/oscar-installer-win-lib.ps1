#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Pure-PowerShell Installer Library for Windows 11 (Strict 7-bit ASCII).
Zero runtime C# compilation, zero dynamic eval,
zero hidden windows -- engineered for high compatibility on EDR / WDAC / AppLocker
endpoints and corporate SSL-inspecting proxies.
#>

Set-StrictMode -Version 2.0

# Load Microsoft-signed GAC assemblies only (no csc.exe compilation)
Add-Type -AssemblyName System.Numerics
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:OscarUtf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:OscarDefaultGitHubBase = 'https://github.com/ORNL/oscar'
$script:OscarDefaultUbuntuBase = 'https://releases.ubuntu.com'

function Enable-OscarEnterpriseNetworking {
    $tlsProto = [Net.SecurityProtocolType]::Tls12
    try { $tlsProto = $tlsProto -bor ([Net.SecurityProtocolType]12288) } catch {}
    [Net.ServicePointManager]::SecurityProtocol = $tlsProto
    try {
        if ($null -ne [Net.WebRequest]::DefaultWebProxy) {
            [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials
        }
    } catch {}
}

# ---------------------------------------------------------------------------
# 1. Antivirus / Defender Real-Time Scan Lock Retry Helper
# ---------------------------------------------------------------------------

function Invoke-OscarRetryIo {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [int]$MaxAttempts = 6,
        [int]$InitialDelayMs = 300,
        [string]$OperationName = 'file operation'
    )
    $delay = $InitialDelayMs
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return (& $Action)
        } catch {
            if ($attempt -ge $MaxAttempts) { throw }
            $msg = $_.Exception.Message
            $transient = ($msg -match 'being used by another process|access.*denied|sharing violation|lock|cannot access the file|device is not ready')
            if (-not $transient) { throw }
            Start-Sleep -Milliseconds $delay
            $delay = [Math]::Min(2500, [int]($delay * 1.7))
        }
    }
}

# ---------------------------------------------------------------------------
# 2. Pure-PowerShell SHA-512 Crypt ($6$) -- Zero csc.exe / Add-Type!
# ---------------------------------------------------------------------------

function ConvertTo-OscarSha512CryptPure {
    param(
        [Parameter(Mandatory = $true)][string]$Password,
        [string]$Salt = ''
    )
    $b64 = './0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz'
    if ([string]::IsNullOrEmpty($Salt)) {
        $rnd = New-Object byte[] 16
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($rnd) } finally { $rng.Dispose() }
        $sbSalt = New-Object System.Text.StringBuilder 16
        for ($i = 0; $i -lt 16; $i++) { [void]$sbSalt.Append($b64[$rnd[$i] -band 0x3f]) }
        $Salt = $sbSalt.ToString()
    }
    if ($Salt.Length -gt 16) { $Salt = $Salt.Substring(0, 16) }

    $key = $script:OscarUtf8NoBom.GetBytes($Password)
    $slt = [Text.Encoding]::ASCII.GetBytes($Salt)
    $keyLen = $key.Length
    $saltLen = $slt.Length
    $empty = New-Object byte[] 0

    $sha = [System.Security.Cryptography.SHA512]::Create()
    try {
        # Alternate digest B = SHA512(key + salt + key)
        $bufB = New-Object byte[] ($keyLen + $saltLen + $keyLen)
        if ($keyLen -gt 0) { [Buffer]::BlockCopy($key, 0, $bufB, 0, $keyLen) }
        if ($saltLen -gt 0) { [Buffer]::BlockCopy($slt, 0, $bufB, $keyLen, $saltLen) }
        if ($keyLen -gt 0) { [Buffer]::BlockCopy($key, 0, $bufB, $keyLen + $saltLen, $keyLen) }
        $alt = $sha.ComputeHash($bufB)

        # Digest A
        $msA = New-Object IO.MemoryStream
        try {
            if ($keyLen -gt 0) { $msA.Write($key, 0, $keyLen) }
            if ($saltLen -gt 0) { $msA.Write($slt, 0, $saltLen) }
            $cnt = $keyLen
            while ($cnt -gt 64) { $msA.Write($alt, 0, 64); $cnt -= 64 }
            if ($cnt -gt 0) { $msA.Write($alt, 0, $cnt) }
            $cnt = $keyLen
            while ($cnt -gt 0) {
                if (($cnt -band 1) -ne 0) { $msA.Write($alt, 0, 64) }
                elseif ($keyLen -gt 0) { $msA.Write($key, 0, $keyLen) }
                $cnt = $cnt -shr 1
            }
            $cur = $sha.ComputeHash($msA.ToArray())
        } finally { $msA.Dispose() }

        # DP -> pBytes
        $dpBuf = New-Object byte[] ($keyLen * $keyLen)
        for ($i = 0; $i -lt $keyLen; $i++) {
            if ($keyLen -gt 0) { [Buffer]::BlockCopy($key, 0, $dpBuf, $i * $keyLen, $keyLen) }
        }
        $dp = $sha.ComputeHash($dpBuf)
        $pBytes = New-Object byte[] $keyLen
        $off = 0
        while (($keyLen - $off) -ge 64) { [Buffer]::BlockCopy($dp, 0, $pBytes, $off, 64); $off += 64 }
        if (($keyLen - $off) -gt 0) { [Buffer]::BlockCopy($dp, 0, $pBytes, $off, $keyLen - $off) }

        # DS -> sBytes
        $dsCnt = 16 + [int]$cur[0]
        $dsBuf = New-Object byte[] ($dsCnt * $saltLen)
        for ($i = 0; $i -lt $dsCnt; $i++) {
            if ($saltLen -gt 0) { [Buffer]::BlockCopy($slt, 0, $dsBuf, $i * $saltLen, $saltLen) }
        }
        $ds = $sha.ComputeHash($dsBuf)
        $sBytes = New-Object byte[] $saltLen
        $off = 0
        while (($saltLen - $off) -ge 64) { [Buffer]::BlockCopy($ds, 0, $sBytes, $off, 64); $off += 64 }
        if (($saltLen - $off) -gt 0) { [Buffer]::BlockCopy($ds, 0, $sBytes, $off, $saltLen - $off) }

        # 5000 rounds using pre-allocated buffer
        $maxRoundLen = 64 + $saltLen + $keyLen + $keyLen
        $roundBuf = New-Object byte[] $maxRoundLen
        for ($r = 0; $r -lt 5000; $r++) {
            $pos = 0
            $odd = (($r -band 1) -ne 0)
            if ($odd) {
                if ($keyLen -gt 0) { [Buffer]::BlockCopy($pBytes, 0, $roundBuf, $pos, $keyLen); $pos += $keyLen }
            } else {
                [Buffer]::BlockCopy($cur, 0, $roundBuf, $pos, 64); $pos += 64
            }
            if (($r % 3) -ne 0 -and $saltLen -gt 0) { [Buffer]::BlockCopy($sBytes, 0, $roundBuf, $pos, $saltLen); $pos += $saltLen }
            if (($r % 7) -ne 0 -and $keyLen -gt 0) { [Buffer]::BlockCopy($pBytes, 0, $roundBuf, $pos, $keyLen); $pos += $keyLen }
            if ($odd) {
                [Buffer]::BlockCopy($cur, 0, $roundBuf, $pos, 64); $pos += 64
            } else {
                if ($keyLen -gt 0) { [Buffer]::BlockCopy($pBytes, 0, $roundBuf, $pos, $keyLen); $pos += $keyLen }
            }
            $cur = $sha.ComputeHash($roundBuf, 0, $pos)
        }
    } finally {
        $sha.Dispose()
    }

    $sb = New-Object System.Text.StringBuilder 110
    [void]$sb.Append('$6$').Append($Salt).Append('$')
    $triples = @(
        @(0,21,42,4), @(22,43,1,4), @(44,2,23,4), @(3,24,45,4), @(25,46,4,4), @(47,5,26,4),
        @(6,27,48,4), @(28,49,7,4), @(50,8,29,4), @(9,30,51,4), @(31,52,10,4), @(53,11,32,4),
        @(12,33,54,4), @(34,55,13,4), @(56,14,35,4), @(15,36,57,4), @(37,58,16,4), @(59,17,38,4),
        @(18,39,60,4), @(40,61,19,4), @(62,20,41,4)
    )
    foreach ($t in $triples) {
        $w = ([int]$cur[$t[0]] -shl 16) -bor ([int]$cur[$t[1]] -shl 8) -bor [int]$cur[$t[2]]
        for ($i = 0; $i -lt $t[3]; $i++) { [void]$sb.Append($b64[$w -band 0x3f]); $w = $w -shr 6 }
    }
    $wLast = [int]$cur[63]
    for ($i = 0; $i -lt 2; $i++) { [void]$sb.Append($b64[$wLast -band 0x3f]); $wLast = $wLast -shr 6 }
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# 3. Pure-PowerShell RFC 8032 Ed25519 Signature Verifier (Zero csc.exe!)
# ---------------------------------------------------------------------------

function New-UnsignedBigIntFromLittleEndian([byte[]]$Bytes) {
    $buf = New-Object byte[] ($Bytes.Length + 1)
    [Array]::Copy($Bytes, 0, $buf, 0, $Bytes.Length)
    $buf[$Bytes.Length] = 0
    return (New-Object System.Numerics.BigInteger(,$buf))
}

$script:EdP = [System.Numerics.BigInteger]::Subtract([System.Numerics.BigInteger]::Pow([System.Numerics.BigInteger]2, 255), [System.Numerics.BigInteger]19)
$script:EdL = [System.Numerics.BigInteger]::Add(
    [System.Numerics.BigInteger]::Pow([System.Numerics.BigInteger]2, 252),
    [System.Numerics.BigInteger]::Parse('27742317777372353535851937790883648493')
)
$script:EdPMinus2 = [System.Numerics.BigInteger]::Subtract($script:EdP, [System.Numerics.BigInteger]2)
$script:EdPPlus3Div8 = [System.Numerics.BigInteger]::Divide(
    [System.Numerics.BigInteger]::Add($script:EdP, [System.Numerics.BigInteger]3),
    [System.Numerics.BigInteger]8
)
$script:EdI = [System.Numerics.BigInteger]::ModPow(
    [System.Numerics.BigInteger]2,
    [System.Numerics.BigInteger]::Divide([System.Numerics.BigInteger]::Subtract($script:EdP, [System.Numerics.BigInteger]1), [System.Numerics.BigInteger]4),
    $script:EdP
)

function Invoke-EdMod([System.Numerics.BigInteger]$Val) {
    $r = [System.Numerics.BigInteger]::Remainder($Val, $script:EdP)
    if ($r.Sign -lt 0) { $r = [System.Numerics.BigInteger]::Add($r, $script:EdP) }
    return $r
}

$script:EdD = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply(
    [System.Numerics.BigInteger](-121665),
    [System.Numerics.BigInteger]::ModPow([System.Numerics.BigInteger]121666, $script:EdPMinus2, $script:EdP)
))
$script:Ed2D = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply([System.Numerics.BigInteger]2, $script:EdD))
$script:EdSpkiPrefix = [byte[]]@(0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00)

function Invoke-EdXRecover([System.Numerics.BigInteger]$Y) {
    $y2 = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($Y, $Y))
    $num = Invoke-EdMod ([System.Numerics.BigInteger]::Subtract($y2, [System.Numerics.BigInteger]::One))
    $den = Invoke-EdMod ([System.Numerics.BigInteger]::Add([System.Numerics.BigInteger]::Multiply($script:EdD, $y2), [System.Numerics.BigInteger]::One))
    $xx = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($num, [System.Numerics.BigInteger]::ModPow($den, $script:EdPMinus2, $script:EdP)))
    $x = [System.Numerics.BigInteger]::ModPow($xx, $script:EdPPlus3Div8, $script:EdP)
    if ((Invoke-EdMod ([System.Numerics.BigInteger]::Subtract([System.Numerics.BigInteger]::Multiply($x, $x), $xx))) -ne [System.Numerics.BigInteger]::Zero) {
        $x = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($x, $script:EdI))
    }
    if ((Invoke-EdMod ([System.Numerics.BigInteger]::Subtract([System.Numerics.BigInteger]::Multiply($x, $x), $xx))) -ne [System.Numerics.BigInteger]::Zero) {
        throw 'Invalid Ed25519 point encoding'
    }
    if (-not $x.IsEven) {
        $x = [System.Numerics.BigInteger]::Subtract($script:EdP, $x)
    }
    return $x
}

function Invoke-EdPointAdd($P1, $P2) {
    $a = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply([System.Numerics.BigInteger]::Subtract($P1[1], $P1[0]), [System.Numerics.BigInteger]::Subtract($P2[1], $P2[0])))
    $b = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply([System.Numerics.BigInteger]::Add($P1[1], $P1[0]), [System.Numerics.BigInteger]::Add($P2[1], $P2[0])))
    $c = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($script:Ed2D, (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($P1[3], $P2[3])))))
    $d = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply([System.Numerics.BigInteger]2, (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($P1[2], $P2[2])))))
    $e = Invoke-EdMod ([System.Numerics.BigInteger]::Subtract($b, $a))
    $f = Invoke-EdMod ([System.Numerics.BigInteger]::Subtract($d, $c))
    $g = Invoke-EdMod ([System.Numerics.BigInteger]::Add($d, $c))
    $h = Invoke-EdMod ([System.Numerics.BigInteger]::Add($b, $a))
    return @(
        (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($e, $f))),
        (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($g, $h))),
        (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($f, $g))),
        (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($e, $h)))
    )
}

function Invoke-EdScalarMult($Pt, [System.Numerics.BigInteger]$Scalar) {
    $q = @([System.Numerics.BigInteger]::Zero, [System.Numerics.BigInteger]::One, [System.Numerics.BigInteger]::One, [System.Numerics.BigInteger]::Zero)
    $cur = $Pt
    $e = $Scalar
    while ($e.Sign -gt 0) {
        if (-not $e.IsEven) { $q = Invoke-EdPointAdd $q $cur }
        $cur = Invoke-EdPointAdd $cur $cur
        $e = [System.Numerics.BigInteger]::op_RightShift($e, 1)
    }
    return $q
}

function ConvertFrom-EdPointBytes([byte[]]$Raw) {
    if ($Raw.Length -ne 32) { throw 'Ed25519 point must be 32 bytes' }
    $copy = New-Object byte[] 32
    [Array]::Copy($Raw, 0, $copy, 0, 32)
    $sign = ($copy[31] -band 0x80) -ne 0
    $copy[31] = [byte]($copy[31] -band 0x7f)
    $y = New-UnsignedBigIntFromLittleEndian $copy
    if ($y -ge $script:EdP) { throw 'Ed25519 y >= p' }
    $x = Invoke-EdXRecover $y
    if ($x.IsZero -and $sign) { throw 'Non-canonical Ed25519 zero point' }
    if ((-not $x.IsEven) -ne $sign) { $x = [System.Numerics.BigInteger]::Subtract($script:EdP, $x) }
    return @($x, $y, [System.Numerics.BigInteger]::One, (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($x, $y))))
}

function Test-EdPointsEqual($P1, $P2) {
    $lhsX = Invoke-EdMod ([System.Numerics.BigInteger]::Subtract([System.Numerics.BigInteger]::Multiply($P1[0], $P2[2]), [System.Numerics.BigInteger]::Multiply($P2[0], $P1[2])))
    $lhsY = Invoke-EdMod ([System.Numerics.BigInteger]::Subtract([System.Numerics.BigInteger]::Multiply($P1[1], $P2[2]), [System.Numerics.BigInteger]::Multiply($P2[1], $P1[2])))
    return ($lhsX.IsZero -and $lhsY.IsZero)
}

$script:EdBy = Invoke-EdMod ([System.Numerics.BigInteger]::Multiply([System.Numerics.BigInteger]4, [System.Numerics.BigInteger]::ModPow([System.Numerics.BigInteger]5, $script:EdPMinus2, $script:EdP)))
$script:EdBx = Invoke-EdXRecover $script:EdBy
if (-not $script:EdBx.IsEven) { $script:EdBx = [System.Numerics.BigInteger]::Subtract($script:EdP, $script:EdBx) }
$script:EdBase = @($script:EdBx, $script:EdBy, [System.Numerics.BigInteger]::One, (Invoke-EdMod ([System.Numerics.BigInteger]::Multiply($script:EdBx, $script:EdBy))))

function Test-OscarEd25519File {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string]$SigPath,
        [Parameter(Mandatory = $true)][string]$PubKeyPemPath
    )
    $rawSig = [IO.File]::ReadAllBytes($SigPath)
    if ($rawSig.Length -ne 64) {
        $sigText = [Text.Encoding]::ASCII.GetString($rawSig).Trim()
        $rawSig = [Convert]::FromBase64String($sigText)
        if ($rawSig.Length -ne 64) { return $false }
    }
    $rBytes = New-Object byte[] 32
    $sBytes = New-Object byte[] 32
    [Array]::Copy($rawSig, 0, $rBytes, 0, 32)
    [Array]::Copy($rawSig, 32, $sBytes, 0, 32)
    $sInt = New-UnsignedBigIntFromLittleEndian $sBytes
    if ($sInt -ge $script:EdL) { return $false }
    try { $rPt = ConvertFrom-EdPointBytes $rBytes } catch { return $false }

    $pemText = [IO.File]::ReadAllText($PubKeyPemPath, $script:OscarUtf8NoBom)
    $matches = [regex]::Matches($pemText, '-----BEGIN PUBLIC KEY-----\r?\n([\s\S]*?)-----END PUBLIC KEY-----')
    if ($matches.Count -eq 0 -or $matches.Count -gt 16) { return $false }

    $sbPt = Invoke-EdScalarMult $script:EdBase $sInt
    foreach ($m in $matches) {
        $b64 = ($m.Groups[1].Value -replace '\s+', '')
        $der = [Convert]::FromBase64String($b64)
        if ($der.Length -ne 44) { continue }
        $prefixOk = $true
        for ($i = 0; $i -lt 12; $i++) {
            if ($der[$i] -ne $script:EdSpkiPrefix[$i]) { $prefixOk = $false; break }
        }
        if (-not $prefixOk) { continue }
        $pkBytes = New-Object byte[] 32
        [Array]::Copy($der, 12, $pkBytes, 0, 32)
        try { $aPt = ConvertFrom-EdPointBytes $pkBytes } catch { continue }

        $sha = [System.Security.Cryptography.SHA512]::Create()
        try {
            [void]$sha.TransformBlock($rBytes, 0, 32, $rBytes, 0)
            [void]$sha.TransformBlock($pkBytes, 0, 32, $pkBytes, 0)
            $fs = [IO.File]::OpenRead($FilePath)
            try {
                $chunk = New-Object byte[] 1048576
                while (($read = $fs.Read($chunk, 0, $chunk.Length)) -gt 0) {
                    [void]$sha.TransformBlock($chunk, 0, $read, $chunk, 0)
                }
                [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
            } finally { $fs.Dispose() }
            $hInt = [System.Numerics.BigInteger]::Remainder((New-UnsignedBigIntFromLittleEndian $sha.Hash), $script:EdL)
        } finally { $sha.Dispose() }

        $rhs = Invoke-EdPointAdd $rPt (Invoke-EdScalarMult $aPt $hInt)
        if (Test-EdPointsEqual $sbPt $rhs) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------------------
# 4. Cache, Version, Resumable Verified Downloader & Safe ZIP Extraction
# ---------------------------------------------------------------------------

function Get-OscarCacheDir {
    $d = if ($env:OSCAR_INSTALLER_CACHE_DIR) { $env:OSCAR_INSTALLER_CACHE_DIR } else { Join-Path $env:LOCALAPPDATA 'OSCAR-Installer\cache' }
    if (-not (Test-Path -LiteralPath $d -PathType Container)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    return $d
}

function Get-OscarBundledVersion([string]$BaseDir) {
    $vf = Join-Path $BaseDir 'VERSION'
    if (Test-Path -LiteralPath $vf -PathType Leaf) {
        $v = ([IO.File]::ReadAllText($vf, $script:OscarUtf8NoBom)).Trim().TrimStart('v')
        if ($v -match '^\d+\.\d+\.\d+') { return $v }
    }
    $envEx = Join-Path (Split-Path -Parent $BaseDir) '.env.example'
    if (Test-Path -LiteralPath $envEx -PathType Leaf) {
        foreach ($ln in (Get-Content -LiteralPath $envEx)) {
            if ($ln -match '^OSCAR_VERSION=v?(\d+\.\d+\.\d+.*)$') { return $Matches[1].Trim() }
        }
    }
    return '4.5.16'
}

function Resolve-OscarBundledPubKey([string]$BaseDir) {
    $cands = @(
        $env:OSCAR_RELEASE_SIGNING_PUBKEY,
        (Join-Path $BaseDir 'release-signing-pubkey.pem'),
        (Join-Path (Split-Path -Parent $BaseDir) 'release-signing-pubkey.pem')
    )
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    throw 'Bundled release-signing-pubkey.pem not found; refusing unverified download.'
}

function Get-OscarFileSha256Hex([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-OscarFreeDiskSpace([string]$DirPath, [long]$NeededBytes) {
    $root = [IO.Path]::GetPathRoot($DirPath)
    $di = New-Object IO.DriveInfo($root)
    if ($di.AvailableFreeSpace -lt $NeededBytes) {
        $availGb = [math]::Round($di.AvailableFreeSpace / 1GB, 1)
        $needGb = [math]::Round($NeededBytes / 1GB, 1)
        throw "Insufficient free disk space on $root ($availGb GB free, need at least $needGb GB)."
    }
}

function Get-OscarTextUrl([string]$Url) {
    $allowCustom = ($env:OSCAR_INSTALLER_ALLOW_CUSTOM_URLS -eq '1')
    if (-not $allowCustom -and (-not $Url.StartsWith('https://'))) {
        throw "Refusing non-HTTPS URL: $Url"
    }
    $req = [Net.HttpWebRequest]::Create($Url)
    $req.UserAgent = 'OSCAR-GuidedInstaller/4.5'
    $req.Timeout = 30000
    $req.AllowAutoRedirect = $true
    $resp = $req.GetResponse()
    try {
        $sr = New-Object IO.StreamReader($resp.GetResponseStream(), $script:OscarUtf8NoBom)
        try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $resp.Dispose() }
}

function Find-OscarLatestUbuntuIso([string]$Series, [string]$Profile) {
    $base = if ($env:OSCAR_INSTALLER_UBUNTU_BASE) { $env:OSCAR_INSTALLER_UBUNTU_BASE.TrimEnd('/') } else { $script:OscarDefaultUbuntuBase }
    $sumsUrl = "$base/$Series/SHA256SUMS"
    $text = Get-OscarTextUrl $sumsUrl
    $flavor = if ($Profile -eq 'desktop') { 'desktop' } else { 'live-server' }
    $esc = [regex]::Escape($Series)
    $rx = "^([0-9a-f]{64})\s+\*?(ubuntu-($esc(?:\.\d+)*)-$flavor-amd64\.iso)$"
    $best = $null
    $bestVer = @()
    foreach ($ln in ($text -split "`r?`n")) {
        if ($ln.Trim() -match $rx) {
            $sha = $Matches[1].ToLowerInvariant()
            $fn = $Matches[2]
            $vParts = @($Matches[3].Split('.') | ForEach-Object { [int]$_ })
            $newer = $false
            if ($null -eq $best) { $newer = $true }
            else {
                $maxLen = [Math]::Max($vParts.Count, $bestVer.Count)
                for ($i = 0; $i -lt $maxLen; $i++) {
                    $a = if ($i -lt $vParts.Count) { $vParts[$i] } else { 0 }
                    $b = if ($i -lt $bestVer.Count) { $bestVer[$i] } else { 0 }
                    if ($a -gt $b) { $newer = $true; break }
                    if ($a -lt $b) { break }
                }
            }
            if ($newer) {
                $bestVer = $vParts
                $best = @{ series = $Series; version = $Matches[3]; filename = $fn; sha256 = $sha; url = "$base/$Series/$fn" }
            }
        }
    }
    if ($null -eq $best) { throw "Could not find Ubuntu $Series $flavor ISO in $sumsUrl" }
    return $best
}

function Invoke-OscarResumableDownload {
    param(
        [string]$Url,
        [string]$DestPath,
        [string]$ExpectedSha256 = '',
        [scriptblock]$OnProgress = $null
    )
    $allowCustom = ($env:OSCAR_INSTALLER_ALLOW_CUSTOM_URLS -eq '1')
    if (-not $allowCustom -and (-not $Url.StartsWith('https://'))) {
        throw "Refusing non-HTTPS URL: $Url"
    }
    $dir = Split-Path -Parent $DestPath
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $marker = "$DestPath.verified.sha256"
    if ((Test-Path -LiteralPath $DestPath -PathType Leaf) -and $ExpectedSha256) {
        if ((Get-OscarFileSha256Hex $DestPath) -eq $ExpectedSha256.ToLowerInvariant()) {
            [IO.File]::WriteAllText($marker, $ExpectedSha256.ToLowerInvariant() + "`n", $script:OscarUtf8NoBom)
            return $DestPath
        }
    }

    $part = "$DestPath.part"
    $existing = if (Test-Path -LiteralPath $part -PathType Leaf) { (Get-Item -LiteralPath $part).Length } else { 0L }
    $req = [Net.HttpWebRequest]::Create($Url)
    $req.UserAgent = 'OSCAR-GuidedInstaller/4.5'
    $req.Timeout = 60000
    $req.ReadWriteTimeout = 60000
    $req.AllowAutoRedirect = $true
    if ($existing -gt 0) { $req.AddRange($existing) }

    $resp = $null
    try {
        $resp = $req.GetResponse()
    } catch [Net.WebException] {
        $httpResp = $_.Exception.Response
        if ($null -ne $httpResp -and ([int]$httpResp.StatusCode -eq 416) -and (Test-Path -LiteralPath $part)) {
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
            return (Invoke-OscarResumableDownload -Url $Url -DestPath $DestPath -ExpectedSha256 $ExpectedSha256 -OnProgress $OnProgress)
        }
        throw
    }

    try {
        $isResume = ($existing -gt 0 -and ([int]$resp.StatusCode -eq 206))
        $total = 0L
        if ($resp.ContentLength -gt 0) {
            if ($isResume) { $total = $existing + $resp.ContentLength } else { $total = $resp.ContentLength }
        }
        if ($total -gt 0) {
            $remNeed = [Math]::Max(0L, $total - $existing) + 536870912L
            Assert-OscarFreeDiskSpace $dir $remNeed
        }
        $fileMode = if ($isResume) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
        $done = if ($isResume) { $existing } else { 0L }
        $startAt = [DateTime]::UtcNow
        $lastReport = $startAt
        $inStream = $resp.GetResponseStream()
        $outStream = [IO.File]::Open($part, $fileMode, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $buf = New-Object byte[] 1048576
            while (($n = $inStream.Read($buf, 0, $buf.Length)) -gt 0) {
                $outStream.Write($buf, 0, $n)
                $done += $n
                $now = [DateTime]::UtcNow
                if ($null -ne $OnProgress -and ($now - $lastReport).TotalMilliseconds -ge 400) {
                    $sec = [Math]::Max(0.1, ($now - $startAt).TotalSeconds)
                    $spd = ($done - $(if ($isResume) { $existing } else { 0L })) / $sec
                    & $OnProgress $done $total $spd
                    $lastReport = $now
                }
            }
        } finally {
            $outStream.Dispose()
            $inStream.Dispose()
        }
    } finally { $resp.Dispose() }

    if ($ExpectedSha256) {
        $actual = Get-OscarFileSha256Hex $part
        if ($actual -ne $ExpectedSha256.ToLowerInvariant()) {
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
            throw "SHA-256 verification FAILED for $(Split-Path -Leaf $DestPath) (expected $ExpectedSha256, got $actual)."
        }
        [IO.File]::WriteAllText($marker, $ExpectedSha256.ToLowerInvariant() + "`n", $script:OscarUtf8NoBom)
    }
    Invoke-OscarRetryIo -OperationName "move $DestPath" -Action {
        Move-Item -LiteralPath $part -Destination $DestPath -Force
    }
    return $DestPath
}

function Get-OscarVerifiedAsset {
    param(
        [string]$BaseDir,
        [string]$AssetKind = 'offline-full',
        [string]$CacheDir = '',
        [string]$Version = '',
        [scriptblock]$OnProgress = $null
    )
    $ver = if ($Version) { $Version.TrimStart('v') } else { Get-OscarBundledVersion $BaseDir }
    $cdir = if ($CacheDir) { $CacheDir } else { Get-OscarCacheDir }
    $pk = Resolve-OscarBundledPubKey $BaseDir
    $base = if ($env:OSCAR_INSTALLER_GITHUB_BASE) { $env:OSCAR_INSTALLER_GITHUB_BASE.TrimEnd('/') } else { $script:OscarDefaultGitHubBase }
    $dlBase = "$base/releases/download/v$ver"
    $assetName = if ($AssetKind -eq 'standard') { "oscar-$ver.zip" } else { "oscar-$ver-ubuntu-x86_64-offline-full.zip" }
    $sumsName = "OSCAR-$ver-SHA256SUMS.txt"
    $sumsPath = Join-Path $cdir $sumsName
    $sumsSig = "$sumsPath.sig"

    [void](Invoke-OscarResumableDownload -Url "$dlBase/$sumsName" -DestPath $sumsPath)
    [void](Invoke-OscarResumableDownload -Url "$dlBase/$sumsName.sig" -DestPath $sumsSig)
    if (-not (Test-OscarEd25519File -FilePath $sumsPath -SigPath $sumsSig -PubKeyPemPath $pk)) {
        Remove-Item -LiteralPath $sumsPath, $sumsSig -Force -ErrorAction SilentlyContinue
        throw "Ed25519 signature verification FAILED for $sumsName."
    }

    $expectedSha = ''
    foreach ($ln in (Get-Content -LiteralPath $sumsPath)) {
        if ($ln.Trim() -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
            if ($Matches[2].Trim() -eq $assetName) { $expectedSha = $Matches[1].ToLowerInvariant(); break }
        }
    }
    if (-not $expectedSha) { throw "Asset $assetName missing from verified $sumsName." }

    $assetPath = Join-Path $cdir $assetName
    $assetSig = "$assetPath.sig"
    [void](Invoke-OscarResumableDownload -Url "$dlBase/$assetName.sig" -DestPath $assetSig)
    [void](Invoke-OscarResumableDownload -Url "$dlBase/$assetName" -DestPath $assetPath -ExpectedSha256 $expectedSha -OnProgress $OnProgress)
    if (-not (Test-OscarEd25519File -FilePath $assetPath -SigPath $assetSig -PubKeyPemPath $pk)) {
        Remove-Item -LiteralPath $assetPath, $assetSig -Force -ErrorAction SilentlyContinue
        throw "Ed25519 signature verification FAILED for $assetName."
    }
    return @{ version = $ver; filename = $assetName; path = $assetPath; sha256 = $expectedSha }
}

function Expand-OscarZipSafe([string]$ZipPath, [string]$DestDir) {
    $fullDest = [IO.Path]::GetFullPath($DestDir)
    if (-not (Test-Path -LiteralPath $fullDest -PathType Container)) { New-Item -ItemType Directory -Path $fullDest -Force | Out-Null }
    $za = [IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        if ($za.Entries.Count -eq 0 -or $za.Entries.Count -gt 100000) { throw 'Invalid OSCAR archive entry count.' }
        foreach ($entry in $za.Entries) {
            $rel = $entry.FullName -replace '/', '\'
            if ($rel.StartsWith('\') -or $rel -match '^[A-Za-z]:' -or $rel.Contains('..')) {
                throw "Rejected unsafe archive entry: $($entry.FullName)"
            }
            $target = [IO.Path]::GetFullPath((Join-Path $fullDest $rel))
            if (-not $target.StartsWith($fullDest, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Rejected Zip-Slip entry: $($entry.FullName)"
            }
        }
        foreach ($entry in $za.Entries) {
            $rel = $entry.FullName -replace '/', '\'
            $target = [IO.Path]::GetFullPath((Join-Path $fullDest $rel))
            if ($entry.FullName.EndsWith('/')) {
                New-Item -ItemType Directory -Path $target -Force | Out-Null
            } else {
                $parent = Split-Path -Parent $target
                if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                Invoke-OscarRetryIo -OperationName "extract $target" -Action {
                    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
                }
            }
        }
    } finally { $za.Dispose() }
    $bat = Get-ChildItem -LiteralPath $fullDest -Filter 'oscar.bat' -Recurse -File | Select-Object -First 1
    if ($null -ne $bat) { return $bat.DirectoryName }
    return $fullDest
}

function Get-OscarLocalesBundle([string]$LocalesDir) {
    $idx = ([IO.File]::ReadAllText((Join-Path $LocalesDir 'index.json'), $script:OscarUtf8NoBom)) | ConvertFrom-Json
    $packs = [ordered]@{}
    foreach ($lang in $idx.languages) {
        $c = [string]$lang.code
        $packs[$c] = ([IO.File]::ReadAllText((Join-Path $LocalesDir "$c.json"), $script:OscarUtf8NoBom)) | ConvertFrom-Json
    }
    return [ordered]@{ index = $idx; packs = $packs }
}

function Write-OscarHandoverHtml {
    param(
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][string]$LocalesDir,
        [Parameter(Mandatory = $true)][hashtable]$Data,
        [switch]$IncludeSecrets
    )
    $locBundle = Get-OscarLocalesBundle $LocalesDir
    $defLang = if ($Data.ContainsKey('targetLanguage') -and $locBundle.packs.Contains([string]$Data['targetLanguage'])) { [string]$Data['targetLanguage'] } else { 'en' }
    $dirAttr = [string]$locBundle.packs[$defLang].meta.dir

    $safeData = [ordered]@{
        includeSecrets = [bool]$IncludeSecrets
        defaultLang = $defLang
        hostname = [string]($Data['hostname'])
        installProfile = [string]($Data['installProfile'])
        username = [string]($Data['username'])
        operatorUser = [string]($Data['operatorUser'])
        oscarVersion = [string]($Data['oscarVersion'])
        ubuntuVersion = [string]($Data['ubuntuVersion'])
        targetLanguage = $defLang
        keyboardLayout = [string]($Data['keyboardLayout'])
        timezone = [string]($Data['timezone'])
        autoInitOscar = [bool]($Data['autoInitOscar'])
        bundleName = [string]($Data['bundleName'])
        bundleSha256 = [string]($Data['bundleSha256'])
        isoName = [string]($Data['isoName'])
        lanesFile = [string]($Data['lanesFile'])
        staticNetwork = [string]($Data['staticNetwork'])
        generatedUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    if ($IncludeSecrets) {
        if ($Data['linuxPasswordPlain']) { $safeData.linuxPassword = [string]$Data['linuxPasswordPlain'] }
        if ($Data['oscarWebPasswordPlain']) { $safeData.oscarWebPassword = [string]$Data['oscarWebPasswordPlain'] }
        if ($Data['operatorPasswordPlain']) { $safeData.operatorPassword = [string]$Data['operatorPasswordPlain'] }
        if ($Data['luksPassphrase']) { $safeData.luksPassphrase = [string]$Data['luksPassphrase'] }
    }

    $jsonRaw = (@{ locales = $locBundle; data = $safeData } | ConvertTo-Json -Depth 12 -Compress)
    $jsonSafe = $jsonRaw.Replace('<', '\u003c').Replace('>', '\u003e').Replace('&', '\u0026')

    $html = @"
<!doctype html>
<html lang="$defLang" dir="$dirAttr">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>OSCAR Field Deployment Handover Guide</title>
<style>
  :root{color-scheme:light dark;--bg:light-dark(#f6f8fa,#0f1419);--surface:light-dark(#fff,#171e26);--s2:light-dark(#f0f4f8,#1f2934);--b:light-dark(#d0d7de,#303b47);--t:light-dark(#1f2328,#e6edf3);--m:light-dark(#59636e,#9aa6b2);--a:light-dark(#0969da,#4da3ff);--db:light-dark(#ffebe9,#3b171b);--dc:light-dark(#cf222e,#f85149);--ib:light-dark(#ddf4ff,#112a3e);--wb:light-dark(#fff8c5,#382c0e);--wc:light-dark(#9a6700,#d29922)}
  *{box-sizing:border-box}body{margin:0;font-family:system-ui,-apple-system,"Segoe UI",sans-serif;background:var(--bg);color:var(--t);line-height:1.5}
  .topbar{position:sticky;top:0;background:var(--surface);border-block-end:1px solid var(--b);padding:.75rem 1.25rem;display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.75rem}
  .controls{display:flex;flex-wrap:wrap;align-items:center;gap:.75rem}select,button{font:inherit;padding:.45rem .75rem;border-radius:.5rem;border:1px solid var(--b);background:var(--s2);color:var(--t)}
  button.primary{background:var(--a);color:#fff;border-color:transparent;font-weight:600;cursor:pointer}
  main{max-width:920px;margin:1.25rem auto;padding-inline:1rem;display:grid;gap:1rem}
  .banner{padding:.9rem 1rem;border-radius:.65rem;border-inline-start:5px solid var(--a);background:var(--ib);font-weight:600}
  .banner.confidential{border-inline-start-color:var(--dc);background:var(--db)}
  .card{background:var(--surface);border:1px solid var(--b);border-radius:.75rem;padding:1.1rem 1.25rem}
  h1{margin:0 0 .25rem;font-size:1.35rem}h2{margin:0 0 .75rem;font-size:1.1rem;border-block-end:1px solid var(--b);padding-block-end:.4rem}
  table{width:100%;border-collapse:collapse}th,td{text-align:start;padding:.45rem .6rem;border-block-end:1px solid var(--b);vertical-align:top}th{width:34%;color:var(--m)}
  code{font-family:ui-monospace,Consolas,monospace;background:var(--s2);padding:.12rem .35rem;border-radius:.3rem;word-break:break-all}
  .warn-box{margin-block-start:.75rem;padding:.75rem .9rem;border-radius:.5rem;background:var(--wb);border-inline-start:4px solid var(--wc)}
  @media print{:root{color-scheme:light}body{background:#fff;color:#111;font-size:10.5pt}.topbar{display:none!important}main{margin:0;max-width:none;padding:0}.card{break-inside:avoid}}
</style>
</head>
<body>
<header class="topbar">
  <strong id="hdr-title">OSCAR</strong>
  <div class="controls">
    <label for="lang-select" id="lbl-switch">Language:</label>
    <select id="lang-select"></select>
    <button type="button" class="primary" id="btn-print">Print / Save PDF</button>
  </div>
</header>
<main>
  <div id="mode-banner" class="banner"></div>
  <section class="card"><h1 id="doc-heading"></h1><h2 id="sec-overview"></h2><table id="tbl-overview"></table></section>
  <section class="card" id="card-creds" hidden><h2 id="sec-creds"></h2><table id="tbl-creds"></table></section>
  <section class="card"><h2 id="sec-steps"></h2><ol id="list-steps"></ol><h3 id="bios-heading"></h3><table id="tbl-bios"></table><div class="warn-box"><strong id="safe-heading"></strong><ul id="list-safe"></ul></div></section>
  <section class="card"><h2 id="sec-firstboot"></h2><p id="txt-firstboot"></p><h2 id="sec-troubleshoot"></h2><p id="txt-troubleshoot"></p></section>
</main>
<script>
const BUNDLE = $jsonSafe;
const packs = BUNDLE.locales.packs, langs = BUNDLE.locales.index.languages, d = BUNDLE.data;
const langSel = document.getElementById("lang-select");
for (const l of langs) { const o = document.createElement("option"); o.value = l.code; o.textContent = l.nativeName + " (" + l.englishName + ")"; langSel.appendChild(o); }
function addRow(tbl, k, v, c) { const tr = document.createElement("tr"), th = document.createElement("th"), td = document.createElement("td"); th.textContent = k; if (c) { const el = document.createElement("code"); el.textContent = v; td.appendChild(el); } else { td.textContent = v; } tr.append(th, td); tbl.appendChild(tr); }
function render(code) {
  const t = packs[code] || packs.en;
  document.documentElement.lang = t.meta.code; document.documentElement.dir = t.meta.dir;
  document.title = t.handover.docTitle + " - " + d.hostname;
  document.getElementById("hdr-title").textContent = t.app.title + " v" + d.oscarVersion;
  document.getElementById("lbl-switch").textContent = t.handover.switchLanguage;
  document.getElementById("btn-print").textContent = t.handover.printBtn;
  document.getElementById("doc-heading").textContent = t.handover.docTitle + " - " + d.hostname;
  const b = document.getElementById("mode-banner"); b.textContent = d.includeSecrets ? t.handover.confidentialBanner : t.handover.publicUsbBanner; b.className = d.includeSecrets ? "banner confidential" : "banner";
  document.getElementById("sec-overview").textContent = t.handover.sectionOverview;
  const ov = document.getElementById("tbl-overview"); ov.replaceChildren();
  addRow(ov, t.step4.summaryProfile, d.installProfile === "desktop" ? t.step1.desktopTitle : t.step1.serverTitle, false);
  addRow(ov, t.step4.summaryHostname, d.hostname, true);
  addRow(ov, t.step4.summaryTargetLang, d.targetLanguage + " / " + d.keyboardLayout + " (" + d.timezone + ")", true);
  addRow(ov, t.step4.summaryAutoInit, d.autoInitOscar ? t.step4.yes : t.step4.no, false);
  if (d.isoName) addRow(ov, t.step2.isoLabel, d.isoName, true);
  if (d.bundleName) addRow(ov, t.step2.bundleLabel, d.bundleName, true);
  if (d.bundleSha256) addRow(ov, "SHA-256", d.bundleSha256, true);
  if (d.lanesFile) addRow(ov, t.step3.lanesLabel, d.lanesFile, true);
  if (d.staticNetwork) addRow(ov, t.step3.staticIpLabel, d.staticNetwork, true);
  addRow(ov, "UTC", d.generatedUtc, true);
  const cc = document.getElementById("card-creds");
  if (d.includeSecrets) {
    cc.hidden = false; document.getElementById("sec-creds").textContent = t.handover.sectionCredentials;
    const cr = document.getElementById("tbl-creds"); cr.replaceChildren();
    addRow(cr, t.step3.linuxUserLabel, d.username, true);
    if (d.linuxPassword) addRow(cr, t.step3.linuxPassLabel, d.linuxPassword, true);
    if (d.oscarWebPassword) addRow(cr, t.step3.oscarPassLabel, "admin / " + d.oscarWebPassword, true);
    if (d.installProfile === "desktop") { addRow(cr, t.step3.operatorUserLabel, d.operatorUser, true); if (d.operatorPassword) addRow(cr, t.step3.operatorPassLabel, d.operatorPassword, true); }
    if (d.luksPassphrase) addRow(cr, t.step3.luksLabel, d.luksPassphrase, true);
  } else { cc.hidden = true; }
  document.getElementById("sec-steps").textContent = t.handover.sectionInstallSteps;
  const ol = document.getElementById("list-steps"); ol.replaceChildren();
  for (const s of [t.step5.usbStep1, t.step5.usbStep2, t.step5.usbStep3, d.installProfile === "desktop" ? t.step5.usbStep4Desktop : t.step5.usbStep4Server]) { const li = document.createElement("li"); li.textContent = s; ol.appendChild(li); }
  document.getElementById("bios-heading").textContent = t.bios.bootKeysHeading;
  const tb = document.getElementById("tbl-bios"); tb.replaceChildren();
  for (const r of t.bios.bootKeys) addRow(tb, r.brand, r.key, true);
  document.getElementById("safe-heading").textContent = t.bios.safeRulesHeading;
  const us = document.getElementById("list-safe"); us.replaceChildren();
  for (const r of [t.bios.safeRule1, t.bios.safeRule2, t.bios.safeRule3]) { const li = document.createElement("li"); li.textContent = r; us.appendChild(li); }
  document.getElementById("sec-firstboot").textContent = t.handover.sectionFirstBoot;
  document.getElementById("txt-firstboot").textContent = t.handover.firstBootTip;
  document.getElementById("sec-troubleshoot").textContent = t.handover.sectionTroubleshoot;
  document.getElementById("txt-troubleshoot").textContent = t.handover.troubleshootTip;
}
langSel.value = d.defaultLang; langSel.addEventListener("change", () => render(langSel.value));
document.getElementById("btn-print").addEventListener("click", () => window.print()); render(d.defaultLang);
</script>
</body>
</html>
"@
    $parent = Split-Path -Parent $OutputPath
    if ($parent -and (-not (Test-Path -LiteralPath $parent -PathType Container))) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    Invoke-OscarRetryIo -OperationName "write $OutputPath" -Action {
        [IO.File]::WriteAllText($OutputPath, $html, $script:OscarUtf8NoBom)
    }
    if ($IncludeSecrets) {
        try {
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
            $admins = New-Object System.Security.Principal.SecurityIdentifier([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($admins, 'FullControl', 'Allow')))
            Set-Acl -LiteralPath $OutputPath -AclObject $acl
        } catch {}
    }
    return $OutputPath
}

function ConvertTo-OscarWifiSeedDoubleQuote([string]$Value) {
    $escaped = $Value.Replace('\', '\\').Replace('"', '\"').Replace('$', '\$').Replace('`', '\`')
    return '"' + $escaped + '"'
}

function Get-OscarWpa2PskHex {
    param(
        [Parameter(Mandatory=$true)][string]$Ssid,
        [Parameter(Mandatory=$true)][string]$Passphrase
    )
    # IEEE 802.11i PBKDF2-HMAC-SHA1 (4096 iterations, 32-byte key).
    # Implemented directly with HMACSHA1 so short SSIDs (< 8 bytes) work cleanly on .NET Framework / PS 5.1.
    $pwBytes = [Text.Encoding]::UTF8.GetBytes($Passphrase)
    $saltBytes = [Text.Encoding]::UTF8.GetBytes($Ssid)
    $hmac = New-Object System.Security.Cryptography.HMACSHA1 -ArgumentList (,$pwBytes)
    try {
        $dk = New-Object byte[] 32
        $offset = 0
        for ($blk = 1; $blk -le 2; $blk++) {
            $saltBlock = New-Object byte[] ($saltBytes.Length + 4)
            [Array]::Copy($saltBytes, 0, $saltBlock, 0, $saltBytes.Length)
            $saltBlock[$saltBytes.Length + 3] = [byte]$blk
            $u = $hmac.ComputeHash($saltBlock)
            $t = New-Object byte[] $u.Length
            [Array]::Copy($u, $t, $u.Length)
            for ($iter = 2; $iter -le 4096; $iter++) {
                $u = $hmac.ComputeHash($u)
                for ($j = 0; $j -lt $t.Length; $j++) {
                    $t[$j] = $t[$j] -bxor $u[$j]
                }
            }
            $take = [Math]::Min($t.Length, 32 - $offset)
            [Array]::Copy($t, 0, $dk, $offset, $take)
            $offset += $take
        }
        return ([BitConverter]::ToString($dk) -replace '-', '').ToLowerInvariant()
    } finally {
        $hmac.Dispose()
    }
}

function New-OscarWifiSeedContent {
    param(
        [Parameter(Mandatory=$true)][string]$Ssid,
        [string]$Password = '',
        [string]$Security = 'wpa2-psk',
        [string]$Country = 'US',
        [bool]$Hidden = $false
    )
    $cleanSsid = $Ssid.Trim()
    $ssidBytes = [Text.Encoding]::UTF8.GetBytes($cleanSsid)
    if ($ssidBytes.Length -lt 1 -or $ssidBytes.Length -gt 32 -or ($cleanSsid -match '[\x00-\x1F\x7F]')) {
        throw 'Wi-Fi SSID must be 1-32 printable UTF-8 bytes with no control characters.'
    }
    $sec = if ($Security) { $Security.Trim().ToLowerInvariant() } else { 'wpa2-psk' }
    if ($sec -notin @('wpa2-psk', 'wpa3-sae', 'open')) {
        throw "Unsupported Wi-Fi security mode: $Security (expected wpa2-psk, wpa3-sae, or open)."
    }
    $cc = if ($Country) { $Country.Trim().ToUpperInvariant() } else { 'US' }
    if ($cc -notmatch '^[A-Z]{2}$') {
        throw "Invalid Wi-Fi country code: $Country (expected 2-letter ISO code such as US)."
    }
    $hidStr = if ($Hidden) { 'true' } else { 'false' }
    $lines = @(
        '# Optional OSCAR Wi-Fi staging seed (WPA2/WPA3-Personal; consumed and removed on first boot)',
        ('WIFI_SSID=' + (ConvertTo-OscarWifiSeedDoubleQuote $cleanSsid)),
        ('WIFI_SECURITY="' + $sec + '"'),
        ('WIFI_COUNTRY="' + $cc + '"'),
        ('WIFI_HIDDEN="' + $hidStr + '"')
    )
    if ($sec -eq 'wpa2-psk') {
        if ($Password -match '^[0-9a-fA-F]{64}$') {
            $pskHex = $Password.ToLowerInvariant()
        } else {
            if ($Password.Length -lt 8 -or $Password.Length -gt 63 -or ($Password -match '[\x00-\x1F\x7F]')) {
                throw 'WPA2 Wi-Fi passphrase must be 8-63 printable characters (or a 64-hex PSK).'
            }
            $pskHex = Get-OscarWpa2PskHex -Ssid $cleanSsid -Passphrase $Password
        }
        $lines += ('WIFI_PSK="' + $pskHex + '"')
    } elseif ($sec -eq 'wpa3-sae') {
        if ($Password.Length -lt 8 -or $Password.Length -gt 63 -or ($Password -match '[\x00-\x1F\x7F]')) {
            throw 'WPA3-SAE Wi-Fi passphrase must be 8-63 printable characters.'
        }
        $lines += ('WIFI_PASSWORD=' + (ConvertTo-OscarWifiSeedDoubleQuote $Password))
    }
    return (($lines -join "`n") + "`n")
}
