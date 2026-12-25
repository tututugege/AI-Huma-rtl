---
module: dcache_pf
area: memsys
rtl: rtl/memsys/dcache/dcache_pf.sv
model: trace-model MemSubSystem/include/DataPrefetcher.h（类 `DataPrefetcher`，`RealDcache` 的成员 `pf`，没有自己的调度单元；它的 `seq()` 由 `RealDcache::seq()` 调用）
status: Wave 8 W8-A C1（`dcache_pf_berti_tab` T2 单级 16×16 两两锦标赛矩阵 + `t1_upd_oh_q`）严格 0 周期已验证（Formal CEC `cec_w8a_berti_tab_t2` UNSAT + 2/2 1-bit FI SAT CEX；`dcache_pf_eq` 400k 拍 0 差 + FI；`doc_lint=0`、`lint` 42 目录+`lint_chip`+`lint_soc` 0 告警、`fm_gate` 85/85 PASS 0 周期差）
depth: 12nm 商用工艺 8C `compile_ultra`（`0.667 ns`, `RVT+LVT`, `ULVT=0`, `real` 44 宏, `0/0` DRC）：`dcache` WNS **`−0.28 → −0.20 ns`（`+80 ps`）**、CPL **`0.87 → 0.78 ns`（`−90 ps`）**、Levels **`43 → 21`**、TNS **`−11,706.82 → −7,994.74 ns`（`−31.7%`）**；Top-20 中 `u_pf/u_tab` = **`0/20`**（由 `10/10` 清零，`t1_hit_dl_q → dl_q` 降至 `0.75 ns` / `−0.17 ns`）；`u_pf/u_tab` 面积 **`14,312.4 → 13,728.4 µm²`（`−4.1%`）**
---

# dcache_pf 设计文档

## 1. 职责

L1 数据缓存的统一预取器 **Timely-Berti（Unified Far-Berti Prefetcher）**，将硬件 **Berti（16 路去重历史表 + 虚拟地址增量 + 复用 LSU 空闲 DTLB 口跨页翻译）** 与轻量无除法器 **Timely-Stride（32 项 `UniTab[32]` + L1 Near / L2 Far 双窗口高水位流式生成器）** 融合在单一模块内，实现零状态重复：
- **共享延迟测量与历史表**（`dcache_pf_berti_hist`）：8 组 × 16 路 FIFO 历史表，按 `(pc, vline)` 全组去重保留最早时间戳；16 项在途需求缺失表 `infl`、16 项在途预取发包表 `pfi`（由 `dcache` 真实 S2 预取 MSHR 分配 `s2_pf_alloc` 经 1 拍寄存 `pfi_r_q` 驱动，含 **`LATEFIX`**：需求填充同样匹配/清除 `pfi`，迟到预取上报完整发出→填充延迟）、64 项预取填充延迟表 `pfl`、20 位循环周期计数器 `cyc_q`、4 项搜索队列 `srchq`；统一向 `dcache_pf_tstride` 导出 1 拍寄存延迟反馈 `lat_fb_q`（零重复延迟表）。
- **每 PC 增量表**（`dcache_pf_berti_tab`）：16 项全相联 PC 表（4 位精确 LRU），每项 16 个有符号 7 位增量槽（`-63..+63`）；两级流水 T1a/T1b + T2（每拍至多执行 1 次搜索，满 16 次结算 `cov >= 11` → L1、`cov >= 6` → L2 直推 `ext_pf`）。
- **Berti 突发生成器**（`dcache_pf_berti_gen`）：16→1 锦标赛选择器每拍输出 1 个候选（L1 优先、覆盖率高优先，`DEG=12`），带 `ack` 握手机制；同页 `st==1` 进 L1 `reqq`，同页 `st==2` 走 `ext_pf` 直推 L2，跨页候选进共享 `xq[8]`。
- **Timely-Stride 双窗口引擎**（`dcache_pf_tstride`）：32 项全相联 `UniTab[32]`（5 位精确 LRU、8 位有符号步长、3 位置信度、12 位 Q4 周期 EWMA、11 位延迟 EWMA、L1/L2 高水位 `NOOVL` 指针），采用无冒险 3 级流水线（S1 查表/步长/周期 EWMA → S2 零除法器前导 1 指数 + 3 位尾数 8 项倒数 LUT 计算 `tSteps` 及步长偏移 → S3 高水位判定与流式突发发射）与 2 项 L1 Near + 2 项 L2 Far 流式生成器（零 32 项 `candq` CAM）；L2 Far 候选（同页与跨页回填）均经 `ext_pf` 直推 `l2_cache`，绕过 L1D tag 探针与 16 项 L1 MSHR。与 Berti 互补共存（Timely-Stride 在 L1/L2/xq 仲裁优先，不抑制 Berti 多增量触发，SPEC06 386 点实测比互斥门控高 `+0.11%` 且省去跨模块 CAM 连线）。
- **共享跨页翻译队列与三通道仲裁**（`dcache_pf`）：统一管理 `trnq[4]`、共享 `xq[8]` / `xans[8]`（复用 LSU 空闲 DTLB 端口）及三路独立输出仲裁（L1 `reqq` via `push_r_q`、L2 直推 `ext_pf` via 纯 FF `ext_pf_r_q`、跨页 `xq`）。

它在模型里不是调度单元：`DataPrefetcher`（`PF_KIND` 默认 4，即 `Timely-Berti`）的输入由 `RealDcache::stage2` 写入，输出（`reqq` 队头与纯寄存 `ext_pf_r_q`）分别被 `RealDcache::stage1` 和 `AXI_L2` 读取，状态在 `RealDcache::seq` → `pf.seq()` 里更新。

## 2. 配置（现行默认）

常量都是各文件里的局部参数（`localparam`），不在 `ttg_cfg_pkg` 里；改动要改代码。

| 项 | 值 | 常量（文件） |
| --- | --- | --- |
| 请求 FIFO（`reqq`） | 8 项，去重 | `QD = 8`、`QW = 3`（`dcache_pf.sv`） |
| 训练事件 FIFO（`trnq`） | 4 项；每拍最多压入 2 个 load 事件、弹出 1 个 | `TRNQ_N = 4`（`dcache_pf.sv`） |
| 周期计数器 | 20 位，循环 | `cyc_q`（`dcache_pf.sv`） |
| 历史表 | 8 组 × 16 路，FIFO 替换，组号 = `pc[9:1]` 三段异或 | `HSETS = 8`、`HWAYS = 16`（`dcache_pf_berti_hist.sv`） |
| 在途需求缺失表 / 预取发出表 / 预取延迟表 | 16 / 16 / 64 项 | `INFL_N`、`PFI_N`、`PFL_N`（同上） |
| 搜索队列 | 4 项 | `SRCHQ_N = 4`（同上） |
| 增量范围 | 有符号 7 位，`-63..+63` 行，不为 0 | `srch_d`（同上） |
| PC 增量表 | 16 项全相联 PC × 每项 16 个增量槽，4 位精确 LRU | `DPCS = 16`、`DDELTAS = 16`（`dcache_pf_berti_tab.sv`） |
| 结算 | 每项每 16 次搜索结算一次：覆盖数 `≥ 11` → 进 L1（`st = 1`），`≥ 6` → 只进 LLC（`st = 2`），其余不发（`st = 0`） | `ROUND = 16`、`HI_COV = 11`、`LO_COV = 6`（同上） |
| 突发 | Berti 每次触发最多 12 个候选，每拍 1 个；Timely-Stride L1 Near `DEG_L1=4`（冷启最多 8，稳态 NOOVL 1 行/触发）、L2 Far `L2_MULT=2`（`MAX_LA=32`） | `DEG = 12`（`dcache_pf_berti_gen.sv`）；`UNIS = 32`、`DEG_L1 = 4`、`MAX_LA = 32`、`STRM_N = 2`（`dcache_pf_tstride.sv`） |
| 跨页 VA 队列 / 翻译结果队列 | 8 / 8 项（L2 Far 跨页仅在 `xq_n_p < 6` 时入队，为 L1 Near 留余量） | `XQN = 8`、`XAN = 8`（`dcache_pf.sv`） |
| 行号位数 | `PA_LINE_BITS = 30`（物理地址 `[35:6]`） | `LINE_W`（`dcache_pkg`） |
| MSHR 保留 | 0：只要有空项就能分配 | `dcache.sv`：`pf_free = mshr_free - ld_alloc_cnt - st_alloc_cnt`，`pf_ok = pf_cand & (pf_free != 0)` |
| 总开关 | RTL 无（固定开；原参数 `PF_EN` 2026-11-28 删除） | 模型：环境变量 `PF_ENABLE`（0 关闭） |

## 3. 接口

| 方向 | 信号 | 含义 |
| --- | --- | --- |
| 出 | `head_valid`、`head_line`、`head_llc`、`head_vcolor` | `reqq` 队头：非空、行号、恒为 `0`（L2-only 候选已走 `ext_pf` 直推 L2）、2-bit VIPT 虚拟页色 |
| 入 | `head_taken` | `dcache_s1` 这拍把队头送去探测了，下一拍弹出 |
| 入 | `s2_pf_alloc_v`、`s2_pf_alloc_line` | `dcache` S2 真实分配 L1 预取 MSHR（`!no_fill`）事件，在 `dcache_pf` 内打 1 拍寄存后写入 `pfi`（零 S2 关键路径影响） |
| 出 | `ext_pf_valid`、`ext_pf_line` | 纯寄存（`ext_pf_r_q`）直推 `l2_cache` `ext_pf_q[16]` 的 L2 预取侧带（承载 Berti `st==2` 与 Timely-Stride L2 Far，绕过 L1 MSHR） |
| 入 | `fill_valid`、`fill_line`、`fill_is_pf` | `dcache_s2_fill` 本拍的填充：需求填充用来量需求缺失延迟，预取填充用来量预取延迟 |
| 入 | `acc_valid / acc_line / acc_pc / acc_va / acc_miss / acc_pf_hit [NLD]` | 本拍第二级各 load 口的访问事件：物理行号、load 的 PC（32 位）、虚拟地址（39 位）、是否未命中、是否第一次用到预取行 |
| 出 | `pf_xq_v / pf_xq_va [38:0] / pf_xq_llc [NLD]` | 跨页候选：`xq` 队头最多 `NLD` 项的虚拟地址，送 LSU（`lp_l1`）借空闲 load 口的 DTLB 翻译 |
| 入 | `pf_xq_pop [2:0]` | LSU 本拍取走了几项（0..`NLD`） |
| 入 | `pf_xans_v / pf_xans_line / pf_xans_llc [NLD]` | 翻译成功的结果（物理行号），进 `xans` 队列 |

`dcache.sv` 总是实例化本模块。

## 4. 结构

```
 acc_* (≤2/拍) ─► trnq[4] ─(每拍 1 个)─┬─► dcache_pf_berti_hist (+LATEFIX) ─┬─► srch_r_q ─► dcache_pf_berti_tab ─► dcache_pf_berti_gen ─┐
                                        │         ▲  (lat_fb_q 纯 FF 共享)   └───────────────────────────────────┐                           │
 s2_pf_alloc ─► pfi_r_q ─► fill_* ──────┘         │                                                              ▼                           ▼
                                        └─► dcache_pf_tstride (3 级无除法器 UniTab[32] + L1/L2 流式生成器) ──► 共享三通道仲裁 + xq[8]/xans[8]
                                                ├─► push_r_q ─► reqq[8] ─► head_* (L1D S1 探针)
                                                ├─► ext_pf_r_q (纯 FF) ──► l2_cache ext_pf_q[16] (L2 直推，绕过 L1 MSHR)
                                                └─► xq[8] ─► LSU 空闲 DTLB ─► xans[8] ─► 回流 L1 reqq / L2 ext_pf
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `dcache_pf.sv` | 511 | 顶层：周期计数器、`trnq[4]`、1 拍寄存 `pfi_r_q`/`xans_r_*_q`、共享 `xq[8]`/`xans[8]`、三通道仲裁（L1 `reqq` / L2 `ext_pf_r_q` / 跨页 `xq`）、`reqq[8]`（并行 `head_taken=0/1` 去重解耦）与五个子模块互联 |
| `dcache_pf_berti_hist.sv` | 374 | 历史表（按组全组去重）、`infl[16]`、`pfi[16]`（含 `LATEFIX` 与空槽优先分配）、`pfl[64]`、移位队列 `srchq[4]`；H1/H2 两级搜索；导出寄存 `lat_fb_q` 供 `tstride` 共享 |
| `dcache_pf_berti_tab.sv` | 318 | 每 PC 增量表：T1a/T1b + T2 两级流水（T2 采用单级 16×16 上三角两两锦标赛矩阵直出独热 `m0_oh`/`m1_oh` + 预寄存 `t1_upd_oh_q`），触发读直接读寄存表 |
| `dcache_pf_berti_gen.sv` | 165 | Berti 突发生成器：16 选 1 锦标赛树 + 1 拍 `gen_best_q` 输出寄存（Wave 4C W4-4），输出同页/跨页候选并接受顶层 `gen_ack` 握手（`xq`/`xans` 已上移至 `dcache_pf` 共享） |
| `dcache_pf_tstride.sv` | 744 | Timely-Stride 引擎：32 项 `UniTab[32]` 无冒险 3 级流水（S1a/S1b 查表/步长/Q4 周期 EWMA、S2 并行前缀 leading-one + 预选 8b 移位元组 + 31 项纯 FF `mult_s` 倍表无末尾加法器、S3 高水位判定）+ 2 项 L1 Near / 2 项 L2 Far 流式突发队列 |

状态（全部寄存器）：`cyc_q`（20 位）；`trnq_q[4]`（PC、虚拟行号、物理行号、VA 符号位、是否未命中）；`reqq`：`q_line_q[8]`（26 位）、`q_llc_q[8]`、`q_head_q`、`q_cnt_q`；`srch_r_*_q`；hist：`hist_q[8][16]`（PC、行号、20 位时间戳）、`infl_q[16]`、`pfi_*_q[16]`、`pfl_*_q[64]`（12 位延迟）、`srchq_q[4]`；tab：16 项 PC、每项 16 个增量槽（增量、覆盖数、上轮覆盖数、`st`）、`cnt_q[16]`（5 位搜索计数）、LRU；gen：`gen_mask_q`、`gen_left_q`、`gen_vline_q`、`gen_ppn_q`、每槽增量 / `st` / 覆盖数，`xq_*_q[8]`、`xa_*_q[8]`。

## 5. 一拍内的数据流

1. **事件入队**：按 load 口顺序取前 2 个"未命中或首次使用预取行"的访问（`ttg_first_set` 两次），压入 `trnq`（满了丢弃）；`trnq` 非空时每拍弹出队头 1 个，作为本拍的训练 / 触发事件。
2. **历史与延迟**（`dcache_pf_berti_hist`）：需求未命中记入 `infl`（带时间戳）；需求填充命中 `infl` 时得到需求延迟，产生一次搜索；预取填充按 `pfi` 里的发出时间算出预取延迟存进 `pfl`；第一次用到预取行时用 `pfl` 里的延迟产生一次搜索。每个训练事件都按 `(pc, 虚拟行号)` 记进历史表（组内 FIFO 替换），同组已有同一条则不再记（保留最早的时间戳）。
3. **搜索**：搜索队列头与它所在组的 16 路历史逐路比较：同 PC、时间差不小于测得的延迟（"及时"）、行号差非 0 且在 `-63..+63` 内的路有效；16 个增量去重（同值只留最低路）。`srch_stall`（寄存级占用）时本拍不搜索。结果打一拍（`srch_r_*_q`）后送增量表。
4. **增量表更新**（`dcache_pf_berti_tab`）：T1a 按 PC 查表（未命中按 LRU 选牺牲项）并读出对应行，T1b 并行增量匹配与 `pick_k(16, 2)` 选出至多 2 个未命中新增量并预寄存 16-bit 独热写使能 `t1_upd_oh_q`；T2 插入最多 2 个没命中的新增量，位置先取无效槽，再取 `st == 0` 里覆盖数最低的槽（单级 16×16 上三角 5-bit `cov` 两两锦标赛矩阵直接生成 16-bit 独热 `m0_oh`/`m1_oh`，与纯 FF 回合结算 `kept_dl`/`ins*_dl` 并行计算并在末尾做单级 3:1 选通）；该 PC 满 `ROUND = 16` 次搜索时按覆盖数结算每槽的 `st` 并清计数。
5. **触发**：本拍弹出的训练事件按 PC 读增量表（读寄存的表，不经本拍更新），`st != 0` 的槽组成 `trig_mask`，非空则 `trig_go`。
6. **生成**（`dcache_pf_berti_gen`）：`trig_go` 时装载新突发（`gen_left = DEG = 12`，覆盖旧突发）；否则每拍用锦标赛选出键最大的槽（键 = `{st == 1, 覆盖数}`，即进 L1 的优先、覆盖数高的优先，同键低号赢），目标行 = 触发行 + 增量。同页：直接拼触发时的物理页号，进 `reqq`（`st == 2` 的标为只进 LLC）；跨页：虚拟地址进 `xq`（与队内页号比较去重），之后由 LSU 翻译，结果回 `xans`。`xans` 有结果时优先进 `reqq`，本拍同页候选让路。用掉的槽从 `gen_mask` 清掉。
7. **`reqq` 去重与写入**：`head_taken` 先弹出；候选与弹出后的各项逐项比行号，相同或已满则丢弃，否则写到 `head + cnt`。

## 6. 关键路径与深度

旧的 h1 步长预取器：单模块综合深度 **74 层**（2026-11-18；`scripts/synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`，生成门代理，不是时序）。现行 Berti 的数字见文件头 `depth:`（EXP-062：Yosys 75 层，`berti_tab` 最深）；本节没有重新测量。从代码读出的长路径（未综合验证）：

- **增量表**：T2 的"选两个插入位置 + 写表"和触发读之后的 `trig_mask`；EXP-062 已把 PC CAM 与 16×16 匹配切到 T1，与 T2 之间加寄存；
- **生成器**：16 选 1 锦标赛树 → 目标行加法（7 位低位和判断是否跨页，上一页 / 下一页页号与锦标赛并行预先算好）→ `xq` 去重（页号比较也与锦标赛并行）；
- **`reqq` 去重**：`push_line` 与 8 项逐项比较后才决定 `do_push`。

## 7. 与模型的差异和取舍

- 开关：模型是环境变量 `PF_ENABLE`（和 `PF_KIND`，默认 4 = 本设计），RTL 固定开（原参数 `PF_EN` 已删除），没有其他预取器可选；
- 模型的 `PF_BERTI_HWALLOC`（每次搜索最多分配几个新增量）在 RTL 里固定为 2；
- 模型的统计（`PfStats`、`PF_STATS`）是性能统计，RTL 没有；
- 模型 `BertiHw` 的注释写明它是本 RTL 的"每拍一个操作"规格，各表大小与 RTL 局部参数一一对应；
- 事件选择："前 2 个事件"在两边都按 load 口顺序。

模型里看起来不一致的地方：本次没有逐项核对。

## 8. 验证

- **门禁**：`scripts/fm_gate.sh`（78/78 PASS，周期逐个等于 `scripts/ref_cycles.txt`）。预取行为影响周期，所以周期相等同时验证了预取器；直接的预取程序有 `pf-stress`、`directed/memspec_pf.bin`。
- **关闭预取**：RTL 没有关预取的构建（`PF_EN` 参数已删除）；模型里关预取的门禁（`PF_ENABLE=0`）仅用于研究。
- **Linux**：`scripts/linux_gate.sh` / `linux_segments_cmp.sh`（26/26 窗 PT/UP 全等）。
- **Lint**：`scripts/lint.sh rtl/memsys/dcache`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh` 0 告警。
- **模块级独立测试**：`tests/dcache_pf_eq/`（随机事件流对拍 + 故障注入，Wave 3C 400k 拍 0 差 + 2/2 故障检出）。

## 9. 参数与开关速查

`dcache_pf` 的 `QD`、`QW`、`TRNQ_N`；`dcache_pf_berti_hist` 的 `HSETS`、`HWAYS`、`INFL_N`、`PFI_N`、`PFL_N`、`SRCHQ_N`；`dcache_pf_berti_tab` 的 `DPCS`、`DDELTAS`、`ROUND`、`HI_COV`、`LO_COV`；`dcache_pf_berti_gen` 的 `DEG`、`XQN`、`XAN`（都是局部参数）；`NLD`、`LINE_W`（`dcache_pkg`）。

## 10. 变更记录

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
