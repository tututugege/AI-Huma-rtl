---
module: ptw_walk
area: memsys
rtl: rtl/memsys/ptw_walk
model: trace-model MemSubSystem/include/MemPtwBlock.h、include/PtwWalkPort.h（调度单元 `mem_subsystem.ptw_block`，类 `MemPtwBlock`，阶段 `comb_request`、`comb_feedback`；类全部写在头文件里）
status: Wave 8 W8-A C8（`ptw_walk_engine` 纯 FF `dtlb_q` 选槽/`idle` 选 PWC/纯 FF `state_q` `event_hit` + `ptw_walk_l2tlb` 32 项并行 1-hot PWC 查/写）严格 0 周期已验证（Formal CEC `cec_w8a_ptw_walk` UNSAT + 2/2 FI SAT CEX；`tb_w8a_ptw_route_eq` 50k 拍 `sim`+`synth` 0 差 + 2/2 FI；`doc_lint=0`、`lint` 0 告警、`fm_gate` 85/85 PASS 0 周期差）
depth: 12nm 商用工艺 8C `compile_ultra`（`0.667 ns`, `RVT+LVT`, `ULVT=0`, `real` 8 宏, `0/0` DRC）：`ptw_walk` WNS **`−0.34 → −0.15 ns`（`+190 ps`）**、CPL **`0.80 → 0.75 ns`（`r2r` 到达 `0.92 → 0.75 ns`, `−170 ps`）**、Levels **`42 → 20`**、TNS **`−1,499.77 → −372.59 ns`（`−75.2%`）**、Comb Area **`9,588.3 → 8,650.2 µm²`（`−9.8%`）**、Total Area **`45,740.2 → 45,011.8 µm²`（`−1.6%`）**、**`0/0` DRC**（PWC 路径彻底退出 Top-10，落回 STLB SRAM 宏底板）
---

# ptw_walk 设计文档

> **Wave 3E TLB/PTW 并发挽回（Decoupled 2048-Entry L2 STLB + 32-Entry PWC + DTLB 4-Slot Queue）**：
> - **背景**：在完整保留 `W3a` / `W13B` 1.0 GHz 切拍的前提下，将 L2 STLB 查找与 PTW 内存遍历解耦并扩容至 8-wide 标准规模（2048 项 STLB + 32 项 PWC），彻底消除单 PTW 阻塞 STLB 命中的瓶颈（SPEC06 INT 较 Wave 3 `+2.35%`，反超 `main` `+1.37%`，`429.mcf` `+15.70% vs main`）。
> - **改动（`ptw_walk.sv` / `ptw_walk_engine.sv` / `ptw_walk_l2tlb.sv`，顶层端口完全不变）**：
>   1. **L2 STLB 扩容至 2048 项（512 组 × 4 路）+ 66-bit 无损压缩编码**：索引 `idx = vpn[8:0] ^ vpn[17:9]`（9 位），由于 `(idx, vpn[26:9])` 与 27-bit `vpn` 双射无损且 `perm[5]` 即 `global`，STLB 载荷从 76-bit 压缩为 `{root(20), vpn[26:9](18), ppn(20), perm(8)} = 66 bits`，精准落入 4 块 `512x72` 1RW 宏（总 SRAM 面积 `24,773 µm²`，比原 1024 项 4 块 `256x140` 的 `25,116 µm²` 还略小，Macro 数维持 4 块，单拍独立写任意路，无 RMW）；PWC 扩至 `L2TLB_PWC_ENTRIES = 32` 项；
>   2. **DTLB 4 槽队列与 STLB 解耦查找**：DTLB 侧由 `dtlb_q[DTLB_WALK_SLOTS]`（4 槽）承接请求，独立于正在走页表的 PTW 状态机发起 STLB/SP 查表；命中 STLB/SP 立即置 `resp_ready` 由 2-bit 轮转 `dtlb_resp_rr_q` 返回给 DTLB，未命中则由 2-bit 轮转 `dtlb_ptw_rr_q` 排队进入共享 PTW 内存遍历引擎（防槽位饿死）；
>   3. **1RW SRAM 零冲突写缓冲 `stlb_wr_pend_q`**：页表遍历返回 4KB 叶子时先入 1 拍寄存写缓冲 `stlb_wr_pend_q`，下一拍占用 1RW SRAM 写口并屏蔽该拍 DTLB/ITLB STLB 读，保证 1RW SRAM 读写严格互斥且将 `event_data → SRAM D/ADR` 切开；
>   4. **实测 12nm 商用工艺 DC（4C `dc-ultra`，`0.667 ns`，`RVT+LVT`，`ULVT=0`，`real` SRAM 4 宏）**：`ptw_walk` CPL **`0.89 ns`、WNS `-0.29 ns`（等效 1.05 GHz，1.0 GHz MET）、Macro 4×`512x72` 1RW 宏（`24,773.2 µm²`）、Cell Area `39,558.1 µm²`（全核 `+0.20%`）、0 DRC**。

## 1. 职责

页表遍历器（page-table walker）：ITLB 和 DTLB 缺失时，由它按 Sv39 的三级页表从内存里读页表项（PTE，8 字节），找到叶子项后把结果还给发请求的 TLB。两个 TLB 共用这一个遍历器，一次只走一个遍历（round-robin 在两个客户之间选）。

遍历器自己不访问内存：它每拍最多发出一个"读这个地址"的请求，经 `mem_route` 借数据缓存的 P3 口（见 mem_route.md）去读；请求被接受时 `mem_route` 给"授权"（grant），PTE 回来时给"事件"（event），读没成功（冲突或等填充）时给"唤醒"（wakeup）让它重发。

1. **客户侧**（每个 TLB 一份）：锁存请求（DTLB 侧为 `dtlb_q[DTLB_WALK_SLOTS]` 4 槽并发队列，ITLB 侧为单槽），维护"挂起 / 在途 / 响应有效"状态，将响应寄存后给 TLB；
2. **统一 L2 TLB + Sv39 PWC**（`ptw_walk_l2tlb`）：**2048 项** 4 路组相联 4KB 页 STLB（**512 组 × 4 路**，PA36 下 74-bit 无损压缩 `{root(24), vpn[26:9](18), ppn(24), perm(8)}`，索引 `vpn[8:0] ^ vpn[17:9]`，3-bit 树 PLRU，`SYNTH_SMIC12_SRAM` 下每路组合 `512x72_wm + 512x8_wm`）+ 8 项大页 CAM（2MB/1GB，轮转替换）+ **32 项** Sv39 非叶页表项缓存 PWC（L2/L1 指针，轮转替换）；在 `sfence_flush`（`rob_bcast_fence`）时全清有效位；
3. **遍历器状态机**：选客户 → 1 拍 `PW_STLB_LK` 查 STLB/SP/PWC（命中 STLB/SP 直接发布叶子、总延迟 2 拍；命中 PWC L1 跳至 0 级单次读、命中 PWC L2 跳至 1 级两次读；全缺失则从 2 级开始）→ 读页表项 → 发布结果并回填 STLB/PWC；
4. **PTE 判断**：无效、`W` 无 `R`、保留位（`pte[63:54]` 及 `PA_BITS=36` 物理地址越界 `pte[53:34]`，即 `PA >= 64 GiB`）、非叶 PTE 保留位（`D/A/U`，`pte[7]/pte[6]/pte[4]`）、未对齐的大页、级别 0 上还是指针，都是缺页；有 `R` 或 `X` 是叶子；其余是指向下一级的指针。

模型对应一个调度单元 `ptw_block`（`MemPtwBlock::comb_request`：TLB 的请求进、读请求出；`comb_feedback`：授权 / 事件 / 唤醒进、更新状态、消耗 TLB 的请求）。

## 2. 配置（`memcpu_pkg`、`ttg_cfg_pkg`，现行默认）

| 项 | 值 | 来源 |
| --- | --- | --- |
| 页表 | Sv39：3 级，每级 VPN 9 位，PTE 8 字节 | `PT_LEVELS = 3`、`PT_VPN_PART_W = 9`、`PT_PTE_SHIFT = 3` |
| 客户 | 2：0 = DTLB，1 = ITLB | `PT_NCLIENT` |
| VPN 宽度 | 27 | `PT_VPN_W` |
| 根页号输入 | `PPN_BITS = 24` 位（`satp.ppn` 低 24 位） | `PT_PPN_IN_W = PPN_BITS` |
| 进入 36 位物理地址的页号 | `PPN_BITS = 24` 位（`PA[35:12]`，`64 GiB` 空间） | `PT_PPN_W = PPN_BITS` |
| 权限位 | 8 位（pte[7:0]） | `PT_PERM_W` |
| 叶子级别 | 2 位（0..2） | `PT_LVL_W` |
| 读请求 id | 4 位（与 `mem_route` 的路由 id 同宽） | `PT_ID_W = RT_ID_W` |
| L2 TLB（4KB STLB） | **2048 项**（512 组 × 4 路，3-bit 树 PLRU，索引 `vpn[8:0] ^ vpn[17:9]`，66b 无损压缩） | `L2TLB_ENTRIES` / `L2TLB_WAYS`（`ttg_cfg_pkg`），`4 × 512x72` 1RW 宏 |
| L2 TLB 大页 CAM | 8 项（2MB / 1GB，轮转替换） | `L2TLB_SP_ENTRIES`（`ttg_cfg_pkg`） |
| Sv39 PWC | **32 项**（L2/L1 非叶 PTE，轮转替换） | `L2TLB_PWC_ENTRIES`（`ttg_cfg_pkg`） |
| 数据字 | `XLEN_BITS = 64`，PTE 直接用 64 位 | |
| 状态更新时机 | 同频每拍更新（原 `cpu_en` 死端口已于 `rtl/tapeout-hier` 删除） | |

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `client_req_valid/vpn/root_ppn [PT_NCLIENT]` | TLB 的遍历请求（只在 `req_ready` 时发） |
| 入 | `client_resp_consumed`、`client_flush` | TLB 取走了响应；TLB 丢弃自己的遍历（冲刷 / 取消） |
| 入 | `sfence_flush` | 来自 `rob_bcast_fence`（`sfence.vma` 提交），清空 L2 TLB、大页 CAM 与 PWC 有效位（分支误预测 `client_flush` 不清 L2 TLB/PWC） |
| 入 | `grant_valid/req_id` | 读请求被数据缓存接受，并带路由 id |
| 入 | `event_valid/data/req_id` | PTE 回来了（64 位 + id） |
| 入 | `wakeup_walk` | 读没成功，请重发 |
| 出 | `client_req_ready`、`client_resp_valid/fault/vpn/leaf_ppn/leaf_perm/leaf_level` | 给 TLB，全是寄存器输出（时钟沿后才变，TLB 下一拍看到） |
| 出 | `issue_walk_read`、`walk_read_addr` | 要读的 PTE 地址，**纯 FF 零门输出**（`walk_req_v_q` / `{walk_req_addr_q, 3'b000}`），给 `mem_route` |

## 4. 结构

```
 ptw_walk (顶层：2 个 client 实例 + 1 个 engine)
   ├ ptw_walk_client ×2 : 每个 TLB 一份的请求锁存和响应寄存
   └ ptw_walk_engine    : 共享状态机（选客户、L2 TLB/PWC 查询、读请求、授权、PTE 事件、唤醒、冲刷）
        ├ ptw_walk_l2tlb: 统一 L2 TLB（256×4 SRAM + 8 项大页 CAM）+ 16 项 PWC
        └ ptw_walk_pte  : PTE 的判断（缺页 / 指针 / 叶子，PPN、权限）
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `ptw_walk.sv` | 98 | 顶层：连线（含 `sfence_flush`） |
| `ptw_walk_client.sv` | 107 | 客户侧 |
| `ptw_walk_engine.sv` | 588 | 状态机（DTLB 4 槽纯 FF `dtlb_q` 选槽 + `PW_STLB_LK` 解耦查表拍 + 纯 FF `state_q` `event_hit` + `stlb_wr_pend_q`） |
| `ptw_walk_l2tlb.sv` | 349 | 统一 L2 TLB（4 路 512×74b 1RW SRAM + 3-bit PLRU + 8 项大页 CAM）+ 32 项并行 1-hot 查/写 PWC |
| `ptw_walk_pte.sv` | 57 | PTE 判断（纯组合） |

状态：每个客户的 `pending_q`、`inflight_q`、`resp_valid_q`、`vpn_q`（27 位）、`root_q`（20 位）、响应的 `fault_q`/`leaf_ppn_q`/`perm_q`/`level_q`；引擎的 `dtlb_q[4]`（`dtlb_resp_rr_q`/`dtlb_ptw_rr_q`）、`stlb_wr_pend_q`、`state_q`（6 个状态）、`owner_q`、`rr_q`、`next_ppn_q`、`req_id_q`、`level_q`；`ptw_walk_l2tlb` 内的 4 路 512×66b 1RW STLB SRAM（4 宏 `512x72` 1RW 宏）、`stlb_rd_q`、`stlb_valid_q`、`stlb_plru_q`、8 项大页 CAM + `sp_rr_q`、32 项 PWC + `pwc_rr_q`。

引擎的六个状态（`ptw_state_e`）：`PW_IDLE`、`PW_STLB_LK`（1 拍 L2 TLB / 大页 CAM / PWC 查表）、`PW_FIRST_REQ`（要发第一次读，级别 2）、`PW_FIRST_WAIT`（第一次读已授权，等 PTE）、`PW_NEXT_REQ`（要发 PWC 跳转或下一级读）、`PW_NEXT_WAIT`。`FIRST_*` 是顶层读（Sv39 级别 2），`NEXT_*` 是之后所有的读（级别 1 或级别 0，真正的级别在 `level_q`）；本文件里 `l2_` 前缀只指 L2 TLB。模型 `WalkState` 仍沿用旧名 `L1_*` / `L2_*`（同一含义）。

## 5. 一拍内的数据流

顺序与模型一致：请求进 → 选客户（发射 STLB 1RW SRAM 读）→ 下一拍 `PW_STLB_LK` 查 STLB / SP CAM / PWC →（若缺失）读请求 →（`mem_route` 处理）→ 授权 → PTE 事件（回填 STLB / SP CAM / PWC）→ 唤醒 → 冲刷 → `sfence_flush`。

1. **请求锁存**（客户）：`latch = req_valid && !(pending || inflight)`；锁存后本拍就能被选中（`pending_a`）。任何 `req_valid`（即使没锁存进去）和 `resp_consumed` 都会让旧响应作废。
2. **选客户**（引擎，只在 `PW_IDLE`）：`rr_q` 指向的客户优先，它没有挂起请求再看另一个；选中后状态变 `PW_STLB_LK`，`rr_q` 指向另一个客户，客户的 `pending` 变 `inflight`，并同步发起 4 路 1RW STLB SRAM 读（`lk_rd_idx = vpn[7:0] ^ vpn[16:9]`）。
3. **L2 TLB / SP CAM / PWC 查表**（`PW_STLB_LK`，第 T+1 拍）：用已寄存的 `stlb_rd_q` + `stlb_valid_q`、大页 CAM 和 PWC 匹配 `(cur_vpn, cur_root)`：
   - 命中 4KB STLB → 更新该组 3-bit 树 PLRU，发布叶子（总延迟 2 拍），回 `PW_IDLE`；
   - 命中大页 CAM（2MB/1GB）→ 发布叶子，回 `PW_IDLE`；
   - 命中 PWC（L1 优先于 L2）→ `next_ppn_q <= pwc_ppn`、`level_q <= 0(L1) 或 1(L2)`、转 `PW_NEXT_REQ`；
   - 全缺失 → `level_q <= 2`、转 `PW_FIRST_REQ`。
4. **读请求**（仅当 `state_q == PW_FIRST_REQ / PW_NEXT_REQ`，与 `select_any` 完全解耦）：`PW_FIRST_REQ` 时地址 = `{cur_root(20), VPN[2](9), 3'b0}`；`PW_NEXT_REQ` 时地址 = `{next_ppn_q, VPN[level_q], 3'b0}`。
5. **授权**：`grant_valid` 则 `*_REQ → *_WAIT`，记下 `req_id`。
6. **PTE 事件**：只有在 `*_WAIT` 状态且 `event_req_id` 等于已授权的 id 才处理。`ptw_walk_pte` 判断：
   - 缺页 → 给该客户发布"缺页"，回 `PW_IDLE`（不写 L2 TLB / PWC）；
   - 叶子 → 回填 STLB（`level == 0`，1RW 写第一无效路或 3-bit PLRU 淘汰路并更新 PLRU）或大页 CAM（`level > 0`，覆盖同项/第一无效/轮转 `sp_rr_q`），发布叶子，回 `PW_IDLE`；
   - 指针 → 回填 PWC（覆盖同项/第一无效/轮转 `pwc_rr_q`），`next_ppn_q <= pte[29:10]`、`level_q <= 本级 - 1`、转 `PW_NEXT_REQ`。
7. **唤醒**：`wakeup_walk` 且处于 `*_WAIT`，退回对应的 `*_REQ` 重发同一个读。
8. **冲刷**：`client_flush[owner_b]` 使遍历回 `PW_IDLE` 并清客户状态（不影响 L2 TLB / PWC）；`sfence_flush`（`rob_bcast_fence`）在时钟沿清空 STLB `valid/plru`、SP CAM `valid/rr` 与 PWC `valid/rr`。

## 6. 关键路径与深度

单模块综合深度 **44 层**，面积 **5,446 cells**（含 `21 $mem_v2`、206 FFs；`ptw_walk`；2026-11-22；`scripts/synth_depth.sh l2tlb2 ptw_walk`，`SYNTH_ABC="strash;balance;map" SYNTH_NO_MEMPRIO=1`）。综合报告最长路径：`\g_client[0].u_client.inflight_q` → `vpn_a` → `u_l2tlb.pwc_l1_hit` → `stlb_pwc_go` → `u_engine.state_q`（44 层，较加入 L2 TLB 前的 47 层更浅，因 `PW_FIRST_REQ/PW_NEXT_REQ` 的 grant 与 PTE 判别已从 `select_any -> state_b` 路径解耦）。

- 4 路 512×66b STLB 为 4 颗 `ttg_sram_1rw`（`TAG = "L2TLB_STLB"`，`DEPTH = PT_STLB_SETS = 512`，`WIDTH = STLB_ENTRY_W = 66` → **`4 × 512x72` 1RW 宏**，`24,773.2 µm²`）；有效位与 PLRU 位于同步复位触发器中；写操作经 1 拍 `stlb_wr_pend_q` 与读互斥；
- L1 ITLB / DTLB 关键路径完全不受 L2 TLB 影响。

## 7. 与模型的差异和取舍

- **陈旧响应的处理**：模型有"丢弃额度"`walk_drop_resp_credit`（冲刷时若正在等响应则加一，之后到达的 id 不匹配的响应被丢弃并减一），RTL 没有这个计数，只靠 id 比较（4 位）和状态（不在 `*_WAIT` 就忽略）；
- **回放事件**：模型 `on_walk_mem_replay` 处理 `replay != 0` 的事件，但 `MemRouteBlock` 产生的事件 `replay` 恒为 0（见 mem_route.md），所以 RTL 没有这个分支；
- **PTE 宽度与物理地址**：模型的叶子响应带完整 64 位 `leaf_pte`，物理地址超过 32 位时直接 `exit(2)` 报错；RTL 只带 20 位页号 + 8 位权限，超出 32 位的部分静默丢弃（TLB 侧看到的就是 `PT_PPN_W` 位的页号）；
- **根页号**：模型取 satp 的 44 位页号，RTL 接口只有 22 位（`PT_PPN_IN_W`），内部取低 20 位；
- **访问 / 脏位、Svnapot、Svpbmt**：模型和 RTL 的 PTE 判断里都没有用到 A / D 位，也不实现 Svnapot / Svpbmt（`pte[63:54]` 非 0 即缺页）；
- 模型的 `WalkState`、`Client` 枚举、轮转指针 `walk_rr_next` 与 RTL 的 `ptw_state_e`、客户号、`rr_q` 一一对应；
- 模型的"冲刷在输出之后生效"（TLB 的冲刷从下一拍才能在输出上看到）：RTL 里冲刷在时钟沿清寄存器，输出是寄存器，效果相同。

代码里看起来不一致的地方：无（2026-11-29 清理 E 已把 `go_level0` / `l1_ppn_q` / `PW_L1_*` / `PW_L2_*` 改为 `go_next` / `next_ppn_q` / `PW_FIRST_*` / `PW_NEXT_*`）。

## 8. 验证

- **定向测试**：`programs/directed/l2tlb_pwc.S`（覆盖 4KB STLB 命中、3-bit tree-PLRU 淘汰、2MB SP CAM、PWC L2/L1、以及 `sfence.vma` 重映射刷新；RTL 与模型均 `9041` cycles，`0` FM 差异）与 `programs/directed/memspec_pf.S`（`3295` cycles，`0` FM 差异）。
- **门禁**：`scripts/fm_gate.sh` 78/78 PASS（`0` FM 差异，`0` cycle 差异）；`scripts/soc_gate.sh` 10/10 PASS。
- **Linux 整核门禁**：26 窗口 `linux_segments_cmp.sh`（逐提交对拍功能模型 + PT/UP 指纹 100% 全等）。
- **Lint**：`scripts/lint.sh rtl/memsys/ptw_walk rtl/memsys/memcpu_pkg` 与 `scripts/lint_chip.sh` 均 0 warnings/errors。

## 9. 参数与开关速查

`PT_LEVELS`、`PT_VPN_PART_W`、`PT_PTE_SHIFT`、`PT_NCLIENT`、`PT_PPN_IN_W`、`PT_PPN_W`、`PT_PERM_W`、`PT_LVL_W`、`PT_ID_W`、`PT_STLB_WAYS`、`PT_STLB_SETS`、`PT_SP_N`、`PT_PWC_N`（`memcpu_pkg`）；`XLEN_BITS`、`L2TLB_ENTRIES`、`L2TLB_WAYS`、`L2TLB_SP_ENTRIES`、`L2TLB_PWC_ENTRIES`（`ttg_cfg_pkg`）。

## 10. 变更记录

- 2026-12-28（`rtl/w10-memsys-ptw-a3b-a7`，Wave 10 `W10-T5` 切断 Wall 5 `u_ptw → u_route → u_dcache/u_swb`，同步 `trace-model` `MemPtwBlock.{h,cpp}`）：
  - **`ptw_walk_engine.sv`**：新增纯 FF 请求输出寄存器 `walk_req_v_q`（1b）与 `walk_req_addr_q[PA_BITS-1:PT_PTE_SHIFT]`（33b，低 3 位固定 `3'b000`，同时删去冗余 `next_ppn_q` 24b，净增 `+10` RTL FF），令 `issue_walk_read = walk_req_v_q`、`walk_read_addr = {walk_req_addr_q, 3'b000}`（0-gate 纯 FF 输出）。`sel_dtlb` 不再当拍组合驱动 `issue_walk_read` / `walk_read_addr`，而与 `itlb_stlb_*` / `go_next` / `wakeup_walk` 统一于时钟沿写入 `state_q` 与 `walk_req_*_q`（次拍发出读请求，仅对低频 DTLB L2TLB-miss PTW 引入 +1 拍，3 套件 962 点 SPEC 联合几何均值 `−0.01%`），彻底斩断 `u_ptw/u_engine/dtlb_ptw_rr_q → u_l2tlb → u_route → u_dcache/u_swb` 跨模块时序墙；附 4 条仿真 SVA 核对 `walk_req_v_q`/`walk_req_addr_q` 与 `state_q`/`cur_*`/`next_ppn_q`/`level_q` 逐拍等价及 `grant_valid |-> issue_walk_read`。
  - **实测验证**：`tests/w10_memsys_eq`（`tb_ptw_w10_eq` 50k 拍 `sim`+`-DSYNTHESIS` + FI 捕获）、`doc_lint` 0 错、`lint.sh`（42 dirs+chip+soc）0 告警、`cec_check --all` 36/36 + 13/13 FI、`SBY` 12/12、8T `core_tb`（`FM+PMU+SVA+ASSERT+XINIT`）`fm_gate` **92/92 PASS（0 周期差）**、`act_gate` **174/174 PASS**、`linux26`（`PMU_CMP=1, SVA=1`）**26/26 PASS**；12nm 商用工艺 9T 4C DC A/B（`0.667 ns`, `ULVT=0`, `real` 8 宏，标准 `compile_ultra` + DRC，`0 VER-721`）：`walk_read_addr` 输出到达 **`0.73 → 0.05 ns`（`−680 ps`，slack `−0.14 → +0.53 ns` MET）**、`R2R WNS` `−0.150 → −0.150 ns`（0 退化）、Area `44,771.0 → 44,876.8 µm²`（`+105.8 µm²` / `+0.24%`）、Seq FF `7,027 → 7,046`（`+19`）、DRC **`0/0`**。
- 2026-12-25（`rtl/w8a-dcache-ptw-route`，Wave 8 `W8-A` `C8` 严格 0 周期 `ptw_walk` 路径与 PWC 展平）：
  - **`ptw_walk_engine.sv`（0 周期）**：① `dtlb_cand_slot`/`dtlb_cand_v` 及其对应的 `pwc_lk_{vpn,root}`、`walk_read_addr` 与 `cur_{vpn,root,stlb_idx}_q` 改为直接读纯 FF `dtlb_q[s]`（新插入槽 `stlb_checked` 恒为 0，附与 `dtlb_a` 逐拍等价 SVA），并以 4-bit 独热 `dtlb_cand_oh` 直驱多路选择；② 利用 `sel_dtlb` 仅在 `idle` 成立、`in_itlb_stlb_lk` 仅在 `!idle` 成立，将 `pwc_lk_{vpn,root}` 选择器改为纯 FF `idle ? dtlb_cand_* : cur_*_q`，彻底解耦 `itlb_pending_a`/`sel_dtlb` 与 32 项 PWC CAM；③ 利用 `mem_route` 严格保证的 `!(grant_valid && event_valid)` 互斥不变式（新增 SVA 核对），将 `in_first_wait`/`in_next_wait`/`event_hit` 改为直读纯 FF `state_q`/`req_id_q`，彻底斩断 `dtlb_q → u_l2tlb(PWC查表) → state_b/c → ev_wr_pwc → u_l2tlb(PWC写回)` 单拍双穿 `u_l2tlb` 回路。
  - **`ptw_walk_l2tlb.sv`（0 周期）**：① 将 32 级串行逆序 PWC 查找环路替换为并行 32-bit 独热匹配 `pwc_l1_oh`/`pwc_l2_oh`（复用共享 `(root, vpn2)` 比较器，因 `wr_pwc` 原位覆盖保证每级至多单命中，附 `$onehot0` SVA）+ 双路并行 `ttg_onehot_mux`（并将 `pwc_lk_en` 门控后置至输出端）；② 将 32 级串行逆序 `wr_pwc_slot` 写入选槽环路替换为并行 `pwc_wr_match_vec` + `ttg_first_set(~pwc_valid_q)` + 独热 `wr_pwc_oh[32]` 直驱 `always_ff` 写使能，消去 5→32 译码。
  - **实测结果**：Formal CEC（`tests/w8a_dcache_ptw_eq/run_cec.sh`）`cec_w8a_ptw_walk` `assume_ok=sat` / `trigger=unsat` + 2/2 1-bit FI（`fi_pwc_l1_l2_prio`、`fi_ptw_in_first_wait`）SAT CEX；`tb_w8a_ptw_route_eq` 50k 拍×(`sim`+`synth`) 0 差 + 2/2 FI；`doc_lint=0`、`lint` 0 告警、8T `fm_gate` **85/85 PASS 且 0 周期差**。12nm 商用工艺 8C `compile_ultra`（`0.667 ns`, `ULVT=0`, `real` 8 宏）：WNS **`−0.34 → −0.15 ns`（`+190 ps`）**、CPL **`0.80 → 0.75 ns`（`r2r` 到达 `0.92 → 0.75 ns`, `−170 ps`）**、Levels **`42 → 20`**、TNS **`−1,499.77 → −372.59 ns`（`−75.2%`）**、Comb Area **`9,588.3 → 8,650.2 µm²`（`−9.8%`）**、Total Area **`45,740.2 → 45,011.8 µm²`（`−1.6%`）**、**`0/0` DRC**（PWC 彻底退出 Top-10，新底板为 STLB SRAM 宏 `CLK→Q`）。
- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：① `memcpu_pkg` 切至 `PT_PPN_W = PT_PPN_IN_W = PPN_BITS = 24`、`PT_ADDR_W = PA_BITS = 36`；② `ptw_walk_pte.sv` 保留位越界判据由 `pte[53:30] != 0`（4 GiB）参数化为 `pte[53:10+PT_PPN_W] != 0`（`pte[53:34] != 0`，64 GiB），同步支持 `PA >= 4 GiB` 合法页表遍历及 `PA >= 64 GiB` 缺页（定向测试 `sv39_pa36.S` + `priv_csr_trap.c` D22）；③ `ptw_walk_l2tlb.sv` STLB 载荷扩至 `74b`（`{root(24), vpn[26:9](18), ppn(24), perm(8)}`），经 `ttg_sram_1rw` 在 12nm 商用工艺下组合映射为 `512×72_wm + 512×8_wm`（未来单宏规格 `512×74_wm` / `512×80_wm`）。
- 2026-12-18（`rtl/w3c-dcache-ptw-timing`，Wave 3C 时序墙消除 W3b，严格 0 周期）：① `ptw_walk_engine.sv` 在 `select_any` 时预寄存 `cur_vpn_q`、`cur_root_q` 与 `cur_stlb_idx_q`（带仿真 SVA 核对），非 IDLE 状态下的 `walk_read_addr` 与 `u_l2tlb` 查表/回填地址全部改由纯 FF 驱动（消除 `client_vpn_a` 假组合路径），且在 `sel_client` 2:1 选择之前并行预计算双客户 `vpn[7:0] ^ vpn[16:9]` 哈希索引；② `ptw_walk_l2tlb.sv` 将 STLB 1RW SRAM 地址口改由 `lk_rd_en ? lk_rd_idx : cur_stlb_idx` 直接选择（与 `wr_stlb_way`/`bank_we` 彻底解耦，带 `!(lk_rd_en && wr_stlb)` SVA），并在 `lk_rd_en` 时预寄存目标组的 4b `stlb_rd_valid_q` 与 3b `stlb_rd_plru_q`（`sfence_flush` 时同步清零，带 SVA），消除 `stlb_hit` 与 `wr_stlb_way` 上的 256:1 多路选择长链。
- 2026-12-15（`rtl/tapeout-hier`）：删除 `ptw_walk` / `ptw_walk_client` / `ptw_walk_engine` / `ptw_walk_l2tlb` 恒为 `1'b1` 的死 `cpu_en` 端口；贯通带默认值的 `sram_cfg` 端口至 STLB 4 颗 `ttg_sram_1rw`（0 周期变化）。
- 2026-11-29 清理 E：改名 `ptw_state_e` 的 `PW_L1_REQ/WAIT` → `PW_FIRST_REQ/WAIT`、`PW_L2_REQ/WAIT` → `PW_NEXT_REQ/WAIT`，`ptw_walk_engine` 的 `l1_ppn_q` → `next_ppn_q`、`go_level0` → `go_next`、`in_l1_wait/in_l2_wait` → `in_first_wait/in_next_wait`（`l2_` 只指 L2 TLB）（只改名字，周期不变）。
- 2026-11-29 清理 D：去重（周期不变）。`ptw_walk_l2tlb` 删除本地 `plru_update / plru_victim`（与 `ttg_util_pkg::ttg_plru4_touch / ttg_plru4_victim` 逐字相同），改为按名导入后者。
- 2026-11-28 清理：`ptw_walk.sv` 文件头去掉已删除的 `spec/ptw_walk.io` 引用；删 `ptw_walk_pte.sv` 一处无效 waiver（周期不变）。
- 2026-11-28（rtl 73761fa，SRAM 复位清扫）：`ptw_walk_l2tlb` 的 4 个 STLB `ttg_sram_1rw` 实例接上 `rst_n`；复位期间 SRAM 外壳逐地址写 `INIT_VAL`，`ttg_rst_sweep` 把复位拉长 `SRAM_SWEEP_CYCLES = 4100` 拍，不再依赖上电值（common.md 4.1）；0 周期变化，`fm_gate` 77/77。
- **2026-11-22 (`rtl/l2tlb`)**：初版新增 `ptw_walk_l2tlb.sv`（1024 项 4 路 1RW SRAM STLB + 8 项大页 CAM + 16 项 Sv39 PWC）与 `PW_STLB_LK` 查表拍，接入 `sfence_flush`（后由 Wave 3E 扩至 2048 项 STLB / 32 项 PWC，`mem_top` 已于 `rtl/tapeout-hier` 退役并迁至 `core_tile`）。
- 更早：`72f2cd9` rv64 step 3：Sv39 TLB 和页表遍历器；`8abb7ab` RTL 清理；`2d78026` 初次引入。
