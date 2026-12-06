# Contributing

感谢参与 VeraDroid Mini KPW4 优化层维护与上游协作！提交改动前请遵循以下工程规范：

## 1. 上游协作与补丁原则
- 所有针对上游 VeraDroid 的修改须保持**幂等性**（`patch/patch-mini-v4-*.sh` 重复运行不叠加）。
- 尽量将变更拆分为最小可独立审阅的补丁，便于上游按需合入。

## 2. Shell 与 C 代码规范
- 所有设备端脚本必须使用严格 **POSIX sh**（`#!/bin/sh`），禁止 bashism（数组、`[[ ]]`、`local`、进程替换）。
- 改动脚本后必须通过 `sh -n <file>` 语法检查。
- `src/vdshim/libvdshim.so` 必须保持纯 `@LIBC` 动态符号依赖且 **`IDIV_COUNT=0`**（Cortex-A9 无硬件整数除法指令）。

## 3. 安全与隐私底线
- **严禁提交**任何私钥、公钥、设备序列号、个人账号信息或个人数据（`hostkey_*`、`my-public-keys.txt`、`workers.json`、`settings.test`、`*.img` 等均已加入 `.gitignore`）。

## 4. 测试要求
- 提交前请确保离线回归测试全部通过：
  ```sh
  sh tests/test-mini-antibrick.sh
  ```
- 性能与延迟类结论需注明 **模拟器-only** 或 **真机实测**，并以 `/proc/uptime` 或单调时钟为准。
