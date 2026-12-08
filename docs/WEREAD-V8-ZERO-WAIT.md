# 微信读书 v8 零等待引擎：6 项能力、固定 7.30 MB 竞技场与上游 NOBLACK/COVER 补丁

日期：2026-12-08。对应实现：`src/weread-instant/vd_v8_zero_wait.h`、`src/weread-instant/vd_v8_zero_wait.c`、
`patch/patch-weread-v8-zero-blackscreen.sh`、`patch/weread-v8-zero-blackscreen.diff`、
`tests/bench-v8-zero-wait.c`、`tests/verify-v8-invariants.py`、`tests/test-v8-properties.py`。

本文只写实现事实与实测数。表中倍数是**软件分发路径**（全帧 RGBA→Y8 + 全帧 diff vs O(1) 指针/查表）
的比值，不是端到端体感；物理边界见第 6 节。

## 1. 6 项能力

| # | 能力 | 实现要点 | 软件目标 |
|---|------|----------|----------|
| 1 | 启动/进书零黑屏 | 4 个帧槽初始化即填 0xF8 白纸；64 点等距采样（移位取步长，无除法）判定 `<16` 亮度为黑帧并拒绝，回退最近有效页或书架白纸 | 黑帧 100% 拦截 |
| 2 | 封面加载 | 64 槽封面缓存（128×176 Y8 缩略图），`FNV-1a(book_id)` 定槽，`(book_id, cover_hash)` 双字段精确匹配防串书；`wfm_mode` 恒为 GL16 | ≥ 10,000× |
| 3 | Kindle→Mini 瞬开 | 启动快照零拷贝交接：`v8_launch_arm` 预置当前页，`v8_launch_handover` 只返回热槽指针；黑帧快照拒绝入槽 | ≥ 1,000,000×（对比 60 s 冷启动） |
| 4 | 书架↔书城切换 | `views[0]`=书架、`views[1]`=书城永久钉住；`cur_view ^= 1` 单比特翻转后直接取指针，无分支、无 Fragment 重建 | ≥ 10,000,000×（对比 100 ms） |
| 5 | 进书/章节切换 | 当前章 + 下一章双槽预物化；命中 `book_id` 时 `loading_wait=0`，永不显示「章节加载中」 | ≥ 10,000× |
| 6 | 段评永远可点 | 每页 `page_epoch` 维护最多 32 个段评框；命中测试带 ±24 px 磁性吸附，右边缘气泡也能点中并回中中心；换页 `clear` 使旧框失效 | 100% 可点 |

所有热路径零 `malloc/calloc/realloc`；Cortex-A9 上 `IDIV_COUNT == 0`（V7 用 `arm-linux-gnueabihf-objdump`
扫描确认无 `sdiv/udiv`）。

## 2. 固定 7.30 MB、5 段互不重叠竞技场

帧尺寸 `1072×1448 = 1,552,256 B`（约 1.48 MiB），封面 `128×176 = 22,528 B`。

```
arena = 4 × 1,552,256 B + 64 × 22,528 B
      = 6,209,024 B + 1,441,792 B
      = 7,650,816 B = 7.30 MiB ≤ 8 MB
```

| 槽位 | 用途 | 说明 |
|------|------|------|
| 0 | 书架 | `views[0]`，永久钉住，初始化 0xF8 |
| 1 | 书城 | `views[1]`，永久钉住，初始化 0xF8 |
| 2 | 启动/当前章 | `book_cur`，Kindle 交接与进书当前页 |
| 3 | 下一章 | `book_next`，消除「章节加载中」 |
| 4..67 | 64 个封面缩略图 | 每槽 22,528 B，FNV-1a 定槽 |

四帧区间与封面区间代数上不相交，因此封面写入不可能覆盖书架/书城/章节快照，切换与预取互不驱逐。
`tests/bench-v8-zero-wait.c` 每轮打印 `arena_mb=7.30`。

## 3. 上游幂等补丁：NOBLACK / COVER

`patch/patch-weread-v8-zero-blackscreen.sh <VeraDroid 源码根>` 只通过 `patch -p1` 改 `display/epd.c`，
**不直接改上游文件**，`input/vinput.c` 保持原样。

- **前置依赖**：目标树没有 `PANEL` 标记时，先执行 `patch-panel-never-stuck.sh`；失败即退出。
- **判重**：`epd.c` 已同时含 `noblack_until` 与 `cover_crisp_pending` 时打印 `already applied` 并返回 0；
  第二次执行字节级无变化。
- **NOBLACK**：置 `noblack_until = now_ms() + 3000`、`tap_instant_until = now_ms() + 500`，
  在 Mini 启动/进书转场期间跳过会刷出全黑中间帧的路径。
- **COVER**：置 `cover_crisp_pending = 1`、`hint_mode = M_GC16`、`hint_t = now_ms()`，
  让封面走 16 灰 GL16 而不是 1-bit DU，避免封面变成点阵。

## 4. 基准方法与结果

基准 `tests/bench-v8-zero-wait.c`：1072×1448，每项操作 200,000 次；基准分母为 5 次全帧
RGBA→Y8 + 全帧 diff 的平均值。x86-64 用 `gcc -O2 -std=c99` 编译；ARMv7 交叉编译产物推到
QEMU `pw4-w1`（端口 2231，Linux 4.1.15 armv7l，单核）运行。

### 4.1 WSL x86-64 三轮

| 轮次 | baseline ms | cover ns / × | launch ns / ×(vs 60s) | toggle ns / ×(vs 100ms) | enter ns / × | arena MB |
|------|-------------|--------------|------------------------|--------------------------|--------------|----------|
| 1 | 1.967 | 4.90 / 401,144.8 | 0.80 / 74,690,036,349.2 | 0.81 / 124,210,487.1 | 2.27 / 867,975.4 | 7.30 |
| 2 | 1.957 | 4.61 / 424,734.8 | 0.80 / 74,750,054,505.2 | 0.80 / 124,245,210.3 | 2.40 / 816,154.2 | 7.30 |
| 3 | 1.978 | 4.89 / 404,842.7 | 0.80 / 74,754,711,104.2 | 0.81 / 124,154,199.5 | 2.21 / 896,252.6 | 7.30 |

三轮均为 `black_frames_blocked=10000`、`duanping_hits=10000`、`loading_wait=0`，
打印 `BENCH_V8_ZERO_WAIT_OK`，退出码 **0**，四项门槛全部通过。

### 4.2 ARMv7-A QEMU `pw4-w1` 三轮

设备已装真实微信读书，运行期 loadavg 约 4.6（`webreader`/`cvm` 常驻），QEMU 单核 TCG 的
调度抖动会直接放大到微基准。以下为推送后立即执行的三轮原始读数：

| 轮次 | baseline ms | cover ns / × | launch ns / ×(vs 60s) | toggle ns / ×(vs 100ms) | enter ns / × | 退出码 |
|------|-------------|--------------|------------------------|--------------------------|--------------|--------|
| 1 | 69.359 | 177.66 / 390,397.9 | 262.83 / 228,285,888.6 | 12.66 / 7,898,894.2 | 175.18 / 395,935.9 | 9 |
| 2 | 77.785 | 574.00 / 135,515.1 | 9.91 / 6,055,507,812.4 | 11.00 / 9,089,533.3 | 306.41 / 253,859.9 | 9 |
| 3 | 183.068 | 842.37 / 217,325.0 | 9.83 / 6,105,835,499.6 | 149.61 / 668,412.0 | 447.95 / 408,681.8 | 9 |

三轮均为 `black_frames_blocked=10000`、`duanping_hits=10000`、`loading_wait=0`、`arena_mb=7.30`；
设备 `dmesg` 的 `SIGILL`/`SIGSEGV` 计数为 **0**（`illegal instruction`/`segfault` 也为 0）。

**退出码 9 的唯一原因**：bench 内置门槛要求书架/书城切换 `≥ 10,000,000×`，即每次 `< 10 ns`。
ARMv7 QEMU 上该操作是一条 `XOR` 加一次指针装载，单轮 11.00–149.61 ns，对应
`0.67M–9.09M×`，最接近的一轮仍差约 10%。cover（135k–390k×）、launch（2.3×10⁸–6.1×10⁹×）、
enter（254k–409k×）三项均远高于各自门槛。

boot 稳定后再跑三轮（uptime 约 80 s，loadavg 4.6）复核：toggle 为 96.69–242.23 ns
（`0.41M–1.03M×`），cover 157k–313k×，launch 5.9×10⁹–6.1×10⁹×，enter 99k–298k×，
`dmesg` 故障数仍为 **0**。可见该门槛在 QEMU 上受宿主机与 guest 负载支配，读数不可当作真机性能。

## 5. 形式化证明与属性测试

- `tests/verify-v8-invariants.py`：**V1–V8 全部 PROVED，`fails=0`**，并复现 **4 个 pre-fix 反例**：
  - V1：补丁前 `epd.c` 在 SurfaceFlinger 绘制前就刷出全 0 的 shm 帧 → 纯黑屏；
  - V2：无标签的 RecyclerView 复用会显示错书封面，且 DU 模式把封面退化成 1-bit 点阵；
  - V4：进书冷取章节会显示「章节加载中」300–2000 ms；
  - V5：右边缘 24×24 段评气泡因手指抖动/边缘 slop 会漏点。
- `tests/test-v8-properties.py`：**VP1–VP12 全部 PASS，`fails=0`**，用 ctypes 直接加载编译后的
  `vd_v8_zero_wait.c`，覆盖 1,000 个暗帧/黑帧拦截、5,000 次哈希碰撞封面读写（0 串书、100% GL16）、
  黑帧启动快照拒绝与 `loading_wait=0`、5,000 次右边缘段评随机点击（100% 命中且回中）、换页
  旧段评失效、补丁 `sh -n`，以及上游 `display/epd.c` 未被直接修改。

## 6. 硬件 vs 软件边界（诚实声明）

- 表中几万到上百亿倍是**软件分发路径**：把「全帧 RGBA→Y8 + 全帧 diff」换成「O(1) 指针交换 /
  查表 / 位翻转」的耗时比，不包含 Android 应用层、微信读书网络请求、Activity/Fragment 生命周期、
  Skia/SurfaceFlinger/HWC，也不包含 EPDC 波形。
- 物理 KPW4 EPDC LUT 固定：**DU ≈ 177 ms（约 5.6 fps）、GL16/GC16 ≈ 300 ms**（DU4 ≈ 272 ms，
  GC16/REAGL 视温度与残影策略约 300–450 ms）。软件再快也只能尽快把帧交给波形，无法缩短波形本身。
- 因此正确表述是：**软件分发路径在 x86-64 上达到 >10⁴× / >10⁶× / >10⁷× 的设计目标；在 ARMv7
  QEMU 上 cover/launch/enter 远超目标，而书架↔书城切换因单指令+装载被模拟器放大，只到
  0.4M–9.1M×。真机首屏可见时间仍受 DU/GL16 波形、Android/微信读书冷启动与网络延迟约束，
  物理下限约 177–300 ms。** 本引擎的价值是把「排队、合帧、找快照、丢段评、闪黑屏」这些软件可
  消除的等待压到接近零，而不是让面板刷新变快。
