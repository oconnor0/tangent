# Wayland support (with Omarchy / Hyprland as the reference desktop)

Status: design note. Nothing in this document is implemented yet; the current
Linux implementation is X11 only (`native.c` lines 353-1222), and the README's
Known limitations already says Wayland works only where XWayland provides
support.

## 1. Short answer

On Wayland this is a D-Bus project, not a `libwayland-client` project:

- **Tray icon and context menu:** implement StatusNotifierItem (SNI) plus
  `com.canonical.dbusmenu` on the session bus. This is what Waybar, KDE Plasma,
  Quickshell and GNOME's AppIndicator extension expose.
- **Global hotkeys:** Wayland has no `XGrabKey`. Use the XDG Desktop Portal
  `GlobalShortcuts` interface where the compositor supports it (Hyprland does),
  with a command/IPC fallback (for example `tangent event distraction`) that
  the user binds in the compositor for full coverage.
- **Screen lock:** the existing `loginctl show-session ... LockedHint --value`
  poll is display-server independent. It only needs to be initialized before the
  X11 display check; it is not currently reachable when `XOpenDisplay()` fails.
- **Status dialog, Show HTML, autostart install and shutdown signals:** already
  work on Wayland (`zenity`/`notify-send`, `xdg-open`, XDG autostart, POSIX
  signals). No changes needed for the core behavior.

On Omarchy (Arch + Hyprland), the tray host is already an SNI host (Quickshell
in Omarchy 4, Waybar's `tray` module in earlier releases), and
`xdg-desktop-portal-hyprland` provides GlobalShortcuts. So the Tangent-side
work is SNI + DBusMenu + optional portal/IPC hotkeys; the Omarchy-side work is
just binding keys (and verifying lock-state hooks).

## 2. What currently blocks Wayland

Code map from `native.c`:

- `linux_init()` (lines 1190-1206) calls `XOpenDisplay(NULL)` and returns `0`
  immediately if it fails. That drops all three capabilities, including
  `IT_CAP_LOCK`, even though lock detection has no X dependency:
  `x11_find_logind_session()` (lines 547-571) reads `XDG_SESSION_ID` or runs
  `loginctl list-sessions`, and `x11_query_locked()` (lines 573-590) runs
  `loginctl show-session <id> -p LockedHint --value`.
- **Tray:** `x11_create_tray()` (lines 455-505) creates an X11 window and
  registers it as an XEmbed tray icon (`_NET_SYSTEM_TRAY_S<screen>`,
  `_NET_SYSTEM_TRAY_OPCODE` request dock, `_XEMBED_INFO`). Wayland panels do
  not provide an XEmbed tray; XWayland does not give one either.
- **Hotkeys:** `x11_grab_hotkeys()` (lines 515-545) calls `XGrabKey` for
  `Mod4Mask | ShiftMask` on the root window. That only reaches X11 key events
  (under XWayland, while an X11 surface has focus); it cannot intercept keys in
  native Wayland clients.
- **Menu:** `x11_run_menu()` and its helpers (lines 675-917) draw an
  override-redirect X11 window with `XDrawString` and block in `XNextEvent`.
  Wayland SNI panels draw the menu themselves from DBusMenu data.
- **Tray drawing:** `x11_draw_tray()` (lines 402-434) scans the Goose mask and
  calls `XFillRectangle`.
- Already portable: `it_platform_show_status()` (lines 630-647) uses
  `zenity` or `notify-send`; `it_platform_open_file()` (lines 658-669) uses
  `xdg-open`; Linux install/uninstall (lines 1009-1188) writes
  `~/.local/bin/tangent` and the XDG autostart `.desktop` file;
  `posix_signal_handler()` (lines 248-272) appends shutdown/logoff events.

## 3. Target architecture

### 3.1 Backend selection

Keep the existing Goose event/command ABI (`platform.goose`), and select a Linux
backend inside `native.c`:

- `auto` (default): prefer the SNI/D-Bus backend when `WAYLAND_DISPLAY` or
  `XDG_SESSION_TYPE=wayland` is set and the session bus is usable; otherwise use
  the existing X11 backend (X11 session or XWayland fallback).
- `TANGENT_BACKEND=x11` forces the existing path; `TANGENT_BACKEND=wayland`
  forces SNI/D-Bus.
- Never let a failed `XOpenDisplay()` prevent lock detection from starting.
  Initialize `loginctl` session detection and install-state detection before
  the display check, and set `IT_CAP_LOCK` independently.
- The capability return from `it_platform_init()` still means tray/hotkeys/lock.
  Add a log line naming the backend and, if the tray watcher or the portal is
  absent, the specific reason. `run_daemon()`'s current "no capabilities ->
  error" behavior can stay for a truly unusable session.

### 3.2 Tray: StatusNotifierItem + DBusMenu

This is the main new C work. Use a D-Bus client library in the sidecar (for
example `sd-bus` from systemd or `libdbus-1`; `libwayland-client` is not
needed for SNI). Implementation outline:

- Connect to the session bus (`$DBUS_SESSION_BUS_ADDRESS`).
- Own a unique name such as `org.kde.StatusNotifierItem-tangent-<pid>-1`.
  Export the item object at `/StatusNotifierItem` with interface
  `org.kde.StatusNotifierItem` (the newer spec spelling
  `org.freedesktop.StatusNotifierItem` can be exported as an alias if a host
  looks for it).
- Item properties the tray host reads:
  - `Category` = `ApplicationStatus`
  - `Id` = `tangent`, `Title` = `Tangent`
  - `Status` = `Active` (or `Passive`/`NeedsAttention` when appropriate)
  - `IconPixmap` = `a(iiay)`: width, height, ARGB32 bytes in network byte
    order. Goose builds the icon pixels from `platform::shape_pixel`; C packs
    them into the D-Bus array. The current state colors (working `#2e7d32`,
    interrupted `#c2410c`, paused `#1565c0`, idle `#546e7a`, distraction
    `#8e24aa`, tomato/error `#c62828`, notices `#00695c`/`#455a64`) stay the
    same. Update with the `NewIcon` signal.
  - `AttentionIconPixmap`/`NewAttentionIcon` can be used for the distraction
    or tomato-done flash if desired; `NewIcon` alone is simpler.
  - `Menu` = object path of the DBusMenu, for example `/MenuBar`
  - `ItemIsMenu` = `false`
  - `ToolTip` = `(sa(iiay)ss)` with `"Tangent - <state>"` as title/description
    and optionally the current icon pixmap.
- Item methods: `Activate(x, y)` (primary click -> enqueue `IT_EV_TRAY`, which
  already means "show status"), `SecondaryActivate(x, y)`,
  `ContextMenu(x, y)`, `Scroll(delta, orientation)`. Mapping is a design
  choice; the existing X11 right click opens the menu via DBusMenu instead.
- Register with the watcher: call
  `org.kde.StatusNotifierWatcher.RegisterStatusNotifierItem` (try
  `org.freedesktop.StatusNotifierWatcher` as a fallback). The watcher may start
  after Tangent, so handle `NameOwnerChanged` and register when it appears;
  without a watcher there is simply no tray icon, not a fatal error.
- Implement `com.canonical.dbusmenu` at the menu path: properties `Version`,
  `TextDirection`, `Status`; methods `GetLayout`, `GetGroupProperties`,
  `GetProperty`, `Event`, `AboutToShow`, `AboutToShowGroup`; signals
  `ItemsPropertiesUpdated`, `LayoutUpdated`, `ItemActivationRequested`.
  `GetLayout` returns the menu tree (ids, labels, enabled/visible flags,
  separators, children); `Event(id, "clicked", ...)` maps a menu item id to the
  same `IT_EV_*` event codes the X11/Windows menus use.
- Menu content should be built from the same menu model as the native menus:
  header (state + elapsed duration, disabled row), Distraction, Interruption,
  Pause, Resume, Idle, Start/Stop Tomato, Status, Show HTML, Install/Uninstall,
  Exit. The SNI host draws the menu, so Tangent's custom X11 drawing, hover
  state, hit testing and `&` mnemonic underlining are replaced by DBusMenu
  properties; the panel controls the look and keyboard handling.
- Because the menu is owned by the host, a state change while the menu is open
  should emit `LayoutUpdated` (and/or `NewIcon`/`NewStatus`) so the host
  re-reads the labels (for example Start Tomato -> Stop Tomato).

### 3.3 Global hotkeys

Wayland neither has X11's global grabs nor a single compositor API. Use two
layers:

1. **XDG Desktop Portal GlobalShortcuts** (`org.freedesktop.portal.GlobalShortcuts`,
   interface version 2 as documented by xdg-desktop-portal):
   - Create a session (`CreateSession` with a handle token), call
     `BindShortcuts(session, shortcuts, parent_window, options)` with shortcut
     ids `distraction`, `interruption`, `pause`, `resume`, `idle`, `tomato`
     and user-visible descriptions, then `ListShortcuts`.
   - Listen for `Activated(session, shortcut_id, timestamp, options)` and
     `Deactivated(...)` and queue the matching `IT_EV_*` event.
   - The portal usually shows a confirmation dialog and may assign default
     shortcuts; the user can reconfigure them.
   - Backend support is uneven: `xdg-desktop-portal-hyprland` implements it
     (so Omarchy/Hyprland does), KDE Plasma's portal implements it, and
     GNOME's portal and wlr/gtk portals do not.
2. **Command/IPC fallback** (works on every compositor and is useful for
   lock hooks too):
   - Add a small `tangent event <distraction|interruption|pause|resume|idle|tomato>`
     command. The running daemon listens on a Unix socket (for example
     `$XDG_RUNTIME_DIR/tangent.sock`, or `<data_path>.sock`), polls it in the
     main loop (or with a tiny helper thread/select) and calls the same
     `app::emit()` path with an explicit source. The command connects, writes
     one word, exits; it fails clearly if the daemon is not running.
   - On Hyprland/Omarchy the user binds each command to `Super+Shift+Q/W/E/R/D/T`
     exactly as the X11 build does. A compositor-level global shortcut can also
     run the command directly, so no portal dialog is required.
- The X11 `XGrabKey` path stays for X11 sessions and for XWayland setups where
  the user explicitly selects `TANGENT_BACKEND=x11`.

### 3.4 Screen lock

`loginctl show-session "$XDG_SESSION_ID" -p LockedHint --value` works without a
display server (`native.c:547-590`), so it can be enabled on Wayland by moving
that initialization ahead of the X11 display check.

Caveat to verify per desktop: `LockedHint` is only updated when the lock path
integrates with logind (`loginctl lock-session` / the session's lock state). On
Hyprland/Quickshell setups where the lock surface is drawn by the shell,
`LockedHint` has been observed to stay `no`. If the lock mechanism does not set
it, the `tangent event lock` / `tangent event unlock` fallback gives the user a
hook (for example in hypridle's lock/unlock commands or a hyprlock wrapper) to
drive the same `Kind.Lock`/`Kind.Unlock` transitions. Check on the target with:

    loginctl show-session "$XDG_SESSION_ID" -p LockedHint

### 3.5 Unchanged pieces

- `it_platform_show_status()`: `zenity --info` or `notify-send`; both run as
  Wayland clients (GTK) when available.
- `it_platform_open_file()`: `xdg-open`.
- Linux Install/Uninstall: `~/.local/bin/tangent` plus
  `$XDG_CONFIG_HOME/autostart/tangent.desktop` (`native.c:1009-1188`).
- Shutdown/logoff: `SIGTERM`/`SIGINT`/`SIGHUP` handler
  (`native.c:248-272`) and the Goose `Kind.Shutdown`/`Kind.Logoff` handling.

### 3.6 Build and tests

- Add the D-Bus library to every Linux sidecar build. With sd-bus:
  `c_libs_linux = ["X11", "systemd"];` (in `tangent.build` and every
  `*_test.build` that compiles `native.c`). With libdbus-1:
  `c_libs_linux = ["X11", "dbus-1"];` plus the dbus include directory in
  `c_flags_linux`/`c_include_linux` (or use a `c_headers` adapter if you need
  pkg-config-derived flags; note `c_flags_linux` is static text).
- Keep `it_platform_init(true, ...)` headless-safe: no D-Bus, X11, or portal
  connections in headless mode; `it_platform_inject_event()` continues to test
  the event queue.
- Pure Goose tests cover the menu model, SNI/menu item id -> `IT_EV_*` mapping,
  and the `tangent event` parser. Add a D-Bus integration check under
  `dbus-run-session` when feasible (register a mock `StatusNotifierWatcher` or
  use `busctl`/`gdbus` to assert the `StatusNotifierItem` name and properties),
  and keep a manual Omarchy checklist (below).
- Update README Known limitations and this document once implemented.

## 4. Omarchy specifics

Omarchy is Arch Linux with the Hyprland Wayland compositor and an opinionated
desktop setup. Two generations matter:

- **Omarchy 4 ("Quattro")** replaces Waybar with a Quickshell-based shell
  (`omarchy-shell` / `Quickshell`). Its shell owns the
  `org.kde.StatusNotifierWatcher` on the session bus and its bar has a system
  tray widget built on `Quickshell.Services.SystemTray`, which speaks SNI,
  `IconPixmap`, and `com.canonical.dbusmenu`. It is an SNI host; no Waybar
  configuration is involved.
- **Omarchy 3.x and earlier** use Waybar. Waybar's `tray` module is also an
  SNI watcher/host (it registers/consumes
  `org.kde.StatusNotifierWatcher` and `com.canonical.dbusmenu`). It is enabled
  by the `"tray"` module in `~/.config/waybar/config.jsonc`.
- Either way: **implement SNI + DBusMenu and the tray icon appears**. Do not
  rely on XEmbed or on `DISPLAY`/XWayland inside the Omarchy Wayland session.
- Verify on Omarchy with:
  - `busctl --user list | grep -i StatusNotifier` should show the watcher (and
    the item after registration);
  - `busctl --user get-property <item-bus-name> /StatusNotifierItem org.kde.StatusNotifierItem IconPixmap`
    (or a D-Bus inspector) for the pixmap;
  - the tray drawer in the Omarchy bar for the icon and its menu.

### 4.1 Hotkeys on Omarchy

- Omarchy 4 runs Hyprland 0.55+ with a Lua config
  (`~/.config/hypr/hyprland.lua`, `bindings.lua`) and
  `xdg-desktop-portal-hyprland`; the portal's GlobalShortcuts backend is
  available.
- If Tangent registers shortcuts through the GlobalShortcuts portal:
  1. Start Tangent and run `hyprctl globalshortcuts` to see the registered
     names (the portal exposes them as `<app-id>:<shortcut-id>`, for example
     `tangent:distraction`; the exact app id is assigned by the portal).
  2. Bind them in Omarchy 4 Lua:
     `hl.bind("SUPER + SHIFT + Q", hl.dsp.global("tangent:distraction"))`
     (and similarly for W/E/R/D/T), or in the classic Hyprland config (Omarchy
     3.x / legacy):
     `bind = SUPER SHIFT, Q, global, tangent:distraction`.
- If you use the CLI/IPC fallback instead, bind the command directly:
  - Omarchy 4 Lua: `hl.bind("SUPER + SHIFT + Q", hl.dsp.exec_cmd("tangent event distraction"))`
    (or `tangent event ...` for each key);
  - classic `hyprland.conf`: `bind = SUPER SHIFT, Q, exec, tangent event distraction`.
  This route needs no portal dialog and works with every Hyprland version; the
  daemon must already be running (start it via the XDG autostart entry that
  Install creates, or a systemd user unit).
- `SUPER + SHIFT + T` starts/stops the tomato; `Q/W/E/R/D/T` are the same
  left-hand chords the X11 implementation uses. Remember `Super+Shift+S` is
  avoided because Windows uses it for Snipping Tool (irrelevant on Omarchy, but
  keep the layout consistent).

### 4.2 Lock/idle on Omarchy

- Omarchy uses hypridle/hyprlock (and, in Omarchy 4, Quickshell lock surfaces).
  `loginctl show-session "$XDG_SESSION_ID" -p LockedHint` should be checked on
  the actual system before relying on it; if the lock path does not set
  `LockedHint`, configure the hook commands so Tangent sees lock/unlock events
  through `tangent event lock` / `tangent event unlock` (or the D-Bus/IPC
  equivalent). Hypridle has `lock_cmd`, `on_lock_cmd` and `on_unlock_cmd`
  settings for this.

### 4.3 What changes on the Omarchy side vs the Tangent side

Tangent side (code):

- Add SNI + DBusMenu (`native.c` or a new `wayland.c` in `c_sources`), D-Bus
  link entry, backend selection, and status/event diagnostics.
- Add GlobalShortcuts portal client (optional but recommended) and/or
  `tangent event` Unix-socket IPC.
- Move `loginctl` initialization before the X11 display requirement.
- Add tests and update docs/README.

Omarchy side (setup, not code):

- Nothing for the tray if the shell's tray widget is running (Quickshell in
  Omarchy 4, Waybar `"tray"` in Omarchy 3.x).
- Add six Hyprland keybinds for either the portal shortcut ids or the
  `tangent event ...` commands (examples above).
- Optionally add lock/unlock hook commands if `LockedHint` does not update.

## 5. Acceptance checklist for the Omarchy target

1. `tangent --headless` tests pass unchanged on Linux (`sh test.sh`).
2. On Omarchy Wayland: `tangent` starts, logs the Wayland/SNI backend, and
   registers `org.kde.StatusNotifierItem-...`; the icon appears in the bar
   tray and changes on injected events (working/interrupted/paused/idle/
   distraction/tomato/tomato done).
3. Left click on the tray icon shows the status dialog (or notification);
   right click/context menu lists the same items as the X11 menu, including
   `Start Tomato` / `Stop Tomato`, and clicking each item emits the same event
   as the X11/Windows menu.
4. Each of the six hotkeys triggers its event, either through the portal
   binding or the `tangent event` command.
5. Locking the session logs `lock` + auto `pause`, unlocking logs `unlock` +
   auto `resume` (or the hook-driven equivalents), and a manual pause is not
   auto-resumed.
6. `tangent summary` and `tangent status` produce the same output as on X11;
   `summary.html` is written beside the data file and opens via xdg-open.
7. `tangent` still works on an X11 session (and with `TANGENT_BACKEND=x11`
   under XWayland) with no behavior change.
