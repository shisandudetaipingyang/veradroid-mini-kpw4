# VeraDroid Mini — KPW4 Optimization & Anti-Brick Overlay (v4.5)

本仓库是配合上游 [VeraDroid](https://veradroid.wenjin.jp/mini) 维护的 **Kindle PaperWhite 4（KPW4 / `imx41` / 单核 ARMv7 996 MHz / 490 MB RAM / Linux 4.1.15-lab126）** 专项性能优化与防变砖覆盖层（v4.5），聚焦单应用微信读书（`com.tencent.weread.eink`）在单核低内存 + 慢 eMMC 设备上的流畅度、清晰度、稳定性与安全回滚。

> 架构原则：不修改上游核心树，所有改动以幂等补丁、覆盖脚本与独立回归测试组织，便于上游直接审阅或按需合入。

---

## v4.5 核心优化一览

### 1. 解决单核 CFS 线程饥饿（`1585:1` → `2.4:1`）
- **根因定位**：
  - `single_app_protect()` 原先对 BusyBox `renice -n -5` 的调用是**相对减量**，每次执行将微信读书主线程再减 5，最终跌至 `nice = -20`（CFS 权重 `88,761`）；
  - 微信读书自身把 `WRNetworkPool`、`WRCommonPool`、`MPool` 压到 `nice = +13`（权重 `56`），导致单核上书城封面、章节拉取与书评连接严重饥饿甚至超时（`HTTP 499`）。
- **改动**：
  - `host/boot/lib/memory.sh`：移除 `single_app_protect()` 中的相对 `renice -n -5`，保持 Android 主线程默认 `nice = -4`；
  - `src/vdshim/vdshim_v4.c`：拦截 `setpriority()`，在微信读书进程内将非遥测/GC 线程钳位在 `nice <= 0`（仅保留 `Profile Saver=15`、`BuglyThread`/`autoflush`/`WRTimeReport=19`）；
  - `libvdshim.so` 采用纯 `@LIBC` 符号、`IDIV_COUNT=0`（适配无硬件除法指令的 Cortex-A9，零 `SIGILL`）。

### 2. 翻页提速 + 纯黑清晰度兼顾
- `patch/patch-mini-v4-appprof.sh`：微信读书切至 **`KFB_SMOOTH=5`（`WFM_DU4` 4 级灰快刷 ~200 ms，较 `WFM_REAGL` ~550 ms 快 2.5–3×）+ `KFB_DARKEN=1` + `KFB_CONTRAST=1.5` + `KFB_FLASH=8` + `KFB_SETTLE=15`**；文字深黑不发淡，图片区仍自动走 16 灰 `WFM_GL16`。
- `patch/patch-mini-v4-config.sh`：`G_EDGE_SENS=0`（缩窄右侧边缘手势带至 80 px，避免轻点翻页误触发 100 ms 手势等待）。
- `src/vdshim/vdshim_v4.c`：Skia 字体缓存扩容至 `8 MB / 16384`；移除曾导致慢 eMMC 开书卡顿的 `fadvise(WILLNEED)`。

### 3. 根治前 5 分钟重启、想法加载慢与搜索栏延迟
- `host/boot/lib/watchdog.sh`：`lmk_restart_steps` 补发时点从 `90/180/260 s` 提前并加密至 **`30/60/120/180 s`**，并在看门狗主循环持续调用 `single_app_protect()`。
- `host/boot/lib/memory.sh`：`single_app_protect()` 同时保护主进程与独立进程 **`com.tencent.weread.eink:seg`**（`SegmentService`），避免想法/书评服务被 `lmkd` 杀掉冷重启。
- `patch/patch-mini-v4-appslim.sh` + `host/boot/lib/afterboot.sh`：恢复被禁用的 `SegmentService`，且仅在启动微信读书**之前**检查启用，避免运行中触发杀进程。
- `host/boot/lib/afterboot.sh`：512 MB 机型开机**不再 `am force-stop com.veradroid.ime`**，保持轻量级输入法温活，避免商城搜索栏每次冷启 IME。

### 4. 内存与块设备 I/O 调优（止血冷启动 GC 风暴与页缓存颠簸）
- `host/boot/lib/memory.sh`：512 MB 机型 `dalvik.vm.heapstartsize=24m`、`dalvik.vm.jitmaxsize=8m`、`heapminfree=2m`、`heapmaxfree=8m`、`dex2oat-Xmx=128m`；`vdsqueeze` 仅在 `<350 MB` 或低可用内存时触发。
- `patch/patch-mini-v4-config.sh`：`READAHEAD_KB=64`（`mmcblk1`）、`LOOP_READAHEAD_KB=32`（`loop`），抑制双层 256 KB 预读导致的随机读放大与 `workingset_refault`。
- `host/boot/lib/afterboot.sh`：自动清理因屏蔽上报域名而膨胀的 `databases/bugly_db_*`（>512 KB）；关闭阅读期后台 `dex2oat`（`APP_COMPILE=off`），提供独立书架入口 **「充电优化」**（`src/mini-guard/vd-charge-opt.sh`）按需执行 `speed-profile -f`。

### 5. 防变砖救援 SSH（2222）与 USB 导出零锁死
- `host/boot/lib/lifeline.sh`：启动 `dropbear` 前先复制到内存盘 `$LIFELINE_RUN/dropbear`（tmpfs）再 `exec`，**零 `/mnt/base-us` 文件句柄占用**，彻底解决返回 Kindle 后无法通过 USB 连接电脑的问题；`lifeline_hostkey()` 支持查找 `$VD/bin/dropbearkey`。
- `scripts/install-overlay.sh`：安装前自动校验 `SHA256SUMS` 并备份旧文件至 `.v4-overlay-backup/`，支持 `vdctl rollback` 一键回退。

---

## 目录结构

```text
├── src/
│   ├── vdshim/          # libvdshim.so 源码、生成器、Bionic ABI 头文件与构建脚本
│   └── mini-guard/      # vdctl、vdlifeline、充电优化脚本与书库入口
├── host/boot/lib/       # v4.5 完整宿主脚本（memory/afterboot/lifeline/watchdog/settings/safety）
├── patch/               # 针对上游树的幂等补丁脚本与 diff
├── scripts/             # 打包、安装与翻页压测脚本
└── tests/               # 60 项离线防变砖与 v4.5 回归单测
```

---

## 安装与验证

1. 从本仓库 **Releases** 下载 `veradroid-mini-v4-kpw4-overlay.tar.gz` 与 `SHA256SUMS`，核对哈希：
   ```sh
   sha256sum -c SHA256SUMS --ignore-missing
   ```
2. 解压后运行自动备份安装器（将 `<KINDLE_MOUNT>` 替换为挂载点，如 `/run/media/<user>/Kindle`）：
   ```sh
   tar -xzf veradroid-mini-v4-kpw4-overlay.tar.gz
   sh veradroid-mini-v4-kpw4-overlay/install-overlay.sh <KINDLE_MOUNT>/veradroid-mini
   sync
   ```
3. 安全弹出 Kindle，重启或直接点书库里的 **「VeraDroid Mini」** 生效。
4. 离线单测验证（60/60 通过）：
   ```sh
   sh tests/test-mini-antibrick.sh
   ```
