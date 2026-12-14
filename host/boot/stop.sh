#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# 停止：先停宿主辅助进程，再 SIGKILL 容器 init（新 PID 命名空间的 1 号，一死内核杀掉整个命名空间），
# 卸载挂载，最后恢复 Kindle 界面。重复执行没关系。--stale：启动前清上次残留，不恢复 Kindle 界面。
VD=${VD:-$(cd "$(dirname "$0")/.." && pwd)}
. "$VD/boot/lib/common.sh"
. "$VD/boot/lib/container.sh"
# VD_STOP_REASON：调用方说明为什么停（安装器等）。父进程常常已经退出，光看父进程看不出是谁停的（用户诊断 632015）
STALE=; [ "${1:-}" = "--stale" ] && STALE=1
# --stale 的快速路径（社区报告：上一次退出得干干净净时，启动前这一段也要空转好几秒，单核上还和启动抢 CPU）。
# 判断一律从严，有一点拿不准就照旧走完整流程：
#  - $W 里只有完整停止以后本来就留着的东西（STALE_KEEP，下面的完整流程不碰它们）和这次启动自己的锁 starting；
#    pid 文件、显示通道 kfb、冻结组、模式标记……任何一个在都不算干净；
#  - 没有容器的挂载（$R、$SYS/ 下面；$SYS 本身是 common.sh 刚挂上的）、没有容器进程（unshare --in-ns、slirp4netns、
#    根目录在系统盘上的进程）；没有正在跑的完整 stop.sh。
# 干净时也不卸下系统盘：common.sh 刚挂上，卸下来 veradroid.sh 马上又要再挂一次（再跑一次 e2fsck）。
# 完整停止以后 $W 里还留着的（PW4 模拟器 0.8.13 实测）：常驻的自动更新 / 测试看守和它们的 pid、上次的日志和画面状态、
# 设置的副本。下面的完整流程不碰它们（input.log 除外：它只是删掉一个日志，触摸前端下次启动时重写）。
STALE_KEEP="usb-release.log appprof.pkg auto-update.sh autoupdate.pid bat.logt bat.start bgnice boot.retry docs.before docs.missing gestures inject input.log poem shutw.log splash.cells splash.last splash.t0 splash.txt ss.pid stop-shutdown.sh submodel tester-watch.sh testwatch.pid tz.android uiderr.lines vdkaf.log lifeline.fails lifeline.log lifeline.pid lifeline.sup.pid lifeline.try"
# Only exempt the governor files owned by the start holding the lock.
stale_clean() {
    sc_p=
    if read -r sc_p 2>/dev/null < "${VD_STOP_PIDF:-/tmp/veradroid-mini-stop.pid}"; then
        case "$sc_p" in ''|0|1|*[!0-9]*) return 1 ;; esac
        kill -0 "$sc_p" 2>/dev/null && return 2
    fi
    VD_KEEP_BOOT_GOV=
    sc_token=; sc_owner=; sc_keep=$STALE_KEEP
    if [ -n "${1:-}" ] && read -r sc_owner 2>/dev/null < "$W/starting/pid" &&
       [ "$sc_owner" = "$PPID" ] && read -r sc_token 2>/dev/null < "$W/cpu_gov.boot" &&
       [ "$sc_token" = "$1" ]; then
        sc_keep="$sc_keep cpu_gov.state cpu_gov.boot"
        VD_KEEP_BOOT_GOV=$sc_token
    fi
    [ -d "$W" ] && [ -r "$W" ] || return 1
    for sc_path in "$W"/* "$W"/.[!.]* "$W"/..?*; do
        [ -e "$sc_path" ] || [ -L "$sc_path" ] || continue
        sc_f=${sc_path##*/}
        for sc_k in starting $sc_keep; do [ "$sc_f" = "$sc_k" ] && continue 2; done
        return 1
    done
    awk -v r="$R" -v s="$SYS/" '$2 == r || index($2, r "/") == 1 || index($2, s) == 1 { f = 1 } END { exit f }' "${VD_MOUNTS:-/proc/mounts}" || return 1
    [ -d "$FZ" ] && return 1
    [ -e "${VD_ADBKEYS:-$SYS/data/misc/adb/adb_keys}" ] && return 1
    # pgrep status 1 means no match. Missing applets and errors are not clean.
    for sc_re in "^unshare -m -u -i -n -p -f -- sh .*--in-ns" "^[^ ]*slirp4netns .*--api-socket $W/slirp.sock"; do
        if pgrep -f "$sc_re" >/dev/null 2>&1; then return 1; else [ "$?" = 1 ] || return 1; fi
    done
    sc_roots=$(chroot_pids) || return 1
    [ -z "$sc_roots" ] || return 1
    return 0
}
VD_KEEP_BOOT_GOV=
if [ -n "$STALE" ]; then
    if stale_clean "${2:-}"; then
        t "stop --stale: nothing left from the previous run" >> "$LOG" 2>/dev/null
        exit 0
    elif [ "$?" = 2 ]; then
        # A normal stop already owns recovery. Never run teardown alongside it.
        exit 1
    fi
fi
# Load the rest only when teardown is necessary.
for m in settings memory memkeep freeze framework input network tester; do . "$VD/boot/lib/$m.sh"; done
[ "${1:-}" = "--stale" ] || { test_on && tup > $W/test.stop0 2>/dev/null; }
[ "${1:-}" = "--stale" ] || echo "[$(date +%H:%M:%S)] stop.sh called (parent $PPID: $(tr '\000' ' ' < /proc/$PPID/cmdline 2>/dev/null | cut -c1-120))${VD_STOP_REASON:+ reason: $VD_STOP_REASON}" >> $LOG

# 完整的 stop 和下一次启动不能叠在一起：负载高时 stop 可能跑很久，晚到的清理会删掉新一轮的 $W/fw、$W/kfb（kt5 模拟器实测）。
# veradroid.sh 启动前会等这个 pid 结束。放在 /tmp：$W 里的东西本脚本自己会删。
if [ -z "$STALE" ]; then
    _st_lock=/tmp/veradroid-mini-stop.lock
    if ! mkdir "$_st_lock" 2>/dev/null; then
        _st_op=$(cat /tmp/veradroid-mini-stop.pid 2>/dev/null)
        if [ -n "$_st_op" ] && [ "$_st_op" != "$$" ] && kill -0 "$_st_op" 2>/dev/null &&
           grep -q 'boot/stop\.sh' "/proc/$_st_op/cmdline" 2>/dev/null; then
            t "stop: another stop.sh (pid $_st_op) is already running, exiting" >> "$LOG" 2>/dev/null || true
            exit 0
        fi
        rmdir "$_st_lock" 2>/dev/null || true
        mkdir "$_st_lock" 2>/dev/null || true
    fi
    echo $$ > /tmp/veradroid-mini-stop.pid
    trap 'rm -f /tmp/veradroid-mini-stop.pid; rmdir /tmp/veradroid-mini-stop.lock 2>/dev/null || true' 0
fi
# 启动还没做完就叫停（KT5 用户：点了启动 8 秒左右就退出）：以前这里不管还在跑的 veradroid.sh，它照样往下把 Android 起了
# （模拟器 kt5-5182：stop.sh 在第 8 秒、容器在第 26 秒起来），而本脚本同时在恢复 Kindle 界面——两边各做一半，回 Kindle 要十几分钟。
# 先结束那个 veradroid.sh（只结束本脚本开始之前就在启动的那个、而且不是本脚本的祖先：veradroid.sh 自己出错时也调本脚本），
# 再往下杀容器、恢复 Kindle 界面。它已经起来的子进程（显示桥、输入、容器……）下面照常按 pid 收拾；framework_stop 在后台
# 停服务的那一段由 framework_start 叫停。
if [ -z "$STALE" ]; then
    sp=$(cat $W/starting/pid 2>/dev/null)
    if [ -n "$sp" ] && kill -0 "$sp" 2>/dev/null && grep -q "boot/veradroid.sh" /proc/$sp/cmdline 2>/dev/null; then
        a=$$; anc=" $$ "
        while [ -n "$a" ] && [ "$a" -gt 1 ] 2>/dev/null; do a=$(awk '/^PPid:/ {print $2}' /proc/$a/status 2>/dev/null); anc="$anc$a "; done
        s0=$(awk '{print $22}' /proc/$$/stat 2>/dev/null); s1=$(awk '{print $22}' /proc/$sp/stat 2>/dev/null)
        case "$anc" in *" $sp "*) ;; *)
            if [ -n "$s0" ] && [ -n "$s1" ] && [ "$s1" -le "$s0" ] 2>/dev/null; then
                kill "$sp" 2>/dev/null
                i=0; while kill -0 "$sp" 2>/dev/null && [ $i -lt 20 ]; do usleep 100000; i=$((i + 1)); done
                kill -9 "$sp" 2>/dev/null
                rm -f $W/starting/pid; rmdir $W/starting 2>/dev/null
                t "stop: a start was still in progress (veradroid.sh pid $sp): ended it first" >> $LOG 2>/dev/null
            fi ;;
        esac
    fi
fi
# --shutdown：Kindle 正在关机 / 重启（bin/vdshutwatch 调用）。停 Android、卸载系统盘，但不要再把 Kindle 界面拉起来
SHUT=; [ "${1:-}" = "--shutdown" ] && SHUT=1
# 关机时 /mnt/base-us 上的日志可能来不及落盘：每一步同时写进内核日志（串口 / dmesg 里能看到）
kmsg() { [ -n "$SHUT" ] && echo "veradroid-stop: $*" > /dev/kmsg 2>/dev/null; return 0; }
# Keep timing off the image so the trace itself cannot pin a mount.
stop_phase() {
    read -r stamp _ < /proc/uptime
    printf 'up=%s %s\n' "$stamp" "$*" >> /tmp/veradroid-mini-stop.log
    kmsg "$*"
}
stop_phase "begin ${1:-return}"
RS=; [ -f $W/restarting ] && RS=1

# Share one TERM grace period with the other helpers.
ps=
if read -r _vmp 2>/dev/null < "$W/vdmemd.pid"; then
    case "$_vmp" in ''|0|1|*[!0-9]*) ;; *) kill -TERM "$_vmp" 2>/dev/null && ps=$_vmp ;; esac
fi
rm -f "$W/vdmemd.pid" "$W/vdmemd.log"
[ -d "$FZ" ] && android_thaw 2>/dev/null          # 冻着的进程收不到 SIGKILL
type bg_thaw_all >/dev/null 2>&1 && bg_thaw_all 2>/dev/null
type net_resume >/dev/null 2>&1 && net_resume     # 冻结时停下的 slirp4netns（freeze.sh）：停着收不到 SIGTERM
# Collect full ancestor chain so saver_exit_check (grandchild of sleep_watch) never kills stop.sh itself.
anc=" $$ "
_ap=$$; _ai=0
while [ $_ai -lt 16 ]; do
    read -r _stat 2>/dev/null < "/proc/$_ap/stat" || break
    _rest=${_stat##*) }
    _rest=${_rest#* }
    _ap=${_rest%% *}
    case "$_ap" in ''|0|1|*[!0-9]*) break ;; esac
    anc="$anc$_ap "
    _ai=$((_ai + 1))
done
in_anc() { case "$anc" in *" $1 "*) return 0 ;; esac; return 1; }
# CONFIG_CHECKPOINT_RESTORE exposes direct children without a full
# /proc walk per helper. Older Kindle kernels fall back to pgrep.
stop_children() {
    if [ -r "/proc/$1/task/$1/children" ]; then
        _children=
        read -r _children 2>/dev/null < "/proc/$1/task/$1/children" || :
        printf '%s\n' "$_children"
    else
        pgrep -P "$1" 2>/dev/null
    fi
}
helpers="guard watchdog sleep lipc usb cmd boot afterboot slirp shutw compile aot"
for f in $helpers; do
    p=; read -r p 2>/dev/null < "$W/$f.pid" || [ -n "$p" ] || continue
    case "$p" in ''|0|1|*[!0-9]*) continue ;; esac
    # 先杀非祖先子进程（watchdog 的 sleep 20 / sleep_watch 的 lipc-wait-event / after_boot 等）
    case "$f" in
        guard|watchdog|sleep|lipc|usb|boot|afterboot|compile|aot)
            for c in $(stop_children "$p"); do
                for cc in $(stop_children "$c"); do
                    in_anc "$cc" && continue
                    kill "$cc" 2>/dev/null && ps="$ps $cc"
                done
                in_anc "$c" && continue
                kill "$c" 2>/dev/null && ps="$ps $c"
            done ;;
    esac
    in_anc "$p" && continue
    kill $p 2>/dev/null && ps="$ps $p"
done
for p in $(pgrep -f "lipc-wait-event .*com\.lab126\.hal usbPlugIn,usbPlugOut" 2>/dev/null); do kill $p 2>/dev/null && ps="$ps $p"; done
# 预编译的看守循环（compile_hold 起的，pid 在 compile.guard）也写 $LOG：一起停。工作进程看到 compile.quit 就不再开始新的等待
: > $W/compile.quit 2>/dev/null
p=$(cat $W/compile.guard 2>/dev/null); [ -n "$p" ] && kill $p 2>/dev/null && ps="$ps $p"
for p in $(pgrep -f "^unshare -m -u -i -n -p -f -- sh .*--in-ns" 2>/dev/null); do
    for c in $(stop_children "$p") $p; do kill -9 $c 2>/dev/null && ps="$ps $c"; done
done
i=0
while [ -n "$ps" ] && [ $i -lt 10 ]; do
    a=; for p in $ps; do kill -0 "$p" 2>/dev/null && a="$a $p"; done
    ps=$a
    [ -n "$ps" ] || break
    usleep 100000; i=$((i + 1))
done
# 网络自愈（net_heal_kick，最长几分钟）：子 shell 连同它起的 timeout / chroot / toybox / nc 一起停。只杀子 shell 的话
# 它们还要活几十秒，根目录和 stdout（$LOG）都在系统盘上，storage_umount 等不到就把系统盘留着挂（GitHub #5）。
# 先 STOP 住它，免得杀子进程的时候它又起新的
p=$(cat $W/netheal.lock/pid 2>/dev/null); [ -n "$p" ] || p=$(cat $W/netheal.pid 2>/dev/null)
if [ -n "$p" ] && ! in_anc "$p" && kill -STOP "$p" 2>/dev/null; then
    for c in $(stop_children "$p"); do
        for cc in $(stop_children "$c"); do
            for c3 in $(stop_children "$cc"); do kill $c3 2>/dev/null && ps="$ps $c3"; done
            kill $cc 2>/dev/null && ps="$ps $cc"
        done
        kill $c 2>/dev/null && ps="$ps $c"
    done
    kill $p 2>/dev/null && ps="$ps $p"; kill -CONT "$p" 2>/dev/null
fi
for p in $ps; do kill -9 $p 2>/dev/null; done
stop_phase "helpers stopped"
for p in $(pgrep -f "^[^ ]*slirp4netns .*--api-socket $W/slirp.sock" 2>/dev/null); do kill $p 2>/dev/null; done
set --
for f in $helpers; do set -- "$@" "$W/$f.pid"; done
rm -f "$@" "$W/hosts" "$W/idlefz" "$W/single_app.started" "$W/single_app.restarts" "$W/sa.wifi.bytes" "$W/epd.restarts" "$W/input.restarts"
rm -rf $W/appslim.lock $W/aot.out $W/compile.quit $W/compile.guard $W/compile.stale $W/compile.lock $W/compile.queue $W/compile.total $W/compile.index $W/booted $W/pkglist.stamp $W/wifi.rx $W/wifi.busy $W/wifi.dl
[ -n "$STALE" ] || [ "${VD_KEEP_RETRY:-0}" = 1 ] || rm -f $W/boot.retry
croot=$(chroot_root)        # legacy：容器根的 设备号:inode，要在删 $W/pid、杀 init 之前记下来（之后就读不到了）
input_stop
display_stop
# 共用网络模式下传书开着时放行过的端口（cmd.sh fwd_on）：撤掉，不让 Kindle 的防火墙一直开着这个口
case "$(cat $W/fwd.id 2>/dev/null)" in ipt:*) iptables -D INPUT -i "$(cut -d: -f3 $W/fwd.id)" -p tcp --dport "$(cut -d: -f2 $W/fwd.id)" -j ACCEPT 2>/dev/null ;; esac
# saver_*：屏保期间被停掉时 sleep.sh 来不及删；残留的 saver_frozen 让下一次运行的看门狗一直当作在屏保（不预编译、不应用设置、蓝牙按键全丢；PW6 真机遇到）
[ -f $W/adbfwd.ipt ] && iptables -D INPUT -i "$(cut -d: -f2 $W/adbfwd.ipt)" -p tcp --dport "$(cut -d: -f1 $W/adbfwd.ipt)" -j ACCEPT 2>/dev/null   # 无线调试（webadmin.sh）
rm -f $W/adbfwd.ipt $W/adbfwd.id $W/adb.until $X/ctl/adb.on $SYS/data/misc/adb/adb_keys 2>/dev/null
rm -rf $W/wa.lock.* 2>/dev/null
[ -f $W/fwd.ipt ] && iptables -D INPUT -i "$(cut -d: -f2 $W/fwd.ipt)" -p tcp --dport "$(cut -d: -f1 $W/fwd.ipt)" -j ACCEPT 2>/dev/null
rm -f $W/netheal.pid $W/net.sig $W/net.last $W/net.fail $W/netheal.sig $W/netheal.again $W/resolv.new
rm -rf $W/netheal.lock $W/unusable.since
rm -f $W/fwd.id $W/fwd.ipt $W/fwd.port $W/epd.log $W/pid $W/unshare.pid $W/frozen $W/saver_frozen $W/saver_nofreeze $W/slirp.sock $W/slirp.log $W/resolv.conf $W/input.log $W/input.err $W/cmd.tok $W/splash.on $W/weread.profile.aot.done
rm -rf $W/bgfz.lock $W/memfg.bg $W/memfg.bg.tmp* $W/memfg.frozen $W/memfg.frozen.tmp* $W/memfg.stopped $W/wifi.idle $W/wifi.idleoff $W/exiting $W/exit.ack $W/sleep.cur $W/sleep.ev.* $W/lastinput $W/lasttouch $W/memfg.cur

# legacy（3.0 内核，只有挂载命名空间）：容器进程不会随 init 一起消失，按“根目录和容器 init 相同”逐个杀；
# 挂载在私有挂载命名空间里，随它一起消失；下面的卸载只是兜底
if [ "$(cat $W/mode 2>/dev/null)" = chroot ] || [ ! -e /proc/self/ns/pid ]; then
    i=0
    cp=$(chroot_pids "$croot")
    while [ -n "$cp" ] && [ "$i" -lt 20 ]; do
        kill -CONT $cp 2>/dev/null; kill -9 $cp 2>/dev/null
        if [ "$i" -eq 0 ]; then usleep 50000; else usleep 200000; fi
        i=$((i + 1))
        cp=$(chroot_pids "$croot")
    done
    [ -z "$cp" ] || t "stop: container processes still alive: $cp"
    rm -f $W/mode
fi
# A single snapshot covers app tmpfs, binder and rootfs children.
# Never select unrelated mounts by leaf name. Leave SYS to storage_umount.
awk -v r="$R/" -v s="$SYS/" 'index($2,r)==1 || index($2,s)==1 {
    print length($2), $2
}' /proc/mounts | sort -rn | while read -r _ m; do
    umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || stop_phase "busy $m"
done
while grep -q " $R " /proc/mounts; do umount "$R" 2>/dev/null || umount -l "$R" || break; done
# Kindle 书库的 bind（$R$KLIB_MP，2026-11-13 事故后从 data/media/0/KindleLibrary 挪到根下）：在私有挂载命名空间里，
# 上面卸完之后宿主表里不应该再有。万一还在（容器进程没杀干净、unshare -m 失败等），这里大声记下来并再卸一次：
# 留着它，以后对 $SYS 的任何 rm -rf 都可能穿过去删到 Kindle 的书。
if grep -q " $R$KLIB_MP " /proc/mounts; then
    t "!!! stop: Kindle library still bound at $R$KLIB_MP on the host, unmounting"
    umount "$R$KLIB_MP" 2>/dev/null || umount -l "$R$KLIB_MP" 2>/dev/null
fi
freezer_cleanup
stop_phase "container mounts released"
# 多看在前台时换过的显示密度会存进 Android 的设置文件：容器已经没了，趁系统盘还挂着把它抹掉（appprof.sh；下次开机前还会再抹一次）
[ -f "$VD/boot/lib/appprof.sh" ] && . "$VD/boot/lib/appprof.sh" && appprof_density_scrub >> $LOG 2>&1
readahead_restore 2>/dev/null || true
loopdio_restore 2>/dev/null || true
dedup_stop 2>/dev/null || true
# zram_restore calls tune_restore (reading_tcp_restore, cpu_gov_restore),
# lmk_kernel_restore, ksm_restore and swapfile_off exactly once.
zram_restore
stop_phase "memory restored"
stop_mounts_released() {
    awk -v s="$SYS" -v r="$R" '
        $2==s || $2==r || index($2,s "/")==1 || index($2,r "/")==1 {busy=1}
        END {exit busy}
    ' /proc/mounts
}
# Drop inherited image-backed stdout/stderr before either unmount path.
for _stop_fd in 1 2; do
    case "$(readlink "/proc/$$/fd/$_stop_fd" 2>/dev/null)" in
        "$SYS"/*) exec >>/tmp/veradroid-mini-stop.log 2>&1; break ;;
    esac
done
if [ -n "$STALE" ]; then
    rm -rf "$W/kfb"
    sys_holders_kill
    storage_umount || exit 1
    stop_mounts_released || exit 1
    exit 0
fi
wifi_ps_restore
[ -z "$RS" ] && wifi_restore_iface
if [ -z "$RS" ] && [ -r "$W/fb0.rotate.orig" ]; then
    _fb_orig=$(cat "$W/fb0.rotate.orig" 2>/dev/null | tr -dc '0-9')
    if [ -n "$_fb_orig" ] && [ -w /sys/class/graphics/fb0/rotate ]; then
        echo "$_fb_orig" > /sys/class/graphics/fb0/rotate 2>/dev/null || true
    fi
    rm -f "$W/fb0.rotate.orig"
fi
[ -L /dev/shm/veradroid/kfb ] && [ "$(readlink /dev/shm/veradroid/kfb 2>/dev/null)" = "$X" ] && rm -f /dev/shm/veradroid/kfb 2>/dev/null || true
rm -f $W/cmdline $W/power.fifo
if [ -n "$RS" ]; then rm -f $W/restarting; elif [ -z "$SHUT" ]; then
    # Keep the upstream MTP-before-volumd and framework readiness checks.
    stop_phase "framework_start"
    framework_start
    stop_phase "framework returned"
fi
rm -f $W/usb.switched
[ -n "$SHUT" ] && vdkaf_stop 2>/dev/null      # Kindle 在关机：顶替框架的 vdkaf（KINDLE_UI=stop）不用再留
rm -rf $W/kfb
if [ -n "$SHUT" ]; then   # 关机时连自动更新也停掉（它的锁目录和日志在 /mnt/base-us 上）
    ap=$(cat $W/autoupdate.pid 2>/dev/null)
    [ -n "$ap" ] && { for c in $(pgrep -P "$ap" 2>/dev/null); do kill $c 2>/dev/null; done; kill "$ap" 2>/dev/null; }
fi
if [ -n "$SHUT" ]; then
    # 关机时：任何还开着 $VD/boot 里脚本的 VeraDroid 进程（漏记 pid 的子 shell 等）都会让 /mnt/base-us 卸不掉。
    # 只杀命令行里带 $VD/boot/ 的进程（都是 VeraDroid 自己的），本脚本跑的是 tmpfs 副本，不会误杀自己。
    for d in /proc/[0-9]*; do
        pid=${d#/proc/}; [ "$pid" = "$$" ] && continue
        case "$(tr '\000' ' ' < $d/cmdline 2>/dev/null)" in *"$VD/boot/"*) kill "$pid" 2>/dev/null && kmsg "killed leftover $pid" ;; esac
    done
    usleep 300000 2>/dev/null || sleep 1
fi
sys_holders_kill
stop_phase "storage_umount"
# 只在模拟器上验证过的机型：系统盘卸掉以前留一份宿主日志（去掉文件名），“上传测试结果”时系统盘不挂也能带上
test_on && [ -f $LOG ] && { mkdir -p $TDIR; tail -c 300000 $LOG | redact > $TDIR/veradroid-last.log; }
# common.sh syncs before unmount and retries busy mounts for up to 5s.
_stop_rc=0
storage_umount || _stop_rc=1
stop_phase "storage_umount returned"
if [ -n "$SHUT" ]; then
    t "shutdown: android stopped, system image released ($(grep -c " $SYS " /proc/mounts) mounts left)"
    kmsg "done; mounts left under $SYS: $(awk -v d="$SYS" '$2 == d || index($2, d "/") == 1 {printf "%s ", $2}' /proc/mounts); loop: $(losetup -a 2>/dev/null | grep -c veradroid)"
    # 还有谁占着 /mnt/base-us（诊断用）
    for d in /proc/[0-9]*; do
        h=$(ls -l $d/cwd $d/fd 2>/dev/null | grep -c "/mnt/base-us")
        [ "$h" -gt 0 ] && kmsg "holder ${d#/proc/} $(tr '\000' ' ' < $d/cmdline 2>/dev/null | cut -c1-100)"
    done
fi
# 自检：回到 Kindle 以后不应该再有任何东西占着用户存储、volumd 不应该还停着（common.sh 的 userstore_check）
[ -z "$SHUT" ] && [ -z "$RS" ] && { userstore_check stop; test_after_stop "$uc_line"; }
if [ -z "$SHUT" ] && [ -z "$RS" ] && [ -f "$VD/boot/lib/usbrelease.sh" ]; then
    . "$VD/boot/lib/usbrelease.sh"
    usbrelease_guard >/dev/null 2>&1 || { stop_phase "USB release unconfirmed"; _stop_rc=1; }
fi
stop_mounts_released || { stop_phase "container mounts remain"; _stop_rc=1; }
[ "$_stop_rc" = 0 ] || exit 1
stop_phase "finished"
echo stopped
