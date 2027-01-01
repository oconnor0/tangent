// Application glue tests: emission, persistence, lock auto-pause/resume and
// status text. Run with:
//   TZ=UTC TANGENT_HEADLESS=1 goose run app_test.goose

import std;
import os;
import model;
import summary;
import platform;
import app;
import testutil;

fn with_suffix(base: const u8[:], suffix: const u8[:]) -> u8[>..] {
    var p: u8[>..] = [];
    p.append(base);
    p.append(suffix);
    return p;
}

fn cleanup(path: const u8[:]) {
    let _ = delete_file(path);
    let _ = delete_file(model::status_path(path));
}

fn check_full_sequence() {
    let day0: i64 = 1767225600;
    let t0:   i64 = day0 + 100;
    let base = testutil::temp_path("app-seq");
    let path = with_suffix(base, ".jsonl");
    cleanup(path);

    var t = model::new_tracker();
    testutil::check(app::emit(t, path, model::Kind.Start, model::Source.Cli, t0), "start emit");
    testutil::check(t.phase == model::Phase.Working, "working after start");
    testutil::check(app::emit(t, path, model::Kind.Distraction, model::Source.Hotkey, t0 + 10),
                    "distraction emit");
    testutil::check(app::emit(t, path, model::Kind.Interruption, model::Source.Hotkey, t0 + 20),
                    "interruption emit");
    testutil::check(app::emit(t, path, model::Kind.Resume, model::Source.Hotkey, t0 + 30),
                    "resume emit");
    testutil::check(app::emit(t, path, model::Kind.Lock, model::Source.Lock, t0 + 40), "lock emit");
    testutil::check(t.phase == model::Phase.Paused && t.auto_paused, "auto paused");
    testutil::check(app::emit(t, path, model::Kind.Unlock, model::Source.Unlock, t0 + 60), "unlock emit");
    testutil::check(t.phase == model::Phase.Working && !t.auto_paused, "auto resumed");
    testutil::check(app::emit(t, path, model::Kind.Pause, model::Source.Hotkey, t0 + 70), "manual pause");
    testutil::check(app::emit(t, path, model::Kind.Lock, model::Source.Lock, t0 + 80), "lock while paused");
    testutil::check(app::emit(t, path, model::Kind.Unlock, model::Source.Unlock, t0 + 95), "unlock while paused");
    testutil::check(t.phase == model::Phase.Paused, "manual pause survives unlock");
    testutil::check(app::emit(t, path, model::Kind.Resume, model::Source.Hotkey, t0 + 100), "manual resume");
    testutil::check(app::emit(t, path, model::Kind.Shutdown, model::Source.System, t0 + 110), "shutdown emit");
    testutil::check(t.phase == model::Phase.Idle, "idle after shutdown");

    testutil::check_eq_i64(t.distractions, 1, "tracker distractions");
    testutil::check_eq_i64(t.interruptions, 1, "tracker interruptions");
    testutil::check_eq_i64(t.pauses, 2, "tracker pauses");

    let content = model::read_log(path);
    testutil::check(find(content, "\"event\":\"start\",\"source\":\"cli\"") >= 0, "start logged");
    testutil::check(find(content, "\"event\":\"distraction\"") >= 0, "distraction logged");
    testutil::check(find(content, "\"event\":\"interruption\"") >= 0, "interruption logged");
    testutil::check(find(content, "\"event\":\"lock\",\"source\":\"lock\"") >= 0, "lock logged");
    testutil::check(find(content, "\"event\":\"pause\",\"source\":\"lock\"") >= 0, "auto pause logged");
    testutil::check(find(content, "\"event\":\"unlock\",\"source\":\"unlock\"") >= 0, "unlock logged");
    testutil::check(find(content, "\"event\":\"resume\",\"source\":\"unlock\"") >= 0, "auto resume logged");
    testutil::check(find(content, "\"event\":\"shutdown\",\"source\":\"system\"") >= 0, "shutdown logged");
    var expected_lines: i64 = 0;
    for c in content {
        if c == '\n' { expected_lines += 1; }
    }
    testutil::check_eq_i64(expected_lines, 13, "exactly 13 log lines");

    let st, ok = model::read_status_file(path);
    testutil::check(ok && st.state == model::Phase.Idle, "status file shows idle");
    testutil::check_eq_i64(st.since, t0 + 110, "status since is shutdown time");
    testutil::check(st.running, "emit keeps status running true");

    let text = app::status_text(t, path, t0 + 110, false);
    testutil::check(find(text, "Version: ") >= 0, "status shows version");
    testutil::check(find(text, "State: idle") >= 0, "status shows idle");
    testutil::check(find(text, "Idle: 00s") >= 0, "status shows today idle time");
    testutil::check(find(text, "Tomatoes: 0 started, 0 completed (0 uninterrupted, 0 interrupted), 0 abandoned") >= 0,
                    "status shows today tomato count");
    testutil::check(find(text, "Work: 50s") >= 0, "status work 50s");
    testutil::check(find(text, "Work window: 00:01:40 - 00:03:30 (1m 50s)") >= 0,
                    "status work window");
    testutil::check(find(text, "Interruptions: 10s") >= 0, "status interruption 10s");
    testutil::check(find(text, "Pauses: 50s") >= 0, "status pause 50s");
    testutil::check(find(text, "Distractions: 1") >= 0, "status distractions 1");
    testutil::check(find(text, "Session: 2 pauses, 1 interruptions, 1 distractions") >= 0,
                    "status session counts");
    testutil::check(find(text, "Super+Shift+Q") >= 0, "status lists hotkeys");
    testutil::check(find(text, "Super+Shift+D") >= 0, "status lists idle hotkey");
    testutil::check(find(text, "Data: ") >= 0, "status shows data path");

    cleanup(path);
}

fn check_generate_live_html() {
    let day0: i64 = 1767225600;
    let dir = testutil::temp_path("app-html-dir");
    let path = with_suffix(dir, "/events.jsonl");
    cleanup(path);
    var t = model::new_tracker();
    let _ = app::emit(t, path, model::Kind.Start, model::Source.Cli, day0 + 100);
    let now = day0 + 3700;
    let html_path, ok = summary::generate_live_file(path, now);
    testutil::check(ok, "generate_live_file succeeds");
    testutil::check(html_path == with_suffix(dir, "/summary.html"),
                    "summary lives beside the data file as summary.html");
    testutil::check(file_exists(html_path), "summary.html exists on disk");
    var html: u8[>..] = [];
    testutil::check(read_file(html_path, html), "summary.html readable");
    testutil::check(find(html, "Tangent Summary") >= 0, "summary html has heading");
    testutil::check(find(html, "1h 00m 00s") >= 0, "summary html has extended work time");
    cleanup(path);
    let _ = delete_file(html_path);
    let _ = delete_dir(dir);
}

fn check_live_status_and_auto_lock() {
    let day0:     i64 = 1767225600;
    let start_ts: i64 = day0 + 100;
    let base = testutil::temp_path("app-live");
    let path = with_suffix(base, ".jsonl");
    cleanup(path);

    var t = model::new_tracker();
    let _ = app::emit(t, path, model::Kind.Start, model::Source.Cli, start_ts);

    let now = day0 + 3700; // 1 hour after start
    let text = app::status_text(t, path, now, true);
    testutil::check(find(text, "State: working since ") >= 0, "live status working");
    testutil::check(find(text, "Work: 1h 00m 00s") >= 0, "live status extends open work to now");

    let _ = app::emit(t, path, model::Kind.Lock, model::Source.Lock, now);
    testutil::check(t.auto_paused, "lock marks auto paused");
    let text2 = app::status_text(t, path, now + 300, true);
    testutil::check(find(text2, "Auto-paused by screen lock") >= 0, "live status shows auto pause");
    testutil::check(find(text2, "State: paused since ") >= 0, "live status paused");
    testutil::check(find(text2, "Pauses: 5m 00s") >= 0, "live status pause extends to now");
    testutil::check(find(text2, "Work: 1h 00m 00s") >= 0, "work total frozen during pause");

    let _ = app::emit(t, path, model::Kind.Unlock, model::Source.Unlock, now + 300);
    testutil::check(!t.auto_paused && t.phase == model::Phase.Working, "unlock resumes live");

    cleanup(path);
}

fn check_tray_state_mapping() {
    let day0: i64 = 1767225600;
    let t0:   i64 = day0 + 100;
    let base = testutil::temp_path("app-tray");
    let path = with_suffix(base, ".jsonl");
    cleanup(path);

    var t = model::new_tracker();
    let _ = app::emit(t, path, model::Kind.Start, model::Source.Cli, t0);
    testutil::check(platform::tray_state() == platform::TRAY_WORKING,
                    "tray working after start");
    let _ = app::emit(t, path, model::Kind.Interruption, model::Source.Hotkey, t0 + 10);
    testutil::check(platform::tray_state() == platform::TRAY_INTERRUPTED,
                    "tray interrupted after interruption");
    let _ = app::emit(t, path, model::Kind.Pause, model::Source.Hotkey, t0 + 20);
    testutil::check(platform::tray_state() == platform::TRAY_PAUSED,
                    "tray paused after pause");
    let _ = app::emit(t, path, model::Kind.Resume, model::Source.Hotkey, t0 + 30);
    testutil::check(platform::tray_state() == platform::TRAY_WORKING,
                    "tray working after resume");
    let _ = app::emit(t, path, model::Kind.Lock, model::Source.Lock, t0 + 40);
    testutil::check(platform::tray_state() == platform::TRAY_PAUSED,
                    "tray paused after screen lock");
    let _ = app::emit(t, path, model::Kind.Unlock, model::Source.Unlock, t0 + 50);
    testutil::check(platform::tray_state() == platform::TRAY_WORKING,
                    "tray working after unlock");
    let _ = app::emit(t, path, model::Kind.Idle, model::Source.Hotkey, t0 + 55);
    testutil::check(platform::tray_state() == platform::TRAY_IDLE,
                    "tray idle after idle event");
    let _ = app::emit(t, path, model::Kind.Distraction, model::Source.Hotkey, t0 + 60);
    testutil::check(platform::tray_state() == platform::TRAY_DISTRACTION,
                    "tray flashes distraction");
    let _ = app::emit(t, path, model::Kind.Shutdown, model::Source.System, t0 + 70);
    testutil::check(platform::tray_state() == platform::TRAY_IDLE,
                    "tray idle after shutdown");
    cleanup(path);
}

fn check_idle_resume() {
    let t0: i64 = 1767225600 + 100;
    let base = testutil::temp_path("app-idle");
    let path = with_suffix(base, ".jsonl");
    cleanup(path);

    var t = model::new_tracker();
    testutil::check(t.phase == model::Phase.Idle, "tracker starts idle");
    testutil::check(platform::tray_state() == platform::TRAY_IDLE, "tray starts idle");
    testutil::check(app::emit(t, path, model::Kind.Resume, model::Source.Hotkey, t0),
                    "resume from idle emit");
    testutil::check(t.phase == model::Phase.Working, "working after idle resume");
    testutil::check(platform::tray_state() == platform::TRAY_WORKING,
                    "tray working after idle resume");
    let content = model::read_log(path);
    testutil::check(find(content, "\"event\":\"start\",\"source\":\"hotkey\"") >= 0,
                    "idle resume logs start");
    cleanup(path);
}

fn check_tomato_status() {
    let t0: i64 = 1767225600 + 100;
    let base = testutil::temp_path("app-tomato");
    let path = with_suffix(base, ".jsonl");
    cleanup(path);

    var t = model::new_tracker();
    testutil::check(app::emit(t, path, model::Kind.TomatoStart, model::Source.Hotkey, t0),
                    "tomato start emit");
    testutil::check(t.phase == model::Phase.Working && t.tomato_active, "tomato active");
    testutil::check(platform::tray_state() == platform::TRAY_TOMATO, "tray tomato active");
    let text = app::status_text(t, path, t0 + 100, false);
    testutil::check(find(text, "Tomato: active") >= 0, "status shows active tomato");
    testutil::check(find(text, "23m 20s remaining") >= 0, "status shows tomato remaining");
    let _ = app::emit(t, path, model::Kind.Pause, model::Source.Hotkey, t0 + 100);
    testutil::check(!t.tomato_active && t.phase == model::Phase.Paused,
                    "pause abandons tomato");
    testutil::check(platform::tray_state() == platform::TRAY_PAUSED,
                    "tray paused after abandoning tomato");
    let text2 = app::status_text(t, path, t0 + 200, false);
    testutil::check(find(text2, "Tomato: active") < 0,
                    "status hides abandoned tomato");
    let _ = app::emit(t, path, model::Kind.TomatoStart, model::Source.Hotkey, t0 + 200);
    testutil::check(t.phase == model::Phase.Working && t.tomato_active,
                    "tomato auto-resumes from pause");
    testutil::check(platform::tray_state() == platform::TRAY_TOMATO,
                    "tray tomato after auto-resume");
    let _ = app::emit(t, path, model::Kind.Distraction, model::Source.Hotkey, t0 + 300);
    testutil::check(t.tomato_active && t.tomato_interrupted,
                    "distraction marks tomato interrupted");
    let text3 = app::status_text(t, path, t0 + 400, false);
    testutil::check(find(text3, "Tomato: active (interrupted)") >= 0,
                    "status shows interrupted tomato");
    let _ = app::emit(t, path, model::Kind.TomatoDone, model::Source.Timer, t0 + 1700);
    testutil::check(!t.tomato_active && t.phase == model::Phase.Working,
                    "timer ends tomato and keeps working");
    testutil::check(platform::tray_state() == platform::TRAY_WORKING,
                    "tray working after tomato done");
    let text4 = app::status_text(t, path, t0 + 1700, false);
    testutil::check(find(text4, "Tomatoes: 2 started, 1 completed (0 uninterrupted, 1 interrupted), 1 abandoned") >= 0,
                    "status shows tomato counts");
    cleanup(path);
}

fn check_wait_timeout() {
    var t = model::new_tracker();
    testutil::check_eq_i64(app::wait_timeout_ms(t, 0, 1000), 3600000, "default wait is capped");
    t.tomato_active = true;
    t.tomato_deadline = 1300;
    testutil::check_eq_i64(app::wait_timeout_ms(t, 0, 1000), 300, "tomato deadline shortens wait");
    testutil::check_eq_i64(app::wait_timeout_ms(t, 1100, 1000), 100, "flash deadline shortens wait");
    testutil::check_eq_i64(app::wait_timeout_ms(t, 900, 1000), 1, "past deadlines wait at least 1 ms");
}

fn main() {
    check_wait_timeout();
    check_idle_resume();
    check_full_sequence();
    check_generate_live_html();
    check_live_status_and_auto_lock();
    check_tray_state_mapping();
    check_tomato_status();
    print("app_test: ok (", testutil::check_count, " checks)");
}
