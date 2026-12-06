#!/bin/sh
# flip-stress.sh - VeraDroid Mini WeRead page-flip stress test.
#
# Sends N taps ("input tap 900 720") through the Android container shell
# (/mnt/base-us/veradroid-mini/boot/ashell.sh), 0.8 s apart, then compares the
# live EPD log, MemAvailable, WeRead liveness/nice, and SIGILL/OOM evidence
# before and after.
#
# Usage: sh flip-stress.sh [PORT] [N]
#   PORT  SSH port of the Kindle host (default 2226)
#   N     number of taps (default 30)
#
# Environment overrides:
#   SSH_HOST, SSH_USER, SSH_KEY, SSH_OPTS   SSH target (default root@127.0.0.1,
#                                           auto-uses ~/eink-emulator/build/ssh/id_ed25519 if readable)
#   ASHELL=/mnt/base-us/veradroid-mini/boot/ashell.sh
#   EPD_LOG=/dev/shm/veradroid-mini/epd.log
#   VD_RUN=/dev/shm/veradroid-mini
#   WEREAD_PKG=com.tencent.weread.eink,com.tencent.weread   (comma or space separated)
#   TAP_X=900 TAP_Y=720
#   ALLOW_COLD=1   continue even if WeRead is not running before the test
#   ALLOW_ZERO_FRAMES=1  do not fail when the tap produces no new EPD refresh
#
# Exit: 0 PASS, 1 setup/SSH error, 2 tap failures/timeout, 3 WeRead died,
#       4 new SIGILL/OOM, 5 no new EPD frames.
#
# POSIX sh only. The 0.8 s delay is a GNU/busybox extension; the remote side
# probes fractional sleep and falls back to usleep, then to 1 s (reported).

set -u

PORT=${1:-2226}
N=${2:-30}

case "$PORT" in
    -h|--help) PORT=; N= ;;
esac
if [ -z "${PORT:-}" ]; then
    cat <<'EOF'
Usage: sh flip-stress.sh [PORT] [N]
  PORT  SSH port (default 2226)
  N     number of taps (default 30)
  See the script header for environment overrides.
EOF
    exit 0
fi

case "$PORT" in
    ''|*[!0-9]*) echo "flip-stress: invalid PORT: $PORT" >&2; exit 1 ;;
esac
case "$N" in
    ''|*[!0-9]*) echo "flip-stress: invalid N: $N" >&2; exit 1 ;;
esac
[ ${#PORT} -le 5 ] || { echo "flip-stress: invalid PORT: $PORT" >&2; exit 1; }
[ ${#N} -le 5 ] || { echo "flip-stress: invalid N: $N" >&2; exit 1; }
if [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
    echo "flip-stress: PORT out of range: $PORT" >&2; exit 1
fi
if [ "$N" -lt 1 ] || [ "$N" -gt 10000 ]; then
    echo "flip-stress: N must be 1..10000: $N" >&2; exit 1
fi

SSH_USER=${SSH_USER:-root}
SSH_HOST=${SSH_HOST:-127.0.0.1}
SSH_KEY=${SSH_KEY:-}
SSH_OPTS=${SSH_OPTS:-}
if [ -z "$SSH_KEY" ] && [ -n "${HOME:-}" ] && [ -r "$HOME/eink-emulator/build/ssh/id_ed25519" ]; then
    SSH_KEY=$HOME/eink-emulator/build/ssh/id_ed25519
fi

ASHELL=${ASHELL:-/mnt/base-us/veradroid-mini/boot/ashell.sh}
EPD_LOG=${EPD_LOG:-/dev/shm/veradroid-mini/epd.log}
VD_RUN=${VD_RUN:-/dev/shm/veradroid-mini}
WEREAD_PKG=${WEREAD_PKG:-com.tencent.weread.eink com.tencent.weread}
TAP_X=${TAP_X:-900}
TAP_Y=${TAP_Y:-720}
ALLOW_COLD=${ALLOW_COLD:-0}
ALLOW_ZERO_FRAMES=${ALLOW_ZERO_FRAMES:-0}

# ssh() needs one word per package: normalise the list to commas, the remote
# side turns it back into words.  (No paths below may contain whitespace.)
PKGS_CSV=$(printf '%s' "$WEREAD_PKG" | tr ' ' ',' | tr -s ',' | sed 's/^,//; s/,$//')
case "$PKGS_CSV" in
    ''|*,,*|*[!A-Za-z0-9._,]*) echo "flip-stress: invalid WEREAD_PKG: $WEREAD_PKG" >&2; exit 1 ;;
esac

TMP=${TMPDIR:-/tmp}/flip-stress.$$
cleanup() { rm -rf "$TMP"; }
trap cleanup 0
trap 'cleanup; exit 130' 1 2 15
mkdir -p "$TMP" || { echo "flip-stress: cannot create $TMP" >&2; exit 1; }

# ssh_run TIMEOUT REMOTE_CMD... ; reads stdin if the caller supplies a heredoc.
# SSH_OPTS is intentionally word-split (it is a user-supplied option list).
ssh_run() {
    _timeout=$1
    shift
    if [ -n "$SSH_KEY" ]; then
        set -- -i "$SSH_KEY" -p "$PORT" $SSH_OPTS \
            -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
            -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
            "$SSH_USER@$SSH_HOST" "$@"
    else
        set -- -p "$PORT" $SSH_OPTS \
            -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
            -o ServerAliveInterval=5 -o ServerAliveCountMax=3 \
            "$SSH_USER@$SSH_HOST" "$@"
    fi
    if [ "$_timeout" -gt 0 ] 2>/dev/null && command -v timeout >/dev/null 2>&1; then
        timeout "$_timeout" ssh "$@"
    else
        ssh "$@"
    fi
}

val() { sed -n "s/^$1=//p" "$2" 2>/dev/null | tail -n 1; }
# pull "key=N" out of a one-line status blob (e.g. vdshim.status)
field() { printf '%s' "$1" | sed -n "s/.*$2=\([0-9][0-9]*\).*/\1/p"; }
# signed decimal integer, so negative deltas survive
isint() {
    case "${1:-}" in
        ''|-) return 1 ;;
        -*) case "${1#-}" in ''|*[!0-9]*) return 1 ;; esac ;;
        *[!0-9]*) return 1 ;;
    esac
    return 0
}
delta() {
    if isint "$1" && isint "$2"; then
        echo $(( $2 - $1 ))
    else
        echo NA
    fi
}

say() { printf '%s\n' "$*"; }
row() { printf '%-30s %-14s %-14s %-14s\n' "$1" "$2" "$3" "$4"; }

say "== flip-stress: ${SSH_USER}@${SSH_HOST}:${PORT} N=${N} tap=${TAP_X},${TAP_Y} interval=0.8s =="

# ---------------------------------------------------------------------------
# 1. baseline snapshot
# ---------------------------------------------------------------------------
say "[1/4] baseline snapshot"
if ! ssh_run 40 sh -s "$ASHELL" "$PKGS_CSV" "$VD_RUN" "$EPD_LOG" > "$TMP/before.raw" <<'REMOTE'
ASHELL=$1; PKGS_CSV=$2; W=$3; EPD=$4
PKGS=$(printf '%s' "$PKGS_CSV" | tr ',' ' ')

printf '__VD_STRESS_BEGIN__\n'
printf 'host_kernel=%s\n' "$(uname -r 2>/dev/null)"
printf 'host_uptime_s=%s\n' "$(awk '{ print int($1) }' /proc/uptime 2>/dev/null)"
printf 'mem_available_kb=%s\n' "$(awk '/^MemAvailable:/{ print $2 }' /proc/meminfo 2>/dev/null)"
printf 'mem_free_kb=%s\n' "$(awk '/^MemFree:/{ print $2 }' /proc/meminfo 2>/dev/null)"
printf 'swap_free_kb=%s\n' "$(awk '/^SwapFree:/{ print $2 }' /proc/meminfo 2>/dev/null)"
printf 'vmstat_oom_kill=%s\n' "$(awk '/^oom_kill /{ print $2 }' /proc/vmstat 2>/dev/null)"

_cr=0
if [ -r "$W/pid" ]; then
    _p=$(cat "$W/pid" 2>/dev/null)
    if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then _cr=1; fi
fi
printf 'container_running=%s\n' "$_cr"

if [ -r "$EPD" ]; then
    printf 'epd_present=1\n'
    printf 'epd_lines=%s\n' "$(wc -l < "$EPD" 2>/dev/null | tr -d ' ')"
    printf 'epd_bytes=%s\n' "$(wc -c < "$EPD" 2>/dev/null | tr -d ' ')"
    printf 'epd_refresh=%s\n' "$(grep -c 'epd: .*mode=.*wfm=.*full=' "$EPD" 2>/dev/null || true)"
    printf 'epd_mtime=%s\n' "$(stat -c %Y "$EPD" 2>/dev/null || echo 0)"
else
    printf 'epd_present=0\n'
    printf 'epd_lines=0\nepd_bytes=0\nepd_refresh=0\nepd_mtime=0\n'
fi

DM=/tmp/vdstress-dmesg.$$
if dmesg > "$DM" 2>/dev/null; then printf 'dmesg_ok=1\n'; else printf 'dmesg_ok=0\n'; : > "$DM"; fi
printf 'dmesg_sigill=%s\n' "$(grep -icE 'sigill|illegal instruction|undefined instruction' "$DM" 2>/dev/null || true)"
printf 'dmesg_oom=%s\n' "$(grep -icE 'out of memory|oom-kill|killed process|lowmemorykiller' "$DM" 2>/dev/null || true)"
rm -f "$DM"

if sh "$ASHELL" sh -s "$PKGS" <<'ANDROID'
PKGS=$*
alive=0; pids=; threads=0; nmin=; nmax=; main_nice=; main_pid=

nice_of() {
    _s=$(cat "$1" 2>/dev/null) || return 1
    _s=${_s##*) }
    set -- $_s
    [ $# -ge 17 ] || return 1
    shift 16
    printf '%s' "$1"
}

for pkg in $PKGS; do
    for p in $(pidof "$pkg" 2>/dev/null); do
        alive=1
        pids="$pids $p"
        _cmd=$(tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | head -n 1)
        if [ -z "$main_pid" ] && [ "$_cmd" = "$pkg" ]; then main_pid=$p; fi
        _mn=$(nice_of "/proc/$p/stat") && [ -z "$main_nice" ] && main_nice=$_mn
        for t in /proc/$p/task/*; do
            [ -d "$t" ] || continue
            _n=$(nice_of "$t/stat") || continue
            threads=$(( threads + 1 ))
            if [ -z "$nmin" ] || [ "$_n" -lt "$nmin" ]; then nmin=$_n; fi
            if [ -z "$nmax" ] || [ "$_n" -gt "$nmax" ]; then nmax=$_n; fi
        done
    done
done

case "$pids" in ' '*) pids=${pids# } ;; esac
printf 'weread_alive=%s\n' "$alive"
printf 'weread_pids=%s\n' "$pids"
printf 'weread_threads=%s\n' "$threads"
printf 'weread_nice_min=%s\n' "${nmin:-NA}"
printf 'weread_nice_max=%s\n' "${nmax:-NA}"
printf 'weread_main_nice=%s\n' "${main_nice:-NA}"
printf 'weread_main_pid=%s\n' "$main_pid"

if command -v logcat >/dev/null 2>&1; then
    _lc=$(logcat -d -b crash -b main -t 1000 2>/dev/null)
    _lrc=$?
    if [ "$_lrc" -eq 0 ]; then printf 'logcat_ok=1\n'; else printf 'logcat_ok=0\n'; fi
    printf 'logcat_sigill=%s\n' "$(printf '%s\n' "$_lc" | grep -icE 'fatal signal 4|sigill|illegal instruction' 2>/dev/null || true)"
    printf 'logcat_oom=%s\n' "$(printf '%s\n' "$_lc" | grep -icE 'lowmemorykiller|out of memory|oom-kill|killed process|OutOfMemoryError' 2>/dev/null || true)"
else
    printf 'logcat_ok=0\nlogcat_sigill=0\nlogcat_oom=0\n'
fi

_vf=
if [ -r /data/local/tmp/vdshim.status ]; then
    _vf=/data/local/tmp/vdshim.status
elif [ -r /data/data/com.tencent.weread.eink/cache/vdshim.status ]; then
    _vf=/data/data/com.tencent.weread.eink/cache/vdshim.status
fi
if [ -n "$_vf" ]; then
    printf 'vdshim_status=%s\n' "$(tr '\n' ';' < "$_vf" 2>/dev/null)"
else
    printf 'vdshim_status=absent\n'
fi
ANDROID
then
    printf 'android_ok=1\n'
else
    printf 'android_ok=0\n'
fi
printf '__VD_STRESS_END__\n'
REMOTE
then
    echo "flip-stress: baseline snapshot failed (SSH rc=$?)" >&2
    exit 1
fi

sed -n '/^__VD_STRESS_BEGIN__$/,/^__VD_STRESS_END__$/p' "$TMP/before.raw" | tr -d '\r' > "$TMP/before"
b_android=$(val android_ok "$TMP/before")
b_container=$(val container_running "$TMP/before")
b_epd=$(val epd_present "$TMP/before")
b_alive=$(val weread_alive "$TMP/before")

if [ "$b_android" != 1 ] || [ "$b_container" != 1 ]; then
    echo "flip-stress: VeraDroid container / Android shell is not usable" \
         "(container_running=${b_container:-?} android_ok=${b_android:-?})" >&2
    echo "flip-stress: is VeraDroid running and is $ASHELL reachable?" >&2
    exit 1
fi
if [ "$b_epd" != 1 ]; then
    echo "flip-stress: EPD log not readable at $EPD_LOG" >&2
    exit 1
fi
if [ "$b_alive" != 1 ]; then
    if [ "$ALLOW_COLD" = 1 ]; then
        echo "flip-stress: WARNING: WeRead is not running before the test (ALLOW_COLD=1)" >&2
    else
        echo "flip-stress: WeRead is not running before the test; start it or set ALLOW_COLD=1" >&2
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# 2. stress: N taps, 0.8 s apart, on the remote host (one SSH session)
# ---------------------------------------------------------------------------
STRESS_TMO=$(( N * 10 + 60 ))
say "[2/4] sending ${N} taps (timeout ${STRESS_TMO}s)"
if ssh_run "$STRESS_TMO" sh -s "$N" "$ASHELL" "$TAP_X" "$TAP_Y" > "$TMP/stress.out" <<'REMOTE'
N=$1; ASHELL=$2; TX=$3; TY=$4

if sleep 0.8 2>/dev/null; then
    SLP=f
elif usleep 1000 2>/dev/null; then
    SLP=u
else
    SLP=i
fi
delay() {
    case "$SLP" in
        f) sleep 0.8 ;;
        u) usleep 800000 ;;
        *) sleep 1 ;;
    esac
}

i=0; ok=0; fail=0
while [ "$i" -lt "$N" ]; do
    if sh "$ASHELL" input tap "$TX" "$TY"; then
        ok=$(( ok + 1 ))
    else
        fail=$(( fail + 1 ))
    fi
    i=$(( i + 1 ))
    [ "$i" -lt "$N" ] && delay
done

case "$SLP" in f|u) iv=0.8 ;; *) iv=1 ;; esac
printf 'tap_ok=%s\n' "$ok"
printf 'tap_fail=%s\n' "$fail"
printf 'tap_interval=%s\n' "$iv"
printf 'tap_delay_impl=%s\n' "$SLP"
REMOTE
then
    STRESS_RC=0
else
    STRESS_RC=$?
    echo "flip-stress: tap session failed or timed out (rc=$STRESS_RC)" >&2
fi

tap_ok=$(val tap_ok "$TMP/stress.out")
tap_fail=$(val tap_fail "$TMP/stress.out")
tap_interval=$(val tap_interval "$TMP/stress.out")
tap_delay=$(val tap_delay_impl "$TMP/stress.out")
isint "$tap_ok" || tap_ok=0
isint "$tap_fail" || tap_fail=$N
[ -n "$tap_interval" ] || tap_interval=NA
[ -n "$tap_delay" ] || tap_delay=NA
say "      taps ok=${tap_ok} fail=${tap_fail} interval=${tap_interval}s (${tap_delay})"

# ---------------------------------------------------------------------------
# 3. final snapshot (same collector as the baseline)
# ---------------------------------------------------------------------------
say "[3/4] final snapshot (1s settle)"
sleep 1
if ! ssh_run 40 sh -s "$ASHELL" "$PKGS_CSV" "$VD_RUN" "$EPD_LOG" > "$TMP/after.raw" <<'REMOTE'
ASHELL=$1; PKGS_CSV=$2; W=$3; EPD=$4
PKGS=$(printf '%s' "$PKGS_CSV" | tr ',' ' ')

printf '__VD_STRESS_BEGIN__\n'
printf 'host_kernel=%s\n' "$(uname -r 2>/dev/null)"
printf 'host_uptime_s=%s\n' "$(awk '{ print int($1) }' /proc/uptime 2>/dev/null)"
printf 'mem_available_kb=%s\n' "$(awk '/^MemAvailable:/{ print $2 }' /proc/meminfo 2>/dev/null)"
printf 'mem_free_kb=%s\n' "$(awk '/^MemFree:/{ print $2 }' /proc/meminfo 2>/dev/null)"
printf 'swap_free_kb=%s\n' "$(awk '/^SwapFree:/{ print $2 }' /proc/meminfo 2>/dev/null)"
printf 'vmstat_oom_kill=%s\n' "$(awk '/^oom_kill /{ print $2 }' /proc/vmstat 2>/dev/null)"

_cr=0
if [ -r "$W/pid" ]; then
    _p=$(cat "$W/pid" 2>/dev/null)
    if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then _cr=1; fi
fi
printf 'container_running=%s\n' "$_cr"

if [ -r "$EPD" ]; then
    printf 'epd_present=1\n'
    printf 'epd_lines=%s\n' "$(wc -l < "$EPD" 2>/dev/null | tr -d ' ')"
    printf 'epd_bytes=%s\n' "$(wc -c < "$EPD" 2>/dev/null | tr -d ' ')"
    printf 'epd_refresh=%s\n' "$(grep -c 'epd: .*mode=.*wfm=.*full=' "$EPD" 2>/dev/null || true)"
    printf 'epd_mtime=%s\n' "$(stat -c %Y "$EPD" 2>/dev/null || echo 0)"
else
    printf 'epd_present=0\n'
    printf 'epd_lines=0\nepd_bytes=0\nepd_refresh=0\nepd_mtime=0\n'
fi

DM=/tmp/vdstress-dmesg.$$
if dmesg > "$DM" 2>/dev/null; then printf 'dmesg_ok=1\n'; else printf 'dmesg_ok=0\n'; : > "$DM"; fi
printf 'dmesg_sigill=%s\n' "$(grep -icE 'sigill|illegal instruction|undefined instruction' "$DM" 2>/dev/null || true)"
printf 'dmesg_oom=%s\n' "$(grep -icE 'out of memory|oom-kill|killed process|lowmemorykiller' "$DM" 2>/dev/null || true)"
rm -f "$DM"

if sh "$ASHELL" sh -s "$PKGS" <<'ANDROID'
PKGS=$*
alive=0; pids=; threads=0; nmin=; nmax=; main_nice=; main_pid=

nice_of() {
    _s=$(cat "$1" 2>/dev/null) || return 1
    _s=${_s##*) }
    set -- $_s
    [ $# -ge 17 ] || return 1
    shift 16
    printf '%s' "$1"
}

for pkg in $PKGS; do
    for p in $(pidof "$pkg" 2>/dev/null); do
        alive=1
        pids="$pids $p"
        _cmd=$(tr '\0' '\n' < "/proc/$p/cmdline" 2>/dev/null | head -n 1)
        if [ -z "$main_pid" ] && [ "$_cmd" = "$pkg" ]; then main_pid=$p; fi
        _mn=$(nice_of "/proc/$p/stat") && [ -z "$main_nice" ] && main_nice=$_mn
        for t in /proc/$p/task/*; do
            [ -d "$t" ] || continue
            _n=$(nice_of "$t/stat") || continue
            threads=$(( threads + 1 ))
            if [ -z "$nmin" ] || [ "$_n" -lt "$nmin" ]; then nmin=$_n; fi
            if [ -z "$nmax" ] || [ "$_n" -gt "$nmax" ]; then nmax=$_n; fi
        done
    done
done

case "$pids" in ' '*) pids=${pids# } ;; esac
printf 'weread_alive=%s\n' "$alive"
printf 'weread_pids=%s\n' "$pids"
printf 'weread_threads=%s\n' "$threads"
printf 'weread_nice_min=%s\n' "${nmin:-NA}"
printf 'weread_nice_max=%s\n' "${nmax:-NA}"
printf 'weread_main_nice=%s\n' "${main_nice:-NA}"
printf 'weread_main_pid=%s\n' "$main_pid"

if command -v logcat >/dev/null 2>&1; then
    _lc=$(logcat -d -b crash -b main -t 1000 2>/dev/null)
    _lrc=$?
    if [ "$_lrc" -eq 0 ]; then printf 'logcat_ok=1\n'; else printf 'logcat_ok=0\n'; fi
    printf 'logcat_sigill=%s\n' "$(printf '%s\n' "$_lc" | grep -icE 'fatal signal 4|sigill|illegal instruction' 2>/dev/null || true)"
    printf 'logcat_oom=%s\n' "$(printf '%s\n' "$_lc" | grep -icE 'lowmemorykiller|out of memory|oom-kill|killed process|OutOfMemoryError' 2>/dev/null || true)"
else
    printf 'logcat_ok=0\nlogcat_sigill=0\nlogcat_oom=0\n'
fi

_vf=
if [ -r /data/local/tmp/vdshim.status ]; then
    _vf=/data/local/tmp/vdshim.status
elif [ -r /data/data/com.tencent.weread.eink/cache/vdshim.status ]; then
    _vf=/data/data/com.tencent.weread.eink/cache/vdshim.status
fi
if [ -n "$_vf" ]; then
    printf 'vdshim_status=%s\n' "$(tr '\n' ';' < "$_vf" 2>/dev/null)"
else
    printf 'vdshim_status=absent\n'
fi
ANDROID
then
    printf 'android_ok=1\n'
else
    printf 'android_ok=0\n'
fi
printf '__VD_STRESS_END__\n'
REMOTE
then
    echo "flip-stress: final snapshot failed (SSH rc=$?)" >&2
    exit 1
fi

sed -n '/^__VD_STRESS_BEGIN__$/,/^__VD_STRESS_END__$/p' "$TMP/after.raw" | tr -d '\r' > "$TMP/after"

# ---------------------------------------------------------------------------
# 4. compare and report
# ---------------------------------------------------------------------------
say "[4/4] comparison"
b_lines=$(val epd_lines "$TMP/before");      a_lines=$(val epd_lines "$TMP/after")
b_bytes=$(val epd_bytes "$TMP/before");      a_bytes=$(val epd_bytes "$TMP/after")
b_refresh=$(val epd_refresh "$TMP/before");  a_refresh=$(val epd_refresh "$TMP/after")
b_mem=$(val mem_available_kb "$TMP/before"); a_mem=$(val mem_available_kb "$TMP/after")
b_swap=$(val swap_free_kb "$TMP/before");    a_swap=$(val swap_free_kb "$TMP/after")
b_oom=$(val vmstat_oom_kill "$TMP/before");  a_oom=$(val vmstat_oom_kill "$TMP/after")
b_dsig=$(val dmesg_sigill "$TMP/before");    a_dsig=$(val dmesg_sigill "$TMP/after")
b_doom=$(val dmesg_oom "$TMP/before");       a_doom=$(val dmesg_oom "$TMP/after")
b_lsig=$(val logcat_sigill "$TMP/before");   a_lsig=$(val logcat_sigill "$TMP/after")
b_loom=$(val logcat_oom "$TMP/before");      a_loom=$(val logcat_oom "$TMP/after")
b_threads=$(val weread_threads "$TMP/before"); a_threads=$(val weread_threads "$TMP/after")
b_nmin=$(val weread_nice_min "$TMP/before"); a_nmin=$(val weread_nice_min "$TMP/after")
b_nmax=$(val weread_nice_max "$TMP/before"); a_nmax=$(val weread_nice_max "$TMP/after")
b_main=$(val weread_main_nice "$TMP/before"); a_main=$(val weread_main_nice "$TMP/after")
b_main_pid=$(val weread_main_pid "$TMP/before"); a_main_pid=$(val weread_main_pid "$TMP/after")
b_vd=$(val vdshim_status "$TMP/before"); a_vd=$(val vdshim_status "$TMP/after")
b_vnm=$(field "$b_vd" neon_mask); a_vnm=$(field "$a_vd" neon_mask)
b_vnr=$(field "$b_vd" neon_row);  a_vnr=$(field "$a_vd" neon_row)
b_vfc=$(field "$b_vd" font_cache_mb); a_vfc=$(field "$a_vd" font_cache_mb)
[ -n "$b_vnm" ] || b_vnm=NA; [ -n "$a_vnm" ] || a_vnm=NA
[ -n "$b_vnr" ] || b_vnr=NA; [ -n "$a_vnr" ] || a_vnr=NA
[ -n "$b_vfc" ] || b_vfc=NA; [ -n "$a_vfc" ] || a_vfc=NA
a_alive=$(val weread_alive "$TMP/after")
a_container=$(val container_running "$TMP/after")
a_android=$(val android_ok "$TMP/after")
a_epd=$(val epd_present "$TMP/after")

for v in b_lines a_lines b_bytes a_bytes b_refresh a_refresh b_mem a_mem b_swap a_swap \
         b_oom a_oom b_dsig a_dsig b_doom a_doom b_lsig a_lsig b_loom a_loom \
         b_threads a_threads; do
    eval "isint \$$v" || eval "$v=NA"
done

d_lines=$(delta "$b_lines" "$a_lines")
d_bytes=$(delta "$b_bytes" "$a_bytes")
d_refresh=$(delta "$b_refresh" "$a_refresh")
d_mem=$(delta "$b_mem" "$a_mem")
d_swap=$(delta "$b_swap" "$a_swap")
d_oom=$(delta "$b_oom" "$a_oom")
d_dsig=$(delta "$b_dsig" "$a_dsig")
d_doom=$(delta "$b_doom" "$a_doom")
d_lsig=$(delta "$b_lsig" "$a_lsig")
d_loom=$(delta "$b_loom" "$a_loom")

row "metric" "before" "after" "delta"
row "EPD log lines" "$b_lines" "$a_lines" "$d_lines"
row "EPD refresh records" "$b_refresh" "$a_refresh" "$d_refresh"
row "EPD log bytes" "$b_bytes" "$a_bytes" "$d_bytes"
row "MemAvailable kB" "$b_mem" "$a_mem" "$d_mem"
row "SwapFree kB" "$b_swap" "$a_swap" "$d_swap"
row "WeRead alive" "${b_alive:-NA}" "${a_alive:-NA}" "-"
row "WeRead threads" "$b_threads" "$a_threads" "$(delta "$b_threads" "$a_threads")"
row "WeRead nice min/max" "${b_nmin:-NA}/${b_nmax:-NA}" "${a_nmin:-NA}/${a_nmax:-NA}" "-"
row "WeRead main nice" "${b_main:-NA}" "${a_main:-NA}" "-"
row "WeRead main pid" "${b_main_pid:-NA}" "${a_main_pid:-NA}" "-"
row "vdshim neon mask/row" "$b_vnm/$b_vnr" "$a_vnm/$a_vnr" "-"
row "vdshim font cache MB" "$b_vfc" "$a_vfc" "-"
row "vmstat oom_kill" "$b_oom" "$a_oom" "$d_oom"
row "dmesg SIGILL lines" "$b_dsig" "$a_dsig" "$d_dsig"
row "dmesg OOM lines" "$b_doom" "$a_doom" "$d_doom"
row "logcat SIGILL lines" "$b_lsig" "$a_lsig" "$d_lsig"
row "logcat OOM lines" "$b_loom" "$a_loom" "$d_loom"

# dmesg is a ring buffer; a lower after-count can mean wrap, not recovery.
if isint "$b_dsig" && isint "$a_dsig" && [ "$a_dsig" -lt "$b_dsig" ]; then
    say "WARNING: dmesg SIGILL counter went backwards (ring buffer wrapped)"
fi
if isint "$b_doom" && isint "$a_doom" && [ "$a_doom" -lt "$b_doom" ]; then
    say "WARNING: dmesg OOM counter went backwards (ring buffer wrapped)"
fi
if isint "$d_lines" && [ "$d_lines" -lt 0 ]; then
    say "WARNING: epd.log shrank (rotated/truncated); frame delta is unreliable"
fi

FAIL=0
REASON=
fail() { FAIL=1; REASON="${REASON}${REASON:+ }$1"; }

[ "$a_container" = 1 ] || fail "container_stopped"
[ "$a_android" = 1 ] || fail "android_shell_failed"
[ "$a_epd" = 1 ] || fail "epd_log_unreadable"
[ "$a_alive" = 1 ] || fail "weread_dead"
if [ "${b_alive:-0}" = 1 ] && [ -n "${b_main_pid:-}" ] && [ "$b_main_pid" != NA ]; then
    if [ -z "${a_main_pid:-}" ] || [ "$a_main_pid" = NA ]; then
        [ "$a_alive" = 1 ] && fail "weread_main_pid_gone"
    elif [ "$a_main_pid" != "$b_main_pid" ]; then
        fail "weread_restarted"
    fi
fi
[ "$tap_fail" -eq 0 ] || fail "tap_failures=$tap_fail"
[ "$STRESS_RC" -eq 0 ] || fail "tap_session_rc=$STRESS_RC"
[ $(( tap_ok + tap_fail )) -eq "$N" ] || fail "tap_count_mismatch"

isint "$d_oom" && [ "$d_oom" -gt 0 ] && fail "oom_kill+$d_oom"
isint "$d_doom" && [ "$d_doom" -gt 0 ] && fail "dmesg_oom+$d_doom"
isint "$d_loom" && [ "$d_loom" -gt 0 ] && fail "logcat_oom+$d_loom"
isint "$d_dsig" && [ "$d_dsig" -gt 0 ] && fail "dmesg_sigill+$d_dsig"
isint "$d_lsig" && [ "$d_lsig" -gt 0 ] && fail "logcat_sigill+$d_lsig"

if isint "$d_refresh" && [ "$d_refresh" -le 0 ] && [ "$tap_fail" -eq 0 ]; then
    if [ "$ALLOW_ZERO_FRAMES" = 1 ]; then
        say "WARNING: no new EPD refresh records (ALLOW_ZERO_FRAMES=1)"
    else
        fail "no_new_epd_frames"
    fi
fi

say ""
if [ "$FAIL" -eq 0 ]; then
    say "RESULT: PASS"
    say "RESULT_CODE=0"
    exit 0
fi

say "RESULT: FAIL ($REASON)"
case "$REASON" in
    *weread_dead*|*weread_restarted*|*weread_main_pid_gone*)
                                 say "RESULT_CODE=3"; exit 3 ;;
    *sigill*|*oom*)              say "RESULT_CODE=4"; exit 4 ;;
    *no_new_epd_frames*)         say "RESULT_CODE=5"; exit 5 ;;
    *)                           say "RESULT_CODE=2"; exit 2 ;;
esac
