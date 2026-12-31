// Event log model and the pure state machine.
//
// The log is JSON Lines, one object per event:
//   {"ts":<unix seconds>,"event":"<name>","source":"<name>"}
//
// Timed states are pause and interruption; both start a span ended by resume.
// Distractions are instantaneous markers.

namespace model;

import std;
import json;
import os;
import platform;

enum Kind {
    Start,
    Distraction,
    Interruption,
    Pause,
    Resume,
    Idle,
    TomatoStart,
    TomatoDone,
    TomatoAbandon,
    Lock,
    Unlock,
    Shutdown,
    Logoff,
    Stop,
    Unknown,
}

enum Source {
    Hotkey,
    Tray,
    Lock,
    Unlock,
    System,
    Timer,
    Cli,
    Signal,
    Recovery,
    Unknown,
}

enum Phase {
    Idle,
    Working,
    Interrupted,
    Paused,
}

struct Event {
    ts:     i64,
    kind:   Kind,
    source: Source,
}

struct Tracker {
    phase:              Phase,
    since:              i64,
    auto_paused:        bool,
    distractions:       i64,
    interruptions:      i64,
    pauses:             i64,
    tomato_active:      bool,
    tomato_started:     i64,
    tomato_deadline:    i64,
    tomato_interrupted: bool,
}

let TOMATO_SECONDS: i64 = 1500;

fn kind_name(k: Kind) -> const u8[:] {
    match k {
        Start => { return "start"; },
        Distraction => { return "distraction"; },
        Interruption => { return "interruption"; },
        Pause => { return "pause"; },
        Resume => { return "resume"; },
        Idle => { return "idle"; },
        TomatoStart => { return "tomato_start"; },
        TomatoDone => { return "tomato_done"; },
        TomatoAbandon => { return "tomato_abandon"; },
        Lock => { return "lock"; },
        Unlock => { return "unlock"; },
        Shutdown => { return "shutdown"; },
        Logoff => { return "logoff"; },
        Stop => { return "stop"; },
        Unknown => { return "unknown"; },
    }
}

fn parse_kind(s: const u8[:]) -> Kind {
    if s == "start" { return Kind.Start; }
    if s == "distraction" { return Kind.Distraction; }
    if s == "interruption" { return Kind.Interruption; }
    if s == "pause" { return Kind.Pause; }
    if s == "resume" { return Kind.Resume; }
    if s == "idle" { return Kind.Idle; }
    if s == "tomato_start" { return Kind.TomatoStart; }
    if s == "tomato_done" { return Kind.TomatoDone; }
    if s == "tomato_abandon" { return Kind.TomatoAbandon; }
    if s == "lock" { return Kind.Lock; }
    if s == "unlock" { return Kind.Unlock; }
    if s == "shutdown" { return Kind.Shutdown; }
    if s == "logoff" { return Kind.Logoff; }
    if s == "stop" { return Kind.Stop; }
    return Kind.Unknown;
}

fn source_name(s: Source) -> const u8[:] {
    match s {
        Hotkey => { return "hotkey"; },
        Tray => { return "tray"; },
        Lock => { return "lock"; },
        Unlock => { return "unlock"; },
        System => { return "system"; },
        Timer => { return "timer"; },
        Cli => { return "cli"; },
        Signal => { return "signal"; },
        Recovery => { return "recovery"; },
        Unknown => { return "unknown"; },
    }
}

fn parse_source(s: const u8[:]) -> Source {
    if s == "hotkey" { return Source.Hotkey; }
    if s == "tray" { return Source.Tray; }
    if s == "lock" { return Source.Lock; }
    if s == "unlock" { return Source.Unlock; }
    if s == "system" { return Source.System; }
    if s == "timer" { return Source.Timer; }
    if s == "cli" { return Source.Cli; }
    if s == "signal" { return Source.Signal; }
    if s == "recovery" { return Source.Recovery; }
    return Source.Unknown;
}

fn phase_name(p: Phase) -> const u8[:] {
    match p {
        Idle => { return "idle"; },
        Working => { return "working"; },
        Interrupted => { return "interrupted"; },
        Paused => { return "paused"; },
    }
}

fn format_event_line(out: u8[>..]&, e: Event) {
    var w = json::Writer { out: out, .. };
    w.write_object() {
        w.write_key("ts");
        w.write_int(e.ts);
        w.write_key("event");
        w.write_string(kind_name(e.kind));
        w.write_key("source");
        w.write_string(source_name(e.source));
    };
    out.push('\n');
}

// Parse one JSON Lines entry. The line is copied so the standard library's
// mutable-slice JSON parser can read it.
fn parse_event_line(line: const u8[:]) -> Event, bool {
    if trim(line).len == 0 { return Event { ts: 0, kind: Kind.Unknown, source: Source.Unknown }, false; }
    var text: u8[>..] = [];
    text.append(line);
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    if root == null { return Event { ts: 0, kind: Kind.Unknown, source: Source.Unknown }, false; }
    let ts_node = json::member(root, "ts");
    let kind_node = json::member(root, "event");
    let src_node = json::member(root, "source");
    let ts, ts_ok = json::as_i64(ts_node);
    let kind_s, kind_ok = json::as_string(kind_node);
    let src_s, src_ok = json::as_string(src_node);
    if !ts_ok || !kind_ok { return Event { ts: 0, kind: Kind.Unknown, source: Source.Unknown }, false; }
    var src = Source.Unknown;
    if src_ok { src = parse_source(src_s); }
    return Event { ts: ts, kind: parse_kind(kind_s), source: src }, true;
}

fn new_tracker() -> Tracker {
    return Tracker { phase: Phase.Idle, since: 0, auto_paused: false,
                      distractions:  0, interruptions: 0, pauses: 0,
                      tomato_active: false, tomato_started: 0,
                      tomato_deadline: 0, tomato_interrupted: false };
}

fn clear_tomato(t: Tracker&) {
    t.tomato_active = false;
    t.tomato_started = 0;
    t.tomato_deadline = 0;
    t.tomato_interrupted = false;
}

fn abandon_tomato_log(out: u8[>..]&, t: Tracker&, source: Source, ts: i64) {
    if !t.tomato_active { return; }
    format_event_line(out, Event { ts: ts, kind: Kind.TomatoAbandon, source: source });
    clear_tomato(t);
}

// Apply one event to the tracker and append the canonical log line(s) to out.
// Redundant transitions (resume while already working, interruption while
// already interrupted, ...) are ignored and append nothing.
fn apply(out: u8[>..]&, t: Tracker&, kind: Kind, source: Source, ts: i64) -> bool {
    match kind {
        Start => {
            format_event_line(out, Event { ts: ts, kind: Kind.Start, source: source });
            t.phase = Phase.Working;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        Distraction => {
            format_event_line(out, Event { ts: ts, kind: Kind.Distraction, source: source });
            t.distractions += 1;
            if t.tomato_active { t.tomato_interrupted = true; }
            return true;
        },
        Interruption => {
            if t.phase == Phase.Interrupted { return false; }
            format_event_line(out, Event { ts: ts, kind: Kind.Interruption, source: source });
            t.phase = Phase.Interrupted;
            t.since = ts;
            t.auto_paused = false;
            t.interruptions += 1;
            if t.tomato_active { t.tomato_interrupted = true; }
            return true;
        },
        Pause => {
            if t.phase == Phase.Paused { return false; }
            format_event_line(out, Event { ts: ts, kind: Kind.Pause, source: source });
            t.phase = Phase.Paused;
            t.since = ts;
            t.auto_paused = logic_is_lock(source);
            t.pauses += 1;
            if t.tomato_active { t.tomato_interrupted = true; }
            return true;
        },
        Resume => {
            if t.phase == Phase.Idle {
                format_event_line(out, Event { ts: ts, kind: Kind.Start, source: source });
                t.phase = Phase.Working;
                t.since = ts;
                t.auto_paused = false;
                return true;
            }
            if t.phase != Phase.Paused && t.phase != Phase.Interrupted { return false; }
            format_event_line(out, Event { ts: ts, kind: Kind.Resume, source: source });
            t.phase = Phase.Working;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        Idle => {
            if t.phase == Phase.Idle { return false; }
            abandon_tomato_log(out, t, source, ts);
            format_event_line(out, Event { ts: ts, kind: Kind.Idle, source: source });
            t.phase = Phase.Idle;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        TomatoStart => {
            if t.tomato_active {
                if t.phase == Phase.Working { return false; }
                if t.phase == Phase.Paused || t.phase == Phase.Interrupted {
                    format_event_line(out, Event { ts: ts, kind: Kind.Resume, source: source });
                    t.phase = Phase.Working;
                    t.since = ts;
                    t.auto_paused = false;
                }
                return true;
            }
            if t.phase == Phase.Idle {
                format_event_line(out, Event { ts: ts, kind: Kind.Start, source: source });
                t.phase = Phase.Working;
                t.since = ts;
                t.auto_paused = false;
            } else if t.phase == Phase.Paused || t.phase == Phase.Interrupted {
                format_event_line(out, Event { ts: ts, kind: Kind.Resume, source: source });
                t.phase = Phase.Working;
                t.since = ts;
                t.auto_paused = false;
            }
            format_event_line(out, Event { ts: ts, kind: Kind.TomatoStart, source: source });
            t.tomato_active = true;
            t.tomato_started = ts;
            t.tomato_deadline = ts + TOMATO_SECONDS;
            t.tomato_interrupted = false;
            return true;
        },
        TomatoDone => {
            if !t.tomato_active { return false; }
            format_event_line(out, Event { ts: ts, kind: Kind.TomatoDone, source: source });
            clear_tomato(t);
            return true;
        },
        TomatoAbandon => {
            if !t.tomato_active { return false; }
            format_event_line(out, Event { ts: ts, kind: Kind.TomatoAbandon, source: source });
            clear_tomato(t);
            return true;
        },
        Lock => {
            format_event_line(out, Event { ts: ts, kind: Kind.Lock, source: source });
            if t.phase == Phase.Working {
                format_event_line(out, Event { ts: ts, kind: Kind.Pause, source: Source.Lock });
                t.phase = Phase.Paused;
                t.since = ts;
                t.auto_paused = true;
                t.pauses += 1;
                if t.tomato_active { t.tomato_interrupted = true; }
            } else if t.phase == Phase.Paused && t.auto_paused {
                // already auto-paused by an earlier lock signal
            } else {
                t.auto_paused = false;
            }
            return true;
        },
        Unlock => {
            format_event_line(out, Event { ts: ts, kind: Kind.Unlock, source: source });
            if t.phase == Phase.Paused && t.auto_paused {
                format_event_line(out, Event { ts: ts, kind: Kind.Resume, source: Source.Unlock });
                t.phase = Phase.Working;
                t.since = ts;
                t.auto_paused = false;
            }
            return true;
        },
        Shutdown => {
            abandon_tomato_log(out, t, source, ts);
            format_event_line(out, Event { ts: ts, kind: Kind.Shutdown, source: source });
            t.phase = Phase.Idle;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        Logoff => {
            abandon_tomato_log(out, t, source, ts);
            format_event_line(out, Event { ts: ts, kind: Kind.Logoff, source: source });
            t.phase = Phase.Idle;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        Stop => {
            abandon_tomato_log(out, t, source, ts);
            format_event_line(out, Event { ts: ts, kind: Kind.Stop, source: source });
            t.phase = Phase.Idle;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        Unknown => { return false; },
    }
}

fn logic_is_lock(s: Source) -> bool {
    return s == Source.Lock;
}

// Append the log content, creating parent directories first.
fn append_log(path: const u8[:], text: const u8[:]) -> bool {
    platform::ensure_parent_dir(path);
    return append_file(path, text);
}

fn read_log(path: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    if !file_exists(path) { return out; }
    if !read_file(path, out) { out.clear(); }
    return out;
}

fn status_path(path: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    out.append(path);
    out.append(".status");
    return out;
}

fn write_status_file(data_path: const u8[:], t: Tracker, running: bool, now: i64) {
    var out: u8[>..] = [];
    var w = json::Writer { out: out, .. };
    w.write_object() {
        w.write_key("pid");
        w.write_int(platform::it_platform_process_id());
        w.write_key("running");
        w.write_bool(running);
        w.write_key("state");
        w.write_string(phase_name(t.phase));
        w.write_key("since");
        w.write_int(t.since);
        w.write_key("auto_paused");
        w.write_bool(t.auto_paused);
        w.write_key("tomato_active");
        w.write_bool(t.tomato_active);
        w.write_key("tomato_started");
        w.write_int(t.tomato_started);
        w.write_key("tomato_deadline");
        w.write_int(t.tomato_deadline);
        w.write_key("tomato_interrupted");
        w.write_bool(t.tomato_interrupted);
        w.write_key("distractions");
        w.write_int(t.distractions);
        w.write_key("interruptions");
        w.write_int(t.interruptions);
        w.write_key("pauses");
        w.write_int(t.pauses);
        w.write_key("updated");
        w.write_int(now);
    };
    out.push('\n');
    let p = status_path(data_path);
    platform::ensure_parent_dir(p);
    write_file_atomic(p, out);
}

struct StatusInfo {
    pid:                i64,
    running:            bool,
    state:              Phase,
    since:              i64,
    updated:            i64,
    tomato_active:      bool,
    tomato_started:     i64,
    tomato_deadline:    i64,
    tomato_interrupted: bool,
}

fn parse_phase(s: const u8[:]) -> Phase {
    if s == "working" { return Phase.Working; }
    if s == "interrupted" { return Phase.Interrupted; }
    if s == "paused" { return Phase.Paused; }
    return Phase.Idle;
}

fn read_status_file(data_path: const u8[:]) -> StatusInfo, bool {
    let p = status_path(data_path);
    if !file_exists(p) {
        return StatusInfo { pid: 0, running: false, state: Phase.Idle, since: 0, updated: 0,
                             tomato_active: false, tomato_started: 0, tomato_deadline: 0,
                             tomato_interrupted: false }, false;
    }
    var text: u8[>..] = [];
    if !read_file(p, text) {
        return StatusInfo { pid: 0, running: false, state: Phase.Idle, since: 0, updated: 0,
                             tomato_active: false, tomato_started: 0, tomato_deadline: 0,
                             tomato_interrupted: false }, false;
    }
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    if root == null {
        return StatusInfo { pid: 0, running: false, state: Phase.Idle, since: 0, updated: 0,
                             tomato_active: false, tomato_started: 0, tomato_deadline: 0,
                             tomato_interrupted: false }, false;
    }
    let pid, pid_ok = json::as_i64(json::member(root, "pid"));
    let running, run_ok = json::as_bool(json::member(root, "running"));
    let state, state_ok = json::as_string(json::member(root, "state"));
    let since, since_ok = json::as_i64(json::member(root, "since"));
    let updated, upd_ok = json::as_i64(json::member(root, "updated"));
    let tomato_active, tomato_active_ok = json::as_bool(json::member(root, "tomato_active"));
    let tomato_started, tomato_started_ok = json::as_i64(json::member(root, "tomato_started"));
    let tomato_deadline, tomato_deadline_ok = json::as_i64(json::member(root, "tomato_deadline"));
    let tomato_interrupted, tomato_interrupted_ok = json::as_bool(json::member(root, "tomato_interrupted"));
    return StatusInfo {
        pid:                if pid_ok { pid } else { 0 },
        running:            run_ok && running,
        state:              if state_ok { parse_phase(state) } else { Phase.Idle },
        since:              if since_ok { since } else { 0 },
        updated:            if upd_ok { updated } else { 0 },
        tomato_active:      tomato_active_ok && tomato_active,
        tomato_started:     if tomato_started_ok { tomato_started } else { 0 },
        tomato_deadline:    if tomato_deadline_ok { tomato_deadline } else { 0 },
        tomato_interrupted: tomato_interrupted_ok && tomato_interrupted,
    }, true;
}
