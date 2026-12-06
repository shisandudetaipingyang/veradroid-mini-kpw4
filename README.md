# VeraDroid Mini — KPW4 Optimization & Anti-Brick Overlay (v4.5)

[![Release](https://img.shields.io/github/v/release/shisandudetaipingyang/veradroid-mini-kpw4)](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/releases)
[![Tests](https://img.shields.io/badge/tests-60%20passed-brightgreen.svg)](tests/test-mini-antibrick.sh)
[![License](https://img.shields.io/badge/license-Apache--2.0%20%2F%20GPL--3.0-blue.svg)](LICENSE)

本仓库是配合上游 [VeraDroid](https://veradroid.wenjin.jp/mini) 维护的 **Kindle PaperWhite 4（KPW4 / `imx41` / 单核 ARMv7 996 MHz / 490 MB RAM / Linux 4.1.15-lab126）** 专项性能优化与防变砖覆盖层（v4.5），聚焦单应用微信读书（`com.tencent.weread.eink`）在单核低内存 + 慢 eMMC 设备上的流畅度、清晰度、稳定性与安全回滚。

> 架构原则：不修改上游核心树，所有改动以幂等补丁、覆盖脚本与独立回归测试组织，便于上游直接审阅或按需合入。完整五层架构与 PC 端离线 AOT 预编译方案详见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

![VeraDroid Mini KPW4 技术路线图](docs/architecture-roadmap.jpg)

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
├── docs/                # 技术路线架构文档与架构图
├── src/
│   ├── vdshim/          # libvdshim.so 源码、生成器、Bionic ABI 头文件与构建脚本
│   └── mini-guard/      # vdctl、vdlifeline、充电优化脚本与书库入口
├── host/boot/lib/       # v4.5 宿主脚本（memory/afterboot/lifeline/watchdog/settings/safety）
├── patch/               # 针对上游树的幂等补丁脚本与 diff
├── scripts/             # 打包、安装与翻页压测脚本
├── tests/               # 60 项离线防变砖与 v4.5 回归单测
├── LICENSE              # Apache-2.0 协议
├── THIRD_PARTY_LICENSES.md # 上游与第三方组件许可证说明
├── CHANGELOG.md         # v4.1 → v4.5 完整变更日志
└── CONTRIBUTING.md      # 贡献与代码规范
```

---

## 快速安装与验证

1. 从 [Releases](https://github.com/shisandudetaipingyang/veradroid-mini-kpw4/releases) 下载 `veradroid-mini-v4-kpw4-overlay.tar.gz` 与 `SHA256SUMS`，核对哈希：
   ```sh
   sha256sum -c SHA256SUMS --ignore-missing
   ```
2. 解压并运行自动备份安装器（将 `<KINDLE_MOUNT>` 替换为挂载点，如 `/run/media/<user>/Kindle`）：
   ```sh
   tar -xzf veradroid-mini-v4-kpw4-overlay.tar.gz
   sh veradroid-mini-v4-kpw4-overlay/install-overlay.sh <KINDLE_MOUNT>/veradroid-mini
   sync
   ```
3. 安全弹出 Kindle，点击书库里的 **「VeraDroid Mini」** 即可生效（如遇异常可用 `vdctl rollback` 一键回退）。
4. 离线回归单测（60/60 通过）：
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
