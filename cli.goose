// Command-line parsing for the Tangent tracker.

namespace cli;

import std;

enum Command {
    Run,
    Summary,
    Status,
    Help,
}

enum ArgError {
    None,
    Unknown,
    MissingValue,
    BadInt,
    BadCommand,
}

struct Options {
    command:   Command,
    data_path: const u8[:],
    has_data:  bool,
    out_path:  const u8[:],
    has_out:   bool,
    date:      const u8[:],
    has_date:  bool,
    headless:  bool,
    ticks:     i64,
    has_ticks: bool,
    now:       i64,
    has_now:   bool,
}

struct Parsed {
    opts: Options,
    err:  ArgError,
    arg:  const u8[:],
}

fn defaults() -> Options {
    return Options {
        command:   Command.Run,
        data_path: "",
        has_data:  false,
        out_path:  "",
        has_out:   false,
        date:      "",
        has_date:  false,
        headless:  false,
        ticks:     0,
        has_ticks: false,
        now:       0,
        has_now:   false,
    };
}

fn fail(opts: Options, err: ArgError, arg: const u8[:]) -> Parsed {
    return Parsed { opts: opts, err: err, arg: arg };
}

fn parse_args(argv) -> Parsed {
    var opts = defaults();
    var i = 1;
    if i < argv.len {
        let first = argv[i];
        if first == "run" {
            opts.command = Command.Run;
            i += 1;
        } else if first == "summary" {
            opts.command = Command.Summary;
            i += 1;
        } else if first == "status" {
            opts.command = Command.Status;
            i += 1;
        } else if first == "help" || first == "--help" || first == "-h" {
            opts.command = Command.Help;
            i += 1;
        } else if first.len > 0 && first[0] == '-' {
            opts.command = Command.Run;
        } else {
            return fail(opts, ArgError.BadCommand, first);
        }
    }
    while i < argv.len {
        let a = argv[i];
        if a == "--help" || a == "-h" {
            opts.command = Command.Help;
        } else if a == "--headless" {
            opts.headless = true;
        } else if a == "--data" {
            if i + 1 >= argv.len { return fail(opts, ArgError.MissingValue, a); }
            i += 1;
            opts.data_path = argv[i];
            opts.has_data = true;
        } else if a == "--out" {
            if i + 1 >= argv.len { return fail(opts, ArgError.MissingValue, a); }
            i += 1;
            opts.out_path = argv[i];
            opts.has_out = true;
        } else if a == "--date" {
            if i + 1 >= argv.len { return fail(opts, ArgError.MissingValue, a); }
            i += 1;
            opts.date = argv[i];
            opts.has_date = true;
        } else if a == "--ticks" {
            if i + 1 >= argv.len { return fail(opts, ArgError.MissingValue, a); }
            i += 1;
            let v, ok = parse_int(argv[i]);
            if !ok || v < 0 { return fail(opts, ArgError.BadInt, argv[i]); }
            opts.ticks = v;
            opts.has_ticks = true;
        } else if a == "--now" {
            if i + 1 >= argv.len { return fail(opts, ArgError.MissingValue, a); }
            i += 1;
            let v, ok = parse_int(argv[i]);
            if !ok || v < 0 { return fail(opts, ArgError.BadInt, argv[i]); }
            opts.now = v;
            opts.has_now = true;
        } else {
            return fail(opts, ArgError.Unknown, a);
        }
        i += 1;
    }
    return Parsed { opts: opts, err: ArgError.None, arg: "" };
}

fn usage_text(out: u8[>..]&, version: const u8[:]) {
    out.append("tangent ");
    out.append(version);
    out.append(" - track interruptions at work\n");
    out.append("\n");
    out.append("Usage:\n");
    out.append("  tangent [run] [--data FILE] [--headless] [--ticks N]\n");
    out.append("  tangent summary [--data FILE] [--out FILE] [--date YYYY-MM-DD] [--now UNIX_SECONDS]\n");
    out.append("  tangent status [--data FILE]\n");
    out.append("  tangent help\n");
    out.append("\n");
    out.append("Global hotkeys (run mode):\n");
    out.append("  Super+Shift+Q  mark a distraction (instant)\n");
    out.append("  Super+Shift+W  begin an interruption\n");
    out.append("  Super+Shift+E  begin a pause\n");
    out.append("  Super+Shift+R  resume work\n");
    out.append("  Super+Shift+D  go idle (ends current work)\n");
    out.append("  Super+Shift+T  start/stop a 25 minute tomato\n");
    out.append("\n");
    out.append("Tray icon: left click shows status; right click opens the menu\n");
    out.append("  (Distraction, Interruption, Pause, Resume, Idle, Tomato, Status, Show HTML, Install/Uninstall, Exit).\n");
    out.append("Default data file: $XDG_DATA_HOME/tangent/events.jsonl on Linux,\n");
    out.append("  %LOCALAPPDATA%\\tangent\\events.jsonl on Windows (or $TANGENT_DATA).\n");
}
