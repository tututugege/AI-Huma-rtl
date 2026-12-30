---
module: dcache
area: memsys
rtl: rtl/memsys/dcache（除 dcache_pf.sv，它有自己的文档 dcache_pf.md）
model: trace-model MemSubSystem/RealDcache.cpp、WriteBuffer.cpp、MSHR.cpp、DcacheConfig.cpp 及对应头文件（三个调度单元 `mem_subsystem.dcache_`（类 `RealDcache`，阶段 `comb_stage2`、`comb_stage1`）、`mem_subsystem.wb_`（`WriteBuffer`）、`mem_subsystem.mshr_`（`MSHR`），后两者各有 `comb_axi_to_dcache`、`comb_dcache_to_axi`）
status: A1-v2 L1D 15-bit `utag` Way-Prediction + Cycle-3 Pure-FF PA Verification（`4 × 256×64` 1RW `u_utag_sram` 共 50 宏 + `0.00 ns` `tlb_mmu → dcache` 组合路径 + 3 拍 Load-to-Use；`lint` 0 告警 / `0 VER-721`、`a1_utag_eq` 5/5+5/5 FI、`SBY` 12/12、`CEC` 36/36+13/13 FI、`fm_gate` 92/92 0 周期差、`act_gate` 174/174、`linux26` 26/26）已验证
depth: 12nm 商用工艺 4C 标准 `compile_ultra` + DRC（`0.667 ns`, `RVT+LVT`, `ULVT=0`, `real` 50 宏）：A1-v2 `301,575.5 µm²` / WNS **`−0.23 ns`**（较 v1 `−0.29 ns` 改善 **`+60 ps`**，TNS `−12,946.7 → −9,701.3 ns` 降 **`−25.1%`**；Wave 9 `main` 基线 46 宏 `283,607.6 µm²` / WNS `−0.19 ns` / TNS `−8,494.5 ns` / DRC `0/0`；A1-v2 仅余单网 `u_arr/n8341` `1/1` DRC）；引脚级 STA 实证 `dtlb2dc_* → all_outputs` = **`No paths`**、`dtlb2dc_ok/pa → FF D 端` = **`0.16 ns`（`+0.43 ns` MET）**、`u_data_sram → ld_resp_data` = **`0.51 ns`（`+0.06 ns` MET）**，拼接 C2 Track 2 由 v1 `1.14 ns` 压降至 **`0.64 ns`（`−500 ps`）**
---

# dcache 设计文档

> **2026-12-29 `rtl/w12-t2-memsys-fpu`（Wave 12 `P0-9` + `P1-1`，严格 0-cycle：Timely-Stride / `dcache_s2_ld` / `dcache_s1` / MSHR / Berti 消墙与死代码清理）**：
> - **`dcache_pf_tstride.sv`**：① Stage 1b 将 4 路钳位 EWMA 候选 `np_k1..np_k4` 与 `d32`/`is_k1..k4` 全并行计算，且将 6 路 32b 步长比较拆解为共享高 23b 符号扩展检查 + 9b 比较，末级仅 4:1 12b mux；② Stage 2 并行预选 `ts_off_c0`/`ts_off_c1`（早于 `lo_any`），并预先计算 15–16b 有符号偏移 `lo1_off`/`end1_off`/`hi2_off`/`hi2_cold_off`/`l1_cold_off`/`l2_cold_cur_off` 与寄存独热 `p2_q.idx_oh`；③ Stage 3 通过 `ttg_onehot_mux` 读出 `last_l1`/`last_l2`，并用 3:2 CSA + 单次 32b CPA 计算窗口差值 `d_lo/d_hi/f_lo/f_hi`（切断原 5 级串行 32b 加法/比较链）。
> - **`dcache_s2_ld.sv` + `dcache_s1.sv`**：将纯 FF `slot_utag_byp[i]` 折叠进 `rd_valid_byp`/`rd_uvalid_nbyp`，将 24b Tag 比较平衡为 3×8b 与树，仅在末口 `i == NLD-1` 特化 P3 一致性探针（且 `probe == 1` 时 `resp_valid[3]` 纯 FF 直出）；`dcache_s1.sv` 中 `non_real_set` 将 `blocked[i]` 用 `pf_head_valid` 门控。
> - **`dcache_mshr.sv` + `dcache_mshr_alloc.sv` + `dcache_s2_fill.sv`**：`dcache_mshr_alloc` 导出 3-bit `n_alloc`，`dcache_mshr` 改用增量 `n_valid_d = min(n_valid_q + n_alloc, MSHR_N) - fill_rel` 去掉分配后的 16-bit 人口计数；`dcache_s2_fill` 从 `wb_has_mask` 删除已被 `dcache_mshr` Step 2 `!evict_hit_now` 覆盖的冗余 `dp_line_fast` 比较（消除 Tag SRAM 后 16×30b 比较器）。
> - **`dcache_pf_berti_tab.sv` + `dcache_pf.sv`**：`dcache_pf_berti_tab` 用并行 `exactly_one_8(lost_to[i])` 与 `m0_oh` 同步求 `m1_oh`；`dcache_pf` 将 `xq[16]` 33b 去重前移至 `pf_xq_pop` 移位之前并行执行。
> - **死代码与注释清理**：删除恒 0 的 `nofill` MSHR 通路（`head_llc` / `slot_pf_llc` / `s3_pf_llc` / `req_nofill` / `nofill_q` / `rel_event`）、删除兼容包装 `dcache_utag_hash10`（统一用 `dcache_utag_hash`），并修正 `dcache_{pkg,arr,s1,s2_fill,swb,mshr}.sv` 中过期位宽/项数注释。

> **2026-12-28 `rtl/a1-l1d-utag-v2`（A1-v2：15-bit `utag` + Cycle-3 纯 FF Track 2 核验，彻底切断 `tlb_mmu → dcache` 组合路径并挽回全部 IPC）**：
> - **Cycle 1（`dcache_s1.sv`）**：完全无 DTLB 依赖，仅用 `VA[13:3]` 与 15-bit ASID 混洗 `utag = dcache_utag_hash15(VA[38:14], eff_asid)` 发起 VIPT 读；恢复首遍 `!pa_known` bank 冲突隐藏重放（`use_new` 用纯 FF `va`/`utag`，在 C2→C3 FF D 端锁存 `dtlb2dc_ok/pa` 解算 `pend_v/pend_addr`，零 DTLB 组合入 S1）；
> - **15-bit `u_utag_sram[0..3]`（`dcache_arr.sv`，零额外宏，保持 50 宏）**：充分利用既有 `4 × 256×64 1RW HS RF` 全部 16b/路（`{uvalid, utag[14:0]}`，`DCACHE_UTAG_BITS = 15`），较 10-bit 降低 `32×` 哈希碰撞，零面积代价；
> - **Cycle 2 Track 1（`dcache_s2_ld.sv`，3 拍 Load-to-Use 不变）**：仅用 `u_utag_sram` 15-bit 比较产生 `utag_hit_oh`（`pa_known && utag_byp` 时用纯 FF `pa_hit_oh`）驱动 4:1 Data+SWB 直出 `ld_resp_data`；零 DTLB、零 `u_tag_sram`（普通首遍 load）、零 `u_wb`、零 `u_mshr`、零 `fr_word`；`~|utag_hit_oh` 在 Cycle 2 提前取消（不拖延真实 L1D miss）；
> - **Cycle 2 → Cycle 3 纯 FF 切拍（`dcache_s3_ld.sv` / `dcache_wb.sv` / `dcache_mshr.sv`）**：`dtlb2dc_ok[NLD]` / `dtlb2dc_pa[NLD]` 与 `u_tag_sram` 读输出仅在拍末打入 `s2s3_q[NLD]` FF（**`tlb_mmu → dcache` 组合路径 = `0.00 ns`**）；`dcache_wb` 与 `dcache_mshr` 4 路 load 查表全部由纯 FF `s2s3_q` 在 Cycle 3 驱动（完全删除 `dtlb2dc_pa` 端口，仅 P3 ICache/PTW 探针在 C2 用纯 FF `slot_addr_q[P3]`）；
> - **Cycle 3 Track 2（`dcache_s3_ld.sv`）**：纯 FF 完成 24-bit PA tag 核验（先于 WB 旁路防 C2→C3 驱逐竞态）、`wb_fwd_q` 侧带转发（同时承载 WB 命中与 `fr_word` 同拍填充前递，0 ps 影响 Track 1）、`prev_fill_v_q/line_q` C2→C3 填充防重分 MSHR、store 优先 MSHR 分配（优先级 0 切断 `u_ld → u_st → u_swb`）、1RW `utag_rep_q` 修复、PLRU/PF 更新，并向 `mem_route` → LSU 输出 `ld_s3_resp_{valid,id,replay,verify_fail,utag_misp}` 供 Cycle 3 `lp_l3` 晚核验。

> **EXP-053 P2-1 清理**：彻底删除 `dcache` / `dcache_arr` / `dcache_bank` / `dcache_wb` 上的跨子系统 `fdip_snoop_dirty` / `fdip_snoop_line` 旁路端口；FDIP 预取一致性改由 `icache_fdip` 复用既有 `dc_req` / `dc_resp` 通道（经 `mem_route` 进 load 末口与 `dcache_s2_ld`）完成 1 拍探针检查。

## 1. 职责

L1 数据缓存，加上它旁边的两个小结构：缺失状态寄存器 MSHR（记录正在向下取的行）和写回缓冲 WB（存放被驱逐的脏行，等写到 AXI）。三者在 RTL 里是同一个目录、一个顶层 `dcache`，在模型里是三个调度单元。

每拍做的事：

1. **接收请求**：4 个 load 口、**1 个 store 口**（`LSU_LDU_COUNT = 4`、`DCACHE_STORE_PORTS = 1`）。请求来自 `mem_route`（它把 LSU 的请求和 ICache、页表遍历的探测合并到最后一个 load 口上，见 mem_route.md）。每个口一拍一个请求，先进"第一级"寄存器；
2. **第二级**（下一拍）：读 tag 阵列做命中判断，命中则返回数据（load）或按 512b/64b 整行写入 SWB（store）；不命中则去 MSHR 分配或合并；写回缓冲里有同一行则直接转发（load）或合并（store）；
3. **行填充**：MSHR 收到 AXI 返回的整行后，选牺牲路，脏牺牲行推进 WB，新行写进阵列；
4. **AXI 请求**：MSHR 发读（整行 64 字节），WB 发写（整行）；
5. **预取**：`dcache_pf` 给出预取候选，借空闲的 load 口做 tag 探测（见 dcache_pf.md）。

模型对应三个调度单元，每拍的相位顺序由 `SimCpu::cycle` 里自动生成的序列给出：`wb_.comb_axi_to_dcache` → `mshr_.comb_axi_to_dcache` → `dcache_.comb_stage2`（……中间是 route、LSU、ISU 等）→ `dcache_.comb_stage1` → `wb_.comb_dcache_to_axi` → `mshr_.comb_dcache_to_axi`（`SimCpu.cpp` 中 `cycle()`）。RTL 是一个纯组合网表加寄存器，没有"相位"，模型里的先后关系体现成数据依赖。

## 2. 配置（`ttg_cfg_pkg` / `dcache_pkg`，现行默认）

| 项 | 值 | 来源 |
| --- | --- | --- |
| 组数 / 路数 / 行大小 | 256 组 × 4 路 × 64 字节 = 64 KiB | `DCACHE_SETS_NUM`、`DCACHE_WAYS_NUM`、`DCACHE_LINE_SIZE` |
| 地址划分（VIPT 方案 B） | 行内偏移 `[5:0]`，组号 `VA[13:6]`（8 位 = `{vcolor[1:0], PA[11:6]}`），tag `PA[35:12]`（`DCACHE_TAG_BITS = 24` 位全 PPN） | `DCACHE_OFFSET_BITS`、`DCACHE_SET_BITS`、`DCACHE_COLOR_BITS`、`DCACHE_TAG_BITS` |
| bank | 8 个双字交错 1RW bank，bank 号 = 双字偏移 = `VA[5:3]`（`WBANKS = 8`，`WBANK_W = 3`）；每个 bank 覆盖全部 256 组（`SETS = 256`）的 64 位数据字，映射为 `8 × 4 = 32` 颗 `ttg_sram_1rw(256, 64, MASK_W=8)`（`256x64` 1RW 宏）；Tag 阵列按请求口复制为 6 份（4 Load + 1 Store + 1 填充快照）`ttg_sram_1rw(256, 96, MASK_W=4)`（PA36 24b Tag × 4 路 = 96b，宽 Tag 拼宏映射为 `2×256×64_wm × 6 = 12` 颗 Tag 宏，含 32 颗 Data 共 **44 颗** 真 6T 1RW 宏）；3-Color Tag Probe 复用 `{u_tag_fs_sram, u_tag_st_sram[0]}`（`PROBE_PORTS = 2`，Load Tag SRAM 零 mux）；`DC_ST_NOBANK=1`：Store 不读 1RW Data SRAM、不参与 8-bank 冲突仲裁且不置位 `s1_rd_bank_busy`（仅需 `!fill_occupies_bank && !st_swb_full`） | EXP-076 / VIPT 方案 B / PA36，`dcache_pkg` |
| SWB（写合并缓冲） | 4 项按 `(set, way)` 行合并的 Load 优先 Store Write-Coalescing Buffer（`dcache_swb.sv`，`SWB_N = DCACHE_SWB_ENTRIES = 4`，`NST = 1`）；S2 store 命中直接将 512b 行数据 + 64b 字节使能合入 SWB，空闲 bank 免费回填 1RW Data SRAM；`used_q + s2_st_cnt > SWB_N - NST`（>3）时提前抢占 1RW bank 排空，并在抢占后仍超限时反压 S1 store（Load 永不被 SWB 反压）；支持 S2 Load/ICache 探针按字节前递及 S2 脏牺牲行驱逐按字节合并 | EXP-076 / Opt-4B，`dcache_swb.sv` |
| 数据字 | Load 字宽 `DW = XLEN_BITS = 64`（行内 `DWORDS = 8` 个 64 位字）；Store 口直接收 LSU Micro-WCB 的 64B 行写（`LINE_BITS = 512` 位数据 + `LINE_BYTES = 64` 位字节使能）；AXI 一侧为 16 个 32 位字（`WORDS = DCACHE_WORD_NUM = 16`） | `dcache_pkg` |
| 替换 | 每组 3 位树形 PLRU（4 路），牺牲路 = 第一个无效路，否则按 PLRU | `ttg_util_pkg::ttg_plru4_touch`（`dcache_arr`）、`ttg_plru4_victim`（`dcache_s2_fill.sv`） |
| MSHR | 16 项，id 4 位（`DCACHE_MSHR_ENTRIES`、`DCACHE_MSHR_BITS`），空闲计数 5 位（`CNT_W`，0..16）；动态 store 合并数据池 **8 项**（A7，`DCACHE_MSHR_ST_POOL_ENTRIES = 8`，`ST_POOL_W = 3`，`ST_POOL_CNT_W = 4`），按需分配 512b 数据 + 64b 字节使能，池满时仅反压新 store 合并（load 仍可占用其余 MSHR，且已占池项的同行 store 继续无阻塞合并） | EXP-048 / Wave 10 `A7` |
| WB | 8 项，环形队列（`DCACHE_WB_ENTRIES`） | |
| 端口 | 4 个 load 口（`NLD`）、1 个 store 口（`NST = DCACHE_STORE_PORTS = 1`），5 个请求槽（`NSLOT = 5`）；最后一个 load 口（`P3 = NLD - 1`）被 ICache 探测和页表遍历共用 | `LSU_LDU_COUNT`、`DCACHE_STORE_PORTS`、`memcpu_pkg` |
| Store 整行写接口 | 1 口直接携带 512b 行数据 + 64b 字节使能（旧 `st2_t` / `st_req_l2` 已随 `lp_wbuf` 删除） | Opt-4B，`dcache_pkg` |
| 隐藏重试 | 总是开（分级 LSU 是唯一的 LSU） | `dcache_s1` |
| 预取开关 | 无（预取器固定实例化；原参数 `PF_EN` 2026-11-28 删除） | |
| 时钟节拍 | `AXI_SUBSYSTEM_FREQ_DIV = 1`：存储域和 CPU 同频（原 `cpu_phase0` / `phase0` 已于 `rtl/tapeout-hier` 删除，见 [core_tile.md](core_tile.md)） | |

## 3. 接口

端口名带 `ld_` / `st_` 的是数组，下标是口号。请求来自 `mem_route`，响应回 `mem_route`（不直接连 LSU）。

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `ld_req_valid/addr/pc/va/id/replay [NLD]` | load 请求（EXP-048 M3 新增 32 位 `pc` 与 39 位 Sv39 `va` 供 Berti 训练）
| 双向 | `pf_xq_*` / `pf_xq_pop` / `pf_xans_*` | EXP-048 M3：Berti 跨页虚拟地址候选送 LSU 空闲 DTLB 口翻译，命中物理行回填预取器
| 入 | `ld_req_valid/addr/id/replay [NLD]` | （旧端口名对照）load 请求：地址、32 位请求 id（第 31 位是"路由块的请求"标记，见 mem_route.md）、`replay` 为 LSU 重发标志（重发的请求和隐藏重试不参与预取训练，`slot_perf_replay`，见 dcache_pf.md） |
| 入 | `st_req_valid/addr/vcolor/data/strb/id [NST]` | store 请求（`NST = 1`）：64B 对齐物理行地址、2b VIPT 虚拟色、512b 行数据、64b 字节使能、32b id（来自 `lp_wcb` 槽号） |
| 入 | `icache_req [2:0]` | 本拍哪个 load 口上是 ICache 的探测（`NLD` 表示没有） |
| 出 | `pmu_dc_ld_hit_q [2:0]`、`pmu_dc_ld_miss_q [2:0]` | 1 拍寄存后的本拍需求 load 命中/缺失个数（供 `pmu_ev_core` 事件 41/42 与 `Zihpm` HPM 计数，零 S2 关键路径影响） |
| 入 | `mshr_req_accepted/_id`、`mshr_resp_valid/_id/_data[16]` | AXI 读主口：请求被接受、整行返回 |
| 入 | `wb_req_accepted`、`wb_resp_valid` | AXI 写主口：请求被接受、写响应 |
| 出 | `ld_resp_valid/data/id/retry/replay [NLD]`、`st_resp_valid/replay/id [NST]` | 响应。`replay` 四种：HIT（0）、CONFLICT（1）、MSHR_HIT（2）、MSHR_FULL（3） |
| 出 | `ld_retry_busy`、`st_retry_busy` | 该口的隐藏重试寄存器正占着，LSU 这拍不要在该口发新请求 |
| 出 | `mshr_fill`、`mshr_fill_addr` | 有一行填进了缓存（或释放了一个只进 LLC 的预取项），用来唤醒等待的 load / store |
| 出 | `mshr_req_valid/addr/id`、`mshr_resp_ready` | AXI 读请求（地址对齐到行，id = MSHR 项号） |
| 出 | `wb_req_valid/addr/data[16]` | AXI 写请求（整行） |
| 出 | `ext_pf_valid`、`ext_pf_line` | Timely-Berti 纯 FF 直推 L2 预取侧带（绕过 L1D MSHR，经 `core_tile` → `core_tile_mem` 连 `l2_cache` `ext_pf_q[32]`） |
| 入 | `ext_pf_near_full` | 来自 `l2_cache` `ext_pf_q[32]` 的纯 FF 近满背压信号（`cnt >= 28`），经 `core_tile` 透传至 `u_pf` |

响应里的 `replay` 用白话说：HIT = 本次访问完成；CONFLICT = 这次没做成（bank 冲突，或 store 遇到正在写出的 WB 头项），请重发；MSHR_HIT = 缺失，该行已经在（或刚刚被）登记到 MSHR，等 `mshr_fill` 后重发；MSHR_FULL = 缺失且 MSHR 没有空项，等有空项时重发。store 在已登记 MSHR 时直接返回 HIT（它的数据合并进了 MSHR 项，见 5.4）。

## 4. 结构

```
 请求（来自 mem_route）
   │
 dcache_s1 ─ 每口选一个请求（真实请求 / 隐藏重试 / 预取探测）、bank 授权、
   │         第一级到第二级的寄存器（7 个槽、探测口号、填充快照 s2f、隐藏重试寄存器）
   │
   ├─► dcache_arr ─ 8 word-bank × 4 路真 1RW Data SRAM（32 颗 `256x64` 1RW 宏）+ 6 份复制真 1RW Tag SRAM（PA36 24b Tag：`2×256×64_wm × 6 = 12` 颗 1RW 宏，共 44 宏：4L+1S+1F）+ valid/dirty/pf/PLRU 触发器
   ├─► dcache_swb ─ 4 项按 (set,way) 行合并写缓冲：S2 store 入队/合并、空闲 bank 写 1RW Data SRAM、S2 load 字节前递、脏牺牲行字节合并
   ├─► dcache_wb  ─ WB 8 项环：load 转发、store 合并、追加驱逐行、AXI 写请求
   ├─► dcache_mshr ─ MSHR 16 项 + AXI 响应暂存：查找、分配 / 合并（dcache_mshr_alloc）、填充请求、AXI 读请求
   │
   ├─► dcache_s2_ld / dcache_s2_st ─ 第二级：load 口 / store 口的命中、WB、MSHR 决策
   ├─► dcache_s2_fill ─ 第二级：填充快照选牺牲路、脏行驱逐、填充写
   ├─► dcache_pf ─ 预取器（独立文档）
   └─► dcache_resp ─ 响应暂存、用填充数据转发、发布
```

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `dcache.sv` | 528 | 顶层：只做端口适配和连线 |
| `dcache_pkg.sv` | 88 | 常量（端口数、地址域）、`line_word`、字节使能合并函数 `line_merge_n`（replay 编码用 `memcpu_pkg::REPLAY_*`，4 路树形 PLRU 用 `ttg_util_pkg::ttg_plru4_*`） |
| `dcache_s1.sv` | 618 | 第一级：请求选择、8 路 `addr[5:3]` word-bank 授权（含真 1RW 填充读写双拍互斥与 SWB 抢占/store 反压）、VIPT 3-Color Tag Probe P0/P1、第一级到第二级寄存器（5 槽）、填充快照、隐藏重试寄存器 |
| `dcache_arr.sv` | 434 | 真 1RW 阵列：8×4 颗 `256×64` Data SRAM + 6 份 PA36 96b 复制 Tag SRAM（`2×256×64_wm × 6 = 12` 颗 Tag 宏，共 **44 宏**）+ 256×4 控制位/PLRU 触发器（S2 纯 FF 直接查 `valid_q`/`pf_q`），仿真 SVA 检查每颗 1RW SRAM 严格 `!(re && we)` 与同拍同 bank 唯一读口 |
| `dcache_swb.sv` | 437 | 4 项（`DCACHE_SWB_ENTRIES=4`）按 `(set,way)` 行合并 Load 优先 Store 写缓冲：S2 store 合并入队、空闲/抢占 bank 排空、S2 load 字节前递、S2 牺牲行驱逐合并与填充失效 |
| `dcache_s2_ld.sv` | 171 | load 口第二级 Track 1 决策（15-bit `utag` 命中 / `pa_known && utag_byp` 旁路、4:1 Data+SWB 直出 `ld_resp_data`、早期 miss 取消） |
| `dcache_s3_ld.sv` | 305 | load 口第三级纯 FF Track 2 核验（C2→C3 FF D 端锁存 `dtlb2dc_ok/pa` 与 `u_tag_sram` 输出、24b PA tag 核验、WB/`fr_word` 侧带转发、MSHR 查表/分配、1RW `utag_rep_q` 修复、PLRU/PF 更新与 `s3_resp_*` 输出） |
| `dcache_s2_st.sv` | 109 | store 口第二级决策（纯组合） |
| `dcache_s2_fill.sv` | 293 | 填充侧：选牺牲路、判断 WB 是否有空间、出驱逐行、VIPT `SYN_EVICT_S1/S2` |
| `dcache_mshr.sv` | 573 | MSHR（含 S2→S3 `pipe_*_q`、VIPT 脏驱逐竞态闭合） |
| `dcache_mshr_alloc.sv` | 87 | MSHR 分配 / 合并：第 k 个要分配的请求拿第 k 个空闲项 |
| `dcache_wb.sv` | 256 | 写回缓冲 |
| `dcache_wb_find.sv` | 34 | 在 WB 环里找某一行的最年轻项 |
| `dcache_resp.sv` | 115 | 响应直通转发（`phase0` 已删除，代数等价于单拍组合发布） |
| `dcache_cover.sv` | 149 | 仅仿真：29 条 `cover property`，统计各条路径有没有走到；没有硬件 |

（`dcache_pf.sv` 511 行，见 [dcache_pf.md](dcache_pf.md)。）

几个非平凡文件的说明：

- **dcache_s1**：每个口先选"这拍谁来占用"：真实请求优先；没有真实请求时，用隐藏重试寄存器里的请求，再没有就重发第二级刚判成 bank 冲突的那个请求。然后按 8 路双字 bank（`addr[5:3]`，预取探测固定 bank 0）授权：优先级是 填充（牺牲读拍 `fr_valid` 及真 1RW 填充写拍 `s2_fill_valid` 均独占全部 8 bank，并把同拍新 `fill_snap` 延后 1 拍以保 Tag/Data 真 1RW `!(re && we)`）> SWB 抢占 bank（仅当 `used_q + s2_st_cnt > SWB_N - NST` 时由寄存态 `swb_q` 驱动，零 S2 组合路径）> load 0..3；单 store 口不参与 8-bank 冲突仲裁（`DC_ST_NOBANK=1`，仅需 `!fill_occupies_bank && !st_swb_full`）。预取探测取第一个空闲的 load 口，条件是 bank 0 未被占用。
- **dcache_arr**：全面采用真 6T 1RW `ttg_sram_1rw`（`INIT_SWEEP=1`）：① **Data**：`8 word-bank × 4 路 = 32` 颗 `ttg_sram_1rw(256, 64, MASK_W=8)`（`256x64` 1RW 宏）；每 bank 每拍在「填充牺牲读 `s1_fs_en` / 单一 load 读 `s1_rd_en` / 填充整行写 `fw_en` / SWB 单字排空写 `swb_wr_en[b]`」四者间严格互斥（store 与预取探测仅查 Tag 不读 Data 省功耗）；② **Tag**：**6 份复制**（4 Load + 1 Store + 1 Fill Snapshot）`ttg_sram_1rw(256, 96, MASK_W=4)`（PA36 宽 Tag 拼宏映射为 `2×256×64_wm × 6 = 12` 颗 1RW 宏，**共 44 宏**），每份存 4 路 × 24b 全 PPN tag，填充写 `fw_en` 广播全部 6 份（因 `s2_fill_valid` 独占全部 8 bank，`s1_rd_en == 0` 且 `s1_fs_en == 0`，严格互斥）；③ **控制位**：256×4 `valid_q/dirty_q/pf_q` 与 256×3 `plru_q` 保持同步复位触发器。
- **dcache_swb**：**4 项**（`SWB_N = 4`）按 `(set_idx[7:0], way_idx[1:0])` 唯一索引的写合并缓冲（每项含 `valid`、`set_idx`、`way_idx`、`way_oh`、`bank_mask[7:0]`、`data[511:0]`、`strb[63:0]`）。每拍顺序：① 读寄存态 `pick_oh_q` / `preempt_want_c_q`（Wave 3C W5A）驱动 `preempt_mask`、`st_swb_full` 与空闲 bank 排空写口；② S2 Load 命中（含 ICache 探针）按 4 路并行预输出 `ld_byp_data/strb`，S2 脏牺牲行驱逐按纯 FF 独热 `ev_hit_oh` 合并；③ `fill_valid` 时按 `fill_clear_oh` 失效匹配项；④ 单 store 口直接按 512b/64b 字节合并入队。
- **dcache_mshr**：每项存 `valid`、`issued`（读请求已被 AXI 接受）、行地址、已合并的 store 数据 / 字节使能 / dirty、`pf`（预取项）、`nofill`（只进 LLC 的预取项）；另有一个 AXI 响应暂存槽（`hold_*`，只有一个）以及一级 **S2→S3 miss-only 流水寄存器（`pipe_*_q`，Wave 6）**。每拍顺序：① 读 `valid_q`/`pipe_*_q` 处理 AXI 侧（接受标记、响应入暂存槽）、`free`（保守扣除 `popcount(pipe_valid_q)`，无地址比较器）、`find_hit`（同时查 MSHR 主表与 `pipe_*_q`，并支持 demand 命中 `pipe_*_q` 时当拍提升预取项）与 `fr_valid`（若 `pipe_*_q` 中有同行在途请求则暂缓 1 拍释放填充，待 `pipe_*_q` 合并进 MSHR 后下拍完整写出）；② 填充确认释放项；③ 用寄存态 `pipe_*_q` 驱动 `dcache_mshr_alloc` 与 512b store 字节合并，同时将本拍 S2 缺失请求（`req_*`）打入 `pipe_*_q`，彻底切断 S2 Tag SRAM → `u_hit` → `mreq_en` → `u_alloc` → `mdata_q` 长路径；④ AXI 读请求与 ready 由寄存态直接驱动。
- **dcache_wb**：8 项环（`head`、`count`），`send` 表示有写请求在途；B 响应弹出队头；维护 8×8 纯 FF 严格年轻年龄矩阵 `younger_q`（56 颗触发器，替代 `lt_head_q`），`dcache_wb_find` 用 1 级年龄矩阵过滤直接生成 `idx_oh` 并将 `hit = |raw_m` 与年龄仲裁解耦；load 旁路按项并行用 3 位 `byp_word`（`line_word`）提取 64 位字再经 4×16 位切片 8:1 独热多路器由 `byp_oh` 在根部选择；store 合并到同行最年轻项（若它是队头且有写在途则报 busy）；被驱逐的脏行追加到队尾；AXI 写请求就是队头（含这拍的合并和追加）。
- **dcache_resp**：纯组合直通发布（原 `TICKS=16` 暂存与 `phase0` 已删除）。当等填充的 load 响应（`MSHR_HIT` / `MSHR_FULL`）遇到同拍同行填充到达（`fr_valid && line == fr_line`），`dcache_s2_ld` 已将 `fr_word` 与 4×16 位切片 4:1 缓存命中多路器并行合入并通过根部单级 2:1 `sel_wb ? byp_data : cache_or_fwd` 输出 `resp_data`，`dcache_resp` 对 `pub_ld_data` 零门直通并将 `pub_ld_replay` 翻为 `REPLAY_HIT`（附仿真 SVA 核对 `ld_data == line_word(fr_data, ...)`）。

状态：阵列（每 bank：valid/dirty/pf 各 4×16 位，tag 4×16×18 位，数据 4×16×512 位，PLRU 16×3 位）；s1 的 7 个槽寄存器、隐藏重试寄存器（每口一份）、填充快照 `s2f_*`（含 512 位数据）；MSHR 16 项（含每项 512 位 store 合并数据和 64 位字节使能）和一个 512 位暂存槽；WB 8 项（行地址 + 512 位数据）、`head`/`count`/`send`；响应暂存。

## 5. 一拍内的数据流

### 5.1 第一级（`dcache_s1`）

1. 每口选请求：`real_v`（`mem_route` 给的）> 隐藏重试寄存器（`use_pend`）> 第二级这拍判为 bank 冲突的那个（`use_new`）；`blocked`（该口上一个响应还没发布）时不发隐藏重试。
2. bank 授权（见上）。填充快照占用它所在的 bank：新行进入第二级（`fill_snap`）时占，同一行已在第二级且这拍写完则不占。
3. 预取探测：第一个没有请求的 load 口，且预取队列头的 bank 这拍没被占，就送出探测（`pf_taken`）。
4. 寄存：`slot_valid/addr/id/...`、`slot_replayed = req_v & ~grant`、填充快照（这拍进入的填充行和同拍 store 合并进快照的数据）。

### 5.2 第二级 load 口（`dcache_s2_ld`，读的是第一级寄存器和阵列）

对每个被授权的 load，优先级：WB 转发（`byp_valid`）> 缓存命中（更新 PLRU、返回数据）> ICache 探测（只查，返回 CONFLICT，不分配）> 已有 MSHR 项（MSHR_HIT）> 无空项（MSHR_FULL）> 分配新项（MSHR_HIT，之后重发时命中）。MSHR 空项数按口顺序记账（`used[]` 链：`free_in > used[i]` 才能分配），store 口分到的是 load 口用剩的（`free_rem = mshr_free - ld_alloc_cnt`），预取探测分到的是再剩的（`pf_free`）。命中预取行的第一次使用清该行的 pf 位，并作为预取训练事件。

### 5.3 第二级 store 口（`dcache_s2_st`）

优先级：(1) 与这拍到达的填充请求同一行：HIT，store 合并进填充快照（`mrg_en`）；(2) 缓存命中：HIT + 写字 + PLRU；(3) 未命中：WB 合并成功 → HIT；WB 合并 busy → CONFLICT；已有 MSHR 项 → HIT（合并）；没有空项 → MSHR_FULL；否则分配 → HIT。

### 5.4 填充（`dcache_s2_fill` + `dcache_mshr`）

MSHR 的暂存槽里有一行（`fr_valid`）→ 与项里已合并的 store 字节覆盖后成为 `fr_data`（`dcache_resp` 可能再合并等待中的 store）→ 第一级把它拍成快照 `s2f` → 第二级选牺牲路（已有同 tag 的路则用它）→ 牺牲行脏且 WB 有空位：写回 WB 并填充；脏但 WB 满：本拍不填充也不确认，快照保持，下一拍重试（`fill_hold`）。填充成功给 MSHR 发 `fill_done`，MSHR 释放该项，同时 `mshr_fill` 通知 LSU / 路由块。

### 5.5 AXI 侧

- MSHR：被接受的读请求标 issued；响应 id 对到项号，非 `nofill` 的进暂存槽，`nofill`（只进 LLC 的预取）的直接丢弃并释放该项（`release_event`）；`ax_resp_ready` 在暂存槽空闲时为 1。
- WB：写请求由队头产生，B 响应弹出队头（写响应 ready 恒为 1，见 [core_tile.md](core_tile.md) 的 `m_wr_resp_ready[0]`）。

### 5.6 响应发布（`dcache_resp`）

第二级的原始响应经"填充转发"后组合直通发布到 `mem_route`（原 `TICKS=16` 多拍暂存与 `phase0` 已于 `rtl/tapeout-hier` 删除）。

## 6. 关键路径与深度

depth: 123 层（子模块拆测最深 `dcache_mshr` 123 层，其余 `s1`/`s2_*`/`wb`/`resp` 为 13–49 层，整块超 64G RSS，2026-11-20，`SYNTH_ABC="strash;balance;map" SYNTH_NO_MEMPRIO=1`，见 09-synthesis-report 第 12.2.1 节）。从代码读出的，未综合验证，最长的组合链大致有：

- **第二级 load**：第一级寄存器的地址 → bank 号 → 16 选 1（4 路 tag 和数据）→ tag 比较 → `ttg_first_set` 选命中路 → 命中数据 → `dcache_resp` 转发 → `mem_route` 的响应分流 → LSU；
- **MSHR 记账链（EXP-075 已重构）**：`dcache_s2_ld/st` 与 `dcache.sv` 用并行 6-bit 前缀 `ttg_popcount` 替代原 6 级串行 MSHR 余量行波链；`dcache_mshr_alloc` 直接复用 `dcache_mshr` 的 `exist_oh = find_oh & ~rel` 删除重复 48×26b CAM；`dcache_mshr` 的 `ax_req_*` / `ax_resp_ready` 与 `dcache_wb` 的 AXI 写发射改由寄存态驱动，与 Stage 2 分配/追加解耦（同步 `MSHR.cpp` / `WriteBuffer.cpp`）。
- **28nm 历史工艺 真实 SRAM Tier 1（`0.50 ns`，2026-11-30 EXP-075）**：`dcache` WNS **`−1.46 → −1.19 ns (+0.27 ns)`**、关键路径 **`55 → 48` 级**、TNS **`−145,084 → −121,750 (−16.1%)`**，新顶路径下沉至 `acc_line → u_data_sram` 物理 bank 访问。
- **第一级 bank 授权**：7 个槽两两比较 bank 号和优先级键；
- **响应转发**：AXI 响应 → 暂存槽 → `fr_data`（叠加项内 store 字节）→ `dcache_resp` 叠加等待中的 store → 快照；这条在 TICKS = 1 时与第二级的 load 响应都落在同一拍里。

## 7. 与模型的差异和取舍

- **模型不带数据，RTL 带**：模型的 `DcacheArrays` 只有 tag / valid / dirty / pf / PLRU，数据从功能内存取（`MemRouteBlock::comb_response` 里 `tbhook::mem_read`）。RTL 把 512 位行经过阵列、MSHR 项（store 合并数据和字节使能）、暂存槽、填充快照、WB 项传递，load 返回的是真实数据。这部分是 RTL 独有的，不影响周期，由整核逐提交对拍功能模型来验证。
- **bank 冲突检查**：模型有 `check_data_bank_access`（调试用，同拍同 bank 两个访问会中止）；RTL 在 `dcache_arr` 里用仿真断言做同样的事。
- **`dcache_cover`**：RTL 独有的仿真覆盖点，无硬件。
- **响应暂存与节拍**：`dcache_resp` 原为 16 倍频结构，已于 `rtl/tapeout-hier` 删去 `cpu_phase0`/`phase0` 死端口与多拍暂存寄存器，简化为纯组合直通转发；模型对应 `RealDcache::drive_response`。
- **MSHR / WB 的相位解耦（EXP-075）**：模型与 RTL 均将 AXI 侧请求输出（`ax_req_*` / `ax_resp_ready`）前置至 Stage 2 分配/追加之前、仅依赖拍初/A 段寄存态驱动，切断 Stage 2 组合链直穿 AXI 通道。
- **`mshr_count`**：模型有这个计数器，RTL 不存，用 `valid` 位的 popcount 代替（文件头注释）。
- **脏牺牲行 WB 满的处理**：模型和 RTL 一致：本拍不填充、不确认，快照保持；模型代码注释里写"当作干净行覆盖"，但 `dirty_info.valid = false` 并且 `fill_write_.valid = false`，实际行为是不填充，没有数据丢失。
- **ICache 探测的数据**：模型的探测返回走 `MemRouteBlock` 从功能内存取；RTL 返回的是缓存阵列里的 64 位字（由 `mem_route_resp` 选出 32 位），行为在命中时等价。
- **预取器**：模型的 `DataPrefetcher` 是 `RealDcache` 的成员（`pf`），没有单独调度；RTL 拆成 `dcache_pf`（见 dcache_pf.md）。
- **模型里有、RTL 里没有的**：性能统计（`perf_replay`、`PfStats`、`sample_perf`）、`getenv` 调试、功能预热接口 `warm_access`、`llc_warm_set` 等（快速预热用，RTL 没有）。

- **门禁**：`scripts/fm_gate.sh` 78/78 PASS，每条提交对比功能模型，周期对 `scripts/ref_cycles.txt`（`scripts/regen_refs.sh` 由模型默认配置生成）。其中与 dcache 直接相关的有 `dcache-conflict-writeback`、`dcache-mshr-pressure`、`pf-stress`、`memory-stress-small`、`memory-boundary`、`directed/memspec_*`。
- **定向程序（需要用 Homebrew LLVM 构建，不在 77 个里）**：`tests/dcache/wb-burst.c`、`wb-flood.c`、`wb-merge.c`，用 `scripts/build_dcache_tests.sh` 构建，覆盖写回缓冲突发、洪泛、store 合并进 WB 项和 load 从 WB 转发。
- **覆盖点**：`dcache_cover.sv` 的 29 条 `cover property`（仅仿真）。
- **断言**（仅仿真）：`dcache_arr` 的"每拍每 bank 只有一个请求者"、`dcache_resp` 的"响应暂存不会被同口新响应覆盖"。
- **Linux 整核门禁**：`scripts/linux_gate.sh`（逐提交对拍 + PMU 序列对比 + 登录提示）。
- **Lint**：`scripts/lint_chip.sh`。
- **没有 dcache 的模块级独立测试**（没有把模型和 RTL 单独对拍的测试台）。**待补**：dcache 模块级随机请求流对拍（含 bank 冲突、MSHR 满、WB 满、填充与同行 store 同拍）。

## 9. 参数与开关速查

`DCACHE_SETS_NUM`、`DCACHE_WAYS_NUM`、`DCACHE_LINE_SIZE`、`DCACHE_WORD_NUM`、`DCACHE_*_BITS`、`DCACHE_BANK_NUM`、`DCACHE_SWB_ENTRIES`、`DCACHE_STORE_PORTS`、`DCACHE_MSHR_ENTRIES`、`DCACHE_MSHR_ST_POOL_ENTRIES`、`DCACHE_WB_ENTRIES`、`LSU_LDU_COUNT`、`XLEN_BITS`（`ttg_cfg_pkg`）。`ttg_cfg_pkg.sv` 由 `make cfg`（`harness/tools/gen_cfg_pkg.py`，从 trace-model `include/config.h`）生成，不手改。

## 10. 变更记录

- 2026-12-28（`rtl/a1-l1d-utag-v2`，A1-v2：15-bit `utag` + Cycle-3 纯 FF Track 2 PA 核验）：
  - 在 Wave 9 `T7` 基线之上演进 A1 Scheme A：① `DCACHE_UTAG_BITS = 15` 填满 `4 × 256×64` `u_utag_sram` 全部 16b/路（`{uvalid, utag[14:0]}`，0 额外宏共 50 宏，962 窗 SPEC 实测 `utag` 准确率 **`99.99896%`**，误预测率仅 `0.00104%`，较 v1 降低 `4.7×`）；② 将 Cycle 2 Track 2（DTLB PA 核验、`u_wb` 旁路、`u_mshr` 查表/分配、`fr_word` 填充转发、`utag_rep_q` 修复、PLRU/PF 更新）全部切入新增纯 FF 流水级 `dcache_s3_ld.sv`（`s2s3_q[NLD]` 仅在 FF D 端锁存 `dtlb2dc_ok/pa` 与 `u_tag_sram` 读输出，`tlb_mmu → dcache` 组合路径归零）；③ `dcache_s2_st` 升级为 MSHR 分配优先级 0 切断 `u_ld → u_st → u_swb`；④ 恢复首遍 `!pa_known` 隐藏 bank 冲突重试并经 `wb_fwd_q` 恢复 `fr_word` 填充转发，同时在 `dcache_s1` 去耦 `blocked` 出 `ff_bank`/`req_bank`/`s1_ld_data_set` 并纯 FF 化 `rty_valid_q` 消除全部 `u_tag_sram → u_data_sram/ADR` 跨 SRAM 路径；⑤ 新增 `s3_resp_{valid,id,replay,verify_fail,utag_misp}` 侧带支撑 LSU Cycle 3 晚核验。
  - **全量验证与 12nm DC（4C 标准 `compile_ultra` + DRC，`0.667 ns`, `ULVT=0`, `real` 50 宏）**：`lint` 0 告警/`0 VER-721`、`a1_utag_eq` 5/5 sim+synth+5/5 FI、`SBY` 12/12、`CEC` 36/36+13/13 FI、`fm_gate` **92/92（0 周期差）**、`act_gate` **174/174**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS**；`dcache` WNS **`−0.23 ns`**（较 v1 `−0.29 ns` 提升 `+60 ps`，TNS `−12,946.7 → −9,701.3 ns`，面积 `301,575.5 µm²`，仅 `u_arr/n8341` `1/1` DRC）；`dtlb2dc_* → all_outputs` = **`No paths`**、`dtlb2dc_ok/pa → FF D 端` = **`0.16 ns`（`+0.43 ns` MET）**、`u_data_sram → ld_resp_data` = **`0.51 ns`（`+0.06 ns` MET）**。
- 2026-12-28（`rtl/w10-memsys-ptw-a3b-a7`，Wave 10 `W10-B2` `A7` `dcache_mshr` 动态 8 项 store 合并数据池，同步 `trace-model` `config.h` / `MSHR.cpp` / `RealDcache.cpp` / `DcacheConfig.h`）：`config.h` → `make cfg` 导出 `DCACHE_MSHR_ST_POOL_ENTRIES = 8`（`ST_POOL_W = 3`, `ST_POOL_CNT_W = 4`）；`dcache_mshr.sv` 用动态 8 项池 `st_pool_data_q[8][511:0]` + `st_pool_strb_q[8][63:0]` + `st_pool_valid_q[7:0]` + `n_st_pool_q[3:0]` + `mst_id_q[16][2:0]` 替换原静态 16×576b `mdata_q`/`mstrb_q`（净减 `4,548` FF，`fr_data` 读多路器由 16:1 减半为 8:1，`pipe_data_q` 扇出减半），新增纯 FF 输出 `st_pool_free`（扣除 `pipe_valid_q[NLD]`）与 `find_st_dirty`（标识命中项或 `pipe_req` 是否已持有池槽）经 `dcache.sv` 接至 `dcache_s2_st.sv`；`dcache_s2_st.sv` 在 `find_hit && !find_st_dirty` 或新分配 `!find_hit` 且 `st_pool_free == 0` 时返回 `REPLAY_MSHR_FULL`（不计入 `cand_out`，确保不阻塞同拍预取与纯 load MSHR 分配），`fill_done` 释放脏 MSHR 时同步回收对应池槽并清 `mdirty_q`；新增全套池一致性 SVA（槽计数、一对一映射、无泄漏、无溢出、`fill_rel` 互斥）。**实测验证**：`tests/w10_memsys_eq`（`tb_mshr_a7_eq` 100k 拍 `sim`+`-DSYNTHESIS` + 2/2 FI 捕获）、`doc_lint` 0 错、`lint.sh`（42 dirs+chip+soc）0 告警、`cec_check --all` 36/36 + 13/13 FI、`SBY` 12/12、8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（0 周期差）**、`act_gate` **174/174 PASS**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS**；12nm 商用工艺 9T 4C DC A/B（`0.667 ns`, `ULVT=0`, 标准 `compile_ultra` + DRC，`0 VER-721`）：独立 `dcache_mshr` Area **`25,788.9 → 18,132.1 µm²`（`−7,656.9 µm²` / `−29.69%`）**、Seq FF `11,402 → 6,854`（`−4,548`）、Dynamic Power `56.15 → 35.39 mW`（`−20.76 mW` / `−36.97%`）、DRC **`0/0`**；整模块 `dcache`（`real` 46 宏）Area **`284,614.0 → 276,790.4 µm²`（`−7,823.5 µm²` / `−2.75%` 总面积 / `−5.73%` 逻辑面积）**、Seq FF `59,462 → 54,914`（`−4,548`）、Comb Cells `−13,334`、Dynamic Power **`345.41 → 323.73 mW`（`−21.69 mW` / `−6.28%`）**、`R2R WNS` `−0.180 → −0.180 ns`（0 退化）、TNS `−7,587.13 → −7,365.05 ns`（`+222.1 ns`）。
- 2026-12-27（`rtl/w9-div-l2mshr-t6t7`，Wave 9 `T7` 严格 0-cycle `l2_cache ↔ dcache_mshr` 跨接缝组合回环消除）：`dcache_mshr.sv` A3 段重构——① 共享 `find_line_eq` 并利用架构不变量 `rel_nf[e] |-> issued_q[e]` 与 `discard_spec_q[e] |-> (syn_wait_wb_q[e] || dirty_evict_seen_q[e])`（均附仿真 SVA），将未发射候选集合简化为纯 FF 表达式 `send_base = valid_q & ~issued_q & ~syn_wait_wb_q & ~discard_spec_q & ~dirty_evict_seen_q` 并将需求提升掩码与 `valid_a` 解耦，彻底切断 `ax_resp_valid`/`ax_resp_id`（`l2_cache/dc_r_q`）通往 `ax_req_*` 的组合回环；② 在 `send_base` 与需求提升结果上并行预选按“需求 > 预取”全序排列的 Top-2 候选 `(best1, best2)` 及其 `line`/`pc_hash`/`id`，晚到的 `ax_req_accepted`/`ax_req_accepted_id` 仅驱动单级 8b 比较 + 2:1 选通，彻底移出 `u_send_dem`/`u_send_any`/`u_ax_line`/`u_ax_pc` 链（附仿真 SVA 逐拍核对 `ax_req_*` 与原始 `send_in` 公式 100% 位级等价）。验证：`tests/w9_div_l2mshr_eq`（`tb_mshr_eq` 100k 拍 × 2 `sim`/`-DSYNTHESIS` + FI 捕获）、`lint` 42 dirs+chip+soc 0 告警、`cec_check` 36/36 + 13/13 FI、`SBY` 12/12、8T `fm_gate` **92/92 PASS（0 周期差）**、`linux26` **26/26 PASS（`PMU_CMP=1`, `SVA=1`, 0 差）**。12nm 商用工艺 4C DC A/B（`0.667 ns`, `ULVT=0`, 标准 `compile_ultra` + DRC）：独立 `dcache_mshr`：`ax_resp → ax_req` **`0.65 ns → No paths`（100% 切断）**、面积 `25,662.93 → 25,455.36 µm²`（**`−207.57 µm²` / `−0.81%`**）、`0/0` DRC；整块 `dcache`（46 实宏）：`mshr_resp_valid/id → mshr_req_*` **`0.75 ns → No paths`（100% 切断）**、DRC **`1/0 → 0/0`**、面积 `283,560.29 → 283,608.03 µm²`（`+47.74 µm²` / `+0.017%`）。
- 2026-12-26（`rtl/pf-setassoc-rtl`，L1/L2 预取升级包）：`dcache.sv` 新增输入端口 `ext_pf_near_full`（来自 `l2_cache` `ext_pf_q[32]` 近满背压 `cnt >= 28`，经 `core_tile` 连入）并向 `u_pf` 透传 `rst_sw_addr`、`sram_cfg` 与 `ext_pf_near_full`（支撑 `u_pf/u_hist` 内新增 2 颗 `64×64b` 1RW RF，总宏数 `44 → 46`）；详见 `dcache_pf.md`。
- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`dcache_pkg` / `dcache` / `dcache_s1` / `dcache_arr` / `dcache_s2_ld` / `dcache_s2_st` / `dcache_s2_fill` / `dcache_mshr` / `dcache_wb` / `dcache_wb_find` / `dcache_pf*` 全面参数化至 `PA_BITS = 36`、`DCACHE_TAG_BITS = 24`（`PA[35:12]`）、`LINE_W = PA_LINE_BITS = 30`（`PA[35:6]`）；`dcache_arr` 6 份复制 Tag SRAM 由 `256×80` 扩宽至 `256×96`（`MASK_W = 4`，每路 24b Tag），在 `` `ifdef SYNTH_SMIC12_SRAM `` 下通过 `ttg_sram_1rw.sv` 组合映射为 `2 × 256×64` 1RW SRAM 宏（未来单宏规格 `256×96`）。
- 2026-12-26（`rtl/zfa-zihpm`，`Zihpm` L1D HPM 事件输出，零 CMO）：`dcache_s2_ld.sv` 导出 `dem_hit[NLD-1:0]`，`dcache.sv` 新增 1 拍寄存输出 `pmu_dc_ld_hit_q[2:0]`（`popcount(dem_hit)`）与 `pmu_dc_ld_miss_q[2:0]`（`popcount(acc_miss)`），接至 `core_tile` → `core_top` → `pmu_ev_core` 事件 41/42。
- 2026-12-25（`rtl/w75a-dcache-wb`，Wave 7.5 `W7.5-A` 严格 0 周期 `dcache_wb` + S2→LSU 旁路 + `dcache_s1` 内部时序墙切割）：
  - **`dcache_wb.sv` / `dcache_wb_find.sv`（0 周期）**：① 以纯 FF 8×8 严格年轻矩阵 `younger_q`（对角恒 0，56 FF，带 SVA 逐拍核对环序与 `$onehot0(byp_oh/mrg_oh)`）替代 `lt_head_q` / `lt_head_a` 与双 `ttg_first_set` 串行优先级树，将最年轻命中选择压为单级年龄过滤 `raw_m[e] && !(|(raw_m & y_mask))`；② `hit = |raw_m` 彻底与年龄仲裁解耦（缩短 `byp_hit -> ld_resp_retry/replay/u_pf`）；③ load 旁路按项并行用 3 位 `byp_word`（`line_word`）提取 64b 字，再经 4×16b 切片 `ttg_onehot_mux` 由 `byp_oh` 在根部选择。
  - **`dcache_s2_ld.sv` / `dcache_resp.sv` / `dcache.sv`（0 周期）**：① 将每路 SWB 字节合并改写为按路按字节连续 `assign`（打包 `merged_way_data`，避免 `always_comb` 读 2D 非打包数组，确保 Verilator 8T MTask 安全）；② 4×16b 切片 4:1 `ttg_onehot_mux` 输出 `hit_data`（拆分 `hit_sel` 扇出 64→16），并行计算 `fr_word = line_word(fr_data, slot_addr[i][5:3])` 并经 `cache_or_fwd = hit_data | ({DW{fwd_sel}} & fr_word)` 合入，根部仅留单级 2:1 `resp_data[i] = sel_wb ? byp_data[i] : cache_or_fwd` 将 WB 旁路推至输出口前 1 门；③ `dcache_resp` 对 `pub_ld_data` 零门直通（保留 `pub_ld_replay = REPLAY_HIT` 并附仿真 SVA 逐拍校验 `ld_data == line_word(fr_data, ...)`），消除 `u_arr/u_tag_sram -> u_ld/resp_replay[1] -> u_resp/fwd_en -> 8:1 line_word` 长尾。
  - **`dcache_s1.sv`（0 周期）**：① 用打包 `req_bank_oh` 配合严格全序恒等式将 `s1_rd_bank_busy[b]` 改写为 `fill_occupies_bank || (!swb_preempt_mask[b] && (any_req_bank[b] || (b==0 && pf_head_valid && !(&req_v[NLD-1:0]))))`（带仿真 SVA 与原 `grant[j]` 环逐拍校验），彻底移除 `grant[0..3]` 跨口仲裁至 `u_swb` 路径；② 利用 Stage P1 仅在 `probe_syn_q.state == SYN_IDLE && !s2f_valid_q` 分支读取 `port_free[0]` 且此时 `s1_fs_en === fr_valid`（带 SVA），将 `port_free[0]` 改写为 `!fr_valid`，切断 `u_arr/fs_valid -> u_fill/fill_valid -> u_s1/probe_rd_en -> u_arr/probe_snap_wv_q` 假依赖环。
  - **实测结果**：
    - 单元测试：`tests/w75a_dcache_wb_eq/run.sh`（`tb_wb_eq` 150k 拍含 wrap=78k / dup_hit=60.6k / full_pop_push=33.1k / all4_simul=10.4k + `tb_s2_resp_eq` 100k 拍 + `tb_s1_bank_eq` 100k 拍，350k 拍 × sim/synth 0 差异 + **5/5 故障注入命中**）、`tests/w7a_dcache_eq/run.sh` 全过 + 5/5 故障注入、`tests/l1d_vipt_eq/run.sh` Tests 1–5（`dcache`+`mem_route`）5/5 PASS（Test 6 `lp_wcb` 为 `2f14a21` 遗留未连 `.head_oh_q`）。
    - 全门禁（`eda_run_gate.sh`，`compute-node`）：`doc_lint=0`、`lint=0`（42 目录 + `lint_chip` + `lint_soc`）、8T `fm_gate`（`FM+SVA+ASSERT+XINIT`）**PASS 82 FAIL 0（0 周期差）**。
    - 12nm 商用工艺 Tier-2c 8C `dcache` DC A/B（`ULVT=0`, `0.667 ns`, `real` 38 宏, Wave 6 char `CHAR_TCL_MISSES=0`, `SEC-50=0`, 基线 `759cfba` `out_r2` vs 候选 `out_cand4`）：WNS **`−0.45 → −0.44 ns`（`+0.01 ns`）**、`reg2reg` WNS **`−0.44 → −0.43 ns`（`1.05 → 0.99 ns`，`probe_syn_q → u_arr/probe_snap_wv_q` 清零）**、TNS **`−19,039.74 → −18,227.54 ns`（`+812.20 ns`）**、总面积 **`256,667.06 → 256,027.20 µm²`（`−639.86 µm²`, `−0.25%`）**、DRC `1/0`（改动模块 `u_wb`/`u_ld`/`u_s1`/`u_resp` 均为 **`0/0`**，仅未改动 `u_pf/u_tab` 1 条 `<5 ps` 舍入边界）、Top-100 `ld_req_valid → u_swb` **`68/100 → 0/100`**；PT CCS（`0.667 ns`, `out_delay=0.24/0.45/0.46`）：`u_wb → ld_resp_data` 逻辑深度 **`22 → 14` 级**（`u_ld + u_resp` 压缩至 2 门 `65 ps`，因 char `ld_resp_data` `out_delay≈0.17 ns` 低于 `ld_req_addr[3]` WNS 且 `crit_range=none` 保持 RVT V0P5 `0.86 → 0.853 ns`），`u_arr → ld_resp_data` **`0.86 → 0.799 ns`（`−61 ps`）**、`u_mshr → ld_resp_data` **`0.83 → 0.822 ns`**、`u_wb → ld_resp_retry[3]` **`0.58 → 0.545 ns`（`−35 ps`）**；独立 4C LVT `dcache_wb` DC A/B（`0.667 ns`, `in=0.11`, `out=0.30/0.40`, `0/0` DRC）：`byp_line → byp_data` **`0.4487 → 0.4301 ns`（`−18.6 ps`）**、`byp_word → byp_data` **`0.4391 → 0.4261 ns`（`−13.0 ps`）**（`dcache_wb` + `u_ld` + `u_resp` 组合到达 `~0.50 ns`，较 Wave 6 `core_tile` `0.86 ns` 留出 `~360 ps` 结构余量）。
- 2026-12-24（`rtl/w7a-dcache`，Wave 7 `W7-A` 严格 0 周期 S1/arr 与预取器去重时序切割）：
  - **`dcache_arr.sv`（0 周期）**：移除 S1 侧 `rd_valid_q` / `rd_pf_q` 预寄存与 `20×8b` `pfc_clr` 前递比较器，改为在 S2 直接由纯 FF `rd_set[k]`（`slot_va_q`/`slot_addr_q`）经平衡 4 色 × 64:1 树读纯 FF `valid_q` / `pf_q`（store 槽 `rd_pf` 恒 0；附仿真 SVA 与旧 S1 锁存值逐拍等价核对）。彻底消除 `exu → lsu → dcache_s1 → u_arr/{rd_pf_q, rd_valid_q}` 晚期 256:1 mux 路径（Wave 6 Wall #5a，`1.0726 ns`），S2 内 `valid_q`/`pf_q` 读早于 Tag SRAM + 20b 比较且节省 40 颗触发器。
  - **`dcache_s1.sv`（0 周期）**：在 `g_ld_rset` 中提取与 `ld_req_valid[i]` 无关的 `non_real_set`，将 `ld_req_valid[i] → s1_rd_set[i]` 压缩为单级 2:1 mux。
  - **`dcache_pf.sv`（0 周期）**：见 `dcache_pf.md`（Wave 6 Wall #3 `head_taken → reqq` 去重解耦）。
  - **实测结果**：`tests/w7a_dcache_eq/run.sh`（`tb_arr_pf_eq` 50k 拍 86,648 次校验 / 1,659 次同组 `pfc_clr` 碰撞 + `tb_pf_reqq_eq` 50k 拍 + `dcache_pf_eq` 100k×2 种子 sim/synth + 4/4 定向故障注入）全过，`tests/l1d_vipt_eq/run.sh --with-faults` 6/6 + 3/3 故障注入全过；`doc_lint` 0 错误、`lint.sh` 42 目录 + `lint_chip` + `lint_soc` 0 告警、8T `fm_gate`（FM+SVA+ASSERT+XINIT）**82/82 PASS 且 0 周期差**。12nm 商用工艺 Tier 2c DC（`ULVT=0`, `8C compile_ultra` 含 DRC, `0.667 ns`, `real` 38 宏, Wave 6 char `CHAR_TCL_MISSES=0`）：`dcache` WNS **`−0.47 → −0.45 ns`**（内部 CPL `0.11 ns`）、TNS **`−20,939.14 → −16,038.48 ns`（`+4,900.66 ns`, `−23.4%`）**、面积 **`256,479.8 → 256,309.9 µm²`（`−169.9 µm²`, `−0.07%`）**、`DRC=2/1`；Top-100 中 `u_pf` = **`0/100`**、`rd_pf`/`pf_q` = **`0/100`**、`rd_valid`/`valid_q` = **`0/100`**。
- 2026-12-20（`rtl/w5d-dcache-pf`，Wave 5 `W5-D` 0 周期 S1/arr 关键路径解耦）：
  - **`dcache_s1.sv`（0 周期）**：① 提前因子化互斥优先级标志 `is_p3_probe` / `retry_first` / `is_new_ld`，用 3 项布尔式替换 `key[j] < key[i]` 数值比较器；② 利用数学恒等式 `fill_occupies_bank || swb_preempt_mask[0] || (∃j: req_v[j] && req_bank[j]==0)` 将 `pf_bank_busy` 与 `grant[0..3]` 解耦；③ 利用 `s1_rd_en[i]==0` 时 `s1_rd_set[i]` 为无关项，将 `g_ld_rset` 的 `s1_rd_set[i]` 简化为 `ld_req_valid[i] ? ld_req_va[i] : (retry_first[i] ? ff_set : pf_head_set)`（附仿真 SVA），彻底切断 `ld_req_va[0][3] → bank_arb → pf_sel[2] → s1_rd_set[2] → u_arr/{rd_valid_q, rd_pf_q}` 跨口路径。
  - **`dcache_arr.sv`（0 周期）**：将 `valid_q` / `pf_q` 256:1 读多路器显式拆分为 4 色 × 64:1 平衡两级树，并使 `pfc_clr` 掩码与 `pf_q` 读树并行计算后再做单级 `~pfc_clr` 屏蔽。
  - **实测结果**：`lint.sh` 42 目录 + `lint_chip` + `lint_soc` 0 警告/0 错误；`l1d_vipt_eq --with-faults`（3/3 故障注入）、`tb_s1_b0`（2/2 故障注入）、`tb_swb_eq`/`tb_mshr_eq`（50k 拍 0 差）、8T `fm_gate`（`FM+SVA+ASSERT+XINIT`）78/78 PASS 且与 `trace-model` `exp/w5d-dcache-pf` 78/78 逐拍 0 差。12nm 商用工艺 Tier 2c DC（`ULVT=0`, `0.667 ns`, `CHAR_TCL_MISSES=0`）：`ld_req_va` 自 `timing_max.rpt` 清零（原 Top 2 `1.08 ns`），`u_pf/fill_r_line_q → u_hist/srchq_q` 自 Top 25 清零，TNS `−18,172.59 → −16,504.59 ns`（`−9.2%`），`Buf/Inv` 面积 `5,998.0 → 5,918.0 µm²`，总面积 `256,089.4 µm²`（`+0.12%`），`DRC=2/0`；新暴露顶层内部 `reg2reg` 为 `u_tstride/p1_q[per] → p2_q[ts_off]`（`1.07 ns`）与 `u_s1/probe_syn_q → u_fill/fill_valid → probe_p0_q[pa_line]`（`1.06 ns`），见交接摘要建议。
- 2026-12-18（`rtl/w3c-dcache-ptw-timing`，Wave 3C 时序墙消除 W5 / W13A / W16c）：
  - **W5A（`dcache_swb.sv`，0 周期）**：将 `pick_oh_q[WBANKS]`、`pick_any_q[WBANKS]`、`preempt_want_c_q[0..NST]` 与 `full_preempt_c_q[0..NST]` 预寄存于时钟沿（带仿真 SVA 与原始 `valid_q`/`bmask_q` 重算逐拍核对），`preempt_mask` / `st_swb_full` / `wr_*` 改由纯 FF 直驱，彻底切断 `dcache_swb ↔ dcache_s1` 组合乒乓环。
  - **W5B（`dcache.sv` / `dcache_swb.sv` / `dcache_s2_fill.sv` / `dcache_arr.sv`，0 周期）**：① `dcache_s2_fill` 直出 4b 独热 `fill_way_oh`；`dcache_arr` 利用 `fw_en |-> (!data_re_b && !swb_wr_en[b])`（带 SVA）将 32 颗 Data SRAM 的 `ADR`/`D`/`WEM` 彻底与 `u_tag_fs_sram` 解耦（仅 1b `WE`/`ME` 受 `fw_way_oh` 门控）；② `dcache.sv` 将 `swb_evict_set`/`swb_evict_way` 改由纯 FF `probe_syn.state == SYN_EVICT_S2` 选择，且 `dcache_swb` 改为纯 FF 独热 `ev_hit_oh` + `ttg_onehot_mux` 与 Data SRAM 读并行完成 512b 合并，彻底切断 `u_tag_fs_sram → u_swb → u_wb/data_q`。
  - **W13A（`dcache_mshr.sv`，0 周期 + SVA 守护）**：① 从 `resp_match` / `take_{disc,nf,h}` 移除同拍 `acc_e`（L2 命中延迟 ≥ 4 拍，同拍 AR 接受与同 ID R 返回架构不可能，带 SVA 守护），改以纯 FF `valid_q/issued_q/discard_spec_q/nofill_q` 按 `ax_resp_id` 索引，切断 `l2 → dcache_mshr → {dcache_s2_ld, l2/up_r_ready}` 链；② 预寄存 `n_valid_q`（带 SVA），`free` 改为并行纯 FF `free_no_nf`/`free_with_nf` 经 `take_nf` 单级 2:1 mux 输出，与 `rel_nf` 解耦。
  - **W16c（`dcache_pf.sv` / `dcache_pf_tstride.sv`）**：见 `dcache_pf.md`。
- 2026-12-18（`rtl/lsu-micro-wcb`，Opt-4B Store 口裁剪 `3→1` + SWB `8→4` + `DC_ST_NOBANK=1`）：`dcache_pkg` 切至 `NST = DCACHE_STORE_PORTS = 1`、`NSLOT = 5`、`SWB_N = DCACHE_SWB_ENTRIES = 4`、`PROBE_PORTS = 2`，删除 `st2_t` 与 `line_merge_n` 改用 512b/64b 直接按字节合并；`dcache_arr` 裁剪 2 颗 `256x80` 1RW 宏 Tag SRAM（总宏数 `40 → 38`）；`dcache_s1` 移除 store 8-bank 冲突仲裁（`grant[NLD] = req_v[NLD] && !fill_occupies_bank && !st_swb_full`，且 store 不置 `s1_rd_bank_busy`、不阻挡 `pf_bank_busy`）；`dcache_swb` 简化为 4 项单口 2:1 字节合并；`dcache_mshr` / `dcache_wb` 同步简化为单口 512b/64b 合并。
- 2026-12-17（`rtl/pf-timely-berti`）：`dcache.sv` 新增向 `u_pf` 的 `s2_pf_alloc_v`/`s2_pf_alloc_line` 精确 L1 预取 MSHR 分配事件连线（`u_pf` 内打 1 拍寄存，零 S2 关键路径影响）并透出 `u_pf` 纯 FF 侧带 `ext_pf_valid`/`ext_pf_line` 至 `core_tile` → `l2_cache`（L1 MSHR 保持 16 项不变）。
- 2026-12-15（`rtl/tapeout-hier`）：删除 `dcache` / `dcache_resp` / `dcache_cover` 中恒为 `1'b1` 的死 `cpu_phase0` / `phase0` 端口与 `TICKS=16` 多拍暂存寄存器（`dcache_resp` 简化为与 `phase0 === 1'b1` 100% 逐拍代数等价的组合前递/发布）；`dcache` / `dcache_arr` 贯通带默认值的 `sram_cfg` 端口。
- 2026-12-05（EXP-086 Wave 7 `dcache` 全模块 10 刀时序收敛，同步 `trace-model` `MSHR.cpp` / `RealDcache.cpp` / `DataPrefetcher.h`）：① `dcache_swb.sv`（0 周期）：`wr_set/wr_way/wr_data/wr_strb` 改由 `pick_oh` 经 `ttg_onehot_mux` 直接驱动（与 `s1_rd_bank_busy` 解耦），`st_swb_full` 预计算 `preempt_want`/`st_swb_full_preempt` 仅留单级 2:1 mux；② `dcache_mshr.sv`（同步 `MSHR.cpp`）：`fr_valid`/`fr_*` 改由寄存态 `hold_valid_q`/`hold_id_q`/`hold_data_q` 驱动（AXI R 响应 1 拍寄存，切断 `nofill_q/take_h` 直穿 S1/SWB），`exist_oh`/`u_alloc` 改用 `valid_a`（消除 `hold_id_q → fill_done → rel` 环）；③ `dcache_resp.sv`（0 周期）：`fen[i]` 增加 `!st_valid[i] && stv_q[i]` 门控（加 SVA `g_chk_st_fr`），切掉 `u_tag_sram → u_st/u_rk` 后死 512b `line_merge_n`；④ `dcache_s1.sv`（同步 `RealDcache.cpp`）：`fill_occupies_bank` 改为纯 FF `fr_valid || s2f_valid_q`（切断 `s2f_line_q → u_arr → u_fill → u_s1 → u_swb` 0.49 ns 链）；⑤ `dcache_pf` 4 刀见 `dcache_pf.md`。12nm 商用工艺 1.5 GHz（`0.667 ns`, `dc-ultra-fast`, `real` 40 宏）DC：`dcache` WNS **`−0.63 → −0.41 ns`**（CPL `1.13 → 1.03 ns`，TNS `−26,252 → −17,453` **−33.5%**，面积 `277.0k → 278.6k µm²` +0.6%），SPEC06 386 点 **`2.3388 → 2.3274 (−0.49%)`**，`fm_gate` 78/78（0 周期差）、`soc_gate` 8/8、Linux 26/26 PASS。
- 2026-12-04（Wave 6，`rtl/timing-w6`，同步 `trace-model` `MSHR.cpp`）：① `dcache_mshr.sv` 新增 S2→S3 miss-only 流水寄存器（`pipe_*_q`），将 S2 缺失决策（`mreq_en`）与 S3 MSHR 分配/512b store 字节合并解耦；`free` 保守扣除 `popcount(pipe_valid_q)`，`find_hit` 并行查主表与 `pipe_*_q`（支持预取提升），`fr_valid` 在 `pipe_*_q` 含同行请求时暂缓 1 拍以确保 store 字节不丢；② `dcache_arr.sv` 预寄存 S1 `rd_valid_q`/`rd_pf_q`，`dcache_mshr_alloc.sv` 预译码 `line_eq` 并拍平每字节 `mdata_d` mux。SPEC06 386 点实测代价仅 `−0.04%` IPC。
- 2026-12-14（`rtl/l1d-vipt-rtl`，64 KiB 4-way VIPT L1D 方案 B）：
  - **20-bit 全 PPN Tag 与 `256x80` 1RW 宏 宏**：`ttg_cfg_pkg` 更新 `DCACHE_COLOR_BITS=2`、`DCACHE_TAG_BITS=20`（`PA[31:12]`）；`dcache_pkg` 固定 `LINE_W = 32 - OFF_W = 26`（`PA[31:6]`），新增 `COLOR_W = DCACHE_COLOR_BITS`、`PAGE_SET_W = SET_W - COLOR_W = 6`；`ttg_sram_1rw.sv` 新增 `DEPTH==256 && WIDTH>72` 分支映射至真实 12nm 商用工艺 `256x80` 1RW 宏（`8 × `256×80` 1RW 宏，40 颗宏总量 0 增长）；`dcache_s2_fill` 与 `dcache_wb` 用 `{tag[19:0], set[5:0]}` 重建 26b 物理行地址。
  - **VA[13:3] 并行索引 S1 + S2 `tlb_ok` 取消**：`dcache_s1` Load 口直接以 `VA[13:6]` 索引组、`VA[5:3]` 仲裁 word-bank（彻底解耦 DTLB→S1 关键路径）；bank 优先级升格为 `P3 探测 > Load 隐藏重试 > 普通 Load > Store 隐藏重试 > 普通 Store`；`slot_tlb_ok_q` 寄存于 S1→S2，`!slot_tlb_ok` 在 S2 静默取消（不发响应、不触发隐藏重试/MSHR/WB/PLRU/预取训练）；导出 `ld_resp_bconf` 供 `mem_route` 区分 S1 银行冲突同色步重试与 S2 MSHR/fill 碰撞。
  - **3 级纯寄存突发 3-Color Tag Probe（`P0 → P1 → P2`）+ 独立纯 FF `SYN_EVICT_S1/S2` FSM**：`dcache_s1` 内新增 `P0`（读纯 FF `mshr_probe_need_mask`、`inflight_mask`、`valid_q` 跳过空组，并前递 `fw_en` 保精确一致）→ `P1`（利用空闲非 Load Tag SRAM `{u_tag_fs_sram, u_tag_st_sram[0..1]}` 单拍突发读最多 3 色，Load Tag SRAM 0 新增 mux）→ `dcache_s2_fill` `P2`（并行 3×4×20b 比较仅写次拍 FF/MSHR，0 组合回路）+ `SYN_EVICT_S1/S2`（纯 FF `syn_blocks_banks` 互斥数据/Tag 阵列，脏同义行复用 `dcache_swb` `fs_evict_out` 合并脏字节并清 SWB、推入 `dcache_wb`，经 `dcache_arr` `syn_inval` 清槽）；`dcache_s2_st` 的 `to_fill` 直合通道受 `!syn_blocks_banks` 门控（`SYN_EVICT` 占 bank 不拍 `s2f` 时回退走 `find_hit → mreq_en` 合并进 MSHR，并加 SVA `(|mrg_en) |-> s2f_valid_d` 兜底防丢 store 字节）。
  - **脏驱逐竞态闭合与纯 FF AXI AR**：`dcache_s2_fill` 导出 `dirty_evict_valid/line`（覆盖常规 fill 脏驱逐与脏同义驱逐）及 `wb_has_mask`；`dcache_wb` 导出 `wb_valid_mask`/`wb_line_addr` 且在 `mshr_find_hit` 命中时抑制 WB 合并（`dcache_s2_ld` 同步抑制 WB 旁路）；`dcache_mshr` 维护每项 `{vcolor, probe_done, syn_wait_wb, discard_spec, dirty_evict_seen}` 与 `pipe_dirty_evict_seen_q`（并行化 `find` / 预取提升 / `Step 0` 分配元数据以压平组合深度），每拍窥探 `dirty_evict_valid/line`，`ax_req_*` 100% 纯 FF 驱动，`discard_spec` 无条件消费丢弃过期 R-beat。
  - **0 周期时序切割（G3 R2）**：① `dcache_s2_fill` 利用 `!(s2f_valid && SYN_EVICT_S2)` 结构互斥（加 SVA）由纯 FF `is_syn_s2` 直驱 `dp_line_fast`（切掉 `SYN_EVICT_S2` 20b tag 比较进入 `dirty_evict_line`）并直出 4b 独热 `fill_clear_oh`；② `dcache_mshr` 删除 `eff_line`，改为与 `u_alloc` 并行的纯 FF `de_match_ent`/`de_match_pipe` 比较并将 `issued_d`/`discard_d`/`hold_de_hit` 与 `u_alloc` 完全解耦，同时利用 `hold_valid_q` 不变量（加 SVA）将 `fr_valid`/`fr_vcolor` 改为纯 FF 直驱（切掉 `find_line → prom_e → fr_valid → u_swb`）；③ `dcache_swb` 维护 4b 独热 `way_oh_q`（用 `fill_clear_oh` 免 `XNOR2` 失效）并改为纯 FF 按 4 路并行预输出 `ld_byp_data/strb[NLD][WAYS]`，`dcache_s2_ld` 跳过 `ttg_first_set` 与 Tag 比较并行完成按路字节合并，最后由天然独热 `hit_in[3:0]`（加 SVA `$onehot0`）经单级 4:1 `ttg_onehot_mux` 直出 `hit_data`（彻底切断 `u_ld → u_swb → u_ld` 回环）。
- 2026-12-02（Wave 1c，`rtl/mem-timing-w1c`，0 周期变化）：`dcache_swb.sv` Step C 由 3 级串行 CAM + 空槽搜索 + 512b 字节写重构为并行 3 口 CAM + 3 对口间比较 + `ttg_pick_k(8, 3)` 空槽分配 + 并行 3 口 512b 展开 + 单级 4 选 1 字节合并（零 `trace-model` 改动）。
- 2026-12-04（EXP-084 核心时序收敛 Wave 5，0 周期变化）：`dcache_wb` 维护寄存态 `valid_q`/`head_oh_q`/`tail_q`/`tail_oh_q`/`lt_head_q`（带 SVA），导出 2 门 `has_room = ~(&valid_a)` 供 `dcache_s2_fill` 使用；`dcache_wb_find` 改为直接并行 8×26b 线地址比较 + 按 `lt_head` 拆分新/老两半并行双 `ttg_first_set`，彻底消除 `count_q → head_a → head+j → 8:1×26b mux` 串行链；load 旁路数据与 AXI head 读改用 `ttg_onehot_mux`。12nm 商用工艺 1.5 GHz（`0.667 ns`, `dc-ultra-fast`, `real` 40 宏）DC：`dcache` WNS **`−0.66 → −0.59 ns`**（CPL `1.27 → 1.20 ns`, `47 → 43` 级, TNS `−27,091 → −25,283`, 面积 `278.1k → 273.2k µm²` **−1.8%**）。
- 2026-12-01（EXP-076 Phase 1，`rtl/l2-l3-hier`）：L1D 阵列改造为 **8-bank `addr[5:3]` 双字交错真 6T 1RW + 8 项 Load 优先行合并写缓冲（`dcache_swb.sv`）**，删除旧 `dcache_bank.sv` 与假 1R1W 宏（SRAM 宏 **576 → 40 颗，−14.4×**，零 padding）；`dcache_s1` 增加填充写拍全 bank 互斥与寄存态 SWB 抢占/store 反压；`dcache_arr` 支持同拍同 set 多槽更新与每颗 1RW SRAM `!(re && we)` SVA；`dcache_s2_ld` / `dcache_s2_fill` 接入 SWB 按字节前递与驱逐合并。
- 2026-11-30（EXP-075 `mem_top` v2 时序优化）：① `dcache_s2_ld.sv` / `dcache_s2_st.sv` / `dcache.sv` 用并行 6-bit 前缀 `ttg_popcount` 替代 6 级串行 MSHR 余量行波链与双减法器（0 周期变化）；② `dcache_mshr.sv` / `dcache_mshr_alloc.sv` 复用 `exist_oh = find_oh & ~rel` 删除重复 48×26b CAM（0 周期变化）；③ `dcache_mshr.sv`（同步 `trace-model` `MSHR.cpp`）与 `dcache_wb.sv`（同步 `WriteBuffer.cpp`）解耦 AXI 读/写请求发射与 Stage 2 分配/完成组合链（`ax_req_*`/`ax_resp_ready` 直接由寄存态驱动）。Tier 1 `dcache`（0.50 ns / 真 SRAM）：WNS `−1.46 → −1.19 ns (+0.27 ns)`、关键路径 `55 → 48` 级、TNS `−145,084 → −121,750 (−16.1%)`。
- 2026-11-29 清理 D：去重（周期不变）。`dcache_pkg` 删除 `RP_HIT / RP_CONFLICT / RP_MSHR_HIT / RP_MSHR_FULL`（与 `memcpu_pkg::REPLAY_*` 同值，`dcache_s2_ld`、`dcache_s2_st`、`dcache_resp`、`dcache_cover` 改为按名导入 `memcpu_pkg::REPLAY_*`）和 `plru_touch / plru_victim`（与 `ttg_util_pkg::ttg_plru4_touch / ttg_plru4_victim` 同一函数，`if / else` 分支顺序相反，逐输入穷举对比 0 差异；`dcache_arr`、`dcache_s2_fill` 改用后者）。
- 2026-11-28 清理：删参数 `PF_EN`（`soc_top` / `chip_top` / `mem_top` / `dcache`，默认 1、没有脚本覆盖）及 `dcache` 的 `g_nopf` 分支，预取器固定实例化；删 `dcache_pkg` 的死函数 `line_merge`、`line_strb_n`、`apply_strobe`，改正 `CNT_W`（0..16）与地址域（word = addr[5:3]）注释，UNUSEDPARAM waiver 收窄到常量段；删 `dcache.sv`、`dcache_pf_berti_tab.sv` 无效 waiver（周期不变）。
- 2026-11-28（rtl 73761fa，SRAM 复位清扫）：`dcache_bank` 的 `DCACHE_TAG` / `DCACHE_DATA` `ttg_sram_1r1w` 实例接上 `rst_n`；复位期间 SRAM 外壳逐地址写 `INIT_VAL`，`ttg_rst_sweep` 把复位拉长 `SRAM_SWEEP_CYCLES = 4100` 拍，不再依赖上电值（common.md 4.1）；0 周期变化，`fm_gate` 77/77。同日文档核对：第 5 节阵列描述改为 SRAM、文件行数、门禁参考改为 `scripts/ref_cycles.txt`。
- 2026-11-24（`rtl/timing-opt3`，EXP-064 第三轮 28nm DC 时序优化，0 周期变化）：① `dcache_pf_berti_gen.sv` 在 16→1 锦标赛树 `gen_cand_t` 内随路携带 `d` (7b) 与 `st` (2b)，与锦标赛树并行预计算 `gen_vline_q[31:6] ± 1` 及 `xq_va_q` 27b 页标签比较，以 7b 有符号低位加法 + 6b 去重比较替代 32b 加法器；28nm 历史工艺 DC `dcache_pf` **1.18 → 1.35 GHz (+14.4%)**（WNS `−0.35 → −0.24 ns`，纯组合 `0.70 ns / 1.43 GHz`，53→43 级，面积 `151.7k um²`）；② `dcache_mshr.sv` 与 `dcache_mshr_alloc` 并行一次性预展开 3 路 store 512b 行数据与 64b 字节选通（替代 16× `line_merge_n`），并将 `ax_req_*` 选择拆分为并行 demand/all `ttg_first_set` + `ttg_onehot_mux`；28nm 历史工艺 DC `dcache_mshr` **1.15 → 1.28 GHz (+11.3%)**（WNS `−0.37 → −0.28 ns`，reg2reg `−0.27 ns / 1.30 GHz`，纯组合 `0.65 ns / 1.54 GHz`，54→41 级，面积 `99.5k → 85.7k um²` **−13.9%**）。通过 `lint_chip` 0 与 `fm_gate` 69/69（0 周期差）。
- 2026-11-21（`rtl/fe-2fetch-2taken`，EXP-051 里程碑 B）：`dcache` / `dcache_arr` / `dcache_bank` / `dcache_wb` 新增 1 路只读周期初脏行窥探口（`fdip_snoop_line` → `fdip_snoop_dirty`），供 ICache FDIP 回填前检查 L1D 阵列脏行与 WB 缓冲，避免自修改代码（SMC）场景将旧指令行填回 L1I；通过 `lint_chip` 0、`fm_gate` 68/68（含 `fence-i-self-modify`）与 Linux 27 窗对齐。
- 本分支（exp/agu-share）未改动 `rtl/memsys/dcache`（`git log 261bd67..HEAD -- rtl/memsys/dcache` 为空）。
- 更早（来自 `git log`）：`cff4afe` rv64 step 5；`fb05807` rv64 step 2（数据字 XLEN 位、strb 为 XLEN/8+1 位）；`b44ab4c` EXP-024：store 合并改成逐字节并行的 `line_merge_n`；`b1e0335` EXP-024：RTL 的 store 合并（第二个 store 字通路）；`ec493f4` LSU_PIPE（EXP-014）；`5add753` 引入 dcache 域（当时是 16 节拍锁步）。
- 2026-11-29 清理：`dcache_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
