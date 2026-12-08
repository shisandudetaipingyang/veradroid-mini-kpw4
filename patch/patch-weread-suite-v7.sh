#!/bin/sh
# 幂等补丁：为上游 display/epd.c 注入 IDEA 必达不丢帧与 EXITBOOK/TAB/CHAP 零卡顿快通道。
# 用法：sh patch-weread-suite-v7.sh <VeraDroid 源码根目录>
# 依赖 patch-weread-ui-instant.sh（缺失时自动先打）；退出码 0 表示成功或已应用。
# 日期：2026-12-08
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/weread-suite-v7.diff"

[ -f "$TARGET/display/epd.c" ] || { echo "ERROR: missing $TARGET/display/epd.c" >&2; exit 1; }
[ -f "$DIFF" ] || { echo "ERROR: missing $DIFF" >&2; exit 1; }

if ! grep -q 'tap_instant_until' "$TARGET/display/epd.c"; then
    sh "$HERE/patch-weread-ui-instant.sh" "$TARGET" || exit 1
fi

if grep -q 'idea_must_commit' "$TARGET/display/epd.c"; then
    echo "weread-suite-v7: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF" || exit 1
echo "weread-suite-v7: applied"
