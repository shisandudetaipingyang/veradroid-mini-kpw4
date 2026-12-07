#!/bin/sh
# bench-coldboot.sh - Offline POSIX sh benchmark for KPW4 cold-boot script dispatch.
# Compares pre-fix vs post-fix single_app_boot() (mocking adb_sh with 50ms IPC latency)
# and pre-fix vs post-fix heap_fix() build.prop rewriting.
# Usage: sh tests/bench-coldboot.sh [IPC_MS=50] [SPAWN_DELAY_MS=150] [RUNS=3]
# Output: key=value metrics + honest note separating script/IPC speedup from physical boot.
# Date: 2026-12-08

set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || exit 1
REPO=$(CDPATH= cd -- "$HERE/.." && pwd) || exit 1
AFTERBOOT_LIB=$REPO/host/boot/lib/afterboot.sh
MEMORY_LIB=$REPO/host/boot/lib/memory.sh

IPC_MS=${IPC_MS:-50}
SPAWN_DELAY_MS=${SPAWN_DELAY_MS:-150}
RUNS=${RUNS:-3}

TMPROOT=${TMPDIR:-/tmp}/vd-bench-coldboot.$$
mkdir -p "$TMPROOT" || exit 1
cleanup() { rm -rf "$TMPROOT"; }
trap cleanup 0
trap 'cleanup; exit 130' 1 2 15

now_ms() {
    awk 'BEGIN{srand()} {printf "%.0f\n", $1 * 1000}' /proc/uptime 2>/dev/null
}

sleep_ms() {
    if [ "${1:-0}" -le 0 ] 2>/dev/null; then
        return 0
    elif command -v usleep >/dev/null 2>&1; then
        usleep $(( $1 * 1000 )) 2>/dev/null || sleep 1
    else
        _sm_s=$(awk -v m="$1" 'BEGIN{printf "%.3f", m/1000}')
        sleep "$_sm_s" 2>/dev/null || sleep 1
    fi
}

# Mock adb_sh with realistic IPC latency (default 50ms) and simulated app spawn timer.
# Tracks call count in $MOCK_COUNT_FILE and command log in $MOCK_LOG_FILE.
mock_adb_sh() {
    _cmd=$*
    _c=$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)
    printf '%d\n' $(( _c + 1 )) > "$MOCK_COUNT_FILE"
    printf '%s\n' "$_cmd" >> "$MOCK_LOG_FILE"
    sleep_ms "$IPC_MS"

    _now=$(now_ms)
    _launch_t=$(cat "$MOCK_LAUNCH_FILE" 2>/dev/null || echo 0)
    _up=0
    if [ "$_launch_t" -gt 0 ] 2>/dev/null && [ $(( _now - _launch_t )) -ge "$SPAWN_DELAY_MS" ]; then
        _up=1
    fi

    # Handle batched pre-launch + launch command (post-fix)
    case "$_cmd" in
        *"__SA_ALREADY__"*)
            if [ "$_up" = 1 ]; then
                echo "__SA_ALREADY__"
                return 0
            fi
            # Record monkey launch time right after IPC entry
            now_ms > "$MOCK_LAUNCH_FILE"
            # Immediate pidof check right after monkey: app needs SPAWN_DELAY_MS to appear
            if [ "$SPAWN_DELAY_MS" -le 0 ]; then
                echo "__SA_UP__"
            fi
            return 0 ;;
    esac

    # Handle individual pre-fix commands
    case "$_cmd" in
        "pidof "*)
            [ "$_up" = 1 ] && { echo "4321"; return 0; }
            return 1 ;;
        "monkey -p "*)
            now_ms > "$MOCK_LAUNCH_FILE"
            return 0 ;;
        *)
            return 0 ;;
    esac
}

# Exact pre-fix single_app_boot() logic (before batching & adaptive backoff)
single_app_boot_prefix() {
    if ! pkg_installed "$SINGLE_APP"; then
        adb_sh 'am start -n com.veradroid.mini/.KioskActivity' >/dev/null 2>&1 || true
        return 0
    fi
    single_app_cache_prune
    weread_xlog_tmpfs
    [ "$SINGLE_APP" = "com.tencent.weread.eink" ] && adb_sh 'dumpsys package com.tencent.weread.eink 2>/dev/null | awk "/disabledComponents:/{f=1;next} f && /:/{f=0} f && /SegmentService/{ok=1;exit} END{exit !ok}" && pm enable com.tencent.weread.eink/com.tencent.weread.reader.segment.aidl.SegmentService >/dev/null 2>&1 || true'
    if [ "${SINGLE_APP_AUDIO:-1}" != 1 ]; then
        adb_sh 'stop audioserver; stop mediaserver; stop drmserver' >/dev/null 2>&1 || true
    fi
    _sa_up=0
    if adb_sh "pidof $SINGLE_APP" >/dev/null 2>&1; then
        _sa_up=1
    else
        adb_sh "monkey -p $SINGLE_APP -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1 || true
        _sa_w=0
        while [ $_sa_w -lt 8 ]; do
            if adb_sh "pidof $SINGLE_APP" >/dev/null 2>&1; then
                _sa_up=1
                break
            fi
            sleep 1; _sa_w=$((_sa_w + 1))
        done
    fi
    if [ ! -f "$SYS/data/.vd-media-disabled" ] && pkg_installed com.android.providers.media; then
        adb_sh 'pm disable-user --user 0 com.android.providers.media >/dev/null 2>&1'
        : > "$SYS/data/.vd-media-disabled" 2>/dev/null || true
    fi
    adb_sh 'am force-stop com.android.defcontainer >/dev/null 2>&1'
    : > "$W/single_app.started" 2>/dev/null || true
    return 0
}

# Set up isolated mock environment
setup_env() {
    _d=$TMPROOT/run-$1
    rm -rf "$_d"
    mkdir -p "$_d/sys/data/system" "$_d/sys/data/data/com.tencent.weread.eink/cache" \
             "$_d/w" "$_d/vd/boot/lib" "$_d/vd/state" "$_d/r/system"
    printf 'com.tencent.weread.eink 10042 0 /data/data/com.tencent.weread.eink default 3003\n' > "$_d/sys/data/system/packages.list"
    printf 'com.android.providers.media 10010 0 /data/data/com.android.providers.media default 3003\n' >> "$_d/sys/data/system/packages.list"
    SYS=$_d/sys
    W=$_d/w
    VD=$_d/vd
    R=$_d/r
    LOG=$_d/bench.log
    SINGLE_APP=com.tencent.weread.eink
    SINGLE_APP_AUDIO=0
    MOCK_COUNT_FILE=$_d/ipc.count
    MOCK_LOG_FILE=$_d/ipc.log
    MOCK_LAUNCH_FILE=$_d/launch.ts
    printf '0\n' > "$MOCK_COUNT_FILE"
    printf '0\n' > "$MOCK_LAUNCH_FILE"
    : > "$MOCK_LOG_FILE"
    : > "$LOG"
}

t() { printf '%s\n' "$*" >> "$LOG"; }
single_app_active() { return 0; }
single_app_protect() { return 0; }

# Source the real post-fix libraries, then override adb_sh and host mount helper
. "$AFTERBOOT_LIB"
. "$MEMORY_LIB"
adb_sh() { mock_adb_sh "$@"; }
weread_xlog_tmpfs() { return 0; }

# ---- Benchmark 1: single_app_boot() pre-fix vs post-fix ----
pre_total_ms=0
pre_total_ipc=0
post_total_ms=0
post_total_ipc=0

i=1
while [ "$i" -le "$RUNS" ]; do
    setup_env "pre-$i"
    t0=$(now_ms)
    single_app_boot_prefix
    t1=$(now_ms)
    pre_total_ms=$(( pre_total_ms + t1 - t0 ))
    pre_total_ipc=$(( pre_total_ipc + $(cat "$MOCK_COUNT_FILE") ))

    setup_env "post-$i"
    t0=$(now_ms)
    single_app_boot
    t1=$(now_ms)
    post_total_ms=$(( post_total_ms + t1 - t0 ))
    post_total_ipc=$(( post_total_ipc + $(cat "$MOCK_COUNT_FILE") ))
    i=$(( i + 1 ))
done

# Functional invariant checks on the last post-fix run
FAIL=0
check() {
    if eval "$1"; then
        echo "ok - $2"
    else
        echo "not ok - $2" >&2
        FAIL=$(( FAIL + 1 ))
    fi
}
check '[ -f "$W/single_app.started" ]' "post-fix created single_app.started"
check '[ -f "$SYS/data/.vd-media-disabled" ]' "post-fix marked .vd-media-disabled"
check 'grep -q "SegmentService" "$MOCK_LOG_FILE"' "post-fix preserved SegmentService check"
check 'grep -q "monkey -p com.tencent.weread.eink" "$MOCK_LOG_FILE"' "post-fix dispatched monkey launch"
check 'grep -q "am force-stop com.android.defcontainer" "$MOCK_LOG_FILE"' "post-fix reclaimed defcontainer"
check '! grep -q "am force-stop com.veradroid.ime" "$MOCK_LOG_FILE"' "post-fix kept VeraIME warm on 512MB"

pre_avg_ms=$(( pre_total_ms / RUNS ))
post_avg_ms=$(( post_total_ms / RUNS ))
pre_avg_ipc=$(( pre_total_ipc / RUNS ))
post_avg_ipc=$(( post_total_ipc / RUNS ))
saved_ms=$(( pre_avg_ms - post_avg_ms ))
speedup=$(awk -v a="$pre_avg_ms" -v b="$post_avg_ms" 'BEGIN{if (b>0) printf "%.2f", a/b; else print "inf"}')

# ---- Benchmark 2: heap_fix() build.prop rewrite (pre-fix 22x grep+sed vs post-fix 1x awk) ----
make_build_prop() {
    cat > "$1" <<'EOF'
ro.product.model=VeraDroid
ro.product.brand=VeraDroid
ro.product.manufacturer=VeraDroid
dalvik.vm.heapstartsize=8m
dalvik.vm.heapgrowthlimit=128m
dalvik.vm.heapsize=256m
dalvik.vm.heapminfree=512k
dalvik.vm.heapmaxfree=2m
dalvik.vm.dex2oat-Xmx=64m
dalvik.vm.dex2oat-threads=2
dalvik.vm.image-dex2oat-threads=2
dalvik.vm.heaptargetutilization=0.75
ro.config.low_ram=false
ro.hwui.texture_cache_size=48
ro.hwui.layer_cache_size=32
EOF
}

heap_fix_prefix_bench() {
    f=$1
    _bp_prop() {
        if grep -q "^$1=" "$f"; then
            sed -i "s|^$1=.*|$1=$2|" "$f"
        else
            echo "$1=$2" >> "$f"
        fi
    }
    _bp_prop dalvik.vm.heapstartsize 24m
    _bp_prop dalvik.vm.heapgrowthlimit 128m
    _bp_prop dalvik.vm.heapsize 192m
    _bp_prop dalvik.vm.heapminfree 2m
    _bp_prop dalvik.vm.heapmaxfree 8m
    _bp_prop dalvik.vm.dex2oat-Xmx 128m
    _bp_prop dalvik.vm.dex2oat-threads 1
    _bp_prop dalvik.vm.image-dex2oat-threads 1
    _bp_prop dalvik.vm.isa.arm.variant cortex-a9
    _bp_prop dalvik.vm.isa.arm.features default
    _bp_prop dalvik.vm.heaptargetutilization 0.75
    _bp_prop ro.config.low_ram true
    _bp_prop ro.config.max_starting_bg 2
    _bp_prop ro.sys.fw.bg_apps_limit 2
    _bp_prop persist.sys.strictmode.disable true
    _bp_prop pm.dexopt.first-boot verify-at-runtime
    _bp_prop ro.logd.size 16K
    _bp_prop debug.sf.nobootanimation 1
    _bp_prop dalvik.vm.jitmaxsize 8m
    _bp_prop ro.hwui.texture_cache_size 12
    _bp_prop ro.hwui.layer_cache_size 8
    _bp_prop dalvik.vm.usejit true
    _bp_prop dalvik.vm.usejitprofiles true
    _bp_prop dalvik.vm.jitthreshold 1500
    _bp_prop ro.hwui.r_buffer_cache_size 2
    _bp_prop ro.hwui.path_cache_size 4
    _bp_prop ro.hwui.gradient_cache_size 1
    _bp_prop ro.hwui.drop_shadow_cache_size 2
    _bp_prop persist.sys.scrollingcache 3
}

# Simulate 512MB KPW4 /proc/meminfo for heap_fix() by overriding awk only if needed?
# Better: test on host directly; on WSL MemTotal > 700000, so test single-pass awk directly on build.prop
# and also verify heap_fix() runs cleanly.
BP_ITER=10
t0=$(now_ms)
j=1
while [ "$j" -le "$BP_ITER" ]; do
    make_build_prop "$TMPROOT/bp.pre"
    heap_fix_prefix_bench "$TMPROOT/bp.pre"
    j=$(( j + 1 ))
done
t1=$(now_ms)
bp_pre_ms=$(( (t1 - t0) / BP_ITER ))

setup_env "heapfix"
printf 'pw4\n' > "$SYS/model"
t0=$(now_ms)
j=1
while [ "$j" -le "$BP_ITER" ]; do
    make_build_prop "$R/system/build.prop"
    heap_fix
    j=$(( j + 1 ))
done
t1=$(now_ms)
bp_post_ms=$(( (t1 - t0) / BP_ITER ))

check 'grep -q "^ro\.logd\.size=16K$" "$R/system/build.prop"' "heap_fix wrote ro.logd.size=16K"
check 'grep -q "^dalvik\.vm\.usejit=true$" "$R/system/build.prop"' "heap_fix wrote dalvik.vm.usejit=true"
check 'grep -q "^ro\.product\.model=Kindle Paperwhite 4$" "$R/system/build.prop"' "model_prop_fix set KPW4 model"
check '[ "$post_avg_ms" -lt "$pre_avg_ms" ]' "post-fix single_app_boot dispatch faster than pre-fix"
check '[ "$post_avg_ipc" -lt "$pre_avg_ipc" ]' "post-fix reduced adb_sh IPC round-trips"

echo "ipc_latency_ms=$IPC_MS"
echo "spawn_delay_ms=$SPAWN_DELAY_MS"
echo "runs=$RUNS"
echo "single_app_boot_prefix_ms=$pre_avg_ms"
echo "single_app_boot_postfix_ms=$post_avg_ms"
echo "single_app_boot_saved_ms=$saved_ms"
echo "single_app_boot_speedup_x=$speedup"
echo "single_app_boot_prefix_ipc=$pre_avg_ipc"
echo "single_app_boot_postfix_ipc=$post_avg_ipc"
echo "buildprop_prefix_ms=$bp_pre_ms"
echo "buildprop_postfix_ms=$bp_post_ms"
echo "note=Measures software cold-boot script/IPC dispatch only; physical Android/eMMC kernel+Zygote+WeRead boot time requires real-device A/B."

[ "$FAIL" -eq 0 ]
