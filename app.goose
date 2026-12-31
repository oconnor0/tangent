// Application glue: event emission, status text and daemon helpers.

namespace app;

import std;
import os;
import model;
import summary;
import platform;

fn current_ts() -> i64 {
    return time_ns() / 1000000000;
}

fn update_tooltip(t: model::Tracker) {
    var text: u8[>..] = [];
    text.append("Tangent - ");
    text.append(model::phase_name(t.phase));
    platform::it_platform_set_tooltip(text);
}

fn tray_state_for_phase(p: model::Phase) -> i32 {
    match p {
        Idle => { return platform::TRAY_IDLE; },
        Working => { return platform::TRAY_WORKING; },
        Interrupted => { return platform::TRAY_INTERRUPTED; },
        Paused => { return platform::TRAY_PAUSED; },
    }
}

// Apply one event, append its log line(s), update the status file, tray
// icon and tray tooltip. Returns false when the transition was redundant.
fn emit(t: model::Tracker&, data_path: const u8[:], kind: model::Kind,
         source: model::Source, ts: i64) -> bool {
    var lines: u8[>..] = [];
    let changed = model::apply(lines, t, kind, source, ts);
    if !changed { return false; }
    let wrote = model::append_log(data_path, lines);
    model::write_status_file(data_path, t, true, ts);
    if kind == model::Kind.Distraction {
        let _ = platform::set_tray_state(platform::TRAY_DISTRACTION);
        platform::it_platform_set_menu_status("distracted", ts);
    } else {
        let _ = platform::set_tray_state(tray_state_for_phase(t.phase));
        platform::it_platform_set_menu_status(model::phase_name(t.phase), t.since);
    }
    update_tooltip(t);
    return wrote;
}

fn status_text(t: model::Tracker, data_path: const u8[:], now: i64,
               extend_today: bool) -> u8[>..] {
    var out: u8[>..] = [];
    out.append("Tangent\n");
    out.append("Version: ");
    out.append(platform::version());
    out.push('\n');
    out.append("State: ");
    out.append(model::phase_name(t.phase));
    if t.phase != model::Phase.Idle {
        out.append(" since ");
        platform::it_platform_local_time(t.since, out);
        out.append(" (");
        summary::format_duration(out, now - t.since);
        out.append(")");
    }
    out.push('\n');
    if t.auto_paused {
        out.append("Auto-paused by screen lock\n");
    }
    let today, has_today = summary::today_summary(data_path, now, extend_today);
    let _ = has_today;
    out.append("Today (");
    summary::format_date(out, platform::local_day_start(now));
    out.append("):\n");
    out.append("  Work: ");
    summary::format_duration(out, today.work);
    out.push('\n');
    out.append("  Pauses: ");
    summary::format_duration(out, today.pause);
    out.push('\n');
    out.append("  Interruptions: ");
    summary::format_duration(out, today.interruption);
    out.push('\n');
    out.append("  Distractions: ");
    format_int(out, today.distractions);
    out.push('\n');
    out.append("  Idle: ");
    summary::format_duration(out, today.idle);
    out.push('\n');
    out.append("Session: ");
    format_int(out, t.pauses);
    out.append(" pauses, ");
    format_int(out, t.interruptions);
    out.append(" interruptions, ");
    format_int(out, t.distractions);
    out.append(" distractions\n");
    out.append("Hotkeys: Super+Shift+Q distraction | Super+Shift+W interruption | Super+Shift+E pause | Super+Shift+R resume | Super+Shift+D idle\n");
    out.append("Data: ");
    out.append(data_path);
    return out;
}
