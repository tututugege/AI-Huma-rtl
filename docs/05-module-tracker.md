# 05 模块清单

> **本文件由 `scripts/gen_tracker.py`（`make tracker`）生成，不要手改。** 每个原子模块一份设计文档 `docs/modules/<模块>.md`，格式见 [modules/TEMPLATE.md](modules/TEMPLATE.md)，开发流程见总仓库 [docs/WORKFLOW.md](../../docs/WORKFLOW.md) 第 7 节（先写文档再改 RTL，提交前核对）。
> 文件数、行数是实测值；深度来自各文档头部的 `depth:`（单模块综合的结构深度，生成门代理，不是时序；`待测` = 还没量过）。待办见总仓库 [docs/TODO.md](../../docs/TODO.md)。

## 后端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [back_top](modules/back_top.md) | 6/2512 | 142 层 |
| [csr](modules/csr.md) | 11/1145 | 29 层 |
| [dispatch](modules/dispatch.md) | 12/2137 | 12nm 商用工艺 9T (worst-case 角, `0.50ns`) Tier 1：`dispatch` WNS `−0.72 ns` / `35` 级 / `26,165 µm²` / `2,296` FF |
| [exu_ctrl](modules/exu_ctrl.md) | 12/1480 | 17 层 |
| [exu_fu](modules/exu_fu.md) | 23/4433 | 17 层 |
| [ftq_ibuf](modules/ftq_ibuf.md) | 7/2167 | 12nm 商用工艺 9T Tier-2c DC (`compile_ultra`, `clk=0.667 ns`, 4C, `ULVT=0`, `CHAR_TCL_MISSES=0`, DRC `0/0`)：同口径 A/B `759cfba` `52,211.75 µm²` / WNS `-0.4463 ns` (reg2reg `-0.434 ns`, `1.046 ns`) / TNS `-5,987.89 ns` → **`W7.5-C` `48,794.04 µm²` (`-3,417.71 µm²`, `-6.5%`) / WNS `-0.4462 ns` (0 级 IO 下界) / reg2reg `-0.364 ns` (`0.972 ns`, `+70 ps`) / TNS `-5,871.24 ns` (`+116.65 ns`)** |
| [idu](modules/idu.md) | 4/623 | **12nm 商用工艺 9T Tier-2c DC (`compile_ultra`, `clk=0.667 ns`, 4C, `ULVT=0`, `CHAR_TCL_MISSES=0`, DRC `0/0`, Hold `0`)**：同口径 A/B `759cfba` WNS `-0.567 ns` / CPL `0.28 ns` / TNS `-397.35 ns` / `810.88 µm²` → **`W7.5-C` WNS `-0.444 ns` (`+123 ps`) / CPL `0.17 ns` (`-110 ps`) / TNS `-389.62 ns` / `871.38 µm²`**；见第 6 节 |
| [isu](modules/isu.md) | 14/4329 | 12nm 商用工艺 真实 DC |
| [lsu](modules/lsu.md) | 29/8613 | 12nm 商用工艺 正式 Tier-2c DC |
| [prf](modules/prf.md) | 8/3171 | 20 层 |
| [ren](modules/ren.md) | 19/2840 | 12nm 商用工艺 1.5 GHz |
| [rob](modules/rob.md) | 7/1571 | Tier 2c (`wave6_core_tile_dc/char/rob_char.tcl`, `CHAR_TCL_MISSES=0`, 4C 标准 `compile_ultra` + 全 DRC, 12nm 商用工艺 9T `0.667 ns`, `ULVT=0`, `mode=real`) WNS `−0.46 → −0.44 ns` |
| [tlb_mmu](modules/tlb_mmu.md) | 7/1369 | 12nm 商用工艺 RVT+LVT 0.667 ns 权威 Tier 2c/2b |

## 前端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [bpu](modules/bpu.md) | 28/10805 | 12nm 商用工艺 1.5 GHz (`0.667 ns`, `ULVT=0`, `real` SRAM, `TEST1=0/RME=0`)：① `S1a` `bpu_ftb_ex_tage` 4C 标准 DC：`24×1024×32_wm` |
| [front_ctrl](modules/front_ctrl.md) | 1/84 | 5 层 |
| [front_fifos](modules/front_fifos.md) | 1/392 | 13 层 |
| [front_top](modules/front_top.md) | 3/699 | Tier 1 |
| [icache](modules/icache.md) | 14/2381 | Tier 1 28nm 历史工艺 (Yosys+PrimeTime STA, clk=0.65ns, compute-node): icache 77 层 / Total 490,495.9 / WNS -1.24ns (Fmax_T1 0.529 GHz, pt_timing_reg2reg -1.18ns / 0.546 GHz)；front_top 64 层 / Total 2,682,267.5 / WNS -1.82ns (Fmax_T1 0.405 GHz，瓶颈已移出 u_icache) |
| [predecode](modules/predecode.md) | 1/275 | 27 层 |

## 访存子系统

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [axi_cpu_port_adapter](modules/axi_cpu_port_adapter.md) | 2/108 | 9 层 |
| [axi_subsys](modules/axi_subsys.md) | 1/164 | 见 `l2_cache.md` |
| [dcache](modules/dcache.md) | 19/6218 | 12nm 商用工艺 正式 Tier-2c DC |
| [dcache_pf](modules/dcache_pf.md) | 1/517 | 12nm 商用工艺 4C `compile_ultra` |
| [l2_cache](modules/l2_cache.md) | 8/4312 | 12nm 商用工艺 RVT+LVT 0.667 ns (`compile_ultra`, `real` 7 宏, `ULVT=0`, `TEST1=0/RME=0`, `CHAR_TCL_MISSES=0`)：`l2_bingo` |
| [l3_async_cdc](modules/l3_async_cdc.md) | 4/820 | `axi4_async_bridge` |
| [l3_cache](modules/l3_cache.md) | 5/2717 | 12nm 商用工艺 真实 DC |
| [mem_route](modules/mem_route.md) | 4/956 | 12nm 商用工艺 4C `compile_ultra` |
| [peripheral_axi](modules/peripheral_axi.md) | 3/237 | 10 层 |
| [ptw_walk](modules/ptw_walk.md) | 5/1199 | 12nm 商用工艺 8C `compile_ultra` |

## 整核、PMU 与公共代码

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [common](modules/common.md) | 14/1510 | 待测 |
| [core_tile](modules/core_tile.md) | 4/1290 | 待测 |
| [core_top](modules/core_top.md) | 4/860 | 待测 |
| [pmu](modules/pmu.md) | 3/391 | 90 层 |
| [soc_top](modules/soc_top.md) | 1/383 | 仅顶层连线 |

## 全片 SoC 与 AXI4 互联

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [chip_top](modules/chip_top.md) | 17/3689 | soc_xbar 75 层 |
| [soc_axi](modules/soc_axi.md) | 12/2948 | 75 层 |
| [soc_periph](modules/soc_periph.md) | 8/1375 | bootrom 27 / sram 23 / clint 26 / plic 72 / uart 20 / sysctrl 11 层 |

合计（各文档的目录有重叠时会重复计数）：322 个文件，80720 行。
