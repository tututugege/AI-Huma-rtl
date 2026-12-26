---
module: front_top
area: frontend
rtl: rtl/frontend/front_top（front_top.sv、front_fetch_buf.sv、front_pred_path.sv）
model: trace-model front-end/front_core.h 的 `FrontCore`（各调度单元 `front.core.*` 的连线 `FrontCore::FrontCore` 和阶段顺序 `FrontCore::comb`）；指令起点扫描对应 front-end/front_top.cpp 的 `InstPort::comb_write`（调度单元 `front.core.inst_port`）
status: 整核周期与模型逐个相等（EXP-070 Unified FTQ-64 + 3-block ahead BPU + 64 KiB 2 级 ICache + EXP-089 `INST_FIFO_DEPTH=4`；fm_gate.sh 78/78，周期对 scripts/ref_cycles.txt）
depth: Tier 1（Yosys + PrimeTime，clk=0.65 ns，compute-node，2026-11-28）64 级 / WNS −1.82 ns；Yosys 门代理 216 层（EXP-053，2026-11-21）；见第 6 节
---

# front_top 设计文档

## 1. 职责

前端的装配层：把 BPU、I-Cache（含 ITLB 和 FDIP 预取）、指令队列、预译码检查接成一个一拍求值一次的组合网络，状态全在子模块里。取指地址、预测结果和送后端的块信息不在前端排队，而是写进后端 `ftq_ibuf` 的 64 项统一 FTQ（[ftq_ibuf.md](ftq_ibuf.md)）：前端发出三组写请求（`fe2ftq_s0 / s2 / pd`），并读回 FTQ 的寄存视图（`ftq2fe`）。三个文件：

- `front_top.sv`：连线。`front_ctrl`、`icache`、`front_fetch_buf`、`front_pred_path`；组装 `fe2ftq_s0`（S0 分配、覆盖丢尾、IFU 弹出）；`refetch_pd = global_refetch & !be_refetch`；
- `front_fetch_buf.sv`：取指侧。IFU 读 FTQ 队首（`ifu_rd_address = ftq2fe.ifu_addr`）、`inst_fifo_room`（占用 + I-Cache 在途 < 深度）、把 I-Cache 的 A 块和同页下一行 B 块（跨行时）合并成一个 16 槽半字窗口写进 `inst_fifo`：槽 `[0, a_len)` 取 A、其后取 B，并算出最后一个有效槽之上的半字 `up16`（跨行带 B：B 末槽之上的半字；否则 A 末槽的下一 A 槽或 A 之上的半字，`pc[5:0] == 32` 带 B 时为 B 的半字 0；缺页 0）；
- `front_pred_path.sv`：预测侧。BPU、S2 写 FTQ（`fe2ftq_s2`）、FDIP 信号打一拍（切口 B1）、`front_head_fix`（含槽类别 `kind_o`）、`predecode_checker`、第一个预测跳转之后截断、`front_pd_info`、RVC 携带寄存器 `lh_*`、预译码结果写 FTQ（`fe2ftq_pd`）、送后端的取指组。

模型对应：`front-end/front_core.h` 的 `FrontCore`（各调度单元 `front.core.*` 的连线和 `FrontCore::comb` 的阶段顺序）。RTL 的模块边界是为综合划的。本文不含 `rtl/core/core_top` 里的胶合（见 [core_top.md](core_top.md)）。

## 2. 配置（`ttg_cfg_pkg` / `front_pkg`，现行默认）

| 项 | 值 | 来源 |
| --- | --- | --- |
| 取指组 | 16 个槽，每槽 2 字节，共 32 字节 | `FETCH_WIDTH = 16`、`SLOT_BYTES = 2`、`FETCH_BYTES = 32` |
| 压缩指令 | 开 | `RVC_ENABLE = 1` |
| 训练口数 | 8 | `COMMIT_WIDTH = 8`（BPU 里叫 `NCOMMIT`） |
| 指令队列 | 4 项 × `inst_fifo_entry_t`（EXP-089 由 16 缩至 4；W4-9 加入写入侧预译码字段） | `INSTRUCTION_FIFO_SIZE = 4`，见 [front_fifos.md](front_fifos.md) |
| 统一 FTQ | 64 项 | `FTQ_SIZE`、`FTQ_IDX_WIDTH = 6`（在 `ftq_ibuf`） |
| 块号 | 10 位 | `FTB_BLK_ID_W`（`bpu_types_pkg`） |

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `clk`、`rst_n` | `rst_n` 是 `soc_top` 展宽后的复位（SRAM 在复位里清零，见 [common.md](common.md) 4.1 节） |
| 入 | `be_refetch`、`be_refetch_address` | 后端重定向（寄存后的 back2front） |
| 入 | `be_rf_valid / _blk / _type / _pc / _is_rvc`、`be_next_rf_blk` | 后端误预测带回的修复信息（块号，BPU 用内部 `u_rf_rec` 恢复） |
| 入 | `itlb_flush`、`fence_i`、`fifo_read_enable` | SFENCE.VMA、FENCE.I、后端本拍收取指组 |
| 入 | `ftq2fe`（`ftq_fe_view_t`） | 统一 FTQ 的寄存视图：`ftq_full`、`ifu_empty`、`ifu_cnt_sat`、`s2_empty`、`pd_at_s2_m1`、`ifu_addr`、`ifu_next_pc_lo`（`pc0[13:5]`）、`pd_idx / pd_base_pc / pd_pred_dir / pd_next_pc` |
| 入 | `csr_status_*` | satp、特权级、mxr、sum、mprv、mpp，给 ITLB |
| 入 | `upd_valid`、`base_pc`、`actual_dir`、`upd_is_rvc`、`br_type`、`target`、`pred_dir`、`alt_pred`、`pcpn`、`blk_id`（各 `[NCOMMIT]`） | 提交流的 BPU 训练包 |
| 入 | `mem_*`、`dc_*`、`ptw_walk_*` | I-Cache 的存储侧响应 |
| 出 | `out_lane_valid`、`out_instructions`、`out_page_fault_inst`、`out_pf_inst_hi`、`out_ftq_idx` | 送后端的取指组（已在第一个预测跳转之后截断），后端由 `out_ftq_idx` 向 FTQ 查 pc 与预测 |
| 出 | `fe2ftq_s0`、`fe2ftq_s2`、`fe2ftq_pd` | 写统一 FTQ：S0 分配 / 丢尾 / IFU 弹出；S2 预测、`blk_id` 与 S3 `s3_valid`/`s3_can_skip_mask`（已删除死线 `alt_pred`/`pcpn`）；预译码结果（修正后方向、`is_rvc`、`next_pc`、`slot_kind`、`br_mask`、`end_off`、`end_taken`、`carry`、`pc0`、`empty_blk`） |
| 出 | `mem_req_*`、`mem_resp_ready`、`dc_req_*`、`ptw_walk_req_*`、`ptw_walk_resp_consumed`、`ptw_walk_flush` | I-Cache 的存储侧请求 |

## 4. 结构

```
 front_top
   front_ctrl      : 全局 refetch、FTQ / inst_fifo 使能、BPU 门控、预译码冲刷        -> front_ctrl.md
   icache          : FTQ 队首地址 -> 取指组（F0 -> F1，含 ITLB、FDIP、同页下一行 B 块） -> icache.md
   front_fetch_buf : IFU 读口、inst_fifo_room、A/B 合并成一个半字窗口写 inst_fifo
   front_pred_path : bpu、S2 写 FTQ、FDIP 打拍、front_head_fix、predecode_checker、
                     截断、front_pd_info、携带寄存器 lh_*、预译码写 FTQ、送后端输出
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `front_top.sv` | 205 | 连线；`fe2ftq_s0`；`refetch_pd` |
| `front_fetch_buf.sv` | 133 | 取指侧：IFU 读口、`inst_fifo_room`、A/B 合并与 `up16`、`inst_fifo` 写条目 |
| `front_pred_path.sv` | 248 | 预测侧：BPU、FDIP 打拍、头修正、检查器、截断、PD 信息、携带寄存器、FTQ 写请求 |

状态：`front_top`、`front_fetch_buf` 自己没有（队列状态在 `inst_fifo`）；`front_pred_path` 有携带寄存器 `lh_valid_q`（1）、`lh_pc_q`（64）、`lh_data_q`（16）和 FDIP 打拍寄存器 `fdip_s2_{en,va,clear}_q`。

## 5. 一拍内的数据流

1. 寄存器值：FTQ 视图 `ftq2fe`、`inst_fifo` 计数、`predecode_refetch_q`、携带寄存器、BPU、I-Cache 寄存器。`front_ctrl` 算 `global_refetch` 和各使能。
2. `ifu_rd_en` 时 FTQ 队首地址 `ftq2fe.ifu_addr` 作为请求送 I-Cache（`fe2ftq_s0.ifu_pop` 让 `ifu_ptr` 前进）；I-Cache 的 F1 响应回来（A 块 16 槽 + 可能的 B 块）。
3. `front_fetch_buf`：`ic_read_complete & !global_refetch & !full` 时把 A（+ 跨行的 B）合并成的半字窗口写进 `inst_fifo`。
4. BPU：S0 块经 `s0_wr_en` 分配 FTQ 项（`fe2ftq_s0.wr_en/addr`），S2 覆盖经 `s0_drop_tail_n` 丢尾；S2 块经 `s2_wr_en` 写预测（`fe2ftq_s2`）。
5. `predecode_can_run` 时读 `inst_fifo` 队首：`front_head_fix` 拼槽窗口、单份展开与分支译码、指令起点扫描、按 FTQ `pd_ptr` 项的 pc 截断、RVC 携带；`predecode_checker` 与 FTQ 里的预测比较；第一个修正后跳转之后截断（`pd_cut_valid = hf_valid & ~(低位已有有效 taken 槽)`，4 轮前缀或）；`fe2ftq_pd` 把结果写回 FTQ；同一组直接作为 `out_*` 送后端。
6. `do_predecode_flush`：进 `predecode_refetch_q`（下一拍全局 refetch）、I-Cache 的 `invalidate`、`front_pd_info`、FTQ 的 `pd_flush`（回滚 `pd_ptr` 之后的项）。

没有组合环：`do_predecode_flush` 只进寄存器、I-Cache 次态和 FTQ 次态。

## 6. 关键路径与深度

| 日期 | 口径 | 结果 |
| --- | --- | --- |
| 2026-11-28 | Tier 1（Yosys + PrimeTime，`clk = 0.65 ns`，compute-node），64 KiB 2 级 ICache 之后 | 64 级，WNS −1.82 ns（0.405 GHz），第一关键路径在 BPU `u_ftb1.u_wrb → bk_addr`（详见 [icache.md](icache.md) 6.1） |
| 2026-11-21 | Yosys 门代理（`SYNTH_ABC="strash;balance;map"`），EXP-053 | 216 层，1,159,189 单元 |
| 2026-11-18 之前 | 同上 | 132 层（uBTB 查表改写之前）；更早 528 / 182 / 159 |

从代码读出、未综合验证的链：`inst_fifo` 队首 → `front_head_fix`（槽窗口、起点扫描、携带组装）→ `predecode_checker`（第一个 taken、目标选择、与 FTQ 预测比较）→ `do_predecode_flush` / 截断 → `fe2ftq_pd`。

## 7. 与模型的差异和取舍

- PMU 前端分类（`FrontControl::finish` 的 `g_pmu_front.feo_*`）：RTL 前端里没有，RTL 只有一级事件（见 [pmu.md](pmu.md)）；
- 模型的 `ReadData` 快照、`front_state` 的 `d` 值、`*_full / *_empty` 锁存：RTL 由计数直接算；
- `front.in.reset`（模型只在 `FrontTop::init()` 一拍有效）：RTL 用 `rst_n`；
- `ftq2fe.ifu_next_pc_lo`（原未用 6 位 `ifu_next_set_idx` 扩展至 9 位 `pc0[13:5]`）在 `front_top` 与纯 FF `bpu_fetch_address[13:5]`、`ftq2fe.ifu_addr[13:5]` 三选一，驱动 `u_icache.pre_rd_valid/pre_rd_pc_lo` 实现同步 1RW Tag SRAM F0 预发读；
- 携带寄存器在后端重定向或复位时清；预译码冲刷时除非冲刷的那组自己产生了新的携带且续在其后，否则也等于被清（`lh_new_valid` 含 `!checker_flush_enable || corrected == lh_new_pc`）。

## 8. 验证

- **门禁**：`scripts/fm_gate.sh` 78/78，周期对 `scripts/ref_cycles.txt`（模型默认配置 = RTL 配置）逐个相等；触及前端的有 `fence-i-self-modify`、`itt-dispatch`、`directed/fe_2taken_fdip`、各陷入 / 中断程序、`dhrystone / coremark`。
- **Linux**：`scripts/linux_gate.sh`、`scripts/linux_segments_cmp.sh`；前端 PT / UP 指纹 `scripts/align_check.sh` / `align_check.py`。
- **等价测试**：`tb/fe_clean_eq`（`front_head_fix` 起点扫描的综合 / 仿真两种写法，65,536 种压缩模式全枚举）；`tests/fe_clean_f/run.sh`（清理 F 前后：取指链 `icache_resp → front_fetch_buf → inst_fifo → front_head_fix → 检查器 → front_pd_info` 100 万拍随机对拍、分支译码 / `rvc_expand`、`front_ctrl` 合并，含变异检查，见 [predecode.md](predecode.md) 第 8 节）。
- **Lint**：`scripts/lint_chip.sh` 0 告警。

## 9. 参数与开关速查

无开关。常量：`RVC_ENABLE`、`FETCH_WIDTH`、`FETCH_BYTES`、`SLOT_BYTES`、`COMMIT_WIDTH`、`INSTRUCTION_FIFO_SIZE`、`FTQ_SIZE`（`ttg_cfg_pkg`）；`INST_FIFO_DEPTH`、`KIND_W`（`front_pkg`）。

## 10. 变更记录

- 2026-12-26（S4a `rtl/s4a-icache-tag`）：`ftq2fe.ifu_next_set_idx[5:0]` 扩展为 `ifu_next_pc_lo[8:0]`（`pc0[13:5]`），在 `front_top.sv` 以纯 FF 三选一驱动 `u_icache.pre_rd_valid/pre_rd_pc_lo` 供同步 1RW Tag SRAM 预发读（详见 [icache.md](icache.md)）。

- 2026-12-24（Wave 7 `W7-D` `rtl/w7d-fe-headfix`，0 周期时序，详见 [predecode.md](predecode.md)）：`front_head_fix.sv` 共享单份纯 FF `base[63:21]±1` + 22 位半字折叠目标加法（含 `asm_tgt`、`comp_tgt` 与 1-bit `inst[3]` 立即数选通）、复用 `base_hi6_p1` 消除 32×64b `s1_pc_p2/p4` 加法器、并将 `carry=0/1` 投机计算前移至纯 FF；`predecode_checker.sv` 并行逐槽目标比较生成 `predecode_flush_enable`；`front_pred_path.sv` 并行投机计算 `carry=0/1` 两路 `pd_cut_valid_a/b`，压缩 `head_q[base] → ptarget_o → fe2ftq_pd[flush]` 与 `lh_pc_q → out_lane_valid` 两条 1.08 ns 墙（外部端口不变，严格 0 周期逐位等价）。**实测（12nm 商用工艺 Tier 2c DC `ULVT=0`/4C，`0.667 ns`，`real` SRAM，Wave 6 `front_top_char.tcl` `CHAR_TCL_MISSES=0`）**：vs Wave 6 `front_top`，WNS `−0.47 → −0.43 ns`（**+40 ps**，`u_head_fix` 退出首屏 WNS），TNS `−30,589.45 → −25,097.85 ns`（**−5,491.60 ns / −18.0%**），违规路径 `104,527 → 86,122`（−18,405），面积 `1,093,523.76 → 1,092,737.71 µm²`（**−786.05 µm²**，Comb `−1,184.85 µm²`、Leaf `−8,765`），DRC `2 → 0`；`u_head_fix/ptarget_o` 到达 `0.63 → 0.57–0.58 ns`（`fe2ftq_pd[flush]` `0.90 → 0.85 ns`、`out_lane_valid[4]` `0.40 → 0.36 ns`、`u_pd/pd_ras_val_q` `1.08 → 1.00 ns`，`crit_range=none` 下 `u_head_fix` 达 `−0.42 ns` 后 DC 保留 V0P5/V1 单元）；`w7d_headfix_eq`（340 定向 + 200k 随机 + `-DSYNTHESIS` + 3/3 FI）与 `w5a_fe_eq` 全过，`doc_lint=0`、`lint=0`、8T `fm_gate 82/82 PASS`（0 周期差）。

- 2026-12-20（Wave 4 W4-9 `rtl/w4a-fe-ftq`）：`inst_fifo` 写入侧预译码 16 路 32b 展开指令、`rvc`、`sa`/`sb`、`kind`、`last_oh`/`up_ok`/`seq` 与 `comp_word`/`comp_kind` 存入 `inst_fifo_entry_t`（`front_pkg.sv`），`front_head_fix.sv` 直接消费纯 FF 预译码字段，0 周期压缩 `inst_fifo -> front_head_fix -> ibuf -> idu -> ren` 路径。

- 2026-12-15（`rtl/bpu-late-s3`）：透传 `ftq2fe.pd_at_s2_m1` → `front_ctrl.ftq_pd_at_s2_m1` 与 `bpu.sc_patch_en` → `front_ctrl.bpu_sc_patch` / `fe2ftq_s2.sc_patch_en`，支持 BPU S3 原地 FTQ 修补与 1 拍预译码防冲突门控。

- 2026-11-30（EXP-075 前端 `fe_mega` 时序优化）：合体 BPU 训练写 T2 流水化、L0 ITLB + PTW 响应打拍、FDIP 切链、`inst_fifo` 队首预取寄存及 Sv39 PC/target 窄位宽计算；Tier 1（0.50 ns / 真实 SRAM）`front_top` WNS `−1.48 → −1.38 ns`、TNS `−102,333 → −82,100 (−19.8%)`、总面积 `2,615,683 → 2,553,267 (−2.4%)`、逻辑+FF 面积 `−3.8%`；详见总仓 `docs/exp/EXP-075-fe-mem-timing.md`。
- 2026-11-29 清理 F：（1）跨行 A / B 合并从 `front_head_fix` 移到 `inst_fifo` 写入前（`front_fetch_buf`），条目 652 → 371 位；（2）I-Cache 改出半字：`fetch_group[16]`（32 位）/ `fetch_upper_ok` / `b_fetch_group` → `fetch_half[16]` + `fetch_up16` / `b_half[16]`，`b_actual_n` 收为 4 位（最高位恒 0）；（3）`front_pred_path` 删 16 个 `front_slot_kind`（槽类别来自 `front_head_fix.kind_o`），`front_pd_info` 改接 `kind`；（4）`front_ctrl` 并入 `front_refetch_ctrl` / `front_ctrl_enables`（周期不变）。
- 2026-11-29 清理 E：改名（只改名字，周期不变）：取指地址队列 / PTAB 的旧名 → FTQ 指针名：`fa_rd_en / fa_rd_valid / fa_rd_address` → `ifu_rd_en / ifu_rd_valid / ifu_rd_address`，`fa_wr_en / fa_drop_tail_n` → `s0_wr_en / s0_drop_tail_n`，`ftq_fe_view_t` 的 `fa_empty / fa_cnt_sat / ifu_next_fa_idx` → `ifu_empty / ifu_cnt_sat / ifu_next_set_idx`；`bpu_ptab_write_enable / bpu_ptab_base_pc` → `bpu_s2_wr_req / bpu_s2_base_pc`（测试平台 `pmu_public.vlt` 与 `core_tb.cpp` 的指纹读点同步改，语义不变），`hf_ptab_pc` → `hf_pd_pc`；跨行 B 块：`b_is_pair / ic_b_is_pair / want_pair / inst_fifo_entry_t.is_pair` → `b_is_straddle / ic_b_is_straddle / want_straddle / is_straddle`；`PREDECODE_DIRECT_JUMP_NO_JAL` → `PREDECODE_BRANCH`。
- 2026-11-29 清理 C：删 EXP-051 2-taken 双块残留（EXP-070 起不再产生）：`front_pkg` 删 `fetch_pair_t`、`fe_ftq_s0_t.pair`、`fe_ftq_s2_t.is_pair / base_b / a_len`、`fe_ftq_pd_t.nslots`、`ftq_fe_view_t.ifu_pair / ifu_next_b_idx / pd_is_pair / pd_base_b / pd_a_len`、`inst_fifo_entry_t.base_b`（唯一读者 `pair_disc` 恒 0）、无人调用的 `pair_slot_pc()`；`front_top` / `front_fetch_buf` 删 `bpu_fetch_pair`、`b_addr` / `ic_b_addr` 连线；`front_pred_path` 删 BPU `pair_*` / `ptab_is_pair / base_b / a_len` 连线、`hf_multi / hf_in_range / hf_seg_first`、`checker_keep_n` / `pd_raw_valid`（恒等于 `hf_valid`），截断前缀扫描的 `disc_pc / set_nt` Kogge-Stone（生成项只有槽 0）收为前缀或，`pd_nslots` 及其 `ttg_first_set` / `ttg_onehot_to_idx`（唯一读者是 FTQ 的双块 `next_pc` 修正）删去，携带寄存器的“最后一段”判断收为整组（周期不变）。
- 2026-11-28 清理：删 `front_ctrl` 无读者的 `bpu_can_run` 输出及其 `unused_ok` 汇点、`inst_fifo` 无读者的 `rd_valid`（`inst_rd_valid`）、`predecode_checker` 未用的 `clk / rst_n` 连线、`front_pred_path` 前缀扫描末级不用的 `p4` 与 `if (1'b0)` 静默写法、`front_fetch_buf` / `front_top` 不起作用的 `UNUSEDSIGNAL` 豁免，`front_fetch_buf` 的 `unused_hi` 汇点去掉其实有读者的 `ic_page_fault_inst[15:1]` / `b_fetch_group[*][31:16]`（周期不变）。
- 2026-11-28（`rtl/fe-2ahead`）：文档按现行 RTL 重写（第 1–9 节；旧正文描述的是 EXP-070 之前 / 删除分支标签之前的结构）。
- 2026-11-21（`rtl/fe-2fetch-2taken`，EXP-051 里程碑 B）：`fetch_addr_fifo` 与 `pend_pair_q` 携带 `FetchPair`；`front_fetch_buf` 实现双块融合与 `alt_a` 完整 A 兜底；`ptab` / `front2back_fifo` 用紧凑字段 `{is_pair, a_len, base_b}` 重建 16 槽 PC 并删除 166 位 `bpu_ck`；`front_top` 接入 ICache FDIP S2 信号。Yosys 综合 `front_top` `1,582,763` 单元 / `356` 层（最长路径 `u_pred_path.u_bpu.r1_q[1074] → u_pd.pd_ras_op2_q[1]`，已登记至 TODO）；通过 `lint_chip` 0、`fm_gate` 68/68（0 周期偏差）与 Linux 27 窗检查点对齐。
- 2026-11-17/18（exp/agu-share）：指令起点前缀扫描 `737e7a5`；取指地址队列 push 后一拍才弹出 `4eb8f0e`（模型 `CFG_FE_OVR_REG`，16 个 SPEC 点几何平均 IPC -0.82 %）；BPU 的三处深度改写 `7551dd0`、`47f4a7d`、`2c76ba2`（见 bpu.md）。
- 更早：见 git 历史。

更早的升级说明（原文保留，未按现行 RTL 逐条核对；与第 1–9 节冲突时以正文为准）：

**EXP-089（Wave 10 `INST_FIFO_DEPTH 16→4` + `front_head_fix` 代数消元 + `front_pd_info` `flush` 后置，`front_top` 破 `1.00 ns`）升级**：
1. **`INST_FIFO_DEPTH` `16 → 4`**：`inst_fifo` 缩减 75%（省 ~4,500 FF），`front_fetch_buf.sv` 的 `inst_fifo_room` 改为参数化位宽；
2. **`front_head_fix.sv`（0 周期）**：利用 `s1_pc[i] = base + 2*i` 恒等式将 16×64b PC 比较、4 级 `cut_mask`、`u_s2_inv`、`u_s2_up16`、`u_end_pc` 与 64b `+2` 加法器化简为单个 `base_eq = (inst_e.base == pd_base_pc)`；
3. **`front_pd_info.sv`（0 周期）**：将来自 `u_checker` 的迟到 `flush` 移至 `u_nb` + `u_nb_pc` 之后；
4. **综合收益**：12nm 商用工艺 1.5 GHz（`dc-ultra-fast`, `real`）`front_top` WNS **`−0.77 → −0.37 ns`**（CPL **`1.34 → 0.98 ns`** +36.7% Fmax, TNS `−60,703 → −31,433` **−48.2%**, 面积 `925.4k → 920.0k µm²` −5,357 µm²），正式与独立 `bpu`（`−0.37 ns / 0.98 ns`）拉平。

**EXP-087（Wave 8 `bpu` + `front_head_fix` / `front_pd_info` 8 刀时序收敛）升级**：
1. **`front_head_fix.sv`（0 周期）**：在 `T=0` 预计算 16 路 `s1_pc_p2` / `s1_pc_p4` 并随 `s2_last_oh` 并行 mux（`u_s2_lpc2` / `u_s2_lpc4`），彻底消除 `u_s2_lpc` 之后串行的 64 位 `+2`/`+4` 加法器；
2. **`front_pd_info.sv`（0 周期）**：`ctrl_tk` 去掉晚到的 `flush` 门控，`u_tk`/`u_sym1`/`u_rop1`/`u_rval1` 与 `predecode_checker` 全并行计算，仅在末尾用 `tk1_flush = flush && tk1_any` 门控；
3. **综合收益**：12nm 商用工艺 1.5 GHz（`dc-ultra-fast`, `real`）`front_top` WNS `−0.84 → −0.78 ns`（TNS `−66,334 → −62,346` −6.0%），原 `u_bpu`（`1.44 ns`）与 `u_head_fix → u_checker → u_pd`（`1.44 ns`）双双退出 Top 10（单测 `bpu` `−0.62 → −0.37 ns / 0.98 ns`）。

**EXP-070（Unified FTQ-64 + Clean BPU v11 + 同页 2-Fetch + A1/A2/B1 时序切割）升级**：
1. **Unified FTQ-64 统一前端队列**：删除前端独立的 `fetch_addr_fifo`、`ptab` 与 `front2back_fifo`（仅留 `inst_fifo`），由后端 `ftq_ibuf` 的 64 项统一 FTQ 承载全部预测块地址与元数据，彻底消除 `ptab_bypass` 跨模块长链；
2. **1-Taken 同页 2-Fetch 与 `off6 == 32` `up16`**：在 1-Taken FTB 架构下，当块落在同 4KB 页下半部且无跳转冲突时，同拍读取连续相邻 32B 缓存行（`is_pair`），并在 `off6 == 32` 的 32-bit 分支跨 64B 边界处复用 `b_ok` 将 `raw_b[0]` 送入 `up16_a`（0 新增 `inst_fifo_entry_t` 位宽），消除跨行 32-bit Taken 分支的 Predecode Flush；
3. **Cut B1（寄存 `fdip_s2_{en,va,clear}`）**：在 `front_pred_path.sv` 将 BPU S2 的 FDIP 入队信号与 `global_refetch` 寄存 1 拍后再送入 `icache_fdip` 8 项去重 CAM，彻底斩断 `u_bpu → u_icache/u_fdip` 跨子系统关键路径；
4. **零黑盒真 SRAM**：`ttg_sram_1r1w` 在 `SYNTH_TSMC28_SRAM` 下全部映射为真实 28nm 历史工艺 1RW SRAM 宏单元 + `WRITE_FIRST` 旁路 FF（≤1024b 小表走 FF）。

**EXP-053 前端结构清理（Phase 1 + Phase 2）升级**：
1. **紧凑原始半字 `inst_fifo_entry_t` 与单份展开预译码（Phase 1）**：`front_fetch_buf` 不再做双份展开/预译码与宽目标存储，`inst_fifo` 仅存原始 16b 半字流与精简元数据；单份 `rvc_expand` + `predecode` 与 4 轮 Kogge-Stone `start_a`/`start_b` 前缀扫描统一落在 `front_head_fix`（按实际 `s1_seq` 64B 行掩码对齐，兼容错路奇地址）；
2. **删死线与去补丁（Phase 1 + P2-2）**：删除全链路死信号 `tage_idx` / `tage_tag`；用显式 1-bit `pf_inst_hi` 替代原先经 `inst -> diag_val[1]` 搭便车传递跨页 RVC 第二半字取指缺页偏移；
3. **综合收益**：`front_top` 整块单元数由 1,582,763 降至 **1,159,189（−26.8%）**，组合深度由 356 层降至 **216 层（−39.3%）**。

**EXP-051 里程碑 B 升级**：
1. `fetch_addr_fifo` 与在途寄存器 `pend_pair_q` 携带 `FetchPair`（`valid, addr2, a_len, b_len`）；`front_fetch_buf` 在 ICache 响应同拍并行拼合 Block A 与 Block B（同时将完整 Block A 副本存入 `inst_fifo` 作 S2 覆写兜底），读端若 `has_alt_a && !ptab_is_pair` 无损恢复完整 Block A，避免 S2 覆写 A 时误切槽；
2. `ptab` 与 `front2back_fifo` 用紧凑字段 `{is_pair, a_len[3:0], base_b[63:0]}` 重建 16 槽 PC（无需存 16×64b），并删除原 166 位 `bpu_ck`（由 `out_tage_idx[*][0] = blk_id` 在 BPU 内部 `rec_q[256]` 直接修复）；
3. `front_top` 将 S2 确认信号（`ptab_wr_en`、`bpu_predict_next_fetch_address`、`bpu_override_valid`）接入 `icache` FDIP 队列。

- 2026-12-21（Wave 5 `W5-A` `rtl/w5a-fe-ftq-bpu`，0 周期时序）：`front_head_fix.sv` 接续 `inst_fifo.sv` 轻量 `pre_kind` 优化——在纯 FF 侧用 `pre_inst[i]` 精确补判 32b `JALR` 的 `BR_RET`（`rd==0 && rs1==1 && imm==0`）并由纯 FF `pre_comp_word` 计算 `comp_kind`，配合 `bpu`（`W5-7` R2 + `F16`）与 `inst_fifo`（`W5-8`）压缩 `front_top` 关键路径，保持外部端口与周期 100% 不变。**实测（R2，12nm 商用工艺 Tier 2c DC `ULVT=0`/8C，同 `front_top_char.tcl` `CHAR_TCL_MISSES=18188`）**：vs `w4a_fe_dc/front_top`，WNS `−0.44 → −0.42 ns`（**+20 ps**，已追平未拥有 `u_rf_rec → u_spec/spec_q[ring][826]` `1.03 ns` 上限），TNS `−26,590.67 → −25,861.54 ns`（**−729.13 ns**），违规路径 `90,737 → 87,664`（−3,073），面积 `1,096,905.90 → 1,094,055.74 µm²`（**−2,850.16 µm²**，Seq `113,516 → 112,645` **−871 FF**）；`pre_kind` 命中 0，`u_sc/` 命中 2；`lint` 0 警告、8T `fm_gate 78/78 PASS`（0 周期差）。
