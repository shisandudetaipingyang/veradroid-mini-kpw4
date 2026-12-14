#!/bin/sh
# test-mini-antibrick.sh - offline POSIX sh unit tests for the Mini anti-brick
# payload (safety.sh, lifeline.sh, vdctl and the shipped boot scripts).
#
# Usage: sh test-mini-antibrick.sh
# No root, no Kindle, no Android needed: every path lives under a temp dir and
# is passed through VD / SYSTEM_IMG / SYS / LIFELINE_RUN.  POSIX sh only.

set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || {
    echo "test-mini-antibrick: ERROR: cannot locate the script directory" >&2
    exit 1
}
REPO=$(CDPATH= cd -- "$HERE/.." && pwd)
if [ -d "$HERE/host-stage/host" ]; then
    HOST=$HERE/host-stage/host
    HB=$HOST/bin
    SCRIPTS_DIR=$HERE
    V4_STAGE=$HERE/v4-stage
else
    HOST=$REPO/host
    HB=$REPO/src/mini-guard
    SCRIPTS_DIR=$REPO/scripts
    V4_STAGE=${V4_STAGE:-$REPO/v4-stage}
fi
SAFETY_LIB=$HOST/boot/lib/safety.sh
LIFELINE_LIB=$HOST/boot/lib/lifeline.sh

TMPROOT=${TMPDIR:-/tmp}/vd-mini-antibrick.$$
mkdir -p "$TMPROOT" || {
    echo "test-mini-antibrick: ERROR: cannot create $TMPROOT" >&2
    exit 1
}
cleanup() { rm -rf "$TMPROOT"; }
trap cleanup 0
trap 'cleanup; exit 130' 1 2 15

PASS=0
FAIL=0
ok() {
    PASS=$((PASS + 1))
    echo "ok $PASS - $1"
}
notok() {
    FAIL=$((FAIL + 1))
    echo "not ok $FAIL - $1"
}

# ---------------------------------------------------------------------------
# 1. sh -n on everything we ship (plus the pack/install/test tooling)
# ---------------------------------------------------------------------------
echo "# sh -n on shipped scripts"
for f in \
    "$SCRIPTS_DIR/pack-mini-v4-overlay.sh" \
    "$SCRIPTS_DIR/install-overlay.sh" \
    "$HERE/test-mini-antibrick.sh" \
    "$HB/vdctl" \
    "$HB/vdlifeline" \
    "$HB/vd-charge-opt.sh" \
    "$HOST/boot/stop.sh" \
    "$HOST/boot/lib/watchdog.sh" \
    "$HOST/boot/lib/safety.sh" \
    "$HOST/boot/lib/lifeline.sh" \
    "$HOST/boot/lib/memory.sh" \
    "$HOST/boot/lib/afterboot.sh" \
    "$HOST/boot/lib/settings.sh"; do
    _name=${f#"$REPO"/}
    if [ ! -f "$f" ]; then
        notok "sh -n $_name (missing)"
    elif sh -n "$f" 2>"$TMPROOT/sh-n.err"; then
        ok "sh -n $_name"
    else
        notok "sh -n $_name ($(tr '\n' ' ' <"$TMPROOT/sh-n.err"))"
    fi
done

# Source safety.sh with a fresh VD so every test starts from a clean state.
load_safety() {
    VD=$1
    unset SAFETY_DIR SAFE_FLAG FAIL_DB 2>/dev/null || true
    . "$SAFETY_LIB"
}

# ---------------------------------------------------------------------------
# 2. safety_preflight - missing image must refuse and count one failure
# ---------------------------------------------------------------------------
echo "# safety_preflight: missing system image"
d=$TMPROOT/preflight-missing
mkdir -p "$d" || notok "mkdir $d"
load_safety "$d"
SAFE_COOLDOWN=45
SYSTEM_IMG=$d/no-such.img
SYS=$d/no-sys
if safety_preflight >/dev/null 2>&1; then
    notok "missing image refused"
else
    ok "missing image refused"
fi
if [ -s "$d/boot-failures" ] && [ "$(cat "$d/boot-failures")" = 1 ]; then
    ok "missing image recorded failure 1"
else
    notok "missing image recorded failure 1"
fi

# ---------------------------------------------------------------------------
# 3. safety_preflight - safe-mode flag must refuse without counting
# ---------------------------------------------------------------------------
echo "# safety_preflight: safe-mode flag"
d=$TMPROOT/preflight-safemode
mkdir -p "$d" || notok "mkdir $d"
: >"$d/safe-mode"
load_safety "$d"
SYSTEM_IMG=$d/sys.img
SYS=$d/no-sys
if safety_preflight >/dev/null 2>&1; then
    notok "safe-mode refused"
else
    ok "safe-mode refused"
fi
if [ -e "$d/boot-failures" ]; then
    notok "safe-mode did not add a failure"
else
    ok "safe-mode did not add a failure"
fi

# ---------------------------------------------------------------------------
# 4. safety_preflight - cooldown must refuse without counting
# ---------------------------------------------------------------------------
echo "# safety_preflight: cooldown"
d=$TMPROOT/preflight-cooldown
mkdir -p "$d" || notok "mkdir $d"
date +%s >"$d/boot-fail-ts"
load_safety "$d"
SAFE_COOLDOWN=45
SYSTEM_IMG=$d/sys.img
SYS=$d/no-sys
if safety_preflight >/dev/null 2>&1; then
    notok "cooldown refused"
else
    ok "cooldown refused"
fi
if [ -e "$d/boot-failures" ]; then
    notok "cooldown did not add a failure"
else
    ok "cooldown did not add a failure"
fi

# ---------------------------------------------------------------------------
# 5. safety_preflight - a present image lets boot proceed
# ---------------------------------------------------------------------------
echo "# safety_preflight: healthy image"
d=$TMPROOT/preflight-ok
mkdir -p "$d" || notok "mkdir $d"
printf 'image\n' >"$d/sys.img"
load_safety "$d"
SYSTEM_IMG=$d/sys.img
SYS=$d/no-sys
if safety_preflight >/dev/null 2>&1; then
    ok "healthy image allowed"
else
    notok "healthy image allowed"
fi

# ---------------------------------------------------------------------------
# 6. safety_fail - 2 consecutive failures enter safe mode
# ---------------------------------------------------------------------------
echo "# safety_fail: 2 failures -> safe mode"
d=$TMPROOT/safety-fail
mkdir -p "$d" || notok "mkdir $d"
load_safety "$d"
safety_fail "first" >/dev/null 2>&1
if [ -e "$d/safe-mode" ]; then
    notok "safe mode absent after 1 failure"
else
    ok "safe mode absent after 1 failure"
fi
safety_fail "second" >/dev/null 2>&1
if [ -e "$d/safe-mode" ]; then
    ok "safe mode entered after 2 failures"
else
    notok "safe mode entered after 2 failures"
fi
if [ "$(cat "$d/boot-failures" 2>/dev/null)" = 2 ]; then
    ok "failure counter is 2"
else
    notok "failure counter is 2"
fi

# ---------------------------------------------------------------------------
# 7. vdctl rescue - clears safe mode / counter / timestamp
# ---------------------------------------------------------------------------
echo "# vdctl rescue"
d=$TMPROOT/vdctl-rescue
mkdir -p "$d/boot" || notok "mkdir $d/boot"
: >"$d/safe-mode"
printf '2\n' >"$d/boot-failures"
date +%s >"$d/boot-fail-ts"
if VD=$d sh "$HB/vdctl" rescue >"$TMPROOT/vdctl.out" 2>&1; then
    ok "vdctl rescue exits 0"
else
    notok "vdctl rescue exits 0"
fi
if grep -q '清除' "$TMPROOT/vdctl.out"; then
    ok "vdctl rescue reports the reset"
else
    notok "vdctl rescue reports the reset"
fi
if [ ! -e "$d/safe-mode" ] && [ ! -e "$d/boot-failures" ] && [ ! -e "$d/boot-fail-ts" ]; then
    ok "vdctl rescue removed state files"
else
    notok "vdctl rescue removed state files"
fi

# ---------------------------------------------------------------------------
# 8. safety_ok - a completed boot clears counter, timestamp and safe mode
# ---------------------------------------------------------------------------
echo "# safety_ok"
d=$TMPROOT/safety-ok
mkdir -p "$d" || notok "mkdir $d"
load_safety "$d"
printf '2\n' >"$d/boot-failures"
date +%s >"$d/boot-fail-ts"
: >"$d/safe-mode"
if safety_ok >/dev/null 2>&1; then
    ok "safety_ok exits 0"
else
    notok "safety_ok exits 0"
fi
if [ ! -e "$d/boot-failures" ] && [ ! -e "$d/boot-fail-ts" ] && [ ! -e "$d/safe-mode" ]; then
    ok "safety_ok cleared all state"
else
    notok "safety_ok cleared all state"
fi
if safety_ok >/dev/null 2>&1; then
    ok "safety_ok is a no-op when clean"
else
    notok "safety_ok is a no-op when clean"
fi

# ---------------------------------------------------------------------------
# 9. safety_backup / safety_rollback - archive and restore host state
# ---------------------------------------------------------------------------
echo "# safety_backup / safety_rollback"
d=$TMPROOT/safety-backup
mkdir -p "$d/boot" || notok "mkdir $d/boot"
printf 'original\n' >"$d/boot/keep.txt"
printf 'v1\n' >"$d/version"
load_safety "$d"
safety_backup test >/dev/null 2>&1
_arch=$(ls -1 "$d"/backup/host-test-*.tar.gz 2>/dev/null | head -n 1)
if [ -n "$_arch" ] && [ -s "$_arch" ]; then
    ok "safety_backup created an archive"
else
    notok "safety_backup created an archive"
fi
printf 'changed\n' >"$d/boot/keep.txt"
printf 'v2\n' >"$d/version"
if safety_rollback "$_arch" >/dev/null 2>&1; then
    ok "safety_rollback exits 0"
else
    notok "safety_rollback exits 0"
fi
if [ "$(cat "$d/boot/keep.txt" 2>/dev/null)" = original ]; then
    ok "safety_rollback restored boot/keep.txt"
else
    notok "safety_rollback restored boot/keep.txt"
fi
if [ "$(cat "$d/version" 2>/dev/null)" = v1 ]; then
    ok "safety_rollback restored version"
else
    notok "safety_rollback restored version"
fi

# ---------------------------------------------------------------------------
# 10. lifeline_keys - CRLF / BOM stripping and invalid-key filtering
# ---------------------------------------------------------------------------
echo "# lifeline_keys"
d=$TMPROOT/lifeline-keys
mkdir -p "$d/ssh" "$d/run" || notok "mkdir lifeline-keys"
kf=$d/ssh/my-public-keys.txt
# 68 base64 characters, starts with AAAA, so it matches the allowed pattern.
_b64=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/
_key=AAAA$_b64
{
    # BOM + CRLF on the first valid key (both must be stripped)
    printf '\357\273\277ssh-ed25519 %s\r\n' "$_key"
    # CRLF-only second valid key
    printf 'ssh-rsa %s\r\n' "$_key"
    # invalid key type
    printf 'ssh-dss %s\n' "$_key"
    # too-short base64 blob
    printf 'ssh-ed25519 AAAAabc\n'
    # invalid base64 characters
    printf 'ssh-ed25519 AAAA!!!!\n'
    # third valid key type, LF only
    printf 'ecdsa-sha2-nistp256 %s\n' "$_key"
} >"$kf"
VD=$d
LIFELINE_RUN=$d/run
unset LIFELINE_DIR 2>/dev/null || true
. "$LIFELINE_LIB"
_n=$(lifeline_keys)
_rc=$?
if [ "$_rc" -eq 0 ]; then
    ok "lifeline_keys exits 0"
else
    notok "lifeline_keys exits 0"
fi
if [ "$_n" = 3 ]; then
    ok "lifeline_keys kept 3 valid keys"
else
    notok "lifeline_keys kept 3 valid keys (got $_n)"
fi
_auth=$d/run/authorized_keys
_ln=$(wc -l <"$_auth" 2>/dev/null | tr -d ' ')
if [ "$_ln" = 3 ]; then
    ok "authorized_keys has 3 lines"
else
    notok "authorized_keys has 3 lines (got ${_ln:-none})"
fi
if head -n 1 "$_auth" 2>/dev/null | grep -q '^ssh-'; then
    ok "BOM stripped from the first line"
else
    notok "BOM stripped from the first line"
fi
_cr=$(printf '\r')
if grep -q "$_cr" "$_auth" 2>/dev/null; then
    notok "CR stripped from authorized_keys"
else
    ok "CR stripped from authorized_keys"
fi

# ---------------------------------------------------------------------------
# 11. lifeline_port_open - parse /proc/net/tcp-style listings
# ---------------------------------------------------------------------------
echo "# lifeline_port_open"
d=$TMPROOT/lifeline-port
mkdir -p "$d" || notok "mkdir lifeline-port"
VD=$d
LIFELINE_RUN=$d/run
unset LIFELINE_DIR 2>/dev/null || true
. "$LIFELINE_LIB"
# 2222 = 08AE; a listening listener and a non-listening entry on the same port.
_tcp=$d/tcp
{
    printf '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n'
    printf '   0: 0100007F:08AE 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 12345\n'
    printf '   1: 0100007F:08AE 00000000:0000 01 00000000:00000000 00:00000000 00000000     0        0 12346\n'
} >"$_tcp"
if lifeline_port_open "$_tcp" 2222; then
    ok "listening port 2222 detected"
else
    notok "listening port 2222 detected"
fi
if lifeline_port_open "$_tcp" 2223; then
    notok "closed port 2223 not reported open"
else
    ok "closed port 2223 not reported open"
fi
_tcp2=$d/tcp-nonlisten
{
    printf '  sl  local_address rem_address   st\n'
    printf '   0: 0100007F:08AE 00000000:0000 01 00000000:00000000\n'
} >"$_tcp2"
if lifeline_port_open "$_tcp2" 2222; then
    notok "non-LISTEN state ignored"
else
    ok "non-LISTEN state ignored"
fi
if lifeline_port_open "$d/no-such-file" 2222; then
    notok "missing file reports closed"
else
    ok "missing file reports closed"
fi

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------

# ---- v4.4 regression checks ----
_V44_HS="$HOST/boot"
_V44_HB="$HB"
if grep -q 'renice -n -5 -p "\$_sap_id"' "$_V44_HS/lib/memory.sh"; then
    notok "v4.4: no relative renice -n -5 in single_app_protect"
else
    ok "v4.4: no relative renice -n -5 in single_app_protect"
fi
grep -q 'HEAP_START:-24m' "$_V44_HS/lib/memory.sh" && ok "v4.4: 512MB HEAP_START=24m" || notok "v4.4: 512MB HEAP_START=24m"
grep -q 'JIT_MAXSIZE:-8m' "$_V44_HS/lib/memory.sh" && ok "v4.4: 512MB JIT_MAXSIZE=8m" || notok "v4.4: 512MB JIT_MAXSIZE=8m"
grep -q '_sq_mt' "$_V44_HS/lib/memory.sh" && ok "v4.4: vdsqueeze 512MB gate" || notok "v4.4: vdsqueeze 512MB gate"
grep -q 'pruned bloated bugly_db_' "$_V44_HS/lib/afterboot.sh" && ok "v4.4: bugly_db prune in afterboot" || notok "v4.4: bugly_db prune in afterboot"
grep -q '\$VD/bin/dropbearkey' "$_V44_HS/lib/lifeline.sh" && ok "v4.4: lifeline_hostkey checks VD/bin/dropbearkey" || notok "v4.4: lifeline_hostkey checks VD/bin/dropbearkey"
if [ -f "$_V44_HS/mini-config.conf" ]; then
    grep -q '^READAHEAD_KB=128$' "$_V44_HS/mini-config.conf" && ok "v4.4: READAHEAD_KB=128" || notok "v4.4: READAHEAD_KB=128"
    grep -q '^LOOP_READAHEAD_KB=128$' "$_V44_HS/mini-config.conf" && ok "v4.4: LOOP_READAHEAD_KB=128" || notok "v4.4: LOOP_READAHEAD_KB=128"
    grep -q '^G_EDGE_SENS=0$' "$_V44_HS/mini-config.conf" && ok "v4.5: narrow edge strip G_EDGE_SENS=0" || notok "v4.5: narrow edge strip G_EDGE_SENS=0"
fi
if [ -f "$V4_STAGE/libvdshim.so" ]; then
    readelf -Ws "$V4_STAGE/libvdshim.so" 2>/dev/null | grep -q ' FUNC .* setpriority$' && ok "v4.4: libvdshim exports setpriority clamp" || notok "v4.4: libvdshim exports setpriority clamp"
fi

# ---- v4.5 / v4.6 regression checks ----
grep -q 'LIFELINE_RUN/dropbear' "$_V44_HS/lib/lifeline.sh" && ok "v4.5: dropbear copied to tmpfs before exec (no USB lock)" || notok "v4.5: dropbear copied to tmpfs before exec (no USB lock)"
grep -q 'SINGLE_APP}:seg' "$_V44_HS/lib/memory.sh" && ok "v4.5: single_app_protect covers :seg" || notok "v4.5: single_app_protect covers :seg"
grep -q 'keep VeraIME warm on 512MB' "$_V44_HS/lib/afterboot.sh" && ok "v4.5: VeraIME kept warm on 512MB" || notok "v4.5: VeraIME kept warm on 512MB"
# PW4 regressions. Run the actual shell helpers with private state and mock devices.

_lib=$_V44_HS/lib
if (
    . "$_lib/afterboot.sh"
    W=$TMPROOT/cache-guard SYS=$TMPROOT/cache-guard SINGLE_APP=com.tencent.weread.eink
    cache="$SYS/data/data/$SINGLE_APP/cache/image_cache"
    mkdir -p "$cache"
    : > "$cache/page"
    : > "$W/keep"
    du() { echo 63000; }
    stat() { echo '%Y:%s'; }
    [ "$(weread_owner "$cache")" = "$(id -u):$(id -g)" ] || exit 1
    weread_cache_guard
    [ -f "$cache/page" ] || exit 1
    stat() { echo '100:100'; }
    find() { printf '100 1024 %s\n' "$W/keep" "$cache/page"; }
    weread_cache_guard
    [ -f "$W/keep" ] && [ ! -f "$cache/page" ]
); then ok "BusyBox owner fallback and bounded cache pruning"; else notok "cache metadata"; fi

if (
    . "$_lib/afterboot.sh"
    W=$TMPROOT/heartbeat
    mkdir -p "$W"
    echo $$ > "$W/aot.pid"
    _wa_pid=$$
    sleep() { :; }
    ab_stopping() { return 1; }
    is_charging_now() { return 1; }
    epd_send() { echo "$*" >> "$W/events"; }
    weread_aot_notice() { exit 1; }
    weread_aot_heartbeat
    echo 999 > "$W/aot.pid"
    weread_aot_heartbeat
    [ "$(cat "$W/events")" = FULL ] &&
    weread_full_speed '[status=speed]' && weread_full_speed 'compilation_filter=speed' &&
    ! weread_full_speed '[status=speed-profile]'
); then ok "unplug clears AOT notice, replacement owner and full speed protected"; else notok "AOT heartbeat"; fi

if (
    . "$_lib/memory.sh"
    SYS=$TMPROOT/model; mkdir -p "$SYS"; echo pw4 > "$SYS/model"
    printf '%s\n' ro.product.model=generic ro.product.brand=custom > "$SYS/build.prop"
    model_prop_fix "$SYS/build.prop" || exit 1
    grep -qx 'ro.product.model=Kindle Paperwhite 4' "$SYS/build.prop" &&
        grep -qx ro.product.brand=custom "$SYS/build.prop" || exit 1
    mv() { exit 1; }
    _hf_kv=
    _heap_prop ro.product.brand custom
    _heap_props_write
); then ok "model props preserve custom values and skip unchanged replacement"; else notok "model props"; fi

if (
    set +u
    . "$_lib/afterboot.sh"
    t() { :; }
    SYS=$TMPROOT/bugly
    SINGLE_APP=com.tencent.weread.eink
    db=$SYS/data/data/$SINGLE_APP/databases
    mkdir -p "$db" || exit 1
    echo keep > "$db/books.db"
    ln -s books.db "$db/bugly_db_link" || exit 1
    echo small > "$db/bugly_db_"
    weread_bugly_prune
    [ -f "$db/bugly_db_" ] || exit 1
    dd if=/dev/zero of="$db/bugly_db_" bs=1024 count=600 2>/dev/null || exit 1
    echo journal > "$db/bugly_db_-journal"
    weread_bugly_prune
    [ ! -f "$db/bugly_db_" ] && [ ! -f "$db/bugly_db_-journal" ] &&
        [ -L "$db/bugly_db_link" ] && [ "$(cat "$db/books.db")" = keep ]
); then ok "cold Bugly cleanup preserves small files, links and books"; else notok "Bugly cleanup"; fi

if (
    W=$TMPROOT/reading
    R=$W/rootfs
    cpu=$W/cpu
    gov=$cpu/cpufreq/ondemand
    mkdir -p "$R/system" "$gov" "$cpu/cpu0/cpufreq" "$W/net" "$W/vm" || exit 1
    sed -e "s|/sys/block/|$W/block/|g" -e "s|/proc/meminfo|$W/meminfo|g" -e "s|/sys/devices/system/cpu|$cpu|g" \
        -e "s|/proc/sys/vm|$W/vm|g" -e "s|/proc/sys/net/ipv4|$W/net|g" "$_lib/memory.sh" > "$W/memory.sh" || exit 1
    . "$W/memory.sh"
    t() { :; }
    echo 'MemTotal: 514048 kB' > "$W/meminfo"
    prop=$R/system/build.prop
    printf '%s\n' debug.hwui.render_dirty_regions=false ro.hwui.texture_cache_size=12 other=keep > "$prop"
    MODEL_SUB=pw3
    reading_hwui_apply
    grep -qx 'ro.hwui.texture_cache_size=16' "$prop" &&
        grep -qx 'ro.hwui.layer_cache_size=10' "$prop" || exit 1
    MODEL_SUB=pw4
    unset HEAP_MINFREE HEAP_MAXFREE HEAP_GROWTH HEAP_SIZE HEAP_START
    model_prop_fix() { :; }
    heap_fix
    for kv in heapstartsize=24m heapgrowthlimit=128m heapsize=192m heapminfree=4m heapmaxfree=12m; do
        grep -Fxq "dalvik.vm.$kv" "$prop" || exit 1
    done
    reading_hwui_apply
    grep -Fxq 'ro.hwui.text_small_cache_width=1024' "$prop" &&
        grep -Fxq 'ro.hwui.text_small_cache_height=1024' "$prop" || exit 1
    grep -qx 'debug.hwui.render_dirty_regions=true' "$prop" &&
        grep -Fxq 'ro.hwui.texture_cache_size=24' "$prop" &&
        grep -Fxq 'ro.hwui.texture_cache_flushrate=0.75' "$prop" &&
        grep -Fxq 'ro.hwui.layer_cache_size=12' "$prop" &&
        grep -qx 'ro.hwui.text_large_cache_width=2048' "$prop" &&
        grep -qx other=keep "$prop" || exit 1
    unset READAHEAD_KB LOOP_READAHEAD_KB
    mmc=$W/block/mmcblk1/queue
    loop=$W/block/loop0/queue
    mkdir -p "$mmc" "$loop" "$W/block/loop0/loop" || exit 1
    echo data.img > "$W/block/loop0/loop/backing_file"
    echo 64 > "$mmc/read_ahead_kb"
    echo 32 > "$loop/read_ahead_kb"
    readahead_on
    grep -qx 128 "$mmc/read_ahead_kb" && grep -qx 128 "$loop/read_ahead_kb" || exit 1
    readahead_restore
    grep -qx 64 "$mmc/read_ahead_kb" && grep -qx 32 "$loop/read_ahead_kb" || exit 1
    unset VM_VFS_CACHE_PRESSURE
    echo 100 > "$W/vm/vfs_cache_pressure"
    vm_tune_on
    grep -qx 40 "$W/vm/vfs_cache_pressure" || exit 1
    VM_VFS_CACHE_PRESSURE=65
    vm_tune_on
    grep -qx 65 "$W/vm/vfs_cache_pressure" || exit 1
    vm_tune_restore
    grep -qx 100 "$W/vm/vfs_cache_pressure" || exit 1
    echo ondemand > "$cpu/cpu0/cpufreq/scaling_governor"
    for knob in up_threshold sampling_down_factor sampling_rate io_is_busy; do echo 9 > "$gov/$knob"; done
    cpu_gov_tune_on
    [ "$(cat "$gov/up_threshold")/$(cat "$gov/sampling_down_factor")/$(cat "$gov/sampling_rate")/$(cat "$gov/io_is_busy")" = 35/8/20000/1 ] || exit 1
    cpu_gov_tune_restore
    [ "$(cat "$gov/up_threshold")" = 9 ] || exit 1
    MODEL_SUB=pw4 SINGLE_APP=com.tencent.weread.eink
    echo 2 > "$W/net/tcp_fastopen"
    echo 7200 > "$W/net/tcp_keepalive_time"
    echo 0 > "$W/net/tcp_tw_reuse"
    echo 1 > "$W/net/tcp_slow_start_after_idle"
    reading_tcp_on
    reading_tcp_on
    grep -qx 0 "$W/net/tcp_slow_start_after_idle" || exit 1
    [ "$(cat "$W/net/tcp_fastopen")/$(cat "$W/net/tcp_keepalive_time")/$(cat "$W/net/tcp_tw_reuse")" = 3/300/0 ] || exit 1
    reading_tcp_restore
    grep -qx 1 "$W/net/tcp_slow_start_after_idle" || exit 1
    [ "$(cat "$W/net/tcp_fastopen")/$(cat "$W/net/tcp_keepalive_time")" = 2/7200 ] || exit 1
    # An already disabled knob needs no saved state. Respect later host edits.
    echo 0 > "$W/net/tcp_slow_start_after_idle"
    reading_tcp_on
    [ ! -f "$W/reading.tcp_slow_start_after_idle" ] || exit 1
    echo 1 > "$W/net/tcp_slow_start_after_idle"
    echo 600 > "$W/net/tcp_keepalive_time"
    reading_tcp_restore
    grep -qx 1 "$W/net/tcp_slow_start_after_idle" &&
        grep -qx 600 "$W/net/tcp_keepalive_time"
); then ok "PW4 HWUI, ondemand and reversible VM/TCP tuning"; else notok "PW4 reading tuning"; fi

if (
    set +u
    . "$_lib/settings.sh"
    SYS=$TMPROOT/display; VD=$SYS
    mkdir -p "$SYS"
    settings_migrate_idle() { :; }
    settings_migrate_saverexit() { :; }
    dither_migrate() { :; }
    model_sub() { echo pw4; }
    lowmem_ram() { return 0; }
    lowmem() { return 0; }
    single_app_active() { return 0; }
    mkdir -p "$VD/boot"
    cp "$_V44_HS/mini-config.conf" "$VD/boot/" || exit 1
    . "$VD/boot/mini-config.conf"
    [ "$BOOST_MS:$KFB_HOLD:$KFB_SETTLE:$KFB_SCROLLDELAY" = 1000:24:18:180 ] || exit 1
    W=$SYS
    APPPROF_RE='^KFB_HOLD=[0-9]+$'
    epd_profile_allow
    echo KFB_ADAPTIVE=1 | grep -Eq "$APPPROF_RE" || exit 1
    echo KFB_ADAPTIVE=11 | grep -Eq "$APPPROF_RE" && exit 1
    printf '%s\n' KFB_LIGHTF=1 KFB_DITHER=0 KFB_HZ=30 KFB_SCROLLDELAY=500 KFB_ADAPTIVE=0 > "$SYS/settings.conf"
    for pkg in com.tencent.weread.eink com.tencent.weread; do
        awk -v pkg="$pkg" '$1==pkg {print $2}' "$_V44_HS/appprofiles.conf" | tr ';' '\n' > "$SYS/settings.app"
        grep -qx KFB_HOLD=16 "$SYS/settings.app" && grep -qx KFB_SETTLE=14 "$SYS/settings.app" || exit 1
        settings_load
        [ "$(epd_profile_lines)" = "SET 1.35 3 6 0 4 14 0 0
NEWWIN 1" ] || exit 1
        [ "$(kindle_ui_mode):$RETURN_MODE" = stop:off ] || exit 1
        [ "$(PW4_KEEP_FRAMEWORK=1 kindle_ui_mode)" = keep ] || exit 1
        [ "$KFB_SMOOTH:$KFB_MODE:$KFB_FLASH:$KFB_NEWWIN:$KFB_HOLD:$KFB_SETTLE" = 5:4:6:1:16:14 ] || exit 1
        [ "$KFB_LIGHTF:$KFB_DARKEN:$KFB_CONTRAST:$KFB_DITHER:$KFB_ADAPTIVE" = 0:0:1.35:3:1 ] || exit 1
        [ "$KFB_DIM:$KFB_ANIM_MODE:$KFB_EDGE_BACK:$G_EDGE_BACK" = 0:0:0:0 ] || exit 1
        [ "$GLOB_KFB_DITHER:$GLOB_KFB_DARKEN:$KFB_HZ" = 0:1:30 ] || exit 1
        [ "$(epd_scroll_lines | grep '^SCROLL')" = "$(printf '%s\n' 'SCROLLDELAY 180' 'SCROLLSTYLE 1' 'SCROLLWFM 0')" ] || exit 1
        [ "$OEC_TOAST:$OEC_DLGBORDER:$OEC_SMOOTH:$OEC_FLING" = 1:1:1:1 ] || exit 1
    done
    # Integration exercise when run alongside the upstream system tree.
    if [ -n "${VD_TEST_APPPROF:-}" ]; then
        (
            . "$VD_TEST_APPPROF" || exit 1
            . "$_lib/afterboot.sh"
            X=$SYS/kfb
            mkdir -p "$X"
            cp "$_V44_HS/appprofiles.conf" "$VD/boot/" || exit 1
            appprof_oec() { return 0; }
            appprof_oec_density() { return 1; }
            appprof_density_fg() { :; }
            appknobs_join() { :; }
            t() { :; }
            SINGLE_APP=com.tencent.weread.eink
            rm -f "$SYS/settings.app" "$W/appprof.pkg"
            appprof_publish
            single_app_profile || exit 1
            grep -qx KFB_ADAPTIVE=1 "$SYS/settings.app" &&
            grep -q '^com.tencent.weread.eink .*OEC_FLING=1' "$X/appoec" &&
            [ "$(epd_profile_lines)" = "SET 1.35 3 6 0 4 14 0 0
NEWWIN 1" ] && [ "$KFB_HOLD:$KFB_ADAPTIVE" = 16:1 ]
        ) || exit 1
    fi
    printf '%s\n' KFB_SMOOTH=5 KFB_HOLD=0 KFB_SETTLE=0 > "$SYS/settings.app"
    settings_load
    [ "$KFB_HOLD:$KFB_SETTLE" = 16:14 ] || exit 1
    printf '%s\n' KFB_SMOOTH=0 KFB_HOLD=0 KFB_SETTLE=0 > "$SYS/settings.app"
    settings_load
    [ "$KFB_HOLD:$KFB_SETTLE" = 0:0 ]
); then ok "PW4 DU4 coalesces frames and preserves custom mode"; else notok "PW4 DU4 timing"; fi

if (
    W=$TMPROOT/seg
    MEMKEEP_CG=$W/vdkeep
    mkdir -p "$MEMKEEP_CG" "$W/11" "$W/12" || exit 1
    sed "s|/proc/|$W/|g" "$_lib/memory.sh" > "$W/memory.sh" || exit 1
    . "$W/memory.sh"
    . "$_lib/watchdog.sh"
    SINGLE_APP=com.tencent.weread.eink
    single_app_active() { return 0; }
    pidof() {
        case " $* " in
            *" $SINGLE_APP:seg "*) echo '11 12' ;;
            *) echo 11 ;;
        esac
    }
    mini_renice() { echo "$2" > "$W/$1/nice"; }
    : > "$W/booted"
    : > "$W/single_app.started"
    echo 11 > "$MEMKEEP_CG/cgroup.procs"
    for id in 11 12; do
        echo truncated > "$W/$id/comm"
        echo 900 > "$W/$id/oom_score_adj"
    done
    printf '%s\0' "$SINGLE_APP" > "$W/11/cmdline"
    printf '%s\0' "$SINGLE_APP:seg" > "$W/12/cmdline"
    single_app_guard
    [ "$(cat "$W/11/nice")" = -8 ] && [ "$(cat "$W/12/nice")" = -2 ] &&
        [ "$(cat "$W/11/oom_score_adj")" = -500 ] &&
        [ "$(cat "$W/12/oom_score_adj")" = -500 ] &&
        grep -qx 12 "$MEMKEEP_CG/cgroup.procs"
); then ok "Watchdog protects :seg below reader CPU priority"; else notok "SegmentService protection"; fi

if (
    . "$_lib/watchdog.sh"
    W=$TMPROOT/wd; X=$W; LOG=$W/log; mkdir -p "$W"
    t() { :; }
    adb_sh_t() { echo 1; }
    lmk_tune() { echo tuned >> "$W/tunes"; }
    trust_unlock() { :; }
    echo 11 > "$W/ss.pid"
    watch_system_server 12
    : > "$W/booted"
    watch_system_server 11
    watch_system_server 12
    watch_system_server 12
    wait
    [ "$(cat "$W/tunes")" = tuned ] && [ "$(cat "$W/ss.pid")" = 12 ]
); then ok "LMK tunes once on a real server change"; else notok "LMK server change"; fi

if (
    . "$_lib/watchdog.sh"
    W=$TMPROOT/wifi; X=$W; mkdir -p "$W/ctl"
    MODEL_SUB=pw4 SINGLE_APP=com.tencent.weread.eink WIFI_PS=auto SINGLE_APP_AUTOWIFI=0
    wifi_ps_tick() { echo "$WIFI_PS"; }
    wifi_ps_restore() { echo restored; }
    : > "$X/ctl/sleep"
    [ "$(reading_wifi_tick boot)" = off ] && [ "$(WIFI_PS=on reading_wifi_tick boot)" = on ] || exit 1
    : > "$W/saver_frozen"
    [ "$(reading_wifi_tick boot)" = restored ] || exit 1
    rm -f "$W/saver_frozen" "$X/ctl/sleep"
    : > "$W/single_app.started"
    [ "$(reading_wifi_tick)" = off ] || exit 1
    : > "$X/ctl/sleep"
    [ "$(reading_wifi_tick)" = restored ] && [ "$(WIFI_PS=on reading_wifi_tick)" = on ]
); then ok "WeRead auto Wi-Fi awake and sleep"; else notok "WeRead Wi-Fi"; fi

if (
    . "$_lib/afterboot.sh"
    VD=$TMPROOT/aot; ROOTFS=$VD/rootfs
    mkdir -p "$ROOTFS/system/fonts" "$VD/bin"
    : > "$ROOTFS/system/fonts/DroidSansFallback.ttf"
    export FB_LOG=$VD/rendered
    printf '%s\n' '#!/bin/sh' 'echo "$*" >> "$FB_LOG"' > "$VD/bin/fbink"
    chmod +x "$VD/bin/fbink"
    _wa_font=$(weread_aot_font)
    weread_aot_notice -c
    _wa_font=
    weread_aot_notice
    grep -q -- '-t regular=.*DroidSansFallback.ttf,px=36,padding=BOTH' "$FB_LOG" &&
        grep -q -- '-t regular=.*px=22' "$FB_LOG" &&
        grep -Fq 'Optimizing WeRead... Do NOT touch or unplug Kindle!' "$FB_LOG"
); then ok "AOT CJK notice, badge and ASCII fallback"; else notok "AOT rendering"; fi

if (
    . "$_lib/afterboot.sh"
    SYS=$TMPROOT/slim SINGLE_APP=com.tencent.weread.eink
    APPSLIM_CONF=$SYS/policy
    mkdir -p "$SYS/data/app/$SINGLE_APP-1"
    echo "$SINGLE_APP rules" > "$APPSLIM_CONF"
    apk="$SYS/data/app/$SINGLE_APP-1/base.apk"
    : > "$apk"
    stat() { return 1; }
    appslim_apply() { echo applied >> "$SYS/calls"; }
    single_app_slim
    single_app_slim
    echo update >> "$apk"
    single_app_slim
    [ "$(wc -l < "$SYS/calls")" -eq 2 ] || exit 1
    stat() { echo '%i:%s:%Y'; }
    echo "$SINGLE_APP other" > "$APPSLIM_CONF"
    single_app_slim
    single_app_slim
    [ "$(wc -l < "$SYS/calls")" -eq 3 ] || exit 1
    APP_SLIM=off
    appslim_vc_live() { :; }
    single_app_slim
    [ ! -f "$SYS/data/.vd-appslim-$SINGLE_APP" ] || exit 1
    appslim_apply() { as_vc=12; echo applied >> "$SYS/calls"; }
    single_app_slim
    single_app_slim
    [ "$(wc -l < "$SYS/calls")" -eq 5 ]
); then ok "appslim skips repeat boot and detects APK change"; else notok "appslim stamp"; fi

if (
    . "$_lib/memory.sh"
    LMK_MEMINFO=$TMPROOT/meminfo
    echo 'MemAvailable: 92160 kB' > "$LMK_MEMINFO"
    memory_pressure && exit 1
    echo 'MemAvailable: 92159 kB' > "$LMK_MEMINFO"
    memory_pressure && grep -q 'memory_pressure && .*vdloopdio.*--drop' "$_lib/memory.sh" &&
        grep -Fq 'CACHE_DEDUP_S:-30' "$_lib/memory.sh"
); then ok "dedup checks every 30s below 90 MiB"; else notok "dedup pressure gate"; fi
if (
    fake=$TMPROOT/protect
    mkdir -p "$fake/42" "$fake/43" "$fake/44"
    sed "s|/proc/|$fake/|g" "$_lib/memory.sh" > "$fake/memory.sh"
    . "$fake/memory.sh"
    MEMKEEP_CG=$fake/cg
    SINGLE_APP=com.tencent.weread.eink
    single_app_active() { return 0; }
    pidof() { echo '42 43 44'; }
    mini_renice() { echo "$*" >> "$fake/nice"; }
    for id in 42 43 44; do
        echo com.tencent.wer > "$fake/$id/comm"
        echo 0 > "$fake/$id/oom_score_adj"
    done
    printf '%s\000' "$SINGLE_APP" > "$fake/42/cmdline"
    printf '%s\000%s\000' "$SINGLE_APP:seg" extra > "$fake/43/cmdline"
    printf '%s\000' "$SINGLE_APP:other" > "$fake/44/cmdline"
    single_app_protect
    [ "$(xargs < "$fake/nice")" = '42 -8 43 -2' ] &&
        [ "$(cat "$fake/42/oom_score_adj" "$fake/43/oom_score_adj" "$fake/44/oom_score_adj" | xargs)" = '-500 -500 0' ]
); then ok "NUL-delimited WeRead and SegmentService command lines"; else notok "reader protection"; fi

if (
    . "$_lib/watchdog.sh"
    SYS=$TMPROOT/watchconf
    mkdir -p "$SYS"
    stat() { echo '%i:%s:%Y'; }
    echo KFB_FLASH=0 > "$SYS/settings.conf"
    wd_conf_mt=$(wd_conf_stamp "$SYS/settings.conf")
    settings_load() { echo loaded >> "$SYS/events"; }
    wd_settings_sync
    echo KFB_FLASH=6 > "$SYS/settings.conf"
    wd_settings_sync
    wd_settings_sync
    [ "$(cat "$SYS/events")" = loaded ] || exit 1
    W=$TMPROOT/ime VD_TEST_PROC=$TMPROOT/ime
    mkdir -p "$W/42" "$W/43"
    echo "231.47 30.99" > "$W/uptime"
    : > "$W/booted"
    lowmem_ram() { return 0; }
    memory_pressure() { return 0; }
    pidof() { echo "$ime"; }
    t() { :; }
    adb_sh_t() {
        case "$2" in
            dumpsys*) echo probe >> "$W/calls"; echo "com.tencent.weread.eink mInputShown=$shown" ;;
            'am send-trim-memory com.veradroid.ime RUNNING_LOW') echo trim >> "$W/calls" ;;
        esac
    }
    sample() {
        printf 'Name:\tveradroid.ime\nVmRSS:\t  %s kB\n' "$1" > "$W/$ime/status"
        WD_TRIM_LAST=0
        turbo_bg_trim_tick
    }
    ime=42 shown=false
    sample invalid; sample 28672; sample 30000
    [ ! -f "$W/calls" ] || exit 1
    WD_TRIM_SINCE=1; sample 30000
    sample 30000; sample 29000; sample 31000
    [ "$(xargs < "$W/calls")" = "probe trim" ] || exit 1
    shown=unknown; WD_TRIM_SINCE=1; sample 33000
    shown=true; WD_TRIM_SINCE=1; sample 33000
    shown=false; WD_TRIM_SINCE=1; sample 33000
    ime=43; sample 30000; WD_TRIM_SINCE=1; sample 30000
    [ "$(xargs < "$W/calls")" = "probe trim probe probe probe trim probe trim" ]
); then ok "VeraIME RSS threshold, visibility, growth and PID reset"; else notok "IME trim gate"; fi

if (
    W=$TMPROOT/stale SYS=$TMPROOT/system R=$TMPROOT/system/rootfs
    FZ=$W/freezer VD_STOP_PIDF=$W/stop.pid VD_MOUNTS=$TMPROOT/mounts
    mkdir -p "$W/starting"; : > "$VD_MOUNTS"
    echo "$PPID" > "$W/starting/pid"
    echo token > "$W/cpu_gov.boot"; echo ondemand > "$W/cpu_gov.state"
    sed -n '/^STALE_KEEP=/,/^}/p' "$_V44_HS/stop.sh" > "$TMPROOT/stale.sh"
    . "$TMPROOT/stale.sh"
    pgrep() { return 1; }
    chroot_pids() { :; }
    echo $$ > "$VD_STOP_PIDF"
    stale_clean token && exit 1
    [ "$?" = 2 ] || exit 1
    rm -f "$VD_STOP_PIDF"
    stale_clean wrong && exit 1
    : > "$W/usb-release.log"
    stale_clean token || exit 1
    pgrep() { return 2; }
    stale_clean token && exit 1
    pgrep() { return 1; }
    chroot_pids() { return 1; }
    stale_clean token && exit 1
    chroot_pids() { :; }
    stale_clean wrong && exit 1
    echo "tmpfs $SYS/data/tmp tmpfs rw" > "$VD_MOUNTS"
    stale_clean token && exit 1
    : > "$VD_MOUNTS"; : > "$W/watchdog.pid"
    stale_clean token && exit 1
    [ "$VD_KEEP_BOOT_GOV" = token ] || exit 1
    . "$_lib/memory.sh"
    TUNE_VM=
    reading_tcp_restore() { :; }
    cpu_gov_tune_restore() { :; }
    cfs_tune_restore() { :; }
    cpu_gov_restore() { exit 1; }
    tune_restore && [ -s "$W/cpu_gov.boot" ] && [ -s "$W/cpu_gov.state" ]
); then ok "stale shortcut accepts owned boost only and rejects mounts or helpers"; else notok "stale shortcut"; fi

if (
    # Run the real stop control flow with isolated mounts and service stubs.
    VD=$TMPROOT/stop
    mkdir -p "$VD/boot/lib" "$VD/work/kfb" "$VD/sys" || exit 1
    for m in settings memory memkeep freeze framework container input network tester; do
        : > "$VD/boot/lib/$m.sh"
    done
    cat > "$VD/boot/lib/common.sh" <<'MOCK'
W=$VD/work X=$VD/work/kfb FZ=$VD/freezer SYS=$VD/sys R=$VD/sys/rootfs LOG=$VD/log KLIB_MP=/books
record() { echo "$*" >> "$VD/events"; }
test_on() { return 1; }
pgrep() { return 1; }
kill() { record unexpected-kill; return 1; }
usleep() { record unexpected-wait; }
sync() { record sync; }
chroot_root() { :; }
chroot_pids() { :; }
input_stop() { record input; }
display_stop() { record display; }
umount() { record "unmount ${1##*/}"; }
freezer_cleanup() { record freezer; }
zram_restore() { record memory; }
wifi_ps_restore() { record wifi; }
wifi_restore_iface() { record iface; }
framework_start() { record "framework $KINDLE_UI"; }
sys_holders_kill() { record holders; }
storage_umount() { sync; record storage; [ "${STALE:-}" ] || : > "$VD/mounts"; }
userstore_check() { record "check $1"; uc_line=clean; }
test_after_stop() { record "$1"; }
MOCK
    echo 'usbrelease_guard() { record usb; }' > "$VD/boot/lib/usbrelease.sh"
    sed -e "s|/tmp/veradroid-mini-stop|$VD/stop|g" -e "s|/proc/mounts|$VD/mounts|g" \
        "$_V44_HS/stop.sh" > "$VD/boot/stop.sh" || exit 1
    for mode in keep stop; do
        : > "$VD/events"
        mkdir -p "$VD/work/kfb"
        printf 'tmpfs %s tmpfs rw\n' "$VD/sys/data" "$VD/sys/data/files/xlog" /other/files/xlog > "$VD/mounts"
        KINDLE_UI=$mode VD=$VD sh "$VD/boot/stop.sh" > "$VD/out" || exit 1
        [ ! -f "$VD/stop.pid" ] && [ ! -d "$VD/work/kfb" ] &&
        [ "$(xargs < "$VD/events")" = "input display unmount xlog unmount data freezer memory wifi iface framework $mode holders sync storage check stop clean usb" ] || exit 1
    done
    echo 'usbrelease_guard() { return 1; }' > "$VD/boot/lib/usbrelease.sh"
    KINDLE_UI=keep VD=$VD sh "$VD/boot/stop.sh" > "$VD/out" && exit 1
    grep -q 'USB release unconfirmed' "$VD/stop.log" || exit 1
    : > "$VD/events"
    mkdir -p "$VD/work/kfb"
    echo "loop0 $VD/sys ext4 rw" > "$VD/mounts"
    VD=$VD sh "$VD/boot/stop.sh" --stale > "$VD/out" && exit 1
    [ "$(xargs < "$VD/events")" = "input display freezer memory holders sync storage" ]
); then ok "normal stop releases nested mounts, restores UI and verifies the store"; else notok "mock stop"; fi

if (
    . "$_lib/afterboot.sh"
    X=$TMPROOT/dns; mkdir -p "$X"
    echo dns=223.5.5.5 > "$X/hostnet"
    DNS_MODE=auto SINGLE_APP=none
    reading_tcp_on() { :; }
    dns_apply() { read -r dns_pid _ < /proc/self/stat; echo "$dns_pid" > "$X/dns"; }
    single_app_boot() { read -r launch_pid _ < /proc/self/stat; }
    ab_dispatch
    [ -s "$X/dns" ] && [ "$(cat "$X/dns")" != "$launch_pid" ] || exit 1
    DNS_MODE=google
    ab_dispatch
    [ "$(cat "$X/dns")" = "$launch_pid" ]
); then ok "auto host DNS runs in a joined child and custom DNS stays synchronous"; else notok "DNS dispatch"; fi

if ! grep -q 'send-trim-memory com.veradroid.mini' "$_lib/watchdog.sh" &&
    grep -q 'com.veradroid.mini) _sap_adj=-' "$_lib/memory.sh"; then
    ok "panel protected and never trimmed"
else notok "panel protection"; fi

if (
    . "$_lib/afterboot.sh"
    W=$TMPROOT/fastboot VD=$TMPROOT/fastboot SYS=$TMPROOT/fastboot
    X=$W
    mkdir -p "$W/apps"
    echo $$ > "$W/pid"
    echo $$ > "$W/container.pid"
    SINGLE_APP=com.tencent.weread.eink
    _wx_ready=1
    t() { :; }
    binder_repair() { :; }
    pidof() { echo 42; }
    vd_in() { echo mock_native; }
    mock_native() { [ "$1 $2" = "/system/bin/getprop sys.boot_completed" ] && echo 1; }
    adb_sh() {
        case "$1" in
            *init.svc.mediacodec*) echo __BOOT__ ;;
            *"pm enable com.tencent.weread.eink/com.tencent.weread.reader.segment.aidl.SegmentService"*monkey*) echo launch >> "$W/order"; echo __SA_UP__ ;;
            *) echo unexpected >> "$W/order" ;;
        esac
    }
    safety_ok() {
        [ "$(cat "$W/ss.pid")" = 42 ] && [ -s "$W/booted" ] || exit 1
        echo safe >> "$W/order"
    }
    single_app_active() { [ "$SINGLE_APP" != none ]; }
    mini_preinstall_apk_pending() { return 1; }
    pkg_installed() { return 0; }
    reading_tcp_on() { :; }
    reading_wifi_tick() { echo wifi >> "$W/order"; }
    dns_apply() { echo dns >> "$W/order"; }
    weread_xlog_tmpfs() { exit 1; }
    appprof_fg() { echo profile >> "$W/order"; }
    epd_send() { echo "$1" >> "$W/order"; }
    sleep() { echo tick >> "$W/order"; }
    lmk_tune() { echo deferred >> "$W/order"; echo 999 > "$W/pid"; }
    boot_data_check() { exit 1; }
    LOG=$W/log
    _ab_start_pid=missing
    after_boot
    [ ! -e "$W/order" ] || exit 1
    _ab_start_pid=$$
    after_boot
    [ "$(xargs < "$W/order")" = "safe dns wifi launch profile ADAPTIVE 0 HOLD 0 NOBLACK tick tick tick tick tick tick tick tick deferred" ] || exit 1
    echo $$ > "$W/pid"
    : > "$W/order"
    sleep() { echo 999 > "$W/container.pid"; }
    after_boot
    [ "$(xargs < "$W/order")" = "safe dns wifi launch profile ADAPTIVE 0 HOLD 0 NOBLACK" ] || exit 1
    echo $$ > "$W/container.pid"
    : > "$W/order"
    MODEL_SUB=pw4 APP=$SINGLE_APP
    : > "$W/splash.on"
    echo "$SINGLE_APP b KFB_HOLD=24" > "$X/appprof"
    settings_load() { _settings_serial=1; KFB_HOLD=24; echo loaded >> "$W/order"; }
    appprof_fg() {
        echo "$1" > "$W/appprof.pkg"
        echo KFB_HOLD=24 > "$SYS/settings.app"
        echo profile >> "$W/order"
        settings_load
    }
    after_boot
    [ "$(xargs < "$W/order")" = "profile loaded safe dns wifi launch ADAPTIVE 0 HOLD 24 NOBLACK" ] || exit 1
    echo $$ > "$W/container.pid"
    : > "$W/order"
    ab_housekeeping() { echo deferred >> "$W/order"; }
    : > "$W/apps/update.apk"
    after_boot
    [ "$(xargs < "$W/order")" = "safe FULL deferred" ] || exit 1
    vd_in() { return 1; }
    adb_sh() { [ "$1" = 'getprop sys.boot_completed' ] && printf '1\r\n'; }
    ab_boot_completed
); then ok "kiosk safety, DNS, profile, delayed work, replacement and APK order"; else notok "kiosk boot order"; fi

if (
    . "$_lib/afterboot.sh"
    settings() {
        case "$*" in
            'get global policy_control') [ "$existing" != unreadable ] && printf '%s\n' "$existing" ;;
            *) echo "$*" ;;
        esac
    }
    _ab_once_cmd=:
    SINGLE_APP=other.reader
    ab_weread_immersive
    [ "$_ab_once_cmd" = : ] || exit 1
    for SINGLE_APP in com.tencent.weread.eink com.tencent.weread; do
        _ab_once_cmd=:
        ab_weread_immersive
        existing=null
        [ "$(eval "$_ab_once_cmd")" = 'put global policy_control immersive.full=com.tencent.weread.eink,com.tencent.weread' ] || exit 1
        existing='immersive.status=*'
        [ -z "$(eval "$_ab_once_cmd")" ] || exit 1
        existing=unreadable
        if (eval "$_ab_once_cmd"); then exit 1; fi
    done
); then ok "WeRead immersive policy respects existing settings"; else notok "WeRead immersive policy"; fi

if (
    . "$_lib/afterboot.sh"
    SYS=$TMPROOT/boot-settings
    mkdir -p "$SYS/data"
    ABV=build1 SLIM=1
    slim_after_boot() { echo slim >> "$SYS/calls"; }
    t() { :; }
    adb_sh() { echo setting >> "$SYS/calls"; [ -f "$SYS/ready" ]; }
    ab_persistent_settings
    : > "$SYS/ready"
    ab_persistent_settings
    ab_persistent_settings
    ABV=build2
    ab_persistent_settings
    SLIM=0
    ab_persistent_settings
    [ "$(xargs < "$SYS/calls")" = "slim setting slim setting slim setting slim setting" ]
); then ok "settings retry and cache by build and SLIM"; else notok "persistent boot settings"; fi

if (
    W=$TMPROOT/gov; mkdir -p "$W"
    sed 's|/sys/devices/system/cpu/cpu\*/cpufreq/scaling_governor|"$W/governor"|g' "$_lib/memory.sh" > "$W/mock.sh"
    . "$W/mock.sh"
    t() { :; }
    MODEL_SUB=pw4
    echo $$ > "$W/pid"
    echo ondemand > "$W/governor"
    sleep() { [ "$1" = 150 ] || exit 1; exit 0; }
    cpu_gov_set performance
    cpu_gov_restore
    [ "$(cat "$W/governor")" = performance ] || exit 1
    cpu_gov_restore force
    [ "$(cat "$W/governor")" = ondemand ] || exit 1
    sleep() { [ "$1" = 150 ] || exit 1; }
    cpu_gov_set performance
    wait
    [ "$(cat "$W/governor")" = ondemand ] &&
        awk '/single_app_boot \|\| true/{launched=1} launched && /cpu_gov_restore force/{ok=1} END{exit !ok}' "$_lib/afterboot.sh"
); then ok "hold performance through dispatch with 150s cap"; else notok "boot governor"; fi
grep -q 'single_app_protect 2>/dev/null' "$_V44_HS/lib/watchdog.sh" && ok "v4.5: watchdog continuously protects WeRead+:seg" || notok "v4.5: watchdog continuously protects WeRead+:seg"
grep -q 'KFB_ADAPTIVE=0' "$_V44_HS/lib/settings.sh" && ok "v4.6: KFB_ADAPTIVE defaults to 0 (opt-in until real-device A/B)" || notok "v4.6: KFB_ADAPTIVE defaults to 0 (opt-in until real-device A/B)"
grep -q 'epd_send ADAPTIVE' "$_V44_HS/lib/settings.sh" && ok "v4.6: settings_apply sends ADAPTIVE to epd.fifo" || notok "v4.6: settings_apply sends ADAPTIVE to epd.fifo"
if grep -q 'grep -A2 "disabledComponents:"' "$_V44_HS/lib/afterboot.sh"; then
    notok "v4.6: SegmentService check does not use fragile grep -A2"
else
    ok "v4.6: SegmentService check does not use fragile grep -A2"
fi
awk '/dns_apply/{d=NR} /single_app_boot \|\| true/{s=NR} END{exit !(d>0 && s>0 && d<s)}' "$_V44_HS/lib/afterboot.sh" && ok "v4.6: DNS refresh starts before single_app_boot" || notok "v4.6: dns_apply runs before single_app_boot"
grep -q 'SRC=\${1:-\$HERE/vdshim_v4.c}' "$REPO/src/vdshim/build-vdshim.sh" && ok "v4.6: build-vdshim.sh defaults to authoritative vdshim_v4.c" || notok "v4.6: build-vdshim.sh defaults to authoritative vdshim_v4.c"
grep -q '_sup_budget_ok epd' "$_V44_HS/lib/watchdog.sh" && ok "v4.8: zero-freeze sliding-window epd supervision" || notok "v4.8: zero-freeze sliding-window epd supervision"
grep -q 'net_guard_tick()' "$_V44_HS/lib/watchdog.sh" && ok "v4.8: self-healing net_guard_tick present" || notok "v4.8: self-healing net_guard_tick present"
grep -qE "grep -qE '\^\(addr\|ip\)='|addr=\*\|ip=\*" "$_V44_HS/lib/watchdog.sh" && ok "v5.7: net_guard_tick matches addr= and ip= (no 21s DNS storm)" || notok "v5.7: net_guard_tick matches addr= and ip= (no 21s DNS storm)"
grep -q '请勿操作 kindle，请勿拔掉充电器，正在优化中！' "$_V44_HS/lib/afterboot.sh" && ok "v5.7: charging optimization screen banner present" || notok "v5.7: charging optimization screen banner present"
grep -q '_ab_epd="ADAPTIVE' "$_V44_HS/lib/afterboot.sh" && ok "v5.7: after_boot pushes ADAPTIVE on every boot" || notok "v5.7: after_boot pushes ADAPTIVE on every boot"
grep -q '\.vd-bootblock\.done' "$_V44_HS/lib/afterboot.sh" && ok "v5.7: bootblock cached to skip 56s app_process storm" || notok "v5.7: bootblock cached to skip 56s app_process storm"

echo "# passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
