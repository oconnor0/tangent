// Event-log model and state-machine tests. Run with:
//   TZ=UTC TANGENT_HEADLESS=1 goose run model_test.goose

import std;
import os;
import model;
import platform;
import testutil;

fn temp_log() -> u8[>..] {
    var p: u8[>..] = [];
    p.append(temp_dir());
    p.append("/tangent-model-");
    format_int(p, platform::it_platform_process_id());
    p.append(".jsonl");
    return p;
}

fn check_kind_roundtrip() {
    let kinds = [
        model::Kind.Start,
        model::Kind.Distraction,
        model::Kind.Interruption,
        model::Kind.Pause,
        model::Kind.Resume,
        model::Kind.Idle,
        model::Kind.TomatoStart,
        model::Kind.TomatoDone,
        model::Kind.TomatoAbandon,
        model::Kind.Lock,
        model::Kind.Unlock,
        model::Kind.Shutdown,
        model::Kind.Logoff,
        model::Kind.Stop,
    ];
    for k in kinds {
        let name = model::kind_name(k);
        testutil::check(model::parse_kind(name) == k, "kind name roundtrip");
        testutil::check(name.len > 0, "kind name non-empty");
    }
    testutil::check(model::parse_kind("bogus") == model::Kind.Unknown, "unknown kind");
    testutil::check(model::source_name(model::Source.Lock) == "lock", "source name lock");
    testutil::check(model::source_name(model::Source.Timer) == "timer", "source name timer");
    testutil::check(model::parse_source("unlock") == model::Source.Unlock, "parse source unlock");
    testutil::check(model::parse_source("bogus") == model::Source.Unknown, "unknown source");
}

fn check_tomato_state() {
    var t = model::new_tracker();
    var lines: u8[>..] = [];
    testutil::check(model::apply(lines, t, model::Kind.TomatoStart, model::Source.Hotkey, 100),
                    "tomato start from idle");
    testutil::check(t.phase == model::Phase.Working && t.tomato_active,
                    "tomato starts work");
    testutil::check_eq_i64(t.tomato_started, 100, "tomato started ts");
    testutil::check_eq_i64(t.tomato_deadline, 1600, "tomato deadline is 25m");
    testutil::check(!model::apply(lines, t, model::Kind.TomatoStart, model::Source.Hotkey, 110),
                    "duplicate tomato start ignored");
    testutil::check(model::apply(lines, t, model::Kind.Distraction, model::Source.Hotkey, 120),
                    "tomato distraction");
    testutil::check(t.tomato_interrupted && t.tomato_deadline == 1600,
                    "distraction interrupts tomato without holding timer");
    testutil::check(model::apply(lines, t, model::Kind.Pause, model::Source.Hotkey, 200),
                    "tomato pause");
    testutil::check(!t.tomato_active && t.phase == model::Phase.Paused,
                    "pause abandons tomato");
    testutil::check(model::apply(lines, t, model::Kind.TomatoStart, model::Source.Hotkey, 210),
                    "tomato start from paused resumes");
    testutil::check(t.phase == model::Phase.Working && t.tomato_active &&
                     t.tomato_deadline == 1710,
                    "tomato start from paused starts fresh timer");
    testutil::check(model::apply(lines, t, model::Kind.Interruption, model::Source.Hotkey, 220),
                    "tomato interruption");
    testutil::check(!t.tomato_active && t.phase == model::Phase.Interrupted,
                    "interruption abandons tomato");
    testutil::check(model::apply(lines, t, model::Kind.Resume, model::Source.Hotkey, 230),
                    "resume after tomato interruption");
    testutil::check(model::apply(lines, t, model::Kind.TomatoStart, model::Source.Hotkey, 240),
                    "third tomato start");
    testutil::check(model::apply(lines, t, model::Kind.Distraction, model::Source.Hotkey, 250),
                    "third tomato distraction");
    testutil::check(t.tomato_interrupted, "third tomato marked interrupted");
    testutil::check(model::apply(lines, t, model::Kind.TomatoDone, model::Source.Timer, 1740),
                    "third tomato done");
    testutil::check(!t.tomato_active && t.phase == model::Phase.Working,
                    "tomato done leaves working");
    testutil::check(model::apply(lines, t, model::Kind.TomatoStart, model::Source.Hotkey, 1800),
                    "fourth tomato start");
    testutil::check(model::apply(lines, t, model::Kind.Idle, model::Source.Hotkey, 1810),
                    "idle abandons tomato");
    testutil::check(!t.tomato_active && t.phase == model::Phase.Idle,
                    "idle clears tomato");
    var text: u8[>..] = [];
    text.append(lines);
    testutil::check(find(text, "\"event\":\"tomato_start\"") >= 0, "tomato_start logged");
    testutil::check(find(text, "\"event\":\"tomato_done\",\"source\":\"timer\"") >= 0,
                    "tomato_done logged");
    testutil::check(find(text, "\"event\":\"tomato_abandon\"") >= 0,
                    "tomato_abandon logged");
}

fn check_json_roundtrip() {
    var out: u8[>..] = [];
    let e = model::Event { ts: 123, kind: model::Kind.Interruption, source: model::Source.Hotkey };
    model::format_event_line(out, e);
    testutil::check(out == "{\"ts\":123,\"event\":\"interruption\",\"source\":\"hotkey\"}\n",
                    "exact JSON line format");
    let parsed, ok = model::parse_event_line(out);
    testutil::check(ok, "parse valid line");
    testutil::check(parsed.ts == 123, "parsed ts");
    testutil::check(parsed.kind == model::Kind.Interruption, "parsed kind");
    testutil::check(parsed.source == model::Source.Hotkey, "parsed source");

    let _, blank_ok = model::parse_event_line("   ");
    testutil::check(!blank_ok, "blank line rejected");
    let _, bad_ok = model::parse_event_line("{not json}");
    testutil::check(!bad_ok, "garbage rejected");
    let _, missing_ok = model::parse_event_line("{\"ts\":1,\"event\":\"start\"}");
    testutil::check(missing_ok, "source is optional");
    let _, no_ts_ok = model::parse_event_line("{\"event\":\"start\"}");
    testutil::check(!no_ts_ok, "ts is required");
}

fn check_state_machine() {
    var t = model::new_tracker();
    var lines: u8[>..] = [];
    testutil::check(model::apply(lines, t, model::Kind.Start, model::Source.Cli, 1000), "start applies");
    testutil::check(t.phase == model::Phase.Working && t.since == 1000, "working since 1000");

    testutil::check(model::apply(lines, t, model::Kind.Distraction, model::Source.Hotkey, 1010), "distraction applies");
    testutil::check(t.distractions == 1 && t.phase == model::Phase.Working, "distraction instantaneous");

    testutil::check(model::apply(lines, t, model::Kind.Interruption, model::Source.Hotkey, 1020), "interruption starts");
    testutil::check(t.phase == model::Phase.Interrupted && t.interruptions == 1, "interrupted");
    testutil::check(!model::apply(lines, t, model::Kind.Interruption, model::Source.Hotkey, 1025),
                    "duplicate interruption ignored");
    testutil::check(t.since == 1020, "ignored event leaves since alone");

    testutil::check(model::apply(lines, t, model::Kind.Pause, model::Source.Hotkey, 1030), "pause from interrupted");
    testutil::check(t.phase == model::Phase.Paused && t.pauses == 1 && !t.auto_paused, "paused manually");
    testutil::check(model::apply(lines, t, model::Kind.Resume, model::Source.Hotkey, 1040), "resume applies");
    testutil::check(t.phase == model::Phase.Working && t.since == 1040, "working after resume");
    testutil::check(!model::apply(lines, t, model::Kind.Resume, model::Source.Hotkey, 1045),
                    "resume while working ignored");

    testutil::check(model::apply(lines, t, model::Kind.Lock, model::Source.Lock, 1060), "lock applies");
    testutil::check(t.phase == model::Phase.Paused && t.auto_paused && t.pauses == 2, "lock auto-pauses");
    testutil::check(model::apply(lines, t, model::Kind.Unlock, model::Source.Unlock, 1090), "unlock applies");
    testutil::check(t.phase == model::Phase.Working && !t.auto_paused, "unlock auto-resumes");

    testutil::check(model::apply(lines, t, model::Kind.Pause, model::Source.Hotkey, 1200), "manual pause");
    testutil::check(t.phase == model::Phase.Paused && !t.auto_paused, "manual pause not auto");
    testutil::check(model::apply(lines, t, model::Kind.Lock, model::Source.Lock, 1210), "lock while manually paused");
    testutil::check(t.phase == model::Phase.Paused && !t.auto_paused, "lock does not claim manual pause");
    testutil::check(model::apply(lines, t, model::Kind.Unlock, model::Source.Unlock, 1220), "unlock while manually paused");
    testutil::check(t.phase == model::Phase.Paused, "unlock does not resume manual pause");
    testutil::check(model::apply(lines, t, model::Kind.Resume, model::Source.Hotkey, 1230), "manual resume");

    testutil::check(model::apply(lines, t, model::Kind.Shutdown, model::Source.System, 1300), "shutdown applies");
    testutil::check(t.phase == model::Phase.Idle && !t.auto_paused, "shutdown idles");
    testutil::check(model::apply(lines, t, model::Kind.Resume, model::Source.Hotkey, 1310),
                    "resume from idle starts work");
    testutil::check(t.phase == model::Phase.Working && t.since == 1310,
                    "working after resume from idle");
    testutil::check(model::apply(lines, t, model::Kind.Idle, model::Source.Hotkey, 1320),
                    "idle applies");
    testutil::check(t.phase == model::Phase.Idle && t.since == 1320,
                    "idle after idle event");
    testutil::check(!model::apply(lines, t, model::Kind.Idle, model::Source.Hotkey, 1325),
                    "idle is idempotent");
    testutil::check(t.pauses == 3, "three pause begins");

    var expected: u8[>..] = [];
    expected.append("{\"ts\":1000,\"event\":\"start\",\"source\":\"cli\"}\n");
    expected.append("{\"ts\":1010,\"event\":\"distraction\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":1020,\"event\":\"interruption\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":1030,\"event\":\"pause\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":1040,\"event\":\"resume\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":1060,\"event\":\"lock\",\"source\":\"lock\"}\n");
    expected.append("{\"ts\":1060,\"event\":\"pause\",\"source\":\"lock\"}\n");
    expected.append("{\"ts\":1090,\"event\":\"unlock\",\"source\":\"unlock\"}\n");
    expected.append("{\"ts\":1090,\"event\":\"resume\",\"source\":\"unlock\"}\n");
    expected.append("{\"ts\":1200,\"event\":\"pause\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":1210,\"event\":\"lock\",\"source\":\"lock\"}\n");
    expected.append("{\"ts\":1220,\"event\":\"unlock\",\"source\":\"unlock\"}\n");
    expected.append("{\"ts\":1230,\"event\":\"resume\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":1300,\"event\":\"shutdown\",\"source\":\"system\"}\n");
    expected.append("{\"ts\":1310,\"event\":\"start\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":1320,\"event\":\"idle\",\"source\":\"hotkey\"}\n");
    testutil::check(lines == expected, "exact logged lines for the full sequence");
}

fn check_lock_during_interruption() {
    var t = model::new_tracker();
    var lines: u8[>..] = [];
    let _ = model::apply(lines, t, model::Kind.Start, model::Source.Cli, 0);
    let _ = model::apply(lines, t, model::Kind.Interruption, model::Source.Hotkey, 10);
    testutil::check(model::apply(lines, t, model::Kind.Lock, model::Source.Lock, 20), "lock logs");
    testutil::check(t.phase == model::Phase.Interrupted && !t.auto_paused,
                    "lock during interruption does not auto-pause or mark auto");
    testutil::check(model::apply(lines, t, model::Kind.Unlock, model::Source.Unlock, 30), "unlock logs");
    testutil::check(t.phase == model::Phase.Interrupted, "unlock during interruption keeps it");
    let expected: u8[>..] = [];
    expected.append("{\"ts\":0,\"event\":\"start\",\"source\":\"cli\"}\n");
    expected.append("{\"ts\":10,\"event\":\"interruption\",\"source\":\"hotkey\"}\n");
    expected.append("{\"ts\":20,\"event\":\"lock\",\"source\":\"lock\"}\n");
    expected.append("{\"ts\":30,\"event\":\"unlock\",\"source\":\"unlock\"}\n");
    testutil::check(lines == expected, "only lock/unlock logged");
}

fn check_persistence() {
    let path = temp_log();
    let _ = delete_file(path);
    let _ = delete_file(model::status_path(path));

    let line1 = "{\"ts\":1,\"event\":\"start\",\"source\":\"cli\"}\n";
    let line2 = "{\"ts\":2,\"event\":\"stop\",\"source\":\"cli\"}\n";
    testutil::check(model::append_log(path, line1), "append first line");
    testutil::check(model::append_log(path, line2), "append second line");
    let content = model::read_log(path);
    var expected: u8[>..] = [];
    expected.append(line1);
    expected.append(line2);
    testutil::check(content == expected, "read_log reads appended lines");

    var t = model::new_tracker();
    t.phase = model::Phase.Working;
    t.since = 77;
    model::write_status_file(path, t, true, 99);
    let st, ok = model::read_status_file(path);
    testutil::check(ok, "status file readable");
    testutil::check(st.running, "status running");
    testutil::check(st.state == model::Phase.Working, "status state");
    testutil::check_eq_i64(st.since, 77, "status since");
    testutil::check_eq_i64(st.updated, 99, "status updated");
    testutil::check(st.pid > 0, "status pid positive");

    let _ = delete_file(path);
    let _ = delete_file(model::status_path(path));
}

fn main() {
    check_kind_roundtrip();
    check_tomato_state();
    check_json_roundtrip();
    check_state_machine();
    check_lock_during_interruption();
    check_persistence();
    print("model_test: ok (", testutil::check_count, " checks)");
}
