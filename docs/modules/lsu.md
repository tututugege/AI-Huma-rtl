---
module: lsu
area: backend
rtl: rtl/backend/lsu
model: trace-model back-end/Lsu/RealLsuPipe.cpp、LsuPipeOutputs.cpp、LsuPipeWriteback.cpp、LsuPipeTranslate.cpp、LsuPipeRequests.cpp、LsuPipeInternal.h、include/RealLsu.h、include/RealLsuPipe.h（调度单元 `back.lsu`，类 `RealLsu`，阶段 `comb_outputs / comb_writeback / comb_translate / comb_requests / comb_commit_store`）
status: A1-v2 15-bit `utag` + Cycle-3 纯 FF 晚核验 + `va_h6`/Sv39 同义掩码 + C3 Micro-WCB（叠加 Wave 9 `T1–T5 + T8`）整核已验证（`lint` 0 告警/`0 VER-721`、`a1_utag_eq` 5/5+5/5 FI、`SBY` 12/12、`CEC` 36/36+13/13 FI、`fm_gate` 92/92 0 周期差、`act_gate` 174/174、`linux26` 26/26、SPEC 962/962 `+0.64%/+0.59%/+0.73%`）
depth: 12nm 商用工艺 4C 标准 `compile_ultra` + DRC（`0.667 ns`, `RVT+LVT`, `ULVT=0`）：A1-v2（`lsu_v2_opt`）`197,493.0 µm²` / WNS **`−0.31 ns`**（较 v1 `−0.47 ns` 改善 **`+160 ps`**、较初版 v2 `−0.49 ns` 压降 **`+180 ps`**；Wave 9 `main` 基线 `179,437.8 µm²` / WNS `−0.25 ns` / TNS `−4,501.8 ns`）/ TNS **`−5,372.8 ns`**（较 v1 `−11,044.9 ns` 降 **`−51.4%`**）/ DRC **`0/0`**；`dcache2lsu_load_resps_data → FF` **`0.33 ns`（`+0.27 ns` MET）**、`lsu2iss_cancel_*` **`0.55 ns`（`+0.01 ns` MET）**
---

# lsu 设计文档

> **2026-12-29 `rtl/lsu-wcb1c-byp`（Fast Track 3：LSU 终极 ≤25 级收口 — C3 恢复/退休 1 拍寄存 + `lp_wb` `wbd_busy` + `lp_l3` 直连 `lsu_byp`）**：
> - **目标与根因**：在 `rtl/sub-lsu-25lv` 基础上彻底消灭 LSU 仅剩的两堵 >25 级硬墙：① LSU 内部 `u_wcb/line_q` & `l3_paddr_q → u_core (22 lv: C3 WCB 命中 / ret_pfx) → u_ldq/{st_q, f_q[rwait], is_rdy_q} (17 lv)`（`38–40 lv`）；② 跨接缝 `lsu → prf → exu` 怪物路径（`49–51 lv`：`lp_wb` 32 lv 后串联 `u_prf/prf_bypass`）；
> - **改动 1（C3 恢复动作 1 拍寄存 + 断开 `ret_pfx → lp_wk`，`lp_core.sv` / `lp_ldq_ent.sv` / `lp_wk.sv`）**：
>   - `lp_core.sv` 将 Cycle-3 晚核验的罕见恢复/更新动作 `c3_l3_act[NLD]`（作用于 `LS_WB3`）、`c3_sp_act[NLD]`（非 `from_dcblk`，作用于 `LS_DCW`）与 `c3_s3_act[NLD]`（作用于 `LS_DCW`）在拍尾锁存为纯 FF `c3_l3_act_q` / `c3_sp_act_q` / `c3_s3_act_q`（附纯 FF 独热 `ldq_oh_q`），于 Cycle 4 驱动 `lp_ldq_ent`（正常 99% L3 命中路径 `wbw_v_emit → lp_wb` 保持 0 额外延迟；`from_dcblk` 纯 FF 2 门覆盖保持在 Cycle 3）；同步化简 `fail_p` 直接使用 `|khit_v`（跳过 `kcov`/`kpart`）；
>   - `lp_ldq_ent.sv` 补齐 Cycle-4 `wb_fwd` 对 `LS_WB3`（`c3_act.st == LS_DCW`）的无缝承接、确保 `rs_ok_l3 > c3_act` 优先级并在 `LS_WB3` 互斥断言下从 `is_wb_d`/`is_rdy_d` 彻底剥离 `wb_go`；
>   - `lp_ldq_ent.sv` 例化 `lp_wk #(.USE_RET_PFX(1'b0))`，移除组合 `ret_pfx → b_ret` 唤醒（店面退休后下拍由纯 FF `head_tag_q` 经 `!blk_older` 自动唤醒，彻底斩断 `u_wcb/line_q → enq_pop → u_ptr/ret_pfx → u_ldq`）；
> - **改动 2（`lp_wb.sv` `wbd_busy` + `lp_l3` 直出 `lsu2prf_byp_*`，`lp_l3.sv` / `lp_core.sv` / `lsu.sv`）**：
>   - `lp_wb.sv` 采用纯 FF `wbd_busy[p]` 驱动 `rem_ge1`/`rem_ge2` 与 `int_rem_ge1`/`int_rem_ge2`（`trace-model` `WBD_BUSY_REM` 同步对齐）；
>   - `lp_l3.sv` 新增纯 FF `wbw_isw`/`wbw_ish`（由 `l3_f3_q[1:0]` 产生，`wbd_f3` 同步覆盖 L2b `pl2b_q.func3`）；`lp_core.sv` / `lsu.sv` 导出专用直连旁路端口 `lsu2prf_byp_{valid,dest_preg,result,is_w,is_h}`（`valid = wbw_busy & wbw_dest_en` 纯 FF 2 门、`dest = wbw_dest` 纯 FF、`result = wbw_data` 仅 6 级 `extract_data`），彻底绕开 `lp_wb` 与 `s3_fail`；保留 `lsu2exe_wb_*` 仅送 `u_exu → prf_wb_pipe` 触发器。
> - **验证结果（2026-12-29）**：`doc_lint` 0 错；全仓 `scripts/lint.sh`（42 目录 + `lint_chip` + `lint_soc`）`rc=0`；`DS3=1 SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `fm_gate` **92/92 PASS，与 `exp/lsu-wcb1c` `ref_cycles_wcb1c.txt` 周期 0 差异**，SVA 0 触发；SMIC 12nm Tier 1（Yosys+PrimeTime CCS `0.667 ns`）：`u_l3/u_wcb → u_ent` 由 `28 lv / 0.97 ns` 拆为 `u_l3 → c3_l3_act_q` **`18 lv (12 logic) / 0.77 ns`** 与 `u_l3 → wb_go → u_ent` **`21 lv (16 logic) / 0.74 ns`**；`lp_wb` 晚到 `s3_fail` (`0.35 ns`) 路径由 `41 lv / 1.25 ns` 彻底解耦降至 **`0.91 ns`**（`-0.34 ns`）；SPEC06 386-pt IPC 相对 Wave 10 基线 `-0.26%`（386/386 同指令数）。
>
> **2026-12-29 `rtl/sub-lsu-25lv`（Track B：LSU 全路径 ≤25 级门严格 0 周期纯 RTL 优化）**：
> - **DTLB 前/后段削平（`lp_l1b.sv` / `lp_l1.sv` / `lp_ldq_ent.sv`）**：① `lp_l1b` 在 C1→C2 直接预寄存 5 路物理 DTLB 请求寄存器 `c2_lsu_{v,va,idx,st}_q[0..4]`，口 4 实现 0 门直通、口 0..3 以单级扁平独热 OR-of-ANDs 合并 `pf_xq`；`lp_l1` DTLB 响应将 load 缩至 4:1（`phys[1:0]`）、STA 缩至 3:1（`phys ∈ {2,3,4}`）并提前并列资格化；② `lp_ldq_ent` 将 `f_q.result` 拆为高 25b（仅受 D 端单级 `tl_hit` 2:1 mux 保护非规范 VA）与低 39b（纯 FF `tl_ma` 折叠前置，仅受 D 端单级 `tl_pf` 2:1 mux），去掉 `ag_we` 冗余选择与 `tl_hit`/`tl_pf` 串行嵌套；
> - **`lp_wk` / `lp_pkg` 去 9b 加法器与数据解耦（`lp_wk.sv` / `lp_pkg.sv` / `lp_core.sv`）**：① `lp_sta_info_t` 预计算并寄存 `voff_p1`/`voff_m1`（6 份取代 24×2=48 个 9b 加法器），`lp_l2` `stlf_confirm_pre_l` 复用 `paddr_p1/m1[8:0]`；② `rel_ovl` / `rel_tail` 6b 有符号算术改为 15b 字节掩码位运算（4096 组合全枚举 0 差）；③ `lp_wk` 将 C1 `sta_info[0..2]`（`pa_v=0`，仅可能产出 `CF_REPLAY`/`CF_NOADDR`）与 C2 `sta_info[3..5]` 拆分为独立 3:1 独热选择，且 64-bit `o.res` / `o.wt` 无条件直驱（彻底移除 `conf == CF_FWD` 对 64-bit 数据路径的门控）；
> - **`lp_rawq` 1 级 16×16 成对年龄矩阵 + 16×4 温度计 Kogge-Stone 64→4 空槽选择（`lp_rawq.sv`）**：① 将 `s2_q[0..15] → vio_req_q` 4 级串行 `pick_older` + 尾 `ttg_rob_younger` 替换为 `t=0` 单级 16×16 成对比较矩阵 + 并行每项 `kill_s2[i]` + 16:1 独热 mux 无条件锁存载荷；② 以共享 16×4 一元温度计 Kogge-Stone 64→4 并行前缀选择器取代 3 级 4-bit 饱和加法树（`fast_free_v`）与 4 级串行 `lp_pickn(64,4)`（`free_oh`/`free_idx`），Tier-1 `can_spec` 37 lv→MET、`l2a_rawq_slot` 42→20 lv、内部 R2R 39→24 lv；
> - **`lp_ldq` / `lp_ldq_ent` / `lp_stq` / `lp_l2` / `lp_core` 状态解耦与哈希预寄存**：① `lp_ldq` 共享预译码 24b `dcl_idx_oh` / `wbf_idx_oh` 并扁平化 4 口匹配，`lp_ldq_ent` 去重 `rs_ep`/`wbf_ep` 比较，按纯 FF `st_q` 并行展开 `st_d` 并直接布尔化 `is_empty_d`、`is_wb_d`（驱动 `wbp_cls_d`）与 `is_rdy_d`，彻底斩断 `u_cam`/`dcl_req_id`/`ret_pfx` 至 `is_empty_q`/`wbp_cls_q`/`is_rdy_q` 的伪路径；② `lp_stq_ent`/`lp_stq` 预寄存 6b `ppn_h6_q`、6b `va_h6_q`、5b `ppn_h5_q`，`lp_l1b` 预寄存 `pl12_q.{l_ppn_h, l_va_h6, voff_m1}` 使 `lp_cam` 双侧均成 0 门纯 FF；③ `lp_core` `dcl_req_id → l3_paddr_q` 利用 DCache S1→S2 同口映射（SVA 守护）与纯 FF `l2_alive[p]` 消除 24:1 `pipe_st` + 4 路遍历；
> - **`lp_wb` 直接向量 Picker + 直秩口选 + `lr2` 并行直出 + `wbd_busy`（`lp_wb.sv`）**：以定理等价的 `(NBANK+1)` 路并行直接向量选择器（1 路 `24→(1st,2nd)` 作用于 `E = elig0_vec` + `NBANK` 路 `24→1st` 作用于 `E & ~cls[b]`，配 3×8 组并行预选 `dest/de/val/isw/ish/lr` + 末级单级独热 mux）取代 `lt11/lt21/lt12` 与 `w1_if_k`；对 `NWBP=2` 在 `exh_b` 前并行预选 `sec/nob[b]` vs `sc_amo` 载荷并以纯 FF 互斥 `fr_oh[0..2][p]` 直驱 `wb_valid/dest/result/dest_en/isw/ish`（彻底消除 `wp_cnt → sc_port_oh → kind_sc` 串行链）；`lr2` 并行预判 `sec_lr_ok`/`nob_lr_ok` 后直出（跳过 `wp_oh` 与 24:1 `g_wp_mux`）；`rem_ge1/2` 与 `int_rem_ge1/2` 改用纯 FF `wbd_busy[p]` 切断 `l3_paddr_q → s3_fail → wb_dest`；
> - **`lp_wcb` 4 秩并行前缀入队（`lp_wcb.sv`）**：将 4 秩串行 `stopped`/`alloc_v` 循环展开为 2 级 SOP 并行前缀（32,768 组合全枚举 0 差）。
>
> **2026-12-29 `rtl/int-wbank-2p2`（`v4a_2p2_lsu2`：LSU 整数写回 `<= 2W/bank` 共享 FP2 F2I 限流，`INT_WB_LSU_CAP=2, INT_WB_SHARE_F2I=1`）**：
> - `exu_ctrl.sv` / `fp_pipe_unit.sv` / `exu.sv` / `back_top.sv` 镜像 `fpu_due_{now,next}_bank`，导出纯 FF 4-bit `exu_f2i_due_{now,next}_bank`（Port 15 FMISC `LAT=2` 的 F2I 整数写回每 bank 预告，0 或 1）；
> - `lp_core.sv` 在 L3 准入（L2b STLF/WCB 优先于 DCache 命中）镜像 FP `unary_cap2_allow4` 为整数写回施加 `bcap = 2 - f2i_due_next_bank[b]` 限流：L2b 超额转 `L_WBP`，DCache 命中超额置 `wbd_defer` 经 `lp_l3` C3 核验通过后转 `L_WBP`；`lp_l3.sv` 预寄存 4-bit `l3_is_int_q`；
> - `lp_ldq_ent.sv` / `lp_ldq.sv` / `lp_wb.sv` 将预寄存 `wbp_cls` 由 5 类扩展至 **9 互斥类**（`0..3=FP_b0..3, 4..7=INT_b0..3, 8=OTHER(fault/x0)`），合批扩展 Track B 直接向量选择器至 `NBANK=8` 并在 WBP 2-pick 与最低优先级 SC / `lp_amo` 写回（分秩 `sc_ok_r0/r1/r2`）均遵守每 bank 余量 `2 - f2i_due_now_bank[b] - l3_int_b`（附逐拍 SVA 守护 `f2i + wb_int <= 2`）。
> **2026-12-28 `rtl/a1-l1d-utag-v2`（A1-v2：15-bit `utag` + Cycle-3 纯 FF 晚核验 + `va_h6`/Sv39 同义掩码 + C3 Micro-WCB，叠加 Wave 9 `T1–T5 + T8`）**：
> - **保留全部 Wave 9 `T1–T5 + T8`（`rtl/w9-lsu-dtlb-t1t5`）纯 RTL 消墙**：`T1`（`lp_l3` 预寄存 `l3_is_fp/dest/dest_en_q` + `lp_wb` 5 类并行选路）、`T2`（`rs_raw_we` 去 `rs_busy` + `pl2b_*_q` 预寄存 + 并行 `cap=2`）、`T3`（正向 `lsu2mmu_req_is_pf` 取代 DTLB 回环）、`T4`（`lp_rp` 预寄存 rank/oh + `lp_l1` 扁平选路）、`T5`（`lp_ptr` 9 路并行 `cm_oh` + `lp_rp` 纯 FF `alive_w`）、`T8`（`lp_wake` 去 `24:1 ldq_q` mux）；
> - **Cycle 1（`lp_l1.sv` / `lp_l1b.sv`）**：完全摘除 DTLB 与 256-bit `stq_bloom_q`；去掉 `(replay && need_tlb)` 的 `dcblk` 阻塞使 DTLB miss 重放与 DTLB 重查并行启动 VIPT DCache；计算 15-bit `dcache_utag_hash15(VA[38:14], eff_asid)` 随 `pa_known`/`utag_v`/`utag_byp` 发射；
> - **Cycle 2 纯 FF 化（`lp_dtlb_s2` in `lp_l1.sv` / `lp_cam.sv` / `lp_l2.sv` / `lp_rawq.sv`）**：
>   - 5 路物理 DTLB 仅由纯 FF `pl12_q` + `ps12_q` + `pf_xq` 在 `t=0` 驱动，且 **Cycle 2 `lp_cam` / `lp_l2` / `lp_wake` 零 DTLB 依赖**（DTLB 输出仅在 C2→C3 FF D 端锁存进 `pl3_q` / `s3_pend_q` / `lp_ldq` / `lp_stq` / `sta_chk_q` / `lp_rawq`，`tlb_mmu → lsu` 组合热链彻底切断）；
>   - `lp_cam` 对 `!pa_v` 首遍 load 按 6-bit `va_h6 = s3a_ppn_h6(VA[35:12])` 过滤（彻底消除 4K 假别名 `CF_REPLAY`），同时并行收集 `syn_nopa`（1b）+ `syn_ppnh5_mask`（32b，汇总全部更老同 4K 偏移且 `va_h6` 不同的 store 的 `s3a_ppn_h5(PA[35:12])`），在 Cycle 3 用实测 PA 核对保证 Sv39 别名 100% 零漏报；
>   - 4 项 `lp_wcb` 查表整体迁至 Cycle 3（`lp_l3` / `s3_pend`），辅以 1 项 `wcb_drain_prev_q` 守护 C2→C3 WCB 排空竞态；`lp_wcb` 携带 15-bit `utag`/`utag_v`；
> - **Cycle 3 纯 FF 晚核验与零冲刷恢复（`lp_l3.sv` / `lp_core.sv` / `lp_ldq_ent.sv` / `lp_wake.sv`）**：
>   - `lp_l3` 在 Track 1 并行完成 `l3_raw_q → extract_data` 的同时，在 Track 2 由纯 FF 完成晚核验 `s3_fail = dtlb_pf/miss/mmio || wcb_hit || syn_fail || dcl_s3_verify_fail`；
>   - 罕见 `s3_fail` 时当拍抑制 `lp_wb` 写回与 ROB 完成，经既有 `lsu2iss_cancel_valid[p]`（与 C2 `cn_q[p]` 严格互斥，复用 `T1` 预寄存纯 FF `l3_dest_q[p]`，**零修改 `isu`/`exu`/`dispatch`/`rob`/`prf`、零 ROB 冲刷、零 PTW 取消**）精准取消消费者并退入 LDQ 重放（配合 `utag_replayed_q` 反乒乓）；非 L3 路径由 `s3_pend_q[NLD]` 在 Cycle 3 完成 DTLB/WCB/DCache-S3 决断。
>
> **2026-12-28 `rtl/w10-lsu-ptr-wb`（Wave 10 Track 2：strictly 0-cycle 纯 RTL 消灭 Wave 9 Top DC Wall 6 `#01` WNS + Wall 3 `lp_wb`/`lp_wake`/`lp_l3` + Wall 7 `stq/off_q`）**：
> - **Cut 1（`lp_ptr.sv`，消灭 Wall 6 `#01` WNS `dec_rob_idx → tail_tag_q` `+920 ps` 墙）**：
>   - `uncmt_hit_slot = hit_slot & alive_q & ~cmt_q`（掩码纯 FF `alive_q` `[head, tail)`），令 `hit_lt_cnt === 1'b1` 恒成立，彻底删除 `first_set` 之后串行的 `hi_lt_cnt`/`lo_lt_cnt` 6-bit 比较器；
>   - 利用既有 L207 SVA 不变量 `!(mispred && |(hit_slot & cm_go))` 将 `mispred` 完全移出 9-way `g_cm_cand` / `u_tail_fl_mux` / `u_free_fl_mux`（仅 `flush` 走 9:1 独热选择 `keep_tag_k`/`free_fl_k`，彻底移除 9 份 `hi_lt_cmt_k`/`lo_lt_cmt_k` 并把 `dec_rob_idx` 从 9:1 mux 链摘除，末级单级 `use_hit = !flush && mispred && any_hit` 2:1 选路直达 `tail_tag_q`/`stq_free_q`）；
>   - 以显式 8×8 分组平衡树 `first_set_idx64` 替换 64-bit `u_fhi`/`u_flo` `ttg_first_set` + `ttg_onehot_to_idx`；同步强化 `tests/cec/cec_lp_ptr_w8c.sv` 形式等价证明（Bitwuzla UNSAT + FI）。
> - **Cut 2（`lp_ldq_ent.sv` / `lp_ldq.sv` / `lp_l3.sv` / `lp_wb.sv` / `lp_wake.sv` / `lp_core.sv`，消灭 Wall 3 `18/100` `lp_wb`/`lp_wake` → `u_prf`/`u_isu` 墙）**：
>   - `lp_ldq_ent` 预寄存 5-bit 独热零 `wbp_cls_q`（24×5 = 120 FF；`st_d == LS_WBP` 时 `ag_we/new tl_pf/new tl_ma` 恒 0，SVA 守护，零触碰 Wall 1），使 `lp_wb`（`USE_PRE_WBP_CLS=1`）的 `cls_vec[0..4][23:0]` 成为 `t=0` 纯 FF；
>   - `lp_l3`（`USE_PRE_LIVE=1`）在拍 T-1 以 `!wbd_kill` 预门控 `l3_v_q`（SVA 守护 `l3_v_q == (l3_raw_v_q && wb3_st[l3_idx_q])`），使 `wbw_v` 成为 `t=0` 纯 FF（消除拍 T 4×24:1 `wb3_st` 解码链）；
>   - `lp_wb` 全面并行化 `win1` 与 payload：① 与 `win0` 同深并行预计算 5×5 `w1_if_k[k][c]` 及 `w1_dest_if_k[k]` / `w1_de_if_k[k]`，将 `wp_dest[1]`/`wp_dest_en[1]` 压平为与 `wp_dest[0]` 同拍到达的单级 5:1 `win0` 独热 mux；② 在 `g_cls_p2` 的 3×8 局部独热 `goh1/goh2` 上直接并行预选 5 类 `cls_res1/2[c]`（`res/vaddr/func3/raw_off/res_raw`）并提前运行 `extract_data`，末级仅以 5:1/10:1 独热选路输出 `wp_res[0..1]`（不再等 `wp_oh (fo=86)` 后做 24:1 宽 mux）；③ 直出 `wp_wk_dest[NWBP]` / `wp_wk_en[NWBP]`；
>   - `lp_wake`（`USE_PRE_META=1`）直吃 `lp_wb` 提前算好的 `wp_wk_dest` / `wp_wk_en`，彻底跳过 `wp_oh → 24:1 u_wbp_mux`（一举消平全部 10/100 `LSU → ISU wait2/3_q` 路径）。
> - **Cut 3（`lp_stq_ent.sv` / `lp_ldq.sv` / `lp_ldq_ent.sv`，消灭 Wall 7 `2/100` `stq/off_q → u_cam → u_ldq/f_q[result]` 墙）**：
>   - `lp_stq_ent` 新增专用 12-bit 寄存器 `pa_off_q`（锁存 `pa_ovf8 ? 12'hfff : voff6`，SVA 守护 `pa_off_q == (pa_ovf_q ? 12'hfff : off_q)`），`ent_paddr = {pa_hi_q, pa_off_q}` 直接移除 `OR2V1` 门并拆分 `off_q` 扇出（`off_q` 仅服务 `vaddr`，`pa_off_q` 专供 `paddr`/`u_cam`）；
>   - `lp_ldq` / `lp_ldq_ent`（`USE_PRE_L2B_WBP=1`）拆分 1-bit `l2b_wbp` 独立驱动 `res_pre` 的 L2b FP-defer 写回，彻底斩断共享 `l2_dec_e.act` 造成的 `u_cam → l2a_dec → f_q[result]` 伪关键路径。
> **2026-12-27 `rtl/w9-lsu-dtlb-t1t5`（Wave 9 Track 1：LSU + DTLB 六项严格 0 周期纯 RTL 时序消墙 `T1/T2/T3/T4/T5/T8`）**：
> - **`T1`（`lp_l3.sv` / `lp_wb.sv` / `lp_core.sv`，切平 EXP-121 `lp_wb` 61 级 FP WBP 选路）**：`lp_l3` 预寄存 `l3_is_fp_q[4]`、`l3_dest_q[4]`、`l3_dest_en_q[4]`（44 FF，含 `l3_fp_bank_q = l3_dest_q[1:0]`），在 `lp_wb`（`USE_PRE_L3_FP=1`）中以 2 级纯 LUT `rem_ge1/rem_ge2` 取代 `4×24:1 ldq_q` mux + 3b 加减法器，并直接用纯 FF `l3_dest/l3_dest_en` 驱动 L3 写回；将纯 FF `wbp_vec` 按 5 互斥类（`FP_b0..3` + `INT`）在 `t=0` 并行算 `first_2_set`、10+20 路 5-bit 成对比较矩阵 `lt11/lt21` 与每类窄 `dest` 预选，末级由 `rem_ge1/ge2` 经 2–3 级 `win0/win1` 裁决，彻底移除两级串行 `ttg_first_set`（`u_wp0 → u_wp1`）；
> - **`T2`（`lp_ldq_ent.sv` / `lp_core.sv`，切平 EXP-121 `fp_bused` 与 `f_q[result]` 47 级链）**：① `lp_ldq_ent` `rs_raw_we` 去掉 `&& rs_busy`（`rs_busy==0` 时转 `LS_WB3` 直读 `l3_data_q`，绝不复读 `f_q.result`/`res_raw`/`rwait`，立即释放全部 `24×64 = 1,536` 个 `f_q[result]` D 端）；② `lp_core` 旁路预寄存 `pl2b_dest_q[4]`/`pl2b_rob_idx_q[4]`/`pl2b_rob_flag_q[4]`（不改 `lp_l2.sv` 保持 `cec_lp_l2` 100% 不变），并用两级并行 4-bit 一元 `cap=2` 前缀替代 8 步串行 `fp_bused` 累加环；
> - **`T3`（`lp_l1.sv` / `lp_core.sv` / `lsu.sv` / `tlb_mmu.sv` / `tlb_mmu_core.sv` / `back_top.sv`，彻底消除 `lp_l1 ↔ dtlb` `slot_is_pf_q` 58 级回旋镖）**：`lp_l1` 随 `mmu_req_vaddr` 正向输出 5-bit `lsu2mmu_req_is_pf`（`q=0..3` 为 `pf_p_en[q]`，`q=4` 恒 0），删除 `dtlb_walk_next_{v,vpn}` 与 `dtlb_pf_page_{set,vpn}` 4 条回环端口；`tlb_mmu_core`（`FWD_REQ_IS_PF=1`）在 `t=0` 与 64 项 CAM 并行比对 5 口同 VPN 预取标记 `lane_pf_tag`，1 级门生成 `slot_is_pf_d`；
> - **`T4`（`lp_rp.sv` / `lp_l1.sv` / `lp_core.sv`，切平 `lp_l1` 串行 `rp_f[pa_v]` 秩链与 4 步 `pf_p_en` 串行环）**：`lp_rp` 预寄存 `rp_need_q[4]`、`rp_s_rank_q[4]`、`rp_p_rank_q[4]`、`rp_np_rank_q[4]` 与独热 `rp_s_rank_oh_q[4][4]`、`rp_p_rank_oh_q[4][4]`；`lp_l1`（`USE_PRE_RP_RANK=1`）将 `port_r_oh`/`picked` 压平为 4–5 级纯 LUT，将专用 STA 口 `q=4` 的 `mmu_req_{vaddr,idx,st}[4]` 彻底与 `picked[0..3]` 解耦（仅单级 `sa[0].occ` 2:1 mux），并将 `pf_p_en`/`pf_p_va` 的 4 步 `j = j + 1` 串行循环替换为 2 级并行独热秩选；
> - **`T5`（`lp_ptr.sv` / `lp_rp.sv`，切平 `rob → lp_ptr/lp_rp` 44–45 级链）**：① `T5a`：`lp_ptr` 在 `t=0` 与 ROB 并行预计算 `k = 0..8` 全部 9 组 `cmt_tag_k`/`tail_exc_k`/`free_exc_k` 候选，晚到 `cm_store[7:0]` 经 2×4b 独热计数合并 `first_ok` 后以单级 9:1 独热 mux 直出（彻底移出串行 `popcount → min → 7b add/sub → 7b cmp → mux`）；② `T5b`：`lp_rp` 在 `!flush && !mispred` 下用纯 FF `alive_w[srp_stq_q]` 生成 `srp_v_nofl` 驱动 `srp_take_any` 与 `trp_ge_q`（SVA 守护 `alive_fl == alive_w`），彻底切断 `rob_commit_valid → cmt_mask → trp_ge_q`；
> - **`T8`（`lp_wake.sv` / `lp_l3.sv` / `lp_core.sv`，切平 `u_lsu → u_isu` 唤醒接缝）**：`lp_wake`（`USE_PRE_META=1`）对 L2a 直接使用 `pl12` 已寄存的 `spec_preg`/`rob_idx`/`rob_flag`，对 L2b 使用 `lp_core` 预寄存的 `pl2b_dest_q`/`pl2b_rob_*_q`，对 L3 使用 `lp_l3` 预寄存的 `l3_dest_q`/`l3_dest_en_q`，消除 `lp_wake` 内全部 L2a/L2b/L3 `24:1 ldq_q` 多路器。

> **2026-12-26 `rtl/lp-amo`（Candidate 2：1 项 Post-STQ `lp_amo.sv` 引擎 + 独立 1 拍 `amo_alu`，零修改 `dcache/`）**：
> - 新增 `rtl/backend/lsu/lp_amo.sv`（纯 1 项 6 态状态机 `AMO_IDLE / AMO_WAIT / AMO_RD / AMO_RD_WAIT / AMO_COMP / AMO_WB`），在 LSU 内部闭环完成全部 `AMO.RMW`（`amoadd..amomaxu`，`.w`/`.d`）：
>   - **输入**：来自 `dispatch` lane 0 独占分派的 `dis2lsu_amo_rmw`（1b）与 `dis2lsu_amo_op`（5b），与 STQ 尾槽绑定（`amo_stq_q`），期间通过 `amo_stq_mask[SQ]` 屏蔽 `lp_stq_ent` 的常规 `sd_acc`（改由 `lp_amo` 锁存原始 `rs2` 至 `amo_rs2_q`）与 `wbp`（不走常规 STA 完成通道）；支持 `USE_EXT_SIDECAR=1` 并通过 `stq_unpack_va(sq_a.vaddr[40:0], amo_stq_q, sq_nc)` 完整还原 64-bit 规范/非规范 Sv39 虚址；
>   - **异常/对齐检查**：若 `sq[amo_stq_q]` 出现 `pf` 或 `ma`（DTLB 页错或非对齐 `cause=6/15`），直接转 `AMO_WB` 报告 `pf_store`/`ma_store`（零访存、不改内存）；
>   - **RAM vs MMIO 读阶段（`AMO_RD` → `AMO_RD_WAIT`）**：待 `sq.pa_v && amo_rs2_v_q && (head_q == amo_stq_q) && !wcb_any_valid`（保证更老已提交 store 全部排空）后发起读：
>     - 可缓存 RAM：借用空闲 `dcl_req[0]`（通过 `lp_l1.sv` 将 `free_s[0]` 门控为 `!ag[0].occ && !amo_want_dcl0` 避让重放，零修改 `dcache/`），发 `valid=1, tlb_ok=1, replay=1`（不污染 Berti 预取器）、VIPT `va = amo_vaddr_q[38:0]`、`req_id = {epoch, 6'd63}`（`63 >= LQ`，`lp_ldq` 自动忽略），重放等待复现 `replay_wait`/MSHR fill 唤醒；
>     - 非缓存 MMIO：当 AMO 成为 ROB 队首（`rb_head_valid && rb_head_rob_idx == amo_rob_q`）且 `lp_unc` 空闲时借用 `lp_unc`（`lp_unc.sv` 新增 1-bit `is_amo_q`，免疫年轻分支误预测，且不驱动 `lp_ldq` `mm_go`）；
>   - **1 拍独立运算级（`AMO_COMP`）**：纯组合 64-bit `amo_alu(amo_op_q, amo_is_w_q, amo_old_q, amo_rs2_q)` 将 `new_val` 写回 `sq[amo_stq_q].data` 并置 `data_v = 1`（不置 `ev_data`，零修改 STQ 打包偏移以兼容 `core_tb.cpp`；`` `ifdef RVFI `` 下同步送至 `back_rvfi.sv`）；
>   - **写回完成（`AMO_WB`）**：复用 `lp_wb.sv` 最低优先级 `sc_req_live` load WB 槽（与 SC 100% 互斥，带 SVA 断言），返回 `old_val`（`dest_preg == 0` 时 `dest_en = 0` 跳过 PRF 写回）、置 `wb_go_s[amo_stq_q] = 1`（`sq.wbd <= 1`），且**不**清除 `lp_rsv`（与 `function-model` 对齐：`AMO.RMW` 不破坏 LR/SC 预约）；ROB 提交后由常规 `lp_wcb` / `lp_unc` 写回内存，保证异常/异步中断冲刷前绝不修改内存！
>   - **完整 `!SYNTHESIS` SVA**：守护 1 项独占、`!(sc_req_live && amo_wb_v)`、`!(amo_dc_fire && l1b_dcl_req_valid[0])`、`!(amo_mmio_set && (mi_v || st_set))`、冲刷即回 `AMO_IDLE` 且内存零修改；
>   - **12nm 商用工艺真实 DC（4C 标准 `compile_ultra` + DRC，`0.667 ns`，`ULVT=0`，`CHAR_TCL_MISSES=0`）**：`u_core/u_amo`（`lp_amo`）仅占 **`269` FF / `1,241` 标准单元（`~550–600 µm²`）**，`u_core/u_stq` 仅增 **`+13.8 µm²`**（`26,808.95 → 26,822.74 µm²` vs `7cdb0cb`），整块 `lsu` `199,830.61 µm²`、`44,390` FF、CPL `0.77 ns` / WNS `-0.78 ns`（`u_amo`/`amo_wb` 在 Top-100 `timing_max` 与 Top-50 `timing_reg2reg` 中均 **`0` 路径**；顶路径为未改动 `EXP-121` `u_l3 → u_wb/wp_oh → lsu2iss_wake_preg[13]`，较 `7cdb0cb` `s3_lsu_dc` CPL `0.79 ns` 短 `20 ps`）、DRC **`0/0`**；整核 `fm_gate 87/87 + amo_lp_corner`（0 周期差）、`act_gate 174/174`、Linux `26/26`、CEC `36+13`、SBY `12/12` 全通。

> **2026-12-26 `rtl/s3-cam`（S3：LSU 两级部分地址 STQ CAM + 18b 旋转哈希 RAWQ 压缩）**：
> - **`S3a`（`lp_cam.sv`、`lp_l2.sv`、`lp_pkg.sv`、`lp_ldq_ent.sv`）**：将 L2a 64 项 STQ CAM 从全 36-bit PA 比较（3×33b + 15b 字节掩码）重构为两级部分地址过滤：
>   - **Stage 1（L2a `lp_cam`）**：共享计算 64 项 STQ `sq_ppn_h[J] = s3a_ppn_h6(sq[J].paddr[35:12])`（6-bit XOR 折叠，4 口共享）与 load 侧 `l_ppn_h`；`lp_cam` 彻底移除 `paddr[35:12]`（24b PPN×64×4）、`paddr_p1`、`paddr_m1[32:9]` 与 `c1`（因 `en = TLB_HIT && !mmio` 保证 load 自然对齐，SVA 守护），每项仅比对 **15-bit**（`9b VA[11:3] + 6b XOR-PPN`）+ 8b/15b 字节掩码（对未翻译 `!pa_v` store 保持 `9b + l_s1_p && cm` 零漏报）；
>   - **Stage 2（L2b `lp_l2`）**：复用既有 L2b 单候选 `sq[pl2b_o[p].cand].paddr` 做完整 24-bit PPN 校验（`stlf_confirm_pre_l`）；遇到 `CF_REPLAY` 且满足 Stage-1 重撞条件（`alive && !suppress && va_v && pa_v && s1_ovl`）时保守停入 `RC_HOLD`（等待冲突 store 退休唤醒，零 ROB 死锁、零漏转发），非重撞（如 MDP 误等待）仍即时 `L2_RDY`；`lp_l2dec_t` 新增 1-bit `fb_false` 保证 `lp_ldq_ent` 的 Store Sets 置信度反馈位精确一致；
> - **`S3b`（`lp_rawq.sv`、`lp_core.sv`、`lp_pkg.sv`）**：将侧挂 `lp_rawq[64]` 与 `sta_chk_q[NST]` 存储/比对地址由 `36b PA + 2b f3`（`sta_chk_q` 含 `paddr ± 1` 共 105b）压缩为 **18-bit 旋转哈希** `pa_h = {s3b_ppn_h9_rot(PA[35:12]), PA[11:3]}`（chunk 1 左旋 3b、chunk 2 左旋 6b，打破 `2 MiB + 4 KiB` 等幂次步长冲突）+ 预译码 8-bit 字节掩码 `bmask[7:0]`（`vio_smdp[8:0]` 仍复用于 `pa_h[8:0]`）；`sta_chk_d[k].v` 增加 `!tl_s[k].mmio` 门控保证双侧均为自然对齐可缓存访存（数学保证零假阴性）；64×3=192 路 `rel32_ovl_pre_s`（3×33b 比较 + 6b 减法器）精简为单级 `18b EQ + 8b AND-OR`（仅 4 级门，大幅削减 `u_rawq` 面积与关键路径）。

> **2026-12-26 `rtl/fp160-banked`（EXP-121 `4B×2W_sh_2fpu` 共享分 bank 浮点写口流控）**：
> - `lsu.sv` / `lp_core.sv` / `lp_wb.sv` 新增纯 FF 输入 `fpu_due_now_bank[4]` 与 `fpu_due_next_bank[4]`（每 bank `0..2`，来自 `exu` 真实写回 FP 的 FMA/FMISC/I2F/FDIV）；
> - **L3 准入每 bank 浮点写配额（`lp_core.sv`，面向下拍写回，不改动 `lp_l2.sv` 端口以保持 `cec_lp_l2` 100% 证明不变）**：对非故障浮点 load（`!pf && !ma && dest_preg[8]`，写 bank `b = dest_preg[1:0]`），按 `bcap_next[b] = max(0, 2 - fpu_due_next_bank[b])` 以 `L2b (p=0..3) > L2a DCache hit (p=0..3)` 优先级核放进 L3，超额项延后至 `L_WBP`：
>   - L2b 超额延后：`wbd_l2b_ep[p]` 清 0（抑制 L2b 唤醒，并释放口 `p` 供 L2a `PL12_TLB_PF` 或 `rs_dir[p]` 使用），将 `fwd_data[p]` 传入 `lp_ldq` / `lp_ldq_ent` 在 `l2_ok && l2_is_b && l2_dec.act == L2_WBP` 时锁存进 `f_q.result`（`res_raw <= 0`）；
>   - L2a DCache 命中超额延后：置 `rs_busy_eff[p]` 并屏蔽 `wbd_v_eff[p]`，复用既有 `rs_raw_we` + `st3 = LS_WBP` 锁存与 `lp_wake` L1/L2a 推测取消；
> - **WBP 排空每 bank 浮点写配额（`lp_wb.sv`，面向本拍写回）**：L3 寄存项无条件发射并扣减本拍各 bank 余量 `b_rem[b] = max(0, max(0, 2 - fpu_due_now_bank[b]) - l3_cnt[b])`；两级 `ttg_first_set` 从 `wbp_vec` 择优取最多 `NWBP = 2` 项（非故障浮点项受 `b_rem[b]` 门控，第 0 路选出浮点项时实时扣减第 1 路同 bank 资格），与 `trace-model` `LsuPipeWriteback.cpp` 逐拍位精确一致。

> **2026-12-25 `rtl/w8c-lsu-dtlb`（Wave 8 W8-C：LSU + DTLB 五项严格 0 周期纯 RTL 时序削减，覆盖 Wave 7 Top-100 20/100 路径并抵消 PA36 扩宽）**：
> - **`C3a + C3b`（`lp_rawq.sv`、`lp_ms.sv`、`lp_core.sv`、`lp_pkg.sv`）**：`lp_rawq` 在 `t=0` 从纯 FF 预计算 16 组 × 6 路 8-bit 成对年龄比较矩阵 `grp_beaten_by[16][4]`（3 棵 `NST` 树共享，总比较器 `144→96`），晚到 `vio_k_hit` 仅经 2 级门得 4-bit 独热胜者 `win_i` + 4:1 独热 mux 与纯 FF `kill_exist` 门控（去掉 2 级串行 `pick_older`、`s2_kill` `ttg_rob_younger` 与 `s2_q` 17-bit 保持 mux）；`d_raw`/`lo_diff` 符号位外提为 6-bit 比较，`ov32` 直调 `rel32_ovl_pre_s` 去冗余覆盖判定；`lp_sta_chk_t` 预寄存 64-bit 独热 `stq_oh` 供 `lp_ms` 零译码生成 `sc_v`；
> - **`C3c`（`lp_ptr.sv`、`lp_wk.sv`、`lp_ldq.sv`、`lp_ldq_ent.sv`、`lp_wcb.sv`）**：`lp_ptr` 直出 4-bit `ret_pfx_o` 至 `lp_ldq → lp_ldq_ent → lp_wk`（`lp_wk` 用纯 FF `blk_rank == k` 2 级门取代 24 份 64:1 `ev_ret[blk]` mux，并在已证 `(ev_sta & ev_ret)==0` 不变量下将 `b_ret` 彻底解耦出 `o.wbp/rc_set/wt_set/sta_rdy` 及 `lp_mdp/fb_hit_q`）；`lp_wcb` 利用 4 连续队首项 `mod 4` 互异性质重构为 4-bank `16:1` 独热 mux（`head_oh_q` 扇出 `152→12`，mux 面积缩至 1/4）并在 bank 域并行完成 30-bit PA 行比较后再 4:1 旋转 1-bit 命中结果；
> - **`C3d`（`tlb_mmu.sv`、`back_top.sv`、`lsu.sv`、`lp_core.sv`、`lp_l1.sv`、`lp_pkg.sv`、`lp_ldq_ent.sv`、`lp_stq_ent.sv`）**：DTLB 顶层 `tlb_mmu` 直出 1-bit `resp_pa_ovf = dtlb_bare && RV64 && (req_vaddr[63:PA_BITS] != '0)`（不改 `tlb_mmu_core` 端口，零影响 ITLB），经 `lp_tl_t.pa_ovf` 消除 `lp_ldq_ent`×24 与 `lp_stq_ent`×64 共 88 个 36-bit `tl_pa == 32'h7fff_ffff` 比较器与 12-bit 低位 mux（附 SVA 核验全等价）；
> - **`C5b`（`lp_wb.sv`）**：在 `sc_req_idx_q` 预寄存同拍以 `sc_oh_unrot` 预锁存不可变 SC 载荷（`sc_pf_q`/`sc_ma_q`/`sc_dest_en_q`/`sc_dest_q`/`sc_rob_q`/`sc_rob_flag_q`/`sc_vaddr_q`/`sc_paddr_q`），`sc_req_live = sc_req_v_q`（SVA 守护全字段恒等与活跃不变量），彻底移除拍 T 的 123-bit 64:1 `sq[sc_req_idx_q]` mux；
> - **`C3e`（`lp_ptr.sv`）**：将 `stq_free_exc`/`tail_tag_exc` 按 `first_ok = 0/1` 双路并行展开推至末级 2:1 mux，并用 0 加法 `tail_tag_hit`、单级 `base - ix` `stq_free_hit` 及直接标签比较消除 `first_ix` 串行减法器。

> **2026-12-24 `rtl/w7c-prf-exu`（Wave 7 W7-C：Wall #5b RR 级 `lp_ldmeta` 预读 + `lp_wake` 预测器并行索引，0 周期变化）**：
> - `lsu` / `lp_core` / `lp_ldmeta`（`USE_RR_PRE=1`）新增 RR 级纯 FF 输入 `rr_ld_ldq_idx / rob_idx / rob_flag [NLD]`（来自 `u_iss_rr` 口 `6..9`）：提前 1 拍在 RR 级完成 64:1 `meta_q` 读出与 9-bit ROB 号比对，锁存为 `pre_meta_q[NLD]`（`pc/mdp/ss_v/ssid`）与 `pre_match_q[NLD]`（附 SVA 逐拍比对原 64:1 读出恒等）；EX 级 `ag_acc[p] = agl[p].v && pre_match_q[p]`（1 级门）且 `ag_meta[p]` 为纯 FF，彻底移除 EX 级 `u_ldmeta` 64:1 MUX 与 9-bit 比较器；
> - `lp_wake` 新增纯 FF 输入 `ag_pc8[NLD]`，将 256:1 `l1_hit_pred_q` 预测器索引由 `l1[p].pc8` 改为直连 `ag_pc8[p]`（重放路径 `l1[p].replay` 恒短路为 1，0 周期等价），使 `l1_hit_pred_q` 与 `lp_l1` 完全并行。

## 1. 职责

访存单元：4 条 load 流水线、3 个 STA 口、2 个 STD 口（`LSU_SDU_COUNT = 2`）、5 个物理 AGU 口（其中 2 个 load/STA 共用），拆表后的 load 侧（`lp_ldmeta[64]` + `ReplayQueue[24]` + 侧挂 `lp_rawq[64]`）与 64 项 STQ、4×64B 后提交 `Micro-WCB`（`lp_wcb`）。每拍做这些事：

1. 接收分派（`dis2lsu_*`）：load 分配 `lp_ldmeta[64]` 槽（空闲号由 `lsu2dis_ldq_alloc_*` 给出），store 分配 STQ 环形槽（分派使用纯 FF `lsu2dis_stq_tail / _tail_flag / _stq_free`）；
2. 接收 EXU 的 5 路物理 AGU 地址请求（`exe2lsu_agu`）与 2 路 store 数据（`exe2lsu_sdu_req_*`），查 DTLB（`lsu2mmu_*` / `mmu2lsu_*`，含预存 `_mmio` 与 `_paddr ± 1`），在 L2a 对 STQ 与 `lp_wcb` 做部分地址 CAM / 转发查询，向 DCache 发 load 读请求（首次与已翻译重放直接用 `VA[13:3]` VIPT 并行索引）；
3. 处理 DCache 响应、STLF / Micro-WCB 前递确认、停车/唤醒/重放、load 写回（`lsu2exe_wb_valid` 等，首次写回即释放 `ReplayQueue[24]`）与 14 路消费者唤醒（`lsu2iss_wake_*`）；
4. 管理 store 生命周期：STA / STD 到齐后经 `lsu2exe_sta_wb_valid` 向 ROB 报完成；ROB 提交后每拍最多 4 条连续队首已提交 store 原子入队 `lp_wcb[4]` 并经 `wcb_enq_pop` 退休出 STQ；`lp_wcb` 通过 1 个 DCache store 口发出 64B 整行写（512b 数据 + 64b 字节使能）；
5. MMIO（未缓存）load/store 走唯一未缓存单元 `lp_unc`；LR/SC 用预约寄存器 `lsu_lrsc`（接入晚一拍 `rob_bcast_flush` 清除推测 `LR` 保留，接入晚一拍 `rob_bcast_exception` 在任何异常/中断陷入时无条件清除保留，与 `function-model` 对齐关闭 R-7）；
6. 访存相关性推测（固定开）：load 经 Store Sets（`lp_mdp` 512 项）选择性越过未知地址老 store，侧挂 `lp_rawq[64]` 做 1 拍寄存 Post-DTLB 18-bit 旋转哈希 PA + 8-bit 字节掩码违例检查（`S3b`），违例项经 `lsu2exe_vio_req[NST]` 通知 ROB 置位 `flush_self`；
7. 处理晚一拍 `rob_bcast_flush`、本拍 `rob_flush_now`（仅限定同拍提交 store）与 9-bit `{rob_flag, rob_idx}` 误预测循环年龄截断。

模型对应调度单元 `back.lsu`（`RealLsu`），阶段顺序 `comb_outputs → comb_writeback → comb_translate → comb_requests`（另有 `comb_commit_store` 仅供外设模型）。DTLB 在模型里是 `RealLsu::dtlb`，RTL 里是独立模块 `tlb_mmu`（见 [tlb_mmu.md](tlb_mmu.md)）。

## 2. 配置（`ttg_cfg_pkg` / `lp_pkg`，现行默认）

| 名字 | 值 | 含义 |
| --- | --- | --- |
| `XLEN_BITS` | 64 | 数据字宽；物理地址在 LSU 内参数化为 `PA_BITS = 36` 位（64 GiB） |
| `LDQ_SIZE` / `STQ_SIZE` | 64 / 64 | `lp_ldmeta` / STQ 项数（下标宽 6） |
| `LSU_RQ_SIZE` / `LSU_RAWQ_SIZE` | 24 / 64 | 物理 `ReplayQueue[24]`（`LQW = 5`）与侧挂 `RawQueue[64]`（`RAWQW = 6`） |
| `LSU_LDU_COUNT`（`NLD`） | 4 | load 流水线数 = DCache load 口数 = `LSU_LOAD_WB_WIDTH` |
| `LSU_STA_COUNT`（`NST`） | 3 | STA 口数 = STA 写回口数 = `vio_req` 口数 |
| `LSU_SDU_COUNT`（`NSD`） | 2 | STD（store 数据）写口数 |
| `LSU_AGU_COUNT`（`NPH`） / `LSU_AGU_SHARED`（`NM`） | 5 / 2 | 物理 AGU 数 = DTLB 口数；2 个共用口（load 优先） |
| `MAX_LDQ_DISPATCH_WIDTH`（`NDIS`） | 8 | 顶层分派端口宽；内部 `lp_ldmeta` 写口缩为 `NDIS_LD = 6`，`lp_ptr` 缩为 `NDIS_ST = 4` |
| `COMMIT_WIDTH`（`NCM`） | 8 | ROB 每拍提交口数 |
| `NRP` | 4 | load 重放寄存器数 |
| `DCACHE_STORE_PORTS`（`NST_DC`） | 1 | Micro-WCB 发往 DCache 的 64B 整行写口数 |
| `LSU_WCB_ENTRIES`（`NWCB`） / `LSU_WCB_ENQ_W` | 4 / 4 | Micro-WCB 项数、每拍从 STQ 队首原子入队/退休 store 上限（`THRESH = 0`、`DRAIN = 1`、`MAX_ALLOC = 1`、`NO_DUP_LINE = 1`） |
| `NRET` / `EPW` / `RWW` | 4 / 4 / 3 | STQ 每拍退休上限；请求代号宽；重放倒计时宽 |
| `LSU_REPLAY_WAIT_CYCLES`（`memcpu_pkg::replay_wait`） | 4 | MSHR_HIT / MSHR_FULL 等待拍数 |
| `LSU_MDP_BITS` / `LSU_MDP_SSID_BITS` / `LSU_MDP_CONF_BITS` | 9 / 5 / 4 | Store Sets：`ssit_ld`（512×10b）与 `ssit_st`（512×6b），无周期清表 |
| `DCACHE_OFFSET_BITS` / `LINEW` | 6 / `PA_LINE_BITS = 30` | 缓存行 64 B；行号 `paddr[35:6]` |
| `DST_DATA_W` / `DST_STRB_W` | 512 / 64 | DCache 64B 整行 store 数据与字节使能位宽 |
| `NWBP` / `NWK` | 2 / 14 | WBP 并行写回/唤醒带宽；`NWK = 3 * NLD + NWBP` |

**物理 AGU 映射**（`lp_l1`：`NL = 2`、`NM = 2`、`NS = 1`）：口 0、1 专用于 load；口 2、3 共用（load 优先，对应 STA 槽 2、1）；口 4 专用于 STA（STA 槽 0）。对应 [isu.md](isu.md) `IQ_AGU_PORT_BASE = 6..10`。

**ReplayQueue 表项状态**（`lp_ld_st_t`，4 位 9 态）：`LS_EMPTY`（空）、`LS_PIPE`（L1/L2 或重放槽）、`LS_DCW`（已发 DCache 等响应）、`LS_RPW`（停车）、`LS_RDY`（可进重放槽）、`LS_WBP`（结果已备待写回）、`LS_MMW`（MMIO load 等队首）、`LS_MMR`（MMIO 在途）、`LS_WB3`（L3 寄存待下拍写回）。

**停车原因**（`lp_rc_t`）：`RC_TLB`（DTLB 缺失）、`RC_ADDR`（老 store 缺地址）、`RC_HOLD`（部分重叠或未决 SC）、`RC_DATA`（覆盖但缺数据，`rwait` 借存字节偏移）、`RC_DC`（DCache 冲突 / MSHR 命中 / MSHR 满）、`RC_SBUF`（`3'd5`，与 `lp_wcb` 项部分字节或跨行重叠，等待该项收到 `REPLAY_HIT` 或失效）。

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `dis2lsu_alloc_req / _rob_idx / _rob_flag / _stq_mdp [DECODE_WIDTH]`、`dis2lsu_amo_rmw`、`dis2lsu_amo_op [4:0]` | store 分配（下标由 `lsu2dis_stq_tail` 决定）与 lane 0 独占 `AMO.RMW` 启动信息 |
| 入 | `dis2lsu_ldq_alloc_req / _ldq_idx / _rob_idx / _rob_flag / _mdp / _pc [DECODE_WIDTH]` | load 分配（`mdp` 由 `ftq_ibuf` 算好传入） |
| 入 | `exe2lsu_agu [LSU_AGU_COUNT]`（`xc_agu_req_t`） | 5 路共享 AGU 请求（按 `op == UOP_STA` 区分 load/STA） |
| 入 | `exe2lsu_sdu_req_valid / _uop_* [LSU_SDU_COUNT]` | 2 路 STD store 数据 |
| 入 | `rob_commit_valid / _uop_type / _uop_amo_op / _uop_stq_idx [COMMIT_WIDTH]` | ROB 提交（type 6 = store，type 18 且 `amo_op != LR` 算 store） |
| 入 | `rob_bcast_flush`、`rob_flush_now`、`dec_bcast_{mispred, redirect_rob_idx, redirect_rob_flag}` | 晚一拍全局 flush、本拍 flush（仅限同拍提交 store）、误预测与重定向 ROB 号 |
| 入 | `rob_bcast_head_valid / _rob_idx`、`rob_bcast_head_incomplete_valid / _rob_idx` | MMIO load 判最老未完成指令 |
| 入 | `mmu2lsu_resp_valid / _paddr / _paddr_p1 / _paddr_m1 / _mmio / _pa_ovf / _result / _entry_idx [LSU_AGU_COUNT]` | DTLB 同拍组合响应（含预存 `_mmio`、`_paddr ± 1` 与直通越界钳位标志 `_pa_ovf`） |
| 入 | `dcache2lsu_load_resps_valid / _req_id / _data / _replay [LSU_LDU_COUNT]` | DCache load 响应（`req_id[31]==1` 属路由块，LSU 忽略） |
| 入 | `dcache2lsu_store_resps_valid / _req_id / _replay [DCACHE_STORE_PORTS]` | DCache 64B 整行 store 响应（`req_id` 为 WCB 槽号） |
| 入 | `dcache2lsu_mshr_fill / _fill_line`、`dcache2lsu_load_retry_busy`、`store_retry_busy` | MSHR 填充唤醒与各口隐藏重试忙位 |
| 入 | `fpu_due_now_bank[4]`、`fpu_due_next_bank[4]`（各 2-bit） | 来自 `exu` 的纯 FF 本拍 / 下拍各写 bank FPU 浮点写回计数（`0..2`，用于 L3 准入与 WBP 排空配额） |
| 出 | `lsu2dis_stq_tail / _tail_flag / _stq_free [6:0] / _ldq_free [6:0]`、`lsu2dis_ldq_alloc_valid / _idx [DECODE_WIDTH]` | STQ / `lp_ldmeta` 空闲与分配槽视图（纯 FF 输出） |
| 出 | `lsu2rob_committed_store_pending` | `(ccount_q != '0) || wcb_any_valid` |
| 出 | `lsu2iss_wake_valid / _wake_preg [NWK]`、`lsu2iss_cancel_valid / _cancel_preg [NLD]`、`lsu2iss_rq_active [5:0]` | 14 路消费者唤醒、取消及 `ReplayQueue[24]` 占用信用 |
| 出 | `lsu2exe_wb_valid`、`lsu2exe_wb_uop_* [LSU_LOAD_WB_WIDTH]` | load / SC 写回（首次写回即释放 `ReplayQueue`；`is_w` 用于 `flw` NaN-box） |
| 出 | `lsu2exe_vio_req [LSU_STA_COUNT]`（`xc_vio_req_t`） | `lp_rawq[64]` 最老 RAW 违例请求，经 `exu_ctrl_wb_rob` 置 ROB `flush_self` |
| 出 | `lsu2exe_sta_wb_valid`、`lsu2exe_sta_wb_uop_* [LSU_STA_COUNT]` | STA 完成报 ROB |
| 出 | `lsu2dcache_load_ports_valid / _addr / _req_id [30:0] / _replay / _tlb_ok [NLD]` | DCache load 请求（`VA[13:3]` 索引，`_tlb_ok = l_hit && !l_mmio`） |
| 出 | `lsu2dcache_store_ports_valid / _addr / _vcolor / _data [511:0] / _strb [63:0] / _req_id [5:0] [NST_DC]` | Micro-WCB 发往 DCache 的 1 口 64B 整行 store 请求 |
| 出 | `lsu2mmu_req_valid / _vaddr / _entry_idx / _is_store / _is_pf [LSU_AGU_COUNT]` | DTLB 请求（含正向 5-bit `lsu2mmu_req_is_pf` 取代原 `dtlb_walk_next_* / dtlb_pf_page_*` 回环） |
| 出 | `peripheral_req_is_mmio / _wen / _mmio_addr / _mmio_wdata / _mmio_func3` | MMIO 请求 |

## 4. 结构与文件表

```
lsu（平铺端口 ↔ lp_*_t 结构）── lp_core
   ├ lp_ldmeta[64]     Dispatch→AGU 元数据（分派写、L1 AGU 接收即释放）
   ├ L1 / L2 / L3      lp_l1 → lp_l1b (pl12_q) → lp_l2 (lp_cam×4 + WCB 4 路前递 + pl2b_q) → lp_l3
   ├ lp_ldq / lp_rawq  ReplayQueue[24] (lp_ldq_ent×24 + lp_wk×24) + 侧挂 RawQueue[64]
   ├ lp_stq / lp_ptr   STQ[64] (lp_stq_ent×64) + 指针/提交/wcb_enq_pop 原子退休
   ├ lp_drain / lp_wcb 4×64B VIPT 安全 Micro-WCB（6-FF 年龄矩阵、1 口排空）+ MMIO store
   ├ lp_wake / lp_wb   14 路唤醒 + L1 命中预测器；写回仲裁（L3 > WBP 24→2 > 预寄存 SC）
   ├ lp_rp             load 重放槽×4 (24→4) + STA 重放槽×1 (64→1, 预锁存 srp_vaddr_q)
   ├ lp_ms / lp_mdp    Kogge-Stone has_older_unk[63:0] + 512 项 Store Sets
   └ lp_unc / lp_rsv / lp_amo / lp_out   未缓存单元 / LR-SC (lsu_lrsc) / 1 项 Post-STQ AMO 引擎 / 分派·ISU·ROB 视图
```

共 29 个 `.sv` 文件：

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `lsu.sv` | 299 | 顶层端口打包/解包，实例化 `lp_core` |
| `lp_pkg.sv` | 674 | 常量、9 态 `lp_ld_st_t`、`RC_*`、`lp_*_t` 类型（STQ 单项最老非规范 VA 侧表类型 `lp_stq_nc_t` 与 `stq_unpack_va`；`S3a/S3b` 哈希/掩码函数 `s3a_ppn_h6`/`s3b_ppn_h9_rot`/`s3b_rawq_hash18`/`byte_mask8`/`byte_mask15` 与 `fb_false`）及 STLF 函数 |
| `lp_core.sv` | 994 | 子模块互联、Bloom 预查、`sta_chk_d`（`!mmio` 门控 + 18b 哈希 + 8b 掩码）、EXP-121 FP 准入、`wbd_kill` 预门控与 `l2b_wbp` 独立线、MMIO/重放接入、`head_oh_q` 与 `sq_nc` 透传 |
| `lp_ldmeta.sv` | 227 | 64 项 Dispatch→AGU 轻元数据（RR 级预读 `pre_meta_q`、内部 `NDIS_LD=6` 写口、寄存 `meta_free_cnt_q`） |
| `lp_rawq.sv` | 401 | 64 项侧挂 RAW 违例队列（`S3b` 18b 旋转哈希 + 8b 字节掩码、纯 FF `pre_wr_port/oh` 解耦 `cam_unk`、`t=0` 成对年龄矩阵 `64→16\|s2_q\|16→1`） |
| `lp_l1.sv` | 514 | L1 槽形成、自然对齐异常检测、并行重放温度计/独热分配、DTLB 请求/响应 |
| `lp_l1b.sv` | 93 | DCache VIPT 读请求（`VA[13:3]`、`tlb_ok` 推至 D 端 2:1 mux）、`pl12_q` |
| `lp_cam.sv` | 202 | L2a Stage-1 STQ 部分地址 CAM（`S3a` 9b `VA[11:3]` + 6b XOR-PPN 15b 比较 + 8b/15b 字节掩码、`spec_ok` 外提根部 2:1 归并 + 并行最年轻 `raw_unk` 查找） |
| `lp_l2.sv` | 324 | 共享 `sq_ppn_h[64]` + L2a STQ CAM + 4 项 `lp_wcb` 查表 + L2b 寄存完整 24b PPN STLF 确认（`S3a` 别名重撞保守 `RC_HOLD` + `fb_false`） |
| `lp_l3.sv` | 96 | L3 寄存器（预寄存 `l3_is_fp/dest/dest_en_q`；`USE_PRE_LIVE=1` 以 `!wbd_kill` 预门控 `l3_v_q` 使 `wbw_v` 成 `t=0` 纯 FF） |
| `lp_wake.sv` | 310 | 14 路唤醒（L1 256×2b 预测 + L3 + L2b/L2a + WBP `24→2`；`USE_PRE_META=1` 直吃 `lp_wb` 预选 `wp_wk_dest/en` 跳过 24:1 mux） |
| `lp_wk.sv` | 123 | 单个停车 load 唤醒判断（24 实例；2 级 `blk_ret_oh` 外提出 `stlf_confirm_pre_s` 并解耦 `o.res_set`/`fb_hit`） |
| `lp_ldq.sv` | 406 | 24 项 `ReplayQueue` 阵列（3×8 4b 一元温度计 `24→4` 分配 + 非重放 `ag_rq_oh` 旁路、`USE_PRE_L2B_WBP=1` 独立 `l2b_wbp`、`wbp_cls_o` 汇总、DCache 响应匹配、MMIO 选择） |
| `lp_ldq_ent.sv` | 566 | 单个 `ReplayQueue` 表项（预寄存 `is_empty_q`/`is_wb_q`/`is_rdy_q` 及 5b 独热零 `wbp_cls_q`、`l2b_wbp` 解耦 `f_q[result]` 伪关键路径、`fb_new_hit` 使用 `l2_dec.fb_false`、首次 WB 释放、`RC_SBUF` 唤醒） |
| `lp_ms.sv` | 115 | 6 级 Kogge-Stone 前缀或 `has_older_unk[63:0]`、`sta_chk_q.stq_oh` 零译码资格化、转接 `lp_mdp` |
| `lp_mdp.sv` | 232 | 512 项 Store Sets（`ssit_ld` 512×10b + `ssit_st` 512×6b、`6R+4R` 查表、1 拍 `upd_*_q` 流水） |
| `lp_stq.sv` | 203 | STQ 阵列（`s1_stq_oh` 预译码 + `tl_tgt_oh` 优先门控 + 单项扁平并行最老非规范 VA 高位侧表 `nc_q`，净省 `−1,440` FF） |
| `lp_stq_ent.sv` | 364 | 单个 STQ 表项（PA36 + `pa_ovf` + `ma`；独立 12b `pa_off_q` 消除 `OR2V1` 并拆分 `off_q` 扇出；`USE_EXT_SIDECAR=1` 裁剪 `va_ext_q[63:39]`；W4-5 提前算 `en_wbp_*`） |
| `lp_ptr.sv` | 439 | STQ 指针（`NDIS_ST=4`、纯 FF `head_oh_q`、`ret_pfx_o`、`alive_q` 掩码免 `hit_lt_cnt`、8×8 平衡树 `first_set_idx64`、`mispred` 外提 9-way `flush` mux、`wcb_enq_pop` 退休） |
| `lp_rp.sv` | 220 | 重放寄存器（4 load `24→4`、1 STA `64→1` 窄 41b 选路 + `stq_unpack_va` 重建预锁存 `srp_vaddr_q`，标量 `!flush && !mispred` 门控） |
| `lp_out.sv` | 196 | 分派/ISU/ROB 视图（8×8 6b 一元温度计 Kogge-Stone `64→6` 空槽选择；`o_committed_store_pending = (ccount_q != 0) || wcb_any_valid`） |
| `lp_drain.sv` | 72 | 排空封装：`lp_wcb` + MMIO store 发起 |
| `lp_wcb.sv` | 479 | 4×64B 后提交 `Micro-WCB`（PA36 + `2b vcolor` 隔离、4-bank `16:1` 独热 mux、6-FF 年龄矩阵、纯 FF `head_oh_q` 线旋转控制/标签提取、纯 `pcur` 入队、1 口 512b/64b 排空） |
| `lp_wb.sv` | 1236 | 写回仲裁（L3 > EXP-121 分 bank WBP `24→2` 纯 FF `wbp_cls_in` + 5 类并行 `win1` 推测与 `cls_res1/2` 预选 + 直出 `wp_wk_dest/en` > 预锁存 SC/`lp_amo`；`USE_EXT_SIDECAR=1` 收窄 SC/STA 64:1 mux；STA 完成；LR/SC 更新） |
| `lp_unc.sv` | 85 | 唯一未缓存 MMIO 状态机（导出 `unc_valid_q` 与 `unc_is_amo_q`） |
| `lp_amo.sv` | 355 | 1 项 Post-STQ `AMO.RMW` 引擎（6 态 FSM + 64-bit `amo_alu` + `USE_EXT_SIDECAR` `stq_unpack_va` + 借口 `dcl_req[0]` / `lp_unc` / `lp_wb` + SVA） |
| `lp_rsv.sv` | 82 | LR/SC 预约更新仲裁 |
| `lp_pickn.sv` | 23 | 最低 K 位选择基元（内部 `ttg_pick_k`） |
| `lsu_lrsc.sv` | 49 | LR/SC 预约寄存器（PA36、含推测位 `spec_q`） |

公共依赖：`ttg_util_pkg::ttg_rob_younger`、`memcpu_pkg::REPLAY_* / replay_wait`、`tlb_mmu_pkg::RES_*`、`dis_pkg::AMO_LR / AMO_SC`。

## 5. 一拍内数据流与关键微架构机制

### 5.1 load 流水线（L1 → L2a/L2b → L3 → WB / Wake）

- **L1（`lp_l1` / `lp_l1b`）**：AGU 到达时从 `lp_ldmeta[64]` 释放并经 `24→4` 分配 `ReplayQueue[24]` 槽；槽 k 固定对应物理 AGU 口 k；`lp_core` 并行预查 256-bit `stq_bloom_q`（重放绕过）与 `ag_kill`/`rp_kill`；`lp_l1` 接收 DTLB 预存 `mmu_mmio` 与 `paddr ± 1`，无需 32b MMIO 区间比较器；`lp_l1b` 直接以 `VA[13:3]` 发射 DCache 读请求，将晚到的 `dcl_req_tlb_ok` 推至 D 端 2:1 mux 选通 `pl12_q.epoch` 与 `f_q.epoch`；`req_id = {epoch[3:0], 1'b0, rq_idx[4:0]}`。
- **L2a/L2b（`lp_cam` / `lp_l2`）**：L2a 并行执行 64 路 **S3a Stage-1 部分地址 STQ CAM**（共享 6-bit XOR 折叠 `sq_ppn_h[64]`，每口 64 项仅比对 `9b VA[11:3] + 6b XOR-PPN` 共 15b + 8b/15b 字节掩码，去掉 `24b` PPN、`paddr_p1`、`paddr_m1[32:9]` 与 `c1`；6 级 `spec_ok=1` 归约树与最年轻 `raw_unk` 查找并行，末级以 `use_unk = !spec_ok && root1.u` 2:1 归并；`lp_l2` 预计算 `dec_a_nocam` 并于末级按 `cand_v` 单级门控）与 **4 项 `lp_wcb` 查表**（复用 `pl12.paddr_p1[PA_ADJ_W-1:3]` 判跨行）：
  - STQ 命中：转 L2b `pl2b_q` 对单候选 `sq[cand]` 做 Stage-2 完整 36-bit PA（含 24b PPN）STLF 确认（`CF_REPLAY` 且 `alive && !suppress && va_v && pa_v && l2b_s1_ovl` 的 Stage-1 假别名冲突保守停入 `RC_HOLD` 等冲突 store 退休唤醒，零 ROB 死锁、零漏转发，非重撞 MDP 误等待则即时 `LS_RDY`，两者均置 `fb_false=1` 供 Store Sets 置信度反馈；缺地址 → `RC_ADDR`；部分重叠/未决 SC → `RC_HOLD`；缺数据 → `RC_DATA`；全覆盖有数据 → 直接完成）；
  - 无 STQ 命中且 `TLB_HIT && !mmio` 时命中 `lp_wcb`：全覆盖则置 `wcb_fwd = 1, wcb_slot` 打入 `pl2b_q` 并于 L2b 从寄存 `wcb_data_q[wcb_slot]` 提取数据前递完成；部分覆盖或跨行重叠则停入 `RC_SBUF`（`blk = wcb_slot`），待该 WCB 项收到 `REPLAY_HIT`（或非有效）即唤醒重放；
  - DCache 响应（`!req_id[31]` 且 `LS_DCW`、epoch 匹配）：`HIT` 直接完成；`CONFLICT / MSHR_HIT / MSHR_FULL` 停 `RC_DC` 并按 `replay_wait` 倒计时或等 `mshr_fill` 唤醒。
- **L3（`lp_l3`）/ 写回（`lp_wb`）/ 唤醒（`lp_wake`）**：L2 直接完成进 `lp_l3`（`LS_WB3`），下拍写回并释放 `ReplayQueue`。`lp_wb` 优先级为 L3 直发 > WBP（`24→2`，纯 FF `is_wb_q` + 分层 `4×WBGW + 4→1` 独热 mux）> 最低优先级预寄存 SC（`sc_req_v_q`）。`lp_wake` 驱动 `NWK = 14` 路：`[0..3]` L1 推测唤醒（256×2b PC 预测器，训练晚 1 拍寄存）、`[4..7]` L3 直发、`[8..11]` L2b/L2a（**W4-6A**：纯 FF `l2_sw_base[p]` 优先于晚到 `wbd_l2b_ep[p]`，冲突时 `l2b_w` 让路改由下拍 L3 唤醒，且出站 `wk_valid` 移除冗余 `mispred/flush` 门控）、`[12..13]` WBP 直醒。

### 5.2 停车、唤醒、重放与 STQ / Micro-WCB

- **唤醒/重放**：STA/STD 事件经寄存器 `sta_info_q` 晚 1 拍进 `lp_wk`（24 实例）；`lp_rp` 纯 FF 扫描预寄存 `is_rdy_q`，末级 D 端用标量 `(!flush && !mispred)` 门控；STA 重放槽 `srp` 预锁存 `srp_vaddr_q`，`lp_core` 直用 `srp_ok = srp_v_q`、`rp_pipe = rp_v_q`（SVA 守护）。
- **STQ 分配/STA/提交/退休（`lp_stq` / `lp_stq_ent` / `lp_ptr`）**：`lp_stq` 预译码 `s1_stq_oh[k]` + `tl_tgt_oh[j][k]`，`lp_stq_ent` 于 `t=0` 预计算 `en_wbp_*`（**W4-5**）。`lp_ptr` 内部 `NDIS_ST=4`、`commit_tag_q + 0..7` 预取 `wbd_win` 与前缀 AND，`stq_free_d`/`tail_tag_d` 并行拆分 `norm/flush/mispred`（Wave 1 `0-cycle`）；`ret_ok[k] = done_q_vec || wcb_enq_pop`（原子退休）。
- **4×64B 后提交 `Micro-WCB`（`lp_wcb`，Opt-4B）**：每项携带 `2b vcolor = vaddr[13:12]`（同 PA 异色严格不合并、停顿入队直至异色排空收到 `REPLAY_HIT`）；每拍最多 4 条连续队首已提交 store 查纯拍首 `pcur` 状态合并/分配并原子出队 STQ（彻底解耦 `dcache_s2_st → lp_wcb → lp_ptr`）；6-FF `4×4` 反对称年龄矩阵选最老 `WCB_READY` 项发往 1 口 512b/64b DCache store 口。`o_committed_store_pending = (ccount_q != '0) || wcb_any_valid` 保证 `FENCE/FENCE.I/AMO/MMIO` 前完全排空。

### 5.3 访存相关性推测（`lp_rawq[64]` + `lp_mdp`）与 MMIO / LR-SC

- **侧挂 `lp_rawq[64]` + `flush_self`**：`can_spec[p] = !pl12[p].lrsc && (owns_rawq[p] || rawq_free_v[p])`；`lp_rawq` 用纯 FF `pre_wr_port`/`pre_wr_oh` 驱动压缩载荷（**S3b**：18b 旋转哈希 `pa_h = {s3b_ppn_h9_rot(PA[35:12]), PA[11:3]}` + 8b 预译码 `bmask`，违例时 `vio_smdp[8:0]` 复用 `pa_h[8:0]`）与 `spec_lo_tag`（`cam_unk` 解耦为单 bit `next_ent.v` 2 级门控）。load 首次写回即释放 `ReplayQueue[24]`；可缓存 STA（`!tl_s[k].mmio`，SVA 守护双侧自然对齐）命中 DTLB 后打入 `sta_chk_q[NST]`（同步压缩为 `pa_h[17:0] + bmask[7:0]`），次拍纯 FF→FF 做单级 4 门 18b 相等 + 8b 掩码重叠检查。**W8-C + W4-6B**：`t=0` 共享 16×6 成对年龄矩阵 + `64→16 | s2_q[15:0] | 16→1 | vio_req_q`（保持 2 拍送达时延），与 ROB `can_norm_commit` `!(|vio_valid)` 门控配合防竞态。
- **Store Sets（`lp_mdp`）**：`ssit_ld`（512×10b）+ `ssit_st`（512×6b），违例训练（`trn_q[64]`，置信度 `+8`）优先于阻塞反馈（`fb_v_q[24]`，真依赖 `+3` / 误等待 `-1`），写口前插 1 拍 21b 流水 `upd_*_q`。
- **MMIO（`lp_unc`）与 LR/SC（`lp_rsv` / `lsu_lrsc`）**：`lp_unc` 单在途，MMIO load 需 `LS_MMW` 且为 ROB 最老未完成指令且 `snap == head`；`lsu_lrsc` 含 `spec_q`，缺页或年轻于误预测时清预约。
- **冲刷语义**：晚一拍 `rb_flush` 清空 `ReplayQueue`/`lp_rawq` 并保留 STQ 已提交项（`rob_flush_now` 仅限本拍提交 store 置 `suppress + done`）；误预测使用 9-bit `{rob_flag, rob_idx}` 循环年龄截断。

## 6. 时序收敛与关键路径记录（12nm 商用工艺 DC，`0.667 ns`，`RVT+LVT`，`ULVT=0`）

| 阶段 / 模块 | 关键变更 | 实测指标 |
| --- | --- | --- |
| **Opt-4B `lsu`（8C Tier-2c）** | 4×64B `lp_wcb` 替 `lp_wbuf`、DCache Store `3→1`、`srp_vaddr_q` 预锁存、`rp_pipe = rp_v_q` | `198,921.4 µm²` / WNS `−0.7903 ns`（vs 基线 `−0.7944 ns`, `+4.1 ps`）/ reg2reg `−0.78 ns` / DRC `0/0/0`；与 `dcache` 合计净省 `−26,031.9 µm²`（`−5.40%`） |
| **Wave 3D `lsu`（8C Tier-2c）** | `W2+W9b`（预查 Bloom/Kill + `mmu_mmio` + 晚 `tlb_ok` 推 D 端）、`W10A`（`vio_req_q` + ROB 门控）、`W10B`（`is_wb_q` + 分层 WBP mux）、`W10C`（`is_rdy_q` + 标量门控） | `199,062.5 µm²`（`+0.07%`）/ TNS `−23,626.6 ns`（`+708.9 ns`）；`lp_l1+lp_l1b` 独立 4C CPL `0.54 ns` WNS `0.00 ns`、`lp_rawq` `vio_req_q→vio_req` `0.05 ns`、`lp_wb` CPL `0.54 ns` |
| **Wave 4C（W4-5 + W4-6A/B）** | `lp_stq` `s1_stq_oh` + `en_wbp_*` 预计算；`lp_wake` 去出站冗余门控 + `l2_sw_base` 优先；`lp_rawq` `64→16\|s2_q\|16→1` + 组胜者 `kill_exist` | 消除 Store AGU→DTLB→`wbp` 尾段、`wbd_l2b_ep`（`~390 ps`）与 `f_q[epoch]→s3_q` 39 级瓶颈 |
| **Wave 5C（W5-1/2/11 + F6/F15）** | `lp_ldq_ent`/`lp_core` 解耦 `rs_raw_we` 与 `l2_ok`（`LS_PIPE` 门控 `l2_ok && !l2_is_b && f_q.pa_v`）、`wbd_l2a` 直送缺页 VA、`lp_wb` 去死分支；`lp_stq_ent`/`lp_cam` 预选 `pa_hi` + 4×16 分组；Bundle C `F6/F15` 瘦身 | `190,291.7 µm²`（`−4.01%`）/ `42,532` FF（`−2,083`）/ TNS `−13,183.5 ns`（`+367.3 ns`）/ DRC `0/0/0`；`u_cam → f_q[result]` 清零、`l3_data_q → wb` `0.14 ns MET` |
| **S3 Partial-CAM（`rtl/s3-cam`，4C Tier-2c + PT CCS STA）** | `S3a`：`lp_cam` 15b 部分地址（`9b VA[11:3] + 6b XOR-PPN`）+ L2b 24b PPN 复核与 Stage-1 重撞 `RC_HOLD` 保护；`S3b`：`lp_rawq` + `sta_chk_q` 压缩至 18b 旋转哈希 + 8b 字节掩码 | **`174,559.4 µm²`**（vs `w7b_dc_r2` PA32 `194,873.7` **`−20,314.2 µm² / −10.42%`**，comb `−13.61%`，Leaf `−56,797`，DRC **`0/0/0`**）；`u_l2` `28,736.6 → 19,381.7 µm²`（**`−32.55%`**）、`4×u_cam` `18,672.4 → 8,455.0 µm²`（**`−54.72%`**）、`u_rawq` vs `wave7` `29,800.7 → 18,117.4 µm²`（**`−39.20%`**，`−768 FF` vs PA36，`sta_chk_q` `−231 FF`）；PT CCS STA `u_rawq→s2_q` 深度 **`40–41 → 26` 级（`−35%`，21/26 门留 RVT）**，`u_cam→pl2b` 75% RVT 且 `paddr[35:12]` 清零（整模块 `WNS −0.763 ns` 受 `main` `EXP-121` `u_l3→lp_wb` 出站主导） |
| **`rtl/lp-amo`（4C Tier-2c）** | 新增 1 项 Post-STQ `lp_amo`（`269` FF / `1,241` 单元，`~550–600 µm²`），复用空闲 `dcl_req[0]` / `lp_unc` / `lp_wb` SC 口，零修改 `dcache/` | `199,830.6 µm²` / `44,390` FF（含 `PA36+W8-C+EXP-121`；`u_stq` 仅 `+13.8 µm²` vs `7cdb0cb`）/ CPL `0.77 ns`（WNS `−0.78 ns`，0 条 `u_amo` 进 Top-100/Top-50）/ DRC `0/0/0` |
| **Wave 9 Track 1（`rtl/w9-lsu-dtlb-t1t5`，4C 标准 DC `GROUP_PATH REG2REG`）** | `T1`（`lp_l3` 预寄存 `l3_is_fp/dest/dest_en_q` + `lp_wb` 5 类并行 `first_2_set` 与成对索引矩阵）；`T2`（`lp_ldq_ent` `rs_raw_we` 去 `rs_busy` + `lp_core` 预寄存 `pl2b_*_q` 与两级并行 `cap=2` 一元前缀）；`T3`（正向 `lsu2mmu_req_is_pf` 取代回环）；`T4`（`lp_rp` 预寄存 `rp_need/rank/oh_q` + `lp_l1` 扁平 `prank_oh` 与 STA 口解耦 + 并行 `pf_oh`）；`T5`（`lp_ptr` 9 路并行 `cm_oh` 晚选 + `lp_rp` 纯 FF `alive_w` 旁路）；`T8`（`lp_wake` 去 L2a/L2b/L3 `24:1 ldq_q` mux） | **REG2REG WNS `−0.35 → −0.22 ns`（`+130 ps`）**、CPL `0.96 → 0.82 ns`（`−140 ps`）、逻辑深度 **`41 → 33` 级（`−8` 级）**、TNS **`−5,402.20 → −2,922.94 ns`（`−45.9%`）**；**IO（`clk`）WNS `−0.36 → −0.21 ns`（`+150 ps`）**、CPL `0.95 → 0.77 ns`（`−180 ps`）、深度 **`46 → 33` 级（`−13` 级）**、TNS **`−2,592.81 → −1,211.69 ns`（`−53.3%`）**；`lsu2exe_wb_uop_*` `0.95 → 0.79 ns`（`−160 ps`）、`lsu2iss_wake_*` `0.91 → 0.73 ns`（`−180 ps`）、`lsu2mmu_req_vaddr` `0.73 → 0.70 ns`；面积 `177,984.1 → 180,774.2 µm²`（`+1.57%`）、FF `41,955 → 42,103`（`+148`）、DRC **`0/0`**、`VER-721=0` |
| **A1-v2（`rtl/a1-l1d-utag-v2`，4C `compile_ultra` + DRC）** | 15-bit `utag` + C2 DTLB 纯 FF 仅打入 C3 FF + `lp_cam` `va_h6`/32b `syn_ppnh5_mask` + `lp_wcb` 移至 C3 + `lp_l3`/`s3_pend_q` 预寄存 `idx_oh` 与原始 WCB `res_raw=1` + 扁平独热 `c3_act`/去 `p3_disp_kill`/纯 FF `st_q` 分区 + C3 `lsu2iss_cancel_valid`（叠加 Wave 9 `T1–T5 + T8`） | **`197,493.0 µm²`** / WNS **`−0.31 ns`**（REG2REG `−0.31 ns`, IN2REG `−0.31 ns` 同 `lsu_base` 顶路径 `dec_bcast_redirect_rob_idx → meta_free_cnt_q`, REG2OUT `−0.31 ns`；较 v1 `−0.47 ns` **`+160 ps`**，较初版 v2 `−0.49 ns` **`+180 ps`**）/ TNS **`−5,372.8 ns`**（较 v1 `−51.4%`）/ DRC **`0/0`**；`dcache2lsu_load_resps_data → FF` **`0.33 ns`（`+0.27 ns` MET）**、`lsu2iss_cancel_*` **`0.55 ns`（`+0.01 ns` MET）**、`mmu2lsu_resp_* → outputs` 仅直通 `dtlb2dc_ok`（`0.33 ns` MET） |
| **Wave 10 Track 2（`rtl/w10-lsu-ptr-wb`，4C 标准 DC `GROUP_PATH REG2REG` A/B vs `eee98e6`）** | Cut 1：`lp_ptr` `alive_q` 掩码删 `hit_lt_cnt` + `mispred` 移出 9-way `flush` mux + 8×8 平衡树 `first_set_idx64`；Cut 2：`lp_ldq_ent` 预寄存 `wbp_cls_q`、`lp_l3` `!wbd_kill` 预门控 `l3_v_q`、`lp_wb` 5 类并行 `win1` 推测与 `cls_res1/2` 预选、`lp_wake` 直吃 `wp_wk_dest/en`；Cut 3：`lp_stq_ent` 独立 `pa_off_q` 去 `OR2V1` 拆 `off_q` 扇出 + `lp_ldq`/`lp_ldq_ent` 拆分 `l2b_wbp` 斩断 `f_q[result]` 伪关键路径 | **IO（`clk`）WNS `−0.21 → −0.13 ns`（`+80 ps`）**、CPL `0.80 → 0.69 ns`（`−110 ps`）、深度 **`41 → 35` 级（`−6` 级）**、IO TNS `−1,228.99 → −1,009.75 ns`（`−17.8%`）；**REG2REG TNS `−3,898.44 → −3,246.06 ns`（`−652.4 ns / −16.7%`）**（WNS `−0.22 → −0.23 ns`，顶路径移至内部 `wbp_cls_q→u_rsvm`）；**总 TNS `−4,198.86 → −3,432.15 ns`（`−18.3%`）**；定点路径：`dec_rob → u_ptr/tail_tag_q` **`0.82 → 0.71 ns`（`−110 ps`）**、`dec_rob → u_ptr/stq_free_q` **`0.81 → 0.74 ns`（`−70 ps`）**、`wb_uop_result` **`0.80 → 0.71 ns`（`−90 ps`）**、`wb_uop_dest_preg` **`0.77 → 0.71 ns`（`−60 ps`）**、`wb_uop_dest_en` **`0.75 → 0.71 ns`（`−40 ps`）**、`wake_preg[13]` **`0.74 → 0.66 ns`（`−80 ps`）**、`wake_valid[13]` **`0.73 → 0.65 ns`（`−80 ps`）**，Top-50 REG2REG 中 `f_q[result]` **`18 → 3`**；面积 `180,582.0 → 186,317.1 µm²`（`+3.18%`，`u_l2 −502.7`、`u_wake −107.2`）、FF `42,103 → 42,903`（`+800`）、DRC **`0/0`**、`VER-721=0` |

（`lsu_char.tcl` 残留的 W3a 前 `lsu2mmu_req_vaddr` `1.00 ns` 外延随 `back_top` 集成时与 `tlb_mmu` W3a 同步消除。）

## 7. 与模型的差异和已知注意点

- **有意差异**：无 DCache 响应看门狗（模型默认 `LSU_PIPE_NOWD=1`）；无 TMA/性能统计及 `MsData` 陈旧值旁路（RTL 传真数据）；`comb_commit_store` 仅在模型中；`mdp` PC 哈希由 `ftq_ibuf` 算好传入。
- **易误判但与模型一致**：违例检查包含 `LS_RPW` 停车 load；全局 flush 晚一拍而 store 提交限定用 `rob_flush_now`；重放槽/口分配看 AGU 占用 `raw` 而非接受结果；L2 停车 load 下拍才由 `lp_wk` 唤醒；`lp_wake` 同拍 `l2_sw_base` 冲突时 `l2b_w` 让路并由下拍 L3 唤醒。
- **代码小瑕疵记录（未改）**：`lp_l1.sv` 文件头注释仍提及旧压缩描述（实为槽 k = AGU 口 k）；`lp_dis_st_t.func3` / `lp_dis_ld_t.wait_b` 端口初值置 0 后被 STA / `lp_ms` 覆盖；`lp_mdp.sv` 单训练口。

## 8. 验证

- **模块级随机对拍 + 故障注入**：`tests/s3_lsu_cam_eq/`（`S3a` `lp_cam`/`lp_l2` 100k + `S3b` `lp_rawq` 40k × sim/`-DSYNTHESIS` 零假阴性与别名停顿证明 + 3/3 FI）、`tests/w8c_lsu_eq/`（C3d 4 项定向 + 50k×2 拍全覆盖 C3a/C3b/C3c/C3e/C5b + 5/5 FI）、`tests/w7b_lsu_cam_eq/`（`lp_cam` 40 dir+100k、`lp_out` 2590 dir+100k、`lp_l2` 100k × sim/`-DSYNTHESIS` + 4/4 FI）、`tests/w5c_lsu_eq/`（`D1–D4` + 30k×2 + 4/4 FI）、`tests/lp_wcb_eq/`（PA36 参数化 200k×2 拍 + 3/3 FI）、`tests/lp_l2_eq/`（100,064×2 拍 + 3/3 FI）、`tests/w3d_lsu_exu_eq/`（100k×2 拍 + 4/4 FI）、`tests/lsu_w2_walls_eq/`（`lp_cam`/`lp_rawq`/`lp_stq` 各 200k 拍 + FI）、`tests/lp_ptr_0cyc_eq/`（200k 拍 + FI）。
- **定向别名与哈希冲突测试**：`programs/directed/lsu_s3_alias.S`（`.bin`）：构造同 `VA[11:3]` + 同 6b XOR-PPN 假别名遮挡老真命中、Micro-WCB 满压 + `RC_HOLD` 死锁压力、未知地址老 store 被假别名遮挡、刻意 `s3b_ppn_h9_rot` 冲突与同 8B 错位字节验证（单程序触发 97 次 S3a 假别名 / 83 次隐藏老真命中 / 96 次 `RC_HOLD` / 2 次 S3b 哈希冲突重放，FM 1,941 条指令 0 错，与 `tm-s3-cam` 2,625 拍 0 差）。
- **形式化验证（CEC + SBY）**：`scripts/cec_check.sh --all`（33/33 证明 + 10/10 FI 全过）+ 新增 `tests/cec/cec_lp_rawq_w8c.sv` / `tests/cec/cec_lp_ptr_w8c.sv`（Bitwuzla `assume_ok=sat, trigger=unsat` + 2/2 FI `sat`）；Tier-F1 SymbiYosys `tests/formal_pilot/sby/run_sby_suite.sh` 11/11 PASS（含更新后的 `lp_wk_w7b2_prove` 无界证明 `ret_pfx` 与 `C5b` SC 不可变性及 `lp_wcb_prove`）。
- **整核门禁**：`scripts/lint.sh`（42 目录 + `lint_chip` + `lint_soc`）0 告警；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `scripts/fm_gate.sh` **88/88 PASS**（与 `tm-s3-cam` 88/88 逐程序 0 周期差，与 `main` 原 87 测 0 周期差，含 `directed/lsu_s3_alias.bin`、`directed/memspec_*`、`memspec_storeset`、`lsu_wbp_stlf`）；SPEC06-INT GCC15+Zicond 446/446 仅 **`−0.04%`**（`18.00 → 17.99 SPEC/GHz`，0 失败/0 死锁/0 假阴性）。
- **SVA（`sva/sva_lsu.sv`，`SOC_SVA=1`）**：bind 至 `lp_core`，检查 `count_q <= SQ`、`ccount_q <= count_q`、空闲计数上界、`o_committed_store_pending == ((ccount_q != 0) || wcb_any_valid)`、STQ 连续提交与 `pre_wr_oh` 独热等不变量。
- **定位工具**：`tb/core/core_tb.cpp` 支持 `SOC_TB_LSUEVT=1` 打印逐拍边界事件，对齐模型 `LSU_PIPE_EVT`。

## 9. 参数速查

`LDQ_SIZE`、`STQ_SIZE`、`LSU_RQ_SIZE`、`LSU_RAWQ_SIZE`、`LSU_LDU_COUNT`、`LSU_STA_COUNT`、`LSU_SDU_COUNT`、`LSU_AGU_COUNT`、`LSU_AGU_SHARED`、`LSU_WCB_ENTRIES`、`LSU_WCB_ENQ_W`、`DCACHE_STORE_PORTS`、`LSU_MDP_BITS`、`LSU_MDP_SSID_BITS`、`LSU_MDP_CONF_BITS`、`LSU_REPLAY_WAIT_CYCLES`（均由 `trace-model/include/config.h` 经 `make cfg` 生成到 `ttg_cfg_pkg.sv`）；`NRP`、`NRET`、`NWBP`、`NWK`（`lp_pkg.sv`）。原 `LP_CUT = 262143`、`LP_L2 = 1915`、`LSU_PIPE`、`MS`、`LP_STAEV_REG` 已于 EXP-069 及后续清理中全部删除并固定为现行行为。

## 10. 变更记录

- **2026-12-28（`rtl/a1-l1d-utag-v2`，A1-v2：15-bit `utag` + Cycle-3 纯 FF 晚核验，叠加 Wave 9 `T1–T5 + T8`）**：① 升级 `utag` 至 15-bit（`dcache_utag_hash15`）；② Cycle 1 移除 `(replay && need_tlb)` `dcblk` 恢复 DTLB miss 重放并行发起 VIPT 读；③ Cycle 2 `lp_cam`/`lp_l2`/`lp_wake` 彻底脱钩 DTLB，`lp_cam` 对 `!pa_v` 首遍 load 按 6b `va_h6` 过滤并收集 `syn_nopa` + 32b `syn_ppnh5_mask` 保证 Sv39 别名零漏报；④ 4 项 `lp_wcb` 查表整体迁至 Cycle 3 并新增 1 项 `wcb_drain_prev_q` 守护 C2→C3 排空竞态；⑤ `lp_l3` 新增 Cycle-3 纯 FF 晚核验（`s3_fail` 抑制写回并触发 Cycle-3 `lsu2iss_cancel_valid[p]`，零冲刷/零修改 `isu`/`exu`/`dispatch`/`rob`/`prf`）及 `s3_pend_q[NLD]` 非 L3 完结通道，并完成 `lsu_v2_opt` 时序收敛（`lp_l3`/`s3_pend_q` 预寄存独热 `idx_oh` 与 C2 DTLB 影子、WCB 存原始 64b `res_raw=1` 延后至 `lp_wb` 提取、扁平 1 级独热 `c3_act`、去 `p3_disp_kill`、`lp_ldq_ent` 纯 FF `st_q` 分区、`lp_stq_ent` 纯 FF `trp_v=trp_q`）。**验证与 12nm DC**：SPEC 962/962 **`+0.64% / +0.59% / +0.73%`** vs Wave 9 `main`；`lint` 0 告警/`0 VER-721`、`a1_utag_eq` 5/5+5/5 FI、`SBY` 12/12（含更新 `lsu_lrsc_formal.sv` `pf_ld_any`/`pf_st_any`）、`CEC` 36/36+13/13 FI、`fm_gate` **92/92（0 周期差）**、`act_gate` **174/174**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS**（含 `lp_core` `pf_ld_rsv`/`pf_st_rsv` 屏蔽误预测错误路径清 LR/SC 预约）；4C 12nm DC（`0.667 ns`, `ULVT=0`, `0/0` DRC）：`197,493.0 µm²` / WNS **`−0.31 ns`**（`+160 ps` vs v1, `+180 ps` vs 初版 v2）/ TNS `−5,372.8 ns`（`−51.4%` vs v1）/ `lsu2iss_cancel_*` `0.55 ns` MET。
- **2026-12-28（`rtl/w10-memsys-ptw-a3b-a7`，仅 `` `ifndef SYNTHESIS `` 仿真断言加固）**：`lp_ptr.sv` 将 4 条纯 FF 环不变式断言（`head_oh_q` / `stq_free_q` / `alive_q` / `cmt_q`）收拢至单一同步 `always_ff @(posedge clk)` 并直读本地 `*_q` 寄存器（零综合网表变更、零功能变化），规避 Verilator 5.052 `--threads 8` 下 `assert property` 读取跨模块别名线 `ccount_w`/`count_w` 时的 MTask 竞态误报。
- **2026-12-28（`rtl/w10-lsu-ptr-wb`，Wave 10 Track 2 严格 0 周期纯 RTL 消墙：Wall 6 `lp_ptr` + Wall 3 `lp_wb`/`lp_wake`/`lp_l3` + Wall 7 `stq/off_q`）**：
  - **Cut 1（`lp_ptr.sv`，Wall 6 `#01` WNS）**：① `uncmt_hit_slot = hit_slot & alive_q & ~cmt_q` 掩码纯 FF `[head, tail)` 区间，彻底删除 `first_set` 后串行 6-bit `hi_lt_cnt`/`lo_lt_cnt`；② 利用既有 SVA 不变量 `!(mispred && |(hit_slot & cm_go))` 将 `mispred` 完全移出 9-way `g_cm_cand`/`u_tail_fl_mux`/`u_free_fl_mux`（仅 `flush` 走 9:1 独热，末级单级 `use_hit = !flush && mispred && any_hit` 2:1 选路，将 `dec_rob_idx` 彻底摘出 9:1 mux 链）；③ 以显式 8×8 平衡树 `first_set_idx64` 替换 64-bit `u_fhi`/`u_flo`；同步强化 `tests/cec/cec_lp_ptr_w8c.sv` 独立参考模型。
  - **Cut 2（`lp_ldq_ent.sv` / `lp_ldq.sv` / `lp_l3.sv` / `lp_wb.sv` / `lp_wake.sv` / `lp_core.sv`，Wall 3 `18/100`）**：① `lp_ldq_ent` 预寄存 5-bit 独热零 `wbp_cls_q`（120 FF，SVA 守护 `st_d == LS_WBP` 时 `ag_we/new tl_pf/new tl_ma` 恒 0，零触碰 Wall 1 DTLB），`lp_wb`（`USE_PRE_WBP_CLS=1`）`cls_vec` 成为 `t=0` 纯 FF；② `lp_l3`（`USE_PRE_LIVE=1`）以 `!wbd_kill` 预门控 `l3_v_q` 使 `wbw_v` 成 `t=0` 纯 FF（SVA 守护）；③ `lp_wb` 在 `g_cls_p2` 的 3×8 局部独热上并行预选 5 类 `cls_res1/2[c]` 并前置 `extract_data`，并行推测 `w1_if_k[5][5]` / `w1_dest_if_k[5]` / `w1_de_if_k[5]` 压平 `wp_dest[1]` 至与 `wp_dest[0]` 同深，直出 `wp_wk_dest[NWBP]` / `wp_wk_en[NWBP]`；④ `lp_wake`（`USE_PRE_META=1`）直吃 `wp_wk_dest/en` 跳过 24:1 `u_wbp_mux`（SVA 守护）。
  - **Cut 3（`lp_stq_ent.sv` / `lp_ldq.sv` / `lp_ldq_ent.sv`，Wall 7 `2/100`）**：① `lp_stq_ent` 新增专用 12-bit `pa_off_q` 锁存 `pa_ovf ? 12'hfff : off_q`（SVA 守护），消除 `OR2V1` 并拆分 `off_q`/`pa_off_q` 扇出（综合自动删去冗余 `pa_ovf_q`）；② `lp_ldq`/`lp_ldq_ent`（`USE_PRE_L2B_WBP=1`）拆分 1-bit `l2b_wbp` 独立驱动 L2b FP-defer `res_pre`，斩断 `u_cam → l2a_dec → f_q[result]` 伪关键路径。
  - **全量验证**：`doc_lint=0`、`lint.sh`（42 目录 + `lint_chip` + `lint_soc`）0 告警；`tests/w9_lsu_dtlb_eq`（100k+50k × sim/`-DSYNTHESIS` + 4/4 FI）、`tests/w8c_lsu_eq`（50k×2 + C3d 4/4）、`tests/s3_lsu_cam_eq`（100k+40k × sim/`-DSYNTHESIS` + 3/3 FI）全 PASS；`cec_lp_ptr_w8c` Bitwuzla `assume_ok=sat, trigger=unsat` + 2/2 FI `sat`，`cec_check.sh --all` **36/36 PROVED + 13/13 FI (49/49 PASS)**，Tier-F1 SBY **12/12 PASS**；8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（`cycles different from ref_cycles.txt: 0`）**；12nm 商用工艺 4C DC A/B vs `eee98e6`（`0.667 ns`, `ULVT=0`, `0/0` DRC, `0 VER-721`）：IO WNS `−0.21 → −0.13 ns`（**`+80 ps`**，深度 `41 → 35` 级，IO TNS `−17.8%`）、REG2REG TNS `−3,898.44 → −3,246.06 ns`（**`−16.7%`**）、总 TNS `−4,198.86 → −3,432.15 ns`（**`−18.3%`**）；`dec_rob → u_ptr/tail_tag_q` **`0.82 → 0.71 ns`（`−110 ps`）**、`dec_rob → stq_free_q` **`−70 ps`**、`wb_result` **`−90 ps`**、`wb_dest_preg` **`−60 ps`**、`wake_preg[13]` **`−80 ps`**、`wake_valid[13]` **`−80 ps`**；面积 `180,582.0 → 186,317.1 µm²`（`+3.18%`，`+800` FF）。
- **2026-12-27（`rtl/w9-lsu-dtlb-t1t5`，Wave 9 Track 1 严格 0 周期 P0 时序清理 `T1–T5 + T8`）**：
  - `T1`（`lp_l3.sv` / `lp_wb.sv`）：`lp_l3` 预寄存 `l3_is_fp_q` / `l3_dest_q` / `l3_dest_en_q`（+44 FF），`lp_wb`（`USE_PRE_L3_FP=1`）用 2 门 LUT `rem_ge1/rem_ge2` 取代 `4×24:1 ldq_q` mux + 3b 加法器，并用 5 类并行 `first_2_set`（`FP_b0..3` + `INT`）+ 成对 5b 索引比较矩阵 + 窄类 `dest` 预选取代两级串行 `ttg_first_set`。
  - `T2`（`lp_ldq_ent.sv` / `lp_core.sv`）：`lp_ldq_ent` `rs_raw_we` 去掉 `&& rs_busy`（SVA 守护）；`lp_core` 预寄存 72-FF `pl2b_{dest,rob_idx,rob_flag}_q`（`lp_l2.sv` 零改动保 `cec_lp_l2`）并以两级并行 `cap=2` 一元前缀 `unary_cap2_allow4` + `rem2_ge1/ge2` 取代 8 步串行 `fp_bused` 循环。
  - `T3`（`lp_l1.sv` / `lp_core.sv` / `lsu.sv`）：正向发送 5-bit `lsu2mmu_req_is_pf` 至 `tlb_mmu`，彻底删除 `dtlb_walk_next_{v,vpn}` 与 `dtlb_pf_page_{set,vpn}` 组合回环。
  - `T4`（`lp_rp.sv` / `lp_l1.sv` / `lp_core.sv`）：`lp_rp` 预寄存 `rp_need_q` + `rp_{s,p,np}_rank_q` + 独热 `rp_{s,p}_rank_oh_q`（SVA 守护）；`lp_l1`（`USE_PRE_RP_RANK=1`）以 4 输入 LUT `prank_oh` 压平 `port_r_oh/picked`、彻底解耦专用 STA 口 `q=4` 并以 2 门并行 `pf_oh` 取代串行 `pf_p_en` 计数链。
  - `T5`（`lp_ptr.sv` / `lp_rp.sv`）：`T5a` 在 `lp_ptr` 并行预计算 9 路（`k=0..8`）`cmt_tag_k/tail_exc_k/free_exc_k` 并经 2×4b 独热计数 `cm_oh` + 9:1 独热 mux 晚选；`T5b` 在 `lp_rp` 用纯 FF `alive_w[srp_stq_q]` 生成 `srp_v_nofl` 供 `srp_take_any` 与 `trp_ge_q`（SVA 守护 `(!flush && !mispred) |-> (alive_fl == alive_w)`）。
  - `T8`（`lp_wake.sv` / `lp_l3.sv` / `lp_core.sv`）：`lp_wake`（`USE_PRE_META=1`）改用纯 FF `pl12.{spec_preg,rob_idx,rob_flag}`、`pl2b_{dest,rob_idx,rob_flag}_q` 与 `l3_{dest,dest_en}_q`，消除 L2a/L2b/L3 全部 `24:1 ldq_q` mux（SVA 守护）。
  - **全量验证**：`doc_lint=0`、`lint.sh`（42 目录 + `lint_chip` + `lint_soc`）0 告警；`tests/w9_lsu_dtlb_eq`（100k T1/T2 + 50k T3/T4 闭环，sim/`-DSYNTHESIS` + 4/4 FI）、`w8c_lsu_eq`（50k×2）、`s3_lsu_cam_eq`、`tlb_mmu_dtlb_livelock`（5/5）全 PASS；`cec_check.sh --all` + `cec_lp_ptr_w8c`（Bitwuzla `assume_ok=sat, trigger=unsat`）+ `SBY` 12/12 PASS；8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（0 周期差，含 `amo_lp_corner`/`lsu_s3_alias`/`s6a_wide_stress`）**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS（0 周期/PMU 差）**；12nm 商用工艺 4C DC A/B（`0.667 ns`, `ULVT=0`, `0/0` DRC, `0 VER-721`）：`lsu` REG2REG WNS `−0.35 → −0.22 ns`（**`+130 ps`**）、深度 `41 → 33` 级、TNS **`−45.9%`**，IO WNS `−0.36 → −0.21 ns`（**`+150 ps`**）、深度 `46 → 33` 级、TNS **`−53.3%`**，`lsu2exe_wb_uop_*` **`−160 ps`**、`lsu2iss_wake_*` **`−180 ps`**，面积 `+1.57%`（`+148` FF）。
- **2026-12-26（`rtl/lp-amo`，Candidate 2 Post-STQ `lp_amo` 引擎）**：新增 `lp_amo.sv`（1 项 6 态 FSM + 独立 1 拍 `amo_alu` + `USE_EXT_SIDECAR=1` `stq_unpack_va` 兼容 S5b Sv39 裁剪 + `!SYNTHESIS` SVA），经 `lsu.sv` / `lp_core.sv` / `lp_l1.sv` / `lp_stq.sv` / `lp_stq_ent.sv` / `lp_unc.sv` / `lp_wb.sv` 闭环实现 RAM+MMIO `AMO.RMW`（复用空闲 `dcl_req[0]` 与 `lp_unc`、复用 `lp_wb` 最低优先级 SC 写回口、不破坏 `lp_rsv`、零改动 `dcache/`）。
- **2026-12-26（`rtl/s3-cam`，S3 LSU 两级部分地址 STQ CAM + 18b 旋转哈希 RAWQ 压缩）**：`lp_pkg`/`lp_cam`/`lp_l2`/`lp_ldq_ent` 实现 `S3a`（共享 6b XOR-PPN `sq_ppn_h[64]`，`lp_cam` 缩减为 `9b VA[11:3] + 6b XOR-PPN` 共 15b + 8b/15b 字节掩码并移除 `24b` PPN/`paddr_p1`/`c1`；L2b 复核完整 24b PPN，Stage-1 假别名重撞保守停入 `RC_HOLD` 防 ROB 死锁与隐藏老真命中漏转发，非重撞 MDP 误等待仍即时 `L2_RDY`，`fb_false` 对齐 Store Sets 反馈）；`lp_pkg`/`lp_core`/`lp_rawq` 实现 `S3b`（`lp_rawq[64]` 与 `sta_chk_q[NST]` 压缩为 18b 旋转哈希 `{s3b_ppn_h9_rot(PA[35:12]), PA[11:3]}` + 8b 预译码字节掩码，`sta_chk_d.v` 增 `!tl_s.mmio` 门控 + 自然对齐 SVA 保障零假阴性）。验证：SPEC06-INT GCC15+Zicond 446/446 **`−0.04%`**（`18.00 → 17.99`，S3a 假别名 `0.0047%` / S3b RAWQ 误报 `0.00010%` / 0 失败 / 0 死锁 / 0 假阴性）；`lint.sh` 0 告警；`tests/s3_lsu_cam_eq` 100k+40k + 3/3 FI PASS；`fm_gate` **88/88 PASS**（含 `directed/lsu_s3_alias.bin`，与 `exp/s3-cam` 0 周期差、与 `main` 87/87 0 周期差）；4C 12nm Tier-2c DC（`ULVT=0`，`CHAR_TCL_MISSES=0`）：`lsu` **`174,559.4 µm²`**（vs `w7b_dc_r2` PA32 `−20,314.2 µm² / −10.42%`，DRC **`0/0/0`**），`u_l2` `−32.55%`（`4×u_cam` `−54.72%`），`u_rawq` vs `wave7` `−39.20%`（`−768 FF` vs PA36，PT CCS STA 逻辑深度 `40–41 → 26` 级）。
- **2026-12-26（`rtl/zfa-zihpm`，RVA23 `Zfa` + `Zfhmin` 标量浮点扩展，零 CMO）**：`lp_wb.sv`、`lp_core.sv`、`lsu.sv` 与既有 `wb_isw` 并行新增 1-bit/口 `wb_ish` / `lsu2exe_wb_uop_is_h`（`func3[1:0] == 2'd1`，零额外寄存器、零关键路径增量），供 `exu_ctrl_wb_prf` 与 `prf` 完成 `flh` 的 16-bit NaN-boxing；`flh`/`fsh` 复用既有 2-byte 自然对齐检查（`va[0]`）、STLF/WCB 前递与 2-byte 写选通逻辑。
- **2026-12-26（`rtl/s5-mbff-va`，严格 0 周期 Sv39 STQ 规范 VA 位宽裁剪）**：在保持 `$bits(lp_stq_t)` 外部位宽完全不变（兼容 `core_tb.cpp` 及全部 `tests/*_eq`）的前提下，通过 `USE_EXT_SIDECAR=1`（独立模块默认 `0`）为 64 项 STQ 实现无损 Sv39 规范 VA 压缩：① `lp_stq_ent.sv` 裁剪 `64×25b` `va_ext_q[63:39]`（`−1,600` FF），仅增 2b `va_nc_q`/`va_hi_nz_q`（`+128` FF）编码在 `vaddr[40:39]`（`vaddr[63:41]` 恒 `0`），完整保留 Sv39 非规范检测与 Bare 模式 `va[63:39]!=0` 标志；② `lp_stq.sv` 新增 1 项扁平并行 4 路最老胜出非规范高位侧表 `nc_q`（`+32` FF；因任何非规范 store 在 Sv39 与 PA36-Bare 模式下到达 ROB 队头必触发异常，仅保留最老非规范项即严格保证提交头部 64-bit `mtval`/`stval` 100% 架构无损，净省 **`−1,440` FF**，附 SVA 逐拍比对全部规范项及最老非规范项 64-bit 恒等）；③ `lp_rp.sv` 与 `lp_wb.sv` 分别将 STA 重放 `u_trp_va` 64:1 mux、SC 预锁存 `u_sc_mux` 64:1 mux 及 3 路 STA 写回 `g_sta_va` 64:1 mux 由 64b 收窄至 41b/47b，仅在 5 个读出口各做一次单比较器 `stq_unpack_va` 还原 64-bit 地址（零 `lp_stq_ent` 侧面积反弹）。**实测验证**：`doc_lint=0`、`lint=0`、`w8c_lsu_eq` 2/2 PASS、`fm_gate` **87/87 PASS（0 周期差，含 `sv39_edge`/`sv39_pa36`/`sv39_priv_itlb`/`priv_csr_trap`）**；12nm 商用工艺 4C 标准 `compile_ultra` A/B（`0.667 ns`, `ULVT=0`, DRC 均 `0/0`）：`lp_stq` `12,992 → 11,552` FF（`−1,440`, `−11.08%`）、面积 **`27,652.44 → 26,613.36 µm²`（`−1,039.08 µm²`, `−3.76%`）**、WNS `0.00 ns MET`、功耗 `64.56 → 58.99 mW`（`−8.63%`）；`lp_wb` 面积 **`14,743.04 → 12,670.63 µm²`（`−2,072.41 µm²`, `−14.06%`）**、WNS `−0.51 → −0.50 ns`（`+10 ps`）、功耗 `7.17 → 6.49 mW`（`−9.42%`）；`lp_rp` 面积 **`6,829.14 → 6,467.09 µm²`（`−362.05 µm²`, `−5.30%`）**、WNS `−0.02 → −0.01 ns`（`+10 ps`）、TNS `−8.77 → −1.93 ns`（`−78.0%`）、功耗 `6.73 → 6.49 mW`（`−3.52%`）；三模块合计直测净省 **`−3,473.54 µm²`**。
- **2026-12-26（`rtl/fp160-banked`，EXP-121 `4B×2W_sh_2fpu`）**：`lsu.sv`/`lp_core.sv`/`lp_ldq.sv`/`lp_ldq_ent.sv`/`lp_wb.sv` 接入纯 FF `fpu_due_{now,next}_bank[4]`，在 `lp_core.sv` 实现 L2b 优先于 L2a DCache 命中的 L3 每 bank 浮点写配额准入（保持 `lp_l2.sv` 端口不变以兼容 `cec_lp_l2`，超额 L2b 将 `fwd_data` 锁入 `lp_ldq_ent` `f_q.result` 并抑制 L2b 唤醒，超额 L2a 复用 `rs_raw_we` 与 L1/L2a 取消路径）与 `lp_wb.sv` 两级 bank 感知 `ttg_first_set` WBP 排空仲裁（`cec_lp_wb_sta_picker.sv` 同步接入零默认端口）。
- **2026-12-25（`rtl/w8c-lsu-dtlb`，Wave 8 W8-C，严格 0 周期纯 RTL）**：`C3a+C3b`（`lp_rawq` `t=0` 4 项成对年龄矩阵 + 纯 FF `kill_exist` + `rel32_ovl_pre_s`；`lp_sta_chk_t.stq_oh` 预译码）、`C3c`（`lp_ptr` 直出 4-bit `ret_pfx_o` + `lp_wk` 2 级门 `blk_ret_oh` 且 `b_ret` 解耦 `wbp/rc/wt/fb_hit`；`lp_wcb` 4-bank `16:1` 独热 mux 与 bank 域比较）、`C3d`（`tlb_mmu` `resp_pa_ovf` 消除 88 个 36-bit 比较器）、`C5b`（`lp_wb` 预锁存不可变 SC 载荷 + `sc_req_live = sc_req_v_q`）、`C3e`（`lp_ptr` `first_ok=0/1` 并行展开 + 去 `first_ix` 串行减法器）。验证：`w8c_lsu_eq`（50k×2 + 5/5 FI）、`lp_wcb_eq`（PA36 200k×2 + 3/3 FI）、`w7b_lsu_cam_eq`（100k×2 + 4/4 FI）、`cec_lp_rawq_w8c` & `cec_lp_ptr_w8c`（`unsat` + 2/2 FI `sat`）、`cec_check.sh --all` 43/43、Tier-F1 SBY 11/11、`doc_lint=0`、`lint=0`、`fm_gate` **85/85 PASS（`cycle_diffs=0`）**；12nm 商用工艺 Tier 1（Yosys + PrimeTime CCS STA，`clk=0.667 ns`，`RVT+LVT`，`mode=none`）A/B vs PA36 `08793d7`：`lsu` Total Area `275,687.6 → 264,590.5 µm²`（**`-4.03%`**，Leaf `-52,346`），reg2reg TNS `-14,357.1 → -12,842.5 ns`（**`-10.55%`**），reg2reg WNS `-0.92 → -0.91 ns`；子模块 `lp_rawq` Area `-18.2%` / CPL `1.22 → 1.16 ns`（`-60 ps`）/ reg2reg TNS `-25.8%`，`lp_wcb` Area `-5.3%`，`lp_wb` Area `-7.6%`，`lp_ldq_ent` Area `-4.0%`，`lp_stq_ent` Area `-2.5%`（注：Tier 2a DC `compile_ultra` 因集群外部作业占满 DesignWare 许可连续返回 `SEC-50` 暂待空闲复测）。
- **2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）**：`lp_pkg` / `lsu` / `lp_core` / `lp_l1` / `lp_l1b` / `lp_l2` / `lp_cam` / `lp_ldq` / `lp_ldq_ent` / `lp_rawq` / `lp_stq` / `lp_stq_ent` / `lp_wcb` / `lp_wk` / `lp_ms` / `lp_unc` / `lp_rsv` / `lsu_lrsc` 全面参数化至 `PA_BITS = 36`、`PA_ADJ_W = 33`、`LINEW = 30`（`PA[35:6]`）；`lp_ldq_ent` / `lp_stq_ent` / `lp_rawq` / `lp_wcb` / `lsu_lrsc` 全部地址路径、STLF/RAW 违例比较与 MMIO 边界断言统一使用 `PA_BITS`（零硬编码 `32`）。
- **2026-12-25（`rtl/isa-tier1`，ISA Tier-1 合规加固）**：新增轻量 Load/Store/AMO 地址非对齐异常检测（`cause=4/6`，对齐 OpenSBI trap-and-emulate 与 Spike）：`lp_l1.sv` 在 AGU 到达侧对 `vaddr[2:0]` 与 `func3[1:0]` 做 3 门自然对齐检查（`lh/sh`: `va[0]`、`lw/flw/sw/fsw/lr.w/sc.w/amo*.w`: `|va[1:0]`、`ld/fld/sd/fsd/lr.d/sc.d/amo*.d`: `|va[2:0]`），非对齐时门控 DTLB 请求并复用现有 `PL12_TLB_PF` / `wbp` 故障完成路径（零 DTLB/DCache/MMIO 副作用）；`lp_ldq_ent` / `lp_stq_ent` 各增 1-bit `ma` 标志（`lp_stq_t` 放于高位 MSB，不改变 `core_tb.cpp` 低位解包偏移），经 `lp_wb` / `lp_core` / `lsu` 新增 `lsu2exe_wb_uop_misalign_load` / `lsu2exe_wb_uop_misalign_store` / `lsu2exe_sta_wb_uop_misalign_store` 输出送往 EXU→ROB→CSR。
- **2026-12-24（`rtl/w7b-lsu-cam`，Wave 7 W7-B + W7-B2）**：严格 0 周期突破 Wave 6 `core_tile` DC `u_lsu` 全部内部关键墙：① `lp_cam` 利用代数恒等式将晚到的 `spec_ok`（`lp_rawq/can_spec`）外提至根部（`use_unk = !spec_ok && root1.u` + 并行最年轻 `raw_unk` 查找），`lp_l2` 预计算 `dec_a_nocam` 末级单级门控 `cand_v`；② `lp_out` 将 `64→6` 替换为 8×8 6b 一元温度计 3 级 Kogge-Stone 前缀树 + 组内并行局部 3b 索引；③ `W7-B2` 斩断新暴露的 `1.10 ns` reg2reg 双顶路径：`lp_ptr` 预寄存 64b 独热 `head_oh_q` 供 `lp_wcb` 零译码线旋转提取控制/标签及 `ev_ret` 2 级生成，`lp_wk` 将晚到 `ev_ret` 外提出 `stlf_confirm_pre_s` 并彻底解耦 `o.res_set`/`f_q.result`（SVA 守护 `(ev_sta_w & ev_ret) == '0`），`lp_ldq_ent`/`lp_ldq` 预寄存 `is_empty_q` 并以 3×8 4b 一元温度计 `24→4` 选择器 + 非重放 `ag_rq_oh` 直连旁路取代 `u_rq_free` 5 级二进制加法树与 `l1.ldq` 5b 比较器回环。验证：`lp_wcb_eq` 200k×2 + `w7b_lsu_cam_eq` 100k×2 + 4/4 FI PASS、`doc_lint=0`、`lint=0`、`fm_gate` 82/82 PASS（0 周期差）；Wave 6 `lsu_char` Tier-2c DC TNS `−15,775.96 → −12,325.72 ns`（**`+3,450.2 ns` / `-21.9%`**）、Area `194,873.7 µm²`、DRC `1/1/1`，`pl12_q[rawq_idx]→u_cam→u_ldq`、`u_out→lsu2dis_ldq_alloc_idx`、`head_tag_q→u_wcb→f_q[result]` 与 `st_q→u_rq_free→f_q[result]` 在 Top-20 全部清零。
- **2026-12-21（`rtl/w6a-lsu`，Wave 6A）**：严格 0 周期突破 Wave 5 `core_tile` DC `1.10 ns` 墙：① `lp_wb` 将 `u_st_hi`/`u_st_lo`（两路 64→4 Sklansky 3b 饱和加法树 + `st_hi_cnt`/`lo_k` 合并 + `U5345` fanout-75 + 64:1 `u_stamux`）替换为 16×8 一元温度计编码（4b `(>=1,>=2,>=3,>=4)`）4 级 Kogge-Stone 前缀树 + 组内并行 8:1 预 mux，并拆分 `sta_ctrl`（`rob_idx`/`rob_flag`/`pf`）与 `sta_vaddr` 选择扇出；② `lp_l1` 将 `ag[0].occ -> mmu_req_vaddr` 路径上的 3b 波纹加法与 `5×5×4` `tbl_port_oh` 查表替换为纯 FF 预计算的 `s_rank_r`/`p_rank_r` + 1-2 级 `s_ge`/`p_ge`/`prank` 直接比较；③ `lp_ldq_ent` 将 `tl_s` 优先级 mux 改为扁平独热 AND-OR 并把 `tl_pf` 解耦出 `ag_we`/`vaddr6` 以直连 `f_q.result` D 端 2:1 mux（消除 `INV4` 扇出拥塞与多级选择）。
- **2026-12-21（`rtl/wave5-1ghz`，Wave 5C + `152ebd8`）**：`W5-1/1b`（`rs_raw_we` 与 `l2_ok` 解耦、`LS_PIPE` 分支门控 `l2_ok && !l2_is_b && f_q.pa_v` 修复 `s20` `!pa_v` 覆写、`wbd_l2a` 直取 `pl12_q`）、`W5-2/2b`（`lp_wb` 去死分支、`l3_data_q` 直存缺页 VA）、`W5-11`（`lp_stq_ent` 预选 `pa_hi`、`lp_cam` 4×16 分组去冗余比较）与 Bundle C `F6/F15` 瘦身（`lp_ldq_ent` `vaddr[63:39]` 暂存 `f_q.result`、`lp_stq_ent`/`lp_rawq`/`lp_l2` 压缩，端口重命名 `pl2b_o`）；`lsu` Tier-2c `190,291.7 µm²`（`−4.01%` / `−2,083 FF`）、TNS `+367.3 ns`、DRC `0/0/0`，`fm_gate` 78/78 0 差、Linux 26/26 全等。
- **2026-12-19（`rtl/w4c-lsu-pf`，Wave 4C）**：W4-5（`lp_stq` `s1_stq_oh` 预译码 + `lp_stq_ent` `en_wbp_*` 提前计算，0 周期）；W4-6A（`lp_wake` 出站去冗余门控 + `l2_sw_base` 优先脱离 `wbd_l2b_ep`）；W4-6B（`lp_rawq` `64→16|s2_q|16→1` + 组胜者 `kill_exist`，0 周期）。
- **2026-12-18（`rtl/w3d-lsu-exu-timing`，Wave 3D）**：W2+W9b（Bloom/Kill 预查 + DTLB 预存 `mmu_mmio` + 晚 `tlb_ok` 推 D 端）、W10A（`lp_rawq` `vio_req_q` + ROB 提交门控）、W10B（`is_wb_q` + 分层 WBP mux）、W10C（`is_rdy_q` + `lp_rp` 标量门控）；8C `lsu` Tier-2c TNS `+708.9 ns`，`fm_gate` 78/78 0 周期差。
- **2026-12-18（`rtl/lsu-micro-wcb`，Opt-4B）**：新增 `lp_wcb.sv`（4×64B VIPT `2b vcolor` 安全、6-FF 年龄矩阵、纯 `pcur` 入队、L2b 前递 + `RC_SBUF`、1 口 512b/64b 写）替换 `lp_wbuf.sv`；`lp_ptr` 原子退休 `wcb_enq_pop`；`lp_rp` 预锁存 `srp_vaddr_q`、`lp_core` 直用 `srp_ok/rp_pipe`；`lsu` 面积 `198,921.4 µm²` / WNS `−0.7903 ns`（与 `dcache` 合计净省 `−26,031.9 µm²`）；SPEC06 386 `+0.54%` / SPEC17 124 `+0.18%`。
- **2026-12-16（`rtl/w2-lsu-walls` & `rtl/wave1-0cyc`）**：`lp_cam` 去 `lp_ovl`/`lp_ffs_p` 改预译码字节掩码 + 6 级归约树；`lp_rawq` `cam_unk` 解耦；`lp_ptr` 纯 FF 预取 `wbd_win` + 并行 `stq_free_d`。
- **2026-12-13（`rtl/dis-0cyc`，`OPT-D1`）**：`lp_stq_ent.trp_v` 去 `!al_v` 斩断 `LSU ↔ Dispatch` 顶路径；`lp_ldmeta` 缩 `NDIS_LD=6`、`lp_ptr` 缩 `NDIS_ST=4` 并寄存 `meta_free_cnt_q` / `stq_free_q` / `tail_tag_q`。
- **2026-12-10（`rtl/lsu-split`）**：LDQ 拆为 `lp_ldmeta[64]` + `ReplayQueue[24]` + 侧挂 `lp_rawq[64]` + ROB `flush_self`（面积 −18.54%、WNS −0.51 → −0.32 ns）。
- **2026-12-01..12-14（Store Sets / VIPT / Wave 2-3）**：EXP-077 落地 512 项 Store Sets + `sta_chk_q` 32b PA 检查（SPEC06 `+3.22%`）；EXP-081/082 切平 `lp_unc`/`lp_mdp`/`lp_cam`/`lp_ptr`/`lp_wb`；`rtl/l1d-vipt-rtl` 解耦 `DTLB → dcache_s1`（`VA[13:3]`、`tlb_ok`、`vcolor`）。
- **更早（2026-11）**：`rtl/rob-ptr-bpu` 9-bit `rob_ptr` 冲刷（删 `br_mask`）；EXP-063/064/065（`stq_cam` 移至 L2a + L2b 拆拍 + `stq_bloom_q`）；EXP-072 真 5 物理 AGU + `NWK=14` L1 推测唤醒 + `NWBP=2` WBP；删旧 LSU 30 个 `lsu_*` 文件与 `LP_CUT`/`LP_L2` 开关。详见 git 历史。
