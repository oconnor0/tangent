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
    testutil::check(platform::it_platform_ensure_parent_dir(target), "ensure parent returns true");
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

    testutil::check(platform::it_platform_show_status("headless status") == 0,
                    "headless show_status does not spawn a dialog");
    testutil::check(platform::it_platform_set_tooltip("tooltip") == 0,
                    "headless set_tooltip is a no-op");
    testutil::check(platform::it_platform_open_file("/tmp/tangent-show.html") == 0,
                    "headless open_file does not spawn a browser");

    testutil::check(platform::it_platform_set_tray_state(platform::TRAY_WORKING) == 1,
                    "set tray working");
    testutil::check(platform::it_platform_tray_state() == platform::TRAY_WORKING,
                    "displayed tray working");
    testutil::check(platform::it_platform_set_tray_state(platform::TRAY_INTERRUPTED) == 1,
                    "set tray interrupted");
    testutil::check(platform::it_platform_tray_state() == platform::TRAY_INTERRUPTED,
                    "displayed tray interrupted");
    testutil::check(platform::it_platform_set_tray_state(platform::TRAY_PAUSED) == 1,
                    "set tray paused");
    testutil::check(platform::it_platform_tray_state() == platform::TRAY_PAUSED,
                    "displayed tray paused");
    testutil::check(platform::it_platform_set_tray_state(platform::TRAY_IDLE) == 1,
                    "set tray idle");
    testutil::check(platform::it_platform_tray_state() == platform::TRAY_IDLE,
                    "displayed tray idle");
    testutil::check(platform::it_platform_set_tray_state(platform::TRAY_WORKING) == 1,
                    "restore tray working");
    testutil::check(platform::it_platform_flash_tray() == 1, "flash tray distraction");
    testutil::check(platform::it_platform_tray_state() == platform::TRAY_DISTRACTION,
                    "displayed tray distraction during flash");
    testutil::check(platform::it_platform_set_tray_state(99) == 0, "invalid tray state rejected");
    testutil::check(platform::it_platform_set_tray_state(platform::TRAY_IDLE) == 1,
                    "idle clears flash");
    testutil::check(platform::it_platform_tray_state() == platform::TRAY_IDLE,
                    "displayed tray idle after flash clear");
    platform::it_platform_shutdown();
    testutil::check(platform::it_platform_poll() == platform::EV_NONE, "shutdown leaves poll empty");
}

fn main() {
    check_time();
    check_process_and_platform();
    check_default_path_and_dirs();
    check_headless_lifecycle();
    print("native_test: ok (", testutil::check_count, " checks)");
}
