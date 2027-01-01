# Tangent

A cross-platform (Linux and Windows) tray application that tracks interruptions
at work: the tangents that pull you away from the task. It runs in the
background with a system tray icon, binds global hotkeys for marking
distractions, interruptions, pauses and resuming work, saves everything to a
file, and generates a per-day HTML report with tables and graphs comparing work
time against interruption time.

It is written in [Goose](https://github.com/aardappel/goose) with a small C
sidecar (`native.c`) for the OS integration Goose's standard library does not
provide: tray icon, global hotkeys, screen-lock detection, and shutdown/logoff
hooks.

## Features

- Runs in the background with a tray icon.
- Global hotkeys (`Super` is the Windows key on Windows and `Mod4` on Linux):
  - `Super+Shift+Q` — mark a distraction (instantaneous, no duration)
  - `Super+Shift+W` — begin an interruption
  - `Super+Shift+E` — begin a pause
  - `Super+Shift+R` — resume work (ends the current interruption or pause, or
    begins work when the daemon starts idle)
  - `Super+Shift+D` — go idle (ends the current work and shows the gray dash)
  - `Super+Shift+T` — start or stop a 25-minute tomato

  All six are left-hand chords: hold left Super with the thumb, left Shift
  with the pinky, and tap Q/W/E/R/D/T with the other fingers. (`S` was avoided
  because Windows reserves `Win+Shift+S` for Snipping Tool.) On Windows each
  chord is registered independently; if `RegisterHotKey` fails for a chord
  (reserved by Windows or already claimed by another app), Tangent falls back
  to a `WH_KEYBOARD_LL` hook for that chord.
- Starts in the idle state (blue-gray dash) and writes no work time until
  `Super+Shift+R` begins work. Resuming from idle writes a `start` event with
  source `hotkey`; `Q` still flashes the distraction ellipsis and returns to
  idle. `Super+Shift+D` from any active state closes the current span and
  returns to idle.
- `tangent help` and the summary HTML meta line show the build version:
  `<tag> (<short commit>)` on a tagged commit, otherwise `<short commit>`.
  In the HTML, a tagged version links to
  `https://github.com/oconnor0/tangent/releases/tag/<tag>`.
  `sh build.sh` / `build.ps1` derive it from git; direct `goose run` uses `dev`.
- Left click the tray icon for a status dialog; right click opens a context menu
  whose header shows the current state (`Working`, `Paused`, `Interrupted`,
  `Idle`, `Distracted`, `Tomato`) on the left and its elapsed duration on the
  right, then action items for Distraction, Interruption, Pause, Resume, Idle
  and Start/Stop Tomato (underlined accelerator letters, with the
  `Super+Shift+...` hotkey right-aligned), then **Status**, **Show HTML**,
  **Install** or **Uninstall**, and **Exit**. Typing a menu accelerator while
  the menu is open activates that item; `Escape` dismisses the menu.
- **Install** copies the running executable to a per-user location and enables
  start-at-login: `$HOME/.local/bin/tangent` plus
  `$XDG_CONFIG_HOME/autostart/tangent.desktop` on Linux, or
  `%LOCALAPPDATA%\Programs\Tangent\tangent.exe` plus the per-user
  `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` entry on Windows.
  **Uninstall** removes the startup entry and the installed copy. Install and
  uninstall report their result with a 3-second tray-icon flash instead of a
  popup dialog: teal flipped-eject/down-arrow for install success, slate eject
  arrow for uninstall success, and a red `!` for failure. Old copies in the
  Windows install directory are cleaned up best-effort.
- The tray icon shows the current state, using the same colors as the HTML
  report and a consistent white glyph:

  | State | Background | Glyph |
  |---|---|---|
  | Working | green `#2e7d32` | play triangle |
  | Interrupted | orange `#c2410c` | stop square |
  | Paused | blue `#1565c0` | pause bars |
  | Distraction | purple `#8e24aa` | ellipsis (three square dots) flash for 3 seconds, then back to the underlying state |
  | Idle | blue-gray `#546e7a` | dash |
  | Tomato | red `#c62828` | white circle with a tiny downward-pointing triangle leaf on top, 25-minute timer |
  | Tomato done | green `#2e7d32` | white checkmark flash for 5 seconds |
  | Install notice | teal `#00695c` | flipped eject arrow (down triangle over bar) for 3 seconds |
  | Uninstall notice | slate `#455a64` | eject arrow (up triangle over bar) for 3 seconds |
  | Error notice | red `#c62828` | exclamation mark for 3 seconds |

  The backgrounds were chosen so every glyph can be white with at least 5:1
  contrast. The HTML interruption color uses the same `#c2410c`.
- All symbols come from one shared pixel mask (`shape_pixel()` in
  `platform.goose`, built into a bitmap and handed to the C renderers), so the
  X11 and Windows renderers draw the same geometry. In the
  27x22 X11 tray slot, the play triangle, stop square and pause bars are all
  16 px tall; the stop square is 16x16 and the pause bars are two 5x16 bars.
  The idle dash is 12x5 in the 27x22 slot and 17x7 at 32x32.
- **Show HTML** generates `summary.html` beside the data file and opens it in
  the default browser (`xdg-open` on Linux, `ShellExecuteW` on Windows).
- Auto pause when the screen is locked, auto resume when it is unlocked:
  - Linux: polls systemd-logind's session `LockedHint` through `loginctl`.
  - Windows: `WTSRegisterSessionNotification` (`WTS_SESSION_LOCK` /
    `WTS_SESSION_UNLOCK`).
- Marks system shutdown/logoff when the OS tells the process:
  - Linux: `SIGTERM`, `SIGINT` and `SIGHUP` handlers write a shutdown/logoff
    event.
  - Windows: `WM_QUERYENDSESSION`, `WM_ENDSESSION`, `WM_WTSSESSION_CHANGE`
    (logoff), and console control events.
- Appends every event to a JSON Lines data file immediately.
- `summary` command renders a standalone HTML report: daily totals table,
  stacked bar chart of work/interruptions/pauses per day, and per-day detail
  with a 24-hour timeline and segment table.
- `status` reports the daemon state and today's totals, including the day's
  work window (`HH:MM:SS - HH:MM:SS (duration)` from the first work start to
  the last work stop).
- Headless mode (`--headless`) and a headless test suite.

## Requirements

- The `goose` compiler and runtime (`goose` on `PATH`).
- A C compiler (Goose uses the system C toolchain for the sidecar).
- Linux: X11 development headers and `-lX11`, plus `loginctl` for screen-lock
  detection. A system tray that speaks the XEmbed system tray protocol
  (XFCE, MATE, KDE, etc.) for the tray icon. `zenity` or `notify-send` is used
  for the tray status dialog.
- Windows: MinGW/MSVC with the Windows SDK; the sidecar links `user32`,
  `shell32` and `wtsapi32`.

## Build and run

```sh
# Build an executable (embeds the git-derived version)
sh build.sh tangent

# Run the tray daemon (background/tray app)
./tangent

# Or run with an explicit data file
./tangent run --data /path/to/events.jsonl

# Generate the HTML summary (default output: tangent-summary.html)
./tangent summary --out tangent-summary.html

# Generate just one day
./tangent summary --date 2026-12-30 --out 2026-12-30.html

# Status from the command line
./tangent status
```

The default data file is:

- Linux: `$XDG_DATA_HOME/tangent/events.jsonl`, falling back to
  `$HOME/.local/share/tangent/events.jsonl`.
- Windows: `%LOCALAPPDATA%\tangent\events.jsonl`, falling back to
  `%USERPROFILE%\AppData\Local\tangent\events.jsonl`.

Set `TANGENT_DATA` to override the default data file.

To keep it running in the background, start it from your desktop autostart
(Linux) or a Startup shortcut (Windows), or with a shell like
`./tangent >/dev/null 2>&1 &`. On Windows the tray build detaches from its
console window when started.

## Data file

One JSON object per line, appended at each event:

```json
{"ts":1767225600,"event":"start","source":"hotkey"}
{"ts":1767225900,"event":"distraction","source":"hotkey"}
{"ts":1767226200,"event":"interruption","source":"hotkey"}
{"ts":1767226500,"event":"resume","source":"hotkey"}
{"ts":1767227400,"event":"pause","source":"lock"}
{"ts":1767228000,"event":"resume","source":"unlock"}
{"ts":1767229200,"event":"stop","source":"cli"}
```

Events:

- `start` — begins a work span. The daemon starts idle; pressing `Super+Shift+R`
  while idle writes `start` with source `hotkey` and switches to working.
- `stop` — written when a non-abrupt daemon run exits.
- `distraction` — an instantaneous marker.
- `interruption` / `pause` — begin a timed span.
- `resume` — end the current pause or interruption and return to work; from
  idle it writes `start` and begins a new work span.
- `idle` — end the current work/pause/interruption span and return to the idle
  gray-dash state.
- `tomato_start` — begin a 25-minute tomato (`Super+Shift+T`; auto-resumes work
  if idle/paused/interrupted).
- `tomato_done` — written by the timer after 25 minutes of wall-clock time.
  Counts as an uninterrupted tomato only if no pause, interruption or
  distraction occurred while it was active.
- `tomato_abandon` — the tomato was cancelled or ended by idle/stop/shutdown/logoff
  before its timer completed.
- `lock` / `unlock` — screen lock signals. A lock while working also appends a
  `pause` with source `lock`; unlocking then appends `resume` with source
  `unlock`. A manual pause is not auto-resumed by an unlock.
- `shutdown` / `logoff` — written by the native shutdown/logoff hooks or the
  signal handler. They close any open span.

A `.status` file beside the data file records the daemon PID, running flag,
current state and session counters; it is written immediately at startup with
state `idle`, and is used by `status` and by `summary` to know whether an open
span should be extended to the current time.

## Summary / accounting rules

- Work time is wall-clock time while the daemon is running in the working
  state. Time before `Super+Shift+R` starts work from idle is not counted.
- A pause or interruption begins at its event and ends at the next `resume`
  (or at a shutdown/logoff/stop/idle/new session start).
- Distractions are instantaneous and counted separately.
- Spans that cross midnight are split at local-day boundaries, so each day's
  work/interruption/pause totals are attributed to the right local day.
- In the generated HTML, **Idle** is recorded Idle time plus time with no
  entries at all. For a past day it is the whole day minus work, pause and
  interruption; for today it runs from local midnight up to the report time.
  **Longest idle** in Daily Stats is the longest contiguous gap in that same
  period. (`tangent status` keeps showing only recorded Idle spans.)
- If the daemon is still running, `summary` extends the currently open span to
  the current time. If it crashed, the next `start` closes the stale span at the
  last recorded event rather than counting downtime.
- Brief hotkey/menu states are collapsed in summary analysis: if a pause,
  interruption or resume-to-work state lasts less than 5 seconds
  (`summary::BRIEF_STATE_SECONDS`), its entry event is ignored and the previous
  state continues until the next event. For example,
  `paused → interruption (2s) → resume` keeps the pause running until the
  resume. System transitions (lock/unlock/shutdown) are not collapsed. The raw
  JSONL log still records the original events.
- A tomato is a 25-minute wall-clock substate of Working. Pause, Interruption and
  Lock abandon it; Distraction marks it interrupted without stopping the timer.
  Idle/Stop/Shutdown/Logoff also abandon it. Completed tomatoes are counted on
  the local day of `tomato_done`. At completion the tray flashes a green
  checkmark for 5 seconds, then returns to the underlying state.

The generated HTML has (every per-day section lists days newest first, i.e.
descending date):

- A per-day table: date, work, pauses, interruptions, tracked total, work
  share, distraction count, and idle time.
- A **Daily Stats** table per day: work stretches, longest work stretch,
  average work stretch, longest pause, longest interruption, longest idle, and
  completed tomatoes.
- Durations in the Daily Totals and Daily Stats tables are rounded to whole
  minutes and show no seconds (for example `1h 10m`, `18m`). When the report
  covers earlier calendar months, each earlier month is rolled up into its own
  `YYYY-MM` row in Daily Totals, Daily Stats and Tomatoes (relative to the
  report time); the current month stays day-by-day. A `--date` filter shows the
  selected day individually.
- A **Tomatoes** table per day: started, completed, uninterrupted, interrupted,
  and abandoned counts, with per-day and overall totals.
- A stacked bar chart comparing work, pause, interruption and idle time per
  day (most productive/intentional to least), with five narrow value columns
  (Work / Pause / Int / Dist / Idle) per day. Idle is the gray segment at the
  end of each bar and is not part of tracked total or work share. The Pause,
  Interruption and Idle values are rounded to one unit (`12h`, `45m`, `30s`)
  so the narrow value columns do not collide. Completed tomatoes are overlaid
  as a centered solid red bar; abandoned tomatoes are overlaid as a centered
  hatched red bar.
- Per-day detail, newest day first: a header with the day's work window (first
  work start to last work stop, with its duration), a 24-hour timeline (with
  gray idle spans, solid red completed tomato bars, hatched abandoned tomato
  bars and purple distraction markers) and a table of each work/interruption/pause span, idle
  span, tomato row (`Tomato`, `Tomato (interrupted)`, `Tomato (abandoned)`),
  and distraction row (duration `instant`) sorted into the timeline between the
  spans they distract from. Consecutive contiguous spans of the same duration
  type are collapsed into one row with their combined duration, and the source
  column lists each distinct source comma-separated (for example
  `hotkey, cli, signal`). Distraction rows are instants and tomato rows stay
  separate per tomato.

## Headless testing

Run the whole suite (all Goose tests plus the headless daemon/CLI smoke tests):

```sh
sh test.sh
```

The test suite runs with `TANGENT_HEADLESS=1` and `TZ=UTC` and covers:

- Event-log JSON round trips and exact line format.
- The state machine: distraction, interruption/pause start, resume, duplicate
  transition handling, lock auto-pause/unlock auto-resume, manual pause
  surviving lock/unlock, shutdown/logoff.
- File persistence and status-file round trips.
- Native headless lifecycle, event queue, local date/time/day-start helpers,
  default data path and parent-directory creation.
- Summary aggregation, day splitting across midnight, date filtering, HTML
  content (tables, SVG graph, timeline, details), empty logs and crash recovery.
- `summary.html` path resolution beside the data file and live summary generation.
- Application glue: emitted log lines, status counts, live status text, tray
  status text, and tray icon state mapping (`working`, `interrupted`, `paused`,
  `idle`, and the 3-second distraction flash).
- CLI parsing and errors.
- End-to-end headless daemon runs: idle startup, bounded loop (`stop` only when
  never resumed), `SIGTERM` marking a `shutdown` event, default
  `XDG_DATA_HOME` path, `summary` and `status` commands, and summary/status
  while running idle.

The C sidecar's Windows branch is also compilation-checked from Linux with:

```sh
zig cc -target x86_64-windows-gnu -Wall -Wextra -c native.c -I <goose.h include dir>
```

The actual Windows tray/hotkey/session behavior was not run on Windows in the
Linux environment where this was developed. On Linux the X11 tray icon was
verified on a live X11 display (MATE notification area): the daemon reported
`tray=true hotkeys=true screen_lock=true`, logged `tray icon docked`, and
docked at 27x22. Live screenshots of the tray slot confirmed the status icons:
green `#2e7d32` with the white play triangle while working, purple `#8e24aa`
with the white ellipsis flash on a synthetic `q` event returning to green after
about 3 seconds, orange `#c2410c` with the white stop square on `w`, blue
`#1565c0` with the white pause bars on `e`, and green again on `r`. The pixel
captures matched the shared mask geometry: 16 px symbol height, a 16x16 stop
square, two 5x16 pause bars, and symmetric triangle/ellipsis glyphs. A synthetic
right click opened the tray context menu (`Status`, `Show HTML`, `Exit`);
selecting `Exit` exited cleanly. The live `Status` / `Show HTML` menu actions
and the Windows runtime were not driven by the automated headless suite.

## CI and releases

Two GitHub Actions workflows are included:

- `.github/workflows/ci.yml` runs on every push and pull request:
  - **Linux**: installs `libx11-dev`, downloads the pinned Goose release, and
    runs `sh test.sh`.
  - **Windows**: downloads the pinned Goose release and runs
    `tests/windows_test.ps1`, which builds every `*_test.goose` with
    `goose build` (MSVC), runs it, then builds `tangent.exe` and checks a
    headless start/stop smoke run.
- `.github/workflows/release.yml` runs on tags matching `v*` (or manually):
  - builds `tangent-linux-x64` on Ubuntu 22.04 (glibc 2.35+, the oldest
    baseline the Goose compiler supports),
  - builds `tangent-windows-x64.exe` on `windows-latest`,
  - embeds `assets/tangent.ico` into the Windows executable with `rcedit`,
  - smoke-tests each binary headlessly,
  - uploads the binaries as run artifacts, and for tags publishes a GitHub
    Release containing `tangent-linux-x64`, `tangent-windows-x64.exe` and
    `SHA256SUMS`.

To cut a release:

```sh
git tag v0.1.0
git push origin v0.1.0
```

The Goose compiler version is pinned in the `GOOSE_VERSION` env value at the
top of each workflow file (`v2026.8` at the time of writing).

## Windows executable icon

`assets/tangent.ico` is the application icon. Goose's sidecar has no linker
resource input, so a plain
local `goose build tangent.goose -o tangent.exe` does **not** embed an icon
into the PE file. At runtime the Windows tray loads the executable's icon
resource if one is present (resource id `1` or `32512`) and otherwise falls
back to the stock `IDI_APPLICATION` icon. The release workflow embeds the icon
after the build with `rcedit`:

```powershell
rcedit-x64.exe tangent-windows-x64.exe --set-icon assets\tangent.ico
```

## Known limitations

- Linux global hotkeys and the tray use X11 (`XGrabKey` and XEmbed); on Wayland
  they only work where XWayland provides X11 support. Screen-lock detection on
  Linux relies on systemd-logind's `LockedHint` via `loginctl`.
- The tray icon on Linux is an XEmbed system tray icon; desktops without an
  XEmbed tray (e.g. stock GNOME) may not show it unless a tray extension is
  installed.
- The tray menu can install/uninstall the current executable for per-user
  autostart (`~/.local/bin/tangent` + XDG autostart on Linux,
  `%LOCALAPPDATA%\Programs\Tangent\tangent.exe` + HKCU Run on Windows).
  No system-wide installer or admin-level service is created; the install
  state is checked once at startup and cached for the process lifetime.

## Design notes

- `docs/goose-vs-c.md` — what belongs in Goose vs C, and the available Goose/C
  interoperability options.
- `docs/wayland.md` — planned Wayland support (StatusNotifierItem, DBusMenu,
  GlobalShortcuts) and Omarchy/Hyprland specifics.

## License

Licensed under the Blue Oak Model License 1.0.0, see `COPYING`.
