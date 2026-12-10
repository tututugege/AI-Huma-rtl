# 05 模块清单

> **本文件由 `scripts/gen_tracker.py`（`make tracker`）生成，不要手改。** 每个原子模块一份设计文档 `docs/modules/<模块>.md`，格式见 [modules/TEMPLATE.md](modules/TEMPLATE.md)，开发流程见总仓库 [docs/WORKFLOW.md](../../docs/WORKFLOW.md) 第 7 节（先写文档再改 RTL，提交前核对）。
> 文件数、行数是实测值；深度来自各文档头部的 `depth:`（单模块综合的结构深度，生成门代理，不是时序；`待测` = 还没量过）。待办见总仓库 [docs/TODO.md](../../docs/TODO.md)。

## 后端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [back_top](modules/back_top.md) | 5/1431 | 142 层 |
| [csr](modules/csr.md) | 10/736 | 29 层 |
| [dispatch](modules/dispatch.md) | 12/1274 | SMIC 12nm 9T (`ssg_v0p72_-40c_ccs`, `0.50ns`) Tier 1：`dispatch` WNS `−0.72 ns` / `35` 级 / `26,165 µm²` / `2,296` FF |
| [exu_ctrl](modules/exu_ctrl.md) | 12/1374 | 17 层 |
| [exu_fu](modules/exu_fu.md) | 23/3507 | 17 层 |
| [ftq_ibuf](modules/ftq_ibuf.md) | 8/1025 | TSMC 28nm DC |
| [idu](modules/idu.md) | 4/520 | **19 层 / 6,595 cells** |
| [isu](modules/isu.md) | 14/3004 | SMIC 12nm 真实 DC |
| [lsu](modules/lsu.md) | 29/5389 | SMIC 12nm 真实 DC |
| [prf](modules/prf.md) | 7/716 | 20 层 |
| [ren](modules/ren.md) | 19/2177 | 91 层 |
| [rob](modules/rob.md) | 6/1037 | 65 层 |
| [tlb_mmu](modules/tlb_mmu.md) | 7/842 | TSMC 28nm HPC+ DC `tlb_mmu_bb` WNS `−0.03 ns` |

## 前端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [bpu](modules/bpu.md) | 19/3953 | SMIC 12nm 1.5 GHz (`0.667 ns`, `dc-ultra-fast`, `real` SRAM)：`bpu` WNS −0.37 ns / CPL 0.98 ns / TNS −20,286 |
| [front_ctrl](modules/front_ctrl.md) | 1/79 | 5 层 |
| [front_fifos](modules/front_fifos.md) | 1/99 | 13 层 |
| [front_top](modules/front_top.md) | 3/587 | Tier 1 |
| [icache](modules/icache.md) | 13/1934 | Tier 1 TSMC 28nm (Yosys+PrimeTime STA, clk=0.65ns, compute-node): icache 77 层 / Total 490,495.9 / WNS -1.24ns (Fmax_T1 0.529 GHz, pt_timing_reg2reg -1.18ns / 0.546 GHz)；front_top 64 层 / Total 2,682,267.5 / WNS -1.82ns (Fmax_T1 0.405 GHz，瓶颈已移出 u_icache) |
| [predecode](modules/predecode.md) | 1/273 | 27 层 |

## 访存子系统

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [axi_cpu_port_adapter](modules/axi_cpu_port_adapter.md) | 2/150 | 9 层 |
| [axi_subsys](modules/axi_subsys.md) | 1/157 | 见 `l2_cache.md` |
| [dcache](modules/dcache.md) | 18/3935 | SMIC 12nm 1.5 GHz (`0.667 ns`, `dc-ultra-fast`, `real` 40 宏)：`dcache` WNS −0.41 ns / CPL 1.03 ns / TNS −17,453 |
| [dcache_pf](modules/dcache_pf.md) | 1/196 | 75 层 |
| [l2_cache](modules/l2_cache.md) | 8/3283 | Tier 1 28nm 真 1RW 2.727 mm²/bank / WNS −2.97 ns |
| [l3_cache](modules/l3_cache.md) | 4/2293 | SMIC 12nm 真实 DC |
| [mem_route](modules/mem_route.md) | 4/471 | 9 层 |
| [mem_top](modules/mem_top.md) | 5/1156 | 待测 |
| [peripheral_axi](modules/peripheral_axi.md) | 3/239 | 10 层 |
| [ptw_walk](modules/ptw_walk.md) | 5/772 | 44 层 |

## 整核、PMU 与公共代码

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [common](modules/common.md) | 12/1181 | 待测 |
| [core_top](modules/core_top.md) | 4/859 | 待测 |
| [pmu](modules/pmu.md) | 3/366 | 90 层 |
| [soc_top](modules/soc_top.md) | 1/191 | 仅顶层连线 |

## 全片 SoC 与 AXI4 互联

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [chip_top](modules/chip_top.md) | 17/3327 | soc_xbar 75 层 |
| [soc_axi](modules/soc_axi.md) | 12/2879 | 75 层 |
| [soc_periph](modules/soc_periph.md) | 8/1367 | bootrom 27 / sram 23 / clint 26 / plic 72 / uart 20 / sysctrl 11 层 |

合计（各文档的目录有重叠时会重复计数）：302 个文件，52779 行。
