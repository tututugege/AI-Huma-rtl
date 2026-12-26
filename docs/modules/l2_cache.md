---
module: l2_cache
area: memsys
rtl: rtl/memsys/l2_cache
model: trace-model axi-interconnect-kit/axi_interconnect/AXI_L2.cpp、include/AXI_L2.h（类 `AXI_L2`）、MemSubSystem/include/PmpHw.h（类 `PmpHw`）
status: S4c `PMP-6.75K-Tagged` 整核已验证（替换 `u_bingo` 原 50k PHT，`l2_cache.sv`/`l2_bank.sv`/`l2_bop.sv` 零改动；`doc_lint` 0 错，`lint` 42 dirs+chip+soc 0 告警，`l2_pf_pipe_eq` 150k×2 + 4/4 FI，`fm_gate` 87/87 PASS 0 周期差 0 FM/SVA，SPEC06 12 基准逐拍对齐 G0 446/446 `−0.037%` / SPEC17 `+0.029%`）
depth: 12nm 商用工艺 RVT+LVT 0.667 ns (`compile_ultra`, `real` 7 宏, `ULVT=0`, `TEST1=0/RME=0`, `CHAR_TCL_MISSES=0`)：`l2_bingo`（4C, PMP-6.75K-Tagged）WNS `−0.42 → −0.39 ns`（`+30 ps`）/ reg2reg `−0.42 → −0.22 ns`（`+200 ps`, `u_pht` 退出 Top-100）/ TNS `−3,171.75 → −240.90 ns`（`−92.4%`）/ Area `61,980.05 → 33,014.91 µm²`（**`−28,965.14 µm²` / `−46.7%`**，`u_pht` `49,961.57 → 20,469.47 µm²` `−59.0%`）/ Seq `10,011 → 6,837`（`−3,174` FF）/ `0/0` DRC；历史 `l2_cache`（8C, Bundle A）`1,783.9k µm²`、`l2_bop`（4C）`8,624.57 µm²`
---

# l2_cache 设计文档

## 1. 职责

1 MiB 8 路组相联 4-bank 私有 L2 缓存（EXP-076），取代原有的单引擎 `axi_interconnect + axi_llc` 作为核侧 L1I / L1D / PTW / 外设的统一接入层：

1. **上游 4 读 2 写严格 Moore 接口**（`m_rd[0..3]`、`m_wr[0..1]`）：
   - `m_rd[0]` = ICache（带 `ic_switch_hold_` 无竞争防队头阻塞机制，优先提升 `id < 8` 需求取指超越 FDIP 预取）；
   - `m_rd[1]` = L1D MSHR（带 12-bit `pc_hash` 供 Bingo 训练）；
   - `m_rd[2]` = PTW（`MASTER_PTW_R`，最高读仲裁优先级、每 bank 1 个专属保留 MSHR、不训练预取器）；
   - `m_rd[3]` = 外设/非缓存读；
   - `m_wr[0]` = L1D WB（64B 全行写回，进 `wr_q` 当拍发 posted B 响应）；
   - `m_wr[1]` = 外设/非缓存写。
2. **4-bank 独立真 6T 1RW 串行 Tag→Data 流水线**：按 `addr[7:6]` 交织，每 bank 512 set × 8 way × 64B = 256 KiB，Tag/Meta 与 Data 全部使用真 6T 1RW SRAM（`ttg_sram_1rw`，零伪 1R1W），`tag_lat = 2`、`data_lat = 3`，SRRIP 替换，NINE 包容关系，6 MSHR + 4 VQD / bank。
3. **内置 L2 预取器**：BOP（26 偏移，256 项 RR 表）+ MICRO'22 *PMP* 4KB 模式合并空间预取器（`l2_bingo` 外接口无缝替换，内部 `u_pht` 升级为 `PMP-6.75K-Tagged`：OPT `64×64×5b` + PPT `128×2w×(8b tag + 32×4b)`，仅由 `MASTER_DCACHE_R` 触发；`ext_pf_q[32]` 严格优先于 BOP/PMP，BOP 与 PMP 之间采用 1-FF 公平轮询仲裁 `bop_bingo_rr_q`）。
4. **下游双通道**：256-bit AXI4 主口（连 L3 或 SimDDR，AR 优先级 PTW > Demand/Bypass > Prefetch，AW+W 轮询各 bank VQD）+ 独立 MMIO 旁路通道（匹配 `kAxiMmioRanges`）。

## 2. 配置

| 项 | 值 | 来源 / 说明 |
| --- | --- | --- |
| 容量 / 相联度 / 行宽 | 1 MiB / 8 way / 64 B | `BANKS=4`, `SETS=512`, `WAYS=8`（`l2_pkg.sv`） |
| 地址划分 | `bank = addr[7:6]`、`set = addr[16:8]`（9b）、`tag = addr[35:17]`（`L2_TAG_W = 19`b） | `PA_BITS = 36` 参数化 |
| Tag+Meta SRAM（每 bank） | `ttg_sram_1rw(512, 200, MASK_W=1, INIT_SWEEP=1)` | 每路 25b `{v,d,pf,pf_bingo,tag[18:0],rrpv[1:0]}`，12nm 商用工艺下映射为 **1 × `512×168` + 1 × `512×72_wm` 1RW HS RF 宏**（4 bank 共 8 宏，相比临时 `512×256` HS SRAM 省 `−18.35k µm²` 并快 `+115 ps` 1 拍 `t_CK2Q`；未来 VMC 单宏规格 `512×200` HS RF） |
| Data SRAM（每 bank） | 8 路 × `ttg_sram_1rw(512, 512, MASK_W=1, INIT_SWEEP=0)` | 每路 2 × `512x256` 1RW 宏，共 **16 宏/bank**（4 bank 共 64 宏）；总计 `l2_bank` 72 宏 + `u_bingo` PMP 7 宏（OPT `5 × 64x64_wm` + PPT `2 × 128x136`，`17.68k µm²` 替换原 Bingo PHT 8 宏 `42.33k µm²`）= **79 宏** |
| L2 空间预取器（S4c `PMP-6.75K-Tagged`） | `FT=32`, `AGT=32`, `CMTQ=4`, `OPT=64×64×5b`, `PPT=128×2w×(8b+32×4b)`, `Q=16` | 参数由 `trace-model/include/config.h` → `ttg_cfg_pkg.sv` 统一导出（`L2_PMP_*`）；全 1RW HS RF 宏（零 VMC 依赖，100% 同步 1RW 5 态 FSM 零冲突） |
| MSHR / VQD（每 bank） | 6 MSHR（`ptw_res=1`, `pf_res=1`, `pf_max_inflight=4`）/ 4 VQD | 全局 24 MSHR / 16 VQD |
| 队列深度（每 bank / 外部预取 / 上游响应） | `ptw_q=8`、`rd_q=8`、`wr_q=4`、`pf_q=8`、`r_out_q=16`、`ext_pf_q=32`（近满背压阈值 `28`）；上游响应 `ic_{dem,pf}_q=2×8`、`dc_r_q=16×516b`、`ptw_r_q=2×516b`、`ext_r_q=2×36b`（4b id + 32b data） | 固定硬件循环队列（`ext_pf_q` 深度由 `ttg_cfg_pkg::L2_EXT_PF_Q_DEPTH = 32` 给出，导出纯 FF `ext_pf_near_full = (cnt >= 28)` 回传 `dcache_pf`，仲裁优先级 `ext_pf_q > Fair-RR(BOP ↔ Bingo)`；`m=2` PTW 与 `m=3` 外设 MMIO 均至多 1 个在途读，且 `m=3` 响应宽度严格为 32b） |
| 延迟参数 | `tag_lat = 2`（S0→S1→S2），`data_lat = 3`（3 级返回流水） | 对齐 `AXI_L2Config` |
| 下游 AXI4 ID 编码 | `ARID/RID = {bank[2:0], mshr_slot[2:0]}`；`AWID/BID = {bank[2:0], vqd_slot[2:0]}` | 6-bit 宽，零映射表 |

## 3. 1RW SRAM 互斥、两拍多周期读与解耦控制流水（Wave 1c）

- **Tag/Meta 1RW 互斥与 `tag_wr_q` 写缓冲**：
  - S2 产生的 Tag/Meta 写先打入 1 项寄存器 `tag_wr_q`（`tag_wr_v_q` / `tag_wr_set_q` / `tag_wr_data_q`），次拍由纯 FF 驱动 `u_tag_sram` 写口；S0 仅在 `!s2_stalled && !tag_wr_v_q`（纯 FF）时发起 Tag 读，彻底切断 `S2 Tag 比较 → tag_we → S0` 组合链。
  - 同组前递：`s1_ways_eff` 与 `s2_ways_eff` 直接对 `tag_wr_q` 做同组旁路，并在 `s2_stalled` 时锁存回 `s2_ways_q` / `s1_cap_ways_q` 防止停顿丢失。仿真 SVA 断言 `!(tag_re && tag_we)`。
- **Data 1RW 2 拍多周期读与三拍脏驱逐**：
  - **读命中（`data_lat = 3`，零额外读延迟）**：第 1 拍（S2）发起 1 路 `data_re` 并置 `data_rd_hold_q = 1`；第 2 拍 `u_data_sram` 全部 `en = 0` 保持输出稳定（同时 `dp0_q → dp1_q` 传递 `way`），`data_rdata` 与 8:1 512b 路选通共有 **2 个完整时钟周期** 稳定，在 `dp1_q → dp2_q` 锁存 512b 数据，次拍入 `r_out_q`。
  - **写命中 / 干净受害者替换**：S2 单拍 `data_we`。
  - **脏受害者替换**：第 1 拍（S2）分配 `VQ_WAIT_DATA` 状态 VQD 槽、发起 `data_re[vic]` 并置 `ev_st_q = EV_WAIT_RD`；第 2 拍（`EV_WAIT_RD`）保持 `u_data_sram` 空闲（`en = 0`）满足 2 周期读保持；第 3 拍（`EV_DO_WR`）锁存 512b 受害者行进 VQD 并置 `VQ_WAIT_AW`，同拍 `data_we[vic]` 写入新行。
  - **纯 FF 停顿**：`s2_stalled = (s2_q.kind != OP_NONE) && (data_rd_hold_q || (ev_st_q != EV_IDLE))`，与 S2 Tag 比较零耦合。仿真 SVA 对每路 Data SRAM 断言 `!(data_re && data_we)` 且 `prev_data_re_q |-> !(data_re || data_we)`。
- **S0 寄存态并行仲裁、队首预寄存与并行多入队重构（Wave 1c / Wave 5 / `rtl/l2bank-0cyc`）**：
  - S0 仅读寄存态（`mshr_q` / `vqd_q` / `rout_cnt_q` / `s1_q` / `s2_q` / `dp*_q` / 队列），含 `evict_set_haz_q` 封闭同组跨 tag 脏驱逐 VQD 冒险，5 路候选（Refill > Wr > PTW > Rd > PF）并行评估 + 扁平 5:1 优先级选通；`BYPASS_RD` `MS_WAIT_REFILL` 走 S0→S1→S2（`tag_re = 0`）使 Step 4 零写 `r_out_q`；`stale_drop && MS_WAIT_REFILL` 由独立 FF 规则释放；`r_out_q` 为 16 项环形缓冲 + 单级并行 waiter 写入，出口 `rout_head` 由预寄存 one-hot 指针 `rout_head_oh_q` 经 `ttg_onehot_mux` 选通。
  - **4 条入口队列队首预寄存 + one-hot 队首指针**：`rd_q`/`ptw_q`/`pf_q` 分别预寄存 `*_front_q` 与 `*_head_oh_q`（`wr_q` 仅预寄存 47-bit 控制头 `wr_front_ctrl_q` + 独立 4-bit `wr_head_oh_q` one-hot 指针，576-bit 写数据/掩码由 `wr_head_oh_q` 并行经 `ttg_onehot_mux` 选出，零大面积膨胀）；空队入队直通、1 项同拍出队+入队旁路、多项出队经旋转 `*_head_oh_p1` 预读 `head+1`（仅在 `pop_*` 末级 2:1 选通），彻底消除 `rd_head_q/ptw_head_q/wr_head_q/pf_head_q → N:1 读 mux` 串入 S0 仲裁。全部 one-hot 指针与 `*_front_q` 均带 `ifndef SYNTHESIS` SVA 不变量断言。
  - **零加法器候选级联多入队（`rd_q`）与 `pop_*`/晚到端口 2/3 末级解耦**：`rd_q`（4 入口）由寄存态 `rd_cnt_q`/`rd_tail_q` + `pop_rd` 提前并算全部 5 档 `rd_cnt_c[0..4]`/`rd_tail_c[0..4]` 及逐槽空位 `has_room_i`，早到端口 0..1 先压紧选出 3 档相邻候选，晚到端口 2（`rd_push_v[2]`/`rd_push_req[2]`）与最晚端口 3（`rd_push_v[3]`/`rd_push_req[3]`）在 `rd_cnt_q`/`rd_tail_q`/`rd_q_q`/`rd_front_q` 寄存前仅走纯 2:1 mux 级联（零加法器/零比较器）；`wr_q`（2 入口）采用同构并行压紧与 `pop_wr` 末级解耦（满队同拍出队+入队时写优先于清除 `wr_valid_d`）。
  - **S2 Tag 前递命中预寄存（`s2_tag_fwd_q`）**：利用 `s2_tag_wr_en == 1` 蕴含 `!s2_stalled`（次拍 `s2_set == 当拍 s1_set`），预寄存 1-bit `s2_tag_fwd_q <= s2_tag_wr_en && (s1_set == s2_set)`（带 SVA 全等断言），彻底将 9-bit `s2_set == tag_wr_set_q` 比较器移出 `s2_meta_eff → s2_hit_any → pf_s3_trig_v / pf_evict_v → u_bop / u_bingo` 跨模块关键路径。
  - **S0 信用比较消元与 one-hot MSHR 命中 + S2 SRRIP 扁平化**：`avail_mshr`/`avail_vqd`/`avail_rout` 消除“减法→钳位 0→比较”链，改为平行阈值比较（`used_rout_c <= 16 - waiter_cnt`、`!used_rout_c[4]`、`free_mshr_c >= tp_mshr_c + K`、`free_vqd_c > tp_vqd_c`）；MSHR 匹配与 Refill 选槽采用 6-bit 最低位 one-hot（`first_set_oh6`）直接驱动 `c_wr_stale`/`c_ptw_merge`/`c_rd_merge`/`s4_trig`/`mshr_d`，消除 `ms_idx` 编码→6:1 mux 往返；S2 SRRIP 受害者选择与 `add_r` 改为 2-bit `rrpv == 3/2/1` 扁平并算（`s2_vic_oh`），Data SRAM 各路使能直接由 one-hot `data_way_oh` 驱动。
  - `l2_bank` 向 `l2_cache` 导出寄存队列计数（`*_cnt_q`），并在 `l2_bank` 内部完成下游 AR/AW 候选预选（单 bank 仅上报 1 路最高优先级 AR 候选 `ar_cand_*` 与 1 路最低槽 AW 候选 `aw_cand_*`，40b+37b）、按 `dn_b_slot` 预选 B 通道旁路元数据（`dn_b_is_byp`/`dn_b_master`/`dn_b_up_id`，7b），以及按 `{dn_w_slot, dn_w_beat}` 预选下游 256b 写数据与 32b 掩码（`dn_w_data`/`dn_w_strb`，288b），将跨 bank VQD 数据总线从 `9,216b` 压减至 `1,152b`（`-87.5%`）、下游 AR/AW/B/VQD 总输出从 `10,776b` 压减至 `1,488b`（`-86.2%`），彻底切断 `l2_bank ↔ l2_cache` 跨模块组合环与巨型飞线。
  - **同构硬核化与读返回路径移位解耦（`rtl/memsys-pr-0cyc`）**：`l2_bank` 将编译期参数 `BANK_ID` 改为输入引脚 `bank_id_i`（4 颗 bank 网表同构，便于 P&R Step-and-Repeat）；`dp1_q → dp2_q` 仅执行 8:1 512b 路选通（去除 6 级 512b 桶形移位器，同时对 `dp2_q` 载荷寄存器加 `if (dp1_q.v)` 门控消除空闲拍清零翻转），将 `is_bypass` 字节右移挪至 `dp2_q → r_out_q`（纯 0 周期等价）。
  - **`l2_bingo_agt` 驱逐输入寄存与三路解耦（`Wave 1B P0-2`，对齐 `BingoHw`）**：
    - 在 `l2_bingo_agt` 入口同步寄存 21b 驱逐信号 `evict_v_q`（1b）与 `evict_reg_q`（20b，同步 `!rst_n` 清零，保证 `SOC_XINIT_UNIQUE=1` 4-state 安全），彻底切断 `l2_bank/s2_tag_fwd_q → l2_cache 4-bank 折叠 → l2_bingo_agt` 跨模块 20 级组合启动链（端口 0 变更）。
    - **并行优先级与 1-hot 扁平化（去全部 3 颗 CAM `ttg_first_set`）**：利用 AGT/FT 区域唯一且严格互斥（`AGT ∩ FT = ∅`）不变量，省去 `ev_match`/`a_match`/`f_match` 全部三颗 32b `ttg_first_set` 优先编码器；`a_match_raw`/`f_match_raw` 先无条件查表并在 FT CAM 内并算 `ft_off_q[i] != toff`，经平衡 `ttg_onehot_mux` 直出晋升载荷（彻底移出 `u_f_fs → u_f_idx → 32:1 ft_off_q` 串行链），末级仅用 `trig_v && !(evict_v_q && (treg == evict_reg_q))` 实现 `evict_q > a_match` 优先级；AGT 命中掩码更新直接按槽独热 `a_hit_slot[i]` 本地置位，`cmt_q` 双推改为并行单级槽位选通。
    - **纯 FF 晋升受害者选路 + 防双提交保护**：`u_ainv_fs` 改读驱逐前纯 FF `~agt_v_q`（与 `BingoHw` `agt_v_pre[]` 逐拍一致）独立产出 `a_vict`，`pr_cmt_v` 仍检查驱逐后 `agt_v_ev[a_vict]`，杜绝 `a_vict == ev_idx` 时重复提交；仿真 SVA 断言 `ev_match`/`a_match`/`f_match` 独热、并行 `a_match` 与驱逐后查表等价、双提交保护及 `evict_v_q`/`evict_reg_q` 同步复位。

- **Wave 3B 时序切墙（`rtl/w3b-l2-timing`，消除 W4 与 W16b 两大 >1.0 GHz 硬墙）**：
  - **W4（`l2_bank → {u_bop, u_bingo}` 及预取器内部深链）**：
    1. `l2_cache.sv` 在 4-bank 预取事件折叠输出与 `{u_bop, u_bingo}` 入口之间新增 1 拍同步复位寄存级 `ev_trig_*_q` / `ev_fill_*_q` / `ev_bingo_sent_q`（与 `l2_bingo_agt` 已有的 `evict_v_q` 同步对齐，彻底切断全部 `l2_bank → 预取器` 跨模块组合路径）。
    2. `l2_bop.sv` 拆分为严格 2 级流水线（1:1 对齐 `trace-model` `BopHw`）：Stage 1 使用预寄存 `s1_off_q` 并行完成 256×27b RR 表写入/前递查找与 6-bit 页内偏移候选预计算（`p1_cand_ok_q` / `p1_cand_ln_q`，使用寄存态 `best_q` / `on_q`）；Stage 2 并行执行 26 项 `score_q` 最大值树/阶段更新（`step_q`/`round_q`/`best_q`/`on_q`）与 `l2_pfq #(.N(8), .NCAND(1))` 去重入队，将 `NCAND` 从 3 降至 1 并消除全部跨级反馈环。
    3. `l2_bingo_pht.sv` 在 `ST_PRED` 命中后插入 1 拍同步复位输出流水级 `pout_*_q`（不影响 1RW SRAM FSM 次拍回 `ST_IDLE` 的吞吐），Stage 2 将 64-bit `ttg_popcount` 密度过滤与按 `pout_off_q + 1` 预旋转 `pout_rot_mask` 并行隐藏；`l2_bingo.sv` 改读寄存态 `throttled_q`、直接对已预旋转的 `emit_mask_q` 做 `ttg_first_set` 与单门清位（彻底移除发射循环内 64-bit 桶形移位器），并在发射器与 `l2_pfq #(.N(16))` 间插入 1 拍同步复位流水级 `push_cand_q` / `cand_line_q`。
  - **W16b（下游 `d_bid` 主输入 → Step 2.4 → Step 6.1/6.2 → `l2_bank/rd_q_q`）**：
    1. `l2_cache.sv` Step 6.1 `can_post_b` 改为检查纯寄存态 `up_b_cnt_q[w] < 5'(L2_UP_BQ_N - 1)`（`< 15`），因单拍 Step 2.4 最多追加 1 项旁路 B 响应（`up_b_cnt_s2 <= up_b_cnt_q + 1 <= 15`），数学上严格保证 `up_b_q` 零溢出（带 SVA 断言），彻底切断 `d_bid`/`m_wr_resp_ready` 向 Step 6.1 的组合耦合。
    2. Step 6.2 同行 RAW 冒险检测改为检查纯寄存态 `up_wr_q[w].v`（取代 `up_wr_v_mid[w]`，严格更保守且保持 100% RAW 安全），彻底切断 Step 6.1 写派发向 Step 6.2 读派发及 `l2_bank/rd_q_q` 的组合链。

- **Bundle A（MemSys 0 周期载荷与队列瘦身，`rtl/bundle-a-memsys-slim`，严格 0 周期/0 IPC 偏差）**：
  - **F1（`l2_cache.sv` 上游读响应缓冲按主设备特化）**：将 `m=2`（PTW，`mem_route` 至多 1 个在途读）响应缓冲由 `16×516b` 缩为 `2×516b`（`L2_UP_PTW_RQ_N=2`），将 `m=3`（外设 MMIO，`peripheral_axi` 至多 1 个在途 32b 读、`core_tile_mem` 仅取 `[31:0]`）响应缓冲由 `16×516b` 缩为 `2×36b`（`4b id + 32b data`，输出高位补 0，保持外部端口不变），配 SVA 断言永不溢出/永不反压且 `m=3` 读长 `< 4B`（RTL 净减 `15,426` FF）。
  - **F8（`l2_bop.sv` `rr_tag_q` 27b→19b 无损双射压缩）**：因 `idx = val[7:0] ^ val[15:8]` 在给定 `val[15:8]` 时对 `val[7:0]` 严格构成数学双射，对任意 27-bit `rr_wval`/`probe_val` 恒有 `(rr_widx == probe_idx) && (rr_wval[26:8] == probe_val[26:8]) <=> (rr_wval == probe_val)`；`rr_tag_q[256]` 由 27b 缩至 19b（`[26:8]`，保留 bit 26 确保对全部 $2^{26}$ 行地址含下溢边界与 `BopHw.h` 无条件逐位等价），净减 `2,048` FF 并将比较器由 27b 缩为 19b。
  - **`l2_bank.sv` 保持未改动**：候选 F11 已于 `d076033` 回退（独立 `l2_bank` Tier 2c DC WNS `−0.46 → −0.51 ns` 触发 Codex G3 阻断），`l2_bank.sv` 与合入前基线逐字节一致。

- **S4c：MICRO'22 *PMP*（`PMP-6.75K-Tagged`）替换 L2 `u_bingo` PHT（`rtl/s4c-l2-pmp`，对齐 `PmpHw.h`）**：
  - **外接口零变更**：保持 `l2_bingo` 模块名、`u_bingo` 实例名、全部外部端口与 `l2_pfq`/`u_agt` 外部连线不变（零改动 `l2_cache.sv`/`l2_bank.sv`/`l2_bop.sv`），直接复用 `l2_bingo_char.tcl` 约束（`CHAR_TCL_MISSES=0`）。
  - **1RW 物理宏精确映射（零 VMC 依赖，宏面积 `42.33k → 17.68k µm²`，`−24.65k µm²`）**：
    1. **OPT（Offset Pattern Table）**：`64 × 320b`（64 个 6-bit 触发偏移行 × 64 个 5-bit 相对偏移饱和计数器，`max = 31`），经 `ttg_sram_1rw #(.DEPTH(64), .WIDTH(320), .MASK_W(1), .INIT_SWEEP(1))` 精确映射至 **`5 × 64x64_wm` 1RW HS RF 宏**（`9,070.26 µm²`，0 bit 填充浪费）；复位清零复用 `INIT_SWEEP=1`（`64 ≤ SRAM_SWEEP_CYCLES`），零 `opt_v_q` FF。
    2. **PPT（PC Pattern Table）**：`128 × 2w × 136b`（`idx = pch[6:0] ^ {2'b0, pch[11:7]}`、`tag = pch[11:4]`、`32` 个 2-line 粗化 4-bit 相对偏移计数器，`max = 15`），每路经 `ttg_sram_1rw #(.DEPTH(128), .WIDTH(136), .MASK_W(1), .INIT_SWEEP(1))` 精确映射至 **`2 × 128x136` 1RW HS RF 宏**（`8,607.11 µm²`，0 bit 填充浪费）。
    3. **无 valid FF 数组恒等化简**：由于 `INIT_SWEEP=1` 将全表清零且每次提交恒设 `coarse_mask[0]=1`（`cnt[0]` 永不归零：`0→1`, `1..14→2..15`, `15→7+1=8`），路有效位与 `cap_ppt_q[w][3:0] != 4'd0` 数学严格等价（带影数组 SVA 断言），免去 `256` 个 valid FF 及读选通；`128×1b` `ppt_lru_q` 复位清扫并在 `ST_IDLE` 发读同拍锁存 `rd_ppt_lru_q`，彻底消除 `ST_CMT` 的 128:1 LRU 读 mux。
  - **严格 1RW 5 态 FSM 仲裁与无桶形移位预测流水**：
    1. 沿用 5 态 FSM（`ST_IDLE → ST_PRED_RD → ST_PRED → ST_IDLE` / `ST_IDLE → ST_CMT_RD → ST_CMT → ST_IDLE`，预测严格优先于提交）：仅 `ST_IDLE` 发起 1RW 读（`re=1, we=0`），仅 `ST_CMT` 发起 1RW 写（`re=0, we=1`），`*_RD` 拍锁存输出至纯 FF `cap_opt_q`（320b）/ `cap_ppt_q[0..1]`（272b），构造性保证 `!(opt_rd_en && opt_wr_en)` 与 `!(ppt_rd_en && ppt_wr_en[w])`（带仿真 SVA）。
    2. **无除法器双表频率融合 + 零桶形移位预测路径**：`ST_PRED` 用纯移位/加比较器（`p0_x3 = {p0,1'b0}+p0`）按相对偏移 `d = 1..63` 并算 `rel_pred[62:0]`；因 OPT 与 PPT 均存相对偏移，`pout_rot_mask` 恒等于 `{1'b0, rel_pred}` 且 `pout_base = off + 1`，直接将 Stage 1 与 Stage 2 的两颗 64-bit 桶形移位器全部消元（Stage 2 仅需 63-bit `ttg_popcount < 47` 密度过滤，与 `PmpHw.h` 逐拍逐位等价）。
    3. `l2_bingo_agt` 消除 `ft_key_q`/`agt_key_q`/`cmt_q_key_q` 与 `*_off_q` 的 6-bit 重复寄存（内部仅存 12-bit `*_pch_q` 并在 `cmt_head_key` 端口拼接 `{cmt_q_pch_q[0], cmt_q_off_q[0]}` 保持对外端口 0 变更，净省 408 FF）。

## 4. 结构

```
l2_cache (顶层：4R/2W Moore 入口/出口、ICache HoL 避免、下游 DDR AXI4 主口、MMIO 旁路、BOP+PMP)
  ├ l2_bank [0..3] (独立 256 KiB 真 1RW 银行：ptw_q/rd_q/wr_q/pf_q/r_out_q、S0 信用仲裁、S1/S2、data_pipe、6 MSHR、4 VQD、SRRIP、1RW SRAMs)
  ├ l2_bop         (26 偏移 BOP 学习器 + 256 项 RR 表 + 8 项 bop_q)
  └ l2_bingo       (MICRO'22 PMP-6.75K-Tagged 4KB 空间预取器，保持 l2_bingo 接口：AGT/FT + OPT/PPT 1RW 5态FSM + 节流 + 16 项 pfq)
```

## 5. 验证结果

- 2026-12-01（EXP-076 初版）：`scripts/lint.sh rtl/memsys/l2_cache`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh` 0 告警/0 错误；`SOC_FM=1 SOC_ASSERT=1` `fm_gate.sh` 77/77 PASS；`soc_gate.sh` 11/11 PASS；Linux 26 窗 26/26 PASS；28nm 历史工艺 Tier 1 `l2_bank` 67 宏 `2.727 mm²`。
- 2026-12-12（`rtl/l2bank-0cyc` 0 周期关键路径压减与死代码清理）：
  - `tests/l2bank_0cyc_eq/run.sh 50000`（新旧 `l2_bank` 逐拍等价对拍，含定向 `4'b1000` 端口 3 旁路与剔除 `s2_tag_fwd_q` 故障注入，在 `sim` 与 `-DSYNTHESIS` 双构建中均由 `eq_top.sv` 输出对拍比较器捕获）：`sim`（`--assert --x-initial unique`）与 `synth`（`-DSYNTHESIS --x-initial unique`）均 **50,334 拍 0 不一致**；新增 one-hot 指针、`*_front_q`、`ev_way_oh_q`、`s2_tag_fwd_q`（同步复位）SVA 断言 0 违例。
  - 全套门禁：`doc_lint` 105 文件 0 错（rc=0）、`lint` 41 dirs + `lint_chip` + `lint_soc` 0 告警（rc=0）、`fm_gate`（`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）78/78 PASS 0 周期差（rc=0）、Linux 26/26 窗 PT/UP 逐拍全等（rc=0）。
  - 12nm 商用工艺 RVT+LVT（`ULVT=0`, `0.667 ns`, 4C 标准 `compile_ultra` + 全 DRC, 17 实宏 2-cycle MCP）：Tier 2c（`BANK_ID=0`, `CHAR_TCL_MISSES=0`）WNS `-0.6826 → -0.5774 ns`（**+105.2 ps**）、CPL `0.47 → 0.37 ns`（`-0.10 ns`）、18→14 级、内部 `reg2reg` `-0.53 → -0.33 ns`（+200 ps）、TNS `-25.9%`（`+599.51 ns`）、Area `419,834.37 → 419,843.80 µm²`（`+9.43 µm²` / `+0.002%`，Comb `-163.50 µm²` / Noncomb `+172.94 µm²`，Leaf Cells `-1,076`）；Tier 2b `--pt-only`（历史 `mem_top` 4×`g_bank[0..3]` 各自保留独立 `BANK_ID=0,1,2,3` 专用网表逐实例替换，196 MCP）：`l2_bank` **退出 Top-100（`97 → 0`）**，原 `#1` `g_bank → u_bop` `-0.6855 → -0.58 ns`（+105 ps）、全局 WNS `-0.6855 → -0.6827 ns`（`+2.8 ps`）、CPL `1.2921 → 1.2921 ns`、TNS `-12.5%`（`+15,145.47 ns`）；`mem_top` 已于 `rtl/tapeout-hier` 退役，现实例化于 `core_tile/core_tile_mem`。

- 2026-12-26（`rtl/s4c-l2-pmp`，MICRO'22 *PMP* `PMP-6.75K-Tagged` 替换 `u_bingo` PHT）：
  - `tests/l2_pf_pipe_eq/run.sh 150000`（`l2_bop` + `l2_bingo` PMP-6.75K-Tagged 逐拍对拍 `BopHw.h` / `PmpHw.h`，覆盖 PA36 高位、OPT/PPT 饱和折半、2 路 tag 冲突与 LRU 替换、`dskip=140`、`tskip=278`）：`sim`（`--assert --x-initial unique`）与 `-DSYNTHESIS` 双构建各 **150,000 拍 0 不一致**，0 SVA 违例；**4/4 故障注入**（BOP 页边界、PMP `pout_base_q`、PMP `ppt_halve` 饱和折半、PMP OPT 1RW `re&&we` SVA）全部精准捕获。
  - 全套门禁：`doc_lint` 139 文件 0 错（rc=0）；`lint.sh`（42 dirs + `lint_chip` + `lint_soc`）0 告警/0 错误（rc=0）；`trace-model` `make check` PASS、`baseline 62/62` / `PF=0 62/62` / `baseline_c 68/68` 全 PASS、SPEC06-INT 12 基准逐拍对齐 G0 446/446（0 拍差，`−0.037%` S06 / `+0.029%` S17）；`fm_gate.sh`（`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）**87/87 PASS、0 周期差、0 FM/SVA 错误**。
  - 12nm 商用工艺 RVT+LVT 4C Tier 2c DC（`0.667 ns`, `ULVT=0`, 标准 `compile_ultra`, `real` 7 宏, `TEST1=0/RME=0`, `CHAR_TCL_MISSES=0`，同 `l2_bingo_char.tcl` 对比归档 `61,980.05 µm²`）：总面积 **`33,014.91 µm²`**（**`−28,965.14 µm²` / `−46.7%`**；`u_pht` `49,961.57 → 20,469.47 µm²` **`−59.0%`**，宏 `42,330.10 → 17,677.37 µm²` `−58.2%`，Comb `10,833.00 → 9,078.27 µm²`，Noncomb `8,816.95 → 6,259.27 µm²`，Seq FF `10,011 → 6,837` `−3,174` FF）；WNS **`−0.42 → −0.39 ns`**（`+30 ps`，边界 `evict_reg` 输入延迟），内部 `reg2reg` **`−0.42 → −0.22 ns`**（`+200 ps`，`u_pht` 退出 Top-100 路径），TNS **`−3,171.75 → −240.90 ns`**（`−92.4%`），DRC **`0/0`**。

## 6. 变更记录

- 2026-12-26（`rtl/pf-setassoc-rtl`，`QOPT` + `1-FF Fair Bingo↔BOP RR`）：`l2_pkg.sv` 从 `ttg_cfg_pkg` 导入 `L2_EXT_PF_Q = L2_EXT_PF_Q_DEPTH = 32` 与 `L2_EXT_PF_BP = L2_EXT_PF_BP_THR = 28`；`l2_cache.sv` 新增纯 FF 输出 `ext_pf_near_full = (ext_cnt_q >= 28)` 经 `core_tile_mem`/`core_tile`/`dcache` 回传 `dcache_pf`，内联实现 32 项去重环形 `ext_pf_q`（零改动 `l2_pfq.sv`/`l2_bingo*`），并在 Step 5 派发仲裁中新增 1-FF `bop_bingo_rr_q` 实现 `ext_pf_q > Fair-RR(BOP ↔ PMP)`（同周期目标 bank 满时允许另一预取器回退派发，与 `AXI_L2.cpp` 1:1 逐拍对齐）；通过 `lint.sh` 0 告警与 8T `fm_gate` 87/87 PASS 0 周期差。
- 2026-12-26（`rtl/s4c-l2-pmp`，S4c MICRO'22 `PMP-6.75K-Tagged` 替换 L2 `u_bingo` PHT，同步 `trace-model` `PmpHw.h` / `config.h`）：保持 `l2_bingo` 外部端口与 `l2_cache`/`l2_bank`/`l2_bop` 零改动；`config.h` → `make cfg` 导出 `L2_PMP_*` 参数至 `ttg_cfg_pkg.sv`；`l2_bingo_pht.sv` 替换为 OPT `64×64×5b`（`5 × 64x64_wm` 1RW）+ PPT `128×2w×136b`（`2 × 128x136` 1RW）5 态 1RW FSM、无 valid FF 数组恒等化简（`cnt[0] != 0` 带影数组 SVA）、预读 1b LRU 及零桶形移位相对预测流水；`l2_bingo_agt.sv` 去除 408 个重复 `off` FF；12nm 4C Tier 2c DC 净省 **`−28,965.14 µm²`（`−46.7%`）**、reg2reg **`+200 ps`**、`0/0` DRC、`fm_gate` 87/87 0 拍差。
- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`l2_pkg` / `l2_cache` / `l2_bank` / `l2_bop` / `l2_bingo` / `l2_bingo_agt` / `l2_pfq` 全面参数化至 `L2_PA_W = PA_BITS = 36`、`L2_LINE_W = 30`、`L2_TAG_W = 19`（每路 25b Tag+Meta，8 路 = `512×200` 经 `ttg_sram_1rw` 映射至 `1 × 512×256` 1RW SRAM 宏）；`l2_ram_line_ok` 改为 `(|ln[L2_LINE_W-1:25]) || (ln[L2_LINE_W-1:22] == 4)` 支持 `[0x0_8000_0000, 0x10_0000_0000)` 62 GiB DDR；`l2_bop` `rr_tag_q` 保持 `[L2_LINE_W:8]`（23b）无损双射压缩，`l2_bingo` 区域标签扩至 24b。
- 2026-12-04（EXP-084 核心时序收敛 Wave 5，0 周期变化）：`l2_bank` 复用 Wave 4 `l3_slice` 方案——`tag_pipe_t` 随路携带 `ref_wcnt`/`ref_need_vqd`（切断 `s1_q/s2_q → mshr_q[psl]` 查表）、新增寄存态 `dp_rout_cnt_q`（带 SVA）、并将 `wr_q`/`ptw_q`/`rd_q`/`pf_q` 4 条队列全部改为零移位环形缓冲（`head_q`/`tail_q`/`valid_q` 位图）。12nm 商用工艺 1.5 GHz（`0.667 ns`, `dc-ultra-fast`, `real` 17 宏 + 2-cycle MCP）DC：`l2_bank` WNS **`−0.16 → −0.14 ns`**（CPL `0.76 → 0.75 ns`, TNS **`−1,405 → −944` (−33%)**, `423.5k µm²`）。
- 2026-12-12（`rtl/l2bank-0cyc`，纯 0 周期关键路径与逻辑级数压减）：针对 Wave 5 顶路径 `rd_head_q → rd_q_q`（38 级 / `0.75 ns`），实施 5 项纯 0 周期 RTL 重构——(1) 4 条入口队列预寄存 `*_front_q`（`wr_q` 仅预寄存 47-bit `wr_front_ctrl_q` + 独立 4-bit `wr_head_oh_q` + `ttg_onehot_mux` 选 576-bit 写载荷）与旋转 one-hot 队首指针 `*_head_oh_q`（含 `rout_head_oh_q`，带 SVA）；(2) `rd_q` 零加法器预计算候选级联，将晚到端口 `rd_push_v[2..3]` / `rd_push_req[2..3]` 下推至纯 2:1 mux 末级选通，并解耦 `wr_q`/`ptw_q`/`pf_q` 并行 `pop_*`；(3) 预寄存 1-bit `s2_tag_fwd_q`（带 SVA）消除 S2 9-bit 比较器跨模块瓶颈；(4) S0 信用阈值直比消元 + 6-bit 最低位 one-hot MSHR 匹配；(5) S2 SRRIP 2-bit `rrpv` 扁平受害者/增量并算与 one-hot `data_way_oh` 直驱 Data SRAM（并删除 `l2_pkg.sv` 死函数 `l2_srrip_victim`；严守 100% 纯同步 1RW SRAM 与 2-cycle MCP 红线）。12nm 商用工艺 Tier 2c（`BANK_ID=0`）WNS **+105.2 ps**（`-0.6826 → -0.5774 ns`，CPL `0.47 → 0.37 ns`）、总面积 `+9.43 µm²`（`+0.002%`，Comb `-163.50 µm²` / Noncomb `+172.94 µm²`）；Tier 2b `--pt-only`（4×`g_bank[0..3]` 各自保留 `BANK_ID=0..3` 专用网表）`l2_bank` 退出 `mem_top` Top-100（`97 → 0`），`mem_top` 全局 WNS `-0.6855 → -0.6827 ns`（`+2.8 ps`）、TNS `-12.5%`。
- 2026-12-12（`rtl/array-norm` 编码规范与 PPA 清理，同步 `trace-model` `AXI_L2.cpp`）：(1) `l2_cache.sv` `b*L2_MSHR_N+s` 改移位加法消除 72 个幽灵 `$mul`；(2) `up_b_q` 及非 ICache `up_r_q` 改零移位 Ring Buffer（`WR_PORTS=1`）；(3) `MASTER_ICACHE` 拆分为 `ic_dem_q`（深 8）与 `ic_pf_q`（深 8）双零移位 Ring Buffer + Demand>Prefetch 2:1 优先级仲裁与 1 拍 `ic_switch_hold_q` 防死锁切换（消除 64×516b 移位翻转）；(4) `l2_pfq.sv` 改零移位 Ring Buffer；(5) `l2_bingo_pht` / `l2_bop` 复位整理并接入 `rst_sw_addr`。
- 2026-12-13（`rtl/memsys-pr-0cyc`，纯 0 周期 P&R 跨块总线裁切、同构硬核化与读返回移位解耦）：(1) 将 VQD 写载荷/掩码选择（`dn_w_slot` + `dn_w_beat`）、B 通道旁路元数据选择（`dn_b_slot`）及 AR/AW 候选预选全部下沉至 `l2_bank` 内部，跨 bank VQD 载荷总线 `9,216b → 1,152b`（`-87.5%`）、下游 AR/AW/B/VQD 总输出 `10,776b → 1,488b`（`-86.2%`），同时消除 `l2_cache.sv` 24 项扁平 AR 数组与移位加法；(2) `l2_bank` `BANK_ID` 参数改输入引脚 `bank_id_i`（4 颗 bank 同构）；(3) `dp1_q → dp2_q` 移出 `is_bypass` 512b 移位至 `dp2_q → r_out_q` 并对 `dp2_q` 载荷加 `if (dp1_q.v)` 门控（严守 `l2_cache` 外部端口与 1RW SRAM / 2-cycle MCP 不变）。
- 2026-12-17（`rtl/pf-timely-berti`）：`l2_pkg.sv` 调整 `L2_PF_MAX_INF = 4`、`L2_PF_RES = 1`（`L2_MSHR_N=6`、`L2_PTW_RES=1` 不变）并新增 `L2_EXT_PF_Q = 16`；`l2_cache.sv` 新增纯寄存输入侧带 `ext_pf_valid`/`ext_pf_line` 与 `l2_pfq #(.N(16)) u_ext_pfq`（去重、满丢最老，先弹后压），Step 5 预取派发优先级设为 `ext_pf_q > BOP > Bingo`（零 `l2_bank` 关键路径变更）。
- 2026-12-15（`rtl/tapeout-hier`）：`l2_cache` / `l2_bank` / `l2_bingo` / `l2_bingo_pht` 新增带默认值的 `sram_cfg` 端口并贯通至全部 Tag/Data/PHT `ttg_sram_1rw`（0 周期变化）。
- 2026-12-18（`rtl/w3b-l2-timing`，Wave 3B 消除 W4 与 W16b 两大 >1.0 GHz 时序墙，同步 `trace-model` `BopHw.h` / `BingoHw.h` / `AXI_L2.{h,cpp}`）：(1) `l2_cache.sv` 新增 `ev_trig_*_q`/`ev_fill_*_q`/`ev_bingo_sent_q` 1 拍寄存级切断 `l2_bank → {u_bop, u_bingo}`；(2) `l2_bop.sv` 重构为 2 级流水线（Stage 1 预寄存 `s1_off_q` + RR 查表 + 6-bit 页内候选预计算，Stage 2 `score_q` 更新与 `NCAND=1` `l2_pfq` 并行）；(3) `l2_bingo_pht.sv` 新增 `pout_*_q` 1 拍输出流水级并行执行 `popcount` 与预旋转，`l2_bingo.sv` 移除发射器桶形移位器、改用 `throttled_q` 并在 `u_q` 入口新增 `push_cand_q`/`cand_line_q` 寄存级；(4) `l2_cache.sv` Step 6.1 `can_post_b` 改查 `up_b_cnt_q[w] < 15`、Step 6.2 RAW 检查改查 `up_wr_q[w].v`，彻底切断 `d_bid → Step 2.4 → Step 6.1/6.2 → g_bank/rd_q_q` 路径。12nm 商用工艺 DC（`0.667 ns`, RVT+LVT, `ULVT=0`, `TEST1=0/RME=0`）：独立 `l2_bop` CPL `0.60 ns`（WNS `0.00 ns`, `-803 ps`）、独立 `l2_bingo`（8 实宏）CPL `0.63 ns`（WNS `-0.02 ns`, `-746 ps`）；整模块 `l2_cache`（Tier-2c 8C, `CHAR_TCL_MISSES=0`）WNS `-0.79 → -0.78 ns`（+10 ps）、reg2reg `-0.76 → -0.69 ns`（+70 ps）、TNS `-41,321.6 → -30,545.8 ns`（`-26.1%`）、Cell Area `1,794,951.1 → 1,792,761.1 µm²`（`-2,190.0 µm²`）、Top-100 `u_bop` 路径 `55 → 0`、`g_bank → u_bop` `1.35 → 0.59 ns`（MET）、`d_bid → any reg` `0.51 ns`（MET）；全套验证 `lint` 0/0、`l2_pf_pipe_eq` 120k cyc + 2/2 FI PASS、`fm_gate` 78/78 0 周期差、`soc_gate` 10/10、Linux 26/26 窗 PASS、SPEC06 386 `-0.02%`。
- 2026-12-20（`rtl/bundle-a-memsys-slim`，Bundle A 纯 0 周期载荷与队列瘦身 `F1 + F8`，`l2_bank.sv` 保持不动）：(1) `l2_cache.sv` 特化 `m=2`（`2×516b`）与 `m=3`（`2×36b`）上游读响应缓冲（RTL `-15,426` FF，带 SVA）；(2) `l2_bop.sv` `rr_tag_q[256]` 改为 19b 无损双射 `[26:8]`（`-2,048` FF，对全地址空间与 `BopHw` 无条件等价）。验证：`doc_lint` 0 错、`lint.sh`（42 dirs + `lint_chip` + `lint_soc`）0 告警、`f1_l2_cache_eq` 100k 拍（`sim`+`-DSYNTHESIS`）0 差 + 2/2 故障注入捕获、`l2_pf_pipe_eq` 200k 拍（`sim`+`-DSYNTHESIS`）0 差 + 双射故障注入捕获、`fm_gate`（8T `SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）78/78 PASS 0 周期差、`soc_gate`（DDR64+DDR128）10/10 PASS。12nm 商用工艺 Tier 2c DC 同约束对比（`ULVT=0`，标准 `compile_ultra` + DRC，`CHAR_TCL_MISSES=0`）：`l2_cache`（8C, 76 实宏）WNS `-0.5303 → -0.4593 ns`（**`+71 ps`**）、reg2reg `-0.41 → -0.41 ns`（0 退化）、TNS `-16,435.16 → -13,710.90 ns`（`-16.6%`）、Cell Area `1,795,005.61 → 1,783,886.24 µm²`（**`-11,119.37 µm²`**，逻辑面积 `-4.89%`）、Seq Cells `120,368 → 114,052`（`-6,316` 实硅 FF，注：`EXT_MMIO_EN=1` 约束下 `m=3` 已被基线 DC 剪枝）、Leaf Cells `588,101 → 570,411`（`-17,690`）、Max Trans `0` / Max Cap `1`；独立 `l2_bop`（4C）WNS `-0.3220 → -0.3181 ns`（`+3.9 ps`）、reg2reg `-0.29 → -0.29 ns`、TNS `-47.52 → -35.08 ns`（`-26.2%`）、Area `11,864.88 → 8,624.57 µm²`（`-3,240.31 µm²` / `-27.3%`）、Seq FF `7,395 → 5,347`（`-2,048`）、`0/0` DRC。
