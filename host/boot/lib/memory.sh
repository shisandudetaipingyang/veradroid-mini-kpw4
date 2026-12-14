# SPDX-License-Identifier: GPL-3.0-or-later
# 内存：Kindle 没有 swap。运行期间用内核自带的 zram 做压缩 swap，停止时恢复 swappiness，zram 本身不撤
# （swapoff 要把换出去的页读回来，会拖很久）。zram 的大小只能在它空闲时改。
# 小内存机型（PW5/KT5/KT6，512 MB）：lab126 4.9 内核的启发式 overcommit 拒绝“大于当前可用内存”的单块私有可写映射，
# ART 的 256 MB 堆（memfd + MAP_PRIVATE）和 zygote fork 都会被拒 → zygote 无限崩溃。运行期间改为 1，停止时恢复。
# 957 MB 的 PW6（5.15 内核）不受影响，不改。
overcommit_on() {
    mt=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
    # 4.x 及更老的内核一律开（同 host/k49 4609bda：Scribe 上 zram 满、shmem 高时启发式 overcommit 拒了 zygote 的 fork，
    # 微信读书开书时起 :seg 进程失败、整个包被 force-stop）。legacy 的 3.0 / 4.1 机型本来都在 700 MB 以下，这里只是把规则写全
    case "$(uname -r)" in [1-4].*) ;; *) [ -n "$mt" ] && [ "$mt" -lt 700000 ] || return 0 ;; esac
    [ -f $W/overcommit.state ] || cat /proc/sys/vm/overcommit_memory > $W/overcommit.state
    echo 1 > /proc/sys/vm/overcommit_memory && t "low ram ${mt}kB: overcommit_memory=1"
}
overcommit_restore() {
    [ -f $W/overcommit.state ] || return 0
    cat $W/overcommit.state > /proc/sys/vm/overcommit_memory
    rm -f $W/overcommit.state
}
# Kernel LMK (drivers/staging/android/lowmemorykiller.c) is what actually kills
# processes on lab126 4.9. The log "cache X is below limit Y for oom_adj Z"
# comes from the kernel module, NOT lmkd. vdlmk only talks to the lmkd socket;
# ActivityManager often logs "Error writing to lowmemorykiller socket", and the
# stock large-screen table stays (adj0=72MB, adj100=92MB, adj200=108MB).
# User 092A032524017 (Kindle 2022 / KT5, 485 MB): 8× foreground WeRead kills.
# 停止 / 返回 Kindle 时要把 Kindle 原来的那一套改回去（lmk_kernel_restore，zram_restore 调用）：以前只改不回，Android 停了以后
# Kindle 自己一直带着 8 MB 的门槛跑到下次重启——内存紧时内核 LMK 不再提前杀后台进程，Kindle 的界面 / 书库程序被拖进
# 反复回收、卡死，严重时看门狗整机重启（2026-11-21 社区“用完微信读书 Kindle 无限重启”排查时发现；不是重启循环的直接原因）。
LMK_SYS=${LMK_SYS:-/sys/module/lowmemorykiller/parameters}
lmk_kernel_tune() {
    # 看门狗每轮都调：没有内核 LMK 的机器（PW4 等 4.1 内核，只有 lmkd）先返回，不读 meminfo；值已经是我们的就不再写（GitHub #30）
    [ -f "$LMK_SYS/minfree" ] || return 0
    mt=$(awk '/^MemTotal:/{print $2}' ${LMK_MEMINFO:-/proc/meminfo})
    [ -n "$mt" ] && [ "$mt" -lt 700000 ] || return 0
    mf=$LMK_SYS/minfree
    ad=$LMK_SYS/adj
    [ -f "$mf" ] || return 0
    # 第一次改之前记下 Kindle 原来的值（看门狗每一轮都会再调一次：已经记过就不再记，免得把我们自己的值当成原值）
    lk_new=; [ -f $W/lmk.state ] || { { cat "$mf"; [ -f "$ad" ] && cat "$ad"; } > $W/lmk.state.tmp 2>/dev/null && mv -f $W/lmk.state.tmp $W/lmk.state && lk_new=1; }
    lk_cur=; read -r lk_cur < "$mf" 2>/dev/null
    [ "$lk_cur" = 2048,3072,4096,8192,14336,16384 ] && [ -f $W/lmk.state ] && return 0
    echo 2048,3072,4096,8192,14336,16384 > "$mf" 2>/dev/null || return 1
    [ -f "$ad" ] && echo 0,100,200,300,900,906 > "$ad" 2>/dev/null || true
    [ -n "$lk_new" ] && t "lmk: kernel minfree 8/12/16/32/56/64MB (stock $(head -n 1 $W/lmk.state) saved, restored on stop)"
    return 0
}
lmk_kernel_restore() {
    [ -f $W/lmk.state ] || return 0
    { read lk_mf; read lk_ad; } < $W/lmk.state
    # 先 adj 后 minfree（内核按下标配对；两组数量一样，顺序无所谓，只要两个都写回）
    [ -n "$lk_ad" ] && [ -f $LMK_SYS/adj ] && echo "$lk_ad" > $LMK_SYS/adj 2>/dev/null
    [ -n "$lk_mf" ] && echo "$lk_mf" > $LMK_SYS/minfree 2>/dev/null && t "lmk: kernel minfree restored to the Kindle's $lk_mf"
    rm -f $W/lmk.state
    return 0
}

# heap + low_ram props. Must run before the container starts (build.prop is read by zygote).
# Do NOT raise 512 MB devices to 256m/512m (that was a PW6-oriented fix and causes LMK kills).
heap_fix() {
    f=$R/system/build.prop
    [ -f "$f" ] || return 0
    mt=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
    _hf_kv=""
    if [ -n "$mt" ] && [ "$mt" -lt 700000 ]; then
        set -- $(heap_values); hg=$1; hs=$2
        _hs_start=${HEAP_START:-24m}
        _heap_prop dalvik.vm.heapstartsize "$_hs_start"
        _heap_prop dalvik.vm.heapgrowthlimit $hg
        _heap_prop dalvik.vm.heapsize $hs
        _heap_prop dalvik.vm.heapminfree ${HEAP_MINFREE:-3m}
        _heap_prop dalvik.vm.heapmaxfree ${HEAP_MAXFREE:-10m}
        _heap_prop dalvik.vm.dex2oat-Xmx ${DEX2OAT_XMX:-128m}
        _heap_prop dalvik.vm.dex2oat-threads 1
        _heap_prop dalvik.vm.image-dex2oat-threads 1
        [ "${ART_ISA_A9:-1}" = 1 ] && { _heap_prop dalvik.vm.isa.arm.variant cortex-a9; _heap_prop dalvik.vm.isa.arm.features default; }
        [ "${ART_NORELOCATE:-0}" = 1 ] && _heap_prop dalvik.vm.extra-opts -Xnorelocate
        _heap_prop dalvik.vm.heaptargetutilization 0.75
        _heap_prop ro.config.low_ram true
        _heap_prop ro.config.max_starting_bg ${MAX_STARTING_BG:-2}
        _heap_prop ro.sys.fw.bg_apps_limit 2
        # 关掉 userdebug 镜像的 StrictMode 调试报告，避免慢盘开机卡死主线程。
        _heap_prop persist.sys.strictmode.disable true
        [ "${COMPILE_BIG_LOW:-on}" = off ] || _heap_prop pm.dexopt.first-boot verify-at-runtime
        t "low ram ${mt}kB: heap ${_hs_start}/$hg/$hs + ro.config.low_ram=true"
    else
        if grep -q '^dalvik.vm.heapgrowthlimit=128m$' "$f"; then
            _heap_prop dalvik.vm.heapgrowthlimit 256m
            _heap_prop dalvik.vm.heapsize 512m
            t "heap limit raised to 256m/512m (was 128m)"
        fi
    fi
    if type single_app_active >/dev/null 2>&1 && single_app_active; then
        _heap_prop ro.logd.size 16K
        _heap_prop debug.sf.nobootanimation 1
    fi
    if [ -n "$mt" ] && [ "$mt" -lt 700000 ]; then
        _heap_prop dalvik.vm.jitmaxsize ${JIT_MAXSIZE:-8m}
    else
        _heap_prop dalvik.vm.jitmaxsize 8m
    fi
    _heap_prop dalvik.vm.usejit true
    _heap_prop dalvik.vm.usejitprofiles true
    _heap_prop dalvik.vm.jitthreshold 1500
    _heap_prop persist.sys.scrollingcache 3
    _heap_props_write || t "[turbo] ART property write failed"
    model_prop_fix "$f"
}

# Model props can reset dirty regions and caches. Finish before zygote starts.
reading_hwui_apply() {
    f=$R/system/build.prop
    [ -f "$f" ] || return 0
    _hf_kv=""
    read -r _hf_label mt _ < /proc/meminfo
    [ "$_hf_label" = MemTotal: ] || mt=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
    if [ -n "$mt" ] && [ "$mt" -lt 700000 ]; then
        _heap_prop debug.hwui.render_dirty_regions true
        if [ "${MODEL_SUB:-}" = pw4 ]; then
            # Keep 502 MB PW4 HWUI caches lean so 74 MB speed base.odex stays resident without major-fault thrashing.
            _heap_prop ro.hwui.texture_cache_size 16
            _heap_prop ro.hwui.texture_cache_flushrate 0.6
            _heap_prop ro.hwui.layer_cache_size 10
        else
            _heap_prop ro.hwui.texture_cache_size 16
            _heap_prop ro.hwui.layer_cache_size 10
        fi
        _heap_prop ro.hwui.shape_cache_size 2
        _heap_prop ro.hwui.text_small_cache_width 1024
        # 1024x1024 (+512 KB) holds ~600 300-PPI CJK glyphs so book open does not overflow FreeType mid-page.
        _heap_prop ro.hwui.text_small_cache_height 1024
        _heap_prop ro.hwui.text_large_cache_width 2048
        _heap_prop ro.hwui.text_large_cache_height 1024
    else
        _heap_prop ro.hwui.texture_cache_size 24
        _heap_prop ro.hwui.layer_cache_size 16
    fi
    _heap_prop ro.hwui.r_buffer_cache_size 2
    _heap_prop ro.hwui.path_cache_size 4
    _heap_prop ro.hwui.gradient_cache_size 1
    _heap_prop ro.hwui.drop_shadow_cache_size 2
    if _heap_props_write; then
        t "[turbo] reading HWUI props applied after model defaults"
    else
        t "[turbo] HWUI property write failed"
    fi
}

_heap_prop() {
    _hf_kv="${_hf_kv}${1}=${2}
"
}

_heap_props_write() {
    # Single-pass awk rewrite of build.prop (replaces ~22 grep + sed -i forks on eMMC).
    if [ -n "$_hf_kv" ]; then
        awk -v kv="$_hf_kv" '
        BEGIN {
            n = split(kv, lines, "\n")
            for (i = 1; i <= n; i++) {
                p = index(lines[i], "=")
                if (p > 1) {
                    k = substr(lines[i], 1, p - 1)
                    if (!(k in val)) order[++ord_n] = k
                    val[k] = substr(lines[i], p + 1)
                }
            }
        }
        {
            p = index($0, "=")
            if (p > 1) {
                k = substr($0, 1, p - 1)
                if (k in val) { if (!seen[k]++) print k "=" val[k]; next }
            }
            print
        }
        END {
            for (i = 1; i <= ord_n; i++) {
                k = order[i]
                if (!seen[k]) print k "=" val[k]
            }
        }' "$f" > "$f.tmp" 2>/dev/null || { rm -f "$f.tmp"; return 1; }
        if cmp -s "$f.tmp" "$f"; then
            rm -f "$f.tmp"
        else
            mv -f "$f.tmp" "$f" || { rm -f "$f.tmp"; return 1; }
        fi
    fi
}

# /proc/PID/stat field 19. BusyBox renice without -n sets an absolute nice.
mini_renice() {
    [ "${CPU_CORES:-1}" = 1 ] && [ "${CFS_TUNE:-1}" = 1 ] || return 0
    IFS= read -r _mn_stat 2>/dev/null < "/proc/$1/stat" || return 0
    _mn_pid=$1; _mn_target=$2
    # Strip pid and comm (which can contain spaces and parentheses).
    set -- ${_mn_stat##*) }
    [ "$#" -ge 17 ] && [ "${17}" != "$_mn_target" ] || return 0
    renice "$_mn_target" -p "$_mn_pid" >/dev/null 2>&1 || :
}

single_app_protect() {
    type single_app_active >/dev/null 2>&1 && single_app_active || return 0
    set -- "$SINGLE_APP" "${SINGLE_APP}:seg"
    if [ "$SINGLE_APP" = com.tencent.weread.eink ]; then
        set -- "$@" com.veradroid.ime com.veradroid.mini surfaceflinger veradroid-input veradroid-epd
    fi
    _sap_pids=$(pidof "$@" 2>/dev/null) || :
    [ -n "$_sap_pids" ] || return 0
    _sap_cg=${MEMKEEP_CG:-/sys/fs/cgroup/memory/vdkeep}
    _sap_r=${_sap_cg%/*}
    if [ -f "$_sap_r/memory.swappiness" ] && [ ! -d "$_sap_cg" ]; then
        mkdir "$_sap_cg" 2>/dev/null && {
            # Use swappiness=20 (not 0) so cold anon heap compresses into LZ4 zram before evicting 74 MB base.odex to eMMC.
            echo 20 > "$_sap_cg/memory.swappiness" 2>/dev/null || true
            echo 1 > "$_sap_cg/memory.move_charge_at_immigrate" 2>/dev/null || true
        }
    fi
    for _sap_id in $_sap_pids; do
        case "$_sap_id" in ''|*[!0-9]*) continue ;; esac
        _sap_adj=-500
        if [ "$SINGLE_APP" = com.tencent.weread.eink ]; then
            # Native helpers can have path arguments after argv[0].
            IFS= read -r _sap_comm 2>/dev/null < "/proc/$_sap_id/comm" || continue
            case "$_sap_comm" in
                veradroid-input) mini_renice "$_sap_id" -10; continue ;;
                veradroid-epd) mini_renice "$_sap_id" -3; continue ;;
                surfaceflinger) mini_renice "$_sap_id" -5; continue ;;
            esac
            # Android process names exceed TASK_COMM_LEN. argv[0] is the full package.
            _sap_cmd=
            IFS= read -r _sap_cmd 2>/dev/null < "/proc/$_sap_id/cmdline" || :
            # Some sh implementations discard NUL separators and concatenate
            # arguments. Only pay for a second read on a non-exact match.
            case "$_sap_cmd" in
                "$SINGLE_APP"|"${SINGLE_APP}:seg"|com.veradroid.ime|com.veradroid.mini) ;;
                *) _sap_cmd=$(tr '\000' '\n' 2>/dev/null < "/proc/$_sap_id/cmdline" | sed -n '1p') ;;
            esac
            case "$_sap_cmd" in
                # Keep main at -5 (not -8) so WeRead's nice-0 chapter/SQLite/network workers get ~2x CPU share during book open.
                "$SINGLE_APP") mini_renice "$_sap_id" -5 ;;
                # Keep SegmentService protected above background apps (-100) without pinning its cold heap in vdkeep.
                "${SINGLE_APP}:seg") _sap_adj=-100; mini_renice "$_sap_id" -2 ;;
                com.veradroid.ime) _sap_adj=-300 ;;
                com.veradroid.mini) _sap_adj=-200; mini_renice "$_sap_id" -3 ;;
                *) continue ;;
            esac
        fi
        if [ "$_sap_adj" = -500 ] && [ -d "$_sap_cg" ]; then
            _sap_found=0
            while read -r _sap_member; do
                [ "$_sap_member" = "$_sap_id" ] && { _sap_found=1; break; }
            done 2>/dev/null < "$_sap_cg/cgroup.procs" || :
            [ "$_sap_found" = 1 ] || echo "$_sap_id" 2>/dev/null > "$_sap_cg/cgroup.procs" || :
        fi
        if [ -w "/proc/$_sap_id/oom_score_adj" ]; then
            _sap_cur=; read -r _sap_cur < "/proc/$_sap_id/oom_score_adj" 2>/dev/null || true
            [ "$_sap_cur" -le "$_sap_adj" ] 2>/dev/null || echo "$_sap_adj" 2>/dev/null > "/proc/$_sap_id/oom_score_adj" || :
        fi
    done
    return 0
}

# 将 build.prop 中通用的 VeraDroid 机型名替换为准确的 Kindle 机型名，避免微信读书等应用将设备识别为 "other"。
# 仅在当前值为空或通用 VeraDroid/generic/AOSP 时写入，不覆盖用户自定义属性。
model_prop_fix() {
    mp_f=$1
    [ -f "$mp_f" ] || return 0
    mp_m=$(cat "$SYS/model" 2>/dev/null | tr -d '\r\n')
    case "$mp_m" in
        pw6) mp_name="Kindle Paperwhite 6" ;;
        pw7) mp_name="Kindle Paperwhite 7" ;;
        cs)  mp_name="Kindle Colorsoft" ;;
        pw5) mp_name="Kindle Paperwhite 5" ;;
        kt6) mp_name="Kindle 2024" ;;
        kt7) mp_name="Kindle 2025" ;;
        ks)  mp_name="Kindle Scribe" ;;
        ks2) mp_name="Kindle Scribe 2" ;;
        ks3) mp_name="Kindle Scribe 3" ;;
        ksc) mp_name="Kindle Scribe Colorsoft" ;;
        pw4) mp_name="Kindle Paperwhite 4" ;;
        pw3) mp_name="Kindle Paperwhite 3" ;;
        pw2) mp_name="Kindle Paperwhite 2" ;;
        ko3) mp_name="Kindle Oasis 3" ;;
        oa2) mp_name="Kindle Oasis 2" ;;
        oa1) mp_name="Kindle Oasis" ;;
        kv)  mp_name="Kindle Voyage" ;;
        kt2) mp_name="Kindle 7th Gen" ;;
        kt4) mp_name="Kindle" ;;
        *)   mp_name="Kindle (VeraDroid)" ;;
    esac
    mp_cur= mp_br= mp_mf=
    f=$mp_f
    _hf_kv=
    while IFS='=' read -r _mp_key _mp_value; do
        case "$_mp_key" in
            ro.product.model) mp_cur=$_mp_value ;;
            ro.product.brand) mp_br=$_mp_value ;;
            ro.product.manufacturer) mp_mf=$_mp_value ;;
        esac
    done < "$mp_f"
    case "$mp_cur" in ""|VeraDroid*|generic*|AOSP*) _heap_prop ro.product.model "$mp_name" ;; esac
    case "$mp_br" in ""|VeraDroid*|generic*|Android*) _heap_prop ro.product.brand Kindle ;; esac
    case "$mp_mf" in ""|VeraDroid*|generic*|unknown*) _heap_prop ro.product.manufacturer Amazon ;; esac
    _heap_props_write
}

# Java 堆上限（growthlimit / heapsize）：KPW4 512MB 默认 128m/192m，settings.conf 的 HEAP_GROWTH / HEAP_SIZE 可覆写。
heap_values() {
    echo "${HEAP_GROWTH:-128m} ${HEAP_SIZE:-192m}"
}

zram_algo_lz4() {
    _za_f=${1:-/sys/block/zram0}/comp_algorithm
    [ -w "$_za_f" ] || return 0
    # Prefer lz4 on 1-core Cortex-A9 to avoid zstd CPU contention during page faults.
    for _za_a in lz4 lzo zstd; do
        if grep -qw "$_za_a" "$_za_f" 2>/dev/null; then
            echo "$_za_a" > "$_za_f" 2>/dev/null && break
        fi
    done
}
swapon_prio() { # <prio> <dev_or_file>
    swapon -p "$1" "$2" 2>/dev/null || swapon "$2" 2>/dev/null
}
KSM_SYS=${KSM_SYS:-/sys/kernel/mm/ksm}
ksm_on() {
    [ -w "$KSM_SYS/run" ] || return 0
    [ -f "$W/ksm.state" ] || cat "$KSM_SYS/run" > "$W/ksm.state" 2>/dev/null || true
    [ -w "$KSM_SYS/pages_to_scan" ] && echo 64 > "$KSM_SYS/pages_to_scan" 2>/dev/null || true
    [ -w "$KSM_SYS/sleep_millisecs" ] && echo 500 > "$KSM_SYS/sleep_millisecs" 2>/dev/null || true
    echo 1 > "$KSM_SYS/run" 2>/dev/null && t "ksm: on (pages_to_scan=64, sleep_millisecs=500)"
    return 0
}
ksm_restore() {
    [ -f "$W/ksm.state" ] || return 0
    [ -w "$KSM_SYS/run" ] && cat "$W/ksm.state" > "$KSM_SYS/run" 2>/dev/null || true
    rm -f "$W/ksm.state"
    return 0
}
vm_tune_on() {
    # Start background writeback earlier and bound bursts on slow eMMC.
    # Favor reuse of thumbnail directory entries and inodes on eMMC.
    for _vt_kv in "page-cluster:0" "vfs_cache_pressure:${VM_VFS_CACHE_PRESSURE:-60}" "dirty_background_ratio:${VM_DIRTY_BG_RATIO:-3}" "dirty_ratio:${VM_DIRTY_RATIO:-10}"; do
        _vt_k=${_vt_kv%%:*}; _vt_v=${_vt_kv#*:}; _vt_f=/proc/sys/vm/$_vt_k
        [ -w "$_vt_f" ] || continue
        # Writing a ratio would silently clear the corresponding byte limit.
        case "$_vt_k" in dirty_ratio|dirty_background_ratio)
            if read -r _vt_bytes 2>/dev/null < "/proc/sys/vm/${_vt_k%_ratio}_bytes"; then
                [ "$_vt_bytes" = 0 ] || continue
            fi ;;
        esac
        [ -s "$W/vm.$_vt_k.orig" ] || { read -r _vt_old < "$_vt_f" && echo "$_vt_old" > "$W/vm.$_vt_k.orig"; } || continue
        echo "$_vt_v" > "$_vt_f" 2>/dev/null || true
    done
}
vm_tune_restore() {
    for _vt_k in page-cluster vfs_cache_pressure dirty_background_ratio dirty_ratio; do
        [ -f "$W/vm.$_vt_k.orig" ] || continue
        [ -w "/proc/sys/vm/$_vt_k" ] && cat "$W/vm.$_vt_k.orig" > "/proc/sys/vm/$_vt_k" 2>/dev/null || true
        rm -f "$W/vm.$_vt_k.orig"
    done
}

zram_grow() {
    mt=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
    [ -n "$mt" ] && [ "$mt" -lt 700000 ] || return 0
    Z=/sys/block/zram0
    grep -q '^/dev/zram0 ' /proc/swaps || return 0
    want=$((256 * 1024 * 1024))
    [ "$(cat $Z/disksize 2>/dev/null)" -lt $want ] 2>/dev/null || return 0
    used=$(awk '$1 == "/dev/zram0" {print $4}' /proc/swaps)               # KB
    avail=$(awk '/^MemAvailable:/{a=$2} /^MemFree:/{f=$2} /^Buffers:/{b=$2} /^Cached:/{c=$2} END{if (a) print a; else if (f+b+c > 0) print f+b+c}' /proc/meminfo)
    [ -n "$used" ] && [ -n "$avail" ] && [ "$avail" -gt $((used + 80000)) ] || { t "zram: not enough free memory to resize (used ${used}kB, avail ${avail}kB)"; return 0; }
    prio=$(awk '$1 == "/dev/zram0" {print $5}' /proc/swaps)
    case "$prio" in ""|-*) prio=100 ;; esac      # 内核自动分配的负优先级 swapon -p 不接受
    swapoff /dev/zram0 2>/dev/null || { t "zram: swapoff failed"; return 0; }
    echo 1 > $Z/reset
    zram_algo_lz4 "$Z"
    if echo $want > $Z/disksize && mkswap /dev/zram0 >/dev/null 2>&1 && swapon_prio "${prio:-100}" /dev/zram0; then
        t "zram0 resized to 256MB"
    else
        # 扩不成就恢复成原来的 128 MB，不能让 Kindle 没有交换区
        echo 1 > $Z/reset; zram_algo_lz4 "$Z"; echo $((128 * 1024 * 1024)) > $Z/disksize && mkswap /dev/zram0 >/dev/null 2>&1 && swapon_prio "${prio:-100}" /dev/zram0
        t "zram: resize failed, restored 128MB"
    fi
}
# Read active devices, including pre-existing swap and either activation order.
swap_policy_apply() {
    _swap_policy=20
    if awk 'NR>1 { if ($1 ~ /^\/dev\/zram[0-9]+$/) z=1; else disk=1 }
            END { exit !(z && !disk) }' /proc/swaps; then
        _swap_policy=40; lowmem_ram && _swap_policy=100
    fi
    echo "${VM_SWAPPINESS:-$_swap_policy}" > /proc/sys/vm/swappiness
}

# X is shared with Android as /dev/kfb. Publish before app startup.
fastio_publish() {
    [ -n "${X:-}" ] && [ -d "$X" ] || return 0
    _fio_mode=${KFB_FASTIO:-1}
    case "$_fio_mode" in 1|2) ;; *) _fio_mode=0 ;; esac
    ( set -C; echo "$_fio_mode" > "$X/.fastio.$$" ) &&
        chmod 644 "$X/.fastio.$$" && mv -f "$X/.fastio.$$" "$X/fastio" ||
        t "fastio: cannot publish mode $_fio_mode"
}

zram_on() {
    fastio_publish
    overcommit_on
    heap_fix
    vm_tune_on
    tune_apply
    lmk_kernel_tune
    ksm_on
    Z=/sys/block/zram0
    case "${ZRAM_MB:-512}" in auto|default) ZRAM_MB=512 ;; esac
    if [ -e $Z/disksize ] && [ "${ZRAM_MB:-0}" -gt 0 ] 2>/dev/null; then
        # 4.1 内核（KPW4 512 MB）按内存封顶 256 MB：默认的 512 压满要占约 170 MB 实际内存
        case "$(uname -r)" in 3.*|4.1.*) [ "$ZRAM_MB" -gt 256 ] && ZRAM_MB=256 ;; esac
        # 512 MB 机型上 Kindle 自己已经开了 128 MB 的 zram0，其中大半被 Kindle 的 Java 界面占着；系统一跑起来交换区就满，
        # 一直在回收内存（KT5 模拟器实测 SwapFree 0、kswapd 长期占 CPU），非常卡。Android 启动前内存还宽裕时把它扩到
        # 256 MB（压缩后满载约占 85 MB 实际内存）。swapoff 要把已经换出的页读回来：可用内存不够就不动。扩大后不改回去。
        zram_grow
        if ! grep -q '^/dev/zram0 ' /proc/swaps; then
            [ "$(cat $Z/disksize)" != 0 ] && echo 1 > $Z/reset
            if [ "$(cat $Z/disksize)" = 0 ]; then
                zram_algo_lz4 "$Z"
                echo $((ZRAM_MB * 1048576)) > $Z/disksize && mkswap /dev/zram0 >/dev/null && swapon_prio 100 /dev/zram0 || {
                    echo 1 > $Z/reset 2>/dev/null; t "zram failed"; }
            else
                t "zram0 busy, skipped"
            fi
        fi
        [ -f $W/zram.state ] || echo "$(cat /proc/sys/vm/swappiness) $(cat $W/vm.page-cluster.orig 2>/dev/null || cat /proc/sys/vm/page-cluster)" > $W/zram.state
        swap_policy_apply
        echo 0 > /proc/sys/vm/page-cluster
        # 实验用：kswapd 提前多少开始回收（watermark_scale_factor，万分之几，内核默认 10）。空 = 不动
        if [ -n "$VM_WATERMARK" ] && [ -w /proc/sys/vm/watermark_scale_factor ]; then
            [ -f $W/wsf.state ] || cat /proc/sys/vm/watermark_scale_factor > $W/wsf.state
            echo "$VM_WATERMARK" > /proc/sys/vm/watermark_scale_factor 2>/dev/null
        fi
        type zram_extra >/dev/null 2>&1 && zram_extra     # zram0 被占着、比 ZRAM_MB 小：再加一块（memkeep.sh）
        t "zram ${ZRAM_MB}MB on"
    fi
    swapfile_on        # 256 MB 机型或显式 SWAPFILE_MB>0：在 zram 之后作为二层溢流运存（prio 10）
    case "$(uname -r)" in 3.*) ;; *)
        set -- $(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{printf "%d %d\n", t+0, a+0}' /proc/meminfo 2>/dev/null || echo "0 0")
        _sq_mt=${1:-0}; _sq_ma=${2:-0}
        if [ "${VDSQUEEZE_MB:-64}" -gt 0 ] 2>/dev/null && [ -x "$VD/bin/vdsqueeze" ] && grep -q '^/dev/zram0 ' /proc/swaps 2>/dev/null && [ "${_sq_ma:-0}" -lt 150000 ] 2>/dev/null; then
            if command -v vd_timeout >/dev/null 2>&1; then
                _vdsq=$(vd_timeout 30 "$VD/bin/vdsqueeze" "${VDSQUEEZE_MB:-64}" 2>&1 || true)
            else
                _vdsq=$("$VD/bin/vdsqueeze" "${VDSQUEEZE_MB:-64}" 2>&1 || true)
            fi
            [ -n "$_vdsq" ] && t "$_vdsq"
        fi ;;
    esac
}
zram_restore() {
    type mem_keep_off >/dev/null 2>&1 && mem_keep_off
    overcommit_restore
    lmk_kernel_restore
    tune_restore
    _had_pc=0; [ -f $W/vm.page-cluster.orig ] && _had_pc=1
    vm_tune_restore
    ksm_restore
    swapfile_off
    [ -f $W/zram.state ] || return 0
    read sw pc < $W/zram.state
    echo $sw > /proc/sys/vm/swappiness
    [ "$_had_pc" = 0 ] && [ -n "$pc" ] && echo $pc > /proc/sys/vm/page-cluster
    rm -f $W/zram.state
    [ -f $W/wsf.state ] && cat $W/wsf.state > /proc/sys/vm/watermark_scale_factor 2>/dev/null; rm -f $W/wsf.state
}

# CPU governor (from rel-next-perf): powersave while frozen, restore on thaw. Fail-soft.
cpu_gov_set() {
    want=$1
    [ -n "$want" ] || return 0
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -f "$g" ] || continue
        if [ ! -f $W/cpu_gov.state ]; then
            cat "$g" > $W/cpu_gov.state
        fi
        echo "$want" > "$g" 2>/dev/null || true
    done
    # A freeze supersedes any boot boost. A stale timer must never undo powersave.
    rm -f "$W/cpu_gov.boot"
    if [ "$want" = performance ] && [ "${MODEL_SUB:-}" = pw4 ] && [ -f "$W/cpu_gov.state" ]; then
        read -r _cg_start _ < /proc/uptime
        _cg_token="$$-$_cg_start"
        if echo "$_cg_token" > "$W/cpu_gov.boot"; then
            (
                sleep 150
                [ "$(cat "$W/cpu_gov.boot" 2>/dev/null)" = "$_cg_token" ] || exit 0
                cpu_gov_restore force
            ) </dev/null >/dev/null 2>&1 &
        fi
    fi
    [ -f $W/cpu_gov.state ] && t "cpu_gov -> $want (was $(cat $W/cpu_gov.state))"
}
cpu_gov_restore() {
    # Startup requests an early restore just after container creation.
    if [ "${1:-}" != force ] && [ -s "$W/cpu_gov.boot" ] &&
       [ ! -f "$W/frozen" ] && [ ! -f "$W/saver_frozen" ] &&
       kill -0 "$(cat "$W/pid" 2>/dev/null)" 2>/dev/null; then
        return 0
    fi
    rm -f "$W/cpu_gov.boot"
    [ -f $W/cpu_gov.state ] || return 0
    prev=$(cat $W/cpu_gov.state)
    for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -f "$g" ] || continue
        echo "$prev" > "$g" 2>/dev/null || true
    done
    rm -f $W/cpu_gov.state
    t "cpu_gov restored -> $prev"
}
# Kindle shares these IPv4 defaults. Save only changed values and respect
# later changes by the host. Keep DNS selection in dns_apply.
reading_tcp_on() {
    case "${MODEL_SUB:-}:${SINGLE_APP:-}" in
        pw4:com.tencent.weread.eink|pw4:com.tencent.weread) ;;
        *) return 0 ;;
    esac
    _rt_dir=/proc/sys/net/ipv4
    for _rt_key in tcp_fastopen tcp_low_latency tcp_tw_reuse tcp_keepalive_time tcp_slow_start_after_idle; do
        _rt_file=$_rt_dir/$_rt_key
        _rt_state=$W/reading.$_rt_key
        [ -w "$_rt_file" ] && [ ! -f "$_rt_state" ] || continue
        read -r _rt_old < "$_rt_file" || continue
        case "$_rt_old" in ''|*[!0-9]*) continue ;; esac
        case "$_rt_key" in
            tcp_fastopen) _rt_new=$((_rt_old | 1)) ;;
            tcp_low_latency) _rt_new=1 ;;
            tcp_slow_start_after_idle) _rt_new=0 ;;
            tcp_tw_reuse)
                [ "$_rt_old" = 0 ] && [ -r "$_rt_dir/tcp_timestamps" ] || continue
                read -r _rt_ts < "$_rt_dir/tcp_timestamps" && [ "$_rt_ts" = 1 ] || continue
                _rt_new=1 ;;
            tcp_keepalive_time)
                [ "$_rt_old" -gt 300 ] || continue
                _rt_new=300 ;;
        esac
        [ "$_rt_new" != "$_rt_old" ] || continue
        echo "$_rt_old $_rt_new" > "$_rt_state" || continue
        echo "$_rt_new" > "$_rt_file" 2>/dev/null || rm -f "$_rt_state"
    done
    return 0
}

reading_tcp_restore() {
    for _rt_key in tcp_fastopen tcp_low_latency tcp_tw_reuse tcp_keepalive_time tcp_slow_start_after_idle; do
        _rt_file=/proc/sys/net/ipv4/$_rt_key
        _rt_state=$W/reading.$_rt_key
        [ -f "$_rt_state" ] && [ -w "$_rt_file" ] || continue
        read -r _rt_old _rt_new < "$_rt_state" || continue
        read -r _rt_cur < "$_rt_file" || continue
        if [ "$_rt_cur" = "$_rt_new" ]; then
            echo "$_rt_old" > "$_rt_file" 2>/dev/null || continue
        fi
        rm -f "$_rt_state"
    done
    return 0
}

# Pillar 4: Responsive CPU Governor Boost (ondemand / interactive).
# Saves original values once to $W/cpu_gov_tune.orig and restores on stop.sh.
cpu_gov_tune_on() {
    _cgt_gov=""
    for _cgt_g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
        [ -r "$_cgt_g" ] || continue
        read -r _cgt_gov < "$_cgt_g" 2>/dev/null || true
        [ -n "$_cgt_gov" ] && break
    done
    [ -n "$_cgt_gov" ] || return 0
    case "$_cgt_gov" in
        ondemand)
            _cgt_kvs="up_threshold:25 sampling_down_factor:10 sampling_rate:20000 io_is_busy:1" ;;
        interactive)
            _cgt_maxf=""
            for _cgt_mf in /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq \
                           /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq; do
                if [ -r "$_cgt_mf" ]; then
                    read -r _cgt_maxf < "$_cgt_mf" 2>/dev/null || _cgt_maxf=""
                    case "$_cgt_maxf" in ''|*[!0-9]*) _cgt_maxf="" ;; *) break ;; esac
                fi
            done
            _cgt_kvs="go_hispeed_load:50 above_hispeed_delay:0 min_sample_time:120000 timer_rate:20000 io_is_busy:1"
            [ -n "$_cgt_maxf" ] && _cgt_kvs="hispeed_freq:$_cgt_maxf $_cgt_kvs" ;;
        *)
            return 0 ;;
    esac
    _cgt_dir=""
    for _cgt_d in "/sys/devices/system/cpu/cpufreq/$_cgt_gov" \
                  "/sys/devices/system/cpu/cpu0/cpufreq/$_cgt_gov" \
                  "/sys/devices/system/cpu/cpufreq/policy0/$_cgt_gov"; do
        [ -d "$_cgt_d" ] && { _cgt_dir=$_cgt_d; break; }
    done
    [ -n "$_cgt_dir" ] || return 0
    _cgt_applied=""
    for _cgt_kv in $_cgt_kvs; do
        _cgt_k=${_cgt_kv%%:*}; _cgt_v=${_cgt_kv#*:}
        _cgt_f="$_cgt_dir/$_cgt_k"
        [ -w "$_cgt_f" ] || continue
        if ! grep -qF "$_cgt_f " "$W/cpu_gov_tune.orig" 2>/dev/null; then
            read -r _cgt_old < "$_cgt_f" || continue
            [ -n "$_cgt_old" ] || continue
            printf '%s %s\n' "$_cgt_f" "$_cgt_old" >> "$W/cpu_gov_tune.orig" 2>/dev/null || continue
        fi
        if echo "$_cgt_v" > "$_cgt_f" 2>/dev/null; then
            _cgt_applied="${_cgt_applied:+$_cgt_applied }$_cgt_k=$_cgt_v"
        fi
    done
    [ -n "$_cgt_applied" ] && t "[turbo] cpu_gov_tune ($_cgt_gov): $_cgt_applied"
    return 0
}
cpu_gov_tune_restore() {
    [ -f "$W/cpu_gov_tune.orig" ] || return 0
    while read -r _cgt_f _cgt_old; do
        [ -n "$_cgt_f" ] && [ -n "$_cgt_old" ] && [ -w "$_cgt_f" ] && echo "$_cgt_old" > "$_cgt_f" 2>/dev/null || true
    done < "$W/cpu_gov_tune.orig"
    rm -f "$W/cpu_gov_tune.orig"
    t "[turbo] cpu_gov_tune restored"
    return 0
}

# 存储预读：Kindle 把 eMMC 和 loop 设备的 read_ahead_kb 设成 4（每次缺页只读一页）。Android 的应用是几十到一百多 MB 的
# 预编译文件，靠缺页读进来，4 KB 预读时冷启动很慢。PW6 实测（清掉缓存后）：微信读书冷启动 3.6–4.1 s -> 2.5–2.8 s，
# 到界面可见 8.5–9.2 s -> 5.9–6.3 s；Android 开机 15.8 s -> 12.9 s。128 和 256/512/1024 没有差别，取最小的。
# KPW4 双层缓存限制预读，允许下调；原值记在内存盘里，stop 时恢复。
readahead_on() {
    [ "${READAHEAD_KB:-64}" -gt 0 ] 2>/dev/null || return 0
    [ -f "$W/readahead.saved" ] || : > "$W/readahead.saved"
    [ -f "$W/iosched.saved" ] || : > "$W/iosched.saved"
    # 4.1 内核（PW4 / 入门款 2019 / Oasis 2 / 3）的 eMMC 走 falcon_blk，叫 mmcblk1 / mmcblk2，不是 mmcblk0
    for b in /sys/block/mmcblk[0-9] /sys/block/loop[0-9]*; do
        [ -d "$b" ] || continue
        case "$b" in */loop*) [ -s "$b/loop/backing_file" ] || continue ;; esac
        f=$b/queue/read_ahead_kb
        if [ -w "$f" ]; then
            ra=${READAHEAD_KB:-64}
            case "$b" in */loop*) ra=${LOOP_READAHEAD_KB:-32} ;; esac
            if read -r old < "$f" && [ -n "$old" ] && [ "$old" != "$ra" ]; then
                grep -Fq "$b " "$W/readahead.saved" 2>/dev/null || echo "$b $old" >> "$W/readahead.saved"
                echo "$ra" > "$f" 2>/dev/null || :
            fi
        fi
        sf=$b/queue/scheduler
        if [ -w "$sf" ]; then
            sraw=$(cat "$sf" 2>/dev/null)
            scur=$(printf '%s' "$sraw" | sed -n 's/.*\[\([^]]*\)\].*/\1/p')
            for swant in noop none; do
                if [ "$scur" = "$swant" ]; then
                    break
                fi
                case " $sraw " in
                    *" $swant "*)
                        if [ -n "$scur" ] && echo "$swant" > "$sf" 2>/dev/null; then
                            grep -Fq "$b " "$W/iosched.saved" 2>/dev/null || echo "$b $scur" >> "$W/iosched.saved"
                        fi
                        break ;;
                esac
            done
        fi
    done
    return 0
}
readahead_restore() {
    if [ -f $W/readahead.saved ]; then
        while read b old; do [ -w "$b/queue/read_ahead_kb" ] && echo "$old" > "$b/queue/read_ahead_kb" 2>/dev/null; done < $W/readahead.saved
        rm -f $W/readahead.saved
    fi
    if [ -f $W/iosched.saved ]; then
        while read b old; do [ -w "$b/queue/scheduler" ] && echo "$old" > "$b/queue/scheduler" 2>/dev/null; done < $W/iosched.saved
        rm -f $W/iosched.saved
    fi
    return 0
}

# ---- 交换文件（两级混合虚拟运存：存储转运存，挂在 zRAM 之后作为二层溢流运存）----
# 物理内存 < 400 MB（256 MB 机型，或用户显式设置 SWAPFILE_MB > 0）且 $SYS ext4 剩余空间 > 512 MB 时，
# 创建/复用 $SYS/vdswap.img（默认 256 MB，chmod 600，swapon -p 10）。停机时安全 swapoff 并保留文件供下次秒启。
swapfile_mb() {
    case "${SWAPFILE_MB:-auto}" in
        auto|*[!0-9]*|'') echo 0 ;;
        *)
            if [ "$SWAPFILE_MB" -gt 256 ] 2>/dev/null; then echo 256; else echo "$SWAPFILE_MB"; fi ;;
    esac
}
swapfile_on() {
    _sf_n=$(swapfile_mb)
    if [ "${_sf_n:-0}" -le 0 ] 2>/dev/null; then
        [ -n "${SYS:-}" ] && [ -f "$SYS/vdswap.img" ] && ! grep -q "^$SYS/vdswap.img " /proc/swaps 2>/dev/null && rm -f "$SYS/vdswap.img"
        return 0
    fi
    [ -n "$SYS" ] && [ -d "$SYS" ] || return 0
    _sf="$SYS/vdswap.img"
    if grep -q "^$_sf " /proc/swaps 2>/dev/null; then
        swapfile_policy_on
        return 0
    fi
    command -v swapon >/dev/null 2>&1 && command -v mkswap >/dev/null 2>&1 || { t "swapfile: no swapon/mkswap"; return 0; }
    _sf_have=0
    if [ -f "$_sf" ]; then
        _sf_bytes=$(wc -c < "$_sf") || return 0
        _sf_have=$((_sf_bytes / 1048576))
    fi
    if [ "$_sf_have" != "$_sf_n" ]; then
        rm -f "$_sf"
        _sf_free=$(df -Pm "$SYS" 2>/dev/null | awk 'NR==2{print $4}')
        [ -n "$_sf_free" ] || _sf_free=$(df -m "$SYS" 2>/dev/null | awk 'NR==2{print $4}')
        if [ -z "$_sf_free" ] || [ "$_sf_free" -le 512 ] 2>/dev/null || [ "$_sf_free" -lt "$_sf_n" ] 2>/dev/null; then
            t "swapfile: not enough space on $SYS (${_sf_free:-?} MB free, need >512 MB)"
            return 0
        fi
        t "swapfile: creating ${_sf_n} MB $_sf"
        nice -n 10 dd if=/dev/zero of="$_sf" bs=1048576 count="$_sf_n" 2>/dev/null \
            && chmod 600 "$_sf" \
            && mkswap "$_sf" >/dev/null 2>&1 \
            || { rm -f "$_sf"; t "swapfile: create failed"; return 0; }
    else
        chmod 600 "$_sf" 2>/dev/null || true
    fi
    swapon_prio 10 "$_sf" || { mkswap "$_sf" >/dev/null 2>&1 && swapon_prio 10 "$_sf"; } || { t "swapfile: swapon failed"; return 0; }
    swapfile_policy_on
    t "swapfile: ${_sf_n} MB on ($_sf, prio 10)"
}

swapfile_policy_on() {
    if [ ! -f $W/zram.state ]; then
        echo "$(cat /proc/sys/vm/swappiness) $(cat $W/vm.page-cluster.orig 2>/dev/null || cat /proc/sys/vm/page-cluster)" > $W/zram.state
        echo 0 > /proc/sys/vm/page-cluster
    fi
    touch "$W/swapfile.on" 2>/dev/null || true
    swap_policy_apply
}
swapfile_off() {
    _sf="$SYS/vdswap.img"
    if [ -n "$SYS" ] && grep -q "^$_sf " /proc/swaps 2>/dev/null; then
        if swapoff "$_sf" 2>/dev/null; then
            rm -f "$W/swapfile.on"
            t "swapfile: off ($_sf kept)"
        else
            t "swapfile: swapoff failed"
        fi
    else
        rm -f "$W/swapfile.on" 2>/dev/null || true
    fi
    return 0
}

cfs_tune_on() {
    [ "${CPU_CORES:-2}" = 1 ] || return 0
    [ "${CFS_TUNE:-1}" = 1 ] || return 0
    _cfs_ok=0
    for _cfs_kv in "sched_latency_ns:${SCHED_LATENCY_NS:-6000000}" \
                   "sched_min_granularity_ns:${SCHED_MIN_GRANULARITY:-750000}" \
                   "sched_wakeup_granularity_ns:${SCHED_WAKEUP_GRANULARITY:-1000000}"; do
        _cfs_k=${_cfs_kv%%:*}; _cfs_v=${_cfs_kv#*:}
        _cfs_f=/proc/sys/kernel/$_cfs_k
        [ -w "$_cfs_f" ] || continue
        [ -f "$W/cfs.$_cfs_k.state" ] || cat "$_cfs_f" > "$W/cfs.$_cfs_k.state" 2>/dev/null || continue
        echo "$_cfs_v" > "$_cfs_f" 2>/dev/null && _cfs_ok=1
    done
    [ "$_cfs_ok" = 1 ] && t "cfs: single-core latency=${SCHED_LATENCY_NS:-6000000} min=${SCHED_MIN_GRANULARITY:-750000} wakeup=${SCHED_WAKEUP_GRANULARITY:-1000000}"
}
cfs_tune_restore() {
    for _cfs_k in sched_latency_ns sched_min_granularity_ns sched_wakeup_granularity_ns; do
        [ -f "$W/cfs.$_cfs_k.state" ] || continue
        [ -w "/proc/sys/kernel/$_cfs_k" ] && cat "$W/cfs.$_cfs_k.state" > "/proc/sys/kernel/$_cfs_k" 2>/dev/null && rm -f "$W/cfs.$_cfs_k.state"
    done
}

# ---- 机型调优（models/<机型>.conf 的键，都可以在 settings.conf 里改；空 = 不动，和以前一样）----------------------------
#   VM_VFS_CACHE_PRESSURE  VM_MIN_FREE_KB   运行期间的 vm 参数，停止时恢复（VM_SWAPPINESS 在 zram_on 里）
#   LCD_DENSITY            ro.sf.lcd_density（系统镜像里是 300，按 PW6 的 300 ppi；PW2 212 ppi、入门款 2019 167 ppi 要改）
#   CPU_GOV                Android 运行期间的 CPU 调速器（空 = 用 Kindle 的），停止时恢复
#   PAGE_KEYS              翻页键的输入设备名（Voyage fsr_keypad、Oasis 2/3 gpio-keys），绑进 Android（container.sh）
#   PAGE_KEYS_SWAP=1       两个键对调；PAGE_KEYS_MAP=volume|page|dpad  翻页键给 Android 的键码（VOLUME / PAGE_UP/DOWN / DPAD_LEFT/RIGHT，用户可在设置里改）
#   PAGE_KEYS_ENABLE       deviced 的属性名（空格分隔），Android 运行期间设成 1（Voyage：fsrkeypadEnable fsrkeypadPrevEnable fsrkeypadNextEnable）
#   FL_COLD / FL_WARM      前光：/sys/class/backlight/ 下冷光的名字；暖光 none | lipc（powerd currentAmberLevel）。桌面从 ctl/status 读
#   FL_LIPC0_DIM=1         powerd 的 flIntensity=0 不是关灯（PW1/PW2/Voyage/PW3，KOReader canTurnFrontlightOff=false）：关灯时再写 sysfs 0
#   PROC_LIMIT             ActivityManager 后台进程上限（开机后设；空 = 系统默认）。这些内核都没有 lowmemorykiller，
#                          系统自己的上限是唯一提前收掉后台应用的手段（docs/model-tuning.md）
TUNE_VM="vfs_cache_pressure:VM_VFS_CACHE_PRESSURE min_free_kbytes:VM_MIN_FREE_KB"
tune_apply() {
    t "model profile: ${MODEL_SUB:-none} ($(uname -r), board $(cut -c1-3 /proc/board_id 2>/dev/null), fb $(fb_short_side), MemTotal $(awk '/^MemTotal:/{print $2}' /proc/meminfo) kB)"
    for kv in $TUNE_VM; do
        k=${kv%%:*}; eval "v=\$${kv#*:}"
        f=/proc/sys/vm/$k
        case "$v" in ''|*[!0-9]*) continue ;; esac
        [ -w "$f" ] || continue
        # min_free_kbytes 只往上调：PW3 的 3.0 内核默认已经是 4160（模拟器实测），比按公式估的大
        [ $k = min_free_kbytes ] && [ "$(cat $f)" -ge "$v" ] 2>/dev/null && [ ! -f $W/vm.$k.state ] && { t "vm: $k stays $(cat $f) (>= $v)"; continue; }
        [ -f $W/vm.$k.state ] || cat $f > $W/vm.$k.state
        echo "$v" > $f 2>/dev/null && t "vm: $k=$v (was $(cat $W/vm.$k.state))"
    done
    if [ -n "$CPU_GOV" ]; then
        for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
            [ -f "$g" ] || continue
            grep -qw "$CPU_GOV" ${g%/*}/scaling_available_governors 2>/dev/null || { t "cpu: governor $CPU_GOV not available"; break; }
            [ -f $W/cpu_gov_run.state ] || cat "$g" > $W/cpu_gov_run.state
            echo "$CPU_GOV" > "$g" 2>/dev/null
        done
        [ -f $W/cpu_gov_run.state ] && t "cpu: governor $CPU_GOV (was $(cat $W/cpu_gov_run.state))"
    fi
    cpu_gov_tune_on 2>/dev/null || true
    cfs_tune_on 2>/dev/null || true
    f=$R/system/build.prop
    case "$LCD_DENSITY" in
        ''|*[!0-9]*) ;;
        *) if [ -f "$f" ] && ! grep -q "^ro.sf.lcd_density=$LCD_DENSITY\$" "$f"; then
               _hf_kv=
               _heap_prop ro.sf.lcd_density "$LCD_DENSITY"
               _heap_props_write || return 1
               t "display: ro.sf.lcd_density=$LCD_DENSITY"
           fi ;;
    esac
    # 前光的机型参数给 action.sh（手势进程不读 settings.sh，只读这个小文件）
    { echo "FL_COLD=$FL_COLD"; echo "FL_WARM=$FL_WARM"; echo "FL_LIPC0_DIM=${FL_LIPC0_DIM:-0}"; } > $W/fl.conf 2>/dev/null
    return 0
}
tune_restore() {
    rm -f "$W/fl.conf"
    for kv in $TUNE_VM; do
        k=${kv%%:*}
        [ -f $W/vm.$k.state ] || continue
        cat $W/vm.$k.state > /proc/sys/vm/$k 2>/dev/null
        rm -f $W/vm.$k.state
    done
    reading_tcp_restore
    cpu_gov_tune_restore 2>/dev/null || true
    cfs_tune_restore 2>/dev/null || true
    # A full stale cleanup can be necessary while the new start owns the boost.
    if [ -n "${VD_KEEP_BOOT_GOV:-}" ] && [ -s "$W/cpu_gov.state" ] &&
       read -r _cg_owner 2>/dev/null < "$W/cpu_gov.boot" && [ "$_cg_owner" = "$VD_KEEP_BOOT_GOV" ]; then
        if [ -s "$W/cpu_gov_run.state" ]; then
            mv -f "$W/cpu_gov_run.state" "$W/cpu_gov.state" || return 1
        fi
        return 0
    fi
    rm -f "$W/cpu_gov.boot"
    if [ -f $W/cpu_gov_run.state ]; then
        prev=$(cat $W/cpu_gov_run.state)
        for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do [ -f "$g" ] && echo "$prev" > "$g" 2>/dev/null; done
        rm -f $W/cpu_gov_run.state $W/cpu_gov.state
    else
        cpu_gov_restore 2>/dev/null || true
    fi
    return 0
}
# 关灯：powerd 写 0 之后，在 0 档还亮的机型上把 sysfs 的亮度也写 0（下一次 powerd 设亮度时会自己写回去）
fl_off_sysfs() {
    [ "${FL_LIPC0_DIM:-0}" = 1 ] && [ -n "$FL_COLD" ] || return 0
    case "$FL_COLD" in *[!A-Za-z0-9_.-]*) return 0 ;; esac
    [ -w /sys/class/backlight/$FL_COLD/brightness ] && echo 0 > /sys/class/backlight/$FL_COLD/brightness 2>/dev/null
    return 0
}
# 开机后：后台进程上限（after_boot 调；不持久，每次开机都要设）
proc_limit_apply() {
    case "$PROC_LIMIT" in ''|*[!0-9]*) return 0 ;; esac
    # IActivityManager.SET_PROCESS_LIMIT_TRANSACTION = FIRST_CALL_TRANSACTION + 50（7.1.1 源码），即开发者选项里的“后台进程限制”
    r=$(adb_sh "service call activity 51 i32 $PROC_LIMIT" 2>/dev/null | tr -d '\r\n')
    t "am: background process limit $PROC_LIMIT (${r:-no reply})"
}

# KPW4 (kernel 4.1.15) lacks LOOP_SET_DIRECT_IO; dedup_start handles page-cache dedup.
loopdio_on() { return 0; }
loopdio_restore() { return 0; }

# 页缓存去重（CACHE_DEDUP，默认 1；docs/legacy-perf.md）。系统盘是 vfat 上的 ext4 镜像（loop1），vfat 本身又挂在 eMMC 分区上的 loop0：
# 缓冲方式的 loop 让 Android 读过的每一页在页缓存里存三份（ext4 文件、vfat 上的镜像文件、loop0 下的块设备）。4.9 以后的机型用
# loop 直读写（loopdio_on）；4.1 / 3.0 内核没有这个功能，只能定期把后两份丢掉：bin/vdloopdio --drop 对镜像文件和 loop0 的
# 后端做 posix_fadvise(DONTNEED)，只丢干净、没映射的页，脏页照常写回。PW4 5.18.1 模拟器，微信读书从桌面冷启动（150 秒窗口）：
# 显示出来 44.5 s -> 13.6 s，读盘 0.80 GB -> 0.13 GB，workingset_refault 20 万 -> 1 万页，整机 CPU（不含微信读书）23.7 % -> 6.9 %。
# Android 冻着（返回 Kindle / 屏保）时不丢，30 秒才看一次。
memory_pressure() {
    # Missing/invalid MemAvailable is not evidence of pressure.
    # Only drop backing-file cache below 52 MiB to avoid major-fault thrashing of 74 MB speed base.odex.
    awk '/^MemAvailable:/ {low = ($2 ~ /^[0-9]+$/ && $2 < 53248); exit}
         END {exit !low}' "${LMK_MEMINFO:-/proc/meminfo}"
}

dedup_start() {
    [ "${CACHE_DEDUP:-1}" = 1 ] && [ -x "$VD/bin/vdloopdio" ] && [ -f "$SYSTEM_IMG" ] || return 0
    # 若内核支持并已对系统盘开启 LOOP_SET_DIRECT_IO，无需轮询 --drop
    # PW4 has no loop direct I/O. Probe only on newer kernels.
    if [ "${MODEL_SUB:-}" != pw4 ]; then
        _dd_dio=1; _dd_any=0
        for _dd_l in $(img_loops); do
            _dd_any=1
            [ "$(cat /sys/block/$_dd_l/loop/dio 2>/dev/null)" = 1 ] || { _dd_dio=0; break; }
        done
        [ "$_dd_any" = 1 ] && [ "$_dd_dio" = 1 ] && return 0
    fi
    d=$(awk '$2 == "/mnt/base-us" {d=$1} END {print d}' /proc/mounts)
    bk=
    case "$d" in /dev/loop*) read -r bk 2>/dev/null < "/sys/block/${d##*/}/loop/backing_file" || bk= ;; esac
    case "$bk" in /dev/*) [ -b "$bk" ] || bk= ;; *) bk= ;; esac
    alive $W/dedup.pid && return 0
    (
        while [ -f $W/pid ]; do
            if [ -f $W/frozen ] || [ -f $W/saver_frozen ]; then sleep 30; continue; fi
            memory_pressure && "$VD/bin/vdloopdio" --drop "$SYSTEM_IMG" $bk 2>/dev/null
            sleep "${CACHE_DEDUP_S:-60}"
        done
    ) </dev/null >/dev/null 2>&1 &
    echo $! > $W/dedup.pid
    t "cache dedup: check every ${CACHE_DEDUP_S:-60}s, drop duplicates below 52 MiB available"
}
dedup_stop() {
    p=$(cat $W/dedup.pid 2>/dev/null); rm -f $W/dedup.pid
    [ -n "$p" ] && kill "$p" 2>/dev/null
    return 0
}
