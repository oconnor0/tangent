#!/bin/sh
# End-to-end headless checks for the daemon, signal shutdown, default data
# path and the summary/status CLI.
set -eu
cd "$(dirname "$0")/.."

TMP="${TMPDIR:-/tmp}/tangent-daemon-test-$$"
mkdir -p "$TMP"
trap 'rm -rf -- "$TMP"' EXIT

fail() {
    echo "FAIL: $*"
    exit 1
}

BIN="$TMP/tangent"
sh build.sh "$BIN" >/dev/null
COMMIT="$(git rev-parse --short=6 HEAD)"
TAG="$(git tag --points-at HEAD | head -n 1 || true)"
if [ -n "$TAG" ]; then
    EXPECT="tangent $TAG ($COMMIT) - track interruptions at work"
else
    EXPECT="tangent $COMMIT - track interruptions at work"
fi
"$BIN" help >"$TMP/help.out" 2>&1
grep -Fq "$EXPECT" "$TMP/help.out" || fail "help does not show version $COMMIT"

# 1. Headless run with a bounded loop: starts idle, stop closes the run,
#    status is not running.
DATA="$TMP/run.jsonl"
"$BIN" run --headless --ticks 2 --data "$DATA" >"$TMP/run.out" 2>&1
if grep -q '"event":"start"' "$DATA"; then fail "idle start must not open a work span"; fi
grep -q '"event":"stop"' "$DATA" || fail "stop not logged"
[ -f "$DATA.status" ] || fail "status file not written"
grep -q '"running":false' "$DATA.status" || fail "status not marked not running"
grep -q '"state":"idle"' "$DATA.status" || fail "status not idle"
grep -q 'headless mode' "$TMP/run.out" || fail "headless mode not reported"

# 2. The daemon starts idle; SIGTERM is marked as a shutdown event and exits 143.
DATA2="$TMP/signal.jsonl"
"$BIN" run --headless --ticks 100000 --data "$DATA2" >"$TMP/signal.out" 2>&1 &
PID=$!
i=0
while [ ! -f "$DATA2.status" ] && [ "$i" -lt 200 ]; do
    sleep 0.05
    i=$((i + 1))
done
[ -f "$DATA2.status" ] || fail "signal daemon never wrote its status file"
grep -q '"running":true' "$DATA2.status" || fail "signal daemon not marked running"
grep -q '"state":"idle"' "$DATA2.status" || fail "signal daemon did not start idle"
if [ -f "$DATA2" ] && grep -q '"event":"start"' "$DATA2"; then
    fail "signal daemon should not start working"
fi
sleep 0.1
kill -TERM "$PID"
RC=0
wait "$PID" || RC=$?
[ "$RC" = 143 ] || fail "expected exit 143 after SIGTERM, got $RC"
grep -q '"event":"shutdown","source":"signal"' "$DATA2" || fail "SIGTERM shutdown not logged"

# 3. Default data path via XDG_DATA_HOME.
XDG="$TMP/xdg"
XDG_DATA_HOME="$XDG" "$BIN" run --headless --ticks 1 >"$TMP/xdg.out" 2>&1
DEFAULT_LOG="$XDG/tangent/events.jsonl"
[ -f "$DEFAULT_LOG" ] || fail "default data path not used"
grep -q '"event":"stop"' "$DEFAULT_LOG" || fail "default path stop not logged"
[ -f "$DEFAULT_LOG.status" ] || fail "default path status not written"
grep -q '"state":"idle"' "$DEFAULT_LOG.status" || fail "default path status not idle"

# 4. Summary and status CLI wiring.
"$BIN" summary --data "$DATA" --out "$TMP/summary.html" --now 1767229200 >"$TMP/summary.out" 2>&1
grep -q '<h1>Tangent Summary</h1>' "$TMP/summary.html" || fail "summary html missing heading"
grep -q '· Version: ' "$TMP/summary.html" || fail "summary html missing version"
grep -q 'Daily Totals' "$TMP/summary.html" || fail "summary html missing table section"
grep -q '<svg' "$TMP/summary.html" || fail "summary html missing graph"
"$BIN" status --data "$DATA" >"$TMP/status.out" 2>&1
grep -q 'Hotkeys: Super+Shift+Q' "$TMP/status.out" || fail "status output missing hotkeys"
grep -q 'daemon: not running' "$TMP/status.out" || fail "status should report stopped daemon"

# 5. Summary while an idle daemon is alive does not count idle time as work.
DATA3="$TMP/live.jsonl"
"$BIN" run --headless --ticks 100000 --data "$DATA3" >"$TMP/live.out" 2>&1 &
PID3=$!
i=0
while [ ! -f "$DATA3.status" ] && [ "$i" -lt 200 ]; do
    sleep 0.05
    i=$((i + 1))
done
[ -f "$DATA3.status" ] || fail "live daemon never wrote its status file"
grep -q '"state":"idle"' "$DATA3.status" || fail "live daemon did not start idle"
sleep 0.1
"$BIN" summary --data "$DATA3" --out "$TMP/live.html" >"$TMP/live-summary.out" 2>&1
grep -q 'Tangent Summary' "$TMP/live.html" || fail "live summary missing heading"
"$BIN" status --data "$DATA3" >"$TMP/live-status.out" 2>&1
grep -q 'daemon: running' "$TMP/live-status.out" || fail "live status should report running"
grep -q 'state idle' "$TMP/live-status.out" || fail "live status should report idle"
kill -TERM "$PID3"
RC=0
wait "$PID3" || RC=$?
[ "$RC" = 143 ] || fail "expected live daemon exit 143, got $RC"

echo "headless_daemon_test: ok"
