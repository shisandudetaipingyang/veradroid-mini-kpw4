#!/bin/sh
# Idempotent patcher for VeraDroid touch scroll velocity reporting (input/vinput.c).
# Usage: sh patch-adaptive-vinput.sh <veradroid-root-dir>
# Adds rate-limited VEL <px/s> FIFO hint during SCROLL 1; exit 0 on success.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/adaptive-vinput.diff"

[ -f "$TARGET/input/vinput.c" ] || { echo "ERROR: missing $TARGET/input/vinput.c" >&2; exit 1; }

if grep -q 'VEL %d' "$TARGET/input/vinput.c"; then
    echo "adaptive-vinput: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF"
echo "adaptive-vinput: applied"
