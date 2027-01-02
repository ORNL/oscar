[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Position = 0)]
    [string]$Subcommand = 'help',

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArgs = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$EngineScript = Join-Path $ScriptRoot 'oscar-usb-backup-engine.sh'
$TarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$ConfigPath = if ($env:OSCAR_USB_BACKUP_CONFIG) {
    $env:OSCAR_USB_BACKUP_CONFIG
} else {
    Join-Path $env:ProgramData 'OSCAR\usb-backup.json'
}
$TaskName = 'OSCAR-ContinualBackup'

$RuntimeHelperPath = Join-Path $ScriptRoot 'oscar-windows-runtime.ps1'
if (Test-Path -LiteralPath $RuntimeHelperPath -PathType Leaf) {
    . $RuntimeHelperPath
}

function Resolve-UsbDockerSpec([string[]]$DockerArgs) {
    if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) {
        return (Resolve-OscarDockerCommand -DockerArgs $DockerArgs)
    }
    return [pscustomobject]@{
        FilePath    = 'docker'
        Arguments   = $DockerArgs
        IsWslNative = $false
        Runtime     = $null
    }
}

function Invoke-UsbDocker([string[]]$DockerArgs) {
    $spec = Resolve-UsbDockerSpec $DockerArgs
    $prevUsbPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($spec.IsWslNative) {
            $specSplatArgs = @($spec.Arguments)
            & $spec.FilePath @specSplatArgs
        } else {
            & docker @DockerArgs
        }
    } finally {
        $ErrorActionPreference = $prevUsbPref
    }
}

function Write-UsbAtomicUtf8([string]$Path, [string]$Content) {
    if (Get-Command Write-OscarAtomicUtf8File -ErrorAction SilentlyContinue) {
        Write-OscarAtomicUtf8File -DestinationPath $Path -Content $Content
        return
    }
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $tmp = Join-Path $dir (".$(Split-Path -Leaf $Path).tmp.$([Guid]::NewGuid().ToString('N').Substring(0,8))")
    [System.IO.File]::WriteAllText($tmp, $Content, $Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-UsbHostIpcControlDir {
    if (Get-Command Test-OscarHostIpcDirectory -ErrorAction SilentlyContinue) {
        $validated = Test-OscarHostIpcDirectory -DeploymentRoot $ScriptRoot -ControlName 'usb-backup-control'
        if ([string]::IsNullOrWhiteSpace($validated)) { return '' }
        return $validated
    }
    $ipcDir = Join-Path $ScriptRoot 'host-ipc\usb-backup-control'
    if (-not (Test-Path -LiteralPath $ipcDir -PathType Container)) { return '' }
    $item = Get-Item -LiteralPath $ipcDir -Force -ErrorAction SilentlyContinue
    if ($null -eq $item -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        Fail "Host IPC control directory is unsafe (reparse point): $ipcDir"
    }
    return $ipcDir
}

function Fail([string]$Message) {
    [Console]::Error.WriteLine("ERROR: $Message")
    exit 1
}

function Get-RequiredOptionValue([string[]]$Tokens, [int]$Index) {
    $flag = $Tokens[$Index]
    if ($null -eq $Tokens -or ($Index + 1) -ge $Tokens.Count -or [string]::IsNullOrWhiteSpace($Tokens[$Index + 1])) {
        Fail "Missing value for $flag"
    }
    return $Tokens[$Index + 1]
}

function Get-RequiredIntOptionValue([string[]]$Tokens, [int]$Index) {
    $raw = Get-RequiredOptionValue $Tokens $Index
    $parsed = 0
    if (-not [int]::TryParse($raw, [ref]$parsed)) {
        Fail "Invalid integer value for $($Tokens[$Index]): $raw"
    }
    return $parsed
}

function Write-Heading([string]$Text) {
    Write-Host "`n==> $Text" -ForegroundColor Cyan
}

function Assert-Administrator {
    if ($env:OSCAR_USB_BACKUP_ALLOW_NONADMIN -eq '1') { return }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Fail 'Run this command from an Administrator Windows PowerShell 5.1 window (or via .\oscar.bat).'
    }
}

function Format-TarDirectoryArg([string]$Directory) {
    if ([string]::IsNullOrWhiteSpace($Directory)) {
        Fail 'tar.exe -C directory argument must not be empty.'
    }
    if ($Directory -match '[\x00-\x1F]') {
        Fail 'tar.exe -C directory argument must not contain control characters.'
    }
    $trimmed = $Directory.TrimEnd('\')
    if ([string]::IsNullOrEmpty($trimmed)) {
        Fail "Invalid tar.exe -C directory path: $Directory"
    }
    # Appending '\.' ensures drive roots (R:\ -> R:\.) and trailing-backslash paths
    # never terminate with a backslash that Microsoft CRT CommandLineToArgvW would
    # interpret as escaping a closing quote.
    return ($trimmed + '\.')
}

function Assert-SafeOperatorPath([string]$PathValue, [string]$OptionName) {
    if ([string]::IsNullOrWhiteSpace($PathValue)) {
        Fail "$OptionName must not be empty."
    }
    if ($PathValue -match '[\x00-\x1F]') {
        Fail "$OptionName must not contain control characters."
    }
    $full = [System.IO.Path]::GetFullPath($PathValue)
    $rootPart = [System.IO.Path]::GetPathRoot($full)
    $current = $rootPart
    foreach ($part in @($full.Substring($rootPart.Length) -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $part
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if (-not $item) { break }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "$OptionName must not traverse or target a reparse point / symbolic link: $current"
        }
    }
    return $full
}

function Initialize-BinaryPipeHelper {
    if ('OscarUsbBinaryPipe' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public static class OscarUsbBinaryPipe {
    public sealed class ProcessResult {
        public int ExitCode { get; set; }
        public string StdOut { get; set; }
        public string StdErr { get; set; }
    }

    private const uint HANDLE_FLAG_INHERIT = 0x00000001;
    private const uint STARTF_USESTDHANDLES = 0x00000100;
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const uint INFINITE = 0xFFFFFFFF;
    private const uint DUPLICATE_SAME_ACCESS = 0x00000002;
    private const uint STILL_ACTIVE = 259;
    private const int STD_INPUT_HANDLE = -10;
    private const int STD_OUTPUT_HANDLE = -11;
    private const int STD_ERROR_HANDLE = -12;

    private static readonly object SpawnLock = new object();

    [StructLayout(LayoutKind.Sequential)]
    private struct SECURITY_ATTRIBUTES {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        [MarshalAs(UnmanagedType.Bool)]
        public bool bInheritHandle;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public uint dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION {
        public IntPtr hProcess;
        public IntPtr hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreatePipe(
        out SafeFileHandle hReadPipe,
        out SafeFileHandle hWritePipe,
        ref SECURITY_ATTRIBUTES lpPipeAttributes,
        uint nSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetHandleInformation(
        SafeFileHandle hObject,
        uint dwMask,
        uint dwFlags);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DuplicateHandle(
        IntPtr hSourceProcessHandle,
        IntPtr hSourceHandle,
        IntPtr hTargetProcessHandle,
        out SafeFileHandle lpTargetHandle,
        uint dwDesiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle,
        uint dwOptions);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateProcessW(
        string lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool TerminateProcess(IntPtr hProcess, uint uExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr hObject);

    public static string QuoteArg(string value) {
        if (string.IsNullOrEmpty(value)) return "\"\"";
        bool needsQuote = false;
        for (int i = 0; i < value.Length; i++) {
            char c = value[i];
            if (char.IsWhiteSpace(c) || c == '"') { needsQuote = true; break; }
        }
        if (!needsQuote) return value;
        var sb = new StringBuilder();
        sb.Append('"');
        int bs = 0;
        for (int i = 0; i < value.Length; i++) {
            char c = value[i];
            if (c == '\\') {
                bs++;
            } else if (c == '"') {
                sb.Append('\\', bs * 2 + 1);
                sb.Append('"');
                bs = 0;
            } else {
                if (bs > 0) { sb.Append('\\', bs); bs = 0; }
                sb.Append(c);
            }
        }
        if (bs > 0) sb.Append('\\', bs * 2);
        sb.Append('"');
        return sb.ToString();
    }

    public static string JoinArgs(string[] args) {
        if (args == null || args.Length == 0) return "";
        var parts = new string[args.Length];
        for (int i = 0; i < args.Length; i++) parts[i] = QuoteArg(args[i]);
        return string.Join(" ", parts);
    }

    // Use raw Win32 CreatePipe + CreateProcessW instead of .NET Framework 4.8 Process.Start
    // with RedirectStandardInput=true: on UTF-8 consoles (chcp 65001), Process.Start wraps
    // StandardInput in a StreamWriter with AutoFlush=true and Encoding.GetEncoding(65001),
    // which immediately writes a 3-byte UTF-8 BOM (EF BB BF) into the stdin pipe and corrupts
    // binary tar/gzip streams and secret lines.
    private static void CreateRawPipe(out SafeFileHandle readEnd, out SafeFileHandle writeEnd, bool inheritRead, bool inheritWrite) {
        var sa = new SECURITY_ATTRIBUTES {
            nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES)),
            lpSecurityDescriptor = IntPtr.Zero,
            bInheritHandle = true
        };
        if (!CreatePipe(out readEnd, out writeEnd, ref sa, 65536)) {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "CreatePipe failed.");
        }
        if (!inheritRead && !SetHandleInformation(readEnd, HANDLE_FLAG_INHERIT, 0)) {
            int err = Marshal.GetLastWin32Error();
            readEnd.Dispose();
            writeEnd.Dispose();
            throw new Win32Exception(err, "SetHandleInformation(readEnd) failed.");
        }
        if (!inheritWrite && !SetHandleInformation(writeEnd, HANDLE_FLAG_INHERIT, 0)) {
            int err = Marshal.GetLastWin32Error();
            readEnd.Dispose();
            writeEnd.Dispose();
            throw new Win32Exception(err, "SetHandleInformation(writeEnd) failed.");
        }
    }

    private static IntPtr ResolveInheritedStdHandle(int stdHandleId, SafeFileHandle overrideHandle, List<SafeFileHandle> tempDups) {
        if (overrideHandle != null) {
            return overrideHandle.DangerousGetHandle();
        }
        IntPtr raw = GetStdHandle(stdHandleId);
        if (raw == IntPtr.Zero || raw == new IntPtr(-1)) {
            return IntPtr.Zero;
        }
        SafeFileHandle dup;
        IntPtr me = GetCurrentProcess();
        if (DuplicateHandle(me, raw, me, out dup, 0, true, DUPLICATE_SAME_ACCESS)) {
            tempDups.Add(dup);
            return dup.DangerousGetHandle();
        }
        return raw;
    }

    private static IntPtr SpawnRawProcess(string fileName, string[] args, SafeFileHandle stdIn, SafeFileHandle stdOut, SafeFileHandle stdErr) {
        var cmdLine = new StringBuilder(QuoteArg(fileName));
        string joined = JoinArgs(args);
        if (!string.IsNullOrEmpty(joined)) {
            cmdLine.Append(' ').Append(joined);
        }
        var tempDups = new List<SafeFileHandle>(3);
        try {
            var si = new STARTUPINFO {
                cb = Marshal.SizeOf(typeof(STARTUPINFO)),
                dwFlags = STARTF_USESTDHANDLES,
                hStdInput = ResolveInheritedStdHandle(STD_INPUT_HANDLE, stdIn, tempDups),
                hStdOutput = ResolveInheritedStdHandle(STD_OUTPUT_HANDLE, stdOut, tempDups),
                hStdError = ResolveInheritedStdHandle(STD_ERROR_HANDLE, stdErr, tempDups)
            };
            PROCESS_INFORMATION pi;
            if (!CreateProcessW(null, cmdLine, IntPtr.Zero, IntPtr.Zero, true, CREATE_NO_WINDOW, IntPtr.Zero, null, ref si, out pi)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateProcessW failed for " + fileName);
            }
            if (pi.hThread != IntPtr.Zero) {
                CloseHandle(pi.hThread);
            }
            return pi.hProcess;
        } finally {
            foreach (var d in tempDups) {
                try { d.Dispose(); } catch {}
            }
        }
    }

    private static int WaitAndCloseProcess(IntPtr hProcess) {
        try {
            WaitForSingleObject(hProcess, INFINITE);
            uint code;
            return GetExitCodeProcess(hProcess, out code) ? unchecked((int)code) : 1;
        } finally {
            CloseHandle(hProcess);
        }
    }

    private static Thread StartStreamCopy(Stream src, Stream dst, bool closeDst, List<Exception> errors) {
        var t = new Thread(() => {
            try {
                byte[] buf = new byte[65536];
                int n;
                while ((n = src.Read(buf, 0, buf.Length)) > 0) {
                    dst.Write(buf, 0, n);
                }
                dst.Flush();
            } catch (Exception ex) {
                lock (errors) { errors.Add(ex); }
            } finally {
                if (closeDst) { try { dst.Close(); } catch {} }
            }
        });
        t.IsBackground = true;
        t.Start();
        return t;
    }

    private static ProcessResult RunStreamToProcess(Stream inputStream, string fileName, string[] args, bool captureStdout, bool suppressStderr) {
        SafeFileHandle inRead = null, inWrite = null;
        SafeFileHandle outRead = null, outWrite = null;
        SafeFileHandle errRead = null, errWrite = null;
        IntPtr hProc = IntPtr.Zero;
        try {
            lock (SpawnLock) {
                CreateRawPipe(out inRead, out inWrite, true, false);
                if (captureStdout) CreateRawPipe(out outRead, out outWrite, false, true);
                if (suppressStderr) CreateRawPipe(out errRead, out errWrite, false, true);
                try {
                    hProc = SpawnRawProcess(fileName, args, inRead, outWrite, errWrite);
                } finally {
                    if (inRead != null) { inRead.Dispose(); inRead = null; }
                    if (outWrite != null) { outWrite.Dispose(); outWrite = null; }
                    if (errWrite != null) { errWrite.Dispose(); errWrite = null; }
                }
            }
            var errors = new List<Exception>();
            using (var inFs = new FileStream(inWrite, FileAccess.Write, 65536, false))
            using (var outFs = outRead != null ? new FileStream(outRead, FileAccess.Read, 65536, false) : null)
            using (var errFs = errRead != null ? new FileStream(errRead, FileAccess.Read, 65536, false) : null)
            using (var stdoutMs = captureStdout ? new MemoryStream() : null)
            using (var stderrMs = suppressStderr ? new MemoryStream() : null) {
                inWrite = null; outRead = null; errRead = null;
                Thread tOut = outFs != null ? StartStreamCopy(outFs, stdoutMs, false, errors) : null;
                Thread tErr = errFs != null ? StartStreamCopy(errFs, stderrMs, false, errors) : null;
                Thread tIn = StartStreamCopy(inputStream, inFs, true, errors);
                tIn.Join();
                if (tOut != null) tOut.Join();
                if (tErr != null) tErr.Join();
                int exitCode = WaitAndCloseProcess(hProc);
                hProc = IntPtr.Zero;
                return new ProcessResult {
                    ExitCode = exitCode,
                    StdOut = stdoutMs != null ? Encoding.UTF8.GetString(stdoutMs.ToArray()) : "",
                    StdErr = stderrMs != null ? Encoding.UTF8.GetString(stderrMs.ToArray()) : ""
                };
            }
        } finally {
            if (inRead != null) inRead.Dispose();
            if (inWrite != null) inWrite.Dispose();
            if (outRead != null) outRead.Dispose();
            if (outWrite != null) outWrite.Dispose();
            if (errRead != null) errRead.Dispose();
            if (errWrite != null) errWrite.Dispose();
            if (hProc != IntPtr.Zero) {
                uint ec;
                if (GetExitCodeProcess(hProc, out ec) && ec == STILL_ACTIVE) {
                    try { TerminateProcess(hProc, 1); } catch {}
                }
                CloseHandle(hProc);
            }
        }
    }

    public static ProcessResult RunFileToProcess(string inputFile, string fileName, string[] args, bool captureStdout, bool suppressStderr) {
        using (var fs = File.OpenRead(inputFile)) {
            return RunStreamToProcess(fs, fileName, args, captureStdout, suppressStderr);
        }
    }

    public static ProcessResult RunBytesToProcess(byte[] inputBytes, string fileName, string[] args, bool captureStdout, bool suppressStderr) {
        using (var msIn = new MemoryStream(inputBytes ?? new byte[0])) {
            return RunStreamToProcess(msIn, fileName, args, captureStdout, suppressStderr);
        }
    }

    public static int RunProcessToFile(string fileName, string[] args, string outputFile) {
        SafeFileHandle outRead = null, outWrite = null;
        IntPtr hProc = IntPtr.Zero;
        try {
            lock (SpawnLock) {
                CreateRawPipe(out outRead, out outWrite, false, true);
                try {
                    hProc = SpawnRawProcess(fileName, args, null, outWrite, null);
                } finally {
                    if (outWrite != null) { outWrite.Dispose(); outWrite = null; }
                }
            }
            var errors = new List<Exception>();
            using (var outFs = new FileStream(outRead, FileAccess.Read, 65536, false))
            using (var fs = File.Create(outputFile)) {
                outRead = null;
                Thread tOut = StartStreamCopy(outFs, fs, false, errors);
                tOut.Join();
                int exitCode = WaitAndCloseProcess(hProc);
                hProc = IntPtr.Zero;
                if (errors.Count > 0) throw errors[0];
                return exitCode;
            }
        } finally {
            if (outRead != null) outRead.Dispose();
            if (outWrite != null) outWrite.Dispose();
            if (hProc != IntPtr.Zero) {
                uint ec;
                if (GetExitCodeProcess(hProc, out ec) && ec == STILL_ACTIVE) {
                    try { TerminateProcess(hProc, 1); } catch {}
                }
                CloseHandle(hProc);
            }
        }
    }

    public static int[] RunPipeline(string[] fileNames, string[][] argVectors) {
        if (fileNames == null || argVectors == null || fileNames.Length != argVectors.Length || fileNames.Length < 2) {
            throw new ArgumentException("Pipeline requires at least two stages.");
        }
        int n = fileNames.Length;
        var procHandles = new IntPtr[n];
        SafeFileHandle prevRead = null;
        try {
            lock (SpawnLock) {
                for (int i = 0; i < n; i++) {
                    SafeFileHandle nextRead = null;
                    SafeFileHandle nextWrite = null;
                    if (i < n - 1) {
                        CreateRawPipe(out nextRead, out nextWrite, false, true);
                    }
                    if (prevRead != null && !SetHandleInformation(prevRead, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)) {
                        int err = Marshal.GetLastWin32Error();
                        if (nextRead != null) nextRead.Dispose();
                        if (nextWrite != null) nextWrite.Dispose();
                        throw new Win32Exception(err, "SetHandleInformation(prevRead) failed.");
                    }
                    try {
                        procHandles[i] = SpawnRawProcess(fileNames[i], argVectors[i], prevRead, nextWrite, null);
                    } catch {
                        if (nextRead != null) nextRead.Dispose();
                        throw;
                    } finally {
                        if (prevRead != null) { prevRead.Dispose(); prevRead = null; }
                        if (nextWrite != null) { nextWrite.Dispose(); nextWrite = null; }
                    }
                    prevRead = nextRead;
                }
            }
            var codes = new int[n];
            for (int i = 0; i < n; i++) {
                codes[i] = WaitAndCloseProcess(procHandles[i]);
                procHandles[i] = IntPtr.Zero;
            }
            return codes;
        } finally {
            if (prevRead != null) prevRead.Dispose();
            for (int i = 0; i < n; i++) {
                if (procHandles[i] != IntPtr.Zero) {
                    uint ec;
                    if (GetExitCodeProcess(procHandles[i], out ec) && ec == STILL_ACTIVE) {
                        try { TerminateProcess(procHandles[i], 1); } catch {}
                    }
                    CloseHandle(procHandles[i]);
                }
            }
        }
    }
}
'@
}

function Invoke-FileToProcess([string]$InputFile, [string]$FileName, [string[]]$Arguments, [switch]$CaptureStdout, [switch]$SuppressStderr) {
    Initialize-BinaryPipeHelper
    $execFile = $FileName
    $execArgs = $Arguments
    if ($FileName -ceq 'docker' -and (Get-Command Resolve-UsbDockerSpec -ErrorAction SilentlyContinue)) {
        $spec = Resolve-UsbDockerSpec $Arguments
        $execFile = $spec.FilePath
        $execArgs = [string[]]$spec.Arguments
    }
    return [OscarUsbBinaryPipe]::RunFileToProcess($InputFile, $execFile, $execArgs, [bool]$CaptureStdout, [bool]$SuppressStderr)
}

function Invoke-BytesToProcess([byte[]]$InputBytes, [string]$FileName, [string[]]$Arguments, [switch]$CaptureStdout, [switch]$SuppressStderr) {
    Initialize-BinaryPipeHelper
    $execFile = $FileName
    $execArgs = $Arguments
    if ($FileName -ceq 'docker' -and (Get-Command Resolve-UsbDockerSpec -ErrorAction SilentlyContinue)) {
        $spec = Resolve-UsbDockerSpec $Arguments
        $execFile = $spec.FilePath
        $execArgs = [string[]]$spec.Arguments
    }
    return [OscarUsbBinaryPipe]::RunBytesToProcess($InputBytes, $execFile, $execArgs, [bool]$CaptureStdout, [bool]$SuppressStderr)
}

function Invoke-ProcessToFile([string]$FileName, [string[]]$Arguments, [string]$OutputFile) {
    Initialize-BinaryPipeHelper
    $execFile = $FileName
    $execArgs = $Arguments
    if ($FileName -ceq 'docker' -and (Get-Command Resolve-UsbDockerSpec -ErrorAction SilentlyContinue)) {
        $spec = Resolve-UsbDockerSpec $Arguments
        $execFile = $spec.FilePath
        $execArgs = [string[]]$spec.Arguments
    }
    return [OscarUsbBinaryPipe]::RunProcessToFile($execFile, $execArgs, $OutputFile)
}

function Invoke-ProcessPipeline([string[]]$FileNames, [object[]]$ArgVectors) {
    Initialize-BinaryPipeHelper
    $resolvedFiles = New-Object 'string[]' $FileNames.Count
    $typedVectors = New-Object 'string[][]' $ArgVectors.Count
    $hasResolver = (Get-Command Resolve-UsbDockerSpec -ErrorAction SilentlyContinue) -ne $null
    for ($k = 0; $k -lt $ArgVectors.Count; $k++) {
        $stageFile = [string]$FileNames[$k]
        $stageArgs = [string[]]@($ArgVectors[$k] | ForEach-Object { [string]$_ })
        if ($stageFile -ceq 'docker' -and $hasResolver) {
            $spec = Resolve-UsbDockerSpec $stageArgs
            $stageFile = $spec.FilePath
            $stageArgs = [string[]]$spec.Arguments
        }
        $resolvedFiles[$k] = $stageFile
        $typedVectors[$k] = $stageArgs
    }
    $codes = [OscarUsbBinaryPipe]::RunPipeline($resolvedFiles, $typedVectors)
    foreach ($c in $codes) {
        if ($c -ne 0) { return $c }
    }
    return 0
}

function Get-FileSha256Lower([string]$FilePath) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $FilePath).Hash.ToLowerInvariant()
}

function Get-HmacBase64([byte[]]$DataBytes, [string]$KeyFilePath) {
    $keyStr = ([System.IO.File]::ReadAllText($KeyFilePath)).TrimEnd("`r", "`n")
    $hmac = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList (,[System.Text.Encoding]::UTF8.GetBytes($keyStr))
    try {
        return [Convert]::ToBase64String($hmac.ComputeHash($DataBytes))
    } finally {
        $hmac.Dispose()
    }
}

function Get-EnvFileValue([string]$FilePath, [string]$Key, [string]$DefaultValue = '') {
    if (-not (Test-Path -LiteralPath $FilePath)) { return $DefaultValue }
    foreach ($line in [System.IO.File]::ReadAllLines($FilePath)) {
        $trimmed = $line.TrimEnd("`r")
        $idx = $trimmed.IndexOf('=')
        if ($idx -gt 0 -and $trimmed.Substring(0, $idx) -ceq $Key) {
            $val = $trimmed.Substring($idx + 1)
            if (-not [string]::IsNullOrWhiteSpace($val)) { return $val }
        }
    }
    return $DefaultValue
}

function Get-OscarVersion {
    $envFile = Join-Path $ScriptRoot '.env'
    $v = Get-EnvFileValue $envFile 'OSCAR_VERSION' ''
    if ([string]::IsNullOrWhiteSpace($v)) {
        $v = Get-EnvFileValue (Join-Path $ScriptRoot '.env.example') 'OSCAR_VERSION' 'local'
    }
    return $v
}

function Resolve-ArchiveDirectory([string]$Override = '') {
    $raw = if (-not [string]::IsNullOrWhiteSpace($Override)) {
        $Override
    } else {
        Get-EnvFileValue (Join-Path $ScriptRoot '.env') 'OSCAR_ARCHIVE_DIR' '..\oscar-storage\archive'
    }
    if ([System.IO.Path]::IsPathRooted($raw)) {
        return [System.IO.Path]::GetFullPath($raw)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $ScriptRoot $raw))
}

function Read-UsbConfig {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    return (Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json)
}

function Save-UsbConfig([string]$TargetPath, [string]$Mode, [int]$IntervalMinutes, [string]$DriveLetter, [int]$DiskNumber) {
    $dir = Split-Path -Parent $ConfigPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $obj = [ordered]@{
        targetPath      = $TargetPath
        mode            = $Mode
        intervalMinutes = $IntervalMinutes
        driveLetter     = $DriveLetter
        diskNumber      = $DiskNumber
        releaseRoot     = $ScriptRoot
        updatedAt       = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    $json = ($obj | ConvertTo-Json -Depth 4).Replace("`r`n", "`n") + "`n"
    Write-UsbAtomicUtf8 -Path $ConfigPath -Content $json
}

function Sync-UsbConfigReleaseRoot {
    try {
        if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return }
        $cfg = Read-UsbConfig
        if ($null -eq $cfg) { return }
        $curRoot = if ($cfg.PSObject.Properties['releaseRoot']) { [string]$cfg.releaseRoot } else { '' }
        if ($curRoot -ceq $ScriptRoot) { return }
        Save-UsbConfig ([string]$cfg.targetPath) ([string]$cfg.mode) ([int]$cfg.intervalMinutes) ([string]$cfg.driveLetter) ([int]$cfg.diskNumber)
    } catch {}
}

function Write-UsbLastVerifyJson {
    param(
        [string]$BackupRoot = '',
        [string]$SnapId = '',
        [bool]$Passed = $true,
        [string]$Mode = 'sync',
        [string]$Message = ''
    )
    try {
        $verifiedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $payload = [ordered]@{
            schemaVersion = 1
            verifiedAt    = $verifiedAt
            snapshotId    = $SnapId
            passed        = $Passed
            mode          = $Mode
            message       = $Message
        }
        $json = ($payload | ConvertTo-Json -Depth 4).Replace("`r`n", "`n") + "`n"
        if (-not [string]::IsNullOrWhiteSpace($BackupRoot) -and (Test-Path -LiteralPath $BackupRoot -PathType Container)) {
            Write-UsbAtomicUtf8 -Path (Join-Path $BackupRoot 'last-verify.json') -Content $json
        }
        $cfgDir = Split-Path -Parent $ConfigPath
        if (-not [string]::IsNullOrWhiteSpace($cfgDir)) {
            if (-not (Test-Path -LiteralPath $cfgDir)) {
                New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
            }
            Write-UsbAtomicUtf8 -Path (Join-Path $cfgDir 'usb-backup-last-verify.json') -Content $json
        }
    } catch {}
}

function Invoke-UsbWslMemoryMaintenanceIfRunning {
    param(
        [int]$MinHighOrder = 32,
        [int]$TimeoutMs = 135000
    )
    $noOp = [pscustomobject]@{ Ran = $false; TimedOut = $false; ExitCode = 0 }
    $spec = Resolve-UsbDockerSpec @('info')
    if (-not $spec.IsWslNative) { return $noOp }
    $distro = if ($null -ne $spec.Runtime -and $null -ne $spec.Runtime.PSObject.Properties['WslDistro'] -and -not [string]::IsNullOrWhiteSpace([string]$spec.Runtime.WslDistro)) {
        [string]$spec.Runtime.WslDistro
    } else {
        'OSCAR-Linux'
    }
    $wslExe = [string]$spec.FilePath
    if ([string]::IsNullOrWhiteSpace($wslExe) -or -not (Test-Path -LiteralPath $wslExe -PathType Leaf)) { return $noOp }
    if ($MinHighOrder -lt 16 -or $MinHighOrder -gt 256) { $MinHighOrder = 32 }
    $prev = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'SilentlyContinue'
        # NEVER cold-start a stopped WSL distro: verify running status via bounded probe first.
        if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
            $listRes = Invoke-OscarProcessDirect -FileName $wslExe -Arguments @('--list', '--running', '--quiet') -TimeoutMs 15000
            if ($listRes.TimedOut) {
                return [pscustomobject]@{ Ran = $false; TimedOut = $true; ExitCode = 124 }
            }
            if ($listRes.ExitCode -ne 0) { return $noOp }
            $runningNames = @(([string]$listRes.StdOut) -split "`r?`n" | ForEach-Object { ([string]$_).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($runningNames -notcontains $distro) { return $noOp }
        } else {
            $runningRaw = @(& $wslExe --list --running --quiet 2>$null)
            if ($LASTEXITCODE -ne 0) { return $noOp }
            $runningNames = @($runningRaw | ForEach-Object { ([string]$_).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($runningNames -notcontains $distro) { return $noOp }
        }

        $shellCmd = 'if [ -x /usr/local/sbin/oscar-wsl-mem-maintenance ]; then OSCAR_WSL_MIN_HIGH_ORDER=$1 /usr/local/sbin/oscar-wsl-mem-maintenance; fi'
        $wslArgs = @('-d', $distro, '-u', 'root', '--', 'sh', '-c', $shellCmd, '_', [string]$MinHighOrder)
        if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
            $res = Invoke-OscarProcessDirect -FileName $wslExe -Arguments $wslArgs -TimeoutMs $TimeoutMs
            return [pscustomobject]@{
                Ran      = $true
                TimedOut = [bool]$res.TimedOut
                ExitCode = [int]$res.ExitCode
            }
        }
        & $wslExe @wslArgs *> $null
        return [pscustomobject]@{
            Ran      = $true
            TimedOut = $false
            ExitCode = [int]$LASTEXITCODE
        }
    } catch {
        return [pscustomobject]@{ Ran = $false; TimedOut = $false; ExitCode = 1 }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Invoke-UsbDockerBounded {
    param(
        [Parameter(Mandatory = $true)][string[]]$DockerArgs,
        [int]$TimeoutMs = 30000
    )
    $cmdSpec = Resolve-UsbDockerSpec -DockerArgs $DockerArgs
    if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
        return (Invoke-OscarProcessDirect -FileName $cmdSpec.FilePath -Arguments $cmdSpec.Arguments -TimeoutMs $TimeoutMs)
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = @(& $cmdSpec.FilePath @($cmdSpec.Arguments) 2>&1 | ForEach-Object { [string]$_ })
        return [pscustomobject]@{
            ExitCode = [int]$LASTEXITCODE
            TimedOut = $false
            StdOut   = ($raw -join "`n")
            StdErr   = ''
        }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Remove-OrphanedUsbStageVolumes {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lsRes = Invoke-UsbDockerBounded -DockerArgs @('volume', 'ls', '--format', '{{.Name}}') -TimeoutMs 30000
        if ($lsRes.TimedOut -or $lsRes.ExitCode -ne 0) { return }
        $vols = @($lsRes.StdOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($vols.Count -eq 0) { return }
        $cutoffUtc = [DateTime]::UtcNow.AddHours(-24)
        foreach ($v in $vols) {
            $vName = ([string]$v).Trim()
            if ($vName -notmatch '^oscar_usb_(pgstage|statestage|pgverify|rscratch)_[0-9a-f]+$') { continue }
            $inUseRes = Invoke-UsbDockerBounded -DockerArgs @('ps', '-a', '-q', '--filter', "volume=$vName") -TimeoutMs 15000
            if ($inUseRes.TimedOut -or $inUseRes.ExitCode -ne 0) { continue }
            $inUse = @($inUseRes.StdOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($inUse.Count -gt 0) { continue }
            $inspRes = Invoke-UsbDockerBounded -DockerArgs @('volume', 'inspect', '--format', '{{.CreatedAt}}', $vName) -TimeoutMs 15000
            if ($inspRes.TimedOut -or $inspRes.ExitCode -ne 0) { continue }
            $createdRaw = ([string]$inspRes.StdOut).Trim()
            $createdUtc = [DateTime]::MinValue
            if (-not [string]::IsNullOrWhiteSpace($createdRaw)) {
                $dto = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParse($createdRaw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) {
                    $createdUtc = $dto.UtcDateTime
                }
            }
            if ($createdUtc -ne [DateTime]::MinValue -and $createdUtc -lt $cutoffUtc) {
                [void](Invoke-UsbDockerBounded -DockerArgs @('volume', 'rm', '-f', $vName) -TimeoutMs 30000)
            }
        }
    } catch {} finally {
        $ErrorActionPreference = $prev
    }
}

function Protect-OscarSecretPath {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('None', 'RX', 'F')][string]$DockerUsersAccess = 'None'
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $isDir = Test-Path -LiteralPath $Path -PathType Container
    $inherit = if ($isDir) { '(OI)(CI)' } else { '' }
    $grants = @(
        $Path,
        '/inheritance:r',
        '/grant:r',
        "*S-1-5-18:${inherit}F",
        "*S-1-5-32-544:${inherit}F"
    )
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $curSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $grants += "*${curSid}:${inherit}F"
        }
    } catch {}
    if ($DockerUsersAccess -ne 'None') {
        $prevNet = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & net.exe localgroup docker-users *> $null
            if ($LASTEXITCODE -eq 0) {
                $grants += "docker-users:${inherit}${DockerUsersAccess}"
            }
        } catch {} finally { $ErrorActionPreference = $prevNet }
    }
    $grants += '/Q'
    $prevAcl = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        & icacls.exe @grants *> $null
        if ($LASTEXITCODE -ne 0) {
            throw "icacls.exe failed protecting $Path (exit $LASTEXITCODE)."
        }
    } finally { $ErrorActionPreference = $prevAcl }
}

function Get-KeyExportMarkerPath {
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_USB_KEY_EXPORT_MARKER)) {
        return $env:OSCAR_USB_KEY_EXPORT_MARKER
    }
    return (Join-Path $env:ProgramData 'OSCAR\usb-key-export.allow')
}

function Test-BridgeKeyExportAuthorized {
    $envOpt = $env:OSCAR_ALLOW_BRIDGE_KEY_EXPORT
    if ([string]::IsNullOrWhiteSpace($envOpt)) {
        $envOpt = Get-EnvFileValue (Join-Path $ScriptRoot '.env') 'OSCAR_ALLOW_BRIDGE_KEY_EXPORT' 'false'
    }
    switch ($envOpt.Trim().ToLowerInvariant()) {
        '1' { return $true }
        'true' { return $true }
        'yes' { return $true }
    }
    $marker = Get-KeyExportMarkerPath
    if (-not (Test-Path -LiteralPath $marker)) { return $false }
    try {
        $item = Get-Item -LiteralPath $marker -Force -ErrorAction Stop
        if ($item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            return $false
        }
        $rawExp = ([IO.File]::ReadAllText($marker)).Trim()
        if ($rawExp -notmatch '^\d+$') {
            Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
            return $false
        }
        $epochOrigin = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        $nowEpoch = [int64][Math]::Floor(([DateTime]::UtcNow - $epochOrigin).TotalSeconds)
        if ($nowEpoch -le [int64]$rawExp) {
            return $true
        }
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
        return $false
    } catch {
        return $false
    }
}

function Invoke-AuthorizeKeyExport([string[]]$Tokens) {
    Assert-Administrator
    $ttlSec = 300
    $revoke = $false
    $i = 0
    while ($i -lt $Tokens.Count) {
        switch -Regex ($Tokens[$i]) {
            '^(-TtlSeconds|--ttl-seconds)$' { $ttlSec = Get-RequiredIntOptionValue $Tokens $i; $i += 2; continue }
            '^(-Revoke|--revoke)$'          { $revoke = $true; $i += 1; continue }
            default { Fail "Unknown authorize-key-export option: $($Tokens[$i])" }
        }
    }
    $marker = Get-KeyExportMarkerPath
    if ($revoke) {
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
        Write-Host 'Revoked temporary host bridge backup-key export authorization.' -ForegroundColor Yellow
        return
    }
    if ($ttlSec -lt 30 -or $ttlSec -gt 900) {
        Fail '-TtlSeconds must be between 30 and 900.'
    }
    $markerDir = Split-Path -Parent $marker
    if (-not (Test-Path -LiteralPath $markerDir)) {
        New-Item -ItemType Directory -Path $markerDir -Force | Out-Null
    }
    $epochOrigin = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $expEpoch = [int64][Math]::Floor(([DateTime]::UtcNow - $epochOrigin).TotalSeconds) + $ttlSec
    [IO.File]::WriteAllText($marker, "$expEpoch`n", $Utf8NoBom)
    Protect-OscarSecretPath -Path $marker -DockerUsersAccess 'None'
    Write-Host "Authorized host bridge backup-key export for $ttlSec seconds (until epoch $expEpoch)." -ForegroundColor Green
}

function Ensure-BackupKey([string]$CustomPath = '') {
    $keyPath = if (-not [string]::IsNullOrWhiteSpace($CustomPath)) {
        $CustomPath
    } else {
        Join-Path $ScriptRoot 'secrets\backup-key.txt'
    }
    if (-not (Test-Path -LiteralPath $keyPath)) {
        $secDir = Split-Path -Parent $keyPath
        if (-not (Test-Path -LiteralPath $secDir)) {
            New-Item -ItemType Directory -Path $secDir -Force | Out-Null
        }
        Protect-OscarSecretPath -Path $secDir -DockerUsersAccess 'RX'
        $bytes = New-Object byte[] 48
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($bytes)
        $rng.Dispose()
        $secret = [Convert]::ToBase64String($bytes) + "`n"
        [System.IO.File]::WriteAllText($keyPath, $secret, $Utf8NoBom)
        Protect-OscarSecretPath -Path $keyPath -DockerUsersAccess 'None'
        Write-Host "Generated new AES-256/HMAC backup key at $keyPath" -ForegroundColor Yellow
        Write-Host "IMPORTANT: Copy $keyPath to secure off-host escrow (never store it solely on the USB backup drive)." -ForegroundColor Yellow
    }
    return [System.IO.Path]::GetFullPath($keyPath)
}

function Test-RunningAsAdministrator {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return $false }
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Test-ValidLockDeploymentId([string]$Value) {
    return ($Value -cmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' -or $Value -ceq 'uninitialized')
}

function Protect-AdministratorLockPath {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$IsDirectory
    )
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $administrators = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $full = [Security.AccessControl.FileSystemRights]::FullControl
    if ($IsDirectory) {
        $acl = New-Object Security.AccessControl.DirectorySecurity
        if (Test-RunningAsAdministrator) { $acl.SetOwner($administrators) }
        $acl.SetAccessRuleProtection($true, $false)
        $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
        $prop = [Security.AccessControl.PropagationFlags]::None
        foreach ($principal in @($identity.User, $systemSid, $administrators)) {
            [void]$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($principal, $full, $inherit, $prop, $allow)))
        }
        Set-Acl -LiteralPath $Path -AclObject $acl
    } else {
        $acl = New-Object Security.AccessControl.FileSecurity
        if (Test-RunningAsAdministrator) { $acl.SetOwner($administrators) }
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($principal in @($identity.User, $systemSid, $administrators)) {
            [void]$acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($principal, $full, $allow)))
        }
        Set-Acl -LiteralPath $Path -AclObject $acl
    }
}

function Assert-AdministratorLockFile([string]$Path, [string]$Description) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Fail "$Description is missing: $Path" }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -or (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
        Fail "$Description is not a regular, non-reparse-point file: $Path"
    }
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { return }
    $acl = Get-Acl -LiteralPath $Path
    $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $adminSids = New-Object 'System.Collections.Generic.List[string]'
    foreach ($baseSid in @($currentSid, 'S-1-5-18', 'S-1-5-32-544')) {
        if ($baseSid -and -not $adminSids.Contains($baseSid)) { [void]$adminSids.Add($baseSid) }
    }
    if ($currentSid -eq 'S-1-5-18') {
        try {
            foreach ($adm in @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue)) {
                if ($adm -and $adm.SID -and $adm.SID.Value -and -not $adminSids.Contains($adm.SID.Value)) {
                    [void]$adminSids.Add($adm.SID.Value)
                }
            }
        } catch {}
    }
    $allowedSids = $adminSids.ToArray()
    if (-not $acl.AreAccessRulesProtected -or $ownerSid -notin $allowedSids) {
        Fail "$Description is not protected and owned by an administrator: $Path"
    }
    $writeMask = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach ($rule in $acl.Access) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        $sid = $rule.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
        if ($sid -notin $allowedSids -and ($rule.FileSystemRights -band $writeMask) -ne 0) {
            Fail "$Description grants write or ownership rights outside the administrator set: $Path"
        }
    }
}

function Acquire-StorageLock {
    param(
        [string]$DeploymentId = '',
        [int]$TimeoutSeconds = 120
    )
    $depId = if (-not [string]::IsNullOrWhiteSpace($DeploymentId)) {
        $DeploymentId.Trim()
    } else {
        Get-EnvFileValue (Join-Path $ScriptRoot '.env') 'OSCAR_DEPLOYMENT_ID' 'uninitialized'
    }
    if (-not (Test-ValidLockDeploymentId $depId)) {
        Fail "OSCAR_DEPLOYMENT_ID is invalid; refusing to acquire deployment storage lock: $depId"
    }
    $waitSec = $TimeoutSeconds
    if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_USB_LOCK_WAIT_SECONDS) -and $env:OSCAR_USB_LOCK_WAIT_SECONDS -match '^[0-9]+$') {
        $waitSec = [int]$env:OSCAR_USB_LOCK_WAIT_SECONDS
    }
    $lockDir = if (($env:OSCAR_USB_BACKUP_ALLOW_NONADMIN -eq '1' -or $env:OSCAR_STORAGE_TEST_MODE -eq '1') -and -not [string]::IsNullOrWhiteSpace($env:OSCAR_STORAGE_LOCK_DIR)) {
        [System.IO.Path]::GetFullPath($env:OSCAR_STORAGE_LOCK_DIR)
    } else {
        Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)) 'OSCAR\StorageLocks'
    }
    $lockDir = Assert-SafeOperatorPath $lockDir 'Storage lock directory'
    if (Test-Path -LiteralPath $lockDir) {
        $dirItem = Get-Item -LiteralPath $lockDir -Force
        if (-not $dirItem.PSIsContainer -or (($dirItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
            Fail "Storage lock directory is unsafe: $lockDir"
        }
    } else {
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    }
    $lockDir = Assert-SafeOperatorPath $lockDir 'Storage lock directory'
    $dirAlreadyProtected = $false
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        try {
            $dirAcl = Get-Acl -LiteralPath $lockDir
            $dirOwnerSid = $dirAcl.GetOwner([Security.Principal.SecurityIdentifier]).Value
            $curSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            if ($dirAcl.AreAccessRulesProtected -and ($dirOwnerSid -in @($curSid, 'S-1-5-18', 'S-1-5-32-544'))) {
                $dirAlreadyProtected = $true
            }
        } catch {}
    }
    if (-not $dirAlreadyProtected) {
        Protect-AdministratorLockPath -Path $lockDir -IsDirectory
    }

    $lockPath = Join-Path $lockDir "$depId.lock"
    $deadline = (Get-Date).AddSeconds($waitSec)
    while ($true) {
        if (Test-Path -LiteralPath $lockPath) {
            Assert-AdministratorLockFile $lockPath 'Storage administration lock'
        } else {
            try {
                $created = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                $created.Dispose()
                Protect-AdministratorLockPath -Path $lockPath
            } catch [System.IO.IOException] {
                # Concurrent creator won the race; validate and attempt exclusive open below.
            }
        }
        $stream = $null
        try {
            $stream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $ownerLine = $Utf8NoBom.GetBytes("pid=$PID acquired=$([DateTime]::UtcNow.ToString('o'))`n")
            $stream.SetLength(0)
            $stream.Write($ownerLine, 0, $ownerLine.Length)
            $stream.Flush($true)
            return $stream
        } catch [System.IO.IOException] {
            if ($null -ne $stream) { $stream.Dispose() }
            if ((Get-Date) -ge $deadline) {
                Fail "Another OSCAR storage or backup operation is holding lock $lockPath."
            }
            Start-Sleep -Seconds 1
        } catch {
            if ($null -ne $stream) { $stream.Dispose() }
            throw
        }
    }
}

function Invoke-Compose {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string[]]$ComposeArgs,
        [switch]$AllowFailure,
        [int]$TimeoutMs = 0
    )
    $envFile = Join-Path $ScriptRoot '.env'
    $composeFile = Join-Path $ScriptRoot 'compose.yaml'
    $fullArgs = @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', $envFile, '--file', $composeFile) + $ComposeArgs
    if ($TimeoutMs -gt 0) {
        $res = Invoke-UsbDockerBounded -DockerArgs $fullArgs -TimeoutMs $TimeoutMs
        if (-not $AllowFailure) {
            if ($res.TimedOut) {
                Fail "docker compose $($ComposeArgs -join ' ') timed out after $([math]::Round($TimeoutMs / 1000))s."
            }
            if ($res.ExitCode -ne 0) {
                Fail "docker compose $($ComposeArgs -join ' ') failed with exit code $($res.ExitCode)."
            }
        }
        return
    }
    $dockerCmd = if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) { Resolve-OscarDockerCommand -DockerArgs $fullArgs } else { $null }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($AllowFailure) {
            if ($null -ne $dockerCmd -and $dockerCmd.IsWslNative) {
                $dockerCmdSplatArgs = @($dockerCmd.Arguments)
                & $dockerCmd.FilePath @dockerCmdSplatArgs *> $null
            } else {
                & docker @fullArgs *> $null
            }
        } else {
            if ($null -ne $dockerCmd -and $dockerCmd.IsWslNative) {
                $dockerCmdSplatArgs = @($dockerCmd.Arguments)
                & $dockerCmd.FilePath @dockerCmdSplatArgs
            } else {
                & docker @fullArgs
            }
            if ($LASTEXITCODE -ne 0) {
                Fail "docker compose $($ComposeArgs -join ' ') failed with exit code $LASTEXITCODE."
            }
        }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Test-DriveAttached($Cfg) {
    if ($null -eq $Cfg) { return $false }
    $p = [string]$Cfg.targetPath
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    if (Test-Path -LiteralPath (Join-Path $p '.oscar-ejected')) { return $false }
    $marker = Join-Path $p 'OSCAR-Backup\.oscar-usb-backup-root'
    return (Test-Path -LiteralPath $marker)
}

function Configure-ScheduledTask([string]$Mode, [int]$IntervalMinutes) {
    if ($env:OSCAR_USB_BACKUP_SKIP_TASK -eq '1') { return }
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
    }
    if ($Mode -ceq 'continual') {
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $scriptFull = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
        $argStr = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$scriptFull`" sync -IfAttached -Scheduled"
        $action = New-ScheduledTaskAction -Execute $psExe -Argument $argStr -WorkingDirectory $ScriptRoot
        $triggerBoot = New-ScheduledTaskTrigger -AtStartup
        $triggerRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
            -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 4) -Priority 8
        $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($triggerBoot, $triggerRepeat) `
            -Settings $settings -Principal $principal -Force | Out-Null
    }
}

function Invoke-ListDrives {
    Write-Heading 'Candidate External USB / Secondary Volumes (Windows)'
    $sysDrive = ($env:SystemDrive -replace ':','').ToUpperInvariant()
    Get-Disk | Select-Object Number, FriendlyName, BusType, OperationalStatus, IsSystem, IsBoot, @{
        Name = 'SizeGB'; Expression = { [Math]::Round($_.Size / 1GB, 1) }
    } | Format-Table -AutoSize
    Get-Volume | Where-Object { $_.DriveLetter } | Select-Object DriveLetter, FileSystemLabel, FileSystem, DriveType, @{
        Name = 'SizeGB'; Expression = { [Math]::Round($_.Size / 1GB, 1) }
    }, @{
        Name = 'FreeGB'; Expression = { [Math]::Round($_.SizeRemaining / 1GB, 1) }
    }, @{
        Name = 'Protected'; Expression = { $_.DriveLetter -eq $sysDrive }
    } | Format-Table -AutoSize
}

function Invoke-PrepareDrive([string[]]$Tokens) {
    Assert-Administrator
    $envFile = Join-Path $ScriptRoot '.env'
    if (-not (Test-Path -LiteralPath $envFile)) {
        Fail 'Initialize OSCAR first (.\oscar.bat init) before preparing a USB backup drive.'
    }
    $driveLetter = ''
    $pathOnly = ''
    $doFormat = $false
    $mode = 'continual'
    $interval = 15
    $confirm = ''
    $skipSync = $false
    $requireUsb = $false

    $i = 0
    while ($i -lt $Tokens.Count) {
        switch -Regex ($Tokens[$i]) {
            '^(-DriveLetter|--drive-letter)$' { $driveLetter = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-Path|--path)$'                { $pathOnly = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-Format|--format)$'            { $doFormat = $true; $i += 1; continue }
            '^(-RequireUsb|--require-usb)$'   { $requireUsb = $true; $i += 1; continue }
            '^(-Mode|--mode)$'                { $mode = (Get-RequiredOptionValue $Tokens $i).ToLowerInvariant(); $i += 2; continue }
            '^(-IntervalMinutes|--interval-minutes)$' { $interval = Get-RequiredIntOptionValue $Tokens $i; $i += 2; continue }
            '^(-Confirm|--confirm)$'          { $confirm = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-SkipInitialSync|--skip-initial-sync)$' { $skipSync = $true; $i += 1; continue }
            default { Fail "Unknown prepare-drive option: $($Tokens[$i])" }
        }
    }

    if ($mode -cnotin @('continual', 'occasional')) { Fail '-Mode must be continual or occasional.' }
    if ($interval -lt 5 -or $interval -gt 1440) { Fail '-IntervalMinutes must be between 5 and 1440.' }

    $diskNum = -1
    $targetRoot = ''
    $archiveReal = Resolve-ArchiveDirectory
    $scriptNorm = ([System.IO.Path]::GetFullPath($ScriptRoot)).TrimEnd('\') + '\'
    $archiveNorm = ([System.IO.Path]::GetFullPath($archiveReal)).TrimEnd('\') + '\'
    if (-not [string]::IsNullOrWhiteSpace($driveLetter)) {
        $dl = ($driveLetter -replace ':','').Trim().ToUpperInvariant()
        $sysDl = ($env:SystemDrive -replace ':','').ToUpperInvariant()
        if ($dl -eq $sysDl) { Fail "Refusing to use protected Windows system drive ${dl}: as a removable USB backup drive." }
        $part = Get-Partition -DriveLetter $dl -ErrorAction SilentlyContinue
        if ($null -eq $part) { Fail "Drive ${dl}: was not found." }
        $disk = Get-Disk -Number $part.DiskNumber
        if ($disk.IsBoot -or $disk.IsSystem) { Fail "Refusing to target OS boot/system disk $($disk.Number)." }
        if ($requireUsb -and ($disk.BusType -ne 'USB')) {
            Fail "Refusing non-USB disk $($disk.Number) (BusType=$($disk.BusType)) over the host bridge. Use the host CLI to configure non-USB local backup targets."
        }
        $targetRoot = "${dl}:\"
        $targetNorm = ([System.IO.Path]::GetFullPath($targetRoot)).TrimEnd('\') + '\'
        if ($targetNorm.StartsWith($scriptNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $scriptNorm.StartsWith($targetNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $targetNorm.StartsWith($archiveNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $archiveNorm.StartsWith($targetNorm, [StringComparison]::OrdinalIgnoreCase)) {
            Fail "USB backup target ($targetRoot) must not overlap the release directory or live archive directory."
        }
        $diskNum = [int]$disk.Number
        if ($doFormat) {
            if ($confirm -cne 'FORMAT') {
                Fail "Formatting ${dl}: erases all data on that USB drive. Re-run with -Format -Confirm FORMAT"
            }
            Write-Heading "Formatting ${dl}: as NTFS (label: OSCAR_BACKUP)"
            Format-Volume -DriveLetter $dl -FileSystem NTFS -NewFileSystemLabel 'OSCAR_BACKUP' -Confirm:$false | Out-Null
        } else {
            $vol = Get-Volume -DriveLetter $dl
            if ($vol.FileSystem -ne 'NTFS') {
                Fail "Drive ${dl}: is formatted as $($vol.FileSystem). Format it as NTFS (-Format -Confirm FORMAT) so permissions and large archives are supported."
            }
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($pathOnly)) {
        $targetRoot = Assert-SafeOperatorPath $pathOnly '-Path'
        $targetNorm = ([System.IO.Path]::GetFullPath($targetRoot)).TrimEnd('\') + '\'
        if ($targetNorm.StartsWith($scriptNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $scriptNorm.StartsWith($targetNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $targetNorm.StartsWith($archiveNorm, [StringComparison]::OrdinalIgnoreCase) -or
            $archiveNorm.StartsWith($targetNorm, [StringComparison]::OrdinalIgnoreCase)) {
            Fail "USB backup target ($targetRoot) must not overlap the release directory or live archive directory."
        }
        if (-not (Test-Path -LiteralPath $targetRoot)) {
            New-Item -ItemType Directory -Path $targetRoot -Force | Out-Null
        }
        $targetRoot = Assert-SafeOperatorPath $targetRoot '-Path'
    } else {
        Fail 'Specify either -DriveLetter R [-Format -Confirm FORMAT] or -Path D:\OSCAR-USB-Backup.'
    }

    $ejectedMarker = Join-Path $targetRoot '.oscar-ejected'
    if (Test-Path -LiteralPath $ejectedMarker) { Remove-Item -LiteralPath $ejectedMarker -Force }

    foreach ($sub in @('OSCAR-Backup\packs\archive', 'OSCAR-Backup\packs\state', 'OSCAR-Backup\snapshots')) {
        $full = Join-Path $targetRoot $sub
        if (-not (Test-Path -LiteralPath $full)) {
            New-Item -ItemType Directory -Path $full -Force | Out-Null
        }
    }

    $depId = Get-EnvFileValue $envFile 'OSCAR_DEPLOYMENT_ID' ''
    $hostName = Get-EnvFileValue $envFile 'OSCAR_HOSTNAME' 'oscar.local'
    $nowIso = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $rootMarker = "format=oscar-usb-backup-root`nversion=1`ndeployment_id=$depId`nhostname=$hostName`ncreated_at=$nowIso`n"
    [System.IO.File]::WriteAllText((Join-Path $targetRoot 'OSCAR-Backup\.oscar-usb-backup-root'), $rootMarker, $Utf8NoBom)

    Ensure-BackupKey | Out-Null
    $ver = Get-OscarVersion
    $helperRc = Invoke-ProcessPipeline @($TarExe, 'docker', $TarExe) @(
        @('-C', (Format-TarDirectoryArg $ScriptRoot), '-cf', '-', 'oscar-usb-backup-engine.sh'),
        @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '-i', '--network', 'none', '--read-only', '--security-opt', 'no-new-privileges',
            '--tmpfs', '/tmp:rw,noexec,nosuid,nodev,size=64m',
            '--user', '0:0', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c',
            'mkdir -p /tmp/in /tmp/h && tar -C /tmp/in -xf - && bash /tmp/in/oscar-usb-backup-engine.sh write-helpers /tmp/h && tar -C /tmp/h -cf - README-DATA-ADMIN.txt COPY-TO-ANOTHER-DRIVE.bat copy-to-another-drive.sh'
        ),
        @('-C', (Format-TarDirectoryArg $targetRoot), '-xf', '-')
    )
    if ($helperRc -ne 0) { Fail 'Failed writing laptop helper scripts onto USB backup drive.' }

    Save-UsbConfig $targetRoot $mode $interval $driveLetter $diskNum
    Configure-ScheduledTask $mode $interval
    Write-Host "Prepared OSCAR USB backup carrier at $targetRoot (mode=$mode)." -ForegroundColor Green
    if (-not $skipSync) {
        Invoke-Sync @()
    } else {
        Write-AgentStatusJson $null
    }
}

function Invoke-Mode([string[]]$Tokens) {
    Assert-Administrator
    $cfg = Read-UsbConfig
    if ($null -eq $cfg) { Fail 'No USB backup drive is configured yet. Run .\oscar.bat usb-backup prepare-drive ... first.' }
    if ($Tokens.Count -lt 1) { Fail 'Usage: .\oscar.bat usb-backup mode <continual|occasional|disabled> [-IntervalMinutes 15]' }
    $newMode = $Tokens[0].ToLowerInvariant()
    if ($newMode -cnotin @('continual', 'occasional', 'disabled')) {
        Fail 'Mode must be continual, occasional, or disabled.'
    }
    $interval = [int]$cfg.intervalMinutes
    $i = 1
    while ($i -lt $Tokens.Count) {
        if ($Tokens[$i] -match '^(-IntervalMinutes|--interval-minutes)$') {
            $interval = Get-RequiredIntOptionValue $Tokens $i
            $i += 2
            continue
        }
        Fail "Unknown mode option: $($Tokens[$i])"
    }
    if ($interval -lt 5 -or $interval -gt 1440) { Fail '-IntervalMinutes must be between 5 and 1440.' }

    Save-UsbConfig ([string]$cfg.targetPath) $newMode $interval ([string]$cfg.driveLetter) ([int]$cfg.diskNumber)
    Configure-ScheduledTask $newMode $interval

    switch ($newMode) {
        'continual' {
            Write-Host "Switched backup mode -> CONTINUAL (every $interval minutes, zero portal downtime)." -ForegroundColor Green
            $updatedCfg = Read-UsbConfig
            if (Test-DriveAttached $updatedCfg) {
                Invoke-Sync @()
            } else {
                Write-AgentStatusJson $null
                Write-Host "Note: USB backup drive ($($cfg.targetPath)) is currently unplugged; sync will run automatically once plugged back in."
            }
        }
        'occasional' {
            Write-AgentStatusJson $null
            Write-Host 'Switched backup mode -> OCCASIONAL (scheduled task disabled; run .\oscar.bat usb-backup sync whenever connected).' -ForegroundColor Green
        }
        'disabled' {
            Write-AgentStatusJson $null
            Write-Host 'Switched backup mode -> DISABLED (scheduled task disabled; existing USB backup files were preserved).' -ForegroundColor Green
        }
    }
}

function Resolve-SnapshotPostgresTarPath([string]$BackupRoot, [string]$SnapId, [string]$SnapDirOverride = '') {
    $snapDir = if (-not [string]::IsNullOrWhiteSpace($SnapDirOverride)) {
        $SnapDirOverride
    } else {
        Join-Path $BackupRoot "snapshots\$SnapId"
    }
    $legacyTar = Join-Path $snapDir 'postgres.tar'
    if (Test-Path -LiteralPath $legacyTar -PathType Leaf) {
        return $legacyTar
    }
    $packIndex = Join-Path $snapDir 'pack-index.txt'
    if (Test-Path -LiteralPath $packIndex -PathType Leaf) {
        foreach ($line in [System.IO.File]::ReadAllLines($packIndex)) {
            if ($line -match '^[0-9a-f]{64}  (packs/postgres/pg-.+\.tar)$') {
                $candidate = Join-Path $BackupRoot ($Matches[1] -replace '/', '\')
                if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                    return $candidate
                }
            }
        }
    }
    Fail "Could not locate PostgreSQL base backup archive for snapshot $SnapId."
}

function Get-ArchiveDayTreeSignature([string]$DayDir) {
    $rootFull = [System.IO.Path]::GetFullPath($DayDir).TrimEnd('\', '/')
    $prefixLen = $rootFull.Length + 1
    $entries = New-Object 'System.Collections.Generic.List[string]'
    foreach ($f in @(Get-ChildItem -LiteralPath $rootFull -Recurse -File -ErrorAction SilentlyContinue)) {
        if ($null -eq $f) { continue }
        if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        $rel = $f.FullName.Substring($prefixLen).Replace('\', '/')
        [void]$entries.Add("$rel`t$($f.Length)")
    }
    $entries.Sort([System.StringComparer]::Ordinal)
    $payload = if ($entries.Count -gt 0) { ($entries.ToArray() -join "`n") + "`n" } else { '' }
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha256.ComputeHash($Utf8NoBom.GetBytes($payload))
        return ([System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant())
    } finally {
        $sha256.Dispose()
    }
}

function Get-AdaptivePgBaseBackupIntervalMinutes([long]$DbBytes) {
    $override = $env:OSCAR_USB_PG_BASEBACKUP_INTERVAL_MINUTES
    if (-not [string]::IsNullOrWhiteSpace($override) -and $override -match '^[0-9]+$') {
        return [int]$override
    }
    if ($DbBytes -ge 4294967296L) { return 180 }
    if ($DbBytes -ge 1073741824L) { return 60 }
    return 15
}

function Invoke-Sync([string[]]$Tokens) {
    Assert-Administrator
    $cfg = Read-UsbConfig
    if ($null -eq $cfg) { Fail 'No USB backup drive is configured yet. Run .\oscar.bat usb-backup prepare-drive ... first.' }
    $quiesce = $false
    $ifAttached = $false
    $scheduled = $false
    foreach ($t in $Tokens) {
        switch -Regex ($t) {
            '^(-Quiesce|--quiesce)$'        { $quiesce = $true; continue }
            '^(-IfAttached|--if-attached)$' { $ifAttached = $true; continue }
            '^(-Scheduled|--scheduled)$'    { $scheduled = $true; continue }
            default { Fail "Unknown sync option: $t" }
        }
    }

    if (-not (Test-DriveAttached $cfg)) {
        if ($ifAttached) {
            Write-Host "USB backup drive ($($cfg.targetPath)) is currently DETACHED; OSCAR continues recording normally and will catch up when reconnected."
            return
        }
        Fail "USB backup drive is not attached at $($cfg.targetPath). Plug in the drive (or run .\oscar.bat usb-backup attach)."
    }

    if ($scheduled -and $ifAttached) {
        $pgProbe = Get-RunningPostgresContainerProbe
        if (-not $pgProbe.Succeeded) {
            Fail "Cannot query running PostgreSQL container before scheduled USB backup (exit=$($pgProbe.ExitCode), timedOut=$($pgProbe.TimedOut)): $($pgProbe.ErrorDetail)"
        }
        if ([string]::IsNullOrWhiteSpace($pgProbe.ContainerId)) {
            Write-Host 'PostgreSQL container is stopped; skipping scheduled USB backup until OSCAR is started.'
            return
        }
    }

    $lockStream = Acquire-StorageLock
    $pgStageVol = $null
    $stateStageVol = $null
    $ranHeavyWslBackup = $false
    $wslTransportUnhealthy = $false
    $winStageIn = $null
    $winStageOut = $null
    $backupRoot = ''
    $snapId = ''
    $workDir = ''
    $finalSnapDir = ''
    $stagedCatalogPath = ''
    $committed = $false
    $createdUncommittedPacks = New-Object 'System.Collections.Generic.List[string]'
    try {
        $envFile = Join-Path $ScriptRoot '.env'
        $depId = Get-EnvFileValue $envFile 'OSCAR_DEPLOYMENT_ID' ''
        $rootMarkerPath = Join-Path ([string]$cfg.targetPath) 'OSCAR-Backup\.oscar-usb-backup-root'
        $rootDepId = Get-EnvFileValue $rootMarkerPath 'deployment_id' ''
        if ($depId -cne $rootDepId) {
            Fail "USB backup drive belongs to deployment $rootDepId, not active deployment $depId."
        }

        $ver = Get-OscarVersion
        $img = "oscar:$ver"
        $pgImg = "oscar-postgis:$ver"
        $archiveReal = Resolve-ArchiveDirectory
        $keyPath = Ensure-BackupKey

        $utcNow = (Get-Date).ToUniversalTime()
        $ts = $utcNow.ToString('yyyyMMddTHHmmssZ')
        $tsIso = $utcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $todayUtc = $utcNow.ToString('yyyy-MM-dd')
        $yesterdayUtc = $utcNow.AddDays(-1).ToString('yyyy-MM-dd')
        $sevenDaysAgoUtc = $utcNow.AddDays(-7).ToString('yyyy-MM-dd')
        $randBytes = New-Object byte[] 4
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($randBytes); $rng.Dispose()
        $randHex = ($randBytes | ForEach-Object { $_.ToString('x2') }) -join ''
        $snapId = "$ts-$randHex"

        $pgProbePostLock = Get-RunningPostgresContainerProbe
        if (-not $pgProbePostLock.Succeeded) {
            Fail "Cannot query running PostgreSQL container during USB backup (exit=$($pgProbePostLock.ExitCode), timedOut=$($pgProbePostLock.TimedOut)): $($pgProbePostLock.ErrorDetail)"
        }
        $pgCid = $pgProbePostLock.ContainerId
        if ([string]::IsNullOrWhiteSpace($pgCid)) {
            if ($scheduled -and $ifAttached) {
                Write-Host 'PostgreSQL container is stopped; skipping scheduled USB backup until OSCAR is started.'
                return
            }
            Fail 'PostgreSQL container must be running to capture an online backup.'
        }

        Remove-OrphanedUsbStageVolumes

        $targetRoot = [string]$cfg.targetPath
        $backupRoot = Join-Path $targetRoot 'OSCAR-Backup'
        $archivePacksDir = Join-Path $backupRoot 'packs\archive'
        $statePacksDir = Join-Path $backupRoot 'packs\state'
        $snapshotsDir = Join-Path $backupRoot 'snapshots'
        $workDir = Join-Path $snapshotsDir "$snapId.partial"
        if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force }
        New-Item -ItemType Directory -Path $workDir -Force | Out-Null

        if ($quiesce) {
            Invoke-Compose @('stop', 'gateway', 'oscar') -TimeoutMs 180000
        }

        try {
            Write-Heading "Syncing incremental backup snapshot $snapId (quiesce=$quiesce)"
            $pgProbeSync = Get-RunningPostgresContainerProbe
            if (-not $pgProbeSync.Succeeded) {
                Fail "Cannot query running PostgreSQL container before WAL LSN capture (exit=$($pgProbeSync.ExitCode), timedOut=$($pgProbeSync.TimedOut)): $($pgProbeSync.ErrorDetail)"
            }
            $pgCid = $pgProbeSync.ContainerId
            if ([string]::IsNullOrWhiteSpace($pgCid)) {
                if ($scheduled -and $ifAttached) {
                    Write-Host 'PostgreSQL container is stopped; skipping scheduled USB backup until OSCAR is started.'
                    return
                }
                Fail 'PostgreSQL container must be running to capture an online backup.'
            }

            $pgPassFile = Join-Path $ScriptRoot 'secrets\postgres-bootstrap-password.txt'
            $metaRes = Invoke-FileToProcess $pgPassFile 'docker' @(
                'run', '--rm',
                '--label', 'com.docker.compose.project=oscar-usb-backup',
                '--label', 'com.docker.compose.service=usb-backup-engine',
                '--memory=512m', '--pids-limit=256',
                '-i', '--network', "container:$pgCid", '--read-only', '--cap-drop', 'ALL',
                '--security-opt', 'no-new-privileges', '--user', '999:999', '--entrypoint', 'sh',
                $pgImg, '-eu', '-c',
                "IFS= read -r PGPASSWORD || true; export PGPASSWORD; exec psql -h 127.0.0.1 -p 5432 -U oscar_bootstrap -d gis -tA -c 'SELECT pg_current_wal_lsn()::text, gen_random_uuid()::text, pg_database_size(current_database())::text;'"
            ) -CaptureStdout
            $metaLine = $metaRes.StdOut.Trim()
            if ($metaRes.ExitCode -ne 0 -or -not $metaLine.Contains('|')) { Fail 'Failed querying PostgreSQL LSN.' }
            $parts = $metaLine.Split('|')
            $lsn = $parts[0]; $epochId = $parts[1]
            $pgDbBytes = 0L
            if ($parts.Count -ge 3 -and $parts[2] -match '^[0-9]+$') { $pgDbBytes = [long]$parts[2] }

            $pgPacksDir = Join-Path $backupRoot 'packs\postgres'
            if (-not (Test-Path -LiteralPath $pgPacksDir)) { New-Item -ItemType Directory -Path $pgPacksDir -Force | Out-Null }

            # 1. Adaptive PostgreSQL pg_basebackup deduplication (packs/postgres/pg-<snapId>.tar)
            $pgPackRel = ''
            $pgPackSha = ''
            $reusedPgPack = $false
            $syncMode = 'full'
            $prevSnapId = ''
            $prevLiveGzHost = ''
            $prevPackIdx = ''
            $latestPath = Join-Path $backupRoot 'LATEST'
            if (Test-Path -LiteralPath $latestPath -PathType Leaf) {
                $prevSnapId = Get-EnvFileValue $latestPath 'snapshot_id' ''
                if (-not [string]::IsNullOrWhiteSpace($prevSnapId)) {
                    $candLiveGz = Join-Path $backupRoot "snapshots\$prevSnapId\live-immutable-paths.txt.gz"
                    if ((Test-Path -LiteralPath $candLiveGz -PathType Leaf) -and ((Get-Item -LiteralPath $candLiveGz).Length -gt 0)) {
                        $prevLiveGzHost = $candLiveGz
                    }
                    $candPackIdx = Join-Path $backupRoot "snapshots\$prevSnapId\pack-index.txt"
                    if ((Test-Path -LiteralPath $candPackIdx -PathType Leaf) -and ((Get-Item -LiteralPath $candPackIdx).Length -gt 0)) {
                        $prevPackIdx = $candPackIdx
                    }
                    if ($scheduled -and (-not $quiesce) -and ([string]$cfg.mode -ceq 'continual')) {
                        $syncMode = 'incremental'
                        $pgIntervalMin = Get-AdaptivePgBaseBackupIntervalMinutes $pgDbBytes
                        if ($pgIntervalMin -gt 0 -and -not [string]::IsNullOrWhiteSpace($prevPackIdx)) {
                            foreach ($pl in [System.IO.File]::ReadAllLines($prevPackIdx)) {
                                if ($pl -match '^([0-9a-f]{64})  (packs/postgres/pg-.+\.tar)$') {
                                    $prevPgFile = Join-Path $backupRoot ($Matches[2] -replace '/', '\')
                                    if ((Test-Path -LiteralPath $prevPgFile -PathType Leaf) -and (Test-Path -LiteralPath "$prevPgFile.sha256" -PathType Leaf)) {
                                        $ageSec = ([DateTime]::UtcNow - (Get-Item -LiteralPath $prevPgFile).LastWriteTimeUtc).TotalSeconds
                                        if ($ageSec -ge 0 -and $ageSec -lt ($pgIntervalMin * 60)) {
                                            $pgPackSha = $Matches[1]
                                            $pgPackRel = $Matches[2]
                                            $reusedPgPack = $true
                                            Write-Host ("Reusing verified PostgreSQL base pack {0} (age={1}s < adaptive {2}m interval)" -f $pgPackRel, [int]$ageSec, $pgIntervalMin)
                                        }
                                    }
                                    break
                                }
                            }
                        }
                    }
                }
            } elseif ($scheduled -and (-not $quiesce) -and ([string]$cfg.mode -ceq 'continual')) {
                $syncMode = 'incremental'
            }

            if (-not $reusedPgPack) {
                $prePgMaint = Invoke-UsbWslMemoryMaintenanceIfRunning -MinHighOrder 64
                if ($prePgMaint -and ($prePgMaint.TimedOut -or $prePgMaint.ExitCode -eq -1)) {
                    $wslTransportUnhealthy = $true
                    Fail "WSL 2 memory maintenance failed/timed out before pg_basebackup (exit=$($prePgMaint.ExitCode), timedOut=$($prePgMaint.TimedOut); WSL vmbus channel may be wedged)."
                }
                $ranHeavyWslBackup = $true
                $pgStageVol = "oscar_usb_pgstage_$randHex"
                Invoke-UsbDocker @('volume', 'create', '--label', 'com.oscar.ephemeral=usb-stage', $pgStageVol) | Out-Null
                if ($LASTEXITCODE -ne 0) { Fail "Failed creating PostgreSQL staging volume $pgStageVol (exit $LASTEXITCODE)." }
                Invoke-UsbDocker @(
                    'run', '--rm',
                    '--label', 'com.docker.compose.project=oscar-usb-backup',
                    '--label', 'com.docker.compose.service=usb-backup-engine',
                    '--memory=512m', '--pids-limit=256',
                    '--network', 'none', '--user', '0:0', '--entrypoint', 'sh',
                    '--volume', "${pgStageVol}:/pgbackup", $pgImg, '-eu', '-c',
                    'rm -rf /pgbackup/* && chown 999:999 /pgbackup && chmod 0700 /pgbackup'
                )
                if ($LASTEXITCODE -ne 0) { Fail "Failed initializing PostgreSQL staging volume (exit $LASTEXITCODE)." }
                $bbRes = Invoke-FileToProcess $pgPassFile 'docker' @(
                    'run', '--rm',
                    '--label', 'com.docker.compose.project=oscar-usb-backup',
                    '--label', 'com.docker.compose.service=usb-backup-engine',
                    '--memory=512m', '--pids-limit=256',
                    '-i', '--network', "container:$pgCid", '--read-only', '--cap-drop', 'ALL',
                    '--cpus=1', '--cpu-shares=128', '--security-opt', 'no-new-privileges',
                    '--tmpfs', '/tmp:rw,noexec,nosuid,nodev', '--user', '999:999', '--entrypoint', 'sh',
                    '-v', "${pgStageVol}:/pgbackup", $pgImg, '-eu', '-c',
                    'IFS= read -r PGPASSWORD || true; export PGPASSWORD; exec pg_basebackup --pgdata=/pgbackup -h 127.0.0.1 -p 5432 -U oscar_bootstrap --format=plain --wal-method=stream --checkpoint=fast'
                )
                if ($bbRes.ExitCode -ne 0) { Fail 'Online pg_basebackup failed.' }

                Invoke-UsbDocker @(
                    'run', '--rm',
                    '--label', 'com.docker.compose.project=oscar-usb-backup',
                    '--label', 'com.docker.compose.service=usb-backup-engine',
                    '--memory=512m', '--pids-limit=256',
                    '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--cap-add', 'DAC_READ_SEARCH',
                    '--cpus=1', '--cpu-shares=128',
                    '--security-opt', 'no-new-privileges', '--user', '999:999', '--entrypoint', 'pg_verifybackup',
                    '--volume', "${pgStageVol}:/pgbackup:ro",
                    $pgImg, '--quiet', '/pgbackup'
                )
                if ($LASTEXITCODE -ne 0) { Fail 'pg_verifybackup check failed.' }

                $pgPackName = "pg-$snapId.tar"
                $pgPackRel = "packs/postgres/$pgPackName"
                $pgTarTmp = Join-Path $pgPacksDir "$pgPackName.tmp"
                $pgTarFinal = Join-Path $pgPacksDir $pgPackName
                $pgTarRc = Invoke-ProcessToFile 'docker' @(
                    'run', '--rm',
                    '--label', 'com.docker.compose.project=oscar-usb-backup',
                    '--label', 'com.docker.compose.service=usb-backup-engine',
                    '--memory=512m', '--pids-limit=256',
                    '--network', 'none', '--read-only', '--cpus=1', '--cpu-shares=128',
                    '--security-opt', 'no-new-privileges', '--user', '0:0', '--entrypoint', 'tar',
                    '-v', "${pgStageVol}:/pgbackup:ro", $img, '-C', '/pgbackup', '-cf', '-', '.'
                ) $pgTarTmp
                if ($pgTarRc -ne 0 -or -not (Test-Path -LiteralPath $pgTarTmp)) { Fail 'Failed streaming PostgreSQL pack onto USB target.' }
                Move-Item -LiteralPath $pgTarTmp -Destination $pgTarFinal -Force
                $pgPackSha = Get-FileSha256Lower $pgTarFinal
                [System.IO.File]::WriteAllText("$pgTarFinal.sha256", "$pgPackSha  $pgPackName`n", $Utf8NoBom)
                [void]$createdUncommittedPacks.Add($pgPackRel)
                Invoke-UsbDocker @('volume', 'rm', '-f', $pgStageVol) 2>$null | Out-Null
                $pgStageVol = $null
            }

            $catalogFile = Join-Path $statePacksDir 'catalog.tsv'
            $fullScanMarkerFile = Join-Path $statePacksDir '.last-full-scan-epoch'
            $incScanMarkerFile = Join-Path $statePacksDir '.last-inc-scan-epoch'
            $catalogSnapFile = Join-Path $statePacksDir '.catalog-snapshot-id'
            $fullScanIntervalSec = 604800L
            if (-not [string]::IsNullOrWhiteSpace($env:OSCAR_USB_FULL_STATE_SCAN_INTERVAL_SECONDS) -and $env:OSCAR_USB_FULL_STATE_SCAN_INTERVAL_SECONDS -match '^[0-9]+$') {
                $fullScanIntervalSec = [long]$env:OSCAR_USB_FULL_STATE_SCAN_INTERVAL_SECONDS
            }
            # A [DateTime] cast of a '...Z' string yields local time, which skews the epoch by the host's UTC offset.
            $scanEpochOrigin = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
            $nowEpochSec = [long][Math]::Floor(([DateTime]::UtcNow - $scanEpochOrigin).TotalSeconds)
            $lastFullEpoch = 0L
            $lastIncEpoch = 0L
            $catalogSnapId = ''
            if (Test-Path -LiteralPath $fullScanMarkerFile -PathType Leaf) {
                $rawF = ([System.IO.File]::ReadAllText($fullScanMarkerFile)).Trim()
                if ($rawF -match '^[0-9]+$') { $lastFullEpoch = [long]$rawF }
            }
            if (Test-Path -LiteralPath $incScanMarkerFile -PathType Leaf) {
                $rawI = ([System.IO.File]::ReadAllText($incScanMarkerFile)).Trim()
                if ($rawI -match '^[0-9]+$') { $lastIncEpoch = [long]$rawI }
            }
            if (Test-Path -LiteralPath $catalogSnapFile -PathType Leaf) {
                $catalogSnapId = ([System.IO.File]::ReadAllText($catalogSnapFile)).Trim()
            }
            $useFastArchiveInc = ($syncMode -ceq 'incremental') `
                -and ($lastFullEpoch -gt 0L) -and ($lastIncEpoch -gt 0L) -and ($fullScanIntervalSec -gt 0L) `
                -and ($nowEpochSec -ge $lastFullEpoch) -and (($nowEpochSec - $lastFullEpoch) -lt $fullScanIntervalSec)
            $sinceEpochSec = if ($lastIncEpoch -gt 120L) { $lastIncEpoch - 120L } else { 0L }
            $sinceUtc = $scanEpochOrigin.AddSeconds($sinceEpochSec)
            $useFastIncrementalState = $useFastArchiveInc `
                -and (Test-Path -LiteralPath $catalogFile -PathType Leaf) `
                -and ((Get-Item -LiteralPath $catalogFile).Length -gt 0) `
                -and (-not [string]::IsNullOrWhiteSpace($prevLiveGzHost)) `
                -and (-not [string]::IsNullOrWhiteSpace($prevPackIdx)) `
                -and ([string]::IsNullOrWhiteSpace($catalogSnapId) -or ($catalogSnapId -ceq $prevSnapId))
            $stateScanKind = if ($useFastIncrementalState) { 'incremental' } else { 'full' }

            # Map UTC date -> currently committed archive pack name from LATEST so unchanged
            # dates reuse their active pack and compacted/modified dates write a new generation
            # pack without overwriting or deleting any pack referenced by LATEST before commit.
            $prevArchivePackByDate = @{}
            if (-not [string]::IsNullOrWhiteSpace($prevPackIdx)) {
                foreach ($pl in [System.IO.File]::ReadAllLines($prevPackIdx)) {
                    if ($pl -match '^[0-9a-f]{64}  packs/archive/(archive-([0-9]{4}-[0-9]{2}-[0-9]{2})(?:-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8})?\.tar)$') {
                        $prevArchivePackByDate[$Matches[2]] = $Matches[1]
                    }
                }
            }

            # 2. Native Windows NTFS Incremental Parquet Pack Sync (Copy-on-Write + .tree signature, ZERO WSL2 9p hops!)
            $packIndexList = New-Object System.Collections.Generic.List[string]
            $packIndexList.Add("$pgPackSha  $pgPackRel")
            $recentArchiveItems = New-Object System.Collections.Generic.List[string]
            $obsRoot = Join-Path $archiveReal 'datasets\observations'
            if (Test-Path -LiteralPath $obsRoot -PathType Container) {
                foreach ($dir in @(Get-ChildItem -LiteralPath $obsRoot -Directory -Filter 'date=*' | Sort-Object Name)) {
                    $base = $dir.Name
                    $dateStr = $base.Substring('date='.Length)
                    if ($dateStr -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' -and ([string]::CompareOrdinal($dateStr, $yesterdayUtc) -lt 0)) {
                        $curPackName = ''
                        if ($prevArchivePackByDate.ContainsKey($dateStr)) {
                            $curPackName = $prevArchivePackByDate[$dateStr]
                        } elseif ([string]::IsNullOrWhiteSpace($prevPackIdx) -and (Test-Path -LiteralPath (Join-Path $archivePacksDir "archive-$dateStr.tar") -PathType Leaf)) {
                            $curPackName = "archive-$dateStr.tar"
                        }
                        $curPackPath = if (-not [string]::IsNullOrWhiteSpace($curPackName)) { Join-Path $archivePacksDir $curPackName } else { '' }
                        if ($useFastArchiveInc -and -not [string]::IsNullOrWhiteSpace($curPackPath) `
                            -and (Test-Path -LiteralPath $curPackPath -PathType Leaf) `
                            -and (Test-Path -LiteralPath "$curPackPath.sha256" -PathType Leaf) `
                            -and (Test-Path -LiteralPath "$curPackPath.tree" -PathType Leaf)) {
                            $dirDirty = ($dir.LastWriteTimeUtc -ge $sinceUtc)
                            # Historical archive days older than 7 days with committed .sha256 + .tree and unchanged
                            # directory mtime short-circuit without enumerating profile=* children on every sync.
                            if (-not $dirDirty -and ([string]::CompareOrdinal($dateStr, $sevenDaysAgoUtc) -ge 0)) {
                                foreach ($subEntry in @(Get-ChildItem -LiteralPath $dir.FullName -Force -ErrorAction SilentlyContinue)) {
                                    if ($subEntry.LastWriteTimeUtc -ge $sinceUtc) {
                                        $dirDirty = $true
                                        break
                                    }
                                }
                            }
                            if (-not $dirDirty) {
                                $cachedSha = ([System.IO.File]::ReadAllText("$curPackPath.sha256").Split(' ')[0]).Trim()
                                if ($cachedSha -match '^[0-9a-f]{64}$') {
                                    $packIndexList.Add("$cachedSha  packs/archive/$curPackName")
                                    continue
                                }
                            }
                        }

                        $partials = @(Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -Filter '*.partial*' -ErrorAction SilentlyContinue)
                        if ($partials.Count -eq 0) {
                            $treeSig = Get-ArchiveDayTreeSignature $dir.FullName
                            $reuseCur = $false
                            $packName = ''
                            $sha = ''
                            if (-not [string]::IsNullOrWhiteSpace($curPackPath) `
                                -and (Test-Path -LiteralPath $curPackPath -PathType Leaf) `
                                -and (Test-Path -LiteralPath "$curPackPath.sha256" -PathType Leaf)) {
                                $existingSha = ([System.IO.File]::ReadAllText("$curPackPath.sha256").Split(' ')[0]).Trim()
                                if ($existingSha -match '^[0-9a-f]{64}$') {
                                    if (Test-Path -LiteralPath "$curPackPath.tree" -PathType Leaf) {
                                        $existingTree = ([System.IO.File]::ReadAllText("$curPackPath.tree")).Trim()
                                        if ($existingTree -ceq $treeSig) {
                                            $packName = $curPackName
                                            $sha = $existingSha
                                            $reuseCur = $true
                                        }
                                    } else {
                                        # Legacy committed packs created before .tree sidecars were introduced:
                                        # if no file under the historical date directory is newer than the committed
                                        # pack, backfill the .tree sidecar lazily instead of re-tarring multi-year history.
                                        $packUtc = (Get-Item -LiteralPath $curPackPath).LastWriteTimeUtc
                                        $legacyDirty = ($dir.LastWriteTimeUtc -gt $packUtc)
                                        if (-not $legacyDirty) {
                                            foreach ($legacyFile in @(Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -ErrorAction SilentlyContinue)) {
                                                if ($legacyFile.LastWriteTimeUtc -gt $packUtc) {
                                                    $legacyDirty = $true
                                                    break
                                                }
                                            }
                                        }
                                        if (-not $legacyDirty) {
                                            [System.IO.File]::WriteAllText("$curPackPath.tree", "$treeSig`n", $Utf8NoBom)
                                            $packName = $curPackName
                                            $sha = $existingSha
                                            $reuseCur = $true
                                        }
                                    }
                                }
                            }
                            if (-not $reuseCur) {
                                $defaultPackName = "archive-$dateStr.tar"
                                $defaultPackPath = Join-Path $archivePacksDir $defaultPackName
                                if ([string]::IsNullOrWhiteSpace($curPackName) -and -not (Test-Path -LiteralPath $defaultPackPath)) {
                                    $packName = $defaultPackName
                                } else {
                                    $packName = "archive-$dateStr-$snapId.tar"
                                }
                                $packPath = Join-Path $archivePacksDir $packName
                                $tmpPack = "$packPath.tmp"
                                if (Test-Path -LiteralPath $tmpPack) { Remove-Item -LiteralPath $tmpPack -Force }
                                & $TarExe -C (Format-TarDirectoryArg $archiveReal) -cf $tmpPack "datasets/observations/$base"
                                if ($LASTEXITCODE -ne 0) { Fail "Failed creating cold archive pack $packName" }
                                Move-Item -LiteralPath $tmpPack -Destination $packPath -Force
                                $sha = Get-FileSha256Lower $packPath
                                [System.IO.File]::WriteAllText("$packPath.sha256", "$sha  $packName`n", $Utf8NoBom)
                                [System.IO.File]::WriteAllText("$packPath.tree", "$treeSig`n", $Utf8NoBom)
                                [void]$createdUncommittedPacks.Add("packs/archive/$packName")
                            }
                            $packIndexList.Add("$sha  packs/archive/$packName")
                        } else {
                            $recentArchiveItems.Add("datasets/observations/$base")
                        }
                    } else {
                        $recentArchiveItems.Add("datasets/observations/$base")
                    }
                }
            }
            if (Test-Path -LiteralPath $archiveReal -PathType Container) {
                foreach ($entry in @(Get-ChildItem -LiteralPath $archiveReal -Force)) {
                    if ($entry.Name -ceq '.oscar-storage-root' -or $entry.Name -ceq 'datasets') { continue }
                    $recentArchiveItems.Add($entry.Name)
                }
                $dsDir = Join-Path $archiveReal 'datasets'
                if (Test-Path -LiteralPath $dsDir -PathType Container) {
                    foreach ($entry in @(Get-ChildItem -LiteralPath $dsDir -Force)) {
                        if ($entry.Name -ceq 'observations') { continue }
                        $recentArchiveItems.Add("datasets/$($entry.Name)")
                    }
                }
            }
            $archiveRecentTar = Join-Path $workDir 'archive-recent.tar'
            if ($recentArchiveItems.Count -gt 0) {
                & $TarExe -C (Format-TarDirectoryArg $archiveReal) -cf $archiveRecentTar @recentArchiveItems
                if ($LASTEXITCODE -ne 0) { Fail 'Failed creating archive-recent.tar' }
            } else {
                [System.IO.File]::WriteAllBytes($archiveRecentTar, (New-Object byte[] 10240))
            }

            # 3. Incremental State Volume Delta + Mutable State + Encrypted Secrets via native WSL2 staging volume (ZERO large 9p mounts!)
            if ($stateScanKind -ceq 'full') {
                $preStateMaint = Invoke-UsbWslMemoryMaintenanceIfRunning -MinHighOrder 64
                if ($preStateMaint -and ($preStateMaint.TimedOut -or $preStateMaint.ExitCode -eq -1)) {
                    $wslTransportUnhealthy = $true
                    Fail "WSL 2 memory maintenance failed/timed out before full state volume scan (exit=$($preStateMaint.ExitCode), timedOut=$($preStateMaint.TimedOut); WSL vmbus channel may be wedged)."
                }
                $ranHeavyWslBackup = $true
            }
            $stateStageVol = "oscar_usb_statestage_$randHex"
            Invoke-UsbDocker @('volume', 'create', '--label', 'com.oscar.ephemeral=usb-stage', $stateStageVol) | Out-Null
            if ($LASTEXITCODE -ne 0) { Fail "Failed creating state staging volume $stateStageVol (exit $LASTEXITCODE)." }
            $winStageIn = Join-Path $env:TEMP "oscar-usb-in-$randHex"
            $winStageOut = Join-Path $env:TEMP "oscar-usb-out-$randHex"
            New-Item -ItemType Directory -Path $winStageIn, $winStageOut -Force | Out-Null

            if (Test-Path -LiteralPath $catalogFile) {
                Copy-Item -LiteralPath $catalogFile -Destination (Join-Path $winStageIn 'catalog.tsv') -Force
            } else {
                [System.IO.File]::WriteAllBytes((Join-Path $winStageIn 'catalog.tsv'), [byte[]]@())
            }
            if ($useFastIncrementalState) {
                Copy-Item -LiteralPath $prevLiveGzHost -Destination (Join-Path $winStageIn 'prev-live-immutable-paths.txt.gz') -Force
                [System.IO.File]::WriteAllText((Join-Path $winStageIn 'inc-since-epoch.txt'), "$sinceEpochSec`n", $Utf8NoBom)
            }
            Protect-OscarSecretPath -Path $winStageIn -DockerUsersAccess 'None'
            Copy-Item -LiteralPath $keyPath -Destination (Join-Path $winStageIn 'backup-key.txt') -Force
            $depStageDir = Join-Path $winStageIn 'deployment'
            New-Item -ItemType Directory -Path (Join-Path $depStageDir 'secrets'), (Join-Path $depStageDir 'tls') -Force | Out-Null
            Protect-OscarSecretPath -Path $depStageDir -DockerUsersAccess 'None'
            Copy-Item -LiteralPath (Join-Path $ScriptRoot '.env') -Destination (Join-Path $depStageDir '.env') -Force
            foreach ($s in @('oscar-admin-password.txt', 'oscar-db-password.txt', 'postgres-bootstrap-password.txt')) {
                Copy-Item -LiteralPath (Join-Path $ScriptRoot "secrets\$s") -Destination (Join-Path $depStageDir "secrets\$s") -Force
            }
            foreach ($t in @('server.crt', 'server.key')) {
                Copy-Item -LiteralPath (Join-Path $ScriptRoot "tls\$t") -Destination (Join-Path $depStageDir "tls\$t") -Force
            }
            foreach ($optTls in @('local-ca.crt', 'local-ca.key')) {
                $optTlsSrc = Join-Path $ScriptRoot "tls\$optTls"
                if (Test-Path -LiteralPath $optTlsSrc -PathType Leaf) {
                    Copy-Item -LiteralPath $optTlsSrc -Destination (Join-Path $depStageDir "tls\$optTls") -Force
                }
            }
            foreach ($relC in @('.dockerignore', '.env.example', 'DEPLOYMENT.md', 'QUICKSTART.md', 'compose.yaml', 'compose.tunnel.yaml',
                'oscar.sh', 'oscar.bat', 'oscar-setup.sh', 'oscar-setup.ps1', 'oscar-storage.sh', 'oscar-storage.ps1',
                'oscar-usb-backup.sh', 'oscar-usb-backup.ps1', 'oscar-usb-backup-engine.sh',
                'oscar-windows-runtime.ps1', 'oscar-migrate-wsl.ps1', 'oscar-maintenance-gui.ps1',
                'oscar-host-admin.ps1', 'oscar-host-health.ps1', 'oscar-sandbox.ps1', 'oscar-update.ps1', 'verify-bundle.ps1',
                'configure-ubuntu-host.sh', 'configure-windows-host.ps1', 'validate-storage-archive.sh')) {
                $srcRel = Join-Path $ScriptRoot $relC
                if (Test-Path -LiteralPath $srcRel -PathType Leaf) {
                    Copy-Item -LiteralPath $srcRel -Destination (Join-Path $depStageDir $relC) -Force
                }
            }
            $raDir = Join-Path (Split-Path -Parent $archiveReal) 'remote-access'
            if (Test-Path -LiteralPath (Join-Path $raDir 'tunnel.env')) {
                $raStage = Join-Path $winStageIn 'remote-access-src'
                New-Item -ItemType Directory -Path $raStage -Force | Out-Null
                Copy-Item -LiteralPath (Join-Path $raDir 'tunnel.env') -Destination (Join-Path $raStage 'tunnel.env') -Force
                if (Test-Path -LiteralPath (Join-Path $raDir 'tunnel-auth-key.txt')) {
                    Copy-Item -LiteralPath (Join-Path $raDir 'tunnel-auth-key.txt') -Destination (Join-Path $raStage 'tunnel-auth-key.txt') -Force
                }
                $tsStateNode = Join-Path (Join-Path (Join-Path $raDir 'state') 'node') 'tailscaled.state'
                $tsStateFlat = Join-Path (Join-Path $raDir 'state') 'tailscaled.state'
                if (Test-Path -LiteralPath $tsStateNode -PathType Leaf) {
                    Copy-Item -LiteralPath $tsStateNode -Destination (Join-Path $raStage 'tailscaled.state') -Force
                } elseif (Test-Path -LiteralPath $tsStateFlat -PathType Leaf) {
                    Copy-Item -LiteralPath $tsStateFlat -Destination (Join-Path $raStage 'tailscaled.state') -Force
                }
            }

            $stateScript = @'
set -Eeuo pipefail
mkdir -p /stage/out /stage/work
export TMPDIR=/stage/work
IMMUTABLE_ROOTS=("files/dailyfiles" "files/.dailyfile-journal/segments" "files/videos/retained-media/v1/events" "files/videos/retained-media/v2/events" "files/ocr/crops" "files/adjudication" "files/reports" "extensions/maps-storage")
if [[ -f /stage/inc-since-epoch.txt && -s /stage/prev-live-immutable-paths.txt.gz && -s /stage/catalog.tsv ]]; then
    since_epoch=$(tr -d '[:space:]' </stage/inc-since-epoch.txt)
    touch -d "@$since_epoch" /stage/work/since.marker
    cur_ym=$(date -u +%Y/%m)
    prev_ym=$(date -u -d '35 days ago' +%Y/%m 2>/dev/null || printf '%s' "$cur_ym")
    : >/stage/work/recent.tsv
    for rel_root in "${IMMUTABLE_ROOTS[@]}"; do
        if [[ -d "/state/$rel_root" ]]; then
            (
                cd /state
                prune_paths=()
                find_prune=()
                shopt -s nullglob
                for yr_dir in "$rel_root"/[0-9][0-9][0-9][0-9]; do
                    [[ -d $yr_dir && ! -L $yr_dir ]] || continue
                    yr="${yr_dir##*/}"
                    for mm_dir in "$yr_dir"/[0-9][0-9]; do
                        [[ -d $mm_dir && ! -L $mm_dir ]] || continue
                        mm="${mm_dir##*/}"
                        [[ $mm =~ ^(0[1-9]|1[0-2])$ ]] || continue
                        ym="${yr}/${mm}"
                        if [[ "$ym" < "$prev_ym" && /stage/work/since.marker -nt "$mm_dir" ]]; then
                            prune_paths+=("${rel_root}/${yr}/${mm}")
                        fi
                    done
                done
                shopt -u nullglob
                if ((${#prune_paths[@]} > 0)); then
                    find_prune+=(\()
                    first_p=true
                    for p in "${prune_paths[@]}"; do
                        $first_p || find_prune+=(-o)
                        first_p=false
                        find_prune+=(-path "$p")
                    done
                    find_prune+=(\) -prune -o)
                fi
                find "$rel_root" -ignore_readdir_race "${find_prune[@]}" -type f \
                    -newer /stage/work/since.marker \
                    -printf '%p\t%s\t%Ts\n' 2>/dev/null || true
            ) >>/stage/work/recent.tsv || true
        fi
    done
    if [[ ! -s /stage/work/recent.tsv ]]; then
        cp -f /stage/prev-live-immutable-paths.txt.gz /stage/out/live-immutable-paths.txt.gz
        cp -f /stage/catalog.tsv /stage/out/kept.tsv
        wc -l </stage/catalog.tsv | tr -d '[:space:]' >/stage/out/imm-count.txt
    else
        awk -F'\t' -v OFS='\t' -v delta_out="/stage/work/delta.paths" -v new_only_out="/stage/work/new_only.paths" -v kept_out="/stage/out/kept.tsv" '
            FILENAME == ARGV[1] { rec_size[$1]=$2; rec_mtime[$1]=$3; rec_present[$1]=1; next }
            {
                p=$1; sz=$2; mt=$3; pk=$4
                if (p in rec_present) {
                    if (rec_size[p]==sz && rec_mtime[p]==mt) {
                        print p, sz, mt, pk > kept_out
                    } else {
                        print p > delta_out
                        print p, rec_size[p], rec_mtime[p], "__NEW_PACK__" > kept_out
                    }
                    delete rec_present[p]
                } else {
                    print p, sz, mt, pk > kept_out
                }
            }
            END {
                for (p in rec_present) {
                    print p > delta_out
                    print p > new_only_out
                    print p, rec_size[p], rec_mtime[p], "__NEW_PACK__" > kept_out
                }
            }
        ' /stage/work/recent.tsv /stage/catalog.tsv
        [[ -f /stage/work/delta.paths ]] || : >/stage/work/delta.paths
        [[ -f /stage/work/new_only.paths ]] || : >/stage/work/new_only.paths
        [[ -f /stage/out/kept.tsv ]] || : >/stage/out/kept.tsv
        if [[ -s /stage/work/new_only.paths ]]; then
            { cat /stage/prev-live-immutable-paths.txt.gz; gzip -1 </stage/work/new_only.paths; } >/stage/out/live-immutable-paths.txt.gz
        else
            cp -f /stage/prev-live-immutable-paths.txt.gz /stage/out/live-immutable-paths.txt.gz
        fi
        wc -l </stage/out/kept.tsv | tr -d '[:space:]' >/stage/out/imm-count.txt
        if [[ -s /stage/work/delta.paths ]]; then
            (cd /state && tar --ignore-failed-read --warning=no-file-changed --warning=no-file-removed -cf /stage/out/new-state-pack.tar --files-from /stage/work/delta.paths) || {
                rc=$?; ((rc <= 1)) || exit "$rc"
            }
            printf '1\n' >/stage/out/has-new-pack.txt
        fi
    fi
    rm -f -- /stage/work/recent.tsv /stage/work/since.marker /stage/work/delta.paths /stage/work/new_only.paths
else
    : >/stage/work/live.tsv
    for rel_root in "${IMMUTABLE_ROOTS[@]}"; do
        if [[ -d "/state/$rel_root" ]]; then
            (cd /state && find "$rel_root" -ignore_readdir_race -type f -printf '%p\t%s\t%Ts\n' 2>/dev/null) >>/stage/work/live.tsv || true
        fi
    done
    cut -f1 /stage/work/live.tsv | gzip -1 >/stage/out/live-immutable-paths.txt.gz
    wc -l </stage/work/live.tsv | tr -d '[:space:]' >/stage/out/imm-count.txt

    awk -F'\t' -v OFS='\t' -v delta_out="/stage/work/delta.paths" -v kept_out="/stage/out/kept.tsv" '
        FILENAME == ARGV[1] { cat_size[$1]=$2; cat_mtime[$1]=$3; cat_pack[$1]=$4; next }
        {
            p=$1; sz=$2; mt=$3
            if ((p in cat_pack) && cat_size[p]==sz && cat_mtime[p]==mt) {
                print p, sz, mt, cat_pack[p] > kept_out
            } else {
                print p > delta_out
                print p, sz, mt, "__NEW_PACK__" > kept_out
            }
        }
    ' /stage/catalog.tsv /stage/work/live.tsv
    rm -f -- /stage/work/live.tsv
    [[ -f /stage/work/delta.paths ]] || : >/stage/work/delta.paths
    [[ -f /stage/out/kept.tsv ]] || : >/stage/out/kept.tsv
    if [[ -s /stage/work/delta.paths ]]; then
        (cd /state && tar --ignore-failed-read --warning=no-file-changed --warning=no-file-removed -cf /stage/out/new-state-pack.tar --files-from /stage/work/delta.paths) || {
            rc=$?; ((rc <= 1)) || exit "$rc"
        }
        printf '1\n' >/stage/out/has-new-pack.txt
    fi
    rm -f -- /stage/work/delta.paths
fi
(
    cd /state
    tar --ignore-failed-read --warning=no-file-changed --warning=no-file-removed \
        --exclude='./archive' --exclude='./backups' --exclude='./duckdb-tmp' \
        --exclude='./lib' --exclude='./web' --exclude='./rules' --exclude='./models' \
        --exclude='./documentation' --exclude='./trusted_certificates' --exclude='./config' \
        --exclude='./logback.xml' --exclude='./.cache' --exclude='./.javacpp' --exclude='./logs' \
        --exclude='./.moduledata/usb-backup-control' \
        --exclude='./.moduledata/host-admin-control' \
        --exclude='./.moduledata/sandbox-control' \
        --exclude='./.moduledata/update-control' \
        --exclude='./files/videos/clips' --exclude='./files/videos/streams' \
        --exclude='./files/dailyfiles' --exclude='./files/.dailyfile-journal/segments' \
        --exclude='./files/videos/retained-media/v1/events' \
        --exclude='./files/videos/retained-media/v1/catalog-queue' \
        --exclude='./files/videos/retained-media/v1/pressure-queue' \
        --exclude='./files/videos/retained-media/v1/deletion-index' \
        --exclude='./files/videos/retained-media/v1/retention-processed-index' \
        --exclude='./files/videos/retained-media/v2/events' \
        --exclude='./files/videos/retained-media/v2/catalog-queue' \
        --exclude='./files/videos/retained-media/v2/pressure-queue' \
        --exclude='./files/videos/retained-media/v2/deletion-index' \
        --exclude='./files/videos/retained-media/v2/retention-processed-index' \
        --exclude='./files/ocr/crops' --exclude='./files/adjudication' --exclude='./files/reports' --exclude='./extensions/maps-storage' \
        -cf /stage/out/mutable-state.tar .
) || { mrc=$?; ((mrc <= 1)) || exit "$mrc"; }

mkdir -p /tmp/work/sec/secrets /tmp/work/sec/tls
cp -f /stage/deployment/.env /tmp/work/sec/.env
cp -f /stage/backup-key.txt /tmp/work/sec/secrets/backup-key.txt
for s in oscar-admin-password.txt oscar-db-password.txt postgres-bootstrap-password.txt; do
    cp -f "/stage/deployment/secrets/$s" "/tmp/work/sec/secrets/$s"
done
cp -f /stage/deployment/tls/server.crt /stage/deployment/tls/server.key /tmp/work/sec/tls/
[[ -f /stage/deployment/tls/local-ca.crt && ! -L /stage/deployment/tls/local-ca.crt ]] && cp -f /stage/deployment/tls/local-ca.crt /tmp/work/sec/tls/local-ca.crt || true
[[ -f /stage/deployment/tls/local-ca.key && ! -L /stage/deployment/tls/local-ca.key ]] && cp -f /stage/deployment/tls/local-ca.key /tmp/work/sec/tls/local-ca.key || true
if [[ -d /stage/remote-access-src && -f /stage/remote-access-src/tunnel.env && ! -L /stage/remote-access-src/tunnel.env ]]; then
    mkdir -p /tmp/work/sec/remote-access
    cp -f /stage/remote-access-src/tunnel.env /tmp/work/sec/remote-access/tunnel.env
    [[ -f /stage/remote-access-src/tunnel-auth-key.txt && ! -L /stage/remote-access-src/tunnel-auth-key.txt ]] && cp -f /stage/remote-access-src/tunnel-auth-key.txt /tmp/work/sec/remote-access/tunnel-auth-key.txt || true
    [[ -f /stage/remote-access-src/tailscaled.state && ! -L /stage/remote-access-src/tailscaled.state ]] && cp -f /stage/remote-access-src/tailscaled.state /tmp/work/sec/remote-access/tailscaled.state || true
fi
tar -C /tmp/work/sec -czf /tmp/work/sec.tar.gz .
openssl enc -aes-256-cbc -pbkdf2 -salt -pass file:/stage/backup-key.txt -in /tmp/work/sec.tar.gz -out /stage/out/deployment-secrets.tar.gz.enc

rel_files=()
for c in .dockerignore .env.example DEPLOYMENT.md QUICKSTART.md compose.yaml compose.tunnel.yaml \
    oscar.sh oscar.bat oscar-setup.sh oscar-setup.ps1 oscar-storage.sh oscar-storage.ps1 \
    oscar-usb-backup.sh oscar-usb-backup.ps1 oscar-usb-backup-engine.sh \
    oscar-windows-runtime.ps1 oscar-migrate-wsl.ps1 oscar-maintenance-gui.ps1 \
    oscar-host-admin.ps1 oscar-host-health.ps1 oscar-sandbox.ps1 oscar-update.ps1 verify-bundle.ps1 \
    configure-ubuntu-host.sh configure-windows-host.ps1 validate-storage-archive.sh; do
    [[ -f "/stage/deployment/$c" ]] && rel_files+=("$c")
done
tar -C /stage/deployment -czf /stage/out/release-config.tar.gz "${rel_files[@]}"
meta_items=(live-immutable-paths.txt.gz imm-count.txt kept.tsv deployment-secrets.tar.gz.enc release-config.tar.gz)
[[ -f /stage/out/has-new-pack.txt ]] && meta_items+=(has-new-pack.txt)
tar --format=ustar -C /stage/out -cf /stage/out/meta.tar "${meta_items[@]}"
'@
            [System.IO.File]::WriteAllText((Join-Path $winStageIn 'run.sh'), $stateScript.Replace("`r`n", "`n"), $Utf8NoBom)
            $seedRc = Invoke-ProcessPipeline @($TarExe, 'docker') @(
                @('-C', (Format-TarDirectoryArg $winStageIn), '-cf', '-', '.'),
                @(
                    'run', '--rm',
                    '--label', 'com.docker.compose.project=oscar-usb-backup',
                    '--label', 'com.docker.compose.service=usb-backup-engine',
                    '--memory=512m', '--pids-limit=256',
                    '-i', '--network', 'none', '--user', '0:0',
                    '-v', "${stateStageVol}:/stage", '--entrypoint', 'tar',
                    $img, '-C', '/stage', '-xf', '-'
                )
            )
            if ($seedRc -ne 0) { Fail 'Failed seeding state catalog into staging volume.' }

            $dockerArgs = @(
                'run', '--rm',
                '--label', 'com.docker.compose.project=oscar-usb-backup',
                '--label', 'com.docker.compose.service=usb-backup-engine',
                '--memory=512m', '--pids-limit=256',
                '--network', 'none', '--read-only', '--security-opt', 'no-new-privileges',
                '--cpus=1', '--cpu-shares=128',
                '--tmpfs', '/tmp:rw,noexec,nosuid,nodev,size=1024m',
                '--user', '0:0', '--entrypoint', 'bash',
                '--volume', 'oscar_oscar_state:/state:ro',
                '--volume', "${stateStageVol}:/stage",
                $img, '/stage/run.sh'
            )
            Invoke-UsbDocker $dockerArgs
            if ($LASTEXITCODE -ne 0) { Fail 'Container state delta capture failed.' }

            $copyHolderCid = ([string](Invoke-UsbDocker @('create', '--label', 'com.docker.compose.project=oscar-usb-backup', '--label', 'com.docker.compose.service=usb-backup-engine', '--network', 'none', '-v', "${stateStageVol}:/stage:ro", $img))).Trim()
            if ([string]::IsNullOrWhiteSpace($copyHolderCid)) { Fail 'Failed creating staging copy container.' }
            try {
                $metaTarHost = Join-Path $winStageOut 'meta.tar'
                Invoke-UsbDocker @('cp', "${copyHolderCid}:/stage/out/meta.tar", $metaTarHost)
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $metaTarHost)) { Fail 'Failed copying state metadata archive onto host.' }
                & $TarExe -C (Format-TarDirectoryArg $winStageOut) -xf $metaTarHost
                if ($LASTEXITCODE -ne 0) { Fail 'Failed extracting state metadata archive on host.' }
                Remove-Item -LiteralPath $metaTarHost -Force -ErrorAction SilentlyContinue

                $mutTarDest = Join-Path $workDir 'mutable-state.tar'
                Invoke-UsbDocker @('cp', "${copyHolderCid}:/stage/out/mutable-state.tar", $mutTarDest)
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $mutTarDest)) { Fail 'Failed copying mutable-state.tar onto USB target.' }

                $keptContent = [System.IO.File]::ReadAllText((Join-Path $winStageOut 'kept.tsv'))
                if (Test-Path -LiteralPath (Join-Path $winStageOut 'has-new-pack.txt')) {
                    $existingToday = @(Get-ChildItem -LiteralPath $statePacksDir -File -Filter "pack-$todayUtc-*.tar" -ErrorAction SilentlyContinue | Sort-Object Name)
                    $nextSeq = 1
                    if ($existingToday.Count -gt 0 -and $existingToday[-1].Name -match '^pack-[0-9-]+-([0-9]{6})\.tar$') {
                        $nextSeq = [int]$Matches[1] + 1
                    }
                    $newPackName = ('pack-{0}-{1:D6}.tar' -f $todayUtc, $nextSeq)
                    $newPackDest = Join-Path $statePacksDir $newPackName
                    $newPackTmp = "$newPackDest.tmp"
                    if (Test-Path -LiteralPath $newPackTmp) { Remove-Item -LiteralPath $newPackTmp -Force }
                    Invoke-UsbDocker @('cp', "${copyHolderCid}:/stage/out/new-state-pack.tar", $newPackTmp)
                    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $newPackTmp)) { Fail 'Failed copying new-state-pack.tar onto USB target.' }
                    Move-Item -LiteralPath $newPackTmp -Destination $newPackDest -Force
                    $npSha = Get-FileSha256Lower $newPackDest
                    [System.IO.File]::WriteAllText("$newPackDest.sha256", "$npSha  $newPackName`n", $Utf8NoBom)
                    [void]$createdUncommittedPacks.Add("packs/state/$newPackName")
                    $keptContent = $keptContent.Replace('__NEW_PACK__', $newPackName)
                }
            } finally {
                Invoke-UsbDocker @('rm', '-f', $copyHolderCid) 2>$null | Out-Null
            }
            Invoke-UsbDocker @('volume', 'rm', '-f', $stateStageVol) 2>$null | Out-Null
            $stateStageVol = $null

            # Stage updated state catalog; never mutate live catalog.tsv or delete any unreferenced
            # packs before the candidate snapshot passes verification and LATEST commits atomically.
            $stagedCatalogPath = Join-Path $statePacksDir ".staged-$snapId-catalog.tsv"
            [System.IO.File]::WriteAllText($stagedCatalogPath, $keptContent, $Utf8NoBom)

            $refSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
            foreach ($line in [System.IO.File]::ReadAllLines($stagedCatalogPath)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $cols = $line.Split("`t")
                if ($cols.Count -ge 4) { [void]$refSet.Add($cols[3].Trim()) }
            }
            foreach ($sp in @(Get-ChildItem -LiteralPath $statePacksDir -File -Filter 'pack-*.tar' -ErrorAction SilentlyContinue | Sort-Object Name)) {
                if ($refSet.Contains($sp.Name)) {
                    $shaFile = "$($sp.FullName).sha256"
                    if (-not (Test-Path -LiteralPath $shaFile)) {
                        $s = Get-FileSha256Lower $sp.FullName
                        [System.IO.File]::WriteAllText($shaFile, "$s  $($sp.Name)`n", $Utf8NoBom)
                    }
                    $spSha = ([System.IO.File]::ReadAllText($shaFile).Split(' ')[0]).Trim()
                    $packIndexList.Add("$spSha  packs/state/$($sp.Name)")
                }
            }

            foreach ($fname in @('live-immutable-paths.txt.gz', 'deployment-secrets.tar.gz.enc', 'release-config.tar.gz')) {
                Move-Item -LiteralPath (Join-Path $winStageOut $fname) -Destination (Join-Path $workDir $fname) -Force
            }
            $immCount = [int]([System.IO.File]::ReadAllText((Join-Path $winStageOut 'imm-count.txt')).Trim())

            $sortedPackIndex = @($packIndexList | Sort-Object { $_.Substring(66) })
            $packIndexBody = if ($sortedPackIndex.Count -gt 0) { ($sortedPackIndex -join "`n") + "`n" } else { '' }
            [System.IO.File]::WriteAllText((Join-Path $workDir 'pack-index.txt'), $packIndexBody, $Utf8NoBom)

            $archPackCount = @($sortedPackIndex | Where-Object { $_ -like '*  packs/archive/*' }).Count
            $stPackCount = @($sortedPackIndex | Where-Object { $_ -like '*  packs/state/*' }).Count
            $epochJson = @"
{
  "format": "oscar-usb-incremental-backup",
  "version": 1,
  "backupEpochId": "$epochId",
  "snapshotId": "$snapId",
  "deploymentId": "$depId",
  "oscarVersion": "$ver",
  "backupMode": "$($cfg.mode)",
  "createdAt": "$tsIso",
  "postgresLsn": "$lsn",
  "postgresPack": "$pgPackRel",
  "stateScanMode": "$stateScanKind",
  "archivePackCount": $archPackCount,
  "statePackCount": $stPackCount,
  "immutableStateFileCount": $immCount
}
"@.Replace("`r`n", "`n") + "`n"
            [System.IO.File]::WriteAllText((Join-Path $workDir 'epoch.json'), $epochJson, $Utf8NoBom)

            # 4. Native SHA256SUMS + HMAC-SHA256 -> Pre-Commit Verification -> Atomic LATEST Commit -> Post-Commit GC
            $sumLines = New-Object System.Collections.Generic.List[string]
            foreach ($f in @(Get-ChildItem -LiteralPath $workDir -File | Where-Object { $_.Name -cnotin @('SHA256SUMS', 'SHA256SUMS.hmac', 'VERIFIED') } | Sort-Object Name)) {
                $h = Get-FileSha256Lower $f.FullName
                $sumLines.Add("$h  ./$($f.Name)")
            }
            $sumsPath = Join-Path $workDir 'SHA256SUMS'
            [System.IO.File]::WriteAllText($sumsPath, (($sumLines -join "`n") + "`n"), $Utf8NoBom)
            $sumsMac = Get-HmacBase64 ([System.IO.File]::ReadAllBytes($sumsPath)) $keyPath
            [System.IO.File]::WriteAllText((Join-Path $workDir 'SHA256SUMS.hmac'), "$sumsMac`n", $Utf8NoBom)

            # Verify staged snapshot BEFORE moving, stamping VERIFIED, advancing LATEST, or deleting any previous snapshot/packs.
            Test-UsbSnapshotPayload -BackupRoot $backupRoot -SnapId $snapId -SnapDir $workDir -KeyFull $keyPath

            $finalSnapDir = Join-Path $snapshotsDir $snapId
            Move-Item -LiteralPath $workDir -Destination $finalSnapDir -Force
            [System.IO.File]::WriteAllText((Join-Path $finalSnapDir 'VERIFIED'), "verified_at=$tsIso`nsnapshot_id=$snapId`n", $Utf8NoBom)

            $latestBody = "format=oscar-usb-latest`nversion=1`nsnapshot_id=$snapId`n"
            $latestMac = Get-HmacBase64 ($Utf8NoBom.GetBytes($latestBody)) $keyPath
            $latestTmp = Join-Path $backupRoot ".LATEST.tmp.$randHex"
            [System.IO.File]::WriteAllText($latestTmp, "${latestBody}hmac_sha256=$latestMac`n", $Utf8NoBom)
            Move-Item -LiteralPath $latestTmp -Destination (Join-Path $backupRoot 'LATEST') -Force

            # Confirm LATEST pointer readback matches expected snapshot and HMAC before committing catalog or running GC
            $readBackLatest = ([System.IO.File]::ReadAllText((Join-Path $backupRoot 'LATEST'))).Replace("`r`n", "`n")
            $rbLines = @($readBackLatest -split "`n" | Where-Object { $_ -ne '' })
            $rbSnap = Get-EnvFileValue (Join-Path $backupRoot 'LATEST') 'snapshot_id' ''
            $rbMac = Get-EnvFileValue (Join-Path $backupRoot 'LATEST') 'hmac_sha256' ''
            $rbCheckMac = if ($rbLines.Count -ge 4) { Get-HmacBase64 ($Utf8NoBom.GetBytes(($rbLines[0..2] -join "`n") + "`n")) $keyPath } else { '' }
            if ($rbSnap -cne $snapId -or $rbMac -cne $rbCheckMac) {
                Fail "Post-write LATEST pointer verification failed for $snapId; aborting post-commit GC."
            }
            $committed = $true

            # Commit staged catalog and scan watermarks strictly after LATEST is committed
            Move-Item -LiteralPath $stagedCatalogPath -Destination $catalogFile -Force
            $stagedCatalogPath = ''
            [System.IO.File]::WriteAllText($incScanMarkerFile, "$nowEpochSec`n", $Utf8NoBom)
            if (-not $useFastIncrementalState) {
                [System.IO.File]::WriteAllText($fullScanMarkerFile, "$nowEpochSec`n", $Utf8NoBom)
            }
            [System.IO.File]::WriteAllText($catalogSnapFile, "$snapId`n", $Utf8NoBom)
            Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId $snapId -Passed $true -Mode 'sync' -Message "Snapshot $snapId passed pre-commit HMAC, SHA-256, secret decryption, and pg_verifybackup checks."

            # Post-commit GC: prune prior snapshots, stale .partial dirs, and unreferenced PG/archive/state packs
            $committedPackRelSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
            foreach ($pl in [System.IO.File]::ReadAllLines((Join-Path $finalSnapDir 'pack-index.txt'))) {
                if ($pl -match '^[0-9a-f]{64}  (.+)$') {
                    [void]$committedPackRelSet.Add($Matches[1])
                }
            }
            foreach ($oldDir in @(Get-ChildItem -LiteralPath $snapshotsDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -cne $snapId })) {
                Remove-Item -LiteralPath $oldDir.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (Test-Path -LiteralPath $pgPacksDir -PathType Container) {
                foreach ($oldPg in @(Get-ChildItem -LiteralPath $pgPacksDir -File -Filter 'pg-*.tar' -ErrorAction SilentlyContinue)) {
                    if (-not $committedPackRelSet.Contains("packs/postgres/$($oldPg.Name)")) {
                        Remove-Item -LiteralPath $oldPg.FullName -Force -ErrorAction SilentlyContinue
                        Remove-Item -LiteralPath "$($oldPg.FullName).sha256" -Force -ErrorAction SilentlyContinue
                    }
                }
                foreach ($tmpPg in @(Get-ChildItem -LiteralPath $pgPacksDir -File -Filter '*.tmp' -ErrorAction SilentlyContinue)) {
                    Remove-Item -LiteralPath $tmpPg.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            if (Test-Path -LiteralPath $archivePacksDir -PathType Container) {
                foreach ($oldArch in @(Get-ChildItem -LiteralPath $archivePacksDir -File -Filter 'archive-*.tar' -ErrorAction SilentlyContinue)) {
                    if (-not $committedPackRelSet.Contains("packs/archive/$($oldArch.Name)")) {
                        Remove-Item -LiteralPath $oldArch.FullName -Force -ErrorAction SilentlyContinue
                        Remove-Item -LiteralPath "$($oldArch.FullName).sha256" -Force -ErrorAction SilentlyContinue
                        Remove-Item -LiteralPath "$($oldArch.FullName).tree" -Force -ErrorAction SilentlyContinue
                    }
                }
                foreach ($tmpArch in @(Get-ChildItem -LiteralPath $archivePacksDir -File -Filter '*.tmp' -ErrorAction SilentlyContinue)) {
                    Remove-Item -LiteralPath $tmpArch.FullName -Force -ErrorAction SilentlyContinue
                }
            }
            if (Test-Path -LiteralPath $statePacksDir -PathType Container) {
                foreach ($oldSt in @(Get-ChildItem -LiteralPath $statePacksDir -File -Filter 'pack-*.tar' -ErrorAction SilentlyContinue)) {
                    if (-not $committedPackRelSet.Contains("packs/state/$($oldSt.Name)")) {
                        Remove-Item -LiteralPath $oldSt.FullName -Force -ErrorAction SilentlyContinue
                        Remove-Item -LiteralPath "$($oldSt.FullName).sha256" -Force -ErrorAction SilentlyContinue
                    }
                }
                foreach ($tmpSt in @(Get-ChildItem -LiteralPath $statePacksDir -File -Filter '*.tmp' -ErrorAction SilentlyContinue)) {
                    Remove-Item -LiteralPath $tmpSt.FullName -Force -ErrorAction SilentlyContinue
                }
                foreach ($staleStaged in @(Get-ChildItem -LiteralPath $statePacksDir -File -Filter '.staged-*' -ErrorAction SilentlyContinue)) {
                    Remove-Item -LiteralPath $staleStaged.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        } finally {
            if ($quiesce) {
                try {
                    Invoke-Compose @('up', '--detach', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '240', 'oscar', 'gateway') -TimeoutMs 300000 -AllowFailure
                } catch {}
            }
        }
        $dtLabel = if ($quiesce) { 'brief quiesce' } else { '0s - remained online' }
        Write-Host "Incremental backup sync COMPLETE: snapshot=$snapId (portal downtime: $dtLabel)" -ForegroundColor Green
    } finally {
        try {
            if (-not $committed -and -not [string]::IsNullOrWhiteSpace($backupRoot) -and -not [string]::IsNullOrWhiteSpace($snapId)) {
                $curLatestPath = Join-Path $backupRoot 'LATEST'
                $curLatestSnap = if (Test-Path -LiteralPath $curLatestPath -PathType Leaf) { Get-EnvFileValue $curLatestPath 'snapshot_id' '' } else { '' }
                if ($curLatestSnap -cne $snapId) {
                    if (-not [string]::IsNullOrWhiteSpace($workDir) -and (Test-Path -LiteralPath $workDir)) {
                        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    if (-not [string]::IsNullOrWhiteSpace($finalSnapDir) -and (Test-Path -LiteralPath $finalSnapDir)) {
                        Remove-Item -LiteralPath $finalSnapDir -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    if (-not [string]::IsNullOrWhiteSpace($stagedCatalogPath) -and (Test-Path -LiteralPath $stagedCatalogPath)) {
                        Remove-Item -LiteralPath $stagedCatalogPath -Force -ErrorAction SilentlyContinue
                    }
                    $latestRefSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
                    if (-not [string]::IsNullOrWhiteSpace($curLatestSnap)) {
                        $curLatestIdx = Join-Path $backupRoot "snapshots\$curLatestSnap\pack-index.txt"
                        if (Test-Path -LiteralPath $curLatestIdx -PathType Leaf) {
                            foreach ($li in [System.IO.File]::ReadAllLines($curLatestIdx)) {
                                if ($li -match '^[0-9a-f]{64}  (.+)$') { [void]$latestRefSet.Add($Matches[1]) }
                            }
                        }
                    }
                    foreach ($relCreated in $createdUncommittedPacks) {
                        if (-not $latestRefSet.Contains($relCreated)) {
                            $fullCreated = Join-Path $backupRoot ($relCreated -replace '/', '\')
                            Remove-Item -LiteralPath $fullCreated -Force -ErrorAction SilentlyContinue
                            Remove-Item -LiteralPath "$fullCreated.sha256" -Force -ErrorAction SilentlyContinue
                            Remove-Item -LiteralPath "$fullCreated.tree" -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
            }
        } catch {}
        try {
            if ($pgStageVol) {
                $rmPgRes = Invoke-UsbDockerBounded -DockerArgs @('volume', 'rm', '-f', $pgStageVol) -TimeoutMs 30000
                if ($rmPgRes -and ($rmPgRes.TimedOut -or $rmPgRes.ExitCode -eq -1)) { $wslTransportUnhealthy = $true }
            }
        } catch {}
        try {
            if ($stateStageVol) {
                $rmStRes = Invoke-UsbDockerBounded -DockerArgs @('volume', 'rm', '-f', $stateStageVol) -TimeoutMs 30000
                if ($rmStRes -and ($rmStRes.TimedOut -or $rmStRes.ExitCode -eq -1)) { $wslTransportUnhealthy = $true }
            }
        } catch {}
        try {
            if ($ranHeavyWslBackup -and -not $wslTransportUnhealthy) {
                [void](Invoke-UsbWslMemoryMaintenanceIfRunning -MinHighOrder 32)
            }
        } catch {}
        try { if ($winStageIn) { Remove-Item -LiteralPath $winStageIn -Recurse -Force -ErrorAction SilentlyContinue } } catch {}
        try { if ($winStageOut) { Remove-Item -LiteralPath $winStageOut -Recurse -Force -ErrorAction SilentlyContinue } } catch {}
        $lockStream.Dispose()
    }
    Write-AgentStatusJson $null
}

function Invoke-Eject([string[]]$Tokens) {
    Assert-Administrator
    $cfg = Read-UsbConfig
    if ($null -eq $cfg) { Fail 'No USB backup drive is configured.' }
    $noSync = $false
    foreach ($t in $Tokens) {
        if ($t -match '^(-NoSync|--no-sync)$') { $noSync = $true }
        else { Fail "Unknown eject option: $t" }
    }

    if (-not (Test-DriveAttached $cfg)) {
        Write-AgentStatusJson $null
        Write-Host "USB backup drive ($($cfg.targetPath)) is already ejected / detached. Safe to unplug." -ForegroundColor Green
        return
    }
    if (-not $noSync) {
        Write-Heading 'Running final delta sync before safe USB eject'
        Invoke-Sync @()
    }

    $lockStream = Acquire-StorageLock
    try {
        $dl = ([string]$cfg.driveLetter -replace ':','').Trim()
        if (-not [string]::IsNullOrWhiteSpace($dl)) {
            Write-VolumeCache -DriveLetter $dl -ErrorAction SilentlyContinue | Out-Null
            if ([int]$cfg.diskNumber -ge 0) {
                $disk = Get-Disk -Number ([int]$cfg.diskNumber) -ErrorAction SilentlyContinue
                if ($disk -and $disk.BusType -eq 'USB') {
                    Set-Disk -Number ([int]$cfg.diskNumber) -IsOffline $true
                } else {
                    [System.IO.File]::WriteAllText((Join-Path ([string]$cfg.targetPath) '.oscar-ejected'), "ejected`n", $Utf8NoBom)
                }
            }
        } else {
            [System.IO.File]::WriteAllText((Join-Path ([string]$cfg.targetPath) '.oscar-ejected'), "ejected`n", $Utf8NoBom)
        }
    } finally {
        $lockStream.Dispose()
    }
    Write-AgentStatusJson $null

    Write-Host @"

================================================================================
SAFE TO UNPLUG: $($cfg.targetPath) has been flushed and cleanly prepared for removal.
- OSCAR remains 100% online and continues recording on internal NVMe storage.
- Plug the USB NVMe SSD into your laptop and run COPY-TO-ANOTHER-DRIVE.bat
  (Windows) or ./copy-to-another-drive.sh (macOS/Linux) to copy new packs.
- When finished, plug the USB NVMe SSD back into the OSCAR USB 3.x port
  (and run .\oscar.bat usb-backup attach, or let continual mode catch up).
================================================================================
"@ -ForegroundColor Green
}

function Invoke-Attach {
    Assert-Administrator
    $cfg = Read-UsbConfig
    if ($null -eq $cfg) { Fail 'No USB backup drive is configured.' }
    if ([int]$cfg.diskNumber -ge 0) {
        $disk = Get-Disk -Number ([int]$cfg.diskNumber) -ErrorAction SilentlyContinue
        if ($disk -and $disk.IsOffline) {
            Set-Disk -Number ([int]$cfg.diskNumber) -IsOffline $false
            Start-Sleep -Seconds 2
        }
    }
    $ej = Join-Path ([string]$cfg.targetPath) '.oscar-ejected'
    if (Test-Path -LiteralPath $ej) { Remove-Item -LiteralPath $ej -Force }
    if (-not (Test-DriveAttached $cfg)) {
        Fail "Drive at $($cfg.targetPath) is not reachable or missing OSCAR-Backup\.oscar-usb-backup-root."
    }
    Write-Heading 'USB backup drive attached - pulling in all data recorded while disconnected'
    Invoke-Sync @()
}

function Invoke-Status {
    Write-Heading 'OSCAR Continual / USB NVMe Backup Status'
    $cfg = Read-UsbConfig
    if ($null -eq $cfg) {
        Write-Host 'Status: UNCONFIGURED (run .\oscar.bat usb-backup prepare-drive ... to set up)'
        return
    }
    Write-Host "Configured Mode:       $($cfg.mode) (interval=$($cfg.intervalMinutes) min)"
    Write-Host "Target Path:           $($cfg.targetPath)"
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $taskState = if ($task) { [string]$task.State } else { 'NotRegistered' }
    Write-Host "Scheduled Task State:  $taskState"
    if (Test-DriveAttached $cfg) {
        Write-Host 'Drive State:           ATTACHED' -ForegroundColor Green
        $latestFile = Join-Path ([string]$cfg.targetPath) 'OSCAR-Backup\LATEST'
        if (Test-Path -LiteralPath $latestFile) {
            $snapId = Get-EnvFileValue $latestFile 'snapshot_id' ''
            Write-Host "Latest Verified Point: $snapId"
            $epochFile = Join-Path ([string]$cfg.targetPath) "OSCAR-Backup\snapshots\$snapId\epoch.json"
            if (Test-Path -LiteralPath $epochFile) {
                $ep = Get-Content -LiteralPath $epochFile -Raw | ConvertFrom-Json
                Write-Host "Snapshot UTC Time:     $($ep.createdAt)"
                Write-Host "PostgreSQL LSN:        $($ep.postgresLsn)"
                Write-Host "Sealed Archive Packs:  $($ep.archivePackCount)"
                Write-Host "State Media/CSV Packs: $($ep.statePackCount)"
            }
        }
    } else {
        Write-Host 'Drive State:           DETACHED / UNPLUGGED (OSCAR continues recording normally; reconnect to catch up)' -ForegroundColor Yellow
    }
}

function Test-UsbSnapshotPayload {
    param(
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][string]$SnapId,
        [Parameter(Mandatory = $true)][string]$SnapDir,
        [Parameter(Mandatory = $true)][string]$KeyFull,
        [switch]$Deep
    )
    if ($SnapId -notmatch '^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$') { Fail "Invalid snapshot_id: $SnapId" }
    if (-not (Test-Path -LiteralPath $SnapDir -PathType Container)) { Fail "Snapshot directory missing: $SnapDir" }
    $sumsPath = Join-Path $SnapDir 'SHA256SUMS'
    $sumsHmacPath = Join-Path $SnapDir 'SHA256SUMS.hmac'
    if (-not (Test-Path -LiteralPath $sumsPath -PathType Leaf) -or -not (Test-Path -LiteralPath $sumsHmacPath -PathType Leaf)) {
        Fail "Missing SHA256SUMS or SHA256SUMS.hmac in $SnapDir"
    }
    $expectedSumsMac = ([System.IO.File]::ReadAllText($sumsHmacPath)).Trim()
    $actualSumsMac = Get-HmacBase64 ([System.IO.File]::ReadAllBytes($sumsPath)) $KeyFull
    if ($actualSumsMac -cne $expectedSumsMac) {
        Fail "Snapshot $SnapId SHA256SUMS.hmac authentication failed."
    }
    foreach ($line in [System.IO.File]::ReadAllLines($sumsPath)) {
        if ($line -match '^([0-9a-f]{64})  \./(.+)$') {
            $targetFile = Join-Path $SnapDir ($Matches[2] -replace '/','\')
            if (-not (Test-Path -LiteralPath $targetFile -PathType Leaf)) { Fail "Missing snapshot file: $targetFile" }
            if ((Get-FileSha256Lower $targetFile) -cne $Matches[1]) { Fail "SHA-256 mismatch: $targetFile" }
        }
    }
    $hasPgPack = $false
    $packIndexPath = Join-Path $SnapDir 'pack-index.txt'
    if (-not (Test-Path -LiteralPath $packIndexPath -PathType Leaf)) { Fail "Missing pack-index.txt in $SnapDir" }
    foreach ($line in [System.IO.File]::ReadAllLines($packIndexPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.Contains('..') -or -not ($line -match '^([0-9a-f]{64})  (packs/(?:archive|state|postgres)/[A-Za-z0-9._-]+\.tar)$')) {
            Fail "Malformed or unsafe pack-index.txt entry: $line"
        }
        $expectedPackSha = $Matches[1]
        $relPack = $Matches[2]
        if ($relPack -match '^packs/postgres/pg-.+\.tar$') { $hasPgPack = $true }
        $fullPack = Join-Path $BackupRoot ($relPack -replace '/','\')
        if (-not (Test-Path -LiteralPath $fullPack -PathType Leaf)) { Fail "Referenced pack is missing: $fullPack" }
        $packItem = Get-Item -LiteralPath $fullPack -Force
        if (($packItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Fail "Referenced pack must not be a reparse point: $fullPack"
        }
        if ($Deep -or -not (Test-Path -LiteralPath "$fullPack.sha256" -PathType Leaf)) {
            if ((Get-FileSha256Lower $fullPack) -cne $expectedPackSha) { Fail "Deep SHA-256 mismatch in pack: $fullPack" }
        } else {
            $recSha = ([System.IO.File]::ReadAllText("$fullPack.sha256").Split(' ')[0]).Trim()
            if ($recSha -cne $expectedPackSha) { Fail "Pack sidecar SHA-256 mismatch: $fullPack" }
        }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $SnapDir 'postgres.tar') -PathType Leaf) -and -not $hasPgPack) {
        Fail "Snapshot $SnapId is missing both postgres.tar and a packs/postgres/pg-*.tar entry."
    }

    # 2. Verify secret archive decryptability & pg_verifybackup via stdin streaming (ZERO 9p bind mounts!)
    $ver = Get-OscarVersion
    $encFile = Join-Path $SnapDir 'deployment-secrets.tar.gz.enc'
    $verifySecStage = Join-Path $env:TEMP "oscar-usb-vsec-$([Guid]::NewGuid().ToString('N').Substring(0,8))"
    New-Item -ItemType Directory -Path $verifySecStage -Force | Out-Null
    Protect-OscarSecretPath -Path $verifySecStage -DockerUsersAccess 'None'
    try {
        Copy-Item -LiteralPath $KeyFull -Destination (Join-Path $verifySecStage 'backup-key.txt') -Force
        Copy-Item -LiteralPath $encFile -Destination (Join-Path $verifySecStage 'secrets.enc') -Force
        $vSecRc = Invoke-ProcessPipeline @($TarExe, 'docker') @(
            @('-C', (Format-TarDirectoryArg $verifySecStage), '-cf', '-', '.'),
            @(
                'run', '--rm',
                '--label', 'com.docker.compose.project=oscar-usb-backup',
                '--label', 'com.docker.compose.service=usb-backup-engine',
                '--memory=512m', '--pids-limit=256',
                '-i', '--network', 'none', '--read-only', '--security-opt', 'no-new-privileges',
                '--tmpfs', '/tmp:rw,noexec,nosuid,nodev,size=64m',
                '--user', '0:0', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c',
                'mkdir -p /tmp/in /tmp/s && tar -C /tmp/in -xf - && openssl enc -d -aes-256-cbc -pbkdf2 -pass file:/tmp/in/backup-key.txt -in /tmp/in/secrets.enc | tar -C /tmp/s -xzf - && test -f /tmp/s/.env && test -f /tmp/s/tls/server.crt && test -f /tmp/s/tls/server.key'
            )
        )
        if ($vSecRc -ne 0) { Fail 'Decrypted secret archive check failed.' }
    } finally {
        Remove-Item -LiteralPath $verifySecStage -Recurse -Force -ErrorAction SilentlyContinue
    }

    $pgTar = Resolve-SnapshotPostgresTarPath $BackupRoot $SnapId $SnapDir
    $pgVerifyVol = "oscar_usb_pgverify_$([Guid]::NewGuid().ToString('N').Substring(0,8))"
    $hasDockerResolver = (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) -ne $null
    try {
        $volCreateArgs = @('volume', 'create', '--label', 'com.oscar.ephemeral=usb-stage', $pgVerifyVol)
        $volCreateCmd = if ($hasDockerResolver) { Resolve-OscarDockerCommand -DockerArgs $volCreateArgs } else { $null }
        $prevVc = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            if ($null -ne $volCreateCmd -and $volCreateCmd.IsWslNative) {
                $volCreateCmdSplatArgs = @($volCreateCmd.Arguments)
                & $volCreateCmd.FilePath @volCreateCmdSplatArgs | Out-Null
            } else {
                & docker @volCreateArgs | Out-Null
            }
            $vcRc = $LASTEXITCODE
        } finally { $ErrorActionPreference = $prevVc }
        if ($vcRc -ne 0) { Fail "Failed creating PostgreSQL verification volume $pgVerifyVol (exit $vcRc)." }
        $pgStageRes = Invoke-FileToProcess $pgTar 'docker' @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '-i', '--network', 'none', '--read-only', '--security-opt', 'no-new-privileges',
            '--user', '0:0', '--entrypoint', 'sh', '-v', "${pgVerifyVol}:/pgbackup",
            "oscar:$ver", '-eu', '-c',
            'tar -C /pgbackup --no-same-owner -xf - && chown -R 999:999 /pgbackup'
        )
        if ($pgStageRes.ExitCode -ne 0) { Fail 'Failed staging postgres.tar for verification.' }
        $verifyRunArgs = @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--cap-add', 'DAC_READ_SEARCH',
            '--security-opt', 'no-new-privileges', '--user', '999:999', '--entrypoint', 'pg_verifybackup',
            '--volume', "${pgVerifyVol}:/pgbackup:ro",
            "oscar-postgis:$ver", '--quiet', '/pgbackup'
        )
        $verifyRunCmd = if ($hasDockerResolver) { Resolve-OscarDockerCommand -DockerArgs $verifyRunArgs } else { $null }
        $prevVrf = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            if ($null -ne $verifyRunCmd -and $verifyRunCmd.IsWslNative) {
                $verifyRunCmdSplatArgs = @($verifyRunCmd.Arguments)
                & $verifyRunCmd.FilePath @verifyRunCmdSplatArgs
            } else {
                & docker @verifyRunArgs
            }
            $vrfRc = $LASTEXITCODE
        } finally { $ErrorActionPreference = $prevVrf }
        if ($vrfRc -ne 0) { Fail 'pg_verifybackup check failed.' }
    } finally {
        try {
            [void](Invoke-UsbDockerBounded -DockerArgs @('volume', 'rm', '-f', $pgVerifyVol) -TimeoutMs 30000)
        } catch {}
    }
}

function Invoke-Verify([string[]]$Tokens) {
    Assert-Administrator
    $fromPath = ''
    $keyPath = ''
    $deep = $false
    $i = 0
    while ($i -lt $Tokens.Count) {
        switch -Regex ($Tokens[$i]) {
            '^(-From|--from)$'            { $fromPath = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-BackupKey|--backup-key)$' { $keyPath = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-Deep|--deep)$'            { $deep = $true; $i += 1; continue }
            default { Fail "Unknown verify option: $($Tokens[$i])" }
        }
    }
    if ([string]::IsNullOrWhiteSpace($fromPath)) {
        $cfg = Read-UsbConfig
        if ($cfg) { $fromPath = [string]$cfg.targetPath }
    }
    if ([string]::IsNullOrWhiteSpace($fromPath)) { Fail 'Specify -From PATH or configure a USB backup target first.' }
    $fromPath = Assert-SafeOperatorPath $fromPath '-From'
    $backupRoot = Join-Path $fromPath 'OSCAR-Backup'
    if (-not (Test-Path -LiteralPath (Join-Path $backupRoot 'LATEST'))) {
        Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId '' -Passed $false -Mode $(if ($deep) { 'verify-deep' } else { 'verify' }) -Message "OSCAR-Backup\LATEST not found under $fromPath."
        Fail "OSCAR-Backup\LATEST not found under: $fromPath"
    }
    if ([string]::IsNullOrWhiteSpace($keyPath)) { $keyPath = Join-Path $ScriptRoot 'secrets\backup-key.txt' }
    $keyFull = Assert-SafeOperatorPath $keyPath '-BackupKey'
    if (-not (Test-Path -LiteralPath $keyFull)) {
        Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId '' -Passed $false -Mode $(if ($deep) { 'verify-deep' } else { 'verify' }) -Message "Backup key file not found: $keyFull"
        Fail "Backup key file not found: $keyFull"
    }

    # 1. Native PowerShell HMAC & SHA-256 verification (ZERO 9p overhead!)
    $latestClean = ([System.IO.File]::ReadAllText((Join-Path $backupRoot 'LATEST'))).Replace("`r`n", "`n")
    $latestLines = @($latestClean -split "`n" | Where-Object { $_ -ne '' })
    if ($latestLines.Count -lt 4) {
        Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId '' -Passed $false -Mode $(if ($deep) { 'verify-deep' } else { 'verify' }) -Message 'Malformed LATEST pointer.'
        Fail 'Malformed LATEST pointer.'
    }
    $latestBody = ($latestLines[0..2] -join "`n") + "`n"
    $snapId = Get-EnvFileValue (Join-Path $backupRoot 'LATEST') 'snapshot_id' ''
    $expectedLatestMac = Get-EnvFileValue (Join-Path $backupRoot 'LATEST') 'hmac_sha256' ''
    if ($snapId -notmatch '^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$') {
        Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId $snapId -Passed $false -Mode $(if ($deep) { 'verify-deep' } else { 'verify' }) -Message "Invalid snapshot_id in LATEST: $snapId"
        Fail "Invalid snapshot_id in LATEST: $snapId"
    }
    $actualLatestMac = Get-HmacBase64 ($Utf8NoBom.GetBytes($latestBody)) $keyFull
    if ($actualLatestMac -cne $expectedLatestMac) {
        Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId $snapId -Passed $false -Mode $(if ($deep) { 'verify-deep' } else { 'verify' }) -Message 'LATEST pointer HMAC authentication failed.'
        Fail 'LATEST pointer HMAC authentication failed (wrong backup-key.txt or tampered pointer).'
    }

    $snapDir = Join-Path $backupRoot "snapshots\$snapId"
    $verifyModeLabel = if ($deep) { 'verify-deep' } else { 'verify' }
    Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId $snapId -Passed $false -Mode $verifyModeLabel -Message "Verification in progress for snapshot $snapId..."
    Test-UsbSnapshotPayload -BackupRoot $backupRoot -SnapId $snapId -SnapDir $snapDir -KeyFull $keyFull -Deep:$deep
    Write-UsbLastVerifyJson -BackupRoot $backupRoot -SnapId $snapId -Passed $true -Mode $verifyModeLabel -Message "VERIFIED OK: snapshot $snapId passed HMAC, SHA-256 manifests, packs, secrets, and pg_verifybackup."
    Write-Host "VERIFIED OK: USB incremental backup snapshot $snapId (HMAC, SHA-256 manifests, packs, secrets, and pg_verifybackup all valid)." -ForegroundColor Green
}

function Invoke-Restore([string[]]$Tokens) {
    Assert-Administrator
    $fromPath = ''
    $keyPath = ''
    $archiveDir = ''
    $confirm = ''
    $i = 0
    while ($i -lt $Tokens.Count) {
        switch -Regex ($Tokens[$i]) {
            '^(-From|--from)$'              { $fromPath = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-BackupKey|--backup-key)$'   { $keyPath = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-ArchiveDir|--archive-dir)$' { $archiveDir = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            '^(-Confirm|--confirm)$'        { $confirm = Get-RequiredOptionValue $Tokens $i; $i += 2; continue }
            default { Fail "Unknown restore option: $($Tokens[$i])" }
        }
    }
    if ($confirm -cne 'RESTORE') { Fail 'Restore overwrites target PostgreSQL, state, archive, and credentials. Re-run with -Confirm RESTORE' }
    if ([string]::IsNullOrWhiteSpace($fromPath)) {
        $cfg = Read-UsbConfig
        if ($cfg) { $fromPath = [string]$cfg.targetPath }
    }
    if ([string]::IsNullOrWhiteSpace($fromPath)) { Fail 'Specify -From PATH or configure a USB backup target first.' }
    $fromFull = Assert-SafeOperatorPath $fromPath '-From'
    $backupRoot = Join-Path $fromFull 'OSCAR-Backup'
    if ([string]::IsNullOrWhiteSpace($keyPath)) { $keyPath = Join-Path $ScriptRoot 'secrets\backup-key.txt' }
    $keyFull = Assert-SafeOperatorPath $keyPath '-BackupKey'
    if (-not (Test-Path -LiteralPath $keyFull -PathType Leaf)) { Fail "Backup key file not found: $keyFull" }
    if (-not [string]::IsNullOrWhiteSpace($archiveDir)) {
        $archiveDir = Assert-SafeOperatorPath $archiveDir '-ArchiveDir'
    }

    # Acquire the unified deployment storage lock before touching host state or racing with oscar-storage.ps1.
    # On cold-host restores where .env does not exist yet, lock using the carrier's deployment_id
    # (falling back to 'uninitialized') and also lock restoredDepId once credentials are decrypted.
    $initialLockDepId = ''
    $hostEnvFile = Join-Path $ScriptRoot '.env'
    if (Test-Path -LiteralPath $hostEnvFile -PathType Leaf) {
        $initialLockDepId = Get-EnvFileValue $hostEnvFile 'OSCAR_DEPLOYMENT_ID' ''
    }
    $carrierMarker = Join-Path $backupRoot '.oscar-usb-backup-root'
    if ([string]::IsNullOrWhiteSpace($initialLockDepId) -and (Test-Path -LiteralPath $carrierMarker -PathType Leaf)) {
        $initialLockDepId = Get-EnvFileValue $carrierMarker 'deployment_id' ''
    }
    if (-not (Test-ValidLockDeploymentId $initialLockDepId)) {
        $initialLockDepId = 'uninitialized'
    }

    $lockStream = Acquire-StorageLock -DeploymentId $initialLockDepId
    $restoredLockStream = $null
    $credsStage = $null
    $credsIn = $null
    try {
        $ver = Get-OscarVersion
        $offlineTar = Join-Path $ScriptRoot 'offline-images.tar'
        # Windows PowerShell 5.1 turns stderr from a failing native command into a terminating error under 'Stop'.
        $prevInspect = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $imageInspectExit = 1
        try {
            Invoke-UsbDocker @('image', 'inspect', "oscar:$ver") *> $null
            $imageInspectExit = $LASTEXITCODE
        } catch {} finally { $ErrorActionPreference = $prevInspect }
        if ($imageInspectExit -ne 0 -and (Test-Path -LiteralPath $offlineTar)) {
            Write-Heading 'Loading offline container images on replacement host'
            Invoke-UsbDocker @('load', '--input', $offlineTar) | Out-Null
            if ($LASTEXITCODE -ne 0) { Fail "Failed loading offline container images from $offlineTar (exit $LASTEXITCODE)." }
        }
        foreach ($reqImg in @("oscar:$ver", "oscar-postgis:$ver")) {
            $prevReq = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            $reqRc = 1
            try {
                Invoke-UsbDocker @('image', 'inspect', $reqImg) *> $null
                $reqRc = $LASTEXITCODE
            } catch {} finally { $ErrorActionPreference = $prevReq }
            if ($reqRc -ne 0) { Fail "Required image $reqImg is not loaded. Run .\oscar.bat prepare-host -Offline or build/load images first." }
        }

        Write-Heading 'Step 1/5 - Deep-verifying USB backup cryptographic HMAC, packs & PostgreSQL base backup'
        Invoke-Verify @('-From', $fromFull, '-BackupKey', $keyFull, '-Deep')
        $snapId = Get-EnvFileValue (Join-Path $backupRoot 'LATEST') 'snapshot_id' ''
        if ($snapId -notmatch '^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$') { Fail "Invalid snapshot_id in LATEST: $snapId" }
        $snapDir = Join-Path $backupRoot "snapshots\$snapId"

        $credsStage = Join-Path $env:TEMP "oscar-usb-creds-$([Guid]::NewGuid().ToString('N'))"
        $credsIn = Join-Path $env:TEMP "oscar-usb-credin-$([Guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $credsStage, $credsIn -Force | Out-Null
        Protect-OscarSecretPath -Path $credsStage -DockerUsersAccess 'None'
        Protect-OscarSecretPath -Path $credsIn -DockerUsersAccess 'None'

        $encFile = Join-Path $snapDir 'deployment-secrets.tar.gz.enc'
        Copy-Item -LiteralPath $keyFull -Destination (Join-Path $credsIn 'backup-key.txt') -Force
        Copy-Item -LiteralPath $encFile -Destination (Join-Path $credsIn 'secrets.enc') -Force
        $decryptRc = Invoke-ProcessPipeline @($TarExe, 'docker', $TarExe) @(
            @('-C', (Format-TarDirectoryArg $credsIn), '-cf', '-', '.'),
            @(
                'run', '--rm',
                '--label', 'com.docker.compose.project=oscar-usb-backup',
                '--label', 'com.docker.compose.service=usb-backup-engine',
                '--memory=512m', '--pids-limit=256',
                '-i', '--network', 'none', '--read-only', '--security-opt', 'no-new-privileges',
                '--tmpfs', '/tmp:rw,noexec,nosuid,nodev,size=64m',
                '--user', '0:0', '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c',
                'mkdir -p /tmp/in /tmp/s && tar -C /tmp/in -xf - && openssl enc -d -aes-256-cbc -pbkdf2 -pass file:/tmp/in/backup-key.txt -in /tmp/in/secrets.enc | tar -C /tmp/s --no-same-owner -xzf - && find /tmp/s -mindepth 1 -maxdepth 1 -printf "%f\n" | LC_ALL=C sort | tar -C /tmp/s -cf - -T -'
            ),
            @('-C', (Format-TarDirectoryArg $credsStage), '-xf', '-')
        )
        if ($decryptRc -ne 0) { Fail 'Failed decrypting deployment credentials.' }

        $restoredDepId = Get-EnvFileValue (Join-Path $credsStage '.env') 'OSCAR_DEPLOYMENT_ID' ''
        if ([string]::IsNullOrWhiteSpace($restoredDepId)) { Fail 'Restored .env is missing OSCAR_DEPLOYMENT_ID.' }
        if ((Test-ValidLockDeploymentId $restoredDepId) -and ($restoredDepId -cne $initialLockDepId)) {
            $restoredLockStream = Acquire-StorageLock -DeploymentId $restoredDepId
        }

        # Stop running services best-effort and preserve pre-existing credentials before overwriting them
        if (Test-Path -LiteralPath $hostEnvFile -PathType Leaf) {
            Invoke-Compose @('stop', 'gateway', 'oscar', 'postgres') -AllowFailure
        }
        $hasExistingCreds = (Test-Path -LiteralPath $hostEnvFile -PathType Leaf) `
            -or (Test-Path -LiteralPath (Join-Path $ScriptRoot 'secrets') -PathType Container) `
            -or (Test-Path -LiteralPath (Join-Path $ScriptRoot 'tls') -PathType Container)
        if ($hasExistingCreds) {
            $safetyDir = Join-Path $ScriptRoot "pre-restore-usb-$snapId"
            if (Test-Path -LiteralPath $safetyDir) {
                $safetyStamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')
                $safetyDir = Join-Path $ScriptRoot "pre-restore-usb-$snapId-$safetyStamp"
            }
            New-Item -ItemType Directory -Path $safetyDir -Force | Out-Null
            Protect-OscarSecretPath -Path $safetyDir -DockerUsersAccess 'None'
            if (Test-Path -LiteralPath $hostEnvFile -PathType Leaf) {
                Copy-Item -LiteralPath $hostEnvFile -Destination (Join-Path $safetyDir '.env') -Force
                Protect-OscarSecretPath -Path (Join-Path $safetyDir '.env') -DockerUsersAccess 'None'
            }
            foreach ($secSub in @('secrets', 'tls')) {
                $srcSub = Join-Path $ScriptRoot $secSub
                if (Test-Path -LiteralPath $srcSub -PathType Container) {
                    $dstSub = Join-Path $safetyDir $secSub
                    Copy-Item -LiteralPath $srcSub -Destination $dstSub -Recurse -Force
                    Protect-OscarSecretPath -Path $dstSub -DockerUsersAccess 'None'
                }
            }
        }

        Write-Heading 'Step 2/5 - Installing restored credentials, storage roots & deployment-labeled volumes'
        $targetArchive = Resolve-ArchiveDirectory $archiveDir
        $envLines = [System.IO.File]::ReadAllLines((Join-Path $credsStage '.env')) | Where-Object {
            $_ -notmatch '^(OSCAR_BACKUP_DIR|OSCAR_WAL_ARCHIVE_DIR)='
        } | ForEach-Object {
            if ($_ -like 'OSCAR_ARCHIVE_DIR=*') { "OSCAR_ARCHIVE_DIR=$targetArchive" }
            elseif ($_ -like 'OSCAR_VERSION=*') { "OSCAR_VERSION=$ver" }
            elseif ($_ -like 'OSCAR_BACKUP_MODE=*') { 'OSCAR_BACKUP_MODE=disabled' }
            else { $_ }
        }
        [System.IO.File]::WriteAllText((Join-Path $ScriptRoot '.env'), (($envLines -join "`n") + "`n"), $Utf8NoBom)
        Protect-OscarSecretPath -Path (Join-Path $ScriptRoot '.env') -DockerUsersAccess 'None'
        foreach ($sub in @('secrets', 'tls')) {
            $dst = Join-Path $ScriptRoot $sub
            if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force }
            Copy-Item -LiteralPath (Join-Path $credsStage $sub) -Destination $dst -Recurse -Force
            Protect-OscarSecretPath -Path $dst -DockerUsersAccess 'RX'
        }
        $restoredBackupKey = Join-Path $ScriptRoot 'secrets\backup-key.txt'
        if (Test-Path -LiteralPath $restoredBackupKey) {
            Protect-OscarSecretPath -Path $restoredBackupKey -DockerUsersAccess 'None'
        }
        $restoredLocalCaKey = Join-Path $ScriptRoot 'tls\local-ca.key'
        if (Test-Path -LiteralPath $restoredLocalCaKey) {
            Protect-OscarSecretPath -Path $restoredLocalCaKey -DockerUsersAccess 'None'
        }

        foreach ($vol in @('oscar_oscar_state', 'oscar_postgres_data')) {
            $prevVolRm = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { Invoke-UsbDocker @('volume', 'rm', '-f', $vol) *> $null } catch {} finally { $ErrorActionPreference = $prevVolRm }
            Invoke-UsbDocker @('volume', 'create', '--label', "com.botts.oscar.deployment-id=$restoredDepId", $vol) | Out-Null
            if ($LASTEXITCODE -ne 0) { Fail "Failed creating Docker volume $vol (exit $LASTEXITCODE)." }
        }
        if (-not (Test-Path -LiteralPath $targetArchive)) {
            New-Item -ItemType Directory -Path $targetArchive -Force | Out-Null
        } else {
            Get-ChildItem -LiteralPath $targetArchive -Force | Where-Object { $_.Name -cne '.oscar-storage-root' } | Remove-Item -Recurse -Force
        }
        $claimedNow = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $archMarkerPath = Join-Path $targetArchive '.oscar-storage-root'
        $archMarker = @(
            'format=oscar-storage-root-identity',
            'version=1',
            "deployment_id=$restoredDepId",
            'root_kind=archive',
            'adoption=new',
            "claimed_at=$claimedNow",
            'adopted_at=none',
            'adopted_by=none'
        ) -join "`n"
        [System.IO.File]::WriteAllText($archMarkerPath, "$archMarker`n", $Utf8NoBom)
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            $winIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $adminsSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
            $systemSid = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
            $allowType = [Security.AccessControl.AccessControlType]::Allow
            $fullRights = [Security.AccessControl.FileSystemRights]::FullControl
            $inheritFlags = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
            $propFlags = [Security.AccessControl.PropagationFlags]::None

            $dirAcl = New-Object Security.AccessControl.DirectorySecurity
            $dirAcl.SetOwner($adminsSid)
            $dirAcl.SetAccessRuleProtection($true, $false)
            foreach ($p in @($winIdentity.User, $systemSid, $adminsSid)) {
                [void]$dirAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($p, $fullRights, $inheritFlags, $propFlags, $allowType))
            }
            foreach ($grpName in @("$env:COMPUTERNAME\docker-users", 'docker-users')) {
                try {
                    $dockerSid = ([Security.Principal.NTAccount]::new($grpName)).Translate([Security.Principal.SecurityIdentifier])
                    [void]$dirAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($dockerSid, [Security.AccessControl.FileSystemRights]::Modify, $inheritFlags, $propFlags, $allowType))
                    break
                } catch {}
            }
            Set-Acl -LiteralPath $targetArchive -AclObject $dirAcl

            $fileAcl = New-Object Security.AccessControl.FileSecurity
            $fileAcl.SetOwner($adminsSid)
            $fileAcl.SetAccessRuleProtection($true, $false)
            foreach ($p in @($winIdentity.User, $systemSid, $adminsSid)) {
                [void]$fileAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($p, $fullRights, $allowType))
            }
            Set-Acl -LiteralPath $archMarkerPath -AclObject $fileAcl
        }

        Write-Heading 'Step 3/5 - Extracting cold Parquet archive packs & OSCAR application state'
        $targetArchiveObsDir = Join-Path $targetArchive 'datasets\observations'
        if (-not (Test-Path -LiteralPath $targetArchiveObsDir)) {
            New-Item -ItemType Directory -Path $targetArchiveObsDir -Force | Out-Null
        }
        $targetArchiveArg = Format-TarDirectoryArg $targetArchive
        foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $snapDir 'pack-index.txt'))) {
            if ($line -match '^[0-9a-f]{64}  (packs/archive/.+\.tar)$') {
                $packFull = Join-Path $backupRoot ($Matches[1] -replace '/','\')
                & $TarExe -C $targetArchiveArg -xf $packFull
                if ($LASTEXITCODE -ne 0) { Fail "Failed extracting $packFull" }
            }
        }
        $archRecent = Join-Path $snapDir 'archive-recent.tar'
        if (Test-Path -LiteralPath $archRecent) {
            & $TarExe -C $targetArchiveArg -xf $archRecent
            if ($LASTEXITCODE -ne 0) { Fail 'Failed extracting archive-recent.tar' }
        }

        Invoke-UsbDocker @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '--network', 'none', '--user', '0:0', '-v', 'oscar_oscar_state:/state',
            '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c',
            'find /state -mindepth 1 -maxdepth 1 ! -name archive -exec rm -rf -- {} +'
        )
        if ($LASTEXITCODE -ne 0) { Fail "Failed clearing target OSCAR state volume (exit $LASTEXITCODE)." }
        $mutTar = Join-Path $snapDir 'mutable-state.tar'
        $mutRes = Invoke-FileToProcess $mutTar 'docker' @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '-i', '--network', 'none', '--user', '0:0',
            '-v', 'oscar_oscar_state:/state', '--entrypoint', 'tar',
            "oscar:$ver", '-C', '/state', '--no-same-owner', '-xf', '-'
        )
        if ($mutRes.ExitCode -ne 0) { Fail 'Failed extracting mutable-state.tar' }

        foreach ($line in @([System.IO.File]::ReadAllLines((Join-Path $snapDir 'pack-index.txt')) | Where-Object { $_ -like '*  packs/state/*' } | Sort-Object { $_.Substring(66) })) {
            if ($line -match '^[0-9a-f]{64}  (packs/state/.+\.tar)$') {
                $packFull = Join-Path $backupRoot ($Matches[1] -replace '/','\')
                $spRes = Invoke-FileToProcess $packFull 'docker' @(
                    'run', '--rm',
                    '--label', 'com.docker.compose.project=oscar-usb-backup',
                    '--label', 'com.docker.compose.service=usb-backup-engine',
                    '--memory=512m', '--pids-limit=256',
                    '-i', '--network', 'none', '--user', '0:0',
                    '-v', 'oscar_oscar_state:/state', '--entrypoint', 'tar',
                    "oscar:$ver", '-C', '/state', '--no-same-owner', '-xf', '-'
                )
                if ($spRes.ExitCode -ne 0) { Fail "Failed extracting $packFull" }
            }
        }
        $liveImmGz = Join-Path $snapDir 'live-immutable-paths.txt.gz'
        $restoreScratchVol = "oscar_usb_rscratch_$([Guid]::NewGuid().ToString('N').Substring(0,8))"
        Invoke-UsbDocker @('volume', 'create', '--label', 'com.oscar.ephemeral=usb-stage', $restoreScratchVol) | Out-Null
        if ($LASTEXITCODE -ne 0) { Fail "Failed creating temporary restore scratch volume $restoreScratchVol (exit $LASTEXITCODE)." }
        try {
            $finalizeStateScript = @'
export TMPDIR=/scratch
gzip -dc | LC_ALL=C sort -u >/scratch/exp
: >/scratch/ext
for r in 'files/dailyfiles' 'files/.dailyfile-journal/segments' 'files/videos/retained-media/v1/events' 'files/videos/retained-media/v2/events' 'files/ocr/crops' 'files/adjudication' 'files/reports' 'extensions/maps-storage'; do
    if [ -d "/state/$r" ]; then
        (cd /state && find "$r" -type f -printf '%p\n' 2>/dev/null) >>/scratch/ext || true
    fi
done
LC_ALL=C sort -u /scratch/ext -o /scratch/ext
LC_ALL=C comm -23 /scratch/ext /scratch/exp >/scratch/prune
if [ -s /scratch/prune ]; then
    (cd /state && xargs -d '\n' rm -f -- </scratch/prune)
fi
for l in lib web rules models documentation trusted_certificates config logback.xml; do
    rm -rf "/state/$l" && ln -s "/opt/oscar/$l" "/state/$l"
done
chown -R 10001:10001 /state
if [ -f /state/config.json ]; then chmod 0600 /state/config.json; fi
'@
            $finRes = Invoke-FileToProcess $liveImmGz 'docker' @(
                'run', '--rm',
                '--label', 'com.docker.compose.project=oscar-usb-backup',
                '--label', 'com.docker.compose.service=usb-backup-engine',
                '--memory=512m', '--pids-limit=256',
                '-i', '--network', 'none', '--tmpfs', '/tmp:rw,noexec,nosuid,nodev,size=1024m',
                '--user', '0:0', '-v', 'oscar_oscar_state:/state', '-v', "${restoreScratchVol}:/scratch",
                '--entrypoint', 'bash', "oscar:$ver", '-eu', '-c', $finalizeStateScript.Replace("`r`n", "`n")
            )
            if ($finRes.ExitCode -ne 0) { Fail 'Failed finalizing restored OSCAR state volume.' }
        } finally {
            Invoke-UsbDocker @('volume', 'rm', '-f', $restoreScratchVol) 2>$null | Out-Null
        }

        Write-Heading 'Step 4/5 - Restoring PostgreSQL cluster & promoting onto clean timeline'
        $pgTar = Resolve-SnapshotPostgresTarPath $backupRoot $snapId
        $pgMajor = ''
        foreach ($ev in @(Invoke-UsbDocker @('image', 'inspect', "oscar-postgis:$ver", '--format', '{{range .Config.Env}}{{println .}}{{end}}') 2>$null)) {
            if (([string]$ev).Trim() -match '^PG_MAJOR=([1-9][0-9]*)$') { $pgMajor = $Matches[1]; break }
        }
        if (-not $pgMajor) { Fail "Could not determine PG_MAJOR from oscar-postgis:$ver" }
        $pgExtractCmd = "find /var/lib/postgresql -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + && install -d -m 0700 /var/lib/postgresql/$pgMajor /var/lib/postgresql/$pgMajor/docker && tar -C /var/lib/postgresql/$pgMajor/docker --no-same-owner -xf - && [ -f /var/lib/postgresql/$pgMajor/docker/PG_VERSION ] && [ `"`$(tr -d '[:space:]' </var/lib/postgresql/$pgMajor/docker/PG_VERSION)`" = '$pgMajor' ] && chown -R 999:999 /var/lib/postgresql && chmod 0700 /var/lib/postgresql /var/lib/postgresql/$pgMajor /var/lib/postgresql/$pgMajor/docker"
        $pgExtRes = Invoke-FileToProcess $pgTar 'docker' @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '-i', '--network', 'none', '--read-only', '--security-opt', 'no-new-privileges',
            '--user', '0:0', '-v', 'oscar_postgres_data:/var/lib/postgresql',
            '--entrypoint', 'sh', "oscar:$ver", '-eu', '-c', $pgExtractCmd
        )
        if ($pgExtRes.ExitCode -ne 0) { Fail 'Failed extracting PostgreSQL base backup.' }
        $srcTlOut = @(Invoke-UsbDocker @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '--network', 'none', '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges',
            '--user', '999:999', '--entrypoint', '/usr/local/bin/oscar-prepare-restore',
            '--volume', 'oscar_postgres_data:/var/lib/postgresql',
            "oscar-postgis:$ver", "/var/lib/postgresql/$pgMajor/docker"
        ))
        if ($LASTEXITCODE -ne 0) { Fail 'Failed preparing PostgreSQL restore directory.' }
        $srcTl = (($srcTlOut -join '') -replace '\s+', '')
        if ($srcTl -notmatch '^[1-9][0-9]*$') { Fail "Invalid source PostgreSQL timeline: $srcTl" }

        Invoke-Compose @('up', '--detach', '--no-deps', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300', 'postgres')
        $pgCid = ([string](Invoke-UsbDocker @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', (Join-Path $ScriptRoot '.env'), '--file', (Join-Path $ScriptRoot 'compose.yaml'), 'ps', '--quiet', 'postgres'))).Trim()
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($pgCid)) { Fail 'Could not resolve running PostgreSQL container ID after restore startup.' }
        $pgPassFile = Join-Path $ScriptRoot 'secrets\postgres-bootstrap-password.txt'
        $resetRecoveryCmd = @'
IFS= read -r PGPASSWORD || true
export PGPASSWORD
for s in restore_command recovery_target recovery_target_timeline recovery_target_action; do
    psql -h 127.0.0.1 -p 5432 -U oscar_bootstrap -d gis -q -c "ALTER SYSTEM RESET $s;"
done
psql -h 127.0.0.1 -p 5432 -U oscar_bootstrap -d gis -q -c 'CHECKPOINT; SELECT pg_reload_conf();'
'@
        $resetRecRes = Invoke-FileToProcess $pgPassFile 'docker' @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '-i', '--network', "container:$pgCid", '--read-only', '--cap-drop', 'ALL',
            '--security-opt', 'no-new-privileges', '--user', '999:999',
            '--entrypoint', 'sh', "oscar-postgis:$ver", '-eu', '-c', $resetRecoveryCmd.Replace("`r`n", "`n")
        )
        if ($resetRecRes.ExitCode -ne 0) { Fail 'Failed resetting PostgreSQL recovery parameters after restore.' }
        Invoke-Compose @('stop', 'postgres')
        Invoke-Compose @('up', '--detach', '--no-deps', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300', 'postgres')

        # Refresh PostgreSQL planner statistics in stages so restored queries do not hit cold-statistics plans.
        try {
            $pgCidAfter = ([string](Invoke-UsbDocker @('compose', '--project-name', 'oscar', '--project-directory', $ScriptRoot, '--env-file', (Join-Path $ScriptRoot '.env'), '--file', (Join-Path $ScriptRoot 'compose.yaml'), 'ps', '--quiet', 'postgres'))).Trim()
            if (-not [string]::IsNullOrWhiteSpace($pgCidAfter) -and (Test-Path -LiteralPath $pgPassFile -PathType Leaf)) {
                Write-Host 'Refreshing PostgreSQL planner statistics (vacuumdb --analyze-in-stages --jobs=2)...' -ForegroundColor Cyan
                $analyzeRes = Invoke-FileToProcess $pgPassFile 'docker' @(
                    'run', '--rm',
                    '--label', 'com.docker.compose.project=oscar-usb-backup',
                    '--label', 'com.docker.compose.service=usb-backup-engine',
                    '--memory=512m', '--pids-limit=256',
                    '-i', '--network', "container:$pgCidAfter", '--read-only', '--cap-drop', 'ALL',
                    '--security-opt', 'no-new-privileges', '--user', '999:999',
                    '--entrypoint', 'sh', "oscar-postgis:$ver", '-eu', '-c',
                    'IFS= read -r PGPASSWORD || true; export PGPASSWORD; exec vacuumdb -h 127.0.0.1 -p 5432 --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2'
                )
                if ($analyzeRes.ExitCode -ne 0) {
                    Write-Host "WARNING: Post-restore vacuumdb --analyze-in-stages exited $($analyzeRes.ExitCode); autovacuum will complete statistics refresh." -ForegroundColor Yellow
                }
            }
        } catch {
            Write-Host "WARNING: Post-restore vacuumdb --analyze-in-stages skipped: $($_.Exception.Message)" -ForegroundColor Yellow
        }

        Write-Heading 'Step 5/5 - Starting OSCAR application & HTTPS gateway'
        Invoke-Compose @('up', '--detach', '--no-deps', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300', 'oscar', 'gateway')
        Write-Host "`nRESTORE COMPLETE: Snapshot $snapId is now live." -ForegroundColor Green
    } finally {
        if ($credsStage) { Remove-Item -LiteralPath $credsStage -Recurse -Force -ErrorAction SilentlyContinue }
        if ($credsIn) { Remove-Item -LiteralPath $credsIn -Recurse -Force -ErrorAction SilentlyContinue }
        if ($null -ne $restoredLockStream) { $restoredLockStream.Dispose() }
        if ($null -ne $lockStream) { $lockStream.Dispose() }
    }
}

function Invoke-BoundedContainerIdProbe([string]$ServiceName, [int]$TimeoutMs = 30000) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $psArgs = @('ps', '--quiet', '--filter', 'label=com.docker.compose.project=oscar', '--filter', "label=com.docker.compose.service=$ServiceName", '--filter', 'status=running')
        $dockerCmd = if (Get-Command Resolve-OscarDockerCommand -ErrorAction SilentlyContinue) { Resolve-OscarDockerCommand -DockerArgs $psArgs } else { $null }
        $exePath = ''
        $cmdArgs = @()
        if ($null -ne $dockerCmd -and $dockerCmd.IsWslNative) {
            $exePath = [string]$dockerCmd.FilePath
            $cmdArgs = @($dockerCmd.Arguments)
        } else {
            $dc = Get-Command docker -ErrorAction SilentlyContinue
            $exePath = if ($null -ne $dc -and -not [string]::IsNullOrWhiteSpace([string]$dc.Source)) { [string]$dc.Source } else { 'docker' }
            $cmdArgs = $psArgs
        }

        if (Get-Command Invoke-OscarProcessDirect -ErrorAction SilentlyContinue) {
            $res = Invoke-OscarProcessDirect -FileName $exePath -Arguments $cmdArgs -TimeoutMs $TimeoutMs
            if ($res.TimedOut) {
                return [pscustomobject]@{ Succeeded = $false; ContainerId = ''; TimedOut = $true; ExitCode = [int]$res.ExitCode; ErrorDetail = [string]$res.StdErr }
            }
            if ($res.ExitCode -ne 0) {
                $errMsg = ([string]$res.StdErr).Trim()
                if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = ([string]$res.StdOut).Trim() }
                return [pscustomobject]@{ Succeeded = $false; ContainerId = ''; TimedOut = $false; ExitCode = [int]$res.ExitCode; ErrorDetail = $errMsg }
            }
            $first = @($res.StdOut -split "`r?`n" | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' }) | Select-Object -First 1
            return [pscustomobject]@{ Succeeded = $true; ContainerId = $(if ($null -ne $first) { [string]$first } else { '' }); TimedOut = $false; ExitCode = 0; ErrorDetail = '' }
        }

        $global:LASTEXITCODE = 0
        $lines = @(& $exePath @cmdArgs 2>$null)
        $rc = [int]$LASTEXITCODE
        if ($rc -ne 0) {
            return [pscustomobject]@{ Succeeded = $false; ContainerId = ''; TimedOut = $false; ExitCode = $rc; ErrorDetail = "docker ps exited with code $rc" }
        }
        $first = $lines | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' } | Select-Object -First 1
        return [pscustomobject]@{ Succeeded = $true; ContainerId = $(if ($null -ne $first) { [string]$first } else { '' }); TimedOut = $false; ExitCode = 0; ErrorDetail = '' }
    } catch {
        return [pscustomobject]@{ Succeeded = $false; ContainerId = ''; TimedOut = $false; ExitCode = -1; ErrorDetail = $_.Exception.Message }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Get-RunningOscarContainerId {
    $probe = Invoke-BoundedContainerIdProbe -ServiceName 'oscar'
    if (-not $probe.Succeeded) { return '' }
    return [string]$probe.ContainerId
}

function Get-RunningPostgresContainerProbe {
    return (Invoke-BoundedContainerIdProbe -ServiceName 'postgres')
}

function Get-RunningPostgresContainerId {
    $probe = Get-RunningPostgresContainerProbe
    if (-not $probe.Succeeded) { return '' }
    return [string]$probe.ContainerId
}

function Invoke-ControlDirSh([string]$ShCmd, [string]$StdinText = '') {
    $oscarCid = Get-RunningOscarContainerId
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if (-not [string]::IsNullOrWhiteSpace($oscarCid)) {
            if (-not [string]::IsNullOrEmpty($StdinText)) {
                $res = Invoke-BytesToProcess ($Utf8NoBom.GetBytes($StdinText)) 'docker' @(
                    'exec', '-i', $oscarCid, 'sh', '-eu', '-c', $ShCmd
                ) -CaptureStdout -SuppressStderr
                return $res.StdOut
            }
            return ([string](Invoke-UsbDocker @('exec', $oscarCid, 'sh', '-eu', '-c', $ShCmd) 2>$null))
        }
        $ver = Get-OscarVersion
        if (-not [string]::IsNullOrEmpty($StdinText)) {
            $res = Invoke-BytesToProcess ($Utf8NoBom.GetBytes($StdinText)) 'docker' @(
                'run', '--rm',
                '--label', 'com.docker.compose.project=oscar-usb-backup',
                '--label', 'com.docker.compose.service=usb-backup-engine',
                '--memory=512m', '--pids-limit=256',
                '-i', '--network', 'none', '--user', '10001:10001',
                '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh',
                "oscar:$ver", '-eu', '-c', $ShCmd
            ) -CaptureStdout -SuppressStderr
            return $res.StdOut
        }
        return ([string](Invoke-UsbDocker @(
            'run', '--rm',
            '--label', 'com.docker.compose.project=oscar-usb-backup',
            '--label', 'com.docker.compose.service=usb-backup-engine',
            '--memory=512m', '--pids-limit=256',
            '--network', 'none', '--user', '10001:10001',
            '-v', 'oscar_oscar_state:/var/lib/oscar', '--entrypoint', 'sh',
            "oscar:$ver", '-eu', '-c', $ShCmd
        ) 2>$null))
    } finally { $ErrorActionPreference = $prev }
}

function Get-CandidateDrivesArray($Cfg) {
    $list = @()
    $sysDrive = ($env:SystemDrive -replace ':','').ToUpperInvariant()
    $cfgDl = if ($Cfg -and $Cfg.driveLetter) { ([string]$Cfg.driveLetter -replace ':','').Trim().ToUpperInvariant() } else { '' }
    try {
        foreach ($disk in @(Get-Disk | Where-Object { -not $_.IsBoot -and -not $_.IsSystem -and ($_.BusType -eq 'USB' -or $_.Number -eq $(if ($Cfg) { $Cfg.diskNumber } else { -99 })) })) {
            $parts = @(Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter })
            foreach ($p in $parts) {
                $dl = ([string]$p.DriveLetter).Trim().ToUpperInvariant()
                if ($dl -eq $sysDrive) { continue }
                $vol = Get-Volume -DriveLetter $dl -ErrorAction SilentlyContinue
                $sz = if ($vol -and $vol.Size) { [int64]$vol.Size } else { [int64]$disk.Size }
                $szHuman = if ($sz -ge 1000000000000) { '{0:N2} TB' -f ($sz / 1000000000000.0) } else { '{0:N1} GB' -f ($sz / 1000000000.0) }
                $list += [ordered]@{
                    device              = "${dl}:"
                    partition           = "${dl}:"
                    model               = [string]$disk.FriendlyName
                    transport           = ([string]$disk.BusType).ToLowerInvariant()
                    sizeBytes           = $sz
                    sizeHuman           = $szHuman
                    fstype              = if ($vol -and $vol.FileSystem) { ([string]$vol.FileSystem).ToLowerInvariant() } else { '' }
                    label               = if ($vol -and $vol.FileSystemLabel) { [string]$vol.FileSystemLabel } else { '' }
                    uuid                = ''
                    mountpoint          = "${dl}:\"
                    isConfiguredCarrier = ($dl -eq $cfgDl -and $cfgDl -ne '')
                }
            }
        }
    } catch {}
    return $list
}

function Write-AgentStatusJson($OverrideJob) {
    try {
        $ipcDir = if (Get-Command Get-UsbHostIpcControlDir -ErrorAction SilentlyContinue) { Get-UsbHostIpcControlDir } else { '' }
        $useHostIpc = -not [string]::IsNullOrWhiteSpace($ipcDir)
        $cfg = Read-UsbConfig
        $prevRaw = ''
        if ($useHostIpc) {
            $statusPath = Join-Path $ipcDir 'status.json'
            if (Test-Path -LiteralPath $statusPath -PathType Leaf) {
                $stItem = Get-Item -LiteralPath $statusPath -Force -ErrorAction SilentlyContinue
                if ($stItem -and (-not $stItem.PSIsContainer) -and (($stItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                    $prevRaw = [System.IO.File]::ReadAllText($statusPath, $Utf8NoBom)
                }
            }
        } else {
            $prevRaw = Invoke-ControlDirSh 'cat /var/lib/oscar/.moduledata/usb-backup-control/status.json 2>/dev/null || true'
        }
        $activeJob = $OverrideJob
        $cachedSnap = $null
        if (-not [string]::IsNullOrWhiteSpace($prevRaw)) {
            try {
                $prevObj = $prevRaw | ConvertFrom-Json
                if ($null -eq $activeJob -and $prevObj.PSObject.Properties['activeJob']) {
                    $activeJob = $prevObj.activeJob
                }
                if ($prevObj.PSObject.Properties['latestSnapshot']) {
                    $cachedSnap = $prevObj.latestSnapshot
                }
            } catch {}
        }

        $configured = ($null -ne $cfg)
        $mode = if ($configured) { [string]$cfg.mode } else { 'unconfigured' }
        $interval = if ($configured) { [int]$cfg.intervalMinutes } else { 15 }
        $mountPath = if ($configured) { [string]$cfg.targetPath } else { '' }
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        $timerActive = ($null -ne $task -and [string]$task.State -ne 'Disabled')
        $keyPresent = Test-Path -LiteralPath (Join-Path $ScriptRoot 'secrets\backup-key.txt')

        $driveState = 'UNCONFIGURED'
        $totalBytes = [int64]0; $freeBytes = [int64]0; $usedBytes = [int64]0
        $latestSnap = $cachedSnap

        if ($configured) {
            if (Test-DriveAttached $cfg) {
                $driveState = 'ATTACHED'
                $dl = ([string]$cfg.driveLetter -replace ':','').Trim()
                if (-not [string]::IsNullOrWhiteSpace($dl)) {
                    $vol = Get-Volume -DriveLetter $dl -ErrorAction SilentlyContinue
                    if ($vol) {
                        $totalBytes = [int64]$vol.Size
                        $freeBytes = [int64]$vol.SizeRemaining
                        $usedBytes = [Math]::Max([int64]0, $totalBytes - $freeBytes)
                    }
                }
                $latestFile = Join-Path $mountPath 'OSCAR-Backup\LATEST'
                if (Test-Path -LiteralPath $latestFile) {
                    $snapId = Get-EnvFileValue $latestFile 'snapshot_id' ''
                    if ($snapId -cmatch '^[A-Za-z0-9._-]{1,128}$' -and (-not $snapId.StartsWith('.')) -and (-not $snapId.Contains('..'))) {
                        $epFile = Join-Path $mountPath "OSCAR-Backup\snapshots\$snapId\epoch.json"
                        if (Test-Path -LiteralPath $epFile) {
                            $epItem = Get-Item -LiteralPath $epFile -Force -ErrorAction SilentlyContinue
                            if ($epItem -and (-not $epItem.PSIsContainer) -and (($epItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                                $latestSnap = Get-Content -LiteralPath $epFile -Raw | ConvertFrom-Json
                            }
                        }
                    }
                }
            } else {
                $diskOffline = $false
                if ([int]$cfg.diskNumber -ge 0) {
                    $d = Get-Disk -Number ([int]$cfg.diskNumber) -ErrorAction SilentlyContinue
                    if ($d -and $d.IsOffline) { $diskOffline = $true }
                }
                if ($diskOffline -or (Test-Path -LiteralPath (Join-Path $mountPath '.oscar-ejected'))) {
                    $driveState = 'SAFE_TO_UNPLUG'
                } else {
                    $driveState = 'DETACHED'
                }
            }
        }

        $statusObj = [ordered]@{
            agentActive      = $true
            hostPlatform     = 'windows'
            updatedAt        = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            configured       = $configured
            mode             = $mode
            intervalMinutes  = $interval
            mountPath        = $mountPath
            filesystem       = 'ntfs'
            fsUuid           = ''
            timerActive      = $timerActive
            driveState                = $driveState
            backupKeyPresent          = $keyPresent
            bridgeKeyExportAuthorized = (Test-BridgeKeyExportAuthorized)
            driveTotalBytes           = $totalBytes
            driveFreeBytes   = $freeBytes
            backupUsedBytes  = $usedBytes
            latestSnapshot   = $latestSnap
            candidateDrives  = @(Get-CandidateDrivesArray $cfg)
            activeJob        = $activeJob
        }
        $json = ($statusObj | ConvertTo-Json -Depth 6).Replace("`r`n", "`n") + "`n"
        if ($useHostIpc) {
            Write-UsbAtomicUtf8 -Path (Join-Path $ipcDir 'status.json') -Content $json
        } else {
            Invoke-ControlDirSh 'mkdir -p /var/lib/oscar/.moduledata/usb-backup-control && cat >/var/lib/oscar/.moduledata/usb-backup-control/.status.tmp && mv -f /var/lib/oscar/.moduledata/usb-backup-control/.status.tmp /var/lib/oscar/.moduledata/usb-backup-control/status.json' $json | Out-Null
        }
    } catch {}
}

function Invoke-AgentTick([switch]$StatusOnly) {
    Assert-Administrator
    $ipcDir = if (Get-Command Get-UsbHostIpcControlDir -ErrorAction SilentlyContinue) { Get-UsbHostIpcControlDir } else { '' }
    $useHostIpc = -not [string]::IsNullOrWhiteSpace($ipcDir)
    $reqRaw = ''
    if ($useHostIpc) {
        # Zero-idle-poll native NTFS host-ipc mode: ZERO docker ps / docker exec when idle!
        $cutoffUtc = [DateTime]::UtcNow.AddMinutes(-1)
        foreach ($esc in @(Get-ChildItem -LiteralPath $ipcDir -File -Filter 'escrow-*.key' -ErrorAction SilentlyContinue)) {
            if ($esc -and (($esc.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) -and $esc.LastWriteTimeUtc -lt $cutoffUtc) {
                Remove-Item -LiteralPath $esc.FullName -Force -ErrorAction SilentlyContinue
            }
        }
        $reqPath = Join-Path $ipcDir 'request.json'
        $procPath = Join-Path $ipcDir '.processing.json'
        if (Test-Path -LiteralPath $reqPath -PathType Leaf) {
            $reqItem = Get-Item -LiteralPath $reqPath -Force -ErrorAction SilentlyContinue
            if ($reqItem -and (-not $reqItem.PSIsContainer) -and (($reqItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0)) {
                try {
                    if (Test-Path -LiteralPath $procPath) { Remove-Item -LiteralPath $procPath -Force -ErrorAction SilentlyContinue }
                    Move-Item -LiteralPath $reqPath -Destination $procPath -Force
                    $reqRaw = [System.IO.File]::ReadAllText($procPath, $Utf8NoBom)
                    Remove-Item -LiteralPath $procPath -Force -ErrorAction SilentlyContinue
                } catch {}
            }
        }
    } else {
        if ([string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId))) {
            return
        }
        Invoke-ControlDirSh 'mkdir -p /var/lib/oscar/.moduledata/usb-backup-control && find /var/lib/oscar/.moduledata/usb-backup-control -maxdepth 1 -type f -name "escrow-*.key" -mmin +1 -delete 2>/dev/null || true' | Out-Null

        $reqRaw = Invoke-ControlDirSh 'if [ -f /var/lib/oscar/.moduledata/usb-backup-control/request.json ]; then mv -f /var/lib/oscar/.moduledata/usb-backup-control/request.json /var/lib/oscar/.moduledata/usb-backup-control/.processing.json && cat /var/lib/oscar/.moduledata/usb-backup-control/.processing.json && rm -f /var/lib/oscar/.moduledata/usb-backup-control/.processing.json; fi'
    }
    if ([string]::IsNullOrWhiteSpace($reqRaw)) {
        if ($StatusOnly) { Write-AgentStatusJson $null }
        return
    }

    $req = $reqRaw | ConvertFrom-Json
    $act = ([string]$req.action).ToLowerInvariant()
    $reqId = [string]$req.requestId
    $reqBy = [string]$req.requestedBy
    $startedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    if ($act -ceq 'export-backup-key') {
        if ($reqId -match '^[A-Za-z0-9-]{8,64}$') {
            if (-not (Test-BridgeKeyExportAuthorized)) {
                $nowIso = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                Write-AgentStatusJson ([ordered]@{
                    requestId   = $reqId
                    action      = 'export-backup-key'
                    state       = 'FAILED'
                    startedAt   = $startedAt
                    finishedAt  = $nowIso
                    requestedBy = $reqBy
                    message     = 'Bridge backup-key export is disabled by default for host secret isolation. Authorize a temporary 5-minute window on the host with .\oscar.bat usb-backup authorize-key-export (or set OSCAR_ALLOW_BRIDGE_KEY_EXPORT=true), or copy secrets\backup-key.txt directly on the host.'
                })
                return
            }
            $keyPath = Ensure-BackupKey
            $keyText = [System.IO.File]::ReadAllText($keyPath)
            if ($useHostIpc) {
                Write-UsbAtomicUtf8 -Path (Join-Path $ipcDir "escrow-$reqId.key") -Content $keyText
            } else {
                Invoke-ControlDirSh "cat >/var/lib/oscar/.moduledata/usb-backup-control/.escrow.tmp && mv -f /var/lib/oscar/.moduledata/usb-backup-control/.escrow.tmp /var/lib/oscar/.moduledata/usb-backup-control/escrow-$reqId.key" $keyText | Out-Null
            }
            Write-AgentStatusJson $null
        }
        return
    }
    if ($act -ceq 'refresh-status') {
        Write-AgentStatusJson ([ordered]@{
            requestId   = $reqId
            action      = 'refresh-status'
            state       = 'SUCCEEDED'
            startedAt   = $startedAt
            finishedAt  = $startedAt
            requestedBy = $reqBy
            message     = 'Refreshed USB drive status.'
        })
        return
    }

    Write-AgentStatusJson ([ordered]@{
        requestId   = $reqId
        action      = $act
        state       = 'RUNNING'
        startedAt   = $startedAt
        requestedBy = $reqBy
        message     = "Executing $act..."
    })

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $selfScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
    $subArgs = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $selfScript)
    switch ($act) {
        'prepare-drive' {
            $dl = ([string]$req.device -replace ':','').Trim()
            $subArgs += @('prepare-drive', '-DriveLetter', $dl, '-RequireUsb', '-Mode', ([string]$req.mode), '-IntervalMinutes', "$([int]$req.intervalMinutes)")
            if (-not [bool]$req.noFormat) {
                $subArgs += @('-Format', '-Confirm', ([string]$req.confirm))
            }
        }
        'set-mode' { $subArgs += @('mode', ([string]$req.mode), '-IntervalMinutes', "$([int]$req.intervalMinutes)") }
        'sync'     { $subArgs += @('sync'); if ([bool]$req.quiesce) { $subArgs += '-Quiesce' } }
        'eject'    { $subArgs += @('eject'); if ([bool]$req.noSync) { $subArgs += '-NoSync' } }
        'attach'   { $subArgs += @('attach') }
        'verify'   { $subArgs += @('verify'); if ([bool]$req.deep) { $subArgs += '-Deep' } }
    }

    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $outputText = ''
    $rc = 0
    try {
        $outputLines = & $psExe @subArgs 2>&1
        $rc = $LASTEXITCODE
        $outputText = ($outputLines | Out-String).Trim()
    } catch {
        $rc = 1
        $outputText = $_.Exception.Message
    } finally {
        $ErrorActionPreference = $prev
    }

    $finishedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $finalState = if ($rc -eq 0) { 'SUCCEEDED' } else { 'FAILED' }
    $lastLine = @($outputText -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -Last 1
    if ([string]::IsNullOrWhiteSpace($lastLine)) { $lastLine = "Finished $act (exit $rc)." }

    Write-AgentStatusJson ([ordered]@{
        requestId   = $reqId
        action      = $act
        state       = $finalState
        startedAt   = $startedAt
        finishedAt  = $finishedAt
        requestedBy = $reqBy
        message     = [string]$lastLine
    })
}

function Invoke-AgentWatch {
    Assert-Administrator
    $pidLock = $null
    if (Get-Command Enter-OscarAgentPidLock -ErrorAction SilentlyContinue) {
        $pidLock = Enter-OscarAgentPidLock -AgentName 'oscar-usb-backup-watch' -MatchPattern 'oscar-usb-backup\.ps1.*agent-watch'
        if ($null -ne $pidLock -and (-not $pidLock.Acquired)) {
            return
        }
    }
    if (Get-Command Sync-UsbConfigReleaseRoot -ErrorAction SilentlyContinue) {
        Sync-UsbConfigReleaseRoot
    }
    try {
        $lastStatusAt = [DateTime]::MinValue
        while ($true) {
            $ipcDir = if (Get-Command Get-UsbHostIpcControlDir -ErrorAction SilentlyContinue) { Get-UsbHostIpcControlDir } else { '' }
            if (-not [string]::IsNullOrWhiteSpace($ipcDir)) {
                $doStatus = (((Get-Date) - $lastStatusAt).TotalSeconds -ge 60)
                $hasRequest = Test-Path -LiteralPath (Join-Path $ipcDir 'request.json') -PathType Leaf
                if ($hasRequest -or $doStatus) {
                    try {
                        Invoke-AgentTick -StatusOnly:$doStatus
                        if ($doStatus) { $lastStatusAt = Get-Date }
                    } catch {}
                }
                if (Get-Command Wait-OscarDirectoryChange -ErrorAction SilentlyContinue) {
                    [void](Wait-OscarDirectoryChange -DirectoryPath $ipcDir -TimeoutMs 15000 -Filter '*.json')
                } else {
                    Start-Sleep -Seconds 2
                }
            } else {
                if (-not [string]::IsNullOrWhiteSpace((Get-RunningOscarContainerId))) {
                    $doStatus = (((Get-Date) - $lastStatusAt).TotalSeconds -ge 15)
                    try {
                        Invoke-AgentTick -StatusOnly:$doStatus
                        if ($doStatus) { $lastStatusAt = Get-Date }
                    } catch {}
                }
                Start-Sleep -Seconds 2
            }
        }
    } finally {
        if ($null -ne $pidLock -and (Get-Command Exit-OscarAgentPidLock -ErrorAction SilentlyContinue)) {
            Exit-OscarAgentPidLock $pidLock.PidFile
        }
    }
}

function Invoke-InstallAgent {
    Assert-Administrator
    if (Get-Command Sync-UsbConfigReleaseRoot -ErrorAction SilentlyContinue) {
        Sync-UsbConfigReleaseRoot
    }
    $agentTaskName = 'OSCAR-UsbBackupAgent'
    if ($env:OSCAR_USB_BACKUP_SKIP_TASK -ne '1') {
        if (Get-ScheduledTask -TaskName $agentTaskName -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $agentTaskName -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $agentTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null
        }
        try {
            Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'oscar-usb-backup\.ps1' -and $_.CommandLine -match 'agent-watch' } |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        } catch {}
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $selfScript = Join-Path $ScriptRoot 'oscar-usb-backup.ps1'
        $action = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$selfScript`" agent-watch" -WorkingDirectory $ScriptRoot
        $triggerBoot = New-ScheduledTaskTrigger -AtStartup
        $triggerKeepAlive = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 8
        $principal = if (Get-Command Get-OscarAgentTaskPrincipal -ErrorAction SilentlyContinue) { Get-OscarAgentTaskPrincipal } else { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
        Register-ScheduledTask -TaskName $agentTaskName -Action $action -Trigger @($triggerBoot, $triggerKeepAlive) -Settings $settings -Principal $principal -Force | Out-Null
        Start-ScheduledTask -TaskName $agentTaskName -ErrorAction SilentlyContinue
        # Also repoint an existing continual-backup scheduled task to the active release directory,
        # synchronize its principal with the active Windows container runtime, and rewrite any
        # legacy finite RepetitionDuration triggers (such as P3650D) to indefinite repetition.
        $existingContinual = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($existingContinual) {
            $continualAction = New-ScheduledTaskAction -Execute $psExe -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$selfScript`" sync -IfAttached -Scheduled" -WorkingDirectory $ScriptRoot
            $hasFiniteDuration = $false
            $existingTriggers = if ($null -ne $existingContinual.PSObject.Properties['Triggers']) { @($existingContinual.Triggers) } else { @() }
            foreach ($tr in $existingTriggers) {
                if ($null -ne $tr -and $null -ne $tr.PSObject.Properties['Repetition'] -and $null -ne $tr.Repetition -and
                    $null -ne $tr.Repetition.PSObject.Properties['Duration'] -and -not [string]::IsNullOrWhiteSpace([string]$tr.Repetition.Duration)) {
                    $hasFiniteDuration = $true
                    break
                }
            }
            if ($hasFiniteDuration) {
                $cfgForTask = Read-UsbConfig
                $intervalMin = 15
                if ($null -ne $cfgForTask -and $cfgForTask.PSObject.Properties['intervalMinutes'] -and [int]$cfgForTask.intervalMinutes -ge 5) {
                    $intervalMin = [int]$cfgForTask.intervalMinutes
                }
                $cTriggerBoot = New-ScheduledTaskTrigger -AtStartup
                $cTriggerRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $intervalMin)
                Set-ScheduledTask -TaskName $TaskName -Action $continualAction -Trigger @($cTriggerBoot, $cTriggerRepeat) -Principal $principal | Out-Null
            } else {
                Set-ScheduledTask -TaskName $TaskName -Action $continualAction -Principal $principal | Out-Null
            }
        }
    }
    Invoke-AgentTick -StatusOnly
    Write-Host 'Installed OSCAR Windows USB backup host control agent.' -ForegroundColor Green
}

function Show-Usage {
    Write-Host @"
Usage:
  .\oscar.bat usb-backup list-drives
  .\oscar.bat usb-backup prepare-drive -DriveLetter R [-Format -Confirm FORMAT] [-Mode continual|occasional] [-IntervalMinutes 15]
  .\oscar.bat usb-backup prepare-drive -Path D:\OSCAR-USB-Backup [-Mode continual|occasional] [-IntervalMinutes 15]
  .\oscar.bat usb-backup mode <continual|occasional|disabled> [-IntervalMinutes 15]
  .\oscar.bat usb-backup sync [-Quiesce] [-IfAttached]
  .\oscar.bat usb-backup eject [-NoSync]
  .\oscar.bat usb-backup attach
  .\oscar.bat usb-backup status
  .\oscar.bat usb-backup verify [-From PATH] [-BackupKey FILE] [-Deep]
  .\oscar.bat usb-backup restore [-From PATH] [-BackupKey FILE] [-ArchiveDir PATH] -Confirm RESTORE
  .\oscar.bat usb-backup authorize-key-export [-TtlSeconds 300 | -Revoke]
  .\oscar.bat usb-backup install-agent
"@
}

switch ($Subcommand.ToLowerInvariant()) {
    'list-drives'          { Invoke-ListDrives }
    'prepare-drive'        { Invoke-PrepareDrive $RemainingArgs }
    'mode'                 { Invoke-Mode $RemainingArgs }
    'sync'                 { Invoke-Sync $RemainingArgs }
    'eject'                { Invoke-Eject $RemainingArgs }
    'attach'               { Invoke-Attach }
    'status'               { Invoke-Status }
    'verify'               { Invoke-Verify $RemainingArgs }
    'restore'              { Invoke-Restore $RemainingArgs }
    'authorize-key-export' { Invoke-AuthorizeKeyExport $RemainingArgs }
    'install-agent'        { Invoke-InstallAgent }
    'agent-tick'    { Invoke-AgentTick -StatusOnly:($RemainingArgs -contains '-StatusOnly' -or $RemainingArgs -contains '--status-only') }
    'agent-watch'   { Invoke-AgentWatch }
    'help'          { Show-Usage }
    '--help'        { Show-Usage }
    '-h'            { Show-Usage }
    default         { Fail "Unknown usb-backup subcommand: $Subcommand (run .\oscar.bat usb-backup help)" }
}
