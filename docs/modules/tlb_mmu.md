---
module: tlb_mmu
area: backend
rtl: rtl/backend/tlb_mmu
model: trace-model back-end/Lsu/TlbMmu.cpp、back-end/Lsu/include/TlbMmu.h（类 `TlbMmu`，`Kind::DTLB`；LSU 的子模块 `RealLsu::dtlb`，没有单独的调度单元，在 `back.lsu` 的 `comb_translate` 里被调用）
status: Opt-4B / Wave 3E / Wave 4E 整核已验证（`DTLB_WALK_SLOTS=4` + `s19` 活锁修复；`lint` 42 目录 + `lint_chip`/`lint_soc` 0 告警，`tlb_mmu_eq` 600k 拍 + `tlb_mmu_dtlb_livelock` 5/5 PASS，`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `fm_gate` 78/78 零偏差，Linux 26/26 窗 PT/UP 100% 全等）
depth: 12nm 商用工艺 RVT+LVT 0.667 ns 权威 Tier 2c/2b（`CHAR_TCL_MISSES=0`, 0 DRC）：`back_top` `tlb_mmu` Tier 2c `reg2reg` −0.50→−0.40 ns（+100 ps）、WNS −0.6076→−0.6054 ns、TNS −13.2%、Area 26,639→24,220 µm²（−9.08%），`back_top` PT `u_dtlb` +110 ps、TNS +925.5 ns、Area −2,427 µm²；`front_top` `tlb_mmu_core_1_1_64_0` Tier 2c WNS −0.11→−0.10 ns、Area −8.15%，`front_top` 三方 PT WNS/CPL 逐位持平 −0.3034/0.9072 ns、`u_core` +220 ps、TNS +855.6 ns（另独立 0.05 ns I/O 初筛：19 级 / 0.54 ns / WNS 0.00 ns / −9.3% 面积，0.400 ns Fmax 1.69→2.00 GHz）
---

# tlb_mmu 设计文档

> - **2026-12-29 `rtl/w12-t2-memsys-fpu`（Wave 12 `P0-9`，严格 0-cycle：`tlb_mmu_core`/`tlb_mmu_lane` 30–33 级 walk alloc & `ptw_resp` 消墙）**：
>   1. **纯 FF `drain_asid_ok` 预比较**：在 `tlb_mmu_core` 中由纯 FF `walks_q[i].satp` 提前比较 `slot_asid_ok[i] = (satp_asid(walks_q[i].satp) == cur_asid)`，以 1-bit `drain_asid_ok = ptw_resp.perm[PERM_G] || |(drain_hit_oh & slot_asid_ok)`（ITLB 为 `early_asid_ok`）直接送入 `tlb_mmu_lane.refill_asid_ok`，消除 `ptw_resp → drain_asid` 16b mux + 5 路 16b ASID 比较器串联；
>   2. **并行 `fp_hit` + 扁平化 `seen_fp` LUT**：将 `fp_hit[l][3:0]` 与 64 项 CAM 完全并行预计算，并按 `miss_en[4:0]` 的 32 种组合展开 `fp_fire_lut`/`fp_cons_lut`，彻底消除 5×4 串行 `seen_fp` 级联纹波；
>   3. **投机无缺页空槽预选**：从纯 `slot_pre` 提前并行计算 `f_v_nofp`/`f_idx_nofp`/`fp_v_nofp`/`fp_idx_nofp` 与 `dst_nofp`，`fp_consumed_slot` 仅驱动末级 2:1 选择。

> - **2026-12-28 `rtl/a1-l1d-utag-v2`（A1-v2：DTLB 保持纯 FF Cycle 2 驱动 + 输出仅入 C3 FF，零 `tlb_mmu → dcache` 组合路径）**：`tlb_mmu` / `tlb_mmu_core` 本身在 Wave 9 `T3` 基础上接口与 RTL **100% 逐位不变**；4C 12nm DC（`0.667 ns`, `ULVT=0`）实测与 Wave 9 `main` 逐位全等（`25,402.9 µm²` / CPL `0.62 ns` / WNS `−0.03 ns` / `req→resp` `0.58 ns` 纯组合 `0.53 ns` / TNS `−17.55 ns` / `0/0` DRC）；DTLB 输出在 `dcache`（`s2s3_q`/`slot_addr_q`，`0.16 ns` `+0.43 ns` MET）直接打入拍末触发器 D 端，拼接 C2 Track 2 由 v1 `1.14 ns` 降至 **`0.64 ns`（`−500 ps`）**。
> - **2026-12-27 `rtl/w9-lsu-dtlb-t1t5`（Wave 9 `T3`：彻底消除 `lp_l1 ↔ dtlb` `slot_is_pf_q` 58 级组合回旋镖）**：
>   - **根因**：原 EXP-048 M3 在 `u_dtlb` 算出 `walk_next_v / walk_next_vpn` 后送回 `lp_l1`，由 `lp_l1` 做 4×27-bit 比较生成 `dtlb_pf_page_set / dtlb_pf_page_vpn` 再送回 `u_dtlb/u_core/slot_is_pf_q`，在 `core_tile` DC 上形成 58 级 LVT 回旋镖并拖累 `csr_status_satp` 出站；
>   - **改动（`tlb_mmu.sv`、`tlb_mmu_core.sv`，严格 0 周期，零改动 `icache_itlb.sv`）**：`tlb_mmu` 删除 `pf_page_set`/`pf_page_vpn`/`walk_next_v`/`walk_next_vpn` 4 个回环端口，改为正向输入 `req_is_pf [LSU_AGU_COUNT]`；`tlb_mmu_core` 新增参数 `FWD_REQ_IS_PF`（默认 `0` 保持 ITLB 及旧单测兼容，`tlb_mmu` 置 `1` 并通过既有低位连入 `req_is_pf`），在 `t=0` 与 64 项 CAM 并行完成 5 口同 VPN 预取标记 `lane_pf_tag[l]`，再以单级 `|(alloc_oh & lane_pf_tag)` 生成 `slot_is_pf_q` 与 `pf_page_v_q`/`pf_page_q`（在同拍 demand + prefetch 命中同页的边界下亦严格 100% 位精确等价）。

> - **Wave 4E DTLB `fault_pending` 跨类型硬缺页与槽位防抢占加固**：
>   - **根因**：在 Linux `s19`（未映射用户栈自动扩展页 `PTE = 0`）中，年轻投机 LOAD 在 lane 0..3 先占槽并触发硬缺页（`ptw_resp.fault = 1`），`fault_pending` 槽沿用 `LOAD` 上下文，导致 ROB 队首 STORE（lane 4）被 `same_ctx` 拒配并在同拍被 lane 0 新缺失立即驱逐，形成周期性活锁；另并发 `pf_x_` 预取会覆盖单页 `pf_page_q` 留下孤立 `fault_pending` 槽。
>   - **改动（`tlb_mmu_core.sv` `g_multi_walk`，端口与 ITLB 零改动，仅增 32 FF）**：
>     1. 每槽增 1-bit `fault_hard_q`（记录 `ptw_resp.fault`）：硬缺页（`!V`/保留位/超页未对齐/L0 指针）与 `(access_type, eff_priv, sum, mxr)` 无关，匹配同 `(vpn, satp)` 的任意口；权限缺页（`fault_hard = 0`）保持同 `(eff_priv, sum, mxr)` 检查，且依据 Sv39 合法项 `W => R`（`!perm_ok(LOAD) => !perm_ok(STORE)`）允许 `STORE` 消费 `LOAD` 权限缺页槽，同时保持 `LOAD` 不可窃取 `STORE` 缺页槽（守住 `403.gcc` COW/dirty-bit 回归）；
>     2. 每槽增 1-bit `slot_is_pf_q`（随 `pf_page_set` 锁存），确保多路并发预取缺页全部就地丢弃，不污染 `fault_pending`；
>     3. 每槽增 6-bit 饱和年龄 `fp_age_q[0..3]`（`0..63`，覆盖 `LSU_RQ_SIZE=24` 与 `STQ_SIZE=48` 轮转周期）：仅当纯寄存 `pre_fp_evict[i] = walks_q[i].active && walks_q[i].fault_pending && (&fp_age_q[i])` 为真时允许 Pass 2 回收 `fault_pending` 槽，杜绝新到缺页同拍被抢占引发的 ping-pong 活锁；
>     4. **0-cycle 时序解耦**：将 `drain_refill` 载荷（`vpn/level/global/xlat`）直接取自 `ptw_resp` 并与 `ttg_first_set` 并行 `drain_slot_ok` 选槽解耦，同时将 64-bit `satp` / 27-bit `vpn` / `perm_ctx_ok` 比较直接前移至纯寄存 `walks_q` 并行执行（末级再由 1-bit `drain_clear`/`drain_set_fault` 门控）；
>     5. **实测 12nm 商用工艺 DC（4C 标准 `compile_ultra`，`0.667 ns`，`RVT+LVT`，`ULVT=0`）**：`tlb_mmu` **WNS `0.00 ns`、TNS `0.00 ns`、CPL `0.61 ns`、Cell Area `23,537.7 µm²`（组合面积 `16,574.8 µm²`，较 Wave 3E `16,611.3 µm²` 略降 `-36.5 µm²`）、0 DRC**。

> **Wave 3E TLB/PTW 并发挽回（DTLB 4-Slot Multi-Miss + HoL-Free Response）**：
> - **背景**：Wave 3D `W3a`（DTLB miss 下一拍发 PTW）+ Wave 3C `W13B`（`mem_route → ptw` 响应寄存一拍）将 `429.mcf` 拖慢 `-4.02%`（全集 `-0.95%`），根因是单槽串行 DTLB/PTW 放大了高频 STLB 命中与页表遍历延迟。
> - **改动（`tlb_mmu_pkg.sv` / `tlb_mmu_core.sv`）**：仅当 `!FETCH`（DTLB）时将单一 `walk_q` 升级为 `DTLB_WALK_SLOTS = 4` 个并发槽 `walks_q[0..3]`（每槽增 1-bit `fault_pending`）+ 2-bit 发射轮转指针 `rr_issue_q`（`FETCH = 1` 的 ITLB 保持原单槽逻辑零开销）：
>   1. **无条件 `consume()` 杜绝 HoL 死锁**：`ptw_resp_valid` 到达时无条件置 `ptw_resp_consumed = 1` 释放总线；若匹配槽且权限 OK 则当拍 `refill` 并清槽，若为 `fault`/权限错则锁存 `fault_pending = 1`（预取页 `pf_page_q` 直接丢弃），留待原请求重试时报缺页，绝不阻塞其他槽位；槽满时允许回收 `fault_pending` 槽；
>   2. **保留 W3a 切拍**：新 miss 仅登记槽（`req_sent = 0`），下一拍由 `rr_issue_q` 从纯 FF `walks_q` 轮转选 1 槽发往 PTW，保持 `req_vaddr → ptw_req_*` 0 组合路径；
>   3. 顶层接口 `tlb_mmu.sv` 与 `tlb_mmu_core.sv` 端口**完全不变**；
>   4. **实测 12nm 商用工艺 DC（4C `dc-ultra`，`0.667 ns`，`RVT+LVT`，`ULVT=0`）**：`tlb_mmu` CPL **`0.59 ns`、WNS `0.00 ns`、TNS `0.00 ns`、Cell Area `23,482.7 µm²`、0 DRC**（与原单槽 `0.59 ns` 持平且面积略减）；全量 `lint.sh`（42 目录 + `lint_chip` + `lint_soc`）0 告警、`fm_gate` **78/78 PASS（78/78 0 周期差，0 SVA / 0 FM 差异）**。

> **Wave 3D 时序消墙（`rtl/w3d-lsu-exu-timing` — W3a + W9b）**：
> - **W3a（`tlb_mmu_core.sv`，Type B）**：新建 walk 时置 `walk_b.req_sent = 1'b0`，取消同拍直发 PTW；`ptw_req_valid = walk_issue = translate && walk_q.active && !walk_q.req_sent && ptw_req_ready`，`ptw_req_vpn = walk_q.vpn`、`ptw_req_root_ppn = walk_q.satp[21:0]` 完全由纯寄存 `walk_q` 驱动（1 拍后发 PTW，附 SVA 守护 `walk_issue` 与 `b_any / early_consume / a_retire` 互斥），彻底斩断 `lsu → dtlb → ptw/STLB SRAM` 跨模块长链；同步更新 `trace-model` `TlbMmu.cpp` 与 `icache_top.cpp`。
> - **W9b（`tlb_mmu_pkg.sv` / `tlb_mmu_store.sv` / `tlb_mmu_lookup.sv` / `tlb_mmu_lane.sv` / `tlb_mmu.sv`，Type A 0-cycle）**：
>   1. DTLB（`STORE_ADJ = !FETCH`）在表项回填时预存 1-bit `is_mmio`（`mk_xlat` 计算，`tlb_mmu_lane` 兼顾 Sv39 1 GiB 大页 `ppn[19:18] == 2'b01` 与 `vaddr[29:28]` 边界及直通模式，附 `ifndef SYNTHESIS` SVA 逐拍核验 `resp_mmio[l] == is_mmio_paddr(resp_paddr[l])`），新增 `resp_mmio [LSU_AGU_COUNT]` 输出供 LSU `lp_l1` 直接使用，消除 LSU L1 侧 7 路 32-bit 物理地址区间比较器；
>   2. `tlb_mmu_lookup.sv` 的 `g_adj` `64→1` 翻译载荷选通拆分为分层 `4×16 + 4→1` 独热多路器，压减 64 路扁平负载。
> - **实测 12nm 商用工艺 DC（4C 标准 `compile_ultra`，`0.667 ns`，`RVT+LVT`，`ULVT=0`）**：`tlb_mmu_core` CPL `0.59 ns`、WNS `0.00 ns`、TNS `0.00 ns`（`29,754.4 µm²`）；`req_vaddr/req_valid → ptw_req_*` 为 **`No paths`**，`walk_q → ptw_req_valid` `0.16 ns`（`+0.43 ns` slack），`resp_mmio` `0.59 ns`（`0.00 ns` slack）。`tlb_mmu_eq` 200k×3 模式 0 误、`fm_gate` 78/78 零偏差。

> **0-cycle 关键路径与级数优化（`rtl/tlb-0cyc`）**：
> - 切断 `walk_q -> u_early -> early_consume -> walk0 -> walk_same -> u_first_a -> a_ok -> refill_end -> u_store/tags_overlap -> entry_valid_q` 36 级长链：
>   1. `walk_satp_match = (walk_q.satp == satp)` 在 `tlb_mmu_core` 中单点直接由 `walk_q` 计算，`walk_vpn_match[l]` 由 `walk_q.vpn` 直接比较，不再经 `early_consume` 门控；
>   2. 利用**在途遍历不在表不变量**（`walk_q.active` 为真时 `u_store` 中不存在匹配 `(walk_q.vpn, satp_asid(walk_q.satp))` 的有效项，且 `translate && !early_consume` 时 `refill0_valid == 0`），将 `a_req_raw[l]` 彻底与 64 项 CAM `u_lookup` 及 `u_early` 解耦（`a_req_raw[l] = walk_q.active && walk_satp_match && walk_vpn_match[l] && live[l]`），`u_first_a` 与 `a_perm_ok` 同 `u_early` 全并行；附 `ifndef SYNTHESIS` SVA 逐拍核验不变量；
>   3. `a_ok` 为真必蕴含 `walk_q.satp == satp` 与 `!early_consume`，故 `refill1` 与 `early_refill` 逐位全等，`refill_end` 恒为 `early_refill`（消除 `a_ok ? refill1 : early_refill` 多路器），使 `u_store` 的 64 路 `tags_overlap` 与 `u_early`/`u_first_a`/`write_en` 完全并行；`tags_overlap` 与 `vpn_match` 采用 Sv39 显式级位掩码消除 `max_lvl` 比较器；
>   4. 在 `tlb_mmu_core` 中单次计算 64 项共享 `entry_asid_ok[i]` 供所有翻译口（与 peek 口）复用（64 路代替 320 路 16-bit 比较器）；`tlb_mmu_lane` 共享 `rf_tag_match` 并将三路 `port_base`/`compose_paddr_adj`/`perm_ok` 折叠为查表/回填双路 + 末级 2:1 选择；`walk_b` 仅对 28b 逐口差异字段（`vpn` + `is_store`）做 5:1 选择。
>
> **EXP-070 后端子系统时序优化（0 周期变化）**：
> - 在 `tlb_mmu_pkg` / `tlb_mmu_lane` / `tlb_mmu_core` / `tlb_mmu` 中随翻译结果并行输出 29-bit `resp_paddr_p1` / `resp_paddr_m1`（兼容 Sv39 4K/2M/1G 大页与直通模式），将原 LSU L1 侧 `paddr[31:3] ± 1` 29-bit 加法器移出 EXU/LSU ↔ DTLB 跨模块关键路径。
>
> **EXP-051 里程碑 B 升级**：`tlb_mmu_core` 新增参数 `NPEEK`（DTLB 保持 `NPEEK = 0` 零改动；ITLB 当时设 `NPEEK = 2`，fe-2ahead 单组 3-block ahead 前端起 `icache_itlb.sv` 设 `NPEEK = 1`），提供纯只读组合翻译口（复用 `entry_valid/entry` 与同拍 `refill_end`，先查 `refill_end` 再查表，含直通 / 规范地址 / 权限检查，精确对齐 `TlbMmu::peek_translate`，零额外 PTW walker、不改替换状态）。

## 1. 职责

后端的数据 TLB（DTLB）和它的页表遍历客户端。每个物理 AGU 口有一个翻译口（`LSU_AGU_COUNT = 5` 个），一拍内最多服务 5 个请求；响应同拍组合返回给 LSU（没有输出寄存器）。每拍做这些事：

1. 对每个有效请求：直通（M 态或 satp 的 MODE 不是 Sv39 时地址不翻译）、非规范地址报缺页、查 64 项全相联表加权限检查，命中则给出物理地址，权限不符给缺页；
2. 表里没有时走页表遍历：DTLB（`!FETCH`）维护 `DTLB_WALK_SLOTS = 4` 个并发遍历槽 `walks_q[0..3]`（含 `fault_pending` / `fault_hard_q` / `slot_is_pf_q` / 6-bit `fp_age_q` 防 `s19` 活锁）+ 轮转指针 `rr_issue_q`，ITLB（`FETCH = 1`）保持单槽；遍历请求在登记下一拍由纯寄存槽发往共享 PTW（W3a），响应回来后无条件消费释放总线、回填 TLB 或锁存 `fault_pending`；
3. 三种互斥的拍：`fence`（SFENCE.VMA：清表和遍历）、`cancel`（流水线 flush 或误预测：丢掉在途遍历，通知 PTW）、`translate`（正常服务请求）；`fence` 优先于 `cancel`；fence / cancel 的拍所有请求都得不到响应。

模型里 DTLB 是 `RealLsu` 的成员（`TlbMmu dtlb{DTLB_ENTRIES, Kind::DTLB}`），`comb(fence, cancel, req, resp, n)` 在 `RealLsu::tlb()` 里被调用（`comb_translate` 阶段，请求按口序依次服务），`seq()` 在 `RealLsu::seq()` 里调用；它不是调度单元，内部没有阶段。RTL 里 `tlb_mmu`（顶层，只做端口适配）是独立模块，实例在 `back_top`（`u_dtlb`）。I-cache 的 ITLB 复用同一个核心 `tlb_mmu_core`（`rtl/frontend/icache/icache_itlb.sv`，`LANES = 1`、`FETCH = 1`、`ENTRIES = ITLB_ENTRIES` = 64），不属于本模块的顶层，但它的行为由本文第 5 节的核心决定。

## 2. 配置（`ttg_cfg_pkg` / `tlb_mmu_pkg`，现行默认）

| 名字 | 值 | 含义 |
| --- | --- | --- |
| `LSU_AGU_COUNT`（`LANES`） | 5 | 翻译口数 = 物理 AGU 数（口 0、1 只给 load，口 2、3 load 与 STA 共用，口 4 只给 STA，见 lsu.md 第 2 节） |
| `DTLB_ENTRIES`（`ENTRIES`） | 64 | TLB 项数，必须是 2 的幂（`tlb_mmu_store` 里 `$error` 检查） |
| `XLEN_BITS` | 64 | 现行配置是 rv64，`tlb_mmu_pkg.RV64 = 1`：Sv39 |
| `ASID_W` | 16 | `satp[59:44]` |
| `LEVELS` / `VPN_PART_W` / `VPN_W` | 3 / 9 / 27 | 页表级数、每级 VPN 位数、`vaddr[12 +: 27]` |
| `LVL_W` | 2 | 叶子级别：0 = 4 KiB，1 = 2 MiB，2 = 1 GiB |
| `VLOW_W` | 30 | 最高级叶子保留的虚拟地址低位数（`12 + 9 × 2`） |
| `PPN_W` | `PPN_BITS = 24` | 物理地址参数化为 `PA_BITS = 36` 位（64 GiB），PTE 中 `ppn[23:0]` 构成 `PA[35:12]` |
| `PERM_W` | 8 | PTE 低 8 位 `D A G U X W R V` |
| `IDX_W`（顶层参数） | 6 | 请求带的项号位宽：`max(LDQ_IDX_WIDTH, STQ_IDX_WIDTH)`，响应原样带回 |

一个表项（`tlb_mmu_entry_t`）：标签 `global_page(1) + asid(16) + level(2) + vpn(27) = 46` 位，翻译 `level(2) + ppn(20) + perm(8) = 30` 位，共 76 位，另有一个单独的有效位（在 `tlb_mmu_store` 里）。walk 寄存器（`tlb_mmu_walk_t`）：`active(1) + req_sent(1) + vpn(27) + access_type(2) + satp(64) + eff_priv(2) + mxr(1) + sum(1) = 99` 位——walk 要记住发起它的请求的翻译上下文，回填的权限检查用这个上下文，不用后来请求的。

`tlb_mmu_pkg` 里仍保留 `RV64 = 0`（Sv32）的分支（`ASID_W = 9`、`LEVELS = 2` 等），现行配置不用。

## 3. 接口

端口按模型的 `TlbMmu::Req / Resp` 和 PTW 的 walk 端口命名：

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `req_valid / req_vaddr / req_entry_idx / req_is_store / req_is_pf [LSU_AGU_COUNT]` | 每个物理口一个请求；`req_is_store` 区分 load 和 store；`req_is_pf` 正向标明该口为 Berti 跨页预取翻译请求（Wave 9 `T3`，取代原 `pf_page_* / walk_next_*` 回环） |
| 入 | `csr_status_satp [XLEN_BITS]`、`csr_status_privilege [1:0]`、`csr_status_mstatus_mxr / _sum / _mprv`、`csr_status_mstatus_mpp [1:0]` | 翻译上下文 |
| 入 | `rob_bcast_fence`、`rob_bcast_flush`、`dec_bcast_mispred` | `fence` 清表；`cancel = rob_bcast_flush \|\| dec_bcast_mispred`。`back_top` 接的是 `rob_fence_q` 和 `rob_flush_q`（全局 flush 和 fence 晚一拍），误预测不晚 |
| 入 | `ptw_walk_req_ready`、`ptw_walk_resp_valid / _fault / _vpn [27] / _leaf_ppn [PPN_W] / _leaf_perm [8] / _leaf_level [2]` | PTW 的 walk 端口：能否接受请求、响应（出错，或叶子的 ppn / perm / level） |
| 出 | `resp_valid / resp_result [1:0] / resp_paddr [PA_BITS-1:0] / resp_entry_idx [IDX_W]  [LSU_AGU_COUNT]` | 响应：`resp_valid = req_valid && translate`；`resp_result`：0 未命中（还在走遍历，请再试）、1 命中、2 缺页；`resp_entry_idx` 是请求的项号原样带回 |
| 出 | `ptw_walk_req_valid / _req_vpn [27] / _req_root_ppn [PPN_W-1:0]` | 遍历请求：页号和 `satp[PPN_W-1:0]`（根页表） |
| 出 | `ptw_walk_resp_consumed`、`ptw_walk_flush` | 本拍消费了 PTW 的响应；本拍 fence 或 cancel，让 PTW 丢弃在途遍历 |
| 出 | `resp_paddr_p1 / resp_paddr_m1 [PA_BITS-4:0] [LSU_AGU_COUNT]`、`resp_mmio [LSU_AGU_COUNT]`、`resp_pa_ovf [LSU_AGU_COUNT]` | 物理地址 `paddr[PA_BITS-1:3] ± 1`（33 位，EXP-070）、1-bit 预存 MMIO 标记（Wave 3D W9b）与 1-bit 直通高位越界钳位标记 `dtlb_bare && RV64 && (req_vaddr[63:PA_BITS] != '0)`（Wave 8 W8-C `C3d`，在 `tlb_mmu` 顶层生成，零改动 `tlb_mmu_core` 端口，消除 LSU 88 个 36-bit 比较器） |
| 入 / 出 | （旧）`pf_page_set`、`pf_page_vpn` / `walk_next_v`、`walk_next_vpn`（Wave 9 `T3` 已自 `tlb_mmu` 顶层移除，改由正向 `req_is_pf[LSU_AGU_COUNT]` 传入 `tlb_mmu_core` `FWD_REQ_IS_PF=1`；`icache_itlb` 仍以 `FWD_REQ_IS_PF=0` 保持兼容） | L1D 预取器跨页翻译：当 LSU 在空闲 load 口上为预取候选发起翻译时，随请求同步传入 1-bit `req_is_pf`；`tlb_mmu_core` 在 `t=0` 与 64 项 CAM 并行预计算同 VPN 预取标记 `lane_pf_tag[l]` 并由 `alloc_oh` 直接生成 `slot_is_pf_d` 与 `pf_page_d`，零跨模块组合回环（见文末"EXP-048 M3 补充"） |

## 4. 结构

```
 req[5] ─► tlb_mmu_lookup ×5（每口 64 项并行比较，重填去重保独热，直接 onehot 选翻译）─┐
 tlb_mmu_store（64 项 + valid 位 + 替换指针 repl_q）──────────────────────────────┤
 ptw resp ─► tlb_mmu_early（walk 的响应已回时提前退休）─► 拍首状态（walk0 / refill0）│
 walk_q ──────────────────────────────────────────────────────────────────────────┤
                                                                                   ▼
                  tlb_mmu_lane ×5（并行：各口自己的 miss / 同页 / 权限 / 两种回填视图下的结果）
                                                                                   │
          A 选择（first_set：第一个在 walk 页上缺失的口）  B 选择（first_set ×3，三种情况预先选好）
                                                                                   ▼
          walk_d / refill（写 store）/ PTW 请求、consume、flush        各口结果 = 末级三选一（视图 1 / 退休口 / 视图 0）
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `tlb_mmu_pkg.sv` | 252 | 常量（响应码 `RES_MISS / RES_HIT / RES_FAULT` 是唯一定义，LSU 的 `lp_l1` 按名导入）、类型（`tlb_mmu_tag_t / _xlat_t / _entry_t / _walk_t / _ptw_resp_t`）、权限检查 `perm_ok`、VPN 级位匹配 `vpn_match`、标签匹配 `tag_match`、重叠判定 `tags_overlap`（显式级位掩码）、物理地址合成 `compose_paddr / compose_paddr_adj`、`satp_on / satp_asid`、规范地址检查 `va_canonical`、有效特权级 `effective_priv` |
| `tlb_mmu.sv` | 102 | 顶层：端口适配，实例化 `tlb_mmu_core`（`FETCH = 0`、`ENTRIES = DTLB_ENTRIES`），`cancel = flush \|\| mispred` |
| `tlb_mmu_core.sv` | 607 | N 口翻译核心（DTLB `DTLB_WALK_SLOTS = 4` 多槽与 ITLB 单槽共用）：共享 64 项 `entry_asid_ok`、`fault_hard_q`/`slot_is_pf_q`/`fp_age_q`（Wave 4E）、W3a 纯 FF 发 PTW、提前退休、解耦的 A / B 两次选择与恒等 `refill_end` |
| `tlb_mmu_lane.sv` | 135 | 一个口自己能算的部分：直通 / 非规范 / 命中 / 缺失、共享 `rf_tag_match`、查表与回填两路并行 `compose_paddr / compose_paddr_adj / perm_ok` + 末级 2:1 选择；`HAS_ADJ = !FETCH` 剥离 ITLB 不用的 `paddr ± 1` 逻辑 |
| `tlb_mmu_lookup.sv` | 80 | 一个口的查表：接收核心共享的 `entry_asid_ok`，仅做 64 项 27-bit `vpn_match` 并行比较，由 `tlb_mmu_store` 重填去重保独热，直接 `ttg_onehot_mux` 选翻译（`HAS_ADJ=0` 时仅选 30b `{level,ppn,perm}`） |
| `tlb_mmu_early.sv` | 35 | walk 的响应已到时的提前退休：用 walk 寄存器里保存的上下文判权限，产生本拍回填 |
| `tlb_mmu_store.sv` | 123 | TLB 阵列：valid 向量 + 项 + 轮转替换指针；回填时用并行 `tags_overlap` 清除重叠旧项保独热（`(entry_valid_q & ~overlap) \| repl_oh`），fence 清 valid 和指针；`STORE_ADJ = !FETCH` 使 ITLB 不例化 `ppn_p1/m1`（省 2,560 FF） |

状态：`entry_valid_q [64]`、`entry_q [64]`（项内容不复位，只在 valid 置位时被读）、`repl_q`（6 位轮转指针，复位 0）、`walk_q`（99 位）。没有"挂起的回填"状态：模型里"本拍 comb 写、本拍 seq 提交"的影子在 RTL 里就是组合信号 `refill_end` 和 `walk_d`，回填当拍旁路给各口、时钟沿写阵列。

## 5. 一拍内的数据流

### 5.1 模式

`translate = !fence && !cancel`。fence 的拍：所有口无响应，`store` 清所有 valid 和 `repl_q`，walk 清空，不消费 PTW 响应（`ptw_walk_resp_consumed = 0`），同拍的回填被丢弃（`write_en = refill_valid && !fence`）。cancel 的拍：所有口无响应，walk 清空，PTW 的响应如果对应 walk 的页则被消费（无论是否出错），可用的那个响应仍然回填进表。两种拍都使 `ptw_walk_flush = 1`。

### 5.2 提前退休（`tlb_mmu_early`）

walk 在途（`active && req_sent`）且 PTW 的响应对着 walk 的页（`resp.vpn == walk.vpn`）时，响应在任何口被看之前先"退休"：用 walk 寄存器里保存的 `access_type / eff_priv / sum / mxr` 判权限，响应无错且权限通过才产生本拍回填（`refill_ok`）。translate 拍只消费可用的响应（出错或权限不符的留给请求同页的口去报缺页）；cancel 拍消费所有对应 walk 的响应；fence 拍不消费。ITLB（`FETCH = 1`）在 translate 拍没有提前退休，响应由请求该页的取指口或 cancel 退休。

### 5.3 各口并行

每个口（`tlb_mmu_lane`，`valid = req_valid && translate`）：有效特权级 `effective_priv`（非取指且当前 `privilege == M` 且 `mprv == 1` 时用 `mpp`，否则用 `privilege`，对齐 D06）；直通（`eff_priv == 3` 或 satp 的 MODE 不是 8）：命中，`paddr = vaddr`（rv64 且 `vaddr[63:32] != 0` 时为 `32'h7fffffff`，落在 RAM 之外）；非规范地址（`vaddr[63:38]` 不是全 0 或全 1）：缺页；否则查表（64 个标签并行比较：`global_page` 或 `asid` 相等，且每一级 VPN 在叶子级别及以上相等），命中和拍首回填 `refill0` 命中都做权限检查（`perm_ok`：取指要 X，load 要 R 或 `mxr && X`，store 要 W，U 态要 U，S 态不能碰 U 页取指、也不能在 `sum = 0` 时碰 U 页，A 必须置位，store 要 D）得到命中或缺页。表里没有则"缺失"（`miss0`）。

### 5.4 共享的 walk：两次选择

模型里 5 个口按口号顺序依次服务，每个口看到前面的口留下的 walk、回填和 PTW 状态（口 0 优先级最高）。真正会改变共享状态的口一拍最多两个，RTL 并行算出来：

- **A**：拍首 walk 在途时，第一个"在 walk 页与 satp 上活跃（`live && walk_satp_match && walk_vpn_match`）"的口。由于在途遍历不变量保证了 `walk_q.active` 期间表中必无 `(walk_q.vpn, satp_asid(walk_q.satp))` 匹配项，且 `translate && !early_consume` 蕴含 `refill0_valid == 0`，因此 `a_req_raw` 无需等待 64 项 CAM `u_lookup` 或 `u_early`，直接送入 `ttg_first_set` 与 `a_perm_ok`，再以 `!early_consume` 与 `early_done` 汇合产生 `a_issue / a_consume / a_retire / a_ok`。
- **B**：walk 拍首空闲（任何缺失口，视图 0），或被 A 退休（A 之后的缺失口：A 成功时用视图 1，A 出错时用视图 0），第一个缺失的口启动新 walk，固定置 `req_sent = 1'b0`（W3a：下一拍由纯寄存 `walk_q` 发往 PTW）。三种情况各有一个 `ttg_first_set`，最后按情况选，仅对 28-bit 口差异字段（`vpn` + `is_store`）做 5:1 选择，其余共享上下文（`satp / eff_priv / mxr / sum`）直接拼装。
- 回填载荷唯一：`a_ok` 成立时必有 `walk_q.satp == satp` 且 `!early_consume`，故 A 产生的回填与 `early_refill` 逐位全等（`refill_end = early_refill`）。每个口只需对 `table_xlat` 与 `early_refill.xlat` 两路并行计算 `compose_paddr / compose_paddr_adj / perm_ok`，末级由单一 `use_rf_xlat = retire || (rf_tag_match && (use_refill1 || refill0_valid))` 做 2:1 选择。

### 5.5 提交

`walk_d`：fence 或 cancel → 空；否则 B 选中的口启动的新 walk（`walk_b`，`req_sent = 0`）；否则 A 退休 → 空；否则纯寄存 `walk_issue` 发了请求 → `req_sent = 1`；否则拍首 walk 不变（被提前退休消费了则为空）。回填（`a_ok` 或拍首的 `refill0_valid`）在时钟沿写进 `entry_q[repl_q]`，`repl_q` 加 1（绕回）。PTW 请求（`ptw_walk_req_valid = walk_issue`）的 `vpn` 和 `satp[21:0]` 纯取自寄存态 `walk_q`。`ptw_walk_resp_consumed = early_consume || a_consume`。

## 6. 关键路径与深度

### 6.1 权威 12nm 商用工艺 Tier 2c + Tier 2b `--pt-only`（`main` `8bd7caf` 真实边界约束，`CHAR_TCL_MISSES=0`，0 DRC，4 核标准 `compile_ultra`）

| 作用域 / 口径 | Base (`8bd7caf`) | New (`1fd6023`) | 变化 |
| --- | --- | --- | --- |
| **`back_top` Tier 2c (`tlb_mmu`, `tlb_mmu_char.tcl`)** | WNS `−0.6076 ns` / 内部 `reg2reg` `−0.50 ns` / TNS `−3,861.74` / Area `26,638.87 µm²` | **WNS `−0.6054 ns` / 内部 `reg2reg` `−0.40 ns` / TNS `−3,352.47` / Area `24,220.48 µm²`** | **`+2.2 ps` / `reg2reg +100 ps` / TNS `−13.2%` / Area `−9.08%`** |
| **`back_top` Tier 2b `--pt-only`（2.34M cells）** | 全局 WNS `−0.61 ns` / TNS `−77,839` / `u_dtlb` `−0.60 ns` / 直通 max `0.540 ns` | **全局 WNS `−0.61 ns` / TNS `−76,913` / `u_dtlb` `−0.49 ns` / 直通 max `0.400 ns`** | **全局零退化 / TNS `+925.5 ns` / `u_dtlb +110 ps` / 直通 `−25.9%` / Area `−2,427 µm²`** |
| **`front_top` Tier 2c (`tlb_mmu_core_1_1_64_0`)** | WNS `−0.11 ns` / CPL `0.06 ns` / Area `11,037.62 µm²` / Cells `26,327` | **WNS `−0.10 ns` / CPL `0.05 ns` / Area `10,137.88 µm²` / Cells `21,093`** | **`+10 ps` / `−10 ps` / Area `−8.15%` / Cells `−19.9%`** |
| **`front_top` Tier 2b `--pt-only`（694K cells, 111 真实 SRAM 宏，三方对照）** | Orig & T2C-Base WNS `−0.3034 ns` / CPL `0.9072 ns` / TNS `−24,176` / `u_core` `−0.30 ns` | **全局 WNS `−0.3034 ns` / CPL `0.9072 ns` / TNS `−23,320` / `u_core` `−0.08 ns`** | **三方全局 WNS/CPL 0.0000 ns 逐位持平 / `u_core +220 ps` / TNS `+855.6 ns` / Area `−515 µm²`** |

### 6.2 独立模块（统一 `0.05 ns` I/O 初筛与 Fmax 探测，12nm 商用工艺 9T `RVT+LVT`, `ULVT=0`）

| 版本 / 口径 | 时钟 | 逻辑级数 | CPL | WNS | TNS | 单元面积 |
| --- | --- | --- | --- | --- | --- | --- |
| 基线 `exp093_dc`（`dc-ultra-fast`） | `0.667 ns` | `36` | `0.73 ns` | `−0.12 ns` | `−650.94 ns` | `28,200 µm²` |
| 基线 `dc_base_ultra`（标准 `compile_ultra`） | `0.667 ns` | `17` | `0.54 ns` | `0.00 ns` | `0.00 ns` | `26,165 µm²` |
| **优化后 `dc_new`（标准 `compile_ultra`）** | `0.667 ns` | **`19`** | **`0.54 ns`** | **`0.00 ns`** | **`0.00 ns`** | **`23,744 µm²` (−9.3%)** |
| 基线 `dc_base_fmax`（标准 `compile_ultra`） | `0.400 ns` | `18` | `0.51 ns` | `−0.19 ns` (`1.69 GHz`) | `−1388.86 ns` | `28,160 µm²` |
| **优化后 `dc_new_fmax`（标准 `compile_ultra`）** | `0.400 ns` | **`17`** | **`0.42 ns`** | **`−0.10 ns` (`2.00 GHz`)** | **`−632.49 ns`** | **`25,949 µm²` (−7.9%)** |

优化前 `exp093_dc` 顶路径为 `walk_q[vpn] → u_early → early_consume → walk0 → u_lane.walk_same → u_first_a → a_ok → refill_end → u_store/tags_overlap → entry_valid_q`（36 级 / `0.73 ns`）；`dc_base_fmax` 下 reg2reg 顶路径为 `tag_q → u_lookup → a_ok → write_en → u_store`（`0.52 ns`），reg2out 为 `tag_q → u_lookup → u_lane → resp_paddr`（`0.51 ns`）。优化后在途遍历不变量切断了 `u_lookup → a_ok → u_store`，`refill_end = early_refill` 切断了 `a_ok → tags_overlap`，`entry_valid_q` 彻底退出 reg2reg 前 10；`0.400 ns` 推满时 reg2reg 与 reg2out 均降至 `0.42 ns`（Fmax `1.69 → 2.00 GHz`）。

| 改动 | 提交 | 作用 |
| --- | --- | --- |
| 不变量解耦 `a_req_raw`、`refill_end = early_refill`、共享 ASID、双路 `u_lane`、28b `walk_b`、`tags_overlap` 级位掩码 | `rtl/tlb-0cyc` | 12nm 商用工艺 `0.667 ns` 零违例且面积 −9.3%（相对 `exp093_dc` 36→19 级、CPL 0.73→0.54 ns、面积 −15.8%）；`0.400 ns` Fmax `1.69 → 2.00 GHz` |
| 各口并行，A / B 两次选择代替口与口之间的串行链；`ttg_first_set` 对数深度 | `1d8688e` | 深度代理 163 → 67（在 261bd67 之前合入） |

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的：

- 模型 `TlbMmu` 按口序依次服务请求，用 `walk_next_ / refill_ / port_` 传递一个口留给下一个口的状态；RTL 并行计算，口间依赖用 A、B 两次 first-set 表达（第 5.4 节）。两者的行为在 EXP-042 时用 `tests/tlb_par` 逐拍比较过（该测试已在 64d5dbb 删除，见第 8 节）；
- `peek_translate`（前端 FE_IPF 的无副作用翻译）和 `warm_install`（快速预热回放装载 TLB 状态）：模型的仿真辅助，RTL 没有；
- 表项内容：模型 `TlbEntry` 在 fence 后整项清零，RTL 只清 valid，无效项的内容不可观察；
- 模型 `ppn` 是 44 位，`compose_paddr` 按 PA36 取 36 位；RTL 的表项和 PTW 响应存 `ppn[23:0]`（`PPN_W = PPN_BITS = 24`，PA36），物理地址相同；
- 权限不符时的 `resp_paddr`：模型给 0；RTL 的 `tlb_mmu_lane.port_result` 在命中表项或回填的分支里先合成 `paddr` 再判权限，所以权限缺页的口的 `resp_paddr` 是合成值而不是 0。LSU 只在 `resp_result == 命中` 时读 `resp_paddr`（`lp_l1` 的 `tl_l / tl_s`），所以不可观察；
- 模型的 `Resp.valid` 对无效请求口为 0，fence / cancel 拍整个响应为 0；RTL 的 `resp_valid = req_valid && translate`，其余字段在 `resp_valid = 0` 时不关心。

RTL 与模型保持一致的细节（读模型时容易误判为 bug）：

- cancel 拍已到的合法响应仍会回填进表，出错或权限不符的响应也被消费；
- 响应出错、且之后没有同页请求时，ITLB 响应留在 PTW 端口直到同页请求或 cancel/fence；DTLB（`DTLB_WALK_SLOTS = 4`）则无条件 `consume()` 释放总线并将 `fault_pending` 锁存在对应槽（配合 `fault_hard_q` / `slot_is_pf_q` / `fp_age_q` 防止 `s19` 活锁）；
- `walk.satp != satp`（整字比较，含 ASID）会让同页请求被当作"别的页的 walk"，返回未命中；
- ITLB 一次只有一个 walk；DTLB 最多 4 个并发 walk 槽、每拍最多向 PTW 发 1 个请求（由 `rr_issue_q` 从纯 FF 槽轮转选择）。

在代码里看到的可疑点（只记录，没有改）：

- 文件头的 `Ref:` 注释仍引用旧模型函数名（`TlbMmu::top_comb / translate_lsu_ports / flush / cancel_pending_walk / core_comb / lookup_table_comb / consume_completed_walk_refill`、`BackTop::comb_lsu_mmu`、"reference model commit 2f31e8d"），现行 `TlbMmu.cpp` 里是 `comb / translate_one / take_completed_walk / make_refill / seq`，语义对应但名字已不存在；
- `tlb_mmu_pkg.sv` 里 `RV64 = 0`（Sv32）的各分支现行配置不用。

（PTW 侧已核对：`ptw_walk` 消费 `ptw_walk_req_vpn` 27 位与 `ptw_walk_req_root_ppn` 22 位，见 [ptw_walk.md](ptw_walk.md)。）

## 8. 验证

- **最新整核门禁（2026-12-11，`rtl/tlb-0cyc`）**：`lint.sh`（41 目录 + `lint_chip` + `lint_soc`）0 告警；`tests/tlb_mmu_eq`（DTLB 5 口 + ITLB 1 口 + 2 peek 口，`sim` / `-DSYNTHESIS` / `--x-initial unique` 三模式各 200,158 拍 = 600,474 拍 + 故障注入验证）0 错误；`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1` `fm_gate` 78/78 全通且 0 周期差（含 `tlb_mmu_core` 不变量 SVA 逐拍检查）；Linux 26/26 窗（每窗 5.1M 指令，含 Sv39 遍历/ASID/超页/fence）PT/UP 指纹 100% 全等。
- **整核门禁**：`scripts/fm_gate.sh`，78 个程序，逐条提交对功能模型、周期对参考表 `scripts/ref_cycles.txt`。涉及翻译的：`pf-stress`（缺页压力）、`trap-precise-store`、`directed/memspec_pf`（错误路径上缺页的 load），以及所有在 M 态直通下的访存。M 态以外的 Sv39 翻译主要靠 Linux 检查点覆盖。
- **定向活锁测试**：`tests/tlb_mmu_dtlb_livelock/run.sh`（5 场景覆盖 Wave 4E `s19` 硬缺页与 `LOAD→STORE` 权限缺页，`5/5 PASS`）。
- **Linux**：`scripts/linux_gate.sh`（从复位启动，RTL 对模型）和 `scripts/linux_segments_cmp.sh`（26 窗检查点）：Sv39、ASID、fence、页表遍历在这里被真正用到。
- **Lint**：`scripts/lint.sh`（含 `lint_chip.sh` 与 `lint_soc.sh`，并对 `rtl/backend/tlb_mmu` 与 `rtl/frontend/icache` 独立检查）。
- **模块级等价测试**：`tests/tlb_mmu_eq/`（`eq_top.sv` + `run.sh`），将 `tlb_mmu_core`（DTLB 5 口与 ITLB 1 口 + 2 peek 口）与独立串行黄金参考模型并排逐拍对比，覆盖 `a_ok` + view 1 + 同拍 `walk_b`、4K/2M/1G 超页与全局/ASID 去重、`paddr ± 1` 跨页进借位、同拍 `cancel`/`fence`/`pf_page_drop`、64 项绕回与 20 万拍随机压力。
- 旧体系的 trace 回放 + 随机 trace + 变异检查已随 `spec/` 一起退役。

## 9. 参数与开关速查

`DTLB_ENTRIES`、`ITLB_ENTRIES`、`LSU_AGU_COUNT`、`XLEN_BITS`（`ttg_cfg_pkg`）；`RV64`、`ASID_W`、`LEVELS`、`VPN_PART_W`、`VPN_W`、`LVL_W`、`VLOW_W`、`PPN_W`、`PERM_W`（`tlb_mmu_pkg`）；`tlb_mmu_core` 的参数 `LANES`、`FETCH`、`ENTRIES`；`tlb_mmu` 的参数 `IDX_W`。

## 10. 变更记录

- **2026-12-28（`rtl/a1-l1d-utag-v2`，A1-v2 Cycle-2 纯 FF 驱动与 C2→C3 切拍）**：`tlb_mmu` / `tlb_mmu_core` 保持与 Wave 9 `main` 逐位不变（4C 12nm DC `25,402.9 µm²` / CPL `0.62 ns` / WNS `−0.03 ns` / `req→resp` `0.58 ns` / TNS `−17.55 ns` / `0/0` DRC）；LSU/DCache 将 DTLB 输出直接打入 C2→C3 FF D 端（`dcache` `dtlb2dc_* → outputs` **`No paths`**、`dtlb2dc_ok/pa → FF` `0.16 ns` MET），彻底消除 v1 `1.14 ns` `tlb_mmu → dcache` 拼接墙。
- **2026-12-27（`rtl/w9-lsu-dtlb-t1t5`，Wave 9 Track 1 `T3` 严格 0 周期消除 `lp_l1 <-> dtlb` 回环）**：`tlb_mmu.sv` 移除 `pf_page_{set,vpn}` 与 `walk_next_{v,vpn}` 回环端口，改为正向输入 5-bit `req_is_pf[LSU_AGU_COUNT]` 并以 `FWD_REQ_IS_PF=1` 实例化 `tlb_mmu_core.sv`（`icache_itlb.sv` 保持 `FWD_REQ_IS_PF=0` 零改动）；`tlb_mmu_core.sv` 在 `t=0` 与 64 项 CAM 并行预计算同 VPN 跨口预取聚合标记 `lane_pf_tag[l]`（覆盖同拍 demand+prefetch 同页角落，100% 逐位等价）并由 `alloc_oh` 直接驱动 `slot_is_pf_d`/`pf_page_d`。验证：`tests/w9_lsu_dtlb_eq`（50k×2 闭环 + 同 VPN 角落 + FI3）、`tests/tlb_mmu_dtlb_livelock`（5/5，参数化至 PA36）、`doc_lint=0`、`lint=0`、`fm_gate` **92/92 PASS（0 周期差）**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS**；12nm 商用工艺 4C DC A/B（`0.667 ns`, `ULVT=0`, `0 VER-721`）：`tlb_mmu` REG2REG WNS **`−0.01 → 0.00 ns`（MET）**、CPL `0.61 → 0.59 ns`、逻辑深度 **`36 → 29` 级（`−7` 级）**、TNS **`−2.95 → 0.00 ns`（387 → 0 违例）**；IO WNS **`−0.01 → 0.00 ns`（MET）**、深度 **`32 → 16` 级（`−16` 级）**、TNS **`−2.60 → 0.00 ns`（437 → 0 违例）**；面积 `25,482.1 → 25,454.9 µm²`（**`−27.2 µm²`**，FF `8,648` 零增），DRC **`0/0`**。
- **2026-12-25（`rtl/w8c-lsu-dtlb`，Wave 8 W8-C `C3d`）**：`tlb_mmu.sv` 新增 1-bit/口输出 `resp_pa_ovf[LSU_AGU_COUNT] = dtlb_bare && RV64 && (req_vaddr[i][XLEN_BITS-1:PA_BITS] != '0)`（不改 `tlb_mmu_core.sv` 端口，零影响前端 ITLB；附 SVA 逐拍核验 `resp_pa_ovf` 与 `32'h7fff_ffff` 钳位及页内偏移重构恒等），消除 LSU LDQ/STQ 88 个 36-bit 比较器。验证：`w8c_lsu_eq` C3d 4/4 定向（含 PA36 正常/高位非零/直通与 Sv39 命中 `0x7fff_ffff`）+ `doc_lint=0` + `lint=0` + `fm_gate` **85/85 PASS（`cycle_diffs=0`）**；12nm 商用工艺 Tier 1（Yosys + PrimeTime CCS STA，`clk=0.667 ns`，`mode=none`）A/B：`tlb_mmu` CPL `1.11 → 1.05 ns`（**`-60 ps`**）、TNS `-1,063.5 → -645.4 ns`（**`-39.3%`**）、Area `26,950.7 → 26,961.6 µm²`（`+0.04%`，0 额外 FF）。
- **2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）**：`tlb_mmu_pkg` / `tlb_mmu` / `tlb_mmu_core` / `tlb_mmu_lane` / `tlb_mmu_lookup` / `tlb_mmu_store` 全面参数化至 `PA_BITS = 36`、`PPN_W = PPN_BITS = 24`（`resp_paddr[35:0]`、`resp_paddr_p1/m1[32:0]`、`ptw_walk_req_root_ppn[23:0]`）；修复 `mk_xlat` 与 `tlb_mmu_lane` 1 GiB 大页 `is_mmio` 判据为高比特归约（`ppn[PPN_W-1:18] == '0 / 1`），防止 `PA >= 4 GiB` 被误判为 MMIO；直通模式 `vaddr[63:PA_BITS] != 0` 时返回 `36'h0_7fff_ffff`；同步修正 `back_top.sv` `ptw_walk_resp_leaf_ppn` 端口宽为 `[PPN_W-1:0]`。
- **2026-12-20（`rtl/w4e-ipc-recovery`，代码 `8a90296`）**：Wave 4E 修复 Linux `s19` DTLB `fault_pending` 活锁（新增 `fault_hard_q`/`slot_is_pf_q`/`fp_age_q[0..3]` 共 32 FF + 0-cycle 解耦 `drain_refill`）；新增 `tests/tlb_mmu_dtlb_livelock`（5/5 PASS），12nm 商用工艺 DC WNS `0.00 ns` / CPL `0.61 ns` / `23,537.7 µm²` / 0 DRC，`fm_gate` 78/78 0 周期差，Linux 26/26 窗 PT/UP 100% 全等。
- 2026-12-15（`rtl/priv-spec-fix`，特权合规加固 Wave 2，`D06`）：`tlb_mmu_pkg::effective_priv` 增加 `privilege == 2'd3 (PRV_M)` 门控，确保 `mstatus.MPRV` 仅在 M 态对数据访存生效。

- 2026-12-12（`rtl/tlb-0cyc`，代码 SHA `1fd6023`）：0-cycle 关键路径与逻辑级数优化（在途遍历不在表不变量解耦 `a_req_raw`、`refill_end = early_refill` 消除 `a_ok` 串行链、共享 64 项 `entry_asid_ok`、`u_lane` 双路折叠、`walk_b` 28b 窄选择、`tags_overlap` 显式级位掩码），新增 `tests/tlb_mmu_eq` 并排随机/定向等价测试；权威 12nm 商用工艺 Tier 2c/2b（`CHAR_TCL_MISSES=0`, 0 DRC）：`back_top` `tlb_mmu` `reg2reg +100 ps` / `u_dtlb +110 ps` / 面积 −9.08% / 全局 TNS `+925.5 ns`，`front_top` `tlb_mmu_core_1_1_64_0` WNS `+10 ps` / 面积 −8.15% / 三方 PT 全局 WNS/CPL 逐位持平 `−0.3034/0.9072 ns` / `u_core +220 ps` / TNS `+855.6 ns`（另独立 0.05 ns I/O 初筛 `19` 级 / `0.54 ns` / WNS `0.00 ns` / −9.3% 面积，`0.400 ns` Fmax `1.69 → 2.00 GHz`）；通过全仓 `lint`、`tlb_mmu_eq` 600k 拍+故障注入、`fm_gate` 78/78 0 周期差（开 `SOC_XINIT_UNIQUE=1`）及 Linux 26/26 窗 PT/UP 100% 全等。
- 2026-11-29 清理 D：去重（周期不变，本目录 RTL 不变）。`lp_pkg::MMU_MISS / MMU_HIT / MMU_PF`（与 `RES_MISS / RES_HIT / RES_FAULT` 同值）删除，`lp_l1` 改为导入 `tlb_mmu_pkg::RES_*`。LSU 寄存器 PL12 里的 DTLB 结果另有编码（命中 = 0），改名 `lp_pkg::PL12_TLB_*` 以区分，二者不互相赋值。
- 2026-11-28 清理：删 `tlb_mmu_lane` 只被异或吸收的输入 `ptw_resp_level / ptw_resp_ppn` 及 `tlb_mmu_core` 对它们的驱动、`tlb_mmu_core` 一处无效 waiver；`tlb_mmu_pkg` 的 UNUSEDPARAM waiver 收窄到常量段（周期不变）。另删没有消费者的输出 `resp_hit`。
- 2026-11-28（文档核对，无 RTL 变化）：ITLB 现在 `NPEEK = 1`；`tests/tlb_par` 已在 64d5dbb 删除；接口补 `resp_paddr_p1/m1`、`pf_page_*`、`walk_next_*`；文件表行数；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
- 2026-11-28（`rtl/exu-clean`，EXP-072）：`tlb_mmu.sv` DTLB 口数随 `LSU_AGU_COUNT = 5`（真 5 物理口）统一口径并微调端口注释/参数映射，零逻辑行为变化；通过 `lint` 0、strict+SVA `fm_gate` 77/77、`soc_gate --linux` 12/12 与 Linux 26/26 窗对齐。
- 2026-11-21（`rtl/fe-2fetch-2taken`，EXP-051 里程碑 B）：`tlb_mmu_core` 新增参数化只读 CAM peek 读口 `NPEEK`（DTLB `NPEEK=0` 零改动；ITLB `NPEEK=2` 服务双块 B 与 FDIP，先查同拍 `refill_end` 再查表，零额外 PTW walker）。Yosys 综合 `tlb_mmu` 46,624 单元 / 61 层（不变）；通过 `lint_chip` 0、`fm_gate` 68/68 与 Linux 27 窗对齐。
- 2026-11-17（exp/agu-share）：`16de223` EXP-TLBPORTS 第 3 步：DTLB 每个物理 AGU 一个口（`LSU_AGU_PHYS = 5`），请求自带访问类型（`tlb_mmu / tlb_mmu_core / tlb_mmu_lane`：口类型由参数改为输入 `req_is_store`），响应按口回给 LSU；这是 261bd67 之后对本目录的唯一提交。
- 2026-11-17：`1d8688e` EXP-042：口并行、`ttg_first_set` 对数深度，深度代理 163 → 67（在 261bd67 之前）。
- 2026-11-16：`8abb7ab` RTL 清理（删旧生成器和 spec/，折叠部分 rv32 条件）；2026-11-11：`72f2cd9` rv64 第 3 步：Sv39 TLB 和页表遍历器。
- 更早：见 git 历史。
- 2026-11-29 清理：`tlb_mmu_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。

## EXP-048 M3 补充：预取跨页页表遍历丢弃

Wave 9 `T3` 起，DTLB（`FETCH=0`）由 LSU 正向传入 5-bit `req_is_pf[LSU_AGU_COUNT]`（取代原 `pf_page_{set,vpn}` 与 `walk_next_{v,vpn}` 回环）。当 LSU 在空闲 load 口上为预取跨页候选触发新的页表遍历时，`tlb_mmu_core`（`FWD_REQ_IS_PF=1`）利用 `t=0` 预计算的同 VPN 预取聚合标记直接置位 `slot_is_pf_q` 与 `pf_page_q`；若该遍历以页故障结束，下拍由 `early_pf_drop` 直接静默回收该遍历状态而不向任何指令报错（对应 `TlbMmu.cpp:287`）。
