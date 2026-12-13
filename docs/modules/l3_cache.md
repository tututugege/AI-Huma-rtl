---
module: l3_cache
area: memsys
rtl: rtl/memsys/l3_cache
model: trace-model axi-interconnect-kit/axi_interconnect/AXI_L3.cpp、include/AXI_L3.h（类 `AXI_L3`）
status: Phase 3 已验证（`EXP-083 main`，lint 0/0，`SOC_FM=1 SOC_SVA=1` `fm_gate` 78/78 0 周期差 0 SVA，`soc_gate` 8/8）
depth: SMIC 12nm 真实 DC（`real` 33 宏 + `set_multicycle_path 2`，`dc-ultra-fast`, `0.50ns`）：`l3_slice` 总面积 `3,408.9k µm²`，**逻辑级数 5 级，WNS `−0.37 ns`（2-cycle MCP `1.37/2 = 0.685 ns` → ~1.46–1.53 GHz，较 EXP-081 ~860 MHz +70%）**；`dreq_q` + `dp_rout_cnt_q` + `ref_wcnt` + `wr_q` 环形缓冲彻底消除全部单周期控制瓶颈，前十全回归物理 SRAM 宏输出
---

# l3_cache 设计文档

## 1. 职责

16 MiB 16 路组相联 4-slice 共享 L3（LLC）缓存（EXP-076），串接在私有 L2（`l2_cache`）与片外 DDR（`SimDDR` / SoC AXI4 主口）之间：

1. **上游 256-bit AXI4 从口（面向 `l2_cache`）**：严格 Moore 输出（`up_ar_q[8]`、`up_aw_q[8]`、`up_w_q[16]`、`up_r_q[16]`、`up_b_q[16]`），全行可缓存写回进 slice `wr_q` 时立即发 posted B 响应，同线读写按序防 RAW 冒险。
2. **4-slice 可逆 XOR 哈希交织**：`slice = addr[7:6] ^ set[7:6]`（使用 `set` 内部位，零额外 Tag 位，可逆重建受害者写回物理地址），消除大步长跨页访问的热点冲突。
3. **每 slice 4 MiB 真 6T 1RW 串行 Tag→Data 流水线**：4096 set × 16 way × 64B，Tag/Meta 与 Data 全部使用真 6T 1RW SRAM（`ttg_sram_1rw`，零伪 1R1W），`tag_lat = 3`（S0→S1→S2→S3 可停顿三级 Tag 流水）、`data_lat = 4`、`resp_extra_lat = 0`（4 级返回流水线 `dp0_q → dp1_q → dp2_q → dp3_q`，移除原 11 级 `dp_q[4..14]` 520b 假移位链，4 slice 共省 22,880 FFs）、SRRIP 替换、NINE 包容关系、8 MSHR + 8 VQD / slice（全局 32 MSHR / 32 VQD）。
4. **内置 32 项双向 Stream 预取器（`l3_stream_pf`）**：5-bit 树形 PLRU（31-bit 状态）、双向检测（`dir ∈ {-1, 0, +1}`）、三级置信度（目标提前量 4/8/16 行，`degree = 4`，`max_dist = 16`）、每拍最多 1 次训练（按 slice 0..3 Step 3 > Step 4 优先级折叠）+ 每拍最多派发 1 条预取候选至目标 slice `pf_q`。
5. **下游 256-bit AXI4 主口（面向 DDR）**：AR 优先级 Demand/Bypass > Prefetch（跨 slice 轮询），AW+W 跨 slice 轮询各 slice VQD，单拍 bypass 自动 32B 对齐。

## 2. 配置

| 项 | 值 | 来源 / 说明 |
| --- | --- | --- |
| 容量 / 相联度 / 行宽 | 16 MiB / 16 way / 64 B | `SLICES=4`, `SETS=4096`, `WAYS=16`（`l3_pkg.sv`） |
| 地址划分 | `set = addr[19:8]`（12b）、`slice = addr[7:6] ^ set[7:6]`（2b）、`tag = addr[31:20]`（12b） | 零额外 Tag 位，可逆重构物理地址 |
| Tag+Meta SRAM（每 slice） | `ttg_sram_1rw(4096, 272, MASK_W=1, INIT_SWEEP=1)` | 每路 17b `{v, d, pf, tag[11:0], rrpv[1:0]}`，共 272b；由 `SRAM_SWEEP_CYCLES=4100` 完成复位清零 |
| Data SRAM（每 slice） | 16 路 × `ttg_sram_1rw(4096, 512, MASK_W=64, INIT_SWEEP=0)` | 串行 Tag→Data 仅选通命中/目标 1 路（保留 `MASK_W=64` 以 0 周期对齐 `AXI_L3` `BYPASS_WR` 命中单拍字节合并） |
| MSHR / VQD（每 slice） | 8 MSHR（`pf_res=2`, `pf_max_inflight=4`, `max_waiters=4`）/ 8 VQD | 全局 32 MSHR / 32 VQD |
| 队列深度（每 slice） | `rd_q=8`, `wr_q=8`, `pf_q=8`, `r_out_q=16` | 固定硬件循环队列 |
| 延迟参数 | `tag_lat = 3`（S0→S1→S2→S3），`ret_lat = data_lat(4) + resp_extra_lat(0) = 4` | 对齐 `AXI_L3Config` |
| 下游 AXI4 ID 编码 | `ARID/RID = {slice[1:0], 1'b0, mshr_slot[2:0]}`；`AWID/BID = {slice[1:0], 1'b0, vqd_slot[2:0]}` | 6-bit 宽（与 `(s << 4) | slot` 一一对应） |

## 3. 1RW SRAM 互斥、Tag/Data 双两拍多周期读与解耦控制流水（Wave 1c）

- **Tag/Meta 1RW `tag_wr_q` + 2 拍多周期读（`tag_lat = 3`，零额外延迟）**：
  - S0 发起 `tag_re` 时置 `tag_rd_hold_q = 1`，次拍 `u_tag_sram` 保持 `en = 0`（阻塞 S0 与 `tag_wr_q` 下刷 1 拍），令 32 颗 `512×72` 宏输出与 8:1 内部 bank mux 享有 **2 个完整周期** 稳定；`s1_q → s2_q` 不采样 `tag_rdata`，在 `s2_q → s3_q` 边沿捕获并合入 `tag_wr_q` 同组前递。
  - S3 写 Tag/Meta 打入 1 项 `tag_wr_q`，在 `tag_wr_v_q && !tag_rd_hold_q` 时由纯 FF 写入 `u_tag_sram`。仿真 SVA 断言 `!(tag_re && tag_we)` 与 `prev_tag_re_q |-> !(tag_re || tag_we)`。
- **Data 1RW 1 拍请求寄存 `dreq_q` + 2 拍多周期读（`EXP-082 Wave 3`，`ret_lat = 15`，零额外读延迟）与非停顿脏驱逐捕获**：
  - `l3_slice` 在 S3 与 16 路 `g_data_way[*].u_data_ram`（32 颗实宏）之间插入 1 拍纯 FF 请求寄存器（`dreq_re_q` / `dreq_we_q` / `dreq_way_q` / `dreq_addr_q` / `dreq_wdata_q` / `dreq_wmask_q`），彻底切断 `s3_q → 32-macro Data SRAM ADR/EN/WE/D/WEM` 组合扇出；其中 `dreq_way_q` / `dreq_addr_q`（16b）由 `if (data_re || data_we)` 写使能门控、`dreq_wdata_q` / `dreq_wmask_q`（576b）由 `if (data_we)` 写使能门控，消除空闲拍与读拍 592 FFs 反复翻转。
  - 读命中：从既有 15 级 `dp_q[2..14]` 吸收 1 拍为 `dp0_q → dp1_q → dp2_q → dp_q[3..14]`（**0 额外读延迟，仍为 15 拍**），保持 2 拍多周期读 SVA（`prev_dreq_re_q |-> !(dreq_re_q || dreq_we_q)`）。
  - 脏受害者替换：仍为 2 拍 S3 停顿（`EV_WAIT_RD → EV_DO_WR`），新增非停顿 `ev_cap_v_q` / `ev_cap_way_q` / `ev_cap_vqd_slot_q` 晚 1 拍锁存受害者 512b 数据进 VQD 并置 `L3_VQ_WAIT_AW`（对齐 `AXI_L3.cpp`）。
  - 纯 FF 停顿：`s3_stalled = (s3_q.kind != L3_OP_NONE) && (data_rd_hold_q || (ev_st_q != EV_IDLE) || (tag_wr_v_q && tag_rd_hold_q))`。仿真 SVA 断言 `!(dreq_re_q && dreq_we_q)` 与 `prev_dreq_re_q |-> !(dreq_re_q || dreq_we_q)`。
- **S0 寄存态并行仲裁、`l3_stream_pf` 并行化与跨模块解耦**：
  - `l3_slice`：S0 仅读寄存态（含 `evict_set_haz_q` 查 `s1_q/s2_q/s3_q`），4 路候选（Refill > Wr > Rd > PF）并行评估 + 扁平 4:1 选通；`BYPASS_RD` `L3_MS_WAIT_REFILL` 走 S0→S1→S2→S3（`tag_re = 0`）；`r_out_q` 改为 16 项环形缓冲 + 并行 waiter 写入；导出寄存队列计数，并在 slice 内部完成下游 AR/AW 候选预选（单 slice 仅上报 1 路最高优先级 AR 候选 `ar_cand_*` 与 1 路最低槽 AW 候选 `aw_cand_*`，39b+38b）、按 `dn_b_slot` 预选 B 通道旁路元数据（`dn_b_is_byp`/`dn_b_up_id`，7b），以及按 `{dn_w_slot, dn_w_beat}` 预选下游 256b 写数据与 32b 掩码（`dn_w_data`/`dn_w_strb`，288b），将跨 slice VQD 数据总线从 `18,432b` 压减至 `1,152b`（`-93.75%`）、下游 AR/AW/B/VQD 总输出从 `20,928b` 压减至 `1,488b`（`-92.89%`）。
  - **同构硬核化（Step-and-Repeat Hard Macro 友好）**：`l3_slice` 移除编译期参数 `SLICE_ID`，改为 2-bit 输入引脚 `slice_id_i`（由 `l3_cache` 分别接常量 `2'd0..2'd3`），4 颗 4 MiB slice 物理网表 100% 同构，P&R 仅需硬化 1 颗 slice 抽 ILM 实例化 4 次。
  - `l3_stream_pf`：训练输入打 1 拍寄存（`trn_*_q`），Step A（`pop_candidate`）与 Step B（`train`）并行只读 `ent_q`（消除 `ent_p` 串联）；每项预存 `next_line_q`/`ahead_q`/`next_ok_q` 消除 Step A 32×28b 减法器，Step B 采用共享 `hi ± 1` + 6-bit 低位减法替代 32×28b 减法器，双 `ttg_first_set(32)` 替代 `<< emit_rr_q` 移位器。

## 4. 结构

```
l3_cache (顶层：256b AXI4 从口/主口、up/dn 队列与仲裁、l3_stream_pf 折叠调度)
  ├ l3_slice [0..3] (独立 4 MiB 真 1RW slice：rd_q/wr_q/pf_q/r_out_q、S0 信用仲裁、S1/S2/S3、15 级 data_pipe、8 MSHR、8 VQD、SRRIP、1RW SRAMs)
  └ l3_stream_pf    (32 项 5-bit 树形 PLRU 双向 Stream 预取器，每拍至多 1 训练 + 1 派发)
```

## 5. 验证结果（2026-12-01）

- `scripts/lint.sh rtl/memsys/l3_cache rtl/memsys/axi_subsys`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh`：**0 告警 / 0 错误 / 0 UNOPTFLAT**；
- 核查 `dcache` / `l2_cache` / `l3_cache` 全部采用真 6T 1RW SRAM（**0 个 `ttg_sram_1r1w`**）；
- `SOC_FM=1 SOC_ASSERT=1` `fm_gate.sh`：**77/77 PASS**，0 FM 错误，0 SVA 断言失败，77/77 与 `trace-model-l2l3`（`CACHE_HIER=1 L3_REPL=srrip L3_PF=1 DCACHE_WORD_BANK=1 DCACHE_1RW=1 DCACHE_SWB=8`）逐程序 **0 周期偏差**；
- `soc_gate.sh`（`chip_top` 真实 AXI4 + 外设，DDR64 + DDR128，`--assert`）：**11/11 PASS**；
- `eda` 集群 Linux 26 窗对齐（每窗 400 万拍，共 1.04 亿拍 / 1.42 亿条指令）：**26/26 PASS**，0 FM mismatches，PT/UP 指纹全等；
- TSMC 28nm + PrimeTime Tier 1 PPA（`clk=0.50ns`）：`l3_slice`（4 MiB）1,056 颗真 1RW 宏、`17.583 mm²`、`PT_LINK_STATUS=1`；`l3_stream_pf`（重构优化后降 78%）`0.064 mm²`、`PT_LINK_STATUS=1`。
