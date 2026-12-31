// Command-line parsing tests. Run with:
//   TANGENT_HEADLESS=1 goose run cli_test.goose

import std;
import cli;

var checks: i64 = 0;

fn check(cond: bool, what: const u8[:]) {
    checks += 1;
    if !cond {
        print("FAIL: ", what);
        abort("cli test failed");
    }
}

fn check_eq_i64(actual: i64, expected: i64, what: const u8[:]) {
    if actual != expected {
        print("FAIL: ", what, ": expected ", expected, ", got ", actual);
        abort("cli test failed");
    }
    checks += 1;
}

fn main() {
    let none = cli::parse_args(["tangent"]);
    check(none.err == cli::ArgError.None, "no args is ok");
    check(none.opts.command == cli::Command.Run, "default command is run");
    check(!none.opts.has_data && !none.opts.has_out && !none.opts.has_date, "no options set");
    check(!none.opts.headless && !none.opts.has_ticks && !none.opts.has_now, "flags unset");

    let run = cli::parse_args(["tangent", "run", "--headless", "--ticks", "2", "--data", "a.jsonl"]);
    check(run.err == cli::ArgError.None, "run options parse");
    check(run.opts.command == cli::Command.Run, "run command");
    check(run.opts.headless, "headless flag");
    check(run.opts.has_ticks, "ticks flag present");
    check_eq_i64(run.opts.ticks, 2, "ticks value");
    check(run.opts.has_data && run.opts.data_path == "a.jsonl", "data path");

    let opts_first = cli::parse_args(["tangent", "--data", "b.jsonl", "--headless"]);
    check(opts_first.err == cli::ArgError.None && opts_first.opts.command == cli::Command.Run,
          "options without run subcommand default to run");

    let sum = cli::parse_args(["tangent", "summary", "--data", "x.jsonl", "--out", "out.html",
                               "--date", "2026-01-01", "--now", "1767225600"]);
    check(sum.err == cli::ArgError.None, "summary options parse");
    check(sum.opts.command == cli::Command.Summary, "summary command");
    check(sum.opts.has_out && sum.opts.out_path == "out.html", "out path");
    check(sum.opts.has_date && sum.opts.date == "2026-01-01", "date filter");
    check(sum.opts.has_now && sum.opts.now == 1767225600, "now value");

    let status = cli::parse_args(["tangent", "status", "--data", "s.jsonl"]);
    check(status.err == cli::ArgError.None && status.opts.command == cli::Command.Status,
          "status command");
    check(status.opts.has_data, "status data path");

    let help1 = cli::parse_args(["tangent", "help"]);
    let help2 = cli::parse_args(["tangent", "--help"]);
    let help3 = cli::parse_args(["tangent", "-h"]);
    check(help1.opts.command == cli::Command.Help, "help command");
    check(help2.opts.command == cli::Command.Help, "long help option");
    check(help3.opts.command == cli::Command.Help, "short help option");
    let help_late = cli::parse_args(["tangent", "run", "--help"]);
    check(help_late.opts.command == cli::Command.Help, "help after command");

    let missing = cli::parse_args(["tangent", "--data"]);
    check(missing.err == cli::ArgError.MissingValue, "missing data value");
    let missing2 = cli::parse_args(["tangent", "summary", "--out"]);
    check(missing2.err == cli::ArgError.MissingValue && missing2.arg == "--out", "missing out value");
    let badint = cli::parse_args(["tangent", "--ticks", "abc"]);
    check(badint.err == cli::ArgError.BadInt, "bad ticks value");
    let negint = cli::parse_args(["tangent", "--ticks", "-1"]);
    check(negint.err == cli::ArgError.BadInt, "negative ticks rejected");
    let badcmd = cli::parse_args(["tangent", "frobnicate"]);
    check(badcmd.err == cli::ArgError.BadCommand && badcmd.arg == "frobnicate", "bad command");
    let unknown = cli::parse_args(["tangent", "run", "--bogus"]);
    check(unknown.err == cli::ArgError.Unknown && unknown.arg == "--bogus", "unknown option");

    var usage: u8[>..] = [];
    cli::usage_text(usage, "v9 (abc123)");
    check(find(usage, "tangent v9 (abc123) - track interruptions at work") >= 0,
          "usage lists version");
    check(find(usage, "Super+Shift+Q") >= 0, "usage lists distraction hotkey");
    check(find(usage, "Super+Shift+D") >= 0, "usage lists idle hotkey");
    check(find(usage, "Super+Shift+T") >= 0, "usage lists tomato hotkey");
    check(find(usage, "tangent summary") >= 0, "usage lists summary command");

    print("cli_test: ok (", checks, " checks)");
}
