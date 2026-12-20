# FIFINE AmpliGame A6V: turn off RGB without muting the microphone

[![CI](https://img.shields.io/github/actions/workflow/status/Vladimir-Human/fifine-a6v-rgb-off/ci.yml?branch=main&style=flat&label=CI)](https://github.com/Vladimir-Human/fifine-a6v-rgb-off/actions/workflows/ci.yml) [![License: MIT](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)

On the tested 3-interface Solid State System (3S) revision (`VID_3142&PID_A601`, `ChipID 0x8056`, `VersionId 0x06`), this unofficial Windows PowerShell tool switches two volatile USB HID lighting registers so the rainbow mesh stays dark while 48 kHz audio capture stays active on Windows 11. No soldering, no firmware flashing, and no writes to EEPROM or NVM. **Scope:** tested on one `3S 0x8056 / 0x06` unit under Windows 11 — not every A6V uses this hardware.

> **Dark does not mean muted.** Normally, the A6V turns its lights off only when muted. With this tool active, the mesh stays dark even while live and recording. Use your OS or recording app's mute control for privacy (or unplug the microphone for a physical disconnect).

[Русская версия](README.ru.md) · [Check your revision](#hardware-revision-check-read-first) · [Protocol and measurements](docs/protocol.md)

Download the source archive (or clone this repo), extract it, open **PowerShell 7+** (`pwsh`, not Windows PowerShell 5.1 `powershell.exe`), and run the read-only device check first:

```powershell
pwsh -NoProfile -File .\fifine-a6v-rgb.ps1 -Mode Status
```

Continue to `-Mode Off` only if `Status` reports `ChipId = 0x8056`, `VersionId = 0x06`, and a recognized policy (stop if `ConfiguredRgbPolicy` is `Unknown` or if `Status` rejects your microphone — do not force another fingerprint).

> **Downloaded as a ZIP?** If Windows marks the extracted scripts as blocked under `RemoteSigned`, verify the release/file hashes first and unblock only the named scripts: `Unblock-File .\fifine-a6v-rgb.ps1` (and `.\a6v-rgb-autostart.ps1` if you choose to inspect it). No Administrator rights are required.

![Close-up of the FIFINE AmpliGame A6V mesh showing factory rainbow lighting on the left and an unlit dark mesh on the right; audio recording was verified separately](assets/before-after.png)

## Quick Start (Windows 10/11, PowerShell 7+)

```powershell
# 1. Read-only compatibility check (0 register-data writes; still sends HID address-select reports to read)
pwsh -NoProfile -File .\fifine-a6v-rgb.ps1 -Mode Status

# 2. Switch volatile lighting registers to ForcedOff (2 register-data writes from factory; 0 if already Off)
pwsh -NoProfile -File .\fifine-a6v-rgb.ps1 -Mode Off

# 3. Restore factory lighting policy (does not force lights on while muted)
pwsh -NoProfile -File .\fifine-a6v-rgb.ps1 -Mode On

# 4. Offline mock self-test (zero hardware contact)
pwsh -NoProfile -File .\fifine-a6v-rgb.ps1 -Mode SelfTest
```

If **multiple** `3142:A601` devices with distinct `ContainerId` GUIDs are connected, the script refuses to guess and prints their GUIDs so you can target one explicitly:

```powershell
pwsh -NoProfile -File .\fifine-a6v-rgb.ps1 -Mode Off -ContainerId <your-guid>
```

If two USB root nodes share the same `ContainerId`, the script stops and asks you to disconnect the duplicate device.

## Hardware Revision Check (Read First)

FIFINE ships more than one internal chipset under the A6V model name (`VID_3142&PID_A601`):

| A6V Hardware Revision | USB Interfaces | HID Control Interface | Supported Tool |
| --- | --- | --- | --- |
| **Solid State System (3S)** (`ChipID 0x8056`, `Ver 0x06`, `FU32`) | 3 interfaces (`IF0–IF2`) | `MI_02` (5-byte Input / 5-byte Output / 0 Feature) | **This repository** |
| **Other observed 4-interface variant** (`FU5`, chipset unconfirmed) | 4 interfaces (`IF0–IF3`) | `MI_03` | [teab0www/fifine-a6-led-control](https://github.com/teab0www/fifine-a6-led-control) (different interface; macOS unmute workaround) |

`fifine-a6v-rgb.ps1` **fails closed** before any register-data write: it checks `VID=0x3142`, `PID=0xA601`, `MI_02`, `HIDP_CAPS = 5/5/0`, `ChipID == 0x8056`, `VersionId == 0x06`, and an expected `(0x0200, 0x0410)` initial pair.

## How It Works

On the tested `3S 0x8056 / 0x06` unit, `IF2` (`MI_02`, 5-byte reports) exposes two volatile PWM registers:

1. Open the volatile PWM configuration gate: `0x0200 = 0x10`
2. Set the RGB button-mode bit (bit 4): `0x0410 = 0x3D` (leaving `0x0200 = 0x10` open, because closing `0x0200 = 0x00` resets `0x0410` back to `0x2D`)

The write allowlist permits only `0x0200` in `{0x00, 0x10}` and `0x0410` in `{0x2D, 0x3D}`. Unplugging the microphone resets volatile state; this tool never writes to EEPROM or NVM. On `-Mode Off` when the mic is already at `(0x10, 0x3D)`, zero register-data writes are sent.

## Optional / Experimental Windows Autostart (`a6v-rgb-autostart.ps1`)

Because the register writes are volatile, unplugging USB or losing bus power can restore factory lighting. `a6v-rgb-autostart.ps1` is an **optional, experimental** per-user Scheduled Task (`FifineA6vRgbAutoOff`) that avoids periodic HID polling by registering:

- Windows logon trigger (launched through `wscript.exe` and a hidden UTF-16LE VBS wrapper so console windows do not pop up; child runs use `CreateNoWindow = $true`),
- Native Win32 HID interface arrival callback (`CM_Register_Notification`),
- Native Win32 sleep/resume callback (`PowerRegisterSuspendResumeNotification`).

**Verification boundary:** native callback registration, synthetic wake, and clean unregister pass `-Mode SelfTest`, and VBS quoting/Unicode checks pass offline. **Physical sleep/hibernate resume, reboot, and USB replug across other PCs have not yet been independently verified.** Install paths containing paired `%VAR%` segments (such as `%USERNAME%`) are rejected because Windows Script Host and Task Scheduler expand them even inside quotes.

```powershell
# Install and start the per-user watcher (keep both .ps1 files in a permanent folder like C:\Tools\fifine-a6v\)
pwsh -NoProfile -File .\a6v-rgb-autostart.ps1 -Mode Install

# Check task status, PID, and last log line
pwsh -NoProfile -File .\a6v-rgb-autostart.ps1 -Mode Status

# Stop the watcher and remove the Scheduled Task (checks ownership marker first)
pwsh -NoProfile -File .\a6v-rgb-autostart.ps1 -Mode Uninstall
```

## Privacy & Verification Summary

- **Dark mesh does NOT mean muted.** Check your OS or app mute indicator before assuming privacy.
- **Audio capture is untouched by this script.** It never starts, stops, mutes, or unmutes Windows audio capture.
- **What was checked (kept distinct):**
  - **Historical hardware experiment** (one physical `3S 0x8056 Ver 0x06` unit, Windows 11, live webcam crop `280x280` HSV `S>110, V>80` + Windows shared-mode 48 kHz mono PCM16):
    - **Optical soak (RGB OFF):** `38.513 s` / `193` frames, `0%` strong color pixels (vs `11.547%` max in the ON control).
    - **Continuous PCM soak (RGB OFF):** `35.013 s` / `1,680,000` samples / `3,500` packets / `0` WASAPI silent flags (peak `3,386`, RMS `35.969`). Note: `0` silent flags is not acoustic proof of audio quality or calibrated sensitivity.
    - **Dual shared-mode WASAPI clients (RGB OFF):** `432,000` samples / `900` packets each, `0` silent flags (peak `19,760` / `19,759`, RMS `171.7765` / `171.7707`). Discord, OBS, and exclusive mode were not tested.
    - **Host-toggled hardware mute negative control (RGB OFF):** while muted via host UAC1 control, `120` unflagged packets arrived with peak `1` (RMS `0.4789`); after unmute, `241` packets arrived with peak `2,401` (RMS `41.2235`), while the mesh stayed dark in both states. Physical capacitive tap-to-mute was not independently logged.
  - **Offline mock tests:** `fifine-a6v-rgb.ps1 -Mode SelfTest` checks state transitions, idempotency, `ChipID`/`VersionId` guards, unknown-state refusal, partial-write error honesty, readback mismatch, ABI struct sizes, and a 2,048-entry write-allowlist sweep (including EEPROM/eFuse/UART addresses). `a6v-rgb-autostart.ps1 -Mode SelfTest` checks native callback registration, synthetic wake, and clean unregister.
  - **Not verified:** physical capacitive tap-to-mute, physical sleep/resume/USB-replug/reboot autostart cycles, calibrated acoustic sensitivity / noise floor, USB bus packet capture, Discord/OBS/exclusive-mode capture, multiple physical A6V units, Windows 10, Linux, or macOS.

For wire framing, USB descriptor details, and an **untested** Linux/macOS read-only enumeration note, see [docs/protocol.md](docs/protocol.md).

## License & Author

MIT License — see [LICENSE](LICENSE).  
Built by [@Vladimir_Human](https://x.com/Vladimir_Human).
