#!/bin/sh
# 幂等补丁：为上游 display/epd.c 注入 NOBLACK（启动/进书零黑屏保护）与 COVER（书封面 16 灰高清提示）。
# 用法：sh patch-weread-v8-zero-blackscreen.sh <VeraDroid 源码根目录>
# 依赖 patch-panel-never-stuck.sh（缺失时自动先打）；退出码 0 表示成功或已应用。
# 日期：2026-12-08
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/weread-v8-zero-blackscreen.diff"

[ -f "$TARGET/display/epd.c" ] || { echo "ERROR: missing $TARGET/display/epd.c" >&2; exit 1; }
[ -f "$DIFF" ] || { echo "ERROR: missing $DIFF" >&2; exit 1; }

if ! grep -q 'strcmp(line, "PANEL")' "$TARGET/display/epd.c"; then
    sh "$HERE/patch-panel-never-stuck.sh" "$TARGET" || exit 1
fi

if grep -q 'noblack_until' "$TARGET/display/epd.c" && grep -q 'cover_crisp_pending' "$TARGET/display/epd.c"; then
    echo "weread-v8-zero-blackscreen: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF" || exit 1
echo "weread-v8-zero-blackscreen: applied"
