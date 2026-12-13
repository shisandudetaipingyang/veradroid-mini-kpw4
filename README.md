# VeraDroid Mini — KPW4 Optimization & Anti-Brick Overlay (v6.2-hardened)

[![Release](https://img.shields.io/github/v/release/shisandudetaipingyang/veradroid-mini-kpw4)](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/releases)
[![Tests](https://img.shields.io/badge/tests-59%2B70%20passed-brightgreen.svg)](tests/test-mini-antibrick.sh)
[![License](https://img.shields.io/badge/license-Apache--2.0%20%2F%20GPL--3.0-blue.svg)](LICENSE)

本仓库是配合上游 [VeraDroid](https://veradroid.wenjin.jp/mini) 维护的 **Kindle PaperWhite 4（KPW4 / `imx41` / 单核 ARMv7 996 MHz / 490 MB RAM / Linux 4.1.15-lab126）** 专项性能优化与防变砖覆盖层，聚焦单应用微信读书（`com.tencent.weread.eink`）在单核低内存 + 慢 eMMC 设备上的流畅度、清晰度、稳定性与安全回滚。

> 架构原则：不修改上游核心树，所有改动以幂等补丁、覆盖脚本与独立回归测试组织，便于上游直接审阅或按需合入。完整五层架构详见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)，**v4.6 自适应刷新调度器** 详见 [docs/ADAPTIVE-REFRESH.md](docs/ADAPTIVE-REFRESH.md)，**v5.0 原生预渲染页缓存架构** 与 **v5.1 Instant-Page-Resume 首屏快照** 详见 [docs/WEREAD-NATIVE-ARCH.md](docs/WEREAD-NATIVE-ARCH.md)。

![VeraDroid Mini KPW4 技术路线图](docs/architecture-roadmap.jpg)

---

## v6.2-hardened：PW4 阅读体验与稳定性更新

适用机型：Kindle Paperwhite 4（KPW4）。下载前请先阅读[安装与校验](#快速安装与验证)中的校验提醒。

- **启动与回到 Kindle**：提前提升启动性能，单应用模式走快速启动路径，启动画面与后台工作并行。推迟非必要的清理与动画配置；清理失效快捷方式，提前关闭 Wi‑Fi 省电，缓存应用清理结果，并仅在输入法内存占用达到阈值时清理，缩短退出后回到 Kindle 的路径。
- **书架与打开书籍**：调整封面抖动、对比度与图形缓存。打开书籍时启用约 1 秒的短时提速，调整文件预读、ART 堆与字形缓存，并提高微信读书「想法」相关进程的调度优先级。
- **正文与墨水屏刷新**：加入沉浸式全屏，为书架、开书和正文分别调校显示。调整脏区处理顺序、合并连续 DU4 刷新，并优化 NEON 蓝噪声抖动与屏幕局部写入；端到端刷新仍受墨水屏波形限制。
- **低内存与卡顿**：依据 KPW4 真机日志重新分配单核调度优先级，调整混合交换、写回与预读，并为部分路径启用快速 I/O。降低 VeraIME 被回收的概率，清理或隔离部分诊断缓存，减少后台磁盘访问，并调整 TCP 参数。
- **充电时优化**：满足条件时，在充电期间自动执行微信读书的 `speed-profile` 预编译，不依赖普通应用编译开关。修复全屏「正在优化中」提示提前消失的问题，并改善中文字体显示。
- **宿主与防变砖**：升级 Rust 守护进程 `veradroidd v0.4.0`，加强 EPDC 与内核相关路径。USB 存储释放加入快速路径、占用重查及 `losetup` 修复；看门狗改用 shell 内建读取，减少巡检启动的外部进程。

**验证范围**：[首版 Release](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/releases/tag/v6.2-hardened) 记录发布检查 16/16、防变砖检查 63/63、Rust 测试 5/5、AOSP 补丁检查 5/5。这些是首版记录，不代表重传包已重新跑完全部测试。重传包中抽查的 7 个宿主脚本与 `c5f954e` 一致，未对该包做真机安装验证。见[首版之后的提交对照](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/compare/cf6ba1e...c5f954e)。v5.0 原生页缓存与 v5.1 首屏快照仍是参考实现，不算作本版实装功能。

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
├── tests/               # 59 项离线防变砖单测 + 基准 + 不变量/属性验证
├── LICENSE              # Apache-2.0 协议
├── THIRD_PARTY_LICENSES.md # 上游与第三方组件许可证说明
├── CHANGELOG.md         # v4.1 → v5.1 完整变更日志
└── CONTRIBUTING.md      # 贡献与代码规范
```

---

## 快速安装与验证

> **v6.2-hardened 暂缓安装：** 重新下载核验时，安装包与随附的 `SHA256SUMS.v6.2` 不匹配。待校验文件同步后，请重新下载两份文件；校验未通过时，不要解压或安装。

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

离线防变砖回归入口（本次 README 更新未运行测试）：

```sh
sh tests/test-mini-antibrick.sh
```

---

## 特别致谢

- **特别特别特别致谢 [AJie (@xyc0677)](https://github.com/xyc0677)**（上游 [VeraDroid](https://github.com/xyc0677/veradroid) / [VeraDroid Mini](https://github.com/xyc0677/veradroid-mini) 作者）——感谢 AJie 打造的 [VeraDroid](https://veradroid.wenjin.jp/mini) 底座架构、显示桥、输入前端与持续指导，让 Kindle PaperWhite 4 这类单核 490 MB 老设备也能流畅运行精简 Android 阅读环境！本仓库全部优化层均建立在 AJie 的上游工作之上，旨在协助上游打磨 KPW4 单核低内存体验。

---

## 开源协议与致谢

- 本仓库原创补丁、构建脚本、测试与文档采用 [Apache-2.0](LICENSE) 协议；
- 源自上游 [VeraDroid](https://veradroid.wenjin.jp/mini) 的宿主脚本保留其原有许可证（如 `GPL-3.0-or-later`），Release 附带的 `dropbear` 采用 MIT 协议，详见 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
