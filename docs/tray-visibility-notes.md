# Windows tray icon visibility notes

Goal: make Tangent's own tray icon always visible on Windows without changing
system-wide settings, ideally toggled by the Install/Uninstall actions.

## What we found

- There is no supported Win32 API to control notification-area overflow or
  per-icon visibility. `Shell_NotifyIcon` only adds/removes/updates the icon
  and supports `NOTIFYICONDATA.dwState`/`NIF_STATE` (hidden/shared), not the
  "show icon in taskbar" overflow setting.

- Windows 11 22H2+ stores per-icon visibility in an undocumented registry
  store:
  - Key: `HKCU\Control Panel\NotifyIconSettings\<opaque-id>`
  - `ExecutablePath` (REG_SZ): full path to the executable
  - `IsPromoted` (REG_DWORD): `1` = visible next to the clock,
    `0` = hidden in the overflow flyout
  - The subkey name is an opaque per-user/per-machine number, so the code has
    to enumerate subkeys and match `ExecutablePath`.
  - Explorer may recreate the entry with `IsPromoted=0` when an application
    re-registers or updates its tray icon, so a one-shot write can decay.
    Reapplying for Tangent after `Shell_NotifyIcon(NIM_ADD)` or at startup is
    the safe best-effort approach.

- Windows 10 does not expose a reliable per-app switch:
  - The legacy store is the binary `IconStreams` / `PastIconsStream` under
    `HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\TrayNotify`.
    Editing it is undocumented and fragile, and Explorer can overwrite it.
  - The only straightforward Windows 10 control is the global setting:
    `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\EnableAutoTray = 0`
    ("Always show all icons in the notification area"), which affects every
    application.
  - Some third-party sources claim `NotifyIconSettings` exists since Windows 10
    1703, but reliable behavior/documented examples are Windows 11 22H2+.
    Do not assume it works on Windows 10.

## Options considered

1. Global `EnableAutoTray=0` on Install, restore old value on Uninstall.
   - Works on Windows 10, affects all tray icons.
   - Rejected: user does not want system-wide changes.

2. Per-icon best effort only (recommended if revisiting):
   - On Install (and after `win_add_tray()` when installed), enumerate
     `HKCU\Control Panel\NotifyIconSettings`, match `ExecutablePath` against
     Tangent's current/installed exe path, and set `IsPromoted=1`.
   - On Uninstall, set `IsPromoted=0` (or delete matching Tangent subkeys).
   - No system-wide setting touched.
   - Limitation: works on Windows 11 22H2+; no-op on Windows 10.

3. Skip tray visibility.
   - Leave Windows in charge of overflow; user manually toggles the icon.

## Relevant code

- Windows install/uninstall state and registry actions:
  `native.c` (`win_init`, `it_platform_install_autostart`,
  `it_platform_uninstall_autostart`, `win_cleanup_install_dir`).
- Install/Uninstall menu labels and events: `native.c`
  (`WIN_MENU_INSTALL`, `X11_MENU_INSTALL`, `IT_EV_INSTALL`,
  `IT_EV_UNINSTALL`) and `platform.goose` (`EV_INSTALL`, `EV_UNINSTALL`).
- Existing install targets:
  - Windows: `%LOCALAPPDATA%\Programs\Tangent\tangent.exe` (fallback
    `tangent-<pid>.exe` if target is in use), Run value
    `HKCU\Software\Microsoft\Windows\CurrentVersion\Run\Tangent`.
  - Linux: `$HOME/.local/bin/tangent` plus
    `${XDG_CONFIG_HOME:-$HOME/.config}/autostart/tangent.desktop`.

## Sources checked

- Microsoft shell notification area overview / `Shell_NotifyIconW` docs
- Super User / Microsoft Q&A / Tech Community examples of
  `HKCU\Control Panel\NotifyIconSettings\*\IsPromoted`
- Winaero and Super User examples of `EnableAutoTray` for Windows 10

## Status

Not implemented. The user rejected changing system-wide tray settings.
A future implementation should be option 2 only (Windows 11+ best effort,
no-op on Windows 10).

This file is intentionally uncommitted.
