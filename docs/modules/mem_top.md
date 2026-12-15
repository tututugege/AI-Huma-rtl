---
module: mem_top
area: memsys
rtl: 已退役（迁至 core_tile 与 l3_subsys）
model: 已退役，请查阅 core_tile.md 与 l3_async_cdc.md
status: 已退役（2026-12-15 rtl/tapeout-hier）
depth: 已退役
---

# mem_top（已退役）

`rtl/memsys/mem_top/mem_top.sv`（及历史 `mem_axi.sv`）已于 2026-12-15（`rtl/tapeout-hier`）正式退役删除，原职责按真实流片物理分区重组为两级平级结构：

- **纯 `clk_core` 物理分区（`core_tile`）**：整合 `core_top` + `mem_route` + `ptw_walk` + `dcache` + `mem_periph_wrap`（含 `mem_mmio_axi`）+ `core_tile_mem`（`l2_cache` + `axi_cpu_port_adapter`），详见 [core_tile.md](core_tile.md)。
- **平级 `clk_uncore` 共享 L3 分区（`l3_subsys`）与 5 通道 CDC 桥（`axi4_async_bridge`）**：在 `chip_top.sv` 与 `soc_top.sv` 中提升为与 `u_core_tile` 平级，详见 [l3_async_cdc.md](l3_async_cdc.md) 与 [chip_top.md](chip_top.md)。
