# 微信读书原生预渲染页缓存架构（v5.0）

> **状态说明**：v5.0 是参考实现与离线验证，`src/weread-arch/` 尚未接入现网 overlay 安装包；现网安装包仍运行 Android 7.1 容器 + VeraDroid 显示桥。本文所有加速倍数均指**软件分发路径**，不包含 EPDC 物理波形时间，详见第 4 节。

## 1. 旧架构：本地 Android 渲染栈

KPW4 的既有路径把微信读书完整跑在本地 Android 7.1 容器里：

```text
WeRead (Java/Flutter) → ART/JIT → Skia 光栅化
      → SurfaceFlinger / hwc_kindle 合成
      → RGBA 共享内存
      → veradroid-epd：RGBA→Y8 + 行差分
      → MXCFB ioctl → i.MX6 EPDC 波形 → 墨水屏
```

这条路径的固定成本来自四层运行时（ART、Skia、SurfaceFlinger、HWC）和约 490 MB 的容器常驻内存（`MemTotal = 502,340 kB`，长期处在 OOM 边缘）。在单核 Cortex-A9 @ 996 MHz、无硬件整数除法（`sdiv`/`udiv`）的 KPW4 上，仅“RGBA→Y8 + 逐行差分”就要约 **2.05 ms**，再叠加 Android 合成、桥接进程与 EPDC 等待。冷启动需要拉起 Zygote/ART/系统服务与微信读书，实测约 **90 s 量级**（随固件与 AOT 状态波动）。

从内容形态看，翻页本质上是“整页位图替换 + 少量局部覆盖（划线、想法、菜单）”。通用 Android 渲染栈每次都要重新光栅化并全屏搬运，和这个形态并不匹配。

## 2. 新架构：8 槽预渲染环形页缓存 + 32×32 脏块位图

v5.0 把翻页热路径从 Android 渲染栈中剥离（“Zero-Android”指这条热路径不依赖 ART/Skia/SurfaceFlinger/HWC），改为**预光栅化页缓存 + 局部脏块更新**：

```text
原生渲染器 / 宿主预取
      │  wf_prefetch_put(page_id, Y8, wfm_hint)
      ▼
┌──────────────────────────────────────────────┐
│ 8 槽环形缓存（单块连续 arena）                │
│  prev-1 │ cur │ next+1 … next+6              │
│  每槽：page_id / valid / wfm_hint / Y8 指针   │
└──────────────────────────────────────────────┘
      │  wf_turn_page(delta) / wf_jump_page(id)
      │  slot = page_id & 7（无除法）
      ▼
返回 Y8 指针 + 波形建议（DU4 文本 / GL16 图片）
      │
      ├─ 划线/想法/菜单：wf_mark_dirty(x0,y0,x1,y1)
      │    32×32 tile 位图，wf_flush_dirty() 求最小包围盒
      │    → 只刷新脏块，不做全屏差分
      ▼
MXCFB ioctl → EPDC 波形
```

### 2.1 页缓存

- **8 槽固定窗口**：`prev-1`、`cur`、`next+1 … next+6`，覆盖常规前后翻页与短距离跳转。
- **O(1) 定位**：槽位用 `page_id & (WF_SLOTS-1)`（8 槽、2 的幂），不产生任何 `sdiv`/`udiv`；ARMv7 编译产物 `IDIV_COUNT=0`。
- **单次分配**：所有页缓冲来自一块 `calloc` arena，`wf_memory_bytes()` 可直接报告总占用。
- **KPW4 分辨率**：1072×1448、Y8（1 B/px）下，`8 × 1072 × 1448 = 11.84 MiB`，满足 `≤ 16 MB` 的硬约束。
- **波形提示**：每页带 `wfm_hint`，文本页建议 `WFM_DU4`，图片/复杂页由上层改成 `GL16`/`REAGL`；`flash_every` 每 N 次翻页强制一次 `GC16` 清残影（基准用 8）。
- **失效安全**：`wf_invalidate_all()` 在字号、主题、排版变化时整体失效，避免返回旧排版。
- **活动页保护（I12）**：`page_id` 与槽位是取模别名关系；预取一个远页时，如果目标槽正存放 `cur_page_id`，`wf_prefetch_put()` **拒绝这次覆盖并返回 0**。宁可少缓存一页，也不让当前页被换出。取页缺失时 `wf_*_page()` 返回 `NULL`，由上层重新预取，不会返回陈旧内容。

### 2.2 脏块引擎

- 全屏按 **32×32 像素**切 tile；KPW4 下为 `34 × 46 = 1564` 个 tile，位图固定 **96 个 `uint32_t`（3072 bit）**，可覆盖到 1600×1920。
- `wf_mark_dirty()` 只置位相交 tile，复杂度 O(命中 tile 数)，不做像素比较。
- `wf_flush_dirty()` 扫描位图求最小包围盒，随后**原子清空**脏位图并返回矩形；上层只把这个矩形交给 `veradroid-epd`。
- 整页翻页会清空子页脏位图，避免旧划线遮住新页。

## 3. 实测数据

测试环境：WSL x86-64、GCC 11、`-O2`；输入分辨率 1072×1448。数据来自 `tests/bench-weread-arch.c`，可用第 5 节命令复现。

| 指标 | 旧路径基线 | 新架构 | 说明 |
|---|---:|---:|---|
| 页缓存常驻内存 | ~490 MB（Android 容器） | **11.84 MB** | 8 槽 Y8 arena，硬上限 16 MB |
| 软件翻页分发 | **2.05 ms** | **6.21 ns** | 基线=RGBA→Y8+逐行差分；新=O(1) 指针查找 |
| 软件路径加速 | 1× | **≈329,810×** | 2.05 ms ÷ 6.21 ns；100 万次翻页均值 |
| 32×32 脏块划线刷新 | 全屏行差分 | **1.83 µs** | 120,400→920,440 矩形，含位图扫描与清空 |
| ARMv7 整数除法 | — | **IDIV_COUNT=0** | 槽位/tile 全部用位运算 |
| 冷启动 | ~90 s 量级 | 不适用 | 引擎初始化仅为分配 + 清零，无 Android 启动链 |

> 口径说明：2.05 ms 的基线只统计 `RGBA→Y8 + diff` 这一段，**不包含** Android/Skia/SurfaceFlinger/HWC 合成，也不包含 EPDC 等待与波形。因此 329,810× 是“软件分发路径”的比值，不是端到端翻页的比值。

## 4. EPDC 物理波形上限（必须诚实标注）

KPW4 的 i.MX6 EPDC 波形时长由面板与 LUT 固定，软件无法压缩：

| 波形 | 典型时长 | 等效帧率 | 用途 |
|---|---:|---:|---|
| `WFM_DU` | **~177 ms** | ~5.6 fps | 单色快速翻页，残影较多 |
| `WFM_DU4` | **~272 ms** | ~3.7 fps | 4 级灰文本快刷，残影与黑度折中 |
| `WFM_GC16` / `WFM_REAGL` | ~300–450 ms | ~2.2–3.3 fps | 全灰阶清理/高质量刷新 |

所以：

```text
端到端翻页时间 ≈ 软件分发（6.21 ns）+ 排队/合并 + EPDC 波形（≥177 ms 或 ≥272 ms）
```

**6.21 ns 的 O(1) 查找不会让面板变快。** 即使软件路径为零，DU 翻页的物理下限仍是约 177 ms，DU4 约 272 ms。v5.0 的收益是去掉 Android 渲染栈的重复光栅化、全屏差分与 490 MB 容器开销，而不是突破面板物理极限。若要接近“即时翻页”，只能依赖预渲染 + 局部刷新 + 波形预算调度（v4.6 的 Adaptive Refresh），不能宣称 15 fps 连续刷新。

## 5. 形式化验证与复现

### 5.1 不变量（`tests/verify-invariants.py`）

| 编号 | 内容 | 结果 |
|---|---|---|
| I12 | 8 槽环形缓存一致性；预取不得换出 `cur_page_id` | 未保护版本可复现“`put 0, jump 0, put 8` 换出当前页”；保护后 125 条 3 步轨迹 0 反例 |
| I13 | 32×32 脏块位图必须包住所有标记矩形，flush 后原子清零 | 边界/内部矩形全部通过 |
| I14 | 引擎 RAM ≤ 16 MB；ARMv7 目标文件 `IDIV_COUNT=0` | 11.84 MB，`IDIV_COUNT=0` |

### 5.2 属性测试（`tests/test-properties.py`）

| 编号 | 内容 | 规模 |
|---|---|---|
| P17 | 随机缓存操作不换出活动页、不产生陈旧命中 | 5,000 次 |
| P18 | 随机多矩形脏块包围盒 + 重复 flush 幂等 | 2,000 次 |
| P19 | `flash_every=8` 的 GC16 节奏 | 1,000 次翻页 |

### 5.3 复现命令

```sh
# 基准（WSL/Linux，x86 或 ARM 均可）
gcc -O2 -Wall -Wextra tests/bench-weread-arch.c src/weread-arch/weread_fast_engine.c \
    -o /tmp/bench-weread-arch && /tmp/bench-weread-arch

# 不变量与属性测试
python3 tests/verify-invariants.py
python3 tests/test-properties.py
```

基准通过条件：软件路径加速 ≥ 10,000× 且内存 ≤ 16 MB。当前复测（2026-12-08，WSL x86-64）为 11.84 MB、6.25 ns、333,810×（不同机器会在 329,810×–333,810× 间波动）。

## 6. 边界与后续工作

1. **引擎是“页仓库”，不是渲染器**：它需要外部提供预光栅化的 Y8 页。来源可以是原生文本渲染器，也可以是宿主/服务端预取；排版、分页、字体度量仍要另做。
2. **“Zero-Android”只覆盖翻页热路径**：书城、登录、网络、输入法、菜单等仍需运行时；现网安装包仍是 Android 7.1 容器，不能把本文理解为“已完全去 Android”。
3. **图像页需要波形分类**：文本用 DU4，图片/漫画应回退 GL16/REAGL，否则灰阶与残影不可接受。
4. **失效路径要完整**：字号、主题、字体、旋转变化必须触发 `wf_invalidate_all()`；8 槽窗口之外的远跳会 miss，需要上层补页。
5. **尚未接入发布包**：v5.0 目前是参考实现 + 离线基准 + 形式化验证；接入 overlay、真机 A/B 与残影验收是下一步，不在本版本宣称范围内。

## 7. 相关文件

- `src/weread-arch/weread_fast_engine.h` / `.c` — 8 槽页缓存与 32×32 脏块引擎
- `tests/bench-weread-arch.c` — 新旧软件路径 A/B 基准
- `tests/verify-invariants.py` — I12–I14 证明与反例复现
- `tests/test-properties.py` — P17–P19 属性测试
- `docs/ADAPTIVE-REFRESH.md` — EPDC 波形预算、EMA 自校准与 v4.6 自适应刷新
- `docs/ARCHITECTURE.md` — 现网五层优化架构
