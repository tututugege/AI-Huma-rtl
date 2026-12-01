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

## 3. 1RW SRAM 互斥与两拍脏驱逐

- **Tag/Meta 1RW 互斥**：S0 仅在 `!s2_stalled && !tag_we` 时发起 Tag 读；S2 写 Tag/Meta 时若 `s1_set == s2_set` 则旁路写入 S1 捕获寄存器。仿真 SVA 断言 `!(tag_re && tag_we)`。
- **Data 1RW 互斥与脏驱逐两拍化**：
  - 读命中：S2 发起 1 路 `data_re`，下拍读出 512b 行并进入 `data_pipe` 剩余 2 拍；
  - 写命中 / 干净受害者替换：S2 单拍 `data_we`；
  - 脏受害者替换（`CACHE_WR` / `REFILL` 缺失）：第 1 拍（S2）发起 `data_re` 读出脏受害者行并置 `ev_pend_q`；第 2 拍从 Data SRAM Q 锁存 512b 受害者数据进 VQD，同时由 `ev_pend_q` 发起 `data_we` 写入新行并置 `data_port_used = 1` 阻塞 S2 访存 1 拍。仿真 SVA 对每路 Data SRAM 断言 `!(data_re && data_we)`。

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
