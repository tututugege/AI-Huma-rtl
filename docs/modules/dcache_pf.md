---
module: dcache_pf
area: memsys
rtl: rtl/memsys/dcache/dcache_pf.sv
model: trace-model MemSubSystem/include/DataPrefetcher.h（类 `DataPrefetcher`，`RealDcache` 的成员 `pf`，没有自己的调度单元；它的 `seq()` 由 `RealDcache::seq()` 调用）
status: 独立 `16×4w` 组相联（`DDELTAS=8`, 3b Tree-PLRU, 27b 可逆 XOR PC tag）+ `S4b` `berti_hist` 2-bank 1RW RF（2w/cyc, 16-way）+ `QOPT`（`xq=16`, `MAX_LA=64`, `L2_MULT=3`, `ext_pf_near_full`）已验证（`dcache_pf_eq` 800k + `lint` 0 + `fm_gate` 87/87 0 差 + SPEC06 446/446 `+0.464%` + 12nm DC）
depth: 12nm 商用工艺 4C `compile_ultra`（独立 `dcache_pf`, `0.667 ns`, `RVT+LVT`, `ULVT=0`, `real` 2×`64×64` 1RW RF 宏, `0/0` DRC）：WNS **`−0.25 → −0.15 ns`（`+100 ps`）**、CPL **`0.86 → 0.74 ns`（`−120 ps`）**、Levels **`39 → 33`**、TNS **`−5,835.63 → −3,323.08 ns`（`−43.1%`）**；`u_hist` **`34,167.8 → 17,582.6 µm²`（`−16,585.3 µm²`, `−48.5%`）**；总面积 `73,076.1 µm²`（见 §6/§10 1RW RF 载荷评估）
---

# dcache_pf 设计文档

> **2026-12-28 `rtl/a1-l1d-utag-v2`（A1-v2 15-bit `utag` 透传）**：新增输入 `eff_asid[15:0]` 与 `pf_xans_utag[NLD]`（15-bit）/ `pf_xans_utag_v[NLD]`；同页 Berti/Timely-Stride 候选按 `dcache_utag_hash15(target_va, eff_asid)` 生成 15-bit `utag`，跨页候选沿 `xans_r_q → xa_q → push_r_q → reqq` 透传并在队头输出 `head_utag` / `head_utag_v` 供 `dcache_s1` 写入 MSHR 填充。

## 1. 职责

L1 数据缓存的统一预取器 **Timely-Berti（Unified Far-Berti Prefetcher）**，将硬件 **Berti（2-bank 1RW RF 16 路历史表 + `16×4w` 组相联 `DDELTAS=8` 增量表 + 复用 LSU 空闲 DTLB 口跨页翻译）** 与轻量无除法器 **Timely-Stride（`16×4w` 组相联 `UniTab` + L1 Near / L2 Far 双窗口高水位流式生成器）** 融合在单一模块内，实现零状态重复与 6× PC 比较器缩减（`48/96 → 8/16`）：
- **共享延迟测量与 2-bank 1RW RF 历史表**（`dcache_pf_berti_hist`）：8 组 × 16 路 FIFO 历史表存放在 **2 颗真同步 1RW RF**（`2 × ttg_sram_1rw(64, 64, INIT_SWEEP=0)`，12nm 商用工艺下映射为 `2 × 64×64b` 1RW RF 宏），按奇偶路分 bank（`bank = way[0]`、`addr = {set[2:0], way[3:1]}`），每项 64 位紧凑编码 `{pc_h[15:0], line[27:0], t[19:0]}`（`pc_h = pc[16:1] ^ {1'b0, pc[31:17]}`），辅以 128b `hist_v_q` 有效位与每组 1 项 `last_rec` 去重过滤（写优先仲裁、2-way/cyc 8 拍流水扫描，附双 bank `!(re && we)` SVA）；保留 16 项在途需求缺失表 `infl`、16 项在途预取发包表 `pfi`（由 `dcache` 真实 S2 预取 MSHR 分配 `s2_pf_alloc` 经 1 拍寄存 `pfi_r_q` 驱动，含 **`LATEFIX`**）、64 项预取填充延迟表 `pfl`、20 位循环周期计数器 `cyc_q`、4 项搜索队列 `srchq`；统一向 `dcache_pf_tstride` 导出 1 拍寄存延迟反馈 `lat_fb_q`。
- **每 PC 增量表**（`dcache_pf_berti_tab`）：**`16×4w` 组相联**（64 项，3 位 Tree-PLRU，基于 RVC `pc[31:1]` 的可逆 XOR 组哈希 `set = pc[4:1] ^ pc[8:5]` 与 27 位零别名标签 `tag = pc[31:5]`），每项 **`DDELTAS = 8`** 个有符号 7 位增量槽（`-63..+63`），紧凑无复位 FF 载荷（零读写口冲突，避免 1RW RF 触发/更新冲突与额外延迟）；两级流水 T1a/T1b + T2（8×8 上三角两两锦标赛矩阵直出 8-bit 独热 `m0_oh`/`m1_oh`，满 16 次结算 `cov >= 11` → L1、`cov >= 6` → L2 直推 `ext_pf`）。
- **Berti 突发生成器**（`dcache_pf_berti_gen`）：8→1 锦标赛选择器（3 级）每拍输出 1 个候选（L1 优先、覆盖率高优先，`DEG=12`）并经 `gen_best_q` 1 拍输出寄存，带 `ack` 握手机制；同页 `st==1` 进 L1 `reqq`，同页 `st==2` 走 `ext_pf` 直推 L2，跨页候选进共享 `xq[16]`。
- **Timely-Stride 双窗口引擎**（`dcache_pf_tstride`）：**`16×4w` 组相联** `UniTab`（64 项，3 位 Tree-PLRU、27 位可逆 XOR PC 标签、8 位有符号步长、3 位置信度、12 位 Q4 周期 EWMA、11 位延迟 EWMA、L1/L2 高水位 `NOOVL` 指针），采用无冒险 4 级流水线（S1a 4 路 PC 查表/PLRU → S1b 步长/周期 EWMA → S2 零除法器前导 1 指数 + 3 位尾数 8 项倒数 LUT 计算 `tSteps ∈ [2..64]` 及 14 位步长偏移 → S3 高水位判定与 `L2_MULT=3` 流式突发发射）与 2 项 L1 Near + 2 项 L2 Far 流式生成器。
- **共享跨页翻译队列与三通道仲裁**（`dcache_pf`）：统一管理 `trnq[4]`、共享 `xq[16]` / `xans[8]`（L2 Far 跨页在 `xq_n_p < 14` 时入队，否则背压停顿不丢弃）及三路独立输出仲裁（L1 `reqq` via `push_r_q`、L2 直推 `ext_pf` via 纯 FF `ext_pf_r_q` 受 `ext_pf_near_full` 背压门控、跨页 `xq`）。

它在模型里不是调度单元：`DataPrefetcher`（`PF_KIND` 默认 4，即 `Timely-Berti`）的输入由 `RealDcache::stage2` 写入，输出（`reqq` 队头与纯寄存 `ext_pf_r_q`）分别被 `RealDcache::stage1` 和 `AXI_L2` 读取，状态在 `RealDcache::seq` → `pf.seq()` 里更新。

## 2. 配置（现行默认）

关键容量与 QOPT 参数统一在 `trace-model/include/config.h` 定义并经 `make cfg` 生成到 `ttg_cfg_pkg`；其余局部常量在各文件内定义。

| 项 | 值 | 常量（来源） |
| --- | --- | --- |
| 请求 FIFO（`reqq`） | 8 项，去重 | `QD = 8`、`QW = 3`（`dcache_pf.sv`） |
| 训练事件 FIFO（`trnq`） | 4 项；每拍最多压入 2 个 load 事件、弹出 1 个 | `TRNQ_N = 4`（`dcache_pf.sv`） |
| 周期计数器 | 20 位，循环 | `cyc_q`（`dcache_pf.sv`） |
| 历史表 | 8 组 × 16 路，2-bank 1RW RF（`2 × ttg_sram_1rw(64, 64)`），64b 紧凑表项 + 8×1 项 `last_rec` 去重 + 2w/cyc 写优先扫描 | `PF_BERTI_HSETS = 8`、`PF_BERTI_HWAYS = 16`（`ttg_cfg_pkg`） |
| 在途需求缺失表 / 预取发出表 / 预取延迟表 | 16 / 16 / 64 项 | `INFL_N`、`PFI_N`、`PFL_N`（`dcache_pf_berti_hist.sv`） |
| 搜索队列 | 4 项 | `SRCHQ_N = 4`（同上） |
| 增量范围 | 有符号 7 位，`-63..+63` 行，不为 0 | `srch_d`（同上） |
| PC 增量表 | `16×4w` 组相联（64 项，27b 可逆 XOR PC tag，3b Tree-PLRU）× 每项 8 个增量槽 | `PF_BERTI_SETS = 16`、`PF_BERTI_WAYS = 4`、`PF_BERTI_DDELTAS = 8`（`ttg_cfg_pkg`） |
| 结算 | 每项每 16 次搜索结算一次：覆盖数 `≥ 11` → 进 L1（`st = 1`），`≥ 6` → 只进 LLC（`st = 2`），其余不发（`st = 0`） | `ROUND = 16`、`HI_COV = 11`、`LO_COV = 6`（`dcache_pf_berti_tab.sv`） |
| 突发 | Berti 每次触发最多 12 个候选（最多 8 个有效增量槽），每拍 1 个；Timely-Stride `16×4w`（64 项，27b tag，3b PLRU）L1 Near `DEG_L1=4`、L2 Far `L2_MULT=3`（`MAX_LA=64`） | `DEG = 12`（`dcache_pf_berti_gen.sv`）；`PF_TS_SETS = 16`、`PF_TS_WAYS = 4`、`PF_TS_MAX_LA = 64`、`PF_TS_L2_MULT = 3`（`ttg_cfg_pkg`） |
| 跨页 VA 队列 / 翻译结果队列 | 16 / 8 项（L2 Far 跨页仅在 `xq_n_p < 14` 时入队，否则背压停顿不丢弃） | `PF_XQ_N = 16`、`PF_XQ_L2_LIM = 14`（`ttg_cfg_pkg`）；`XAN = 8`（`dcache_pf.sv`） |
| 行号位数 | `PA_LINE_BITS = 30`（物理地址 `[35:6]`） | `LINE_W`（`dcache_pkg`） |
| MSHR 保留 | 0：只要有空项就能分配 | `dcache.sv`：`pf_free = mshr_free - ld_alloc_cnt - st_alloc_cnt`，`pf_ok = pf_cand & (pf_free != 0)` |
| 总开关 | RTL 无（固定开；原参数 `PF_EN` 2026-11-28 删除） | 模型：环境变量 `PF_ENABLE`（0 关闭） |

## 3. 接口

| 方向 | 信号 | 含义 |
| --- | --- | --- |
| 入 | `rst_sw_addr`、`sram_cfg` | 透传至 `dcache_pf_berti_hist` 内 2 颗 1RW RF（`ttg_sram_1rw`）的复位扫描地址与静态工艺配置 |
| 出 | `head_valid`、`head_line`、`head_llc`、`head_vcolor` | `reqq` 队头：非空、行号、恒为 `0`（L2-only 候选已走 `ext_pf` 直推 L2）、2-bit VIPT 虚拟页色 |
| 入 | `head_taken` | `dcache_s1` 这拍把队头送去探测了，下一拍弹出 |
| 入 | `s2_pf_alloc_v`、`s2_pf_alloc_line` | `dcache` S2 真实分配 L1 预取 MSHR（`!no_fill`）事件，在 `dcache_pf` 内打 1 拍寄存后写入 `pfi`（零 S2 关键路径影响） |
| 出 | `ext_pf_valid`、`ext_pf_line` | 纯寄存（`ext_pf_r_q`）直推 `l2_cache` `ext_pf_q[32]` 的 L2 预取侧带（承载 Berti `st==2` 与 Timely-Stride L2 Far，绕过 L1 MSHR） |
| 入 | `ext_pf_near_full` | 来自 `l2_cache` `ext_pf_q[32]` 的纯 FF 近满背压信号（`cnt >= 28`），门控同页 L2 直推发射（`xans` 仍优先直通） |
| 入 | `fill_valid`、`fill_line`、`fill_is_pf` | `dcache_s2_fill` 本拍的填充：需求填充用来量需求缺失延迟，预取填充用来量预取延迟 |
| 入 | `acc_valid / acc_line / acc_pc / acc_va / acc_miss / acc_pf_hit [NLD]` | 本拍第二级各 load 口的访问事件：物理行号、load 的 PC（32 位）、虚拟地址（39 位）、是否未命中、是否第一次用到预取行 |
| 出 | `pf_xq_v / pf_xq_va [38:0] / pf_xq_llc [NLD]` | 跨页候选：`xq` 队头最多 `NLD` 项的虚拟地址，送 LSU（`lp_l1`）借空闲 load 口的 DTLB 翻译 |
| 入 | `pf_xq_pop [2:0]` | LSU 本拍取走了几项（0..`NLD`） |
| 入 | `pf_xans_v / pf_xans_line / pf_xans_llc [NLD]` | 翻译成功的结果（物理行号），进 `xans` 队列 |

`dcache.sv` 总是实例化本模块。

## 4. 结构

```
 acc_* (≤2/拍) ─► trnq[4] ─(每拍 1 个)─┬─► dcache_pf_berti_hist (2-bank 1RW RF + LATEFIX) ─┬─► srch_r_q ─► dcache_pf_berti_tab (16×4w D=8) ─► dcache_pf_berti_gen (8→1) ─┐
                                        │         ▲  (lat_fb_q 纯 FF 共享)                  └─────────────────────────────────────────┐                                        │
 s2_pf_alloc ─► pfi_r_q ─► fill_* ──────┘         │                                                                                   ▼                                        ▼
                                        └─► dcache_pf_tstride (16×4w UniTab[64], 4 级流水, MAX_LA=64, L2_MULT=3) ───────────────► 共享三通道仲裁 + xq[16]/xans[8]
                                                ├─► push_r_q ─► reqq[8] ─► head_* (L1D S1 探针)
                                                ├─► ext_pf_r_q (纯 FF, 受 ext_pf_near_full 门控) ──► l2_cache ext_pf_q[32] (L2 直推，绕过 L1 MSHR)
                                                └─► xq[16] (L2 xq_n_p<14 背压) ─► LSU 空闲 DTLB ─► xans[8] ─► 回流 L1 reqq / L2 ext_pf
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `dcache_pf.sv` | 517 | 顶层：周期计数器、`trnq[4]`、1 拍寄存 `pfi_r_q`/`xans_r_*_q`、共享 `xq[16]`（L2 `xq_n_p<14` 背压停顿）/`xans[8]`、三通道仲裁（L1 `reqq` / L2 `ext_pf_r_q` 受 `ext_pf_near_full` 门控 / 跨页 `xq`）、`reqq[8]`（并行 `head_taken=0/1` 去重解耦）与四个子模块互联 |
| `dcache_pf_berti_hist.sv` | 537 | S4b 2-bank 1RW RF 历史表（`2 × ttg_sram_1rw(64,64)` 64b 紧凑编码 + `8×1` `last_rec` 去重 + 写优先 2w/cyc 8 拍流水扫描 + 双 bank `!(re && we)` SVA）、`infl[16]`、`pfi[16]`（含 `LATEFIX`）、`pfl[64]`、`srchq[4]`；H2 16×16 增量去重；导出寄存 `lat_fb_q` |
| `dcache_pf_berti_tab.sv` | 321 | 每 PC 增量表：`16×4w` 组相联（64 项、27b 可逆 XOR PC tag、3b Tree-PLRU、`DDELTAS=8` 紧凑无复位 FF），T1a/T1b + T2（8×8 上三角两两锦标赛矩阵直出独热 `m0_oh`/`m1_oh` + 64-bit `t1_upd_oh_q`），触发读 4 路并行比较直接读寄存表 |
| `dcache_pf_berti_gen.sv` | 166 | Berti 突发生成器：8→1（3 级）锦标赛树 + 1 拍 `gen_best_q` 输出寄存（Wave 4C W4-4），输出同页/跨页候选并接受顶层 `gen_ack` 握手 |
| `dcache_pf_tstride.sv` | 757 | Timely-Stride 引擎：`16×4w` 组相联 `UniTab[64]`（27b tag、3b Tree-PLRU）无冒险 4 级流水（S1a 4 路查表/PLRU、S1b 步长/Q4 周期 EWMA、S2 并行前缀 leading-one + 9b 移位元组 + `mult_s`/`mult_s_hi`/`s64` 预计算无末尾加法器 `tSteps∈[2..64]` 与 14b `ts_off`、S3 高水位判定与 `L2_MULT=3`）+ 2 项 L1 Near / 2 项 L2 Far 流式突发队列 |

状态：`cyc_q`（20b）；`trnq_q[4]`；`reqq[8]`（`LINE_W=30`）；`xq[16]`（39b VA + 1b llc）、`xa[8]`、`xans_r[4]`、`srch_r`、`pfi_r`、`fill_r`、`push_r`、`ext_pf_r`；`u_hist`：2 颗 `64×64b` 1RW RF（`hist` 载荷，无复位）+ `hist_v_q[8][16]` + `hptr_q[8]` + `last_rec_{v,pch,line}_q[8]` + 扫描 FSM（`scan_*_q`/`rd_*_q`）+ `h1_*_q` + `infl[16]`/`pfi[16]`/`pfl[64]`/`srchq[4]`/`f1_*_q`/`lat_fb_*_q`；`u_tab`：`pc_v_q[64]`、`pc_tag_q[64]`（27b）、`cnt_q[64]`（5b）、`plru_q[16]`（3b）、`dl_q[64]`（`8×20b = 160b` 无复位 FF）及 T1a/T1b 流水寄存；`u_gen`：`gen_mask_q[8]`、`gen_d/st/cov_q[8]`、`gen_best_*_q`；`u_tstride`：`UniTab[64]`（`u_v_q`、`u_tag_q` 27b、`u_plru_q[16]` 3b、步长/周期/延迟/高水位状态）、S1a/S1b/S2 流水寄存及 2×2 流式队列。

## 5. 一拍内的数据流

1. **事件入队**：按 load 口顺序取前 2 个"未命中或首次使用预取行"的访问（`ttg_first_set` 两次），压入 `trnq`（满丢弃）；`trnq` 非空时每拍弹出队头 1 个，作为本拍训练/触发事件。
2. **历史与延迟（`dcache_pf_berti_hist`）**：需求缺失记 `infl`；F1→F2 测得需求填充（含 `LATEFIX`）或预取首次命中延迟后压入 `srchq[4]` 并导出 `lat_fb_q`。每拍 `trn_v` 经每组 1 项 `last_rec` 去重后，若 `!hist_dup` 则以**写优先**写入 2-bank 1RW RF 的 `bank = hptr[0]`、`addr = {tset, hptr[3:1]}`，同时置位 `hist_v_q` 并递增 `hptr`。
3. **2w/cyc 1RW RF 搜索扫描**：当 `!hist_we` 且 `srchq` 非空、下游 `h1_v_q`/`srch_stall` 空闲时启动 8 拍扫描（`step = 0..7`），每拍向双 bank 1RW RF 发同步读（`rf_re[0..1]=1, rf_we[0..1]=0`，与 `hist_we` 严格互斥）；次拍 S2 对双路读出做 `pc_h`、时间戳与 28b 行号差（`-63..+63`, 非 0）比较并写入 `h1_ok_q`/`h1_d_q`，`rd_last_q` 拍拉高 `h1_v_q` 经 H2 16×16 去重打一拍（`srch_r_*_q`）送 `u_tab`。
4. **增量表更新与触发（`dcache_pf_berti_tab`）**：T1a 用可逆 XOR `set = pc[4:1] ^ pc[8:5]` 对 4 路 27b tag 并行匹配（未命中优先空槽，否则 `ttg_plru4_victim`），T1b 完成 8×16 增量匹配并选出至多 2 个未命中新增量；T2 用 8×8 上三角两两锦标赛矩阵直出 8-bit 独热 `m0_oh`/`m1_oh` 与回合结算（`ROUND=16`）并更新 `plru_q` 与 `dl_q`。触发读同步用 4 路 27b tag 直接读寄存表，`st != 0` 非空则拉高 `trig_go`。
5. **Berti 生成（`dcache_pf_berti_gen`）**：`trig_go` 装载新突发（8 槽，`DEG=12`）；否则每拍 8→1（3 级）锦标赛树选出键 `{st==1, cov}` 最大项写入 1 拍输出缓冲 `gen_best_*_q`。
6. **Timely-Stride（`dcache_pf_tstride`）**：S1a 对 `16×4w` 27b tag 做 4 路匹配与 3b Tree-PLRU 更新；S1b 步长（`1x..4x`）与 Q4 周期 EWMA；S2 无除法器计算 `tSteps ∈ [2..64]` 及预计算 14b `ts_off`；S3 检查 L1 Near / L2 Far（`L2_MULT=3`，`hi2 = end1 + 2*ts_off`）高水位并推入 2+2 流式队列。
7. **三通道仲裁与 `reqq` 去重（`dcache_pf`）**：Channel A（L1 `reqq`：`xans[!llc] > ts_l1[sp] > gen[sp & !llc]`）经 `push_r_q` 与并行 `head_taken=0/1` 解耦写 `reqq[8]`；Channel B（L2 `ext_pf`：`xans[llc] > (!ext_pf_near_full & ts_l2[sp]) > (!ext_pf_near_full & gen[sp & llc])`）经纯 FF `ext_pf_r_q` 直推 `l2_cache` `ext_pf_q[32]`；Channel C（跨页 `xq[16]`：`ts_l1[xp] > gen[xp] > ts_l2[xp, xq_n_p < 14]`，满 14 项背压停顿不丢弃）。

## 6. 关键路径、面积与 1RW RF 载荷评估

12nm 商用工艺 4C 标准 `compile_ultra`（独立 `dcache_pf`, `0.667 ns`, `unc=0.05`, `io=0.12`, `RVT+LVT`, `ULVT=0`, `real` 2 宏）实测：
- **时序大幅改善**：WNS **`−0.25 → −0.15 ns`（`+100 ps`）**、CPL **`0.86 → 0.74 ns`（`−120 ps`）**、逻辑深度 **`39 → 33` 级**、TNS **`−5,835.63 → −3,323.08 ns`（`−43.1%`）**、DRC **`0/0`**；顶路径为 `u_gen/gen_cov_q → gen_best_xp_va_q` 与 `u_tstride/p1a_q[idx_oh] → u_per_q4_q`（均 `−0.15 ns`，优于 `dcache` 主体 `−0.20 ns`）。
- **子模块面积实测**：
  - `u_hist`（S4b 2-bank 1RW RF）：`30,952.3 µm²`（PA32）/ `34,167.8 µm²`（PA36）→ **`17,582.6 µm²`**（含 `2 × 64×64b 1RW RF 宏 = 3,628.1 µm²`），**净省 `−16,585.3 µm²`（`−48.5%`）**，完全兑现 G0 S4b 目标。
  - `u_tab`（`16×4w D=8` 紧凑 FF）：`13,728.4 → 24,477.8 µm²`（`13,069.5` comb + `11,408.2` FF，总容量由 256 增至 512 增量槽，64 项读写 mux 占主要增量）。
  - `u_tstride`（`16×4w` 64 项 FF + `MAX_LA=64`）：`15,475.4 → 25,136.2 µm²`（`13,918.1` comb + `11,218.1` FF，容量翻倍 `32→64`）。
  - `dcache_pf` 顶层 + `u_gen`：`4,339.3 → 5,879.6 µm²`（`xq 8→16` + PA36）。
- **`dcache_pf_berti_tab` `64×160b` 载荷 FF vs 1RW RF 评估**：
  - 当前维持紧凑无复位 FF 以确保 **0 读写口冲突、0 触发延迟增加、与 G0 `trace-model` 100% 逐拍一致**（因 `trig_v` 需当拍读表而 `T1a` 读/`T2` 写可同时发生）。
  - 若未来二期放宽至 1 拍触发流水 + `T2 > T1a > trig` 1RW 仲裁，将 `dl_q[64]` 迁入 `2×64x64 + 1×64x32` 1RW RF（`~4.68k µm²`）可把 `u_tab` 从 `24.5k` 压至 `~10k µm²`（再省 `~14.5k µm²`，使 `dcache_pf` 总面积降至 `~58.5k µm²`）；或采用 `sep_8x4_d8`（32 项）可零口冲突下将总面积压至 `~49k µm²`。

## 7. 与模型的差异和取舍

- 开关：模型支持环境变量 `PF_ENABLE`（`0` 关闭，62/62 与原 `baseline_nopf.csv` 逐拍一致）与 `PF_KIND`（默认 `4` = 本设计），RTL 固定实例化本默认配置，无任何实验死开关；
- 模型与 RTL 共享 `trace-model/include/config.h` → `make cfg` → `ttg_cfg_pkg.sv` 全部 13 项 `PF_*` / `L2_EXT_PF_*` 参数唯一来源；
- 模型统计计数器（`PfStats`、`PF_STATS`）不入 RTL。

## 8. 验证

- **门禁**：`scripts/fm_gate.sh`（8T `core_tb`, `SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）**87/87 PASS，0 周期差**；`trace-model` `make check` + `baseline` 62/62 + `PF=0` 62/62（0 变化）+ `baseline_c` 68/68 全通过。
- **SPEC06-INT 446/446（GCC15+Zicond, `PMU=1`）**：446/446 PASS（0 违例），几何平均 **`17.995 → 18.079 /GHz`（`+0.464%`）**（`462.libquantum +3.700%`、`429.mcf +1.729%`、`471.omnetpp +0.376%`，无显著回退）。
- **Lint & Doc**：`doc_lint.py` 0 错、`make cfg` 0 diff、`scripts/lint.sh` 全 42 目录 + `lint_chip` + `lint_soc`（普通与 `-DSYNTHESIS`）0 告警。
- **模块级独立对拍**：`tests/dcache_pf_eq/run.sh 200000 "sim synth"`（`200k × 2` 种子 × `sim+SVA`/`synth` = **800,000 拍 0 差** + 1RW `!(rf_re && rf_we)` SVA 0 违例 + 2/2 故障注入 `head_valid` 翻转 & `ext_pf_near_full` 失步全捕获）；`tests/w7a_dcache_eq/tb_pf_reqq_eq.sv` 50,000 拍 0 差。

## 9. 参数与开关速查

- 来自 `ttg_cfg_pkg`（源自 `trace-model/include/config.h`）：`PF_BERTI_SETS=16`、`PF_BERTI_WAYS=4`、`PF_BERTI_DDELTAS=8`、`PF_BERTI_HSETS=8`、`PF_BERTI_HWAYS=16`、`PF_TS_SETS=16`、`PF_TS_WAYS=4`、`PF_TS_MAX_LA=64`、`PF_TS_L2_MULT=3`、`PF_XQ_N=16`、`PF_XQ_L2_LIM=14`、`L2_EXT_PF_Q_DEPTH=32`、`L2_EXT_PF_BP_THR=28`。
- 模块局部常量：`dcache_pf`（`QD=8`, `TRNQ_N=4`, `XAN=8`）、`dcache_pf_berti_hist`（`INFL_N=16`, `PFI_N=16`, `PFL_N=64`, `SRCHQ_N=4`）、`dcache_pf_berti_tab`（`ROUND=16`, `HI_COV=11`, `LO_COV=6`）、`dcache_pf_berti_gen`（`DEG=12`）、`dcache_pf_tstride`（`DEG_L1=4`, `STRM_N=2`）；`dcache_pkg`（`NLD`, `LINE_W=30`）。

## 10. 变更记录

- 2026-12-26（`rtl/pf-setassoc-rtl` + `trace-model` `exp/pf-setassoc-rtl`，L1/L2 预取升级包：`sep_16x4_d8` + `S4b 2-bank 1RW RF` + `QOPT` + `1-FF Fair Bingo↔BOP RR`）：
  1. **`dcache_pf_berti_hist.sv`（S4b 2-bank 1RW RF）**：将 8×16 历史表从纯 FF 迁入 2 颗 `ttg_sram_1rw(64, 64, INIT_SWEEP=0)`（12nm 商用工艺映射 `2 × 64×64b 1RW RF 宏 = 3,628.1 µm²`），64b 紧凑编码 `{pc_h[15:0], line[27:0], t[19:0]}` + `8×1` `last_rec` 去重 + 写优先 2w/cyc 8 拍流水扫描（复用 `h1_ok_q`/`h1_d_q` 累积，仅 2 路及时性比较器）+ 双 bank `!(rf_re[b] && rf_we[b])` SVA。
  2. **`dcache_pf_berti_tab.sv` + `dcache_pf_berti_gen.sv`（`16×4w DDELTAS=8`）**：重构为 16 组 × 4 路组相联（27b 可逆 XOR PC tag `pc[31:5]`、`set = pc[4:1] ^ pc[8:5]`、3b `ttg_plru4_*`）、每项 8 增量槽（8×8 两两锦标赛、8→1 3 级生成树），PC 比较器缩减 6×（`48/96 → 8/16`）。
  3. **`dcache_pf_tstride.sv`（`16×4w` + `QOPT`）**：重构为 16 组 × 4 路组相联 `UniTab[64]`（27b tag、3b Tree-PLRU），`MAX_LA 32→64`（7b `ts`、9b `u_s2_sh`、预计算 `mult_s_hi[0..31]`/`s64` 与 14b 有符号 `ts_off`），`L2_MULT 2→3`（`hi2 = end1 + (ts_off <<< 1)`），`lat_fb` 改为 4 路组相联查表。
  4. **`dcache_pf.sv` + `dcache.sv` + `l2_cache.sv`（`QOPT` + `1-FF Fair RR`）**：`xq 8→16`（5b 计数/索引，L2 跨页满 `14` 背压停顿不丢弃）、`l2_cache` `ext_pf_q 16→32` 并导出纯 FF `ext_pf_near_full = (ext_cnt_q >= 28)` 经 `core_tile_mem`/`core_tile`/`dcache` 门控 Channel B 同页 L2 直推；`l2_cache` Step 5 新增 1-FF `bop_bingo_rr_q` 公平轮询仲裁（零改动 `l2_bingo*`/`l2_pfq.sv`）。
  5. **实测结果**：SPEC06-INT 446/446（GCC15+Zicond, `PMU=1`）**`17.995 → 18.079 /GHz`（`+0.464%`）**（`libquantum +3.700%`、`mcf +1.729%`、`omnetpp +0.376%`）；`dcache_pf_eq` **800k 拍 0 差** + 1RW SVA + 2/2 FI；`tb_pf_reqq_eq` 50k 拍 0 差；`doc_lint` 0 错、`lint.sh` 全 42 目录 + `lint_chip` + `lint_soc` 0 告警、8T `fm_gate` **87/87 PASS 且 0 周期差**；12nm 4C `dc-ultra` 独立 `dcache_pf` WNS **`−0.25 → −0.15 ns`（`+100 ps`）**、CPL **`0.86 → 0.74 ns`**、TNS **`−43.1%`**、DRC **`0/0`**、`u_hist` **`34.17k → 17.58k µm²`（`−48.5%`）**、总面积 `73,076.1 µm²`（含 `2 × 64×64b 1RW RF 宏`）。

- 2026-12-25（`rtl/w8a-dcache-ptw-route`，Wave 8 `W8-A` `C1` 严格 0 周期 `dcache_pf_berti_tab` T2 锦标赛展平）：
  - **`dcache_pf_berti_tab.sv`（0 周期）**：消除 Wave 7 整芯片 Top-100 中 54/100 路径的 `t1_hit_dl_q → dl_q` 40 级 4 层 `merge_min2` 二叉树墙：① 利用索引 `i < j` 严格破平的全序性，将 4 级串行 8 次 `cand_lt` 比较树替换为单级 16×16 上三角 5-bit `cov[i] <= cov[j]` 两两锦标赛矩阵（120 路并行比较），直接产出 16-bit 独热 `m0_oh`（`elig[i] && !(|lost_to[i])`）与 `m1_oh`（`elig[i] && !m0_oh[i] && !(|(lost_to[i] & ~m0_oh))`），消去 `s0/s1 == m` 译码比较器；② 将 `cand_lt(c_old, c_new={v:1, cov:1, idx:s0})` 化简为纯 FF `cov_eq0`/`cov_eq1` 与独热前缀 `s0_gt_mask` 的按位与或；③ 将 `ROUND=16` 回合结算前移为纯 FF `kept_dl`/`ins0_dl`/`ins1_dl` 与锦标赛并行计算，末尾仅留单级 3:1 选通；④ 在 T1b→T2 预寄存 16-bit 独热 `t1_upd_oh_q` 替代 `t1_upd_idx_q` 4→16 译码（附 `$onehot(t1_upd_oh_q)` SVA）。
  - **实测结果**：Formal CEC（Yosys+slang+Bitwuzla，`tests/w8a_dcache_ptw_eq/run_cec.sh`）`cec_w8a_berti_tab_t2` 无条件 `assume_ok=sat` / `trigger=unsat` + 2/2 1-bit 故障注入（`fi_berti_tie`、`fi_berti_cold_cnew`）全部捕获 SAT CEX；`dcache_pf_eq` 100k×2 种子×(`sim`+`synth`) = 400k 拍 0 差 + 故障注入通过；`doc_lint=0`、`lint.sh` 42 目录+`lint_chip`+`lint_soc` 0 告警、8T `fm_gate` **85/85 PASS 且 0 周期差**。12nm 商用工艺 8C `compile_ultra`（`0.667 ns`, `ULVT=0`, `real` 44 宏）：`dcache` WNS **`−0.28 → −0.20 ns`（`+80 ps`）**、CPL **`0.87 → 0.78 ns`（`−90 ps`）**、Levels **`43 → 21`**、TNS **`−11,706.82 → −7,994.74 ns`（`−31.7%`）**、总面积 `278,578.3 → 280,518.4 µm²`（`+0.70%`；`u_pf/u_tab` 面积 **`14,312.4 → 13,728.4 µm²`, `−4.1%`**）、**`0/0` DRC**；Top-20 中 `u_pf/u_tab` = **`0/20`**（由 `10/10` 清零，`t1_hit_dl_q → dl_q` 降至 `0.75 ns` / `−0.17 ns`）。
- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`dcache_pf.sv` / `dcache_pf_berti_hist.sv` / `dcache_pf_berti_gen.sv` / `dcache_pf_tstride.sv` 随 `dcache_pkg` 全面参数化至 `LINE_W = PA_LINE_BITS = 30`、`TAG_W = PPN_BITS = 24`（`PA[35:6]` 与 24-bit 物理页号），支持 >4 GiB 物理页上的同页/跨页预取与 L2 直推侧带 `ext_pf_line[29:0]`。
- 2026-12-24（`rtl/w7a-dcache`，Wave 7 `W7-A` 严格 0 周期 `reqq` 去重解耦 + `tstride` S2 展平）：
  - **`dcache_pf.sv`（0 周期）**：将第 4 段 `reqq` 去重与写使能拆分为纯 FF 并行预计算——并行计算 `eq_line[e] = (q_line_q[e] == push_r_line_q)`、`occ_t0`、`head_oh`、`tail_oh`（利用 `(h+1)+(c-1) ≡ h+c (mod 8)` 与 `head_taken` 无关）、`dup_t0` / `dup_t1`（仅屏蔽 `head_oh`）、`do_push_t0` / `do_push_t1`（利用 `do_push_t0 ⇒ do_push_t1` 单调性合成 `q_wr_en = wr_t0 | ({QD{head_taken}} & wr_t1)`）以及 `head_d` / `cnt_d`；晚到 `head_taken`（经 `u_dtlb → u_ptw → u_route → u_s1/pf_taken` 到达）仅过单级 2:1 选通/AO21 门，彻底消除 Wave 6 Wall #3（`17×` Top-100，`1.0671 ns` / 49 级），附 `head_taken |-> (q_cnt_q != 0)` SVA。
  - **`dcache_pf_tstride.sv`（0 周期）**：重构 Stage 2（`p1_q → p2_q[ts_off]`）切断 6 级串行链：① `s2_e_oh` 由行波 `seen_hi` 改为并行前缀非零树；② 7 路 `p1_q.lat` 常量乘积（3 操作数 CSA+CPA）及其按位高/低位或（`hi_ovf`/`lo_any`）与 `s2_e_oh` 并行预计算，各指数位 `b=2..11` 直接用原生线位 `m_b = per_ext[b -: 3]` 预选 8b `{hi_ovf, q6, lo_any}` 后经单级 `u_s2_sh` 独热选择并进位选择 `ts_c0/ts_c1` 钳位；③ 将末尾 13b 加法器 `ts_hi + ts_lo` 替换为从纯 FF `p1_q.stride` 并行预计算的 31 项倍表 `mult_s[2..31]`/`s32` 单级多路选择（彻底消除 `p1_q[per] → p2_q[ts_off]` `1.05 ns` 头号 `reg2reg` 墙）。
  - **实测结果**：`tests/w7a_dcache_eq/run.sh`（`tb_arr_pf_eq` 50k + `tb_pf_reqq_eq` 50k + `dcache_pf_eq` 100k×2 种子 sim/synth + 5/5 故障注入含 FI-5 `tstride` S2）全过；`doc_lint=0`、`lint.sh` 42 目录 + `lint_chip` + `lint_soc` 0 告警、8T `fm_gate`（FM+SVA+ASSERT+XINIT）**82/82 PASS 且 0 周期差**；12nm 商用工艺 Tier 2c DC（`ULVT=0`, `8C compile_ultra` 含 DRC, `0.667 ns`, `real` 38 宏, Wave 6 char `CHAR_TCL_MISSES=0`）：`dcache` WNS **`−0.47 → −0.45 ns`**（内部 CPL `0.12 ns`）、TNS **`−20,939.14 → −19,039.74 ns`（`−9.1%`）**、面积 **`256,667.1 µm²`（`+0.07%`）**、**`DRC=0/0`**；Top-100 中 `u_pf` = **`0/100`**、`u_tstride` = **`0/100`**（`reg2reg` Top-20 中 `u_tstride` = **`0/20`**）、`rd_pf`/`pf_q` = **`0/100`**、`rd_valid`/`valid_q` = **`0/100`**。
- 2026-12-17（`rtl/pf-timely-berti`，**Timely-Berti** 统一预取器）：融合 `BertiHw + LATEFIX`、`dcache_pf_tstride`（32 项 `UniTab[32]` 无冒险 3 级流水、零除法器前导 1+8 项倒数 LUT `tSteps`、L1 Near/L2 Far 流式双生成器、无 `ts_locked` 互补优先仲裁）与纯 FF `ext_pf_r_q` 直推 L2 侧带（Berti `st==2` 与 Timely-Stride L2 Far 绕过 L1D MSHR 直入 `l2_cache` `ext_pf_q[16]`）；共享 `berti_hist` 延迟测量（1 拍寄存 `s2_pf_alloc → pfi_r_q` + `LATEFIX` + `lat_fb_q`）、`trnq[4]`、`reqq[8]` 与 `xq[8]/xans[8]`；新增 `tests/dcache_pf_eq/` 随机事件流对拍测试。
- 2026-12-14（`rtl/l1d-vipt-rtl`，64 KiB VIPT L1D 方案 B）：`dcache_pf_berti_gen` 与 `dcache_pf` 随路携带 2-bit 虚拟页色 `vcolor = VA[13:12]`（同页候选取 `gen_vline_q[7:6]`、跨页候选经 `pf_xans_vcolor` 回填），经 `xans_q`、`push_r_vcolor_q` 与 `reqq` 队头 `head_vcolor` 送入 `dcache_s1` 预取探测与 `MSHR` 分配（2 bit/项，0 关键路径影响）。
- 2026-12-12（`rtl/array-norm` 编码规范与 PPA 清理，同步 `trace-model` `DataPrefetcher.h`）：`dcache_pf_berti_hist.sv` 的 `srchq_q` 改为零移位 Ring Buffer，`hist_v_q`/`hptr_q` 改 packed，并将 `hist_q`（8×1344b）收敛为训练去重（`tset`）优先、搜索 H1（`sset`）共享的单一读口（`h1_go` 门控 `!trn_v || (sset == tset)`），将 1344-bit 组合读 mux 减半。
- 2026-12-05（EXP-086 Wave 7 `dcache` 时序收敛，同步 `trace-model` `DataPrefetcher.h`）：① `dcache_pf_berti_hist.sv`：Berti 历史搜索拆为 H1（16 路查表 → `h1_*_q`）→ H2（16×16 去重）两级流水，且 `pfl_rd_lat` 改用 64 路 `ttg_onehot_mux`（0 周期）；② `dcache_pf_berti_tab.sv` + `dcache_pf.sv`：T1 拆为 T1a（16 项 PC CAM + `cur_dl` 读 → `t1a_*_q`，导出 `tab_busy = t1a_v_q` 反压 `srch_stall`）→ T1b（16×16 增量匹配 + `pick_k(16, 2)` → `t1_*_q`）；③ `dcache_pf.sv`：`u_gen` 与 `reqq` 16 项去重入队之间新增 1 拍流水寄存器（`push_r_v_q`/`push_r_line_q`/`push_r_llc_q`）。四刀合并额外 SPEC06 IPC 代价 **0.00%**，彻底将原 `u_pf` Top 10 长路径压平至 `dcache` `1.02 ns` 底板。
- 2026-11-30（EXP-075 `mem_top` v2 时序优化）：`dcache_pf_berti_hist.sv` 精简历史表查询与替换更新的组合深度（0 周期变化）。
- 2026-11-28 清理：删参数 `PF_EN`（`soc_top` / `chip_top` / `mem_top` / `dcache`，默认 1、没有脚本覆盖）及 `dcache` 的 `g_nopf` 分支，预取器固定实例化（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：第 2–7 节按现行 Berti RTL（`dcache_pf` + `dcache_pf_berti_hist / tab / gen`）重写，删掉旧 h1 步长预取器的描述（见 git 历史）；文件表补上三个 Berti 子模块；门禁参考改为 `scripts/ref_cycles.txt`。
- 2026-12-20（`rtl/w5d-dcache-pf` + `trace-model` `exp/w5d-dcache-pf`，Wave 5 `W5-D` 预取器冷路径 1 拍流水切分，零端口变化，同步 `DataPrefetcher.h`）：
  1. **`dcache_pf_berti_hist.sv`（F1→F2 1 拍切分）**：将 `fill_r_*_q` 驱动的 `infl` / `pfi` CAM 匹配与时间戳读出（`F1`，当拍即清 `infl_v_q` / `pfi_v_q` 并以 `ttg_onehot_mux` 直出选中项存入 `f1_*_q`）与 20b 减法、`clamp12`、`pf_fill_lat > dem_lat` 比较、`pfl` 写入、`srchq_q` 入队及 `lat_fb_*_q` 更新（`F2`）切分为两拍，彻底斩断 `dcache` 第一 `reg2reg` 墙 `fill_r_line_q → {srchq_q[lat], lat_fb_lat_q}`（`1.06 ns` 自 Top 25 清零）。
  2. **`dcache_pf_tstride.sv`（S1a→S1b 1 拍切分，无冒险零气泡）**：将原 Stage 1 拆为 `S1a`（仅做 `UniTab[32]` PC CAM、空/LRU 牺牲选槽、`u_lru_q` 更新与 `s1a_alloc_new` 初始化，命中时将 `{v, idx, idx_oh, vline, pline, vaneg, cyc}` 写入 `p1a_q`）和 `S1b`（直接用寄存独热 `p1a_q.idx_oh` 读 `UniTab[32]` 并完成 `d32`、`is_k1..k4`、并行 `sq4` 与 `np_raw` EWMA 及 `UniTab` 更新；同 PC 连续训练拍自然按序读写无转发无丢弃），消除独立 `dcache_pf` `u_pc_q → u_per_q4_q` 45 级链（`0.89 ns` 自 Top 10 清零）。
  3. **实测结果**：`dcache_pf_eq` 200k 拍 × 2 种子 × (`sim`+`synth`) 0 差 + 3 项故障注入全捕获；SPEC06 高权重 12 点抽测（`mcf`/`libquantum`/`omnetpp`/`gcc` vs `res_w4e_full_rec_f_4b4r_agu`）4 项几何平均 **`+0.0894%`**；8T `fm_gate` 78/78 PASS（7 项周期微移已更新 `scripts/ref_cycles.txt`）且与 `trace-model` 78/78 0 差。12nm 商用工艺 `dc-ultra` 独立 `dcache_pf`（`ULVT=0`, `0.667 ns`, 4C）：CPL **`0.89 → 0.86 ns`**（WNS `−0.28 → −0.25 ns`）、TNS **`−6,507.36 → −5,835.63 ns`（`−10.3%`）**、`Buf/Inv` `20,690 → 19,196`（`−1,494`）、面积 **`65,407.9 → 65,241.9 µm²`（`−0.25%`；`u_tstride` `16,566.7 → 15,475.4 µm²`，`−6.6%`）**、DRC `0/0`；新顶路径为 `u_tab/t1_hit_dl_q[1][cov][2] → dl_q[3][198]`（`0.86 ns`）。
- 2026-12-19（`rtl/w4c-lsu-pf`，Wave 4C 时序消墙 **W4-4**）：
  1. **`dcache_pf_berti_gen.sv`**：在 16→1 锦标赛树与 `dcache_pf` 三通道仲裁 / `xq` 去重 CAM 之间插入 1 拍输出寄存缓冲 `gen_best_q`（`gen_best_{v,sp,llc,sp_line,vcolor,xp_va,xp_neg,pg_p1,pg_m1}_q`，冷路径 +1 拍起始延迟，稳态仍保持 1 候选/拍；同步 `trace-model` `DataPrefetcher.h` `BertiHw`），所有 `gen_*` 输出变为纯 FF（0.06 ns），彻底斩断 47 级 `u_gen/gen_st_q → xq_va_q` 关键路径；
  2. **`dcache_pf.sv`**：在 `pf_xans_*` 入口新增 1 拍寄存 `xans_r_*_q`（同步 `trace-model` `DataPrefetcher.h` `seq_berti_hw()`），彻底斩断晚到 `pf_xans_v[3] → {gen_mask_q, l2_q, push_r_v_q}` 跨模块路径；
  3. **`dcache_pf_berti_hist.sv`**（0 周期等价）：将 4 项 `srchq_q` 从环形缓冲改为移位队列（队头恒为 `srchq_q[0]`）并在表项内预存 3-bit `sset`，消除 `srchq_head_q` 4:1 mux 与 `hset()`，将 `srchq_head_q → hist_q[hist_rset] → h1_ok_q` 压缩至 `< 0.75 ns`。
- 2026-12-18（`rtl/w3c-dcache-ptw-timing`，Wave 3C 时序墙消除 W16c）：① `dcache_pf.sv` 在入口对 `fill_valid`/`fill_line`/`fill_is_pf` 打 1 拍寄存（`fill_r_*_q`，与 `trace-model` `DataPrefetcher.h` `seq_berti_hw()` 1:1 同步），彻底切断 `dcache_s1 → u_fill → u_pf/u_hist` 跨模块路径；② `dcache_pf_tstride.sv` Stage 2（严格 0 周期）将 `ts * stride` / `pre_v * stride` / `l2cap * stride` 三个后置乘法器替换为 `t=0` 预计算的步长常数移位加表 + 扁平多路选择与单级 13b 加法，消除 `p1_q → p2_q` 内部时序瓶颈。
- 更早：EXP-062 四级流水化硬件 Berti；EXP-048 M3 硬件 Berti 替换 h1；预取器引入于 EXP-009。见 git 历史。
