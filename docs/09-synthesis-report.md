# 09 综合报告（TSMC 28nm HPC+ Synopsys DC 权威签核 + Yosys 快速代理）

> 早期 Yosys 通用门历史记录（§1–14，2026-11-05 ~ 11-21）已归档至 [archive/09-synthesis-report-yosys-history.md](archive/09-synthesis-report-yosys-history.md)。
> - **权威工艺签核**：Synopsys DC `W-2024.09-SP2` + TSMC 28nm HPC+（`ssg0p81v125c`, 12T SVT+LVT, `CLK=0.50ns / 2.0GHz`, `compile_ultra`）。
> - **分钟级快速代理**：`eda-04`~`10` 上 Yosys + `yosys-slang`（`SYNTH_ABC="strash;balance;map"`，大存储加 `SYNTH_NO_MEMPRIO=1`，脚本见 [../scripts/synth_depth.sh](../scripts/synth_depth.sh)）。
> - **注意（2026-11-28）**：本文所有数字都早于 SRAM 复位清扫（`rtl/common/sram`：每个 SRAM 包装多一个地址计数器和写口选择，整核复位经 `ttg_rst_sweep` 延长，见 `docs/modules/common.md` 4.1 节），之后还没有重新综合。§20 起提到的 `-DSRAM_BLACKBOX` 在现在的 RTL 里已没有对应的 `ifdef`（真宏用 `-DSYNTH_TSMC28_SRAM`），只剩 `scripts/run_tier1_yosys_pt.sh`、`run_tier2_dc_fast.sh` 还在传。

## 15. TSMC 28nm HPC+ Synopsys DC 时序基线与第一轮优化（EXP-062，2026-11-24）

### 15.1 工艺库与约束口径（权威签核标准）

从本阶段起，以 **Synopsys Design Compiler (`W-2024.09-SP2`) + TSMC 28nm HPC+ 标准单元库** 作为权威时序签核口径，Yosys（`SYNTH_ABC="strash;balance;map"`）仅作分钟级快速迭代代理：
- **工艺角与标准单元库**：`tcbn28hpcplusbwp12t40p140ssg0p81v125c.db`（12T SVT, worst-case `0.81V / 125°C`）+ `tcbn28hpcplusbwp12t40p140lvtssg0p81v125c.db`（12T LVT）
- **时序约束**：`CLK = 0.50 ns`（目标 `2.0 GHz`），`clock_uncertainty = 0.03 ns`，`input_delay = output_delay = 0.05 ns`，`compile_ultra`
- **脚本存档**：`/nfs_global/S/houruyao/dc28_check/{run_dc.sh, list_files.py}`（`list_files.py` 按 `::` 引用做包拓扑排序，解决 DC 按字母顺序读包失败）；同步修复 `div_core.sv` 与 `bpu_spec.sv` 两处 DC Presto 函数返回值直接切片语法。

### 15.2 全核主要模块 TSMC 28nm DC 时序基线（优化前，22 模块）

| 模块 | WNS (ns) | 估算 Fmax (GHz) | 逻辑级数 (lvl) | Cell Area (um²) | 关键路径 / 状态 |
|---|---:|---:|---:|---:|---|
| **`dcache_pf`** | **−2.23** | **0.37** | **172** | 184,092 | **#1 瓶颈**：`berti_tab` 串行 16 项 `pick_slot` + 同拍 `srch → trig` 旁路 + `berti_hist` 三级 CAM 旁路 |
| **`bpu_spec`** | **−0.87** | **0.73** | **69** | 154,490 | **#2 瓶颈**：8 宽串行 `ras_push/pop` + `arch_q` 1024b 环形桶形移位 + `aras_q → st_q` 拷贝 |
| **`lsu`** | **−0.71** | **0.83** | **55** | 829,493 | **#3 瓶颈（第二轮）**：`u_rp/rp_ldq_q → u_l1b/pl12_q[cand]`、`sta_info_q → u_ldq/f_q[rwait]` |
| **`bpu_eval`** | **−0.69** | **0.84** | **69** | 25,652 | **#4 瓶颈（第二轮）**：S2 双块校验与选择链 |
| **`ren`** | **−0.45** | **1.05** | **49** | 144,202 | **#5 瓶颈**：`ren_log` 32:1+8:1 mux → commit freelist；第二轮考虑两级流水冲 1.5+ GHz |
| **`axi_llc_bop`** | **−0.45** | **1.05** | **51** | 45,272 | **#5 瓶颈**：26 项串行最大分数链 + `rr_tag_q` (256:1 mux) 串行候选/去重检查 |
| **`dcache_mshr`** | **−0.37** | **1.15** | **54** | 99,463 | 8 级串行 `ttg_first_set` 分配链（Yosys 123 层） |
| `isu` | −0.23 | 1.37 | 28 | 608,221 | 健康（单周期整数选择-唤醒环） |
| `dcache_wb` | −0.17 | 1.49 | 34 | 80,778 | 健康 |
| `idu` | −0.15 | 1.54 | 35 | 18,196 | 健康 |
| `rob` | −0.11 | 1.64 | 35 | 521,086 | 健康 |
| `div_unit` | −0.10 | 1.67 | 37 | 11,016 | 健康（Radix-16 双 Radix-4） |
| `pre_idu_queue` | −0.05 | 1.82 | 20 | 1,684,992 | 健康（面积含寄存器化 ibuf，后续可换 SRAM） |
| `mul_unit` | −0.04 | 1.85 | 21 | 40,926 | 健康（Radix-4 Booth） |
| `dispatch` | −0.03 | 1.89 | 25 | 77,718 | 健康 |
| `tlb_mmu` | −0.03 | 1.89 | 25 | 57,685 | 健康 |
| `dcache_s1` | 0.00 | ≥2.00 | 17 | 14,592 | 满 2.0 GHz |
| `dcache_s2_ld` | 0.00 | ≥2.00 | 21 | 1,720 | 满 2.0 GHz |
| `dcache_s2_st` | 0.00 | ≥2.00 | 21 | 398 | 满 2.0 GHz |
| `icache_ctl` | 0.00 | ≥2.00 | 12 | 7,452 | 满 2.0 GHz |
| `icache_itlb` | 0.00 | ≥2.00 | 20 | 46,683 | 满 2.0 GHz |
| `bpu_ctl` | +0.10 | ≥2.50 | 13 | 595 | 满 2.0 GHz |

> 注：`exu_ctrl` 触发 DC 内部断言 `(VER-37)`（`exu_ctrl_pkg.sv:205`），待第二轮单独定位。

### 15.3 第一轮时序优化结果（EXP-062，5 模块优化前后 DC 28nm & Yosys 对比）

| 模块 | DC WNS (ns) 改前 → 改后 | DC Fmax (GHz) 改前 → 改后 | DC 逻辑级数 | DC Area (um²) | Yosys 深度代理 | 关键改动 |
|---|---|---|---:|---:|---:|---|
| **`dcache_pf`** | **−2.23 → −0.35** | **0.37 → 1.18 (+3.19×)** | **172 → 53** | **184,092 → 147,594 (−19.8%)** | **384 → 75 (−80.5%)** | 4 级流水化（`hist → srch_r_q → tab_s1 → t1_q → tab_s2 → gen`）+ 4 级并行 Top-2 锦标赛树 + 去 `srch→trig` 与 `pfi_en→fill→pf_hit` 同拍旁路；`trace-model` 同步，**SPEC06 INT 386 点反涨 `+0.51%`** |
| **`axi_llc_bop`** | **−0.45 → −0.18** | **1.05 → 1.47 (+1.40×)** | **51 → 42** | 45,272 → 46,209 | **291 → 75 (−74.2%)** | 5 级二进制最大分数树 + 3 路候选地址/去重与 `rr_tag_q` (256:1 mux) 并行预计算（0 周期变化） |
| **`bpu_spec`** | **−0.87 → −0.66** | **0.73 → 0.86 (+1.18×)** | **69 → 41** | 154,490 → 156,084 | — | 3 级 Kogge-Stone 钳位前缀并行 RAS + 128-bit 线性移位寄存器 `arch_sr_q` 替代 1024b 环形 `arch_q` 消除 `M_ARCH` 桶形移位器（0 周期变化；余下路径为 `aras_q[cnt] → st_q`） |
| **`ren`** | **−0.45 → −0.36** | **1.05 → 1.16 (+1.10×)** | **49 → 48** | 144,202 → 144,365 | 91 | `ren_ckpt_ctl` 提前输出 `rd_base_next`，`ren_log` 在 `T-1` 拍预寄存 8 项读窗 `rd_slot_q[0..7]` 移出提交→空闲表关键路径（0 周期变化） |
| **`dcache_mshr`** | −0.37 → −0.37（reg2reg −0.35） | 1.15 → 1.15（reg2reg 1.18） | 54 | 99,463 | **123 → 99 (<100)** | `dcache_mshr_alloc` 8 级串行 `ttg_first_set` 改 `ttg_pick_k(16,8)` + 并行 `ttg_popcount`（0 周期变化，跌破 Yosys 100 层红线） |

## 16. 第二轮 TSMC 28nm HPC+ DC 时序优化（EXP-063，2026-11-24）

同口径 Synopsys DC (`W-2024.09-SP2`, TSMC 28nm HPC+ `ssg0p81v125c`, 12T SVT+LVT, `CLK=0.50 ns / 2.0 GHz`, `compile_ultra`) 攻克 `bpu_eval`、`bpu_spec`、`lsu` 并修复 `exu_ctrl` DC `(VER-37)` 补齐全部 23/23 核心模块实测数据：

| 模块 | DC WNS (ns) 改前 → 改后 | DC Fmax (GHz) 改前 → 改后 | 纯组合延迟 / reg2reg | DC 逻辑级数 | DC Area (um²) | 关键改动 |
|---|---|---|---|---:|---:|---|
| **`exu_ctrl`** | `(VER-37)` → **0.00** | **MET ≥2.00 GHz** | — | **13** | 31,761 | 修复 `exu_ctrl_pkg.sv` `xc_is_fp_kind` 返回 `int` 消除 DC Presto `(VER-37)` 断言，全核 23/23 模块数据补齐 |
| **`bpu_eval`** | **−0.69 → −0.28** | **0.84 → 1.28 (+52.4%)** | **0.68 ns (1.47 GHz)** | **69 → 49** | **25,652 → 23,911 (−6.8%)** | 2-Ahead B 改为以 `(key_base, s0_base)` 索引与 Block A 完全并行评估（`bpu_ftb_tab` 增 `STORE_B_BASE=1` 存 `b_base`、去掉串行 `u0_b` 回退、`bpu_eval` 并行 `ttg_first_set` 选路与 6-bit 快速 `s0_b_bnd`）；同步 `trace-model`（SPEC06 INT 386 点 `−1.20%`） |
| **`bpu_spec`** | **−0.66 → −0.33** | **0.86 → 1.20 (+39.5%)** | **0.70 ns (1.43 GHz)** / reg2reg **−0.32 ns (1.22 GHz)** | 52 | **156,084 → 142,200 (−8.9%)** | `M_ARCH` 重定向改为直接从寄存态 `arch_sr_q / arch_fh_q / aras_q` 恢复，彻底切断 `commit br_type[0..7] → aras_d → spec_a_ras_top` 关键路径；同步 `trace-model`（`~0.00%` IPC） |
| **`lsu`** | **−0.71 → −0.64** | **0.83 → 0.88 (+6.0%)** | 1.06 ns / reg2reg −0.64 ns | 56 | **927,154 → 918,551 (−0.9%)** | 0 周期变化：`lp_cam` 用代数恒等式 `mask_unrot & rotr64(raw, head)` 与常量比较 `i < older` 消除 2 个 64-bit 桶形移位器；`lp_wk` 3 路 `stlf_confirm` 与 `sta_info[k].stq == blk` 并行预计算（余下关键路径 `rp_ldq_q → lp_cam → req_id` 与 `lp_ldq_ent` P1..P14 链留待第三轮流水切分） |

### 16.1 第二轮后全核 23 模块 TSMC 28nm DC 时序分布总览

- **≥ 1.50 GHz（11 模块）**：`bpu_ctl` (≥2.50)、`exu_ctrl` / `dcache_s1` / `dcache_s2_ld` / `dcache_s2_st` / `icache_ctl` / `icache_itlb` (≥2.00)、`dispatch` / `tlb_mmu` (1.89)、`mul_unit` (1.85)、`pre_idu_queue` (1.82)、`div_unit` (1.67)、`rob` (1.64)、`idu` (1.54)（实际 14 模块 ≥ 1.54 GHz）。
- **1.15 ~ 1.49 GHz（7 模块，接近 1.5 GHz 门槛）**：`dcache_wb` (1.49)、`axi_llc_bop` (1.47)、`isu` (1.37)、**`bpu_eval` (1.28，纯组合 1.47)**、**`bpu_spec` (1.20，纯组合 1.43)**、`dcache_pf` (1.18)、`ren` (1.16)、`dcache_mshr` (1.15 / reg2reg 1.18)（8 模块）。
- **< 1.00 GHz（仅剩 1 模块）**：`lsu` (0.88 GHz) —— 第三轮聚焦 `lsu` 流水切分与 `ren` 两级重命名向全核 1.5 GHz 冲刺。

## 17. 第三轮 TSMC 28nm HPC+ DC 时序优化（EXP-064，2026-11-24）

同口径 Synopsys DC (`W-2024.09-SP2`, TSMC 28nm HPC+ `ssg0p81v125c`, 12T SVT+LVT, `CLK=0.50 ns / 2.0 GHz`, `compile_ultra`) 推进 `dcache_pf`、`dcache_mshr`、`lsu`（Wave 1+2，均 0 周期变化）与 `ren` 2-stage 流水化：

| 模块 | DC WNS (ns) 改前 → 改后 | DC Fmax (GHz) 改前 → 改后 | 纯组合延迟 / reg2reg | DC 逻辑级数 | DC Area (um²) | 关键改动 |
|---|---|---|---|---:|---:|---|
| **`dcache_pf`** | **−0.35 → −0.24** | **1.18 → 1.35 (+14.4%)** | **0.70 ns (1.43 GHz)** | **53 → 43** | 151,660 | 0 周期变化：`dcache_pf_berti_gen` 16→1 锦标赛树 `gen_cand_t` 随路携带 `d`(7b)+`st`(2b)，并行预计算 `gen_vline_q[31:6] ± 1` 与 `xq_va_q` 27b 页标签比较，7b 有符号加法+6b 去重替代 32b 加法器 |
| **`dcache_mshr`** | **−0.37 → −0.28** | **1.15 → 1.28 (+11.3%)** | **0.65 ns (1.54 GHz)** / reg2reg **−0.27 ns (1.30 GHz)** | **54 → 41** | **99,463 → 85,657 (−13.9%)** | 0 周期变化：并行一次性预展开 3 路 store 512b 行数据与 64b 字节选通（替代 16× `line_merge_n`）；`ax_req_*` 改并行 demand/all `ttg_first_set` + `ttg_onehot_mux` |
| **`ren` (`ren_2s`)** | **−0.36 → −0.32** | **1.16 → 1.22 (+5.2%)** | 0.79 ns / reg2reg −0.32 ns（TNS −5,375） | **46 → 40** | 144,365 → 157,570 | 2 级流水化（`IDU → S1 → S2 → DISPATCH`，S1 预译码 RAT one-hot 地址与同组 RAW/WAW 矩阵）+ `ren_ckpt_ctl` 静态槽位预计算 + `ren_log` 8:1 旋转后移至 `bank_rd_q` 之后 + `ren_alloc_sel` 直接前缀 `ttg_popcount`；同步 `trace-model`（SPEC06 INT 386 点 `−1.07%`）；新顶路径仍在 S2（`ckpt_count_q → u_ckpt` 0.79 ns 与 `rd_oh_q → ren_elim_sel → u_rat` 0.78 ns），第四轮重平衡 S1/S2 切点 |
| **`lsu` (Wave 1+2)** | **−0.64 → −0.53** | **0.88 → 0.97 (+10.2%)** | 0.98 ns (1.02 GHz) / TNS **−15.7k → −10.6k (−32.6%)** | 56 → 59 | **918,551 → 873,552 (−4.9%)** | 0 周期变化：`lp_pickn` 全切 `ttg_pick_k`；`lp_cam` 未旋转 `hi/lo` 拆分消 2× `rotr64` 与 `+ head`；`lp_rp` 预寄存 `rp_f_q[0..3]` 消 64:1 LDQ mux 并切断 `epoch_nx → dcl_req_id`；`lp_pkg` `rel12/rel32` 8B 块拆分；`lp_wb` `alive_unrot(count_q) & rotr64` 消 `sta_*` 瓶颈；新顶路径为 `ldq/st_q → lp_l1 → lp_cam → ldq/f_q[spec]`（0.98 ns），第四轮通过 `L0/L1` 流水拆拍攻克 |

### 17.1 第三轮后全核 23 模块 TSMC 28nm DC 时序分布总览

- **≥ 1.50 GHz（14 模块）**：`bpu_ctl` (≥2.50)、`exu_ctrl` / `dcache_s1` / `dcache_s2_ld` / `dcache_s2_st` / `icache_ctl` / `icache_itlb` (≥2.00)、`dispatch` / `tlb_mmu` (1.89)、`mul_unit` (1.85)、`pre_idu_queue` (1.82)、`div_unit` (1.67)、`rob` (1.64)、`idu` (1.54)。
- **1.20 ~ 1.49 GHz（8 模块）**：`dcache_wb` (1.49)、`axi_llc_bop` (1.47)、`isu` (1.37)、**`dcache_pf` (1.35，纯组合 1.43)**、**`dcache_mshr` (1.28，reg2reg 1.30，纯组合 1.54)**、`bpu_eval` (1.28，纯组合 1.47)、**`ren` (1.22)**、`bpu_spec` (1.20，纯组合 1.43)。
- **< 1.20 GHz（仅剩 1 模块）**：**`lsu` (0.97 GHz)** —— 22/23 模块已全部 ≥ 1.20 GHz（20/23 ≥ 1.28 GHz），第四轮聚焦 `lsu` `L0/L1` 流水拆拍与 `ren` S1/S2 切点重平衡。

## 18. 第四轮 TSMC 28nm HPC+ DC 时序优化（EXP-065，2026-11-25）

同口径 Synopsys DC (`W-2024.09-SP2`, TSMC 28nm HPC+ `ssg0p81v125c`, 12T SVT+LVT, `CLK=0.50 ns / 2.0 GHz`, `compile_ultra`) 主攻 `ren` S1/S2 重平衡与 `lsu` 并行 CAM + Bloom Filter + L2a/L2b 拆拍 + 零 29-bit 加法器 + `lp_wbuf` 拍平：

| 模块 | DC WNS (ns) 改前 → 改后 | DC Fmax (GHz) 改前 → 改后 | 纯组合延迟 / TNS | DC 逻辑级数 | DC Area (um²) | 关键改动 |
|---|---|---|---|---:|---:|---|
| **`ren`** | **−0.32 → −0.10** | **1.22 → 1.67 (+36.9%)** | TNS **−5,375 → −1,330 (−75.3%)** | **40 → 26 (−35%)** | **157,570 → 156,632 (−0.6%)** | 取消 `MOVE_ELIM_MAX_REFS=7` 上限（`CNT_W=6` 永不溢出），删 `ren_elim_sel` 264×8b 比较器与 8×33b popcount 改复用 S1 `raw_hit_src1_q` + 3 级 Kogge-Stone 指针跳跃；`ren_rat`/`ren_core`/`ren_fp` 检查点写流水化 1 拍（0 周期变化）；`ren_arch_cnt` 简化归零判定 + 1 拍寄存 INT 空闲表回收（同步 `trace-model`） |
| **`lsu`** | **−0.53 → −0.39** | **0.97 → 1.12 (+15.5%)**（较 R1 0.83 GHz **+34.9%**） | **0.85 ns (1.18 GHz)** / TNS **−10,579 → −8,988 (−15.2%)** | **56 → 49 (−12.5%)** | **873,552 → 840,182 (−3.8%)**（较 R1 −9.4%） | `lp_unc` 寄存 `mmio_out`；`stq_cam` 后移至 L2a 与 D-Cache 响应并行 + 256-bit 寄存 `stq_bloom_q`（`vaddr[10:3]`）防 `456.hmmer` STQ 排空饥饿；L2 拆 **L2a**（快路径+CAM）与 **L2b**（仅 ~7% STLF 命中打 1 拍 `PL2B`）；切断 `rs_busy→res_v→lp_wb` 假路径；FF 前一次性预计算 `paddr[31:3] ± 1` 消除 ~700 份 29-bit 加法器；`lp_wbuf` 零周期变化拍平取代 4 级串行 `lp_wbstep`（SPEC06 INT 386/386 合计 `−0.802%`） |

### 18.1 第四轮后全核 23 模块 TSMC 28nm DC 时序分布总览

- **≥ 1.50 GHz（15 模块）**：`bpu_ctl` (≥2.50)、`exu_ctrl` / `dcache_s1` / `dcache_s2_ld` / `dcache_s2_st` / `icache_ctl` / `icache_itlb` (≥2.00)、`dispatch` / `tlb_mmu` (1.89)、`mul_unit` (1.85)、`pre_idu_queue` (1.82)、**`ren` (1.67)**、`div_unit` (1.67)、`rob` (1.64)、`idu` (1.54)。
- **1.20 ~ 1.49 GHz（7 模块）**：`dcache_wb` (1.49)、`axi_llc_bop` (1.47)、`isu` (1.37)、`dcache_pf` (1.35，纯组合 1.43)、`dcache_mshr` (1.28，reg2reg 1.30，纯组合 1.54)、`bpu_eval` (1.28，纯组合 1.47)、`bpu_spec` (1.20，纯组合 1.43)。
- **1.12 ~ 1.19 GHz（仅剩 1 模块）**：**`lsu` (1.12 GHz，纯组合 1.18 GHz)** —— 全核 23/23 模块全部站上 **≥ 1.12 GHz**（22/23 ≥ 1.20 GHz，15/23 ≥ 1.54 GHz），`lsu` 残余 Top 10 齐平在 `−0.39 ns`（`u_ldq/f_q[blk] → f_q[result]` STLF 数据合并与 `dec_bcast_br_mask → u_rp/u_ldq`）。

## 19. 方案 C（9-bit `rob_ptr` 循环年龄冲刷 + `IQ_BR=64`）TSMC 28nm HPC+ DC 综合结果（EXP-068，2026-11-25）

同口径 Synopsys DC (`W-2024.09-SP2`, TSMC 28nm HPC+ `ssg0p81v125c`, 12T SVT+LVT, `CLK=0.50 ns / 2.0 GHz`, `compile_ultra`) 评估全后端删除 32-bit `br_mask`/`clear_mask`/`br_id` 改用 9-bit `{rob_flag, rob_idx}` 循环年龄冲刷并将 `IQ_BR_SIZE` 由 32 扩至 64 后的受影响核心后端模块：

| 模块 | DC WNS (ns) 改前 → 改后 | DC Fmax (GHz) 改前 → 改后 | 纯组合延迟 / TNS | DC 逻辑级数 | DC Area (um²) | 关键变化 |
|---|---|---|---|---:|---:|---|
| **`idu`** | **−0.15 → 0.00 (MET)** | **1.54 → 2.70 (+75.3%)** | **0.37 ns** / TNS **0** | **35 → 14 (−60.0%)** | **18,196 → 1,994 (−89.0%)** | 删除 5 个分支标签子模块（`idu_br_alloc/group/state/cp`、`idu_fire_ctl`），面积缩小 **9.1×**、完全 MET（Yosys `66 → 19` 层、`31,607 → 6,595` cells） |
| **`isu`** | **−0.23 → −0.23** | **1.37 → 1.37 (持平)** | **0.64 ns** / TNS `−5,096` | 41 | **608,221 → 598,408 (−1.6%)** | 尽管 `IQ_BR_SIZE` 翻倍（32 → 64），全 6 个发射队列删除 32-bit `br_mask` 后面积仍净降 **9.8k um²**、频率零回退 |
| **`lsu`** | **−0.39 → −0.39** | **1.12 → 1.12 (持平)** | **0.84 ns (1.19 GHz)** / TNS **−8,988 → −7,496 (−16.6%)** | **49 → 43 (−12.2%)** | **840,182 → 758,236 (−9.8%)** | 消除 `dec_bcast_br_mask → u_rp/u_ldq` 广播与 LDQ/STQ/LR-SC 全部 `br_mask` 位，面积净省 **81.9k um²**、TNS 降 **16.6%**、频率零回退 |

- **三模块合计后端面积净省 `107,960 um²`**，全核 23 模块中 **≥ 2.00 GHz 模块由 7 个增至 8 个**（新增 `idu` 2.70 GHz），全核短板频率维持 `1.12 GHz` 零回退。

## 20. `rtl/area-opt` 代码精简 + 全显式严格同步 SRAM 化（`SRAM_BLACKBOX`）TSMC 28nm HPC+ DC 综合结果（2026-11-26）

同口径 Synopsys DC（`W-2024.09-SP2`, TSMC 28nm HPC+ `ssg0p81v125c`, 12T SVT+LVT, `CLK=0.50 ns / 2.0 GHz`, `compile_ultra`），对全核存储阵列完成 **100% 严格同步 1R1W/1RW SRAM 化**（彻底删除组合读 `ttg_sram_rf.sv` 与 `bpu_mem.sv`，全部挂接 `ttg_sram_1r1w` / `ttg_sram_1rw` 并支持 `-DSRAM_BLACKBOX`）及 5 项代码/结构体/开关精简后，对全部核心模块与首次可综合的大型存储子系统进行实测签核：

> **口径说明**：带 `_bb` 后缀的模块启用 `-DSRAM_BLACKBOX`，每个 `ttg_sram_1r1w` / `ttg_sram_1rw` 实例综合为单字输出寄存 stub（`rdata_bb_reg`）以反映外围逻辑 + 寄存器面积（不含实际 SRAM 宏单元面积）；其余模块（`isu` / `lsu` / `bpu_spec`）为 100% 完整标准单元综合。

| 模块 | DC WNS (ns) 改前 → 改后 | DC Fmax (GHz) 改前 → 改后 | reg2reg / 级数 / TNS | DC Area (um²) 改前 → 改后 | 关键改动与分析 |
|---|---|---|---|---:|---|
| **`rob` (`rob_bb`)** | −0.11 → **−0.15** | 1.64 → **1.54** | reg2reg −0.15 / 42 lvl / TNS −452 | **521,086 → 121,413 (−76.7%)** | 删除冗余字段，指令字改 8×`32×32b`（1 KiB）严格同步 `ttg_sram_1r1w`（`ROB_INST_WORD`）；29 级串行 `oldest_trap` 改 3 级并行锦标赛树将 WNS 由 −0.95 ns 拉回 −0.15 ns，净省 **399.7k um²** |
| **`ftq_ibuf` (`ftq_ibuf_bb`)** | −0.05 → **−0.13** | 1.82 → **1.59（reg2reg 1.72）** | reg2reg **−0.08** / 24 lvl / TNS −2,486 | **1,684,992 → 243,191 (−85.6%)** | 替代原 `pre_idu_queue`；精简指令缓冲与 FTQ 元数据结构，面积缩小 **6.9×**、净省 **1,441.8k um²** |
| **`isu`** | −0.23 → **−0.23（持平）** | 1.37 → **1.37（持平）** | reg2reg **−0.23** / **41 → 28 lvl** / TNS **−5,096 → −3,852 (−24.4%)** | **598,408 → 467,899 (−21.8%)** | 删除固化开关与无用字段 + 统一 `IQ_*` 枚举，较 EXP-068 再省 **130.5k um²**（较初始基线 −23.1%），级数降 13 级、时序零回退 |
| **`lsu`** | −0.39 → **−0.39（持平）** | 1.12 → **1.12（持平）** | reg2reg −0.39 / 44 lvl / TNS −7,525 | 758,236 → 767,221 (+1.2%) | 删 5 根死线，时序与 EXP-068 零回退（较 R1 面积 −17.3%） |
| **`tlb_mmu` (`tlb_mmu_bb`)** | −0.03 → **−0.03（持平）** | 1.89 → **1.89（持平）** | reg2reg −0.03 / 25 lvl / TNS −104 | 57,685 → **57,685 (0.0%)** | 64 项全相联 L1 TLB，面积与时序完全零回退 |
| **`ptw_walk_l2tlb` (`_bb`)** | 首次签核 | **MET ≥ 2.00（2.70）** | reg2reg **0.00 (MET)** / 19 lvl / TNS **0** | **23,485** | 1024 项 4 路 L2 STLB 改为显式 `ttg_sram_1rw`（`L2TLB_4K`），外围逻辑仅 23.5k um²、满 2.0 GHz MET |
| **`icache` (`icache_bb_v2`)** | 首次整模块签核 | 0.69（`u_fdip` 顶路径） | reg2reg −0.94 / 86 lvl / TNS −28,216 | **248,709** | 32 KiB 数据体（4×8×`16×512b`）改为严格同步 1R1W SRAM（`ICACHE_DATA`），`icache_ctl` 仅 7,480 um²（3.0%）；顶路径位于 `u_ctl → u_fdip/q_va_q` |
| **`dcache` (`dcache_bb`)** | 首次整模块签核 | 0.94（`u_pf/u_tab`） | reg2reg −0.55 / 62 lvl / TNS −33,792 | **866,611** | 64 KiB Tag/Data 改为严格同步 1R1W SRAM（`DCACHE_TAG`/`DCACHE_DATA`），整模块含 `mshr` + Berti `pf` + `wb` + `s1/s2` 首次全综合 |
| **`axi_llc` (`axi_llc_bb`)** | 首次整模块签核 | 0.75（`victim → bingo`） | reg2reg −0.84 / 82 lvl / TNS −45,246 | **644,526** | 4 MiB LLC 数据/标签/状态/替换（6 组 `ttg_sram_1r1w`）+ Bingo PHTL/S（`ttg_sram_1rw`）全部黑盒化，4 MiB LLC 首次在 DC 内可完整签核 |
| **`bpu_spec`** | −0.33 → **−0.34** | 1.20 → **1.20（reg2reg）** | reg2reg **−0.33** / **52 → 48 lvl** / TNS −2,485 | 142,200 → 191,790 | 保持 1.20 GHz reg2reg 时序零回退 |
| **`bpu` (`bpu_bb_p`)** | 首次整模块签核 | 0.53（S2 TAGE → `u_spec`） | reg2reg −1.40 / 119 lvl / TNS −154,380 | **941,477** | ~590 KiB 全部预测表（`u_ftb1`/`aftb`/`aftb2`/`atage`/`atage2`/`s2_tage`/`s2_sc`/`s2_itt`/`aitt`/`aitt2`/`u_rec`/`u_rf_rec`）100% 改为严格同步 `ttg_sram_1r1w`；仅保留 S0 小表 `u_ftb0`（64×4 FF）占 **418,532 um²（44.5%）**，其余全部 BPU 控制/评估/训练逻辑合计仅 `522.9k um²` |

- **可比后端核心模块面积净省**：仅 `rob`（−399.7k）+ `ftq_ibuf`（−1,441.8k）+ `isu`（−130.5k）三模块合计净省 **`1,972,000 um²`（~1.97 mm²）**，且 `lsu` / `isu` / `tlb_mmu` / `bpu_spec` 频率全部零回退。
- **全核大型存储模块首次全部具备 DC 28nm 签核能力**：`icache`（32 KiB）、`dcache`（64 KiB）、`axi_llc`（4 MiB）、`ptw_walk_l2tlb`（1024 项 STLB）、`bpu`（~590 KiB）及 `rob`（1 KiB 指令字）100% 显式接入 `ttg_sram_1r1w` / `ttg_sram_1rw`，零组合读 RAM 残留。
- **综合暴露的后续优化抓手**：① `bpu` 内 `u_ftb0`（64×4 FF）占全 BPU 面积 44.5% 且 S2 TAGE → `u_spec` 组合链达 `1.85 ns`；② `icache` 顶路径在 `u_fdip`；③ 后续结合 `front_top` 去 `ptab_bypass`（SPEC386 仅 −0.03%）与 `back_top` DTLB/LSU 解耦（0 周期变化）可进一步大幅拉升整核频率。

## 21. EXP-070（Unified FTQ-64 + LSU/DTLB 切链 + Clean BPU v11 零黑盒真实 TSMC 28nm SRAM）DC 综合结果（2026-11-27）

同工艺库 Synopsys DC（`W-2024.09-SP2`, TSMC 28nm HPC+ `ssg0p81v125c`, 12T SVT+LVT, `compile_ultra -no_autoungroup`），**前端 `bpu` / `front_top` 全面禁用 `SRAM_BLACKBOX`，改为 `-define {SYNTHESIS SYNTH_TSMC28_SRAM}` 映射真实 TSMC 28nm SRAM 宏（`tem5n28hpcplvta*`）综合出真实时序与面积**；后端子系统沿用 `0.50 ns` 黑盒对照验证切链收益：

| 模块 / 版本 | SRAM 口径 / 时钟 | DC WNS (ns) | 估算 Fmax | 逻辑级数 / TNS | 总面积 (µm²)（逻辑+FF / 真实 SRAM 宏） | 关键路径与结论 |
|---|---|---:|---|---|---:|---|
| **`bpu` (`bpu_v11_065ns`)** | 真实 TSMC28 宏 / `0.65 ns` | `−0.58` | `813 MHz` | `58 lvl` / `−27,002` | `2,076,194`（`386.0k` / `1,690.2k` · **156 宏**） | Clean BPU v11（1RW 8-bank、去 SC 与旧 2-Ahead B），顶路径 `u_s2_tage → u_atage`（`arrival 1.11 ns`） |
| **`bpu` (`bpu_v11_a1a2_065ns`)** | 真实 TSMC28 宏 / `0.65 ns` | **`−0.49`** | **`877 MHz`**（**+83%** vs `v10.1` `478 MHz`） | **`47 lvl` / `−21,929` (−18.8%)** | **`2,075,545`**（`254.5k` 组合 + `130.9k` 非组合 = **`385.4k` −59.1%** / `1,690.2k` · **156 宏**，`50,913` FFs） | 叠加 A1/A2 切断 `s2_tage → atage`，新顶路径 `u_ftb1` 真实宏 → `u_spec/st_q`（`arrival 1.09 ns`） |
| **`front_top` (`front_top_v11_opt_065ns`)** | 真实 TSMC28 宏 / `0.65 ns` | **`−0.86`** | **`662 MHz`**（vs 改前 `−1.57 ns`，`CPL 1.33 ns`） | `74 lvl` / `−75,349`（0 DRC） | **`4,229,478`**（`733.6k` 逻辑+FF `17.3%` / `3,495.8k` `82.7%` · **436 真宏**，`97,958` FFs） | 零黑盒全前端综合完成；顶路径为 `ftq2fe[ifu_addr] → u_icache → inst_fifo`（`arr 1.45 ns`）与 reg2reg `u_rec` 真宏 → `u_atage/wrb_q`（`arr 1.44 ns`）；实测 `u_icache/u_arr` 单模块即占 `1,654.5k um²`（39.1%，因 `16×512b` 填充至 `64-depth` 宏放大 ~4×）；另检出 1 条 `u_icache/u_ctl/u_idle → u_fetch_buf → u_arr/u_hit` 组合伪环（`OPT-150`）待后续切断 |
| **`back_top_bb`** | `SRAM_BLACKBOX` / `0.50 ns` | `−0.70` | `833 MHz`（`arrival 1.16 ns`） | `62 lvl` / `−71,543` | `2,572,725`（`2,154.2k` 组合 + `418.6k` 非组合，`159,559` FFs） | 彻底消除 EXU/LSU ↔ DTLB `1.24 ns (780 MHz)` 同拍往返链；新顶路径为 `u_lsu/u_ldq → u_isu/g_iq[5]`（`1.16 ns`） |
| **`ftq_ibuf_bb`** | `SRAM_BLACKBOX` / `0.50 ns` | `−0.15` | `1.54 GHz`（reg2reg `1.56 GHz`） | `32 lvl` / `−749` | `239,315`（`23,025` FFs） | Unified FTQ-64（`PTAB+FA+FTQ` 合一 + 同步 1R1W `ftq_meta`），面积与 EXP-069 基本持平 |
| **`tlb_mmu_bb`** | `SRAM_BLACKBOX` / `0.50 ns` | **`−0.03`** | **`1.89 GHz`（持平）** | `23 lvl` / `−110` | `94,793`（`7,490` FFs） | 回填预存 `ppn_p1/m1`（兼容 Sv39 大页与 bare），L1 TLB 时序零回退 |

- **零黑盒综合揭示的下一阶段核心抓手**：
  1. **前端实宏面积/布线优化**：`icache_arr` `4×8×16×512b` 映射到 64-depth 真宏存在约 4× 深度填充浪费，BPU 8-bank 切分带来 156 颗宏（`1.69 mm²`）及 `u_ftb1 → u_spec` 扇出；后续拟将 `icache_arr` 重构为 64-depth 友好形状、BPU 合并为 2~4 bank、`axi_llc` 数据/标签评估 1R1W→1RW。
  2. **后端子系统提频**：DTLB/LSU 长链已解开，下一瓶颈为 `u_lsu/u_ldq → u_isu/g_iq[5]`（`1.16 ns`）及 `Issue / RegRead` 紧耦合，下轮将推进 `Issue/RegRead` 拆拍并全面转入无黑盒真实 SRAM 综合签核。

## 22. 快速 PPA 评估体系（Tier 0 ~ Tier 2b）基准实测（EXP-071，2026-11-28）

为解决日常微架构探索中 `compile_ultra` 全套综合耗时过长（单次 `0.7–4.4 h`）的问题，项目落地了四层快速 PPA 工具链（统一入口 [scripts/fast_ppa.sh](../scripts/README.md)，完整复现报告存放在集群 `/nfs_global/S/houruyao/fast_ppa_eval/summary_report.txt`），并在同一 RTL 快照（`0dceb0d`）下以 Tier 3 `compile_ultra` 为基准完成全量实测对标：

- **Tier 0 Analytical / Fast Elab**（总仓 `scripts/ppa_est.py`）：`analytical` 模式（`0.00–0.02 ms`）基于架构参数直算 SRAM `.lib` 拼装；`elab` 模式（`0.41–10.94 s`）通过 `yosys-slang` 直接展开 RTL 层次，**SRAM 宏数（`180`/`256`/`436`）与宏面积误差 0.000%（`Fallback=0`）**，并自动暴露 Padding 浪费（`icache 4.00x`、`bpu 1.07x`、`front_top 1.25x`）与 SRAM 时序下界（`0.336–0.359 ns`）。
- **Tier 1 Yosys + PrimeTime**（`run_tier1_yosys_pt.sh` + `buf_high_fanout.py`）：Yosys (`strash;balance;map` / `dfflegalize` + `dfflibmap` + `abc -constr BUFFD1BWP12T40P140LVT` + `buffer -p -N 16 -S 80`) 映射 TSMC 28nm LVT + 真实 SRAM 宏，经 `buf_high_fanout.py` 修复高扇出未缓冲线网（如 `bpu` 插入 `1034` 缓冲器、`front_top` `2062` 缓冲器）后，送入 Synopsys `pt_shell W-2024.09-SP2` 做真实 STA。
- **Tier 2a DC Fast Mode**（`run_tier2_dc_fast.sh`）：`dc-ultra-relax` 模式（在 `5.00 ns` 宽松时钟下运行 `compile_ultra -no_autoungroup -no_boundary_optimization -no_design_rule` + 本地预热 `alib-52` + 排除 `/rtl/soc/`，再切回目标时钟 `update_timing` 并导出 `<mod>.ddc`）。
- **Tier 2b DC 增量拼装**（`run_tier2b_dc_inc.sh`）：读入预编译的 `bpu.ddc`（`20M`）与 `icache.ddc`（`18M`）并设 `set_dont_touch`，仅重编译 `front_top` 胶水逻辑。

### 22.1 全量模块准确率与耗时对比（vs Tier 3 `compile_ultra` Ground Truth）

| 模块 (`clk_ns`) | Tier 3 GT 时间 / TotalArea / WNS / Fmax | **Tier 0** Ana(ms) / Elab(s) / TotalArea(误差) | **Tier 1 (`Yosys+PT`)** 时间(提速) / TotalArea(误差) / WNS / Fmax (`GT/T1`) | **Tier 2a (`dc-ultra-relax`)** 时间(提速) / TotalArea(误差) / WNS* | **Tier 2b (`front_top_inc`)** |
|---|---|---|---:|---:|---|
| **`tlb_mmu`** (`0.50`, `bb`) | `2527 s` / `94,793.5` / `−0.03` / `1.887G` | `0.01 ms` / `0.45 s` / `94,793.0` (`−0.0%`) | **`52 s` (`48.6×`)** / `68,494.3` (`−27.7%`) / `−0.31` / `1.235G` (`1.53`) | `319 s` (`7.9×`) / `59,682.2` (`−37.0%`) / `−3.37` | — |
| **`ftq_ibuf`** (`0.50`, `bb`) | `4878 s` / `239,315.2` / `−0.15` / `1.538G` | `0.00 ms` / `0.41 s` / `239,315.0` (`−0.0%`) | **`175 s` (`27.9×`)** / `329,629.4` (`+37.7%`) / `−0.60` / `0.909G` (`1.69`) | `2393 s` (`2.0×`) / `218,098.6` (`−8.9%`) / `−3.98` | — |
| **`isu`** (`0.50`, `none`) | `8425 s` / `467,899.3` / `−0.23` / `1.370G` | `0.00 ms` / `10.94 s` / `467,899.0` (`−0.0%`) | **`331 s` (`25.5×`)** / `526,654.3` (`+12.6%`) / `−0.39` / `1.124G` (`1.22`) | `1617 s` (`5.2×`) / `389,676.3` (`−16.7%`) / `−3.26` | — |
| **`lsu`** (`0.50`, `none`) | `9645 s` / `767,221.2` / `−0.39` / `1.124G` | `0.00 ms` / `9.76 s` / `767,221.0` (`−0.0%`) | **`705 s` (`13.7×`)** / `1,052,504.4` (`+37.2%`) / `−0.87` / `0.730G` (`1.54`) | `2834 s` (`3.4×`) / `621,212.1` (`−19.0%`) / `−4.48` | — |
| **`icache`** (`0.65`, `real`) | GT 子实例：`1,716,827.7`（`256` 宏） | `0.01 ms` / `0.68 s` / `1,716,558.3` (`−0.0%`) | — | `2245 s` / **`1,713,504.4` (`−0.2%`)** / `−4.33` | 复用 `.ddc`（`0.00%` 漂移） |
| **`bpu`** (`0.65`, `real`) | 独立(`a1a2`, `156`宏)：`4523 s` / `2.076M` / `0.877G`<br>HEAD(`u_bpu`, `180`宏)：`2,395,127.6` | `0.02 ms` / `4.15 s` / `2,404,871.8` (`+0.4%`) | **`235 s` (`19.2×`)** / `2,504,493.7` (`+4.6%`, `180`宏) / `−1.99` / `0.379G` (`1.75`) | `2320 s` (`1.9×`) / **`2,391,605.1` (`−0.1%`, 逻辑 −0.9%)** / `−4.35` | 复用 `.ddc`（`0.00%` 漂移） |
| **`front_top`** (`0.65`, `real`) | `15774 s` (`4.38h`) / `4,229,477.7` / `−0.86` / `0.662G`（`436`宏） | `0.02 ms` / `5.39 s` / `4,233,430.1` (`+0.1%`) | **`463 s` (`34.1×`)** / `4,372,183.6` (`+3.4%`, `436`宏) / `−2.64` / `0.304G` (`2.18`) | `4593 s` (`3.4×`) / **`4,205,649.1` (`−0.6%`)** / `−4.35` | **`1982 s` (`8.0×` 仅拼装)** / **`4302 s` (`3.7×` 改 bpu+拼装)**<br>`4,208,780.9` (`−0.5%`, `436` 宏) / `WNS −5.85` |

### 22.2 统计结论与工具链踩坑记录

- **统计学相关性（6 模块汇总）**：
  - **Tier 1 (`Yosys + PrimeTime`)**：**提速 `13.7×–48.6×`**，总面积 `MAPE = 20.5%`、**`Spearman(Area) = 1.000`**、**`Spearman(Fmax) = 0.929`**，标定比例因子稳定为 **`Fmax_GT / Fmax_Tier1 = 1.65 ± 0.29`（CV = `17.6%`）**；`reg->reg` 分组 WNS 为 `tlb_mmu −0.28`、`isu −0.38`、`ftq_ibuf −0.56`、`lsu −0.87`、`bpu −1.99`、`front_top −2.13`。**适合作为日常 RTL 迭代主力工具**。
  - **Tier 2a (`dc-ultra-relax`)**：**提速 `1.9×–7.9×`**，总面积 `MAPE = 13.7%`、**`Spearman(Area) = 1.000`**、`Spearman(Fmax) = 0.829`；含真宏前端面积误差仅 **`−0.1% ~ −0.6%`**。纯逻辑模块因 `5.00 ns` 宽松综合且禁用 DRC 修复，工具优先选用最小驱动 SVT D1 单元且不对高扇出插缓冲，因此纯逻辑面积偏小（`−8.9% ~ −37.0%`）、回放时序偏悲观（`WNS* −3.26 ~ −4.48 ns`），适合用于精准评估 SRAM 前端面积与结构瓶颈。
  - **Tier 2b (`front_top_inc`)**：`t_assemble = 1982 s`（`7.96×`）、`DC_LINK_STATUS=1`、`436` 宏零丢失、`dont_touch` 实例面积漂移 `0.00%`、总面积误差 `−0.5%`。
- **DC `W-2024.09-SP2` 负向实测与工程规则**：
  1. `compile -map_effort low` 已废弃（`OPT-1303` 自动回退 `medium`）：`tlb_mmu dc-low` 运行 `26m36s+` 仍未结束（面积 `139,774.7`、`WNS −0.28`）；`bpu dc-low-relax` 运行 `12m30s+` 仍卡在 Pass 1，均不具实用价值。
  2. `compile_use_low_timing_effort` 在 `W-2024.09-SP2` 中已失效被忽略（`INFO-100`）；紧约束 `tlb_mmu dc-ultra-fast`（`0.50 ns`）至 `28m30s` 仍未收尾（`area=85,318.6, WNS −0.10`），不足 GT 半倍速。
  3. **`alib-52` 与 `/rtl/soc/` 坑**：DC 默认在 `./alib-52` 建库导致多节点在 NFS `$HOME` 争用锁；`run_tier2*.sh` 改为拷贝预热 `alib-52` 至节点本地 `/tmp` 运行；此外通用 `files.f` 含 `soc_axi_checker.sv`（line 16 `string` 触发 `VER-700`/`VER-518`），非 SoC 核心模块在 DC 脚本中自动过滤 `/rtl/soc/` 后全量达成 `VER_ERR=0`。

### 22.3 常用快速评估命令

```bash
# Tier 0 零延迟计算 SRAM 宏数量、面积与 Padding 浪费（在 iprc-jump 自动转发至 eda）
bash scripts/fast_ppa.sh --tier 0 --mod all --host eda-05

# Tier 1 分钟级 Yosys + PrimeTime 迭代验证（支持 tlb_mmu / ftq_ibuf / isu / lsu / bpu / front_top）
bash scripts/fast_ppa.sh --tier 1 --mod front_top --host eda-05

# Tier 2a DC 快速模式 + 导出 .ddc；Tier 2b 增量拼装 front_top
bash scripts/fast_ppa.sh --tier 2a --effort dc-ultra-relax --mod bpu --host eda-06 --out /nfs_global/S/houruyao/out/bpu_relax
bash scripts/fast_ppa.sh --tier 2b --mod front_top --bpu-ddc ... --icache-ddc ... --host eda-06 --out /nfs_global/S/houruyao/out/ft_inc
```

## 23. EXP-072 EXU 无阻塞重构 + 真 5 物理 AGU（2026-11-28）

> **综合条件**：TSMC 28nm HPC+（`ssg0p81v125c`, 12T SVT+LVT, `compile_ultra`, `clk = 0.50 ns`, `DC W-2024.09-SP2`）；`isu` 与 `lsu` 采用 EXP-071 标定后的 **Tier 1（`Yosys + PrimeTime`）** 快速确认路径与 `EXP-071` 同配置基线对比（后台 Tier 3 `isu_new`、`lsu_new` 与 Tier 2a `back_top_bb_t2a_*` 仍在集群 `/nfs_global/S/houruyao/dc28_exu_clean/out/` 异步运行中）。全部已完成综合均达成 `DC_LINK_STATUS=1` / `PT_LINK_STATUS=1`、`0` 错误、`0` 未映射单元。

### 23.1 Tier 3 Synopsys DC28 模块级签核对比

| 模块 | 基线版本 / 配置 | 基线 WNS / 级数 / TNS / Seq / 面积 (`µm²`) | EXP-072 WNS / 级数 / TNS / Seq / 面积 (`µm²`) | 相对基线变化 |
|---|---|---|---|---|
| **`exu_ctrl`** (`none`) | R2 基线 (`0.50 ns`) | `0.00 ns` / `13 lvl` / `0.00` / — / `31,760.90` | **`0.00 ns` (`CPL 0.37`) / `11 lvl` / `0.00` / `4,765` / `19,432.06`** | 面积 **`−38.8%`**，级数 `−2` |
| **`exu`** (`none`) | 同日 `exu_base` 对照 (`0.50 ns`) | `−0.41 ns` (`u_fma`) / `40 lvl` / `−1,230.70` / `8,704` / `217,730.69` | **`−0.41 ns` (`u_fma`) / `46 lvl` / `−1,008.16` / `6,755` / `207,202.80`** | TNS **`−18.1%`**，FF **`−22.4%` (`−1,949`)**，面积 **`−4.84%`** |
| **`rob_bb`** (`sram_bb`) | EXP-068/069 基线 (`0.50 ns`) | `−0.15 ns` / `42 lvl` / `−452` / — / `121,413.43` | **`−0.16 ns` / `34 lvl` / `−239.47` / `13,200` / `123,159.29`** | TNS **`−47.0%`**，级数 `−8`，面积 `+1.44%` |
| **`prf`** (`none`) | 同日 `prf_base` 对照 (`0.50 ns`) | `0.00 ns` (`CPL 0.45`) / `11 lvl` / `−0.00` (`4` paths) / `24,196` / `580,853.60` | **`0.00 ns` (`CPL 0.45`) / `17 lvl` / `−0.00` (`1` path) / `24,196` / `587,386.28`** | WNS 持平达标，面积 `+1.12%` |

### 23.2 Tier 1（`Yosys + PrimeTime`，`0.50 ns`, `unc=0.03`, `io=0.05`）快速路径对比

| 模块 | 基线版本 | 基线 Area / Seq / WNS / WNS_r2r / TNS_r2r | EXP-072 Area / Seq / WNS / WNS_r2r / TNS_r2r | 变化与关键路径说明 |
|---|---|---|---|---|
| **`isu`** (`none`) | EXP-071 `tier1/isu` | `526,654.30` / `29,106` / `−0.39` / `−0.38` / `−5,794.05` | **`512,886.19`** / **`28,331`** / `−0.48` / `−0.39` / **`−5,647.62`** | 面积 **`−2.61%` (`−775 FF`)**，`r2r` TNS 改善；`−0.48` 在 `in->out` `lsu2iss_cancel_preg[18] → iss2prf_uop[1312]`（含 `buf_high_fanout`） |
| **`lsu`** (`none`) | EXP-071 `tier1/lsu` | `1,052,504.38` / `33,974` / `−0.87` / `−0.87` / `−16,694.36` | **`1,049,909.78`** / `33,974` / `−0.89` / `−0.88` / `−18,004.35` | 面积 **`−0.25%`**，时序基本持平 |

## 24. EXP-075 前端 `fe_mega` 与存储子系统 `mem_top` v2 真实 SRAM 时序优化（2026-11-30）

> **综合条件**：TSMC 28nm HPC+ 真实 SRAM 宏（`SYNTH_TSMC28_SRAM`，`ssg0p81v125c`，12T LVT，**`clk = 0.50 ns`、`unc = 0.03 ns`、`io = 0.05 ns`**），均严格达成 `PT_LINK_STATUS=1`、`mem_v2=0`、`fb_bb=0`、`unmapped_std=0`。对照组为同约束下的 EXP-074 基线（RTL `3981436`）。原始报告位于集群 `/nfs_global/S/houruyao/fe_opt_1130/out/` 与 `/nfs_global/S/houruyao/mem_opt_1130/t1_{base,opt,v2}_{axi_subsys,dcache}/`。

### 24.1 Tier 1（`Yosys LVT + 真实 SRAM + PrimeTime STA`）前后对照

| 模块 / 配置 | 版本 | WNS (`ns`) | CPL (`ns`) | 逻辑级数 | TNS (`ns`) | 逻辑+FF 面积 (`µm²`) | 总面积 (`µm²`) | 变化与关键路径说明 |
|---|---|---:|---:|---:|---:|---:|---:|---|
| **`front_top`** (`real`) | 基线 (`3981436`) | `−1.48` | `1.83` | `44` | `−102,333.27` | `988,242.86` | `2,615,682.75` | 顶路径在 BPU 主 FTB1 写路径 |
| **`front_top`** (`real`) | **EXP-075 (`fe_mega`)** | **`−1.38`** | **`1.73`** | **`40`** | **`−82,099.53`** | **`950,348.95`** | **`2,553,267.05`** | WNS **`+0.10 ns`**，级数 `−4`，**TNS `−19.8%`**，**逻辑+FF `−3.8%`**，总面积 `−2.4%` |
| **`front_top`** (`fo8`) | 基线 → **`fe_mega_fo8`** | `−1.59 → −1.36` | `1.99 → 1.81` | `103 → 89` | `−111,862 → −90,805` | `1,258.5k → 1,218.7k` | `2,886.0k → 2,821.6k` | WNS **`+0.23 ns`**，级数 **`−14`**，TNS **`−18.8%`** |
| **`dcache`** (`real`) | 基线 (`3981436`) | `−1.46` | `1.82` | `55` | `−145,083.81` | `1,440,896.69` | `4,393,613.19` | MSHR 行波计链 + 重复 CAM + AXI 直穿 |
| **`dcache`** (`real`) | **EXP-075 (`v2`)** | **`−1.19`** | **`1.55`** | **`48`** | **`−121,750.05`** | `1,441,413.29` | `4,394,129.79` | WNS **`+0.27 ns`**，级数 **`−7`**，TNS **`−16.1%`**，新顶路径下沉至 `acc_line → u_data_sram` |
| **`axi_subsys`** (`real`) | 基线 (`3981436`) | `−2.76` | `3.18` | `170` | `−374,580.59` | `1,176,878.98` | `19,308,003.51` | 全部 LLC SRAM 读写路径违例密集 |
| **`axi_subsys`** (`real`) | v1 | `−2.62` | `3.04` | `159` | `−346,825.59` | `1,153,722.69` | `19,284,847.23` | `lk_*_q` 读寄存先行，写口仍组合驱动 |
| **`axi_subsys`** (`real`) | **EXP-075 (`v2`)** | **`−2.54`** | **`3.00`** | **`155`** | **`−125,479.14`** | **`1,138,588.08`** | **`19,269,712.62`** | **`tw_q` 写流水 + `wport`/`mshr`/`victim` 解耦**：**TNS `−66.5%`**、违例路径 `−39.2%`、逻辑+FF **`−3.3%`（−91.8k 单元）** |

### 24.2 Tier 2a Synopsys DC 2 GHz（`dc-ultra-fast`, 32 核, 真实 SRAM, `0.50 ns / unc 0.03 ns / io 0.05 ns`）

全部实测均达成 `DC_LINK_STATUS=1`、零错误；对照组为 EXP-074 基线全量 `compile_ultra`（`/nfs_global/S/houruyao/nightly_fe2ah/out/t3_<mod>/`）。

| 模块 | 版本 | WNS (`ns`) | CPL (`ns`) | 逻辑级数 | TNS (`ns`) | 违例路径 | Leaf Cells | 总面积 (`µm²`) | 新顶路径（reg→reg） |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`front_top`** | 基线 `t3_front_top` | `−0.70` | `1.15` | — | `−55,486.66` | `114,089` | `741,226` | `2,434,821.00` | BPU 恢复记录 SRAM → `spec_q.ex_fh` |
| **`front_top`** | **EXP-075 (`fe_mega`)** | **`−0.68` (+0.02)** | **`1.08`** | `75` | **`−54,930.02`** | `115,320` | **`725,859` (−15.4k)** | **`2,390,843.80` (−1.81%)** | `inst_fifo/head_q → u_pd/pd_ras_val_q`（BPU/ICache 全退前十） |
| **`mem_top`** | 基线 `t3_mem_top` | `−1.16` | `1.61` | — | `−230,529.59` | `349,242` | `1,612,397` | `22,783,158.69` | LLC valid SRAM → Bingo 队列计数 |
| **`mem_top`** | **EXP-075 (`v2`)** | **`−0.68` (+0.48)** | **`1.13`** | **`35`** | **`−147,979.64` (−35.8%)** | **`292,064` (−16.4%)** | `1,792,770` | `23,007,471.27` (+0.98%) | `dcache/u_pf/u_hist → srch_r_uniq_q` & `u_llc/u_lookup → u_bingo/u_agt`（LLC SRAM 与 DCache MSHR/S2 全退前十） |

- 原始报告目录：`/nfs_global/S/houruyao/fe_opt_1130/dc_fe_mega_2g/`（`wall=14817s`）与 `/nfs_global/S/houruyao/mem_opt_1130/dc_mem_v2_2g/`（`wall=49112s`）。`mem_top` 折算频率由 `~602 MHz` 提升至 **`~847 MHz`（+40.7%）**，前/后/存三大子系统全面齐平于 `−0.68 ~ −0.70 ns`。

## 25. EXP-076 三级全真 6T 1RW Cache 层次 + L1D 8-bank 字交错 1RW + 8 项 SWB（2026-12-01）

> **综合条件**：TSMC 28nm HPC+ 真实 1RW SRAM 宏（`SYNTH_TSMC28_SRAM`，`ssg0p81v125c`，12T LVT，**`clk = 0.50 ns`、`unc = 0.03 ns`、`io = 0.05 ns`**），全片零 `ttg_sram_1r1w` 残留，全部达成 `PT_LINK_STATUS=1`、`mem_v2=0`、`fb_bb=0`、`unmapped_std=0`。原始报告位于集群 `/nfs_global/S/houruyao/fast_ppa_eval/`（`eda-07`/`eda-09`/`eda-10`）。

### 25.1 Tier 1（`Yosys LVT + 真实 1RW SRAM + PrimeTime STA`）结果与对照

| 模块 / 配置 | 宏数量（类型） | Macro 面积 (`µm²`) | Logic+FF 面积 (`µm²`) | 总面积 (`µm²`) | Sequential FFs | WNS (`ns`) | TNS (`ns`) | 变化与说明 |
|---|---|---:|---:|---:|---:|---:|---:|---|
| **`dcache`**（EXP-075 旧 16b 伪 1R1W） | 576（伪 1R1W） | 2,952,716.5 | 1,441,413.3 | **4,394,129.8 (`4.394 mm²`)** | — | `−1.19` | `−121,750` | 对照基线 |
| **`dcache`**（**EXP-076 8b 字交错真 1RW + 8 项 SWB**） | **40**（32×`256×64` + 8×`256×72`） | **343,484.7** | **629,124.4** | **972,609.1 (`0.973 mm²`)** | **51,815** | **`−1.49`** | **`−47,525`** | 宏数 **−93.1%**、Macro **−88.4%**、Logic+FF **−56.4%**、总面积 **−77.9%**、TNS **−61.0%**；WNS `−1.19→−1.49 ns`（+0.30 ns）源于 8 项 SWB CAM/旁路与 8-bank 字交错读选择链 |
| **`l2_bank`**（256 KiB 单 bank，1 MiB L2 = 4×） | **67**（3 Tag + 64 Data `512×72`） | 1,017,261.5 | 1,709,940.3 | **2,727,201.8 (`2.727 mm²`)** | 21,280 | `−2.97` | `−43,404` | 取代伪 1R1W `axi_llc`（`19.27 mm²`）；Yosys 未拆流水线扁平映射，后续 DC 28nm 收敛 |
| **`l3_slice`**（4 MiB 单片，16 MiB L3 = 4×） | **1,056**（32 Tag + 1024 Data `512×72`） | 16,033,256.0 | 1,549,333.0 | **17,582,590.0 (`17.583 mm²`)** | 33,972 | `−2.97` | `−252,020` | 4096 set × 16 way 真 1RW 阵列占面积 91.2%，1RW 串行 Tag→Data 单路数据读 |
| **`l3_stream_pf`**（32 项双向 Stream 预取器，重构后） | 0 | 0.0 | 63,525.0 | **63,525.0 (`0.064 mm²`)** | 2,020 | `−2.03` | `−3,417` | 静态并行 CAM + 循环优先编码重构，面积由 `282.8k` 降至 `63.5k`（**−77.5%**） |

- **宏规范化结论**：EXP-076 彻底消除 `dcache` 与 `axi_llc` 全部伪 1R1W 宏（`dcache` 576→40 颗宏、`−77.9%` 总面积、`−61.0%` TNS），且 1 MiB L2 + 16 MiB L3 全部采用 `512×72` 真 6T 1RW 零 padding 宏。`dcache` WNS 增加的 `0.30 ns`（`−1.19→−1.49 ns`）来自新增 8 项 SWB 全相联转发与 8-bank 字交错仲裁，后续可与 `l2_bank`/`l3_slice` 一起在 28nm DC 轮次做流水重平衡。

## 26. EXP-077 LSU Store Sets + Post-DTLB 32 位 PA 检查与 SMIC 12nm 9T 默认工艺切换（2026-12-01）

> **综合条件（新默认工艺）**：自本节起全项目默认综合工艺由 TSMC 28nm 切换为 **SMIC 12nm 9T（2026 Q2 PDK，`ssg_v0p72_-40c_ccs`，`RVT + LVT`，`clk = 0.50 ns`、`unc = 0.03 ns`、`io = 0.05 ns`）**；DC/PT `.db` 目录 `/share/personal/S/sunfengye/smic12/SMIC12_PDK/2026_Q2/9T_std_cell/`，Tier 1 Yosys/ABC 使用剥离 CCS 波形的 NLDM `.lib` 与 `BUFV1_90S9T20L` / `BUFV8_90S9T20L`，PrimeTime STA 直接链接原版完整 CCS `.db`（全部 `PT_LINK_STATUS=1`、`mem_v2=0`、`fb_bb=0`、`unmapped_std=0`）。原始报告目录：`/nfs_global/S/houruyao/fast_ppa_eval/smic12_{main_base,storeset}/`。

### 26.1 SMIC 12nm Tier 1（`Yosys SMIC12 LVT + PrimeTime CCS STA`）同工艺新旧对照

| 模块 | 版本 | 逻辑级数 | Critical Path (`ns`) | WNS (`ns`) | TNS (`ns`) | FFs | 总面积 (`µm²`) | 变化与说明 |
|---|---|---:|---:|---:|---:|---:|---:|---|
| **`lsu`** | `main` 基线 (`0504e5d`) | 60 | 1.81 | `−1.38` | `−29,888` | 34,773 | **339,132** | SMIC 12nm 9T 同工艺基线 |
| **`lsu`** | **EXP-077 (`rtl/store-set`)** | **59 (−1)** | **1.80** | **`−1.36` (+0.02)** | `−42,822` | 45,978 | **403,523 (+64.4k / +19.0%)** | **WNS 无退化反优 `+0.02 ns`**；1 拍寄存 Post-DTLB 32b PA 检查（`sta_chk_q`）取代旧 12b 组合检查，净增 `+0.064 mm²` 换 SPEC06 386 点 **`+3.22%`**；较 TSMC 28nm 同设计（`1,250.8k µm²`）缩小 **3.10×** |
| **`lp_mdp`** | EXP-077（独立） | 34 | 1.09 | `−0.65` | `−5,133` | 8,389 | **41,133** | 512 项 `ssit_ld` + `ssit_st` + 4-bit 饱和置信度，完全不在 `lsu` 顶路径 |
| **`dispatch`** | `main` 基线 (`0504e5d`) | 33 | 1.16 | `−0.73` | `−6,056` | 2,272 | **25,718** | SMIC 12nm 9T 同工艺基线 |
| **`dispatch`** | **EXP-077 (`rtl/store-set`)** | 35 | **1.14** | **`−0.72` (+0.01)** | `−6,173` | 2,296 | **26,165 (+448 / +1.7%)** | 仅增 store 侧 9-bit `dis2lsu_stq_mdp` 透传（+24 FF），零时序退化 |

## 27. EXP-079 PRF 读写端口 Phase 1 裁剪（SMIC 12nm 9T Tier 1 对照，2026-12-02）

> **综合条件**：同 EXP-077 默认 SMIC 12nm 9T PDK（`ssg_v0p72_-40c_ccs`, `RVT + LVT`, `clk = 0.50 ns`, `unc = 0.03 ns`, `io = 0.05 ns`, `BUFV8_90S9T20L`），全部 `PT_LINK_STATUS=1`。基线为 `rtl` `main`（`3b54312`），测试为 **EXP-079 Option A**（`STD` 口 `3→2`、`IQ_STD` `16→24`、`AMO` 绑定 `STD0`、`FP→INT` 限末口 `17`，整数读口 `27R→24R`、整数写口与 WB 旁路 `13W→11W`、浮点读口 `12R→11R`）。原始报告位于 `/nfs_global/S/houruyao/fast_ppa_eval/{smic12_base_3b54312,smic12_prf_p1}/`（`eda-06`/`eda-07`）。

### 27.1 SMIC 12nm Tier 1（`Yosys SMIC12 LVT + PrimeTime CCS STA`）同工艺新旧对照

| 模块 (`mode`) | 版本 | 逻辑级数 | Critical Path (`ns`) | WNS (`ns`) | TNS (`ns`) | Leaf Cells | Sequential FFs | 总面积 (`µm²`) | 变化与说明 |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`prf`** (`none`) | 基线 (`3b54312`) | 30 | 0.67 | `−0.25` | `−4,776.04` | 1,227,216 | 24,196 | 291,646.71 | SMIC 12nm 同工艺基线 |
| **`prf`** (`none`) | **EXP-079 (`rtl/prf-p1`)** | **20** | **0.66** | **`−0.24` (+0.01)** | **`−4,310.91` (−9.7%)** | **1,095,310 (−10.7%)** | **24,068 (−128)** | **261,266.55 (−30,380.16 / −10.42%)** | 整数读口 `27R→24R` + 写/旁路 `13W→11W` + 浮点 `12R→11R`，`prf` 面积直降 **10.42%**、TNS 与 WNS 同步改善 |
| **`isu`** (`none`) | 基线 (`3b54312`) | 38 | 1.38 | `−0.94` | `−16,411.92` | 731,034 | 31,377 | 184,043.98 | SMIC 12nm 同工艺基线 |
| **`isu`** (`none`) | **EXP-079 (`rtl/prf-p1`)** | **32** | 1.38 | `−0.96` (−0.02) | `−16,887.54` | 752,080 | 32,065 (+688) | 188,887.02 (+4,843.05 / +2.63%) | `STD` 3→2 后为吸收突发 store 压差将 `IQ_STD` 由 `16→24` 扩容，Seq +688 FF、面积 +2.63%、WNS 微差 `−0.02 ns` |
| **`exu`** (`none`) | 基线 (`3b54312`) | 71 | 2.12 | `−1.70` | `−4,558.98` | 341,003 | 7,652 | 82,959.76 | SMIC 12nm 同工艺基线 |
| **`exu`** (`none`) | **EXP-079 (`rtl/prf-p1`)** | 72 | **1.99** | **`−1.57` (+0.13)** | **`−4,434.97` (−2.7%)** | **335,167** | **7,421 (−231)** | **81,721.51 (−1,238.25 / −1.49%)** | 裁掉 `STD2` 槽位/写回口、`STD1` `HAS_AMO=0` 纯直通及 `FP0/1` INT 写回通道 |
| **`back_top`** (`bb`) | 基线 (`3b54312`) | 90 | 2.27 | `−1.83` | `−216,105.31` | 4,762,952 | 181,715 | 1,170,077.84 | 整后端黑盒 SRAM 基线（Pins `17,561,702`） |
| **`back_top`** (`bb`) | **EXP-079 (`rtl/prf-p1`)** | **39** | 2.30 | `−1.85` (−0.02) | **`−213,439.52` (−2,665.79)** | **4,626,238 (−2.87%)** | 181,951 | **1,138,019.41 (−32,058.43 / −2.74%)** | 整后端净省 **32,058.43 µm²（−2.74%）**，Pin 数由 `17.56M → 17.03M`（−531,676 pins），总体 setup TNS 改善 |
