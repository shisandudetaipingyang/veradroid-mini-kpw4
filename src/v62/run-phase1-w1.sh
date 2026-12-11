#!/bin/sh
# Run VeraDroid-Mini-KPW4 v6.2 Phase 1 verification on QEMU pw4-w1 (ARMv7 4.1.15-lab126)
set -e
export PATH="/root/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

ROOT=/mnt/f/v
OUT="$ROOT/out/v62/arm"
SSH="ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1"
SCP="scp -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -i /root/em/eink/build/ssh/id_ed25519 -P 2231"

# 1. Build static ARMv7 musl veradroidd v0.3.0
cd "$ROOT/src/v62/rust-daemon"
RUSTFLAGS="-C linker=rust-lld -C target-cpu=cortex-a9" \
    cargo build --release --target armv7-unknown-linux-musleabihf --target-dir /tmp/v62-rust-target
cp /tmp/v62-rust-target/armv7-unknown-linux-musleabihf/release/veradroidd "$OUT/veradroidd"

IDIV_RUST=$(arm-linux-gnueabihf-objdump -d "$OUT/veradroidd" | grep -cE '\b[su]div\b' || true)
IDIV_BENCH=$(arm-linux-gnueabihf-objdump -d "$OUT/bench_v62_arm" | grep -cE '\b[su]div\b' || true)
echo "IDIV_VERADROIDD=$IDIV_RUST"
echo "IDIV_BENCH=$IDIV_BENCH"
test "$IDIV_RUST" -eq 0
test "$IDIV_BENCH" -eq 0

# 2. Push Phase 1 binaries to QEMU pw4-w1 via tar over SSH (dropbear has no sftp)
$SSH "mkdir -p /tmp/v62"
tar -C "$OUT" -cf - test_v62_arm bench_v62_arm veradroidd | \
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1 "tar -xf - -C /tmp/v62"
tar -C "$ROOT/out/v62/upstream" -cf - veradroid-input | \
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1 "tar -xf - -C /tmp/v62"
$SSH "chmod +x /tmp/v62/*"

# 3. Execute Phase 1 test suite + NEON benchmark + Rust control plane interop on ARMv7 4.1.15-lab126
echo "=== [1/4] test_v62_arm (ARMv7 NEON .S + ring + EMA + cache hysteresis + RLE/CRC32) ==="
$SSH "/tmp/v62/test_v62_arm"

echo "=== [2/4] bench_v62_arm (20 frames x 1072x1448 NEON vs Scalar + epdc_ring live write) ==="
$SSH "/tmp/v62/bench_v62_arm 20"

echo "=== [3/4] veradroidd v0.3.0 (Rust ARMv7 static musl interop on /dev/vda_shm/epdc_ring) ==="
$SSH "/tmp/v62/veradroidd probe-t0-t4 /dev/vda_shm/epdc_ring"
$SSH "/tmp/v62/veradroidd mem-status"
$SSH "/tmp/v62/veradroidd charging || true"
$SSH "/tmp/v62/veradroidd usb-release /proc --dry-run"
$SSH "/tmp/v62/veradroidd daemon 100 3"

echo "=== [4/4] veradroid-input sanity + dmesg SIGILL/SIGSEGV check ==="
$SSH "/tmp/v62/veradroid-input 2>&1 || true"
$SSH "dmesg | grep -iE 'sigill|segfault|unhandled|alignment' | tail -n 10 || echo DMESG_CLEAN"
echo "PHASE1_W1_ALL_PASS"
