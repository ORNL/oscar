[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or $PSVersionTable.PSVersion.Major -ne 5) {
    throw 'This gate must run under Windows PowerShell 5.1 (powershell.exe).'
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) '..'))
$usbBackupScript = Join-Path $repoRoot 'dist\release\oscar-usb-backup.ps1'
$storageScript = Join-Path $repoRoot 'dist\release\oscar-storage.ps1'
$temporaryRoot = Join-Path ([IO.Path]::GetTempPath()) ('oscar-usb-ps5-' + [Guid]::NewGuid().ToString('N'))

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Get-FunctionSource([System.Management.Automation.Language.ScriptBlockAst]$Ast, [string]$Name) {
    $fn = $Ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name
    }, $true) | Select-Object -First 1
    Assert-True ($null -ne $fn) "Could not locate function $Name in AST."
    return $fn.Extent.Text
}

try {
    New-Item -ItemType Directory -Path $temporaryRoot -Force | Out-Null

    # --------------------------------------------------------------------------
    # 1. PowerShell 5.1 AST parse, pure ASCII, LF, no BOM, and forbidden-API gate
    # --------------------------------------------------------------------------
    $rawBytes = [IO.File]::ReadAllBytes($usbBackupScript)
    Assert-True (-not ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)) `
        'oscar-usb-backup.ps1 must not contain a UTF-8 BOM.'
    foreach ($b in $rawBytes) {
        Assert-True ($b -lt 128) 'oscar-usb-backup.ps1 must be pure ASCII.'
    }

    $tokens = $null
    $parseErrors = $null
    $usbAst = [Management.Automation.Language.Parser]::ParseFile($usbBackupScript, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -ne 0) {
        throw "PowerShell 5.1 parser rejected oscar-usb-backup.ps1: $($parseErrors[0].Message)"
    }

    $usbSrc = [IO.File]::ReadAllText($usbBackupScript)
    foreach ($forbidden in @('Path]::GetRelativePath', 'Path]::IsPathFullyQualified', 'cat /run/secrets/', 'cmd.exe', 'oscar-storage-$depId.lock')) {
        Assert-True (-not $usbSrc.Contains($forbidden)) "oscar-usb-backup.ps1 contains forbidden token: $forbidden"
    }

    $fnNames = @{}
    foreach ($fnAst in $usbAst.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $fnNames[$fnAst.Name] = $true
    }
    foreach ($requiredFn in @(
        'Test-RunningAsAdministrator',
        'Test-ValidLockDeploymentId',
        'Protect-AdministratorLockPath',
        'Assert-AdministratorLockFile',
        'Acquire-StorageLock',
        'Invoke-Compose',
        'Resolve-SnapshotPostgresTarPath',
        'Get-ArchiveDayTreeSignature',
        'Test-UsbSnapshotPayload',
        'Invoke-Sync',
        'Invoke-Verify',
        'Invoke-Restore'
    )) {
        Assert-True ($fnNames.ContainsKey($requiredFn)) "oscar-usb-backup.ps1 is missing required function: $requiredFn"
    }

    $syncSrc = Get-FunctionSource $usbAst 'Invoke-Sync'
    $verifySrc = Get-FunctionSource $usbAst 'Invoke-Verify'
    $payloadVerifySrc = Get-FunctionSource $usbAst 'Test-UsbSnapshotPayload'
    $restoreSrc = Get-FunctionSource $usbAst 'Invoke-Restore'

    # --------------------------------------------------------------------------
    # 2. Issue #131: Verify BEFORE commit & prune, copy-on-write packs, rollback
    # --------------------------------------------------------------------------
    $verifyCallIdx = $syncSrc.IndexOf('Test-UsbSnapshotPayload -BackupRoot $backupRoot -SnapId $snapId -SnapDir $workDir -KeyFull $keyPath', [StringComparison]::Ordinal)
    $moveSnapIdx = $syncSrc.IndexOf('Move-Item -LiteralPath $workDir -Destination $finalSnapDir -Force', [StringComparison]::Ordinal)
    $verifiedFileIdx = $syncSrc.IndexOf("(Join-Path `$finalSnapDir 'VERIFIED')", [StringComparison]::Ordinal)
    $latestMoveIdx = $syncSrc.IndexOf("Move-Item -LiteralPath `$latestTmp -Destination (Join-Path `$backupRoot 'LATEST') -Force", [StringComparison]::Ordinal)
    $catalogCommitIdx = $syncSrc.IndexOf('Move-Item -LiteralPath $stagedCatalogPath -Destination $catalogFile -Force', [StringComparison]::Ordinal)
    $gcOldSnapsIdx = $syncSrc.IndexOf('foreach ($oldDir in @(Get-ChildItem -LiteralPath $snapshotsDir -Directory', [StringComparison]::Ordinal)
    $gcArchiveIdx = $syncSrc.IndexOf("foreach (`$oldArch in @(Get-ChildItem -LiteralPath `$archivePacksDir -File -Filter 'archive-*.tar'", [StringComparison]::Ordinal)
    $gcStateIdx = $syncSrc.IndexOf("foreach (`$oldSt in @(Get-ChildItem -LiteralPath `$statePacksDir -File -Filter 'pack-*.tar'", [StringComparison]::Ordinal)

    Assert-True ($verifyCallIdx -gt 0 -and $moveSnapIdx -gt $verifyCallIdx) 'Invoke-Sync must run Test-UsbSnapshotPayload BEFORE moving $workDir into snapshots/.'
    Assert-True ($verifiedFileIdx -gt $moveSnapIdx -and $latestMoveIdx -gt $verifiedFileIdx) 'Invoke-Sync must write VERIFIED and atomically move LATEST only after pre-commit verify.'
    Assert-True ($catalogCommitIdx -gt $latestMoveIdx) 'Invoke-Sync must commit staged catalog.tsv only AFTER LATEST moves.'
    Assert-True ($gcOldSnapsIdx -gt $catalogCommitIdx -and $gcArchiveIdx -gt $catalogCommitIdx -and $gcStateIdx -gt $catalogCommitIdx) `
        'Invoke-Sync must prune prior snapshots and unreferenced archive/state packs strictly POST-COMMIT.'
    Assert-True ($syncSrc.Contains('$packName = "archive-$dateStr-$snapId.tar"')) `
        'Invoke-Sync must write generation-suffixed archive packs instead of overwriting existing archive packs in place.'
    Assert-True ($syncSrc.Contains('if (-not $committed -and')) `
        'Invoke-Sync finally block must roll back uncommitted staging artifacts on failure without touching LATEST.'

    # Behavioral unit test for Test-UsbSnapshotPayload (legacy + versioned pack names, tamper rejection, traversal rejection)
    $verifyHelpersSrc = @(
        (Get-FunctionSource $usbAst 'Get-FileSha256Lower'),
        (Get-FunctionSource $usbAst 'Get-HmacBase64'),
        (Get-FunctionSource $usbAst 'Format-TarDirectoryArg'),
        (Get-FunctionSource $usbAst 'Resolve-SnapshotPostgresTarPath'),
        $payloadVerifySrc
    ) -join "`n"
    & {
        $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $TarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
        function Fail([string]$Message) { throw $Message }
        function Get-OscarVersion { return '4.1.0' }
        function Protect-OscarSecretPath([string]$Path, [string]$DockerUsersAccess = 'None') {}
        function Invoke-ProcessPipeline([string[]]$FileNames, [object[]]$ArgVectors) { return 0 }
        function Invoke-FileToProcess([string]$InputFile, [string]$FileName, [string[]]$Arguments) {
            return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
        }
        function docker { $global:LASTEXITCODE = 0 }
        Invoke-Expression $verifyHelpersSrc

        $bRoot = Join-Path $temporaryRoot 'verify-131\OSCAR-Backup'
        $snapId = '20261204T120000Z-abcd1234'
        $stagedDir = Join-Path $bRoot "snapshots\$snapId.partial"
        New-Item -ItemType Directory -Path $stagedDir, (Join-Path $bRoot 'packs\postgres'), (Join-Path $bRoot 'packs\archive'), (Join-Path $bRoot 'packs\state') -Force | Out-Null
        $keyFile = Join-Path $temporaryRoot 'verify-131\backup-key.txt'
        [IO.File]::WriteAllText($keyFile, "super-secret-test-key`n", $Utf8NoBom)

        $pgPack = Join-Path $bRoot "packs\postgres\pg-$snapId.tar"
        $legacyArch = Join-Path $bRoot 'packs\archive\archive-2026-10-01.tar'
        $genArch = Join-Path $bRoot "packs\archive\archive-2026-10-02-$snapId.tar"
        $statePack = Join-Path $bRoot 'packs\state\pack-2026-12-04-000001.tar'
        foreach ($pk in @($pgPack, $legacyArch, $genArch, $statePack)) {
            [IO.File]::WriteAllText($pk, "payload-$pk`n", $Utf8NoBom)
            $sha = Get-FileSha256Lower $pk
            [IO.File]::WriteAllText("$pk.sha256", "$sha  $(Split-Path -Leaf $pk)`n", $Utf8NoBom)
        }
        $packIdxLines = @(
            "$(Get-FileSha256Lower $legacyArch)  packs/archive/archive-2026-10-01.tar",
            "$(Get-FileSha256Lower $genArch)  packs/archive/archive-2026-10-02-$snapId.tar",
            "$(Get-FileSha256Lower $pgPack)  packs/postgres/pg-$snapId.tar",
            "$(Get-FileSha256Lower $statePack)  packs/state/pack-2026-12-04-000001.tar"
        )
        [IO.File]::WriteAllText((Join-Path $stagedDir 'pack-index.txt'), (($packIdxLines -join "`n") + "`n"), $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $stagedDir 'epoch.json'), "{`"snapshotId`":`"$snapId`"}`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $stagedDir 'deployment-secrets.tar.gz.enc'), "enc-bytes`n", $Utf8NoBom)

        $sumLines = New-Object 'System.Collections.Generic.List[string]'
        foreach ($f in @(Get-ChildItem -LiteralPath $stagedDir -File | Sort-Object Name)) {
            [void]$sumLines.Add("$(Get-FileSha256Lower $f.FullName)  ./$($f.Name)")
        }
        $sumsFile = Join-Path $stagedDir 'SHA256SUMS'
        [IO.File]::WriteAllText($sumsFile, (($sumLines.ToArray() -join "`n") + "`n"), $Utf8NoBom)
        $hmacVal = Get-HmacBase64 ([IO.File]::ReadAllBytes($sumsFile)) $keyFile
        [IO.File]::WriteAllText((Join-Path $stagedDir 'SHA256SUMS.hmac'), "$hmacVal`n", $Utf8NoBom)

        # Valid staged snapshot with both legacy and generation-suffixed archive packs MUST pass
        Test-UsbSnapshotPayload -BackupRoot $bRoot -SnapId $snapId -SnapDir $stagedDir -KeyFull $keyFile -Deep

        # Tampering with a staged file MUST fail closed
        [IO.File]::AppendAllText((Join-Path $stagedDir 'epoch.json'), 'tamper', $Utf8NoBom)
        $tamperRejected = $false
        try { Test-UsbSnapshotPayload -BackupRoot $bRoot -SnapId $snapId -SnapDir $stagedDir -KeyFull $keyFile } catch { $tamperRejected = $_.Exception.Message.Contains('SHA-256 mismatch') }
        Assert-True $tamperRejected 'Test-UsbSnapshotPayload accepted a tampered staged snapshot file.'

        # Path traversal in pack-index.txt MUST fail closed
        [IO.File]::WriteAllText((Join-Path $stagedDir 'epoch.json'), "{`"snapshotId`":`"$snapId`"}`n", $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $stagedDir 'pack-index.txt'), "$(Get-FileSha256Lower $pgPack)  packs/archive/../../evil.tar`n", $Utf8NoBom)
        $sumLines2 = New-Object 'System.Collections.Generic.List[string]'
        foreach ($f in @(Get-ChildItem -LiteralPath $stagedDir -File | Where-Object { $_.Name -cnotin @('SHA256SUMS', 'SHA256SUMS.hmac') } | Sort-Object Name)) {
            [void]$sumLines2.Add("$(Get-FileSha256Lower $f.FullName)  ./$($f.Name)")
        }
        [IO.File]::WriteAllText($sumsFile, (($sumLines2.ToArray() -join "`n") + "`n"), $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $stagedDir 'SHA256SUMS.hmac'), "$(Get-HmacBase64 ([IO.File]::ReadAllBytes($sumsFile)) $keyFile)`n", $Utf8NoBom)
        $travRejected = $false
        try { Test-UsbSnapshotPayload -BackupRoot $bRoot -SnapId $snapId -SnapDir $stagedDir -KeyFull $keyFile } catch { $travRejected = $_.Exception.Message.Contains('Malformed or unsafe pack-index.txt') }
        Assert-True $travRejected 'Test-UsbSnapshotPayload accepted path traversal in pack-index.txt.'
    }

    # --------------------------------------------------------------------------
    # 3. Issue #132: Unified storage lock (<depId>.lock) + restore lock acquisition
    # --------------------------------------------------------------------------
    Assert-True ($usbSrc.Contains('Join-Path $lockDir "$depId.lock"')) 'Acquire-StorageLock must use unified $depId.lock matching oscar-storage.ps1.'
    Assert-True ($restoreSrc.Contains('Acquire-StorageLock -DeploymentId $initialLockDepId') -and
        $restoreSrc.Contains('Acquire-StorageLock -DeploymentId $restoredDepId')) `
        'Invoke-Restore must acquire the unified deployment storage lock (handling both initialized and cold-host restores).'

    $lockHelpersSrc = @(
        (Get-FunctionSource $usbAst 'Assert-SafeOperatorPath'),
        (Get-FunctionSource $usbAst 'Get-EnvFileValue'),
        (Get-FunctionSource $usbAst 'Test-RunningAsAdministrator'),
        (Get-FunctionSource $usbAst 'Test-ValidLockDeploymentId'),
        (Get-FunctionSource $usbAst 'Protect-AdministratorLockPath'),
        (Get-FunctionSource $usbAst 'Assert-AdministratorLockFile'),
        (Get-FunctionSource $usbAst 'Acquire-StorageLock')
    ) -join "`n"
    & {
        $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $ScriptRoot = Join-Path $temporaryRoot 'lock-132-script'
        $lockTestDir = Join-Path $temporaryRoot 'lock-132-locks'
        New-Item -ItemType Directory -Path $ScriptRoot -Force | Out-Null
        $testDepId = '33333333-4444-4555-8666-777777777777'
        [IO.File]::WriteAllText((Join-Path $ScriptRoot '.env'), "OSCAR_DEPLOYMENT_ID=$testDepId`n", $Utf8NoBom)

        $prevNonAdmin = $env:OSCAR_USB_BACKUP_ALLOW_NONADMIN
        $prevLockDir = $env:OSCAR_STORAGE_LOCK_DIR
        $prevLockWait = $env:OSCAR_USB_LOCK_WAIT_SECONDS
        $env:OSCAR_USB_BACKUP_ALLOW_NONADMIN = '1'
        $env:OSCAR_STORAGE_LOCK_DIR = $lockTestDir
        $env:OSCAR_USB_LOCK_WAIT_SECONDS = '1'
        try {
            function Fail([string]$Message) { throw $Message }
            Invoke-Expression $lockHelpersSrc

            $expectedLockFile = Join-Path $lockTestDir "$testDepId.lock"
            $stream1 = Acquire-StorageLock
            try {
                Assert-True (Test-Path -LiteralPath $expectedLockFile -PathType Leaf) "Unified lock file was not created at $expectedLockFile."
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $lockTestDir "oscar-storage-$testDepId.lock"))) 'Legacy oscar-storage-<depId>.lock must not be created.'

                # Contending acquisition MUST fail while stream1 is held
                $contended = $false
                $contendError = ''
                try {
                    $stream2 = Acquire-StorageLock
                    if ($null -ne $stream2) { $stream2.Dispose() }
                } catch {
                    $contendError = $_.Exception.Message
                    $contended = $contendError.Contains('holding lock')
                }
                Assert-True $contended "Second Acquire-StorageLock call did not fail with expected exclusive-lock error (actual error: '$contendError')."
            } finally {
                $stream1.Dispose()
            }

            # Re-acquiring after release MUST succeed
            $stream3 = Acquire-StorageLock -DeploymentId $testDepId
            $stream3.Dispose()

            # Invalid deployment ID MUST be rejected
            $badDepRejected = $false
            try { [void](Acquire-StorageLock -DeploymentId '..\escape') } catch { $badDepRejected = $_.Exception.Message.Contains('OSCAR_DEPLOYMENT_ID is invalid') }
            Assert-True $badDepRejected 'Acquire-StorageLock accepted an invalid deployment ID.'

            # Reparse point (junction) inside lock path MUST be rejected
            $juncTarget = Join-Path $temporaryRoot 'lock-132-junc-target'
            $juncLockDir = Join-Path $temporaryRoot 'lock-132-junc-dir'
            New-Item -ItemType Directory -Path $juncTarget -Force | Out-Null
            New-Item -ItemType Junction -Path $juncLockDir -Target $juncTarget | Out-Null
            $env:OSCAR_STORAGE_LOCK_DIR = $juncLockDir
            $juncRejected = $false
            try { [void](Acquire-StorageLock -DeploymentId $testDepId) } catch { $juncRejected = $_.Exception.Message.Contains('reparse point') }
            Assert-True $juncRejected 'Acquire-StorageLock accepted a junction/reparse point lock directory.'
        } finally {
            $env:OSCAR_USB_BACKUP_ALLOW_NONADMIN = $prevNonAdmin
            $env:OSCAR_STORAGE_LOCK_DIR = $prevLockDir
            $env:OSCAR_USB_LOCK_WAIT_SECONDS = $prevLockWait
        }
    }

    # --------------------------------------------------------------------------
    # 4. Issue #133: Windows .tree archive day-pack signature parity & invalidation
    # --------------------------------------------------------------------------
    Assert-True ($syncSrc.Contains('Get-ArchiveDayTreeSignature') -and $syncSrc.Contains('.tree')) `
        'Invoke-Sync must compute and compare .tree archive day-pack signatures matching Linux.'
    $treeSigFnSrc = Get-FunctionSource $usbAst 'Get-ArchiveDayTreeSignature'
    & {
        $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        Invoke-Expression $treeSigFnSrc

        $dayRoot = Join-Path $temporaryRoot 'tree-133\date=2026-10-01'
        $pRaw = Join-Path $dayRoot 'profile=RAW_GATED'
        $pComp = Join-Path $dayRoot 'profile=COMPACTED'
        New-Item -ItemType Directory -Path $pRaw, $pComp -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $pRaw 'gen-001.parquet'), '1234567890', $Utf8NoBom)
        [IO.File]::WriteAllText((Join-Path $pComp 'gen-002.parquet'), 'abcd', $Utf8NoBom)

        $sig1 = Get-ArchiveDayTreeSignature $dayRoot
        # Compute exact Linux `find -printf '%P\t%s\n' | LC_ALL=C sort | sha256sum` expectation
        $expectedPayload = "profile=COMPACTED/gen-002.parquet`t4`nprofile=RAW_GATED/gen-001.parquet`t10`n"
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $expectedHex = ([BitConverter]::ToString($sha.ComputeHash($Utf8NoBom.GetBytes($expectedPayload))).Replace('-', '').ToLowerInvariant())
        } finally { $sha.Dispose() }
        Assert-True ($sig1 -ceq $expectedHex) "Get-ArchiveDayTreeSignature ($sig1) did not match Linux LC_ALL=C tree signature ($expectedHex)."

        # Compaction / file replacement MUST change tree signature
        [IO.File]::WriteAllText((Join-Path $pRaw 'gen-001.parquet'), '1234567890-compacted', $Utf8NoBom)
        $sig2 = Get-ArchiveDayTreeSignature $dayRoot
        Assert-True ($sig2 -cne $sig1) 'Get-ArchiveDayTreeSignature did not detect compacted file size change.'

        # Empty directory MUST match SHA-256 of empty stream (Linux parity)
        $emptyDay = Join-Path $temporaryRoot 'tree-133\date=2026-10-02'
        New-Item -ItemType Directory -Path $emptyDay -Force | Out-Null
        Assert-True ((Get-ArchiveDayTreeSignature $emptyDay) -ceq 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855') `
            'Get-ArchiveDayTreeSignature empty-directory digest did not match Linux.'
    }

    # --------------------------------------------------------------------------
    # 5. Issue #134: Windows USB restore parity (pre-restore copy, exit codes,
    #    timeline validation, and Invoke-Compose -AllowFailure)
    # --------------------------------------------------------------------------
    Assert-True (-not $restoreSrc.Contains("try { Invoke-Compose @('stop', 'gateway', 'oscar', 'postgres') } catch {}")) `
        'Invoke-Restore must not wrap Invoke-Compose (which calls exit 1 on Fail) in an ineffective try/catch.'
    Assert-True ($restoreSrc.Contains("Invoke-Compose @('stop', 'gateway', 'oscar', 'postgres') -AllowFailure")) `
        'Invoke-Restore must call Invoke-Compose ... -AllowFailure for best-effort compose stop.'
    $safetyIdx = $restoreSrc.IndexOf('pre-restore-usb-$snapId', [StringComparison]::Ordinal)
    $envOverwriteIdx = $restoreSrc.IndexOf("[System.IO.File]::WriteAllText((Join-Path `$ScriptRoot '.env')", [StringComparison]::Ordinal)
    $rmSecretsIdx = $restoreSrc.IndexOf('Remove-Item -LiteralPath $dst -Recurse -Force', [StringComparison]::Ordinal)
    Assert-True ($safetyIdx -gt 0 -and $envOverwriteIdx -gt $safetyIdx -and $rmSecretsIdx -gt $safetyIdx) `
        'Invoke-Restore must create pre-restore-usb-$snapId safety copy BEFORE overwriting .env or removing secrets/tls.'
    Assert-True ($restoreSrc.Contains('Protect-OscarSecretPath -Path $safetyDir -DockerUsersAccess ''None''')) `
        'Invoke-Restore must protect pre-restore-usb-$snapId with administrator-only ACLs.'

    # Verify native exit-code checks on docker load, docker volume create, state reset, and timeline validation
    Assert-True ($restoreSrc.Contains('Failed loading offline container images from')) 'Invoke-Restore must check $LASTEXITCODE after docker load.'
    Assert-True ($restoreSrc.Contains('Failed creating Docker volume $vol')) 'Invoke-Restore must check $LASTEXITCODE after docker volume create.'
    Assert-True ($restoreSrc.Contains('Failed clearing target OSCAR state volume')) 'Invoke-Restore must check $LASTEXITCODE after clearing /state volume.'
    Assert-True ($restoreSrc.Contains('Failed creating temporary restore scratch volume')) 'Invoke-Restore must check $LASTEXITCODE after creating scratch volume.'
    Assert-True (-not $restoreSrc.Contains('"/var/lib/postgresql/$pgMajor/docker" | Out-Null')) 'Invoke-Restore must capture (not discard) oscar-prepare-restore timeline output.'
    Assert-True ($restoreSrc.Contains("if (`$srcTl -notmatch '^[1-9][0-9]*`$') { Fail `"Invalid source PostgreSQL timeline: `$srcTl`" }")) `
        'Invoke-Restore must validate the positive integer PostgreSQL source timeline from oscar-prepare-restore.'

    # Behavioral unit test of Invoke-Compose -AllowFailure vs fail-closed default
    $composeFnSrc = Get-FunctionSource $usbAst 'Invoke-Compose'
    & {
        $ScriptRoot = $temporaryRoot
        function Fail([string]$Message) { throw $Message }
        function docker { $global:LASTEXITCODE = 1 }
        Invoke-Expression $composeFnSrc

        # Best-effort stop MUST NOT call Fail when docker exits non-zero
        Invoke-Compose @('stop', 'gateway', 'oscar', 'postgres') -AllowFailure

        # Default (without -AllowFailure) MUST fail closed
        $failedClosed = $false
        try { Invoke-Compose @('stop', 'postgres') } catch { $failedClosed = $_.Exception.Message.Contains('failed with exit code 1') }
        Assert-True $failedClosed 'Invoke-Compose without -AllowFailure did not fail closed on non-zero docker exit code.'
        $global:LASTEXITCODE = 0
    }

    # --------------------------------------------------------------------------
    # 6. Issue #234: Stopped-stack agent quiescence, continual-task repointing,
    #    and clean scheduled-sync skip when PostgreSQL is stopped
    # --------------------------------------------------------------------------
    $installAgentSrc = Get-FunctionSource $usbAst 'Invoke-InstallAgent'
    $agentTickSrc = Get-FunctionSource $usbAst 'Invoke-AgentTick'
    $agentWatchSrc = Get-FunctionSource $usbAst 'Invoke-AgentWatch'
    Assert-True (-not $installAgentSrc.Contains('continual-run')) 'Invoke-InstallAgent must never repoint OSCAR-ContinualBackup to nonexistent continual-run.'
    Assert-True ($installAgentSrc.Contains('sync -IfAttached -Scheduled')) 'Invoke-InstallAgent must repoint OSCAR-ContinualBackup to sync -IfAttached -Scheduled.'
    Assert-True ($agentTickSrc.Contains('Get-RunningOscarContainerId') -and $agentWatchSrc.Contains('Get-RunningOscarContainerId')) `
        'Invoke-AgentTick and Invoke-AgentWatch must check Get-RunningOscarContainerId before touching the control directory.'

    # Behavioral test: Invoke-InstallAgent repoints existing OSCAR-ContinualBackup and spawns zero docker run when oscar is stopped
    $installHelpersSrc = @(
        (Get-FunctionSource $usbAst 'Invoke-BoundedContainerIdProbe'),
        (Get-FunctionSource $usbAst 'Get-RunningOscarContainerId'),
        $agentTickSrc,
        $installAgentSrc
    ) -join "`n"
    & {
        $ScriptRoot = Join-Path $temporaryRoot 'install-234-script'
        New-Item -ItemType Directory -Path $ScriptRoot -Force | Out-Null
        $TaskName = 'OSCAR-ContinualBackup'
        $prevSkip = $env:OSCAR_USB_BACKUP_SKIP_TASK
        $env:OSCAR_USB_BACKUP_SKIP_TASK = '0'
        try {
            $script:CapturedContinualArg = ''
            $script:MockDockerCalls = New-Object 'System.Collections.Generic.List[string]'
            function Assert-Administrator {}
            function Get-ScheduledTask([string]$TaskName, $ErrorAction = $null) {
                if ($TaskName -ceq 'OSCAR-ContinualBackup') { return [pscustomobject]@{ TaskName = $TaskName; State = 'Ready' } }
                return $null
            }
            function Stop-ScheduledTask { param($TaskName, $ErrorAction) }
            function Unregister-ScheduledTask { param($TaskName, [switch]$Confirm, $ErrorAction) }
            function Get-CimInstance { return @() }
            function New-ScheduledTaskAction { param($Execute, $Argument, $WorkingDirectory) [pscustomobject]@{ Execute = $Execute; Argument = $Argument; WorkingDirectory = $WorkingDirectory } }
            function New-ScheduledTaskTrigger { return [pscustomobject]@{} }
            function New-ScheduledTaskSettingsSet { return [pscustomobject]@{} }
            function New-ScheduledTaskPrincipal { return [pscustomobject]@{} }
            function Register-ScheduledTask { return [pscustomobject]@{} }
            function Start-ScheduledTask { param($TaskName, $ErrorAction) }
            function Set-ScheduledTask {
                param($TaskName, $Action)
                if ($TaskName -ceq 'OSCAR-ContinualBackup') {
                    $script:CapturedContinualArg = [string]$Action.Argument
                }
                return [pscustomobject]@{}
            }
            function Invoke-ControlDirSh { throw 'Invoke-ControlDirSh must not be called when oscar is stopped.' }
            function docker {
                [void]$script:MockDockerCalls.Add(($args -join ' '))
                $global:LASTEXITCODE = 0
                return @()
            }
            Invoke-Expression $installHelpersSrc
            Invoke-InstallAgent | Out-Null
            Assert-True ($script:CapturedContinualArg.Contains('sync -IfAttached -Scheduled') -and (-not $script:CapturedContinualArg.Contains('continual-run'))) `
                "Invoke-InstallAgent repointed OSCAR-ContinualBackup with unexpected arguments: $($script:CapturedContinualArg)"
            Assert-True (@($script:MockDockerCalls | Where-Object { $_ -match '^run(\s|$)' }).Count -eq 0) `
                "Invoke-InstallAgent invoked docker run while oscar was stopped: $($script:MockDockerCalls -join '; ')"
        } finally {
            if ($null -eq $prevSkip) { Remove-Item Env:OSCAR_USB_BACKUP_SKIP_TASK -ErrorAction SilentlyContinue }
            else { $env:OSCAR_USB_BACKUP_SKIP_TASK = $prevSkip }
        }
    }

    # Subprocess tests with compiled mock docker.exe: stopped oscar & stopped postgres
    $mock234Root = Join-Path $temporaryRoot 'usb-234-subproc'
    $mock234Bin = Join-Path $mock234Root 'bin'
    $mock234Rel = Join-Path $mock234Root 'release'
    $mock234Usb = Join-Path $mock234Root 'usb-drive'
    $mock234Arch = Join-Path $mock234Root 'archive'
    $mock234Locks = Join-Path $mock234Root 'locks'
    $mock234Log = Join-Path $mock234Root 'docker.log'
    New-Item -ItemType Directory -Path $mock234Bin, $mock234Rel, (Join-Path $mock234Rel 'secrets'), (Join-Path $mock234Usb 'OSCAR-Backup'), $mock234Arch, $mock234Locks -Force | Out-Null
    Copy-Item -LiteralPath $usbBackupScript -Destination (Join-Path $mock234Rel 'oscar-usb-backup.ps1') -Force
    $utf8NoBom234 = New-Object System.Text.UTF8Encoding($false)
    $depId234 = '11111111-2222-4333-8444-555555555555'
    [IO.File]::WriteAllText((Join-Path $mock234Rel '.env'), "OSCAR_VERSION=4.3.7`nOSCAR_DEPLOYMENT_ID=$depId234`nOSCAR_ARCHIVE_DIR=$mock234Arch`n", $utf8NoBom234)
    [IO.File]::WriteAllText((Join-Path $mock234Rel 'compose.yaml'), "services:`n  oscar:`n    image: oscar:4.3.7`n", $utf8NoBom234)
    [IO.File]::WriteAllText((Join-Path $mock234Rel 'secrets\backup-key.txt'), "0123456789abcdef0123456789abcdef`n", $utf8NoBom234)
    [IO.File]::WriteAllText((Join-Path $mock234Usb 'OSCAR-Backup\.oscar-usb-backup-root'), "deployment_id=$depId234`n", $utf8NoBom234)
    $mock234Cfg = Join-Path $mock234Root 'usb-backup.json'
    [IO.File]::WriteAllText($mock234Cfg, (@{
        targetPath = $mock234Usb
        mode = 'continual'
        intervalMinutes = 15
        driveLetter = ''
        diskNumber = -1
    } | ConvertTo-Json -Compress), $utf8NoBom234)

    $mockDockerExe234 = Join-Path $mock234Bin 'docker.exe'
    Add-Type -OutputAssembly $mockDockerExe234 -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
public static class Program {
    public static int Main(string[] args) {
        string logPath = Environment.GetEnvironmentVariable("OSCAR_MOCK_DOCKER_LOG");
        if (!string.IsNullOrEmpty(logPath)) {
            File.AppendAllText(logPath, string.Join(" ", args) + Environment.NewLine);
        }
        if (Environment.GetEnvironmentVariable("OSCAR_MOCK_DOCKER_FAIL") == "1") {
            Console.Error.WriteLine("Wsl/Service/E_UNEXPECTED");
            return 1;
        }
        if (args.Length > 0 && args[0] == "run") {
            return 99;
        }
        return 0;
    }
}
'@
    $saved234Env = @{
        PATH                          = $env:PATH
        OSCAR_MOCK_DOCKER_LOG         = $env:OSCAR_MOCK_DOCKER_LOG
        OSCAR_USB_BACKUP_ALLOW_NONADMIN = $env:OSCAR_USB_BACKUP_ALLOW_NONADMIN
        OSCAR_USB_BACKUP_CONFIG       = $env:OSCAR_USB_BACKUP_CONFIG
        OSCAR_STORAGE_LOCK_DIR        = $env:OSCAR_STORAGE_LOCK_DIR
    }
    try {
        $env:PATH = "$mock234Bin;$($saved234Env.PATH)"
        $env:OSCAR_MOCK_DOCKER_LOG = $mock234Log
        $env:OSCAR_USB_BACKUP_ALLOW_NONADMIN = '1'
        $env:OSCAR_USB_BACKUP_CONFIG = $mock234Cfg
        $env:OSCAR_STORAGE_LOCK_DIR = $mock234Locks

        # 6a. agent-tick -StatusOnly when oscar is stopped -> exit 0, zero docker run
        if (Test-Path -LiteralPath $mock234Log) { Remove-Item -LiteralPath $mock234Log -Force }
        & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
            -File (Join-Path $mock234Rel 'oscar-usb-backup.ps1') agent-tick -StatusOnly | Out-Null
        Assert-True ($LASTEXITCODE -eq 0) "oscar-usb-backup.ps1 agent-tick -StatusOnly exited $LASTEXITCODE when oscar was stopped."
        $tickLogLines = @(if (Test-Path -LiteralPath $mock234Log) { [IO.File]::ReadAllLines($mock234Log) })
        Assert-True ($tickLogLines.Count -ge 1 -and (@($tickLogLines | Where-Object { $_ -match '^ps .*label=com\.docker\.compose\.service=oscar.*status=running' }).Count -ge 1)) `
            "oscar-usb-backup.ps1 agent-tick did not probe running oscar container: $($tickLogLines -join '; ')"
        Assert-True (@($tickLogLines | Where-Object { $_ -match '^run(\s|$)' }).Count -eq 0) `
            "oscar-usb-backup.ps1 agent-tick spawned docker run while oscar was stopped: $($tickLogLines -join '; ')"

        # 6b. sync -IfAttached -Scheduled when postgres is stopped -> exit 0, informational skip, zero .partial dirs, zero docker run
        if (Test-Path -LiteralPath $mock234Log) { Remove-Item -LiteralPath $mock234Log -Force }
        $schedOut = (& (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
            -File (Join-Path $mock234Rel 'oscar-usb-backup.ps1') sync -IfAttached -Scheduled 2>&1) -join "`n"
        Assert-True ($LASTEXITCODE -eq 0) "oscar-usb-backup.ps1 sync -IfAttached -Scheduled exited $LASTEXITCODE when postgres was stopped: $schedOut"
        Assert-True ($schedOut.Contains('PostgreSQL container is stopped; skipping scheduled USB backup until OSCAR is started.')) `
            "Scheduled sync skip message missing: $schedOut"
        $schedSnapDir = Join-Path $mock234Usb 'OSCAR-Backup\snapshots'
        $partialDirs = @(if (Test-Path -LiteralPath $schedSnapDir) { Get-ChildItem -LiteralPath $schedSnapDir -Directory -Filter '*.partial' })
        Assert-True ($partialDirs.Count -eq 0) 'Scheduled sync created a partial snapshot directory when postgres was stopped.'
        $schedLogLines = @(if (Test-Path -LiteralPath $mock234Log) { [IO.File]::ReadAllLines($mock234Log) })
        Assert-True (@($schedLogLines | Where-Object { $_ -match '^run(\s|$)' }).Count -eq 0) `
            "Scheduled sync spawned docker run when postgres was stopped: $($schedLogLines -join '; ')"

        # 6c. Manual sync (without -IfAttached -Scheduled) still fails closed when postgres is stopped
        if (Test-Path -LiteralPath $mock234Log) { Remove-Item -LiteralPath $mock234Log -Force }
        $manualErrFile = Join-Path $mock234Root 'manual-sync.err'
        $manualProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', (Join-Path $mock234Rel 'oscar-usb-backup.ps1'), 'sync') -RedirectStandardError $manualErrFile -Wait -PassThru -WindowStyle Hidden
        $manualErrText = if (Test-Path -LiteralPath $manualErrFile) { [IO.File]::ReadAllText($manualErrFile) } else { '' }
        Assert-True ($manualProc.ExitCode -ne 0 -and $manualErrText.Contains('PostgreSQL container must be running to capture an online backup.')) `
            "Manual oscar-usb-backup.ps1 sync did not fail closed on stopped postgres (rc=$($manualProc.ExitCode), err=$manualErrText)."
        $manualPartials = @(if (Test-Path -LiteralPath $schedSnapDir) { Get-ChildItem -LiteralPath $schedSnapDir -Directory -Filter '*.partial' })
        Assert-True ($manualPartials.Count -eq 0) 'Manual sync left behind a partial snapshot directory when postgres was stopped.'
        $manualLogLines = @(if (Test-Path -LiteralPath $mock234Log) { [IO.File]::ReadAllLines($mock234Log) })
        Assert-True (@($manualLogLines | Where-Object { $_ -match '^run(\s|$)' }).Count -eq 0) `
            "Manual sync spawned docker run when postgres was stopped: $($manualLogLines -join '; ')"

        # --------------------------------------------------------------------------
        # 7. v4.4.0 (Gelato): Zero-idle-poll ./host-ipc/usb-backup-control,
        #    helper container caps, v2/events, 7-day scan defaults, & last-verify.json
        # --------------------------------------------------------------------------
        foreach ($v440Token in @(
            '--memory=512m',
            '--pids-limit=256',
            'com.oscar.ephemeral=usb-stage',
            'files/videos/retained-media/v2/events',
            '$fullScanIntervalSec = 604800L',
            'sevenDaysAgoUtc',
            'Write-UsbLastVerifyJson',
            'Remove-OrphanedUsbStageVolumes',
            'vacuumdb -h 127.0.0.1 -p 5432 --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2')) {
            Assert-True ($usbSrc.Contains($v440Token)) "oscar-usb-backup.ps1 is missing v4.4.0 hardening token: $v440Token"
        }

        # 7a. When host-ipc\usb-backup-control exists and idle -> agent-tick -StatusOnly spawns ZERO docker.exe processes!
        $ipcUsbDir = Join-Path $mock234Rel 'host-ipc\usb-backup-control'
        New-Item -ItemType Directory -Path $ipcUsbDir -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'dist\release\oscar-windows-runtime.ps1') -Destination (Join-Path $mock234Rel 'oscar-windows-runtime.ps1') -Force
        if (Test-Path -LiteralPath $mock234Log) { Remove-Item -LiteralPath $mock234Log -Force }
        & (Join-Path $PSHOME 'powershell.exe') -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
            -File (Join-Path $mock234Rel 'oscar-usb-backup.ps1') agent-tick -StatusOnly | Out-Null
        Assert-True ($LASTEXITCODE -eq 0) "oscar-usb-backup.ps1 agent-tick -StatusOnly exited $LASTEXITCODE in ./host-ipc/ mode."
        Assert-True (-not (Test-Path -LiteralPath $mock234Log)) `
            "oscar-usb-backup.ps1 spawned docker.exe while idle in ./host-ipc/ mode: $(if (Test-Path -LiteralPath $mock234Log) { [IO.File]::ReadAllText($mock234Log) })"
        $ipcStatusFile = Join-Path $ipcUsbDir 'status.json'
        Assert-True (Test-Path -LiteralPath $ipcStatusFile -PathType Leaf) 'oscar-usb-backup.ps1 did not write host-ipc\usb-backup-control\status.json.'
        $ipcStatusObj = ([IO.File]::ReadAllText($ipcStatusFile, $utf8NoBom234)) | ConvertFrom-Json
        Assert-True ([bool]$ipcStatusObj.agentActive -and $ipcStatusObj.hostPlatform -ceq 'windows') 'host-ipc USB backup status.json payload invalid.'
        Remove-Item -LiteralPath (Join-Path $mock234Rel 'host-ipc') -Recurse -Force -ErrorAction SilentlyContinue

        # --------------------------------------------------------------------------
        # 8. v4.6.8: Bounded container probe fails closed (non-zero) on WSL/Docker
        #    transport error instead of silently reporting LastResult=0, and
        #    Invoke-InstallAgent rewrites legacy finite RepetitionDuration triggers.
        # --------------------------------------------------------------------------
        Assert-True ($usbSrc.Contains('function Invoke-BoundedContainerIdProbe') -and $usbSrc.Contains('function Get-RunningPostgresContainerProbe')) `
            'v4.6.8: oscar-usb-backup.ps1 missing bounded container probe helpers.'
        $syncStart = $usbSrc.IndexOf('function Invoke-Sync')
        $syncEnd = $usbSrc.IndexOf('function Invoke-Eject', $syncStart)
        $syncBody = if ($syncStart -ge 0 -and $syncEnd -gt $syncStart) { $usbSrc.Substring($syncStart, $syncEnd - $syncStart) } else { '' }
        Assert-True ($syncBody.Length -gt 0 -and -not $syncBody.Contains('Get-RunningPostgresContainerId')) `
            'v4.6.9: oscar-usb-backup.ps1 Invoke-Sync must use Get-RunningPostgresContainerProbe everywhere (zero Get-RunningPostgresContainerId calls).'
        Assert-True ($usbSrc.Contains('function Invoke-UsbWslMemoryMaintenanceIfRunning') -and
            $usbSrc.Contains('[int]$TimeoutMs = 135000') -and
            $usbSrc.Contains("'--list', '--running', '--quiet'") -and
            $usbSrc.Contains('OSCAR_WSL_MIN_HIGH_ORDER=$1') -and
            $syncBody.Contains('Invoke-UsbWslMemoryMaintenanceIfRunning -MinHighOrder 64') -and
            $syncBody.Contains('Invoke-UsbWslMemoryMaintenanceIfRunning -MinHighOrder 32') -and
            $syncBody.Contains('$wslTransportUnhealthy') -and
            $syncBody.Contains('$ranHeavyWslBackup')) `
            'v4.6.10: oscar-usb-backup.ps1 missing bounded (135s) running-checked conditional wsl-native pre/post heavy-backup memory maintenance hooks.'
        $preHookIdx = $syncBody.IndexOf('Invoke-UsbWslMemoryMaintenanceIfRunning -MinHighOrder 64')
        $pgProbeSyncIdx = $syncBody.IndexOf('$pgProbeSync = Get-RunningPostgresContainerProbe')
        Assert-True ($pgProbeSyncIdx -ge 0 -and $preHookIdx -gt $pgProbeSyncIdx) `
            'v4.6.10: Invoke-UsbWslMemoryMaintenanceIfRunning must run strictly AFTER $pgProbeSync confirms PostgreSQL is running (never cold-start WSL).'
        Assert-True ($usbSrc.Contains('hasFiniteDuration') -and $usbSrc.Contains('$tr.Repetition.Duration')) `
            'v4.6.8: oscar-usb-backup.ps1 Invoke-InstallAgent missing legacy finite RepetitionDuration rewrite.'
        # Simulate docker/wsl transport failure (exit 1) during scheduled -IfAttached sync -> MUST exit non-zero!
        $prevFailEnv = $env:OSCAR_MOCK_DOCKER_FAIL
        $prevRtEnv = $env:OSCAR_RUNTIME_MANIFEST_PATH
        try {
            $env:OSCAR_MOCK_DOCKER_FAIL = '1'
            $env:OSCAR_RUNTIME_MANIFEST_PATH = Join-Path $mock234Root 'nonexistent-runtime.json'
            $wslErrFile = Join-Path $mock234Root 'sched-wsl-err.err'
            $wslFailProc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
                '-File', (Join-Path $mock234Rel 'oscar-usb-backup.ps1'), 'sync', '-IfAttached', '-Scheduled') `
                -RedirectStandardError $wslErrFile -Wait -PassThru -WindowStyle Hidden
            $wslErrText = if (Test-Path -LiteralPath $wslErrFile) { [IO.File]::ReadAllText($wslErrFile) } else { '' }
            Assert-True ($wslFailProc.ExitCode -ne 0 -and $wslErrText.Contains('Cannot query running PostgreSQL container')) `
                "v4.6.8: scheduled sync silently exited 0 on Docker/WSL transport error (rc=$($wslFailProc.ExitCode), err=$wslErrText)."
        } finally {
            if ($null -eq $prevFailEnv) { Remove-Item Env:OSCAR_MOCK_DOCKER_FAIL -ErrorAction SilentlyContinue } else { $env:OSCAR_MOCK_DOCKER_FAIL = $prevFailEnv }
            if ($null -eq $prevRtEnv) { Remove-Item Env:OSCAR_RUNTIME_MANIFEST_PATH -ErrorAction SilentlyContinue } else { $env:OSCAR_RUNTIME_MANIFEST_PATH = $prevRtEnv }
        }
    } finally {
        foreach ($ek in $saved234Env.Keys) {
            if ($null -eq $saved234Env[$ek]) { Remove-Item "Env:$ek" -ErrorAction SilentlyContinue }
            else { Set-Item "Env:$ek" -Value $saved234Env[$ek] }
        }
    }

    $global:LASTEXITCODE = 0
    Write-Host 'ALL WINDOWS POWERSHELL 5.1 USB BACKUP HARDENING CHECKS (#131, #132, #133, #134, #234, v4.4.0) PASSED!' -ForegroundColor Green
} finally {
    if (Test-Path -LiteralPath $temporaryRoot) {
        Remove-Item -LiteralPath $temporaryRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
