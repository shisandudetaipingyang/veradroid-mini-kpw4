#!/bin/sh
# Run VeraDroid-Mini-KPW4 v6.2 Phase 4 490MB memory cliff + kernel fastpath test on QEMU pw4-w1
set -e
ROOT=/mnt/f/v
OUT="$ROOT/out/v62/arm"
cd "$ROOT/src/v62"

arm-linux-gnueabihf-gcc -O2 -Wall -Wextra -Iinclude -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard \
    -std=gnu11 -static "$OUT/cache_mem_guard.o" tests/stress_phase4_memcliff_and_ko.c \
    -o "$OUT/stress_phase4_arm"

IDIV_P4=$(arm-linux-gnueabihf-objdump -d "$OUT/stress_phase4_arm" | grep -cE '\b[su]div\b' || true)
echo "IDIV_P4=$IDIV_P4"
test "$IDIV_P4" -eq 0

tar -C "$OUT" -cf - stress_phase4_arm | \
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
        -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1 \
        "mkdir -p /tmp/v62 && tar -xf - -C /tmp/v62 && chmod +x /tmp/v62/stress_phase4_arm && /tmp/v62/stress_phase4_arm"
