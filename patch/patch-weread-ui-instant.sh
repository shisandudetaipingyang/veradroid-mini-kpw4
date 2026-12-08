#!/bin/sh
# 幂等补丁：为上游 display/epd.c 与 input/vinput.c 注入 TAP <x> <y> 零卡顿快通道与 BOOK <id> 瞬开提示。
# 用法：sh patch-weread-ui-instant.sh <VeraDroid 源码根目录>
# 退出码：0 成功或已应用；非 0 缺少目标文件或补丁失败。
# 日期：2026-12-08
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/weread-ui-instant.diff"

[ -f "$TARGET/display/epd.c" ] || { echo "ERROR: missing $TARGET/display/epd.c" >&2; exit 1; }
[ -f "$TARGET/input/vinput.c" ] || { echo "ERROR: missing $TARGET/input/vinput.c" >&2; exit 1; }
[ -f "$DIFF" ] || { echo "ERROR: missing $DIFF" >&2; exit 1; }

if grep -q 'tap_instant_until' "$TARGET/display/epd.c" && grep -q 'TAP %d %d' "$TARGET/input/vinput.c"; then
    echo "weread-ui-instant: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF" || exit 1
echo "weread-ui-instant: applied"
