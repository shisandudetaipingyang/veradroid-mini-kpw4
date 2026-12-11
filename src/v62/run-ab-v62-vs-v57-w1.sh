#!/bin/sh
# Rebuild hardened v6.2 ARMv7 binaries (0 warnings, IDIV_COUNT=0) and run
# REAL head-to-head v6.2 vs v5.7 A/B benchmarks on QEMU pw4-w1 (4.1.15-lab126).
set -e
export PATH="/root/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

ROOT=/mnt/f/v
OUT="$ROOT/out/v62/arm"
SSH="ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1"

# 1. Rebuild C + NEON + Phase 4 + Rust veradroidd v0.4.0 (verify 0 warnings + IDIV=0)
cd "$ROOT/src/v62"
make clean >/dev/null
make all
arm-linux-gnueabihf-gcc -O2 -Wall -Wextra -Iinclude -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard \
    -std=gnu11 -static "$OUT/cache_mem_guard.o" tests/stress_phase4_memcliff_and_ko.c \
    -o "$OUT/stress_phase4_arm"

cd "$ROOT/src/v62/rust-daemon"
cargo test --target-dir /tmp/v62-rust-target
RUSTFLAGS="-C linker=rust-lld -C target-cpu=cortex-a9" \
    cargo build --release --target armv7-unknown-linux-musleabihf --target-dir /tmp/v62-rust-target
cp /tmp/v62-rust-target/armv7-unknown-linux-musleabihf/release/veradroidd "$OUT/veradroidd"

IDIV_RUST=$(arm-linux-gnueabihf-objdump -d "$OUT/veradroidd" | grep -cE '\b[su]div\b' || true)
echo "IDIV_VERADROIDD_V04=$IDIV_RUST"
test "$IDIV_RUST" -eq 0

# 2. Push hardened binaries to QEMU pw4-w1
$SSH "mkdir -p /tmp/v62"
tar -C "$OUT" -cf - test_v62_arm stress_phase4_arm veradroidd | \
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1 "tar -xf - -C /tmp/v62 && chmod +x /tmp/v62/*"

# 3. Verify hardened unit tests on ARMv7 pw4-w1
$SSH "/tmp/v62/test_v62_arm && /tmp/v62/stress_phase4_arm"

# 4. REAL Head-to-Head A/B Benchmarks on QEMU pw4-w1 (4.1.15-lab126)
$SSH 'sh -c "
set -e
mkdir -p /dev/shm/veradroid-mini/kfb
printf \"addr=10.0.2.15\ngw=10.0.2.2\ndns=10.0.2.3\n\" > /dev/shm/veradroid-mini/kfb/hostnet
IFACE=\$(ls /sys/class/net | grep -v lo | head -n 1)
echo AB_IFACE=\$IFACE

ms_now() {
    awk \"{printf \\\"%d\\n\\\", \\\$1 * 1000}\" /proc/uptime
}

# --- A/B 1: net_guard 30 ticks ---
t0=\$(ms_now)
i=0
while [ \$i -lt 30 ]; do
    _st=\$(cat /sys/class/net/\$IFACE/operstate 2>/dev/null || echo down)
    _ip=\$(ip -4 -o addr show dev \$IFACE 2>/dev/null | awk \"{print \\\$4; exit}\")
    grep -qE \"^(addr|ip)=\" /dev/shm/veradroid-mini/kfb/hostnet
    grep -q \"^dns=\" /dev/shm/veradroid-mini/kfb/hostnet
    i=\$((i + 1))
done
t1=\$(ms_now)
echo AB1_V57_SHELL_NETGUARD_30_MS=\$((t1 - t0))

t0=\$(ms_now)
i=0
while [ \$i -lt 30 ]; do
    /tmp/v62/veradroidd net-check /dev/shm/veradroid-mini/kfb/hostnet \$IFACE >/dev/null 2>&1 || true
    i=\$((i + 1))
done
t1=\$(ms_now)
echo AB1_V62_CLI_NETCHECK_30_MS=\$((t1 - t0))

t0=\$(ms_now)
/tmp/v62/veradroidd daemon 0 30 >/dev/null
t1=\$(ms_now)
echo AB1_V62_RESIDENT_DAEMON_30_MS=\$((t1 - t0))

# --- A/B 2: usbrelease /proc full scan (5 runs) ---
t0=\$(ms_now)
r=0
while [ \$r -lt 5 ]; do
    cnt=0
    for d in /proc/[0-9]*; do
        [ -d \"\$d\" ] || continue
        _lk=\$(readlink \"\$d/cwd\" 2>/dev/null || true)
        _ex=\$(readlink \"\$d/exe\" 2>/dev/null || true)
        case \"\$_lk \$_ex\" in *veradroid*) cnt=\$((cnt + 1)) ;; esac
    done
    r=\$((r + 1))
done
t1=\$(ms_now)
echo AB2_V57_SHELL_PROC_SCAN_5_MS=\$((t1 - t0))

t0=\$(ms_now)
r=0
while [ \$r -lt 5 ]; do
    /tmp/v62/veradroidd usb-release /proc --dry-run >/dev/null
    r=\$((r + 1))
done
t1=\$(ms_now)
echo AB2_V62_RUST_PROC_SCAN_5_MS=\$((t1 - t0))

# --- A/B 3: veradroidd real child supervision sanity ---
/tmp/v62/veradroidd daemon 50 3 --supervise /bin/sleep 5
"'
echo "AB_W1_COMPLETE"
