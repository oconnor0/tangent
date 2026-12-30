#!/bin/sh
# Run the full headless test suite.
set -eu
cd "$(dirname "$0")"

export INTERRUPTIONS_HEADLESS=1
export TZ=UTC

echo "== goose check"
goose check interruptions.goose

for t in *_test.goose; do
    [ -e "$t" ] || continue
    echo "== $t"
    goose run "$t"
done

echo "== headless daemon smoke"
sh tests/headless_daemon_test.sh
