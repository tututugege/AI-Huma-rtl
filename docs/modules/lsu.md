---
module: lsu
area: backend
rtl: rtl/backend/lsu
model: trace-model back-end/Lsu/RealLsuPipe.cpp、LsuPipeOutputs.cpp、LsuPipeWriteback.cpp、LsuPipeTranslate.cpp、LsuPipeRequests.cpp、LsuPipeInternal.h、include/RealLsu.h、include/RealLsuPipe.h（调度单元 `back.lsu`，类 `RealLsu`，阶段 `comb_outputs / comb_writeback / comb_translate / comb_requests / comb_commit_store`）
status: Opt-4B Micro-WCB 整核已验证（`lint`/`lint_chip`/`lint_soc` 0，`lp_wcb_eq` 200k×2 拍 + 3/3 故障注入 PASS，`lp_l2_eq` 100k×2 拍 + 3/3 故障注入 PASS，`l1d_vipt_eq` 6/6×2 + 3/3 故障注入 PASS，`SOC_FM=1 SOC_SVA=1` `fm_gate` 78/78 PASS 0 周期差，`soc_gate` 11/11 PASS，Linux 26/26 窗 145.6M 指令 PT/UP 100% 全等，SPEC06 386 点 `+0.54%` / SPEC17 124 点 `+0.18%`）
depth: 12nm PDK 正式 Tier-2c DC（`ssg_v0p72_-40c_ccs`, `RVT+LVT`, `8C compile_ultra` 含 DRC, `0.667ns`, `ULVT=0`, `TEST1=0/RME=0`, `CHAR_TCL_MISSES=0`）：`lsu` BASE `197,683.1 µm²` / WNS `−0.7944 ns` / reg2reg `−0.78 ns` / TNS `−23,908` / DRC `0/0/0` → NEW **`198,921.4 µm²`（`+1,238.3 µm²` / `+0.63%`）/ WNS `−0.7903 ns`（`+4.1 ps` 零回退）/ reg2reg `−0.78 ns`（`0.00 ns`）/ TNS `−24,335` / DRC `0/0/0` / Top-100 含 `0/100` `lp_wcb` 路径（6 条 `dcache2lsu_store_resps_replay -> lp_ldq_ent` 唤醒路径均快于 BASE WNS `-0.7944 ns`）**；与 `dcache`（`−27,270.2 µm²`, `−2` SRAM 宏, WNS `−0.8199 → −0.7384 ns`）合计净面积 **`−26,031.9 µm²`（`−5.40%`）**
---

# lsu 设计文档

> **Wave 5C 时序消墙与 Bundle C 载荷瘦身（`rtl/w5c-lsu-walls` — `W5-1` + `W5-2` + `W5-11` + `F6/F15`，100% 0 周期等价）**：
> - **`W5-1` + `W5-1b`（`lp_ldq_ent.sv` + `lp_core.sv`，全核 #1 墙 56/121 endpoints）**：将 `f_q.result` 与 `f_q.res_raw` 的写使能从 `l2_ok`（64 项 `lp_cam` 输出）彻底解耦，改为纯局部判定 `rs_raw_we = rs_v && rs_hit && rs_busy && !f_q.pf && (f_q.epoch == rs_ep) && ((st_q == LS_DCW) || (st1 == LS_PIPE))`（`f_q.rwait` 保留 `park_a` 优先级，`rs_raw` 经单级 2:1 mux 直达 `f_q.result/D`；`!f_q.pf` 守护 `F6` 缺页 64b VA）；并在 `lp_core` 直接由寄存态 `pl12_q.v && (pl12_q.tlb == PL12_TLB_PF) && !wbd_l2b_ep` 生成 `wbd_l2a`（切断 DC 共享枚举位造成的 `lp_cam -> dec_a[1] -> rs_busy -> f_q[result]` 隐性泄漏；附 SVA 守卫与 `l2a_dec` 严格等价）。
> - **`W5-2` + `W5-2b`（`lp_wb.sv` + `lp_core.sv`，拼接 PT #1 墙 `-0.737 ns`）**：删除 `l3_res[p]` 中死分支 `extract_data` / `ldq_res` / `raw_off` 24:1 mux，并在 `lp_core` 的 `wbd_l2a`（`PL12_TLB_PF`）分支直接将 `ldq_q[pl12_q[p].ldq].result`（64b 缺页 VA）送入 `l3_data_q`，使 `lp_wb` 直接以纯 FF `l3_res[p] = wbd_data[p]` 配合扁平 OR-of-ANDs `wp_sc_res[p]` 在末级单级 2:1 `wbd_v[p]` 选通直驱 `wb_result[p]`（附 SVA `wbd_v && !wbd_hasdata |-> l3_ent.pf && (wbd_data == l3_ent.vaddr)`、`l3_ent.pf |-> !wbd_hasdata` 与 `$onehot0`）。
> - **`W5-11`（`lp_stq_ent.sv` + `lp_cam.sv`）**：`lp_stq_ent` 按 `tl_tgt` 预选 20-bit `tl_pa_hi_mux`（及 12-bit `tl_pa_lo_mux` 供 `pa_ovf8`），令晚到 `any_tl_hit` 仅作 `pa_hi_q/D` 前单级 2:1 mux；`lp_cam` 将 64 项比较器按 4×16 分组均衡 `pl12_q[paddr]` 扇出，并复用共享 `sq[j].paddr[11:0] == sq[j].vaddr[11:0]` 消除 64 份冗余 `byte_mask15` 与重复 `[11:3]` 比较器（附 `lp_l2` SVA 守卫 `voff == paddr[11:0]`）。
> - **Bundle C `F6 + F15`（`lp_stq_ent.sv` / `lp_ldq_ent.sv` / `lp_rawq.sv` / `lp_l2.sv`，保持外部结构接口与 `core_tb.cpp` 偏移不变，内部理论瘦身 `−2,368 FFs`）**：`lp_ldq_ent` 丢弃 `vaddr[63:39]`（`ag_we` 时将原始 `ag_s.vaddr[63:39]` 暂存于空闲的 `f_q.result[63:39]`，在 `!f_q.pa_v || f_q.pf` 期间无损重构 `ent_vaddr`，彻底修复 `sv39_edge.bin` 中 DTLB 因 `fence`/`cancel` 抑制后的延迟缺页 `mtval` 符号扩展；附 SVA `!f_q.pa_v |-> (!rs_raw_we && !mm_go && !ew.res_set)`），并合并共享 `off_q[11:0]`、`pa_hi_q[31:12]` + 1b `pa_ovf_q`（精确保留 BARE 模式 `va_hi_nz` 钳位 `32'h7fff_ffff, mmio=1`；24×36b = `−864 FFs`）；`lp_stq_ent` 合并共享 `off_q[11:0]`、`pa_hi_q[31:12]` + 1b `pa_ovf_q` 并丢弃死位 `func3[2]`（64×12b = `−768 FFs`；因 `lp_stq_ent` 无 `core_bare` 信号且 `tlb_mmu_core` 在 `fence`/`cancel` 拍返回 `tl_s_miss=1`，保留 `va_ext_q[24:0]` 确保延迟缺页与 BARE `va_hi_nz` stores 100% 无损且移除 `data_q` 上的晚到 `tl_pf` mux，剩余 `−1,600 FFs` 留待 `F9` 或传入 `core_bare`）；`lp_rawq` 丢弃死位 `func3[2]` 并在 `vio==1` 时将 `vio_smdp[8:0]` 覆写至 `paddr[8:0]`（64×10b = `−640 FFs`）；`lp_l2` 去掉 `pl2b_int_q.voff`（端口重命名为 `pl2b_o`，4×12b = `−48 FFs`，并使 `pl12_q.voff` 4×12b = `−48 FFs` 在综合中被无负载消除）。
> - **实测验证与 12nm PDK Tier 2c DC（`w5c_lsu_dc_r3/lsu`，`ssg_v0p72_-40c_ccs`, `RVT+LVT`, `8C compile_ultra`, `ULVT=0`, `lsu_char_clean.tcl` 移除 10 条 `_BAR` 完整语句, `CHAR_TCL_MISSES=0`, `rc=0`）**：
>   - **面积与 FF（vs `w4c_lsu_dc/lsu`）**：总面积 `198,249.12 →` **`190,291.68 µm²`（`−7,957.44 µm²` / `−4.01%`）**；Combinational `157,965.35 → 152,687.52 µm²`（`−3.34%`）；Noncombinational `40,283.78 → 37,604.17 µm²`（`−6.65%`）；实存 FF **`44,615 → 42,532`（`−2,083 FFs` / `−4.67%`）**；`Buf/Inv` `79,120 → 70,985`（`−10.28%`）；子模块：`u_l2` `−14.58%`（`u_cam×4` `24,465.78 → 18,381.53 µm²`，`−24.87%`）、`u_wb` `11,446.95 → 8,562.78 µm²`（`−25.20%`）、`u_stq` `−6.38%`、`u_rp` `−4.77%`。
>   - **时序与 DRC**：`TNS −13,550.76 →` **`−13,183.45`（`+367.31 ns`）**；违例路径 `45,485 → 43,357`；**DRC `0/0/0`**；Hold `0.00`；`w4c` 顶路径 `exe2lsu_agu → lsu2mmu_req_vaddr`（`−0.61 ns`）与 `r2r` 顶路径 `pl12_q[paddr] → u_cam → f_q[result]`（`−0.50 ns`）**全部清零**（`probe: u_cam → f_q[result]/D = No paths`）；**`l3_data_q/CK → lsu2exe_wb_uop_result = 0.126–0.156 ns`（`MET +0.167..+0.170 ns`）**，跨口 `l3_idx_q[0] → wb_result[3]` 降至 `0.718 ns`（`−0.372 ns`）；当前 `WNS −0.69 ns` 仅由外部 `input_delay=0.92 ns` 的 `dcache2lsu_load_resps_data[0][29] → f_q[result][29]`（内部 `0.38 ns`，含 DC 插入的两级 `INV0P5_90S9T20R` 约 `0.18 ns`）主导。
>   - **后续跟进**：① `r2r` 残余顶路径（42 条，`−0.50 ns`）为 `u_ptr/head_tag_q → u_wcb → ev_ret → lp_wk → f_q[result]`（`lp_wk.sv` 不在本轨道所有权内：`b_ret==1` 恒走 `CF_REPLAY`，解耦 `b_ret` 可继续消墙）；② 与 `w5b_be_dc/prf_v2/prf.ddc` 的整核 `Tier 2b --pt-only` 拼接因基线 `core_tile.ddc` 中 `back_top` 仍引用旧边界反相端口 `dcache2lsu_store_retry_busy[0]_BAR` 未能直接 `link`，留待 post-W5 `back_top` 重综合后统一验证（组合估算：`l3_data_q 0.14 ns + prf_v2 lsu_byp 0.46 ns ≈ 0.60 ns` vs `0.667 ns`）。
>   - **门禁**：`doc_lint` 0 错误、`lint`（42 dirs + `lint_chip` + `lint_soc` 含 `-DSYNTHESIS`）0 警告/0 错误、`w5c_lsu_eq`（`D1–D4` + 30k×2 + 4/4 FI）PASS、`w4c_lsu_eq`（50k×2 无 `pf` data 掩码 + 3/3 FI）PASS、`lp_l2_eq`（100,064×2 + 3/3 FI，未改动 `lp_l2`/`lp_cam`）PASS、`fm_gate` **78/78 PASS、严格 0 周期差**。

> **Wave 4C 时序消墙（`rtl/w4c-lsu-pf` — W4-5 + W4-6A/B）**：
> - **W4-5（`lp_stq.sv` / `lp_stq_ent.sv`，0 周期等价）**：`lp_stq` 按 STA 端口预译码 64-bit 独热 `s1_stq_oh[k]` 并经单级高端口优先门控生成 `tl_tgt_oh[j][k]`；`lp_stq_ent` 将与 DTLB 无关的写使能（`en_wbp_hit = tl_tgt_oh_na & {NST{can_wbp_hit}}`、`en_wbp_pf = tl_tgt_oh_na & {NST{can_wbp_pf}}` 等）提前在 `t=0` 算好，晚到的 `tl[k].hit`/`tl[k].pf`/`tl_miss[k]` 仅经 1 级扁平 AND-OR 门控直达 `ent_q.{wbp, pa_v, pf, trp, mmio, paddr}` D 端，大幅削减 Store AGU → DTLB → `lp_stq[wbp]` 尾段延迟。
> - **W4-6A（`lp_wake.sv` + `trace-model` `LsuPipeWriteback.cpp`）**：① 出站唤醒有效位 `wk_valid[0..13]`（含 `wbp_meta_v[e].elig`）去除冗余的 `!(mispred && ttg_rob_younger(...))` 与 `!flush` 门控（内部顺序追踪 `l1_spec_w`/`l2_spec_w`/`spec_trk`/`cn_q`/`l3_sw_q`/`train_en` 仍保留精确 `mispred`/`flush` 门控；误预测拍被杀消费者在 IQ 同拍清除、释放物理寄存器在 `dispatch_busy_table` 无副作用）；② 通道 `[2*NLD+p]` 仲裁顺序调整为纯 FF `l2_sw_base[p]` 优先于晚到的 `wbd_l2b_ep[p]`，使 `wk_preg[2*NLD+p] = l2_sw_base[p] ? l2a_preg : l2b_preg` 完全脱离 `wbd_l2b_ep`（削减 `~390 ps`）；极罕见同拍同口冲突时 `l2b_w[p]` 让路并由下拍 L3 `wk_valid[NLD+p]` 自动唤醒（`trace-model` `LsuPipeWriteback.cpp` 同步对齐，0 周期差异）。
> - **W4-6B（`lp_rawq.sv`，0 周期等价）**：将既有两级 64→1 违例年龄锦标赛树从 `64→8 | s3_q | 8→1 | vio_req_q` 重平衡为 **`64→16 | s2_q[15:0] | 16→1 | vio_req_q`**（严格保持 2 拍违例送达时延，避免与 ROB 提交竞态）；并将 `kill_exist`（`flush || mispred && ttg_rob_younger`）从 64 项树叶后移至 16 路组胜者 `s2[0..15]`（任意存活项恒老于任意误预测杀死项，数学严格等价），同时分离纯 FF `ovl_raw` 与晚到的 `!l2a_reuse[r]` 门控，消除 `u_ldq/f_q[epoch] → u_rawq/s3_q` 39 级瓶颈。

> **Wave 3D 时序消墙（`rtl/w3d-lsu-exu-timing` — W2 + W9b + W10A/B/C）**：
> - **W2 + W9b（`lp_l1.sv` / `lp_l1b.sv` / `lp_ldq_ent.sv` / `lp_ldq.sv` / `lp_core.sv` / `lsu.sv`，Type A 0-cycle）**：
>   1. **并行重放选通 + 预计算 Bloom / Kill**：`lp_core` 直接在 `agl[k]` 上并行于 `lp_l1` 预查 `ag_bloom[k] = stq_bloom_q[agl[k].vaddr[10:3]]`（重放绕过 Bloom）及预计算 `ag_kill[k]`、`rp_kill[r]`；`lp_l1` 用纯 FF 预计算表 `(nfs, nf)` + 扁平 4 路独热多路器替代原 4 步串行温度计重放分配循环；
>   2. **DTLB 预存 `mmu_mmio`**：新增 `mmu2lsu_resp_mmio [LSU_AGU_COUNT]` 输入（由 `tlb_mmu` 回填预存 1-bit `is_mmio` 驱动），彻底删除 `lp_l1.sv` 中全部 7 路 32-bit 物理地址 MMIO 区间比较器；
>   3. **晚 `tlb_ok` 推至 D 端 2:1 mux**：`lp_l1b` 拆分预 DTLB `l1_launch_pre` 与晚到的 1-bit `dcl_req_tlb_ok`，于 `t=0` 预计算 `epoch + 1`，在 `pl12_q.epoch` 与 `lp_ldq_ent` `f_q.epoch` D 端仅留单级 2:1 选通。
> - **W10A（`lp_rawq.sv` + `rob_core.sv`，Type B）**：`lp_rawq` 每 STA 口 64→1 违例年龄锦标赛树重排为 `64→8 | FF s3_q[7:0] | 8→1 | FF vio_req_q`（输出 `vio_req` 为 0 级纯 FF，并由 `s6_kill` 过滤 `flush/mispred`）；为防止极端边界拍 store 与违例年轻 load 在 `vio_req_q` 写入 ROB `flush_self` 前同拍提交，ROB `rob_core.sv` 将 `can_norm_commit` 门控以 `!(|vio_valid)`（仅推迟 1 拍正常提交，不影响中断；同步更新 `trace-model` `LsuPipeOutputs.cpp` / `LsuPipeWriteback.cpp` / `Rob.cpp`）。
> - **W10B（`lp_ldq_ent.sv` / `lp_wb.sv`，Type A 0-cycle）**：`lp_ldq_ent` 预寄存 1-bit `is_wb_q`（`st_d == LS_WBP`）直驱 `wbp_vec`；`lp_wb` 令 L3 直通与 SC 载荷在 `t=0` 并行于 `wbp_vec` 读出，WBP 载荷经分层 `4×WBGW + 4→1` 独热多路器由 `wp_oh_w` 直接选通（与 `fr_oh` / `wp_acc_w` 全并行，消除 `wp_ix` 二进制译码链路）。
> - **W10C（`lp_ldq_ent.sv` / `lp_rp.sv`，Type B）**：`lp_ldq_ent` 预寄存 1-bit `is_rdy_q`（`st_d == LS_RDY`）直驱 `rdy9`，彻底切断 `dec_bcast_mispred`（`ttg_rob_younger`）到 `lp_ldq → lp_rp` 重放资格扫描的组合依赖；`lp_rp` 纯 FF 扫描 `rdy9` 并在末级 D 端以标量 `(!flush && !mispred)` 门控 `rp_take`/`rp_pick`/`rp_ge_d`，复用 4-bit `rp_kill` 替代 24:1 `empty8` 读口（同步更新 `trace-model` `LsuPipeRequests.cpp`）。
> - **实测 12nm PDK DC（`0.667 ns`，`RVT+LVT`，`ULVT=0`）**：独立 4C 子模块 `lp_l1+lp_l1b` CPL **`0.54 ns`** / WNS `0.00 ns`（`dcl_req_valid` `0.48 ns`、`mmu_valid → pl12_q.epoch` `0.32 ns`），`lp_rawq` `vio_req_q → vio_req` **`0.05 ns`** 纯 FF（`+0.54 ns` slack），`lp_wb` CPL **`0.54 ns`** / WNS `0.00 ns`；8C `lsu` Tier-2c（`CHAR_TCL_MISSES=0`）TNS `−24,335.5 → −23,626.6 ns`（**`+708.9 ns`**）、面积 `198,921.4 → 199,062.5 µm²`（`+0.07%`），`exe2lsu_agu → lsu2dcache`（4→0）与 `u_ldq → lsu2iss` WBP（2→0）全部退出 Top-100（原 `lsu_char.tcl` 残留的 W3a 前 `lsu2mmu_req_vaddr` `1.00 ns` 外延将在合入 `back_top` 时随 W3a 消除）。`w3d_lsu_exu_eq`（100k×2 + 4/4 FI）/`lp_wcb_eq`/`lp_l2_eq` 全通过，`fm_gate` 78/78 零偏差，`soc_gate` 10/10 PASS。

> **2026-12-18 `rtl/lsu-micro-wcb`（Opt-4B：后提交 4×64B Micro-WCB + 4-Entry L2b 前递 + DCache Store 口裁剪 `3→1`）**：
> - **新增 `lp_wcb.sv` 替代 `lp_wbuf.sv`**：4 项 × 64B 完整缓存行后提交写合并缓冲（`LSU_WCB_ENTRIES = 4`，`LSU_WCB_ENQ_W = 4`，`THRESH = 0` 激进排空，`DRAIN = 1` 单 DCache store 口，`MAX_ALLOC = 1`，`NO_DUP_LINE = 1`）：
>   - **VIPT 2b `vcolor` 安全**：每项携带 `2b vcolor = vaddr[13:12]`；同 PA 行不同 `vcolor` 严格不合并、入队停顿直至异色项排空并收到 `REPLAY_HIT`；
>   - **原子 STQ 退休 + 6-FF 年龄矩阵**：每拍最多 4 条连续队首已提交 store 合并/分配入 `lp_wcb` 并同拍经 `wcb_enq_pop` 原子退休出 STQ（`lp_ptr.sv` `ret_ok[k] = done_q_vec || wcb_enq_pop`），同时删除 `lp_stq`/`lp_stq_ent` 中全部 `iss/rtype/rwait/wbi_q/mf_q/ml_q/u_fhi/u_flo` 与 64× `dcs_req_id`/`fill_line` 比较器；入队查纯拍首寄存 `pcur` 状态（与 `dcs_replay` 彻底解耦，切断 `dcache_s2_st → lp_wcb → lp_ptr` 路径）；排空使用 6-FF `4×4` 反对称年龄矩阵选最老 `WCB_READY` 项，输出 1 口 512b 行数据 + 64b 字节使能（删除 `DST_L2_W`）；
>   - **4-Entry L2b WCB 前递 + `RC_SBUF`（`3'd5`）**：L2a（`lp_l2.sv`）在无 STQ 命中且 `TLB_HIT && !mmio` 时并行查 4 项 `lp_wcb`（复用 `pl12.paddr_p1[28:3]` 判跨行），全覆盖则打入 `pl2b_q`（`wcb_fwd = 1, wcb_slot`）于 L2b 从寄存态 `wcb_data_q[wcb_slot]` 经 `extract_data` 直接前递完成；部分覆盖或跨行重叠则停入 `RC_SBUF`（`blk = wcb_slot`），在 `lp_ldq_ent` 等待该 WCB 项收到 `REPLAY_HIT`（或非有效）即唤醒重放；
>   - **`o_committed_store_pending`（`lp_out.sv`）**：扩展为 `(ccount_q != '0) || wcb_any_valid`，保证 `FENCE` / `FENCE.I` / `AMO` / `MMIO` / 异常前 WCB 完全排空。

> **2026-12-16 `rtl/w2-lsu-walls`（Wave2-B：双 LSU 结构时序墙 `P1-1` Wall A 残余 + `P2-1` Wall G）**：
> - **`P1-1` Wall A 残余（`dcache_s2(dcs_replay) → lp_stq(full_ok) → ent_q.rwait`）**：
>   - `lp_stq_ent.sv` / `lp_stq.sv`：MSHR 填充唤醒（`full_elig` / `hit_elig`）改用纯寄存拍首态 `!ent_q.iss && ent_q.rwait != '0 && ent_q.cmt && !ent_q.done && !ent_q.mmw && ent_q.rtype`（对齐 load 侧既有切点 F，同步修改模型 `RealLsu::dcache2lsu_stq()` 将 MSHR 填充唤醒前移至 `store_resps` 之前并读 `pcur_.stq`）；同时将标量 `fill_v` 提至 64 项 `lp_pickn`（`u_fhi`/`u_flo`）之后门控 `full_wake = fill_v && full_ok`，并纯 FF 预计算 `d_elig = win13 && ent_q.cmt && !ent_q.done && !ent_q.iss && !ent_q.mmw` 与 `rw_dec_val`，使 `dcs_replay` 仅经 2–3 级组合逻辑直达 `ent_q.rwait/D`（彻底脱离 64 项 `lp_pickn` 与 `rwait - 1` 减法器）。
> - **`P2-1` Wall G（`lp_stq/vaddr → lp_l2/u_cam → lp_rawq/spec_lo_tag`，纯 0 周期等价）**：
>   - `lp_cam.sv` / `lp_l2.sv`：① 消除 256 份 9-bit `lp_ovl` store 侧行波加减器（`us ± 1`），直接复用 `pl12_q` 预寄存的 `paddr_p1[8:0]` / `paddr_m1[8:0]`（`lp_l2` 加 SVA 守护 `en -> voff == paddr[11:0]` 及 `±1` 不变量），并将 `ov_full` / `ov_part` 的字节重叠改为预译码 15-bit 字节掩码按位与（消除 `rel_tail` 覆盖减法与 6-bit 有符号比较器）；② 用单棵 6 级二元结合归约树（`cam_merge(older, younger)` 并行归约 `{h, u, m, idx, idx_p1}`，根节点合并 `hi/lo`）替代 `lp_ffs_p`（6 级 Kogge-Stone 前缀或）+ 64 路 `onehot_to_idx`（6 级）+ 64 路 `unk_young`（6 级），并移除无引用的 `lp_ovl.sv` 与 `lp_ffs_p.sv`。
>   - `lp_rawq.sv`：将 `cam_unk[0..NLD-1]` 从全部 65-bit 载荷写使能/多路选通彻底解耦——以纯 FF `pre_wr_port[p] = l2a_cam_fire[p] && !owns_vio[p] && !port_kill[p]` 与 `pre_wr_oh[p] = pre_wr_port[p] && slot_oh[p][r]`（加 SVA `$onehot0(pre_wr_oh)`）直接驱动 65-bit 载荷与 `spec_lo_tag` 选通，`cam_unk` 仅经 2 级门控单 bit `next_ent.v = pre_wr_r ? |(pre_wr_oh & cam_unk) : keep_base_r`（有效位为 0 时载荷不可观测，100% 周期等价）。
> - 等价性由 `tests/lsu_w2_walls_eq/`（`lp_cam`、`lp_rawq`、`lp_stq` 三模块各 200k 随机周期 sim `--assert` + `-DSYNTHESIS` + 故障注入 `rc=1`）验证。

> **2026-12-16 `rtl/wave1-0cyc`（纯 0-cycle Wall D：`lp_ptr.sv` 斩断 `rob_commit → stq_free_q` 55 级长链）**：
> - **`lp_ptr.sv`**：① 用纯 FF `commit_tag_q + 0..7` 预取 `wbd_win[0..7]` 与并行前缀 AND `wbd_pfx[0..7]` + `ttg_popcount(n_wbd_ok)`，消除 `wbd_vec[cm_stq_idx[i]]` 8×64:1 mux 与 8 级串行 `wb_pre` / `n_m` 链；`cm_stq_idx[0..7]` 仅进入单级 6-bit 比较器生成 1-bit `first_ok`（加 SVA 守护同拍提交 store STQ 下标连续不变量）；`cm_go[s]` 由纯 FF `commit_ptr + 0..7` 解码生成，消除 512 路 6-bit 比较器；② `stq_free_d` 与 `tail_tag_d` 拆为并行多路（正常路径 `stq_free_norm = (stq_free_q + n_ret) - 0..4` 经 5-way `al_oh` 单级独热选通，完全脱离 `rob_commit_*` / `flush` / `mispred`；`flush` 路径以 `free_if_cmt_base - n_m_raw` 并行于 `first_ok` 预计算；`mispred` 路径以 `hit_lt_cnt && (!flush || hit_lt_cmt)` 直接并行选通，消除 7 级串联加减比较链）。等价性由 `tests/lp_ptr_0cyc_eq/`（≥200k 随机周期 sim + `-DSYNTHESIS` + 故障注入）证明。

> **2026-12-13 `rtl/dis-0cyc`（纯 0-cycle `OPT-D1`：斩断 `LSU ↔ Dispatch` 超级长链与 `6 LD / 4 ST` 分配口裁剪）**：
> - **`lp_stq_ent.sv`**：`trp_v` 删除冗余 `&& !al_v`（改为 `ent_q.trp && !sa_any`，因 `lp_rp` 已与 `alive_w` 相与且新分配槽位恒满足 `(al_v & alive_w) == 0`，加 SVA 守护），彻底斩断 `ldmeta → dispatch → al_v → trp_v → lp_rp` 全核顶路径；
> - **`lp_ldmeta.sv` / `lp_out.sv`**：`lp_ldmeta` 内部裁剪为 `NDIS_LD = 6`（`IQ_MEM_ENQ_WIDTH`）写口，新增 7-bit 寄存空闲计数 `meta_free_cnt_q`（复位 64；正常拍 `free_q + ag_cnt - dis_cnt`，`flush` 置 64，`mispred` 拍由 `~(meta_q_v & ~young_q)` 并行 64b popcount 加 `ag_acc_surv` 精确计算，全周期 SVA 断言等于 `popcount(meta_empty)`），直驱 0-level `o_ldq_free`；`lp_out` 的 `lp_pickn` 缩为 `64 → 6`（高 2 口绑 0 保持顶层端口不变）；
> - **`lp_ptr.sv` / `lp_stq.sv` / `lp_out.sv`**：`lp_ptr` 分配口缩为 `NDIS_ST = 4`（`IQ_STD_ENQ_WIDTH`）并利用 `al_req[0..3]` 前缀紧凑性直接用恒定偏移 `tail_tag_q + 0..3` 生成 `al_slot`（SVA 断言前缀紧凑且高 4 口为 0）；新增寄存 `stq_free_q` 并直接导出纯 FF `tail_tag_q` 与 `stq_free_q` 供 `lp_out` 0-level 输出 `o_stq_tail / o_stq_tail_flag / o_stq_free`（消除 `head_q + count_q` 加法器与减法器）。

> **2026-12-10 `rtl/lsu-split`（拆表：`ldmeta[64] + ReplayQueue[24] + 侧挂 RawQueue[64]` + ROB `flush_self`）**：
> - 将原统一 64 项 LDQ 按生命周期拆分为三张职责正交的结构，直接压平 12nm PDK Top-6 中的 `u_rp` / `u_wk→result` / `u_wk→mdp_fb` / `u_ldq→u_wb` 时序墙：
>   1. **`lp_ldmeta`（64 项轻元数据）**：仅存 `{v, rob_idx, rob_flag, pc, mdp, ss_v, ssid}`；分派写入、L1 AGU 接纳时即刻释放并转入 `ReplayQueue[24]`，彻底不参与唤醒、回放、写回与违例检查；
>   2. **`lp_ldq`（物理 24 项 `ReplayQueue`，`LQ = LSU_RQ_SIZE = 24`，`LQW = 5`）**：在 L1 AGU 到达时从 `rq_empty_q` 经 `lp_pickn(24→4)` 分配，首次写回即释放（删除 `LS_ALLOC` / `LS_SPD` / `lp_ent_ms` / `rob_defer` / `second` / `flush_pipe`）；`u_ldq` / `u_wk` / `u_rp(24→4)` / `u_wb(24→2)` / `u_wake` 规模全线缩小 **2.67×**；输出纯寄存占用数 `lsu2iss_rq_active[5:0]` 给 `isu` 做 `IQ_MEM` load 信用流控；
>   3. **`lp_rawq`（64 项纯侧挂 `RawQueue`，`RAWQ = LSU_RAWQ_SIZE = 64`）**：每项仅存 `{v, rob_idx, rob_flag, paddr[31:0], func3, snap_idx/flag, spec_lo_tag, mdp, vio, vio_smdp}`；`pl12_q` 随路预寄存 `rawq_v/rawq_idx/rob_idx/rob_flag/mdp`，L2a 以纯 FF 直查 `owns_raw` + 并行饱和空闲计数提前输出 `can_spec`（零 `ldq_q` 24:1 mux 依赖）、4 口 `port_kill` 前置门控写使能并经 `lp_pickn(64→4)` + 直接独热槽选择无跨口依赖分配；按 1 拍寄存 `sta_chk_q[NST]` 做纯 FF→FF 32-bit PA 违例检查（`chk_en_r` 前置于 `u_first`，`kill_exist[r]` 并行门控叶节点），并将每 STA 口 64→1 8-bit 年龄锦标赛树均分在 1 拍寄存两端（`64→16 | FF s2_q | 16→1`，0 周期变化）输出 `lsu2exe_vio_req[NST]` 经 `exu_ctrl_wb_rob` 组合杀死过滤送 ROB 置 `flush_self`（违例 load 不提交、从自身 `pc` 重取）；释放判据直接查 `lp_ms` 的 6 级 Kogge-Stone 前缀或 `has_older_unk[snap_idx]`，同时以零 `vio_new` 组合依赖的 `mdp_trn_keep` 驱动 `lp_mdp` Store Set 违例训练；`lp_wbuf` 直接复用 `lp_ptr` 寄存态 `head_ge_q`。
> - DTLB miss 保留在 `ReplayQueue[24]` 中（复用现有 `lp_l1`），避免 `IQ_MEM` 留驻的 `-0.78%` IPC 损失与 stale-base 孤儿 walk 隐患。
> - 权威 12nm PDK Tier 2a 真实 Synopsys DC Ultra（`dc-ultra-fast`, `0.667ns`, `RVT+LVT`, `DC_LINK_STATUS=1`, 对照拆表前 `w11b` `266.89k µm² / WNS −0.35 ns / CPL 0.96 ns / TNS −6,677`）：`split v2` **`217.36k µm²`（−18.56%）/ `WNS −0.51 ns`** → `split v3`（Kogge-Stone `has_older_unk` + `64→16|FF|16→1` + 叶级 `kill_exist`）**`217.23k µm²`（−18.61%）/ `WNS −0.47 ns`（CPL `1.08 ns`, TNS `−10,187`）** → **`split v4` 终值**（`pl12_q` 随路预寄存 + 纯 FF `owns_raw` + 4 口 `port_kill` + `lp_wbuf` 复用 `head_ge_q`）**`217.42k µm²`（−18.54% / −49.5k, `u_rawq 34.26k→31.69k` −7.5%）/ `WNS −0.32 ns`（反超 `w11b` +30 ps, 较 `v2` +190 ps）/ `CPL 0.93 ns`（37 级）/ `TNS −6,508.35`（较 `v2` −41.7%, Hold 0）**，Top 10 全部拉平至 `0.92–0.93 ns`。

> **2026-12-03 `EXP-082 Wave 3`（同步切平 LSU 5 道 `0.95–0.98 ns` 等高墙）**：
> - **Wall #1（`lp_stq_ent → lp_wbuf`）**：`lp_stq_ent.sv` 将 `d_rdy` 改为纯 FF（`rwait[RWW-1:1] == '0`，对齐模型 `rwait <= 1`），切断 `dcache2lsu_store_resps → rwait` 组合旁路；
> - **Wall #2（`lp_ptr` `mispred` `head_q → count_q`，0 周期）**：`lp_ptr.sv` 将 `uncmt_hit_slot` 改为纯 FF `hit_slot & ~cmt_q`（加 SVA `!(mispred && (|(hit_slot & cm_go)))`）；
> - **Wall #3（`lp_unc → wbp_m → lp_wb`）**：移除同拍 MMIO `wbp_m` 旁路（`lp_core.sv` `wbp_sel = wbp_st`、`lp_ldq.sv`、`lp_ldq_ent.sv` `res_v = f_q.result`），对齐模型 `LsuPipeWriteback.cpp`；
> - **Wall #4（`lp_mdp` 64→1 + 512 项 RMW）**：`lp_mdp.sv` 插入 1 拍 21-bit 流水寄存（`upd_v_q` / `upd_is_trn_q` / `upd_hit_q` / `upd_lx_q` / `upd_sx_q`），对齐模型 `RealLsu.h` `pend_wr2` 两级移位；
> - **Wall #5（`lp_cam` `lo_tag = cand_tag + 1`，0 周期）**：`lp_cam.sv` 用 1-bit 旋转独热 `{last_oh[SQ-2:0], last_oh[SQ-1]}` 并行编码 `cand_p1` + 进位 `last_oh[SQ-1]` 消除串行 `+1` 加法器。

> **2026-11-28 `rtl/iss-rr`（Walls #1 + #2 + #4，合入 EXP-072 主线）**：
> - **Wall #1**：合入 `exp/wbp-v2` 64→2 WBP 解耦唤醒与最低优先级 1 拍预寄存 SC（`lp_wb.sv`）；
> - **Wall #2（`lf=7` L1 推测唤醒 + L2b STLF / L2a fallback）**：`lp_ldq_ent` 新增 `no_l1_spec`（`RC_TLB` 及非 `RT_CONFLICT` miss 置位，MSHR fill 命中清零），并用预计算 `epoch_p1` 替代串联 `al + l1_launch` 加法器；`lp_rp` 在 `rp_f_q` 中预寄存 `dest_preg / rob_idx / rob_flag / no_l1_spec`；`lp_wake` 维护复位为 `2'd2` 的 256×2-bit PC 命中预测器 `l1_hit_pred_q`（预译码 `pc8_oh` + 256 桶并行 generate 更新，严格保持模型顺序更新语义），并在 `NWK = 3*NLD + NWBP = 14` 通路上驱动 L1 推测 `[0..3]`、L3 直发 `[4..7]`、L2b 已确认 STLF / L2a fallback `[8..11]`、WBP `[12..13]`；取消判据 `hit_direct` 严格校验 `TLB_HIT`；
> - **Wall #4（切分 DTLB → STQ → lp_rp 尾链）**：`lp_stq_ent` 导出纯寄存态 `trp_v = ent_q.trp && !al_v && !sa_any`（不再直连 `trp8`）；`lp_rp` 用预寄存 `trp_ge_q` 替代 `64'(-1) << srp_ptr_q` 组合移位。

> **EXP-070 后端子系统时序优化（0 周期变化）**：
> - `lp_l1` / `lp_l1b` / `lp_rp` / `lp_stq_ent` 直接接收 `tlb_mmu` 并行输出的 `mmu_paddr_p1` / `mmu_paddr_m1`，消除 EXU/LSU ↔ DTLB 往返路径上的 29-bit 加法器与 `u_stq/vw` 64:1 mux 依赖；
> - `lp_core` 的 256-bit `stq_bloom_d` 改为显式按 bit 并行 OR 归约，消除综合器生成的 64 级串行 mux 链（0 周期变化）。

## 1. 职责

访存单元：4 条 load 流水线、3 个 STA 口、3 个 STD 口，一个 64 项的 load 队列（LDQ）和一个 64 项的 store 队列（STQ）。每拍做这些事：

1. 接收分派（`dis2lsu_*`）：给 load 分配 LDQ 项（LDQ 的空项号告诉分派），给 store 分配 STQ 项（STQ 是环，分派用 `lsu2dis_stq_tail / _free`）；
2. 接收 EXU 的地址结果（AGU，`exe2lsu_ldu_req_* / exe2lsu_sta_req_*`）和 store 数据（`exe2lsu_sdu_req_*`），查 DTLB（`lsu2mmu_*` / `mmu2lsu_*`），对 STQ 做部分地址 CAM（store 到 load 的转发和相关性检查），向 DCache 发 load 读请求；
3. 处理 DCache 响应、store 到 load 转发的确认、等待事件（等 STA 地址、等 STD 数据、等 DCache 填充）的 load 的"停车 / 唤醒 / 重放"，load 写回（`lsu2exe_wb_req_*`），以及对 load 的消费者的唤醒（`lsu2iss_wake_*`）；
4. 管理 store 的生命周期：STA / STD 到齐后向 ROB 报完成（`lsu2exe_sta_wb_req_*`），ROB 提交后进入写缓冲，合并同一缓存行的两个 store，经 DCache store 口写出，响应回来后退休；
5. MMIO（未缓存）load 和 store 走唯一的"未缓存单元"，LR / SC 用一个预约寄存器；
6. 访存相关性推测（固定开）：load 可以越过地址未知的老 store，事后检查，违例时让 ROB 冲刷；
7. 处理 flush、误预测杀死、分支掩码清除。

模型对应一个调度单元 `back.lsu`（`RealLsu`），阶段 `comb_outputs → comb_writeback → comb_translate → comb_requests`，另有 `comb_commit_store`（给外设模型看已提交 store，只在模型里有）。DTLB 在模型里是 LSU 的子模块（`dtlb`，在 `comb_translate` 里调用），RTL 里是独立模块 `tlb_mmu`，见 [tlb_mmu.md](tlb_mmu.md)。

**现行设计。** `lsu.sv` 把平铺端口打包成 `lp_*_t` 结构后实例化 `lp_core`（和 `lp_*` 一起称"分级流水 LSU"，就是本文描述的设计）。原来的旧 LSU（`lsu_core` 和 30 个 `lsu_*` 子模块，由 `LSU_PIPE = 0` 选择）在共用 AGU 的配置下已经不能编译，2026-11-18 连同 `LSU_PIPE` 常量一起删除（见第 10 节）。

## 2. 配置（`ttg_cfg_pkg` / `lp_pkg`，现行默认）

| 名字 | 值 | 含义 |
| --- | --- | --- |
| `XLEN_BITS` | 64 | 数据字宽；物理地址在 LSU 里是 32 位 |
| `LDQ_SIZE` / `STQ_SIZE` | 64 / 64 | 队列项数；下标宽 `LDQ_IDX_WIDTH` / `STQ_IDX_WIDTH` = 6 |
| `LSU_LDU_COUNT`（`NLD`） | 4 | load 流水线条数 = DCache load 口数 = load 写回口数（`LSU_LOAD_WB_WIDTH` = 4） |
| `LSU_STA_COUNT`（`NST`） | 3 | STA 口数（地址 + DTLB、STA 写回口数）；DCache store 口数为 `DCACHE_STORE_PORTS`（`NST_DC = 1`） |
| `LSU_SDU_COUNT`（`NSD`） | 3 | STD（store 数据）写口数 |
| `LSU_AGU_COUNT`（`NPH`） | 5 | 物理 AGU 数 = DTLB 口数（见下） |
| `LSU_AGU_SHARED`（`NM`） | 2 | 共用 AGU 数：2 个 AGU 既能做 load 地址也能做 STA 地址（load 优先） |
| `MAX_LDQ_DISPATCH_WIDTH`（`NDIS`） | 8 | 每拍最多分配的 LDQ / STQ 项数 |
| `COMMIT_WIDTH`（`NCM`） | 8 | ROB 每拍提交口数 |
| `NRP` | 4 | load 重放寄存器个数（模型 `CFG_LSU_PIPE_RP`） |
| `DCACHE_STORE_PORTS`（`NST_DC`） | 1 | Micro-WCB 每拍发往 DCache 的 64B 行写口数（`THRESH = 0`、`DRAIN = 1`） |
| `LSU_WCB_ENTRIES`（`NWCB`） / `LSU_WCB_ENQ_W` | 4 / 4 | 后提交 4×64B Micro-WCB 项数、每拍最多从 STQ 队首原子入队/退休的已提交 store 数 |
| `NRET` | 4 | STQ 每拍最多从队首退休的 store 数（含 `wcb_enq_pop` 原子退休） |
| `EPW` / `RWW` | 4 / 3 | 每个 LDQ 项的请求代号位宽、重放倒计时位宽（`RWW = LSU_REPLAY_WAIT_CYCLES_WIDTH`） |
| `LSU_REPLAY_WAIT_CYCLES`（`memcpu_pkg::replay_wait`） | 4 | MSHR_HIT / MSHR_FULL 类重放的等待拍数 |
| 访存相关性推测 | 固定开 | 原 `LSU_MEMSPEC` / `lp_pkg::MS`，2026-11-28 删除开关 |
| `LSU_MDP_BITS` / `LSU_MDP_SSID_BITS` / `LSU_MDP_CONF_BITS` | 9 / 5 / 4 | LSU Store Sets：`ssit_ld`（512 × 10b：1b valid + 5b SSID + 4b 置信度）与 `ssit_st`（512 × 6b：1b valid + 5b SSID），无周期清表（EXP-077） |
| （原 `LP_CUT` / `LP_L2`） | 已删除 | 原来的关键路径切点掩码 `LP_CUT = 262143`（18 位全 1）和功能位 `LP_L2 = 1915` 在 EXP-069（9eb22e8，2026-11-26）删除，对应行为固定写死在代码里，见第 9 节 |
| `DCACHE_OFFSET_BITS` / `LINEW` | 6 / 26 | 缓存行 64 B；行号位宽 `32 - 6` |
| `DST_DATA_W` / `DST_STRB_W` | 512 / 64 | DCache 64B 整行 store 请求的数据与字节使能位宽（旧 `DST_L2_W` 已随 `lp_wbuf` 删除） |

**AGU 与口的对应**（`lp_l1`：`NM = 2`、`NL = NLD - NM = 2`、`NS = NST - NM = 1`、`NPH = LSU_AGU_COUNT = 5`）：物理口 0、1 只给 load；口 2、3 共用（load 优先）；口 4 只给 STA（STA 槽 0）。STA 物理口映射：`st_port(k) = (k < NS) ? (NLD + k) : (NL + NM - 1 - (k - NS))`（即 STA 槽 0/1/2 在物理 AGU 口 4/3/2）；EXU 输出 5 路共享请求 `exe2lsu_agu [LSU_AGU_COUNT]`（按 `op == UOP_STA` 区分 load/STA），在 `lsu.sv` 解包为 `agl[NLD]` 和 `ags[NST]`。与 [isu.md](isu.md) 里的发射口对应：`IQ_AGU_PORT_BASE = 6` 起共 5 个口，口 6、7 = 物理 AGU 0、1（load）；口 8、9 = 物理 AGU 2、3（load/STA 共用）；口 10 = 物理 AGU 4（STA）。

**ReplayQueue 表项状态**（`lp_ld_st_t`，4 位，9 个状态；在 L1 AGU 到达时分配、首次写回即释放）：

| 状态 | 含义 |
| --- | --- |
| `LS_EMPTY` | 空 |
| `LS_PIPE` | 在 L1 / L2 流水线里，或在重放寄存器里 |
| `LS_DCW` | DCache 读请求已发，等响应 |
| `LS_RPW` | 停车：原因在 `rcause`，等待条件在 `rwait` / `blk` |
| `LS_RDY` | 可以进重放寄存器 |
| `LS_WBP` | 结果已有，等 load 写回口 |
| `LS_MMW` | MMIO load，等它成为最老的指令 |
| `LS_MMR` | MMIO load 在总线上 |
| `LS_WB3` | 在 L2 已决定直接完成，在 L3 寄存器里，下一拍写回 |

**停车原因**（`lp_rc_t`，`rcause`）：`RC_TLB`（DTLB 没命中，等 `rwait` 拍后重试）、`RC_ADDR`（挡住它的老 store 还没有地址，等那个 store 的 STA 事件）、`RC_HOLD`（部分重叠或未决的 SC，等那个 store 退休或 SC 判决）、`RC_DATA`（store 盖住 load 但数据还没到，等 STD 写入，`rwait` 里借用来放 load 在 store 数据里的字节偏移）、`RC_DC`（DCache 回了冲突 / MSHR 命中 / MSHR 满，倒计时或等填充）、`RC_SBUF`（与 `lp_wcb` 某项发生部分字节重叠或跨行重叠，等该 WCB 项排空完成即唤醒重放）。

## 3. 接口

端口按模型的 `in` / `out` 结构命名，数组形式的端口是把结构展开成平铺端口（`lsu.sv` 把它们打包进 `lp_*_t` 结构再接 `lp_core`）。

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `dis2lsu_alloc_req / _rob_idx / _rob_flag / _stq_mdp [DECODE_WIDTH]` | store 分配（STQ 项号由 LSU 自己的 tail 决定，分派不给号）；`_stq_mdp` 为 store PC 的 Store Set 下标（`LSU_MDP_BITS = 9`） |
| 入 | `dis2lsu_ldq_alloc_req / _ldq_idx / _rob_idx / _rob_flag / _mdp / _pc [DECODE_WIDTH]` | load 分配（LDQ 项号由分派从 `lsu2dis_ldq_alloc_*` 里取）；`_mdp` 是 load PC 的 Store Set 下标（在 `ftq_ibuf` 里算好，经 `ftq_dis_resp_mdp` 给分派：`pc[S +: B] ^ pc[S+B +: B]`，`S = SLOT_SHIFT`、`B = LSU_MDP_BITS`，与模型 `MemDepPred::idx` 同） |
| 入 | `exe2lsu_agu [LSU_AGU_COUNT]`（`xc_agu_req_t`） | 5 个物理 AGU 的地址请求（`valid`、`raw`、`op`、`result`、`dest_preg`、`func3`、`is_atomic`、`amo_op`、`rob_idx`、`rob_flag`、`stq_idx`、`stq_flag`、`ldq_idx`）；其中 `raw` 是执行槽占位，重放口与 DTLB 口分配看它 |
| 入 | `exe2lsu_sdu_req_valid / _uop_* [LSU_SDU_COUNT]` | STD（store 数据），带 STQ 项号和 ROB 号 |
| 入 | `rob_commit_valid / _uop_type / _uop_amo_op / _uop_stq_idx [COMMIT_WIDTH]` | ROB 提交口：type 6 是 store，18 是 AMO（`amo_op != LR` 的算 store） |
| 入 | `rob_bcast_flush`、`rob_flush_now`、`dec_bcast_{mispred, redirect_rob_idx, redirect_rob_flag}` | 全局 flush（经 `FLUSH_REG` 已晚一拍，见 docs/FLUSH_REG.md；`rob_flush_now` 是本拍的决定）、误预测及被预测错的分支的 ROB 号 |
| 入 | `rob_flush_now` | 本拍 ROB 刚做出的 flush 决定（不晚一拍）：只用来限定本拍提交的 store（带 flush 提交的 store 不能写出） |
| 入 | `rob_bcast_head_valid / _rob_idx`、`rob_bcast_head_incomplete_valid / _rob_idx` | ROB 头 / 头部未完成指令，MMIO load 判断"自己是最老的未完成指令" |
| 入 | `mmu2lsu_resp_valid / _paddr / _paddr_p1 / _paddr_m1 / _mmio / _result / _entry_idx [LSU_AGU_COUNT]` | DTLB 响应（同拍组合返回），含预存 1-bit `_mmio`（Wave 3D W9b）与 `_paddr ± 1`（EXP-070）；`_result`：0 未命中、1 命中、2 缺页 |
| 入 | `dcache2lsu_load_resps_valid / _req_id / _data / _replay [LSU_LDU_COUNT]` | DCache load 响应；`_replay`：0 HIT、1 CONFLICT、2 MSHR_HIT、3 MSHR_FULL；`req_id[31]` 为 1 的响应不是 LSU 的（`mem_route_req.sv` 在口 3 上插入 I-cache 回填和页表遍历的请求，用这一位标记） |
| 入 | `dcache2lsu_store_resps_valid / _req_id / _replay [LSU_STA_COUNT]` | DCache store 响应，`req_id` = 领头 store 的 STQ 项号 |
| 入 | `dcache2lsu_mshr_fill / _fill_line` | MSHR 填充事件（唤醒等填充的 load / store） |
| 入 | `dcache2lsu_load_retry_busy / store_retry_busy` | DCache 每个口一位寄存器位：该口有隐藏的重试占着，LSU 这拍不能在该口发请求 |
| 入 | `peripheral_resp_is_mmio / _ready / _mmio_rdata` | 外设响应 / 外设可接收请求 / 读数据 |
| 出 | `lsu2dis_stq_tail / _tail_flag / _stq_free [6:0] / _ldq_free [6:0]` | STQ 尾和空闲数、LDQ 空闲数 |
| 出 | `lsu2dis_ldq_alloc_valid / _idx [DECODE_WIDTH]` | 最低的 8 个空 LDQ 项（分派的 load 按序取） |
| 出 | `lsu2rob_committed_store_pending` | `ccount != 0`（有已提交未退休的 store） |
| 出 | `lsu2iss_wake_valid / _wake_preg [NWK]`（`NWK = 3*LSU_LDU_COUNT + 2`）、`lsu2iss_cancel_valid / _cancel_preg [LSU_LDU_COUNT]`、`lsu2iss_rq_active [LSU_RQ_IDX_WIDTH:0]` | load 消费者的唤醒与取消（`lp_pkg::NWK = 14`），以及物理 `ReplayQueue[24]` 当前占用数（`popcount(~rq_empty)`）供 `isu` 做 `IQ_MEM` load 信用流控 |
| 出 | `lsu2exe_wb_req_* [LSU_LOAD_WB_WIDTH]` | load（和 SC）的写回：`valid`、`result`、`diag_val`（= vaddr）、`dest_preg`、`rob_idx / rob_flag`、`dest_en`、`page_fault_load / _store`、`is_w`（`func3[1:0] == 2`，flw 数据要 NaN-box）；load 首次写回即完成并释放 `ReplayQueue` 项 |
| 出 | `lsu2exe_vio_req [LSU_STA_COUNT]`（`xc_vio_req_t`） | `lp_rawq[64]` 检出的每 STA 口最老 RAW 违例请求（`valid / rob_idx / rob_flag`），经 `exu_ctrl_wb_rob` 1 拍寄存后送 ROB 置位 `flush_self` |
| 出 | `lsu2exe_sta_wb_req_* [LSU_STA_COUNT]` | STA 完成（给 ROB）：`valid`、`result` = `diag_val` = vaddr、`rob_idx / rob_flag`、`page_fault_store` |
| 出 | `lsu2dcache_load_ports_valid / _addr / _req_id [30:0] / _replay [LSU_LDU_COUNT]` | DCache load 请求；`req_id = {epoch[3:0], 1'b0, rq_idx[4:0]}`（低 `LMW = 6` 位承载 5 位 `ReplayQueue` 项号）；`replay` = 重放且上一次响应非 HIT |
| 出 | `lsu2dcache_store_ports_valid / _addr / _data / _strb / _l2 / _req_id [LSU_STA_COUNT]` | DCache store 请求；`_l2` 是同一行的第二个 store（`{strb, 字下标, 数据}`，strb 为 0 表示没有）；`req_id` 6 位 = 领头 store 的 STQ 项号 |
| 出 | `lsu2mmu_req_valid / _vaddr / _entry_idx / _is_store [LSU_AGU_COUNT]` | DTLB 请求，每个物理口一个，访问类型随请求走 |
| 出 | `peripheral_req_is_mmio / _wen / _mmio_addr / _mmio_wdata / _mmio_func3` | MMIO 请求 |

模型里 `lsu2rob.tma.miss_mask`（TMA 统计用）RTL 没有对应端口。

## 4. 结构

```
 lsu（端口打包成 lp_*_t 结构）── lp_core
                                              ├ lp_ldmeta[64]（Dispatch→AGU 元数据：分派写、L1 AGU 接收即读出并释放）
                                              ├ L1：lp_l1（槽形成、DTLB 请求 / 响应） → lp_l1b（DCache 读请求，L1/L2 寄存器 pl12）
                                              ├ L2 / L3：lp_l2（lp_cam ×4 + L2b STLF 确认）、lp_l3（L3 寄存器）、lp_wake（唤醒消费者）、lp_wb（写回口分配，24→2 WBP）
                                              ├ lp_ldq → lp_ldq_ent ×24（物理 24 项 ReplayQueue：AGU 分配、首次 WB 释放；lp_wk ×24：停车 load 唤醒）
                                              ├ lp_rawq[64]（独立旁路 RAW 违例队列：L2a 分配、纯 FF→FF 32b PA 重叠检查、64→1 年龄树 → vio_req[NST]）
                                              ├ lp_stq → lp_stq_ent ×64（STQ 表项状态机）、lp_ptr（STQ 指针、提交接受、退休）
                                              ├ lp_rp：重放寄存器（4 个 load 24→4、1 个 STA 64→1）
                                              ├ lp_ms / lp_mdp：访存推测 STQ 视图、Store Sets 预测器（trn_q[64] 接 lp_rawq，fb_v_q[24] 接 lp_ldq）
                                              ├ lp_drain → lp_wbuf：已提交 store 的写缓冲和排空；MMIO store
                                              ├ lp_unc：未缓存单元；lp_rsv（+ lsu_lrsc）：LR / SC 预约
                                              └ lp_out：给分派（ldmeta[64]）/ ISU（rq_active[5:0]）/ ROB 的视图
```

文件表（28 个文件）：`lsu.sv`、26 个 `lp_*.sv`、`lsu_lrsc.sv`（`rtl/w2-lsu-walls` 删除无引用的 `lp_ovl.sv`、`lp_ffs_p.sv`）。

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `lsu.sv` | 273 | 顶层：平铺端口 ↔ `lp_*_t` 结构（含 `lsu2iss_rq_active` 与 `lsu2exe_vio_req[NST]`），实例化 `lp_core` |
| `lp_pkg.sv` | 578 | 常量（`LQ=24`、`LM=64`、`RAWQ=64`、`LQW=5`、`LMW=6`、`RAWQW=6`、`RQCW=6`）、9 态 `lp_ld_st_t` 与各结构类型（含 `lp_ldmeta_t` / `lp_rawq_t` / `lp_vio_req_t`、`pl12`/`l1in`/`rp_ent` 随路预寄存 `rawq_v/rawq_idx/rob_idx/rob_flag/mdp`）、地址重叠与 STLF 函数 |
| `lp_core.sv` | 622 | 顶层连线：接通 `lp_ldmeta` / `lp_ldq(24)` / `lp_rawq(64)` / `lp_stq(64)` / `lp_ms` / L1 / L2 / L3 / WB / RP / Drain / Out |
| `lp_ldmeta.sv` | 87 | 64 项 Dispatch→AGU 轻量元数据阵列（`v, rob_idx, rob_flag, pc, mdp, ss_v, ssid`），分派写入、L1 AGU 命中即读出释放 |
| `lp_rawq.sv` | 324 | 64 项独立旁路 RAW 违例队列：并行饱和计数 `can_spec`（纯 FF `owns_raw` 驱动，无需 `ldq_q` 24:1 mux）+ 64→4 直接独热分配/重用（纯 FF `pre_wr_port`/`pre_wr_oh` 驱动 65-bit 载荷与 `spec_lo_tag` 扁平选通，`cam_unk` 解耦为单 bit `next_ent.v` 2 级门控）+ `has_older_unk[snap_idx]` 直查、纯 FF→FF 32b PA 检查、每 STA 口 `64→16 \| FF s2_q \| 16→1` 均分年龄锦标赛树（叶级 `kill_exist` + 前置 `chk_en_r`）输出 `vio_req[NST]`、PA 译码完结/MDP `trn_keep` 释放 |
| `lp_l1.sv` | 449 | L1 槽形成：新 load 携带 `ag_rq[NLD]` 占本 AGU 槽与 DTLB 口，重放按空闲槽/口分配并透传预寄存 `rawq_v/rawq_idx/rob/mdp`；DTLB 请求与响应 |
| `lp_l1b.sv` | 89 | DCache 读请求（`l1_launch`，`req_id = {epoch+1, LMW'(rq)}`）、flush/mispred 4 路直接过滤、L1/L2 寄存器 `pl12_q`（含 `lrsc` 与随路 `rawq_v/rawq_idx/rob/mdp`） |
| `lp_cam.sv` | 178 | 一个 load 槽的 L2a STQ CAM：64 路预译码 15-bit 字节掩码 + `paddr_p1/m1` 无加法比较器 + 单棵 6 级二元结合归约树并行输出 `cand_v / cand / unk / mdp_blk / lo_tag` |
| `lp_l2.sv` | 170 | 每个 load 口的 L2a CAM（接 `lp_rawq.can_spec`，含 `pl12` `voff == paddr[11:0]` 与 `±1` SVA）与 L2b 寄存 STLF 确认、转发数据 |
| `lp_l3.sv` | 51 | L3 寄存器：L2 直接完成晚一拍写回 |
| `lp_wake.sv` | 205 | 对 load 消费者的 14 路唤醒（L1 推测 + 256×2b PC 预测器 + L3 直发 + L2b/L2a + WBP `24→2`）与 L1 推测取消 |
| `lp_wk.sv` | 111 | 一个停车 load 的唤醒判断（事件 + STLF 确认；仅 24 实例） |
| `lp_ldq.sv` | 226 | 24 项 ReplayQueue 阵列：L1 AGU `24→4` 分配、各口事件译码、MMIO load 挑选、MSHR_FULL 唤醒限额、`LMW=6` DCache 响应匹配 |
| `lp_ldq_ent.sv` | 342 | 一个 ReplayQueue 项（24 实例）：AGU 分配、首次 WB 即释放、`rawq_v/rawq_idx` 追踪、`RC_ADDR` 置信度反馈 |
| `lp_ms.sv` | 98 | 推测用 STQ 视图：6 级并行 Kogge-Stone 前缀或 `has_older_unk[63:0]`（替代 `u_unk_hi/lo` + 减法）、`sta_chk_q` 资格化、转接 `lp_mdp`（输出无 `vio_new` 组合依赖的 `mdp_trn_keep`）与分派 Store Set 查询 |
| `lp_mdp.sv` | 232 | LSU Store Sets 预测器（`ssit_ld` 512×10b + `ssit_st` 512×6b + 4-bit 置信度；利用 `dispatch_lsu_req` 压缩上限缩为 `6R+4R` 查表，`trn_q[64]` 接 `lp_rawq`，`fb_v_q[24]` 接 `lp_ldq`） |
| `lp_stq.sv` | 134 | STQ 阵列：事件译码、MSHR_FULL 唤醒限额、写缓冲的"已处理"位 |
| `lp_stq_ent.sv` | 264 | 一个 STQ 项：提交、DCache 响应、纯 FF MSHR 填充唤醒与 `rw_dec_val` 预计算、STD / STA 到达、DTLB 结果、排空资格 |
| `lp_ptr.sv` | 230 | STQ 指针（head、count、ccount）：提交接受、分配槽位、flush / 误预测截断、退休、窗口向量 |
| `lp_wb.sv` | 298 | 写回口分配：load L3 直发 > WBP (`24→2`) > 预寄存最低优先级 SC；STA 完成；LR/SC 预约 |
| `lp_rp.sv` | 200 | 重放寄存器：4 个 load 重放寄存器（24 项轮转 `prefix_or_ge_lq`，随路预寄存 `rawq_v/rawq_idx/rob/mdp`）、1 个 STA 重放寄存器（64 项轮转） |
| `lp_out.sv` | 52 | 给分派（`ldmeta[64]` 空闲）、ISU（`o_rq_active = popcount(~rq_empty)`）、ROB 的视图 |
| `lp_drain.sv` | 63 | 已提交 store 的排空：写缓冲实例（透传 `lp_ptr` 寄存 `head_ge_q`）+ MMIO store |
| `lp_wbuf.sv` | 331 | 写缓冲：复用 `lp_ptr` 寄存 `head_ge_q` 消除 64×6b `>=` 比较；决定哪些项发、插入已提交 store、领头 store 的响应 |
| `lp_unc.sv` | 79 | 未缓存单元（同时只有一个 MMIO 请求；load 侧以 `LQW=5` 切片索引 `ld_empty`） |
| `lp_rsv.sv` | 79 | LR / SC 预约更新次序，实例化 `lsu_lrsc` |
| `lp_pickn.sv` | 23 | 基元：取最低 K 个置位 |
| `lsu_lrsc.sv` | 46 | LR / SC 预约寄存器 |

28 个 `lp_*` 共 5,471 行，`lsu.sv` 273 行，`lsu_lrsc.sv` 46 行，合计 5,790 行。

别处定义、LSU 引用的编码与函数（各只有一个定义）：ROB 新旧比较 `ttg_util_pkg::ttg_rob_younger`；DCache 重放类型 `memcpu_pkg::REPLAY_*` 与重放等待 `memcpu_pkg::replay_wait`；DTLB 响应码 `tlb_mmu_pkg::RES_MISS / RES_HIT / RES_FAULT`（`lp_l1` 收响应用）；AMO 的 funct7[6:2] `dis_pkg::AMO_LR / AMO_SC`。PL12 寄存器里存的 `PL12_TLB_*`（命中 = 0）是 LSU 自己的编码，由 `lp_l1` 从布尔量生成，与 DTLB 响应码（命中 = 1）不互相赋值。

状态：`lp_ldmeta` 64 项（`lp_ldmeta_t`）；`ReplayQueue` 24 项（4 位状态 + `lp_ldq_t`，含 `rawq_v / rawq_idx`）；`lp_rawq` 64 项（`lp_rawq_t`，含 `paddr / func3 / snap / spec_lo_tag / mdp / vio / vio_smdp`）；STQ 64 项 `lp_stq_t`；STQ 指针 `head_q / head_flag_q / count_q / ccount_q`；`pl12_q [4]`、`pl2b_q [4]`、`sta_chk_q [NST]`、`l3`、`rp[4]`、`srp`、STA/STD 事件寄存、写缓冲 `ent_q [4]`、未缓存单元、LR/SC 预约、Store Sets 表 `ssit_ld[512]` / `ssit_st[512]` / `trn_q[64]` / `fb_v_q[24]`。

## 5. 一拍内的数据流

### 5.1 阶段与模块的对应

模型一拍里按固定顺序调用各阶段，后面的阶段看到前面阶段的写（`pnxt`），RTL 是并行的组合逻辑，次序体现在 LDQ / STQ 表项内部的"状态链"里：`lp_ldq_ent` 按模型的顺序依次施加事件（MMIO 响应 → L2 决定与 DCache 响应 → 写回释放 → AGU 到达 → DTLB 结果 → MMIO 发射 → 分配 → flush 杀死 → 发射计 epoch → 唤醒 → 重放寄存器挑选）。RTL 源文件注释里用 P1…P14 编号这些步骤（编号来自旧文档 docs/analysis/lsu-pipe.md 第 2 节的表），本文用模型的函数名：

| 模型阶段（函数） | 做什么 | RTL |
| --- | --- | --- |
| `comb_outputs`（`cal / lsu2dis / lsu2rob`） | 拍首视图：空项、STQ 尾、`committed_store_pending`；清 L1/L2、L3 寄存器；等待表的训练和写入 | `lp_out`；`lp_mdp` |
| `comb_writeback`（`stq_commit / mmio_in / dcache2lsu / lsu2exe`） | ROB 提交的 store 记为已提交；MMIO 响应；DCache load / store 响应、L2 决定（STLF 确认）、停车 / 重放；load 与 STA 写回 | `lp_ptr`（`cm_go`）、`lp_stq_ent`；`lp_unc`、`lp_ldq_ent`；`lp_l2`、`lp_l3`、`lp_ldq_ent`、`lp_stq_ent`；`lp_wb` |
| `comb_translate`（`exe2lsu / tlb / stlf`） | STD 写入、STA / load 地址到达、DTLB 请求与响应、部分地址 CAM、MMIO load 发射 | `lp_stq_ent`、`lp_ldq_ent`；`lp_l1`、`tlb_mmu`；`lp_l1b` / `lp_cam`；`lp_ldq` 的 MMIO 挑选 |
| `comb_requests`（`dis2lsu / flush / lsu2dcache / mmio_out / check`） | 分配；flush / 误预测 / 掩码清除；DCache 读请求与 L1/L2 寄存器；store 排空；MMIO 请求；STQ 退休、停车 load 的唤醒、重放寄存器填充 | `lp_ptr`、`lp_stq`、`lp_ldq`；各模块的 flush 输入；`lp_l1b`；`lp_drain`；`lp_unc`；`lp_ptr`、`lp_wk`、`lp_rp` |

### 5.2 load 流水线：L1

1. **AGU 结果到达（L1 的第一步）**：新 load 的 AGU 结果必须同时满足"LDQ 项号对得上、`rob_idx / rob_flag` 与该项登记的相同"才被接受（`lp_ldq_ent` 里的 `ag_acc`，每项自己比较，接受后项状态置 `LS_PIPE`，写入 vaddr、dest、func3、`snap_idx / snap_flag`、LR 标记）。
2. **槽和 DTLB 口**（`lp_l1`）：L1 槽 k 就是 AGU 口 k，新 load 在自己的槽、占自己的 DTLB 口，不按接受与否压缩。重放寄存器里的 load 找空闲的槽（该 AGU 槽寄存器里没有 uop，`occ` 为 0）；重放需要 DTLB（`rp_pipe && !pa_v`：项还在 PIPE 且物理地址未知）时还要占一个 load 能用的空闲 DTLB 口（口 0..3 里没有被新请求占用的），没有就继续留在重放寄存器里。这个分配是一条走过 4 个重放寄存器的短链，用温度计码计数器（`sr_t / pr_t / ut_t`）实现：第 j 个要 DTLB 的重放拿第 j 个空闲口。STA 重放寄存器拿 STA 能用的最低空闲口（口 2、3、4 中未被新请求和 load 重放占用的）和最低的空闲 STA 槽。占用用 `occ`（flush / 误预测杀死之前），所以分配不依赖接受检查和 flush。
3. **DTLB 请求按口建**：口 q 的请求是该口 AGU 的新请求，或拿了该口的重放（`mmu_req_valid / _vaddr / _idx / _st`），请求带自己的类型（load 或 store）。响应按槽取回：槽 k 读它所用口的响应，`resp_ok = valid && entry_idx == 槽的 ldq`；命中 → LDQ 项写 `pa_v / paddr / mmio`；缺页 → 写 `pf`、`result = vaddr`；其他 → 未命中（`TLB_MISS`）。已知物理地址的重放（`need_tlb = 0`）直接用 LDQ 里存的 paddr / mmio。
4. **部分地址 CAM**（`lp_l1b` 里每个槽一个 `lp_cam`，64 个比较器，每个用 `lp_ovl`）：候选 store = 在 load 之前（`snap` 与 `head` 在 2N 标号环上的距离，被 `count` 截断）、没被取消（`suppress`）、且（地址未知且 load 不能越过它，或地址已知且重叠，重叠用页内偏移 + 大小比较）。重放且物理地址已知时，对已有物理地址的 store 改用 32 位全地址比较（读重放登记的 paddr）。取最年轻的候选（旋转到以 head 为 0 号，反向 find-first）：`cand_v / cand`。越过的地址未知 store 中比候选更年轻的存在时 `unk = 1`，写入 LDQ 项的 `spec`。（CAM 现在在 L2a，读寄存的 STQ 项 `sq`。）
5. **DCache 读请求**：`l1_launch = 槽有效 && 地址可用（命中或已知） && !mmio && !cand_v && !load_retry_busy[口]`；`dcl_req_valid = l1_launch && 该 LDQ 项在 flush / 误预测之后仍存活`（`pipe8_sel`）；`req_id = {epoch_nx, ldq}`，每次发请求 epoch 加 1，之后只接受 epoch 相同的响应。`dcblk = 命中 && !mmio && !cand_v && load_retry_busy`：不发请求，L2 按冲突停车。
6. **L1/L2 寄存器 `pl12_q[k]`**：`v`（槽有效且项存活）、`ldq`、`epoch`、`tlb`（0 命中 / 1 未命中 / 2 缺页）、`mmio`、`cand_v / cand`、`dcblk`；RTL 额外带 `paddr / voff / func3`，L2 不再读 LDQ。

### 5.3 load 流水线：L2 与 L3

1. **L2 决定**（`lp_l2`，每口一个，要求 LDQ 项仍是 `LS_PIPE` 且 epoch 相同，否则这个结果被丢弃）：缺页 → `L2_WBD`（直接完成，带缺页）；`TLB_MISS` → 停车 `RC_TLB`；`mmio` → `LS_MMW`；无候选 且 `dcblk` → 停车 `RC_DC`（等待 0）；无候选 → `LS_DCW`（等本拍或之后的 DCache 响应）；有候选 → 读候选 store 的**寄存器项**做 STLF 确认（用全物理地址）：store 已没了 / 被取消 / 地址不重叠 → `LS_RDY`（重放，此时完整比较会排除它）；还没有地址（无 va，或有 va 没有 pa 且页内偏移无法证明不重叠） → 停车 `RC_ADDR(blk = cand)`；部分重叠、或未决的 SC → `RC_HOLD`；盖住但数据没到 → `RC_DATA`；盖住且数据在 → `L2_WBD`，转发数据 = `extract_data(store 数据, 偏移, func3)`。
2. **DCache 响应**（`dcl_valid && !req_id[31]`，按 `req_id` 的低 6 位找 LDQ 项，要求项处在 `LS_DCW` 且 epoch 相同）：HIT → 直接完成（数据按 LDQ 项的 paddr 偏移和 func3 从响应里取）；该口本拍已被 L2 的直接完成占用时改为 `LS_WBP`；CONFLICT / MSHR_HIT / MSHR_FULL → 停车 `RC_DC`，等待拍数 `memcpu_pkg::replay_wait`（MSHR_HIT 和 MSHR_FULL 为 `LSU_REPLAY_WAIT_CYCLES = 4`，CONFLICT 为 0）。
3. **L3 寄存器**（`lp_l3`，原 `LP_L2[0]`，固定开）：直接完成不在 L2 同拍写回，进 L3 寄存器（项状态 `LS_WB3`），下一拍由 `lp_wb` 分配写回口、释放 LDQ 项、更新 LR 预约；被杀的 load 因为项不再是 `LS_WB3` 而丢掉。
4. **写回口分配与解耦的 WBP / SC**（`lp_wb`，`NWBP = 2`）：load 口 `p` 上 L3 直发（`wbd_v[p]`）始终拥有本口最高优先级；空白端口数 `nfree_l3 = popcount(~wbd_v)` 仅依赖寄存态。`lp_wb` 将 SC 请求预寄存 1 拍（`sc_req_v_q` / `sc_req_idx_q`，由 `alive_w`、`flush`、`mispred` 资格门控）并放到**最低优先级**（占 `wp_cnt` 之后的第 1 个空口 `fr_oh[wp_cnt]`），使 WBP 挑选完全脱离 `head_q -> rotr64 -> u_sc -> u_fr -> u_f2` 串行链。WBP 侧用 `lp_pickn #(.N(LQ), .K(NWBP))` 从 `wbp_vec` 直接挑出至多 `NWBP = 2` 个最低下标 load，输出 `wp_acc[NWBP]` 与 `wp_oh[NWBP][LQ]`；`wb_go` 直接由 `wb_go_d | (wp_oh 中已接收位)` OR 生成，消除了 `64→idx→译码` 回环。写回内容仍来自 LDQ / STQ 项；LR 写回时把物理地址写进预约。
5. **对消费者的唤醒**（`lp_wake`，`NWK = 3*NLD + NWBP = 14` 路）：`[0..NLD-1]` 为 L1 推测唤醒（由 256×2b PC 预测器门控，命中即在 L1 发唤醒）；`[NLD..2*NLD-1]` 为 L3 直发写回唤醒；`[2*NLD..3*NLD-1]` 为 L2b 已确认 STLF / L2a fallback 唤醒；`[3*NLD..NWK-1]` 为 `NWBP=2` 路 WBP 并行直醒——对 64 个 LDQ 项预先并行判断资格打包 `ent_pack = {ok, dest_preg}`，再用 `ttg_onehot_mux` 直接由 `wp_oh[m]` 选通并经 `wp_acc[m]` 门控，直驱 `lsu2iss_wake_valid/preg[12..13]`。未在 L2 直接完成时于下拍驱动 `lsu2iss_cancel`。

### 5.4 停车、唤醒和重放

1. **唤醒事件**：本拍的 STA 到达 / DTLB 结果（`ev_sta`）、STD 写入（`ev_data`）、STQ 退休（`ev_ret`）、SC 判决（`ev_sc`）。STA / STD 事件（模型 `CFG_LSU_STAEV_REG`）和广播视图（`sta_info`：STQ 项在本拍 DTLB 结果和 STD 之后的 `va_v / voff / func3 / pa_v / paddr / data_v / hold_sc / suppress / data`）先进寄存器，停车的 load 晚一拍被唤醒；退休、SC 事件和"项是否存活"的判断不晚。
2. **每项的唤醒**（`lp_wk`，每个 LDQ 项一个）：`RC_ADDR` 在 `ev_sta || ev_ret` 时对阻挡它的 store 做同样的 STLF 确认：不重叠 → `LS_RDY`；部分重叠 → 改成 `RC_HOLD`；数据没到 → 改成 `RC_DATA`；可以转发 → `LS_WBP` 并把转发值存入 `result`；仍无地址 → 不动。`RC_HOLD`：store 退休或 SC 判决 → `LS_RDY`。`RC_DATA`：STD 写入该 store → `LS_WBP`（值从那个 STD 口取）；store 先退休 → `LS_RDY`。`RC_TLB` / `RC_DC`：`rwait` 每拍减 1，减到 0 → `LS_RDY`；`RC_DC` 还可被填充事件提前唤醒：`MSHR_HIT` 且填充行号等于 load 的行号；`MSHR_FULL` 在填充事件拍，只让最低的 `NLD` 个候选（拍首已停车的）被唤醒。（原 `LP_L2[8]`，固定开）本拍刚在 L2 停车的 load 的唤醒按口（4 个单元）算，不再串在 L2 决定之后每项算一遍（等价，不改周期）。
3. **重放寄存器**（`lp_rp`）：`LS_RDY` 的项（只看拍首寄存的 RDY 位，本拍刚被唤醒的项下一拍才被挑；原 `LP_CUT[2]`，固定）按轮转指针 `rp_ptr_q` 旋转后用 find-first 挑最低的 4 个，第 j 个空闲的重放寄存器拿第 j 个；被挑中的项当拍进入 `LS_PIPE`，号码存进寄存器，指针 = 最后一个被挑中的号 + 1。下一拍寄存器里的 load 被 L1 的空闲槽消费（`rp_cons`），该项已死则清除。轮转是为了防止两个总在页表遍历上失败的 load 占满重放寄存器，让遍历的拥有者饿死（模型 `docs/LSU_PIPE.md` 第 4.3 节）。重放与新 load 没有优先级，新 load 先占槽。
4. **STA 重放寄存器**：STQ 项在 DTLB 未命中时置 `trp`；`lp_rp` 在这些项（且存活）里也用轮转指针（`srp_ptr_q`）找"不小于指针的第一个，否则全体第一个"，装进 `srp`，下一拍拿到空闲 STA 槽和口就重新请求 DTLB（只有仍有 `va_v && !pa_v && !pf` 的才请求）。

### 5.5 STQ：分配、STD / STA、提交、退休

1. **分配**（`lp_ptr`）：第 i 个 store 请求落在 `head + count + (它前面的请求数)`（前面的请求数是 popcount），表项被整体改写；`count` 增加。
2. **STD**：STD 口 k 写入"STQ 项号相同且 `rob_idx / rob_flag` 与登记相同"的项（`sd_hit`），置 `data_v`；若物理地址已有，置 `wbp`（STA 完成待发）。
3. **STA**：同样要求 ROB 号匹配才接受（`sa_acc`），写 `va_v / vaddr / func3 / lrsc / dest_preg`、清 `pa_v / paddr / trp`，本拍就进入 CAM 视图（旁路）。DTLB 结果：命中 → `pa_v / paddr / mmio`（数据已到则 `wbp`）；缺页 → `pf`，`wbp`（不带数据完成）；未命中 → `trp`。
4. **STA 完成**（`lp_wb`）：`wbp && alive` 的非 SC 项里取最老的 3 个（从 head 起旋转后取最低 3 个），经 `lsu2exe_sta_wb_req_*` 报给 EXU / ROB，置 `wbd`；SC 项走空闲的 load 写回口，结果 0（预约有效且地址相同，成功）或 1，缺页时 `result = vaddr`。
5. **提交接受**（`lp_ptr`，纯 FF 预取并行形式）：提交口里的 store（type 6，或 type 18 且 `amo_op != LR`）在 STQ 里连续占据 `commit_ptr + 0..k`，`lp_ptr` 用纯 FF `commit_ptr + 0..7` 预取 `wbd_win` 与前缀 AND `wbd_pfx`，经 `ttg_first_set` 判 `first_ok`、`ttg_popcount` 算 `n_m = first_ok ? min(n_cm_st, n_wbd_ok) : 0`，并由纯 FF `commit_ptr + 0..7` 译码输出 `cm_go`（SVA 校验同组下标连续）；`stq_free_d` / `tail_tag_d` 拆分为 `norm`（`al_oh` 5 路独热选通）、`flush`、`mispred` 并行通路。被接受的项置 `cmt`；若同拍 `rob_flush_now` 或是失败的 SC，则同时 `suppress + done`（不写出）。
6. **退休**（`lp_ptr`）：队首起最多 4 个 `done` 的 store 离队（只看拍首寄存的 `done`、`ccount`、`count`，原 `LP_CUT[1]`），`head` 前进，`count`、`ccount` 减少，产生 `ev_ret`。
7. **缺页 store**：随 ROB 的 flush 提交，被 `rob_flush_now` 变成 `suppress + done`，不会写出。

### 5.6 已提交 store 的排空（写缓冲）

1. **资格**（`lp_stq_ent` 的 `d_elig / d_rdy`）：`win13` 窗口内（只看拍首已提交的，原 `LP_CUT[13]`）、已提交、未 `done`、未在途（`iss`）、不在 MMIO 总线上（纯 FF `d_elig = win13 && ent_q.cmt && !ent_q.done && !ent_q.iss && !ent_q.mmw`）。`rwait` 每拍倒数（纯 FF 预计算 `rw_dec_val`），`d_rdy = rwait <= 1`。MSHR 填充事件只唤醒拍首已不在途（`!ent_q.iss`）的 `MSHR_HIT`（同行）或 `MSHR_FULL`（`full_elig` 经 `u_fhi`/`u_flo` 挑选最老的 `NST` 项后再由 `fill_v` 门控），与同拍 `dcache2lsu_store_resps` 严格互斥解耦；`MSHR_FULL` 的清零排空要晚一拍才看到（原 `LP_CUT[4]`）。
2. **写缓冲**（`lp_wbuf`，`NWB = 4` 项，每项最多 2 个同一缓存行（`paddr[31:6]`）的 store，第一个是领头者，第二个是跟随者）：
   - **发送决定只读寄存器**：项有效、尚未发出、里面所有 store 都 `d_rdy`、没有被更老的有效项按字节重叠挡住（只比项与项之间），则候选；候选按年龄（年龄矩阵 `lt_q`）依次拿空闲的 DCache store 口（口 0、1 里没有 `store_retry_busy` 的，`NDR = 2`）。请求带领头 store 的地址、对齐后的数据、字节使能和 `req_id = 领头 store 的 STQ 号`；有跟随者时 `req_l2` 带第二个 store。发送时 STQ 项置 `iss`，跟随者记下 `mf / ml`（跟随的是哪个领头者），领头者的响应就是它的响应。
   - **插入在发送决定之后**：已提交且还没被缓冲处理过的 store（`cmt && !wbi`）取最老的 4 个（`NINS`），在一级并行逻辑里处理（原 4 级 `lp_wbstep` 已拍平进 `lp_wbuf`）：MMIO 或已 `done` 的直接标为已处理，不进缓冲；能并入"本拍刚新开的那一项"（同一行、可合并（不是 LR / SC）、该项还没有第二个 store）就并入；否则在空闲项里新开一项；缓冲满则本批停止，后面的 store 留在 STQ 里等。（并入寄存的、拍首已有的尾项这条路径被去掉了，因为它依赖较晚的发送决定，对应模型 `CFG_LSU_WBMERGE_REG = 1`。）
   - **响应**：领头者的响应 HIT → 项释放，STQ 里领头者和跟随者变 `done`；其他 → 项变回"等待"，store 按 `rtype` 设等待拍数后重发。
3. **MMIO store**（`lp_drain`）：只有队首、`d_elig`、是 MMIO 且未缓存单元空闲时，拿未缓存单元，STQ 项置 `mmw`。

### 5.7 访存相关性推测（`lp_rawq[64]` 独立旁路 + ROB `flush_self` + LSU Store Sets）

1. **按 Store Set 选择性越过未知地址 store**：`can_spec[p] = !pl12[p].lrsc && (owns_rawq[p] || rawq_free_v[p])`。load 在 L2a `lp_cam` 中仅被"同 Store Set"的地址未知老 store 阻塞（`ld_ss_v && sq[j].ss_v && ld_ssid == sq[j].ssid`），其余地址未知老 store 直接越过。若存在比候选 `cand` 更年轻的被越过未知 store（`cam_unk == 1`），则写入旁路 `lp_rawq[64]`（从 `~rawq_v_q` 经 `lp_pickn(64→4)` 分配或复用已拥有槽位），记录 `paddr / func3 / snap_idx / snap_flag / spec_lo_tag / mdp`，并在 `ReplayQueue` 项中记下 `rawq_v / rawq_idx` 以便重放复用。若 `cand` 是被 Store Set 阻塞的未知 store，置 `mdp_blk = 1` 以待确认反馈。
2. **首次写回即完成并释放 `ReplayQueue`**：load 首次写回即直接完成 ROB 条目并释放 `ReplayQueue[24]` 槽位（无二次写回、无 `LS_SPD` 留置），极大降低重放队列占满率；后续 RAW 违例跟踪完全由旁路 `lp_rawq[64]` 承担。
3. **Post-DTLB 1 拍寄存 32 位 PA 违例检查（`sta_chk_q` + `lp_rawq`）**：STA 在 `tlb_in_stq` 命中 DTLB 时，将 `{v, stq, rob_idx, rob_flag, paddr, paddr_p1, paddr_m1, func3, mdp}` 寄存入 `sta_chk_q[NST]`；下一拍纯 FF→FF 对所有 `q_q[r].v && !q_q[r].vio && !l2a_reuse[r]` 的 `RawQueue[64]` 项做 32 位 PA 重叠比较（`rel32_pre_s`，要求 `spec_lo <= sc_rank < older_r`）。命中即置 `vio`、记 `vio_smdp`、标记 `lp_mdp.trn_q[r]`，并由每 STA 口独立的 64→1 8 位年龄锦标赛树选出最老违例 load，经 `lsu2exe_vio_req[NST] → exu_ctrl_wb_rob` 1 拍寄存后送 ROB 置位 `flush_self`（该 load 到达 ROB 队头时冲刷自身并从本 PC 重取）。
4. **旁路项释放**：未违例项在"没有比它老的未译码 store"（`!unk_any || older_r <= unk_rank`）时释放；已违例项在 `lp_mdp` 消费其训练位（`!mdp_trn_d[r]`）时释放；全局 flush 或年轻于 mispred 时立即清零。
5. **Store Sets 预测器与动态置信度（`lp_mdp`）**：`ssit_ld`（512 × 10b）与 `ssit_st`（512 × 6b），无周期清表，单写口每拍最多写 1 条：
   - **优先级 1（违例训练 `trn_q[64]`）**：取最低存活违例 `RawQueue` 项，按 `(rawq.mdp, rawq.vio_smdp)` 分配或合并 SSID，并将 load `conf` 饱和 `+8`（上限 15）；
   - **优先级 2（置信度反馈 `fb_v_q / fb_hit_q [24]`）**：被 Store Set 阻塞（`mdp_blk = 1`）的 `ReplayQueue` load 在 L2b 或 `RC_ADDR` 唤醒时确认真依赖（`+3`）或误等待（`-1`）。

### 5.8 MMIO 与 LR / SC

1. **未缓存单元**（`lp_unc`）：同时只有一个 MMIO 请求。MMIO load：LDQ 项在 `LS_MMW`（拍首已在该状态）、是 ROB 里最老的未完成指令（`rb_hi_*` 优先，否则 `rb_head_*`）、它的 STQ 快照等于 STQ 头（前面没有未退休的 store）、单元空闲 → 拿单元，项变 `LS_MMR`；外设响应到达（`peripheral_resp_is_mmio && 单元有效`）→ 数据进 `result`，项变 `LS_WBP`（该拍就可以被写回，原 `LP_CUT[17]`，固定）。MMIO store：见 5.6。请求输出 `peripheral_req_is_mmio = periph_ready && valid`。flush 只保留还在窗口内且在总线上的 store；误预测杀死对应的 load（项已空）或窗口外的 store。
2. **LR / SC**（`lp_rsv` + `lsu_lrsc`）：一个预约寄存器（有效、32 位物理地址、`rob_idx / rob_flag`、推测位 `spec_q`）。LR 写回时（L3 路径或 WBP 路径）置位，地址 = LDQ 项的 paddr；任何 SC 完成都清；任何 load 或 store 缺页（`pf_any`）清；误预测时若预约仍是推测的且比被预测错的分支更年轻则清；提交后 `spec_q` 清零。SC 的成功判定取拍首寄存的预约（地址相等且有效）；失败的 SC 被 `suppress`，不写出。

### 5.9 flush、误预测、掩码清除

- `rb_flush`（已晚一拍）：所有 LDQ 项清空；STQ 的 `count` 保留 `min(ccount, count)`（已提交的 store 必须写出）；重放寄存器里的死项清除；未缓存单元只保留还在窗口且在总线上的 MMIO store。**本拍刚做出的** flush 决定（`rob_flush_now`）只用于上面 5.5 第 5 点。
- `dec_bcast_mispred`（不晚）：LDQ 里比 `dec_bcast_redirect_rob_idx/flag` 更年轻（9 位 `{rob_flag, rob_idx}` 循环年龄比较）的项清空；STQ 在第一个更年轻的项处截断（已提交的不会被截，因为提交的 store 都比任何还没解决的分支老）；预约、重放寄存器同样处理。
- 被杀的 load 在 L1 / L2 里的结果由"项不再是期望状态"或 epoch 不符丢弃；残留的 DCache 响应同样靠 epoch 过滤。

## 6. 关键路径与深度

单模块综合（通用门代理，`SYNTH_ABC` 的结构深度，提交 312e6f8 说明里是 no-dc2 代理）：`lsu` **100 层**。最长路径（协调者给的实测）：LDQ 项状态 → L1 重放分配（`rp_need → rp_ok` 这条走过 4 个重放寄存器的链）→ L1 的 CAM（`lp_cam`、`lp_ovl`）→ DCache 请求的 `req_id`。在最近几次修改之前，最长路径是另一条：LDQ / STQ 的提交窗口 → 写缓冲插入链（已被下表的 `lp_wbstep` 等改动去掉）。

从代码读出的其他长链（**未综合验证**）：

| 链 | 从代码读出的路径 |
| --- | --- |
| AGU → DTLB → STQ | EXU 的 AGU 结果 → 每口的 vaddr 选择（`lp_l1`）→ `tlb_mmu`（单模块 67 层）→ `tl_s` → `lp_stq_ent` 的 `paddr8 / wbp8` → `vw`；之后进 STAEV_REG 寄存器（链在这里被切断） |
| 停车 load 的唤醒 | 寄存的 `sta_info_w` → `lp_wk` 的 `stlf_confirm` → `ew` → `lp_ldq_ent` 的 `st9` → `rdy9` → `lp_rp` 的旋转 + 4 次 find-first → `rp_pick` → LDQ 状态 |
| L1 CAM | 槽的 `vaddr / func3`（经重放分配选出）→ 64 个 `lp_ovl` → `hit` → 旋转 + `lp_ffs_p` → `cand_v / cand` → `l1_launch` → `dcl_req_valid / req_id` |
| 提交与 STQ 窗口 | `cm_valid / cm_stq_idx` → `lp_ptr` 的 `cm_match` → `ccount_cm` → `count_flushed` → 各窗口向量；原 `LP_CUT` 的 B、R、12、15、13 位对应的写法（现已固定）把这些链改成只读寄存器 |
| 写回 | `sq` → `lp_wb` 的 `lp_pickn` → 写回口选择 → `wb_result` |

本分支里降深度的改动（均不改变周期，周期等于对应的模型参考表）：

| 改动 | 提交 | 作用 |
| --- | --- | --- |
| L1 槽 k 就是 AGU 口 k | `1597a66` | 重放按空闲槽 / 口分配，不再等接受检查（含 flush） |
| STAEV_REG | `c24861f` | STA / STD 事件和广播视图先进寄存器，切断"DTLB 结果 → STQ 更新 → 唤醒确认"的链 |
| 按 AGU 占用分配重放 | `e49618c` | 重放的槽 / 口分配看 `exe2lsu_*_req_occ`（flush / 误预测杀死之前） |
| load 授权按空闲数 | `64a908e` | 分派 / `lp_ptr`：load 授权只看空闲数，flush / 误预测周期的 STQ 指针更新用寄存的 `count` 和 `br_mask`，请求前缀数用 popcount |
| `lp_l1b` 的 CAM 读 `paddr_reg` | `0a522a6` | 全地址比较读重放登记的 paddr，去掉从 DTLB 响应到 CAM 的从未真正用到的结构路径 |
| `lp_ptr` / `lp_rp` | `7ddf8df` | 提交接受从"第一个命中提交指针的 store"出发；STA 重放挑选不旋转请求向量 |
| `lp_wbstep` | `ed53054` | 写缓冲只并入本拍新开的项（模型 `CFG_LSU_WBMERGE_REG`） |
| `lp_ovl` | `312e6f8` | load 的高位地址同时与 store 的高位和它的邻居（+1、-1，由 store 侧算好）比较，late 的 load 一侧没有前缀；`lsu` 106 → 100 |
| DTLB 口按物理口建请求、重放分配用温度计码 | `5433a62` | `lp_l1` 深度代理 56 → 46（该提交说明） |

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- DCache 响应看门狗（`wd_t`，62 拍后重发）：RTL 没有，所以参考周期用 `LSU_PIPE_NOWD=1` 生成（`scripts/linux_gate.sh` 的 `TM_ENV` 默认值也是它）；RTL 靠 DCache 的 `*_retry_busy` 位避免饿死；
- `miss` 字段和 `lsu2rob.tma.miss_mask`（TMA 统计）；统计计数器、调试打印（`print_events`，RTL 有 tb 里的对应打印 `SOC_TB_LSUEVT`）；
- 访存推测的"陈旧值"功能路径（`MsData`、`ms_ldq_ / ms_stq_`、`atnt`、`cam_val`）：模型没有真实数据，要从功能模型的事实里补；RTL 数据是真的，不需要；
- `comb_commit_store`（给外设模型看已提交 store）：只在模型里；
- `MemDepPred` 的 PC 哈希在模型里由 LDQ 项的 `pc()` 算；RTL 在 `ftq_ibuf` 里算好随分配送进来（`dis2lsu_ldq_mdp`，表达式与模型 `MemDepPred::idx` 相同）；
- 模型里 `dis2lsu` 对 `stq_flag` 和 `count >= STQ_SIZE` 的检查（跳过分配）：RTL 没有，分派按 `lsu2dis_*` 给的尾和空闲数分配（依据是 docs/analysis/lsu-pipe.md 第 6 节，"不可达"这个判断本文没有重新验证）。

RTL 与模型保持一致的细节（读模型时容易误判为 bug）：

- 违例检查包含停车（`LS_RPW`）的 load：停车的 load 被唤醒后直接从阻挡它的 store 转发，不再过一遍 CAM，所以会漏掉它越过的更年轻的 store，检查必须覆盖它；
- `rb_flush` 和 `FLUSH_REG`：LSU 里其他模块用晚一拍的 flush，store 提交限定用本拍的 `rob_flush_now`；
- 重放的槽和口分配看 AGU 的占用，不看接受结果，模型对应 `ExeLsuReqEntry::raw`。

配置相关：RTL 的参考周期表是 `scripts/ref_cycles.txt`，由 `scripts/regen_refs.sh` 用模型的默认配置（不带 `-D`）生成；模型默认配置就是 RTL 配置（如 `CFG_LSU_AGU_SHARED = 2`），原来的 `CFG_FLUSH_REG`、`CFG_LSU_SLOT_FIXED`、`CFG_LSU_STAEV_REG`、`CFG_LSU_WBMERGE_REG` 等开关在模型里已固定成现行行为。RTL 的 `LSU_AGU_SHARED` 等在包里是常量，不是可选路径；`ttg_cfg_pkg.sv` 由 `make cfg`（`harness/tools/gen_cfg_pkg.py`）从模型 `include/config.h` 生成。

在代码里看到的可疑点（只记录，没有改）：

- `lp_l1.sv` 文件头注释仍写"accepted AGU loads are compacted into the first load slots"，与现行的"槽 k = AGU 口 k"不符；
- `lp_pkg.sv` 的常量 `NDC`（"committed-store drain candidates"）没有任何地方使用；
- `lp_stq_ent.sv` 末尾 `ent_q.rwait <= dr_pick ? rw13 : rw13;` 两个分支相同；
- `lp_dis_st_t.func3` 恒为 0（`lsu.sv` 写 `'0`），STQ 项的 `func3` 在 STA 到达时才被真正写入；`lp_dis_ld_t.wait_b` 在 `lsu.sv` 里写 0，之后被 `lp_ms` 用等待表位覆盖；
- （已处理，2026-11-29 清理 D）`lp_ffs.sv` 与 `ttg_first_set` 功能相同，实例已全部改用 `ttg_first_set`，`lp_ffs.sv` 已删；`lp_l3.sv` 的文件头仍以"原 `LP_L2` 的某一位"说明来历；
- `lp_mdp.sv` 只有一个训练口，而 `RTL_MEMSPEC_NOTES.md` 写的是两个（该文件是分支记录，已过时）；
- 模型里 `PLdq.illegal`（F/D 的非法 load）和写回的 `illegal_inst`、`is_mmio`：RTL 的 LSU 没有对应字段，F/D 非法指令在 RTL 里的处理在别处（`ren` / `dispatch` / `csr` 里有 `illegal`），本文没有核对 LSU 是否需要这一位；

未核对（继承自旧文档，或来自旧分析文档、本次没有在代码里验证）：

- DCache 一侧为分级 LSU 做的两处改动（隐藏重试口的 bank 授予顺序、`rty_valid_q` 输出）：来自 docs/analysis/lsu-pipe.md 第 3 节，本文只核对了 LSU 一侧使用 `*_retry_busy`；
- 原 `LP_CUT` 中不属于模型七个冻结位（B、R、D、F、G、H、FM）的各位"周期等价、只为深度"：来自 `lp_pkg.sv` 注释和 lsu-pipe.md，本文逐位读了它们的位置，没有逐项证明等价；
- 旧文档 `docs/modules/lsu.md`（旧 LSU 的设计笔记）的全部内容没有采用。

## 8. 验证

- **最新整核门禁（2026-12-01，`rtl/store-set`，EXP-077）**：`lint.sh`（41 目录）+ `lint_chip.sh` + `lint_soc.sh` 0 警告/0 错误；新增定向测试 `programs/directed/memspec_storeset.S`（旧 `2,244` → 新 `1,827` 周期 **−18.6%**，strict FM 895/895 PASS，0 SVA 报错）；`SOC_FM=1 SOC_SVA=1` `fm_gate.sh` **78/78 PASS（0 周期差）**；随机上电门禁（`SOC_XINIT_UNIQUE=1 -DSYNTHESIS RAND_INIT=42`）**78/78 PASS（0 周期差）**；`soc_gate.sh` **11/11 PASS**；`rv64gc` Linux 26 窗（`s01..s26`，8 线程静态 `core_tb`）：**26/26 PASS、0 FAIL、132.60M 指令 0 FM 差、PT/UP 100% 逐拍全等**；**12nm PDK 9T Tier 1（`ssg_v0p72_-40c_ccs`, `0.50 ns`, `PT_LINK_STATUS=1`）**：`lsu` **`WNS −1.36 ns`（vs `main` `−1.38 ns`, +0.02 ns）/ `59` 级（vs `60`）/ `403,523 µm²`（vs `339,132 µm²`, `+64.4k µm²`）/ `45,978` FF**，`lp_mdp` 独立 `34` 级 / `−0.65 ns` / `41,133 µm²` / `8,389` FF（完全退出 `lsu` 顶路径）。
- **整核门禁（EXP-072 历史基线）**：`lint_chip` & `lint_soc` 0 告警；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1` `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 全通；Linux 26/26 窗对齐；28nm PDK Tier 1：`Total Area = 1,049,909.78 µm²`、`WNS = −0.89 ns`。
- **整核门禁**：`scripts/fm_gate.sh <soc_tb> <outdir>`，77 个程序（`scripts/ref_cycles.txt`），每个程序在 RTL SoC 上做逐条提交对功能模型的检查，周期对比参考表（模型同配置生成）。访存相关的程序有：`atomic-boundary`、`dcache-conflict-writeback`、`dcache-mshr-pressure`、`directed/memspec_addr / memspec_data / memspec_pf / memspec_vio`（`programs/directed/`，推测、缺页 load 的目的寄存器、违例重放）、`load-store-aligned`、`memory-boundary`、`memory-stress-small`、`pf-stress`、`stlf-overlap-boundary`、`timer-mmio`、`trap-precise-store`、`unalign`、`coremark`、`dhrystone`。最近一次改 LSU 的提交（312e6f8）的说明写 67/67、周期相等。本次没有重跑。
- **SVA 断言与覆盖（`SOC_SVA=1`）**：`sva/sva_lsu.sv` 通过 `bind` 挂载至 `lp_core`（零综合污染），检查 `count_q <= SQ`、`ccount_q <= count_q`、`o_stq_free`/`o_ldq_free` 上界、`o_committed_store_pending == (ccount_q != 0)`，并带 5 个功能 cover（STQ 满、LDQ 满、已提交 store 挂起、MMIO 活跃、LR/SC 保留位有效）；定向测试已补 `programs/directed/lsu_wbp_stlf.S`。
- **Lint**：`scripts/lint_chip.sh`（整芯片 Verilator -Wall），提交说明里写 0 告警；`scripts/lint.sh rtl/backend/lsu` 逐目录。
- **Linux**：`scripts/linux_gate.sh`（从复位启动，RTL 对模型，PMU 序列和 FM 检查，约 1.4 亿周期，用 `scripts/build_soc64_linux.sh` 的 4 线程 testbench）；`scripts/linux_segments_cmp.sh`（检查点窗口，RTL 对模型，较快的 Linux 门禁）。
- **定位工具**：testbench 的 `SOC_TB_LSUEVT=1` 打印每拍的 LSU 边界事件（写回、DCache 请求、DTLB 请求等，`tb/soc/soc_tb.cpp`），与模型的 `LSU_PIPE_EVT` 同格式；`scripts/first_diff.sh`（第一处提交 / 周期分歧）、`scripts/align_check.sh`（PMU 序列对齐）。
- **没有模块级的独立测试**：旧体系的 trace 回放 + 随机 trace + 变异检查已随 `spec/` 一起退役。`lp_ovl.sv` 原文件头写着"对 `rel12 / rel32` 做过随机等价测试"（提交 312e6f8 的说明写 20M 向量），但这个测试不在仓库里（`tests/` 下没有）；2026-11-29 清理 D 的新旧对比（2M 随机向量 + 28.7 万结构化向量，`rel12`、`rel32_pre_s / _l`、`stlf_confirm_pre_s / _l`、`lp_ovl` W = 12 / 32，0 差异）也只在会话草稿目录里。**待补**：`lp_ovl`（新旧并排随机）、`lp_cam`（对模型 `stq_cam`）、`lp_wbuf`（对模型 `wb_insert`）、`lp_rp`（重放分配）各一个独立的随机测试，后续改深度时用；MMIO、LR / SC、缺页 store 的定向程序（`tests/rv64/mmio64.c` 是 rv64 MMIO 定向程序，但不在 fm_gate 的 67 个程序里，是否有脚本在跑它本文没有核对）。

## 9. 参数与开关速查

`LSU_MDP_BITS`、`LSU_MDP_SSID_BITS`、`LSU_MDP_CONF_BITS`、`LSU_AGU_SHARED`、`LSU_AGU_COUNT`、`LSU_REPLAY_WAIT_CYCLES`、`LDQ_SIZE`、`STQ_SIZE`（`ttg_cfg_pkg`）；`NRP`、`NDR`、`NRET`、`NWB`（`lp_pkg`）；`NINS`（`lp_wbuf`）。

**写死的行为（原 `LP_CUT` / `LP_L2`）**：这两个常量在 EXP-069（9eb22e8，2026-11-26）删除，删除时取值 `LP_CUT = 262143`（0 到 17 位全 1）、`LP_L2 = 1915`，对应的行为全部固定写进代码，没有开关。下面两张表按原来的位号列出这些固定行为，便于对照旧提交和模型。

原 `LP_CUT`：18 个关键路径切点，全部为开。名字取自原 `lp_pkg.sv` 的注释和代码位置；模型把其中七个改变周期的切点冻结成固定行为（B、R、D、F、G、H、FM，模型的位号与 RTL 的位号不同），其余为 RTL 单独的切点（周期等价，只为深度）。

| 位 | 名 | 作用（位于） |
| --- | --- | --- |
| 0 | B | 唤醒确认用拍首存活窗口去掉本拍退休（`lp_core` 的 `alive_post` 入参） |
| 1 | R | STQ 退休只读寄存的 `done / ccount / count`（`lp_ptr`） |
| 2 | D | 重放寄存器只挑拍首寄存的 RDY 位（`lp_ldq_ent` 的 `rdy9`） |
| 3 | F | WBP 写回只挑拍首寄存的 WBP 位（`lp_core` 的 `wbp_sel`） |
| 4 | G | 排空看不到本拍 MSHR_FULL 唤醒（`lp_stq_ent` 的 `rw5g`） |
| 5 | E1 | 重放寄存器的项状态检查用寄存值（`lp_core` 的 `rp_pipe`） |
| 6 | A | 提交接受的并行形式（`lp_ptr`） |
| 7 | E2 | 重放寄存器清除用 `kill_cur`（`lp_rp` 的 `empty8` 入参） |
| 8 | C1 | 误预测不截已提交 store（`lp_ptr`） |
| 9 | C2 | 本拍提交的 store 没有重放等待（`lp_stq_ent`、`lp_ptr` 的 `win4`） |
| 10 | E3 | MMIO 发射用 `st3`（`lp_ldq_ent` 的 `mmw_ok`，被原 `LP_L2[5]` 的行为覆盖） |
| 11 | E4 | 唤醒作用于 `st3 && !kill_cur`（`lp_ldq_ent` 的 `rpw_a`） |
| 12 | E5 | `alive_post` 不过计数链（`lp_ptr`） |
| 13 | H | 排空只看拍首已提交的 store（`lp_ptr` 的 `win13`、`lp_stq_ent`） |
| 14 | E6 | 未缓存单元的 load 空判断用 `kill_cur`（`lp_core`） |
| 15 | E7 | `alive_fl` 不过计数链（`lp_ptr`） |
| 16 | E8 | epoch 和 `pipe8` 用 `~kill_cur`（`lp_ldq_ent`、`lp_core`） |
| 17 | FM | 本拍 MMIO 响应的 load 本拍可写回（`lp_core` 的 `wbp_sel`） |

原 `LP_L2`（1915 = 位 0、1、3、4、5、6、8、9、10 为 1）：为 1 的位是现在写死的行为；位 11（R）为 0，删除时连同它的 `rel12s / rel32s` 一起删掉了。

| 位 | 名 | 删除时的值（= 现在的行为） | 作用 |
| --- | --- | --- | --- |
| 0 | a | 1 | L3 寄存器：L2 的直接完成晚一拍写回 |
| 1 | a2 | 1 | 从 L3 寄存器或 WBP 写回的 load 在写回请求的同一拍唤醒消费者 |
| 3 | d | 1 | L2 推测唤醒（L1D Hit 及 `data_v=1` 的 STLF 候选），下一拍未直接完成则寄存取消 |
| 4 | F | 1 | 本拍刚得到 MSHR_FULL 的 load 不被本拍的填充唤醒 |
| 5 | M | 1 | 本拍在 L2 变成 `LS_MMW` 的 MMIO load 晚一拍发射 |
| 6 | S | 1 | 每拍最多一个 SC 完成 |
| 8 | W | 1 | 本拍停车的 load 的唤醒按口算（等价） |
| 9 | P | 1 | `lp_ffs` 用对数深度的前缀或（等价；`ttg_first_set` 本来就是） |
| 10 | T | 1 | `lp_ptr` 误预测截断的第一个命中不带 count 掩码（等价） |
| 11 | R | 0 | STLF 确认的晚到 store 地址比较改用阈值形式（`rel12s / rel32s`） |

## 10. 变更记录

- 2026-12-18（`rtl/lsu-micro-wcb`，Opt-4B G3 Round-2 时序与验证加固，0 周期变化）：`lp_rp.sv` 新增 `sq_vaddr` one-hot 预锁存 `srp_vaddr_q`，`lp_core.sv` 利用已注册不变量令 `srp_ok = srp_v_q`、`rp_pipe = rp_v_q`（附带 SVA 断言保护），消除 `srp_stq_q / rp_ldq_q` 64:1 选通链，12nm PDK 正式 Tier-2c `lsu` 最差 WNS 收敛至 `−0.7903 ns`（优于基线 `−0.7944 ns` `+4.1 ps`，DRC `0/0/0`）；新增独立参考模型随机对拍与故障注入测试 `tests/lp_l2_eq/`（100,064×2 拍 0 差 + 3/3 故障检出）。
- 2026-12-18（`rtl/lsu-micro-wcb`，Opt-4B 后提交 4×64B Micro-WCB + DCache Store 口裁剪 `3→1`）：新增 `lp_wcb.sv`（4×64B VIPT `2b vcolor` 安全写合并缓冲，`THRESH=0`、`DRAIN=1`、`ENQ_W=4`、`MAX_ALLOC=1`、`NO_DUP_LINE=1`、6-FF 年龄矩阵、纯拍首 `pcur` 入队与 `dcs_replay` 解耦、L2a 查表 + L2b 4 路前递 + `RC_SBUF` 部分/跨行重叠等待）替换 `lp_wbuf.sv`；`lp_ptr` 支持 `wcb_enq_pop` 原子 STQ 退休；`lp_stq`/`lp_stq_ent` 删除全部 `iss/rtype/rwait/wbi_q/mf_q/ml_q/u_fhi/u_flo`；`lp_out` 扩展 `o_committed_store_pending = (ccount_q != '0) || wcb_any_valid`；DCache store 接口缩为 `DCACHE_STORE_PORTS = 1` × 512b 行数据 + 64b 字节使能（删除 `DST_L2_W`）。
- 2026-12-02（`EXP-081`，核心时序 Wave 2）：① **0 周期三连优化**：`lp_ms` 去掉 `rotr64` 改 `head_ge_q` 拆分，`lp_cam` 改用 `head_ge_q & alive_w`，`lp_ldq_ent` 的 132 份 `extract_data` 下移至 `lp_wb` 4 个写回口；② **切掉 `g_l2w[0..3].u_wk`**：同拍刚在 L2 停车的 load 不再于本拍进 `lp_wk`，改为下拍由寄存 `LS_RPW` 唤醒（`lp_ldq`/`lp_ldq_ent`/`lp_wk` + ABA 安全 `older_n` + `pa_v`/`data_v`/`sc_ok` 电平兜底），同步将 `PL12_TLB_MISS` 直转 `L2_RDY`（bloom 重放 `cause = RC_DC`），模型 `LsuPipeRequests.cpp`/`LsuPipeWriteback.cpp` 同步；③ **解耦 MMIO 环路**：`lp_unc` 导出 `unc_valid_q` 接 `lp_core`/`lp_drain`，切断 `mmio_store_issue` 组合环；④ **全模块清零 `rotl64`/`rotr64`/`<< count`/64b `popcount`**：`lp_ptr` 新增寄存 64-bit `alive_q`/`cmt_q`（附 SVA 等价断言）+ 4 路译码 `ev_ret` + `head_ge_q` 拆分 `mispred`，`lp_stq` 改 `head_ge_q` 拆分，`lp_out` 改 8-bit `ld_free_v` 计数（0 周期变化）。12nm PDK 真实 DC（`0.50ns`）：`lsu` 关键路径 **`1.08 → 0.91 ns`**（WNS `−0.65 → −0.54 ns`，38→35 层，~**1.02–1.10 GHz / +10.2% Fmax**），TNS **`−19.9%`**，面积 **`290.9k → 271.0k µm²`（−6.8%）**。
- 2026-12-02（`rtl/be-timing-w1`，后端时序 Wave 1a）：① `lp_ptr` 导出随 `head_d` 更新的 `head_ge_q`（`>= head_q` 掩码），`lp_wb` 删除 64-bit `rotr64`/`rotl64` 桶形移位器，改用 `head_ge_q` 拆分为 `hi/lo` 路并行 `lp_pickn` / `ttg_first_set`（0 周期变化）；② `lp_wake` 将 256×2-bit `l1_hit_pred_q` 训练推迟 1 拍（先寄存 `train_en_q`/`train_hit_q`/`train_pc8_q` 再于下拍更新预测器表，切分 `u_ptr/lp_cam → wbd_v → l1_hit_pred_q`，模型 `RealLsu::l3_register` 同步延迟 1 拍）；③ `lp_rp` 将 `trp_vec` 脱离 `alive_post` 改为 `trp_v & alive_w` 并在 `flush || mispred` 时阻断 `srp_take_any`（模型 `RealLsu::fill_replay_registers` 同步门控；`lp_core` 加 SVA 断言 `!(trp_v & ev_ret)`），且 `trp_ge_q` / `rp_ge_q` 改为直接基于 one-hot pick 的 6 级并行前缀 OR 算得（消除 `64'(-1) << ptr_d` 移位器）。

- 2026-12-01（`rtl/store-set`，EXP-077）：落地 **LSU 512 项 Store Sets（`ssit_ld` 512×10b + `ssit_st` 512×6b + 4-bit 饱和置信度，无周期清表）+ 1 拍寄存 Post-DTLB 32 位 PA 违例检查（`sta_chk_q[NST]` + `rel32_pre_s` + 7-bit `spec_lo_tag` 下界，零 `isu.sv` 改动）**；参数 `LSU_MDP_BITS=9 / LSU_MDP_SSID_BITS=5 / LSU_MDP_CONF_BITS=4` 由 `trace-model/include/config.h` 经 `make cfg` 自动导出；`lp_stq_t` 新增字段置于 MSB 保持 `core_tb.cpp` LSB 位序不变；`lp_ldq_ent.sv` 增加 `spec => pa_v` SVA 断言。SPEC06 INT 386/386 Geomean IPC **`+3.22%`**（`dhrystone −10.49%`）；`lint` 0、`fm_gate` **78/78**（含新定向测试 `memspec_storeset`）、随机上电门禁 **78/78**、`soc_gate` **11/11**、Linux 26/26 窗（132.60M 指令）PT/UP 100% 全等；12nm PDK Tier 1：`lsu` WNS `−1.38 → −1.36 ns`（**+0.02 ns**，60→59 级），面积 `339.1k → 403.5k µm²`（`+64.4k µm²`），`lp_mdp` 独立 `41.1k µm²` / 34 级。文档已核对：`lsu.md`。
- 2026-11-29 清理 E：改名 `lsu.sv` 的 `ldrb_w` / `strb_w` → `ld_rbusy_w` / `st_rbusy_w`（retry busy，不是字节使能）；`lp_ldq_ent` / `lp_ldq` / `lp_core` / `lp_l3` / `lp_wake` 的状态译码线 `pipe_r` / `wb3_r` / `wbp_r` → `pipe_st` / `wb3_st` / `wbp_st`，`dead_r` → `kill_cur`（本拍 flush / 误预测杀掉该项，接 `lp_unc.ld_empty` 与 `lp_rp.empty8`）；`peripheral_req_mmio_fun3` → `peripheral_req_mmio_func3`；`LSU_PEPLAY_WAIT_CYCLES` → `LSU_REPLAY_WAIT_CYCLES`（模型 `config.h` 与 `ttg_cfg_pkg` 同步）；`rob_commit_commit_entry_*` → `rob_commit_*`（如 `rob_commit_valid`、`rob_commit_uop_type`）；`lsu2exe_{,sta_}wb_req_valid` / `_wb_req_uop_*` → `lsu2exe_{,sta_}wb_valid` / `_wb_uop_*`（只改名字，周期不变）。
- 2026-11-29 清理 D：去重（周期不变）。`lp_rob_younger` 删除，`lp_ptr`、`lsu_lrsc`、`lp_ldq_ent`、`lp_wake` 改用 `ttg_util_pkg::ttg_rob_younger`（同一函数，`ROBW == ROB_IDX_WIDTH`）；`lp_ffs` 的 6 处实例（`lp_ptr`、`lp_ms`、`lp_rp` ×2、`lp_mdp`、`lp_ldq`）改用 `ttg_first_set`，`lp_ffs.sv` 无引用；`rel12`、`rel32_pre_s / _l` 的公共尾部抽成 `rel_tail`（覆盖）+ `rel_ovl`（重叠），`lp_ovl` 用 `rel_ovl`（去掉自己的 `ld_w()` 和多余的 `!eq0`：`eq0` 与 `s_is_l1 / l_is_s1` 互斥），新旧随机对比 0 差异；`lp_pkg` 删除 `RT_*`（改用 `memcpu_pkg::REPLAY_*`）、`MMU_*`（改用 `tlb_mmu_pkg::RES_*`）、`AMO_LR / AMO_SC`（改用 `dis_pkg`）、`RWAIT` 与 `replay_wait`（移到 `memcpu_pkg`），`RWW = LSU_REPLAY_WAIT_CYCLES_WIDTH`，PL12 的 `TLB_HIT / MISS / PF` 改名 `PL12_TLB_*`（编码与 DTLB 响应码不同，见第 4 节）。
- 2026-11-28 清理：删 `lsu_pkg.sv`（用到的 `OW`、`SW`、`extract_data`、`store_strb`、`align_store_data`、`is_mmio_addr` 移入 `lp_pkg`，`lsu_lrsc` 改用 `lp_rob_younger`）、`lsu_pipe.sv`（并入 `lsu.sv`，端口不变，唤醒口宽改用 `NWK`）、`lp_wbstep.sv` 与 `lp_pkg::wbb_t`、`lp_pkg` 的 `stlf_confirm` / `rel32`、`MS` 开关（访存推测固定开：删 `lp_ent_ms` 的 `g_off`、`lp_ms` 的 `g_nomdp` 和各处 `MS &&`）、死端口 `lp_stq / lp_stq_ent` 的 `cv_va / cv_voff / cv_f3`、`lp_ldq / lp_ldq_ent` 的 `epoch_nx`、`lp_unc` 的 `*_o`（改内部 `*_d`）、`lp_cam` 的 `cand_oh`，无效 waiver 与过时注释（`LP_L2` / `LP_CUT` / `clear_mask` / `lp_wbstep`）；包内 UNUSEDPARAM / UNUSEDSIGNAL waiver 收窄到常量段和 `ld_width13`（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：`LP_CUT` / `LP_L2` 已在 EXP-069 删除，改写成"写死的行为（原位号）"；接口去掉分支掩码、加 `rob_flush_now` 与 `dec_bcast_redirect_rob_*`、`dis2lsu_ldq_pc`；`mdp` 来自 `ftq_ibuf`；文件表行数；front-matter `depth:` 去掉开头的粗体以便模块追踪表解析；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
- 2026-11-28（`rtl/iss-rr`，Walls #1 + #2 + #4）：合入 `exp/wbp-v2`（`NWBP = 2` 解耦 WBP 唤醒 + 最低优先级预寄存 SC，消除 `64→idx→译码` 与 SC/WBP 串行链）、L1 推测唤醒（`lf=7` 256×2-bit PC 命中预测器 + `no_l1_spec` + `L2b STLF / L2a fallback` + `NWK = 14`）以及 Wall #4（`lp_stq_ent.trp_v` 纯寄存 + `lp_rp.trp_ge_q` 预寄存，切分 DTLB → STQ → lp_rp 尾链）；按 EXP-072 主线保留 `LSU_AGU_COUNT = 5` 真物理 AGU 接口（无 `req_occ`）。

- 2026-11-28（`rtl/exu-clean`，EXP-072）：`lsu`、`lsu_pipe`、`lp_core`、`lp_l1` 删除逻辑 7 到物理 5 AGU 的口压缩与占用信号 `req_occ`，直接按真 5 物理 AGU（`LSU_AGU_COUNT=5`）接收共用口 4 的负载并驱回对应唤醒；Tier 1（`Yosys+PT`）：总面积 `1,049,909.78 µm²`（−0.25%）、`Seq 33,974`（持平）、`WNS −0.89 ns` / `WNS_r2r −0.88 ns`；通过 `lint` 0、strict+SVA `fm_gate` 77/77、`riscv-tests` 152/152、`soc_gate --linux` 12/12 与 Linux 26/26 窗对齐。

本分支（exp/agu-share，相对 261bd67）对 `rtl/backend/lsu` 的提交：

- 2026-11-18：`312e6f8` `lp_ovl` 高位比较改为与 store 及其邻居比较（`lsu` 106 → 100）；`ed53054` `lp_wbstep` 只并入本拍新开的项；`7ddf8df` `lp_ptr / lp_rp` 提交接受和 STA 重放挑选；`0a522a6` `lp_l1b` 的 CAM 读 `paddr_reg`；`803692f` FLUSH_REG（全局 flush 晚一拍到 LSU、DTLB 等，`rob_flush_now` 限定本拍的 store 提交，docs/FLUSH_REG.md）；`64a908e` 分派 / `lp_ptr` 的 load 授权按空闲数；`e49618c` 重放按 AGU 占用分配。
- 2026-11-17：`c24861f` STAEV_REG；`1597a66` L1 槽 k = AGU 口 k；`5433a62` `lp_l1` 的 DTLB 请求按物理口建、温度计码；`16de223` DTLB 每个物理 AGU 一个口（5 个），`lsu / lsu_pipe / lp_core / lp_l1` 带 `LSU_AGU_PHYS` 宽的请求 / 响应数组；`b9ae0d5` 共用 AGU（`LSU_AGU_SHARED = 2`）在发射级和 `lp_l1`。
- 更早：见 git 历史（分级 LSU 合入 2026-11-07，store 写缓冲 EXP-024，访存推测 EXP-018 / 019，rv64 等）。

- 2026-11-18：删除旧 LSU 和没用的东西：30 个 `lsu_*` 文件（2688 行）、`lsu.sv` 里 `LSU_PIPE = 0` 的分支和 `LSU_PIPE` 常量（`dcache_s1`、`back_top`、`tb/soc/build.sh` 里依赖它的地方改为无条件）、`lp_pkg::NDC`；`lp_stq_ent` 里 `dr_pick ? rw13 : rw13` 两边相同，简化成 `rw13`。整核周期不变（见提交说明）。
- 2026-11-25（修复 SPEC06 RTL 386 点复现出的同拍陈旧 DCache 响应污染 bug）：`lp_core.sv` 中 `rs_dir[p]` / `wbd_l2a[p]` / `wbd_l2b` 此前仅检查按表项聚合的 `rs_ok[idx]` / `l2_ok[idx]`，未校验本口 `p` 的 `epoch == ldq_q[idx].epoch`，导致同一 LDQ 项的旧 epoch 残留响应与新 epoch 响应同拍到达不同端口时，旧口搭车 `rs_ok` 进入 `lp_l3` 并覆盖 `prf` / `f_q.result`；同步在 `lp_ldq.sv` 为 `pl12[p]` / `pl2b[p]` 增加 `epoch == q_o[e].epoch` 过滤，防止高端口陈旧 L2 项遮蔽活项。
- 2026-11-25（`rtl/rob-ptr-bpu`，方案 C 9-bit `rob_ptr` 冲刷）：删除 LDQ/STQ/LR-SC 中全部 `br_mask` / `clear_mask`，改为 9-bit `{rob_flag, rob_idx}` 循环年龄冲刷（`lsu_lrsc` 新增 `reserve_spec` 标记）；28nm PDK DC：**WNS `−0.39 ns`（`1.12 GHz`，纯组合 `0.84 ns`，零频率回退）、逻辑级数 `49 → 43`（−12.2%）、TNS `−8,988 → −7,496`（−16.6%）、面积 `840,182 → 758,236 µm²`（−9.8% / −81.9k µm²）**；`lint_chip` 0、`fm_gate` 69/69（0 周期差）、Linux 26/26 窗 PT/UP 100% 全等。
- 2026-11-25（`rtl/timing-opt4`，EXP-065 第四轮 28nm DC 时序优化）：① `lp_unc.sv` 寄存 `mmio_out` 彻底切断 `rob_commit → per_addr`；② `lp_l1b`/`lp_cam`/`lp_l2`/`lp_core` 将 `stq_cam` 从 L1 移至 L2a（与 D-Cache 响应并行，93% 非 STLF load 零额外延迟），并新增 256-bit 寄存 `stq_bloom_q`（`vaddr[10:3]`）抑制 STLF load 的无效推测 D-Cache 读（防止 `456.hmmer` STQ 排空饥饿）；③ L2 拆分为 **L2a**（快路径 + `stq_cam`）与 **L2b**（仅对 ~7% STLF 命中打 1 拍 `PL2B` 寄存器，解耦 `lp_cam → stlf_confirm → lp_wk`）；④ `lp_ldq_ent.sv` 切断假路径 `rs_busy → res_v → lp_wb`（0 周期变化）；⑤ 在 `sta_info_q` / `pl12_q` / `pl2b_q` 寄存器前一次性预计算 `paddr_p1/paddr_m1 = paddr[31:3] ± 1` 并在 `lp_wk.sv` 先 mux `sel_sta` 再进 `stlf_confirm_pre_s`，消除 ~700 份 29-bit 加法器（0 周期变化）；⑥ `lp_wbuf.sv` 零周期变化拍平（`hi/lo` 拆分 `ttg_pick_k(32,4)` + `ttg_onehot_mux`、6 路并行 26b 行标签比较、4 步纯控制链 + 单级并行 240b 数据 mux + 2 门年龄矩阵），彻底取代 4 级串行 `lp_wbstep`。28nm PDK DC：`lsu` **0.97 → 1.12 GHz（+15.5%，较 R1 基线 0.83 GHz 累计 +34.9%）**（WNS `−0.53 → −0.39 ns`，纯组合 `0.98 → 0.85 ns / 1.18 GHz`，逻辑级数 `56 → 49`，TNS `−10,579 → −8,988 ns` −15.2%，面积 `873.6k → 840.2k um²` −3.8% / 较 R1 −9.4%）；通过 `lint_chip` 0、`fm_gate` 69/69（0 周期差）与 Linux 26 窗对齐（26/26 PASS）。
- 2026-11-24（`rtl/timing-opt3`，EXP-064 第三轮 28nm DC 时序优化，Wave 1+2，0 周期变化）：① `lp_pickn` 全部 11 处实例切为并行原语 `ttg_pick_k`；② `lp_cam` 改用围绕 `head` 的未旋转 `hi/lo` 拆分，彻底消除 2× `rotr64` 与末尾 `+ head` 加法器；③ `lp_rp`/`lp_pkg`/`lp_l1`/`lp_l1b`/`lp_ms`/`lp_core` 为 4 个重放槽预寄存不可变载荷 `rp_f_q[0..3]`（并以 `ttg_onehot_mux` 并行选通），消除 L1/CAM 前的 64:1 LDQ mux 并切断 `lp_cam → epoch_nx → dcl_req_id`；④ `lp_pkg` `rel12/rel32` 改 8 字节块拆分 + 3 路并行高位相等比较（消除 32-bit 进位链）；⑤ `lp_wb` + `lp_core` 用代数恒等式 `alive_unrot(count_q) & rotr64(st_vec, head_q)` + `ttg_onehot_mux` 消除 `count_q → sta_*` 瓶颈。28nm PDK DC：`lsu` **0.88 → 0.97 GHz**（WNS `−0.64 → −0.53 ns`，纯组合 `0.98 ns / 1.02 GHz`，TNS `−15,695 → −10,579` −32.6%，面积 `918.6k → 873.6k um²` −4.9%；原 `lp_cam`/`dcl_req_id`/`sta_*` 全部退出 Top 10，新顶路径为 `ldq/st_q → lp_l1 → lp_cam → ldq/f_q[spec]`，留待第四轮 L0/L1 拆拍）；通过 `lint_chip` 0 与 `fm_gate` 69/69（0 周期差）。
- 2026-11-24（`rtl/timing-opt2`，EXP-063 第二轮 28nm DC 时序优化，0 周期变化）：`lp_cam.sv` 利用代数恒等式 `rotr64(rotl64(mask_unrot, head) & raw, head) == mask_unrot & rotr64(raw, head)` 与 6-bit 常量比较 `CNTW'(i) < older` 消除 2 个 64-bit 桶形移位器；`lp_wk.sv` 将 3 路 `stlf_confirm` 与 `off_a` 移至与 `sta_info[k].stq == blk` 并行预计算。28nm PDK DC `lsu` **0.83 → 0.88 GHz**（WNS `−0.71 → −0.64 ns`，56 级，面积 `927k → 919k um²`）；通过 `lint_chip` 0、`fm_gate` 69/69（0 周期差）与 Linux 26 窗对齐。
- 2026-11-23（`rtl/ld-wake`，EXP-060）：开启 `LP_L2[3]`（`LP_L2 = 1915`）实现 L2 推测唤醒（Hit 与 `data_v=1` 且 `!suppress` 的 STLF 候选均在 L2 提前 1 拍发 `wk_valid[p]`，排除 `second` 违例重放项；未直接完成时寄存 `cn_q` 于下拍取消），并在 `lp_wb` 导出 `wp_v/wp_idx` 让 WBP（Miss/Replay 返回）load 共享 `wk_valid[NLD+p]` 同拍唤醒；`compute-node` Yosys：`lsu` **101 层**（0 增长）/ 1,239,556 单元；`fm_gate` 69/69 PASS 0 周期差，Linux 26 窗 1.326 亿指令 0 FM 差且 26/26 PT/UP 全等。
- 2026-11-18：删除只剩一种取值的 `LP_STAEV_REG`（STA / STD 事件寄存直接展开，`lp_core.sv` 里没有 `generate` 的另一支）和 `LSU_WAIT_MSHR_FILL`（`fill_en = fill_valid`）。
- 2026-12-14（`rtl/l1d-vipt-rtl`，64 KiB VIPT L1D 方案 B）：
  - **`lp_l1b` 彻底解耦 `DTLB → dcl_req_valid → dcache_s1` 串行链**：首次发射与已翻译重放 Load 直接用 `VA[13:3]` 发起 `dcache` S1 读，`dcblk` 改纯 FF `ld_retry_busy || (replay && need_tlb)`；新增 `dcl_req_tlb_ok = l_hit && !l_mmio`（仅送 S1→S2 FF `slot_tlb_ok_q` 在 S2 门控命中/取消）；`dcl_req_addr` 在 `!tlb_ok` 时置 0；`lp_l1` 随路输出 2-bit `pf_xans_vcolor = pf_p_va[13:12]` 供 Berti 跨页预取使用。
  - **`lp_wbuf` / `lp_pkg` 异色同 PA 写隔离**：`wbe_t` / `wbi_t` 携带 2-bit `vcolor = vaddr[13:12]`，禁止异色同 PA store 合并，并在 `blk_e` 串行化同 PA 异色排空；`lp_wbuf` / `lp_drain` / `lp_core` / `lsu` / `back_top` 透传 `dcs_req_vcolor[NST]` 与 `dcl_req_tlb_ok[NLD]`、`pf_xans_vcolor[NLD]`。
- 2026-11-29 清理：`lp_pkg` 两处删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
