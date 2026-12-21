---
module: axi_subsys
area: memsys
rtl: rtl/memsys/axi_subsys
model: trace-model AxiSubsystem.cpp、include/AxiSubsystem.h（调度单元 `axi`，类 `AxiSubsystem`）
status: 独立/遗留两级缓存串联包装（现行整核层次已于 `rtl/tapeout-hier` 改为 `core_tile_mem` → `axi4_async_bridge` → `l3_subsys`）
depth: 见 [l2_cache.md](l2_cache.md)（76 宏）与 [l3_cache.md](l3_cache.md)（132 宏）；`axi_subsys` 顶层本身为纯连线无时序状态
---

# axi_subsys 设计文档

## 1. 职责

`l2_cache`（1 MiB 4-bank 私有 L2，见 [l2_cache.md](l2_cache.md)）与 `l3_cache`（16 MiB 4-slice 共享 L3，见 [l3_cache.md](l3_cache.md)）之间的独立两级缓存串联包装模块，仅做 256-bit AXI4 内部连线与端口转发，无时序状态。

> **架构层次提示（`rtl/tapeout-hier`）**：原 `mem_top` / `mem_axi.sv` 已退役，现行活跃整核与 SoC（`soc_top.sv` / `chip_top.sv`）**不**再实例化 `axi_subsys`；活跃连接路径为：
> `core_tile`（内部 `core_tile_mem` `u_l2_subsys` → `u_l2` `l2_cache`）→ `axi4_async_bridge`（`u_l2_l3_cdc`）→ `l3_subsys`（`u_l3_subsys` → `u_l3` `l3_cache`），详见 [l3_async_cdc.md](l3_async_cdc.md)。
> `axi_subsys.sv` 仅作为独立/遗留单时钟包装保留（仍带未使用的 `phase0` 输入端口并绑入 `unused_ok`）。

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

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `axi_subsys.sv` | 162 | 端口声明 + `l2_cache` / `l3_cache` 实例与 256-bit AXI4 内部连线 |

## 3. 接口

暴露核侧 4R/2W 主口（`m_rd[0..3]`、`m_wr[0..1]`，含 `m_rd[2]` = `MASTER_PTW_R` 与 `m_rd_dcache_pc_hash`）及片外 256-bit AXI4 DDR 主口（`d_*`，详见 [l2_cache.md](l2_cache.md)、[l3_cache.md](l3_cache.md)）。

## 4. 验证

- `scripts/lint.sh rtl/memsys/axi_subsys` 独立 lint 0 告警/错误；
- 整核门禁验证的是平级的 `core_tile_mem` + `axi4_async_bridge` + `l3_subsys`（`fm_gate.sh` 78/78 0 周期差、`soc_gate.sh` 10/10 PASS、Linux 26/26 窗 PT/UP 逐拍全等）。

## 5. 变更记录

- 2026-12-15（`rtl/tapeout-hier`）：`mem_top` / `mem_axi.sv` 退役；整核路径切换为 `core_tile_mem` + `axi4_async_bridge` + `l3_subsys`，本模块保留为独立/遗留包装。
- 2026-12-01（`rtl/l2-l3-hier`）：移除旧单引擎 `axi_interconnect + axi_llc`，升级为 `l2_cache`（1 MiB 4-bank 真 1RW）+ `l3_cache`（16 MiB 4-slice 真 1RW）两级串接架构。
