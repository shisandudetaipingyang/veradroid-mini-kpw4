#!/bin/sh
# Build libvdshim.so from authoritative vdshim_v4.c with capability assertions.
# Usage: sh src/vdshim/build-vdshim.sh [SRC] [OUT]
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
CC=${CC:-/root/aosp/src/prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9/bin/arm-linux-androideabi-gcc}
SYS=${SYS:-/root/build/mini-v4/syslib/system/lib}
SRC=${1:-$HERE/vdshim_v4.c}
OUT=${2:-/root/build/mini-v4/libvdshim.so}
HDR=${HDR:-$HERE/bionic_abi.h}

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
[ "$IDIV" -eq 0 ] || { echo "ERROR: Cortex-A9 forbids sdiv/udiv (IDIV_COUNT=$IDIV)" >&2; exit 1; }
grep -aq 'font_cache_mb=' "$OUT" || { echo "ERROR: missing v4 font_cache_mb marker in $OUT" >&2; exit 1; }
arm-linux-gnueabi-readelf -Ws "$OUT" | grep -q ' FUNC .* setpriority$' || { echo "ERROR: missing setpriority clamp in $OUT" >&2; exit 1; }
