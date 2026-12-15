# 05 模块清单

> **本文件由 `scripts/gen_tracker.py`（`make tracker`）生成，不要手改。** 每个原子模块一份设计文档 `docs/modules/<模块>.md`，格式见 [modules/TEMPLATE.md](modules/TEMPLATE.md)，开发流程见总仓库 [docs/WORKFLOW.md](../../docs/WORKFLOW.md) 第 7 节（先写文档再改 RTL，提交前核对）。
> 文件数、行数是实测值；深度来自各文档头部的 `depth:`（单模块综合的结构深度，生成门代理，不是时序；`待测` = 还没量过）。待办见总仓库 [docs/TODO.md](../../docs/TODO.md)。

## 后端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [back_top](modules/back_top.md) | 5/1505 | 142 层 |
| [csr](modules/csr.md) | 10/736 | 29 层 |
| [dispatch](modules/dispatch.md) | 12/1797 | SMIC 12nm 9T (`ssg_v0p72_-40c_ccs`, `0.50ns`) Tier 1：`dispatch` WNS `−0.72 ns` / `35` 级 / `26,165 µm²` / `2,296` FF |
| [exu_ctrl](modules/exu_ctrl.md) | 12/1377 | 17 层 |
| [exu_fu](modules/exu_fu.md) | 23/3531 | 17 层 |
| [ftq_ibuf](modules/ftq_ibuf.md) | 8/1027 | TSMC 28nm DC |
| [idu](modules/idu.md) | 4/520 | **19 层 / 6,595 cells** |
| [isu](modules/isu.md) | 14/3566 | SMIC 12nm 真实 DC |
| [lsu](modules/lsu.md) | 30/5953 | SMIC 12nm 真实 DC |
| [prf](modules/prf.md) | 7/1020 | 20 层 |
| [ren](modules/ren.md) | 19/2604 | SMIC 12nm 1.5 GHz |
| [rob](modules/rob.md) | 7/1312 | Tier 2c (`rob_char.tcl`, `CHAR_TCL_MISSES=0`, 4C 标准 `compile_ultra` + 全 DRC, SMIC 12nm 9T `0.667 ns`, `SMIC12_ULVT=0`) WNS `−0.5891 → −0.5815 ns` |
| [tlb_mmu](modules/tlb_mmu.md) | 7/982 | SMIC 12nm RVT+LVT 0.667 ns 权威 Tier 2c/2b |

## 前端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [bpu](modules/bpu.md) | 19/4657 | SMIC 12nm 1.5 GHz (`0.667 ns`, `dc-ultra-fast`, `real` SRAM)：`bpu` WNS −0.37 ns / CPL 0.98 ns / TNS −20,286 |
| [front_ctrl](modules/front_ctrl.md) | 1/79 | 5 层 |
| [front_fifos](modules/front_fifos.md) | 1/99 | 13 层 |
| [front_top](modules/front_top.md) | 3/590 | Tier 1 |
| [icache](modules/icache.md) | 14/2101 | Tier 1 TSMC 28nm (Yosys+PrimeTime STA, clk=0.65ns, compute-node): icache 77 层 / Total 490,495.9 / WNS -1.24ns (Fmax_T1 0.529 GHz, pt_timing_reg2reg -1.18ns / 0.546 GHz)；front_top 64 层 / Total 2,682,267.5 / WNS -1.82ns (Fmax_T1 0.405 GHz，瓶颈已移出 u_icache) |
| [predecode](modules/predecode.md) | 1/260 | 27 层 |

## 访存子系统

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [axi_cpu_port_adapter](modules/axi_cpu_port_adapter.md) | 2/108 | 9 层 |
| [axi_subsys](modules/axi_subsys.md) | 1/158 | 见 `l2_cache.md` |
| [dcache](modules/dcache.md) | 18/4885 | SMIC 12nm 1.5 GHz (`0.667 ns`, `dc-ultra-fast`, `real` 40 宏)：`dcache` WNS −0.41 ns / CPL 1.03 ns / TNS −17,453 |
| [dcache_pf](modules/dcache_pf.md) | 1/205 | 75 层 |
| [l2_cache](modules/l2_cache.md) | 8/3842 | SMIC 12nm RVT+LVT 0.667 ns Tier 2c |
| [l3_async_cdc](modules/l3_async_cdc.md) | 4/794 | `axi4_async_bridge` |
| [l3_cache](modules/l3_cache.md) | 5/2609 | SMIC 12nm 真实 DC |
| [mem_route](modules/mem_route.md) | 4/911 | 9 层 |
| [mem_top](modules/mem_top.md) | 0/0 | 已退役 |
| [peripheral_axi](modules/peripheral_axi.md) | 3/237 | 10 层 |
| [ptw_walk](modules/ptw_walk.md) | 5/774 | 44 层 |

## 整核、PMU 与公共代码

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [common](modules/common.md) | 14/1371 | 待测 |
| [core_tile](modules/core_tile.md) | 4/1172 | 待测 |
| [core_top](modules/core_top.md) | 4/915 | 待测 |
| [pmu](modules/pmu.md) | 3/366 | 90 层 |
| [soc_top](modules/soc_top.md) | 1/266 | 仅顶层连线 |

## 全片 SoC 与 AXI4 互联

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [chip_top](modules/chip_top.md) | 17/3607 | soc_xbar 75 层 |
| [soc_axi](modules/soc_axi.md) | 12/2939 | 75 层 |
| [soc_periph](modules/soc_periph.md) | 8/1369 | bootrom 27 / sram 23 / clint 26 / plic 72 / uart 20 / sysctrl 11 层 |

合计（各文档的目录有重叠时会重复计数）：311 个文件，60244 行。
