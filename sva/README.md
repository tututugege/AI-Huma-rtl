# `rtl/sva/` — 非侵入式 SVA 断言与覆盖率框架

本目录通过 SystemVerilog `bind` 将全核及全片 SoC 微架构不变量断言与功能覆盖点挂载到 RTL 模块上：
- **零综合污染**：`scripts/rtl_files.sh` 与综合脚本不会拉入本目录，且本目录所有 `.sv` 文件均严格包裹在 `` `ifndef SYNTHESIS ... `endif `` 中。
- **零快速测试拖慢**：默认构建关闭，仅在显式设置 `SOC_SVA=1` 时启用（`tb/core/build.sh` 与 `tb/soc/build.sh` 均支持）。

## SVA 模块清单（共 11 个断言模块 + 1 个中央绑定 `sva_binds.sv`）

| 文件 | 绑定目标 | 日志标签 | 覆盖的核心不变量 |
|---|---|---|---|
| `sva_rob.sv` | `rob_core` | `[SVA_ROB]` | ROB 计数/头尾 one-hot/空满一致性、flush 与提交协议 |
| `sva_ren.sv` | `ren_core` | `[SVA_REN]` | 空闲表计数守恒、分配与 walk/flush 互斥 |
| `sva_lsu.sv` | `lp_core` | `[SVA_LSU]` | STQ/LDQ 计数、已提交 store/WCB/uncacheable/LR-SC 保留状态 |
| `sva_axi_ddr.sv` | `soc_top` | `[SVA_AXI]` | `soc_top` 外部 DDR 通道基础握手稳定性 |
| `sva_csr.sv` | `back_top` | `[SVA_CSR]` | 特权级/CSR 精确异常、中断委托、mret/sret、wbuf/reclaim 不变量 |
| `sva_dcache_vipt.sv` | `dcache` | `[SVA_DCACHE]` | VIPT Tag way-hit `$onehot0` 与单色驻留影子检查、MSHR 行唯一性、`SYN_EVICT_S1/S2` 脏同义驱逐与不丢写回、SWB/WB/MSHR 计数边界及无溢出、Fill/响应握手完整性 |
| `sva_l2_l3_coh.sv` | `l2_bank` / `l3_slice` / `l3_cache` | `[SVA_L2]` / `[SVA_L3]` / `[SVA_L2L3]` | L2 Bank / L3 Slice Tag way-hit `$onehot0`、非 stale MSHR 行唯一性、L2↔L3 及 L3↔DDR 请求/响应信用与未完成事务守恒（无下溢/溢出/重复 ID）、MSHR/VQD 活性看门狗 |
| `sva_bpu_ftq.sv` | `ftq_ibuf` / `bpu` | `[SVA_FTQ]` / `[SVA_BPU]` | Unified FTQ-64 六指针循环偏序 (`train <= comm <= pd <= {ifu, s2} <= bpu`)、`ibuf` 计数与防溢出/防下溢、`ftq_pc` 四写口互斥、BPU `u_rf_rec` 预发对齐 / S3 override / refetch 冲刷不变量 |
| `sva_isu_prf.sv` | `isu_iq` / `isu_fp_gate` / `prf` | `[SVA_ISU]` / `[SVA_PRF]` | 全部 7 个物理 Issue Queue 槽位掩码与 `used_q` 一致性、`isu_fp_gate` 每拍 FP 写回预约 ≤ 2、`prf` 4B×4R 读仲裁每 bank ≤ 4 读口且映射合法、INT/FP 同拍写回无非零同 preg 冲突 |
| `sva_tlb_ptw.sv` | `tlb_mmu_core` / `ptw_walk_engine` | `[SVA_TLB]` / `[SVA_PTW]` | `sfence.vma` 次拍全清 ITLB/DTLB/L2TLB/SP/PWC、ITLB/DTLB 命中路 `$onehot0`、PTW 4 槽队列状态与活性看门狗、Sv39 合法叶 PTE 绝不产出 `PA >= 4 GiB`（否则必报 fault） |
| `sva_axi_soc.sv` | `l3_cache` / `soc_top` / `chip_top` | `[SVA_AXI4]` | 完整 ARM AXI4 协议合规：`AR/AW/W/R/B` `!READY` 载荷稳定性、`WLAST` 拍数 = `AWLEN+1`、`RLAST` 拍数 = `ARLEN+1`、零悬空事务时 `BVALID/RVALID` 禁发（防孤儿响应）、`BID/RID` 活跃 ID 匹配（覆盖 L2↔L3、`soc_top` DDR 及 `chip_top` DDR/MMIO/BootROM/SRAM） |

## 可用开关

### 编译期（`tb/core/build.sh` 与 `tb/soc/build.sh`）
| 开关 | 默认值 | 作用 |
|---|---|---|
| `SOC_ASSERT=1` | `0` | 开启 Verilator `--assert`（激活 RTL 内已有断言；`soc_tb` 默认开启） |
| `SOC_SVA=1` | `0` | 挂载 `rtl/sva/*.sv` 并自动开启 `--assert`（同时适用于 `core_tb` 与 `soc_tb`） |
| `SOC_XINIT_UNIQUE=1` | `0` | （`core_tb`）将 `--x-assign 0 --x-initial 0` 切换为 `unique`（暴露去复位数组的未初始化依赖） |
| `SOC_COV=1` | `0` | （`core_tb`）开启 Verilator line + user（SVA cover）覆盖率；`SOC_COV=all` 额外加 `--coverage-toggle` |

### 运行期（`core_tb`）
| 环境变量 | 默认值 | 作用 |
|---|---|---|
| `SOC_TB_FM_STRICT=1` | 关 | 在 `SOC_TB_FM=1` 下额外校验：MMIO/跨字 store 数据 + 每次提交周期边界的 `privilege` 与 18 个架构 CSR（含 `fcsr`） |
| `SOC_TB_COV_OUT=<path>` | `coverage.dat` | `SOC_COV=1` 构建时的覆盖率输出文件路径 |
| `SOC_TB_RAND_INIT=<种子>` | `0`（全零） | 所有寄存器和存储随机上电值（需 `SOC_XINIT_UNIQUE=1` 构建），检查设计不依赖上电值 |

## 故障注入自检（`tests/sva_fi/`）

所有 6 个新增 SVA 模块均配套受控故障注入自检，确认合法激励 0 误报、每条故障注入真实触发对应的 `[SVA_*]` 断言并以非零状态退出：

```bash
cd rtl
bash tests/sva_fi/run.sh
```

## 示例命令

```bash
export PATH="$HOME/rv64spec/verilator_src/bin:$PATH"
cd rtl

# 构建全开验证版 core_tb（挂载全部 11 个 SVA 模块）
SOC_FM=1 SOC_SVA=1 SOC_XINIT_UNIQUE=1 CORE_OUT=$PWD/build/core_verif bash tb/core/build.sh

# 跑全量 82 程序门禁（开启严格 CSR/MMIO store 对拍）
SOC_TB_FM_STRICT=1 bash scripts/fm_gate.sh $PWD/build/core_verif/obj/core_tb $PWD/build/gate_verif

# 全片 SoC (chip_top) 开启全部 SVA（含 4 路 chip_top + L2<->L3 Full-AXI4 断言）
SOC_SVA=1 bash scripts/soc_gate.sh --skip-lint --skip-w128
```
