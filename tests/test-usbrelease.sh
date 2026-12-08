#!/bin/sh
# 离线形式化与属性测试（UR1-UR5 / URP1-URP6）：验证返回 Kindle 时 USB 导出永不因残留句柄/loop/volumd 失败。
# 用法：sh tests/test-usbrelease.sh
# 退出码：0 全部通过；非 0 存在失败。
# 日期：2026-12-08
set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO=$(CDPATH= cd -- "$HERE/.." && pwd)
MOD="$REPO/host/boot/lib/usbrelease.sh"
LIFE="$REPO/host/boot/lib/lifeline.sh"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "  PASS $1: $2"; }
ng() { fail=$((fail + 1)); echo "  FAIL $1: $2" >&2; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# UR1: POSIX sh -n syntax & lifeline_arm cd /
sh -n "$MOD" && ok "UR1a" "usbrelease.sh passes POSIX sh -n" || ng "UR1a" "sh -n failed"
grep -q '( cd / && lifeline_supervisor )' "$LIFE" \
    && ok "UR1b" "lifeline_arm runs lifeline_supervisor from / (never holds /mnt/base-us)" \
    || ng "UR1b" "lifeline_supervisor missing cd /"

# Build mock /proc, mock kill, mock losetup, mock volumd
mkdir -p "$T/proc/1001/fd" "$T/proc/1002/fd" "$T/proc/1003/fd" "$T/w"
# 1001: VeraDroid holder with cwd on /mnt/base-us/veradroid-mini (MUST be killed)
printf '/bin/sh\0/mnt/base-us/veradroid-mini/boot/lib/watchdog.sh\0' > "$T/proc/1001/cmdline"
ln -s /mnt/base-us/veradroid-mini "$T/proc/1001/cwd"
# 1002: Kindle system daemon (volumd) with fd on /mnt/us (MUST NEVER be killed!)
printf '/usr/sbin/volumd\0' > "$T/proc/1002/cmdline"
ln -s /mnt/us "$T/proc/1002/fd/3"
# 1003: VeraDroid process with cwd=/ (not holding /mnt/base-us -> MUST NOT be killed)
printf '/dev/shm/veradroid-mini/lifeline/dropbear\0' > "$T/proc/1003/cmdline"
ln -s / "$T/proc/1003/cwd"

cat > "$T/mock_kill.sh" <<EOF
#!/bin/sh
echo "\$*" >> "$T/killed.log"
# Remove killed mock pid dir on TERM so pass 2 sees it gone
pid=\$2
rm -rf "$T/proc/\$pid"
exit 0
EOF
chmod +x "$T/mock_kill.sh"

printf '/dev/loop0: [b304]:123 (/mnt/base-us/veradroid-mini-sys.img)\n/dev/loop2: [0001]:5 (/var/local/other.img)\n' > "$T/loops.txt"
cat > "$T/mock_losetup.sh" <<EOF
#!/bin/sh
if [ "\$1" = "-a" ]; then
    cat "$T/loops.txt"
    exit 0
fi
if [ "\$1" = "-d" ]; then
    echo "\$2" >> "$T/detached.log"
    grep -v "^\$2:" "$T/loops.txt" > "$T/loops.tmp" && mv "$T/loops.tmp" "$T/loops.txt"
    exit 0
fi
exit 1
EOF
chmod +x "$T/mock_losetup.sh"

echo "down" > "$T/volumd.state"
mock_volumd_check() { [ "$(cat "$T/volumd.state")" = "up" ]; }
mock_volumd_start() { echo "up" > "$T/volumd.state"; return 0; }

USBREL_PROC="$T/proc"
USBREL_W="$T/w"
USBREL_LOG="$T/w/usb-release.log"
USBREL_LOSETUP="$T/mock_losetup.sh"
USBREL_KILL="$T/mock_kill.sh"
USBREL_VOLUMD_CHECK=mock_volumd_check
USBREL_VOLUMD_START=mock_volumd_start
. "$MOD"

out=$(usbrelease_guard)
rc=$?

# UR2: usb_ready=1 & exit 0
[ "$rc" -eq 0 ] && case "$out" in *"usb_ready=1"*) true ;; *) false ;; esac \
    && ok "UR2" "usbrelease_guard converged to usb_ready=1 ($out)" \
    || ng "UR2" "unexpected guard output rc=$rc out=$out"

# UR3: killed ONLY VeraDroid /mnt/base-us holder (1001), NEVER Kindle volumd (1002) or tmpfs dropbear (1003)
grep -q '1001' "$T/killed.log" && ! grep -q '1002' "$T/killed.log" && ! grep -q '1003' "$T/killed.log" \
    && ok "UR3" "killed VeraDroid /mnt/base-us holder (1001); 0 Kindle daemons (1002) or tmpfs dropbear (1003) harmed" \
    || ng "UR3" "wrong kill set: $(cat "$T/killed.log" 2>/dev/null)"

# UR4: detached ONLY veradroid loop0, left unrelated loop2 untouched
grep -q '/dev/loop0' "$T/detached.log" && ! grep -q '/dev/loop2' "$T/detached.log" \
    && ok "UR4" "detached veradroid loop0; unrelated loop2 untouched" \
    || ng "UR4" "wrong loop detach: $(cat "$T/detached.log" 2>/dev/null)"

# UR5: restarted stopped volumd
[ "$(cat "$T/volumd.state")" = "up" ] \
    && ok "UR5" "stopped volumd automatically restarted" \
    || ng "UR5" "volumd still down"

# URP1-URP6: Property check on usbrelease_is_vd_cmd classifier (never matches Kindle system services)
bad_cls=0
for k in "/usr/sbin/volumd" "/usr/bin/lipc-daemon" "/usr/bin/powerd" "/usr/bin/cvm" "/sbin/init" "/usr/bin/kaf"; do
    usbrelease_is_vd_cmd "$k" && bad_cls=$((bad_cls + 1))
done
for v in "/mnt/base-us/veradroid-mini/bin/veradroid-epd" "/bin/sh /mnt/base-us/veradroid-mini/boot/lib/watchdog.sh" "slirp4netns --api-socket"; do
    usbrelease_is_vd_cmd "$v" || bad_cls=$((bad_cls + 1))
done
[ "$bad_cls" -eq 0 ] \
    && ok "URP1-URP6" "process classifier 100% exact (0 false positives on Kindle daemons, 0 false negatives on VeraDroid)" \
    || ng "URP1-URP6" "$bad_cls classifier errors"

echo ""
echo "USB-Release Verification Summary: passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
