---
module: axi_cpu_port_adapter
area: memsys
rtl: rtl/memsys/axi_cpu_port_adapter
model: 无对应的类。作用最接近 SimCpu.cpp 的 `icache_port_regs_seq`（将 `axi.interconnect.read_ports[MASTER_ICACHE]` 在周期开头拷成寄存的 `icache_axi_q`）
status: 整核周期与模型逐个相等（`fm_gate.sh` 78/78，周期对 `scripts/ref_cycles.txt`）
depth: 9 层 / 227 单元（单模块综合基线，2026-11-21）；`rtl/tapeout-hier` 已删除全部 `TICKS=16` 多拍累加寄存器与 `phase0`/`phase_last` 死端口，实际面积与级数更浅
---

# axi_cpu_port_adapter 设计文档

## 1. 职责

三个"非 DCache"核侧主口通道（0 = ICache 读，1 = 外设读，2 = 外设写）在私有 L2（`l2_cache`）与核侧客户端之间的单拍寄存边界（`AXI_SUBSYSTEM_FREQ_DIV = 1`）。由 `rtl/core/core_tile/core_tile_mem.sv` 实例化（`u_adapt`）。

`rtl/tapeout-hier` 已彻底删除原 `TICKS=16` 多拍折叠逻辑（`ready_acc_q`、`acc_q`、`acc_id_q`、`resp0_*_q`）以及恒为 `1'b1` 的死 `phase0` / `phase_last` 端口，仅保留与 `phase0 === phase_last === 1'b1` 代数全等的单拍寄存视图：

- `cpu_ready` / `cpu_accepted` / `cpu_accepted_id`：直接寄存当拍 `raw_*`（写通道 `EXPORT_ID = 0`，不更新 `view_accepted_id_q`）；
- `hide_resp = raw_accepted && raw_resp_valid && (raw_resp_id == raw_accepted_id)`：若响应 id 等于本拍刚接收请求的 id，则隐藏该响应；
- `cpu_resp_valid`：`raw_resp_valid && !hide_resp && !(CLEAR_ON_POP && raw_resp_ready)`；通道 0（ICache 读）置 `CLEAR_ON_POP = 1`，当 CPU 端已在当拍握手消费响应时清零寄存视图，消除陈旧回波（EXP-053 P2-1）；
- `cpu_resp_ready`：`raw_resp_ready && !hide_resp`。

## 2. 配置

| 量 | 值 | 来源 |
| --- | --- | --- |
| 通道数 `AX_NCH` | 3（0 = ICache 读，1 = 外设读，2 = 外设写） | `memcpu_pkg.sv` |
| id 位宽 `AX_ID_W` | 4（ICache 4 位；外设读/写 id 恒 `4'd0`） | `memcpu_pkg.sv`、`core_tile_mem.sv` |
| `EXPORT_ID` | `c != 2`（写通道不导出 accepted id） | `axi_cpu_port_adapter.sv` |
| `CLEAR_ON_POP` | `c == 0`（仅 ICache 读口在 pop 时清 `view_resp_valid_q`） | `axi_cpu_port_adapter.sv` |
| 时钟分频 | `AXI_SUBSYSTEM_FREQ_DIV = 1`（与 CPU 1:1 同频） | `ttg_cfg_pkg.sv` |

## 3. 接口

| 方向 | 信号 | 含义 |
| --- | --- | --- |
| 入 | `clk`、`rst_n` | 时钟与同步低有效复位 |
| 入 | `raw_ready / raw_accepted / raw_accepted_id / raw_resp_valid / raw_resp_id / raw_resp_ready [AX_NCH]` | `core_tile_mem.sv` 中私有 L2 当拍值（`l2_rd_req_ready[0/3]`、`l2_wr_req_ready[1]`、`ax_rd_accepted[0]`、`ax_rd_acc_new[3]`、`ax_wr_acc_new[1]` 等） |
| 出 | `cpu_ready / cpu_accepted / cpu_accepted_id / cpu_resp_valid / cpu_resp_id / cpu_resp_ready [AX_NCH]` | 单拍寄存后的视图，供 ICache 与 `mem_periph_wrap` / `peripheral_axi` 使用 |

## 4. 结构

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `axi_cpu_port_adapter.sv` | 44 | 实例化 3 个 `axi_cpu_port_chan` |
| `axi_cpu_port_chan.sv` | 64 | 单通道单拍寄存视图与 `hide_resp` / `CLEAR_ON_POP` 逻辑 |

状态（每通道 6 组寄存器，同步复位清零）：`view_ready_q`、`view_accepted_q`、`view_accepted_id_q`、`view_resp_valid_q`、`view_resp_id_q`、`view_resp_ready_q`。

## 5. 关键路径与深度

历史单模块综合（含原多拍逻辑时）为 9 层 / 227 单元；删去多拍累加器后每通道仅剩 1 个 4-bit 比较器（`hide_resp`）与数个逻辑门直达寄存器 D 端，路径极浅。

## 6. 与模型的差异和取舍

- 模型里没有独立对应模块；在 1:1 同频下作用等价于 `SimCpu::cycle` 开头的 `icache_port_regs_seq`（将读口状态寄存一拍供 ICache 观测）。
- `hide_resp` 在 L2 已防同 id 冲突时作为防御性门控保留。

## 7. 验证

- **整核门禁**：`scripts/fm_gate.sh` 78/78 PASS（周期对 `scripts/ref_cycles.txt` 0 偏差；ICache 每次取行均经通道 0）；
- **Lint**：`scripts/lint.sh rtl/memsys/axi_cpu_port_adapter`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh` 0 告警。

## 8. 参数速查

`AX_NCH`、`AX_ID_W`（`memcpu_pkg`）；`EXPORT_ID`、`CLEAR_ON_POP`（`axi_cpu_port_chan`）。

## 9. 变更记录

- 2026-12-15（`rtl/tapeout-hier`）：删除恒为 `1'b1` 的死 `phase0` / `phase_last` 端口与过期 `TICKS=16` 多拍累加寄存器（`ready_acc_q`/`acc_q`/`acc_id_q`/`resp0_*_q`），迁随 `core_tile_mem.sv` 实例化于 `core_tile` 内（0 周期变化）。
- 2026-11-21（EXP-053 P2-1）：`axi_cpu_port_chan` 新增参数 `CLEAR_ON_POP`，通道 0 置 1，消除已消费响应的陈旧回波。
