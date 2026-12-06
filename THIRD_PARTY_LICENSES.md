# Third-Party Licenses & Upstream Attribution

This repository contains original KPW4 optimization patches, tooling, and tests licensed under the **Apache License 2.0** (see `LICENSE`), alongside modified files derived from upstream projects that retain their original licenses:

1. **VeraDroid Upstream Host Scripts (`host/boot/lib/*.sh`)**
   - Upstream author & projects: [AJie (@xyc0677)](https://github.com/xyc0677) — [veradroid](https://github.com/xyc0677/veradroid) / [veradroid-mini](https://github.com/xyc0677/veradroid-mini) ([veradroid.wenjin.jp/mini](https://veradroid.wenjin.jp/mini))
   - Files carrying an explicit `SPDX-License-Identifier: GPL-3.0-or-later` header (e.g., `host/boot/lib/watchdog.sh`) remain licensed under **GPL-3.0-or-later**.
   - `src/vdshim/vdshim_v4.c` is derived from upstream `vdshim.c` (`Apache-2.0`).

2. **Dropbear SSH (Bundled in Release Tarball Only)**
   - The `v4.5` GitHub Release binary overlay includes prebuilt ARMhf `dropbear` and `dropbearkey` binaries (`kindlehf`) to enable port-2222 public-key rescue SSH on KPW4 devices lacking jailbreak dropbear.
   - Dropbear is licensed under the **MIT License** (Copyright (c) 2002-2024 Matt Johnston).
