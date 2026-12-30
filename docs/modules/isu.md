---
module: isu
area: backend
rtl: rtl/backend/isu
model: trace-model back-end/Isu.cpp、back-end/include/Isu.h、back-end/include/IssueQueue.h（调度单元 `back.isu`，类 `Isu`，阶段 `comb_issue`）
status: 整核周期与模型逐个相等（`EXP-082 main`，`lint`/`lint_chip`/`lint_soc` 0，`SOC_FM=1 SOC_SVA=1` `fm_gate` 78/78 PASS 0 周期偏差，Linux 26/26 窗 132.60M 指令 PT/UP 100% 全等）
depth: 12nm 商用工艺 真实 DC（worst-case 角, `RVT+LVT`, `ULVT=0`, Tier 2c 4C 标准 `compile_ultra` + DRC，`CHAR_TCL_MISSES=0`）：`rtl/isu-0cyc` 单块 `isu` WNS **`−0.65 → −0.60 ns`**（**+57 ps**，`−0.6528 → −0.5955 ns`，`reg2reg −0.58 → −0.57 ns`），TNS **`−16,661 → −13,363 ns`**（**−19.8%**），面积 **`138.12k → 128.91k µm²`**（**−9.21k µm² / −6.67%**，Comb −6.64k + Noncomb −2.56k）
---

# isu 设计文档

> **2026-12-30 `rtl/w12-t3-lsu-isu-rob`（Wave 12 Track 3 `isu` 严格 0-cycle 模块化重构、`fast_eq7_g` 半绑定与死逻辑清理）**：
> - **统一单源配置表 `isu_pkg::iq_cfg(q)`**：合并原分散在 `isu.sv`/`isu_iq.sv`/`isu_iq_store.sv` 的队列尺寸、入队/发射口数、年龄矩阵、源域与载荷裁剪开关，统一由 `iq_cfg_t` 驱动；删除死文件 `isu_wake_compact.sv`，精简 `isu_wake_bus.sv`（现仅服务 4–5 路早到通道，移除死 `N>=10` 4-ary 树），并将 `slow_exu[6]` 收敛为精确 2 路 `mul_exu[MUL_UNITS]`（消除死 lane 1/3/4/5）；
> - **拆分 `isu_iq_src_track.sv` + `fast_eq7_g` INT 半绑定 + 拆分 `fast_byp_q`/`mul_byp_q`**：将 `isu_iq_store.sv` 三套重复的 `src1/src2/src3` 等待/唤醒/取消/旁路状态机提取为共享子模块 `isu_iq_src_track.sv`；利用 Wave 11 `v4a_2p2_lsu2` INT PRF 半绑定（`fast_wake_half(k)` 附 SVA 守护）将 8-bit `fast_eq8` 压为 7-bit `fast_eq7_g` + 3 对半互斥 AOI22 归约至 `wait_q/D`（仅对 INT 源限定 `dont_touch`，彻底释放 `IQ_FP` 约束）；拆离纯 ALU `fast_byp_q[5:0]`（零入队 mux、直驱取消零 `~mul_byp_q` 减法）与 `mul_byp_q[1:0]`；
> - **裁剪 `slot_fm_bits` 恒零位与 `IQ_LD/STA/STD` 统一能力位**：`isu_iq.sv` 在 `IQ_FP` 将 `FMW` 从 20b 压至 9b（`CNW_FM=1b`, `FPC=4..9`），在 `IQ_INT1` 从 29b 压至 19b（`FPC=10`），并对统一能力队列跳过 176 个死 `slot_cap_q` FF；同步精简 `isu_iq_select.sv` 与更新 `tests/isu_3color_eq` / `tests/w2_prf_isu_eq`。
> - **验证与 12nm 商用工艺 A/B（`355e64c` → 候选，`clk=0.667 ns`, `RVT+LVT`, `ULVT=0`, `CHAR_TCL_MISSES=0`）**：`doc_lint` 0 错、全仓 `lint`（正常 & `-DSYNTHESIS`）0 告警、`cec_w8d_wake_bus` & `cec_isu_iq_select_{ld0,sta,std,int0}` 全部 `PROVED_UNSAT`（FI 2/2 捕获）、`isu_iq_select` 4/4 + `isu_3color_eq` 2/2、`fm_gate` 92/92（0 周期差，0 SVA 错误）；Tier-1（Yosys+PT）WNS `-0.42 → -0.40 ns`、FF `24,347 → 24,265`（`-82`）、Area `122,224.4 → 120,071.8 µm²`（`-1.8%`）；4C Tier-2c DC（`--gate-clock`）Levels `31 → 23`（`-8`）、CPL `0.66 → 0.64 ns`（`-20 ps`）、WNS `-0.07 → -0.06 ns`（`+10 ps`）、TNS `-567.32 → -267.24 ns`（`-52.9%`）、DRC `0/0`、Seq `24,813 → 24,709`（`-104`）、Leaf `393,233 → 385,486`（`-2.0%`）、Area `114,556.1 → 113,108.4 µm²`（`-1.3%`）。

> **2026-12-29 `rtl/int-wbank-2p2`（`v4a_2p2_lsu2` `2+2` 半绑定校验 + `IQ_INT0/1` ≤24 级 R2R 深度压缩）**：
> - **目标**：对齐 `tm-int-prf-wbank` `v4a_2p2_lsu2`（`IQ_INT0` 专服 INT bank 0/1、`IQ_INT1` 专服 INT bank 2/3）并在严格 0-cycle 等价前提下进一步压低 `IQ_INT0` `u_select → fast_wake → u_store/wait_q` 与 `u_alloc → u_store` R2R 关键环路；
> - **改动**：
>   1. **bank 半绑定 SVA 校验**：`isu_iq.sv` 为 `IQ_INT0` 与 `IQ_INT1` 入队口新增 SVA 断言，保证所有非零整型目标寄存器 `dest_preg[1] == 0`（Bank 0/1）只入 `IQ_INT0`、`dest_preg[1] == 1`（Bank 2/3）只入 `IQ_INT1`；
>   2. **`rr_active_q` 纯 FF 预寄存（`-2 lv`）**：`isu_iq_store.sv` 新增每槽 1-FF `rr_active_q`（次态与 `spec_rr_d | rf_rr_d` 精确等价，附 SVA），将 `slot_ready[i]` 由 10 输入 OR+AND 树压为单级 4 输入 `valid_q && !rr_active_q && !wait1_q && !wait2_q`；
>   3. **早到 `q4_br_v` 前置门控 `free8` + `AOI221` 融合 `fm_p2_br`（`-2 lv`）**：`isu_iq_select.sv` 在 `g_q4_mod4` 中将 `free8 = {hi_free, lo_free} & {8{!br_v_eff}}` 门控（`br_v_eff` 早于 `free8` 6+ 级收敛），保证 `q4_br_v == 1 ⇒ q4_pick8 == 0`（附 SVA）；`isu_iq.sv` 将 `fm_p2_br` 以平衡 4×8 `AOI22→NAND4` 读出并直接并入 `p2_a3_n` 的 `AOI221`，彻底移除 `pick8` 之后的 `q4_br_v ? fm_p2_br : fm_p2_alu` 2:1 多路器；
>   4. **LSU `cancel_valid` `t=0` 预折叠（`CNW 10b → 7b`）+ `fast_eq8` 解耦晚到 `fast_valid`（`-2~3 lv`）**：`isu_iq.sv` 在 `t=0` 预折叠纯 FF `cancel_valid` 为单比特 `slot_cn_lsu_bit`；`isu_iq_store.sv` 将 `fast_cam8` 改为无 `vld` 的 `fast_eq8` 并在出口用 `fast_valid[k]` 门控，使 8-bit tag 比较与 `port_cn → fast_valid` 完全并行；
>   5. **零 XOR 4×8 一元温度计 `ttg_pick_k(32, 4)`**：`rtl/common/ttg_pick_k.sv` 为 `N == 32 && K == 4` 提供零 XOR 4×8 一元温度计实现，消除原 5 级二进制饱和加法器树（`u_alloc → write → wait_q` 减 ~6 级）；
> - **验证（12nm Tier 1 Yosys+PT CCS `0.50 ns` + 整核门禁）**：`t1_isu_iq_int0_wrap`（含完整 `fast_valid/fast_preg` R2R 环）R2R 逻辑级数 **`26 → 22`（`-4 lv`）**、R2R 到达时间 **`0.93 → 0.72 ns`（`-210 ps / -22.6%`）**、TNS **`-2,419.86 → -1,347.44 ns`（`-44.3%`）**、总面积 **`27,230.77 → 25,966.14 µm²`（`-4.64%`）**；整核 `lint`（42 目录 + `lint_chip` + `lint_soc` normal/`-DSYNTHESIS`）0 告警、`fm_gate` vs `v4a_2p2_lsu2` **92/92 PASS（0 周期差，SVA 0 错）**。

> **2026-12-29 `rtl/sub-sched-25lv`（严格 0-cycle ≤25 级时序优化：`cancel_valid` 预掩码 + `Q4_MOD4` Stage-A 预选快唤醒 + `prf_awake`/WBP 直连 CAM）**：
> - **根因**：Wave 10 12nm DC 中存在三条 >25 级关键路径：① `lsu2iss_cancel_valid` 经 `g_iq[6]` 32 槽 `slot_cn` + 32:1 `port_cn` → `u_gate` → `g_iq[5]` `valid_d` → `spec{1,2,3}_t{1,2}_q` 达 30–31 级；② `Q4_MOD4` 选口经 `pick8 → alu2_oh → 32:1 u_read_fw → u_store` 与慢唤醒混叠达 37–41 级；③ 晚到 `prf_awake[3:0]`（及 `LSU WBP[1:0]`）经 `u_wake_int`（256-bit 位图译码）+ `lookup_int_map`（256:1 多路器）达 27 级；
> - **严格 0-cycle 改动（0 顶层端口变化，`CHAR_TCL_MISSES=0`）**：
>   1. **`lsu2iss_cancel_valid` 预掩码与 `spec*_t{1,2}_d` 去死门控**：`isu_wake_src.sv` 导出纯 FF `fast_spec_lsu_mask[ALU_NUM][4]` 与 `fast_spec_rf_en[ALU_NUM]`；`isu_iq_store.sv` 在 `t=0` 由纯 FF 预合成每槽有效 4-bit LSU 取消掩码 `slot_cn_lsu_eff`（含直连 `spec*_t2_v` 与 ALU 孙辈 `fast_only_byp * fast_spec_lsu_mask` 折叠）及 6-bit RF 取消掩码 `slot_cn_rf_eff`，经 `sel_onehot[p]`（`Q4_MOD4` 下进一步走 Stage-A 组预选）并行选出 10-bit `port_cn_*` 后仅用 2–3 门施加 `lsu2iss_cancel_valid` / `prf2iss_rf_cancel`（附逐拍 SVA 与原 `slot_cn` 100% 位等）；同时移除 `spec{1,2,3}_t{1,2}_d` 上死 `!valid_d` / `park_rr` 门控（空槽永不读取且入队全覆写，`park_rr` 时 `wait*_c == 0 ⇒ wake_spec*_m == 0`，附 SVA 校验），彻底切断 `u_gate → valid_d → spec*_t{1,2}_q` 跨 IQ 路径；
>   2. **`Q4_MOD4` Stage-A 8 项组预选 + 平衡 `port_ok` + `wait_d`/`byp_d` 末级 3 门快唤醒 CAM**：`isu_iq_select.sv` 以 2 门扁平 `first_set8_oh` 替代 4 门 Kogge-Stone 并导出 Stage-A 组独热 `p0_goh`/`p1_goh`/`p2_lo_goh`/`p2_hi_goh`、组选 `p0_gsel`/`p1_gsel`/`pick8` 及 `br_v`/`br_oh`；`isu_iq.sv` 在 `port_ok` 改为逐槽平衡规约，并在 Stage B 并行期以 8:1 组预选 `{slot_fpc_bits(HAS_FPD_Q), slot_fw_bits(HAS_FAST_Q), slot_cn_bits}`（独立 `FW_OFF`/`FPC_OFF` 偏移，同时覆盖 `IQ_INT0/1` 快唤醒与 `IQ_FP`/`IQ_INT0` FP 完成类门控），使 `grant_fw_ok/preg`、`grant_fp_*` 与 `port_cn` 在 `pick8` 后仅需单级 8:1（`AOI22 → NAND4`）+ 2:1 `br_v` mux（3 级，替代原 `alu2_oh + 32:1` 10 级，附 SVA）；`isu_iq_store.sv` 用显式 3 门 `fast_cam8`（`XNOR2 → NAND3 → NOR3`）并将早到 `s*_keep_no_fast` / `s*_byp_no_fast` 与晚到 6 路 `s*_fast_match` 分离，使 `s*_fast` 仅经 `NOR3 → NAND3 → NAND2` 直入 `wait*_q` / `byp*_q` D 端；
>   3. **`prf_awake[3:0]` + `LSU WBP[1:0]` 直连 8-bit 槽 CAM**：`isu.sv` 在顶层按域预资格化 4 路 `prf_awake` 与 2 路 `LSU WBP`（`prf_aw_{int,fp}_v`、`wbp_{int,fp}_v`、`{prf_aw,wbp}_preg_lo`），移出 `u_wake_int`（`N: 11 → 5`）与 `u_wake_fp`（`N: 10 → 4`），直连 `isu_iq_store.sv` 8-bit 槽 CAM 与 `isu_iq.sv` FP 入队 CAM（INT 入队继续复用完整 14 路 `slow_int_enq`）。

> **2026-12-27 `rtl/isu-cut12`（Cut ① `u_wb_gate`/`u_gate`/`div_busy_q`/`fdiv_busy_q` 纯 FF `T+1` 取消释放 + Cut ② `T-1` 预译码寄存慢唤醒位图 `woken_det_int_q[255:0]` / `woken_det_fp_q[159:0]`）**：
> 1. **Cut ①（破除 `u_wb_gate` / `fdiv_spec_mask_q` → `cls_free` → `IQ select` `0.83–0.84 ns` 墙）**：`isu_wb_gate.sv`、`isu_fp_gate.sv` 与 `isu.sv`（`div_busy_q`、`fdiv_cnt_q` + 1-bit `fdiv_busy_q`）将 LSU L1 推测取消（`lsu2iss_cancel_valid`）统一改为时钟沿 `T+1` 顺序释放（与既有 `rf_cancel` 完全一致），使 `cls_free`、`fp_free1_cls`、`div_busy_q`、`fdiv_busy_q` 全部成为 `t=0` 纯 FF；同步更新 `trace-model` `back-end/Isu.cpp`（移除 `div_busy_eff_`/`fdiv_cnt_eff_`，将 `wb_spec_q` 释放移至 `calc_latency_next()`），保 100% 逐拍一致；
> 2. **Cut ②（严格 0-cycle，破除 `u_wake_int`/`u_wake_fp` 内部 `370–390 ps` 慢唤醒译码墙）**：`isu_wake_iter.sv` 与 `isu_wake_mul.sv`（`DEPTH >= 2`）在 `T-1` 拍导出纯 FF `due_mask`/`due_preg` 与剥离晚到 `rf_cancel` 的 `due_early_ok`/`due_rf_park`，由 `isu_wake_src.sv` 在 `T-1` 拍按口压紧（FP `6` 路、INT `2 MUL + 2 FP_LAST = 4` 路）完成 3-way 预译码并将晚到 `rf_cancel` 置于末级 AND+OR 寄存为纯 FF `woken_det_int_q[255:0]` 与 `woken_det_fp_q[159:0]`（附逐拍黄金 SVA 断言）；`isu.sv` 中组合 `u_wake_int`（`20 → 11` 路）与 `u_wake_fp`（`45 → 10` 路）仅处理外部 `prf_awake`/DIV/`LSU L3`/`WBP` 通道，出口单级 OR2 合并纯 FF 位图，且 `slow_int_enq` 同步压紧 `FP_LAST` 整数唤醒（`20 → 14` 路）。

> **2026-12-27 `rtl/isu-3color`（`Q4_MOD4` 无状态 4 组 mod-4 交织双端并行 3 口选口 + 昆明湖 `EnqEntry` 延迟快唤醒）**：
> - **破除 `IQ_INT0(32)` / `IQ_INT1(32)` / `IQ_FP(32)` 3 口串行 `taken` 选择墙（`440 ps`）**：在 `isu_iq_select.sv` 新增 `g_q4_mod4` 生成块，将 32 槽按 mod-4 交织划分为 4 个 8-bit 子组 $G_k = \{4b+k \mid b=0..7\}$（$k=0..3$），全并行完成：① 每组 8-bit `first_low(cand0)`、`first_high(cand1)`、`first_low(cand2)`、`first_high(cand2)` 及 4-bit 组选 `p0_gsel`/`p1_gsel`；② `p0` 取最低有效组最低位、`p1` 取最高有效组最高位（单门 `same_slot` 消重，任意 2 槽 0% 碰撞）；③ `p2` 在 `IQ_INT0/1` 维持并行最老 `OP_MASK_BR` 优先，无就绪分支（或 `IQ_FP`）时经组内纯局部 8-bit 重叠掩码 + 单级 `ttg_first_set(8)` 从 `{lo(G0..3), hi(G0..3)}` 择出首个未撞 `p0/p1` 的槽（`slots 0..7` 任意子集 100% 零碰撞、零额外触发器、无 3-Color 1/3 生日悖论碰撞损失）；
> - **昆明湖 `EnqEntry` 入队延迟 1 拍快唤醒（破除 `fast_preg → enq_wake → free_hit → wait_q` 末端 `100–130 ps` 尾链）**：`isu_iq.sv` 在入队口 `g_enq` 彻底移除 `e1_fast_m` / `e2_fast_m` 对 `enq_wake{1,2}` 与 `enq_byp{1,2}` 的组合耦合（全 6 个监听整数域 IQ 的 `enq_wake` 与 6 路快唤醒解耦，仅慢/MUL/DIV/LSU 同拍唤醒新入队 uop）；同时在 `isu_iq.sv` 新增 4-lane 寄存旁路 `prev_enq`（仅存 5-bit 槽号 + INT 源 `v/8b preg`，`IQ_FP` 与 `IQ_STD.s1` / `IQ_MEM.s2` 编译期裁剪，全 `u_isu` 仅 `+408` FF、净增 `0` 比较器），于次拍 `T+1` 比对既有 `fast_prev_valid`（`fast_prev_eff_valid`）/`fast_prev_preg`（`fast_prev_preg_q`）生成 `prev_enq_fast{1,2}[SIZE-1:0]`，在 `isu_iq_store.sv` 中同步清零 `wait*_d` 并置位 `wbbyp*_d`（保证 `prf.sv` `int_rd_wbbyp == |int_wb_hits` SVA 100% 成立）；
> - **全量性能消融（SPEC06 INT 446 点 + SPEC17 INT-rate 130 点，vs `main`）**：3-Color `C1/C2a/C2b` 受生日悖论限制损 `-2.02% / -1.70% / -1.66%`（SPEC17 `-2.07% / -1.50% / -1.40%`），2-Color Hybrid `H2a` 损 `-0.78%` / `-0.65%`；本方案 **`Q4_MOD4` 单独仅 `-0.10%` SPEC06 / `+0.06%` SPEC17**，叠加 **`EnqEntry`（`C3b`）合计仅 `-0.32%` SPEC06（`17.99 → 17.93`） / `-0.06%` SPEC17**；
> - **验证与 12nm 商用工艺真实 DC（4C 标准 `compile_ultra`，`0.667 ns`，`ULVT=0`，`CHAR_TCL_MISSES=0`，7/7 IQ & 16/16 发射口 100% 活跃）**：全仓 `lint`（42 目录 + `lint_chip` + `lint_soc`）`0` 告警、`doc_lint` `0` 错、`make cfg` `0` diff、`tests/isu_3color_eq --fault-inject`（120k×3 `Q4_MOD4` + 4k `EnqEntry` sim/`-DSYNTHESIS` + 4/4 FI）与 `tests/isu_iq_select 200000` 全通、8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate` **91/91 PASS（0 周期差）**；DC 同单组约束下总面积反而净省 **`111,369.43 → 111,075.65 µm²`**（**`-0.26%`**，Seq `23,200 → 23,608` `+408` FF，DRC `0/0`），隔离外部不可修 `-0.46 ns` `iss2dis_ready_num` 边界墙后（`group_path -name REG2REG`）整块 `isu` 内部 **`reg2reg` CPL 由 `1.05–1.06 ns`（`w5b 1.08 ns`）骤降至 `0.83 ns`**（**WNS `-0.45 → -0.22 ns` / `+230 ps` vs `out_isu_new_v2`、`+250 ps` vs `w5b`**，`IQ_INT0/1` `fast_preg` 由 `0.73–0.76 → 0.56–0.65 ns`，总面积 `113,148.11 µm²` `+1.60%`，`clk` TNS `-7,942 → -7,443 ns`）。

> **2026-12-26 `rtl/lp-amo`（Candidate 2 彻底删除 `IQ_STD` `src1` 全栈 + `PORT_NO_AMO` + `std0_amo_s1` + `IQ_LD/STD` 死字段）**：
> - `AMO.RMW` 迁至 LSU `lp_amo` 后，`IQ_STD`（`g_iq[4]`）全部 uop（普通 store / SC / AMO.RMW STD）均为纯单源 `src2`（零 `src1` 依赖、零 AMO 运算）；
> - `isu_iq.sv` 与 `isu_iq_store.sv` 新增 `HAS_SRC1 = (QID != IQ_STD)`，彻底裁剪 `IQ_STD` 24 项的 `f_src1_en` / `f_src1_preg` / `wait1_q` / `byp1_q` / `spec1_t1_q` / `wbbyp1_q` / 唤醒 CAM / 取消比较 / 旁路读出，并删去 `IQ_STD` 的 `f_is_atomic` / `f_func7` / `f_func3` 与 `IQ_LD0/LD1` 的冗余 5-bit `f_func7`（`f_is_atomic` 已唯一编码 `AMO.LR`）；
> - `isu_iq.sv` 删除 `PORT_NO_AMO` 与 `std0_amo_s1` 互斥屏蔽，口 11/12（`STD0/1`）完全对称发射；
> - **12nm 商用工艺真实 DC（4C 标准 `compile_ultra` + DRC，`0.667 ns`，`ULVT=0`，`CHAR_TCL_MISSES=0`，移除原 `wave6 isu_char.tcl` 误杀 `IQ_LD0/1/STD` 的 `dis2iss_req_uop` `set_logic_zero`，7 个 IQ 100% 活跃）**：`g_iq[4]`（`IQ_STD`）总面积 **`14,247.45 → 9,323.27 µm²`**（**`-4,924.18 µm²` / `-34.56%`**）、`u_store` FF **`2,040 → 1,224`**（**`-816` FF / `-40.00%`**），`g_iq[1]/g_iq[2]` 同步再省 `-355 µm²`；整块 `isu`（含 `EXP-121 FPRF=160`）面积 **`111,369.43 µm²`**（仍较 `wave7` `FPRF=96` `112,931 µm²` 净省 `-1,562 µm²`）、WNS **`-0.46 ns`**（平 `wave6` / `+50 ps` vs `w5b`）、reg2reg WNS **`-0.45 ns`**（`+20 ps` vs `w5b`）、TNS **`-7,941.88 ns`**（`+1,583 ns` vs `wave6`）、DRC **`0/0`**；整核 `fm_gate 87/87 + amo_lp_corner`（0 周期差）、`act_gate 174/174`、Linux `26/26`、CEC `36+13`、SBY `12/12` 全通。

> **2026-12-26 `rtl/fp160-banked`（EXP-121 `FPRF=160 + ISS 预仲裁 2B×4R 浮点读 + 4B×2W_sh_2fpu` 停泊与次拍释放）**：
> 1. **`IQ_FP` 与 `IQ_STD` 支持浮点 RF bank 冲突停泊（`HAS_RF_PARK=1`）**：`isu_iq_store.sv` 为 `IQ_FP` 开启 `rf_rr_q` 停泊并新增 `slot_lsubyp3`（`|spec3_t1_q`）与浮点 `need_rf_park`（任一有效浮点源未被 `lsubyp` 覆盖），同时为 `IQ_STD` 的 `need_rf_park` 追加浮点数据源项 `src2_en && src2_fp && !s2_lsubyp`；`isu_iq.sv` 与 `isu.sv` 同步导出 `iss2prf_src3_lsubyp`（口 13..15）并将 `IQ_FP` 的 `grant_rf_park` 接入 `isu_wake_src`（复用既有 `fp_wake_slots` `rf_port` 取消机制）；`u_wake_fp` 位图与 `isu_iq_store` 浮点物理寄存器位宽随 `FPRF_NUM = 160` 自动由 `96b/7b` 扩至 `160b/8b`；
> 2. **`fdiv_rf_park_q` 与次拍（T+1）顺序释放（零组合路径入 `select`）**：`isu.sv` 镜像 `div_rf_park_q` 新增 1-FF `fdiv_rf_park_q`（`fdiv_cnt_eff` 保持与 `prf2iss_rf_cancel[FP_LAST]` 组合解耦，仅在 `fdiv_keep` 次态清零防死锁）；`isu_wb_gate.sv` 与 `isu_fp_gate.sv` 仅对浮点发射口（`p >= IQ_FP_PORT_BASE`）新增 1 拍寄存 `rf_v_q`/`rf_spec_mask_q`/`rf_lat_q`，仅在时钟沿 `always_ff` 次态（`!flush_all && !spec_cancel && rf_cancel`）释放预留，绝不组合汇入本拍 `cls_free`/`fp_free1_cls`/`gate_ok`（零时序退化，且防 LSU+RF 双取消重复递减）；`isu_pkg::FP_WB_PORTS` 对接 `ttg_cfg_pkg::FPRF_FPU_WR_PORTS = 2`。

> **2026-12-25 Wave 8 `W8-D`（`isu_wake_bus.sv` 0-cycle `d12` 预因子化 + 到达时间分组平衡 4-ary OR 树，破除 `#05/#13` `u_wake_int` 扁平 OR 串链）**：
> - Wave 7 `core_tile` DC（`0.667 ns`, `ULVT=0`）中 `#05/#13`（`1.030 ns`, 32–34 级：`u_br_redirect → u_prf/u_awake → u_isu/u_wake_int → g_iq[4,6]/wait2_q`）在 `u_wake_int`（`N=20`）内部因扁平 `|hit` 综合出 6 级 RVT `AOI21/OAI21` 串链（`310 ps`）；
> - 在 `isu_wake_bus.sv` 中先按通道预计算高位 `d12 = d1 & d2`（使每物理寄存器命中降为单级 2 输入 `d0 & d12`），再将 `|hit` 重构为显式平衡 4-ary 到达时间分组树（早到注册源 `[4..N-7]` 经平衡 4-ary 子树归约为 `early_or`，晚到 `prf_awake[0..3]`、`LSU L3[N-6..N-3]` 与 `LSU WBP[N-2..N-1]` 各自仅 1 级归约后直入 4 输入根 OR，兼顾 `u_wake_int` `N=20` 与 `u_wake_fp` `N=45`）。
> - **12nm 商用工艺真实 DC A/B（`isu_wake_bus N=20`, `clk=0.667 ns`, `ULVT=0`, 4C 标准 `compile_ultra`, Wave 6 真实到达分布）**：逻辑级数 **`11 → 7`（`-4` 级）**、关键路径长 **`0.24 → 0.09 ns`（`-150 ps`）**、Cell Area **`1,339.18 → 1,272.52 µm²`（`-66.67 µm² / -5.0%`）**、DRC `0/0`（Tier 1 12nm PrimeTime CCS 最坏 `wake_preg→woken` 亦由 `0.38 → 0.28 ns` `-100 ps`）。外部端口 0 变化，`prf_awake` 保持 100% 误预测过滤以守护 `dispatch_busy_table`，经 Yosys CEC `w8d_wake_bus`（INT `N=20` + FP `N=45`）穷举 `PROVED_UNSAT`（`fi_w8d_wake_bus` `SAT_CEX`）与整核 `fm_gate 85/85`（`cycle_diffs=0`）验证。

> **2026-12-20 `rtl/w4b-prf-dis-isu`（Wave 4 W4-7：0-cycle 消除 `u_compact` 35→8 压紧链 + `isu_iq` 并行 17 路 `enq_wake` CAM 与同拍 `enq_cancel`）**：
> 1. **`isu_wake_src.sv` 按口直出 FP 延迟唤醒（取代 35→8 `isu_wake_compact`）**：`FP_REQ_UNITS = 5` 个端口中前 4 口（Port 2/3/13/14）受 `isu_wb_gate` 保证每拍至多 1 槽到期（严格 `$onehot0(p_wv)`），直接用 7:1 独热 mux 输出至 `fpw[0..3]`；末口（Port 15，含 FDIV 与 FMA/FMISC）至多 2 槽同拍到期（`$countones(p_wv) <= 2`），用 `ttg_pick_k #(.N(7), .K(2))` 输出至 `fpw[4..5]`，其余 `fpw[6..7]` 绑 0（附 SVA 断言）；`iss_awake_wake_preg` 出口延迟由 0.84 ns 压至 ~0.18 ns（同时解除 `dispatch/u_busy_table` 1.08 ns 瓶颈），严格 0 周期等价；
> 2. **`isu.sv` + `isu_iq.sv` 入队并行 17 路慢唤醒 CAM（取代 256:1 `woken_slow_int` 索引）**：`isu.sv` 将 `SLOW_INT_N = 17` 路慢整型唤醒按域预资格化为 `slow_int_enq_v` / `slow_int_enq_p` 送入各 `isu_iq`，入队 4 路 `enq_wake1/2` 改用 17 路 8-bit 并行比较替代 256:1 位图多路器（`u_store` 存槽唤醒保持原 256-bit 位图不变），大幅压低 `dis2iss_req_uop → enq_wake → wait_q`；
> 3. **`isu_iq.sv` 入队并行叠加同拍 `enq_cancel1/2/3`**：配合 `dispatch_core.sv` 将 `cancel_int/cancel_fp` 移出 `dispatch_src_busy`，`isu_iq.sv` 在入队口并行比对 `cancel_valid/preg`（4 路 LSU）与 `fast_cancel_valid_chk/preg_chk`（6 路 ALU）并入 `enq_wait*_n`，整核严格 0 周期位精确等价。

> **2026-12-16 `rtl/w2-prf-isu`（P0-3 Wall B 解耦：切断 `prf2iss_rf_cancel → isu_wb_gate / div_busy_eff / isu_fp_gate → IQ select → fast_wake` 组合长链）**：
> 1. **`isu_wb_gate` 去除同拍 `rf_cancel` 预留释放**：删除 `reserve_rf_park`、`rf_cancel` 端口与 `spec_rf_q` 寄存器，`spec_cancel` 仅响应早到 LSU `cancel_valid`（~0.04 ns）；在极罕见的 MUL/I2F 整数 PRF bank 冲突（~0.01%）下保守保留单口写回占槽 1–2 拍直至自然移出，彻底切断 `iss_rr → prf_bank_arb → prf2iss_rf_cancel → u_wb_gate/cls_free → IQ_INT0/1 → grant_fw_preg → fast_wake` 的 `1.45 ns`（59 级）Wall B 主路径；
> 2. **`div_busy_eff` 与 `div_keep` 解耦（零死锁）**：`isu.sv` 中组合态 `div_busy_eff` 仅响应 LSU `lsu2iss_cancel_valid`（切断 `prf2iss_rf_cancel[1] → div_busy_eff → iss_cls_free[1][2..3] → IQ_INT0 select → fast_wake` 隐藏孪生路径），同时在寄存次态 `div_keep` 中保留 `!(div_rf_park_q && prf2iss_rf_cancel[1])` 以在时钟沿清零 `div_busy_q`，确保 DIV 冲突后仅保守阻塞背靠背 DIV 1 拍、绝不死锁；
> 3. **`isu_fp_gate` 去除同拍 `rf_cancel` 预留释放**：删除 `cand_rf_park`、`rf_cancel` 端口与 `spec_rf_q` 寄存器（仅响应 LSU `cancel_valid`），切断 `prf2iss_rf_cancel → isu_fp_gate/eff_busy → fp_free1_cls/gate_ok → IQ` 路径（因 `FP_I2F_LAT = 2` 占槽于 `busy_q[0]` 且下拍移出，0 性能损失）；`isu_wake_src`（`fast_cancel_raw/valid`、`mul_cn_mask`、`fp_cn_mask`）与 `isu_iq_store`（`rr_cancelled`）对 `prf2iss_rf_cancel` 的正确性回滚保持不变。SPEC06 INT 386/386 实测几何平均 IPC 仅 `−0.02%`。

> **2026-12-15 `rtl/isu-par-sel`（`IQ_MEM` 物理拆分 `IQ_LD0(20) + IQ_LD1(20) + IQ_STA(24)`、`O || (O==L?H:L)` 零碰撞并行选择 + `IQ_STD(24)` 双端并行选择）**：
> 1. **物理三拆与 `IQ_NUM = 7` 统一 4 路入队口**：将原 64 项统一 `IQ_MEM` 拆为 `IQ_LD0(20)`（`AGU 0` 专用 + `AGU 2` 共享）、`IQ_LD1(20)`（`AGU 1` 专用 + `AGU 3` 共享）与 `IQ_STA(24)`（`AGU 4` 专用 + `AGU 3/2` 共享），连同未改动的 `IQ_INT0(32)`/`IQ_STD(24)`/`IQ_FP(32)`/`IQ_INT1(32)` 构成 7 个物理队列（`IQ_NUM = 7`），全队列入队宽度统一为 `IQ_PORTS = 4`（总请求线宽 `28` 口，消除原 `5×8=40` 中 12 路死口）；`IQ_LD0/LD1/STA` 的 `ready_num_q` 不截断（`CAP_READY=0`，分别导出 `0..20` / `0..20` / `0..24` 供 `dispatch` O(1) 负载均衡转向）；
> 2. **零碰撞 2 口并行选择（`isu_iq_select.sv`）**：`IQ_LD0(20)`、`IQ_LD1(20)`、`IQ_STA(24)` 各自拥有紧凑上三角年龄矩阵（`190 + 190 + 276 = 656` FF，较原 64 项 `2,016` FF 净省 `1,360` FF / `-67.5%`），3 路并行计算 `O = oldest(N)`、`L = first_low(N)`、`H = first_high(N)`，输出 `p0 = O`、`p1 = has_two ? (O==L ? H : L) : 0`（`has_two = l_v && !(|(l_oh & h_oh))` 独立于 `O` 提前收敛，`|R|>=2` 时 0.00% 碰撞）；彻底删除原 64 项年龄矩阵与串行 `ttg_pick_k(64, 3)` 选口链；
> 3. **选前静态 `ld0_budget`/`ld1_budget` 拆分 + 本地 `ld_head_bypass` + 共享 `AGU 2/3` 仲裁**：`isu.sv` 新增 1-bit `ld_bgt_tog_q`（每拍翻转、`rob_bcast_flush` 清 0，精确对齐 `Isu::clear_wake_state`），在选口前由 `rq_demand` 静态拆分 `mem_ld0_budget`/`mem_ld1_budget`（`0..2`）与 `mem_ld_head_bypass`（`ld_budget == 0` 门控），各 load bank 本地完成 `ld_head_hit` 旁路并直驱 `AGU 0/1`（零跨 bank 载荷 mux）；共享 `AGU 3`（`LD1.p1 > STA.p1`）与 `AGU 2`（`LD0.p1 > STA.p1`）仅用早到 `ld{0,1}_sel_valid[1]` 仲裁（`sta_gate_ok[1] = !ld1_sel_valid[1] || !ld0_sel_valid[1]`），并用 1-bit `sta1_on_agu2_q` 精确路由下拍 `prf2iss_rf_cancel[8/9]` 至 `IQ_STA` 停泊口 1；
> 4. **`IQ_STD(24)` 纯并行双端选择与高 lane `src1` 裁剪**：`p0 = first_low(24)` 与 `p1 = first_high(24)`（经 `PORT_NO_AMO` 掩码）100% 并行，单门 `same_slot` 碰撞消除与既有 `std0_amo_s1`（AMO `src1_en=1` 借口互斥）保持 `19R` PRF 读口预算；因 `AMO.RMW` 仅在串行 lane 0 分派，`IQ_STD` 入队 lane `w > 0` 裁剪死 `src1` 唤醒逻辑（`HAS_SRC1_W=0`，SVA 断言 `enq_valid[w] |-> !enq_uop[w].src1_en`）；`IQ_INT0`/`IQ_INT1`/`IQ_FP` 调度 100% 不变。

> **2026-12-13 `rtl/isu-0cyc`（四刀合一纯 0-cycle 时序/面积重构，0 周期变化；刀 3 并行 Pick-K 经 12nm 商用工艺 真 DC 消融后剔除）**：
> 1. **刀 1（8 路晚到 LSU L1/L2 唤醒绕开慢位图 + 域预门控）**：从 `u_wake_int`（`28 → 20`）与 `u_wake_fp`（`53 → 45`）移出晚到的 `lsu_l1_wake`（4 路 `[0..3]`）与 `lsu_l2_wb`（4 路 L2a/L2b `[8..11]`），在 `isu` 顶层按域预门控为 `lsu_l{1,2}_{int,fp}_v`（同时复用 `lsu_l2_int_v` 驱动 `enq_wbbyp`/`wb_l2_*_m`，隔离 `lsu2iss_wake_valid[8..11]` 共享网对各 IQ 的直连扇出）；`isu_iq_store` 槽内与 `isu_iq` 入队路径直接复用已有 8 路 L1/L2 比较器（**零新增 tag 比较器**）并行清零 `wait*_d`，并将晚到 `dis2iss src*_busy` 置于 `enq_wait* = e*_unwoken && src*_busy` 最外层；早到 L3（4 路 `[4..7]`）与 WBP（2 路 `[12..13]`）保留在瘦身后的集中位图，避免共享 `u_lsu → u_dis` 总线 `wk_preg[12..13]` 引脚电容膨胀；
> 2. **刀 2（`u_rr_cnt` 由 `SIZE`-bit 降为 `NP`-bit 停泊跟踪）**：`isu_iq` 按物理发射口维护 `NP` 项寄存停泊跟踪（`rr_park_spec_q[NP]` / `rr_park_rf_q[NP]`），用 `NP`-bit（5b/3b）`ttg_popcount` 替代 64b/32b `ttg_popcount(slot_rr_ret)` 并预计算 `used_base`/`free_base`，消除 `prf2iss_rf_cancel → u_rr_cnt → used_q/ready_num_q` 关键路径（附逐拍全等 SVA 断言）；
> 3. **刀 4（`isu_alloc_chain` 连续入队契约 + 预计算 `free_oh` 写数据 mux）**：`isu_alloc_chain` 新增 `CONTIGUOUS_REQ=1` 参数（`isu_iq` 开启、`isu_wake_mul` 关闭），去掉晚到 `enq_valid` 上的 `u_req` `ttg_pick_k` 与匹配矩阵并导出寄存态 `free_onehot`；`isu_iq` / `isu_iq_store` 所有 `DW:1` 入队数据 mux 改用 `free_hit[w] = free_onehot[w][i]` 预选，仅在末级单门用 `write = |(free_hit & enq_valid)` 门控写入（附左对齐前缀 SVA 断言）；
> 4. **刀 5（`isu_age_matrix` 上三角反对称压缩）**：仅存 `SIZE*(SIZE-1)/2` 位 1D 打包上三角寄存器 `u_q`（`u_d = write[j] ? 0 : (write[i] ? 1 : u_q)`），下三角取反读出 `older[j][i] = ~u_q[idx(i,j)]`，总 FF 由 6,144 降至 3,008（净省 3,136 FF，附全方阵影子对照 SVA 断言）；
> 5. **12nm 商用工艺 真 DC 消融结论（刀 3 剔除）**：曾实测将 `isu_iq_select` 改为并行 `ttg_pick_k(32, 2/3)` / `ttg_pick_k(64, 4)` + 碰撞重选，但 12nm 商用工艺 `compile_ultra` 实测其 2-bit/3-bit 饱和加法器（含 XOR2 门）+ 32b/64b 碰撞归约反而比单 bit OR 树的 `ttg_first_set` / `ttg_pick_k(64, 3)` 退化 `150–210 ps`（`IQ_INT1` `-0.83 ns`、`IQ_FP` reg2reg `1.39 ns`、`IQ_MEM` reg2reg `1.34 vs 1.19 ns`），故按实测红线剔除刀 3，保留原 `isu_iq_select.sv`。

> **2026-12-11 `rtl/prf-p2b-opt`（纯 FF `wb_byp` 1-bit 零位图跟踪，0 周期变化）**：
> - `isu.sv` 不建 256-bit 位图：直接向 `isu_iq` 提供 `lsu_l2_wb_valid[3:0]`（复用 `lsu_l2_wake_preg[3:0]`）、2 路慢写回 `(wb_slow_valid/preg[1:0])`（`div` + 压缩后的单路 `FP_LAST` 整数写回），以及入队专用 `fast_prev_eff` / `mul_prev`；
> - `isu_iq_store` 每槽仅在 `HAS_RF_PARK=1` 队列新增 1-bit `wbbyp1_q / wbbyp2_q`（完全在次态 `seq` 路径、不碰 `select → grant` 关键路径），直接复用槽内既有 `byp*_q`（`fast_prev + mul_prev`）、`spec*_t1_q`（`lsu_l1_prev`）与 `lsu_l2_wake_preg[3:0]` 比较器，仅新增 2 个 8-bit 慢写回比较器（无 `256:1` bitmap mux 面积开销），随 `u_read_byp` 导出 `iss2prf_src{1,2}_wbbyp` 给 `iss_rr_reg` → `prf`。

> **2026-12-10 `rtl/prf-p2b`（RR 级 `4-Bank × 3R/bank` PRF 冲突 1 拍停泊与取消回滚）**：
> - `isu_iq_store` 为所有非 FP 队列新增每槽 `slot_lsubyp1/2`（`|spec{1,2}_t1_q`）、`slot_rf_park`（任意有效整数源未被 `byp*_q` 或 `spec*_t1_q` 旁路覆盖时置 1）及 `NP` 位独热 `rf_rr_q`（与既有 `spec_rr_q` 共用 RR 停泊与 `rr_active`/`rr_cancelled`/`rr_retired` 机制：纯 `rf_cn` 仅取消退休并保留槽就绪重放，不恢复 `wait*_q`）；
> - `isu_iq` 并行随 `u_read_byp` 读出 `grant_src{1,2}_lsubyp` 与 `grant_rf_park`，将 `grant_free[p]` 门控为 `grant_valid[p] && !(|grant_spec_mask[p]) && !grant_rf_park[p]`（与 Wall #5 `used_q` 计数无缝兼容）；
> - `isu` 新增输入 `prf2iss_rf_cancel[ISSUE_WIDTH]` 与输出 `iss2prf_src{1,2}_lsubyp[ISSUE_WIDTH]`：`isu_wake_mul`（`CN_W = LSU_LDU_COUNT + 2`）、`isu_wake_iter`（`CN_W = LSU_LDU_COUNT + 1`）、`isu_wake_src`（`fast_rf_park_q[ALU_NUM]` 复用 `fast_cancel_raw/valid/preg` 孙代取消）、`isu_wb_gate`、`isu_fp_gate` 及 `div_busy_eff` 均接入 `prf2iss_rf_cancel` 完成同拍取消与预留释放。

> **2026-12-10 `rtl/prf-p2a`（删 64 项 `IQ_BR`、BRU + PC-ALU 并入 Port 4/5、32 项年龄矩阵 BR 最老优先）**：
> - 删除 `IQ_BR`（`IQ_NUM: 6 → 5`，`ISSUE_WIDTH: 18 → 16`），`IQ_INT0`（Port 0/1/4）与 `IQ_INT1`（Port 2/3/5）维持 32 项容量并吸收 `OP_MASK_BR`（载荷位宽 0 增加，因 INT 队列原有 `HAS_FTQ=1`、`HAS_DEST=1`、`IMM_W=32`）；
> - `PORT_NO_PC` 改为仅允许带 `OP_MASK_BR` 的 Port 4/5 接收 `src1_is_pc` ALU uop（与 BRU 共享 2 个 FTQ PC 读口）；`slot_fw_ok_q` 自动支持 Port 4/5 单 uop `UOP_JUMP` 的 1 周期快速唤醒；
> - `IQ_INT0` / `IQ_INT1` 启用 32 项 `isu_age_matrix`（`AGE_EN = (q == IQ_MEM) || (q == IQ_INT0) || (q == IQ_INT1)`）；`isu_iq_select` 在 Port 4/5（`p=2`）上与 Port 0/1（或 2/3）并行执行最老就绪 `OP_MASK_BR` 选择，无就绪分支时回退最低槽 ALU；
> - `IQ_STD` 当 `STD0` 选中 `src1_en=1` 的 RMW AMO 时同拍屏蔽 `STD1` 发射（与 PRF `STD0 AMO src1` 复用 `STD1` 单整数读口互斥对齐，`19R`）。

> **2026-12-10 `rtl/lsu-split`（`IQ_MEM` `ReplayQueue[24]` 信用准入流控）**：
> - 新增输入 `lsu2iss_rq_active[LSU_RQ_IDX_WIDTH:0]`、`exe2iss_inflight_loads[3:0]`、`rob_bcast_head_incomplete_valid`、`rob_bcast_head_incomplete_rob_idx[ROB_IDX_WIDTH-1:0]`；
> - `IQ_MEM` 按 `demand = rq_active + inflight_loads` 限流普通 load 发射数 `ld_budget = (demand >= LSU_RQ_SIZE - 1) ? 0 : min(NLD, LSU_RQ_SIZE - 1 - demand)`；预留 1 项紧急名额给 `head_incomplete_rob_idx`（`ld_head_bypass = (demand < LSU_RQ_SIZE) && head_incomplete_valid`）防止 `RC_HOLD` 死锁；STA 永不受限流。12nm 商用工艺 Tier 1 vs `w12`：面积 `187.94k → 188.39k µm²`（`+0.24%`），WNS `−0.60 → −0.61 ns`。

> **2026-12-03 `EXP-082 Wave 3`（并行 `select`/`cancel` + 轻量 9b `u_read_fw`）**：
> - `isu_iq_store.sv` 将 `slot_ready[i]` 改为纯 FF（`valid_q && !rr_active && !wait1_q && !wait2_raw && !wait3_raw`），不再在 `u_select` 前串联 `cancel`；改为与 `u_select` 并行导出 `slot_cn[i]`；
> - `isu_iq.sv` 在 `u_select` 后由 `port_cn = |(sel_onehot[p] & slot_cn)` 门控 `cand_valid[p] = sel_valid[p] && !issue_block && !port_cn`（对齐模型 `IssueQueue::comb_issue()`）；并新增预译码 1-bit `slot_fw_ok_q` 与轻量 `32:1 × 9b` 专用 `u_read_fw`（`grant_fw_ok` / `grant_fw_preg`），将快速唤醒从 138-bit `u_read` 主载荷多路器彻底解耦（`isu_wake_src.sv` / `isu.sv` 同步接入）。

> **2026-11-28 `rtl/iss-rr`（Wall #2 + Wall #5，合入 EXP-072 主线）**：
> - 适配 **ISS → RR → EX/LSU** 两拍及 L1 推测唤醒（`lf=7`）：`isu_iq_store` 新增每槽 `spec_t1_q` / `spec_rr_q`（1 拍 RR 停泊与取消恢复）、4 路 LSU L1 推测取消与基于既有 `byp*_q` + 2-bit `mul_byp*_q` 的 1 级 ALU 孙代 `fast_cancel_raw` 取消；`isu_wake_src` 新增 `fast_spec_q[ALU_NUM]` 并导出 `fast_cancel_valid/preg`；`isu_wake_mul` / `isu_wake_iter` / `isu_wb_gate` / `isu_fp_gate` 与 `isu.sv` 中的 `div_busy_eff` / `fdiv_cnt_eff`（及提前 2 拍 `exe2iss_div_wb_in2`）均支持基于 `spec_mask` 与 `lsu2iss_cancel_valid` 的取消/预留回滚；`isu_iq` 并行输出预译码独热 `grant_wb_cls1h` 直驱静态 `genvar` `isu_wb_gate`（取代 `wb_class` 重译码）；`lsu2iss_wake` 扩至 14 路（`3*LSU_LDU_COUNT + 2`）；
> - **Wall #5（0 周期变化）**：`isu_iq` 将每拍 `ttg_popcount(slot_valid)` 替换为寄存计数器 `used_q` / `ready_num_q`（仅 `flush_br` 拍切至寄存态 `popcount(slot_surv_br)`；附带仿真 `used_q == used_chk` SVA 断言），彻底切断 `dispatch → isu_alloc_chain → popcount → ready_num` 组合长链。

> **2026-11-26 `rtl/area-opt` 按队列定制载荷 + 统一命名**：
> - 6 个发射队列改用统一枚举 `IQ_INT0 / IQ_MEM / IQ_STD / IQ_BR / IQ_FP / IQ_INT1`，并按需裁剪每队列载荷与 `imm` 位宽（剔除各队列无关字段与死开关），发射队列总寄存器位宽净降 **−37.9%**，零周期变化。

## 1. 职责

发射单元：7 个物理发射队列（`IQ_INT0`、`IQ_LD0`、`IQ_LD1`、`IQ_STA`、`IQ_STD`、`IQ_FP`、`IQ_INT1`；原 64 项合并 `IQ_MEM` 拆分为 `2×20` load bank + `1×24` STA 队列）加一张唤醒网络。每拍做四件事：

1. 把分派来的 uop 放进队列（`dis2iss`），入队时叠加本拍已经发生的唤醒；
2. 每个发射口按能力从就绪、且在这个口上完成周期还空着的槽里选一个（最老优先或最低槽优先，见 5.1；完成周期的检查在选择之前，EXP-046），经过 FP 写口闸（`isu_fp_gate`）后发出（`iss2prf`），并预留它的完成周期；
3. 汇总唤醒通道（`iss_awake`，`WAKE_NUM = MAX_WAKEUP_PORTS = 21` 路）：PRF 写回的 load 唤醒、MUL / DIV / FP 的延迟唤醒、ALU 的快速唤醒；LSU 的 load 唤醒和取消另外直接进各队列；
4. 处理 flush、误预测杀死、分支掩码清除。

模型对应一个调度单元 `back.isu`（`Isu::comb_issue`，内部阶段 `ready → issue → awake → calc_latency_next → enq → flush`）。RTL 的子模块边界是为综合和复用划的，模型里没有对应的类。

## 2. 配置（`ttg_cfg_pkg` / `isu_pkg`，现行默认）

执行单元共 **16 个**，`ISSUE_WIDTH = 16`，所有发射口号与物理执行单元一一对应：

| 执行单元 | 个数 | 口号 | 能做什么 | 所属队列 |
| --- | --- | --- | --- | --- |
| ALU + BRU 类 | 6 | 0、1、4 / 2、3、5 | 都能做 ALU；0：+MUL +CSR；1：+DIV；2：+MUL +I2F；3：+I2F；4、5：+BRU +PC-ALU（共享 FTQ PC 读口，分支最老优先） | 0、1、4 属 INT0，2、3、5 属 INT1 |
| load 专用 AGU | 2 | 6、7 | LOAD | `IQ_LD0.p0`（口 6）、`IQ_LD1.p0`（口 7），0-mux 直连 |
| load 与 STA 共用 AGU | 2 | 8、9 | LOAD 或 STA，同一拍各做一条，**load 优先** | 口 8：`IQ_LD0.p1 > IQ_STA.p1`；口 9：`IQ_LD1.p1 > IQ_STA.p1`（2:1 mux） |
| STA 专用 AGU | 1 | 10 | STA | `IQ_STA.p0`，0-mux 直连 |
| STD | 2 | 11、12 | STD（口 11/12 完全对称，纯单源 `src2`，无 `PORT_NO_AMO` / 无 `src1`） | `IQ_STD`（双端并行选择） |
| FP | 3 | 13、14：FMA+FMISC（`PORT_NO_F2I` 屏蔽 FP→INT）；15：FDIV+FMISC（唯一支持 FP→INT `dest_en && !dest_fp`） | FP | `IQ_FP` |

内存三队列共同服务 `LSU_AGU_COUNT = 5` 个物理 AGU 口（`IQ_AGU_PORT_BASE = 6`）：口 6、7 由 `IQ_LD0.p0` / `IQ_LD1.p0` 独占直连（含本地 `ld_head_bypass`），口 8、9 由 `IQ_LD0.p1` / `IQ_LD1.p1` 优先占用、空余时回落 `IQ_STA.p1`（优先口 9 再口 8），口 10 由 `IQ_STA.p0` 独占直连，同拍最多发 5 条。

| 队列 | 槽数 | 入队 lane | 口数 | 备注 |
| --- | ---: | ---: | ---: | --- |
| INT0（`q0`） | 32（`IQ_INT_SIZE`） | 4（`IQ_INT_ENQ_WIDTH`） | 3 | 口 0/1/4；CSR/DIV 进 INT0，`Q4_MOD4` 4 组 mod-4 交织双端并行 3 口选择（Port 4 维持 32 项上三角年龄矩阵分支最老优先） |
| LD0（`q1`） | 20（`IQ_LD_SIZE`） | 4（`IQ_LD_ENQ_WIDTH`） | 2 | 口 6（AGU0 专用）+ 口 8（AGU2 共享）；20 项年龄矩阵 `O \|\| (O==L?H:L)`，受 `mem_ld0_budget` / 本地 `ld_head_bypass` 控制，`ready_num` 导出完整 `0..20` |
| LD1（`q2`） | 20（`IQ_LD_SIZE`） | 4（`IQ_LD_ENQ_WIDTH`） | 2 | 口 7（AGU1 专用）+ 口 9（AGU3 共享）；20 项年龄矩阵 `O \|\| (O==L?H:L)`，受 `mem_ld1_budget` / 本地 `ld_head_bypass` 控制，`ready_num` 导出完整 `0..20` |
| STA（`q3`） | 24（`IQ_STA_SIZE`） | 4（`IQ_STA_ENQ_WIDTH`） | 2 | 口 10（AGU4 专用）+ 口 9/8（AGU3/2 共享空闲回落）；24 项年龄矩阵 `O \|\| (O==L?H:L)`，`ready_num` 导出完整 `0..24` |
| STD（`q4`） | 24（`IQ_STD_SIZE`） | 4（`IQ_STD_ENQ_WIDTH`） | 2 | 口 11/12；纯单源 `src2`（`HAS_SRC1=0`），并行双端选择（`p0` 低→高、`p1` 高→低 + 单门碰撞消除，无 `PORT_NO_AMO`/`std0_amo_s1`） |
| FP（`q5`） | 32（`FP_IQ_SIZE`） | 4（`FP_IQ_ENQ_WIDTH`） | 3 | 口 13/14/15；口 13、14 `PORT_NO_F2I` 过滤 `dest_en && !dest_fp`，FP→INT 只走口 15；`Q4_MOD4` 4 组 mod-4 交织双端并行 3 口选择 |
| INT1（`q6`） | 32（`IQ_INT_SIZE`） | 4（`IQ_INT_ENQ_WIDTH`） | 3 | 口 2/3/5；I2F 进 INT1（口 2、3 有 I2F 能力），`Q4_MOD4` 4 组 mod-4 交织双端并行 3 口选择（Port 5 维持 32 项上三角年龄矩阵分支最老优先） |

其他：槽分配只看寄存的 valid 位；`IQ_NUM = 7`、`IQ_DISPATCH_WIDTH = 4`、`ISSUE_WIDTH = 16`、`MUL_MAX_LATENCY = 3`、`DIV_MAX_LATENCY = 17`、`FP_FMA_LAT = 6`（`FP_PORT_SLOTS = 7`、`FP_RAW_N = 35`）；`WAKE_NUM = MAX_WAKEUP_PORTS = 21`；`TAG_NUM = 416`；`FPW_CH = 8`。

## 3. 接口

信号组按模型的 `in` / `out` 端口命名：

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `dis2iss_req_valid[IQ_NUM*IQ_DISPATCH_WIDTH-1:0]` / `dis2iss_req_uop[IQ_NUM*IQ_DISPATCH_WIDTH*DIS_ISS_UOP_W-1:0]` | 分派的 uop（1D packed 扁平向量，`7×4=28` 活跃口）；`src{1,2,3}_busy` 是入队时"还在等这个源" |
| 入 | `lsu2iss_wake_valid/preg [3*LDU + 2]`、`lsu2iss_cancel_valid/preg [LDU]`、`lsu2iss_rq_active [LSU_RQ_IDX_WIDTH:0]` | LSU 的 14 路 load 唤醒、L1 推测唤醒取消与物理 `ReplayQueue[24]` 当前占用数 |
| 入 | `prf_awake_wake_valid/preg` | PRF 写回口的 load 唤醒 |
| 入 | `exe2iss_div_wb_in2`、`exe2iss_inflight_loads [3:0]` | EXU 口 1 DIV 提前 2 拍写回通告与 RR+EX 在途 load 总数（用于 `IQ_LD0/LD1` load 信用流控） |
| 入 | `rob_bcast_flush`、`rob_bcast_head_incomplete_valid / _rob_idx`、`dec_bcast_{mispred, redirect_rob_idx/flag}` | 全局 flush、ROB 最老未完成项（用于 `IQ_LD0/LD1` 本地紧急放行）、误预测及重定指向标 |
| 出 | `iss2dis_ready_num [IQ_NUM]` | 寄存态空闲数 `ready_num_q`：`INT0/STD/FP/INT1` 截断至 `0..4`，`LD0/LD1/STA` 导出完整 `0..20` / `0..20` / `0..24` 供分派负载均衡 |
| 出 | `iss2prf_valid / uop / src{1,2}_byp / src{1,2,3}_lsubyp / src{1,2}_wbbyp / spec_mask [ISSUE_WIDTH]` | 16 个发射口的发射结果、EXU/LSU/WB 旁路标记与 L1 推测掩码（进 `iss_rr_reg`） |
| 出 | `iss_awake_wake_valid/preg [WAKE_NUM]`、`iss_awake_cancel_valid/preg [ALU_NUM]` | 唤醒广播与 6 路 1 周期 ALU 孙代取消 |

## 4. 结构

```
 dis2iss[q][w] ─► isu_iq[q]（每个队列一个实例，参数：SIZE / DW / NP / QID / AGE_EN）
                    ├ isu_alloc_chain : CONTIGUOUS_REQ=1 直接输出寄存态 free_onehot 与 enq_slot
                    ├ isu_iq_store    : 每槽 valid / uop / wait1..3 / byp / spec / wbbyp / rf_rr 寄存器；8 路 L1/L2 直接 CAM
                    ├ isu_age_matrix  : 上三角反对称年龄矩阵（SIZE*(SIZE-1)/2 FF，启用队列：IQ_LD0(20)/IQ_LD1(20)/IQ_STA(24)/IQ_INT0(32)/IQ_INT1(32)）
                    └ isu_iq_select   : 每口选择（LD0/LD1/STA 零碰撞 O||(O==L?H:L)；STD 双端并行低/高；INT0/INT1/FP Q4_MOD4 4 组 mod-4 交织双端并行，INT Port 4/5 分支最老优先）
 isu_wake_src : 唤醒通道 = prf_awake | MUL 管线末级 | DIV 晚唤醒（exe2iss_div_wake_*） | ALU 快速唤醒 | FP 倒计时槽（35 槽）
 isu_wake_bus : 早到慢速唤醒位图（u_wake_int: 20 路→256b；u_wake_fp: 45 路→160b；已剔除晚到 LSU L1/L2 8 路）
 isu_wb_gate  : 完成周期预留（EXP-035）：按口移位忙表，叠加 DIV busy 与 FDIV 倒计时阻塞信号生成 cls_free（FP 口支持 T+1 顺序 rf_cancel 释放）
 isu_fp_gate  : FP 写口限制（EXP-032，`FP_WB_PORTS = FPRF_FPU_WR_PORTS = 2`，FP 口支持 T+1 顺序 rf_cancel 释放，不进入本拍组合闸）
 isu (top)    : 端口适配，本地维护 div_busy_q（口 1）与 fdiv_cnt_q（口 15）阻塞迭代单元重复发射，汇总三道闸并拼接 16 个物理口
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `isu_pkg.sv` | 277 | 队列、口（`IQ_AGU_PORT_BASE` 等）、`port_cap`（读 `dis_pkg::issue_port_cap`）；uop 结构；完成类与偏移；`cls_blockable`（含 DIV/FDIV 可阻塞类）与 `cls_wb_blockable`（单 `wb_gate` 测验用） |
| `isu.sv` | 770 | 顶层：端口适配、`IQ_LD0`/`IQ_LD1` `ReplayQueue[24]` 信用流控计算（`mem_ld{0,1}_budget`、`ld_bgt_tog_q`）与 `AGU 2/3` `LD > STA` 共享复用、LSU L1/L2 域预门控、`div_busy_q` / `fdiv_cnt_q` 跟踪及误预测杀死（`div_busy_eff` 解耦 `prf2iss_rf_cancel[1]`）、门控 `cls_free` 传入 `isu_iq` |
| `isu_iq.sv` | 770 | 一个发射队列（含 `NP`-bit 停泊口计数、入队寄存完成类位 `slot_cls_q`、`PORT_NO_PC`/`PORT_NO_F2I` 过滤、`port_ok`、`IQ_LD0/1` `ld_head_hit` 与入队低有效 `enq_wait*_n` / `enq_wake*` 唤醒解耦） |
| `isu_iq_store.sv` | 816 | 按 IQ 类型参数化裁剪的槽存储与次态（`free_hit` 预选写数据 mux、8 路 L1/L2 直接 CAM 唤醒与入口单级 `NOR2` 合流 `enq_wait*_eff = ~(enq_wait*_n \| enq_wake*)`） |
| `isu_iq_select.sv` | 147 | 每口的选择（`LD0/LD1/STA` 零碰撞 `O \|\| (O==L?H:L)`、`STD` 双端并行、INT 分支最老优先、FP 最低槽） |
| `isu_alloc_chain.sv` | 68 | 入队分配（支持 `CONTIGUOUS_REQ=1` 左对齐契约，输出寄存态 `free_onehot`） |
| `isu_age_matrix.sv` | 81 | 上三角反对称年龄矩阵（`SIZE*(SIZE-1)/2` 位 1D 打包 FF，下三角取反读出） |
| `isu_wake_src.sv`、`isu_wake_mul.sv`、`isu_wake_iter.sv`、`isu_wake_compact.sv`、`isu_wake_bus.sv` | 235、103、102、38、61 | 唤醒网络 |
| `isu_wb_gate.sv`、`isu_fp_gate.sv` | 115、205 | 完成周期预留、FP 写口限制（组合闸与 `rf_cancel` 解耦；FP 口 `13..15` 在次态 `always_ff` 执行 T+1 顺序 `rf_cancel` 预留释放） |

状态：各队列 `valid_q / core_q`、uop 各字段寄存器（拼成组合的 `uop`）、`wait*_q`；MUL 唤醒管线；DIV/FP 倒计时；年龄矩阵（`IQ_MEM` / `IQ_INT0` / `IQ_INT1`）；`isu_wb_gate` 移位忙表；`isu_fp_gate` 计数环；以及 `isu.sv` 内的迭代单元占用寄存器：`div_busy_q`（+ `rob_idx/flag`，+ `spec_mask`，由口 1 授予 DIV 置 1，`exe2iss_div_wb_in2`、flush、误预测杀死或 L1 推测取消时清 0）与 `fdiv_cnt_q`（5 位，+ `rob_idx/flag`，由 `grant_valid[FP_LAST]`（口 15，`ISSUE_WIDTH - 1`）载入操作延迟、每拍减 1）。

## 5. 一拍内的数据流

### 5.1 选择与发射（只读寄存器）

1. `slot_ready = valid & !wait1 & !wait2 & !wait3`。
2. `isu.sv` 把 `isu_wb_gate` 的 `cls_free` 同本地 `div_busy_q`（口 1 阻塞 DIV 类，即 `wb_class` 2、3）、`exe2iss_div_wb_in2`（DIV 提前 2 拍的写回预告，这拍口 1 的所有类都不放行，`isu.sv` 的 `iss_cls_free = wb_cls_free && !exe2iss_div_wb_in2`）与 `fdiv_cnt_q != 0`（口 15 阻塞 FDIV / FSQRT 类 4..7）组合成 `iss_cls_free`；`isu_iq` 内由 `port_ok[p][i]` 直接屏蔽会碰撞写回、忙碌或不满足口约束（`PORT_NO_PC` / `PORT_NO_F2I`）的槽。
3. 取法：`IQ_LD0`/`IQ_LD1`/`IQ_STA` 三路并行计算 `O = oldest`、`L = first_low`、`H = first_high`，`p0 = O`、`p1 = has_two ? (O==L ? H : L) : 0`；`IQ_LD0`/`IQ_LD1` 在本地施加 `mem_ld{0,1}_budget` 与 `ld_head_bypass`，直连 `AGU 0/1` 并经 `ld{0,1}_sel_valid[1]` 与 `IQ_STA.p1` 共享 `AGU 2/3`；`IQ_STD` 双端并行 `first_low || first_high` + 单门冲突消除（口 11/12 完全对称）；`IQ_INT0`/`IQ_INT1`/`IQ_FP` 采用无状态 `Q4_MOD4` 4 组 mod-4 交织双端并行 3 口选择（`p0` 最低有效组最低位、`p1` 最高有效组最高位 + 单门 `same_slot` 消重、`p2` 经 4×8-bit 局部重叠掩码 + `ttg_first_set(8)` 择出未撞 `p0/p1` 的端点；`IQ_INT0`/`IQ_INT1` Port 4/5 仍保持分支最老优先）。
4. `cand_valid[p] = 有选中 & !issue_block`、`grant_valid[p] = cand_valid & fp_ok[p]`（不再有 `fu_ready` 过滤，被闸拒绝时本拍不发射）。
5. 授予后按完成类预留写回周期与 FP 写口，并于时钟沿更新 `div_busy_q` 与 `fdiv_cnt_q`。

### 5.2 唤醒

授予生成延迟唤醒请求（MUL 进管线、DIV / FP 进倒计时槽，下拍起可见）和快速唤醒（6 路单周期 ALU 授予直接在本拍广播，仅整数域）。为压缩 `select → grant → wakeup` 关键环路深度，唤醒网络按**数据域**与**快慢路径**拆分：

1. **慢速唤醒（早到源，集中位图 `isu_wake_bus`）**：PRF 写回 load 4 路（`LSU_LOAD_WB_WIDTH`）、MUL 2 路（`MUL_UNITS`）、DIV 1 路（`DIV_UNITS`）、FP 延迟唤醒（`FP_RAW_N = 5 × 7 = 35` 路进 `u_wake_fp`，仅末 FP 口 15 的 7 路进 `u_wake_int`）、LSU L3 4 路与 WBP 2 路：`SLOW_INT_N = 20`（256b 位图）、`SLOW_FP_N = 45`（160b 位图）；
2. **晚到 LSU 直接 CAM 唤醒（8 路）**：LSU L1 推测 4 路（`[0..3]`）与 L2a/L2b 4 路（`[8..11]`，`lsu_l2_wb_valid`）绕开 `u_wake_int`/`u_wake_fp` 慢位图，在 `isu` 顶层按域预门控为 `lsu_l{1,2}_{int,fp}_v` 后在槽内与入队路径直接复用既有 8 路 L1/L2 比较器并行清零 `wait*_d`（零新增比较器）；
3. **快速唤醒（6 路 ALU 授予）**：`fast_valid[FAST_UNITS]` / `fast_preg[FAST_UNITS]` 低 `INT_W = 8` 位不经位图展开，直接广播至监听整数域的队列槽位做 6 路 8 位并行 CAM；
4. **按队列裁剪源与域**：INT0/INT1 仅整数域且无 `src3`；MEM 仅整数域且仅 `src1`（无 `src2`/`src3`）；STD 纯单源 `src2` 双域（`HAS_SRC1=0`、无 `src1`/`src3`）；FP 仅浮点域（3 源，完全不接 6 路快速唤醒）。本拍授予的槽的寄存器状态不受本拍唤醒影响（模型先 issue 后 awake）。

### 5.3 入队

`isu_alloc_chain`（`CONTIGUOUS_REQ = 1`）：利用 `dispatch_iq_req` 左对齐紧凑入队契约（`enq_valid[r] |-> enq_valid[r-1]`），用寄存态 `~slot_valid` 经 `ttg_pick_k` 预计算 `free_onehot[0..DW-1]`，直接作为槽内全部 `DW:1` 入队数据 mux 的选择端（`free_hit`），仅在末级由单门 `write = |(free_hit & enq_valid)` 门控写使能。入队的 uop 将低有效单级 `NAND3` `enq_wait*_n = !(enq_valid & src*_en & (src*_busy | e*_cancel))` 与本拍早到唤醒 `enq_wake*`（仅慢速 + LSU L1/L2，**不含 6 路晚到 ALU 快唤醒**，昆明湖 `EnqEntry` 延迟快唤醒）解耦送入 `isu_iq_store`，在 `u_store` 入口经单级 `NOR2` 合流为 `enq_wait*_eff = ~(enq_wait*_n | enq_wake*)`；入队 lane 同时在 `isu_iq` 侧寄存 4 路 `prev_enq`（5-bit 槽号 + INT 源 `v/8b preg`），于 `T+1` 拍比对 `fast_prev_valid/preg` 输出 `prev_enq_fast{1,2}[SIZE-1:0]` 至 `isu_iq_store` 同步唤醒 `wait*_d` 并置位 `wbbyp*_d`，彻底切除 `fast_preg → enq_wake → free_hit → wait_q` 关键尾链。

### 5.4 flush

`flush_all` 清所有 valid 和延迟唤醒；`flush_br = mispred & !flush`：比 `flush_rob_idx/flag`（被预测错的分支）更年轻的项被杀（`ttg_util_pkg::ttg_rob_younger`，9 位 `{rob_flag, rob_idx}` 循环年龄比较；本拍入队的也同样检查）。`issue_block = rob_flush | mispred` 阻止本拍发射。

### 5.5 ready_num

由寄存计数器 `used_q`（与 `used_d` 同步计算并打一拍至 `ready_num_q`）给出 `min(SIZE - used_q, 入队 lane 数)`。正常拍 `used_d` 先预计算 `used_base = used_q - grant_free_cnt_q`，再叠加 `popcount(enq_valid) - popcount(rr_park_ret)`（`NP`-bit 停泊口计数，取代 64b/32b `slot_rr_ret` 归约）；`flush_br` 拍切至下拍 `flush_br_q` 基于寄存态 `slot_valid` 的 `popcount`。

## 6. 关键路径与深度

单模块（`synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`）：main `isu` **88 层**，约 95.7 万单元。EXP-046（2026-11-19）：只改忙表（移位寄存器）945,443 单元、88 层；加上选择前查完成周期（入队时寄存类位）948,874 单元、89 层（第一版每拍解码类：1,015,056 单元、100 层；第二版去掉解码但仍每拍解码 `uop_q.op`：948,366、93 层）。main 的最长路径：

| 层 | 内容 |
| --- | --- |
| 0 – 9 | INT1 队列某槽的 `uop`（由 `core_q` 等寄存字段拼成）→ 候选 `candidate`（能力匹配、就绪、被前面口选走） |
| 9 – 58 | 选择（`first_set` 前缀）→ 读出被选 uop → FU 就绪 / 闸 → `grant_valid` / `iss2prf_valid` |
| 58 – 72 | 授予 → 唤醒通道（快速唤醒、延迟唤醒请求）→ `woken` 位图 |
| 72 – 88 | `woken[src_preg]` 查表 → 内存队列槽 63 的 `wait3_d` |

也就是"选择 → 授予 → 唤醒 → 下一拍的就绪"这一整条环，是发射队列固有的关键环路。本轮降深度的改动（均不改变周期）：

| 改动 | 提交 | 作用 |
| --- | --- | --- |
| 入队分配改成并行秩匹配 | `0593e8b` | 原来是 NREQ 个 find-first 串起来 |
| 年龄矩阵代替锦标赛比较 | `fae3f37` | 内存队列"最老优先"选择的深度 |
| 分配不再等本拍的发射结果 | `0e82d3f` | 原来由 `IQ_SAME_CYCLE_REUSE` 开关选，2026-11-18 开关删除，直接写成 `free = ~slot_valid`（模型里仍有 `CFG_IQ_SAME_CYCLE_REUSE`） |
| 完成类闸 | `ff11fc3` | 完成周期预留和 FP 写口闸按"完成类"（11 类，偏移是类的常量）查表，不再先解码被选 uop |
| FP 闸无链 | `871437e` | 一个候选能否拿到写口只看前面候选的授予 |
| 选择只在能力重叠的口之间串联 | `isu_iq_select.sv` 现行写法 | load 口和 STA 口各选各的 |
| 忙表改成每口移位寄存器、偏移最长的类恒空 | `exp/wb-presel`（EXP-046） | 单元 −1.2%，深度不变 |
| 选择前查完成周期用入队时寄存的类位 | `exp/wb-presel`（EXP-046） | 不在选择路径上解码操作码 |
| INT 队列并行选择 | `1db84c7`，**已回退** `ad24170` | 稀有操作类各取最低槽的做法改变了调度，周期对不上，不采用 |

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- `dbg` 调试元数据、`getenv` 调试输出；`Assert` 类检查（队列溢出、延迟唤醒槽不足、端口冲突）：RTL 里只保留了分配溢出的仿真断言（`isu_alloc_chain`，`ifndef SYNTHESIS`）；
- `wake_matrix_src1/2/3`（preg→槽位图，`IssueQueue.h`）是模型的软件加速结构，RTL 用 `TAG_NUM` 位的唤醒位图 + 每槽按 `src_preg` 查表，行为等价；
- `busy` 与 `en` 合并成 `wait`；
- 调度策略：内存队列每种能力的第一个口取最老、其余取最低槽（`isu_iq` 参数 `AGE_EN = (q == IQ_MEM)`，带年龄矩阵）；其他队列取最低槽。模型里原来的选择开关 `CFG_ISSUE_OLDEST_FIRST` / `CFG_ISSUE_OLDEST_QUEUES` 已删除，固定为同一策略；
- 快速唤醒里的 `op != UOP_LOAD && op != UOP_STA`（模型 `Isu.cpp:242`）：RTL 不判。每个口只选自己能力范围内的槽，而有快速通道的口 0..5 的能力掩码里没有 `UOP_LOAD`（第 3 位）和 `UOP_STA`（第 4 位），这两种 uop 不可能在这些口被授予。

- EXP-046：模型的 `ISS_REF_*` / `ISS_LOST_*` PMU 事件只在模型里。模型的忙表仍是 64 项环（`WbBusy`），RTL 是按口长度的移位寄存器，行为相同（`tests/wb_gate` 对照）。

RTL 与模型保持一致的细节（读模型时容易误判为 bug）：

- `countdown == 0` 的 DIV / FP 槽在当拍广播后立刻释放，同拍新发射的可以复用；
- 延迟唤醒广播用当前拍状态，不受本拍误预测影响（被错误路径杀掉的 MUL / DIV 也会广播一次）；
- 溢出时 RTL 丢掉多出的请求，不报错（分派受 `ready_num` 流控，不会发生）。

配置相关的有意差异：RTL 只有现行这一种配置（load 与 STA 合并成一个内存队列，没有独立的 STA 队列）；两个 INT 队列、内存队列的最老优先、不等本拍发射的槽分配、共用 AGU 在模型里是编译期开关（`CFG_INT_CLUSTERS`、`CFG_IQ_SAME_CYCLE_REUSE`、`CFG_LSU_AGU_SHARED`；`CFG_MEM_MERGE`、`CFG_ISSUE_OLDEST_FIRST/QUEUES` 已删），这些开关在模型里的默认值就是 RTL 配置，参考周期用默认配置的模型生成。

## 8. 验证

- **`rtl/isu-3color` 等价、整核对齐与 12nm 商用工艺 DC 实测（2026-12-27）**：
  - 新增 `tests/isu_3color_eq/run.sh --fault-inject`：`sim`（`--assert --x-initial unique`）与 `-DSYNTHESIS`（`--x-initial unique`）均 **359,997 次 `Q4_MOD4` 随机校验**（含 `82,757` 次 `slots 0..7` 3-way 满载零碰撞校验）+ **4,000 次 `EnqEntry` 状态机校验**（`defer=4000`、`wbbyp=2016`、`IQ_STD` FP 保护 `4000`）**0 失配**；4 项故障注入（`f1_same_slot`、`f2_lo_eq0`、`f3_pe_wake`、`f4_pe_wbbyp`）全部运行时捕获（`rc=1`）；同步更新 `tests/isu_iq_select/run.sh 200000` 全通（7 队列 sim/`-DSYNTHESIS` + 2 FI）。
  - 全仓 `lint.sh`（42 目录 + `lint_chip` + `lint_soc`）`0` 告警、`doc_lint.py` `0` 错、`make cfg` `0` diff；8T `core_tb`（`SOC_FM=1 SOC_PMU=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）`fm_gate.sh` **91/91 PASS（0 周期偏差）**；`trace-model` `make all check` + `192/192`（`baseline`/`nopf`/`c`）+ `DEBUG=1` Assert `62/62` 全通。
  - 12nm 商用工艺真实 DC（4C 标准 `compile_ultra`，`0.667 ns`，`ULVT=0`，`CHAR_TCL_MISSES=0`，7/7 IQ 100% 活跃）：单组基线口径下面积 `111,369.43 → 111,075.65 µm²`（`-0.26%`，`+408` FF）、TNS `-7,941.88 → -7,888.76 ns`、DRC `0/0`；加 `group_path -name REG2REG` 解除外部 `-0.46 ns` `iss2dis_ready_num` 边界墙遮蔽后，内部 **`reg2reg` CPL `1.05–1.06 ns → 0.83 ns`（WNS `-0.45 → -0.22 ns` / `+230 ps` vs `out_isu_new_v2`、`+250 ps` vs `w5b`）**，`prev_enq` 在 Top-50 中 `0/50`，总面积 `113,148.11 µm²`（`+1.60%`），`clk` TNS `-7,443.47 ns`（`-498 ns`）。
- **`rtl/isu-0cyc` 全模块等价与 12nm 商用工艺 实测（2026-12-13）**：
  - 新增 `tests/isu_0cyc_eq/run.sh`（冻结 `main 2f1a3a2` 完整 `isu` 快照并排对拍）：普通仿真（`--assert --x-initial unique`）与 `-DSYNTHESIS`（`--x-initial unique`）均 **200,000 拍 0 失配**（覆盖 `2.08M` 次入队、`1.49M` 次发射、`76.6k` L1 / `51.4k` L2 / `25.4k` L3 / `25.7k` WBP 唤醒、`319.4k` RF 取消、`18.8k` LSU 取消、`727` 分支冲刷）；4 项刀口故障注入（`k1`/`k2`/`k4`/`k5`）全部在 1–22 拍内被运行时抓出（`exit code 1`）；`tests/isu_iq_select/run.sh 200000` 全通。
  - 12nm 商用工艺 真实 DC Tier 2c（4 核标准 `compile_ultra` + DRC，`CHAR_TCL_MISSES=0`，同约束对照 `2f1a3a2`）：`isu` WNS **`−0.6528 → −0.5955 ns`**（**+57.3 ps**，超过原整块 `Orig −0.6164 ns`），`reg2reg −0.58 → −0.57 ns`，TNS **`−16,661.02 → −13,362.88 ns`**（**−19.8%**），面积 **`138,119.91 → 128,912.76 µm²`**（**−9,207.2 µm² / −6.67%**，Comb `−6,642 µm²`、Noncomb `−2,565 µm²`），`lsu2iss_wake_*` 在 Top-100 中由 `43/100` 降至 **`0/100`**；`back_top` Tier 2b `--pt-only` 拼装中 `u_isu` 涉及路径由 `Orig 42/100` / `T2B-Base 100/100` 降至 **`0/100`**。
- **最新整核门禁（2026-12-02，`EXP-079 main`，`3b54312`+`c5f9d48` 底座）**：全仓 `lint`（41 目录）+ `lint_chip` + `lint_soc` 0 告警/错误；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `fm_gate` **78/78 PASS**（相对 `trace-model 2197f4f` 0 周期偏差）；`soc_gate`（w64+w128）**11/11 PASS**；`eda` Linux 26 窗对齐 **26/26 PASS**（共 `132,600,077` 条指令，0 FM 不一致，PT/UP 指纹全等）；12nm 商用工艺 Tier 1（`compute-node`，`0.50ns`，`PT_LINK_STATUS=1`）：`isu` 面积 `184,043.98 → 188,887.02`（**+2.63%**，`Seq 31,377 → 32,065`，源于 `IQ_STD 16→24` 扩容），`Leaf 731,034 → 752,080`、32 层、WNS `−0.94 → −0.96 ns`、TNS `−16,411.92 → −16,887.54`。
- **EXP-072 整核门禁（2026-11-28，`rtl/exu-clean`）**：`lint_chip` & `lint_soc` 0 告警；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1` `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 全通；Linux 26/26 窗对齐；SPEC06 INT 386/386 `geomean +0.144%`（`ISS_REF_AGU` 由 `130,716.5` 降至 `0`）。
- **EXP-046（`exp/wb-presel`）**：`tests/wb_gate`（`run.sh <工作目录>`）：`wrap.sv` 把忙表和 `isu_pkg` 的类表（偏移、每口服务的类）一起导出，`check.py` 随机 3 万拍对照模型的 `WbBusy`，同时检查 `port_ok`（2026-11-28 起 `isu_wb_gate` 不再输出它，由 `wrap.sv` 从 `cls_1h` 与 `cls_free` 自己算）和每口每类的 `cls_free`：0 不一致；植入错误（类 0 的 `cls_free` 恒 1）后 24140 拍不一致。原来的测试驱动的是已删除的 `off` 输入，在 main 上编译不过，这次一并改写。整核：`fm_gate` 67/67 逐条对函数模型无不一致，周期对模型（trace-model `exp/wb-port` `60aa7e8` 的 `CFG_WB_PRESEL=1`，合入版里这是唯一行为，RVC=1 构建，程序用 `build_tests.sh` 的 rv64ima 版）67/67 相等（合入 `exp/llc-plru` 后的集成分支，参考周期 `scripts/ref_cycles.txt` 用 `LSU_PIPE_NOWD=1` 生成；早先记录的"crc32 RTL 2196 / 模型 2199"是生成参考时没关模型的 LDQ / STQ 看门狗造成的误判，`tm_cycles.sh` 现在默认关掉它）。

- **门禁**：`scripts/fm_gate.sh` 77 个程序，每条提交对比函数模型，周期对 `scripts/ref_cycles.txt`（`scripts/regen_refs.sh` 由模型默认配置生成）：77/77 通过（最近一次 rtl 73761fa，2026-11-28），周期逐个相等。
- **Lint**：`scripts/lint_chip.sh` 0 告警。
- **`tests/isu_iq_select`**（fe-2ahead 新增）：`run.sh [向量数，默认 200000]` 用 Verilator 编 `eq_top.sv`，对 `IQ_NUM = 6` 个队列各按 `isu.sv` 实际用的参数（`SIZE`、口数、`AGE_EN`）实例化现行 `isu_iq_select` 和改写前的副本 `isu_iq_select_ref.sv`，随机 `slot_ready` / `port_ok` / 年龄矩阵逐拍比较选择结果，输出 PASS 或第一个不一致。用于验证去掉 UNOPTFLAT 的每口生成块改写（见第 10 节 2026-11-28）。
- **`tests/fp_gate`**：`run.sh <工作目录>` 用 Verilator 编 `isu_fp_gate`（`-DFP=1` 生成的 `ttg_cfg_pkg`），`check.py` 对照参考的 FP 写口预留。
- 分配链、年龄矩阵没有单独测试，靠整核周期逐拍相等和 Linux 启动。旧体系的 trace 回放 + 随机 trace + 变异检查（spec/、`tests/isu`）已随 `spec/` 一起退役，旧的变异表在本文件的 git 历史里（`git log -- docs/modules/isu.md`）。

## 9. 参数与开关速查

`IQ_INT_SIZE`、`IQ_INT_ENQ_WIDTH`、`IQ_LD_BANKS`、`IQ_LD_SIZE`、`IQ_STA_SIZE`、`IQ_LD_ENQ_WIDTH`、`IQ_STA_ENQ_WIDTH`、`IQ_LD_READY_NUM_WIDTH`、`IQ_STA_READY_NUM_WIDTH`、`IQ_MEM_SIZE`、`IQ_MEM_ENQ_WIDTH`、`LSU_AGU_SHARED`、`IQ_STD_*`、`FP_IQ_*`、`FP_WB_PORTS`（`isu_pkg`，EXP-032）。LSU 推测唤醒与取消总是开（原 `LP_L2[3]`，已删除）。`ttg_cfg_pkg.sv` 由 `make cfg`（`harness/tools/gen_cfg_pkg.py`，从 trace-model `include/config.h`）生成，不手改。

## 10. 变更记录

- 2026-12-28（`rtl/w10-isu-varb`，`Q4_MOD4 + EnqEntry + Cut ①②` 变基至 Wave 9 `eee98e6`）：在已合入 Cut ①②（Var A）的 Wave 9 `main` 上零冲突变基 `Q4_MOD4 + EnqEntry`（0 死开关、`make cfg` 0 diff、`doc_lint` 0 错）；全仓 `lint`（42 目录 + `lint_chip` + `lint_soc`）`0` 告警（`0 VER-721`）、`tests/isu_3color_eq --fault-inject`（4/4 FI）、`tests/isu_iq_select 200000`、`tests/wb_gate`（30k 拍 0 失配）、8T `core_tb`（`FM+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（0 周期差）**、`act_gate` **174/174 PASS**；Wave 9 `isu_char.tcl` 4C 12nm `REG2REG` DC 复核 **`CPL 0.72 ns / WNS −0.10 ns / TNS −494.25 ns`、`CHAR_TCL_MISSES=0`、`0/0` DRC**。
- 2026-12-27（`rtl/isu-3color`，`Q4_MOD4` 4 组 mod-4 交织双端并行 3 口选择 + 昆明湖 `EnqEntry` 延迟快唤醒）：① `isu_iq_select.sv` 为 `IQ_INT0(32)` / `IQ_INT1(32)` / `IQ_FP(32)` 新增 `g_q4_mod4`（彻底消除 3 口串行 `taken` 链，0 额外 FF，Port 4/5 维持最老 `OP_MASK_BR` 优先）；② `isu_iq.sv` 在 `g_enq` 剔除 6 路快唤醒 `e1_fast_m`/`e2_fast_m`，新增 4-lane 寄存 `prev_enq` 旁路于 `T+1` 比对 `fast_prev_valid/preg` 导出 `prev_enq_fast{1,2}` 至 `isu_iq_store.sv` 同步清零 `wait*_d` 并置位 `wbbyp*_d`（保证 `prf.sv` `wbbyp` SVA 100% 成立）；③ 同步更新 `tests/isu_iq_select/isu_iq_select_ref.sv` 并新增 `tests/isu_3color_eq/`（100k 随机 + sim/`-DSYNTHESIS` + SVA + ≥3 故障注入）。
- 2026-12-26（`rtl/lp-amo`，Candidate 2）：`isu_iq.sv` / `isu_iq_store.sv` 新增 `HAS_SRC1 = (QID != IQ_STD)` 彻底删除 `IQ_STD` 全部 `src1` 寄存器/唤醒/取消/旁路栈及 `PORT_NO_AMO` / `std0_amo_s1` / `f_is_atomic` / `f_func7` / `f_func3`，同步删除 `IQ_LD0/LD1` 冗余 5-bit `f_func7`（`f_is_atomic` 唯一标识 `AMO.LR`）。
- 2026-12-26（`rtl/fp160-banked`，EXP-121 `FPRF=160 + 2B×4R + 4B×2W_sh_2fpu`）：`isu_pkg::FP_WB_PORTS` 绑定 `FPRF_FPU_WR_PORTS = 2`；`isu_iq_store`/`isu_iq` 开启 `IQ_FP` `HAS_RF_PARK = 1`、新增 `slot_lsubyp3`/`iss2prf_src3_lsubyp` 及 `IQ_STD` FP `src2` 停泊项，自动扩宽 `u_wake_fp` 与 FP `preg` 至 `160b/8b`；`isu.sv` 新增 `fdiv_rf_park_q`（与 `fdiv_cnt_eff` 组合解耦，次态防死锁清零）并接线 `IQ_FP` `grant_rf_park` 至 `isu_wake_src`；`isu_wb_gate`/`isu_fp_gate` 为 FP 口 `13..15` 新增仅在时钟沿次态触发（`!flush_all && !spec_cancel && rf_cancel`）的 T+1 顺序预留释放，零组合路径串入 `select`。

- 2026-12-20（`rtl/w5b-be-prf-dis-isu-ren`，Wave 5 `W5-B`：`W5-9` + `F10`，纯 0-cycle）：全部改动收敛于 `isu_iq_store.sv`（不改外部端口与 `isu_iq.sv`）：① 实施 `F10` 逐队列载荷精简（−2,432 live FF）：`LD0/1`/`STA`/`STD` 常量 `op`（−440 FF），`FP` `op` 5b→2b（−96 FF），`INT0` 将 `UOP_CSR` 的 `csr_idx` 复用至 `imm[31:20]` 并裁掉 `f_csr_idx` 触发器（−384 FF），`FP` `imm` 17b→8b（−288 FF），`LD`/`STD` `func7[6:2]` 5b 与 `STA` 1b `is_sc`（−272 FF），`STD` `func3` 3b→1b（−48 FF），`STA`/`STD` 去 `stq_flag`（−48 FF），按域精简 `HAS_FP_FL`（−328 FF），按域精简 `INT=8b`/`FP=7b` `preg`（−464 FF），`LD`/`STA` 常量 `src1_en=1`（−64 FF）；② 以 `generate if` 守卫恒 0 的 `spec2/spec3`（`HAS_SRC2/3=0`）与 `rf_rr_q`（`HAS_RF_PARK=0`）寄存器（−1,824 const-0 FF）；③ 时序修复：对 `woken_slow_int` 查表做两级 `16×16` 预译码因子化（`s2_hi_oh` × `s2_lo_oh`）、对 `SRC2_DOM==2`（`IQ_STD`）分离 INT 与 FP 唤醒支路并以单一 `s2_is_int` 选择、将晚到 `s1_fast`/`s2_fast` 下推至 `wait*_d` 末级门；均附 `ifndef SYNTHESIS` SVA 不变量检查。12nm 商用工艺 Tier 2c DC（`ULVT=0`，`isu_char.tcl`，`CHAR_TCL_MISSES=0`，对比 `w4b_be_dc/isu`）：WNS `−0.49 → −0.51 ns`（`dis2iss_req_uop[1781] → g_iq[3] wait1_q`）、r2r `−0.46 → −0.47 ns`（注：`g_iq[6]` 为 `IQ_INT1`、`g_iq[5]` 为 `IQ_FP`）、TNS `−8,829.94 → −8,302.63 ns`（`−527.3 ns / −5.97%`）、面积 `108,156.90 → 103,090.01 µm²`（`−5,066.89 µm² / −4.68%`；`Noncomb 20,663.01 → 19,351.04 µm²`，`Seq 23,421 → 21,929` `−1,492` FF）、DRC `0/0`；`eq_isu` 50k×6 IQ（`-DSYNTHESIS`）+ 2/2 注入通过，`w2_prf_isu_eq`、`lint` 0、`fm_gate` 78/78（0 周期差）。
- 2026-12-16（`rtl/w2-prf-isu`，对齐 `trace-model exp/w2-prf-isu @ 7dad2ea`，P0-3 Wall B 解耦）：`isu_wb_gate` 与 `isu_fp_gate` 删除 `rf_cancel`/`*_rf_park` 端口与 `spec_rf_q`（仅响应 LSU `cancel_valid`，RF 冲突时保守移出写回预留）；`isu.sv` 将 `div_busy_eff` 与 `prf2iss_rf_cancel[1]` 解耦并仅在次态 `div_keep` 清除 `div_busy_q`（防死锁）；彻底切断 `iss_rr → prf_bank_arb → prf2iss_rf_cancel → wb_gate/div_busy_eff/fp_gate → IQ select → fast_wake` 组合长链；SPEC06 INT 386/386 `−0.02%`。

- 2026-12-15（`rtl/isu-par-sel`，对齐 `trace-model exp/isu-mem-g2 @ 82a3e9b`）：将 64 项统一 `IQ_MEM` 拆为 `IQ_LD0(20) + IQ_LD1(20) + IQ_STA(24)`（`IQ_NUM=7`，统一 `IQ_DISPATCH_WIDTH=4`、28 活跃入队口），改用零碰撞 2 口并行选择 `O || (O==L?H:L)`（年龄矩阵 FF `2,016 -> 656`）、选前静态 `ld0_budget`/`ld1_budget` 拆分（1-bit `ld_bgt_tog_q`）+ 本地 `ld_head_bypass` + 共享 `AGU 2/3` 2:1 仲裁（+ 1-bit `sta1_on_agu2_q` 路由 `rf_cancel`）；`IQ_STD(24)` 改用纯并行双端选择（`first_low || first_high` + 单门碰撞/`std0_amo_s1` 互斥）；`IQ_INT0`/`IQ_INT1`/`IQ_FP` 不变。

- 2026-12-13（`rtl/isu-0cyc`，纯 0-cycle 四刀合一时序与面积重构）：① 刀 1：8 路晚到 LSU L1/L2 绕开 `u_wake_int`（`28→20`）/ `u_wake_fp`（`53→45`），顶层域预门控 `lsu_l{1,2}_{int,fp}_v` 并在槽/入队复用既有 8 路比较器（零新增比较器，WBP 留集中位图以保护共享 `u_lsu→u_dis` 总线负载，晚到 `src*_busy` 置 `enq_wait*` 最外层）；② 刀 2：`u_rr_cnt` 降为 `NP`-bit 停泊口计数并预计算 `used_base`/`free_base`；③ 刀 4：`isu_alloc_chain` 新增 `CONTIGUOUS_REQ=1` 导出寄存 `free_onehot`，全入队数据 mux 改 `free_hit` 预选；④ 刀 5：`isu_age_matrix` 上三角反对称压缩（`6,144 → 3,008 FF`，净省 3,136 FF）；刀 3 并行 Pick-K 经 12nm 商用工艺 真 DC 消融退化 `150–210 ps` 已剔除。12nm 商用工艺 Tier 2c：`isu` WNS `−0.6528 → −0.5955 ns`（+57.3 ps）、TNS `−16,661 → −13,363 ns`（−19.8%）、面积 `138.12k → 128.91k µm²`（−6.67%）。
- 2026-12-02（`EXP-081`，核心时序 Wave 2）：① `isu_iq_store` + `isu` + `back_top` + `lsu`/`lp_core`/`lp_wake` 将 4 路 9-bit `match_cancel` CAM 替换为每槽 2 级 4-bit 槽位掩码 `spec*_t1_q`/`spec*_t2_q`（与 4 路 `lsu2iss_cancel_valid` 按位与即可判定取消，0 周期变化）；② `isu_iq` 将 `grant_free` 扣减延后 1 拍寄存为 `grant_free_q`（对齐 `trace-model` `IssueQueue::grant_free_prev_`），并将 `flush_br` 时的 `popcount(slot_surv_br)` 延后至下拍 `flush_br_q` 对寄存态 `slot_valid` 计数（附 SVA 断言，消除 `flush_br` 64b `u_br_cnt` 组合链）；③ `isu_pkg` 参数化 `FP_PORT_SLOTS = FP_FMA_LAT + 1`（适配 `FP_FMA_LAT = 6`，`isu_wake_src`/`isu` 同步）。12nm 商用工艺 真实 DC（worst-case 角, `0.50ns`）：`isu` 关键路径 **`1.01 → 0.88 ns`**（WNS `−0.57 → −0.43 ns`，~**1.14–1.15 GHz / +16.1% Fmax**），面积 **`175.43k µm²`**。
- 2026-12-02（`rtl/be-timing-w1`，后端时序 Wave 1a）：① `isu_wake_iter` 新增 1-bit 预寄存 `wake_v_q`（由 `counting && !old_killed && !spec_cancelled && !flush_all && (count_q == 1)` 置位，配合最小 FP 延迟 ≥ 2 保证 `count_q == 0` 时 `spec_mask_q == 0`，加仿真断言 `!(req_valid && req_countdown == 0)`）；② `isu.sv` 构造整数慢速唤醒表 `u_wake_int` 时结合 `EXP-079` 的 `PORT_NO_F2I`（仅末 FP 口 `ISSUE_WIDTH - 1` 可写整数寄存器，加上端口 2、3 仅作 `I2F`），只接入末 FP 口对应的 5 个 `FP_RAW` 槽位、裁剪其余 20 路死槽（使 `SLOW_INT_N` 由 46 降至 **26**），并加仿真断言验证被裁剪槽永不携带整数寄存器号（0 周期变化）。
- 2026-12-02（`rtl/prf-p1`，Option A 读写口收敛）：`STD` 端口 `3→2` 且 `IQ_STD` 扩容 `16→24`；`isu_iq.sv` 在 `slot_cap_q` 入队预译码阶段新增 `PORT_NO_AMO`（`STD1` 口 12 屏蔽 `is_atomic`）与 `PORT_NO_F2I`（`FP0/FP1` 口 15、16 屏蔽 `dest_en && !dest_fp`），精确对齐 `trace-model` `port_uop_allowed()`。12nm 商用工艺 Tier 1（`0.50ns`，`PT_LINK_STATUS=1`）：`isu` 面积 `184,043.98 → 188,887.02`（**+2.63%**），WNS `−0.94 → −0.96 ns`，TNS `−16,411.92 → −16,887.54`，`32` 层。
- 2026-11-29 清理 E：改名 `isu_iq_store` 的组合线 `uop_q`（由寄存字段拼成）→ `uop`（只改名字，周期不变）。
- 2026-11-29 清理 D：去重——`isu_pkg` 删 `isu_rob_younger`（`isu` / `isu_iq_store` / `isu_wake_iter` / `isu_wake_mul` / `isu_wake_src` 改用同体的 `ttg_util_pkg::ttg_rob_younger`）；口能力表移到 `dis_pkg::issue_port_cap`（与 `exu_ctrl_pkg` 共用，掩码逐口相同），`port_cap` 只转调它；删 uop 编码副本 `OP_W`、`OP_NUM`、`UOP_MUL..I2F`（`op_t` / `op_set_t` 由 `dis_pkg::UOP_TYPE_W` / `uop_set_t` 定义，比较改用 `dis_pkg::UOP_*`，数值相同）；`isu_fp_gate` 的取消计数 `cn_d` 改用 `ttg_popcount #(.N(NC), .CW(CNT_W))`（同为模 2^`CNT_W` 的置位计数，`SYNTHESIS` 路径已穷举核对）（周期不变）。
- 2026-11-28 清理：删 `FP_EN`（F/D 总是有：`isu_pkg` 各 `FP_EN ?` 分支、`isu.sv` 的 `g_no_fp_wake_bus` / `g_no_gate` / `g_no_fdiv_occ`、`isu_iq` / `isu_iq_store` / `isu_wake_src` 的 `FP_EN` 条件）；删永不读的 FP free2 链（`isu_iq` 的 `fp_free2_cls` 输入、`sf2`、`slot_fpc_bits` 最高位、`grant_fp_f2`，`isu.sv` 的 `grant_fp_f2_all` / `c_f2`，`isu_fp_gate` 的 `cand_f2` 输入；`fp_free2_cls` 改为 `isu_fp_gate` 内部的 8..10 类）；`isu_fp_gate` 删参数 `P` 及 `P != 2` 的 `g_gen_p` / `g_upd_gen` 分支和 `same_slot`；`isu_wb_gate` 删输出 `port_ok`（`isu.sv` 的 `wb_port_ok` 不读）；`isu_wake_iter` 只剩单请求（删 `NREQ`、`req_lane`、`wake_lane`、每槽 `lane_q`）；`isu_pkg` 删未用的 `wb_offset`、`FP_SLOTS`；`isu_wake_src` 头注释改为 21 个唤醒通道；删不抑制任何告警的 lint 豁免（`isu.sv` 3 处、`isu_fp_gate` / `isu_iq` / `isu_iq_select` 各 1 处，以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：`WAKE_NUM = 21`、`TAG_NUM = 352`、慢速唤醒 `SLOW_FP_N = 43`（DIV 1 路、FP 25 路）与 256 位位图、快速唤醒 8 位比较；`exe2iss_div_wb_in2` 替换 `div_wb_next`；按 ROB 号的误预测冲刷代替分支掩码；模型已删的 `CFG_ISSUE_OLDEST_*`；文件表补行数；第 8 节加 `tests/isu_iq_select`、`tests/fp_gate`；`ttg_cfg_pkg` 为生成文件；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
- 2026-11-28（`rtl/fe-2ahead`，0 周期变化）：消除整核 Verilator `UNOPTFLAT`：`isu_iq_store` 每槽的 `rr_active / rr_cancelled / rr_retired` 从读 `issue_clear`（本拍授权）的 `always_comb` 里拆成独立 `assign`（`slot_ready` 经选择 → 授权 → `issue_clear` 的假环）；`isu_iq_select` 串行选择的 `taken` / `sel_onehot` 改成每端口生成块信号（`g_port[p].oh`、`taken_c`），后端口只读前端口。新增 `tests/isu_iq_select/run.sh`：与改前版本（`isu_iq_select_ref.sv`）按 6 个队列的实际参数逐拍对拍，20 万组 PASS，断开 taken 链的变异第一批即报错。

- 2026-11-28（`rtl/exu-clean`，EXP-072）：去除 `exe2iss_fu_ready_mask` 输入，在 `isu.sv` 内增加确定性 `div_busy_q`（port 1，`exe2iss_div_wb_next` 前 1 拍让路 ALU 写回）与 `fdiv_cnt_q` 占槽；`isu_iq_select.sv` 将逻辑 7 槽合并负载在选口侧直接复用至 `NP = LSU_AGU_COUNT = 5` 物理 AGU 口（`ISSUE_WIDTH = 19`）。Tier 1（`Yosys+PT`，`0.50 ns`）实测：**总面积 `526,654.30 → 512,886.19 µm²`（−2.61%）**、**`Seq 29,106 → 28,331`（−775 FF）**、`WNS_r2r −0.38 → −0.39 ns`（`TNS_r2r −5,794.05 → −5,647.62` 改善）、总 `WNS −0.48 ns`（`in->out` `lsu2iss_cancel_preg[18] -> iss2prf_uop[1312]`）。

- 2026-11-25（`isu_pkg`/`isu_fp_gate` FDIV/FSQRT 写口预留晚 1 拍修复）：迭代式 FP 单元（类 4..7 `FDIV`/`FSQRT`）实际写回周期为 `wb_cls_off(c) = lat + 1`，但 `fp_cls_lat(4..7)`（及模型 `Isu.cpp` `fp_wb_busy_.try_reserve(lat)`）此前误用 `lat`（早 1 拍），导致 `fdiv.d` 与 2 条流水线 FP 指令在真实写回拍冲突并触发 `[FPWB] 3 FP-unit register writes in one cycle` 丢弃 `fdiv.d` 结果（由 SPEC06 RTL `403.gcc/sp27` 检出）。同步修复 `isu_pkg.sv` `fp_cls_lat` 返回 `wb_cls_off(c)`、`isu_fp_gate.sv` `DEPTH = FP_FSQRT_D_LAT + 1` 以及模型 `Isu.cpp` 改传 `off`。
- 2026-11-25（`isu_fp_gate` 跨类同延迟写回冲突修复）：2026-11-21 `g_fast_p2` 按类预结合 `cls_ok` 时 `hit_c[j]` 仅匹配同类 `cand_cls_1h[j][c]`，漏算了不同类但同延迟的跨类冲突（类 9 `FMISC` 与类 10 `I2F` 均为 2 拍），导致 2×`I2F` + 1×`FMISC` 同拍发射时放行第 3 路写回、`prf.sv` `[FPWB]` 丢弃第 3 路结果（由官方 `riscv-tests` `rv64uf-move`/`rv64ud-move` 检出）。修复为 `hit_c[j]` 匹配所有满足 `fp_cls_lat(c2) == fp_cls_lat(c)` 的前序口，不增加关键路径级数。
- 2026-11-25（`rtl/rob-ptr-bpu`，方案 C 9-bit `rob_ptr` 冲刷 + `IQ_BR=64`）：删除 `br_mask` / `clear_mask` 改为 9-bit `{rob_flag, rob_idx}` 循环年龄冲刷，并将 `IQ_BR_SIZE` 由 32 扩至 64；Yosys **61 层 / 1,033,276 cells**；28nm 历史工艺 DC **WNS `−0.23 ns`（`1.37 GHz`，与 `main` 完全持平）/ 面积 `598,408 µm²`（较 `main` `608,221 µm²` 反降 −1.6%）**；`lint_chip` 0、`fm_gate` 69/69（0 周期差）、Linux 26/26 窗 PT/UP 100% 全等。
- 2026-11-23（`rtl/ld-wake`，EXP-060）：配合 `LP_L2[3]=1` 开启 L2 推测唤醒与下拍取消，删除 `isu.sv` 中 `u_cancel_int`/`u_cancel_fp` 两张 256/96-bit 位图解码器，改为将 4 路 `lsu2iss_cancel_{valid,preg}` 直连至 `isu_iq`/`isu_iq_store` 做 4 路 9-bit 直接比较（`match_cancel`），`compute-node` Yosys：`isu` **60 层 / 1,079,759 单元**（+10 层，远低于 `ren` 91 层与 `lsu` 101 层）；`fm_gate` 69/69 PASS 0 周期差，Linux 26 窗 100% 全等。
- 2026-11-21（`rtl/onehot-mux-tree`，`isu` 深度 89 → **50 层**，零周期变化）：新增公共原语 `ttg_pick_k.sv`（温度计编码 Kogge-Stone 并行前 K 选口）并改写 `ttg_onehot_mux`/`ttg_popcount` 为堆式平衡树（4 个公共原语均带 `` `ifdef SYNTHESIS `` 仿真快速路径）；`isu_alloc_chain`、`isu_wake_compact`、`isu_iq_select`（`IQ_MEM` LD/STA 组）统一复用 `ttg_pick_k`；`isu_iq` 入队寄存 `slot_op_q`/`slot_cap_q`/`slot_fpw_q`/`slot_fp_cls_q`、并行评估 `fu_ready` 与 `isu_fp_gate` 的 `sf1/sf2`；`isu_wake_src` FP 延迟唤醒拆 5 组 `NREQ=1` 私有槽，内部位图直读未压缩 `fp_raw_*`，快速唤醒直连 `cand_valid`；`isu_fp_gate` `busy_q` 改 packed 并解耦次态更新、按类预结合 `cls_ok`；`isu_iq_store` 静态裁剪 `HAS_CANCEL=HAS_SPEC_WAKE` 并行化分支 kill。`compute-node` Yosys：`isu` **50 层 / 931,747 单元**（剩余唯一 50 层路径为 `IQ_INT1` 3 口选口 → `dest_preg` 读出 → 7-bit CAM 唤醒核心环路）。
- 2026-11-21（`rtl/be-wake-byp-opt`，后端阶段一瘦身）：唤醒网络按数据域（Int 128b / FP 96b）与快慢路径拆分（慢速寄存唤醒经分域 `isu_wake_bus`，6 路 ALU 快速唤醒直连整数域槽位 7-bit CAM）；各队列按实际源操作数裁剪死 `wait` 位（非 FP 队列去 `wait3`，MEM 队列去 `wait2`）；零周期变化。
- 2026-11-19（`exp/wb-presel`，EXP-046）：完成周期的检查移到选择之前（合入时删掉了探索用的开关 `WB_PRESEL`，模型的 `CFG_WB_PRESEL` 同时删掉）；`isu_wb_gate` 的忙表从 21 × 64 位环 + 拍号改成每口按需长度的移位寄存器，偏移最长的类编译期恒空；`tests/wb_gate` 改为按完成类驱动并检查 `cls_free`。

- 2026-11-17/18（exp/agu-share）：两个 INT 队列、合并内存队列与年龄选择、共享 AGU、并行分配、完成类闸、FP 闸去链、不等本拍发射的槽分配（见第 6 节表）；全局 flush 晚一拍到达（docs/FLUSH_REG.md）。
- 2026-11-12：rv64（`is_word`、*W 除法延迟减半）；F/D（FP 队列、延迟唤醒槽、FP 写口闸，EXP-031..036）。
- 更早：见 git 历史。
- 2026-11-18：删除只剩一种取值的开关 `INT_CLUSTERS`、`MEM_AGE`、`IQ_SAME_CYCLE_REUSE`（`isu_pkg`、`isu.sv`、`isu_iq.sv` 里直接写成唯一取值）。
- 2026-11-29 清理：删 `isu.sv` 里只是 `fdiv_cnt_eff` 别名的 `fdiv_cnt`（直接用 `fdiv_cnt_eff`）；`isu_wake_compact` / `isu_alloc_chain` 的 `clk` 只给溢出断言用，`-DSYNTHESIS` 下不读，改为端口处局部 `UNUSEDSIGNAL` 豁免（保留端口）；`isu_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量），`WAKE_PORTS` 只被 `isu.sv` 的配置检查（`ifndef SYNTHESIS`）读，加局部 `UNUSEDPARAM` 豁免（周期不变）。
