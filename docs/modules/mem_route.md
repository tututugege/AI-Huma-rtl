---
module: mem_route
area: memsys
rtl: rtl/memsys/mem_route
model: trace-model MemSubSystem/MemRouteBlock.cpp、include/MemRouteBlock.h（调度单元 `mem_subsystem.mem_route_block`，类 `MemRouteBlock`，阶段 `comb_response`、`comb_request`）
status: Wave 8 W8-A C8（`mem_route_state` `ic_start_de` 改用专用 `ic_addr_eff_line`，切断 `u_ptw/walk_read_addr → route_addr_d → ic_dirty_evict_seen_q` 假路径）严格 0 周期已验证（Formal CEC `cec_w8a_mem_route_state` UNSAT + FI SAT CEX；`tb_w8a_ptw_route_eq` 50k 拍 `sim`+`synth` 0 差 + FI；`doc_lint=0`、`lint` 0 告警、`fm_gate` 85/85 PASS 0 周期差）
depth: 12nm 商用工艺 4C `compile_ultra`（`0.667 ns`, `RVT+LVT`, `ULVT=0`, `mode=none`）：WNS **`0.00 ns`（MET 1.50 GHz, TNS `0.00`）** / Area `947.3 → 971.9 µm²` / **`0/0` DRC**；`ic_dirty_evict_seen_q` 与 `walk_req_addr` 组合路径完全清零
---

# mem_route 设计文档

> **2026-12-28 `rtl/a1-l1d-utag-v2`（A1-v2 15-bit `utag` 端口适配 + Cycle-3 `s3_resps` 透传 + P3 专用 WB 旁路）**：
> - `mem_route_req.sv` 移除 C1 `*_tlb_ok`，透传 LSU `pa_known`/`utag[14:0]`/`utag_v`/`utag_byp` 与 Store `utag[14:0]`/`utag_v`；P3 ICache/PTW 探针固定置 `pa_known = 1, utag_v = 0, utag_byp = 1`；
> - `mem_route_resp.sv` 透传 Cycle-3 `dcache_resp_s3_{valid,id,replay,verify_fail,utag_misp}`（屏蔽 `id[31]==1` 路由包）与 1 拍寄存 `wb_fwd_*` 侧带至 LSU，并仅在 ICache/PTW 路径上以 `p3_wb_byp ? p3_wb_data : resp_data[P3]` 合成 P3 探针 1 拍 WB 旁路（对全部 4 个 LSU `lsu_data[0..3]` 口保持 `0 ps` 附加延迟）。

## 1. 职责

数据缓存只有 4 个 load 口，而要访问它的有三方：LSU、ICache（取指缺失时"探测"一下数据缓存里有没有这行，见 icache.md）、页表遍历器（PTW）。`mem_route` 把后两者的 L1D 一致性探测请求塞进数据缓存的**最后一个 load 口**（`P3 = NLD - 1`），并把 PTW 的 L1D 缺失请求直接路由至私有 L2 的专用读主口（`MASTER_PTW_R = 2`）：

1. **请求侧**（`comb_request`）：本拍如果 ICache 或页表遍历器有请求（且 PTW 没有在途的 L2 读请求），就占用 P3，把 LSU 在 P3 上的请求挤掉；ICache 优先于遍历器；同一个主人不能连续两拍赢得 P3（防止饿死 LSU）。两者均置 `dcache_req_icache_probe = 1`（**仅查找探测，零 L1D MSHR 分配、零 L1D 填充污染**）。被挤掉的 LSU 请求记下来，等响应回来时给 LSU 一个 CONFLICT 重发。路由请求的 id 第 31 位置 1，用来在响应里认出自己；
2. **响应侧**（`comb_response`）：数据缓存的响应里，第 31 位为 1 的是路由块自己的，对 LSU 隐藏；P3 上属于路由请求的响应按主人分发：
   - **ICache**：命中给 32 位指令字、冲突且 retry 给重试、冲突无 retry 或 MSHR 等待给缺失；
   - **PTW**（EXP-076 硅片一致 PTW→L2）：
     - L1D/SWB/WB **命中**：直接返回 64 位最新 PTE（`ptw_event_valid = 1`，2 拍延迟，保证脏 PTE 100% 一致）；
     - L1D **冲突 / MSHR 或 fill 在途**（`CONFLICT && retry`）：发 `ptw_wakeup_walk = 1` 重试，确保与在途 store 合并一致；
     - L1D **缺失**（`CONFLICT && !retry`）：不分配 L1D MSHR、不污染 L1D，**当拍零气泡**经 `ptw_axi`（`MASTER_PTW_R = 2`）直发私有 L2（最高读优先级 + 专用保留 MSHR），待 L2 返回整行后按 `ptw_l2_addr_q[5:3]` 选出 64 位 PTE 上报 `ptw_event_*`；
3. store 请求、store 响应、`mshr_fill` 通知原样直通。

一次最多只有一个 P3 路由探测在途（响应下一拍回来），且最多只有一个 PTW→L2 在途读请求（`ptw_l2_busy_q`）。

## 2. 配置

| 项 | 值 | 来源 |
| --- | --- | --- |
| load 口 / store 口数 | 4 / 1 | `LSU_LDU_COUNT`、`DCACHE_STORE_PORTS`（`NLD`、`NST`，`memcpu_pkg`） |
| 共享口 | P3 = 3（最后一个 load 口） | `memcpu_pkg::P3` |
| LSU load id 宽度 | 31 位（第 31 位留给路由标记） | `LD_ID_W` |
| LSU store id 宽度 | 6 位（WCB 槽号） | `ST_ID_W` |
| 路由请求 id | 4 位计数器（RT_ID_W），高位补 0、第 31 位置 1 | `RT_ID_W`、`mem_route_req.sv` |
| 数据字 | XLEN = 64（`dcache_resp_load_data`、`ptw_event_data`），给 ICache 的是 32 位 | `XLEN_BITS` |
| store 位宽 | 整行数据 `DST_DATA_W = 512`、字节使能 `ST_STRB_W = DST_STRB_W = 64`（删除 `DST_L2_W`） | `memcpu_pkg`、`ttg_cfg_pkg` |
| 状态更新时机 | 同频每拍更新（原 `cpu_en` 死端口已于 `rtl/tapeout-hier` 删除） | |

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `dcache_resp_load_*`、`dcache_resp_store_*`、`dcache_resp_load3_retry`、`dcache_resp_mshr_fill(_line)` | 数据缓存这拍的响应（`load3_retry` 是 P3 的 retry 位） |
| 入 | `lsu_req_load_*`、`lsu_req_store_*` | LSU 的请求 |
| 入 | `icache_req_valid/addr` | ICache 探测请求 |
| 入 | `ptw_walk_req_valid/addr` | 页表遍历器读 PTE 的请求 |
| 出 | `lsu_resp_load_*`、`lsu_resp_store_*`、`lsu_resp_mshr_fill(_line)` | 回 LSU 的响应 |
| 出 | `icache_resp_valid/retry/miss/data` | 回 ICache 的探测结果（32 位数据） |
| 出 | `ptw_event_valid/data/req_id`、`ptw_wakeup_walk` | 回遍历器：PTE 到了（带 id）、或"请重发读" |
| 出 | `dcache_req_load_*`、`dcache_req_store_*`、`dcache_req_icache_probe` | 给数据缓存的请求；`icache_probe` 表示 P3 上为仅查找探测（ICache 或 PTW，不分配 L1D MSHR） |
| 出 | `ptw_grant_valid/req_id` | 遍历器的读请求被接受（占到了 P3），id 是分配给它的路由 id |
| 入 / 出 | `ptw_axi_req_*`、`ptw_axi_resp_*` | PTW L1D 探测缺失后直连私有 L2 的 `MASTER_PTW_R = 2` 64B 读主口（64B 行对齐，按 `addr[5:3]` 取 64 位 PTE） |

## 4. 结构

```
 mem_route (顶层：寄存器声明、store / fill 直通，连接下面三块)
   ├ mem_route_req   : 仲裁（ICache > 遍历器，上拍的主人不能连赢）、P3 请求替换、记录被挤掉的 LSU 请求
   ├ mem_route_resp  : 响应分流（LSU / ICache / 遍历器），遍历器等填充的标志 ptw_wait 的次态
   └ mem_route_state : 状态寄存器（每拍更新）
```

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `mem_route.sv` | 198 | 顶层与直通路径 |
| `mem_route_req.sv` | 217 | 请求侧（P3 探测仲裁 + PTW→L2 `ptw_axi_req` 发射） |
| `mem_route_resp.sv` | 280 | 响应侧（LSU / ICache / PTW 分流与 PTW 缺失当拍零气泡发 L2） |
| `mem_route_state.sv` | 261 | 状态寄存器（含 4-Color 探测、独立 `ic_addr_eff_line` 脏逐出比较与 `ptw_l2_*` / `ptw_event_*_q` / `ptw_wakeup_walk_q`） |

状态（`mem_route_state`）：上一拍路由请求的主人 `issued_owner_q`（2 位）、它的 id `issued_id_q`（4 位）、它的地址 `issued_addr_q`（供 ICache 选 32 位半及 PTW 缺失直发 L2）、下一个路由 id `next_id_q`、被挤掉的 LSU 请求的有效位和 id `lsu_replay_valid_q`/`lsu_replay_id_q`（31 位），以及 PTW→L2 在途状态 `ptw_l2_busy_q` / `ptw_l2_sent_q` / `ptw_l2_addr_q` / `ptw_l2_req_id_q` / `ptw_l2_axi_id_q`（旧 L1D `ptw_wait_q` 已于 EXP-076 删除）。

## 5. 一拍内的数据流

### 5.1 请求侧

1. `icache_cand = icache_req_valid && issued_owner_q != OWN_ICACHE`，`walk_cand = walk_req_valid && !ptw_l2_busy_q && issued_owner_q != OWN_WALK`；有 `icache_cand` 则本拍主人是 ICACHE，否则有 `walk_cand` 则是 WALK，否则无；
2. 有主人时 P3 的请求换成路由请求：valid = 1、地址 = 主人的地址、id = `{1, 0…, next_id_q}`、replay = 0；否则 P3 照常是 LSU 的请求；
3. `dcache_req_icache_probe` = 主人是 ICACHE 或 WALK（两者均仅查找 L1D/SWB/WB，不分配 L1D MSHR）；`ptw_grant_valid` = 主人是 WALK，`ptw_grant_req_id` = `next_id_q`；
4. 记录 `lsu_replay_valid_d/id_d` = LSU 在 P3 上的请求（不论有没有被挤掉，只有授权时才写入状态寄存器）；
5. 若上拍 PTW L1D 探测缺失（当拍零气泡）或 `ptw_l2_busy_q && !ptw_l2_sent_q`，经 `ptw_axi_req_*` 向私有 L2（`MASTER_PTW_R = 2`）发 64B 行读请求。

### 5.2 响应侧

1. `own_resp` = 上拍有路由主人 && P3 响应有效 && 响应 id 第 31 位为 1 && id 低 4 位等于 `issued_id_q`；
2. LSU 视角：所有第 31 位为 1 的响应对 LSU 隐藏；`own_resp` 时 P3 对 LSU 的响应换成"被挤掉的请求 + CONFLICT"（`lsu_replay_valid_q` 有效才出）；
3. ICache：主人是 ICACHE 时，HIT → `icache_resp_valid`，数据取响应数据的 32 位半（`issued_addr_q[2]` 选高 / 低）；CONFLICT 且数据缓存给了 retry → `retry`；CONFLICT 且没有 retry、或 MSHR_HIT / MSHR_FULL → `miss`；
4. 遍历器：主人是 WALK 且 HIT → `ptw_event_valid`，数据 = 响应的 64 位字，id = `issued_id_q`；CONFLICT 且 `load3_retry` → `ptw_wakeup_walk` 重试；CONFLICT 且 `!load3_retry`（L1D 缺失）→ 置起 PTW→L2 请求，待 `ptw_axi_resp_valid` 返回整行后按 `ptw_l2_addr_q[5:3]` 取 64 位 PTE 上报 `ptw_event_valid/data/req_id`。

### 5.3 状态更新

每拍更新 `issued_owner_q`、`issued_id_q`、`next_id_q`、`issued_addr_q`、`lsu_replay_*`、4-Color 探测状态寄存器、`ptw_l2_*` 在途状态寄存器以及 Wave 3C W13B 输出寄存器 `ptw_event_*_q` / `ptw_wakeup_walk_q`。

## 6. 关键路径与深度

单模块综合深度 **9 层**（mem_route；2026-11-18；`scripts/synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`，生成门代理，不是时序）。综合报告给出的最长路径：从 `\dcache_resp_load_valid [0]` 到 `\ptw_wakeup_walk`。从代码读出的，未综合验证：

- **请求侧**：`issued_owner_q`（寄存器）和 ICache / 遍历器的请求有效 → 主人 → 地址二选一 → P3 的 `dcache_req_load_*`，然后进入数据缓存的 bank 授权，这是整个路由块进入数据缓存关键路径的入口；
- **响应侧**：数据缓存第二级的响应（组合）→ id 比较、`own_resp` → LSU 的 `lsu_resp_load_*`（P3 要多一层二选一）；同时 → 遍历器的 PTE 事件，进入 `ptw_walk` 的 PTE 解析（见 ptw_walk.md）；
- 两个方向都是几层逻辑（4 位 id 比较、二选一），没有长链，深度主要来自它前后两端的数据缓存和 LSU / 遍历器。

## 7. 与模型的差异和取舍

- **路由 id 宽度**：模型的路由 id 是 32 位（第 31 位 + 递增计数），RTL 只保留低 4 位（`RT_ID_W`），代码注释的理由是同一时刻只有一个路由请求在途，id 在比较窗口内不会混淆；
- **ICache 探测的数据**：模型在命中时用 `tbhook::mem_read` 从功能内存取指令字（模型的 L1D 不存数据），RTL 取数据缓存阵列返回的 64 位字里的那个 32 位半（`issued_hi_q`）；
- **PTE 数据**：模型用功能内存连读两个 32 位字拼成 64 位；RTL 直接用数据缓存返回的 64 位字；
- **模型的 `Owner::LSU`、`PtwEvent.replay`、`PtwEvent.req_addr`、`PtwGrant.owner`** RTL 没有：RTL 的主人只有 NONE / ICACHE / WALK 三个；模型里 `PtwEvent.replay` 在路由块里恒为 0（`comb_response` 只在 HIT 时产生事件并置 `replay = 0`），所以 RTL 的遍历器没有"回放事件"分支（见 ptw_walk.md）；
- **被挤掉的 LSU 响应数据**：模型保留数据缓存响应的数据字段，RTL 清零；两者的 replay 都是 CONFLICT，LSU 不使用数据；
- 在模型里 `MemRouteBlock` 的状态用 `q_` 保存、`seq()` 更新；RTL 状态单独放在 `mem_route_state`，每拍同步更新。

模型与 RTL 一致、读代码时容易误判的地方：

- PTW 缺失 L1D 探测后不分配 L1D MSHR，而是直发私有 L2 `MASTER_PTW_R = 2`（EXP-076），返回与唤醒再经 Wave 3C W13B `ptw_event_*_q` / `ptw_wakeup_walk_q` 寄存 1 拍输出；
- 一个主人刚占过 P3，下一拍无论有无请求都让位，所以 ICache 取指缺失连续探测时，LSU 与它交替。

## 8. 验证

- **整核与模块门禁**：`scripts/fm_gate.sh` 78/78 PASS（周期对 `scripts/ref_cycles.txt` 0 偏差）、`scripts/soc_gate.sh` 10/10 PASS、`tests/l1d_vipt_eq/` 6/6 + 3/3 故障注入 PASS、`scripts/linux_segments_cmp.sh` 26/26 窗 PT/UP 全等。
- **Lint**：`scripts/lint.sh rtl/memsys/mem_route`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh` 0 告警。

## 9. 参数与开关速查

`LSU_LDU_COUNT`、`DCACHE_STORE_PORTS`、`XLEN_BITS`、`PA_BITS`、`PA_LINE_BITS`、`DST_DATA_W`、`DST_STRB_W`（`ttg_cfg_pkg`）；`RT_ID_W`、`LD_ID_W`、`ST_ID_W`、`P3`、`FILL_LINE_W = PA_LINE_BITS = 30`（`memcpu_pkg`）。

## 10. 变更记录

- 2026-12-28（`rtl/w10-memsys-ptw-a3b-a7`，Wave 10 `W10-T5` 切断 Wall 5）：上游 `ptw_walk` 的 `ptw_walk_req_valid` / `ptw_walk_req_addr` 升级为 0-gate 纯 FF 输出（`walk_req_v_q` / `{walk_req_addr_q, 3'b000}`），`mem_route` 自身 RTL 零改动、端口不变，`ptw_walk_req_* → mem_route_req → dcache_s1/dcache_swb` 跨模块组合路径彻底解耦于 `u_ptw/u_l2tlb`。
- 2026-12-25（`rtl/w8a-dcache-ptw-route`，Wave 8 `W8-A` `C8` 严格 0 周期解除 `ic_start_de` 假路径）：`mem_route_state.sv` 新增 `icache_req_addr` 端口（由 `mem_route.sv` `.*` 自动连接），将 `ic_start_de` 比较对象由混合后的 `route_addr_d[PA_BITS-1:6]` 改为专用 `ic_addr_eff_line = ic_pend_valid_q ? ic_pend_addr_q[PA_BITS-1:6] : icache_req_addr[PA_BITS-1:6]`（附 `(new_probe && owner_d == OWN_ICACHE) |-> (ic_addr_eff_line == route_addr_d[PA_BITS-1:6])` SVA 核对），彻底斩断 `u_ptw/walk_read_addr → route_addr_d → ic_dirty_evict_seen_q` 跨模块假关键路径（Wave 7 整芯片 #01 路径）。实测验证：Formal CEC `cec_w8a_mem_route_state` UNSAT + `fi_route_ic_pend` SAT CEX；`tb_w8a_ptw_route_eq` 50k 拍 `sim`+`synth` 0 差 + FI；`doc_lint=0`、`lint` 0 告警、8T `fm_gate` **85/85 PASS 且 0 周期差**；12nm 商用工艺 4C `compile_ultra`（`0.667 ns`, `ULVT=0`）：WNS **`0.00 ns` MET**、TNS **`0.00 ns`**、Area `947.3 → 971.9 µm²`、**`0/0` DRC**。
- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`memcpu_pkg` / `mem_route` / `mem_route_req` / `mem_route_resp` / `mem_route_state` 全部地址通道与 4-Color 探测/PTW→L2 在途地址寄存及 `FILL_LINE_W` 参数化至 `PA_BITS = 36`、`PA_LINE_BITS = 30`。
- 2026-12-18（`rtl/w3c-dcache-ptw-timing`，Wave 3C 时序墙消除 W13B，同步 `trace-model` `MemRouteBlock.h/.cpp`）：`mem_route_state.sv` 新增 1 拍寄存寄存器 `ptw_event_valid_q` / `ptw_event_data_q` / `ptw_event_req_id_q` / `ptw_wakeup_walk_q`，`ptw_event_*` 与 `ptw_wakeup_walk` 改为 100% 纯 FF 输出（仅对低频页表遍历响应引入 +1 拍），彻底切断 `dcache Tag SRAM / dcache_mshr / l2_cache → mem_route → ptw_walk` 跨模块关键路径；`mem_route_req.sv` 发起新 `OWN_WALK` 探测增加 `!ptw_wakeup_walk_q && !ptw_event_valid_q` 门控（`mem_route.sv` 带互斥 SVA 断言），防止已冲刷遍历的延迟唤醒或延迟 PTE 事件与新遍历同拍授权碰撞（消除 4-bit `RT_ID_W` 回绕别名隐患）。
- 2026-12-18（`rtl/lsu-micro-wcb`，Opt-4B）：store 直通通道改为 `NST = DCACHE_STORE_PORTS = 1` × 512b 行数据（`DST_DATA_W`）+ 64b 字节使能（`ST_STRB_W = DST_STRB_W`），删除 `lsu_req_store_l2` / `dcache_req_store_l2`。

- 2026-12-15（`rtl/tapeout-hier`）：删除 `mem_route` / `mem_route_state` 恒为 `1'b1` 的死 `cpu_en` 端口与门控（0 周期变化）。
- 2026-12-14（`rtl/l1d-vipt-rtl`，64 KiB VIPT L1D 方案 B）：`mem_route_{state,req,resp}.sv` 与 `mem_route.sv` 升级为纯 FF 驱动的 **4-Color PA 一致性探测状态机**（`probe_active_q`/`probe_cont_q`/`probe_next_step_q`/`probe_owner_q`/`probe_addr_q`/`probe_step_q`/`probe_c0_q`/`ic_hint_color_q`/`ic_pend_valid_q`），零 `dcache_resp → dcache_req` 组合反馈；PTW 与步骤 0 并行发射 `MASTER_PTW_R` 读并按 `!probe_active_q` 门控交付；新增 `dcache_resp_load3_bconf` 支持同色步银行冲突重试；监听 `dcache_dirty_evict_valid/line` 与 `dcache_wb_valid_mask/wb_line_addr` 维护 `ptw_dirty_evict_seen_q`/`ptw_wait_wb_q`/`ptw_l2_reissue_q` 与 `ic_dirty_evict_seen_q`/`ic_wait_wb_q`，PTW 丢弃过期 R-beat 并于 WB 排空后重发纯 FF AR，ICache 于 WB 排空后经 `icache_resp_l2_stale` 通知 `icache` 取消/重取过期并行回填；同步透传 `lsu_req_load_tlb_ok` 与 `lsu_req_store_vcolor`。
- 2026-12-01（EXP-076 Phase 2，PTW→L2）：PTW 改为「L1D 仅查找一致性探测（共享 P3 `icache_probe`、零 L1D 污染）+ 缺失直连私有 L2 `MASTER_PTW_R = 2`」；新增 `ptw_axi_*` 端口及 `ptw_l2_busy_q` / `ptw_l2_sent_q` / `ptw_l2_addr_q` / `ptw_l2_req_id_q` / `ptw_l2_axi_id_q` 状态，移除旧的 `ptw_wait_q` L1D 填充等待路径。
- 2026-11-28 清理：`mem_route.sv` 文件头去掉已删除的 `spec/mem_route.io` 引用；`memcpu_pkg.sv` 的 `NST` 注释已改正（周期不变）。
- 2026-11-28（文档核对，无 RTL 变化）：文件表行数；门禁参考改为 `scripts/ref_cycles.txt`（77 个程序）。
本分支未改动（`git log 261bd67..HEAD -- rtl/memsys/mem_route` 为空），更早：`8abb7ab` RTL 清理；`fb05807` rv64 step 2（数据字 XLEN 位）；`b1e0335` EXP-024（第二个 store 字通路）；`17ffdf7` 预取器引入（探测口、LSU 的 load replay 位）；`2d78026` 初次引入。
