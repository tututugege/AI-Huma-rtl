---
module: csr
area: backend
rtl: rtl/backend/csr
model: trace-model Csr.cpp、include/Csr.h（类 `Csr`，全局 `csr_state()`）。它不是调度单元：没有 comb 阶段，只有时钟沿的 `seq`；状态视图、读口和"本拍提交的陷入 / xRET 目标"（`trap_out`）都是寄存器的函数
status: 整核周期与模型逐个相等（Batch A `Zihpm(N=8)+Sscofpmf` 已合入；`fm_gate.sh` 92/92 0 周期差，`check_csr_consistency` 32/32 PASS，`zihpm_sscofpmf_test` 7/7 三仓一致）
depth: 29 层（csr，单模块综合，2026-11-18，`SYNTH_ABC="strash;balance;map"`，生成门代理，见第 6 节）
---

# csr 设计文档

> **2026-12-26 `rtl/zfa-zihpm`（`Zihpm(N=8)` + `Sscofpmf`，零 CMO）**：
> - **`Zihpm`（`HPM_NUM = 8` 个物理 64 位计数器 `3..10`，`11..31` WARL-0）+ `Sscofpmf`（`scountovf` + `LCOFI` IRQ #13）**：
>   - 新增独立子模块 `csr_hpm.sv`，实现 `hpm_ev_q[8]`（`mhpmevent3..10` 掩码 `0xF000_0000_0000_00FF`：`OF[63] | MINH[62] | SINH[61] | UINH[60] | sel[7:0]`）与 `hpm_cnt_q[8]`（`mhpmcounter3..10` 与只读视图 `hpmcounter3..10`），`11..31` 固定读 0、写忽略；`scountovf`（`0xDA0` 只读）在 M 态返回 `OF` 位图、在 S 态按 `mcounteren` 屏蔽；
>   - **低深度增量器与溢出检测**：`csr_hpm` 复用 `inc60_csel`（低 4 位加法 + 高 60 位 8×8b 进位选择），64 位无符号溢出由 `(&hpm_cnt_q[i][63:4]) && lo_sum[4]` 判定；当 `OF==0` 且本拍非写 `mhpmevent[k]` 时置位 `OF=1` 并经 `lcofi_pulse` 置位 `mip[13]`（`MIP_LCOFIP`）；
>   - 扩宽中断/计数掩码：`MCOUNTEREN_WMASK = SCOUNTEREN_WMASK = 64'h7FF`（bits 0..10）、`MCOUNTINHIBIT_WMASK = 64'h7FD`（bits 0, 2..10）、`MIE_WMASK = 64'h2AAA`、`DELEG_MASK = MIP_WMASK = 64'h2222`、`SIP_WMASK = 64'h2002`（保持 `MENVCFG_WMASK = 64'h8000_0000_0000_0001` 与 `SENVCFG_WMASK = 64'h1`）；`csr_irq` 扩展至 `NIRQ_M = 7` / `NIRQ_S = 4`，将 `LCOFI`（#13）排在 M/S 中断优先级最末位；
>   - `csr.sv` 新增 20 事件 PMU 增量输入 `hpm_ev_inc[20]`（由 `core_top` `u_pmu_ev` 经 `back_top` 接入，零跨模块回环）及 11 位 `csr_status_{mcounteren,scounteren}`。

## 1. 职责

CSR 文件（控制和状态寄存器）、当前特权级、待处理中断的判断、陷入和 xRET 的状态机。做五件事：

1. **读**：CSR 指令执行时按 CSR 号读出当前值（`csr2exe_rdata`，同拍、组合），由 `exu_ctrl` 当作结果写回；
2. **写**：CSR 指令执行时只把写请求（CSR 号、写数据、命令）暂存起来，等 ROB 提交这条指令时（`rob2csr_commit`）才真正写寄存器；`csrrs` / `csrrc` 的读改写在提交时用当时的旧值做；
3. **陷入和 xRET**：ROB 在提交异常、中断、`ecall`、`mret`、`sret` 的那一拍给出 `rob_bcast_*`，CSR 同拍算出陷入目标 `csr2front_trap_pc` 和返回目标 `csr2front_epc`，并在时钟沿更新 `mepc / mcause / mtval / mstatus`（或 S 级的对应寄存器）和特权级；
4. **中断**：根据 `mip / mie / mideleg / mstatus` 和特权级判断有没有可响应的中断（`csr2rob_interrupt_req`），外部中断线（`interrupt_inject_*`）直接改 `mip` 的对应位；
5. **状态输出**：`csr_status_{mstatus, sstatus, satp, privilege}` 给 DTLB、LSU、前端等；浮点：`csr2exe_frm`（动态舍入模式）、`csr2rob_fs_off`（`mstatus.FS == Off`），并累积 `fflags`、维护 `FS` 的 Dirty。

术语：**M 级陷入 / S 级陷入**指陷入由机器级还是监管级处理（由 `medeleg` / `mideleg` 决定，M 级优先）；**视图**指 `sstatus / sie / sip` 这类并不单独存储、而是 `mstatus / mie / mip` 的一部分。

## 2. 配置（`csr_pkg` / `ttg_cfg_pkg`，现行默认）

- 存储的寄存器 `NREG = 28`（`csr_pkg::R_*`）+ 独立子模块 `csr_hpm.sv`（`HPM_NUM = 8` 组 `mhpmevent3..10` / `mhpmcounter3..10`）：原有 19 个寄存器（`mtvec`..`fcsr`）+ RVA22/23 轻量扩展包新增 9 个寄存位：`menvcfg`（`0x30A`，仅 STCE bit63 | FIOM bit0）、`senvcfg`（`0x10A`，FIOM bit0）、`stimecmp`（`0x14D`，64b）、`mcounteren`（`0x306`，`[10:0]`，掩码 `0x7FF`）、`scounteren`（`0x106`，`[10:0]`，掩码 `0x7FF`）、`mcountinhibit`（`0x320`，bits 0, 2..10，掩码 `0x7FD`）、`mcycle`（`0xB00`，64b）、`minstret`（`0xB02`，64b）以及 1 拍寄存的 `mtime` 镜像 `R_MTIME`（用于 `time` CSR `0xC01` 只读视图与纯 FF-to-FF `stip_hw_q` 比较）。`sstatus`、`sie`、`sip`、`scountovf`、`hpmcounter3..10` 是视图，不单独存表；
- 基础 CSR 号表 `NENT = 39`（`ENT_ADDR`）+ `csr_hpm.sv` 区间译码（`mhpmevent3..31` / `mhpmcounter3..31` / `hpmcounter3..31` / `scountovf`，其中 `3..10` 为物理计数器、`11..31` WARL-0）；
- **Sstc（`stimecmp` / `menvcfg.STCE`）与零时序退化比较器**：`clint_mtime[63:0]` 进 `csr_regfile` 后立即打 1 拍进入 `regs_q[R_MTIME]`，再在 `csr_regfile` 内以纯 FF-to-FF 比较 `stip_hw_q <= (regs_q[R_MTIME] >= regs_q[R_STIMECMP])`（0 边界组合延迟，不增加 `csr_irq → csr2rob_interrupt_req` 延迟）。当 `menvcfg.STCE == 1` 时，`regs[R_MIP][MIP_STIP]` 由 `stip_hw_q` 驱动、`mip` 写掩码屏蔽 bit5（对软件只读），且写 `menvcfg.STCE = 1` 同步清零软件位 `regs_q[R_MIP][MIP_STIP]`（100% 对齐 Spike/Sstc 规范）；
- **Zicntr（`mcycle`/`minstret`）与 `Zihpm(N=8)+Sscofpmf` 拆分进位选择增量器**：`mcycle` 每拍在 `!mcountinhibit[0]` 且无提交写时加 1（纯 FF-to-FF）；`minstret` 接收 ROB 输出的 4-bit `rob2csr_retire_cnt`（`0..8`），采用低 4 位加法 + 纯 FF 预计算高 60 位 `+1` 进位选择（`minstret_hi_p1`）实现 0 拍延迟更新，确保 `rob2csr_retire_cnt → minstret_q` 仅 4b 加 + MUX2 深度（避免 64b 进位链拖累 `csr` 时序）；提交写 `mcycle`/`minstret` 覆盖当拍自增；`csr_hpm.sv` 对 8 个物理事件计数器复用低 4 位加法 + 8×8b 进位选择增量器并生成 `OF` 位与 `LCOFI`（`mip[13]`）脉冲；
- 复位值：`misa = 0x8000000000141103`（`MXL = 2`，A、B、I、M、S、U）加 F、D（`0x28`，F/D 总是有）加 C（`RVC_ENABLE`，`0x4`）；`mstatus = 0xA00000000`（`UXL = SXL = 2`）；特权级 M；其他 0；
- `mstatus` 写掩码 `0x007E79AA`（剔除只读 `XS[16:15]` 及 N 扩展遗留 `UPIE/UIE`，对齐原生 Spike），`sstatus` 读掩码 `0x3000C6122`（叠加派生 SD 位后为 `0x80000002000C6122`）、写掩码 `0x000C6122`；`mie` 写掩码 `0x2AAA`、`mip` 写掩码 `0x2222`（含 `LCOFIP` bit13，`MSIP/MTIP/MEIP` 对软件只读）、`mideleg` 和 `sie` 视图 `0x2222`，`sip` 写掩码 `0x2002`（`SSIP` + `LCOFIP`）；`medeleg` 写掩码 `0x000000000000B3FE`（D10）；`misa` / `mhartid` 写掩码 `'0`（D02/D03）；`mepc` / `sepc` 写掩码按 `RVC_ENABLE` 清 bit0 或 `[1:0]`（D04）；`mtvec` / `stvec` 写掩码 `~64'd2`（D15，`MODE 2→0, 3→1`）；写 `mstatus` 时 `MPP == 2'b10` 强制回退 `2'b00 (U)`（D14）；
- `satp`：只实现 Bare（0）和 Sv39（8），写其他模式无效；
- 中断（D12/D16/D17）：三类（软件、定时器、外部），`mip` 中 M 级位 3、7、11，S 级位 1、5、9。`mip.SEIP` 在 `csr_regfile` 中拆分为软件写位 `regs_q[R_MIP][9]`（`seip_sw`）与外部线寄存位 `seip_ext_q`（`inj_supervisor_external` 更新）：对外读口（`csr2exe_rdata`）与中断判定（`csr_irq`）看到逻辑或 `seip_sw | seip_ext_q`，而 `csr_wbuf` 的 `csrrs`/`csrrc` 读改写基值口（`u_read_pending`）仅读 `seip_sw`（避免外部线拉高时 `csrrs mip, SSIP` 错误锁存 `seip_sw`；外部线拉低不擦除 `seip_sw`）。未委托（`mideleg[bit]==0`）的 S 级中断交 M 态处理；严格中断优先级 `MEI(11) > MSI(3) > MTI(7) > SEI(9) > SSI(1) > STI(5)`。

`ttg_cfg_pkg.sv` 由 `make cfg` 从 `trace-model/include/config.h` 统一生成（177 个 `localparam`，禁止手改）。

## 3. 接口

| 方向 | 信号组 | 含义 |
| --- | --- | --- |
| 入 | `exe2csr_{we, idx, wdata, wcmd}` | `exu_ctrl` 的 CSR 请求：`we` 要写、`wcmd` 为 `func3[1:0]`（`10` 置位、`11` 清位，其余直接写） |
| 入 | `rob2csr_commit` | 一条 CSR 指令这拍提交 |
| 入 | `rob2csr_interrupt_resp` | ROB 响应一次中断 |
| 入 | `rob2csr_fflags`、`rob2csr_fs_dirty`、`rob2csr_retire_cnt[3:0]` | 浮点异常标志、FS 变脏、本拍正常退休指令数（`0..8`，排除异常/中断/`flush_self`，供 `minstret` 累加） |
| 入 | `clint_mtime[63:0]` | 来自 CLINT / 平台外设的 64 位实时计数器（进 `csr_regfile` 即打 1 拍寄存为 `R_MTIME`，零外部组合路径） |
| 出 | `csr_status_{menvcfg_stce, mcounteren[2:0], scounteren[2:0]}` | 0 级纯 FF 权限门控位，供 ROB 队头校验 `stimecmp` 与 `cycle`/`time`/`instret` |
| 入 | `rob_bcast_{flush, mret, sret, ecall, breakpoint, page_fault_inst, page_fault_load, page_fault_store, illegal_inst, trap_val, pc}` | ROB 的陷入与冲刷广播，**不经 FLUSH_REG 推迟**，和 ROB 的决定同一拍；`rob_bcast_flush` 用于非 CSR 提交冲刷时清零 `csr_wbuf.we_q`（D09） |
| 入 | `interrupt_inject_{software, external, supervisor_external, timer}_irq_pending` 及各自的 `_valid` | 外部设备（CLINT/PLIC）的中断线：`_valid` 为 1 时把对应 `mip` 位（`MSIP`/`MEIP`/`SEIP`/`MTIP`）设为 `pending` 的值 |
| 出 | `csr2exe_rdata` | CSR 读出值 |
| 出 | `csr2rob_interrupt_req` | 有可响应的中断 |
| 出 | `csr2front_trap_pc`、`csr2front_epc` | 陷入目标、xRET 目标 |
| 出 | `csr_status_{mstatus, sstatus, satp, privilege}` | 状态；`back_top_glue` 另从 `mstatus` 切出 `MXR`、`SUM`、`MPRV`、`MPP` 给 DTLB |
| 出 | `csr2exe_frm`、`csr2rob_fs_off` | 浮点 |

模型 `Csr` 没有端口：读口是 `read(idx)`，状态是 `status` 结构。

## 4. 结构

```
 exe2csr ─► csr_read（执行时读口：CSR 号 → 值）──────────────────────────► csr2exe_rdata
 exe2csr ─► csr_wbuf（暂存 we / idx / wdata / wcmd）─ rob2csr_commit ─► commit_fire、commit_idx、commit_wdata ┐
            └ csr_read（第二个读口：暂存的 idx 的旧值，做 csrrs / csrrc 的读改写）                         │
 rob_bcast_* ─► csr_trap（特权级寄存器、陷入分类、cause 选择、目标 pc、mstatus 更新）─ 写请求 ─────────────┤► csr_regfile（19 个寄存器，写合并）
                 ├ csr_trap_class ─ csr_cause_sel × 2     └ csr_trap_target × 2（M 级、S 级）               │
 csr_irq（pending 判断）─► csr2rob_interrupt_req、m_pending / s_pending                                    │
 interrupt_inject_*、rob2csr_fflags、rob2csr_fs_dirty ─────────────────────────────────────────────────────┘
```

| 文件 | 行数 | 职责 |
| --- | --- | --- |
| `csr_pkg.sv` | 137 | 寄存器编号、CSR 号表和掩码表、特权级、`mstatus` 位置、中断位位置、`medeleg` 位 |
| `csr.sv` | 106 | 顶层：连线，状态输出，`csr2rob_fs_off`、`csr2exe_frm` |
| `csr_regfile.sv` | 111 | 19 个寄存器和写合并 |
| `csr_read.sv` | 31 | 一个读口：CSR 号 → 经视图掩码的值，表驱动；未知 CSR 号读 0 |
| `csr_wbuf.sv` | 64 | 写请求暂存和提交时的读改写 |
| `csr_irq.sv` | 39 | 待处理中断 |
| `csr_trap.sv` | 131 | 特权级寄存器、陷入 / xRET 状态机、寄存器写请求 |
| `csr_trap_class.sv` | 80 | 陷入属于哪一级、cause 码的优先级条件表 |
| `csr_cause_sel.sv` | 21 | 按优先级选 cause 码（`ttg_first_set` + 独热选择） |
| `csr_trap_target.sv` | 18 | 陷入目标：向量模式下中断为 `基址 + 4 × cause` |

状态：`regs_q[19]`（每个 64 位）；`seip_ext_q`（1 位，外部监管外部中断线寄存，与 `regs_q[R_MIP][9]` 分离）；`privilege_q`（2 位，复位为 M）；暂存的写请求 `we_q`、`idx_q`（12 位）、`wdata_q`（64 位）、`wcmd_q`（2 位）。

## 5. 一拍内的数据流

### 5.1 读和暂存写（CSR 指令在槽里的那一拍）

`csr_read`：每项做 12 位地址比较，值 = `(寄存器 >> 移位) & 读掩码`，`sie`、`sip` 再与 `mideleg` 相与，`mstatus` 和 `sstatus` 视图在 `FS == Dirty` 时把第 63 位（SD）置 1（派生，不存储），独热选择输出。同拍 `exu_ctrl` 用它覆盖 CSR 指令的结果。`csr_wbuf`：`exe2csr_we` 为 1 时 `idx`、`wdata`、`wcmd` 覆盖暂存，`we_q` 置位。

### 5.2 提交

`commit_fire = rob2csr_commit && we_q`。提交值：`wcmd == 10` 时 `wdata | 旧值`，`11` 时 `~wdata & 旧值`，否则 `wdata`；旧值来自第二个读口（`u_read_pending`，读 `regs_raw` 使 `mip.SEIP` RMW 仅读 `seip_sw`，符合 D12）。`csr_regfile` 对每个寄存器合并写请求：命中它的 CSR 号项给出写掩码（`sie` / `sip` 再按 `mideleg` 屏蔽）和移位后的值；`satp` 只在模式为 0 或 8 时接受；写 `mstatus` 若 `MPP == 2'b10` 强制合法化为 `2'b00`（D14）。`csr_wbuf.we_q` 在任何 `rob_bcast_flush` 拍（含 `rob2csr_commit` 正常提交及 `drop = rob_bcast_flush & ~rob2csr_commit` 覆盖的中断、全部同步异常、xRET、`flush_self`）均清零，防止陈旧暂存写污染后续纯读 CSR（D09）。

### 5.3 陷入和 xRET

`csr_trap_class` 判断：M 态发生的任何同步异常均不可委托给 S 态（`can_deleg = (privilege != PRV_M)`，D19）；M 态 `ECALL` 恒记 `mcause = 11`（D18）。`m_trap = (M 级可响应中断 && interrupt_resp) || 各未委托异常`；`s_trap = (S 级可响应中断 && interrupt_resp) || 各已委托异常`。同拍 M 优先：`m_trap` > `s_trap`（仅 S）> `mret` > `sret`。`m_is_irq = m_irq_any & interrupt_resp`、`s_is_irq = s_irq_any & interrupt_resp`。`csr_trap_target` 非向量路径恒清低 2 位 `{tvec[XLEN_BITS-1:2], 2'b00}`（D15）。`MRET` 当目标 `MPP != PRV_M` 时清 `mstatus.MPRV`（bit 17），`SRET` 恒清 `mstatus.MPRV`（D06）。当前主线固定 `RVC_ENABLE = 1`（`IALIGN = 16`，无指令地址未对齐异常 cause=0，D08）。

### 5.4 中断

`csr_irq` 输出 6 路 M 级待处理中断（`m_pending[5:0]`：`MEI(11) > MSI(3) > MTI(7) > 未委托 SEI(9) > 未委托 SSI(1) > 未委托 STI(5)`，受 `m_enable = (privilege != PRV_M) || mstatus.MIE` 门控）与 3 路 S 级待处理中断（`s_pending[2:0]`：`已委托 SEI(9) > 已委托 SSI(1) > 已委托 STI(5)`，受 `s_enable = (privilege == PRV_U) || (privilege == PRV_S && mstatus.SIE)` 门控）（D16/D17）。`csr2rob_interrupt_req` 是两者之或。外部中断线中 `MSIP/MEIP/MTIP` 在时钟沿更新 `regs_q[R_MIP]`，`SEIP` 仅更新 `seip_ext_q`（D12）。

### 5.5 写合并和浮点

每个寄存器的写合并，低到高：保持 < 陷入 / xRET < 提交的 CSR 写 < （仅 `mip`）中断线注入；浮点再叠加：`fcsr` 的低 5 位或上 `rob2csr_fflags`，`rob2csr_fs_dirty` 或对 `fflags / frm / fcsr` 的提交写使 `mstatus.FS = Dirty`（`2'b11`）。

## 6. 关键路径与深度

单模块综合深度 **29 层**（csr；2026-11-18；`scripts/synth_depth.sh`，`SYNTH_ABC="strash;balance;map"`，生成门代理，不是时序）。综合报告给出的最长路径：从 `\exe2csr_idx [7]` 到 `\csr2exe_rdata [1]`。，本模块没有单独综合过。以下是从代码读出的，未综合验证：

| 路径 | 内容 |
| --- | --- |
| 陷入 → 目标 pc | `rob_bcast_*` → `csr_trap_class`（M / S 判定、cause 条件）→ `csr_cause_sel` → `csr_trap_target`（64 位加法，向量模式）→ `trap_pc` 选择 → `csr2front_trap_pc` → `back_top_glue` 的 `flush_redirect_pc` → `redirect_pc_q` 的寄存器和 `out_commit_entry_uop_diag_val`（组合输出到芯片边界）。全局 flush 晚一拍（`FLUSH_REG`）之后这条路径不再进其他模块的数据通路，但 `diag_val` 这一路仍是组合输出 |
| 中断请求 | 寄存器 → `csr_irq` → `csr2rob_interrupt_req` → ROB |
| 读口 | `exe2csr_idx` → 24 路地址比较 → 独热选择 → `csr2exe_rdata` → `exu_ctrl` 写回选择 |

本模块在本分支没有改动。

## 7. 与模型的差异和取舍

模型里有、RTL 里有意没有复刻的，或两边不同的：

- **写的来源**：模型的 CSR 写由 ROB 在提交时给出（`rob2csr.{we, idx, wcmd, wdata}`，写数据取自 trace 的 `csr_wdata` 事实）；RTL 没有 trace，由 CSR 指令在执行时算出写数据，在 `csr_wbuf` 暂存，提交时才写，并在 `illegal_inst` 时丢弃暂存（模型里非法指令优先于 CSR 提交，根本不提交）；
- **存储方式**：模型存 22 个寄存器（`sstatus`、`sie`、`sip` 也存，写时同步更新）；RTL 存 19 个，三个视图读时现算；`mstatus.SD` 模型存储并随 `FS` 更新，RTL 只在 CSR 读口派生。因此 RTL 的 `csr_status_mstatus`、`csr_status_sstatus` 输出没有第 63 位，模型的 `status.mstatus` 有；芯片内部的使用者（`back_top_glue` 只取第 19、18、17、12:11 位，DTLB 取 `satp`、`privilege`）不受影响，芯片边界上的使用者本文没有核对；
- **浮点 CSR**：模型里 `fflags / frm / fcsr` "不含值"（只占一个寄存器，写读照常）；RTL 真实累积 `fflags`、保存 `frm`、维护 `FS`；
- **未知 CSR 号**：模型遇到未知号或 `time / timeh` 直接中止；RTL 读 0、写没有命中项即无效；
- **cause 优先级**：模型 M 级里 `ebreak` 断点在"非法指令"之前，RTL 的 `csr_trap_class` 把非法指令排在断点前面（S 级同样）；同一条指令不会同时带这两个标志，所以实际无差别，本文没有从 ROB 一侧证明不会同时出现；
- **断点异常总是开**：ROB 把 `ebreak` 报成断点异常（cause 3，`mtval = pc`，`rob_trap_ctrl`），没有开关；
- **PMU / HPM CSR**：Batch A 已通过 `csr_hpm.sv` 将 `core_top` `u_pmu_ev` 的 20 个硬件性能事件增量经 `back_top` 接入 CSR，实现 `Zihpm(N=8)`（`mhpmevent3..10`/`mhpmcounter3..10`/`hpmcounter3..10`）与 `Sscofpmf`（`scountovf` + `LCOFI` #13），`11..31` 保持 WARL-0；独立外挂模块 `pmu.sv` 仅保留作单模块随机对照与 PMU 离线分析参考。

RTL 与模型保持一致的细节（读模型时容易误判为 bug）：

- `mcause` 的最高位 = "M 级有任何待处理中断"（`m_is_irq`），不看 `interrupt_resp`，与模型 `is_irq = irq.to_m()` 一致；
- 非法指令的 cause 码选择不看 `medeleg`，M 级的 `ecall_m` 在 `medeleg[8] == 0` 时才取 11（模型同）；
- 断点异常：`medeleg[3]` 委托在 M 级时无效（`d_bp = medeleg[3] && privilege != M`）；
- `mret` 之后 `MPP` 清成 U，`MPIE` 置 1；`sret` 之后 `SPP` 清成 U，`SPIE` 置 1。

未核对（继承自旧文档）：

- 旧文档说"`csr_wbuf`：同拍到达的下一条 CSR 写会被提交清掉，这是参考模型的行为"：当前模型没有执行级暂存，无法对照；本文只读了 `csr_wbuf.sv`（`we_d = (commit_fire | drop) ? 0 : (exe_we | we_q)`）；
- 旧文档的变异检查（15/15）和 trace 回放结果：随 `spec/` 退役。

## 8. 验证

- **门禁**：`scripts/fm_gate.sh` 77/77，每条提交对比函数模型，周期对 `scripts/ref_cycles.txt`。名字对得上本模块的有：`csr-alias-boundary`（`sstatus / sie / sip` 视图）、`trap-boundary`、`illegal-instruction-trap`、`interrupt-vectored`、`software-interrupt-vectored`、`supervisor-external-interrupt-vectored`、`supervisor-trap-delegation`、`supervisor-illegal-delegation`、`timer-interrupt-mask`、`timer-mmio`、`wfi-boundary`、`fd-*`（`FS`、`fflags`）；没有逐个核对每个程序实际覆盖了哪些分支。
- **Linux**：`scripts/linux_gate.sh`（Linux 启动到 `login:`，逐条提交检查，且对比模型的 PMU 数字）会走 S 级陷入、`satp`、定时器中断；断点异常总是开。
- **SVA 断言（`SOC_SVA=1`）**：`sva/sva_csr.sv` 通过 `sva/sva_binds.sv` 绑定至 `back_top`（零综合污染），永久锁死 5 项特权硬件不变量：`D09`（`rob_bcast_flush && !rob2csr_commit |=> !u_csr.u_wbuf.we_q`）、`D14`（`csr_status_privilege != 2'b10` 与 `mstatus.MPP != 2'b10`）、`D06`（`mret_act && MPP!=M` / `sret_act` 次拍 `MPRV==0`）、`D19`（M 态同步异常永不触发 `s_trap_only`）以及精确异常/中断（`rob_bcast_exception || rob2csr_interrupt_resp` 拍 `rob2csr_commit == 0` 且无非异常写回）。
- **三仓 CSR 一致性校验**：`scripts/check_csr_consistency.py` 自动核对 `function-model` / `trace-model` / `rtl/rtl/backend/csr/csr_pkg.sv` 的写掩码与只读属性。
- **Lint**：`scripts/lint.sh` 0 告警。
- **没有模块级的独立测试**：旧的 trace 回放和变异检查随 `spec/` 退役。**待补**：给 `csr_trap_class` / `csr_cause_sel`（cause 优先级、委托组合）、`csr_regfile` 的写合并（`satp` 非法模式、`sie / sip` 与 `mideleg`、`fcsr` 各视图）补和模型 `Csr::exception`、`Csr::csr_write` 并排的随机测试。

## 9. 参数与开关速查

`XLEN_BITS`、`RVC_ENABLE`、`FPRF_NUM`（`ttg_cfg_pkg`；F/D 总是有）；`NREG`、`NENT`、`ENT_*` 表、`MISA_RESET`、`MSTATUS_RESET`、`MSTATUS_WMASK`、`SSTATUS_MASK`、`SSTATUS_WMASK`（`csr_pkg`）。没有开关。

## 10. 变更记录

- 2026-12-25（`rtl/rva23-light`，RVA22/23 轻量标量扩展包）：新增 `menvcfg`/`senvcfg`/`stimecmp`/`mcounteren`/`scounteren`/`mcountinhibit`/`mcycle`/`minstret`/`cycle`/`time`/`instret`（`NREG=28`、`NENT=39`）；接入 `clint_mtime[63:0]` 与 `rob2csr_retire_cnt[3:0]`，导出 0 级纯 FF `csr_status_{menvcfg_stce, mcounteren, scounteren}`；实现 1 拍寄存 `R_MTIME` + 纯 FF 比较器 `stip_hw_q`、Sstc `mip.STIP` 门控与 `STCE=1` 清软件位；将 `tval_en` 折叠进 `csr_regfile` 的 `R_MTVAL/R_STVAL` D 端多路器避免跨层次 `AND2`；`mcycle`/`minstret` 采用零额外 FF 的 8×8b 分块进位选择增量器（`inc64_csel` / `inc60_csel` + 4b `retire_cnt` 加法），消除 64b 行波进位链。12nm 商用工艺 9T Tier-2c DC A/B（`csr_char.tcl`, `ULVT=0`, `0.667 ns`, 4C 标准 `compile_ultra`, `CHAR_TCL_MISSES=0`, 0 `SEC-50`）：WNS `-0.46 → -0.46 ns`（`Δ=0.00 ns`）、CPL `0.06 → 0.06 ns`、DRC `0/0`、Cell Area `1764.69 → 2385.05 µm²`；`check_csr_consistency.py` 28/28、`lint.sh` 0 告警、`fm_gate` 83/83 0 周期差 + `rva23_light_test` 严苛 CSR 校验 0 差异。
- 2026-12-25（`rtl/rvfi-act-fuzz`）：在 `` `ifdef RVFI `` 下于 `csr.sv` 暴露只读观测端口 `rvfi_csr_regs[NREG]` 供 `back_rvfi` 采集架构 CSR 提交前后值（默认与 `-DSYNTHESIS` 构建零改动）。
- 2026-12-25（`rtl/isa-tier1`，ISA Tier-1 合规加固）：`csr_pkg.sv` 新增 `MEDELEG_MA_LOAD = 4` / `MEDELEG_MA_STORE = 6`；`csr.sv` / `csr_trap.sv` / `csr_trap_class.sv` 新增 `rob_bcast_misalign_load` / `rob_bcast_misalign_store` 输入，接入 `cause=4/6` 异常编码、受 D19（`privilege != PRV_M`）约束的 `medeleg[4]`/`medeleg[6]` 委托及 `mtval`/`stval` 故障地址记录；`sva/sva_csr.sv` 同步将两者纳入 D19 永久断言。
- 2026-12-15（`rtl/priv-spec-fix`，特权合规加固 Wave 2，`D01`～`D19`）：① `csr_pkg.sv` 对齐原生 Spike 金标准掩码（`MSTATUS_WMASK=0x007E79AA`、`SSTATUS_MASK=0x3000C6122`、`SSTATUS_WMASK=0x000C6122`、`MEDELEG_WMASK=0xB3FE`、`MIP_WMASK=0x222`、`TVEC_WMASK=~2`、`EPC_WMASK`、`R_MISA/R_MHARTID` 只读 `'0`）；② `csr_regfile.sv` 拆分 `seip_ext_q` 与 `regs_q[R_MIP][9]`（`seip_sw`），读口/中断见逻辑或、RMW 口 `u_read_pending` 仅见 `seip_sw`（D12），并加 `mstatus.MPP==2'b10 → 2'b00` WARL 过滤（D14）；③ `csr.sv` + `csr_wbuf.sv` 新增 `rob_bcast_flush` 输入，将 `drop` 扩展为 `rob_bcast_flush & ~rob2csr_commit` 彻底清除任何冲刷拍的暂存写（D09）；④ `csr_irq.sv` / `csr_trap_class.sv` / `csr_trap.sv` / `csr_trap_target.sv` 修复未委托 S 中断交 M 态（D16）、严格中断优先级 `11>3>7>9>1>5`（D17）、M 态 `ECALL` 恒 11（D18）、M 态同步异常永不委托（D19）、`MRET/SRET` 清 `MPRV`（D06）及非向量 `tvec & ~3`（D15）；⑤ 新增永久断言 `sva/sva_csr.sv` 与三仓核验脚本 `scripts/check_csr_consistency.py`。

- 2026-11-28 清理：删 `FP_EN`（F/D 总是有，`NENT_MAX` 并入 `NENT = 24`）、输出 `csr2exe_rdata_vld` / `csr2front_epc_vld` / `csr2front_trap_pc_vld` 与输入 `exe2csr_re`（`back_top` 无人读）、`csr_trap` 的 `trap_taken` / `xret_taken` 输出口（`trap_taken` 改内部线）、ROB 侧宏 `TTG_NO_EBREAK_TRAP`；删不抑制任何告警的 lint 豁免（`csr_cause_sel.sv` 1 处，以去掉豁免后整树 lint 普通 / `-DSYNTHESIS` 均无新告警为准）（周期不变）。
- 2026-11-28（`rtl/fe-2ahead`，文档核对）：断点异常宏统一为 `TTG_NO_EBREAK_TRAP`（默认开启断点异常）；门禁改为 77/77 对 `scripts/ref_cycles.txt`。
- 2026-11-26（`rtl/soc-env`）：新增 `MIP_MSIP`（bit 3）与 `interrupt_inject_software_irq_pending(_valid)` 端口，接入真实片上 CLINT 软中断；`soc_top` 默认绑 0，对 `fm_gate` 零影响。
- 本分支（exp/agu-share，`261bd67..HEAD`）：本目录没有改动。
- 2026-11-12：rv64（寄存器 `XLEN_BITS` 位、`misa` / `mstatus` 复位值和掩码）；F/D（`fcsr`、`FS`、`csr2exe_frm`、`csr2rob_fs_off`）。
- 更早：见 git 历史。
- 2026-11-29 清理：`csr_pkg` 删包级 `lint_off UNUSEDPARAM` 豁免（`scripts/lint.sh` 改为只编所需的包，包常量是否未用只在整芯片 lint 判定，见 `docs/01-rtl-coding-standard.md` 8.5；整芯片 lint 普通 / `-DSYNTHESIS` 下无死常量）（周期不变）。
