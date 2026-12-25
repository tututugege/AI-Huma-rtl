---
module: soc_top
area: core
rtl: rtl/core/soc_top/soc_top.sv
model: trace-model SimCpu.cpp / include/SimCpu.h（`SimCpu::cycle`：核 + `MemSubsystem` + `AxiSubsystem` 的整体调度；不是单个调度单元）
status: 整核周期与 trace-model 逐个相等（`core_tb` + `fm_gate.sh` 78/78 PASS，0 周期差；26 窗 Linux PT/UP 全等）
depth: 仅顶层连线（见 core_tile / core_top / l3_async_cdc）
---

# soc_top 设计文档

## 1. 职责

整核闭环的最外层：以与 `chip_top` 对称的平级物理结构实例化 `u_rst_sweep`（`ttg_rst_sweep`）+ `u_core_tile`（`core_tile #(.EXT_MMIO_EN(1'b0))`，见 [core_tile.md](core_tile.md)）+ `u_l2_l3_cdc`（`BYPASS = !L3_ASYNC_EN`）+ `u_l3_subsys`（`L3_ASYNC_EN = 1'b0`，见 [l3_async_cdc.md](l3_async_cdc.md)）。复位先经 `ttg_rst_sweep` 展宽（SRAM 在复位里清零，[common.md](common.md) 4.1 节）。原 `phase0` 死输出口已随 `TICKS=16` 胶水清理一并删除。

边界之外（留在测试平台 `tb/core` → `core_tb`）：DDR 从设备（`d_*` 端口，AXI AR / R / AW / W / B）、外设模型（`env_*` 端口：`env_modeled`、`env_rdata` 入，`env_rd_en / addr / func3` 出）、物理内存、中断源（`interrupt_inject_*` 输入）、时钟与复位。逐条退休流（`rob_commit_*`、`rob_bcast_*`、`out_mispred`、`out_redirect_pc`、`ftq_commit_info_resp_pc`、`out_commit_entry_uop_diag_val`）从 `core_top` 直接导出，给测试平台的函数模型逐条对比。真实流片向 SoC 顶层与全套片上 AXI4/外设由 `chip_top` + `tb/soc`（`soc_tb`）独立承载（见 [chip_top.md](chip_top.md)），两者职责正交：`core_tb` 守护核+存储微架构与三仓逐拍对齐，`soc_tb` 守护全片 AXI4 互联与真实外设集成。

模型对应：`SimCpu::cycle` 同时驱动核、`MemSubsystem` 和 `AxiSubsystem`；RTL 把"核"和"访存 + AXI"分成两个子树，由 `soc_top` 拼起来。`DDR`、`MMIO`、`PhysMemory`、`PeripheralModel` 在模型里是 `SimCpu` 的成员，在 RTL 里是测试平台（用的是模型同源的源码，`tb/core/platform`）。

## 2. 配置

| 量 | 值 | 来源 |
| --- | --- | --- |
| 时钟 | `clk`（访存域的 tick 时钟）、`clk_cpu`（核时钟） | 端口；测试平台在每个 CPU 周期的 tick 0 给 `clk_cpu` 一个脉冲（`tb/core/core_tb.cpp`），现行 `AXI_SUBSYSTEM_FREQ_DIV = 1`，即每个 `clk` 沿都同时给 `clk_cpu` 脉冲 |
| 数据宽度 | `XLEN_BITS = 64` | `ttg_cfg_pkg` |
| 提交宽度 | `COMMIT_WIDTH = 8` | `ttg_cfg_pkg` |
| DDR 数据拍 | 256 位，AXI id 6 位 | `d_rdata`、`d_rid` 位宽 |

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `clk`、`clk_cpu`、`rst_n` | 时钟与复位 |
| 入 | `interrupt_inject_{external, supervisor_external, timer}_irq_pending` 与 `_valid` | 外部注入的中断（测试平台的外设模型给） |
| 入 | `env_modeled`、`env_rdata` | 外设模型：该 MMIO 地址是否被模型承接、读数据 |
| 入 | `d_arready`、`d_rvalid / d_rid / d_rdata`、`d_awready`、`d_wready`、`d_bvalid / d_bid / d_bresp` | DDR 从口输出 |
| 出 | `env_rd_en / env_rd_addr / env_rd_func3` | 对外设模型的读请求 |
| 出 | `d_arvalid / id / addr / len`、`d_awvalid / id / addr / len`、`d_wvalid / data / strb / last`、`d_rready`、`d_bready` | DDR 主口 |
| 出 | `init_done` | 复位展宽结束（`ttg_rst_sweep`）：外部 `rst_n` 释放后再过 `SRAM_SWEEP_CYCLES`（4100）拍为 1；测试台从这之后开始计周期（`common.md` 4.1 节） |
| 出 | 退休流和重定向 | 见上；给测试平台逐条对比 |

PMU 事件总线（`core_top` 里的 `pmu_ev_inc`）**没有**出现在 `soc_top` 的端口上，测试平台通过 `tb/core/pmu_public.vlt` 声明的 public 变量按层次名读（`soc_top__DOT__u_core_tile__DOT__u_core__DOT__pmu_ev_inc`，`tb/core/core_tb.cpp`）。

## 4. 结构

```
 rst_n ─► ttg_rst_sweep (u_rst_sweep) ─► core_rst_n、rst_sw_addr、init_done
 clk   ─► core_tile #(.EXT_MMIO_EN(0)) (u_core_tile) ─► u_l2_l3_cdc (BYPASS=1) ─► l3_subsys (u_l3_subsys) ─► d_* ↔ DDR 从口
            │ 退休流 / 重定向 / env_* ↔ 外设模型
            ▼
        测试平台：逐条对比、外设 / 物理内存 / DDR / 中断
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `soc_top.sv` | 266 | 端口与顶层平级实例：`ttg_rst_sweep u_rst_sweep`、`core_tile #(.EXT_MMIO_EN(1'b0)) u_core_tile`、`axi4_async_bridge u_l2_l3_cdc`、`l3_subsys u_l3_subsys` |

`soc_top.sv` 是手工维护的（2026-11 以前由一个生成器生成，生成器和规格已删除）。自己没有寄存器和逻辑；复位展宽在 `ttg_rst_sweep` 里。

## 5. 一拍内的数据流

没有自己的逻辑。测试平台每个 CPU 周期做的事（`tb/core/core_tb.cpp`）：DDR 从口输出 → RTL → RTL 主口输出 → DDR 输入 → DDR `seq` → 时钟沿（`clk = 1`，tick 0 时 `clk_cpu = 1`）→ tick 0 之后外设模型 `tick()` 并更新下一周期的中断输入。外设读（`env_*`）的 `env_modeled` 变化后会再求值一次，让 `env_rd_en` 稳定（`soc_tb.cpp` 的注释）。与模型的顺序对应：`SimCpu::cycle` 先 `icache_port_regs_seq`，随后组合各阶段，最后各部件 `seq`。

## 6. 关键路径与深度

本模块只有连线，没有逻辑；整芯片的关键路径在 `core_tile` 与 `l3_subsys` 的子模块里（见各自文档）。跨 `core_top` / `dcache` 的组合路径见 [core_tile.md](core_tile.md)、[lsu.md](lsu.md) 与 [dcache.md](dcache.md)。

## 7. 与模型的差异和取舍

- 双时钟：RTL 保留 `clk` 和 `clk_cpu` 端口以兼容 `vcd_query.py` 与测试台；现行 `AXI_SUBSYSTEM_FREQ_DIV = 1`，两者同沿触发。模型没有时钟概念，一个 `SimCpu::cycle` 就是一个 CPU 周期。
- 外设：模型的 `PeripheralModel` 在 `MemSubsystem` 里；RTL 的 `peripheral_axi` 只管请求侧，设备在测试平台（`env_*`）。
- 没有 `restore_pc`（从快速模式切回）和检查点恢复入口：测试平台用 `ckpt2image.py` / `ckpt2stub.py` 把检查点变成镜像和启动桩（见 `scripts/linux_segments_cmp.sh`）。
- 原 `mem_top.sv`、`mem_axi.sv` 及 `TICKS=16` / `phase0` / `phase_last` / `cpu_en` 胶水已于 2026-12-15（`rtl/tapeout-hier`）彻底删除；`core_tile.sv` 在编译期通过 `$error` 护栏强制 `AXI_SUBSYSTEM_FREQ_DIV == 1`。

## 8. 验证

- **门禁**：`scripts/fm_gate.sh <core_tb> <outdir>`：78 个程序，每条提交对比函数模型（`SOC_FM=1` 构建）；周期对 `scripts/ref_cycles.txt`（模型同配置生成）。构建：`SOC_FM=1 CORE_OUT=<绝对路径> bash tb/core/build.sh`。
- **SVA 断言与覆盖（`SOC_SVA=1`）**：`sva/sva_axi_ddr.sv` 通过 `bind` 挂载至 `soc_top`（零综合污染），检查外部 DDR AXI4 主口 AR/AW/W 通道 `valid` 稳定性规则，并带 5 个通道握手 cover（AR/AW/W/R/B；`programs/directed/llc_ddr_wb.S` 已打通 AW/W/B 92 次）。
- **构建与运行期验证开关**：`tb/core/build.sh` 支持 `SOC_ASSERT=1`、`SOC_SVA=1`、`SOC_XINIT_UNIQUE=1`、`SOC_COV=1|all`（默认全关）；运行期支持 `SOC_TB_FM_STRICT=1`（MMIO/跨字 store + 18 架构 CSR + 特权级对比）与 `SOC_TB_COV_OUT`。
- **Lint**：`scripts/lint_chip.sh`（以 `soc_top` 为顶，整芯片 Verilator `-Wall`）。
- **冒烟**：`scripts/soc_smoke.sh`（周期对 `scripts/ref_cycles.txt`）、`scripts/cmp_trace_model.sh`（整程序周期与提交数对模型）。
- **Linux 启动门禁**：`scripts/build_soc64_linux.sh`（rv64 测试平台，逐条对比，默认 4 个仿真线程）、`scripts/linux_gate.sh`（全程）、`scripts/linux_segments_cmp.sh`（并行窗口）。
- **与模型对齐诊断**：`scripts/align_check.sh`、`scripts/pmu_parity.sh`（见 pmu.md）。
- 没有 `soc_top` 自己的模块级测试：它没有逻辑。

## 9. 参数与开关速查

`soc_top` 没有参数（原 `PF_EN` 已删除，L1D Berti 预取器固定开）；测试平台环境变量 `SOC_TB_RAND_INIT`（随机上电值的种子，需 `SOC_XINIT_UNIQUE=1` 构建）、`SOC_TB_FM`、`SOC_TB_SEMIHOST`、`SOC_TB_PMU`、`SOC_TB_LOG` 等（见 `tb/core/core_tb.cpp`）；构建开关 `SOC_FM`、`SOC_XLEN`、`CORE_VOPT`/`SOC_VOPT`（`tb/core/build.sh`）。

## 10. 变更记录

- 2026-12-25（`rtl/pa36`，36 位物理地址空间扩展）：`soc_top` 与 `sva/sva_axi_ddr.sv` 全部 DDR/MMIO 地址端口参数化至 `[PA_BITS-1:0]`（36 位 / 64 GiB 空间，62 GiB 稀疏 `mmap` DDR）；新增 >4 GiB + >=64 GiB 缺页定向测试 `programs/directed/sv39_pa36.S`（与 `tm-pa36` / `fm-pa36` 零差异逐拍对齐）。
- 2026-12-25（`rtl/rvfi-act-fuzz`）：在 `` `ifdef RVFI `` 下透传 `u_core_tile` 的 8 路标准 `rvfi_*` 观测端口至 `soc_top`，配套 `tb/core/build.sh` `RVFI=1` 构建选项、`core_tb.cpp` 退休流协议校验器与 `tests/rvfi_smoke/run.sh`（默认构建零改动）。
- 2026-12-25（`rtl/rva23-light`）：`soc_top` 新增 64 位输入 `clint_mtime`（由 `core_tb` 从 `PeripheralModel` 驱动并透传至 `u_core_tile`），支持 `Zicntr` `time` 与 `Sstc` `stimecmp` 与模型逐拍一致。
- 2026-12-15（`rtl/tapeout-hier`）：退役 `mem_top`，重组为 `u_rst_sweep` + `u_core_tile`（`EXT_MMIO_EN=0`）+ `u_l2_l3_cdc` + `u_l3_subsys` 平级结构；删除死输出口 `phase0`；同步更新 `core_public.vlt`、`gen_soc_probe.py`、`core_tb.cpp`（移除 `phase_q` skipmask hack，保留 `clk_cpu` 供 `vcd_query.py` 兼容）。
- 2026-11-29 清理 E：改名 `rob_commit_commit_entry_*` → `rob_commit_*`（如 `rob_commit_valid`、`rob_commit_uop_type`）；`peripheral_req_mmio_fun3` → `peripheral_req_mmio_func3`（只改名字，周期不变）。
- 2026-11-28 清理：删参数 `PF_EN`（默认 1、没人覆盖；注释写的 h1 实为 Berti），`mem_top` 实例不再传它（周期不变）。
- 2026-11-28（文档核对）：结构一节补 `u_rst_sweep`、行数 193；测试平台路径改为 `tb/core/core_tb.cpp`、`tb/core/pmu_public.vlt`。
- 2026-11-28（`rtl/fe-2ahead`）：新增 `ttg_rst_sweep`，`core_top` / `mem_top` 的复位改用展宽后的 `core_rst_n`（SRAM 在复位里清零，`common.md` 4.1 节），新增输出 `init_done`；`core_tb` 跑到 `init_done` 才开始计周期，周期与模型不变（`fm_gate.sh` 77/77、0 周期差）。

- 2026-11-26：测试台目录由 `tb/soc/`（`soc_tb`）更名为 `tb/core/`（`core_tb`），将 `tb/soc/`（`soc_tb`）让给真实全片 SoC `chip_top`；`soc_top` 端口与行为 100% 不变（`EXT_MMIO_EN=0`、`software_irq=0`），`fm_gate.sh` 77/77 PASS（0 周期差）。
- 旧版文档（第 1~5 节的"锁步 / mutants / 16 tick 规则"）按 16 倍频方案写成，已按现行配置重写。
