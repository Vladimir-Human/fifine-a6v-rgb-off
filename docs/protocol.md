# FIFINE AmpliGame A6V (3S `0x8056` Ver `0x06`) — USB HID Protocol Notes

Unofficial, independently documented protocol observations for the volatile RGB control registers used by `fifine-a6v-rgb.ps1` on one tested unit.

## 1. Target Hardware Fingerprint

Observed on the 3-interface Solid State System (3S) revision of the FIFINE AmpliGame A6V:

- **USB VID / PID:** `0x3142` / `0xA601`
- **Configuration Descriptor:** 141 bytes, 3 interfaces:
  - `IF0`: USB Audio Control (Feature Unit `FU32` for capture mute/volume)
  - `IF1`: USB Audio Streaming (48 kHz mono 16-bit PCM)
  - `IF2` (`MI_02`): Vendor HID interface (`EP 0x83 IN`, `HIDP_CAPS`: Input = 5 bytes, Output = 5 bytes, Feature = 0 bytes)
- **Silicon ID registers:**
  - `0x7FF2` (ChipID high byte) = `0x80`
  - `0x7FF3` (ChipID low byte)  = `0x56` → `ChipID = 0x8056`
  - `0x7FF4` (VersionId)        = `0x06`

> **Revision split:** Other observed A6V units expose 4 USB interfaces (`IF0–IF3`, Feature Unit `FU5`; chipset unconfirmed). Those units do **not** use the 3S `IF2` register protocol below; see [teab0www/fifine-a6-led-control](https://github.com/teab0www/fifine-a6-led-control).

## 2. 5-Byte HID Register Framing

All register reads and writes travel over standard HID Output / Input reports on `IF2` (`Report ID = 0x00`, total length = 5 bytes).

### Read 1 Byte at 16-Bit Register Address `addr` (`lo = addr & 0xFF`, `hi = (addr >> 8) & 0xFF`)

1. Send **Output Report** (`HidD_SetOutputReport`):
   ```text
   [0x00, 0x60, lo, hi, 0x10]
   ```
2. Wait ~2 ms.
3. Read **Input Report** (`HidD_GetInputReport`):
   ```text
   [0x00, status, value, echo_lo, echo_hi]
   ```
   Verify `echo_lo == lo` and `echo_hi == hi`. The register value is `rx[2]`.

### Write 1 Byte `val` to 16-Bit Register Address `addr`

1. Select address via **Output Report**:
   ```text
   [0x00, 0x60, lo, hi, 0x10]
   ```
2. Wait ~2 ms.
3. Commit byte value via **Output Report**:
   ```text
   [0x00, 0x60, val, 0x01, 0x20]
   ```
4. Wait ~2 ms, then read back to confirm latching.

## 3. Volatile RGB Control Sequence

Only **two volatile registers** are touched:

| Register | Factory Default | RGB-OFF Target | Role |
| --- | --- | --- | --- |
| `0x0200` | `0x00` | `0x10` | PWM configuration gate (`SetConfig` enable bit) |
| `0x0410` | `0x2D` | `0x3D` | RGB button mode (`0x2D \| 0x10`, bit 4 = LEDs off) |

### Key Hardware Behavior

- **Opening `0x0200 = 0x10` is mandatory before writing `0x0410`:** when `0x0200 == 0x00`, writes to `0x0410` do not hold.
- **Keep `0x0200 = 0x10` open for RGB OFF:** closing the gate (`0x0200 = 0x00`) hardware-resets `0x0410` back to `0x2D` and turns the rainbow LEDs back on.
- **Restoring factory RGB ON:** write `0x0410 = 0x2D`, verify `(0x10, 0x2D)`, then write `0x0200 = 0x00`, verify `(0x00, 0x2D)`.
- **Power-cycle volatility:** unplugging USB or cutting USB bus power resets both volatile registers to `(0x00, 0x2D)`.
- **Audio shadow observation (`0x0282`):** read read-only for diagnostics; `fifine-a6v-rgb.ps1` never writes to audio or mute registers.
- **Why volatile only?** `fifine-a6v-rgb.ps1` intentionally avoids EEPROM/NVM writes on the tested `3S 0x8056 Ver 0x06` unit, limiting itself to two volatile lighting registers (`0x0200`, `0x0410`) that reset on USB power loss and persisted across host-toggled mute in testing. This repository does not assert hardware write-protect wiring across all A6V PCBs.

### Wire Bytes Summary

```text
Force RGB OFF:
  OUT  00 60 00 02 10    # select 0x0200
  OUT  00 60 10 01 20    # write  0x10 (open PWM config gate)
  OUT  00 60 10 04 10    # select 0x0410
  OUT  00 60 3D 01 20    # write  0x3D (set RGB off mode bit 4)

Restore Factory RGB ON:
  OUT  00 60 10 04 10    # select 0x0410
  OUT  00 60 2D 01 20    # write  0x2D (restore factory mode)
  OUT  00 60 00 02 10    # select 0x0200
  OUT  00 60 00 01 20    # write  0x00 (close PWM config gate)
```

## 4. Empirical Verification Results (Windows 11)

Verified on **one physical FIFINE AmpliGame A6V** (`3S 0x8056 Ver 0x06`, Windows 11) with webcam crop inspection (`280x280` HSV `S>110, V>80`) and Windows shared-mode WASAPI PCM16 capture (not a USB bus analyzer or calibrated acoustic reference):

| Verification Check | Observed Result |
| --- | --- |
| Continuous optical webcam soak (RGB OFF, live mic) | `38.513 s` / `193` frames, `0%` strong color pixels (vs `11.547%` max in ON control) |
| Continuous 48 kHz mono 16-bit PCM soak (RGB OFF) | `35.013 s` / `1,680,000` samples / `3,500` packets / `0` WASAPI silent flags (peak `3,386`, RMS `35.969`) |
| Dual simultaneous WASAPI shared-mode clients (RGB OFF) | `432,000` samples / `900` packets each, `0` silent flags (peak `19,760` / `19,759`, RMS `171.7765` / `171.7707`), `0%` strong RGB |
| Host-toggled hardware mute cycle (`Muted -> Live`, RGB OFF) | Muted: `120` unflagged packets, peak `1` (RMS `0.4789`); Live: `241` packets, peak `2,401` (RMS `41.2235`); mesh stayed dark in both states (physical capacitive tap not independently logged) |
| Idempotent re-run (`-Mode Off` when already `10/3D`) | `AlreadyAtTargetNoWrites`, `RegisterWritesAcceptedByHost = 0` (address-select read reports are still sent) |
| Factory restore (`-Mode On`) | Restores `(0x00, 0x2D)` factory lighting policy (does not promise light while muted) |

**Not tested:** physical capacitive mute touch, Discord/OBS/exclusive-mode capture, calibrated acoustic sensitivity / noise floor, USB bus packet capture, physical sleep/resume/reboot/USB-replug autostart cycles, second physical A6V units, Windows 10, Linux, or macOS.

## 5. Linux / macOS Read-Only Reference Note (Untested)

> **Status: Untested on Linux and macOS.** Executable register **writes** are intentionally omitted here because PyPI publishes multiple incompatible packages importing as `hid` (for example `hid` vs `hidapi`/`cython-hidapi`), and unverified write scripts should not be run blindly on untested platforms.

If you want to contribute a Linux/macOS report, start with **read-only enumeration** using the exact wire bytes in Section 2 (`[0x00, 0x60, lo, hi, 0x10]` select followed by 5-byte Input report read, checking `rx[0] == 0x00`, `rx[3] == lo`, `rx[4] == hi`):

- Target device: `VID = 0x3142`, `PID = 0xA601`, interface `IF2` (`MI_02`).
- **macOS note:** `hidapi` may report `interface_number == -1` depending on backend; inspect `usage_page` / `usage` / path carefully and confirm the interface exposes 5-byte reports.
- **Linux note:** non-root access to `/dev/hidraw*` typically requires a `udev` rule matching `idVendor=="3142"`, `idProduct=="a601"`.
- Check only `0x7FF2`/`0x7FF3` (`ChipID`) and `0x7FF4` (`VersionId`) first, and share sanitized findings (no serial numbers or device paths) via the Hardware Revision issue template.
