---
module: l2_cache
area: memsys
rtl: rtl/memsys/l2_cache
model: trace-model axi-interconnect-kit/axi_interconnect/AXI_L2.cpp、include/AXI_L2.h（类 `AXI_L2`）
status: Phase 2/3 已验证（lint 0/0，fm_gate 77/77 全通过 0 周期差 0 SVA，soc_gate 11/11，rv64gc Linux 26/26 窗 104M 拍 PT/UP 逐拍全等、0 FM 错误）
depth: Tier 1 28nm 真 1RW 2.727 mm²/bank / WNS −2.97 ns（l2_bank 256 KiB 单 bank 67 颗真 1RW 宏：3 Tag + 64 Data 512×72，Macro 1.017 mm²，Logic+FF 1.710 mm²，21,280 FFs，TNS −43,404；2026-12-01 compute-node，clk=0.50ns，PT_LINK_STATUS=1）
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
3. **内置 L2 预取器**：BOP（26 偏移，256 项 RR 表）+ Bingo 4KB 空间预取器（复用 `axi_llc_bingo` 架构，仅由 `MASTER_DCACHE_R` 触发，BOP 严格优先于 Bingo）。
4. **下游双通道**：256-bit AXI4 主口（连 L3 或 SimDDR，AR 优先级 PTW > Demand/Bypass > Prefetch，AW+W 轮询各 bank VQD）+ 独立 MMIO 旁路通道（匹配 `kAxiMmioRanges`）。

## 2. 配置

| 项 | 值 | 来源 / 说明 |
| --- | --- | --- |
| 容量 / 相联度 / 行宽 | 1 MiB / 8 way / 64 B | `BANKS=4`, `SETS=512`, `WAYS=8`（`l2_pkg.sv`） |
| 地址划分 | `bank = addr[7:6]`、`set = addr[16:8]`（9b）、`tag = addr[31:17]`（15b） | 零填充匹配 512×72 宏 |
| Tag+Meta SRAM（每 bank） | `ttg_sram_1rw(512, 168, MASK_W=1, INIT_SWEEP=1)` | 每路 21b `{v,d,pf,pf_bingo,tag[14:0],rrpv[1:0]}`，3 × `512×72` 1RW 宏 |
| Data SRAM（每 bank） | 8 路 × `ttg_sram_1rw(512, 512, MASK_W=1, INIT_SWEEP=0)` | 串行 Tag→Data 仅选通命中/目标 1 路 |
| MSHR / VQD（每 bank） | 6 MSHR（`ptw_res=1`, `pf_res=2`, `pf_max_inflight=2`）/ 4 VQD | 全局 24 MSHR / 16 VQD |
| 队列深度（每 bank） | `ptw_q=8`, `rd_q=8`, `wr_q=4`, `pf_q=8`, `r_out_q=16` | 固定硬件循环队列 |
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
- **S0 寄存态并行仲裁与跨模块解耦**：
  - S0 仅读寄存态（`mshr_q` / `vqd_q` / `rout_cnt_q` / `s1_q` / `s2_q` / `dp*_q` / 队列），含 `evict_set_haz_q` 封闭同组跨 tag 脏驱逐 VQD 冒险，5 路候选（Refill > Wr > PTW > Rd > PF）并行评估 + 扁平 5:1 优先级选通；`BYPASS_RD` `MS_WAIT_REFILL` 走 S0→S1→S2（`tag_re = 0`）使 Step 4 零写 `r_out_q`；`stale_drop && MS_WAIT_REFILL` 由独立 FF 规则释放；`r_out_q` 改为 16 项环形缓冲 + 单级并行 waiter 写入。
  - `l2_bank` 向 `l2_cache` 导出寄存队列计数（`*_cnt_q`）与寄存态下游 AR/AW 请求（`mshr_q` / `vqd_q` 剔除当前在途槽），彻底切断 `l2_bank ↔ l2_cache` 跨模块组合环。

## 4. 结构

```
l2_cache (顶层：4R/2W Moore 入口/出口、ICache HoL 避免、下游 DDR AXI4 主口、MMIO 旁路、BOP+Bingo)
  ├ l2_bank [0..3] (独立 256 KiB 真 1RW 银行：ptw_q/rd_q/wr_q/pf_q/r_out_q、S0 信用仲裁、S1/S2、data_pipe、6 MSHR、4 VQD、SRRIP、1RW SRAMs)
  ├ l2_bop         (26 偏移 BOP 学习器 + 256 项 RR 表 + 8 项 bop_q)
  └ l2_bingo       (Bingo 4KB 空间预取器：AGT/FT/PHT + 节流 + 16 项 bingo_q)
```

## 5. 验证结果（2026-12-01）

- `scripts/lint.sh rtl/memsys/l2_cache`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh`：**0 告警 / 0 错误 / 0 UNOPTFLAT**；
- `SOC_FM=1 SOC_ASSERT=1` `fm_gate.sh`：**77/77 PASS**，0 FM 错误，0 SVA 断言失败，77/77 与 `trace-model-l2l3` 逐程序 **0 周期偏差**；
- `soc_gate.sh`（`chip_top` 真实 AXI4 + 外设，DDR64 + DDR128，`--assert`）：**11/11 PASS**；
- `eda` 集群 Linux 26 窗对齐（每窗 400 万拍，共 1.04 亿拍 / 1.42 亿条指令）：**26/26 PASS**，0 FM mismatches，PT/UP 指纹全等；
- TSMC 28nm + PrimeTime Tier 1 PPA（`l2_bank`，`mode=real`，`clk=0.50ns`）：67 颗真 1RW 宏，`2.727 mm²`，`PT_LINK_STATUS=1`。

## 6. 变更记录

- 2026-12-04（EXP-084 核心时序收敛 Wave 5，0 周期变化）：`l2_bank` 复用 Wave 4 `l3_slice` 方案——`tag_pipe_t` 随路携带 `ref_wcnt`/`ref_need_vqd`（切断 `s1_q/s2_q → mshr_q[psl]` 查表）、新增寄存态 `dp_rout_cnt_q`（带 SVA）、并将 `wr_q`/`ptw_q`/`rd_q`/`pf_q` 4 条队列全部改为零移位环形缓冲（`head_q`/`tail_q`/`valid_q` 位图）。SMIC 12nm 1.5 GHz（`0.667 ns`, `dc-ultra-fast`, `real` 17 宏 + 2-cycle MCP）DC：`l2_bank` WNS **`−0.16 → −0.14 ns`**（CPL `0.76 → 0.75 ns`, TNS **`−1,405 → −944` (−33%)**, `423.5k µm²`）。
