# Changelog

All notable changes to the VeraDroid Mini KPW4 optimization & anti-brick overlay are documented here.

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
