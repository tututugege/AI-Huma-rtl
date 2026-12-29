---
module: icache
area: frontend
rtl: rtl/frontend/icache
model: trace-model-fe-2ahead front-end/icache/icache_top.h、icache_top.cpp、icache_module.cpp、include/icache_module.h、front-end/front_top.cpp（F0 → F1 两级 ICache 流水、64 KiB `256×4` Lo/Hi 2 级流水、1 项 FDIP fill buffer）；ITLB 是 back-end 的 `TlbMmu`（`Kind::ITLB`）
status: 已实现并完成 Batch B/C 验证（64 KiB `256×4` Lo-32B/Hi-32B 2 级串联 VIPT + `S4a` 偶/奇 2-Bank 1RW 同步 Tag SRAM `icache_tag_bank.sv` + `S4a-FE-Fix` 链锁/切拍修复；`fm_gate` 92/92 0 周期差，12nm 商用工艺 DC `0/0/0` DRC）
depth: Tier 1 28nm 历史工艺 (Yosys+PrimeTime STA, clk=0.65ns, compute-node): icache 77 层 / Total 490,495.9 / WNS -1.24ns (Fmax_T1 0.529 GHz, pt_timing_reg2reg -1.18ns / 0.546 GHz)；front_top 64 层 / Total 2,682,267.5 / WNS -1.82ns (Fmax_T1 0.405 GHz，瓶颈已移出 u_icache)
---

# icache 设计文档（64 KiB 2 级 VIPT 指令缓存 + Lo/Hi 分体 + 单口 `1024×32` 宏）

> **2026-12-29 Wave 1-C 前端非 BPU 关键路径攻坚（`rtl/fe-crush-ftq`：`icache_resp.sv` A4-part1 纯 FF `resp_pc[5:1]` 预译码 32b 独热选择矩阵 + 共享 `norm_oh`/`any_oh` + 三角裁枝 + 零加法器 `fetch_up16`，严格 0 周期）**：
> - 针对 `u_icache` F1 级 `Data SRAM Q -> icache_resp -> inst_fifo`（全核 `-0.410 ns`, TNS `-2,219 ns`）组合延迟，取消 `icache_resp.sv` 内 16 路 5b 加法 `base + i` + 32:1 二进制选路 + 末级 NOP 选路：
>   1. 从早到达纯 FF `resp_pc[5:1]` 一次性预译码 32b `base_oh = 32'd1 << base` 并共享使能门控 `norm_oh`/`any_oh`，各通道以零门连线旋转生成独热选择向量；
>   2. 通道 `2..15` 利用 `!resp_single_word && base <= 31 - i` 不回绕特性，将选择宽度由 32:1 三角裁枝为 `(32-i):1`（`norm_oh[0..31-i]` 天然隐含 `in_line` 有效判定），配合平衡树 `ttg_onehot_mux` 与 3-bit 末级或掩码（`INST_NOP_LO = 16'h0013`）极小化 `resp_line -> fetch_half` 组合延迟；
>   3. `fetch_up16` 取消 6b 加法与 33:1 选路，改为 `norm_oh[15:0]` 驱动的 16:1 独热选路（`half[16..31]`，`base >= 16` 天然输出 0）。外部端口与逐拍行为 100% 严格 0 周期等价。
> - **12nm Tier 1（Yosys 12nm-LVT + PrimeTime CCS @ `0.667 ns`, `eda-16`）**：**`resp_line → fetch_half` 由 `0.1986 ns (9 级)` 降至 `0.1346 ns (4 级)`（`−64.0 ps / −5 级`）**、**`resp_line → fetch_up16` 由 `0.2005 ns (9 级)` 降至 `0.1164 ns (4 级)`（`−84.1 ps / −5 级`）**、**`any → inst_valid` 由 `0.2815 ns (8 级)` 降至 `0.2204 ns (6 级)`（`−61.1 ps / −2 级`）**；全局 WNS `+0.04 ns`（MET，TNS `0.00 ns`，0 违例），面积 `1,000.10 → 1,319.33 µm²`。验证：50k 随机逐位等价测试 `ICACHE_RESP_EQ_PASS`、全量 `lint.sh` 0 告警、`fm_gate.sh` **92/92 PASS（0 周期差）**。

> **2026-11-28 64 KiB（`256×4`）Lo-32B/Hi-32B 2 级串联 Tag-then-Data 升级（`rtl/fe-2ahead`）**：
> - **容量与宏重构（64 KiB，`16 × 1024×32` 1RW 宏）**：由 `8 ways × 64 sets`（`4-Bank 16×512b` 填满 `256 × 64×64`，`1,476.4k µm²`）改为 **`4 ways × 256 sets × 64B`**，按 **Lo-32B / Hi-32B** 垂直切分为两套独立单口 `ttg_sram_1rw #(DEPTH=1024, WIDTH=256)`（历史 28nm 工艺为 `16 × 1024×32` 1RW SRAM 宏，仅 `213.7k µm²`，`-85.5%` 宏面积且容量翻倍；现行 12nm 商用工艺见第 2 节与 `S4a`），彻底消灭 `4.00×` 深度 padding 与 8 路 512b Data Mux。
> - **2 级串联流水（`F0 → F1`）彻底斩断 92 级组合环**：
>   - **F0（ITLB + Even/Odd 2-Bank Tag + `hit_way` → 启动 1RW Data SRAM）**：仅用寄存 `ifu_addr` / `r_q.req_pc` 查 64 项 ITLB 与按 `idx[0]` 分奇偶 2-Bank FF 的 Tag/Valid（Block A 与同页下一行 Block B 奇偶永反、0 冲突，并行完成 4 路比对与 `arr_b_hit`），选定单路 `{hit_way, idx}`（和 `rd_pc[5]` 时 `Lo` 读 Block B）直接送入 `u_data_lo`/`u_data_hi`（取消 `fast_fire` 组合反推 `next_rd_index` 与 `ic_next_b_idx`）。
>   - **F1（Data SRAM 读出 + 半字切片拼接 → `inst_fifo`）**：锁存 `ic_f1_t` 与旁路行，直接从 `lo_rdata` / `hi_rdata` 经 `u_resp`（A 块）切出指令槽、B 块取 `lo_rdata` 的半字，推入 `inst_fifo`。
> - **严格单口 FDIP 1 项回填缓冲 + 零 SRRIP/hit 耦合**：`icache_fdip` 新增 1 项 `fb_v_q` 锁存 AXI 回填行，仅在 `!demand_tw_we && !demand_idle_req`（此时 `!fdip_fb_busy` 保证 `req_valid_in=0`）时写入 `u_arr`；`eff_fdip_we` 选路仅读寄存 `repl_q`/`valid_q`，彻底切断旧版 `hit_onehot -> SRRIP -> bank_we` 组合长路。
> - **VIPT 别名安全**：`256 sets` 使用 8-bit 虚拟索引 `VA[13:6]`（跨出 4 KiB 页 2-bit）；Tag 强制保留完整 20-bit 物理 PPN `PA[31:12]`，`icache` 只读且 `FENCE.I` 全清 `valid_q`，天然免疫同物理页不同 VA 颜色别名。
>
> **2026-11-27 Clean BPU v11 + 同页跨行 2-Fetch 精简**：
> - 随着 BPU 精简为单块 1-Taken 并引入同页跨 64B 缓存行 2-Fetch（`block_bnd` 仅在 4KB 页边界截断），ICache Port B 仅在 `base[5:0] > 32 && base[11:6] != 6'h3f` 时并行读取下一条同页相邻缓存行 `line + 1`（必然同物理页、必然不同 Bank）；
> - 直接复用 Port A 的 `resp_ppn`，删除 ITLB 第 2 个只读 peek 口（`icache_itlb` 由 `NPEEK=2` 缩减为 **`NPEEK=1`**，仅保留 `peek_fdip_*`），并删除 `icache.sv` 中的 `b_same_page` / `b_same_line` 旁路；
> - `front_pred_path` 对送往 `icache_fdip` 的 `fdip_s2_{en,va,clear}` 打 1 拍寄存（切口 B1），彻底切断 BPU S2 (`ovr/fin.next`) 到 FDIP 8 项去重 CAM 的跨模块长路径。
>
> **2026-11-26 `rtl/area-opt` 严格 1 拍同步 SRAM 升级（0 周期变化）**：
> - `icache_arr.sv` 4 个数据 bank（共 32 KiB，4×16×8×512b）由异步读切换为严格 1 拍同步 1R1W `ttg_sram_1r1w`（`WRITE_FIRST=1`）；
> - 借助 `front_fifo.next_rdata` / `fetch_addr_fifo.next_rd_*` / `front_fetch_buf.ic_next_{fa,b}_idx` 与 `icache_ctl.arr_next_{req_valid,rd_index}` 在 `T-1` 拍预发起读地址（VIPT 索引 `[11:6]` 虚实一致，且 `fa_head_fresh` 保证队首不于入队同拍弹出），内置 `` `ifndef SYNTHESIS `` SVA 断言逐拍校验预发起行号 100% 命中，77 测例 + 152 `riscv-tests` 零周期变化。
>
> **EXP-053 前端结构清理（Phase 1 + Phase 2）升级**：
> 1. **真 4-Bank 1R1W 阵列（`icache_arr.sv`）**：按 `set[1:0]` 显式拆成 4 个独立 1R1W bank（每 bank 16 组 × 8 路，综合落 7 个 `$mem_v2`）并配并行 SRRIP 更新，单模块面积由 916,659 降至 **389,270 单元（−57.5%）**；
> 2. **FDIP 去旁路一致性探针（P2-1，`icache_fdip.sv` / `icache.sv`）**：彻底删除跨子系统 `fdip_snoop_dirty` / `fdip_snoop_line` 旁路，改为 FDIP 预取发射前借既有 `dc_req` / `dc_resp` 通道发起 1 拍 DCache/WB/MSHR/fill 一致性探针（与 demand 探针互斥，命中或忙时让行）；同时删除 `resp_popped_q` 回波补丁（根治于 `axi_cpu_port_chan` 通道 0 的 `CLEAR_ON_POP=1`）；
>
> **EXP-051 里程碑 B 升级**：
> 1. **4-Bank 1R1W 数据/标签阵列**（`icache_arr` 按 `set[1:0]` 分为 4 bank，每 bank 16 组 × 8 路）：同拍支持需求块 A 与配对块 B（`fetch_second`）并行读出（同 64B 行时直接复用 A 的命中行，否则跨 bank 并行查读），不改变需求侧任何单块时序；
> 2. **2 读口只读 ITLB Peek**（`icache_itlb` 复用 `tlb_mmu_core` 的 2 个只读 CAM peek 口，零额外 PTW walker）：口 0 服务跨 4KB 页配对块 B 翻译，口 1 服务 FDIP 队首虚拟地址翻译，无副作用、不改替换状态、不触发页表遍历；
> 3. **S2 确认 2-Slot 实 AXI FDIP**（新增 `icache_fdip.sv`）：需求侧事务号收窄至 `0..7`，FDIP 独占 `8..9` 复用 `MASTER_ICACHE` 且严格让位于需求请求；8 项循环 VA 队列在 `refetch || bpu_ovr || fence_i` 清空、接收 S2 确认的 `predict_next_fetch_address` 以及配对块 B ICache 缺失行；每拍至多弹出 1 项队首（无组合 `while` 环），响应回填在 `!tw_we` 时经单写口写入并更新 SRRIP。

## 1. 职责

取指地址队列的队首地址进来，一个取指组出去。做五件事：

1. 把取指的虚拟地址交给 ITLB（指令 TLB）翻译，得到物理页号，或页故障；
2. 用物理页号在缓存阵列里查：命中就从缓存行里按地址切出 16 个槽的取指组（见 5.1）；
3. 缺失就通过 AXI 读口取一整行（物理地址 < 0x40000000 的取指不缓存，只取一个字，`mem_req_bypass = 1`），同时向 DCache 探针问同一行的 16 个字（自修改代码：DCache 里有更新的数据时用 DCache 的），回填一路；
4. 响应重取指（`refetch`）、FENCE.I（作废全部有效位）、SFENCE.VMA（`itlb_flush`）、预译码冲刷（`invalidate`，同拍的第二步）：取消在途请求和在途缺失；
5. 请求在途时记账 AXI 事务号：被取消的缺失的迟到响应要丢掉。

现行结构（含 Batch B `S4a` + Batch C `S4a-FE-Fix`）是两级流水：**F0** 用寄存的取指地址查 ITLB（8 项 L0 + 64 项 L1）与按 `idx[0]` 分偶/奇 2-Bank 的同步 1RW Tag SRAM（`icache_tag_bank.sv`，`4 × 128×64_wm` 1RW 宏，配合轻型 FF `valid_q` 支持 1 拍 `fence.i` 全清零与 F0 预发），选出命中路后启动数据 SRAM 读；**F1** 拿到 Lo / Hi 两半的数据，由 `icache_resp`（A 块）切出取指组，B 块直接取 `lo_rdata` 的 16 个半字（2026-11-29 清理 F 之前是第二个 `icache_resp` `u_resp_b`）。B 块是同页下一行（取指块跨 64 字节行但不跨 4 KiB 页时，`b_is_straddle` / `b_is_tail`）。另有 `icache_fdip`：接 BPU S2 确认的下一取指地址（`fdip_s2_*`，前端已打一拍），8 项去重队列（`FDIP_Q = 8`）、2 个 AXI 预取事务（`FDIP_N = 2`，事务号从 `FDIP_TX_BASE = 8` 起）和 1 项回填缓冲 `fb_v_q`（只在需求侧不写阵列时写入，保证阵列单口）。

模型里是一个调度单元 `front.core.icache`（`ICacheTop`）：`comb_fetch` 做取指步 N，`comb_invalidate` 做预译码冲刷的第二步 K；时序更新在 `seq`。RTL 的模块边界是为综合划的，模型里没有对应的类（`icache_module.cpp` 的 `ICache` 是它的状态机）。

## 2. 配置（`ttg_cfg_pkg` / `icache_pkg`，现行默认）

| 项 | 值 | 来源 |
| --- | --- | --- |
| 路数 × 组数 | 4 × 256，每行 64 字节（Lo-32B / Hi-32B 分体，共 64 KiB） | `ICACHE_WAY_NUM`、`ICACHE_SET_NUM`、`ICACHE_LINE_SIZE`、`ICACHE_WORD_NUM` |
| 标签 | `ICACHE_TAG_BITS = 24` 位（强制保留完整物理页号 `PA[35:12]` 以免 VIPT 别名歧义） | `ICACHE_TAG_BITS`（`ttg_cfg_pkg`） |
| 组索引 / 行内偏移 | 8 位虚拟索引（`VA[13:6]`）/ 6 位（`[5:0]`） | `ICACHE_INDEX_BITS`、`ICACHE_OFFSET_BITS` |
| 取指组 | 16 个槽，每槽一个 32 位窗口（从该半字起的 4 个字节） | `FETCH_WIDTH = 16`、`RVC_ENABLE = 1` |
| ITLB | 64 项（`tlb_mmu_core`，一个取指端口，`FETCH = 1`，F0 查询） | `ITLB_ENTRIES` |
| AXI 事务号 | 16 个（4 位 id，`0..7` 需求、`8..9` FDIP） | `IC_TXID_N`、`IC_TXID_W` |
| 缓存行请求 | 总长 63（= 行字节数 - 1） | `mem_req_total_size`（`icache_ctl`） |
| 不缓存的取指 | 物理页号高两位为 0，即物理地址 < 0x40000000，总长 3，旁路 | `ic_is_uncache`（`icache_pkg`） |
| 替换 | SRRIP（4 路每组 `IC_WAYS×2 = 8` 位 RRPV；先用无效路，否则 RRPV 最大路，无效时退回全局指针 +1） | `icache_arr`：`repl_q`；`icache_swap`：`replace_next` |
| 存储容量 | 数据 `Lo/Hi` 各 `4×256×256b` 1RW（`16 × 256×140` 1RW 宏）；标签 `2×(128×96b)` 严格单口同步 1RW SRAM（`ttg_sram_1rw #(.DEPTH(128), .WIDTH(96), .MASK_W(4))` → `4 × 128×64_wm` 1RW 宏），有效位保留轻型 FF `2×(128×4b)` 支持 1 拍 `fence.i` 全清零；SRRIP `256×8b` | `icache_arr` + `icache_tag_bank`：`HALF_W = IC_LINE_W / 2`、`BSETS = IC_SETS / 2`、`WAY_TAG_W = IC_WAYS × IC_TAG_W` |
| FDIP | 8 项地址队列、2 个预取事务、1 项回填缓冲 | `icache_fdip`：`FDIP_Q`、`FDIP_N`、`FDIP_TX_BASE` |

数据 SRAM（`ttg_sram_1rw`）在复位里清零，见 [common.md](common.md) 4.1 节。

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `clk`、`rst_n` | |
| 入 | `req_valid`、`fetch_address` | 统一 FTQ 的 IFU 队首（`ifu_rd_valid / ifu_rd_address`，见 [front_top.md](front_top.md)） |
| 入 | `pre_rd_valid`、`pre_rd_pc_lo`（`[8:0]` = `next_ifu_pc[13:5]`） | 下一拍需求取指的 F0 同步 1RW Tag SRAM 预发读提示（由 `front_top` 从纯 FF `bpu/pc_q`、`ftq2fe.ifu_next_pc_lo`、`ftq2fe.ifu_addr` 三选一驱动，0 气泡覆盖稳态流与冷 FTQ/重取指首拍） |
| 入 | `fdip_s2_en`、`fdip_s2_va`、`fdip_s2_clear` | BPU S2 确认的下一取指地址送 FDIP（`front_pred_path` 已打一拍）；`clear` = 全局 refetch 或 S2 覆盖 |
| 入 | `refetch`、`itlb_flush`、`fence_i`、`invalidate` | 全局重取指、SFENCE.VMA、FENCE.I、预译码冲刷（`do_predecode_flush`） |
| 入 | `csr_status_satp / privilege / mxr / sum / mprv / mpp` | ITLB 的翻译条件 |
| 入 | `mem_req_ready / accepted / accepted_id`、`mem_resp_valid / id / data[16]` | AXI 读口：请求被接收的脉冲和事务号、响应 |
| 入 | `dc_resp_valid / retry / miss / data` | DCache 探针的响应 |
| 入 | `ptw_walk_req_ready`、`ptw_walk_resp_*` | 页表遍历器对 ITLB 的响应 |
| 出 | `icache_ready` | 能接新请求：`!(itlb_flush | fence_i) & ifu_ready_q & !req_valid_q & !miss_txv & 状态为 IDLE` |
| 出 | `ic_inflight` | 在途取指数（0..2：F1 有效 + 登记槽有效），给 `inst_fifo_room` |
| 出 | `read_complete`、`fetch_pc`、`inst_valid[16]`、`page_fault_inst[16]`、`fetch_half[16]`、`fetch_up16`、`fetch_single_word` | A 块取指组：每槽一个半字（无效 / 缺页槽为 NOP 低半 `0x0013`）；`fetch_up16` = 槽 15 之上的半字（槽 15 无效或缺页时 0）；`fetch_single_word` = 不缓存的单字取指 |
| 出 | `b_hit`、`b_is_straddle`、`b_is_tail`、`b_a_len`、`b_actual_n`（4 位）、`b_half[16]` | B 块（同页下一行）：是否命中、是跨行续接还是只取尾半字、A 块槽数、有效槽数（`a_len + b_actual_n = 16`）、B 行 Lo 半的 16 个半字（不门控，只在 `b_hit` 时被读；B 的地址恒为 A 的下一行，不再输出） |
| 出 | `mem_req_valid / addr / total_size / bypass / id`、`mem_resp_ready` | AXI 读请求（地址 `PA_BITS = 36` 位） |
| 出 | `dc_req_valid`、`dc_req_addr` | DCache 探针请求（一拍脉冲，没有 ready） |
| 出 | `ptw_walk_req_valid / vpn / root_ppn`、`ptw_walk_resp_consumed`、`ptw_walk_flush` | ITLB 向页表遍历器的请求 |

## 4. 结构

```
 req_valid/pc ─► icache_slot ─► mmu_req ─► icache_itlb (tlb_mmu_core, FETCH=1, NPEEK=1) ─► ppn_valid / page_fault / ppn ─┐
 refetch, fence_i, invalidate ─►  icache_ctl ◄───────── hit, hit_line, first_invalid ◄── icache_arr ◄─ rd_index, cmp_tag ┘
                                   ├ icache_idle  : 空闲态一步（快速通路、登记通路、缺失分配）
                                   ├ icache_swap  : 缺失服务一步（发请求、等响应、等探针、回填）和 CANCEL_WAIT
                                   ├ icache_kill  : 取消一步 K（作用于 R0 或 R1）
                                   ├ icache_txn   : AXI 响应分类（有效 / 被取消 / 孤儿）
                                   ├ icache_probe : DCache 探针一步
                                   └ 响应 ─► icache_resp : 从 A 行切出取指组（u_resp）；B 块 = lo_rdata 的 16 个半字
 fdip_s2_* ─► icache_fdip : 8 项去重队列、2 个预取事务、1 项回填缓冲 ─► icache_arr 的回填写口（需求侧空闲时）
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `icache.sv` | 320 | 顶层：F0 → F1 两级（`f1_q`）、`dc_req_valid/addr` 1 拍输出寄存（`dc_req_v_q/dc_req_addr_q`，切断 W1/W12 到 `mem_route → dcache`）与 1-bit `dc_chan_busy_q/dc_orphan` 在途探针防混叠护栏、A 块响应与 B 块半字、连线、`ptw_walk_flush` 在复位后第一拍也置位 |
| `icache_pkg.sv` | 95 | 参数、`ic_regs_t`（控制寄存器）、复位值、状态编码、地址函数 |
| `icache_ctl.sv` | 315 | 例化下面各块，选择、寄存器、冲刷合并、`mem_resp_ready` 纯寄存器化（切断 W11）、存储侧输出 |
| `icache_arr.sv` | 384 | 阵列控制：Lo / Hi 数据 SRAM（`ttg_sram_1rw` ×8）、例化 2 份同步 1RW `icache_tag_bank`（Even/Odd）、4 级奇/偶 bank 1RW 仲裁（Write > Demand Read > FDIP `FB_RD` > FDIP Peek，直接由 `we`/`w_index[0]` 与 `fdip_we`/`fdip_w_index[0]` 2:1 选出 `tag_we[bk]` 绕开 8 位 `eff_w_index` 选路，并以纯 FF `fdip_blk` 解耦 7 位 `dem_tag_rdy`，L0 ITLB 缺失 `dem_tag_rdy && !ppn_valid` 时由 `hold_bk` 保持 SRAM Q）、A / B 两路命中比较（`dem_tag_rdy` 守卫与一热路使能）、第一个无效路、SRRIP 选路与更新、FDIP 3 拍回填查重/写口 |
| `icache_tag_bank.sv` | 106 | 单 bank 同步 1RW Tag SRAM + 轻型 FF Valid 存储叶子（`ttg_sram_1rw #(.DEPTH(128), .WIDTH(96), .MASK_W(4))` → `2×128×64_wm` 1RW 宏，`valid_q[128][4]` 支持 1 拍 `fence.i` 全清零；1-bit `rd_v_q` + 7-bit `rd_row_q` 追踪上拍同步读行号并在 `!re && !we && !inv_all` 时保持 `ME=0` SRAM Q；SVA `!(re && we)`） |
| `icache_itlb.sv` | 262 | `tlb_mmu_core(LANES=1, FETCH=1, NPEEK=0)` + 8 项 PLRU L0 ITLB（取指与 FDIP peek 共享 L0，彻底删除 64 项 L1 peek CAM/mux）+ PTW 响应打一拍寄存 |
| `icache_slot.sv` | 50 | 单项请求槽 `req_valid / req_pc / ifu_ready`、ITLB 请求 |
| `icache_idle.sv` | 59 | 空闲态一步 |
| `icache_swap.sv` | 166 | 缺失服务一步 |
| `icache_kill.sv` | 82 | 取消一步（不发无效探针，`r_n.ifu_ready = (r_n.state == IC_IDLE)`） |
| `icache_probe.sv` | 72 | 探针一步 |
| `icache_txn.sv` | 40 | 响应分类 |
| `icache_resp.sv` | 96 | A 块取指组切片：纯 FF 预译码 `base_oh` 独热矩阵 + 三角裁枝 16 槽半字 + 16:1 零加法器 `fetch_up16` |
| `icache_fdip.sv` | 405 | FDIP 预取：S2 地址去重队列（纯 FF 预比对 `eq_bm_c`/`eq_s2_c`/`bm_eq_s2` + 2 路推测控制 `arr_peek_rd_gnt = 0/1` 并行求解 `{qh, qn, w_bm, w_s2}` 后由 1-bit `arr_peek_rd_gnt` 末级选路）、L0 ITLB 翻译级（`pk_*_q`）、1 拍 Tag 预过滤级（`pk_chk_*_q`，切断 W12）、预取事务、1 项回填缓冲 |

状态：`ic_regs_t` 共 136 位（请求有效 1、请求 pc 64、`ifu_ready` 1、状态 3、缺失事务号有效 1 + 号 4（`IC_TXID_W`）、`ready_seen` 1、在途 16 + 被取消 16（`IC_TXID_N`）、探针 3 位控制 + 字号 4、`ppn` 20、替换指针 2（`IC_WAY_W`））；两个 512 位的数据寄存器 `resp_line_q`（响应行）、`probe_line_q`（探针行，按字写使能）；阵列；替换状态 `repl_q`（`IC_SETS` = 256 组 × `IC_RB` = 8 位，复位清 0，`fence.i` 不清）；F0 → F1 寄存器 `f1_q`；FDIP 的队列、事务槽和回填缓冲；ITLB 的 64 项。

状态机 5 个状态（`ic_state_e`）：`IC_IDLE`；`IC_SWAP_REQ`（缺失，AXI 请求还没被接收）；`IC_SWAP_WAIT`（已被接收，等响应）；`IC_WAIT_DC`（响应已到，等探针完成）；`IC_CANCEL_WAIT`（缺失被取消，但请求刚好在被接收的路上，等一拍让接收脉冲过去）。模型是（状态，AXI 状态）两个量，AXI 忙只出现在 SWAP_IN，合成一个 5 态编码；模型的 `DRAIN` 没有任何入口，不编码。

### 一次冲刷拍里的双步

预译码冲刷那一拍（`invalidate = 1`）模型先做取指步 N，再做取消步 K。RTL 一次组合求值：`R1 = kill1 ? K(R0) : N(R0)`（`kill1 = refetch | fence_i`），`R2 = invalidate ? K(R1) : R1`，`R2` 是时钟沿装载的值。取指组和阵列写口只看第一步（`resp_valid = !kill1 & ...`，不含 `invalidate`）；`mem_req_valid` 在 `invalidate` 或 `kill1` 时拉低；`mem_resp_ready` 完全由第一步寄存器态与响应 ID 决定（`drop_resp || (!kill1 && !is_idle && swap_mem_resp_ready)`，`u_k1_a/u_k1_b` 固定接 `mem_resp_valid = 0`，彻底切断 `icache_arr/hit` 与 `invalidate` 到 `mem_resp_ready → l2_cache` 的组合路径，并由 SVA 校验 `is_idle && !kill1 && invalidate` 下 `k1_b_mrr == k1_a_mrr`）；DCache 探针请求在 `kill1 || invalidate` 时不再发出无效探针，并在 `icache` 顶层经 1 拍输出寄存器（`dc_req_v_q / dc_req_addr_q`）驱动至 `mem_route`（彻底切断 `invalidate` 与 `u_fdip` 到 `mem_route → dcache` 的跨模块路径）。

### FDIP 3 级解耦预取流水与 1RW Tag SRAM 仲裁（`icache_fdip` / `icache_arr`）

- **奇/偶 2-Bank 同步 1RW Tag SRAM 仲裁（`icache_arr`）**：每 bank 为 1 份 `ttg_sram_1rw #(DEPTH=128, WIDTH=96, MASK_W=4)`（12nm 商用工艺映 2 颗 `128×64_wm` 1RW 宏，2 bank 共 4 颗 `9.21k µm²`），`valid_q[128][4]` 留轻型 FF 保证 1 拍 `fence.i` 清零；每拍每 bank 严格单口互斥（SVA `!(re && we)` 与 `$onehot0`），优先级 `P0 Refill/FDIP Write > P1 Demand Tag Read（当拍未就绪重读或下拍 pre_rd 预发读） > P2 FDIP FB_RD > P3 FDIP Peek`。
- **F0 预发读、防链式气泡与 L0 ITLB 缺失 Q 保持**：稳态流与冷 FTQ/重取指首拍由 `front_top` 用纯 FF 三选一（`bpu/pc_q`、`ftq2fe.ifu_next_pc_lo`、`ftq2fe.ifu_addr` 的 `[13:5]`）驱动 `pre_rd_valid/pre_rd_pc_lo` 在 `T-1` 拍预发 Tag SRAM 读，`T` 拍 `dem_tag_rdy` 校验 `rd_v_q && (rd_row_q == row)` 直接命中 0 额外气泡；当仅同 bank 写后冲突（`tw_we`/`fdip_fill_we` 同 bank 写后首拍）导致 `dem_tag_rdy=0` 时登记入 `r_q` 并在下拍重读自愈，且**仅当 `!dem_tag_rdy` 时才重读当拍行**（已就绪的登记槽 `req_valid_r && dem_tag_rdy` 直接预读下一 `ifu_head`，彻底消灭旧版 `req_valid_reg` 触发的 2-拍/块链式自锁）；`icache_tag_bank` 在 `ME=0`（`!re && !we && !inv_all`）时保持 `rd_v_q`/`rd_row_q` 与 SRAM 输出 `Q`（实测验证 12nm 商用 1RW `128×64_wm` 宏 `ME=0` 严格保持 `Q`），当拍需求命中 Tag 预读却遇 L0 ITLB 缺失（`dem_tag_rdy && !ppn_valid`）时通过 `hold_bk` 拉低对应 bank 的 `re`（`ME=0`）直接保持已读出 Tag 至次拍（零 `ADR`/`fdip_peek_rd_gnt` 额外路径、仅纯 FF `cur_bk_used` 屏蔽 FDIP 覆写当拍 bank），彻底消除 L0 ITLB 缺失时的 Tag 覆写二次重读气泡。
- **FDIP 3 拍解耦回填状态机（`FB_IDLE → FB_RD → FB_CMP → FB_WR`）**：`FB_RD` 独占 bank 发 1RW Tag 读 → `FB_CMP` 比较 `arr_fb_hit`（命中丢弃，缺失转 `FB_WR`，期间若遇 `demand_tw_we` 则退回 `FB_RD` 重查防重插）→ `FB_WR` 纯 FF 驱动 `fdip_fill_we` 写 Tag/Data SRAM（完全切断 `Tag SRAM Q → Data SRAM ME/WE` 路径）。
- **Stage P0（VA 队列弹出 + L0 ITLB 翻译 + 1RW Tag 预发读 → `pk_*_q`）**：由 `q_va_q[qh_q][7:0]` 驱动 `fdip_peek_rd_index` 向 `icache_arr` 申请空闲 bank 读口；若目标 bank 被 P0/P1/P2 占用则**顺延（defer）1 拍**不弹出队列；获授（`arr_peek_rd_gnt`）时当拍启动 1RW Tag 读并弹出翻译，次拍 `pk_v_q && !pk_checked_q` 直接消费 SRAM `rdata` 比对。
- **Stage P1（1 拍 ICache Tag 预过滤 → `pk_chk_*_q`）**：`pk_v_q` 按 `!pk_checked_q` 消费上拍 Tag SRAM 读出比对结果 `arr_peek_hit`（命中丢弃，缺失在 `!pk_chk_v_q` 时送入 `pk_chk_*_q`，否则置 `pk_checked_q=1` 暂存避免二次读 SRAM）。
- **Stage P2（去重与 1-beat DCache 探针发射）**：仅由 `pk_chk_*_q` 驱动 `fdip_dc_req_valid/addr`（再经 `icache` 顶层 1 拍输出寄存送往 `mem_route`）。

## 5. 一拍内的数据流

### 5.1 取指组的切片（`icache_resp`）

槽 i 是行内半字 `pc[5:1] + i`；半字下标超出这行的槽无效；槽 i 的 32 位窗口 `{槽 i+1, 槽 i}` 由前端拼（`front_head_fix`），所以只另给一个高半字 `fetch_up16`：槽 15 有效时为它之上的半字（行末之上为 0），否则 0（取指组止于行末或单字）。页故障时 16 个槽全有效、全带 `page_fault_inst`、半字为 NOP 低半（`0x0013`），`fetch_up16 = 0`。不缓存的响应只有一个字：槽 0、1 有效。`fetch_pc = resp_valid ? resp_pc : 0`。B 块不经 `icache_resp`：B 恒从下一行半字 0 起、全在行内，`b_half[i]` 直接取 `lo_rdata` 的第 i 个半字。（只支持 `RVC_ENABLE = 1`：按字切的分支 2026-11-29 删除。）

### 5.2 请求、查表和快速通路

1. `icache_slot`：`mmu_req_valid = !kill & (登记槽有效 | (req_valid & 槽空闲))`，`mmu_req_vtag` 取登记槽的 pc 或本拍的 pc（不依赖 ITLB 的回答，没有组合环）；
2. ITLB 回答 `ppn_valid / page_fault / ppn`（未命中则 `ppn_valid = 0`，下一拍再问）；
3. 阵列读：`rd_en = !refetch & (req_valid | 登记槽有效)`，组索引取登记槽或本拍 pc 的 `[13:6]`（`ICACHE_INDEX_BITS = 8`，VIPT：比 4 KiB 页多 2 位）；比较条件 `cmp_valid = IDLE & !kill1 & ppn_valid & !page_fault & (...)`，比较标签 = ppn；最低的匹配路命中；
4. 空闲态一步：**快速通路**——本拍新来的请求且 ITLB 已有回答（`fast = !req_valid_q & req_valid & ppn_valid`），命中或页故障就当拍回答；**登记通路**——否则请求登记到槽里，之后每拍用登记的 pc 重试，直到答出。登记的请求缺失（`ppn_valid & !page_fault & !hit`）则分配一个空闲事务号，进 `IC_SWAP_REQ`；
5. 缺失服务：发 AXI 读（`mem_req_valid = SWAP_REQ & !accepted`）；被接收后若响应还没到，进 `SWAP_WAIT`；响应到（`gnt`）后若探针已完成就回填，否则进 `WAIT_DC`；回填：写一路（`tw_we = finish & !不缓存`），同拍把行作为取指响应；探针 16 个字全命中时，回填并响应的是探针行（DCache 里的更新数据），否则是内存行；
6. 取消：`refetch | fence_i` 时 K：丢掉登记请求、`ifu_ready` 置 0；在途缺失：请求已经出去（或本拍被接收）就把事务号标为"被取消"，迟到的响应由 `icache_txn` 判为丢弃并用 `mem_resp_ready` 吞掉；若请求已经 `ready` 但接收脉冲还没来则进 `CANCEL_WAIT` 等一拍；否则直接释放；
7. `icache_ready` 来自寄存器；取消后 `ifu_ready` 当拍恢复（`r_n.ifu_ready = (r_n.state == IC_IDLE)`，仅在等待 AXI 接收脉冲进入 `IC_CANCEL_WAIT` 时拉低，与模型一致），这是固定行为，没有开关。

**替换状态（SRRIP）**：RRPV（re-reference prediction value，再访问预测值，0 = 预计很快再用，3 = 预计很久不用）。

- 读：与标签 / 有效同一个组索引（`rd_index`），异步读，看到的是本拍开始时的值；
- 命中（`hit`，即比较有效且某路匹配）：该路置 0；
- 回填（`tw_we`）：先把整组"变老"到最大值为 3，再把回填的路置 2；
- 命中只发生在 IDLE、回填只发生在缺失服务态，同一拍不会同时有，写口一个；写在时钟沿生效；
- 选路（`icache_swap`，`gnt` 那一拍算出、存进 `replace_idx`）：不缓存的取指不动；有无效路用第一个无效路；否则查表读有效（`rd_en`）时选 RRPV 最大的路（同值取路号最小），读无效时用旧的全局指针 +1。

`icache_probe`：缺失服务期间，对同一行的 16 个字逐个向 DCache 发探针（不缓存的取指没有探针，直接完成）；响应可以要求重试（原字重发）；某个字缺失就整个探针算不命中；16 个字都命中才算命中。

## 6. 关键路径与深度

### 6.1 `rtl/fe-2ahead` 64 KiB (`256×4`) Lo-32B/Hi-32B 2 级串联 VIPT + 1-entry FDIP fill buffer（当前实测，`compute-node`，`clk=0.65ns`）

相比早期的"单拍 ITLB → 8 路全读异步阵列 → 512-bit 选中 → 取指队列"单拍大环，本轮改造将阵列拆分为 **Lo-32B / Hi-32B 2 级串联 Tag-then-Data (`F0→F1`) VIPT**，历史 28nm 工艺采用 **16× `1024×32` 严格 `1RW` SRAM 宏**，并加入 **1 项 FDIP fill buffer (`fb_v`)**，彻底消除了组合反馈环（`OPT-150`）与窄深拼宏造成的 4× 面积膨胀，同时让 `u_icache` 彻底退出 `front_top` 第一关键路径。

1. **Tier 0-elab 快速宏估算（`Fallback=0`）**：
   - `icache`：`Time=0.46s`，`Macros=16`（`16× 1024×32` 28nm 1RW SRAM 宏），`MacroArea=213,657.9`，`SRAM_ns=0.356`。
   - `front_top`：`Time=4.85s`，`Macros=117`（`16× 1024×32`、`8× 256×64`、`6× 256×72`、`87× 512×72`），`MacroArea=1,657,805.9`，`SRAM_ns=0.359`。
2. **Tier 1 Yosys+PrimeTime STA 实测（`PT_LINK_STATUS=1`、`mem_v2=0`、`fb_bb=0`、`unmapped_std=0`）**：

| 模块 / 配置 | Leaf | Seq | Macros | Macro 面积 | Logic+FF 面积 | Total 面积 | WNS_total / WNS_r2r (ns) | Levels | CPL (ns) | Fmax_T1 (GHz) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: |
| `main (6c42731)` `icache` 32K (Tier 2a 历史参考) | — | — | — | — | — | 1,713,504.4 | — (WNS* -4.33) | — | — | — |
| `fe-2ahead` `icache` 64K 2 级 (Tier 1) | 349,502 | 31,258 | 16 (`1024×32`) | 213,657.9 | 276,838.0 | **490,495.9** (-71.4% vs 32K Tier 2a) | `-1.24` / `-1.12` (`pt_timing_reg2reg=-1.18`, `arrival=1.76`) | 77 | 1.82 | **0.529** (r2r 0.546) |
| `main (6c42731)` `front_top` 32K (Tier 1) | — | — | 436 | 3,495,845.0 | 876,338.6 | 4,372,183.6 | `-2.64` / `-2.13` (`pt_timing_reg2reg=-2.62`) | 92 | 3.13 | 0.304 |
| `fe-2ahead` `front_top` 32K (Tier 1) | — | — | 356 | 2,905,323.2 | 1,050,453.6 | 3,955,776.8 (-9.5%) | `-2.59` / `-1.90` (`pt_timing_reg2reg=-2.54` at `u_icache.u_arr`) | — | — | 0.309 |
| `fe-2ahead` `front_top` 64K 2 级 (Tier 1) | 1,231,646 | 111,888 | 116 (`16×1024×32`+BPU) | 1,642,622.9 | 1,039,644.6 | **2,682,267.5** (-38.7% vs main / -32.2% vs 32K) | `-1.82` / `-1.82` (`in->reg=-1.41`, `reg->out=-1.42`) | 64 | 2.30 | **0.405** (+33.2% vs main) |

3. **关键路径拆解**：
   - `icache` 独立综合（`t_yosys=133s`，`t_pt=21s`，`t_total=158s`，`TNS=-23,200.65`，`Violating=31,027`）：总最差路径 `pt_timing_max=-1.24ns` 为外部输入 `ptw_walk_resp_valid -> FF`（`in->reg=-1.24`, `reg->out=-0.00`, `in->out=-1.03`）；纯内部寄存器到寄存器路径 `pt_timing_reg2reg=-1.18ns`（`arrival=1.76ns`）位于 ITLB / `icache_ctl` 状态控制寄存器之间。
   - `front_top` 整前端综合（`t_yosys=375s`，`t_pt=64s`，`t_total=454s`，`TNS=-103,936.91`，`Violating=99,607`）：`u_icache` 已经完全退出前级关键路径（`32K` 时最差 `pt_timing_reg2reg=-2.54ns, arrival=3.03` 卡在 `u_icache.u_arr`），当前第一关键路径转移至 BPU 的 `u_pred_path.u_bpu.u_arrays.u_ftb1.u_wrb.rd_key[8] -> bk_addr[9] -> u_pred_path.u_bpu.u_arrays.u_ftb1.u_mem.g_bk[0].u_sram.g_512x72.g_t[0].u_macro/A[0]`。

### 6.2 S4a 1RW Tag SRAM + FE 根治修复 4C 12nm Tier 2c DC 实测（`rtl/s4a-fe-fix`，`clk=0.667ns`，`ULVT=0`，`real` SRAM）

采用 `wave7` 整核边界特征化约束（`0.667ns`、12nm 商用工艺 9T RVT+LVT worst-case 角、4 核标准 `compile_ultra`、`TEST1=0/RME=0`、`CHAR_TCL_MISSES=0`、`DC_LINK_STATUS=1`），将 `g_tag_bank[0..1]` 由纯 FF 替换为 `4 × 128×64_wm` 1RW 宏（PA36 24b tag × 4-way = 96b/行），并进一步在 `rtl/s4a-fe-fix` 中合入防链式气泡、`ME=0` L0-miss Q 保持与纯 FF `fdip_blk` 时序解耦：

| 指标 | `wave7` 基线（PA32） | S4a 初版 `icache_new` | **`s4a-fe-fix` (`icache_new_v2`)** | Δ（vs S4a 初版 / vs `wave7` PA32） |
| --- | ---: | ---: | ---: | --- |
| `icache` 总面积 (`µm²`) | `171,696.78` | `135,713.78` | **`135,359.61`** | **`−354.17 (−0.26%)`** / **`−36,337.17 (−21.16%)`** |
| `g_tag_bank[0..1]` 面积 (`µm²`) | `47,447.86` | `11,194.62` | **`11,204.41`** | `+9.79` / **`−36,243.45 (−76.4%)`** |
| Combinational Area (`µm²`) | `43,322.33` | `13,743.04` | **`13,575.76`** | `−167.29` / `−29,746.57 (−68.7%)` |
| Noncombinational Area (`µm²`) | `27,910.92` | `12,295.72` | **`12,108.84`** | `−186.88` / `−15,802.08 (−56.6%)` |
| Macro Area / Count | `100,463.54` (`16`) | `109,675.02` (`20`) | **`109,675.02` (`20`)** | `0` / `+9,211.48`（`4×128×64_wm` 1RW 宏） |
| Sequential / Leaf Cells | `31,677` / `185,975` | `11,552` / `60,538` | **`11,552` / `60,166`** | **`0` FF / `−372` cells** |
| 内部 `reg2reg` WNS (`u_fdip/q_va_q`) | `-0.410 ns` | `-0.380 ns` | **`-0.360 ns`** | **`+20 ps` 更快** / **`+50 ps` 更快** |
| `pre_rd_pc_lo -> u_fdip/q_va_q` | — | `-0.3796 ns` | **`-0.3796 ns`** | **`0.0 ps`** |
| TNS / DRC (`Max Trans / Cap / Nets`) | `-11,063.58 ns` / `0/0/0` | `-2,423.14 ns` / `0/0/0` | **`-2,437.38 ns` / `0/0/0`** | `−14.2 ns` / **全零洁净** |

关键路径对比：
- **改动路径全面提速**：纯 FF `fdip_blk` 彻底切断 `r_q[req_valid] → 7b dem_tag_rdy → fdip_peek_rd_gnt → u_fdip/q_va_q` 组合链，将内部 `reg2reg` WNS 由 `-0.380 ns` 优化至 **`-0.360 ns`（`+20 ps`，较 `wave7` `-0.410 ns` 快 `+50 ps`）**；`pre_rd_pc_lo → u_fdip/q_va_q` 维持 `-0.3796 ns`（`0.0 ps`）；新增 `u_itlb/ppn_valid → hold_bk → u_tag_bank/ME` 未进入 Top-100 路径（优于 `-0.37 ns`）；
- 未改动关键路径 `refetch → ptw_walk_req_valid`（`-0.4077 → -0.4052 ns`, `+2.5 ps`）与 `u_data_hi → fetch_half`（`-0.3888 → -0.3838 ns`, `+5.0 ps`）均微幅改善；单模块最差 WNS 仍位于未改动外部口 `invalidate → u_ctl/r_q_reg[probe_inflight]`（`-0.4559 → -0.4651 ns`, `9.2 ps ≤ 15 ps` 综合抖动），系 `icache_char.tcl` 给 `invalidate` 标定 `input_delay=0.803 ns > 0.667 ns` 触发 DC `OPT-1720`（不可行路径跳过 LVT 优化，逻辑级数保持 7 级）所致。

### 6.3 历史基线参考（2026-11-19 SRRIP）

单模块综合深度 **70 层**（icache；2026-11-19，SRRIP 之后；之前 69；`scripts/synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`，生成门代理，不是时序）。综合报告给出的最长路径：从 `\u_ctl.r_q [136]` 到 `\u_ctl.r_q [44]`。快速通路把取指地址、ITLB 查找、8 路标签比较、512 位命中路选择、16 路切片与取指侧展开/预译码压在同一拍里完成。

EXP-045 的 SRRIP 选路（4 个 RRPV 级各一个 `ttg_first_set`，再按级优先）只接在重填受害路的寄存器输入上，不在上述取指链上。

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- 模型的 I-Cache **没有数据阵列**：命中后的指令字从功能内存读（`icache_top.h` 文件头：`the instruction words from the functional memory`），只维护标签和有效位；RTL 有真正的数据阵列（`IC_WAYS × IC_SETS` = 4 × 256 行 × 512 位，拆成 Lo / Hi 两个 `1024 × 256` 位 SRAM）。二者在自修改代码上靠 FENCE.I（作废有效位）和缺失时的 DCache 探针取得一致，由整核门禁（`fence-i-self-modify`）和 Linux 检验；
- 替换策略：模型的 `icache_module.cpp` 还读环境变量 `ICACHE_REPL`（`rr` / `plru` / `srrip`，只用于 EXP-045 的比较，默认 `srrip`）；RTL 只实现 `srrip`；
- 同页下一行的第二块读：模型在 `front_top.cpp` 里用 `ICacheTop::fetch_second`（功能内存读 + 标签 peek）；RTL 由同一次 F0 查 B 行标签、F1 读 Lo / Hi 实现（`b_*` 输出），周期一致靠 `fm_gate`；
- 模型的 PMU 分类（`drive_perf`）、`lookup_pending` 之类的 SRAM 查表模型、`std::exit` 自检：RTL 以可读逻辑翻译，不复刻；
- 模型的 `read_ready` 在 `reset` 时返回 true；RTL 的 `ifu_ready` 复位值为 0，因此复位释放后第一拍 `icache_ready = 0`（`icache_pkg.sv` 里 `IC_REGS_RESET` 的注释）。模型的 `ifu_req_ready_r` 复位值是 true，但参考的第一拍还会与上一次 comb 的 `ifu_req_ready` 输出相与，那个值复位后是 false。第二拍起两边一致（`ifu_ready_d` 每拍重算）。

RTL 与模型保持一致的细节（容易误判为 bug）：

- `replace_idx` 仍是一个**全局**寄存器（不是每组一个），存的是 `gnt` 那一拍选出的路（`replace_idx = replace_next`）；`WAIT_DC` 态回填用这个存下来的路（`tw_way = wdc ? r.replace_idx : replace_next`）；不缓存的取指不动它；查表读无效时选路退回"指针 +1"（模型同样）；
- SRRIP 的替换状态不随 `fence.i` 清除（有效位清掉后先用无效路，旧状态只影响之后的选路），模型同样；
- `ppn_r`（缺失的物理页号）在登记通路每次 ITLB 有回答（非故障）都更新；
- 冲刷拍里 K 不再新发死探针请求（Wave 3A W1，与模型同步）；
- ITLB 在登记请求有效的每一拍都被查询（含缺失服务期间）；`tlb_mmu_core` 的 `FETCH` 参数关掉 DTLB 才有的"提前回填 / 消费"路径；
- `ptw_walk_flush` 复位后第一拍也置位：参考的初始化调用把 ITLB 的 flush 留在遍历器口上；
- ITLB 前提 `itlb_flush ⇒ refetch`（后端 SFENCE.VMA 同时冲刷流水线）：RTL 用"fence > cancel > translate"的优先级，并加了仿真断言（`icache_itlb.sv`）。

未核对（继承自旧文档）：

- 旧文档说 `icache_ctl` 里 `has_invalid` 不看 `rd_en`、`ppn_r` 只在某些条件更新等若干"等价变异"：这是旧变异检查的结论，没有重做；
- 旧文档说"取指 `paddr < 0x40000000` 走单字旁路读"对应模型的 `CONFIG_ICACHE_MMIO_UNCACHE_LIMIT`：RTL 一侧（`ic_is_uncache`）已核对，模型一侧的常量名和值没有核对；
- `icache_pkg.sv` 和 `icache_itlb.sv` 的注释还引用旧文档的章节（"docs/modules/icache.md 4.1 item 5"、"Assumption (docs/modules/icache.md)"），对应本文第 7 节，注释本轮没有改。

## 8. 验证

- **S4a FE 损耗根治（`rtl/s4a-fe-fix`，本轮最新实测）**：
  - **三仓配置与文档门禁**：`make cfg`（204 常量，0 diff）、`scripts/doc_lint.py`（140 文件，0 错）、未保护 `VER-721` 默认端口检查（0 命中）、`trace-model` `make all check`（`comb_graph` 0 hazards、`check_env_vars` 38/38 OK、4/4 C++ 单测全 PASS）+ 三套刷新基线 **192/192 PASS**（`baseline.csv` 62/62、`baseline_nopf.csv` 62/62、`baseline_c.csv` 68/68）；
  - **全量 Lint**：`bash scripts/lint.sh` → `lint ok (42 dirs, + lint_chip, lint_soc)`（0 告警 / 0 错误）；
  - **模块级定向 + 10 万拍随机等价 + 3 组故障注入测试（`tests/s4a_icache_tag_eq/run.sh`）**：**5/5 PASS**：
    1. `sim`：定向 D1–D5（含新增 D5 L0 ITLB 缺失 `!ppn_valid` `ME=0` Q 保持与 `req_valid_reg` 断链预发读）+ 100,000 拍随机（`defer=42028`, `par_peek=5473`, `we_par=1539`, `self_heal=44765`, `fence=419`, `fb_wr=7199`, `fb_dup=44`, `l0_hold=573`），0 错、全部 1RW SVA 洁净；
    2. `synth`（`-DSYNTHESIS`）：0 错；
    3. `FI1`（移除 `fdip_blk` 对 `fdip_peek_rd_gnt` 的阻塞）→ D1a 捕获；
    4. `FI2`（屏蔽 `inv_all` 清零 `valid_q`）→ D3 捕获；
    5. `FI3`（在 `icache_tag_bank` 同时驱动 `re=1 && we=1`）→ 1RW SVA `!(re && we)` 捕获；
  - **91/91 整核功能与逐拍周期门禁**：8 线程 `core_tb`（`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）跑 `scripts/fm_gate.sh` → **`PASS 91 FAIL 0 SKIP 0`**，与刷新后的 `scripts/ref_cycles.txt` **0 拍差**，0 SVA/FM 违例；
  - **4C 12nm 商用工艺 Tier 2c DC 实测**：详见 §6.2（总面积 **`135,359.61 µm²`**，较 S4a 初版再省 **`−354.17 µm²`**，内部 `reg2reg` WNS **`-0.380 → -0.360 ns (+20 ps)`**，0 新增 FF，DRC `0/0/0`，`CHAR_TCL_MISSES=0`）。
- **S4a 1RW Tag SRAM + F0 预发读 + defer `fdip_peek`（`rtl/s4a-icache-tag`，历史基线）**：
  - **三仓配置与文档门禁**：`make cfg`（183 常量，0 diff）、`scripts/doc_lint.py`（139 文件，0 错）、`trace-model` `make all check`（`comb_graph` 22m/43p 0 hazards、`check_env_vars` OK、4 项 C++ 单测全 PASS）+ 三套基线 **192/192 PASS**（`baseline.csv` 62/62、`baseline_nopf.csv` 62/62、`baseline_c.csv` 68/68）；
  - **全量 Lint**：`bash scripts/lint.sh` → `lint ok (42 dirs, + lint_chip, lint_soc)`（0 告警 / 0 错误）；
  - **模块级定向 + 10 万拍随机等价 + 3 组故障注入测试（`tests/s4a_icache_tag_eq/run.sh`）**：**5/5 PASS**：
    1. `sim`：定向 D1–D4（同 bank 冲突 defer `fdip_peek`、跨 bank 并发、refill 写与 `fdip_peek` 跨 bank 并发、L0/冲突自愈、`fence.i` 1 拍清零、`FB_RD→FB_CMP→FB_WR` 含写冲突重查与重复跳过）+ 100,000 拍随机（`defer=28809`, `par_peek=7103`, `we_par=1259`, `self_heal=45088`, `fence=419`, `fb_wr=7529`, `fb_dup=44`），0 错、全部 SVA 洁净；
    2. `synth`（`-DSYNTHESIS`）：0 错；
    3. `FI1`（移除 `dem_rd_req` 对 `fdip_peek_rd_gnt` 的阻塞）→ D1a 捕获；
    4. `FI2`（屏蔽 `inv_all` 清零 `valid_q`）→ D3 捕获；
    5. `FI3`（在 `icache_tag_bank` 同时驱动 `re=1 && we=1`）→ 1RW SVA `!(re && we)` 捕获；
  - **87/87 整核功能与逐拍周期门禁**：8 线程 `core_tb`（`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）跑 `scripts/fm_gate.sh` → **`PASS 87 FAIL 0 SKIP 0`**，与刷新后的 `scripts/ref_cycles.txt` **0 拍差**，0 SVA/FM 违例；
  - **4C 12nm 商用工艺 Tier 2c DC 实测**：详见 §6.2（总面积 **`135,713.78 µm²`**，较 `wave7` PA32 净省 **`−35,983.00 µm²` (`−20.96%`)**、较 PA36 校准基线省 **`~−45.5k µm²` (`−25.1%`)**，DRC `0/0`，`CHAR_TCL_MISSES=0`）。
- **64 KiB 2 级 VIPT + 3-block ahead 前端（`rtl/fe-2ahead`，历史基线）**：
  - **77/77 全功能与逐拍周期门禁**：`JOBS=12 bash scripts/fm_gate.sh $PWD/build/core_fm/obj/core_tb $PWD/build/gate_ic64` → `PASS 77 FAIL 0 SKIP 0`，周期对 `scripts/ref_cycles.txt` 0 处不同，`SVA clean (0 assertion failures)`（与 `trace-model-fe-2ahead` 77 条定向/基准参考表逐程序逐拍严格相等）。
  - **Lint 检查**：
    - `python3 harness/tools/svlint.py rtl/frontend/icache/*.sv rtl/frontend/front_top/*.sv rtl/frontend/bpu/*.sv` → 0 errors；
    - `bash scripts/lint.sh rtl/frontend/bpu` → `lint ok (19 files, 1 dirs)`；
    - `bash scripts/lint.sh rtl/frontend/front_top` → `lint ok (3 files, 1 dirs)`；
    - `bash scripts/lint_chip.sh` → `lint_chip: 0 warnings/errors (build/lint_chip.txt)`。
  - **Tier 0-elab & Tier 1 Yosys+PrimeTime PPA 实测（`compute-node`，`clk=0.65ns`）**：详见 §6.1。
- **历史基线门禁（`main` / `exp/llc-plru` / EXP-045）**：当时 `scripts/fm_gate.sh` 67 个程序对当时的参考表（已删除）逐个相等；Linux 检查点窗口 s00–s12（各 400 万周期）13/13 PASS。
- **Linux 大规模窗口**：64 KiB VIPT 分支的 `linux_gate.sh` / `linux_segments_cmp.sh` 与 SPEC06 待在后续合入前补跑。
- **没有模块级的独立随机测试**：旧体系有随机 trace 生成器 + 33 个变异的回放测试（`tests/icache`，真实程序抓到约 25 个、其余 5 个只有随机能抓到：替换指针、写入路、探针重试、同拍接受的响应、`icache_ready` 与 `itlb_flush`），已随 `spec/` 退役，不在仓库里（旧表在本文件的 git 历史里：`git log -- docs/modules/icache.md`）。**待补**：给 `icache_ctl`（含冲刷合并）补一个"RTL 对状态机直译模型"的随机测试，尤其是那五类只有随机才能抓到的行为。

## 9. 参数与开关速查

`ICACHE_WAY_NUM`、`ICACHE_SET_NUM`、`ICACHE_LINE_SIZE`、`ICACHE_WORD_NUM`、`ICACHE_TAG_BITS`、`ITLB_ENTRIES`、`RVC_ENABLE`、`XLEN_BITS`（`ttg_cfg_pkg`）；`IC_TXID_N`、`IC_TXID_W`、状态编码、`IC_REGS_RESET`（`icache_pkg`）；`FDIP_Q`、`FDIP_N`、`FDIP_TX_BASE`（`icache_fdip`）。无开关。

## 10. 变更记录

- 2026-12-28（Wave 10 Hidden Wall H1 `rtl/w10-h-fe`，严格 0 周期纯 RTL 时序切口）：
  1. **`icache_fdip.sv`**：针对 Wave 9 `core_tile` 中晚到达 1-bit `arr_peek_rd_gnt`（`0.43 ns`）串行穿过 Stage 2 两级 8 项去重循环与写选路（`+590 ps` → `1.02 ns` / `-0.4200 ns`）的隐藏墙，从纯 FF 输入（`q_va_q`/`b_miss_va_q`/`fdip_s2_va_q`）一次预比对 `eq_bm_c[0..7]`、`eq_s2_c[0..7]` 与 `bm_eq_s2`，并在 `g=0/1` 内将 `b_miss_en` 与 `s2_en` 去重完全并行展开（以显式 3-bit 模减 `{1'b0, d0} < qn0` 预算 4 路 `(bm_push, s2_push)` 纯 FF 控制次态，零 33-bit 数据通路复制），在根部由 1-bit `arr_peek_rd_gnt` 末级 2:1 选路后驱动单级 3:1 数据选路写入 `q_va_d[0..7]`；
  2. **`icache_arr.sv`**：将 `tag_we[bk]` 改写为直接按 1-bit `we` 选择 `w_index[0] == bk` 与 `fdip_we && !inv_all && (fdip_w_index[0] == bk)`（绕开 `eff_fdip_we → eff_we → eff_w_index` 串行链），缩短 `tw_we → fdip_peek_rd_gnt`。
  - **验证与 4C 12nm DC A/B（`0.667 ns`, `ULVT=0`, `--gate-clock`, `real` SRAM, `CHAR_TCL_MISSES=0`, `--crit-range 0.25`, `0/0/0` DRC）**：Bitwuzla CEC `w10_icache_fdip` `720 ms PROVED_UNSAT`（`fi_w10_icache_fdip` `480 ms FI_CAUGHT_SAT_CEX`）、`s4a_icache_tag_eq` 5/5、`lint.sh` 0 告警、8T `core_tb` `fm_gate` **92/92（0 拍差）** + `act_gate` **174/174**；同口径 DC A/B vs `eee98e6`：`pre_rd → u_fdip/q_va_q` **`-0.3781 → -0.1528 ns (+225.3 ps)`**、`miss_txid → u_fdip/q_va_q` **`-0.3327 → -0.1302 ns (+202.5 ps，较 Wave 9 -0.4200 ns 改善 +290 ps)`**、`u_fdip/clk_gate` **`-0.3690 → -0.1956 ns (+173.4 ps)`**、整块内部 `reg2reg` WNS **`-0.3699 → -0.2855 ns (+84.4 ps)`**、`q_va_q` Top-100 命中 **`57 → 0`**、TNS **`-1,578.43 → -1,280.21 ns (+298.22 ns)`**、违例路径 **`7,458 → 5,567 (-1,891 / -25.4%)`**、Comb Area `11,506.20 → 11,462.34 µm² (-43.86 µm²)`、Total Area `131,823.66 → 131,857.61 µm² (+0.03%)`、DRC `0/0/0`。

- 2026-12-26（S4a 前端损耗根治 `rtl/s4a-fe-fix`，同步 `trace-model` `exp/s4a-fe-fix`）：
  1. **`icache_tag_bank.sv`**：`rd_v_q/rd_row_q` 改为仅在 `!rst_n || inv_all` 清零、`we` 清除 `rd_v_q`、`re` 锁存 `r_row`，而在 `!re && !we && !inv_all`（`ME=0`）时保持 `rd_v_q/rd_row_q` 与 1RW `128×64_wm` SRAM 输出 `Q`；
  2. **`icache_arr.sv` / `icache.sv`**：移除 `dem_cur_rd` 与 `dem_pre_rd` 对 `req_valid_reg` 的无条件阻断（改为仅 `!dem_tag_rdy` 才重读当拍行，打破 `req_valid_r` 导致的 2-拍/块链式自锁，消除 `94.4%` 的 `rdy_miss`）；将 `icache_arr` 端口 `req_valid_reg` 替换为 `ppn_valid`，新增纯 FF `fdip_blk[2] = cur_bk_used | pre_bk_used` 解耦 FDIP/FB 仲裁与 7 位 `dem_tag_rdy` 行号比较（同步缩短 `fdip_peek_rd_gnt -> q_va_q` 关键路径并防止 FDIP 覆写当拍需求 bank），并在 `dem_tag_rdy && !ppn_valid`（L0 ITLB 缺失/PTW）时通过 `hold_bk` 拉低 `bk_re`（`ME=0`）保持已就绪 Tag 输出至次拍（消除 `95%+` 的 `reg_not_rdy` 二次重读气泡，零新增 FF、零面积反弹）。

- 2026-12-26（S4a `rtl/s4a-icache-tag`，`icache` Tag FF → 2×1RW SRAM + F0 预发读 + bank 冲突 defer `fdip_peek`，同步 `trace-model` `exp/s4a-icache-tag`）：
  1. **`icache_tag_bank.sv`**：纯 FF `tag_q[128]`（96b 宽）替换为单口同步 1RW SRAM `ttg_sram_1rw #(.DEPTH(128), .WIDTH(IC_WAYS*IC_TAG_W), .MASK_W(IC_WAYS), .TAG("ICACHE_TAG"))`（12nm 商用工艺映 `2×128×64_wm` 1RW 宏，2 bank 共 4 颗 `9.21k µm²`）；`valid_q[128][4]` 保留轻型 FF 支持 1 拍 `fence.i` 清零；新增 1-bit `rd_v_q` + 7-bit `rd_row_q` 追踪上拍读行号，内嵌 SVA `!(re && we)`；
  2. **`icache_arr.sv` / `icache_idle.sv` / `icache_ctl.sv` / `icache.sv`**：实现 4 级每 bank 1RW 仲裁（Write > Demand Read > FDIP `FB_RD` > FDIP Peek），新增 `pre_rd_valid`/`pre_rd_pc_lo[8:0]`（`next_ifu_pc[13:5]`）输入复用 F0 预发读（0 气泡覆盖稳态流与冷 FTQ/重取指首拍）与 `dem_tag_rdy` 1 拍自愈（同 bank 写后冲突或 L0 ITLB 缺失自动登记入 `r_q` 重读），并将 Data SRAM 路使能直接改由一热 `hit_oh`/`b_hit_oh` 驱动；
  3. **`icache_fdip.sv`**：回填缓冲改 4 态机 `FB_IDLE → FB_RD → FB_CMP → FB_WR`（`FB_RD` 读 Tag SRAM、`FB_CMP` 查重、`FB_WR` 纯 FF 写入，遇 `demand_tw_we` 退回 `FB_RD` 重查防重插）；Stage P0 在弹出 VA 前按 `q_va_q[qh_q][7:0]` 申请空闲 bank 1RW Tag 读口，同 bank 冲突时顺延（defer）1 拍，P1 新增 1-bit `pk_checked_q` 避免二次读 SRAM；
  4. **`front_top.sv` / `front_pkg.sv` / `ftq_pc.sv` / `ftq_ibuf.sv`**：将原未用 6 位 `ifu_next_set_idx` 扩展为 9 位 `ifu_next_pc_lo`（`ie1.pc0_va[12:4]` = `pc0[13:5]`），在 `front_top` 用纯 FF 三选一（`bpu/pc_q`、`ftq2fe.ifu_next_pc_lo`、`ftq2fe.ifu_addr`）驱动 `icache.pre_rd_valid/pre_rd_pc_lo`。
  - 验证结果：详见 §6.2 与 §8（`make cfg` 0 diff、`doc_lint.py` 0 错、`lint.sh` 42 dirs + `lint_chip` + `lint_soc` 0 告警、`tests/s4a_icache_tag_eq` 5/5 PASS 含 100k 随机与 3 组 FI、8T `core_tb` `FM+SVA+ASSERT+XINIT` `fm_gate.sh` **87/87 PASS 0 拍差**；4C 12nm Tier 2c DC 总面积 **`135,713.78 µm²`**，`g_tag_bank[0..1]` `47,447.86 → 11,194.62 µm²` (`−76.4%` vs PA32 / `~−80.3%` vs PA36)，整 `icache` **`−35,983.00 µm²`** / `~−45.5k µm²` (PA36 校准)，TNS `−78.1%`，DRC `0/0`，`CHAR_TCL_MISSES=0`）。

- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`icache_pkg` / `icache` / `icache_ctl` / `icache_arr` / `icache_tag_bank` / `icache_itlb` / `icache_fdip` / `icache_probe` / `icache_swap` 全面参数化至 `PA_BITS = 36`、`ICACHE_TAG_BITS = 24`（`PA[35:12]`，纯 FF `icache_tag_bank` 每组 4×24 = 96b）；`ic_is_uncache` 改为 `ppn[IC_TAG_W-1:18] == '0`、`icache.sv` `f0_b_pa_ok` 改为 `|f0_ppn[IC_TAG_W-1:19]`、`icache_fdip.sv` 改为 `|pk_pa_line[PA_BITS-1:31]`，确保 `PA >= 4 GiB` 指令取指走可缓存路径且不混叠低 1 GiB MMIO。
- 2026-12-18（Wave 3A `icache` >1.0 GHz 三面时序墙根治 W1 / W11 / W12，`rtl/w3a-icache-timing`，同步 `trace-model` `icache_module.cpp` / `icache_top.h` / `icache_top.cpp`）：
  1. **W11（`icache_ctl.sv`，`0-cycle`）**：移除 `idle_enter_swap` 与 `invalidate`（`u_k1`）对 `mem_resp_ready` 的组合依赖（`u_k1_a/u_k1_b` 接 `mem_resp_valid=0`，`mem_resp_ready = drop_resp || (!kill1 && !is_idle && swap_mem_resp_ready)` 纯寄存器驱动，附 SVA 证明 `is_idle && !kill1 && invalidate |-> k1_b_mrr == k1_a_mrr`），彻底切断 FTQ → `icache_arr/hit` → `mem_resp_ready → l2_cache` 组合链；
  2. **W1（`icache_ctl.sv` / `icache_kill.sv` / `icache.sv`）**：取消 `icache_kill` 的死探针发射（`ctl_dc_req_valid = !invalidate && !kill1 && n_dc_v`，`demand_dc_busy` 纯寄存器化；同时清理 `icache_kill.sv` 遗留的 `&& !accepted_now` 滞后补丁，使 `r_n.ifu_ready = (r_n.state == IC_IDLE)` 严格对齐 `icache_module.cpp`），并在 `icache.sv` 对 `dc_req_valid/dc_req_addr` 增加 1 拍输出寄存器 `dc_req_v_q/dc_req_addr_q` 与 1-bit `dc_chan_busy_q/dc_orphan` 孤儿探针防混叠护栏（附 SVA `!(dc_req_v_q && dc_req_v_d)` 与 `!(dc_chan_busy_q && dc_req_v_d)`，防止被取消的 demand 探针迟到 `dc_resp_miss` 错配给后续 FDIP 探针造成脏行失一致），彻底斩断 `invalidate` 与 `u_fdip` 到 `mem_route → dcache` 的跨模块路径；
  3. **W12（`icache_fdip.sv`）**：在 `pk_*_q`（L0 ITLB 翻译）与 DCache 探针发射之间插入 1 拍 Tag 预过滤寄存器 `pk_chk_*_q`（`pk_chk_pa_d/pk_chk_idx_d` 无条件前递，使 `arr_peek_hit` 仅扇出 1-bit `pk_chk_v_d`），`arr_peek_index/tag` 纯由 `pk_idx_q/pk_pa_q[31:12]` 驱动，移除探针完成侧重复 `!arr_peek_hit`（回填侧 `icache_arr` `!ff_hit_any` 已护栏），且 Stage P0 队列弹出仅看纯 FF `(!pk_v_q || !pk_chk_v_q)`（在保持 1 行/拍命中流式扫描的同时彻底切断 `u_fdip/probe_v_q → u_arr → {u_fdip/q_va_q, dc_req_*}` 55 级组合环）。
- 2026-12-06（EXP-088 Wave 9，`exp/timing-w9`，同步 `trace-model` `icache_top.cpp`）：`icache_itlb.sv` 将 FDIP 只读 `peek_fdip_*` 改为直接查 8 项 L0 ITLB（裸机/M-mode 维持直通恒等映射），`u_core` 参数缩为 **`NPEEK=0`**，彻底删除 64-entry L1 ITLB peek CAM 与 64:1×70b mux。12nm 商用工艺 1.5 GHz (`dc-ultra-fast`, `real`) `front_top` 原 Top 10 `u_fdip/qh_q → u_itlb/u_pk_lookup` 100% 清除，CPL `1.39 → 1.34 ns`（−50 ps）、TNS `−62.3k → −60.7k`、面积净省 `2,831 µm²`；SPEC06 386 点仅 `−0.01%` IPC。
- 2026-12-04（Wave 6，`rtl/timing-w6`，同步 `trace-model` `icache_top.cpp`）：① `icache_itlb.sv` 新增 **8 项 PLRU L0 ITLB**（`L0_ENTRIES = 8`）：Sv39 启用时（`satp[63:60]==8 && priv!=3`）先查 8 项小表（命中 0 额外周期返回 `ppn_valid/ppn`），L0 缺失时当拍查 64 项 L1 `tlb_mmu_core` 并返回 `ppn_valid=0`（自然停顿 1 拍），L1 命中则在时钟沿按 PLRU 回填 L0（L1 故障则打入 1 项 `l0_fault_v_q` 下拍返回）；`itlb_flush` 或 `(satp, privilege)` 变化时清空 L0，裸机/M-mode 直接旁路；彻底切断 64 项 L1 ITLB CAM 到 `icache_arr` Tag 比较与 `icache_ctl` FSM 的组合长链；② `icache_ctl.sv` 拆分并行 `u_k1_a`/`u_k1_b`。SPEC06 386 点实测代价仅 `−0.06%` IPC（相比固定 3 级流水 `−1.02%` 收回 94%）。
- 2026-11-30（EXP-075 前端 `fe_mega` 时序优化）：① `icache_itlb.sv` 增加单顶项 L0 ITLB（上次翻译页快表）并对 PTW 响应打一拍寄存，缩短 F0 翻译路径；② `icache_fdip.sv` / `icache.sv` 拆平 FDIP 队列更新与回填控制；③ `icache_ctl.sv` 在 `invalidate && is_idle` 时抑制无效 demand DCache probe（同步 `trace-model` `icache_top.cpp` / `icache_top.h`）。验证：`lint_chip` 0、`fm_gate` 77/77（0 周期差）、Linux 26/26 窗 PT/UP 全等。
- 2026-11-29 清理 F：`icache_resp` 改出半字：`fetch_group[16]`（32 位，前端只用低半和末槽高半）→ `fetch_half[16]` + `fetch_up16`，删 `upper_ok`（两个实例都没读）和 `RVC_ENABLE = 0` 的按字分支；B 块的 `u_resp_b` 删除（`fetch_pc / inst_valid / page_fault_inst / upper_ok` 没人读，基址恒为行首），`b_fetch_group` → `b_half`（`lo_rdata` 的半字）；`ic_f1_t.b_addr`（64 位，唯一读者 `u_resp_b`）删除；`b_actual_n` 5 → 4 位（周期不变）。
- 2026-11-29 清理 E：改名，“pair”只剩同页跨行 B 块一种含义，统一叫 straddle / B：`b_is_pair` → `b_is_straddle`（`icache`、`icache_pkg` 的 F1 寄存器字段）、`icache_fdip` 入口 `pair_miss_en / pair_miss_va` → `b_miss_en / b_miss_va`（内部 `lva_pm` → `lva_bm`）；IFU 请求连线 `fa_rd_valid / fa_rd_address` → `ifu_rd_valid / ifu_rd_address`；`icache_resp.sv` 头注释断行修正（只改名字，周期不变）。
- 2026-11-29 清理 C：删 EXP-051 2-taken 双块残留（EXP-070 起不再产生）：删 `b_addr` 输出（唯一读者 `inst_fifo_entry_t.base_b` 只供恒 0 的 `pair_disc`）；`f1_q.b_addr` 仍驱动 B 口响应 `u_resp_b`；跨行 B 块读取本身（`b_is_pair` / `b_a_len` 等）是现行功能，不动（周期不变）。
- 2026-11-28 清理：删 `icache.sv` / `icache_fdip.sv` / `icache_kill.sv` 里不起作用的 `UNUSEDSIGNAL` 豁免（`unused_*` 汇点本就不报）；第 0 节提到的 `front_fifo.next_rdata` 已随 `front_fifo` 删除（周期不变）。
- 2026-11-28（`rtl/fe-2ahead`，文档核对）：补 `icache_fdip.sv` 与 B 块 / FDIP 端口、文件行数、`ic_regs_t` 136 位、`repl_q` 256 × 8、组索引 `[13:6]`、SRAM 复位清零；删掉已不存在的 `FE_RFAST` 位 2、`FE_PAIR` / `ICacheCompactKernel.h` 的说法；门禁改为对 `scripts/ref_cycles.txt`。
- 本轮（`rtl/fe-2ahead`）：升级为 **64 KiB（`256 sets × 4 ways × 64B`）Lo-32B / Hi-32B 2 级串联 Tag-then-Data (`F0→F1`) VIPT ICache**：
  - 配置与生成：`trace-model-fe-2ahead/include/config.h` 改为 `ICACHE_WAY_NUM=4`、`ICACHE_INDEX_BITS=8`、`ICACHE_SET_NUM=256`、`ICACHE_TAG_BITS=20`，F0 → F1 两级流水是模型唯一实现（原 `FE_ICACHE_PIPE` 开关 2026-11-28 删除）；`gen_cfg.sh` 重生成 `ttg_cfg_pkg.sv`；`ttg_sram_1rw.sv` 新增 `DEPTH == 1024`（28nm `1024×32` 1RW SRAM）硬宏映射。
  - RTL 实现：`icache_pkg.sv`、`icache_probe.sv`、`icache_idle.sv`、`icache_ctl.sv`、`icache_fdip.sv`、`icache_arr.sv`、`icache.sv` 及 `front_fetch_buf.sv` / `front_top.sv` 改为 strict 1RW Lo/Hi 两级取指流水与 1 项 FDIP fill buffer（`fb_v`），消除组合环（`OPT-150`）与 `4×` 拼宏面积开销。
  - 验证结果：`fm_gate` 77/77 PASS（0 diffs, SVA clean）；`lint_chip` 0 告警；`compute-node` Tier 1 `icache` 面积 `490,495.9`（`-71.4%` vs `main` 32K Tier 2a），`WNS -1.24ns`（`0.529 GHz`）；`front_top` 面积 `2,682,267.5`（`-38.7%` vs `main`），`WNS -1.82ns`（`0.405 GHz`，`+33.2%` vs `main`），关键路径已由 `u_icache` 退至 BPU `u_ftb1.u_wrb -> bk_addr[9]`。
- 2026-12-14（`rtl/l1d-vipt-rtl`，64 KiB VIPT L1D 方案 B；历史记录，`mem_top.sv` 后于 2026-12-15 迁入 `core_tile.sv`）：`icache_pkg.sv`（`ic_regs_t` 新增 1-bit `stale_reissue`）、`icache_swap.sv`、`icache_ctl.sv`、`icache.sv`、`front_top.sv` 及当时的 `mem_top.sv` 新增 `dc_resp_l2_stale`（经 1 拍寄存后送入 `icache`）。当 `mem_route` 在 4-Color 探测期间窥探到指令行脏驱逐并等 WB 排空后置 `dc_resp_l2_stale=1` 时，`icache_swap` 在 `IC_SWAP_REQ`/`IC_SWAP_WAIT`/`IC_WAIT_DC` 取消或丢弃过期并行 L2 回填、退回 `IC_IDLE`（保留 `req_valid_r=1`，`IC_CANCEL_WAIT` 期间设 `stale_reissue=1` 阻止提前置 `req_ready`），待 WB 完成后重新向 L2 发起干净取指。
- 2026-11-21（`rtl/fe-2fetch-2taken`，EXP-051 里程碑 B）：`icache_arr` 升级 4-Bank 1R1W 支持同拍双块取指（`fetch_second`）；`icache_itlb` 启用 `tlb_mmu_core` `NPEEK=2` 只读 CAM 翻译口；新增 `icache_fdip.sv`（S2 确认 2-slot 实 AXI FDIP，txid `8..9`，8 项 VA 队列，1-pop/cycle，`issued` 保护 + `resp_popped_q` 抑制 1 拍回声 + 周期初 L1D/WB 脏行窥探）；修复 `IC_CANCEL_WAIT` 盲置 `mem_resp_ready`。Yosys 综合 `icache` 916,659 单元 / 106 层（路径起于 `u_ctl.r_q[136] -> mmu_req_vtag[4]`）；通过 `lint_chip` 0、`fm_gate` 68/68（含 `directed/fe_2taken_fdip.bin` 与 `fence-i-self-modify`）与 Linux 27 窗检查点对齐。
- 2026-11-19（`exp/llc-plru`，EXP-045）：替换从"全局轮转指针"改为每组 SRRIP（`icache_arr` 加 `repl_q` 与命中 / 回填更新，`icache_swap` 按 RRPV 选路）。29 个 SPEC06 高权重点几何平均 +0.42%（gobmk +3.2%）。

- 2026-11-17/18（exp/agu-share）：`16de223`（EXP-TLBPORTS 第 3 步）顺带改了 `icache_itlb.sv`（`tlb_mmu_core` 例化去掉 `LD_LANES` 参数、加 `req_is_store` 接常 0，是 DTLB 多端口化的接口随动，ITLB 行为不变）；I-Cache 本身没有改。
- 更早：见 git 历史（含 2026-11-14/15 的 RVC：半字窗口、`fetch_upper_ok`、C910 风格携带，`e784f05` 等）。
