#!/bin/sh
# Idempotent patcher to re-enable WeRead SegmentService in appslim.conf (needed for underline book reviews).
# Usage: sh patch-mini-v4-appslim.sh <veradroid-mini-dir>
set -eu

TARGET=${1:-.}
CONF="$TARGET/host/boot/appslim.conf"
[ -f "$CONF" ] || CONF="$TARGET/boot/appslim.conf"
[ -f "$CONF" ] || { echo "ERROR: appslim.conf not found under $TARGET" >&2; exit 1; }

if ! grep -q '^com\.tencent\.weread\.eink \* com\.tencent\.weread\.reader\.segment\.aidl\.SegmentService' "$CONF"; then
    echo "mini-v4-appslim: already applied"
    exit 0
fi

sed -i 's|^com\.tencent\.weread\.eink \* com\.tencent\.weread\.reader\.segment\.aidl\.SegmentService|# &  # v4.3: keep SegmentService enabled for underline reviews|' "$CONF"
echo "mini-v4-appslim: applied"
