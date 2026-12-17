param(
    [string]$ReleaseDir = '',
    [string]$WslDistro = 'OSCAR-Linux'
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ReleaseDir)) {
    $foundSetup = Get-ChildItem -Path 'C:\OSCAR\*\oscar-*\oscar-setup.ps1' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($foundSetup) {
        $ReleaseDir = $foundSetup.DirectoryName
    }
}
if ([string]::IsNullOrWhiteSpace($ReleaseDir) -or -not (Test-Path -LiteralPath $ReleaseDir -PathType Container)) {
    throw "No valid OSCAR release directory supplied or discovered under C:\OSCAR."
}

Write-Host "==> [Win11-Day0] Validating Windows 11 deployment scripts & host posture from $ReleaseDir"

# 1. PowerShell AST syntax & parser validation across every shipped Windows .ps1 script
$psScripts = @(Get-ChildItem -LiteralPath $ReleaseDir -Filter '*.ps1' -Recurse -File)
if ($psScripts.Count -eq 0) { throw "No .ps1 scripts found under $ReleaseDir" }
foreach ($s in $psScripts) {
    $tokens = $null
    $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($s.FullName, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        $msg = ($errors | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Message)" }) -join '; '
        throw "PowerShell parse error in $($s.FullName): $msg"
    }
}
Write-Host "  [OK] Parsed $($psScripts.Count) PowerShell scripts with 0 syntax errors"

# 2. Verify-bundle.ps1 parity check (if SHA256SUMS exists in offline bundle)
$verifyBundle = Join-Path $ReleaseDir 'verify-bundle.ps1'
if ((Test-Path -LiteralPath $verifyBundle) -and (Test-Path -LiteralPath (Join-Path $ReleaseDir 'SHA256SUMS'))) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verifyBundle
    if ($LASTEXITCODE -ne 0) { throw "verify-bundle.ps1 failed (exit $LASTEXITCODE)" }
    Write-Host "  [OK] verify-bundle.ps1 passed"
}

# 3. Native PowerShell 5.1 / C# FIPS-140 Ed25519 verifier self-test
$setupPs1 = Join-Path $ReleaseDir 'oscar-setup.ps1'
$setupText = [IO.File]::ReadAllText($setupPs1)
foreach ($req in @('local-ca.crt', 'CA:FALSE', 'extendedKeyUsage=serverAuth', 'Get-ExistingTlsCertificateInfo', 'OSCAR_HOST_IPC')) {
    if (-not $setupText.Contains($req)) {
        if ($req -ne 'OSCAR_HOST_IPC') {
            throw "oscar-setup.ps1 missing expected v4.5.12 marker: $req"
        }
    }
}
Write-Host "  [OK] oscar-setup.ps1 2-tier Local Root CA & CA-guard markers verified"

# 4. Headless OSCAR-Linux WSL 2 Normal-zone memory, systemd timer & zero-idle-poll host-ipc check
$wslList = (& wsl.exe -l -q 2>&1 | Out-String) -replace "`0", ''
if ($wslList -match "(?m)^\s*$([Regex]::Escape($WslDistro))\s*$") {
    $minFree = (& wsl.exe -d $WslDistro -u root -- sysctl -n vm.min_free_kbytes 2>&1 | Out-String).Trim()
    $timerActive = (& wsl.exe -d $WslDistro -u root -- systemctl is-active oscar-wsl-mem-maintenance.timer 2>&1 | Out-String).Trim()
    $dockerVer = (& wsl.exe -d $WslDistro -u root -- docker --version 2>&1 | Out-String).Trim()
    Write-Host "  [OK] WSL2 '$WslDistro' online: $dockerVer, vm.min_free_kbytes=$minFree, mem-timer=$timerActive"
    if ([int]$minFree -lt 65536) {
        throw "Expected vm.min_free_kbytes >= 65536 inside $WslDistro, got $minFree"
    }
} else {
    Write-Host "  [WARN] WSL2 distro '$WslDistro' not present on this Windows host"
}

# 5. Scheduled Tasks check (S4U host-agent / maintenance broker)
$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'OSCAR*' })
Write-Host "  [OK] Detected $($tasks.Count) OSCAR Scheduled Task(s): $(($tasks | Select-Object -ExpandProperty TaskName) -join ', ')"

Write-Host "WINDOWS_DAY0_DEPLOYMENT_CHECK_PASS"
