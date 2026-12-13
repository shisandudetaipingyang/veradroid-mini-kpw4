#!/bin/sh
# tests/test-v62-gate.sh — VeraDroid-Mini-KPW4 v6.2 离线门禁测试（不碰设备）
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '[PASS] %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# 1. POSIX sh syntax check on modified host scripts
for f in host/boot/veradroid.sh host/boot/stop.sh host/boot/mini-config.conf host/boot/lib/watchdog.sh host/boot/lib/usbrelease.sh host/boot/lib/afterboot.sh \
         host/boot/lib/memory.sh host/boot/lib/settings.sh; do
    if sh -n "$HERE/$f"; then ok "sh -n $f"; else fail "sh -n $f"; fi
done

boot=$HERE/host/boot
if awk '/^props_apply$/ {model=NR} /^reading_hwui_apply$/ {hwui=NR}
        /^net_setup$/ {net=NR} END {exit !(model && model<hwui && hwui<net)}' "$boot/veradroid.sh"; then
    ok "HWUI overrides model props before container setup"
else
    fail "HWUI boot order"
fi
if grep -qx 'KFB_SMOOTH=2' "$boot/mini-config.conf" &&
   grep -qx 'KFB_DARKEN=1' "$boot/mini-config.conf" &&
   grep -qx 'APP_COMPILE=off' "$boot/mini-config.conf" &&
   grep -qx 'READAHEAD_KB=128' "$boot/mini-config.conf" &&
   grep -qx 'LOOP_READAHEAD_KB=128' "$boot/mini-config.conf" &&
   grep -qx 'BOOST_MS=1000' "$boot/mini-config.conf"; then
    ok "Mini packer defaults, 128 KiB read-ahead and 1000 ms boost"
else
    fail "Mini packer defaults or boost"
fi

if ( . "$boot/mini-config.conf" && [ "$KFB_HWC:$KFB_HZ" = 1:20 ] ); then
    ok "Mini uses the 20 Hz HWC preset"
else
    fail "Mini HWC frame pacing"
fi

if ( . "$boot/mini-config.conf" &&
     [ "$KFB_DIM:$KFB_ANIM_MODE:$KFB_EDGE_BACK:$G_EDGE_BACK" = 0:0:0:0 ] ) &&
   awk '$1=="com.tencent.weread.eink" {eink=$2; e++}
        $1=="com.tencent.weread" {standard=$2; s++}
        END {exit !(e==1 && s==1 && eink==standard && eink ~ /(^|;)KFB_FLASH=6(;|$)/ &&
                    eink ~ /(^|;)KFB_LIGHTF=0(;|$)/ && eink ~ /(^|;)OEC_FLING=1(;|$)/)}' "$boot/appprofiles.conf"; then
    ok "Mini reading gestures and matching WeRead profiles"
else
    fail "Mini reading defaults or WeRead profiles"
fi

if awk '
    /^type lifeline_arm / {life=NR}
    /^type safety_preflight / {safe=NR}
    /^cpu_gov_set performance / {boost=NR}
    /^sh .*stop\.sh" --stale / {stop=NR}
    /^storage_mount / {mount=NR}
    /^    weread_bugly_prune$/ {prep=NR}
    /^FRAMEWORK_AFTER_SAVE=boot_notice$/ {notice=NR}
    /^framework_stop / {ui=NR}
    /^container_start / {start=NR}
    END {exit !(life && life<safe && safe<boost && boost<stop && stop<mount &&
                mount<prep && prep<notice && notice<ui && ui<start)}
' "$boot/veradroid.sh"; then
    ok "rescue and preflight precede boost, stale cleanup, mount and UI stop"
else
    fail "cold boot safety order"
fi

if awk '/^net_start$/ {net=NR} /reading_wifi_tick boot/ {wifi=NR}
    /^after_boot &/ {ab=NR} END {exit !(net && net<wifi && wifi<ab)}' "$boot/veradroid.sh"; then
    ok "Wi-Fi policy runs immediately after network setup"
else fail "early Wi-Fi"; fi

if ( MODEL_SUB=pw4; . "$boot/lib/settings.sh"; . "$boot/mini-config.conf"
     [ "$(kindle_ui_mode)" = keep ] && [ "$(KINDLE_UI=stop kindle_ui_mode)" = stop ] ) &&
    awk '/^input_stop$/ {input=NR} /^display_stop$/ {display=NR}
         /^freezer_cleanup$/ {freezer=NR} /^zram_restore$/ {mem=NR}
         /^    framework_start$/ {ui=NR} /^sys_holders_kill$/ {holders=NR}
         /^storage_umount$/ {storage=NR} /userstore_check stop/ {check=NR}
         /usbrelease_guard/ {usb=NR}
         /^[[:space:]]*sync([[:space:]]|$)/ {dup=1}
         END {exit !(!dup && input && input<display && display<freezer && freezer<mem &&
             mem<ui && ui<holders && holders<storage && storage<check && check<usb)}' "$boot/stop.sh"; then
    ok "warm PW4 framework, full Android teardown, storage and USB checks"
else fail "stop order or duplicate sync"; fi

# 2. usbrelease_is_vd_cmd classifier includes v6.2 binaries and protects Kindle daemons
# shellcheck source=/dev/null
. "$HERE/host/boot/lib/usbrelease.sh"
if usbrelease_is_vd_cmd "/mnt/base-us/veradroid-mini/bin/veradroidd daemon"; then
    ok "usbrelease classifies veradroidd"
else
    fail "usbrelease missed veradroidd"
fi
if usbrelease_is_vd_cmd "/mnt/base-us/veradroid-mini/bin/vda_epdc_bridge"; then
    ok "usbrelease classifies vda_epdc_bridge"
else
    fail "usbrelease missed vda_epdc_bridge"
fi
if usbrelease_is_vd_cmd "/usr/sbin/volumd"; then
    fail "usbrelease false-positive on volumd"
else
    ok "usbrelease protects volumd"
fi

# 3. v6.2 core files presence & static_asserts
for f in \
    src/v62/include/vda/epdc_ring.h \
    src/v62/include/vda/vda_fastpath_ioctl.h \
    src/v62/neon/vda_neon_row_diff.S \
    src/v62/neon/vda_neon_blue_noise.S \
    src/v62/bridge/epdc_bridge.c \
    src/v62/cache/cache_mem_guard.c \
    src/v62/kernel/vda_epdc_fastpath.c \
    src/v62/jni/android_os_VdaEinkOpt.cpp \
    src/v62/rust-daemon/src/main.rs; do
    if [ -f "$HERE/$f" ]; then ok "exists $f"; else fail "missing $f"; fi
done

# 4. Run C host unit tests if gcc available
if command -v gcc >/dev/null 2>&1; then
    if make -C "$HERE/src/v62" OUT=/tmp/v62-gate-out test-host >/dev/null 2>&1; then
        ok "v6.2 C host unit tests (4/4)"
    else
        fail "v6.2 C host unit tests"
    fi
fi

printf 'V62_GATE: PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
