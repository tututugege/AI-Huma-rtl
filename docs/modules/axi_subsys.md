---
module: axi_subsys
area: memsys
rtl: rtl/memsys/axi_subsys
model: trace-model AxiSubsystem.cpp、include/AxiSubsystem.h（调度单元 `axi`，类 `AxiSubsystem`；阶段 `comb_begin`、`comb_outputs`、`comb_inputs`、`seq`）
status: Phase 3 已验证（rtl/l2-l3-hier：lint 0/0，fm_gate 77/77 0 周期差 0 SVA，soc_gate 11/11，rv64gc Linux 26/26 窗 104M 拍 PT/UP 逐拍全等、0 FM 错误）
depth: 见 `l2_cache.md`（单 bank `2.727 mm²` / 67 宏）与 `l3_cache.md`（单 slice `17.583 mm²` / 1,056 宏 + `l3_stream_pf` `0.064 mm²`）；`axi_subsys` 顶层本身为纯连线无时序状态
---

# axi_subsys 设计文档

## 1. 职责

核外三级缓存互连子系统的 RTL 顶层：串接 `l2_cache`（1 MiB 4-bank 私有 L2，见 `l2_cache.md`）与 `l3_cache`（16 MiB 4-slice 共享 L3，见 `l3_cache.md`），对外暴露两组严格 Moore 边界：
- **核侧 4 读 2 写主口**（`m_rd[0..3]`、`m_wr[0..1]`，含 `m_rd[2]` = `MASTER_PTW_R` 与 L1D `m_rd_dcache_pc_hash`）；
- **片外 256-bit AXI4 DDR 主口**（`d_*`，AR / R / AW / W / B 通道）。

本模块本身无时序状态，仅负责 `l2_cache` 与 `l3_cache` 之间的 256-bit AXI4 连线与端口转发。由 `rtl/memsys/mem_top/mem_axi.sv` 实例化（`u_axi`）。

## 2. 结构

```
 m_rd[4] / m_wr[2] ─► l2_cache (u_l2, 1 MiB 4-bank 1RW)
                           │  256-bit AXI4 (l2_d_*)
                           ▼
                      l3_cache (u_l3, 16 MiB 4-slice 1RW)
                           │  256-bit AXI4 (d_*)
                           ▼
                      DDR 从口（SimDDR / 片上总线）
```

| 文件 | 职责 |
| --- | --- |
| `axi_subsys.sv` | 端口声明 + `l2_cache` / `l3_cache` 实例与 256-bit AXI4 内部连线 |

## 3. 接口

与 `mem_axi.sv` 及 `soc_top.sv` 保持一致的 4R/2W 核侧端口 + 256-bit AXI4 DDR 端口（详见 `l2_cache.md`、`l3_cache.md`）。

## 4. 验证

- `scripts/lint.sh rtl/memsys/axi_subsys`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh` 0 告警/错误；
- `SOC_FM=1 SOC_ASSERT=1` 跑 `fm_gate.sh` 77/77 全通过且 0 周期偏差、`soc_gate.sh` 通过、Linux 26 窗对齐通过。

## 5. 变更记录

- 2026-12-01（`rtl/l2-l3-hier`）：移除旧单引擎 `axi_interconnect + axi_llc`，升级为 `l2_cache`（1 MiB 4-bank 真 1RW）+ `l3_cache`（16 MiB 4-slice 真 1RW）两级串接架构。
