# KPW4 自适应刷新调度器（Adaptive Refresh v2）

> 已同步拆分为 4 条上游提案提交至 [xyc0677/veradroid](https://github.com/xyc0677/veradroid)：
> - [#61](https://github.com/xyc0677/veradroid/issues/61) — `display/epd.c` 自适应刷新调度器、三档 EMA 自校准与 O(1) 差分前合并
> - [#62](https://github.com/xyc0677/veradroid/issues/62) — `display/epd.c` NEON 128-bit RGBA 行指纹预跳过缓存（32 KB）
> - [#63](https://github.com/xyc0677/veradroid/issues/63) — `input/vinput.c` 单指滚动速度归一化上报（`VEL <px/s>`）
> - [#64](https://github.com/xyc0677/veradroid/issues/64) — 离线零回归测试套件、armhf 构建脚本与 ARMv7 QEMU 6 轮全场景验证

## 设计原则与硬件边界

受限于 KPW4（i.MX6SLL 单核 Cortex-A9 + 5-bit EPDC）硬件波形 LUT 的固定驱动时长（DU ≈ 177 ms / 5.6 fps、DU4 ≈ 272 ms / 3.7 fps、GC16/REAGL ≈ 300–450 ms / 2.2–3.3 fps），本方案不宣称物理上不可达的 15 fps 连续面板刷新，而是将 ProMotion 的意图驱动思路落地为 **“双时钟 + 离散波形预算调度（0 / 2.2 / 3.7 / 5.6 fps）”**：

1. **静止 0 fps**：墨水屏双稳态 + `hwc_kindle` 静止 VSYNC 休眠 + `epd.c` `select()` 无超时阻塞（`AS_IDLE=0`）。
2. **三档实测耗时 EMA 自校准**：`waiter_main()` 按 `MXCFB_WAIT_FOR_UPDATE_COMPLETE` 实测完成时间自动校准 `ema_du_ms` / `ema_du4_ms` / `ema_gray_ms`（低温自动降档，无需查表）。
3. **O(1) 差分前 `MOTION` 合并 + 反向速度映射**：`input/vinput.c` 在 `SCROLL 1` 期间以 50 ms 节流上报归一化速度 `VEL <px/s>`；滑得越快合并步长越大（`<300`: `1.0×`、`300..799`: `1.2×`、`800..1199`: `1.5×`、`>=1200`: `max(2.5×, 320 ms)`），直接跳过未消费中间帧的像素转换与差分，抬手瞬间一次 16 灰清理。
4. **`TOUCH` 后 `fast_page` / 点击直通**：`TOUCH` 后 800 ms 翻页与 400 ms 点击绕过 `settle_ms` / `hold_ms` 空等。
5. **NEON 128-bit RGBA 行指纹预跳过缓存（32 KB）**：对不带脏行范围的 `P 0`（如 GLES 帧）未变化行跳过 `rgba_to_y8_opaque` 与 `diff_row_y8`。

## 实测数据汇总

| 测试环境 / 指标 | 基线（`ADAPTIVE 0`） | 自适应 v2（`ADAPTIVE 1`） | 改善 |
|---|---:|---:|---:|
| WSL 离线：交互点击分发延迟（5 次均值） | 200.8 ms | **6.4 ms** | **31.4× 加速** |
| WSL 离线：30 帧快滑全屏差分次数 | 38 次 | **4 次** | **9.5× 削减** |
| WSL 离线：既有 `tests/epd/run.py`（70+ 项） | all passed | **all passed** | **0 回归** |
| ARMv7 QEMU (`pw4-w1`)：plain `P 0` 交互分发（3 轮均值） | 309.0 ms | **28.0 ms** | **11.0× 加速** |
| ARMv7 QEMU (`pw4-w1`)：`hwc_kindle` 脏行 `P 0 800 850` 分发 | 78.0 ms | **10.0 ms** | **7.8× 加速** |
| ARMv7 QEMU (`pw4-w1`)：30 帧快滑 diff CPU（v1 满吞吐 3 轮均值） | 117.8 ms | **17.5 ms** | **6.72× 削减** |
| ARMv7 QEMU (`pw4-w1`)：`veradroid-input` QMP 触摸端到端 | — | `SCROLL 1` → `VEL 1265…` → `SCROLL 0` | **PASS**（0 崩溃） |
| ARMv7 QEMU (`pw4-w1`)：`vdprobe-verify.sh`（运行态） | — | **PASS 27 / WARN 0 / FAIL 0** | **PASS** |

> 口径说明：上述 ≥10× 加速指软件分发与像素差分路径；EPDC 硬件物理波形时长不可由软件压缩 10×，QEMU 亦不模拟物理残影，最终残影与低温观感需在 KPW4 真机做同机 A/B 验收。

## 使用与复现

- 运行时启用：向 `epd.fifo` 发送 `ADAPTIVE 1`（或启动参数 `--adaptive 1`，默认关闭以确保零回归）。
- 查看状态：发送 `STATS` 可见 `adaptive=1 state=<0..4> ema=<du>/<du4>/<gray> adapt_skip=<n> fastpage=<n>`。
- 幂等打补丁（针对上游 VeraDroid 源码根 `<VD_ROOT>`）：
  ```sh
  sh patch/patch-adaptive-epd.sh <VD_ROOT>
  sh patch/patch-adaptive-vinput.sh <VD_ROOT>
  ```
- 交叉编译 armhf 静态二进制与离线单测：
  ```sh
  VD_ROOT=<VD_ROOT> FBINK_DIR=<FBINK_DIR> sh scripts/build-adaptive.sh
  VD_ROOT=<VD_ROOT> FBINK_DIR=<FBINK_DIR> sh tests/test-adaptive-epd.sh
  ```
