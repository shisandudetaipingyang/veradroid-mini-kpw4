# Changelog

All notable changes to the VeraDroid Mini KPW4 optimization & anti-brick overlay are documented here.

## [v6.2-hardened] - 2026-12-11 → 2026-12-14

### 第 6 阶段：开书链路专项 6 项深度优化（2026-12-14）
- **300 PPI 中文 CJK 字形图集防溢出（`host/boot/lib/memory.sh`）**：`ro.hwui.text_small_cache_height` 从 `512` 扩至 `1024`（`1024×1024` 仅多占 +512 KB 内存，300 PPI 下可容纳约 600 个不同汉字，避免开书单页中途溢出触发 FreeType 重复软渲染），同时保持 `texture_cache_size=16`、`layer_cache_size=10` 不变。
- **全开书窗口 996 MHz 稳频（`host/boot/mini-config.conf` + `host/boot/lib/memory.sh`）**：`BOOST_MS` 从 `1000` 提升至 `veradroid-input` 支持上限 `2000`（覆盖整段 1.5–2 s 开书与 `:seg` 拉取）；补齐 `interactive` 调速器的 `hispeed_freq=<max>`、`above_hispeed_delay=0`、`go_hispeed_load=50`、`min_sample_time=120000`、`io_is_busy=1`，以及 `ondemand` 的 `up_threshold=25` / `sampling_down_factor=10`，杜绝读盘期间 CPU 掉回 396 MHz。
- **修复 `vdmemd` `touch_ts` 路径错配并降低 4× 轮询开销（`host/boot/veradroid.sh` + `watchdog.sh` + `stop.sh`）**：在 `veradroid.sh` 桥接 `/dev/shm/veradroid/kfb -> $X`（`stop.sh` 仅清理自有软链），并为 `vdmemd` 传入 `-i 1000 --touch-ts "$X/touch_ts"`，使 600 ms 触控免干扰冲刺与 5 s 阅读空闲内存整理真正生效，同时把 `/proc` 全量扫描频次降为 1/4。
- **缓解单核 CFS 开书线程优先级倒挂（`host/boot/lib/memory.sh`）**：将微信读书主线程从 `nice -8` 调整为 `-5`（`surfaceflinger` `-5`、`veradroid-epd` `-3`），使负责章节读取/SQLite/解压/网络的 `nice 0` 工作线程在竞争期 CPU 份额提升近 2 倍。
- **消除双层 loop eMMC 遥测/缓存 `fsync` 阻塞与每 5 秒线程扫表（`src/vdshim/vdshim_v4.c` + `src/v62/pack-v62-overlay.sh`）**：重编 32-bit Bionic `libvdshim.so`（纯 `@LIBC`、`IDIV=0`），`KFB_FASTIO=1` 新增跳过 `bugly_db_`、`xlog`/`tlog`/`bugly`/`beacon`/`mars`/`app_webview`/`app_textures`/`image`/`cover`/`glide`/`fresco`/`temp`/`tmp` 的同步刷盘（用户阅读进度与书库数据库继续完整 `fsync`），并将 `weread_tune_threads()` 启动后扫描周期从 5 s 降频至 30 s。
- **开书瞬间 ART 堆 GC 缓冲（`host/boot/lib/memory.sh`）**：在 `PW4_KEEP_FRAMEWORK=0` 已回收 80–110 MB RAM 的基础上，将 `heapminfree/heapmaxfree` 微调为 `3m/10m`，减少开书对象突增时的额外 GC 停顿。

### 第 5 阶段：Codex 3 批全仓库性能优化（`051ae20`, 2026-12-14）
- **Rust 守护进程热循环（`src/v62/rust-daemon/src/main.rs`）**：`check_net_inproc` 降至 30 s 采样，`/proc/meminfo` 改为有界读取（8192 B）并限频 1 s；`cmd_daemon` 改为无漂移绝对 deadline 调度（长驻模式强制 50 ms 下限防单核 100% 忙等）；子进程连续健康运行 120 s 自动清零 `SupBudget.crashes`。
- **冷启动主链路提速（`host/boot/veradroid.sh`）**：入口 FD 清理改用纯 POSIX glob `/proc/$$/fd/*`（省去 `/bin/ls` fork）；`weread_owner` 按目录缓存复用（每次冷启动少 5 次 fork 与 eMMC `stat`）；`readahead_on`、`loopdio_on`、`media_prepare`、`ensure_installd_dirs` 在 `container_start` 前并发执行并统一 `wait`；提前发布 `$X/ctl/app` 不被 `reading_wifi_tick boot` 阻塞。
- **启动后调度与拉起热路径（`host/boot/lib/afterboot.sh`）**：宿主侧 1 ms 先查 `$SYS/data/system/users/0/package-restrictions.xml`，`SegmentService` 未被禁用时彻底跳过容器内全量 `dumpsys package` Binder IPC；将 `monkey` 后前 4 次自适应 `pidof` 探测（`50/100/200/500 ms`）合并进单次 `adb_sh` 往返。
- **合成器降频（`host/boot/mini-config.conf`）**：`KFB_HZ` 从 `20` 调为 `15`（66 ms 节拍，降低 25% 单核空闲合成器唤醒），保留全部 502 MB 安全红线。

### 第 4 阶段：全量代码审查与防御性加固（`7ad77dd` → `5db709d` → `c0cd6b3`, 2026-12-14）
- **16 文件全库审计修复（`7ad77dd`）**：修复关机/stale/USB 释放竞态，保留全量 `speed` AOT，完善 `KFB_ADAPTIVE` / `KFB_SETTLE` / `KFB_NEWWIN` 及 C/Rust/shim/打包器缺陷。
- **6 批 Codex 审查 P1 修复（`5db709d`）**：`memory.sh` 优先选择 `lz4` zram、修复 BusyBox `*" [$swant] "*` 字符类 glob 缺陷、防止 `readahead_on` 重入截断 `.saved`；`safety.sh` 移除 `eval echo` 并增加回滚 tar 路径穿越校验；`watchdog.sh` 为并发 `diag_save` 增加原子 `diag.lock`。
- **剩余 4 项防御性加固（`c0cd6b3`）**：`stop.sh` 增加原子 `stop.lock` 防并发拆毁竞态；`veradroid.sh` 只要 `install.<pid>` 仍存活（`kill -0`）就绝不删锁，并增加 WeRead tmpfs 部分挂载失败回滚；`epdc_bridge.c` 将 `vda_ema_update`/`vda_ema_get_us` 改为 `__ATOMIC_RELAXED` 消除跨线程数据竞争；`veradroidd` 增加 `read_bounded_string()` 防止无界读取。

### 第 3 阶段：根治 502 MB PW4 缺页颠簸与 ANR 风暴（`665687a` → `a0a6086` → `395e24f`, 2026-12-14）
- 依据真机 `/data/system/dropbox/data_app_anr@*`（`kworker/u2` 44–50%、18 s 内 2,110 次 major fault）定位并修复高内存耦合陷阱：
  - 默认 `PW4_KEEP_FRAMEWORK=0` 回收 80–110 MB RAM，消除 WeRead OOM/ANR 与 21 s 开机退化；
  - 严格锁定 502 MB 耦合预算：`READAHEAD_KB=64`、`LOOP_READAHEAD_KB=32`（消除 4× loop 读放大）、精简 HWUI（`16/10 MB`、`flushrate=0.6`、`text_small_cache=1024x512`、`render_dirty_regions=true`）、`heapminfree/maxfree=2m/8m`、`VM_VFS_CACHE_PRESSURE=60`、去重缓存 `< 52 MiB / 60s`；
  - `vdkeep/memory.swappiness=20`（允许冷匿名堆先压缩进 LZ4 zram，避免挤出 70.6 MB `base.odex`）；`:seg` 移出 `vdkeep` 锁定并设 `oom_score_adj=-100`、`nice=-2`；
  - 将上述 502 MB 耦合红线写入 `tests/test-v62-gate.sh` 离线门禁。

### 第 2 阶段：真机日志驱动全链路提速、Kindle 原生阅读体验与全量 `speed` AOT（`ba8733e` → `40d8456` → `89d2952` → `c5f954e`, 2026-12-14）
- **冷启动提速超 2×（真机 KPW4 实测）**：`107.8 s` → `58.1 s` → **`52.9 s`**（宿主预启动 `0.66 s`、Android 启动 `30.3 s`、启动后分发 `6.48 s`、`appslim` 缓存 `0 s`、`app display` 启动期预下发、联网后立刻关闭 Wi-Fi PS、35 分钟运行期 0 次 `VeraIME` trim 刷屏）。
- **PC 端离线全量 `speed` AOT 预编译**：生成设备原生 `base.odex`（70.6 MB，`IDIV=0`）+ `base.art`（14.2 MB）并验证跨重启保留；充电期全屏「正在优化中」提示接入中文字体渲染且不提前消失（`11c44bf`、`ba8733e`）。
- **Kindle 原生阅读观感 + 「想法」下划线修复**：`KFB_SMOOTH=5`（DU4）、`KFB_FLASH=6`、`KFB_NEWWIN=1`、`KFB_HOLD=16`、`KFB_SETTLE=14`、`KFB_SCROLLDELAY=180`、`KFB_ADAPTIVE=1`、`KFB_DITHER=3`、`KFB_CONTRAST=1.35`、`KFB_DIM=0`、`OEC_FLING=1`、沉浸式全屏、`BOOST_MS=1000`；设置 `KFB_LIGHTF=0` 与 `KFB_DARKEN=0` 避免黑白 KPW4 上 235/255 亮部过滤抹掉淡灰色「想法」下划线。
- **书架与书城切换优化（`fbe98f9`、`f489a98`）**：封面抖动/对比度与脏区处理顺序调优、DU4 合并、bugly tmpfs 隔离与 `tcp_slow_start_after_idle=0`。

### 第 1 阶段：v6.2 核心引擎与 Rust 守护进程底座（`9a119d8` → `f124543` → `cf6ba1e`, 2026-12-11 → 2026-12-14）
- **核心引擎（Phase 1–4）**：4 KB 零拷贝 `epdc_ring`、ARMv7 NEON 4× 展开蓝噪声抖动（循环耗时 -71.6%）与局部 WC 列写入（-94%）、`epdc_bridge` EMA 校准与 `MXCFB` 异步 ioctl、`VdaEinkOpt` JNI 桥接与 50 页插值 GC 压测（0 STW 雪崩）、490 MB 5 轮内存悬崖压测（QEMU `pw4-w1` A/B 提速 `7×–64.5×`）。
- **零 fork Rust 守护进程 `veradroidd v0.4.0`**：替代看门狗与 USB 释放中的高频 shell fork，内置真实进程终止、滑动窗口崩溃预算与 `IDIV=0` 静态编译；`watchdog.sh` 改用 shell 内建读取减少 24 次 `cat` fork；单核 CFS 优先级梯度（`-10/-8/-6/-4/0`）与 `VeraIME` `-300` OOM 保护。

### Verified（最新）
- `libvdshim.so`：Bionic 32-bit softfp 重编（`13,368` B，16/16 纯 `@LIBC`，`IDIV=0`）；`veradroidd`（`387 KB`，`cargo test` **6/6 PASS**）；`PREPACK_IDIV veradroidd=0 / veradroid-input=0 / libvdshim.so=0`。
- 离线门禁：`tests/test-v62-gate.sh` **39/39 PASS** + `tests/test-mini-antibrick.sh` **88/88 PASS**（总计 **127/127 PASS**），`tests/test-properties.py` **P1–P22 PASS**，`install-overlay.sh` dry-run **23/23 OK**。
- 真机 KPW4 实测基线（`a0a6086`）：冷启动 **52.9 s**（较 `107.8 s` 提速 >2×），本次开书专项优化待刷入真机复测。

## [v5.7] - 2026-12-08
- **真机实测 Turbo 修复（`e25398b`）**：修复 `net_guard_tick` 不匹配 `addr=`/`ip=` 引发的 21 s DNS 风暴；开机自动推送 `ADAPTIVE`；缓存 `bootblock` 避免 56 s 启动期 `app_process` CPU 风暴；补齐充电 AOT 屏幕提示。

## [v5.6] - 2026-12-08
- **真机快刷默认预设（`3aa04f0`）**：默认开启 `KFB_ADAPTIVE=1`、`HOLD=0`、`SETTLE=0`、`WEREAD_AUTO_AOT=1`，并加入真实 `show_page()` 黑屏过滤。

## [v5.5] - 2026-12-08
- **v8 零黑屏与全场景参考引擎（`94d1b4f`）**：补充 GL16 封面、启动、书架/书城、无章节等待与可点击段评的参考架构实现及 `V1–V8` / `VP1–VP12` 验证套件（软件路径基准，端到端仍受 EPDC 物理波形约束）。

## [v5.4] - 2026-12-08
- **确保返回 Kindle 后 PC USB 存储零锁死（`3669553`）**：新增 `usbrelease_guard`、修复 `lifeline` 工作目录（`cd /`）占用 `/mnt/base-us` 问题，并补充 `UR1–UR5` 回归测试。

## [v5.3] - 2026-12-08
- **微信读书全生命周期引擎与顺滑下拉面板（`d54294b`）**：覆盖点击/开书/退出/滚动/启动/切章/想法/4-Tab 的参考路径优化，修复下拉面板卡顿并补充形式化证明与属性测试。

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
