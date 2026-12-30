---
module: ftq_ibuf
area: backend
rtl: rtl/backend/ftq_ibuf
model: trace-model back-end/PreIduQueue.cpp、back-end/InstructionBuffer.cpp、back-end/include/PreIduQueue.h、back-end/include/InstructionBuffer.h、back-end/include/FTQ.h（调度单元 `back.pre`，类 `PreIduQueue`，阶段 `comb_accept_front`、`comb_commit_info`）
status: 整核周期与模型逐个相等（Wave 7.5 `W7.5-C` `rtl/w75c-ftq-ibuf`：`fm_gate.sh` 82/82 0-cycle diff，`lint` 42 dirs + chip + soc 0 告警，`w75c_ftq_ibuf_eq` 8/8 [200k sim + 200k `-DSYNTHESIS` + 6 FI]，`exp109_ftq_brq_eq` 6/6）
depth: 12nm 商用工艺 9T Tier-2c DC (`compile_ultra`, `clk=0.667 ns`, 4C, `ULVT=0`, `CHAR_TCL_MISSES=0`, DRC `0/0`)：同口径 A/B `759cfba` `52,211.75 µm²` / WNS `-0.4463 ns` (reg2reg `-0.434 ns`, `1.046 ns`) / TNS `-5,987.89 ns` → **`W7.5-C` `48,794.04 µm²` (`-3,417.71 µm²`, `-6.5%`) / WNS `-0.4462 ns` (0 级 IO 下界) / reg2reg `-0.364 ns` (`0.972 ns`, `+70 ps`) / TNS `-5,871.24 ns` (`+116.65 ns`)**
---

# ftq_ibuf 设计文档（原 `pre_idu_queue`）

> **2026-12-29 Wave 1-C 前端非 BPU 关键路径攻坚（`rtl/fe-crush-ftq`：`ftq_ptr.sv` 去冗余 576×6b `empty_blk_q` 范围清零比较器 + `t=0` 9 路并行预计算 `comm_ptr` + `empty_blk_rot1` 零门旋转、`ftq_pc.sv` 1 项纯 FF `rob_head_*_q` 缓存 + 16-bank 预读窗 + 单次 6b `rob_off` 加法，严格 0 周期）**：
> 1. **`ftq_ptr.sv`（S1）**：
>    - 证明 `empty_blk_q` 仅在活解码窗 `[comm_ptr_q, pd_ptr_q)` 内被读取，而窗内每项必经当轮 `pd_fire` 写入；彻底删除 `eb_flush`、`eb_rec`、`clr_fl0/clr_fl1/clr_fl`、`clr_norm`、`clr_s0/clr_s0_eff` 及 5×64 `clr_pd_cand`/`u_clr_pd_mux` 共 **576 个 6b 比较器**，`empty_blk_q` 简化为仅由 `pd_fire && !flush && !(recover && !flush_now)` 单点更新 `empty_blk_d[pd_ptr_q] = pd_empty_blk`，将 `empty_blk_q` 与晚到达 `commit_valid`/`commit_trap_off`/`pd_flush`/`s0_drop_tail_n` 100% 物理切断（附 `` `ifndef SYNTHESIS `` 影子参考 `sva_eb_ref_q` 逐拍断言读点等价）；
>    - 并行预计算 9 路 `comm_cand[0..8]`（8 路 `commit_ftq_idx[k]+1/+2` + 1 路 `comm_ptr_q/+1`，并以零门旋转 `empty_blk_rot1` 直接由 `commit_ftq_idx[k]` 索引、免去 64:1 选路前 `+1` 加法），晚到达 `commit_valid[0..7]` 与 `commit_is_last[0..7]` 仅驱动扁平 9 位优先级独热译码 `cm_last_oh` + `ttg_onehot_mux #(.N(9))`；新增内部输出 `comm_ptr_nxt`（`= comm_ptr_d`）供 `ftq_pc` 维护 `rob_head` 缓存。
>    - **12nm Tier 1（Yosys 12nm-LVT + PrimeTime CCS @ `0.667 ns`, `eda-16`）**：总面积 **`2,455.25 → 898.23 µm²`（`−63.4%`）**、叶单元 `10,180 → 3,447`、总级数 **`29 → 15`**、TNS **`−26.79 → −11.11 ns`（`−58.5%`）**；全核 `#28/#30` 真实瓶颈 **`commit_valid → empty_blk_q` 100% 切断（`NO_PATH`）**、**`commit_valid → comm_ptr_q` 由 `0.8346 ns (−0.2568 ns, 29 级)` 降至 `0.4344 ns (+0.1454 ns MET, 10 级)`（`−400.2 ps / −19 级`）**、**`commit_valid → any` 由 `0.8346 ns (−0.2568 ns, 29 级)` 降至 `0.4076 ns (+0.0894 ns MET, 9 级)`（`−427.0 ps / −20 级`）**。
> 2. **`ftq_pc.sv` + `ftq_ibuf.sv`（S6.1）**：
>    - 复用 `pd_head_*_q` / `ifu_head_pc_q` 思路，新增 81-FF 1 项纯 FF 缓存 `rob_head_pc0_q[63:0]`、`rob_head_carry_q`、`rob_head_is_rvc_q[15:0]` 严格追踪 `mem_q[comm_ptr]`（外部 `ftq_ibuf` 端口 0 变更）；读口 `rob_pc` 将 `rob_head_carry_q` 预加到纯 FF `rob_head_pc0_q[5:1]` 使 `rob_off` 仅经单次 6b 加法与并行 58b `rob_hi6_p1` 末级选路、`rob_is_rvc` 直取 16:1 纯 FF 选路；
>    - 利用"单拍至多退休 8 条指令且不存在连续 2 个空块 ⇒ `0 ≤ comm_ptr_nxt - ftq_head ≤ 16`"架构不变量，以纯 FF `ftq_head` 在 `t=0` 构建 16-bank 4:1 预读窗 `cm_win[0..15]`（覆盖 `[ftq_head+1 .. ftq_head+16]`），更新 `rob_head_*_d` 仅经 16:1 选路 + 同拍 `pd_fire`/`s0` 前递，避免在 `commit_valid` 后引入 64:1 选路；附 SVA 逐拍断言 `(comm_ptr_nxt - ftq_head) <= 16`、`rob_head_*_q === mem_q[ftq_head]` 及 `ftq_ibuf` 顶层 `(rob_commit_valid[0] || rob_flush_now) |-> (rob_commit_uop_ftq_idx[0] === comm_ptr)`。
>    - **12nm Tier 1（Yosys 12nm-LVT + PrimeTime CCS @ `0.667 ns`, `eda-16`）**：**`rob_idx → rob_pc` 由 `0.8237 ns (−0.3267 ns, 15 级)` 降至 `NO_PATH`（100% 消除）**、**`rob_idx → rob_is_rvc` 由 `0.7644 ns (−0.2674 ns, 21 级)` 降至 `NO_PATH`**、**`reg → rob_pc` 由 `0.6959 ns (−0.1989 ns, 24 级)` 降至 `0.3874 ns (+0.1096 ns MET, 10 级)`（`−308.5 ps / −14 级`）**、**`rob_off → rob_pc` 由 `0.5759 ns (−0.0789 ns, 15 级)` 降至 `0.5287 ns (−0.0317 ns, 10 级)`（`−47.2 ps / −5 级`）**；全局 `reg→reg` 持平（`−0.1374 → −0.1373 ns`），TNS `−1,155.03 → −1,120.56 ns`，面积 `34,021.04 → 34,598.48 µm²`（`+1.7%`, `+81` FF）。
> 3. **验证门禁**：`doc_lint` 0 错、`scripts/lint.sh`（42 目录 + `lint_chip` + `lint_soc`）0 告警、`w75c_ftq_ibuf_eq` **8/8 PASS**（200k sim + 200k `-DSYNTHESIS` + 6 FI）、`exp109_ftq_brq_eq` **6/6 PASS**、8 线程 `core_tb`（`FM+SVA+ASSERT+XINIT`）`fm_gate.sh` **92/92 PASS（0 周期差 vs `ref_cycles.txt`）**。

> **2026-12-28 `rtl/a1-l1d-utag-v2`（`ftq_pc.sv` 双项非规范侧表加固，修复跨 39b 边界连续非规范取指块回环）**：将 `ftq_pc.sv` 的 `nc_pc0` / `nc_next` 侧寄存器由 1 项扩为 2 项（新增 `nc_{pc0,next}_{v1,idx1,hi1}_q`，共 +66 FF，`pick_nc_hi` 按 `idx == idx0 ? hi0 : (v1 ? hi1 : hi0)` 解包），确保错误路径跳入 `0x3ffffffffffffffe` 后顺序跨过 39b 边界至 `0x4000000000000000/20/40/...` 时全部连续非规范块精确还原 64b PC，与 `trace-model` 逐拍完全一致。

> **2026-12-25 Wave 8 `W8-D`（`ftq_ptr.sv` 0-cycle `commit_trap_off` 代数因子化 + `flush_now` 末级 MUX 提升，破除 `#19` `660 ps` 路径）**：
> - Wave 7 `core_tile` DC（`0.667 ns`, `ULVT=0`）中 `#19`（`1.028 ns`, 34 级：`u_rob/rd_onehot_q → commit_trap_off → ftq_ptr/empty_blk_q[23]`）在 `ftq_ptr` 内耗 `660 ps`（24 级），根因是 `commit_trap_off != '0` 串联 `+1 → comm_step1 → cm_span → 64×6b <` 比较器；
> - 利用恒等式将 `[comm_ptr_q, commit_ftq_idx[0] + trap_nz)` 清零代数改写为在无 `commit_trap_off` 依赖下并行预算 `clr_fl0`（`[comm_ptr_q, F)`）与 `clr_fl1 = (&fl_span0) ? '0 : (clr_fl0 | (1 << F))`（显式覆盖 `F == comm_ptr_q - 1` 回绕使任意输入严格位精确），再由 `trap_nz = |commit_trap_off` 在单级 2:1 MUX 选出清零掩码与 `comm_ptr_fl`；同步将 `flush_now` 提升至 `clr_s0_eff`/`pd_flush` 之前的单一 MUX2（保留 `pd_flush` 在最末级 MUX2）。
> - **12nm 商用工艺真实 DC A/B（`ftq_ibuf`, `clk=0.667 ns`, `ULVT=0`, 4C 标准 `compile_ultra`, `CHAR_TCL_MISSES=0`）**：`#19` `rob_commit_uop_ftq_offset[0] → u_ptr/empty_blk_q` 由 `1.05 ns`（slack `-0.43 ns`）降至 **`0.81 ns`（slack `-0.20 ns`, `-240 ps`）**；整块 `ftq_ibuf` WNS `-0.45 → -0.45 ns`（0 退化）、违例路径 `17,037 → 16,912`（`-125`）、Cell Area **`48,794.04 → 48,721.25 µm²`（`-72.78 µm²`）**、DRC `0/0`。外部端口 0 变化，经无约束 Yosys CEC `w8d_ftq_ptr` 穷举 `PROVED_UNSAT`（`fi_w8d_ftq_ptr` `SAT_CEX`）、`w75c_ftq_ibuf_eq` 8/8、`exp109_ftq_brq_eq` 6/6 与整核 `fm_gate 85/85`（`cycle_diffs=0`）验证。

> **2026-12-25 Wave 7.5 `W7.5-C`（`ibuf` 8-Bank 预寄存一热读窗 + 1 门连续前缀弹出 + 无加法器写压紧 + 无 XOR 旁路一热归并 + `idu` 扁平窗判定 + `ftq_ptr`/`ftq_pc`/`ftq_bpu` `bpu_ptr_oh_q` 零门旋转与 `pd_flush` 末级因子化，严格 0 周期）**：
> - 针对 Wave 6 `core_tile` DC（`0.667 ns`, `ULVT=0`）中 `ftq_ibuf`+`idu` 的双主墙及 `front2ftq_valid`/`fe2ftq_pd[flush]` 关键路径：
>   1. **`ibuf` 8-Bank × 8-Line 一热读窗 + 预寄存空/有效标志（Wall 1 发射端 `0.60 ns`）**：将 `entry_q[64]` 组织为 8 Bank × 8 Line 并预寄存紧凑状态 `head_line_oh_q[8]`（8 FF）、`head_rot_oh_q[8]`（8 FF）、`is_empty_q`（1 FF）、`buf_valid_q[8]`（8 FF），以两级平坦 8:1 一热选路（`u_bpay`/`u_rpay`、`u_bftq`/`u_rftq`）替换 8 路 64:1 选路与 6 位加法器，同时将 `idu_consume_fire` 驱动寄存器压至 32 FF；
>   2. **`ibuf` 1 门连续前缀弹出 + `mod 8` 不变性 + 无加法器写压紧 + 单调无 XOR 旁路（Wall 1 回环端 & `front2ftq_valid` 旁路/写口）**：利用 `idu.sv` 保证的 `idu_consume_fire[7:0]` 连续前缀 `11..100..0`（附 SVA），直接 1 门生成 `pop07_oh[7:0]` 与 `rot_oh[7:0]`，`head_tag_nxt[6:3]` 与 `head_line_oh_nxt` 共享 1 位 `line_adv` 并将晚到达 `idu_fire[7]` 置于末级 MUX2，`always_ff` 统一 `!rst_n || clear` 避免综合将 `rst_n` 折入 `idu_fire[7]`；写压紧改用纯 FF `dist_j = j - tail_w` 消除 `push_rank[i]` 上 16 组 6 位加法器；空旁路复用单调无 XOR 阈值树（`lo_ge`/`hi_ge`/`inc_ge`/`push_ge`）与一热归并 `u_hi_m`；
>   3. **`ftq_ptr` + `ftq_pc` + `ftq_bpu` `bpu_ptr_oh_q` 零门旋转、`s0_raw_sel` 直达与 `pd_flush` 末级因子化（Wall 2 `0.75→1.07 ns` & `pd_flush` `0.90→1.07 ns`）**：`ftq_ptr` 维护纯 FF `bpu_ptr_oh_q[64]`（零门旋转得 `oh_bpu_m[0..3]`）；`ftq_ibuf` 直接对顶层 `(fe2ftq_s0.wr_en, drop_tail_n)` 做 1 门译码 `s0_raw_sel[3:0]` 绕过 `u_ptr` 往返，`ftq_pc`/`ftq_bpu` 在 `t=0` 按纯 FF `bpu_ptr_oh`/`ifu_cnt_sat`/`s0_allow` 预算出 `s0_d_oh[0..3]` 驱动逐项零译码 S0 写/清零（并将 `& ~s0_hit_next` 外移至 `mem_q/D` 末级门；reg2reg `s0_hit_idx` 与 `ifu_cnt_sat` 并行比较）；同时将晚到达 `fe2ftq_pd[flush]` 因子化至 `empty_blk_q`、`bpu/ifu/s2_ptr_q`、`bpu_ptr_oh_q`、`ifu_head_pc_q` 与 `need_train_mask_q`/`train_mask_cur_q` 末级门/MUX2。
> - 顶层 `ftq_ibuf` 外部端口 100% 不变，严格 0 周期逐位等价（详见证第 6、8、10 节实测）。

> **2026-12-21 Wave 6 `W6-C`（`ibuf.sv` 无 XOR 一热秩树 + 空旁路末级 MUX 合并，0 周期，保留空旁路）**：
> - Wave 5 `core_tile` DC（`0.667 ns`, `ULVT=0`）中 `front2ftq_valid[10] → u_ctrl/hi_rank[4][2]（XNOR2+XOR2，130 ps）→ u_ibuf/hi_pay → bp_pay → is_empty → issue_entry[3]` 耗时 `380 ps`；
> - 保留 `ibuf` 空旁路（`EXP-098` 去旁路损失 `-0.63%` IPC），在 `ibuf.sv` 内直接由 `front_valid` 以 2-bit 对和（`p01/p23/p45/p67`）无 `XOR` 树生成 `lo_sel / hi_sel` 一热选择信号，消除 `hi_rank` 二进制 `popcount → == k` 往返；并将 `issue_entry[i]` 改写为 `(is_empty & ~lo_gt[i]) ? s2_0 : (is_empty ? lo_pay[i] : buf_entry[i])`，把纯 FF `is_empty` 移到晚到达 `s2_0` 之前，使 `s2_0` 只经 1 级末级 2:1 MUX。外部端口不变，严格 0 周期逐位等价。

## 1. 职责

前端和后端之间的缓冲，由两部分组成：

- **统一 FTQ**（Unified FTQ-64，取指目标队列）：每个取指块一项，从 BPU 的 S0 分配，到块里最后一条指令退休才释放。前端的取指地址排队、S2 预测、预译码结果和后端要读的 pc / 预测 / 训练元数据都存在这里（EXP-070 吸收了原前端的 `fetch_addr_fifo`、`ptab`、`front2back_fifo`）；
- **指令缓冲 `ibuf`**：64 项环形缓冲，前端送来的取指组按序压紧写入，每拍把最老的 8 条发给 IDU。

每拍做的事：

1. FTQ 指针：S0 分配（`bpu_ptr`）、S2 覆盖丢尾（0..2 项）、IFU 取走（`ifu_ptr`）、S2 写预测（`s2_ptr`）、预译码写回（`pd_ptr`，冲刷时回滚其后的项）、退休释放（`comm_ptr`）、误预测恢复、全局冲刷；
2. 接收取指组：`ibuf` 放得下整组就接收（`ftq2front_ready / fire`），其中的有效指令按序压进 `ibuf`，每条带 `ftq_idx`（前端给的块号）、`ftq_offset`（槽号）、`ftq_is_last`；
3. 发出：`ibuf` 最老的 8 条给 IDU；`ibuf` 为空时本拍接收的组直接发出（旁路）；IDU 消耗的前缀从 `ibuf` 弹出；
4. 读口：EXU / PRF 的 pc（4 口）、ROB 队头 pc（1 口）、退休 8 口（pc、预测、`next_pc`、训练元数据）、分派 8 口（pc、`is_rvc`、load 等待表下标 `mdp`）、误预测修复（块号、分支类别）。

模型对应：调度单元 `back.pre`（类 `PreIduQueue`，`back-end/PreIduQueue.cpp`、`InstructionBuffer.cpp`、`include/FTQ.h`）。

## 2. 配置（`ttg_cfg_pkg` / `ftq_ibuf_pkg`，现行默认）

| 项 | 值 | 常量 |
| --- | --- | --- |
| 前端每拍最多送的指令数 | 16 | `BACKEND_FETCH_WIDTH` |
| 发给 IDU 的组宽 | 8 | `DECODE_WIDTH` |
| 指令缓冲项数 | 64 | `IDU_INST_BUFFER_SIZE` |
| FTQ 项数 | 64（2 的幂，有展开期检查） | `FTQ_SIZE`，`FTQ_IDX_WIDTH = 6` |
| FTQ 原地训练滞后上限 | 24 块（超限非阻塞淘汰最老块，不反压 `ftq_full`） | `FTQ_TRAIN_LAG = 24` |
| FTQ 项内槽下标 | 4 位 | `FTQ_OFFSET_WIDTH` |
| FTQ 满 | `bpu_ptr - comm_ptr >= FTQ_SIZE - 1` 或 `bpu_ptr - ifu_ptr >= 15` | `ftq_ptr.sv`（15 是字面量） |
| PRF / ROB / Train pc 读口 | 4 / 1 / 1（EXP-109 取消 8 路提交读口，改单口 `train_ptr` 原地排空） | `FTQ_PRF_PC_PORT_NUM`、`FTQ_ROB_PC_PORT_NUM` |
| 原地训练元数据（`ftq_bpu`） | 每项 +21b：`need_train_mask_q[15:0]` + `end_off_q[3:0]` + `end_taken_q`（整删 `ftq_meta.sv` 74b/项） | `ftq_bpu.sv` |
| pc 存储项 `ftq_pc_ent_t` | Wave 5 F4 + 2-entry sidecar：111 位（`pc0_va` 38、`pc0_nc` 1、`carry` 1、`pred_taken` 16、`is_rvc` 16、`next_va` 38、`next_nc` 1）+ 2×2×26b 非规范侧寄存器（`nc_{pc0,next}_hi{,1}_q`） | `ftq_pc.sv` |
| Store Set 下标 `mdp` | `pc[SLOT_SHIFT +: 9] ^ pc[SLOT_SHIFT + 9 +: 9]` | `LSU_MDP_BITS = 9`、`SLOT_SHIFT = 1` |

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `clk`、`rst_n` | 指针、`ibuf`、`pd_head` 复位 |
| 入 | `front2ftq_{valid, inst, page_fault_inst, pf_inst_hi}[16]`、`front2ftq_ftq_idx` | 前端检查完的取指组（`core_front2back` 输出） |
| 入 | `fe2ftq_s0`、`fe2ftq_s2`、`fe2ftq_pd` | 前端对 FTQ 的三组写请求（含 S3 `s3_valid`/`s3_can_skip_mask` 与 PD `br_mask`/`end_off`/`end_taken`） |
| 入 | `idu_consume_fire[8]` | IDU 消耗了哪些 |
| 入 | `br_redirect_{mispred, taken, ftq_idx, ftq_offset, pc}` | 寄存后的误预测（复用 `mispred_idx` 单写口截断并置位 `need_train_mask`） |
| 入 | `rob_bcast_flush`、`rob_flush_now` | 延后全局冲刷（保留 `[train_ptr .. comm_ptr-1]`）与当拍异常/中断/`flush_self` 截断 |
| 入 | `rob_commit_{valid, uop_ftq_idx, uop_ftq_offset, uop_ftq_is_last}[8]` | 退休（驱动 `comm_ptr` 与 `rob_flush_now` 截断） |
| 入 | `ftq_prf_pc_req_{ftq_idx, ftq_offset}[4]`、`ftq_rob_pc_req_{ftq_idx, ftq_offset}[1]`、`ftq_dis_req_{ftq_idx, ftq_offset}[8]` | 读请求 |
| 出 | `ftq2fe`（`ftq_fe_view_t`） | 给前端的寄存视图（`ftq_full`、`ifu_empty`、`ifu_cnt_sat`、`s2_empty`、`pd_at_s2_m1`、`ifu_addr`、`ifu_next_pc_lo`、`pd_*` 等） |
| 出 | `ftq2front_ready`、`ftq2front_fire[16]` | 前端握手 |
| 出 | `ibuf2idu_valid[8]`、`ibuf2idu_entry[8]`（`ib_entry_t`） | 发给 IDU |
| 出 | `ftq_prf_pc_resp_*`（pc、预测方向、`is_rvc`、`next_pc`）、`ftq_rob_pc_resp_*`（pc、`is_rvc`） | 读响应 |
| 出 | `ftq_train_pkt`（`ftq_train_pkt_t`）、`ftq_arch_blk`（`ftq_arch_blk_t`） | EXP-109 单分支/拍训练包 + 单块/拍架构 GHR/RAS 更新（经 `core_back2front` 喂 BPU） |
| 出（仅 `` `ifndef SYNTHESIS ``） | `ftq_commit_info_resp_pc[8]` | 仿真期 `core_tb` 逐条对齐观察 PC（综合期 0 硬件） |
| 出 | `ftq_dis_resp_{mdp, pc, is_rvc}[8]` | 分派读 |
| 出 | `out_rf_blk`、`out_rf_type` | 误预测修复：出错分支所在块的块号和槽的分支类别 |
| 出 | `ftq_head_out` | `comm_ptr` |

## 4. 结构

```
 fe2ftq_s0/s2/pd ─► ftq_ptr  : train / comm / pd / s2 / ifu / bpu 六个指针、空块标记、滞后超限非阻塞淘汰
                 ─► ftq_pc   : pc / 预测存储；前端寄存视图；EXU 4 口、ROB 1 口、Train 1 口、分派 8-bank 窗
                 ─► ftq_bpu  : 块号（S2）+ 槽类别（PD）+ 原地训练位图（+21b/项）+ ttg_first_set 逐拍排空
 front2ftq ─► ftq_ibuf_ctrl（握手、序号、块尾、弹出数）─► ibuf（64 项环形缓冲，空时旁路）─► ibuf2idu
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `ftq_ibuf.sv` | 371 | 顶层：端口适配、写请求门控、`s0_raw_sel[3:0]` 1 门直译、共享预钳位 `s0_d_oh`/`bpu_m`/`s0_eff_en`、`comm_ptr_nxt` 互联、`mdp` 哈希、`ftq2fe` 组装（已删除 `ftq_meta` 实例与死 `dis_is_rvc`） |
| `ftq_ibuf_ctrl.sv` | 86 | 握手、高低 8 路并行块内序号、块尾、`flush_prev_q`（`idu_consume_fire` 直接进 `ibuf`） |
| `ftq_ibuf_pkg.sv` | 40 | 位宽常量、`FTQ_PC_BANKS = 8`、`ftq_in_window`、`ib_entry_t`（已删除 `ftq_meta_t`/`ftq_meta_entry_t`/`PCPN_W`/`BLK_ID_W`） |
| `ibuf.sv` | 508 | 指令环形缓冲（8 Bank × 8 Line 一热读 + 纯 FF `head_line_oh_q`/`head_rot_oh_q`/`is_empty_q`/`buf_valid_q`）、无加法器写压紧、单调无 XOR 空旁路归并、1 门连续前缀 + `mod 8` 弹出选择 |
| `ftq_ptr.sv` | 343 | 六个指针（`train_ptr`、`train_active`、`train_force_evict`）与纯 FF `bpu_ptr_oh_q[64]`、`rob_flush_now` 截断、非归零 `flush`；单写口 `empty_blk_q`（去 576×6b 清零比较器）+ `empty_blk_rot1` 9 路并行预计算 `comm_ptr` + `comm_ptr_nxt` 输出；零门旋转 `oh_bpu_m[0..3]` 与 `pd_flush` 末级因子化 |
| `ftq_pc.sv` | 681 | pc / 预测存储（消费 `ftq_ibuf` 共享预钳位 `s0_d_oh`/`bpu_m`/`s0_eff_en`、`ent_pc` 64b 加法拆分为 6b + 并行 58b inc、`& ~s0_hit_next` 末级门、`s2_next_pc`/`pd_flush` 末级 MUX2；`pd_head_pc0`/`pd_head_next_pc`/`ifu_head_pc` 候选树提取统一单次 `unpack_pc`）、`pd_head`/`ifu_head`/`rob_head` 单项纯 FF 寄存缓存（`rob_head` 配 16-bank 4:1 预读窗与单次 6b `rob_off` 加法）、EXU 4 口 + ROB 1 口 + Train 1 口 |
| `ftq_bpu.sv` | 354 | 块号、`kind_q`、`need_train_mask_q[64][15:0]`/`end_off_q[64][3:0]`/`end_taken_q[64]`（消费 `ftq_ibuf` 共享预钳位 `s0_d_oh`/`bpu_m`/`s0_eff_en`；train/arch 双 64b 加法合并为共享 58b inc + 6b 加法；23-FF 0 周期延后补丁 `pdfl_{v,idx,mask}_q` 彻底切断晚到达 `pd_flush` 到 1,024 FF 阵列扇出）、`train_mask_cur_q` 缓存、`ttg_first_set` 排空 |

状态：五个指针和 64 位空块标记；`ftq_pc` 的 1D `mem_q[64]`（`ftq_pc_ent_t`，8-bank 读窗按低 3 位固定 bank 索引）与 `pd_head` 单项寄存缓存（`pd_head_pc0_q` 64、`pd_head_pred_dir_q` 16、`pd_head_next_pc_q` 64，与 `mem_q[pd_ptr]` 逐拍严格一致）；`ftq_meta` 的 8 份静态分 bank 1D `bank_q[8][8]`；`ftq_bpu` 的 `id_q[64]`、`kind_q[64]`（1D packed `FETCH_WIDTH*KIND_W`）；`ibuf` 的 `head_tag_q`、`tail_tag_q`、`entry_q[64]`（`ib_entry_t`：指令 32、缺页 1、`pf_inst_hi` 1、`ftq_idx` 6、`ftq_offset` 4、`ftq_is_last` 1）；`flush_prev_q`。

## 5. 一拍内的数据流

### 5.1 FTQ 指针（`ftq_ptr`）

优先级：冲刷 > 误预测 > 正常。

- 冲刷：五个指针和空块标记清零；
- 误预测：`pd / s2 / ifu / bpu` 指针都回到 `br_redirect_ftq_idx + 1`，之后的空块标记清掉；`ftq_pc` 同拍把出错项的 `next_pc` 改成重定向地址；
- 正常：S0 先丢尾（`drop_n = min(drop_tail_n, bpu_ptr - ifu_ptr)`）再分配；`ifu_ptr += ifu_pop`；`s2_ptr += s2 写`；`pd_ptr += pd_fire`，预译码冲刷时 `bpu / ifu / s2` 都回到新的 `pd_ptr`；退休：本拍最后一个 `ftq_is_last` 的项之后就是新的 `comm_ptr`，若它是预译码标为空的块（`empty_blk`）且还没到 `pd_ptr` 就再跳一项。

前端看到的 `ftq_full`、`ifu_empty`、`ifu_cnt_sat`、`s2_empty` 都由寄存的指针算出。

### 5.2 接收、发出、弹出（`ftq_ibuf_ctrl`、`ibuf`）

- `ready = !br_redirect_mispred & !flush_prev_q & (组内有效数 <= ibuf 空闲数)`；`ready_empty = !br_redirect_mispred & !flush_prev_q`（`ibuf` 为空时 `ib_free = 64 >= 16`，无需等 `incoming` 即可判定）；`fire = front_valid & ready`；`flush_prev_q` 是上一拍的 `rob_bcast_flush`；
- 高低 8 路并行序号：`front_valid[7:0]` 与 `front_valid[15:8]` 分别做 7 位以内 popcount 得 `lo_rank` / `hi_rank` 与 `lo_cnt` / `hi_cnt`，合并得 `incoming = lo_cnt + hi_cnt` 与 `lane_rank`；写入第 i 个有效 lane 到 `tail + lane_rank[i]`；
- 发出：`ibuf` 非空时是 `entry_q[head + i]`（`i < count`）；为空时 `issue_valid[i] = ready_empty && (incoming > i)`、`ftq_idx` 直接旁路 `front2ftq_ftq_idx`（绕开 16:1 选路树），其余负载字段经高低 8+8 两级并行压紧并按 `lo_cnt` 归并输出（与原 16:1 独热旁路逐拍 0 周期等价）；
- 弹出：`idu_consume_fire[7:0]` 直接进入 `ibuf`（经 SVA 断言始终为连续前缀 `11..100..0`），1 门生成 `pop07_oh[7:0]` 与 `rot_oh[7:0]`，`head_tag[6:3]` 与 `head_line_oh` 共享 `line_adv`、`head_tag[2:0]` 与 `head_rot_oh` 复用模 8 回绕，`is_empty`/`buf_valid` 仅 9 位走 `pop07_oh` + `idu_fire[7]` 末级 MUX2；`always_ff` 统一 `!rst_n || clear` 同步清零/置位；
- 写压紧：`ibuf` 以纯 FF `dist_j = j - tail_w` 替代 16 组 6 位加法器 `tail_w + push_rank[i]`，在 16 项写窗内做 4 位比较驱动 `slot_hit[j]`。

### 5.3 读口（`ftq_pc`、`ftq_meta`、`ftq_bpu`）

- 前端 `pd_ptr` 视图（`pd_base_pc`、`pd_out_pred_dir`、`pd_out_next_pc`）：由 `ftq_pc` 内的 1 项寄存缓存 `pd_head_*_q`（144 FF）直接驱动，省去前端预译码前的 64:1 组合选路；每拍按 `(!rst_n || flush) > recover > pd_fire > stay` 同步更新并前递同拍 S0 / S2 或 S3 `sc_patch_en` / mispred 写入（`pd_fire` 仅驱动末级 2:1 选择），保证与 `mem_q[pd_ptr]` 逐拍严格相等；
- 槽 i 的 pc 由 `{pc0, carry}` 重建：`i == 0` 时是 `pc0`，否则 `pc0 + (i + carry) << SLOT_SHIFT`（`ent_pc`；携带块的 `pc0` = 基址 - 2）；槽的 `next_pc` 直接是该项的 `next_pc`；
- EXU 4 口是随机读；ROB 队头和退休 8 口共用以 `comm_ptr` 为起点的 8 bank 窗口；分派 8 口共用以 `dis_idx[0]` 为起点的窗口；
- 训练元数据 `ftq_meta` 使用 8-bank FF 阵列，退休那拍按寄存态 `comm_ptr` 窗口读；
- 误预测修复：`rd_blk = blk_id`，`rd_type = kind[offset]`。

## 6. 关键路径与深度

| 日期 / 口径 | 结果 |
| --- | --- |
| **2026-12-25（Wave 7.5 `W7.5-C` `rtl/w75c-ftq-ibuf`）12nm 商用工艺 Tier-2c DC（4C 标准 `compile_ultra`, `0.667 ns`, `ULVT=0`, `CHAR_TCL_MISSES=0`）** | 同口径 A/B vs `759cfba`：总 WNS **`-0.4463 → -0.4462 ns`**（持平 0 级纯 FF IO 下界 `u_pc/pd_head_pc0_q_reg[39] -> ftq2fe[pd_base_pc][39]`），reg2reg **`1.046 (-0.434) → 0.972 ns (-0.364)`（`+70 ps`）**，TNS **`-5,987.89 → -5,871.24 ns`（`+116.65 ns`）**，Cell Area **`52,211.75 → 48,794.04 µm²`（`-3,417.71 µm²`, `-6.5%`）**，DRC **`0/0`**；18 路 `read_ddc` 核查 `W1-Launch (ibuf->valid)` `0.627 → 0.395 ns`（`+248 ps`）、`W1-Launch (ibuf->ftq_idx)` `0.565 → 0.555 ns`（受 `crit_range=none` 在 `-0.422 ns` 停优化限制）、`W2-PC (drop_tail->pc/mem)` `1.037 → 1.024 ns`、`W2-BPU (drop_tail->bpu)` `1.049 → 1.037 ns`、`PD-Flush` 全降 `2..6 ps`、`Bypass`/`Push` 全降 `11 ps`（注：setup-only DC 在未改动的 `u_bpu/id_q_reg` 上自动映射 `EDQV4` 带来 115 条 `-0.01 ns` hold，对应端口 `fe2ftq_s2[blk_id][8..9]` 有 `+560 ps` setup 余量） |
| EXP-069，28nm 历史工艺 DC（`ftq_ibuf_bb`） | 243,191 µm²，reg2reg 1.72 GHz（统一 FTQ 之前） |
| 2026-11-26（`rtl/area-opt`）DC | 约 211k µm²（`pre_idu_queue` 1,684,992 µm² 降 87.5%） |
| 2026-11-18，Yosys 门代理（`SYNTH_ABC="strash;balance;map"`） | 39 层（当时的 `pre_idu_queue`） |

EXP-070 统一 FTQ 之后没有单模块重测。从代码读出、未综合验证的链：前端有效位 → `lane_rank`（popcount）→ `ready` → `fire` → `ibuf` 写；`idu_consume_fire` 前缀 → 弹出数 → `head_d / count_d`；退休 `ftq_is_last` → `comm_ptr_d` → `ftq_meta` 预读地址。

## 7. 与模型的差异和取舍

- 模型缓冲项里的 `uop_id`、`pc`、`is_rvc`：RTL 不存，需要时向 FTQ 读；
- `ftq_pc` 存紧凑的 `{pc0, carry}` 而不是每槽 pc；
- 训练元数据放在同步 SRAM（`ftq_meta`），靠 `next_comm_ptr` 提前一拍读；模型是寄存器数组随时可读；
- `bpu_ptr` 在顶层没有输出（接 `bpu_ptr_unused`）。

未核对：误预测修复用块号 + 槽类别的方式与模型 `ftq_blk_id` 等字段是否在所有情况下等价，只靠整核周期相等。

## 8. 验证

- **门禁**：`eda_run_gate.sh`（`doc_lint=0`、`lint=0` 全 42 目录 + `lint_chip` + `lint_soc`、`fm_gate` **82/82 PASS, FAIL 0, 0 cycle diffs**，`8T core_tb` + `SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）。
- **模块等价与故障注入测试**：
  - `tests/w75c_ftq_ibuf_eq/run.sh 200000`：**8/8 PASS**（Part A 穷举 4,096 组 `ftq_in_window` + 10k 随机 IDU；Part B 200k 拍 `--assert --x-initial unique` 仿真 + 200k 拍 `-DSYNTHESIS` 耦合 `ftq_ibuf`+`idu` 全覆盖含全部 16 组 `(drop_tail_n, ifu_cnt_sat)` 与 9 组弹出前缀 `0..8`；6/6 故障注入在 `-DSYNTHESIS` 下均被黄金模型捕获）；
  - `tests/exp109_ftq_brq_eq/run.sh 20000`：**6/6 PASS**（sim + `-DSYNTHESIS` + 4/4 FI）。
- **仿真断言**：`ibuf` 逐拍断言 `idu_fire` 连续前缀、`is_empty_q`/`buf_valid_q`/`head_rot_oh_q`/`head_line_oh_q`/`buf_ftq`/`buf_pay`/`push_rank <= 15` 等价；`ftq_ptr` 逐拍断言 `bpu_ptr_oh_q === (1 << bpu_ptr_q)`、FTQ 满时不分配、`comm_ptr` 不停在空块上；`ftq_pc` 逐拍断言 `s0_wr_en === (s0_allow && |s0_raw_sel)`、`s0_hit_idx(s0_idx)`、`pd_head_*_q`/`ifu_head_pc_q` 缓存逐拍等价及非规范 round-trip；`ftq_bpu` 断言 `train_mask_cur_q === need_train_mask_q[train_idx]`。
- **Lint**：`scripts/lint.sh` 0 告警（42 dirs + `lint_chip` + `lint_soc`）。

## 9. 参数与开关速查

无开关。常量：`BACKEND_FETCH_WIDTH`、`DECODE_WIDTH`、`COMMIT_WIDTH`、`IDU_INST_BUFFER_SIZE`、`FTQ_SIZE`、`FTQ_IDX_WIDTH`、`FTQ_OFFSET_WIDTH`、`FTQ_PRF_PC_PORT_NUM`、`FTQ_ROB_PC_PORT_NUM`、`LSU_MDP_BITS`、`SLOT_SHIFT`（`ttg_cfg_pkg`）；`BLK_ID_W`、`PCPN_W`（`ftq_ibuf_pkg`）。

## 10. 变更记录

- 2026-12-30（Wave 12 Track 1B `P1-7` `rtl/w12-t1b-bpu-fe`，严格 0 周期冗余清理与加法器拆分）：① `ftq_pc.sv` 将 `ent_pc` 64b 加法拆分为 6b + 并行 58b inc，去除 `ftq_pc` 与 `ftq_bpu` 重复的 `s0_d_oh`/`bpu_m`/`s0_eff_en` 逻辑并提升至 `ftq_ibuf.sv` 单份共享；② `ftq_bpu.sv` 将 train/arch 两条双 64b 加法链收束为共享单份 58b inc + 6b 加法；③ 清理死 `dis_is_rvc` / `fe2ftq_s2.base_pc`；12nm Tier-1（Yosys+PT CCS @ `0.667 ns`）实测：Comb Area `50,943.5 → 50,807.6 µm²`（`−135.9 µm²`）、Leaf Cells `242,786 → 242,292`（`−494`）、Levels `26 → 25`、r2r WNS `−0.33 → −0.33 ns`；验证：`w75c_ftq_ibuf_eq` **8/8 PASS**（同步升级 8b PC-only `hsym` 与 FI #4 指向 `ftq_ibuf.sv`）、全量 `lint.sh` 0 告警（含 `-DSYNTHESIS`）、8T `fm_gate 92/92` 0 周期差。

- 2026-12-28（Wave 10 Hidden Wall H2b `rtl/w10-h-fe`，严格 0 周期纯 RTL 时序切口）：
  1. **`ftq_bpu.sv`**：针对 Wave 9 `core_tile` 中晚到达 `fe2ftq_pd[flush]`（`0.82 ns`）驱动 `64×16 = 1,024` 项 `need_train_mask_q` 并被 DC 反向折叠进优先级选路（9 级 `+210 ps` → `1.03 ns` / `-0.4206 ns`，占 `ftq_ibuf` Top-20 的 13/20 条）的问题，采用 **23-FF 严格 0 周期延后补丁（`pdfl_v_q`/`pdfl_idx_q`/`pdfl_mask_q`）**：当拍 `need_train_mask_q[0..63]` 写入完全脱离 `pd_flush`（`pd_flush` 仅经单门 AND 锁存 1-bit `pdfl_v_q` 并驱动 16-bit `train_mask_cur_q`），次拍在 `t=0.05 ns` 由纯 FF `ntm_eff[j] = need_train_mask_q[j] | (pdfl_v_q && pdfl_idx_q==j ? pdfl_mask_q : 0)` 透明合入全部读口与写回；外部端口 0 变化。
  - **验证与 4C 12nm DC A/B（`0.667 ns`, `ULVT=0`, `--gate-clock`, `CHAR_TCL_MISSES=0`, `--crit-range 0.25`, `0/0/0` DRC）**：Bitwuzla CEC 归纳双模拟 `w10_ftq_bpu` `5,365 ms PROVED_UNSAT`（`fi_w10_ftq_bpu` `2,269 ms FI_CAUGHT_SAT_CEX`）、`w75c_ftq_ibuf_eq` 8/8、`exp109_ftq_brq_eq` 6/6、`lint.sh` 0 告警、8T `core_tb` `fm_gate` **92/92（0 拍差）** + `act_gate` **174/174**；同口径 DC A/B vs `eee98e6`：`fe2ftq_pd[flush] → need_train_mask_q` **`-0.40 ns (1.01 ns, 7 lvls) → No paths (100% 切断，较 Wave 9 -0.4206 ns 彻底清零)`**、`fe2ftq_pd[flush] → pdfl_v_q` **`0.85 ns (-0.23 ns, 1 门 NOR2XB, +170 ps vs base / +190 ps vs Wave 9)`**、`fe2ftq_pd[flush] → train_mask_cur_q` **`1.02 (-0.40) → 0.95 ns (-0.35 ns, 7→4 lvls, +50 ps vs base / +70 ps vs Wave 9)`**、内部 `reg2reg` WNS **`-0.39 (0.99) → -0.35 ns (0.96 ns, +40 ps)`**、TNS `-4,842.99 → -4,842.31 ns`、Cell Area `44,782.66 → 45,191.47 µm² (+0.91%, +24 FF)`、DRC `0/0/0`、Hold `0.00 ns`。

- 2026-12-26（S4a `rtl/s4a-icache-tag`）：`ftq_pc` / `ftq_ibuf` / `ftq_fe_view_t` 将原未用的 6 位 `ifu_next_set_idx`（`ie1.pc0_va[10:5]`）扩展为 9 位 `ifu_next_pc_lo`（`ie1.pc0_va[12:4]` = `pc0[13:5]`），供 `icache` 同步 1RW Tag SRAM F0 预发读（零额外逻辑）。

- 2026-12-26（`rtl/s5-mbff-va`，严格 0 周期 Sv39 VA 解压提纯）：经审计 `ftq_pc` 主表 `mem_q[64]` 已于 Wave 5 F4 完成 `38b+1b nc` + 双 26b 侧寄存器压缩，且 `pd_head_pc0_q[39..63] -> ftq2fe[pd_base_pc]` 位于 0 级 IO 边界（不可插组合解压逻辑）。本改动保持 `pd_head_pc0_q`/`pd_head_next_pc_q`/`ifu_head_pc_q` 为纯 64-bit FF 零时序退化，并将三条 head 缓存更新候选树中重复的 10 处 26-bit `unpack_pc(...)` 提升至各候选 mux 之后合并为 3 处统一解压（收窄候选选择宽度并简化组合锥），外部端口与每拍行为严格 0 周期等价。**实测验证**：`doc_lint=0`、`lint=0`、`w75c_ftq_ibuf_eq` 8/8 PASS、`fm_gate` 87/87 PASS（0 周期差）；12nm 商用工艺 Tier-2c 4C 标准 `compile_ultra`（`0.667 ns`, `ULVT=0`, `CHAR_TCL_MISSES=0`）：Cell Area **`48,721.25 → 48,345.98 µm²`（`−375.27 µm²`, `−0.77%`）**、WNS `−0.45 → −0.45 ns`、**reg2reg WNS `−0.40 → −0.37 ns`（`+30 ps`）**、TNS `−6,173.66 → −6,081.13 ns`（`+92.53 ns`）、DRC `0/0`；叠加 Auto-ICG（`-gate_clock`）面积降至 `45,052.80 µm²`（`−7.53%`）、WNS `−0.44 ns`、功耗 `79.95 → 11.14 mW`（`−86.1%`）、DRC `0/0`。

- 2026-12-25（Wave 7.5 `W7.5-C` `rtl/w75c-ftq-ibuf`，严格 0 周期双墙时序优化）：
  1. **`ibuf.sv` + `ftq_ibuf_ctrl.sv`**：`entry_q[64]` 改 8 Bank × 8 Line 读（预寄存紧凑 `head_line_oh_q[8]` + `head_rot_oh_q[8]` + `is_empty_q` + `buf_valid_q[8]`，两级 8:1 一热选路取代 8 路 64:1 选路与 6 位加法器）；`idu_consume_fire[7:0]` 直入 `ibuf` 并利用连续前缀不变性（SVA 断言）1 门生成 `pop07_oh`/`rot_oh`、`head_tag[6:3]` 与 `head_line_oh` 共享 `line_adv` 并将 `idu_fire[7]` 放末级 MUX2、`always_ff` 统一 `!rst_n || clear`；写压紧改用纯 FF `dist_j = j - tail_w` 去 16 组 6 位加法器；空旁路复用单调无 XOR 阈值树与一热归并 `u_hi_m`；
  2. **`ftq_ptr.sv` + `ftq_pc.sv` + `ftq_bpu.sv` + `ftq_ibuf.sv`**：`ftq_ptr` 新增纯 FF `bpu_ptr_oh_q[64]`（零门旋转 `oh_bpu_m[0..3]`）；`ftq_ibuf` 顶层 1 门译码 `s0_raw_sel[3:0]` 绕过 `u_ptr` 往返，`ftq_pc`/`ftq_bpu` 在 `t=0` 按纯 FF `bpu_ptr_oh`/`ifu_cnt_sat`/`s0_allow` 预钳位 `s0_d_oh[0..3]` 实现逐项零译码 S0 写/清零（`& ~s0_hit_next` 置末级门；`s0_hit_idx` 并行比较 `bpu_m[k]` 与 `ifu_cnt_sat`）；将晚到达 `fe2ftq_pd[flush]` 因子化至 `empty_blk_q`/`*_ptr_q`/`bpu_ptr_oh_q`/`ifu_head_pc_q`/`need_train_mask_q`/`train_mask_cur_q` 末级门/MUX2；外部端口 100% 不变；
  - **实测验证**：12nm 商用工艺 Tier-2c 4C 标准 DC（`ULVT=0`, `0.667 ns`, `CHAR_TCL_MISSES=0`, `SEC50=0`, `DC_COMPILE_SEC=1498s`）同口径 A/B vs `759cfba`：WNS **`-0.4463 → -0.4462 ns`**（0 级 IO 下界），reg2reg **`1.046 (-0.434) → 0.972 ns (-0.364)`（`+70 ps`）**，TNS **`-5,987.89 → -5,871.24 ns`（`+116.65 ns`）**，Area **`52,211.75 → 48,794.04 µm²`（`-3,417.71 µm²`, `-6.5%`）**，DRC **`0/0`**；`w75c_ftq_ibuf_eq` **8/8 PASS**（200k sim + 200k `-DSYNTHESIS` + 6 FI），`exp109_ftq_brq_eq` **6/6 PASS**，`eda_run_gate` `doc_lint=0`、`lint=0`、`fm_gate` **82/82 PASS（0 周期差）**。

- 2026-12-21（Wave 5 `W5-A` `rtl/w5a-fe-ftq-bpu`，0 周期时序 + Bundle B `F4`）：
  1. **`ftq_bpu.sv`（`W5-3`）**：新增 16-FF `train_mask_cur_q` 缓存当前 `train_idx` 的 16 位训练位图（`!train_active` 时直接跟进 `need_train_mask_q[train_idx]` 与未提交写前递；`train_active && !train_adv` 原地更新为 `tr_rem`；`train_adv` 预装载 `need_train_mask_q[train_idx+1]` 并前递未提交写），写回 `need_train_mask_q[train_idx]` 简化为 `train_force_evict ? '0 : tr_rem`，彻底切断 `train_ptr_q -> 64:1 mux -> ttg_first_set -> 64×16 D-pin` 关键路径（附 SVA 断言 `train_mask_cur_q === need_train_mask_q[train_idx]` 及未提交写互斥）；
  2. **`ftq_pc.sv`（Bundle B `F4`）**：`ftq_pc_ent_t` 中 `pc0`/`next_pc` 由 64b 压缩至 38b Sv39（`pc[38:1]`）+ 1b `noncanon`（`161b → 111b`，−50b/项；F64 净省 3,148 FF / F128 净省 6,348 FF），配合独立 `nc_pc0_hi_q`/`nc_next_hi_q`（各 26b：`{pc[63:39], pc[0]}` + 有效位与最老索引追踪）完整无损保留 `page_fault_inst` 的 64b `sepc`/`stval`；同步将已废弃的 `dis_is_rvc[8]` 输出置 0 消除 8 路 16:1 选路（保持外部端口不变），并附 SVA 验证非规范 round-trip；
  3. **`ibuf.sv`（`W5-8`）**：空旁路 `bp_pay` 归并改为按 `lo_cnt` 比特分级的平衡 `MUX2` 树（降低 `lo_cnt[1]` 扇出与串联门级），缩短 `front2ftq_valid -> ibuf2idu_entry` 关键路径。
  - **实测验证（12nm 商用工艺 Tier 2c DC `ULVT=0`/8C，`CHAR_TCL_MISSES=0`）**：vs `w4e_g3_r2_dc/ftq_ibuf_cand`（`8a90296`），面积 `58,008.03 → 49,011.66 µm²`（**−8,996.37 µm² / −15.5%**，Seq `18,563 → 15,445` **−3,118 FF**），总 WNS `−0.49 → −0.47 ns`（+20 ps，仅剩 0 级 IO 路径），`reg2reg` WNS `−0.47 → −0.40 ns`（**+70 ps**，`need_train_mask`/`train_mask_cur` 在 `paths_top.json` 命中为 0），TNS `−6,970.73 → −5,541.64 ns`（−20.5%），违规路径 `20,616 → 16,289`；Hold 违规 0；8T `fm_gate 78/78 PASS`（0 周期差），`lint` 0 警告。

- 2026-12-17（合入 `rtl/bpu-late-s3` + `FT-002` `pd_head` 前递对齐）：`ftq_ptr` 新增寄存比较输出 `pd_at_s2_m1 = (pd_ptr_q == s2_ptr_q - 1)` 经 `ftq2fe` 回传前端；`ftq_pc` 新增与 `s2_wr_en` 互斥的 `sc_patch_en` 写入 `mem_q[s2_idx - 1].{pred_taken, next_pc}` 并同步前递至 4 路 `pd_head_*_d` 缓存候选（附 SVA 互斥与 `pd_head_*_q === mem_q[pd_idx]` 断言）。

- 2026-12-16（`rtl/w2-ibuf-reg`，Wave 2 Wall F 0 周期时序优化）：
  1. **Cut 1（`ftq_pc` `pd_head` 单项寄存缓存）**：新增 `pd_head_pc0_q` / `pd_head_pred_dir_q` / `pd_head_next_pc_q`（144 FF）直接驱动 `pd_base_pc` / `pd_out_pred_dir` / `pd_out_next_pc`，消除预译码发射端的 64:1 组合读口（~225 ps），完整前递 S0 / S2 / mispred / flush / reset 并发边（`pd_fire` 仅控末级 2:1 选路）；
  2. **Cut 2（`ftq_ibuf_ctrl` + `ibuf` 0 周期空旁路与弹出加速）**：空旁路 `ftq_idx` 直接旁路 `front2ftq_ftq_idx`（绕开 16:1 选路树）、`issue_valid` 解耦 `ib_has_room` 并改由 `ready_empty && (incoming > i)` 驱动、空旁路负载改为高低 8+8 并行压紧 + `lo_cnt` 归并、复用高低 8 位 popcount 消去 8 份 9..15 位重复 popcount；`ib_pop_cnt` + 7 位加法改为 9 位独热前导 1 `pop_oh` 选推测 `head_tag_q + 0..8`；顶层 `ftq_ibuf` 端口与周期行为 100% 0 周期不变（新增 `tests/ftq_ibuf_0cyc_eq/` 200k+ 拍对拍与故障注入验证）。

- 2026-12-02（`rtl/be-timing-w1`，后端时序 Wave 1a）：`ftq_meta` 删除 `ttg_sram_1r1w`（及对组合 `next_comm_ptr` 的预读路径 `u_rob/head_oh_q → commit_valid → ftq_ptr/comm_ptr_d → u_meta`），改为与 `ftq_pc` 一致的 8-bank FF 阵列 `bank_q[8][8]`，提交读窗由寄存态 `comm_ptr` 驱动（`ftq_ptr` 删除 `next_comm_ptr` 出口，`ftq_meta` 删除 `rst_n` 与 `next_comm_ptr` 入口；0 周期变化）。

- 2026-11-29 清理 E（前端视图）：`ftq_fe_view_t` / `ftq_ptr` / `ftq_pc` 改名 `fa_empty` → `ifu_empty`、`fa_cnt_sat` → `ifu_cnt_sat`、`fa_cnt` → `ifu_cnt`、`ifu_next_fa_idx` → `ifu_next_set_idx`（只改名字，周期不变）。
- 2026-11-29 清理 E：改名 `rob_commit_commit_entry_*` → `rob_commit_*`（如 `rob_commit_valid`、`rob_commit_uop_type`）；`ftq_{rob,prf}_pc_req_req_*` / `_resp_resp_*` → `ftq_{rob,prf}_pc_req_*` / `_resp_*`（只改名字，周期不变）。
- 2026-11-29 清理 D：去重——`ftq_ibuf_pkg` 新增 `FTQ_PC_BANKS = 8`（`ftq_pc` 的 `NB` 改为引用它）和 `ftq_in_window(idx, base)`（`idu` 与 `rob_core` 各写了一份的 8 项窗口检查，原为字面量位切片 `[FTQ_IDX_WIDTH-1:3]`）（周期不变）。
- 2026-11-29 清理 C：删 EXP-051 2-taken 双块残留（EXP-070 起不再产生，S0 / S2 写入的 `is_pair` 恒 0）：`ftq_pc` 删 `base_b / fa_pair_v / b_len / is_pair / a_len` 字段、`s0_pair` / `s2_is_pair` 入口与 `ifu_pair / ifu_next_b_idx / pd_is_pair / pd_base_b / pd_a_len` 出口、`ent_pc` / 分派 pc 的 B 块分支、`ent_next_pc`（只在双块不连续时才不返回 `next_pc`）；由此只剩它读的 `nslots` 字段、`pd_nslots` 入口和 `mispred_off` 入口一并删除（`ftq_pc_ent_t` 240 → 161 位）；`ftq_meta` / `ftq_meta_entry_t` 删 `is_pair / a_len`（SRAM 79 → 74 位），`ftq_bpu` 删 `is_pair / a_len`（`id_q` 只存块号），两处 `blk_id + 1` 的 B 块选择随之删除；`ftq_ibuf.sv` 删相应连线和 `ftq2fe` 字段（周期不变）。
- 2026-11-28 清理：删 `ftq_prf_pc_req_req_valid` / `ftq_rob_pc_req_req_valid` 输入与 `ftq_prf_pc_resp_resp_valid` / `ftq_rob_pc_resp_resp_valid` 输出（响应 valid 只是请求 valid 的回传，`back_top` 无人读）；`mdp` 不再读 `LSU_MEMSPEC`（写死开，删 `g_off`）；`ftq_ibuf_pkg` 删未用的 `FTQ_COUNT_W`、`COMMIT_CNT_W`；删不抑制任何告警的 lint 豁免（`ftq_ibuf.sv` 2 处、`ftq_meta.sv` 1 处、`ftq_pc.sv` 2 处，以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（`rtl/fe-2ahead`）：文档按现行 RTL 重写（第 1–9 节；旧正文描述的是 EXP-070 之前 / 删除分支标签之前的结构）。
- 2026-11-26（`rtl/area-opt`）：`pre_idu_queue` 改名 `ftq_ibuf`；`ftq_pc` 将 `slot_pc_q[64][16]`（65,536 FFs）压缩为 `{pc0, base_b, carry, is_pair, a_len}`（8,576 FFs，**−86.9%**）并在误预测时回填 `next_pc`/`nslots`；`ftq_pc`/`ftq_meta` 按 `idx[2:0]` 组织为 8-bank 连续读窗（Commit+ROB 共用 1 组 `8×8:1`、Dispatch 共用 1 组 `8×8:1` 32b PC），配合 `isu`/`prf`/`trace-model` 将 PC-ALU 限制在 Port 0 & Port 2，全随机 `64:1` FTQ 读口由 25 个降至 **4 个**（2 PC-ALU + 2 BRU）。
- 2026-11-21（`rtl/fe-2fetch-2taken`，EXP-051 里程碑 B）：`pre_idu_ftq_pc` 新增 `nslots_q` 与双块不连续 `rd_next_pc` / `dis_pc`；`pre_idu_ftq_bpu` 删除 168 位 `bpu_ck`，改为按精确 `idu_br_latch_ftq_offset` 直接索引 `{blk_id[16], kind[16]}` 输出 `out_rf_blk`/`out_rf_type`。Yosys 综合 `pre_idu_queue` 137,578 单元 / 38 层（原 123,508 / 39）；通过 `lint_chip` 0、`fm_gate` 68/68（0 周期偏差）与 Linux 27 窗检查点对齐。
- `git log --oneline 261bd67..HEAD -- rtl/backend/pre_idu_queue`：本分支没有对本模块的提交；FLUSH_REG（`803692f`）只改了 `back_top` 的连线，使 `rob_bcast_flush` 到本模块晚一拍。更早：见 git 历史。

更早的升级说明（原文保留，未按现行 RTL 逐条核对；与第 1–9 节冲突时以正文为准）：

**EXP-070 Unified FTQ-64（统一前端/后端 FTQ）升级**：
- 原前端独立的 `fetch_addr_fifo`、`ptab` 与 `front2back_fifo` 全部撤销并统一合入 `ftq_ibuf` 的 64 项 FTQ（`ftq_ptr` 新增 BPU 写指针、ICache 取指读指针、Predecode 校验读指针与后端提交头指针四指针协调，同步支持 BPU S2/S3 override 丢弃尾项）；
- `ftq_pc` / `ftq_meta` / `ftq_bpu` 在 BPU 预测期直接写入、取指/预译码期回填并供后端 PRF/ROB/提交/误预测恢复读取，彻底消除原 `ptab_bypass` 与 `f2b` 双重缓冲开销。

**2026-11-26 `rtl/area-opt` 重命名、8-Bank 窗与接口统一**：
- 模块由 `pre_idu_queue` 正式重命名为 `ftq_ibuf`（端口同步统一为 `front2ftq_*`、`ftq2front_*`、`ibuf2idu_*`），删除全部已固化参数开关；
- `ftq_pc`（64 项 × 134b 紧凑基址+偏移）与 `ftq_meta` 改为 8-Bank 布局共享 8:1 提交/分派窗，PRF PC 读口收敛为 2 个 PC-ALU 口 + 2 个 BRU 口（共 4 口）；28nm 历史工艺 DC 综合面积由原 `pre_idu_queue` `1,684,992 µm²` 降至约 `211k µm²`（**−87.5%**）。

**EXP-053 前端结构清理（Phase 1 + P2-2）升级**：
- 删除 `pre_idu_ftq_meta` / `pre_idu_pkg` 中不再使用的死线 `tage_idx[1..3]`、`tage_tag` 及 `ftq_commit_info_resp_valid_t`，仅保留 10-bit `blk_id`；
- `ib_entry_t` 与 `pre_issue_entries` 新增显式 1-bit `pf_inst_hi`，直通送给 `idu -> ren -> dis -> rob`（替代原 `inst` 编码搭便车）；单元数净减 **4.5%**，深度维持 38 层。

**EXP-051 里程碑 B 升级**：
1. `pre_idu_ftq_pc` 新增 `nslots_q[FTQ_SIZE]`：当 `pred_taken_q[idx][off] && off+1 < nslots_q[idx] && slot_pc_q[idx][off+1] != slot_pc_q[idx][off] + ilen` 时，`rd_next_pc` 返回 `slot_pc_q[idx][off+1]`（Block A 跳转后同组内续接 Block B）；`dis_pc[p]` 直接读 `slot_pc_q[dis_idx[p]][dis_off[p]]`（兼容不连续双块 PC）；
2. `pre_idu_ftq_bpu` 删除原 168 位 `bpu_ck` 存储，仅存 `{blk_id[16], kind[16]}`；误预测恢复直接按 4 位 `idu_br_latch_ftq_offset`（由 `prf -> exu_ctrl -> idu_br_latch` 透传）索引 `rec.blk_id[rd_offset]` 与 `rec.kind[rd_offset]`，彻底消除同 PC 在 Block A 与 Block B 中重复出现时的 PC 扫描歧义并省去 16×64b 比较器，输出 `out_rf_blk[9:0]` 与 `out_rf_type[2:0]` 供 BPU 内部 `rec_q[256]` 修复。
- 2026-11-29 清理：`ftq_ibuf_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
