#Requires -Version 7.0
# START_MODULE_CONTRACT
# PURPOSE: Portable zero-polling per-user Windows autostart watcher for FIFINE AmpliGame A6V RGB-OFF.
# SCOPE: Install, Uninstall, Status, SelfTest, and hidden resident Run triggered by logon, USB HID arrival, and sleep/wake.
# DEPENDS: Windows 10/11, PowerShell 7+, fifine-a6v-rgb.ps1 in the same directory, cfgmgr32.dll, powrprof.dll, hid.dll, wscript.exe.
# LINKS: M-AUTOSTART, R-ZERO-FLASH-AUTOSTART, R-VOLATILE-ONLY
# KEYWORDS: fifine, a6v, autostart, scheduled-task, wscript, hidden, usb-replug, sleep-wake, zero-polling
# END_MODULE_CONTRACT
# START_MODULE_MAP
# NativeEvents - Registers CM_Register_Notification (HID arrival) and PowerRegisterSuspendResumeNotification (sleep/wake).
# Resolve-PwshExecutable - Prefers current $PSHOME or Program Files pwsh.exe (warns on WindowsApps fallback).
# Invoke-ApplyRgbOff - Runs sibling fifine-a6v-rgb.ps1 -Mode Off invisibly with async pipe drain and bounded timeout.
# Write-HiddenVbsLauncher - Generates UTF-16LE sibling launch-watcher-hidden.vbs (rejecting %VAR% path segments).
# Test-WatcherCommandLine - Strict matcher verifying exact -File path and -Mode Run before stopping watchers.
# Get-RunningWatchers - Finds active resident watcher instances owned by this exact script path.
# END_MODULE_MAP
<#
.SYNOPSIS
    Zero-polling, zero-flash per-user Windows autostart watcher for FIFINE AmpliGame A6V RGB-OFF.

.DESCRIPTION
    Re-applies volatile RGB-OFF (via sibling fifine-a6v-rgb.ps1 -Mode Off) automatically on:
      1. Windows logon / reboot / Fast Startup sign-in
      2. Native Win32 USB HID arrival (CM_Register_Notification filtered to VID_3142&PID_A601&MI_02)
      3. Native Win32 Sleep / Hibernate resume (PowerRegisterSuspendResumeNotification)

    Design properties:
      - Zero periodic HID polling (event-driven wake only).
      - Zero flashing terminal windows (Scheduled Task launches via wscript.exe -> hidden VBS wrapper,
        and child reconciles use ProcessStartInfo.CreateNoWindow = $true).
      - No Administrator privileges required (per-user Interactive / Limited Scheduled Task).
      - Never fights manual 'fifine-a6v-rgb.ps1 -Mode On' until the next replug, wake, or reboot.
      - Safe uninstall protected by task description ownership marker 'FIFINE-A6V-RGB-WATCHER-V1'.

.PARAMETER Mode
    Status (default), Install, Uninstall, SelfTest, or Run.

.PARAMETER ContainerId
    Optional Windows PnP ContainerId GUID forwarded to fifine-a6v-rgb.ps1 when multiple A6V devices exist.

.EXAMPLE
    pwsh -File .\a6v-rgb-autostart.ps1 -Mode Install

.EXAMPLE
    pwsh -File .\a6v-rgb-autostart.ps1 -Mode Status

.EXAMPLE
    pwsh -File .\a6v-rgb-autostart.ps1 -Mode Uninstall
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Install', 'Uninstall', 'SelfTest', 'Run')]
    [string]$Mode = 'Status',

    [string]$ContainerId = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $IsWindows) { throw 'This tool requires Windows (PowerShell 7+).' }

$ValidatedContainerId = ''
if (-not [string]::IsNullOrWhiteSpace($ContainerId)) {
    $parsedGuid = [guid]::Empty
    if (-not [guid]::TryParse($ContainerId, [ref]$parsedGuid)) {
        throw "Invalid -ContainerId GUID format: '$ContainerId'."
    }
    $ValidatedContainerId = $parsedGuid.ToString()
}

function Resolve-PwshExecutable {
    $candidates = @(
        (Join-Path $PSHOME 'pwsh.exe'),
        'C:\Program Files\PowerShell\7\pwsh.exe',
        ((Get-Process -Id $PID).Path)
    )
    foreach ($path in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -LiteralPath $path)) {
            if ($path -match '\\WindowsApps\\') {
                Write-Warning "Using Microsoft Store pwsh.exe path ($path); Store updates can change this path."
            }
            return $path
        }
    }
    throw 'PowerShell 7 executable (pwsh.exe) not found.'
}

$ScriptDir   = Split-Path -Parent $PSCommandPath
$SelfScript  = $PSCommandPath
$RgbScript   = Join-Path $ScriptDir 'fifine-a6v-rgb.ps1'
$VbsLauncher = Join-Path $ScriptDir 'launch-watcher-hidden.vbs'
$LogPath     = Join-Path $ScriptDir 'a6v-rgb-autostart.log'
$PwshExe     = Resolve-PwshExecutable
$TaskName    = 'FifineA6vRgbAutoOff'
$TaskMarker  = 'FIFINE-A6V-RGB-WATCHER-V1'

if (-not (Test-Path -LiteralPath $RgbScript)) {
    throw "Required controller script not found next to watcher: $RgbScript"
}

# START_BLOCK_NATIVE_EVENTS
if (-not ('FifineA6vPublicWatcherV1.NativeEvents' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Threading;

namespace FifineA6vPublicWatcherV1 {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    internal struct CM_NOTIFY_FILTER_INTERFACE {
        public uint cbSize;
        public uint Flags;
        public uint FilterType;
        public uint Reserved;
        public Guid ClassGuid;
        // Pad union to full CM_NOTIFY_FILTER size (416 bytes: 16 header + 400 union).
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 384)]
        public byte[] Padding;
    }

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    internal delegate uint CmNotifyCallback(
        IntPtr hNotify, IntPtr context, uint action, IntPtr eventData, uint eventDataSize);

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    internal delegate uint PowerNotifyCallback(
        IntPtr context, uint type, IntPtr setting);

    [StructLayout(LayoutKind.Sequential)]
    internal struct DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
        public PowerNotifyCallback Callback;
        public IntPtr Context;
    }

    public sealed class NativeEvents : IDisposable {
        private const uint CM_NOTIFY_FILTER_TYPE_DEVICEINTERFACE   = 0;
        private const uint CM_NOTIFY_ACTION_DEVICEINTERFACEARRIVAL = 0;
        private const uint DEVICE_NOTIFY_CALLBACK                  = 2;
        private const uint PBT_APMRESUMESUSPEND                    = 7;
        private const uint PBT_APMRESUMEAUTOMATIC                  = 18;

        [DllImport("hid.dll")]
        private static extern void HidD_GetHidGuid(out Guid hidGuid);

        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Register_Notification(
            ref CM_NOTIFY_FILTER_INTERFACE filter, IntPtr context, CmNotifyCallback callback, out IntPtr notifyContext);

        [DllImport("cfgmgr32.dll")]
        private static extern uint CM_Unregister_Notification(IntPtr notifyContext);

        [DllImport("powrprof.dll")]
        private static extern uint PowerRegisterSuspendResumeNotification(
            uint flags, ref DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS recipient, out IntPtr registrationHandle);

        [DllImport("powrprof.dll")]
        private static extern uint PowerUnregisterSuspendResumeNotification(IntPtr registrationHandle);

        // Pin delegates for instance lifetime so GC never collects native callbacks.
        private readonly CmNotifyCallback _cmCb;
        private readonly PowerNotifyCallback _pwrCb;
        private readonly ConcurrentQueue<string> _reasons = new ConcurrentQueue<string>();
        private readonly AutoResetEvent _signal = new AutoResetEvent(false);

        private IntPtr _cmHandle  = IntPtr.Zero;
        private IntPtr _pwrHandle = IntPtr.Zero;
        private bool _disposed;

        public NativeEvents() {
            _cmCb  = new CmNotifyCallback(OnCmEvent);
            _pwrCb = new PowerNotifyCallback(OnPowerEvent);

            Guid hidGuid;
            HidD_GetHidGuid(out hidGuid);
            var filter = new CM_NOTIFY_FILTER_INTERFACE {
                cbSize     = (uint)Marshal.SizeOf(typeof(CM_NOTIFY_FILTER_INTERFACE)),
                Flags      = 0,
                FilterType = CM_NOTIFY_FILTER_TYPE_DEVICEINTERFACE,
                Reserved   = 0,
                ClassGuid  = hidGuid,
                Padding    = new byte[384]
            };

            uint cmRc = CM_Register_Notification(ref filter, IntPtr.Zero, _cmCb, out _cmHandle);
            if (cmRc != 0)
                throw new InvalidOperationException(string.Format("CM_Register_Notification failed (CR=0x{0:X}).", cmRc));

            var pwrParam = new DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
                Callback = _pwrCb,
                Context  = IntPtr.Zero
            };
            uint pwrRc = PowerRegisterSuspendResumeNotification(DEVICE_NOTIFY_CALLBACK, ref pwrParam, out _pwrHandle);
            if (pwrRc != 0) {
                CM_Unregister_Notification(_cmHandle);
                _cmHandle = IntPtr.Zero;
                throw new InvalidOperationException(string.Format("PowerRegisterSuspendResumeNotification failed (err={0}).", pwrRc));
            }
        }

        private uint OnCmEvent(IntPtr hNotify, IntPtr context, uint action, IntPtr eventData, uint eventDataSize) {
            try {
                if (action == CM_NOTIFY_ACTION_DEVICEINTERFACEARRIVAL && eventData != IntPtr.Zero && eventDataSize > 24) {
                    // CM_NOTIFY_EVENT_DATA: FilterType(4) + Reserved(4) + ClassGuid(16) = offset 24 for SymbolicLink WCHAR[].
                    if ((uint)Marshal.ReadInt32(eventData, 0) != CM_NOTIFY_FILTER_TYPE_DEVICEINTERFACE) return 0;
                    int charCount = (int)((eventDataSize - 24) / 2);
                    if (charCount <= 0) return 0;
                    string raw = Marshal.PtrToStringUni(IntPtr.Add(eventData, 24), charCount) ?? string.Empty;
                    int nul = raw.IndexOf('\0');
                    string link = nul >= 0 ? raw.Substring(0, nul) : raw;
                    if (link.IndexOf("VID_3142&PID_A601&MI_02", StringComparison.OrdinalIgnoreCase) >= 0) {
                        _reasons.Enqueue("hid_arrival");
                        _signal.Set();
                    }
                }
            } catch { /* never throw across native callback boundary */ }
            return 0;
        }

        private uint OnPowerEvent(IntPtr context, uint type, IntPtr setting) {
            try {
                if (type == PBT_APMRESUMEAUTOMATIC || type == PBT_APMRESUMESUSPEND) {
                    _reasons.Enqueue("power_resume:" + type);
                    _signal.Set();
                }
            } catch { /* never throw across native callback boundary */ }
            return 0;
        }

        public void TriggerSynthetic(string reason) {
            _reasons.Enqueue(reason);
            _signal.Set();
        }

        public string WaitNext(int timeoutMs) {
            if (_reasons.TryDequeue(out string immediate)) return immediate;
            if (!_signal.WaitOne(timeoutMs)) return null;
            string last = null;
            while (_reasons.TryDequeue(out string r)) last = r;
            return last;
        }

        public void Dispose() {
            if (_disposed) return;
            _disposed = true;
            if (_pwrHandle != IntPtr.Zero) {
                PowerUnregisterSuspendResumeNotification(_pwrHandle);
                _pwrHandle = IntPtr.Zero;
            }
            if (_cmHandle != IntPtr.Zero) {
                CM_Unregister_Notification(_cmHandle);
                _cmHandle = IntPtr.Zero;
            }
            _signal.Dispose();
        }
    }
}
'@
}
# END_BLOCK_NATIVE_EVENTS

# START_BLOCK_HELPERS
function Write-WatcherLog([string]$Message) {
    try {
        $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        $lines = @()
        if (Test-Path -LiteralPath $LogPath) {
            $lines = @(Get-Content -LiteralPath $LogPath -ErrorAction SilentlyContinue)
        }
        $lines += $line
        if ($lines.Count -gt 60) { $lines = $lines[($lines.Count - 60)..($lines.Count - 1)] }
        [System.IO.File]::WriteAllLines($LogPath, $lines, [System.Text.UTF8Encoding]::new($false))
    } catch {
        # Keep the resident watcher alive if the install folder is temporarily read-only.
    }
}

function Invoke-ApplyRgbOff([string]$Reason) {
    $delays = @(0, 2000, 5000)
    foreach ($d in $delays) {
        if ($d -gt 0) { Start-Sleep -Milliseconds $d }
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $PwshExe
        $psi.ArgumentList.Add('-NoProfile')
        $psi.ArgumentList.Add('-NonInteractive')
        $psi.ArgumentList.Add('-WindowStyle')
        $psi.ArgumentList.Add('Hidden')
        $psi.ArgumentList.Add('-File')
        $psi.ArgumentList.Add($RgbScript)
        $psi.ArgumentList.Add('-Mode')
        $psi.ArgumentList.Add('Off')
        if (-not [string]::IsNullOrEmpty($ValidatedContainerId)) {
            $psi.ArgumentList.Add('-ContainerId')
            $psi.ArgumentList.Add($ValidatedContainerId)
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true

        $proc = $null
        try {
            $proc = [System.Diagnostics.Process]::Start($psi)
            if ($null -eq $proc) {
                Write-WatcherLog "RETRY ($Reason, delay=${d}ms): failed to start pwsh.exe."
                continue
            }
            # Drain both pipes asynchronously before WaitForExit to prevent buffer deadlock.
            $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
            $stderrTask = $proc.StandardError.ReadToEndAsync()
            if (-not $proc.WaitForExit(30000)) {
                try { $proc.Kill() } catch {}
                try { $null = $proc.WaitForExit(2000) } catch {}
                Write-WatcherLog "STOP ($Reason, delay=${d}ms): fifine-a6v-rgb.ps1 timed out after 30s (outcome uncertain; no automatic retry)."
                return $false
            }
            $null = [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), 2000)
            $stdout = if ($stdoutTask.IsCompletedSuccessfully) { $stdoutTask.Result } else { '' }
            $stderr = if ($stderrTask.IsCompletedSuccessfully) { $stderrTask.Result } else { '' }
            $code = $proc.ExitCode
        } catch {
            Write-WatcherLog "STOP ($Reason, delay=${d}ms): unexpected child error (no automatic retry): $($_.Exception.Message)"
            return $false
        } finally {
            if ($null -ne $proc) { $proc.Dispose() }
        }

        $flat = ((($stdout + ' ' + $stderr) -replace '\x1B\[[0-9;]*[A-Za-z]', '') -replace '\r?\n', ' ').Trim()
        if ($code -eq 0) {
            Write-WatcherLog "OK ($Reason, delay=${d}ms): $flat"
            return $true
        }
        # Stop immediately on deterministic safety/compatibility/uncertainty blocks rather than retrying.
        if ($flat -match 'Unrecognized initial|HARD BLOCK|ChipID|VersionId|Multiple FIFINE|previous controller exited|Expected exactly 1 present HID MI_02|Device identity changed|RGB result uncertain|A change may have been applied') {
            Write-WatcherLog "STOP ($Reason): $flat"
            return $false
        }
        Write-WatcherLog "RETRY ($Reason, delay=${d}ms, exit=$code): $flat"
    }
    return $false
}

function Write-HiddenVbsLauncher {
    # Both WScript.Shell.Run and Task Scheduler ExecAction expand paired %VAR% tokens even inside quotes.
    foreach ($candidatePath in @($PwshExe, $SelfScript)) {
        if ($candidatePath -match '%[^%\\/:*?"<>|]+%') {
            throw "Refusing to create autostart launcher: path contains environment-variable-shaped segment (%NAME%): '$candidatePath'."
        }
    }
    $escapedPwsh = $PwshExe.Replace('"', '""')
    $escapedSelf = $SelfScript.Replace('"', '""')
    $extraArg = if (-not [string]::IsNullOrEmpty($ValidatedContainerId)) {
        " -ContainerId $ValidatedContainerId"
    } else {
        ''
    }
    $vbs = @(
        'Set sh = CreateObject("WScript.Shell")',
        ("sh.Run """"""{0}"""" -NoProfile -NonInteractive -WindowStyle Hidden -File """"{1}"""" -Mode Run{2}"", 0, False" -f $escapedPwsh, $escapedSelf, $extraArg)
    )
    # UTF-16 LE with BOM so wscript.exe preserves Unicode/Cyrillic paths (ANSI fallback mangles UTF-8 no-BOM).
    [System.IO.File]::WriteAllLines($VbsLauncher, $vbs, [System.Text.Encoding]::Unicode)
}

function Test-WatcherCommandLine([string]$CommandLine, [string]$ExpectedScriptPath) {
    if ([string]::IsNullOrWhiteSpace($CommandLine) -or [string]::IsNullOrWhiteSpace($ExpectedScriptPath)) {
        return $false
    }
    $escapedSelf = [regex]::Escape([System.IO.Path]::GetFullPath($ExpectedScriptPath))
    $prefix = '^(?:"[^"]+"|\S+)(?:\s+(?:-NoProfile|-NoLogo|-NonInteractive|-WindowStyle\s+(?:"[^"]+"|\S+)|-ExecutionPolicy\s+(?:"[^"]+"|\S+)|-WorkingDirectory\s+(?:"[^"]+"|\S+)))*'
    $modePart = '-Mode\s+(?:"Run"|Run)'
    $cidPart = '(?:\s+-ContainerId\s+(?:"[^"]+"|\S+))?'
    $pattern = '(?i)' + $prefix + '\s+-File\s+(?:"' + $escapedSelf + '"|' + $escapedSelf + ')\s+' + $modePart + $cidPart + '\s*$'
    return $CommandLine -match $pattern
}

function Get-RunningWatchers {
    @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
        Where-Object {
            $_.ProcessId -ne $PID -and
            (Test-WatcherCommandLine -CommandLine $_.CommandLine -ExpectedScriptPath $SelfScript)
        })
}
# END_BLOCK_HELPERS

# START_BLOCK_DISPATCH
switch ($Mode) {
    'SelfTest' {
        $ev = [FifineA6vPublicWatcherV1.NativeEvents]::new()
        try {
            $ev.TriggerSynthetic('selftest_ping')
            $got = $ev.WaitNext(1000)
            if ($got -ne 'selftest_ping') { throw "Expected selftest_ping, got '$got'" }
            $none = $ev.WaitNext(50)
            if ($null -ne $none) { throw "Expected null timeout, got '$none'" }
        } finally {
            $ev.Dispose()
        }
        'PASS: a6v-rgb-autostart SelfTest (CM_Register_Notification=0, PowerRegisterSuspendResumeNotification=0, synthetic wake & clean unregister; zero hardware writes, zero Scheduled Task mutation).'
        return
    }

    'Status' {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        $procs = @(Get-RunningWatchers)
        [pscustomobject]@{
            TaskRegistered = ($null -ne $task)
            TaskState      = if ($task) { $task.State.ToString() } else { 'Absent' }
            TaskMarkerOk   = ($null -ne $task -and $task.Description -like "*$TaskMarker*")
            WatcherRunning = ($procs.Count -gt 0)
            WatcherPids    = ($procs | ForEach-Object ProcessId) -join ','
            PwshExe        = $PwshExe
            LogPath        = $LogPath
            LastLogLine    = if (Test-Path -LiteralPath $LogPath) { (Get-Content -LiteralPath $LogPath -Tail 1) } else { '(none)' }
        }
        return
    }

    'Uninstall' {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $task -and $task.Description -notlike "*$TaskMarker*") {
            throw "Refusing to remove task '$TaskName': missing expected ownership marker '$TaskMarker'."
        }
        $procs = @(Get-RunningWatchers)
        foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        $removed = $false
        if ($null -ne $task) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
            $removed = $true
        }
        if ($removed -and (Test-Path -LiteralPath $VbsLauncher)) {
            Remove-Item -LiteralPath $VbsLauncher -Force -ErrorAction SilentlyContinue
        }
        [pscustomobject]@{
            Mode         = 'Uninstall'
            StoppedProcs = $procs.Count
            TaskRemoved  = $removed
        }
        return
    }

    'Install' {
        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $existing -and $existing.Description -notlike "*$TaskMarker*") {
            throw "Refusing to overwrite unrelated task '$TaskName' without ownership marker '$TaskMarker'."
        }
        $wscriptExe = Join-Path $env:SystemRoot 'System32\wscript.exe'
        if (-not (Test-Path -LiteralPath $wscriptExe)) { throw "wscript.exe not found at $wscriptExe" }
        Write-HiddenVbsLauncher

        $userPrincipal = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $action    = New-ScheduledTaskAction -Execute $wscriptExe -Argument "//B //Nologo `"$VbsLauncher`""
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $userPrincipal
        $principal = New-ScheduledTaskPrincipal -UserId $userPrincipal -LogonType Interactive -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -Hidden -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

        # Register with -Force so an update failure never leaves the previous owned task deleted.
        $null = Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
            -Settings $settings -Force -Description "FIFINE AmpliGame A6V RGB Auto-Off Watcher [$TaskMarker] (Logon + HID arrival + Sleep/Wake; no periodic HID polling)"

        foreach ($p in @(Get-RunningWatchers)) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-ScheduledTask -TaskName $TaskName

        $procs = @()
        $waitSw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($waitSw.ElapsedMilliseconds -lt 10000) {
            $procs = @(Get-RunningWatchers)
            if ($procs.Count -ge 1) { break }
            Start-Sleep -Milliseconds 250
        }
        $verifyTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        if ($procs.Count -lt 1) { throw 'Scheduled task started, but watcher process did not appear within 10s.' }
        [pscustomobject]@{
            Mode        = 'Install'
            TaskName    = $verifyTask.TaskName
            TaskState   = $verifyTask.State.ToString()
            Trigger     = 'AtLogOn (resident native HID arrival + Sleep/Wake callbacks, no periodic HID polling)'
            PwshExe     = $PwshExe
            WatcherPids = ($procs | ForEach-Object ProcessId) -join ','
            LastLogLine = if (Test-Path -LiteralPath $LogPath) { (Get-Content -LiteralPath $LogPath -Tail 1) } else { '(pending)' }
        }
        return
    }

    'Run' {
        $singleton = [System.Threading.Mutex]::new($false, 'Local\FifineA6vRgbWatcherSingleton')
        $gotLock = $false
        try {
            try { $gotLock = $singleton.WaitOne(0) }
            catch [System.Threading.AbandonedMutexException] { $gotLock = $true }
            if (-not $gotLock) { return }

            # Subscribe BEFORE initial reconcile so no arrival between startup & subscribe is missed.
            $ev = [FifineA6vPublicWatcherV1.NativeEvents]::new()
            try {
                Write-WatcherLog "STARTED (PID=$PID): native HID arrival + power resume callbacks registered."
                $null = Invoke-ApplyRgbOff 'startup'
                while ($true) {
                    $reason = $ev.WaitNext(-1)
                    if ($null -ne $reason) {
                        Start-Sleep -Milliseconds 1200 # debounce burst
                        $null = Invoke-ApplyRgbOff $reason
                    }
                }
            } finally {
                $ev.Dispose()
                Write-WatcherLog "STOPPED (PID=$PID)."
            }
        } finally {
            if ($gotLock) { $singleton.ReleaseMutex() }
            $singleton.Dispose()
        }
    }
}
# END_BLOCK_DISPATCH
