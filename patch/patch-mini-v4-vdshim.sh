#!/bin/sh
# Idempotent patcher for VeraDroid Mini v4 vdshim 2.0 (WeRead thread ladder, Skia font cache, DNS blocker, selective WAL).
# Usage: sh patch-mini-v4-vdshim.sh <veradroid-root-dir>
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/mini-v4-vdshim.diff"
SHIM="$TARGET/android/device/veradroid/kindle/shim/vdshim.c"

[ -f "$SHIM" ] || { echo "ERROR: missing $SHIM" >&2; exit 1; }

if grep -q 'vdshim_weread_tick' "$SHIM"; then
    echo "mini-v4-vdshim: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF"
echo "mini-v4-vdshim: applied"
