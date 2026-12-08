# 微信读书全生命周期引擎 v7：7 项能力、固定 14.80 MB 竞技场与上游幂等补丁

日期：2026-12-08。对应实现：`src/weread-instant/vd_weread_suite.h`、`src/weread-instant/vd_weread_suite.c`、
`patch/patch-weread-suite-v7.sh`、`patch/weread-suite-v7.diff`、`tests/bench-weread-suite.c`、
`tests/verify-weread-suite-invariants.py`、`tests/test-weread-suite-properties.py`。

本文只写实现事实与实测数。表中倍数是**软件分发路径**（全帧 RGBA→Y8 + diff vs O(1) 指针/查表）
的比值，不是端到端体感；物理边界见第 6 节。

## 1. 7 项能力

| # | 能力 | 实现要点 | 软件目标 |
|---|------|----------|----------|
| 1 | 退出书回书架 | 固定 `TAB_SHELF` 槽 O(1) 指针交换 + 异步延迟状态提交 | ≥ 10,000× |
| 2 | 书城纵向滑动 | 零拷贝环形行指针视口 `store_scroll_y` + 速度自适应合并 | ≥ 1,000× |
| 3 | Kindle→Mini 瞬开 | Tier-0 预映射热槽（slot 7）交接；未命中回退 Tier-1 RLE-Y8 + 双 CRC32 原子快照 | ≥ 10,000× |
| 4 | 章节切换 | 32 项 2 的幂哈希 TOC + 前/中/后 3 个相邻章热槽 | ≥ 1,000× |
| 5 | 快翻想法必达 | 单调 `page_epoch` + `IDEA_MUST_COMMIT` 队列；旧页想法拒绝，当前页想法永不丢 | 0 丢失 / 100% 拒绝陈旧 |
| 6 | 清晰度恒常 | 34×46 个 32×32 tile 的 `crisp_dirty_mask` + `du_debt` 状态机；空闲 ≥280 ms 走 REAGL，`du_debt≥8` 且空闲 ≥1200 ms 走 GC16 | REAGL/GC16 必达 |
| 7 | 四 Tab 瞬切 | 发现/书架/书城/我的 4 个固定槽常驻，读书/滑动/预取都不驱逐 | ≥ 1,000× |

所有路径热区零 `malloc/calloc/realloc`；Cortex-A9 上 `IDIV_COUNT == 0`（无硬件除法指令依赖）。

## 2. 固定 14.80 MB、10 槽互不重叠竞技场

帧尺寸 `1072×1448 = 1,552,256 B`（约 1.48 MB），10 槽共 `15,522,560 B = 14.80 MiB`，满足 `≤ 16 MB` 不变量。

| 槽位 | 用途 | 说明 |
|------|------|------|
| 0 | `TAB_DISCOVER` | 发现，永久钉住 |
| 1 | `TAB_SHELF` | 书架，永久钉住；退出书直接指到这里 |
| 2 | `TAB_STORE` | 书城，永久钉住 |
| 3 | `TAB_ME` | 我的，永久钉住 |
| 4/5/6 | 相邻章节缓存 | 前 / 当前 / 后；当前章不被后台预取驱逐 |
| 7/8/9 | 书籍热槽 | slot 7 为 Kindle→Mini 瞬开热槽，其余放热书 |

三组区间 `{0..3}`、`{4..6}`、`{7..9}` 代数上不相交，因此 Tab、章节、书籍操作互相不可能覆盖
对方的快照 —— S1/S5/S6 证明的就是这一点，不依赖 LRU 运气。

## 3. 上游幂等补丁

`patch/patch-weread-suite-v7.sh <VeraDroid 源码根>` 只通过 `patch -p1` 改 `display/epd.c`，
不直接改上游文件；`input/vinput.c` 保持原样。

- **前置依赖**：若目标树还没有 v6 的 `tap_instant_until`，脚本自动先执行
  `patch-weread-ui-instant.sh`（缺失则报错退出）。
- **判重**：目标 `epd.c` 已含 `idea_must_commit` 时打印 `already applied` 并返回 0。
- **注入的四个上行标记**：
  - `IDEA`：置 `idea_must_commit=1`，并在合帧判定中强制 `break`，保证快翻时想法帧不因
    `settle_ms`/运动合并被跳过；计数 `n_idea_commit`。
  - `EXITBOOK`：刷新 `last_input_ms`，开 350 ms 瞬时窗 + `SCROLL_NOFLASH_MS` 免闪窗，跳过 settle。
  - `TAB `：四 Tab 切换同样走瞬时/免闪快通道。
  - `CHAP `：章节切换同样走瞬时/免闪快通道；三者共计数 `n_tab_fast`。
- 合帧条件新增 `|| idea_must_commit`，命中后清零，避免永久不合并。

补丁可重复执行且第二次为字节级无变化（S10/SP9 覆盖）。

## 4. 基准方法与结果

基准 `tests/bench-weread-suite.c`：1072×1448，每项操作 50,000 次；基准分母为 5 次全帧
RGBA→Y8 + 全帧 diff 的平均值。x86-64 用 `gcc -O2 -std=c99` 编译；ARMv7 交叉编译产物推到
QEMU `pw4-w1`（端口 2231，Linux 4.1.15 armv7l 容器）运行。两者每轮都打印
`BENCH_WEREAD_SUITE_V7_OK`，退出码 0。

### 4.1 WSL x86-64 三轮

| 轮次 | baseline ms | book_exit ns / × | store_scroll ns / × | kindle_launch ns / × | chapter_switch ns / × | tab_switch ns / × |
|------|-------------|------------------|---------------------|----------------------|-----------------------|-------------------|
| 1 | 2.150 | 8.83 / 243,578.2 | 8.67 / 247,863.0 | 4.43 / 485,446.9 | 7.24 / 296,760.0 | 2.37 / 907,509.2 |
| 2 | 1.926 | 8.82 / 218,288.9 | 8.42 / 228,875.5 | 3.05 / 632,514.6 | 7.24 / 266,136.6 | 2.21 / 871,809.8 |
| 3 | 1.952 | 9.54 / 204,584.0 | 8.62 / 226,513.8 | 3.23 / 604,926.9 | 8.29 / 235,546.1 | 2.80 / 698,092.4 |

三轮均为 `ideas_committed=999 ideas_stale_rejected=999`、`crisp_reagl=1 crisp_gc16=1 du_debt=0`、
`arena_mb=14.80`。

### 4.2 ARMv7-A QEMU `pw4-w1` 三轮

| 轮次 | baseline ms | book_exit ns / × | store_scroll ns / × | kindle_launch ns / × | chapter_switch ns / × | tab_switch ns / × |
|------|-------------|------------------|---------------------|----------------------|-----------------------|-------------------|
| 1 | 18.356 | 69.37 / 264,625.7 | 203.87 / 90,040.2 | 76.53 / 239,845.8 | 379.71 / 48,343.1 | 65.13 / 281,853.8 |
| 2 | 18.187 | 68.09 / 267,120.4 | 198.20 / 91,762.5 | 77.54 / 234,554.2 | 362.32 / 50,196.9 | 63.92 / 284,532.7 |
| 3 | 18.180 | 67.63 / 268,799.4 | 195.58 / 92,953.3 | 74.49 / 244,046.0 | 369.26 / 49,233.1 | 66.09 / 275,062.6 |

三轮均为 `ideas_committed=999 ideas_stale_rejected=999`、`crisp_reagl=1 crisp_gc16=1 du_debt=0`、
`arena_mb=14.80`；设备 `dmesg` 中 SIGILL/SIGSEGV 计数为 **0**。

**读法**：ARM 上分母随 QEMU 模拟的访存变慢（18.2–18.4 ms），分子里的 O(1) 路径也受内存带宽影响，
因此倍率低于 x86，但仍分别高出目标 4.8–26.9 倍。这是软件路径的相对比值，不等于真机端到端。

## 5. 形式化证明与属性测试

- `tests/verify-weread-suite-invariants.py`：**S1–S10 全部 PROVED，`fails=0`**，并复现 5 个
  pre-fix 反例（S1 共享 LRU 驱逐书架快照、S2 无符号滚动下溢、S3 无版本号异步想法串页/丢帧、
  S4 仅 DU 快路径留下永久抖动残影、S6 无保护章缓存驱逐当前章）。
- `tests/test-weread-suite-properties.py`：**SP1–SP14 全部 PASS，`fails=0`**，用 ctypes 直接加载
  编译后的 `vd_weread_suite.c`，覆盖 5,000 次四 Tab/退书、5,000 次对抗滚动、2,000 次瞬开交接、
  3,000 次冲突章节操作、2,000 次快翻想法、清晰度时序、补丁 `sh -n`/`diff` 接线以及上游
  `display/epd.c`、`input/vinput.c` 保持原样。

## 6. 硬件 vs 软件边界（诚实声明）

- 上表几万到几十万倍是**软件分发路径**：把“全帧 RGBA→Y8 + 全帧 diff”换成“O(1) 指针交换 /
  查表 / 行指针视口”的耗时比，不包含 Android 应用层、WeRead 网络请求、Activity/Fragment 生命周期、
  Skia/SurfaceFlinger/HWC，也不包含 EPDC 波形。
- 物理 KPW4 EPDC LUT 固定：**DU ≈ 177 ms（约 5.6 fps）、DU4 ≈ 272 ms（约 3.7 fps）、
  GC16/REAGL ≈ 300–450 ms**。软件再快也只能尽快把帧交给波形，无法缩短波形本身。
- 因此正确表述是：**软件分发路径达到 >1,000× / >10,000×；真机首屏可见时间仍受 DU/DU4
  波形与 Android/WeRead 网络、Activity 加载约束，物理下限约 177–272 ms。** 本引擎的价值是
  把“排队、合并、找快照、丢想法、残影”这些软件可消除的等待压到接近零，而不是让面板刷新变快。
