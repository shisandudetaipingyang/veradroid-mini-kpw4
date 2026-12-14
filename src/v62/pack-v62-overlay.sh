#!/bin/sh
# pack-v62-overlay.sh — Build verified VeraDroid-Mini-KPW4 v6.2 installable overlay tarball
# Includes: veradroidd v0.4.0 (Rust ARMv7 static, IDIV=0), veradroid-input v6.2 (IDIV=0),
#           veradroid-epd, vdsqueeze, libvdshim.so, dropbear, and hardened host/boot/lib/*.sh.
set -eu

ROOT=/mnt/f/v
MINI="$ROOT/.scratch/gh-veradroid-mini-kpw4"
DIST=${VD_PACK_DIST:-$ROOT/dist}
V62_ARM=${VD_PACK_ARM:-$ROOT/out/v62/arm}
BASE_TAR="$DIST/veradroid-mini-v4-kpw4-overlay.tar.gz"
OUT_V62="$DIST/veradroid-mini-v6.2-kpw4-overlay.tar.gz"

[ -s "$BASE_TAR" ] || { echo "ERROR: missing base tarball $BASE_TAR" >&2; exit 1; }
[ -s "$V62_ARM/veradroidd" ] || { echo "ERROR: missing $V62_ARM/veradroidd" >&2; exit 1; }

T=$(mktemp -d)
trap 'rm -rf "$T"' 0

tar -xzf "$BASE_TAR" -C "$T"
OV="$T/veradroid-mini-v4-kpw4-overlay"

mkdir -p "$T/pack/v4-stage" "$T/pack/host-stage/host/bin" "$T/pack/host-stage/host/boot/lib"

# Stage binaries (preserve adaptive VEL veradroid-input + add veradroidd v0.4.0)
cp "$OV/bin/vdsqueeze"        "$T/pack/v4-stage/"
cp "$OV/bin/veradroid-epd"    "$T/pack/v4-stage/"
cp "$OV/bin/veradroid-input"  "$T/pack/v4-stage/"
cp "$OV/bin/libvdshim.so"     "$T/pack/v4-stage/"
[ -s "$V62_ARM/libvdshim.so" ] && cp "$V62_ARM/libvdshim.so" "$T/pack/v4-stage/libvdshim.so"
cp "$V62_ARM/veradroidd"      "$T/pack/v4-stage/veradroidd"

# Check the actual adaptive input, shim, and daemon copied into the overlay.
for b in "$T/pack/v4-stage/veradroidd" "$T/pack/v4-stage/veradroid-input" "$T/pack/v4-stage/libvdshim.so"; do
    arm-linux-gnueabihf-objdump -d "$b" > "$T/disasm" || exit $?
    idiv=$(grep -cE '[[:space:]][su]div[[:space:]]' "$T/disasm") || [ "$?" -eq 1 ]
    echo "PREPACK_IDIV $(basename "$b")=$idiv"
    [ "$idiv" -eq 0 ] || { echo "ERROR: IDIV > 0 in $b" >&2; exit 1; }
done

cp "$OV/bin/vdctl" "$OV/bin/vdlifeline" "$OV/bin/vd-charge-opt.sh" \
   "$OV/bin/dropbear" "$OV/bin/dropbearkey" "$T/pack/host-stage/host/bin/"
cp "$OV/boot/veradroid.sh" "$OV/boot/stop.sh" "$OV/boot/appprofiles.conf" \
   "$OV/boot/appslim.conf" "$OV/boot/mini-config.conf" "$T/pack/host-stage/host/boot/"
cp "$OV/boot/lib/"*.sh "$T/pack/host-stage/host/boot/lib/"

# Overlay latest v6.2 host boot configs & scripts
for f in veradroid.sh stop.sh appprofiles.conf mini-config.conf; do
    [ -f "$MINI/host/boot/$f" ] && cp "$MINI/host/boot/$f" "$T/pack/host-stage/host/boot/$f"
done
for f in settings.sh afterboot.sh watchdog.sh memory.sh lifeline.sh usbrelease.sh safety.sh; do
    [ -f "$MINI/host/boot/lib/$f" ] && cp "$MINI/host/boot/lib/$f" "$T/pack/host-stage/host/boot/lib/$f"
done

cp "$MINI/scripts/install-overlay.sh" "$T/pack/install-overlay.sh"
cp "$MINI/scripts/pack-mini-v4-overlay.sh" "$T/pack/pack-mini-v4-overlay.sh"
[ -f "$MINI/scripts/flip-stress.sh" ] && cp "$MINI/scripts/flip-stress.sh" "$T/pack/flip-stress.sh"

# Run official packer (includes sh -n + SHA256SUMS inside tarball)
sh "$T/pack/pack-mini-v4-overlay.sh"

STAGED="$T/pack/veradroid-mini-v4-kpw4-overlay.tar.gz"
echo "=== Tarball contents ==="
tar -tzf "$STAGED" > "$T/contents"
grep -E 'bin/|boot/lib/|SHA256SUMS|install-overlay' "$T/contents"

echo "=== Dry-run install-overlay.sh verification ==="
MOCK_TGT="$T/mock-kindle-target"
mkdir -p "$MOCK_TGT/bin" "$MOCK_TGT/boot/lib"
touch "$MOCK_TGT/boot/veradroid.sh"
mkdir -p "$T/verify-unpack"
tar -xzf "$STAGED" -C "$T/verify-unpack"
sh "$T/verify-unpack/veradroid-mini-v4-kpw4-overlay/install-overlay.sh" "$MOCK_TGT"
test -x "$MOCK_TGT/bin/veradroidd"
test -x "$MOCK_TGT/bin/veradroid-input"
test -x "$MOCK_TGT/bin/veradroid-epd"
ls -lh "$STAGED" "$MOCK_TGT/bin/veradroidd" "$MOCK_TGT/bin/veradroid-input"

echo "=== Running offline gates (v6.2 + 63 anti-brick) ==="
sh "$MINI/tests/test-v62-gate.sh"
sh "$MINI/tests/test-mini-antibrick.sh" > "$T/antibrick.log" || {
    rc=$?
    tail -n 30 "$T/antibrick.log" >&2
    exit "$rc"
}
tail -n 5 "$T/antibrick.log"
cmp "$T/pack/v4-stage/veradroid-input" "$MOCK_TGT/bin/veradroid-input"
cmp "$T/pack/v4-stage/veradroidd" "$MOCK_TGT/bin/veradroidd"
cmp "$T/pack/v4-stage/libvdshim.so" "$MOCK_TGT/bin/libvdshim.so"
cp "$T/pack/veradroid-mini-v4-kpw4-overlay.tar.gz" "$OUT_V62"
cp "$T/pack/veradroid-mini-v4-kpw4-overlay.tar.gz" "$BASE_TAR"
(cd "$DIST" && sha256sum veradroid-mini-v6.2-kpw4-overlay.tar.gz > SHA256SUMS.v6.2 && sha256sum -c SHA256SUMS.v6.2)

echo "PACK_V62_OVERLAY_PASS"
