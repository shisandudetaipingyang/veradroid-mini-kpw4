#!/bin/sh
# Cross-compile patched veradroid-epd and veradroid-input (armhf static) to out/adaptive-v1/.
# Usage: VD_ROOT=<veradroid-source-root> FBINK_DIR=/root/vdremote/deps/FBInk sh scripts/build-adaptive.sh
# Outputs: out/adaptive-v1/veradroid-epd, out/adaptive-v1/veradroid-input, SHA256SUMS.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO=$(CDPATH= cd -- "$HERE/.." && pwd)
VD_ROOT=${VD_ROOT:-$REPO}
OUT=${OUT_DIR:-$REPO/out/adaptive-v1}
FB=${FBINK_DIR:-/root/vdremote/deps/FBInk}
CC_ARM=${CC_ARM:-arm-linux-gnueabihf-gcc}

[ -f "$VD_ROOT/display/epd.c" ] || { echo "ERROR: missing $VD_ROOT/display/epd.c (set VD_ROOT=<veradroid-source-root>)" >&2; exit 1; }
[ -f "$FB/fbink.h" ] || { echo "ERROR: missing $FB/fbink.h" >&2; exit 1; }
LIB="$FB/Release/libfbink.a"
[ -f "$FB/Release/static/libfbink.a" ] && LIB="$FB/Release/static/libfbink.a"
[ -f "$LIB" ] || { echo "ERROR: missing libfbink.a in $FB/Release" >&2; exit 1; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/display" "$T/input" "$OUT"
cp "$VD_ROOT/display/epd.c" "$VD_ROOT/display/badge_font.h" "$T/display/"
cp "$VD_ROOT/input/vinput.c" "$T/input/"

sh "$REPO/patch/patch-adaptive-epd.sh" "$T"
sh "$REPO/patch/patch-adaptive-vinput.sh" "$T"

"$CC_ARM" -O2 -static -pthread -march=armv7-a -mfpu=neon \
    -I "$FB" -I "$T/display" "$T/display/epd.c" "$LIB" -lm \
    -o "$OUT/veradroid-epd"

"$CC_ARM" -O2 -static -pthread -march=armv7-a -mfpu=neon \
    "$T/input/vinput.c" -lm \
    -o "$OUT/veradroid-input"

grep -aq 'adapt_skip=' "$OUT/veradroid-epd" || { echo "ERROR: veradroid-epd missing adapt_skip marker" >&2; exit 1; }
grep -aq 'VEL %d' "$OUT/veradroid-input" || { echo "ERROR: veradroid-input missing VEL marker" >&2; exit 1; }
(cd "$OUT" && sha256sum veradroid-epd veradroid-input > SHA256SUMS)
ls -lh "$OUT/veradroid-epd" "$OUT/veradroid-input"
file "$OUT/veradroid-epd" "$OUT/veradroid-input"
