#!/bin/sh
# VeraDroid Mini 充电优化：专用于插电时一次性完成微信读书 speed-profile AOT 编译，避免看书时抢占单核 CPU。
# 用法：由书库入口「充电优化」调用，也可在 SSH 下直接执行。
set -u

VD=${VD:-/mnt/base-us/veradroid-mini}
SYS=/mnt/base-us/system/veradroid-mini
W=/dev/shm/veradroid-mini
PKG=com.tencent.weread.eink
FBINK=$VD/bin/fbink

ui_msg() {
    _um_txt=$1
    if [ -x "$FBINK" ]; then
        "$FBINK" -q -c -f -B WHITE -F BLACK -y 8 -h -m "$_um_txt" >/dev/null 2>&1 && return 0
    fi
    eips -c >/dev/null 2>&1 || true
    eips 2 10 "$2" >/dev/null 2>&1 || true
    return 0
}

is_charging() {
    for _s in /sys/class/power_supply/*/status; do
        [ -r "$_s" ] || continue
        case "$(cat "$_s" 2>/dev/null)" in
            Charging|Full) return 0 ;;
        esac
    done
    if command -v lipc-get-prop >/dev/null 2>&1; then
        [ "$(lipc-get-prop com.lab126.powerd isCharging 2>/dev/null)" = 1 ] && return 0
    fi
    return 1
}

if ! is_charging; then
    ui_msg "请先插上充电器，再点击「充电优化」。" "Please connect charger first."
    sleep 4
    exit 0
fi

ui_msg "优化中，切勿拔线（正在准备系统，约 1-2 分钟）..." "Optimizing... Do NOT unplug!"
if command -v lipc-set-prop >/dev/null 2>&1; then
    lipc-set-prop com.lab126.powerd preventScreenSaver 1 >/dev/null 2>&1 || true
fi

# 若 Android 尚未启动，以 SINGLE_APP=none 干净拉起容器，避免微信读书自身抢占编译内存
if [ ! -f "$W/pid" ] || ! kill -0 "$(cat "$W/pid" 2>/dev/null)" 2>/dev/null; then
    SINGLE_APP=none sh "$VD/boot/veradroid.sh" none </dev/null >/tmp/vd-charge-opt.log 2>&1 &
fi

_i=0
_booted=0
while [ "$_i" -lt 90 ]; do
    if [ -f "$W/booted" ] && [ "$(sh "$VD/boot/ashell.sh" getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')" = 1 ]; then
        _booted=1
        break
    fi
    sleep 2
    _i=$((_i + 1))
done

if [ "$_booted" != 1 ]; then
    ui_msg "优化未能启动：Android 启动超时，请重试。" "Optimization failed: boot timeout."
    sh "$VD/boot/stop.sh" >/dev/null 2>&1 || true
    sleep 4
    exit 1
fi

ui_msg "优化中，切勿拔线（正在加速微信读书，约 3-6 分钟）..." "Optimizing WeRead (3-6 min)... Do NOT unplug!"
sh "$VD/boot/ashell.sh" am force-stop "$PKG" >/dev/null 2>&1 || true
sleep 2

_rc=1
if sh "$VD/boot/ashell.sh" "nice -n 5 cmd package compile -m speed-profile -f $PKG" >/tmp/vd-charge-aot.log 2>&1; then
    _chk=$(sh "$VD/boot/ashell.sh" "dumpsys package $PKG | grep 'compilation_filter=' || true" 2>/dev/null || true)
    case "$_chk" in
        *compilation_filter=speed-profile*) _rc=0 ;;
    esac
fi

sh "$VD/boot/stop.sh" >/dev/null 2>&1 || true
if command -v lipc-set-prop >/dev/null 2>&1; then
    lipc-set-prop com.lab126.powerd preventScreenSaver 0 >/dev/null 2>&1 || true
fi

if [ "$_rc" = 0 ]; then
    ui_msg "充电优化完成！现在可以拔线并打开 VeraDroid Mini。" "Optimization complete! Safe to unplug."
else
    ui_msg "充电优化未完成，请保持插电后重试。" "Optimization incomplete, please retry."
fi
sleep 5
exit 0
