// Tiny assertion helper for the Goose test roots.

namespace testutil;

import std;
import platform;

var check_count: i64 = 0;

fn check(cond: bool, what: const u8[:]) {
    check_count += 1;
    if !cond {
        print("FAIL: ", what);
        abort("test assertion failed");
    }
}

fn check_eq_i64(actual: i64, expected: i64, what: const u8[:]) {
    if actual != expected {
        print("FAIL: ", what, ": expected ", expected, ", got ", actual);
        abort("test assertion failed");
    }
    check_count += 1;
}

fn temp_path(tag: const u8[:]) -> u8[>..] {
    var p: u8[>..] = [];
    p.append(temp_dir());
    p.append("/interruptions-");
    p.append(tag);
    p.append("-");
    format_int(p, platform::it_platform_process_id());
    return p;
}
