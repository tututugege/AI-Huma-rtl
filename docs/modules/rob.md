---
module: rob
area: backend
rtl: rtl/backend/rob
model: trace-model back-end/Rob.cpp、back-end/include/Rob.h（调度单元 `back.rob`，类 `Rob`，阶段 `comb_commit`；`comb_redirect` 在 RTL 里不属于 ROB，见第 7 节）
status: 整核周期与模型逐个相等（Wave 12 Track 1A P0-4：随平铺 256×64b INT PRF 移除 `prf2rob_hi_ovf_vio`，`NVIO: 4 → 3`；`lint.sh` 0 告警，`w9_rob_a6_eq` 5/5 PASS，`fm_gate` 92/92 0 周期差）
depth: Tier 2c (`wave6_core_tile_dc/char/rob_char.tcl`, `CHAR_TCL_MISSES=0`, 4C 标准 `compile_ultra` + 全 DRC, 12nm 商用工艺 9T `0.667 ns`, `ULVT=0`, `mode=real`) WNS `−0.46 → −0.44 ns`（+20 ps，CPL `0.39 → 0.01 ns` 0 级纯透传 `ftq_rob_pc_resp_pc → rob_bcast_pc`）、TNS `−8,234.36 → −4,621.40 ns`（−43.9%, +3,612.96 ns）、DRC `1 → 0`（0 trans / 0 cap）、Area `36,176.65 → 37,668.55 µm²`（+4.12%）；目标 41 级墙双半程均退出 Top-20：Half 1 `rd_onehot_q → rob2dis_stall` `0.39 → 0.33 ns`（13→6 级，slack `−0.46 → −0.40 ns`），Half 2 `dis2rob_dis_fire → uop_q` 核内延迟 **`+0.62 → +0.26 ns`**（24→10 级，**−360 ps**，slack `−0.46 → −0.26 ns`，120 ps 高扇出 `AOI22BBV1` 墙彻底消除），`rob_commit_valid` `0.47 → 0.41 ns`（slack `−0.46 → −0.43 ns`）。
---

# rob 设计文档

> **2026-12-30 `rtl/w12-integ`（Wave 12 Track 1A P0-4 + Track 3 `rob` 合并）**：
> - **Track 1A P0-4**：随平铺 `256×64b` INT PRF 删除 `prf2rob_hi_ovf_vio` 第 4 违例通道，`rob_core` 的 `NVIO` 由 `LSU_STA_COUNT + 1 = 4` 恢复为 `LSU_STA_COUNT = 3`（同步裁剪全部 256 槽 `rob_entry` 与 `rob_core` 违例地址译码的第 4 违例通道）；保留 `rob_bcast_head_tag_{idx,flag}` 端口以兼容外部包装。
> - **Track 3 严格 0-cycle 深度瘦身与关键路径解耦**：
>   - **生产者子集因式分解 `rob_wb_decode` / `rob_entry`**：将原 18 路全字段广播 `rob_event_t[18]` 替换为紧凑子集结构 `rob_wb_ev_t`（`ld_pf_load/ma_load[4]`、`ld_pf_store/ma_store[4]`、`sta_pf_store/ma_store[3]`、`fp_illegal/fflags[5]`），将 `fs_off` 提至顶层单比特标量（由 `(|wb_hit) & uop_q.fs_need & fs_off` 门控），并移除 `rob_wb_t` 中死 `pf_inst`/`fs_off` 及 `rob_core.sv` 遗留的死 SRAM 端口；附逐拍 SVA 校验非生产者通道故障/非法/fflags 恒 0；
>   - **槽内并行 6-bit FTQ 窗口校验（`rob_bank.sv` / `rob_core.sv`）**：将 `ftq_head_{lo,hi,hi_p1}` 送入 `rob_bank` 与 `rd_onehot_q` 并行生成每槽 `slot_ftq_ok[32]`，直接经 1-bit 规约导出 `bank_norm_ok = |(rd_onehot & slot_norm_ok0 & slot_ftq_ok)`，切断 `rd_onehot_q → 32:1 u_rd_mux → bank_ftq_ok → ok[k]` 4–5 级逻辑；
>   - **计数/窗口次态去 `delta_oh` 卷积（`rob_core.sv`）**：将原 `delta_oh = conv(m_fire_oh, n_oh)` + 17:1 mux + `dec_mispred` 2:1 mux 重构为 `n=0..8` 九组 `m_fire_oh` 9:1 预选（`n==0` 并入 `dec_mispred ? cnt_rec_m : cnt_norm_d`）后由 `n_oh` 单级 9:1 直出 `cnt_noflush`，附 elaboration 2 次幂几何断言与 `n_oh` 独热 SVA；同步更新 `tests/cec/cec_rob_w7e_comb.sv`。
>   - **验证与 12nm 商用工艺 A/B（`355e64c` → 候选，`clk=0.667 ns`, `RVT+LVT`, `ULVT=0`, `CHAR_TCL_MISSES=0`）**：`doc_lint` 0 错、全仓 `lint`（正常 & `-DSYNTHESIS`）0 告警、`cec_rob_w7e_comb` `PROVED_UNSAT`、`fm_gate` 92/92（0 周期差，0 SVA 错误）；Tier-1（Yosys+PT）WNS `-0.21 → -0.20 ns`（Arrival `0.80 → 0.77 ns`）、Leaf `131,646 → 112,279`（`-14.7%`）、Area `37,635.0 → 33,467.4 µm²`（`-11.1%`）；4C Tier-2c DC（`--gate-clock`）Levels `21 → 18`（`-3`）、CPL `0.57 → 0.53 ns`（`-40 ps`）、WNS/TNS `0.00/0.00 → 0.00/0.00`、DRC `0/0`、Leaf `95,221 → 75,975`（`-20.2%`）、Area `30,284.7 → 26,723.3 µm²`（`-11.8%`，Comb `-20.4%`）。

> **2026-12-28 `rtl/w10-h-dis-rob`（Wave 10 Hidden-Wall Group C `H5b`：将连续前缀 `dis_fire` 提离 Wave 9 A6 `u_gf_fs` / `u_fd_fs` 与 80-bit 侧车数据通路，严格 0-cycle）**：
> - `rob_core.sv` 利用 `dispatch` 保证 `dis_fire[7:0]` 恒为连续左对齐前缀（`g_sva_pfx` 逐拍核验）的不变量，将 `u_gf_fs` / `u_fd_fs`（`ttg_first_set`）与 `u_gf_{idx,word}` / `u_fd_{idx,word}`（8:1 `ttg_onehot_mux`）改由无 `dis_fire` 依赖的 `need_gflush_raw` / `need_fpdyn_raw` 驱动，仅在末端以 2 级与或 `gf_any = ready_q && |(gf_oh & dis_fire)` / `fd_any = ready_q && |(fd_oh & dis_fire)` 门控 2 个有效位寄存器 `gflush_v_q` / `fpdyn_v_q`（80-bit `gflush_{idx,word}_q` 与 `fpdyn_{idx,word}_q` 100% 脱离 `dis_fire` 锥，当 `gflush_v_q==0`/`fpdyn_v_q==0` 时数据域不被外部读取）。全端口不变。
> - **验证与 4C 12nm DC A/B（`clk=0.667 ns`, `ULVT=0`, `--gate-clock`, Wave 9 `rob_char.tcl`, `0/0` DRC, `0` `VER-721`）**：`w9_rob_a6_eq` 5/5 + `cec_w10_h5b_rob_a6` `PROVED_UNSAT` + `fm_gate` 92/92（0 周期差）+ `act_gate` 174/174；`dis_fire → gflush_{word,idx}_q / fpdyn_word_q` 由 `−0.2057 / −0.2052 / −0.2566 ns` 彻底降为 `NO_PATH`、`dis_fire → fpdyn_v_q` `−0.1795 → −0.0594 ns`（`+120.1 ps`）、`dis_fire → gflush_v_q` `−0.0861 → −0.0600 ns`（`+26.1 ps`）、`rob` TNS `−1,789.42 → −1,726.39 ns`（`+63.03 ns`）、违例路径 `9,537 → 8,374`（`−1,163`, `−12.2%`）、面积 `22,578.91 → 22,655.79 µm²`（`+0.34%`, 0 DRC）。

> **2026-12-27 `rtl/w9-area-rob-ren-bpu`（Wave 9 `A6`：双 1 项最老存活指令字侧车取代 `8×32×32b` `g_inst_sram` FF 阵列，严格 0-cycle）**：
> - `rob_core.sv` 删除 `8 × ttg_sram_1r1w(32×32)`（`g_inst_sram[0..7]`，`8,192` FF / `~14.0k µm²`，占整块 ROB 面积 36%）并同步从 `u_enq_rot` 8 路旋转多路器移除 32-bit `dis_trap_val`（`ENQW: SLOTW+35 → SLOTW+3`），改由仅 **82 FF** 的双 1 项最老存活侧车寄存器（`gflush_q[41b]` + `fpdyn_q[41b]`）在分派端并行捕获：
>   1. `gflush_q`（必冲刷类）：捕获最老存活的译码非法（`dis_uop.illegal_inst`）、`INST_CSR`、特权非法系统指令（`rob_is_sys_priv_illegal`）、`FS=Off` 浮点指令（`fs_need && wb[0].fs_off`）及静态保留编码浮点指令（`rob_pkg::rob_is_fp_word_static_illegal`）；由 ROB 按序提交与分支误预测单调截断性质保证最老必冲刷项必先到达队头并冲刷全 ROB，年轻项永不可能先到达队头；
>   2. `fpdyn_q`（动态舍入模式类）：捕获最老存活的 `INST_FPOP && rob_is_fp_word_dyn_rm(inst)`（`rm==3'b111`）；当已提交 `fcsr.frm >= 5` 时最老动态舍入 FP 指令必触发执行期非法并冲刷 ROB（不会正常退休），当 `fcsr.frm < 5` 时动态舍入永不陷入且正常退休时释放槽位；
> - 保持 `head_inst_valid_q` 1 拍门控逻辑不变以确保严格 0-cycle 周期等价；`ifndef SYNTHESIS` 下内建 `256×32b` `sva_inst_shadow` 影子数组，每拍断言凡队头查阅 `head_inst_word`（`illegal_inst`/`sys_priv_illegal`/`is_csr`）均与完整 256 项影子数组逐位全等。

> **2026-12-26 `rtl/s6a-prf96-rtl`（S6a 位分段窄值 INT PRF `flush_self` 溢出安全网与 `head_tag` 导出）**：
> - `rob_entry.sv` / `rob_bank.sv` / `rob_core.sv` 参数化 `NVIO`（`rob.sv` 例化 `NVIO = LSU_STA_COUNT + 1 = 4`），新增第 4 路违例输入 `prf2rob_hi_ovf_vio`（`xc_vio_req_t`），复用既有 W10A `vio_valid` 暂停提交 1 拍并置位 `flush_self` 路径，实现 S6a 突发宽写回溢出零死锁重取重执；
> - `rob_trap_ctrl.sv` 将 `SEL_FLUSH_SELF` 优先级提至 `SEL_CSR`/`SEL_SFENCE`/`SEL_FENCE_I` 之前（严格对齐 `Rob::single_actions()`），确保宽值 `CSR` 指令溢出时走 `flush_self` 自重取而不提交截断 `rd`；
> - `rob_core.sv` / `rob.sv` 导出 0 级纯 FF `rob_bcast_head_tag_idx`（原始 `head_tag_q[IW-1:0]`，不经 `nonempty_q` 清零）与 `rob_bcast_head_tag_flag`（`head_tag_q[IW]`），供 `u_prf` 完成提交态 `Hi` 槽晋升与 `FLUSH_REG` 头指令保护。

> **2026-12-26 `rtl/lp-amo`（Candidate 2 删除 3 处 ROB AMO 故障特判 + `dest_areg` 6→5 bit）**：
> - `AMO.RMW` 改为 2-uop `STA+STD`（零 LDQ、故障统一以 `pf_store`/`ma_store` 由 `lp_amo` 走 load WB 口报告）后，彻底删除 `rob_pkg.sv` 中原 3-uop AMO 故障特判：① 删除 `rob_event_t.sta_clr_load`（STA 故障覆盖撤销 `pf_load`/`ma_load`）；② 删除 load 故障自动补全 `CPLT_G2`（原防死锁 hack）；③ 保留正常的 `oldest_trap_val` 仲裁（不再依赖 `STA > LD` AMO 覆盖语义）；
> - 随 `AREG_IDX_WIDTH = 5`，`rob_entry_t.dest_areg` 自动缩为 5-bit（256 槽净省 256 FF）。

> **2026-12-25 RVA22/23 轻量标量扩展包（`rtl/rva23-light`：`Sstc`/`Zicntr`/`Zawrs`/`Svinval` 队头权限检查 + `rob2csr_retire_cnt`）**：
> - `rob.sv` / `rob_core.sv` 新增 0 级纯 FF 输入 `csr_status_menvcfg_stce`、`csr_status_mcounteren[2:0]`、`csr_status_scounteren[2:0]`，及 4-bit 输出 `rob2csr_retire_cnt[3:0]`（由既有独热 `n_oh[1..8]` 经 1 级或门编为 4-bit 并由 `!(bcast_exception || bcast_flush_self)` 门控，供 `csr` `minstret` 精确多发计数）；
> - `rob_pkg::rob_is_csr_word_illegal()` 扩展 `stimecmp`（`0x14D` S 态需 `menvcfg.STCE && mcounteren.TM`）与 `cycle`/`time`/`instret`（`0xC00..0xC02` S 态需 `mcounteren[bit]`、U 态需 `mcounteren[bit] && scounteren[bit]`）校验（零新增 `rob_entry_t` FF）；
> - `rob_pkg::rob_is_sys_priv_illegal()` 新增 `INST_WRS_NTO`（`priv != M && tw` 非法）与 `INST_SFENCE_INVAL`（`priv == U` 非法；按 Svinval 规范/Spike `TVM=1` 不陷入）；`rob_is_wfi()` 含 `INST_WRS_NTO`（队头单退不冲刷），`rob_is_fence_inst()` 含 `INST_SFENCE_INVAL`（队头单退等 store 排空）。

> **2026-12-24 Wave 7 W7-E（`rtl/w7e-rob`，斩断 41 级 `rd_onehot_q → rob2dis_stall → u_dis → dis2rob_dis_fire → rob/uop_q` 全芯片第一瓶颈墙，严格 0-cycle）**：
> - **Half 2（`dis2rob_dis_fire → uop_q` 24 级 → ~6 级）**：利用 `dispatch`（`disbuf` 左对齐无空洞窗口 + `dispatch_fire_ctl` / `dispatch_lsu_alloc` 单调前缀）保证 `dis2rob_dis_fire` 恒为连续前缀（`fire_en[i] → fire_en[0..i-1]`，新增 `ifndef SYNTHESIS` SVA 每拍核验），彻底删除 3 级蝶形左压缩网络（`enq_gap` + `s0/s1/pack`）、`ttg_popcount(fire_en)` 与 3 级桶形旋转器；新增 8-bit 寄存一热尾 bank 视图 `tb_oh_q` 与单级 8:1 `ttg_onehot_mux`（`u_enq_rot`），将 `bank_uop`/`bank_inst_word` 数据通路与 `dis_fire` 100% 解耦（消除 `dis_fire → bank_uop` 的 32 扇出 `AOI22BBV1` 墙）；`bank_we[b] = |(enq_sel_rdy[b] & dis_fire)` 压至 2 级门，配合 `rob_bank` 内由纯 FF `bank_line` 预译码的 `bank_line_oh[l]`，使 `dis_fire → fire_we[l] → uop_q/D` 仅余 ~5–6 级门。同步以连续前缀 2 级一热 `m_fire_oh[0..8]` 替代 `ttg_popcount`，并以纯 FF 预计算的 17 路无进位净增量候选 `cnt_norm_d[-8..+8]` 配合 `delta_oh = conv(m_fire_oh, n_oh)` 并行选通 `count_d/free_d/w_in_d`，彻底将加法器移出 `n_oh` 与 `dis_fire` 双路径。
> - **Half 1（`rd_onehot_q → rob2dis_stall` / `rob_commit_valid` / `rob_bcast_flush` 13–16 级 → ~6–10 级）**：每条 `rob_entry` 预存 3-bit 静态/写回镜像标志（`is_flush_q`、`is_alone_q`、`norm_ok0_q`，入队端在 `rob_core` 预译码仅 8 份，写回端在 `rob_wb_decode` 预归约 `sets_flush` 1-bit，SVA 逐拍核验与 `uop_q` 恒等），`rob_bank` 以 1-bit 32:1 归约直接输出 `bank_flush`/`bank_alone`/`bank_norm_ok0`，避开 48-bit `u_rd_mux` 后 `rob_is_flush_inst`/`rob_is_fence_inst`/`rob_is_wfi` 译码长链；`rob2dis_stall = |(bank_in & bank_flush)` 仅 6 级逻辑门；利用 `single_commit` 与 `group_go` 互斥不变量，将 `commit_valid[1..7]` 写为 `group_go && prefix[k]`，彻底切断 `single_commit` / `committed_store_pending` 对 `commit_valid[1..7]` 的虚假依赖。
> - **Wave 8 展望**：本提交已严格 0-cycle 将该 41 级墙压穿；若后续 1.5 GHz 目标需要进一步压低 `rob_commit_valid` → `u_dis`/`u_ren` 跨模块路径，Wave 8 可考虑 1 拍延迟 ROB 提交释放（`commit → free` 寄存化），需同步修改 `trace-model` 并跑 SPEC06 量化 IPC 影响。

> **2026-12-21 ISA 合规包 A（`rtl/isa-pkg-a`：`WFI` U 态 / `mstatus.TW=1` 检查）**：
> - `rob.sv` / `rob_core.sv` 新增 1-bit 输入 `csr_status_mstatus_tw`（接 `csr_status_mstatus[csr_pkg::MSTATUS_TW]`）；`rob_pkg::rob_is_sys_priv_illegal()` 新增 `WFI` 合法性判定：`priv == U || (priv == S && tw)` 触发 `head_priv_illegal`，且 `rob_core.sv` 将 `bank_single_fbase[b]` 扩展为 `bank_single_base[b] && (bank_flush[b] || bank_sys_priv_illegal[b])`，确保越权 `WFI` 走 `illegal_inst` 冲刷陷入并输出准确 `mtval`/`stval`（合法 `WFI` 零周期/零关键路径影响）。

> **2026-12-20 Wave 4 W4-D（`rtl/w4d-rob-ren`，W4-8B `bcast_head_incomplete_*` 寄存化）**：
> - `rob_core.sv` 将 `bcast_head_incomplete_valid` 与 `bcast_head_incomplete_rob_idx` 改为 1 拍寄存输出（`head_incomplete_valid_q` / `head_incomplete_rob_idx_q`，在 `!rst_n || flush_w || dec_mispred` 时清零），同步对齐 `trace-model/back-end/Rob.{h,cpp}`。彻底切断 `rd_onehot_q → rob_bank 32:1 → bank_complete → slot_sel → u_incpl → isu/iss_rr`（43 级、1.10 ns）跨模块关键路径，使 `rob_bcast_head_incomplete_*` 直出 0 级触发器（~0.06 ns）。下游 `isu` 紧急 load 旁路与 `lsu` MMIO 队头检查均保守安全（`head_incomplete_valid_q=0` 时 `lsu` 回退至 0 级 `head_rob_idx` 精确队头）。

> **2026-12-19 EXP-109（`rtl/bpu-ftq-train`：FTQ 原地 `train_ptr` 排空，删除 ROB `br_taken`/`is_ret`）**：
> - 删除 `rob_entry_t` 中的 `br_taken`（1b）与 `is_ret`（1b）（每项位宽 50b → **48b**）、`rob_wb_t.br_taken`、`rob_event_t.{br_we, br_taken}`、`rob_commit_uop_br_taken` 与 `commit_extra_is_ret` 端口；BPU 提交训练完全改由 `ftq_ibuf` 原地 `train_ptr` 从 `ftq_bpu.kind_q` 与 `end_off/end_taken` 供给。

> **Wave 3D W10A 协同（`rtl/w3d-lsu-exu-timing`）**：`lp_rawq` 输出端新增 1 拍 `vio_req_q` 寄存后，`rob_core.sv` 将正常提交使能 `can_norm_commit` 增加 `&& !(|vio_valid)` 门控（仅在存在有效 RAW 违例写回的该拍暂停 1 拍正常提交，中断不受影响），确保违例年轻 load 在 `flush_self` 锁存前绝不会与对应 store 同拍退休（同步对齐 `trace-model` `Rob.cpp`）。

> **2026-12-11 `rtl/rob-0cyc`（纯 0-cycle 关键路径、边界输出锥与逻辑级数压减）**：
> - **`oldest_trap` 追踪器去 `flush_w` 反馈 + 并行年龄矩阵**：将 `k0[0..7].v` 的分支恢复过滤条件由 `recover`（`dec_mispred && !flush_w`）改为直接用 `dec_mispred`（因 `flush_w == 1` 时终态恒清零，与原逻辑逐位等价），彻底切断 `rd_onehot_q → single_commit → flush_w → oldest_trap → trap_val_q` 的 33 级顶路径；同时以 1 级 28 路并行两两比较年龄矩阵（`trap_lt[i][j]`）替代 3 级串行 `pick_older_trap` 锦标赛树，直接输出一热 `trap_win_oh` 驱动单级 8:1 `ttg_onehot_mux`。
> - **`rd_onehot_d` / `hb_oh_d` 增量移位与并行 `n_oh`**：利用每拍最多退休 8 条（每 bank 最多前进 1 行）的不变量，`rd_onehot_d[b]` 直接由 `bank_clr[b]` 控制对 `rd_onehot_q[b]` 做 1 级循环左移 1 位（`flush_w` 清为 `NL'(1)`），删除 `u_head_sel → hl_d+1 → 8×32` 译码长链；`n_oh` 直接由 `single_commit / group_go / ok / prefix` 并行生成并直接旋转 `hb_oh_q` 得到 `hb_oh_d`。
> - **寄存化容量/窗口边界态（`count_q`/`free_q`/`nonempty_q`/`ready_q`/`w_in_q`）与直连 `tail_tag_q`**：将 `count`/`free`/`nonempty`/`ready`/`w_in[7:0]`（28 bit）随 `n_oh` 预计算并行选通寄存，`rob2dis_{enq_idx,rob_flag}` 直出 `tail_tag_q`，彻底消除 `head_tag_q → 9-bit 减法器` 对 `rob_bcast_head_valid`/`rob_bcast_head_rob_idx`/`rob2dis_{empty,free,ready}`/`w_in` 边界输出的组合延迟。
> - **分 bank 轻量分类 + 不旋转 `rob2dis_stall` + 标量末级门控 `committed_store_pending` + `incpl` 一热选通**：在 32:1 读口 `u_rd_mux` 后仅对 8 个 bank 做一次 4-bit 分类（`{alone, fence, flush, complete}`），避免 256 槽冗余译码膨胀面积；`rob2dis_stall = |(bank_in & bank_flush)` 跳过 8:1 槽旋转；晚到的 `lsu2rob_committed_store_pending` 保留在旋转后标量末级 `fence_block` 门控；`bcast_head_incomplete_rob_idx` 改由 `incpl_oh` 经 8:1 `ttg_onehot_mux` 直选预计算的 `commit_rob_idx`（消除 `onehot_to_idx` 与 8-bit 加法器）；同步将 `u_rd_mux`/`u_rot` 数据宽从 51b 压至 50b（移除未用的 `slot_valid` 打包）。
> - **3 级蝶形左压缩 + 3 级桶形旋转入队网络**：利用 Dispatch 顺序前缀发包不变量（`dis_rob_idx[i] == tail_w + popcount(fire_en[i-1:0])`，并由 `ifndef SYNTHESIS` SVA 每拍核验），直接由寄存 `tail_tag_q` 与 `fire_en` 算出 `bank_line` / `bank_we`，以 3 级蝶形左压缩网络 + 3 级桶形旋转器替代原 8×8 优先级交叉开关；将 `dis2rob_uop[*][rob_idx]` 在 `rob` 内的输入负载彻底降为 0，并将 `dis2rob_uop` 数据位及 `dis2rob_dis_fire` 输入扇出压至 ≤2 个 `MUX2` / 1 个与门，消除对上游 `u_dis → u_isu`/`u_lsu` 路径的容性拖累。
> - **环形几何 `clr_branch` 与单加法器 `tail_rec`**：用 1 次 `br_wrap = (head_w > dec_redirect_rob_idx)` 配合行列分解掩码（`lt_h / gt_r`）替代 256 个 8-bit 减法器与比较器；`tail_rec` 化简为单次 8-bit 加法 `{1'b0, dec_redirect_rob_idx} + m_fire + 1` 加最高位异或 `hflag_w ^ br_wrap`；`tail_tag_d` 与 `clr_branch` 直接使用 `dec_mispred`（`flush_w` 在终态覆盖）。
> - **写回与 RAW 违例地址行列分解译码 + `vio_valid` 末级门控**：在 `rob_core` 统一对 `wb[ROB_WB_WIDTH]`（18 口）与 `vio_req[LSU_STA_COUNT]`（3 口）做 3→8 bank 与 5→32 line 一热译码，下发 1-bit 命中信号给 `rob_entry`，并将晚到的 `vio_req.valid` 后移至 `rob_entry` 末级与门，消除 256 槽广播高扇出与 5,376 个冗余 8-bit 比较器；`rob_event_t` 移除冗余 `valid`/`rob_idx` 载荷。
> - **`rob_trap_ctrl` 并行化**：`ttg_first_set(13)` 移到 `flush_act` 门控之前并行执行，预先计算 `ftq_resp_pc + 2` 并改用 4:1 `ttg_onehot_mux` 扁平选出 `trap_val`（`rob_core` 的 `head_inst_word` 同步改用 `hb_oh_q` 驱动 8:1 `ttg_onehot_mux`）。

> **2026-12-10 `rtl/prf-p2a`（删除独立 `ROB_WB_BR` 通道，`ROB_WB_WIDTH: 20 → 18`）**：
> - `BRU0`/`BRU1` 并入 Port 4/5，分支/跳转随 ALU 写回通道 `exu2rob[4..5]` 完成（`CPLT_G0`）；`rob_pkg::rob_port_cplt_bit` 移除 `ROB_WB_BR_BASE` 分支，`rob_make_event` 既有 `is_br = (wb.op == UOP_JUMP) | (wb.op == UOP_BR)` 直接覆盖。

> **2026-12-10 `rtl/lsu-split`（`RawQueue` 违例通知与 `flush_self` 自重取机制）**：
> - `rob_entry` 将 `flush_pipe` 替换为 `flush_self`，由新增输入 `exu2rob_vio_req[LSU_STA_COUNT]`（按 `valid && rob_flag == v.rob_flag` 校验）独立置位；删除 `rob_defer` 逻辑（load 首次写回即完成）；
> - `rob_core` / `rob_trap_ctrl`：`h_alone` 含 `flush_self`，`single_commit` 对队头 `flush_self` 无须等待 `w_complete[0]`；输出 `rob_bcast_flush_self`（不提交队头、不更新 `arch_rat`/BPU/`fs_dirty`，前端重定向至队头自身 `head_pc` 而非 `head_pc + ilen`）。12nm 商用工艺 Tier 1 vs `w12`：面积 `54.21k → 55.33k µm²`（`+2.05%`），WNS `−0.57 → −0.58 ns`。

> **2026-11-26 `rtl/area-opt` ROB 深度瘦身与时序/SRAM 优化**：
> - 删除 256 槽 64-bit `diag_val`、`mispred` 与 `src1_areg`/`imm`（改由 `ftq_commit_next_pc` 重建提交分支目标，压缩为 1-bit `is_ret`）；
> - 新增 8 组 `32×32b`（共 1 KiB）严格同步 1R1W SRAM（`ROB_INST_WORD`，随 `head_d` 预发起读，`WRITE_FIRST=1`），统一提供译码期 / `FS=Off` / 执行期非法指令（含浮点保留舍入模式）的 32-bit `mtval`；
> - `pf_load` / `pf_store` 异常虚地址追踪收敛为仅覆盖 7 个 LSU 访存口 + 当前寄存器的 3 级并行二叉树（`pick_older_trap`，替代原 29 级串行比较链）；
> - 中断拍（`rob_bcast_interrupt`）在 `core_back2front` 与 `trace-model` `Rob.cpp` 同步屏蔽未执行队头指令进入 BPU 训练。
>
> **EXP-053 P2-2 清理**：`rob_entry_t` 与 `dis2rob` 新增显式 1-bit `pf_inst_hi`；`rob_trap_ctrl` 计算取指缺页 `trap_val` 改为 `ftq_resp_pc + (pf_inst_hi ? 2 : 0)`，不再复用 `diag_val[1]`。

## 1. 职责

重排序缓冲（ROB）：按程序顺序保存所有已分派、尚未退休的指令，每拍做五件事：

1. 入队：分派来的指令（`dis2rob`，最多 8 条）依次放进尾部，`rob_idx` 是环上的位置；
2. 写回：EXU 的写回口（`exu2rob`，21 个口）把完成位、缺页 / 非法指令标志、分支结果、`diag_val`（访存地址或分支 pc 之类的诊断值）写进对应的槽；
3. 退休（commit）：从队头取"已全部完成的最长前缀"，每拍最多 8 条；冲刷类指令、fence、WFI 和被中断打断的那一条单独退休；
4. 分支误预测恢复：误预测的分支之后的槽全部作废，尾指针退回到该分支的下一条；
5. 全局冲刷：异常、xRET、CSR 写、sfence.vma、fence.i、访存顺序违例、中断由队头那条单独退休的指令触发，ROB 在同一拍清空自己，广播（`rob_bcast`）给其他模块。

现行的 ROB 是**紧凑 ROB**（`rob_core.sv`，EXP-028）：指令一条接一条占槽，不再每个分派组占一整行。模型里也只有这一种（`Rob.h` 的注释写明 compact）。原来的行式 ROB（一个分派组占一整行，`ROB_COMPACT = 0`）已在 2026-11-18 删除（见第 10 节）。

模型对应一个调度单元 `back.rob`（`Rob::comb_commit`）；另一个阶段 `comb_redirect`（前端重定向、向后端输出提交结果）在 RTL 里在 `back_top_glue`，不在 ROB 里。

## 2. 配置（`ttg_cfg_pkg`，现行默认）

| 项 | 值 | 常量 |
| --- | --- | --- |
| ROB 槽数 | 256 | `ROB_NUM` |
| 存储组织 | 8 个 bank × 32 行；`rob_idx` 的低 3 位是 bank，高 5 位是行 | `ROB_BANK_NUM = 8`、`ROB_LINE_NUM = 32`、`ROB_IDX_WIDTH = 8` |
| 入队宽度 | 8 | `DECODE_WIDTH` |
| 退休宽度 | 8 | `COMMIT_WIDTH` |
| 写回口 | 18（通道 0..17） | `ROB_WB_WIDTH` |
| 完成组 | 3 位，一个组一位：G0 = 整数 / load / FP，G1 = 分支 / STA，G2 = STD | `rob_pkg::CPLT_G0/1/2`、`CPLT_W = 3` |
| 数据宽度 | 64 | `XLEN_BITS`（`ROB_XLEN`） |

写回通道到完成组的映射（`rob_pkg::rob_port_cplt_bit`，用 `ROB_WB_*_BASE`）：通道 0..5（ALU）和 6..9（load）、18..20（FP）→ G0；通道 10..12（STA）和 16、17（BR）→ G1；通道 13..15（STD）→ G2。ISU/EXU 发射侧共有 5 个物理 AGU 口（`ISSUE_WIDTH = 19`），但 LSU 写回侧仍保持 4 load + 3 STA 共 7 个独立完成通道，所以 `ROB_WB_WIDTH = 21`。

一条指令要等哪几个完成组由分派算出（`dis2rob_uop_expect_mask`，见 dispatch.md）；槽里存的是"还没完成的组"`pend_mask = expect & ~已完成`，`pend_mask == 0` 就是完成。

## 3. 接口

信号组按模型的 `in` / `out` 命名；顶层 `rob.sv` 只做平铺端口和结构体的互转。

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `dec_bcast_mispred`、`dec_bcast_redirect_rob_idx`、`flush_pend` | 分支误预测和被预测错的分支的 `rob_idx`；`flush_pend` 是上一拍的全局冲刷（`FLUSH_REG`），它为 1 的那一拍屏蔽陈旧的误预测恢复（`dec_mispred_eff = mispred & !flush_pend`） |
| 入 | `csr2rob_interrupt_req`、`csr2rob_fs_off`、`csr_status_privilege[1:0]`、`csr_status_mstatus_tvm`、`csr_status_mstatus_tsr` | 中断请求；`mstatus.FS == Off`；已提交特权级与 `mstatus.TVM`/`TSR`（均来自 `u_csr` 0 级寄存器输出，仅在 ROB 队头提交点做 `D01/D02/D05/D07` 特权/只读/TVM/TSR 越权检查，严禁送入 IDU） |
| 入 | `lsu2rob_committed_store_pending` | 已提交但没写出去的 store 还有（fence 要等它清空） |
| 入 | `ftq_head` | 最老活跃 FTQ 索引（8 bank 提交窗口守卫，见 5.2） |
| 入 | `ftq_rob_pc_resp_pc` | 队头指令的 pc（FTQ 读口，1 个） |
| 入 | `dis2rob_dis_fire[8]`、`dis2rob_uop_*[8]` | 分派的指令（23 个字段，含 `rob_idx`、`expect_mask`） |
| 入 | `exu2rob_entry_*[ROB_WB_WIDTH]` | 写回（21 通道）：`valid`、`rob_idx`、`diag_val`、`result`、`mispred`、`br_taken`、缺页标志、`illegal`、`fflags`、`op` |
| 入 | `exu2rob_vio[LSU_STA_COUNT]`（`xc_vio_req_t`） | 来自 `lp_rawq` 经 `exu_ctrl_wb_rob` 1 拍寄存的 RAW 违例请求（`valid / rob_idx / rob_flag`），命中同 `rob_flag` 项置位 `flush_self` |
| 出 | `rob2dis_{stall, empty, ready, enq_idx, free, rob_flag}` | 给分派：队头 8 个槽里有冲刷类指令（`stall`）、空、不满、尾部位置、空闲项数、尾部的环绕标志 |
| 出 | `rob2csr_{commit, fflags, fs_dirty, interrupt_resp}` | CSR 指令退休、本拍正常退休指令的浮点异常标志累加、FS 变脏、中断被接受 |
| 出 | `rob_commit_*[8]`、`commit_extra_{src1_areg, imm}[8]` | 本拍退休的指令（槽 k 是第 k 老的），`commit_extra` 给前端 BPU 训练 |
| 出 | `rob_bcast_*` | 冲刷和原因（flush、flush_self、mret、sret、ecall、breakpoint、exception、fence、fence_i、三种缺页、illegal、interrupt）、`trap_val`、`pc`、队头的 `rob_idx` 与最老未完成项的 `rob_idx` |
| 出 | `ftq_rob_pc_req_{ftq_idx, ftq_offset}` | 向 FTQ 要队头指令的 pc（没有 valid，FTQ 每拍都读） |

`rob_bcast_flush` 是 ROB 这一拍自己的决定；其他模块拿到的是 `back_top` 里寄存一拍之后的 `rob_flush_q`（docs/FLUSH_REG.md）。限定"本拍提交"的信号（`rob_bcast_interrupt`）不晚一拍。

## 4. 结构

```
 dis2rob ─► 单级 8:1 旋转（纯 FF tb_oh_q，与 dis_fire 100% 解耦）+ 预译码 is_flush/is_alone/norm_ok0 ─► rob_entry[bank][line]（8 × 32 个槽）
 dis2rob_dis_fire ─► 2 级 bank_we（enq_sel_rdy）+ 预译码 bank_line_oh ─► 1 级 fire_we[l]；2 级一热 m_fire_oh + delta_oh 选预计算 17 路 cnt_norm_d
 exu2rob / vio_req ─► rob_wb_decode（含 1b sets_flush）+ 行列分解译码（bank_oh / line_oh）─► 各 rob_entry 按 1-bit 命中信号依次应用
 rob_entry 读出：每 bank 用寄存一热 rd_onehot_q[b] 读 1b bank_flush/bank_alone/bank_norm_ok0 + 48b u_rd_mux ─► 6 级 rob2dis_stall / 48b g_rot ─► 窗口槽 0..7
 窗口 ─► ok[k]（norm_ok0 + ftq_ok）─► prefix / 并行 n_oh ─► commit_valid（[1..7] 去 single_commit 依赖）/ bank_clr
        └► rob_trap_ctrl（ttg_first_set 与 flush_act 并行 + 4:1 onehot mux 选 trap_val）
 rob_core : head_tag_q / tail_tag_q / rd_onehot_q（按 bank_clr 增量左移）/ hb_oh_q / tb_oh_q；oldest_trap 并行年龄矩阵
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `rob.sv` | 218 | 顶层：平铺端口 <-> 结构体，实例化 `rob_core`；F/D 的 fflags / fs_dirty 累加 |
| `rob_core.sv` | 702 | 紧凑 ROB 的核心：窗口读出、1-bit 预存标志直通 `rob2dis_stall`/提交判决、寄存化容量/窗口镜像、纯 FF `tb_oh_q` 单级 8:1 旋转入队 + 连续前缀 2 级 `bank_we`/`m_fire_oh`、17 路无进位 `delta_oh` 计数次态、环形几何误预测恢复、增量一热指针次态、并行年龄矩阵 `oldest_trap`；例化 8 个 `rob_bank` 与 8 bank 指令字 SRAM（`ROB_INST_WORD`，接入 `rst_sw_addr`） |
| `rob_bank.sv` | 106 | 单个 ROB bank（32 个 `rob_entry` 槽 + 局部 32:1 `ttg_onehot_mux` 读出 + 预译码 `bank_line_oh` + 1-bit `bank_flush/alone/norm_ok0` 归约） |
| `rob_entry.sv` | 115 | 一个槽（valid + `rob_entry_t` + 3-bit `is_flush_q/is_alone_q/norm_ok0_q` 镜像）的次态：按预译码 `wb_hit` 应用写回、按 `vio_idx_hit`/`vio_flag` 与末级 `vio_valid` 置 `flush_self`、标记最后一条、入队、清除 |
| `rob_wb_decode.sv` | 20 | 每个写回口翻成事件 `rob_event_t`（写哪个字段、置哪个完成位、1-bit `sets_flush` 预归约） |
| `rob_trap_ctrl.sv` | 110 | 队头单独退休时的冲刷（含 `flush_self` 重取本 PC）、并行 `ttg_first_set` 原因优先级、4:1 one-hot mux `trap_val`、`pc` |
| `pkg/rob_pkg.sv` | 185 | 槽结构 `rob_entry_t`、写回结构、指令分类函数、完成组、事件应用函数 |

紧凑核的几点：

- **窗口**：最老的 8 条（`count_q` 条里的前 8 个）组成提交窗口。第 b 个 bank 存的是窗口槽 `(b - head) mod 8`，在队头所在行或下一行，所以先用 `head_oh_q`（队头所在行的一热）/ `use_next_q`（该 bank 读下一行）从 16 行里选，再用 `hb_oh_q`（队头所在 bank 的一热）旋转成"第 k 老"的顺序。这三个一热量是寄存的，随 `head_d` 同拍更新，下一拍直接用，不再对 `head_q` 译码。
- **退休判决**（5.2）：队头是冲刷类（`rob_is_flush_inst`）、fence、WFI，或者有中断，就只退这一条；否则取窗口里"完成、不是上述三类、在 FTQ 8 项窗口内"的最长前缀。
- **入队**：分派已经把 `rob_idx` 编成 `尾 + 有效项的序号`；第 b 个 bank 接收 `rob_idx[2:0] == b` 的那条（8 个连续位置里每个 bank 至多一条）。
- **误预测恢复**：`keep = 被预测错的分支相对队头的偏移 + 1`；偏移大于这个的槽 `valid` 清零，分支那一条的 `ftq_is_last` 置 1（同一取指块里它后面的指令都已作废）；`count` 变成 `keep`。

状态：`head_tag_q` / `tail_tag_q`（各 9 位，高 1 位为环绕标志，`count_w = tail_tag_q - head_tag_q`）、两个寄存的一热视图（`rd_onehot_q` / `hb_oh_q`）；槽存储 `ROB_NUM = 256` 个，每槽 `1 + ROB_ENTRY_W` 位（`rob_entry_t` 的各字段见 `rob_pkg.sv`）。槽的 `valid` 有复位，其余内容复位为 0。指令字 SRAM（`ttg_sram_1r1w`，8 个 bank × `ROB_LINE_NUM = 32` 行 × 32 位）在复位期间由 SRAM 外壳逐地址写 `INIT_VAL` 清零（见 common.md 4.1）。

## 5. 一拍内的数据流

### 5.1 写回（`rob_entry`，所有槽并行）

每个槽拿 21 个写回口的事件逐个比较 `rob_idx == 本槽编号`，命中则按口序（0 到 20）依次应用，后面的口覆盖前面的（对应模型 `for i < ISSUE_WIDTH`）：

- 完成位：`pend_mask &= ~cplt_bit`（load 首次写回即置完成位）；
- 访存口（load 口和 STA 口）：`diag_val` 写成地址；有缺页/非对齐则记录 `oldest_trap_val`，并累计 `pf_load` / `pf_store` / `ma_load` / `ma_store`（`AMO.RMW` 不再发 LD uop，故障统一以 `pf_store`/`ma_store` 报告，已删除原 `sta_clr_load` 与 `CPLT_G2` 自动补全 hack）；
- 分支（`op` 是 JUMP 或 BR）：写 `mispred`、`br_taken`、`diag_val`；
- 其他标志只累积：`illegal_inst`（含 F/D：写回时 mstatus.FS 为 Off 而这条指令需要 FP）、`fflags`；RAW 违例标志 `flush_self` 由独立输入 `vio_req[LSU_STA_COUNT]`（按 `rob_idx` 与 `rob_flag` 精确匹配）置位，退休到队头时触发 `bcast_flush` + `bcast_flush_self` 从本指令 PC 重取（不提交该 load）。

`valid` 的次态按"退休清除 → 分支清除 → 入队置位 → 冲刷清除"，后者覆盖前者（`rob_entry` 里的写法）。

### 5.2 退休（`rob_core`，只读寄存器）

1. 窗口槽 k 的"在窗口内" `w_in[k] = count_q > k`；`w_complete`、`w_flush`、`w_fence`、`w_wfi` 由 `rob_pkg` 的分类函数得到。
2. 单独退休：`h_alone = 队头是冲刷类 | fence | WFI`；`interrupt_fire = !误预测 & 非空 & 有中断请求`；`single_commit = 中断 | (!误预测 & 非空 & 无中断 & h_alone & 队头已完成 & !(fence 且还有已提交 store 未写出))`。
3. 成组退休：`ok[k] = w_in & w_complete & 非冲刷类 & 非 fence & 非 WFI`；对 k > 0，如果 `ftq_in_window(w_uop[k].ftq_idx, ftq_head)` 为假（超出 FTQ 8-bank 提交窗口），则 `ok[k] = 0`。BPU BRQ 满时直接丢弃溢出训练项，不向 ROB 施加提交背压。`prefix[k]` = `ok[0..k]` 全 1，`commit_valid = single_commit ? 只有槽 0 : (group_go ? prefix : 0)`。
4. 冲刷：`rob_trap_ctrl` 在 `single_commit` 时判断队头是否冲刷类（含中断）及队头特权越权 `head_priv_illegal`（由 `rob_entry_t` 中 4-bit 预译码窄位 `csr_min_priv[1:0]`、`csr_ro_we`、`is_satp` 与已提交 `csr_status_privilege`/`TVM`/`TSR` 在每 bank 并行算出，覆盖 `D01/D02/D05/D07`：越权 CSR 访问与 `TVM=1` S 态 `satp`、只读 CSR 写、越权 `MRET`/`SRET` 及 `TSR=1` S 态 `SRET`、越权 `SFENCE.VMA` 及 `TVM=1` S 态 `SFENCE.VMA`）。合法路径不等待 `head_inst_valid_q`（0 周期、零关键路径影响）；越权路径仅在触发 `illegal_inst` 时等待 `head_inst_valid_q` 读出 `ROB_INST_WORD` 作为精确 `mtval`/`stval`，并走 `SEL_ILLEGAL`（屏蔽 `MRET/SRET/CSR/SFENCE`、置 `rob_commit_uop_illegal_inst[0]=1` 禁止 `arch_rat` 写回、经 `rob_bcast_flush & ~rob2csr_commit` 丢弃 `csr_wbuf`）。其余在 13 个候选原因里取优先级最高的一个，产生 `flush`、`exception`、各原因位、`trap_val`（取指缺页用 `ftq_resp_pc + (pf_inst_hi ? 2 : 0)`，断点用队头 pc，非法指令用 `head_inst_word`，其余用 `oldest_trap_val`）、`rob2csr_commit`（合法 CSR 指令）。
5. 其他输出：`rob2dis_stall = 窗口里有冲刷类`；`bcast_head_incomplete_*` = 窗口里最老的未完成项；`ftq_req` 用槽 0 的 `ftq_idx / ftq_offset`。

### 5.3 次态

优先级：冲刷 > 误预测恢复 > 退休 + 入队。`commit_valid` 是热码（前缀），所以退休条数用"一热的 n"从 `head + j`、`count - j`（j = 0..8，由寄存值预先算好）里选，不做加法；`count_d = (恢复 ? keep : count - n) + m_fire`，`m_fire` 是本拍入队条数（`dis_fire & rob2dis_ready`）。冲刷时 `head`、`count`、环绕标志清零。

`rob2dis_enq_idx = (head + count) 的低 ROB_IDX_WIDTH = 8 位`，`rob2dis_free = ROB_NUM - count`，用的都是寄存值：这一拍退休腾出的槽下一拍才能分配。

## 6. 关键路径与深度

Servant 记录的早期单模块综合数：`rob` **62 层**（通用门代理，早于 EXP-084 / `rtl/rob-0cyc`；现行 12nm 商用工艺 Tier 2c/2b 权威数据见文档头部 `depth:` 字段）。

从代码读出的长组合链（未综合验证）：

| 链 | 经过 |
| --- | --- |
| 退休判决 | 寄存的一热视图 → 每 bank 32 选 1 → 旋转 8 选 1 → 取出的槽译码（`itype` 比较、`pend_mask == 0`、`ftq_in_window`）→ `ok[k]` → `prefix` 与链 → `commit_valid` |
| 退休之后 | `commit_valid` → ① `bank_clr` → 各槽 `valid_d`；② 一热 n → `head_tag_d` / `tail_tag_d` → 下一拍的一热视图 |
| 冲刷 | 窗口槽 0 的分类 → `single_commit` → `rob_trap_ctrl` 的优先级选择 → `flush_w` → 清所有槽的 `valid`、`head`、`count`，同时出 `rob_bcast_flush`（docs/FLUSH_REG.md 记录过这条是整核最长路径之一，约 29 层，该数是 FLUSH_REG 时的整核测量，不是本模块的） |
| 写回 | 21 个口的 `rob_idx` 与槽号比较 → 按口序应用（`rob_apply_event` 逐口覆盖）→ `uop_d`；每个槽都有一份 |
| 最老未完成项 | 窗口 8 槽 `ttg_first_set` → `ttg_onehot_to_idx` → `head_q + k` |

已经做过的降深度改动：退休信用的"比我老的几条"并行计数（不串行）；`commit_valid` 热码 → 退休条数一热选择；队头的三个一热视图寄存；`FLUSH_REG` 让其他模块晚一拍看到冲刷（见变更记录）。

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- `dbg` 调试元数据、`ROBTR` 调试输出、`Assert` 检查（完成位重复、溢出、`rob_idx` 编号不一致等）、`stall_cycle` 的死锁看门狗、`is_mmio`、PMU 取最老未完成项（`pmu_head_incomplete`）、`tma.*` 归因；
- `Rob::comb_redirect`（前端重定向 pc、`pend_` 寄存、`report_commit`）：在 `back_top_glue`；
- `rob_bcast_d`（模型里为 `FLUSH_REG` 另备的一份延迟广播）：RTL 里由 `back_top` 的 `rob_flush_q` 等寄存器承担，ROB 自己只输出这一拍的决定。

RTL 里有、模型里没有的（模型从 trace / 函数模型取得这些，RTL 得自己算）：

- F/D 的 FS 状态：`fs_need`（分派给出，浮点指令 / 浮点访存 / fflags、frm、fcsr 的 CSR）和写回时的 `fs_off` 合成 `illegal_inst`；本拍正常退休指令的 `fflags` 累加和 `fs_dirty`（`rob.sv` 末尾）。模型的 `Rob.cpp` 里只有 `tbhook::fs_dirty_at_commit`（来自函数模型的事实）。

已发现、未改动的点：

- `rob.sv` 把写回的 `pf_inst` 固定为 0（"后端没有写它的口，取指缺页来自前端"），`rob_make_event` 里 `ev.pf_inst` 因此恒为 0，是死路径；模型 `Rob::complete` 里还有 `page_fault_inst |= wb.page_fault_inst`；
- `rob.sv` 的端口注释还写"head line"，是已删除的行式 ROB 的说法；

与模型保持一致的细节（读模型时容易误判）：

- 退休信用用的是寄存值减上一拍退休数，不是组合地看 BPU 队列；
- 队头为 fence 时要等已提交 store 写完（`committed_store_pending`）才退休；
- 带中断退休的指令也出现在 `rob_commit` 里，但 `rob_bcast_interrupt` 为 1，rename 据此不把它提交进架构映射；
- `FLUSH_REG` 下，冲刷挂起的那一拍 ROB 已空，陈旧的误预测不能再去恢复（`flush_pend`）。

**未核对（继承自旧文档）**：无（旧文档的内容全部没有采用）。

## 8. 验证

- **最新整核门禁（2026-11-28，`rtl/exu-clean`，EXP-072）**：`lint_chip` & `lint_soc` 0 告警；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1` `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 全通；Linux 26/26 窗对齐。
- **门禁**：`scripts/fm_gate.sh` 77 个程序，每条提交对比函数模型，周期对 `scripts/ref_cycles.txt`（`scripts/regen_refs.sh` 由模型默认配置生成）：77/77 通过（最近一次 rtl 73761fa，2026-11-28），周期逐个相等。测试台从 `u_rob` 的提交端口取提交（`tb/soc/soc_tb.cpp` 里读 `u_rob` 的 `rob_commit_*`）。
- **PMU**：`scripts/pmu_parity.sh` 比较 RTL 与模型的一级事件总数（含 `COMMIT_*`、`CYC_COMMIT_*`、`BR_MISPRED`、`FLUSH_*`），与 ROB 的提交行为直接相关。
- **SVA 断言与覆盖（`SOC_SVA=1`）**：`sva/sva_rob.sv` 通过 `bind` 挂载至 `rob_core`（零综合污染），检查 `count_q <= ROB_NUM`、`rob2dis_empty`/`rob2dis_free` 一致性、`head_oh_q`/`hb_oh_q` one-hot、`commit_valid` 连续前缀、flush/异常/中断单发射约束，并带 5 个功能 cover（ROB 满、8 宽提交、flush、mispred、异步中断）。
- **Lint**：`scripts/lint_chip.sh` 0 告警。
- **没有模块级的独立测试**：旧体系的 trace 回放和变异检查已随 `spec/` 退役，目前 ROB 靠整核逐拍周期相等和 Linux 启动保证。**待补**：（1）给紧凑核的退休判决（信用、前缀、单独退休）补一个新旧并排的随机测试，改深度时用；（2）行式 ROB 要么删除，要么补一次门禁。

## 9. 参数与开关速查

`ROB_NUM`、`ROB_BANK_NUM`、`ROB_LINE_NUM`、`COMMIT_WIDTH`、`DECODE_WIDTH`、`ROB_WB_WIDTH`、`ROB_WB_*_BASE`（写回通道到完成组）。`ebreak` 总是报断点异常（没有开关）。

## 10. 变更记录

- 2026-12-27（`rtl/w9-area-rob-ren-bpu`，Wave 9 `A6` 严格 0-cycle 面积瘦身）：`rob_core.sv` / `rob_pkg.sv` 删除 `8×32×32b` `g_inst_sram` FF 阵列（`8,192` FF）并移除 `u_enq_rot` 中 32-bit `dis_trap_val`，改用 82-FF 双 1 项最老存活侧车（`gflush_q` + `fpdyn_q`）配合 `rob_is_fp_word_static_illegal`/`rob_is_fp_word_dyn_rm`（保持 `head_inst_valid_q` 严格 0-cycle 并内置 `sva_inst_shadow` 逐拍等价断言）。
- 2026-12-26（`rtl/s6a-prf96-rtl`，S6a 位分段窄值 INT PRF）：`rob_entry`/`rob_bank`/`rob_core` 参数化 `NVIO`（`rob.sv` 扩至 `LSU_STA_COUNT + 1 = 4` 并新增 `prf2rob_hi_ovf_vio` 输入），`rob_trap_ctrl.sv` 将 `SEL_FLUSH_SELF` 优先级提至 `SEL_CSR` 前对齐 `Rob.cpp`，`rob_core`/`rob` 导出纯 FF `rob_bcast_head_tag_{idx,flag}` 供 `u_prf` 提交晋升 `Hi` 槽。
- 2026-12-26（`rtl/lp-amo`，Candidate 2）：删除 `rob_pkg.sv` 中 `sta_clr_load` 与 load 故障自动补全 `CPLT_G2` 两处 3-uop AMO 特判；`rob_entry_t.dest_areg` 随 `AREG_IDX_WIDTH = 5` 缩减 1-bit（256 槽净省 256 FF）。
- 2026-12-26（`rtl/zfa-zihpm`，`Zihpm(N=8)` + `Sscofpmf`，零 CMO）：`rob` / `rob_core` / `rob_pkg` 将 0 级纯 FF 输入 `csr_status_{mcounteren,scounteren}` 扩宽至 11-bit（覆盖 `cycle/time/instret/hpmcounter3..10`），`rob_is_csr_word_illegal` 扩展 `0xC00..0xC1F` 区间检查（`cntr_idx < 11` 按位门控，`11..31` 在 S/U 态恒非法）。
- 2026-12-25（`rtl/rva23-light`，RVA22/23 轻量标量扩展包）：`rob` / `rob_core` / `rob_pkg` 新增 0 级纯 FF 输入 `csr_status_{menvcfg_stce, mcounteren[2:0], scounteren[2:0]}` 与单级 OR 归约输出 `rob2csr_retire_cnt[3:0]`（由已有独热 `n_oh[1..8]` 经 `!(bcast_exception || bcast_flush_self)` 门控直出，零加法器，驱动 `minstret`）；`rob_is_sys_priv_illegal` 增加 `INST_WRS_NTO`（S/U 且 `TW=1` 非法）与 `INST_SFENCE_INVAL`（仅 U 态非法，对齐 Svinval 规范与 Spike），`rob_is_csr_word_illegal` 增加 `stimecmp`（S 态 `!(STCE && mcounteren.TM)` 非法）及 `cycle/time/instret`（S/U 按 `mcounteren`/`scounteren` 门控且写恒非法）。12nm 商用工艺 9T Tier-2c DC A/B（`rob_char.tcl`, `ULVT=0`, `0.667 ns`, 4C 标准 `compile_ultra`, `CHAR_TCL_MISSES=0`, 0 `SEC-50`）：WNS `-0.44 → -0.44 ns`（`Δ=0.00 ns`）、CPL `0.01 → 0.01 ns`、内部 `reg2reg` `-0.35 → -0.33 ns`（`+20 ps` 改善）、DRC `0/0`、Cell Area `37,668.55 → 37,564.92 µm²`（−103.6 µm²）。
- 2026-12-25（`rtl/isa-tier1`，ISA Tier-1 合规加固）：`rob_entry_t` / `rob_wb_t` / `rob_event_t` 新增 `ma_load` / `ma_store` 2-bit（与 `pf_load`/`pf_store` 共用 `oldest_trap_val` 故障 VA 追踪器；AMO RMW 写回时 STA 的 `ma_store`/`pf_store` 覆盖 LD 的 `ma_load`/`pf_load`，且当 `is_ld` 发生 `pf_load`/`ma_load` 时同步补全 `CPLT_G2` 避免依赖该 load 数据的 AMO `UOP_STD` 永不发射导致 ROB 死锁）；`rob` / `rob_core` / `rob_trap_ctrl` 接入 1-bit `ftq_rob_pc_resp_is_rvc` 并在标量 `SEL_ILLEGAL` 路径上将 `FS==0` 触发非法的压缩浮点访存（`c.fld`/`c.fsd`/`c.fldsp`/`c.fsdsp`）无损恢复为原始 16-bit 编码输出至 `mtval`/`stval`；`rob_trap_ctrl.sv` 调整精确异常优先级为 `SEL_PF_INST > SEL_ILLEGAL > SEL_MA_STORE > SEL_MA_LOAD > SEL_PF_STORE > SEL_PF_LOAD`（对齐 RISC-V Spec §3.1.9 与 Spike），并由 `rob` 广播 `rob_bcast_misalign_load` / `rob_bcast_misalign_store` 至 `csr`。
- 2026-12-24（`rtl/w7e-rob`，Wave 7 W7-E 严格 0-cycle 斩断 41 级 `rd_onehot_q → rob2dis_stall → u_dis → dis2rob_dis_fire → rob/uop_q` 墙）：① 删除 3 级蝶形左压缩网络与 3 级桶形旋转器，利用 `dispatch` 连续前缀 `dis_fire` 不变量（SVA `g_sva_pfx` 逐拍核验）改由纯 FF `tb_oh_q` 单级 8:1 `u_enq_rot` 旋转 `bank_uop`/`bank_inst_word`（100% 脱离 `dis_fire`）、2 级 `bank_we[b] = |(enq_sel_rdy[b] & dis_fire)` + `rob_bank` 预译码 `bank_line_oh` 驱动 `fire_we[l]`，并以 2 级 `m_fire_oh` + 17 路无进位 `delta_oh` 选通纯 FF 预计算的 `cnt_norm_d[-8..+8]`；② 每条 `rob_entry` 预存 3-bit 镜像标志 `is_flush_q`/`is_alone_q`/`norm_ok0_q`（写回端 `rob_event_t.sets_flush` 1-bit 预归约，SVA 逐拍核验），`rob_bank` 1-bit 32:1 归约直出 `bank_flush`/`bank_alone`/`bank_norm_ok0`，且 `commit_valid[1..7]` 去 `single_commit` 依赖。Tier 2c DC（Wave 6 `rob_char.tcl`, `CHAR_TCL_MISSES=0`, 4C 标准 `compile_ultra` + 全 DRC, `0.667 ns`, `ULVT=0`）：WNS `−0.46 → −0.44 ns`（CPL `0.39 → 0.01 ns`）、TNS `−8,234.36 → −4,621.40 ns`（−43.9%）、DRC `1 → 0`、Area `36,176.65 → 37,668.55 µm²`（+4.12%）；`rd_onehot_q → rob2dis_stall` `0.39 → 0.33 ns`（13→6 级）、`dis2rob_dis_fire → uop_q` 核内延迟 `+0.62 → +0.26 ns`（−360 ps, 24→10 级，slack `−0.46 → −0.26 ns`）、`rob_commit_valid` `0.47 → 0.41 ns`。全门禁：`doc_lint=0`、`lint=0`、`fm_gate 82/82 PASS` 0 周期差、`tests/rob_w7e_eq/run.sh` 50k 拍四模式（`sim`/`-DSYNTHESIS`/`xinit`/`fault_inj`）全通。

- 2026-12-15（`rtl/priv-spec-fix`，特权合规加固 Wave 2，`D01/D02/D05/D07`）：`rob_entry_t` 保持零额外 FF 位宽（不增加 256 项表项面积与 `rd_onehot_q` 负载）；在 `rob_core` / `rob_trap_ctrl` 队头提交点结合已提交 0 级寄存器信号 `csr_status_privilege`/`mstatus.TVM`/`mstatus.TSR` 判定 `head_priv_illegal`（`MRET`/`SRET`/`SFENCE.VMA` 由 per-bank `itype` 判定；`INST_CSR` 在独占执行完成前已就绪的 `ROB_INST_WORD` SRAM 输出寄存器 `head_inst_word` 上经单一 12-bit 译码器 `rob_is_csr_word_illegal` 判定）；合法路径严格 0 周期影响，越权路径走 `SEL_ILLEGAL` 输出精确 `head_inst_word` 作为 `tval`，并以无 `committed_store_pending` 依赖的 `head_priv_illegal` 并入 `rob_commit_uop_illegal_inst[0]` 屏蔽架构寄存器提交与 `csr_wbuf`/`sfence` 副作用。

- 2026-12-12（`rtl/rob-0cyc` `197955d`，纯 0-cycle 关键路径、边界输出锥与入队负载压减）：`rob_core` / `rob_trap_ctrl` / `rob_entry` / `rob_pkg` 完成三轮等价重构——① 内部重构：`oldest_trap` 去 `flush_w` 反馈 + 28 路并行年龄矩阵、`rd_onehot_d` 按 `bank_clr` 增量循环左移与 `hb_oh_d` 直接旋转、拆位 `ftq_in_window` 与 50b 读通宽、环形几何 `clr_branch` 与单加法器 `tail_rec`、`wb`/`vio_req` 行列分解译码、`rob_trap_ctrl` 并行 `ttg_first_set` 与 4:1 `ttg_onehot_mux`；② 边界输出锥修复：`committed_store_pending` 推回旋转后末级标量 `fence_block`、寄存 28b 容量/窗口边界镜像（`count_q`/`free_q`/`nonempty_q`/`ready_q`/`w_in_q`）与 0 级直出 `rob2dis_{enq_idx,rob_flag}`、8-bank 读后轻量分类 + 不旋转 `rob2dis_stall` + 8:1 一热 `incpl_idx`、`vio_valid` 末级门控；③ 3 级蝶形左压缩 + 3 级桶形旋转入队网络（`dis2rob_uop[*][rob_idx]` 负载归 0、`dis_fire` 降为 1 AND2、数据位 ≤2 MUX2，新增 `g_sva_enq` 逐拍校验）。权威 12nm 商用工艺 9T（`0.667 ns`, `RVT+LVT`, `ULVT=0`, 4C 标准 `compile_ultra` + 全 DRC, `mode=real`）：**Tier 2c**（`rob_char.tcl`, `CHAR_TCL_MISSES=0`）WNS **`−0.5891 → −0.5815 ns`（+7.6 ps）**、纯内部 `reg2reg` **`−0.50 → −0.34 ns`（+160 ps）**、0 DRC、Leaf Cells **`115,969 → 114,491`（−1.27%）**、Area `41,145.98 → 41,571.79 µm²`（`+1.03%`，占 `back_top` `+0.06%`）；**Tier 2b `--pt-only`**（2.34M cells `back_top.ddc` PrimeTime CCS STA）整块 WNS **`−0.6123 → −0.6123 ns`（0.0 ps 零退化）**、CPL `1.2191 → 1.2191 ns`、全局 TNS **`−77,843.91 → −77,441.20 ns`（+402.71 ns）**、全局 DRC `max_cap 7→6`、`u_rob` 退出 Top-100（`12→0`），四域全优：`rob_internal` `−0.5778→−0.5094`（`+68.4 ps`）、`rob_from` `−0.6104→−0.5825`（`+27.9 ps`）、`rob_to` `−0.6069→−0.5819`（`+25.0 ps`）、`rob_through` `−0.6104→−0.5825`（`+27.9 ps`）。（历史初筛参考：`ed1d077` 均匀 `0.05 ns` I/O 单模块 4C `dc-ultra` 为 `31 → 19` 级 / `0.64 → 0.59 ns` / `−0.03 → 0.00 ns` / `48,356.30 → 47,583.26 µm²` `−1.60%`。）全门禁（绑定 `197955d`）：`doc_lint` 0 err、`lint.sh`（41 目录 + `lint_chip` + `lint_soc`）0 告警、`tests/rob_0cyc_eq/run.sh`（50k 拍 × 3 模式含稀疏空洞 `dis_fire` + 故障注入自检）0 差异、`fm_gate`（`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）78/78 0 周期差、Linux 26/26 窗 PT/UP 全等。
- 2026-12-04（EXP-084 核心时序收敛 Wave 5，0 周期变化）：`rob_core` ① 删除组合 `head_oh_q`/`use_next_q` 扇出链，改为每 bank 预寄存 32-bit one-hot 读行 `rd_onehot_q[0..7]`（`sva_binds.sv` 同步改绑 `rd_onehot_q[ROB_BANK_NUM-1]`，带 SVA）；② 预先计算 `cnt_base = count_q + m_fire` 与 `cnt_cand[j] = cnt_base - j`（`j=0..8`），`n_oh` 经单级 `ttg_onehot_mux` 直接选出 `count_d` 与 `head_d`，彻底消除 `commit_valid` 后的 9-bit `+ m_fire` 加法器。12nm 商用工艺 1.5 GHz（`0.667 ns`, `dc-ultra-fast`）DC：`rob(real)` WNS **`−0.19 → −0.13 ns`**（CPL `0.79 → 0.74 ns`, `36 → 31` 级, TNS **`−456.9 → −110.0` (−76%)**, `56.5k µm²`）。
- 2026-12-02（`rtl/be-timing-w1`，后端时序 Wave 1a）：① `rob_core` 的 `g_inst_sram`（`ROB_INST_WORD`）改为直接由寄存态 `hb_oh_q[b]` 与 `head_q[IW-1:BW]` 发起读（切断 `head_oh_q → commit → head_d → SRAM` 路径），新增 1-bit `head_inst_valid_q`（队头保持未退/未冲刷 1 拍后置 1），当 `w_uop[0].illegal_inst && !head_inst_valid_q` 时暂停 `single_commit` 一拍待 SRAM 读出就绪（不门控中断提交，模型 `Rob.cpp` 同步）；② `rob_core` 3 级 `pf_load`/`pf_store` `trap_val` 锦标赛树压缩为仅比较 12-bit `{v, off, src}`，胜出通道再驱动单级 8:1 `ttg_onehot_mux` 选出 64-bit `val` 与 8-bit `idx`（0 周期变化）。

- 2026-11-29 清理 E：改名 `rob_core_cpt` → `rob_core`（模块与文件 `rob_core.sv`，实例名 `u_core` 不变；`sva_binds` 同步）；`rob_commit_commit_entry_*` → `rob_commit_*`（如 `rob_commit_valid`、`rob_commit_uop_type`）；`ftq_rob_pc_req_req_*` / `_resp_resp_*` → `ftq_rob_pc_req_*` / `_resp_*`（只改名字，周期不变）。
- 2026-11-29 清理 D：去重——`rob_pkg` 删 `INST_TYPE_COUNT/W`、`UOP_TYPE_COUNT/W`、`ITYPE_*`、`UOP_JUMP/BR` 副本，改为从 `dis_pkg` 导入（`rob` / `rob_core` / `rob_trap_ctrl` 同步，数值相同）；`rob_core` 的行内计数循环（`ctl_before` / `blk_before` / `ctl_c` / `blk_c` / `m_fire`）改用 `ttg_popcount`（同一置位计数，宽度 `CW = 4` 不溢出），最老未完成项的 `found` 链改为 `ttg_first_set` + `ttg_onehot_to_idx`（同为最低位优先，无命中时仍输出 0），FTQ 8 项窗口检查改用 `ftq_ibuf_pkg::ftq_in_window`（与 `idu` 共用，原字面量 3 = log2(`FTQ_PC_BANKS`)）（周期不变）。
- 2026-11-28 清理：断点异常写死开（删 `rob_pkg` 的 `TTG_NO_EBREAK_TRAP` / `EBREAK_TRAP`，`rob_trap_ctrl` 改注释）；删输出 `rob_bcast_trap_val_valid`（`rob_trap_ctrl.trap_val_valid`、`rob_core.bcast_trap_val_valid`）与 `ftq_rob_pc_req_req_valid`（`rob_core.ftq_req_valid`），二者都无人读；`rob_core` 删只被异或吸收的输入 `csr_fs_off`；`rob_pkg` 删未用的 `FUNC7_W`、`rob_line_inc`、`rob_line_dist`，`UOP_TYPE_COUNT` 改 21（宽度仍 5）、去掉 `LSU_MEMSPEC:` 注释前缀、`FPRF_NUM != 0` 条件；删不抑制任何告警的 lint 豁免（`rob_core` 1 处（`unused_ok` 汇本身 Verilator 不报），以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（rtl 73761fa，SRAM 复位清扫）：`rob_core` 的 8 个 `ROB_INST_WORD` 指令字 SRAM 实例接上 `rst_n`；复位期间 `ttg_sram_1r1w` 逐地址写 `INIT_VAL`，`ttg_rst_sweep` 把复位拉长 `SRAM_SWEEP_CYCLES = 4100` 拍，不再依赖上电值（common.md 4.1）；0 周期变化，`fm_gate` 77/77。同日文档核对：`ROB_NUM = 256` 下的指针 / 计数位宽、文件行数、门禁参考改为 `scripts/ref_cycles.txt`。
- 2026-11-28（`rtl/exu-clean`，EXP-072）：同步真 5 物理 AGU / 5 写回通道映射（`rob_pkg`、`rob.sv`、`rob_core.sv`、`rob_entry.sv`、`rob_wb_decode.sv`）；28nm 历史工艺 DC `rob_bb`（`0.50 ns`）：`WNS −0.16 ns`（vs 旧 `−0.15`）、逻辑级数 **`42 → 34`（−19.0%）**、**`TNS −452 → −239.47`（−47.0%）**、面积 `121,413.43 → 123,159.29 µm²`（`+1.44%`）；通过 `lint` 0、strict+SVA `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 与 Linux 26/26 窗对齐。

- 2026-11-17/18（exp/agu-share）：`803692f` FLUSH_REG：ROB 在决定冲刷的那一拍清空自己，不等其他模块；新增输入 `flush_pend` 屏蔽陈旧的误预测恢复；限定本拍提交的信号（中断）不晚一拍。
- 更早（`git log -- rtl/backend/rob`）：`4e954d7`（2026-11-11）紧凑 ROB（EXP-028，当时默认 `ROB_COMPACT = 0`，现为 1）；`a2657ea`（2026-11-12）`ROB_XLEN`；`a946972`、`3791f11`（2026-11-12）F/D（FP 写回口、fflags、FS 脏、FS = Off 非法）。
- 2026-11-26（`rtl/area-opt`）：ROB 彻底瘦身——引入单个 73-bit 统一 `oldest_trap` 寄存器（覆盖 `pf_load`/`pf_store` 缺页虚址与译码期/`FS=Off` 非法指令字），删除 `rob_entry_t` 中的 `diag_val[63:0]`、`imm[31:0]`、`src1_areg[5:0]`、`func7[6:0]`、`rob_idx[7:0]`、`mispred` 并以 1-bit `is_ret` 与 1-bit `is_amo_lr` 替代，每项位宽由 166 bit 压至 **50 bit（−69.9%）**；分支目标改由 FTQ `ftq_commit_info_resp_next_pc` 在 `back_top_glue` 重建；`commit_extra_imm`/`commit_extra_src1_areg` 简化为 `commit_extra_is_ret`；零周期变化。
- 2026-11-18：删除行式 ROB：`rob_core`、`rob_ptr`、`rob_commit_ctrl`、`rob_head_info`、`rob_head_class`、`rob_store`、`rob_branch_recovery`（7 个文件，688 行）、`rob.sv` 里 `ROB_COMPACT` 选核的分支、分派里 `ROB_COMPACT == 0` 的分支（`dispatch_core`、`dispatch_fire_ctl`）、`ROB_COMPACT` 常量。整核周期不变（见提交说明）。
- 2026-11-29 清理：`rob_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
