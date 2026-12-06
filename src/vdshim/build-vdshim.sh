#!/bin/sh
set -eu
CC=${CC:-/root/aosp/src/prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9/bin/arm-linux-androideabi-gcc}
SYS=/root/build/mini-v4/syslib/system/lib
SRC=${1:-/mnt/f/v/android/device/veradroid/kindle/shim/vdshim.c}
OUT=${2:-/root/build/mini-v4/libvdshim.test.so}
HDR=/mnt/f/v/.scratch/mini-rewrite/bionic_abi.h

# Strip standard libc headers that conflict with bionic_abi.h when building standalone
TMP=$(mktemp /tmp/vdshim.XXXXXX.c)
trap 'rm -f "$TMP"' EXIT
grep -v -E '^#include <(dlfcn|errno|fcntl|netdb|stdint|stdio|stdlib|string|sys/ioctl|sys/resource|sys/stat|sys/syscall|unistd)\.h>' "$SRC" > "$TMP"

$CC -O2 -std=gnu99 -fPIC -isystem /usr/arm-linux-gnueabi/include -mcpu=cortex-a9 -mfloat-abi=softfp -mfpu=neon -mthumb \
    -fno-strict-aliasing -Wall -Werror -include "$HDR" \
    -shared -nostdlib -Wl,-soname,libvdshim.so -Wl,-z,noexecstack -Wl,-z,relro -Wl,-z,now \
    "$TMP" "$SYS/libc.so" "$SYS/libdl.so" -lgcc -o "$OUT"

arm-linux-gnueabi-strip --strip-unneeded "$OUT"
arm-linux-gnueabi-readelf -d "$OUT" | grep -E "NEEDED|SONAME"
echo "=== UNDEF ==="
arm-linux-gnueabi-readelf -Ws "$OUT" | grep ' UND ' | awk '{print $8}'
IDIV=$(arm-linux-gnueabi-objdump -d "$OUT" | grep -Ec '[[:space:]](sdiv|udiv)[[:space:]]' || true)
echo "IDIV_COUNT=$IDIV"
