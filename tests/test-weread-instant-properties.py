#!/usr/bin/env python3
"""
Property-Based Test Suite (UP1-UP10) for Upstream WeRead Instant-UI & Book-Open Engine.
Compiles a shared library of vd_ui_tap.c + vd_book_open.c and tests real C code via ctypes.
"""
import ctypes
import os
import random
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fails = 0


def passed(name, msg):
    print(f"  PASS {name}: {msg}")


def failed(name, msg):
    global fails
    fails += 1
    print(f"  FAIL {name}: {msg}", file=sys.stderr)


class TapROI(ctypes.Structure):
    _fields_ = [
        ("x0", ctypes.c_int32), ("y0", ctypes.c_int32),
        ("x1", ctypes.c_int32), ("y1", ctypes.c_int32),
        ("tx0", ctypes.c_uint16), ("ty0", ctypes.c_uint16),
        ("tx1", ctypes.c_uint16), ("ty1", ctypes.c_uint16),
    ]


class TapEv(ctypes.Structure):
    _fields_ = [
        ("x", ctypes.c_int32), ("y", ctypes.c_int32),
        ("ts_ms", ctypes.c_int64), ("ui_state_id", ctypes.c_uint32),
        ("roi", TapROI),
    ]


def build_lib(td):
    so = os.path.join(td, "libvd_instant.so")
    r = subprocess.run(
        ["gcc", "-O2", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
         "-I" + os.path.join(ROOT, "src/weread-instant"),
         os.path.join(ROOT, "src/weread-instant/vd_ui_tap.c"),
         os.path.join(ROOT, "src/weread-instant/vd_book_open.c"),
         "-o", so],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise RuntimeError(f"gcc failed: {r.stderr}")
    return ctypes.CDLL(so)


def main():
    rng = random.Random(20261208)
    print("== Upstream WeRead Instant-UI Property-Based Test Suite (UP1-UP10) ==")
    with tempfile.TemporaryDirectory() as td:
        lib = build_lib(td)

        # UP1: 10,000 random adversarial tap coords -> valid clamped ROI enclosing point
        lib.vd_ui_tap_roi.argtypes = [ctypes.c_int32, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32]
        lib.vd_ui_tap_roi.restype = TapROI
        W, H = 1072, 1448
        bad = 0
        for _ in range(10000):
            x = rng.randint(-50000, 50000)
            y = rng.randint(-50000, 50000)
            r = lib.vd_ui_tap_roi(x, y, W, H)
            cx = max(0, min(W - 1, x))
            cy = max(0, min(H - 1, y))
            if not (0 <= r.x0 < r.x1 <= W and 0 <= r.y0 < r.y1 <= H and r.x0 <= cx < r.x1 and r.y0 <= cy < r.y1):
                bad += 1
        if bad == 0:
            passed("UP1", "10,000 adversarial tap coords -> 0 OOB, 100% ROI enclosure")
        else:
            failed("UP1", f"{bad} ROI violations")

        # UP2: 5,000 random tap/pop interleavings -> never loses latest button state
        ui_buf = ctypes.create_string_buffer(4096)
        lib.vd_ui_tap_init(ui_buf, W, H)
        lib.vd_ui_tap_push.argtypes = [ctypes.c_void_p, ctypes.c_int32, ctypes.c_int32, ctypes.c_uint32, ctypes.c_int64]
        lib.vd_ui_tap_pop_latest.argtypes = [ctypes.c_void_p, ctypes.POINTER(TapEv)]
        lib.vd_ui_tap_bypass_settle.argtypes = [ctypes.c_void_p, ctypes.c_int64]
        lib.vd_ui_tap_defer_flash.argtypes = [ctypes.c_void_p, ctypes.c_int64]
        ev = TapEv()
        t = 1000
        last_tap_t = t
        last_sid = None
        last_disp = None
        for i in range(5000):
            t += rng.randint(1, 40)
            if rng.random() < 0.7:
                last_sid = i + 1
                last_tap_t = t
                lib.vd_ui_tap_push(ui_buf, rng.randint(0, W - 1), rng.randint(0, H - 1), last_sid, t)
                if not lib.vd_ui_tap_bypass_settle(ui_buf, t):
                    failed("UP2", "settle not bypassed right after tap")
                    break
            else:
                if lib.vd_ui_tap_pop_latest(ui_buf, ctypes.byref(ev)):
                    last_disp = ev.ui_state_id
        if lib.vd_ui_tap_pop_latest(ui_buf, ctypes.byref(ev)):
            last_disp = ev.ui_state_id
        if last_disp == last_sid:
            passed("UP2", "5,000 random tap/pop interleavings -> 0 lost final button state")
        else:
            failed("UP2", f"final state {last_sid} != {last_disp}")

        # UP3: Flash deferral expires cleanly after 1200ms idle
        if lib.vd_ui_tap_defer_flash(ui_buf, last_tap_t + 1199) == 1 and lib.vd_ui_tap_defer_flash(ui_buf, last_tap_t + 1200) == 0:
            passed("UP3", "tap_noflash_until defers during burst & releases at +1200ms idle")
        else:
            failed("UP3", "flash deferral boundary wrong")

        # UP4: 5,000 random multi-book open/prefetch/evict ops across 128 books
        BW, BH = 64, 64
        FB = BW * BH
        arena = (ctypes.c_uint8 * (FB * 4))()
        bc = ctypes.create_string_buffer(8192)
        lib.vd_book_cache_init.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int32, ctypes.c_int32]
        lib.vd_book_cache_put.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
        lib.vd_book_open_instant.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32)]
        lib.vd_book_open_instant.restype = ctypes.c_void_p
        assert lib.vd_book_cache_init(bc, arena, FB * 4, BW, BH) == 0

        frames = {}
        active_book = None
        ok4 = True
        pid = ctypes.c_uint32(0)
        for step in range(5000):
            bid = rng.randint(1, 128)
            if bid not in frames:
                frames[bid] = (ctypes.c_uint8 * FB)(*([bid & 0xFF] * FB))
            if rng.random() < 0.6:
                lib.vd_book_cache_put(bc, bid, bid * 10, frames[bid])
            else:
                ptr = lib.vd_book_open_instant(bc, bid, ctypes.byref(pid))
                if ptr:
                    active_book = bid
                    if pid.value != bid * 10 or ctypes.string_at(ptr, 1)[0] != (bid & 0xFF):
                        ok4 = False
                        break
            if active_book is not None:
                ptr = lib.vd_book_open_instant(bc, active_book, ctypes.byref(pid))
                if not ptr or pid.value != active_book * 10:
                    ok4 = False
                    break
        if ok4:
            passed("UP4", "5,000 random multi-book ops across 128 books -> 0 stale reads, 0 active-book evictions")
        else:
            failed("UP4", "book cache coherence or active-book pin violated")

        # UP5-UP7: 1,000 RLE round-trips + 500 fuzz 0 OOB + 100 1-bit corruptions 100% rejected
        lib.vd_book_rle_encode.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]
        lib.vd_book_rle_encode.restype = ctypes.c_size_t
        lib.vd_book_rle_decode.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]
        lib.vd_book_rle_decode.restype = ctypes.c_int

        rle_ok = True
        for _ in range(1000):
            n = rng.randint(1, 512)
            raw = bytearray()
            while len(raw) < n:
                if rng.random() < 0.5:
                    raw.extend([rng.randint(0, 255)] * rng.randint(1, 20))
                else:
                    raw.append(rng.randint(0, 255))
            raw = bytes(raw[:n])
            enc = ctypes.create_string_buffer(n * 2 + 16)
            dec = ctypes.create_string_buffer(n)
            elen = lib.vd_book_rle_encode(raw, n, enc, n * 2 + 16)
            if elen == 0 or lib.vd_book_rle_decode(enc, elen, dec, n) != 0 or dec.raw != raw:
                rle_ok = False
                break
        if rle_ok:
            passed("UP5", "1,000 random RLE-Y8 round-trips -> 0 pixel diffs")
        else:
            failed("UP5", "RLE round-trip mismatch")

        canary = b"\xA5" * 32
        fuzz_ok = True
        for _ in range(500):
            fl = rng.randint(0, 64)
            fbuf = bytes(rng.randint(0, 255) for _ in range(fl))
            dst = ctypes.create_string_buffer(64 + 32)
            dst.raw = b"\x00" * 64 + canary
            lib.vd_book_rle_decode(fbuf, fl, dst, 64)
            if dst.raw[64:] != canary:
                fuzz_ok = False
                break
        if fuzz_ok:
            passed("UP6", "500 random fuzz/truncated RLE buffers -> 0 canary OOB writes")
        else:
            failed("UP6", "RLE decoder overwrote canary")

        # UP7: 100 random 1-bit corruptions on saved book snapshot -> 100% rejected
        snap = os.path.join(td, "b7.vdb6")
        scratch = (ctypes.c_uint8 * (FB * 2))()
        out_b = ctypes.c_size_t(0)
        lib.vd_book_snap_save.argtypes = [
            ctypes.c_char_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int32, ctypes.c_int32,
            ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t),
        ]
        lib.vd_book_open_from_snap.argtypes = [
            ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32,
            ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_uint32),
        ]
        lib.vd_book_open_from_snap.restype = ctypes.c_void_p
        assert lib.vd_book_snap_save(snap.encode(), 7, 99, BW, BH, frames[1], scratch, FB * 2, ctypes.byref(out_b)) == 0
        orig = open(snap, "rb").read()
        rejected = 0
        for _ in range(100):
            pos = rng.randint(0, len(orig) - 1)
            bit = 1 << rng.randint(0, 7)
            corrupt = bytearray(orig)
            corrupt[pos] ^= bit
            cpath = os.path.join(td, "corrupt.vdb6")
            open(cpath, "wb").write(corrupt)
            assert lib.vd_book_cache_init(bc, arena, FB * 4, BW, BH) == 0
            if not lib.vd_book_open_from_snap(bc, cpath.encode(), 7, scratch, FB * 2, ctypes.byref(pid)):
                rejected += 1
        if rejected == 100:
            passed("UP7", "100/100 random 1-bit snapshot corruptions rejected by dual CRC32")
        else:
            failed("UP7", f"only {rejected}/100 rejected")

        # UP8-UP10: Regression properties on upstream patch & POSIX syntax
        diff_txt = open(os.path.join(ROOT, "patch/weread-ui-instant.diff"), encoding="utf-8").read()
        sh_path = os.path.join(ROOT, "patch/patch-weread-ui-instant.sh")
        sh_chk = subprocess.run(["sh", "-n", sh_path], capture_output=True)
        if 'epd_cmd("TOUCH\\n")' in diff_txt and "TAP %d %d" in diff_txt and "BOOK " in diff_txt:
            passed("UP8", "TAP <x> <y> & BOOK <id> preserve TOUCH backward compatibility")
        else:
            failed("UP8", "missing TAP/BOOK/TOUCH compatibility in diff")

        if sh_chk.returncode == 0:
            passed("UP9", "patch-weread-ui-instant.sh passes POSIX sh -n")
        else:
            failed("UP9", "POSIX sh -n failed")

        # Verify upstream display/epd.c & input/vinput.c were NOT directly modified (AGENTS.md rule 0)
        epd_raw = open(os.path.join(ROOT, "display/epd.c"), encoding="utf-8", errors="ignore").read()
        vin_raw = open(os.path.join(ROOT, "input/vinput.c"), encoding="utf-8", errors="ignore").read()
        if "tap_instant_until" not in epd_raw and "TAP %d %d" not in vin_raw:
            passed("UP10", "upstream display/epd.c & input/vinput.c kept pristine (changes isolated in idempotent patch/)")
        else:
            failed("UP10", "upstream files modified directly")

    print(f"\nUpstream Instant-UI Property Tests Summary: fails={fails}")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
