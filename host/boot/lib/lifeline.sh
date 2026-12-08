# SPDX-License-Identifier: GPL-3.0-or-later
# Mini vd-lifeline：常开管理端口（防变砖）。在宿主层运行，不依赖 Android 容器且不随 stop.sh 退出。
# 需要用户公钥文件：$VD/ssh/my-public-keys.txt；默认 LIFELINE=0，设 LIFELINE=1 或 `vdctl on` 启用。

VD=${VD:-/mnt/base-us/veradroid-mini}
W=${W:-/dev/shm/veradroid-mini}
LIFELINE=${LIFELINE:-0}
LIFELINE_PORT=${LIFELINE_PORT:-2222}
LIFELINE_KEEP=${LIFELINE_KEEP:-1}
LIFELINE_AWAKE=${LIFELINE_AWAKE:-0}
LIFELINE_USB=${LIFELINE_USB:-0}
LIFELINE_SUP_S=${LIFELINE_SUP_S:-30}
LIFELINE_DIR=$VD/ssh
LIFELINE_RUN=${LIFELINE_RUN:-/dev/lifeline-mini}
LIFELINE_LOG=$W/lifeline.log

type t >/dev/null 2>&1 || t() { echo "$*"; }
type alive >/dev/null 2>&1 || alive() { _a=$(cat "$1" 2>/dev/null); [ -n "$_a" ] && kill -0 "$_a" 2>/dev/null; }
type guard_now >/dev/null 2>&1 || guard_now() { awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo 0; }
lifeline_t() { t "lifeline: $*"; }

lifeline_setting() {
    _lsg=
    [ -f "$VD/settings.test" ] && _lsg=$(sed -n 's/^LIFELINE=\([01]\)$/\1/p' "$VD/settings.test" 2>/dev/null | tail -1)
    if [ -z "$_lsg" ] && [ -n "${SYS:-}" ] && [ -f "$SYS/settings.conf" ]; then
        _lsg=$(sed -n 's/^LIFELINE=\([01]\)$/\1/p' "$SYS/settings.conf" 2>/dev/null | tail -1)
    fi
    echo "${_lsg:-${LIFELINE:-0}}"
}

lifeline_dropbear() {
    for _ld in /usr/sbin/dropbear /usr/bin/dropbear /mnt/us/usbnet/bin/dropbear "$LIFELINE_DIR/dropbear" "$VD/bin/dropbear"; do
        [ -x "$_ld" ] && { echo "$_ld"; return 0; }
    done
    return 1
}

lifeline_port_open() {
    _lp_h=$(printf '%04X' "$2" 2>/dev/null) || return 1
    [ -r "$1" ] || return 1
    awk -v h=":$_lp_h" 'NR > 1 && $4 == "0A" && substr($2, length($2) - 4) == h { f = 1 } END { exit !f }' "$1" 2>/dev/null
}

lifeline_keys() {
    kf=$LIFELINE_DIR/my-public-keys.txt
    [ -f "$kf" ] || { echo 0; return 1; }
    mkdir -p "$LIFELINE_RUN" 2>/dev/null || return 1
    chmod 700 "$LIFELINE_RUN" 2>/dev/null || true
    _lk_bom=$(printf '\357\273\277')
    tr -d '\r' < "$kf" 2>/dev/null | sed "1s/^$_lk_bom//" | awk '
        $1 ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)$/ \
            && $2 ~ /^AAAA[A-Za-z0-9+\/]+=*$/ && length($2) >= 60 { print $1 " " $2 }' > "$LIFELINE_RUN/authorized_keys"
    chmod 600 "$LIFELINE_RUN/authorized_keys" 2>/dev/null || true
    awk 'NF == 2 { n++ } END { print n + 0 }' "$LIFELINE_RUN/authorized_keys"
}

lifeline_hostkey() {
    hk=$LIFELINE_DIR/device_host_key
    if [ ! -s "$hk" ]; then
        mkdir -p "$LIFELINE_DIR" 2>/dev/null
        dk=
        for _dk in /usr/bin/dropbearkey /mnt/us/usbnet/bin/dropbearkey "$LIFELINE_DIR/dropbearkey" "$VD/bin/dropbearkey"; do
            [ -x "$_dk" ] && { dk=$_dk; break; }
        done
        [ -n "$dk" ] || dk=$(command -v dropbearkey 2>/dev/null || true)
        [ -x "$dk" ] || { lifeline_t "no dropbearkey, cannot make a host key"; return 1; }
        $dk -t ed25519 -f "$hk" >/dev/null 2>&1 || $dk -t rsa -s 2048 -f "$hk" >/dev/null 2>&1 || {
            lifeline_t "dropbearkey failed"; return 1; }
        sync
    fi
    cp "$hk" "$LIFELINE_RUN/host_key" 2>/dev/null && chmod 600 "$LIFELINE_RUN/host_key" || return 1
}

lifeline_alive() {
    _la_p=$(cat "$W/lifeline.pid" 2>/dev/null)
    case "$_la_p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$_la_p" 2>/dev/null || return 1
    lifeline_port_open /proc/net/tcp "$LIFELINE_PORT"
}

lifeline_own_pid() {
    for _op in /proc/[0-9]*; do
        _oc=$(tr '\0' ' ' <"$_op/cmdline" 2>/dev/null) || continue
        case "$_oc" in
            *"-p 0.0.0.0:$LIFELINE_PORT "*) ;;
            *) continue ;;
        esac
        case "$_oc" in
            *"-D $LIFELINE_RUN"*) echo "${_op#/proc/}"; return 0 ;;
        esac
    done
    return 1
}

lifeline_fw() {
    command -v iptables >/dev/null 2>&1 || return 0
    for _iw in wlan0 usb0; do
        [ -d "/sys/class/net/$_iw" ] || continue
        if [ "$1" = add ]; then
            iptables -C INPUT -i "$_iw" -p tcp --dport "$LIFELINE_PORT" -j ACCEPT 2>/dev/null && continue
            iptables -I INPUT -i "$_iw" -p tcp --dport "$LIFELINE_PORT" -j ACCEPT 2>/dev/null && echo "$_iw" >> "$LIFELINE_RUN/fw.rules"
        else
            iptables -C INPUT -i "$_iw" -p tcp --dport "$LIFELINE_PORT" -j ACCEPT 2>/dev/null \
                && iptables -D INPUT -i "$_iw" -p tcp --dport "$LIFELINE_PORT" -j ACCEPT 2>/dev/null
        fi
    done
    return 0
}

lifeline_keep() {
    [ "$LIFELINE_KEEP" = 1 ] || return 0
    [ -d /sys/class/net/wlan0 ] || return 0
    iwconfig wlan0 power off >/dev/null 2>&1
    [ "$LIFELINE_AWAKE" = 1 ] && lipc-set-prop com.lab126.powerd preventScreenSaver 1 >/dev/null 2>&1
    return 0
}

lifeline_status_write() {
    mkdir -p "$LIFELINE_DIR" 2>/dev/null
    {
        if lifeline_alive; then echo "VeraDroid Mini 常开端口：开（只能公钥登录）"; else echo "VeraDroid Mini 常开端口：关"; fi
        echo "端口：$LIFELINE_PORT"
        echo "Wi-Fi IP：$(ifconfig wlan0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)"
        echo "USB IP：$(ifconfig usb0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)（插 USB 线）"
        echo "公钥文件：$LIFELINE_DIR/my-public-keys.txt（$(awk 'NF == 2 { n++ } END { print n + 0 }' "$LIFELINE_RUN/authorized_keys" 2>/dev/null) 把生效）"
        echo "开关：vdctl on / vdctl off"
        echo "控制：vdctl status | stop | restart | rescue | rollback"
        echo "生成时间：$(date)"
    } > "$LIFELINE_DIR/status.txt" 2>/dev/null
    sync
}

lifeline_start() {
    [ "$LIFELINE" = 1 ] || return 0
    mkdir -p "$W" 2>/dev/null || true
    lifeline_alive && return 0
    _ls_db=$(lifeline_dropbear) || {
        lifeline_t "no dropbear on this device (system / diagnostics package / bin)"; return 1; }
    mkdir -p "$LIFELINE_RUN" 2>/dev/null && chmod 700 "$LIFELINE_RUN" 2>/dev/null
    if lifeline_port_open /proc/net/tcp "$LIFELINE_PORT"; then
        _ls_own=$(lifeline_own_pid)
        if [ -n "$_ls_own" ]; then
            mkdir -p "$LIFELINE_RUN" 2>/dev/null && chmod 700 "$LIFELINE_RUN" 2>/dev/null
            _ls_n=0
            [ -f "$LIFELINE_DIR/my-public-keys.txt" ] && _ls_n=$(lifeline_keys)
            lifeline_hostkey >/dev/null 2>&1
            echo "$_ls_own" > "$W/lifeline.pid"
            lifeline_t "on: adopted previous dropbear ($_ls_own) on port $LIFELINE_PORT, ${_ls_n:-0} key(s)"
            echo 0 > "$W/lifeline.fails"
            lifeline_status_write
            return 0
        fi
        lifeline_t "port $LIFELINE_PORT is already in use by another program, not starting"
        return 1
    fi
    _ls_n=$(lifeline_keys) || { lifeline_t "no my-public-keys.txt at $LIFELINE_DIR"; return 1; }
    [ "$_ls_n" -ge 1 ] 2>/dev/null || {
        lifeline_t "my-public-keys.txt has no valid public key line, not starting"; return 1; }
    lifeline_hostkey || return 1
    lifeline_fw add
    lifeline_keep
    _ls_help=$("$_ls_db" -h 2>&1 || true)
    _ls_extra=
    case "$_ls_help" in *"	-s "*|*"-s	"*|*"-s\n"*|*"Disable password logins"*) _ls_extra="$_ls_extra -s" ;; esac
    case "$_ls_help" in *"	-g "*|*"-g	"*|*"-g\n"*|*"Disable password logins for root"*) _ls_extra="$_ls_extra -g" ;; esac
    if [ "$_ls_db" != "$LIFELINE_RUN/dropbear" ]; then
        cp "$_ls_db" "$LIFELINE_RUN/dropbear" 2>/dev/null && chmod 0755 "$LIFELINE_RUN/dropbear" 2>/dev/null && _ls_db="$LIFELINE_RUN/dropbear"
    fi
    ( cd / && exec setsid "$_ls_db" -p "0.0.0.0:$LIFELINE_PORT" -r "$LIFELINE_RUN/host_key" \
        -D "$LIFELINE_RUN" $_ls_extra -P "$W/lifeline.pid" ) </dev/null >>"$LIFELINE_LOG" 2>&1 &
    _ls_w=0
    while [ "$_ls_w" -lt 5 ]; do
        sleep 1
        lifeline_alive && break
        _ls_w=$((_ls_w + 1))
    done
    if lifeline_alive; then
        _ls_ip=$(ifconfig wlan0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)
        _ls_us=$(ifconfig usb0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)
        lifeline_t "on: port $LIFELINE_PORT, $_ls_n key(s)${_ls_ip:+, wifi $_ls_ip}${_ls_us:+, usb $_ls_us}"
        echo 0 > "$W/lifeline.fails"
        lifeline_status_write
        return 0
    fi
    lifeline_t "start failed: see $LIFELINE_LOG"
    return 1
}

lifeline_stop() {
    _lx_p=$(cat "$W/lifeline.pid" 2>/dev/null)
    case "$_lx_p" in ''|*[!0-9]*) ;; *)
        kill "$_lx_p" 2>/dev/null; sleep 1
        kill -0 "$_lx_p" 2>/dev/null && kill -9 "$_lx_p" 2>/dev/null ;;
    esac
    rm -f "$W/lifeline.pid"
    [ -f "$LIFELINE_RUN/fw.rules" ] && { lifeline_fw del; rm -f "$LIFELINE_RUN/fw.rules"; }
    [ "$LIFELINE_AWAKE" = 1 ] && lipc-set-prop com.lab126.powerd preventScreenSaver 0 >/dev/null 2>&1
    rm -rf "$LIFELINE_RUN"
    echo 0 > "$W/lifeline.fails" 2>/dev/null || true
    lifeline_t "off"
    lifeline_status_write
    return 0
}

lifeline_usb_up() {
    [ "$LIFELINE_USB" = 1 ] || return 0
    [ -d /sys/class/net/usb0 ] && return 0
    for _un in /usr/sbin/usbnetwork /usr/bin/usbnetwork /mnt/us/usbnet/bin/usbnetwork; do
        [ -x "$_un" ] && { "$_un" on >/dev/null 2>&1; lifeline_t "usbnetwork on"; return 0; }
    done
    return 0
}

lifeline_tick() {
    [ "$LIFELINE" = 1 ] || return 0
    lifeline_alive && return 0
    _lk_now=$(guard_now); _lk_try=$(cat "$W/lifeline.try" 2>/dev/null)
    case "$_lk_try" in ''|*[!0-9]*) _lk_try=0 ;; esac
    _lk_f=$(cat "$W/lifeline.fails" 2>/dev/null); case "$_lk_f" in ''|*[!0-9]*) _lk_f=0 ;; esac
    _lk_wait=$(( _lk_f < 5 ? 0 : (_lk_f - 4) * 300 ))
    [ "$_lk_wait" -gt 1800 ] && _lk_wait=1800
    [ "$_lk_wait" -gt 0 ] && [ $((_lk_now - _lk_try)) -lt "$_lk_wait" ] && return 0
    echo "$_lk_now" > "$W/lifeline.try"
    lifeline_usb_up
    if lifeline_start; then
        echo 0 > "$W/lifeline.fails"
    else
        _lk_f=$((_lk_f + 1)); echo "$_lk_f" > "$W/lifeline.fails"
        lifeline_t "attempt $_lk_f failed (next retry backs off after 5)"
    fi
}

lifeline_supervisor() {
    while :; do
        sleep "$LIFELINE_SUP_S"
        [ -d "$VD/boot" ] || break
        if [ "$(lifeline_setting)" != 1 ]; then
            LIFELINE=1 lifeline_stop
            break
        fi
        LIFELINE=1
        lifeline_tick
    done
    rm -f "$W/lifeline.sup.pid" "$W/lifeline.pid"
}

lifeline_arm() {
    [ "$(lifeline_setting)" = 1 ] || return 0
    lifeline_dropbear >/dev/null 2>&1 || {
        lifeline_t "no dropbear on this device, skipping supervisor"
        return 1
    }
    LIFELINE=1
    mkdir -p "$W" 2>/dev/null || true
    if ! alive "$W/lifeline.sup.pid"; then
        ( cd / && lifeline_supervisor ) </dev/null >/dev/null 2>&1 &
        echo $! > "$W/lifeline.sup.pid"
    fi
    lifeline_start
}
