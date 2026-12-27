---
module: peripheral_axi
area: memsys
rtl: rtl/memsys/peripheral_axi
model: trace-model MemSubSystem/PeripheralAxi.cpp、include/PeripheralAxi.h（调度单元 `mem_subsystem.peripheral_axi_`，类 `PeripheralAxi`，阶段 `comb_commit_store`、`comb`）；设备本体是同目录的 `PeripheralModel`（`PeripheralAxi` 的子模块）
status: 整核周期与模型逐个相等（`fm_gate.sh` 78/78，周期对 `scripts/ref_cycles.txt`）
depth: 10 层（`peripheral_axi`，单模块综合，2026-11-18，`SYNTH_ABC="strash;balance;map"`，生成门代理，见第 6 节）
---

# peripheral_axi 设计文档

## 1. 职责

不经过数据缓存的访问（MMIO，即外设读写）的仿真侧发起单元，由 `rtl/core/core_tile/mem_periph_wrap.sv` 在 `EXT_MMIO_EN = 0`（核级仿真 `core_tb` / `soc_top`）时实例化为 `u_periph`（`EXT_MMIO_EN = 1` 的流片/全片 SoC `chip_top` 则切换为真实 64-bit AXI4 主口 `mem_mmio_axi`）。一次只处理一个请求，走两条路之一：

1. **环境建模的设备**（由测试平台里的设备模型回答，如定时器）：当拍接受请求，读数据由环境给（`env_rdata`），下一拍给出响应；
2. **其余地址**：经私有 L2（`core_tile_mem.sv` 的 `m_rd[3]` / `m_wr[1]`，固定旁路缓存）发一次单字访问，等响应后给出响应。

响应只有一拍有效（`resp_is_mmio` 为 1 的那一拍），空闲时 `resp_ready` 为 1。

模型是两个阶段：`comb_commit_store`（把本拍提交的设备 store 应用到设备模型）和 `comb`（请求 / 响应 / AXI 信号）；状态更新在 `seq`。

## 2. 配置

| 项 | 值 | 来源 |
| --- | --- | --- |
| 数据字 | 请求 / 响应数据 `XLEN_BITS = 64`；AXI 通路是单个 32 位字 | `ttg_cfg_pkg`、`peripheral_axi_fmt.sv` |
| AXI 访问大小 | `total_size = 字节数 - 1`，2 位，取值 0、1、3（1、2、4 字节） | `PA_SIZE_W`（`memcpu_pkg`） |
| 字节使能 | 4 位 | `axi_wr_req_wstrb` |
| AXI id 与旁路标志 | `m_rd_id[3] = 4'd0`、`m_wr_id[1] = 4'd0`、`m_rd_bypass[3] = 1'b1`、`m_wr_bypass[1] = 1'b1` | `rtl/core/core_tile/core_tile_mem.sv` |
| 实例化条件 | `mem_periph_wrap` 参数 `EXT_MMIO_EN = 0` | `rtl/core/core_tile/mem_periph_wrap.sv` |

## 3. 接口

| 方向 | 信号 | 含义 |
| --- | --- | --- |
| 入 | `req_is_mmio`、`req_wen`、`req_addr`、`req_wdata`、`req_func3` | LSU 的外设请求：地址、写使能、写数据（64 位）、访问类型 func3 |
| 入 | `env_modeled`、`env_rdata` | 该地址是否是环境建模的设备；若是，读数据（64 位，已按 func3 扩展） |
| 入 | `axi_rd_req_accepted`、`axi_rd_resp_valid`、`axi_rd_resp_data[31:0]` | 读口：请求被接受、响应及数据字 |
| 入 | `axi_wr_req_accepted`、`axi_wr_resp_valid` | 写口 |
| 出 | `resp_ready`、`resp_is_mmio`、`resp_rdata` | 给外层保持寄存器：空闲；响应有效；读数据 |
| 出 | `axi_rd_req_valid/addr/size`、`axi_rd_resp_ready` | 读请求（接 `core_tile_mem` `pa_rd_*`） |
| 出 | `axi_wr_req_valid/addr/size/wstrb/wdata`、`axi_wr_resp_ready` | 写请求（接 `core_tile_mem` `pa_wr_*`） |
| 出 | `env_rd_en`、`env_rd_addr`、`env_rd_func3` | 向环境要读数据（仅在"接受请求且是环境设备的读"那一拍为 1） |

响应给 LSU 之前，`mem_periph_wrap.sv`（`core_tile` 内）还有一级保持寄存器（`hold_ready_q` / `hold_is_mmio_q` / `hold_rdata_q`，对应模型 `mmio_resp_d`），所以 LSU 比本模块的响应晚一拍看到。

## 4. 结构

```
 core_tile ─ mem_periph_wrap (EXT_MMIO_EN=0) ─ peripheral_axi (顶层：端口适配)
                                                 ├ peripheral_axi_fmt : 格式化（组合）
                                                 └ peripheral_axi_ctl : 状态机与寄存器
```

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `peripheral_axi.sv` | 54 | 顶层 |
| `peripheral_axi_ctl.sv` | 142 | 状态机 |
| `peripheral_axi_fmt.sv` | 41 | 与访问大小有关的格式化 |

状态：`busy_q`（AXI 访问进行中）、`write_q`、`accepted_q`（请求已被接受，等响应）、`resp_valid_q`（响应这一拍有效）、`addr_q`（`[PA_BITS-1:0]`，36 位）、`wdata_q`、`rdata_q`（各 64 位）、`func3_q`。

## 5. 一拍内的数据流

输出全部来自寄存器状态（除 `env_rd_*` 和 AXI 请求有效位随状态组合得出）。

1. **空闲** = `!busy_q && !resp_valid_q`，此时 `resp_ready = 1`，`accept = idle && req_is_mmio`：
   - `env_modeled`：本拍 `env_rd_en`（若是读）；下一拍 `resp_valid_q = 1`，`rdata` = 读数据（写则 0）；
   - 否则：`busy_q = 1`，`accepted_q = 0`；
   两种情况均锁存地址、写数据、func3、写标志；
2. **发请求** = `busy_q && !accepted_q`：对应的读/写请求有效，大小、字节使能、写数据由 `peripheral_axi_fmt` 按 `func3[1:0]` 给出（0 → 1B、1 → 2B、其余 → 4B，写数据取低 32 位）；`axi_*_req_accepted` 到来后 `accepted_q = 1`；
3. **等响应** = `busy_q && accepted_q`：`axi_*_resp_ready = 1`；响应到来后 `busy_q = 0`、`resp_valid_q = 1`，读数据 = 响应字按 func3 扩展（写则 0）；
4. **响应一拍**：`resp_valid_q` 只持续一拍，这一拍不接受新请求。

读数据扩展（`peripheral_axi_fmt`）：`func3` 为 0（`lb`）、1（`lh`）符号扩展，4（`lbu`）、5（`lhu`）、6（`lwu`）零扩展，其余（`lw` 以及 `ld` 的低字）符号扩展到 64 位。

## 6. 关键路径与深度

单模块综合深度 **10 层**（2026-11-18，`SYNTH_ABC="strash;balance;map"`，生成门代理）。最长路径：`\u_ctl.func3_q [1]` → `\u_ctl.rdata_q [40]`，整体逻辑极浅。

## 7. 与模型的差异和取舍

- **设备本体不在 RTL 里**：模型里 `PeripheralModel` 是 `PeripheralAxi` 的子模块；RTL 仿真侧（`EXT_MMIO_EN = 0`）由 `tb/core/core_tb.cpp` 里的 C++ `PeripheralModel` 经 `env_modeled / env_rdata / env_rd_en` 接入，全片 SoC（`chip_top`，`EXT_MMIO_EN = 1`）改由真实 64-bit AXI4 `mem_mmio_axi` 经 `soc_xbar` 访问片上外设；
- **提交时的设备 store**：仿真侧由 `core_tb.cpp` 在提交时调用 `periph.on_commit_store`（`sd` 按两个字写）；
- **读数据高 32 位**：模型的 `extract_read_data` 返回 32 位值再放进 64 位 `rdata`（高 32 位为 0）；RTL 的 `peripheral_axi_fmt` 对 `lb` / `lh` / `lw` 做符号扩展到 64 位（仅影响非建模地址的 32-bit 读；建模地址两边均由设备模型按 func3 扩展）；
- 模型的 `req_id` 是 8 位恒 0，RTL 的 AXI id 与旁路标志固定在 `core_tile_mem.sv` 中（`m_rd_id[3] = 4'd0`、`m_wr_id[1] = 4'd0`、`m_rd_bypass[3] = 1'b1`、`m_wr_bypass[1] = 1'b1`）。

## 8. 验证

- **整核门禁**：`scripts/fm_gate.sh` 78/78 PASS（周期对 `scripts/ref_cycles.txt` 0 偏差；`timer-mmio` 等覆盖环境建模设备路径）；
- **全片 SoC 门禁**：`scripts/soc_gate.sh` 10/10 PASS（覆盖 `chip_top` 的 `EXT_MMIO_EN = 1` `mem_mmio_axi` 路径）；
- **Linux 整核门禁**：`scripts/linux_gate.sh` / `linux_segments_cmp.sh`（26/26 窗，串口、定时器、中断全覆盖）；
- **Lint**：`scripts/lint.sh rtl/memsys/peripheral_axi`、`scripts/lint_chip.sh`、`scripts/lint_soc.sh` 0 告警。

## 9. 参数速查

`XLEN_BITS`（`ttg_cfg_pkg`）；`PA_SIZE_W`（`memcpu_pkg`）。

## 10. 变更记录

- 2026-12-15（`rtl/tapeout-hier`）：删除恒为 `1'b1` 的死 `cpu_en` 端口；`mem_top` / `mem_axi` 退役，改由 `core_tile/mem_periph_wrap.sv`（`EXT_MMIO_EN = 0`）实例化并内置 `hold_*_q` 保持寄存器，主口 id/bypass 固定在 `core_tile_mem.sv`。
- 2026-11-28 清理：文件头去掉旧 `spec/peripheral_axi.io` 引用。
- 更早：`f0bd79d` rv64 step 6（8 字节 MMIO `ld`/`sd`）；`4e954d7` ROB 紧凑清理；`2d78026` 初次引入。
