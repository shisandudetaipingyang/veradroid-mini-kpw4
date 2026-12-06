#!/bin/sh
# Idempotent patcher for VeraDroid Mini v4 host memory/compile/CFS tuning.
# Usage: sh patch-mini-v4-host.sh <veradroid-mini-dir>
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/mini-v4-host.diff"

[ -f "$TARGET/host/boot/lib/memory.sh" ] || { echo "ERROR: missing $TARGET/host/boot/lib/memory.sh" >&2; exit 1; }
[ -f "$TARGET/host/boot/lib/afterboot.sh" ] || { echo "ERROR: missing $TARGET/host/boot/lib/afterboot.sh" >&2; exit 1; }

if grep -q 'cfs_tune_on' "$TARGET/host/boot/lib/memory.sh" && grep -q 'compilation_filter=speed-profile' "$TARGET/host/boot/lib/afterboot.sh" && grep -q 'appprof_fg' "$TARGET/host/boot/lib/afterboot.sh"; then
    echo "mini-v4-host: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF"
echo "mini-v4-host: applied"
