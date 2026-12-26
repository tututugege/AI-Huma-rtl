---
module: core_tile
area: core
rtl: rtl/core/core_tile（core_tile.sv、core_tile_mem.sv、mem_periph_wrap.sv、mem_mmio_axi.sv）
model: trace-model SimCpu + MemSubsystem + AXI_L2（纯 `clk_core` 物理分区：0-cycle 等价重组，不含行为变更）
status: 已合入 main（替换已退役的 mem_top；fm_gate 78/78 0 周期差，Linux 26/26 窗全等，soc_gate 8/8）
depth: 待测（含 core_top + dcache + ptw_walk + mem_route + l2_cache 全部 clk_core 逻辑，DC 展开与链接体检见设计笔记）
---

# core_tile 设计文档

## 1. 职责

面向真实工业流片（Tapeout）与物理实现（P&R）的纯 `clk_core` 域物理分区顶层，替代历史遗留的 `mem_top` 逻辑胶水：

1. **物理分区边界**：将高频 `clk_core` 域的全部核心、L1/L2 存储与私有互连收束到单一模块 `core_tile` 内，对外只暴露窄标准接口（单组 256-bit AXI4 L2 Master + 单组 64-bit AXI4 MMIO Master + 中断/DFT/SRAM 配置总线），并与平级 `u_l2_l3_cdc` + `u_l3_subsys`（`clk_uncore` 域共享 L3）物理平级对接。
2. **薄 `core_top` 封装（无物理阻隔）**：内部保留 `core_top u_core`（`u_front` + `u_back` + `u_pmu_ev`）作为逻辑组织层，便于测试平台维护；综合与 P&R 不对 `u_core` 设硬阻隔或全局 `dont_touch`，允许工具自由跨界优化 `u_lsu ↔ u_dtlb ↔ u_dcache` 关键路径。
3. **综合诊断端口隔离**：所有纯观察性退休流端口（`rob_commit_*`、`ftq_commit_info_resp_pc`、`out_commit_entry_uop_diag_val`、`out_mispred`、`out_redirect_pc`、`rob_bcast_*`）均以 `` `ifndef SYNTHESIS `` 隔离；仿真期 `soc_top` / `core_tb` 仍完整可见（`SOC_FM=1` 逐条比对 100% 不变），`-DSYNTHESIS` 与 DC 展开顶层 **0 根 `rob_commit_*` 端口**。
4. **安全流片标准桩**：
   - `sram_cfg`（`ttg_sram_pkg::sram_cfg_t`，默认 `DEFAULT_SRAM_CFG = '{rm: 4'b0010, rme: 1'b0, test1: 1'b0}`）贯通至内部全部 SRAM 宏（`u_core`、`u_ptw`、`u_dcache`、`u_l2_subsys`），在 `chip_top` 顶层静态绑死安全常量，杜绝活态软件误改 SRAM 读写裕度导致阵列损坏；
   - `dft_scan_en` 贯通至 `core_tile` 边界，与通用门控原语 `ttg_icg` 配套；
   - 保持现有 `rst_n` / `rst_sw_addr` 0-cycle 复位扫表协议 100% 不变（不新增复位打拍级）。
5. **清理历史 `TICKS=16` 胶水**：编译期护栏强制 `AXI_SUBSYSTEM_FREQ_DIV == 1`，彻底删除恒为 `1'b1` 的 `phase0` / `phase_last` / `cpu_en` / `phase_q` 死端口与逻辑。

## 2. 配置

| 参数 / 常量 | 值 | 来源 | 说明 |
| --- | --- | --- | --- |
| `EXT_MMIO_EN` | 默认 `1'b1` | `core_tile` 参数 | `1` = 真实 64-bit Full-AXI4 MMIO Master（`chip_top` / 综合）；`0` = 仿真 `peripheral_axi`（`soc_top`） |
| `AXI_SUBSYSTEM_FREQ_DIV` | 必须为 `1` | `ttg_cfg_pkg` | 编译期 `$error` 护栏，拒绝非 1 分频配置 |
| `SRAM_SWEEP_AW` | `13` | `ttg_sram_pkg` | 复位扫表地址位宽 |
| `DEFAULT_SRAM_CFG` | `'{rm:4'b0010, rme:0, test1:0}` | `ttg_sram_pkg` | SRAM 安全静态配置默认值 |

## 3. 接口

| 方向 | 信号组 | 说明 |
| --- | --- | --- |
| 入 | `clk`、`rst_n`、`rst_sw_addr[SRAM_SWEEP_AW-1:0]` | `clk_core` 域主时钟、展宽后同步复位、4-state 安全 SRAM 扫表地址 |
| 入 | `dft_scan_en`（默认 `1'b0`）、`sram_cfg`（默认 `DEFAULT_SRAM_CFG`） | DFT 扫描使能与静态 SRAM 裕度配置总线 |
| 入 | `interrupt_inject_{software,external,supervisor_external,timer}_irq_pending(_valid)` | 软件/外部/特权外部/定时器中断输入 |
| 双向 | `l2_ar*` / `l2_r*` / `l2_aw*` / `l2_w*` / `l2_b*` | 唯一 256-bit AXI4 Master 口，直连 `u_l2_l3_cdc` → `u_l3_subsys` |
| 双向 | `mmio_ar*` / `mmio_r*` / `mmio_aw*` / `mmio_w*` / `mmio_b*` | 64-bit Full-AXI4 MMIO Master 口（`EXT_MMIO_EN=1` 有效） |
| 双向（仅 `` `ifndef SYNTHESIS ``） | `env_modeled`、`env_rdata`、`env_rd_en/addr/func3` | 仿真外设模型接口（仅 `EXT_MMIO_EN=0` 有效） |
| 出（仅 `` `ifndef SYNTHESIS ``） | `rob_commit_*`、`rob_bcast_*`、`ftq_commit_info_resp_pc`、`out_commit_entry_uop_diag_val`、`out_mispred`、`out_redirect_pc` | 纯观察性退休与重定向流，供 `soc_top` / `core_tb` 逐条对齐 |

## 4. 结构

```
core_tile (纯 clk_core 物理分区)
 ├── core_top (u_core)          : core_front (u_front) + back_top (u_back) + pmu_ev_core (u_pmu_ev)
 ├── mem_route (u_route)        : LSU / ICache 4-color probe / PTW 仲裁 + PTW→L2 直连通道
 ├── dc_resp_*_q                : ICache 探针响应 1 拍寄存边界
 ├── ptw_walk (u_ptw)           : Sv39 页表遍历器 + 统一 4KB STLB / SP CAM / PWC
 ├── dcache (u_dcache)          : 64 KiB 4-way VIPT L1D + SWB + MSHR + WB + Berti 预取器
 ├── mem_periph_wrap (u_periph_wrap) : EXT_MMIO_EN=1 → mem_mmio_axi (64b AXI4) / 0 → peripheral_axi
 └── core_tile_mem (u_l2_subsys): 1 MiB 4-bank 1RW l2_cache (u_l2) + axi_cpu_port_adapter (u_adapt) + ic_resp_data_q
                                       │
                                       └── 256-bit AXI4 Master (l2_*) ─► u_l2_l3_cdc ─► u_l3_subsys
```

| 文件 | 职责 |
| --- | --- |
| `rtl/core/core_tile/core_tile.sv` | 477 | 纯 `clk_core` 域物理分区顶层，集成 `u_core` + 本地存储/外设/私有 L2 子系统 |
| `rtl/core/core_tile/core_tile_mem.sv` | 303 | 4R/2W 主口适配 + `l2_cache` + `axi_cpu_port_adapter` + `ic_resp_data_q`/`pa_rd_resp_data_q` 封装 |
| `rtl/core/core_tile/mem_periph_wrap.sv` | 179 | `EXT_MMIO_EN` 选择仿真 `peripheral_axi` 或真实 64-bit `mem_mmio_axi` + 1 拍响应保持寄存 |
| `rtl/core/core_tile/mem_mmio_axi.sv` | 234 | 64-bit Full-AXI4 Device-nGnRnE 单拍 MMIO 主口（绕开 LLC） |

## 5. 一拍内的数据流

所有子模块同频运行于 `clk_core`（`AXI_SUBSYSTEM_FREQ_DIV == 1`），无多 tick 折叠状态：
1. `u_core` 发出 ICache 读/探针、ITLB/DTLB 页表遍历、LSU load/store 与 MMIO 请求；
2. `u_route` 将 ICache/PTW 一致性探针复用至 `u_dcache` P3 口并将 PTW 缺失路由至 `u_l2_subsys` 读口 2；
3. `u_dcache` 通过组合 `dcache_resp` 当拍返回命中/冲突/重发响应与 fill 唤醒；
4. `u_l2_subsys` 将 ICache/DCache/PTW/外设请求接入 4-bank 私有 `u_l2`，未命中经唯一 256-bit AXI4 `l2_*` 口送往平级 `u_l2_l3_cdc` 与 `u_l3_subsys`。

## 6. 关键路径与深度

本模块为结构重组封装（0 周期、0 额外寄存器级），关键路径位于 `u_core`（前端/后端）、`u_dcache` 与 `u_l2_subsys/u_l2`。P&R SDC 见 `synth/sdc/chip_pr_template.sdc`（64 颗 L2 Data 宏位于 `u_core_tile/u_l2_subsys/u_l2/...`）。

## 7. 与模型的差异和取舍

- **0-cycle 等价**：相比原 `core_top + mem_top`，`core_tile` 与平级 `u_l2_l3_cdc` / `u_l3_subsys` 仅改变物理模块边界与删除恒为 `1'b1` 的 `TICKS=16` 仿真胶水，在默认 `L3_ASYNC_EN=0` 下与 `trace-model` 逐拍完全等价。
- **退役旧模块**：原 `rtl/memsys/mem_top/mem_top.sv` 与历史遗留未实例化的 `mem_axi.sv` 彻底删除；`core_tile_mem.sv`、`mem_periph_wrap.sv`、`mem_mmio_axi.sv` 迁入 `rtl/core/core_tile/`。

## 8. 验证

- `scripts/lint.sh`（含 `lint_chip.sh` + `lint_soc.sh` normal & `-DSYNTHESIS`）0 警告 / 0 错误；
- `scripts/fm_gate.sh` 78/78 PASS（0 周期差）；
- `linux26` 26/26 窗 PASS；
- `scripts/soc_gate.sh` DDR64 + DDR128 10/10 PASS + `-GL3_ASYNC_EN=1` 双时钟 `lint_soc` 0 错；
- 12nm 商用工艺 DC `analyze + elaborate + link` 体检验证 `core_tile` / `l3_subsys` / `chip_top(L3_ASYNC_EN=1)` 宏数、196 颗 2-cycle MCP 精确匹配及 0 根 `rob_commit_*` 端口。

## 9. 参数与开关速查

- `EXT_MMIO_EN`（`core_tile`）：`1'b1`（`chip_top` / 综合默认），`1'b0`（`soc_top` 仿真模型）。

## 10. 变更记录

- 2026-12-26（`rtl/zfa-zihpm`，`Zihpm` 内部互联，零 CMO）：`core_tile.sv` 内部将 `u_dcache` 的 1 拍寄存输出 `pmu_dc_ld_hit_q[2:0]` / `pmu_dc_ld_miss_q[2:0]` 直连 `u_core`（不改变 `core_tile` 对外端口）。
- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`core_tile` / `core_tile_mem` / `mem_periph_wrap` / `mem_mmio_axi` 全部物理地址口及 `ext_pf_line[PA_LINE_BITS-1:0]` 参数化至 `PA_BITS = 36`（`PPN_BITS = 24`、`PA_LINE_BITS = 30`）。
- 2026-12-25（`rtl/batch2-merge`，修复 A-5）：`core_tile_mem.sv` 为通道 1 外设旁路读响应新增 1 拍寄存 `pa_rd_resp_data_q`（与 `u_adapt` 的 `ad_resp_valid[1]` 精确对齐），解决 `u_l2` 在 T 拍弹空 `ext_r_q` 后 T+1 拍 `pa_rd_resp_data` 恒读为 0 的缺陷；0 周期变化。
- 2026-12-25（`rtl/rvfi-act-fuzz`）：在 `` `ifdef RVFI `` 下将 `u_core` 的 8 路标准 `rvfi_*` 观测端口透传至 `core_tile` 边界（默认与 `-DSYNTHESIS` 零改动）。
- 2026-12-25（`rtl/rva23-light`）：`core_tile` / `core_top` / `back_top` 新增 64 位 `clint_mtime` 输入（接 `u_clint.mtime_o` 或仿真外设 `mtime`），进入 `csr` 即打 1 拍寄存为 `R_MTIME`，零外部时序风险。
- 2026-12-17（`rtl/pf-timely-berti`）：`core_tile` 与 `core_tile_mem` 内部直连 `u_dcache` → `u_l2_subsys/u_l2` 的 27-bit 纯 FF 侧带 `ext_pf_valid`/`ext_pf_line`（不改变 `core_tile` 对外端口）。
- 2026-12-15（`rtl/tapeout-hier`）：新建 `core_tile` 纯 `clk_core` 物理分区并退役 `mem_top`；隔离 `` `ifndef SYNTHESIS `` 观察端口；贯通静态安全 `sram_cfg` 与 `dft_scan_en`；清理全部过期 `TICKS=16 / phase0 / phase_last / cpu_en / phase_q` 胶水。
