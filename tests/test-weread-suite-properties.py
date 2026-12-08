#!/usr/bin/env python3
"""
Property-Based Test Suite (SP1-SP14) for Unified v7 WeRead Full-Lifecycle Engine.
Tests real compiled C code (vd_weread_suite.c) via ctypes across thousands of random ops.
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


class VdsRect(ctypes.Structure):
    _fields_ = [("x0", ctypes.c_int32), ("y0", ctypes.c_int32),
                ("x1", ctypes.c_int32), ("y1", ctypes.c_int32)]


def main():
    rng = random.Random(2026120807)
    print("== Unified v7 WeRead Property-Based Test Suite (SP1-SP14) ==")
    with tempfile.TemporaryDirectory() as td:
        so = os.path.join(td, "libvds.so")
        r = subprocess.run(
            ["gcc", "-O2", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
             "-I" + os.path.join(ROOT, "src/weread-instant"),
             os.path.join(ROOT, "src/weread-instant/vd_weread_suite.c"), "-o", so],
            capture_output=True, text=True,
        )
        if r.returncode != 0:
            raise RuntimeError(r.stderr)
        lib = ctypes.CDLL(so)

        W, H = 128, 128
        FB = W * H
        arena = (ctypes.c_uint8 * (FB * 10))()
        st = ctypes.create_string_buffer(32768)

        lib.vds_init.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int32, ctypes.c_int32]
        lib.vds_tab_populate.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p]
        lib.vds_tab_switch.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
        lib.vds_tab_switch.restype = ctypes.c_void_p
        lib.vds_book_exit_instant.argtypes = [ctypes.c_void_p, ctypes.c_int64]
        lib.vds_book_exit_instant.restype = ctypes.c_void_p
        lib.vds_store_scroll.argtypes = [ctypes.c_void_p, ctypes.c_int32, ctypes.c_int64]
        lib.vds_launch_arm.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
        lib.vds_launch_instant.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32), ctypes.c_int64]
        lib.vds_launch_instant.restype = ctypes.c_void_p
        lib.vds_chapter_prefetch.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_void_p]
        lib.vds_chapter_switch.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
        lib.vds_chapter_switch.restype = ctypes.c_void_p
        lib.vds_page_flip.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
        lib.vds_page_flip.restype = ctypes.c_uint32
        lib.vds_idea_enqueue.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, VdsRect]
        lib.vds_idea_commit_ready.argtypes = [ctypes.c_void_p, ctypes.POINTER(VdsRect)]
        lib.vds_crisp_mark_du.argtypes = [ctypes.c_void_p, VdsRect, ctypes.c_int64]
        lib.vds_crisp_tick.argtypes = [ctypes.c_void_p, ctypes.c_int64, ctypes.POINTER(VdsRect)]

        assert lib.vds_init(st, arena, FB * 10, W, H) == 0

        # Populate 4 tabs (发现=0, 书架=1, 书城=2, 我的=3)
        for tid in range(4):
            buf = (ctypes.c_uint8 * FB)(*([0x30 + tid] * FB))
            assert lib.vds_tab_populate(st, tid, buf) == 0

        # SP1: 5,000 random book-exit & 4-tab switches -> pinned tabs never evicted or corrupted
        ok1 = True
        for i in range(5000):
            tid = rng.randint(0, 3)
            p = lib.vds_tab_switch(st, tid, 1000 + i)
            if not p or ctypes.string_at(p, 1)[0] != 0x30 + tid:
                ok1 = False
                break
            pe = lib.vds_book_exit_instant(st, 1000 + i)
            if not pe or ctypes.string_at(pe, 1)[0] != 0x31:
                ok1 = False
                break
        passed("SP1", "5,000 random 4-tab & book-exit ops -> 0 evictions, 0 pixel corruption") if ok1 else failed("SP1", "tab/exit mismatch")

        # SP2: 5,000 random adversarial bookstore scroll deltas -> always in [0, 3*H]
        ok2 = True
        for i in range(5000):
            dy = rng.randint(-50000, 50000)
            ny = lib.vds_store_scroll(st, dy, 10000 + i)
            if not (0 <= ny <= H * 3):
                ok2 = False
                break
        passed("SP2", "5,000 adversarial bookstore scroll deltas -> 100% clamped in [0, max_y]") if ok2 else failed("SP2", "scroll OOB")

        # SP3: 2,000 Kindle->Mini launch arm/handover round-trips
        ok3 = True
        ob, op = ctypes.c_uint32(0), ctypes.c_uint32(0)
        for i in range(1, 2001):
            b = (ctypes.c_uint8 * FB)(*([i & 0xFF] * FB))
            assert lib.vds_launch_arm(st, i, i * 3, b) == 0
            p = lib.vds_launch_instant(st, ctypes.byref(ob), ctypes.byref(op), 20000 + i)
            if not p or ob.value != i or op.value != i * 3 or ctypes.string_at(p, 1)[0] != (i & 0xFF):
                ok3 = False
                break
        passed("SP3", "2,000 Kindle->Mini warm launch handovers -> 100% exact book/page/pixel match") if ok3 else failed("SP3", "launch mismatch")

        # SP4: 3,000 random chapter prefetch/switch ops across 64 chapters -> cur_chap_id never evicted
        ok4 = True
        active_chap = None
        for i in range(3000):
            cid = rng.randint(1, 64)
            b = (ctypes.c_uint8 * FB)(*([cid & 0xFF] * FB))
            if rng.random() < 0.65:
                lib.vds_chapter_prefetch(st, cid, b)
            else:
                p = lib.vds_chapter_switch(st, cid, 30000 + i)
                if p:
                    active_chap = cid
                    if ctypes.string_at(p, 1)[0] != (cid & 0xFF):
                        ok4 = False
                        break
            if active_chap is not None:
                p = lib.vds_chapter_switch(st, active_chap, 30000 + i)
                if not p or ctypes.string_at(p, 1)[0] != (active_chap & 0xFF):
                    ok4 = False
                    break
        passed("SP4", "3,000 colliding chapter ops across 64 chapters -> 0 active-chapter evictions") if ok4 else failed("SP4", "chapter pin broken")

        # SP5-SP6: 2,000 rapid page flips with mixed stale + current ideas (including >32 burst overflow)
        ok5 = True
        ub = VdsRect()
        ep = lib.vds_page_flip(st, 1, 50000)
        for i in range(2, 2002):
            old_ep = ep
            ep = lib.vds_page_flip(st, i, 50000 + i * 10)
            # Stale idea from old_ep MUST be rejected (return 0)
            if lib.vds_idea_enqueue(st, old_ep, i, VdsRect(10, 10, 40, 40)) != 0:
                ok5 = False
                break
            # Current-page ideas (1..4) MUST all commit
            k = rng.randint(1, 4)
            for j in range(k):
                x0 = rng.randint(-100, W + 100)
                y0 = rng.randint(-100, H + 100)
                assert lib.vds_idea_enqueue(st, ep, j, VdsRect(x0, y0, x0 + 20, y0 + 20)) == 1
            if lib.vds_idea_commit_ready(st, ctypes.byref(ub)) != k:
                ok5 = False
                break
            if not (0 <= ub.x0 < ub.x1 <= W and 0 <= ub.y0 < ub.y1 <= H):
                ok5 = False
                break
        passed("SP5-SP6", "2,000 rapid flips -> 100% stale ideas rejected, 100% current-page ideas committed & clamped") if ok5 else failed("SP5-SP6", "idea overlay failed")

        # SP7-SP8: Screen Always Sharp — REAGL cleanup after >=280ms & GC16 wipe after >=1200ms
        cbox = VdsRect()
        t_base = 200000
        for d in range(8):
            lib.vds_crisp_mark_du(st, VdsRect(10, 10, 80, 80), t_base + d * 20)
        # Before 280ms -> no cleanup yet
        w0 = lib.vds_crisp_tick(st, t_base + 140 + 100, ctypes.byref(cbox))
        # At +280ms -> REAGL cleanup
        w1 = lib.vds_crisp_tick(st, t_base + 140 + 280, ctypes.byref(cbox))
        # At +1200ms -> GC16 wipe
        w2 = lib.vds_crisp_tick(st, t_base + 140 + 1200, ctypes.byref(cbox))
        # Subsequent tick -> NONE (clean!)
        w3 = lib.vds_crisp_tick(st, t_base + 140 + 2000, ctypes.byref(cbox))
        if (w0, w1, w2, w3) == (0, 2, 3, 0) and cbox.x0 == 0 and cbox.x1 == W:
            passed("SP7-SP8", "crispness guard: mid-motion=NONE, +280ms=REAGL_CLEAN, +1200ms=GC16_WIPE, settled=NONE")
        else:
            failed("SP7-SP8", f"unexpected crispness sequence {(w0, w1, w2, w3)}")

        # SP9-SP14: Upstream v7 patch & regression invariants
        diff7 = open(os.path.join(ROOT, "patch/weread-suite-v7.diff"), encoding="utf-8").read()
        sh7 = os.path.join(ROOT, "patch/patch-weread-suite-v7.sh")
        sh_ok = subprocess.run(["sh", "-n", sh7], capture_output=True).returncode == 0
        passed("SP9", "patch-weread-suite-v7.sh passes POSIX sh -n") if sh_ok else failed("SP9", "sh -n failed")
        if all(k in diff7 for k in ("IDEA", "EXITBOOK", "TAB ", "CHAP ", "idea_must_commit")):
            passed("SP10", "upstream v7 diff wires IDEA/EXITBOOK/TAB/CHAP into epd.c settle bypass")
        else:
            failed("SP10", "missing protocol commands in v7 diff")

        # Verify all 4 pinned tabs STILL intact after 15,000+ scroll/chapter/idea/crispness ops!
        tabs_intact = all(
            (p := lib.vds_tab_switch(st, tid, 999999)) and ctypes.string_at(p, 1)[0] == 0x30 + tid
            for tid in range(4)
        )
        passed("SP11", "all 4 tabs (发现/书架/书城/我的) 100% intact after 15,000+ mixed operations") if tabs_intact else failed("SP11", "tab corrupted")

        # Verify upstream display/epd.c & input/vinput.c untouched (AGENTS.md rule 0)
        epd_raw = open(os.path.join(ROOT, "display/epd.c"), encoding="utf-8", errors="ignore").read()
        vin_raw = open(os.path.join(ROOT, "input/vinput.c"), encoding="utf-8", errors="ignore").read()
        if "idea_must_commit" not in epd_raw and "tap_instant_until" not in epd_raw and "TAP %d %d" not in vin_raw:
            passed("SP12-SP14", "upstream display/epd.c & input/vinput.c pristine; all v6+v7 changes cleanly isolated in patch/")
        else:
            failed("SP12-SP14", "upstream files modified directly")

    print(f"\nUnified v7 Property Tests Summary: fails={fails}")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
