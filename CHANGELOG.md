# Changelog

All notable changes to the VeraDroid Mini KPW4 optimization & anti-brick overlay are documented here.

## [v5.1] - 2026-12-08
### Added
- **Instant-Page-Resume (`src/weread-arch/vd_instant_resume.{h,c}`)** — reference implementation, not yet wired into the overlay installer:
  - RLE-Y8 (PackBits variant) compresses the current 1072×1448 WeRead page (**1,552,256 B → 126,612 B, 12.3×**) with a magic/version/dimension header and dual CRC32 (header + payload).
  - Atomic save (`<path>.tmp` → `fflush` → `fsync` → `rename`) never exposes a partial snapshot; corruption is rejected and the caller falls back to the normal boot splash.
  - On launch, validates + decodes into `weread_fast_engine` slot 0 in one pass with **0 pixel diff**; no `sdiv`/`udiv` (ARMv7 `IDIV_COUNT=0`).
- **Benchmark (`tests/bench-instant-resume.c`)** — measures atomic save, snapshot size/compression, 20× load+CRC32+decode, and software TTFRP speedup vs a 60 s cold-boot constant.
- **Formal verification** — I15 (RLE control-space coverage + strict src/dst bounds), I16 (atomic save + dual CRC32), I17 (ARMv7 `IDIV_COUNT=0`); P20–P22 (1,000 RLE round-trips, 500 malformed streams with 0 OOB writes, 100 single-bit corruptions 100% rejected).
- **Docs** — `docs/WEREAD-NATIVE-ARCH.md` section 6 and the README v5.1 section.

### Verified
- WSL x86-64 host (3 runs): load+CRC32+decode **1.36 / 1.56 / 1.74 ms**, software TTFRP **44,069× / 38,434× / 34,557×**, `EXIT=0`.
- ARMv7-A QEMU `pw4-w1` (`127.0.0.1:2231`, `Linux 4.1.15-lab126 armv7l`, 1 CPU, 502,412 kB RAM; settled loadavg 0.53–0.57): decode **15.59 / 15.67 / 15.90 ms**, software TTFRP **3,848× / 3,829× / 3,773×**, 3/3 `EXIT=0`, 0 pixel diff, `dmesg` 0 SIGILL/SIGSEGV.
- `tests/verify-invariants.py`: **I1–I17, fails=0**; `tests/test-properties.py`: **P1–P22, fails=0**.

### Notes
- **Scope is TTFRP only.** The 3,773×–44,069× figures are the software snapshot path (validate → RLE decode → slot 0), excluding EPDC. DU4 ≈ **272 ms**, so time-to-eye ≈ **288 ms** (≈208× vs 60 s).
- **TTI is unchanged**: full interactive Android/Zygote/ART/WeRead cold boot is still bounded by eMMC/CPU/ART. Instant-Page-Resume shows the last page first; it does not make Android boot faster.
- Under Android boot-storm load (loadavg 3–6) on the 1-CPU QEMU guest the same bench measured 754×–1,472×; the settled numbers above are the reported set.
- QEMU TCG timings are not cycle-accurate; real-device A/B remains required.

## [v5.0] - 2026-12-08
### Added
- **WeRead native pre-rendered page-cache & tile-delta engine (`src/weread-arch/weread_fast_engine.{h,c}`)** — reference implementation, not yet wired into the overlay installer:
  - 8-slot ring cache of pre-rasterized Y8 pages (`prev-1`, `cur`, `next+1..+6`); slot index is `page_id & 7`, tile coordinates use `>> 5`, so the ARMv7 object has **`IDIV_COUNT=0`**.
  - 32×32 dirty-tile bitmask (96 × `uint32_t` = 3072 tile bits) with minimal bounding-box flush and atomic reset; no full-screen diff for underlines/menus.
  - Active-page alias protection: `wf_prefetch_put()` refuses to evict `cur_page_id` (returns 0); misses return `NULL` instead of stale data. `wf_invalidate_all()` covers font/theme/layout changes; `flash_every` forces a GC16 cleanup cadence.
- **A/B benchmark (`tests/bench-weread-arch.c`)** — KPW4 1072×1448, host x86-64/WSL `-O2`:
  - Page-cache footprint **11.84 MB** (`≤ 16 MB` invariant); software page-turn dispatch **2.05 ms → 6.21 ns (≈329,810×)**; 32×32 dirty-tile highlight flush **1.83 µs**.
  - Scope is explicitly software dispatch only: the baseline is `RGBA→Y8 + row diff`, excluding Android/Skia/SurfaceFlinger/HWC and EPDC waits.
- **Formal verification** — I12 (8-slot ring coherence / no active-page eviction), I13 (dirty-tile enclosure + atomic clear), I14 (≤ 16 MB and `IDIV_COUNT=0`); P17–P19 (5,000 random cache ops with 0 stale hits/evictions, 2,000 multi-rect enclosure/double-flush cases, 1,000-turn `flash_every=8` cadence).
- **Design doc (`docs/WEREAD-NATIVE-ARCH.md`)** — old Android/ART/Skia/SF/HWC pipeline vs the native page-cache architecture, benchmark methodology, and the honest EPDC physical limits.

### Notes
- The v5.0 engine is a page store, not a renderer: it needs pre-rasterized Y8 pages from a native renderer or host/server prefetch. "Zero-Android" applies to the page-turn hot path only; the shipping overlay still runs the Android 7.1 container.
- The **≈329,810×** figure is a software-path ratio. EPDC waveform duration is unchanged: DU ≈ **177 ms** (~5.6 fps), DU4 ≈ **272 ms** (~3.7 fps); end-to-end page turns remain panel-bound.

## [v4.9] - 2026-12-08
### Changed
- **vdshim WeRead hot path**: thread classification cache (non-Android `__thread`; Android ARM32 64-slot lock-free atomic TID cache, pure `@LIBC`, no emutls) with first-character `comm` dispatch; O(1) pre-filtered `is_blocked_host()` telemetry DNS blocker.
- **Cold-boot IPC batching (`host/boot/lib/afterboot.sh`)**: merged SegmentService/audio guard + `pidof`/`monkey` launch into one `adb_sh`; merged post-launch cleanup into one `adb_sh`; one poll now checks `sys.boot_completed` and no-seccomp `mediacodec`/`mediaextractor` stops; adaptive 1 s / 2 s / 10 s polling with a BusyBox-safe sub-second sleep helper.
- **KPW4-only trim**: `memory.sh` rewrites `build.prop` in a single `awk` pass and drops non-KPW4 256 MB / 3.0-kernel / PagePress branches; `settings.sh` drops non-KPW4 model detection and the color pipeline.
### Verified
- I10 (TLS/atomic cache soundness incl. fork and mod-64 collision; O(1) blocker equals linear oracle), I11 (bounded pre-launch batching, `dns_apply` before `single_app_boot`); P15–P16.
- Host benchmark (100,000 calls): naive `setpriority` **2,544.2 ns/call → 2.4 ns/call** (TLS, ~1,067×), atomic TID cache **2.7 ns/call** (~933×), blocked-host check **28.5 → 12.3 ns** (2.3×), combined hot path **262.0 ms → 1.35 ms (≈195×, reported as ≈190×)**.
- Cold-boot mock benchmark (`IPC_MS=50`, 3 runs): `single_app_boot` **1,493 → 413 ms (3.62×)**, `adb_sh` round-trips **8 → 4**; `build.prop` rewrite **61 → 21 ms**.

## [v4.8] - 2026-12-08
### Fixed
- **Zero-freeze display/touch supervision**: replaced the permanent 3-restart cap in `helpers_supervise()` with `_sup_budget_ok()` — the counter resets after 120 s of healthy uptime, and a burst of 3 rapid crashes triggers a 30 s cooldown instead of abandoning the service forever. Applied to `veradroid-epd` and `veradroid-input`; display restarts now re-send `ADAPTIVE` and `REDRAW`.
- **Self-healing network guard**: added `net_guard_tick()` — atomically rewrites `hostnet` when link/IP changes or the file is truncated, re-applies DNS, disables Wi-Fi `power_save`, and stays at zero subprocesses in steady state.
### Verified
- I8 (sliding-window liveness + anti-busy-loop; pre-v4.8 permanent-freeze counterexample reproduced), I9 (8 fault states converge to healthy in 1 tick); P13–P14. Offline anti-brick suite: **59 passed, 0 failed**.

## [v4.7] - 2026-12-07
### Changed
- **Adaptive EPD row-hash hardening (`patch/adaptive-epd.diff`)**: 4×-unrolled NEON 128-bit RGBA row hashing (64 B/iteration); `rgba_sig` is invalidated on deferred/held frames and on page-ID mismatch (I1), fixing stale-row skips after page aliasing.
- **vinput velocity clamp (`patch/adaptive-vinput.diff`)**: `vel64` is clamped to `0..20000` before the `int` cast (I4), eliminating overflow on extreme drags.
- **SegmentService detector**: `awk` parser now accepts arbitrary line layouts inside `disabledComponents` (I6).
- **Dirty-row dispatch**: `hwc_kindle` `P 0 800 850` interactive dispatch **111×** faster in the QEMU A/B benchmark (target ≥ 100×).
- **Cleanup**: removed 1,799 lines of legacy patch scripts, `scripts/flip-stress.sh` and the `vdshim_v4_gen.py` generator; `src/vdshim/vdshim_v4.c` remains the single source of truth.
### Added
- `tests/verify-invariants.py` (I1–I7 with counterexample reproductions) and `tests/test-properties.py` (P1–P12), plus `tests/epd/adaptive_bench.py` for the A2 latency and fast-scroll A/B measurements.

## [v4.6] - 2026-12-07
### Added
- **Adaptive Refresh Scheduler for legacy i.MX6 e-ink (`patch/adaptive-epd.diff`, `patch/patch-adaptive-epd.sh`)** — upstream [xyc0677/veradroid#61](https://github.com/xyc0677/veradroid/issues/61):
  - Discrete waveform state machine (`AS_IDLE` / `AS_READING` / `AS_MOTION` / `AS_CLEANUP` / `AS_FLASH`), opt-in via `ADAPTIVE 1` / `--adaptive 1` (default `0`, 0 regression on 70+ existing `tests/epd/run.py` tests).
  - Per-waveform EMA panel completion latency self-calibration (`ema_du_ms`, `ema_du4_ms`, `ema_gray_ms`) in `waiter_main()`.
  - O(1) pre-diff frame coalescing during `SCROLL 1` (`held_why == 7`) with 4-tier inverted velocity budget and post-`TOUCH` `fast_page` / tap bypass.
- **NEON 128-bit RGBA row-hash pre-skip cache (`32 KB` static BSS)** — upstream [xyc0677/veradroid#62](https://github.com/xyc0677/veradroid/issues/62): skips unchanged rows before `rgba_to_y8_opaque` and `diff_row_y8` on plain `P 0` / GLES frames.
- **Normalized touch scroll velocity reporting (`patch/adaptive-vinput.diff`, `patch/patch-adaptive-vinput.sh`)** — upstream [xyc0677/veradroid#63](https://github.com/xyc0677/veradroid/issues/63): emits rate-limited (50 ms) `VEL <px/s>` hints during `SCROLL 1` (verified E2E via QMP touch injection on ARMv7 QEMU).
- **Cross-build script, offline A/B benchmark & design doc** (`scripts/build-adaptive.sh`, `tests/test-adaptive-epd.sh`, `tests/epd/adaptive_bench.py`, `docs/ADAPTIVE-REFRESH.md`) — upstream [xyc0677/veradroid#64](https://github.com/xyc0677/veradroid/issues/64):
  - WSL offline A/B: interactive tap dispatch `200.8 ms → 6.4 ms` (**31.4×**), 30-frame fast-scroll full-frame diffs `38 → 4` (**9.5×**).
  - ARMv7-A QEMU (`pw4-w1`, 6 rounds): plain `P 0` interactive dispatch `309.0 ms → 28.0 ms` (**11.0×**), dirty-row `P 0 800 850` `78.0 ms → 10.0 ms` (**7.8×**), zero crashes.

## [v4.5] - 2026-12-06
### Fixed
- **USB export lock on return to Kindle**: `lifeline.sh` now copies `dropbear` into tmpfs (`$LIFELINE_RUN/dropbear`) before `exec`, eliminating open executable handles on `/mnt/base-us` so `volumd` exports USB cleanly while port-2222 rescue SSH stays alive.
- **First-5-minute bookstore/bookshelf app restart**: Accelerated `lmk_restart_steps` in `watchdog.sh` from `90/180/260s` to `30/60/120/180s`, moved `pm enable SegmentService` prior to WeRead launch (only if disabled), and added continuous `single_app_protect()` calls in the watchdog loop.
- **Slow underline idea loading**: Extended `single_app_protect()` to protect both `com.tencent.weread.eink` and its `:seg` (`SegmentService`) process; tightened `libvdshim.so` `setpriority()` clamp from `<= 4` to `<= 0` (single-core CFS weight ratio `2.4:1`).
- **High bookstore search-bar open latency**: Stopped force-stopping `com.veradroid.ime` on 512 MB devices during boot so the lightweight IME stays warm.

### Changed
- **Fast dark page turns**: Switched WeRead profile (`appprofiles.conf`) to `KFB_SMOOTH=5` (`WFM_DU4` ~200 ms) + `KFB_DARKEN=1` + `KFB_CONTRAST=1.5` + `KFB_FLASH=8` + `KFB_SETTLE=15` (dark text with 2.5–3× faster physical page turns; images auto-promote to `WFM_GL16`).
- **Narrow edge gesture strip**: Set `G_EDGE_SENS=0` (`80 px`) in `mini-config.conf` to avoid right-edge page-turn taps triggering the 100 ms `EDGE_HOLD_MS` gesture wait.
- **Regression suite**: Expanded `tests/test-mini-antibrick.sh` to **60 passed, 0 failed**.

## [v4.4] - 2026-12-06
- Removed BusyBox relative `renice -n -5` bug in `single_app_protect()` that drove WeRead main thread to `nice -20` (CFS weight `88,761` vs worker pools `56` = `1585:1` starvation).
- Added `setpriority()` clamping in `libvdshim.so` (`IDIV_COUNT=0`, pure `@LIBC`).
- Raised 512 MB `HEAP_START` to `24m` and `JIT_MAXSIZE` to `8m`; lowered `READAHEAD_KB=64` and `LOOP_READAHEAD_KB=32`.
- Gated `vdsqueeze 64` to `<350 MB` RAM devices; added startup pruning for bloated `bugly_db_*` (>512 KB).
- Bundled `kindlehf` `dropbear` + `dropbearkey` and updated `lifeline_hostkey()` lookup.
- Added PC-side offline `speed-profile` AOT precompilation workflow (`24.5 KB` `primary.prof` → `42.6 MB base.odex` + `680 KB base.art`, injected via `debugfs -w` + `e2fsck -fn`).

## [v4.3] - 2026-12-06
- Disabled background reading-time `dex2oat` (`APP_COMPILE=off`, `WEREAD_AUTO_AOT=0`) to eliminate `system_server` ANRs; added dedicated **"充电优化"** bookshelf launcher (`vd-charge-opt.sh`).
- Restored `SegmentService` in `appslim.conf` to fix underline book reviews.
- Enabled `KFB_DARKEN=1` + `KFB_CONTRAST=1.4` to fix washed-out display.

## [v4.1 - v4.2] - 2026-12-05
- Removed `fadvise(WILLNEED)` whole-font pre-read (caused slow eMMC stalls when opening books on KPW4).
- Fixed `lifeline.sh` missing-dropbear loop and moved lifeline logs to tmpfs.
- Lowered 512 MB `DEX2OAT_XMX` default from `192m` to `128m`.
