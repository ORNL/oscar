#Requires -Version 5.1
<#
.SYNOPSIS
OSCAR Shared Windows Runtime, Bind-Mounted Host IPC, Non-Destructive .wslconfig Merge,
VHDX Sparse Verification, and Single-Instance Agent Lock Helpers (PowerShell 5.1).
#>

Set-StrictMode -Version 2.0

$script:OscarRuntimeUtf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Initialize-OscarRuntimeNativeMethods {
    if (-not ('OscarWindowsRuntimeNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarWindowsRuntimeNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool MoveFileEx(string existingName, string newName, uint flags);
}
'@
    }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and (-not ('OscarWindowsFileSizeNative' -as [type]))) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarWindowsFileSizeNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint GetCompressedFileSizeW(string lpFileName, out uint lpFileSizeHigh);

    public static long TryGetPhysicalFileBytes(string path) {
        if (string.IsNullOrWhiteSpace(path)) { return -1L; }
        uint high = 0;
        uint low = GetCompressedFileSizeW(path, out high);
        if (low == 0xFFFFFFFFu && Marshal.GetLastWin32Error() != 0) {
            return -1L;
        }
        return ((long)high << 32) | (long)low;
    }
}
'@
    }
}

function Get-OscarFilePhysicalBytes([string]$FilePath, [int64]$FallbackLength = -1L) {
    if ([string]::IsNullOrWhiteSpace($FilePath) -or (-not (Test-Path -LiteralPath $FilePath -PathType Leaf))) {
        return $(if ($FallbackLength -ge 0L) { $FallbackLength } else { $null })
    }
    $resolvedFallback = $FallbackLength
    if ($resolvedFallback -lt 0L) {
        try {
            $fi = Get-Item -LiteralPath $FilePath -Force -ErrorAction Stop
            $resolvedFallback = [int64]$fi.Length
        } catch {
            $resolvedFallback = -1L
        }
    }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        try {
            Initialize-OscarRuntimeNativeMethods
            if ('OscarWindowsFileSizeNative' -as [type]) {
                $phys = [OscarWindowsFileSizeNative]::TryGetPhysicalFileBytes($FilePath)
                if ($phys -ge 0L) {
                    return [int64]$phys
                }
            }
        } catch {}
    }
    return $(if ($resolvedFallback -ge 0L) { $resolvedFallback } else { $null })
}

function Assert-OscarRuntimeNoReparse([string]$CandidatePath) {
    if ([string]::IsNullOrWhiteSpace($CandidatePath)) { return }
    $full = [System.IO.Path]::GetFullPath($CandidatePath)
    $rootPart = [System.IO.Path]::GetPathRoot($full)
    $current = $rootPart
    foreach ($part in @($full.Substring($rootPart.Length) -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $part
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if (-not $item) { break }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Refusing reparse point or symbolic link component: $current"
        }
    }
}

function Format-OscarWindowsArg([string]$Value) {
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bsCount = 0
    for ($i = 0; $i -lt $Value.Length; $i++) {
        $ch = $Value[$i]
        if ($ch -eq '\') {
            $bsCount++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', ($bsCount * 2) + 1)
            [void]$sb.Append('"')
            $bsCount = 0
        } else {
            if ($bsCount -gt 0) {
                [void]$sb.Append('\', $bsCount)
                $bsCount = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($bsCount -gt 0) {
        [void]$sb.Append('\', $bsCount * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-OscarProcessDirect {
    param(
        [Parameter(Mandatory = $true)][string]$FileName,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = '',
        [string]$StdinText = '',
        [int]$TimeoutMs = 30000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = ((@($Arguments | ForEach-Object { Format-OscarWindowsArg ([string]$_) })) -join ' ')
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory) -and (Test-Path -LiteralPath $WorkingDirectory -PathType Container)) {
        $psi.WorkingDirectory = $WorkingDirectory
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = (-not [string]::IsNullOrEmpty($StdinText))

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($psi.RedirectStandardInput) {
            $bytes = $script:OscarRuntimeUtf8NoBom.GetBytes($StdinText)
            $inTask = $proc.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
            $inCompleted = $false
            try {
                $inCompleted = if ($TimeoutMs -gt 0) { $inTask.Wait($TimeoutMs) } else { $inTask.Wait(); $true }
            } catch {
                # Broken pipe when child exits fast before reading stdin: let WaitForExit capture real exit code.
                $inCompleted = $true
            }
            if (-not $inCompleted) {
                try {
                    $tk = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                    if (Test-Path -LiteralPath $tk -PathType Leaf) {
                        & $tk /T /F /PID $proc.Id *> $null
                    }
                } catch {}
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                try { $proc.StandardInput.Close() } catch {}
                try { [void]$inTask.Wait(1000) } catch {}
                return [pscustomobject]@{ ExitCode = 124; TimedOut = $true; StdOut = ''; StdErr = "Timed out writing stdin after ${TimeoutMs}ms" }
            }
            try { $proc.StandardInput.BaseStream.Flush() } catch {}
            try { $proc.StandardInput.Close() } catch {}
        }
        $exited = if ($TimeoutMs -gt 0) {
            $remainingMs = [Math]::Max(1, $TimeoutMs - [int][Math]::Min([long]$TimeoutMs, $sw.ElapsedMilliseconds))
            $proc.WaitForExit($remainingMs)
        } else {
            $proc.WaitForExit()
            $true
        }
        if (-not $exited) {
            try {
                $tk = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                if (Test-Path -LiteralPath $tk -PathType Leaf) {
                    & $tk /T /F /PID $proc.Id *> $null
                }
            } catch {}
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            return [pscustomobject]@{ ExitCode = 124; TimedOut = $true; StdOut = ''; StdErr = "Timed out after ${TimeoutMs}ms" }
        }
        [void]$outTask.Wait(3000)
        [void]$errTask.Wait(3000)
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            TimedOut = $false
            StdOut   = if ($outTask.IsCompleted) { ([string]$outTask.Result).Replace([string][char]0, '').Replace([string][char]0xFEFF, '') } else { '' }
            StdErr   = if ($errTask.IsCompleted) { ([string]$errTask.Result).Replace([string][char]0, '').Replace([string][char]0xFEFF, '') } else { '' }
        }
    } catch {
        return [pscustomobject]@{ ExitCode = -1; TimedOut = $false; StdOut = ''; StdErr = $_.Exception.Message }
    } finally {
        $proc.Dispose()
    }
}

function Write-OscarAtomicUtf8File {
    param(
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parentDir = Split-Path -Parent $DestinationPath
    if (-not [string]::IsNullOrWhiteSpace($parentDir)) {
        Assert-OscarRuntimeNoReparse $parentDir
        if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
    }
    $existing = Get-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.PSIsContainer -or ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Destination file is unsafe (directory or reparse point): $DestinationPath"
        }
    }
    $leaf = Split-Path -Leaf $DestinationPath
    $tmpPath = Join-Path $parentDir (".$leaf.tmp." + [Guid]::NewGuid().ToString('N'))
    try {
        $bytes = $script:OscarRuntimeUtf8NoBom.GetBytes($Content)
        $stream = [System.IO.FileStream]::new(
            $tmpPath,
            [System.IO.FileMode]::CreateNew,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None,
            4096,
            [System.IO.FileOptions]::WriteThrough
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        $existingNow = Get-Item -LiteralPath $DestinationPath -Force -ErrorAction SilentlyContinue
        if ($existingNow -and ($existingNow.PSIsContainer -or ($existingNow.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            throw "Destination path became unsafe before atomic publish: $DestinationPath"
        }
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            Initialize-OscarRuntimeNativeMethods
            $moveFlags = if ($existingNow) { [uint32]0x9 } else { [uint32]0x8 }
            if (-not [OscarWindowsRuntimeNative]::MoveFileEx($tmpPath, $DestinationPath, $moveFlags)) {
                $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                throw "Atomic file publish failed for $DestinationPath (Win32 error $code)."
            }
        } else {
            Move-Item -LiteralPath $tmpPath -Destination $DestinationPath -Force
        }
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Protect-OscarProgramDataRoot {
    param([string]$RootPath = '')
    $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
    $oscarRoot = if (-not [string]::IsNullOrWhiteSpace($RootPath)) {
        [System.IO.Path]::GetFullPath($RootPath)
    } else {
        [System.IO.Path]::Combine($progData, 'OSCAR')
    }
    Assert-OscarRuntimeNoReparse $oscarRoot
    if (-not (Test-Path -LiteralPath $oscarRoot -PathType Container)) {
        New-Item -ItemType Directory -Path $oscarRoot -Force | Out-Null
    }
    Assert-OscarRuntimeNoReparse $oscarRoot
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $acl = New-Object System.Security.AccessControl.DirectorySecurity
            $acl.SetAccessRuleProtection($true, $false)
            $inheritFlags = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
            $propFlags = [System.Security.AccessControl.PropagationFlags]::None
            $full = [System.Security.AccessControl.FileSystemRights]::FullControl
            $allow = [System.Security.AccessControl.AccessControlType]::Allow
            $sysSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $admSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $acl.SetOwner($admSid)
            $acl.SetAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, $full, $inheritFlags, $propFlags, $allow)))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($admSid, $full, $inheritFlags, $propFlags, $allow)))
            Set-Acl -LiteralPath $oscarRoot -AclObject $acl
        }
    }
    return $oscarRoot
}

function Get-OscarRuntimeManifestPath {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_RUNTIME_MANIFEST_PATH)) {
        return [System.IO.Path]::GetFullPath($env:OSCAR_RUNTIME_MANIFEST_PATH)
    }
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        return ''
    }
    $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
    return [System.IO.Path]::Combine($progData, 'OSCAR', 'runtime.json')
}

function Get-OscarWindowsRuntime {
    param([string]$ManifestPath = '')
    $path = if (-not [string]::IsNullOrWhiteSpace($ManifestPath)) { [System.IO.Path]::GetFullPath($ManifestPath) } else { Get-OscarRuntimeManifestPath }
    $defaultObj = [pscustomobject]@{
        SchemaVersion   = 1
        Runtime         = 'docker-desktop'
        WslDistro       = 'OSCAR-Linux'
        InstallDir      = ''
        OwnerSid        = ''
        UpdatedAtUtc    = ''
        ManifestPath    = $path
        ManifestPresent = $false
    }
    if ([string]::IsNullOrWhiteSpace($path)) { return $defaultObj }
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    if (-not $item) { return $defaultObj }
    if ($item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "OSCAR runtime manifest must be a regular non-reparse file: $path"
    }
    Assert-OscarRuntimeNoReparse $path
    if ($item.Length -le 0 -or $item.Length -gt 65536) {
        throw "OSCAR runtime manifest is empty or oversized: $path"
    }
    $raw = [System.IO.File]::ReadAllText($path, $script:OscarRuntimeUtf8NoBom)
    $parsed = $raw | ConvertFrom-Json
    if ($null -eq $parsed) { return $defaultObj }

    $schemaProp = $parsed.PSObject.Properties['schemaVersion']
    $schemaVer = if ($null -ne $schemaProp -and $null -ne $schemaProp.Value) { [int]$schemaProp.Value } else { 1 }
    if ($schemaVer -ne 1) {
        throw "Unsupported OSCAR runtime manifest schemaVersion '$schemaVer' in $path."
    }

    $rtProp = $parsed.PSObject.Properties['runtime']
    $rtRaw = if ($null -ne $rtProp -and $null -ne $rtProp.Value) { ([string]$rtProp.Value).Trim().ToLowerInvariant() } else { 'docker-desktop' }
    if ($rtRaw -cnotin @('docker-desktop', 'wsl-native')) {
        throw "Invalid OSCAR runtime value '$rtRaw' in $path (expected docker-desktop or wsl-native)."
    }

    $distroProp = $parsed.PSObject.Properties['wslDistro']
    $distroRaw = if ($null -ne $distroProp -and -not [string]::IsNullOrWhiteSpace([string]$distroProp.Value)) { ([string]$distroProp.Value).Trim() } else { 'OSCAR-Linux' }
    if ($distroRaw -cnotmatch '^[A-Za-z0-9._-]{1,64}$') {
        throw "Invalid OSCAR runtime wslDistro '$distroRaw' in $path."
    }

    $installProp = $parsed.PSObject.Properties['installDir']
    $installRaw = if ($null -ne $installProp -and $null -ne $installProp.Value) { ([string]$installProp.Value).Trim() } else { '' }

    $sidProp = $parsed.PSObject.Properties['ownerSid']
    $sidRaw = if ($null -ne $sidProp -and $null -ne $sidProp.Value) { ([string]$sidProp.Value).Trim() } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($sidRaw) -and $sidRaw -cnotmatch '^S-1-[0-9-]+$') {
        throw "Invalid OSCAR runtime ownerSid '$sidRaw' in $path."
    }

    $updProp = $parsed.PSObject.Properties['updatedAtUtc']
    $updRaw = if ($null -ne $updProp -and $null -ne $updProp.Value) { ([string]$updProp.Value).Trim() } else { '' }

    return [pscustomobject]@{
        SchemaVersion   = $schemaVer
        Runtime         = $rtRaw
        WslDistro       = $distroRaw
        InstallDir      = $installRaw
        OwnerSid        = $sidRaw
        UpdatedAtUtc    = $updRaw
        ManifestPath    = $path
        ManifestPresent = $true
    }
}

function Write-OscarWindowsRuntime {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('docker-desktop', 'wsl-native')][string]$Runtime,
        [string]$WslDistro = 'OSCAR-Linux',
        [string]$OwnerSid = '',
        [string]$InstallDir = '',
        [string]$ManifestPath = ''
    )
    if ($WslDistro -cnotmatch '^[A-Za-z0-9._-]{1,64}$') {
        throw "Invalid WSL distro name: $WslDistro"
    }
    if ([string]::IsNullOrWhiteSpace($OwnerSid) -and [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        try {
            $curSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            if ($curSid -and $curSid -ne 'S-1-5-18') {
                $OwnerSid = $curSid
            }
        } catch {}
    }
    if (-not [string]::IsNullOrWhiteSpace($OwnerSid) -and $OwnerSid -cnotmatch '^S-1-[0-9-]+$') {
        throw "Invalid owner SID: $OwnerSid"
    }
    $path = if (-not [string]::IsNullOrWhiteSpace($ManifestPath)) { [System.IO.Path]::GetFullPath($ManifestPath) } else { Get-OscarRuntimeManifestPath }
    $parentDir = Split-Path -Parent $path
    if ([string]::IsNullOrWhiteSpace($ManifestPath)) {
        [void](Protect-OscarProgramDataRoot -RootPath $parentDir)
    } else {
        Assert-OscarRuntimeNoReparse $parentDir
        if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
    }
    $doc = [ordered]@{
        schemaVersion = 1
        runtime       = $Runtime
        wslDistro     = $WslDistro
        ownerSid      = $OwnerSid
        updatedAtUtc  = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallDir)) {
        $doc['installDir'] = [System.IO.Path]::GetFullPath($InstallDir)
    }
    $json = ($doc | ConvertTo-Json -Depth 4) + "`n"
    Write-OscarAtomicUtf8File -DestinationPath $path -Content $json

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        try {
            $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
            if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
                $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
                $adminsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
                $acl = New-Object Security.AccessControl.FileSecurity
                $acl.SetAccessRuleProtection($true, $false)
                $acl.SetOwner($adminsSid)
                $full = [Security.AccessControl.FileSystemRights]::FullControl
                $allow = [Security.AccessControl.AccessControlType]::Allow
                $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $full, $allow)))
                $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($adminsSid, $full, $allow)))
                Set-Acl -LiteralPath $path -AclObject $acl
            }
        } catch {}
    }
    return (Get-OscarWindowsRuntime -ManifestPath $path)
}

function Convert-WindowsPathToWslPath([string]$WinPath) {
    if ([string]::IsNullOrWhiteSpace($WinPath)) { return $WinPath }
    if ($WinPath -cmatch '^([A-Za-z]):([\\/].*)?$') {
        $drive = $Matches[1].ToLowerInvariant()
        $rest = if ($null -ne $Matches[2]) { $Matches[2].Replace('\', '/') } else { '' }
        if ([string]::IsNullOrEmpty($rest)) { return "/mnt/$drive" }
        return "/mnt/$drive$rest"
    }
    return $WinPath
}

function Convert-DockerArgsForWsl([string[]]$DockerArgs) {
    $out = New-Object System.Collections.Generic.List[string]
    $subCmd = ''
    $skipNextForSubCmd = $false
    for ($si = 0; $si -lt $DockerArgs.Count; $si++) {
        $st = [string]$DockerArgs[$si]
        if ($skipNextForSubCmd) {
            $skipNextForSubCmd = $false
            continue
        }
        if ($st -ceq '--config' -or $st -ceq '-H' -or $st -ceq '--host' -or $st -ceq '--context' -or $st -ceq '-c' -or $st -ceq '-l' -or $st -ceq '--log-level') {
            $skipNextForSubCmd = $true
            continue
        }
        if ($st.StartsWith('-')) { continue }
        $subCmd = $st
        break
    }
    $isLoadCmd = ($subCmd -ceq 'load')
    $isSaveCmd = ($subCmd -ceq 'save')
    $isCpCmd = ($subCmd -ceq 'cp')
    $isBuildCmd = ($subCmd -ceq 'build')
    $inVolumeFlag = $false
    $inPathFlag = $false

    for ($idx = 0; $idx -lt $DockerArgs.Count; $idx++) {
        $tok = [string]$DockerArgs[$idx]
        if ($inVolumeFlag) {
            $inVolumeFlag = $false
            if ($tok -cmatch '^([A-Za-z]:[\\/][^:]*):(.*)$') {
                $hostPart = Convert-WindowsPathToWslPath $Matches[1]
                $out.Add("${hostPart}:$($Matches[2])")
            } else {
                $out.Add($tok)
            }
            continue
        }
        if ($inPathFlag) {
            $inPathFlag = $false
            $out.Add((Convert-WindowsPathToWslPath $tok))
            continue
        }
        if ($tok -ceq '-v' -or $tok -ceq '--volume') {
            $inVolumeFlag = $true
            $out.Add($tok)
            continue
        }
        if ($tok -cmatch '^(--volume|-v)=([A-Za-z]:[\\/][^:]*):(.*)$') {
            $hostPart = Convert-WindowsPathToWslPath $Matches[2]
            $out.Add("$($Matches[1])=${hostPart}:$($Matches[3])")
            continue
        }
        if (($tok -ceq '--env-file' -or $tok -ceq '--file' -or $tok -ceq '-f' -or $tok -ceq '--project-directory' -or $tok -ceq '--config') -or
            ($isLoadCmd -and ($tok -ceq '--input' -or $tok -ceq '-i')) -or
            ($isSaveCmd -and ($tok -ceq '--output' -or $tok -ceq '-o'))) {
            $inPathFlag = $true
            $out.Add($tok)
            continue
        }
        if ($tok -cmatch '^(--env-file|--file|--project-directory|--config|--input|--output)=([A-Za-z]:[\\/].*)$') {
            $out.Add("$($Matches[1])=$(Convert-WindowsPathToWslPath $Matches[2])")
            continue
        }
        if (($isCpCmd -or $isBuildCmd) -and $idx -ge 1 -and $tok -cmatch '^[A-Za-z]:[\\/]') {
            $out.Add((Convert-WindowsPathToWslPath $tok))
            continue
        }
        $out.Add($tok)
    }
    return @($out.ToArray())
}

function Convert-OscarEnvPathValueForWsl([string]$Key, [string]$RawValue) {
    if ([string]::IsNullOrEmpty($RawValue)) { return $RawValue }
    $val = $RawValue
    if ($val.Length -ge 2 -and (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'")))) {
        $val = $val.Substring(1, $val.Length - 2)
    }
    if ($val -cmatch '^[A-Za-z]:[\\/]') {
        return (Convert-WindowsPathToWslPath $val)
    }
    $pathKeys = @(
        'OSCAR_ARCHIVE_DIR', 'OSCAR_BACKUP_DIR', 'OSCAR_WAL_ARCHIVE_DIR',
        'OSCAR_SECRETS_DIR', 'OSCAR_TLS_DIR', 'OSCAR_HOST_IPC_DIR',
        'TUNNEL_STATE_DIR', 'TUNNEL_AUTH_KEY_FILE',
        'OSCAR_SANDBOX_RUNTIME_DIR', 'OSCAR_SANDBOX_TLS_CERT_FILE', 'OSCAR_SANDBOX_TLS_KEY_FILE',
        'OSCAR_RPM_PROXY_CONFIG_FILE'
    )
    if (($pathKeys -ccontains $Key) -and $val.Contains('\')) {
        return ($val -replace '\\', '/')
    }
    return $val
}

function Get-WslComposeEnvOverrides([string[]]$DockerArgs) {
    $isCompose = $false
    $skipNext = $false
    for ($si = 0; $si -lt $DockerArgs.Count; $si++) {
        $st = [string]$DockerArgs[$si]
        if ($skipNext) { $skipNext = $false; continue }
        if ($st -ceq '--config' -or $st -ceq '-H' -or $st -ceq '--host' -or $st -ceq '--context' -or $st -ceq '-c' -or $st -ceq '-l' -or $st -ceq '--log-level') {
            $skipNext = $true; continue
        }
        if ($st.StartsWith('-')) { continue }
        $isCompose = ($st -ceq 'compose')
        break
    }
    if (-not $isCompose) { return @() }

    $overrides = @{}
    $envFiles = New-Object 'System.Collections.Generic.List[string]'
    for ($idx = 0; $idx -lt $DockerArgs.Count; $idx++) {
        $tok = [string]$DockerArgs[$idx]
        if ($tok -ceq '--env-file' -and ($idx + 1) -lt $DockerArgs.Count) {
            [void]$envFiles.Add([string]$DockerArgs[$idx + 1])
            $idx++
        } elseif ($tok -cmatch '^--env-file=(.+)$') {
            [void]$envFiles.Add($Matches[1])
        }
    }

    $knownPathKeys = @(
        'OSCAR_ARCHIVE_DIR', 'OSCAR_BACKUP_DIR', 'OSCAR_WAL_ARCHIVE_DIR',
        'OSCAR_SECRETS_DIR', 'OSCAR_TLS_DIR', 'OSCAR_HOST_IPC_DIR',
        'TUNNEL_STATE_DIR', 'TUNNEL_AUTH_KEY_FILE',
        'OSCAR_SANDBOX_RUNTIME_DIR', 'OSCAR_SANDBOX_TLS_CERT_FILE', 'OSCAR_SANDBOX_TLS_KEY_FILE',
        'OSCAR_RPM_PROXY_CONFIG_FILE'
    )
    foreach ($ef in $envFiles) {
        if ([string]::IsNullOrWhiteSpace($ef)) { continue }
        if (-not (Test-Path -LiteralPath $ef -PathType Leaf)) { continue }
        try {
            foreach ($line in [System.IO.File]::ReadAllLines($ef)) {
                $t = $line.Trim()
                if ([string]::IsNullOrWhiteSpace($t) -or $t.StartsWith('#')) { continue }
                $eq = $t.IndexOf('=')
                if ($eq -le 0) { continue }
                $k = $t.Substring(0, $eq).Trim()
                if ($k -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') { continue }
                $rawVal = $t.Substring($eq + 1).Trim()
                $unquoted = if ($rawVal.Length -ge 2 -and (($rawVal.StartsWith('"') -and $rawVal.EndsWith('"')) -or ($rawVal.StartsWith("'") -and $rawVal.EndsWith("'")))) {
                    $rawVal.Substring(1, $rawVal.Length - 2)
                } else {
                    $rawVal
                }
                if ($unquoted -cmatch '^[A-Za-z]:[\\/]' -or (($knownPathKeys -ccontains $k) -and $unquoted.Contains('\'))) {
                    $overrides[$k] = Convert-OscarEnvPathValueForWsl $k $rawVal
                }
            }
        } catch {}
    }

    # Forward caller-set Windows process env overrides used by compose.yaml,
    # compose.tunnel.yaml, compose.sandbox.yaml, and compose.rpm-proxy.yaml,
    # because wsl.exe does not propagate Windows environment variables by default.
    $forwardKeys = @(
        'OSCAR_VERSION', 'OSCAR_TIMEZONE', 'OSCAR_HTTPS_PORT', 'OSCAR_POSTGIS_PLATFORM', 'OSCAR_JAVA_OPTS',
        'OSCAR_ARCHIVE_DIR', 'OSCAR_BACKUP_DIR', 'OSCAR_WAL_ARCHIVE_DIR',
        'OSCAR_SECRETS_DIR', 'OSCAR_TLS_DIR', 'OSCAR_HOST_IPC_DIR', 'OSCAR_WEBAUTHN_RP_ID',
        'OSCAR_SANDBOX_PORT', 'OSCAR_SANDBOX_RUNTIME_DIR', 'OSCAR_SANDBOX_TLS_CERT_FILE', 'OSCAR_SANDBOX_TLS_KEY_FILE',
        'OSCAR_SANDBOX_INITIAL_TRACK', 'OSCAR_SANDBOX_JAVA_OPTS', 'OSCAR_SANDBOX_STARTED_EPOCH_SEC', 'OSCAR_SANDBOX_TTL_MINUTES',
        'TUNNEL_DOMAIN', 'TUNNEL_SERVICE', 'TUNNEL_LOGIN_URL', 'TUNNEL_AUTH_KEY_FILE', 'TUNNEL_STATE_DIR',
        'OSCAR_RPM_PROXY_CONFIG_FILE', 'OSCAR_RPM_PROXY_STATUS_CHECK_HOST', 'OSCAR_RPM_PROXY_STATUS_PORT', 'OSCAR_RPM_PROXY_WATCHDOG_SECONDS'
    )
    foreach ($fk in $forwardKeys) {
        if (Test-Path "Env:$fk") {
            $envVal = [string](Get-Item "Env:$fk").Value
            if (-not [string]::IsNullOrEmpty($envVal)) {
                $overrides[$fk] = Convert-OscarEnvPathValueForWsl $fk $envVal
            }
        }
    }

    if ($overrides.Count -eq 0) { return @() }
    $pairs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in ($overrides.Keys | Sort-Object)) {
        [void]$pairs.Add("${k}=$($overrides[$k])")
    }
    return @($pairs.ToArray())
}

function Resolve-OscarAgentTaskPrincipalSpec {
    param([string]$ManifestPath = '')
    $rt = Get-OscarWindowsRuntime -ManifestPath $ManifestPath
    if ($rt.Runtime -ceq 'wsl-native') {
        $ownerAccount = ''
        if (-not [string]::IsNullOrWhiteSpace($rt.OwnerSid)) {
            try {
                $sidObj = New-Object Security.Principal.SecurityIdentifier($rt.OwnerSid)
                $ownerAccount = $sidObj.Translate([Security.Principal.NTAccount]).Value
            } catch {}
        }
        if ([string]::IsNullOrWhiteSpace($ownerAccount)) {
            try {
                $curId = [Security.Principal.WindowsIdentity]::GetCurrent()
                if ($null -ne $curId -and $null -ne $curId.User -and $curId.User.Value -ne 'S-1-5-18') {
                    $ownerAccount = $curId.Name
                }
            } catch {}
        }
        if ([string]::IsNullOrWhiteSpace($ownerAccount)) {
            throw "Cannot resolve owning Windows Administrator account for wsl-native Scheduled Task (ownerSid='$($rt.OwnerSid)')."
        }
        return [pscustomobject]@{
            UserId    = $ownerAccount
            LogonType = 'S4U'
            RunLevel  = 'Highest'
            Runtime   = 'wsl-native'
        }
    }
    return [pscustomobject]@{
        UserId    = 'SYSTEM'
        LogonType = 'ServiceAccount'
        RunLevel  = 'Highest'
        Runtime   = 'docker-desktop'
    }
}

function Get-OscarAgentTaskPrincipal {
    param([string]$ManifestPath = '')
    $spec = Resolve-OscarAgentTaskPrincipalSpec -ManifestPath $ManifestPath
    return (New-ScheduledTaskPrincipal -UserId $spec.UserId -LogonType $spec.LogonType -RunLevel $spec.RunLevel)
}

function Resolve-OscarDockerCommand {
    param(
        [Parameter(Mandatory = $true)][string[]]$DockerArgs,
        [string]$ManifestPath = ''
    )
    $rt = Get-OscarWindowsRuntime -ManifestPath $ManifestPath
    if ($rt.Runtime -ceq 'wsl-native') {
        $wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
        if (-not (Test-Path -LiteralPath $wslExe -PathType Leaf)) { $wslExe = 'wsl.exe' }
        $translated = @(Convert-DockerArgsForWsl $DockerArgs)
        $envOverrides = @(Get-WslComposeEnvOverrides $DockerArgs)
        $execPrefix = if ($envOverrides.Count -gt 0) {
            @('env') + $envOverrides + @('docker')
        } else {
            @('docker')
        }
        return [pscustomobject]@{
            FilePath    = $wslExe
            Arguments   = @('-d', $rt.WslDistro, '-u', 'root', '--') + $execPrefix + $translated
            IsWslNative = $true
            Runtime     = $rt
        }
    }
    return [pscustomobject]@{
        FilePath    = 'docker'
        Arguments   = @($DockerArgs)
        IsWslNative = $false
        Runtime     = $rt
    }
}

function Invoke-OscarDocker {
    param(
        [Parameter(Mandatory = $true)][string[]]$DockerArgs,
        [switch]$AllowFailure,
        [switch]$PassThruOutput,
        [string]$ManifestPath = ''
    )
    $cmd = Resolve-OscarDockerCommand -DockerArgs $DockerArgs -ManifestPath $ManifestPath
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $global:LASTEXITCODE = 0
        if ($PassThruOutput) {
            $cmdSplatArgs = @($cmd.Arguments)
            $out = @(& $cmd.FilePath @cmdSplatArgs 2>$null)
            $rc = $LASTEXITCODE
            if (-not $AllowFailure -and $rc -ne 0) {
                throw "$($cmd.FilePath) $($cmd.Arguments -join ' ') exited with code $rc."
            }
            return $out
        }
        if ($AllowFailure) {
            $cmdSplatArgs = @($cmd.Arguments)
            & $cmd.FilePath @cmdSplatArgs *> $null
        } else {
            $cmdSplatArgs = @($cmd.Arguments)
            & $cmd.FilePath @cmdSplatArgs
            if ($LASTEXITCODE -ne 0) {
                throw "$($cmd.FilePath) $($cmd.Arguments -join ' ') exited with code $LASTEXITCODE."
            }
        }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Test-OscarHostIpcDirectory {
    param(
        [Parameter(Mandatory = $true)][string]$DeploymentRoot,
        [Parameter(Mandatory = $true)][string]$ControlName
    )
    if ($ControlName -cnotmatch '^[a-z0-9-]+$') {
        throw "Invalid host-ipc control name: $ControlName"
    }
    $ipcBase = Join-Path $DeploymentRoot 'host-ipc'
    $ipcBaseItem = Get-Item -LiteralPath $ipcBase -Force -ErrorAction SilentlyContinue
    if (-not $ipcBaseItem) { return $null }
    if (-not $ipcBaseItem.PSIsContainer -or ($ipcBaseItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Host IPC root must be a regular non-reparse directory: $ipcBase"
    }
    $ctrlDir = Join-Path $ipcBase $ControlName
    $ctrlItem = Get-Item -LiteralPath $ctrlDir -Force -ErrorAction SilentlyContinue
    if (-not $ctrlItem) { return $null }
    if (-not $ctrlItem.PSIsContainer -or ($ctrlItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Host IPC control directory must be a regular non-reparse directory: $ctrlDir"
    }
    Assert-OscarRuntimeNoReparse $ctrlDir
    return [System.IO.Path]::GetFullPath($ctrlDir)
}

function Initialize-OscarHostIpcDirectories {
    param(
        [Parameter(Mandatory = $true)][string]$DeploymentRoot,
        [ValidateSet('None', 'RX', 'M', 'F')][string]$DockerUsersPermission = 'M'
    )
    Assert-OscarRuntimeNoReparse $DeploymentRoot
    $ipcBase = Join-Path $DeploymentRoot 'host-ipc'
    $subDirs = @(
        $ipcBase,
        (Join-Path $ipcBase 'usb-backup-control'),
        (Join-Path $ipcBase 'sandbox-control'),
        (Join-Path $ipcBase 'host-admin-control'),
        (Join-Path $ipcBase 'host-admin-control\results'),
        (Join-Path $ipcBase 'host-admin-control\secrets'),
        (Join-Path $ipcBase 'update-control'),
        (Join-Path $ipcBase 'update-control\staged')
    )
    foreach ($dir in $subDirs) {
        $existing = Get-Item -LiteralPath $dir -Force -ErrorAction SilentlyContinue
        if ($existing) {
            if (-not $existing.PSIsContainer -or ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Host IPC path is unsafe (non-directory or reparse point): $dir"
            }
        } else {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Assert-OscarRuntimeNoReparse $dir
    }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
            if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
                $identityName = [Security.Principal.WindowsIdentity]::GetCurrent().Name
                $grants = @(
                    $ipcBase,
                    '/inheritance:r',
                    '/grant:r',
                    '*S-1-5-18:(OI)(CI)F',
                    '*S-1-5-32-544:(OI)(CI)F',
                    "${identityName}:(OI)(CI)F"
                )
                $hasDockerUsers = $false
                if ($DockerUsersPermission -ne 'None') {
                    & net.exe localgroup docker-users *> $null
                    if ($LASTEXITCODE -eq 0) {
                        $hasDockerUsers = $true
                        $grants += 'docker-users:RX'
                    }
                }
                $grants += '/Q'
                & icacls.exe @grants *> $null
                if ($hasDockerUsers) {
                    foreach ($subName in @('usb-backup-control', 'sandbox-control', 'host-admin-control', 'update-control')) {
                        $subPath = Join-Path $ipcBase $subName
                        & icacls.exe $subPath '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "${identityName}:(OI)(CI)F" "docker-users:(OI)(CI)$DockerUsersPermission" '/Q' *> $null
                    }
                }
            }
        } catch {} finally {
            $ErrorActionPreference = $prev
        }
    }
    return $ipcBase
}

function Wait-OscarDirectoryChange {
    param(
        [Parameter(Mandatory = $true)][string]$DirectoryPath,
        [int]$TimeoutMs = 5000,
        [string]$Filter = '*.*'
    )
    if ($TimeoutMs -le 0) { return $false }
    if (-not (Test-Path -LiteralPath $DirectoryPath -PathType Container)) {
        Start-Sleep -Milliseconds $TimeoutMs
        return $false
    }
    $watcher = $null
    try {
        $watcher = New-Object System.IO.FileSystemWatcher
        $watcher.Path = $DirectoryPath
        $watcher.Filter = $Filter
        $watcher.IncludeSubdirectories = $false
        $watcher.NotifyFilter = [System.IO.NotifyFilters]::FileName -bor [System.IO.NotifyFilters]::LastWrite -bor [System.IO.NotifyFilters]::CreationTime
        $changes = [System.IO.WatcherChangeTypes]::Created -bor [System.IO.WatcherChangeTypes]::Changed -bor [System.IO.WatcherChangeTypes]::Renamed
        $waitResult = $watcher.WaitForChanged($changes, $TimeoutMs)
        return (-not $waitResult.TimedOut)
    } catch {
        Start-Sleep -Milliseconds $TimeoutMs
        return $false
    } finally {
        if ($null -ne $watcher) {
            try { $watcher.Dispose() } catch {}
        }
    }
}

function Merge-WslConfigIniContent {
    param(
        [string]$ExistingContent = '',
        [System.Collections.IDictionary]$Wsl2Values = @{},
        [System.Collections.IDictionary]$ExperimentalValues = @{},
        [string[]]$AlwaysEnsureWsl2Keys = @(),
        [string[]]$AlwaysEnsureExperimentalKeys = @('autoMemoryReclaim'),
        [string[]]$RemoveWsl2Keys = @(),
        [string[]]$RemoveExperimentalKeys = @(),
        [bool]$ForceOverride = $false
    )
    $rawLines = if ([string]::IsNullOrEmpty($ExistingContent)) {
        New-Object 'System.Collections.Generic.List[string]'
    } else {
        $norm = $ExistingContent.Replace("`r`n", "`n").Replace("`r", "`n")
        $split = @($norm -split "`n")
        if ($split.Count -gt 0 -and $split[$split.Count - 1] -eq '') {
            if ($split.Count -eq 1) {
                New-Object 'System.Collections.Generic.List[string]'
            } else {
                $lst = New-Object 'System.Collections.Generic.List[string]'
                for ($i = 0; $i -lt ($split.Count - 1); $i++) { [void]$lst.Add([string]$split[$i]) }
                $lst
            }
        } else {
            $lst = New-Object 'System.Collections.Generic.List[string]'
            foreach ($s in $split) { [void]$lst.Add([string]$s) }
            $lst
        }
    }

    # Parse into ordered section blocks while preserving all comments, blank lines,
    # and unrelated sections/keys verbatim.
    $sectionOrder = New-Object 'System.Collections.Generic.List[string]'
    $sectionLines = @{}
    $sectionHeaders = @{}
    $preamble = New-Object 'System.Collections.Generic.List[string]'
    $curSec = ''

    foreach ($line in $rawLines) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[([^\]]+)\]$') {
            $secKey = $Matches[1].Trim().ToLowerInvariant()
            $curSec = $secKey
            if (-not $sectionLines.ContainsKey($secKey)) {
                [void]$sectionOrder.Add($secKey)
                $sectionHeaders[$secKey] = $trimmed
                $sectionLines[$secKey] = New-Object 'System.Collections.Generic.List[string]'
            }
            continue
        }
        if ([string]::IsNullOrEmpty($curSec)) {
            [void]$preamble.Add($line)
        } else {
            [void]$sectionLines[$curSec].Add($line)
        }
    }

    $applySectionMerge = {
        param([string]$SecName, [System.Collections.IDictionary]$Desired, [string[]]$ForceKeys)
        if ($null -eq $Desired -or $Desired.Count -eq 0) { return }
        if (-not $sectionLines.ContainsKey($SecName)) {
            [void]$sectionOrder.Add($SecName)
            $sectionHeaders[$SecName] = "[$SecName]"
            $sectionLines[$SecName] = New-Object 'System.Collections.Generic.List[string]'
        }
        $linesList = $sectionLines[$SecName]
        $forceSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($fk in @($ForceKeys)) {
            if (-not [string]::IsNullOrWhiteSpace($fk)) { [void]$forceSet.Add($fk) }
        }
        foreach ($desiredKey in @($Desired.Keys)) {
            $desiredVal = [string]$Desired[$desiredKey]
            if ([string]::IsNullOrWhiteSpace($desiredVal)) { continue }
            $foundIdx = -1
            for ($li = 0; $li -lt $linesList.Count; $li++) {
                $t = $linesList[$li].Trim()
                if ([string]::IsNullOrWhiteSpace($t) -or $t.StartsWith('#') -or $t.StartsWith(';')) { continue }
                $eq = $t.IndexOf('=')
                if ($eq -gt 0) {
                    $k = $t.Substring(0, $eq).Trim()
                    if ([String]::Equals($k, $desiredKey, [StringComparison]::OrdinalIgnoreCase)) {
                        $foundIdx = $li
                        break
                    }
                }
            }
            if ($foundIdx -ge 0) {
                $existingLine = $linesList[$foundIdx].Trim()
                $eq = $existingLine.IndexOf('=')
                $existingVal = ($existingLine.Substring($eq + 1) -replace '\s*[#;].*$', '').Trim()
                $mustUpdate = $ForceOverride -or $forceSet.Contains($desiredKey) -or [string]::IsNullOrWhiteSpace($existingVal)
                if ($mustUpdate -and (-not [String]::Equals($existingVal, $desiredVal, [StringComparison]::OrdinalIgnoreCase))) {
                    $linesList[$foundIdx] = "${desiredKey}=${desiredVal}"
                }
            } else {
                # Insert before trailing blank lines inside the section for tidy INI formatting.
                $insertAt = $linesList.Count
                while ($insertAt -gt 0 -and [string]::IsNullOrWhiteSpace($linesList[$insertAt - 1])) {
                    $insertAt--
                }
                $linesList.Insert($insertAt, "${desiredKey}=${desiredVal}")
            }
        }
    }

    $applySectionRemovals = {
        param([string]$SecName, [string[]]$RemoveKeys)
        if ($null -eq $RemoveKeys -or $RemoveKeys.Count -eq 0) { return }
        if (-not $sectionLines.ContainsKey($SecName)) { return }
        $removeSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($rk in @($RemoveKeys)) {
            if (-not [string]::IsNullOrWhiteSpace($rk)) { [void]$removeSet.Add($rk) }
        }
        if ($removeSet.Count -eq 0) { return }
        $linesList = $sectionLines[$SecName]
        for ($li = $linesList.Count - 1; $li -ge 0; $li--) {
            $t = $linesList[$li].Trim()
            if ([string]::IsNullOrWhiteSpace($t) -or $t.StartsWith('#') -or $t.StartsWith(';')) { continue }
            $eq = $t.IndexOf('=')
            if ($eq -gt 0) {
                $k = $t.Substring(0, $eq).Trim()
                if ($removeSet.Contains($k)) {
                    $linesList.RemoveAt($li)
                }
            }
        }
    }

    & $applySectionRemovals 'wsl2' $RemoveWsl2Keys
    & $applySectionRemovals 'experimental' $RemoveExperimentalKeys
    & $applySectionMerge 'wsl2' $Wsl2Values $AlwaysEnsureWsl2Keys
    & $applySectionMerge 'experimental' $ExperimentalValues $AlwaysEnsureExperimentalKeys

    $outLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($pLine in $preamble) { [void]$outLines.Add($pLine) }
    for ($si = 0; $si -lt $sectionOrder.Count; $si++) {
        $secKey = $sectionOrder[$si]
        if ($outLines.Count -gt 0 -and (-not [string]::IsNullOrWhiteSpace($outLines[$outLines.Count - 1]))) {
            [void]$outLines.Add('')
        }
        [void]$outLines.Add($sectionHeaders[$secKey])
        $secBody = $sectionLines[$secKey]
        # Trim trailing blank lines on the final section only.
        $limit = $secBody.Count
        if ($si -eq ($sectionOrder.Count - 1)) {
            while ($limit -gt 0 -and [string]::IsNullOrWhiteSpace($secBody[$limit - 1])) { $limit-- }
        }
        for ($bi = 0; $bi -lt $limit; $bi++) {
            [void]$outLines.Add($secBody[$bi])
        }
    }
    $mergedContent = (($outLines.ToArray() -join "`r`n") + "`r`n")
    $existingNormalized = if ([string]::IsNullOrEmpty($ExistingContent)) { '' } else { $ExistingContent.Replace("`r`n", "`n").Replace("`r", "`n") }
    $mergedNormalized = $mergedContent.Replace("`r`n", "`n")
    $changed = ($existingNormalized -cne $mergedNormalized)

    return [pscustomobject]@{
        Content = $mergedContent
        Changed = $changed
    }
}

function Get-OscarProfilePathForSid([string]$Sid) {
    if ([string]::IsNullOrWhiteSpace($Sid) -or $Sid -cnotmatch '^S-1-[0-9-]+$') { return $null }
    $regPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$Sid"
    if (-not (Test-Path -LiteralPath $regPath)) { return $null }
    try {
        $props = Get-ItemProperty -LiteralPath $regPath -ErrorAction Stop
        $p = [string]$props.ProfileImagePath
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p -PathType Container)) {
            return [System.IO.Path]::GetFullPath($p)
        }
    } catch {}
    return $null
}

function Get-OscarCandidateUserProfiles([string]$PreferredOwnerSid = '') {
    $profiles = New-Object 'System.Collections.Generic.List[string]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $addProfile = {
        param([string]$PathCandidate)
        if ([string]::IsNullOrWhiteSpace($PathCandidate)) { return }
        try {
            $full = [System.IO.Path]::GetFullPath($PathCandidate)
            $sysRoot = $env:SystemRoot
            if (-not [string]::IsNullOrWhiteSpace($sysRoot)) {
                $fullSys = [System.IO.Path]::GetFullPath($sysRoot).TrimEnd('\') + '\'
                if ($full.StartsWith($fullSys, [StringComparison]::OrdinalIgnoreCase)) { return }
            }
            if ((Test-Path -LiteralPath $full -PathType Container) -and $seen.Add($full)) {
                [void]$profiles.Add($full)
            }
        } catch {}
    }

    if (-not [string]::IsNullOrWhiteSpace($PreferredOwnerSid)) {
        & $addProfile (Get-OscarProfilePathForSid $PreferredOwnerSid)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        & $addProfile $env:USERPROFILE
    }
    $listRoot = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    if (Test-Path -LiteralPath $listRoot) {
        try {
            foreach ($subKey in @(Get-ChildItem -LiteralPath $listRoot -ErrorAction SilentlyContinue)) {
                if ($subKey.PSChildName -cmatch '^S-1-5-21-') {
                    $props = Get-ItemProperty -LiteralPath $subKey.PSPath -ErrorAction SilentlyContinue
                    if ($null -ne $props -and $null -ne $props.PSObject.Properties['ProfileImagePath']) {
                        & $addProfile ([string]$props.ProfileImagePath)
                    }
                }
            }
        } catch {}
    }
    return @($profiles.ToArray())
}

function Test-OscarVhdxSparseFlag([string]$VhdxPath) {
    if ([string]::IsNullOrWhiteSpace($VhdxPath) -or (-not (Test-Path -LiteralPath $VhdxPath -PathType Leaf))) {
        return $null
    }
    $item = Get-Item -LiteralPath $VhdxPath -Force -ErrorAction SilentlyContinue
    if (-not $item -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $null
    }
    $fsutilExe = Join-Path $env:SystemRoot 'System32\fsutil.exe'
    if (-not (Test-Path -LiteralPath $fsutilExe -PathType Leaf)) { $fsutilExe = 'fsutil.exe' }
    $res = Invoke-OscarProcessDirect -FileName $fsutilExe -Arguments @('sparse', 'queryflag', $VhdxPath) -TimeoutMs 5000
    if ($res.TimedOut -or $res.ExitCode -ne 0) {
        return $null
    }
    $txt = [string]$res.StdOut
    if ($txt -match 'NOT\s+set\s+as\s+sparse') { return $false }
    if ($txt -match 'is\s+set\s+as\s+sparse') { return $true }
    return $null
}

function Get-OscarActiveVhdxInfo {
    param(
        [string]$ManifestPath = '',
        [string]$Runtime = '',
        [string]$WslDistro = '',
        [string]$OwnerSid = ''
    )
    $rt = Get-OscarWindowsRuntime -ManifestPath $ManifestPath
    $effRuntime = if (-not [string]::IsNullOrWhiteSpace($Runtime)) { $Runtime } else { $rt.Runtime }
    $effDistro = if (-not [string]::IsNullOrWhiteSpace($WslDistro)) { $WslDistro } else { $rt.WslDistro }
    $effOwnerSid = if (-not [string]::IsNullOrWhiteSpace($OwnerSid)) { $OwnerSid } else { $rt.OwnerSid }
    $candidates = New-Object 'System.Collections.Generic.List[string]'

    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_WSL_VHDX_PATH)) {
        [void]$candidates.Add($env:OSCAR_WSL_VHDX_PATH)
    }

    $profiles = @(Get-OscarCandidateUserProfiles $effOwnerSid)
    if ($effRuntime -ceq 'wsl-native') {
        if (-not [string]::IsNullOrWhiteSpace($rt.InstallDir)) {
            [void]$candidates.Add((Join-Path $rt.InstallDir 'ext4.vhdx'))
        }
        $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
        [void]$candidates.Add([System.IO.Path]::Combine($progData, 'OSCAR', 'wsl', $effDistro, 'ext4.vhdx'))
        foreach ($prof in $profiles) {
            [void]$candidates.Add((Join-Path $prof ("AppData\Local\OSCAR\wsl\" + $effDistro + '\ext4.vhdx')))
        }
        $lxssKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
        if (Test-Path -LiteralPath $lxssKey) {
            try {
                foreach ($k in @(Get-ChildItem -LiteralPath $lxssKey -ErrorAction SilentlyContinue)) {
                    $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
                    if ($null -ne $p -and $null -ne $p.PSObject.Properties['DistributionName'] -and
                        [String]::Equals([string]$p.DistributionName, $effDistro, [StringComparison]::OrdinalIgnoreCase) -and
                        $null -ne $p.PSObject.Properties['BasePath']) {
                        $bp = ([string]$p.BasePath) -replace '^\\\\\?\\', ''
                        if (-not [string]::IsNullOrWhiteSpace($bp)) {
                            [void]$candidates.Add((Join-Path $bp 'ext4.vhdx'))
                        }
                    }
                }
            } catch {}
        }
    } else {
        foreach ($prof in $profiles) {
            [void]$candidates.Add((Join-Path $prof 'AppData\Local\Docker\wsl\disk\docker_data.vhdx'))
            [void]$candidates.Add((Join-Path $prof 'AppData\Local\Docker\wsl\data\ext4.vhdx'))
        }
    }

    $bestFile = $null
    $seenPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($cand in $candidates) {
        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
        try {
            $full = [System.IO.Path]::GetFullPath($cand)
            if (-not $seenPaths.Add($full)) { continue }
            $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
            if ($item -and (-not $item.PSIsContainer) -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                if ($null -eq $bestFile -or $item.Length -gt $bestFile.Length) {
                    $bestFile = $item
                }
            }
        } catch {}
    }

    if ($null -eq $bestFile) {
        return [pscustomobject]@{
            Found     = $false
            Path      = ''
            Bytes     = $null
            SizeBytes = $null
            Sparse    = $null
            Runtime   = $effRuntime
            WslDistro = $effDistro
        }
    }
    $physBytes = Get-OscarFilePhysicalBytes $bestFile.FullName ([int64]$bestFile.Length)
    return [pscustomobject]@{
        Found     = $true
        Path      = $bestFile.FullName
        Bytes     = [int64]$physBytes
        SizeBytes = [int64]$physBytes
        Sparse    = (Test-OscarVhdxSparseFlag $bestFile.FullName)
        Runtime   = $effRuntime
        WslDistro = $effDistro
    }
}

function Remove-StaleVhdxPendingMarker {
    $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
    $markerPath = [System.IO.Path]::Combine($progData, 'OSCAR', 'compact-docker-vhdx.pending')
    try {
        $item = Get-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
        if ($item -and (-not $item.PSIsContainer) -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
            Remove-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
            return $true
        }
    } catch {}
    return $false
}

function Get-OscarWslInodeStats {
    param([string]$ManifestPath = '')
    $empty = [pscustomobject]@{
        UsedPct                     = $null
        UsedCount                   = $null
        TotalCount                  = $null
        Ext4UsedBytes               = $null
        Ext4TotalBytes              = $null
        GuestRebootRequired         = $null
        GuestPendingSecurityUpdates = $null
        GuestLastPatchedAt          = $null
    }
    try {
        $rt = Get-OscarWindowsRuntime -ManifestPath $ManifestPath
        $wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
        if (-not (Test-Path -LiteralPath $wslExe -PathType Leaf)) { return $empty }

        # Never cold-start WSL during a health snapshot; query only if already running.
        # Retry once on transient wsl.exe timeout under heavy disk or container I/O so
        # ext4/slack telemetry does not flicker to null in status.json.
        $runningRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--list', '--running', '--quiet') -TimeoutMs 8000
        if ($runningRes.TimedOut) {
            Start-Sleep -Milliseconds 500
            $runningRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--list', '--running', '--quiet') -TimeoutMs 8000
        }
        if ($runningRes.TimedOut -or $runningRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($runningRes.StdOut)) {
            return $empty
        }
        $cleanRunning = $runningRes.StdOut.Replace([string][char]0, '').Replace([string][char]0xFEFF, '')
        $runningDistros = @($cleanRunning -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
        $targetDistro = if ($rt.Runtime -ceq 'wsl-native') { $rt.WslDistro } else { 'docker-desktop' }
        $isRunning = $false
        foreach ($d in $runningDistros) {
            if ([String]::Equals($d, $targetDistro, [StringComparison]::OrdinalIgnoreCase)) {
                $isRunning = $true
                break
            }
        }
        if (-not $isRunning) { return $empty }

        # Quote-free, awk-free, variable-free POSIX df + guest maintenance stamp probe (GNU coreutils + BusyBox safe)
        $shCmd = if ($rt.Runtime -ceq 'wsl-native') {
            'echo INODE; (df -P -i /var/lib/docker 2>/dev/null || df -P -i /); echo BLOCK; (df -P -k /var/lib/docker 2>/dev/null || df -P -k /); echo GUEST; [ -f /var/run/reboot-required ] && echo REBOOT=1 || echo REBOOT=0; if [ -f /var/lib/oscar-host/last-patched-at ]; then printf LASTPATCH=; cat /var/lib/oscar-host/last-patched-at 2>/dev/null; echo; elif [ -f /var/lib/apt/periodic/upgrade-stamp ]; then printf LASTPATCH_EPOCH=; stat -c %Y /var/lib/apt/periodic/upgrade-stamp 2>/dev/null; elif [ -f /var/log/dpkg.log ]; then printf LASTPATCH_EPOCH=; stat -c %Y /var/log/dpkg.log 2>/dev/null; fi; if [ -f /var/lib/oscar-host/pending-security-updates ]; then printf SECUPDATES=; cat /var/lib/oscar-host/pending-security-updates 2>/dev/null; echo; elif [ -f /var/lib/update-notifier/updates-available ]; then sed -n s/^/UPDAVAIL=/p /var/lib/update-notifier/updates-available 2>/dev/null; fi'
        } else {
            'echo INODE; df -P -i /; echo BLOCK; df -P -k /'
        }
        $dfRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $targetDistro, '-u', 'root', '--', 'sh', '-c', $shCmd) -TimeoutMs 12000
        if ($dfRes.TimedOut) {
            Start-Sleep -Milliseconds 750
            $dfRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $targetDistro, '-u', 'root', '--', 'sh', '-c', $shCmd) -TimeoutMs 12000
        }
        if ($dfRes.TimedOut -or $dfRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($dfRes.StdOut)) {
            return $empty
        }
        $usedPct = $null
        $usedCount = $null
        $totalCount = $null
        $ext4UsedBytes = $null
        $ext4TotalBytes = $null
        $guestRebootRequired = $null
        $guestPendingSec = $null
        $guestLastPatchedAt = $null
        $section = ''
        $cleanDf = $dfRes.StdOut.Replace([string][char]0, '').Replace([string][char]0xFEFF, '')
        foreach ($rawLine in @($cleanDf -split '\r?\n')) {
            $line = $rawLine.Trim()
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            if ($line -ceq 'INODE') { $section = 'INODE'; continue }
            if ($line -ceq 'BLOCK') { $section = 'BLOCK'; continue }
            if ($line -ceq 'GUEST') { $section = 'GUEST'; continue }
            if ($section -ceq 'GUEST') {
                if ($line -ceq 'REBOOT=1') {
                    $guestRebootRequired = $true
                } elseif ($line -ceq 'REBOOT=0') {
                    $guestRebootRequired = $false
                } elseif ($line -cmatch '^LASTPATCH=(.+)$') {
                    $cand = $Matches[1].Trim()
                    $dto = [DateTimeOffset]::MinValue
                    if ([DateTimeOffset]::TryParse($cand, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) {
                        $guestLastPatchedAt = $dto.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
                    }
                } elseif ($line -cmatch '^LASTPATCH_EPOCH=(\d+)$') {
                    $ep = [int64]0
                    if ([int64]::TryParse($Matches[1], [ref]$ep) -and $ep -gt 946684800) {
                        $guestLastPatchedAt = [DateTimeOffset]::FromUnixTimeSeconds($ep).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
                    }
                } elseif ($line -cmatch '^SECUPDATES=(\d+)$') {
                    $nSec = 0
                    if ([int]::TryParse($Matches[1], [ref]$nSec) -and $nSec -ge 0) {
                        $guestPendingSec = $nSec
                    }
                } elseif ($line -cmatch '^UPDAVAIL=(\d+)\s+.*security') {
                    $nSec = 0
                    if ([int]::TryParse($Matches[1], [ref]$nSec) -and $nSec -ge 0) {
                        if ($null -eq $guestPendingSec -or $nSec -gt $guestPendingSec) {
                            $guestPendingSec = $nSec
                        }
                    }
                }
                continue
            }
            if ($line -match '^Filesystem\s+') { continue }
            $cols = @($line -split '\s+')
            if ($section -ceq 'INODE' -and $null -eq $totalCount -and $cols.Count -ge 4 -and $cols[1] -match '^\d+$' -and $cols[2] -match '^\d+$') {
                $tInodes = [int64]$cols[1]
                $uInodes = [int64]$cols[2]
                if ($tInodes -gt 0) {
                    $totalCount = $tInodes
                    $usedCount = $uInodes
                    $usedPct = [Math]::Round(([double]$uInodes / [double]$tInodes) * 100.0, 2)
                }
            } elseif ($section -ceq 'BLOCK' -and $null -eq $ext4TotalBytes -and $cols.Count -ge 4 -and $cols[1] -match '^\d+$' -and $cols[2] -match '^\d+$') {
                $tKib = [int64]$cols[1]
                $uKib = [int64]$cols[2]
                if ($tKib -gt 0) {
                    $ext4TotalBytes = [int64]($tKib * [int64]1024)
                    $ext4UsedBytes = [int64]($uKib * [int64]1024)
                }
            }
        }
        return [pscustomobject]@{
            UsedPct                     = $usedPct
            UsedCount                   = $usedCount
            TotalCount                  = $totalCount
            Ext4UsedBytes               = $ext4UsedBytes
            Ext4TotalBytes              = $ext4TotalBytes
            GuestRebootRequired         = $guestRebootRequired
            GuestPendingSecurityUpdates = $guestPendingSec
            GuestLastPatchedAt          = $guestLastPatchedAt
        }
    } catch {}
    return $empty
}

function Enter-OscarAgentPidLock {
    param(
        [Parameter(Mandatory = $true)][string]$AgentName,
        [string]$MatchPattern = ''
    )
    if ($AgentName -cnotmatch '^[A-Za-z0-9._-]{1,64}$') {
        throw "Invalid agent lock name: $AgentName"
    }
    $lockDir = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_AGENT_LOCK_DIR)) {
        [System.IO.Path]::GetFullPath($env:OSCAR_AGENT_LOCK_DIR)
    } else {
        $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
        [System.IO.Path]::Combine($progData, 'OSCAR', 'locks')
    }
    Assert-OscarRuntimeNoReparse $lockDir
    if (-not (Test-Path -LiteralPath $lockDir -PathType Container)) {
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    }
    Assert-OscarRuntimeNoReparse $lockDir
    $pidFile = Join-Path $lockDir "$AgentName.pid"
    $existing = Get-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    if ($existing) {
        if ($existing.PSIsContainer -or ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Agent PID lock path is unsafe: $pidFile"
        }
        try {
            $rawPid = ([System.IO.File]::ReadAllText($pidFile, $script:OscarRuntimeUtf8NoBom)).Trim()
            $oldPid = 0
            if ([int]::TryParse($rawPid, [ref]$oldPid) -and $oldPid -gt 0 -and $oldPid -ne $PID) {
                $proc = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
                if ($null -ne $proc) {
                    $isSameAgent = $true
                    if (-not [string]::IsNullOrWhiteSpace($MatchPattern)) {
                        try {
                            $cim = Get-CimInstance Win32_Process -Filter "ProcessId = $oldPid" -ErrorAction SilentlyContinue
                            if ($null -ne $cim -and (-not ([string]$cim.CommandLine -match $MatchPattern))) {
                                $isSameAgent = $false
                            }
                        } catch {}
                    }
                    if ($isSameAgent) {
                        return [pscustomobject]@{ Acquired = $false; PidFile = $pidFile; ExistingPid = $oldPid }
                    }
                }
            }
        } catch {}
    }
    Write-OscarAtomicUtf8File -DestinationPath $pidFile -Content "$PID`n"
    return [pscustomobject]@{ Acquired = $true; PidFile = $pidFile; ExistingPid = 0 }
}

function Exit-OscarAgentPidLock([string]$PidFile) {
    if ([string]::IsNullOrWhiteSpace($PidFile)) { return }
    try {
        $item = Get-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
        if ($item -and (-not $item.PSIsContainer) -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
            $raw = ([System.IO.File]::ReadAllText($PidFile, $script:OscarRuntimeUtf8NoBom)).Trim()
            if ($raw -ceq [string]$PID) {
                Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {}
}

function Get-OscarWslKeepalivePausePath {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_WSL_KEEPALIVE_PAUSE_PATH)) {
        return [System.IO.Path]::GetFullPath($env:OSCAR_WSL_KEEPALIVE_PAUSE_PATH)
    }
    $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
    return [System.IO.Path]::Combine($progData, 'OSCAR', 'wsl-keepalive.paused')
}

function Stop-OscarWslKeepaliveProcesses {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    try {
        if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
            $procs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'wsl.exe'" -ErrorAction SilentlyContinue)
            foreach ($p in $procs) {
                if ($null -ne $p -and ([string]$p.CommandLine -match 'oscar-wsl-keepalive')) {
                    try { Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue } catch {}
                }
            }
        }
    } catch {}
}

function Start-OscarWslKeepalive {
    param(
        [string]$TaskName = 'OSCAR-WSL-BootStart',
        [bool]$ClearPause = $true,
        [bool]$ForceRestart = $false,
        [string]$ManifestPath = ''
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $false }
    try {
        $rt = Get-OscarWindowsRuntime -ManifestPath $ManifestPath
        if ($rt.Runtime -cne 'wsl-native') { return $false }
        $pausePath = Get-OscarWslKeepalivePausePath
        if ($ClearPause) {
            if (Test-Path -LiteralPath $pausePath -PathType Leaf) {
                Remove-Item -LiteralPath $pausePath -Force -ErrorAction SilentlyContinue
            }
        } elseif (Test-Path -LiteralPath $pausePath -PathType Leaf) {
            return $false
        }
        if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return $false }
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -eq $task -or [string]$task.State -eq 'Disabled') { return $false }
        if ($ForceRestart -and [string]$task.State -eq 'Running') {
            try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch {}
            Stop-OscarWslKeepaliveProcesses
            Start-Sleep -Milliseconds 300
            $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        }
        if ($null -ne $task -and [string]$task.State -ne 'Running') {
            Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        }
        return $true
    } catch {
        return $false
    }
}

function Stop-OscarWslKeepalive {
    param(
        [string]$TaskName = 'OSCAR-WSL-BootStart',
        [bool]$SetPause = $true
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $false }
    try {
        if ($SetPause) {
            $pausePath = Get-OscarWslKeepalivePausePath
            $ts = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
            Write-OscarAtomicUtf8File -DestinationPath $pausePath -Content "pausedAtUtc=$ts`n"
        }
        if (Get-Command Stop-ScheduledTask -ErrorAction SilentlyContinue) {
            try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue } catch {}
        }
        Stop-OscarWslKeepaliveProcesses
        return $true
    } catch {
        return $false
    }
}

# ---------------------------------------------------------------------------
# Multi-Admin S4U Maintenance Broker & All-Users Start Menu Shortcut (#274)
# ---------------------------------------------------------------------------
function Get-OscarMaintenanceQueueDir {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_MAINTENANCE_QUEUE_DIR)) {
        return [System.IO.Path]::GetFullPath($env:OSCAR_MAINTENANCE_QUEUE_DIR)
    }
    $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
    return [System.IO.Path]::Combine($progData, 'OSCAR', 'maintenance-queue')
}

function Get-OscarMaintenanceShortcutPath {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_MAINTENANCE_SHORTCUT_PATH)) {
        return [System.IO.Path]::GetFullPath($env:OSCAR_MAINTENANCE_SHORTCUT_PATH)
    }
    $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
    return [System.IO.Path]::Combine($progData, 'Microsoft', 'Windows', 'Start Menu', 'Programs', 'OSCAR', 'OSCAR Maintenance Utility.lnk')
}

function Initialize-OscarMaintenanceQueueDirectory {
    param(
        [string]$QueueDir = '',
        [string]$OwnerSid = ''
    )
    $root = if (-not [string]::IsNullOrWhiteSpace($QueueDir)) { [System.IO.Path]::GetFullPath($QueueDir) } else { Get-OscarMaintenanceQueueDir }
    Assert-OscarRuntimeNoReparse $root
    $parentRoot = Split-Path -Parent $root
    if ([string]::IsNullOrWhiteSpace($QueueDir) -and [string]::IsNullOrWhiteSpace($env:OSCAR_MAINTENANCE_QUEUE_DIR)) {
        [void](Protect-OscarProgramDataRoot -RootPath $parentRoot)
    }
    foreach ($sub in @('', 'requests', 'results', 'logs', 'staging')) {
        $dirPath = if ($sub) { Join-Path $root $sub } else { $root }
        if (-not (Test-Path -LiteralPath $dirPath -PathType Container)) {
            New-Item -ItemType Directory -Path $dirPath -Force | Out-Null
        }
        Assert-OscarRuntimeNoReparse $dirPath
    }

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        try {
            $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
            if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
                $acl = New-Object System.Security.AccessControl.DirectorySecurity
                $acl.SetAccessRuleProtection($true, $false)
                $inheritFlags = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
                $propFlags = [System.Security.AccessControl.PropagationFlags]::None
                $full = [System.Security.AccessControl.FileSystemRights]::FullControl
                $allow = [System.Security.AccessControl.AccessControlType]::Allow

                $sysSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
                $admSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
                $acl.SetAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, $full, $inheritFlags, $propFlags, $allow)))
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($admSid, $full, $inheritFlags, $propFlags, $allow)))

                $resolvedOwner = $OwnerSid
                if ([string]::IsNullOrWhiteSpace($resolvedOwner)) {
                    try { $resolvedOwner = (Get-OscarWindowsRuntime).OwnerSid } catch {}
                }
                if (-not [string]::IsNullOrWhiteSpace($resolvedOwner) -and $resolvedOwner -cmatch '^S-1-[0-9-]+$') {
                    try {
                        $ownSidObj = New-Object System.Security.Principal.SecurityIdentifier($resolvedOwner)
                        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($ownSidObj, $full, $inheritFlags, $propFlags, $allow)))
                    } catch {}
                }
                Set-Acl -LiteralPath $root -AclObject $acl
            }
        } catch {}
    }
    return $root
}

function Test-OscarMaintenanceAdminAuthorized {
    param(
        [string]$RequiredGroup = ''
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        return [pscustomobject]@{ Authorized = $false; Reason = 'Windows host required.'; IsOwner = $false; AccountName = ''; Sid = '' }
    }
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    $acct = if ($null -ne $id) { [string]$id.Name } else { '' }
    $sid = if ($null -ne $id -and $null -ne $id.User) { [string]$id.User.Value } else { '' }
    $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $rt = Get-OscarWindowsRuntime
    $isOwner = (-not [string]::IsNullOrWhiteSpace($rt.OwnerSid)) -and ([String]::Equals($sid, $rt.OwnerSid, [StringComparison]::OrdinalIgnoreCase))

    if (-not $isAdmin) {
        return [pscustomobject]@{
            Authorized  = $false
            Reason      = 'Windows Administrator elevation (UAC) is required to run OSCAR Maintenance Utility.'
            IsOwner     = $isOwner
            AccountName = $acct
            Sid         = $sid
        }
    }

    $groupName = if (-not [string]::IsNullOrWhiteSpace($RequiredGroup)) {
        $RequiredGroup.Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace($env:OSCAR_MAINTENANCE_ADMIN_GROUP)) {
        $env:OSCAR_MAINTENANCE_ADMIN_GROUP.Trim()
    } else {
        ''
    }

    if (-not [string]::IsNullOrWhiteSpace($groupName) -and -not $isOwner) {
        $inGroup = $false
        try { $inGroup = $principal.IsInRole($groupName) } catch {}
        if (-not $inGroup) {
            return [pscustomobject]@{
                Authorized  = $false
                Reason      = "Account '$acct' is not a member of the authorized maintenance group '$groupName'."
                IsOwner     = $false
                AccountName = $acct
                Sid         = $sid
            }
        }
    }

    return [pscustomobject]@{
        Authorized  = $true
        Reason      = if ($isOwner) { 'Direct owner Administrator session.' } else { 'Elevated Administrator session via Multi-Admin S4U Broker.' }
        IsOwner     = $isOwner
        AccountName = $acct
        Sid         = $sid
    }
}

function Install-OscarMaintenanceWorkerTask {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir,
        [string]$TaskName = 'OSCAR-Maintenance-Worker'
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $false }
    if ($env:OSCAR_MAINTENANCE_SKIP_TASK -eq '1') { return $false }
    if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) { return $false }
    $guiScript = Join-Path ([System.IO.Path]::GetFullPath($ReleaseDir)) 'oscar-maintenance-gui.ps1'
    if (-not (Test-Path -LiteralPath $guiScript -PathType Leaf)) { return $false }

    $rt = Get-OscarWindowsRuntime
    [void](Initialize-OscarMaintenanceQueueDirectory -OwnerSid $rt.OwnerSid)

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$guiScript`" -WorkerProcessQueue" -WorkingDirectory ([System.IO.Path]::GetFullPath($ReleaseDir))
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3) -Priority 5
    $principal = Get-OscarAgentTaskPrincipal
    Register-ScheduledTask -TaskName $TaskName -Action $action -Settings $settings -Principal $principal -Description 'OSCAR Multi-Admin S4U Maintenance Worker (executes admin-queued WSL maintenance under ownerSid without shared passwords).' -Force | Out-Null
    return $true
}

function Install-OscarMaintenanceShortcut {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir,
        [string]$ShortcutPath = ''
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return '' }
    $guiScript = Join-Path ([System.IO.Path]::GetFullPath($ReleaseDir)) 'oscar-maintenance-gui.ps1'
    if (-not (Test-Path -LiteralPath $guiScript -PathType Leaf)) { return '' }

    $lnkPath = if (-not [string]::IsNullOrWhiteSpace($ShortcutPath)) { [System.IO.Path]::GetFullPath($ShortcutPath) } else { Get-OscarMaintenanceShortcutPath }
    $lnkDir = Split-Path -Parent $lnkPath
    Assert-OscarRuntimeNoReparse $lnkDir
    if (-not (Test-Path -LiteralPath $lnkDir -PathType Container)) {
        New-Item -ItemType Directory -Path $lnkDir -Force | Out-Null
    }
    Assert-OscarRuntimeNoReparse $lnkDir

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $shell = New-Object -ComObject WScript.Shell
    $sc = $shell.CreateShortcut($lnkPath)
    $sc.TargetPath = $psExe
    $sc.Arguments = "-NoLogo -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$guiScript`""
    $sc.WorkingDirectory = [System.IO.Path]::GetFullPath($ReleaseDir)
    $sc.Description = 'OSCAR Maintenance Utility (Guided Windows host and OSCAR-Linux maintenance; prompts for Administrator UAC)'
    $sc.IconLocation = (Join-Path $env:SystemRoot 'System32\shell32.dll') + ',21'
    $sc.Save()

    # Set ShellLinkDataFlags SLDF_RUNAS_USER (bit 0x20 at byte offset 0x15) so clicking triggers Windows UAC natively.
    $bytes = [System.IO.File]::ReadAllBytes($lnkPath)
    if ($bytes.Length -gt 0x15) {
        $bytes[0x15] = $bytes[0x15] -bor 0x20
        [System.IO.File]::WriteAllBytes($lnkPath, $bytes)
    }
    return $lnkPath
}

function Get-OscarWslExecutable {
    $p = Join-Path $env:SystemRoot 'System32\wsl.exe'
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    return 'wsl.exe'
}

function Invoke-OscarWslCommand {
    <#
    .SYNOPSIS
    Safely invokes native wsl.exe under Windows PowerShell 5.1 without allowing
    benign cold-boot stderr warnings (such as systemd user-session notices after
    VHDX compaction or wsl --shutdown) to trigger a terminating WriteErrorException
    under $ErrorActionPreference = 'Stop'. Strictly inspects $LASTEXITCODE.
    #>
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [string]$WslExe = '',
        [string]$StdinText = $null,
        [switch]$Quiet,
        [switch]$MergeStderr,
        [switch]$PassThruOutput,
        [switch]$ThrowOnNonZero,
        [string]$ErrorMessagePrefix = 'wsl.exe command failed'
    )
    $exe = if (-not [string]::IsNullOrWhiteSpace($WslExe)) { $WslExe } else { Get-OscarWslExecutable }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $captured = New-Object 'System.Collections.Generic.List[string]'
    $exitCode = 0
    try {
        $rawOut = @()
        if ($null -ne $StdinText) {
            if ($Quiet) {
                $StdinText | & $exe @Arguments *> $null
            } elseif ($MergeStderr) {
                $rawOut = @($StdinText | & $exe @Arguments 2>&1)
            } elseif ($PassThruOutput) {
                $StdinText | & $exe @Arguments 2>&1 | ForEach-Object {
                    if ($_ -is [System.Management.Automation.ErrorRecord]) {
                        $m = if ($null -ne $_.Exception) { [string]$_.Exception.Message } else { [string]$_ }
                        [void]$captured.Add($m)
                        Write-Host $m
                    } elseif ($null -ne $_) {
                        $s = [string]$_
                        [void]$captured.Add($s)
                        Write-Host $s
                    }
                }
            } else {
                $rawOut = @($StdinText | & $exe @Arguments 2>$null)
            }
        } else {
            if ($Quiet) {
                & $exe @Arguments *> $null
            } elseif ($MergeStderr) {
                $rawOut = @(& $exe @Arguments 2>&1)
            } elseif ($PassThruOutput) {
                & $exe @Arguments 2>&1 | ForEach-Object {
                    if ($_ -is [System.Management.Automation.ErrorRecord]) {
                        $m = if ($null -ne $_.Exception) { [string]$_.Exception.Message } else { [string]$_ }
                        [void]$captured.Add($m)
                        Write-Host $m
                    } elseif ($null -ne $_) {
                        $s = [string]$_
                        [void]$captured.Add($s)
                        Write-Host $s
                    }
                }
            } else {
                $rawOut = @(& $exe @Arguments 2>$null)
            }
        }
        $exitCode = if (Test-Path Variable:LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        foreach ($entry in $rawOut) {
            if ($entry -is [System.Management.Automation.ErrorRecord]) {
                $msg = if ($null -ne $entry.Exception) { [string]$entry.Exception.Message } else { [string]$entry }
                [void]$captured.Add($msg)
            } elseif ($null -ne $entry) {
                [void]$captured.Add([string]$entry)
            }
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }
    $outArray = @($captured.ToArray())
    if ($ThrowOnNonZero -and $exitCode -ne 0) {
        $tail = if ($outArray.Count -gt 0) { ' :: ' + (($outArray | Select-Object -Last 5) -join ' | ') } else { '' }
        throw "${ErrorMessagePrefix} (exit ${exitCode})${tail}"
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = $outArray
        Text     = ($outArray -join "`n").Trim()
    }
}

function Invoke-OscarResolvedDockerCommand {
    <#
    .SYNOPSIS
    Executes a command object returned by Resolve-OscarDockerCommand with PowerShell 5.1
    native stderr isolation so wsl.exe cold-boot warnings never abort valid docker/compose
    invocations under $ErrorActionPreference = 'Stop'.
    #>
    param(
        [Parameter(Mandatory = $true)]$ResolvedCommand,
        [string]$StdinText = $null,
        [switch]$Quiet,
        [switch]$MergeStderr,
        [switch]$PassThruOutput,
        [switch]$ThrowOnNonZero,
        [string]$ErrorMessagePrefix = 'Docker command failed'
    )
    $splatArgs = @($ResolvedCommand.Arguments)
    return (Invoke-OscarWslCommand `
        -WslExe ([string]$ResolvedCommand.FilePath) `
        -Arguments $splatArgs `
        -StdinText $StdinText `
        -Quiet:$Quiet `
        -MergeStderr:$MergeStderr `
        -PassThruOutput:$PassThruOutput `
        -ThrowOnNonZero:$ThrowOnNonZero `
        -ErrorMessagePrefix $ErrorMessagePrefix)
}

function Resolve-OscarCtlBinary {
    param(
        [string]$BaseDir = $PSScriptRoot,
        [switch]$Optional
    )
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_CTL_BIN)) {
        [void]$candidates.Add($env:OSCAR_CTL_BIN.Trim())
    } else {
        if (-not [string]::IsNullOrWhiteSpace($BaseDir)) {
            [void]$candidates.Add((Join-Path $BaseDir 'bin\oscar-ctl-windows-amd64.exe'))
            try {
                [void]$candidates.Add([System.IO.Path]::GetFullPath((Join-Path $BaseDir '..\..\build\oscar-ctl\bin\oscar-ctl-windows-amd64.exe')))
            } catch {}
        }
    }
    foreach ($cand in $candidates) {
        if ([string]::IsNullOrWhiteSpace($cand)) { continue }
        if (Test-Path -LiteralPath $cand -PathType Leaf) {
            $item = Get-Item -LiteralPath $cand -Force -ErrorAction SilentlyContinue
            if ($null -ne $item -and (-not $item.PSIsContainer) -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0)) {
                return $item.FullName
            }
        }
    }
    if ($Optional) {
        return $null
    }
    throw "ERROR: oscar-ctl binary not found (checked OSCAR_CTL_BIN, $BaseDir\bin\oscar-ctl-windows-amd64.exe, and repo build output). Run from a packaged OSCAR release bundle or build oscar-ctl first."
}

function Invoke-OscarCtl {
    param(
        [Parameter(Mandatory = $true)][string]$ReleaseDir,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [switch]$IgnoreErrors
    )
    $ctlExe = Resolve-OscarCtlBinary -BaseDir $ReleaseDir -Optional:$IgnoreErrors
    if ([string]::IsNullOrWhiteSpace($ctlExe)) {
        return 0
    }
    $prevRelDir = $env:OSCAR_RELEASE_DIR
    $prevEap = $ErrorActionPreference
    try {
        $env:OSCAR_RELEASE_DIR = $ReleaseDir
        if ($IgnoreErrors) {
            $ErrorActionPreference = 'Continue'
            & $ctlExe @Arguments *> $null
            $global:LASTEXITCODE = 0
            return 0
        }
        $ErrorActionPreference = 'Continue'
        & $ctlExe @Arguments | Out-Host
        return [int]$LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
        if ($null -eq $prevRelDir) {
            Remove-Item Env:OSCAR_RELEASE_DIR -ErrorAction SilentlyContinue
        } else {
            $env:OSCAR_RELEASE_DIR = $prevRelDir
        }
    }
}
