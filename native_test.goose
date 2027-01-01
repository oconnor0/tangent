// Native platform layer tests in headless mode. Run with:
//   TZ=UTC TANGENT_HEADLESS=1 goose run native_test.goose

import std;
import os;
import platform;
import testutil;

fn check_time() {
    testutil::check(platform::local_date(0) == "1970-01-01", "epoch local date");
    testutil::check(platform::local_time(0) == "00:00:00", "epoch local time");
    testutil::check(platform::local_date(1767225600) == "2026-01-01", "2026-01-01 local date");
    testutil::check(platform::local_time(1767225600 + 3661) == "01:01:01", "01:01:01 local time");
    testutil::check(platform::local_day_start(1767225600) == 1767225600, "midnight is its own day start");
    testutil::check(platform::local_day_start(1767225600 + 3600) == 1767225600, "day start at 01:00");
    testutil::check(platform::local_day_start(1767225600 - 1) == 1767225600 - 86400,
                    "day start for previous day's last second");
}

fn check_process_and_platform() {
    let name = platform::platform_name();
    testutil::check(name == "linux" || name == "windows", "platform name is linux or windows");
    let pid = platform::it_platform_process_id();
    testutil::check(pid > 0, "process id is positive");
    testutil::check(platform::it_platform_process_alive(pid), "own process is alive");
    testutil::check(!platform::it_platform_process_alive(0), "pid 0 is not alive");
    testutil::check(!platform::it_platform_process_alive(-1), "negative pid is not alive");
}

fn check_default_path_and_dirs() {
    let p = platform::default_data_path();
    testutil::check(p.len > 0, "default data path is not empty");
    testutil::check(find(p, "tangent") >= 0, "default path mentions tangent");
    testutil::check(ends_with(p, "events.jsonl"), "default path ends in events.jsonl");

    var dir: u8[>..] = [];
    dir.append(temp_dir());
    dir.append("/tangent-native-");
    format_int(dir, platform::it_platform_process_id());
    var target: u8[>..] = [];
    target.append(dir);
    target.append("/outer/inner/events.jsonl");
    testutil::check(platform::ensure_parent_dir(target), "ensure parent returns true");
    var inner: u8[>..] = [];
    inner.append(dir);
    inner.append("/outer/inner");
    testutil::check(is_dir(inner), "nested parent directory exists");
    var outer: u8[>..] = [];
    outer.append(dir);
    outer.append("/outer");
    let _ = delete_dir(inner);
    let _ = delete_dir(outer);
    let _ = delete_dir(dir);
    testutil::check(!is_dir(inner), "test directory cleaned up");
}

fn check_headless_lifecycle() {
    let caps = platform::it_platform_init(true, "");
    testutil::check(caps == 0, "headless init reports no native capabilities");
    testutil::check(platform::tray_state() == platform::TRAY_IDLE, "tray starts idle");
    testutil::check(platform::it_platform_poll() == platform::EV_NONE, "headless poll returns none");

    platform::it_platform_inject_event(platform::EV_DISTRACTION);
    platform::it_platform_inject_event(platform::EV_INTERRUPTION);
    platform::it_platform_inject_event(platform::EV_PAUSE);
    platform::it_platform_inject_event(platform::EV_RESUME);
    platform::it_platform_inject_event(platform::EV_TRAY);
    platform::it_platform_inject_event(platform::EV_LOCK);
    platform::it_platform_inject_event(platform::EV_UNLOCK);
    platform::it_platform_inject_event(platform::EV_SHOW_HTML);
    platform::it_platform_inject_event(platform::EV_QUIT);
    testutil::check(platform::it_platform_poll() == platform::EV_DISTRACTION, "poll distraction");
    testutil::check(platform::it_platform_poll() == platform::EV_INTERRUPTION, "poll interruption");
    testutil::check(platform::it_platform_poll() == platform::EV_PAUSE, "poll pause");
    testutil::check(platform::it_platform_poll() == platform::EV_RESUME, "poll resume");
    testutil::check(platform::it_platform_poll() == platform::EV_TRAY, "poll tray");
    testutil::check(platform::it_platform_poll() == platform::EV_LOCK, "poll lock");
    testutil::check(platform::it_platform_poll() == platform::EV_UNLOCK, "poll unlock");
    testutil::check(platform::it_platform_poll() == platform::EV_SHOW_HTML, "poll show html");
    testutil::check(platform::it_platform_poll() == platform::EV_QUIT, "poll quit");
    testutil::check(platform::it_platform_poll() == platform::EV_NONE, "queue drains");

    platform::it_platform_inject_event(platform::EV_PAUSE);
    testutil::check(platform::it_platform_wait(1000) == platform::EV_PAUSE,
                    "headless wait returns queued event");
    testutil::check(platform::it_platform_wait(1000) == platform::EV_NONE,
                    "headless wait does not block on an empty queue");

    testutil::check(platform::it_platform_show_status("headless status") == 0,
                    "headless show_status does not spawn a dialog");
    testutil::check(platform::it_platform_set_tooltip("tooltip") == 0,
                    "headless set_tooltip is a no-op");
    testutil::check(platform::it_platform_open_file("/tmp/tangent-show.html") == 0,
                    "headless open_file does not spawn a browser");

    testutil::check(platform::set_tray_state(platform::TRAY_WORKING) == 1,
                    "set tray working");
    testutil::check(platform::tray_state() == platform::TRAY_WORKING,
                    "displayed tray working");
    testutil::check(platform::set_tray_state(platform::TRAY_INTERRUPTED) == 1,
                    "set tray interrupted");
    testutil::check(platform::tray_state() == platform::TRAY_INTERRUPTED,
                    "displayed tray interrupted");
    testutil::check(platform::set_tray_state(platform::TRAY_PAUSED) == 1,
                    "set tray paused");
    testutil::check(platform::tray_state() == platform::TRAY_PAUSED,
                    "displayed tray paused");
    testutil::check(platform::set_tray_state(platform::TRAY_IDLE) == 1,
                    "set tray idle");
    testutil::check(platform::tray_state() == platform::TRAY_IDLE,
                    "displayed tray idle");
    testutil::check(platform::set_tray_state(platform::TRAY_DISTRACTION) == 1,
                    "set tray distraction");
    testutil::check(platform::tray_state() == platform::TRAY_DISTRACTION,
                    "displayed tray distraction");
    testutil::check(platform::set_tray_state(platform::TRAY_NOTICE_INSTALL) == 1,
                    "set tray install notice");
    testutil::check(platform::set_tray_state(platform::TRAY_NOTICE_UNINSTALL) == 1,
                    "set tray uninstall notice");
    testutil::check(platform::set_tray_state(platform::TRAY_NOTICE_ERROR) == 1,
                    "set tray error notice");
    testutil::check(platform::tray_state() == platform::TRAY_NOTICE_ERROR,
                    "displayed tray error notice");
    testutil::check(platform::set_tray_state(platform::TRAY_TOMATO) == 1,
                    "set tray tomato");
    testutil::check(platform::tray_state() == platform::TRAY_TOMATO,
                    "displayed tray tomato");
    testutil::check(platform::set_tray_state(platform::TRAY_TOMATO_DONE) == 1,
                    "set tray tomato done");
    testutil::check(platform::tray_state() == platform::TRAY_TOMATO_DONE,
                    "displayed tray tomato done");
    testutil::check(platform::set_tray_state(99) == 0, "invalid tray state rejected");
    testutil::check(platform::set_tray_state(platform::TRAY_WORKING) == 1,
                    "restore tray working");
    platform::it_platform_shutdown();
    testutil::check(platform::it_platform_poll() == platform::EV_NONE, "shutdown leaves poll empty");
}

fn shape_height(state: i32, w: i32, h: i32) -> i64 {
    var top:    i64 = h;
    var bottom: i64 = -1;
    for y in h {
        for x in w {
            if platform::shape_pixel(state, x, y, w, h) {
                if y < top { top = y; }
                if y > bottom { bottom = y; }
            }
        }
    }
    if bottom < top { return 0; }
    return bottom - top + 1;
}

fn check_shape_geometry() {
    let states = [
        platform::TRAY_WORKING,
        platform::TRAY_INTERRUPTED,
        platform::TRAY_PAUSED,
    ];
    for st in states {
        testutil::check_eq_i64(shape_height(st, 27, 22), 16, "X11 symbol height is 16 of 22");
        testutil::check_eq_i64(shape_height(st, 32, 32), 24, "Windows symbol height is 24 of 32");
        for y in 22 {
            for x in 27 {
                let p = platform::shape_pixel(st, x, y, 27, 22);
                let mirrored_v = platform::shape_pixel(st, x, 21 - y, 27, 22);
                testutil::check(p == mirrored_v, "X11 symbol is vertically symmetric");
            }
        }
    }
    testutil::check_eq_i64(shape_height(platform::TRAY_DISTRACTION, 27, 22), 5,
                            "X11 ellipsis is 5 px tall");
    testutil::check_eq_i64(shape_height(platform::TRAY_DISTRACTION, 32, 32), 7,
                            "Windows ellipsis is 7 px tall");
    var distraction_count: i64 = 0;
    for y in 22 {
        for x in 27 {
            if platform::shape_pixel(platform::TRAY_DISTRACTION, x, y, 27, 22) {
                distraction_count += 1;
            }
        }
    }
    testutil::check_eq_i64(distraction_count, 75, "ellipsis is three 5x5 square dots");
    for st in [platform::TRAY_PAUSED, platform::TRAY_DISTRACTION, platform::TRAY_TOMATO,
                platform::TRAY_NOTICE_INSTALL, platform::TRAY_NOTICE_UNINSTALL,
                platform::TRAY_NOTICE_ERROR] {
        for y in 22 {
            for x in 27 {
                let p = platform::shape_pixel(st, x, y, 27, 22);
                let mirrored_h = platform::shape_pixel(st, 26 - x, y, 27, 22);
                testutil::check(p == mirrored_h, "X11 symbol is horizontally symmetric");
            }
        }
    }
    for st in [platform::TRAY_NOTICE_INSTALL, platform::TRAY_NOTICE_UNINSTALL,
                platform::TRAY_NOTICE_ERROR] {
        testutil::check_eq_i64(shape_height(st, 27, 22), 16, "notice symbol height is 16 of 22");
        testutil::check_eq_i64(shape_height(st, 32, 32), 24, "notice symbol height is 24 of 32");
    }
    testutil::check_eq_i64(shape_height(platform::TRAY_TOMATO, 27, 22), 18,
                            "tomato symbol height is 18 of 22");
    testutil::check_eq_i64(shape_height(platform::TRAY_TOMATO, 32, 32), 26,
                            "tomato symbol height is 26 of 32");
    // Stop square: 16x16 in the 27x22 slot (was too small before).
    var stop_count: i64 = 0;
    for y in 22 {
        for x in 27 {
            if platform::shape_pixel(platform::TRAY_INTERRUPTED, x, y, 27, 22) {
                stop_count += 1;
            }
        }
    }
    testutil::check_eq_i64(stop_count, 256, "stop square is 16x16");
    // Pause bars: two 5x16 bars = 160 white pixels, not thin.
    var pause_count: i64 = 0;
    for y in 22 {
        for x in 27 {
            if platform::shape_pixel(platform::TRAY_PAUSED, x, y, 27, 22) {
                pause_count += 1;
            }
        }
    }
    testutil::check_eq_i64(pause_count, 160, "pause bars are two 5x16 bars");
    var idle_count: i64 = 0;
    for y in 22 {
        for x in 27 {
            if platform::shape_pixel(platform::TRAY_IDLE, x, y, 27, 22) {
                idle_count += 1;
            }
        }
    }
    testutil::check_eq_i64(idle_count, 60, "idle dash is 12x5 on X11");
    testutil::check_eq_i64(shape_height(platform::TRAY_IDLE, 32, 32), 7,
                            "idle dash is 7 px tall on Windows");
}

fn main() {
    check_time();
    check_process_and_platform();
    check_default_path_and_dirs();
    check_shape_geometry();
    check_headless_lifecycle();
    print("native_test: ok (", testutil::check_count, " checks)");
}
