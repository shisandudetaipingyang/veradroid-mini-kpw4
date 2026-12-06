#!/bin/sh
# Idempotent patcher to integrate Mini anti-brick modules (vd-safety + vd-lifeline + vdctl/vdlifeline).
# Usage: sh patch-mini-v4-safety.sh <veradroid-mini-dir>
# Accepts either stage layout (<dir>/host/boot/...) or deployed layout (<dir>/boot/...).
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TARGET=${1:-.}
if [ -d "$TARGET/host/boot" ]; then
    ROOT="$TARGET/host"
elif [ -d "$TARGET/boot" ]; then
    ROOT="$TARGET"
else
    echo "ERROR: boot/ not found under $TARGET" >&2
    exit 1
fi

SRC="$HERE/../src/mini-guard"
[ -d "$SRC" ] || SRC="$HERE"
for f in safety.sh lifeline.sh vdctl vdlifeline; do
    [ -f "$SRC/$f" ] || { echo "ERROR: missing $SRC/$f" >&2; exit 1; }
done

V="$ROOT/boot/veradroid.sh"
W="$ROOT/boot/lib/watchdog.sh"
A="$ROOT/boot/lib/afterboot.sh"
S="$ROOT/boot/stop.sh"
for f in "$V" "$W" "$A" "$S"; do
    [ -f "$f" ] || { echo "ERROR: missing $f" >&2; exit 1; }
done

mkdir -p "$ROOT/boot/lib" "$ROOT/bin"
cp "$SRC/safety.sh" "$ROOT/boot/lib/safety.sh" && chmod 0644 "$ROOT/boot/lib/safety.sh"
cp "$SRC/lifeline.sh" "$ROOT/boot/lib/lifeline.sh" && chmod 0644 "$ROOT/boot/lib/lifeline.sh"
cp "$SRC/vdctl" "$ROOT/bin/vdctl" && chmod 0755 "$ROOT/bin/vdctl"
cp "$SRC/vdlifeline" "$ROOT/bin/vdlifeline" && chmod 0755 "$ROOT/bin/vdlifeline"

if grep -q 'safety_preflight' "$V" && grep -q 'lifeline_arm' "$V" && \
   grep -q 'safety_fail' "$W" && grep -q 'safety_ok' "$A" && \
   grep -q 'lifeline.pid' "$S"; then
    echo "mini-v4-safety: already applied"
    exit 0
fi

# 1. veradroid.sh: source safety.sh + lifeline.sh after module loop
if ! grep -q 'boot/lib/safety.sh' "$V"; then
    awk '
        !done && /^for m in / {
            print
            print "[ -f \"$VD/boot/lib/safety.sh\" ] && . \"$VD/boot/lib/safety.sh\""
            print "[ -f \"$VD/boot/lib/lifeline.sh\" ] && . \"$VD/boot/lib/lifeline.sh\""
            done = 1
            next
        }
        { print }
    ' "$V" > "$V.tmp" && mv -f "$V.tmp" "$V" && chmod 0755 "$V"
fi

# 2. veradroid.sh: arm lifeline + run safety_preflight right before stop.sh --stale
if ! grep -q 'safety_preflight' "$V"; then
    awk '
        !done && /^sh \$VD\/boot\/stop\.sh --stale/ {
            print "# vd-lifeline + vd-safety: arm rescue SSH & check preflight before stopping Kindle UI"
            print "type lifeline_arm >/dev/null 2>&1 && lifeline_arm"
            print "type safety_preflight >/dev/null 2>&1 && { safety_preflight || { t \"safety: preflight refused, staying in the Kindle UI\"; exit 1; }; }"
            done = 1
        }
        { print }
    ' "$V" > "$V.tmp" && mv -f "$V.tmp" "$V" && chmod 0755 "$V"
fi

# 3. veradroid.sh: record safety_fail on input_start / container_start failure
if ! grep -q 'safety_fail "container_start' "$V"; then
    sed -i \
        -e 's#input_start || {#input_start || { type safety_fail >/dev/null 2>\&1 \&\& safety_fail "input_start failed";#' \
        -e 's#container_start || {#container_start || { type safety_fail >/dev/null 2>\&1 \&\& safety_fail "container_start failed";#' \
        "$V"
fi

# 4. watchdog.sh: record safety_fail if container exits before boot_completed
if ! grep -q 'safety_fail' "$W"; then
    sed -i 's#kill -0 \$P 2>/dev/null || { t "system exited";#kill -0 $P 2>/dev/null || { t "system exited"; [ ! -f $W/booted ] \&\& type safety_fail >/dev/null 2>\&1 \&\& safety_fail "system exited before boot_completed";#' "$W"
fi

# 5. afterboot.sh: clear failure counter & take auto host backup after boot_completed
if ! grep -q 'safety_ok' "$A"; then
    awk '
        !done && /cut -d\. -f1 \/proc\/uptime > \$W\/booted/ {
            print
            print "    type safety_ok >/dev/null 2>&1 && safety_ok"
            print "    type safety_backup_auto >/dev/null 2>&1 && safety_backup_auto"
            done = 1
            next
        }
        { print }
    ' "$A" > "$A.tmp" && mv -f "$A.tmp" "$A" && chmod 0644 "$A"
fi

# 6. stop.sh: keep lifeline runtime files in STALE_KEEP so stop.sh --stale stays fast
if ! grep -q 'lifeline.pid' "$S"; then
    sed -i 's|^STALE_KEEP="\([^"]*\)"|STALE_KEEP="\1 lifeline.fails lifeline.log lifeline.pid lifeline.sup.pid lifeline.try"|' "$S"
fi

for f in "$V" "$W" "$A"; do
    grep -q 'safety_' "$f" || { echo "ERROR: patch verification failed on $f" >&2; exit 1; }
done
grep -q 'lifeline.pid' "$S" || { echo "ERROR: STALE_KEEP patch failed on $S" >&2; exit 1; }
echo "mini-v4-safety: applied"
