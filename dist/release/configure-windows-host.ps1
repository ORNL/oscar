[CmdletBinding()]
param(
    [ValidateSet('check', 'apply', 'help')]
    [string]$Mode = 'check',
    [string[]]$AuthorizeSshPublicKey = @(),
    [string]$AuthorizeSshPublicKeyFile,
    [switch]$ConfigureLanHttpsFirewall,
    [switch]$AllowDhcpAddress,
    [switch]$KeepHibernate,
    [ValidateRange(0, 1440)]
    [int]$MonitorTimeoutMinutesAc = 0,
    [ValidateRange(0, 1024)]
    [int]$WslMemoryGb = 0,
    [ValidateRange(0, 512)]
    [int]$WslProcessors = 0,
    [ValidateSet('', 'nat', 'mirrored')]
    [string]$WslNetworkingMode = '',
    [ValidateSet('', 'docker-desktop', 'wsl-native')]
    [string]$Runtime = '',
    [string]$StorageRoot = '',
    [switch]$SkipDefenderExclusions,
    [switch]$ForceWslConfig,
    [switch]$SkipWslConfig,
    [switch]$Json,
    [switch]$Strict
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$HostPrepScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$RuntimeHelperPath = Join-Path $HostPrepScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    . $RuntimeHelperPath
}

$SubSleepGuid = '238c9fa8-0aad-41ed-83f4-97be242c8f20'
$SettingStandbyIdleGuid = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'
$SettingHibernateIdleGuid = '9d7815a6-7ee4-497e-8888-515a05f02364'
$SettingUnattendSleepGuid = '7bc4a2f9-d8fc-4469-b07b-33eb785aaca0'

$SubDiskGuid = '0012ee47-9041-4b5d-9b77-535fba8b1442'
$SettingDiskIdleGuid = '6738e2c4-e8a5-4a42-b16a-e040e769756e'

$SubVideoGuid = '7516b95f-f776-4464-8c53-06167f40cc99'
$SettingVideoIdleGuid = '3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e'

$SubButtonsGuid = '4f971e89-eebd-4455-a8de-9e59040e7347'
$SettingLidActionGuid = '5ca83367-6e45-459f-a27b-476b1d01c936'

$SubUsbGuid = '2a737441-1930-4402-8d77-b2bebba308a3'
$SettingUsbSelectiveSuspendGuid = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
$SettingUsb3LinkPowerGuid = 'd4e98f31-5ffe-4ce1-be31-1b38b384c009'

$SubPciExpressGuid = '501a4d13-42af-4429-9fd1-a8218c268e20'
$SettingPciExpressAspmGuid = 'ee12f906-d277-404b-b6da-e5fa1a576df5'

$SubWirelessGuid = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
$SettingWirelessPowerGuid = '12bbebe6-58d6-4636-95bb-3217ef867c1a'

$SubProcessorGuid = '54533251-82be-4824-96c1-47b60b740d00'
$SettingProcThrottleMinGuid = '893dee8e-2bef-41e0-89c6-b55d0929964c'
$SettingProcThrottleMaxGuid = 'bc5038f7-23e0-4960-96da-33abaf5935ec'
$SettingProcPerfEppGuid = '36687f9e-e3a5-4dbf-b1dc-15eb381c6863'
$SettingProcPerfEpp1Guid = '36687f9e-e3a5-4dbf-b1dc-15eb381c6864'
$SettingProcPerfBoostGuid = 'be337238-0d82-4146-a960-4f3749d470c7'

function Show-HostPrepHelp {
    @'
OSCAR Windows 11 unattended server preparation

  .\configure-windows-host.ps1 [-Mode check|apply] [-Strict] [-Json]
      [-Runtime docker-desktop|wsl-native] [-StorageRoot PATH]
      [-ConfigureLanHttpsFirewall] [-AllowDhcpAddress]
      [-WslMemoryGb INT] [-WslProcessors INT] [-WslNetworkingMode nat|mirrored]
      [-ForceWslConfig] [-SkipWslConfig] [-SkipDefenderExclusions]
      [-MonitorTimeoutMinutesAc 0] [-KeepHibernate]
      [-AuthorizeSshPublicKey KEY[,KEY...]] [-AuthorizeSshPublicKeyFile FILE]

Modes:
  check   Read-only audit of sleep, S0 Modern Standby display-off guard,
          AC processor performance/EPP policy, hibernate, disk spin-down,
          USB selective suspend, PnP USB/NIC power saving, PCIe ASPM, kernel
          crash auto-reboot, OpenSSH Server, Windows Time, Windows Update
          auto-restart guard, Win32 long paths, primary LAN IPv4 address
          stability, wired LAN firewall profile, bounded WSL 2 resource caps
          (.wslconfig), and pre-login/ARSO Docker Engine startup.
  apply   Requires an Administrator Windows PowerShell 5.1 session. Applies
          24/7 unattended server settings and AC low-latency processor EPP
          scheduling without resetting active network links, enables Win32 long
          paths and kernel crash auto-reboot, writes a hardware-proportional
          %USERPROFILE%\.wslconfig if none exists, registers both pre-login
          Session-0 (S4U) and ARSO AtLogOn Docker startup tasks, optionally
          configures Private wired LAN + scoped HTTPS firewall access
          (-ConfigureLanHttpsFirewall), optionally enrolls SSH public keys with
          strict administrators_authorized_keys ACLs, and re-verifies state.
          Site IPv4 assignment remains governed by the local network (static
          NIC config or router DHCP reservation).
'@ | Write-Host
}

function Test-HostAdministrator {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $false }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-HostAdministrator {
    if (-not (Test-HostAdministrator)) {
        throw 'Run configure-windows-host.ps1 -Mode apply from an Administrator Windows PowerShell 5.1 session.'
    }
}

function Assert-NoReparseScriptPath([string]$CandidatePath) {
    if ([string]::IsNullOrWhiteSpace($CandidatePath)) { return }
    $resolved = [IO.Path]::GetFullPath($CandidatePath)
    $current = $resolved
    while (-not [string]::IsNullOrWhiteSpace($current)) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to run from or write through a symlink, junction, or reparse path: $current"
            }
        }
        $parent = Split-Path -Parent $current
        if ([string]::IsNullOrWhiteSpace($parent) -or [String]::Equals($parent, $current, [StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $current = $parent
    }
}

function Test-ModernStandbyPlatform {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $false }
    try {
        if (-not ('OscarHostPowerCapabilities' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OscarHostPowerCapabilities {
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct SYSTEM_POWER_CAPABILITIES {
        [MarshalAs(UnmanagedType.U1)] public bool PowerButtonPresent;
        [MarshalAs(UnmanagedType.U1)] public bool SleepButtonPresent;
        [MarshalAs(UnmanagedType.U1)] public bool LidPresent;
        [MarshalAs(UnmanagedType.U1)] public bool SystemS1;
        [MarshalAs(UnmanagedType.U1)] public bool SystemS2;
        [MarshalAs(UnmanagedType.U1)] public bool SystemS3;
        [MarshalAs(UnmanagedType.U1)] public bool SystemS4;
        [MarshalAs(UnmanagedType.U1)] public bool SystemS5;
        [MarshalAs(UnmanagedType.U1)] public bool HiberFilePresent;
        [MarshalAs(UnmanagedType.U1)] public bool FullWake;
        [MarshalAs(UnmanagedType.U1)] public bool VideoDimPresent;
        [MarshalAs(UnmanagedType.U1)] public bool ApmPresent;
        [MarshalAs(UnmanagedType.U1)] public bool UpsPresent;
        [MarshalAs(UnmanagedType.U1)] public bool ThermalControl;
        [MarshalAs(UnmanagedType.U1)] public bool ProcessorThrottle;
        public byte ProcessorMinThrottle;
        public byte ProcessorMaxThrottle;
        [MarshalAs(UnmanagedType.U1)] public bool FastSystemS4;
        public byte Hiberboot;
        [MarshalAs(UnmanagedType.U1)] public bool WakeAlarmPresent;
        [MarshalAs(UnmanagedType.U1)] public bool AoAc;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 64)] public byte[] Reserved;
    }
    [DllImport("powrprof.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.U1)]
    public static extern bool GetPwrCapabilities(out SYSTEM_POWER_CAPABILITIES lpSystemPowerCapabilities);
}
'@
        }
        $caps = New-Object OscarHostPowerCapabilities+SYSTEM_POWER_CAPABILITIES
        if ([OscarHostPowerCapabilities]::GetPwrCapabilities([ref]$caps)) {
            return [bool]$caps.AoAc
        }
    } catch {
        return $false
    }
    return $false
}

function Test-ValidSshPublicKeyLine([string]$Line) {
    if ([string]::IsNullOrWhiteSpace($Line)) { return $false }
    $trimmed = $Line.Trim()
    if ($trimmed.IndexOf([char]0) -ge 0 -or $trimmed.IndexOf("`r") -ge 0 -or $trimmed.IndexOf("`n") -ge 0) {
        return $false
    }
    return ($trimmed -cmatch '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\s+[A-Za-z0-9+/=]+(\s+[^\r\n]+)?$')
}

function Resolve-RequestedSshPublicKeys([string[]]$InlineKeys, [string]$KeyFilePath) {
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($InlineKeys)) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        foreach ($line in ($entry -split '\r?\n')) {
            $candidate = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($candidate) -or $candidate.StartsWith('#')) { continue }
            if (-not (Test-ValidSshPublicKeyLine $candidate)) {
                throw "Invalid SSH public key entry: $candidate"
            }
            if (-not ($keys -ccontains $candidate)) { $keys.Add($candidate) }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($KeyFilePath)) {
        Assert-NoReparseScriptPath $KeyFilePath
        if (-not (Test-Path -LiteralPath $KeyFilePath -PathType Leaf)) {
            throw "SSH public key file does not exist: $KeyFilePath"
        }
        foreach ($line in [IO.File]::ReadAllLines($KeyFilePath)) {
            $candidate = $line.Trim()
            if ([string]::IsNullOrWhiteSpace($candidate) -or $candidate.StartsWith('#')) { continue }
            if (-not (Test-ValidSshPublicKeyLine $candidate)) {
                throw "Invalid SSH public key in ${KeyFilePath}: $candidate"
            }
            if (-not ($keys -ccontains $candidate)) { $keys.Add($candidate) }
        }
    }
    return @($keys)
}

function Parse-PowerCfgSettingIndices([string[]]$Lines) {
    $acIndex = $null
    $dcIndex = $null
    foreach ($line in @($Lines)) {
        if ($line -match 'Current AC Power Setting Index:\s*0x([0-9A-Fa-f]+)') {
            $acIndex = [Convert]::ToInt64($Matches[1], 16)
        } elseif ($line -match 'Current DC Power Setting Index:\s*0x([0-9A-Fa-f]+)') {
            $dcIndex = [Convert]::ToInt64($Matches[1], 16)
        }
    }
    if ($null -eq $acIndex -and $null -eq $dcIndex) {
        return $null
    }
    return [pscustomobject]@{
        AcValue = $acIndex
        DcValue = $dcIndex
    }
}

function Get-PowerCfgSettingValues([string]$SubGroupGuid, [string]$SettingGuid) {
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& powercfg.exe /query SCHEME_CURRENT $SubGroupGuid $SettingGuid 2>$null)
        $parsed = if ($LASTEXITCODE -eq 0) { Parse-PowerCfgSettingIndices $output } else { $null }
        if ($null -eq $parsed) {
            $output = @(& powercfg.exe /qh SCHEME_CURRENT $SubGroupGuid $SettingGuid 2>$null)
            if ($LASTEXITCODE -ne 0) { return $null }
            $parsed = Parse-PowerCfgSettingIndices $output
        }
        return $parsed
    } finally {
        $ErrorActionPreference = $previousPreference
    }
}

function Set-PowerCfgSettingBoth([string]$SubGroupGuid, [string]$SettingGuid, [int]$AcValue, [int]$DcValue) {
    $existing = Get-PowerCfgSettingValues $SubGroupGuid $SettingGuid
    if ($null -eq $existing) { return $false }
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & powercfg.exe /setacvalueindex SCHEME_CURRENT $SubGroupGuid $SettingGuid $AcValue *> $null
        $acExit = $LASTEXITCODE
        & powercfg.exe /setdcvalueindex SCHEME_CURRENT $SubGroupGuid $SettingGuid $DcValue *> $null
        $dcExit = $LASTEXITCODE
        return ($acExit -eq 0 -and $dcExit -eq 0)
    } finally {
        $ErrorActionPreference = $previousPreference
    }
}

function Set-PowerCfgSettingAcOnly([string]$SubGroupGuid, [string]$SettingGuid, [int]$AcValue) {
    $existing = Get-PowerCfgSettingValues $SubGroupGuid $SettingGuid
    if ($null -eq $existing) { return $false }
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & powercfg.exe /setacvalueindex SCHEME_CURRENT $SubGroupGuid $SettingGuid $AcValue *> $null
        return ($LASTEXITCODE -eq 0)
    } finally {
        $ErrorActionPreference = $previousPreference
    }
}

function Get-ActivePowerSchemeSummary {
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = (@(& powercfg.exe /getactivescheme 2>$null) -join ' ').Trim()
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($output)) { return 'unknown' }
        return $output
    } finally {
        $ErrorActionPreference = $previousPreference
    }
}

function Test-HibernateEnabled {
    $powerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'
    if (-not (Test-Path -LiteralPath $powerKey)) { return $false }
    $props = Get-ItemProperty -LiteralPath $powerKey -ErrorAction SilentlyContinue
    if ($null -eq $props -or $null -eq $props.PSObject.Properties['HibernateEnabled']) {
        return (Test-Path -LiteralPath 'C:\hiberfil.sys')
    }
    return ([int]$props.HibernateEnabled -ne 0)
}

function Protect-SystemAdminDirectory([string]$DirectoryPath) {
    Assert-NoReparseScriptPath $DirectoryPath
    if (-not (Test-Path -LiteralPath $DirectoryPath -PathType Container)) {
        New-Item -ItemType Directory -Path $DirectoryPath -Force | Out-Null
    }
    Assert-NoReparseScriptPath $DirectoryPath
    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $adminsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($adminsSid)
    $fullControl = [Security.AccessControl.FileSystemRights]::FullControl
    $inheritFlags = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propFlags = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $fullControl, $inheritFlags, $propFlags, $allow)))
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($adminsSid, $fullControl, $inheritFlags, $propFlags, $allow)))
    Set-Acl -LiteralPath $DirectoryPath -AclObject $acl
}

function Set-ProtectedSystemAdminScript([string]$ScriptPath, [string]$ScriptContent) {
    $parentDir = Split-Path -Parent $ScriptPath
    Protect-SystemAdminDirectory $parentDir
    Assert-NoReparseScriptPath $ScriptPath
    [IO.File]::WriteAllText($ScriptPath, $ScriptContent, $Utf8NoBom)

    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $adminsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner($adminsSid)
    $fullControl = [Security.AccessControl.FileSystemRights]::FullControl
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $fullControl, $allow)))
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($adminsSid, $fullControl, $allow)))
    Set-Acl -LiteralPath $ScriptPath -AclObject $acl
}

function Test-ProtectedSystemAdminAcl([string]$TargetPath, [bool]$ExpectDirectory) {
    $expectedType = if ($ExpectDirectory) { 'Container' } else { 'Leaf' }
    if (-not (Test-Path -LiteralPath $TargetPath -PathType $expectedType)) {
        return [pscustomobject]@{ Present = $false; Compliant = $true; Detail = 'not present' }
    }
    try {
        Assert-NoReparseScriptPath $TargetPath
    } catch {
        return [pscustomobject]@{ Present = $true; Compliant = $false; Detail = 'contains a reparse point' }
    }
    $acl = Get-Acl -LiteralPath $TargetPath
    if (-not $acl.AreAccessRulesProtected) {
        return [pscustomobject]@{ Present = $true; Compliant = $false; Detail = 'inheritance is still enabled' }
    }
    $allowedSids = @('S-1-5-18', 'S-1-5-32-544')
    foreach ($rule in $acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
            -not ($allowedSids -ccontains $rule.IdentityReference.Value)) {
            return [pscustomobject]@{
                Present = $true
                Compliant = $false
                Detail = "unexpected principal granted access: $($rule.IdentityReference.Value)"
            }
        }
    }
    return [pscustomobject]@{ Present = $true; Compliant = $true; Detail = 'SYSTEM and Administrators only (inheritance disabled)' }
}

function Set-ProtectedAdministratorsAuthorizedKeys([string]$AuthorizedKeysPath, [string[]]$NewKeys) {
    $sshProgramDataDir = Split-Path -Parent $AuthorizedKeysPath
    if (-not (Test-Path -LiteralPath $sshProgramDataDir -PathType Container)) {
        New-Item -ItemType Directory -Path $sshProgramDataDir -Force | Out-Null
    }
    Assert-NoReparseScriptPath $AuthorizedKeysPath
    $mergedLines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $AuthorizedKeysPath -PathType Leaf) {
        foreach ($existingLine in [IO.File]::ReadAllLines($AuthorizedKeysPath)) {
            $trimmed = $existingLine.TrimEnd("`r")
            if (-not [string]::IsNullOrWhiteSpace($trimmed) -and -not ($mergedLines -ccontains $trimmed)) {
                $mergedLines.Add($trimmed)
            }
        }
    }
    foreach ($key in @($NewKeys)) {
        if (-not ($mergedLines -ccontains $key)) {
            $mergedLines.Add($key)
        }
    }
    if ((Test-Path -LiteralPath $AuthorizedKeysPath -PathType Leaf) -or $mergedLines.Count -gt 0) {
        $payload = if ($mergedLines.Count -gt 0) { ($mergedLines -join "`n") + "`n" } else { '' }
        [IO.File]::WriteAllText($AuthorizedKeysPath, $payload, $Utf8NoBom)

        $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
        $adminsSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $acl = New-Object Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $acl.SetOwner($adminsSid)
        $fullControl = [Security.AccessControl.FileSystemRights]::FullControl
        $allow = [Security.AccessControl.AccessControlType]::Allow
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($systemSid, $fullControl, $allow)))
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($adminsSid, $fullControl, $allow)))
        Set-Acl -LiteralPath $AuthorizedKeysPath -AclObject $acl
    }
}

function Test-ProtectedAdministratorsAuthorizedKeysAcl([string]$AuthorizedKeysPath) {
    return (Test-ProtectedSystemAdminAcl $AuthorizedKeysPath $false)
}

function Get-ServerTargetDeviceInstanceIds {
    $ids = @{}
    if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) { return $ids }
    $devices = @(Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_PnPEntity' -ErrorAction SilentlyContinue)
    foreach ($device in $devices) {
        $pnpClass = [string]$device.PNPClass
        $deviceId = [string]$device.DeviceID
        if ([string]::IsNullOrWhiteSpace($deviceId)) { continue }
        if ($pnpClass -in @('USB', 'USBDevice', 'DiskDrive', 'SCSIAdapter', 'HDC', 'Net') -or
            $deviceId -match '^(USB|USBSTOR|UASPSTOR)\\') {
            $ids[$deviceId] = $true
        }
    }
    return $ids
}

function Normalize-WmiInstanceIdToPnP([string]$WmiInstanceName) {
    if ([string]::IsNullOrWhiteSpace($WmiInstanceName)) { return '' }
    return ($WmiInstanceName -replace '_\d+$', '').ToUpperInvariant()
}

function Invoke-DisableDevicePowerSaving([bool]$ApplyChanges) {
    $targetIds = Get-ServerTargetDeviceInstanceIds
    $totalMatched = 0
    $stillEnabled = 0
    $disabledNow = 0
    $accessErrors = 0
    $entries = @(Get-CimInstance -Namespace 'root\wmi' -ClassName 'MSPower_DeviceEnable' -ErrorAction SilentlyContinue)
    foreach ($entry in $entries) {
        $pnpId = Normalize-WmiInstanceIdToPnP ([string]$entry.InstanceName)
        if (-not $targetIds.ContainsKey($pnpId) -and $pnpId -notmatch '^(USB|USBSTOR|UASPSTOR)\\') {
            continue
        }
        $totalMatched++
        if ([bool]$entry.Enable) {
            if ($ApplyChanges) {
                try {
                    Set-CimInstance -InputObject $entry -Property @{ Enable = $false } -ErrorAction Stop | Out-Null
                    $disabledNow++
                } catch {
                    $accessErrors++
                    $stillEnabled++
                }
            } else {
                $stillEnabled++
            }
        }
    }
    if ($ApplyChanges -and (Get-Command Get-NetAdapter -ErrorAction SilentlyContinue) -and
        (Get-Command Disable-NetAdapterPowerManagement -ErrorAction SilentlyContinue)) {
        $physicalAdapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
        foreach ($adapter in $physicalAdapters) {
            try {
                Disable-NetAdapterPowerManagement -Name $adapter.Name -NoRestart -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
            } catch {
                # Virtual or vendor-locked drivers that reject advanced property writes remain non-fatal.
            }
        }
    }
    return [pscustomobject]@{
        TargetCapableDevices = $totalMatched
        DevicesAllowingPowerOff = $stillEnabled
        DisabledDuringApply = $disabledNow
        WriteErrors = $accessErrors
    }
}

function Get-HostHardwareCapacity {
    $memoryGiB = 0.0
    if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
        $cs = Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_ComputerSystem' -ErrorAction SilentlyContinue
        if ($null -ne $cs -and $null -ne $cs.TotalPhysicalMemory -and [double]$cs.TotalPhysicalMemory -gt 0) {
            $memoryGiB = [double]$cs.TotalPhysicalMemory / 1GB
        } else {
            $os = Get-CimInstance -Namespace 'root\cimv2' -ClassName 'Win32_OperatingSystem' -ErrorAction SilentlyContinue
            if ($null -ne $os -and $null -ne $os.TotalVisibleMemorySize -and [double]$os.TotalVisibleMemorySize -gt 0) {
                $memoryGiB = [double]$os.TotalVisibleMemorySize / 1MB
            }
        }
    }
    return [pscustomobject]@{
        TotalMemoryGiB = $memoryGiB
        LogicalProcessors = [int][Environment]::ProcessorCount
    }
}

function Get-EffectiveWindowsRuntime {
    $rtObj = if (Get-Command Get-OscarWindowsRuntime -ErrorAction SilentlyContinue) {
        try { Get-OscarWindowsRuntime } catch { $null }
    } else {
        $null
    }
    $activeRuntime = if (-not [string]::IsNullOrWhiteSpace($Runtime)) {
        $Runtime.Trim().ToLowerInvariant()
    } elseif ($null -ne $rtObj -and -not [string]::IsNullOrWhiteSpace([string]$rtObj.Runtime)) {
        ([string]$rtObj.Runtime).Trim().ToLowerInvariant()
    } else {
        'docker-desktop'
    }
    $distro = if ($null -ne $rtObj -and -not [string]::IsNullOrWhiteSpace([string]$rtObj.WslDistro)) {
        [string]$rtObj.WslDistro
    } else {
        'OSCAR-Linux'
    }
    $ownerSid = if ($null -ne $rtObj -and -not [string]::IsNullOrWhiteSpace([string]$rtObj.OwnerSid)) {
        [string]$rtObj.OwnerSid
    } else {
        ''
    }
    return [pscustomobject]@{
        Runtime   = $activeRuntime
        WslDistro = $distro
        OwnerSid  = $ownerSid
    }
}

function Get-RecommendedWslResourceLimits([double]$TotalHostMemoryGiB, [int]$LogicalProcessors) {
    $memoryGb = if ($TotalHostMemoryGiB -ge 20.0) {
        [Math]::Min(32, [Math]::Max(8, [int][Math]::Round($TotalHostMemoryGiB * 0.38)))
    } elseif ($TotalHostMemoryGiB -gt 0.0) {
        [Math]::Max(4, [int][Math]::Round($TotalHostMemoryGiB * 0.45))
    } else {
        8
    }
    $processors = if ($LogicalProcessors -ge 6) {
        $LogicalProcessors - [Math]::Max(2, [int][Math]::Floor($LogicalProcessors * 0.125))
    } elseif ($LogicalProcessors -ge 4) {
        $LogicalProcessors - 1
    } elseif ($LogicalProcessors -gt 0) {
        $LogicalProcessors
    } else {
        4
    }
    return [pscustomobject]@{
        MemoryGb = $memoryGb
        Processors = $processors
        SwapGb = 2
    }
}

function Get-WslConfigSectionValues([string]$Content) {
    $currentSection = ''
    $hasSection = $false
    $memoryVal = ''
    $processorsVal = ''
    $swapVal = ''
    $networkingModeVal = ''
    $vmIdleTimeoutVal = ''
    $sparseVhdVal = ''
    $autoMemoryReclaimVal = ''
    if (-not [string]::IsNullOrWhiteSpace($Content)) {
        foreach ($rawLine in ($Content -split '\r?\n')) {
            $line = $rawLine.Trim()
            if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#') -or $line.StartsWith(';')) {
                continue
            }
            if ($line -match '^\[([^\]]+)\]$') {
                $currentSection = $Matches[1].Trim().ToLowerInvariant()
                if ($currentSection -eq 'wsl2') { $hasSection = $true }
                continue
            }
            $eqIndex = $line.IndexOf('=')
            if ($eqIndex -gt 0) {
                $key = $line.Substring(0, $eqIndex).Trim().ToLowerInvariant()
                $val = ($line.Substring($eqIndex + 1) -replace '\s*[#;].*$', '').Trim()
                if ($currentSection -eq 'wsl2') {
                    switch ($key) {
                        'memory' { $memoryVal = $val }
                        'processors' { $processorsVal = $val }
                        'swap' { $swapVal = $val }
                        'networkingmode' { $networkingModeVal = $val }
                        'vmidletimeout' { $vmIdleTimeoutVal = $val }
                    }
                } elseif ($currentSection -eq 'experimental') {
                    switch ($key) {
                        'sparsevhd' { $sparseVhdVal = $val }
                        'automemoryreclaim' { $autoMemoryReclaimVal = $val }
                    }
                }
            }
        }
    }
    return [pscustomobject]@{
        HasWsl2Section = $hasSection
        Memory = $memoryVal
        Processors = $processorsVal
        Swap = $swapVal
        NetworkingMode = $networkingModeVal
        VmIdleTimeout = $vmIdleTimeoutVal
        SparseVhd = $sparseVhdVal
        AutoMemoryReclaim = $autoMemoryReclaimVal
    }
}

function Get-TargetUserProfileWslConfigPath {
    $profileDir = $env:USERPROFILE
    if ([string]::IsNullOrWhiteSpace($profileDir)) { return $null }
    $fullProfile = [IO.Path]::GetFullPath($profileDir)
    $sysRoot = $env:SystemRoot
    if (-not [string]::IsNullOrWhiteSpace($sysRoot)) {
        $fullSysRoot = [IO.Path]::GetFullPath($sysRoot).TrimEnd('\') + '\'
        if ($fullProfile.StartsWith($fullSysRoot, [StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }
    }
    return (Join-Path $fullProfile '.wslconfig')
}

function Ensure-BoundedWslConfig([bool]$ApplyChanges, [string]$ExplicitPath = '') {
    $targetPath = if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        [IO.Path]::GetFullPath($ExplicitPath)
    } else {
        Get-TargetUserProfileWslConfigPath
    }
    if ([string]::IsNullOrWhiteSpace($targetPath)) {
        return [pscustomobject]@{
            Applicable = $false
            Present = $false
            Bounded = $false
            WroteFile = $false
            Memory = ''
            Processors = ''
            NetworkingMode = ''
            SparseVhd = ''
            AutoMemoryReclaim = ''
            SparseVhdEnabled = $false
            Detail = 'interactive administrator USERPROFILE unavailable'
        }
    }
    Assert-NoReparseScriptPath $targetPath
    $exists = Test-Path -LiteralPath $targetPath -PathType Leaf
    $wroteFile = $false
    $existingContent = if ($exists) { [IO.File]::ReadAllText($targetPath) } else { '' }
    $existingParsed = if ($exists) { Get-WslConfigSectionValues $existingContent } else { $null }
    $shouldAttemptMerge = $ApplyChanges -and (-not $SkipWslConfig)
    if ($shouldAttemptMerge) {
        $parentDir = Split-Path -Parent $targetPath
        if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
        Assert-NoReparseScriptPath $targetPath
        $capacity = Get-HostHardwareCapacity
        $recommended = Get-RecommendedWslResourceLimits $capacity.TotalMemoryGiB $capacity.LogicalProcessors
        $rtInfo = Get-EffectiveWindowsRuntime

        $wsl2Desired = [ordered]@{}
        $alwaysWsl2Keys = New-Object 'System.Collections.Generic.List[string]'

        if ($WslMemoryGb -gt 0) {
            $wsl2Desired['memory'] = "${WslMemoryGb}GB"
            [void]$alwaysWsl2Keys.Add('memory')
        } elseif ($ForceWslConfig -or (-not $exists) -or [string]::IsNullOrWhiteSpace($existingParsed.Memory)) {
            $wsl2Desired['memory'] = "$($recommended.MemoryGb)GB"
            if ($ForceWslConfig) { [void]$alwaysWsl2Keys.Add('memory') }
        }

        if ($WslProcessors -gt 0) {
            $wsl2Desired['processors'] = "$WslProcessors"
            [void]$alwaysWsl2Keys.Add('processors')
        } elseif ($ForceWslConfig -or (-not $exists) -or [string]::IsNullOrWhiteSpace($existingParsed.Processors)) {
            $wsl2Desired['processors'] = "$($recommended.Processors)"
            if ($ForceWslConfig) { [void]$alwaysWsl2Keys.Add('processors') }
        }

        if ($ForceWslConfig -or (-not $exists) -or [string]::IsNullOrWhiteSpace($existingParsed.Swap)) {
            $wsl2Desired['swap'] = "$($recommended.SwapGb)GB"
            if ($ForceWslConfig) { [void]$alwaysWsl2Keys.Add('swap') }
        }

        if ($ForceWslConfig -or (-not $exists) -or [string]::IsNullOrWhiteSpace($existingParsed.VmIdleTimeout)) {
            $wsl2Desired['vmIdleTimeout'] = '-1'
            if ($ForceWslConfig) { [void]$alwaysWsl2Keys.Add('vmIdleTimeout') }
        }

        if (-not [string]::IsNullOrWhiteSpace($WslNetworkingMode)) {
            $wsl2Desired['networkingMode'] = $WslNetworkingMode.ToLowerInvariant()
            [void]$alwaysWsl2Keys.Add('networkingMode')
        } elseif ($rtInfo.Runtime -ceq 'wsl-native' -and ((-not $exists) -or [string]::IsNullOrWhiteSpace($existingParsed.NetworkingMode))) {
            $osBuild = 0
            try { $osBuild = [int][Environment]::OSVersion.Version.Build } catch {}
            if ($osBuild -ge 22621) {
                $wsl2Desired['networkingMode'] = 'mirrored'
            }
        }

        $expDesired = [ordered]@{
            autoMemoryReclaim = 'gradual'
        }
        $alwaysExpKeys = if ($ForceWslConfig) { @('autoMemoryReclaim') } else { @() }

        if (Get-Command Merge-WslConfigIniContent -ErrorAction SilentlyContinue) {
            $merged = Merge-WslConfigIniContent `
                -ExistingContent $existingContent `
                -Wsl2Values $wsl2Desired `
                -ExperimentalValues $expDesired `
                -AlwaysEnsureWsl2Keys $alwaysWsl2Keys.ToArray() `
                -AlwaysEnsureExperimentalKeys $alwaysExpKeys `
                -RemoveExperimentalKeys @('sparseVhd') `
                -ForceOverride ([bool]$ForceWslConfig)
            if ($merged.Changed) {
                if (Get-Command Write-OscarAtomicUtf8File -ErrorAction SilentlyContinue) {
                    Write-OscarAtomicUtf8File -DestinationPath $targetPath -Content $merged.Content
                } else {
                    [IO.File]::WriteAllText($targetPath, $merged.Content, $Utf8NoBom)
                }
                $exists = $true
                $wroteFile = $true
            }
        } else {
            # Inline fallback when configure-windows-host.ps1 is copied standalone without oscar-windows-runtime.ps1
            $wslLines = New-Object 'System.Collections.Generic.List[string]'
            [void]$wslLines.Add('[wsl2]')
            $effMem = if ($wsl2Desired.Contains('memory')) { $wsl2Desired['memory'] } else { $existingParsed.Memory }
            $effProc = if ($wsl2Desired.Contains('processors')) { $wsl2Desired['processors'] } else { $existingParsed.Processors }
            $effSwap = if ($wsl2Desired.Contains('swap')) { $wsl2Desired['swap'] } else { $existingParsed.Swap }
            $effIdle = if ($wsl2Desired.Contains('vmIdleTimeout')) { $wsl2Desired['vmIdleTimeout'] } elseif ($null -ne $existingParsed) { $existingParsed.VmIdleTimeout } else { '-1' }
            $effNet = if ($wsl2Desired.Contains('networkingMode')) { $wsl2Desired['networkingMode'] } elseif ($null -ne $existingParsed) { $existingParsed.NetworkingMode } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($effMem)) { [void]$wslLines.Add("memory=$effMem") }
            if (-not [string]::IsNullOrWhiteSpace($effProc)) { [void]$wslLines.Add("processors=$effProc") }
            if (-not [string]::IsNullOrWhiteSpace($effSwap)) { [void]$wslLines.Add("swap=$effSwap") }
            if (-not [string]::IsNullOrWhiteSpace($effIdle)) { [void]$wslLines.Add("vmIdleTimeout=$effIdle") }
            if (-not [string]::IsNullOrWhiteSpace($effNet)) { [void]$wslLines.Add("networkingMode=$effNet") }
            [void]$wslLines.Add('')
            [void]$wslLines.Add('[experimental]')
            $effReclaim = if ($null -ne $existingParsed -and -not [string]::IsNullOrWhiteSpace($existingParsed.AutoMemoryReclaim) -and -not $ForceWslConfig) { $existingParsed.AutoMemoryReclaim.ToLowerInvariant() } else { 'gradual' }
            [void]$wslLines.Add("autoMemoryReclaim=$effReclaim")
            $newBody = (($wslLines.ToArray() -join "`r`n") + "`r`n")
            if ($existingContent.Replace("`r`n", "`n") -cne $newBody.Replace("`r`n", "`n")) {
                [IO.File]::WriteAllText($targetPath, $newBody, $Utf8NoBom)
                $exists = $true
                $wroteFile = $true
            }
        }
    }
    if (-not $exists) {
        return [pscustomobject]@{
            Applicable = $true
            Present = $false
            Bounded = $false
            WroteFile = $false
            Memory = ''
            Processors = ''
            NetworkingMode = ''
            SparseVhd = ''
            AutoMemoryReclaim = ''
            SparseVhdEnabled = $false
            Detail = '.wslconfig is not present; vmmemWSL has no explicit host RAM/CPU reservation'
        }
    }
    $parsed = Get-WslConfigSectionValues ([IO.File]::ReadAllText($targetPath))
    $bounded = (-not [string]::IsNullOrWhiteSpace($parsed.Memory) -and -not [string]::IsNullOrWhiteSpace($parsed.Processors))
    $sparseEnabled = [String]::Equals($parsed.SparseVhd, 'true', [StringComparison]::OrdinalIgnoreCase)
    $netSuffix = if (-not [string]::IsNullOrWhiteSpace($parsed.NetworkingMode)) { ", networkingMode=$($parsed.NetworkingMode)" } else { '' }
    $expSuffix = $(if (-not [string]::IsNullOrWhiteSpace($parsed.SparseVhd)) { ", sparseVhd=$($parsed.SparseVhd)" } else { '' }) +
        $(if (-not [string]::IsNullOrWhiteSpace($parsed.AutoMemoryReclaim)) { ", autoMemoryReclaim=$($parsed.AutoMemoryReclaim)" } else { '' })
    $detail = if ($bounded) {
        "memory=$($parsed.Memory), processors=$($parsed.Processors)" + $(if (-not [string]::IsNullOrWhiteSpace($parsed.Swap)) { ", swap=$($parsed.Swap)" } else { '' }) + $netSuffix + $expSuffix
    } elseif (-not [string]::IsNullOrWhiteSpace($parsed.Memory)) {
        ".wslconfig sets memory=$($parsed.Memory) without processors= cap$netSuffix$expSuffix"
    } elseif (-not [string]::IsNullOrWhiteSpace($parsed.Processors)) {
        ".wslconfig sets processors=$($parsed.Processors) without memory= cap$netSuffix$expSuffix"
    } else {
        '.wslconfig has no [wsl2] memory= and processors= limits' + $netSuffix + $expSuffix
    }
    return [pscustomobject]@{
        Applicable = $true
        Present = $true
        Bounded = $bounded
        WroteFile = $wroteFile
        Memory = $parsed.Memory
        Processors = $parsed.Processors
        NetworkingMode = $parsed.NetworkingMode
        SparseVhd = $parsed.SparseVhd
        AutoMemoryReclaim = $parsed.AutoMemoryReclaim
        SparseVhdEnabled = $sparseEnabled
        Detail = $detail
    }
}

function Ensure-CrashAutoReboot([bool]$ApplyChanges, [string]$RegistryPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl') {
    if ($ApplyChanges) {
        if (-not (Test-Path -LiteralPath $RegistryPath)) {
            New-Item -Path $RegistryPath -Force | Out-Null
        }
        Set-ItemProperty -LiteralPath $RegistryPath -Name 'AutoReboot' -Value 1 -Type DWord
        $currentProps = Get-ItemProperty -LiteralPath $RegistryPath -ErrorAction SilentlyContinue
        $currentDump = if ($null -ne $currentProps -and $null -ne $currentProps.PSObject.Properties['CrashDumpEnabled']) {
            [int]$currentProps.CrashDumpEnabled
        } else {
            0
        }
        if ($currentDump -notin @(1, 2, 3, 7)) {
            Set-ItemProperty -LiteralPath $RegistryPath -Name 'CrashDumpEnabled' -Value 7 -Type DWord
        }
    }
    if (-not (Test-Path -LiteralPath $RegistryPath)) {
        return [pscustomobject]@{
            Compliant = $false
            AutoReboot = $null
            CrashDumpEnabled = $null
            Detail = 'CrashControl registry key missing'
        }
    }
    $props = Get-ItemProperty -LiteralPath $RegistryPath -ErrorAction SilentlyContinue
    $autoReboot = if ($null -ne $props -and $null -ne $props.PSObject.Properties['AutoReboot']) { [int]$props.AutoReboot } else { 0 }
    $crashDump = if ($null -ne $props -and $null -ne $props.PSObject.Properties['CrashDumpEnabled']) { [int]$props.CrashDumpEnabled } else { 0 }
    $compliant = ($autoReboot -eq 1 -and $crashDump -in @(1, 2, 3, 7))
    return [pscustomobject]@{
        Compliant = $compliant
        AutoReboot = $autoReboot
        CrashDumpEnabled = $crashDump
        Detail = "AutoReboot=$autoReboot, CrashDumpEnabled=$crashDump"
    }
}

$DockerBootStartTaskName = 'OSCAR-DockerDesktop-BootStart'
$DockerAutoStartTaskName = 'OSCAR-DockerDesktop-AutoStart'
$WslBootStartTaskName = 'OSCAR-WSL-BootStart'
$WslMaintenanceTaskName = 'OSCAR-WslMaintenance'

function Get-DockerPreloginScriptPath {
    return (Join-Path $env:ProgramData 'OSCAR\start-docker-prelogin.ps1')
}

function Get-DockerPreloginScriptContent {
    return (@'
$ErrorActionPreference = 'Continue'
$dockerCli = Join-Path $env:ProgramFiles 'Docker\Docker\resources\bin\docker.exe'
$backendExe = Join-Path $env:ProgramFiles 'Docker\Docker\resources\com.docker.backend.exe'
if (-not (Test-Path -LiteralPath $dockerCli -PathType Leaf)) { exit 0 }

& $dockerCli info *> $null
if ($LASTEXITCODE -eq 0) { exit 0 }

# Clean up any stale pre-4.4.2 offline VHDX compaction marker; never run automatic
# sparse-flag activation or VHDX compaction during unattended boot startup.
try {
    $stalePendingMarker = Join-Path (Join-Path $env:ProgramData 'OSCAR') 'compact-docker-vhdx.pending'
    if (Test-Path -LiteralPath $stalePendingMarker -PathType Leaf) {
        Remove-Item -LiteralPath $stalePendingMarker -Force -ErrorAction SilentlyContinue
    }
} catch {}

$svc = Get-Service -Name 'com.docker.service' -ErrorAction SilentlyContinue
if ($null -ne $svc -and $svc.Status -ne 'Running') {
    Start-Service -Name 'com.docker.service' -ErrorAction SilentlyContinue
}

& $dockerCli desktop start --detach *> $null

$deadline = [DateTime]::UtcNow.AddSeconds(60)
$startedBackendFallback = $false
while ([DateTime]::UtcNow -lt $deadline) {
    Start-Sleep -Seconds 3
    & $dockerCli info *> $null
    if ($LASTEXITCODE -eq 0) { exit 0 }
    if (-not $startedBackendFallback -and
        -not (Get-Process -Name 'com.docker.backend' -ErrorAction SilentlyContinue) -and
        (Test-Path -LiteralPath $backendExe -PathType Leaf)) {
        Start-Process -FilePath $backendExe -WindowStyle Hidden
        $startedBackendFallback = $true
    }
}

$finalDeadline = [DateTime]::UtcNow.AddSeconds(90)
while ([DateTime]::UtcNow -lt $finalDeadline) {
    Start-Sleep -Seconds 3
    & $dockerCli info *> $null
    if ($LASTEXITCODE -eq 0) { exit 0 }
}
exit 1
'@.Replace("`r`n", "`n") + "`n")
}

function Get-WslBootStartScriptPath {
    return (Join-Path $env:ProgramData 'OSCAR\start-oscar-wsl-boot.ps1')
}

function Get-WslBootStartScriptContent([string]$WslDistro = 'OSCAR-Linux') {
    $safeDistro = if ($WslDistro -cmatch '^[A-Za-z0-9._-]{1,64}$') { $WslDistro } else { 'OSCAR-Linux' }
    $body = @'
$ErrorActionPreference = 'Continue'
$distro = '__OSCAR_WSL_DISTRO__'
$wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
if (-not (Test-Path -LiteralPath $wslExe -PathType Leaf)) { exit 0 }

$progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { 'C:\ProgramData' }
$oscarDataDir = Join-Path $progData 'OSCAR'
$manifestPath = Join-Path $oscarDataDir 'runtime.json'
$pausePath = Join-Path $oscarDataDir 'wsl-keepalive.paused'

while ($true) {
    if (Test-Path -LiteralPath $pausePath -PathType Leaf) { exit 0 }
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $manifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
            if ($manifest -and $manifest.PSObject.Properties['runtime'] -and ([string]$manifest.runtime -cne 'wsl-native')) {
                exit 0
            }
            if ($manifest -and $manifest.PSObject.Properties['wslDistro'] -and (-not [string]::IsNullOrWhiteSpace([string]$manifest.wslDistro))) {
                $cand = ([string]$manifest.wslDistro).Trim()
                if ($cand -cmatch '^[A-Za-z0-9._-]{1,64}$') { $distro = $cand }
            }
        } catch {}
    }

    # Boot the headless OSCAR-Linux systemd distro and verify native dockerd is reachable.
    & $wslExe -d $distro -u root -- systemctl start docker *> $null
    $ready = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(120)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $pausePath -PathType Leaf) { exit 0 }
        & $wslExe -d $distro -u root -- docker info *> $null
        if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        Start-Sleep -Seconds 3
    }
    if (-not $ready) { exit 1 }

    # Hold a zero-CPU foreground session open inside the headless distro so WSL 2
    # (including WSL 2.7.x) never auto-terminates OSCAR-Linux or its Docker containers
    # after the last interactive or SSH wsl.exe invocation exits.
    & $wslExe -d $distro -u root -- sh -c 'exec sleep infinity # oscar-wsl-keepalive' *> $null
    if (Test-Path -LiteralPath $pausePath -PathType Leaf) { exit 0 }
    Start-Sleep -Seconds 5
}
'@.Replace('__OSCAR_WSL_DISTRO__', $safeDistro)
    return ($body.Replace("`r`n", "`n") + "`n")
}

function Ensure-WslBootStartTask([bool]$ApplyChanges, [string]$WslDistro = 'OSCAR-Linux') {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Registered = $false; Running = $false; AclCompliant = $true; Detail = 'ScheduledTasks module unavailable' }
    }
    $scriptPath = Get-WslBootStartScriptPath
    $parentDir = Split-Path -Parent $scriptPath
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isSystemIdentity = ($null -ne $identity.User -and $identity.User.Value -eq 'S-1-5-18')

    if ($ApplyChanges -and (Test-HostAdministrator)) {
        Set-ProtectedSystemAdminScript $scriptPath (Get-WslBootStartScriptContent $WslDistro)
        if (-not $isSystemIdentity) {
            $psExe = Join-Path $PSHOME 'powershell.exe'
            $action = New-ScheduledTaskAction -Execute $psExe -Argument ('-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"')
            $trigger = New-ScheduledTaskTrigger -AtStartup
            $trigger.Delay = 'PT10S'
            $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType S4U -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) `
                -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $WslBootStartTaskName -Action $action -Trigger $trigger `
                -Principal $principal -Settings $settings -Force | Out-Null
        }
    }

    $existing = Get-ScheduledTask -TaskName $WslBootStartTaskName -ErrorAction SilentlyContinue
    $registered = ($null -ne $existing -and [string]$existing.State -ne 'Disabled')
    $running = ($registered -and [string]$existing.State -eq 'Running')
    $dirAcl = Test-ProtectedSystemAdminAcl $parentDir $true
    $fileAcl = Test-ProtectedSystemAdminAcl $scriptPath $false
    $aclCompliant = ((-not $dirAcl.Present -or $dirAcl.Compliant) -and
        (-not $fileAcl.Present -or $fileAcl.Compliant) -and
        (-not $registered -or ($dirAcl.Present -and $fileAcl.Present)))
    $detail = if (-not $aclCompliant) {
        'WSL boot script or directory ACL invalid'
    } elseif ($registered) {
        "S4U WSL boot/keepalive task=$WslBootStartTaskName ($WslDistro, state=$($existing.State))"
    } elseif ($isSystemIdentity) {
        'S4U WSL boot task requires running -Mode apply as the installing administrator account'
    } else {
        "S4U WSL boot task $WslBootStartTaskName missing"
    }
    return [pscustomobject]@{
        Registered   = $registered
        Running      = $running
        AclCompliant = $aclCompliant
        Detail       = $detail
    }
}

function Get-WslMaintenanceScriptPath {
    return (Join-Path $env:ProgramData 'OSCAR\wsl-maintenance.ps1')
}

function Get-WslMaintenanceScriptContent {
    return (@'
$ErrorActionPreference = 'Continue'
$wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
if (-not (Test-Path -LiteralPath $wslExe -PathType Leaf)) { exit 0 }

function Invoke-WslBounded([string[]]$ArgList, [string]$StdinPayload = '', [int]$TimeoutMs = 30000) {
    $quoted = @($ArgList | ForEach-Object {
        $s = [string]$_
        if ($s -match '[\s"]') { '"' + ($s -replace '"', '\"') + '"' } else { $s }
    }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $wslExe
    $psi.Arguments = $quoted
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = (-not [string]::IsNullOrEmpty($StdinPayload))
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($psi.RedirectStandardInput) {
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            $bytes = $utf8.GetBytes($StdinPayload)
            $inTask = $proc.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
            $inCompleted = $false
            try { $inCompleted = $inTask.Wait($TimeoutMs) } catch { $inCompleted = $true }
            if (-not $inCompleted) {
                try {
                    $tk = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                    if (Test-Path -LiteralPath $tk -PathType Leaf) { & $tk /T /F /PID $proc.Id *> $null }
                } catch {}
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                try { $proc.StandardInput.Close() } catch {}
                try { [void]$inTask.Wait(1000) } catch {}
                return [pscustomobject]@{ ExitCode = 124; TimedOut = $true; StdOut = ''; StdErr = "wsl.exe timed out writing stdin after ${TimeoutMs}ms" }
            }
            try { $proc.StandardInput.BaseStream.Flush() } catch {}
            try { $proc.StandardInput.Close() } catch {}
        }
        $remainingMs = [Math]::Max(1, $TimeoutMs - [int][Math]::Min([long]$TimeoutMs, $sw.ElapsedMilliseconds))
        if (-not $proc.WaitForExit($remainingMs)) {
            try {
                $tk = Join-Path $env:SystemRoot 'System32\taskkill.exe'
                if (Test-Path -LiteralPath $tk -PathType Leaf) { & $tk /T /F /PID $proc.Id *> $null }
            } catch {}
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            return [pscustomobject]@{ ExitCode = 124; TimedOut = $true; StdOut = ''; StdErr = "wsl.exe timed out after ${TimeoutMs}ms" }
        }
        [void]$outTask.Wait(3000)
        [void]$errTask.Wait(3000)
        return [pscustomobject]@{
            ExitCode = [int]$proc.ExitCode
            TimedOut = $false
            StdOut   = if ($outTask.IsCompleted) { ([string]$outTask.Result).Replace([string][char]0, '').Replace([string][char]0xFEFF, '') } else { '' }
            StdErr   = if ($errTask.IsCompleted) { ([string]$errTask.Result).Replace([string][char]0, '').Replace([string][char]0xFEFF, '') } else { '' }
        }
    } catch {
        return [pscustomobject]@{ ExitCode = 1; TimedOut = $false; StdOut = ''; StdErr = $_.Exception.Message }
    } finally {
        $proc.Dispose()
    }
}

$progDataOscar = Join-Path $env:ProgramData 'OSCAR'
$manifestPath = Join-Path $progDataOscar 'runtime.json'
$runtimeMode = 'docker-desktop'
$targetDistro = 'docker-desktop'
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    try {
        $manifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
        if ($manifest -and $manifest.runtime -ceq 'wsl-native') {
            $runtimeMode = 'wsl-native'
            $targetDistro = if (-not [string]::IsNullOrWhiteSpace([string]$manifest.wslDistro)) { [string]$manifest.wslDistro } else { 'OSCAR-Linux' }
        }
    } catch {}
}

# NEVER cold-start a stopped WSL distro: only tune/reclaim when already running.
$listRes = Invoke-WslBounded -ArgList @('--list', '--running', '--quiet') -TimeoutMs 15000
if ($listRes.TimedOut) {
    [Console]::Error.WriteLine("OSCAR WSL maintenance timed out listing running WSL distros: $($listRes.StdErr)")
    exit 124
}
if ($listRes.ExitCode -ne 0) { exit 0 }
$runningNames = @($listRes.StdOut -split "`r?`n" | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
if ($runningNames -notcontains $targetDistro) { exit 0 }

# Tune kernel cache pressure, proactive compaction, and swappiness; delegate to
# /usr/local/sbin/oscar-wsl-mem-maintenance (flock-serialized) when present on wsl-native,
# or run the matching inline reclaim fallback on docker-desktop.
$tuneLines = @(
    'if [ -x /usr/local/sbin/oscar-wsl-mem-maintenance ]; then exec /usr/local/sbin/oscar-wsl-mem-maintenance; fi',
    'sysctl -w vm.vfs_cache_pressure=200 >/dev/null 2>&1 || true',
    'sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true',
    'sysctl -w vm.min_free_kbytes=131072 >/dev/null 2>&1 || true',
    'sysctl -w vm.watermark_scale_factor=200 >/dev/null 2>&1 || true',
    'sysctl -w vm.compaction_proactiveness=40 >/dev/null 2>&1 || true',
    'if command -v flock >/dev/null 2>&1 && [ -d /run ] && [ -w /run ]; then exec 9>/run/oscar-wsl-mem-maintenance.lock; flock -n 9 || exit 0; fi',
    'sreclaim_kb=$(awk ''/^SReclaimable:/ { print $2 + 0; exit }'' /proc/meminfo 2>/dev/null || echo 0)',
    'hi_order=$(awk ''$4 == "Normal" { n += $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print (has_n ? n : t) + 0 }'' /proc/buddyinfo 2>/dev/null || echo 32)',
    'if [ "${sreclaim_kb:-0}" -gt 2097152 ] || [ "${hi_order:-32}" -lt 32 ]; then [ -w /proc/sys/vm/drop_caches ] && echo 2 >/proc/sys/vm/drop_caches 2>/dev/null || true; [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true; hi_after=$(awk ''$4 == "Normal" { n += $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print int((has_n ? n : t) + 0) }'' /proc/buddyinfo 2>/dev/null || echo 32); if [ "${hi_after:-32}" -lt 32 ]; then clean_file_kb=$(awk ''/^Cached:/ { c = $2 } /^Buffers:/ { b = $2 } /^Shmem:/ { s = $2 } /^Dirty:/ { d = $2 } /^Writeback:/ { w = $2 } END { v = c + b - s - d - w; print int(v > 0 ? v : 0) }'' /proc/meminfo 2>/dev/null || echo 0); now_s=$(date +%s 2>/dev/null || echo 0); case "$now_s" in ''''|*[!0-9]*) now_s=0 ;; esac; if [ "${#now_s}" -gt 12 ]; then now_s=0; else now_s="${now_s#"${now_s%%[!0]*}"}"; [ -n "$now_s" ] || now_s=0; fi; last_drop=0; [ -f /run/oscar-wsl-pagecache-drop.ts ] && last_drop=$(tr -d ''\r\n'' </run/oscar-wsl-pagecache-drop.ts 2>/dev/null || echo 0); case "$last_drop" in ''''|*[!0-9]*) last_drop=0 ;; esac; if [ "${#last_drop}" -gt 12 ]; then last_drop=0; else last_drop="${last_drop#"${last_drop%%[!0]*}"}"; [ -n "$last_drop" ] || last_drop=0; fi; if [ "$last_drop" -gt "$now_s" ]; then last_drop=0; fi; if [ "${clean_file_kb:-0}" -ge 524288 ] && [ $((now_s - last_drop)) -ge 3600 ]; then [ -w /proc/sys/vm/drop_caches ] && echo 1 >/proc/sys/vm/drop_caches 2>/dev/null || true; [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true; ts_tmp="/run/oscar-wsl-pagecache-drop.ts.$$"; if printf ''%s\n'' "$now_s" >"$ts_tmp" 2>/dev/null; then mv -f "$ts_tmp" /run/oscar-wsl-pagecache-drop.ts 2>/dev/null || rm -f "$ts_tmp" 2>/dev/null || true; fi; fi; fi; fi'
)
$tuneCmd = ($tuneLines -join "`n") + "`n"
$runRes = Invoke-WslBounded -ArgList @('-d', $targetDistro, '-u', 'root', '--', 'sh', '-s') -StdinPayload $tuneCmd -TimeoutMs 135000
if ($runRes.TimedOut) {
    [Console]::Error.WriteLine("OSCAR WSL maintenance timed out against running distro '$targetDistro': $($runRes.StdErr)")
    exit 124
}
if ($runRes.ExitCode -ne 0) {
    [Console]::Error.WriteLine("OSCAR WSL maintenance failed against running distro '$targetDistro' (exit $($runRes.ExitCode)): $($runRes.StdErr)")
    exit $runRes.ExitCode
}
exit 0
'@.Replace("`r`n", "`n") + "`n")
}

function Ensure-WslGuestMemoryTimer([string]$WslDistro = 'OSCAR-Linux') {
    $wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
    if (-not (Test-Path -LiteralPath $wslExe -PathType Leaf)) { return $false }
    $runningNames = @()
    if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
        $listRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--list', '--running', '--quiet') -TimeoutMs 15000
        if ($listRes.TimedOut -or $listRes.ExitCode -ne 0) { return $false }
        $runningNames = @(([string]$listRes.StdOut) -split "`r?`n" | ForEach-Object { ([string]$_).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    } else {
        $prevList = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $runningRaw = @(& $wslExe --list --running --quiet 2>$null)
            $listRc = $LASTEXITCODE
        } finally { $ErrorActionPreference = $prevList }
        if ($listRc -ne 0) { return $false }
        $runningNames = @($runningRaw | ForEach-Object { ([string]$_).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    if ($runningNames -notcontains $WslDistro) { return $false }

    $guestScript = (@'
mkdir -p /etc/sysctl.d /usr/local/sbin /etc/systemd/system
cat >/etc/sysctl.d/99-oscar.conf <<'OSCAR_EOF'
vm.vfs_cache_pressure=200
vm.swappiness=10
vm.min_free_kbytes=131072
vm.watermark_scale_factor=200
vm.compaction_proactiveness=40
OSCAR_EOF
sysctl -p /etc/sysctl.d/99-oscar.conf >/dev/null 2>&1 || true

cat >/usr/local/sbin/oscar-wsl-mem-maintenance <<'OSCAR_EOF'
#!/bin/sh
set -u
sysctl -w vm.vfs_cache_pressure=200 >/dev/null 2>&1 || true
sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
sysctl -w vm.min_free_kbytes=131072 >/dev/null 2>&1 || true
sysctl -w vm.watermark_scale_factor=200 >/dev/null 2>&1 || true
sysctl -w vm.compaction_proactiveness=40 >/dev/null 2>&1 || true
if command -v flock >/dev/null 2>&1 && [ -d /run ] && [ -w /run ]; then
    exec 9>/run/oscar-wsl-mem-maintenance.lock
    flock -n 9 || exit 0
fi
min_hi_order="${OSCAR_WSL_MIN_HIGH_ORDER:-32}"
case "$min_hi_order" in ''|*[!0-9]*) min_hi_order=32 ;; esac
if [ "${#min_hi_order}" -gt 4 ]; then
    min_hi_order=32
else
    min_hi_order="${min_hi_order#"${min_hi_order%%[!0]*}"}"
    [ -n "$min_hi_order" ] || min_hi_order=32
fi
if [ "$min_hi_order" -lt 16 ] || [ "$min_hi_order" -gt 256 ]; then min_hi_order=32; fi
sreclaim_kb=$(awk '/^SReclaimable:/ { print int($2 + 0); exit }' /proc/meminfo 2>/dev/null || echo 0)
hi_order=$(awk '$4 == "Normal" { n += $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print int((has_n ? n : t) + 0) }' /proc/buddyinfo 2>/dev/null || echo "$min_hi_order")
if [ "${sreclaim_kb:-0}" -gt 2097152 ] || [ "${hi_order:-$min_hi_order}" -lt "$min_hi_order" ]; then
    [ -w /proc/sys/vm/drop_caches ] && echo 2 >/proc/sys/vm/drop_caches 2>/dev/null || true
    [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
    hi_after=$(awk '$4 == "Normal" { n += $12 + $13 + $14 + $15; has_n = 1 } { t += $12 + $13 + $14 + $15 } END { print int((has_n ? n : t) + 0) }' /proc/buddyinfo 2>/dev/null || echo "$min_hi_order")
    if [ "${hi_after:-$min_hi_order}" -lt "$min_hi_order" ]; then
        clean_file_kb=$(awk '/^Cached:/ { c = $2 } /^Buffers:/ { b = $2 } /^Shmem:/ { s = $2 } /^Dirty:/ { d = $2 } /^Writeback:/ { w = $2 } END { v = c + b - s - d - w; print int(v > 0 ? v : 0) }' /proc/meminfo 2>/dev/null || echo 0)
        now_s=$(date +%s 2>/dev/null || echo 0)
        case "$now_s" in ''|*[!0-9]*) now_s=0 ;; esac
        if [ "${#now_s}" -gt 12 ]; then
            now_s=0
        else
            now_s="${now_s#"${now_s%%[!0]*}"}"
            [ -n "$now_s" ] || now_s=0
        fi
        last_drop=0
        [ -f /run/oscar-wsl-pagecache-drop.ts ] && last_drop=$(tr -d '\r\n' </run/oscar-wsl-pagecache-drop.ts 2>/dev/null || echo 0)
        case "$last_drop" in ''|*[!0-9]*) last_drop=0 ;; esac
        if [ "${#last_drop}" -gt 12 ]; then
            last_drop=0
        else
            last_drop="${last_drop#"${last_drop%%[!0]*}"}"
            [ -n "$last_drop" ] || last_drop=0
        fi
        if [ "$last_drop" -gt "$now_s" ]; then last_drop=0; fi
        if [ "${clean_file_kb:-0}" -ge 524288 ] && [ $((now_s - last_drop)) -ge 3600 ]; then
            [ -w /proc/sys/vm/drop_caches ] && echo 1 >/proc/sys/vm/drop_caches 2>/dev/null || true
            [ -w /proc/sys/vm/compact_memory ] && echo 1 >/proc/sys/vm/compact_memory 2>/dev/null || true
            ts_tmp="/run/oscar-wsl-pagecache-drop.ts.$$"
            if printf '%s\n' "$now_s" >"$ts_tmp" 2>/dev/null; then
                mv -f "$ts_tmp" /run/oscar-wsl-pagecache-drop.ts 2>/dev/null || rm -f "$ts_tmp" 2>/dev/null || true
            fi
        fi
    fi
fi
exit 0
OSCAR_EOF
chmod 0755 /usr/local/sbin/oscar-wsl-mem-maintenance

cat >/etc/systemd/system/oscar-wsl-mem-maintenance.service <<'OSCAR_EOF'
[Unit]
Description=OSCAR WSL 2 slab reclaim and contiguous-memory compaction

[Service]
Type=oneshot
TimeoutStartSec=120
ExecStart=/usr/local/sbin/oscar-wsl-mem-maintenance
OSCAR_EOF

cat >/etc/systemd/system/oscar-wsl-mem-maintenance.timer <<'OSCAR_EOF'
[Unit]
Description=Run OSCAR WSL 2 slab reclaim and compaction every 5 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
OSCAR_EOF

systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable --now oscar-wsl-mem-maintenance.timer >/dev/null 2>&1 || true
'@).Replace("`r`n", "`n") + "`n"
    $prev = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'SilentlyContinue'
        if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
            $res = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $WslDistro, '-u', 'root', '--', 'sh', '-s') -StdinText $guestScript -TimeoutMs 30000
            return ((-not $res.TimedOut) -and ($res.ExitCode -eq 0))
        }
        $guestScript | & $wslExe -d $WslDistro -u root -- sh -s *> $null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Ensure-WslMaintenanceTask([bool]$ApplyChanges) {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Registered = $false; AclCompliant = $true; RunAsSystem = $false; ScriptCurrent = $true; Detail = 'ScheduledTasks module unavailable' }
    }
    $scriptPath = Get-WslMaintenanceScriptPath
    $parentDir = Split-Path -Parent $scriptPath
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isSystemIdentity = ($null -ne $identity.User -and $identity.User.Value -eq 'S-1-5-18')
    $taskUserId = ''
    $rtForTask = $null
    if (Get-Command Get-OscarWindowsRuntime -ErrorAction SilentlyContinue) {
        try { $rtForTask = Get-OscarWindowsRuntime } catch { $rtForTask = $null }
    }
    if ($null -ne $rtForTask -and $rtForTask.Runtime -ceq 'wsl-native') {
        $ownerSid = if ($null -ne $rtForTask.PSObject.Properties['OwnerSid']) { [string]$rtForTask.OwnerSid } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($ownerSid) -and $ownerSid -ne 'S-1-5-18') {
            try {
                $sidObj = New-Object Security.Principal.SecurityIdentifier($ownerSid)
                $taskUserId = $sidObj.Translate([Security.Principal.NTAccount]).Value
            } catch {}
        }
    }
    if ([string]::IsNullOrWhiteSpace($taskUserId) -and -not $isSystemIdentity) {
        $taskUserId = $identity.Name
    }

    if ($ApplyChanges -and (Test-HostAdministrator)) {
        Set-ProtectedSystemAdminScript $scriptPath (Get-WslMaintenanceScriptContent)
        if (-not [string]::IsNullOrWhiteSpace($taskUserId)) {
            $psExe = Join-Path $PSHOME 'powershell.exe'
            $action = New-ScheduledTaskAction -Execute $psExe -Argument ('-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"')
            $triggerRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(15) `
                -RepetitionInterval (New-TimeSpan -Hours 6)
            $principal = New-ScheduledTaskPrincipal -UserId $taskUserId -LogonType S4U -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $WslMaintenanceTaskName -Action $action -Trigger $triggerRepeat `
                -Principal $principal -Settings $settings -Force | Out-Null
        }
    }

    $existing = Get-ScheduledTask -TaskName $WslMaintenanceTaskName -ErrorAction SilentlyContinue
    $registered = ($null -ne $existing -and [string]$existing.State -ne 'Disabled')
    $runAsSystem = $false
    if ($registered -and $null -ne $existing.Principal) {
        $uid = [string]$existing.Principal.UserId
        if ($uid -match '^(NT AUTHORITY\\)?SYSTEM$' -or $uid -eq 'S-1-5-18') {
            $runAsSystem = $true
        }
    }
    $dirAcl = Test-ProtectedSystemAdminAcl $parentDir $true
    $fileAcl = Test-ProtectedSystemAdminAcl $scriptPath $false
    $aclCompliant = ((-not $dirAcl.Present -or $dirAcl.Compliant) -and
        (-not $fileAcl.Present -or $fileAcl.Compliant) -and
        (-not $registered -or ($dirAcl.Present -and $fileAcl.Present)))
    $scriptCurrent = $true
    if ($registered) {
        $scriptCurrent = $false
        if ($dirAcl.Present -and $dirAcl.Compliant -and $fileAcl.Present -and $fileAcl.Compliant) {
            try {
                $scriptInfo = Get-Item -LiteralPath $scriptPath -Force -ErrorAction Stop
                if ((($scriptInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) -and ($scriptInfo.Length -le 262144)) {
                    $scriptText = [System.IO.File]::ReadAllText($scriptPath)
                    $scriptCurrent = ($scriptText.Contains('Invoke-WslBounded') -and
                        $scriptText.Contains('vm.compaction_proactiveness=40') -and
                        $scriptText.Contains('-lt 32') -and
                        $scriptText.Contains('135000') -and
                        $scriptText.Contains('oscar-wsl-mem-maintenance'))
                }
            } catch {
                $scriptCurrent = $false
            }
        }
    }
    $detail = if (-not $aclCompliant) {
        'WSL maintenance script or directory ACL invalid'
    } elseif ($runAsSystem) {
        "task $WslMaintenanceTaskName runs as SYSTEM (must use owning admin SID S4U to avoid dual vmmemWSL VM)"
    } elseif ($registered -and -not $scriptCurrent) {
        "WSL maintenance script $scriptPath is stale (missing bounded vmbus compaction/fallback updates)"
    } elseif ($registered) {
        "S4U 6-hour maintenance task=$WslMaintenanceTaskName"
    } elseif ($isSystemIdentity) {
        'S4U maintenance task requires running -Mode apply as the installing administrator account'
    } else {
        "task $WslMaintenanceTaskName not registered"
    }
    return [pscustomobject]@{
        Registered    = $registered
        AclCompliant  = $aclCompliant
        RunAsSystem   = $runAsSystem
        ScriptCurrent = $scriptCurrent
        Detail        = $detail
    }
}

function Ensure-DockerDesktopBootStartTask([bool]$ApplyChanges) {
    $dockerExe = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
    $installed = Test-Path -LiteralPath $dockerExe -PathType Leaf
    if (-not $installed) {
        return [pscustomobject]@{
            Installed = $false
            Registered = $false
            AclCompliant = $true
            Detail = 'Docker Desktop executable not present'
        }
    }
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{
            Installed = $true
            Registered = $false
            AclCompliant = $true
            Detail = 'ScheduledTasks module unavailable'
        }
    }
    $scriptPath = Get-DockerPreloginScriptPath
    $parentDir = Split-Path -Parent $scriptPath
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isSystemIdentity = ($null -ne $identity.User -and $identity.User.Value -eq 'S-1-5-18')

    if ($ApplyChanges -and (Test-HostAdministrator)) {
        Set-ProtectedSystemAdminScript $scriptPath (Get-DockerPreloginScriptContent)
        if (-not $isSystemIdentity) {
            $psExe = Join-Path $PSHOME 'powershell.exe'
            $action = New-ScheduledTaskAction -Execute $psExe -Argument ('-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"')
            $trigger = New-ScheduledTaskTrigger -AtStartup
            $trigger.Delay = 'PT10S'
            $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType S4U -RunLevel Highest
            $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
            Register-ScheduledTask -TaskName $DockerBootStartTaskName -Action $action -Trigger $trigger `
                -Principal $principal -Settings $settings -Force | Out-Null
        }
    }

    $existing = Get-ScheduledTask -TaskName $DockerBootStartTaskName -ErrorAction SilentlyContinue
    $registered = ($null -ne $existing -and [string]$existing.State -ne 'Disabled')
    $dirAcl = Test-ProtectedSystemAdminAcl $parentDir $true
    $fileAcl = Test-ProtectedSystemAdminAcl $scriptPath $false
    $aclCompliant = ((-not $dirAcl.Present -or $dirAcl.Compliant) -and
        (-not $fileAcl.Present -or $fileAcl.Compliant) -and
        (-not $registered -or ($dirAcl.Present -and $fileAcl.Present)))
    $detail = if (-not $aclCompliant) {
        if ($dirAcl.Present -and -not $dirAcl.Compliant) {
            "pre-login script directory ACL invalid ($($dirAcl.Detail))"
        } elseif ($fileAcl.Present -and -not $fileAcl.Compliant) {
            "pre-login script ACL invalid ($($fileAcl.Detail))"
        } else {
            'pre-login script missing for registered boot task'
        }
    } elseif ($registered) {
        "S4U boot task=$DockerBootStartTaskName"
    } elseif ($isSystemIdentity) {
        'S4U boot task requires running -Mode apply as the installing administrator account'
    } else {
        'S4U boot task missing'
    }
    return [pscustomobject]@{
        Installed = $true
        Registered = $registered
        AclCompliant = $aclCompliant
        Detail = $detail
    }
}

function Ensure-DockerDesktopAutoStartTask([bool]$ApplyChanges) {
    $dockerExe = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
    $installed = Test-Path -LiteralPath $dockerExe -PathType Leaf
    if (-not $installed) {
        return [pscustomobject]@{ Installed = $false; Registered = $false; Detail = 'Docker Desktop executable not present' }
    }
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Installed = $true; Registered = $false; Detail = 'ScheduledTasks module unavailable' }
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isSystemIdentity = ($null -ne $identity.User -and $identity.User.Value -eq 'S-1-5-18')
    $existing = Get-ScheduledTask -TaskName $DockerAutoStartTaskName -ErrorAction SilentlyContinue
    if ($ApplyChanges -and (Test-HostAdministrator) -and -not $isSystemIdentity) {
        $currentUserName = $identity.Name
        $action = New-ScheduledTaskAction -Execute $dockerExe -Argument '-Autostart'
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUserName
        $principal = New-ScheduledTaskPrincipal -UserId $currentUserName -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $DockerAutoStartTaskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force | Out-Null
        $existing = Get-ScheduledTask -TaskName $DockerAutoStartTaskName -ErrorAction SilentlyContinue
    }
    $registered = ($null -ne $existing -and [string]$existing.State -ne 'Disabled')
    return [pscustomobject]@{
        Installed = $true
        Registered = $registered
        Detail = $(if ($registered) { "ARSO logon task=$DockerAutoStartTaskName" } else { 'ARSO logon task missing' })
    }
}

function Ensure-DockerDesktopAutoStart([bool]$ApplyChanges) {
    $appData = $env:APPDATA
    if ([string]::IsNullOrWhiteSpace($appData)) {
        return [pscustomobject]@{ Present = $false; AutoStart = $false; ResourceSaverOff = $false; Detail = 'APPDATA unavailable' }
    }
    $candidates = @(
        (Join-Path $appData 'Docker\settings-store.json'),
        (Join-Path $appData 'Docker\settings.json')
    )
    foreach ($settingsPath in $candidates) {
        if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) { continue }
        Assert-NoReparseScriptPath $settingsPath
        try {
            $raw = [IO.File]::ReadAllText($settingsPath)
            $jsonObj = $raw | ConvertFrom-Json
            $propName = if ($null -ne $jsonObj.PSObject.Properties['AutoStart']) {
                'AutoStart'
            } elseif ($null -ne $jsonObj.PSObject.Properties['autoStart']) {
                'autoStart'
            } else {
                'AutoStart'
            }
            $saverName = if ($null -ne $jsonObj.PSObject.Properties['UseResourceSaver']) {
                'UseResourceSaver'
            } elseif ($null -ne $jsonObj.PSObject.Properties['useResourceSaver']) {
                'useResourceSaver'
            } else {
                'UseResourceSaver'
            }
            $setJsonProp = {
                param($Obj, [string]$Name, $Val)
                if ($null -ne $Obj.PSObject.Properties[$Name]) {
                    $Obj.$Name = $Val
                } else {
                    $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Val
                }
            }
            $scoutName = if ($null -ne $jsonObj.PSObject.Properties['enableScout']) { 'enableScout' } else { 'EnableScout' }
            $openUiName = if ($null -ne $jsonObj.PSObject.Properties['openUIOnStartupDisabled']) { 'openUIOnStartupDisabled' } else { 'OpenUIOnStartupDisabled' }
            $analyticsName = if ($null -ne $jsonObj.PSObject.Properties['analyticsEnabled']) { 'analyticsEnabled' } else { 'AnalyticsEnabled' }

            $currentValue = $false
            if ($null -ne $jsonObj.PSObject.Properties[$propName]) {
                $currentValue = [bool]$jsonObj.$propName
            }
            $saverDisabled = $false
            if ($null -ne $jsonObj.PSObject.Properties[$saverName]) {
                $saverDisabled = (-not [bool]$jsonObj.$saverName)
            }
            $scoutDisabled = ($null -ne $jsonObj.PSObject.Properties[$scoutName] -and (-not [bool]$jsonObj.$scoutName))
            $openUiDisabled = ($null -ne $jsonObj.PSObject.Properties[$openUiName] -and [bool]$jsonObj.$openUiName)
            $analyticsDisabled = ($null -ne $jsonObj.PSObject.Properties[$analyticsName] -and (-not [bool]$jsonObj.$analyticsName))

            if ($ApplyChanges -and (-not $currentValue -or -not $saverDisabled -or -not $scoutDisabled -or -not $openUiDisabled -or -not $analyticsDisabled)) {
                & $setJsonProp $jsonObj $propName $true
                & $setJsonProp $jsonObj $saverName $false
                & $setJsonProp $jsonObj $scoutName $false
                & $setJsonProp $jsonObj $openUiName $true
                & $setJsonProp $jsonObj $analyticsName $false
                $serialized = $jsonObj | ConvertTo-Json -Depth 10
                [IO.File]::WriteAllText($settingsPath, "$serialized`n", $Utf8NoBom)
                $currentValue = $true
                $saverDisabled = $true
            }
            return [pscustomobject]@{
                Present = $true
                AutoStart = $currentValue
                ResourceSaverOff = $saverDisabled
                Detail = "$(Split-Path -Leaf $settingsPath): $propName=$currentValue, $saverName=$(-not $saverDisabled)"
            }
        } catch {
            return [pscustomobject]@{
                Present = $true
                AutoStart = $false
                ResourceSaverOff = $false
                Detail = "could not parse $(Split-Path -Leaf $settingsPath): $($_.Exception.Message)"
            }
        }
    }
    return [pscustomobject]@{ Present = $false; AutoStart = $false; ResourceSaverOff = $false; Detail = 'Docker Desktop user settings not yet initialized' }
}

function ConvertTo-UnsignedDword($RawValue, [uint32]$DefaultValue = [uint32]::MaxValue) {
    if ($null -eq $RawValue) { return $DefaultValue }
    try {
        if ($RawValue -is [uint32]) { return [uint32]$RawValue }
        if ($RawValue -is [int]) {
            return [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$RawValue), 0)
        }
        $n = [int64]$RawValue
        if ($n -lt 0) {
            return [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]($n -band 0xFFFFFFFFL)), 0)
        }
        if ($n -gt [int64][uint32]::MaxValue) { return [uint32]::MaxValue }
        return [uint32]$n
    } catch {
        return $DefaultValue
    }
}

function Ensure-W32TimeStepGuardrail([bool]$ApplyChanges, [string]$RegistryPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Config') {
    $maxAllowedSec = 3600
    $unlimitedDword = [uint32]::MaxValue
    if (-not (Test-Path -LiteralPath $RegistryPath)) {
        return [pscustomobject]@{ Compliant = $false; MaxPos = $null; MaxNeg = $null; Detail = 'W32Time Config registry key missing' }
    }
    $props = Get-ItemProperty -LiteralPath $RegistryPath -ErrorAction SilentlyContinue
    $pos = if ($null -ne $props -and $null -ne $props.PSObject.Properties['MaxPosPhaseCorrection']) { ConvertTo-UnsignedDword $props.MaxPosPhaseCorrection $unlimitedDword } else { $unlimitedDword }
    $neg = if ($null -ne $props -and $null -ne $props.PSObject.Properties['MaxNegPhaseCorrection']) { ConvertTo-UnsignedDword $props.MaxNegPhaseCorrection $unlimitedDword } else { $unlimitedDword }
    if ($ApplyChanges -and ($pos -eq $unlimitedDword -or $pos -gt $maxAllowedSec -or $neg -eq $unlimitedDword -or $neg -gt $maxAllowedSec)) {
        try {
            if ($pos -eq $unlimitedDword -or $pos -gt $maxAllowedSec) {
                Set-ItemProperty -LiteralPath $RegistryPath -Name 'MaxPosPhaseCorrection' -Value $maxAllowedSec -Type DWord
                $pos = [uint32]$maxAllowedSec
            }
            if ($neg -eq $unlimitedDword -or $neg -gt $maxAllowedSec) {
                Set-ItemProperty -LiteralPath $RegistryPath -Name 'MaxNegPhaseCorrection' -Value $maxAllowedSec -Type DWord
                $neg = [uint32]$maxAllowedSec
            }
        } catch {}
    }
    $compliant = ($pos -gt 0 -and $pos -le $maxAllowedSec -and $neg -gt 0 -and $neg -le $maxAllowedSec)
    return [pscustomobject]@{
        Compliant = $compliant
        MaxPos    = $pos
        MaxNeg    = $neg
        Detail    = "MaxPosPhaseCorrection=${pos}s, MaxNegPhaseCorrection=${neg}s"
    }
}

function Get-OscarHostExclusionPaths {
    $paths = New-Object 'System.Collections.Generic.List[string]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $addIfSafe = {
        param([string]$CandPath)
        if ([string]::IsNullOrWhiteSpace($CandPath)) { return }
        try {
            $full = [IO.Path]::GetFullPath($CandPath).TrimEnd('\')
            if ($full.Length -lt 4) { return }
            if (Test-Path -LiteralPath $full -PathType Container) {
                Assert-NoReparseScriptPath $full
                if ($seen.Add($full)) { [void]$paths.Add($full) }
            }
        } catch {}
    }

    if (-not [string]::IsNullOrWhiteSpace($StorageRoot)) {
        & $addIfSafe $StorageRoot
    } else {
        $envFile = Join-Path $HostPrepScriptRoot '.env'
        if (Test-Path -LiteralPath $envFile -PathType Leaf) {
            foreach ($line in [IO.File]::ReadAllLines($envFile)) {
                if ($line -cmatch '^OSCAR_ARCHIVE_DIR=(.+)$') {
                    $rawArch = $Matches[1].Trim()
                    $resolvedArch = if ([IO.Path]::IsPathRooted($rawArch)) { $rawArch } else { Join-Path $HostPrepScriptRoot $rawArch }
                    & $addIfSafe $resolvedArch
                    $archParent = Split-Path -Parent $resolvedArch
                    if (-not [string]::IsNullOrWhiteSpace($archParent) -and (Split-Path -Leaf $archParent) -ieq 'oscar-storage') {
                        & $addIfSafe $archParent
                    }
                    break
                }
            }
        }
        $defaultStorage = Join-Path (Split-Path -Parent $HostPrepScriptRoot) 'oscar-storage'
        & $addIfSafe $defaultStorage
    }

    $usbCfgPath = Join-Path $env:ProgramData 'OSCAR\usb-backup.json'
    if (Test-Path -LiteralPath $usbCfgPath -PathType Leaf) {
        try {
            $usbCfg = [IO.File]::ReadAllText($usbCfgPath) | ConvertFrom-Json
            if ($usbCfg -and $usbCfg.PSObject.Properties['targetPath'] -and -not [string]::IsNullOrWhiteSpace([string]$usbCfg.targetPath)) {
                & $addIfSafe (Join-Path ([string]$usbCfg.targetPath) 'OSCAR-Backup')
            }
        } catch {}
    }

    $rtInfo = Get-EffectiveWindowsRuntime
    if ($rtInfo.Runtime -ceq 'wsl-native') {
        & $addIfSafe (Join-Path $env:ProgramData 'OSCAR\wsl')
        if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            & $addIfSafe (Join-Path $env:LOCALAPPDATA $rtInfo.WslDistro)
        }
    } else {
        if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            & $addIfSafe (Join-Path $env:LOCALAPPDATA 'Docker\wsl\disk')
            & $addIfSafe (Join-Path $env:LOCALAPPDATA 'Docker\wsl\data')
        }
    }
    return @($paths.ToArray())
}

function Ensure-DefenderExclusions([bool]$ApplyChanges, [string[]]$TargetPaths) {
    if ($SkipDefenderExclusions) {
        return [pscustomobject]@{ Status = 'PASS'; Summary = 'Skipped by -SkipDefenderExclusions' }
    }
    if (-not (Get-Command Get-MpPreference -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Status = 'PASS'; Summary = 'Windows Defender PowerShell module not present on this host' }
    }
    if ($null -eq $TargetPaths -or $TargetPaths.Count -eq 0) {
        return [pscustomobject]@{ Status = 'PASS'; Summary = 'No local OSCAR storage or WSL VHDX directories present yet' }
    }
    try {
        $pref = Get-MpPreference -ErrorAction Stop
        $existing = @($pref.ExclusionPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.TrimEnd('\') })
        $missing = New-Object 'System.Collections.Generic.List[string]'
        foreach ($p in $TargetPaths) {
            $norm = $p.TrimEnd('\')
            $covered = $false
            foreach ($ex in $existing) {
                if ([String]::Equals($norm, $ex, [StringComparison]::OrdinalIgnoreCase) -or
                    $norm.StartsWith(($ex + '\'), [StringComparison]::OrdinalIgnoreCase)) {
                    $covered = $true
                    break
                }
            }
            if (-not $covered) { [void]$missing.Add($norm) }
        }
        if ($ApplyChanges -and $missing.Count -gt 0 -and (Get-Command Add-MpPreference -ErrorAction SilentlyContinue)) {
            try {
                Add-MpPreference -ExclusionPath $missing.ToArray() -ErrorAction Stop
                $missing.Clear()
            } catch {
                return [pscustomobject]@{ Status = 'WARN'; Summary = "Could not add Defender exclusions (possibly GPO-managed): $($_.Exception.Message)" }
            }
        }
        if ($missing.Count -eq 0) {
            return [pscustomobject]@{ Status = 'PASS'; Summary = "Narrow Defender exclusions cover $($TargetPaths.Count) OSCAR data/VHDX path(s)" }
        }
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Defender exclusions missing for: $($missing.ToArray() -join ', ') (run -Mode apply)" }
    } catch {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Could not inspect Windows Defender preferences: $($_.Exception.Message)" }
    }
}

function Ensure-SearchIndexerExclusions([bool]$ApplyChanges, [string[]]$TargetPaths) {
    $svc = Get-Service -Name 'WSearch' -ErrorAction SilentlyContinue
    if ($null -eq $svc -or $svc.StartType -eq 'Disabled' -or $svc.Status -ne 'Running') {
        return [pscustomobject]@{ Status = 'PASS'; Summary = 'Windows Search (WSearch) is not active; zero background indexing contention on OSCAR paths' }
    }
    if ($null -eq $TargetPaths -or $TargetPaths.Count -eq 0) {
        return [pscustomobject]@{ Status = 'PASS'; Summary = 'No local OSCAR storage or WSL VHDX directories present yet' }
    }
    if ($ApplyChanges) {
        try {
            $searchMgr = New-Object -ComObject 'Microsoft.Search.Interop.CSearchManagerClass' -ErrorAction Stop
            $catalog = $searchMgr.GetCatalog('SystemIndex')
            $scopeMgr = $catalog.GetCrawlScopeManager()
            foreach ($p in $TargetPaths) {
                $url = 'file:///' + $p.Replace('\', '/').TrimEnd('/') + '/'
                $scopeMgr.AddUserScopeRule($url, $false, $true, 0)
            }
            $scopeMgr.SaveAll()
            return [pscustomobject]@{ Status = 'PASS'; Summary = "Excluded $($TargetPaths.Count) OSCAR data/VHDX path(s) from Windows Search Indexer" }
        } catch {
            return [pscustomobject]@{ Status = 'WARN'; Summary = "WSearch is running; could not update CrawlScopeManager exclusions automatically ($($_.Exception.Message))" }
        }
    }
    return [pscustomobject]@{ Status = 'WARN'; Summary = "Windows Search (WSearch) is running; run -Mode apply to exclude OSCAR archive/VHDX paths from background indexing" }
}

function Test-WslVmOwnershipSingleSid {
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Status = 'PASS'; Summary = 'ScheduledTasks module unavailable' }
    }
    $rtInfo = Get-EffectiveWindowsRuntime
    $taskNames = if ($rtInfo.Runtime -ceq 'wsl-native') {
        @($WslBootStartTaskName, $WslMaintenanceTaskName)
    } else {
        @($DockerBootStartTaskName, $WslMaintenanceTaskName)
    }
    $principals = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $systemTasks = New-Object 'System.Collections.Generic.List[string]'
    foreach ($tn in $taskNames) {
        $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
        if ($null -eq $t -or [string]$t.State -eq 'Disabled') { continue }
        $uid = if ($null -ne $t.Principal) { [string]$t.Principal.UserId } else { '' }
        if ($uid -match '^(NT AUTHORITY\\)?SYSTEM$' -or $uid -eq 'S-1-5-18') {
            [void]$systemTasks.Add($tn)
        } elseif (-not [string]::IsNullOrWhiteSpace($uid)) {
            [void]$principals.Add($uid)
        }
    }
    if ($systemTasks.Count -gt 0) {
        return [pscustomobject]@{ Status = 'FAIL'; Summary = "WSL scheduled task(s) $($systemTasks.ToArray() -join ', ') run as SYSTEM, risking a competing SYSTEM vmmemWSL VM; re-run -Mode apply as the owning administrator" }
    }
    if ($principals.Count -gt 1) {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Multiple user principals own WSL scheduled tasks ($($principals -join ', ')); re-run -Mode apply under one administrator account" }
    }
    if ($principals.Count -eq 1) {
        $owner = @($principals)[0]
        return [pscustomobject]@{ Status = 'PASS'; Summary = "Single non-SYSTEM administrator principal owns WSL tasks ($owner)" }
    }
    return [pscustomobject]@{ Status = 'WARN'; Summary = 'No S4U WSL startup/maintenance tasks registered yet (run -Mode apply)' }
}

function Test-WslNativeOwnerAccount([object]$RuntimeInfo) {
    $ownerSid = if ($null -ne $RuntimeInfo -and -not [string]::IsNullOrWhiteSpace([string]$RuntimeInfo.OwnerSid)) {
        [string]$RuntimeInfo.OwnerSid
    } else {
        ''
    }
    if ([string]::IsNullOrWhiteSpace($ownerSid)) {
        return [pscustomobject]@{ Status = 'WARN'; Summary = 'runtime.json does not record an ownerSid; re-run oscar-migrate-wsl.ps1 under a dedicated local Administrator account' }
    }
    $resolvedName = ''
    try {
        $sidObj = New-Object System.Security.Principal.SecurityIdentifier($ownerSid)
        $resolvedName = $sidObj.Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Owning WSL SID '$ownerSid' could not be translated to a local account; verify the owning Administrator account has not been deleted" }
    }
    $isAdminMember = $null
    if (Get-Command Get-LocalGroupMember -ErrorAction SilentlyContinue) {
        try {
            $members = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop)
            $isAdminMember = $false
            foreach ($m in $members) {
                if (($null -ne $m.SID -and [string]$m.SID.Value -eq $ownerSid) -or
                    ([string]$m.Name -ieq $resolvedName)) {
                    $isAdminMember = $true
                    break
                }
            }
        } catch {
            $isAdminMember = $null
        }
    }
    if ($isAdminMember -eq $false) {
        return [pscustomobject]@{ Status = 'FAIL'; Summary = "Owning WSL account '$resolvedName' ($ownerSid) is no longer in local Administrators; S4U OSCAR tasks and headless runtime management will fail" }
    }
    if ($resolvedName -match '^(MicrosoftAccount|AzureAD)\\') {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "OSCAR-Linux is owned by cloud/interactive account '$resolvedName'; prefer a dedicated local Administrator service account separated from daily Standard operator logins" }
    }
    return [pscustomobject]@{ Status = 'PASS'; Summary = "OSCAR-Linux owned by Administrator '$resolvedName' ($ownerSid); keep daily workstation operators on a separate Standard account and keep BitLocker enabled" }
}

function Test-WslNativeGuestPatchPosture([object]$RuntimeInfo, [bool]$DockerEngineOk) {
    if (-not $DockerEngineOk) {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Guest patch posture skipped because $($RuntimeInfo.WslDistro) Docker Engine is not currently reachable" }
    }
    $distro = [string]$RuntimeInfo.WslDistro
    if ([string]::IsNullOrWhiteSpace($distro) -or ($distro -cnotmatch '^[A-Za-z0-9._-]{1,64}$')) {
        return [pscustomobject]@{ Status = 'WARN'; Summary = 'Invalid WSL distro name in runtime manifest' }
    }
    $wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
    if (-not (Test-Path -LiteralPath $wslExe -PathType Leaf)) { $wslExe = 'wsl.exe' }
    $probeSh = @'
ua=$(systemctl is-enabled apt-daily-upgrade.timer 2>/dev/null || true)
ua=$(printf '%s' "$ua" | tr -d '\r\n')
[ -n "$ua" ] || ua=unknown
rb=0
[ -f /var/run/reboot-required ] && rb=1
dv=$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null || true)
dv=$(printf '%s' "$dv" | tr -d '\r\n')
[ -n "$dv" ] || dv=unknown
printf 'ua=%s|rb=%s|dv=%s\n' "$ua" "$rb" "$dv"
'@ -replace "`r`n", "`n"
    $raw = ''
    if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
        $probeRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('-d', $distro, '-u', 'root', '--', 'sh', '-s') -StdinText ($probeSh + "`n") -TimeoutMs 15000
        if (-not $probeRes.TimedOut -and $probeRes.ExitCode -eq 0) {
            $raw = ([string]$probeRes.StdOut).Trim()
        }
    } else {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $raw = (($probeSh | & $wslExe -d $distro -u root -- sh -s 2>$null) -join "`n").Trim()
        } catch {
            $raw = ''
        } finally {
            $ErrorActionPreference = $prev
        }
    }
    if ($raw -notmatch 'ua=([^|]+)\|rb=([01])\|dv=([^\r\n]+)') {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Could not query unattended-upgrades and docker-ce state inside $distro" }
    }
    $uaState = $Matches[1].Trim()
    $rebootReq = ($Matches[2].Trim() -eq '1')
    $dockerVer = $Matches[3].Trim()
    if ($uaState -cne 'enabled') {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "apt-daily-upgrade.timer is '$uaState' inside $distro (docker-ce=$dockerVer); run .\oscar-migrate-wsl.ps1 -Mode patch to restore automatic security updates" }
    }
    if ($rebootReq) {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Guest security updates inside $distro require a planned distro restart (/var/run/reboot-required present; docker-ce=$dockerVer); run .\oscar-migrate-wsl.ps1 -Mode patch during a maintenance window" }
    }
    return [pscustomobject]@{ Status = 'PASS'; Summary = "unattended-upgrades enabled in $distro, no guest reboot pending, docker-ce=$dockerVer (held; run -Mode patch -IncludeDocker and wsl --update quarterly)" }
}

function Test-WslVhdxSparseFlag {
    $rtInfo = Get-EffectiveWindowsRuntime
    $vhdxInfo = $null
    if (Get-Command Get-OscarActiveVhdxInfo -ErrorAction SilentlyContinue) {
        $vhdxInfo = Get-OscarActiveVhdxInfo -Runtime $rtInfo.Runtime -WslDistro $rtInfo.WslDistro -OwnerSid $rtInfo.OwnerSid
    }
    if ($null -eq $vhdxInfo -or [string]::IsNullOrWhiteSpace($vhdxInfo.Path)) {
        return [pscustomobject]@{ Status = 'PASS'; Summary = 'Active WSL VHDX not yet created' }
    }
    $sizeGiB = [Math]::Round(([double]$vhdxInfo.SizeBytes / 1GB), 2)
    if ($vhdxInfo.Sparse -eq $true) {
        return [pscustomobject]@{ Status = 'WARN'; Summary = "Active WSL VHDX ($($vhdxInfo.Path), ${sizeGiB} GiB) has legacy NTFS sparse flag enabled (unsafe on WSL 2.5.6+/2.7.x; run .\oscar-migrate-wsl.ps1 -Mode compact -Confirm COMPACT during a maintenance window to clear it safely)" }
    }
    return [pscustomobject]@{ Status = 'PASS'; Summary = "Active WSL VHDX ($($vhdxInfo.Path), ${sizeGiB} GiB) uses safe non-sparse dynamic NTFS allocation" }
}

function Test-WslMirroredHyperVFirewall {
    param(
        [string]$NetworkingMode = '',
        [object]$VmSettingOverride = $null
    )
    if ([string]::IsNullOrWhiteSpace($NetworkingMode) -or (-not $NetworkingMode.Equals('mirrored', [StringComparison]::OrdinalIgnoreCase))) {
        $modeLabel = if ([string]::IsNullOrWhiteSpace($NetworkingMode)) { 'nat' } else { $NetworkingMode }
        return [pscustomobject]@{
            Status  = 'PASS'
            Summary = "WSL networkingMode is '$modeLabel'; mirrored Hyper-V Firewall inbound check not required"
        }
    }
    $wslVmCreatorId = '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'
    $vmSetting = $VmSettingOverride
    if ($null -eq $vmSetting) {
        if (-not (Get-Command Get-NetFirewallHyperVVMSetting -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{
                Status  = 'WARN'
                Summary = "WSL networkingMode=mirrored is enabled, but Get-NetFirewallHyperVVMSetting is unavailable on this host; verify Hyper-V Firewall DefaultInboundAction=Block for $wslVmCreatorId"
            }
        }
        try {
            $vmSetting = Get-NetFirewallHyperVVMSetting -PolicyStore ActiveStore -Name $wslVmCreatorId -ErrorAction SilentlyContinue
            if ($null -eq $vmSetting) {
                $vmSetting = Get-NetFirewallHyperVVMSetting -Name $wslVmCreatorId -ErrorAction SilentlyContinue
            }
        } catch {
            $vmSetting = $null
        }
    }
    if ($null -eq $vmSetting) {
        return [pscustomobject]@{
            Status  = 'WARN'
            Summary = "WSL networkingMode=mirrored is enabled, but Hyper-V Firewall VM setting $wslVmCreatorId could not be read; harden with: Set-NetFirewallHyperVVMSetting -Name '$wslVmCreatorId' -DefaultInboundAction Block"
        }
    }
    $inboundAction = ''
    if ($null -ne $vmSetting.PSObject.Properties['DefaultInboundAction']) {
        $inboundAction = ([string]$vmSetting.DefaultInboundAction).Trim()
    }
    if ($inboundAction.Equals('Block', [StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{
            Status  = 'PASS'
            Summary = "WSL networkingMode=mirrored Hyper-V Firewall ($wslVmCreatorId) enforces DefaultInboundAction=Block"
        }
    }
    $reportedAction = if ([string]::IsNullOrWhiteSpace($inboundAction)) { 'unknown' } else { $inboundAction }
    return [pscustomobject]@{
        Status  = 'WARN'
        Summary = "WSL networkingMode=mirrored Hyper-V Firewall ($wslVmCreatorId) has DefaultInboundAction='$reportedAction' (expected Block); harden with: Set-NetFirewallHyperVVMSetting -Name '$wslVmCreatorId' -DefaultInboundAction Block"
    }
}

function Get-ActivePhysicalServerIpRecords {
    $wiredRecords = New-Object System.Collections.ArrayList
    $otherRecords = New-Object System.Collections.ArrayList
    if (-not (Get-Command Get-NetAdapter -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-NetIPAddress -ErrorAction SilentlyContinue)) {
        return @()
    }
    $physicalUp = @(Get-NetAdapter -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface })
    foreach ($adapter in $physicalUp) {
        $ips = @(Get-NetIPAddress -InterfaceIndex $adapter.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' })
        foreach ($ip in $ips) {
            $record = [pscustomobject]@{
                InterfaceName = [string]$adapter.Name
                MediaType = [string]$adapter.MediaType
                IPAddress = [string]$ip.IPAddress
                PrefixLength = [int]$ip.PrefixLength
                PrefixOrigin = [string]$ip.PrefixOrigin
            }
            if ([string]$adapter.MediaType -eq '802.3') {
                [void]$wiredRecords.Add($record)
            } else {
                [void]$otherRecords.Add($record)
            }
        }
    }
    if ($wiredRecords.Count -gt 0) {
        return $wiredRecords.ToArray()
    }
    return $otherRecords.ToArray()
}

function Get-NetworkAddressStabilityStatus([bool]$AllowDhcp = $false) {
    $records = @(Get-ActivePhysicalServerIpRecords)
    if ($records.Count -eq 0) {
        return [pscustomobject]@{
            Status = 'WARN'
            Summary = 'No active physical IPv4 LAN interface detected'
        }
    }
    $formatted = @($records | ForEach-Object { "$($_.InterfaceName)=$($_.IPAddress)/$($_.PrefixLength) [$($_.PrefixOrigin)]" }) -join ', '
    $nonManual = @($records | Where-Object { $_.PrefixOrigin -ne 'Manual' })
    if ($nonManual.Count -eq 0) {
        return [pscustomobject]@{
            Status = 'PASS'
            Summary = "Primary LAN IPv4 is statically assigned ($formatted)"
        }
    }
    if ($AllowDhcp) {
        return [pscustomobject]@{
            Status = 'PASS'
            Summary = "Primary LAN IPv4 uses network-governed DHCP reservation (-AllowDhcpAddress: $formatted)"
        }
    }
    return [pscustomobject]@{
        Status = 'WARN'
        Summary = "Primary LAN IPv4 uses DHCP ($formatted); assign your network's static IPv4 or configure a router DHCP reservation before 'oscar.bat init' so lease changes do not invalidate TLS IP SANs (or pass -AllowDhcpAddress)"
    }
}

function Get-HostNetworkSummary {
    $items = New-Object System.Collections.ArrayList
    if (-not (Get-Command Get-NetAdapter -ErrorAction SilentlyContinue)) { return @() }
    $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    foreach ($adapter in $adapters) {
        $ips = @()
        if (Get-Command Get-NetIPAddress -ErrorAction SilentlyContinue) {
            $ips = @(Get-NetIPAddress -InterfaceIndex $adapter.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
                ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength) ($($_.PrefixOrigin))" })
        }
        [void]$items.Add([pscustomobject]@{
            Name = [string]$adapter.Name
            Description = [string]$adapter.InterfaceDescription
            Physical = [bool]$adapter.HardwareInterface
            LinkSpeed = [string]$adapter.LinkSpeed
            MacAddress = [string]$adapter.MacAddress
            IPv4 = ($ips -join ', ')
        })
    }
    return $items.ToArray()
}

function Invoke-WindowsHostApply([string[]]$ResolvedSshKeys) {
    Assert-HostAdministrator
    if ($MonitorTimeoutMinutesAc -gt 0 -and (Test-ModernStandbyPlatform)) {
        throw "Refusing -MonitorTimeoutMinutesAc $MonitorTimeoutMinutesAc on an S0 Low Power Idle (Modern Standby) system because Windows enters Modern Standby (Kernel-Power 506) when the display turns off. Leave -MonitorTimeoutMinutesAc at 0 (Never)."
    }
    $expectedVideoSecondsAc = $MonitorTimeoutMinutesAc * 60

    & powercfg.exe /change standby-timeout-ac 0 *> $null
    & powercfg.exe /change standby-timeout-dc 0 *> $null
    & powercfg.exe /change hibernate-timeout-ac 0 *> $null
    & powercfg.exe /change hibernate-timeout-dc 0 *> $null
    & powercfg.exe /change disk-timeout-ac 0 *> $null
    & powercfg.exe /change disk-timeout-dc 0 *> $null
    & powercfg.exe /change monitor-timeout-ac $MonitorTimeoutMinutesAc *> $null
    & powercfg.exe /change monitor-timeout-dc 0 *> $null

    [void](Set-PowerCfgSettingBoth $SubSleepGuid $SettingStandbyIdleGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubSleepGuid $SettingHibernateIdleGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubSleepGuid $SettingUnattendSleepGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubDiskGuid $SettingDiskIdleGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubVideoGuid $SettingVideoIdleGuid $expectedVideoSecondsAc 0)
    [void](Set-PowerCfgSettingBoth $SubButtonsGuid $SettingLidActionGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubUsbGuid $SettingUsbSelectiveSuspendGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubUsbGuid $SettingUsb3LinkPowerGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubPciExpressGuid $SettingPciExpressAspmGuid 0 0)
    [void](Set-PowerCfgSettingBoth $SubWirelessGuid $SettingWirelessPowerGuid 0 0)
    [void](Set-PowerCfgSettingAcOnly $SubProcessorGuid $SettingProcThrottleMinGuid 100)
    [void](Set-PowerCfgSettingAcOnly $SubProcessorGuid $SettingProcThrottleMaxGuid 100)
    [void](Set-PowerCfgSettingAcOnly $SubProcessorGuid $SettingProcPerfEppGuid 0)
    [void](Set-PowerCfgSettingAcOnly $SubProcessorGuid $SettingProcPerfEpp1Guid 0)
    $existingBoost = Get-PowerCfgSettingValues $SubProcessorGuid $SettingProcPerfBoostGuid
    if ($null -ne $existingBoost -and $existingBoost.AcValue -eq 0) {
        [void](Set-PowerCfgSettingAcOnly $SubProcessorGuid $SettingProcPerfBoostGuid 2)
    }
    & powercfg.exe /setactive SCHEME_CURRENT *> $null

    if (-not $KeepHibernate) {
        & powercfg.exe /hibernate off *> $null
    }

    [void](Invoke-DisableDevicePowerSaving $true)
    [void](Ensure-CrashAutoReboot $true)

    $sshdService = Get-Service -Name 'sshd' -ErrorAction SilentlyContinue
    if ($null -ne $sshdService) {
        Set-Service -Name 'sshd' -StartupType Automatic
        if ($sshdService.Status -ne 'Running') {
            Start-Service -Name 'sshd'
        }
    }
    $authKeysPath = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
    if ($ResolvedSshKeys.Count -gt 0 -or (Test-Path -LiteralPath $authKeysPath -PathType Leaf)) {
        Set-ProtectedAdministratorsAuthorizedKeys $authKeysPath $ResolvedSshKeys
    }

    $timeService = Get-Service -Name 'w32time' -ErrorAction SilentlyContinue
    if ($null -ne $timeService) {
        [void](Ensure-W32TimeStepGuardrail $true)
        Set-Service -Name 'w32time' -StartupType Automatic
        if ($timeService.Status -ne 'Running') {
            Start-Service -Name 'w32time'
        }
        $previousPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & w32tm.exe /resync /nowait *> $null
        } finally {
            $ErrorActionPreference = $previousPreference
        }
    }

    $wuAuKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    if (-not (Test-Path -LiteralPath $wuAuKey)) {
        New-Item -Path $wuAuKey -Force | Out-Null
    }
    Set-ItemProperty -LiteralPath $wuAuKey -Name 'NoAutoRebootWithLoggedOnUsers' -Value 1 -Type DWord
    Set-ItemProperty -LiteralPath $wuAuKey -Name 'AlwaysAutoRebootAtScheduledTime' -Value 0 -Type DWord
    Set-ItemProperty -LiteralPath $wuAuKey -Name 'AUOptions' -Value 3 -Type DWord

    $fsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
    if (Test-Path -LiteralPath $fsKey) {
        Set-ItemProperty -LiteralPath $fsKey -Name 'LongPathsEnabled' -Value 1 -Type DWord
    }

    if ($ConfigureLanHttpsFirewall) {
        if ((Get-Command Get-NetAdapter -ErrorAction SilentlyContinue) -and
            (Get-Command Get-NetConnectionProfile -ErrorAction SilentlyContinue) -and
            (Get-Command Set-NetConnectionProfile -ErrorAction SilentlyContinue)) {
            $wiredAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue |
                Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface -and $_.MediaType -eq '802.3' })
            foreach ($nic in $wiredAdapters) {
                $netProfile = Get-NetConnectionProfile -InterfaceIndex $nic.InterfaceIndex -ErrorAction SilentlyContinue
                if ($null -ne $netProfile -and $netProfile.NetworkCategory -eq 'Public') {
                    Set-NetConnectionProfile -InterfaceIndex $nic.InterfaceIndex -NetworkCategory Private -ErrorAction SilentlyContinue
                }
            }
        }
        if (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue) {
            $existingRule = Get-NetFirewallRule -Name 'OSCAR-HTTPS-Gateway-In' -ErrorAction SilentlyContinue
            if ($null -eq $existingRule) {
                New-NetFirewallRule -Name 'OSCAR-HTTPS-Gateway-In' `
                    -DisplayName 'OSCAR HTTPS Gateway (LAN)' `
                    -Description 'Allow inbound HTTPS/HTTP to OSCAR gateway from Private/Domain LAN and Tailscale subnets' `
                    -Direction Inbound -Action Allow -Protocol TCP -LocalPort 443, 80 `
                    -Profile Private, Domain -RemoteAddress LocalSubnet, '100.64.0.0/10' | Out-Null
            } else {
                Set-NetFirewallRule -Name 'OSCAR-HTTPS-Gateway-In' -Enabled True -Action Allow `
                    -Profile Private, Domain -RemoteAddress LocalSubnet, '100.64.0.0/10' | Out-Null
            }
        }
    }

    [void](Ensure-BoundedWslConfig $true)
    [void](Ensure-WslMaintenanceTask $true)
    $exclPaths = @(Get-OscarHostExclusionPaths)
    [void](Ensure-DefenderExclusions $true $exclPaths)
    [void](Ensure-SearchIndexerExclusions $true $exclPaths)

    $rtInfo = Get-EffectiveWindowsRuntime
    if ($rtInfo.Runtime -ceq 'wsl-native') {
        # Headless OSCAR-Linux runtime: NEVER re-enable Docker Desktop services, tasks, or settings-store AutoStart.
        $wslBootState = Ensure-WslBootStartTask $true $rtInfo.WslDistro
        if (Get-Command Remove-StaleVhdxPendingMarker -ErrorAction SilentlyContinue) {
            [void](Remove-StaleVhdxPendingMarker)
        }
        $keepalivePausePath = if (Get-Command Get-OscarWslKeepalivePausePath -ErrorAction SilentlyContinue) {
            Get-OscarWslKeepalivePausePath
        } else {
            Join-Path (Join-Path $env:ProgramData 'OSCAR') 'wsl-keepalive.paused'
        }
        $keepalivePaused = Test-Path -LiteralPath $keepalivePausePath -PathType Leaf
        if ($wslBootState.Registered -and (-not $keepalivePaused)) {
            if (Get-Command Start-OscarWslKeepalive -ErrorAction SilentlyContinue) {
                [void](Start-OscarWslKeepalive -TaskName $WslBootStartTaskName -ClearPause $false -ForceRestart $true)
            } elseif (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue) {
                try { Start-ScheduledTask -TaskName $WslBootStartTaskName -ErrorAction SilentlyContinue } catch {}
            }
            $deadline = [DateTime]::UtcNow.AddSeconds(90)
            $wslExeApply = Join-Path $env:SystemRoot 'System32\wsl.exe'
            if (-not (Test-Path -LiteralPath $wslExeApply -PathType Leaf)) { $wslExeApply = 'wsl.exe' }
            $hasDirectApply = [bool](Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue)
            while ([DateTime]::UtcNow -lt $deadline) {
                if ($hasDirectApply) {
                    $dkRes = Invoke-OscarProcessDirect -FileName $wslExeApply -Arguments @('-d', $rtInfo.WslDistro, '-u', 'root', '--', 'docker', 'info') -TimeoutMs 15000
                    if ((-not $dkRes.TimedOut) -and ($dkRes.ExitCode -eq 0)) { break }
                } else {
                    $prevLoopPref = $ErrorActionPreference
                    try {
                        $ErrorActionPreference = 'SilentlyContinue'
                        & $wslExeApply -d $rtInfo.WslDistro -u root -- docker info *> $null
                        if ($LASTEXITCODE -eq 0) { break }
                    } finally {
                        $ErrorActionPreference = $prevLoopPref
                    }
                }
                Start-Sleep -Seconds 3
            }
        }
        [void](Ensure-WslGuestMemoryTimer $rtInfo.WslDistro)
        if (Get-Command Install-OscarMaintenanceWorkerTask -ErrorAction SilentlyContinue) {
            try { [void](Install-OscarMaintenanceWorkerTask -ReleaseDir $HostPrepScriptRoot) } catch {}
        }
        if (Get-Command Install-OscarMaintenanceShortcut -ErrorAction SilentlyContinue) {
            try { [void](Install-OscarMaintenanceShortcut -ReleaseDir $HostPrepScriptRoot) } catch {}
        }
    } else {
        $dockerService = Get-Service -Name 'com.docker.service' -ErrorAction SilentlyContinue
        if ($null -ne $dockerService) {
            Set-Service -Name 'com.docker.service' -StartupType Automatic
            if ($dockerService.Status -ne 'Running') {
                Start-Service -Name 'com.docker.service' -ErrorAction SilentlyContinue
            }
        }
        [void](Ensure-DockerDesktopAutoStart $true)
        $bootTaskState = Ensure-DockerDesktopBootStartTask $true
        $taskState = Ensure-DockerDesktopAutoStartTask $true
        if (($bootTaskState.Registered -or $taskState.Registered) -and
            (Get-Command docker -ErrorAction SilentlyContinue) -and
            (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue)) {
            $engineUp = $false
            $prevPref = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'SilentlyContinue'
                & docker info *> $null
                $engineUp = ($LASTEXITCODE -eq 0)
            } finally {
                $ErrorActionPreference = $prevPref
            }
            if (-not $engineUp) {
                $startedAnyTask = $false
                if ($bootTaskState.Registered) {
                    try {
                        Start-ScheduledTask -TaskName $DockerBootStartTaskName -ErrorAction Stop
                        $startedAnyTask = $true
                    } catch {
                        $startedAnyTask = $false
                    }
                }
                if (-not $startedAnyTask -and $taskState.Registered) {
                    try {
                        Start-ScheduledTask -TaskName $DockerAutoStartTaskName -ErrorAction Stop
                        $startedAnyTask = $true
                    } catch {
                        $startedAnyTask = $false
                    }
                }
                if ($startedAnyTask) {
                    $deadline = [DateTime]::UtcNow.AddSeconds(90)
                    while ([DateTime]::UtcNow -lt $deadline) {
                        Start-Sleep -Seconds 3
                        $prevLoopPref = $ErrorActionPreference
                        try {
                            $ErrorActionPreference = 'SilentlyContinue'
                            & docker info *> $null
                            if ($LASTEXITCODE -eq 0) { break }
                        } finally {
                            $ErrorActionPreference = $prevLoopPref
                        }
                    }
                }
            }
        }
    }
}

function Get-WindowsHostReadinessReport {
    $checks = New-Object System.Collections.ArrayList
    $addCheck = {
        param([string]$Id, [string]$Status, [string]$Summary)
        [void]$checks.Add([pscustomobject]@{
            Id = $Id
            Status = $Status
            Summary = $Summary
        })
    }

    $standby = Get-PowerCfgSettingValues $SubSleepGuid $SettingStandbyIdleGuid
    if ($null -eq $standby) {
        & $addCheck 'sleep-timeout' 'PASS' 'Standby idle timeout not exposed on this S0/desktop firmware'
    } elseif ($standby.AcValue -eq 0 -and ($null -eq $standby.DcValue -or $standby.DcValue -eq 0)) {
        & $addCheck 'sleep-timeout' 'PASS' "AC=$($standby.AcValue)s, DC=$($standby.DcValue)s (Never)"
    } else {
        & $addCheck 'sleep-timeout' 'FAIL' "AC=$($standby.AcValue)s, DC=$($standby.DcValue)s (expected 0/0)"
    }

    $videoIdle = Get-PowerCfgSettingValues $SubVideoGuid $SettingVideoIdleGuid
    $modernStandby = Test-ModernStandbyPlatform
    if ($null -eq $videoIdle) {
        & $addCheck 'display-timeout' 'PASS' 'Display idle timeout not exposed on this platform'
    } elseif ($modernStandby) {
        if ($videoIdle.AcValue -eq 0 -and ($null -eq $videoIdle.DcValue -or $videoIdle.DcValue -eq 0)) {
            & $addCheck 'display-timeout' 'PASS' "AC=$($videoIdle.AcValue)s, DC=$($videoIdle.DcValue)s (Never; prevents S0 Modern Standby entry on idle display-off)"
        } else {
            & $addCheck 'display-timeout' 'FAIL' "AC=$($videoIdle.AcValue)s, DC=$($videoIdle.DcValue)s on S0 Modern Standby platform (display-off triggers Kernel-Power 506 Modern Standby; run -Mode apply)"
        }
    } else {
        & $addCheck 'display-timeout' 'PASS' "AC=$($videoIdle.AcValue)s, DC=$($videoIdle.DcValue)s (S0 Modern Standby not active)"
    }

    $unattend = Get-PowerCfgSettingValues $SubSleepGuid $SettingUnattendSleepGuid
    if ($null -eq $unattend) {
        & $addCheck 'unattended-sleep' 'PASS' 'Unattended sleep timeout not exposed on this platform'
    } elseif ($unattend.AcValue -eq 0 -and ($null -eq $unattend.DcValue -or $unattend.DcValue -eq 0)) {
        & $addCheck 'unattended-sleep' 'PASS' "AC=$($unattend.AcValue)s, DC=$($unattend.DcValue)s (Disabled)"
    } else {
        & $addCheck 'unattended-sleep' 'FAIL' "AC=$($unattend.AcValue)s, DC=$($unattend.DcValue)s (expected 0/0)"
    }

    $hibernateOn = Test-HibernateEnabled
    if ($KeepHibernate) {
        $hibIdle = Get-PowerCfgSettingValues $SubSleepGuid $SettingHibernateIdleGuid
        if ($null -eq $hibIdle -or ($hibIdle.AcValue -eq 0 -and ($null -eq $hibIdle.DcValue -or $hibIdle.DcValue -eq 0))) {
            & $addCheck 'hibernate' 'PASS' 'Hibernate retained by request; idle timeout is 0 (Never)'
        } else {
            & $addCheck 'hibernate' 'FAIL' "Hibernate idle timeout AC=$($hibIdle.AcValue)s, DC=$($hibIdle.DcValue)s (expected 0/0)"
        }
    } elseif (-not $hibernateOn) {
        & $addCheck 'hibernate' 'PASS' 'Hibernate and Fast Startup disabled (HibernateEnabled=0)'
    } else {
        & $addCheck 'hibernate' 'FAIL' 'Hibernate is enabled (run -Mode apply to disable hibernate and Fast Startup)'
    }

    $diskIdle = Get-PowerCfgSettingValues $SubDiskGuid $SettingDiskIdleGuid
    if ($null -eq $diskIdle) {
        & $addCheck 'disk-timeout' 'PASS' 'Disk idle timeout not exposed on this platform'
    } elseif ($diskIdle.AcValue -eq 0 -and ($null -eq $diskIdle.DcValue -or $diskIdle.DcValue -eq 0)) {
        & $addCheck 'disk-timeout' 'PASS' "AC=$($diskIdle.AcValue)s, DC=$($diskIdle.DcValue)s (Never spin down)"
    } else {
        & $addCheck 'disk-timeout' 'FAIL' "AC=$($diskIdle.AcValue)s, DC=$($diskIdle.DcValue)s (expected 0/0)"
    }

    $lidAction = Get-PowerCfgSettingValues $SubButtonsGuid $SettingLidActionGuid
    if ($null -eq $lidAction) {
        & $addCheck 'lid-close-action' 'PASS' 'No lid switch present on desktop/server chassis'
    } elseif ($lidAction.AcValue -eq 0 -and ($null -eq $lidAction.DcValue -or $lidAction.DcValue -eq 0)) {
        & $addCheck 'lid-close-action' 'PASS' 'Lid close action is Do Nothing (0) on AC and DC'
    } else {
        & $addCheck 'lid-close-action' 'WARN' "Lid close action AC=$($lidAction.AcValue), DC=$($lidAction.DcValue) (expected 0=Do Nothing)"
    }

    $usbSuspend = Get-PowerCfgSettingValues $SubUsbGuid $SettingUsbSelectiveSuspendGuid
    if ($null -eq $usbSuspend) {
        & $addCheck 'usb-selective-suspend' 'PASS' 'USB selective suspend setting not exposed by active power scheme'
    } elseif ($usbSuspend.AcValue -eq 0 -and ($null -eq $usbSuspend.DcValue -or $usbSuspend.DcValue -eq 0)) {
        & $addCheck 'usb-selective-suspend' 'PASS' 'USB selective suspend is Disabled (0) on AC and DC'
    } else {
        & $addCheck 'usb-selective-suspend' 'FAIL' "USB selective suspend AC=$($usbSuspend.AcValue), DC=$($usbSuspend.DcValue) (expected 0=Disabled)"
    }

    $usb3Lpm = Get-PowerCfgSettingValues $SubUsbGuid $SettingUsb3LinkPowerGuid
    if ($null -ne $usb3Lpm) {
        if ($usb3Lpm.AcValue -eq 0 -and ($null -eq $usb3Lpm.DcValue -or $usb3Lpm.DcValue -eq 0)) {
            & $addCheck 'usb3-link-power' 'PASS' 'USB 3 Link Power Management is Off (0) on AC and DC'
        } else {
            & $addCheck 'usb3-link-power' 'WARN' "USB 3 Link Power Management AC=$($usb3Lpm.AcValue), DC=$($usb3Lpm.DcValue) (expected 0=Off)"
        }
    }

    $pcieAspm = Get-PowerCfgSettingValues $SubPciExpressGuid $SettingPciExpressAspmGuid
    if ($null -eq $pcieAspm) {
        & $addCheck 'pcie-aspm' 'PASS' 'PCIe Link State Power Management not exposed on this platform'
    } elseif ($pcieAspm.AcValue -eq 0 -and ($null -eq $pcieAspm.DcValue -or $pcieAspm.DcValue -eq 0)) {
        & $addCheck 'pcie-aspm' 'PASS' 'PCIe Link State Power Management is Off (0) on AC and DC'
    } else {
        & $addCheck 'pcie-aspm' 'WARN' "PCIe ASPM AC=$($pcieAspm.AcValue), DC=$($pcieAspm.DcValue) (expected 0=Off)"
    }

    $procMax = Get-PowerCfgSettingValues $SubProcessorGuid $SettingProcThrottleMaxGuid
    $procEpp = Get-PowerCfgSettingValues $SubProcessorGuid $SettingProcPerfEppGuid
    $procBoost = Get-PowerCfgSettingValues $SubProcessorGuid $SettingProcPerfBoostGuid
    if ($null -eq $procMax -and $null -eq $procEpp) {
        & $addCheck 'ac-processor-performance' 'PASS' 'Processor P-state/EPP controls not exposed on this platform'
    } else {
        $maxOk = ($null -eq $procMax -or $procMax.AcValue -eq 100)
        $eppOk = ($null -eq $procEpp -or $procEpp.AcValue -eq 0)
        $boostOk = ($null -eq $procBoost -or $procBoost.AcValue -ne 0)
        $maxLabel = if ($null -ne $procMax) { "$($procMax.AcValue)%" } else { 'n/a' }
        $eppLabel = if ($null -ne $procEpp) { [string]$procEpp.AcValue } else { 'n/a' }
        $boostLabel = if ($null -ne $procBoost) { [string]$procBoost.AcValue } else { 'n/a' }
        if ($maxOk -and $eppOk -and $boostOk) {
            & $addCheck 'ac-processor-performance' 'PASS' "AC max=$maxLabel, EPP=$eppLabel, boost=$boostLabel (low-latency AC server scheduling)"
        } else {
            & $addCheck 'ac-processor-performance' 'WARN' "AC max=$maxLabel, EPP=$eppLabel, boost=$boostLabel (expected AC max=100%, EPP=0, boost!=0; run -Mode apply)"
        }
    }

    if (Test-HostAdministrator) {
        $pnpSummary = Invoke-DisableDevicePowerSaving $false
        if ($pnpSummary.DevicesAllowingPowerOff -eq 0) {
            & $addCheck 'pnp-device-power-save' 'PASS' "0/$($pnpSummary.TargetCapableDevices) USB/storage/network PnP devices allow power-off"
        } else {
            & $addCheck 'pnp-device-power-save' 'FAIL' "$($pnpSummary.DevicesAllowingPowerOff)/$($pnpSummary.TargetCapableDevices) USB/storage/network PnP devices still allow Windows power-off"
        }
    } else {
        & $addCheck 'pnp-device-power-save' 'WARN' 'Run from an Administrator session to inspect WMI MSPower_DeviceEnable flags'
    }

    $crashRecovery = Ensure-CrashAutoReboot $false
    if ($crashRecovery.Compliant) {
        & $addCheck 'crash-autoreboot' 'PASS' "Kernel crash recovery configured ($($crashRecovery.Detail))"
    } else {
        & $addCheck 'crash-autoreboot' 'WARN' "Kernel crash recovery not fully configured ($($crashRecovery.Detail); run -Mode apply)"
    }

    $sshdService = Get-Service -Name 'sshd' -ErrorAction SilentlyContinue
    if ($null -eq $sshdService) {
        & $addCheck 'openssh-server' 'WARN' 'Windows OpenSSH Server (sshd) is not installed'
    } elseif ($sshdService.Status -eq 'Running' -and $sshdService.StartType -eq 'Automatic') {
        $authKeysPath = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
        $aclCheck = Test-ProtectedAdministratorsAuthorizedKeysAcl $authKeysPath
        if ($aclCheck.Compliant) {
            & $addCheck 'openssh-server' 'PASS' "sshd Running (Automatic); administrators_authorized_keys: $($aclCheck.Detail)"
        } else {
            & $addCheck 'openssh-server' 'FAIL' "sshd Running, but administrators_authorized_keys ACL invalid: $($aclCheck.Detail)"
        }
    } else {
        & $addCheck 'openssh-server' 'FAIL' "sshd Status=$($sshdService.Status), StartType=$($sshdService.StartType) (expected Running/Automatic)"
    }

    $timeService = Get-Service -Name 'w32time' -ErrorAction SilentlyContinue
    $timeGuard = Ensure-W32TimeStepGuardrail $false
    if ($null -ne $timeService -and $timeService.Status -eq 'Running' -and $timeService.StartType -eq 'Automatic') {
        if ($timeGuard.Compliant) {
            & $addCheck 'time-sync' 'PASS' "Windows Time (w32time) is Running and Automatic ($($timeGuard.Detail))"
        } else {
            & $addCheck 'time-sync' 'WARN' "Windows Time (w32time) is Running, but large clock-step guardrail is unbounded ($($timeGuard.Detail); run -Mode apply)"
        }
    } elseif ($null -ne $timeService) {
        & $addCheck 'time-sync' 'WARN' "w32time Status=$($timeService.Status), StartType=$($timeService.StartType) (expected Running/Automatic)"
    } else {
        & $addCheck 'time-sync' 'WARN' 'Windows Time service (w32time) not found'
    }

    $wuAuKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    $wuProps = if (Test-Path -LiteralPath $wuAuKey) { Get-ItemProperty -LiteralPath $wuAuKey -ErrorAction SilentlyContinue } else { $null }
    if ($null -ne $wuProps -and
        $null -ne $wuProps.PSObject.Properties['NoAutoRebootWithLoggedOnUsers'] -and [int]$wuProps.NoAutoRebootWithLoggedOnUsers -eq 1 -and
        $null -ne $wuProps.PSObject.Properties['AlwaysAutoRebootAtScheduledTime'] -and [int]$wuProps.AlwaysAutoRebootAtScheduledTime -eq 0) {
        & $addCheck 'windows-update-reboot-guard' 'PASS' 'NoAutoRebootWithLoggedOnUsers=1, AlwaysAutoRebootAtScheduledTime=0 configured'
    } else {
        & $addCheck 'windows-update-reboot-guard' 'WARN' 'Windows Update auto-reboot suppression policy not fully applied (run -Mode apply)'
    }

    $fsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
    $fsProps = if (Test-Path -LiteralPath $fsKey) { Get-ItemProperty -LiteralPath $fsKey -ErrorAction SilentlyContinue } else { $null }
    if ($null -ne $fsProps -and $null -ne $fsProps.PSObject.Properties['LongPathsEnabled'] -and
        [int]$fsProps.LongPathsEnabled -eq 1) {
        & $addCheck 'win32-long-paths' 'PASS' 'Win32 LongPathsEnabled=1 configured'
    } else {
        & $addCheck 'win32-long-paths' 'WARN' 'LongPathsEnabled is not 1 (run -Mode apply so Windows tools handle >260-char paths)'
    }

    $netStability = Get-NetworkAddressStabilityStatus ([bool]$AllowDhcpAddress)
    & $addCheck 'network-address-stability' $netStability.Status $netStability.Summary

    $publicWiredNames = @()
    if ((Get-Command Get-NetAdapter -ErrorAction SilentlyContinue) -and
        (Get-Command Get-NetConnectionProfile -ErrorAction SilentlyContinue)) {
        $wiredUp = @(Get-NetAdapter -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -eq 'Up' -and $_.HardwareInterface -and $_.MediaType -eq '802.3' })
        foreach ($nic in $wiredUp) {
            $prof = Get-NetConnectionProfile -InterfaceIndex $nic.InterfaceIndex -ErrorAction SilentlyContinue
            if ($null -ne $prof -and $prof.NetworkCategory -eq 'Public') {
                $publicWiredNames += [string]$nic.Name
            }
        }
    }
    $httpsRuleOk = $false
    if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
        $oscarFw = Get-NetFirewallRule -Name 'OSCAR-HTTPS-Gateway-In' -ErrorAction SilentlyContinue
        if ($null -ne $oscarFw -and $oscarFw.Enabled -eq 'True' -and $oscarFw.Action -eq 'Allow') {
            $httpsRuleOk = $true
        }
    }
    if ($publicWiredNames.Count -gt 0) {
        & $addCheck 'lan-https-firewall' 'WARN' "Wired Ethernet ($($publicWiredNames -join ', ')) is on Public network profile; Windows Firewall blocks inbound Docker/HTTPS on Public (use -Mode apply -ConfigureLanHttpsFirewall on trusted LANs)"
    } elseif ($httpsRuleOk) {
        & $addCheck 'lan-https-firewall' 'PASS' 'Wired Ethernet uses Private/Domain profile and OSCAR-HTTPS-Gateway-In rule is enabled'
    } else {
        & $addCheck 'lan-https-firewall' 'WARN' 'Scoped OSCAR-HTTPS-Gateway-In firewall rule not yet configured (use -Mode apply -ConfigureLanHttpsFirewall if remote LAN browsers need HTTPS 443)'
    }

    $rtInfo = Get-EffectiveWindowsRuntime
    $previousPreference = $ErrorActionPreference
    $wslOk = $false
    $dockerEngineOk = $false
    $wslTimedOut = $false
    $wslTransportFailed = $false
    $wslExePath = Join-Path $env:SystemRoot 'System32\wsl.exe'
    $hasDirectProc = [bool](Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue)
    try {
        $ErrorActionPreference = 'SilentlyContinue'
        if (Test-Path -LiteralPath $wslExePath -PathType Leaf) {
            if ($hasDirectProc) {
                $stRes = Invoke-OscarProcessDirect -FileName $wslExePath -Arguments @('--status') -TimeoutMs 15000
                $wslOk = ((-not $stRes.TimedOut) -and ($stRes.ExitCode -eq 0))
            } else {
                & $wslExePath --status *> $null
                $wslOk = ($LASTEXITCODE -eq 0)
            }
        }
        if ($rtInfo.Runtime -ceq 'wsl-native') {
            if (Test-Path -LiteralPath $wslExePath -PathType Leaf) {
                if ($hasDirectProc) {
                    $dkRes = Invoke-OscarProcessDirect -FileName $wslExePath -Arguments @('-d', $rtInfo.WslDistro, '-u', 'root', '--', 'docker', 'info') -TimeoutMs 15000
                    $wslTimedOut = [bool]$dkRes.TimedOut
                    $wslTransportFailed = ((-not $dkRes.TimedOut) -and ($dkRes.ExitCode -eq -1))
                    $dockerEngineOk = ((-not $dkRes.TimedOut) -and ($dkRes.ExitCode -eq 0))
                } else {
                    & $wslExePath -d $rtInfo.WslDistro -u root -- docker info *> $null
                    $wslTransportFailed = ($LASTEXITCODE -eq -1)
                    $dockerEngineOk = ($LASTEXITCODE -eq 0)
                }
            }
        } elseif (Get-Command docker -ErrorAction SilentlyContinue) {
            if ($hasDirectProc) {
                $dkCmd = (Get-Command docker -ErrorAction SilentlyContinue).Source
                $dkRes = Invoke-OscarProcessDirect -FileName $dkCmd -Arguments @('info') -TimeoutMs 15000
                $dockerEngineOk = ((-not $dkRes.TimedOut) -and ($dkRes.ExitCode -eq 0))
            } else {
                & docker info *> $null
                $dockerEngineOk = ($LASTEXITCODE -eq 0)
            }
        }
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($wslOk) {
        & $addCheck 'wsl2' 'PASS' "WSL 2 is installed and ready (active runtime=$($rtInfo.Runtime))"
    } else {
        & $addCheck 'wsl2' 'WARN' 'WSL 2 is not yet initialized (oscar.bat init can install bundled prerequisites)'
    }

    $wslCfg = Ensure-BoundedWslConfig $false
    if (-not $wslCfg.Applicable) {
        & $addCheck 'wsl2-resource-cap' 'WARN' "WSL 2 resource cap check skipped ($($wslCfg.Detail))"
    } elseif ($wslCfg.Bounded) {
        & $addCheck 'wsl2-resource-cap' 'PASS' ".wslconfig caps WSL 2 VM ($($wslCfg.Detail))"
    } else {
        & $addCheck 'wsl2-resource-cap' 'WARN' "$($wslCfg.Detail) (run -Mode apply or pass -ForceWslConfig to bound vmmemWSL host RAM/CPU)"
    }
    if (-not $wslCfg.Applicable) {
        & $addCheck 'wsl2-sparse-vhd' 'WARN' "WSL 2 VHDX mode check skipped ($($wslCfg.Detail))"
    } elseif ($wslCfg.SparseVhdEnabled) {
        & $addCheck 'wsl2-sparse-vhd' 'WARN' ".wslconfig sets unsafe [experimental] sparseVhd=true (Microsoft disabled sparse VHDX in WSL 2.5.6+/2.7.x due to corruption; run -Mode apply to strip it)"
    } else {
        & $addCheck 'wsl2-sparse-vhd' 'PASS' ".wslconfig uses safe non-sparse dynamic WSL 2 VHDX mode (sparseVhd disabled)"
    }

    $vhdxSparse = Test-WslVhdxSparseFlag
    & $addCheck 'wsl2-vhdx-sparse-flag' $vhdxSparse.Status $vhdxSparse.Summary

    $hyperVFw = Test-WslMirroredHyperVFirewall -NetworkingMode $wslCfg.NetworkingMode
    & $addCheck 'wsl2-hyperv-firewall' $hyperVFw.Status $hyperVFw.Summary

    $vmOwnership = Test-WslVmOwnershipSingleSid
    & $addCheck 'wsl2-vm-ownership' $vmOwnership.Status $vmOwnership.Summary

    $wslMaint = Ensure-WslMaintenanceTask $false
    if (-not $wslMaint.AclCompliant -or $wslMaint.RunAsSystem) {
        & $addCheck 'wsl-maintenance-task' 'FAIL' "WSL maintenance task invalid ($($wslMaint.Detail))"
    } elseif ($wslMaint.Registered -and -not $wslMaint.ScriptCurrent) {
        & $addCheck 'wsl-maintenance-task' 'WARN' "Host-only WSL maintenance script is stale ($($wslMaint.Detail); run -Mode apply or .\oscar.bat upgrade)"
    } elseif ($wslMaint.Registered) {
        & $addCheck 'wsl-maintenance-task' 'PASS' "Host-only WSL slab-cache maintenance active ($($wslMaint.Detail))"
    } else {
        & $addCheck 'wsl-maintenance-task' 'WARN' "Host-only WSL maintenance task not registered ($($wslMaint.Detail); run -Mode apply)"
    }

    $exclPaths = @(Get-OscarHostExclusionPaths)
    $defCheck = Ensure-DefenderExclusions $false $exclPaths
    & $addCheck 'defender-exclusions' $defCheck.Status $defCheck.Summary
    $searchCheck = Ensure-SearchIndexerExclusions $false $exclPaths
    & $addCheck 'search-indexer-exclusions' $searchCheck.Status $searchCheck.Summary

    if ($rtInfo.Runtime -ceq 'wsl-native') {
        $wslBootTask = Ensure-WslBootStartTask $false $rtInfo.WslDistro
        $keepalivePausePath = if (Get-Command Get-OscarWslKeepalivePausePath -ErrorAction SilentlyContinue) {
            Get-OscarWslKeepalivePausePath
        } else {
            Join-Path (Join-Path $env:ProgramData 'OSCAR') 'wsl-keepalive.paused'
        }
        $keepalivePaused = Test-Path -LiteralPath $keepalivePausePath -PathType Leaf
        if (-not $wslBootTask.AclCompliant) {
            & $addCheck 'docker-runtime' 'FAIL' "Headless WSL boot script ACL invalid ($($wslBootTask.Detail))"
        } elseif ($dockerEngineOk -and $wslBootTask.Registered -and ($wslBootTask.Running -or $keepalivePaused)) {
            & $addCheck 'docker-runtime' 'PASS' "Headless WSL Docker Engine reachable inside $($rtInfo.WslDistro) ($($wslBootTask.Detail))"
        } elseif ($dockerEngineOk -and $wslBootTask.Registered) {
            & $addCheck 'docker-runtime' 'WARN' "Headless WSL Docker Engine reachable inside $($rtInfo.WslDistro), but keepalive task $WslBootStartTaskName is not Running ($($wslBootTask.Detail); run -Mode apply or .\oscar.bat start so WSL 2 does not idle-terminate the distro)"
        } elseif ($dockerEngineOk) {
            & $addCheck 'docker-runtime' 'WARN' "Headless WSL Docker Engine reachable inside $($rtInfo.WslDistro), but boot task not yet registered ($($wslBootTask.Detail))"
        } else {
            & $addCheck 'docker-runtime' 'WARN' "Headless WSL Docker Engine not currently reachable inside $($rtInfo.WslDistro) ($($wslBootTask.Detail))"
        }
        $ownerAcctCheck = Test-WslNativeOwnerAccount -RuntimeInfo $rtInfo
        & $addCheck 'wsl-native-owner-account' $ownerAcctCheck.Status $ownerAcctCheck.Summary
        $guestPatchCheck = Test-WslNativeGuestPatchPosture -RuntimeInfo $rtInfo -DockerEngineOk ([bool]$dockerEngineOk)
        & $addCheck 'wsl-native-guest-patching' $guestPatchCheck.Status $guestPatchCheck.Summary
        if ($dockerEngineOk -and (Test-Path -LiteralPath $wslExePath -PathType Leaf)) {
            $timerProbeCmd = (@'
en=$(systemctl is-enabled oscar-wsl-mem-maintenance.timer 2>/dev/null || true)
en=$(printf '%s' "$en" | tr -d '\r\n')
[ -n "$en" ] || en=disabled
ac=$(systemctl is-active oscar-wsl-mem-maintenance.timer 2>/dev/null || true)
ac=$(printf '%s' "$ac" | tr -d '\r\n')
[ -n "$ac" ] || ac=inactive
cp=$(cat /proc/sys/vm/compaction_proactiveness 2>/dev/null || true)
cp=$(printf '%s' "$cp" | tr -d '\r\n')
[ -n "$cp" ] || cp=0
iv=$(grep -m1 '^OnUnitActiveSec=' /etc/systemd/system/oscar-wsl-mem-maintenance.timer 2>/dev/null | cut -d= -f2 | tr -d '\r\n' || true)
[ -n "$iv" ] || iv=unknown
lk=$(grep -c 'flock' /usr/local/sbin/oscar-wsl-mem-maintenance 2>/dev/null || true)
lk=$(printf '%s' "$lk" | tr -d '\r\n')
[ -n "$lk" ] || lk=0
printf 'OSCAR_TIMER=%s|%s|%s|%s|%s\n' "$en" "$ac" "$cp" "$iv" "$lk"
'@).Replace("`r`n", "`n") + "`n"
            $timerOut = ''
            $timerOk = $false
            $timerTimedOut = $false
            $timerTransportFailed = $false
            if ($hasDirectProc) {
                $tp = Invoke-OscarProcessDirect -FileName $wslExePath -Arguments @('-d', $rtInfo.WslDistro, '-u', 'root', '--', 'sh', '-s') -StdinText $timerProbeCmd -TimeoutMs 15000
                $timerTimedOut = [bool]$tp.TimedOut
                $timerTransportFailed = ((-not $tp.TimedOut) -and ($tp.ExitCode -eq -1))
                $timerOk = ((-not $tp.TimedOut) -and ($tp.ExitCode -eq 0))
                $timerOut = [string]$tp.StdOut
            } else {
                $prevTp = $ErrorActionPreference
                try {
                    $ErrorActionPreference = 'SilentlyContinue'
                    $timerOut = (($timerProbeCmd | & $wslExePath -d $rtInfo.WslDistro -u root -- sh -s 2>$null) -join "`n")
                    $timerTransportFailed = ($LASTEXITCODE -eq -1)
                    $timerOk = ($LASTEXITCODE -eq 0)
                } finally { $ErrorActionPreference = $prevTp }
            }
            $timerEn = ''
            $timerAc = ''
            $timerCpVal = 0
            $timerCpParsed = $false
            $timerIv = ''
            $timerLkVal = 0
            $timerLkParsed = $false
            if ($timerOk -and ($timerOut -match '(?m)^OSCAR_TIMER=([^|\r\n]+)\|([^|\r\n]+)\|([^|\r\n]+)\|([^|\r\n]+)\|([^\r\n]+)\r?$')) {
                $timerEn = $Matches[1].Trim()
                $timerAc = $Matches[2].Trim()
                $timerCpParsed = [int]::TryParse($Matches[3].Trim(), [ref]$timerCpVal)
                $timerIv = $Matches[4].Trim()
                $timerLkParsed = [int]::TryParse($Matches[5].Trim(), [ref]$timerLkVal)
            }
            if ($timerTimedOut -or $timerTransportFailed) {
                & $addCheck 'wsl-guest-memory-timer' 'FAIL' "wsl.exe transport/timeout error probing oscar-wsl-mem-maintenance.timer inside $($rtInfo.WslDistro); WSL 2 vmbus channel may be wedged (run .\oscar-migrate-wsl.ps1 -Mode restart-guest)"
            } elseif ($timerOk -and $timerEn -eq 'enabled' -and $timerAc -eq 'active' -and $timerCpParsed -and ($timerCpVal -ge 40) -and $timerIv -eq '5min' -and $timerLkParsed -and ($timerLkVal -ge 1)) {
                & $addCheck 'wsl-guest-memory-timer' 'PASS' "oscar-wsl-mem-maintenance.timer enabled+active ($timerIv, flock-serialized) inside $($rtInfo.WslDistro) (vm.compaction_proactiveness=$timerCpVal)"
            } else {
                & $addCheck 'wsl-guest-memory-timer' 'WARN' "oscar-wsl-mem-maintenance.timer or proactive compaction outdated/inactive inside $($rtInfo.WslDistro) (state=$($timerOut.Trim()); run -Mode apply or .\oscar.bat upgrade)"
            }
        } elseif ($wslTimedOut -or $wslTransportFailed) {
            & $addCheck 'wsl-guest-memory-timer' 'FAIL' "wsl.exe transport/timeout error probing $($rtInfo.WslDistro); WSL 2 vmbus channel may be wedged (run .\oscar-migrate-wsl.ps1 -Mode restart-guest)"
        }
        $maintShortcutPath = if (Get-Command Get-OscarMaintenanceShortcutPath -ErrorAction SilentlyContinue) { Get-OscarMaintenanceShortcutPath } else { '' }
        $maintShortcutOk = (-not [string]::IsNullOrWhiteSpace($maintShortcutPath)) -and (Test-Path -LiteralPath $maintShortcutPath -PathType Leaf)
        $maintWorkerTask = if (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue) { Get-ScheduledTask -TaskName 'OSCAR-Maintenance-Worker' -ErrorAction SilentlyContinue } else { $null }
        if ($maintShortcutOk -and $null -ne $maintWorkerTask) {
            & $addCheck 'wsl-maintenance-utility' 'PASS' "All-Users Start Menu shortcut ($maintShortcutPath) and Multi-Admin S4U task OSCAR-Maintenance-Worker are installed"
        } else {
            & $addCheck 'wsl-maintenance-utility' 'WARN' "OSCAR Maintenance Utility shortcut (present=$maintShortcutOk) or S4U task OSCAR-Maintenance-Worker (present=$($null -ne $maintWorkerTask)) not yet installed (run -Mode apply)"
        }
    } else {
        $dockerAutoStart = Ensure-DockerDesktopAutoStart $false
        $dockerBootTask = Ensure-DockerDesktopBootStartTask $false
        $dockerTask = Ensure-DockerDesktopAutoStartTask $false
        $taskParts = @($dockerBootTask.Detail, $dockerTask.Detail)
        $autoSummary = if ($dockerAutoStart.Present) {
            "$($dockerAutoStart.Detail); $($taskParts -join '; ')"
        } else {
            ($taskParts -join '; ')
        }
        if ($dockerBootTask.Installed -and -not $dockerBootTask.AclCompliant) {
            & $addCheck 'docker-runtime' 'FAIL' "Pre-login Docker startup script ACL invalid ($autoSummary)"
        } elseif ($dockerEngineOk -and
            (-not $dockerTask.Installed -or ($dockerBootTask.Registered -and $dockerTask.Registered)) -and
            (-not $dockerAutoStart.Present -or $dockerAutoStart.ResourceSaverOff)) {
            & $addCheck 'docker-runtime' 'PASS' "Docker Engine reachable ($autoSummary)"
        } elseif ($dockerEngineOk) {
            & $addCheck 'docker-runtime' 'WARN' "Docker Engine reachable, but pre-login S4U boot task, ARSO logon task, or UseResourceSaver=False not yet applied ($autoSummary)"
        } else {
            & $addCheck 'docker-runtime' 'WARN' "Docker Engine not currently reachable ($autoSummary)"
        }
    }

    $tlsCertPath = if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_GATEWAY_TLS_CERT_FILE)) {
        $env:OSCAR_GATEWAY_TLS_CERT_FILE
    } else {
        Join-Path $PSScriptRoot 'tls\server.crt'
    }
    if (Test-Path -LiteralPath $tlsCertPath -PathType Leaf) {
        try {
            $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($tlsCertPath)
            $notAfterUtc = $cert.NotAfter.ToUniversalTime()
            $daysLeft = [int][Math]::Floor(($notAfterUtc - [DateTime]::UtcNow).TotalDays)
            $expiryLabel = $notAfterUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')
            if ($notAfterUtc -le [DateTime]::UtcNow) {
                & $addCheck 'gateway-tls-cert' 'FAIL' "Gateway TLS certificate ($tlsCertPath) EXPIRED on $expiryLabel! Run '.\oscar.bat refresh-tls' immediately."
            } elseif ($daysLeft -lt 14) {
                & $addCheck 'gateway-tls-cert' 'FAIL' "Gateway TLS certificate expires in $daysLeft day(s) ($expiryLabel). Run '.\oscar.bat refresh-tls' immediately."
            } elseif ($daysLeft -lt 60) {
                & $addCheck 'gateway-tls-cert' 'WARN' "Gateway TLS certificate expires in $daysLeft day(s) ($expiryLabel). Schedule renewal with '.\oscar.bat refresh-tls'."
            } else {
                & $addCheck 'gateway-tls-cert' 'PASS' "Gateway TLS certificate valid for $daysLeft day(s) (expires $expiryLabel)"
            }
        } catch {
            & $addCheck 'gateway-tls-cert' 'WARN' "Could not parse gateway TLS certificate ($tlsCertPath): $($_.Exception.Message)"
        }
    } else {
        & $addCheck 'gateway-tls-cert' 'PASS' "Gateway TLS certificate not initialized yet (generated during '.\oscar.bat init')"
    }

    if ($dockerEngineOk -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'compose.yaml')) -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot '.env'))) {
        $prevXid = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $pgCid = if ($rtInfo.Runtime -ceq 'wsl-native' -and (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue)) {
                $psCmd = Resolve-OscarDockerCommand -DockerArgs @('compose', '--project-name', 'oscar', '--project-directory', $PSScriptRoot, '--env-file', (Join-Path $PSScriptRoot '.env'), '--file', (Join-Path $PSScriptRoot 'compose.yaml'), 'ps', '--status', 'running', '--quiet', 'postgres')
                $psCmdSplatArgs = @($psCmd.Arguments)
                if ($hasDirectProc) {
                    $psRes = Invoke-OscarProcessDirect -FileName ([string]$psCmd.FilePath) -Arguments $psCmdSplatArgs -TimeoutMs 15000
                    if ((-not $psRes.TimedOut) -and ($psRes.ExitCode -eq 0)) { ([string]$psRes.StdOut).Trim() } else { '' }
                } else {
                    ([string](& $psCmd.FilePath @psCmdSplatArgs 2>$null)).Trim()
                }
            } else {
                ([string](& docker compose --project-name oscar --project-directory $PSScriptRoot --env-file (Join-Path $PSScriptRoot '.env') --file (Join-Path $PSScriptRoot 'compose.yaml') ps --status running --quiet postgres 2>$null)).Trim()
            }
            if (-not [string]::IsNullOrWhiteSpace($pgCid)) {
                $xidSql = "SELECT age(datfrozenxid)::text, pg_size_pretty(pg_database_size('gis')) FROM pg_database WHERE datname = 'gis';"
                $xidLine = if ($rtInfo.Runtime -ceq 'wsl-native') {
                    $xidWslScript = "IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true`nexport PGPASSWORD`npsql -U oscar_bootstrap -d gis -tA <<'EOSQL'`n$xidSql`nEOSQL`n"
                    if ($hasDirectProc) {
                        $xidRes = Invoke-OscarProcessDirect -FileName $wslExePath -Arguments @('-d', $rtInfo.WslDistro, '-u', 'root', '--', 'docker', 'exec', '-i', $pgCid, 'sh', '-s') -StdinText $xidWslScript -TimeoutMs 15000
                        if ((-not $xidRes.TimedOut) -and ($xidRes.ExitCode -eq 0)) { ([string]$xidRes.StdOut).Trim() } else { '' }
                    } else {
                        ([string]($xidWslScript | & $wslExePath -d $rtInfo.WslDistro -u root -- docker exec -i $pgCid sh -s 2>$null)).Trim()
                    }
                } else {
                    ([string]($xidSql | & docker exec -i $pgCid sh -c 'IFS= read -r PGPASSWORD < /run/secrets/postgres_bootstrap_password 2>/dev/null || true; export PGPASSWORD; exec psql -U oscar_bootstrap -d gis -tA' 2>$null)).Trim()
                }
                if ($xidLine -match '^([0-9]+)\|(.+)$') {
                    $xidAge = [long]$Matches[1]
                    $dbSizePretty = $Matches[2].Trim()
                    if ($xidAge -ge 1200000000L) {
                        & $addCheck 'postgres-xid-headroom' 'FAIL' "PostgreSQL age(datfrozenxid)=$xidAge (gis=$dbSizePretty) is approaching wraparound! Run manual VACUUM FREEZE immediately."
                    } elseif ($xidAge -ge 800000000L) {
                        & $addCheck 'postgres-xid-headroom' 'WARN' "PostgreSQL age(datfrozenxid)=$xidAge (gis=$dbSizePretty) is elevated; verify autovacuum is running."
                    } else {
                        & $addCheck 'postgres-xid-headroom' 'PASS' "PostgreSQL XID headroom healthy (age(datfrozenxid)=$xidAge, gis=$dbSizePretty)"
                    }
                }
            }
        } catch {} finally { $ErrorActionPreference = $prevXid }
    }

    $failCount = @($checks | Where-Object { $_.Status -eq 'FAIL' }).Count
    $warnCount = @($checks | Where-Object { $_.Status -eq 'WARN' }).Count
    $overall = if ($failCount -gt 0) { 'FAIL' } elseif ($warnCount -gt 0) { 'WARN' } else { 'PASS' }

    return [pscustomobject]@{
        Hostname = [Environment]::MachineName
        TimestampUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        Elevated = (Test-HostAdministrator)
        ActivePowerScheme = (Get-ActivePowerSchemeSummary)
        OverallStatus = $overall
        FailCount = $failCount
        WarnCount = $warnCount
        NetworkAdapters = @(Get-HostNetworkSummary)
        Checks = $checks.ToArray()
    }
}

try {
    if ($MyInvocation.InvocationName -ne '.') {
        Assert-NoReparseScriptPath $MyInvocation.MyCommand.Path
        if ($Mode -eq 'help') {
            Show-HostPrepHelp
            exit 0
        }
        if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
            throw 'configure-windows-host.ps1 supported execution requires Windows 11 x86-64.'
        }
        $resolvedSshKeys = @(Resolve-RequestedSshPublicKeys $AuthorizeSshPublicKey $AuthorizeSshPublicKeyFile)
        if ($Mode -eq 'apply') {
            Invoke-WindowsHostApply $resolvedSshKeys
        } elseif ($resolvedSshKeys.Count -gt 0) {
            throw 'Authorizing SSH public keys requires -Mode apply.'
        }
        $report = Get-WindowsHostReadinessReport
        if ($Json) {
            ($report | ConvertTo-Json -Depth 6) | Write-Output
        } else {
            Write-Host "`n== OSCAR Windows 11 Server Readiness ($($report.Hostname)) ==" -ForegroundColor Cyan
            Write-Host "Timestamp (UTC): $($report.TimestampUtc)"
            Write-Host "Administrator:   $($report.Elevated)"
            Write-Host "Power scheme:    $($report.ActivePowerScheme)"
            if ($report.NetworkAdapters.Count -gt 0) {
                Write-Host "`nActive network interfaces:" -ForegroundColor Cyan
                foreach ($nic in $report.NetworkAdapters) {
                    Write-Host ("  - {0} [{1}] {2} ({3})" -f $nic.Name, $nic.LinkSpeed, $nic.IPv4, $nic.Description)
                }
            }
            Write-Host "`nReadiness checks:" -ForegroundColor Cyan
            foreach ($item in $report.Checks) {
                $color = switch ($item.Status) {
                    'PASS' { 'Green' }
                    'WARN' { 'Yellow' }
                    default { 'Red' }
                }
                Write-Host ("  [{0}] {1}: {2}" -f $item.Status, $item.Id, $item.Summary) -ForegroundColor $color
            }
            Write-Host "`nOverall status: $($report.OverallStatus) (FAIL=$($report.FailCount), WARN=$($report.WarnCount))"
        }
        if ($report.FailCount -gt 0 -or ($Strict -and $report.WarnCount -gt 0)) {
            exit 1
        }
    }
} catch {
    Write-Error ("Line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, $_.Exception.Message)
    exit 1
}
