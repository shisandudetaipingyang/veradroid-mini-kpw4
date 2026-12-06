#!/bin/sh
# Idempotent patcher to set WeRead profile to fast dark DU4 mode (KFB_SMOOTH=5 + KFB_DARKEN=1 + KFB_CONTRAST=1.5 + KFB_FLASH=8).
# Usage: sh patch-mini-v4-appprof.sh <veradroid-dir>
set -eu

TARGET=${1:-.}
CONF="$TARGET/host/boot/appprofiles.conf"
[ -f "$CONF" ] || CONF="$TARGET/boot/appprofiles.conf"
[ -f "$CONF" ] || { echo "ERROR: appprofiles.conf not found under $TARGET" >&2; exit 1; }

if grep -q '^com\.tencent\.weread\.eink KFB_SMOOTH=5;KFB_FLASH=8;KFB_DARKEN=1;KFB_CONTRAST=1\.5;' "$CONF" && \
   grep -q '^com\.tencent\.weread KFB_SMOOTH=5;KFB_FLASH=8;KFB_DARKEN=1;KFB_CONTRAST=1\.5;' "$CONF"; then
    echo "mini-v4-appprof: already applied"
    exit 0
fi

sed -i \
    -e 's|^com\.tencent\.weread\.eink [^#]*|com.tencent.weread.eink KFB_SMOOTH=5;KFB_FLASH=8;KFB_DARKEN=1;KFB_CONTRAST=1.5;OEC_TOAST=1;OEC_DLGBORDER=1;OEC_SMOOTH=1      |' \
    -e 's|^com\.tencent\.weread [^#]*|com.tencent.weread KFB_SMOOTH=5;KFB_FLASH=8;KFB_DARKEN=1;KFB_CONTRAST=1.5;OEC_TOAST=1;OEC_DLGBORDER=1;OEC_SMOOTH=1           |' \
    "$CONF"
echo "mini-v4-appprof: applied"
