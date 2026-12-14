# SPDX-License-Identifier: GPL-3.0-or-later
# Re-create installd profile / data dirs immediately before pm install.
# A clean 32-bit image (or a mid-boot race) can drop them; installd then
# fails with create_app_data -1 / "Failed to prepare .../profiles/cur/0/<pkg>"
# (WeRead on KT5 2022, user diag 092A032524017).
ensure_installd_dirs() {
    mkdir -p $SYS/data/misc/profiles/cur/0 $SYS/data/misc/profiles/ref              $SYS/data/data $SYS/data/app $SYS/data/app-lib $SYS/data/dalvik-cache 2>/dev/null
    chown 1000:1000 $SYS/data/misc/profiles $SYS/data/misc/profiles/cur         $SYS/data/misc/profiles/cur/0 $SYS/data/misc/profiles/ref 2>/dev/null
    chmod 0771 $SYS/data/misc/profiles $SYS/data/misc/profiles/cur         $SYS/data/misc/profiles/cur/0 $SYS/data/misc/profiles/ref         $SYS/data/data $SYS/data/app 2>/dev/null
}

# 开机后处理：等 sys.boot_completed=1，把 $VD/apps/*.apk 装进系统（装好即删），装完打开桌面。
# 用户把 APK 通过 USB 放进 Kindle 的 veradroid/apps/ 即可。
# 剪贴板：TrustManager 的“设备已锁定”默认是 1，只有锁屏报告状态变化时才重算；我们没有 SystemUI 锁屏，
# ClipboardService 于是对所有应用返回空剪贴板。替锁屏报告一次（ITrustManager 第 5 个方法 reportKeyguardShowingChanged），
# 它按“没有密码、没显示锁屏”重算成未锁定。开机后、system_server 软重启后、屏保解冻后各调一次（重复调用无副作用）。
trust_unlock() {
    adb_sh_t 15 'service call trust 5' >/dev/null 2>&1
}
# 桌面（VeraHome）和输入法（VeraIME）是镜像里的系统应用，开机 dexopt 只给它们 verify-profile（解释执行 + JIT）：
# 方块主页第一次画 1.5–2.2 s（Voyage 模拟器）。编成 speed 以后同一台 0.9–1.05 s，之后两次重搭 1.3–1.8 s -> 0.8–0.9 s、0.6–0.7 -> 0.35 s。
# 编一次约 10 秒（Voyage 模拟器 dex2oat，odex 3 MB），换了镜像（升级）以后开机 dexopt 会把它打回 verify-profile，所以每次开机看一眼
# dalvik-cache 里 odex 的过滤器（直接读 OAT 头，不起 JVM），不是 speed 就在开机 90 秒后低优先级编一次。冻结 / 屏保时不编。
# VeraDroid Mini does not ship VeraHome; skip launcher AOT completely.
home_aot() {
    return 0
}
# 允许“未知来源”（Settings.Secure.install_non_market_apps = 1）。系统里没有“设置”应用，这个开关用户打不开；关着时 Android 里
# 的一切安装（文件管理器 / 浏览器点 APK、应用自己的更新）都被软件包安装程序拦下：“出于安全考虑，您的手机已设置为禁止安装
# 来源不明的应用”，点“设置”也没反应（社区 Oasis 3，0.8.13：“本地安装不了软件”）。新机型 435338c 在 afterboot 里做了，
# 老机型线是在那之前分出来的，一直没有。每次开机都看：先在宿主侧读 settings_secure.xml（不起 JVM），不是 1 才写。
unknown_sources_allow() {
    grep -qs 'name="install_non_market_apps" value="1"' $SYS/data/system/users/0/settings_secure.xml && return 0
    adb_sh 'settings put secure install_non_market_apps 1' >/dev/null 2>&1 || return 1
    t "after_boot: install_non_market_apps=1 (unknown sources allowed)"
    return 0
}
adb_sh() {
    # Refresh into a live container; never run host sh if vd_in fails (empty prefix).
    pref=$(vd_in) || return 1
    [ -n "$pref" ] || return 1
    # am / pm / settings 是 ART 进程：栈限制按正在跑的镜像定（vd_art_stack，在子 shell 里改，不影响调用者）
    ( vd_art_stack
      $pref /system/bin/sh -c "export PATH=/system/bin:/system/xbin ANDROID_DATA=/data ANDROID_ROOT=/system; $*" )
}
# 带时限的 adb_sh：adb_sh_t <秒> 命令（新机型 pw6 / k49 的 afterboot.sh 里有同名函数；老机型线一直没有，webadmin.sh 的无线调试
# 全部走它，调用时是 "adb_sh_t: not found"：wa_adb_on 永远为假，无线调试开不起来）。到时限就放手，调用者的循环接着往下。
adb_sh_t() {
    tt=$1; shift
    pref=$(vd_in) || return 1
    [ -n "$pref" ] || return 1
    ( vd_art_stack
      vd_timeout "$tt" $pref /system/bin/sh -c "export PATH=/system/bin:/system/xbin ANDROID_DATA=/data ANDROID_ROOT=/system; $*" )
}

# 包是否已安装：读 PackageManager 自己维护的 packages.list（宿主上直接读文件，不用为一次查询起一个 JVM）
pkg_installed() { grep -q "^$1 " $SYS/data/system/packages.list 2>/dev/null; }

# ---- apps 文件夹里装不上的 APK（用户诊断 632015：一个下载不完整的 APK 每次开机都重试，用户一直不知道为什么）----
apk_size() { wc -c < "$1" 2>/dev/null | tr -d ' '; }
# 安装前的检查：返回 0 并打印原因 = 这个文件肯定装不上
apk_precheck() {
    sz=$(apk_size "$1")
    [ "${sz:-0}" -ge 1024 ] 2>/dev/null || { echo "文件是空的或太小（${sz:-0} 字节），多半是下载或拷贝没有完成。请重新下载后再放进来。"; return 0; }
    case "$(dd if="$1" bs=4 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')" in
        504b0304) apk_abi_check "$1"; return $? ;;
    esac
    echo "这不是 APK 安装包（文件开头不是 ZIP 格式，可能是网页、压缩包或别的文件改了名字）。请从应用官网重新下载 .apk 文件。"
    return 0
}
apk_abi_check() { # $1 = apk
    [ "${APK_ABI_CHECK:-on}" = off ] && return 1
    command -v unzip >/dev/null 2>&1 || return 1
    aac_l=$(unzip -l "$1" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && NF >= 4 && $NF ~ /^lib\/[^\/]+\/[^\/]+\.so$/ { print $NF }')
    [ -n "$aac_l" ] || return 1                        # 没有原生库：和 ABI 无关
    aac_64=$(printf '%s\n' "$aac_l" | sed -n 's#^lib/arm64-v8a/##p' | sort -u)
    aac_32=$(printf '%s\n' "$aac_l" | sed -n 's#^lib/armeabi-v7a/##p' | sort -u)
    [ -n "$aac_32" ] || aac_32=$(printf '%s\n' "$aac_l" | sed -n 's#^lib/armeabi/##p' | sort -u)
    [ -n "$aac_64" ] || return 1                       # 没有 64 位库：32 位是不是全的没法比（x86-only 交给 PackageManager 报）
    n64=$(printf '%s\n' "$aac_64" | grep -c .)
    n32=$(printf '%s\n' "$aac_32" | grep -c .)
    miss=$(printf '%s\n' "$aac_64" | while read -r so; do printf '%s\n' "$aac_32" | grep -qxF "$so" || echo "$so"; done)
    nm=$(printf '%s\n' "$miss" | grep -c .)
    if [ "$n32" -eq 0 ] || { [ "$nm" -ge 3 ] && [ $((n32 * 10)) -lt $((n64 * 8)) ]; }; then
        echo "这个安装包没有完整的 32 位版本，Kindle 上无法运行（32 位库 $n32 个，64 位库 $n64 个，缺 $(printf '%s\n' "$miss" | head -n 3 | tr '\n' ' ')等）。请找这个应用的 32 位（armeabi-v7a）版本。"
        return 0
    fi
    return 1
}
# PackageManager 的失败代码 -> 给用户看的原因
apk_fail_reason() { # $1 = pm 输出  $2 = apk（可选，用来进一步判断“格式不对”是哪一种）
    case "$1" in
    *INSTALL_FAILED_OLDER_SDK*) echo "这个版本要求更新的 Android，VeraDroid 是 Android 7.1。请换一个支持 Android 7 的旧版本。" ;;
    *INSTALL_FAILED_NO_MATCHING_ABIS*|*INSTALL_FAILED_CPU_ABI_INCOMPATIBLE*) echo "这个安装包只有 64 位或 x86 版本，Kindle 只能运行 32 位 ARM（armeabi-v7a）的应用。" ;;
    *INSTALL_FAILED_INSUFFICIENT_STORAGE*) echo "Android 的存储空间不够。删掉一些应用或书后，把文件名末尾的 .failed 去掉，重启 VeraDroid 会再装一次。" ;;
    *INSTALL_FAILED_UPDATE_INCOMPATIBLE*|*INSTALL_FAILED_INCONSISTENT_CERTIFICATES*|*INSTALL_FAILED_SHARED_USER_INCOMPATIBLE*)
        echo "已经装着同一个应用，但签名不一样（来源不同）。先在桌面上卸载旧的再装。" ;;
    *INSTALL_FAILED_DUPLICATE_PERMISSION*|*INSTALL_FAILED_CONFLICTING_PROVIDER*) echo "和已经装着的另一个应用冲突（同名的权限或内容提供者）。" ;;
    *INSTALL_FAILED_MISSING_SPLIT*|*INSTALL_FAILED_INVALID_APK*) echo "这是拆分安装包（APKS / XAPK）里的一部分，单独装不上。请下载完整的单个 APK。" ;;
    *INSTALL_FAILED_MISSING_SHARED_LIBRARY*) echo "这个应用需要 Google 服务或系统里没有的组件，VeraDroid 里不能运行。" ;;
    *INSTALL_PARSE_FAILED_NO_CERTIFICATES*|*INSTALL_PARSE_FAILED_CERTIFICATE_ENCODING*|*INSTALL_PARSE_FAILED_INCONSISTENT_CERTIFICATES*)
        echo "安装包没有签名或签名损坏，多半是文件不完整。请重新下载。" ;;
    *INSTALL_PARSE_FAILED_*|*INSTALL_FAILED_INVALID_URI*)
        # 没下载完的 ZIP（结尾的中央目录没了，PackageManager 报 "zipro: Invalid file"）和拆分包（ZIP 里只有几个 .apk）分开说
        if [ -n "$2" ] && [ -f "$2" ]; then
            if ! tail -c 65558 "$2" 2>/dev/null | od -An -tx1 -v | tr -d ' \n' 2>/dev/null | grep -q 504b0506; then
                echo "安装包不完整（文件结尾缺了一截，多半是下载或拷贝中断了）。请重新下载后再放进来。"; return 0
            fi
            if command -v unzip >/dev/null 2>&1; then
                l=$(unzip -l "$2" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && NF >= 4 { print $NF }')
                if ! printf '%s\n' "$l" | grep -qx 'AndroidManifest.xml' && printf '%s\n' "$l" | grep -q '\.apk$'; then
                    echo "这是拆分安装包（APKS / XAPK，里面装着几个 APK），VeraDroid 只能装单个 APK。请下载完整的 APK 版本。"; return 0
                fi
            fi
        fi
        echo "安装包已损坏或格式不对，Android 7.1 读不了它的清单文件。请重新下载，或换一个旧一点的版本。" ;;
    *) echo "安装失败：$(printf '%s' "$1" | sed -n 's/.*Failure \[\([A-Z_]*\).*/\1/p' | head -1)。" ;;
    esac
}
# 重试计数（只在“没有拿到结论”时累加）：放在系统目录里，不在用户看得见的 apps 文件夹里
apk_tries_key() { printf '%s:%s' "$(basename "$1")" "$(apk_size "$1")" | tr -c 'A-Za-z0-9._:\n-' '_'; }
apk_tries_inc() {
    k=$(apk_tries_key "$1"); n=$(awk -v k="$k" '$1 == k { print $2 }' $SYS/apk-tries 2>/dev/null | tail -1)
    n=$(( ${n:-0} + 1 ))
    { grep -v "^$k " $SYS/apk-tries 2>/dev/null; echo "$k $n"; } > $SYS/apk-tries.tmp && mv -f $SYS/apk-tries.tmp $SYS/apk-tries
    echo $n
}
apk_tries_clear() { k=$(apk_tries_key "$1"); [ -f $SYS/apk-tries ] && { grep -v "^$k " $SYS/apk-tries > $SYS/apk-tries.tmp; mv -f $SYS/apk-tries.tmp $SYS/apk-tries; }; }
# 装不上：改名成 <文件名>.failed（不再每次开机重试），旁边写一个说明，Android 里弹通知（VeraHome 的 HostService 读 ctl/notice.*）
apk_failed() { # $1 = apk  $2 = 原因（中文）  $3 = pm 原始输出（可空）
    nm=$(basename "$1")
    apk_tries_clear "$1"
    mv -f "$1" "$1.failed" 2>/dev/null
    {
        echo "$nm 没有装上。"
        echo
        echo "原因：$2"
        echo
        echo "这个文件已经改名为 $nm.failed，VeraDroid 不会再自动安装它。"
        echo "换一个能用的安装包放进这个文件夹即可；想再试一次，就把文件名末尾的 .failed 去掉。"
        [ -n "$3" ] && { echo; echo "系统返回：$(printf '%s' "$3" | tr '\r\n' '  ' | cut -c1-300)"; }
    } > "$1.failed.txt" 2>/dev/null
    t "after_boot: install FAILED, renamed to $nm.failed: $2"
    notice "应用没有装上：$nm" "$2"
}
# 在 Android 里给用户看一条通知（VeraHome 的 HostService：通知栏一条 + 屏幕上一个提示框）。第一行标题，其余是正文。
notice() {
    [ -d $X/ctl ] || return 0
    n=$(date +%s)$$
    printf '%s\n%s\n' "$1" "$2" > $X/ctl/notice.$n.tmp && chmod 666 $X/ctl/notice.$n.tmp && mv -f $X/ctl/notice.$n.tmp $X/ctl/notice.$n
}

# 开机完成后的数据自检（2026-11-13 事故后加）：
#  1. Kindle 书库：开机前的清单（container_start 的 docs_snapshot）和安装器留下的安装前清单（veradroid/state/docs-manifest）里的文件
#     必须都还在；少了就大声记下来（veradroid.log、内核日志、veradroid/DOCUMENTS-LOSS.log）并从安装前备份补回。
#  2. PackageManager 删过用户 0 的数据（uiderrors.txt 里新出现 "Destroying user"）：同样大声记下来。
boot_data_check() {
    docs_verify $W/docs.before "after boot, list taken before the container started"
    bm=/mnt/base-us/veradroid-mini/state/docs-manifest
    [ -f $bm ] || [ ! -f /mnt/base-us/veradroid-mini-docs-manifest ] || bm=/mnt/base-us/veradroid-mini-docs-manifest   # root-legacy: 老版本安装器写在根目录
    if [ -f $bm ]; then
        docs_verify $bm "after the first boot of a new install, list taken by the installer" && t "documents: all $(wc -l < $bm | tr -d ' ') files of the pre-install list are present"
        mv -f $bm $bm.checked 2>/dev/null
    fi
    ue=$SYS/data/system/uiderrors.txt; n0=$(cat $W/uiderr.lines 2>/dev/null); n0=${n0:-0}
    if [ -f $ue ] && tail -n +$((n0 + 1)) $ue 2>/dev/null | grep -q 'Destroying user'; then
        m="!!! ANDROID USER DATA DESTROYED by PackageManager during this boot: $(tail -n +$((n0 + 1)) $ue | grep 'Destroying user' | head -n 1 | cut -c1-200)"
        t "$m"; echo "veradroid: $m" > /dev/kmsg 2>/dev/null; echo "[$(date '+%F %T')] $m" >> $VD/DOCUMENTS-LOSS.log 2>/dev/null
    fi
    return 0
}
# Shizuku（moe.shizuku.privileged.api）：宿主本来就是 root，装了 Shizuku 就在开机完成后（和传书 / 商店装好它之后）
# 替用户跑一次它自带的启动器 libshizuku.so，等于 root 模式启动，之后哪个应用能用 Shizuku 仍由用户在 Shizuku 里逐个授权。
# SHIZUKU_AUTOSTART=off 关掉。
shizuku_start() {
    [ "${SHIZUKU_AUTOSTART:-on}" = off ] && return 0
    pkg_installed moe.shizuku.privileged.api || return 0
    _ab_cp=
    if [ -f "$SYS/data/system/packages.xml" ] && [ ! -L "$SYS/data/system/packages.xml" ]; then
        _ab_cp=$(grep '<package [^>]*name="moe\.shizuku\.privileged\.api"' "$SYS/data/system/packages.xml" 2>/dev/null | sed -n 's/.*codePath="\([^"]*\)".*/\1/p' | head -n 1)
    fi
    if [ -z "$_ab_cp" ]; then
        _ab_cp=$(adb_sh 'dumpsys package moe.shizuku.privileged.api' 2>/dev/null | sed -n 's/^[[:space:]]*codePath=\([^[:space:]]*\).*/\1/p' | head -n 1 | tr -d '\r')
    fi
    case "$_ab_cp" in /data/app/moe.shizuku.privileged.api-*) ;; *) t "shizuku: invalid package codePath"; return 0 ;; esac
    case "$_ab_cp" in *[!A-Za-z0-9._/-]*|*..*) t "shizuku: unsafe codePath"; return 0 ;; esac
    case "${_ab_cp#/data/app/}" in */*) t "shizuku: unsafe codePath"; return 0 ;; esac
    [ -d "$SYS/data/app" ] && [ ! -L "$SYS/data/app" ] || { t "shizuku: /data/app invalid"; return 0; }
    _ab_sd=$SYS$_ab_cp
    [ -d "$_ab_sd" ] && [ ! -L "$_ab_sd" ] || { t "shizuku: app dir invalid"; return 0; }
    [ -d "$_ab_sd/lib" ] && [ ! -L "$_ab_sd/lib" ] || { t "shizuku: lib dir invalid"; return 0; }
    _ab_sl=
    for _ab_abi in arm armeabi-v7a armeabi; do
        if [ -d "$_ab_sd/lib/$_ab_abi" ] && [ ! -L "$_ab_sd/lib/$_ab_abi" ] && [ -f "$_ab_sd/lib/$_ab_abi/libshizuku.so" ] && [ ! -L "$_ab_sd/lib/$_ab_abi/libshizuku.so" ]; then
            _ab_sl=$_ab_cp/lib/$_ab_abi/libshizuku.so
            break
        fi
    done
    case "$_ab_sl" in /data/app/moe.shizuku.privileged.api-*/lib/*/libshizuku.so) ;; *) t "shizuku: starter not found"; return 0 ;; esac
    case "$_ab_sl" in *[!A-Za-z0-9._/-]*|*..*) return 0 ;; esac
    adb_sh 'pidof shizuku_server' >/dev/null 2>&1 && return 0
    if adb_sh "$_ab_sl" >/dev/null 2>&1; then t "shizuku: server started (root)"; else t "shizuku: start failed"; fi
}
# /data/media/0 是 0777，任何应用都能在里面建软链；宿主 root 做 mkdir/chmod/chown 时严禁跟随符号链接。
ab_safe_dir777() { # parent name...
    _ab_p=$1
    shift
    [ ! -L "$_ab_p" ] && [ -d "$_ab_p" ] || return 1
    for _ab_n in "$@"; do
        _ab_d=$_ab_p/$_ab_n
        [ -L "$_ab_d" ] && continue
        [ -d "$_ab_d" ] || mkdir "$_ab_d" 2>/dev/null || continue
        [ ! -L "$_ab_d" ] && [ -d "$_ab_d" ] && chmod 777 "$_ab_d" 2>/dev/null
    done
}
ab_safe_chown_tree() { # uid dir
    _ab_u=$1 _ab_d=$2
    [ ! -L "$_ab_d" ] && [ -d "$_ab_d" ] || return 0
    if find -P "$_ab_d" -maxdepth 0 >/dev/null 2>&1; then
        find -P "$_ab_d" ! -type l -exec chown "$_ab_u" {} + 2>/dev/null
    else
        find "$_ab_d" ! -type l -exec chown "$_ab_u" {} + 2>/dev/null
    fi
}
ab_safe_chmod_files() { # mode dir
    _ab_m=$1 _ab_d=$2
    [ ! -L "$_ab_d" ] && [ -d "$_ab_d" ] || return 0
    if find -P "$_ab_d" -maxdepth 0 >/dev/null 2>&1; then
        find -P "$_ab_d" -type f ! -type l -exec chmod "$_ab_m" {} + 2>/dev/null
    else
        find "$_ab_d" -type f ! -type l -exec chmod "$_ab_m" {} + 2>/dev/null
    fi
}

# 单应用模式启动时安全清理目标应用 2 天前的日志/临时缓存（绝不触碰 databases、shared_prefs 或已下载书籍）
single_app_cache_prune() {
    type single_app_active >/dev/null 2>&1 && single_app_active || return 0
    _scp_base="$SYS/data/data/$SINGLE_APP"
    [ -d "$_scp_base" ] && [ ! -L "$_scp_base" ] || return 0
    _scp_n=0
    for _scp_d in "$_scp_base/cache" "$_scp_base/files/xlog"; do
        [ -d "$_scp_d" ] && [ ! -L "$_scp_d" ] || continue
        _scp_c=$(find "$_scp_d" -type f -mtime +2 \( -name '*.log' -o -name '*.tmp' -o -name 'tlog*' -o -name 'xlog*' \) 2>/dev/null | wc -l | tr -d ' ')
        if [ "${_scp_c:-0}" -gt 0 ] 2>/dev/null; then
            find "$_scp_d" -type f -mtime +2 \( -name '*.log' -o -name '*.tmp' -o -name 'tlog*' -o -name 'xlog*' \) -exec rm -f {} + 2>/dev/null || true
            _scp_n=$((_scp_n + _scp_c))
        fi
    done
    [ "$_scp_n" -gt 0 ] && t "[single-app] pruned $_scp_n stale log/tmp files for $SINGLE_APP"
    return 0
}

# Cold boot only, before Android init. Never unlink a live SQLite journal.
weread_bugly_prune() {
    _scp_db=$SYS/data/data/$SINGLE_APP/databases
    if [ "$SINGLE_APP" = com.tencent.weread.eink ] && [ -d "$_scp_db" ] && [ ! -L "$_scp_db" ]; then
        set --
        for _scp_file in "$_scp_db"/bugly_db_*; do
            [ -f "$_scp_file" ] && [ ! -L "$_scp_file" ] && set -- "$@" "$_scp_file"
        done
        [ "$#" -gt 0 ] || return 0
        _scp_bkb=$(du -k "$@" 2>/dev/null | awk '{n+=$1} END{print n+0}')
        if [ "${_scp_bkb:-0}" -gt 512 ] 2>/dev/null; then
            rm -f "$@" 2>/dev/null || return 0
            t "[single-app] pruned bloated bugly_db_* (${_scp_bkb}kB) for $SINGLE_APP"
        fi
    fi
    return 0
}

# Pillar 1: Auto WeRead Cache Guard (prevents 4 GB KPW3 storage exhaustion & bookshelf lag).
# If WeRead cache/ > 60 MB on startup, prunes oldest files ONLY in whitelisted image/http/okhttp/fresco/glide
# cache subdirs until under 40 MB. NEVER touches databases/, shared_prefs/, files/books*, or login tokens!
weread_cache_guard() {
    _wcg_base="$SYS/data/data/${SINGLE_APP:-com.tencent.weread.eink}"
    _wcg_cache="$_wcg_base/cache"
    [ -d "$_wcg_cache" ] && [ ! -L "$_wcg_cache" ] || return 0
    _wcg_kb=$(du -sk "$_wcg_cache" 2>/dev/null | awk '{print $1}')
    case "$_wcg_kb" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_wcg_kb" -gt 61440 ] || return 0
    _wcg_before=$_wcg_kb
    _wcg_target=40960
    _wcg_list="$W/wcg.files.$$"
    : > "$_wcg_list" 2>/dev/null || _wcg_list="/tmp/wcg.files.$$"
    : > "$_wcg_list" 2>/dev/null || return 0
    # No BSD stat fallback on BusyBox. Skip optional eviction on unknown metadata.
    _wcg_probe=$(stat -c '%Y:%s' "$_wcg_cache" 2>/dev/null) || _wcg_probe=
    case "$_wcg_probe" in
        ''|*[!0-9:]*|:*|*:) rm -f "$_wcg_list"; return 0 ;;
    esac
    for _wcg_d in "$_wcg_cache"/image_cache "$_wcg_cache"/http_cache "$_wcg_cache"/okhttp* "$_wcg_cache"/fresco* "$_wcg_cache"/glide*; do
        [ -d "$_wcg_d" ] && [ ! -L "$_wcg_d" ] || continue
        find "$_wcg_d" -type f -exec stat -c '%Y %s %n' {} + 2>/dev/null >> "$_wcg_list" || {
            rm -f "$_wcg_list"; return 0
        }
    done
    if [ -s "$_wcg_list" ]; then
        _wcg_cur=$_wcg_before
        _wcg_rm_bytes=0
        sort -n "$_wcg_list" > "$_wcg_list.sorted" 2>/dev/null || {
            rm -f "$_wcg_list" "$_wcg_list.sorted"; return 0
        }
        while IFS= read -r _wcg_line; do
            [ "$_wcg_cur" -le "$_wcg_target" ] && break
            _wcg_rest=${_wcg_line#* }
            _wcg_sz=${_wcg_rest%% *}
            _wcg_path=${_wcg_rest#* }
            case "$_wcg_sz" in ''|*[!0-9]*) continue ;; esac
            case "$_wcg_path" in
                */../*) continue ;;
                "$_wcg_cache"/image_cache/*|"$_wcg_cache"/http_cache/*|"$_wcg_cache"/okhttp*/*|"$_wcg_cache"/fresco*/*|"$_wcg_cache"/glide*/*) ;;
                *) continue ;;
            esac
            [ -f "$_wcg_path" ] && [ ! -L "$_wcg_path" ] || continue
            if rm -f "$_wcg_path" 2>/dev/null; then
                _wcg_rm_bytes=$((_wcg_rm_bytes + _wcg_sz))
                _wcg_cur=$((_wcg_before - _wcg_rm_bytes / 1024))
            fi
        done < "$_wcg_list.sorted"
        rm -f "$_wcg_list.sorted" 2>/dev/null || true
    fi
    rm -f "$_wcg_list" 2>/dev/null || true
    _wcg_after=$(du -sk "$_wcg_cache" 2>/dev/null | awk '{print $1}')
    case "$_wcg_after" in ''|*[!0-9]*) _wcg_after=$_wcg_before ;; esac
    _wcg_reclaimed_kb=$((_wcg_before - _wcg_after))
    [ "$_wcg_reclaimed_kb" -gt 0 ] || return 0
    _wcg_reclaimed_mb=$(( (_wcg_reclaimed_kb + 512) / 1024 ))
    _wcg_before_mb=$(( _wcg_before / 1024 ))
    _wcg_after_mb=$(( _wcg_after / 1024 ))
    t "[turbo] weread-cache-guard: pruned ${_wcg_reclaimed_mb}MB (${_wcg_before_mb}MB -> ${_wcg_after_mb}MB)"
    return 0
}

# WeRead tmpfs telemetry/log/code_cache zero-eMMC-write: mount small capped tmpfs on
# files/xlog (8m) and existing files/tlog, files/bugly, app_bugly, files/beacon, files/mars, code_cache (2m each)
# so continuous telemetry/log writes stay in RAM and never stall slow Kindle eMMC.
# Never touches databases, shared_prefs, or downloaded books.
weread_owner() {
    _wx_pair=$(stat -c '%u:%g' "$1" 2>/dev/null) || _wx_pair=
    case "$_wx_pair" in
        ''|*[!0-9:]*|:*|*:|*:*:*) ;;
        *:*) printf '%s\n' "$_wx_pair"; return 0 ;;
    esac
    LC_ALL=C ls -ldn "$1" 2>/dev/null | awk '$3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {print $3 ":" $4; exit}'
}

weread_xlog_tmpfs() {
    [ "${SINGLE_APP:-}" = "com.tencent.weread.eink" ] || return 0
    _wx_host="$SYS/data/data/com.tencent.weread.eink"
    [ -d "$_wx_host" ] && [ ! -L "$_wx_host" ] || return 0
    _wx_ug=$(weread_owner "$_wx_host")
    _wx_u=${_wx_ug%%:*}
    _wx_g=${_wx_ug#*:}
    case "$_wx_u:$_wx_g" in
        [0-9]*:[0-9]*)
            case "$_wx_u$_wx_g" in *[!0-9]*) return 0 ;; esac ;;
        *) return 0 ;;
    esac
    [ -L "$_wx_host/files" ] && return 0
    if [ ! -d "$_wx_host/files" ]; then
        mkdir -p "$_wx_host/files" 2>/dev/null || return 0
        chown "$_wx_u:$_wx_g" "$_wx_host/files" 2>/dev/null || true
        chmod 0700 "$_wx_host/files" 2>/dev/null || true
    fi
    if [ ! -L "$_wx_host/files/xlog" ] && [ ! -d "$_wx_host/files/xlog" ]; then
        mkdir -p "$_wx_host/files/xlog" 2>/dev/null || true
        chown "$_wx_u:$_wx_g" "$_wx_host/files/xlog" 2>/dev/null || true
        chmod 0700 "$_wx_host/files/xlog" 2>/dev/null || true
    fi
    _wx_p=$(cat "$W/pid" 2>/dev/null)
    _wx_in_ns=0
    if [ -n "$_wx_p" ] && kill -0 "$_wx_p" 2>/dev/null && [ -e "/proc/$_wx_p/ns/mnt" ] &&
       [ "$(readlink /proc/1/ns/mnt 2>/dev/null)" != "$(readlink /proc/$_wx_p/ns/mnt 2>/dev/null)" ]; then
        _wx_in_ns=1
    fi
    _wx_done=""
    for _wx_spec in files/xlog:8m files/tlog:2m files/bugly:2m app_bugly:2m files/beacon:2m files/mars:2m code_cache:2m; do
        _wx_rel=${_wx_spec%%:*}; _wx_sz=${_wx_spec#*:}
        _wx_dir="$_wx_host/$_wx_rel"
        _wx_mp="/data/data/com.tencent.weread.eink/$_wx_rel"
        [ -d "$_wx_dir" ] && [ ! -L "$_wx_dir" ] || continue
        if [ "$_wx_in_ns" = 1 ]; then
            if [ -r "/proc/$_wx_p/mounts" ] && grep -q " $_wx_mp tmpfs " "/proc/$_wx_p/mounts" 2>/dev/null; then
                continue
            fi
            if command -v nsenter >/dev/null 2>&1 &&
               nsenter -t "$_wx_p" -m -r -w -- /system/bin/mount -t tmpfs -o "size=$_wx_sz,mode=0700,uid=$_wx_u,gid=$_wx_g" tmpfs "$_wx_mp" >/dev/null 2>&1; then
                _wx_done="${_wx_done:+$_wx_done }$_wx_rel($_wx_sz)"
                continue
            fi
            if adb_sh "mount -t tmpfs -o size=$_wx_sz,mode=0700,uid=$_wx_u,gid=$_wx_g tmpfs $_wx_mp" >/dev/null 2>&1; then
                _wx_done="${_wx_done:+$_wx_done }$_wx_rel($_wx_sz)"
                continue
            fi
        fi
        grep -q " $_wx_dir tmpfs " /proc/mounts 2>/dev/null && continue
        if mount -t tmpfs -o "size=$_wx_sz,mode=0700,uid=$_wx_u,gid=$_wx_g" tmpfs "$_wx_dir" >/dev/null 2>&1; then
            _wx_done="${_wx_done:+$_wx_done }$_wx_rel($_wx_sz)"
        fi
    done
    [ -n "$_wx_done" ] && t "[turbo] mounted WeRead tmpfs: $_wx_done (uid=$_wx_u,gid=$_wx_g)"
    return 0
}

# Pre-fault SINGLE_APP .odex & native .so into kernel page cache in background
# so page turns and UI transitions hit RAM instead of slow eMMC.
weread_prefault() {
    _wp_pkg=${SINGLE_APP:-com.tencent.weread.eink}
    [ -n "$_wp_pkg" ] && [ "$_wp_pkg" != none ] && [ "$_wp_pkg" != default ] || return 0
    (
        read -r _wp_pid _ < /proc/self/stat 2>/dev/null || _wp_pid=$$
        renice -n 19 -p "$_wp_pid" >/dev/null 2>&1 || true
        _wp_n=0
        for _wp_f in "$SYS"/data/app/"$_wp_pkg"-*/oat/arm*/base.odex "$SYS"/data/app/"$_wp_pkg"-*/lib/arm*/*.so; do
            [ -f "$_wp_f" ] || continue
            cat "$_wp_f" >/dev/null 2>&1 || true
            _wp_n=$((_wp_n + 1))
        done
        [ "$_wp_n" -gt 0 ] && t "[single-app] pre-faulted $_wp_n odex/so file(s) for $_wp_pkg into page cache"
    ) </dev/null >>"$LOG" 2>&1 &
    return 0
}

# BusyBox-safe sub-second sleep for adaptive cold-boot polling (usleep on Kindle, fractional sleep on GNU).
_ab_sleep_ms() { # $1 = milliseconds
    if [ "${1:-1000}" -ge 1000 ] 2>/dev/null; then
        sleep $(( $1 / 1000 ))
    elif command -v usleep >/dev/null 2>&1; then
        usleep $(( $1 * 1000 )) 2>/dev/null || sleep 1
    else
        case "$1" in
            50)  sleep 0.05 2>/dev/null || sleep 1 ;;
            100) sleep 0.1  2>/dev/null || sleep 1 ;;
            200) sleep 0.2  2>/dev/null || sleep 1 ;;
            500) sleep 0.5  2>/dev/null || sleep 1 ;;
            *)   sleep 1 ;;
        esac
    fi
}

# Only reuse successful applications for the same APK, policy and overlay.
single_app_slim() {
    _sl_conf=${APPSLIM_CONF:-$VD/boot/appslim.conf}
    type appslim_apply >/dev/null 2>&1 && grep -q "^$SINGLE_APP " "$_sl_conf" 2>/dev/null || return 0
    _sl_file="$SYS/data/.vd-appslim-$SINGLE_APP"
    set -- "$SYS/data/app/$SINGLE_APP"-*/base.apk
    _sl_key=
    if [ "$#" = 1 ] && [ -f "$1" ]; then
        # Avoid hashing the large APK. BusyBox builds may omit stat or
        # print literal placeholders for unsupported conversion letters.
        _sl_meta=$(stat -c '%i:%s:%Y' "$1" 2>/dev/null) || _sl_meta=
        case "$_sl_meta" in
            ''|*[!0-9:]*|:*|*::*|*:) _sl_meta= ;;
            *:*:*) ;;
            *) _sl_meta= ;;
        esac
        if [ -z "$_sl_meta" ]; then
            _sl_meta=$(LC_ALL=C ls -ildn "$1" 2>/dev/null) || _sl_meta=
            # ls can round timestamps to minutes. Include Android's local
            # version code when available, without a live dumpsys call.
            if [ -n "$_sl_meta" ] && type appslim_vc >/dev/null 2>&1; then
                _sl_meta="$_sl_meta:$(appslim_vc "$SINGLE_APP")"
            fi
        fi
        _sl_policy=$(cksum < "$_sl_conf" 2>/dev/null) || _sl_policy=$(cat "$_sl_conf") || return 0
        _sl_user=
        if type appslim_user >/dev/null 2>&1; then _sl_user=$(appslim_user "$SINGLE_APP"); fi
        [ -z "$_sl_meta" ] || _sl_key="${ABV:-}:${APP_SLIM:-auto}:$_sl_user:$1:$_sl_meta:$_sl_policy"
    fi
    [ -n "$_sl_key" ] && [ "$(cat "$_sl_file" 2>/dev/null)" = "$_sl_key" ] && return 0
    rm -f "$_sl_file"
    # Upstream also returns success on lock contention or missing PM.
    as_vc=
    appslim_apply "$SINGLE_APP" prelaunch || return 0
    if type appslim_vc_live >/dev/null 2>&1 && [ -z "$as_vc" ]; then return 0; fi
    [ -n "$_sl_key" ] || return 0
    printf '%s\n' "$_sl_key" > "$_sl_file.tmp" && mv -f "$_sl_file.tmp" "$_sl_file"
}

single_app_profile() {
    type appprof_fg >/dev/null 2>&1 || return 1
    type epd_profile_allow >/dev/null 2>&1 && epd_profile_allow
    _sa_serial=${_settings_serial:-0}
    appprof_fg "$SINGLE_APP" || return 1
    # appprof_send normally reloads settings. Older helpers may skip it.
    if [ -f "$SYS/settings.app" ] && [ "$_sa_serial" = "${_settings_serial:-0}" ]; then settings_load; fi
    t "[single-app] applied display profile for $SINGLE_APP"
}

single_app_boot() {
    case "${SINGLE_APP:-}" in
        ''|none|default)
            rm -f "$W/single_app.started" "$W/single_app.restarts" 2>/dev/null || true
            return 1 ;;
        [A-Za-z]*)
            case "$SINGLE_APP" in *[!A-Za-z0-9_.]*) return 1 ;; esac ;;
        *) return 1 ;;
    esac
    if ! pkg_installed "$SINGLE_APP"; then
        t "[single-app] package $SINGLE_APP not installed, launching MiniStub install prompt"
        adb_sh 'am start -n com.veradroid.mini/.KioskActivity' >/dev/null 2>&1 || true
        return 0
    fi
    if [ "$SINGLE_APP" = com.tencent.weread.eink ]; then
        type reading_wifi_tick >/dev/null 2>&1 && reading_wifi_tick dispatch || true
    fi
    [ "${_wx_ready:-0}" = 1 ] || weread_xlog_tmpfs
    # Batch pre-launch guards (SegmentService, optional audio stop) + pidof/monkey dispatch into 1 adb_sh round-trip.
    _sa_cmd=""
    if [ "$SINGLE_APP" = "com.tencent.weread.eink" ]; then
        _sa_pr="$SYS/data/system/users/0/package-restrictions.xml"
        # Fast host-side XML check avoids full dumpsys package Binder IPC on normal boots when SegmentService is not disabled.
        if [ ! -f "$_sa_pr" ] || grep -q 'SegmentService' "$_sa_pr" 2>/dev/null; then
            _sa_cmd="( dumpsys package com.tencent.weread.eink 2>/dev/null | awk '/disabledComponents:/{f=1;next} f && /:/{f=0} f && /SegmentService/{ok=1;exit} END{exit !ok}' && pm enable com.tencent.weread.eink/com.tencent.weread.reader.segment.aidl.SegmentService >/dev/null 2>&1 ) || true; "
        fi
    fi
    if [ "${SINGLE_APP_AUDIO:-1}" != 1 ]; then
        _sa_cmd="${_sa_cmd}stop audioserver; stop mediaserver; stop drmserver; "
    fi
    _sa_cmd="${_sa_cmd}if pidof $SINGLE_APP >/dev/null 2>&1; then echo __SA_ALREADY__; else monkey -p $SINGLE_APP -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true; for _u in 0 50000 100000 200000 500000; do [ \$_u = 0 ] || usleep \$_u 2>/dev/null || sleep 1; if pidof $SINGLE_APP >/dev/null 2>&1; then echo __SA_UP__; break; fi; done; fi"
    _sa_out=$(adb_sh "$_sa_cmd" 2>/dev/null || true)
    [ -z "${P0:-}" ] || ab_live || return 1
    _sa_up=0
    case "$_sa_out" in
        *__SA_ALREADY__*)
            _sa_up=1
            t "[single-app] $SINGLE_APP already running (direct Java launch)" ;;
        *__SA_UP__*)
            _sa_up=1 ;;
        *)
            for _sa_ms in 50 100 200 500 1000 1000 1000 1000 1000 1000 1000; do
                _ab_sleep_ms "$_sa_ms"
                [ -z "${P0:-}" ] || ab_live || return 1
                if adb_sh "pidof $SINGLE_APP" >/dev/null 2>&1; then
                    _sa_up=1
                    break
                fi
            done ;;
    esac
    # Apply nice and OOM protection before the slower post-launch adb round trip.
    type single_app_protect >/dev/null 2>&1 && single_app_protect 2>/dev/null || :
    # Direct-Boot Layer 3 safety net: defer boot-fail-count reset to a 60s stability check
    if [ "$_sa_up" = 1 ] && [ -f "$VD/state/boot-fail-count" ]; then
        t "[direct-boot] $SINGLE_APP running, scheduling 60s stability check before resetting boot-fail-count"
        ( sleep 60; ab_pid_matches "$W/pid" "$P" && adb_sh "pidof $SINGLE_APP" >/dev/null 2>&1 && { printf '0\n' > "$VD/state/boot-fail-count" 2>/dev/null || true; sync 2>/dev/null || true; t "[direct-boot] 60s stability confirmed, boot-fail-count reset to 0"; } ) </dev/null >/dev/null 2>&1 &
    fi
    if [ "$_sa_up" = 1 ]; then
        read -r _sa_time _ < /proc/uptime
        echo "${_sa_time%%.*}" > "$W/single_app.started" 2>/dev/null || true
    else
        : > "$W/single_app.started" 2>/dev/null || true
    fi
    if [ "$_sa_up" = 1 ]; then
        read -r _sa_fg 2>/dev/null < "$W/appprof.pkg" || _sa_fg=
        if [ "${_sa_prepared:-}" != "$SINGLE_APP" ] || [ "$_sa_fg" != "$SINGLE_APP" ] || [ ! -s "$SYS/settings.app" ]; then
            single_app_profile || true
        fi
    fi
    t "[single-app] dispatch $SINGLE_APP (up=$_sa_up)"
    return 0
}

weread_aot_font() {
    for _wa_f in "${ROOTFS:-$SYS/rootfs}/system/fonts/DroidSansFallback.ttf" \
        /mnt/base-us/fonts/AlibabaPuHuiTi-3-55-Regular.ttf /mnt/base-us/fonts/LXGWWenKai-Regular.ttf \
        /usr/java/lib/fonts/STSongMedium.ttf /usr/java/lib/fonts/*.[to]tf; do
        [ -f "$_wa_f" ] && [ -r "$_wa_f" ] || continue
        case "${_wa_f##*/}" in
            *Fallback*|*AlibabaPuHuiTi*|*WenKai*|*CJK*|*Hei*|*Song*|*Kai*)
                printf '%s\n' "$_wa_f"; return 0 ;;
        esac
    done
    return 0
}

weread_aot_notice() {
    _wa_ascii="Optimizing WeRead... Do NOT touch or unplug Kindle!"
    if [ -x "$VD/bin/fbink" ]; then
        if [ -n "${_wa_font:-}" ] &&
           "$VD/bin/fbink" -q "$@" -m -M -B WHITE -C BLACK -t "regular=$_wa_font,px=36,padding=BOTH" \
               "正在优化中 - 请勿操作 kindle，请勿拔掉充电器，正在优化中！" >/dev/null 2>&1; then
            "$VD/bin/fbink" -q -m -B WHITE -C BLACK -t "regular=$_wa_font,px=22" "正在优化中" >/dev/null 2>&1 || true
            return 0
        fi
        "$VD/bin/fbink" -q "$@" -m -M -B WHITE -C BLACK "$_wa_ascii" >/dev/null 2>&1 && return 0
    fi
    type epd_send >/dev/null 2>&1 && epd_send BADGE 10000 t boot "WeRead|$_wa_ascii" 2>/dev/null || true
}

# Checks /sys/class/power_supply/*/status = Charging|Full (fallback lipc isCharging=1).
is_charging_now() {
    for _ic_s in /sys/class/power_supply/*/status; do
        [ -r "$_ic_s" ] || continue
        read -r _ic_state < "$_ic_s" || continue
        case "$_ic_state" in
            Charging|Full) return 0 ;;
            Discharging|"Not charging") return 1 ;;
        esac
    done
    [ "$(lipc-get-prop com.lab126.powerd isCharging 2>/dev/null | tr -cd '0-9')" = 1 ] && return 0
    return 1
}

# Runs at most once per session AND at most once per 24h ($SYS/data/.weread-profile-aot.ts),
# Wait for a running reader and a charging window, never run dexopt inline.
weread_full_speed() {
    printf '%s\n' "$1" | grep -Eq '(compilation_filter|status)=speed([^a-zA-Z0-9_-]|$)'
}

weread_aot_heartbeat() {
    while ab_pid_matches "$W/aot.pid" "$_wa_pid"; do
        sleep 8
        ab_pid_matches "$W/aot.pid" "$_wa_pid" && ! ab_stopping || return 0
        if ! is_charging_now; then
            epd_send FULL 2>/dev/null || :
            return 0
        fi
        weread_aot_notice
    done
}

weread_profile_aot_tick() {
    case "${WEREAD_AUTO_AOT:-auto}" in
        auto) [ "${MODEL_SUB:-}" = pw4 ] && [ "${SINGLE_APP:-}" = com.tencent.weread.eink ] || return 0 ;;
        1) ;;
        *) return 0 ;;
    esac
    [ -s "$W/single_app.started" ] || return 0
    [ ! -f "$W/idlefz" ] && [ ! -f "$W/restarting" ] || return 0
    [ -f "$W/weread.profile.aot.done" ] && return 0
    [ -f "$W/booted" ] || return 0
    [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ] || [ -f "$W/installing" ] && return 0
    alive "$W/aot.pid" && return 0
    ab_stopping && return 0
    _wa_pkg=${SINGLE_APP:-com.tencent.weread.eink}
    case "$_wa_pkg" in ""|none|default|*[!A-Za-z0-9_.]*) return 0 ;; esac
    pkg_installed "$_wa_pkg" || return 0
    _wa_stamp="$SYS/data/.weread-profile-aot.ts"
    _wa_epoch=$(date +%s 2>/dev/null || echo 0)
    if [ -f "$_wa_stamp" ]; then
        _wa_prev=$(cat "$_wa_stamp" 2>/dev/null | tr -cd '0-9')
        if [ -n "$_wa_prev" ] && [ "$_wa_epoch" -gt "$_wa_prev" ] 2>/dev/null && [ $((_wa_epoch - _wa_prev)) -lt 86400 ]; then
            : > "$W/weread.profile.aot.done" 2>/dev/null || true
            return 0
        fi
    fi
    _wa_ready=0
    if [ -f "$W/saver_nofreeze" ] || [ "$(cat "$W/sleep.cur" 2>/dev/null)" = saver ]; then
        _wa_ready=1
    else
        _wa_b=$(cat "$W/single_app.started" 2>/dev/null | tr -cd '0-9')
        _wa_up=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)
        if [ -n "$_wa_b" ] && [ $((_wa_up - _wa_b)) -ge 180 ] 2>/dev/null; then
            _wa_ready=1
        fi
    fi
    [ "$_wa_ready" = 1 ] || return 0
    (
        is_charging_now || exit 0
        read -r _wa_pid _ < /proc/self/stat 2>/dev/null || _wa_pid=$$
        echo "$_wa_pid" > "$W/aot.pid" 2>/dev/null || exit 1
        _wa_drawn=0
        _wa_hb_pid=
        _wa_cleanup() {
            if [ -n "$_wa_hb_pid" ]; then
                kill "$_wa_hb_pid" 2>/dev/null || :
                wait "$_wa_hb_pid" 2>/dev/null || :
            fi
            ab_pid_matches "$W/aot.pid" "$_wa_pid" || return 0
            rm -f "$W/aot.pid"
            ab_stopping && return 0
            if [ "${_wa_drawn:-0}" = 1 ] && type epd_send >/dev/null 2>&1; then
                epd_send FULL 2>/dev/null || true
            fi
        }
        trap '_wa_cleanup' 0
        trap 'exit 1' HUP INT TERM
        renice -n 19 -p "$_wa_pid" >/dev/null 2>&1 || renice 19 "$_wa_pid" >/dev/null 2>&1 || true
        ab_stopping && exit 0
        _cp=$(cat "$W/pid" 2>/dev/null)
        [ -n "$_cp" ] && kill -0 "$_cp" 2>/dev/null || exit 0
        [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ] || [ -f "$W/installing" ] && exit 0
        is_charging_now || exit 0
        # Do not replace an existing full speed compilation with speed-profile.
        _wa_filter=$(adb_sh_t 15 "dumpsys package $_wa_pkg | grep -E 'compilation_filter=|status=' || true" 2>/dev/null) || exit 0
        if weread_full_speed "$_wa_filter"; then
            : > "$W/weread.profile.aot.done" 2>/dev/null || :
            t "[turbo] retaining full speed AOT for $_wa_pkg"
            exit 0
        fi
        is_charging_now && ! ab_stopping || exit 0
        : > "$W/weread.profile.aot.done" 2>/dev/null || :
        _wa_font=$(weread_aot_font)
        _wa_drawn=1
        weread_aot_notice -c
        weread_aot_heartbeat </dev/null >/dev/null 2>&1 &
        _wa_hb_pid=$!
        _wa_t0=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)
        t "[turbo] starting charging-only speed-profile AOT for $_wa_pkg"
        _wa_out=$(adb_sh_t 600 "nice -n 19 cmd package compile -m speed-profile -f $_wa_pkg" 2>&1)
        _wa_rc=$?
        _wa_t1=$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)
        if [ "$_wa_rc" -eq 0 ]; then
            _wa_chk=$(adb_sh_t 15 "dumpsys package $_wa_pkg | grep -E 'compilation_filter=|status=' || true" 2>/dev/null || true)
            case "$_wa_chk" in
                *compilation_filter=speed-profile*|*status=speed-profile*)
                    date +%s > "$_wa_stamp" 2>/dev/null || true
                    t "[turbo] $_wa_pkg speed-profile AOT completed in $((_wa_t1 - _wa_t0))s"
                    type epd_send >/dev/null 2>&1 && epd_send BADGE 3000 t ok "DONE|优化完成，可以正常使用" 2>/dev/null || true
                    ;;
                *) t "[turbo] $_wa_pkg speed-profile AOT unverified" ;;
            esac
        else
            _wa_msg=$(printf '%s' "$_wa_out" | tr '\r\n' ' ' | cut -c1-200)
            t "[turbo] $_wa_pkg speed-profile AOT skipped/failed (rc=$_wa_rc, $((_wa_t1 - _wa_t0))s): ${_wa_msg:-no output}"
        fi
    ) </dev/null >>"$LOG" 2>&1 &
    return 0
}

weread_speed_aot() {
    weread_profile_aot_tick || true
    return 0
}

# Install /data/local/tmp/vdinst.apk via pm. On Android 7.1 release builds,
# `pm install -d` rejects non-debuggable downgrades (and signature mismatches
# fail with UPDATE_INCOMPATIBLE): automatically uninstall the existing package
# (parsed from pm output, falling back to SINGLE_APP) and retry `pm install -r -g`.
apk_pm_install() {
    _api_r=$(adb_sh 'pm install -r -d -g /data/local/tmp/vdinst.apk' 2>&1)
    case "$_api_r" in
        *Success*)
            printf '%s\n' "$_api_r"
            return 0 ;;
        *INSTALL_FAILED_VERSION_DOWNGRADE*|*INSTALL_FAILED_UPDATE_INCOMPATIBLE*)
            _api_pkg=$(printf '%s' "$_api_r" | sed -n 's/.*Package \([A-Za-z][A-Za-z0-9_.]*\) .*/\1/p' | head -n 1)
            if [ -z "$_api_pkg" ]; then
                case "${SINGLE_APP:-}" in
                    ''|none|default) ;;
                    [A-Za-z]*)
                        case "$SINGLE_APP" in *[!A-Za-z0-9_.]*) ;; *) _api_pkg=$SINGLE_APP ;; esac ;;
                esac
            fi
            case "$_api_pkg" in
                ''|com.veradroid.mini|com.veradroid.ime|*[!A-Za-z0-9_.]*) _api_pkg= ;;
            esac
            if [ -n "$_api_pkg" ] && pkg_installed "$_api_pkg"; then
                t "after_boot: downgrade/replace detected, uninstalling existing $_api_pkg"
                adb_sh "pm uninstall $_api_pkg" >/dev/null 2>&1 || true
                _api_r=$(adb_sh 'pm install -r -g /data/local/tmp/vdinst.apk' 2>&1)
            fi ;;
    esac
    printf '%s\n' "$_api_r"
    return 0
}
apk_aot_reset() {
    rm -f "$SYS/data/.vd-weread-aot"* "$SYS/data/.weread-profile-aot.ts" "$W/aot.done" "$W/weread.profile.aot.done" 2>/dev/null || true
    if [ -n "${SINGLE_APP:-}" ] && [ -f "$SYS/data/.vd-compile.log" ]; then
        grep -v "^$SINGLE_APP " "$SYS/data/.vd-compile.log" > "$SYS/data/.vd-compile.log.tmp" 2>/dev/null \
            && mv -f "$SYS/data/.vd-compile.log.tmp" "$SYS/data/.vd-compile.log" 2>/dev/null \
            || rm -f "$SYS/data/.vd-compile.log.tmp" 2>/dev/null
    fi
}
# Detect pending preinstall / drop-in APKs and mirror state to /dev/kfb/ctl/installing.apk
mini_preinstall_apk_pending() {
    for _mp_d in "$SYS/preinstall" /mnt/us/veradroid-mini-apks /mnt/us/documents/veradroid-mini-apks; do
        [ -d "$_mp_d" ] && [ ! -L "$_mp_d" ] || continue
        for _mp_f in "$_mp_d"/*.apk; do
            [ -f "$_mp_f" ] && return 0
        done
    done
    return 1
}
mini_installing_flag_set() {
    [ -d "$X/ctl" ] || return 0
    printf '1\n' > "$X/ctl/installing.apk.tmp" 2>/dev/null \
        && chmod 644 "$X/ctl/installing.apk.tmp" 2>/dev/null \
        && mv -f "$X/ctl/installing.apk.tmp" "$X/ctl/installing.apk" 2>/dev/null \
        || rm -f "$X/ctl/installing.apk.tmp" 2>/dev/null
}
mini_installing_flag_clear() {
    rm -f "$X/ctl/installing.apk" "$X/ctl/installing.apk.tmp" 2>/dev/null || true
}

# stop.sh 正在跑（它把自己的 pid 写在 /tmp/veradroid-stop.pid）：after_boot 不再往后台分新的子 shell
ab_stopping() { ab_sp=$(cat /tmp/veradroid-mini-stop.pid 2>/dev/null); [ -n "$ab_sp" ] && kill -0 "$ab_sp" 2>/dev/null; }
# This tree uses W/pid. Honor an additional container owner when supplied.
ab_pid_matches() {
    case "$2" in ''|0|*[!0-9]*) return 1 ;; esac
    _ab_pid=
    read -r _ab_pid 2>/dev/null < "$1" || [ -n "$_ab_pid" ] || return 1
    [ "$_ab_pid" = "$2" ] && kill -0 "$2" 2>/dev/null
}

ab_live() {
    ab_pid_matches "$W/pid" "$P0" || return 1
    if [ -n "${_ab_owner:-}" ]; then ab_pid_matches "$W/container.pid" "$_ab_owner" || return 1; fi
    [ ! -f /tmp/veradroid-mini-stop.pid ] || ! ab_stopping
}

ab_boot_completed() {
    # Run the native binary in the validated container without ART or a guest shell.
    if _ab_pref=$(vd_in) && [ -n "$_ab_pref" ] &&
       _ab_bc=$($_ab_pref /system/bin/getprop sys.boot_completed 2>/dev/null); then
        case "$_ab_bc" in 1) return 0 ;; ''|0) return 1 ;; esac
    fi
    [ "$(adb_sh 'getprop sys.boot_completed' 2>/dev/null | tr -d '\r\n')" = 1 ]
}

ab_delay() {
    _ab_left=$1
    while [ "$_ab_left" -gt 0 ] || [ -f "$W/frozen" ] || [ -f "$W/saver_frozen" ]; do
        ab_live || return 1
        sleep 1
        _ab_left=$((_ab_left - 1))
    done
    ab_live
}

after_boot() {
    P0=$(cat "$W/pid" 2>/dev/null) || return 0
    _ab_owner=
    if [ -f "$W/container.pid" ]; then
        _ab_owner=$(cat "$W/container.pid" 2>/dev/null)
        [ -n "$_ab_owner" ] || return 0
    fi
    [ "${_ab_start_pid:-$P0}" = "$P0" ] && ab_live || return 0
    type fastio_publish >/dev/null 2>&1 && fastio_publish
    # Re-assert binder before waiting — covers init races that hide the node.
    binder_repair 2>/dev/null || true
    i=0
    MEDIA_STOPPED=
    _ab_nosec=0; grep -q '^Seccomp:' /proc/self/status 2>/dev/null || _ab_nosec=1
    read -r t0 _ < /proc/uptime
    t0=${t0%%.*}
    # Prepare the existing WeRead profile while Android boots behind the
    # splash. Keep user overrides, density changes and installs on the live path.
    _sa_prepared=
    type appprof_fg >/dev/null 2>&1 || [ ! -f "$VD/boot/lib/appprof.sh" ] || . "$VD/boot/lib/appprof.sh"
    if [ "${MODEL_SUB:-}" = pw4 ] && [ "${SINGLE_APP:-}" = com.tencent.weread.eink ] &&
       [ "${APP:-}" = "$SINGLE_APP" ] && [ -f "$W/splash.on" ] &&
       [ -s "$X/appprof" ] && pkg_installed "$SINGLE_APP" && ! mini_preinstall_apk_pending &&
       ! ls "$VD/apps/"*.apk >/dev/null 2>&1 &&
       awk -v p="$SINGLE_APP" '$1==p && $2=="b" && $3 !~ /DENSITY=/ {ok=1} END{exit !ok}' "$X/appprof" &&
       ab_live && single_app_profile; then
        _sa_prepared=$SINGLE_APP
    fi
    # First boot after an upgrade re-dexopts every app: wait up to 30 min with adaptive cadence
    # (1s for first 60s to cut post-boot_completed overshoot, 2s until 5 min, then 10s).
    while :; do
        ab_live || return 0
        P=$P0
        # Keep the combined media-stop probe on no-seccomp 4.1 kernels.
        if [ -z "$MEDIA_STOPPED" ] && [ "$_ab_nosec" = 1 ]; then
            _ab_poll=$(adb_sh 'bc=$(getprop sys.boot_completed); [ "$bc" = 1 ] && echo __BOOT__; if [ -n "$(getprop init.svc.mediacodec)" ]; then setprop ctl.stop mediacodec; setprop ctl.stop mediaextractor; echo __MC_STOP__; fi' 2>/dev/null || true)
            case "$_ab_poll" in
                *__MC_STOP__*) MEDIA_STOPPED=1; t "no seccomp: stopped mediacodec / mediaextractor" ;;
            esac
            case "$_ab_poll" in
                *__BOOT__*) break ;;
            esac
        else
            ab_boot_completed && break
        fi
        read -r el _ < /proc/uptime
        el=$(( ${el%%.*} - t0 ))
        [ $el -ge 1800 ] && { type cpu_gov_restore >/dev/null 2>&1 && cpu_gov_restore force 2>/dev/null || true; t "after_boot: boot not completed after ${el}s"; return 0; }
        if [ $el -ge 300 ]; then w=10; n=6
        elif [ $el -ge 60 ]; then w=2; n=15
        else w=1; n=30; fi
        # Progress every ~30 s (every ~60 s after 5 min) so long first boots are diagnosable in veradroid.log
        i=$((i + 1))
        [ $((i % n)) -eq 0 ] && t "after_boot: still waiting for boot_completed (${el}s)"
        sleep $w
    done
    ab_live || return 0
    t "after_boot: boot completed"
    # Establish this session's PID before enabling restart detection.
    _ab_ss=$(pidof system_server 2>/dev/null) || _ab_ss=
    echo "${_ab_ss%% *}" > "$W/ss.pid"
    read -r _ab_now _ < /proc/uptime
    echo "${_ab_now%%.*}" > "$W/booted"
    type safety_ok >/dev/null 2>&1 && safety_ok
    rm -f "$SYS/sysfont.try"
    _ab_early=0
    # Pending installs may replace the target. Finish them before starting it.
    if single_app_active && ! mini_preinstall_apk_pending; then
        _ab_early=1
        for _ab_apk in "$VD/apps"/*.apk; do
            if [ -f "$_ab_apk" ]; then _ab_early=0; break; fi
        done
    fi
    if [ "$_ab_early" = 1 ]; then
        mini_installing_flag_clear
        ab_dispatch
        # Stay in the original background process tracked by stop.sh (afterboot.pid).
        ab_delay 8 || return 0
    else
        epd_send FULL
    fi
    ab_housekeeping
}

ab_dispatch() {
    [ -z "${P0:-}" ] || ab_live || return 0
    reading_tcp_on
    # Hostnet already has the auto resolvers. Overlap netd refresh with
    # launch, joining this child before maintenance. Custom DNS goes first.
    _ab_dns=
    if [ "${DNS_MODE:-auto}" = auto ] && [ -s "$X/hostnet" ]; then
        dns_apply &
        _ab_dns=$!
    else
        dns_apply
    fi
    if [ -z "${P0:-}" ] || ab_live; then single_app_boot || true; fi
    if [ -n "${P0:-}" ] && ! ab_live; then
        [ -z "$_ab_dns" ] || wait "$_ab_dns" 2>/dev/null || :
        return 0
    fi
    type cpu_gov_restore >/dev/null 2>&1 && cpu_gov_restore force 2>/dev/null || true
    # epd_send passes its arguments as a single string to a bounded writer.
    if type epd_send >/dev/null 2>&1; then
        _ab_epd="ADAPTIVE ${KFB_ADAPTIVE:-0}
HOLD ${KFB_HOLD:-0}"
        if type epd_scroll_lines >/dev/null 2>&1; then
            _ab_epd="$_ab_epd
$(epd_scroll_lines)"
        fi
        if type epd_profile_lines >/dev/null 2>&1; then
            _ab_epd="$_ab_epd
$(epd_profile_lines)"
        fi
        epd_send "$_ab_epd
NOBLACK" 2>/dev/null || true
    fi
    [ -z "$_ab_dns" ] || wait "$_ab_dns" 2>/dev/null || true
    [ -z "${P0:-}" ] || ab_live || return 0
    type cpu_gov_tune_on >/dev/null 2>&1 && cpu_gov_tune_on 2>/dev/null || true
}

ab_persistent_settings() {
    _ab_stamp="$SYS/data/.vd-slim-sources"
    _ab_key="$ABV:${SLIM:-1}"
    if [ -n "$ABV" ] && [ -f "$_ab_stamp" ] &&
       [ "$(cat "$_ab_stamp" 2>/dev/null)" = "$_ab_key" ]; then return 0; fi
    rm -f "$_ab_stamp" 2>/dev/null || true
    _ab_ok=1
    slim_after_boot || _ab_ok=0
    unknown_sources_allow || _ab_ok=0
    if [ "$_ab_ok" = 1 ] && [ -n "$ABV" ]; then
        printf '%s\n' "$_ab_key" > "$_ab_stamp"
    fi
}

# Add to the once-per-build Android batch. Leave existing immersive policies alone.
ab_weread_immersive() {
    case "${SINGLE_APP:-}" in
        com.tencent.weread.eink|com.tencent.weread)
            _ab_once_cmd="${_ab_once_cmd:+$_ab_once_cmd; }"'policy=$(settings get global policy_control) || exit 1
            case "$policy" in
                ""|null) settings put global policy_control immersive.full=com.tencent.weread.eink,com.tencent.weread || exit 1 ;;
            esac' ;;
    esac
}

ab_housekeeping() {
    ab_live || return 0
    if [ -n "$_ab_ss" ]; then
        if [ "$_ab_early" = 1 ]; then
            lmk_tune
        else
            ( lmk_tune ) </dev/null >>"$LOG" 2>&1 &
        fi
    fi
    ab_live || return 0
    type lock_reset_check >/dev/null 2>&1 && lock_reset_check   # USB 上的锁屏密码重置文件（lock.sh）
    boot_data_check
    ab_live || return 0
    type media_rw >/dev/null 2>&1 && media_rw       # 书 / 媒体目录（VeraDroid-Media）的可写层（media.sh；bind 风格，和 pw6 / k49 一样）
    ab_live || return 0
    type media_verify >/dev/null 2>&1 && media_verify   # VeraDroid-Media 各目录的文件个数没少（media.sh）
    ab_live || return 0
    type safety_backup_auto >/dev/null 2>&1 && safety_backup_auto
    # 审计 r108 #12：这个版本开过机了。reclaim.sh 只在这之后一天才清更新留下的回退副本（rootfs.bak / host.bak）；
    # 只在 boot-ok 不比 version 新时重写，所以它的时间就是“更新以后第一次成功开机”
    if [ ! -f $VD/state/boot-ok ] || [ ! $VD/state/boot-ok -nt $SYS/version ]; then mkdir -p $VD/state 2>/dev/null; : > $VD/state/boot-ok 2>/dev/null; fi
    ab_live || return 0
    # 下面这些都是写进 Android 数据库后就一直有效的设置（settings / pm disable）。每个版本只做一次；
    # 合并为单次 adb_sh 减少容器进入开销。
    ABV=$(cat $SYS/version 2>/dev/null); ABM=$SYS/data/.vd-afterboot
    AB_ONCE=
    [ -n "$ABV" ] && [ "$(cat $ABM 2>/dev/null)" = "$ABV" ] || AB_ONCE=1
    _ab_once_cmd=
    _ab_trim_cmd=
    _ab_anim=
    _ab_retry=0
    if [ -n "$AB_ONCE" ]; then
        _ab_once_cmd='settings put global hide_error_dialogs 1; settings put global show_first_crash_dialog 0; settings put global show_restart_in_crash_dialog 0; settings put global device_provisioned 1; settings put secure user_setup_complete 1; settings put secure backup_enabled 0; settings put global wifi_scan_always_enabled 0'
        ab_weread_immersive
        _ab_trim_cmd='pm disable-user --user 0 android.ext.services'
        if lowmem; then
            set -- $(heap_values); hg=$1; hs=$2   # 和 heap_fix 一致（memory.sh）
            _ab_trim_cmd="$_ab_trim_cmd; for p in com.android.printspooler com.android.managedprovisioning com.android.companiondevicesupport com.android.bookmarkprovider com.android.providers.calendar com.android.calendar com.android.sharedstoragebackup com.android.camera2 com.android.gallery3d; do pm disable-user --user 0 \$p >/dev/null 2>&1; done; true"
            _ab_once_cmd="$_ab_once_cmd; setprop dalvik.vm.heapgrowthlimit $hg; setprop dalvik.vm.heapsize $hs"
        fi
    fi
    # 低内存机型（< 700MB）首次开机归零系统动画，避免 60Hz 过渡动画白烧 CPU；仅首次执行且不覆盖用户手动覆写
    if lowmem_ram && [ ! -f "$SYS/data/.vd-anim-zero" ]; then
        _ab_anim=1
        _ab_once_cmd="${_ab_once_cmd:+$_ab_once_cmd; }"'for k in window_animation_scale transition_animation_scale animator_duration_scale; do
            v=$(settings get global "$k") || exit 1
            case "$v" in ""|null|1|1.0) settings put global "$k" 0 || exit 1 ;; esac
        done'
    fi
    if [ -n "$_ab_once_cmd" ]; then
        if adb_sh "$_ab_once_cmd" >/dev/null 2>&1; then
            [ -z "$_ab_anim" ] || : > "$SYS/data/.vd-anim-zero"
        else
            _ab_retry=1
        fi
    fi
    ab_live || return 0
    ab_persistent_settings
    ab_live || return 0
    proc_limit_apply  # 机型文件的 PROC_LIMIT（memory.sh）：同样不持久
    ab_live || return 0
    trust_unlock      # 剪贴板可读（见 trust_unlock）
    for _md in "$SYS/data/media" "$SYS/data/media/0"; do
        [ ! -L "$_md" ] && [ -d "$_md" ] && chmod 777 "$_md" 2>/dev/null   # init / vold 会把它们改回 770，传书和读书应用都要能进去
    done
    # 商店 / 传书 / 在线更新的下载暂存目录：宿主固定从这里 pm install。
    # 以前它可能不存在或者属主不对，商店点“安装”会报“无法创建下载目录”。
    # /data/media/0 is 0771 root:sdcard_rw on a clean image; VeraHome's uid is
    # not in that group, so it cannot even traverse into .upload. Fix the parent
    # too, or every transfer fails with "Permission denied".
    # 离线更新文件夹（lib/localupdate.sh）：装好就有这个文件夹和一份说明，用户才知道离线包往哪里放
    if [ ! -f $VD/update/README.txt ]; then
        mkdir -p $VD/update 2>/dev/null && cat > $VD/update/README.txt 2>/dev/null <<'RDME'
VeraDroid 离线更新

把离线更新包原样放进这个文件夹（不用解压），任选一种：
  - veradroid-pw6-版本号.tar.gz 或 veradroid-k49-版本号.tar.gz
  - 整个离线包 VeraDroid-Offline.zip 或 VeraDroid-Offline-Experimental.zip

Paperwhite 6 / Colorsoft 用 pw6 的包，其他机型（PW5、KT5、KT6、Scribe 等）用 k49 的包；
放错的、版本不比现在新的会自动跳过（不会降级）。

下次在书库里点“VeraDroid”启动时自动校验并安装，装完包会删掉。
结果写在这个文件夹的 result.txt 里。
RDME
    fi
    ab_live || return 0
    upload_dir_fix || t "after_boot: upload staging dir $SYS/data/media/0/.upload is not usable ($(ls -ldn $SYS/data/media/0/.upload 2>&1))"
    # 桌面的主题 / 状态目录 .vdhome：系统重装后 VeraHome 的 uid 可能变了（Scribe 2 模拟器实测 u0_a4 -> u0_a2），
    # 目录还属于旧 uid 时壁纸 / 自定义图标写不进去。每次开机把它交给当前的 VeraHome。
    hu=$(awk '$1 == "com.veradroid.mini" { print $2; exit }' $SYS/data/system/packages.list 2>/dev/null)
    # /sdcard/VeraDroid（壁纸图库、自定义图标）也是 VeraHome 建的 0700 目录，同样要跟着换主人：rc089 矩阵 kt6-5192 上重装后
    # VeraHome 从 10006 变成 10001，这个目录还属于 10006，网页传壁纸报“空间不够：剩余 0 MB”、VeraDroid/icons 里的图标不生效。
    if [ ! -L "$SYS/data/media/0" ] && [ -d "$SYS/data/media/0" ]; then
        case "$hu" in ''|*[!0-9]*) ;; *) for hd in .vdhome VeraDroid; do ab_safe_chown_tree "$hu" "$SYS/data/media/0/$hd"; done ;; esac
    fi
    type kfb_home_chown >/dev/null 2>&1 && kfb_home_chown
    type status_write >/dev/null 2>&1 && status_write
    # WeRead and other readers keep downloads under /sdcard/Android/data and
    # /sdcard/WeRead.  The parents are often 0770 root:root after a clean
    # install, so the app's DownloadService never finishes.
    ab_safe_dir777 "$SYS/data/media/0" Android WeRead Download
    ab_safe_dir777 "$SYS/data/media/0/Android" data obb
    # 内部存储/Screensaver：屏保图片放这里（saver.sh）
    type saver_dir_fix >/dev/null 2>&1 && saver_dir_fix
    # Books pushed by the host are root:root 0600; KOReader runs as an app uid
    # and cannot read them. Make the book directory readable on every boot.
    ab_safe_dir777 "$SYS/data/media/0" Books
    ab_safe_chmod_files 644 "$SYS/data/media/0/Books"
    # installd creates per-app profile dirs here; a clean 32-bit image may not have
    # them, and then every new APK fails with create_app_data -1.
    ensure_installd_dirs
    # 安装时只做 interpret-only（装得快，传书 / 商店装 127 MB 的微信读书不用在安装里等 dex2oat），
    # 装完由 compile.sh 在后台低优先级编成 speed（F6）。APP_COMPILE=off 时保持以前的做法：
    # PW6 (957 MB) 安装时直接 speed；512 MB 机型 interpret-only。不在开机时编译（QEMU 上开机期间的 dex2oat 不可靠）。
    mt=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
    # 512 MB（老机型全是）：安装时只做 verify-at-runtime；合并 set-home-activity 与 pm.dexopt.* 为单次 adb_sh。
    if [ "${APP_COMPILE:-auto}" != off ] && [ "${mt:-0}" -lt 700000 ] && [ "${COMPILE_BIG_LOW:-on}" != off ]; then
        _ab_dx=verify-at-runtime
    elif [ "${APP_COMPILE:-auto}" != off ]; then
        _ab_dx=interpret-only
    elif [ "${mt:-0}" -ge 700000 ]; then
        _ab_dx=speed
    else
        _ab_dx=interpret-only
    fi
    ab_live || return 0
    adb_sh "cmd package set-home-activity com.veradroid.mini/.KioskActivity; setprop pm.dexopt.install $_ab_dx; setprop pm.dexopt.bg-dexopt $_ab_dx" >/dev/null 2>&1
    # 系统自带的 WebView（Chromium 52，读 /data/local/tmp/webview-command-line，调试版系统才有这个口子）。
    # 镜像里有空 GLES2（libGLESv2_vdnull，docs/webview-nogpu.md）时：不能 --disable-gpu——那样 WebView 不建同步合成器，
    # 网页正文永远空白；GPU 线程拿空 GLES2 建上下文，网页由 CPU 画。关掉要媒体服务的视频编解码探测（没有 mediaserver，
    # 探测会抛异常让 WebView 崩），关掉会画到 GPU 纹理里的加速 canvas / WebGL（空 GLES2 画不出东西，页面会自己退回软件）。
    # 旧镜像没有这个库：保持原来的 --disable-gpu（至少不崩）。
    mkdir -p $SYS/data/local/tmp
    if [ -f $SYS/rootfs/system/lib/libGLESv2_vdnull.so ]; then
        echo "webview --skip-gpu-data-loading --disable-accelerated-video-decode --disable-webrtc-hw-encoding --disable-webrtc-hw-decoding --disable-accelerated-2d-canvas --disable-webgl --disable-gpu-rasterization" > $SYS/data/local/tmp/webview-command-line
    else
        echo "webview --skip-gpu-data-loading --disable-gpu" > $SYS/data/local/tmp/webview-command-line
    fi
    chmod 644 $SYS/data/local/tmp/webview-command-line
    ab_live || return 0
    # A USB drop during the grace period belongs to the next boot. Never
    # replace the foreground reader from a delayed maintenance pass.
    if [ "$_ab_early" = 0 ]; then
        ab_install_pending
        ab_live || return 0
    fi
    ab_finish_setup
}

ab_install_pending() {
    d=$VD/apps
    # 装好后删不掉的安装包（KT6 / Scribe 5.17+ 的加密存储上，中文文件名的 rm 会失败：用户诊断 632015，
    # 每次进 Android 都把微信读书重装一遍，正在看书时被强制关掉）：按 名字 大小 修改时间 记下，以后跳过
    APK_DONE=$SYS/data/.vd-apk-done
    apk_key() { printf '%s %s %s' "$(basename "$1")" "$(apk_size "$1")" "$(stat -c %Y "$1" 2>/dev/null)"; }
    apk_done_has() { [ -f "$APK_DONE" ] && grep -qxF "$(apk_key "$1")" "$APK_DONE"; }
    for f in "$d"/*.apk; do
        [ -f "$f" ] || continue
        ab_live || return 0
        if apk_done_has "$f"; then t "after_boot: $(basename "$f") was installed before (file could not be removed), skip"; continue; fi
        # Never replace the system MiniStub/VeraIME with a data-app copy on every boot, and skip VeraHome.apk in Mini.
        case "$(basename "$f")" in
            MiniStub.apk)
                if pkg_installed com.veradroid.mini; then
                    t "after_boot: MiniStub already system app, skip"; continue
                fi ;;
            VeraHome.apk)
                t "after_boot: VeraHome.apk skipped in VeraDroid Mini"; continue ;;
            VeraIME.apk)
                if pkg_installed com.veradroid.ime; then
                    t "after_boot: VeraIME already installed, skip"; continue
                fi ;;
        esac
        t "after_boot: install $(basename "$f") ($(apk_size "$f") bytes)"
        # 文件本身就不是安装包（空文件、网页、没下载完）：不用起 pm，直接告诉用户
        if bad=$(apk_precheck "$f"); then
            apk_failed "$f" "$bad" ""
            continue
        fi
        # /data/local/tmp 在容器内可写；pm 需要读得到文件
        ensure_installd_dirs
        mkdir -p $SYS/data/local/tmp 2>/dev/null
        if ! cp "$f" $SYS/data/local/tmp/vdinst.apk; then
            rm -f $SYS/data/local/tmp/vdinst.apk
            t "after_boot: failed to copy $(basename "$f") to /data/local/tmp (storage full?), skipping"
            continue
        fi
        # 安装期间不要冻结 Android（屏保 / 休眠时 sleep.sh 看这个标记）：冻在 dex2oat 中间，解冻后 PackageManager
        # 的线程还卡着，system_server 会被自己的 Watchdog 杀掉（用户诊断 092A03：屏保 4.5 小时后解冻，Android 重启）
        read -r mypid _ < /proc/self/stat; echo "$mypid" > $W/installing    # 本进程（after_boot 是后台子 shell，$$ 是早已退出的父进程）
        type compile_hold >/dev/null 2>&1 && compile_hold      # 后台编译拿着 PackageManager 的锁：先让开（compile.sh）
        type vp_kvw >/dev/null 2>&1 && vp_kvw $X/ctl/apkinst.status state=installing "name=$(basename "$f")" "start=$(date +%s)" from=apps
        r=$(apk_pm_install)
        type compile_release >/dev/null 2>&1 && compile_release
        rm -f $W/installing
        printf '%s\n' "$r" | tail -n 3 >> $LOG
        ist=error; printf '%s' "$r" | grep -q Success && ist=done
        type vp_kvw >/dev/null 2>&1 && vp_kvw $X/ctl/apkinst.status "state=$ist" "name=$(basename "$f")" "result=$(printf '%s' "$r" | tail -n 1)" from=apps
        if printf '%s' "$r" | grep -q Success; then
            AB_ONCE=1      # 装了东西（可能是输入法）：下面的输入法设置要重做
            apk_tries_clear "$f"
            apk_aot_reset
            rm -f "$f" 2>/dev/null; [ -e "$f" ] && mv -f "$f" "$f.installed" 2>/dev/null
            if [ -e "$f" ]; then
                apk_key "$f" >> "$APK_DONE"; echo >> "$APK_DONE"
                t "after_boot: installed; could not remove the apk, recorded so it is not installed again"
            else
                t "after_boot: installed, apk removed"
            fi
        elif printf '%s' "$r" | grep -q 'Failure \['; then
            # PackageManager 明确拒绝了这个文件：每次开机重试也不会变，改名停掉重试，并告诉用户为什么
            apk_failed "$f" "$(apk_fail_reason "$r" "$f")" "$r"
        else
            # 没有拿到 PackageManager 的结论（中途停止 / 回到 Kindle / 系统重启）：留着下次开机再装，最多试 3 次
            n=$(apk_tries_inc "$f")
            if [ "$n" -ge 3 ]; then
                apk_failed "$f" "连续 $n 次开机都没能装完（安装过程中系统停止了）。可以在传书网页里重新上传安装。" "$r"
            else
                t "after_boot: install interrupted ($n/3), apk kept for the next boot"
            fi
        fi
        rm -f $SYS/data/local/tmp/vdinst.apk
    done
    # Standalone Mini preinstall / drop-in APK hook: scan $SYS/preinstall/ and USB
    # veradroid-mini-apks/ folders on every boot, auto-downgrade/replace if needed,
    # remove each source APK on success, and reset AOT state before launching SINGLE_APP.
    # Always force verify-at-runtime before preinstall so first-boot WeRead install completes in ~20s on 512MB Kindles.
    if mini_preinstall_apk_pending; then
        mini_installing_flag_set
        [ "$_ab_dx" = verify-at-runtime ] || adb_sh 'setprop pm.dexopt.install verify-at-runtime' >/dev/null 2>&1 || true
    fi
    _ab_seen=" "
    for _ad in "$SYS/preinstall" /mnt/us/veradroid-mini-apks /mnt/us/documents/veradroid-mini-apks; do
        [ -d "$_ad" ] && [ ! -L "$_ad" ] || continue
        for f in "$_ad"/*.apk; do
            [ -f "$f" ] || continue
            ab_live || return 0
            mini_installing_flag_set
            _ab_bn=$(basename "$f")
            _ab_sig="${_ab_bn}:$(apk_size "$f")"
            case "$_ab_seen" in
                *" $_ab_sig "*)
                    rm -f "$f" 2>/dev/null || true
                    t "after_boot: preinstall duplicate $_ab_bn in $_ad removed"
                    continue ;;
            esac
            if apk_done_has "$f"; then
                t "after_boot: $_ab_bn in $_ad was installed before (file could not be removed), skip"
                continue
            fi
            t "after_boot: preinstall $_ab_bn from $_ad ($(apk_size "$f") bytes)"
            if bad=$(apk_precheck "$f"); then
                t "after_boot: preinstall invalid APK $_ab_bn: $bad"
                mv -f "$f" "$f.failed" 2>/dev/null || true
                continue
            fi
            ensure_installd_dirs
            mkdir -p "$SYS/data/local/tmp" 2>/dev/null
            if ! cp -f "$f" "$SYS/data/local/tmp/vdinst.apk"; then
                rm -f "$SYS/data/local/tmp/vdinst.apk"
                t "after_boot: preinstall copy failed for $_ab_bn, skipping"
                continue
            fi
            read -r mypid _ < /proc/self/stat; echo "$mypid" > "$W/installing"
            type compile_hold >/dev/null 2>&1 && compile_hold
            r=$(apk_pm_install)
            type compile_release >/dev/null 2>&1 && compile_release
            rm -f "$W/installing"
            rm -f "$SYS/data/local/tmp/vdinst.apk" 2>/dev/null
            printf '%s\n' "$r" | tail -n 3 >> "$LOG"
            if printf '%s' "$r" | grep -q Success; then
                AB_ONCE=1
                _ab_seen="${_ab_seen}${_ab_sig} "
                apk_tries_clear "$f"
                apk_aot_reset
                rm -f "$f" 2>/dev/null; [ -e "$f" ] && mv -f "$f" "$f.installed" 2>/dev/null
                if [ -e "$f" ]; then
                    apk_key "$f" >> "$APK_DONE"; echo >> "$APK_DONE"
                    t "after_boot: preinstall installed $_ab_bn; could not remove, recorded so it is not installed again"
                else
                    t "after_boot: preinstall installed $_ab_bn, removed"
                fi
            elif printf '%s' "$r" | grep -q 'Failure \['; then
                apk_failed "$f" "$(apk_fail_reason "$r" "$f")" "$r"
            else
                t "after_boot: preinstall FAILED for $_ab_bn: $(printf '%s' "$r" | tail -n 1)"
            fi
        done
    done
    mini_installing_flag_clear
    rmdir "$SYS/preinstall" 2>/dev/null || true
}

ab_finish_setup() {
    # 输入法：VeraIME 装好后确保在已启用列表中；仅当默认输入法为空或所属包已卸载时才设为默认，保留用户第三方输入法
    if [ -n "$AB_ONCE" ] && pkg_installed com.veradroid.ime; then
        adb_sh 'ime=com.veradroid.ime/.VeraImeService
            en=$(settings get secure enabled_input_methods) || exit 1
            case ":$en:" in
                *":$ime:"*) ;;
                ::|:null:) settings put secure enabled_input_methods "$ime" ;;
                *) settings put secure enabled_input_methods "$en:$ime" ;;
            esac
            cur=$(settings get secure default_input_method) || exit 1
            pkg=${cur%%/*}
            if [ -z "$pkg" ] || [ "$pkg" = null ] || ! pm path "$pkg" 2>/dev/null | grep -q "^package:"; then
                settings put secure default_input_method "$ime"
            fi' >/dev/null 2>&1 || _ab_retry=1
    fi
    ab_live || return 0
    if [ "$_ab_early" = 0 ]; then
        ab_dispatch
        ab_delay 12 || return 0
    fi
    after_boot_maintenance
}

after_boot_maintenance() {
    ab_live || return 0
    if [ -n "$_ab_trim_cmd" ]; then
        adb_sh "$_ab_trim_cmd" >/dev/null 2>&1 || _ab_retry=1
    fi
    ab_live || return 0
    if [ -f "$W/single_app.started" ] && single_app_active; then
        type single_app_shortcut_sync >/dev/null 2>&1 && single_app_shortcut_sync
        single_app_cache_prune
        ab_live || return 0
        single_app_slim || true
        ab_live || return 0
        single_app_cleanup
    fi
    # 12 / 24 小时制跟 Kindle（tz.sh；值没变就不写）
    type time_format_apply >/dev/null 2>&1 && time_format_apply
    type tz_sync_live >/dev/null 2>&1 && tz_sync_live       # 开机前按偏移猜的时区，后台已经查到准确名字时换掉
    ab_live || return 0
    shizuku_start
    ab_live || return 0
    # Avoid 56s app_process CPU storm on subsequent boots when bootblock already completed
    if [ ! -f "$SYS/data/.vd-bootblock.done" ] || [ -n "$AB_ONCE" ]; then
        type boot_block_apply >/dev/null 2>&1 && ! ab_stopping && boot_block_apply && : > "$SYS/data/.vd-bootblock.done"
    fi
    if ! { type single_app_active >/dev/null 2>&1 && single_app_active; }; then
        type appslim_all >/dev/null 2>&1 && ! ab_stopping && appslim_all boot
    fi
    [ "$_ab_retry" = 0 ] && [ -n "$AB_ONCE" ] && [ -n "$ABV" ] && echo "$ABV" > "$ABM"
    return 0
}

single_app_cleanup() {
    # Batch post-launch cleanup into 1 adb_sh round-trip (KPW4 512MB: keep VeraIME warm on 512MB for instant search keyboard)
    _sa_post="am force-stop com.android.defcontainer >/dev/null 2>&1"
    _sa_mark_media=0
    if [ ! -f "$SYS/data/.vd-media-disabled" ] && pkg_installed com.android.providers.media; then
        _sa_post="pm disable-user --user 0 com.android.providers.media >/dev/null 2>&1; $_sa_post"
        _sa_mark_media=1
    fi
    adb_sh "$_sa_post" >/dev/null 2>&1 || return 0
    [ "$_sa_mark_media" = 1 ] && { : > "$SYS/data/.vd-media-disabled" 2>/dev/null || true; }
    return 0
}

# 小内存机型（< 700 MB：PW5 / KT5 / KT6 / 老机型）：ActivityManager 按“内存 + 屏幕尺寸”给 lmkd 选杀进程的门槛，
# Kindle 的大屏让它选了大屏手机那一档：文件缓存低于 72 MB 就连前台应用也杀。512 MB 的 Kindle 上微信读书（墨水屏版）
# 每 12 秒被杀一次、无限重启（KT5 模拟器实测）。开机后用 vdlmk 把门槛降下来（单位：页 = 4 KB）：
# 前台 8 MB、可见 12 MB、可感知 16 MB、备份 20 MB、缓存 24–32 MB。1 GB 机型的门槛见 memkeep.sh（LMK_MINFREE）。
lmk_tune() {
    lmk_kernel_tune 2>/dev/null || true
    if type lmk_send >/dev/null 2>&1; then lmk_send; return 0; fi
    mt=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
    [ -n "$mt" ] && [ "$mt" -lt 700000 ] || return 0
    [ -x "$VD/bin/vdlmk" ] || { t "lmk: vdlmk missing"; return 0; }
    s=/proc/$P/root/dev/socket/lmkd
    for _lm_ms in 50 100 200 500; do
        [ -S "$s" ] && break
        _ab_sleep_ms "$_lm_ms"
    done
    i=0
    while [ ! -S "$s" ] && [ $i -lt 29 ]; do
        [ -z "${P0:-}" ] || ab_live || return 0
        sleep 1
        i=$((i + 1))
    done
    if [ -S "$s" ]; then
        "$VD/bin/vdlmk" "$s" 2048:0 3072:100 4096:200 8192:300 14336:900 16384:906 >>$LOG 2>&1 \
            && t "lmk: lmkd thresholds set" || t "lmk: vdlmk failed"
    else
        t "lmk: lmkd socket missing, kernel minfree only"
    fi
}
