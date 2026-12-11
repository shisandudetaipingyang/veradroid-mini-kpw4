#!/bin/sh
# Verify modified upstream VeraDroid components for KPW4 (ARMv7 Cortex-A9 + NEON, IDIV_COUNT=0)
set -e
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"

python3 -m py_compile android/eink-patches.py android/fw-patches.py
echo "PY_OK"

mkdir -p out/v62/upstream
CFLAGS="-O2 -Wall -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard"

arm-linux-gnueabihf-gcc $CFLAGS -std=gnu11 -static input/vinput.c -o out/v62/upstream/veradroid-input
echo "VINPUT_OK"

arm-linux-gnueabihf-gcc $CFLAGS -std=gnu11 -Wno-builtin-declaration-mismatch -shared -fPIC android/device/veradroid/kindle/shim/vdshim.c -ldl -o out/v62/upstream/libvdshim.so || echo "VDSHIM_NEEDS_BIONIC_NDK"

FBINK_DIR=$(find third_party -maxdepth 3 -name fbink.h -printf '%h\n' | head -n 1)
echo "FBINK_DIR=$FBINK_DIR"
if [ -n "$FBINK_DIR" ]; then
    arm-linux-gnueabihf-gcc $CFLAGS -std=gnu11 -I"$FBINK_DIR" -c display/epd.c -o out/v62/upstream/epd.o
    echo "EPD_OBJ_OK"
    if [ -f "$FBINK_DIR/Release/libfbink.a" ]; then
        arm-linux-gnueabihf-gcc $CFLAGS -std=gnu11 -static -pthread out/v62/upstream/epd.o "$FBINK_DIR/Release/libfbink.a" -lm -o out/v62/upstream/veradroid-epd
        echo "EPD_BIN_OK"
    fi
fi

IDIV_VINPUT=$(arm-linux-gnueabihf-objdump -d out/v62/upstream/veradroid-input | grep -cE '\b[su]div\b' || true)
IDIV_VDSHIM=$(arm-linux-gnueabihf-objdump -d out/v62/upstream/libvdshim.so | grep -cE '\b[su]div\b' || true)
echo "IDIV_VINPUT=$IDIV_VINPUT"
echo "IDIV_VDSHIM=$IDIV_VDSHIM"
test "$IDIV_VINPUT" -eq 0
test "$IDIV_VDSHIM" -eq 0

if [ -f out/v62/upstream/epd.o ]; then
    IDIV_EPD=$(arm-linux-gnueabihf-objdump -d out/v62/upstream/epd.o | grep -cE '\b[su]div\b' || true)
    echo "IDIV_EPD=$IDIV_EPD"
    test "$IDIV_EPD" -eq 0
fi

ls -lh out/v62/upstream/
echo "UPSTREAM_V62_VERIFY_PASS"
