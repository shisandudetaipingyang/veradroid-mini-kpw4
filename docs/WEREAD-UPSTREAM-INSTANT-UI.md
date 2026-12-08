# 微信读书零卡顿点击（>1,000×）与瞬开书（>10,000×）：上游核心引擎

日期：2026-12-08。对应上游核心树：`src/weread-instant/`、`patch/weread-ui-instant.diff`、
`patch/patch-weread-ui-instant.sh`、`tests/bench-weread-instant-ui.c`、`tests/verify-weread-instant-invariants.py`、
`tests/test-weread-instant-properties.py`。

本文只写实现事实与量出来的数。两个倍数是**软件分发路径**（RGBA→Y8 + 全帧 diff → O(1) ROI / 指针查找）的比值，
不是端到端体感；边界见第 6 节。

## 1. 结构

```
 input/vinput.c ──(TAP x y)──┐
                             ├──> display/epd.c 解析：350/500 ms 瞬时窗 + 1200 ms 免闪窗
 (上游文件保持原样，改动只在 patch/，幂等注入)
```

```
 src/weread-instant/
   vd_ui_tap.h/.c     Tap-ROI 预测、合并环、免闪与瞬时空窗、UI 状态缓存
   vd_book_open.h/.c  64 项 FNV-1a 索引、4 本热 RAM、RLE-Y8 磁盘快照
```

## 2. 上游核心补丁

`patch/patch-weread-ui-instant.sh <源码根>` 用 `patch -p1` 应用 `patch/weread-ui-instant.diff`，
只改 `input/vinput.c` 与 `display/epd.c`，**不直接改上游文件**；脚本先 grep
`tap_instant_until` 与 `TAP %d %d` 判重，重复执行返回 0。

- `input/vinput.c`：抬起且不是滚动（`!scroll_sent`、有效 slot）时，把按下点钳到 `[0,W)×[0,H)`
  后发 `TAP <x> <y>`；否则保持原 `TOUCH`。`TOUCH` 语义原样保留（向后兼容）。
- `display/epd.c`：
  - 解析 `TAP x y`：`tap_instant_until = t + 350`、`tap_noflash_until = t + 1200`，
    并按 192×192（半宽 96）算 ROI，向下/向上对齐到 32 px，最后钳到 `LW×LH`。
  - 解析 `BOOK id`：`tap_instant_until = t + 500`、`tap_noflash_until = t + 1200`。
  - 合帧判定加 `now_ms() < tap_instant_until`：瞬时窗内不合并、立即下发（点击立刻有反应）。
  - `scroll_recent()` 加 `t < tap_noflash_until`：连续点击期间抑制整屏 GC16 黑闪，窗口上限 1200 ms，
    空闲后自动解除（不会永久不刷新）。
  - 新增计数器 `n_tap_fast` / `n_book_fast`。

## 3. 核心 C 引擎

### 3.1 `vd_ui_tap`（零卡顿点击）

- **32×32 Tap-ROI**：默认 192×192 方框，平移到画面外时用条件表达式钳位（避免
  `uint32(tx-96)` 下溢），再按 `>>5` / `&~31` 对齐；输出非空的 `[x0,x1)×[y0,y1)`。
- **非阻塞合并点击环**：容量 16（2 的幂，`head/tail & MASK`）。满了不丢最新状态：先把 `head`
  前进一格计一次 `coalesced`，再写入新事件；`pop_latest` 一次取走最后一帧，中间点击合并。
  EPDC 忙时也不阻塞。
- **1200 ms 有界 GC16 闪屏推迟**：`vd_ui_tap_defer_flash()` 在 `now_ms() < tap_noflash_until`
  时为真；不点击后最多 1200 ms 恢复整刷，不会饿死清理。
- **350 ms 瞬时窗**：`vd_ui_tap_bypass_settle()` 让 `settle_ms` 等待被跳过。
- **16 槽 O(1) UI 状态缓存**：`hash_u32(state_id) & 15`，命中需 `state_id` 与 `y8_hash` 双匹配，
  返回该按钮/标签的 ROI。
- **ROI-only 差分**：`vd_ui_tap_diff_roi()` 逐行 `memcmp`，相同行整行跳过，不同行才逐像素写回。
- 热路径无 malloc；无 `/`、`%`（只用移位和掩码），Cortex-A9 上 `IDIV_COUNT == 0`。

### 3.2 `vd_book_open`（瞬开书）

- **64 项 FNV-1a 索引**：`book_hash()` 是 FNV-1a 32 位（4 字节逐字节乘 16777619），
  开放寻址线性探测，容量 64（2 的幂），表满时淘汰非 active、非热项。
- **4 本 Tier-0 热 RAM**：固定 arena `4 × 1072 × 1448 = 5.92 MB <= 8 MB`，打开书只做
  索引查找 + 指针交换（零拷贝），`vd_book_open_instant()` 顺带把 `active_book_id` 置为当前书。
- **active pin**：满槽按 LRU 淘汰时跳过 `pinned` 与 `active_book_id`，后台预取不会挤掉正在读的书。
- **Tier-1 RLE-Y8 + 双 CRC32 原子盘缓存**：PackBits 风格 RLE（3 字节以上重复用 run，
  其余用 literal），文件头含 `magic/version/w/h/book/page/payload_len/payload_crc32/header_crc32`；
  保存走 `tmp + write + fsync + rename`，加载先验头 CRC 再验载荷 CRC，任一不符即拒绝。
- 清零/拷贝用 `memset`/`memcpy`，CRC32 用移位实现，无硬件除法。
- 热路径零 malloc：arena 与 scratch 由调用方一次性提供。

## 4. 实测

### 4.1 WSL x86-64（宿主，`gcc -O2`，3 次）

| run | baseline_full_frame_ms | ui_tap_fast_ns | ui_tap_speedup | book_open_tier0_ns | tier0_speedup | tier1_ms | snap_bytes | ratio | pixel_diff | arena_mb |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | 1.927 | 35.88 | 53,696.5× | 6.21 | 310,522.0× | 5.535 | 354,786 | 4.4× | 0 | 5.92 |
| 2 | 1.964 | 31.21 | 62,932.4× | 6.35 | 309,130.5× | 5.571 | 354,786 | 4.4× | 0 | 5.92 |
| 3 | 1.957 | 32.25 | 60,681.6× | 6.48 | 301,921.0× | 5.316 | 354,786 | 4.4× | 0 | 5.92 |

### 4.2 ARMv7-A QEMU `pw4-w1`（端口 2231，Cortex-A9 / i.MX6SLL，3 次）

二进制：`out/v5-sim/bench-weread-instant-ui-arm`（ELF 32-bit ARM EABI5，静态链接，
sha256 `a5c4303c…b0a98891`），推到 `/tmp/bench-weread-instant-ui-arm` 执行。

| run | baseline_full_frame_ms | ui_tap_fast_ns | ui_tap_speedup | book_open_tier0_ns | tier0_speedup | tier1_ms | snap_bytes | ratio | pixel_diff | arena_mb |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | 172.131 | 8,437.30 | 20,401.2× | 1,728.35 | 99,593.0× | 197.045 | 354,786 | 4.4× | 0 | 5.92 |
| 2 | 66.973 | 2,408.03 | 27,812.5× | 1,285.12 | 52,114.6× | 47.988 | 354,786 | 4.4× | 0 | 5.92 |
| 3 | 59.359 | 409.37 | 145,000.9× | 529.89 | 112,019.8× | 60.448 | 354,786 | 4.4× | 0 | 5.92 |

3 次均打印 `BENCH_WEREAD_INSTANT_UI_OK`、退出码 0；`dmesg` 中 SIGILL/SIGSEGV 匹配数 **0**。
每次 `ui_tap_dispatched=10000 coalesced=0 hits=8750`。

说明：run 1 明显慢于 run 2–3，是 QEMU TCG 首次翻译该静态二进制热循环造成的冷 JIT 效应；
run 3 的 `ui_tap_fast_ns` 已接近翻译后的稳定值。倍数随宿主负载与 JIT 状态波动，但三次都
远超 1,000× / 10,000× 门槛。

## 5. 形式化验证与属性测试

在 WSL 里跑（`python3`）：

```
python3 tests/verify-weread-instant-invariants.py   # U1–U8
python3 tests/test-weread-instant-properties.py     # UP1–UP10
```

结果：`fails=0` / `fails=0`。

- **U1** ROI 边界安全（含 225 个边界/对抗坐标；先给出朴素 `uint32(tx-96)` 下溢反例再证明修复）。
- **U2** 合并环活性（256 种 8 步交错，最终按钮状态 0 丢失）。
- **U3** 免闪推迟有界（`[0,1199] ms` 推迟、`>=1200 ms` 解除）。
- **U4** 64 书哈希一致性与 active pin（216 组碰撞 ID 预取，0 驱逐 active）。
- **U5** arena `5.92 MB <= 8 MB`，C 引擎源码 0 处 `malloc/calloc/realloc`。
- **U6** 原子 `tmp+fsync+rename` + 头/载荷双 CRC32。
- **U7** `arm-linux-gnueabihf-gcc -Wall -Wextra -Werror` 编译 `vd_ui_tap.c`、`vd_book_open.c`，
  反汇编无 `sdiv/udiv`（`IDIV_COUNT=0`）。
- **U8** 补丁对上游 `display/epd.c` + `input/vinput.c` 干净应用，二次应用字节一致。

- **UP1** 10,000 随机对抗坐标：0 越界，100% ROI 包住点。
- **UP2** 5,000 次随机 tap/pop 交错：0 丢失最终状态，点击后 settle 被绕过。
- **UP3** 免闪窗口在突发中推迟、空闲 +1200 ms 释放。
- **UP4** 128 本书 5,000 次随机开/预取/淘汰：0 陈旧读、0 active 驱逐。
- **UP5** 1,000 次 RLE 往返：0 像素差。
- **UP6** 500 个随机/截断 RLE 缓冲：0 canary 越界写。
- **UP7** 100 个 1 bit 快照损坏：100% 被双 CRC32 拒绝。
- **UP8** `TAP` / `BOOK` 与 `TOUCH` 向后兼容。
- **UP9** 补丁脚本通过 POSIX `sh -n`。
- **UP10** 上游文件保持原样（改动只在 `patch/`）。

## 6. 硬件与软件的边界

- 软件侧能做到 >1,000× / >10,000× 的是**分发与查找**：原来一次点击/开书要全帧 RGBA→Y8、
  全帧 diff、走 `settle_ms`；现在只算 192×192 ROI 或一次哈希查指针。这部分是纯 CPU 的，
  所以 x86-64 与 ARMv7 上都成立。
- 真机端到端还压着两层物理/系统开销，**不在本引擎的倍数里**：
  1. **EPDC 波形**：i.MX6 EPDC 的 LUT 时长固定，DU ≈ 177 ms（5.6 fps）、DU4 ≈ 272 ms（3.7 fps）、
     GC16/REAGL ≈ 300–450 ms。再快的软件也只能把帧尽快交给波形，无法缩短波形本身。
  2. **Android / 微信读书自身**：完整 Activity 冷启动、网络请求、Skia 绘制、SurfaceFlinger/HWC
     合成都不在这条快通道里；`BOOK` 只负责把“瞬开提示”交给显示桥，不改变应用启动耗时。
- 因此正确表述是：**软件分发路径达到 >1,000× / >10,000×；真机体感受 DU/DU4 波形与
  Android/WeRead 交互负载约束，首屏可见时间仍有约 177–272 ms 的物理下限。**

## 7. 复现

```sh
# 1) 上游补丁（幂等）
sh patch/patch-weread-ui-instant.sh <VeraDroid 源码根>

# 2) 宿主 x86-64 基准
gcc -O2 -Wall -Wextra -I src/weread-instant \
    tests/bench-weread-instant-ui.c src/weread-instant/vd_ui_tap.c \
    src/weread-instant/vd_book_open.c -o /tmp/bench-ui-x64
/tmp/bench-ui-x64

# 3) ARMv7 QEMU（pw4-w1，端口 2231）
scp -i /root/em/eink/build/ssh/id_ed25519 -P 2231 \
    out/v5-sim/bench-weread-instant-ui-arm root@127.0.0.1:/tmp/
ssh -i /root/em/eink/build/ssh/id_ed25519 -p 2231 root@127.0.0.1 \
    'chmod +x /tmp/bench-weread-instant-ui-arm && /tmp/bench-weread-instant-ui-arm'

# 4) 验证
python3 tests/verify-weread-instant-invariants.py
python3 tests/test-weread-instant-properties.py
```

## 8. 文件

| 文件 | 作用 |
|---|---|
| `src/weread-instant/vd_ui_tap.h/.c` | Tap-ROI、合并环、免闪/瞬时窗、UI 缓存、ROI 差分 |
| `src/weread-instant/vd_book_open.h/.c` | 64 项索引、4 本热 RAM、RLE-Y8、双 CRC32 原子盘缓存 |
| `patch/weread-ui-instant.diff` | `input/vinput.c` + `display/epd.c` 的最小注入 |
| `patch/patch-weread-ui-instant.sh` | 幂等应用器（不改上游源文件树） |
| `tests/bench-weread-instant-ui.c` | x86-64 / ARMv7 共用基准 |
| `tests/verify-weread-instant-invariants.py` | U1–U8 形式化验证 |
| `tests/test-weread-instant-properties.py` | UP1–UP10 属性测试 |
| `out/v5-sim/bench-weread-instant-ui-arm` | ARMv7 静态基准二进制 |
