---
module: dispatch
area: backend
rtl: rtl/backend/dispatch
model: trace-model back-end/Dispatch.cpp、back-end/include/Dispatch.h（调度单元 `back.dis`，类 `Dispatch`，阶段 `comb_alloc`、`comb_dispatch`）
status: 整核周期与模型逐个相等（Wave 12 Track 1A P1-6：`dispatch_busy_table` 反相根 `dont_touch` 精简 + `dispatch_src_busy` 静态参数断言；`lint.sh` 42 目录+`lint_chip`+`lint_soc` 0 告警，`fm_gate` 92/92 0 周期差）
depth: 12nm 商用工艺 9T（`0.667 ns`, `ULVT=0`, `--gate-clock`, `char_0p667.tcl`, `CHAR_TCL_MISSES=0`）4C Tier 2c DC A/B vs `355e64c`：CPL `0.72 → 0.70 ns`（`−20 ps`）、WNS `−0.1203 → −0.1101 ns`（`+10.2 ps`）、Area `25,493.51 → 25,427.78 µm²`（`−65.73 µm² / −0.26%`）、Leaf `97,012 → 96,526`（`−486`）、DRC `0/0`
---

# dispatch 设计文档

> **2026-12-30 `rtl/w12-t1a-prf-ren`（Wave 12 Track 1A P1-6：`dispatch_busy_table` 反相到达时间隔离根精简 `−3,168` `dont_touch` 线网 + `dispatch_src_busy` 静态参数断言，严格 0-cycle）**：
> - `dispatch_busy_table.sv`：`g_wk_int35` 移除叶/中间正相 `e0..e3`/`wk_early`/`m0..m2`/`wk_mid`/`wk_l2`/`wk_non_alu` 上的冗余 `dont_touch`，仅保留 2 处反相到达隔离根 `wk_em_n = ~(wk_early | wk_mid)` 与 `busy_hold_pre = (busy_int_q[p] | cancel_int[p]) & wk_em_n & wk_l2_n`；`g_wk_fp26` 仅保留单处反相根 `wk_fp_em_n = ~(wk_fp_early | wk_fp_mid)`，全模块净减 `3,168` 条叶级 `dont_touch` 线网，允许 DC 自由将 `wki_d0 & wki_d12` 折叠为反相 `AOI`/`OAI`/`NAND`/`NOR` 树同时严格维持 FAST ALU / LSU L2 到达时间隔离；
> - `dispatch_src_busy.sv`：补齐 `ifndef SYNTHESIS` `g_cfg_chk` 静态参数断言（校验 `PRF_NUM==256`、`FP_TAG_BASE==256`、`PRF_IDX_WIDTH==9`、`FPRF_NUM<=192`）；
> - **12nm 商用工艺 9T PPA A/B（`clk=0.667 ns`, `ULVT=0`, 对比 `355e64c`）**：
>   - **Tier 1 Yosys+PT**：CPL `1.05 → 1.05 ns`、WNS `−0.47 → −0.47 ns`、Area `28,261.72 → 28,240.05 µm²`（`−21.67 µm²`）、Seq `4,463 → 4,463`；
>   - **4C Tier 2c DC（`--gate-clock`, `char_0p667.tcl`, `CHAR_TCL_MISSES=0`, DRC `0/0`）**：CPL **`0.72 → 0.70 ns`（`−20 ps`）**、WNS **`−0.1203 → −0.1101 ns`（`+10.2 ps`）**、R2R `0.72 → 0.70 ns`、Area **`25,493.51 → 25,427.78 µm²`（`−65.73 µm² / −0.26%`）**、Leaf `97,012 → 96,526`（`−486`）、Seq `4,425 → 4,424`（0 回归）。

> **2026-12-29 `rtl/int-wbank-2p2`（`v4a_2p2_lsu2`：`INT_WB_IQ_MODE=1` `2+2` 写 Bank 半绑定分派转向）**：
> - `dispatch_core.sv` 对非零整数写回目的指令（`dest_en && !dest_fp && dest_preg != 0`）的 `K_INT`/`K_BR` uop 按 `dest_preg[1]` 半绑定派往整数队列：`dest_preg[1] == 0`（Bank 0/1，含 `CSR`/`DIV`）进 `IQ_INT0`（Port 0/1/4），`dest_preg[1] == 1`（Bank 2/3）进 `IQ_INT1`（Port 2/3/5），`UOP_I2F` 维持固定 `IQ_INT1`，无整数目的（如 `BEQ`/`ADD x0`）维持原 `br_tog_q ^ br_par / int_par` 交替转向；
> - 使每个整数写 Bank 最多仅受 3 个 EXU 口（`{0,1,4}` 或 `{2,3,5}`）写回，与 LSU ≤2W/bank 协同将 INT PRF 写口从 `11W → 5W/bank`。

> **2026-12-28 `rtl/w10-h-dis-rob`（Wave 10 Hidden-Wall Group C：`H5a + H5b + H5c` 严格 0-cycle 三接缝破墙：`dis2iss` / `dis2rob` / `dis2lsu`）**：
> - **H5a（`dispatch_disbuf.sv` + `dispatch_src_busy.sv`，切穿 `bank_hi_q → u_src_busy → dis2iss_req_uop` `0.84 ns` 墙）**：
>   1. `dispatch_disbuf.sv` 新增 16-bit 寄存独热头指针 `head_16_oh_q[15:0]`（随 `head_d` 更新、SVA 核验 `$onehot(head_16_oh_q) && head_16_oh_q[head_q]`），以单级扁平 16:1 `ttg_onehot_mux` 直出窄热字段 `{dest_preg, src1_preg, src2_preg, src3_preg, mdp}`（45b），绕开高扇出 `bank_hi_q` 2:1 + `head_oh_q` 8:1 串行读窗（不触碰晚到 `0.707 ns` `ren2dis_uop[7][src1_preg]` 写路径，同时降低 `dis2lsu_ldq_mdp` 读出延迟）；
>   2. `dispatch_src_busy.sv` 将 `busy_int`(256b) / `busy_fp`(160b) 扁平变址查表重构为均衡 2 级 16×16 独热多路器（`src1/src2` 并行译码低 4 位 `lo_oh[15:0]` 与域折叠高组 `hi_oh[25:0]` 经 26×16 `ttg_onehot_mux` + 16:1 `ttg_onehot_mux`；`src3` 走 10×16 + 16:1，越界域天然归零与原零填充严格逐位等价）。
> - **H5b（`dispatch_lsu_alloc.sv` + `dispatch_core.sv` + `dispatch_iq_alloc.sv` + `dispatch_fire_ctl.sv` + `dispatch_iq_req.sv`，切穿 `head_dec_q → dis2rob_dis_fire / dis2lsu_ldq_mdp / dis2iss_req_uop` 墙）**：
>   1. `dispatch_lsu_alloc.sv` 将 `min(rdy_ld0, 4) + min(rdy_ld1, 4)` 融合进 `ld_ge[1..6]`（5,292 组合穷举等价）、将 `rdy_sta`/`rdy_std` 融合进 `st_ge[1..4]`，并以共享单调无 XOR 阈值树 `dis_mono_pfx_ge8` 替代全部 `ttg_popcount` 与 3-bit 比较器，直接输出无 XOR 的 `ld_pfx_ok`/`st_pfx_ok`/`ld_rank_oh`/`ld_owner_raw`/`st_owner_raw`；
>   2. `dispatch_core.sv` 将 8-lane `ld_sub_rank`/`ld_to_ld1` 减法器与 4 路选择收敛为单份纯 FF 8 秩查表 `bank_of_rk`/`sub_of_rk` → 端口掩码 `ld{0,1}_s_rk_oh[0..3][7:0]`，配合 `ld_rank_oh` 1 级与或直出 `IQ_LD0`/`IQ_LD1` 端口独热选择；
>   3. `dispatch_iq_alloc.sv` 移除 `IQ_LD0/LD1/STA/STD` 的冗余 `fit` 检查，对 `IQ_INT`/`IQ_INT1`/`IQ_FP` 同步改用单调无 XOR 阈值树输出单调前缀 `fit_pfx` 与 7×4 扁平 `iq_owner_raw`（`dispatch_iq_req.sv` 删除全部 224 份 3-bit `u_pos == s` 比较器）；`dispatch_fire_ctl.sv` 将 `global_go`（含晚到 `rob2dis_stall`）与 `fit_pfx` 全部提至末级与门，纯 FF `lane_allow` 彻底脱离 `fit`/`rob_stall` 锥。
> - **H5c（`dispatch.sv` + `dis_pkg.sv`，切穿 `ren2dis_uop[7][inst_type] → head_dec_q[7][is_int_steer]` `1.03 ns` 墙）**：
>   - `dis_pkg::dis_predecode` 直接从 5-bit `itype` 并行扁平译码 `int_fixed_q0` / `int_fixed_q1` / `is_int_steer` / `is_csr_like`（消除经 `int_op` 15 路 `case` 串行回读）；`dispatch.sv` 直接以早到 `itype_raw` 并行执行 `dis_predecode` 并在末级单门叠合 `fp_mem_fs_off` 覆写，彻底消除 `fp_mem_fs_off → itype_i → dis_predecode` 14 级串链。
> - **验证与 4C 12nm DC A/B（`clk=0.667 ns`, `ULVT=0`, `--gate-clock`, Wave 9 `dispatch_char.tcl`, `0/0` DRC, `0` `VER-721`）**：`doc_lint` 0 err、`lint.sh`（42 目录 + `lint_chip` + `lint_soc`）0 告警、`tests/w10_h_dis_rob_eq` 5/5（200k sim + 200k `-DSYNTHESIS` + 3 FI）、Bitwuzla CEC 4/4 Group C 证明 `PROVED_UNSAT` + 16/16 FI `SAT_CEX`、`run_sby_suite.sh` 12/12、8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate` **92/92（0 周期差 vs `tm-w10-isu-varb @ 149315fe`）** + `act_gate` **174/174**；对比 Wave 9 Top DC (`−0.42 ns`) / 4C `disp_base` (`f73d3d6`)：三接缝全优——`dis2iss_req_uop` `0.84 (W9) / 0.5231 → 0.4759 ns`（slack `−0.3654 → −0.3488 ns`，`bank_hi → dis2iss_req_uop` `+54.5 ps`）、`dis2iss_req_valid` `−0.3629 → −0.3366 ns`（`+26.3 ps`）、`dis2lsu_ldq_mdp` `0.4372 → 0.3781 ns`（`−59.1 ps` arrival，`+20.0 ps` slack）、`inst_type → head_dec_q` `1.03 (W9) / 0.8924 → 0.8059 ns`（`−224 ps` vs W9 / `+88.6 ps` vs 4C base），违例路径 `7,086 → 7,009`（`-77`），面积 `22,934.12 → 23,200.32 µm²`（`+1.16%`，0 DRC）。

> **2026-12-26 `rtl/lp-amo`（Candidate 2：`AMO.RMW` 3-uop→2-uop `STA+STD` + 删 `IQ_STD src1` 依赖 + lane 0 导出 `dis2lsu_amo_{rmw,op}`）**：
> - `AMO.RMW`（`amoadd..amomaxu`）由原 3-uop `K_LD + K_STA + K_STD` 精简为 **2-uop `K_STA + K_STD`**（`MAX_UOPS_PER_INST = 2`，零 LDQ 分配；`LR` 仍为 1-uop `K_LD`，`SC` 仍为 2-uop `K_STA + K_STD`）；
> - `dis_pkg.sv`：`dis_classify` 对 `AMO.RMW` 不再置 `is_load`/`to_ld`，`expect_mask` 对所有非 LR 的 AMO 统一为 `CPLT_G0 | CPLT_G2`（`K_STA` 保留 `dest_en` 透传给 STQ，结果由 LSU `lp_amo` 走 load WB `CPLT_G0` 回写）；删除死字段 `is_amo_swap` / `std_clr_src1`；
> - `dispatch_decompose.sv`：`K_STD` 始终置 `src1_en = 0, src1_busy = 0, dest_en = 0`，不再写 `src1_preg = base.dest_preg` 或置 `is_atomic`；
> - `dispatch_core.sv` / `dispatch.sv`：因 AMO 严格在 lane 0 独占分派，新增标量输出 `dis2lsu_amo_rmw`（1b）与 `dis2lsu_amo_op`（5b）直连 LSU `lp_amo` 触发 Post-STQ 状态机（附 lane 0 独占 SVA）。

> **2026-12-26 `rtl/fp160-banked`（EXP-121 `FPRF=160` 忙表扩容与均衡预译码）**：
> - 随 `FPRF_NUM = 96 → 160`、`TAG_NUM = 352 → 416`（`PRF_IDX_WIDTH = 9` 不变、bit `[8]` 仍为 FP 域判定位），`dis_pkg::FP_IDX_W` 自动由 7 扩至 8 位、`dispatch_src_busy` 零填充位图 `FP_PAD_N` 自动扩至 256 位；
> - `dispatch_busy_table.sv` 将 `busy_fp_q` 扩至 160 位，并将 FP 三路因子化预译码由 `3+2+3` 调整为均衡的 `FW0=3, FW1=3, FW2=2`（`8 + 24` 共享 `d12`，适配 160 项并叠合 W8-D 到达时间分组 4-ary OR 树）。

> **2026-12-25 Wave 8 `W8-D`（`dispatch_busy_table.sv` 0-cycle 3-level 到达时间分组 4-ary 唤醒归约树 + `d12` 预因子化 + 扇出-1 `dont_touch` 树干护栏，破除 22–27 级 RVT 菊花链）**：
> - Wave 7 `core_tile` DC（`0.667 ns`, `ULVT=0`）中 `#09/#12/#59`（`1.029 ns`, 27–29 级）源于 `dispatch_busy_table.sv` 扁平 `|wk_hit`（35 路）与 3 输入 `d0 & d1 & d2` 被综合为 22 级 `V0P5` RVT `AOI21/OAI21` 串链（占 `860 ps`）；
> - 改写为：在每个唤醒通道上预计算 32-bit（INT）/ 24-bit（FP160；原 FP96 为 12-bit）`d12 = d1 & d2`（由早到 `preg` 高位驱动，使每物理寄存器命中降为单级 2 输入 AND `d0 & d12`），并将 35 路 INT（及 26 路 FP）唤醒按真实到达时间显式组织为平衡 4-ary `early / mid / lsu_l2 / alu_late` 归约树（在扇出-1 的叶/中间节点线上标注 `(* dont_touch = "true" *)` 阻止综合器面积回收重新折叠为串行 `AOI21/OAI21` 链），将晚到 6 路 FAST ALU（`wk_hit[7..12]`）拆为两路 3 输入 NOR 置于 `busy_int_d` 末级与门。
> - **12nm 商用工艺真实 DC A/B（`clk=0.667 ns`, `ULVT=0`, 4C 标准 `compile_ultra`, `CHAR_TCL_MISSES=0`）**：`u_core/u_busy_table` 内部延迟由 `860–950 ps`（22–27 级 RVT 串链）压至 **`290 ps`**（9 级 LVT，`-570+ ps`）；整块 `dispatch` WNS `-0.41 → -0.40 ns`（`+10 ps`）、TNS **`-1,906.71 → -1,793.68 ns`（`+113.03 ns`）**、违例路径 `7,107 → 6,930`、Cell Area **`24,513.32 → 24,505.29 µm²`（`-8.04 µm²`）**，DRC `1/1`（≤2 非关键 NIT）。外部端口 0 变化，经 Yosys CEC `w8d_busy_table` 穷举 `PROVED_UNSAT`（`fi_w8d_busy_table` `SAT_CEX`）、`isu_par_dis_eq` 4/4 与整核 `fm_gate 85/85`（`cycle_diffs=0`）验证。

> **2026-12-25 RVA22/23 轻量标量扩展包（`rtl/rva23-light`：`dis_pkg.sv` 新增 `INST_WRS_NTO` / `INST_SFENCE_INVAL`）**：
> - `dis_pkg::inst_type_e` 利用既有 5-bit 编码空闲位新增 `INST_WRS_NTO`（20，映射至 `UOP_ADD`）与 `INST_SFENCE_INVAL`（21，映射至 `UOP_FENCE`），`INST_TYPE_W = 5` 与全部寄存器结构体位宽零变化。

> **2026-12-20 `rtl/w4b-prf-dis-isu`（Wave 4 W4-7：0-cycle 预寄存 `DisBuf` 窄静态译码窗 `head_dec_q[0..7]` + 解耦 `dispatch_src_busy` 的 `cancel_int/fp`）**：
> - **`dispatch_disbuf.sv` 预寄存 `head_dec_q[0..7]`（仅 `dis_dec_t`）**：将 `dispatch_core` 关键控制/分流所需的窄静态译码字段（`dis_dec_t`）在 `t=0` 按 `head_q` 旋转 post-enqueue 缓冲，再由单门 `fire_oh[0..8]` 经 9:1 独热 mux 预寄存为纯 FF `head_dec_q[0..7]`（0 周期变化，SVA 校验有效项与 `buf_q[head_q + i].dec` 恒等），同时宽数据载荷（含晚到 `0.92 ns` `ren2dis_uop_mdp`）保留原 `bank_hi_q`/`head_oh_q` 读出；
> - **`dispatch_core.sv` 解耦 `dispatch_src_busy` 的同拍 `cancel_int/cancel_fp`**：`u_src_busy` 改直读纯 FF `busy_int_q` / `busy_fp_q`（切断 `prf2iss_rf_cancel → isu → iss_awake_cancel_valid → cancel_int → dispatch_src_busy → dis2iss_req_uop` 跨模块长链），`u_busy_table` 仍正常接 `cancel_int/cancel_fp` 于时钟沿回置忙位；同拍入队指令的 cancel 合并由 `isu_iq.sv` 在入队口并行叠加（`enq_cancel1/2/3`），整核严格 0 周期全等。

> **2026-12-15 `rtl/isu-par-sel`（适配 `IQ_MEM` 三拆 `IQ_LD0(20)/IQ_LD1(20)/IQ_STA(24)`：`O(1)` 并行 `ld_rank`-vs-`gap` 转向 + 取消 `AMO.RMW` 2-uop-to-1-IQ 特例）**：
> - `dis_pkg::IQ_NUM` 由 `5` 扩至 `7`（`IQ_INT=0, IQ_LD0=1, IQ_LD1=2, IQ_STA=3, IQ_STD=4, IQ_FP=5, IQ_INT1=6`），全队列入队宽度统一为 `IQ_PORTS = 4`（总 `dis2iss_req` 口数由 `5×8=40` 缩至 `7×4=28`，零冗余死口）；
> - `dispatch_lsu_alloc` 直接导出既有 3-bit 并行 `ld_rank[0..7]` 与 `st_rank[0..7]`（零新增 `ttg_popcount`）；
> - `dispatch_core` 新增 1-bit 平局翻转 `ld_tog_q`（`ld_tog_d = ld_tog_q ^ (^(dis_fire & is_load))`），利用寄存态 `ready_num[IQ_LD0]`（`0..20`）与 `ready_num[IQ_LD1]`（`0..20`）经单份 5-bit 减法器算 `ld_gap_c = min(|rdy_ld1 - rdy_ld0|, 4)`，对全部 8 个 lane 并行一步解析出目标 bank `ld_to_ld1[i]` 与 bank 内秩 `ld_sub_rank[i]`（O(1) 闭式公式，零串行链、零二次 `ttg_popcount`）；`IQ_STA` 直接复用 `st_rank[i]`；
> - `AMO.RMW` 的 `K_LD` 进 `LD0/LD1`、`K_STA` 进 `STA`、`K_STD` 进 `STD`，单队列至多 1 uop，彻底删除 `dispatch_iq_alloc` 的 `is_amo_rmw` 特判与 `dispatch_iq_req` 的 `uop_mem2_lane0` / `first_is_amo_rmw` 旁路。

> **2026-12-13 `rtl/be-opt1`（后端方案 ① 收敛 `cfgA`：16 项分 bank 环形 `DisBuf` + `Zero-Idiom`，12nm 商用工艺 DC 消融剔除 `INT_STEER`）**：
> - **16 项分 bank 环形 `DisBuf`（`dispatch_disbuf.sv` 替代 `dispatch_inst_stage.sv`，深度 `DISBUF_SIZE = 16` 来自 `ttg_cfg_pkg`）**：
>   - `head_q[3:0]` / `tail_q[3:0]` / `cnt_q[4:0]` 环形缓冲，0 额外延迟，出口窗始终左对齐无空洞（`valid_q[i] = (i < cnt_q)`）；预寄存 `ready_q`（`dis2ren_ready = (cnt_q <= 8)`）、`valid_q[7:0]`、`head_oh_q[7:0]`、`bank_hi_q[7:0]`、`tail_hi_q[7:0]`、`tail_k_q[7:0]`，彻底切断 `lsu2dis/isu/rob -> dis_fire -> dis2ren_ready -> ren -> idu` 五模块跨边界反压组合链；
>   - 8 bank × 2 项存储结构：入队按 `ren_valid` 前缀秩与纯 FF `tail_k_q[b]` 做 8 份共享 8:1 独热选择 + 半区 WE（规避 16×8:1 写 mux 与整体移位紧缩）；出队按纯 FF `bank_hi_q[b]`（8×2:1 半区选）+ `head_oh_q`（8×8:1 桶形旋转）输出 `head_inst[0..7]`（12nm 商用工艺 实测读窗仅 70 ps）；
>   - 利用左对齐无空洞不变式简化下游：`dispatch_core` 的 `rob_idx[i]` 改为常量偏移 `rob_enq_idx + i`（省去 7 份 `rob_rank` `ttg_popcount`），`dispatch_iq_req` 队头 `AMO.RMW` 恒为 lane 0（省去 `ttg_first_set` 与 8:1 `u_mux_amo2`），`dispatch_fire_ctl` 的 `serialize_block` 对 `i > 0` 简化为恒阻塞；`kill = rob_flush | dec_mispred` 同步清零 `DisBuf`；SVA 守护 `disbuf_cnt <= rob_free`（`RenLog` 容量守恒）与环形指针一致性；长滞留指令源忙位每拍直读动态更新的 `busy_table | cancel` + 组内 `0..i-1` RAW，无需在缓冲内回写刷新。
> - **12nm 商用工艺 DC 消融结论（剔除 `INT_STEER` 退回 `cfgA`）**：实测 2×4 并行推测前缀 `dispatch_int_steer`（`--fast --cores 8`，`CHAR_TCL_MISSES=0`）仍消耗 `0.60 ns`（30 级逻辑，将 `dispatch` WNS 从 `−0.71 ns` 拖慢至 `−0.77 ns`），而其相对 `cfgA` 仅提供 `+0.02%` SPEC06 INT IPC（`2.3590` vs `2.3595`）。按 G2 评审与关键路径红线剔除 `INT_STEER`，保留 2 门零串行 XOR 奇偶平衡分流（`br_tog_q ^ br_par / int_par`），同时实现 `isu/` 零改动。

> **2026-12-13 `rtl/dis-0cyc`（纯 0-cycle 提频与瘦身：`OPT-D1b` + `OPT-D2` + `OPT-D3b` + `OPT-D4`）**：
> - **`OPT-D1b`（剥离 LSU 请求数据 `fire`/授权耦合 + 缩 `6 LD / 4 ST`）**：`dispatch_lsu_alloc` 用精确位宽 3-bit `ttg_popcount` 计算 `ld_rank`/`st_rank`，生成纯寄存前向独热选择 `ld_owner_raw[0..5]` / `st_owner_raw[0..3]` 与 6 路独热 `ldq_idx` mux；`dispatch_lsu_req` 仅用 `fire` 门控 `st_req[0..3]` / `ld_req[0..5]`（`st_req[4..7]`、`ld_req[6..7]` 恒 0，顶层端口签名不变），所有数据载荷（`mdp / pc / rob_idx / rob_flag`）纯由 `owner_raw` 选通，`ld_idx[0..5]` 直通 `ldq_alloc_idx[0..5]`（消除 8:1 mux 与 `fire`/`ldq_free` 对 `lp_mdp` 的延迟耦合）；删除未读死线 `st_func3` / `st_stq_flag`。
> - **`OPT-D2`（静态译码前移寄存 + 1-bit `iq_alloc` + 22 口 `iq_req` 消 39 份 `u_mux2`）**：
>   - `dis_pkg::dis_dec_t` 在 `dispatch_inst_stage` 写入前利用 `ren2dis_uop` 的早到静态字段（`0.05–0.10 ns`：`itype / func7 / fp_cls / me_elim / dest_en / dest_areg / dest_fp / csr_idx`）一次性预译并寄存 `cls / is_csr_like / is_wfi / is_amo_rmw / is_amo_swap / is_amo_lr / has_int / is_int_steer / int_fixed_q0 / int_fixed_q1 / dest_written / busy_set_en / fs_need / int_op / br_op / fp_op / expect_mask`；
>   - 利用 `AMO.RMW` 严格队头独占不变量（任何 `fire` 的 `AMO.RMW` 必为组内首条有效指令且阻塞所有后续 lane），将 `dispatch_iq_alloc` 由 2-bit 串行前缀和重构为 1-bit 并行 3-bit `ttg_popcount`（`AMO.RMW` 仅检 `ready_num[IQ_MEM] >= 2`）；
>   - `dispatch_iq_req` 裁剪为 5 队列真实入队宽度 `EW = {4, 6, 4, 4, 4}`（40→22 活跃口，高口绑 0 保持顶层端口不变），彻底删除全部 40 份 `u_mux2` 与 39 份 2:1 mux，仅在 `IQ_MEM` Port 1 由 `ttg_first_set(inst_valid)` 检出队头 `AMO.RMW` 时复用单份 `u_mux_amo2` 输出其 `K_STA` uop。
> - **`OPT-D3b`（`dispatch` 内部 `busy_table` / `src_busy` INT/FP 分域，零触碰 `isu/`）**：`dispatch_busy_table` 拆分为 `busy_int_q[256]`（8-bit `3+3+2` 预译码，35 路唤醒，其中 MUL/DIV/ALU 9 路省去域检查）与 `busy_fp_q[96]`（7-bit `3+2+2` 预译码，仅 26 路唤醒，剔除 9 路纯 INT 通道）；`cancel_v` 拆分为 `cancel_int[256]`（4 LSU + 6 ALU）与 `cancel_fp[96]`（仅 4 路早到 LSU cancel，彻底隔离 `0.64 ns` `iss_awake_cancel`）；`dispatch_src_busy` 按域分别查 `256:1` / `96:1`（`src3` 仅查 `96:1` 并仅比 FP 写目的）。
> - **`OPT-D4`（删冗余 `rob_fit` + 并行 `rob_idx` + 清理死字段与过期注释）**：因 `RenLog` 深度 256 严格保证 `$countones(inst_valid) <= rob_free`，移除 `dispatch_fire_ctl` 中 8 级串行 `rob_fit`（加 SVA 守护）；`dispatch_core` 的 `rob_idx` 改用并行 `ttg_popcount`；`dis_inst_t` 删除未读 `is_rvc` 并将 `diag_val` 缩至 32-bit（出口零扩展至 64-bit 保持端口签名不变，加 SVA 校验高 32 位恒 0）；新增模块级 0-cycle 等价测试 `tests/dis_0cyc_eq/`（含故障注入）。

> **2026-12-10 `rtl/prf-p2a`（删 `IQ_BR`、单 uop `JAL/JALR`、1-FF 零串行平衡派发）**：
> - 删除 `IQ_BR`（`IQ_NUM: 6 → 5`，`IQ_INT=0, IQ_MEM=1, IQ_STD=2, IQ_FP=3, IQ_INT1=4`）；`issue_port_cap` 将 `OP_MASK_BR` 并入 Port 4/5（`ISSUE_WIDTH: 18 → 16`）；
> - `JAL`/`JALR` 改为单 uop（`dis_classify` 对 `JAL`/`JALR` 置 `to_int=0, to_br=1`；`dispatch_decompose` 直接发 `K_BR` 的 `UOP_JUMP` 并保留 `dest_en`，删除 `K_INT` 侧的 `pc+4` 拆分 uop 与 `is_rvc` 立即数覆盖）；`K_BR` 完成组改为 `CPLT_G0`（随 Port 4/5 ALU 通道完成，不再有独立 `ROB_WB_BR`）；
> - `dispatch_core` 新增 1-bit 翻转寄存器 `br_tog_q`：并行前缀 XOR 奇偶（零串行链）将 `K_BR` 轮流派往 `br_tog_q ^ br_par[i]`、可转向 `K_INT`（非 `CSR`/`DIV`/`I2F`）反相轮流派往 `(~br_tog_q) ^ int_par[i]`，保证任意 8 条混合指令单簇不超过 4 条（永不触碰 `IQ_INT_ENQ_WIDTH = 4` 瓶颈）；时钟沿仅按实际 `dis_fire` 的奇偶翻转 `br_tog_q <= br_tog_q ^ ((^(dis_fire & lane_is_br)) | (^(dis_fire & lane_is_int_steer)))`。

> **2026-11-28 `rtl/iss-rr`（Wall #2 + Wall #5）**：
> - `dis_pkg::NUM_LSU_WAKE` 扩至 `3 * LSU_LDU_COUNT + 2 = 14` 路，并新增 `iss_awake_cancel[ALU_NUM]`（6 路 1 周期 ALU 孙代取消）与 `lsu2iss_cancel[4]` 共同并入 `cancel_v` 恢复忙表；
> - **Wall #5（0 周期变化）**：`dispatch_iq_alloc` 直接导出未截断前向占用位置 `used_pos[NUM_SLOTS][IQ_NUM]`（防止 `IQ_MEM` 多条 AMO 绕回冲突），`dispatch_iq_req` 据此仅用 `inst_valid` 与 `used_pos` 选择 `req_uop`，将 `dis_fire` 从 8:1 数据选择器树剥离，仅用于门控 `req_valid`；同时移除冗余 `dispatch_wake_match`，`dispatch_src_busy` 仅读取 `busy_table | cancel_v` 与组内 RAW（同拍唤醒由 `dispatch_busy_table` 为滞留/下拍指令清忙位、由 `isu_iq` 在入队口叠加至已分派 uop，消除 LSU/EXU 唤醒经 Dispatch 再绕回 IQ 入队的跨模块组合长链）。

## 1. 职责

分派：重命名之后、进发射队列之前的一级寄存器。每拍对这一级里的 8 条指令（每条占一个 lane）做：

1. 分配资源：每条指令的 ROB 位置（`rob_idx`、`rob_flag`）、load 的 LDQ 项、load / store 的 STQ 位置；
2. 拆成微操作（uop）：一条指令拆成最多每种一个的 uop，种类 `K_INT / K_LD / K_STA / K_STD / K_BR / K_FP`（例：store 拆成 STA 和 STD，JAL / JALR 单 uop 走 `K_BR`，AMO 读改写拆成 LD、STA、STD）；
3. 把 uop 映射到 7 个物理发射队列（`IQ_INT0`、`IQ_LD0`、`IQ_LD1`、`IQ_STA`、`IQ_STD`、`IQ_FP`、`IQ_INT1`），对 load 用 O(1) `ld_rank`-vs-`gap` 算法在 `LD0`/`LD1` 间做容量平衡分流，按各队列的剩余空间和入队宽度（`4`）决定整条指令能否放下；
4. 算源寄存器的"还在等"位（`src*_busy`）：查忙表、叠加本拍的唤醒、本组里比自己老的指令写了同一个物理寄存器的也算在等；
5. 决定哪些 lane 本拍分派（`dis_fire`），并把 ROB 入队、发射队列入队（`dis2iss`）、LSU 的 LDQ / STQ 分配（`dis2lsu`）、对重命名的反压（`dis2ren.ready`）同时发出。

模型对应一个调度单元 `back.dis`，内部两个阶段：`comb_alloc`（资源分配，输入 LSU 和 ROB 的状态）和 `comb_dispatch`（拆分、busy、fire、请求）。RTL 的子模块边界是为综合划的，模型里没有对应的类。

## 2. 配置（`ttg_cfg_pkg` / `dis_pkg`，现行默认）

| 项 | 值 | 常量 |
| --- | --- | --- |
| lane 数 | 8 | `DECODE_WIDTH`（`dis_pkg::NUM_SLOTS`） |
| 发射队列 | 7 个：INT0 = 0、LD0 = 1、LD1 = 2、STA = 3、STD = 4、FP = 5、INT1 = 6 | `dis_pkg::IQ_NUM = 7`，`IQ_INT/IQ_LD0/IQ_LD1/IQ_STA/IQ_STD/IQ_FP/IQ_INT1` |
| 每队列请求口数 | 4（全队列统一活跃，零死口） | `dis_pkg::IQ_PORTS = 4` |
| uop 种类 | 6 | `dis_pkg::K_NUM`：`K_INT/K_LD/K_STA/K_STD/K_BR/K_FP` |
| STQ / LDQ 分配口 | 各 8 | `MAX_STQ_DISPATCH_WIDTH`、`MAX_LDQ_DISPATCH_WIDTH` |
| STQ / LDQ 项数 | 各 64 | `STQ_SIZE`、`LDQ_SIZE` |
| 忙表 | 416 位（每个物理寄存器标号一位；整数 0..255，FP 从 256 起共 160 项） | `TAG_NUM = 416`（`PRF_NUM + FPRF_NUM`）、`FP_TAG_BASE = 256` |
| 唤醒通道数 | `3*LSU_LDU_COUNT + 2 = 14` 路 LSU 唤醒（L1 推测 4 + L3 直发 4 + L2b STLF/L2a fallback 4 + WBP `64→2` one-hot 2）；加上 `iss_awake`（`MAX_WAKEUP_PORTS`）与 6 路 `iss_awake_cancel` 共同组成唤醒/取消输入 | `dis_pkg::NUM_LSU_WAKE = 3 * LSU_LDU_COUNT + 2`，`NUM_WAKE = MAX_WAKEUP_PORTS + NUM_LSU_WAKE` |
| 完成组 | G0 = INT / BR / LD / FP，G1 = STA，G2 = STD | `dis_pkg::CPLT_G0/1/2` |

uop 种类到队列的映射（`dispatch_core.sv` 里的 `has_iq`；模型 `route_iq`，`include/util.h`）：

| uop 种类 | 去哪个队列 |
| --- | --- |
| `K_INT` | `UOP_CSR` / `UOP_DIV` 固定进 INT0；`UOP_I2F` 固定进 INT1；其余可转向 INT 按 `(~br_tog_q) ^ int_par[i]` 交替平衡派往 INT0 / INT1 |
| `K_BR` | `BR` / `JAL` / `JALR`（单 uop）按 `br_tog_q ^ br_par[i]` 交替平衡派往 INT0 / INT1 |
| `K_LD` | 经 `rdy_ld0`/`rdy_ld1`（`0..20`）与 `ld_tog_q` 的 O(1) `ld_rank`-vs-`gap` 平衡转向派往 `IQ_LD0` 或 `IQ_LD1` |
| `K_STA` | 固定进 `IQ_STA`（复用 `st_rank`，AMO 读改写的 LD 与 STA 分属不同物理队列） |
| `K_STD` | STD 队列 |
| `K_FP` | FP 队列（FMA、FDIV、FMISC） |

被消除的 move（`me_elim`，见 ren.md）一个 uop 也没有，它不进任何队列，在 ROB 里的完成组要求为空（`expect_mask = 0`），分派时就算完成。

## 3. 接口

信号组按模型的 `in` / `out` 命名；顶层 `dispatch.sv` 只做平铺端口和结构体互转。

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `ren2dis_valid[8]`、`ren2dis_uop_*[8]` | 重命名后的指令（含 `dest_preg`、`src*_preg`、`old_dest_preg`、`me_elim`、FP 标志…）；`is_rvc`、`mdp`（等待表下标）**不是**重命名送来的，见下 |
| 入 | `rob2dis_{ready, empty, stall, enq_idx, free, rob_flag}` | ROB 的状态：不满、空、队头 8 槽里有冲刷类、尾部位置、空闲项数、环绕标志 |
| 入 | `iss2dis_ready_num[IQ_NUM]` | 寄存态空闲数：`INT0/STD/FP/INT1` 为 `0..4`，`LD0/LD1/STA` 为完整 `0..20`/`0..20`/`0..24`（见 isu.md） |
| 入 | `lsu2dis_{stq_tail, stq_tail_flag, stq_free, ldq_free, ldq_alloc_idx[8]}` | LSU 的 STQ 尾、空闲数、LDQ 空闲项的编号 |
| 入 | `prf_awake_*`、`iss_awake_*`、`iss_awake_cancel_*`、`lsu2iss_wake_*`、`lsu2iss_cancel_*` | 唤醒（`MAX_WAKEUP_PORTS` + `NUM_LSU_WAKE=14` 路：L1 推测 4 + L3 直发 4 + L2b STLF/L2a fallback 4 + WBP `64→2` 2）；取消输入含 `lsu2iss_cancel`（4 路 L1 取消）与 `iss_awake_cancel`（6 路 ALU 孙代取消） |
| 入 | `rob_bcast_flush`、`dec_bcast_mispred` | 全局冲刷（`FLUSH_REG` 后晚一拍，docs/FLUSH_REG.md）、误预测 |
| 出 | `dis2ren_ready` | 重命名可以送下一组 |
| 出 | `dis2rob_dis_fire[8]`、`dis2rob_uop_*[8]` | 本拍分派的 lane 和写进 ROB 的字段（含 `rob_idx`、`expect_mask`、`fs_need`） |
| 出 | `dis2iss_req_valid[IQ_NUM*IQ_PORTS-1:0]` / `dis2iss_req_uop[IQ_NUM*IQ_PORTS*DIS_ISS_UOP_W-1:0]` | 7 个物理队列各 4 个活跃请求口（28 口 1D packed 扁平向量） |
| 出 | `dis2lsu_*`、`dis2lsu_ldq_*` | LSU 的 STQ / LDQ 分配请求（store 带 `alloc_req`、`rob_idx / rob_flag`、`stq_mdp`；load 带 `ldq_alloc_req`、`ldq_idx`、`rob_idx / rob_flag`、`mdp`、`pc`） |
| 出 | `pmu_slot_valid[8]` | PMU：这一级每个 lane 是否有指令 |

`is_rvc` 和 `mdp`：RTL 的 `back_top` 把重命名送出的 `ftq_idx / ftq_offset` 接到 `ftq_ibuf` 的 `ftq_dis_req_*` 读口，读回 `is_rvc`、`mdp` 和 `pc`（load/store 的 PC 哈希，`LSU_MDP_BITS = 9`），再接进 `ren2dis_uop_is_rvc / _mdp / _pc`。模型里这两项随指令一路带过来。

## 4. 结构

```
 ren2dis ─► dispatch_disbuf（16 项分 bank 环形缓冲，纯 FF dis2ren_ready = cnt_q<=8）
              │
              ├─► dispatch_lsu_alloc  : load / store 的 LDQ / STQ 项和请求口（按序秩）
              ├─ rob_idx = 尾 + 常量 i（出口窗左对齐无空洞）
              ├─► dispatch_src_busy   : busy_table | cancel_v + 组内 RAW ─► busy1/2/3
              ├─► dispatch_decompose × 8 : 一条指令 ─► 每种 uop 一个 + expect_mask
              ├─► dispatch_iq_alloc   : 每队列的请求口号、整条指令是否放得下（fit）
              ├─► dispatch_fire_ctl   : dis_fire（顺序发射与串行化）
              ├─► dispatch_iq_req     : 按口号把 uop 送到队列的请求口（只送已 fire 的）
              ├─► dispatch_lsu_req    : 已 fire 的 load / store 向 LSU 发请求
              └─► dispatch_busy_table : 忙表（置位：fire 的目的寄存器；清除：唤醒）
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `dis_pkg.sv` | 345 | 队列号、uop 种类；`InstType` / `UopType` 编码与位宽、`issue_port_cap`、`FPC_*`；预译码 `dis_dec_t` / `dis_predecode`、指令 / uop 结构体 |
| `dispatch.sv` | 255 | 顶层：端口适配（含 `dis2lsu_stq_mdp`）、入队前 `dis_predecode`、INT/FP 分域唤醒与取消向量 |
| `dispatch_core.sv` | 320 | 连接子块；常量偏移 `rob_idx`；`br_tog_q` 更新；`DisBuf`/容量/域不变式 SVA |
| `dispatch_disbuf.sv` | 175 | 16 项 8-bank×2 环形分派缓冲（纯 FF `dis2ren_ready`/`valid_q`/`head_oh_q`/`bank_hi_q`/`tail_k_q`，稀疏入队压紧 + 左对齐出队读窗） |
| `dispatch_decompose.sv` | 75 | 复用 `dis_dec_t` 将一条指令拆成 uop |
| `dispatch_lsu_alloc.sv` | 91 | LDQ / STQ 分配与前向独热口选择 |
| `dispatch_src_busy.sv` | 67 | INT/FP 分域 busy 位计算（`busy_table | cancel` + 组内 RAW） |
| `dispatch_busy_table.sv` | 163 | INT(256) / FP(160) 分域忙表（3 路因子化预译码：`3+3+2`） |
| `dispatch_iq_alloc.sv`、`dispatch_iq_req.sv` | 62、75 | 5 队列 1-bit 并行请求口号与 `fit`；22 活跃口数据选择（队头 `AMO.RMW` 直取 lane 0） |
| `dispatch_fire_ctl.sv` | 50 | 哪些 lane 分派（`dis_fire`） |
| `dispatch_lsu_req.sv` | 85 | 发给 LSU 的 4 ST / 6 LD 分配请求 |

状态：`dispatch_disbuf` 的 `buf_q[16]`（`dis_inst_t`）、`head_q[3:0]`、`tail_q[3:0]`、`cnt_q[4:0]` 与预寄存 `ready_q`/`valid_q`/`head_oh_q`/`bank_hi_q`/`tail_hi_q`/`tail_k_q`；忙表 `busy_int_q[256]` / `busy_fp_q[160]`；1-bit 分支/整数平局翻转 `br_tog_q` 与 1-bit load bank 平局翻转 `ld_tog_q`。其余都是组合逻辑。

输入环形缓冲 `dispatch_disbuf`：`ready_q = (cnt_q <= 8)` 为纯 FF 信号，允许每拍接纳至多 8 条稀疏 `ren2dis` 指令压紧写入 `tail_q..` 并同时从 `head_q` 连续弹走 `popcount(dis_fire)` 条；未 fire 指令留在环内且每拍动态查询 `busy_table | cancel` 刷新源忙位；`kill = rob_flush | dec_mispred` 清零指针与计数。

## 5. 一拍内的数据流

### 5.1 资源分配（`comb_alloc`）

- `rob_idx = rob2dis_enq_idx + 本 lane 前面的有效 lane 数`，`rob_flag = rob_flag ^ 进位`。有效 lane 指寄存器里有指令的（不看能不能 fire，与模型的 `rob_k++` 一致）；
- store：`stq_idx = stq_tail + 前面的 store 类 lane 数`；load 记下"它前面最后一个 store"的 STQ 位置（用于判断 store→load 顺序），也是 `stq_tail + 前面的 store 数`；
- load：取 LSU 给的第 k 个空闲 LDQ 项（k = 前面的 load 类 lane 数）；store 和 load 能不能分到，只比 `秩 < 空闲数`（`stq_free`、`ldq_free`）；
- load 类 = LOAD 和 AMO.LR（`AMO.RMW` 不再分 LDQ）；store 类 = STORE 和除 LR 外的 AMO。

### 5.2 busy 位

`busy = en & ((忙表[preg]) | 本组里比我老的有效 lane 写了同一个 preg)`；"写了寄存器"指 `dest_en` 且（目的寄存器不是 x0 或是 FP 寄存器），并且不是被消除的 move（它没有自己的寄存器）。忙表在读口上先和 `cancel_v` 相或（推测唤醒被取消的寄存器重新变忙）；同拍唤醒不在此重复做 CAM，而是在 `isu_iq` 入队侧 `enq_wait` 与 `dispatch_busy_table` 中叠加。

### 5.3 拆分与入队

- 每个 lane 用 `dispatch_decompose`（复用 `dispatch_disbuf` 预寄存的静态译码 `dis_dec_t`）得到它每种 uop 和 `expect_mask`；STORE：STA 只用 src1，STD 只用 src2；AMO：LR 仅 `K_LD`；SC 与 `AMO.RMW` 均拆为 2-uop `K_STA + K_STD`（`K_STA` 保留 `base.dest_en` 写入 STQ `dest_preg`，`K_STD` 仅传原始 `src2` 且 `src1_en = 0`、`dest_en = 0`）；JAL / JALR 为单 uop `K_BR`（`UOP_JUMP`），保留 `dest_en` 写回链接值；
- `expect_mask`：有 INT / BR / LD / FP uop 则含 G0，有 STA 则含 G1，有 STD 则含 G2；所有非 LR 的 AMO（SC 与 RMW）固定为 `G0 | G2`（`G0` 由 `lp_wb` SC/AMO load WB 完成，`G2` 由 STD 完成）；
- `dispatch_iq_alloc`：7 个物理队列每条指令向单个队列至多发送 1 个 uop（彻底消除 `AMO.RMW` 双 uop 特判）；`IQ_INT`/`IQ_INT1`/`IQ_FP` 用 1-bit 并行 3-bit `ttg_popcount` 算秩，`IQ_LD0`/`IQ_LD1` 直接消费 `dispatch_core` 的 O(1) 闭式 `ld_sub_rank`，`IQ_STA`/`IQ_STD` 直接复用 `dispatch_lsu_alloc` 的 `st_rank`；各队列按 `rank < min(ready_num[q], EW_Q)`（`EW_Q = 4`）并行判 `fit`；
- `dispatch_iq_req`：7 队列 × 4 活跃口 = 28 个口（零死口、零 `AMO.RMW` 特例旁路），`req_uop` 仅用 `inst_valid` 与 `used_pos` 选通、`fire` 仅门控 `req_valid`。

### 5.4 fire

lane i 可以分派的条件（`dispatch_fire_ctl`）：寄存器里有指令、LSU 项够（`lsu_ok`）、队列放得下（`fit`）、ROB 不满（`rob_ready`）、没有全局冲刷（`rob_flush | dec_mispred | rob2dis_stall`）、不被串行化挡住（因 `RenLog` 深度 256 严格保证 `$countones(inst_valid) <= rob_free`，冗余的 8 级串行 `rob_fit` 已移除并由 SVA 守护）。**串行化**：CSR 类（CSR、MRET、ECALL、EBREAK）和 AMO 要求 ROB 为空且前面没有有效 lane（它们独占）。此外前面任何一个有效 lane 没能 fire 就挡住所有更年轻的 lane（顺序分派）；AMO 或 WFI 一旦 fire，它之后的 lane 本拍也不能 fire。`dis2ren_ready` = 没有任何 lane 构成"停止点"（没能 fire 的有效 lane，或 AMO / WFI）。

### 5.5 忙表

`busy_d = 本拍 fire 的目的寄存器置位 | ((busy | cancel_v) & ~本拍所有唤醒)`：置位优先于清除（模型先清后置）。被消除的 move 的目的寄存器不置位。

## 6. 关键路径与深度

单模块综合深度 **56 层**（dispatch；2026-11-18；`scripts/synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`，生成门代理，不是时序）。综合报告给出的最长路径：从 `\u_core.u_inst_stage.inst_q [1863]` 到 `\u_core.u_busy_table.busy_q [222]`。

从代码读出的长组合链（未综合验证）：

| 链 | 经过 |
| --- | --- |
| 分派判决 | 唤醒比较（24 个源 × `NUM_WAKE = 35` 路）→ busy 位 →（busy 只进队列数据，不进 fire）；fire 本身：`lsu_ok`（秩 < 空闲数，`ttg_popcount` 秩）、`fit`（每 lane 对 6 个队列各自前缀数 + 比较）、`rob_fit`（前缀数 + 比较）→ `fire_ideal` → 与"前面有 lane 不能 fire"的或 → `dis_fire` |
| fire 之后 | `dis_fire` → ① `dispatch_iq_req`（每个请求口 8 选 1 的 uop 选择，两套：第一个 uop 和 AMO 的第二个）→ `dis2iss`；② `dispatch_lsu_req` → `dis2lsu`；③ 忙表置位 → 次态；④ `dis2ren_ready`（再进重命名的 fire 和 IDU 的 fire 链）→ 各级输入寄存器的 `ready ? new : held` |
| 分配 | `rob2dis_enq_idx` 加有效 lane 秩 → `rob_idx`；经 busy / `dis2iss` 的 uop 字段送到队列入队（isu 入队再叠加本拍唤醒） |

已经做过的降深度改动：`64a908e` load 授予只看空闲数（`ldq_free`），选择器的串行链只产生下标；STQ 指针在冲刷 / 误预测那一拍用寄存的计数和 `br_mask`（该拍不分配），lane 之前的请求数用 popcount。`fire` 本身写成并行形式（"没有停止点则前面的有效 lane 都已 fire"，`dispatch_fire_ctl.sv` 注释），不是模型里的串行标志。

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- `dbg`、`ROBTR` / `DISTR` 调试输出、`Assert`、PMU 的 `iq_blk` / `fit_` / `pmu_slots`（RTL 只输出 `pmu_slot_valid`）；
- 模型里 uop 在 `uop_pool` 里单独占一项（`make_dis_iss_uop` 分配 `id`），RTL 里 uop 是直接带字段的结构体；
- 模型 `comb_alloc` 对"load 超过内存队列入队宽度"单独检查，RTL 由 `fit` 的 `used + cnt <= ready_num`（已含入队宽度上限）一并处理；
- 忙表的唤醒通道数两边相同：模型 `WAKE_CH_ALL = MAX_WAKEUP_PORTS + LSU_EARLY_WAKE_PORTS = 21 + 14`（`back-end/include/IO.h`），RTL `dis_pkg::NUM_WAKE = MAX_WAKEUP_PORTS + NUM_LSU_WAKE = 35`（`iss_awake` 21 路 + `lsu2iss_wake` 14 路；PRF 的 load 唤醒已经包含在 `iss_awake` 里，不再另接）。

已发现、未改动的点：

- 上一条的重复唤醒口（4 路）可以去掉；
- `dispatch_lsu_alloc` 授予 LDQ 项只看 `ldq_free`（没有 `ldq_alloc_valid` 输入），模型里是 `lsu.ldq_alloc_valid[loads]` 参与判断；两者在现行 LSU 下等价，但 RTL 没有检查；
- `dispatch.sv` 里 `rob2dis_enq_idx` 的注释写"4 位行指针"，是已删除的行式 ROB 的说法，现在它是 7 位的尾位置；
- `dis_pkg` 里 `UOP_TYPE_W` 的注释写"18 个 UopType 值"，`uop_op_e` 实际有 21 个值（宽度同为 5 位）。

RTL 与模型保持一致的细节（读模型时容易误判）：

- 一个 lane 的 uop 放不下任何一个队列，整条指令都不分派，不会只放一半；
- 只有 fire 的 lane 才占请求口，所以没有"撤回"；
- 没有 fire 的 lane 保留在寄存器里，busy 位用本拍唤醒刷新；
- INT0 / INT1 队列的选择由 1-bit `br_tog_q` 与组内并行前缀 XOR 奇偶 `br_par` / `int_par` 决定（`CSR` / `DIV` 固定 INT0，`I2F` 固定 INT1），非 `rob_idx` 奇偶。

**未核对（继承自旧文档）**：无（旧文档的内容全部没有采用）。

## 8. 验证

- **门禁**：`scripts/fm_gate.sh` 78 个程序（含 `directed/memspec_storeset`，`SOC_FM=1 SOC_SVA=1` 与随机上电 `SOC_XINIT_UNIQUE=1 RAND_INIT=42` 均 78/78 PASS，0 周期差）、`soc_gate.sh` 11/11 PASS、Linux 26/26 窗（132.60M 指令）PT/UP 100% 全等（2026-12-01，`rtl/store-set`）。
- **12nm 商用工艺 Tier 1 PPA**：`dispatch` WNS `−0.72 ns` / 35 级 / `26,165 µm²` / `2,296` FF（`PT_LINK_STATUS=1`）。
- **PMU**：`scripts/pmu_parity.sh`（一级事件含 `SLOT_FIRE`、`SLOT_KILL`）；本模块只输出 `pmu_slot_valid`。
- **Lint**：`scripts/lint_chip.sh` 0 告警。
- **没有模块级的独立测试**：旧体系（`spec/` 的 trace 回放和变异检查）已退役。**待补**：给 `dispatch_decompose`（对照模型 `decompose_inst`）和 `dispatch_iq_alloc` / `dispatch_fire_ctl`（对照模型的串行 `comb_dispatch`）各补一个新旧并排的随机测试；目前正确性靠整核周期逐拍相等和 Linux 启动。

## 9. 参数与开关速查

`DECODE_WIDTH`、`MAX_IQ_DISPATCH_WIDTH`、`MAX_STQ_DISPATCH_WIDTH`、`MAX_LDQ_DISPATCH_WIDTH`、`STQ_SIZE`、`LDQ_SIZE`、`TAG_NUM`、`FPRF_NUM`（F/D 总是有）、`LSU_MDP_BITS`（`mdp`）。取消向量 `cancel_v` 总是生成（原 `LP_L2[3]` 条件已随 `LP_L2` 删除）。`ttg_cfg_pkg.sv` 由 `make cfg`（`harness/tools/gen_cfg_pkg.py`，从 trace-model `include/config.h`）生成，不手改。

## 10. 变更记录

- 2026-12-26（`rtl/lp-amo`，Candidate 2）：`AMO.RMW` 由 3-uop `LD+STA+STD` 精简为 2-uop `STA+STD`（`MAX_UOPS_PER_INST=2`、`AREG_IDX_WIDTH=5`）；`dis_pkg` 删 `is_amo_swap`/`std_clr_src1`，`AMO.RMW` 不再分 LDQ 且 `expect_mask = G0 | G2`；`dispatch_decompose` 彻底删除 `K_STD` `src1` 覆写与 `is_atomic` 传递；`dispatch_core`/`dispatch` 新增 lane-0 标量 `dis2lsu_amo_rmw` / `dis2lsu_amo_op` 送往 LSU `lp_amo`。
- 2026-12-26（`rtl/fp160-banked`，EXP-121 `FPRF=160`）：`FPRF_NUM = 160` / `TAG_NUM = 416` / `FP_IDX_W = 8` 自动扩容 `busy_fp_q[160]` 与 `FP_PAD_N = 256`；`dispatch_busy_table.sv` 将 FP 三路因子化预译码调整为均衡 `FW0=3, FW1=3, FW2=2`（`8+8+3`），`PRF_IDX_WIDTH = 9`（bit `[8]` 域判）不变。

- 2026-12-25（`rtl/isa-tier1`，ISA Tier-1 合规加固）：`dispatch.sv` 新增 0 级纯 FF 输入 `csr2rob_fs_off`（来自 `u_csr`，因任何改写 `mstatus.FS` 的 `INST_CSR` 均独占发射并在提交时全局冲刷，进入 DisBuf 的非冲刷指令必见精确已提交 `FS`）。当 `csr2rob_fs_off == 1` 且遇到 FP load/store（`flw/fld/fsw/fsd` 含展开后的 `c.fld/c.fsd/c.fldsp/c.fsdsp`）时，在入 DisBuf 前直接转为 `INST_NOP` + `illegal_inst = 1`（零 LDQ/STQ 分配、零 DTLB/DCache/MMIO 访存，保证 `cause=2` 严格优先于非对齐与页错误；RVC 16-bit 原始编码恢复由 ROB 队头标量 `rob_trap_ctrl` 配合 `ftq_rob_pc_resp_is_rvc` 统一完成，零新增 FF，`dispatch_core` 关键路径零变化）。
- 2026-12-20（`rtl/w5b-be-prf-dis-isu-ren`，Wave 5 `W5-B`：`W5-6`，纯 0-cycle）：① `dispatch_disbuf.sv` 切断 `we_lo`/`we_hi`（含晚到 `ren_valid`）对已占槽 `head_dec_q` 的耦合：以纯 FF `buf_win_dec[m] = buf_q[head_q + m].dec` 供 `m < cnt_q`，仅空尾槽 `m >= cnt_q` 选取经 `enq_rank` 压缩的 `tail_dec[m - cnt_q]`；并将扇出 ~232 的 `fire_oh` 9:1 mux 替换为基于单调前缀 `fire[0..7]` 的 3 级平衡 `MUX2` 树（`fire[7]` 仅在叶级 1 个 `MUX2` 进入）；② `dispatch_core.sv` 利用 `inst_valid` 严格左对齐不变量，将 `br_par`/`int_par`、`u_lsu_alloc` 与 `u_iq_alloc` 的前缀输入与 `valid_q` 解耦（仅在 `dispatch_fire_ctl` 与发射/提交掩码门控 `valid_q`），消除 `valid_q[0] → XOR/popcount → dis_fire[7]` 链；所有外部端口不变，0 周期变化。12nm 商用工艺 Tier 2c DC（`ULVT=0`，`dispatch_char.tcl`，`CHAR_TCL_MISSES=0`，对比 `dispatch_v3 @ 8a90296`）：WNS `−0.52 → −0.48 ns`（`+40 ps`，新关键路径为 `iss_awake_wake_preg[18][7] → busy_int_q[230]`）、r2r `−0.44 → −0.42 ns`（`+20 ps`，原 `valid_q[0] → head_dec_q[0][fs_need]` 路径消失）、TNS `−2,318.64 → −2,298.68 ns`（`−20.0 ns`）、面积 `24,793.15 → 25,065.94 µm²`（`+1.10%`，`4,462` FF 持平）、DRC `0/0`；`eq_dis` 100k 随机 + `fi_tail_dec` 注入通过，`lint` 0、`fm_gate` 78/78（0 周期差）。
- 2026-12-15（`rtl/isu-par-sel`，对齐 `trace-model exp/isu-mem-g2 @ 82a3e9b`）：适配 `IQ_MEM` 拆分为 `IQ_LD0(20) + IQ_LD1(20) + IQ_STA(24)`（`IQ_NUM=7`，统一 `IQ_PORTS=4`、28 活跃口）；`dispatch_lsu_alloc` 导出 `ld_rank`/`st_rank`，同时将 `ldq_free`/`stq_free` 预译码为 `ld_ge[0..LDQ_ACTIVE]` / `st_ge[0..STQ_ACTIVE]`（显式截断 7+/5+ 拍内 load/store 超过 `LDQ_ACTIVE=6`/`STQ_ACTIVE=4`）并输出前缀使能 `ld_pfx_ok`/`st_pfx_ok` 旁路 `dispatch_fire_ctl` 的 `stop_here` 串行链；`dispatch_core` 新增 `ld_tog_q` 与 O(1) 并行 `ld_rank`-vs-`gap` 转向及闭式 `ld_sub_rank` 计算，消除 `dispatch_iq_alloc` / `dispatch_iq_req` 中全部 `AMO.RMW` 特例与 12 路死口。文档已核对：`dispatch.md`。

- 2026-12-01（`rtl/store-set`，EXP-077）：`dispatch_lsu_req` / `dispatch_core` / `dispatch` 新增 store 侧 9-bit `dis2lsu_stq_mdp[DECODE_WIDTH]` 透传至 LSU（`LSU_MDP_BITS=9`），零 `isu` 改动；通过 `lint` 0、`fm_gate` 78/78、随机上电 78/78、`soc_gate` 11/11、Linux 26/26 窗；12nm 商用工艺 Tier 1 `26,165 µm²` / 35 级 / WNS `−0.72 ns`。文档已核对：`dispatch.md`。
- 2026-11-29 清理 D：去重——`dis_pkg` 成为 `InstType` / `UopType` 编码与位宽的唯一定义（加 `UOP_TYPE_NUM = 21`、`uop_set_t`，改正注释里的 UopType 个数 18 → 21），`rob_pkg` / `ren_pkg` / `isu_pkg` / `exu_ctrl_pkg` / `exu_fu_pkg` / `prf` / `idu` 的数值副本改为引用它；口能力表从 `isu_pkg` / `exu_ctrl_pkg` 两份合为 `dis_pkg::issue_port_cap`（逐口掩码相同）；`FPC_NONE` / `FPC_FMA` 从 `idu_ctrl_decode` 移入（周期不变）。
- 2026-11-28 清理：删 `FP_EN`（F/D 总是有：`dispatch_decompose` 的 `g_has_fp` / `g_fp` 生成块、`dispatch_core` / `dispatch.sv` 的 `FP_EN` 条件）、输入链 `lsu2dis_ldq_alloc_valid` → `dispatch_core` → `dispatch_lsu_alloc.ldq_alloc_valid`（未读）、`dis_pkg` 未用的 `SLOT_IDX_W`、`IQ_PORT_W`、`FPC_FMA`；死文件 `dispatch_wake_match.sv`（0 个实例）的文件表行；删不抑制任何告警的 lint 豁免（`dispatch.sv` 2 处、`dispatch_decompose.sv` 1 处，以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：忙表 `TAG_NUM = 352` / `FP_TAG_BASE = 256`；`NUM_WAKE = 35`，与模型 `WAKE_CH_ALL` 一致；去掉分支掩码相关描述；`is_rvc / mdp / pc` 来自 `ftq_ibuf`；文件表行数并补 `dispatch_wake_match.sv`（未实例化）；`ttg_cfg_pkg` 为生成文件；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
`git log --oneline 261bd67..HEAD -- rtl/backend/dispatch`：

- `2e6acb6`：去掉空的 STA 队列和 `MEM_MERGE = 0` 的路径，现为 6 个队列（INT、MEM、STD、BR、FP、INT1）；`dispatch_decompose` 按种类拆分，`dispatch_core` 把种类映射到队列。
- `64a908e`：load 授予只看空闲数；冲刷 / 误预测那拍的 STQ 指针更新用寄存值；lane 之前的请求数用 popcount。
- `6d7ed85`：两个 INT 队列（CSR 进 INT0、I2F 进 INT1、其余按 `rob_idx` 奇偶）；2026-11-18 删掉 `INT_CLUSTERS` 开关，分流直接写成唯一做法。
- `237738c`：load 和 STA 合并进一个内存队列（`dispatch_iq_alloc`、`dispatch_iq_req` 按队列计数和放置，AMO 向内存队列送两个）。
- 更早：见 git 历史。
- 2026-11-23（`rtl/ld-wake`，EXP-060）：随 `LP_L2[3]=1` 启用 `g_cancel` 取消向量与 30 路唤醒；`compute-node` Yosys：`dispatch` **57 层**（较 EXP-059 57 层 0 增长）/ 212,064 单元（+5.9%）；`fm_gate` 69/69 PASS 0 周期差，Linux 26 窗 100% 全等。
- 2026-11-18：删除 `ROB_COMPACT == 0`（行式 ROB）的分支：`dispatch_core` 里 `rob_idx` 按行编号的写法、`dispatch_fire_ctl` 里 `rob_fit` 恒真的写法，以及 `dis_pkg` 里只给它们用的 `ROB_BANK_W`、`ROB_LINE_W`。
- 2026-11-29 清理：核对 `rob2dis_enq_idx` / `rob2dis_free` 仍在用（`dispatch_core` 算 ROB 下标、`dispatch_fire_ctl` 判 ROB 空位），不删，只改 `dispatch_core` 端口注释里过时的 line ROB 说法；`dis_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
