#!/bin/sh
# install-overlay.sh - install the VeraDroid Mini v4 (kpw4) overlay.
#
# Run as root on the Kindle:
#   sh install-overlay.sh [TARGET_DIR]
#
# TARGET_DIR defaults to /mnt/base-us/veradroid-mini.  Every existing file is
# copied to TARGET_DIR/.v4-overlay-backup/<timestamp>-<pid>/ before anything is
# replaced.  New files are staged next to their destination and committed with
# rename(2), so a failed copy never leaves a truncated destination.
#
# The overlay is self-contained: bin/ + boot/ + install-overlay.sh + SHA256SUMS.
# Changes take effect after VeraDroid/Android restarts (container.sh installs
# bin/libvdshim.so into the system image and the boot scripts are re-read).
# The anti-brick payload (bin/vdctl, bin/vdlifeline, boot/veradroid.sh,
# boot/lib/{watchdog,safety,lifeline}.sh) is installed the same way.
#
# POSIX sh only.  No bashisms; no mktemp; works with busybox.

set -u

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd) || {
    echo "install-overlay: ERROR: cannot locate the overlay directory" >&2
    exit 1
}
TARGET=${1:-/mnt/base-us/veradroid-mini}
# strip trailing slashes (but keep "/" for the impossible root case)
while [ "${TARGET%/}" != "$TARGET" ] && [ "$TARGET" != / ]; do
    TARGET=${TARGET%/}
done

# source-relative:mode
FILES="bin/vdsqueeze:0755
bin/veradroid-epd:0755
bin/veradroid-input:0755
bin/libvdshim.so:0644
bin/vdctl:0755
bin/vdlifeline:0755
bin/vd-charge-opt.sh:0755
bin/dropbear:0755
bin/dropbearkey:0755
boot/veradroid.sh:0755
boot/stop.sh:0755
boot/lib/memory.sh:0644
boot/lib/afterboot.sh:0644
boot/lib/settings.sh:0644
boot/lib/watchdog.sh:0644
boot/lib/safety.sh:0644
boot/lib/lifeline.sh:0644
boot/lib/usbrelease.sh:0644
boot/appprofiles.conf:0644
boot/appslim.conf:0644
boot/mini-config.conf:0644"

die() {
    echo "install-overlay: ERROR: $*" >&2
    exit 1
}

say() {
    echo "install-overlay: $*"
}

cleanup_stage() {
    for _item in $FILES; do
        _rel=${_item%%:*}
        rm -f "$TARGET/$_rel.vdnew.$$"
    done
}
trap cleanup_stage 0
trap 'cleanup_stage; exit 130' 1 2 15

[ -n "$TARGET" ] || die "empty TARGET"
[ -d "$TARGET" ] || die "target directory not found: $TARGET"
[ -d "$TARGET/bin" ] || die "not a VeraDroid Mini install (missing $TARGET/bin)"
[ -d "$TARGET/boot/lib" ] || die "not a VeraDroid Mini install (missing $TARGET/boot/lib)"
[ -f "$TARGET/boot/veradroid.sh" ] || die "not a VeraDroid Mini install (missing boot/veradroid.sh)"

# ---------------------------------------------------------------------------
# 1. verify the payload before touching the target
# ---------------------------------------------------------------------------
if [ -f "$HERE/bin/veradroidd" ]; then
    FILES="$FILES
bin/veradroidd:0755"
    [ -s "$HERE/SHA256SUMS" ] || die "missing SHA256SUMS for veradroidd"
    command -v sha256sum >/dev/null 2>&1 || die "sha256sum required for veradroidd"
    grep -Eq '^[[:xdigit:]]{64} [ *]bin/veradroidd$' "$HERE/SHA256SUMS" ||
        die "missing checksum for bin/veradroidd"
fi
for _item in $FILES; do
    _rel=${_item%%:*}
    [ -s "$HERE/$_rel" ] || die "payload missing or empty: $_rel"
done
[ -s "$HERE/install-overlay.sh" ] || die "payload missing: install-overlay.sh"

if [ -f "$HERE/SHA256SUMS" ]; then
    if command -v sha256sum >/dev/null 2>&1; then
        say "verifying payload checksums"
        ( cd "$HERE" && sha256sum -c SHA256SUMS ) || die "payload checksum verification failed"
    else
        say "WARNING: sha256sum not available; skipping payload checksum verification"
    fi
else
    say "WARNING: SHA256SUMS missing; skipping payload checksum verification"
fi

# ---------------------------------------------------------------------------
# 2. back up every file we are about to replace
# ---------------------------------------------------------------------------
STAMP=$(date +%Y%m%d-%H%M%S 2>/dev/null || echo manual)
BACKUP=$TARGET/.v4-overlay-backup/$STAMP-$$
mkdir -p "$BACKUP" || die "cannot create backup directory: $BACKUP"
: > "$BACKUP/MANIFEST" || die "cannot write $BACKUP/MANIFEST"

for _item in $FILES; do
    _rel=${_item%%:*}
    _dst=$TARGET/$_rel
    if [ -e "$_dst" ] || [ -L "$_dst" ]; then
        mkdir -p "$BACKUP/$(dirname "$_rel")" || die "cannot create backup dir for $_rel"
        if ! { cp -p "$_dst" "$BACKUP/$_rel" 2>/dev/null || cp "$_dst" "$BACKUP/$_rel"; }; then
            die "cannot back up $_rel"
        fi
        printf 'present\t%s\n' "$_rel" >> "$BACKUP/MANIFEST"
    else
        printf 'absent\t%s\n' "$_rel" >> "$BACKUP/MANIFEST"
    fi
done
say "backup: $BACKUP"

# ---------------------------------------------------------------------------
# 3. stage every file, then commit with rename
# ---------------------------------------------------------------------------
for _item in $FILES; do
    _rel=${_item%%:*}
    _mode=${_item##*:}
    _dst=$TARGET/$_rel
    _tmp=$_dst.vdnew.$$
    if ! cp "$HERE/$_rel" "$_tmp"; then
        rm -f "$_tmp"
        die "cannot stage $_rel (target unchanged; backup at $BACKUP)"
    fi
    if ! chmod "$_mode" "$_tmp"; then
        rm -f "$_tmp"
        die "cannot chmod $_rel (target unchanged; backup at $BACKUP)"
    fi
    if [ ! -s "$_tmp" ]; then
        rm -f "$_tmp"
        die "staged $_rel is empty (target unchanged; backup at $BACKUP)"
    fi
done

_committed=
for _item in $FILES; do
    _rel=${_item%%:*}
    _dst=$TARGET/$_rel
    if mv -f "$_dst.vdnew.$$" "$_dst"; then
        _committed="$_committed $_rel"
    else
        # best-effort rollback of the files already committed
        for _r in $_committed; do
            if [ -f "$BACKUP/$_r" ]; then
                cp "$BACKUP/$_r" "$TARGET/$_r" 2>/dev/null || true
            else
                rm -f "$TARGET/$_r" 2>/dev/null || true
            fi
        done
        die "cannot install $_rel; rolled back (backup at $BACKUP)"
    fi
done

command -v sync >/dev/null 2>&1 && sync

# ---------------------------------------------------------------------------
# 4. report
# ---------------------------------------------------------------------------
say "installed into $TARGET:"
for _item in $FILES; do
    _rel=${_item%%:*}
    say "  $_rel"
done
say "backup kept at: $BACKUP"
say "changes take effect after VeraDroid/Android restarts."
say "if the container is running, stop and start it (or reboot the Kindle)."
exit 0
