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
# Get-InstallId - Computes deterministic installation identity hash from canonical script path.
# Test-VbsOwnedByInstall - Verifies an existing launch-watcher-hidden.vbs belongs to this exact installation.
# Test-TaskOwnedByInstall - Verifies Task Scheduler entry path, description marker, install ID, and action match this installation.
# Invoke-ApplyRgbOff - Runs sibling fifine-a6v-rgb.ps1 -Mode Off invisibly with async pipe drain and bounded timeout.
# Write-HiddenVbsLauncher - Generates UTF-16LE sibling launch-watcher-hidden.vbs with ownership header (rejecting %VAR% path segments).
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
    if (-not [guid]::TryParse($ContainerId, [ref]$parsedGuid) -or $parsedGuid -eq [guid]::Empty) {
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

function Get-InstallId([string]$ScriptPath) {
    $canonical = [System.IO.Path]::GetFullPath($ScriptPath).ToLowerInvariant()
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($canonical))
    return [Convert]::ToHexString($hash).Substring(0, 12)
}

$ScriptDir    = Split-Path -Parent $PSCommandPath
$SelfScript   = [System.IO.Path]::GetFullPath($PSCommandPath)
$RgbScript    = Join-Path $ScriptDir 'fifine-a6v-rgb.ps1'
$VbsLauncher  = [System.IO.Path]::GetFullPath((Join-Path $ScriptDir 'launch-watcher-hidden.vbs'))
$LogPath      = Join-Path $ScriptDir 'a6v-rgb-autostart.log'
$PwshExe      = Resolve-PwshExecutable
$TaskName     = 'FifineA6vRgbAutoOff'
$TaskPath     = '\'
$TaskMarker   = 'FIFINE-A6V-RGB-WATCHER-V1'
$InstallId    = Get-InstallId $SelfScript
$InstallToken = "$TaskMarker;INSTALL=$InstallId"

if (-not (Test-Path -LiteralPath $RgbScript)) {
    throw "Required controller script not found next to watcher: $RgbScript"
}

# START_BLOCK_NATIVE_EVENTS
if (-not ('FifineA6vPublicWatcherV2.NativeEvents' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Threading;

namespace FifineA6vPublicWatcherV2 {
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

        public uint LastPowerUnregisterStatus { get; private set; }
        public uint LastCmUnregisterStatus { get; private set; }

        public void TriggerSynthetic(string reason) {
            _reasons.Enqueue(reason);
            _signal.Set();
        }

        public string WaitNext(int timeoutMs) {
            if (_reasons.TryDequeue(out string immediate)) {
                // Consume any leftover signal when draining immediately so the next wait genuinely waits.
                _signal.WaitOne(0);
                return immediate;
            }
            if (!_signal.WaitOne(timeoutMs)) return null;
            string last = null;
            while (_reasons.TryDequeue(out string r)) last = r;
            return last;
        }

        public void Dispose() {
            if (_disposed) return;
            _disposed = true;
            if (_pwrHandle != IntPtr.Zero) {
                LastPowerUnregisterStatus = PowerUnregisterSuspendResumeNotification(_pwrHandle);
                _pwrHandle = IntPtr.Zero;
            }
            if (_cmHandle != IntPtr.Zero) {
                LastCmUnregisterStatus = CM_Unregister_Notification(_cmHandle);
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
                Write-WatcherLog "HALT ($Reason, delay=${d}ms): fifine-a6v-rgb.ps1 timed out after 30s (outcome uncertain; suspending auto-reapply)."
                return 'Halt'
            }
            $streamsDone = [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($stdoutTask, $stderrTask), 2000)
            $stdout = if ($stdoutTask.IsCompletedSuccessfully) { $stdoutTask.Result } else { '' }
            $stderr = if ($stderrTask.IsCompletedSuccessfully) { $stderrTask.Result } else { '' }
            $code = $proc.ExitCode
        } catch {
            Write-WatcherLog "HALT ($Reason, delay=${d}ms): unexpected child error (suspending auto-reapply): $($_.Exception.Message)"
            return 'Halt'
        } finally {
            if ($null -ne $proc) { $proc.Dispose() }
        }

        $flat = ((($stdout + ' ' + $stderr) -replace '\x1B\[[0-9;]*[A-Za-z]', '') -replace '\r?\n', ' ').Trim()
        if ($code -eq 0) {
            Write-WatcherLog "OK ($Reason, delay=${d}ms): $flat"
            return 'Ok'
        }
        if (-not $streamsDone) {
            Write-WatcherLog "HALT ($Reason, delay=${d}ms, exit=$code): incomplete child output (suspending auto-reapply)."
            return 'Halt'
        }
        # Halt auto-reapply on deterministic safety/compatibility/uncertainty blocks rather than retrying or replaying queued bursts.
        if ($flat -match 'Unrecognized initial|HARD BLOCK|ChipID|VersionId|Multiple FIFINE|Multiple USB root|previous controller exited|Expected exactly 1 present HID MI_02|Device identity changed|RGB result uncertain|A change may have been applied') {
            Write-WatcherLog "HALT ($Reason): $flat"
            return 'Halt'
        }
        Write-WatcherLog "RETRY ($Reason, delay=${d}ms, exit=$code): $flat"
    }
    return 'TransientFailed'
}

function Test-VbsOwnedByInstall([string]$LauncherPath, [string]$ExpectedInstallToken) {
    if (-not (Test-Path -LiteralPath $LauncherPath)) { return $true }
    try {
        $raw = [System.IO.File]::ReadAllBytes($LauncherPath)
        if ($raw.Length -lt 2 -or $raw[0] -ne 0xFF -or $raw[1] -ne 0xFE) { return $false }
        $firstLine = ([System.IO.File]::ReadAllLines($LauncherPath, [System.Text.Encoding]::Unicode) | Select-Object -First 1)
        return ($firstLine -ceq "' $ExpectedInstallToken")
    } catch {
        return $false
    }
}

function Test-TaskOwnedByInstall($Task, [string]$ExpectedInstallToken, [string]$ExpectedLauncherPath, [string]$ExpectedTaskPath = '\') {
    if ($null -eq $Task) { return $false }
    if ($Task.TaskPath -ne $ExpectedTaskPath) { return $false }
    if ([string]::IsNullOrEmpty($Task.Description) -or -not $Task.Description.Contains("[$ExpectedInstallToken]", [System.StringComparison]::Ordinal)) {
        return $false
    }
    $actions = @($Task.Actions)
    if ($actions.Count -ne 1) { return $false }
    $act = $actions[0]
    if ([string]::IsNullOrWhiteSpace($act.Execute) -or $act.Execute -notmatch '(?i)(?:^|\\)wscript\.exe$') {
        return $false
    }
    $expectedArgs = "//B //Nologo `"$([System.IO.Path]::GetFullPath($ExpectedLauncherPath))`""
    return ($act.Arguments -ieq $expectedArgs)
}

function Write-HiddenVbsLauncher {
    # Both WScript.Shell.Run and Task Scheduler ExecAction expand paired %VAR% tokens even inside quotes.
    foreach ($candidatePath in @($PwshExe, $SelfScript)) {
        if ($candidatePath -match '%[^%\\/:*?"<>|]+%') {
            throw "Refusing to create autostart launcher: path contains environment-variable-shaped segment (%NAME%): '$candidatePath'."
        }
    }
    if (-not (Test-VbsOwnedByInstall -LauncherPath $VbsLauncher -ExpectedInstallToken $InstallToken)) {
        throw "Refusing to overwrite pre-existing launcher '$VbsLauncher': missing ownership header for this installation ($InstallId)."
    }
    $escapedPwsh = $PwshExe.Replace('"', '""')
    $escapedSelf = $SelfScript.Replace('"', '""')
    $extraArg = if (-not [string]::IsNullOrEmpty($ValidatedContainerId)) {
        " -ContainerId $ValidatedContainerId"
    } else {
        ''
    }
    $vbs = @(
        "' $InstallToken",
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
        $ev = [FifineA6vPublicWatcherV2.NativeEvents]::new()
        try {
            $ev.TriggerSynthetic('selftest_ping')
            $got = $ev.WaitNext(1000)
            if ($got -ne 'selftest_ping') { throw "Expected selftest_ping, got '$got'" }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $none = $ev.WaitNext(60)
            $sw.Stop()
            if ($null -ne $none) { throw "Expected null timeout, got '$none'" }
            if ($sw.ElapsedMilliseconds -lt 40) { throw "WaitNext returned too early ($($sw.ElapsedMilliseconds)ms); residual signal not drained." }
        } finally {
            $ev.Dispose()
        }
        if ($ev.LastCmUnregisterStatus -ne 0 -or $ev.LastPowerUnregisterStatus -ne 0) {
            throw "Native unregister returned non-zero (CM=$($ev.LastCmUnregisterStatus), Power=$($ev.LastPowerUnregisterStatus))."
        }

        # Verify installation-specific task ownership isolation (copy A vs copy B).
        $idA = Get-InstallId 'C:\Tools\copy-a\a6v-rgb-autostart.ps1'
        $idB = Get-InstallId 'C:\Tools\copy-b\a6v-rgb-autostart.ps1'
        if ($idA -eq $idB) { throw 'InstallId collision between distinct folders.' }
        $tokA = "$TaskMarker;INSTALL=$idA"
        $tokB = "$TaskMarker;INSTALL=$idB"
        $vbsA = 'C:\Tools\copy-a\launch-watcher-hidden.vbs'
        $vbsB = 'C:\Tools\copy-b\launch-watcher-hidden.vbs'
        $mockTaskA = [pscustomobject]@{
            TaskPath    = '\'
            Description = "Watcher [$tokA]"
            Actions     = @([pscustomobject]@{ Execute = 'C:\Windows\System32\wscript.exe'; Arguments = "//B //Nologo `"$vbsA`"" })
        }
        if (-not (Test-TaskOwnedByInstall -Task $mockTaskA -ExpectedInstallToken $tokA -ExpectedLauncherPath $vbsA)) {
            throw 'Ownership check failed on own mock task.'
        }
        if (Test-TaskOwnedByInstall -Task $mockTaskA -ExpectedInstallToken $tokB -ExpectedLauncherPath $vbsB) {
            throw 'Ownership check falsely accepted another folder''s task.'
        }
        if (Test-TaskOwnedByInstall -Task $mockTaskA -ExpectedInstallToken $tokA -ExpectedLauncherPath $vbsB) {
            throw 'Ownership check falsely accepted mismatched launcher path.'
        }

        'PASS: a6v-rgb-autostart SelfTest (CM/Power register=0 & unregister=0, synthetic wake & real wait drain, install-ownership isolation; zero hardware writes, zero Scheduled Task mutation).'
        return
    }

    'Status' {
        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
        $procs = @(Get-RunningWatchers)
        [pscustomobject]@{
            TaskRegistered    = ($null -ne $task)
            TaskState         = if ($task) { $task.State.ToString() } else { 'Absent' }
            TaskOwnedByThis   = (Test-TaskOwnedByInstall -Task $task -ExpectedInstallToken $InstallToken -ExpectedLauncherPath $VbsLauncher -ExpectedTaskPath $TaskPath)
            InstallId         = $InstallId
            WatcherRunning    = ($procs.Count -gt 0)
            WatcherPids       = ($procs | ForEach-Object ProcessId) -join ','
            PwshExe           = $PwshExe
            LogPath           = $LogPath
            LastLogLine       = if (Test-Path -LiteralPath $LogPath) { (Get-Content -LiteralPath $LogPath -Tail 1) } else { '(none)' }
        }
        return
    }

    'Uninstall' {
        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $task -and -not (Test-TaskOwnedByInstall -Task $task -ExpectedInstallToken $InstallToken -ExpectedLauncherPath $VbsLauncher -ExpectedTaskPath $TaskPath)) {
            throw "Refusing to remove task '$TaskName': it does not belong to this installation ($InstallId / $VbsLauncher). Uninstall it from its original folder."
        }
        $procs = @(Get-RunningWatchers)
        foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        $removed = $false
        if ($null -ne $task) {
            Unregister-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Confirm:$false
            $removed = $true
        }
        $vbsRemoved = $false
        if ((Test-Path -LiteralPath $VbsLauncher) -and (Test-VbsOwnedByInstall -LauncherPath $VbsLauncher -ExpectedInstallToken $InstallToken)) {
            Remove-Item -LiteralPath $VbsLauncher -Force -ErrorAction SilentlyContinue
            $vbsRemoved = $true
        }
        [pscustomobject]@{
            Mode         = 'Uninstall'
            InstallId    = $InstallId
            StoppedProcs = $procs.Count
            TaskRemoved  = $removed
            VbsRemoved   = $vbsRemoved
        }
        return
    }

    'Install' {
        $existing = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $existing -and -not (Test-TaskOwnedByInstall -Task $existing -ExpectedInstallToken $InstallToken -ExpectedLauncherPath $VbsLauncher -ExpectedTaskPath $TaskPath)) {
            throw "Refusing to overwrite task '$TaskName': it belongs to another installation or unrelated tool. Uninstall it from its original folder first."
        }
        $wscriptExe = Join-Path $env:SystemRoot 'System32\wscript.exe'
        if (-not (Test-Path -LiteralPath $wscriptExe)) { throw "wscript.exe not found at $wscriptExe" }

        $hadVbs = Test-Path -LiteralPath $VbsLauncher
        if ($hadVbs -and -not (Test-VbsOwnedByInstall -LauncherPath $VbsLauncher -ExpectedInstallToken $InstallToken)) {
            throw "Refusing to overwrite pre-existing unowned launcher '$VbsLauncher'."
        }
        $prevVbsBytes = if ($hadVbs) { [System.IO.File]::ReadAllBytes($VbsLauncher) } else { $null }
        Write-HiddenVbsLauncher

        $userPrincipal = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $action    = New-ScheduledTaskAction -Execute $wscriptExe -Argument "//B //Nologo `"$VbsLauncher`""
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $userPrincipal
        $principal = New-ScheduledTaskPrincipal -UserId $userPrincipal -LogonType Interactive -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -StartWhenAvailable -Hidden -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

        try {
            # Register with -Force so an update failure never leaves the previous owned task deleted.
            $null = Register-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
                -Settings $settings -Force -Description "FIFINE AmpliGame A6V RGB Auto-Off Watcher [$InstallToken] (Logon + HID arrival + Sleep/Wake; no periodic HID polling)"
        } catch {
            # Roll back launcher file cleanly if task registration failed.
            if ($hadVbs -and $null -ne $prevVbsBytes) {
                [System.IO.File]::WriteAllBytes($VbsLauncher, $prevVbsBytes)
            } elseif (-not $hadVbs -and (Test-Path -LiteralPath $VbsLauncher)) {
                Remove-Item -LiteralPath $VbsLauncher -Force -ErrorAction SilentlyContinue
            }
            throw
        }

        foreach ($p in @(Get-RunningWatchers)) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName

        $procs = @()
        $waitSw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($waitSw.ElapsedMilliseconds -lt 10000) {
            $procs = @(Get-RunningWatchers)
            if ($procs.Count -ge 1) { break }
            Start-Sleep -Milliseconds 250
        }
        $verifyTask = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
        if ($procs.Count -lt 1) { throw 'Scheduled task started, but watcher process did not appear within 10s.' }
        [pscustomobject]@{
            Mode        = 'Install'
            InstallId   = $InstallId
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
            $ev = [FifineA6vPublicWatcherV2.NativeEvents]::new()
            try {
                Write-WatcherLog "STARTED (PID=$PID, InstallId=$InstallId): native HID arrival + power resume callbacks registered."
                $outcome = Invoke-ApplyRgbOff 'startup'
                if ($outcome -eq 'Halt') {
                    Write-WatcherLog "SUSPENDED (PID=$PID): startup halted on fatal/uncertain result; exiting watcher until manual inspection."
                    return
                }
                while ($true) {
                    $reason = $ev.WaitNext(-1)
                    if ($null -ne $reason) {
                        Start-Sleep -Milliseconds 1200 # debounce burst
                        $outcome = Invoke-ApplyRgbOff $reason
                        if ($outcome -eq 'Halt') {
                            Write-WatcherLog "SUSPENDED (PID=$PID): event '$reason' halted on fatal/uncertain result; exiting watcher until manual inspection."
                            return
                        }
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
