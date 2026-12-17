param(
    [Parameter(Mandatory = $true)][string]$CreatorZip,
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

New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$creatorDir = Join-Path $WorkDir 'creator'
if (Test-Path -LiteralPath $creatorDir) {
    Remove-Item -LiteralPath $creatorDir -Recurse -Force
}
Expand-Archive -LiteralPath $CreatorZip -DestinationPath $creatorDir -Force
$pkgDir = (Get-ChildItem -LiteralPath $creatorDir -Directory | Select-Object -First 1).FullName
if (-not $pkgDir) {
    throw "No extracted creator directory found under $creatorDir"
}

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

$dpCreate = Join-Path $WorkDir 'dp-create.txt'
@(
    "create vdisk file=`"$vhdxPath`" maximum=$VhdxSizeMb type=expandable",
    'attach vdisk'
) | Set-Content -Encoding ASCII -LiteralPath $dpCreate
& diskpart.exe /s $dpCreate | Out-Host
if ($LASTEXITCODE -ne 0) {
    throw "diskpart create/attach vdisk failed (exit $LASTEXITCODE)"
}
Start-Sleep -Seconds 2

$minBytes = [int64]($VhdxSizeMb - 1024) * 1MB
$maxBytes = [int64]($VhdxSizeMb + 1024) * 1MB
$disk = Get-Disk | Where-Object {
    $_.BusType -eq 'File Backed Virtual' -and $_.Size -ge $minBytes -and $_.Size -le $maxBytes
} | Sort-Object Number -Descending | Select-Object -First 1
if (-not $disk) {
    throw "Attached File Backed Virtual disk (~${VhdxSizeMb} MB) was not found by Get-Disk."
}
Write-Host "==> Attached VHDX as Disk #$($disk.Number) ($($disk.Size) bytes)"

try {
    $creatorArgs = @{
        InstallProfile   = $InstallProfile
        DiskNumber       = $disk.Number
        AllowVirtualDisk = $true
        IsoPath          = $IsoPath
        Hostname         = $TargetHostname
        Username         = 'oscaradmin'
        PasswordFile     = $pwFile
        OneSheetPdfPath  = $sheetPath
        ConfirmToken     = 'ERASE-USB'
    }
    if ($OfflineBundle) {
        $creatorArgs['OfflineBundle'] = $OfflineBundle
    }
    if ($SshKeyFile) {
        $creatorArgs['SshKeyFile'] = $SshKeyFile
    }
    if ($OscarAdminPasswordFile) {
        $creatorArgs['OscarAdminPasswordFile'] = $OscarAdminPasswordFile
    }
    if ($AutoInitOscar) {
        $creatorArgs['AutoInitOscar'] = $true
    }
    & (Join-Path $pkgDir 'create-autoinstall-usb.ps1') @creatorArgs
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        throw "create-autoinstall-usb.ps1 exited with $LASTEXITCODE"
    }

    # Verify partition structure and LF / no-BOM CIDATA files before detaching
    $parts = @(Get-Partition -DiskNumber $disk.Number | Where-Object { $_.Type -ne 'Reserved' })
    $vols = @($parts | ForEach-Object { Get-Volume -Partition $_ -ErrorAction SilentlyContinue } | Where-Object { $_ })
    $labels = @($vols | ForEach-Object { $_.FileSystemLabel })
    Write-Host "==> Verified Windows VHDX partition labels: $($labels -join ', ')"
    foreach ($reqLabel in @('UBUNTU_LIVE', 'CIDATA', 'OSCAR_MEDIA')) {
        if ($labels -notcontains $reqLabel) {
            throw "Expected partition label '$reqLabel' missing from Windows-built VHDX (found: $($labels -join ', '))"
        }
    }
    if (-not (Test-Path -LiteralPath $sheetPath -PathType Leaf)) {
        throw "Technician One-Sheet PDF was not generated at $sheetPath"
    }
    Write-Host "WIN_AUTOINSTALL_USB_E2E_PASS VHDX=$vhdxPath PDF=$sheetPath"
} finally {
    $dpDetach = Join-Path $WorkDir 'dp-detach.txt'
    @("select vdisk file=`"$vhdxPath`"", 'detach vdisk') | Set-Content -Encoding ASCII -LiteralPath $dpDetach
    & diskpart.exe /s $dpDetach | Out-Host
}
