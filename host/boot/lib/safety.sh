# SPDX-License-Identifier: GPL-3.0-or-later
# Mini 防变砖：启动闸门 + 连续失败计数 + 安全模式 + 宿主备份回滚（vd-safety）
# 用法：由 veradroid.sh / watchdog.sh / afterboot.sh source 调用；独立调用可做离线测试。
# 失败只拒绝本次启动并退回 Kindle 原生 UI；连续 2 次失败写 safe-mode 阻止死循环。

SAFETY_DIR=${VD:-/mnt/base-us/veradroid-mini}
type t >/dev/null 2>&1 || t() { echo "$*"; }
SAFE_FLAG=$SAFETY_DIR/safe-mode
FAIL_DB=$SAFETY_DIR/boot-failures
SAFE_MAX_FAILS=${SAFE_MAX_FAILS:-2}
SAFE_COOLDOWN=${SAFE_COOLDOWN:-45}

safety_msg() {
    if type splash >/dev/null 2>&1; then
        splash "$1" "${2:-40}" && return 0
    fi
    eips 1 2 "$3" >/dev/null 2>&1
    return 0
}

safety_fail_count() { cat "$FAIL_DB" 2>/dev/null | tr -dc '0-9' || true; }

safety_fail() {
    n=$(safety_fail_count); n=$((${n:-0} + 1))
    echo "$n" >"$FAIL_DB" 2>/dev/null || true
    date +%s >"$SAFETY_DIR/boot-fail-ts" 2>/dev/null || true
    t "safety: start failed ($n/$SAFE_MAX_FAILS): ${1:-?}"
    if [ "$n" -ge "$SAFE_MAX_FAILS" ]; then
        : >"$SAFE_FLAG" 2>/dev/null || true
        t "safety: entered SAFE MODE after $n consecutive failures (remove $SAFE_FLAG to re-enable)"
        safety_msg "VeraDroid 连续 $n 次启动失败，已进入安全模式。Kindle 原系统不受影响。修复后删除 veradroid-mini/safe-mode 即可恢复。" 60 \
                   "VeraDroid failed $n times: SAFE MODE. Delete veradroid-mini/safe-mode to retry."
    fi
    return 0
}

safety_ok() {
    [ -s "$FAIL_DB" ] || [ -f "$SAFE_FLAG" ] || [ -f "$SAFETY_DIR/boot-fail-ts" ] || return 0
    rm -f "$FAIL_DB" "$SAFETY_DIR/boot-fail-ts" "$SAFE_FLAG" 2>/dev/null || true
    t "safety: boot completed, failure counter cleared"
    return 0
}

safety_preflight() {
    _sp_fail() {
        t "safety preflight: $1"
        safety_msg "$2" 45 "$3"
        safety_fail "$1"
        return 1
    }

    if [ -f "$SAFE_FLAG" ]; then
        t "safety preflight: safe-mode flag present, refusing to start"
        safety_msg "VeraDroid 处于安全模式（上次连续启动失败）。修好后删除 veradroid-mini/safe-mode 再试。" 45 \
                   "VeraDroid is in SAFE MODE. Delete veradroid-mini/safe-mode to retry."
        return 1
    fi

    _sp_ts=$(cat "$SAFETY_DIR/boot-fail-ts" 2>/dev/null | tr -dc '0-9')
    if [ -n "$_sp_ts" ]; then
        _sp_now=$(date +%s 2>/dev/null || echo 0)
        if [ "$_sp_now" -gt 0 ] && [ $((_sp_now - _sp_ts)) -lt "$SAFE_COOLDOWN" ]; then
            t "safety preflight: cooldown $((_sp_now - _sp_ts))s < ${SAFE_COOLDOWN}s"
            safety_msg "刚刚启动失败过，请稍等片刻再点一次。" 25 "VeraDroid failed just now, wait a moment and retry."
            return 1
        fi
    fi

    _sp_img=${SYSTEM_IMG:-/mnt/base-us/veradroid-mini-sys.img}
    _sp_sys=${SYS:-/mnt/base-us/system/veradroid-mini}
    if [ ! -s "$_sp_img" ] && [ ! -d "$_sp_sys/rootfs" ]; then
        _sp_fail "system image/rootfs missing ($_sp_img)" \
                 "VeraDroid：系统镜像不见了，请重新运行安装脚本。" \
                 "VeraDroid: system image missing, please re-run the installer."
        return 1
    fi

    _sp_free=$(df -k /mnt/base-us 2>/dev/null | awk 'NR==2 {print $4}')
    if [ -n "${_sp_free:-}" ] && [ "$_sp_free" -lt 65536 ]; then
        _sp_fail "low disk space on /mnt/base-us (${_sp_free}KB)" \
                 "VeraDroid：Kindle 存储快满了（少于 64MB），清出空间后再启动。" \
                 "VeraDroid: Kindle storage almost full, free some space first."
        return 1
    fi

    if [ -d "$SAFETY_DIR/kmod" ] && ! ls "$SAFETY_DIR/kmod/$(uname -r)"/*/binder.ko >/dev/null 2>&1; then
        t "safety preflight: no binder.ko under kmod/$(uname -r)/ (continuing)"
    fi

    return 0
}

safety_backup() {
    _sb_dir=$SAFETY_DIR/backup
    mkdir -p "$_sb_dir" 2>/dev/null || return 0
    _sb_tag=${1:-manual}; _sb_ts=$(date +%Y%m%d-%H%M%S)
    _sb_f=$_sb_dir/host-$_sb_tag-$_sb_ts.tar.gz
    if [ -e "$_sb_f" ]; then
        _sb_n=1
        while [ -e "$_sb_dir/host-$_sb_tag-$_sb_ts.$_sb_n.tar.gz" ]; do _sb_n=$((_sb_n + 1)); done
        _sb_f=$_sb_dir/host-$_sb_tag-$_sb_ts.$_sb_n.tar.gz
    fi
    _sb_items=
    for _sb_i in boot bin models version kmod.id; do
        [ -e "$SAFETY_DIR/$_sb_i" ] && _sb_items="$_sb_items $_sb_i"
    done
    [ -n "$_sb_items" ] || return 1
    tar czf "$_sb_f" -C "$SAFETY_DIR" $_sb_items 2>/dev/null || { rm -f "$_sb_f"; return 1; }
    t "safety: backup $_sb_f ($(wc -c < "$_sb_f" 2>/dev/null) bytes)"
    ls -1t "$_sb_dir"/host-*.tar.gz 2>/dev/null | tail -n +3 | while read -r _sb_old; do rm -f "$_sb_old"; done
    return 0
}

safety_backup_auto() {
    _sa_stamp=$SAFETY_DIR/backup/.stamp
    _sa_ver=$(cat "${SYS:-/mnt/base-us/system/veradroid-mini}/version" "$SAFETY_DIR/version" 2>/dev/null | head -n 1)
    _sa_kid=$(cat "$SAFETY_DIR/kmod.id" 2>/dev/null | head -n 1)
    _sa_now="$_sa_ver:$_sa_kid"
    [ "$_sa_now" != ":" ] || return 0
    [ "$_sa_now" = "$(cat "$_sa_stamp" 2>/dev/null)" ] && return 0
    safety_backup "${1:-auto}" || return 0
    mkdir -p "$SAFETY_DIR/backup" 2>/dev/null || return 0
    echo "$_sa_now" >"$_sa_stamp" 2>/dev/null || true
    return 0
}

safety_rollback() {
    _sr_dir=$SAFETY_DIR/backup
    _sr_f=${1:-$(ls -1t "$_sr_dir"/host-*.tar.gz 2>/dev/null | head -1)}
    [ -n "$_sr_f" ] && [ -f "$_sr_f" ] || { echo "没有可用的备份（$_sr_dir）"; return 1; }
    echo "回滚到 $_sr_f"
    _sr_list=$(tar tzf "$_sr_f" 2>/dev/null) || { echo "备份文件损坏"; return 1; }
    if printf '%s\n' "$_sr_list" | grep -qE '(^/|(^|/)\.\.(/|$))'; then
        echo "备份文件包含不安全路径，已拒绝解包"
        return 1
    fi
    tar xzf "$_sr_f" -C "$SAFETY_DIR" || { echo "解包失败"; return 1; }
    rm -f "$FAIL_DB" "$SAFE_FLAG" "$SAFETY_DIR/boot-fail-ts" 2>/dev/null || true
    echo "完成。重新启动 VeraDroid Mini 即可。"
    return 0
}
