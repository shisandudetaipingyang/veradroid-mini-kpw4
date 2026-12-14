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
         host/boot/lib/memory.sh host/boot/lib/settings.sh host/boot/lib/lifeline.sh host/boot/lib/safety.sh src/v62/pack-v62-overlay.sh; do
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
   grep -qx 'READAHEAD_KB=64' "$boot/mini-config.conf" &&
   grep -qx 'LOOP_READAHEAD_KB=32' "$boot/mini-config.conf" &&
   grep -qx 'BOOST_MS=2000' "$boot/mini-config.conf"; then
    ok "Mini packer defaults, 64/32 KiB read-ahead and 2000 ms boost"
else
    fail "Mini packer defaults or boost"
fi

# 502 MB PW4 working-set budget guardrail (prevents major-fault thrashing & ANR regressions)
if ( . "$boot/mini-config.conf"
     [ "${PW4_KEEP_FRAMEWORK:-1}" = 0 ] &&
     [ "${READAHEAD_KB:-999}" -le 64 ] &&
     [ "${LOOP_READAHEAD_KB:-999}" -le 32 ] ) &&
   grep -Fq 'echo 20 > "$_sap_cg/memory.swappiness"' "$boot/lib/memory.sh" &&
   grep -Fq '$2 < 53248' "$boot/lib/memory.sh" &&
   grep -Fq 'CACHE_DEDUP_S:-60' "$boot/lib/memory.sh"; then
    ok "PW4 502 MB memory/IO coupling budget guardrails intact"
else
    fail "PW4 502 MB memory/IO budget guardrail violated"
fi

if grep -Fq -- '-i 1000 --touch-ts "$X/touch_ts"' "$boot/veradroid.sh" &&
   grep -Fq -- '-i 1000 --touch-ts "$X/touch_ts"' "$boot/lib/watchdog.sh"; then
    ok "vdmemd uses 1000 ms cadence and Mini touch_ts path"
else
    fail "vdmemd interval or touch_ts wiring"
fi

if ( . "$boot/mini-config.conf" && [ "$KFB_HWC:$KFB_HZ" = 1:15 ] ); then
    ok "Mini uses the 15 Hz HWC preset"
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

if ( MODEL_SUB=pw4; . "$boot/lib/settings.sh"; . "$boot/mini-config.conf"; lowmem() { return 0; }
     [ "$(kindle_ui_mode)" = stop ] && [ "$(PW4_KEEP_FRAMEWORK=1 kindle_ui_mode)" = keep ] &&
     [ "$(PW4_KEEP_FRAMEWORK=1 KINDLE_UI=stop kindle_ui_mode)" = stop ] ) &&
    awk '/^input_stop$/ {input=NR} /^display_stop$/ {display=NR}
         /^freezer_cleanup$/ {freezer=NR} /^zram_restore$/ {mem=NR}
         /^    framework_start$/ {ui=NR} /^sys_holders_kill$/ {holders=NR}
         /^storage_umount \|\| _stop_rc=1$/ {storage=NR} /userstore_check stop/ {check=NR}
         /usbrelease_guard/ {usb=NR}
         /^[[:space:]]*sync([[:space:]]|$)/ {dup=1}
         END {exit !(!dup && input && input<display && display<freezer && freezer<mem &&
             mem<ui && ui<holders && holders<storage && storage<check && check<usb)}' "$boot/stop.sh"; then
    ok "PW4 stops framework by default (opt-in warm), full Android teardown, storage and USB checks"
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

if ! usbrelease_is_vd_cmd "volumd /mnt/us/veradroid-mini" &&
   ! usbrelease_is_vd_cmd veradroid-mini /usr/sbin/volumd &&
   [ "$(usbrel_parse_count 'usb_holders=17 killed=0')" = 17 ] &&
   ! usbrel_parse_count 'usb_holders=bad killed=0' &&
   ! usbrel_parse_count 'usb_holders=1 killed=1'; then
    ok "USB fallback protects Kindle services and rejects bad native counts"
else fail "USB holder accounting"; fi

if awk '/^echo .*starting\/pid/ {lock=NR}
        /^exec >>\/tmp\/veradroid-mini-stop.log/ && lock {detach=NR}
        /stop.sh" --stale/ {stale=NR}
        /^storage_mount / && stale {mount=NR}
        /rm -f .*settings.app.*appprof.pkg/ {if (!lock) bad=1; clear=NR}
        /previous stop.sh still running/ {if (/kill -9/) bad=1; timeout=NR}
        END {exit !(timeout && detach>lock && stale>detach && mount>stale && clear>mount && !bad)}' "$boot/veradroid.sh" &&
   ! grep -E '^[[:space:]]*local |^[[:space:]]*sed -i ' "$boot"/lib/*.sh; then
    ok "start preserves running profiles and allows slow stop to finish"
else fail "start/stop lifecycle or nonportable shell"; fi

if awk '/for b in .*v4-stage\/veradroid-input/ {stage=NR}
        /sh .*test-mini-antibrick.sh/ {gate=NR}
        /^cmp .*veradroid-input/ {verify=NR}
        /^cp .*OUT_V62/ {publish=NR}
        END {exit !(stage && gate>stage && verify>gate && publish>verify)}' "$HERE/src/v62/pack-v62-overlay.sh"; then
    ok "check shipped input binary and gate before publishing"
else fail "packer validation"; fi

if awk '/case VDA_FP_IOC_DISABLE:/ {d=1}
        /case VDA_FP_IOC_HEARTBEAT:/ {d=0}
        d && /fp_work_pending = false/ {cancel++}
        d && /del_timer\(/ {removed++}
        d && /spin_unlock_irqrestore/ && removed!=cancel {bad=1}
        /!timer_pending/ {rearm=1}
        END {exit !(cancel==2 && removed==2 && rearm && !bad)}' "$HERE/src/v62/kernel/vda_epdc_fastpath.c"; then
    ok "fastpath cancels queued work and respects timer rearm"
else fail "fastpath disable"; fi

if grep -q 'timeout_ms / 1000u' "$HERE/src/v62/bridge/epdc_bridge.c" &&
   grep -q 'timeout_ms % 1000u' "$HERE/src/v62/bridge/epdc_bridge.c" &&
   grep -q 'VDA_PANEL_HEIGHT > finfo.smem_len' "$HERE/src/v62/bridge/epdc_bridge.c" &&
   grep -q 'read_exact(&mut data)' "$HERE/src/v62/rust-daemon/src/main.rs"; then
    ok "millisecond timeout, framebuffer bounds and bounded probe"
else fail "bridge and probe bounds"; fi

if ! grep -q 'va_arg(ap, void' "$HERE/src/vdshim/vdshim_v4.c" &&
   grep -q "return n == 1 && ch == '1'" "$HERE/src/vdshim/vdshim_v4.c"; then
    ok "shim forwards optional ABI words and defaults unreadable fastio to off"
else fail "shim ABI or fastio"; fi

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
