#Requires -Version 7.0
# START_MODULE_CONTRACT
# PURPOSE: Safe, volatile-only RGB controller for FIFINE AmpliGame A6V (Solid State System 3S 0x8056 Ver 0x06).
# SCOPE: Read Status, force RGB Off, restore Factory RGB On, and run offline SelfTest over standard 5-byte USB HID reports.
# DEPENDS: Windows 10/11, PowerShell 7+, hid.dll, setupapi.dll, kernel32.dll, PnP Device cmdlets.
# LINKS: M-RGB-CTRL, R-VOLATILE-ONLY, R-SILICON-GUARD, R-IDEMPOTENT-BIND
# KEYWORDS: fifine, a6v, rgb, 3142, a601, 0x8056, 0x0200, 0x0410, volatile, hid
# END_MODULE_CONTRACT
# START_MODULE_MAP
# HidSetupBinder.ResolveExactHidInterfacePath - Resolves exact SetupAPI HID path for the bound MI_02 PnP node.
# RgbInvariants - Enforces VID/PID, HIDP_CAPS 5/5/0, ChipID 0x8056, VersionId 0x06, and strict 2-register write allowlist.
# RgbOperations - Executes read-only Status and verified idempotent Off/On transitions with decoupled audio shadow readback.
# RgbController - Win32 HID 5-byte register transport using UnmanagedType.U1 native BOOLEAN marshaling.
# OfflineTests.Run - Exhaustive offline mock test suite covering state machine, fail-closed guards, and allowlists.
# Resolve-TargetDevice - Dynamically binds a single unique 3142:A601 ContainerId (or validates an explicit -ContainerId).
# END_MODULE_MAP
<#
.SYNOPSIS
    Safely disables or restores the decorative RGB lighting on FIFINE AmpliGame A6V (3S 0x8056 Ver 0x06)
    while keeping live 48 kHz audio recording active.

.DESCRIPTION
    Purely volatile software control over standard 5-byte USB HID reports on IF2 (MI_02):
      - Status (default): Read-only inspection of silicon IDs and RGB registers (0 writes).
      - Off: Opens PWM config gate (0x0200 = 0x10) and sets RGB button mode bit 4 (0x0410 = 0x3D).
             Idempotent (0 writes if already Off). Zero EEPROM/flash/audio-mute writes.
      - On:  Restores factory default policy (0x0410 = 0x2D, then 0x0200 = 0x00). Idempotent.
      - SelfTest: Runs offline mock verification with zero hardware contact.

    PRIVACY NOTICE:
      A dark microphone mesh does NOT mean the microphone is muted. This tool never starts, stops,
      mutes, or unmutes audio capture. Use your OS or recording app mute control for privacy.

    COMPATIBILITY:
      Supports ONLY the 3-interface Solid State System (3S) revision:
        VID=0x3142, PID=0xA601, IF2 HID 5/5/0, ChipID=0x8056, VersionId=0x06.
      Refuses unknown silicon revisions or unrecognized initial register pairs before any write.

.PARAMETER Mode
    Operation mode: Status (default), Off, On, or SelfTest.

.PARAMETER ContainerId
    Optional Windows PnP ContainerId GUID. Required only if multiple FIFINE A6V (3142:A601)
    microphones are connected simultaneously.

.EXAMPLE
    pwsh -File .\fifine-a6v-rgb.ps1 -Mode Off

.EXAMPLE
    pwsh -File .\fifine-a6v-rgb.ps1 -Mode On

.EXAMPLE
    pwsh -File .\fifine-a6v-rgb.ps1 -Mode Status
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Off', 'On', 'SelfTest')]
    [string]$Mode = 'Status',

    [string]$ContainerId = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (-not $IsWindows) { throw 'This tool requires Windows (PowerShell 7+).' }

# START_BLOCK_CSHARP_TRANSPORT
if (-not ('FifineA6vPublicRgbV1.RgbController' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace FifineA6vPublicRgbV1 {
    [StructLayout(LayoutKind.Sequential)]
    internal struct HIDD_ATTRIBUTES {
        public int Size;
        public ushort VendorID;
        public ushort ProductID;
        public ushort VersionNumber;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct HIDP_CAPS {
        public ushort Usage;
        public ushort UsagePage;
        public ushort InputReportByteLength;
        public ushort OutputReportByteLength;
        public ushort FeatureReportByteLength;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 17)]
        public ushort[] Reserved;
        public ushort NumberLinkCollectionNodes;
        public ushort NumberInputButtonCaps;
        public ushort NumberInputValueCaps;
        public ushort NumberInputDataIndices;
        public ushort NumberOutputButtonCaps;
        public ushort NumberOutputValueCaps;
        public ushort NumberOutputDataIndices;
        public ushort NumberFeatureButtonCaps;
        public ushort NumberFeatureValueCaps;
        public ushort NumberFeatureDataIndices;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct SP_DEVICE_INTERFACE_DATA {
        public uint cbSize;
        public Guid InterfaceClassGuid;
        public uint Flags;
        public IntPtr Reserved;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct SP_DEVINFO_DATA {
        public uint cbSize;
        public Guid ClassGuid;
        public uint DevInst;
        public IntPtr Reserved;
    }

    public static class HidSetupBinder {
        private const uint DIGCF_PRESENT         = 0x00000002u;
        private const uint DIGCF_DEVICEINTERFACE = 0x00000010u;

        [DllImport("hid.dll")]
        private static extern void HidD_GetHidGuid(out Guid hidGuid);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr SetupDiGetClassDevs(
            ref Guid classGuid, string enumerator, IntPtr hwndParent, uint flags);

        [DllImport("setupapi.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetupDiEnumDeviceInterfaces(
            IntPtr devInfoSet, IntPtr devInfoData, ref Guid interfaceClassGuid,
            uint memberIndex, ref SP_DEVICE_INTERFACE_DATA devInterfaceData);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetupDiGetDeviceInterfaceDetail(
            IntPtr devInfoSet, ref SP_DEVICE_INTERFACE_DATA devInterfaceData,
            IntPtr devInterfaceDetailData, uint devInterfaceDetailDataSize,
            out uint requiredSize, ref SP_DEVINFO_DATA devInfoData);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetupDiGetDeviceInstanceId(
            IntPtr devInfoSet, ref SP_DEVINFO_DATA devInfoData,
            StringBuilder deviceInstanceId, uint deviceInstanceIdSize, out uint requiredSize);

        [DllImport("setupapi.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetupDiDestroyDeviceInfoList(IntPtr devInfoSet);

        public static string ResolveExactHidInterfacePath(string expectedHidInstanceId) {
            if (string.IsNullOrWhiteSpace(expectedHidInstanceId))
                throw new ArgumentException("expectedHidInstanceId is empty.");

            Guid hidGuid;
            HidD_GetHidGuid(out hidGuid);
            IntPtr infoSet = SetupDiGetClassDevs(ref hidGuid, null, IntPtr.Zero, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
            if (infoSet == new IntPtr(-1))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiGetClassDevs(HID) failed");

            var matches = new List<string>();
            try {
                uint idx = 0;
                while (true) {
                    var ifData = new SP_DEVICE_INTERFACE_DATA {
                        cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVICE_INTERFACE_DATA))
                    };
                    if (!SetupDiEnumDeviceInterfaces(infoSet, IntPtr.Zero, ref hidGuid, idx, ref ifData)) {
                        int err = Marshal.GetLastWin32Error();
                        if (err == 259) break; // ERROR_NO_MORE_ITEMS
                        throw new Win32Exception(err, "SetupDiEnumDeviceInterfaces failed");
                    }
                    idx++;

                    var devInfo = new SP_DEVINFO_DATA {
                        cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA))
                    };
                    uint reqSize;
                    if (!SetupDiGetDeviceInterfaceDetail(infoSet, ref ifData, IntPtr.Zero, 0, out reqSize, ref devInfo)) {
                        int sizeErr = Marshal.GetLastWin32Error();
                        if (sizeErr != 122) continue; // expect ERROR_INSUFFICIENT_BUFFER on sizing probe
                    }
                    if (reqSize < 6 || reqSize > 65536) continue;

                    IntPtr detailBuf = Marshal.AllocHGlobal((int)reqSize);
                    try {
                        // SP_DEVICE_INTERFACE_DETAIL_DATA_W: cbSize = 8 on x64, 6 on x86
                        Marshal.WriteInt32(detailBuf, IntPtr.Size == 8 ? 8 : 6);
                        if (!SetupDiGetDeviceInterfaceDetail(infoSet, ref ifData, detailBuf, reqSize, out reqSize, ref devInfo))
                            continue;

                        var instSb = new StringBuilder(512);
                        uint instReq;
                        if (!SetupDiGetDeviceInstanceId(infoSet, ref devInfo, instSb, (uint)instSb.Capacity, out instReq)) {
                            if (Marshal.GetLastWin32Error() == 122 && instReq > 0 && instReq <= 65536) {
                                instSb = new StringBuilder((int)instReq);
                                if (!SetupDiGetDeviceInstanceId(infoSet, ref devInfo, instSb, (uint)instSb.Capacity, out instReq))
                                    continue;
                            } else {
                                continue;
                            }
                        }

                        if (string.Equals(instSb.ToString(), expectedHidInstanceId, StringComparison.OrdinalIgnoreCase)) {
                            string path = Marshal.PtrToStringUni(IntPtr.Add(detailBuf, 4));
                            if (!string.IsNullOrEmpty(path)) matches.Add(path);
                        }
                    } finally {
                        Marshal.FreeHGlobal(detailBuf);
                    }
                }
            } finally {
                SetupDiDestroyDeviceInfoList(infoSet);
            }

            if (matches.Count != 1) {
                throw new InvalidOperationException(string.Format(
                    "Expected exactly 1 enabled HID interface for bound InstanceId '{0}', found {1}.",
                    expectedHidInstanceId, matches.Count));
            }
            return matches[0];
        }
    }

    public static class RgbInvariants {
        public const ushort ExpectedVid       = 0x3142;
        public const ushort ExpectedPid       = 0xA601;
        public const ushort ExpectedChipId    = 0x8056;
        public const byte   ExpectedVersionId = 0x06;
        public const ushort ExpectedInLen     = 5;
        public const ushort ExpectedOutLen    = 5;
        public const ushort ExpectedFeatLen   = 0;

        public const int  RegChipIdHi       = 0x7FF2;
        public const int  RegChipIdLo       = 0x7FF3;
        public const int  RegVersionId      = 0x7FF4;
        public const int  RegPwmGate        = 0x0200;
        public const int  RegRgbBtnMode     = 0x0410;
        public const int  RegAudioShadow    = 0x0282;

        public const byte GateClosed        = 0x00;
        public const byte GateOpen          = 0x10;
        public const byte RgbOnVal          = 0x2D;
        public const byte RgbOffVal         = 0x3D;

        public static void ValidateRegRead(int regAddr) {
            if (regAddr == RegChipIdHi || regAddr == RegChipIdLo || regAddr == RegVersionId ||
                regAddr == RegPwmGate || regAddr == RegRgbBtnMode || regAddr == RegAudioShadow)
                return;
            throw new InvalidOperationException(string.Format(
                "HARD BLOCK: register read at 0x{0:X4} is outside the minimal read allowlist.", regAddr));
        }

        // Strict 2-register / 4-value volatile allowlist (ZERO EEPROM / I2C / eFuse / audio-mute writes).
        public static void ValidateRegWrite(int regAddr, byte val, bool allowWrites) {
            if (!allowWrites)
                throw new InvalidOperationException("HARD BLOCK: register writes are disabled in read-only Status mode.");
            if (regAddr == RegPwmGate) {
                if (val == GateClosed || val == GateOpen) return;
                throw new InvalidOperationException(string.Format(
                    "HARD BLOCK: 0x0200 value 0x{0:X2} forbidden (ONLY 0x00 or 0x10 allowed).", val));
            }
            if (regAddr == RegRgbBtnMode) {
                if (val == RgbOnVal || val == RgbOffVal) return;
                throw new InvalidOperationException(string.Format(
                    "HARD BLOCK: 0x0410 value 0x{0:X2} forbidden (ONLY 0x2D or 0x3D allowed).", val));
            }
            throw new InvalidOperationException(string.Format(
                "HARD BLOCK: register write to 0x{0:X4} forbidden (ONLY volatile 0x0200 and 0x0410 allowed).", regAddr));
        }

        public static void ValidateHidCaps(ushort inLen, ushort outLen, ushort featLen) {
            if (inLen != ExpectedInLen || outLen != ExpectedOutLen || featLen != ExpectedFeatLen)
                throw new InvalidOperationException(string.Format(
                    "HARD BLOCK: Unexpected HIDP_CAPS report lengths In={0}/Out={1}/Feat={2} (expected 5/5/0).",
                    inLen, outLen, featLen));
        }

        public static void ValidateSilicon(ushort chipId, byte versionId) {
            if (chipId != ExpectedChipId)
                throw new InvalidOperationException(string.Format(
                    "HARD BLOCK: ChipID 0x{0:X4} != expected 0x{1:X4} (unsupported hardware revision).",
                    chipId, ExpectedChipId));
            if (versionId != ExpectedVersionId)
                throw new InvalidOperationException(string.Format(
                    "HARD BLOCK: VersionId 0x{0:X2} != expected 0x{1:X2} (unsupported 3S silicon revision).",
                    versionId, ExpectedVersionId));
        }
    }

    public interface IRegisterTransport {
        byte ReadReg(int addr);
        void WriteReg(int addr, byte val);
        ushort ReadChipId();
        byte ReadVersionId();
        int WriteCount { get; }
    }

    public sealed class RgbObservation {
        public ushort ChipId { get; set; }
        public byte VersionId { get; set; }
        public byte Reg0200 { get; set; }
        public byte Reg0410 { get; set; }
        public byte? AudioShadowBefore { get; set; }
        public byte? AudioShadowAfter { get; set; }
        public string AudioShadowReadError { get; set; }
        public string AudioShadowObservation {
            get {
                if (!AudioShadowAfter.HasValue) return "Unavailable";
                if (!AudioShadowBefore.HasValue) return "SnapshotOnly";
                return (AudioShadowBefore == AudioShadowAfter)
                    ? "UnchangedAtTwoSamples" : "ChangedCauseUnknown";
            }
        }
        public string Policy { get; set; }
        public string Verification { get; set; }
    }

    public static class RgbOperations {
        private static void ReadPair(IRegisterTransport tx, RgbObservation obs) {
            obs.Reg0200 = tx.ReadReg(RgbInvariants.RegPwmGate);
            obs.Reg0410 = tx.ReadReg(RgbInvariants.RegRgbBtnMode);
            if (obs.Reg0200 == RgbInvariants.GateOpen && obs.Reg0410 == RgbInvariants.RgbOffVal)
                obs.Policy = "ForcedOff";
            else if (obs.Reg0200 == RgbInvariants.GateClosed && obs.Reg0410 == RgbInvariants.RgbOnVal)
                obs.Policy = "FactoryPolicy";
            else if (obs.Reg0200 == RgbInvariants.GateOpen && obs.Reg0410 == RgbInvariants.RgbOnVal)
                obs.Policy = "FactoryValueGateOpen";
            else
                obs.Policy = "Unknown";
        }

        private static RgbObservation ReadInitial(IRegisterTransport tx) {
            var obs = new RgbObservation {
                ChipId = tx.ReadChipId(),
                VersionId = tx.ReadVersionId()
            };
            RgbInvariants.ValidateSilicon(obs.ChipId, obs.VersionId);
            ReadPair(tx, obs);
            return obs;
        }

        private static void ReadAudioObservation(IRegisterTransport tx, RgbObservation obs) {
            try { obs.AudioShadowAfter = tx.ReadReg(RgbInvariants.RegAudioShadow); }
            catch (Win32Exception e) { obs.AudioShadowReadError = e.Message; }
            catch (InvalidOperationException e) { obs.AudioShadowReadError = e.Message; }
        }

        public static RgbObservation Status(IRegisterTransport tx) {
            var obs = ReadInitial(tx);
            ReadAudioObservation(tx, obs);
            obs.Verification = "ReadOnlySnapshot";
            return obs;
        }

        private static void RequirePair(IRegisterTransport tx, RgbObservation obs, string expected) {
            ReadPair(tx, obs);
            if (obs.Policy != expected)
                throw new InvalidOperationException(string.Format(
                    "Expected policy {0}; sampled {1} (gate {2:X2}, mode {3:X2}).",
                    expected, obs.Policy, obs.Reg0200, obs.Reg0410));
        }

        public static RgbObservation Apply(IRegisterTransport tx, bool off, int shortDelayMs, int longDelayMs) {
            var obs = ReadInitial(tx);
            if (obs.Policy == "Unknown")
                throw new InvalidOperationException(string.Format(
                    "Unrecognized initial RGB pair ({0:X2}/{1:X2}); no register write attempted.",
                    obs.Reg0200, obs.Reg0410));

            string target = off ? "ForcedOff" : "FactoryPolicy";
            if (obs.Policy == target) {
                ReadAudioObservation(tx, obs);
                obs.Verification = "AlreadyAtTargetNoWrites";
                return obs;
            }

            obs.AudioShadowBefore = tx.ReadReg(RgbInvariants.RegAudioShadow);
            string stage = "initial change";
            try {
                if (off) {
                    if (obs.Policy == "FactoryPolicy") {
                        stage = "open gate";
                        tx.WriteReg(RgbInvariants.RegPwmGate, RgbInvariants.GateOpen);
                        RequirePair(tx, obs, "FactoryValueGateOpen");
                    }
                    stage = "set forced-off mode";
                    tx.WriteReg(RgbInvariants.RegRgbBtnMode, RgbInvariants.RgbOffVal);
                } else {
                    if (obs.Policy == "ForcedOff") {
                        stage = "restore factory mode value";
                        tx.WriteReg(RgbInvariants.RegRgbBtnMode, RgbInvariants.RgbOnVal);
                        RequirePair(tx, obs, "FactoryValueGateOpen");
                    }
                    stage = "close gate";
                    tx.WriteReg(RgbInvariants.RegPwmGate, RgbInvariants.GateClosed);
                }
                stage = "verify target pair";
                if (shortDelayMs > 0) Thread.Sleep(shortDelayMs);
                RequirePair(tx, obs, target);
                if (longDelayMs > 0) Thread.Sleep(longDelayMs);
                RequirePair(tx, obs, target);
            } catch (Exception e) {
                throw new InvalidOperationException(
                    "RGB result uncertain during '" + stage +
                    "'. A change may have been applied; do not retry blindly. Inspect Status. " + e.Message, e);
            }
            ReadAudioObservation(tx, obs);
            obs.Verification = "TargetPairVerifiedAtTwoSamples";
            return obs;
        }
    }

    public sealed class RgbController : IRegisterTransport, IDisposable {
        private const uint GENERIC_READ        = 0x80000000u;
        private const uint GENERIC_WRITE       = 0x40000000u;
        private const uint FILE_SHARE_RW       = 0x00000003u;
        private const uint OPEN_EXISTING       = 3u;
        private const int  HIDP_STATUS_SUCCESS = 0x00110000;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);

        // Native 1-byte Win32 BOOLEAN marshaling (UnmanagedType.U1).
        [DllImport("hid.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_GetAttributes(SafeFileHandle h, ref HIDD_ATTRIBUTES attr);

        [DllImport("hid.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr preparsedData);

        [DllImport("hid.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_FreePreparsedData(IntPtr preparsedData);

        [DllImport("hid.dll")]
        static extern int HidP_GetCaps(IntPtr preparsedData, out HIDP_CAPS caps);

        [DllImport("hid.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_GetInputReport(SafeFileHandle h, [In, Out] byte[] buf, uint len);

        [DllImport("hid.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.U1)]
        static extern bool HidD_SetOutputReport(SafeFileHandle h, [In] byte[] buf, uint len);

        private SafeFileHandle _h;
        private readonly bool _allowWrites;
        public int WriteCount { get; private set; }

        public RgbController(string hidPath, bool allowWrites) {
            _allowWrites = allowWrites;
            _h = CreateFile(hidPath, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_RW, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
            if (_h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateFile(HID) failed");

            try {
                var attr = new HIDD_ATTRIBUTES { Size = Marshal.SizeOf(typeof(HIDD_ATTRIBUTES)) };
                if (!HidD_GetAttributes(_h, ref attr)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "HidD_GetAttributes failed");
                }
                if (attr.VendorID != RgbInvariants.ExpectedVid ||
                    attr.ProductID != RgbInvariants.ExpectedPid) {
                    throw new InvalidOperationException("HID VID/PID mismatch (expected 3142:A601).");
                }

                IntPtr ppd;
                if (!HidD_GetPreparsedData(_h, out ppd)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "HidD_GetPreparsedData failed");
                }
                try {
                    HIDP_CAPS caps;
                    int status = HidP_GetCaps(ppd, out caps);
                    if (status != HIDP_STATUS_SUCCESS) {
                        throw new InvalidOperationException(string.Format("HidP_GetCaps failed (0x{0:X8}).", status));
                    }
                    RgbInvariants.ValidateHidCaps(caps.InputReportByteLength, caps.OutputReportByteLength, caps.FeatureReportByteLength);
                } finally {
                    HidD_FreePreparsedData(ppd);
                }
            } catch {
                _h.Dispose();
                _h = null;
                throw;
            }
        }

        public byte ReadReg(int addr) {
            RgbInvariants.ValidateRegRead(addr);
            byte lo = (byte)(addr & 0xFF), hi = (byte)((addr >> 8) & 0xFF);
            byte[] tx = new byte[] { 0x00, 0x60, lo, hi, 0x10 };
            if (!HidD_SetOutputReport(_h, tx, 5))
                throw new Win32Exception(Marshal.GetLastWin32Error(), string.Format("SetOutputReport(0x10) failed at 0x{0:X4}", addr));
            Thread.Sleep(2);
            byte[] rx = new byte[5];
            if (!HidD_GetInputReport(_h, rx, 5))
                throw new Win32Exception(Marshal.GetLastWin32Error(), string.Format("GetInputReport failed at 0x{0:X4}", addr));
            if (rx[0] != 0x00)
                throw new InvalidOperationException(string.Format("Unexpected report ID 0x{0:X2} at 0x{1:X4}: {2}", rx[0], addr, BitConverter.ToString(rx)));
            if (rx[3] != lo || rx[4] != hi)
                throw new InvalidOperationException(string.Format("Address echo mismatch at 0x{0:X4}: {1}", addr, BitConverter.ToString(rx)));
            return rx[2];
        }

        public ushort ReadChipId() {
            byte hi = ReadReg(RgbInvariants.RegChipIdHi);
            byte lo = ReadReg(RgbInvariants.RegChipIdLo);
            return (ushort)((hi << 8) | lo);
        }

        public byte ReadVersionId() {
            return ReadReg(RgbInvariants.RegVersionId);
        }

        public void WriteReg(int addr, byte val) {
            RgbInvariants.ValidateRegWrite(addr, val, _allowWrites);
            byte lo = (byte)(addr & 0xFF), hi = (byte)((addr >> 8) & 0xFF);
            byte[] tx1 = new byte[] { 0x00, 0x60, lo, hi, 0x10 };
            byte[] tx2 = new byte[] { 0x00, 0x60, val, 0x01, 0x20 };
            if (!HidD_SetOutputReport(_h, tx1, 5))
                throw new Win32Exception(Marshal.GetLastWin32Error(), string.Format("Write tx1 failed at 0x{0:X4}", addr));
            Thread.Sleep(2);
            if (!HidD_SetOutputReport(_h, tx2, 5))
                throw new Win32Exception(Marshal.GetLastWin32Error(), string.Format("Write tx2 failed at 0x{0:X4}", addr));
            WriteCount++;
            Thread.Sleep(2);
        }

        public void Dispose() {
            if (_h != null && !_h.IsInvalid) { _h.Dispose(); _h = null; }
        }
    }

    internal sealed class MemoryTransport : IRegisterTransport {
        internal byte Gate = 0x00, Mode = 0x2D, Audio = 0xA1;
        internal bool AudioChanges, AudioReadFailsAfterWrite, RefuseSecondWrite, DoNotLatch;
        internal ushort Chip = 0x8056;
        internal byte Version = 0x06;
        public int WriteCount { get; private set; }
        public ushort ReadChipId() { return Chip; }
        public byte ReadVersionId() { return Version; }
        public byte ReadReg(int addr) {
            RgbInvariants.ValidateRegRead(addr);
            if (addr == RgbInvariants.RegPwmGate) return Gate;
            if (addr == RgbInvariants.RegRgbBtnMode) return Mode;
            if (addr != RgbInvariants.RegAudioShadow) throw new InvalidOperationException("Unexpected mock read.");
            if (WriteCount > 0) {
                if (AudioReadFailsAfterWrite) throw new InvalidOperationException("Simulated unavailable audio shadow.");
                if (AudioChanges) return (byte)(Audio + 1);
            }
            return Audio;
        }
        public void WriteReg(int addr, byte val) {
            RgbInvariants.ValidateRegWrite(addr, val, true);
            if (WriteCount == 1 && RefuseSecondWrite)
                throw new InvalidOperationException("Simulated write refusal.");
            WriteCount++;
            if (addr == RgbInvariants.RegPwmGate) {
                Gate = val;
                if (val == 0x00) Mode = 0x2D;
            } else if (Gate == 0x10 && !DoNotLatch) {
                Mode = val;
            }
        }
    }

    public static class OfflineTests {
        private static void Need(bool ok, string label) {
            if (!ok) throw new InvalidOperationException("SelfTest FAIL: " + label);
        }
        private static bool Reject(Action action, string expected) {
            try { action(); } catch (InvalidOperationException e) { return e.Message.Contains(expected); }
            return false;
        }
        public static string Run() {
            var m = new MemoryTransport();
            Need(RgbOperations.Status(m).Policy == "FactoryPolicy" && m.WriteCount == 0, "Status zero writes");
            Need(RgbOperations.Apply(m, false, 0, 0).Verification == "AlreadyAtTargetNoWrites" && m.WriteCount == 0,
                "already factory no writes");
            Need(RgbOperations.Apply(m, true, 0, 0).Policy == "ForcedOff" && m.WriteCount == 2, "Off transition");
            Need(RgbOperations.Apply(m, true, 0, 0).Verification == "AlreadyAtTargetNoWrites" && m.WriteCount == 2,
                "already Off no writes");
            Need(RgbOperations.Apply(m, false, 0, 0).Policy == "FactoryPolicy" && m.WriteCount == 4, "On transition");

            m = new MemoryTransport { Gate = 0x10 };
            Need(RgbOperations.Apply(m, true, 0, 0).Policy == "ForcedOff" && m.WriteCount == 1, "opened gate, one Off write");
            m = new MemoryTransport { Gate = 0x10 };
            Need(RgbOperations.Apply(m, false, 0, 0).Policy == "FactoryPolicy" && m.WriteCount == 1, "opened gate, one On write");

            m = new MemoryTransport { Gate = 0x12 };
            Need(RgbOperations.Status(m).Policy == "Unknown" &&
                Reject(() => RgbOperations.Apply(m, true, 0, 0), "Unrecognized") &&
                Reject(() => RgbOperations.Apply(m, false, 0, 0), "Unrecognized") && m.WriteCount == 0, "unknown state");

            m = new MemoryTransport { Chip = 0x0170 };
            Need(Reject(() => RgbOperations.Apply(m, true, 0, 0), "ChipID") && m.WriteCount == 0, "chip mismatch");

            m = new MemoryTransport { Version = 0x05 };
            Need(Reject(() => RgbOperations.Apply(m, true, 0, 0), "VersionId") && m.WriteCount == 0, "version mismatch");

            m = new MemoryTransport { AudioChanges = true };
            var result = RgbOperations.Apply(m, true, 0, 0);
            Need(result.Policy == "ForcedOff" && result.Verification == "TargetPairVerifiedAtTwoSamples" &&
                result.AudioShadowObservation == "ChangedCauseUnknown" && result.AudioShadowAfter == 0xA2 &&
                result.AudioShadowBefore == 0xA1, "fallible audio attribution after Off");

            m = new MemoryTransport { Gate = 0x10, Mode = 0x3D, AudioChanges = true };
            result = RgbOperations.Apply(m, false, 0, 0);
            Need(result.Policy == "FactoryPolicy" && result.AudioShadowObservation == "ChangedCauseUnknown",
                "fallible audio attribution after On");

            m = new MemoryTransport { AudioReadFailsAfterWrite = true };
            result = RgbOperations.Apply(m, true, 0, 0);
            Need(result.Policy == "ForcedOff" && result.AudioShadowObservation == "Unavailable" &&
                result.AudioShadowReadError != null, "post-commit read failure is separate");

            m = new MemoryTransport { RefuseSecondWrite = true };
            Need(Reject(() => RgbOperations.Apply(m, true, 0, 0), "A change may have been applied") &&
                m.WriteCount == 1 && m.Gate == 0x10 && m.Mode == 0x2D, "partial failure not claimed clean");

            m = new MemoryTransport { DoNotLatch = true };
            Need(Reject(() => RgbOperations.Apply(m, true, 0, 0), "Expected policy"), "no false success on non-latch");

            Need(Reject(() => RgbInvariants.ValidateRegWrite(RgbInvariants.RegPwmGate, 0x10, false), "disabled"),
                "read-only wire transport blocks gate write");
            Need(Reject(() => RgbInvariants.ValidateRegWrite(RgbInvariants.RegPwmGate, 0x00, false), "disabled"),
                "read-only wire transport blocks gate close");
            Need(Reject(() => RgbInvariants.ValidateRegWrite(RgbInvariants.RegRgbBtnMode, 0x3D, false), "disabled"),
                "read-only wire transport blocks mode write");

            // Native ABI struct size invariants (verified for current process pointer width).
            Need(Marshal.SizeOf(typeof(HIDD_ATTRIBUTES)) == 12, "HIDD_ATTRIBUTES size");
            Need(Marshal.SizeOf(typeof(HIDP_CAPS)) == 64, "HIDP_CAPS size");
            int expectedSpSize = IntPtr.Size == 8 ? 32 : 28;
            Need(Marshal.SizeOf(typeof(SP_DEVICE_INTERFACE_DATA)) == expectedSpSize, "SP_DEVICE_INTERFACE_DATA size");
            Need(Marshal.SizeOf(typeof(SP_DEVINFO_DATA)) == expectedSpSize, "SP_DEVINFO_DATA size");

            RgbInvariants.ValidateHidCaps(5, 5, 0);
            Need(Reject(() => RgbInvariants.ValidateHidCaps(5, 5, 1), "HIDP_CAPS"), "wrong report length");
            foreach (int blockedRead in new[] { 0x000D, 0x000E, 0x0500, 0x0322 }) {
                Need(Reject(() => RgbInvariants.ValidateRegRead(blockedRead), "allowlist"), "no unapproved reads");
            }

            foreach (int addr in new[] { 0x0200, 0x0410, 0x0282, 0x000B, 0x000D, 0x000E, 0x0500, 0x0322 }) {
                for (int v = 0; v < 256; v++) {
                    bool allowed = (addr == 0x0200 && (v == 0x00 || v == 0x10)) ||
                                   (addr == 0x0410 && (v == 0x2D || v == 0x3D));
                    Need(Reject(() => RgbInvariants.ValidateRegWrite(addr, (byte)v, true), "HARD BLOCK") != allowed,
                        "write allowlist");
                }
            }
            return "PASS: offline mock (transitions, idempotence, ChipID/VersionId guards, unknown state, partial failure, readback, audio separation, ABI struct sizes, 2048-entry write allowlist). Zero hardware exercised.";
        }
    }
}
'@
}
# END_BLOCK_CSHARP_TRANSPORT

if ($Mode -eq 'SelfTest') {
    [FifineA6vPublicRgbV1.OfflineTests]::Run()
    return
}

# START_BLOCK_DEVICE_BINDING
function Get-DeviceContainerGuid([string]$InstanceId) {
    $prop = @(Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_ContainerId' -ErrorAction Stop)
    if ($prop.Count -ne 1 -or $null -eq $prop[0].Data) {
        throw "Cannot verify DEVPKEY_Device_ContainerId for $InstanceId."
    }
    $g = [guid]$prop[0].Data
    if ($g -eq [guid]::Empty) {
        throw "Empty DEVPKEY_Device_ContainerId returned for $InstanceId."
    }
    return $g
}

function Resolve-TargetDevice([string]$ExplicitContainerId) {
    $parsedTarget = [guid]::Empty
    $hasExplicit = -not [string]::IsNullOrWhiteSpace($ExplicitContainerId)
    if ($hasExplicit) {
        if (-not [guid]::TryParse($ExplicitContainerId, [ref]$parsedTarget) -or $parsedTarget -eq [guid]::Empty) {
            throw "Invalid -ContainerId GUID format: '$ExplicitContainerId'."
        }
    }

    $pnpErr = $null
    $roots = @(Get-PnpDevice -InstanceId 'USB\VID_3142&PID_A601\*' -PresentOnly -ErrorAction SilentlyContinue -ErrorVariable pnpErr |
        Where-Object { $_.InstanceId -match '^USB\\VID_3142&PID_A601\\[^\\]+$' })
    $unexpected = @($pnpErr | Where-Object { $_.FullyQualifiedErrorId -notmatch 'NoMatch|NotFound' })
    if ($unexpected.Count -gt 0) {
        throw "PnP USB enumeration failed: $($unexpected[0].Exception.Message)"
    }
    if ($roots.Count -eq 0) {
        throw 'No present FIFINE AmpliGame A6V (USB\VID_3142&PID_A601) device found.'
    }

    $candidates = @(foreach ($r in $roots) {
        [pscustomobject]@{
            RootInstanceId = $r.InstanceId
            ContainerId    = (Get-DeviceContainerGuid $r.InstanceId)
        }
    })

    if ($hasExplicit) {
        $matched = @($candidates | Where-Object { $_.ContainerId -eq $parsedTarget })
        if ($matched.Count -ne 1) {
            throw "Expected 1 present USB\VID_3142&PID_A601 device matching ContainerId $parsedTarget; found $($matched.Count)."
        }
        $selected = $matched[0]
    } else {
        $uniqueContainers = @($candidates | Select-Object -ExpandProperty ContainerId -Unique)
        if ($uniqueContainers.Count -ne 1) {
            $list = ($uniqueContainers | ForEach-Object { $_.ToString() }) -join ', '
            throw "Multiple FIFINE A6V (3142:A601) devices detected ($($uniqueContainers.Count)). Re-run with -ContainerId <guid> from: $list"
        }
        if ($candidates.Count -ne 1) {
            throw "Multiple USB root nodes ($($candidates.Count)) share ContainerId $($uniqueContainers[0]). Disconnect the duplicate device before retrying."
        }
        $selected = $candidates[0]
    }

    $hidErr = $null
    $hidNodes = @(Get-PnpDevice -InstanceId 'HID\VID_3142&PID_A601&MI_02\*' -PresentOnly -ErrorAction SilentlyContinue -ErrorVariable hidErr |
        Where-Object { $_.InstanceId -match '^HID\\VID_3142&PID_A601&MI_02\\' })
    $unexpectedHid = @($hidErr | Where-Object { $_.FullyQualifiedErrorId -notmatch 'NoMatch|NotFound' })
    if ($unexpectedHid.Count -gt 0) {
        throw "PnP HID enumeration failed: $($unexpectedHid[0].Exception.Message)"
    }
    $boundHid = @(foreach ($n in $hidNodes) {
        if ((Get-DeviceContainerGuid $n.InstanceId) -eq $selected.ContainerId) { $n.InstanceId }
    })

    if ($boundHid.Count -ne 1) {
        throw "Expected exactly 1 present HID MI_02 interface for ContainerId $($selected.ContainerId); found $($boundHid.Count). If your A6V uses another 4-interface IF3/FU5 revision (MI_03), see README.md."
    }

    $hidPath = [FifineA6vPublicRgbV1.HidSetupBinder]::ResolveExactHidInterfacePath($boundHid[0])
    # Re-verify container identity immediately after path resolution.
    if ((Get-DeviceContainerGuid $boundHid[0]) -ne $selected.ContainerId -or
        (Get-DeviceContainerGuid $selected.RootInstanceId) -ne $selected.ContainerId) {
        throw 'Device identity changed during binding; no command sent.'
    }

    return [pscustomobject]@{
        ContainerId = $selected.ContainerId
        HidPath     = $hidPath
    }
}
# END_BLOCK_DEVICE_BINDING

# START_BLOCK_LOCKED_EXECUTION
# Fixed lock order (RGB v1 -> sibling diagnostic v2) serializes cooperating same-session tools; this script never writes EEPROM.
$lockNames = @('Local\FifineA6vRgbCtrlV1Lock', 'Local\FifineA6vEepromBridgeV2Lock')
$opened = [System.Collections.Generic.List[System.Threading.Mutex]]::new()
$held   = [System.Collections.Generic.List[System.Threading.Mutex]]::new()
$lease  = [System.Diagnostics.Stopwatch]::StartNew()
$ctrl   = $null
try {
    foreach ($name in $lockNames) {
        $m = [System.Threading.Mutex]::new($false, $name)
        $opened.Add($m)
        $left = [Math]::Max(0, 5000 - [int]$lease.ElapsedMilliseconds)
        try {
            if (-not $m.WaitOne($left)) { throw 'FIFINE HID controller is busy; no command sent.' }
            $held.Add($m)
        } catch [System.Threading.AbandonedMutexException] {
            $held.Add($m)
            if ($Mode -ne 'Status') {
                throw 'A previous controller exited unexpectedly; no command sent. Run -Mode Status first.'
            }
        }
    }

    $target = Resolve-TargetDevice -ExplicitContainerId $ContainerId
    $allowWrites = ($Mode -ne 'Status')
    $ctrl = [FifineA6vPublicRgbV1.RgbController]::new($target.HidPath, $allowWrites)

    $state = if ($allowWrites) {
        [FifineA6vPublicRgbV1.RgbOperations]::Apply($ctrl, ($Mode -eq 'Off'), 5, 95)
    } else {
        [FifineA6vPublicRgbV1.RgbOperations]::Status($ctrl)
    }

    [pscustomobject]@{
        RequestedMode                = $Mode
        ChipId                       = ('0x{0:X4}' -f $state.ChipId)
        VersionId                    = ('0x{0:X2}' -f $state.VersionId)
        ContainerId                  = $target.ContainerId
        ConfiguredRgbPolicy          = $state.Policy
        RgbVerification              = $state.Verification
        Reg0200                      = ('0x{0:X2}' -f $state.Reg0200)
        Reg0410                      = ('0x{0:X2}' -f $state.Reg0410)
        RegisterWritesAcceptedByHost = $ctrl.WriteCount
        AudioShadowBefore            = if ($null -ne $state.AudioShadowBefore) { '0x{0:X2}' -f $state.AudioShadowBefore } else { $null }
        AudioShadowAfter             = if ($null -ne $state.AudioShadowAfter)  { '0x{0:X2}' -f $state.AudioShadowAfter }  else { $null }
        AudioShadowObservation       = $state.AudioShadowObservation
        AudioShadowReadError         = $state.AudioShadowReadError
        PcmAndPhysicalLight          = 'Not measured'
        PrivacyNotice                = 'Dark mesh does NOT indicate mute; this tool never starts or unmutes capture.'
    }
} finally {
    try {
        if ($null -ne $ctrl) { $ctrl.Dispose() }
    } finally {
        for ($i = $held.Count - 1; $i -ge 0; $i--) { $held[$i].ReleaseMutex() }
        foreach ($m in $opened) { $m.Dispose() }
    }
}
# END_BLOCK_LOCKED_EXECUTION
