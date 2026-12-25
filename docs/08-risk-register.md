# 08 风险登记簿（现行有效风险）

> 本文件只记录当前 `main`（`rv64gc` + `Sv39`）**仍未关闭**的验证缺口、设计限制与技术债。已关闭项和历史变更（rv32、旧锁步/变异体系等）保留在 git 历史中；要执行的动作记在 [../../docs/TODO.md](../../docs/TODO.md)。

## 1. 验证与覆盖风险

| # | 内容 | 等级 | 状态 / 缓解 |
|---|---|---|---|
| V-1 | **RTL vs `trace-model` 在高分支误预测 SPEC06 点上存在少量对称周期微差异**：全量 386/386 SPEC06 INT（10M warmup + 10M ROI，~77.2 亿条指令）RTL 逐条 FM 比对已 **0 fail / 0 FM diff 全通**，12 项基准 geomean **`+0.00%`**，其中 **266/386（68.9%）实现 0-cycle 完全对齐**（`hmmer`/`libquantum`/`h264ref`/`astar` 100% 0-cycle）；但剩余 120 点（集中于 `458.sjeng` 0/27、`471.omnetpp` 1/25、`483.xalancbmk` 25/34 等高分支误预测/间接跳转负载）存在对称 `±` 周期微差（最大单点 `2.65%`） | 低 | 架构正确性已全量闭环；剩余周期微差登记在 TODO，待抽 1 个 `458.sjeng` 点定位首个分歧周期 |
| V-2 | **AMO 写回数据未进 `fm_check.h` store 对比**：`SOC_TB_FM_STRICT=1` 已覆盖 RAM/MMIO store 与 18 架构 CSR，但 `0x2f` AMO 写回结果仍依赖后续 load 间接校验 | 中 | 登记在 TODO |
| V-3 | **中断与页错为被动跟随**：`fm_check.h` 按 RTL 触发的 `mcause`/`force_pf` 同步 FM，RTL 若漏报中断/页错可能逃逸 | 中 | 由定向测试（`irq_flush_race`、`sv39_edge`、`sv39_priv_itlb`）与 Fuzzer 覆盖 |
| V-4 | **LR/SC 遇异步中断的保留位分歧（原 R-7）** | 已关闭 | 2026-12-21 ISA 合规包 C 已三仓同步修复：`lsu_lrsc` 接入晚一拍 `rob_bcast_flush`/`rob_bcast_exception`（异常/中断无条件清保留、推测 `LR` 遇任何冲刷清保留），`function-model` `exception()`（`MTrap \|\| STrap`）同步清 `reserve_valid`（保留 `mret` 检查点恢复路径），新增 `D23` 进 `fm_gate` |
| V-5 | **长程与极罕见覆盖死角（已大幅收敛）**：① BPU TAGE `reset_cnt[23]` 需数百万次更新（短测试未触发）。其余原记死角已全面闭环：2026-12-25 补齐 11 份 SVA 堡垒（164 断言 / 64 覆盖点，26 窗 Linux `SOC_SVA=1` `1.132 亿` 指令与 `chip_top` `soc_gate` 零违例），集群全量 85/85 `SOC_COV=all`（82 `fm_gate` + 3 个定向测试）实测行覆盖 `93.92%`（4,760/5,068）、分支 `90.27%`（9,408/10,422）、翻转 `74.91%`（1,236,259/1,650,242）、SVA 用户覆盖 `96.00%`（24/25）；`lp_ldq_ent.sv:186` `L2_WBP` 0→156 命中（`lp_l2.sv` 行/分支均达 `100.00%`）；`dcache_resp.sv` `fwd_ld` 3,883 命中，`fwd_ld_full` 经结构证明不可达（`dcache_mshr.sv:217,560` + `dcache_s2_ld.sv:131`），`fwd_st`/`fwd_st_full` 已由 `g_chk_st_fr` SVA 排除 | 低 | 11 份 SVA + 26 窗 Linux `SOC_SVA=1` + 集群 `SOC_COV=all` + `V-5` 定向 + RVFI 8 路观测口 + ACT 3 方合规门禁 + 500 种子 `priv_adversarial` 异步中断 Fuzzer 已全面闭环；仅剩 TAGE 长程计数器 |
| V-6 | **形式化验证（CEC / FPV）尚未接入** | 已关闭 | 2026-12-25 合入零商业许可 `scripts/cec_check.sh`（Yosys + `slang.so` + Bitwuzla/ABC，**33/33 穷举等价 + 10/10 故障注入**覆盖全核 `` `ifdef SYNTHESIS `` 与 Wave 1–7.5 组合重写）及 Tier-F1 直跑生产 RTL 的 `tests/formal_pilot/sby/run_sby_suite.sh`（**11/11 无界 k-归纳** + 60/60 SMT）；检出的 `LR; SW; SC` 同核存储清保留差异已在批次 2 对齐 `Spike == FM == TM == RTL` |
| V-7 | **门级后仿（GLS）与 RTL-vs-Gate LEC 未做**：已跑 28nm 历史工艺 DC 综合，但尚未对综合网表做门级仿真与形式等价 | 中 | 待整核 DC 综合收敛后补齐 |

## 2. 架构功能与硬件限制

| # | 内容 | 等级 | 说明 |
|---|---|---|---|
| A-1 | **不支持非对齐访存**：普通 load/store 非对齐未按 RISC-V 规范上报 cause 4/6 异常，也未硬件支持 `Zicclsm`（`riscv_tests_gate.sh` 默认跳过 `rv64ui-ma_data`） | 中 | 待决定走异常上报或队头慢路径硬件支持 |
| A-2 | **物理地址限 32 位（4 GiB）**：`ptw_walk` 与 `trace-model`/`function-model` 统一对 `PA >= 4 GiB`（`pte[53:30] != 0`）上报 Page Fault（不再静默截断），暂不支持标准 Sv39 56-bit PA | 低 | 当前平台内存 ≤ 2 GiB，暂不影响 |
| A-3 | **CSR 与特权级精简**：实现 28 个 CSR 表项（含必选 `mvendorid`/`marchid`/`mimpid`/`mconfigptr`），缺 `mcycle`/`minstret`/PMU CSR 接入、PMP、Access Fault（cause 1/5/7）、Debug Module；`csr_trap_class.sv` 保留少量历史异常优先级简化 | 低 | 跑通当前 OpenSBI + Linux 5.15，流片前需补齐 |
| A-4 | **LLC 局部路径未充分压力覆盖（已补定向闭环）**：2026-12-25 新增 `programs/directed/l3_bypass_wr.S` 覆盖 4 slice × 高低 32B 拍旁路写/读（`l3_slice.sv` `L3_OP_BYPASS_WR` 32 命中、高 32B 拍 `L547` 16 命中、`L3_OP_BYPASS_RD` 707 命中，`l3_slice.sv` 翻转覆盖由 `70.43%` 升至 `80.18%`），`tests/l3_wave2_eq`（2500 ops 仿真及 `-DSYNTHESIS`）全通；`stall_lookup_on_table_busy` 仍主要靠断言与单模块随机台守护 | 低 | 旁路写/高半行拍与脏 RMW 已由定向测试及 `l3_wave2_eq` 实测覆盖 |
| A-5 | **`core_tile_mem.sv:282` 外设 AXI 旁路读数据未寄存（新发现 RTL 缺陷）**：`pa_rd_resp_valid` 取自 `u_adapt`（`axi_cpu_port_adapter` 通道 1）晚 1 拍寄存输出 `ad_resp_valid[1]`，但 `pa_rd_resp_data` 直接连未寄存的 `ax_rd_resp_data[3][31:0]`；`peripheral_axi_ctl` 保持 `pa_rd_resp_ready=1`，导致 `u_l2` 在 T 拍弹空 `ext_r_q` 并在 T+1 拍驱动 `512'd0`，所有走 L3 旁路的非本地 MMIO 读（`EXT_MMIO_EN=0`，如 `0x1001_0000`）采样值恒为 `32'd0`（对照通道 0 ICache 已用 `ic_resp_data_q` 锁存） | 中 | 2026-12-25 由 `l3_bypass_wr.S` 检出；需单列 RTL 修复 PR 为 `pa_rd_resp_data` 补齐与 `ad_resp_valid[1]` 对齐的 1 拍锁存（`ic_resp_data_q` 同型）并补读回自检 |

## 3. 代码卫生与基础设施债

| # | 内容 | 等级 |
|---|---|---|
| D-2 | `tests/pmu/pmu_tb.cpp` 落后于 PMU 事件表（`NUM_EV = 52`，`rtl/pmu/pmu_ev_pkg.sv` 的 `PMU_NUM_EV = 66`） | 低 |
| D-3 | 缺少自动化 CI 流水线（门禁全靠手工触发） | 低 |

## 4. 最近审计记录

- **2026-11-25**：清理历史 rv32/旧锁步过期条目；闭环原 V-6（`SOC_XINIT_UNIQUE=1` + `SOC_SVA=1` 69/69 PASS）、大幅收敛原 V-12（`SOC_TB_FM_STRICT=1` 覆盖 MMIO store 与 18 架构 CSR）、查明原 R-7 根因（LR/SC 推测 `sc_clr` + 异步中断）、接入 152 官方 `riscv-tests`（检出并修复 `isu_fp_gate` 跨类写回 Bug）+ 8 定向短测试（行覆盖 `96.44%`，DDR 写回 AW/W/B 0→92）+ RV64GC Fuzzer（RTL 100/100 + Spike 500/500 PASS）。
- **2026-11-26**：完成全量 **386/386 SPEC06 INT（10M+10M + 逐条 FM 比对，~77.2 亿条指令）** 8 线程 RTL 验证（**0 fail、0 FM diff、12 项基准 geomean `+0.00%`、266/386 点 0-cycle 精确一致**）；全量验证期间实测检出并修复 4 项真实缺陷：① LSU `lp_core.sv`/`lp_ldq.sv` 补齐 per-port `epoch` 过滤防陈旧 DCache 响应搭便车；② ISU `Isu.cpp`/`isu_pkg.sv`/`isu_fp_gate.sv` 修复 `FDIV`/`FSQRT` FPWB 预留提前 1 拍溢出；③ `fp_dpi.cpp` 加 `std::mutex` 消除 `--threads 8` SoftFloat 舍入竞态；④ `trace-model` `PerfCount::perf_reset()` 补齐 `cycle_base = 0`（修复 `--restore-stub` 重复扣减 ~25k 周期导致的 +0.78% 虚高）。原 V-1 降级为低风险（仅剩高分支负载 120 点对称 `±` 周期微差）。
- **2026-11-28**（`rtl/fe-2ahead`）：① 查出并修复 SRAM 上电值依赖（73761fa）：原来 SRAM 包装在仿真里靠 `initial` 给 `INIT_VAL`，综合后上电是随机值（如 LLC 的 valid / dirty / 替换表会假命中、写回垃圾）；现在 `ttg_sram_1rw` / `ttg_sram_1r1w` 复位期间逐地址写 `INIT_VAL`，`ttg_rst_sweep` 把整核复位延长 `SRAM_SWEEP_CYCLES`（4100）拍，`SOC_TB_RAND_INIT` 随机上电下 `fm_gate.sh` 77/77、0 周期差。② 整核 Verilator `UNOPTFLAT` 清零，`scripts/` 里的 `-Wno-UNOPTFLAT` 全部删除（5e5d40f），原 D-1（`axi_subsys` 跳过 Verilator lint）关闭，`lint.sh` 现在照常 lint `axi_subsys`。③ `make cfg` 重新生成的 `ttg_cfg_pkg.sv` 与入库文件逐字节相同，原 D-2 的配置同步部分关闭。
- **2026-12-25**（`rtl/rvfi-act-fuzz`，验证基础设施四支柱升级，默认/综合严格 0 影响）：① `core_top` 新增 `` `ifdef RVFI `` 8 路标准退休观测接口（`back_rvfi.sv`，零综合影响），`-DRVFI` 与默认 `lint`（含 `-DSYNTHESIS`）均 0 告警，默认 `fm_gate` 82/82 PASS（0 周期差），`tests/rvfi_smoke/run.sh` 13/13 PASS（308,005 条指令、252 次陷入、114 次异步中断、146,630 次访存、0 协议错）；② 新增 `scripts/act_gate.sh` 统一三方合规门禁（FM ↔ Native Spike 1.1.1-dev ↔ RTL，内嵌 Sv39 DTB），12 个官方 `riscv-tests` 套件 **164/164 PASS、0 FAIL、13 项明文平台豁免**；③ `tools/fuzz/` 新增 `priv_adversarial` 特权/异步中断对抗模式，集群 **500/500 种子 PASS**（1,848,575 提交、9,031,429 周期，`SOC_FM=1 SOC_SVA=1 SOC_TB_FM_STRICT=1` 零错）；④ 新增 3 个 V-5 定向程序（`lsu_l2_wbp_pf`、`dcache_fwd_ld`、`l3_bypass_wr`），集群完成全量 85/85 `SOC_COV=all` 覆盖率报告（行 `93.92%`、分支 `90.27%`、翻转 `74.91%`、SVA 用户覆盖 `96.00%`），击中全部可达死角（`L2_WBP=156`、`fwd_ld=3,883`、`L3_OP_BYPASS_WR=32`），结构证明 `fwd_ld_full` 不可达，并检出 `core_tile_mem.sv:282` 真实 RTL 缺陷（记为 A-5）。
