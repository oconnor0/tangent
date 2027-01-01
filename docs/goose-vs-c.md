# Goose vs C in Tangent

This note compares what Goose and C each do in Tangent and records the Goose/C
interoperability options that actually exist, checked against the Goose source
tree at `/home/oco/src/goose` (`goose v2026.7-153-g7c8d016b`; CI pins
`GOOSE_VERSION: v2026.8` in `.github/workflows/ci.yml`). It is the basis for
the "thin shim" question: can `native.c` become a thin call library with all
logic, drawing and callbacks in Goose?

## 1. The short answer

The maximum Goose can take with today's FFI is:

- Every piece of policy, state, formatting, layout, hit-testing, icons and
  event handling that does not make an OS call.
- C keeps the OS calls (X11, Win32/GDI, POSIX/Win32 process and signal APIs),
  the OS event/message pumps, and the last-mile drawing calls.
- Callbacks cannot literally move into Goose. Goose has no function pointers,
  and C called from Goose cannot call an `export fn` back. The supported shape
  is the one Tangent uses: C callbacks translate into queued integer events,
  and Goose waits for them (the non-headless daemon calls the blocking
  `it_platform_wait(timeout_ms)`; headless and bounded `--ticks` runs call
  `it_platform_poll()`) and decides what to do in its main loop.

A C host that embeds Goose through `export fn` (docs §3.7) is the only way to
have C call into Goose, but it inverts the program: C owns `main` and the event
loop, and exported Goose calls are limited to the flat C ABI and the thread that
ran `goose_init`. It does not make `native.c` thinner than the polled shim.

## 2. What each language is for here

Goose gives Tangent:

- Memory-safe state and parsing: `model.goose` (JSONL event model, `apply`
  state machine, status file), `summary.goose` (day splitting, brief-state
  collapsing, aggregation, HTML/SVG rendering), `app.goose` (`emit`,
  `status_text`, tray-state mapping), `cli.goose` (argument parsing), and the
  tray mask geometry `platform::shape_pixel` / `build_tray_mask` in
  `platform.goose`.
- Unit-testable logic with no display: `test.sh` runs every `*_test.goose` with
  `TANGENT_HEADLESS=1 TZ=UTC`, plus `tests/headless_daemon_test.sh`.
- One source language across Linux and Windows; only `native.c` has platform
  branches.

C (`native.c`, 1931 lines) gives Tangent OS integration that Goose's standard
library does not provide:

- Linux: X11/XEmbed tray, `XGrabKey` global hotkeys, loginctl `LockedHint`
  polling, X11 popup menu and text drawing, `zenity`/`notify-send`/`xdg-open`
  process spawning, XDG autostart install, POSIX signal handlers.
- Windows: hidden window and `Shell_NotifyIconW` tray, `RegisterHotKey` with a
  `WH_KEYBOARD_LL` fallback, WTS session lock/unlock, `TrackPopupMenu`, GDI
  icon creation from the Goose mask, registry Run key and install-directory
  management, console handlers.
- Shared: local time conversion (`localtime_r`/`localtime_s`/`mktime`),
  process id/liveness, explicit-width JSON writing from signal handlers, and
  the native event queue.

Consequence: if something can be expressed with Goose values and no OS call,
it belongs in Goose; if it needs an OS handle, syscall, or OS-owned widget, C
is the only place it can happen.

## 3. Goose/C interoperability, checked against the Goose docs

### 3.1 `extern fn` in a sidecar C file (what Tangent uses)

Sources: `docs/reference.md` §24 "Calling C and being called from C";
`docs/packages.md` §3 "A program with C of its own" and "The native part";
`docs/command_line.md` §8 "Writing the C yourself".

- A program's sidecar `<root>.build` lists C with `c_sources = ["native.c"];`,
  plus `c_include`, `c_defines`, `c_flags_cc`, `c_flags_msvc`, `c_libs`,
  `c_libs_linux` / `_windows` / `_macos`, `cmake_target`, `exclude`, `output`,
  and `main_thread_only = true;`.
- Only these types cross `extern fn`: the integer/float scalars and `bool`; any
  flat fixed-size value (structs, fixed arrays, fixed-mode enums) by value in
  Goose's packed layout; `T&` as a pointer; `T[:]` as `{ data, len }`;
  `T[>..]&` as a builder C may append to with `gs_bld_append` (the C file sees
  `goose.h`: `gs_rref`, `gs_bld_append`). Results are one scalar or flat
  fixed-size value, or nothing.
- Separate `c_sources` translation units see `goose.h` but not the generated
  Goose type aliases, which is why `native.c` defines its own `it_bytes`
  `{ const uint8_t *data; int64_t len; }` ABI struct.
- `c_libs_linux = ["X11"];` and
  `c_libs_windows = ["user32", "gdi32", "shell32", "wtsapi32", "advapi32"];`
  are in every `.build` (`tangent.build`, `app_test.build`, `model_test.build`,
  `native_test.build`, `summary_test.build`), because each test root compiles
  the same sidecar.
- `main_thread_only = true;` makes a package's externs unavailable from
  `thread_fn`, `par for` and `par simd for`. Tangent does not set it, but any
  future multi-threaded Goose code must not call its OS externs.
- `goose run` builds the sidecar with TinyCC; on Windows that path lacks some
  Win32 headers/defs (notably `wtsapi32.h`, `NOTIFYICONDATAW`,
  `MOD_NOREPEAT`), which is why `tests/windows_test.ps1` uses
  `goose build <test>.goose` and runs the `.exe`.

### 3.2 `c_headers` (inline adapters inside the generated C)

Sources: `docs/packages.md` "The native part" / "Using Goose types in a C
header"; `docs/reference.md` §24; `docs/command_line.md` §8.

- `c_headers = ["include/adapters.h"];` includes a header directly into the
  program's generated C, after Goose's generated type declarations and before
  extern prototypes and function bodies. It can define `static inline`
  implementations of `extern fn`s and use the generated Goose types directly.
- Platform suffixes work on `c_headers` too. Headers include their own
  dependencies.
- `c_include`, `c_defines` and `c_flags_*` apply only to separately compiled
  native sources, not to `c_headers`.
- `--split` is not supported with `c_headers`.
- It is a good fit for small platform-neutral adapters that want generated
  types, not for the whole 1931-line OS sidecar (which needs system headers and
  its own translation unit).

### 3.3 `extern "lib" { ... }` (shared-library binding without compiling C)

Sources: `docs/reference.md` §24; `docs/goose_spec.md` §7.10; `docs/packages.md`
"The native part"; `docs/design/dynamic_externs.md`.

- An `extern "SDL2" { fn SDL_Init(flags: u32) -> i32; }` block opens the
  library when the program starts (before globals initialize) and resolves only
  the members the program calls. Missing library/symbol is a runtime error
  naming the spelling tried. `dylibs_linux = ["SDL2=libSDL2-2.0.so.0"];` in the
  sidecar maps a name to the platform spelling.
- Opaque handles are `u64`; `ffi::cstr(p)` and `ffi::bytes(p, n)` copy
  C-owned memory into Goose storage (`stdlib/ffi.goose`).
- Limits (from `docs/design/dynamic_externs.md`): no function pointers, no
  variadic functions, structs with padding by value need an adapter, `long`
  differs on Windows, and optional libraries are not implemented yet. A library
  that drives the program through callbacks (GUI toolkits) needs an adapter.
- For Tangent, `extern "lib"` could replace a sidecar only for small,
  fixed-arity, callback-free functions. Xlib and Win32 are callback- and
  struct-heavy (XEvent union, Win32 wide strings and handles, GDI), so the OS
  layer stays in C regardless. `extern "lib"` is more interesting for a
  Wayland/D-Bus side if a small, stable C library API is chosen, but D-Bus
  needs message building and inbound dispatch, which is again adapter territory.

### 3.4 `export fn` and a C host

Sources: `docs/reference.md` §24 "`export fn`"; `docs/goose_spec.md` §7.11
"Exporting Goose functions to C"; `docs/tutorial.md` §19 "Calling Goose from
C"; `docs/command_line.md` §8 and `goose build --help`.

- `export fn` emits a C-callable wrapper. Exports must be top-level,
  non-generic, fully typed, with at most one typed return; builders and
  `return ... from` at the boundary are not supported. A `const u8[:]` return
  becomes `const uint8_t *` plus an `int64_t *out_len` parameter.
- `goose build --shared --header tangent.h tangent.goose` builds a shared
  library; `goose --standalone --header out.h -o out.c tangent.goose` emits C
  plus a header for a C host. `goose_init(argc, argv)` initializes the runtime,
  globals and runs Goose `main`; `goose_exit()` releases the runtime.
- Hard rules that matter for any callback plan:
  - Exported functions are not thread-safe: call them on the thread that ran
    `goose_init`, between calls into Goose.
  - "C that Goose code called (an `extern fn`, from `main`, a worker or a
    global's initializer) calling an export before it returns is a runtime
    error, since the export would run over the data stacks of the Goose code
    that is still running."
  - In a program that starts threads, a call on another thread is a runtime
    error too.
- So a C host could own `main` and the OS event loop, call `goose_init` once,
  and then call exported handlers for queued events. But because an export
  still cannot run inside an `extern fn` call, a C callback that fires while C
  is executing a Goose->C call must only enqueue the event; the host must return
  to Goose between events. That is equivalent to the polled event queue
  Tangent already has, with more build and lifecycle complexity (shared library
  or C host, changed CI/release, Windows/MinGW handling, tests). It only pays
  off if C must own `main` or if many different hosts embed Tangent.

### 3.5 Callbacks: what the Goose design docs say

`docs/design/dynamic_externs.md` §3 "Callbacks" is explicit:

- "Goose can call such a library only through an adapter that turns it around,
  so that C returns to Goose between events. An adapter for a toolkit collects
  events in C and hands them over when the Goose loop asks."
- Today there is no value Goose can hand to C for a callback (function values
  exist only at compile time), and C called by Goose may not call an export
  before it returns.
- A proposed `extern ... calls "export"` clause (issue 423) would let named
  exports be called back during an extern call. It is **not implemented**:
  "The decision was to wait until there is strong evidence that programs need
  this." Callbacks from threads the library starts remain out of reach.

This is exactly Tangent's architecture today: X11 event handling, Win32
`WndProc`, `WH_KEYBOARD_LL`, and the signal handlers are C callbacks that push
codes into `g_events`; `it_platform_wait(timeout_ms)` (blocking on the X11
connection fd or the Win32 message queue, with the timeout derived from the
next Goose timer) or `it_platform_poll()` (non-blocking, used by headless and
`--ticks` runs) hands one code at a time to Goose; `tangent.goose`'s loop
decides what to emit. That is the documented adapter pattern, not an accident.

### 3.6 `ffi` module and opaque data

`stdlib/ffi.goose` provides `ffi::cstr(p)` / `ffi::bytes(p, n)` to copy
C-owned memory into Goose storage. Pointers from C are `u64`; nothing
foreign becomes a Goose value without a copy. Tangent currently passes
Goose-owned builders/slices into C rather than reading C memory back.

### 3.7 Summary of what can and cannot be "pure Goose"

| Item | Can move to Goose? | Why |
| --- | --- | --- |
| Event/model state machine, JSONL, summary, HTML, CLI | Already Goose | Pure values and files |
| Tray glyph geometry and mask | Already Goose | `platform::shape_pixel` / `build_tray_mask` |
| Menu labels, mnemonics, layout, hit testing, hover, header text, duration formatting | Yes, with refactor | Pure policy; C currently owns them |
| Autostart paths, desktop-file content, install-state policy | Mostly yes | Goose `os` can write/delete; C still needs self-exe path, stat/same-file, Windows registry, copy |
| Tray pixel buffer | Yes (already mask) | Goose can produce ARGB pixels; C blits |
| OS calls (X11, Win32/GDI, registry, signals, localtime, fork/exec/popen) | No | No Goose stdlib equivalent; must be C |
| OS event/message pumps and callbacks | No (only queued poll events) | No function pointers; C cannot call exports during an extern call |
| Last-mile drawing calls (`XFillRectangle`, `XDrawString`, `CreateDIBSection`, `CreateIconIndirect`, `TrackPopupMenu`) | No | OS API; Goose can only compute geometry/pixels/layout |
| C host owning `main` | Possible but not recommended | `export fn` host model; still cannot re-enter from inside extern calls |

## 4. Current boundary in this tree

Goose (`platform.goose`) declares 19 externs:

- lifecycle/poll: `it_platform_init`, `it_platform_shutdown`,
  `it_platform_poll`, `it_platform_inject_event`;
- UI: `it_platform_show_status`, `it_platform_set_tooltip`,
  `it_platform_open_file`, `it_platform_tray_size`,
  `it_platform_set_tray_mask`, `it_platform_set_menu_status`,
  `it_platform_set_tomato_active`;
- system: `it_platform_local_date`, `it_platform_local_time`,
  `it_platform_local_day_start`, `it_platform_process_id`,
  `it_platform_process_alive`, `it_platform_platform_name`,
  `it_platform_install_autostart`, `it_platform_uninstall_autostart`.

C policy and rendering still in `native.c`:

- Menu model and drawing: X11 `X11_MENU_ITEMS` / `x11_menu_label` /
  `x11_draw_menu_text` / `x11_draw_menu` / `x11_menu_event` /
  `x11_menu_mnemonic` / `x11_menu_hit` / `x11_run_menu` (lines 675-917);
  Windows `CreatePopupMenu`/`AppendMenuW`/`TrackPopupMenu` block (lines
  1390-1447); shared header helpers `format_menu_duration`,
  `state_display_name`, `build_menu_header` (lines 168-212).
- Autostart: Linux `linux_self_path`, `linux_autostart_paths`,
  `linux_same_file`, `linux_desktop_points_to`, `linux_detect_install_state`,
  `linux_make_dirs`, `linux_make_parent`, `linux_copy_self`,
  `linux_write_desktop`, `it_platform_install_autostart`,
  `it_platform_uninstall_autostart` (lines 1009-1188); Windows
  `win_get_self_path`, `win_reg_get_install`, `win_reg_set_install`,
  `win_reg_delete_install`, `win_detect_install_state`, `win_install_dir`,
  `win_cleanup_install_dir`, install/uninstall (lines 1522-1679).
- Icon rendering from the Goose mask: X11 `x11_draw_tray` (lines 402-434);
  Windows `win_make_state_icon` / `win_update_tray_icon` (lines 1272-1354).
- Process-wide caches in C: `g_tray_state`, `g_tray_mask`, `g_install_state`,
  `g_tomato_active`, `g_menu_state`, `g_menu_since`, `g_events`.

## 5. Recommended "thin shim" plan

1. Keep Goose as the host (`fn main` in `tangent.goose`) and keep `native.c`
   as the sidecar. Do not invert to a C host unless a future requirement
   genuinely needs C to call Goose.
2. Define an explicit event ABI, not just event codes: keep
   `it_platform_poll() -> i32` as the non-blocking form and
   `it_platform_wait(timeout_ms) -> i32` as the blocking form, and add payload
   getters (or a fixed event struct returned by value) for mouse button, root
   x/y, key symbol, window geometry, and menu selection. Add command calls for
   opening/closing a menu and drawing primitives if the menu moves to Goose.
3. Move menu policy to Goose: item list, labels, mnemonics, header state and
   elapsed-duration text, hover/hit-testing, and command-to-event mapping.
   X11 currently blocks in `x11_run_menu`'s `XNextEvent` loop; Windows blocks
   in `TrackPopupMenu`. To drive them from Goose they must become non-blocking
   open/close plus polled input (or stay native OS menus while Goose owns only
   the model).
4. Move autostart policy to Goose where `os` suffices (`make_dir`,
   `write_file`, `delete_file`, comparing paths), keeping C primitives for
   self-executable path, stat/same-file, copying the binary, and Windows
   registry get/set/delete.
5. Move the full tray pixel buffer to Goose (ARGB, not just a 0/1 mask) and
   let C perform only the X11 blit or `CreateDIBSection`/`CreateIconIndirect`.
   The glyph geometry is already in `platform.goose`; this just moves color
   composition and platform icon packing.
6. Use `c_headers` only if an adapter needs the generated Goose types; the
   OS sidecar still needs its own translation unit. If a new feature needs a
   tiny fixed-arity library call with no callbacks, consider an `extern "lib"`
   block before adding more C.
7. Keep the headless contract: `it_platform_init(true, ...)` does no OS
   initialization, `it_platform_inject_event()` drives tests, and every
   policy module stays testable under `goose run`.
8. If callbacks into Goose ever become a hard requirement, the only supported
   route is a C host built with `--standalone --header` or `--shared --header`
   that owns the loop and calls exported Goose functions between calls. Budget
   for build/release/CI and Windows changes, and note that events raised during
   an extern call still have to be queued until the extern returns.

## 6. Testing and verification notes

- `sh test.sh` covers all Goose test roots and `tests/headless_daemon_test.sh`.
- Cross-compile check for the Windows branch from Linux (README):
  `zig cc -target x86_64-windows-gnu -Wall -Wextra -c native.c -I <goose.h include dir>`
- Every test root that compiles `native.c` needs matching libraries in its
  `*_test.build` (`c_libs_linux = ["X11"]`, Windows user32/gdi32/shell32/
  wtsapi32/advapi32).
- `goose check tangent.goose` typechecks the shipped root; `goose build` is the
  final build check (a `*_test.goose` glob does not compile `main`'s file).
