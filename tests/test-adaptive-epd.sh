#!/bin/sh
# Offline test & A/B benchmark for adaptive refresh patches (epd.c + vinput.c).
# Usage: FBINK_DIR=/root/vdremote/deps/FBInk sh tests/test-adaptive-epd.sh
# Tests: patch idempotency, zero regression (tests/epd/run.py), adaptive state machine + 10x A/B bench.
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
VD_ROOT=${VD_ROOT:-$REPO}
FB=${FBINK_DIR:-/root/vdremote/deps/FBInk}
[ "$(uname -s)" = Linux ] && [ -f "$FB/fbink.h" ] && [ -f "$VD_ROOT/display/epd.c" ] || { echo "SKIP test-adaptive-epd: needs Linux, fbink.h in $FB, and VD_ROOT with display/epd.c"; exit 0; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

echo "== 1. Patch idempotency (epd.c + vinput.c on temp copy)"
mkdir -p "$T/src/display" "$T/src/input"
cp "$VD_ROOT/display/epd.c" "$T/src/display/epd.c"
cp "$VD_ROOT/input/vinput.c" "$T/src/input/vinput.c"

sh "$REPO/patch/patch-adaptive-epd.sh" "$T/src"
sh "$REPO/patch/patch-adaptive-epd.sh" "$T/src"
sh "$REPO/patch/patch-adaptive-vinput.sh" "$T/src"
sh "$REPO/patch/patch-adaptive-vinput.sh" "$T/src"

echo "== 2. Compile baseline & adaptive epd + syntax-check vinput"
gcc -O2 -pthread -I "$FB" -I "$VD_ROOT/display" "$VD_ROOT/display/epd.c" "$VD_ROOT/tests/epd/fbinkstub.c" -lm -o "$T/epd_base"
gcc -O2 -pthread -I "$FB" -I "$VD_ROOT/display" "$T/src/display/epd.c" "$VD_ROOT/tests/epd/fbinkstub.c" -lm -o "$T/epd_adapt"
gcc -O2 -fsyntax-only "$T/src/input/vinput.c"

if [ "${SKIP_REGRESSION:-0}" != "1" ] && [ -f "$VD_ROOT/tests/epd/run.py" ]; then
    echo "== 3. Zero-regression check (existing tests/epd/run.py on patched binary)"
    python3 "$VD_ROOT/tests/epd/run.py" "$T/epd_adapt"
fi

echo "== 4. Adaptive functional + A/B 10x benchmark"
python3 "$REPO/tests/epd/adaptive_bench.py" "$T/epd_base" "$T/epd_adapt"
