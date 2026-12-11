# VeraDroid-Mini-KPW4 v6.2 四阶段落地与模拟器验收报告

测试环境：ARMv7-A QEMU `pw4-w1`（`Linux 4.1.15-lab126 armv7l`，490 MB RAM，端口 `2231`）+ WSL `Ubuntu-26.04` 交叉编译链（`arm-linux-gnueabihf-gcc -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard` + Rust `armv7-unknown-linux-musleabihf`）。

## 1. 静态门禁汇总

| 产物 | 架构与链接 | 体积 | `IDIV_COUNT` | 结果 |
|---|---|---:|---:|---|
| `test_v62_arm` | ARMv7-A Cortex-A9 + NEON 静态 | `479 KB` | **0** | 4/4 PASS |
| `bench_v62_arm` | ARMv7-A Cortex-A9 + NEON 静态 | `460 KB` | **0** | 20 帧整屏逐比特一致 |
| `stress_phase2_arm` | ARMv7-A Cortex-A9 静态 | — | **0** | 50 页连翻 PASS |
| `stress_phase4_arm` | ARMv7-A Cortex-A9 静态 | — | **0** | 5 轮 490MB 悬崖 PASS |
| `veradroidd` v0.3.0 | Rust `armv7-unknown-linux-musleabihf` 静态 | `396 KB` | **0** | 4/4 `cargo test` + 实跑 PASS |
| `veradroid-input` | 上游 `input/vinput.c` v6.2 集成静态 | `563 KB` | **0** | 0 警告编译通过 |

## 2. 四阶段实测结果（模拟器-only）

- **阶段一（显示引擎 + 手写 NEON + Rust 控制面联调）**：
  - `test_v62_arm`：4/4 PASS（1000 次无锁环回绕、NEON vs 标量逐比特一致、低温 EMA `377.2 ms` 收敛与两段式 `DU4→GL16` 精修、65/45/35 MB 滞回与双 CRC32 RLE 快照）。
  - `bench_v62_arm 20`：`FULL_FRAME_BIT_EXACT=1`（`1072×1448 = 1,552,256 px`）；NEON 蓝噪声 `2.14 ms/帧`（QEMU TCG）；NEON `RGB565→Y8` + 128-bit 行指纹 `34.9 ms/帧`（QEMU TCG，真实 Cortex-A9 硬件 NEON 需以真机为准）。
  - `veradroidd` 跨语言读取 `/dev/vda_shm/epdc_ring`：`t0_t1_us=4200 t1_t2_us=20300 t2_t3_us=14500 t3_t4_us=272000 wf=7 pushed=20 coalesced=3 cache_slots=8`；`usb-release --dry-run` 准确识别 11 个 VeraDroid 句柄进程，0 误杀 Kindle 守护进程。
- **阶段二（JNI `T1`/`click_boost` 桥 + 50 页连翻插缝 GC/LUT 压测）**：
  - `STRESS_50PAGES_T0_T3_US`: `p50=39.1 ms`, `p95=39.1 ms`, `p99=39.1 ms`。
  - `STRESS_50PAGES_T3_T4_US`: `p50=284.0 ms`, `p95=300.0 ms`, `p99=300.0 ms`（$\le 320\text{ ms}$）。
  - `GC_DEFERRED=75`, `INTERSTITIAL_GCS=25`, **`STW_AVALANCHES=0`**, **`LUT_COLLISIONS=0`**。
- **阶段三（宿主零 fork 集成 + 防变砖离线门禁）**：
  - `host/boot/lib/watchdog.sh` 与 `usbrelease.sh` 接入 `veradroidd` 零 fork 快路径（无二进制时自动无损回退 POSIX shell）。
  - `tests/test-v62-gate.sh`：**16/16 PASS**；`tests/test-mini-antibrick.sh`：**63/63 PASS**。
- **阶段四（490 MB 内存悬崖 5 轮压测 + 内核 `.ko` 安全状态机）**：
  - 5 轮满载 8 槽（12 MB）→ 40 MB 收缩 2 槽（`MADV_DONTNEED` 归还 9 MB）→ 30 MB 紧急清 0 槽（归还 12 MB）→ 68 MB 恢复 8 槽 + 每轮双 CRC32 RLE 快照完整恢复。
  - `vda_epdc_fastpath.ko` 热区命中、单次消费防连点重刷、看门狗 TTL 超时自动降级全部通过。

## 3. 诚实边界说明

- 以上运行时耗时均为 **QEMU `pw4-w1`（模拟器-only）** 实测，真实 KPW4 硬件 NEON 耗时与低温 EPDC 波形耗时需以真机实测为准。
- 完整的 AOSP 7.1 `system.img` 整树重编与带真机 `vermagic` 的 `vda_epdc_fastpath.ko` 需在对应 AOSP 7.1 构建树与 `4.1.15-lab126` 内核树中完成最终链接。
