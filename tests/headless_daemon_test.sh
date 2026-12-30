#!/bin/sh
# End-to-end headless checks for the daemon, signal shutdown, default data
# path and the summary/status CLI.
set -eu
cd "$(dirname "$0")/.."

TMP="${TMPDIR:-/tmp}/interruptions-daemon-test-$$"
mkdir -p "$TMP"
trap 'rm -rf -- "$TMP"' EXIT

fail() {
    echo "FAIL: $*"
    exit 1
}

BIN="$TMP/interruptions"
goose build interruptions.goose -o "$BIN" >/dev/null

# 1. Headless run with a bounded loop: start + stop, status not running.
DATA="$TMP/run.jsonl"
"$BIN" run --headless --ticks 2 --data "$DATA" >"$TMP/run.out" 2>&1
grep -q '"event":"start"' "$DATA" || fail "start not logged"
grep -q '"event":"stop"' "$DATA" || fail "stop not logged"
[ -f "$DATA.status" ] || fail "status file not written"
grep -q '"running":false' "$DATA.status" || fail "status not marked not running"
grep -q 'headless mode' "$TMP/run.out" || fail "headless mode not reported"

# 2. SIGTERM is marked as a shutdown event and exits 143.
DATA2="$TMP/signal.jsonl"
"$BIN" run --headless --ticks 100000 --data "$DATA2" >"$TMP/signal.out" 2>&1 &
PID=$!
i=0
while [ ! -f "$DATA2" ] && [ "$i" -lt 200 ]; do
    sleep 0.05
    i=$((i + 1))
done
[ -f "$DATA2" ] || fail "signal daemon never wrote its log"
sleep 0.1
kill -TERM "$PID"
RC=0
wait "$PID" || RC=$?
[ "$RC" = 143 ] || fail "expected exit 143 after SIGTERM, got $RC"
grep -q '"event":"start"' "$DATA2" || fail "signal daemon start not logged"
grep -q '"event":"shutdown","source":"signal"' "$DATA2" || fail "SIGTERM shutdown not logged"

# 3. Default data path via XDG_DATA_HOME.
XDG="$TMP/xdg"
XDG_DATA_HOME="$XDG" "$BIN" run --headless --ticks 1 >"$TMP/xdg.out" 2>&1
DEFAULT_LOG="$XDG/interruptions/events.jsonl"
[ -f "$DEFAULT_LOG" ] || fail "default data path not used"
grep -q '"event":"start"' "$DEFAULT_LOG" || fail "default path start not logged"
[ -f "$DEFAULT_LOG.status" ] || fail "default path status not written"

# 4. Summary and status CLI wiring.
"$BIN" summary --data "$DATA" --out "$TMP/summary.html" --now 1767229200 >"$TMP/summary.out" 2>&1
grep -q '<h1>Interruptions Summary</h1>' "$TMP/summary.html" || fail "summary html missing heading"
grep -q 'Daily Totals' "$TMP/summary.html" || fail "summary html missing table section"
grep -q '<svg' "$TMP/summary.html" || fail "summary html missing graph"
"$BIN" status --data "$DATA" >"$TMP/status.out" 2>&1
grep -q 'Hotkeys: Ctrl+Alt+D' "$TMP/status.out" || fail "status output missing hotkeys"
grep -q 'daemon: not running' "$TMP/status.out" || fail "status should report stopped daemon"

# 5. Summary while a daemon is alive detects the running pid and extends the
#    open span to now.
DATA3="$TMP/live.jsonl"
"$BIN" run --headless --ticks 100000 --data "$DATA3" >"$TMP/live.out" 2>&1 &
PID3=$!
i=0
while [ ! -f "$DATA3" ] && [ "$i" -lt 200 ]; do
    sleep 0.05
    i=$((i + 1))
done
[ -f "$DATA3" ] || fail "live daemon never wrote its log"
sleep 0.1
"$BIN" summary --data "$DATA3" --out "$TMP/live.html" >"$TMP/live-summary.out" 2>&1
grep -q 'Interruptions Summary' "$TMP/live.html" || fail "live summary missing heading"
kill -TERM "$PID3"
RC=0
wait "$PID3" || RC=$?
[ "$RC" = 143 ] || fail "expected live daemon exit 143, got $RC"

echo "headless_daemon_test: ok"
