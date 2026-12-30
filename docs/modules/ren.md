---
module: ren
area: backend
rtl: rtl/backend/ren
model: trace-model back-end/Ren.cpp、back-end/include/Ren.h（调度单元 `back.rename`，类 `Ren`，阶段 `comb_rename`、`comb_fire`）
status: 整核周期与模型逐个相等（Wave 12 单 8 项预交错 List `INT_WB_REN_BAL=11`：彻底删除 `ren_bank_alloc_sel.sv`，`ren_int_bank_fl` 缩成 `2 项 × 3:1` 滑窗直出 8 项交错 `window[0..7]` 与 `free_ge[0..8]` 喂入 Wave 10 5 级 `ren_alloc_sel`，`lint.sh` 0 告警，8T `fm_gate` 92/92 0 周期差）
depth: 12nm 商用工艺 9T（`0.667 ns`, `ULVT=0`, Tier 1 Yosys+PT CCS，vs `355e64c`）：WNS **`−3.52 → −0.55 ns`（`+2.97 ns`，较 Track 1A `v3` `−0.90 ns` 再快 `+350 ps`）**、TNS **`−39,494.53 → −5,758.21 ns`（`−85.4%`）**、Leaf **`219,129 → 207,307`（`−11,822`）**、FF **`18,535 → 18,395`（`−140`）**、Total Area **`61,570.99 → 59,046.02 µm²`（`−4.1%`，较 `v3` `−3,066 µm²`）**
---

# ren 设计文档

> **2026-12-30 `rtl/w12-ren-prelist`（Wave 12 单 8 项预交错 List `INT_WB_REN_BAL=11`：彻底删除 `ren_bank_alloc_sel.sv`，回归 Wave 10 5 级 `ren_alloc_sel.sv` + `2 项 × 3:1` 滑窗）**：
> - **核心架构**：`ren_int_bank_fl.sv` 维护 4 个 64 项 bank 环形空闲表与全局 2-bit 轮询指针 `rr_q`，每 bank 仅预寄存队首 **2 项** `win_tag_q[b][0..1]` 与 `b_ge1_q`/`b_ge2_q`（正常拍每 bank 最多弹 `0/1/2` 项，滑窗由 `8 项 × 9:1` 缩减为 **`2 项 × 3:1`**，净省 140 FF），从纯 FF 直接拼出 8 项预交错窗口 `window[0..7] = [B(r), B(r+1), B(r+2), B(r+3), B(r)', B(r+1)', B(r+2)', B(r+3)']` 与单调可用性 `free_ge[0..8]`；
> - **彻底删掉 `ren_bank_alloc_sel.sv`**：`ren_core.sv` 直接复用 Wave 10 原装 52 行 5 级 `ren_alloc_sel.sv` 完成整数分配；`IQ_MODE=1` 下 `CSR`/`DIV`（`<0.05%`）若命中 `Bank 2/3`（`alloc_reg[i][1]==1`）在 `csr_prefix_ok` 处截断，遇队头（`rank==0`）时将 `rr_q[1]` 置 0 使次拍直接落入 `Bank 0/1`（0 乱序、严格 FIFO 恢复、零死锁 `64 > 31`）；分支检查点 `b_head_after_pack` 由 2 门闭式公式 `bank_pops(need_after[i], rr_cur, b)` 直接算出；
> - **12nm Tier 1 Yosys+PT CCS（`0.667 ns`, `ULVT=0`）**：WNS **`−3.52 → −0.55 ns`（`+2.97 ns` vs `355e64c`，`+350 ps` vs `v3`）**、TNS **`−39,494.53 → −5,758.21 ns`（`−85.4%`）**、`reg->out` `−0.40 ns`、Area **`59,046.02 µm²`**（较 `v3` `−3,066 µm²` / `−4.9%`，`−140` FF）；
> - **验证**：全量 `lint.sh`（42 目录+`lint_chip`+`lint_soc` 常规及 `-DSYNTHESIS`）0 告警、8T `core_tb` `fm_gate` **92/92 PASS（0 周期差 vs `ref_cycles_m11.txt`）**、386 点 SPECint2006 全量验证（12 子项几何平均 `2.4346` vs Wave 11 串行 `m2` `2.4360`，仅 **`−0.054%`**）。

> **2026-12-30 `rtl/w12-t1a-prf-ren`（Wave 12 Track 1A P0-3 + P0-4：2-Quad 16-way `ren_bank_alloc_sel` 消除 103 级波纹墙 + 删除 S6a `hyb92` 节流/回收连线 + `ren_ckpt_ctl` `log_ge_taken` 解耦 + `ren_inst_pipe` 预译码）**：
> - **P0-4 删除 S6a `hyb92` 节流与回收连线（`ren.sv` + `ren_core.sv`）**：随 INT PRF 回归平铺 `256×64b 4B×5W/bank`，彻底删除 `prf2ren_hi_low`、`prf2ren_hi_ge`、`rob_bcast_hi_ovf_flush`、`ren2prf_reclaim_{valid,preg}` 端口及 `hi_replay_1_q` 抗活锁触发器与 `hi_ge` 节流门控（`ren_core` 直连 `log_prefix_ok` 入 `u_hs`）；同步于 `ren_int_bank_fl.sv` / `ren_log.sv` 补齐 `ifndef SYNTHESIS` `g_cfg_chk` 静态参数断言；
> - **P0-3 压平 103 级 `ren_bank_alloc_sel.sv` 波纹墙（严格 0-cycle 位等 `v4a_2p2_lsu2` `INT_WB_REN_BAL=2`）**：
>   1. `ren_inst_pipe.sv` + `ren_core.sv`：在 S1→S2 预译并寄存 `is_csr_div_q[7:0]` 与 `is_ld_alloc_q[7:0]`（+16 FF，与 `is_branch_q` 对称），将 `u_alloc` 入口 `inst_type` 译码压至 0 级纯 FF；
>   2. `ren_bank_alloc_sel.sv`：以 **2-Quad（`{0..3}` + `{4..7}`）16 路并行前缀推测网络**替代原 8 级串行 `b_rem` 减法链（`103 lv / 2.04 ns`）：每 Quad 内用 1 门 `sel01`/`sel23` 16 路独热选通 + 显式 2 级反相 16:1 独热多路器 + 零 `XNOR2` 起始选择、4 级成对窗口移位 `w0→w2→w4→w6`（彻底删除 `alloc_reg` 上的全部 `ttg_popcount` 与 8:1 窗口多路器）、4 级零 XOR 一热移位计数 `u01→u23→u45→u67` 与 `t=0` 优先级 `rr_alu/rr_ld` 选通；
>   3. `ren_ckpt_ctl.sv`：将 `log_ge_taken`/`log_empty_taken` 从晚到 `out_valid` 解耦——提前由 `ren_head_tag_q`/`ren_tail_tag_q`/`cmt_n_oh` 计算 `free_cmt` 与 9 份阈值 `log_ge_sub[0..8]`，`out_valid` 仅经单级 9:1 `ttg_onehot_mux`（`out_last_oh`）选通（消除 58 级 `u_ckpt_ctl/log_ge_q` 路径）；
> - **12nm 商用工艺 9T PPA A/B（`clk=0.667 ns`, `ULVT=0`, 对比 `355e64c`）**：
>   - **Tier 1 Yosys+PT**：CPL **`4.09 → 1.48 ns`（`−2.61 ns`）**、WNS **`−3.52 → −0.90 ns`（`+2.62 ns`）**、TNS **`−39,494.53 → −10,875.78 ns`（`−72.5%`）**；
>   - **4C Tier 2c DC（`--gate-clock`, `char_0p667.tcl`, `CHAR_TCL_MISSES=0`, DRC `0/0`）**：Top-1 级数 **`103 → 45 lv`（`−58 lv`，max `105 → 54 lv`）**、CPL **`2.04 → 0.97 ns`（`−1.07 ns`）**、WNS **`−1.4571 → −0.3791 ns`（`+1.078 ns`）**、TNS **`−12,413.42 → −3,237.45 ns`（`−73.9%`）**、Area `46,249.21 → 47,750.86 µm²`（`+3.25%`）；注：纯 0-cycle 位等 `INT_WB_REN_BAL=2`（8 lane 精确逐条 bank 耗尽顺时针回退）的组合深度下界为 ~45 lv / 0.94–0.97 ns（2-Quad + `u_rat`/`u_fl`），进一步压至 `≤22–24 lv` 需在 TM+RTL 架构级解耦 8 lane 串行 bank 耗尽依赖；
> - **验证**：`lint.sh`（42 目录+`lint_chip`+`lint_soc`）0 告警、`tests/ren_bank_alloc_eq`（4 定向 + 200k 随机 sim & `-DSYNTHESIS`，0 差）、与 `355e64c` 200k 直接 miter（`hi_ge=8'hFF`）0 差、8T `core_tb` `fm_gate` **92/92 PASS（0 周期差 vs `ref_cycles_t1a.txt`）**。

> **2026-12-29 `rtl/int-wbank-2p2`（`v4a_2p2_lsu2`：4-Bank 平衡整数空闲表 `ren_int_bank_fl` + 分流 ALU/LD 轮询分配 `ren_bank_alloc_sel`，`INT_WB_REN_BAL=2, INT_WB_IQ_MODE=1`）**：
> - 将整数空闲表由单 256 项统一环拆分为 4 份独立 64 项 bank 环 `ren_int_bank_fl.sv`（`b = dest_preg[1:0] ∈ 0..3`，每 bank 仅存 6-bit 高位标签 `preg[7:2]`，初始 56 项 `32+b..252+b`，7-bit 回绕指针 `{wrap, idx[5:0]}`，预寄存 4×8 项读窗与余量）；
> - 新增 `ren_bank_alloc_sel.sv` 与双 2-bit 轮询指针 `rr_alu_q` / `rr_ld_q`（仅正常 `fire` 推进，复位清 0，冲刷/误预测/Walk 不重置）：`LOAD`/`AMO` 走 `rr_ld`，其余整数走 `rr_alu`，`CSR`/`DIV` 限定 `amask = 4'b0011`（Bank 0/1，确保派往 `IQ_INT0`），顺时针选首个非空允许 bank 并叠加 S6a `hi_ge` 节流；
> - `ren_ckpt` 扩展为 `HW = 4 × 7 = 28b` 快照保存全部 4 个 bank `head` 指针（冲刷回退 `head_commit[0..3]`，误预测/Walk 按 `dest_preg[1:0]` 精确恢复与推进各 bank）。

> **2026-12-27 `rtl/w9-area-rob-ren-bpu`（Wave 9 `A9`：`ren_arch_cnt.sv` 逐项 2D 直接增量 + 槽位窄读多路器，严格 0-cycle）**：
> - `ren_arch_cnt.sv` 彻底消除原 `16 × 256:1 × 5b` 端口读多路器（`g_port`）、`256 × 16:1 × 5b` 写回独热交叉开关（`g_wr/u_wval`）及 `120` 路 9-bit 全连接 `eq` 矩阵：
>   1. 写侧改为 2D 预译码（`d_lo/d_hi` + `o_lo/o_hi`）驱动每项 `p = 1..255` 直接局部累加 `cnt_q[p] + popcount(inc_p) - popcount(dec_p)`（`we[p] = (n_inc_p != n_dec_p)`；`p == 0` 恒定 `5'd1`，省去 5 FF 及全部更新逻辑）；
>   2. 读侧 `free[0..7]` 仅保留下三角 `64` 路 8-bit 比较（`j <= k`）并按 `net_dec ∈ [0..k+1]` 上界逐槽裁剪 `256:1` 读多路器位宽（`k=0` 2b、`k=1..2` 3b、`k=3..6` 4b、`k=7` 5b，总读多路器位宽由 `24×5=120b` 压至 `29b`，`−75.8%`）；
> - 保持外部端口与每拍 `free[0..7]`/`cnt_q[0..255]` 逐位完全等价（严格 0-cycle），由 Yosys 形式 CEC 穷举证明与 `ren_0cyc_eq` + `w9_ren_a9_eq` 对拍验证。

> **2026-12-26 `rtl/s6a-prf96-rtl`（S6a RV64+Sv39 位分段窄值 INT PRF 保守 Rename 节流与 `Hi` 槽回收连线）**：
> - `ren_ckpt_ctl.sv` 新增 0 级纯 FF 输出 `log_empty`（`log_empty_q == (ren_head_tag_q == ren_tail_tag_q)`，并行随 `log_ge_*_c` 预计算，不增加 `dis_ready`/`commit_valid` 组合深度，附 SVA `a_ctl_log_empty_eq`）；
> - `ren_core.sv` / `ren.sv` 新增纯 FF 输入 `prf2ren_hi_low`、`prf2ren_hi_ge[DECODE_WIDTH:1]` 与 `rob_bcast_hi_ovf_flush`，在 `u_alloc` 前叠加 1 级门 `hi_ge = !prf2ren_hi_low ? '1 : (log_empty ? prf2ren_hi_ge : '0)`、`int_free_ge = free_ge & {hi_ge, 1'b1}`（当 `Hi` 池可达余量 `< PRF_HI_THRESH = 8` 且后端非空时保守暂停整数目的分配，后端为空时放行最多 `min_reach_free >= 1` 条，数学零死锁）；并增设 1-FF 抗活锁锁存器 `hi_replay_1_q`（在 `rob_bcast_hi_ovf_flush` 置 1、于首条提交或常规冲刷清 0，置 1 期间将 `ren_log_ok` 门控为 `{7'b0, log_empty}` 串行发射 1 条队头指令至空后端，数学消除慢速宽写回指令如 `divu` 被年轻指令持续抢占 `Hi` 槽导致的 `flush_self` 活锁）；同步导出纯 FF `ren2prf_reclaim_valid = free_q` 与 `ren2prf_reclaim_preg = reclaim_preg_q` 驱动 `u_prf` 架构态 `Hi` 槽回收；
> - **12nm 商用工艺真实 DC（4C 标准 `compile_ultra` + DRC，`0.667 ns`，`ULVT=0`，`CHAR_TCL_MISSES=0`，对比 `lp_amo_dc/out_ren_new` `51,026.42 µm²`）**：面积 **`51,026.42 → 51,118.28 µm²`**（**`+91.86 µm²` / `+0.18%`**，Leaf `162,232 → 160,772`）、WNS **`-0.42 → -0.42 ns`（`0 ps`）**、reg2reg **`-0.38 → -0.38 ns`（`0 ps`）**、CPL `0.03 → 0.02 ns`、TNS **`-3,318.83 → -3,153.28 ns`（`+165.55 ns` 改善）**、新增 `prf2ren_hi_*` 最差输入路径 `-0.36 ns`（快于 WNS `60 ps`）、DRC `1/1` 与基线一致（数据路径 0）。

> **2026-12-26 `rtl/lp-amo`（Candidate 2 删除伪寄存器 `areg=32`：`RAT_NUM 33→32`、`AREG_IDX_WIDTH 6→5`、`CNT_W 6→5`）**：
> - 随着 `AMO.RMW` 迁移至 LSU Post-STQ `lp_amo` 引擎，IDU 不再为 `rd == x0` 生成伪寄存器 `areg=32`；`make cfg` 同步 `AREG_IDX_WIDTH = 5`、`ren_pkg::RAT_NUM = ARF_NUM = 32`（整数初始空闲物理寄存器 `256 - 32 = 224`），整数 RAT/ArchRAT/Checkpoints/S1 独热译码均由 33 项缩至标准 32 项（5→32 译码、`ren_log` 每项缩 1-bit）；
> - `ren_arch_cnt.sv` 对 `p == 0` 跳过计数与回收（`x0` 永久绑定 `p0`，其余任意非零物理寄存器至多被 `x1..x31` 中 31 项引用），将 `CNT_W` 由 6-bit 缩至 `$clog2(RAT_NUM) = 5` 位（净省 256+ FF），并加 SVA 校验 `cnt_q` 永不上溢/下溢与 `p0` 永不回收；
> - **12nm 商用工艺真实 DC（4C 标准 `compile_ultra` + DRC，`0.667 ns`，`ULVT=0`）**：`u_cnt`（`ren_arch_cnt`）面积 **`14,316.55 → 12,083.33 µm²`**（**`-2,233.22 µm²` / `-15.60%`**），`u_rat` `4,403 → 4,249 µm²`（`-154 µm²`），`u_log` `12,958 → 12,459 µm²`（`-498 µm²`）；整块 `ren`（含 `EXP-121 FPRF=160`）面积 **`51,026.42 µm²`**（较 `wave7` `52,962 µm²` **`-1,935.81 µm²` / `-3.66%`**、较 `w5b` `52,696 µm²` **`-1,669.87 µm²` / `-3.17%`**）、**reg2reg WNS `-0.43 → -0.38 ns`（`+50 ps`，彻底消除 `u_cnt` 原 #1 关键路径）**、整体 WNS **`-0.42 ns`**（平 `wave7` / `+60 ps` vs `w5b`）、TNS **`-3,318.83 ns`**（`+1,951 ns` vs `wave7`）、数据/信号路径 DRC `0`（仅 1 条非关键 `rst_n` 端口 `-0.02 ns`）。

> **2026-12-26 `rtl/fp160-banked`（EXP-121 `FPRF=160` + `128 = 2^7` `POW2=1` 浮点空闲表红利）**：
> - 随 `FPRF_NUM = 96 → 160`（`FP_ARF_NUM = 32`），浮点可分配物理寄存器数恰好为 `160 - 32 = 128 = 2^7`、`FP_PTR_W = 8`；
> - `ren_free_list.sv` 新增参数 `RING_NUM = NUM`（FP 实例传 `RING_NUM = 128`，`TAG_W = $clog2(NUM) = 8`、`RING_W = $clog2(RING_NUM) = 7`、`WRAP_RING = (RING_NUM < NUM)`、`PW = 8` 编码为 `{wrap, idx[6:0]}`，`NL = 16` 行，`POW2 = 1`），`ring_add`/`ring_diff` 退化为纯 8-bit 二进制加减，彻底消除原非 2 幂模运算并裁掉 32 项死环槽（净省 256 FF、bank 读 mux 由 `20:1 → 16:1`）；`ren_pkg::fp_ptr_add` 同步简化为纯 8-bit 二进制加（零模 160 减法器）；复位 `tail_q = free_count_q = 8'd128`，SBY 形式验证新增 `prove_fp_wrap_pow2` 证明。

> **2026-12-21 Wave 6 `W6-C`（`ren_free_list.sv` 退休恢复 `ge_commit_base` 预计算，0 周期）**：
> - Wave 5 `core_tile` DC（`0.667 ns`, `ULVT=0`）中 `rob/rd_onehot_q[1][27] → rob_bcast_interrupt (0.47 ns) → u_ren/alloc_commit_total (0.72 ns) → u_fp/u_fl/{head_commit_d, ring_diff, XOR3V2} → free_ge_q[6]/D` 达 `1.1025 ns`（`u_fp/u_fl` 内耗时 `380 ps`）；
> - 在 `ren_free_list.sv`（INT 与 FP 共享，外部端口不变）内利用不变式 `0 <= free_commit_rec + alloc_commit_total < NUM`（INT: `223+4<256`，FP: `64+4<96`）提前由 `tail_d` 与 `head_commit_q` 计算无 `alloc_commit_total` 依赖的 `free_commit_base = ring_diff(tail_d, head_commit_q)` 及其温度计位图 `ge_commit_base[1..N+C]`；晚到的 `alloc_commit_total` 仅译码为 5-bit 独热码 `alloc_commit_oh[0..C]`，通过单级与或 `|(alloc_commit_oh & ge_commit_base[k +: C+1])` 直接得到 `free_ge_commit[k]`，彻底消除 `u_fp/u_fl` 内的模 96 加减与 `XOR3V2`。补齐 `a_fl_commit_base_ok` / `a_fl_commit_rec_eq` SVA 断言。

> **2026-12-20 Wave 4 W4-D（`rtl/w4d-rob-ren`，W4-8A `rob_commit_valid → ren_ckpt_ctl → ren_log/bank_rd_q` 0 周期解耦）**：
> - 针对 `rob_commit_valid`（0.43 ns 到达）串行穿行 `ren_ckpt_ctl`（`u_cmt_pc` + 9-bit 加法 + `pack_log_rd` 5→32 译码）与 `ren_log`（32:1 one-hot mux → `bank_rd_q`，总计 1.09 ns）的 100% LVT 硬墙，实施纯 0 周期并行重构（`0.00%` IPC 开销，与原逻辑逐拍逐位完全等价）：
>   1. `ren_ckpt_ctl.sv` 将 `ren_log` 读通道拆分为无 `commit_valid` 依赖的 A 路（`flush / mispred / walk_cont / cur_head`）与纯 FF 的 B 路（`rd_cur_base_oh / rd_cur_use_next`，对应当前队头各 bank 下一行），同时用 1 门热码前缀差分 `cmt_n_oh[0..8]` 替代 `u_cmt_pc` 驱动预计算 `head_cand[0..8]`、`log_ge_*_cand[0..8]` 与检查点退休判定 `retire_k`；仅输出 1-bit/bank 晚选信号 `rd_bank_adv[0..7]`（`norm_cmt_en & |(hb_oh & commit_valid)`）；
>   2. `ren_log.sv` 每 bank 并行执行两路 32:1 `ttg_onehot_mux`（`u_rd_a` 与纯 FF 下一行 `u_rd_b`），晚到的 `rd_bank_adv[b]` 仅控制 `bank_rd_q[b]` D 端前最后一级 2:1 mux，将 `rob_commit_valid → bank_rd_q` 局部延迟从 `0.66 ns` 压至 `~0.14 ns`。
>   3. `ren_core.sv` 在 `u_ckpt_ctl` 与 `u_log` 间直连 `log_rd_cur_base_oh` / `log_rd_cur_use_next` / `log_rd_bank_adv`（不改动 `ren.sv` 顶层端口，`ren_char.tcl` 0 miss）；
>   4. `ren_fp.sv` 将浮点空闲表回收（`fp_free_q` / `fp_reclaim_preg_q`，镜像整数域 `free_q`）寄存 1 拍后再进入 `ren_rank` 与 `u_fl`（`arch_rat` 与 `alloc_commit_total` 保持同拍更新，零冲刷/误预测边界风险），同步对齐 `trace-model/back-end/Ren.{h,cpp}`，切断 `rob_commit_valid → u_fp/u_fl/{win_tag_q, free_ge_q}`（1.08 ns → `< 0.75 ns`）。

> **2026-12-13 `rtl/be-opt1`（Zero-Idiom 重命名零开销消除）**：
> - `ren_pkg::ren_is_move_shape` 移除 `src1_areg != 0` 限制，使 `addi rd, x0, 0` / `c.li rd, 0` / `lui rd, 0`（`dest_en && dest_areg != 0`）直接映射至 `p0`（`me_elim = 1`，不占空闲表、不发 uop、分派即完成，1-hop 组内消除规则不变）；
> - `ren_arch_cnt.sv` 补齐 `cnt_q[0] >= 1`、`p0` 永不回收及计数器不下溢 SVA 守护。

## 1. 职责

重命名（rename）：把译码出来的指令里的架构寄存器号换成物理寄存器号，并维护恢复所需的全部状态。分两个寄存器域，整数（标准 x0..x31，32 项）和浮点（f0..f31，F/D），每个域各有：推测 RAT（寄存器别名表，当前最新映射）、架构 RAT（已提交的映射）、空闲表、每个分支标签一份的恢复点。每拍：

1. 从空闲表给需要目的寄存器的指令分配物理寄存器（按序，不够就卡住自己和更年轻的指令）；
2. 查源寄存器和旧目的寄存器的映射；同一组里比自己老的指令写了同一个架构寄存器，就取那条指令的新目的寄存器（最近的老写者优先）；
3. 移动消除（move elimination）：`addi rd, rs, 0` 这类 move 不分配新寄存器，目的寄存器直接等于源寄存器，指令在 ROB 里分派时就算完成（`me_elim`，不再有 uop）；
4. 分派握手：发给分派的那些 lane 被接收（`fire`）后，才推进 RAT 和空闲表，并在每个分支处记下恢复点；
5. 退休（commit）：ROB 退休的指令更新架构 RAT，并把旧目的寄存器还给空闲表（带移动消除时，要等没有任何架构寄存器再引用它）；
6. 恢复：全局冲刷时回到架构 RAT 和已提交的空闲表头；分支误预测时回到该分支的恢复点。

模型对应一个调度单元 `back.rename`（`Ren::comb_rename`：分配和重命名；`Ren::comb_fire`：握手）。RTL 的子模块边界是为综合划的，模型里没有对应的类。

## 2. 配置（`ttg_cfg_pkg` / `ren_pkg`，现行默认）

| 项 | 值 | 常量 |
| --- | --- | --- |
| lane 数 | 8 | `DECODE_WIDTH` |
| 退休宽度 | 8 | `COMMIT_WIDTH` |
| 整数架构寄存器 | 32 个（标准 x0..x31，已删除 AMO 伪寄存器 `areg=32`） | `ARF_NUM = 32`，`ren_pkg::RAT_NUM = ARF_NUM`、`AREG_IDX_WIDTH = 5` |
| 整数物理寄存器 | 256（标号 0..255；初始空闲 256 - 32 = 224 个） | `PRF_NUM = 256` |
| 浮点架构 / 物理寄存器 | 32 / 160（标号从 256 起；初始空闲 160 - 32 = 128 = 2^7 个；总编号宽 9 位） | `FP_ARF_NUM = 32`、`FPRF_NUM = 160`、`FP_TAG_BASE = 256`、`PRF_IDX_WIDTH = 9` |
| 分支标签 | 32 个（标签 0 表示"不是分支"，不使用），每个标签一份恢复点 | `MAX_BR_NUM = 32`、`BR_TAG_WIDTH = 5` |
| 移动消除 | 总是开（RTL 不读 `MOVE_ELIM`）；`p == 0` 跳过计数，任意非零物理寄存器最多被 `x1..x31` 中 31 项引用，计数不会溢出 | 计数宽度 `ren_pkg::CNT_W = $clog2(RAT_NUM) = 5`。`ttg_cfg_pkg` 里仍有 `MOVE_ELIM_MAX_REFS = 7`（从模型生成），RTL 不再使用（EXP-065 删除上限） |

## 3. 接口

信号组按模型的 `in` / `out` 命名；顶层 `ren.sv` 只做平铺端口和结构体的互转（`ren_core` 是真正的实现）。

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `dec2ren_valid[8]`、`dec2ren_uop[8]`（`ren_pkg::ren_inst_t`） | 译码后的指令（架构寄存器号、指令类型、FP 域标志…；没有分支标签和分支掩码） |
| 入 | `dec_bcast_mispred`、`dec_bcast_redirect_rob_idx` | 分支误预测和被预测错的分支的 ROB 号（恢复时查检查点 / 前向 Walk 的终点） |
| 入 | `dis2ren_ready` | 分派接受这一组 |
| 入 | `rob_bcast_flush`、`rob_bcast_interrupt` | 全局冲刷（`FLUSH_REG` 后晚一拍，docs/FLUSH_REG.md）；带中断退休的指令不提交映射 |
| 入 | `rob_commit_*[8]` | 退休的指令：`dest_en`、`dest_areg`、`dest_preg`、`old_dest_preg`、`me_elim`、`dest_fp`、异常标志、类型 |
| 出 | `ren2dec_ready` | 这一组被接收（空）或还有 lane 没发出 |
| 出 | `ren2dis_valid[8]`、`ren2dis_uop_*[8]` | 重命名后的指令（`dest_preg`、`src1/2/3_preg`、`old_dest_preg`、`me_elim`…）；`src1_areg` 要继续带，ROB 经退休端口交给前端 BPU |

`is_rvc` 和 `mdp` 不经过 IDU 和 ren，见 dispatch.md / ftq_ibuf.md。

## 4. 结构

```
 dec2ren ─► ren_inst_pipe（8 lane 输入寄存器）─► inst[8]
   ├ ren_elim_sel   : 哪些 move 被消除
   ├ ren_alloc_sel  : 窗口（空闲表头起 8 项）按序分给要寄存器的 lane
   ├ ren_rat        : 推测 RAT 读（8 lane × 3 个读口）、每 lane 之后的快照、架构 RAT
   ├ ren_dep_check  : 同组 RAW / WAW 旁路（最近的老写者优先）
   ├ ren_fp         : 浮点域（RAT + 空闲表 + 恢复点 + 组内旁路），ren_core 只留握手
   ├ ren_handshake  : 第一个要寄存器却拿不到的 lane 起，之后全部卡住；fire、ren2dec.ready
   ├ ren_commit_filter / ren_rank / ren_arch_cnt / ren_free_list : 退休侧
   └ ren_ckpt       : 稀疏检查点，`REN_CKPT_NUM = 4` 项（RAT 快照 + 空闲表头），由 ren_ckpt_ctl 管理
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `ren_pkg.sv` | 138 | 结构体、move 形状判断 `ren_is_move_shape`、复位值函数 |
| `ren.sv` | 67 | 顶层：端口适配 |
| `ren_core.sv` | 378 | 连接各子块；整数域的握手、S6a Hi 节流/单指令抗活锁重放与输出拼装 |
| `ren_inst_pipe.sv` | 178 | 输入寄存器、S1 预译码级与 `elim_q` 预寄存（含 7 路后缀 `u_elim_suf[1..7]` 并行预选，消除 `fire → u_elim_hold` 串行链） |
| `ren_alloc_sel.sv` | 52 | 分配：直读预寄存 `free_ge`（`free_count >= k`），每路前缀 `ttg_popcount` 并发输出 `alloc_valid`、`prefix_ok`、`need_after` 与 `alloc_reg`（整数域与浮点域共用） |
| `ren_handshake.sv` | 54 | 单调前缀 `int_prefix_ok & fp_prefix_ok & log_prefix_ok` 一步生成 `blocked`、`first_blocked`（one-hot）、`out_valid` 与 `fire`（`dis_ready` 提出 8 位归约至 `s2_take_new` 末级 2 门） |
| `ren_rat.sv` | 181 | 推测 / 架构 RAT（读写用 S1 预译码一热地址；`dis_ready` 经 `fire_en` 提至 `spec_norm` 末级 2:1 mux，移出 `ren_last_write`） |
| `ren_dep_check.sv` | 86 | 整数域的同组旁路 |
| `ren_elim_sel.sv` | 89 | 移动消除的判定（3 级指针跳跃） |
| `ren_arch_cnt.sv` | 73 | 每个整数物理寄存器的"被架构 RAT 引用次数" |
| `ren_commit_filter.sv` | 38 | 哪些退休项算"退休一个目的寄存器" |
| `ren_rank.sv` | 27 | 选中的退休槽的序号和总数（空闲表写偏移） |
| `ren_free_list.sv` | 350 | 空闲表（8 bank 1R1W 环，3 指针 + 预寄存 `win_tag_q[0..7]` / `win_dirty_q` / `free_count_q` / `free_ge_q[0..8]`；写侧由 `tail_q` FF 直接导出各 bank 偏移 `r_of_b` 与写行 `bank_wline[b]`，移去 `rob_commit_valid` 锥上 8× `ring_add` 与 8:1 行 mux；晚到 `shift_en = walk_active | dis_ready` 因子化至 `win_tag_q`/`head_q`/`free_count_q`/`free_ge_q` 末级 2:1 mux，`reclaim_total` 晚加，一份给整数域、一份给浮点域） |
| `ren_ckpt.sv` | 49 | 稀疏检查点存储（`REN_CKPT_NUM = 4` 项，直接按 `rd_slot_oh` 一热读出） |
| `ren_ckpt_ctl.sv` | 497 | 检查点 FIFO 控制、预寄存 `log_ge_q[0..8]`（`commit_cnt` 提离 9-bit 减法 + `dis_ready` 下推至末级 2:1 mux）、0 级纯 FF `log_empty_q` 与 `slot_ptr_q[0..3]`、无减法循环年龄比较、一热 `ckpt_rd_slot_oh` 与 `ren_log` 预译码读地址 `rd_base_oh` |
| `ren_log.sv` | 139 | 本地按 ROB 号索引的重命名日志（`ROB_NUM = 256` 项，8 bank × `ROB_LINE_NUM = 32` 行，1R1W），直收 `rd_base_oh` / `rd_use_next` 省去 5→32 译码与 `+1` 链，写侧 `dis_ready`（`wr_en`）仅门控末级 `bank_we` |
| `ren_last_write.sv` | 31 | "同一拍多个写者，编号大的赢"的优先选择，多处复用 |
| `ren_fp.sv`、`ren_fp_dep.sv` | 198、42 | 浮点域 |

状态（整数域）：输入寄存器（8 lane）；推测 RAT 和架构 RAT（各 `RAT_NUM = 32` 项 × `$clog2(PRF_NUM) = 8` 位，只存整数域号）；空闲表 8 份静态分 bank 1D `mem_q[PRF_NUM/8]`、三指针 `head` / `head_commit` / `tail` 与预寄存读窗/余量 `win_tag_q[8]` / `win_dirty_q` / `free_count_q` / `free_ge_q[9]`；`arch_cnt` `PRF_NUM = 256` 个 5 位计数器（复位时 `p1..p31` 为 1、`p0` 跳过计数永不回收）；检查点表 `entry_q[REN_CKPT_NUM]`（4 项）与控制态 `slot_ptr_q[4]` / `log_ge_q[9]`；重命名日志 `ren_log`（8 份静态分 bank 1D `mem_q[32]`，共 256 项）。浮点域同样一套（RAT 32 项，环 `RING_NUM = 128` 项 2 的幂 `POW2=1` + 8-bit 回绕指针 `{wrap, idx[6:0]}` + 8-bit 局部标签 `0..159`；含独立预寄存 `win_tag_q[8]` / `free_count_q` / `free_ge_q[9]`；没有移动消除，没有计数器）。

## 5. 一拍内的数据流

### 5.1 重命名（只读寄存器）

1. **移动消除与零习语消除**（`ren_elim_sel`，对应模型 `elim_refs_ok`）：move/zero-idiom 形状（`addi rd, rs, 0`，含 IDU 规范化后的 `c.mv` / `add rd, x0, rs2` / `c.li rd, 0` / `lui rd, 0`，`rd != x0`，`rs` 允许为 `x0` 映射至 `p0`）分两种情形：
   - **组内 1-hop 生产链消除**：本组里比自己老的有效整数指令写了 `src1_areg` 时，取最近老写者 `j`；若 `j` 未被消除，则允许消除，目的物理寄存器直接取旁路后的 `src1_preg`；若 `j` 本身被消除则不消除（只允许 1 跳）；
   - **无更老写者**：本组里没有更老的整数写者时总是消除（引用数没有上限，`arch_cnt` 是 5 位，非零物理寄存器最多被 `x1..x31` 中 31 项引用，不会溢出）。判定只用 S1 预译码的 `raw_hit_src1`，不读推测 RAT。
   RTL 复用公共原语库（`ttg_first_set`、`ttg_onehot_to_idx`、`ttg_onehot_mux`、`ttg_popcount`）将 7 级组内旁路链改写为 3 级 Kogge-Stone 并行指针跳跃网络（`st_const / st_cval / st_inv / st_ptr`），（EXP-065 起不再有 33 路 `spec_rat` 计数）。
2. **分配与预寄存空闲表窗**（`ren_free_list` + `ren_alloc_sel`）：`ren_free_list` 预寄存队首 8 项 `win_tag_q[0..7]`、余量 `free_count_q` 与门槛位图 `free_ge_q[0..8]`（`free_count >= k`），S2 读窗与余量判定均直接从 FF 起步（0 拍前移）。常规分配拍并行预读 `head_q + 8..15` 并与 `win_tag_q[0..7]` 拼成 16 项滑窗按 `shift_amt`（0..8）移位，同时在移位后叠加同拍 `bank_we` 回收写旁路（保证空/近空队列同拍回收严格精确）；`flush`/`mispred`/`walk_active` 置位 `win_dirty_q`（该周期 `kill=1` 或 `walk_active=1` 使次拍 S2 `valid_q == 0` 且 `shift_amt == 0`），次拍无阻塞从已寄存 `head_q` 刷新 `win_tag_q[0..7]`。`ren_alloc_sel` 用每路前缀 `ttg_popcount` 并发算出 `alloc_reg`、`alloc_valid`、`prefix_ok`（`free_ge[need_i]`）与 `need_after`。
3. **按序卡住**（`ren_handshake`）：`int_prefix_ok`、`fp_prefix_ok`、`log_prefix_ok` 均单调不增，三者逐位与即得 `unblocked` / `blocked`，`first_blocked[k] = blocked[k] & ~blocked[k-1]` 单门生成一热首个阻塞位（替代原 `ttg_first_set` + 二进制减 1 链）。`ren_rat` 将全局 `dis_ready`（`fire_en = walk_active | dis_ready`）提出 `ren_last_write` 至末级 2:1 mux，保护 `back_top` 跨边界 `dis2ren_ready` 路径。
4. **查表和旁路**：每个 lane 查 3 个读口（目的、src1、src2）；`ren_dep_check` 采用两级无递推并行旁路（复用 `ttg_first_set`、`ttg_onehot_mux` 与 `ren_last_write`）：第一级利用 1-hop 消除不变式（被消除 move 的最近老写者必未被消除）直接从 `alloc_reg[0..i-1]` 与 `src1_normal[i]` 并行算出全部 `dest_of[0..7]`（打破 7 级假串行链），第二级再从 `dest_of` 并行旁路 `old_dest / src1 / src2`（`src1` 复用第一级 `ttg_first_set` 独热码）。浮点域有 4 个读口（src1、src2、src3、旧目的），旁路在 `ren_fp_dep`，f0 是真寄存器。
5. 被消除的 move：`dest_preg = src1_preg`（旁路后的），不占空闲表。

### 5.2 握手与推进（寄存器次态）

- `fire[i] = ren2dis_valid[i] & dis2ren_ready`；`ren2dec_ready = 所有有效 lane 都 fire & !冲刷 & !误预测`。
- `ren_rat` 的 `snapshot[0..7]` 按 `alloc_cand`（`inst_valid & dest_en & ~dest_fp`，不依赖 `fire`）预计算，分支检查点在 `fire[i]` 成立时直接锁存 `snapshot[i]`（前缀性保证 `0..i` 全部 fire），将 `ren_handshake` 移出 `ren_ckpt` 关键路径；正常次态 `spec_d` 与空闲表头 `head_next` 均通过 `ren_last_write` 按 `fire` 末位直接选通对应快照/表头。
- 输入寄存器：冲刷或误预测清空；`ren2dec_ready` 时换成译码的新组；否则保留没 fire 的 lane。

### 5.3 退休（commit）

- `ren_commit_filter`：一个退休槽"退休一个目的寄存器"，当且仅当：有效、`dest_en`、没有异常（缺页、非法指令、ecall）、本拍没有中断（`rob_interrupt`）。这样的槽才更新架构 RAT 和还旧寄存器。出了异常或被中断带走的指令就像没提交过。
- 整数域：`arch_cnt[dest_preg]++`，`arch_cnt[old_dest_preg]--`；某个槽的 `old_dest_preg` 在"这个槽及前面所有槽处理完"之后计数为 0，就把它还回空闲表（`ren_arch_cnt`：每个槽并行数前面的增减，不串行）。还回的位置是 `tail + 本槽在"要还的槽"里的序号`（`ren_rank`）。`head_commit` 前进"退休且真的分配过寄存器的槽数"（被消除的 move 没分配，不算）。
- 浮点域：没有移动消除，每个退休的浮点目的寄存器直接还旧寄存器，浮点域的 `ren_free_list` 实例同理（`head_commit` 按 `reclaim_total` 前进）。

### 5.4 恢复

优先级：全局冲刷 > 误预测 > 正常。

- 冲刷：推测 RAT := 架构 RAT（含这一拍的退休写入）；`head := head_commit`（含这一拍的前进）；输入寄存器清空。
- 误预测：推测 RAT := 被预测错的分支标签的恢复点（读的是旧值）；`head := 该标签记下的空闲表头`；`tail` 不回滚，正常追加（模型里是"回滚到本拍寄存器的 tail，丢掉本拍的还寄存器"；同拍既退休又误预测是不可达状态，模型对此有断言，RTL 不复刻）。

## 6. 关键路径与深度

EXP-084 Wave 5 12nm 商用工艺 1.5 GHz（`0.667 ns`, `dc-ultra-fast`）基线 `ren` 为 **`WNS -0.15 ns` / `CPL 0.76 ns` / 38 级 / `TNS -1,698` / `52.6k µm²`**，存在四组并列 `0.76 ns` 顶路径墙：

| 墙 | 原 `0.76 ns` 顶路径 | 本分支（`rtl/ren-0cyc`）0-cycle 切法 |
| --- | --- | --- |
| 墙 1（Paths #1/#2/#5/#8/#9/#10） | `u_fp/u_fl/head_q → free_count(mod-96) → u_alloc → u_hs(first_set+sub) → fire → u_rat/u_lw_norm → spec_q` | `ren_free_list` 预寄存 `free_count_q`/`free_ge_q[0..8]`、`ren_ckpt_ctl` 预寄存 `log_ge_q[0..8]`、`ren_handshake` 单调前缀与替代 `first_set+sub`、`ren_rat` 将 `dis_ready` 提出 `ren_last_write` |
| 墙 2（Path #6） | `u_fl/head_q → 32:1 bank + 8:1 rot → window → u_alloc → u_dep → u_rat/spec_q` | `ren_free_list`（INT+FP）预寄存 `win_tag_q[0..7]`（16 项滑窗 + 同拍写旁路 + `win_dirty_q` 恢复拍零开销重填），`window` 直出 FF（省 32:1 + 8:1 链） |
| 墙 3（Paths #3/#7） | `u_pipe/valid_q → u_alloc → u_hs/fire → u_pipe/u_elim_hold → elim_q` | `ren_inst_pipe` 并行预计算 7 路后缀 `u_elim_suf[1..7]`，由 `first_blocked` 一热单级选通，彻底断开 `fire → 3 级指针跳跃` |
| 墙 4（Path #4） | `u_ckpt_ctl/ren_rob_head_q → br_age/slot_age sub+cmp → rd_base_next → u_log 5→32 dec + 32:1 → bank_rd_q` | `ren_ckpt_ctl` 无减法循环年龄比较 + 预寄存 `slot_ptr_q[0..3]` + 一热 `ckpt_rd_slot_oh` + 预译码 `rd_base_oh`/`rd_use_next` 直驱 `ren_log`（`next_oh` 零门线移位） |
| 边界优化（v2/v4） | `dis2ren_ready`（`0.68 ns` 到达）与 `rob_commit_valid` 扇出负载 | `shift_en`（`dis_ready \| walk_active`）下推至 `win_tag_q`/`head_q`/`free_count_q`/`free_ge_q`/`log_ge_q` 末级 2:1 mux；写侧 `r_of_b` 与 `bank_wline[b]` 直接由 `tail_q` FF 导出，将 `rob_commit_valid[2]` 直接负载压至 1 门（`NAND4V2`） |

12nm 商用工艺（`0.667 ns`, `RVT+LVT`, `ULVT=0`）实测前后对比（基线 `main` `8bd7caf` vs `rtl/ren-0cyc` 最终版）：

| 口径 | 指标 | 基线（`8bd7caf`） | 改后（`rtl/ren-0cyc`） | 变化 |
| --- | --- | --- | --- | --- |
| Tier 2c `ren`（`ren_char.tcl`, `CHAR_TCL_MISSES=0`, 0 DRC） | WNS / CPL / 级数 | `-0.65 ns` / `0.58 ns` / 22 级 | `-0.57 ns` / `0.49 ns` / 11 级 | **+80 ps** / -90 ps / **-11 级** |
| Tier 2c `ren` | TNS / 面积 / DRC | `-7,217.75 ns` / `46,251 µm²` / 1 | `-5,433.59 ns` / `47,572 µm²` / 0 | **-24.7% TNS** / +2.85% / 0 DRC |
| Tier 2b `--pt-only` `back_top`（PrimeTime CCS） | 全局 WNS / CPL / Hold | `-0.61 ns` (`-0.6123`) / `1.22 ns` / 0 | `-0.61 ns` (`-0.6126`) / `1.22 ns` / 0 | `0.00 ns`（-0.3 ps 外部网抖动，≤2 ps） |
| Tier 2b `--pt-only` `back_top` | 全局 TNS / 级数 | `-77,838.99 ns` / 59 级 | `-75,254.55 ns` / 50 级 | **+2,584.44 ns (-3.3%)** / -9 级 |
| Tier 2b `u_ren` 专项 | `u_ren` 内部 reg2reg / `through u_ren/*` | `-0.5953 ns` / `-0.6079 ns` | `-0.5162 ns` / `-0.5666 ns` | **+79.1 ps** / **+41.3 ps** |
| Tier 2b `u_ren` 专项 | `u_fp/u_fl/head_q → u_rat/spec_q` | `-0.5774 ns` | `NO PATH`（`win_tag_q → spec_q = -0.0854 ns`） | **彻底消除（+492 ps）** |
| Tier 2b `u_ren` 专项 | `dis2ren_ready` / `rob_commit_valid` | `-0.5958 ns` / `-0.6079 ns` | `-0.5666 ns` / `-0.5319 ns` | **+29.2 ps** / **+76.0 ps** |

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- `Assert`（空闲表空时分配、`br_id` 越界、同拍退休和误预测、FP 空闲表守恒 `fp_freelist_sanity`）、PMU（`g_pmu_back.ren_no_preg`）、污点表 `msd::taint` 的清除（trace 模型专用）、`dbg`；
- 误预测时 `tail` 的回滚（见 5.4）。

RTL 与模型的实现差别（行为等价）：

- 模型对每个 lane 顺序执行；RTL 把"同一拍多个写者，编号大的赢"写成 `ren_last_write` 的优先选择，把"空闲表前 k 项给第 k 个请求者"写成 `ren_alloc_sel` 的串联取最先；
- 空闲表指针：整数域环大小 `PRF_NUM = 256` 是 2 的幂，指针按 8-bit 自然回绕；浮点域 `FPRF_NUM = 160`、`FP_ARF_NUM = 32`，托管空闲标签数 `RING_NUM = 128 = 2^7`，采用 8-bit 回绕指针 `{wrap, idx[6:0]}`（`POW2 = 1`），同样按 8-bit 自然加减回绕、零模运算。物理寄存器号是 `PRF_IDX_WIDTH = 9` 位（FP 从 `FP_TAG_BASE = 256` 起），`ren_log` 里只存 8 位低位加 1 位 `dest_fp`；
- 检查点是稀疏的：只有 `REN_CKPT_NUM = 4` 项，不是每个分支标签（`MAX_BR_NUM = 32`）一份；误预测命中检查点时 0 拍恢复，否则从最近检查点或架构 RAT 用 `ren_log` 前向 Walk（Walk 期间 `ren2rob_walking` 暂停 ROB 提交）。

已发现、未改动的点：

- `ren.sv`、`ren_pkg.sv` 文件头注释里的"reference model commit 2f31e8d"已过时；

**未核对（继承自旧文档）**：无（旧文档的内容全部没有采用）。

## 8. 验证

- **门禁**：`scripts/fm_gate.sh` 78 个 rv64gc 程序，每条提交对比函数模型，周期对 `scripts/ref_cycles.txt`（`scripts/regen_refs.sh` 由模型默认配置生成）：78/78 通过（`rtl/ren-0cyc`，0 周期差）；`scripts/linux_segments_cmp.sh` Linux 26 窗 PT/UP 26/26 逐拍全等。
- **SVA 断言与覆盖（`SOC_SVA=1`）**：`sva/sva_ren.sv` 通过 `bind` 挂载至 `ren_core`（零综合污染），检查 `free_count <= PRF_NUM`、`walk_active` 期间禁止普通 rename `fire`、`alloc_valid -> alloc_req`，并带 5 个功能 cover（满 8 宽 fire、forward walk、移动消除、flush、mispred）。
- **Lint & 文档检查**：`scripts/lint.sh`（常规与 `-DSYNTHESIS`）/ `scripts/lint_chip.sh` 0 告警，`harness/tools/doc_lint.py` 0 错误。
- **模块级测试 `tests/ren_elim_sel/`**：`run.sh [向量数]` 用 Verilator 编 `ren_elim_sel`，`tb_ren_elim_sel.cpp` 按定义写的 C++ 参考（`elim[i] = cand[i] && (没有更老写者 || !elim[最近老写者])`）逐向量对比，默认 200 万个向量，偏向长的组内 move 链；输出 PASS 或第一个不一致。fe-2ahead 去掉 UNOPTFLAT 的改写（每级指针跳跃各用一组信号）用它验证。
- **模块级对拍测试 `tests/ren_0cyc_eq/`**：将改后整模块 `ren` 与改前 `main`（`8bd7caf`）快照副本并排逐拍对比（覆盖 INT+FP 分配/回收/同拍空满回绕/flush+mispred+walk 恢复/x0/部分发射 move-elim 链/`sim --assert --x-initial unique` + `-DSYNTHESIS`，各 20 万拍 0 失配），含故障注入证明（破坏同拍写旁路或后缀选通均立即 `rc!=0` 捕获）。
- **子模块测试**：`tests/ren_elim_sel/` 与 `tests/ren_free_list/`（INT+FP 20 万拍 0 失配，随新接口同步更新）。

## 9. 参数与开关速查

`DECODE_WIDTH`、`COMMIT_WIDTH`、`ARF_NUM`、`PRF_NUM`、`FPRF_NUM`、`FP_ARF_NUM`、`FP_TAG_BASE`、`MAX_BR_NUM`、`REN_CKPT_NUM`、`REN_CKPT_INTERVAL`（`MOVE_ELIM_MAX_REFS` 仍在包里但 RTL 不用）。`ttg_cfg_pkg.sv` 由 `make cfg`（`harness/tools/gen_cfg_pkg.py`，从 trace-model `include/config.h`）生成，不手改。

## 10. 变更记录

- 2026-12-27（`rtl/w9-area-rob-ren-bpu`，Wave 9 `A9` 严格 0-cycle 面积瘦身）：`ren_arch_cnt.sv` 删除 `16 × 256:1 × 5b` `g_port` 读多路器与 `256 × 16:1 × 5b` 写多路器，改为 2D 预译码逐项 `p = 1..255` 直接 `cnt_q[p] + n_inc - n_dec`（`p=0` 恒定 `1`）及按 `k+1` 上界裁剪的 `29b` 槽位读多路器（`120b → 29b`）。
- 2026-12-26（`rtl/s6a-prf96-rtl`，S6a 位分段窄值 INT PRF）：`ren_ckpt_ctl.sv` 新增纯 FF 输出 `log_empty`（附 SVA）；`ren_core.sv` / `ren.sv` 新增纯 FF 输入 `prf2ren_hi_low`/`prf2ren_hi_ge[DECODE_WIDTH:1]`/`rob_bcast_hi_ovf_flush` 实现零死锁保守 Rename 节流（`int_free_ge = free_ge & {hi_ge, 1'b1}`）与 1-FF `hi_replay_1_q` 抗活锁串行重放，并导出纯 FF `ren2prf_reclaim_valid`/`ren2prf_reclaim_preg`（直出 `free_q`/`reclaim_preg_q`）驱动 `u_prf` 架构态 `Hi` 槽回收（12nm 4C Tier 2c DC `CHAR_TCL_MISSES=0`：`51,026.42 → 51,118.28 µm²` `+0.18%`，WNS/r2r `0 ps`，TNS `+165.55 ns` 改善）。
- 2026-12-26（`rtl/lp-amo`，Candidate 2 删伪寄存器 `areg=32`）：`ren_pkg.sv` 改为 `RAT_NUM = ARF_NUM = 32`、`CNT_W = $clog2(RAT_NUM) = 5`（随 `make cfg` `AREG_IDX_WIDTH = 5`）；`ren_arch_cnt.sv` 跳过 `p == 0` 计数与回收并加无溢出 SVA，缩减整数 RAT/ArchRAT/Checkpoint/S1 独热译码与 `ren_log` 位宽。
- 2026-12-26（`rtl/fp160-banked`，EXP-121 `FPRF=160` + `RING_NUM=128` `POW2=1` 浮点空闲表）：`ren_pkg.sv` 随 `FPRF_NUM = 160` 将 `FP_PTR_W` 扩至 8 位并新增 `FP_FL_NUM = 128`/`FP_FL_POW2 = 1`，`fp_ptr_add` 改为纯 8-bit 二进制加法；`ren_free_list.sv` 新增 `RING_NUM` 参数（`TAG_W = $clog2(NUM)`、`RING_W = $clog2(RING_NUM)`、`WRAP_RING = (RING_NUM < NUM)`、`PW = 8`），`ren_fp.sv` 以 `RING_NUM = 128` 实例化 `u_fl`，彻底消除模 160 运算并省去 32 项死槽（256 FF）；SBY `ren_free_list` 同步新增 `prove_fp_wrap_pow2` 形式证明。

- 2026-12-20（`rtl/w5b-be-prf-dis-isu-ren`，Wave 5 `W5-B`：`W5-5`，纯 0-cycle）：① `ren_free_list.sv` 将 16 槽滑窗同拍回收写旁路 `win16_byp[0..15]` 提前至 `shift_raw` 之外仅按 `head_q`/`tail_q`（纯 FF）与 `bank_we`/`bank_wdata` 预计算（`win_taken` 直接以 `shift_oh` 经单级 9:1 mux 选出，`win_hold` 复用 `m=0..7` 旁路结果，消除 `sum_t/b_t/line_t/byp_t` 串在 `shift_raw` 后），并将 `free_ge_taken` 改为基于 `free_hold = free_count_q + reclaim_total`（带无回绕 SVA）的 `2*N` 位温度计 `ge_hold[1..2*N]` 直接经 `shift_oh` 单级选通（移除 `free_after_pop` 减法器、`free_taken` 加法器及 `N` 个比较器）；② `ren_inst_pipe.sv` 删除重复的 `s1_wr_oh` 译码逻辑，使 `wr_oh_q[i]` 共享 `s1_rd_oh[i]`（保持端口名满足 S8 `*_q` 规则与 `ren_core.sv` 只读边界，同使能/复位/D 输入由 DC CSE 合并 264 个重复 FF）；所有外部端口不变，0 周期变化。12nm 商用工艺 Tier 2c DC（`ULVT=0`，`ren_char.tcl`，`CHAR_TCL_MISSES=0`，对比 `w4d_rob_dc/ren`）：WNS `−0.47 → −0.48 ns`（输入到 FF `dec2ren_uop[4][src1_areg][3] → s1_inst_q`，1 级组合）、r2r `−0.45 → −0.43 ns`（`+20 ps`，原 `inst_q[dest_fp]/valid_q → u_fp/u_fl/win_tag_q` 路径消失，新关键路径移至 `cnt_old_preg_q → cnt_q`）、TNS `−4,081.45 → −3,788.65 ns`（`−292.8 ns / −7.17%`）、面积 `52,908.48 → 52,696.29 µm²`（`−212.18 µm² / −0.40%`，`Leaf 173,405 → 171,139`）、DRC `0/0`；`ren_free_list` 1M 拍、`w4d_rob_ren_eq`、`eq_ren` 100k + `fi_ge_hold`、`lint` 0、`fm_gate` 78/78（0 周期差）。
- 2026-12-12（`rtl/ren-0cyc` v4，写侧 `tail_q` FF 预计算与 `rob_commit_valid` 端口负载压减，0 周期变化）：针对 Tier 2b `--pt-only` 下 `u_ren/rob_commit_valid[2]` 扇出增高对上游共享网 `commit_valid[2]` 造成的 `-5.9 ps` 负载扰动：① `ren_free_list` 写侧直接由 `tail_q` FF 导出各 bank 唯一回收序号偏移 `r_of_b = (b - tail_bank) mod NB` 与目标写行 `bank_wline[b] = (b < tail_bank) ? tail_next_line : tail_line`，从 `rob_commit_valid` 关键锥彻底移去 8× `ring_add` 模加法器与 8× 8:1 `u_wline` 行选 mux，并将 `reclaim_total` 晚加（`free_after_pop = free_count_q - shift_raw`，FP 下 `free_commit_rec` 常量折叠去 `rob_commit_valid`）；② `ren_ckpt_ctl` 复用 `head_norm_d` 并把 `commit_cnt` 提离 9-bit `tail - head` 减法链。`u_ren/rob_commit_valid[2]` 直接负载降至 1 门（`NAND4V2`），12nm 商用工艺 Tier 2c `ren` WNS `-0.65 → -0.57 ns`（+80 ps）、11 级、TNS `-5,433.59 ns`（-24.7%）、0 DRC；Tier 2b `--pt-only` `back_top` 全局 WNS `-0.61 → -0.61 ns`（`-0.6123 → -0.6126 ns`，仅 `-0.3 ps` 接缝抖动）、TNS `+2,584.44 ns`、`u_ren` 内部 reg2reg `-0.5953 → -0.5162 ns`（+79.1 ps）。
- 2026-12-12（`rtl/ren-0cyc` v2，晚到边界 `dis2ren_ready` 下推至末级 2:1 mux，0 周期变化）：针对 Tier 2c/2b PrimeTime 暴露的 `u_lsu → u_dis → dis2ren_ready`（`0.68 ns` 到达）穿行 `ren_free_list` 移位+旁路树（`win_tag_q -0.7433 ns`、`free_ge_q -0.6794 ns`）的唯一边界毛刺，将 `shift_en = walk_active | dis_ready` 因子化下推至 `ren_free_list`（INT+FP）中 `win_tag_q`/`head_q`/`free_count_q`/`free_ge_q` 的末级 2:1 mux（并行预计算 `taken(shift_raw)` 与 `hold(shift=0/dirty refill)` 两路含同拍回收写旁路），并同步将 `dis_ready` 因子化至 `ren_ckpt_ctl` 的 `log_ge_q`/`ren_tail_tag_q` 末级 2:1 mux、`ren_log` 写口 `bank_we` 末级使能及 `ren_handshake` `s2_take_new` 末级 2 门。
- 2026-12-12（`rtl/ren-0cyc`，纯 0 周期 5 刀时序重构，零模型改动）：① `ren_free_list`（INT+FP）预寄存队首 8 槽 `win_tag_q[0..7]`（16 项滑窗 + 移位后同拍回收旁路 + `win_dirty_q` 恢复拍零开销重填）、`free_count_q` 与 `free_ge_q[0..8]`（常规拍用 `free_count_q + reclaim_total - shift_amt` 免去 mod-96 减法，带 `ifndef SYNTHESIS` SVA）；② `ren_alloc_sel` + `ren_handshake` + `ren_ckpt_ctl`（预寄存 `log_ge_q[0..8]`）改用单调前缀与一步算出 `blocked`/`first_blocked`/`out_valid`/`fire`，消除 `ttg_first_set` + 减 1 链与 16 个重复 `ttg_popcount`；③ `ren_rat` 将 `dis_ready`（`fire_en`）提出 `ren_last_write` 至末级 2:1 mux；④ `ren_inst_pipe` 并行预算 7 路后缀 `u_elim_suf[1..7]` 由 `first_blocked` 单级选通，切断 `fire → u_elim_hold` 链；⑤ `ren_ckpt_ctl`/`ren_ckpt`/`ren_log` 改用无减法循环年龄比较 + 预寄存 `slot_ptr_q[0..3]` + 一热 `ckpt_rd_slot_oh` + 预译码 `rd_base_oh`/`rd_use_next` 直驱 `ren_log`。新增 `tests/ren_0cyc_eq/` 整模块新旧逐拍对拍与故障注入测试，同步更新 `tests/ren_free_list/`。
- 2026-12-04（EXP-084 核心时序收敛 Wave 5，0 周期变化）：`ren_inst_pipe` 预寄存 `elim_q`（S1 实例化 `u_elim_s1` 算新组 `s1_elim`，S2 并行实例化 `u_elim_hold` 算部分发射后的 `valid_q & ~fire` 并随 `valid_d` 同步打拍，带 `ifndef SYNTHESIS` SVA 全等断言），`ren_core` 删除 S2 串行 `u_elim` 并直接读取 `elim_q`。12nm 商用工艺 1.5 GHz（`0.667 ns`, `dc-ultra-fast`）DC：`ren` WNS **`−0.25 → −0.15 ns`**（CPL `0.86 → 0.76 ns`, `43 → 38` 级, TNS **`−3,439 → −1,698` (−51%)**, `52.6k µm²`）。
- 2026-11-29 清理 E：改名 `ren_log` 的组合线 `bb_oh_q` → `bb_oh`；`rob_commit_commit_entry_*` → `rob_commit_*`（如 `rob_commit_valid`、`rob_commit_uop_type`）（只改名字，周期不变）。
- 2026-11-29 清理 D：去重——`ren_free_list` 与 `ren_fp_free_list` 合并为一个参数化模块（`NUM`：环大小，2 的幂时自然回绕，否则模 `NUM`；`RESV`：复位时被架构 RAT 占用的个数；`TAG_BASE`：库里存本域局部号、读出加回；`PORT_W`：环位置端口宽度），`ren_fp` 以 `#(.NUM(FPN), .RESV(FP_ARF_NUM), .TAG_BASE(FP_TAG_BASE), .PORT_W(FP_PTR_W))` 实例化并把 `free_total` 同时接 `reclaim_total` / `alloc_commit_total`，`ren_fp_free_list.sv` 不再被引用；新增 `tests/ren_free_list/run.sh`：合并模块两种参数与改前两个模块的副本逐拍对拍（随机输入，100 万拍 PASS，删掉浮点域行回绕的变异第 22 拍即报错）；`ren_pkg` 删 `INST_TYPE_WIDTH`、`ITYPE_*` 副本，改用 `dis_pkg::INST_TYPE_W` / `INST_*`（数值相同；`ren` / `ren_core` / `ren_commit_filter` / `ren_inst_pipe` 同步）；`tests/ren_elim_sel/run.sh` 加 `dis_pkg.sv`（周期不变）。
- 2026-11-28 清理：移动消除写死开（`ren_core` 删 `g_no_elim` / `g_no_cnt`，不再读 `ttg_cfg_pkg::MOVE_ELIM`）；F/D 写死（删 `g_no_fp`，`ren_pkg::FPN = FPRF_NUM`）；`ren_ckpt_ctl` 删未用输出 `rd_base`（只用 `rd_base_next`）；`ren_pkg` 删未用的 `rat_identity`、`fp_rat_identity`、`free_list_init`、`fp_free_list_init`；删不抑制任何告警的 lint 豁免（`ren_elim_sel` / `ren_free_list` / `ren_log` 各 1 处、`ren_rat` 2 处；`unused_*` 汇本身 Verilator 不报，以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：移动消除不再有 `MOVE_ELIM_MAX_REFS` 上限（`CNT_W = 6`，EXP-065）；稀疏检查点 `REN_CKPT_NUM = 4`、`ren_log`、`ren_ckpt_ctl` 写进结构与文件表；`PRF_NUM = 256` 下的位宽；接口去掉 `br_id / br_mask / clear_mask`；第 8 节加 `tests/ren_elim_sel`；`ttg_cfg_pkg` 为生成文件；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
- 2026-11-28（`rtl/fe-2ahead`，0 周期变化）：`ren_elim_sel` 的指针跳跃各级改成各自的生成块信号（`g_st[s].c / v / inv / g_p.ptr`），第 `s+1` 级只读第 `s` 级，消除整核 Verilator `UNOPTFLAT`（原来 `[ST+1]` 下标的数组是一个信号，经动态下标形成假环）；最后一级不再算指针。`tests/ren_elim_sel/run.sh` 改写为按定义的 C++ 参考模型 200 万次随机对拍（原测试用的是旧端口，已编不过）：新、旧实现都 PASS，`^` 改成 `~^` 的变异第 0 组即报错。

- 2026-11-24（`rtl/timing-opt3`，EXP-064 第三轮 28nm DC 时序优化）：落地 2 级流水化重命名（`IDU → S1 → S2 → DISPATCH`，同步 `trace-model/back-end/Ren.{h,cpp}`）：① `ren_inst_pipe` 增加 S1 预译码级，将 RAT 24+8 路 5→33 one-hot 地址译码（`rd_oh_q` / `wr_oh_q`）、`move_shape_q`、`is_branch_q` 及同组 RAW/WAW 比较矩阵（`raw_hit_dest_q/src1_q/src2_q`）前移至 S1 并打拍入 S2；`ren_rat` 增 `PRE_OH=1` 直用预译码 one-hot，`ren_dep_check` 直用预译码命中矩阵，`ren_handshake` 拆分 `s2_take_new` 与 `ren2dec_ready = (s1_empty | s2_take_new) & ~flush & ~mispred`；② `ren_ckpt_ctl` 在静态槽位 `0..NK-1` 并行预计算 `slot_age/slot_ptr/slot_eq_br`，`ren_log` 将 8:1 旋转多路器移至 `bank_rd_q` 触发器之后，彻底清除原 Path #2（`ckpt_head_q → u_log/rd_slot_q`）；③ `ren_alloc_sel` 改用每路直接前缀 `ttg_popcount(0..7)` 替代 `ttg_pick_k(8,8)`。28nm 历史工艺 DC：`ren` **1.16 → 1.22 GHz**（WNS `−0.36 → −0.32 ns`，46→40 级，TNS `−5,375`，面积 `157.6k um²`；新顶路径为 S2 内 `ckpt_count_q → ckpt_wr_lane_oh → u_ckpt` 与 `rd_oh_q → ren_elim_sel → u_rat/spec_q`）；SPEC06 INT 386/386 `−1.07%`；`lint_chip` 0、`fm_gate` 69/69（0 周期差）。
- 2026-11-23（`rtl/ren-ckpt-walk`）：将 ROB 中的重命名字段（`dest_preg`/`old_dest_preg`/`me_elim`）抽离至 `ren` 本地 256×25b ROB 索引日志表 `ren_log`（8 bank × 32 行，1R1W），将 `ren_ckpt` 从 32 项×8 写口缩减为 `REN_CKPT_NUM=4` 项×1 写口 FIFO（`ren_ckpt_ctl` 控制，分支间距 ≥ `REN_CKPT_INTERVAL=32` 分配，误预测时命中检查点 0 拍恢复、未命中则回退至最近检查点或 `arch_rat` 并复用 `ren_rat` 8 宽写口前向 Walk，Walk 期间经 `ren2rob_walking` 暂停 ROB 提交）；同步将 `ren_free_list` / `ren_fp_free_list` 改为 8-bank 1R1W（8b/7b 域内窄位宽）、删除 `ren_rat` 的 8 份全量 `snapshot[0..7]` 改双口直算、`ren_ckpt_ctl` 预计算 `used_after/tail_after` 并将 `ckpt_wr_lane_oh` 提前至 `inst_valid`。`compute-node` Yosys：`ren` **586,315 → 156,986 cells（−73.22%）/ 91 层（与基线持平）**，`rob` **897,972 → 881,101 cells（−1.88%）/ 65 层**；`lint_chip` 0、`fm_gate` 69/69（0 周期偏差）。
- 2026-11-21（`rtl/move-elim-1hop`，EXP-052）：`ren_elim_sel` 新增组内 1-hop 生产链移动消除（并行根分解，避免串在 33 路 popcount 后），`ren_dep_check` 改为 `dest_of = elim[i] ? src1_preg[i] : alloc_reg[i]`；`ren_core` / `ren_fp` 的分支 `head_after` 改用 `alloc_req` 前缀并由 `ren_free_list` / `ren_fp_free_list` 按 `fire` 末位直接选通 `head_next`（移除握手后的 `popcount + 加法`）。`compute-node` Yosys 深度 **99 → 97 层**（`474,699 → 475,533` cells，+0.18%）；`tests/ren_elim_sel/run.sh` 100k 随机 0 不一致；`lint_chip` 0、`fm_gate` 68/68（0 周期偏差）。
- 2026-11-21（`rtl/onehot-mux-tree`）：`ren_alloc_sel` 从 8 级串行 `ttg_first_set` 链改用公共并行原语 `ttg_pick_k`，配合 `ttg_onehot_mux`/`ttg_popcount` 平衡树，`compute-node` Yosys 深度从 **111 → 99 层**（跌破 100 层红线，单元 `474,613 → 474,699`），零周期变化。
- `git log --oneline 261bd67..HEAD -- rtl/backend/ren`：本分支没有对本模块的提交；FLUSH_REG（`803692f`）只改了 `back_top` 的连线，使 `rob_bcast_flush` 到本模块晚一拍。更早：见 git 历史。
- 2026-11-25（`rtl/timing-opt4`，EXP-065 第四轮 28nm DC 时序优化）：① 取消 `MOVE_ELIM_MAX_REFS=7` 上限（保留 1-hop `!elim[producer]`，将 `CNT_W` 扩至 `$clog2(RAT_NUM + 1) = 6`，最大引用计数 33 永不溢出），彻底删除 `ren_elim_sel.sv` 中 264× 8-bit `spec_rat` 比较器与 8× 33-bit popcount，改为复用 S1 `raw_hit_src1_q` 与 3 级 Kogge-Stone 指针跳跃（连续 `assign` 消除 `ALWCOMBORDER`）；② `ren_rat.sv`/`ren_core.sv`/`ren_fp.sv` 将检查点写入流水化 1 拍（0 周期变化）；③ `ren_arch_cnt.sv` 简化归零判定（`n_dec >= n_inc && cnt_q == n_dec - n_inc`）并将 INT 空闲列表回收打 1 拍寄存（`free_q`/`reclaim_preg_q`，同步 `trace-model` `Ren.{h,cpp}`）。28nm 历史工艺 DC：`ren` **1.22 → 1.67 GHz（+36.9% / +450 MHz）**（WNS `−0.32 → −0.10 ns`，逻辑级数 `40 → 26` −35%，TNS `−5,375 → −1,330 ns` −75.3%，面积 `157.6k → 156.6k um²` −0.6%）；通过 `lint_chip` 0、`fm_gate` 69/69（0 周期差）与 Linux 26 窗对齐。
- 2026-11-29 清理：`ren_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
