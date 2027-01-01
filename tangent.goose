// Tangent - a cross-platform work interruption tracker.
//
//   tangent [run] [--data FILE] [--headless] [--ticks N]
//   tangent summary [--data FILE] [--out FILE] [--date YYYY-MM-DD] [--now TS]
//   tangent status [--data FILE]
//   tangent help

import std;
import os;
import platform;
import model;
import summary;
import app;
import cli;

fn resolve_data_path(opts: cli::Options) -> u8[>..] {
    if opts.has_data {
        var out: u8[>..] = [];
        out.append(opts.data_path);
        return out;
    }
    var envp: u8[>..] = [];
    if env("TANGENT_DATA", envp) && envp.len > 0 {
        return envp;
    }
    return platform::default_data_path();
}

fn arg_error_text(err: cli::ArgError) -> const u8[:] {
    match err {
        None => { return "no error"; },
        Unknown => { return "unknown option"; },
        MissingValue => { return "option needs a value"; },
        BadInt => { return "expected a non-negative integer"; },
        BadCommand => { return "unknown command"; },
    }
}

fn run_help() -> i32 {
    var text: u8[>..] = [];
    cli::usage_text(text, platform::version());
    write_stdout(text);
    return 0;
}

fn run_daemon(opts: cli::Options, data_path: const u8[:]) -> i32 {
    var headless = opts.headless;
    var envh: u8[>..] = [];
    if !headless && env("TANGENT_HEADLESS", envh) && envh == "1" {
        headless = true;
    }
    let caps = platform::it_platform_init(headless, data_path);
    if !headless && caps == 0 {
        write_stderr("tangent: could not initialize tray, global hotkeys or screen lock detection\n");
        platform::it_platform_shutdown();
        return 1;
    }
    write_stdout(str("tangent: data ", data_path, "\n"));
    if headless {
        write_stdout("tangent: headless mode (no tray, hotkeys or screen lock detection)\n");
    } else {
        write_stdout(str("tangent: tray=", (caps & platform::CAP_TRAY) != 0,
                          " hotkeys=", (caps & platform::CAP_HOTKEYS) != 0,
                          " screen_lock=", (caps & platform::CAP_LOCK) != 0, "\n"));
    }

    var t = model::new_tracker();
    let start_ts = app::current_ts();
    t.since = start_ts;
    model::write_status_file(data_path, t, true, start_ts);
    let _ = platform::set_tray_state(platform::TRAY_IDLE);
    platform::it_platform_set_menu_status(model::phase_name(t.phase), t.since);

    var iterations:  i64 = 0;
    var flash_until: i64 = 0;
    var flash_state: i32 = platform::TRAY_DISTRACTION;
    var abrupt = false;
    loop {
        if opts.has_ticks && iterations >= opts.ticks { break; }
        iterations += 1;
        let ev = if !headless && !opts.has_ticks {
            platform::it_platform_wait(app::wait_timeout_ms(t, flash_until, app::current_ts()))
        } else {
            platform::it_platform_poll()
        };
        let ts = app::current_ts();
        var tomato_just_completed = false;
        if t.tomato_active && t.tomato_deadline > 0 && ts >= t.tomato_deadline {
            let _ = app::emit(t, data_path, model::Kind.TomatoDone, model::Source.Timer,
                               t.tomato_deadline);
            let _ = platform::set_tray_state(platform::TRAY_TOMATO_DONE);
            flash_state = platform::TRAY_TOMATO_DONE;
            flash_until = ts + platform::TOMATO_DONE_FLASH_SECONDS;
            tomato_just_completed = true;
        }
        if ev == platform::EV_DISTRACTION {
            if app::emit(t, data_path, model::Kind.Distraction, model::Source.Hotkey, ts) {
                flash_state = platform::TRAY_DISTRACTION;
                flash_until = ts + platform::TRAY_FLASH_SECONDS;
            }
        } else if ev == platform::EV_INTERRUPTION {
            let _ = app::emit(t, data_path, model::Kind.Interruption, model::Source.Hotkey, ts);
        } else if ev == platform::EV_PAUSE {
            let _ = app::emit(t, data_path, model::Kind.Pause, model::Source.Hotkey, ts);
        } else if ev == platform::EV_RESUME {
            let _ = app::emit(t, data_path, model::Kind.Resume, model::Source.Hotkey, ts);
        } else if ev == platform::EV_IDLE {
            let _ = app::emit(t, data_path, model::Kind.Idle, model::Source.Hotkey, ts);
        } else if ev == platform::EV_TOMATO {
            if !tomato_just_completed {
                if t.tomato_active {
                    let _ = app::emit(t, data_path, model::Kind.TomatoAbandon, model::Source.Hotkey, ts);
                } else {
                    let _ = app::emit(t, data_path, model::Kind.TomatoStart, model::Source.Hotkey, ts);
                }
            }
        } else if ev == platform::EV_INSTALL {
            if platform::it_platform_install_autostart() == 0 {
                let _ = platform::set_tray_state(platform::TRAY_NOTICE_INSTALL);
                flash_state = platform::TRAY_NOTICE_INSTALL;
            } else {
                let _ = platform::set_tray_state(platform::TRAY_NOTICE_ERROR);
                flash_state = platform::TRAY_NOTICE_ERROR;
            }
            flash_until = ts + platform::TRAY_FLASH_SECONDS;
        } else if ev == platform::EV_UNINSTALL {
            if platform::it_platform_uninstall_autostart() == 0 {
                let _ = platform::set_tray_state(platform::TRAY_NOTICE_UNINSTALL);
                flash_state = platform::TRAY_NOTICE_UNINSTALL;
            } else {
                let _ = platform::set_tray_state(platform::TRAY_NOTICE_ERROR);
                flash_state = platform::TRAY_NOTICE_ERROR;
            }
            flash_until = ts + platform::TRAY_FLASH_SECONDS;
        } else if ev == platform::EV_LOCK {
            let _ = app::emit(t, data_path, model::Kind.Lock, model::Source.Lock, ts);
        } else if ev == platform::EV_UNLOCK {
            let _ = app::emit(t, data_path, model::Kind.Unlock, model::Source.Unlock, ts);
        } else if ev == platform::EV_TRAY_RESIZE {
            let _ = platform::refresh_tray();
        } else if ev == platform::EV_TRAY {
            let text = app::status_text(t, data_path, ts, true);
            platform::it_platform_show_status(text);
        } else if ev == platform::EV_SHOW_HTML {
            let html_path, ok = summary::generate_live_file(data_path, ts);
            if ok {
                if platform::it_platform_open_file(html_path) == 0 {
                    let msg = str("HTML summary written to ", html_path);
                    platform::it_platform_show_status(msg);
                }
            } else {
                platform::it_platform_show_status("Could not generate HTML summary");
            }
        } else if ev == platform::EV_QUIT {
            break;
        } else if ev == platform::EV_SHUTDOWN || ev == platform::EV_LOGOFF {
            abrupt = true;
            break;
        }
        if flash_until > 0 && platform::tray_state() != flash_state {
            flash_until = 0;
        }
        if flash_until > 0 && ts >= flash_until {
            flash_until = 0;
            let _ = platform::set_tray_state(app::tray_state_for_tracker(t));
            app::update_menu_status(t);
        }
        if headless {
            sleep_ms(2);
        } else if opts.has_ticks {
            sleep_ms(50);
        }
    }

    if !abrupt {
        let stop_ts = app::current_ts();
        let _ = app::emit(t, data_path, model::Kind.Stop, model::Source.Cli, stop_ts);
        model::write_status_file(data_path, t, false, stop_ts);
    }
    platform::it_platform_shutdown();
    return 0;
}

fn run_summary(opts: cli::Options, data_path: const u8[:]) -> i32 {
    var out_path: u8[>..] = [];
    if opts.has_out {
        out_path.append(opts.out_path);
    } else {
        out_path.append("tangent-summary.html");
    }
    var now = app::current_ts();
    var extend = false;
    if opts.has_now {
        now = opts.now;
        extend = true;
    } else {
        let st, ok = model::read_status_file(data_path);
        if ok && st.running && platform::it_platform_process_alive(st.pid) {
            if st.state == model::Phase.Idle {
                extend = summary::log_ends_idle(data_path);
            } else {
                extend = true;
            }
        }
    }
    var date_filter: u8[>..] = [];
    if opts.has_date {
        date_filter.append(opts.date);
    }
    if !summary::generate_file(data_path, out_path, date_filter, now, extend) {
        write_stderr("tangent: failed to write summary\n");
        return 1;
    }
    write_stdout(str("wrote ", out_path, "\n"));
    return 0;
}

fn run_status(data_path: const u8[:]) -> i32 {
    let now = app::current_ts();
    let st, ok = model::read_status_file(data_path);
    var t = model::new_tracker();
    var alive = false;
    var extend_today = false;
    if ok {
        alive = st.running && platform::it_platform_process_alive(st.pid);
        extend_today = alive && st.state != model::Phase.Idle;
        t.phase = st.state;
        t.since = st.since;
        t.tomato_active = st.tomato_active;
        t.tomato_started = st.tomato_started;
        t.tomato_deadline = st.tomato_deadline;
        t.tomato_interrupted = st.tomato_interrupted;
        if alive {
            write_stdout(str("daemon: running (pid ", st.pid, ", state ", model::phase_name(st.state),
                              ", since ", platform::local_time(st.since), ")\n"));
        } else {
            write_stdout(str("daemon: not running (last state ", model::phase_name(st.state),
                              ", updated ", platform::local_time(st.updated), ")\n"));
        }
    } else {
        write_stdout("daemon: not running (no status file)\n");
    }
    let text = app::status_text(t, data_path, now, extend_today);
    write_stdout(text);
    write_stdout("\n");
    return 0;
}

fn main() {
    let argv = args();
    let parsed = cli::parse_args(argv);
    if parsed.err != cli::ArgError.None {
        write_stderr(str("tangent: ", arg_error_text(parsed.err), ": ", parsed.arg, "\n"));
        write_stderr("Run 'tangent help' for usage.\n");
        exit(2);
    }
    let opts = parsed.opts;
    if opts.command == cli::Command.Help {
        exit(run_help());
    }
    let data_path = resolve_data_path(opts);
    if opts.command == cli::Command.Summary {
        exit(run_summary(opts, data_path));
    }
    if opts.command == cli::Command.Status {
        exit(run_status(data_path));
    }
    exit(run_daemon(opts, data_path));
}
