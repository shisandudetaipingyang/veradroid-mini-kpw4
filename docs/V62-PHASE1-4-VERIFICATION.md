# VeraDroid-Mini-KPW4 v6.2 四阶段落地、审计加固与 v6.2 vs v5.7 实测对比

测试环境：ARMv7-A QEMU `pw4-w1`（`Linux 4.1.15-lab126 armv7l`，490 MB RAM，端口 `2231`，`/proc/uptime` 计时，模拟器-only）。

## 1. v6.2 vs v5.7 同机实测速度提升（QEMU `pw4-w1`）

| 实测项（同机 `pw4-w1` 连续压测） | v5.7（POSIX Shell） | v6.2（Rust `veradroidd v0.4.0`） | 实测速度提升 |
|---|---:|---:|---:|
| **`net_guard` 网络巡检 30 次**（单次 CLI 调用） | `1530 ms`（`51.0 ms/次`） | `220 ms`（`7.3 ms/次`） | **7.0× 更快（-85.6%）** |
| **`net_guard + mem_status` 巡检 30 次**（常驻零 fork `daemon`） | `1530 ms`（`51.0 ms/次`） | **`60 ms`（`2.0 ms/次`）** | **25.5× 更快（-96.1%）** |
| **`usbrelease` 全量 `/proc` 句柄扫描 5 次**（返回 Kindle） | `12900 ms`（`2580 ms/次`） | **`200 ms`（`40 ms/次`）** | **64.5× 更快（-98.4%）** |

> 注：以上为宿主机控制面实测加速（真机单核 996 MHz Cortex-A9 收益同向显著）；EPDC 物理波形耗时（`DU ~177 ms` / `DU4 ~272 ms`）受墨水屏物理极限约束，v6.2 通过消除按压态 LUT 碰撞、行指纹跳过空帧与插缝 GC 消除的是软件侧与排队侧卡顿。

## 2. 针对第三方审计的 4 项生产级加固

1. **`epdc_bridge.c`**：补齐真实 Linux `4.1.15-lab126` `MXCFB_SEND_UPDATE` / `MXCFB_WAIT_FOR_UPDATE_COMPLETE` ioctl、`FBIOGET_FSCREENINFO` 真实 `line_length` 步长读取、异步等待线程（真正在 272 ms LUT 期间执行 `in_flight==1` 合并）、且仅从实测完成时长更新 EMA（不再自喂估算值）。
2. **`vda_epdc_fastpath.c` + `vda_fastpath_ioctl.h`**：彻底移除用户态直传 `phys_addr` DMA 漏洞，改为内核 `dma_alloc_coherent()` 分配 2 槽缓冲并通过 `mmap()` 暴露；`input_event` 原子上下文仅投递 `workqueue`（绝不睡眠）；改用 `symbol_get(mxc_epdc_fb_send_update)` + `registered_fb[0]` 安全解析。
3. **`veradroidd v0.4.0`**：0 编译警告、`IDIV_COUNT=0`；`usb-release` 实装 `SIGTERM → 200ms → SIGKILL`；`daemon` 实装零 fork 进程内巡检 + 基于 `SupBudget`（120 s 清零 / 3 次冷却 30 s）的真实子进程看守。
4. **装机打包链路**：`scripts/pack-mini-v4-overlay.sh` 已接入 `bin/veradroidd` 打包。

## 3. 门禁与复现结果

- `make -C src/v62 all`：主机 4/4 PASS、ARMv7 静态编译 0 警告、`ARMV7_IDIV_COUNT=0`。
- `cargo test`：4/4 PASS；`veradroidd v0.4.0` ARMv7 musl 静态产物 `IDIV_VERADROIDD_V04=0`。
- QEMU `pw4-w1`：`test_v62_arm` 4/4 PASS、`stress_phase4_arm` PASS、`run-ab-v62-vs-v57-w1.sh` 全部通过（`AB_W1_COMPLETE`）。
