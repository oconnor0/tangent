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
    phase:         Phase,
    since:         i64,
    auto_paused:   bool,
    distractions:  i64,
    interruptions: i64,
    pauses:        i64,
}

fn kind_name(k: Kind) -> const u8[:] {
    match k {
        Start => { return "start"; },
        Distraction => { return "distraction"; },
        Interruption => { return "interruption"; },
        Pause => { return "pause"; },
        Resume => { return "resume"; },
        Idle => { return "idle"; },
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
                      distractions: 0, interruptions: 0, pauses: 0 };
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
            return true;
        },
        Interruption => {
            if t.phase == Phase.Interrupted { return false; }
            format_event_line(out, Event { ts: ts, kind: Kind.Interruption, source: source });
            t.phase = Phase.Interrupted;
            t.since = ts;
            t.auto_paused = false;
            t.interruptions += 1;
            return true;
        },
        Pause => {
            if t.phase == Phase.Paused { return false; }
            format_event_line(out, Event { ts: ts, kind: Kind.Pause, source: source });
            t.phase = Phase.Paused;
            t.since = ts;
            t.auto_paused = logic_is_lock(source);
            t.pauses += 1;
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
            format_event_line(out, Event { ts: ts, kind: Kind.Idle, source: source });
            t.phase = Phase.Idle;
            t.since = ts;
            t.auto_paused = false;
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
            format_event_line(out, Event { ts: ts, kind: Kind.Shutdown, source: source });
            t.phase = Phase.Idle;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        Logoff => {
            format_event_line(out, Event { ts: ts, kind: Kind.Logoff, source: source });
            t.phase = Phase.Idle;
            t.since = ts;
            t.auto_paused = false;
            return true;
        },
        Stop => {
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
    pid:     i64,
    running: bool,
    state:   Phase,
    since:   i64,
    updated: i64,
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
        return StatusInfo { pid: 0, running: false, state: Phase.Idle, since: 0, updated: 0 }, false;
    }
    var text: u8[>..] = [];
    if !read_file(p, text) {
        return StatusInfo { pid: 0, running: false, state: Phase.Idle, since: 0, updated: 0 }, false;
    }
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    if root == null {
        return StatusInfo { pid: 0, running: false, state: Phase.Idle, since: 0, updated: 0 }, false;
    }
    let pid, pid_ok = json::as_i64(json::member(root, "pid"));
    let running, run_ok = json::as_bool(json::member(root, "running"));
    let state, state_ok = json::as_string(json::member(root, "state"));
    let since, since_ok = json::as_i64(json::member(root, "since"));
    let updated, upd_ok = json::as_i64(json::member(root, "updated"));
    return StatusInfo {
        pid:     if pid_ok { pid } else { 0 },
        running: run_ok && running,
        state:   if state_ok { parse_phase(state) } else { Phase.Idle },
        since:   if since_ok { since } else { 0 },
        updated: if upd_ok { updated } else { 0 },
    }, true;
}
