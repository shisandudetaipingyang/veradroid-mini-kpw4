#!/bin/sh
# 幂等补丁：下滑面板永不卡住（vinput.c 立即发 PANEL+SWALLOW、epd.c 解冻/清滞留、action.sh 自动清理陈旧 act.panel 并自愈）。
# 用法：sh patch-panel-never-stuck.sh <VeraDroid 源码根目录>
# 依赖 patch-weread-suite-v7.sh（缺失时自动先打）；退出码 0 表示成功或已应用。
# 日期：2026-12-08
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
DIFF="$HERE/panel-never-stuck.diff"

[ -f "$TARGET/input/vinput.c" ] || { echo "ERROR: missing $TARGET/input/vinput.c" >&2; exit 1; }
[ -f "$TARGET/display/epd.c" ] || { echo "ERROR: missing $TARGET/display/epd.c" >&2; exit 1; }
[ -f "$TARGET/host/legacy/boot/action.sh" ] || { echo "ERROR: missing $TARGET/host/legacy/boot/action.sh" >&2; exit 1; }
[ -f "$DIFF" ] || { echo "ERROR: missing $DIFF" >&2; exit 1; }

if ! grep -q 'idea_must_commit' "$TARGET/display/epd.c"; then
    sh "$HERE/patch-weread-suite-v7.sh" "$TARGET" || exit 1
fi

if grep -q 'epd_cmd("PANEL\\n")' "$TARGET/input/vinput.c" && grep -q 'strcmp(line, "PANEL")' "$TARGET/display/epd.c" && grep -q 'panel_heal' "$TARGET/host/legacy/boot/action.sh"; then
    echo "panel-never-stuck: already applied"
    exit 0
fi

patch -d "$TARGET" -p1 < "$DIFF" || exit 1
echo "panel-never-stuck: applied"
