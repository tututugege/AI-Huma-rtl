---
module: exu_fu
area: backend
rtl: rtl/backend/exu_fu
model: trace-model back-end/Exu/include/Fu.h（`FuUnit`、`FuMode`、`fu_pipe_latency`、`fu::iter_latency`、`fu::compute`）和 back-end/Exu/Exu.cpp（`Exu::exec` 里按模式处理 FU 的部分）；没有独立的调度单元，属于 `back.exu`
status: 整核周期与模型逐个相等（`EXP-083 main`，`lint`/`lint_chip`/`lint_soc` 0，`mul_check` 400 万 0 差，`common_prims` 10 万 0 差，`SOC_FM=1 SOC_SVA=1` `fm_gate` 78/78 PASS 0 周期偏差，`soc_gate` 8/8）
depth: 17 层 / 12nm 商用工艺 真实 DC（worst-case 角, `RVT+LVT`, `dc-ultra-fast`, `0.50ns`）：`EXP-083 Wave 4` `exu` **WNS `−0.36 → −0.34 ns`（~1.30+ GHz）、面积 `76.86k → 61.03k µm²`（−20.6%）**；删除 6 份单拍 `alu_clmul.sv`（迁入 2 路 3 拍 `mul_core.sv`）+ RR 拍 `exu_ctrl_slot` 预选 `opa`/`opb` 与预译码 `alu_ctl_q` + `ttg_popcount` 扁平 3:2 CSA 树
---

# exu_fu 设计文档

> **2026-12-29 `rtl/w12-t2-memsys-fpu`（Wave 12 `P0-8`，严格 0-cycle：FPU 26–42 级时序墙削减 + 延迟静态断言与 `EXTRA` 零开销尾部寄存 + `div_core`/`div_step` 清理）**：
> - **`fp_div_core.sv`**：末拍结果解析彻底消除串联双 63b CPA（`w_fin + corr` → `!= 0` → `rinc` → `sig + rinc`）：
>   1. 用 `ks_sign63` 仅求符号位 `w_neg = (ws_q + wc_q)[62]`，并行对 `(ws_q, wc_q)` 与 3:2 CSA 折合后的 `(cs_s, cs_c)` 执行 2 门 Carry-Save 判零 `((X ^ Y) == {(X[61:0]|Y[61:0]), 1'b0})`，并行产出 `rem_nz_pos`/`rem_nz_neg` 并由 `w_neg` 末级 2:1 选择；
>   2. 正规与次正规路径均从纯 FF 预计算 `q+1`/`qm+1` 及 `e_biased+1`，`rinc` 仅驱动末级 2:1 mux；次正规路径将 `rsh = -1022 - exp_q`（D）/ `-126 - exp_q`（S）折叠为单级减法，用温度计掩码 `rsh > b` 替代 `(1<<rsh)-1`，并利用 `rsh >= 1` 时 `sig[0]` 恒移入 `lost` 的性质使 `sh_q`/`sh_qm` 及 `sh+1` 脱离 `w_neg`/`rem_nz` 关键路径。
> - **`fp_fma_core.sv`**：① S1 `c_sticky` 利用 `c_full` 低 110 位恒为 0 的性质，并行计算 `rsh_m110 = (ep - 54) - s1_ec_q`，用 53 位温度计比较 `s1_mc_q[b] && !rsh_m110[12] && (rsh_m110[5:0] > b)` 替代 `(163'd1 << rsh_c) - 1` + 163 位 OR；② S5（D/S）折叠 `rsh = -1022/-126 - s5_e_unb_q`，以温度计掩码与并行 `mant_p1`/`shifted_p1` 切断 `e_biased → rsh → smask → rinc → mant_inc` 串行链。
> - **`fp_i2f_core.sv`**：S0 在 `ks_neg64(val_ext)` 并行执行 `clz64(sign_d ? ~val_ext : val_ext)` + 无进位 2 的幂检测 `neg_pow2 = sign_d && !(|(clz_in[63:1] & ~clz_in[62:0]))`，直接寄存 6b `lz_q`（替代 8b `byte_nz_q` + S1 `clz8` 粗细两级移位）；S1 纯 FF 左移 `data_q << lz_q` 并行预计算 `mant_p1` 与 `exp_raw_p1`。
> - **`fp_fcvt_core.sv`**：S1 `M_F2I` 利用 `-(x+1) == ~x` 与纯 FF 并行 `int_p1 = x + 1`、`int_neg = -x` 消除 `mag_r = x + rinc` 后的串联 64b 取反 CPA，同时用纯位归约展开 `ovf` 判定。
> - **静态断言与死代码清理**：`mul_unit.sv`、`fp_pipe_unit.sv`、`fp_div_unit.sv` 增加编译期延迟下界静态断言（`MUL_MAX_LATENCY >= 3`、`FP_FMA_LAT >= 6`、`FP_MISC_LAT >= 2`、`FP_I2F_LAT >= 2`、`FP_FDIV_S/D_LAT >= 16/31`、`FP_FSQRT_S/D_LAT >= 13/27`）及 `EXTRA == 0` 零开销尾部寄存挂钩；移除 `div_core.sv` 废弃 `STRUCT` 参数并删除孤立文件 `div_step.sv`。

> **2026-12-27 `rtl/w9-div-l2mshr-t6t7`（Wave 9 `T6`，严格 0-cycle：`div_core.sv` 写回旁路三重串行 64–70b CPA 消墙）**：
> - **`div_core.sv`**：原末拍结果解析存在 3 级串行 64–70b 进位传播加法器与 64b 桶形移位器（`ks_add_rw(ws_q, wc_q)` → `+ dvs_q` → `>> lz_b_q` → `ks_neg_w(raw_res)`，Wave 8 `#241` `49` 级 / `1.224 ns`）。改为全并行结构（零周期变化、零端口变化）：
>   1. **商通路并行预取反**：与 `w_fin = ks_add_rw(ws_q, wc_q)` 并行计算 `q_neg = ks_neg_w(q_q)`、`qm_neg = ks_neg_w(qm_q)` 并由纯 FF `neg_q_q` 预选 `quo_pos_sel` / `quo_neg_sel`，晚到符号位 `w_neg = w_fin[RW-1]` 仅驱动末级 2:1 mux（消除商通路 CPA #2 与 CPA #3）；
>   2. **余数通路并行 `3:2 CSA` + 移位前预取反**：与 `w_fin` 并行计算 `w_fin_neg = -(ws_q + wc_q)`（`3:2 CSA(~ws_q, ~wc_q, 70'd2)` + 70b KS CPA）与 `w_plus_signed = neg_r_q ? -(ws_q + wc_q + dvs_ext) : (ws_q + wc_q + dvs_ext)`（`3:2 CSA` + 70b KS CPA），利用完成拍 `w_adj` 恒为 $2^{\text{lz\_b\_q}}$ 整数倍且 $0 \le w_{\text{adj}} < 2^{64}$ 的数学性质，直接对有符号 70b 候选执行算术右移 `W'($signed(w_sel) >>> lz_b_q)`，完全消除移位后的 64b `ks_neg_w` CPA #3 与串联 `+ dvs_q` CPA #2。
> - **验证与 12nm 商用工艺 4C DC A/B（`0.667 ns`, `ULVT=0`, 标准 `compile_ultra` + DRC）**：`tests/w9_div_l2mshr_eq`（509,872 ops × 2 `sim`/`-DSYNTHESIS` + 2/2 故障注入）、`cec_check` 36/36（含升级版 `cec_div_core_arith` L1–L6 SMT 完备证明）+ 13/13 FI、`SBY` 12/12、`lint` 42 dirs+chip+soc 0 告警、8T `fm_gate` **92/92 PASS（0 周期差）**、`linux26` **26/26 PASS（`PMU_CMP=1`, `SVA=1`, 0 差）**。独立 `div_core`：CPL **`0.77 → 0.59 ns`（`−180 ps`）**、WNS **`−0.18 → −0.01 ns`（`+170 ps`）**、TNS **`−18.84 → −0.22 ns`（`−98.8%`）**、r2r `0.67 → 0.61 ns`、面积 `2,823.83 → 3,250.47 µm²`（`+426.6 µm²`）、`0/0` DRC；整块 `exu`：CPL **`0.82 → 0.71 ns`（`−110 ps`）**、WNS **`−0.24 → −0.11 ns`（`+130 ps`）**、TNS **`−1,013.79 → −411.72 ns`（`−59.4%`）**、`g_div[0].u_div/u_core` 彻底退出 Top-25、面积 `55,762.47 → 56,849.97 µm²`（`+1.95%`）、`0/0` DRC。

> **2026-12-26 `rtl/lp-amo`（Candidate 2 删除 `sdu.sv` 内 `HAS_AMO` AMO ALU，迁至 LSU `lp_amo`）**：
> - `sdu.sv` 删除参数 `HAS_AMO` 及 `is_atomic`/`amo_op`/`amo_w`/`src1_rdata` 端口与 64-bit AMO ALU，两路 SDU（口 11/12）均简化为 0 门纯线透传 `result = src2_rdata`（AMO 运算统一迁至 LSU 1 项 Post-STQ 引擎 `lp_amo.sv` 的独立 1 拍 `AMO_COMP` 级）。

> **2026-12-26 `rtl/fp160-banked`（EXP-121 `4B×2W_sh_2fpu` 纯 FF `due_now`/`due_next` 与 `FDIV` `wb_next` 导出）**：
> - `mul_pipe.sv` 导出纯 FF `due_now_v`/`due_now_uop`（`valid_q[STAGES-1]`）与 `due_next_v`/`due_next_uop`（`STAGES >= 2` 时取 `valid_q[STAGES-2]`，否则 0）；`fp_pipe_unit.sv` 透传纯 FF `due_now_fp/bank` 与 `due_next_fp/bank`（仅计 `dest_en && dest_preg[8]`）；
> - `exu_iter_ctl.sv` 导出纯 FF `due_now_raw`（`busy_q && cnt_q == 0`）与 `due_next_raw`（`busy_q && cnt_q == 1`）；`fp_div_unit.sv` 透传纯 FF `due_now_fp/bank`、`due_next_fp/bank` 及下拍完成旁路信号 `wb_next`/`wb_next_uop`（供 `exu.sv` 生成 `exu_fdiv_byp_next_v/preg` 与 `exu_fpu_due_{now,next}_bank`）。

> **2026-12-25 `rtl/w75b-alu-byp`（Wave 7.5 W7.5-B，严格 0-cycle：`EX → PRF Bypass → EX` 关键环路消墙）**：
> - **`exu_fu_pkg.sv`**：在 RR 拍 `alu_decode_fn` 预译码并寄存 `alu_ctl_t` 新增控制位：`add_sh_lo[3:0]`（`1 << add_shamt`，驱动 `[31:0]` 及跨界位 `[34:32]`）、`add_sh_hi[3:0]`（`w_zext_a ? 4'b0 : (1 << add_shamt)`，将 `w_zext_a` 零屏蔽折叠进 RR 寄存器并天然按低/高 32 位拆半扇出）、`cmp_signed`、`add_hi`（`add && !w_res`）、`add_w`（`add && w_res`）及 7 位独热 `non_add_sel[6:0]`（消除 EX 拍内 7/3/3/2 输入 OR 树）；对 `slt`/`sltu`/`min*`/`max*` 同步置位 `ctl.sub = 1` 以复用主 64 位减法器进位输出。
> - **`alu.sv`**：① 用 `add_sh_lo`/`add_sh_hi` 驱动平坦单级 4 路 `add_a` 选择（消除串行 `opa_w` 3:1 与 2-bit `add_shamt` 译码扇出树）；② 64 位加减法复用 `add_cout` 直接产出 `lt_u = !add_cout`、`lt_s` 及 `pick_a = ctl.mm_max ^ cmp_lt`（消除 3 份独立 64 位比较器 `lt_s`/`lt_u`/`eq`，减轻 `opa`/`opb` 扇出与面积）；③ 位操作 `bclr`/`bset`/`binv` 采用两级 8×8 译码生成 `bit_mask` 切短 `lg_bit_b` 路径；④ 将 7 路非加法结果经 `u_non_add` 并行汇合后与 `add_res` 置于末级 2:1 mux，并将 `*W` 符号扩展 `add_res[31]`（早 1 级完成）经 `ctl.add_w` 并入高半字非加法侧（消除 `add_res[63:32]` 后的串行 `w_res` mux）。
> - **`alu_bitcnt.sv`**：移除 `alu.sv` 前置 `cnt_x` mux，直连 `opa` 与 `ctl.w_cnt`；将 `clz`/`ctz` 拆为并行低/高 32 位 `ttg_first_set`（5 级）后按 `w_cnt` 汇合；将 `cpop`/`cpopw` 改为 8×3 级 8-bit CSA 计数 → 4×5-bit 加 → 4:2 CSA → 单次 7-bit 加法（消除原 9 拍级联 CSA 墙）；高 57 位仅 4 源 OR 汇合。严格 0-cycle，零 `exu` 外部端口改动。

> **2026-12-21 `rtl/fu-rewrite`（Clean-room FU 重写：1-CPA FMA + LZA、平衡 I2F、Radix-4 SRT FDIV/FSQRT 与 INT DIV）**：
> - **P1 `fp_fma_core.sv`（6 拍，严格保持 `FP_FMA_LAT = 6`，收回 `+17.98%` `fd-matmul` 损失）**：彻底消除 `w6b` 的三重 CPA 反模式（`106b` CPA + `3× 164b` KS + 串行 `3× clz64`），改为经典 **1-CPA 融合 + 并行 Schmookler-Nowka LZA**：
>   - `S0`：译码、特殊值判定、解包与次正规 `clz64` 规格化；
>   - `S1`：53×53 Radix-4 Booth（27 行正扩展 `u_j`）+ 前 5 级 Wallace 3:2 压缩（27→4 行，109b 无 `CONST_FIX` 进位泄漏）‖ 加数 `C` 163b 右移对齐与 `c_stk` 收集；
>   - `S2`：剩余 2 级 3:2 压缩 + 常数 `-(K<<2)` + `c_aligned`（或 `~c_aligned`）终级 4:2 CSA 折合为单一 164b `(sum, carry)` 对；
>   - `S3`：**单一 164b Kogge-Stone 双输出（`sum0 = A+B`, `sum1 = A+B+1`）CPA**（`eff_sub` 负数一律取 `~sum0`，无二次增量器）‖ **Schmookler-Nowka LZA** 与并行 `clz163`；
>   - `S4`：按 `lz_lza` 左移规格化 + ±1 LZA 误差修正 + sticky OR 与 `exact_zero`；
>   - `S5`：次正规右移、IEEE-754 舍入（53b/24b）、舍入后下溢（RISC-V tininess-after-rounding）、打包与 `fflags`。
> - **P1 `fp_i2f_core.sv`（2 拍，保持 `FP_I2F_LAT = 2`）**：将原 S0 串联的 `0 - val_ext` + `clz64` 拆分：S0 仅做符号扩展、显式 64b Kogge-Stone `mag = |val|` 与 8b 粗粒度 `byte_nz[7:0]`；S1 完成 `lz_hi`（3b 优先级编码）+ 字节级粗移 + `clz8` 细编码 + 0..7b 细移 + 舍入打包。
> - **P2 `fp_div_core.sv`（Radix-4 SRT，2 bit/拍）**：用 Carry-Save 余数 `(w_s, w_c)` + 截断 7b CPA + QDS 表 + 4:1 倍数选择（`±d, ±2d` 或开方试商）+ 3:2 CSA + on-the-fly `Q`/`QM` 转换替代串行恢复减法器，末拍单次 CPA 修正负余数（`if w_final < 0: Q ← QM`）并生成精确 sticky。
> - **P3 `div_core.sv`（Radix-4 SRT，2 bit/拍）**：用同样的 Carry-Save + QDS + on-the-fly `Q`/`QM` 替代原 3× 并行 66b Kogge-Stone 减法器，保留 early-out 与完整 RV64M 语义。
> - **P5 0-cycle 微优化（相对 `trace-model-fu-rewrite @ ae34819` 严格 0 拍变化）**：
>   - `div_core.sv`：`clz64` 在 `a_neg ? ~x : x` 上与 `ks_neg_w` 并行计算，负 2 的幂（`(~x & -x) == 0`）仅减 1，切断 `ks_neg_w → clz64` 串行链；
>   - `fp_fma_core.sv`：1 级 Wallace 3:2 CSA 由 `S1`（28→6 行，`NL=4`）移入 `S2`（6→4→3→2），平衡 `S1`/`S2` 延迟；
>   - `fp_div_core.sv`：在 8b CPA + QDS 并行预计算 5 路 on-the-fly `(Q, QM)` 候选，晚到的 `q_dig` 仅驱动末级 5:1 mux。

> **2026-12-21 `rtl/w6b-exu`（Wave 6 W6-B，严格 0-cycle 消墙：FMA Stage 1a 乘法器 Carry-Save 结构化 + ALU 64-bit Kogge-Stone）**：
> - **`fp_fma_core.sv`（`STRUCT` 参数，默认 `SYNTHESIS` 下为 1）**：Wave 5 `core_tile` DC（`ULVT=0`, `0.667 ns`）中 Stage 1a `s1_ma_q[42] -> s1b_p_hl_q[52..37]` 占 Top-100 中 `21×`（`1.0932 ns`），根因是 DC 将 4 路 `27×27` `*` 综合成串行 `AD1V0P5C` 行波加法器 + `XNOR2V3`（fo=59）/ `NAND2V3`（fo=56）。改用 **2 路并行 Modified Radix-4 Booth + Wallace 3:2 压缩树直接模 `2^106`（消除 4 路 Carry-Save 间的进位泄漏，同时消除整个 Stage 1a CPA！）**：`lo = ma_lo[26:0] * mb[52:0]`（106b）、`hi = ma_hi[25:0] * mb[52:0]`（79b，代表 `[105:27]`），寄存 `(lo_sum, lo_car, hi_sum, hi_car)`（共 370 FF vs 原 212 FF，`+158 FF/FMA`）；**Stage 1b** 仅需 2 级 3:2 CSA（`4→2`）+ 显式 106-bit Kogge-Stone CPA 一次性重组乘积 `prod106`。延迟严格保持 `FP_FMA_LAT = 6`（0-cycle，零 `trace-model` 改动，零端口改动）。
> - **`alu.sv`**：Wave 5 `core_tile` DC 中 `alu_ctl_q[0][add_shamt][0] -> exe2prf[0][result][47] -> prf -> slot_q[4][src2_rdata][47]` 达 `1.1028 ns`（`u_exu` 内占 `0.81 ns` / 20 级，`V0P5` 弱驱动进位链）。将 `add_a` 移位选择与 64-bit 加减法改为显式 `unique case (ctl.add_shamt)` + **显式 6 级 64-bit Kogge-Stone 加法器**（0-cycle，零端口改动）。

> **2026-12-19 `rtl/zicond`（新增 RISC-V `Zicond` 扩展：`czero.eqz` / `czero.nez`）**：
> - **`exu_fu_pkg.sv`**：`alu_ctl_t` 新增 `czero`、`czero_nez` 2 bit 预译码控制位；`alu_decode_fn` 增加 `F7_CZERO = 7'h07`、`czero_r = (func7 == F7_CZERO) && reg_form`，并在 `srl_other` 与 `ctl.lg_and` 中排除 `czero_r` 避免 `srl`/`and` 共触发（`idu_ctrl_decode.sv` 对 `OP` + `funct7 != 1` 已直接路由至 `CLS_OP_ALU`）。
> - **`alu.sv`**：纯组合计算 `opb_zero = (opb == '0)`、`czero_zero = ctl.czero_nez ? !opb_zero : opb_zero`、`czero_res = czero_zero ? '0 : opa`，与 `pack_res` 共享 `u_res` 的 `src[6]` 槽位（`NSRC = 8` 保持 2 的幂，不增加 `ttg_onehot_mux` 树深与关键路径延迟）。

> **Wave 3D 时序消墙（`rtl/w3d-lsu-exu-timing` — W16a + W16d）**：
> - **W16a（`div_core.sv` / `div_unit.sv`，Type B）**：将整数除法器由单拍双步 Radix-16（4 bit/拍，55 级，`DIV_MAX_LATENCY = 17`）改为 **单步 Radix-4（2 bit/拍，early-out 3..33 拍，`DIV_MAX_LATENCY = 33`，`CW = 6`、`lat_m1[5:0]`）**，仅需单级 3 路并行 66-bit Kogge-Stone 减法比较（`1d/2d/3d`），将 `div_core` 组合深度减半；同步更新 `trace-model` `config.h`（`CONFIG_DIV_LATENCY = 33`）与 `Fu.h::div_radix4_latency` 并由 `make cfg` 重新生成 `ttg_cfg_pkg.sv`。
> - **W16d（`mul_core.sv`，Type A 0-cycle）**：将原集中于 Stage 2（`t+2`）的 128-bit Kogge-Stone 末级进位传播加法跨 `t+1 → t+2` 边界拆分为 **8×16-bit Kogge-Stone 进位选择（Carry-Select）**：Stage 1（`t+1`）Wallace 压缩后并行计算 8 个 16-bit 块的 `s0_d[0..7]`、`s1_d[1..7]` 与块级 `bg_d[0..6]/bp_d[1..6]` 并寄存（共 253 FF，少于原 256 FF `sum_q/car_q`）；Stage 2（`t+2`）仅做 3 级 7-bit Kogge-Stone 块间进位前缀 + 16-bit 2:1 选择与高低半字输出，显著压低 `mul_core → prf → exu/u_slot` 关键路径。
> - **实测 12nm 商用工艺 DC（4C 标准 `compile_ultra`，`0.667 ns`，`RVT+LVT`，`ULVT=0`）**：`div_core` CPL **`0.64 ns`**（`rem_q → rem_q` `0.69 ns`，`1,909.7 µm²`）；`mul_core` CPL **`0.54 ns`**、WNS **`0.00 ns`**、TNS **`0.00 ns`**（Stage 2 `bg_q → result[63]` `0.54 ns` / `+0.05 ns` slack，Stage 1 `mid_q → s1_q` `0.59 ns`，`9,230.9 µm²`）。`div_check` 103,528 次 / `mul_check` 3,999,998 次 / `w3d_lsu_exu_eq` + FI 全通过，`fm_gate` 78/78 零偏差。

> **2026-12-16 `rtl/wave1-0cyc`（纯 0-cycle Wall E：`fp_div_core.sv` S0/S1 流水拆拍，总延迟 11/13/19/23 拍严格不变）**：
> - **`fp_div_core.sv`**：将原 `accept` 单拍内串联的 `clz64` → 64b 桶形移位 → 53b `ma >= mb` 比较 → 58b 减法 → 13b 指数减法（54 级 / `1.44 ns`）拆为两拍并吸收进既有 `run` 拍（仅增 1 bit `prep_q`，复用 `rem_q/dvs_q/quo_q` 传参）：
>   - **S0（`accept` 拍）**：指令译码、特殊值判定（NaN/Inf/Zero/Illegal）、并行 `clz64` 与无偏指数 `ea/eb` 计算，清零特殊值路径的 `prep_q`；
>   - **S1（首 `run` 拍，`prep_q == 1`）**：纯 FF 驱动 52b 次正规左移规格化；FSQRT 完成 `rad - (1<<54)` 与指数折半（随后 9 / 18 拍 × 3 bit 迭代，分别早 2 / 3 拍完成）；FDIV 统一在 S1 内并行完成预对齐（`ma - mb` / `2*ma - mb` 与 `3*mb` 并行）+ 单级 Radix-4 并行 3 路比较（直接产出 `q0, q1, q2` 共 3 bit 商），随后 8（S，共 27 bit，早 1 拍完成）/ 17（D，共 54 bit = `q0` + 52b 尾数 + 1b guard，`rem_q != 0` 精确等价 sticky）拍 × 3 bit 迭代。总完成拍数与 IEEE-754 位级结果 100% 等价（`fp_synth_check` + `tests/fp_div_0cyc_eq/` 证明）。

> **2026-12-10 `rtl/prf-p2a`（BRU 并入 Port 4/5 + 输出 `JAL`/`JALR` 链路值 `result`）**：
> - `bru.sv` 新增 `output logic [XLEN_BITS-1:0] result`（`is_jump ? pc_plus4 : '0`，零新增加法器，直接复用既有 `pc_plus4`），配合单 uop `JAL`/`JALR` 在 Port 4/5 一次完成目标判定与链路值写回/旁路。

> **2026-11-28 `rtl/iss-rr`（Wall #2 + Wall #3）**：
> - **Wall #3**：将 `fp_fma_core` 原 Stage 1（`53×53` 乘 + `163b` 对齐 + `163b` 比较/加减/判零）拆为 **S1a（乘法 + C 对齐 → `s1b_*_q`）** 与 **S1b（加减 + 符号 + exact_zero → `s2_*_q`）**，总延迟从 3 拍增至 **4 拍**（`FP_FMA_LAT = 4`，由 `trace-model` `CFG_FP_FMA_LAT = 5` 同步至 `ttg_cfg_pkg.sv`）；
> - **Wall #2**：`exu_iter_ctl` 将 `wb_next = live && (cnt_q == 1)` 对齐到 `live`，并新增提前 2 拍组合信号 `wb_in2 = (accept && (lat_m1 == 1)) || (live && (cnt_q == 2))`（经 `div_unit` 输出 `div_wb_in2`，兼容 early-out `L=2`）。

旧文档名 `exu_int`，现与目录名一致改为 `exu_fu`；旧内容描述的是 rv32 时期的 spec / trace 回放体系，没有沿用。

## 1. 职责

功能单元：真正做运算的部分，以及多周期单元自己的在飞状态。分三类（和模型 `FuMode` 一致）：

- **单周期**（SINGLE）：ALU、BRU、AGU、SDU，输入槽里的指令这一拍就出结果，没有状态；CSR 单元没有硬件（见下）；
- **流水线**（PIPE）：定延迟、每拍可收一条：MUL（延迟 `MUL_MAX_LATENCY = 3`），浮点的 FMA（`FP_FMA_LAT = 6`，EXP-081 由 4 拍拆为 6 拍）、FMISC（`FP_MISC_LAT = 2`，含 2 拍流水化 `fp_fcvt_core`）、I2F（`FP_I2F_LAT = 2`）；
- **迭代**（ITER）：一次只做一条、延迟按操作而变：DIV（**1 个单步 Radix-4 + Early-out 变延迟除法器**，`DIV_MAX_LATENCY = 33`，实际延迟 `3..33` 拍，完成前 2 拍经 `wb_in2` 通知 ISU 预留写回口，完成前 1 拍在 EXU 侧唤醒消费者）、浮点的 FDIV（除法 / 开方，单精度 `FP_FDIV_S_LAT = 11`、`FP_FSQRT_S_LAT = 13`，双精度 `FP_FDIV_D_LAT = 19`、`FP_FSQRT_D_LAT = 23`）。

槽、口内仲裁、写回、flush / 分支号清除的分发都在 `exu_ctrl`；本模块只在一处自己处理 flush：MUL / DIV / 浮点这些会把指令留在单元里若干拍的 FU，要自己杀掉被全局 flush 或误预测杀死（比被预测错的分支更年轻）的在飞指令。

CSR 单元（模型 `FuKind::CSR`）没有运算也没有 FU 侧状态：CSR 指令在槽里被 `exu_ctrl` 当作单周期 FU 处理，读数据由 CSR 文件给（原来有一个只有握手的 `csr_fu.sv`，没有被任何地方实例化，2026-11-18 已删除）。

模型里 FU 没有运算：地址、存储数据、分支结果取自 trace 的事实，只建模"何时能收、何时完成、flush 对在飞指令做什么"。RTL 真算，由逐条提交的函数模型检查（`scripts/fm_gate.sh`）对账。

## 2. 配置（`ttg_cfg_pkg` / `exu_fu_pkg` / `exu_ctrl_pkg`，现行默认）

`back_top/exu.sv` 实例化的 FU 共 26 个（加上没有硬件的 CSR 单元，对应 `exu_ctrl` 的 27 个 FU 实例，`TOTAL_FU_COUNT = 27`）：

| FU | 实例数（常量） | `exu.sv` 里的实例 → 叶子 | 模式和延迟 | 所在口 |
| --- | --- | --- | --- | --- |
| ALU | 6（`ALU_NUM`） | `g_alu[i].u_alu` → `alu` | 单周期 | 0..5 |
| BRU | 2（`BRU_NUM`） | `g_bru[i].u_bru` → `bru` | 单周期 | 4、5（与 ALU 共享） |
| AGU | 5（`LSU_AGU_COUNT`；2 仅 load、2 共享、1 仅 STA） | `g_agu[i].u_agu` → `agu` | 单周期 | 6..10 |
| SDU | 2（`LSU_SDU_COUNT`） | `g_sdu[i].u_sdu` → `sdu` | 单周期（纯直通） | 11、12 |
| MUL | 2（`exu_fu_pkg::MUL_NUM`） | `g_mul[i].u_mul` → `mul_unit`（`mul_core` + `mul_pipe`） | 流水线，3 拍 | 0、2 |
| DIV | 1（`exu_fu_pkg::DIV_NUM`） | `g_div[i].u_div` → `div_unit`（`exu_iter_ctl` + `div_core`） | 迭代，变延迟 3..33 拍（1× Radix-4 Early-out） | 1 |
| FMA、FMISC、I2F | 2、3、2 | `fp_pipe_unit`（`mul_pipe` + `fp_core`） | 流水线，6、2、2 拍 | 13、14；13、14、15；2、3 |
| FDIV | 1 | `fp_div_unit`（`exu_iter_ctl` + `fp_core`） | 迭代，按操作 11 / 13 / 19 / 23 拍 | 15 |

5 个 AGU 即 5 个物理 AGU（统一覆盖 load 6..7、共享 8..9、STA 10）；`MUL_NUM = 2`、`DIV_NUM = 1` 是 `exu_fu_pkg` 常量，`exu_ctrl_pkg::N_MC = 3`、`N_FPU = 8`；`ttg_cfg_pkg.sv` 由 `make cfg` 同步生成。

其他：`XLEN_BITS = 64`；浮点寄存器宽度 `FLEN = 64`（`fp_pkg`，`FW`）；MUL 内部 `W = XLEN`，操作数带符号位共 `AW = XLEN + 1` 位，乘积 `2 * XLEN` 位。

## 3. 接口

`exu.sv` 在 generate 循环里直接实例化每个 FU（没有 bank 包装层），第 i 个实例接 `exu_ctrl` 平铺数组的第 i 项（`exu2fu_alu_op[i]`、`fu_alu_result[i]` 等；MUL / DIV 接 `exu2fu_mc_*[MC_MUL[i]]` / `[MC_DIV[i]]`）；所有 FU 均已删除 `ready` 和 `consume` 握手，单周期 FU 同时删除 `en`、`complete` 与 `clk`/`rst_n`。信号含义：

| FU | 入 | 出 |
| --- | --- | --- |
| ALU | `op`、`func3`、`func7`、`src1_is_pc`、`src2_is_imm`、`is_word`、`pc`、`imm`、`src1_rdata`、`src2_rdata` | `result` |
| BRU | `op`、`func3`、`src1_en`、`src1_rdata`、`src2_rdata`、`pc`、`imm`、`ftq_pred_taken`、`ftq_is_rvc`、`ftq_next_pc` | `br_taken`、`mispred`、`diag_val`（跳转目标或下一条顺序 pc） |
| AGU | `src1_rdata`、`imm` | `result` = `src1 + 符号扩展的 imm`，`XLEN` 位 |
| SDU | `src2_rdata` | `result = src2_rdata`（0 门纯直通，AMO 运算迁至 LSU `lp_amo`） |
| MUL、DIV | `en`、`flush_all`、`flush_br`、`flush_rob_idx/flag`、`func3[1:0]`、`is_word`、`src1_rdata`、`src2_rdata`、`rob_idx`、`dest_preg`、`dest_en` | `complete`、`result`、`done_rob_idx`、`done_dest_preg`、`done_dest_en`、`done_rob_flag`（DIV 另输出 `wb_in2`、`wake_valid`、`wake_preg`） |
| 浮点 | 同上再加 `func7`（FDIV）、`imm`、`src1_rdata`（整数源）、`fsrc1..3`、`frm` | 同上，`result` 换成 64 位 `fresult`，再加 `fflags`、`illegal` |

握手约定（`exu_ctrl` 与 FU 的合同）：ISU 已在发射前预约好功能单元互斥与写回周期，因此 FU 绝不会被反压；单周期 FU 的 `complete` 即 `exu_ctrl_slot` 的 `fu_en`；多周期 FU 只需按时输出 `complete` 并由 `mul_unit`/`exu_iter_ctl` 仿真断言无重入/无冲突即可。

## 4. 结构

```
 exu_ctrl ─ exu2fu_* ─► g_alu / g_bru / g_agu / g_sdu 各 N 个叶子（exu.sv generate；纯组合，无握手）
                    ─► g_mul → mul_unit = mul_core（乘法，3 拍展开）+ mul_pipe（STAGES=DEPTH-1 移位链）
                    ─► g_div → div_unit = exu_iter_ctl（无反压忙/倒计时）+ div_core（恢复除法）+ 载荷寄存
                    ─► fp_pipe_unit = fp_core（运算）+ mul_pipe（FP 载荷）     fp_div_unit = fp_core + exu_iter_ctl + 载荷寄存
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `exu_fu_pkg.sv` | — | AMO 编码、`MUL_NUM`、`DIV_NUM`、`alu_ctl_t`、`fu_uop_t` / `fp_uop_t`（uop 类型与宽度用 `dis_pkg::uop_op_e` / `UOP_TYPE_W`） |
| `alu.sv` | — | 整数 ALU（RV64I、*W、Zba / Zbb / Zbs / Zicond 子集） |
| `alu_decode.sv` | — | 把 `op / func3 / func7 / imm[4:0]` 译成 `alu_ctl_t` 的互斥选择位 |
| `alu_shift.sv`、`alu_clmul.sv`、`alu_bitcnt.sv` | — | 漏斗移位器、无进位乘法、clz / ctz / cpop / sext / rev8 / orc.b |
| `bru.sv` | — | 分支：条件、目标、误预测判定 |
| `agu.sv` | — | 地址加法（5 个实例） |
| `sdu.sv` | — | 存储数据直通（`result = src2_rdata`，已删除 `HAS_AMO` ALU） |
| `mul_unit.sv` | — | 乘法 FU：乘法器 + 移位寄存器 |
| `mul_core.sv` | — | 乘法器，跨 3 拍 |
| `mul_pipe.sv` | — | 固定延迟无反压的 `STAGES = DEPTH - 1` 拍移位寄存器（MUL 和浮点流水 FU 共用） |
| `div_unit.sv`、`div_core.sv` | — | 除法 FU、Radix-4 SRT 除法器 |
| `exu_iter_ctl.sv` | — | 无反压迭代 FU 的控制骨架（DIV 和 FDIV 共用，仿真断言 `!(en && live)`） |
| `fp_pipe_unit.sv`、`fp_div_unit.sv`、`fp_core.sv` | — | 浮点 FU 封装与双路径选择：默认仿真走 `fp_core`（DPI SoftFloat），`SYNTHESIS` 或 `-DFPU_REAL` 走自研可综合核心 |
| `fp_arith_pkg.sv`、`fp_misc_core.sv`、`fp_i2f_core.sv`、`fp_fcvt_core.sv`、`fp_fma_core.sv`、`fp_div_core.sv` | — | 自研可综合 RV64FD 算术核心 |

几个非平凡的块：

- **`alu`**：同前，移除了 `en`/`consume`/`complete`/`ready`。
- **`mul_core`**：同前，共 3 拍；`mul_pipe`（`STAGES = DEPTH - 1`）精确在完成拍报 `complete`。
- **`mul_pipe`**：`STAGES = DEPTH - 1` 级无停顿移位链，`s = 0` 在 `en` 有效时压入，每拍向 `STAGES - 1` 移动并在沿上应用 Flush/误预测杀死，`complete` 取末级输出（当 `DEPTH=2` 时仅 1 级；`DEPTH >= 2`）。
- **`exu_iter_ctl` + `div_core`**：收到 `en` 即装载 `busy_q=1`、`cnt_q = lat_m1`，每拍递减，`cnt_q == 0` 报 `complete` 且下拍自然释放（无需 `consume`），`wb_next = live && (cnt_q == 1)`（`div_unit` 内部用它产生 `wake_valid`，不再出端口）；`wb_in2 = (accept && lat_m1 == 1) || (live && cnt_q == 2)`，即提前 2 拍的写回预告，口 1 的经 `exe2iss_div_wb_in2` 送 ISU（适配 ISS → RR → EX 两拍）。仿真下 `$error` 检查 `!(en && live)` 保证不重入。

## 5. 一拍内的数据流

### 5.1 单周期 FU

输入来自 `exu_ctrl` 的口寄存器，纯组合出结果。BRU / AGU / ALU / SDU 均无内部寄存器状态。

### 5.2 MUL（每拍一条进、一条出）

t：操作数进 `mul_core`、载荷进 `mul_pipe[0]`；t+2（或 `t + DEPTH - 1`）：末级有效即 `complete = 1`。

### 5.3 DIV 和 FDIV

接收（`en` 且不忙）那拍载荷与操作数入寄存器，之后每拍 `cnt_q` 减 1；提前 2 拍口 1 DIV 输出 `div_wb_in2 = 1`（ISU 那一拍不在口 1 发射）；`cnt_q == 0` 时报 `complete = 1` 并自动清空 `busy_q`，下拍起接收后续请求（ISU 由本地 `div_busy_q` / `fdiv_cnt_q` 与 `exe2iss_div_wb_in2` 保证无重入和写回不冲突）。

### 5.4 杀死和清分支位

flush 由 `exu_ctrl` 送来：`exu2fu_flush_all = rob_bcast_flush`；`exu2fu_flush_br` 加 `exu2fu_flush_rob_idx / _rob_flag` 表示误预测，在飞指令比这个 ROB 号更年轻（`ttg_util_pkg::ttg_rob_younger`，9 位 `{rob_flag, rob_idx}` 循环年龄比较）即杀。没有分支掩码。

## 6. 关键路径与深度

单模块综合深度 **73 层**（exu（含 exu_ctrl 和全部功能单元）；2026-11-18；`scripts/synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`，生成门代理，不是时序）。综合报告给出的最长路径：从 `\u_ctrl.u_slot.g_slot[1].slot_q [107]` 到 `\exe2prf_entry_uop_result [1343]`。已知的一个数字：提交 `48d547e` 的说明记录 `mul_unit` 单模块综合从 209 层降到 90 层（那次提交时测的，本文没有复测）。其余 FU 没有单独测过。以下是从代码读出的，未综合验证：

| 路径 | 内容 |
| --- | --- |
| ALU 最长路径 | 槽 → 操作数选择（`src1_is_pc`、`src2_is_imm`）→ 加减法器或移位 / clmul / bitcnt → 9 路独热选择 → *W 符号扩展 → `result`；之后它还要经 `exu_ctrl` 口内仲裁和 PRF 旁路比较才回到下一拍的槽 |
| BRU | 比较（64 位）→ 条件 → `br_taken` → `mispred`（要和 `ftq_next_pc == 目标` 的 64 位比较），再进 `exu_ctrl_br_arb` |
| DIV 接收拍 | 取绝对值 → 2 步恢复除法（两级 64 位减法比较）→ 寄存 |
| `mul_core` t+2 拍 | 8×16-bit Carry-Select：Stage 1 预计算各 16b 块 `s0/s1/bg/bp`，t+2 拍仅 3 级 7-bit Kogge-Stone 块进位前缀 + 16b MUX2 → 选半 → `result` |

本分支和深度有关的改动：

| 改动 | 提交 | 作用 |
| --- | --- | --- |
| 乘法器摊在 3 拍延迟上 | `48d547e` | 操作数寄存、乘积存成和 + 进位、再做进位传播加法；综合用 Wallace 树 + Kogge-Stone；`mul_unit` 209 → 90 层；周期不变 |
| 乘法器 Radix-4 Booth + 1× Radix-16 Early-out 变延迟除法 + 自研可综合 RV64FD FPU | `EXP-061` | `mul_unit` 40,041→27,473 cells (−31.4%)/30 层；`div_unit` 缩为 1 个 Radix-16 双 Radix-4 + Early-out（2..17 拍，EXU 动态唤醒），`div_unit` 12,340 cells / 50 层，`isu` 1,079,759→1,071,347 (−8,412) / 60 层；新增全套自研可综合 RV64FD FPU（`fp_misc_core` 1,874/39 层、`fp_i2f_core` 1,790/73 层、`fp_fcvt_core` 4,646/83 层、`fp_fma_core` 33,776/98 层、`fp_div_core` 10,885/73 层）；整块 `exu` 304,977 cells / 98 层 |

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- **模型的 `fu::compute`**：AGU 地址、SDU 数据、分支结果取自 trace 事实；RTL 真算。BRU 的误预测判据两边等价（`Fu.h` 的 `resolve_branch`）；
- **`fp_trap`**：模型里 FP / CSR(fflags / frm / fcsr) uop 若 trace 事实显示"以非法指令陷入"，就把 `illegal_inst` 置位；RTL 由 `fp_core` 的 `illegal` 输出经 `exu2rob_entry_uop_illegal` 报给 ROB（FP 口的完成报告带这一位），`mstatus.FS == Off` 另有 `csr2rob_fs_off` 去 ROB；本文没有逐条比对两者的判据与模型的 `fp_trap`；
- **`Assert`、调试打印、`tbhook`**：RTL 不带，仿真断言只有 `mul_pipe` 的深度、`mul_unit` 的"完成未取走"和 `exu.sv` 里 ALU / BRU 的 `complete == en`。

RTL 与模型保持一致的细节（读模型时容易误判为 bug）：

- MUL / 浮点流水 FU 的接收先判满再弹出；DIV / FDIV 的接收先判忙再取走（与模型 `Exu::exec` 里 PIPE 先推后弹、ITER 先看 `busy` 一致），所以取走那拍同一个 FU 不接新指令（ITER）；
- 新项的完成周期 = 接收周期 + 延迟 - 1（模型 `done_cycle = now + depth - 1`）；
- DIV 的 *W 版延迟减半对应模型 `div_latency(word)`；ISU 里 `Isu::get_latency` 也用同一个函数。

配置相关的有意取舍：

- **`fp_core` 综合与仿真双路径**：默认仿真通过 DPI 调 Berkeley softfloat（`tb/fp_dpi/fp_dpi.cpp`），与函数模型逐位一致（`tests/fp_dpi`）；综合时（`SYNTHESIS`）或开启 `-DFPU_REAL` 仿真时，走自研可综合 RV64FD 算术核心（`fp_misc_core` / `fp_i2f_core` / `fp_fcvt_core` / `fp_fma_core` / `fp_div_core`），并非占位。
- **AGU 5 个物理实例各服务对应端口**（共享口 4 在 `isu_iq_select` 选口并由 `exu_ctrl_lsu_req` 复用 `exu.sv` 的 `g_agu[4]`）；
- `exu_fu_pkg.sv` 的注释里引用的 `config.h:371-398` 行号和 `alu_decode.sv` 头注释里的 `docs/modules/exu_int.md` 都是过时引用；`alu_decode.sv` 说"ALU 口见不到 UOP_JUMP，所以模型里 JUMP 时 `operand2 = 4` 的分支不翻译"，该模型分支现在已不存在（Fu.h 里没有运算）。

未核对（继承自旧文档）：

- 旧文档关于 `rol` / `ror` 移位量为 0 时 C++ 未定义行为的疑点（D-EXU-1）：当前模型没有 ALU 运算，该疑点已无对象；RTL 实现是正确旋转；
- 旧文档的变异检查表（47 个变异）和覆盖统计：随 `spec/`、`tests/exu_fu` 退役，没有重跑。

## 8. 验证

- **最新整核门禁（2026-12-02，`EXP-079 main`，`3b54312`+`c5f9d48` 底座）**：全仓 `lint`（41 目录）+ `lint_chip` + `lint_soc` 0 告警/错误；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `fm_gate` **78/78 PASS**（相对 `trace-model 2197f4f` 0 周期偏差）；`soc_gate`（w64+w128）**11/11 PASS**；`eda` Linux 26 窗对齐 **26/26 PASS**（共 `132,600,077` 条指令，0 FM 不一致，PT/UP 指纹全等）；12nm 商用工艺 Tier 1（`compute-node`，`exu`，`0.50ns`，`PT_LINK_STATUS=1`）：总面积 `82,959.76 → 81,721.51`（**−1.49%**）、`Leaf 341,003 → 335,167`、`Seq 7,652 → 7,421`、72 层、WNS `−1.70 → −1.57 ns`、TNS `−4,558.98 → −4,434.97`；`back_top (bb)` 总面积 `1,170,077.84 → 1,138,019.41`（**−2.74%**）。
- **EXP-072 整核门禁（2026-11-28，`rtl/exu-clean`）**：`lint_chip` & `lint_soc` 0 告警；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1` `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 全通；Linux 26/26 窗对齐。
- **门禁**：`scripts/fm_gate.sh` 77 个程序，每条提交对比函数模型，周期对 `scripts/ref_cycles.txt`。名字对得上 FU 的程序：`bitmanip-boundary`、`bit`、`shift`（ALU 位操作）、`mul-longlong`、`div`、`atomic-boundary`（SDU 的 AMO）、`csr-alias-boundary`、`fd-basic`、`fd-fcvt`、`fd-fdiv`、`fd-fsqrt`、`fd-matmul`（浮点 FU）；没有逐个核对每个程序实际覆盖了哪些操作。
- **乘法器**：`scripts/mul_check.sh`（`tb/mul/mul_check_top.sv`、`tb/mul/mul_check.cpp`）：随机和角点操作数，对比 `STRUCT = 1`（Wallace 树）、`STRUCT = 0`（`a * b`）和 C++ 参考，逐拍比较（t 拍操作数对应 t+2 拍结果）；提交 `48d547e` 记录 400 万个乘积相等。
- **浮点**：`tests/fp_dpi`（DPI 运算对函数模型的差分测试）、`tests/fp_chain`（`rv64imafd` 小程序在 RTL 上逐提交检查）。
- **Lint**：`scripts/lint_chip.sh` 0 告警。
- **没有除 MUL 之外的模块级测试**：ALU、BRU、AGU、SDU、DIV 目前只靠整核对账；旧的随机 trace + 变异体系已退役。**待补**：ALU（含 Zb* 的各编码）、DIV（除数为 0、`INT_MIN / -1`、*W）、BRU（各 `func3`、JALR 清最低位）各补一个和 C++ 运算参考并排的随机测试，像 `mul_check` 那样。

## 9. 参数与开关速查

`ALU_NUM`、`BRU_NUM`、`LSU_AGU_COUNT`、`LSU_SDU_COUNT`、`MUL_MAX_LATENCY`、`DIV_MAX_LATENCY`、`FP_FMA_LAT`、`FP_MISC_LAT`、`FP_I2F_LAT`、`FP_FDIV_S_LAT`、`FP_FSQRT_S_LAT`、`FP_FDIV_D_LAT`、`FP_FSQRT_D_LAT`、`FPRF_NUM`（`ttg_cfg_pkg`）；`MUL_NUM`、`DIV_NUM`（`exu_fu_pkg`）；`mul_core` 的 `STRUCT`（由 `SYNTHESIS` 决定，`mul_pipe` 的 `DEPTH`、`UOP_T`、`div_core` 的 `LAT` 是实例化参数）；`SYNTHESIS`（`fp_core` 和 `mul_core` 的两套实现）。

## 10. 变更记录
- 2026-12-26（`rtl/lp-amo`，Candidate 2）：`sdu.sv` 删除 `HAS_AMO` 参数、AMO 端口与 64-bit AMO ALU，口 11/12 均为纯直通 `result = src2_rdata`（AMO 运算迁入 `rtl/backend/lsu/lp_amo.sv`）。
- 2026-12-26（`rtl/zfa-zihpm`，RVA23 `Zfa` + `Zfhmin` 标量浮点扩展，严格保持既有 `FP_MISC_LAT=2` / `FP_I2F_LAT=2` 与 0 周期影响）：① `fp_arith_pkg.sv` 新增 `CANON_NAN16 = 16'h7e00`、`fp_nanbox16` / `fp_unbox16`；② `fp_misc_core.sv` 新增 `Zfa` `fminm/fmaxm.{s,d}`（`funct5=5'h05, func3=2/3`，任一操作数 NaN 返回规范 qNaN，仅 sNaN 置 NV）、`fleq/fltq.{s,d}`（`funct5=5'h14, func3=4/5`，静默比较，仅 sNaN 置 NV）与 `Zfhmin` `fmv.x.h`（`funct5=5'h1c, fmt=2, rs2=0, func3=0`，不解箱直接符号扩展低 16 位；`fclass.h` 非法）；③ `fp_fcvt_core.sv` 在既有 2 拍流水内新增 `Zfhmin` `fcvt.{s,d}.h`（S0 10-bit CLZ 精确升宽直出）、`fcvt.h.{s,d}`（S0 14-bit 紧凑次正规移位 + S1 共享舍入/溢下溢/舍入后微小判断）与 `Zfa` `fround/froundnx.{s,d}`（`funct5=5'h08, rs2=4/5`）、`fcvtmod.w.d`（`funct5=5'h18, fmt=1, rs2=8, func3==1` 静态 RTZ 校验，模 `2^32` 截断回绕 + 符号扩展，NaN/Inf/超范围仅置 NV 否则按小数置 NX），并由 `fround`/`fcvtmod`/`fcvt.int` 共享单一 6-bit 移位量（`51 - exp[5:0]`）、单份 64-bit 右移器及 3 级门温度计掩码；④ `fp_i2f_core.sv` 在 S0 新增 `Zfa` `fli.{s,d}`（10-bit 32 项精简常量 LUT，以 `imm[21:17]` 索引，预打包入 `data_d`，零增 S1 关键路径）与 `Zfhmin` `fmv.h.x`（16-bit NaN-boxing；`fli.h` 非法）；⑤ `fp_core.sv` / `tb/fp_dpi/fp_dpi.cpp` / `tb/fp_synth/fp_synth_check.cpp` 同步支持全部 23 条指令。
- 2026-12-26（`rtl/fp160-banked`，EXP-121 `4B×2W_sh_2fpu`）：`mul_pipe.sv`、`fp_pipe_unit.sv`、`exu_iter_ctl.sv` 与 `fp_div_unit.sv` 导出纯 FF `due_now`/`due_next`（无当前拍 `flush`/`mispred` 门控）及 `fp_div_unit` `wb_next` 载荷，供 `exu.sv` 向 `lsu` 提供 `exu_fpu_due_{now,next}_bank[4]` 与向 `iss_rr_reg` 提供 `exu_fdiv_byp_next_v/preg`。
- 2026-12-25（`rtl/w75b-alu-byp`，Wave 7.5 W7.5-B，严格 0-cycle）：`exu_fu_pkg.sv` 在 RR 拍预译码 `add_sh_lo[3:0]`/`add_sh_hi[3:0]`、`add_hi`/`add_w`、`cmp_signed` 与 `non_add_sel[6:0]` 并让 `slt`/`sltu`/`min*`/`max*` 复用 `ctl.sub`；`alu.sv` 改为平坦单级 `add_a`、共享 `add_cout` 比较、8×8 `bit_mask`、7:1 `u_non_add` + 末级 2:1 `add_res` 与并行高半字 `w_res` 符号扩展；`alu_bitcnt.sv` 改为无 `cnt_x` 前置 mux 的并行 32b `clz`/`ctz` 与 8×8b CSA + 4:2 CSA `cpop`/`cpopw`；新增等价与故障注入测试 `tests/w75b_alu_eq/`（250,002 ALU 向量 + 20,000 控制周期 + 4 项 FI 全过，`alu_zicond_eq` 200,002 向量 + 3 项 FI 全过）；12nm Tier-2c `exu`（`ULVT=0`, `0.667 ns`, `CHAR_TCL_MISSES=0`）：`alu_ctl_q[add_sh] -> exe2prf` 最差 `0.97 → 0.74–0.78 ns`（−190~230 ps），整块 `exu` WNS `−0.51 → −0.47 ns`、r2r `−0.45 → −0.44 ns`、TNS `−3675.57 → −3459.41 ns`、面积 `55,804 → 54,795 µm²`（−1.81%）、DRC `0/0/0`。
- 2026-12-19（`rtl/zicond`）：新增 RISC-V `Zicond`（`czero.eqz` / `czero.nez`，`OP` + `funct7 = 7'h07`，`funct3 = 5 / 7`）：`exu_fu_pkg.sv` 的 `alu_ctl_t` 新增 `czero`、`czero_nez` 并于 `alu_decode_fn` 在 `srl_other` 与 `ctl.lg_and` 中排除 `czero_r`；`alu.sv` 新增 `opb_zero` 判零与 `czero_res` 并与 `pack_res` 共享 `src[6]` 保持 `NSRC = 8` 树深不变；新增定向测试 `programs/directed/zicond_test.S`。
- 2026-12-16（`rtl/wave1-0cyc`，纯 0-cycle Wall E）：`fp_div_core.sv` 将 `accept` 拍拆分为 S0（译码/特殊值/`clz64`/`ea,eb`）+ S1（首 `run` 拍纯 FF 次正规移位 + 预对齐 + FDIV 单级 Radix-4 并行产 `q0,q1,q2`），复用 `rem_q/dvs_q/quo_q` 仅增 1-bit `prep_q`，严格保持 `fdiv.s=11 / fsqrt.s=13 / fdiv.d=19 / fsqrt.d=23` 拍总延迟与 IEEE-754 位级等价；新增 `tests/fp_div_0cyc_eq/`（sim + `-DSYNTHESIS` + 故障注入）。
- 2026-12-02（`EXP-081`，核心时序 Wave 2）：① `fp_fma_core` 由 4 拍拆为 **6 拍**（S0 译码 + 4 路 27×27 部分积 → S1 106b 求和 + C 对齐 → S2 163b 加减 → S3 163b CLZ/规格化 → S4 次正规/舍入/打包；`trace-model` `CFG_FP_FMA_LAT 5→7`，`ttg_cfg_pkg` `FP_FMA_LAT = 6`）；② `fp_fcvt_core` 在既有 2 拍延迟（`FP_MISC_LAT = 2`，0 延迟/0 IPC 变化）内拆分为 2 级流水（`fp_pipe_unit` `g_misc` 同步直出，`fp_synth_check` 2,349,995 向量全 0 差）。12nm 商用工艺 真实 DC（worst-case 角, `0.50ns`）：`exu` 关键路径 **`0.91 → 0.78 ns`**（WNS `−0.49 → −0.36 ns`，reg2reg `−0.35 ns`，~**1.28–1.30 GHz / +16.7% Fmax**），逻辑级数 48 → **18 层**，面积 **`76.86k µm²`**，`fp_fma_core` 与 `fp_fcvt_core` 双双退出顶路径。
- 2026-12-02（`rtl/be-timing-w1`，后端时序 Wave 1a）：① `div_core`（`g_beh` 与 `g_struct`）与 `exu_iter_ctl` 将 DIV 最小延迟由 `2` 拍提至 **`3` 拍**（`lat_m1` 下限由 `1` 改为 `2`，即 `2..16` / 总延迟 `3..17` 拍，模型 `Fu.h::div_radix16_latency` 同步），`exu_iter_ctl.wb_in2` 简化为纯寄存逻辑 `live && (cnt_q == 2)`（切断 `slot_q[src2] → div_core/clz64 → wb_in2 → isu` 关键路径），`div_core` 新增 1-bit `one_iter_q` 确保 `iters == 1` 只执行 1 步 Radix-16 后保持 1 拍（`div_check` 同步更新）；② `mul_core`（`STRUCT=1`）平衡 3 拍流水线：将 Modified Radix-4 Booth（34 行）与前一半 `NL1 = NL/2 = 4` 级 Wallace 树压缩（34→8 行）前移至 Stage 1 并寄存 `mid_q[8]`（替代 Stage 1 `a_q/b_q`），Stage 2 完成剩余 4 级 Wallace 压缩，Stage 3 保持 128-bit Kogge-Stone CPA（0 周期变化，`mul_check` 验收）；③ `fp_i2f_core`（新增 `clk` 端口）跨既有 2 拍流水线拆分两级（Stage 0：译码 / 绝对值 / `clz64` → 79b 无复位流水寄存器；Stage 1：左移规格化 / 舍入 / 打包 → 组合输出），`fp_pipe_unit` 的 `g_i2f` 改为直出 `res/flags/bad`（与 `g_fma` 同构，`fp_synth_check` 同步加 1 拍检查；0 周期变化）。
- 2026-12-02（`rtl/prf-p1`，Option A 读写口收敛）：`STD` 减为 2 口且 `AMO` 绑定至 `STD0`；`sdu.sv` 新增参数 `HAS_AMO`（默认 1），`exu.sv` 按 `sdu #(.HAS_AMO(i == 0))` 例化使 `STD1`（口 12）变为纯 `src2` 直通。12nm 商用工艺 Tier 1（`exu`，`0.50ns`，`PT_LINK_STATUS=1`）：总面积 `82,959.76 → 81,721.51`（**−1.49%**），WNS `−1.70 → −1.57 ns`，TNS `−4,558.98 → −4,434.97`。
- 2026-11-29 清理：5 个 FP 核（`fp_div_core`、`fp_fcvt_core`、`fp_fma_core`、`fp_i2f_core`、`fp_misc_core`）原有的 Verilator 告警清零：块内临时变量只在赋值的分支里读，Verilator 按整个 `always_comb` 报 LATCH（不会综合出锁存器），这几个块加窄范围 `lint_off LATCH` 并注明原因；规格化 / 移位结果有意丢掉的位加窄范围 UNUSEDSIGNAL 豁免；删 `fp_misc_core` 算了没人读的 `b_sub`、`b_inf`（周期不变）。

- 2026-11-29 清理 D：去重——FU bank 包装层（`alu_bank` / `bru_bank` / `agu_bank` / `sdu_bank` / `mul_bank` / `div_bank`，各只有一个 generate 循环）不再使用，`exu.sv` 直接在 `g_alu` / `g_bru` / `g_agu` / `g_sdu` / `g_mul` / `g_div` 循环里实例化叶子（纯连线，同一组信号，层次名从 `u_exu.u_alu.g_alu[i].u_alu` 变为 `u_exu.g_alu[i].u_alu`，tb / sva / 脚本无引用）；`exu_fu_pkg` 删 uop 类型副本 `OP_W` / `UOP_JUMP/ADD/BR/WFI`（`alu` / `alu_decode` / `bru` 改用 `dis_pkg::UOP_TYPE_W` / `dis_pkg::UOP_*`，数值相同）与 `fu_rob_younger`（`exu_iter_ctl` / `mul_pipe` 改用同体的 `ttg_util_pkg::ttg_rob_younger`）（周期不变）。
- 2026-11-28 清理：删 `alu_bank` / `bru_bank` / `agu_bank` / `sdu_bank` 未用的 `clk` / `rst_n` 端口与其豁免；`div_bank` / `div_unit` 的 `wb_next` 输出口（`div_unit` 内部保留）；`div_unit` / `div_core` 未用的参数 `LAT`；bank 头注释里已删的 `spec/*.io`（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：flush 按 ROB 号（`exu2fu_flush_br` + `flush_rob_idx/flag`），无分支掩码；DIV 的 `wb_in2` 提前 2 拍预告；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
- 2026-11-28（`rtl/exu-clean`，EXP-072）：非阻塞 EXU 与真 5 物理 AGU 重构——删除 `exu_fu_sc_ctl.sv` 及全部单周期/流水线 FU 单元与 bank 上的 `ready_o`/`consume_i`/`busy_o` 握手端口；`mul_pipe` 精简为无条件固定 3 拍推进；`exu_iter_ctl` 删除 `busy_o` 保留 `div_wb_next`；`agu_bank` 按真 5 物理口（`LSU_AGU_COUNT=5`）直连。28nm 历史工艺 `exu` 实测：`WNS = −0.41 ns`（与基线相同，仍为 `u_fma` 路径），**`TNS −1,230.70 → −1,008.16`（−18.1%）**、**`Seq 8,704 → 6,755`（−1,949 FF / −22.4%）**、**总面积 `217,730.69 → 207,202.80 µm²`（−4.84%）**。

- 2026-11-18（exp/agu-share，`261bd67..HEAD`）：`48d547e` 乘法器摊在 3 拍延迟上（见第 6 节表），新增 `scripts/mul_check.sh`、`tb/mul`。
- 2026-11-12：rv64（`is_word`、*W 运算、`div_core` 每拍 2 步、`MUL_MAX_LATENCY = 3`、`DIV_MAX_LATENCY = 32`）；F/D（浮点 FU）。
- 更早：见 git 历史。
- 2026-11-18：删除没有被任何文件实例化的 `csr_fu.sv`（21 行，只有握手；CSR 指令的握手在 `exu_ctrl` 里做）。
- 2026-11-29 清理：`exu_fu_pkg`、`fp_arith_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
