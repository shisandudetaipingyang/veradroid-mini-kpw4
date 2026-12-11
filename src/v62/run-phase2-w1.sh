#!/bin/sh
# Run VeraDroid-Mini-KPW4 v6.2 Phase 2 JNI compile check + 50-page GC/LUT stress on QEMU pw4-w1
set -e
ROOT=/mnt/f/v
OUT="$ROOT/out/v62/arm"
cd "$ROOT/src/v62"

if command -v arm-linux-gnueabihf-g++ >/dev/null 2>&1; then
    arm-linux-gnueabihf-g++ -O2 -Wall -Wextra -Iinclude -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard \
        -std=gnu++11 -c jni/android_os_VdaEinkOpt.cpp -o "$OUT/android_os_VdaEinkOpt.o"
    IDIV_JNI=$(arm-linux-gnueabihf-objdump -d "$OUT/android_os_VdaEinkOpt.o" | grep -cE '\b[su]div\b' || true)
else
    g++ -O2 -Wall -Wextra -Iinclude -std=gnu++11 -c jni/android_os_VdaEinkOpt.cpp -o "$OUT/android_os_VdaEinkOpt_host.o"
    IDIV_JNI=0
fi
arm-linux-gnueabihf-gcc -O2 -Wall -Wextra -Iinclude -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard \
    -std=gnu11 -static tests/stress_phase2_50pages.c -o "$OUT/stress_phase2_arm"

IDIV_P2=$(arm-linux-gnueabihf-objdump -d "$OUT/stress_phase2_arm" | grep -cE '\b[su]div\b' || true)
echo "IDIV_JNI=$IDIV_JNI IDIV_P2=$IDIV_P2"
test "$IDIV_JNI" -eq 0
test "$IDIV_P2" -eq 0

tar -C "$OUT" -cf - stress_phase2_arm | \
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
        -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1 \
        "mkdir -p /tmp/v62 && tar -xf - -C /tmp/v62 && chmod +x /tmp/v62/stress_phase2_arm && /tmp/v62/stress_phase2_arm"
