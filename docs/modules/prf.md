---
module: prf
area: backend
rtl: rtl/backend/prf
model: 当前 trace-model 里没有对应的调度单元：模型没有寄存器堆（操作数值是 trace 的事实），`Prf.cpp` 已不存在。唯一有对应的时序行为是 back-end/Exu/Exu.cpp 的 `Exu::load_wake` 和 `LoadWake` 写回寄存器（RTL 的 `prf_awake`）；FTQ pc 读口对应 `Exu::seq` 里的 `needs_ftq_pc`
status: 整核周期与模型逐个相等（Wave 12 Track 1A P0-4/P1-6：移除 S6a `hyb92` 回归平铺 `256×64b 4B×4R×5W/bank` INT PRF + 单级并行 `9→4B×2W` FP WB 压缩 + 单生产路径 `prf_bank_arb`/`prf_fp_bank_arb`；`lint.sh` 0 告警，全 PRF 单测+`cec_prf_bank_arb` `PROVED_UNSAT` PASS，`fm_gate` 92/92 0 周期差）
depth: 12nm 商用工艺 9T（`0.667 ns`, `ULVT=0`, `--gate-clock`, `char_0p667.tcl`, `CHAR_TCL_MISSES=0`）4C Tier 2c DC：`prf` 完整收口 1.50 GHz——CPL **`0.57 ns`（`24 lv`）**、WNS **`0.00 ns MET`**、TNS **`0.00 ns`（0 违例）**、R2R **`0.59 ns / 0.00 ns MET`**、Area **`86,088.67 µm²`**（Comb `61,126.51` + Seq `24,962.15`，Leaf `282,724`，Regs `27,573`）、DRC **`0/0`**；对比 `355e64c` `hyb92` 基线（Tier 1：`108,173.65 → 100,500.81 µm²` `−7.09%`，CPL `0.84 → 0.79 ns`，TNS `−5,834 → −4,385 ns` `−24.8%`；Tier 2c 1h33m 仍 `WNS −0.50 ns / TNS −4,973.4 / 90,912.3 µm²`）
---

# prf 设计文档

> **2026-12-30 `rtl/w12-t1a-prf-ren`（Wave 12 Track 1A P0-4 + P1-6：移除 S6a `hyb92` 回归平铺 `256×64b 4B×4R×5W/bank` INT PRF + 并行 `9→4B×2W` FP WB 压缩 + 清理双路径与冗余 FF，12nm 4C Tier 2c DC 完整收口 1.50 GHz `WNS 0.00 ns / TNS 0.00 / 86.1k µm² / 0-0 DRC`）**：
> - **P0-4 移除 S6a `hyb92` 混合窄值池，回归平铺 `256×64b 4B×4R×5W/bank` INT PRF**：
>   - `prf_regfile.sv`（净减 `~1,800` 行）：彻底删除 `256×40b Lo + 92×24b Hi` 全部 `hi_meta_q` / `loc_free_q` / `sh_free_q` / `hi_ge_q` / `hi_low_q` / `hi_ovf_vio` / `PRE_HI_SEL` / `rob_younger_fast` 状态机与组合墙；直接以 4-Bank × 64 行 × 64b 平铺阵列配合 `5W/bank`（3 路直连 EXU 簇写口 + 2 路并行 LSB+MSB `ttg_first_set` 压缩 `{LSU[6..9], F2I[10]}` 写口，因子化 `8×8` 行预译码）与 `4B×4R` 均衡 `AOI22 → NAND4 → AOI22 → 4×复制 NAND4` 读出树（删除旧 `NAND2+OR2` 尾级，省 2 级 CMOS 门且保留 `N_RD_GRP=4` 扇出隔离）；
>   - `prf_wb_pipe.sv` + `prf.sv`：删除 11 路 `wb_is_wide` 比较器与触发器，将 `HAS_LD_ROB` 恢复为仅 4 路 Load（`−63` FF），移除 `USE_SEP_WB_BOX` 旧参数及全部 `prf2ren_hi_*` / `ren2prf_reclaim_*` / `prf2rob_hi_ovf_vio` / `rob_flush_keep_head` 端口；
>   - 同步移除 `trace-model`（`config.h` / `Exu.{h,cpp}` / `Ren.{h,cpp}` / `Rob.{h,cpp}` / `BackTop.cpp` / `SimCpu.cpp` / `IO.h`）全部 `hyb92` 代码（净删 376 行）与 `ttg_cfg_pkg.sv` 6 项 `PRF_LO/HI_*` 常量（`make cfg` 0 diff）；
> - **P1-6 单生产路径收口 + 并行 FP WB 压缩 + 静态参数断言**：
>   - `prf.sv`：将 FP 写回压缩重构为单级并行 LSB+MSB `9→4B×2W`（消除原两级串行 `u_left` 压缩链；仅保留 `ifndef SYNTHESIS` 控制影子给 `sva_prf`）；
>   - `prf_bank_arb.sv` + `prf_fp_bank_arb.sv`：删除所有历史兼容分支，归一为单生产路径（全部由 `iss_rr_reg` 纯 FF `t=0` 驱动），接入 `pre_agu_dup_cmp`/`pre_std_dup_cmp` 消除 10 组 4 路 bank 点积，压缩读字线反相树为 `NOR2+OAI22`，补齐 `g_cfg_chk` 静态参数断言；
> - **12nm 商用工艺 9T PPA A/B（`clk=0.667 ns`, `ULVT=0`, 对比 `355e64c` `hyb92` 基线）**：
>   - **Tier 1 Yosys+PT**：CPL **`0.84 → 0.79 ns`（`−50 ps`）**、WNS **`−0.27 → −0.22 ns`（`+50 ps`）**、R2R **`0.84 → 0.78 ns`（`−60 ps`, slack `−0.26 → −0.19 ns`）**、TNS **`−5,834.00 → −4,385.12 ns`（`−24.8%`）**、Total Area **`108,173.65 → 100,500.81 µm²`（`−7,672.84 µm² / −7.09%`）**、Comb Area **`84,999.51 → 76,201.27 µm²`（`−10.35%`）**、Leaf **`377,134 → 345,256`（`−31,878 / −8.45%`）**；
>   - **4C Tier 2c DC（`--gate-clock`, `char_0p667.tcl`, `CHAR_TCL_MISSES=0`）**：`prf` 新版 **`CPL 0.57 ns (24 lv)` / `WNS 0.00 ns MET` / `TNS 0.00 ns` / `R2R 0.59 ns (0.00 ns MET)` / `Cell Area 86,088.67 µm²`（Comb `61,126.51` + Seq `24,962.15`, Leaf `282,724`, Regs `27,573`） / `DRC 0/0`**（30–34 lv `hi_ovf_vio`/`REG2REG` 墙彻底清零；`355e64c` 基线于 1h33m 仍在 `WNS −0.50 ns / TNS −4,973.4 / 90,912.3 µm²`）；
> - **验证**：`lint.sh`（42 目录+`lint_chip`+`lint_soc`，normal & `-DSYNTHESIS`）0 告警、`tests/{fp_arb_rr_eq,fp160_banked_eq,prf_bank_arb,w5b_prf_eq}` 全绿（0 差）、`cec_check.sh --case prf_bank_arb` `PROVED_UNSAT`、8T `core_tb`（`FM+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（0 周期差 vs `ref_cycles_t1a.txt`）**。

> **2026-12-29 `rtl/lsu-wcb1c-byp`（Fast Track 3：拆分 `lsu_byp` 与 `lsu_wb_is_{w,h}` 支持 `lp_l3` 直连旁路）**：
> - `prf.sv` 新增参数 `USE_SEP_WB_BOX`（默认 `0` 兼容既有单测，`back_top.sv` 置 `1`）与 1-bit/口输入 `lsu_wb_is_w` / `lsu_wb_is_h`：在 `USE_SEP_WB_BOX=1` 下，`lsu_byp_{valid,dest_preg,result,is_w,is_h}` 专供 RR 级 `prf_bypass` 与 `prf_fp` 实时旁路（由 `u_lsu` 直出 `lp_l3` 驱动，完全绕开 `lp_wb`），而 WB 级 `ld_box_w_q` / `ld_box_h_q` 触发器改由 `lsu_wb_is_{w,h}`（接 `lsu2exe_wb_uop_is_{w,h}`）驱动以完整覆盖 WBP 浮点 load 写回装箱；对外顶层时序与功能严格等价（SMIC 12nm Tier 1 `lsu_byp_seam → exu_rdata_q`：`42–43 lv / 1.02–1.30 ns → 15 lv / 0.69 ns`；`fm_gate` 92/92 PASS，0 周期差）。

> **2026-12-29 `rtl/int-wbank-2p2`（`v4a_2p2_lsu2`：INT PRF `11W → 5W/bank` 分 Bank 写口压缩）**：
> - 基于 `v4a_2p2_lsu2` 的两项硬保证（SVA 逐拍守护）：① `2+2` 半绑定保证 EXU 通道 `{0,1,4}` 仅写 Bank 0/1、`{2,3,5}` 仅写 Bank 2/3（每 bank 固定 3 个 EXU 写口）；② LSU `<=2W/bank` 共享 FP2 F2I 保证 `{LSU 6..9, F2I 10}` 5 路中每 bank 同拍至多 2 路写回；
> - `prf_regfile.sv`（`BANKED_5W = 1`，由 `prf.sv` 开启）为每 bank 经并行 LSB+MSB 5→2 `ttg_first_set` 压缩 `{6..10}` 为 2 路 bank 局部写口，并与 3 路直连 EXU 写口合并为 **5 路 bank 局部写口**（6-bit 行 2×(3→8) 预译码），将 `reg_file_q[256]`（40b）主阵列的写多路器从 **`11:1 → 5:1`（−55%）**（合批后同步叠加 `USE_FAST_META_WR=1` 的 4 槽直译 `hi_meta_q` 写口）；同时裁剪每 bank `g_loc_b` 不可能命中的 3 路异簇 EXU 请求；
> - **验证（12nm Tier 1 Yosys+PT CCS `0.50 ns` + 整核门禁）**：`t1_prf_regfile_wrap` 组合面积 **`61,020.29 → 47,912.71 µm²`（`-13,107.6 µm² / -21.48%`）**、总面积 **`74,203.36 → 61,095.77 µm²`（`-17.66%`）**、叶单元数 **`254,485 → 206,198`（`-18.97%`）**、QoR 级数 **`35 → 32`（`-3 lv`）**、QoR CPL **`0.99 → 0.96 ns`（`-30 ps`）**、R2R 到达 **`0.90 → 0.90 ns`**（0 退化）；整核 `fm_gate` vs `v4a_2p2_lsu2` **92/92 PASS（0 周期差，SVA 0 错）**。

> **2026-12-29 `rtl/prf-fp-25lv`（严格 0-cycle `PRF FP + INT STD + hi_ge_q ≤ 25 lv` 全路径收敛，面积同步 −2.0%）**：
> - **根因**：`rtl/sub-sched-25lv @ 2524ce0` 中 `prf` 存在 4 类 >25 级路径：① FP PRF（DC `37 lv` / Tier 1 `33 lv`：`TOP` 160:1 `fp_byp_mask_q` 查表 + `u_fp_bank_arb` 4 级 Sklansky + `u_fp` 80:1 高扇出 + STD `TOP:2` mux）；② INT ALU/AGU/STD（Tier 1 `29–34 lv`：`u_bank_arb` 现算 AGU/STD 比较与 bank-local `is_unique`/`pr_p1/2`、`sext_one` 串接在 `bank_rd_hi → lo_half0[39]` 后、`g_pre_hi_meta` 跨 4 bank 共享 `r_lo_oh` 扇出 `192`、STD `src2_fp` 2 级 mux）；③ `loc_free_q → hi_ge_q / hi_low_q`（Tier 1 `25–26 lv / 0.89 ns`，32-bit `ttg_popcount` XOR CSA + 比较）；④ `wb_rob_idx_q → hi_ovf_vio / hi_meta_q`（Tier 1 `41–43 lv / 0.99 ns`，`ttg_rob_younger` 双波纹减法 + `sp_v` 组合计算 + 两级 4 阶串行前缀树 + 11:1 `hi_meta_q` 写 mux）；
> - **严格 0-cycle 改动（0 IPC / 0 TM / 0 FM 改动）**：
>   1. **FP 旁路免读纯 FF 化（`iss_rr_reg.sv` + `back_top.sv` + `prf.sv`）**：删除 `prf.sv` 内 160-FF `fp_byp_mask_q` 及全部 RR 级 FP 旁路查表逻辑，改由 `iss_rr_reg.sv` 在 ISS 级以 9 路零 `ttg_rob_younger` 的 `wb_fp_d_{valid,preg}` + `fdiv_byp_next_{v,preg}` 预计算并寄存纯 FF `iss2prf_fp_{rf_req_valid,b_valid,b_uniq,dup_cmp}`，在 RR 级 `t=0` 以 **0 门 TOP 延迟**直驱 `u_fp_bank_arb`（保留 `ifndef SYNTHESIS` SVA 逐拍校验）；
>   2. **`prf_fp_bank_arb.sv` + `prf_fp.sv`**：`NREQ=10, K=4` 新增 `PRE_DUP=1` 模式与 3 块压缩 3 级零 XOR 温度计前缀树（`g_blk10`，替代 4 级 Sklansky）；`prf_fp.sv` 将 `bank_rd_data_n` 按 `N_RD_GRP=2` 组复制降扇出（`fo=10→5`）；
>   3. **INT `prf_bank_arb.sv` + STD 互斥 OR2 融合（`prf.sv`）**：`prf_bank_arb` 新增 `PRE_AGU_EQ=1`/`PRE_STD_EQ=1`/`PRE_B_UNIQ=1` 接入 `iss_rr_reg` 纯 FF `agu_row_eq`/`std_eq`/`int_b_uniq`/`int_pr_p1/2`，并将 `TAIL_NP==6` 压缩为 3 对 2 级温度计树（`g_tail6`）；`prf.sv` 以 `!src2_fp` 门控 STD0/1 `int_rd_en[17..18]`，使 `src2_rdata` 与 `fsrc2` 严格互斥零值并以单级 `OR2` 合并 `lane_src2[11..12]`；
>   4. **`prf_regfile.sv`（`PRE_HI_SEL`、`hi_ge_q`、`hi_ovf_vio`、`hi_meta_q`）**：① `g_pre_hi_meta` 随 `hi_meta_q` 并行预读 1-bit `reg_file_q[PID][LO_W-1]` 生成 `rm_sext = !rm_v && rm_sign` 经 `g_hsel19` 直出 `sext_one`（彻底切断 `bank_rd_hi → lo_half0[39] → Hi[63:40]`），将 `r_lo_oh`/`r_hi_oh` 下沉至 bank 内降 4× 扇出并复制 `h0_oh`/`sext_one`；② `hi_ge_q[1..8]`/`hi_low_q` 以 4 级零 XOR 饱和温度计树（`USE_FAST_THERM8`）替代 32-bit `ttg_popcount`；③ 新增 4 门零 XOR 进位链比较器 `rob_younger_fast`、10-FF 纯 FF 容量标志 `sp_v_q[4][1:0]`/`ssp_v_q[1:0]`、2 级 3 块（`[3:0]/[6:4]/[10:7]`）11 路温度计前缀树（`g_lp2_11`/`g_slp2_11`）+ 直出 `loc_spill`/`sh_ovf_fast`，以及 4 槽直译 `hi_meta_q` 写多路器（`USE_FAST_META_WR`，省去 1,312 个 11:1 写 mux，整块 `prf` 面积净降 `−2,433 µm²`）；全部新增结构均附 `ifndef SYNTHESIS` SVA 位等断言。
> - **Tier 1（Yosys 12nm-LVT + PrimeTime CCS STA，`0.667 ns`, `UNC=0.05`, `IO=0.05`）Before (`2524ce0`) vs After**：
>   - `FP_PRF_FSRC`: **`33 → 22 lv`** (`0.9192 → 0.8478 ns`, `−11 lv`)；`STD_SRC2_ALL`: **`34 → 20 lv`** (`0.9816 → 0.9075 ns`, `−14 lv`)；`INT_ALU_RDATA` / `INT_AGU_RDATA`: **`29 → 19 lv`** (`0.9540 → 0.8830 ns`, `−10 lv`)；`RF_CANCEL_FP`: **`22 → 14 lv`** (`+129.9 ps MET`)；`RF_CANCEL_INT`: **`14 → 13 lv`** (`+129.0 ps MET`)；`HI_GE_Q`: **`25 → 14 lv`** (`0.8912 → 0.5724 ns`, **`+15.0 ps MET`**)；`HI_LOW_Q`: **`26 → 14 lv`** (`0.8560 → 0.5616 ns`, **`+22.9 ps MET`**)；`REG2REG_MAX`: **`41 → 30 lv`** (`0.9915 → 0.9378 ns`, `−11 lv`)；`HI_OVF_VIO`: **`43 → 34 lv`** (`0.9878 → 0.8641 ns`, `−9 lv, −124 ps`)；`iss_rr_reg`: `OVERALL_MAX=9 lv (+178.5 ps MET)`、`IN_TO_FF=10 lv (+189.1 ps MET)`；`prf` 面积 `123,201.6 → 120,768.6 µm²`（**`−2,433.0 µm² / −2.0%`**）。
> - **验证**：`doc_lint` 0 错、`scripts/lint.sh`（全 42 目录 + `lint_chip` + `lint_soc`）0 告警、`tests/{fp_arb_rr_eq,fp160_banked_eq,s6a_prf_eq,prf_bank_arb,w5b_prf_eq}` 全绿（0 误匹配）、8T `core_tb` `fm_gate` **92/92 PASS 且严格 0 周期差（`cycle_diffs=0`）**。

> **2026-12-29 `rtl/sub-sched-25lv`（严格 0-cycle ≤25 级时序优化：`prf_regfile` / `prf_bank_arb` / `prf_bypass` / `prf_fp` 全路径压平）**：
> - **根因**：Wave 10 `core_tile` / `prf` 12nm DC 中存在五条 >25 级瓶颈：① `prf_regfile` `PRE_HI_SEL` 的 `g_pre_hi_meta` 采用未因子化 `bank_m[r_row]` + `b_meta[r_bk]`（15 级 RVT 树）叠加不均衡 `g_hsel19`（33 级，全芯 #1）；② `loc_free_q → hi_ge_q` 串接 `popcount(20)` + 2 级 6-bit `min_loc` + 加法比较（27–28 级）；③ `dec_bcast_redirect → hi_ovf_valid` 串接两级 11-lane 前缀链 `g_lp2 → sh_req → g_slp2`（25–26 级）；④ `prf_bank_arb` 在 `PRE_PAIR_MASK=6'h3f` 下仍沿用 5 级串行 `g_k4_split` + 4 块 `g_addr19`，且 `prf_bypass` 三级串行多路器（`u_rf_bank` + `u_rf_data` + `any_byp`）被 `rf_data` `dont_touch` 阻隔（7–8 级）；⑤ FP PRF 路径（`fp_byp_mask_q` → `u_fp_bank_arb` → `prf_fp` 80:1 + 8:1 + `byp_hit`）达 33 级；
> - **严格 0-cycle 改动（0 顶层端口变化，`CHAR_TCL_MISSES=0`）**：
>   1. **`prf_regfile.sv` `PRE_HI_SEL` 重构**：利用 `bk_grant[r]==1 ⇒ req_preg[r][1:0]==b` 消除冗余 4:1 `b_meta[r_bk]`，按 bank 直接以 2D 独热平衡 `AOI22 → NAND4 → AOI22 → NAND4` 读取 `hi_meta_q`（15→6 级）；`g_hsel19` 改为到达时间分组反相树（早到 `0..15` 经 `AOI22 → NAND4 → NOR2` 加 `dont_touch` `early_n`，晚到 `16..18` 仅经 `AOI22 → NAND3` 2 级直入根部），`g_lo_bal8` / Hi 32:1 读出采用 `AOI22 → NAND4` 压缩级数；
>   2. **`prf_regfile.sv` `hi_ge_q`/`hi_low_q`**：以每 bank 并行单级 `ttg_popcount(32)` 计算 `reach_free[b] = popcount({sh_free_q, loc_free_q[b]})` 并按 bank 相与 `∀b (reach_free[b] >= i)`，彻底消除 2 级 `min_loc` 比较树与二次加法（28→~12 级）；
>   3. **`prf_regfile.sv` `hi_ovf_valid`**：基于 4 bank 分区互斥与纯 FF 容量 `sp_v`/`ssp_v`，以每 bank 4-bit `ttg_popcount(11)` 推导 3-bit 溢出温度计 `bs1..bs3` 并直接合并判断 `tot_spill > sh_cap`（附 `assert (hi_ovf_valid == |lane_ovf)` SVA），彻底绕开 `g_lp2 → g_slp2` 串链（26→~17 级）；
>   4. **`prf_bank_arb.sv` + `prf_bypass.sv`**：`PRE_DEC && &PRE_PAIR_MASK && PAIR_N==12` 下用 4 级 pair 压缩温度计前缀树（6 对纯 FF `P0..P5` 仅 3 级算出 `tot_0_11` 与 3 级 `tp[0..5]` 并行，末级 1 步合出 `p[12..17]`）取代 5 级 `g_k4_split`，`g_addr19` 同步采用 2 级晚到根 `NAND3(early_n, p16_17_n, p18_n)`；`prf_bypass.sv` 移除 `rf_data` 阻隔并将 `u_rf_bank + u_rf_data + any_byp` 融合为 4 级反相树 `AOI22 → NAND2 → AOI22 → NAND3(kp0_n, kp1_n, byp_data_n)`；
>   5. **`prf.sv` + `prf_fp_bank_arb.sv` + `prf_fp.sv`**：`prf.sv` 用平衡 `4×4×10` 2D 反相树查找 `fp_byp_mask_q`；`prf_fp_bank_arb.sv` 的 `g_addr10` 采用 2 级晚到根 `NAND2(early_n, p89_n)`；`prf_fp.sv` 将 80:1 读出重构为 `AOI22 → NAND4` + `AOI22 → NAND3/2 → NOR2` 并融合 `u_rf + byp_hit` 为 3 级反相树 `OAI22 → AOI22 → NAND3`。
> **2026-12-28 `rtl/w10-prf-rr`（Wave 10 Track 3 严格 0-cycle 优化：消除整核 Wall 2 `RR → PRF → EXU` 与 Wall 3 `#21` `ld_box_w_d`）**：
> - **根因**：Wave 9 `core_tile` 12nm 商用工艺 Top DC 中，Wall 2（`u_iss_rr → u_prf/u_bank_arb → u_prf/u_regfile → u_prf/u_bypass → u_exu`，占 Top-100 `18/100`）受三段串联瓶颈叠加：① `PRE_PAIR_MASK = 6'h3c` 跳过口 4/5 `pair_eq[1:0]`，迫使 12/18 路径在 RR 级现算 6-bit `pair1_row_eq`（`+50–90 ps`）；② `u_regfile` 末级 8:1 读出被综合成慢速 `OR4V1` 直驱 16 路 `prf_bypass`（单门 `+90 ps`）；③ `u_bypass` 未隔离被展平为 12 级串行 `AOI21/OAI21` 阶梯（`190–300 ps`）。此外 Wall 3 `#21`（`prf.sv:620`）用 32-bit/16-bit 比较器推算 `ld_box_w_d`/`ld_box_h_d`（`+150 ps`）；
> - **严格 0-cycle 改动（0 IPC / 0 TM / 0 FM / 0 顶层外部端口变化）**：
>   1. **补全 `PRE_PAIR_MASK = 6'h3f`（`iss_rr_reg.sv` + `prf.sv`）**：`iss_rr_reg` 为口 4/5 同步预寄存 `pair_eq_q[1:0]`（仅 `+2` FF，利用 `u_isu` 充裕时序裕量），`prf.sv` 置 `PRE_PAIR_MASK = {ALU_NUM{1'b1}}`（`6'h3f`），彻底消除 `u_bank_arb` 入口 `pair0/1_row_eq` 比较器；
>   2. **重平衡 `prf_regfile.sv` 读出树 + 按消费者分组复制输出驱动（`N_RD_GRP = 4`）**：`PRE_HI_SEL == 1` 下将 Lo/Hi 末级 8:1 归约重构为平衡 2 级反相 `OAI22 → NOR2` 半路（`(* dont_touch = "true" *)` 阻止 `OR4` 堆叠），并在出口按 4 组消费者（`r=0..4 / 5..9 / 10..14 / 15..18`，扇出 `16 → 4–5`）复制末级 `NAND2`（Lo）/ 融合 `sext_one_n` 的末级 `NAND3`（Hi，零额外符号扩展级）；`N_RD_GRP` 默认 `1` 兼容单测、`prf.sv` 置 `4`；
>   3. **并行化 `prf_bypass.sv` 旁路归约**：利用 `lsu_en` 受 `non_fu_en = src_ok && !use_fu` 门控与 `use_fu` 严格互斥的恒等式，将早到纯 FF `fu_sel`/`wb_hits` 与 `lsu_data` 并行合成为 `byp_data = lsu_any ? lsu_data : (use_fu ? fu_data : wb_data)` 和 `any_byp = use_fu | lsu_any | wb_any`，在 `rf_data` 与 `byp_data` 上施加 `(* dont_touch = "true" *)` 隔离屏障，仅于根部单级 2:1 多路器 `rdata = any_byp ? byp_data : rf_data` 汇合，彻底杜绝 `compile_ultra` 折叠为串行 `AOI21/OAI21` 阶梯；
>   4. **消除 `prf.sv:620` 32-bit 装箱比较器（`#21`）**：直接用已有 1-bit `lsu_byp_is_w[k] | lsu_byp_is_h[k]` 与 `lsu_byp_is_h[k]` 驱动 `ld_box_w_d`/`ld_box_h_d`（`+150 ps`、零面积开销），保留 `ifndef SYNTHESIS` SVA 逐拍核验与 `exe2prf[WB_LD_BASE+k].fresult` 完全位等。
> - **12nm 商用工艺 9T 4C 真实 DC A/B（`0.667 ns`，`ULVT=0`，`VER-721=0`，对比 Wave 9 `main @ eee98e6`）**：
>   - **联合三模块接缝 `u_isu + u_iss_rr + u_prf` A/B（保留全部接缝 `u_isu`/`u_iss_rr`/`u_prf`/`u_bank_arb`/`u_regfile`）**：WNS **`−0.1898 → −0.1657 ns`（`+24.1 ps`）**、`reg2reg` **`−0.19 → −0.17 ns`（`+20 ps`）**、TNS **`−6,028.41 → −4,354.95 ns`（`+1,673.46 ns` / `−27.8%`）**、总面积 **`219,839.71 → 219,740.90 µm²`（`−98.81 µm²`，叶单元 `−7,829`）**；Top-100 路径中口 4/5 `pair_eq` 根路径由 **`26/100 → 0/100`**、`INT Lo[39:0]` 由 `5/100 → 1/100`、`ISS→RR`（含 `pair_eq_q`）为 **`0/100`**（零回归），`u_iss_rr/uop_q[4/5] → prf2iss_rf_cancel → u_isu` 退出 Top-30 `reg2reg`；白盒门级：`u_regfile` 出口由 Wave 9 整核 `OR4V1 (+90 ps, fo=16)` 压至 `CLKNAND2V2 (+20 ps, fo=4)`，`u_bypass` 由 `190–300 ps`（9–12 级串链）压至 **`100 ps`（4 级）**（整缝单条边界 `max_trans=1`, `max_cap=0`）；
>   - **`prf` 单模块洁净同约束 Tier 2c DC A/B（`CHAR_TCL_MISSES=0`、`OPT-1721=0`、`VER-721=0`、DRC **`0/0`**）**：WNS **`−0.24 → −0.23 ns`（`+10 ps`）**、`reg2reg` **`−0.23 → −0.22 ns`（`+10 ps`）**、Top-25 `RR→EXE` 中整数路径由 **`9/25 → 1/25`**（口 4/5 `1→0/25`，前 4 均为未改动 FP 路径）、`ld_box_w_q`（`#21`）由 6 级 32-bit 比较器压至 2 级纯 1-bit `NOR2→CLKNOR2`（`+50 ps` 于限幅单模块 / `+150 ps` 于整核真实负载）、面积 `110,420.86 → 110,691.21 µm²`（`+270.35 µm²` / `+0.24%`，`0` 新增 FF）；
> - **验证**：`doc_lint` 0 错、`scripts/lint.sh`（全 42 目录 + `lint_chip` + `lint_soc`）0 告警、`tests/s6a_prf_eq`（100k×2 + 5/5 FI）、`tests/fp_arb_rr_eq`（200k×2 + 5/5 FI 含新增 `flw/flh` NaN-box 随机激励与 `fi_ld_box_w`）、`tests/w5b_prf_eq`（200k×2 + 5/5 FI）、`tests/prf_bank_arb`（200k）、Bitwuzla/ABC 形式等价 `cec_check.sh`（`prf_bank_arb` `PRE_PAIR_MASK=6'h3f` + 新增 `w10_prf_comb` 覆盖 `prf.sv:620` + 生产 `prf_bypass` + `prf_regfile` 平衡读出树，`2/2 PROVED_UNSAT` + `2/2 FI SAT_CEX`）、`run_sby_suite.sh` 12/12 PASS、8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate.sh` **92/92 PASS 且与 Wave 9 `main` 严格 0 周期差（`cycle_diffs=0`）**。

> **2026-12-27 `rtl/w9-cut-prfhi-bpuloop`（Wave 9 Track 6 严格 0-cycle 修复 `#22`：消除 `S6a` `prf_regfile` 上半 24b `Hi` 池串行二次寻址 `460 ps` 墙）**：
> - **根因**：整核 `core_tile` 12nm 商用工艺 DC 暴露 `u_iss_rr/rr_uop[4][src1_preg][5]` → `u_bank_arb`（`470 ps`）→ `u_regfile`（`bank_rd_lo → bank_rd_data[500]` = `Hi[52]`，`460 ps`）→ `u_bypass`（`200 ps`）→ `u_exu/slot_q[0][src1_rdata][52]` 共 `1.20 ns`（`6/100` 路径）；其中 `u_regfile` 在 `bank_rd_lo/hi` 到达后串行执行 `64:1 hi_meta_q` 查表 + `2→4` 译码 + `32:1` Hi 池多路器，令 `Hi[63:40]` 比 `Lo[39:0]` 慢 `~260 ps`；
> - **0-cycle 修复（0 IPC / 0 TM / 0 FM / 0 外部端口变化）**：
>   - `prf_bank_arb.sv` 零新增门导出已算出的独热授权向量 `bank_rd_grant[NBANK*K*NREQ-1:0]`；
>   - `prf_regfile.sv` 新增 `PRE_HI_SEL`（`prf.sv` 置 `1`）：① `t=0` 从纯 FF `req_preg[0..18]` 与纯 FF `hi_meta_q[0..255]` 并行预读并预译 13-bit 独热 Hi 选通 `{hi_valid, h1_oh8[7:0], h0_oh[3:0]}`（其中 `h1_oh8 = hi_valid ? (8'b1 << hi_idx[4:2]) : 8'b0`，`~0.25 ns` 即就绪，早于 `bank_rd_grant`）；② 每 bank 读口以 4 块平衡 `(* dont_touch = "true" *)` `19:1 × 13b` 独热多路器与 `g_addr19` 并行选通，与 `bank_rd_lo/hi` 同拍抵达；③ `Lo[39:0]` 主读阵列宽度由 `46b → 40b`（扇出减 `13%`），`Hi[63:40]` 改为单级 `4:1 (h0_oh) → 8:1 (h1_oh8)` + 末级单 `OR2` 符号扩展合并（`hi_pool_out | {24{!rd_hi_valid & rd_lo[39]}}`），使 `Hi[63:40]` 延迟压至 `≤ Lo[39:0]`；附 `ifndef SYNTHESIS` SVA 逐拍核验 `PRE_HI_SEL` 与 `64:1` 原路径 100% 位等。
> - **12nm 商用工艺真实 DC A/B（4C 标准 `compile_ultra` + DRC，`0.667 ns`，`ULVT=0`，`CHAR_TCL_MISSES=0`，`OPT-1721=0`，`VER-721=0`，双侧保留 `u_bank_arb` + `u_regfile` 层级）**：`u_regfile` 内部 `Hi[63:40]` 延迟 **`350–370 → 230 ps`（`−120 ~ −140 ps`，与 `Lo[39:0]` `210–250 ps` 对齐）**；整模块 WNS **`−0.25 → −0.23 ns`（`+20 ps`）**、`reg2reg` **`−0.24 → −0.22 ns`（`+20 ps`）**、TNS **`−2,927.36 → −2,654.55 ns`（`+272.81 ns / −9.3%`）**、Area `105,972.73 → 110,616.97 µm²`（`+4,644.24 µm²`，其中 `u_bank_arb` 减压省 `−500.10 µm²`）、DRC **`0 / 0`**；验证：`doc_lint` 0 错、`lint.sh`（42 目录+`lint_chip`+`lint_soc`）0 告警、`s6a_prf_eq`（100k×2 + 5/5 FI 含 `fi_pre_hi_sel`）、`w5b_prf_eq`（200k×2 + 5/5 FI）、`fp_arb_rr_eq`（200k×2 + 4/4 FI）、`fp160_banked_eq`（200k×2 + 4/4 FI）、`prf_bank_arb`（200k×3 + 3/3 FI）、`w2_prf_isu_eq`、`cec_check --all`（36/36 + 13/13 FI）、`SBY 12/12`、`fm_gate 92/92`（0 周期差）、`linux26 26/26`（`PMU_CMP=1, SVA=1`, 0 周期差）。

> **2026-12-27 `rtl/fix-fp-bank-arb-rr`（严格 0-cycle 跨接缝时序修复：将 `u_fp_bank_arb` 与 FP 旁路排除从 ISS `iss_rr_reg` 迁入 RR `prf` + 160-bit 纯 FF `fp_byp_mask_q` 预译码）**：
> - **根因**：`EXP-121`（`FPRF=160`）原将 9 路 `wb_fp_d_preg` 比较、`fdiv_byp_next_preg` 比较与 `prf_fp_bank_arb`（`10R → 2B×4R`）串接在 ISS 末级（`iss_rr_reg` 触发器之前），在整核 `core_tile` 12nm 商用工艺 DC 中与 `u_isu` 发射选择（`IQ_FP` 3 口串选 / `lsu2iss_cancel_valid`）叠加形成 `−0.68 ~ −0.70 ns` 跨接缝硬墙（占优化末期 Top-16 最差终点中 14 条），迫使漏电回收将周边模块一起下调至 `−0.70 ns`；
> - **修复（严格 0-cycle、0 IPC 变化、0 TM/FM 改动）**：将 `prf_fp_bank_arb u_fp_bank_arb` 与 FP WB/FDIV 旁路免读判定迁入 `prf.sv`（RR 级 `t=0` 从纯 FF 启动，与整数 `19R → 4B×4R` `u_bank_arb` 架构对称）：
>   - `iss_rr_reg.sv` 彻底删除 `u_fp_bank_arb`、9 路 `wb_fp_d_*`、`fdiv_byp_next_*` 端口及全部 **239** 个 FP 字线/`rd_sel`/取消/有效触发器（ISS 级 0 FP 组合逻辑，`iss_rr_reg` 面积 **`3,728.4 → 2,444.4 µm²` / `−34.4%`**）；`back_top.sv` 同步删除 `g_wb_fp_d` 组合块、`ttg_rob_younger` 引入与 5 条 `rr_fp_*` 宽总线，改为将纯 FF `exu_fdiv_byp_next_{v,preg}` 直连入 `u_prf`；
>   - `prf.sv` 在写回锁存级将 9 路 `FP_WB_WL` 通道（含 `!rob_bcast_flush` 与 `ttg_rob_younger` 误预测杀，与 `prf_wb_pipe` 完全一致）及 1 路 `exu2prf_fdiv_byp_next_{v,preg}` 经因子化 `16 × 10` 2D 译码预寄存为 **160-bit 纯 FF 位图 `fp_byp_mask_q[159:0]`**（相对删除的 239 FF 净省 **−79 架构 FF**，消去 RR 级 100 组 8-bit 比较器 / `800` XNOR）；RR 级 `t=0` 仅做 `16:1 → 16:1` 1-bit 位图查表，并与 `prf_fp_bank_arb` 新增显式 `dup_req_valid`（直连纯 FF `fp_base_valid`，7 组同 uop 比较器 `t=0` 并行启动）及到达时间均衡 `g_addr10` 协同驱动 `u_fp`（`prf_fp.sv` 将晚到 `rf_data` 隔离至末级单 2:1 mux）与 `prf2iss_rf_cancel[15:11]`（`FP0` 恒 0、`STD0/1` 相或 INT/FP cancel，保留 `!rob_bcast_flush` 门控与完全独立的 `function automatic` SVA 预言机逐拍校验 160-bit `fp_byp_mask_q` 与 10-bit `fp_rf_req_valid`）；
> - **12nm 商用工艺真实 DC（4C 标准 `compile_ultra` + DRC，`0.667 ns`，`ULVT=0`，`VER-721=0`）**：
>   - **联合三模块接缝 `u_isu + u_iss_rr + u_prf` A/B（保留全部 3 处 `set_ungroup false` 接缝）**：WNS **`−0.2940 → −0.2316 ns`（`+62.4 ps`）**、CPL **`0.88 → 0.85 ns`（`−30 ps`）**、TNS **`−9,880.5 → −6,916.3 ns`（`−30.0%`）**、DRC **`3/0 → 0/0`**、Seq **`51,324 → 51,278`（`−46` FF）**、总面积 `213,513.5 → 216,184.3 µm²`（`+1.25%`，其中 `u_iss_rr −1,284.0 µm² / −34.4%`、`u_isu −323.5 µm²`）；Top-100 路径中 `ISS→RR FP`（`u_iss_rr/fp_bank_rd_*`）由 `2/100 (−0.2932 ns)` 降至 **`0/100`**、`prf2iss_rf_cancel[15:11] → u_isu` 为 **`0/100`**、`fp_byp_mask_q`（D/Q 两侧）均为 **`0/100`**，`#1` 为未改动 `u_prf/u_regfile/loc_free_q → hi_ge_q`（`−0.2316 ns`）、`#2` 为未改动 INT RR（`−0.2315 ns`）、`#4` 为未改动 `u_isu` 内部（`−0.2314 ns`），`RR→EX FP`（`−0.2313 ns`）严格快于上述三类未改动主链；
>   - **`prf` 单模块洁净同约束 Tier 2c DC A/B（`CHAR_TCL_MISSES=0`、`OPT-1721=0`、`VER-721=0`，双侧均保留 `u_bank_arb` 层级并施加 `prf2iss_rf_cancel[11..15]` 真实 `0.433 ns` 出口延迟）**：WNS **`−0.24 → −0.25 ns`（QoR `−10 ps`；4 位小数 `−0.2363 → −0.2531 ns`，`#1..#6` 全为未改动 INT RR）**、CPL `0.77 → 0.78 ns`、Area `103,867.6 → 105,623.9 µm²`（`+1,756.2 µm²`，Seq `26,286 → 26,446` 含 `+160` 位图 FF）、DRC **`0/0`**；Top-100 中 `fp_fsrc` **`0/100`**、`u_wb_pipe` **`0/100`**、`fp_byp_mask_q` D 端 **`0/100`**、`prf2iss_rf_cancel[15:11]` 仅 `1/100`（`−0.2518 ns` 快于 `#1`）、`u_fp/reg_file_q → exe` 由 `−0.11 ns` 改善至 **`+0.19 ns MET`（`+300 ps`）**；
> - **全门禁与专项等价验收**：`doc_lint` 0 错、`lint.sh`（42 目录+`lint_chip`+`lint_soc`）0 告警、新增跨拍迁移并排等价测试 `tests/fp_arb_rr_eq`（生产 `iss_rr_reg+prf` vs 独立旧版 ISS 预仲裁参考 + 黄金平铺 FP RF，200k×2 + 4/4 FI 全捕获）、`fp160_banked_eq`（200k×2 + 4/4 FI）/`s6a_prf_eq`（100k×2 + 4/4 FI）/`w5b_prf_eq`（50k×2 + 5/5 FI）/`prf_bank_arb`（200k×3）/`w2_prf_isu_eq` 全绿、`cec_check --all 36/36 + 13/13 FI`、`SBY 12/12`、8T `core_tb`（`FM+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（0 周期差，独立 SVA 0 触发）**、多机 `linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS（0 差）**。

> **2026-12-26 `rtl/s6a-prf96-rtl`（S6a：RV64+Sv39 位分段窄值 INT PRF `256×40b Lo + 4B×20 Local + 12 Shared = 92×24b Hi` 整核默认落地）**：
> - **为什么选用混合 `4B×20 Local + 12 Shared = 92×24b`（而非平铺 `1×96` 共享池）**：
>   - 12nm 实测预研对比显示：平铺 `1×96` 共享池需 `7b hi_idx` 与 `16 × 96:1 × 24b` 读多路器，不仅把组合面积优势腰斩（Yosys 12nm Comb 仅 `-5.2k µm²` vs 基线 `52.9k`），还将给 `RR` 路径引入 `~+120–180 ps` 退化；
>   - 混合 `4B×20 Local + 12 Shared = 92×24b` 使每个 bank 可达槽位数恰好为 `L + S = 20 + 12 = 32 > 31` 架构 GPR（**数学严格零死锁**、`5b hi_idx`、`46b` Lo+Meta 窄阵列、`2 × (4:1→4:1) → 3:1` 平衡 32:1 Hi 读多路器与原 16:1 同深），12nm Yosys Comb 降至 `40.8k µm²`（`-12.0k µm²`，优于原 `4×16` 原型的 `41.3k`）同时保留 92 槽总容量与 12 槽单 bank 突发溢出缓冲；
> - **零瓶颈正式写路径（v2 消除原型 `reg2reg -0.30 ns` 与 v1 `RR -0.60 ns` 抢占）**：
>   - `prf_wb_pipe.sv` 在锁存 `exe_result` 的同时预计算并寄存 11-bit `wb_is_wide_q`（纯 25-bit 符号扩展比较 `res[63:40] != {24{res[39]}}`，零依赖 `flush`/`mispred`），并将 `HAS_LD_ROB` 扩展至全部 11 路整数写通道（`WB_INT_RES_MASK`）输出 `wb_rob_idx_q/flag_q`；
>   - `prf_regfile.sv` 在 WB 级采用**零 XOR 单调温度计 `pick2`**（每 bank 最多 `PRF_HI_BWR_PORTS = 2` 路本地宽写 + 溢出共享池 `PRF_HI_SWR_PORTS = 2` 路/拍，严格低口优先）与**并行 LSB+MSB `ttg_first_set`**（`0-XOR` 选空闲槽）；极少数溢出通道经 **1 级并行两两年龄矩阵**（基于纯 FF `wb_rob_tag` 预计算，取代 4 级串行锦标赛树）输出最老 `prf2rob_hi_ovf_vio` 触发 ROB `flush_self` 重放，零 WB 反压；
>   - **精确生命周期与 SVA 守恒**：提交晋升由 ROB 原始纯 FF `rob_head_tag_idx/flag` 驱动；误预测（`dec_bcast_mispred`）与全局冲刷（`rob_flush_q`，按 `rob_flush_keep_head` 保留提交态冲刷头指令）即时回收推测槽；架构旧映射 `old_dest_preg` 由 `ren` 纯 FF `ren2prf_reclaim_valid/preg`（经 `ren_arch_cnt` 兼容 move elimination）回收；内置 `ifndef SYNTHESIS` SVA 逐拍核验 `popcount(all_free) + live_hi == 92`、`hi_idx` 双射唯一性、无双重释放、无 `p0` 写宽；
>   - **零死锁解耦 Rename 节流**：`prf_regfile.sv` 直接从纯 FF `loc_free_q[0..3]` 与 `sh_free_q` 计算 `min_b(loc_free_cnt[b]) + sh_free_cnt` 并寄存输出 `prf2ren_hi_low`（`< 8`）与 `prf2ren_hi_ge[8:1]` 至 `ren`（彻底斩断 WB/reclaim/mispred 到 `hi_ge_q` 的跨路径耦合；后端非空且 `hi_low` 时暂停整数目的重命名，后端空时放行 `min_reach_free >= 1` 条，100% 对齐 `trace-model` `Exu::comb_hi_state / seq`）；
> - **12nm 商用工艺真实 DC（4C 标准 `compile_ultra` + DRC，`0.667 ns`，`ULVT=0`，`CHAR_TCL_MISSES=0`，对比归档 `prf_fp160_base` `107,464.63 µm²`）**：
>   - 总面积 **`107,464.63 → 101,268.82 µm²`**（**`-6,195.81 µm²` / `-5.77%`**；INT 侧 `81,700.88 → 75,714.40 µm²` **`-7.33%`**，其中 `u_fp` `25,763.75 → 25,554.42 µm²`）、FF **`27,633 → 26,286`**（**`-1,347` FF**）、时钟引脚电容 **`16.3489 → 15.8673 pF`**（`-2.95%`）、总功耗 **`145.25 → 137.44 mW`**（**`-7.81 mW` / `-5.38%`**，INT 侧 `-8.17%`）；
>   - 时序与 DRC：**`RR` 路径 `iss2prf_rf_req_valid → prf2exe_uop` 严格 `-0.46 → -0.46 ns`（`1.04 ns`，`0 ps` 退化，Lo bit 2 与 Hi bit 62 同拍到达！）**、整块 WNS **`-0.65 → -0.62 ns`（`+30 ps` 改善，仍位于未改动 `exe2prf[1]` EXU 旁路，CPL `0.25 ns` / 4 级）**、`prf2rob_hi_ovf_vio` `-0.45 ns`、`hi_ge_q` `-0.41 ns`（RVT 最小尺寸省面积）、`hi_meta_q` `-0.37 ns`、`hi_recl` `-0.24 ns`、`rfq→exe` `-0.12 ns`、**DRC `0 / 0`**；
>   - **验证**：`doc_lint` 0 错、`lint.sh`（42 目录+`lint_chip`+`lint_soc`）0 告警、`tests/s6a_prf_eq`（100,005 拍 `sim+--assert` SVA + 100,005 拍 `-DSYNTHESIS` + 4/4 FI）PASS、`tests/w5b_prf_eq`（50k×2）PASS、整核 8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS 且 0 周期差**（含新增 `s6a_wide_stress` 4,969 拍零活锁）；225 切片宽值敏感 SPEC06/17 实测（vs `main@38e8803`）估算全集 **SPEC06 `-0.038%` / SPEC17 `-0.008%`**。

> **2026-12-26 `rtl/lp-amo`（Candidate 2 删除 `std0_borrow` 借口与 `STD0` AMO `src1` 读口复用）**：
> - `AMO.RMW` 迁移至 LSU `lp_amo` 后，`STD0` 不再读 `src1`；`iss_rr_reg.sv`、`back_top.sv`、`prf.sv` 彻底删除 `rr_std0_borrow` / `iss2prf_std0_borrow` / `std0_borrow_s1` 全部端口、寄存器、旁路复用与 SVA；`R_STD1`（请求者 18）直连 `STD1`（口 12）的 `src2`，`STD0`/`STD1` `src1_rdata` 恒为 0。

> **2026-12-26 `rtl/fp160-banked`（EXP-121 旗舰：`FPRF=160` + Port 15 `fsrc3` 死口裁剪 `11R→10R` + ISS 预仲裁 `2B×4R` 读 + `4B×2W_sh_2fpu` 共享写）**：
> - **`FPRF_NUM = 160` + `11R → 10R` Port 15 `fsrc3` 裁剪**：`FP2`（口 15）仅承载 `FDIV`/`FMISC`（最多 2 源），裁剪未用 `fsrc3` 读口并将逻辑浮点读口由 11 降至 **10**（`FP0` 3 + `FP1` 3 + `FP2` 2 + `STD0/1` 各 1，新增 SVA 断言 `!(iss2prf_uop[15].valid && iss2prf_uop[15].src3_en)`）；
> - **新增 `prf_fp_bank_arb.sv`（`10R → 2B×4R`，在 `iss_rr_reg` 中于 ISS 末级预仲裁）**：按 `bank = fp_idx[0]` 分 2 读 bank（每 bank 80 项×4 读口，`K=4 >= 3` 零 3 源 FMA 活锁、零操作数收集器，`FP0` 恒不取消），仅 7 个同 uop 8-bit 比较器（0 跨 uop CAM），采用零 XOR/XNOR 单调温度计 Sklansky 前缀树并直接输出 `8×10` 2D 独热行字线，寄存后在 RR 拍 `t=0` 直驱 `prf_fp` 与纯 FF `prf2iss_rf_cancel[15:11]`；
> - **`prf_fp.sv` 与 `prf.sv` 升级为 `2B×4R` 分 bank 读 + `4B×2W` 共享分 bank 写**：保留平铺 `reg_file_q[FPRF_NUM]` 兼容测试台探针；读侧直收 `iss_rr_reg` 寄存的 2×4 路 `8×10` 2D 独热字线做两级 `8:1 → 10:1` 选通；写侧由 `prf.sv` 将 4 路 FP 域过滤后的 load 写回 + 2 路压缩 FPU 写回按写 bank `fp_idx[1:0]` 经 `ttg_pick_k #(.N(6), .K(2))` 压缩至 `4 × 2 = 8` 路写口，每寄存器写 mux 由 `6:1 → 2:1`（`8×5` 因子化译码），WB 旁路按同写 bank 比较由 `6 → 2` 路/读口（`60 → 20` 比较器）；新增全套 `ifndef SYNTHESIS` SVA（`fpu_wr <= 2`、`ld_fp_wr <= 4`、单 bank 写 `<= 2`、`fp_rf_req_valid` 全等预言机、`!prf2iss_rf_cancel[13]`）。

> **2026-12-25 Wave 8 `W8-D`（`EXP-121` 死口 Port 15 `fsrc3` 裁剪 `11R→10R` + `C4` `prf_bank_arb`/`prf_bypass` 0-cycle 时序优化，零外部端口改动、零 `iss_rr_reg` 退化）**：
> - **`EXP-121` 0-cycle 死口清理（`prf.sv`）**：`Port 15`（`FP2 = FDIV | FMISC`）永不执行 3 源 FMA，其 `fsrc3` 读口悬空未用；`11R→10R` 在独立 `FPRF=96` `prf_fp` 12nm DC 中省 `-1,010.78 µm² / -3.62%`（`-4,283` cells，逻辑级数 `12→10`，`0/0` DRC），随后与 `rtl/fp160-banked` 合体演进至 `FPRF=160 2B×4R + 4B×2W`；
> - **`C4` 整数 PRF 关键路径压缩（`prf_bank_arb.sv` + `prf_bypass.sv`）**：
>   1. `prf_bank_arb.sv`（`K==4`）重构为 3 路到达时间感知温度计前缀树（`c03 ⊕ m_alu ⊕ m_tail`），用 6-bit 行等号恒等式（`c01_p1 = b_req[0]|b_req[1]` 纯 FF，`c01_p2 = b_req[0]&b_req[1]&~pair0_row_eq`）将晚到 Port 4/5 深度由 5 级压至 3 级；AGU 组内去重改为 6-bit 行号比较（`agu_row_eq[10]`）并在 bank 内直接以纯 FF `b_req` 门控（去掉 bank 位 `[1:0]` 比较与跨 bank 4 路 OR；不改动 `iss_rr_reg.sv`）；`g_addr` 19:1 行独热多路器按 4 块扇出-1 `(* dont_touch = "true" *)` 平衡归约，阻止综合器折叠为 7 级串行 `OAI21/AOI21` 链；
>   2. `prf_bypass.sv` 以 `early_byp_sel = lsu_any | wb_any` 将早到 11 路 `wb_data` 与晚到 `rf_data` 彻底隔离（`rf_data` 仅经 2 级 MUX2 直出 `rdata`）；
>   3. **12nm 商用工艺真实 DC A/B（`prf`, `0.667 ns`, `ULVT=0`, 4C 标准 `compile_ultra`, 0 端口差异, DRC `0/0`）**：`u_bank_arb` 出口 `bank_rd_lo` **`0.57 → 0.42 ns`（`-150 ps`）**、`u_regfile` 出口 `bank_rd_data` **`0.85 → 0.70 ns`（`-150 ps`）**、`reg2reg` `-0.10 → -0.09 ns`、整块 `prf` TNS **`-2,130.16 → -1,794.15 ns`（`+336.01 ns / -15.8%`）**（WNS `-0.77 → -0.78 ns` 属未改动 `exe2prf[1]` 路径 `10 ps` EDA 噪声）；经 Yosys CEC `prf_bank_arb` `PROVED_UNSAT`（`fi_prf_bank_arb` `SAT_CEX`）、`tests/prf_bank_arb` 200k + 3 FI、`w5b_prf_eq` 200k + 5 FI、`w2_prf_isu_eq` 与整核 `fm_gate 85/85`（`cycle_diffs=0`）验证。

> **2026-12-24 `rtl/w7c-prf-exu`（Wave 7 W7-C：Wall #1 纯 FF 入口 + `prf_bypass` 去串链优化，0 周期变化）**：
> - `prf` 接收来自 `iss_rr_reg` 的纯 FF 预译码信号 `iss2prf_rf_req_valid[19]`、`iss2prf_bank_oh[19][4]`、`iss2prf_pair_eq[5:2]`（`PRE_PAIR_MASK=6'b111100`）与 `iss2prf_std0_borrow`（附 SVA 恒等断言），使 `prf_bank_arb` 在 `t=0` 直接从纯 FF 启动（跳过 `prf.sv` 6 层 `rf_req_valid` 资格化、4×2→4 bank 译码与口 0..3 8-bit 同 uop 比较器）；
> - `prf_bypass` 改由 `non_fu_en && !wb_any` 直接门控 4-bit `rf_k_sel` 与 11-bit `wb_hits`（消去 64-bit `early_data` 选通），将 `lsu_byp_valid` 移至 `lsu_tag_ok` 末级单门并直传原始 `lsu_byp_valid`（消去 `lsu_byp_int_v` 串联门），末级改为清晰的 2:1 `lsu_any ? lsu_data : early_data` 与 `use_fu ? fu_data : non_fu_data` 选择结构，避免 `compile_ultra` 将 37 路旁路压成 12 层 `AOI21/OAI21` 串链。

> **2026-12-20 `rtl/w4e-ipc-recovery`（Wave 4E `Rec-F`：`4-Bank × 4R/bank` 整数 PRF + 17 比较器低深度组内去重）**：
> - `PRF_BANK_RD_PORTS` 由 3 增至 **4**（由 `make cfg` 从 `trace-model/include/config.h` 同步）：4 个 64 项整数 bank 各配 4 个 `64:1` 读口（共 `4 × 4 = 16` 个读口）；`prf_bypass` 的 `rf_sel` 独热多路器为 `16:1`（满 4 层平衡二叉树，与原 `12:1` 相同树深）；
> - `prf_bank_arb.sv` 新增 `K == 4` 零 XOR/XNOR 单调温度计 Sklansky 前缀树（`p1/p2/p3/p4`）与直连 `req_ok`（`r < 4` 恒为 1，并利用 `p4` 单调性直接以 `bank_not_full[j]` 旁路重复领导者授权，免串联 `no_dup[j]`）；
> - 去重保持 0 跨 uop ALU/BRU CAM，改为 **17 个 8-bit 比较器**分区低深度去重（对齐 `Exu.cpp` `Rec-F`）：
>   - `r = 0..11`（6 组 ALU/BRU 双源口）：仅同 uop `src1 == src2`（6 比较器）；
>   - `r = 12..16`（5 个 AGU 读口）：AGU 组内去重（10 比较器，最大 4 路 OR，折叠 `sp`/基址突发性同 bank 冲突）；
>   - `r = 17..18`（2 个 STD 读口）：STD 组内去重（1 比较器）。

> **2026-12-20 `rtl/w4b-prf-dis-isu`（Wave 4 W4-3：`prf_bank_arb` 删跨 uop `19×18` 去重 CAM，仅保留同 uop `src1==src2` 去重）**：
> - `prf_bank_arb.sv` 删除 19×18 全局跨 uop `dup_cand` 比较矩阵、18 路 OR 与 `b_sel`/`req_ok` 18 路 AND-OR 归约，改为仅对前 `PAIR_N = 2 * ALU_NUM = 12` 个双源 ALU/BRU 读口（奇索引 `r = 1,3,5,7,9,11`）做同 uop 单路 `src1 == src2` 去重（`same_uop_dup[r] = req_valid[r-1] && (req_preg[r-1] == req_preg[r])`）；其余读口 `no_dup[r] = 1'b1`、`b_sel = grant_oh[k][r]`、`req_ok = !req_valid[r] || bank_not_full`；
> - `trace-model/back-end/Exu/Exu.cpp`（`Exu::ready`）同步对齐同 uop 去重语义，保证 `fm_gate 78/78` 0 周期偏差；大幅压缩 `iss_rr → prf_bank_arb → prf_regfile → exu`（W4-3）与 `prf2iss_rf_cancel` 组合深度。

> **2026-12-16 `rtl/w2-prf-isu`（P0-3 0-cycle `prf_bank_arb` 温度计前缀树 + 直连 `req_ok`）**：
> - `prf_bank_arb.sv` 在 `K == 3` 时用单调温度计编码（`p1/p2/p3`，全 AOI/OAI/AND/OR、**0 个 XOR/XNOR 门**）的 Sklansky 前缀树取代二进制饱和加法 `ttg_pick_k`，并直接由 `!p3_fin[b][r-1]` 与全局 `grant_any_glob` 去重旁路输出 `req_ok[r]`（`r < 3` 恒为 1），绕开原 `4×3` `b_sel` + 12 路 OR 链；0 周期变化，100% 组合等价（经 20 万组 `tests/prf_bank_arb` + 故障注入验证），同步压低 `prf2iss_rf_cancel` 与 `prf_regfile` 读口选择到达时间。

> **2026-12-11 `rtl/prf-p2b-opt`（0 IPC 损失时序收敛：纯 FF `wb_byp` + 全局去重 + 2D 行预译码）**：
> - 新增纯 FF 输入 `iss2prf_src{1,2}_wbbyp[ISSUE_WIDTH]`（来自 `isu` + `iss_rr_reg`），将 `rf_req_valid` 与 11 路 `int_wb_hits` 比较器彻底解耦（斩断 `0.24 ns` 首段瓶颈），并加 SVA 断言验证有效 RR 请求上 `int_rd_wbbyp == (|int_wb_hits)` 100% 恒等（0 周期变化）；
> - `prf_bank_arb` 将跨口行号去重由 4 份 bank 内重复改为 1 份全局 `req_preg[j] == req_preg[r]` 比较（去重面积与扇出降 4×），并在 `t=0` 并行将 6-bit 行号预译为 `{hi_oh[7:0], lo_oh[7:0]}`（16-bit 2D 独热字线）直接驱动 `prf_regfile` 的 `8:1 → 8:1` 两级平衡读多路器，消除二进制地址重编码与 6→64 译码链路。

> **2026-12-10 `rtl/prf-p2b`（RR 级 `4-Bank × 3R/bank` 整数寄存器堆、旁路跳过读口、并行去重仲裁与冲突取消重放）**：
> - 新增 `PRF_BANK_NUM = 4`、`PRF_BANK_RD_PORTS = 3`（由 `make cfg` 从 `trace-model/include/config.h` 同步）：`prf_regfile` 将 `256 × 64` 整数寄存器堆按 `preg[1:0]` 分为 4 个独立 64 项 bank，每个 bank 仅设 **3 个** `64:1` 读口（共 `4 × 3 = 12` 个 `64:1` 读口，取代原 `19 × 256:1` 全局读口）；
> - 新增纯组合仲裁器 `prf_bank_arb.sv`（配独立等价测试 `tests/prf_bank_arb/`）：以纯 FF 信号资格化 19 个整数读请求（`iss2prf_raw_valid && int_rd_en && preg != 0 && preg < PRF_NUM && !(|int_rd_byp) && !int_rd_lsubyp && !(|wb_hits)`，旁路命中的操作数跳过 RF 读口且不引入任何来自 LSU/EXU/ISU 的组合环）；按固定静态优先级（Port 4/5 优先，其次 Port 0..3、AGU 6..10、STD0 `src2`、STD1 `src2` / STD0 AMO `src1`）在 4 个 bank 内 100% 并行去重（6-bit 行号比较）并以 `ttg_pick_k #(.N(19), .K(3))` 选出前 3 个唯一行，同银行同行请求共享同一 bank 读口；
> - `prf` 复用每读口 11 路 `wb_hits` 比较结果送入 `prf_bypass`（避免重复比较器），并用 `rd_sel` 将 `4 × 3 = 12` 个 bank 读出值路由至 19 路 `prf_bypass`；任意读请求未获授读口时拉高所属发射口的 `prf2iss_rf_cancel[p]`（`!rob_bcast_flush` 门控）并在同拍屏蔽 `prf2exe_valid[p]`，由 ISU 1 拍停泊槽重放；`std0_borrow_s1` 改用纯 FF `iss2prf_raw_valid[STD0]`，新增 3 条 SVA 断言保护 `lsubyp`、`rd_sel` 独热与 `std0_borrow_s1` 互斥。

> **2026-12-10 `rtl/prf-p2a`（整数读口 `24R → 19R` + FTQ PC 口 `4 → 2`）**：
> - 随 `IQ_BR` 删除与 BRU 并入 Port 4/5，取消独立 2×2 BR 整数读口（`24R → 20R`），并将 `FTQ_PRF_PC_PORT_NUM` 从 4 减至 **2**（直连 Port 4/5，共享给 BRU 与 `src1_is_pc` ALU）；
> - `STD0` AMO RMW 的 `src1` 取消专用读口，复用 `STD1` 的单整数读口与 `prf_bypass`（`20R → 19R`；因 AMO 在 Dispatch 严格串行独占，发射时 `STD1` 必空闲，仿真态加 SVA 断言保护）。

> **2026-11-28 `rtl/iss-rr`**：`u_prf` 现接在 `iss_rr_reg`（`u_iss_rr`）输出端读取寄存器并在 RR 拍送入 `exu_ctrl` 槽：1 周期 ALU / 3 周期 MUL 保持 0 气泡旁路（`exe2prf[0..5]`）、L1 推测 load 经 `lsu_byp` 在 L3 写回同拍旁路（4 路常开），DIV 改走 `wb_result_q` 写回级旁路。

## 1. 职责

物理寄存器堆，是 ISU 和执行单元之间的一环。每拍做五件事：

1. 为 ISU 这拍发射的每条指令读出操作数：逻辑整数读口按发射口实际需要生成 **19 个**（经 `prf_bank_arb` 仲裁映射至 **4-Bank × 4R/bank = 16 个物理 `64:1` 读口**），浮点口和浮点 store-data 口另有 **10 个**逻辑浮点读口（口 15 裁去死口 `fsrc3`，经 `prf` 内 RR 级 `prf_fp_bank_arb` 仲裁映射至 **2-Bank × 4R/bank = 8 个物理 `80:1` 读口**）；读口带**旁路**：如果想读的寄存器正好被某个执行单元这拍出结果、或者被写回级这拍要写，就直接取那个值，不等写进寄存器堆；
2. 接收 `exu_ctrl` 的写回总线（`exe2prf`，`WB_LANES = 13` 条通道，EXP-046 之前按发射口编号是 21 条）：先在**写回级**（每条通道一组寄存器）停一拍，下一拍写进寄存器堆（仅整数相关通道 `INT_WL = 11` 路写回整数寄存器堆与整数旁路，FP0/FP1 只写浮点寄存器堆），同一拍被旁路给读口；
3. 为需要 pc 的指令（用 pc 做源的 ALU 指令、分支）向 FTQ 要 pc、预测方向、下一 pc，并把回答按口送回（`ftq_prf_pc_req / resp`）；
4. 把写回级里的 load 广播成唤醒（`prf_awake`，最多 `LSU_LOAD_WB_WIDTH = 4` 个），去 ISU 和分派；
5. 读口的旁路：EXU 级 6 路 ALU 通道按 ISU 送来的独热 `src*_byp` 直选，写回级（整数 11 路 `INT_WL = WB_FP_BASE + 1`）和 LSU 写回按编号比较。

模型里没有寄存器堆，所以没有"PRF 的周期行为"可对：写回晚一拍、读口旁路这些在 RTL 里是为了数据正确，模型靠 trace 事实绕过。模型里和 PRF 有关的时序只有 load 的晚唤醒（`Exu::load_wake`：load 写回时若 LSU 没有提前唤醒其消费者，写回寄存器之后一拍才唤醒）。术语：**写回级**是 `prf_wb_pipe` 里每口的那组寄存器；**旁路**是不经寄存器堆直接取值。

## 2. 配置（`ttg_cfg_pkg` / `fp_pkg`，现行默认）

| 项 | 值（常量） |
| --- | --- |
| 整数物理寄存器 | `PRF_NUM = 256` 位分段存储：`256 × 40b` Lo + `256 × 6b` Hi 元数据（`{hi_valid, hi_idx[4:0]}`）+ 混合 Hi 池 `4B × 20 Local + 12 Shared = 92 × 24b`（`PRF_LO_BITS=40`, `PRF_HI_LOCAL_NUM=20`, `PRF_HI_SHARED_NUM=12`, `PRF_HI_REACH_NUM=32`, `PRF_HI_POOL_NUM=92`, `PRF_HI_BWR_PORTS=2`, `PRF_HI_SWR_PORTS=2`, `PRF_HI_THRESH=8`） |
| 浮点物理寄存器 | `FPRF_NUM = 160`，每个 `FW = FLEN = 64` 位；浮点寄存器的编号从 `FP_TAG_BASE = 256` 起，和整数寄存器共用一个编号空间 `TAG_NUM = 416`，编号宽 `PRF_IDX_WIDTH = 9` |
| 写回通道数 | `WB_LANES = 13`（`ttg_cfg_pkg`，由模型 `config.h` 的 `WB_*` 生成）：通道 `WB_ALU_BASE = 0`..5 是 ALU 口 0..5，`WB_LD_BASE = 6`..9 是 4 路 load 写回（含 SC），`WB_FP_BASE = 10`..12 是浮点口 13..15。STA / STD / BR 口不写寄存器，没有通道。由于仅末浮点口 15 允许 FP→INT 写回（通道 `12 = WB_LANES - 1`），整数寄存器堆写口 `INT_WL = WB_FP_BASE + 1 = 11`（通道 0..9 + 通道 12）；浮点寄存器堆为 `4-Bank × 2W/bank` 共享写口（`FPRF_WR_BANK_NUM = 4`、`FPRF_WR_BANK_PORTS = 2`、`FPRF_FPU_WR_PORTS = 2`，由 4 路 FP load + 2 路压缩 FPU 写回按 `fp_idx[1:0]` 压缩，见 5.1） |
| 发射通道数（读侧） | `NIP = ISSUE_WIDTH = 16`：与 16 个物理发射口一一对应 |
| 整数读口（逻辑 → 物理） | 逻辑请求 **19 个**（ALU+BRU 6×2 + 物理 AGU 5×1 + STD0 `src2` 1 + STD1 `src2` 1，已删除 `STD0` AMO `src1` 借口；FP 口 13..15 不读整数），经 `prf_bank_arb` 映射到 **4-Bank × 4R/bank = 16 个**物理 `64:1` 读口（`PRF_BANK_NUM = 4`、`PRF_BANK_RD_PORTS = 4`、`BANK_TOT = 16`） |
| 浮点读口（逻辑 → 物理） | 逻辑请求 **10 个**（`NRD = 10`：`FP0` 口 13 3 源 + `FP1` 口 14 3 源 + `FP2` 口 15 2 源（裁去死口 `fsrc3`）+ `STD0/1` 口 11..12 各 1 个数据源），经 `prf` 内 RR 级 `prf_fp_bank_arb` 仲裁映射到 **2-Bank × 4R/bank = 8 个**物理 `80:1` 读口（`FPRF_RD_BANK_NUM = 2`、`FPRF_RD_BANK_PORTS = 4`） |
| 旁路源 | **唤醒驱动二维 Mask + 写回级混合架构**：整数 EXU 级直接复用 `exe2prf[WB_ALU_BASE + 0..5]`（6 条 ALU/MUL/CSR/BRU-JUMP 通道），由 ISU 随发射送来的 6 位独热码 `src{1,2}_byp`（经 `iss_rr_reg` 锁存一拍）直驱 6:1 MUX（**0 个 EXU 级 tag 比较器**）；浮点 EXU 级仅需 1 路迭代 FDIV（`exe2prf[WB_FP_BASE + 2]`，流水化 FMA/FMISC/I2F 唤醒时已完成、消费者发射时已在 `wb_fres_q`）；WB 级整数侧仅比 `INT_WL = 11` 路 `int_wb_*`（去掉 FP0/FP1）；`lsu_byp` 4 路常开并入 |
| FTQ pc 口 | `FTQ_PRF_PC_PORT_NUM = 2`：直连 Port 4、Port 5（`IQ_BR_PORT_BASE + 0..1`），由 BRU 与 `src1_is_pc` ALU 共用 |
| 唤醒槽 | `LSU_LOAD_WB_WIDTH = 4` |
| 物理 AGU 口 | `IQ_AGU_PORT_BASE = 6` 起共 `LSU_AGU_COUNT = 5` 个物理口（口 6..10）；无独立 load/STA 共享借用表 |
| 口号 | 与 isu.md 一致（0..5 整数/4..5 兼 BRU、6..10 AGU、11..12 STD、13..15 FP） |

`ttg_cfg_pkg.sv` 已由 `make cfg` 同步生成。

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `iss2prf_valid`、`iss2prf_uop`（`isu_uop_t`）、`iss2prf_src1_byp / src2_byp`（各 `ALU_NUM = 6` 位独热）`[ISSUE_WIDTH]`、`exu2prf_fdiv_byp_next_{v,preg}` | 经 `iss_rr_reg` 打一拍的发射结果与来自 `exu` 的纯 FF 下拍 FDIV 实时旁路标记，读口用其中的 `src*_preg`、`src*_en`、`src1_fp / src2_fp`、`src3_*`、`ftq_idx`、`ftq_offset` 等；`src*_byp` 选 EXU 级旁路的 ALU 口，`exu2prf_fdiv_byp_next_*` 与 9 路 `FP_WB_WL` 写回共同预译码锁存入 `fp_byp_mask_q[159:0]` 供 RR 级 `u_fp_bank_arb` 零 CAM 排除旁路 |
| 入 | `exe2prf [WB_LANES]`（`xc_prf_wb_t`：`valid`、`dest_preg`、`result`、`fresult`、`dest_en`、`rob_idx / rob_flag`、`op` 等） | 写回总线（按通道编号），进写回级；其中 ALU 通道 0..5 同拍也作 EXU 级旁路源（由 `src*_byp` 独热选），FDIV 通道作浮点 EXU 级旁路源 |
| 入 | `lsu_byp_valid / dest_preg / result / is_w / is_h [LSU_LOAD_WB_WIDTH]` | LSU 的 load 写回请求作旁路源（`back_top.sv` 里由 `lsu2exe_wb_uop_*` 生成），总是开（无开关）；`is_w` / `is_h` 供 `fp_load_data` 完成 `flw` / `flh` NaN-boxing |
| 入 | `ftq_prf_pc_resp_{pc, pred_taken, is_rvc, next_pc} [FTQ_PRF_PC_PORT_NUM]` | FTQ 的回答 |
| 入 | `dec_bcast_{mispred, redirect_rob_idx, redirect_rob_flag}`、`rob_bcast_flush`、`rob_flush_keep_head`、`rob_flush_head_{idx,flag}`、`rob_head_tag_{idx,flag}`、`ren2prf_reclaim_{valid,preg}` | 误预测、全局 flush（经 `FLUSH_REG` 晚一拍及 `keep_head`/头标签）、ROB 提交头标签（晋升非推测 Hi 槽）、`ren` 纯 FF 架构旧 `old_dest_preg` 回收（回收 Hi 槽） |
| 出 | `prf2ren_hi_low`、`prf2ren_hi_ge[DECODE_WIDTH:1]`、`prf2rob_hi_ovf_vio` | 纯 FF Hi 池可达空闲槽节流反馈至 `ren`，及 WB 级 Hi 池溢出最老指令 `flush_self` 违例请求至 `rob` |
| 出 | `prf2exe_valid`、`prf2exe_uop`（`xc_inst_t`）`[ISSUE_WIDTH]` | 发射结果透传，加上读出的 `src1_rdata`、`src2_rdata`、`fsrc1..3`，以及口 4、5 的 `pc`、`ftq_pred_taken`、`ftq_is_rvc`、`ftq_next_pc`（其他口为 0） |
| 出 | `prf2exe_csr_idx` | 口 0 的 `csr_idx` |
| 出 | `ftq_prf_pc_req_{ftq_idx, ftq_offset} [FTQ_PRF_PC_PORT_NUM]` | 向 FTQ 要 pc（没有 valid：FTQ 每拍都读，口只在需要 pc 时用回答） |
| 出 | `prf_awake_wake_valid / _preg [LSU_LOAD_WB_WIDTH]` | load 晚唤醒 |

## 4. 结构

```
 exe2prf ─► prf_wb_pipe（13 通道写回级）─► int_wb_*（INT_WL = 11 路窄口直连）─► prf_regfile（S6a 混合 256×40b Lo + 92×24b Hi，4B×4R）
 dec_bcast / flush ─┘                 ├─► prf_fp（浮点：160 × 64，2B×4R 读、4B×2W 写、10 个逻辑读口含同写 bank WB 旁路与 5 路实时旁路）
                                      ├─► 各整数读口的写回级旁路比较（11 路）
                                      └─► prf_awake ─► prf_awake_wake_*
 iss2prf 的 src_preg ─► prf_bank_arb（4B×4R）─► prf_regfile ─► prf_bypass × 19 ─► src1_rdata / src2_rdata
 iss2prf 纯 FF + fp_byp_mask_q[159:0] ─► prf_fp_bank_arb（RR 级 2B×4R）─► prf_fp（字线/选通）与 prf2iss_rf_cancel[15:11] ─► fsrc1..3 / STD fdata
 exe2prf ALU/FDIV 通道、lsu_byp ──────────────────────► （旁路源）
 iss2prf ─► ftq_prf_pc_req（ftq_idx / ftq_offset）；ftq_prf_pc_resp 按口直连回发射口
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `prf.sv` | 1059 | 顶层：端口适配、按口需求生成 19 路整数逻辑读请求与旁路实例、接入 `prf_bank_arb`（`4B×4R=16`，透传 `bank_rd_grant` 与 `req_preg` 至 `u_regfile` `PRE_HI_SEL=1`）、筛选 `INT_WL = 11` 路写回整数侧、160-bit 纯 FF 浮点旁路位图 `fp_byp_mask_q`（因子化 `16×10` 预译码 9 路 `FP_WB_WL` + `exu2prf_fdiv_byp_next`）、浮点 10 逻辑读口（裁去口 15 `fsrc3`）+ RR 级 `t=0` 纯 FF `prf_fp_bank_arb`（`10R→2B×4R`）与 `4B×2W` 写回压缩、合并 INT/FP `prf2iss_rf_cancel`、pc 口接线及独立 `function automatic` SVA 预言机 |
| `prf_wb_pipe.sv` | 108 | `WB_LANES = 13` 通道写回级寄存器（含 11-bit 预寄存宽值判别 `wb_is_wide_q` 与全 11 路整数 `wb_rob_idx_q/flag_q`） |
| `prf_regfile.sv` | 958 | S6a 位分段整数寄存器堆：`256×40b` Lo + `256×6b` Hi meta 4B×4R 主阵列 + `4B×20 Local + 12 Shared = 92×24b` 混合 Hi 池；`PRE_HI_SEL=1` 在 `t=0` 预读预译 13b Hi 选通经 4 块平衡 19:1 `bank_rd_grant` 多路器直驱单级 `4:1→8:1` Hi 读与末级 OR2 符号扩展（与 `Lo` 同深）、零 XOR 温度计 `pick2` + 并行 LSB/MSB `ttg_first_set`、提交晋升/误预测冲刷/`ren` 回收、纯 FF 解耦 `hi_low_q/hi_ge_q`、1 级并行两两年龄矩阵最老溢出选择及完整守恒/等价 SVA |
| `prf_bypass.sv` | 110 | 一个读口的旁路选择：EXU 级 6 路按独热直选（无比较），写回级 `INT_WL = 11` 路和 LSU 4 路按编号比较（`wb_data` 与 `rf_data` 隔离），物理 bank 读口 `RF_N = 16` 路独热选择 |
| `prf_fp.sv` | 182 | 浮点寄存器堆（`160 × 64` 平铺 `reg_file_q`）：`2B×4R` 分 bank 读（直收 `prf` 内 RR 级 `prf_fp_bank_arb` 输出的 `8×10` 2D 独热字线，末级单 2:1 `byp_hit ? byp_data : rf_data` 隔离晚到 `rf_data`）、`4B×2W` 分 bank 写（`8×5` 因子化译码、`2:1` 写 mux/FF）、同写 bank 2 路 WB 旁路 + 5 路实时旁路（`FDIV` + 4 `lsu_byp`） |
| `prf_fp_bank_arb.sv` | 320 | 浮点 `10R → 2B×4R` 仲裁器（例化于 `prf` RR 级，与整数 `prf_bank_arb` 对称）：显式 `dup_req_valid` 纯 FF `t=0` 7 比较器同 uop 去重 + 零 XOR/XNOR 单调温度计 Sklansky 前缀树（`K=4`，`FP0` 永不取消）+ 到达时间均衡 `g_addr10` + `8×10` 2D 行字线预译码 |
| `prf_awake.sv` | 31 | load 唤醒（直连 `WB_LD_BASE +: LSU_LOAD_WB_WIDTH`） |
| `prf_bank_arb.sv` | 582 | 4-Bank × 4R/bank 整数 PRF 仲裁器（`K==3/4` 零 XOR/XNOR 单调温度计 Sklansky 前缀树 + 17 比较器分区去重（6 ALU 同 uop + 10 AGU 组内 + 1 STD 组内）+ 直连 `req_ok` + 零门导出 `bank_rd_grant`） |

状态：整数寄存器堆 `reg_file_q[PRF_NUM]`（256 项，复位全 0）；浮点寄存器堆 `reg_file_q[FPRF_NUM]`（160 项）；浮点下拍旁路位图 `fp_byp_mask_q[FPRF_NUM]`（160 位，复位全 0）；写回级每通道 `wb_wen_q`、`wb_is_load_q`、`wb_dest_preg_q`（`PRF_IDX_WIDTH = 9` 位）、`wb_result_q`（64 位）、`wb_rob_idx_q / wb_rob_flag_q` 和浮点的 `wb_fres_q`（64 位）。

## 5. 一拍内的数据流

### 5.1 写回级和寄存器堆

`prf_wb_pipe`：`wb_wen_d = !flush && 写回有效 && 有目的寄存器 && !被本拍误预测杀（dec_bcast_mispred 且本条比 redirect_rob_idx/flag 更年轻）`；载荷（`dest_preg`、`result`、`is_load`、`rob_idx/flag`）每拍无条件采样 `exe2prf`。`prf_regfile` 直接接收 `INT_WL = 11` 路窄写口（不再跨模块展开 256×64b 总线），在内部经 `2×(4→16)` 分解预译码命中各整数寄存器并做 AND-OR，`写使能 = |命中`，不排优先级，因为一个物理寄存器同时只有一个生产者在飞；浮点编号（≥ `FP_TAG_BASE = 256`）不命中任何整数寄存器，写 `p0` 无害（读 `p0` 恒为 0）。`prf_fp` 对浮点寄存器做同样的事，但只有 `FPL = LSU_LOAD_WB_WIDTH + FP_WB_PORTS = 6` 条写通道（EXP-046）：4 条 load 写回通道，加上把浮点单元 / I2F 的写回（`isu_pkg::MASK_FPD` 的 5 个口：2、3、15、16、17）压缩成的 `FP_WB_PORTS = 2` 条。发射级的 `isu_fp_gate` 保证这 5 个口每拍最多 2 个写浮点寄存器，所以写回级按口序取前两个（`ttg_first_set` 两级）就是全部；仿真里有检查（`[FPWB]`，超过就打印）。浮点结果只为这 9 条通道（load 4 条、ALU 通道 2、3、浮点通道 10..12）在 `prf.sv` 里暂存一拍（EXP-046 前所有口都暂存在 `prf_fp` 里）。写回级的 load 唤醒（`prf_awake`）按通道序取 load，与原来按口序同序。

### 5.2 读操作数

1. 读口的寄存器号取自 `iss_rr_reg` 寄存后的发射结果（ISS→RR 一拍）：`iss2prf_uop.src*_preg → prf_regfile 异步读 → prf_bypass`。
2. `prf_bypass`：`!src_en` 或 `src_preg == 0` 读 0；否则如果写回级某条通道（`wb_wen_q && wb_dest_preg_q == src_preg`）或 LSU 写回请求的目的寄存器等于 `src_preg`，取它的值；`src*_byp` 独热位为 1 时直接取对应 ALU 通道（`exe2prf[WB_ALU_BASE + k]`）的结果，不做编号比较。优先顺序：EXU 独热 > LSU > 写回级 > 寄存器堆（`prf_bypass.sv` 末段）。一个寄存器只有一个生产者在飞，所以最多一个命中，不排优先级。
3. 5 个物理 AGU 口（6..10）各有自己的 `src1` 读口，没有借用（EXP-072 删除了原来共用口的读口借用）。
4. 浮点：浮点口的三个源和 store-data 口的数据源读 `prf_fp`（旁路规则同上，旁路源多了 `lsu_byp` 的 `fp_load_data`，即 `flw` 的 NaN-boxing）；store-data 口的 `src2_rdata` 在 `src2_fp` 为 1 时换成浮点读出值的低 `XLEN` 位。
5. FTQ pc：口 4、5 每拍把自己的 `ftq_idx / ftq_offset` 送 FTQ（不带 valid）；FTQ 的回答按口号直连回对应发射口，其他口的 pc 字段接 0。

### 5.3 唤醒

`prf_awake`：写回级里 `wb_wen_q && wb_is_load_q` 且不被本拍误预测杀的 lane 按口序压缩进 4 个槽（每槽数自己前面有几个唤醒的 lane，选第 k 个）。写回级里的 load 来自口 6..9 的 LSU 写回，最多 4 个，所以不会丢。

## 6. 关键路径与深度

2026-11-21（`rtl/be-wake-byp-opt`，`compute-node`，`SYNTH_ABC="strash;balance;map"`，无工艺库）：阶段 1A（读口 42→27 + 旁路按域裁剪）后 `679,466 → 447,058` 单元（−34.2%）；阶段 1B（整数 EXU 级改为 ISU 6 位二维独热 Mask 直驱、0 比较器，浮点 EXU 级压至 1 路 FDIV）后进一步降至 **395,785 单元（−41.8%）**，深度保持 **27 层**。EXP-046（2026-11-19，同一口径）：main 1,077,848 单元、36 层 → 浮点写通道压缩 867,357、36 层 → 写回总线按通道（整数写口 21 → 13）**679,466 单元（−37%）、27 层**，触发器 3570 → 1698。这是单模块口径：恒为 0 的通道在整芯片展平时本来也会被常量传播去掉，那部分不是真节省；真节省是浮点单元 5 条写通道压成 2 条。main 时的记录：单模块综合深度 **36 层**（prf；2026-11-18；`scripts/synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`，生成门代理，不是时序）。综合报告给出的最长路径：从 `\u_wb_pipe.wb_br_mask_q [671]` 到 `\prf_awake_wake_preg [7]`。，本模块没有单独综合过。以下是从代码读出的，未综合验证：

| 路径 | 内容 |
| --- | --- |
| ISU 发射 → 读 → 槽 | ISU 授予 → 被选中 uop 的 `src_preg`（`iss2prf`）→ 整数寄存器堆按编号读（256 选 1）并行 `prf_bypass` 里的 15 个编号比较（写回级 `INT_WL = 11` 路 + LSU 4 路）和 6 路 EXU 级独热直选 → 独热选择 → `prf2exe_*_rdata` → `exu_ctrl` 槽的寄存器 |
| 写回级 → 写回 / 唤醒 | 每个整数寄存器（`256×40b Lo` + `92×24b Hi` 混合池）对 `INT_WL = 11` 个写口、每个浮点寄存器（`FPRF=160`，`4B×2W` 分 bank 写）对对应写 bank 的 2 个写口比较 `wb_dest_preg_q` 生成写使能；唤醒槽的前缀计数 |
| FTQ pc | `iss2prf` 的 `ftq_idx / ftq_offset` → FTQ（模块外）→ 回答 → 发射口 pc；FTQ 的回答直接穿过 PRF |

本分支和深度有关的改动：`41e5893` 让共用 AGU 的 STA 口借用 load 口的 `src1` 读口（读口个数减少，读口输入多一个二选一）；全局 flush 晚一拍（`803692f`）使 `rob_bcast_flush` 来自寄存器。

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的、或两边不同的：

- **没有寄存器堆**：模型里 `ISSUE → PRF 读 → 槽` 的数据通路、旁路、写回级都不存在，PRF 的正确性只能靠整核逐条提交的函数模型检查（fm_gate）；
- **晚唤醒的条件**：模型 `Exu::seq` 只对"没被 LSU 提前唤醒"的 load（`!early_woken`，LSU 在 L3 寄存器处已唤醒的不算）在写回寄存器一拍后唤醒；RTL 的 `prf_awake` 对写回级里每个有目的寄存器、没被杀的 load 都广播，RTL 没有 `early_woken` 这根线。RTL 里 LSU 的提前唤醒（`lsu2iss_wake_*`）和这里的晚唤醒会对同一个寄存器各唤醒一次，周期仍与模型逐个相等（fm_gate），重复唤醒为何无害本文没有逐点核对；
- **浮点写通道压缩（EXP-046）**：模型没有数据通路，没有对应结构；它成立的前提是模型的 FP 写口预约（`FpWbBusy`，`isu_fp_gate`），RTL 用仿真检查 `[FPWB]` 确认；
- **写回总线**：模型的 `exe2prf.entry` 同样按通道编号（`WB_LANES`），但只填 ALU 和 load 通道（模型没有数据通路，只用它产生 load 的晚唤醒）；RTL 的浮点通道 10..12 写浮点寄存器堆（以及 `fmv.x` / `fcvt.w` / `fcmp` / `fclass` 的整数结果）；
- **EXU 级与 LSU 写回旁路**：模型没有数据通路，没有对应结构；RTL 的读口旁路源包含 6 路 ALU 通道（独热直选）和 4 路 `lsu_byp`（总是开）。

RTL 与模型保持一致的细节：

- 晚唤醒按口序取前 `LSU_LOAD_WB_WIDTH` 个、跳过被本拍误预测杀的（模型 `load_wake`）；
- 写回级 `wb_wen` 用 flush 之外还看误预测，但寄存堆的写入本身不被下一拍的误预测撤销（写一个已经死掉的物理寄存器无害）。

未核对（继承自旧文档）：

- 旧文档的"放宽（`when valid`）与消费者核对"清单、变异检查（10/10）和 trace 回放结果：随 `spec/` 退役；旧文档提到的"rv64 的 PRF 位数翻倍，面积 / 综合数字是 rv32 的"：本文没有综合，不重复。

代码里的小问题（没有改）：`prf.sv` 顶部注释"commit 2f31e8d"指一个已不存在的模型文件。

## 8. 验证

- **EXP-121 旗舰 FP PRF 整核门禁与单元验证（2026-12-26，`rtl/fp160-banked`，对齐 `trace-model a0c8da6`）**：
  - 全仓 `doc_lint` 0 错误、`lint.sh`（42 目录 + `lint_chip` + `lint_soc` 普通/`-DSYNTHESIS`）0 告警/错误；
  - `tests/fp160_banked_eq/run.sh --fault-inject`：对平铺 `160×10R×6W` 黄金参考模型跑 200,000 拍 `sim+--assert` 与 200,000 拍 `-DSYNTHESIS` 均为 0 错误（覆盖 bank cancel / 同 uop 去重 / 跨 uop 不去重 / WB+实时旁路冲突 / 同 bank 双写 / FP0 三源），4/4 故障注入全部捕获；
  - 形式验证：`scripts/cec_check.sh --all` **33/33 PROVED_UNSAT + 10/10 FI CAUGHT**；`tests/formal_pilot/sby/run_sby_suite.sh` **12/12 PASS**（含新增 `ren_free_list_fp_wrap_pow2` 无界证明）；
  - 整核门禁：`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `fm_gate` **85/85 PASS、0 失败、0 周期偏差**（`fd-matmul 34476 → 29199`、全部 81 个非受影响/整数程序严格 0 拍变化，全套 EXP-121 SVA 0 触发）；严格模式 `SOC_TB_FM=1 SOC_TB_FM_STRICT=1` 专项压力测试 5/5 逐拍对齐（含 `fd-rvc-mem` `1,488,927` 拍 / `3,079,483` 条指令、0 FM 不一致、0 SVA 错误）；
  - 12nm 商用工艺 Tier 1（Yosys + PrimeTime CCS STA，`0.50 ns / unc 0.03 / io 0.05`，`PT_LINK_STATUS=1`）：`prf_fp`（`160 × 64`，`2B×4R + 4B×2W`）总面积 **`30,828.2 µm²`**（Comb `21,803.9`、Seq `9,024.3`、`10,240` FF），较 EXP-121 归档的 `FPRF=96` 平铺 `u_fp` 基线（`41,409 µm²`）在容量扩增 **+67%** 下反而节省 **−25.6%**（`−10,581 µm²`）；时序 `reg→out = 0.00 ns`、`in→reg = −0.03 ns`（`0.50 ns` 激进约束下；1.5 GHz 目标 `0.667 ns` 下裕量 > +130 ps）。
- **最新整核门禁（2026-12-02，`EXP-079 main`，`3b54312`+`c5f9d48` 底座）**：全仓 `lint`（41 目录）+ `lint_chip` + `lint_soc` 0 告警/错误；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `fm_gate` **78/78 PASS**（相对 `trace-model 2197f4f` 0 周期偏差）；`soc_gate`（w64+w128）**11/11 PASS**；`eda` Linux 26 窗对齐 **26/26 PASS**（共 `132,600,077` 条指令，0 FM 不一致，PT/UP 指纹全等）；12nm 商用工艺 Tier 1（`compute-node`，`0.50ns`，`PT_LINK_STATUS=1`）：`prf` 面积 `291,646.71 → 261,266.55`（**−10.42%**）、`Leaf 1,227,216 → 1,095,310`、`Seq 24,196 → 24,068`、20 层、WNS `−0.25 → −0.24 ns`、TNS `−4,776.04 → −4,310.91`；`back_top (bb)` 总面积 `1,170,077.84 → 1,138,019.41`（**−2.74%**）。
- **EXP-072 整核门禁（2026-11-28，`rtl/exu-clean`）**：`lint_chip` & `lint_soc` 0 告警；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1` `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 全通；Linux 26/26 窗对齐。
- **EXP-046（`exp/wb-presel`，浮点写通道压缩）**：`fm_gate` 67/67 逐条对函数模型无不一致，周期对模型 `CFG_WB_PRESEL=1` 67/67 相等（参考周期要用 `LSU_PIPE_NOWD=1` 生成：模型的 LDQ / STQ 看门狗 RTL 没有，不关它 crc32、memory-stress-small 会差几十拍；早先记录的"crc32 是 main 原有的差异"就是没关看门狗造成的误判）；`prf.sv` 里的仿真检查 `[FPWB]`（写回级浮点单元 / I2F 写浮点寄存器超过 `FP_WB_PORTS`）在 67 个程序里一次都没出现。综合（单模块，`synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`）：main 1,077,848 单元、36 层 → 867,357 单元、36 层（触发器 3570 → 2546）；其中暂存只留 9 个口的部分在整芯片展平时本来也会被常量传播去掉，真正的节省是浮点单元 5 条写通道压成 2 条（96 个浮点寄存器各少 3 个写口比较和数据选择，12 个浮点读口的写回级旁路各少 3 路）。

- **门禁**：`scripts/fm_gate.sh` 77 个程序，每条提交对比函数模型，周期对 `scripts/ref_cycles.txt`。寄存器值（含旁路和写回级）靠这个逐条提交检查：错值会在下一个提交里被发现。浮点寄存器堆由 `fd-*` 程序和 `tests/fp_chain` 覆盖。
- **Lint**：`scripts/lint_chip.sh` 0 告警。
- **没有模块级的独立测试**：旧的 trace 回放和变异检查随 `spec/` 退役。**待补**：写一个"读口 + 旁路 + 写回级"对一个简单的软件寄存器堆参考模型的随机测试（随机写回、随机旁路源、随机读），重点测同拍被写和被旁路、共用 AGU 的 `src1` 借用、`p0`。

## 9. 参数与开关速查

`PRF_NUM`、`PRF_LO_BITS`、`PRF_HI_LOCAL_NUM`、`PRF_HI_SHARED_NUM`、`PRF_HI_REACH_NUM`、`PRF_HI_POOL_NUM`、`PRF_HI_BWR_PORTS`、`PRF_HI_SWR_PORTS`、`PRF_HI_THRESH`、`FPRF_NUM`、`FPRF_RD_BANK_NUM`、`FPRF_RD_BANK_PORTS`、`FPRF_WR_BANK_NUM`、`FPRF_WR_BANK_PORTS`、`FPRF_FPU_WR_PORTS`、`FP_TAG_BASE`、`TAG_NUM`、`PRF_IDX_WIDTH`、`ISSUE_WIDTH`、`TOTAL_FU_COUNT`、`LSU_LOAD_WB_WIDTH`、`LSU_SDU_COUNT`、`FTQ_PRF_PC_PORT_NUM`、`LSU_AGU_SHARED`、`IQ_*_PORT_BASE`、`ALU_NUM`、`BRU_NUM`（`ttg_cfg_pkg`）；`FW`、`FLEN`（`fp_pkg`）。没有开关（F/D 与 LSU 旁路总是开）。

## 10. 变更记录

- 2026-12-27（`rtl/fix-fp-bank-arb-rr`，严格 0-cycle 跨接缝时序修复）：将 `prf_fp_bank_arb` 与 FP WB/FDIV 旁路免读判定由 ISS 末级（`iss_rr_reg`）迁入 RR 级 `prf.sv`（`iss_rr_reg` 彻底删除 239 个 FP FF，`prf.sv` 经 `16×10` 因子化译码预寄存 160-bit 纯 FF `fp_byp_mask_q` 供 RR 级 `t=0` 零 CAM 查表，净省 `−79` 架构 FF；`prf_fp_bank_arb` 增显式 `dup_req_valid` 与均衡 `g_addr10`；`prf_fp` 末级单 2:1 mux 隔离 `rf_data`）；12nm 商用工艺 4C DC 联合接缝 `isu+iss_rr+prf` WNS **`−0.2940 → −0.2316 ns`（`+62.4 ps`）**、TNS **`−9,880.5 → −6,916.3 ns`（`−30.0%`）**、DRC **`3/0 → 0/0`**、`u_iss_rr/fp_*` / `prf2iss_rf_cancel→isu` / `fp_byp_mask_q` 均为 **`0/100`**、`RR→EX FP −0.2313 ns` 快于未改动 INT RR `−0.2315 ns`；洁净同约束单模块 `prf` DC WNS `−0.24 → −0.25 ns`（`#1..#6` 全为未改动 INT RR、`u_fp/reg_file_q→exe +300 ps`、`DRC 0/0`）；全量 `lint`/`fp_arb_rr_eq`（200k×2 + 4/4 FI）/`fp160_banked_eq`/`s6a_prf_eq`/`w5b_prf_eq`/`prf_bank_arb`/`w2_prf_isu_eq`/`cec_check 36+13`/`SBY 12/12`/`fm_gate 92/92 (0 diff)`/`linux26 26/26` 全绿。
- 2026-12-26（`rtl/s6a-prf96-rtl`，S6a 位分段窄值 INT PRF `256×40b Lo + 4B×20 Local + 12 Shared = 92×24b Hi`）：`prf_wb_pipe.sv` 预寄存 11-bit `wb_is_wide_q` 并为全 11 路整数通道保留 `wb_rob_idx/flag_q`；`prf_regfile.sv` 正式落地混合 `4B×20+12=92×24b` Hi 池（每 bank 可达 `32 > 31` 零死锁、`5b hi_idx`、零 XOR 温度计 `pick2` + 并行 LSB/MSB `ttg_first_set`、`2×(4:1→4:1)→3:1` 读多路器、提交晋升/误预测/冲刷/`ren` 回收、1 级并行两两年龄矩阵最老溢出 `flush_self`、基于纯 FF `loc_free_q/sh_free_q` 的解耦 `hi_low_q/hi_ge_q` 节流与 `popcount(free)+live==92` 守恒 SVA）；`prf.sv` 接入 `ren`/`rob`/`back_top` 闭环信号，与 `trace-model` `exp/s6a-prf96-rtl` 逐拍对齐（`lint` 42 目录 0、`s6a_prf_eq` 100k+4FI、`fm_gate` 92/92 0 周期差；12nm 4C Tier 2c DC `CHAR_TCL_MISSES=0`：`107,464.63 → 101,268.82 µm²` `-5.77%`、`-1,347` FF、`-7.81 mW`、`RR -0.46→-0.46 ns` `0 ps`、WNS `-0.65→-0.62 ns`、DRC `0/0`）。
- 2026-12-26（`rtl/lp-amo`，Candidate 2）：删除 `iss_rr_reg`/`back_top`/`prf` 中的 `std0_borrow`（`STD0` AMO `src1` 借用 `STD1` 读口多路器、取消条件与断言），`R_STD1` 纯直连口 12 `src2`。
- 2026-12-26（`rtl/zfa-zihpm`，RVA23 `Zfa` + `Zfhmin` 标量浮点扩展）：`prf.sv` 新增 `lsu_byp_is_h[LSU_LOAD_WB_WIDTH]` 接入 `fp_load_data` 支持 `flh` 旁路 16-bit NaN-boxing，并将 F14a `ld_box_q[4]` 扩展为 `ld_box_w_q[4]` + `ld_box_h_q[4]`（+4 FF）以无损还原 `flh`（高 48 位全 1）与 `flw`（高 32 位全 1）经 `EXP-121` 4B×2W 写回至 `prf_fp`。
- 2026-12-26（`rtl/fp160-banked`，EXP-121 旗舰 `FPRF=160 + 11R→10R + ISS 预仲裁 2B×4R + 4B×2W_sh_2fpu`）：① 随 `make cfg` 将 `FPRF_NUM` 扩至 160、`TAG_NUM = 416`（`PRF_IDX_WIDTH = 9` 不变），裁去口 15 死口 `fsrc3`（`NRD: 11 → 10`，增 `!uop[15].src3_en` SVA）；② 新增 `prf_fp_bank_arb.sv`（`10R → 2B×4R`，7 比较器同 uop 去重 + 零 XOR 温度计 Sklansky 前缀树 `K=4` + `8×10` 2D 独热字线）并于 `iss_rr_reg` 内在 ISS 末级预仲裁寄存，使 RR 级从纯 FF 字线与纯 FF `prf2iss_rf_cancel[15:11]` 启动（`FP0` 恒不取消，`STD0/1` 干净相或 INT/FP cancel）；③ `prf.sv` 按写 bank `fp_idx[1:0]` 过滤 FP load（`>= FP_TAG_BASE`）与 2 路压缩 FPU 写回并经 `ttg_pick_k(6,2)` 压为 `4B×2W`；`prf_fp.sv` 保留平铺 `reg_file_q[160]`，改为 `2B×4R` 分 bank 读 + `4B×2W` 分 bank 写（`8×5` 译码、`2:1` 写 mux/FF）+ 同写 bank 2 路 WB 旁路（`60 → 20` 比较器）与 `fu_hits > wb_hits > rf_data` 优先级；新增 `tests/fp160_banked_eq/` 随机等价与故障注入测试及全套 SVA 断言。
- 2026-12-25（`rtl/w8d-dis-isu-prf-ftq`，Wave 8 `W8-D`：`EXP-121` `11R→10R` + `C4` `prf_bank_arb`/`prf_bypass` 0-cycle 优化）：`prf.sv` 裁剪 Port 15 死口 `fsrc3`（`NRD: 11→10`，`prf_fp` 12nm DC `-1,010.78 µm² / -3.62%`，`-4,283` cells，`0/0` DRC）；`prf_bank_arb.sv` 实施 3 路 `c03 ⊕ m_alu ⊕ m_tail` 前缀、6-bit 行号 AGU 去重与 4 块 `dont_touch` `g_addr19` 平衡多路器，`prf_bypass.sv` 隔离 `wb_data` 与 `rf_data`；整块 `prf` 12nm DC `bank_rd_lo` `0.57→0.42 ns`（`-150 ps`）、`bank_rd_data` `0.85→0.70 ns`（`-150 ps`）、TNS `-2,130.16→-1,794.15 ns`（`+336.01 ns`）、`0/0` DRC；全套 CEC + 单测 + `fm_gate 85/85`（`cycle_diffs=0`）通过。
- 2026-12-25（`rtl/rvfi-act-fuzz`）：在 `` `ifdef RVFI `` 下于 `prf_regfile.sv` 与 `prf.sv` 暴露 8 路只读观测口 `rvfi_rd_preg/rdata[COMMIT_WIDTH]` 供 `back_rvfi` 读取提交后物理寄存器值（默认与 `-DSYNTHESIS` 构建零改动）。
- 2026-12-20（`rtl/w5b-be-prf-dis-isu-ren`，Wave 5 `W5-B`：`W5-2` PRF 半边 + `W5-4` + `F14a/b/c`，纯 0-cycle）：① `prf.sv` + `prf_bypass.sv` 将 `lsu_byp_valid` 拆分为 `lsu_byp_int_v`/`lsu_byp_fp_v` 域内使能消除跨域比较，并将 `u_rf_data` 16:1 mux 拆为 t=0 选 bank 的 `4×(4:1)`（驱动 `src_preg[1:0]`）接末级 `4:1` `rf_k_sel`；初版 `v1` 将 `lsu_data` 下推至末级 2:1 mux 使 `lsu_byp_result` 从 `−0.76 → −0.54 ns`，但导致晚到 `exe2prf[1]`（`0.91 ns`）被折叠进 17 级链（`−0.84 ns`）；`v2` 改为平面独立平衡 OR 树 `fu_data | (lsu_data | (early_en ? early_data : '0))`（`fu_data` 直入末级 `OR2`）；② `prf_bank_arb.sv`（`K==4`）将 `r=0..11` ALU 12 口 4 级 Sklansky 前缀与 AGU5 4 路去重 OR 并行化，仅在 `r>=12` 用结合律合并；③ `prf_wb_pipe.sv` + `prf.sv` 实施 `F14a/b/c`：以 4-FF `ld_box_q[4]` 取代 256-FF `ld_fres_q[4]`（省 252 FF），在通道 `10,11` 裁掉死 `wb_result_q`、在通道 `2,3,12` 复用 `wb_result_q` 与 `u_fres_q`（省 320 FF），裁掉非 load 通道 `wb_rob_idx_q`/`wb_rob_flag_q`（省 81 FF），并预寄存 `wb_int_wen_q` 配合 `PRE_IN_RANGE=1` 移走 `prf_regfile` 写译码的 `wb_dest_preg[l][8]` 扇出；所有外部端口不变，0 周期变化。12nm 商用工艺 Tier 2c DC（`ULVT=0`，`prf_char_w5b.tcl` 移除 1,252 条已删 FF 的过期 `set_register_merging`，`CHAR_TCL_MISSES=0`，对比 `w4e_rec_f_dc/prf_recf`）：CPL `0.51 → 0.35 ns`（`−160 ps`）、WNS `−0.76 → −0.70 ns`（`+60 ps`，新关键路径 `exe2prf[2][result][5] → prf2exe_uop[11][src2_rdata][5]`；`lsu_byp_result` 最差 `−0.76 → −0.67 ns`，`+90 ps`）、r2r `−0.13 → −0.09 ns`（`+40 ps`）、TNS `−1,548.76 → −1,564.66 ns`、面积 `88,619.91 → 88,915.81 µm²`（`+0.33%`；`Noncomb 20,734.39 → 20,463.48 µm²`，`Seq 23,518 → 23,205` `−313` FF）、DRC `0/0`；`w5b_prf_eq` 200k + 5/5 注入、`prf_bank_arb`、`w2_prf_isu_eq`、`lint` 0、`fm_gate` 78/78（0 周期差）。
- 2026-12-20（`rtl/w4e-ipc-recovery`，Wave 4E `Rec-F`）：`PRF_BANK_RD_PORTS` `3→4`（`4B×4R`，16 个 `64:1` 读口，`prf_bypass` `16:1` 平衡树与原 `12:1` 同深度）；`prf_bank_arb.sv` 支持 `K==4` 零 XOR/XNOR 单调温度计 Sklansky 前缀树（`p1..p4`），并采用 17 比较器低深度分区去重（`r=0..11` 同 uop 6 比较器 + `r=12..16` AGU 组内 10 比较器/最大 4 路 OR + `r=17..18` STD 组内 1 比较器，0 跨 uop ALU CAM），与 `trace-model` `exp/w4e-ipc-recovery`（`a135ed8`）`fm_gate` **78/78 逐拍对齐**（0 周期差）；12nm 商用工艺 Tier 2c DC（`ULVT=0`，`prf_char_clean.tcl`，`CHAR_TCL_MISSES=0`）+ `core_tile` `--pt-only` 对比 W4-B（`3f569b2`/`a452365`）：`iss_rr→rf_cancel→isu` `+13 ps`、`iss_rr→prf→exu` `+2 ps`、`iss_rr→prf2exe_valid→exu` `+11 ps`、`reg→exu` `+33 ps`，0 DRC，面积 `88,619.91 µm²`（`u_regfile` 保留层级，对比基线 `108,574.16 µm²`）。
- 2026-12-16（`rtl/w2-prf-isu`，P0-3 0-cycle `prf_bank_arb` 时序优化）：`prf_bank_arb.sv` 在 `K == 3` 路径改用零 XOR/XNOR 单调温度计 Sklansky 前缀树（`p1/p2/p3`）与直连 `req_ok`（绕开 `b_sel` + 12 路 OR 链），0 周期变化、100% 组合等价，降低 `prf2iss_rf_cancel` 出口延迟。
- 2026-12-02（`rtl/be-timing-w1`，后端时序 Wave 1a）：`prf_awake` 删除 `WB_LANES = 13` 路 `ttg_popcount` + `ttg_onehot_mux` 压缩网络，直接按 `WB_LD_BASE +: LSU_LOAD_WB_WIDTH`（仅通道 6..9 可为 load）直连输出 4 路唤醒信号，并在 `prf.sv` 加非 LOAD 通道永不为 `wb_wen_q && wb_is_load_q` 的仿真断言（0 周期变化）。
- 2026-12-02（`rtl/prf-p1`，Option A 读写口收敛）：`STD` 端口 `3→2`（`ISSUE_WIDTH 19→18`、`WB_LANES 14→13`），`AMO` 绑至 `STD0` 使 `STD1` 取消整数 `src1` 读口，FP→INT 仅限末口 17 使整数寄存器堆写口及 WB 级整数旁路裁至 `INT_WL = WB_FP_BASE + 1 = 11`（`13W→11W`）；整数读口 `27R→24R`、浮点读口 `12R→11R`。12nm 商用工艺 Tier 1（`0.50ns`，`PT_LINK_STATUS=1`）：`prf` 总面积 `291,646.71 → 261,266.55`（**−10.42%**），WNS `−0.25 → −0.24 ns`，TNS `−4,776.04 → −4,310.91`，`20` 层；`back_top (bb)` 总面积 **−2.74%**。
- 2026-11-29 清理 E：改名 `ftq_prf_pc_req_req_*` / `_resp_resp_*` → `ftq_prf_pc_req_*` / `_resp_*`（只改名字，周期不变）。
- 2026-11-29 清理 D：去重——`prf.sv` 删参数 `UOP_TYPE_WIDTH` 与本地 `UOP_LOAD`，改用 `dis_pkg::UOP_LOAD`（数值 3 不变；`back_top` 从未覆盖该参数）；`prf_awake` / `prf_wb_pipe` 删本地 `rob_younger`，改用同体的 `ttg_util_pkg::ttg_rob_younger`（周期不变）。
- 2026-11-28 清理：删 `FP_EN`（`prf.sv` 的 `g_fp` 生成块展开、`g_no_fp` 删除；`FW = FLEN`）、`HAS_LSU_BYP`（`prf_bypass` 参数及 `g_no_lsu_byp`，旁路写死开）、`FP_WB_PORTS == 0` 分支；删输出 `ftq_prf_pc_req_req_valid`（FTQ 不读，其响应 valid 也已删）及 `prf_pc_port` 实例，`prf_pc_port.sv` 成死文件；删不抑制任何告警的 lint 豁免（`prf.sv` 3 处，以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：`FTQ_PRF_PC_PORT_NUM = 4`（口 0、2、14、15）；`PRF_NUM = 256` 下的寄存器堆与位宽；接口改为 `iss2prf_* / exe2prf / prf2exe_*` 结构体端口，误预测按 ROB 号；旁路改为 EXU 独热 + 写回级 / LSU 编号比较，`lsu_byp` 总是开；删掉已不存在的 AGU 读口借用；文件表行数；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
- 2026-11-28（`rtl/exu-clean`，EXP-072）：随真 5 物理 AGU 与 `ISSUE_WIDTH = 21 → 19` 收敛，`prf` 删除原逻辑 AGU 共用口读借用分支，口数与旁路按 `ISSUE_WIDTH = 19` 直接映射；28nm 历史工艺 DC（`0.50 ns`）新旧同条件对比：基线 vs 新版 **`WNS` 均 `0.00 ns`（MET ≥2.00 GHz）**、`CPL 0.45 ns`、`TNS −0.00`、`Seq 24,196` 持平、面积 `580,853.60 → 587,386.28 µm²`（`+1.12%`）。

- 2026-11-23（`rtl/ld-wake`，EXP-060）：`prf_bypass.sv` 新增 `HAS_LSU_BYP` 参数与 4 路 `lsu_byp` 旁路（`ttg_onehot_mux`），`prf.sv` 将 `lsu_byp_{valid,dest_preg,result}` 接入整数读口旁路（FP 侧此前已接通），支持 L2 推测唤醒消费者在 L3 写回同拍直接旁路取值；`compute-node` Yosys：`prf` **25 层**（0 增长）/ 639,644 单元（+4.1%）；`fm_gate` 69/69 PASS 0 周期差，Linux 26 窗 100% 全等。
- 2026-11-21（`rtl/be-wake-byp-opt`，后端阶段一瘦身）：整数读口按发射口需求由 42 减至 27 个（`prf_regfile` 改为平铺 `NRD` 口，裁掉 LD/STA `src2`、共用 STA `src1` 及 FP 口整数读口）；FU 旁路源按数据域裁剪（整数 35→14 路，浮点 35→8 路，`lsu_byp` 随 `LP_L2[3]` 编译期门控）；零周期变化。
- 2026-11-21（`rtl/fe-2fetch-2taken`，EXP-051 里程碑 B）：`prf.sv` 透传 4 位 `iss2prf_iss_entry_uop_ftq_offset` → `prf2exe_iss_entry_uop_ftq_offset` 至 EXU；通过 `lint_chip` 0、`fm_gate` 68/68（0 周期偏差）与 Linux 27 窗对齐。
- 2026-11-19（`exp/wb-presel`，EXP-046）：写回总线按通道编号（`WB_LANES = 13`），不再按发射口（21）：STA / STD / BR 口的空通道去掉，整数寄存器堆 21 → 13 个写口，写回级、写回旁路、load 唤醒同步；`prf_bypass` 的参数改名 `WBL`（避开包里的 `WB_LANES`）。周期不变。
- 2026-11-19（`exp/wb-presel`，EXP-046）：浮点寄存器堆的写通道 21 → 6（4 条 load + 浮点单元写回压缩成 `FP_WB_PORTS` 条，靠发射级的 FP 写口预约保证不超）；浮点结果的写回暂存移到 `prf.sv`，只暂存会写浮点寄存器的 9 个口。周期不变。

- 2026-11-17/18（exp/agu-share，`261bd67..HEAD`）：`41e5893` 共用 AGU 的 STA 口借用 load 口的 `src1` 读口（EXP-TLBPORTS 第 2 步）；`803692f` 全局 flush 晚一拍到达（本模块自身没改，见 docs/FLUSH_REG.md）。
- 2026-11-12：rv64（寄存器、pc、旁路结果 `XLEN_BITS` 位）；F/D（浮点寄存器堆 `prf_fp`、浮点读口、`lsu_byp` 的 NaN-boxing）。
- 更早：见 git 历史。
