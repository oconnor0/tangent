// Native platform layer: tray icon, global hotkeys, screen lock, shutdown,
// local time and path helpers. The C side is in native.c.

namespace platform;

import std;

let EV_NONE = 0;
let EV_DISTRACTION = 1;
let EV_INTERRUPTION = 2;
let EV_PAUSE = 3;
let EV_RESUME = 4;
let EV_TRAY = 5;
let EV_LOCK = 6;
let EV_UNLOCK = 7;
let EV_SHUTDOWN = 8;
let EV_LOGOFF = 9;
let EV_QUIT = 10;
let EV_SHOW_HTML = 11;

let CAP_TRAY = 1;
let CAP_HOTKEYS = 2;
let CAP_LOCK = 4;

let TRAY_WORKING:     i32 = 0;
let TRAY_INTERRUPTED: i32 = 1;
let TRAY_PAUSED:      i32 = 2;
let TRAY_IDLE:        i32 = 3;
let TRAY_DISTRACTION: i32 = 4;

extern fn it_platform_init(headless: bool, data_path: const u8[:]) -> i32 = "it_platform_init";
extern fn it_platform_shutdown() = "it_platform_shutdown";
extern fn it_platform_poll() -> i32 = "it_platform_poll";
extern fn it_platform_show_status(text: const u8[:]) -> i32 = "it_platform_show_status";
extern fn it_platform_set_tooltip(text: const u8[:]) -> i32 = "it_platform_set_tooltip";
extern fn it_platform_default_data_path(out: u8[>..]&) -> bool = "it_platform_default_data_path";
extern fn it_platform_ensure_parent_dir(path: const u8[:]) -> bool = "it_platform_ensure_parent_dir";
extern fn it_platform_local_date(ts: i64, out: u8[>..]&) -> bool = "it_platform_local_date";
extern fn it_platform_local_time(ts: i64, out: u8[>..]&) -> bool = "it_platform_local_time";
extern fn it_platform_local_day_start(ts: i64) -> i64 = "it_platform_local_day_start";
extern fn it_platform_process_id() -> i64 = "it_platform_process_id";
extern fn it_platform_process_alive(pid: i64) -> bool = "it_platform_process_alive";
extern fn it_platform_platform_name(out: u8[>..]&) -> bool = "it_platform_platform_name";
extern fn it_platform_inject_event(ev: i32) = "it_platform_inject_event";
extern fn it_platform_open_file(path: const u8[:]) -> i32 = "it_platform_open_file";
extern fn it_platform_set_tray_state(state: i32) -> i32 = "it_platform_set_tray_state";
extern fn it_platform_flash_tray() -> i32 = "it_platform_flash_tray";
extern fn it_platform_tray_state() -> i32 = "it_platform_tray_state";
extern fn it_platform_shape_pixel(state: i64, x: i64, y: i64, w: i64, h: i64) -> bool = "it_platform_shape_pixel";

fn local_date(ts: i64) -> u8[>..] {
    var out: u8[>..] = [];
    it_platform_local_date(ts, out);
    return out;
}

fn local_time(ts: i64) -> u8[>..] {
    var out: u8[>..] = [];
    it_platform_local_time(ts, out);
    return out;
}

fn local_day_start(ts: i64) -> i64 {
    return it_platform_local_day_start(ts);
}

fn default_data_path() -> u8[>..] {
    var out: u8[>..] = [];
    it_platform_default_data_path(out);
    return out;
}

fn platform_name() -> u8[>..] {
    var out: u8[>..] = [];
    it_platform_platform_name(out);
    return out;
}
