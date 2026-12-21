# 05 模块清单

> **本文件由 `scripts/gen_tracker.py`（`make tracker`）生成，不要手改。** 每个原子模块一份设计文档 `docs/modules/<模块>.md`，格式见 [modules/TEMPLATE.md](modules/TEMPLATE.md)，开发流程见总仓库 [docs/WORKFLOW.md](../../docs/WORKFLOW.md) 第 7 节（先写文档再改 RTL，提交前核对）。
> 文件数、行数是实测值；深度来自各文档头部的 `depth:`（单模块综合的结构深度，生成门代理，不是时序；`待测` = 还没量过）。待办见总仓库 [docs/TODO.md](../../docs/TODO.md)。

## 后端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [back_top](modules/back_top.md) | 5/1488 | 142 层 |
| [csr](modules/csr.md) | 10/810 | 29 层 |
| [dispatch](modules/dispatch.md) | 12/2016 | 12nm 商用工艺 9T (worst-case 角, `0.50ns`) Tier 1：`dispatch` WNS `−0.72 ns` / `35` 级 / `26,165 µm²` / `2,296` FF |
| [exu_ctrl](modules/exu_ctrl.md) | 12/1375 | 17 层 |
| [exu_fu](modules/exu_fu.md) | 23/3659 | 17 层 |
| [ftq_ibuf](modules/ftq_ibuf.md) | 7/1754 | 12nm 商用工艺 9T DC (`dc-ultra`, `clk=0.50 ns`, 4C, `ULVT=0`)：同口径 A/B `main` `64,038.2 µm²` (Noncomb `19,395.3 µm²`) / WNS `-0.24 ns` (reg2reg `-0.23 ns`) → **EXP-109 `60,545.1 µm²` (`-3,493.1 µm²`, `-5.5%`; Noncomb `16,562.9 µm²`, `-14.6%`) / WNS `-0.30 ns` (reg2reg `-0.29 ns`)** |
| [idu](modules/idu.md) | 4/521 | **19 层 / 6,595 cells** |
| [isu](modules/isu.md) | 14/4166 | 12nm 商用工艺 真实 DC |
| [lsu](modules/lsu.md) | 28/6738 | 12nm 商用工艺 正式 Tier-2c DC |
| [prf](modules/prf.md) | 7/1474 | 20 层 |
| [ren](modules/ren.md) | 19/2720 | 12nm 商用工艺 1.5 GHz |
| [rob](modules/rob.md) | 7/1371 | Tier 2c (`rob_char.tcl`, `CHAR_TCL_MISSES=0`, 4C 标准 `compile_ultra` + 全 DRC, 12nm 商用工艺 9T `0.667 ns`, `ULVT=0`) WNS `−0.5891 → −0.5815 ns` |
| [tlb_mmu](modules/tlb_mmu.md) | 7/1334 | 12nm 商用工艺 RVT+LVT 0.667 ns 权威 Tier 2c/2b |

## 前端

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [bpu](modules/bpu.md) | 25/8913 | 12nm 商用工艺 1.5 GHz (`0.667 ns`, Tier 2c DC 8C 标准 `compile_ultra`, `real` SRAM, `ULVT=0`, `TEST1=0/RME=0`, `bpu_char_s3.tcl`, `CHAR_TCL_MISSES=0`)：同口径 BASE `3cdd0d4` (`AFTB-4K 8w + 4-slot uFTB-256`) WNS −0.3361 ns (`−0.34 ns` QoR) / CPL 0.9442 ns / TNS −11,690.3 ns / 126 宏 / 938.1k µm² (`u_ftb0` 55.1k) / DRC 1/1 → **`rtl/bpu-smart-uftb` (`Compact 2-Slot uFTB-256 32×8w + AFTB_PRIO=1 + EXCL3`) WNS −0.3156 ns (`−0.32 ns` QoR, `+20.5 ps` 更快) / CPL 0.9212 ns / TNS −11,106.3 ns (`−5.0%`) / 126 宏 / 920.8k µm² (`−17.3k µm²`, stdcell `−8.7%`, `u_ftb0` 38.0k `−31.0%`) / DRC `0/0`**，见第 6.1 节 |
| [front_ctrl](modules/front_ctrl.md) | 1/84 | 5 层 |
| [front_fifos](modules/front_fifos.md) | 1/255 | 13 层 |
| [front_top](modules/front_top.md) | 3/609 | Tier 1 |
| [icache](modules/icache.md) | 14/2164 | Tier 1 28nm 历史工艺 (Yosys+PrimeTime STA, clk=0.65ns, compute-node): icache 77 层 / Total 490,495.9 / WNS -1.24ns (Fmax_T1 0.529 GHz, pt_timing_reg2reg -1.18ns / 0.546 GHz)；front_top 64 层 / Total 2,682,267.5 / WNS -1.82ns (Fmax_T1 0.405 GHz，瓶颈已移出 u_icache) |
| [predecode](modules/predecode.md) | 1/227 | 27 层 |

## 访存子系统

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [axi_cpu_port_adapter](modules/axi_cpu_port_adapter.md) | 2/108 | 9 层 |
| [axi_subsys](modules/axi_subsys.md) | 1/162 | 见 `l2_cache.md` |
| [dcache](modules/dcache.md) | 19/5912 | 12nm 商用工艺 正式 Tier-2c DC |
| [dcache_pf](modules/dcache_pf.md) | 1/486 | 12nm 商用工艺 正式 Tier-2c DC |
| [l2_cache](modules/l2_cache.md) | 8/4149 | 12nm 商用工艺 RVT+LVT 0.667 ns (`compile_ultra`, `real` 76 宏, `ULVT=0`, `TEST1=0/RME=0`, `CHAR_TCL_MISSES=0`)：Bundle A `l2_cache` |
| [l3_async_cdc](modules/l3_async_cdc.md) | 4/810 | `axi4_async_bridge` |
| [l3_cache](modules/l3_cache.md) | 5/2705 | 12nm 商用工艺 真实 DC |
| [mem_route](modules/mem_route.md) | 4/947 | 12nm 商用工艺 独立 4C Tier-2c DC |
| [mem_top](modules/mem_top.md) | 0/0 | 已退役 |
| [peripheral_axi](modules/peripheral_axi.md) | 3/237 | 10 层 |
| [ptw_walk](modules/ptw_walk.md) | 5/1167 | 12nm 商用工艺 独立 4C Tier-2c DC |

## 整核、PMU 与公共代码

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [common](modules/common.md) | 14/1408 | 待测 |
| [core_tile](modules/core_tile.md) | 4/1186 | 待测 |
| [core_top](modules/core_top.md) | 4/741 | 待测 |
| [pmu](modules/pmu.md) | 3/366 | 90 层 |
| [soc_top](modules/soc_top.md) | 1/266 | 仅顶层连线 |

## 全片 SoC 与 AXI4 互联

| 模块 | RTL（文件/行） | 深度 |
| --- | --- | --- |
| [chip_top](modules/chip_top.md) | 17/3610 | soc_xbar 75 层 |
| [soc_axi](modules/soc_axi.md) | 12/2942 | 75 层 |
| [soc_periph](modules/soc_periph.md) | 8/1373 | bootrom 27 / sram 23 / clint 26 / plic 72 / uart 20 / sysctrl 11 层 |

合计（各文档的目录有重叠时会重复计数）：315 个文件，70253 行。
