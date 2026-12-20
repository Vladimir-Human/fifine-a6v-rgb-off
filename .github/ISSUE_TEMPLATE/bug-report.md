---
name: Bug Report
about: Report a reproducible defect in fifine-a6v-rgb.ps1 or a6v-rgb-autostart.ps1
title: "[Bug]: "
labels: bug
---

> **Privacy notice:** Do **not** paste `ContainerId` GUIDs, full USB/HID device paths, serial numbers, usernames, local paths, or raw logs. Share only the fields below.

## Environment
- **OS:** (e.g., Windows 11 24H2)
- **PowerShell version (`$PSVersionTable.PSVersion`):** (requires PowerShell 7+)
- **Script commit / release tag:**
- **A6V revision (`ChipId` / `VersionId` / interface count, if shown):**

## Mode & Redacted Error Category
- **Mode:** (`Status` / `Off` / `On` / `SelfTest` / `Install` / `Uninstall`)
- **Expected:**
- **Actual (short redacted error category, no raw log or GUID):**

## Pre-Submission Checklist
- [ ] I confirmed I am running **PowerShell 7+** (`pwsh`), not Windows PowerShell 5.1 (`powershell.exe`).
- [ ] If downloaded as a ZIP and blocked by Windows, I checked the release/hash and ran `Unblock-File .\fifine-a6v-rgb.ps1` (and `.\a6v-rgb-autostart.ps1` if used).
- [ ] I omitted `ContainerId` GUIDs, device paths, serial numbers, personal paths, and raw logs.
