param(
    [Parameter(Mandatory = $true)][string]$OscarCtlPath,
    [Parameter(Mandatory = $true)][string]$IsoPath,
    [string]$OfflineBundle = '',
    [string]$SshKeyFile = '',
    [string]$OscarAdminPasswordFile = '',
    [switch]$AutoInitOscar,
    [string]$WorkDir = 'C:\Temp\oscar-usb-test',
    [ValidateSet('server', 'desktop')][string]$InstallProfile = 'server',
    [string]$TargetHostname = 'oscar-win-usb',
    [int]$VhdxSizeMb = 10240
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $OscarCtlPath -PathType Leaf)) {
    throw "oscar-ctl executable not found at $OscarCtlPath"
}
if (-not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) {
    throw "Ubuntu ISO not found at $IsoPath"
}

New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

$vhdxPath = Join-Path $WorkDir ("win-autoinstall-" + $InstallProfile + ".vhdx")
if (Test-Path -LiteralPath $vhdxPath) {
    try {
        $dpClean = Join-Path $WorkDir 'dp-clean.txt'
        @("select vdisk file=`"$vhdxPath`"", 'detach vdisk') | Set-Content -Encoding ASCII -LiteralPath $dpClean
        $null = & diskpart.exe /s $dpClean 2>&1
    } catch {}
    Remove-Item -LiteralPath $vhdxPath -Force
}

$pwFile = Join-Path $WorkDir 'admin-pw.txt'
[IO.File]::WriteAllText($pwFile, "OscarWinUsb!2026`n", (New-Object System.Text.UTF8Encoding($false)))
$sheetPath = Join-Path $WorkDir ("win-onesheet-" + $InstallProfile + ".pdf")
if (Test-Path -LiteralPath $sheetPath) { Remove-Item -LiteralPath $sheetPath -Force }

$sizeGiB = [Math]::Max(8, [int][Math]::Ceiling($VhdxSizeMb / 1024.0))
if ($InstallProfile -eq 'desktop' -and $sizeGiB -lt 16) {
    $sizeGiB = 16
}

$cliArgs = @(
    'image',
    '--profile', $InstallProfile,
    '--iso', $IsoPath,
    '--output-image', $vhdxPath,
    '--image-size-gib', "$sizeGiB",
    '--hostname', $TargetHostname,
    '--username', 'oscaradmin',
    '--password-file', $pwFile,
    '--one-sheet-pdf', $sheetPath,
    '--unattended',
    '--confirm', 'ERASE-USB'
)
if ($OfflineBundle) {
    $cliArgs += @('--offline-bundle', $OfflineBundle)
}
if ($SshKeyFile) {
    $cliArgs += @('--ssh-key-file', $SshKeyFile)
}
if ($OscarAdminPasswordFile) {
    $cliArgs += @('--oscar-admin-password-file', $OscarAdminPasswordFile)
}
if ($AutoInitOscar) {
    $cliArgs += '--auto-init-oscar'
}

Write-Host "==> Running native oscar-ctl image -> $vhdxPath (${sizeGiB} GiB)"
& $OscarCtlPath @cliArgs
if ($LASTEXITCODE -ne 0) {
    throw "oscar-ctl image exited with $LASTEXITCODE"
}

if (-not (Test-Path -LiteralPath $vhdxPath -PathType Leaf)) {
    throw "Expected output VHDX was not created at $vhdxPath"
}
if (-not (Test-Path -LiteralPath $sheetPath -PathType Leaf)) {
    throw "Technician One-Sheet PDF was not generated at $sheetPath"
}

# Attach built VHDX read-only to verify 3-partition GPT labels, then detach cleanly
$dpAttach = Join-Path $WorkDir 'dp-attach-ro.txt'
@("select vdisk file=`"$vhdxPath`"", 'attach vdisk readonly') | Set-Content -Encoding ASCII -LiteralPath $dpAttach
& diskpart.exe /s $dpAttach | Out-Host
if ($LASTEXITCODE -ne 0) {
    throw "diskpart attach readonly failed (exit $LASTEXITCODE)"
}
Start-Sleep -Seconds 2

try {
    $minBytes = [int64]($sizeGiB - 1) * 1GB
    $maxBytes = [int64]($sizeGiB + 1) * 1GB
    $disk = Get-Disk | Where-Object {
        $_.BusType -eq 'File Backed Virtual' -and $_.Size -ge $minBytes -and $_.Size -le $maxBytes
    } | Sort-Object Number -Descending | Select-Object -First 1
    if (-not $disk) {
        throw "Attached VHDX (~${sizeGiB} GiB) was not found by Get-Disk."
    }
    $parts = @(Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -ne 'Reserved' })
    $vols = @($parts | ForEach-Object { Get-Volume -Partition $_ -ErrorAction SilentlyContinue } | Where-Object { $_ })
    $labels = @($vols | ForEach-Object { $_.FileSystemLabel })
    Write-Host "==> Verified Windows VHDX partition labels: $($labels -join ', ')"
    foreach ($reqLabel in @('UBUNTU_LIVE', 'CIDATA', 'OSCAR_MEDIA')) {
        if ($labels -notcontains $reqLabel) {
            throw "Expected partition label '$reqLabel' missing from Windows-built VHDX (found: $($labels -join ', '))"
        }
    }
    Write-Host "WIN_AUTOINSTALL_USB_E2E_PASS VHDX=$vhdxPath PDF=$sheetPath"
} finally {
    $dpDetach = Join-Path $WorkDir 'dp-detach.txt'
    @("select vdisk file=`"$vhdxPath`"", 'detach vdisk') | Set-Content -Encoding ASCII -LiteralPath $dpDetach
    & diskpart.exe /s $dpDetach | Out-Host
}
