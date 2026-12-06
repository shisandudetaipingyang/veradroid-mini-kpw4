# VeraDroid Mini KPW4 技术路线与离线预编译架构

![VeraDroid Mini KPW4 技术路线图](architecture-roadmap.jpg)

## 一、目标硬件与约束

- **设备**：Kindle PaperWhite 4（KPW4 / `imx41` / `5.18.1.1.1`）
- **硬件规格**：单核 ARMv7 Cortex-A9 @ 996 MHz（无硬件整数除法指令 `sdiv`/`udiv`）、490 MB RAM（`MemTotal = 502,340 kB`）、慢速 eMMC + ext4 loop 系统镜像
- **软件栈**：Linux `4.1.15-lab126` 宿主 + Android `7.1.1` 容器（单应用模式 `com.tencent.weread.eink`）

---

## 二、五层非侵入式优化架构

### 1. 运行时拦截层（`src/vdshim/libvdshim.so`，`LD_PRELOAD`）
- **单核 CFS 反饥饿**：拦截 `setpriority()`，在微信读书进程内将非遥测/GC 线程（`WRNetworkPool`、`WRCommonPool`、`MPool`、`glide-*`）钳位在 `nice <= 0`，配合宿主移除相对 `renice -n -5`，将单核主线程与工作池权重比从 `1585:1` 降至 `2.4:1`；仅对 `Profile Saver=15`、`BuglyThread`/`autoflush`/`WRTimeReport=19` 保持降权。
- **渲染与 I/O 减负**：动态挂钩 `libskia.so` 将字体缓存扩至 `8 MB / 16384`；`getaddrinfo()` 拦截遥测上报域名；对 `-wal` 与日志目录启用选择性 `fastio` 跳过同步 `fsync`（业务数据库保持真实落盘）。
- **ABI 安全门禁**：纯 `@LIBC` 动态符号依赖、`IDIV_COUNT=0`，杜绝 `SIGILL`。

### 2. 墨水屏显示与输入链路（`veradroid-epd` / `vinput` / `appprofiles.conf`）
- **快刷与黑度兼顾**：微信读书配置 `KFB_SMOOTH=5`（`WFM_DU4` 4 级灰快刷 ~200 ms，较 `WFM_REAGL` ~550 ms 快 2.5–3×）叠加 `KFB_DARKEN=1` + `KFB_CONTRAST=1.5` + `KFB_FLASH=8` + `KFB_SETTLE=15`，文字深黑不发淡，图片区自动回退 16 灰 `WFM_GL16`。
- **窄边缘手势带**：`G_EDGE_SENS=0`（80 px）避免轻点右侧翻页撞进手势带触发 100 ms `EDGE_HOLD_MS` 等待。

### 3. 内存、I/O 与进程守护层（`host/boot/lib/{memory,afterboot,watchdog}.sh`）
- **止血冷启动 GC 风暴**：512 MB 机型 `dalvik.vm.heapstartsize=24m`、`dalvik.vm.jitmaxsize=8m`，消除 8→30 MB 爬坡期十余次 STW GC 及 `JitCodeCache` 阻塞。
- **抑制页缓存颠簸**：`mmcblk1` 与 `loop` 预读从 `256/256 KB` 降至 `64/32 KB`，抑制随机小块读放大与 `workingset_refault`；512 MB 开机跳过无效 `vdsqueeze`；自动清理 >512 KB 的 `bugly_db_*`。
- **进程保活与输入法温活**：`lmk_restart_steps` 提前至 `30/60/120/180 s`；看门狗持续保护主进程与 `:seg`（`SegmentService`）；`pm enable SegmentService` 前移至启动微信读书之前；512 MB 保持 `VeraIME` 常驻温活以消除商城搜索栏冷启动延迟。

### 4. PC 端离线 AOT 预编译闭环（`debugfs` + `speed-profile`）
1. **选择 `speed-profile` 而非全量 `speed`**：全量 `speed` 会将 38.7 MB APK 膨大为 80–110 MB `base.odex`，在 490 MB 内存上加剧缺页抖动；基于全场景登录后采集的 **`24.5 KB` `primary.prof`** 编译出的 **`42.6 MB base.odex` + `680 KB base.art`** 即可将 `JitCodeCache` 阻塞 GC 降至 0。
2. **解决 Android 7.1 `boot.art` ASLR 重定位校验**：
   - 先用 `debugfs` 提取真机 `rootfs/system/framework/arm/boot.art` 与 `base.apk`，核对 SHA256 与构建端 100% 一致；
   - 将同源匹配的 13 项 `system@framework@boot*.art`、`MiniStub` 缓存、`base.odex`、`base.art` 与 `ref/primary.prof` 通过 `debugfs -w` 原子写入真机 `veradroid-mini-sys.img` 并还原精确 `uid/gid/mode`；
   - 全程不触碰用户登录态与书籍数据，写入后执行 `e2fsck -fn` 确认 ext4 零错误并 `sync`。

### 5. 防变砖与无锁 USB 救援层（`lifeline.sh` / `safety.sh` / `tests/`）
- `lifeline.sh` 启动 `dropbear` 前先复制到 tmpfs（`$LIFELINE_RUN/dropbear`）再 `exec`，对 `/mnt/base-us` 保持 0 句柄占用，确保返回 Kindle 后 USB 连接电脑永不锁死。
- 安装前强制 `SHA256SUMS` 校验与自动备份，支持 `vdctl rollback`；配套 60 项离线回归单测（`tests/test-mini-antibrick.sh`）。
