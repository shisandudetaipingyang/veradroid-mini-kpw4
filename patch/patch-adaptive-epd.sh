#!/bin/sh
# Idempotent patcher for VeraDroid adaptive refresh scheduler (display/epd.c).
# Usage: sh patch-adaptive-epd.sh <veradroid-root-dir>
# Depends on mini-v4-epd.diff (auto-applied if M_DU4 is missing); exit 0 on success.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/adaptive-epd.diff"

[ -f "$TARGET/display/epd.c" ] || { echo "ERROR: missing $TARGET/display/epd.c" >&2; exit 1; }

if ! grep -q 'M_DU4' "$TARGET/display/epd.c"; then
    sh "$HERE/patch-mini-v4-epd.sh" "$TARGET"
fi

if grep -q 'adapt_budget_ms' "$TARGET/display/epd.c"; then
    echo "adaptive-epd: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF"
echo "adaptive-epd: applied"
