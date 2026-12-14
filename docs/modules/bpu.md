---
module: bpu
area: frontend
rtl: rtl/frontend/bpu
model: trace-model-btbx-only front-end/BPU/BpuFtb.h、BpuExTage.h、BPU_pipe.h、BPU.h、BPU_configs.h（调度单元 `front.core.bpu_pipe`，类 `BpuPipe`，Pure Single-Set Unified 3-block ahead BPU + BTB-X `btbx_8k_u256_opt`：`uFTB 256`（`64×4`，106b+1b valid，W0/C0 预译码）+ `Main FTB 8192`（`2048×4` 4-Bank 1RW，`108b/way`，精确 `24×512×72` 宏）+ `FarHi-16` 共享高位池 + `1× 2-Way 3-block ahead ExBlockTage` + `1× 4-Table 3-block ahead ITT` + `RAS` + `self0` A0 复用 + `uFTB FastFill` + `tlat=1`）
status: BTB-X (`btbx_8k_u256_opt`) 独立合入验收中（文档先行）
depth: SMIC 12nm 1.5 GHz (`0.667 ns`, `dc-ultra-fast`, `real` SRAM)：`bpu` WNS −0.37 ns / CPL 0.98 ns / TNS −20,286（−42.2% vs EXP-086）/ 面积 737.3k µm²（+0.26%，2026-12-06 compute-node，DC_LINK_STATUS=1）
---

# bpu 设计文档（Pure Single-Set Unified 3-block ahead BPU）

> **2026-11-28 Pure Single-Set Unified 3-block ahead BPU（`rtl/fe-2ahead`）**：
> 在保留 `Clean BPU v11` 深宏单口 1RW SRAM、零 `T0` 读 `Meta/WRBypass/PLRU` 提交、`2A`（无同拍 refetch S0 发射）、单一 `ex_fh[3][6]`（`HR_BITS=256`、`ARCH_SR_W=200`）与同页跨 64B 行 2-Fetch 的基础上，采用**彻底单套预测器架构**（无 `u_aftb`、无 `u_s2_tage`、无 `u_s2_itt`、无 `u_atage`、无 `SC`）：
> - **3-block ahead（`A0 → A1 → S0`）**：`A0` 拍以 `(base_t, H_t)` 提前 2 拍启动唯一一套 **2-Way 6 表 3-block ahead ExBlockTage**（`2048 sets × 2 ways = 4096` 项/表，4-Bank `512×128b` 1RW）与 **4 表 3-block ahead ITT**（`512` 项/表，2-Bank `256×52b` 1RW）同步读；`A1` 拍锁存进纯 FF 寄存器 `ah_a1_raw_q`；`S0` 拍用最新历史 `H_{t+2}` 与前一拍块地址 `prev_base_q`（MORSL secondary tag）在 FF 上完成并行选路，与扩展为 `64×4=256` 项（紧凑 `141b/entry`）的 `u_ftb0`（支持 S2 `FastFill` + 提交镜像）组合成 S0 零气泡预测 `g0`。
> - **`self0` 零额外 SRAM 冷块自愈**：当冷启动块或紧接 `ovr`/`refetch` 的块在 S0 未拿到 3-block ahead 读数（`!ah_v`）时，直接在 S1 截取该块自己于 S0 启动并已完成同步读出的 `old_ah_a0` 到 `self0_raw_q`，于 S2 与 `u_ftb1`（`1024×4` 2-Bank 1RW）读出并行完成 1-block ahead 6 表 TAGE + 4 表 ITT 选路，在同套 SRAM 阵列完成训练（tag 加区分 XOR 常量 `0x555`/`0x2aa`），**零额外 SRAM 宏、零额外读口**。
> - **快速覆盖与 `T0 → T1` 提交流水**：S2 `ovr` 仅 2 气泡并立即用 `r1_q.base / r1_q.ck.h.ex_fh` 重启 A0（原开关 `BPU_FAST_OVR` 只取过 `1'b1`，2026-11-28 固化并删除）；`u_brq` 增加 1 拍 `T0 → T1` 寄存流水，切断 `u_rec`（奇偶 2-Bank `256×839b` 纯 `1RW`）到 `u_ah_ex_tage`/`u_aitt`/`u_ftb1` 的长提交路径。`u_rf_rec`（`256×337b`）改为 0 拍读优先纯单口 `1RW`（后端 `out_rf_valid` 提前 1 拍经 `next_rf_valid` 发起读并抑制注定被下拍冲刷的 `d_valid` 写，0 气泡恢复、0 写丢失）。

## 0. 术语：提前几块（按 Seznec 的数法）

全项目文档统一用 Seznec 的数法（Seznec 等，"Multiple-Block Ahead Branch Predictors"，ASPLOS 1996；Seznec、Fraboulet，"Effective ahead pipelining of instruction block address generation"，ISCA 2003）：
**用块 A(n) 的信息（地址、历史）产出块 A(n+k) 的起始地址，就叫 k-block ahead。** 普通的预测器用 A(n) 自己的信息给 A(n) 里的分支定方向、产出 A(n+1)，是 1-block ahead。

| 本文档的叫法 | 读表用谁的地址和历史 | 给哪一块的分支定方向 | 产出谁的起始地址 | 2026-11-29 之前的旧叫法 |
|---|---|---|---|---|
| 1-block ahead（普通，`self0`） | A(n) | A(n) | A(n+1) | 0-Ahead |
| 2-block ahead（main 以前的 aftb / atage） | A(n) | A(n+1) | A(n+2) | 1-Ahead |
| **3-block ahead（现行，`A0 → A1 → S0`）** | A(n) | A(n+2) | A(n+3) | 2-Ahead |

- 现行设计：块 A(n) 在 S0 那拍用自己的地址和当时的历史读 TAGE / ITT（A0），数据打进寄存器（A1），给两拍后进 S0 的 A(n+2) 定方向，从而产出 A(n+3)。索引看不到 A(n)、A(n+1) 的分支结果，标签在使用那拍用最新历史计算。
- AMD Zen 5 的 "2-ahead" 沿用 Seznec 1996 的 two-block ahead，对应上表第二行，不是现行设计；它解决的是每拍预测两个跳转（带宽），和本设计为时序把 SRAM 挡出 S0 单拍闭环的目的不同。
- 代码里的旧名没有改：RTL / 模型的信号和注释（`ah_*`、`ah_v`、"2-Ahead"、"1-Ahead A"、"0-Ahead"）、分支名 `exp/fe-2ahead` / `rtl/fe-2ahead`、历史记录（`MAIN_RECORDS.md`、`EXPLORATION.md`、`LOG.md`、`docs/exp/EXP-*.md`、`09-synthesis-report.md`）仍按旧叫法，读时按上表换算（旧 N-Ahead = 新 (N+1)-block ahead）。

## 1. 职责（含 3 级流水概览）

每拍预测一个至多 32B（16 个 2B 槽）的取指块，仅在 **4KB 页边界**截断（同页跨 64B 缓存行 2-Fetch），外部端口与 `front_pred_path` / Unified FTQ-64 100% 兼容（只出单块，EXP-051 的 `pair_*` / `ptab_is_pair` 等双块端口 2026-11-29 已删）：

1. **A0 / A1（3-block ahead 提前 SRAM 读取）**：
   - `s0_go` 时以 `(s0_base, spec_ex_fh)` 发起 `u_ah_ex_tage` 与 `u_aitt` 同步 1RW 读（`ah_key_q` 锁存关键帧，上一拍 `ah_key_q + ah_sram_raw` 推入 `ah_a1_raw_q`）；
   - `d.ovr` 时 squash `r0_q`/`ah_a1_raw_q`，直接以 `(r1_q.base, r1_q.ck.h.ex_fh)` 重启 `A0`；
   - `refetch` 时清 `r0_q`/`r1_q`/`ah_key_q.valid`/`ah_a1_raw_q.valid`/`prev_base_q`。
2. **S0（0 气泡主力预测，`pc_q` / `spec_q` / `ah_a1_raw_q` / `u_ftb0` / `FarHi-16` 纯寄存驱动）**：
   - 无同拍 `refetch` 发射（`2A`：`issue = !refetch && !ovr && icache_read_ready`）；
   - 并行查找 BTB-X 紧凑单 Bank FF `u_ftb0`（`64 × 4 = 256` 项，每路 `1b valid + 12b tag + 94b payload` = `107b`：1b 块级 `carried` + 3×19b 条件槽 `off12` + 36b 尾槽 `tgt20 + is_far + far_idx4`，共享 `FarHi-16` 16×18b 高位池）并与 `ah_a1_raw_q` 融合；
   - 落实 3 项零增位时序优化：① `T=0` 代数拆解 `fold3`（预折 `fold3_hi20(base_hi / ±1)` 与 `fold3_hi12(pc_q[31:20])`，`FarHi-16` 同步预存 3b `far_hi_fold_q`），14b `sum14` 后仅剩 2 级 `fold3_lo12` + XOR3；② `slot 3` 直出 `g0.ras_val`（槽 0..2 恒为 `BR_DIRECT` 不推 RAS，将 64b `ras_val` 移出 4:1 `s0_win` mux）；③ W0/C0 两拍预译码写/清槽（`uftb_wr_q -> W0 -> w1_*_q -> W1`、`uftb_clr_q -> C0 -> c1_*_q -> C1`，清槽仅改 4b slot valid + 1b carried，消除 94b×256 载荷清槽 mux）；
   - 将 `s0_base` 送入 Unified FTQ-64，推进 `spec_q` 与投机 RAS，并更新 `prev_base_q <= s0_base`。
3. **S1（`r0_q`，Main FTB 4-Bank 1RW 同步读 & `self0` 捕获）**：
   - 单块读取 BTB-X **Main FTB**（`u_ftb1`，`2048 × 4 = 8192` 项，4-Bank 1RW，`512 × 432b` = 精确 `24 × sm12_hsrf_512x72_wm`，+0 宏）；
   - 若 `!r0_q.ah_v && ah_key_q.valid && (ah_key_q.key_base == r0_q.base)`，将本拍 SRAM 返回的 `ah_sram_raw` 捕获至 `self0_raw_q` 并置 `self0_v_q <= 1'b1`。
4. **S2（`r1_q`，终判、写 FTQ/元数据、`FastFill`、触发覆写）**：
   - 完成 `u_ftb1` 4 路比对；若 `!r1_q.ah_v && self0_v_q`，并行从 `self0_raw_q` 完成 1-block ahead 2 路 6 表 TAGE + 4 表 ITT 选路（`is_self0=1, prev_base=0`）；
   - 由 `u_ftb1` 的 2-bit `ctr` 充当基表完成 `resolve_ah_dir`、`eval` 与 Cut A2 平行比对，组装 `s2_meta` / `ah_meta` / `prev_base` 写入单 Bank `u_rf_rec[256]` 与单 Bank `u_rec[512]`；
   - 若 `d_valid && s2_ftb_hit && !r1_q.g.hit && fin.taken`，提出 **S2 `uFTB FastFill`** 写请求（当提交空闲 `!upd_en` 时写入 `u_ftb0`，保持严格单写口）。
5. **修复**：
   - `refetch` 时优先级 `pd_restore`（`bpu_pdq`）> 后端 `u_rf_rec[256]` > 架构状态直映 `arch_sr_q/arch_ex_fh_q/aras_q` 并递增 `epoch_q`。
6. **训练（`T0 → T1 → T2` 3 拍提交，纯 FF 写 SRAM，EXP-075 升级）**：
   - `bpu_ftb_brq` `T0` 弹队首并读出 `u_rec[512]` 与解码偏移后打 1 拍入 `train_t1_*_q`（`T0 → T1`）；
   - `T1` 拍做 WRBypass 查询、FTB 合并与 TAGE/ITT 写数据计算，写入写缓冲寄存器 `wb_*_q`（`T1 → T2`）；
   - `T2` 拍由纯寄存器直接驱动 `u_ftb1`、`u_ftb0`（同步镜像）、`u_ah_ex_tage` 与 `u_aitt` 的 SRAM 写口及读写银行仲裁（背靠背同项更新由 8 项 `WRBypass` 前递覆盖）。

## 2. 配置（`bpu_pkg` / `bpu_stage_pkg` / `bpu_types_pkg`，现行默认）

存储阵列与宏映射（TSMC 28nm HS LVT 1RW）：

| 阵列 | 逻辑规模 | 物理实现 / 1RW Bank | 真实 28nm 宏映射 |
| --- | --- | --- | --- |
| `u_ftb0` | `64 × 4 = 256` 项 | 单 Bank FF（`bpu_uftb.sv`，`1b valid + 12b tag + 94b BTB-X pay` = `107b/项`，W0/C0 预译码 + 仅清 valid/carried） | 标准单元 FF（约 `27.5k` FFs，较基线 `36.1k` 降 `-23.9%`） |
| `u_ftb1` | `2048 × 4 = 8192` 项 | 4-Bank 1RW，`512 × (4×108b=432b)`，`MASK_W=4`（零填充） | `4 × 6 = 24 × sm12_hsrf_512x72_wm`（**容量翻倍，+0 宏**） |
| `FarHi-16` | `16 × 18b` 高位 VA + `3b fold3` | 共享全相联 FF 池（`bpu_ftb_tab.sv`，RR 替换，S0/S2/T1 共享读） | 标准单元 FF（`356` FFs） |
| `u_ah_ex_tage` | 6 表 × `2048 sets × 2 ways × 4 槽 × 16b` | 6 × 4-Bank 1RW，`512 × 128b`，`MASK_W=128`（无 Base SRAM） | `6 × 4 × 2 = 48 × 512×72` |
| `u_aitt` | 4 表 × `512 × 52b` | 4 × 2-Bank 1RW，`256 × 52b`，`MASK_W=52` | `4 × 2 = 8 × 256×64` |
| `u_brq/u_rec` | `512 × 724b` (`ftb_rec_t`，`ftb_ent_t` 压缩 `223b → 108b`) | 奇偶 2-Bank 纯 `1RW`（`2 × 256×724b`，写优先，BRQ 冲突延 1 拍） | `2 × 6 = 12 × sm12_hsrf_256x140`（`−115b`/项） |
| `u_rf_rec` | `256 × 337b` (`bpu_rf_rec_t`) | 单 Bank 纯 `1RW`（`next_rf_valid` 读优先压制将被冲刷的 `d_valid` 写，0 拍额外延迟） | `3 × sm12_hsrf_256x140` |
| 历史 / RAS | `HR_BITS=256`，`ARCH_SR_W=200`，`EX_TN=6` | 单一 `ex_fh[3][6]` + `RAS_DEPTH=32` / `RASQ_N=64` | 标准单元 FF |

对应常量（均由 `trace-model/include/config.h` 经 `make cfg` 导出至 `ttg_cfg_pkg.sv`）：`BPU_FTB0_SETS = 64`、`BPU_FTB0_WAYS = 4`、`BPU_FTB0_TAGB = 12`、`BPU_FTB0_TGTB = 20`（uFTB）；`BPU_FTB1_SETS = 2048`、`BPU_FTB1_WAYS = 4`、`BPU_FTB1_BANKS = 4`、`BPU_FTB1_TAGB = 13`（Main FTB）；`BPU_FAR_HI_N = 16`（FarHi 池）；`EX_TAGE_N = 4096`、`EX_TAGE_WAYS = 2`、`EX_TN = 6`、`BPU_AH_TAGE_BANKS = 4`（ExBlockTage）；`FTB_ITT_N = 512`、`NITT = 4`、`BPU_ITT_BANKS = 2`（ITT）；`FTB_BRQ_N = 16`、`FTB_REC_N = 512`、`FTB_RF_REC_N = 256`；`BPU_WRB_N = 8`；`PQ_DEPTH = 32`（`bpu_pdq`）；`HR_BITS = 256`、`ARCH_SR_W = 200`（`bpu_spec.sv`）、`RAS_DEPTH = 32`、`RASQ_N = 64`。

SRAM 复位：`bpu_sram_1rw_banked` 有 `rst_n` 端口，复位期间把阵列扫成 `INIT`（`ttg_sram_1rw` 的 `INIT_SWEEP`），`u_rec` / `u_rf_rec`（`ttg_sram_1r1w`）同样，见 [common.md](common.md) 4.1 节。

## 3. 接口

| 方向 | 信号 | 含义 |
| --- | --- | --- |
| 入 | `clk`、`rst_n` | |
| 入 | `refetch`、`refetch_address`、`refetch_pd` | 全局重取指、地址、是否来自预译码冲刷 |
| 入 | `icache_read_ready` | 前端允许 S0 发射（`front_ctrl` 的 `bpu_icache_read_ready`） |
| 入 | `rf_valid`、`rf_blk`、`next_rf_blk`、`rf_type`、`rf_pc`、`rf_is_rvc` | 后端误预测修复：块号（读 `u_rf_rec`）、下一拍要读的块号（同步 SRAM 预读）、分支类别、pc |
| 入 | `pd_valid`、`pd_flush`、`pd_hn`（1 位：是否压 1 个历史符号）、`pd_hbits`（`HSYM_W` = 3 位）、`pd_ras_op / _val`、`pd_nb_valid / _pc` | 预译码检查结果（`front_pd_info`，寄存一拍）；假分支清槽用 `bpu_pdq` 队首的 `pd_base` |
| 入 | `upd_valid`、`base_pc`、`actual_dir`、`upd_is_rvc`、`br_type`、`target`、`pred_dir`、`alt_pred`、`pcpn`、`blk_id`（各 `[NCOMMIT]`） | 提交训练包 |
| 出 | `icache_read_valid`、`fetch_address` | S0 块（写 FTQ 的 `bpu_ptr`） |
| 出 | `override_valid`、`override_squash_n`、`hold_n` | S2 覆盖、要丢的块数、S1 里可能被丢的块数 |
| 出 | `s2_wr_req`、`s2_base_pc`、`predict_next_fetch_address`、`out_pred_dir`、`out_alt_pred`、`out_pcpn`、`out_blk_id` | S2 块写统一 FTQ（`s2_ptr`） |

## 4. 结构

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `bpu_pkg.sv` | 34 | 共享基础常量（分支类型、RAS 深度、块宽） |
| `bpu_stage_pkg.sv` | 274 | `NITT=4`、`ITT_EX_MAP`、256b 历史环、单一 `ex_fh[3][6]`（3-block ahead 键只存索引折叠 `ex_fh0_t = ex_fh[0]`）、`ah_dir_itt_t`、`blk_t`；共用函数：折叠历史循环左移 `rotl_const_ex` / `rotl_sym_ex`、FTB 组号 / 标签散列 `ftb_set_hash` / `ftb_tag_hash`、预译码清槽位置 `ftb_clr_pos`、代数 `fold3_u32` / `fold3_hi20` / `fold3_tgt20` / `fold3_hi12` / `hsym_pc_part` |
| `bpu_types_pkg.sv` | 654 | BTB-X 紧缩结构（`btbx_cond_slot_t` / `btbx_tail_slot_t` / `btbx_pay_t` / `ftb_ent_t` / `far_hi_state_t` / `ftb_upd_pre_t` / `ftb_far_eq_t`）、2-Way 6 表 3-block ahead ExTAGE / 4 表 ITT 类型、3-block ahead 索引 / 标签散列、`ah_ex_tage_select_slot`、`ftb_make_upd_pre`、`ftb_make_far_eq`、`ftb_upsert_branch`（含 4b/12b 尾槽条件分支救援、2 级 `min_c` 树、精确并行 `ent_changed` 与块级 `carried` 同步） |
| `bpu_sram_1rw_banked.sv` | 188 | 通用单口 Multi-Bank 1RW 同步 SRAM 封装（1 预测读 + 1 提交写 + `HOLD_RD0` + 可选 `clr_rd` / `rst_wr`） |
| `bpu_plru.sv` / `bpu_wrbypass.sv` | 99 + 107 | 提交期 per-set tree-PLRU 与 8 项双写源复用读口匹配 FF WRBypass CAM+Mem |
| `bpu_uftb.sv` | 241 | 64×4=256 项单 Bank BTB-X 紧凑 FF uFTB（`107b/项`，0 拍查，W0/C0 两拍预译码写/清槽，C1 仅清 valid+carried） |
| `bpu_ftb_tab.sv` | 355 | 纯 1RW SRAM Main FTB（`u_ftb1`，`2048×4` 4-Bank 1RW `108b/way` + 共享 `FarHi-16` 池 + 1 项 `FtbWrBuf` + 2 拍 `clr` 状态机 + 导出 `upd_new_ent_o`） |
| `bpu_ftb_ex_tage.sv` | 391 | 单套 2-Way 6 表 4-Bank 1RW 3-block ahead ExBlockTage（无 Base SRAM，`(tbl,sl,idx,way)` WRBypass，per-PC `use_alt`，双路并行 `uhi` 复位） |
| `bpu_ftb_itt.sv` | 152 | 单套 4 表 512 项 2-Bank 1RW Block-ITT（零 T0 读，无 WrBypass，3-bit `start_k` 防越界） |
| `bpu_ftb_arrays.sv` | 267 | 4 阵列容器（`u_ftb0` / `u_ftb1`+`FarHi-16` / `u_ah_ex_tage` / `u_aitt`）、uFTB W0/C0 寄存与单口 1RW Bank 仲裁 |
| `bpu_ftb_brq.sv` | 300 | 16 项提交分支队列 + 奇偶 2-Bank 512 项纯 1RW `u_rec` + `T0 → T1` 流水寄存器（含 T0 `upd_pre` 预计算） |
| `bpu_hist_vec.sv` / `bpu_spec.sv` | 96 + 380 | 256b 投机历史环 / 200b 架构移位器与投机/架构 RAS；`bpu_hist_vec` 的综合 / 仿真两种写法只在 `sym_n ≤ MAX_SYM` 时等价（[06 第 4 节](../06-equivalence-policy.md)），`bpu_spec` 的三个实例都是 `MAX_SYM = 1`、`sym_n = {3'd0, en}`，前提由构造保证 |
| `bpu_eval.sv` | 530 | S0（3-block ahead `ah_a1_raw_q` + `u_ftb0`）与 S2（`u_ftb1` + `self0` 并行评估、BTB-X `off12`/`FarHi-16` 解码、`T=0` `fold3` 代数拆解、`slot 3` 直出 `ras_val`、Cut A2、`fin_diff` 与元数据生成） |
| `bpu_ctl.sv` / `bpu_cmd.sv` | 49 + 94 | 3 级单块控制与历史/RAS/PC 下一拍命令（S2 覆盖当拍恢复） |
| `bpu_pdq.sv` | 65 | 32 项预译码检查点 FIFO |
| `bpu.sv` | 369 | 顶层：`A0 → A1 → S0 → S1 → S2` 流水、`self0` 捕获、`u_rf_rec[256]` 与外部兼容接口 |


## 5. 一拍内的数据流

- **A0 → S0**：`ah_a1_raw_q` 保持已在 `A0` 读出并稳定寄存的数据；`S0` 拍用当前 `spec_ex_fh` 与 `prev_base_q` 做 2-Way tag 比较（2 路并行 `hit0/hit1` 选路，无串行循环），`u_ftb0` 64 组 × 4 路并行读出后按 `resolve_ah_dir` 选中 4 槽方向并与 `g0` 求值合并。
- **S2**：`self0_raw_q` 仅使用寄存 FF 数据，与 `u_ftb1` 同步 1RW 宏读（`CLK→Q`）及 tag 比对**并行**完成 1-block ahead 2-Way 6 表 TAGE + 4 表 ITT 选路；若触发 `ovr`，当拍同步驱动 `u_spec` 检查点恢复、`ah_rd_en_eff` 重启 A0 并清 `r0_q`/`r1_q`/`ah_a1_raw_q`（原 `BPU_FAST_OVR=0` 的 1 拍 `ovr_pend_q` 解耦已于 2026-11-28 删除；若 `ovr → u_spec` / `ovr → A0` 成为瓶颈需重新实现）。
- **Train**：`T0 → T1 → T2` 三拍提交流水将 `u_rec` 宏读（`T0`）、WRBypass + `compute_commit_plan`（`T1`）与主 FTB1/ExTAGE/ITT SRAM 写口及读写银行仲裁（`T2`，纯 FF 驱动）彻底切分：`T0` 并行预计算 `upd_pre`（`set_idx`/`tag` 散列、纯 FF 的 `off12_val` 39-bit 相对偏移与 18-bit `is_far_upd`）寄存进 `train_t1_pre_q`；`T1` 零门延迟直驱 `u_ftb1/u_wrb` CAM，并行完成 `FarHi-16` 高位匹配 + 12-bit 尾槽条件分支救援与精确 `ent_changed`（替代 108-bit `ftb_ent_payload_eq`），`u_wrb` 写口直接复用读口 `rd_match` 独热掩码，彻底消除 T1 后端长链。

## 6. 关键路径与深度（面积与综合实测）

在 `eda` 集群上使用 `main` 合入的 `EXP-071` 四层快速 PPA 工具链（`fast_ppa.sh`，TSMC 28nm HPC+ LVT + 真实 `TEM5N28HPCPLVTA` 1RW SRAM 宏，`clk=0.65 ns`、`unc=0.05 ns`、`io=0.12 ns`）实测，并与 `main`（`6c42731`）基线同口径对比：

### 6.1 Tier 0-elab（`yosys-slang` 仅展开层次）

| 配置 / 模块 | Time(s) | Macros | MacroArea | SRAM_ns | Fallback | 宏构成 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `main` `bpu`（基线） | 4.15 | 180 | 2,019,486.8 | — | 0 | — |
| `rtl/fe-2ahead` `bpu` | 3.93 | **101** | **1,444,148.0** | 0.359 | 0 | `8× 256×64` + `6× 256×72` + `87× 512×72` |
| `main` `front_top`（基线） | 5.39 | 436 | 3,495,845.1 | — | 0 | — |
| `rtl/fe-2ahead` `front_top`（32 KiB ICache） | 5.12 | **357** | **2,920,506.3** | 0.359 | 0 | 同上 + `256× 64×64`（ICache） |

### 6.2 Tier 1（`Yosys + buf_high_fanout + PrimeTime` Real STA，`PT_LINK_STATUS=1`、`mem_v2=0`、`fb_bb=0`、`unmapped_std=0`）

| 模块 / 配置 | Macros | Logic+FF Area | Macro Area | Total Area (vs `main`) | `WNS_total` / `WNS_r2r` | `Fmax_T1` (vs `main`) | 关键路径与说明 |
| --- | ---: | ---: | ---: | ---: | --- | ---: | --- |
| `main` `bpu`（`6c42731`） | 180 | 485,006.9 | 2,019,486.8 | 2,504,493.7 | `−1.99` / `−1.99` | `0.379 GHz` | 61 级，`2.46 ns`，`u_brq.u_rec -> u_ftb1.../A[0]` |
| **`fe-2ahead` `bpu`（`FAST_OVR=1`）** | **100** | 643,098.0 | 1,428,965.0 | **2,072,062.9 (`−17.3%`)** | **`−1.75` / `−1.75`** | **`0.417 GHz` (`+10.0%`)** | 55 级，`2.22 ns`，`FF -> u_ftb1.../A[0]`（`opt_clean` 省 1 颗 `512×72`） |
| `fe-2ahead` `bpu`（`FAST_OVR=0` 对照） | 100 | 644,553.5 | 1,428,965.0 | 2,073,518.5 (`−17.2%`) | `−1.75` / `−1.75` | `0.417 GHz` (`+10.0%`) | 55 级，`2.23 ns`，与 `FAST_OVR=1` 同路径/同 WNS |
| `main` `front_top`（`6c42731`，32 KiB ICache） | 436 | 876,338.6 | 3,495,845.0 | 4,372,183.6 | `−2.64` / `−2.13` | `0.304 GHz` | 92 级，`reg2reg −2.62` 至 `u_icache.u_arr` |
| **`fe-2ahead` `front_top`（`FAST_OVR=1`，32 KiB ICache，已被 64 KiB 2 级 ICache 取代，现值见 [icache.md](icache.md) 6.1）** | **356** | 1,050,453.6 | 2,905,323.2 | **3,955,776.8 (`−9.5%`)** | **`−2.59` / `−1.90`** | **`0.309 GHz` (`+1.6%`)** | 92 级，`reg2reg −2.54` 至 `u_icache.u_arr` |

- **结论**：
  1. **面积显著下降**：去掉第二套预测器（`u_aftb` / `u_s2_tage` / `u_s2_itt` / `u_atage`）后，即使 `u_ftb0` 从 `16×4` FF 扩展为 `64×4=256` 紧凑 FF（`Logic+FF` 增加约 `158k`），SRAM 宏从 `180` 颗降至 `100` 颗（`Macro Area` 减少 `590.5k`，`-29.2%`），`bpu` 总面积净降 **`-432.4k`（`-17.3%`）**，`front_top` 总面积净降 **`-416.4k`（`-9.5%`）**。
  2. **时序/主频优于 `main`**：受益于 `T0 → T1` 提交流水切断 `u_brq.u_rec -> u_ftb1` 跨宏提交长路，`bpu` Tier 1 `WNS` 从 `−1.99 ns` 改善至 `−1.75 ns`（按 `EXP-071` 标定系数 `Fmax_GT/Fmax_T1 = 1.65` 折算约 `0.688 GHz`，按 `main bpu` 比值 `1.75` 折算约 `0.729 GHz`），`front_top` 的全局 `reg->reg WNS` 由 `−2.13 ns` 改善至 `−1.90 ns`，瓶颈仍在 `u_icache.u_arr`（`satp` / data SRAM 地址多路复用），`u_bpu` 未拖慢前端主频。
  3. **`BPU_FAST_OVR=1` 无时序/面积惩罚**：`FAST_OVR=1` 与 `FAST_OVR=0` A/B 对照的 `WNS` 完全一致（均为 `−1.75 ns`、55 级至 `u_ftb1.../A[0]`），可无额外代价保留 0 气泡 fast-override（少 1 拍 `ovr_pend` 气泡）。

## 7. 与模型的差异

- `u_ftb1`（`2048×4=8192`，`108b/way`）与 `u_ftb0`（单 Bank `64×4=256`，`107b/项`）均采用 BTB-X 紧凑载荷（块级 1b `carried` + Slot 0..2 `off12` + Slot 3 `tgt20+is_far+far_idx4`）加共享 `FarHi-16` 池，模型（`trace-model` `BpuFtb.h` / `BPU_pipe.h`）与 RTL 逐位同构、S0/S2 解码与 W0/C0→W1/C1 两拍写/清槽语义完全逐拍一致。
- S2 覆盖固定为快速覆盖（原 `BPU_FAST_OVR = 1`；2026-11-28 删开关）。模型与 RTL 默认配置一致，无实验开关残留，`fm_gate.sh` 78/78 与 Linux 26 窗 PT/UP 严格逐拍等价。

## 8. 验证

- **静态检查与编码规范**：
  - `python3 harness/tools/svlint.py rtl/frontend/bpu/*.sv`：`0` errors。
  - `bash scripts/lint.sh rtl/frontend/bpu`：`lint ok (19 files, 1 dirs)`。
  - `bash scripts/lint_chip.sh`：`lint_chip: 0 warnings/errors (build/lint_chip.txt)`。
- **架构与逐拍等价门禁（对齐 `trace-model-fe-2ahead`）**：
  - `SOC_FM=1` 编译 `core_tb` 后运行 `JOBS=12 bash scripts/fm_gate.sh`：**`PASS 77 FAIL 0 SKIP 0`**，周期对 `scripts/ref_cycles.txt`（模型默认配置 = RTL 配置，a8ceec2 重新生成）0 处不同。
- **综合与时序验证（`eda` 集群）**：
  - `Tier 0-elab`（`compute-node`，`mode=real`）：`bpu` `101` macros、`front_top` `357` macros，`Fallback=0`。
  - `Tier 1`（`compute-node`/`compute-node`，`clk=0.65 ns`、`mode=real`）：`t1_bpu_fovr1`、`t1_bpu_fovr0`、`t1_ft` 三组均 `PT_LINK_STATUS=1`、`mem_v2=0`、`fb_bb=0`、`unmapped_std=0`（产物位于 NFS `$CLUSTER_DATA_DIR/fe2ah_ppa_out/`）。

- **待补**：后续若需确认精准 DC `compile_ultra` 签核面积与频率（含线负载与多级地址树拆分对 `u_ftb1.../A[0]` `0.97 ns` 末级扇出的收敛效果），可进一步在 `eda` 集群跑 `Tier 2a`/`Tier 3` 综合及 Linux 26 窗 / SPEC06 全量评估。

## 9. 参数与开关速查

- 无开关（`BPU_FAST_OVR` 2026-11-28 删除，`BPU_BTBX_*` 实验开关随 `btbx_8k_u256_opt` 落地一并清除，固定为唯一默认配置）。
- 尺寸常量见第 2 节。

## 10. 变更记录
- 2026-12-14（BTB-X T1 0-Cycle 外科切链）：针对 8 核 `bpu` DC 暴露的 `u_brq/train_t1_rc_q[base] → u_arrays/u_ftb1/u_wrb/data_q` 后台训练长链，实施 4 刀严格 0 周期纯 RTL 切链：① `bpu_ftb_brq.sv` T0 预计算 `ftb_upd_pre_t`（`off12_val` 仅用 FF `q_head.pc/target` 与 `u_rec` SRAM 完全并行，`set_idx`/`tag`/`is_far_upd` 紧接 `rc.base` 并行于原 38b `carried` 比较）寄存至 `train_t1_pre_q`，T1 零门延迟直驱 `u_wrb` CAM 与 `u_plru`；② `bpu_types_pkg.sv::ftb_upsert_branch` 将尾槽条件分支救援的 38b 加 + 39b 减 + 28b 比较拆解为 `bpu_ftb_tab.sv` 并行 FF `far_hi_q` 三值预比对 + 4b/12b 减法，并将 4 路 `min_c` 淘汰改 2 级平衡树；③ 在 `ftb_upsert_branch` 并行产出精确 1-bit `ent_changed`（与 `!ftb_ent_payload_eq(new_ent, cur_ent)` 100% 逐位等价，且在救援/新分配分支恒为 1 彻底脱离数据路径），切断 108-bit 比较器串联；④ `bpu_wrbypass.sv` 升级为双写源复用读口 `rd_match` 独热向量（`wr0` 复用 `rd_key` 匹配、`wr1` 并行匹配 `clr_key`），彻底消除 `new_ftb_wr` 后的 24-bit 写口 CAM 与优先编码器。
- 2026-12-11（审计 3A 零周期时序清理）：① `bpu_ftb_tab.sv` 删 `u_wrb` 命中后冗余的 `wrb_ent.tag == upd_tg` 比较；② `bpu_ftb_ex_tage.sv` 利用 `wrb_q` 键唯一性（附 SVA），将 13 处串行 `wrb_lookup` 合并为共享 `upd_sl` / `(tbl, row)` 比较的并行独热 OR-mux（provider 直接复用 6×2 结果，`wrb_d` 更新并行复用匹配掩码），并将 6 级串行空表扫描替换为 `ttg_pick_k #(.N(6), .K(2))`（全零周期变化）。
- 2026-12-08：修复 `bpu_spec.sv::arch_to_hist` 中 `h.ring[HR_PTR_W'(0) - HR_PTR_W'(1) - HR_PTR_W'(k)]` 全有符号位宽转换导致的 IEEE 1800-2017 §6.24.1 语义分歧（`k = 0..127` 求值为负越界，Yosys `read_slang` / 严格综合前端静默丢弃 `h.ring[255:128]` 写入而 Verilator 按无符号回绕），改为显式非负索引 `h.ring[HR_BITS - 1 - k] = a.sr[k]`（Verilator 0 周期差，综合与仿真语义严格等价）。
- 2026-12-06（EXP-087 Wave 8 `bpu` + 前端预译码 8 刀时序收敛，同步 `trace-model` `BpuFtb.h` / `BPU_pipe.h`）：① `bpu_eval.sv`（0 周期）：S0 复用 S2 `T=0` 预计算 `s0_pc_off` / `s0_hsym_pc_off` / `s0_ras_*` + 并行 4 槽评估（切断 `u_ftb0` 后 64b 加法与 `hsym_of` XOR 树）；② `bpu_uftb.sv`（0 周期）：S0 读口改 4 路并行 `rd_w_match` + `ttg_first_set` + `ttg_onehot_mux`；③ `bpu_spec.sv`（0 周期）：`u_n1_ck` 脱离 `h_mode`/`ovr` 直接基于 FF `hist_restore(spec_q, h_ck)` 并行计算，`s_d1_ck`/`s_d1_ar` 并行计算，末尾仅留 2:1 mux 接 `ovr`/`rep_ok`；④ `bpu_ftb_arrays.sv`（同步 `BPU_pipe.h` / `BpuFtb.h`）：`u_ftb0` 写口增 1 拍寄存 `uftb_wr_*_q`（与 `tage_update_v_q` 对齐，切断 `u_ftb1 → u_ftb0`）；⑤ `bpu.sv` + `bpu_cmd.sv`（0 周期）：`u_rf_rec` 后 64b 减法改为 `T=0` 38b Sv39 预计算相等比较，`bpu_cmd` 的 `hr_ck`/`rr_ck` 不再等 `rep_ok`；⑥ `bpu_ftb_brq.sv`（0 周期）：64b `block_bnd`/减法改 27b 同页 + 11b 页内差，`train_t1_*_q` 改由 `if (do_pop)` 使能消除 1000+ FF 扇出。SMIC 12nm 1.5 GHz（`0.667 ns`, `dc-ultra-fast`, `real`）DC：`bpu` WNS **`−0.62 → −0.37 ns`**（CPL `1.23 → 0.98 ns` +26% Fmax，TNS `−35,075 → −20,286` **−42.2%**，面积 `735.4k → 737.3k µm²` +0.26%），SPEC06 386 点 **`2.3274 → 2.3263 (−0.05%)`**，`fm_gate` 78/78、`soc_gate` 8/8、Linux 26/26 PASS。
- 2026-11-30（EXP-075 前端 `fe_mega` 时序优化）：① 主 FTB1/ExTAGE/ITT 训练写全流水化至 T2（`bpu_ftb_arrays.sv` / `bpu_ftb_tab.sv` / `bpu.sv`），T1 仅做 WRBypass 查询与合并写进写缓冲寄存器 `wb_*_q`，T2 由纯寄存器驱动 SRAM 写口与读-写银行仲裁（同步 `trace-model` `BpuFtb.h` / `BPU_pipe.h`）；② `bpu_eval.sv` 与 `bpu_spec.sv` 预计算恢复历史候选并切分 `bpu_ftb_brq.sv` / `bpu_pdq.sv`；③ `bpu_types_pkg.sv` / `bpu_stage_pkg.sv` 收窄前端 PC/target 位宽至 Sv39 有效位（39/40 位）。验证：`lint_chip` 0、`fm_gate` 77/77（0 周期差）、Linux 26/26 窗 PT/UP 全等。
- 2026-11-29 清理 F：`bpu_spec` 的投机 RAS 写覆盖层 `rov_t` 由 3 槽收为 1 槽（`w` / `idx` / `val` / `nos` 不再是数组）：每条路径（`s_old`、`s_d1`、`s_q1`）只做一次 `do_op`、至多写一槽（原来 `s_q1` 写槽 2，其余写槽 0，槽 1 清理 C 起无人写），`do_op` 去掉 `slot` 参数；随机对拍 `tests/fe_clean_f/run.sh spec`（逐拍比较输出、`rp_q`、`aras_q`、`spec_q` 和 64 项 `st_q / nos_q`）（周期不变）。
- 2026-11-29 清理 E：改名 `ptab_write_enable` → `s2_wr_req`、`ptab_base_pc` → `s2_base_pc`（S2 块写统一 FTQ；`front_pred_path` 里对应 `bpu_s2_wr_req` / `bpu_s2_base_pc`）（只改名字，周期不变）。
- 2026-11-29 清理 D：去重（周期不变）。`bpu_uftb` / `bpu_ftb_tab` 各自的 `set_idx` / `norm_tag` 合为 `bpu_stage_pkg::ftb_set_hash` / `ftb_tag_hash`（宽度作参数，调用处截位），两处预译码清槽的 `clr_car / clr_vok / clr_off` 合为 `ftb_clr_pos`；逐槽清除循环未合并（`u_ftb0` 是 `uftb_ent_t` 原地改整组，`u_ftb1` 是 `ftb_ent_t` 取出单项并记路号，类型和结构都不同）。`make_ah_ex_tage_index` / `make_ah_itt_index` 改为调用共用散列核 `ah_idx_hash` / `ah_tag_hash` / `ah_tag_salt`；`bpu.sv` 的读发起不再传占位参数，改用只算索引的 `ah_ex_tage_idx` / `ah_itt_idx`（读索引的 `w` / `tag` 字段原本无人读，现为 0），`ah_rd_ex_fh_eff`（整个 `ex_fh_t`）收为 `ah_rd_key_fh`（`ex_fh0_t`）。`bpu_hist_vec` 的 `rotl_const_ex` / `rotl_sym_ex` 与 `bpu_spec` 的 `arch_rotl_*` 逐字相同，移入 `bpu_stage_pkg` 一份（函数体未改，`bpu_hist_vec` 两种写法的形式等价不受影响，未重证；`-DSYNTHESIS` 下新旧 `bpu_hist_vec` 随机对拍 0 差）。`bpu_spec::arch_push_vec` 与 `bpu_hist_vec` 综合写法的折叠更新核心仍是两份：合并要改动已证明等价的综合写法（宽度 3·MAX_SYM 对 24、出位来源环对移位器），需重做形式证明，本轮不做。随机对拍（旧函数副本对新函数，100 万组）0 差。
- 2026-11-29：文档补记 uFTB 目标高位的重拼规则；模型 `s0_lookup_with_ah` 改成与之一致（trace-model 侧修复，RTL 未改），Linux s04 / s12 窗口 RTL 与模型指纹全等。
- 2026-11-29 清理 C：删 EXP-051 2-taken 双块残留（EXP-070 起不再产生）：`bpu.sv` 的 `pair_valid / pair_addr2 / pair_a_len / pair_b_len`、`ptab_is_pair / ptab_base_b / ptab_a_len` 输出（原恒 0）与 `pd_ras_op2 / pd_ras_val2 / pd_nb_base` 输入，`clr_base_eff` 改为直接用 `pd_base`（`pd_nb_base` 恒 0）；`pd_hn` / `hr_push_n` 由 2 位收为 1 位、`pd_hbits` / `hr_push_bits` 由 6 位收为 `HSYM_W` 位；`bpu_cmd` 删 `rr_op2 / rr_val2`；`bpu_spec` 删第二个 `do_op`（槽 1），`pack_syms` 收为单符号 `pack_sym`，`u_r1_ck` 由 `MAX_SYM = 2` 改为 1，删 `hr_push_n ≤ 2` 的 SVA（单符号时 `bpu_hist_vec` 前提恒成立）（周期不变）。
- 2026-11-28 清理：删 `BPU_FAST_OVR`（只取过 1）及慢覆盖状态 `ovr_pend_q` / `ovr_ck_q` / `ovr_out_q` / `ovr_base_q` / `issue_no_ovr`、`bpu_ctl.ovr_pend`、`bpu_cmd` 的 `ovr_pend / ovr_ck / ovr_out` 口与 `act_*` 选择、`bpu_spec.ovr` 口与恒假三目；3-block ahead 键的折叠历史只存 `k = 0` 片（新类型 `ex_fh0_t`，`ah_key_q` / `ah_a1_raw_q` / `r0_q` / `r1_q` / `ftb_rec_t`（`u_rec` SRAM 宽度 −144 位）/ `train_t1_rc_q` 各少 144 位，原 `[2:1]` 片只写不读）；删 `bpu_ftb_tab.clr_hold_valid_q`（只写不读）、包内死项 `bpu_pkg::PC_W / BANK_W`、`bpu_stage_pkg::LANE_W / hist_push / hist_push_sym / ras_push / ras_pop`，`u_rf_rec` / `u_rec` 不再显式传 `WRITE_FIRST`（`ttg_sram_1r1w` 固定写优先）；删不起作用的 `UNUSED*` 豁免，`bpu.sv` 的 `unused_ok` 汇点去掉其实有读者的项（只留 `upd_pc`、`next_rf_blk` 高位）（周期不变；第 4 节 `u_rec` 宏数未重测）。
- 2026-11-28（`rtl/fe-2ahead`）：基于 `main`（`6c42731` Clean BPU v11 + EXP-071 快速 PPA 工具链）重构为 **Pure Single-Set Unified 3-block ahead BPU**，修复 `bpu.sv` `u_spec.issue` 在 `BPU_FAST_OVR=1` 下的 override 门控后通过 `lint`/`lint_chip`/77 程序 `fm_gate`（0 周期差），并在 `eda` 集群完成 `Tier 0-elab` 与 `Tier 1` 实测（含 `BPU_FAST_OVR=0` A/B 对照与 `front_top` 整前端综合）。
- 2026-11-28（`rtl/fe-2ahead`）：文档按 TEMPLATE 十节重排（新增第 2 节常量表、第 3 节端口表、文件行数），补 SRAM 复位清零说明，门禁改为对 `scripts/ref_cycles.txt`；`front_top` 的 32 KiB ICache 数字标为已被取代。
