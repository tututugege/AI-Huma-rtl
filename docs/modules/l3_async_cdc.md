---
module: l3_async_cdc
area: memsys
rtl: rtl/common/ttg_async_fifo.sv rtl/memsys/l3_subsys/axi4_async_bridge.sv rtl/memsys/l3_subsys/l3_subsys.sv rtl/core/core_tile/core_tile_mem.sv synth/sdc/chip_pr_template.sdc
model: 无直接对应的 trace-model 单元（默认 `L3_ASYNC_EN=0` 时为 0 周期直通，与模型 `AxiSubsystem` / `AXI_L2` / `AXI_L3` 逐拍完全等价；`L3_ASYNC_EN=1` 启用真实物理双时钟异步 CDC 分区）
status: 已验证（`rtl/l3-async-cdc`：4 种异步时钟比 120,011 事务 CDC 压力 + 双故障注入 100% PASS；`L3_ASYNC_EN=1` 1/2 频双时钟整核 7.13M 指令 `FmCheck` 0 差；默认 `L3_ASYNC_EN=0` 0-cycle 直通全门禁与 12nm 商用工艺 DC 均通过）
depth: `axi4_async_bridge`（`BYPASS=0`）12nm 商用工艺 9T（RVT+LVT，`compile_ultra` 含 DRC）：`clk_core=0.667ns` WNS `0.00ns` / CPL `0.58ns`（9 级）、`clk_uncore=1.000ns` WNS `0.00ns` / CPL `0.91ns`（11 级）、Cell Area `7,657.55 µm²`（`0.00766 mm²`）、`5,388` FF、`0` DRC 违例
---

# l3_async_cdc（CoreTile / L3 物理分区与异步 AXI4 CDC 桥）设计文档

## 1. 职责

解决整核物理实现（P&R）中 `core_tile`（高频核 + L1 + 1 MiB 私有 L2）与 `l3_subsys`（16 MiB 4-slice 132 宏共享 L3）跨域直连与共时钟树瓶颈，完成三项架构解耦：

1. **物理层次解耦（`core_tile_mem` vs `l3_subsys`）**：
   - `core_tile_mem` 封装 `clk_core` 域的 4R/2W 核侧主口整形、`axi_cpu_port_adapter`、`ic_resp_data_q` 与 `l2_cache`，向外仅暴露唯一一条 **256-bit AXI4 主口**；
   - `l3_subsys` 封装 `clk_uncore` 域的 `l3_cache` 及其独立复位链（`L3_ASYNC_EN=1` 时自带 2-FF 异步置位/同步释放与独立 `ttg_rst_sweep` 扫表器，彻底消除 `clk_core` 域 `rst_sw_addr` 异步跨入 L3 132 颗 SRAM 宏的流片缺陷）。
2. **可配置 5 通道 256-bit AXI4 异步 CDC 桥（`axi4_async_bridge` + `ttg_async_fifo`）**：
   - 基于标准 Cummings 双时钟 Gray-code 异步 FIFO，对 AR / AW / W（`s_clk → m_clk`）与 R / B（`m_clk → s_clk`）5 条独立通道提供无组合跨域路径、无死锁、满带宽 1 beat/cycle 跨时钟域传输；
   - 参数 `BYPASS = !L3_ASYNC_EN`：默认 `L3_ASYNC_EN = 1'b0`（`BYPASS = 1'b1`）时综合为零逻辑 0 周期直通连线，保证三仓逐拍锁步与全套现行门禁 0 周期差；`L3_ASYNC_EN = 1'b1` 时启用真实双时钟 CDC。
3. **P&R 签核级 SDC 模板（`synth/sdc/chip_pr_template.sdc`）**：
   - 统一给出 `clk_core`/`clk_uncore`/`clk_rtc` 异步时钟组、Gray-code `set_max_delay -datapath_only`、全部 196 颗多周期 SRAM 宏（64× L2 Data + 4× L3 Tag + 128× L3 Data）的 `2-setup / 1-hold` 约束与 `rst_sw_addr` 低优先级多周期约束。

## 2. 配置

| 模块 | 参数 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `ttg_async_fifo` | `WIDTH` | `32` | 单条数据载荷位宽（≥ 1） |
| `ttg_async_fifo` | `DEPTH` | `8` | FIFO 深度，必须为 2 的幂且 ≥ 2（默认 8 掩盖 2-FF 同步往返延迟，支持满带宽背靠背传输） |
| `ttg_async_fifo` | `SYNC_STAGES` | `2` | 跨时钟域指针与对端复位同步级数（≥ 2） |
| `axi4_async_bridge` | `BYPASS` | `1'b0` | `1` = 0 周期纯连线直通；`0` = 5 通道独立 `ttg_async_fifo` |
| `axi4_async_bridge` | `ID_W` / `ADDR_W` / `DATA_W` | `6` / `PA_BITS (36)` / `256` | 匹配 `l2_cache ↔ l3_cache` 256-bit AXI4 端口（默认取 `ttg_cfg_pkg::PA_BITS`） |
| `axi4_async_bridge` | `FIFO_DEPTH` / `SYNC_STAGES` | `8` / `2` | 透传至 5 路 `ttg_async_fifo` |
| `l3_subsys` | `L3_ASYNC_EN` | `1'b0` | `0` = 透传外部 `clk`/`rst_n`/`rst_sw_addr`；`1` = `clk` 为 `clk_uncore`，内部例化 2-FF 复位同步 + `ttg_rst_sweep` |
| `chip_top` / `soc_top` | `L3_ASYNC_EN` / `L3_CDC_DEPTH` | `1'b0` / `8` | 顶层一键切换单时钟直通 vs 真双时钟异步分区（平级 `u_core_tile` + `u_l2_l3_cdc` + `u_l3_subsys`） |

5 通道载荷位宽（默认 `ID_W=6, ADDR_W=PA_BITS=36, DATA_W=256`）：
- AR（`s → m`）：`{arid[5:0], araddr[35:0], arlen[7:0]}` = **50 bit**
- AW（`s → m`）：`{awid[5:0], awaddr[35:0], awlen[7:0]}` = **50 bit**
- W（`s → m`）：`{wdata[255:0], wstrb[31:0], wlast}` = **289 bit**
- R（`m → s`）：`{rid[5:0], rdata[255:0], rlast}` = **263 bit**
- B（`m → s`）：`{bid[5:0], bresp[1:0]}` = **8 bit**

## 3. 接口

### 3.1 `ttg_async_fifo`

| 方向 | 信号 | 时钟域 | 含义 |
| --- | --- | --- | --- |
| 入 | `wr_clk`, `wr_rst_n` | 写域 | 写时钟与写域同步复位（低有效，由对应域 CRG/`ttg_rst_sweep` 同步释放） |
| 入/出 | `wr_valid`, `wr_ready`, `wr_data[WIDTH-1:0]` | 写域 | 标准 valid/ready 写入端口；`wr_ready = !full_q`（纯寄存 Moore 输出） |
| 入 | `rd_clk`, `rd_rst_n` | 读域 | 读时钟与读域同步复位（低有效） |
| 出/入 | `rd_valid`, `rd_ready`, `rd_data[WIDTH-1:0]` | 读域 | FWFT 读出端口；`rd_valid = !empty_q && rq_wr_active_sync_q[SYNC_STAGES-1]`（含写域激活互锁），`!rd_valid` 时禁止 pop 且 `rd_data` 恒 0 |

### 3.2 `axi4_async_bridge`

平铺两组标准 5 通道 256-bit AXI4 端口：
- `s_clk`, `s_rst_n`, `s_ar*`, `s_r*`, `s_aw*`, `s_w*`, `s_b*`（上游从口，接 `core_tile_mem` / L2）
- `m_clk`, `m_rst_n`, `m_ar*`, `m_r*`, `m_aw*`, `m_w*`, `m_b*`（下游主口，接 `l3_subsys` / L3）

### 3.3 `l3_subsys`

- `clk`, `rst_n`, `dft_test_mode`, `dft_scan_en`（默认 `1'b0`）, `rst_sw_addr[SRAM_SWEEP_AW-1:0]`, `sram_cfg`（默认 `DEFAULT_SRAM_CFG`）
- `l3_rst_n_o`（L3 域扫表完成后的内部复位，供 `axi4_async_bridge` 的 `m_rst_n` 使用）
- `l3_init_done_o`（L3 SRAM 扫表完成标志）
- `up_ar*`/`up_r*`/`up_aw*`/`up_w*`/`up_b*`（上游 256-bit AXI4 从口）与 `d_ar*`/`d_r*`/`d_aw*`/`d_w*`/`d_b*`（下游 256-bit AXI4 DDR 主口）

## 4. 结构

```
 chip_top / soc_top (L3_ASYNC_EN=0 默认直通 / L3_ASYNC_EN=1 双时钟分区)
  ├─ [clk_core 域] core_tile (u_core_tile)
  │                 ├─ core_top (u_core) / mem_route / ptw_walk / dcache / mem_periph_wrap / dc_resp_*_q
  │                 └─ core_tile_mem (u_l2_subsys)
  │                     ├─ l2_cache (u_l2, 1 MiB 4-bank 1RW, 64 颗 Data 宏)
  │                     └─ axi_cpu_port_adapter (u_adapt) + ic_resp_data_q
  │                            │ 唯一 256-bit AXI4 边界 (l2_*)
  │                            ▼
  ├─ [CDC 边界]    axi4_async_bridge #(.BYPASS(!L3_ASYNC_EN)) (u_l2_l3_cdc)
  │                 └─ BYPASS=0 时：5 × ttg_async_fifo (AR / AW / W / R / B)
  │                            │ 256-bit AXI4 (l3_up_*)
  │                            ▼
  └─ [l3_clk 域]   l3_subsys #(.L3_ASYNC_EN(L3_ASYNC_EN)) (u_l3_subsys)
                    ├─ (L3_ASYNC_EN=1) 2-FF rst_sync_q + ttg_rst_sweep (u_l3_rst_sweep)
                    └─ l3_cache (u_l3, 16 MiB 4-slice 1RW, 132 颗 Tag/Data 宏) ─► d_* (DDR / u_l3_xbar_cdc)
```

| 文件 | 职责 |
| --- | --- |
| `rtl/common/ttg_async_fifo.sv` | 参数化 Cummings 双时钟 Gray-code 异步 FIFO，含 1D unpacked 存储阵列与对端复位互锁 |
| `rtl/memsys/l3_subsys/axi4_async_bridge.sv` | 5 通道 256-bit AXI4 异步桥，支持 `BYPASS=1` 0 周期零逻辑直通 |
| `rtl/memsys/l3_subsys/l3_subsys.sv` | `l3_cache` 物理分区封装与 `clk_uncore` 独立 2-FF 复位同步 + `ttg_rst_sweep` 扫表器 |
| `rtl/core/core_tile/core_tile_mem.sv` | `clk_core` 域 L2 + 4R/2W 主口整形 + `axi_cpu_port_adapter` + `ic_resp_data_q` 封装（实例化于 `core_tile` 内 `u_l2_subsys`） |
| `synth/sdc/chip_pr_template.sdc` | P&R 签核级 SDC 模板（异步时钟组、Gray-code max_delay、196 颗 2-cycle SRAM、rst_sw_addr 多周期） |

状态（`axi4_async_bridge` `BYPASS=0, FIFO_DEPTH=8, SYNC_STAGES=2`）：
- 5 个 `ttg_async_fifo` 各自保存 `mem_q [DEPTH]`（1D unpacked，无复位）、`wptr_bin_q` / `wptr_gray_q` / `rptr_bin_q` / `rptr_gray_q`（各 4-bit）、`wq_rptr_sync_q [2]` / `rq_wptr_sync_q [2]`（2-FF 同步器）、`wr_active_q` / `rq_wr_active_sync_q [2]` + `rd_active_q` / `wq_rd_active_sync_q [2]`（双向对端就绪同步器）、`full_q` / `empty_q`。总数据存储 `8 × (46 + 46 + 289 + 263 + 8) = 5,216 bit` FF，外加约 150 bit 控制/同步 FF。

## 5. 一拍内的数据流与复位安全

### 5.1 异步 FIFO 指针与数据安全
- **写域（`wr_clk`）**：当 `wr_valid && !full_q` 时将 `wr_data` 写入 `mem_q[waddr]`，同时用格雷码增量更新 `wptr_bin_q`、`wptr_gray_q`；`full_d` 由下一拍 `wptr_gray_d == (wq_rptr_sync_q[SYNC_STAGES-1] ^ FULL_XOR_MASK)` 以及 `!wq_rd_active_sync_q[SYNC_STAGES-1]` 决定。
- **读域（`rd_clk`）**：对称引入 `wr_active_q → rq_wr_active_sync_q` 2-FF 同步，`rd_valid = !empty_q && rq_wr_active_sync_q[SYNC_STAGES-1]`，`rd_fire = rd_ready && rd_valid`（写域未激活时禁止 pop 且 `rd_data` 恒 0）；`empty_d = (!rq_wr_active_sync_q[SYNC_STAGES-1]) || (rptr_gray_d == rq_wptr_sync_q[SYNC_STAGES-1])`。因 `wptr_gray_q` 须经 `SYNC_STAGES >= 2` 拍同步后才会释放 `empty_q`，读取时对应槽位数据早已在写域稳定且在读指针回传前不会被覆盖，无亚稳态风险。

### 5.2 共同复位契约与双向跨频扫表互锁（关键流片细节）
- **顶层共同复位契约（禁止单边热复位）**：`L3_ASYNC_EN=1` 时，`core_tile` 的 `rst_n`（`clk_core` 域）与 `l3_subsys` 的 `rst_uncore_n`（`clk_uncore` 域）**必须源自同一共同功能复位源**，严禁单边热复位清空指针。在 `chip_top.sv` 中 `joint_por_rst_n = dft_test_mode ? por_rst_n : (por_rst_n & rst_uncore_n)`，分别送入 `u_crg`（`clk_core` 2-FF 同步释放 + `ttg_rst_sweep`）和 `raw_uncore_rst_n = joint_por_rst_n & ~sw_rst_req` → `u_l3_subsys`（`clk_uncore` 2-FF 同步释放 + `u_l3_rst_sweep`），确保 `por_rst_n`、`rst_uncore_n` 或 `sw_rst_req` 任意一侧触发复位时，两域共同异步进复位、各自同步释放并重新扫表，彻底杜绝非零指针（如 `wptr=rptr=3`）单边归零重放旧槽位脏数据或在途事务丢失。
- **双向释放偏斜互锁**：无论 `clk_uncore` 慢于 `clk_core`（`core_rst_n` 早释放 ~4100 拍）还是快于 `clk_core`（`l3_rst_n` 早释放），`ttg_async_fifo` 双向同步 `rd_active_q → wq_rd_active_sync_q`（封锁 `wr_ready`）与 `wr_active_q → rq_wr_active_sync_q`（封锁 `rd_valid` 与 pop），确保双侧均完成复位释放并以对齐的 0 指针启动传输，且无 reset-to-data 跨域混用。
- 在 `chip_top` 启用 `L3_ASYNC_EN=1` 时，`u_l3_subsys` 下游 `d_*`（`clk_uncore` 域）与 `u_xbar`（`clk_core` 域）之间同样例化 `u_l3_xbar_cdc`（`BYPASS = !L3_ASYNC_EN`），保证 `l3_subsys` 进出口两端全隔离。

## 6. 关键路径与深度

12nm 商用工艺 9T（worst-case 角，`RVT+LVT`，`ULVT=0`，8 核标准 `compile_ultra` 含完整 DRC，`compute-node`，2026-12-13）单模块 `axi4_async_bridge`（`BYPASS=0, ID_W=6, ADDR_W=32, DATA_W=256, FIFO_DEPTH=8, SYNC_STAGES=2`）实测结果：

| 指标 | 实测值 |
| --- | --- |
| `clk_core`（`s_clk = 0.667 ns` / 1.50 GHz） | **WNS `0.00 ns`** / TNS `0.00 ns` / Hold WNS `0.00 ns` / CPL `0.58 ns`（9 级） |
| `clk_uncore`（`m_clk = 1.000 ns` / 1.00 GHz） | **WNS `0.00 ns`** / TNS `0.00 ns` / Hold WNS `0.00 ns` / CPL `0.91 ns`（11 级） |
| 面积（Cell Area） | **`7,657.55 µm²`**（`0.00766 mm²`：Comb `2,909.21 µm²` + Seq `4,748.34 µm²`） |
| 单元与寄存器数 | `14,582` Leaf Cells（`9,194` Comb + **`5,388` Sequential FFs**，`0` Macros） |
| 设计规则（DRC） | **0 Max Trans / 0 Max Cap / 0 Violating Nets** |

注：`clk_core` 域最长路径为 `u_ar_fifo/full_q_reg -> full_q_reg`（0.58 ns）与 `u_w_fifo/full_q_reg -> mem_q_reg[3][*]`（0.59 ns），在 1.50 GHz 下全部满足时序；`BYPASS=1`（默认 `L3_ASYNC_EN=0`）综合为零单元纯连线。

## 7. 与模型的差异和取舍

- 默认 `L3_ASYNC_EN=0` 时，RTL 在 `soc_top` 与 `chip_top` 中完全退化为 0 周期纯连线直通，与 `trace-model`（`AXI_L2` → `AXI_L3`）保持 0 周期差；
- `L3_ASYNC_EN=1` 为流片物理实现模式，跨越 `axi4_async_bridge` 会引入每方向 2–3 拍同步延迟，不在 `ref_cycles.txt` 逐拍锁步口径内，而是通过双时钟 CDC 压力测试与双时钟整核 `FmCheck`（0 FM 差异）验证功能完备性；
- 原 `mem_top` / `mem_axi.sv` 已于 `rtl/tapeout-hier` 退役；`rtl/memsys/axi_subsys/axi_subsys.sv` 保持未改动，作为独立/遗留两级缓存包装兼容保留。

## 8. 验证

1. **独立双时钟 Verilator CDC 压力测试 + 定向共同复位测试 + 3 项故障注入**（`tests/axi4_async_cdc/run.sh`，`--assert --x-assign unique --x-initial unique`）：
   - `1:1_phase_shift`（30,000 txns）、`3:2_non_integer`（30,004 txns）、`2:1_fast_core`（30,004 txns）、`1:2_fast_uncore`（30,003 txns），合计 **120,011 事务**，含双向偏斜中途复位、背压与背靠背满速流，**0 错误**；
   - 8 项定向非零指针共同复位测试：覆盖 `wptr=rptr=3` 非零指针空队列、非空在途队列与满队列背压状态下单边拉低 `rst_uncore_n` 或 `por_rst_n`（含双向断言与释放偏斜），实测 0 旧数据重放、0 误握手、0 挂起、复位后 5×16 新事务 100% 精确送达；
   - 3 项故障注入：`fault_inject_broken_gray`（破坏格雷码）、`fault_inject_broken_full_sync`（破坏满/同步保护）、`fault_inject_broken_wr_active_interlock`（移除写域激活互锁，复现 `wptr=rptr=3` 旧数据重放 `spurious_valid=4`）均捕错报 `rc=1`。
2. **`L3_ASYNC_EN=1` 真双时钟整核 `core_tb` 功能验证**（`tests/axi4_async_cdc/soc_top_async_l3.sv` + `tb_core_async_l3.cpp`，`clk_uncore = 1/2 clk_core`，`--assert --x-assign unique --x-initial unique`，`librefcpu` 逐条金标对拍，`compute-node`）：
   - 实测 `core_init_cyc = 4110`、`l3_init_cyc = 8213`（验证跨 4,103 拍扫表偏斜的对端复位互锁）；
   - `dcache-conflict-writeback`（1,906 提交）、`dcache-mshr-pressure`（93 提交）、`memory-stress`（**7,127,283 提交**）全部 `fm_fail=0, done=1`。
3. **默认 `L3_ASYNC_EN=0` 全套门禁**：`doc_lint` 0、`lint.sh`（常规 + `-DSYNTHESIS` + `L3_ASYNC_EN=1` 专项 `chip_top` 302 模块 0 告警）、8 线程 `fm_gate` 78/78（0 FM / 0 SVA / 0 周期差）、`soc_gate` 8/8、Linux 26/26 窗 PT/UP 逐拍全等。
4. **12nm 商用工艺 真 DC 综合**：`axi4_async_bridge`（`BYPASS=0`，`s_clk=0.667ns`, `m_clk=1.0ns`，8 核标准 `compile_ultra` 含 DRC，详见第 6 节）。

## 9. 参数与开关速查

- `soc_top` / `chip_top`：`L3_ASYNC_EN`（默认 `1'b0`）、`L3_CDC_DEPTH`（默认 `8`）；
- `axi4_async_bridge`：`BYPASS`（默认 `1'b0`）、`ID_W`（`6`）、`ADDR_W`（`32`）、`DATA_W`（`256`）、`FIFO_DEPTH`（`8`）、`SYNC_STAGES`（`2`）；
- `ttg_async_fifo`：`WIDTH`、`DEPTH`、`SYNC_STAGES`；
- `l3_subsys`：`L3_ASYNC_EN`（默认 `1'b0`）。

## 10. 变更记录

- 2026-12-15（`rtl/tapeout-hier`）：退役 `mem_top`，`u_l2_l3_cdc` 与 `u_l3_subsys` 提升至 `chip_top` / `soc_top` 与 `u_core_tile` 平级；`core_tile_mem.sv` 迁至 `rtl/core/core_tile/`（实例名 `u_l2_subsys`）；`l3_subsys` 增 `dft_scan_en` 与 `sram_cfg` 贯通；同步更新 `synth/sdc/chip_pr_template.sdc` 层次注释。
- 2026-12-13（`rtl/l3-async-cdc` R2 修复）：`ttg_async_fifo.sv` 新增对称写域激活互锁（`wr_active_q → rq_wr_active_sync_q` 2-FF 同步，`rd_valid = !empty_q && rq_wr_rst_ok` 且 `!rq_wr_rst_ok` 时禁 pop）；`chip_top.sv` 在 `L3_ASYNC_EN=1` 下合并共同复位源 `joint_por_rst_n = por_rst_n & rst_uncore_n` 同时喂给 `u_crg` 与 `u_l3_subsys` 杜绝单边热复位；`tests/axi4_async_cdc` 补非零指针空/非空/背压满队列单边触发共同复位定向测试与故障注入。
- 2026-12-13（`rtl/l3-async-cdc`）：新建 `ttg_async_fifo.sv`、`axi4_async_bridge.sv`、`l3_subsys.sv`、`core_tile_mem.sv` 与 `synth/sdc/chip_pr_template.sdc`，完成 `core_tile` vs `l3_subsys` 物理边界解耦与 L2↔L3 256-bit 5 通道异步 CDC 桥（默认 `L3_ASYNC_EN=0` 严格 0-cycle 直通）。
