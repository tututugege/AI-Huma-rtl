---
module: l3_cache
area: memsys
rtl: rtl/memsys/l3_cache
model: trace-model axi-interconnect-kit/axi_interconnect/AXI_L3.cpp、include/AXI_L3.h（类 `AXI_L3`）
status: Bundle A `d076033` + L3 Wave-2 已验证（`F13` `l3_stream_pf` 去 `next_line` 省 832 FF；`lint` 0/0，`memsys_pf_w1_eq` 200k + FI，`l3_wave2_eq` PASS，`fm_gate` 78/78 0 周期差 0 SVA，`soc_gate` 10/10，Linux 26/26 窗 PT/UP 逐拍全等）
depth: 12nm 商用工艺 真实 DC（单实例 `l3_slice` 33 宏 + `set_multicycle_path 2`，4 slice 共 132 宏）：4 象限 4:1 Data 读回流水 + `MASK_W=1` 砍 8,192 根 WEM 线/slice + 32 宏/slice `.LS` 轻睡眠 + 顶层 1 拍 Reg-Slice；`l3_stream_pf`（4C, `1.00 ns`, `ULVT=0`）WNS `0.00 ns`（MET）/ Area `4,893.90 µm²`（`−27.5%`）/ Seq `1,479`（`−832` FF）/ `0/0` DRC
---

# l3_cache 设计文档

## 1. 职责

16 MiB 16 路组相联 4-slice 共享 L3（LLC）缓存（EXP-076），串接在私有 L2（`l2_cache`）与片外 DDR（`SimDDR` / SoC AXI4 主口）之间：

1. **上游 256-bit AXI4 从口（面向 `l2_cache`）**：严格 Moore 输出（`up_ar_q[8]`、`up_aw_q[8]`、`up_w_q[16]`、`up_r_q[16]`、`up_b_q[16]`），取消 `up_ar`/`up_aw`/`up_w` 空队组合旁路（前向 1 拍 Register Slice）并在每 slice 出口增设 1 项满吞吐 `rout_reg_q`（反向 1 拍 Register Slice），彻底切断 `l3_cache ↔ 4×l3_slice` 跨毫米组合长线；全行可缓存写回进 slice `wr_q` 时立即发 posted B 响应，同线读写按序防 RAW 冒险。
2. **4-slice 可逆 XOR 哈希交织**：`slice = addr[7:6] ^ set[7:6]`（使用 `set` 内部位，零额外 Tag 位，可逆重建受害者写回物理地址），消除大步长跨页访问的热点冲突。
3. **每 slice 4 MiB 真 6T 1RW 串行 Tag→Data 流水线（L3 Wave-2 真实物理流水）**：4096 set × 16 way × 64B，Tag/Meta 与 Data 全部使用真 6T 1RW SRAM（`ttg_sram_1rw`，零伪 1R1W），`tag_lat = 3`（S0→S1→S2→S3 可停顿三级 Tag 流水）、`data_lat = 5`、`resp_extra_lat = 0`（5 级返回流水线 `dp0_q → dp1_q → dp2_q → dp3_meta_q/dp3_qdata_q[0..3] → dp4_q`，4 象限局部 4:1 Data 读回将跨宏读线由 8,192b 压降至 2,048b）、SRRIP 替换、NINE 包容关系、8 MSHR + 8 VQD / slice（全局 32 MSHR / 32 VQD）。Data 宏采用 `MASK_W = 1`（消除 8,192 根 WEM 线，极罕见 `BYPASS_WR` 命中走 Clean 无效化 + Dirty 4 拍 RMW）、热行读命中跳过冗余 Tag 回写（`rrpv == 0 && pf == 0`）、以及 ≥64 拍空闲滞回 `.LS` Light Sleep 控制（请求到达当拍即拉低 `LS=0`，被 5 拍 Tag→`dreq_q` 天然隐藏，0 周期唤醒代价）。
4. **内置 32 项双向 Stream 预取器（`l3_stream_pf`，`Wave 1B P0-4` 两级 Step B 流水）**：5-bit 树形 PLRU（31-bit 状态）、双向检测（`dir ∈ {-1, 0, +1}`）、三级置信度（目标提前量 4/8/16 行，`degree = 4`，`max_dist = 16`）、每拍最多 1 次训练（按 slice 0..3 Step 3 > Step 4 优先级折叠）+ 每拍最多派发 1 条预取候选至目标 slice `pf_q`。Step B 在 1 拍训练输入寄存（`trn_*_q`）之后拆分为 **S1（32 项窄差值 CAM 查表 + S1→S2 冒险门控）→ S2（`ent_q` / `plru_q` 更新 + S2 侧受害者选路）** 两级流水，彻底斩断单拍 `CAM → first_set → 算术更新 → 32 项写回` 55 级关键路径。
5. **下游 256-bit AXI4 主口（面向 DDR）**：AR 优先级 Demand/Bypass > Prefetch（跨 slice 轮询），AW+W 跨 slice 轮询各 slice VQD，单拍 bypass 自动 32B 对齐。

## 2. 配置

| 项 | 值 | 来源 / 说明 |
| --- | --- | --- |
| 容量 / 相联度 / 行宽 | 16 MiB / 16 way / 64 B | `SLICES=4`, `SETS=4096`, `WAYS=16`（`l3_pkg.sv`） |
| 地址划分 | `set = addr[19:8]`（12b）、`slice = addr[7:6] ^ set[7:6]`（2b）、`tag = addr[35:20]`（`L3_TAG_W = 16`b） | 零额外 Tag 位，可逆重构 36 位物理地址 |
| Tag+Meta SRAM（每 slice） | `ttg_sram_1rw(4096, 336, MASK_W=1, INIT_SWEEP=1)` | 每路 21b `{v, d, pf, tag[15:0], rrpv[1:0]}`，12nm 商用工艺下组合映射为 **2 × `4096×256` 1RW SRAM 宏**（未来单宏规格 `4096×336`）；由 `SRAM_SWEEP_CYCLES=4100` 完成复位清零 |
| Data SRAM（每 slice） | 16 路 × `l3_data_sram(4096, 512)`（`MASK_W=1`, `.LS` 使能） | 每路 2 × `4096x256` 1RW 宏，共 **32 宏/slice**（4 slice 共 128 宏）；总计 **33 宏/slice × 4 = 132 宏**；宏口就地 tie-high `.WEM` |
| MSHR / VQD（每 slice） | 8 MSHR（`pf_res=2`, `pf_max_inflight=4`, `max_waiters=4`）/ 8 VQD | 全局 32 MSHR / 32 VQD |
| 队列深度（每 slice） | `rd_q=8`, `wr_q=8`, `pf_q=8`, `r_out_q=16` + 1 项出口 `rout_reg_q` | 固定硬件循环队列 + 满吞吐反向 Register Slice |
| 延迟参数 | `tag_lat = 3`（S0→S1→S2→S3），`ret_lat = data_lat(5) + resp_extra_lat(0) = 5`，顶层 Reg-Slice 往返 `+2c` | 对齐 `AXI_L3Config`（L2 端口到端口空载 L3 Hit = 25c） |
| 下游 AXI4 ID 编码 | `ARID/RID = {slice[1:0], 1'b0, mshr_slot[2:0]}`；`AWID/BID = {slice[1:0], 1'b0, vqd_slot[2:0]}` | 6-bit 宽（与 `(s << 4) | slot` 一一对应） |

## 3. 1RW SRAM 互斥、4 象限 Data 读回、顶层 Reg-Slice 与低功耗控制（Wave 2）

- **Tag/Meta 1RW `tag_wr_q` + 2 拍多周期读 + `HotTagSkip`（`tag_lat = 3`）**：
  - S0 发起 `tag_re` 时置 `tag_rd_hold_q = 1`，次拍 `u_tag_ram` 保持 `en = 0`（阻塞 S0 与 `tag_wr_q` 下刷 1 拍），令 `4096×272` 宏享有 **2 个完整周期** 稳定；`s1_q → s2_q` 不采样 `tag_rdata`，在 `s2_q → s3_q` 边沿捕获并合入 `tag_wr_q` 同组前递。
  - S3 写 Tag/Meta 打入 1 项 `tag_wr_q`，在 `tag_wr_v_q && !tag_rd_hold_q` 时由纯 FF 写入 `u_tag_ram`。`L3_OP_DEMAND_RD` 命中且已为热行（`rrpv == 0 && pf == 0`）时跳过 `s3_tag_wr_en`，消除冗余 Tag 写功耗（与 `AXI_L3.cpp` 同步，`tag_avail` 逐拍一致）。仿真 SVA 断言 `!(tag_re && tag_we)` 与 `prev_tag_re_q |-> !(tag_re || tag_we)`。
- **Data 1RW `dreq_q` + 4 象限 4:1 读回流水（`P0-3a`，`data_lat = 5`）与非停顿 2 拍脏驱逐捕获**：
  - `l3_slice` 在 S3 与 16 路 `g_data_way[*].u_data_ram`（32 颗实宏，`MASK_W = 1`，已删除 `dreq_wmask_q`）之间插入 1 拍门控纯 FF 请求寄存器（`dreq_re_q` / `dreq_we_q` / `dreq_way_q` / `dreq_addr_q` / `dreq_wdata_q`）。
  - 16 路划分为 4 个物理象限 `q ∈ [0..3]`（`way[3:2] == q`），读回管线扩展为 5 级 `dp0_q → dp1_q → dp2_q → dp3_meta_q / dp3_qdata_q[0..3] → dp4_q`：DP2 拍（2-cycle MCP 窗口末端）在每个象限内仅做局部 **4:1 512b mux** 并按写使能门控锁存进 `dp3_qdata_q[q]`（每次仅 1 个象限 512 FF 翻转）；DP3 拍由中心仅对 `4 × 512b = 2,048` 根寄存后连线做 4:1 汇合与 `is_byp_hi` 移位进 `dp4_q`，次拍推入 `rout_q_q`。
  - 脏受害者替换复用同一套 4 象限捕获寄存器（与 `dp2_q.v` 互斥，SVA 断言 `!(dp2_q.v && ev_cap1_v_q)`）：仍为 2 拍 S3 停顿（`L3_EV_WAIT_RD → L3_EV_DO_WR`），非停顿 2 拍捕获（`ev_cap1_v_q` 象限 4:1 锁存 → `ev_cap2_v_q` 中心 4:1 写入 `vqd_wdata_q[slot]` 并置 `L3_VQ_WAIT_AW`，与 `AXI_L3.cpp` 100% 逐拍对齐）。
- **`MASK_W = 1` 与 `L3_OP_BYPASS_WR` 命中处理（`P0-3c`）**：
  - `u_data_ram` 切为 `MASK_W = 1`（`ttg_sram_1rw.sv` 在 `4096x256` 1RW 宏 宏引脚处就地 tie-high `.WEM`，砍除每 slice 8,192 根 WEM 长线，全片砍 32,768 根）。
  - 极罕见 `L3_OP_BYPASS_WR` 在 S3 命中时：① **Clean 行（`!d`）**直接写 Tag 无效化（`L3_WAY_INIT`，0 次 Data SRAM 访问）；② **Dirty 行（`d == 1`）**复用 `ev_st_q` 走 4 拍 RMW（`L3_EV_RMW_RD → L3_EV_RMW_HOLD → L3_EV_RMW_CAP → L3_EV_RMW_WR`），借用 4 象限 `dp3_qdata_q` 读出旧 64B、在中心做单套 64B 字节合并后以 `MASK_W = 1` 全行写回 Data SRAM，同时 VQD 正常下发 bypass 写至 DDR。SVA 断言所有 `L3_OP_CACHE_WR` 恒满足 `&s3_q.strb == 1`。
- **`l3_cache ↔ 4×l3_slice` 顶层 1 拍 Register Slice（`P0-3b`，往返 `+2c`）**：
  - 前向：取消 `l3_cache` 中 `up_ar`/`up_aw`/`up_w` 空队组合旁路，仅派发已入队寄存器表项，随后将当拍新握手写入队列尾部（RAW 检查仅比对剩余已入队 `up_aw_q`）。
  - 反向：每颗 `l3_slice` 出口增设 1 项满吞吐 `rout_reg_v_q / rout_reg_q`（`rout_valid`/`rout_head` 纯 FF 输出，`rout_q_q` 16:1 读口留在 slice 内部）。
- **Data 宏 `.LS` Light Sleep 控制（`P1`，0 拍唤醒代价）**：
  - 仅对每 slice 32 颗 Data 宏启用 `.LS`（`u_tag_ram` 常醒）；连续 64 拍无 `rd/wr/pf/dn_r/s1..s3/dp0..dp3/dreq/ev/ev_cap/mshr_wait_refill` 活动时置 `data_ls_q = 1` 入睡；任何新请求（`rd_push_v`/`wr_push_v`/`pf_push_v`/`dn_r_hs`）当拍即清零 `data_ls_q = 0`，被 Tag S0→S1→S2→S3→`dreq_q` 5 拍天然隐藏（远远大于 12nm 商用工艺 `.lib` `0.68–0.865 ns` 唤醒建立时间）。SVA 断言 `(dreq_re_q || dreq_we_q) |-> (!data_ls_q && (&ls_zero_hist_q))`（连续 ≥4 拍 `LS==0` 提前量）。
- **纯 FF 停顿与 S0 寄存态并行仲裁**：
  - `s3_stalled = s3_q.v && (data_rd_hold_q || (ev_st_q != L3_EV_IDLE) || (tag_wr_v_q && tag_rd_hold_q))`；仿真 SVA 断言 `!(dreq_re_q && dreq_we_q)` 与 `prev_re_q |-> !(re_w || we_w)`。
  - `l3_slice` 保持同构硬核化（`slice_id_i` 输入引脚）、S0 4 路并行仲裁、`r_out_q` 16 项环形缓冲、slice 内 AR/AW/B/VQD 写回数据预选（跨 slice VQD 总线 1,152b）。
- **`l3_stream_pf` Step B 两级流水（`Wave 1B P0-4`，对齐 `AXI_L3::StreamPrefetcher`）**：
  - **S1（查表与冒险门控）**：对已寄存输入 `trn_{v,line,miss}_q` 执行 32 项并行窄差值 CAM（`t_hi ± 1` + 6b `dlo`）与 `u_trn_hit` 选路，将 `{s2_v_q, s2_hit_any_q, s2_hit_idx_q, s2_hit_oh_q, s2_hit_pos_q, s2_step_m_q, s2_line_q}` 同步寄存（`!rst_n` 全清零）。并行检测 S1→S2 同项/同行冒险：`s1_haz = s2_v_q && ((s1_hit_any && (s1_hit_idx == s2_wr_idx)) || (trn_line_q == s2_line_q))`，命中时取消本拍 S1 下发（`s2_v_d = trn_v_q && (s1_hit_any || trn_miss_q) && !s1_haz`），保证 S2 命中项有效性与状态一致性。
  - **S2（更新与受害者选路）**：仅读纯 FF `ent_q` 与 `plru_q`，在 S2 侧用 `!ent_q[*].v`（`u_trn_inv`）和 `plru_pick(plru_q)` 实时产生 `vic_idx` 与 `s2_wr_idx`，计算 `trn_hit_ent` / `trn_alloc_ent` 与 `plru_d`，并与 Step A（`pop_candidate`，并行双 `ttg_first_set(32)`）并行合并写回 `ent_d`（同项冲突时 Step B-S2 优先）。仿真 SVA 断言 S2 命中项恒有效、`s2_hit_oh_q` 与 `s2_hit_idx_q` 独热一致以及 `s1_haz |-> !s2_v_d`。
  - **F13 冗余 `next_line` 消元（`rtl/bundle-a-memsys-slim`，纯 0 周期）**：删除 `pf_ent_t` 中 26-bit 冗余字段 `next_line`（`32×26 = 832` FF）；Step A 通过独热选路（`pop_win_oh`）读出唯一获胜项后并行计算 `cand_line = last_line ± ahead` 与次拍 `a_next_ok`（`last_line ± (ahead + 1)`），Step B-S2 同理按 `s2_line_q ± e.ahead` 重算 `next_ok`（利用 `ahead ≤ 17` 永不饱和不变量，带 SVA 断言），与原实现 100% 逐拍等价。

## 4. 结构

```
l3_cache (顶层：256b AXI4 从口/主口、无旁路 up_ar/aw/w 前向 Reg-Slice、l3_stream_pf 折叠调度)
  ├ l3_slice [0..3] (独立 4 MiB 真 1RW 同构 slice：rd/wr/pf/rout 环形队 + rout_reg_q、S0/S1/S2/S3、5 级 4 象限 data_pipe、ev/RMW FSM、MASK_W=1 + .LS 轻睡眠、8 MSHR、8 VQD)
  └ l3_stream_pf    (32 项 5-bit 树形 PLRU 双向 Stream 预取器，每拍至多 1 训练 + 1 派发)
```

## 5. 验证结果（2026-12-01）

- `scripts/lint.sh rtl/memsys/l3_cache rtl/memsys/axi_subsys`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh`：**0 告警 / 0 错误 / 0 UNOPTFLAT**；
- 核查 `dcache` / `l2_cache` / `l3_cache` 全部采用真 6T 1RW SRAM（**0 个 `ttg_sram_1r1w`**）；
- `SOC_FM=1 SOC_ASSERT=1` `fm_gate.sh`：**77/77 PASS**，0 FM 错误，0 SVA 断言失败，77/77 与 `trace-model-l2l3`（`CACHE_HIER=1 L3_REPL=srrip L3_PF=1 DCACHE_WORD_BANK=1 DCACHE_1RW=1 DCACHE_SWB=8`）逐程序 **0 周期偏差**；
- `soc_gate.sh`（`chip_top` 真实 AXI4 + 外设，DDR64 + DDR128，`--assert`）：**11/11 PASS**；
- `eda` 集群 Linux 26 窗对齐（每窗 400 万拍，共 1.04 亿拍 / 1.42 亿条指令）：**26/26 PASS**，0 FM mismatches，PT/UP 指纹全等；
- 28nm 历史工艺 + PrimeTime Tier 1 PPA（`clk=0.50ns`）：`l3_slice`（4 MiB）1,056 颗真 1RW 宏、`17.583 mm²`、`PT_LINK_STATUS=1`；`l3_stream_pf`（重构优化后降 78%）`0.064 mm²`、`PT_LINK_STATUS=1`。
- 2026-12-15（`rtl/tapeout-hier`）：`l3_cache` / `l3_slice` / `l3_data_sram` 新增带默认值的 `sram_cfg` 端口并贯通至全部 132 颗 Tag/Data 宏（0 周期变化）。
- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`l3_pkg` / `l3_cache` / `l3_slice` / `l3_stream_pf` 全面参数化至 `L3_PA_W = PA_BITS = 36`、`L3_LINE_W = 30`、`L3_TAG_W = 16`（每路 21b Tag+Meta，16 路 = `4096×336` 经 `ttg_sram_1rw` 在 12nm 商用工艺下组合映射为 `2 × 4096×256` 1RW SRAM 宏）；`l3_ram_line_ok` 改为 `(|ln[L3_LINE_W-1:25]) || (ln[L3_LINE_W-1:22] == 4)` 支持 62 GiB DDR；`l3_stream_pf` 行地址与差值比较器同步扩至 30 位。
- 2026-12-20（`rtl/bundle-a-memsys-slim`，Bundle A F13 纯 0 周期载荷瘦身）：`l3_stream_pf.sv` 移除 `ent_q[32]` 中 26-bit 冗余 `next_line` 字段（`-832` FF），Step A 改用 `pop_win_oh` 独热选路读出唯一获胜项后并行推导 `cand_line` 与 `a_next_ok`，Step B-S2 统一按 `s2_line_q ± e.ahead` 计算 `next_ok`（端口零变更，0 周期偏差）。验证：`memsys_pf_w1_eq` 200k 拍（`sim`+`-DSYNTHESIS`）0 差 + 故障注入捕获、`l3_wave2_eq` PASS、`fm_gate` 78/78 0 周期差、`soc_gate` 10/10 PASS。12nm 商用工艺 Tier 2c DC 同约束对比（4C, `ULVT=0`, `1.00 ns`, `CHAR_TCL_MISSES=0`）：WNS `0.00 → 0.00 ns`（MET）、TNS `0.00 → 0.00 ns`、Area `6,746.82 → 4,893.90 µm²`（**`-1,852.92 µm²` / `-27.5%`**）、Seq FF `2,311 → 1,479`（`-832`）、Leaf Cells `21,591 → 16,421`（`-5,170`）、`0/0` DRC。
