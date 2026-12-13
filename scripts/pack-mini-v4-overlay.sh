#!/bin/sh
# pack-mini-v4-overlay.sh - build the VeraDroid Mini v4 (kpw4) overlay tarball.
#
# Packs:
#   v4-stage/{vdsqueeze,veradroid-epd,libvdshim.so}
#   host-stage/host/bin/{vdctl,vdlifeline,vd-charge-opt.sh}
#   host-stage/host/boot/veradroid.sh
#   host-stage/host/boot/stop.sh
#   host-stage/host/boot/lib/{memory.sh,afterboot.sh,settings.sh}
#   host-stage/host/boot/lib/{watchdog.sh,safety.sh,lifeline.sh}
#   host-stage/host/boot/appprofiles.conf
#   host-stage/host/boot/appslim.conf
#   host-stage/host/boot/mini-config.conf
#   install-overlay.sh   (backup + atomic deploy)
# into:
#   veradroid-mini-v4-kpw4-overlay.tar.gz
# and writes:
#   SHA256SUMS           (tarball + payload sources, relative to this directory)
#
# Usage: sh pack-mini-v4-overlay.sh
# POSIX sh only.  The generated overlay contains its own SHA256SUMS, which
# install-overlay.sh verifies on the device when sha256sum is available.

set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || {
    echo "pack-mini-v4-overlay: ERROR: cannot locate the script directory" >&2
    exit 1
}
V4=$HERE/v4-stage
HS=$HERE/host-stage/host/boot
HB=$HERE/host-stage/host/bin
ROOT_NAME=veradroid-mini-v4-kpw4-overlay
OUT=$HERE/veradroid-mini-v4-kpw4-overlay.tar.gz
SUMS=$HERE/SHA256SUMS
BUILD=$HERE/.overlay-build.$$
ROOT=$BUILD/$ROOT_NAME
TMPOUT=
SUMS_TMP=

die() {
    echo "pack-mini-v4-overlay: ERROR: $*" >&2
    exit 1
}
say() {
    echo "pack-mini-v4-overlay: $*"
}
cleanup() {
    rm -rf "$BUILD"
    [ -n "${TMPOUT:-}" ] && rm -f "$TMPOUT"
    [ -n "${SUMS_TMP:-}" ] && rm -f "$SUMS_TMP"
}
trap cleanup 0
trap 'cleanup; exit 130' 1 2 15

command -v sha256sum >/dev/null 2>&1 || die "sha256sum not found"
command -v tar >/dev/null 2>&1 || die "tar not found"
command -v gzip >/dev/null 2>&1 || die "gzip not found"

# ---------------------------------------------------------------------------
# 1. required inputs
# ---------------------------------------------------------------------------
for f in \
    "$V4/vdsqueeze" \
    "$V4/veradroid-epd" \
    "$V4/veradroid-input" \
    "$V4/libvdshim.so" \
    "$HB/vdctl" \
    "$HB/vdlifeline" \
    "$HB/vd-charge-opt.sh" \
    "$HB/dropbear" \
    "$HB/dropbearkey" \
    "$HS/veradroid.sh" \
    "$HS/stop.sh" \
    "$HS/lib/memory.sh" \
    "$HS/lib/afterboot.sh" \
    "$HS/lib/settings.sh" \
    "$HS/lib/watchdog.sh" \
    "$HS/lib/safety.sh" \
    "$HS/lib/lifeline.sh" \
    "$HS/lib/usbrelease.sh" \
    "$HS/appprofiles.conf" \
    "$HS/appslim.conf" \
    "$HS/mini-config.conf" \
    "$HERE/install-overlay.sh"; do
    [ -s "$f" ] || die "missing or empty: $f"
done

# The packaged shim must be the v4 build (status string is unique to it).
if ! grep -aq 'font_cache_mb=' "$V4/libvdshim.so"; then
    die "$V4/libvdshim.so does not look like the v4 build (font_cache_mb tag missing)"
fi
# The packaged display/input binaries must include the v4.6 adaptive refresh patches.
if ! grep -aq 'adapt_skip=' "$V4/veradroid-epd"; then
    die "$V4/veradroid-epd does not look like the v4.6 adaptive build (adapt_skip tag missing)"
fi
if ! grep -aq 'VEL %d' "$V4/veradroid-input"; then
    die "$V4/veradroid-input does not look like the v4.6 adaptive build (VEL marker missing)"
fi
# Stale host-script guard: these markers only exist after the v4 patches.
grep -q 'vdsqueeze' "$HS/lib/memory.sh" || die "$HS/lib/memory.sh is not the v4 build (vdsqueeze marker missing)"
grep -q 'KFB_MODE=4' "$HS/lib/settings.sh" || die "$HS/lib/settings.sh is not the v4 build (KFB_MODE=4 marker missing)"
grep -q 'compilation_filter=speed-profile' "$HS/lib/afterboot.sh" || die "$HS/lib/afterboot.sh is not the v4 build (speed-profile verification missing)"
grep -q 'appprof_fg' "$HS/lib/afterboot.sh" || die "$HS/lib/afterboot.sh is not the v4 build (appprof_fg call missing)"
grep -q '^KFB_SMOOTH=2$' "$HS/mini-config.conf" || die "$HS/mini-config.conf is not the v4 build (KFB_SMOOTH=2 missing)"
grep -q '^KFB_DARKEN=1$' "$HS/mini-config.conf" || die "$HS/mini-config.conf is not the v4 build (KFB_DARKEN=1 missing)"
grep -qE '^APP_COMPILE=(off|auto)$' "$HS/mini-config.conf" || die "$HS/mini-config.conf is not the v4 build (APP_COMPILE missing)"
# Stale anti-brick guard: these calls only exist after the safety/lifeline patches.
grep -q 'safety_preflight' "$HS/veradroid.sh" || die "$HS/veradroid.sh is not the anti-brick build (safety_preflight call missing)"
grep -q 'lifeline_arm' "$HS/veradroid.sh" || die "$HS/veradroid.sh is not the anti-brick build (lifeline_arm call missing)"
grep -q 'safety_ok' "$HS/lib/afterboot.sh" || die "$HS/lib/afterboot.sh is not the anti-brick build (safety_ok call missing)"
# Stale v4 guard: stop.sh must know about the lifeline pid file, and afterboot.sh
# must load appprof.sh (density scrub / foreground-profile helpers).
grep -q 'lifeline\.pid' "$HS/stop.sh" || die "$HS/stop.sh is not the v4 build (lifeline.pid marker missing)"
grep -q 'appprof\.sh' "$HS/lib/afterboot.sh" || die "$HS/lib/afterboot.sh is not the v4 build (appprof.sh reference missing)"
# Sanity guard: a malformed stderr redirect such as "2>type" drops a stray file
# named "type" and silently swallows the diagnostic.  Refuse to ship it.
if grep -qE '(^|[^[:alnum:]_])[0-9]*>>?[[:space:]]*type([^[:alnum:]_]|$)' "$HS/lib/afterboot.sh"; then
    die "$HS/lib/afterboot.sh has a malformed stderr redirect to a file named type"
fi

# ---------------------------------------------------------------------------
# 2. syntax check every shipped shell script
# ---------------------------------------------------------------------------
for f in "$HERE/pack-mini-v4-overlay.sh" "$HERE/install-overlay.sh" "$HERE/flip-stress.sh" \
    "$HB/vdctl" "$HB/vdlifeline" "$HB/vd-charge-opt.sh" "$HS/veradroid.sh" "$HS/stop.sh" \
    "$HS/lib/memory.sh" "$HS/lib/afterboot.sh" "$HS/lib/settings.sh" \
    "$HS/lib/watchdog.sh" "$HS/lib/safety.sh" "$HS/lib/lifeline.sh" "$HS/lib/usbrelease.sh"; do
    [ -f "$f" ] || continue
    sh -n "$f" || die "sh -n failed: $f"
done
say "sh -n: ok"

# ---------------------------------------------------------------------------
# 3. stage the overlay tree
# ---------------------------------------------------------------------------
mkdir -p "$ROOT/bin" "$ROOT/boot/lib" || die "cannot create $ROOT"

cp "$V4/vdsqueeze"          "$ROOT/bin/vdsqueeze"          || die "copy vdsqueeze"
cp "$V4/veradroid-epd"      "$ROOT/bin/veradroid-epd"      || die "copy veradroid-epd"
cp "$V4/veradroid-input"    "$ROOT/bin/veradroid-input"    || die "copy veradroid-input"
if [ -s "$V4/veradroidd" ]; then
    cp "$V4/veradroidd"     "$ROOT/bin/veradroidd"         || die "copy veradroidd"
    chmod +x                "$ROOT/bin/veradroidd"
fi
cp "$V4/libvdshim.so"       "$ROOT/bin/libvdshim.so"       || die "copy libvdshim.so"
cp "$HB/vdctl"              "$ROOT/bin/vdctl"              || die "copy vdctl"
cp "$HB/vdlifeline"         "$ROOT/bin/vdlifeline"         || die "copy vdlifeline"
cp "$HB/vd-charge-opt.sh"   "$ROOT/bin/vd-charge-opt.sh"   || die "copy vd-charge-opt.sh"
cp "$HB/dropbear"           "$ROOT/bin/dropbear"           || die "copy dropbear"
cp "$HB/dropbearkey"        "$ROOT/bin/dropbearkey"        || die "copy dropbearkey"
cp "$HS/veradroid.sh"       "$ROOT/boot/veradroid.sh"      || die "copy veradroid.sh"
cp "$HS/stop.sh"            "$ROOT/boot/stop.sh"           || die "copy stop.sh"
cp "$HS/lib/memory.sh"      "$ROOT/boot/lib/memory.sh"     || die "copy memory.sh"
cp "$HS/lib/afterboot.sh"   "$ROOT/boot/lib/afterboot.sh"  || die "copy afterboot.sh"
cp "$HS/lib/settings.sh"    "$ROOT/boot/lib/settings.sh"   || die "copy settings.sh"
cp "$HS/lib/watchdog.sh"    "$ROOT/boot/lib/watchdog.sh"   || die "copy watchdog.sh"
cp "$HS/lib/safety.sh"      "$ROOT/boot/lib/safety.sh"     || die "copy safety.sh"
cp "$HS/lib/lifeline.sh"    "$ROOT/boot/lib/lifeline.sh"   || die "copy lifeline.sh"
cp "$HS/lib/usbrelease.sh"  "$ROOT/boot/lib/usbrelease.sh" || die "copy usbrelease.sh"
cp "$HS/appprofiles.conf"   "$ROOT/boot/appprofiles.conf"  || die "copy appprofiles.conf"
cp "$HS/appslim.conf"       "$ROOT/boot/appslim.conf"      || die "copy appslim.conf"
cp "$HS/mini-config.conf"   "$ROOT/boot/mini-config.conf"  || die "copy mini-config.conf"
cp "$HERE/install-overlay.sh" "$ROOT/install-overlay.sh"   || die "copy install-overlay.sh"

chmod 0755 "$ROOT/bin/vdsqueeze" "$ROOT/bin/veradroid-epd" "$ROOT/bin/veradroid-input" "$ROOT/bin/vdctl" \
    "$ROOT/bin/vdlifeline" "$ROOT/bin/vd-charge-opt.sh" "$ROOT/bin/dropbear" "$ROOT/bin/dropbearkey" \
    "$ROOT/boot/veradroid.sh" "$ROOT/boot/stop.sh" \
    "$ROOT/install-overlay.sh" \
    || die "chmod executable payload"
chmod 0644 "$ROOT/bin/libvdshim.so" \
    "$ROOT/boot/lib/memory.sh" "$ROOT/boot/lib/afterboot.sh" "$ROOT/boot/lib/settings.sh" \
    "$ROOT/boot/lib/watchdog.sh" "$ROOT/boot/lib/safety.sh" "$ROOT/boot/lib/lifeline.sh" \
    "$ROOT/boot/lib/usbrelease.sh" \
    "$ROOT/boot/appprofiles.conf" "$ROOT/boot/appslim.conf" \
    "$ROOT/boot/mini-config.conf" || die "chmod payload"

sh -n "$ROOT/install-overlay.sh" || die "sh -n failed: staged install-overlay.sh"

# Inner manifest, relative to the overlay root; install-overlay.sh verifies it.
(
    cd "$ROOT" || exit 1
    set --
    if [ -f bin/veradroidd ]; then set -- bin/veradroidd; fi
    sha256sum "$@" \
        bin/vdsqueeze \
        bin/veradroid-epd \
        bin/veradroid-input \
        bin/libvdshim.so \
        bin/vdctl \
        bin/vdlifeline \
        bin/vd-charge-opt.sh \
        bin/dropbear \
        bin/dropbearkey \
        boot/veradroid.sh \
        boot/stop.sh \
        boot/lib/memory.sh \
        boot/lib/afterboot.sh \
        boot/lib/settings.sh \
        boot/lib/watchdog.sh \
        boot/lib/safety.sh \
        boot/lib/lifeline.sh \
        boot/lib/usbrelease.sh \
        boot/appprofiles.conf \
        boot/appslim.conf \
        boot/mini-config.conf \
        install-overlay.sh > SHA256SUMS
) || die "cannot write the overlay SHA256SUMS"
chmod 0644 "$ROOT/SHA256SUMS" || die "chmod SHA256SUMS"

# ---------------------------------------------------------------------------
# 4. build the tarball atomically
# ---------------------------------------------------------------------------
TMPOUT=$OUT.tmp.$$
tar -czf "$TMPOUT" -C "$BUILD" "$ROOT_NAME" || { rm -f "$TMPOUT"; die "tar failed"; }
gzip -t "$TMPOUT" || { rm -f "$TMPOUT"; die "gzip -t failed"; }
tar -tzf "$TMPOUT" >/dev/null || { rm -f "$TMPOUT"; die "tar -t failed"; }
mv -f "$TMPOUT" "$OUT" || die "cannot replace $OUT"
TMPOUT=

# ---------------------------------------------------------------------------
# 5. outer SHA256SUMS (relative to $HERE)
# ---------------------------------------------------------------------------
SUMS_TMP=$SUMS.tmp.$$
(
    cd "$HERE" || exit 1
    {
        sha256sum "$(basename "$OUT")"
        sha256sum \
            v4-stage/vdsqueeze \
            v4-stage/veradroid-epd \
            v4-stage/veradroid-input \
            v4-stage/libvdshim.so \
            host-stage/host/bin/vdctl \
            host-stage/host/bin/vdlifeline \
            host-stage/host/bin/vd-charge-opt.sh \
            host-stage/host/bin/dropbear \
            host-stage/host/bin/dropbearkey \
            host-stage/host/boot/veradroid.sh \
            host-stage/host/boot/stop.sh \
            host-stage/host/boot/lib/memory.sh \
            host-stage/host/boot/lib/afterboot.sh \
            host-stage/host/boot/lib/settings.sh \
            host-stage/host/boot/lib/watchdog.sh \
            host-stage/host/boot/lib/safety.sh \
            host-stage/host/boot/lib/lifeline.sh \
            host-stage/host/boot/appprofiles.conf \
            host-stage/host/boot/appslim.conf \
            host-stage/host/boot/mini-config.conf \
            install-overlay.sh \
            pack-mini-v4-overlay.sh
        if [ -f "$ROOT/bin/veradroidd" ]; then sha256sum v4-stage/veradroidd; fi
        [ -f flip-stress.sh ] && sha256sum flip-stress.sh
    } | sort -k 2 > "$SUMS_TMP"
) || { rm -f "$SUMS_TMP"; die "cannot generate $SUMS"; }

[ -s "$SUMS_TMP" ] || { rm -f "$SUMS_TMP"; die "$SUMS is empty"; }
mv -f "$SUMS_TMP" "$SUMS" || { rm -f "$SUMS_TMP"; die "cannot replace $SUMS"; }
SUMS_TMP=

# ---------------------------------------------------------------------------
# 6. report
# ---------------------------------------------------------------------------
say "built:  $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
say "sha256: $(sha256sum "$OUT" | awk '{ print $1 }')"
say "sums:   $SUMS"
say "verify from $HERE: sha256sum -c SHA256SUMS"
say "contents:"
tar -tzf "$OUT" | sed 's/^/  /'
exit 0
