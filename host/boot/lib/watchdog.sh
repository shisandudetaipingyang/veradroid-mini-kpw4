# SPDX-License-Identifier: GPL-3.0-or-later
# 看门狗：每 10 秒看一次容器还在不在。桌面的命令走 lib/cmd.sh 的 FIFO（即时），这里只留旧的“命令文件”作后备：
#   $X/ctl/exit 返回 Kindle   $X/ctl/stop 关机   $X/ctl/restart 只重启系统   $X/ctl/diag 存诊断日志
# 诊断日志：存进 Android 存储的 Diagnostics/<时间>/，不含书的文件
diag_save() {
    d=$SYS/data/media/0/Diagnostics/$(date +%Y%m%d-%H%M%S)
    DIAG_LAST_DIR=$d
    mkdir -p $d && chmod 777 $SYS/data/media/0/Diagnostics $d 2>/dev/null
    {
        echo "VeraDroid diagnostics"
        date
        echo "model=$(cat $SYS/model 2>/dev/null)"
        echo "version=$(cat $SYS/version 2>/dev/null)"
        echo "firmware=$(head -1 /etc/prettyversion.txt 2>/dev/null)"
        echo "mode=$(cat $W/mode 2>/dev/null || echo namespace)"
        echo "kernel=$(uname -a 2>/dev/null)"
        echo "cmdline=$(cat /proc/cmdline 2>/dev/null)"
        echo "soc=$(cat /proc/device-tree/compatible 2>/dev/null | tr '\0' ' ')"
        echo "fb=$(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null)"
        _dbat=; for _bp in /sys/class/power_supply/*; do [ "$(cat "$_bp/type" 2>/dev/null)" = Battery ] && _dbat=$(cat "$_bp/capacity" 2>/dev/null) && [ -n "$_dbat" ] && break; done
        [ -n "$_dbat" ] || _dbat=$(lipc-get-prop com.lab126.powerd battLevel 2>/dev/null)
        echo "battery=$_dbat"
    } > $d/README.txt 2>/dev/null
    cp $LOG $d/veradroid.log 2>/dev/null
    cp $W/epd.log $d/epd.log 2>/dev/null
    cp $W/input.log $d/input.log 2>/dev/null
    # 停止 / 安装的记录不在 veradroid.log 里：用户诊断 632015 里更新后有一次“启动后 10 秒被停掉、再点启动 20 分钟没反应”，
    # 当时 stop.sh 和安装器写了什么没有带上来
    tail -c 65536 /tmp/veradroid-mini-stop.log > $d/stop.log 2>/dev/null
    # 诊断包里的文件名照旧（veradroid-install.log 等）：新位置 veradroid/logs/ 没有就取根目录老版本写的那份   (root-legacy: 只是诊断包里的名字)
    for f in install install-detail uninstall autoupdate fsck localupdate; do
        dsl=/mnt/base-us/veradroid-mini/logs/$f.log; [ -f "$dsl" ] || dsl=/mnt/base-us/veradroid-mini-$f.log   # root-legacy
        [ -f "$dsl" ] && tail -c 65536 "$dsl" | tr '\r' '\n' | grep -av '下载中' > "$d/veradroid-$f.log" 2>/dev/null
    done
    # 启动失败的原因（书库 / KUAL 每点一次记一行，vd_notice 的原因）和停止时的自检
    tail -c 65536 /mnt/base-us/veradroid-mini/logs/start.log > $d/start.log 2>/dev/null
    tail -c 32768 $VD/last-stop.log > $d/last-stop.log 2>/dev/null
    # 电量记录（energy.sh：最多每 10 分钟一行 时间 / 电量 / 充电 / 状态）：“待机掉电快”的诊断包里一直没有它。只取最后 64 KB
    tail -c 65536 $SYS/battery.log > $d/battery.log 2>/dev/null
    ls -la $VD/apps $VD/update 2>/dev/null > $d/kindle-apps-folder.txt
    # Full host-side picture, not a 300-line tail.
    dmesg > $d/kindle-dmesg.txt 2>/dev/null
    cat /proc/last_kmsg > $d/kindle-last_kmsg.txt 2>/dev/null
    cat /proc/meminfo > $d/kindle-meminfo.txt 2>/dev/null
    cat /proc/loadavg > $d/kindle-loadavg.txt 2>/dev/null
    cat /proc/interrupts > $d/kindle-interrupts.txt 2>/dev/null
    cat /proc/diskstats > $d/kindle-diskstats.txt 2>/dev/null
    cat /proc/mounts > $d/kindle-mounts.txt 2>/dev/null
    ps > $d/kindle-ps.txt 2>/dev/null
    df -h > $d/kindle-df.txt 2>/dev/null
    free > $d/kindle-free.txt 2>/dev/null
    # 前光：powerd 的亮度 / 自动亮度 / 传感器读数、sysfs 实际值、桌面看到的状态（“调亮度没反应”时要看）
    { for fl_k in flIntensity flMaxIntensity flRawIntensity flAuto alsLux currentAmberLevel; do echo "$fl_k=$(lipc-get-prop com.lab126.powerd $fl_k 2>&1)"; done
      for fl_d in /sys/class/backlight/*; do [ -d "$fl_d" ] && echo "${fl_d##*/}: brightness=$(cat $fl_d/brightness 2>/dev/null) actual=$(cat $fl_d/actual_brightness 2>/dev/null) max=$(cat $fl_d/max_brightness 2>/dev/null)"; done
      echo "-- ctl/status"; cat $X/ctl/status 2>/dev/null; } > $d/kindle-frontlight.txt 2>&1
    for f in version cmdline cpuinfo partitions filesystems modules devices buddyinfo vmstat zoneinfo slabinfo pagetypeinfo softirqs locks keys; do
        cat /proc/$f > $d/kindle-proc-$f.txt 2>/dev/null
    done
    cp -a /sys/fs/pstore "$d/kindle-pstore" 2>/dev/null || true
    for f in /var/log/messages /var/log/syslog; do
        [ -f "$f" ] && cp "$f" "$d/host-$(basename $f).txt" 2>/dev/null || true
    done
    # Android crash/ANR state is more useful than another summary dump.
    for x in anr tombstones system/dropbox log; do
        if [ -e "$SYS/data/$x" ]; then
            cp -a "$SYS/data/$x" "$d/android-$(echo $x | tr / -)" 2>/dev/null || true
        fi
    done
    if kill -0 "$P" 2>/dev/null && [ ! -f $W/frozen ]; then
        # Full Android state: all logcat buffers (main/system/crash/events/
        # kernel/radio), every dumpsys service, props, settings, network.
        adb_sh 'export PATH=/system/bin:/system/xbin; logcat -G 8M' >/dev/null 2>&1 || true
        adb_sh 'export PATH=/system/bin:/system/xbin; logcat -b all -d -v threadtime' > $d/android-logcat-all.txt 2>&1
        adb_sh 'export PATH=/system/bin:/system/xbin; logcat -b events -d -v threadtime' > $d/android-logcat-events.txt 2>&1
        adb_sh 'export PATH=/system/bin:/system/xbin; logcat -b crash -d -v threadtime' > $d/android-logcat-crash.txt 2>&1
        adb_sh 'export PATH=/system/bin:/system/xbin; getprop' > $d/android-getprop.txt 2>&1
        # 没开机完成（system_server 起不来、binder 不通）时 dumpsys / settings / pm 每条都只会留下一行
        # "Aborted"（用户诊断 001122、092A03：几十个 23 字节的文件）。日志和属性上面已经有了，这里只记一句。
        if ! grep -q '^\[sys.boot_completed\]: \[1\]' $d/android-getprop.txt 2>/dev/null; then
            echo "android has not finished booting: dumpsys skipped (see android-logcat-all.txt and android-tombstones)" > $d/android-NOT-BOOTED.txt
        else
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys' > $d/android-dumpsys-all.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys meminfo' > $d/android-meminfo.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys activity activities' > $d/android-activities.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys activity processes' > $d/android-processes.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys window' > $d/android-window.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys input' > $d/android-input.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys battery' > $d/android-battery.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys power' > $d/android-power.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys connectivity' > $d/android-connectivity.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys wifi' > $d/android-wifi.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys display' > $d/android-display.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys SurfaceFlinger' > $d/android-surfaceflinger.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys package com.tencent.weread.eink' > $d/android-weread-package.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; settings list global' > $d/android-settings-global.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; settings list secure' > $d/android-settings-secure.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; ip addr' > $d/android-ip.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; netstat -tunlp' > $d/android-netstat.txt 2>&1
            # AOSP 7.1 toolbox top -n 1 compares two back-to-back /proc/stat reads without sleeping first,
            # dividing by total_delta_time==0 (SIGFPE) and dropping bogus tombstones. Use host BusyBox top + Android ps -t.
            top -b -n 1 > $d/android-top.txt 2>&1 || true
            adb_sh 'export PATH=/system/bin:/system/xbin; ps -t' > $d/android-top-threads.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; ps -A -o USER,PID,PPID,VSZ,RSS,STAT,NAME' > $d/android-ps-all.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys -l' > $d/android-dumpsys-list.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys cpuinfo' > $d/android-cpuinfo.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys meminfo -a' > $d/android-meminfo-all.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys procstats --hours 6' > $d/android-procstats.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys batterystats --charged' > $d/android-batterystats.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys alarm' > $d/android-alarm.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys jobscheduler' > $d/android-jobscheduler.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys package' > $d/android-package-all.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys activity top' > $d/android-activity-top.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys gfxinfo com.veradroid.mini' > $d/android-gfx-home.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys gfxinfo com.tencent.weread.eink' > $d/android-gfx-weread.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys media.audio_flinger' > $d/android-audio.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys thermalservice' > $d/android-thermal.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys sensorservice' > $d/android-sensors.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys deviceidle' > $d/android-deviceidle.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys usagestats' > $d/android-usagestats.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; dumpsys diskstats' > $d/android-diskstats.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; df -h' > $d/android-df.txt 2>&1
            adb_sh 'export PATH=/system/bin:/system/xbin; mount' > $d/android-mounts.txt 2>&1
        fi
    fi
    t "diagnostics saved: $d"
}

# 返回 Kindle：RETURN_MODE=freeze 时冻结留在内存（再打开几秒），否则关掉。在哪个辅助进程里调都行，调完结束该进程。
do_exit() {
    touch $W/exit.ack 2>/dev/null       # action.sh exit_send：命令监听接到了
    # 同一时间只做一次（命令监听晚到的 exit 和 action.sh 的后备 --exit 可能都来）：锁里记着 pid，那个进程还在就不做
    de_me=
    [ -r /proc/self/stat ] && read -r de_me _ < /proc/self/stat
    [ -n "$de_me" ] || de_me=$(sh -c 'echo $PPID' 2>/dev/null)
    [ -n "$de_me" ] || de_me=$$
    if ! mkdir $W/exiting 2>/dev/null; then
        de_p=$(cat $W/exiting/pid 2>/dev/null)
        if [ -n "$de_p" ] && [ "$de_p" != "$de_me" ] && grep -q "veradroid.sh" /proc/$de_p/cmdline 2>/dev/null; then t "return to kindle already in progress (pid $de_p)"; exit 0; fi
    fi
    echo "$de_me" > $W/exiting/pid
    settings_load
    t "return to kindle requested"
    if [ -f "$W/direct-boot.active" ] && [ -f "$VD/boot/direct-boot/return-kindle.sh" ]; then
        t "return to kindle: direct-boot active, handing off to return-kindle.sh"
        log_release
        sh "$VD/boot/direct-boot/return-kindle.sh" >/dev/null 2>&1
        exit 0
    fi
    # 开机还没完成（卡在“扫描系统应用”之类）时用户要回 Kindle：不能把一个半截的 Android 冻结留着（下次点“启动”只会解冻出同一个卡住的 Android，
    # 而且 android_unusable 在开机中不判断）。存一份现场、记一次失败，然后完整停掉：下次启动是干净的冷启动。
    if [ ! -f $X/ctl/booted ] && [ ! -f $W/booted ] && alive $W/boot.pid; then
        t "return to kindle during boot: stopping Android completely (not freezing a half-booted system)"
        if type bw_diag >/dev/null 2>&1; then
            BW_DIAG_FAST=1 bw_diag "${last:-?}" "user left during boot" "" "" "" >/dev/null 2>&1
            bw_fail "${last:-?}" "0" "user-exit" >/dev/null 2>&1
        fi
        log_release; sh $VD/boot/stop.sh >/dev/null 2>&1
        exit 0
    fi
    if [ -f "$W/update.pending" ]; then
        t "return to kindle after online update: stopping Android cleanly so next start applies update"
        rm -f "$W/update.pending" 2>/dev/null || true
        log_release; sh $VD/boot/stop.sh >/dev/null 2>&1
        exit 0
    fi
    if [ "$RETURN_MODE" = freeze ] && [ -d $FZ ]; then
        touch $X/ctl/sleep
        # 多看在前台时换过的显示密度：冻结前换回默认（显示桥已经挡住，看不到重排；解冻时再按前台应用换回去，appprof.sh）
        type appprof_density_reset >/dev/null 2>&1 && appprof_density_reset
        if android_freeze; then
            touch $W/frozen
            reading_tcp_restore
            cpu_gov_tune_restore 2>/dev/null || true
            cpu_gov_restore force 2>/dev/null || true   # android_freeze 切到 powersave 是给屏保用的；回到 Kindle 界面要恢复原来的调速器
            input_release
            wifi_ps_restore 2>/dev/null || true   # 回到 Kindle：Wi-Fi 省电交还 Kindle（WIFI_PS=off / auto 临时关掉的）
            wifi_restore_iface 2>/dev/null || true   # 回到 Kindle：清除 disableInterfaces.wifi=(1)，避免原生 Kindle Wi-Fi 失效
            # 收集自身及祖先 PID：通过备用通道由 watchdog 自身调 do_exit() 时不能误杀自己（否则跳过 framework_start 导致 Kindle UI 卡死）
            de_anc=" $de_me "
            _ap=$de_me; _ai=0
            while [ $_ai -lt 16 ]; do
                _ap=$(awk '$1=="PPid:"{print $2; exit}' /proc/$_ap/status 2>/dev/null)
                case "$_ap" in ''|0|1|*[!0-9]*) break ;; esac
                de_anc="$de_anc$_ap "
                _ai=$((_ai + 1))
            done
            _de_skip=; de_k=$(cat $W/sleep.pid 2>/dev/null)
            [ -n "$de_k" ] && case "$de_anc" in *" $de_k "*) _de_skip=1 ;; esac
            [ -n "$_de_skip" ] || { type sleep_watch_stop >/dev/null 2>&1 && sleep_watch_stop; }
            _de_skip=; de_k=$(cat $W/usb.pid 2>/dev/null)
            [ -n "$de_k" ] && case "$de_anc" in *" $de_k "*) _de_skip=1 ;; esac
            [ -n "$_de_skip" ] || { type usb_watch_stop >/dev/null 2>&1 && usb_watch_stop; }   # 回到 Kindle：插线由 Kindle 自己处理
            for f in sleep lipc guard watchdog; do
                de_k=$(cat $W/$f.pid 2>/dev/null)
                case "$de_k" in ''|*[!0-9]*) continue ;; esac
                case "$de_anc" in *" $de_k "*) continue ;; esac
                kill "$de_k" 2>/dev/null
            done
            framework_start
            userstore_check freeze
            t "frozen, kindle ui back"
            exit 0
        fi
        t "freeze failed, stopping"
    fi
    log_release; sh $VD/boot/stop.sh >/dev/null 2>&1
    exit 0
}
# 调 stop.sh 之前先把自己的输出从系统盘上的 veradroid.log 挪开：stop.sh 不杀调用自己的进程，
# 这个打开的文件会让 loop 系统盘卸不掉（legacy PW3 模拟器实测；k49 同样的代码路径）。
log_release() { t "releasing the log on the system image (stop follows)"; exec >>/tmp/veradroid-mini-stop.log 2>&1; }
do_stop() { t "stop requested"; log_release; sh $VD/boot/stop.sh >/dev/null 2>&1; exit 0; }
do_restart() {
    t "restart requested"; touch $W/restarting
    log_release; sh $VD/boot/stop.sh >/dev/null 2>&1
    sh $VD/boot/veradroid.sh </dev/null >/dev/null 2>&1 &
    exit 0
}

# 内存盘（/dev/shm，占的是内存）里的日志：显示桥每刷一次写一行，开着几天能长到几 MB。超过上限就留后一半
log_cap() {   # log_cap <文件> <字节>
    [ -f "$1" ] || return 0
    sz=$(wc -c < "$1" 2>/dev/null || echo 0)
    [ "$sz" -gt "$2" ] 2>/dev/null || return 0
    tail -c $(($2 / 2)) "$1" > "$1.tmp" 2>/dev/null && cat "$1.tmp" > "$1"; rm -f "$1.tmp"
}
# /var 是 Kindle 的 64 MB tmpfs（/tmp 也指向 /var/tmp）。Kindle 的 fastmetrics 每 10 分钟把一批指标存成 /var/tmp/fm-out-<毫秒>
# （约 150 KB），由 tmd 上传后删掉。Android 在前台时 tmd 被我们停着（framework.sh 的 FW_BASE），批次只进不出；没注册 / 离线的
# Kindle 上 tmd 在也发不出去。PW6（.18，5.20.2）用了 5 天堆了 336 个、52 MB，/var 到了 87-93%。满了以后 Kindle 和我们往
# /tmp、/var/run、/var/log 写的东西全失败（停止日志、整包更新的下载、ssh、upstart 的状态文件），界面和返回都可能卡住。
# /var 用到 70% 以上时从最旧的批次删起，降到 60% 以下为止，最新的 20 个不动。只删这一种文件（Kindle 自己的遥测缓存，不是用户数据）。
var_used() { df -k /var 2>/dev/null | awk 'NR == 2 { sub("%", "", $5); print $5 + 0 }'; }
var_guard() {
    vu0=$(var_used); [ "${vu0:-0}" -ge 70 ] 2>/dev/null || return 0
    vl=$(ls /var/tmp 2>/dev/null | grep '^fm-out-[0-9]*$' | sort)
    vc=$(printf '%s\n' "$vl" | grep -c .); [ "$vc" -gt 20 ] || return 0
    vn=0
    for f in $(printf '%s\n' "$vl" | head -n $((vc - 20))); do
        [ -f "/var/tmp/$f" ] && [ ! -L "/var/tmp/$f" ] || continue
        rm -f "/var/tmp/$f"; vn=$((vn + 1))
        [ $((vn % 10)) = 0 ] && [ "$(var_used)" -lt 60 ] && break
    done
    t "var: /var was ${vu0}% full: removed $vn old Kindle metrics batches (/var/tmp/fm-out-*), now $(var_used)%"
}

# Sliding-window restart budget: resets counter after 120s healthy uptime;
# cools down 30s on rapid crash loops instead of permanently abandoning display/touch.
_sup_budget_ok() {
    _sb_name=$1
    read -r _sb_now _ < /proc/uptime 2>/dev/null || _sb_now=0
    _sb_now=${_sb_now%%.*}
    _sb_n=$(cat "$W/$_sb_name.restarts" 2>/dev/null || echo 0)
    _sb_t=$(cat "$W/$_sb_name.last_t" 2>/dev/null || echo 0)
    if [ "$_sb_t" -gt 0 ] 2>/dev/null && [ $((_sb_now - _sb_t)) -ge 120 ]; then
        _sb_n=0
    fi
    if [ "$_sb_n" -ge 3 ] && [ $((_sb_now - _sb_t)) -lt 30 ]; then
        return 1
    fi
    _sb_n=$((_sb_n + 1))
    echo "$_sb_n" > "$W/$_sb_name.restarts"
    echo "$_sb_now" > "$W/$_sb_name.last_t"
    return 0
}

helpers_supervise() {
    if [ -x "$VD/bin/veradroid-epd" ] && [ -f $W/epd.pid ] && ! alive $W/epd.pid; then
        if _sup_budget_ok epd; then
            n=$(cat $W/epd.restarts 2>/dev/null || echo 1)
            t "display bridge (pid $(cat $W/epd.pid)) gone, restarting it (window #$n); last log: $(tail -n 2 $W/epd.log 2>/dev/null | tr '\n' ' ')"
            cp $W/epd.log $W/epd.log.crashed 2>/dev/null
            settings_load
            display_start
            epd_send "$(epd_profile_lines)"
            epd_send ADAPTIVE ${KFB_ADAPTIVE:-0}
            epd_send HOLD ${KFB_HOLD:-0}
            epd_send_scroll
            epd_send REDRAW
        fi
    fi
    if [ -f $W/input.pid ] && ! alive $W/input.pid && [ ! -f $W/frozen ]; then
        if _sup_budget_ok input; then
            n=$(cat $W/input.restarts 2>/dev/null || echo 1)
            t "touch front end (pid $(cat $W/input.pid)) gone, restarting it (window #$n); last log: $(tail -n 2 $W/input.log 2>/dev/null | tr '\n' ' ')"
            cp $W/input.log $W/input.log.crashed 2>/dev/null
            if input_touch_start; then
                # 容器里的 /dev/input/event0、event1 是开机时绑进去的；Android 的 EventHub 在旧设备挂断时把它们删了，
                # 只有目录里出现新文件（inotify）才会再打开。按新设备的设备号在容器的 /dev/input 里建两个新节点
                ci=/proc/$(cat $W/pid 2>/dev/null)/root/dev/input   # 容器自己的 /dev（挂载命名空间里的 tmpfs），宿主的 $R/dev 看不到
                # 只删上次重启时我们自己建的那几个（记在 $W/input.nodes）：event10–15 也是蓝牙键盘 / 翻页器的节点（bt.sh），
                # 以前 rm event1[0-9] 会把它们一起删掉，触摸前端一重启蓝牙翻页器就失灵。新节点从 event20 起找没人用的名字。
                for e in $(cat $W/input.nodes 2>/dev/null); do case "$e" in event2[0-9]|event3[0-9]) rm -f "$ci/$e" 2>/dev/null ;; esac; done
                : > $W/input.nodes
                j=20; for d in $KFB_TOUCH $KFB_KEYS_VIRT; do
                    dn=$(cat /sys/class/input/${d##*/}/dev 2>/dev/null)
                    while [ -e $ci/event$j ] && [ $j -lt 39 ]; do j=$((j + 1)); done
                    # 建出来就要是 666：EventHub 收到 inotify 立刻打开，晚一步 chmod 就是 Permission denied
                    [ -n "$dn" ] && mknod -m 666 $ci/event$j c ${dn%%:*} ${dn##*:} 2>/dev/null && echo event$j >> $W/input.nodes
                    j=$((j + 1))
                done
                t "touch front end restarted: $KFB_TOUCH / $KFB_KEYS_VIRT handed to android as $(tr '\n' ' ' < $W/input.nodes)"
            else t "touch front end: restart failed"; fi
        fi
    fi
    # 蓝牙翻页桥（vdbtkeys）：以前没人看守，也不在 host_oom_protect 里——内存紧时被 OOM / lmk 杀掉，bt.pid 留着、进程没了，
    # 蓝牙键盘 / 翻页器静默失灵，只能重启 Kindle。有意关掉时 bt_stop 会删 bt.pid，不会被拉起来。每次开机最多 3 次。
    if [ -f $W/bt.pid ] && ! alive $W/bt.pid && [ ! -f $W/frozen ] && [ ! -f $W/restarting ] && type bt_late_start >/dev/null 2>&1; then
        n=$(cat $W/bt.restarts 2>/dev/null || echo 0)
        if [ "$n" -lt 3 ]; then
            echo $((n + 1)) > $W/bt.restarts
            t "bluetooth key bridge (pid $(cat $W/bt.pid)) gone, restarting it ($((n + 1))/3); last log: $(tail -n 2 $W/bt.log 2>/dev/null | tr '\n' ' ')"
            ( bt_late_start ) </dev/null >>${LOG:-/dev/null} 2>&1 &
        fi
    fi
    # KINDLE_UI=stop 期间 vdkaf 顶替 com.lab126.kaf：异常退出后电源键会永久失灵，立即拉起
    _wd_mode=
    IFS= read -r _wd_mode 2>/dev/null < "$FWD/mode" || :
    if [ "$_wd_mode" = stop ] && [ -f $W/vdkaf.pid ] && ! alive $W/vdkaf.pid && [ ! -f $W/frozen ] && [ ! -f $W/restarting ] && [ ! -f $W/saver_frozen ] && [ ! -f $W/idlefz ] && type vdkaf_start >/dev/null 2>&1; then
        n=$(cat $W/vdkaf.restarts 2>/dev/null || echo 0)
        if [ "$n" -lt 5 ]; then
            echo $((n + 1)) > $W/vdkaf.restarts
            t "fw: vdkaf (pid $(cat $W/vdkaf.pid)) gone, restarting it ($((n + 1))/5)"
            vdkaf_start
            host_oom_protect
        fi
    fi
    # vdmemd 异常退出（如被 OOM 杀掉）：兜底向所有残留 T 态容器进程发 SIGCONT 防止永久卡死，并拉起 vdmemd
    if [ "${VDMEMD:-1}" != 0 ] && [ -x "$VD/bin/vdmemd" ] && [ -f $W/vdmemd.pid ] && ! alive $W/vdmemd.pid && [ ! -f $W/frozen ] && [ ! -f $W/restarting ]; then
        if [ ! -f $W/saver_frozen ] && [ ! -f $W/idlefz ]; then
            for _vp in $(ns_pids 2>/dev/null); do
                case "$(sed 's/.*) //' /proc/$_vp/stat 2>/dev/null)" in T*) kill -CONT "$_vp" 2>/dev/null ;; esac
            done
        fi
        n=$(cat $W/vdmemd.restarts 2>/dev/null || echo 0)
        if [ "$n" -lt 5 ]; then
            echo $((n + 1)) > $W/vdmemd.restarts
            t "vdmemd (pid $(cat $W/vdmemd.pid)) gone, thawed stopped apps and restarting ($((n + 1))/5)"
            ( cd / && exec env VDMEMD_FREEZE="${VDMEMD_FREEZE:-1}" VDMEMD_PARASITE="${VDMEMD_PARASITE:-1}" VDMEMD_EXCLUDE="${VDMEMD_EXCLUDE:-}" IDLE_FREEZE_EXCLUDE="${IDLE_FREEZE_EXCLUDE:-}" "$VD/bin/vdmemd" -w "$W" -x "$X" -i 1000 --touch-ts "$X/touch_ts" ) </dev/null >>$W/vdmemd.log 2>&1 &
            echo $! > "$W/vdmemd.pid"
            host_oom_protect
        fi
    fi
}

# 看门狗自己的看守（社区报告：watchdog.pid 只写不读）。看门狗没了（OOM、崩溃、被误杀），命令监听、显示桥 / 触摸前端的重启、
# Android 退出后的收尾就都没人管了，只能重启 Kindle。start_helpers 起这个循环：每 30 秒看一眼，Android 还活着、没冻结、
# 没有 stop.sh 在跑时把看门狗拉起来（每次运行最多 5 次）。冻结（do_exit 有意停掉看门狗）、Android 没了、正在停止 / 重启时自己退出；
# stop.sh 和 do_exit 按 guard.pid 停它，解冻时 start_helpers 重起。
wd_guard() {
    wg_n=0
    while :; do
        sleep ${WD_GUARD_S:-30}
        kill -0 "$P" 2>/dev/null || break
        [ -f $W/frozen ] || [ -f $W/restarting ] && break
        wg_s=
        IFS= read -r wg_s 2>/dev/null < /tmp/veradroid-mini-stop.pid || :
        [ -n "$wg_s" ] && kill -0 "$wg_s" 2>/dev/null && break
        alive $W/watchdog.pid && continue
        [ $wg_n -ge 5 ] && { t "guard: watchdog gone again after $wg_n restarts, giving up"; break; }
        wg_n=$((wg_n + 1))
        t "guard: watchdog (pid $(cat $W/watchdog.pid 2>/dev/null)) is gone, restarting it ($wg_n/5)"
        watchdog &
        echo $! > $W/watchdog.pid
    done
}
# 电量同步（port of 86f2394）：nocap_mount 去掉 healthd 的 CAP_WAKE_ALARM 以后它建不起周期定时器（timerfd CLOCK_BOOTTIME_ALARM，
# 没有 CAP_WAKE_ALARM 就 EPERM），Android 的电量只在驱动偶尔发的电池 uevent 时更新：应用里的状态栏、桌面的电量停在几小时前。
# 没冻结时每 BAT_POKE_S 秒（默认 60）、刚解冻后的第一轮，给电池写一条 change uevent，healthd 照常重读并广播；
# 不用定时器、不挂唤醒源，冻结时不发（休眠不受影响）。
bat_poke_tick() {
    bp_now=
    IFS=' .' read -r bp_now _bp_rest 2>/dev/null < "${BAT_UPTIME:-/proc/uptime}" || :
    case "$bp_now" in ''|*[!0-9]*) return 0 ;; esac
    [ $((bp_now - ${BAT_POKE_T:-0})) -ge ${BAT_POKE_S:-180} ] || return 0
    BAT_POKE_T=$bp_now
    for bp_d in ${BAT_PS_DIR:-/sys/class/power_supply}/*; do
        _bp_type=
        IFS= read -r _bp_type 2>/dev/null < "$bp_d/type" || :
        [ "$_bp_type" = Battery ] && [ -w $bp_d/uevent ] || continue
        # Oasis 2/3 & KPW4 max77796-battery/uevent 有 31 行属性（加内核头尾 35 对），原生 powerd parse_uevent 固定 32 槽无边界检查，写 change 会堆越界 SIGABRT
        [ "$(wc -l < $bp_d/uevent 2>/dev/null || echo 0)" -ge 28 ] && continue
        echo change > $bp_d/uevent 2>/dev/null
    done
    return 0
}
# 宿主自己的进程不让内核的 lowmemorykiller 挑中（port of 70b67b0c）。它们是从 veradroid.sh 继承的 oom_score_adj 0，和 Android
# 前台应用同一档：512 MB 机型换页卡死时内核按“同一档里最大的”挑，命令监听 / 触摸前端 / 显示桥 / 看门狗被杀，就只剩强制重启。
# 都很小（合计几 MB），给 -800。启动 / 解冻时（start_helpers）和看门狗每一轮各做一次。HOST_OOM_ADJ= 空 关掉。
host_oom_protect() {
    [ -n "${HOST_OOM_ADJ--800}" ] || return 0
    for ho_n in cmd watchdog guard sleep input epd slirp vdkaf shutw bt usb vdmemd; do
        ho_p=
        IFS= read -r ho_p 2>/dev/null < "$W/$ho_n.pid" || :
        case "$ho_p" in ''|*[!0-9]*) continue ;; esac
        ho_adj=
        IFS= read -r ho_adj 2>/dev/null < "/proc/$ho_p/oom_score_adj" || :
        [ "$ho_adj" = "${HOST_OOM_ADJ--800}" ] || echo "${HOST_OOM_ADJ--800}" > /proc/$ho_p/oom_score_adj 2>/dev/null
    done
    # The active watchdog loop runs single_app_guard after bgnice_tick.
    [ "${1:-}" = host-only ] || { type single_app_protect >/dev/null 2>&1 && single_app_protect 2>/dev/null || true; }
    return 0
}
# Wait for the replacement server to finish booting before sending thresholds once.
watch_system_server() {
    [ -f "$W/booted" ] && [ -n "$1" ] || return 0
    _wd_ss=
    IFS= read -r _wd_ss 2>/dev/null < "$W/ss.pid" || :
    [ "$1" != "$_wd_ss" ] || return 0
    [ "$(adb_sh_t 5 'getprop sys.boot_completed' 2>/dev/null | tr -d '\r\n')" = 1 ] || return 0
    echo "$1" > "$W/ss.pid" || return 0
    t "system_server restarted ($_wd_ss -> $1): re-tuning lmkd"
    ( lmk_tune; trust_unlock ) </dev/null >>"$LOG" 2>&1 &
}
# cmd_listen 在独立进程中写盘 $SYS/settings.conf，watchdog 按 mtime 检测变化并仅在变更时重载，
# 避免 wifi_ps_tick / net_watch_tick 等继续沿用开机时的旧环境变量。
wd_conf_stamp() {
    [ -f "$1" ] || return 0
    _wd_stamp=$(stat -c '%i:%s:%Y' "$1" 2>/dev/null) || _wd_stamp=
    case "$_wd_stamp" in
        ''|*[!0-9:]*|:*|*::*|*:) ;;
        *:*:*) printf '%s\n' "$_wd_stamp"; return 0 ;;
    esac
    # Small text file. A content fallback also catches same-second replacements.
    cat "$1" 2>/dev/null
}

wd_settings_sync() {
    [ -n "$SYS" ] || return 0
    _wm=$(wd_conf_stamp "$SYS/settings.conf") || return 0
    if [ "$_wm" != "$wd_conf_mt" ]; then
        wd_conf_mt=$_wm
        type settings_load >/dev/null 2>&1 && settings_load
    fi
}
# 单应用模式看守：保护主进程（vdkeep + oom_score_adj=-500）；若进程意外消失且非面板/设置前台，
# 5 分钟内最多自动拉起 3 次（避免用户卡在空白等待屏），反复崩溃则安全返回 Kindle 书库。
single_app_guard() {
    type single_app_active >/dev/null 2>&1 && single_app_active || return 0
    [ -f "$W/booted" ] && [ -f "$W/single_app.started" ] || return 0
    [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ] || [ -f "$W/idlefz" ] || [ -f "$W/restarting" ] || [ -d "$W/exiting" ] && return 0
    if pidof "$SINGLE_APP" >/dev/null 2>&1; then
        type single_app_protect >/dev/null 2>&1 && single_app_protect 2>/dev/null || :
        return 0
    fi
    _sag_top=$(adb_sh_t 5 'dumpsys window windows 2>/dev/null | grep -E "mCurrentFocus|mFocusedApp"' 2>/dev/null)
    case "$_sag_top" in
        *PanelActivity*|*MiniPanelActivity*|*InstallPromptActivity*|*HostSettingsActivity*|*AppDisplayActivity*|*WifiActivity*|*StorageActivity*|*TransferActivity*|*StoreActivity*|*BluetoothActivity*)
            return 0 ;;
    esac
    read -r _sag_now _ < /proc/uptime; _sag_now=${_sag_now%%.*}
    _sag_cnt=0
    : > "$W/single_app.restarts.tmp"
    if [ -f "$W/single_app.restarts" ]; then
        while read -r _sag_t; do
            case "$_sag_t" in ''|*[!0-9]*) continue ;; esac
            if [ $((_sag_now - _sag_t)) -lt 300 ] 2>/dev/null; then
                echo "$_sag_t" >> "$W/single_app.restarts.tmp"
                _sag_cnt=$((_sag_cnt + 1))
            fi
        done < "$W/single_app.restarts"
    fi
    if [ "$_sag_cnt" -lt 3 ]; then
        echo "$_sag_now" >> "$W/single_app.restarts.tmp"
        mv -f "$W/single_app.restarts.tmp" "$W/single_app.restarts" 2>/dev/null || true
        t "[single-app] $SINGLE_APP died unexpectedly, relaunching ($((_sag_cnt + 1))/3 in 5m)"
        adb_sh_t 10 "monkey -p $SINGLE_APP -c android.intent.category.LAUNCHER 1" >/dev/null 2>&1 || true
        type single_app_protect >/dev/null 2>&1 && single_app_protect
        return 0
    fi
    rm -f "$W/single_app.restarts.tmp"
    t "[single-app] $SINGLE_APP died repeatedly (>=3 in 5m), returning to Kindle"
    do_exit
}
# Self-healing network guard: ensures hostnet is always valid (atomic write, never truncated)
# and DNS is re-applied whenever wlan0 IP changes or link recovers. One net-check process on the healthy Rust path.
net_guard_tick() {
    [ -f "$W/booted" ] || return 0
    [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ] || [ -f "$W/idlefz" ] && return 0
    _ng_d=wlan0
    if type wifi_dev >/dev/null 2>&1; then
        _ng_d=$(wifi_dev) || _ng_d=wlan0
    fi
    [ -d "/sys/class/net/$_ng_d" ] || return 0
    # v6.2 Rust fast-path when bin/veradroidd is installed
    if [ -x "${VD:-/mnt/base-us/veradroid-mini}/bin/veradroidd" ] && [ -e "$X/hostnet" ]; then
        if "${VD:-/mnt/base-us/veradroid-mini}/bin/veradroidd" net-check "$X/hostnet" "$_ng_d" >/dev/null 2>&1; then
            return 0
        fi
    fi
    _ng_st=
    IFS= read -r _ng_st 2>/dev/null < "/sys/class/net/$_ng_d/operstate" || :
    [ "$_ng_st" = up ] || { NET_GUARD_SIG=down; return 0; }
    _ng_addr=$(ip -4 -o addr show dev "$_ng_d" 2>/dev/null) || _ng_addr=
    read -r _ng_idx _ng_name _ng_family _ng_ip _ng_rest <<EOF
$_ng_addr
EOF
    [ -n "$_ng_ip" ] || { NET_GUARD_SIG=noip; return 0; }
    _ng_hn_ok=1
    if [ -e "$X/hostnet" ]; then
        # Same anchored keys as ^(addr|ip)= and ^dns=, including an unterminated last line.
        _ng_a=0 _ng_dns=0
        while IFS= read -r _ng_line || [ -n "$_ng_line" ]; do
            case "$_ng_line" in addr=*|ip=*) _ng_a=1 ;; dns=*) _ng_dns=1 ;; esac
            [ "$_ng_a$_ng_dns" = 11 ] && break
        done 2>/dev/null < "$X/hostnet" || :
        [ "$_ng_a$_ng_dns" = 11 ] || _ng_hn_ok=0
    elif [ ! -c /dev/net/tun ]; then
        _ng_hn_ok=0
    fi
    if [ "$_ng_ip" = "${NET_GUARD_SIG:-}" ] && [ "$_ng_hn_ok" = 1 ]; then
        return 0
    fi
    # Link recovered, IP changed, or hostnet missing/truncated -> heal atomically
    if command -v iw >/dev/null 2>&1; then
        iw dev "$_ng_d" set power_save off 2>/dev/null || true
    fi
    if [ "$_ng_hn_ok" = 0 ] || [ "$_ng_ip" != "${NET_GUARD_SIG:-}" ]; then
        if type hostnet_write >/dev/null 2>&1; then
            hostnet_write 2>/dev/null || true
        fi
        type dns_apply >/dev/null 2>&1 && dns_apply 2>/dev/null || true
        NET_GUARD_SIG="$_ng_ip"
        t "net-guard: healed network (iface=$_ng_d ip=$_ng_ip hostnet_ok=$_ng_hn_ok)"
    fi
    return 0
}

# 单应用模式可选积极 Wi-Fi 省电（SINGLE_APP_AUTOWIFI=1）：无网络传输时立即开启 wlan0 power_save
single_app_autowifi_tick() {
    type single_app_active >/dev/null 2>&1 && single_app_active || return 0
    [ "${SINGLE_APP_AUTOWIFI:-0}" = 1 ] || return 0
    [ -f "$W/fwd.id" ] && return 0
    if [ -f "$W/dl.active" ]; then
        _saw_mt=$(stat -c %Y "$W/dl.active" 2>/dev/null || echo 0)
        case "$_saw_mt" in ''|*[!0-9]*) _saw_mt=0 ;; esac
        [ $(( $(date +%s) - _saw_mt )) -lt 35 ] 2>/dev/null && return 0
    fi
    _saw_d=$(type wifi_dev >/dev/null 2>&1 && wifi_dev || echo wlan0)
    [ -d "/sys/class/net/$_saw_d" ] || return 0
    read -r _saw_now _ < /proc/uptime; _saw_now=${_saw_now%%.*}
    _saw_rx=0; [ -r "/sys/class/net/$_saw_d/statistics/rx_bytes" ] && read -r _saw_rx < "/sys/class/net/$_saw_d/statistics/rx_bytes"
    _saw_tx=0; [ -r "/sys/class/net/$_saw_d/statistics/tx_bytes" ] && read -r _saw_tx < "/sys/class/net/$_saw_d/statistics/tx_bytes"
    _saw_b=$(( ${_saw_rx:-0} + ${_saw_tx:-0} ))
    _saw_pt=; _saw_pb=
    [ -r "$W/sa.wifi.bytes" ] && read -r _saw_pt _saw_pb _ < "$W/sa.wifi.bytes"
    echo "$_saw_now $_saw_b" > "$W/sa.wifi.bytes"
    [ -n "$_saw_pt" ] || return 0
    _saw_dt=$((_saw_now - _saw_pt))
    [ "$_saw_dt" -gt 0 ] && [ $(( (_saw_b - ${_saw_pb:-0}) / _saw_dt )) -ge "${SINGLE_APP_WIFI_BPS:-4096}" ] 2>/dev/null && return 0
    if type wifi_ps_state >/dev/null 2>&1 && [ "$(wifi_ps_state)" != on ]; then
        if { command -v iw >/dev/null 2>&1 && iw dev "$_saw_d" set power_save on 2>/dev/null; } || iwconfig "$_saw_d" power on 2>/dev/null; then
            rm -f "$W/wifi.ps" 2>/dev/null || true
            t "[single-app] autowifi: enabled power_save on $_saw_d"
        fi
    fi
    return 0
}
# Keep the panel resident. Only inspect IME visibility under memory pressure.
turbo_bg_trim_tick() {
    type lowmem_ram >/dev/null 2>&1 && lowmem_ram || return 0
    [ -f "$W/booted" ] || return 0
    [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ] || [ -f "$W/idlefz" ] && return 0
    read -r _tt_now _ 2>/dev/null < "${VD_TEST_PROC:-/proc}/uptime" || return 0; _tt_now=${_tt_now%%.*}
    case "$_tt_now" in ''|*[!0-9]*) return 0 ;; esac
    if [ "${WD_TRIM_LAST:-0}" -gt 0 ] 2>/dev/null && [ $((_tt_now - WD_TRIM_LAST)) -lt 120 ]; then
        return 0
    fi
    memory_pressure || { WD_TRIM_SINCE=0; return 0; }
    pidof com.tencent.weread.eink >/dev/null 2>&1 || { WD_TRIM_SINCE=0; return 0; }
    # Host and guest share PIDs on PW4. Refuse missing/ambiguous samples.
    _tt_pid=$(pidof com.veradroid.ime 2>/dev/null) || _tt_pid=
    case "$_tt_pid" in ''|*[!0-9]*) WD_TRIM_SINCE=0; return 0 ;; esac
    if [ "$_tt_pid" != "${WD_TRIM_PID:-}" ]; then
        WD_TRIM_PID=$_tt_pid WD_TRIM_RSS=0 WD_TRIM_SINCE=0
    fi
    _tt_rss=0
    while read -r _tt_key _tt_val _tt_unit; do
        [ "$_tt_key" = VmRSS: ] || continue
        case "$_tt_val" in ''|*[!0-9]*) break ;; esac
        [ "$_tt_unit" = kB ] && _tt_rss=$_tt_val
        break
    done 2>/dev/null < "${VD_TEST_PROC:-/proc}/$_tt_pid/status" || :
    # Require >28 MiB and at least 2 MiB of growth after a successful trim.
    if [ "$_tt_rss" -le 28672 ] || [ "$_tt_rss" -lt $(( ${WD_TRIM_RSS:-0} + 2048 )) ]; then
        WD_TRIM_SINCE=0
        return 0
    fi
    if [ "${WD_TRIM_SINCE:-0}" -le 0 ]; then WD_TRIM_SINCE=$_tt_now; return 0; fi
    [ $((_tt_now - WD_TRIM_SINCE)) -ge 30 ] || return 0
    _tt_win=$(adb_sh_t 5 'dumpsys window windows 2>/dev/null | grep -E "mCurrentFocus=|mFocusedApp="; dumpsys input_method 2>/dev/null | grep "mInputShown="' 2>/dev/null) || _tt_win=
    case "$_tt_win" in *mInputShown=false*) ;; *) WD_TRIM_SINCE=0; return 0 ;; esac
    case "$_tt_win" in
        *com.tencent.weread.eink*)
            case "$_tt_win" in
                *MiniPanelActivity*|*InstallPromptActivity*|*mInputShown=true*)
                    WD_TRIM_SINCE=0
                    return 0 ;;
            esac ;;
        *)
            WD_TRIM_SINCE=0
            return 0 ;;
    esac
    WD_TRIM_SINCE=0
    [ "$(pidof com.veradroid.ime 2>/dev/null)" = "$_tt_pid" ] || return 0
    WD_TRIM_LAST=$_tt_now
    if adb_sh_t 10 'am send-trim-memory com.veradroid.ime RUNNING_LOW' >/dev/null 2>&1; then
        WD_TRIM_RSS=$_tt_rss
        t "[turbo] trimmed VeraIME (RUNNING_LOW) rss=${_tt_rss}kB"
    fi
    return 0
}
reading_wifi_tick() {
    type wifi_ps_tick >/dev/null 2>&1 || return 0
    # Keep auto mode responsive between chapters without changing saved preferences.
    if [ "${MODEL_SUB:-}" = pw4 ] && [ "${SINGLE_APP:-}" = com.tencent.weread.eink ] &&
       [ "${WIFI_PS:-auto}" = auto ] && [ "${SINGLE_APP_AUTOWIFI:-0}" != 1 ] &&
       { [ -f "$W/single_app.started" ] || [ "${1:-}" = boot ] || [ "${1:-}" = dispatch ] || [ -f "$W/splash.on" ]; }; then
        if { [ -f "$X/ctl/sleep" ] && [ "${1:-}" != boot ] && [ ! -f "$W/splash.on" ]; } ||
           [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ] || [ -f "$W/saver_nofreeze" ] || [ -f "$W/idlefz" ]; then
            type wifi_ps_restore >/dev/null 2>&1 && wifi_ps_restore
        else
            WIFI_PS=off wifi_ps_tick
        fi
    else
        wifi_ps_tick
    fi
}

watchdog() {
    # PERF: poll every 60s while frozen to cut host wakeups. FIFO cmd.sh still handles UI.
    # MEM: re-apply kernel LMK each tick (lab126 can reset minfree).
    wd_conf_mt=
    [ -z "$SYS" ] || wd_conf_mt=$(wd_conf_stamp "$SYS/settings.conf")
    wd_tick=0
    while :; do
        if [ -f $W/saver_frozen ] || [ -f $W/frozen ]; then sleep_for=60; else sleep_for=20; fi
        sleep $sleep_for
        kill -0 $P 2>/dev/null || { t "system exited"; [ ! -f $W/booted ] && type safety_fail >/dev/null 2>&1 && safety_fail "system exited before boot_completed"; log_release; sh $VD/boot/stop.sh >/dev/null 2>&1; break; }
        wd_tick=$((wd_tick + 1))
        wd_settings_sync
        if [ -f "$W/wifi.ps" ] && { [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ]; }; then
            type wifi_ps_restore >/dev/null 2>&1 && wifi_ps_restore
        fi
        lmk_kernel_tune 2>/dev/null || true
        if [ $((wd_tick % 3)) -eq 1 ] || [ $sleep_for -ge 60 ]; then
            if [ -f "$W/single_app.started" ] && [ -f "$W/booted" ] && [ "$sleep_for" = 20 ] &&
               [ ! -f "$W/idlefz" ] && [ ! -f "$W/restarting" ]; then
                host_oom_protect host-only
            else
                host_oom_protect
            fi
            var_guard; pm_pending_guard
            log_cap $W/epd.log 262144; log_cap $W/input.log 131072; log_cap $W/input.err 65536
        fi
        if [ ! -f $W/frozen ] && [ ! -f $W/restarting ]; then
            if [ -f $W/sleep.pid ] && ! alive $W/sleep.pid && type sleep_watch >/dev/null 2>&1; then
                t "sleep watch (pid $(cat $W/sleep.pid 2>/dev/null)) gone, restarting it"
                sleep_watch &
                echo $! > $W/sleep.pid
                host_oom_protect
            fi
            if [ ! -f $W/splash.on ] && { [ -f $W/saver_frozen ] || [ -f $W/saver_nofreeze ] || [ -f $X/ctl/sleep ]; } && type sleep_state >/dev/null 2>&1 && [ "$(sleep_state)" = active ]; then
                sleep_reconcile
            fi
        fi
        if [ ! -f $W/saver_frozen ] && [ ! -f $W/frozen ]; then
            # 命令监听没了（FIFO 建不起来、被杀）：桌面的“返回 Kindle”、设置、手势全都没反应，只能重启 Kindle。重新起一个。
            alive $W/cmd.pid || { t "cmd listener gone, restarting it"; cmd_listen & echo $! > $W/cmd.pid; }
            # 显示桥 / 触摸前端没了（崩溃、被 OOM 杀掉）：以前没人管，屏幕永远停在最后一帧，或者 Android 再也收不到触摸，
            # 只能重启 Kindle。重新起一个（每次开机各最多 3 次，再多就是程序本身起不来，留给诊断）。
            helpers_supervise
            # 桌面 / 输入法不换出、后台应用定时停止（memkeep.sh）
            type mem_keep_tick >/dev/null 2>&1 && { mem_keep_tick; bg_stop_tick; wifi_idle_tick; }
            # system_server 重启（Watchdog 杀掉后软重启）以后 ActivityManager 会把 lmkd 的门槛写回原厂的大屏手机档，
            # 512 MB 机型上前台的微信读书又会被反复杀掉（用户诊断 092A03）。pid 变了就重新设一次。
            ss=$(pidof system_server 2>/dev/null) || ss=
            ss=${ss%% *}
            if [ -n "$ss" ]; then
                _wd_stat=
                IFS= read -r _wd_stat 2>/dev/null < "/proc/$ss/stat" || :
                case "${_wd_stat##*) }" in
                    T*) t "watchdog: system_server ($ss) stuck in T state while unfrozen, sending SIGCONT"; kill -CONT $(ns_pids 2>/dev/null) 2>/dev/null ;;
                esac
            fi
            watch_system_server "$ss"
        fi
        [ -f $W/saver_frozen ] || [ -f $W/frozen ] || { { [ -f $X/home/settings.new ] || [ -f $X/ctl/settings.new ]; } && settings_apply; }
        # Wi-Fi 省电（network.sh）、新装 / 更新的应用排队预编译（compile.sh）、电量记录（energy.sh）
        if [ ! -f $W/saver_frozen ] && [ ! -f $W/frozen ]; then
            reading_wifi_tick
            single_app_autowifi_tick
            type net_watch_tick >/dev/null 2>&1 && net_watch_tick    # Kindle 的网络变了 / 定时：从 Android 里查一次网络（network.sh）
            net_guard_tick
            [ -f $W/booted ] && type bgnice_tick >/dev/null 2>&1 && bgnice_tick     # 后台应用降优先级（bgnice.sh）
            [ -f $W/booted ] && type compile_watch >/dev/null 2>&1 && compile_watch
            [ -f $W/booted ] && type appslim_tick >/dev/null 2>&1 && appslim_tick
            single_app_guard
            turbo_bg_trim_tick
            if [ -s "$W/single_app.started" ] && [ ! -f "$W/weread.profile.aot.done" ] &&
               type weread_profile_aot_tick >/dev/null 2>&1; then
                read -r _wd_now _ < /proc/uptime
                if [ "${_wd_now%%.*}" -ge "${_wd_aot_next:-0}" ]; then
                    _wd_aot_next=$(( ${_wd_now%%.*} + 30 ))
                    weread_profile_aot_tick
                fi
            fi
        fi
        type bat_log >/dev/null 2>&1 && bat_log
        if [ -f $W/saver_frozen ] || [ -f $W/frozen ]; then BAT_POKE_T=0; else bat_poke_tick; fi
        # 无线调试到时间自动关（webadmin.sh）。冻结时跳过，解冻后立刻触发
        [ -f $W/saver_frozen ] || [ -f $W/frozen ] || [ -f $W/idlefz ] || { type wa_adb_tick >/dev/null 2>&1 && wa_adb_tick; }
        # 系统盘快满了就自动扩（storage.sh）。冻结时不做。
        [ -f $W/saver_frozen ] || [ -f $W/frozen ] || { type st_auto_tick >/dev/null 2>&1 && st_auto_tick; }
        # 书 / 媒体目录放在 Kindle 空间时，vfat 掉线要把目录盖成只读空目录（media.sh）
        [ -f $W/saver_frozen ] || [ -f $W/frozen ] || { type media_guard >/dev/null 2>&1 && media_guard; }
        # 桌面的备用通道（fix/input-display-1126，同 pw6 / k49）：ctl/cmd 没人读时，桌面把用户点的 回 Kindle / 重启 / 关机 / 诊断 写成它自己
        # 目录里的空文件（$X/home 只有桌面能写，ctl/ 它写不了），这里换成 ctl 里的同名请求，下面照常处理
        for hr_f in diag stop restart exit; do
            [ -f $X/home/$hr_f ] && [ ! -L $X/home/$hr_f ] || continue
            rm -f $X/home/$hr_f; : > $X/ctl/$hr_f; t "desktop request '$hr_f' via the fallback file (command listener did not take it)"
        done
        if [ -f $X/home/fullupdate ] && [ ! -L $X/home/fullupdate ]; then
            rm -f $X/home/fullupdate; : > $X/ctl/fullupdate; t "desktop request 'fullupdate' via the fallback file (command listener did not take it)"
        fi
        if [ -f $X/ctl/diag ]; then
            rm -f $X/ctl/diag
            if mkdir "$W/diag.lock" 2>/dev/null; then
                ( trap 'rmdir "$W/diag.lock" 2>/dev/null || true' EXIT; diag_save; touch $X/ctl/diag.done && chmod 644 $X/ctl/diag.done 2>/dev/null ) </dev/null >>$LOG 2>&1 &
            else
                t "diag_save already running, skipping concurrent request"
            fi
        fi
        [ -f $X/ctl/fullupdate ] && { rm -f $X/ctl/fullupdate; type do_fullupdate >/dev/null 2>&1 && do_fullupdate; }
        [ -f $X/ctl/stop ] && { rm -f $X/ctl/stop; do_stop; }
        [ -f $X/ctl/restart ] && { rm -f $X/ctl/restart; do_restart; }
        [ -f $X/ctl/exit ] && { rm -f $X/ctl/exit; do_exit; }
    done
}
