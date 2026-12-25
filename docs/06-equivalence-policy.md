# 06 正确性原则（现行 rv64gc 标准）

> 历史锁步/trace 回放体系已于 2026-11-04 退役（见 `legacy-reference` 标签）；`rv32` 已归档至 `rv32-legacy` 分支。本文件只保留当前 `main`（`rv64gc` + `Sv39`）的有效规则。

## 1. 现行正确性标准

1. **架构正确性 = 逐条提交与 `function-model` 一致**（核测试平台 `tb/core` 的 `core_tb`，`SOC_FM=1` 构建、`SOC_TB_FM=1` 运行）：
   - 默认模式比较每条提交的 PC、整数/浮点目的寄存器、RAM store 地址与数据、设备 load 计数；
   - **严格模式（`SOC_TB_FM_STRICT=1`）**额外比较 MMIO/跨字 store 数据以及每次提交周期边界的 `privilege` + 18 个架构 CSR（含 `fcsr`）；
   - `function-model` 本身通过 `Spike`（`--diff`）对拍验证（详见 `rtl/tools/fuzz/README.md` 与 `function-model/docs/SPIKE_DIFFTEST.md`）。
2. **周期数是性能与对齐指标**：
   - `scripts/ref_cycles.txt` 为当前默认配置下 `trace-model` 的参考周期（模型默认配置 = RTL 配置，无需任何环境变量）；
   - **合入 `main` 时**要求 `fm_gate.sh` 全部程序逐条对比 0 不一致、SVA 0 报错、且周期与 `ref_cycles.txt` 逐个相等。
3. **现行整机与合规门禁**：
   - **基础门禁**：`scripts/fm_gate.sh`（程序列表以 `scripts/ref_cycles.txt` 为准，支持 `SOC_SVA=1`、`SOC_XINIT_UNIQUE=1`、`SOC_TB_FM_STRICT=1`）；
   - **随机上电值检查（可用，是否列为合入门禁未定）**：`SOC_XINIT_UNIQUE=1`（可加 `CORE_VOPT=-DSYNTHESIS`）构建，运行时设 `SOC_TB_RAND_INIT=<种子>`，`fm_gate.sh` 结果和周期应与全零上电相同（2026-11-28 种子 7 / 11 / 12345 都是 77/77、0 周期差，见 `docs/modules/common.md`）；
   - **官方 ISA 合规**：`scripts/riscv_tests_gate.sh`（RV64 官方 `ui`/`um`/`ua`/`uf`/`ud`/`uc`/`uzba`/`uzbb`/`uzbc`/`uzbs`，跳过不支持的非对齐 `rv64ui-ma_data`）；
   - **随机压力（Fuzzer）**：`tools/fuzz/fuzz_run.py`（支持 `--tb` 对拍 RTL 与 `--spike-fm` 对拍 Spike，配合 `minimize.py` 自动缩减）；
   - **Linux 回归**：开发期跑 `scripts/linux_segments_cmp.sh`（26 窗并行对拍 + PT/UP 指纹），合入前跑 `scripts/linux_gate.sh`（从复位全程到 `rv64 login:`）。
4. **模块级测试与形式等价**：
   - 算术/原语单元保留独立对拍：`scripts/mul_check.sh`、`scripts/div_check.sh`、`scripts/fp_synth_check.sh`、`tests/common_prims/run.sh`；
   - 改写过的组合模块的新旧对拍：`tests/isu_iq_select/run.sh`（`isu_iq_select` 对改前版本逐拍比较）、`tests/ren_elim_sel/run.sh`（`ren_elim_sel` 对 C++ 参考模型随机比较）；FP 相关：`tests/fp_chain`、`tests/fp_decode`、`tests/fp_dpi`、`tests/fp_gate` 下的 `run.sh`；
   - 组合逻辑降深度改写与双路径结构模块统一纳入一键形式等价流水线 `scripts/cec_check.sh`（100% 穷举输入状态数学证明，见第 4 节）。

## 2. 已知可解释的周期微差规律

- **错路取指读到被修改数据区**：`trace-model` 读功能内存最新值，RTL 经 LLC/DDR 读未同步旧值，可能产生 1~2 拍周期差（不属硬件 bug）。
- **变延迟 Early-out DIV 错路操作数**：wrong-path 上模型无真实脏操作数（固定 2 拍），RTL 用寄存器堆脏值算 `clz`（2..17 拍），极少数错路 DIV 可能在写回仲裁差 1 拍。

## 3. 定位分歧工具

- `scripts/align_check.sh <prog.bin> [core_tb] [trace-model]`：对比每区间 PMU 一级事件与 BPU `PT`/`UP` 指纹（`DRILL=1` 自动下钻窗口）；
- `scripts/first_diff.sh`：定位第一处提交 PC/周期分歧；
- `SOC_TB_VCD=<起>:<止>:<文件>` + `scripts/vcd_query.py`：按需抓局部波形。

## 4. 形式组合等价验证（Yosys + slang + Bitwuzla / ABC，`scripts/cec_check.sh`）

针对高风险项 `V-6`（双实现综合/仿真差异与 Wave 1–7 激进降深度组合改写的 100% 穷举数学证明），项目维护一键并行形式等价流水线 `scripts/cec_check.sh` 与 23 个 Miter 证明测试台（`tests/cec/cec_*.sv`）。全链路基于免费开源工具栈（`yosys` + `slang.so` + `bitwuzla` + `yosys-abc`），**零商用 License 依赖**（当前计算集群无 Synopsys `Formality` 授权）。

### 4.1 证明方法与防假阳性铁律

1. **统一综合前端与 ROM 展开**：`read_slang --std 1800-2017 --unroll-limit=100000` 解析完整 SystemVerilog；统一执行 `proc -norom; flatten; opt_expr; opt_clean; memory_map; opt -fast`（禁用 `proc_rom` 避免 `$mem_v2` 查找表在组合 SMT2 中丢失内容约束）；流水线模块的组合段采用 `dffunmap; delete t:$dff; setundef -undriven -expose` 将所有内部寄存器 Q 转为无约束自由符号输入；`setundef -zero` 对齐 Verilator `--x-assign 0` 语义，**严禁使用 `miter -equiv -ignore_gold_x`**。
2. **双引擎按结构分工**：
   - `smt`（Yosys `write_smt2 -wires` + Bitwuzla）：适合宽位算术（64×64 Booth/Wallace/Kogge-Stone、164-bit FMA CPA/LZA、SRT-4 除法器、ALU、ROB/REN 组合与 1-step 归纳等价）；
   - `abc` / `abc_bdd`（Yosys `write_aiger -zinit` + ABC `iprove` / BDD `collapse; sat`）：适合大扇入位级选择树（`front_head_fix`、`lp_cam`、`lp_out`、`lp_wb`、`prf_bank_arb`、`bpu_hist_vec`）及 64 位对称计数电路（`ttg_popcount_64` BDD 2s 闭环）。
3. **强制反空真性校验（Anti-Vacuity）**：所有 33 项证明用例必须先由 Bitwuzla 证实前置不变量 `assume_ok` 为 **`SAT`**（绝非空真），再证实差异指示信号 `trigger` 为 **`UNSAT`**（100% 输入空间无任何反例）。
4. **强制 1-bit 故障注入自检（`--fi`）**：在隔离临时副本对 10 个核心生产 RTL 注入可控 1-bit 缺陷（绝不修改生产 `rtl/`），要求 **10/10 全部报出显式 SAT 反例**（100% 捕获率），排除测试台恒 0 退化。

### 4.2 全仓 `` `ifdef SYNTHESIS `` 审计与 Group 1 证明（17 项用例，9 个核心模块）

当前全仓 `rtl/` 中原 `ttg_first_set`、`ttg_onehot_mux`、`ttg_onehot_to_idx`、`ttg_popcount`、`ttg_pick_k`、`front_head_fix`、`bpu_hist_vec`、`div_core` 均已统一为单一结构实现；保留 `STRUCT` 双实现路径的 RTL 仅剩 **`mul_core`** 与 **`fp_fma_core`**，现已**全部通过组合引理完成 100% 数学形式证明**（原认为超出开源工具能力的 64 位乘法器、FMA 与 SRT-4 除法器均已闭环）：

| 用例 / 模块 | 参数与范围 | 引擎 | 证明内容与不变量 |
| --- | --- | --- | --- |
| `ttg_first_set_{4,16,64}` | `N = 4 / 16 / 64` | `smt` | 二分前缀树 vs 行为级最低位扫描（全 $2^N$ 输入） |
| `ttg_onehot_mux_{16,64}x64` | `16×64`, `64×64` | `smt` | 并行或树 vs 顺序选择（`$onehot0(sel)`，含全 0 输出 0） |
| `ttg_onehot_to_idx_64` | `N = 64` | `smt` | 掩码或编码 vs 顺序索引查找（`$onehot0(oh)`） |
| `ttg_popcount_{8,16,24,64}` | `N = 8 / 16 / 24 / 64` | `smt` / `abc_bdd` | 覆盖全部 4 条 `NPASS` Wallace 压缩分支（全仓最大实例宽度 `N=64`，无 `N=128`） |
| `ttg_pick_k_{24_4,64_8}` | `24/4`, `64/8` | `smt` | 4-bit 块前缀并行择 $K$ vs 顺序择 $K$（`oh`/`v`/`any` 全输出） |
| `bpu_hist_vec` | `MAX_SYM = 1`（`bpu_spec` 生产配置） | `abc` | 循环历史与 3 组 `ex_fh` 折叠历史更新（约束 `sym_n ≤ 1` 及 `ex_fh[1..2]` 高位零填充不变量） |
| `mul_core_struct` | 实机 `mul_core(STRUCT=1)` vs `STRUCT=0` | `smt` | 5 引理传递闭环：通用 128b 3:2 CSA 守恒 + 33 组 Radix-4 Booth 望远镜恒等式 + S0/S1 Wallace 全三元组 + 8×16b KS Carry-Select CPA |
| `fp_fma_booth_csa` | 实机 `fp_fma_core(STRUCT=1)` S1 | `smt` | 27 组 Booth 精确 112b 有符号恒等式 + $(2^{53}-1)^2+K < 2^{108}$ 无溢出 + 4 级 28→6 Wallace 零 bit-107 进位丢失 |
| `fp_fma_cpa_lza` | 实机 `fp_fma_core(STRUCT=1)` S2–S4 | `smt` | S2 Wallace(6→2)+4:2 CSA 折叠 `NEG_K2`/`c_ext` + S3 164-bit 双输出 KS CPA + S3/S4 Schmookler-Nowka LZA 精确归一化定理 |
| `div_core_arith` | 实机 `div_core` 关键算术与 QDS | `smt` | `ks_neg_w`、`ks_add_rw`、并行 `clz64(~x)` 2 的幂次修正、SRT-4 进位保存递推与 70-bit Robertson 图冗余不变量 |

其余非 CEC 范畴的 `` `ifdef SYNTHESIS `` 块（均不产生功能分歧）：
- `fp_core` / `fp_pipe_unit` / `fp_div_unit`：默认 `SYNTH_FPU=1` 即真实 RTL；`FAST_DPI_FPU` 为 C SoftFloat DPI 非 RTL，由 `scripts/fp_synth_check.sh` 与 `fm_gate` 覆盖；
- `core_top` / `core_tile`：仅观测/调试探针端口；`soc_axi_checker`：验证期 AXI 协议检查器；`ttg_sram_*` / `l3_data_sram`：`SYNTH_SMIC12_SRAM` 宏包装。

### 4.3 Wave 1–7 关键组合改写形式证明（Group 2，16 项用例，覆盖 17 个生产模块）

| 用例 / 模块 | 对标参考（Golden） | 引擎 | 证明要点 |
| --- | --- | --- | --- |
| `front_head_fix` | `tests/w7d_headfix_eq/ref/front_head_fix_ref.sv` | `abc` | Wave 7 W7-D 22-bit 2MiB 进位分离 + 块内 `predecode_lane`（`$onehot0(pre_last_oh)`） |
| `predecode_checker` | `tests/w7d_headfix_eq/ref/predecode_checker_ref.sv` | `smt` | Wave 7 W7-D 取指块首错检测与恢复目标计算 |
| `lp_cam` | `tests/w7b_lsu_cam_eq/ref/ref_lp_cam.sv` | `abc` | Wave 7 W7-B 64 项两级二叉树前递/冲突 CAM 与 `spec_ok` 合并 |
| `lp_out` | `tests/w7b_lsu_cam_eq/ref/ref_lp_out.sv` | `abc` | Wave 7 W7-B 8×8 温度计一元码 64→6 择优器 |
| `lp_l2` | `tests/w7b_lsu_cam_eq/ref/ref_lp_l2.sv` | `smt` | Wave 7 W7-B 4 端口 L2a+L2b 1-step 归纳等价（F6 `voff==paddr[11:0]`、`tlb != 2'd3`） |
| `lp_wb_sta_picker` | 行为级 128→3 全局序选择参考 | `abc` | Wave 6A 实机 `lp_wb` 16×8 一元码 KS 前缀 STA 选择器 + 64b `vaddr`/ROB 数据通路与严格独热互斥 |
| `lp_ldq_unary_picker` | `lp_pickn` 黄金参考 | `smt` | Wave 7 W7-B2 实机 `lp_ldq` 3×8 一元码 24→4 发射选择器 |
| `prf_bank_arb` | 顺序端口分体仲裁黄金参考 | `abc` | Wave 4E/7C 实机 19R 4B×4R 拆分前缀仲裁（同测 `PRE_DEC=0` 与 `PRE_DEC=1`） |
| `isu_iq_select_{ld0,sta,std,int0}` | `tests/isu_iq_select/isu_iq_select_ref.sv` | `smt` | Wave 1/4 全部 4 种结构模式（20/24/24/32 项），零假设满射 5-bit 秩全序编码 |
| `alu` | RV64I+\*W+Zba/Zbb/Zbs/Zicond 行为参考 | `smt` | 58 操作码 + 64-bit KS 加法器 + `alu_shift` 漏斗移位 + `alu_bitcnt` + 输出多路严格独热互斥 |
| `fp_i2f_core` | 单级精确规格参考 | `smt` | 实机 2 级 `ks_neg64` + 粗粒度 `byte_nz` + `clz8` 整数转浮点前导零与归一化 |
| `rob_w7e_comb` | 顺序行为与 3-bit 状态归纳规格 | `smt` | Wave 7 W7-E `rob_trap_ctrl` + 实机 `rob_entry` 3-bit 镜像 1-step 归纳 + `rob_core` `enq_rot`/`bank_we`/`m_fire_oh`/`br_wrap` |
| `ren_comb` | 顺序指针/旁路/停顿行为规格 | `smt` | `ren_elim_sel` 倍增跳指针 + `ren_dep_check` 二级旁路 + `ren_handshake` 单调前缀停顿 + `ren_last_write` |

### 4.4 使用方法与集群约束

在空闲 `eda-*` 计算节点执行（禁止在 `login-node` / `dev-host` 跑重求解）：

```bash
# 全量运行：33 项形式证明 + 10 项 1-bit 故障注入自检（并行 16 路，约 4 分钟）
bash scripts/cec_check.sh --all --jobs 16

# 仅跑 Group 1 / Group 2 / 故障注入 / 指定用例 / 查看清单
bash scripts/cec_check.sh --group g1 --jobs 16
bash scripts/cec_check.sh --group g2 --jobs 16
bash scripts/cec_check.sh --fi --jobs 10
bash scripts/cec_check.sh --case alu,mul_core_struct --jobs 2
bash scripts/cec_check.sh --list
```
