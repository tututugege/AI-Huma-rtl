---
module: back_top
area: backend
rtl: rtl/backend/back_top
model: trace-model back-end/BackTop.cpp（`BackTop::init` 的接线、`BackTop::seq` 的顺序）；胶水的行为在模型里分散在 back-end/Rob.cpp（`Rob::redirect`、`Rob::report_commit`、`Rob::comb_commit` 里的 `rob_bcast_d`）。模型的 `BackTop` 本身没有 comb 阶段，不是调度单元
status: 整核周期与模型逐个相等（Wave 12 Track 1A P0-4/P1-6：删除 `hyb92` 跨模块互联与 `FLUSH_REG` 头保护 12 FF + `iss_rr_reg` 裁剪 110 冗余/死 FF 并预寄存 `agu_dup_cmp`/`std_dup_cmp`；`lint.sh` 0 告警，`fm_gate` 92/92 0 周期差）
depth: 142 层（back_top，单模块综合，2026-11-20，`SYNTH_ABC="strash;balance;map"`，生成门代理，见 09-synthesis-report 第 12 节）
---

# back_top 设计文档

> **2026-12-30 `rtl/w12-t1a-prf-ren`（Wave 12 Track 1A P0-4 + P1-6：清理 S6a `hyb92` 互联与 `FLUSH_REG` 12 FF + `iss_rr_reg` 净省 110 综合 FF 并直供 `agu_dup_cmp`/`std_dup_cmp`）**：
> - **`back_top.sv`（P0-4）**：随 INT PRF 回归平铺 `256×64b 4B×5W/bank`，删除 `FLUSH_REG` 中 12 个 S6a 专用 FF（`rob_flush_keep_head_q`、`rob_flush_head_{idx,flag}_q`、`rob_hi_ovf_{seen,flush}_q`），移除 `u_prf ↔ u_ren ↔ u_rob` 间全部 S6a 线网（`prf2ren_hi_{low,ge}`、`ren2prf_reclaim_{valid,preg}`、`prf2rob_hi_ovf_vio`、`rob_bcast_hi_ovf_flush`），并移除 `u_prf` 已归一化的 `USE_SEP_WB_BOX` 参数；同步将 `rr_agu_row_eq`/`rr_std_eq` 更名接通为 `rr_agu_dup_cmp`/`rr_std_dup_cmp`；
> - **`iss_rr_reg.sv`（P1-6，严格 0-cycle）**：
>   1. 将 80 个仅 SVA 使用的 `src{1,2,3}_lsubyp_q` / `src{1,2}_wbbyp_q` 触发器迁入 `` `ifndef SYNTHESIS ``（综合态直接省去 80 FF）；
>   2. 裁剪 30 个重复/可派生 bank-arb FF（10 个非去重口 `{0,3,6,8,9}` 的 `fp_b_uniq_q`、10 个由 `fp_b_valid_q[0]|fp_b_valid_q[1]` 派生的 `fp_rf_req_valid_q`、8 个 `bank_oh_q[12,17]` 与 2 个 `rf_req_valid_q[12,17]` 改由 `int_b_uniq_q[b][12,17]` 直出），累计综合态净省 **110 FF**；
>   3. 预寄存全 8-bit 比较+有效门控的 `agu_dup_cmp_q[9:0]` 与 `std_dup_cmp_q`（替代 `agu_row_eq_q`/`std_eq_q`），令 `prf_bank_arb` 在 RR 级彻底消除 10 组 4 路 bank 点积；补齐 `ifndef SYNTHESIS` `g_cfg_chk` 静态参数断言；
> - **验证**：`lint.sh`（42 目录+`lint_chip`+`lint_soc`）0 告警、`tests/fp_arb_rr_eq`（200k×2 PASS）、8T `core_tb`（`FM+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（0 周期差 vs `ref_cycles_t1a.txt`）**。

> **2026-12-29 `rtl/lsu-wcb1c-byp`（Fast Track 3：`u_lsu → u_prf` 直连 `lp_l3` 旁路斩断 49–51 级 `lsu→prf→exu` 跨接缝墙）**：
> - `back_top.sv` 将 `u_prf` 的 `lsu_byp_{valid,dest_preg,result,is_w,is_h}` 改接 `u_lsu` 新导出的纯 FF 直连 L3 旁路 `lsu2prf_byp_*`（`wbw_busy & wbw_dest_en` / `wbw_dest` / `wbw_data` / `wbw_isw` / `wbw_ish`），彻底绕开 32 级 `lp_wb` 与 `s3_fail`；同时通过 `u_prf`（`USE_SEP_WB_BOX=1`）的 `lsu_wb_is_w` / `lsu_wb_is_h` 继续由 `lsu2exe_wb_uop_is_{w,h}` 驱动 WB 级 `ld_box_{w,h}_q` 触发器（覆盖 WBP 浮点 load），原 `lsu2exe_wb_*` 仅送 `u_exu → prf_wb_pipe` 触发器；
> - 新增双向 `ifndef SYNTHESIS` SVA 逐拍校验：对全部有效非取消 RR 读源，凡命中 `lsu2exe_wb_*` 必同拍命中 `lsu2prf_byp_*` 且数据/装箱标志位等（零 WBP/SC/AMO 漏旁路），凡命中 `lsu2prf_byp_*` 必同拍命中 `lsu2exe_wb_*` 且位等（零 `s3_fail` 假旁路）；对外端口零改动；
> - **验证结果（2026-12-29）**：SMIC 12nm Tier 1（Yosys+PrimeTime CCS `lsu_byp_seam`）`lsu → prf_bypass → exu_rdata_q` 由 `42 lv / 1.02 ns`（晚到 `s3_fail` 时 `43–45 lv / 1.30 ns`）降至 **`15 lv (14 logic) / 0.69 ns`**（`u_l3`/`s3_fail` 彻底退出关键路径，`-28 lv / -0.61 ns`）；`fm_gate` **92/92 PASS（0 周期差，双向 SVA 0 触发）**。

> **2026-12-29 `rtl/int-wbank-2p2`（`v4a_2p2_lsu2` 纯 FF `exu_f2i_due_{now,next}_bank[3:0]` 连线）**：
> - `fp_pipe_unit.sv` 新增 `due_now_f2i` / `due_next_f2i`、`exu_ctrl.sv` 新增 `exu2fu_fp_occ_int[N_FPU]`、`exu.sv` 汇总 Port 15 `FMISC`（唯一 F2I 单元）的纯 FF 4-bit 写 bank 到期掩码 `exu_f2i_due_now_bank[3:0]` 与 `exu_f2i_due_next_bank[3:0]`（附 `$onehot0` SVA），经 `back_top.sv` 直连至 `u_lsu`（`lsu.sv → lp_core.sv`）以实现 INT 写 bank `LSU + F2I ≤ 2W/bank` 共享限流；对外顶层端口零改动。

> **2026-12-29 `rtl/prf-fp-25lv`（严格 0-cycle `PRF FP + INT STD ≤ 25 lv` 收敛：`iss_rr_reg` 预寄存 INT/FP bank 去重与 FP WB/FDIV 旁路免读）**：
> - **根因**：`rtl/sub-sched-25lv` 下 `prf` 中 FP 读路径达 `37 lv`（DC）/ `33 lv`（Tier 1 Yosys+PT：`TOP` 160:1 `fp_byp_mask_q` 查表 + `u_fp_bank_arb` + `u_fp`），INT STD/ALU/AGU 读路径达 `29–34 lv`（`u_bank_arb` 现算 AGU/STD 比较与 bank-local `is_unique`/`pr_p1/2`）；
> - **改动（严格 0-cycle、`iss_rr_reg` 保持 `9 lv` 总体 / `10 lv` `IN_TO_FF` `+189 ps MET`）**：
>   - `back_top.sv` 在 ISS 级生成 9 路零 `ttg_rob_younger` 的原始 FP WB 通道 `wb_fp_d_valid[8:0]` / `wb_fp_d_preg[8:0]`（利用 `u_isu` 在 `flush || mispred` 时强制 `iss_valid == '0` 的已验证不变式，完全无需 `ttg_rob_younger`）并与 `exu_fdiv_byp_next_{v,preg}` 一同接入 `u_iss_rr`，透传以下纯 FF 总线至 `u_prf`：
>     - INT 侧：`rr_agu_row_eq[9:0]`、`rr_std_eq`、`rr_int_b_uniq[3:0][18:12]`、`rr_int_pr_p1[3:0][5:0]`、`rr_int_pr_p2[3:0][5:0]`；
>     - FP 侧：`rr_fp_rf_req_valid[9:0]`、`rr_fp_b_valid[1:0][9:0]`、`rr_fp_b_uniq[1:0][9:0]`、`rr_fp_dup_cmp[6:0]`（`u_iss_rr` 不例化 `u_fp_bank_arb`，仅预寄存 `b_valid`/`b_uniq`/`dup_cmp`，使 `u_prf` RR 级 `t=0` 以 0 门 TOP 延迟直驱 `u_fp_bank_arb`）；
> - **验收**：`doc_lint` 0 错、`scripts/lint.sh`（42 目录 + `lint_chip` + `lint_soc`）0 告警、`tests/fp_arb_rr_eq`（200k×2 PASS）、`fm_gate` **92/92 PASS（0 周期差）**；Tier 1 12nm-LVT Yosys+PT：`iss_rr_reg` `OVERALL_MAX=9 lv (0.3885 ns, +178.5 ps MET)`、`IN_TO_FF=10 lv (0.3956 ns, +189.1 ps MET)`。

> **2026-12-29 `rtl/sub-sched-25lv`（严格 0-cycle ≤25 级时序优化：`iss_rr_reg` 移除死 `ttg_rob_younger` 与保持 mux 门控）**：
> - **根因**：`u_isu` 内 `isu.sv:125` 已强制 `issue_block = rob_bcast_flush || dec_bcast_mispred` 使 `iss_valid[p]` 在 `flush || mispred` 时恒为 `0`，故 `iss_rr_reg.sv` 入口 `valid_d` 上的 `ttg_rob_younger` 及 `bank_oh_d`/`pair_eq_d` 上的 `valid_d ? ... : ..._q` 保持多路器均为死逻辑，徒增 `u_isu → u_iss_rr` 跨接缝 ~8 级；
> - **改动（严格 0-cycle、0 外部端口变化）**：① `iss_rr_reg.sv` 将 `valid_d` 简化为直通 `iss_valid`（保留 `rr_live` 上对已锁存 `uop_q` 的 `flush`/`mispred` 截杀，并附 `ifndef SYNTHESIS` SVA 断言 `!((flush || mispred) && (|iss_valid))`）；② 移除 `bank_oh_d` 与 `pair_eq_d` 上无用的 `valid_d ? ... : ..._q` 保持门控（无效时 `rf_req_valid_q == 0` 屏蔽全部下游读取），将 `iss_rr_reg` 入口至 FF 深度压至 ≤4 级（`valid_d` 0 级、`rf_req_valid_d` 末级单 AND2 接入 `iss_valid`）。
> **2026-12-28 `rtl/a1-l1d-utag-v2`（A1-v2 顶层连线，叠加 Wave 9 `T3`）**：保留 Wave 9 `T3` 正向 5-bit `lsu2mmu_req_is_pf[LSU_AGU_COUNT]`；`back_top.sv` 由纯 FF CSR 生成 `eff_asid = ((csr_status_privilege != 2'd3) && (csr_status_satp[63:60] == 4'd8)) ? csr_status_satp[59:44] : 16'd0` 接入 `u_lsu`，并随 `dtlb2dc_ok[NLD]` / `dtlb2dc_pa[NLD]` / `dtlb2dc_eff_asid`、`lsu2dcache_load_ports_{pa_known,utag[14:0],utag_v,utag_byp}`、`lsu2dcache_store_ports_{utag[14:0],utag_v}`、`dcache2lsu_s3_resps_{valid,req_id,replay,verify_fail,utag_misp}`、`dcache2lsu_wb_fwd_*` 与 `pf_xans_{utag[14:0],utag_v}` 贯通至 `core_top` / `core_tile`（移除旧 C1 `lsu2dcache_load_ports_tlb_ok` 与 C2 `utag_misp`）。
>
> **2026-12-28 `rtl/w10-prf-rr`（Wave 10 Track 3：`iss_rr_reg` 补全口 4/5 `pair_eq_q[1:0]` 预寄存，严格 0-cycle）**：
> - `iss_rr_reg.sv` 取消 `g_pair` 中 `k >= 2` 限制，对全部 6 个 ALU/BRU 发射口（含 Port 4 `k=0`、Port 5 `k=1`）统一预寄存 `pair_eq_q[5:0]`（仅 `+2` FF，`u_iss_rr` 面积 `2,450.79 → 2,475.00 µm²` / `+24.21 µm²`），配合 `u_prf` 开启 `PRE_PAIR_MASK = 6'h3f` 消除 `u_bank_arb` 入口晚到 6-bit 比较器，对外端口零改动；
> - 联合三模块接缝 `u_isu + u_iss_rr + u_prf` 12nm 商用工艺 9T 4C DC A/B（`0.667 ns`, `ULVT=0`, `VER-721=0`）：WNS **`−0.1898 → −0.1657 ns`（`+24.1 ps`）**、TNS **`−6,028.41 → −4,354.95 ns`（`−27.8%`）**、总面积 **`219,839.71 → 219,740.90 µm²`（`−98.81 µm²`）**、口 4/5 `pair_eq` Top-100 由 `26/100 → 0/100`、`ISS→RR`（含 `pair_eq_q`）为 **`0/100`** 零回归；8T `core_tb` `fm_gate` **92/92 PASS（0 周期差）**。
> **2026-12-27 `rtl/w9-lsu-dtlb-t1t5`（Wave 9 `T3`：`u_lsu → u_dtlb` 正向 `lsu2mmu_req_is_pf` 替换回环连线）**：
> - `back_top.sv` 删除 `u_dtlb ↔ u_lsu` 间的 `dtlb_walk_next_v`、`dtlb_walk_next_vpn`、`dtlb_pf_page_set`、`dtlb_pf_page_vpn` 4 条组合回环线网，改为单向传递 5-bit `lsu2mmu_req_is_pf[LSU_AGU_COUNT]`（`u_lsu.lsu2mmu_req_is_pf → u_dtlb.req_is_pf`），对外端口零改动。

> **2026-12-27 `rtl/fix-fp-bank-arb-rr`（严格 0-cycle 跨接缝修复：移除 `iss_rr_reg` 的全部 FP 仲裁/触发器与 `back_top` `g_wb_fp_d`）**：
> - **背景**：原 `EXP-121` 将 9 路 FP WB CAM 与 `prf_fp_bank_arb` 放在 ISS 末级 `iss_rr_reg.sv` 内，叠加 `u_isu` 发射选择与 `lsu2iss_cancel_valid` 在 12nm 商用工艺 `core_tile` DC 上制造出 `−0.68 ~ −0.70 ns` 跨接缝硬墙；
> - **改动**：① `iss_rr_reg.sv` 彻底删除 `u_fp_bank_arb`、9 路 `wb_fp_d_*`、`fdiv_byp_next_*` 端口及全部 **239** 个 FP FF（`fp_bank_rd_lo/hi_q`、`fp_rd_sel_q`、`fp_rf_cancel_q`、`fp_req_valid_q`），ISS 级 0 FP 逻辑，面积 **`3,728.4 → 2,444.4 µm² / −34.4%`**；② `back_top.sv` 删除 `g_wb_fp_d` 组合块、`ttg_rob_younger` 引入及 5 条 `rr_fp_*` 宽总线，改为将纯 FF `exu_fdiv_byp_next_{v,preg}` 从 `u_exu` 直连入 `u_prf`（由 `u_prf` 预译码锁存 160-bit 纯 FF `fp_byp_mask_q` 并在 RR 级 `t=0` 运行 `u_fp_bank_arb`，净省 **−79 架构 FF**）；
> - **验证**：12nm 商用工艺 4C DC 联合接缝 `u_isu + u_iss_rr + u_prf` A/B：WNS **`−0.2940 → −0.2316 ns`（`+62.4 ps`）**、TNS **`−30.0%`**、DRC **`3/0 → 0/0`**、Seq `51,324 → 51,278`、`u_iss_rr/fp_*` `2→0/100`、`prf2iss_rf_cancel→u_isu` `0/100`；新增跨拍迁移等价测试 `tests/fp_arb_rr_eq`（200k×2 + 4/4 FI）PASS、`lint.sh` 0 告警、`fm_gate` **92/92 (0 周期差)**、`linux26` **26/26 PASS**。

> **2026-12-26 `rtl/s6a-prf96-rtl`（S6a RV64+Sv39 位分段窄值 INT PRF 顶层互联与 `FLUSH_REG` 头保护）**：
> - `back_top.sv` 在 `FLUSH_REG` 时钟块中伴随 `rob_flush_q` 增设 12 FF 寄存器：`rob_flush_keep_head_q`（`rob_bcast_flush && !rob_bcast_exception && !rob_bcast_interrupt && !rob_bcast_flush_self`）、`rob_flush_head_idx_q`、`rob_flush_head_flag_q`（保护正常提交的队头冲刷类宽值指令如 `CSR` 读），以及抗活锁标志 `rob_hi_ovf_seen_q` / `rob_hi_ovf_flush_q`（记录本窗口是否发生过 `prf2rob_hi_ovf_vio.valid` 并在 `rob_bcast_flush && rob_bcast_flush_self` 时输出至 `u_ren.rob_bcast_hi_ovf_flush` 触发 1 指令串行重放，零影响 LSU RAW `flush_self`）；
> - 接通纯 FF 跨模块连线：`u_prf.prf2ren_hi_{low,ge} → u_ren`、`u_ren.ren2prf_reclaim_{valid,preg} → u_prf`、`u_rob.rob_bcast_head_tag_{idx,flag} → u_prf`、`u_prf.prf2rob_hi_ovf_vio → u_rob`（零组合环，全核对外端口不变）。

> **2026-12-26 `rtl/fp160-banked`（历史注记：其中 `iss_rr_reg` ISS 预仲裁已于上方 `2026-12-27 rtl/fix-fp-bank-arb-rr` 迁移至 `prf` RR 级；`exu_fpu_due_{now,next}_bank` 与 `4B×2W_sh_2fpu` 写口调度仍保留）**：
> - **（已于 2026-12-27 迁入 `prf`）原 `iss_rr_reg.sv` 浮点 `10R → 2B×4R` ISS 预仲裁**：原在 ISS 末级例化 `prf_fp_bank_arb` 并寄存 239 FF 至 RR 级，现已由 `rtl/fix-fp-bank-arb-rr` 全部迁入 `prf.sv` RR 级（`fp_byp_mask_q[159:0]` + `u_fp_bank_arb`）；
> - **`exu.sv` 汇聚纯 FF `exu_fpu_due_{now,next}_bank[4]` 与 `exu_fdiv_byp_next_v/preg`（现行保留）**：仅统计真实写回 FP 寄存器的 FPU/I2F 单元（`FMA`、`FMISC`、`I2F`、`FDIV`，不含 `AGU`），由纯寄存器直接算出本拍与下拍每写 bank（`dest_preg[1:0]`）FPU 写回个数（`0..2`）经 `back_top.sv` 送入 `u_lsu`，并将下拍存活 `FDIV` 旁路直连入 `u_prf`。

> **2026-12-25 `rtl/rvfi-act-fuzz`（Wave 4 `ifdef RVFI` 8 路标准退休观测口，默认/综合严格 0 影响）**：
> - 新增仅在 `` `ifdef RVFI `` 下编译与实例化的 `back_rvfi.sv`（`u_rvfi`），追踪 8 路（`NRET = COMMIT_WIDTH = 8`）提交窗口的 `rvfi_*` 退休流、阴影架构通用寄存器堆（精确重建 `rs1/2_rdata`、`JALR`/`BR` 下一 PC 与 `mem_addr`）、按 `rob_idx` 索引的 256 项 `insn`/`ld_data`/`st_data` 阴影表、按 FTQ 项索引捕获 `fe2ftq_pd.is_rvc`（以 `ftq2fe.pd_idx` 写入、提交时按 `rob_commit_uop_ftq_idx/offset` 读取，零改动 `ftq_ibuf`/`dispatch`）及 16 项架构 CSR 提交前后快照；通过 1 拍寄存观测级在 `u_prf`/`u_csr` 写回完成后同步输出完整 RVFI 信号；
> - `back_top.sv` 仅在 `` `ifdef RVFI `` 下导出 `rvfi_*` 端口并接通 `u_prf`/`u_csr`/`u_rvfi`，默认与 `-DSYNTHESIS` 构建零改动。

> **2026-12-24 `rtl/w7c-prf-exu`（Wave 7 W7-C：`iss_rr_reg` 预寄存 `rf_req_valid/bank_oh/pair_eq` + RR 级 `lp_ldmeta` 预读连线，0 周期变化）**：
> - `iss_rr_reg` 在 ISS→RR 寄存器边界预寄存 `rr_rf_req_valid[19]`、`rr_bank_oh[19][4]`、`rr_pair_eq[5:2]`（口 0..3；较晚的口 4/5 仍由 `u_bank_arb` 从纯 FF 直接比较以避免拉长 ISS→RR 边界）与 `rr_std0_borrow`（均为纯 FF 输出，0 组合深度直驱 `u_prf/u_bank_arb` 与 `u_prf/u_bypass`，消除 `u_prf` 入口 6 层 `rf_req_valid` 与同 uop 8-bit 比较器）；
> - `back_top.sv` 将 `u_iss_rr` 纯 FF 的 4 路 load AGU 元数据索引 `rr_uop[6..9].{ldq_idx, rob_idx, rob_flag}` 接入 `u_lsu`（`rr_ld_*`），使 `lp_ldmeta` 提前 1 拍在 RR 级读出 `meta_q` 并锁存，彻底旁路 EX 级 `u_ldmeta` 64:1 MUX 关键路径。

> **2026-12-11 `rtl/prf-p2b-opt`（`iss_rr_reg` 新增纯 FF `src{1,2}_wbbyp` 透传）**：
> - `iss_rr_reg` 与 `back_top.sv` 新增 `iss_src{1,2}_wbbyp` → `rr_src{1,2}_wbbyp` 连线至 `u_prf`，使 `prf_bank_arb` 入口完全纯 FF 化（0 周期变化）。

> **2026-12-10 `rtl/prf-p2b`（`iss_rr_reg` 锁存 `src{1,2}_lsubyp` 与 `prf2iss_rf_cancel` 互联）**：
> - `iss_rr_reg` 新增 `iss_src{1,2}_lsubyp` → `rr_src{1,2}_lsubyp`（纯 FF 1-bit/源），告知 `u_prf` 哪些 RR 级操作数走 `lsu_byp` 而无需参与整数 bank 仲裁；
> - `back_top.sv` 将 `u_iss_rr.rr_raw_valid` 与 `rr_src{1,2}_lsubyp` 接入 `u_prf`，并将 `u_prf.prf2iss_rf_cancel[ISSUE_WIDTH]` 反馈至 `u_isu` 完成 RR 级 bank 冲突 1 拍取消重放。

> **2026-12-10 `rtl/lsu-split`（`ReplayQueue[24] + RawQueue[64]` 与 `flush_self` 联调连线）**：
> - `back_top.sv` 新增连线 `lsu2iss_rq_active`、`exe2iss_inflight_loads`（`iss_rr_reg` 原始未门控 `rr_raw_valid[AGU]` load 数 + `exe2lsu_agu.valid` load 数）、`lsu2exe_vio_req[NST]`、`exu2rob_vio[NST]`、`rob_bcast_flush_self`；向 `u_ren` 传入 `rob_bcast_interrupt || rob_bcast_flush_self` 屏蔽 `flush_self` 拍架构映射更新；
> - `back_top_glue.sv` 在 `rob_bcast_flush_self` 拍将重定向目标设为 `rob_bcast_pc`（自身 PC）并同步屏蔽 `back_out` 提交与 `rob2csr_fs_dirty`；`core_top.sv` 同步屏蔽 `flush_self` 拍的 PMU 提交计数与前端提交。

> **2026-11-28 `rtl/iss-rr` 后端五墙合一时序切分**：
> - 在 `u_isu` 与 `u_prf` 之间插入 `iss_rr_reg`（`u_iss_rr`）打通 **ISS → RR → EX/LSU** 两拍，斩断 `u_lsu/u_wake → u_isu → u_prf(27R) → u_exu` 跨模块环；
> - `lsu2iss_wake` 扩宽至 14 路（`3*LSU_LDU_COUNT + 2`：L1 推测 4 + L3 直发 4 + L2b STLF/L2a fallback 4 + V2 WBP 2）；`u_isu` 向 `u_dis` 传 `iss_awake_cancel[ALU_NUM]`（ALU 孙代取消）；`u_exu` 改传提前 2 拍 `exe2iss_div_wb_in2`。

> **2026-11-26 `rtl/area-opt` 后端内部总线 `packed struct` 化与命名统一**：
> - 将后端 9 条内部总线（`ibuf2idu`、`dec2ren`、`ren2dis`、`dis2rob`、`dis2iss`、`iss2prf`、`prf2exe`、`exe2prf`、`exu2rob`）统一打包为结构体（新增 `dis_rob_uop_t`、`xc_prf_wb_t`、`xc_rob_wb_t`），端口前缀同步统一为 `front2ftq_*` / `ftq2front_*` / `ibuf2idu_*`；`back_top.sv` 由 1,650 行精简至 563 行（连同 `ren`/`dispatch`/`prf` 共净减 2,000+ 行样板连线），同时保持全部顶层对外端口与 `soc_public.vlt` 探针不变；
> - `back_top_glue.sv` 删除 ROB 64-bit `diag_val` 后改为直接由 `ftq_commit_next_pc` / 顺序 PC 重建提交分支训练目标。

范围：`back_top.sv`（后端的装配）、`back_top_glue.sv`（不属于任何子模块的几段逻辑）、`exu.sv`（执行单元的装配：`exu_ctrl` 加各 FU）。旧文档描述的是由 `tools/gen_backtop.py` 生成的版本和 lockstep 体系，现在这三个文件都是手工维护，没有沿用。

## 1. 职责

后端的顶层，只做连线和三段很小的逻辑，不做运算：

1. **装配 14 个实例**：`ftq_ibuf`（`u_ftq_ibuf`，统一 FTQ + 指令缓冲）、`back_br_redirect`（`u_br_redirect`，分支重定向锁存）、`idu`（`u_idu`）、`ren`（`u_ren`）、`dispatch`（`u_dis`）、`isu`（`u_isu`）、`iss_rr_reg`（`u_iss_rr`，ISS→RR 流水寄存器）、`prf`（`u_prf`）、`exu`（`u_exu`）、`csr`（`u_csr`）、`rob`（`u_rob`）、`tlb_mmu`（DTLB，`u_dtlb`）、`lsu`（`u_lsu`）、`back_top_glue`（`u_glue`）；后端和前端、DCache、MMIO、PTW 的边界就是这个模块的端口；
2. **全局 flush 晚一拍到达**（FLUSH_REG）：ROB 在第 t 拍决定一次全局 flush 并同拍清自己，三个寄存器 `rob_flush_q`、`rob_fence_q`、`rob_fence_i_q` 把它推迟一拍，再送给其余模块、前端重定向和 fence 广播（docs/FLUSH_REG.md）；
3. **胶水**（`back_top_glue`）：前端看到的 `out_mispred / out_stall / out_redirect_pc / out_rf_*`、DTLB 要的四个 `mstatus` 位、LSU 要的 AMO 子操作码；
4. **执行单元装配**（`exu.sv`）：`exu_ctrl` 与 FU 的连线和合同；
5. **LSU 写回作旁路源**（`lsu_byp_valid`，见 5.5）。

模型对应：`BackTop::init` 把各模块的 `out` 绑到其他模块的 `in`，RTL 里就是同名线网；模型里 flush 推迟是 `Rob::comb_commit` 生成 `rob_bcast_d`，前端重定向推迟是 `Rob::redirect` 里的 `pend_`；这两处在 RTL 里落在本模块的 `rob_flush_q` 寄存器和胶水。模型里 `Prf` 不存在，PRF 和执行单元的接线（`iss2prf`、`prf2exe`、`exe2prf`）是 RTL 才有的。术语：**胶水**指不属于任何子模块、只在装配层存在的逻辑。

## 2. 配置

| 项 | 值（常量） |
| --- | --- |
| 实例（文件行数） | `back_top.sv` 1119、`back_top_glue.sv` 87、`back_br_redirect.sv` 75、`iss_rr_reg.sv` 190、`exu.sv` 453；子模块见各自文档 |
| 发射口、FU | `ISSUE_WIDTH = 16`，`ROB_WB_WIDTH = 18`，`TOTAL_FU_COUNT = 27`，7 个物理发射队列（`dis_pkg::IQ_NUM = 7`：`INT0/LD0/LD1/STA/STD/FP/INT1`，全队列 4 路入队 = 28 活跃口），唤醒通道 `MAX_WAKEUP_PORTS = 21` |
| 译码 / 提交宽度 | `DECODE_WIDTH = 8`，`COMMIT_WIDTH = 8`，`BACKEND_FETCH_WIDTH = 16` |
| 访存口 | `LSU_LDU_COUNT = 4`、`LSU_STA_COUNT = 3`、`LSU_SDU_COUNT = 2`、`LSU_AGU_COUNT = 5`、`LSU_AGU_SHARED = 2`（统一 5 个物理 AGU：口 6..7 只做 load，口 8..9 load/STA 共用，口 10 只做 STA；`exe2lsu_agu`、DTLB 与 LSU 按 `LSU_AGU_COUNT = 5` 配口，`back_top.sv` 的 `lsu2mmu_*`、`mmu2lsu_*`） |
| 寄存器 | 本层只有 `rob_flush_q`、`rob_fence_q`、`rob_fence_i_q`（各 1 位）和胶水里的 `redirect_pc_q`（`XLEN_BITS = 64` 位） |

`ttg_cfg_pkg.sv` 已由 `make cfg` 同步生成。`back_top.sv` 和 `exu.sv` 文件头写的是"由 `tools/gen_backtop.py` 生成到 2026-11，生成器已删除"。

## 3. 接口

`back_top` 118 个端口声明（数组和打包向量各算一个），按方向和对端分组：

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `front2ftq_{inst, page_fault_inst, pf_inst_hi, valid, ftq_idx}`、`fe2ftq_s0 / s2 / pd`（结构体 `fe_ftq_s0_t / s2_t / pd_t`） | 前端送来的取指包（`[BACKEND_FETCH_WIDTH]`）、写统一 FTQ 的三级请求（预测 S0 / S2 与预译码 PD） |
| 出 | `ftq2fe`（`ftq_fe_view_t`）、`ftq2front_fire [BACKEND_FETCH_WIDTH]`、`ftq2front_ready` | FTQ 给前端的视图、本拍接收的取指槽、能否接收 |
| 入 | `dcache2lsu_*`、`peripheral_resp_*`、`ptw_walk_resp_*`、`ptw_walk_req_ready` | 访存子系统、MMIO、页表遍历的响应 |
| 入 | `interrupt_inject_*` | 外部中断线，直接进 `csr` |
| 出 | `out_mispred`、`out_no_mispred`、`out_stall`、`out_redirect_pc`、`out_rf_valid / _pc / _is_rvc / _type / _blk`、`ftq_train_pkt`、`ftq_arch_blk`（EXP-109 单分支/拍训练包 + 单块/拍架构 GHR/RAS 更新，替代原 8 路 `ftq_commit_info_*`/`commit_extra_is_ret`/`out_commit_entry_uop_diag_val`） | 给前端的重定向、停顿、BPU 训练和修复数据 |
| 出 | `rob_commit_*`、`rob_bcast_*`（flush、fence、fence_i、exception、interrupt、mret、sret、pc） | 提交信息和 ROB 广播，给前端、difftest 和测试台；其中 `rob_bcast_flush` 是 ROB 这一拍的决定（**未推迟**），`rob_bcast_fence`、`rob_bcast_fence_i` 是推迟一拍之后的值 |
| 出 | `csr_status_{mstatus, sstatus, satp, privilege}` | CSR 状态 |
| 出 | `lsu2dcache_*`、`peripheral_req_*`、`ptw_walk_req_*`、`ptw_walk_flush`、`ptw_walk_resp_consumed` | 发往访存子系统和 PTW |
| 出 | `dis2rob_dis_fire`、`pmu_slot_valid` | PMU 第一层事件 |
| 入 / 出 | `pf_xq_v / va / llc`（入）、`pf_xq_pop`、`pf_xans_v / line / llc`（出） | L1D Berti 预取器跨页翻译：预取器的待翻译虚拟地址进 LSU，借空闲 DTLB 口翻译，结果回预取器（见 dcache_pf.md） |

## 4. 结构

```
 front2ftq ─► ftq_ibuf ─► idu ─► ren ─► dis ─► isu ─(iss2prf)─► prf ─(prf2exe)─► exu(exu_ctrl + FU) ─┬─(exe2prf)─► prf
   ▲                 ▲ exu2id（分支解析）     │ dis2rob/dis2lsu        ▲ exe2iss_div_wb_in2      ├─(exu2rob [21])─► rob
   │                 └ dec_bcast_* ─► ren dis isu prf exu rob dtlb lsu glue            │ prf_awake                    ├─(exe2lsu_agu [5])─► lsu ─(lsu2exe 写回)─► exu
   │                                                                                    └─► isu、dis    exe2csr ─► csr ─(csr2exe)─► exu
 rob ─(rob_bcast_flush)─► rob_flush_q ─► ftq_ibuf idu ren dis isu prf exu dtlb lsu；rob ─(mret / exception / pc …)─► csr、glue
 lsu ◄─► dtlb（按物理 AGU 的请求 / 响应）；lsu ─(lsu2iss_wake / cancel)─► isu、dis
 glue：out_mispred / out_redirect_pc / out_rf_*、mstatus 位、amo_op
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `back_top.sv` | 1119 | 装配 14 个实例（另含 `` `ifdef RVFI `` `u_rvfi`）；FLUSH_REG 寄存器块；`exe2iss_inflight_loads`；`lsu_byp_valid`；将纯 FF `exu_fdiv_byp_next_{v,preg}` 直连入 `u_prf`；具名悬空线（`nc_*`） |
| `back_top_glue.sv` | 87 | 见 5.3、5.4、5.5（含 `rob_bcast_flush_self` 自重取重定向与提交屏蔽） |
| `back_br_redirect.sv` | 75 | 分支重定向锁存：`dec_bcast_*` 与 `br_redirect_*`（重定向 pc、分支 pc、`is_rvc`），给 `ftq_ibuf` 与胶水 |
| `iss_rr_reg.sv` | 190 | ISS→RR 一拍流水寄存器：锁存 `valid_q`/`rr_raw_valid`、INT 预译码 `rr_rf_req_valid/bank_oh/pair_eq` 及旁路/推测掩码（零 FP 逻辑/FF，`u_fp_bank_arb` 与 `fp_byp_mask_q` 已迁入 `u_prf` 消除 `u_isu→u_iss_rr` 跨接缝墙） |
| `exu.sv` | 453 | `exu_ctrl` + FU 的装配（见 5.6，透传 `lsu2exe_vio_req`/`exu2rob_vio`，汇总纯 FF `exu_fpu_due_{now,next}_bank[4]` 及 `exu_fdiv_byp_next_v/preg`） |

重要的接线（"从谁到谁"，以 `back_top.sv` 为准）：

| 信号 | 从 | 到 |
| --- | --- | --- |
| `dec_bcast_{mispred, redirect_rob_idx, redirect_rob_flag}` | `back_br_redirect`（`exu2id_*` 锁存一拍） | `ren`、`dispatch`、`isu`、`prf`、`exu`、`rob`、`dtlb`、`lsu`、`glue`（`mispred`） |
| `exu2id_*`（最老误预测分支的重定向信息） | `exu` | `back_br_redirect`（锁存后广播 `dec_bcast_*`，并给 `ftq_ibuf` / 胶水 `br_redirect_*`） |
| `rob_flush_q`（推迟的 flush） | 本模块寄存器 | `ftq_ibuf`、`idu`、`ren`、`dispatch`、`isu`、`prf`、`exu`、`dtlb`、`lsu`；`rob` 收 `flush_pend`；`glue` 收 `flush_q` |
| `rob_bcast_flush`（ROB 这拍的决定） | `rob` | 寄存器输入；`glue`；`lsu`（`rob_flush_now`）；芯片端口 |
| `rob_bcast_{mret, sret, ecall, breakpoint, exception, page_fault_*, illegal_inst, trap_val, pc}` | `rob` | `csr`、`glue`（部分）和芯片端口；不推迟 |
| `rob_bcast_interrupt` | `rob` | `ren`、芯片端口；不推迟 |
| `iss2prf_*` → `u_iss_rr` → `rr_*` / `prf2exe_*` | `isu` / `iss_rr_reg` / `prf` | `prf` / `exu`（1 拍 ISS→RR 流水级，按 `lsu2iss_cancel_valid` 与 `spec_mask_q` 取消未命中 L1 推测消费者；口 0 的 `csr_idx` 随 `prf2exe` 送 `exu`） |
| `exe2prf [WB_LANES]`（`xc_prf_wb_t`，寄存器写回总线兼 EXU 级旁路，EXP-046） | `exu` | `prf` |
| `exe2iss_div_wb_in2`、`exe2iss_div_wake_*` | `exu` | `isu`（DIV 提前 2 拍写回通告与晚唤醒） |
| `prf_awake_*`（load 晚唤醒） | `prf` | `isu`、`dispatch` |
| `iss_awake_*`（唤醒广播） | `isu` | `dispatch` |
| `iss_awake_cancel_*` | `isu` | `dispatch`（6 路 1 周期 ALU 孙代取消） |
| `lsu2iss_wake_* / cancel_*` | `lsu` | `isu`、`dispatch`（`lsu2iss_wake_*` 为 14 路：L1 推测 4 + L3 4 + L2b STLF/L2a fallback 4 + WBP 2） |
| `exe2lsu_agu [5]`、`exe2lsu_sdu_* [3]`、`lsu2exe_*` | `exu` / `lsu` | `lsu` / `exu`；`lsu2exe_wb_req_*` 另经 `lsu_byp_*` 去 `prf` |
| `exu2rob [ROB_WB_WIDTH]` | `exu` | `rob` |
| `exe2csr_*`、`csr2exe_rdata / frm` | `exu` / `csr` | `csr` / `exu` |
| `rob2csr_*`、`csr2rob_*`、`csr2front_epc / trap_pc` | `rob` / `csr` | `csr` / `rob` / `glue` |
| `ftq_prf_pc_*`、`ftq_rob_pc_*` | `prf`、`rob` | `ftq_ibuf`（请求），`ftq_ibuf`（回答）回 `prf`、`rob` |
| `lsu2mmu_req_*`、`mmu2lsu_resp_*` | `lsu` / `dtlb` | `dtlb` / `lsu` |

## 5. 一拍内的数据流

### 5.1 发射 → 执行 → 写回的拍序

第 t 拍（ISS）：ISU 授予，发射结果在时钟沿进 `iss_rr_reg`。t+1（RR）：寄存后的 `iss2prf` 进 PRF，PRF 异步读出操作数（带旁路），经 `prf2exe` 在时钟沿写进 `exu_ctrl` 的槽；L1 推测失败时 `iss_rr_reg` 按 `spec_mask_q` 取消对应消费者。t+2（EX）：槽里的指令进 FU，FU 出结果；口内一热选择后赢家同拍变成 `exe2prf`（`WB_LANES = 13` 条写回通道，ALU 通道 0..5 同拍由 PRF 按独热 `src*_byp` 旁路给读口，单周期 FU 背靠背）、`exu2rob`、`exe2lsu`、分支解析 `exu2id`。t+3：写回级的值写进寄存器堆，同拍 load 的晚唤醒 `prf_awake` 广播。load 和 STA 的结果走 LSU：AGU 在 EX 拍给 `exe2lsu` 请求，LSU 之后在 load 写回通道（`ROB_WB_LD_BASE` 起 4 路）和 STA 写回通道（`ROB_WB_STA_BASE` 起 3 路）给写回请求（`lsu2exe`）。

### 5.2 FLUSH_REG 块

`back_top.sv` 里一个 `always_ff`（复位清零）：`rob_flush_q <= rob_bcast_flush`，`rob_fence_q <= rob_fence_raw`，`rob_fence_i_q <= rob_fence_i_raw`，其中 `rob_fence_raw`、`rob_fence_i_raw` 是 ROB 的 fence 输出（`rob` 实例接到这两根线），`rob_bcast_fence`、`rob_bcast_fence_i` 端口取寄存后的值。哪些模块看哪个版本：

| 模块 | 看到的 flush |
| --- | --- |
| ROB | 自己 t 拍的决定 `rob_bcast_flush`（同拍清自己）；`flush_pend = rob_flush_q` 在 t+1 拍屏蔽陈旧的误预测恢复 |
| `ftq_ibuf`、`idu`、`ren`、`dispatch`、`isu`、`prf`、`exu`、`dtlb`、`lsu` | `rob_flush_q`（t+1 拍） |
| `lsu` | 另有 `rob_flush_now = rob_bcast_flush`（t 拍），限定"flush 这拍提交的 store 不能写出去" |
| `dtlb` | `rob_flush_q` 作 flush，`rob_fence_q` 作 fence |
| `csr` | 没有 flush 输入；陷入和 xRET 用 ROB 同拍的 `rob_bcast_*` |
| `ren` | flush 用 `rob_flush_q`；`rob_bcast_interrupt` 用同拍值（带中断退休的指令不算提交） |
| 前端 | `back_top_glue` 在 t+1 拍用 `flush_q` 重定向，见 5.3 |

### 5.3 前端重定向和停顿（`back_top_glue`）

- `flush_redirect_pc`（组合）：`mret / sret` 取 `csr2front_epc`；`exception` 取 `csr2front_trap_pc`；否则取 `rob_bcast_pc + (rob_bcast_is_rvc ? 2 : 4)`（`is_rvc` 来自 FTQ 的 ROB 口响应）。它每拍都存进 `redirect_pc_q`（无条件）。
- `out_mispred = flush_q | (dec_bcast_mispred & ~rob_bcast_flush)`：flush 决定的那一拍压住分支误预测（flush 优先），下一拍才重定向。
- `out_redirect_pc = flush_q ? redirect_pc_q : br_redirect_pc`。
- `out_rf_valid = dec_bcast_mispred & ~rob_bcast_flush & ~flush_q`：只有分支误预测的重定向才做 BPU 历史修复，`out_rf_pc`、`out_rf_is_rvc` 取 `back_br_redirect` 的分支锁存（`br_redirect_br_pc`、`br_redirect_is_rvc`）。
- `out_stall = ~ftq2front_ready`；`out_no_mispred = ~out_mispred`（边界规范里用它限定 `out_stall`）。

### 5.4 提交项的 `diag_val`（不覆盖）

`out_commit_entry_uop_diag_val[i]` 就是 ROB 提交项的 `diag_val[i]`，flush 时也不改。原来的实现在 flush 决定拍把它覆盖成重定向目标（模型 `Rob::report_commit` 同），前端训练用它当分支目标，结果是 flush 那一拍恰好提交的跳转 / 调用用陷入地址训练 BTB；加了 FLUSH_REG 之后模型的覆盖落在没有有效提交的推迟拍，等于不覆盖，RTL 仍在决定拍覆盖，Linux 窗口 s08 周期 2856352 出现训练目标不同（RTL `0x80000408` 是 mtvec，模型是调用的真目标）。现在 RTL 不覆盖，与模型一致。

### 5.5 其他胶水和装配层逻辑

- `csr_status_mstatus_{mxr, sum, mprv, mpp}`：取自 `mstatus` 的第 19、18、17、12:11 位，送 DTLB；
- `rob_commit_uop_amo_op[i] = func7[6:2]`，给 LSU 提交 store 时用；
- `lsu_byp_valid[k] = lsu2exe_wb_valid[k] && lsu2exe_wb_uop_dest_en[k]`：LSU 的 load 写回请求作为 PRF 读口的旁路源（`LSU_LOAD_WB_WIDTH = 4` 路），总是开（原来的 `LP_L2` 位 0、位 3 条件已随 `LP_L2` 在 EXP-069 删除，行为固定为开）；

### 5.6 `exu.sv` 与 FU 的合同

- `exu_ctrl` 之外在 generate 循环里直接实例化（无 bank 包装层）：`g_alu[i].u_alu`（6）、`g_bru[i].u_bru`（2）、`g_agu[i].u_agu`（`LSU_AGU_COUNT = 5`）、`g_sdu[i].u_sdu`（3）、`g_mul[i].u_mul`（2，`mul_unit`）、`g_div[i].u_div`（1，`div_unit`）、浮点 FU（`N_FPU = 8` 个：FDIV 用 `fp_div_unit`，其余用 `fp_pipe_unit`，延迟取 `FP_FMA_LAT`、`FP_MISC_LAT`、`FP_I2F_LAT`），共 27 个（加 CSR 槽共 `TOTAL_FU_COUNT = 28`）；CSR FU 不实例化（`exu_ctrl` 自己处理 CSR 槽）；
- 所有 FU 不再使用 `ready` / `consume` 握手；单周期 FU（`alu`、`bru`、`agu`、`sdu`）只保留输入操作数与组合结果，无 `en`/`complete`/`ready`/`consume`；
- 多周期 FU 按 `exu_ctrl` 的 MC 下标映射：`MC_MUL`（口 0、2）、`MC_DIV`（口 1）；`func3` 截成 2 位；`flush_all`、`flush_br`、`flush_rob_idx / flush_rob_flag` 复制给每个实例（误预测按 ROB 号杀更年轻的在飞指令）；口 1 DIV 的 `div_wb_in2`（提前 2 拍的写回预告）经 `exe2iss_div_wb_in2` 导出至 ISU，flush 时屏蔽；
- 浮点 FU 的舍入模式取 `csr2exe_frm`；
- 没有 F/D 时浮点组的所有 FU 侧信号接 0。

## 6. 关键路径与深度

depth: 142 层（back_top，单模块综合，2026-11-20，`SYNTH_ABC="strash;balance;map"`，生成门代理，见 09-synthesis-report 第 12 节）。已知的数字：整个 `back_top` 最近一次测量是 135 层（在本分支若干改动之前，这些改动之后没有复测）。以下是从代码读出的，未综合验证：

| 环路 | 内容 |
| --- | --- |
| ISU 选择 → 授予 → PRF 读 → 槽 | `isu` 授予 → `iss2prf` → `prf` 读口和旁路比较 → `prf2exe` → `exu_ctrl` 槽的寄存器；同时授予 → 唤醒 → 下一拍的就绪（isu.md 的 88 层环路）。这条路径跨三个模块 |
| 分支解析 → kill | `bru` 比较 → `exu_ctrl_br_arb` → `exu2id_mispred` → `idu` → `dec_bcast_*` → 扇出到 `ren`、`dispatch`、`isu`、`prf`、`exu`、`rob`、`dtlb`、`lsu` 的杀死逻辑 |
| ROB 提交 → flush → 陷入目标 | `rob` 提交 → `rob_bcast_*` → `csr` 陷入目标 → `back_top_glue` 的 `flush_redirect_pc` → `redirect_pc_q`；docs/FLUSH_REG.md 记录原来最长路径的头是这条（约 29 层）再经 AGU 使能、LSU 请求被接受进 DTLB，FLUSH_REG 把后半段切在寄存器上 |

本分支和深度有关的改动：

| 改动 | 提交 | 作用 |
| --- | --- | --- |
| 全局 flush、fence 广播晚一拍 | `803692f` | ROB 提交 → trap → flush 不再进其他模块的组合路径；ROB 同拍清自己，晚一拍屏蔽陈旧误预测；周期对 `ref_cycles_memiq6_nr_int2_ev3.txt`（`CFG_FLUSH_REG = 1`） |
| AGU 槽占用 | `e49618c` | LSU 重放口分配看 AGU 槽的 `valid_q`（`exe2lsu_*_req_occ`），不经杀死逻辑；周期对 `ev2` |
| DTLB 每个物理 AGU 一个口 | `16de223`（`back_top.sv` 的数组宽度改为 `LSU_AGU_PHYS`，现名 `LSU_AGU_COUNT = 5`） | 5 个物理 AGU、5 个 DTLB 口；周期对"212 参考"（提交说明） |

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的，或两边不同的：

- **推迟的字段**：模型 `rob_bcast_d`（`CFG_FLUSH_REG = 1`）把 flush 和陷入的全部字段推迟一拍（head 信息、`interrupt`、`flush_now` 不推迟）；RTL 只推迟 `flush`、`fence`、`fence_i`，因为 `rob_bcast_*` 的其他字段只有 `csr` 和 `glue` 读（`back_top.sv` 里接线可见），它们在模型里也读未推迟的 `rob_bcast`（`SimCpu.cpp`：`csr.in.rob_bcast = &back.rob->out.rob_bcast`）；
- **`out_stall`**：模型在 flush 推迟的"决定那一拍"设 `o.stall` 为前端队列不可接收，推迟的下一拍不赋值；RTL 的 `out_stall = ~ftq2front_ready` 每拍都是。边界上谁读 `out_stall`（前端只在非重定向拍读它，所以边界规范有 `out_no_mispred` 限定）本文没有逐点核对；
- **`br_type`、`rf_pc`**：模型在 `Rob::redirect` 里从 FTQ 取 `rf_pc`、`rf_is_rvc`、`rf_type`；RTL 的 `out_rf_pc`、`out_rf_is_rvc` 取 `back_br_redirect` 的分支锁存（`br_redirect_*`），`out_rf_type`、`out_rf_blk` 在 `ftq_ibuf` 里读出；
- **`tbhook::on_flush`、`run_interrupt_hook`、统计**：RTL 不带；
- **没有 trace bridge**：模型 `Rob::redirect` 在 flush 决定那一拍通知 trace bridge 倒回，RTL 没有对应物。
- **`diag_val` 不覆盖**：模型 `Rob::report_commit` 的覆盖 `if (o.flush) ... = o.redirect_pc` 在 `CFG_FLUSH_REG = 1` 时落在推迟拍，那一拍没有有效提交，所以对前端训练无效；RTL 也不覆盖（5.4）。

RTL 与模型保持一致的细节（读模型时容易误判为 bug）：

- flush 决定那一拍分支误预测被丢弃，`out_rf_valid` 为 0；推迟的下一拍 `out_mispred` 为 1、`out_rf_valid` 为 0（模型 `pend_` 分支同）；

只给测试台用的线：`lsu` 的 `lsu2dis_ldq_alloc_valid` 接到 `nc_lsu2dis_ldq_alloc_valid`（dispatch 只看 `ldq_free`，`core_tb` 的 LSU 跟踪打印它）。`ren_commit_dest_preg`、`rob_commit_uop_dest_fp` 在 RTL 里无人读，只给 `tb/core/core_tb.cpp`（经 `core_public.vlt`）用。

未核对（继承自旧文档）：

- 旧文档的"集成问题"表（I-1..I-7）、"边界选择（SimCpu 侧 / 后端侧）"和"已知未验证项"（difftest 直接观测的状态、复位只验证全零输入 3 拍等）：描述的是已退役的 lockstep 验证体系，本文没有重新核对；
- 旧文档的连线统计（实例数、端口数、线网数）：已不适用。

## 8. 验证

- **最新整核门禁（2026-11-28，`rtl/exu-clean`，EXP-072）**：`lint_chip` & `lint_soc` 0 告警；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1` `fm_gate` 77/77（与 `trace-model` `0` 周期差）、`riscv-tests` 152/152（1 SKIP `rv64ui-ma_data`）、`soc_gate --linux` 12/12 全通；集群 Linux 26/26 窗（5.1M insts/窗）PT/UP 100% 全等；SPEC06 INT 386/386 `geomean +0.144%`（`13.30 /GHz`）。
- **整核门禁**：`scripts/fm_gate.sh` 77 个程序，每条提交对比函数模型，周期对 `scripts/ref_cycles.txt`（`scripts/regen_refs.sh` 由模型默认配置生成）。装配层的接线错误会在这里表现为提交值或周期不对。
- **Linux**：`scripts/linux_gate.sh`（RTL 和模型启动同一镜像同样周期数，逐条提交检查，PMU 数字逐区间对比，控制台出现 `login:`）；`scripts/linux_segments_cmp.sh`（从检查点分段并行跑，头注释称为快速 Linux 门禁，从复位的完整运行是最终门禁）；构建脚本 `scripts/build_soc64_linux.sh`（`-DTTG_EBREAK_TRAP`）。
- **Lint**：`scripts/lint_chip.sh`（`soc_top` 为顶层的整芯片 `verilator -Wall` lint）0 告警。
- **没有装配层的独立测试**：旧的 `back_top` lockstep（整程序逐拍对 trace）和 `tools/lint_back_top.sh` 已随生成器退役。**待补**：胶水（`back_top_glue`）的 `out_mispred / out_redirect_pc / out_rf_valid` 在 flush 决定拍、推迟拍、同拍误预测各一个定向测试；FLUSH_REG 的 `rob_flush_q` 与 `flush_pend` 配合（陈旧误预测）一个定向程序。

## 9. 参数与开关速查

`ISSUE_WIDTH`、`TOTAL_FU_COUNT`、`DECODE_WIDTH`、`COMMIT_WIDTH`、`BACKEND_FETCH_WIDTH`、`LSU_*_COUNT`、`LSU_AGU_SHARED`、`LSU_AGU_COUNT`、`FPRF_NUM`（F/D 总是有）、`MAX_WAKEUP_PORTS`（`ttg_cfg_pkg`）；`SYNTHESIS`（`exu.sv` 里的断言只在仿真）。FLUSH_REG 在 RTL 里没有开关（总是推迟一拍），模型对应 `CFG_FLUSH_REG`。

## 10. 变更记录

- 2026-12-28（`rtl/a1-l1d-utag-v2`，A1-v2 15-bit `utag` + Cycle-3 纯 FF 晚核验顶层连线）：在 Wave 9 `T3` 之上由纯 FF CSR 生成 `eff_asid`（M 态或非 Sv39 Bare 恒 0）接入 `u_lsu`，透传 `dtlb2dc_{ok,pa,eff_asid}`、15-bit `utag` 端口、`dcache2lsu_s3_resps_*` 与 `dcache2lsu_wb_fwd_*` 至 `core_top` / `core_tile`（移除 C1 `*_tlb_ok`）；经 `doc_lint=0`、`lint=0`/`0 VER-721`、`a1_utag_eq` 5/5+5/5 FI、`SBY` 12/12、`CEC` 36/36+13/13 FI、`fm_gate` **92/92（0 周期差）**、`act_gate` **174/174**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS** 及 4C 12nm DC 验证。
- 2026-12-27（`rtl/w9-lsu-dtlb-t1t5`，Wave 9 Track 1 `T3` 严格 0 周期跨接缝去回环）：`back_top.sv` 删除 `u_lsu <-> u_dtlb` 间 4 条组合回环线（`dtlb_walk_next_{v,vpn}`、`dtlb_pf_page_{set,vpn}`），替换为正向 5-bit `lsu2mmu_req_is_pf[LSU_AGU_COUNT]`（对外端口零改动）；经 `doc_lint=0`、`lint=0`、`fm_gate` **92/92 PASS（0 周期差）**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS** 及 12nm 商用工艺 4C DC A/B 验证（`tlb_mmu` WNS `0.00 ns MET` / 0 违例、`lsu` REG2REG `+130 ps` / IO `+150 ps`）。
- 2026-12-27（`rtl/fix-fp-bank-arb-rr`，严格 0-cycle 跨接缝时序修复）：`iss_rr_reg.sv` 彻底删除 `prf_fp_bank_arb`、9 路 `wb_fp_d_*`、`fdiv_byp_next_*` 端口及全部 `239` 个 FP 触发器（ISS 级 0 FP 逻辑，`u_iss_rr` 面积 `−34.4%`）；`back_top.sv` 删除 `g_wb_fp_d`、`ttg_rob_younger` 引入与 5 条 `rr_fp_*` 总线，将纯 FF `exu_fdiv_byp_next_{v,preg}` 从 `u_exu` 直连 `u_prf`（与 `u_prf` 160-bit `fp_byp_mask_q` 配合净省 `−79` 架构 FF）；12nm 商用工艺 4C DC `u_isu+u_iss_rr+u_prf` 接缝 WNS **`+62.4 ps`（`−0.2940 → −0.2316 ns`）**、TNS **`−30.0%`**、DRC **`3/0 → 0/0`**、`u_iss_rr/fp_*` `0/100`；`fp_arb_rr_eq` 200k×2+4/4 FI、`lint 0`、`fm_gate 92/92 (0 diff)`、`linux26 26/26`。
- 2026-12-26（`rtl/s6a-prf96-rtl`，S6a 位分段窄值 INT PRF）：`back_top.sv` 在 `FLUSH_REG` 新增 10 FF `rob_flush_{keep_head,head_idx,head_flag}_q` 保护正常提交的冲刷类队头指令 `Hi` 槽，并互联 `u_prf <-> u_ren`（`prf2ren_hi_{low,ge}`、`ren2prf_reclaim_{valid,preg}`）与 `u_prf <-> u_rob`（`rob_bcast_head_tag_{idx,flag}`、`prf2rob_hi_ovf_vio`），对外端口不变。
- 2026-12-26（`rtl/zfa-zihpm`，RVA23 `Zfa` + `Zfhmin` + `Zihpm(N=8)` + `Sscofpmf`，零 CMO）：`back_top.sv` 与 `exu.sv` 透传 4-bit `lsu2exe_wb_uop_is_h`（`u_lsu → u_exu / u_prf`）支持 `flh` 16-bit NaN-boxing；`back_top.sv` 接入 `core_top` → `u_csr` 的 20 路 `hpm_ev_inc[20]` 事件总线，并将 `csr` → `rob` 的 `csr_status_{mcounteren,scounteren}` 扩宽至 11-bit（覆盖 `hpmcounter3..10`）。
- 2026-12-26（`rtl/fp160-banked`，EXP-121 `FPRF=160 + 2B×4R + 4B×2W_sh_2fpu`）：`iss_rr_reg.sv` 新增 `prf_fp_bank_arb` 实例与浮点读字线/`rd_sel`/`rr_fp_rf_cancel_q[15:11]`/`rr_fp_rf_req_valid`/`rr_src3_lsubyp` 寄存；`exu.sv` 导出纯 FF `exu_fpu_due_{now,next}_bank[4]`（仅统计 `FMA/FMISC/I2F/FDIV`，不含 `AGU`）与 `exu_fdiv_byp_next_v/preg`；`back_top.sv` 接通 `iss2prf_src3_lsubyp`、9 路 FP WB 预判线、`rr_fp_*` 至 `u_prf` 与 `exu_fpu_due_{now,next}_bank` 至 `u_lsu`。
- 2026-12-25（`rtl/w8c-lsu-dtlb`，Wave 8 W8-C `C3d`）：`back_top.sv` 在 `u_dtlb` 与 `u_lsu` 之间连接 5-bit 内部线网 `mmu2lsu_resp_pa_ovf[LSU_AGU_COUNT]`（对外端口零改动）。
- 2026-12-25（`rtl/isa-tier1`，ISA Tier-1 合规加固）：`back_top.sv` 与 `exu.sv` 连接 `csr2rob_fs_off` 至 `u_dis`、`ftq_rob_pc_resp_is_rvc` 至 `u_rob`，以及 `lsu → exu → rob → csr` 的 `misalign_load` / `misalign_store` 异常线网（对外端口不变）。
- 2026-11-29 清理 E：改名 `rob_commit_commit_entry_*` → `rob_commit_*`（如 `rob_commit_valid`、`rob_commit_uop_type`）；`ftq_{rob,prf}_pc_req_req_*` / `_resp_resp_*` → `ftq_{rob,prf}_pc_req_*` / `_resp_*`；`lsu2exe_{,sta_}wb_req_valid` / `_wb_req_uop_*` → `lsu2exe_{,sta_}wb_valid` / `_wb_uop_*`；`peripheral_req_mmio_fun3` → `peripheral_req_mmio_func3`（只改名字，周期不变）。
- 2026-11-29 清理 D：去重——`exu.sv` 不再经 `alu/bru/agu/sdu/mul/div_bank` 包装层（各只是一个 generate 循环），直接在 `g_alu` / `g_bru` / `g_agu` / `g_sdu` / `g_mul` / `g_div` 循环里实例化 `alu` / `bru` / `agu` / `sdu` / `mul_unit` / `div_unit`，MUL / DIV 直接接 `exu2fu_mc_*[MC_MUL/MC_DIV[i]]` 与 `fu_mc_*`（删中间数组 `mul_*` / `div_*` 与 `sdu_amo_op`；连线不变）；`exu.sv` 的 uop 位宽改用 `dis_pkg::UOP_TYPE_W`；`iss_rr_reg` 改用 `ttg_util_pkg::ttg_rob_younger`（与原 `isu_rob_younger` 同体）（周期不变）。
- 2026-11-28 清理：删本区域生产者的 `nc_*` 死线（`csr2exe_rdata_vld`、`csr2front_epc_vld`、`csr2front_trap_pc_vld`、`ftq_prf_pc_resp_resp_valid`、`ftq_rob_pc_resp_resp_valid`、`rob_bcast_trap_val_valid`）及随之无用的 `ftq_prf_pc_req_req_valid`、`ftq_rob_pc_req_req_valid`、`exe2csr_re` 线；dispatch 不再接 `lsu2dis_ldq_alloc_valid`（LSU 输出暂接 `nc_lsu2dis_ldq_alloc_valid`）；`back_top_glue` 删纯 lint 汇 `mstatus_other_bits`（改为端口豁免）；`exu.sv` 删 415 行的整段 `UNUSEDSIGNAL` 豁免（不抑制任何告警）、`FP_EN` 的 `g_no_fpu`、`exu2fu_mc_func7 / _op / _imm`、`div_wb_next` 线及 `alu/bru/agu/sdu_bank` 的 `clk / rst_n` 连接，文件头去掉已删的生成器 / `spec`；删不抑制任何告警的 lint 豁免（`exu.sv` 的 `csr2exe_frm` 豁免，以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：接口按 fe-2ahead 端口重写（`front2ftq_*`、`fe2ftq_s0/s2/pd`、`ftq2fe`、`ftq2front_*`、`out_rf_blk`、Berti 跨页翻译 `pf_xq_* / pf_xans_*`）；实例改为 14 个（`ftq_ibuf`、`back_br_redirect`、`iss_rr_reg`）；`dec_bcast_*` 来自 `back_br_redirect`、无分支掩码；`exe2iss_div_wb_in2`；`lsu_byp_valid` 去掉已删除的 `LP_L2` 条件；拍序加入 ISS→RR 级；文件表补 `back_br_redirect.sv`、`iss_rr_reg.sv`；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
- 2026-11-28（`rtl/exu-clean`，EXP-072）：`back_top.sv` 与 `exu.sv` 删除 `exe2iss_fu_ready_mask` 线网、取消 `ready/consume` 协议，并由逻辑 7 AGU 收敛为真 5 物理 AGU（`ISSUE_WIDTH = 19`），改接 `exe2iss_div_wb_next` 给 `isu`；28nm 历史工艺 DC `exu_ctrl` 面积 −38.8%（`19,432 µm²`, `WNS 0.00 ns`）、`exu` 面积 −4.84% / FF −22.4%；通过 strict+SVA `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 与 Linux 26/26 窗对齐。

- 2026-11-26（`rtl/soc-env`）：将 `idu_br_latch.sv` 重命名为 `back_br_redirect.sv`（实例 `u_br_redirect`，同步更新 `ftq_ibuf` / `back_top_glue` 端口前缀 `br_redirect_*`），消除迁出 `idu` 后的遗留命名（纯重命名，零行为变化）。
- 2026-11-25（`idu_br_latch` 迁入 `back_top`）：将 `idu_br_latch.sv` 从 `rtl/backend/idu/` 移入 `rtl/backend/back_top/` 并直接在 `back_top.sv` 中实例化 `u_br_latch` 驱动 `dec_bcast_*` 与 `br_latch_*`，使 `u_idu` 成为纯组合 8 路译码器（零周期变化）。
- 2026-11-17/18（exp/agu-share，`261bd67..HEAD`）：
  - `16de223`：DTLB 每个物理 AGU 一个口（`LSU_AGU_PHYS = 5`），`back_top.sv` 里的请求 / 响应数组改宽；
  - `e49618c`：`exe2lsu_ldu_req_occ`、`exe2lsu_sta_req_occ` 接线（`back_top.sv`、`exu.sv`）；
  - `803692f`：FLUSH_REG（`rob_flush_q`、`rob_fence_q`、`rob_fence_i_q`，胶水里的 `redirect_pc_q` 和 `out_mispred` / `out_redirect_pc` / `out_rf_valid` 逻辑），docs/FLUSH_REG.md。
- 2026-11-16：生成器 `tools/gen_backtop.py` 和 `spec/*.io` 删除，`back_top.sv`、`exu.sv` 改手工维护。
- 更早：见 git 历史。
