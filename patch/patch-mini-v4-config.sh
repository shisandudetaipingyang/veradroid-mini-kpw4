#!/bin/sh
# Idempotent patcher for VeraDroid Mini v4.3 mini-config.conf:
# crisp 16-gray balanced display (KFB_SMOOTH=2 + KFB_DARKEN=1 + KFB_CONTRAST=1.4),
# and disable background AOT during reading (use manual "充电优化" instead).
# Usage: sh patch-mini-v4-config.sh <veradroid-mini-dir>
set -eu

TARGET=${1:-.}
CONF="$TARGET/host/boot/mini-config.conf"
[ -f "$CONF" ] || CONF="$TARGET/boot/mini-config.conf"
[ -f "$CONF" ] || { echo "ERROR: mini-config.conf not found under $TARGET" >&2; exit 1; }

if grep -q '^KFB_SMOOTH=2$' "$CONF" && grep -q '^KFB_DARKEN=1$' "$CONF" && \
   grep -q '^APP_COMPILE=off$' "$CONF" && grep -q '^WEREAD_AUTO_AOT=0$' "$CONF" && \
   grep -q '^READAHEAD_KB=64$' "$CONF" && grep -q '^LOOP_READAHEAD_KB=32$' "$CONF" && \
   grep -q '^G_EDGE_SENS=0$' "$CONF"; then
    echo "mini-v4-config: already applied"
    exit 0
fi

sed -i \
    -e 's/^KFB_SMOOTH=.*/KFB_SMOOTH=2/' \
    -e 's/^KFB_CONTRAST=.*/KFB_CONTRAST=1.4/' \
    -e 's/^KFB_FLASH=.*/KFB_FLASH=10/' \
    "$CONF"

for kv in "KFB_DARKEN=1" "APP_COMPILE=off" "WEREAD_AUTO_AOT=0" "READAHEAD_KB=64" "LOOP_READAHEAD_KB=32" "G_EDGE_SENS=0"; do
    k=${kv%%=*}
    if grep -q "^${k}=" "$CONF"; then
        sed -i "s|^${k}=.*|${kv}|" "$CONF"
    else
        printf '%s\n' "$kv" >> "$CONF"
    fi
done

grep -q '^KFB_SMOOTH=2$' "$CONF" || { echo "ERROR: KFB_SMOOTH=2 not set in $CONF" >&2; exit 1; }
echo "mini-v4-config: applied"
