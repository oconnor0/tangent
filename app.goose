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

let MAX_WAIT_MS: i64 = 3600000;

// How long the main loop may block before it must service a timer.
fn wait_timeout_ms(t: model::Tracker, flash_until: i64, now: i64) -> i64 {
    var timeout = MAX_WAIT_MS;
    if t.tomato_active && t.tomato_deadline > 0 {
        let remaining = t.tomato_deadline - now;
        if remaining < timeout { timeout = remaining; }
    }
    if flash_until > 0 {
        let remaining = flash_until - now;
        if remaining < timeout { timeout = remaining; }
    }
    if timeout < 1 { timeout = 1; }
    return timeout;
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

fn tray_state_for_tracker(t: model::Tracker) -> i32 {
    if t.phase == model::Phase.Working && t.tomato_active {
        return platform::TRAY_TOMATO;
    }
    return tray_state_for_phase(t.phase);
}

fn update_menu_status(t: model::Tracker) {
    if t.phase == model::Phase.Working && t.tomato_active {
        platform::it_platform_set_menu_status("tomato", t.tomato_started);
    } else {
        platform::it_platform_set_menu_status(model::phase_name(t.phase), t.since);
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
    platform::it_platform_set_tomato_active(t.tomato_active);
    if kind == model::Kind.Distraction {
        let _ = platform::set_tray_state(platform::TRAY_DISTRACTION);
        platform::it_platform_set_menu_status("distracted", ts);
    } else {
        let _ = platform::set_tray_state(tray_state_for_tracker(t));
        update_menu_status(t);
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
    if t.tomato_active {
        out.append("Tomato: active");
        if t.tomato_interrupted {
            out.append(" (interrupted)");
        }
        if t.tomato_deadline > now {
            out.append(", ");
            summary::format_duration(out, t.tomato_deadline - now);
            out.append(" remaining");
        }
        out.push('\n');
    }
    let today, has_today = summary::today_summary(data_path, now, extend_today);
    let _ = has_today;
    out.append("Today (");
    summary::format_date(out, platform::local_day_start(now));
    out.append("):\n");
    out.append("  Work: ");
    summary::format_duration(out, today.work);
    out.push('\n');
    out.append("  Work window: ");
    summary::format_work_window_duration(out, today);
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
    out.append("  Tomatoes: ");
    format_int(out, today.tomato_started);
    out.append(" started, ");
    format_int(out, today.tomato_completed);
    out.append(" completed (");
    format_int(out, today.tomato_uninterrupted);
    out.append(" uninterrupted, ");
    format_int(out, today.tomato_interrupted);
    out.append(" interrupted), ");
    format_int(out, today.tomato_abandoned);
    out.append(" abandoned\n");
    out.append("Session: ");
    format_int(out, t.pauses);
    out.append(" pauses, ");
    format_int(out, t.interruptions);
    out.append(" interruptions, ");
    format_int(out, t.distractions);
    out.append(" distractions\n");
    out.append("Hotkeys: Super+Shift+Q distraction | Super+Shift+W interruption | Super+Shift+E pause | Super+Shift+R resume | Super+Shift+D idle | Super+Shift+T tomato\n");
    out.append("Data: ");
    out.append(data_path);
    return out;
}
