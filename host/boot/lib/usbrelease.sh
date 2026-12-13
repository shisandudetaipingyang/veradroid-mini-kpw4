# SPDX-License-Identifier: GPL-3.0-or-later
# usbrelease.sh — 返回 Kindle 原系统时确保 /mnt/base-us 与 /mnt/us 零占用、USB 导出永不失败。
# 用法：在 stop.sh 完成 storage_umount 后调用 usbrelease_guard（非 --stale / 非重启）。
# 退出码：0 表示 usb_ready=1（0 残留 holder、0 残留 loop、volumd 运行）；非 0 表示仍有残留。
# 日期：2026-12-08

USBREL_PROC=${USBREL_PROC:-/proc}
USBREL_W=${USBREL_W:-${W:-/dev/shm/veradroid-mini}}
USBREL_VD=${USBREL_VD:-${VD:-/mnt/base-us/veradroid-mini}}
USBREL_LOG=${USBREL_LOG:-$USBREL_W/usb-release.log}
USBREL_LOSETUP=${USBREL_LOSETUP:-losetup}
USBREL_KILL=${USBREL_KILL:-kill}
USBREL_VOLUMD_CHECK=${USBREL_VOLUMD_CHECK:-_usbrel_volumd_up}
USBREL_VOLUMD_START=${USBREL_VOLUMD_START:-_usbrel_volumd_start}

_usbrel_log() {
    mkdir -p "$USBREL_W" 2>/dev/null || true
    printf '%s\n' "$*" >> "$USBREL_LOG" 2>/dev/null || true
}

# 仅匹配 VeraDroid / VeraDroid Mini 自有进程，绝不误杀 Kindle 系统服务（framework/volumd/lipc/powerd）
usbrelease_is_vd_cmd() {
    case "$1 ${2:-}" in
        *volumd*|*powerd*|*lipc-daemon*|*wifid*|*sshd*|*dropbear*) return 1 ;;
    esac
    case "$1" in
        *veradroid-mini*|*veradroid/boot/*|*veradroid/bin/*|\
        *veradroid-epd*|*veradroid-input*|*veradroidd*|*vda_epdc_bridge*|\
        *vdloop*|*vdsqueeze*|\
        *vdmemd*|*vdlmk*|*vdshutwatch*|*vdkaf*|*slirp4netns*|\
        *vd-charge-opt*|*tester-watch*|*auto-update.sh*)
            return 0 ;;
    esac
    return 1
}

# 判断进程是否持有 /mnt/base-us 或 /mnt/us 路径（cwd / exe / fd）
usbrelease_holds_us() {
    _u_dir=$1
    _u_link=$(readlink "$_u_dir/cwd" 2>/dev/null || true)
    case "$_u_link" in /mnt/base-us|/mnt/base-us/*|/mnt/us|/mnt/us/*) return 0 ;; esac
    _u_exe=$(readlink "$_u_dir/exe" 2>/dev/null || true)
    case "$_u_exe" in /mnt/base-us|/mnt/base-us/*|/mnt/us|/mnt/us/*) return 0 ;; esac
    if [ -d "$_u_dir/fd" ]; then
        for _u_fd in "$_u_dir"/fd/*; do
            [ -L "$_u_fd" ] || continue
            _u_t=$(readlink "$_u_fd" 2>/dev/null || true)
            case "$_u_t" in /mnt/base-us|/mnt/base-us/*|/mnt/us|/mnt/us/*) return 0 ;; esac
        done
    fi
    return 1
}

# 收集当前进程及其所有祖先 PID，避免自杀
_usbrel_ancestors() {
    _a_cur=$$
    _a_out=" $_a_cur "
    _a_i=0
    while [ "$_a_i" -lt 16 ]; do
        _a_i=$((_a_i + 1))
        _a_pp=$(awk '/^PPid:/ { print $2; exit }' "$USBREL_PROC/$_a_cur/status" 2>/dev/null || true)
        case "$_a_pp" in ''|0|1|*[!0-9]*) break ;; esac
        _a_out="$_a_out$_a_pp "
        _a_cur=$_a_pp
    done
    printf '%s' "$_a_out"
}

# 1. 清理所有仍占用 /mnt/base-us 或 /mnt/us 的 VeraDroid 残留进程
usbrel_parse_count() {
    case "$1" in *usb_holders=*' killed=0') ;; *) return 1 ;; esac
    _kh_n=${1##*usb_holders=}
    _kh_n=${_kh_n% killed=0}
    case "$_kh_n" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_kh_n"
}
_usbrel_count_holders() {
    [ -d "$USBREL_PROC" ] && [ -r "$USBREL_PROC" ] && [ -x "$USBREL_PROC" ] || return 1
    # A read-only native pass avoids a tr fork for every PID on a single core.
    if [ "$USBREL_PROC" = /proc ] && [ -x "$USBREL_VD/bin/veradroidd" ] &&
        _kh_report=$("$USBREL_VD/bin/veradroidd" usb-release /proc --dry-run 2>/dev/null); then
        usbrel_parse_count "$_kh_report" && return 0
    fi
    _kh_count=0
    for _kh_d in "$USBREL_PROC"/[0-9]*; do
        [ -d "$_kh_d" ] || continue
        _kh_cmd=$(tr '\000' ' ' < "$_kh_d/cmdline" 2>/dev/null || true)
        [ -n "$_kh_cmd" ] || continue
        usbrelease_is_vd_cmd "$_kh_cmd" || continue
        usbrelease_holds_us "$_kh_d" || continue
        _kh_count=$((_kh_count + 1))
    done
    echo "$_kh_count"
}

usbrelease_kill_holders() {
    if [ "$USBREL_PROC" = /proc ] && [ -x "$USBREL_VD/bin/veradroidd" ] &&
        _kh_report=$("$USBREL_VD/bin/veradroidd" usb-release /proc 2>/dev/null); then
        _kh_total=${_kh_report##* killed=}
        case "$_kh_total" in
            ''|*[!0-9]*) ;;
            *) printf '%s\n' "$_kh_total"; return 0 ;;
        esac
    fi
    _kh_anc=$(_usbrel_ancestors)
    _kh_killed=0
    for _kh_pass in 1 2; do
        _kh_sig=TERM
        [ "$_kh_pass" = 2 ] && _kh_sig=KILL
        _kh_found=0
        for _kh_d in "$USBREL_PROC"/[0-9]*; do
            [ -d "$_kh_d" ] || continue
            _kh_pid=${_kh_d##*/}
            case "$_kh_pid" in 0|1|*[!0-9]*) continue ;; esac
            case "$_kh_anc" in *" $_kh_pid "*) continue ;; esac
            _kh_cmd=$(tr '\000' ' ' < "$_kh_d/cmdline" 2>/dev/null || true)
            [ -n "$_kh_cmd" ] || continue
            usbrelease_is_vd_cmd "$_kh_cmd" || continue
            _kh_exe=$(readlink "$_kh_d/exe" 2>/dev/null || :)
            usbrelease_is_vd_cmd "$_kh_cmd" "$_kh_exe" || continue
            usbrelease_holds_us "$_kh_d" || continue
            _kh_found=1
            "$USBREL_KILL" "-$_kh_sig" "$_kh_pid" 2>/dev/null || true
            _kh_killed=$((_kh_killed + 1))
            _usbrel_log "holder_kill pass=$_kh_pass sig=$_kh_sig pid=$_kh_pid cmd=$(printf '%s' "$_kh_cmd" | cut -c1-80)"
        done
        [ "$_kh_found" = 0 ] && break
        [ "$_kh_pass" = 1 ] && { usleep 300000 2>/dev/null || sleep 1; }
    done
    echo "$_kh_killed"
}

# 2. 强制解绑所有残留的 veradroid* loop 设备（防止 mmcblk0p4 / /mnt/base-us 报 EBUSY）
usbrelease_detach_loops() {
    _dl_n=0
    _dl_try=0
    while [ "$_dl_try" -lt 3 ]; do
        _dl_try=$((_dl_try + 1))
        _dl_left=0
        _dl_raw=$("$USBREL_LOSETUP" -a 2>/dev/null) || return 1
        _dl_list=$(printf '%s\n' "$_dl_raw" | awk -F: '/veradroid/ { print $1 }') || return 1
        [ -n "$_dl_list" ] || break
        for _dl_dev in $_dl_list; do
            if "$USBREL_LOSETUP" -d "$_dl_dev" 2>/dev/null; then
                _dl_n=$((_dl_n + 1))
                _usbrel_log "loop_detached dev=$_dl_dev try=$_dl_try"
            else
                _dl_left=$((_dl_left + 1))
            fi
        done
        [ "$_dl_left" = 0 ] && break
        sync 2>/dev/null || true
        usleep 200000 2>/dev/null || sleep 1
    done
    echo "$_dl_n"
}

_usbrel_volumd_up() {
    if command -v status >/dev/null 2>&1; then
        status volumd 2>/dev/null | grep -Eq '^volumd[[:space:]]+start/running([,[:space:]]|$)' && return 0
    fi
    pgrep -x volumd >/dev/null 2>&1 && return 0
    return 1
}

_usbrel_volumd_start() {
    if command -v start >/dev/null 2>&1; then
        start volumd >/dev/null 2>&1 && return 0
    fi
    return 1
}

# 3. 确认 Kindle 的 volumd（USB 导出守护进程）处于运行态，若停则自愈拉起
usbrelease_ensure_volumd() {
    if "$USBREL_VOLUMD_CHECK" >/dev/null 2>&1; then
        echo "running"
        return 0
    fi
    _usbrel_log "volumd_stopped: restarting"
    if "$USBREL_VOLUMD_START" >/dev/null 2>&1 && "$USBREL_VOLUMD_CHECK" >/dev/null 2>&1; then
        echo "restarted"
        return 0
    fi
    echo "failed"
    return 1
}

# 入口：返回 Kindle 原系统前执行完整 USB 释放保护与后置不变量自检
usbrelease_guard() {
    cd / 2>/dev/null || true
    _ug_killed=$(usbrelease_kill_holders)
    sync 2>/dev/null || true
    _ug_loops=$(usbrelease_detach_loops) || _ug_loops=unknown
    _ug_vol=$(usbrelease_ensure_volumd) || _ug_vol=failed
    _ug_rem_holders=$(_usbrel_count_holders) || _ug_rem_holders=unknown

    # 后置计数
    _ug_rem_loops=unknown
    if _ug_raw=$("$USBREL_LOSETUP" -a 2>/dev/null); then
        _ug_rem_loops=$(printf '%s\n' "$_ug_raw" | awk '/veradroid/ { n++ } END { print n+0 }') || _ug_rem_loops=unknown
    fi
    _ug_ready=1
    [ "$_ug_loops" != unknown ] && [ "$_ug_rem_loops" = 0 ] || _ug_ready=0
    [ "$_ug_rem_holders" = 0 ] || _ug_ready=0
    case "$_ug_vol" in running|restarted) ;; *) _ug_ready=0 ;; esac

    _usbrel_log "usb_ready=$_ug_ready killed=$_ug_killed loops_detached=$_ug_loops rem_loops=$_ug_rem_loops volumd=$_ug_vol rem_holders=$_ug_rem_holders"
    printf 'usb_ready=%s killed=%s loops_detached=%s rem_loops=%s volumd=%s rem_holders=%s\n' \
        "$_ug_ready" "$_ug_killed" "$_ug_loops" "$_ug_rem_loops" "$_ug_vol" "$_ug_rem_holders"
    [ "$_ug_ready" = 1 ]
}
