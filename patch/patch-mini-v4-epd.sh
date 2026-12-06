#!/bin/sh
# Idempotent patcher for VeraDroid Mini v4 EPDC DU4 waveform + adaptive refresh.
# Usage: sh patch-mini-v4-epd.sh <veradroid-root-dir>
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/mini-v4-epd.diff"

[ -f "$TARGET/display/epd.c" ] || { echo "ERROR: missing $TARGET/display/epd.c" >&2; exit 1; }

if grep -q 'M_DU4' "$TARGET/display/epd.c"; then
    echo "mini-v4-epd: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF"
echo "mini-v4-epd: applied"
