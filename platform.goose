// Native platform layer: tray icon, global hotkeys, screen lock, shutdown,
// local time and path helpers. The C side is in native.c; the tray geometry
// and pure tray/path policy live here so they are memory-safe Goose.

namespace platform;

import std;
import os;
import buildinfo;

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
let EV_TRAY_RESIZE = 12;
let EV_IDLE = 13;
let EV_INSTALL = 14;
let EV_UNINSTALL = 15;
let EV_TOMATO = 16;

let CAP_TRAY = 1;
let CAP_HOTKEYS = 2;
let CAP_LOCK = 4;

let TRAY_WORKING:          i32 = 0;
let TRAY_INTERRUPTED:      i32 = 1;
let TRAY_PAUSED:           i32 = 2;
let TRAY_IDLE:             i32 = 3;
let TRAY_DISTRACTION:      i32 = 4;
let TRAY_NOTICE_INSTALL:   i32 = 5;
let TRAY_NOTICE_UNINSTALL: i32 = 6;
let TRAY_NOTICE_ERROR:     i32 = 7;
let TRAY_TOMATO:           i32 = 8;
let TRAY_TOMATO_DONE:      i32 = 9;

let TRAY_FLASH_SECONDS:        i64 = 3;
let TOMATO_DONE_FLASH_SECONDS: i64 = 5;

let SHAPE_DASH = 0;
let SHAPE_PLAY = 1;
let SHAPE_BARS = 2;
let SHAPE_STOP = 3;
let SHAPE_ELLIPSIS = 4;
let SHAPE_EJECT_DOWN = 5;
let SHAPE_EJECT_UP = 6;
let SHAPE_BANG = 7;
let SHAPE_TOMATO = 8;
let SHAPE_CHECK = 9;

var tray_state_value: i32 = TRAY_IDLE;

extern fn it_platform_init(headless: bool, data_path: const u8[:]) -> i32 = "it_platform_init";
extern fn it_platform_shutdown() = "it_platform_shutdown";
extern fn it_platform_poll() -> i32 = "it_platform_poll";
extern fn it_platform_wait(timeout_ms: i64) -> i32 = "it_platform_wait";
extern fn it_platform_show_status(text: const u8[:]) -> i32 = "it_platform_show_status";
extern fn it_platform_set_tooltip(text: const u8[:]) -> i32 = "it_platform_set_tooltip";
extern fn it_platform_local_date(ts: i64, out: u8[>..]&) -> bool = "it_platform_local_date";
extern fn it_platform_local_time(ts: i64, out: u8[>..]&) -> bool = "it_platform_local_time";
extern fn it_platform_local_day_start(ts: i64) -> i64 = "it_platform_local_day_start";
extern fn it_platform_process_id() -> i64 = "it_platform_process_id";
extern fn it_platform_process_alive(pid: i64) -> bool = "it_platform_process_alive";
extern fn it_platform_platform_name(out: u8[>..]&) -> bool = "it_platform_platform_name";
extern fn it_platform_inject_event(ev: i32) = "it_platform_inject_event";
extern fn it_platform_open_file(path: const u8[:]) -> i32 = "it_platform_open_file";
extern fn it_platform_tray_size(w: i32&, h: i32&) = "it_platform_tray_size";
extern fn it_platform_set_tray_mask(state: i32, w: i32, h: i32,
                                     mask: const u8[:]) -> i32 = "it_platform_set_tray_mask";
extern fn it_platform_set_menu_status(state: const u8[:], since: i64) = "it_platform_set_menu_status";
extern fn it_platform_set_tomato_active(active: bool) = "it_platform_set_tomato_active";
extern fn it_platform_install_autostart() -> i32 = "it_platform_install_autostart";
extern fn it_platform_uninstall_autostart() -> i32 = "it_platform_uninstall_autostart";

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

fn platform_name() -> u8[>..] {
    var out: u8[>..] = [];
    it_platform_platform_name(out);
    return out;
}

fn version() -> const u8[:] {
    return buildinfo::VERSION;
}

fn version_tag() -> const u8[:] {
    return buildinfo::TAG;
}

fn default_data_path() -> u8[>..] {
    var out:   u8[>..] = [];
    var value: u8[>..] = [];
    if platform_name() == "windows" {
        if env("LOCALAPPDATA", value) && value.len > 0 {
            out.append(value);
            out.append("\\tangent\\events.jsonl");
            return out;
        }
        value.clear();
        if env("USERPROFILE", value) && value.len > 0 {
            out.append(value);
            out.append("\\AppData\\Local\\tangent\\events.jsonl");
            return out;
        }
        return out;
    }
    if env("XDG_DATA_HOME", value) && value.len > 0 {
        out.append(value);
        out.append("/tangent/events.jsonl");
        return out;
    }
    value.clear();
    if env("HOME", value) && value.len > 0 {
        out.append(value);
        out.append("/.local/share/tangent/events.jsonl");
        return out;
    }
    return out;
}

fn ensure_parent_dir(path: const u8[:]) -> bool {
    if path.len <= 0 { return false; }
    var last: i64 = -1;
    for c, i in path {
        if c == '/' || c == '\\' { last = i; }
    }
    if last <= 0 { return true; }
    for i in 1..last {
        if path[i] == '/' || path[i] == '\\' {
            var dir: u8[>..] = [];
            dir.append(path[0..i]);
            let _ = make_dir(dir);
        }
    }
    var parent: u8[>..] = [];
    parent.append(path[0..last]);
    let _ = make_dir(parent);
    return true;
}

fn shape_for_state(state: i32) -> i32 {
    if state == TRAY_WORKING { return SHAPE_PLAY; }
    if state == TRAY_INTERRUPTED { return SHAPE_STOP; }
    if state == TRAY_PAUSED { return SHAPE_BARS; }
    if state == TRAY_DISTRACTION { return SHAPE_ELLIPSIS; }
    if state == TRAY_NOTICE_INSTALL { return SHAPE_EJECT_DOWN; }
    if state == TRAY_NOTICE_UNINSTALL { return SHAPE_EJECT_UP; }
    if state == TRAY_NOTICE_ERROR { return SHAPE_BANG; }
    if state == TRAY_TOMATO { return SHAPE_TOMATO; }
    if state == TRAY_TOMATO_DONE { return SHAPE_CHECK; }
    return SHAPE_DASH;
}

fn near_segment(px: i64, py: i64, x1: i64, y1: i64, x2: i64, y2: i64,
                 r: i64) -> bool {
    let dx = x2 - x1;
    let dy = y2 - y1;
    let vx = px - x1;
    let vy = py - y1;
    let len2 = dx * dx + dy * dy;
    if len2 == 0 {
        return vx * vx + vy * vy <= r * r;
    }
    let dot = vx * dx + vy * dy;
    if dot <= 0 {
        return vx * vx + vy * vy <= r * r;
    }
    if dot >= len2 {
        let wx = px - x2;
        let wy = py - y2;
        return wx * wx + wy * wy <= r * r;
    }
    let cross = vx * dy - vy * dx;
    return cross * cross <= r * r * len2;
}

// Whether the glyph covers pixel (x, y) in a w x h icon. Both the X11 and
// Windows tray renderers draw from this exact mask, so the geometries match
// pixel for pixel at the same size. The glyph is laid out in a centered
// square of side min(w, h).
fn shape_pixel(state: i32, x: i64, y: i64, w: i64, h: i64) -> bool {
    let shape = shape_for_state(state);
    var s = w;
    if h < s { s = h; }
    if s < 4 { s = 4; }
    var edge_pad = s / 7;
    if edge_pad < 2 { edge_pad = 2; }
    var glyph_h = s - 2 * edge_pad;
    if glyph_h < 4 { glyph_h = 4; }
    let gy0 = (h - glyph_h) / 2;
    let gy1 = gy0 + glyph_h - 1;
    let cx = w / 2;

    if shape == SHAPE_PLAY {
        if y < gy0 || y > gy1 { return false; }
        var ed = y - gy0;
        if gy1 - y < ed { ed = gy1 - y; }
        var max_ed = (glyph_h - 1) / 2;
        if max_ed < 1 { max_ed = 1; }
        var width_px = s * 64 / 100 + 1;
        if width_px < 3 { width_px = 3; }
        if (w - width_px) % 2 != 0 { width_px -= 1; }
        let left = (w - width_px) / 2;
        let span = (width_px - 1) * ed / max_ed;
        return x >= left && x <= left + span;
    }
    if shape == SHAPE_STOP {
        var side = glyph_h;
        if side < 4 { side = 4; }
        let x0 = (w - side) / 2;
        let y0 = gy0;
        return x >= x0 && x < x0 + side && y >= y0 && y < y0 + side;
    }
    if shape == SHAPE_BARS {
        var bar_w = s * 23 / 100;
        if bar_w < 2 { bar_w = 2; }
        var gap = bar_w;
        if (w - (2 * bar_w + gap)) % 2 != 0 {
            if gap > 2 { gap -= 1; } else { gap += 1; }
        }
        let total = bar_w * 2 + gap;
        let x0 = (w - total) / 2;
        if y < gy0 || y > gy1 { return false; }
        if x >= x0 && x < x0 + bar_w { return true; }
        if x >= x0 + bar_w + gap && x < x0 + 2 * bar_w + gap { return true; }
        return false;
    }
    if shape == SHAPE_ELLIPSIS {
        var dot = s * 23 / 100;
        if dot < 2 { dot = 2; }
        var gap = s * 10 / 100;
        if gap < 2 { gap = 2; }
        let group_w = 3 * dot + 2 * gap;
        let x0 = (w - group_w) / 2;
        let y0 = gy1 - dot + 1;
        if y < y0 || y >= y0 + dot { return false; }
        if x >= x0 && x < x0 + dot { return true; }
        if x >= x0 + dot + gap && x < x0 + 2 * dot + gap { return true; }
        if x >= x0 + 2 * dot + 2 * gap && x < x0 + 3 * dot + 2 * gap { return true; }
        return false;
    }
    if shape == SHAPE_EJECT_UP || shape == SHAPE_EJECT_DOWN {
        var bar_h = s * 23 / 100;
        if bar_h < 2 { bar_h = 2; }
        var gap = glyph_h / 12;
        if gap < 1 { gap = 1; }
        var tri_h = glyph_h - bar_h - gap;
        if tri_h < 3 { tri_h = 3; }
        var half = glyph_h * 3 / 8;
        if half < 1 { half = 1; }
        let bar_y0 = gy1 - bar_h + 1;
        let tri_top = gy0;
        let tri_bottom = gy0 + tri_h - 1;
        if y >= bar_y0 && y <= gy1 {
            var adx = cx - x;
            if x > cx { adx = x - cx; }
            return adx <= half;
        }
        if y < tri_top || y > tri_bottom { return false; }
        var span = 0;
        if shape == SHAPE_EJECT_UP {
            span = half * (y - tri_top) / (tri_h - 1);
        } else {
            span = half * (tri_bottom - y) / (tri_h - 1);
        }
        var adx = cx - x;
        if x > cx { adx = x - cx; }
        return adx <= span;
    }
    if shape == SHAPE_BANG {
        var width = glyph_h / 6;
        if width < 2 { width = 2; }
        var gap = glyph_h / 12;
        if gap < 1 { gap = 1; }
        var dot_h = width;
        let dot_y0 = gy1 - dot_h + 1;
        let half = width / 2;
        var adx = cx - x;
        if x > cx { adx = x - cx; }
        if y >= dot_y0 && y <= gy1 {
            return adx <= half;
        }
        if y < gy0 || y >= dot_y0 - gap { return false; }
        return adx <= half;
    }
    if shape == SHAPE_TOMATO {
        var stem_h = glyph_h * 18 / 100;
        if stem_h < 2 { stem_h = 2; }
        var diameter = glyph_h - stem_h;
        if diameter < 4 { diameter = 4; }
        let radius = diameter / 2;
        let leaf_h = stem_h + 1;
        let total_h = leaf_h + radius * 2 + 1;
        var top_y = (h - total_h) / 2;
        if top_y < 0 { top_y = 0; }
        let body_cy = top_y + leaf_h + radius;
        var adx = cx - x;
        if x > cx { adx = x - cx; }
        let dy = y - body_cy;
        let reach = radius * radius + radius;
        if adx * adx + dy * dy <= reach { return true; }
        // tiny triangle leaf on top, pointing down into the body
        let leaf_bottom = top_y + leaf_h - 1;
        if y >= top_y && y <= leaf_bottom {
            let span = leaf_bottom - y;
            if adx <= span { return true; }
        }
        return false;
    }
    if shape == SHAPE_CHECK {
        var r = glyph_h / 10;
        if r < 1 { r = 1; }
        let p1x = cx - glyph_h * 3 / 8;
        let p1y = gy0 + glyph_h * 4 / 8;
        let p2x = cx - glyph_h / 8;
        let p2y = gy0 + glyph_h * 7 / 8;
        let p3x = cx + glyph_h * 3 / 8;
        let p3y = gy0 + glyph_h * 1 / 8;
        if near_segment(x, y, p1x, p1y, p2x, p2y, r) { return true; }
        return near_segment(x, y, p2x, p2y, p3x, p3y, r);
    }
    // idle dash
    var dw = s * 52 / 100 + 1;
    if dw < 4 { dw = 4; }
    var dh = (s * 18 + 50) / 100 + 1;
    if dh < 3 { dh = 3; }
    let x0 = (w - dw) / 2;
    let y0 = (h - dh) / 2;
    return x >= x0 && x < x0 + dw && y >= y0 && y < y0 + dh;
}

fn build_tray_mask(state: i32, w: i64, h: i64) -> u8[>..] {
    var mask: u8[>..] = [];
    var y:    i64     = 0;
    while y < h {
        var x: i64 = 0;
        while x < w {
            if shape_pixel(state, x, y, w, h) {
                mask.push(1);
            } else {
                mask.push(0);
            }
            x += 1;
        }
        y += 1;
    }
    return mask;
}

fn set_tray_state(state: i32) -> i32 {
    if state < TRAY_WORKING || state > TRAY_TOMATO_DONE { return 0; }
    tray_state_value = state;
    var w: i32 = 0;
    var h: i32 = 0;
    it_platform_tray_size(w, h);
    let mask = build_tray_mask(state, w, h);
    return it_platform_set_tray_mask(state, w, h, mask);
}

fn refresh_tray() -> i32 {
    return set_tray_state(tray_state_value);
}

fn tray_state() -> i32 {
    return tray_state_value;
}
