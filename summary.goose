// Per-day work/interruption/pause summary and standalone HTML report.

namespace summary;

import std;
import path;
import platform;
import model;

enum SpanKind {
    Work,
    Interruption,
    Pause,
    Idle,
}

struct Segment {
    day_start: i64,
    start:     i64,
    end:       i64,
    kind:      SpanKind,
    source:    model::Source,
}

struct Marker {
    day_start: i64,
    ts:        i64,
    source:    model::Source,
}

struct TomatoSpan {
    start:       i64,
    end:         i64,
    interrupted: bool,
    abandoned:   bool,
    source:      model::Source,
}

let MAX_DETAIL_SOURCES: i64 = 16;

struct DetailRow {
    start:              i64,
    end:                i64,
    kind:               SpanKind,
    distraction:        bool,
    tomato:             bool,
    tomato_interrupted: bool,
    tomato_abandoned:   bool,
    sources:            model::Source[MAX_DETAIL_SOURCES],
    source_count:       i64,
}

fn single_source(source: model::Source) -> model::Source[MAX_DETAIL_SOURCES] {
    var out: model::Source[MAX_DETAIL_SOURCES] = [model::Source.Unknown; MAX_DETAIL_SOURCES];
    out[0] = source;
    return out;
}

fn add_row_source(row: DetailRow, source: model::Source) -> DetailRow {
    var out = row;
    for i in out.source_count {
        if out.sources[i] == source { return out; }
    }
    if out.source_count < MAX_DETAIL_SOURCES {
        out.sources[out.source_count] = source;
        out.source_count += 1;
    }
    return out;
}

fn append_row_sources(out: u8[>..]&, row: DetailRow) {
    for i in row.source_count {
        if i > 0 { out.append(", "); }
        html_escape(out, model::source_name(row.sources[i]));
    }
}

struct DaySummary {
    day_start:            i64,
    work:                 i64,
    interruption:         i64,
    pause:                i64,
    idle:                 i64,
    distractions:         i64,
    work_stretches:       i64,
    work_window_start:    i64,
    work_window_end:      i64,
    longest_work:         i64,
    longest_interruption: i64,
    longest_pause:        i64,
    longest_idle:         i64,
    tomato_started:       i64,
    tomato_completed:     i64,
    tomato_uninterrupted: i64,
    tomato_interrupted:   i64,
    tomato_abandoned:     i64,
    interruption_events:  i64,
    pause_events:         i64,
    events:               i64,
}

fn span_kind_name(k: SpanKind) -> const u8[:] {
    match k {
        Work => { return "Work"; },
        Interruption => { return "Interruption"; },
        Pause => { return "Pause"; },
        Idle => { return "Idle"; },
    }
}

fn span_kind_class(k: SpanKind) -> const u8[:] {
    match k {
        Work => { return "work"; },
        Interruption => { return "interruption"; },
        Pause => { return "pause"; },
        Idle => { return "idle"; },
    }
}

fn ensure_day(days: DaySummary[>..]&, day_start: i64) -> i64 {
    for d, i in days {
        if d.day_start == day_start { return i; }
    }
    days.push(DaySummary {
        day_start:            day_start,
        work:                 0,
        interruption:         0,
        pause:                0,
        idle:                 0,
        distractions:         0,
        work_stretches:       0,
        work_window_start:    0,
        work_window_end:      0,
        longest_work:         0,
        longest_interruption: 0,
        longest_pause:        0,
        longest_idle:         0,
        tomato_started:       0,
        tomato_completed:     0,
        tomato_uninterrupted: 0,
        tomato_interrupted:   0,
        tomato_abandoned:     0,
        interruption_events:  0,
        pause_events:         0,
        events:               0,
    });
    return days.len - 1;
}

fn day_length(day_start: i64) -> i64 {
    let next_day = platform::local_day_start(day_start + 90000);
    if next_day <= day_start { return 86400; }
    return next_day - day_start;
}

fn push_span(segments: Segment[>..]&, days: DaySummary[>..]&, start: i64, end: i64,
              kind: SpanKind, source: model::Source) {
    if end <= start { return; }
    var cur = start;
    while cur < end {
        let day = platform::local_day_start(cur);
        let next_day = platform::local_day_start(day + 90000);
        var stop = end;
        if next_day > day && stop > next_day { stop = next_day; }
        if stop <= cur { stop = end; }
        segments.push(Segment {
            day_start: day,
            start:     cur,
            end:       stop,
            kind:      kind,
            source:    source,
        });
        ensure_day(days, day);
        cur = stop;
    }
}

let BRIEF_STATE_SECONDS: i64 = 5;

fn parse_events(text: const u8[:]) -> model::Event[>..] {
    var events: model::Event[>..] = [];
    for line in split(text, '\n') {
        let ev, ok = model::parse_event_line(line);
        if ok { events.push(ev); }
    }
    return events;
}

fn collapsible_state_event(kind: model::Kind) -> bool {
    return kind == model::Kind.Pause || kind == model::Kind.Interruption ||
           kind == model::Kind.Resume;
}

// Drop the entry event of a user state that is left again within
// BRIEF_STATE_SECONDS. The following event is then interpreted from the
// previous state: e.g. paused -> interruption (2s) -> resume collapses to
// paused continuing until the resume.
fn collapse_brief_states(events: model::Event[>..]) -> model::Event[>..] {
    var drop:         u8[>..]            = [];
    var entry_idx:    i64[>..]           = [];
    var entry_ts:     i64[>..]           = [];
    var entry_kind:   model::Kind[>..]   = [];
    var entry_source: model::Source[>..] = [];
    var phase = model::Phase.Idle;
    var since: i64 = 0;
    var i:     i64 = 0;
    while i < events.len {
        let ev = events[i];
        drop.push(0);
        var next_phase = phase;
        if ev.kind == model::Kind.Start {
            next_phase = model::Phase.Working;
        } else if ev.kind == model::Kind.Interruption {
            if phase != model::Phase.Interrupted { next_phase = model::Phase.Interrupted; }
        } else if ev.kind == model::Kind.Pause {
            if phase != model::Phase.Paused { next_phase = model::Phase.Paused; }
        } else if ev.kind == model::Kind.Resume {
            if phase == model::Phase.Paused || phase == model::Phase.Interrupted ||
               (phase == model::Phase.Idle && since > 0) {
                next_phase = model::Phase.Working;
            }
        } else if ev.kind == model::Kind.Idle || ev.kind == model::Kind.Shutdown ||
                   ev.kind == model::Kind.Logoff || ev.kind == model::Kind.Stop {
            next_phase = model::Phase.Idle;
        }
        if next_phase != phase {
            entry_idx.push(i);
            entry_ts.push(ev.ts);
            entry_kind.push(ev.kind);
            entry_source.push(ev.source);
            phase = next_phase;
            since = ev.ts;
        } else if ev.kind == model::Kind.Idle {
            since = ev.ts;
        }
        i += 1;
    }

    var e: i64 = 0;
    while e + 1 < entry_ts.len {
        let duration = entry_ts[e + 1] - entry_ts[e];
        let is_user = entry_source[e] == model::Source.Hotkey ||
                       entry_source[e] == model::Source.Tray;
        if is_user && collapsible_state_event(entry_kind[e]) &&
           duration >= 0 && duration < BRIEF_STATE_SECONDS {
            drop[entry_idx[e]] = 1;
        }
        e += 1;
    }

    var out: model::Event[>..] = [];
    var k:   i64               = 0;
    while k < events.len {
        if drop[k] == 0 { out.push(events[k]); }
        k += 1;
    }
    return out;
}

// Walk the event log and produce work/interruption/pause segments, instant
// distraction markers and the per-day day table. Returns the phase and the
// start time of the phase open at the end of the log.
fn analyze(text: const u8[:], now: i64, extend_open: bool,
            segments: Segment[>..]&, markers: Marker[>..]&,
            days: DaySummary[>..]&, tomatoes: TomatoSpan[>..]&) -> model::Phase, i64 {
    var phase = model::Phase.Idle;
    var since:   i64 = 0;
    var prev_ts: i64 = 0;
    var since_source = model::Source.Unknown;
    var tomato_active = false;
    var tomato_interrupted = false;
    var tomato_start_ts: i64 = 0;
    var tomato_start_source = model::Source.Unknown;

    fn close_at(ts: i64) {
        if phase == model::Phase.Working {
            push_span(segments, days, since, ts, SpanKind.Work, since_source);
        } else if phase == model::Phase.Interrupted {
            push_span(segments, days, since, ts, SpanKind.Interruption, since_source);
        } else if phase == model::Phase.Paused {
            push_span(segments, days, since, ts, SpanKind.Pause, since_source);
        } else if phase == model::Phase.Idle && since > 0 {
            push_span(segments, days, since, ts, SpanKind.Idle, since_source);
        }
    }

    let events = collapse_brief_states(parse_events(text));
    for ev in events {
        let day_index = ensure_day(days, platform::local_day_start(ev.ts));
        days[day_index].events += 1;
        match ev.kind {
            Start => {
                // A new start means a new daemon run or a resume from idle. If
                // the previous run left a span open (crash), close it at its
                // last known event rather than counting the downtime as work.
                if phase != model::Phase.Idle {
                    close_at(prev_ts);
                } else if since > 0 {
                    close_at(ev.ts);
                }
                phase = model::Phase.Working;
                since = ev.ts;
                since_source = ev.source;
            },
            Distraction => {
                markers.push(Marker {
                    day_start: platform::local_day_start(ev.ts),
                    ts:        ev.ts,
                    source:    ev.source,
                });
                if tomato_active { tomato_interrupted = true; }
            },
            Interruption => {
                if phase != model::Phase.Interrupted {
                    close_at(ev.ts);
                    phase = model::Phase.Interrupted;
                    since = ev.ts;
                    since_source = ev.source;
                    days[day_index].interruption_events += 1;
                    if tomato_active { tomato_interrupted = true; }
                }
            },
            Pause => {
                if phase != model::Phase.Paused {
                    close_at(ev.ts);
                    phase = model::Phase.Paused;
                    since = ev.ts;
                    since_source = ev.source;
                    days[day_index].pause_events += 1;
                    if tomato_active { tomato_interrupted = true; }
                }
            },
            Resume => {
                if phase == model::Phase.Paused || phase == model::Phase.Interrupted ||
                   (phase == model::Phase.Idle && since > 0) {
                    close_at(ev.ts);
                    phase = model::Phase.Working;
                    since = ev.ts;
                    since_source = ev.source;
                }
            },
            Idle => {
                close_at(ev.ts);
                if tomato_active {
                    tomatoes.push(TomatoSpan {
                        start:       tomato_start_ts,
                        end:         ev.ts,
                        interrupted: false,
                        abandoned:   true,
                        source:      tomato_start_source,
                    });
                    days[day_index].tomato_abandoned += 1;
                    tomato_active = false;
                    tomato_interrupted = false;
                }
                phase = model::Phase.Idle;
                since = ev.ts;
                since_source = ev.source;
            },
            TomatoStart => {
                tomato_active = true;
                tomato_interrupted = false;
                tomato_start_ts = ev.ts;
                tomato_start_source = ev.source;
                days[day_index].tomato_started += 1;
            },
            TomatoDone => {
                if tomato_active {
                    days[day_index].tomato_completed += 1;
                    if tomato_interrupted {
                        days[day_index].tomato_interrupted += 1;
                    } else {
                        days[day_index].tomato_uninterrupted += 1;
                    }
                    tomatoes.push(TomatoSpan {
                        start:       tomato_start_ts,
                        end:         ev.ts,
                        interrupted: tomato_interrupted,
                        abandoned:   false,
                        source:      tomato_start_source,
                    });
                    tomato_active = false;
                    tomato_interrupted = false;
                }
            },
            TomatoAbandon => {
                if tomato_active {
                    tomatoes.push(TomatoSpan {
                        start:       tomato_start_ts,
                        end:         ev.ts,
                        interrupted: false,
                        abandoned:   true,
                        source:      tomato_start_source,
                    });
                    days[day_index].tomato_abandoned += 1;
                    tomato_active = false;
                    tomato_interrupted = false;
                }
            },
            Shutdown => {
                close_at(ev.ts);
                if tomato_active {
                    tomatoes.push(TomatoSpan {
                        start:       tomato_start_ts,
                        end:         ev.ts,
                        interrupted: false,
                        abandoned:   true,
                        source:      tomato_start_source,
                    });
                    days[day_index].tomato_abandoned += 1;
                    tomato_active = false;
                    tomato_interrupted = false;
                }
                phase = model::Phase.Idle;
                since = ev.ts;
                since_source = ev.source;
            },
            Logoff => {
                close_at(ev.ts);
                if tomato_active {
                    tomatoes.push(TomatoSpan {
                        start:       tomato_start_ts,
                        end:         ev.ts,
                        interrupted: false,
                        abandoned:   true,
                        source:      tomato_start_source,
                    });
                    days[day_index].tomato_abandoned += 1;
                    tomato_active = false;
                    tomato_interrupted = false;
                }
                phase = model::Phase.Idle;
                since = ev.ts;
                since_source = ev.source;
            },
            Stop => {
                close_at(ev.ts);
                if tomato_active {
                    tomatoes.push(TomatoSpan {
                        start:       tomato_start_ts,
                        end:         ev.ts,
                        interrupted: false,
                        abandoned:   true,
                        source:      tomato_start_source,
                    });
                    days[day_index].tomato_abandoned += 1;
                    tomato_active = false;
                    tomato_interrupted = false;
                }
                phase = model::Phase.Idle;
                since = ev.ts;
                since_source = ev.source;
            },
            _ => {},
        }
        prev_ts = ev.ts;
    }
    if extend_open && now > since && (phase != model::Phase.Idle || since > 0) {
        close_at(now);
    }
    return phase, since;
}

// Add span durations and distraction counts into their days.
fn aggregate(days: DaySummary[>..]&, segments: Segment[>..]&, markers: Marker[>..]&) {
    for seg in segments {
        let i = ensure_day(days, seg.day_start);
        var dur = seg.end - seg.start;
        match seg.kind {
            Work => {
                days[i].work += dur;
                days[i].work_stretches += 1;
                if days[i].work_stretches == 1 || seg.start < days[i].work_window_start {
                    days[i].work_window_start = seg.start;
                }
                if seg.end > days[i].work_window_end { days[i].work_window_end = seg.end; }
                if dur > days[i].longest_work { days[i].longest_work = dur; }
            },
            Interruption => {
                days[i].interruption += dur;
                if dur > days[i].longest_interruption { days[i].longest_interruption = dur; }
            },
            Pause => {
                days[i].pause += dur;
                if dur > days[i].longest_pause { days[i].longest_pause = dur; }
            },
            Idle => {
                days[i].idle += dur;
                if dur > days[i].longest_idle { days[i].longest_idle = dur; }
            },
        }
    }
    for m in markers {
        let i = ensure_day(days, m.day_start);
        days[i].distractions += 1;
    }
    sort(days) { a, b => a.day_start > b.day_start };
}

// The longest gap without a work/pause/interruption span in [day_start, cutoff].
fn longest_idle_gap(day_start: i64, cutoff: i64, segments: Segment[>..]&) -> i64 {
    var cursor = day_start;
    var best: i64 = 0;
    for seg in segments {
        if seg.day_start != day_start { continue; }
        if seg.kind == SpanKind.Idle { continue; }
        var a = seg.start;
        var b = seg.end;
        if a < day_start { a = day_start; }
        if b > cutoff { b = cutoff; }
        if b <= a { continue; }
        if a > cursor {
            let gap = a - cursor;
            if gap > best { best = gap; }
        }
        if b > cursor { cursor = b; }
    }
    if cutoff > cursor {
        let gap = cutoff - cursor;
        if gap > best { best = gap; }
    }
    return best;
}

// Idle is recorded Idle time plus time with no entries at all. For a past day
// that is the whole day; for today it runs up to now.
fn fill_day_idle(days: DaySummary[>..]&, segments: Segment[>..]&, now: i64) {
    for i in days.len {
        let day_start = days[i].day_start;
        let day_end = day_start + day_length(day_start);
        var cutoff = now;
        if cutoff > day_end { cutoff = day_end; }
        if cutoff < day_start { cutoff = day_start; }
        let active = days[i].work + days[i].pause + days[i].interruption;
        var idle = (cutoff - day_start) - active;
        if idle < 0 { idle = 0; }
        days[i].idle = idle;
        days[i].longest_idle = longest_idle_gap(day_start, cutoff, segments);
    }
}

fn read_text(path_in: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    if !file_exists(path_in) { return out; }
    if !read_file(path_in, out) { out.clear(); }
    return out;
}

fn log_ends_idle(data_path: const u8[:]) -> bool {
    let text = read_text(data_path);
    var last = model::Kind.Unknown;
    for line in split(text, '\n') {
        let ev, ok = model::parse_event_line(line);
        if ok { last = ev.kind; }
    }
    return last == model::Kind.Idle;
}

// The HTML summary lives beside the event log as summary.html.
fn summary_path(data_path: const u8[:]) -> u8[>..] {
    let dir, name = path::split(data_path);
    let _ = name;
    var out: u8[>..] = [];
    path::join(out, dir, "summary.html");
    return out;
}

// Read and analyze the log into the caller's arrays. Returns the final
// phase and the start time of the open phase.
fn analyze_path(data_path: const u8[:], now: i64, extend_open: bool,
                 days: DaySummary[>..]&, segments: Segment[>..]&,
                 markers: Marker[>..]&, tomatoes: TomatoSpan[>..]&) -> model::Phase, i64 {
    let text = read_text(data_path);
    let phase, since = analyze(text, now, extend_open, segments, markers, days, tomatoes);
    aggregate(days, segments, markers);
    return phase, since;
}

fn find_day(days: DaySummary[>..]&, day_start: i64) -> DaySummary, bool {
    for d in days {
        if d.day_start == day_start { return d, true; }
    }
    return DaySummary {
        day_start:            day_start,
        work:                 0,
        interruption:         0,
        pause:                0,
        idle:                 0,
        distractions:         0,
        work_stretches:       0,
        work_window_start:    0,
        work_window_end:      0,
        longest_work:         0,
        longest_interruption: 0,
        longest_pause:        0,
        longest_idle:         0,
        tomato_started:       0,
        tomato_completed:     0,
        tomato_uninterrupted: 0,
        tomato_interrupted:   0,
        tomato_abandoned:     0,
        interruption_events:  0,
        pause_events:         0,
        events:               0,
    }, false;
}

fn today_summary(data_path: const u8[:], now: i64, extend_open: bool) -> DaySummary, bool {
    var days:     DaySummary[>..] = [];
    var segments: Segment[>..]    = [];
    var markers:  Marker[>..]     = [];
    var tomatoes: TomatoSpan[>..] = [];
    let phase, since = analyze_path(data_path, now, extend_open, days, segments, markers, tomatoes);
    let _ = phase;
    let _ = since;
    return find_day(days, platform::local_day_start(now));
}

// --- formatting helpers -------------------------------------------------

fn html_escape(out: u8[>..]&, s: const u8[:]) {
    for c in s {
        if c == '&' { out.append("&amp;"); }
        else if c == '<' { out.append("&lt;"); }
        else if c == '>' { out.append("&gt;"); }
        else if c == '"' { out.append("&quot;"); }
        else if c == '\'' { out.append("&#39;"); }
        else { out.push(c); }
    }
}

fn format_duration(out: u8[>..]&, secs: i64) {
    var s = secs;
    if s < 0 { s = 0; }
    let h = s / 3600;
    let m = s % 3600 / 60;
    let sec = s % 60;
    if h > 0 {
        format(out, h, "h ");
        format_int(out, m, 10, 2, '0');
        out.append("m ");
    } else if m > 0 {
        format(out, m, "m ");
    }
    format_int(out, sec, 10, 2, '0');
    out.append("s");
}

// Durations for the Daily Totals and Daily Stats tables: round to whole
// minutes and omit seconds.
fn format_duration_rounded(out: u8[>..]&, secs: i64) {
    var s = secs;
    if s < 0 { s = 0; }
    let total_minutes = (s + 30) / 60;
    let h = total_minutes / 60;
    let m = total_minutes % 60;
    if h > 0 {
        format(out, h, "h ");
        format_int(out, m, 10, 2, '0');
        out.append("m");
    } else {
        format(out, m, "m");
    }
}

fn month_of(ts: i64) -> u8[>..] {
    var date: u8[>..] = [];
    format_date(date, ts);
    var out: u8[>..] = [];
    if date.len >= 7 {
        out.append(date[..7]);
    } else {
        out.append(date);
    }
    return out;
}

fn format_hm(out: u8[>..]&, secs: i64) {
    var s = secs;
    if s < 0 { s = 0; }
    let h = s / 3600;
    let m = s % 3600 / 60;
    if h > 0 {
        format(out, h, "h ");
        format_int(out, m, 10, 2, '0');
        out.append("m");
    } else {
        format(out, m, "m");
    }
}

// One unit only (hours, minutes or seconds), rounded to nearest, for the
// narrow value columns in the daily chart.
fn format_short_duration(out: u8[>..]&, secs: i64) {
    var s = secs;
    if s < 0 { s = 0; }
    if s >= 3600 {
        format(out, (s + 1800) / 3600, "h");
    } else if s >= 60 {
        let minutes = (s + 30) / 60;
        if minutes >= 60 {
            out.append("1h");
        } else {
            format(out, minutes, "m");
        }
    } else {
        format(out, s, "s");
    }
}

fn format_date(out: u8[>..]&, ts: i64) {
    platform::it_platform_local_date(ts, out);
}

fn format_clock(out: u8[>..]&, ts: i64) {
    platform::it_platform_local_time(ts, out);
}

fn format_version(out: u8[>..]&, tag: const u8[:], version: const u8[:]) {
    if tag.len > 0 {
        out.append("<a href='https://github.com/oconnor0/tangent/releases/tag/");
        html_escape(out, tag);
        out.append("'>");
        html_escape(out, version);
        out.append("</a>");
    } else {
        html_escape(out, version);
    }
}

fn format_datetime(out: u8[>..]&, ts: i64) {
    format_date(out, ts);
    out.push(' ');
    format_clock(out, ts);
}

fn work_window_seconds(d: DaySummary) -> i64 {
    if d.work_window_end <= d.work_window_start { return 0; }
    return d.work_window_end - d.work_window_start;
}

fn format_work_window(out: u8[>..]&, d: DaySummary) {
    if d.work_window_end <= d.work_window_start {
        out.append("none");
        return;
    }
    format_clock(out, d.work_window_start);
    out.append(" - ");
    format_clock(out, d.work_window_end);
}

fn format_work_window_duration(out: u8[>..]&, d: DaySummary) {
    format_work_window(out, d);
    let secs = work_window_seconds(d);
    if secs > 0 {
        out.append(" (");
        format_duration(out, secs);
        out.append(")");
    }
}

fn write_css(out: u8[>..]&) {
    out.append(":root { color-scheme: light; }\n");
    out.append("* { box-sizing: border-box; }\n");
    out.append("body { font-family: system-ui, -apple-system, 'Segoe UI', Roboto, sans-serif; margin: 2rem auto; max-width: 1120px; padding: 0 1.25rem; color: #1b1f24; background: #f4f6f8; line-height: 1.45; }\n");
    out.append("h1 { margin: 0 0 .25rem; font-size: 1.8rem; }\n");
    out.append("h2 { margin: 0 0 .75rem; font-size: 1.25rem; }\n");
    out.append("h3 { margin: 0 0 .5rem; font-size: 1.05rem; }\n");
    out.append(".meta { color: #5b6570; margin: 0 0 1.5rem; font-size: .9rem; }\n");
    out.append("code { background: #e8ecf0; padding: .1rem .35rem; border-radius: 4px; }\n");
    out.append(".card { background: #fff; border: 1px solid #dfe4e9; border-radius: 10px; padding: 1.1rem 1.25rem; margin: 0 0 1.25rem; box-shadow: 0 1px 2px rgba(0,0,0,.04); }\n");
    out.append("table { width: 100%; border-collapse: collapse; font-size: .92rem; }\n");
    out.append("th, td { text-align: left; padding: .45rem .55rem; border-bottom: 1px solid #e7ebef; }\n");
    out.append("th { font-weight: 600; color: #4a5560; background: #f7f9fb; }\n");
    out.append("td.num, th.num { text-align: right; font-variant-numeric: tabular-nums; }\n");
    out.append("tr:last-child td { border-bottom: none; }\n");
    out.append("tfoot td { font-weight: 600; border-top: 2px solid #dfe4e9; }\n");
    out.append(".legend { display: flex; gap: 1.25rem; flex-wrap: wrap; margin: .25rem 0 .75rem; font-size: .9rem; color: #39424b; }\n");
    out.append(".swatch { display: inline-block; width: .8rem; height: .8rem; border-radius: 3px; margin-right: .35rem; vertical-align: -.05rem; }\n");
    out.append(".work { background: #2e7d32; } .interruption { background: #c2410c; } .pause { background: #1565c0; } .distraction { background: #8e24aa; } .idle { background: #e8ecf0; } .tomato { background: #c62828; }\n");
    out.append(".dot { display: inline-block; width: .65rem; height: .65rem; border-radius: 50%; margin-right: .35rem; }\n");
    out.append(".muted { color: #66727e; font-weight: 400; font-size: .88em; }\n");
    out.append("svg { display: block; width: 100%; height: auto; font-family: inherit; }\n");
    out.append("svg text { fill: #4a5560; font-size: 14px; }\n");
    out.append(".markers { margin-top: .6rem; font-size: .9rem; color: #39424b; }\n");
    out.append(".markers span { display: inline-block; margin-right: .75rem; }\n");
    out.append(".empty { color: #66727e; font-style: italic; }\n");
}

// --- HTML rendering -----------------------------------------------------

fn blank_day(day_start: i64) -> DaySummary {
    return DaySummary {
        day_start:            day_start,
        work:                 0,
        interruption:         0,
        pause:                0,
        idle:                 0,
        distractions:         0,
        work_stretches:       0,
        work_window_start:    0,
        work_window_end:      0,
        longest_work:         0,
        longest_interruption: 0,
        longest_pause:        0,
        longest_idle:         0,
        tomato_started:       0,
        tomato_completed:     0,
        tomato_uninterrupted: 0,
        tomato_interrupted:   0,
        tomato_abandoned:     0,
        interruption_events:  0,
        pause_events:         0,
        events:               0,
    };
}

fn add_day_into(into: DaySummary, d: DaySummary) -> DaySummary {
    var out = into;
    out.work += d.work;
    out.interruption += d.interruption;
    out.pause += d.pause;
    out.idle += d.idle;
    out.distractions += d.distractions;
    out.work_stretches += d.work_stretches;
    out.tomato_started += d.tomato_started;
    out.tomato_completed += d.tomato_completed;
    out.tomato_uninterrupted += d.tomato_uninterrupted;
    out.tomato_interrupted += d.tomato_interrupted;
    out.tomato_abandoned += d.tomato_abandoned;
    out.interruption_events += d.interruption_events;
    out.pause_events += d.pause_events;
    out.events += d.events;
    if d.longest_work > out.longest_work { out.longest_work = d.longest_work; }
    if d.longest_interruption > out.longest_interruption {
        out.longest_interruption = d.longest_interruption;
    }
    if d.longest_pause > out.longest_pause { out.longest_pause = d.longest_pause; }
    if d.longest_idle > out.longest_idle { out.longest_idle = d.longest_idle; }
    if d.work_window_start > 0 && (out.work_window_start == 0 || d.work_window_start < out.work_window_start) {
        out.work_window_start = d.work_window_start;
    }
    if d.work_window_end > out.work_window_end { out.work_window_end = d.work_window_end; }
    return out;
}

fn render_totals_row(out: u8[>..]&, label: const u8[:], d: DaySummary) {
    let total = d.work + d.interruption + d.pause;
    out.append("<tr><td>");
    html_escape(out, label);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.work);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.pause);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.interruption);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, total);
    out.append("</td><td class='num'>");
    let share = if total > 0 { d.work * 100 / total } else { 0 };
    format_int(out, share, 10, 0, ' ');
    out.append("%</td><td class='num'>");
    format_int(out, d.distractions, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.idle);
    out.append("</td></tr>");
}

fn render_table(out: u8[>..]&, days: DaySummary[>..]&, current_month: const u8[:]) {
    out.append("<table><thead><tr><th>Date</th><th class='num'>Work</th><th class='num'>Pauses</th><th class='num'>Interruptions</th><th class='num'>Tracked total</th><th class='num'>Work share</th><th class='num'>Distractions</th><th class='num'>Idle</th></tr></thead><tbody>");
    var total_work:  i64     = 0;
    var total_int:   i64     = 0;
    var total_pause: i64     = 0;
    var total_dist:  i64     = 0;
    var total_idle:  i64     = 0;
    var group_month: u8[>..] = [];
    var group = blank_day(0);
    var in_group = false;
    for d in days {
        let total = d.work + d.interruption + d.pause;
        total_work += d.work;
        total_int += d.interruption;
        total_pause += d.pause;
        total_dist += d.distractions;
        total_idle += d.idle;
        let month = month_of(d.day_start);
        if compare(month, current_month) < 0 {
            if !in_group || compare(month, group_month) != 0 {
                if in_group { render_totals_row(out, group_month, group); }
                group = blank_day(0);
                group_month.clear();
                group_month.append(month);
                in_group = true;
            }
            group = add_day_into(group, d);
            continue;
        }
        var label: u8[>..] = [];
        format_date(label, d.day_start);
        render_totals_row(out, label, d);
    }
    if in_group {
        render_totals_row(out, group_month, group);
    }
    let grand = total_work + total_int + total_pause;
    out.append("</tbody><tfoot><tr><td>Total</td><td class='num'>");
    format_duration_rounded(out, total_work);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, total_pause);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, total_int);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, grand);
    out.append("</td><td class='num'>");
    let share = if grand > 0 { total_work * 100 / grand } else { 0 };
    format_int(out, share, 10, 0, ' ');
    out.append("%</td><td class='num'>");
    format_int(out, total_dist, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_duration_rounded(out, total_idle);
    out.append("</td></tr></tfoot></table>");
}

fn render_stats_row(out: u8[>..]&, label: const u8[:], d: DaySummary) {
    out.append("<tr><td>");
    html_escape(out, label);
    out.append("</td><td class='num'>");
    format_int(out, d.work_stretches, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.longest_work);
    out.append("</td><td class='num'>");
    let avg = if d.work_stretches > 0 { d.work / d.work_stretches } else { 0 };
    format_duration_rounded(out, avg);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.longest_pause);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.longest_interruption);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, d.longest_idle);
    out.append("</td><td class='num'>");
    format_int(out, d.tomato_completed, 10, 0, ' ');
    out.append("</td></tr>");
}

fn render_stats_table(out: u8[>..]&, days: DaySummary[>..]&, current_month: const u8[:]) {
    out.append("<table><thead><tr><th>Date</th><th class='num'>Work stretches</th><th class='num'>Longest work stretch</th><th class='num'>Avg work stretch</th><th class='num'>Longest pause</th><th class='num'>Longest interruption</th><th class='num'>Longest idle</th><th class='num'>Tomatoes</th></tr></thead><tbody>");
    var total_stretches: i64     = 0;
    var total_work:      i64     = 0;
    var max_work:        i64     = 0;
    var max_int:         i64     = 0;
    var max_pause:       i64     = 0;
    var max_idle:        i64     = 0;
    var total_tomatoes:  i64     = 0;
    var group_month:     u8[>..] = [];
    var group = blank_day(0);
    var in_group = false;
    for d in days {
        total_stretches += d.work_stretches;
        total_work += d.work;
        if d.longest_work > max_work { max_work = d.longest_work; }
        if d.longest_interruption > max_int { max_int = d.longest_interruption; }
        if d.longest_pause > max_pause { max_pause = d.longest_pause; }
        if d.longest_idle > max_idle { max_idle = d.longest_idle; }
        total_tomatoes += d.tomato_completed;
        let month = month_of(d.day_start);
        if compare(month, current_month) < 0 {
            if !in_group || compare(month, group_month) != 0 {
                if in_group { render_stats_row(out, group_month, group); }
                group = blank_day(0);
                group_month.clear();
                group_month.append(month);
                in_group = true;
            }
            group = add_day_into(group, d);
            continue;
        }
        var label: u8[>..] = [];
        format_date(label, d.day_start);
        render_stats_row(out, label, d);
    }
    if in_group {
        render_stats_row(out, group_month, group);
    }
    out.append("</tbody><tfoot><tr><td>Overall</td><td class='num'>");
    format_int(out, total_stretches, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_duration_rounded(out, max_work);
    out.append("</td><td class='num'>");
    let overall_avg = if total_stretches > 0 { total_work / total_stretches } else { 0 };
    format_duration_rounded(out, overall_avg);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, max_pause);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, max_int);
    out.append("</td><td class='num'>");
    format_duration_rounded(out, max_idle);
    out.append("</td><td class='num'>");
    format_int(out, total_tomatoes, 10, 0, ' ');
    out.append("</td></tr></tfoot></table>");
}

fn render_tomatoes_row(out: u8[>..]&, label: const u8[:], d: DaySummary) {
    out.append("<tr><td>");
    html_escape(out, label);
    out.append("</td><td class='num'>");
    format_int(out, d.tomato_started, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, d.tomato_completed, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, d.tomato_uninterrupted, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, d.tomato_interrupted, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, d.tomato_abandoned, 10, 0, ' ');
    out.append("</td></tr>");
}

fn render_tomatoes_table(out: u8[>..]&, days: DaySummary[>..]&, current_month: const u8[:]) {
    out.append("<table><thead><tr><th>Date</th><th class='num'>Started</th><th class='num'>Completed</th><th class='num'>Uninterrupted</th><th class='num'>Interrupted</th><th class='num'>Abandoned</th></tr></thead><tbody>");
    var total_started:       i64     = 0;
    var total_completed:     i64     = 0;
    var total_uninterrupted: i64     = 0;
    var total_interrupted:   i64     = 0;
    var total_abandoned:     i64     = 0;
    var group_month:         u8[>..] = [];
    var group = blank_day(0);
    var in_group = false;
    for d in days {
        total_started += d.tomato_started;
        total_completed += d.tomato_completed;
        total_uninterrupted += d.tomato_uninterrupted;
        total_interrupted += d.tomato_interrupted;
        total_abandoned += d.tomato_abandoned;
        let month = month_of(d.day_start);
        if compare(month, current_month) < 0 {
            if !in_group || compare(month, group_month) != 0 {
                if in_group { render_tomatoes_row(out, group_month, group); }
                group = blank_day(0);
                group_month.clear();
                group_month.append(month);
                in_group = true;
            }
            group = add_day_into(group, d);
            continue;
        }
        var label: u8[>..] = [];
        format_date(label, d.day_start);
        render_tomatoes_row(out, label, d);
    }
    if in_group {
        render_tomatoes_row(out, group_month, group);
    }
    out.append("</tbody><tfoot><tr><td>Overall</td><td class='num'>");
    format_int(out, total_started, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, total_completed, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, total_uninterrupted, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, total_interrupted, 10, 0, ' ');
    out.append("</td><td class='num'>");
    format_int(out, total_abandoned, 10, 0, ' ');
    out.append("</td></tr></tfoot></table>");
}

fn render_daily_chart(out: u8[>..]&, days: DaySummary[>..]&, tomatoes: TomatoSpan[>..]&) {
    let chart_x = 85;
    let chart_w = 695;
    let col_work = 840;
    let col_pause = 886;
    let col_int = 922;
    let col_dist = 956;
    let col_idle = 990;
    let row_h = 34;
    let top = 26;
    var height = top + days.len * row_h + 4;
    if height < 46 { height = 46; }
    var max_total: i64 = 0;
    for d in days {
        let t = d.work + d.pause + d.interruption + d.idle;
        if t > max_total { max_total = t; }
    }
    out.append("<svg viewBox='0 0 1000 ");
    format_int(out, height, 10, 0, ' ');
    out.append("' role='img' aria-label='Daily work and interruption time'>");
    out.append("<defs><pattern id='tomatoHatchDaily' width='4' height='4' patternUnits='userSpaceOnUse' patternTransform='rotate(45)'><rect width='4' height='4' fill='#c62828'/><rect width='2' height='4' fill='#ffffff'/></pattern></defs>");
    out.append("<text x='");
    format(out, col_work);
    out.append("' y='12' text-anchor='end'>Work</text>");
    out.append("<text x='");
    format(out, col_pause);
    out.append("' y='12' text-anchor='end'>Pause</text>");
    out.append("<text x='");
    format(out, col_int);
    out.append("' y='12' text-anchor='end'>Int</text>");
    out.append("<text x='");
    format(out, col_dist);
    out.append("' y='12' text-anchor='end'>Dist</text>");
    out.append("<text x='");
    format(out, col_idle);
    out.append("' y='12' text-anchor='end'>Idle</text>");
    for d, i in days {
        let y = top + i * row_h;
        var work_px = if max_total > 0 { d.work * chart_w / max_total } else { 0 };
        var int_px = if max_total > 0 { d.interruption * chart_w / max_total } else { 0 };
        var pause_px = if max_total > 0 { d.pause * chart_w / max_total } else { 0 };
        var idle_px = if max_total > 0 { d.idle * chart_w / max_total } else { 0 };
        if d.work > 0 && work_px < 1 { work_px = 1; }
        if d.interruption > 0 && int_px < 1 { int_px = 1; }
        if d.pause > 0 && pause_px < 1 { pause_px = 1; }
        if d.idle > 0 && idle_px < 1 { idle_px = 1; }
        out.append("<text x='0' y='");
        format(out, y + 15);
        out.append("'>");
        format_date(out, d.day_start);
        out.append("</text>");
        out.append("<rect x='");
        format(out, chart_x);
        out.append("' y='");
        format(out, y);
        out.append("' width='");
        format(out, chart_w);
        out.append("' height='20' rx='3' fill='#e8ecf0'/>");
        var x = chart_x;
        if work_px > 0 {
            out.append("<rect x='");
            format(out, x);
            out.append("' y='");
            format(out, y);
            out.append("' width='");
            format(out, work_px);
            out.append("' height='20' fill='#2e7d32'><title>Work ");
            format_duration(out, d.work);
            out.append("</title></rect>");
            x += work_px;
        }
        if pause_px > 0 {
            out.append("<rect x='");
            format(out, x);
            out.append("' y='");
            format(out, y);
            out.append("' width='");
            format(out, pause_px);
            out.append("' height='20' fill='#1565c0'><title>Pauses ");
            format_duration(out, d.pause);
            out.append("</title></rect>");
            x += pause_px;
        }
        if int_px > 0 {
            out.append("<rect x='");
            format(out, x);
            out.append("' y='");
            format(out, y);
            out.append("' width='");
            format(out, int_px);
            out.append("' height='20' fill='#c2410c'><title>Interruptions ");
            format_duration(out, d.interruption);
            out.append("</title></rect>");
            x += int_px;
        }
        if idle_px > 0 {
            out.append("<rect x='");
            format(out, x);
            out.append("' y='");
            format(out, y);
            out.append("' width='");
            format(out, idle_px);
            out.append("' height='20' fill='#e8ecf0'><title>Idle ");
            format_duration(out, d.idle);
            out.append("</title></rect>");
            x += idle_px;
        }
        let d_start = d.day_start;
        let d_end = d_start + day_length(d_start);
        var tomato_secs:           i64 = 0;
        var tomato_abandoned_secs: i64 = 0;
        for tm in tomatoes {
            var a = tm.start;
            if a < d_start { a = d_start; }
            var b = tm.end;
            if b > d_end { b = d_end; }
            if b > a {
                if tm.abandoned {
                    tomato_abandoned_secs += b - a;
                } else {
                    tomato_secs += b - a;
                }
            }
        }
        var tomato_px = if max_total > 0 { tomato_secs * chart_w / max_total } else { 0 };
        if tomato_secs > 0 && tomato_px < 1 { tomato_px = 1; }
        if tomato_px > 0 {
            out.append("<rect x='");
            format(out, chart_x);
            out.append("' y='");
            format(out, y + 6);
            out.append("' width='");
            format(out, tomato_px);
            out.append("' height='8' fill='#c62828'><title>Tomatoes ");
            format_duration(out, tomato_secs);
            out.append("</title></rect>");
        }
        var abandoned_px = if max_total > 0 { tomato_abandoned_secs * chart_w / max_total } else { 0 };
        if tomato_abandoned_secs > 0 && abandoned_px < 1 { abandoned_px = 1; }
        if abandoned_px > 0 {
            out.append("<rect x='");
            format(out, chart_x + tomato_px);
            out.append("' y='");
            format(out, y + 6);
            out.append("' width='");
            format(out, abandoned_px);
            out.append("' height='8' fill='url(#tomatoHatchDaily)'><title>Tomatoes abandoned ");
            format_duration(out, tomato_abandoned_secs);
            out.append("</title></rect>");
        }
        out.append("<text x='");
        format(out, col_work);
        out.append("' y='");
        format(out, y + 15);
        out.append("' text-anchor='end'>");
        format_hm(out, d.work);
        out.append("</text>");
        out.append("<text x='");
        format(out, col_pause);
        out.append("' y='");
        format(out, y + 15);
        out.append("' text-anchor='end'>");
        format_short_duration(out, d.pause);
        out.append("</text>");
        out.append("<text x='");
        format(out, col_int);
        out.append("' y='");
        format(out, y + 15);
        out.append("' text-anchor='end'>");
        format_short_duration(out, d.interruption);
        out.append("</text>");
        out.append("<text x='");
        format(out, col_dist);
        out.append("' y='");
        format(out, y + 15);
        out.append("' text-anchor='end'>");
        format_int(out, d.distractions, 10, 0, ' ');
        out.append("</text>");
        out.append("<text x='");
        format(out, col_idle);
        out.append("' y='");
        format(out, y + 15);
        out.append("' text-anchor='end'>");
        format_short_duration(out, d.idle);
        out.append("</text>");
    }
    out.append("</svg>");
}

fn render_timeline(out: u8[>..]&, day: DaySummary, segments: Segment[>..]&,
                    markers: Marker[>..]&, tomatoes: TomatoSpan[>..]&) {
    let x0 = 80;
    let w = 840;
    let y = 8;
    let h = 22;
    out.append("<svg viewBox='0 0 1000 48' role='img' aria-label='24 hour timeline'>");
    out.append("<defs><pattern id='tomatoHatchTimeline' width='4' height='4' patternUnits='userSpaceOnUse' patternTransform='rotate(45)'><rect width='4' height='4' fill='#c62828'/><rect width='2' height='4' fill='#ffffff'/></pattern></defs>");
    out.append("<rect x='");
    format(out, x0);
    out.append("' y='");
    format(out, y);
    out.append("' width='");
    format(out, w);
    out.append("' height='");
    format(out, h);
    out.append("' rx='3' fill='#e8ecf0'/>");
    let len = day_length(day.day_start);
    for seg in segments {
        if seg.day_start != day.day_start { continue; }
        var off = seg.start - day.day_start;
        var dur = seg.end - seg.start;
        if off < 0 { off = 0; }
        if off > len { off = len; }
        if off + dur > len { dur = len - off; }
        if dur <= 0 { continue; }
        let px = off * w / len;
        var pw = dur * w / len;
        if pw < 1 { pw = 1; }
        var fill = "#e8ecf0";
        if seg.kind == SpanKind.Work { fill = "#2e7d32"; }
        else if seg.kind == SpanKind.Pause { fill = "#1565c0"; }
        else if seg.kind == SpanKind.Interruption { fill = "#c2410c"; }
        else if seg.kind == SpanKind.Idle { fill = "#e8ecf0"; }
        out.append("<rect x='");
        format(out, x0 + px);
        out.append("' y='");
        format(out, y);
        out.append("' width='");
        format(out, pw);
        out.append("' height='");
        format(out, h);
        out.append("' fill='");
        out.append(fill);
        out.append("'><title>");
        out.append(span_kind_name(seg.kind));
        out.append(" ");
        format_clock(out, seg.start);
        out.append(" - ");
        format_clock(out, seg.end);
        out.append("</title></rect>");
    }
    for tm in tomatoes {
        let d_start = day.day_start;
        let d_end = d_start + len;
        if tm.end <= d_start || tm.start >= d_end { continue; }
        var a = tm.start;
        if a < d_start { a = d_start; }
        var b = tm.end;
        if b > d_end { b = d_end; }
        if b <= a { continue; }
        let tx = x0 + (a - d_start) * w / len;
        var tw = (b - a) * w / len;
        if tw < 1 { tw = 1; }
        out.append("<rect x='");
        format(out, tx);
        out.append("' y='");
        format(out, y + 7);
        out.append("' width='");
        format(out, tw);
        out.append("' height='8' fill='");
        if tm.abandoned {
            out.append("url(#tomatoHatchTimeline)");
        } else {
            out.append("#c62828");
        }
        out.append("'><title>");
        if tm.abandoned { out.append("Tomato abandoned "); }
        else if tm.interrupted { out.append("Tomato interrupted "); }
        else { out.append("Tomato "); }
        format_clock(out, a);
        out.append(" - ");
        format_clock(out, b);
        out.append("</title></rect>");
    }
    for m in markers {
        if m.day_start != day.day_start { continue; }
        var off = m.ts - day.day_start;
        if off < 0 { off = 0; }
        if off > len { off = len; }
        var tx = x0 + off * w / len;
        if tx < x0 + 1 { tx = x0 + 1; }
        if tx > x0 + w - 1 { tx = x0 + w - 1; }
        out.append("<line x1='");
        format(out, tx);
        out.append("' y1='");
        format(out, y);
        out.append("' x2='");
        format(out, tx);
        out.append("' y2='");
        format(out, y + h);
        out.append("' stroke='#8e24aa' stroke-width='1'><title>Distraction ");
        format_clock(out, m.ts);
        out.append("</title></line>");
    }
    for tick in 5 {
        let hour = tick * 6;
        let tx = x0 + hour * w / 24;
        out.append("<line x1='");
        format(out, tx);
        out.append("' y1='");
        format(out, y + h);
        out.append("' x2='");
        format(out, tx);
        out.append("' y2='");
        format(out, y + h + 4);
        out.append("' stroke='#b7c0c8'/>");
        out.append("<text x='");
        format(out, tx);
        out.append("' y='42' text-anchor='");
        out.append(if tick == 0 { "start" } else if tick == 4 { "end" } else { "middle" });
        out.append("'>");
        format_int(out, hour, 10, 2, '0');
        out.append(":00</text>");
    }
    out.append("</svg>");
}

fn build_detail_rows(day: DaySummary, segments: Segment[>..]&,
                      markers: Marker[>..]&, tomatoes: TomatoSpan[>..]&) -> DetailRow[>..] {
    var rows: DetailRow[>..] = [];
    for seg in segments {
        if seg.day_start != day.day_start { continue; }
        if rows.len > 0 {
            let last = rows.len - 1;
            let prev = rows[last];
            if !prev.tomato && !prev.distraction && prev.kind == seg.kind &&
               seg.start <= prev.end {
                var merged = prev;
                if seg.end > merged.end { merged.end = seg.end; }
                merged = add_row_source(merged, seg.source);
                rows[last] = merged;
                continue;
            }
        }
        rows.push(DetailRow {
            start:              seg.start,
            end:                seg.end,
            kind:               seg.kind,
            distraction:        false,
            tomato:             false,
            tomato_interrupted: false,
            tomato_abandoned:   false,
            sources:            single_source(seg.source),
            source_count:       1,
        });
    }
    for tm in tomatoes {
        let d_start = day.day_start;
        let d_end = d_start + day_length(d_start);
        if tm.end <= d_start || tm.start >= d_end { continue; }
        var a = tm.start;
        if a < d_start { a = d_start; }
        var b = tm.end;
        if b > d_end { b = d_end; }
        if b <= a { continue; }
        rows.push(DetailRow {
            start:              a,
            end:                b,
            kind:               SpanKind.Work,
            distraction:        false,
            tomato:             true,
            tomato_interrupted: tm.interrupted,
            tomato_abandoned:   tm.abandoned,
            sources:            single_source(tm.source),
            source_count:       1,
        });
    }
    for m in markers {
        if m.day_start != day.day_start { continue; }
        rows.push(DetailRow {
            start:              m.ts,
            end:                m.ts,
            kind:               SpanKind.Work,
            distraction:        true,
            tomato:             false,
            tomato_interrupted: false,
            tomato_abandoned:   false,
            sources:            single_source(m.source),
            source_count:       1,
        });
    }
    sort(rows) { a, b =>
        if a.start != b.start { a.start < b.start }
        else { !a.tomato && b.tomato }
    };
    return rows;
}

fn render_day_detail(out: u8[>..]&, day: DaySummary, segments: Segment[>..]&, markers: Marker[>..]&,
                      tomatoes: TomatoSpan[>..]&) {
    out.append("<section class='card'><h3>");
    format_date(out, day.day_start);
    out.append(" <span class='muted'>Work window: ");
    format_work_window_duration(out, day);
    out.append(" · ");
    format_duration(out, day.work);
    out.append(" work · ");
    format_duration(out, day.pause);
    out.append(" pauses · ");
    format_duration(out, day.interruption);
    out.append(" interruptions · ");
    format_int(out, day.distractions, 10, 0, ' ');
    out.append(" distractions · ");
    format_duration(out, day.idle);
    out.append(" idle</span></h3>");
    render_timeline(out, day, segments, markers, tomatoes);

    out.append("<table><thead><tr><th>Start</th><th>End</th><th>Kind</th><th>Source</th><th class='num'>Duration</th></tr></thead><tbody>");
    let rows = build_detail_rows(day, segments, markers, tomatoes);
    if rows.len == 0 {
        out.append("<tr><td colspan='5' class='empty'>No tracked spans</td></tr>");
    } else {
        for row in rows {
            out.append("<tr><td>");
            format_clock(out, row.start);
            out.append("</td><td>");
            format_clock(out, row.end);
            if row.distraction {
                out.append("</td><td><span class='dot distraction'></span>Distraction</td><td>");
                append_row_sources(out, row);
                out.append("</td><td class='num'>instant</td></tr>");
            } else if row.tomato {
                out.append("</td><td><span class='dot tomato'></span>Tomato");
                if row.tomato_interrupted { out.append(" (interrupted)"); }
                else if row.tomato_abandoned { out.append(" (abandoned)"); }
                out.append("</td><td>");
                append_row_sources(out, row);
                out.append("</td><td class='num'>");
                format_duration(out, row.end - row.start);
                out.append("</td></tr>");
            } else {
                out.append("</td><td><span class='dot ");
                out.append(span_kind_class(row.kind));
                out.append("'></span>");
                out.append(span_kind_name(row.kind));
                out.append("</td><td>");
                append_row_sources(out, row);
                out.append("</td><td class='num'>");
                format_duration(out, row.end - row.start);
                out.append("</td></tr>");
            }
        }
    }
    out.append("</tbody></table>");
    out.append("</section>");
}

fn render_html(out: u8[>..]&, days: DaySummary[>..]&, segments: Segment[>..]&,
                markers: Marker[>..]&, tomatoes: TomatoSpan[>..]&, data_path: const u8[:], generated_at: i64,
                date_filter: const u8[:]) {
    out.append("<!DOCTYPE html>\n<html lang='en'>\n<head>\n<meta charset='utf-8'>\n<meta name='viewport' content='width=device-width, initial-scale=1'>\n<title>Tangent Summary</title>\n<style>\n");
    write_css(out);
    out.append("</style>\n</head>\n<body>\n<h1>Tangent Summary</h1>\n<p class='meta'>Data: <code>");
    html_escape(out, data_path);
    out.append("</code> · Generated: ");
    format_datetime(out, generated_at);
    if date_filter.len > 0 {
        out.append(" · Date filter: ");
        html_escape(out, date_filter);
    }
    out.append(" · Version: ");
    format_version(out, platform::version_tag(), platform::version());
    out.append(" · Days: ");
    format_int(out, days.len, 10, 0, ' ');
    out.append("</p>\n");

    if days.len == 0 {
        out.append("<section class='card'><p class='empty'>No events recorded.</p></section>\n");
        out.append("</body>\n</html>\n");
        return;
    }

    out.append("<section class='card'><h2>Daily Totals</h2>");
    var rollup_month = month_of(generated_at);
    if date_filter.len > 0 { rollup_month.clear(); }
    render_table(out, days, rollup_month);
    out.append("</section>\n");

    out.append("<section class='card'><h2>Daily Stats</h2>");
    render_stats_table(out, days, rollup_month);
    out.append("</section>\n");

    out.append("<section class='card'><h2>Tomatoes</h2>");
    render_tomatoes_table(out, days, rollup_month);
    out.append("</section>\n");

    out.append("<section class='card'><h2>Work vs Interruption Time</h2>");
    out.append("<div class='legend'><span><span class='swatch work'></span>Work</span><span><span class='swatch pause'></span>Pauses</span><span><span class='swatch interruption'></span>Interruptions</span><span><span class='swatch distraction'></span>Distractions</span><span><span class='swatch idle'></span>Idle</span></div>");
    render_daily_chart(out, days, tomatoes);
    out.append("</section>\n");

    out.append("<h2>Daily Detail</h2>\n");
    for d in days {
        render_day_detail(out, d, segments, markers, tomatoes);
        out.push('\n');
    }
    out.append("</body>\n</html>\n");
}

// Keep only the days matching the optional YYYY-MM-DD filter.
fn filter_days(days: DaySummary[>..]&, date_filter: const u8[:]) -> DaySummary[>..] {
    var kept: DaySummary[>..] = [];
    if date_filter.len == 0 {
        for d in days { kept.push(d); }
        return kept;
    }
    for d in days {
        var date: u8[>..] = [];
        format_date(date, d.day_start);
        if date == date_filter { kept.push(d); }
    }
    return kept;
}

fn generate_file(data_path: const u8[:], out_path: const u8[:], date_filter: const u8[:],
                  now: i64, extend_open: bool) -> bool {
    let text = read_text(data_path);
    var days:     DaySummary[>..] = [];
    var segments: Segment[>..]    = [];
    var markers:  Marker[>..]     = [];
    var tomatoes: TomatoSpan[>..] = [];
    let phase, since = analyze(text, now, extend_open, segments, markers, days, tomatoes);
    let _ = phase;
    let _ = since;
    aggregate(days, segments, markers);
    fill_day_idle(days, segments, now);
    let shown = filter_days(days, date_filter);
    var html: u8[>..] = [];
    render_html(html, shown, segments, markers, tomatoes, data_path, now, date_filter);
    platform::ensure_parent_dir(out_path);
    return write_file_atomic(out_path, html);
}

// Generate the live HTML report beside the data file. Returns its path.
fn generate_live_file(data_path: const u8[:], now: i64) -> u8[>..], bool {
    let html_path = summary_path(data_path);
    var extend = true;
    let st, ok = model::read_status_file(data_path);
    if ok && st.running && st.state == model::Phase.Idle {
        extend = log_ends_idle(data_path);
    }
    let ok2 = generate_file(data_path, html_path, "", now, extend);
    return html_path, ok2;
}
