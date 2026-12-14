# VeraDroid Mini — KPW4 Optimization & Anti-Brick Overlay (v6.2-hardened)

[![Release](https://img.shields.io/github/v/release/shisandudetaipingyang/veradroid-mini-kpw4)](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/releases)
[![Tests](https://img.shields.io/badge/tests-127%20passed-brightgreen.svg)](tests/test-mini-antibrick.sh)
[![License](https://img.shields.io/badge/license-Apache--2.0%20%2F%20GPL--3.0-blue.svg)](LICENSE)

本仓库是配合上游 [VeraDroid](https://veradroid.wenjin.jp/mini) 维护的 **Kindle PaperWhite 4（KPW4 / `imx41` / 单核 ARMv7 996 MHz / 490 MB RAM / Linux 4.1.15-lab126）** 专项性能优化与防变砖覆盖层，聚焦单应用微信读书（`com.tencent.weread.eink`）在单核低内存 + 慢 eMMC 设备上的流畅度、清晰度、稳定性与安全回滚。

> 架构原则：不修改上游核心树，所有改动以幂等补丁、覆盖脚本与独立回归测试组织，便于上游直接审阅或按需合入。完整五层架构详见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)，**v4.6 自适应刷新调度器** 详见 [docs/ADAPTIVE-REFRESH.md](docs/ADAPTIVE-REFRESH.md)，**v5.0 原生预渲染页缓存架构** 与 **v5.1 Instant-Page-Resume 首屏快照** 详见 [docs/WEREAD-NATIVE-ARCH.md](docs/WEREAD-NATIVE-ARCH.md)。

![VeraDroid Mini KPW4 全局架构图](docs/architecture-global.jpg)

![VeraDroid Mini KPW4 各代更新一览](docs/architecture-changelog.jpg)

---

## 各代演进总览（v4.1 → v6.2-hardened）

每一代聚焦一个核心瓶颈，完整提交与验证细节见 [CHANGELOG.md](CHANGELOG.md)：

| 代际 / 版本 | 核心目标与关键优化 | 代表成效 / 验证范围 |
|---|---|---|
| **v4.1 – v4.3** | 防变砖底座与基础减负：移除慢 eMMC 整字体 `fadvise`、修复 `lifeline` 循环、关闭阅读期后台 `dex2oat`、恢复 `SegmentService`、新增「充电优化」按钮 | 消除阅读期后台编译引发的 `system_server` ANR，恢复段评/想法 |
| **v4.4 – v4.5** | 单核 CFS 饥饿治理 + 清晰快刷 + USB 零锁死：移除 `renice` 累积 bug、`libvdshim.so` 钳位 `setpriority <= 0`（`1585:1 → 2.4:1`）；`DU4` + 黑度调校；`dropbear` 拷贝进 tmpfs 运行；支持 PC 端离线 AOT | 解决前 5 分钟重启、想法加载慢与回 Kindle 无法导出 USB；离线单测 60/60 PASS |
| **v4.6** | 老机型自适应刷新调度器（Adaptive Refresh v2）：`0/2.2/3.7/5.6 fps` 离散波形状态机、三档 EMA 面板校准、NEON 128-bit 行指纹预跳过缓存、`vinput` 滚动速度合并 | WSL 点击分发 **31.4×**、快滑差分 **9.5×**；QEMU `pw4-w1` 点击分发 **7.8×–11.0×** |
| **v4.7 – v4.9** | 稳定性、热路径与冷启动收敛：4× NEON 行哈希与 `vel64` 钳位（v4.7）；滑动窗口零永久冻结看护 + 自愈 `net_guard_tick`（v4.8）；`vdshim` 无锁 TID 缓存 + O(1) DNS 拦截 + `adb_sh` 合并（v4.9） | `hwc_kindle` 脏行分发 **111×**；`vdshim` 组合热路径 **≈190×**；模拟冷启动 IPC **8 → 4**（**3.62×**） |
| **v5.0 – v5.5** | 原生页缓存 / 首屏快照参考架构 + USB 导出保障：8 槽预渲染 Y8 页缓存（v5.0）、RLE-Y8+CRC32 首屏快照（v5.1）、全生命周期/下拉面板参考优化（v5.3/v5.5）、`usbrelease_guard` + `lifeline cd /`（v5.4） | v5.0/v5.1 为参考实现 + I12–I17/P17–P22 验证；v5.4 补齐 `UR1–UR5` USB 导出保障 |
| **v5.6 – v5.7** | 真机日志首轮纠偏：修复 `hostnet` `addr=`/`ip=` 21 s DNS 风暴、开机自动推送 `ADAPTIVE`、缓存 `bootblock` 消除 56 s `app_process` CPU 风暴、充电 AOT 提示 | 消除真机启动后持续 DNS/CPU 风暴，奠定 v6.2 真机调优基线 |
| **v6.2-hardened（Phase 1–4）** | Rust 零 fork 守护进程 `veradroidd v0.4.0` + NEON 4× 蓝噪声（-71.6%）与局部 WC 列写入（-94%）+ `epdc_ring` + `VdaEinkOpt` JNI + 490 MB 内存悬崖压测 | QEMU `pw4-w1` A/B 提速 **7×–64.5×**，ARMv7 全产物 `IDIV=0` |
| **v6.2-hardened（真机深优 & 防颠簸）** | PC 端全量 `speed` AOT（70.6 MB `base.odex`）+ 6 阶段启动重构 + Kindle 原生阅读观感（`KFB_LIGHTF=0` 保「想法」下划线）+ 502 MB 反缺页颠簸（`PW4_KEEP_FRAMEWORK=0`、64/32 KB 预读、16/10 MB HWUI、`vdkeep swappiness=20`、`:seg=-100`） | **真机 KPW4 冷启动 `107.8 s → 58.1 s → 52.9 s`（>2×）**，根治 2,110 次/18s 缺页 ANR 风暴 |
| **v6.2-hardened（审查加固 & Codex 3 批深优 `051ae20`）** | 16 文件全库审计 + 6 批 Codex 审查 P1/防御性加固（`lz4` zram、BusyBox glob、防 tar 穿越、`stop.lock`/`diag.lock`/安装锁、原子 EMA、有界读取）+ 3 批 Codex 性能优化（`veradroidd` 30s/1s 降频与无漂移调度、`KFB_HZ=15`、冷启动并发/去 fork、宿主侧 XML 免 `dumpsys`） | **126/126** 离线门禁 + **6/6** Rust 单测全过，`IDIV=0` |
| **v6.2-hardened（开书专项 6 项深度优化）** | 300 PPI CJK 字形图集扩回 `1024×1024`（仅 +512 KB）；`BOOST_MS=2000` + `interactive`/`ondemand` `io_is_busy=1` 稳频；修复 `vdmemd` `touch_ts` 错配并降至 `-i 1000`；WeRead 主线程 `-5` 缓解开书工作线程饥饿；重编 `libvdshim.so` 扩充 `KFB_FASTIO=1` 遥测/缓存免刷盘并降频线程扫描至 30 s；ART 堆 `3m/10m` | **127/127** 离线门禁（39 v6.2 + 88 防变砖）+ **P1–P22** 全过，`libvdshim.so` 纯 `@LIBC` / `IDIV=0` |

---

## v6.2-hardened（最新：含开书专项 6 项深优）：PW4 阅读体验、502 MB 反颠簸与全链路加固

适用机型：Kindle Paperwhite 4（KPW4，502 MB RAM / 单核 Cortex-A9 / `IDIV=0`）。

- **冷启动与回到 Kindle**：真机 KPW4 实测冷启动从 `107.8 s` 降至 **`52.9 s`**（>2×）。`veradroid.sh` 去掉 `/bin/ls` fork、缓存 `weread_owner` 探针、并发执行 `readahead_on`/`loopdio_on`/`media_prepare`/`ensure_installd_dirs` 并提前发布 `ctl/app`；`afterboot.sh` 通过宿主侧 `package-restrictions.xml` 在常规开机时跳过全量 `dumpsys package`，并合并 `monkey` 后的自适应 `pidof` 探测。
- **502 MB 内存防缺页颠簸（防 ANR 风暴）**：默认 `PW4_KEEP_FRAMEWORK=0` 回收 80–110 MB RAM；严格守住 `READAHEAD_KB=64`、`LOOP_READAHEAD_KB=32`、精简 `16/10 MB` HWUI、`heapminfree/maxfree=2m/8m`、`VM_VFS_CACHE_PRESSURE=60`、`vdkeep/memory.swappiness=20` 与 `:seg` `oom_score_adj=-100`（并写入 `test-v62-gate.sh` 门禁防止回退）。
- **Kindle 原生阅读观感与「想法」显示**：`KFB_SMOOTH=5`（DU4）、`KFB_FLASH=6`、`KFB_NEWWIN=1`、`KFB_HOLD=16`、`KFB_SETTLE=14`、`KFB_CONTRAST=1.35`、`KFB_HZ=15`（降低 25% 单核空闲合成器唤醒）、沉浸式全屏、`BOOST_MS=1000`；设置 `KFB_LIGHTF=0` 确保黑白 KPW4 上不会抹掉淡灰色「想法」下划线。
- **Rust 守护进程与防变砖加固**：`veradroidd v0.4.0`（`387 KB`，`IDIV=0`）引入 30 s/1 s 降频有界采样、无漂移 deadline 调度与 120 s 健康态崩溃计数清零；补齐 `stop.lock`、`diag.lock`、安装锁存活校验、tmpfs 挂载失败回滚、`safety.sh` 路径穿越校验、BusyBox glob 修复及 `epdc_bridge.c` 原子 EMA。

- **开书链路提速**：300 PPI CJK 小字形图集扩至 `1024×1024`（+512 KB，避免开书单页中途溢出 FreeType）；`BOOST_MS=2000` 配合 `interactive`（`hispeed_freq=max` / `above_hispeed_delay=0` / `io_is_busy=1`）全开书窗口稳住 996 MHz；桥接 `/dev/shm/veradroid/kfb` 激活 `vdmemd` 600 ms 触控冲刺并将扫描周期降至 `1000 ms`（省 4× CPU）；主线程 `nice -5` 缓解章节/SQLite/网络工作线程饥饿；重编 `libvdshim.so` 跳过双层 loop 上遥测/webview/封面/bugly 的无谓 `fsync` 并将线程扫表降至 30 s；ART 堆 `3m/10m`。

**验证范围**：离线门禁 `tests/test-v62-gate.sh` **39/39 PASS** + `tests/test-mini-antibrick.sh` **88/88 PASS**（合计 **127/127 PASS**）、Rust 单测 **6/6 PASS**、属性测试 **P1–P22 PASS**、dry-run 安装 **23/23 OK**、`PREPACK_IDIV=0`（`veradroidd` / `veradroid-input` / `libvdshim.so`）。v5.0 原生页缓存与 v5.1 首屏快照仍为参考实现，不计入本版实装功能。

---

## v5.1 新增：Instant-Page-Resume 首屏快照（参考实现）

> 状态：同样是**参考实现 + 离线基准 + 形式化验证**，尚未接入现网 overlay。完整设计与硬件边界见 [docs/WEREAD-NATIVE-ARCH.md](docs/WEREAD-NATIVE-ARCH.md) 第 6 节。

- **先显示“上次那一页”**：`src/weread-arch/vd_instant_resume.{h,c}` 在退出时把 1072×1448 Y8 当前页做 **RLE 压缩 + 双 CRC32** 写入 `<path>.tmp`，`fsync` 后 `rename` 原子替换；启动时在 Android init 之前校验并解码到 `weread_fast_engine` 槽 0，立即提交给显示桥，Android/Zygote/微信读书在后台静默启动。
- **实测（2026-12-08）**：
  - WSL x86-64：快照 **126,612 B（12.3×）**，解码+CRC32 **1.36–1.74 ms**，软件 TTFRP **34,557×–44,069×**（3/3 `EXIT=0`）；
  - ARMv7-A QEMU `pw4-w1`（`127.0.0.1:2231`，Guest `Linux 4.1.15-lab126 armv7l`）：解码+CRC32 **15.59–15.90 ms**，软件 TTFRP **3,773×–3,848×**，3/3 `EXIT=0`、0 像素差、0 SIGILL/SIGSEGV。
- **形式化验证**：新增 I15–I17（RLE 边界、原子保存 + 双 CRC32、ARMv7 `IDIV_COUNT=0`）与 P20–P22（1,000 次 RLE 往返、500 次畸形流 0 越界、100 次单比特损坏 100% 拒绝），全部通过。
- **诚实边界**：3,773×/44,069× 是**软件快照解码路径**，不含 EPDC 波形。DU4 ≈ **272 ms**，因此“到眼睛可见”约 **288 ms**（相对 60 s 冷启动约 **208×**）。**完整可交互 Android/Zygote 冷启动（TTI）没有被加速**，仍受 eMMC/CPU/ART 约束；本机制只负责“先给你看那一页”。

## v5.0 新增：微信读书原生预渲染页缓存引擎（参考实现）

> 状态：v5.0 是**参考实现 + 离线基准 + 形式化验证**，尚未接入现网安装包；现网仍运行 Android 7.1 容器 + VeraDroid 显示桥。完整设计与边界见 [docs/WEREAD-NATIVE-ARCH.md](docs/WEREAD-NATIVE-ARCH.md)。

- **Zero-Android 翻页热路径**：`src/weread-arch/weread_fast_engine.{h,c}` 用 **8 槽预渲染 Y8 环形页缓存**（`prev-1`、`cur`、`next+1…next+6`）+ **32×32 脏块位图**替代 Android 渲染栈的重复光栅化与全屏差分；槽位 `page_id & 7`、tile 坐标 `>> 5`，ARMv7 目标文件 **`IDIV_COUNT=0`**。
- **KPW4 1072×1448 实测**：页缓存常驻 **11.84 MB**（硬上限 16 MB）；软件翻页分发 **2.05 ms → 6.21 ns（≈329,810×）**；32×32 划线脏块刷新 **1.83 µs**。
- **活动页保护**：预取远页若与 `cur_page_id` 槽位别名，直接拒绝覆盖（I12），宁可 miss 也不返回陈旧页；字号/主题变化走 `wf_invalidate_all()`，`flash_every`（基准 N=8）定期强制 GC16 清残影。
- **形式化验证**：新增 I12–I14 不变量与 P17–P19 属性测试（5,000 次缓存操作 0 陈旧/0 换出、2,000 次脏块包围盒、1,000 次 GC16 节奏），全部通过。
- **诚实边界**：上述倍数只统计软件分发路径，**不包含 EPDC 波形**；KPW4 的 DU 波形约 **177 ms**、DU4 约 **272 ms**，端到端翻页仍受面板物理上限约束（DU4 最低约 3.7 fps）。引擎本身不渲染文字，预光栅化页来源、排版与真机接入是后续工作。

## v4.7 – v4.9：稳定性、热路径与冷启动收敛

- **v4.7（2026-12-07）**：`adaptive-epd` 行指纹改为 4× 展开 NEON 128-bit 哈希（64 B/迭代），修复暂缓帧/换页时的 `rgba_sig` 失效（I1）；`adaptive-vinput` 的 `vel64` 在转 `int` 前钳位 `0..20000`（I4）；SegmentService `awk` 解析器支持任意行布局（I6）；`hwc_kindle` 脏行点击分发 **111×**（QEMU A/B，目标 ≥100×）；删除 1,799 行遗留补丁脚本/压测/生成器，新增 I1–I7 与 P1–P12 验证。
- **v4.8（2026-12-08）**：显示桥/触摸前端的重启预算改为**滑动窗口**——连续 120 s 健康运行后清零，3 次快速崩溃后冷却 30 s，不再“累计 3 次永久放弃”（I8）；新增 `net_guard_tick()` 自愈网络守护：IP 变化/链路恢复时原子重写 `hostnet`、重放 DNS、关闭 `power_save`，稳态零子进程（I9）。
- **v4.9（2026-12-08）**：`vdshim` 热路径加入线程分类缓存（非 Android 用 `__thread`，Android ARM32 用 64 槽无锁 `atomic` TID 缓存，纯 `@LIBC`、不引入 emutls）与 O(1) DNS 拦截预过滤，组合热路径 **≈190×**（262.0 ms → 1.35 ms / 10 万次调用）；冷启动把启动前守卫、`pidof`/`monkey` 合并为单次 `adb_sh`，50 ms IPC 模拟下 **1,493 → 413 ms（3.62×）**、IPC 往返 **8 → 4**；`build.prop` 改单趟 `awk`，删除非 KPW4 机型分支（I10–I11、P15–P16）。

---

## v4.6 新增：老机型自适应刷新调度器（Adaptive Refresh v2）

> 本模块借鉴 ProMotion 意图驱动思路，针对 i.MX6 EPDC 硬件波形物理上限重构为 **0 / 2.2 / 3.7 / 5.6 fps 离散波形预算调度**，已同步拆分为 4 条上游提案：[xyc0677/veradroid#61](https://github.com/xyc0677/veradroid/issues/61)、[#62](https://github.com/xyc0677/veradroid/issues/62)、[#63](https://github.com/xyc0677/veradroid/issues/63)、[#64](https://github.com/xyc0677/veradroid/issues/64)。

- **离散波形状态机 + 三档 EMA 自校准**（`patch/adaptive-epd.diff`）：按 `MXCFB_WAIT_FOR_UPDATE_COMPLETE` 实测完成耗时动态校准 `DU` / `DU4` / `16-gray` 节拍（低温自动降档），静止保持 0 fps（`AS_IDLE=0`）；`TOUCH` 后翻页/点击直通绕过 `settle`/`hold` 空等。
- **NEON 128-bit RGBA 行指纹预跳过缓存（32 KB）**：对无脏行范围的 `P 0`（如 GLES 帧）未变化行直接跳过转换与差分。
- **反向触控速度合并**（`patch/adaptive-vinput.diff`）：`vinput.c` 每 50 ms 上报归一化拖动速度 `VEL <px/s>`，快滑在差分前 O(1) 合并中间帧，抬手后 1 次 16 灰清理。
- **实测数据（默认 `ADAPTIVE 0` 零回归，开启 `ADAPTIVE 1`）**：
  - WSL 离线：交互点击软件分发 **`200.8 → 6.4 ms`（31.4×）**，30 帧快滑全屏差分 **`38 → 4 次`（9.5×）**，70+ 项既有 `epd/run.py` 全部 PASS；
  - ARMv7-A QEMU (`pw4-w1`) 6 轮全场景验证：plain `P 0` 交互分发 **`309.0 → 28.0 ms`（11.0×）**，`hwc_kindle` 脏行 `P 0 800 850` 分发 **`78.0 → 10.0 ms`（7.8×）**，`veradroid-input` QMP 触摸端到端实测产出 `SCROLL 1 / VEL 1265… / SCROLL 0`，零崩溃。详细数据与硬件物理边界见 [docs/ADAPTIVE-REFRESH.md](docs/ADAPTIVE-REFRESH.md)。

---

## v4.5 核心优化一览

1. **消除单核 CFS 线程饥饿（`1585:1` → `2.4:1`）**：移除 `single_app_protect()` 中会累积减量的 BusyBox `renice -n -5`；`libvdshim.so`（`IDIV_COUNT=0`、纯 `@LIBC`）拦截 `setpriority()` 将非遥测工作池钳位在 `nice <= 0`，加速书城封面、章节与想法拉取。
2. **快刷与黑度兼顾**：微信读书切至 **`KFB_SMOOTH=5`（`WFM_DU4` ~200 ms）+ `KFB_DARKEN=1` + `KFB_CONTRAST=1.5` + `KFB_FLASH=8` + `KFB_SETTLE=15`**；`G_EDGE_SENS=0`（80 px 窄边缘带）避免右侧轻点翻页误触发 100 ms 手势等待；Skia 字体缓存扩容至 `8 MB / 16384`。
3. **根治前 5 分钟重启、想法加载慢与搜索栏延迟**：`lmk_restart_steps` 提前加密至 **`30/60/120/180 s`**；看门狗持续保护主进程与 **`:seg`（`SegmentService`）**；`pm enable SegmentService` 前移至应用启动之前；512 MB 机型保持轻量级 `VeraIME` 温活，点商城搜索秒弹键盘。
4. **内存、块预读与 PC 端离线 AOT 预编译**：512 MB `HEAP_START=24m`、`JIT_MAXSIZE=8m`、`READAHEAD_KB=64`、`LOOP_READAHEAD_KB=32`、门控跳过无效 `vdsqueeze`、启动前清理膨胀的 `bugly_db_*`；关闭阅读期后台 `dex2oat`，支持 PC 端 `debugfs` 离线注入 `speed-profile` 机器码及书库独立 **「充电优化」** 按钮。
5. **防变砖救援 SSH（2222）与 USB 导出零锁死**：内置 `kindlehf` `dropbear`/`dropbearkey`，启动前先复制到内存盘（tmpfs）再执行，对 `/mnt/base-us` 保持 **0 句柄占用**，返回 Kindle 后可正常连电脑。

---

## 目录结构

```text
├── docs/                # 技术路线、自适应刷新与原生页缓存架构文档
├── src/
│   ├── vdshim/          # libvdshim.so 源码、生成器、Bionic ABI 头文件与构建脚本
│   ├── weread-arch/     # v5.0 8 槽预渲染页缓存 + v5.1 Instant-Page-Resume 首屏快照（参考实现）
│   └── mini-guard/      # vdctl、vdlifeline、充电优化脚本与书库入口
├── host/boot/lib/       # 宿主脚本（memory/afterboot/lifeline/watchdog/settings/safety）
├── patch/               # 针对上游树的幂等补丁脚本与 diff
├── scripts/             # 打包、安装与翻页压测脚本
├── tests/               # 126 项离线门禁与防变砖单测 + 基准 + 不变量/属性验证
├── LICENSE              # Apache-2.0 协议
├── THIRD_PARTY_LICENSES.md # 上游与第三方组件许可证说明
├── CHANGELOG.md         # v4.1 → v6.2-hardened 完整各代变更日志
└── CONTRIBUTING.md      # 贡献与代码规范
```

---

## 快速安装与验证

1. 从 [v6.2-hardened Release](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/releases/tag/v6.2-hardened) 下载 `veradroid-mini-v6.2-kpw4-overlay.tar.gz` 与 `SHA256SUMS.v6.2`，放在同一目录。运行以下命令，确认 **该安装包显示 `OK`** 后再继续：
   ```sh
   sha256sum --strict -c SHA256SUMS.v6.2
   ```
2. 解压并运行带备份的安装器。外层下载文件名含 `v6.2`，包内目录仍叫 `veradroid-mini-v4-kpw4-overlay`。把示例挂载点替换为实际路径：
   ```sh
   KINDLE_MOUNT="/run/media/你的用户名/Kindle"
   tar -xzf veradroid-mini-v6.2-kpw4-overlay.tar.gz
   sh veradroid-mini-v4-kpw4-overlay/install-overlay.sh "$KINDLE_MOUNT/veradroid-mini"
   sync
   ```
3. 安全弹出 Kindle，点击书库里的 **「VeraDroid Mini」**；如需回退，可运行 `vdctl rollback`。
4. 若使用旧版，请从对应的 [Release](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/releases) 下载该版本的安装包和校验文件，不要混用 v6.2 的校验文件。

离线全量门禁回归入口（39 项 v6.2 门禁 + 88 项防变砖单测 = 127/127 PASS）：

```sh
sh tests/test-v62-gate.sh && sh tests/test-mini-antibrick.sh
```

---

## 特别致谢

- **特别特别特别致谢 [AJie (@xyc0677)](https://github.com/xyc0677)**（上游 [VeraDroid](https://github.com/xyc0677/veradroid) / [VeraDroid Mini](https://github.com/xyc0677/veradroid-mini) 作者）——感谢 AJie 打造的 [VeraDroid](https://veradroid.wenjin.jp/mini) 底座架构、显示桥、输入前端与持续指导，让 Kindle PaperWhite 4 这类单核 490 MB 老设备也能流畅运行精简 Android 阅读环境！本仓库全部优化层均建立在 AJie 的上游工作之上，旨在协助上游打磨 KPW4 单核低内存体验。

---

## 开源协议与致谢

- 本仓库原创补丁、构建脚本、测试与文档采用 [Apache-2.0](LICENSE) 协议；
- 源自上游 [VeraDroid](https://veradroid.wenjin.jp/mini) 的宿主脚本保留其原有许可证（如 `GPL-3.0-or-later`），Release 附带的 `dropbear` 采用 MIT 协议，详见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
