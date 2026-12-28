---
module: idu
area: backend
rtl: rtl/backend/idu
model: trace-model back-end/Idu.cpp、back-end/include/Idu.h（调度单元 `back.idu`，类 `Idu`，阶段 `comb_decode`、`comb_fire`）
status: 整核周期与模型逐个相等（Wave 7.5 `W7.5-C`：`fm_gate.sh` 82/82 0-cycle diff，`lint` 0 告警，`w75c_ftq_ibuf_eq` 8/8 [含 4,096 穷举 `ftq_in_window` + 10k 随机 IDU + 200k 耦合对拍 + FI]）
depth: **12nm 商用工艺 9T Tier-2c DC (`compile_ultra`, `clk=0.667 ns`, 4C, `ULVT=0`, `CHAR_TCL_MISSES=0`, DRC `0/0`, Hold `0`)**：同口径 A/B `759cfba` WNS `-0.567 ns` / CPL `0.28 ns` / TNS `-397.35 ns` / `810.88 µm²` → **`W7.5-C` WNS `-0.444 ns` (`+123 ps`) / CPL `0.17 ns` (`-110 ps`) / TNS `-389.62 ns` / `871.38 µm²`**；见第 6 节
---

# idu 设计文档

> **2026-12-26 `rtl/zfa-zihpm`（`Zfa` + `Zfhmin` + `Zihpm` + `Sscofpmf` 译码扩展，零 CMO）**：
> - `csr_known` 扩展范围识别覆盖 `mhpmevent3..31`（`0x323..0x33F`）、`mhpmcounter3..31`（`0xB03..0xB1F`）、`hpmcounter3..31`（`0xC03..0xC1F`）与 `scountovf`（`0xDA0`），用区间比较取代逐项列举以保持零深度膨胀；保持 `MISC-MEM funct3=2` 非法。

## 1. 职责

译码单元（IDU）：把指令缓冲（`ftq_ibuf` 的 `ibuf`）发来的最老 8 条指令译成 uop 字段，交给重命名。它是纯组合的 8 路译码器，没有时钟和状态：

1. 译码：每个 lane 把一个 32 位指令字译成类型、源 / 目的寄存器号、立即数、功能码、是否非法等（`dec2ren_uop`）；取指缺页的指令变成一条带缺页标志的 NOP（`diag_val` 里放指令字）；
2. FTQ 窗口限制：一组里第 i 条（i ≥ 1）的 `ftq_idx` 与第 0 条的差必须小于 8（`ftq_ibuf_pkg::ftq_in_window`），否则从这条起截断——后面分派读 FTQ 用的是以 `ftq_idx[0]` 为起点的 8 bank 窗口（[ftq_ibuf.md](ftq_ibuf.md) 5.3）；
3. 握手：`idu_consume_fire[i] = lane_valid[i] & ren2dec_ready & !rob_bcast_flush & !dec_bcast_mispred`，指令缓冲据此弹出。

分支结果的寄存和广播不在 IDU：误预测由 `back_top` 的 `back_br_redirect` 寄存，只把 1 位 `dec_bcast_mispred` 送进来做握手门控。后端用 9 位 `rob_ptr` 循环年龄冲刷，IDU 不分配分支标签、不维护分支掩码。

模型对应：调度单元 `back.idu`（`Idu::comb_decode`、`Idu::comb_fire`）。

## 2. 配置（`ttg_cfg_pkg`，现行默认）

| 项 | 值 | 常量 |
| --- | --- | --- |
| lane 数 | 8 | `DECODE_WIDTH` |
| 指令字宽度 | 32（压缩指令在前端 `front_head_fix` 里已展开） | `ib_entry_t.inst` |
| FTQ 窗口 | 一组内 `ftq_idx` 差 < 8 | `ftq_ibuf_pkg::FTQ_PC_BANKS = 8`（`ftq_pc` 的 bank 数），判定函数 `ftq_in_window`（与 `rob_core` 共用） |
| 译码类别 | 44 类（含"非法"） | `idu_ctrl_decode` 的 `NCLS = 44`（新增 `CLS_FP_FLI` 支持 `Zfa` 无源寄存器浮点常量加载 `fli.{s,d}`） |
| 常量表 ROM 行宽 | 21 位 | `ROMW` |
| F/D | 总是开 | 无开关 |
| 已知 CSR | 基础 39 个 + `Zihpm`/`Sscofpmf` 区间译码 | `NUM_KNOWN_CSR = 39`（原 28 个 + 11 个轻量扩展）叠加区间译码覆盖 `mhpmevent3..31`（`0x323..0x33F`）、`mhpmcounter3..31`（`0xB03..0xB1F`）、`hpmcounter3..31`（`0xC03..0xC1F`）与 `scountovf`（`0xDA0`）；其余未知 CSR 访问译成 NOP 并标为非法指令（`CLS_CSR_NOP`，`csr_illegal` 恒为 1） |

## 3. 接口

| 方向 | 信号 | 含义 |
| --- | --- | --- |
| 入 | `ibuf2idu_valid[8]`、`ibuf2idu_entry[8]`（`ftq_ibuf_pkg::ib_entry_t`：`inst`、`page_fault_inst`、`pf_inst_hi`、`ftq_idx`、`ftq_offset`、`ftq_is_last`） | 指令缓冲发来的最老 8 条 |
| 入 | `ren2dec_ready` | 重命名可以接收这一组 |
| 入 | `rob_bcast_flush` | 全局冲刷 |
| 入 | `dec_bcast_mispred` | 寄存后的误预测（`back_top` 的 `back_br_redirect`） |
| 出 | `dec2ren_valid[8]`、`dec2ren_uop[8]`（`ren_pkg::ren_inst_t`） | 译码结果 |
| 出 | `idu_consume_fire[8]` | 本拍消耗了哪些 lane |

没有 `clk` / `rst_n`。没有输出 `is_rvc` 和 `mdp`：分派前再向 FTQ 读（见 dispatch.md、[ftq_ibuf.md](ftq_ibuf.md)）。

## 4. 结构

```
 ibuf2idu[8] ─► FTQ 窗口截断（lane_valid）─► idu_decoder × 8（idu_ctrl_decode: 类别一热 + ROM；idu_imm_gen: 立即数）─► dec2ren[8]
                consume_fire[i] = lane_valid[i] & ren2dec_ready & !rob_bcast_flush & !dec_bcast_mispred
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `idu.sv` | 127 | 顶层：拆分 3b+3b 并行 FTQ 窗口截断（共享 `base_hi+1` + 显式 3 级平衡前缀与树）、8 路译码器、`consume_fire` |
| `idu_decoder.sv` | 115 | 一个 lane：包装控制字和立即数，取指缺页时变 NOP；直接由原始 `entry_inst` 并行译出 `c_mv_canon`（脱离 44 路 `u_rom_mux`），并删除 `uop_imm` 上恒冗余的 `~c_mv_canon` 门控 |
| `idu_ctrl_decode.sv` | 355 | 控制字：44 个互斥类别（一热）+ 瘦身 10 位常量表 ROM（仅覆盖非非法/非 CSR_NOP 类别），`imm_sel`/`rom_src1_zero`/`rom_func3_zero`/`rom_src2_is_imm` 直接由对应类别生成（脱离 44 路 `u_rom_mux` 与 `CLS_ILLEGAL`） |
| `idu_imm_gen.sv` | 35 | 各种格式的立即数一热选择 |

状态：无。

## 5. 一拍内的数据流

### 5.1 译码（只读指令缓冲的输出）

每个 lane：先看 `page_fault_inst`；有缺页则类型为 NOP，所有使能为 0，`diag_val = 指令字`，`page_fault_inst = 1`；否则按 `idu_ctrl_decode` 译码。几个规则（模型 `Idu::decode` 末尾）：

- 目的寄存器号是 x0（且不是浮点）则 `dest_en = 0`；f0 是真寄存器；
- `AMO.RMW`（非 LR/SC）不再改写 `rd == x0` 为伪寄存器 `areg=32`（`AREG_IDX_WIDTH = 5`、`RAT_NUM = 32`），`rd == x0` 直接置 `dest_en = 0`、`dest_areg = 5'd0`（由 LSU `lp_amo` 在读改写后自动跳过 PRF 写回）；
- `func7` 取指令字 [31:25]，`csr_idx` 取 [31:20]；
- `src3` 只在 FP 融合乘加有，`src3_en` 同时表示"第三个源是浮点"；
- rv64：OP-IMM-32、OP-32 类的 `is_word = 1`；其中 `OP-32` 严格校验 RV64IM + Zba/Zbb 合法编码（`op32_alu_ok` 与 `MUL` 要求 `funct3 == 0`），非法编码落入 `CLS_ILLEGAL`（避免错误路径上被当作合法 ALU 改写目的寄存器）；
- `c.mv` 规范化（EXP-052）：`idu_decoder` 将 `add rd, x0, rs2`（含前端 `rvc_expand` 展开的全部 16-bit `c.mv rd, rs2`）规范化为语义等价的 `addi rd, rs2, 0`（`src1_areg = rs2, src2_en = 0, src2_is_imm = 1, imm = 0`），使后端 `ren` 的移动消除统一覆盖 RV64GC 压缩移动指令。

### 5.2 窗口截断与握手

`raw_ok[0] = 1`；`raw_ok[i]`（i = 1..7）采用拆分高低位并行比较（Wave 7.5 `W7.5-C`）：共享计算一次 `base_hi_p1 = ftq_idx[0][5:3] + 3'd1`，各 lane 并行做 3 位高域相等比较（`hi_i == base_hi` 与 `hi_i == base_hi_p1`）与 3 位低域大小比较（`lo_i < base_lo`），以 1 级 MUX2 得与 `ftq_in_window(ftq_idx[i], ftq_idx[0])` 逐位等价的 `win_ok[i]`，经显式 3 级平衡前缀与树（`O(log 8)`）生成 `lane_valid[i] = valid[i] & raw_ok[0..i]`。`dec2ren_valid = lane_valid`；`consume_fire` 见第 1 节。冲刷或误预测那一拍什么都不消耗。

## 6. 关键路径与深度

| 日期 | 口径 | 结果 |
| --- | --- | --- |
| **2026-12-25** | **Wave 7.5 `W7.5-C` 12nm 商用工艺 Tier-2c DC（4C 标准 `compile_ultra`, `0.667 ns`, `ULVT=0`, `CHAR_TCL_MISSES=0`）** | 同口径 A/B vs `759cfba`：WNS **`-0.567 → -0.444 ns`（`+123 ps`）**，CPL **`0.28 → 0.17 ns`（`-110 ps`）**，TNS **`-397.35 → -389.62 ns`**，Area `810.88 → 871.38 µm²`，DRC **`0/0`**，Hold **`0`** |
| 2026-11-25 | Yosys 门代理（`SYNTH_ABC="strash;balance;map"`），删除分支标签之后 | 19 层 / 6,595 单元 |
| 2026-11-25 | 28nm 历史工艺 DC（worst-case 角，0.50 ns） | 14 级 / 0.37 ns（2.70 GHz）/ WNS 0.00 ns / 1,994.2 µm² |
| 2026-11-21 | Yosys 门代理，EXP-052 之后 | 66 层 / 31,607 单元 |
| 2026-11-18 | Yosys 门代理（`scripts/synth_depth.sh`） | 67 层（当时最长路径在分支标签状态里，已删除） |

从代码读出、未综合验证：最长链是指令字 → 操作码 / funct 比较 → 40 个类别一热 → ROM 一热选择 → `uop_*` 字段；FTQ 窗口截断是 8 个 6 位减法加前缀与，与译码并行。

## 7. 与模型的差异和取舍

- 模型里有、RTL 没有复刻的：`dbg`（pc、指令字、`inst_idx`）、`tma.*`、PMU、`uop_id`；
- 译码本身：模型用共享的软件译码器 `decode_inst`（`bridge/include/InstDecode.h`），RTL 是手写的类别一热 + ROM；两者一致靠 `fm_gate` 的逐条比较（含 Linux 启动）和 `tests/fp_decode`（只覆盖 F/D 类别）；
- 译码结果对无效 lane 没有意义（RTL 对无效 lane 也照常译码，下游只在 `valid` 时读）。

已发现、未改动：`idu.sv`、`idu_*` 文件头注释里的"reference model commit 2f31e8d"已过时。

## 8. 验证

- **门禁**：`eda_run_gate.sh`（`doc_lint=0`、`lint=0` 全 42 目录 + `lint_chip` + `lint_soc`、`fm_gate` **82/82 PASS, FAIL 0, 0 cycle diffs**，每条提交对比函数模型）。
- **FTQ 窗口等价与故障注入**：`tests/w75c_ftq_ibuf_eq/run.sh 200000`（Part A 穷举 4,096 组 `(base, idx)` 对比 `ftq_in_window` + 10k 随机独立 `idu` + Part B 200k sim / 200k `-DSYNTHESIS` 耦合 `ftq_ibuf`+`idu` 对拍 + FI #3 破坏 `base_hi_p1` 必失败，**8/8 PASS**）。
- **F/D 译码单测**：`tests/fp_decode/run.sh <工作目录>`：FP=1 配置下单独 verilate `idu_ctrl_decode`，随机指令（浮点操作码各 4000 条）加 funct5 × fmt 遍历，与 `check.py` 的参考比较。不在整核门禁里，需要手工运行；只覆盖浮点指令。
- **Lint**：`scripts/lint.sh` 0 告警。

## 9. 参数与开关速查

无开关。常量：`DECODE_WIDTH`、`FTQ_IDX_WIDTH`、`FPRF_NUM`（F/D 类别）、`XLEN_BITS`（rv64 的 *W 类）、`CSR_IDX_WIDTH`（`ttg_cfg_pkg`）。

## 10. 变更记录

- 2026-12-28（Wave 10 Hidden Wall H2a `rtl/w10-h-fe`，严格 0 周期纯 RTL 时序切口）：
  1. **`idu_decoder.sv`**：针对 Wave 9 `core_tile` 中 `ibuf2idu_entry[*][inst] → idu → dec2ren_uop[*][imm/src1_areg]`（`1.00 ns` / `-0.4200 ns`，`idu` 内 `310–320 ps` / 16 级）的隐藏墙，将 `c_mv_canon` 改为直接从原始 `entry_inst` 译出（脱离 44 路 `u_rom_mux` 串行链），删去 `uop_imm` 上恒冗余的 `~c_mv_canon` 门控（`OPC_OP` 的 `raw_imm_sel` 恒 0，直接消除 `rd → c_mv_canon → uop_imm` 路径并保持 `decoded_en` 位于最末级 AND 门）；`uop_src1_areg` 同步由原始 `entry_inst[24:20]` 旁路 `c_mv_canon`；
  2. **`idu_ctrl_decode.sv`**：保持全部外部端口与语义逐位不变，将 `imm_sel[6:0]`（其中 `imm_sel[6]` 扁平化 `op_fp_imm_ok`）、`rom_src1_zero`（`CLS_LUI | CLS_MOP`）、`rom_func3_zero` 与 `rom_src2_is_imm`（反演 16 类非立即数指令，脱离 43 输入 NOR `CLS_ILLEGAL`）移出 `u_rom_mux`，将 `u_rom_mux` 瘦身为 10 位宽（零 `CLS_ILLEGAL` 依赖）。
  - **验证与 4C 12nm DC A/B（`0.667 ns`, `ULVT=0`, `--gate-clock`, `CHAR_TCL_MISSES=0`, `--crit-range 0.35`, `0/0/0` DRC）**：Bitwuzla CEC `w10_idu_decoder` `319 ms PROVED_UNSAT`（`fi_w10_idu_decoder` `349 ms FI_CAUGHT_SAT_CEX`）、`fp_decode` 29,536/29,536、`w9_rob_a6_eq` 5/5、`w75c_ftq_ibuf_eq` 8/8、`lint.sh` 0 告警、8T `core_tb` `fm_gate` **92/92（0 拍差）** + `act_gate` **174/174**；同口径 DC A/B vs `eee98e6`：Cell Area **`1,232.50 → 910.41 µm² (-322.09 µm² / -26.1%)`**、Leaf Cells `5,252 → 4,474 (-778)`、`inst[10](rd) → imm[*]` **`-0.2729 → -0.1579 ns (+115.0 ps，9→3 pts，较 Wave 9 -0.4200 ns 改善 +262 ps)`**、`inst[*] → src1_areg[*]` **`-0.3048 → -0.2994 ns (15→11 pts，较 Wave 9 -0.4200 ns 改善 +121 ps)`**、Top-100 中 `inst → *` 由 **`24 → 5`**（`inst → imm` `12 → 2`）、DRC `0/0/0`、Hold `0`。

- 2026-12-26（`rtl/lp-amo`，Candidate 2 Post-STQ `lp_amo` 清理）：`idu_ctrl_decode.sv` 删除 `amo_rd_x0_rename` 伪寄存器 `areg=32` 特判，`dest_areg`/`src1_areg`/`src2_areg` 缩为 `[AREG_IDX_WIDTH-1:0]`（5-bit）；`idu_decoder.sv` 同步对齐 5-bit 零常量，彻底取消整数 RAT 第 33 项。
- 2026-12-26（`rtl/zfa-zfhmin`，RVA23 `Zfa` + `Zfhmin` 标量浮点扩展）：① `idu_ctrl_decode.sv` 扩充 `NCLS = 44`（新增 `CLS_FP_FLI`：`src1_en=0, dest_fp=1, fp_cls=FPC_I2F`，译码 `fli.{s,d}` 无虚假整数源依赖）；`fp_width_ok` 放通 `funct3 == 3'd1`（`flh`/`fsh`）；`OP-FP` 在 `fmt == 2'b10`（H）严格仅放通 `Zfhmin` 子集（`fcvt.h.{s,d}`→`CLS_FP_MISC1`、`fmv.x.h`→`CLS_FP_TOINT`、`fmv.h.x`→`CLS_FP_I2F`），`fli.h`/`fclass.h`/`fadd.h` 等完整 `Zfh` 指令保持非法陷入；② `idu_imm_gen.sv` 将 `imm_fp` 扩展为 `{10'd0, inst[19:15], inst[6:2], inst[31:20]}`，把 `rs1` 常量表下标透传经 32-bit `IQ_INT1` 送至 `fp_i2f_core`（不影响 `IQ_FP` 8-bit `FP_IMM_PACK`）。
- 2026-12-25（`rtl/rva23-light`，仅改 `idu_ctrl_decode.sv`，不触碰 `idu.sv`）：`KNOWN_CSR` 扩至 39 个（含 `menvcfg`/`senvcfg`/`stimecmp`/`Zicntr`）；新增 `Zimop`（`CLS_MOP` 译为 `T_ADD` `addi rd, x0, 0`，由 `ren` 零周期移动消除）、`Zawrs`（`wrs.nto` → `CLS_WRS_NTO`，`wrs.sto` → `CLS_SYS_NOP`）、`Svinval`（`sinval.vma` 复用 `CLS_SFENCE`，`sfence.w.inval`/`sfence.inval.ir` → `CLS_SFENCE_INVAL`）；未定义 `SYSTEM` 编码（含非 MOP `funct3==4` 与未定义 `funct3==0`）统一落入 `CLS_ILLEGAL`。12nm 商用工艺 9T Tier-2c DC A/B（`idu_char.tcl`, `ULVT=0`, `0.667 ns`, 4C 标准 `compile_ultra`, `CHAR_TCL_MISSES=0`, 0 `SEC-50`）：WNS `-0.57 → -0.48 ns`（`+90 ps` 改善）、CPL `0.28 → 0.19 ns`、DRC `0/0`、Cell Area `810.88 → 1057.38 µm²`。
- 2026-12-25（Wave 7.5 `W7.5-C` `rtl/w75c-ftq-ibuf`，严格 0 周期）：`idu.sv` 将 7 路 6 位模减 `ftq_in_window` + 串行前缀与改为共享 1 次 `base_hi_p1 = ftq_idx[0][5:3] + 1`、各 lane 并行 3b 高域相等 + 3b 低域比较 + 1 级 MUX2 + 显式 3 级平衡前缀与树（外部端口不变）；12nm 商用工艺 Tier-2c 4C 标准 DC（`ULVT=0`, `0.667 ns`, `CHAR_TCL_MISSES=0`）同口径 A/B vs `759cfba`：WNS **`-0.567 → -0.444 ns`（`+123 ps`）**、CPL **`0.28 → 0.17 ns`（`-110 ps`）**、TNS `-397.35 → -389.62 ns`、Area `810.88 → 871.38 µm²`、DRC `0/0`、Hold `0`；`w75c_ftq_ibuf_eq` **8/8 PASS**（含 4,096 穷举 + FI #3）、`eda_run_gate` `doc_lint=0`/`lint=0`/`fm_gate` **82/82 PASS（0 周期差）**。
- 2026-12-25（`rtl/isa-tier1`，ISA Tier-1 合规加固）：收紧 `idu_ctrl_decode.sv` 全量保留编码非法指令译码（`Ssstrict` 对齐 Spike）：① `JALR` 要求 `funct3==0`、`BRANCH` 禁止 `funct3∈{2,3}`、`LOAD` 禁止 `funct3==7`、`STORE` 禁止 `funct3>=4`、`FENCE` 仅允许 `funct3∈{0,1}`；② 未定义 `SYSTEM` `funct3==4` 及未知 `funct3==0` 均落入 `CLS_ILLEGAL`；③ `AMO` 译码期检查 `funct3∈{2,3}`、合法 `amo_op` 及 `LR` 必有 `rs2==0`，在访存/TLB 前精确触发非法指令；④ `OP`、`OP-IMM`（含 `orc.b` 校验 bit 25=0）、`OP-IMM-32` 严格校验合法 `funct7`/`funct3`/`rs2` 组合，`OP-32` 放通 `packw`（`funct7=0x04, funct3=4`, 任意 `rs2`，与 FM/`alu.sv`/Spike `zbkb` 对齐）。不触碰 `idu.sv` 顶层包装。12nm 商用工艺 Tier 2c DC（Wave 6 `idu_char.tcl`, `CHAR_TCL_MISSES=0`, `ULVT=0`, 4C 标准 `compile_ultra`, `DC_COMPILE_SEC=121`, 0 `SEC-50`）：WNS `−0.47 → −0.47 ns`（0.0 ps 零退化）、CPL `0.23 → 0.19 ns`（−40 ps）、Levels `11 → 8`、TNS `−399.63 → −400.72 ns`、DRC `0/0 → 0/0`、Area `693.83 → 1055.15 µm²`（+361.32 µm²，8 路完整非法编码校验逻辑）。
- 2026-11-29 清理 D：去重——FTQ 窗口检查改用 `ftq_ibuf_pkg::ftq_in_window`（与 `rob_core` 共用，同一判定）；`idu_ctrl_decode` 的 `T_*` 指令类型编号改为 `dis_pkg::INST_*` 的别名（数值相同），`FPC_*` 改为从 `dis_pkg` 导入，`uop_type` 宽度用 `dis_pkg::INST_TYPE_W`；`idu_decoder` 的 `c.mv` 规范化比较 `5'd3` 改为 `dis_pkg::INST_ADD`；`tests/fp_decode/run.sh` 加 `dis_pkg.sv`（周期不变）。
- 2026-11-28 清理：删 ROM 的 `is_branch` 列（`ROMW` 22 → 21）、`idu_ctrl_decode` / `idu_decoder` 的 `is_branch` 输出和 `idu_decoder` 的 `entry_valid` 输入、`idu.sv` 的 `lane_is_branch`；F/D 写死（删 `HAS_FP`，`NUM_KNOWN_CSR = 24`）；`idu_decoder` 头注释去掉 `br_id / br_mask`（周期不变）。
- 2026-11-28（`rtl/fe-2ahead`）：文档按现行 RTL 重写（第 1–9 节；旧正文描述的是 EXP-070 之前 / 删除分支标签之前的结构）。
- 2026-11-25（`idu_br_latch` 迁出至 `back_top`）：将 `idu_br_latch.sv` 移至 `rtl/backend/back_top/` 并删除透传模块 `idu_bcast.sv`，`idu.sv` 去掉 `clk`/`rst_n` 与全部 `exu2id_*`/`dec_bcast_*`/`br_latch_*` 端口（仅保留 1-bit 输入 `dec_bcast_mispred`），成为纯组合 8 路译码器（零周期变化）。
- 2026-11-25（`rtl/rob-ptr-bpu`，方案 C 9-bit `rob_ptr` 冲刷）：彻底删除 `br_id` / `br_mask` / `clear_mask` 及 5 个分支标签子模块（`idu_br_alloc` / `idu_br_group` / `idu_br_state` / `idu_br_cp` / `idu_fire_ctl`），`idu_br_latch` / `idu_bcast` 透传 `{redirect_rob_flag, redirect_rob_idx}`；Yosys **19 层 / 6,595 cells**（原 66 层 / 31,607 cells），28nm 历史工艺 DC **14 级 / 0.37 ns（2.70 GHz）/ WNS 0.00 ns / 1,994.2 µm²**（较 `main` 18,195.6 µm² **−89.0%**）；`lint_chip` 0、`fm_gate` 69/69（0 周期差）、Linux 26/26 窗 PT/UP 100% 全等。
- 2026-11-21（`rtl/move-elim-1hop`，EXP-052）：`idu_decoder` 新增 `c_mv_canon`，将 `add rd, x0, rs2`（含全部展开后的 `c.mv`）规范化为 `addi rd, rs2, 0` 供 `ren` 移动消除识别；`compute-node` Yosys 深度 66 层（31,607 cells），`lint_chip` 0、`fm_gate` 68/68（0 周期偏差）。
- 2026-11-21（`rtl/fe-2fetch-2taken`，EXP-051 里程碑 B）：`idu` 与 `idu_br_latch` 新增 4 位 `exu2id_ftq_offset` → `br_latch_ftq_offset` 寄存透传，供 `pre_idu_ftq_bpu` 按精确 `ftq_offset` 索引双块 FTQ 修复记录；通过 `lint_chip` 0、`fm_gate` 68/68（0 周期偏差）与 Linux 27 窗对齐。
- `git log --oneline 261bd67..HEAD -- rtl/backend/idu`：本分支没有对本模块的提交；FLUSH_REG（`803692f`）只改了 `back_top` 的连线，使 `rob_bcast_flush` 到本模块晚一拍。更早：见 git 历史。
