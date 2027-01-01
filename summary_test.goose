// Summary aggregation and HTML generation tests. Run with:
//   TZ=UTC TANGENT_HEADLESS=1 goose run summary_test.goose

import std;
import os;
import model;
import summary;
import platform;
import testutil;

fn with_suffix(base: const u8[:], suffix: const u8[:]) -> u8[>..] {
    var p: u8[>..] = [];
    p.append(base);
    p.append(suffix);
    return p;
}

fn read_all(path: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    let ok = read_file(path, out);
    testutil::check(ok, "read generated file");
    return out;
}

fn has_text(haystack: const u8[:], needle: const u8[:], what: const u8[:]) {
    let at = find(haystack, needle);
    if at < 0 {
        print("FAIL: missing text in HTML: ", what);
        abort("summary test failed");
    }
    testutil::check_count += 1;
}

fn add(text: u8[>..]&, t: model::Tracker&, kind: model::Kind, source: model::Source, ts: i64) {
    let ok = model::apply(text, t, kind, source, ts);
    testutil::check(ok, "apply event in summary test log");
}

fn check_rounded_duration() {
    var s: u8[>..] = [];
    summary::format_duration_rounded(s, 0);
    testutil::check(s == "0m", "zero rounds to 0m");
    s.clear();
    summary::format_duration_rounded(s, 29);
    testutil::check(s == "0m", "29s rounds down to 0m");
    s.clear();
    summary::format_duration_rounded(s, 30);
    testutil::check(s == "1m", "30s rounds up to 1m");
    s.clear();
    summary::format_duration_rounded(s, 90);
    testutil::check(s == "2m", "90s rounds to 2m");
    s.clear();
    summary::format_duration_rounded(s, 3599);
    testutil::check(s == "1h 00m", "3599s rounds to 1h 00m");
    s.clear();
    summary::format_duration_rounded(s, 4200);
    testutil::check(s == "1h 10m", "4200s is 1h 10m");
    s.clear();
    summary::format_duration_rounded(s, 1050);
    testutil::check(s == "18m", "17m30s rounds to 18m");
}

fn check_short_duration() {
    var s: u8[>..] = [];
    summary::format_short_duration(s, 12 * 3600 + 6 * 60);
    testutil::check(s == "12h", "12h 06m rounds to 12h");
    s.clear();
    summary::format_short_duration(s, 12 * 3600 + 36 * 60);
    testutil::check(s == "13h", "12h 36m rounds to 13h");
    s.clear();
    summary::format_short_duration(s, 59 * 60 + 40);
    testutil::check(s == "1h", "59m 40s rounds to 1h");
    s.clear();
    summary::format_short_duration(s, 45 * 60);
    testutil::check(s == "45m", "45m stays 45m");
    s.clear();
    summary::format_short_duration(s, 45);
    testutil::check(s == "45s", "45s stays 45s");
    s.clear();
    summary::format_short_duration(s, 0);
    testutil::check(s == "0s", "zero is 0s");
}

fn check_long_chart_columns() {
    let day0: i64 = 1767225600;
    let t0:   i64 = day0 + 100;
    let base = testutil::temp_path("summary-chart-cols");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, t0);
    add(text, t, model::Kind.Pause, model::Source.Hotkey, t0 + 60);
    add(text, t, model::Kind.Resume, model::Source.Hotkey, t0 + 60 + 2 * 3600 + 6 * 60);
    add(text, t, model::Kind.Interruption, model::Source.Hotkey, t0 + 60 + 2 * 3600 + 6 * 60);
    add(text, t, model::Kind.Resume, model::Source.Hotkey, t0 + 60 + 5 * 3600 + 42 * 60);
    add(text, t, model::Kind.Stop, model::Source.Cli, t0 + 60 + 5 * 3600 + 43 * 60);
    testutil::check(model::append_log(path, text), "write long chart columns log");
    testutil::check(summary::generate_file(path, html_path, "", t0 + 6 * 3600, false),
                    "generate long chart columns HTML");
    let html = read_all(html_path);
    has_text(html, "<text x='886' y='41' text-anchor='end'>2h</text>",
              "pause column is shortened to one unit");
    has_text(html, "<text x='922' y='41' text-anchor='end'>4h</text>",
              "interruption column is shortened to one unit");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_escape() {
    var esc: u8[>..] = [];
    summary::html_escape(esc, "<a&b>\"'");
    testutil::check(esc == "&lt;a&amp;b&gt;&quot;&#39;", "html_escape escapes markup characters");
}

fn check_tomatoes() {
    let day0: i64 = 1767225600;
    let base = testutil::temp_path("summary-tomato");
    let path = with_suffix(base, ".jsonl");
    let _ = delete_file(path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, day0 + 3600);
    add(text, t, model::Kind.TomatoStart, model::Source.Hotkey, day0 + 3610);
    add(text, t, model::Kind.TomatoDone, model::Source.Timer, day0 + 5110);
    add(text, t, model::Kind.TomatoStart, model::Source.Hotkey, day0 + 5200);
    add(text, t, model::Kind.Distraction, model::Source.Hotkey, day0 + 5260);
    add(text, t, model::Kind.TomatoDone, model::Source.Timer, day0 + 6700);
    add(text, t, model::Kind.TomatoStart, model::Source.Hotkey, day0 + 6800);
    add(text, t, model::Kind.Idle, model::Source.Hotkey, day0 + 6900);
    add(text, t, model::Kind.TomatoStart, model::Source.Hotkey, day0 + 7000);
    add(text, t, model::Kind.Pause, model::Source.Hotkey, day0 + 7050);
    add(text, t, model::Kind.Stop, model::Source.Cli, day0 + 7100);
    testutil::check(model::append_log(path, text), "write tomato log");
    let day, found = summary::today_summary(path, day0 + 7150, false);
    testutil::check(found, "tomato day found");
    testutil::check_eq_i64(day.tomato_started, 4, "four started tomatoes");
    testutil::check_eq_i64(day.tomato_completed, 2, "two completed tomatoes");
    testutil::check_eq_i64(day.tomato_uninterrupted, 1, "one uninterrupted tomato");
    testutil::check_eq_i64(day.tomato_interrupted, 1, "one interrupted tomato");
    testutil::check_eq_i64(day.tomato_abandoned, 2, "two abandoned tomatoes");

    let html_path = with_suffix(base, ".html");
    testutil::check(summary::generate_file(path, html_path, "", day0 + 7150, false),
                    "generate tomato HTML");
    let html = read_all(html_path);
    has_text(html, "<h2>Tomatoes</h2>", "tomatoes section");
    has_text(html, "<th class='num'>Started</th><th class='num'>Completed</th><th class='num'>Uninterrupted</th><th class='num'>Interrupted</th><th class='num'>Abandoned</th>",
              "tomato display columns");
    has_text(html, "<td>2026-01-01</td><td class='num'>4</td><td class='num'>2</td><td class='num'>1</td><td class='num'>1</td><td class='num'>2</td>",
              "tomato counts per day");
    has_text(html, "<title>Tomatoes 50m 00s</title>", "completed tomatoes overlaid on daily chart");
    has_text(html, "<title>Tomato interrupted ", "interrupted tomato marked in timeline");
    has_text(html, "<span class='dot tomato'></span>Tomato</td>", "tomato row in detail table");
    has_text(html, "<span class='dot tomato'></span>Tomato (interrupted)</td>",
              "interrupted tomato row in detail table");
    has_text(html, "<span class='dot tomato'></span>Tomato (abandoned)</td>",
              "abandoned tomato row in detail table");
    has_text(html, "<title>Tomatoes abandoned 2m 30s</title>",
              "abandoned tomatoes overlaid on daily chart");
    has_text(html, "fill='url(#tomatoHatchDaily)'",
              "daily chart uses hatching for abandoned tomatoes");
    has_text(html, "fill='url(#tomatoHatchTimeline)'",
              "timeline uses hatching for abandoned tomatoes");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_brief_state_collapse() {
    let day0: i64 = 1767225600;
    let base = testutil::temp_path("summary-brief");
    let path = with_suffix(base, ".jsonl");
    let _ = delete_file(path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, day0 + 3600);
    add(text, t, model::Kind.Pause, model::Source.Hotkey, day0 + 3610);
    add(text, t, model::Kind.Interruption, model::Source.Hotkey, day0 + 3620);
    add(text, t, model::Kind.Resume, model::Source.Hotkey, day0 + 3622);
    add(text, t, model::Kind.Pause, model::Source.Hotkey, day0 + 3630);
    add(text, t, model::Kind.Resume, model::Source.Hotkey, day0 + 3632);
    add(text, t, model::Kind.Stop, model::Source.Cli, day0 + 3640);
    testutil::check(model::append_log(path, text), "write brief state log");
    let day, found = summary::today_summary(path, day0 + 3650, false);
    testutil::check(found, "brief state day found");
    testutil::check_eq_i64(day.work, 28, "brief states do not split work");
    testutil::check_eq_i64(day.work_stretches, 2, "work keeps two real stretches");
    testutil::check_eq_i64(day.pause, 12, "pause absorbs the brief interruption");
    testutil::check_eq_i64(day.pause_events, 1, "brief pause is not counted");
    testutil::check_eq_i64(day.interruption, 0, "brief interruption is collapsed");
    testutil::check_eq_i64(day.interruption_events, 0, "brief interruption event is collapsed");
    let _ = delete_file(path);
}

fn check_version_link() {
    var tagged: u8[>..] = [];
    summary::format_version(tagged, "v7", "v7 (ab12de)");
    testutil::check(tagged == "<a href='https://github.com/oconnor0/tangent/releases/tag/v7'>v7 (ab12de)</a>",
                    "tagged version links to the GitHub release");
    var untagged: u8[>..] = [];
    summary::format_version(untagged, "", "ab12de");
    testutil::check(untagged == "ab12de", "untagged version is plain text");
}

fn check_summary_path() {
    let p = summary::summary_path("/home/u/.local/share/tangent/events.jsonl");
    testutil::check(p == "/home/u/.local/share/tangent/summary.html",
                    "summary_path is sibling summary.html");
    let p2 = summary::summary_path("events.jsonl");
    testutil::check(p2 == "summary.html", "summary_path without a directory");
}

fn check_main_day_html() {
    let day0: i64 = 1767225600; // 2026-01-01 00:00:00 UTC
    let base = testutil::temp_path("summary-main");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);

    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Cli, day0 + 32400);       // 09:00
    add(text, t, model::Kind.Distraction, model::Source.Hotkey, day0 + 33000); // 09:10
    add(text, t, model::Kind.Interruption, model::Source.Hotkey, day0 + 33600); // 09:20
    add(text, t, model::Kind.Resume, model::Source.Hotkey, day0 + 35400);      // 09:50
    add(text, t, model::Kind.Pause, model::Source.Hotkey, day0 + 36000);       // 10:00
    add(text, t, model::Kind.Resume, model::Source.Hotkey, day0 + 36600);      // 10:10
    add(text, t, model::Kind.Distraction, model::Source.Hotkey, day0 + 37200); // 10:20
    add(text, t, model::Kind.Lock, model::Source.Lock, day0 + 37800);          // 10:30
    add(text, t, model::Kind.Unlock, model::Source.Unlock, day0 + 38400);      // 10:40
    add(text, t, model::Kind.Distraction, model::Source.Hotkey, day0 + 39000); // 10:50
    add(text, t, model::Kind.Stop, model::Source.Cli, day0 + 39600);           // 11:00
    testutil::check(model::append_log(path, text), "write main summary log");

    let today, found = summary::today_summary(path, day0 + 40000, false);
    testutil::check(found, "today summary found");
    testutil::check_eq_i64(today.work, 4200, "work total is 1h10m");
    testutil::check_eq_i64(today.interruption, 1800, "interruption total is 30m");
    testutil::check_eq_i64(today.pause, 1200, "pause total is 20m");
    testutil::check_eq_i64(today.distractions, 3, "three distractions");
    testutil::check_eq_i64(today.interruption_events, 1, "one interruption event");
    testutil::check_eq_i64(today.pause_events, 2, "two pause events (manual + lock)");

    testutil::check(summary::generate_file(path, html_path, "", day0 + 40000, false),
                    "generate HTML");
    let html = read_all(html_path);
    has_text(html, "Tangent Summary", "title heading");
    let version_text = str("· Version: ", platform::version(), " · Days: ");
    has_text(html, version_text, "version shown");
    has_text(html, "Daily Totals", "totals section");
    has_text(html, "Daily Stats", "stats section");
    has_text(html, "<th class='num'>Longest work stretch</th>", "longest work stat");
    has_text(html, "Work window: 09:00:00 - 11:00:00 (2h 00m 00s)", "work window in detail header");
    testutil::check(find(html, "<th class='num'>Work window</th>") < 0,
                    "work window is not a daily stats column");
    has_text(html, "<td class='num'>4</td><td class='num'>20m</td><td class='num'>18m</td>",
              "average work stretch is rounded in daily stats");
    has_text(html, "Work vs Interruption Time", "chart section");
    has_text(html, "Daily Detail", "detail section");
    has_text(html, "<svg viewBox='0 0 1000 64'", "daily bar chart svg");
    has_text(html, "svg text { fill: #4a5560; font-size: 14px; }",
              "both charts use the same text size");
    has_text(html, ">Work</text>", "daily chart work column header");
    has_text(html, ">Int</text>", "daily chart interruption column header");
    has_text(html, ">Pause</text>", "daily chart pause column header");
    has_text(html, ">Dist</text>", "daily chart distraction column header");
    has_text(html, ">Idle</text>", "daily chart idle column header");
    has_text(html, "<text x='990' y='41' text-anchor='end'>9h</text>",
              "daily chart idle value uses one unit");
    has_text(html, "x='990'", "daily chart has five value columns");
    has_text(html, "<svg viewBox='0 0 1000 48'", "timeline chart shares the daily chart width");
    has_text(html, "<th class='num'>Work</th><th class='num'>Pauses</th><th class='num'>Interruptions</th>",
              "daily totals order is work, pause, interruption");
    has_text(html, "Distractions</th><th class='num'>Idle</th>",
              "daily totals idle is at the end");
    has_text(html, "<th class='num'>Longest pause</th><th class='num'>Longest interruption</th><th class='num'>Longest idle</th>",
              "daily stats order is pause, interruption, idle");
    has_text(html, "Longest idle</th><th class='num'>Tomatoes</th>",
              "daily stats includes completed tomatoes column");
    has_text(html, "<text x='840' y='12' text-anchor='end'>Work</text><text x='886' y='12' text-anchor='end'>Pause</text><text x='922' y='12' text-anchor='end'>Int</text>",
              "chart columns order is work, pause, interruption");
    let pause_bar = find(html, "height='20' fill='#1565c0'");
    let int_bar = find(html, "height='20' fill='#c2410c'");
    testutil::check(pause_bar >= 0 && int_bar > pause_bar,
                     "chart stacks work, pause, interruption");
    has_text(html, "2026-01-01", "date shown");
    has_text(html, "<tr><td>2026-01-01</td><td class='num'>1h 10m</td><td class='num'>20m</td><td class='num'>30m</td><td class='num'>2h 00m</td><td class='num'>58%</td><td class='num'>3</td><td class='num'>9h 07m</td></tr>",
              "daily totals row is rounded to minutes");
    has_text(html, "<td class='num'>3</td>", "distraction count cell");
    has_text(html, "fill='#2e7d32'", "work color in chart");
    has_text(html, "fill='#c2410c'", "interruption color in chart");
    has_text(html, "fill='#1565c0'", "pause color in chart");
    has_text(html, "09:00:00", "segment start time");
    has_text(html, "11:00:00", "segment end time");
    has_text(html, "<span class='dot interruption'></span>Interruption", "interruption row");
    has_text(html, "<span class='dot distraction'></span>Distraction", "distraction row");
    has_text(html, "<td class='num'>instant</td>", "distraction duration cell");
    has_text(html, "<title>Distraction 09:10:00</title>", "distraction timeline marker");
    has_text(html, "stroke='#8e24aa'", "distraction marker color");
    has_text(html, "stroke-width='1'", "distraction timeline marker is one unit wide");
    has_text(html, "09:10:00", "distraction time");
    let work_pos = find(html, "<span class='dot work'></span>Work");
    let dist_pos = find(html, "<span class='dot distraction'></span>Distraction");
    let int_pos = find(html, "<span class='dot interruption'></span>Interruption");
    testutil::check(work_pos >= 0 && dist_pos > work_pos && int_pos > dist_pos,
                    "distraction row appears between the work and interruption rows");

    let filtered_path = with_suffix(base, "-filtered.html");
    testutil::check(summary::generate_file(path, filtered_path, "2099-01-01", day0 + 40000, false),
                    "generate filtered HTML");
    let filtered = read_all(filtered_path);
    has_text(filtered, "No events recorded.", "non-matching date filter is empty");
    has_text(filtered, "Date filter: 2099-01-01", "date filter noted");

    let _ = delete_file(path);
    let _ = delete_file(html_path);
    let _ = delete_file(filtered_path);
}

fn check_day_split() {
    let day0: i64 = 1767225600; // 2026-01-01 00:00:00 UTC
    let day1: i64 = day0 + 86400;
    let base = testutil::temp_path("summary-split");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);

    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Cli, day0 + 85800); // 23:50
    testutil::check(model::append_log(path, text), "write split log");

    let now = day1 + 1200; // next day 00:20
    let d1_closed, found_closed = summary::today_summary(path, now, false);
    testutil::check(!found_closed, "without extend there is no day1 entry");
    let _ = d1_closed;
    let d1_open, found_open = summary::today_summary(path, now, true);
    testutil::check(found_open, "with extend day1 exists");
    testutil::check_eq_i64(d1_open.work, 1200, "day1 gets 20m of work");

    testutil::check(summary::generate_file(path, html_path, "", now, true),
                    "generate split HTML");
    let html = read_all(html_path);
    has_text(html, "2026-01-01", "split day 0 present");
    has_text(html, "2026-01-02", "split day 1 present");
    has_text(html, "<td class='num'>10m</td>", "day0 gets 10m in the table");
    has_text(html, "<td class='num'>20m</td>", "day1 gets 20m in the table");
    has_text(html, "<td class='num'>23h 50m</td>", "day0 idle is the whole past day");
    let totals_at = find(html, "<h2>Daily Totals</h2>");
    let stats_at = find(html, "<h2>Daily Stats</h2>");
    let tomatoes_at = find(html, "<h2>Tomatoes</h2>");
    let chart_at = find(html, "<h2>Work vs Interruption Time</h2>");
    let detail_at = find(html, "<h2>Daily Detail</h2>");
    let totals = html[totals_at..stats_at];
    let stats = html[stats_at..tomatoes_at];
    let tomatoes = html[tomatoes_at..chart_at];
    let chart = html[chart_at..detail_at];
    let detail = html[detail_at..];
    testutil::check(find(totals, "2026-01-02") >= 0 && find(totals, "2026-01-02") < find(totals, "2026-01-01"),
                    "daily totals are newest first");
    testutil::check(find(stats, "2026-01-02") >= 0 && find(stats, "2026-01-02") < find(stats, "2026-01-01"),
                    "daily stats are newest first");
    testutil::check(find(tomatoes, "2026-01-02") >= 0 && find(tomatoes, "2026-01-02") < find(tomatoes, "2026-01-01"),
                    "tomatoes table is newest first");
    testutil::check(find(chart, "2026-01-02") >= 0 && find(chart, "2026-01-02") < find(chart, "2026-01-01"),
                    "daily chart is newest first");
    let pos_day1 = find(detail, "2026-01-02");
    let pos_day0 = find(detail, "2026-01-01");
    testutil::check(pos_day1 >= 0 && pos_day0 >= 0 && pos_day1 < pos_day0,
                    "daily detail is newest first");

    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_empty_log() {
    let base = testutil::temp_path("summary-empty");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    testutil::check(summary::generate_file(path, html_path, "", 1767225600, false),
                    "generate empty HTML");
    let html = read_all(html_path);
    has_text(html, "No events recorded.", "empty log message");
    has_text(html, "Days: 0", "zero days");
    let _ = delete_file(html_path);
}

fn check_crash_recovery() {
    // An open span followed by a fresh start must not count the downtime as work.
    let day0: i64 = 1767225600;
    let base = testutil::temp_path("summary-crash");
    let path = with_suffix(base, ".jsonl");
    let _ = delete_file(path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Cli, day0 + 3600);   // 01:00
    add(text, t, model::Kind.Start, model::Source.Cli, day0 + 7200);   // 02:00 new daemon
    add(text, t, model::Kind.Stop, model::Source.Cli, day0 + 7260);    // 02:01
    testutil::check(model::append_log(path, text), "write crash log");
    let day, found = summary::today_summary(path, day0 + 8000, false);
    testutil::check(found, "crash day found");
    testutil::check_eq_i64(day.work, 60, "only 60s after the restart counted");
    let _ = delete_file(path);
}

fn check_idle_transition() {
    let day0: i64 = 1767225600;
    let base = testutil::temp_path("summary-idle");
    let path = with_suffix(base, ".jsonl");
    let _ = delete_file(path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, day0 + 3600);
    add(text, t, model::Kind.Idle, model::Source.Hotkey, day0 + 3660);
    add(text, t, model::Kind.Resume, model::Source.Hotkey, day0 + 3720);
    add(text, t, model::Kind.Idle, model::Source.Hotkey, day0 + 3750);
    testutil::check(model::append_log(path, text), "write idle transition log");
    let day, found = summary::today_summary(path, day0 + 3800, false);
    testutil::check(found, "idle transition day found");
    testutil::check_eq_i64(day.work, 90, "idle stops work and resume starts it again");
    testutil::check_eq_i64(day.work_stretches, 2, "idle splits work into two stretches");
    testutil::check_eq_i64(day.idle, 60, "closed idle span is tracked");

    let html_path = with_suffix(base, ".html");
    testutil::check(summary::generate_file(path, html_path, "", day0 + 3800, true),
                    "generate idle HTML");
    let html = read_all(html_path);
    has_text(html, ">Idle</text>", "idle column in chart");
    has_text(html, "<th class='num'>Longest idle</th>", "longest idle column stays named idle");
    has_text(html, "<text x='990' y='41' text-anchor='end'>1h</text>",
              "idle value is rounded to one unit");
    has_text(html, "idle</span></h3>", "idle in day summary header");
    has_text(html, "<span class='dot idle'></span>Idle", "idle row in detail table");
    has_text(html, "fill='#e8ecf0'><title>Idle 01:01:00 - 01:02:00</title>",
              "idle gray in timeline");
    has_text(html, "height='20' fill='#e8ecf0'><title>Idle ", "idle bar at end of daily chart");
    testutil::check(find(html, "#546e7a") < 0, "old dark idle gray is gone");
    has_text(html, "1h 01m 50s", "idle includes untracked time up to now");
    has_text(html, "</td><td class='num'>1h 00m</td>", "longest idle includes leading untracked gap");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_idle_cutoff() {
    let day0: i64 = 1767225600; // 2026-01-01
    let day1: i64 = day0 + 86400; // 2026-01-02
    let base = testutil::temp_path("summary-idle-cutoff");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, day0 + 32400);
    add(text, t, model::Kind.Stop, model::Source.Cli, day0 + 36000);
    add(text, t, model::Kind.Start, model::Source.Hotkey, day1 + 32400);
    add(text, t, model::Kind.Stop, model::Source.Cli, day1 + 36000);
    testutil::check(model::append_log(path, text), "write idle cutoff log");
    testutil::check(summary::generate_file(path, html_path, "", day1 + 39600, false),
                    "generate idle cutoff HTML");
    let html = read_all(html_path);
    has_text(html, "<td class='num'>23h 00m</td>", "past day idle is the whole day minus active");
    has_text(html, "<td class='num'>10h 00m</td>", "today idle stops at now");
    has_text(html, "<td class='num'>14h 00m</td>", "past day longest idle gap");
    has_text(html, "<td class='num'>9h 00m</td>", "today longest idle gap");
    has_text(html, "<text x='990' y='41' text-anchor='end'>10h</text>",
              "today chart idle value");
    has_text(html, "<text x='990' y='75' text-anchor='end'>23h</text>",
              "past day chart idle value");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_work_window() {
    let day0: i64 = 1767225600; // 2026-01-01 00:00:00 UTC
    let day1: i64 = day0 + 86400;
    let base = testutil::temp_path("summary-window");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, day0 + 32400);        // 09:00
    add(text, t, model::Kind.Pause, model::Source.Hotkey, day0 + 34200);        // pause 09:30
    add(text, t, model::Kind.Resume, model::Source.Hotkey, day0 + 36000);       // resume 10:00
    add(text, t, model::Kind.Interruption, model::Source.Hotkey, day0 + 36900); // interruption 10:15
    add(text, t, model::Kind.Resume, model::Source.Hotkey, day0 + 37800);       // resume 10:30
    add(text, t, model::Kind.Stop, model::Source.Cli, day0 + 38700);            // stop 10:45
    add(text, t, model::Kind.Start, model::Source.Hotkey, day1 + 50400);       // next day 14:00
    add(text, t, model::Kind.Stop, model::Source.Cli, day1 + 51600);            // stop 14:20
    testutil::check(model::append_log(path, text), "write work window log");

    let d0, found0 = summary::today_summary(path, day0 + 40000, false);
    testutil::check(found0, "work window day0 found");
    testutil::check_eq_i64(d0.work_window_start, day0 + 32400, "day0 window starts at first work");
    testutil::check_eq_i64(d0.work_window_end, day0 + 38700, "day0 window ends at last work stop");
    testutil::check_eq_i64(summary::work_window_seconds(d0), 6300, "day0 window is 1h 45m");
    testutil::check_eq_i64(d0.work, 3600, "day0 work is the sum of the three stretches");
    let d1, found1 = summary::today_summary(path, day1 + 52000, false);
    testutil::check(found1, "work window day1 found");
    testutil::check_eq_i64(summary::work_window_seconds(d1), 1200, "day1 window is 20m");

    testutil::check(summary::generate_file(path, html_path, "", day1 + 52000, false),
                    "generate work window HTML");
    let html = read_all(html_path);
    has_text(html, "2026-01-01 <span class='muted'>Work window: 09:00:00 - 10:45:00 (1h 45m 00s) · ",
              "day0 work window in detail header");
    has_text(html, "2026-01-02 <span class='muted'>Work window: 14:00:00 - 14:20:00 (20m 00s) · ",
              "day1 work window in detail header");
    testutil::check(find(html, "<th class='num'>Work window</th>") < 0,
                    "work window is not a daily stats column");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_idle_rows_merged() {
    let day0: i64 = 1767225600;
    let t0:   i64 = day0 + 3600; // 01:00
    let base = testutil::temp_path("summary-idle-rows");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, t0);
    add(text, t, model::Kind.Idle, model::Source.Hotkey, t0 + 300);
    add(text, t, model::Kind.Stop, model::Source.Cli, t0 + 600);
    add(text, t, model::Kind.Stop, model::Source.Cli, t0 + 900);
    add(text, t, model::Kind.Shutdown, model::Source.Signal, t0 + 1200);
    add(text, t, model::Kind.Stop, model::Source.Cli, t0 + 1500);
    add(text, t, model::Kind.Start, model::Source.Hotkey, t0 + 1800);
    add(text, t, model::Kind.Stop, model::Source.Cli, t0 + 1860);
    testutil::check(model::append_log(path, text), "write idle merge log");
    testutil::check(summary::generate_file(path, html_path, "", t0 + 2000, false),
                    "generate idle merge HTML");
    let html = read_all(html_path);
    has_text(html, "<span class='dot idle'></span>Idle</td><td>hotkey, cli, signal</td><td class='num'>25m 00s</td>",
              "consecutive idle rows merge with distinct sources");
    testutil::check(find(html, "<span class='dot idle'></span>Idle</td><td>hotkey</td>") < 0,
                    "no separate idle row remains");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_adjacent_duration_merges() {
    let day0: i64 = 1767225600;
    let t0:   i64 = day0 + 3600; // 01:00
    let base = testutil::temp_path("summary-adjacent");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, t0);
    add(text, t, model::Kind.Lock, model::Source.Lock, t0 + 300);
    add(text, t, model::Kind.Unlock, model::Source.Unlock, t0 + 300);
    add(text, t, model::Kind.Pause, model::Source.Hotkey, t0 + 400);
    add(text, t, model::Kind.Idle, model::Source.Hotkey, t0 + 700);
    add(text, t, model::Kind.Pause, model::Source.Hotkey, t0 + 700);
    add(text, t, model::Kind.Resume, model::Source.Hotkey, t0 + 1000);
    add(text, t, model::Kind.Stop, model::Source.Cli, t0 + 1060);
    testutil::check(model::append_log(path, text), "write adjacent duration log");
    testutil::check(summary::generate_file(path, html_path, "", t0 + 1100, false),
                    "generate adjacent duration HTML");
    let html = read_all(html_path);
    has_text(html, "<span class='dot work'></span>Work</td><td>hotkey, unlock</td><td class='num'>6m 40s</td>",
              "adjacent work spans merge with distinct sources");
    has_text(html, "<span class='dot pause'></span>Pause</td><td>hotkey</td><td class='num'>10m 00s</td>",
              "adjacent pause spans merge");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
}

fn check_month_rollup() {
    let jan1:  i64 = 1767225600; // 2026-01-01
    let jan30: i64 = jan1 + 29 * 86400;
    let jan31: i64 = jan1 + 30 * 86400;
    let feb1:  i64 = jan1 + 31 * 86400;
    let feb27: i64 = feb1 + 26 * 86400;
    let feb28: i64 = feb1 + 27 * 86400;
    let mar1:  i64 = feb1 + 28 * 86400;
    let mar2:  i64 = mar1 + 86400;
    let now:   i64 = mar2 + 12 * 3600; // 2026-03-02 12:00
    let base = testutil::temp_path("summary-rollup");
    let path = with_suffix(base, ".jsonl");
    let html_path = with_suffix(base, ".html");
    let filtered_path = with_suffix(base, "-filtered.html");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    let _ = delete_file(filtered_path);
    var t = model::new_tracker();
    var text: u8[>..] = [];
    add(text, t, model::Kind.Start, model::Source.Hotkey, jan30 + 32400);
    add(text, t, model::Kind.TomatoStart, model::Source.Hotkey, jan30 + 33000);
    add(text, t, model::Kind.TomatoDone, model::Source.Timer, jan30 + 34500);
    add(text, t, model::Kind.Stop, model::Source.Cli, jan30 + 36000);
    add(text, t, model::Kind.Start, model::Source.Hotkey, jan31 + 32400);
    add(text, t, model::Kind.Stop, model::Source.Cli, jan31 + 39600);
    add(text, t, model::Kind.Start, model::Source.Hotkey, feb27 + 32400);
    add(text, t, model::Kind.TomatoStart, model::Source.Hotkey, feb27 + 33000);
    add(text, t, model::Kind.TomatoDone, model::Source.Timer, feb27 + 34500);
    add(text, t, model::Kind.Stop, model::Source.Cli, feb27 + 36000);
    add(text, t, model::Kind.Start, model::Source.Hotkey, feb28 + 32400);
    add(text, t, model::Kind.Stop, model::Source.Cli, feb28 + 36000);
    add(text, t, model::Kind.Start, model::Source.Hotkey, mar1 + 32400);
    add(text, t, model::Kind.TomatoStart, model::Source.Hotkey, mar1 + 33000);
    add(text, t, model::Kind.TomatoDone, model::Source.Timer, mar1 + 34500);
    add(text, t, model::Kind.Stop, model::Source.Cli, mar1 + 36000);
    add(text, t, model::Kind.Start, model::Source.Hotkey, mar2 + 32400);
    add(text, t, model::Kind.Stop, model::Source.Cli, mar2 + 36000);
    testutil::check(model::append_log(path, text), "write month rollup log");
    testutil::check(summary::generate_file(path, html_path, "", now, false),
                    "generate month rollup HTML");
    let html = read_all(html_path);
    let totals_at = find(html, "<h2>Daily Totals</h2>");
    let stats_at = find(html, "<h2>Daily Stats</h2>");
    let tomatoes_at = find(html, "<h2>Tomatoes</h2>");
    let chart_at = find(html, "<h2>Work vs Interruption Time</h2>");
    let totals = html[totals_at..stats_at];
    let stats = html[stats_at..tomatoes_at];
    let tomatoes = html[tomatoes_at..chart_at];
    has_text(totals, "<tr><td>2026-01</td><td class='num'>3h 00m</td><td class='num'>0m</td><td class='num'>0m</td><td class='num'>3h 00m</td><td class='num'>100%</td><td class='num'>0</td><td class='num'>45h 00m</td></tr>",
              "January rolls up to one daily totals row");
    has_text(totals, "<tr><td>2026-02</td><td class='num'>2h 00m</td><td class='num'>0m</td><td class='num'>0m</td><td class='num'>2h 00m</td><td class='num'>100%</td><td class='num'>0</td><td class='num'>670h 00m</td></tr>",
              "February rolls up to one daily totals row");
    has_text(stats, "<tr><td>2026-01</td><td class='num'>2</td><td class='num'>2h 00m</td><td class='num'>1h 30m</td><td class='num'>0m</td><td class='num'>0m</td><td class='num'>14h 00m</td><td class='num'>1</td></tr>",
              "January rolls up to one daily stats row");
    has_text(stats, "<tr><td>2026-02</td><td class='num'>2</td><td class='num'>1h 00m</td><td class='num'>1h 00m</td><td class='num'>0m</td><td class='num'>0m</td><td class='num'>24h 00m</td><td class='num'>1</td></tr>",
              "February rolls up to one daily stats row");
    has_text(tomatoes, "<tr><td>2026-01</td><td class='num'>1</td><td class='num'>1</td><td class='num'>1</td><td class='num'>0</td><td class='num'>0</td></tr>",
              "January rolls up to one tomatoes row");
    has_text(tomatoes, "<tr><td>2026-02</td><td class='num'>1</td><td class='num'>1</td><td class='num'>1</td><td class='num'>0</td><td class='num'>0</td></tr>",
              "February rolls up to one tomatoes row");
    has_text(totals, "2026-03-01", "current month day stays individual in daily totals");
    has_text(stats, "2026-03-02", "current month day stays individual in daily stats");
    testutil::check(find(totals, "2026-03-01") < find(totals, "<td>2026-02</td>") &&
                    find(totals, "<td>2026-02</td>") < find(totals, "<td>2026-01</td>"),
                    "daily totals list current month, then February, then January");
    testutil::check(find(stats, "<td>2026-02</td>") < find(stats, "<td>2026-01</td>"),
                    "daily stats list February before January");
    testutil::check(find(tomatoes, "<td>2026-02</td>") < find(tomatoes, "<td>2026-01</td>"),
                    "tomatoes list February before January");
    testutil::check(find(totals, "<td>2026-01-30</td>") < 0 && find(totals, "<td>2026-01-31</td>") < 0,
                    "previous month days are not individual in daily totals");
    testutil::check(find(stats, "<td>2026-02-27</td>") < 0,
                    "previous month days are not individual in daily stats");
    testutil::check(find(tomatoes, "<td>2026-01-30</td>") < 0,
                    "previous month days are not individual in tomatoes");
    testutil::check(summary::generate_file(path, filtered_path, "2026-01-30", now, false),
                    "generate filtered past month HTML");
    let filtered = read_all(filtered_path);
    let ftotals_at = find(filtered, "<h2>Daily Totals</h2>");
    let fstats_at = find(filtered, "<h2>Daily Stats</h2>");
    let ftotals = filtered[ftotals_at..fstats_at];
    has_text(ftotals, "<td>2026-01-30</td>", "date filter shows the selected past day individually");
    testutil::check(find(ftotals, "<td>2026-01</td>") < 0,
                    "date filter does not roll up the selected day");
    let _ = delete_file(path);
    let _ = delete_file(html_path);
    let _ = delete_file(filtered_path);
}

fn main() {
    check_rounded_duration();
    check_short_duration();
    check_long_chart_columns();
    check_escape();
    check_version_link();
    check_brief_state_collapse();
    check_idle_rows_merged();
    check_adjacent_duration_merges();
    check_tomatoes();
    check_summary_path();
    check_work_window();
    check_idle_cutoff();
    check_main_day_html();
    check_day_split();
    check_empty_log();
    check_crash_recovery();
    check_idle_transition();
    check_month_rollup();
    print("summary_test: ok (", testutil::check_count, " checks)");
}
