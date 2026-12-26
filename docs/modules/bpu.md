---
module: bpu
area: frontend
rtl: rtl/frontend/bpu
model: trace-model (`exp/s1a-extage-rtl @ a54db9c`) front-end/BPU/BpuExTage.h、BpuFtb.h、BpuFtb.cpp、BPU_pipe.h（调度单元 `front.core.bpu_pipe`，类 `BpuPipe`，Unified S3 Late-Override + 3-Block Ahead FTB + Area-Saver Smart-uFTB：`Compact 2-Slot uFTB 256 (32×8w, 88b/e, EXCL3 2b-SRRIP, SEL=1)` + `AFTB 4096 (512×8w 1-Bank 1RW, AFTB_PRIO=1)` + `Main FTB 8192` BTB-X + **S1a `Skew-TAGE` Folded 2-Slot 2-Bank WW (`24×1024×32_wm`)** + `ITT 4t` + `BackTAGE 4t` + `Compact SC 8m` + `LoopPredHw 64e`）
status: S1a（`rtl/s1a-extage-rtl`，对齐 `exp/s1a-extage-rtl @ a54db9c`：`u_ah_ex_tage` Folded 2-Slot + 2-Bank 逐表 Write-Wins，`24×1024×32_wm` 替代 `48×512×72_wm`；`fm_gate` 91/91 `cycle_diffs=0`、`s1a_extage_eq` 5/5 含 3/3 FI + 既有 3 套 BPU eq 全过、全量 446/446 SPEC06 `−0.136%`）
depth: 12nm 商用工艺 1.5 GHz (`0.667 ns`, `ULVT=0`, `real` SRAM, `TEST1=0/RME=0`)：① S1a `bpu_ftb_ex_tage` 独立 4C 标准 `compile_ultra` DC：`DC_LINK_STATUS=1`、**`24` 颗 `1024×32_wm`**（原 `48` 颗 `512×72_wm`，`−24` 宏）、总面积 **`151.77k µm²`**（vs 归档 `301.63k µm²` 净省 **`−149.86k µm²` / `−49.7%`**）、WNS **`−0.09 ns`**（CPL `0.68 ns`, r2r `−0.09 ns`, TNS `−89.79 ns`）、**DRC `0/0`**；② 前期整模块 `bpu` Wave 8 `W8-B`（Tier 2c 8C）：WNS `−0.3599 ns` / r2r CPL `0.9646 ns` / DRC `0/0`（整块 `bpu` 宏数由 `126 → 102`、`core_tile 279 → 255`、全片 `423 → 399`，待合批后统一复跑整块 `bpu` DC），见第 6.1 节
---

# bpu 设计文档（Unified S3 Late-Override 3-block ahead BPU）

> **2026-12-26 S1a（`rtl/s1a-extage-rtl`：`u_ah_ex_tage` Folded 2-Slot + 2-Bank 逐表 Write-Wins，`24×1024×32_wm` 替代 `48×512×72_wm`）**：
> - 将主 3-block ahead 方向预测器 `u_ah_ex_tage` 由 4 物理槽 × 4-Bank 1RW（`48 × sm12_hsrf_512x72_wm`，`301.63k µm²`）重构为 **Folded 2-Slot（`BPU_EX_TAGE_SLOTS = 2`）+ 2-Bank 逐表逐路 Write-Wins（`BPU_EX_TAGE_BANKS = 2`）**，精确映射为 **`24 × sm12_hssram_1024x32_wm`** 现成 12nm 1RW 宏（零新 VMC 宏依赖，DC 实测单块净省 **`−149.86k µm²` / `−49.7%`**）；
> - **槽位折叠映射**：4 个逻辑 FTB 槽位 `k ∈ {0..3}` 折叠至 2 个物理槽 `phys_sl = (k & 1) ^ path_bit`（`self0` 时 `path_bit = 0`），逻辑槽 `2/3` 翻转 11-bit tag 最高位（`tag[10] ^= (k >= 2)`，在 `bpu_eval` 中为编译期常数异或，0 额外逻辑级数，并使 `ah_a1_raw_q` 与 `self0_raw_q` 中的 `ex_tage_raw` 寄存器直接减半 `−816` FF）；
> - **2-Bank 逐表 Write-Wins 1RW**：写更新拥有绝对优先权（0% 写丢弃、0 WrBuf），当拍写 `(t, w, bank)` 压制同 `(t, w, bank)` 读请求（`rd_sup0/1`），非综合 `assert property` 严格校验 1RW `!(re && we)` 与 `!(wr && rst)`；
> - **整核与全片宏数更新**：`u_ah_ex_tage` `48 → 24` 宏（`−24`）、`bpu` `126 → 102` 宏、`core_tile` `279 → 255` 宏、全片 `chip_top` `423 → 399` 宏。

> **2026-12-25 Wave 8 `W8-B`（`rtl/w8b-bpu`：严格 0 周期 4 刀纯 RTL 关键路径切分 — `C2a` / `C2c` / `C2b` + `#100` `bpu_sc_hist`）**：
> - **`C2a`（`bpu.sv`：`u_rf_rec` `head` 分拍纯 FF 影子阵列）**：新增 `256 × 10b` 纯 FF 影子阵列 `rf_head_arr_q`（与 `u_rf_rec` 同步 1RW 写）+ `16 × 10b` 一级读寄存 `rf_head_b_q`（Cycle T-1 仅以 `next_rf_blk[7:4]` 做 16:1 选路，Cycle T 以纯 FF `rf_blk[3:0]` 做 16:1 选路驱动 `u_cmd.rf_ck_rec.h.head`），将 `370 ps` `256×140` 1RW SRAM `CK→Q` 彻底移出 `u_spec/u_r1_ck`（540 ps 1024b 环多路复用器）恢复路径；附非综合 SVA 逐拍断言 `rf_head_sel === rf_rc.ck.head`；
> - **`C2c`（`bpu_types_pkg.sv` / `bpu_s2_late_eval.sv` / `bpu.sv`：`can_skip_mask` 迁入 S3 + 并行 `after_win`）**：将 49 级 S2 末端的 16 位 `can_skip_mask` 计算迁移至 S3 纯 FF 组合函数 `bpu_s3_can_skip_mask(r_s3_q)`，`s3_blk_t` 删 16b `can_skip_mask` 改存 4b `s3_in_rng` + 4b `s3_final_dir`（净省 `−8` FF，零 64b PC 解码与 16:1 mux），并在 `bpu_s2_late_eval` 以等价恒等式 `after_win = |(s3_slot_tk_pre & off_gt[k])` 切断 `s3_win → after_win → final_dir / lp_upd` 串联；
> - **`C2b`（`bpu_spec.sv`：`u_q1` 写死 `sym_n=1` + 提升 `g0_h_en` 至末级 mux）**：利用 `issue == 1 ⇒ !refetch && h_mode != M_CK ⇒ spec_early === spec_q`（附非综合 SVA 断言），将 `u_q1` 写死为 `sym_n=4'd1`、`d=pack_sym(1'b1, g0_h_bits)`，把晚到的 `g0_h_en` 直接提升至末级 `use_q1 = !refetch && issue && g0_h_en`（省去 `u_q1` 内部 1,024b 环使能扇出与 1 级 mux）；
> - **`#100`（`bpu_sc_hist.sv`：`push_scalar_blk` `imli` 2 级 Pair-A/Pair-B 并行 MUX + 外置 `use_s0`）**：以位译码 `act[3:0]` + 2 级 `(inc[1:0], inc[3:2])` 并行 MUX3 树 + 2 位全加 `inc_after` 取代 4b 计数加法器与 5:1 `case`，并利用 `use_s0` 与 `use_s2_ovr` 互斥将 `s0_sc_next` 置于末级单 2:1 mux。

> **2026-12-20 Wave 4 W4-2（`rtl/w4a-fe-ftq`：0 周期 S2 `bpu_eval` / `bpu_sc_hist` / `bpu_spec` 关键路径切分）**：
> - `bpu_eval.sv`：S2 Stage 3 复用与 Path A 同构的纯 FTB 槽位预排序 `s2_ord[0..3]` / `s2_lt_ord[0..5]`（与 `self0` `eff_di` 并行），替代原串行 4×4 偏移比较与 `sc_make_blk_hist`（将 `s2_blk_hist` 与 `s2_win` 从串行改为全并行，并直接按 `s2_ord` 索引 `fin`/`fin_diff`）；
> - `bpu_sc_hist.sv`：将 S2 覆盖（`r1_sc_ck + s2_blk_hist`）与 S3 覆盖（`s3_sc_ck + s3_blk_hist`）的 `push_scalar_blk` 并行计算，把 `sc_ovr` 移至末级 2:1 mux；
> - `bpu_spec.sv`：将 `spec_n1_ck1` / `spec_q1` / `spec_r1_*` 展平为末级并行选择，消除 `spec_n1_ck1 -> spec_n1 -> spec_non_q1 -> spec_d` 四级级联 2:1 mux。

> **2026-12-19 EXP-109（`rtl/bpu-ftq-train`：BPU 饱和命中免训练 + 单路 `train_ptr` 接入）**：
> - `bpu_s2_late_eval` 计算 4 槽严格饱和免训练掩码（FTB1 命中 + 槽计数器饱和 + ExTAGE 饱和且 `alt` 分歧时 `u==3` + BackTAGE 饱和 + SC `!low_conf && pred==dir` + `!loop_upd.valid` + ITTAGE `conf==3 && u==1`），展为 16 位 `can_skip_mask` 随纯 FF `r_s3_q` 于 S3 经 `fe2ftq_s2.s3_valid/s3_can_skip_mask` 写入 FTQ；
> - 彻底删除 `out_alt_pred[16]`、`out_pcpn[16][3]`、`ftb_br_upd_t.{alt_pred, pcpn}` 及 8 路提交输入端口，改为单分支/拍 `train_*` + 单块/拍 `arch_*`；
> - `bpu_ftb_brq` 由 16 项 8 路并行入队 FIFO 收缩为 4 项单路 T0 缓冲（0 8 路前缀和/16×8 独热 mux）；`bpu_spec` 架构历史更新由 0..8 符号 24 位桶形移位器收缩为 0/1 符号 3 位移位、`aras` 由 3 级 Kogge-Stone 8 路并行前缀树收缩为单 op 压栈/弹栈；`bpu_sc_hist` 架构标量更新由 8 路并行压缩收缩为单分支 `push_scalar_one`。

> - 12nm 商用工艺 9T DC A/B（`dc-ultra`, `clk=0.65 ns`, 4C, `real` SRAM, `ULVT=0`）：`main` `919,274.5 µm²` (stdcell `181,068.6 µm²`) / arrival `0.99 ns` / WNS `-0.41 ns` / TNS `-14,735.1 ns` → **EXP-109 `911,019.0 µm²` (`-8,255.5 µm²`, stdcell `172,813.2 µm²`, `-4.6%`) / arrival `0.99 ns` (0 ps 退化) / WNS `-0.42 ns` / TNS `-13,982.0 ns` (`+753.0 ns`)**。

> **2026-12-16 Unified S3 Late-Override BPU（`rtl/bpu-late-s3`，对齐 `trace-model-bpu-s3-g2 @ 1266aaa`）**：
> 在保留单套 3-block ahead BTB-X 架构、`u_ftb1`（`2048×4` 4-Bank 1RW）与 `bpu_eval` S2 零扰动的前提下，统一扩展 `HR_BITS = 1024`（`ARCH_SR_W = 704`）全局历史环并落地四项协同预测器（100% 纯同步 `1RW` SRAM，`95 + 19 = 114` 宏）：
> - **`BPU_SKEW_TAGE`（+0 宏、+0 `u_rec` 位）**：`u_ah_ex_tage` 按路拆分为 2 路独立 4-Bank `512×64b` 1RW（仍精确 `48×512×72` 宏），Way-1 使用可逆双射偏斜索引 `ex_tage_skew_idx1(wk, idx0, t)` 与按路独立 `bank_busy` / `sup_mask_w[2]`。
> - **`BackTAGE 4t`（+8 宏：`8×512×72_wm`）**：长历史 `L={80,180,360,700}`、`512×2w`、`12b tag + 3b cnt + 2b u = 17b/槽`；S0 预测优先读 → S1 紧接 SRAM Q 完成 12b tag 比对与 4 表选路并锁存 `s2_bt_pre_q` → S2 `pol=2` 仲裁；训练走 8 项 per-table WRBypass + 4 项 `WrBuf` FIFO（空闲 S0 拍写回，显式丢弃）与延后 `uhi` 复位。
> - **`Compact SC 8m`（+8 宏：`1×512×72_wm` + `7×256×64_wm`）**：融合 3×4w Bias（1 宏）+ 6 特征表 `G0/G1/G2/C0/I0/BlkLHT0`（6 宏，2 列/行打包 `256×40b`）+ `BW0`（1 宏，`256×40b` 奇偶反相初值映射）+ `64×10b` FF `spec/arch_blk_lht`（3 点 O(1) 回退，0 份 640b 快照）；5 位静态计数器（0 `wt_*_q`），S1 3:2 Wallace CSA 预归约 7 表部分和 `s2_sc_psum{0,1}_q` 与 16 路 3-Bias 预和 `s2_sc_bsum_q`；S2 仅做 16:1 选路 + 单 10b 加法 + 并行有符号区间比较（`-T < lsum < T`，无 `abs()` CPA）；训练走 `Q=4` 1RW RMW 队列 + 2 位/槽 S2 预过滤（0 `u_sc_meta`、0 SC WRBypass CAM）与严格独热三段纯 FF RMW 流水（`Read → Latch 50b rmw_cmp_wt_q → Compute(CSA) → Write rmw_wb_q`，彻底切断半周期 SRAM Q 后 10 项加法与同拍 SRAM→SRAM 路径）。
> - **`LoopPredHw 64e`（+0 宏、+0 `u_rec`/`u_rf_rec` 位）**：`64` 项（`16×4`）架构基表 FF + 直接索引 `64` 项投机叠加 `ovl_v[64]/spec_iter[64]/inf_cnt[64]`（0 CAM、0 LRU、`refetch` 单拍 O(1) 清 `ovl_v`）；提交训练复用 `BRQ T1` 纯 FF 单分支/拍通道（`upd_en && BR_DIRECT`），投机更新移至 S3 由纯 FF `r_s3_q.lp_upd` 驱动并带 1 拍 S3→S2 旁路（S2 `bpu_s2_late_eval` 全 4 槽并行、0 14b 加法器）；S2 最高优先级 `L_hw > SC > BackTAGE > S2` 锁存纯 FF `r_s3_q`，S3 由纯 FF `r_s3_q.s3_ovr` 触发原地修补 `FTQ[s2_ptr-1]`、`1` 拍 `pd_must_wait` 门控、单写口写 `u_rec[512]` 与 O(1) 历史恢复，0 ICache/InstFIFO 回滚。
> - **`u_spec` 关键路径保护（`1024b` 环零回退）**：`bpu_hist_vec`（`MAX_SYM=1`）将 `h.head` 2 级 `(5→32)×(5→32)` 独热译码与 `ob` 读取 / 折叠历史基值全部前置到 `t=0` 纯 FF 并行计算，晚到的 `g0_h_en/g0_h_bits` 仅过 1 级 XOR2 + 2:1 mux，彻底消除 1024b 桶形移位器对 `pc_q → u_spec` 关键路径的扰动。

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
   - `s0_go` 时以 `(s0_base, spec_ex_fh)` 发起 `u_ah_ex_tage`、`u_aitt` 及 `u_aftb`（`PC-only` 索引 `512×8w` 1-Bank 1RW，`HOLD_RD0=1`）同步 1RW 读（`ah_key_q` 锁存关键帧，上一拍 `ah_key_q + ah_sram_raw + ah_aftb_sram_raw` 推入 `ah_a1_raw_q` / `ah_aftb_a1_q`）；
   - `d.ovr` 时 squash `r0_q`/`ah_a1_raw_q`，直接以 `(r1_q.base, r1_q.ck.h.ex_fh)` 重启 `A0`；
   - `refetch` 时清 `r0_q`/`r1_q`/`ah_key_q.valid`/`ah_a1_raw_q.valid`/`prev_base_q`。
2. **S0（0 气泡主力预测，`pc_q` / `spec_q` / `ah_a1_raw_q` / `ah_aftb_a1_q` / `u_ftb0` / `FarHi-16` 纯寄存驱动）**：
   - 无同拍 `refetch` 发射（`2A`：`issue = !refetch && !ovr && icache_read_ready`）；
   - 并行查找 **Area-Saver Compact 2-Slot `u_ftb0`**（`32 × 8 = 256` 项，每路 `1b valid + 13b tag + 58b uftb_pay_t (1b carried + 20b cond s0 + 37b tail/cond2 s1, 1b bias, 2b orig_slot) + 14b uftb_pre_t + 2b rrpv` = `88b/项`，相对旧 4 槽 `143b/项` 净省 `-38.8%` FF 并减半组译码 `64:1 → 32:1`；`SEL=1` 选择性分配 + 1 拍延迟 S1 `rd_q` `EXCL3` 4 级 2b-SRRIP 保护 `rrpv==0`）与纯 FF 8 路 `ah_aftb_a1_q`（13 位折叠 `cur_base` tag 匹配，0 SRAM 延迟，与 `s0_ah_dir_itt` 并行完成 4 槽 `a_ord`/`a_lt_ord`/`a_in_rng` 预排；**`AFTB_PRIO=1`（`AFTB > uFTB` 优先级）**，使稳态多分支块由 4 槽 AFTB 全速覆盖而 Compact 2-Slot `uFTB` 专注 `ah_cold` 与 AFTB 缺失块，末级单 2:1 mux `aftb_hit ? g0_a : g0_u` 切合 `g0` / `s0_blk_hist`），并与 `ah_a1_raw_q` 融合；
   - 落实 3 项零增位时序优化：① `T=0` 代数拆解 `fold3`（预折 `fold3_hi20(base_hi / ±1)` 与 `fold3_hi12(pc_q[31:20])`，`FarHi-16` 同步预存 3b `far_hi_fold_q`），14b `sum14` 后仅剩 2 级 `fold3_lo12` + XOR3；② 尾槽直出 `g0.ras_val`（条件槽恒为 `BR_DIRECT` 不推 RAS，将 64b `ras_val` 移出 `s0_win` mux）；③ W0/C0 两拍预译码写/清槽（`uftb_wr_q -> W0 -> w1_*_q -> W1`、`uftb_clr_q -> C0 -> c1_*_q -> C1`，W0 `t=0` 与 tag/RRPV 查找并行预折 4 槽 `f_lo/carry/off_in_rng` 后经 2 槽精选压缩为 14b `uftb_pre_t`，C1 仅改 2b 槽位 valid + 1b carried）；
   - 将 `s0_base` 送入 Unified FTQ-64，推进 `spec_q` 与投机 RAS，并更新 `prev_base_q <= s0_base`。
3. **S1（`r0_q`，Main FTB 4-Bank 1RW 同步读 & `self0` 捕获）**：
   - 单块读取 BTB-X **Main FTB**（`u_ftb1`，`2048 × 4 = 8192` 项，4-Bank 1RW，`512 × 432b` = 精确 `24 × 512x72` 1RW 宏，+0 宏）；
   - 若 `!r0_q.ah_v && ah_key_q.valid && (ah_key_q.key_base == r0_q.base)`，将本拍 SRAM 返回的 `ah_sram_raw` 捕获至 `self0_raw_q` 并置 `self0_v_q <= 1'b1`。
4. **S2（`r1_q`，主评与并行晚预测终判、写 FTQ/`u_rf_rec`、`FastFill`、锁存 `r_s3_q`）**：
   - `bpu_eval` 保持原样完成 `u_ftb1` + `self0` 终判、`fin`/`fin_diff`、`u_rf_rec[256]` 写入、FTQ `s2_ptr` 写入与 S2 `FastFill`（含 `u_aftb` S2-FastFill-Only 缺失回填 / 过期刷新 / 别名失效，经 1 拍 `aftb_enq_q` 寄存解耦进入 `bpu_aftb` `WrBuf=4` + 8 项 `AftbWayWrb` + 单口 `bpu_plru`，0 新增 `u_rec` 位）；
   - `bpu_s2_late_eval` 基于纯 FF `s2_bt_pre_q`、`s2_sc_pre_q`、`bpu_loop_hw` 与 `bpu_eval` 译码槽并行完成 `BackTAGE pol=2 → SC → LoopPredHw`（优先级 `L_hw > SC > BackTAGE > S2`）与 4 位 `slot_diff_s2` 精确分歧检测，锁存纯 FF `r_s3_q`（含 `s3_ovr`、`s3_fin`、`s3_pred_dir`、`s3_blk_hist`、`bt_meta`、`sc_pred_mask`/`sc_low_conf_mask`）。
5. **S3（`r_s3_q`，纯 FF 原地修补 & 单口 `u_rec` 写入）**：
   - 当 `r_s3_q.valid && r_s3_q.s3_ovr && !refetch`（`sc_patch_en`）时，原地修补 `FTQ[(s2_ptr-1)&63]`（配合 `front_ctrl` 1 拍 `pd_must_wait`），压制当拍 S2 `d_valid` 并丢弃 `r1_q`/`r0_q`（0..2 块，3 气泡），压制 `replay_read`（`replay_pending_q && !icache_read_ready && !s3_ovr_ff`，与 TM `d.ovr > replay_pending` 优先级严格 1:1，避免阻挡 AFTB WrBuf 排空），O(1) 恢复 `u_spec`/`bpu_sc_hist` 历史与重启 A0（必要时触发 S3 `FastFill`）；
   - 当 `r_s3_q.valid && !refetch` 时，由纯 FF `r_s3_q` 单次写入 2-Bank 1RW `u_rec[512]`（含 `bt_meta` + 紧凑 SC 历史与 2 位/槽预过滤掩码，0 第二写口）。
6. **修复**：
   - `refetch` 时优先级 `pd_restore`（`bpu_pdq`）> 后端 `u_rf_rec[256]` > 架构状态直映 `arch_sr_q/arch_*_fh_q/aras_q` 并递增 `epoch_q`；同步单拍清零 `bpu_loop_hw` `ovl[0..15].valid` 并恢复 `spec_blk_lht <= arch_blk_lht_q`。
7. **训练（`T0 → T1 → T2` 3 拍提交 + `BackTAGE WrBuf=4` + `SC RMW Q=4`）**：
   - `bpu_ftb_brq` `T0` 弹队首读 `u_rec[512]`、推进 `arch_blk_lht` 并打 1 拍入 `train_t1_*_q`；
   - `T1` 构造 `FTB1` / `ExTAGE` / `ITT` / `BackTAGE` / 2 位预过滤 `SC` 更新请求（`Skew-TAGE` 由 `train_idx + ah_kbase` 无损重建 `idx1`），同时由纯 FF `BRQ T1` 单分支/拍驱动 `bpu_loop_hw` 基表提交训练；
   - `T2` 纯 FF 驱动 `u_ftb1`/`u_ftb0`/`u_ah_ex_tage`（按路 1RW 仲裁）/`u_aitt`、`bpu_back_tage`（8 项 WRBypass + 4 项 `WrBuf` + 空闲 S0 拍写回）及 `bpu_sc`（`Q=4` 1RW RMW 队列 + 纯 FF `rmw_wb_q` 切拍写回，空闲 S0 拍写优先于读）。

## 2. 配置（`bpu_pkg` / `bpu_stage_pkg` / `bpu_types_pkg`，现行默认）

存储阵列与宏映射（12nm 商用工艺 9T HS LVT-periphery 100% 纯同步 `1RW`）：

| 阵列 | 逻辑规模 | 物理实现 / 1RW Bank | 真实 12nm 商用工艺 宏映射 |
| --- | --- | --- | --- |
| `u_ftb0` | `32 × 8 = 256` 项 | 单 Bank Compact 2-Slot FF（`bpu_uftb.sv`，`1b valid + 13b tag + 58b uftb_pay_t + 14b uftb_pre_t + 2b rrpv = 88b/项`，W0/C0 预译码，`SEL=1` + 1 拍延迟 S1 `rd_q` `EXCL3` 2b-SRRIP） | 标准单元 FF |
| `u_aftb`（Ahead-FTB 4K） | `512 × 8 = 4096` 项 | 1-Bank 1RW，`512 × 864b`，`MASK_W=8`，`HOLD_RD0=1`（PAW + `WrBuf=4` + 8e WRB + `512×7b` PLRU，S2 FastFill） | `12 × 512x72` 1RW 宏（+12 宏） |
| `u_ftb1` | `2048 × 4 = 8192` 项 | 4-Bank 1RW，`512 × 432b`，`MASK_W=4` | `24 × 512x72` 1RW 宏 |
| `FarHi-16` | `16 × 18b` + `3b fold3` | 共享全相联 FF 池 | 标准单元 FF |
| `u_ah_ex_tage`（Skew-TAGE, S1a） | 6 表 × `2048 sets × 2 ways` × Folded 2-Slot | 6 × 2 路独立 2-Bank Write-Wins 1RW，`1024 × 32b`，`MASK_W=32` | `24 × 1024x32` 1RW 宏（`48 → 24`, `−24` 宏） |
| `u_aitt` | 4 表 × `512 × 52b` | 4 × 2-Bank 1RW，`256 × 52b`，`MASK_W=52` | `8 × 256x64` 1RW 宏 |
| `u_btage`（BackTAGE 4t） | 4 表 × `512 × 2w × 4 槽 × 17b` | 4 × 2 路单 Bank 1RW，`512 × 68b`，`MASK_W=68`（PAW + `WrBuf=4`） | `8 × 512x72` 1RW 宏（+8 宏） |
| `u_sc`（Compact SC 8m） | 融合 3×4w Bias + 6 特征表 + `BW0` | 1×`512×60b` (`MASK_W=12`) + 7×`256×40b` (`MASK_W=8`)（PAW + `RMW Q=4`） | `1 × 512x72` 1RW 宏 + `7 × 256x64` 1RW 宏（+8 宏） |
| `u_loop`（LoopPredHw） | `64` 基表 (`16×4`, 50b) + 直接索引 `64` 项叠加 (21b) | 纯 FF（0 CAM/LRU，`refetch` 单拍清 `ovl_v`，纯 FF S3 更新 + T1 提交） | 标准单元 FF（+0 宏） |
| `u_brq/u_rec` | `512 × 885b` (`ftb_rec_t`, `ex_fh_tag` 126b + SC 70b + BT 181b) | 奇偶 2-Bank 纯 `1RW`（`2 × 256×885b <= 980b`，S3 单写口） | `14 × 256x140` 1RW 宏（+2 宏） |
| `u_rf_rec` | `256 × 519b` (`bpu_rf_rec_t <= 560b`) | 单 Bank 纯 `1RW`（`next_rf_valid` 读优先） | `4 × 256x140` 1RW 宏（+1 宏） |
| 历史 / RAS / BlkLHT | `HR_BITS=1024`，`ARCH_SR_W=704`，`64×10b` BlkLHT | `ex_fh[3][6]` + `sc_fh[3]` + `bt_fh[3][4]` + SC 标量 + RAS | 标准单元 FF（`bpu` 总宏数 `126 → 102`，`core_tile` `279 → 255`，全片 `423 → 399`） |

对应常量（均由 `trace-model/include/config.h` 经 `make cfg` 导出至 `ttg_cfg_pkg.sv`）：`BPU_EX_TAGE_SLOTS = 2`、`BPU_EX_TAGE_BANKS = 2`、`BPU_FTB0_SETS = 32`、`BPU_FTB0_WAYS = 8`、`BPU_FTB0_TAGB = 13`、`BPU_FTB0_TGTB = 20`、`BPU_AFTB_SETS = 512`、`BPU_AFTB_WAYS = 8`、`BPU_AFTB_BANKS = 1`、`BPU_AFTB_TAGB = 13`、`BPU_AFTB_WRBUF = 4`、`BPU_AFTB_WRB_N = 8`、`BPU_HR_BITS = 1024`、`BPU_BT_TN = 4`、`BPU_BT_SETS = 512`、`BPU_BT_WAYS = 2`、`BPU_BT_TAGB = 12`、`BPU_BT_WRB_N = 8`、`BPU_BT_WRBUF_N = 4`、`BPU_SC_CTR_BITS = 5`、`BPU_SC_BLKLHT_N = 64`、`BPU_SC_BLKLHT_B = 10`、`BPU_SC_RMW_Q = 4`、`BPU_LOOP_SETS = 16`、`BPU_LOOP_WAYS = 4`、`BPU_LOOP_TAGB = 14`、`BPU_LOOP_ITERB = 14`；其余同 BTB-X 基线。

SRAM 复位：所有 `ttg_sram_1rw`（含 `u_aftb`、`u_ftb1`、`u_ah_ex_tage`、`u_aitt`、`u_btage`、`u_sc`、`u_rec`、`u_rf_rec`）复位期间复用顶层 `rst_sw_addr` 逐地址清扫至 `INIT_VAL`（`BW0` 通过 `addr[0]` 反相映射实现单常值清扫与偶 `-1`/奇 `0` 精确初值等价），见 [common.md](common.md) 4.1 节。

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
| 出 | `override_valid`、`override_squash_n`、`hold_n` | S2/S3 覆盖、要丢的块数（0..2）、在途可能被丢的块数（`max(hold_n, sc_ovr ? squash_n : 0)`） |
| 出 | `s2_wr_req`、`sc_patch_en`、`s2_base_pc`、`predict_next_fetch_address`、`out_pred_dir`、`out_alt_pred`、`out_pcpn`、`out_blk_id` | S2 块写统一 FTQ（`s2_ptr`）或互斥 S3 原地修补 `FTQ[(s2_ptr-1)&63]`（`sc_patch_en` 有效时复用 `predict_next_fetch_address` / `out_pred_dir`） |

## 4. 结构

| 文件 | 行数 | 职责 |
| --- | ---: | --- |
| `bpu_pkg.sv` | 34 | 共享基础常量（分支类型、RAS 深度、块宽） |
| `bpu_stage_pkg.sv` | 274 | `NITT=4`、`ITT_EX_MAP`、256b 历史环、单一 `ex_fh[3][6]`（3-block ahead 键只存索引折叠 `ex_fh0_t = ex_fh[0]`）、`ah_dir_itt_t`、`blk_t`；共用函数：折叠历史循环左移 `rotl_const_ex` / `rotl_sym_ex`、FTB 组号 / 标签散列 `ftb_set_hash` / `ftb_tag_hash`、预译码清槽位置 `ftb_clr_pos`、代数 `fold3_u32` / `fold3_hi20` / `fold3_tgt20` / `fold3_hi12` / `hsym_pc_part` |
| `bpu_types_pkg.sv` | 1082 | BTB-X 紧缩结构（`btbx_cond_slot_t` / `btbx_tail_slot_t` / `btbx_pay_t` / `ftb_ent_t` / `far_hi_state_t` / `ftb_upd_pre_t` / `ftb_far_eq_t` / `s3_blk_t` 存 4b `s3_in_rng`+4b `s3_final_dir`）、2-Way 6 表 3-block ahead ExTAGE / 4 表 ITT 类型、S3 纯 FF 并行 `bpu_s3_can_skip_mask`、`ah_ex_tage_select_slot`、`ftb_make_upd_pre`、`ftb_make_far_eq`、`ftb_upsert_branch` |
| `bpu_sram_1rw_banked.sv` | 188 | 通用单口 Multi-Bank 1RW 同步 SRAM 封装（1 预测读 + 1 提交写 + `HOLD_RD0` + 可选 `clr_rd` / `rst_wr`） |
| `bpu_plru.sv` / `bpu_wrbypass.sv` | 99 + 107 | 提交期 per-set tree-PLRU 与 8 项双写源复用读口匹配 FF WRBypass CAM+Mem |
| `bpu_uftb.sv` | — | 32×8=256 项单 Bank Compact 2-Slot FF uFTB（`88b/项`：`1b valid + 13b tag + 58b uftb_pay_t + 14b uftb_pre_t + 2b rrpv`，0 拍查，W0/C0 两拍预译码写/清槽 + 1 拍延迟 S1 `rd_q` `EXCL3` 4 级 SRRIP） |
| `bpu_aftb.sv` | — | 512×8=4096 项 1-Bank 1RW 3-block ahead FTB（`12×512x72_wm`，`HOLD_RD0=1`，PAW + `WrBuf=4` + 8e tag-only WRB + `bpu_plru` + 1 拍 `aftb_enq_q` 切拍） |
| `bpu_ftb_tab.sv` | 364 | 纯 1RW SRAM Main FTB（`u_ftb1`，`2048×4` 4-Bank 1RW `108b/way` + 共享 `FarHi-16` 池 + 1 项 `FtbWrBuf` + 2 拍 `clr` 状态机，4 组 `clr_*_q` 压缩至 38b Sv39 `FTB_VA_BITS` + 导出 `upd_new_ent_o`） |
| `bpu_ftb_ex_tage.sv` | 481 | 单套 2-Way 6 表 Folded 2-Slot (`EX_TAGE_SLOTS=2`) + 2-Bank Write-Wins 1RW (`24×1024×32_wm`) 3-block ahead ExBlockTage（无 Base SRAM，1b 物理槽 `(tbl,sl,idx,way)` WRBypass，per-PC `use_alt`，双路并行 `uhi` 复位与 1RW `!(re && we)` SVA） |
| `bpu_ftb_itt.sv` | 152 | 单套 4 表 512 项 2-Bank 1RW Block-ITT（零 T0 读，无 WrBypass，3-bit `start_k` 防越界） |
| `bpu_ftb_arrays.sv` | 267 | 4 阵列容器（`u_ftb0` / `u_ftb1`+`FarHi-16` / `u_ah_ex_tage` / `u_aitt`）、uFTB W0/C0 寄存与单口 1RW Bank 仲裁 |
| `bpu_ftb_brq.sv` | 300 | 16 项提交分支队列 + 奇偶 2-Bank 512 项纯 1RW `u_rec` + `T0 → T1` 流水寄存器（含 T0 `upd_pre` 预计算） |
| `bpu_hist_vec.sv` / `bpu_spec.sv` | 213 + 385 | 1024b 投机历史环 / 704b 架构移位器与投机/架构 RAS；`bpu_hist_vec` 的综合 / 仿真两种写法在 `sym_n ≤ MAX_SYM` 时形式等价（[06 第 4 节](../06-equivalence-policy.md)），`bpu_spec` 的 `u_n1_ck`/`u_q1` 写死 `sym_n = 4'd1`（`g0_h_en` 提升至末级 `use_q1` 2:1 mux，SVA 保证 `!(issue && (refetch \|\| h_mode == M_CK))`） |
| `bpu_eval.sv` | 530 | S0（3-block ahead `ah_a1_raw_q` + `u_ftb0`）与 S2（`u_ftb1` + `self0` 并行评估、BTB-X `off12`/`FarHi-16` 解码、`T=0` `fold3` 代数拆解、`slot 3` 直出 `ras_val`、Cut A2、`fin_diff` 与元数据生成） |
| `bpu_ctl.sv` / `bpu_cmd.sv` | 49 + 94 | 3 级单块控制与历史/RAS/PC 下一拍命令（S2 覆盖当拍恢复） |
| `bpu_pdq.sv` | 65 | 32 项预译码检查点 FIFO（`base` 采用 38b `FTB_VA_BITS`，`ck` 改存紧缩 `ck_slim_t` 去冗余常数 0 位） |
| `bpu_sc_hist.sv` | 272 | SC 标量历史（`cghr/bw_hist/imli`，2 级 Pair-A/Pair-B 并行 MUX3 + 外置 `use_s0`）与 `64×10b` `spec/arch_blk_lht`（含 3 点 O(1) 回退） |
| `bpu_back_tage.sv` | 480 | BackTAGE 4t（`8×512×72_wm` 1RW、S1 选路、8 项 per-table WRBypass、4 项 `WrBuf` FIFO 与延后 `uhi` 复位） |
| `bpu_sc.sv` | 673 | Compact SC 8 宏（`1×512×72_wm` + `7×256×64_wm` 1RW、S1 部分和/16 路 Bias 预和、Q=4 RMW 队列与纯 FF `rmw_wb_q` 切拍写回、动态阈值） |
| `bpu_loop_hw.sv` | 393 | `64` 项（`16×4`）架构基表 FF + 直接索引 `64` 项投机叠加（0 CAM/LRU、`BRQ T1` 纯 FF 单分支/拍提交、S3 纯 FF `apply_s3` + 1 拍 S3→S2 旁路与 O(1) refetch 清零） |
| `bpu_s2_late_eval.sv` | 373 | S2 晚预测终判（`BackTAGE pol=2 → SC → LoopPredHw`、`slot_diff_s2` 精确分歧、并行 `after_win`、打包纯 FF `r_s3_q` 含 `s3_in_rng`/`s3_final_dir`） |
| `bpu.sv` | 670 | 顶层：`A0 → A1 → S0 → S1 → S2 → S3` 流水、`self0` 捕获、`r_s3_q` + S3 `bpu_s3_can_skip_mask`、`u_rf_rec[256]` + `256×10b`/`16×10b` 分拍纯 FF `rf_head` 影子阵列与外部接口 |


## 5. 一拍内的数据流

- **A0 → S0**：`ah_a1_raw_q` 保持已在 `A0` 读出并稳定寄存的数据；`S0` 拍用当前 `spec_ex_fh` 与 `prev_base_q` 做 2-Way tag 比较（2 路并行 `hit0/hit1` 选路，无串行循环），`u_ftb0` 32 组 × 8 路并行读出 Compact 2-Slot 载荷并按 `orig_slot` 映射到 `s0_ah_dir_itt` 对应槽位，与纯 FF `ah_aftb_a1_q` 并行求值后按 `AFTB_PRIO=1`（`aftb_hit ? g0_a : g0_u`）单 2:1 mux 切合输出 `g0` / `s0_blk_hist`；同拍寄存 1 拍延迟 `rd_q` 在 S1 更新 `EXCL3` 2b-SRRIP（0 S0 时序开销）。
- **S2**：`self0_raw_q` 仅使用寄存 FF 数据，与 `u_ftb1` 同步 1RW 宏读（`CLK→Q`）及 tag 比对**并行**完成 1-block ahead 2-Way 6 表 TAGE + 4 表 ITT 选路；若触发 `ovr`，当拍同步驱动 `u_spec` 检查点恢复、`ah_rd_en_eff` 重启 A0 并清 `r0_q`/`r1_q`/`ah_a1_raw_q`（原 `BPU_FAST_OVR=0` 的 1 拍 `ovr_pend_q` 解耦已于 2026-11-28 删除；若 `ovr → u_spec` / `ovr → A0` 成为瓶颈需重新实现）。
- **Train**：`T0 → T1 → T2` 三拍提交流水将 `u_rec` 宏读（`T0`）、WRBypass + `compute_commit_plan`（`T1`）与主 FTB1/ExTAGE/ITT SRAM 写口及读写银行仲裁（`T2`，纯 FF 驱动）彻底切分：`T0` 并行预计算 `upd_pre`（`set_idx`/`tag` 散列、纯 FF 的 `off12_val` 39-bit 相对偏移与 18-bit `is_far_upd`）寄存进 `train_t1_pre_q`；`T1` 零门延迟直驱 `u_ftb1/u_wrb` CAM，并行完成 `FarHi-16` 高位匹配 + 12-bit 尾槽条件分支救援与精确 `ent_changed`（替代 108-bit `ftb_ent_payload_eq`），`u_wrb` 写口直接复用读口 `rd_match` 独热掩码，彻底消除 T1 后端长链。

## 6. 关键路径与深度（面积与综合实测）

在 `eda` 集群上使用 `main` 合入的 `EXP-071` 四层快速 PPA 工具链（`fast_ppa.sh`，28nm 历史工艺 LVT + 真实 `TEM5N28HPCPLVTA` 1RW SRAM 宏，`clk=0.65 ns`、`unc=0.05 ns`、`io=0.12 ns`）实测，并与 `main`（`6c42731`）基线同口径对比：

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

- **结论**（早期 `fe-2ahead` Tier 1）：
  1. **面积显著下降**：去掉第二套预测器（`u_aftb` / `u_s2_tage` / `u_s2_itt` / `u_atage`）后，即使 `u_ftb0` 从 `16×4` FF 扩展为 `64×4=256` 紧凑 FF（`Logic+FF` 增加约 `158k`），SRAM 宏从 `180` 颗降至 `100` 颗（`Macro Area` 减少 `590.5k`，`-29.2%`），`bpu` 总面积净降 **`-432.4k`（`-17.3%`）**，`front_top` 总面积净降 **`-416.4k`（`-9.5%`）**。
  2. **时序/主频优于 `main`**：受益于 `T0 → T1` 提交流水切断 `u_brq.u_rec -> u_ftb1` 跨宏提交长路，`bpu` Tier 1 `WNS` 从 `−1.99 ns` 改善至 `−1.75 ns`（按 `EXP-071` 标定系数 `Fmax_GT/Fmax_T1 = 1.65` 折算约 `0.688 GHz`，按 `main bpu` 比值 `1.75` 折算约 `0.729 GHz`），`front_top` 的全局 `reg->reg WNS` 由 `−2.13 ns` 改善至 `−1.90 ns`，瓶颈仍在 `u_icache.u_arr`（`satp` / data SRAM 地址多路复用），`u_bpu` 未拖慢前端主频。
  3. **`BPU_FAST_OVR=1` 无时序/面积惩罚**：`FAST_OVR=1` 与 `FAST_OVR=0` A/B 对照的 `WNS` 完全一致（均为 `−1.75 ns`、55 级至 `u_ftb1.../A[0]`），可无额外代价保留 0 气泡 fast-override（少 1 拍 `ovr_pend` 气泡）。

### 6.1 12nm 商用工艺 Tier 2c DC 实测（`rtl/bpu-smart-uftb`，`0.667 ns`, `ULVT=0`, `TEST1=0/RME=0`, `real` SRAM）

- **独立子模块 A/B DC（`dc-ultra`, 4C, `0.667 ns`, `ULVT=0`, `mode=none`, DRC 均 `0/0`）**：
  - `bpu_uftb`：`3cdd0d4`（4-Slot `64×4w`, `143b/e`）`57,578.3 µm²`（Comb `24,976.8` / Noncomb `32,601.5`, `152,095` cells, WNS `−0.06 ns`）→ **`rtl/bpu-smart-uftb`（Compact 2-Slot `32×8w`, `88b/e`, W0 `t=0` 预计算 + `hit_oh` 解耦）`38,167.6 µm²`（`−19,410.8 µm² / −33.7%`；Comb `18,187.6` / Noncomb `19,980.0` `−38.7%`, `100,073` cells, DRC `0/0`）**，W0 内部组合路径 `~0.58 ns`（模块内 `wr_*` 均由 `uftb_wr_*_q` FF 直驱，彻底退出 `bpu` 关键路径）。
  - `bpu_eval`：`3cdd0d4` `6,018.9 µm²`（`24,805` cells）→ **`rtl/bpu-smart-uftb` `5,967.3 µm²`（`−51.6 µm²`, `24,626` cells）**。
  - 早期 `rtl/bpu-ahead-ftb` 探索：`FTB1-S0`（Mode 1 `−0.57 ns` / Mode 2 `−0.51 ns`）物理受阻已放弃；`bpu_aftb`（`AFTB-4K 8w 1-bk`, `12×512×72_wm`）`WNS −0.02 ns` / `84.3k µm²`。
- **全模块 `bpu` Tier 2c DC 同口径 A/B（BASE vs NEW，8C 标准 `compile_ultra`，`bpu_char_s3.tcl`，`CHAR_TCL_MISSES=0`）**：

| 配置 | WNS (4-dec / QoR) | CPL | TNS | Macros (1RW) | Cell Area (Comb / Noncomb / Macro) | `u_ftb0` Area | Max Trans / Cap DRC | SPEC06 INT 386 ΔIPC |
| --- | :---: | :---: | ---: | ---: | --- | ---: | :---: | :---: |
| `main` (`330ea00`) | `−0.3342` (`−0.33`) | `0.9421 ns` | `−10,024.1` | `114` | `851.2k` (`111.9k / 75.5k / 663.9k`) | — | `0 / 0` | `0.00%` (`2.3972`) |
| BASE `3cdd0d4` (`AFTB-4K 8w + 4-slot uFTB-256`) | `−0.3361` (`−0.34`) | `0.9442 ns` | `−11,690.3` | `126` | `938.1k` (`118.1k / 81.8k / 738.2k`) | `55.1k` | `1 / 1` | `+1.75%` (`2.4392`) |
| **`rtl/bpu-smart-uftb` (`Compact 2-Slot uFTB-256 32×8w + AFTB_PRIO=1 + EXCL3`)** | **`−0.3156` (`−0.32`, `+20.5 ps`)** | **`0.9212 ns`** | **`−11,106.3` (`−5.0%`)** | **`126` (`+0`)** | **`920.8k` (`−17.3k`, stdcell `−8.7%`)** (`112.4k / 70.1k / 738.2k`) | **`38.0k` (`−31.0%`)** | **`0 / 0`** | **`+1.71%` (`2.4382`, vs BASE `−0.04%`)** |

  - `bpu_base`（`3cdd0d4`）的 #1 关键路径（`−0.3361 ns`，49 级逻辑：`pc_q_reg[7] -> u_ftb0 -> u_eval -> u_sc_hist/spec_sc_q_reg[imli][0]`）在 `rtl/bpu-smart-uftb` 中因 `u_ftb0` 组译码减半（`64:1 → 32:1`）及 2 槽 Path U 精简缩短了 **`+22.7 ps`**（退居 `−0.3134 ns`），全模块 WNS 改善至 **`−0.3156 ns`**（`20` 级逻辑，受未改动的 `u_rf_rec` SRAM 边界限定）、违例路径数减少 `−10.3%`（`54,394 → 48,771`）、叶子单元净省 **`−49,988`（`−8.4%`）**、FF 净省 **`−13,268`（`−14.5%`）**，并彻底清零 DRC（`1/1 → 0/0`）；Top-100 路径中 `0` 条涉及 `AFTB`。

- **Wave 8 `W8-B`（`rtl/w8b-bpu`，2026-12-25）全模块 `bpu` 12nm 商用工艺 Tier 2c DC 同口径对比（8C 标准 `compile_ultra`，`0.667 ns`，`ULVT=0`，`TEST1=0/RME=0`，`real` SRAM，`CHAR_TCL_MISSES=0`）**：

| 配置 | WNS (4-dec / QoR) | r2r WNS / CPL | TNS | Macros (1RW) | Cell Area (Comb / Noncomb / Macro) | Seq FFs | Max Trans / Cap DRC | Top-100 靶点清零情况 |
| --- | :---: | :---: | ---: | ---: | --- | ---: | :---: | --- |
| BASE Wave 6（`f318b47` = `08793d7`） | `−0.3753` (`−0.38`) | `−0.3753` / `0.9907 ns` | `−11,418.1` | `126` | `909.1k` (`102.5k / 68.4k / 738.2k`) | `76,664` | `2 / 2` | `u_rf_rec` `11/100` (`#1`), `can_skip` `16/100` (`#25`), `spec_sc_q[imli]` `8/100` (`#9`, `0.9865 ns`) |
| **NEW Wave 8 `W8-B`（`rtl/w8b-bpu`）** | **`−0.3599` (`−0.36`, `+15.4 ps`)** | **`−0.3579` (`+17.4 ps`) / `0.9646 ns` (`−26.1 ps`)** | `−11,793.6` | **`126` (`+0`)** | **`912.0k` (`+2.9k`, `+0.32%`)** (`103.9k / 70.0k / 738.2k`) | `79,376` (`+2,712`) | **`0 / 0`** | **`u_rf_rec` `0/100`、`rf_head` `0/100`、`can_skip` `0/100`**；`u_loop→lp_upd` 退出 Top-20；`spec_sc_q[imli]` 退至 `#24` (`0.9633 ns`, `−23.2 ps`)；`u_spec/spec_q[ring]` 压至 `0.9646 ns` |

  - 四刀靶点全部按预期收口：① `C2a` 分拍 `rf_head_arr_q`/`rf_head_b_q` 彻底清除全部 `11/100` `u_rf_rec` 路径（含原 `#1` `0.9907 ns`），且自身 `0/100` 不形成新瓶颈；② `C2c` 将 `can_skip_mask` 迁入 S3 并用并行 `after_win` 切断 `s3_win → final_dir/lp_upd`，`can_skip` `16→0/100` 且 `u_loop/ovl_v_q → r_s3_q[lp_upd]` 全部退出 Top-20；③ `C2b` 将 `g0_h_en` 移出 `u_q1` 后，`u_spec/u_q1 + spec_d` 尾段压至 `150 ps`（总到达 `0.9646 ns`）；④ `#100` `bpu_sc_hist` 压至 `0.9633 ns`（退出 r2r Top-20）；整模块 WNS 提速 `+15.4 ps`（r2r CPL `−26.1 ps`）且 DRC 清零（`2/2 → 0/0`）。

- **S1a `u_ah_ex_tage`（`rtl/s1a-extage-rtl`，2026-12-26）独立模块 12nm 商用工艺 4C 标准 `compile_ultra` DC 实测（`0.667 ns`，`unc=0.05`，`io=0.12`，`ULVT=0`，`TEST1=0/RME=0`，`real` SRAM）**：

| 配置 | Macros (1RW) | Total Area (`µm²`) | Macro Area (`µm²`) | Comb Area (`µm²`) | Noncomb Area (`µm²`) | WNS / CPL / r2r WNS | TNS | Max Trans / Cap DRC |
| --- | --- | ---: | ---: | ---: | ---: | :---: | ---: | :---: |
| BASE 归档（`main_blocks/bpu` `u_ah_ex_tage`, 4-Slot 4-Bank） | `48 × 512×72_wm` | `301,631.1` | `297,278.4` | `3,365.8` | `987.0` | — *(整块 `bpu` 内)* | — | — |
| **NEW S1a（`rtl/s1a-extage-rtl`, Folded 2-Slot + 2-Bank WW）** | **`24 × 1024×32_wm`** | **`151,769.4` (`−149,861.7`, `−49.7%`)** | **`148,379.1` (`−50.1%`)** | **`2,756.8` (`−18.1%`)** | **`633.5` (`−35.8%`)** | **`−0.09 ns` / `0.68 ns` / `−0.09 ns`** | **`−89.79 ns`** | **`0 / 0`** |

  - `DC_LINK_STATUS=1`，全部 24 颗 SRAM 均精准映射为现成 `sm12_hssram_1024x32_wm`（零新 VMC 宏依赖），且模块最慢路径为内部 `wrb_q_reg → wrb_q_reg`（`0.68 ns`, `−0.09 ns`），`1024×32` SRAM 读/写路径均短于 `0.68 ns`，不会拉长 `bpu_eval` 或整块 `bpu` 关键路径；此外 `bpu.sv` 中的 `ah_a1_raw_q` 与 `self0_raw_q` 也因 `ex_tage_raw_t` 减半额外再省 `−816` FF。

## 7. 与模型的差异

- `u_ftb1`（`2048×4=8192`，`108b/way`）与 `u_aftb`（`512×8=4096`，`108b/way`）采用完整 4 槽 BTB-X 紧凑载荷，`u_ftb0`（单 Bank `32×8=256`，`88b/项`）采用 Area-Saver Compact 2-Slot 载荷（`1b carried + 20b cond s0 + 37b tail/cond2 s1`，保留 2b `orig_slot` 与 1b `bias`，配合 `14b uftb_pre_t` 与 `EXCL3` 2b-SRRIP），并与 `AFTB_PRIO=1` 协同；模型（`trace-model` `BpuFtb.h` / `BPU_pipe.h`）与 RTL 逐位同构、S0/S2 解码与 W0/C0/RD→W1/C1 两拍写/清槽/RRPV 语义完全逐拍一致。
- S2 覆盖固定为快速覆盖（原 `BPU_FAST_OVR = 1`；2026-11-28 删开关）。模型与 RTL 默认配置一致，无实验开关残留，`fm_gate.sh` 78/78 与 Linux 26 窗 PT/UP 严格逐拍等价。

## 8. 验证

- **S1a `u_ah_ex_tage`（`rtl/s1a-extage-rtl`，对齐 `exp/s1a-extage-rtl @ a54db9c`）**：
  - **静态与全仓门禁**：`doc_lint.py` `0` 错、`svlint.py rtl/frontend/bpu/*.sv` `0` 错、`LINT_JOBS=32 bash scripts/lint.sh`（42 目录 + `lint_chip` + `lint_soc`）**`lint ok`（0 告警/错误）**。
  - **模型门禁与全量 SPEC06**：`trace-model` `make all check`（`comb_graph` 22m/43p 0 险、`check_env_vars` OK、4/4 C++ 单测全过）、三套基线门禁 **192/192 PASS**（`baseline` 62/62、`baseline_nopf` 62/62、`baseline_c` 68/68）；全量 **446/446 SPEC06-INT（GCC15+Zicond, `PMU=1`）** 相对 Batch B `main`（`38e8803`）：`GeoIPC 2.4648 → 2.4615`（**`−0.136%`**）、`SPECint2006/GHz 17.989 → 17.964`（worst `445.gobmk −0.888%`，`0` 失败）。
  - **模块级随机对拍 + 1RW SVA + 故障注入（sim & `-DSYNTHESIS`）**：
    - `tests/s1a_extage_eq/run.sh`：**5/5 PASS**（sim 与 `-DSYNTHESIS` 各 100k 拍 `bpu_ftb_ex_tage` + 20k 向量 `bpu_eval` S0/self0 0 差，覆盖 `sup0=16,925 / sup1=16,356 / other_bk_ok=32,824 / wrb_hit=4,583 / rst_fire=216 / s01_hit=16,786 / s23_hit=16,832`；**3/3 FI 检出**：`FI1` 删 `rd_sup0[0]` 触发 `bpu_ftb_ex_tage` 1RW `!(re && we)` SVA、`FI2` 删 `tag_msb_inv` 检出 slot 2 失配、`FI3` 损坏 `rst_wmask` 检出 `rd_raw` 失配）；
    - `tests/bpu_aftb_eq/run.sh`（100k×2 + 2/2 FI）、`tests/bpu_btbx_eq/run.sh`（100k×5×2 + 2/2 FI）、`tests/bpu_s3_late_eq/run.sh`（100k×2 + 4/4 FI）全过。
  - **整核三仓逐拍对齐**：8T `core_tb`（`SOC_FM=1 SOC_PMU=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）跑 `fm_gate.sh`：**`PASS 91 FAIL 0 SKIP 0`，`cycles different = 0`**（0 SVA/FM 异常）。
  - **12nm 商用工艺 4C 独立模块 DC**：`bpu_ftb_ex_tage` **`151,769.4 µm²`**（vs `301,631.1 µm²` **`−149,861.7 µm²` / `−49.7%`**）、`24 × 1024×32_wm`、`WNS −0.09 ns`（`CPL 0.68 ns`）、**DRC `0/0`**（见第 6.1 节）。
- **静态检查与编码规范（`rtl/bpu-smart-uftb`）**：
  - `python3 scripts/doc_lint.py`：`OK (0 broken links, 0 stale keywords, TMA up-to-date)`。
  - `python3 harness/tools/svlint.py rtl/frontend/bpu/*.sv`：`0` errors。
  - 全量 `LINT_JOBS=32 bash scripts/lint.sh`（`eda`）：**`lint ok (42 dirs, + lint_chip, lint_soc)`**（含正常与 `-DSYNTHESIS` 双口径）。
- **模块级随机对拍等价测试（`eda`，常规 + `-DSYNTHESIS` + 故障注入）**：
  - `tests/bpu_aftb_eq/run.sh`：`bpu_aftb` 100k 拍 + `bpu_eval` S0 双路径（Compact 2-Slot `uFTB` + `AFTB_PRIO=1`）100k 向量，`0` 差，故障注入 `2/2` 检出。
  - `tests/bpu_btbx_eq/run.sh`：`100k×5`（含独立 4 槽黄金模型对拍 Compact 2-Slot `32×8w` `EXCL3` `bpu_uftb` W0/C0/RD/W1/C1、定向 `W1+C0` 槽位重排/同路换 tag/部分清槽 `carried`+`ftb0_pre_t`/连续 `C1+C0` 零僵尸/`C1+W0` 旁路测试）`0` 差，故障注入 `2/2`（含 `FI_C0_NOBYP` 变异注入）检出。
  - `tests/bpu_s3_late_eq/run.sh`：`100k` `0` 差，故障注入 `4/4` 检出。
- **整核与全片架构/逐拍等价门禁（对齐 `exp/bpu-smart-uftb-g2`）**：
  - `trace-model`：`comb_graph.py --check` `22 modules, 43 phases, 0 contract mismatches, 0 hazards`；`run_gate_on.sh` `PF=1` `62/62 PASS`、`PF=0` `62/62 PASS`；`linux_check.sh`（200M 拍）`rc=3 login=1 oops/panic=0`；SPEC06 INT 386/386（`PMU=1`）GM IPC **`2.4382`**（相对 `main C0 2.3972` **`+1.71%`**，相对 `AFTB-G2 2.4392` `−0.04%`，7/12 基准正向/持平，与 G1 `excl3_c2_u256_8w 2.4383` 一致）。
  - `fm_gate.sh`（`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`，8T `core_tb`）：**`PASS 78 FAIL 0 SKIP 0`**，对 `scripts/ref_cycles.txt` **`cycles different = 0`**。
  - `soc_gate.sh --skip-lint --skip-w128`（`chip_top` AXI4 SoC）：**`PASS=8 FAIL=0`**。
  - `linux_segments_cmp.sh`（3 节点分片 26 窗 PT/UP 逐拍对拍，8T `core_tb`）：**`PASS=26 FAIL=0`（`ALIGN_BAD=0`、`LINUX26_RC=0`）**。
- **Wave 8 `W8-B`（`rtl/w8b-bpu`，严格 0 周期 4 刀纯 RTL 切分，零模型变动）**：
  - **静态与全仓门禁**：`doc_lint.py` `0` 错、`svlint.py rtl/frontend/bpu/*.sv` `0` 错、全量 `lint.sh`（42 目录 + `lint_chip` + `lint_soc`，常规 & `-DSYNTHESIS`）`0` 告警；8T `core_tb` `fm_gate.sh`（`SOC_FM=1 SOC_SVA=1 SOC_ASSERT=1 SOC_XINIT_UNIQUE=1`）**`PASS 85 FAIL 0`、`cycle_diffs = 0`**、0 SVA 违例。
  - **随机对拍 + 故障注入 + 随机上电**：4 套模块级等价套件全过（常规 + `-DSYNTHESIS` + **`12/12` 故障注入全检出**）：`tests/w8b_bpu_eq/run.sh`（50k×2 + 4/4 FI + 5,000 拍整 `bpu` SVA 压测，并额外通过 `+verilator+rand+reset+2` 4 种子 `0/7/42/12345` × 5k 拍 0 差）、`tests/bpu_s3_late_eq/run.sh`（100k×2 含 S3 `bpu_s3_can_skip_mask` 黄金比对 + 4/4 FI）、`tests/bpu_aftb_eq/run.sh`（100k×2 + 2/2 FI）、`tests/bpu_btbx_eq/run.sh`（100k×5×2 + 2/2 FI）。
  - **形式等价证明（Yosys + slang + Bitwuzla/ABC）**：`tests/w8b_bpu_eq/run_cec.sh` 对真实生产 RTL 穷举证明 **`3/3 PROVED_UNSAT`**（`cec_w8b_c2c`、`cec_w8b_c2b`、`cec_w8b_sc_hist`，反空真 `assume_ok=SAT`）+ 真实生产 RTL 1-bit 变异故障注入 **`4/4 FI CAUGHT (SAT CEX)`**；`scripts/cec_check.sh --case bpu_hist_vec` `1/1 PROVED_UNSAT`。
  - **12nm 商用工艺 Tier 2c DC**：`CHAR_TCL_MISSES=0`、`DC_LINK_STATUS=1`、126 宏不变，vs Wave 6 同 RTL 基线（`f318b47` = `08793d7`）WNS **`−0.3753 → −0.3599 ns`（`+15.4 ps`）**、r2r CPL **`0.9907 → 0.9646 ns`（`−26.1 ps`）**、Area `909.1k → 912.0k µm²`（`+0.32%`）、**DRC `2/2 → 0/0`**，`u_rf_rec`/`rf_head`/`can_skip_mask` 全 `0/100` 退出 Top-100（详见第 6.1 节）。
- **综合与时序验证（计算集群，历史 Smart-uFTB）**：
  - 独立子模块 A/B DC：`bpu_uftb` `57.6k → 38.2k µm²`（`−33.7%`）、`bpu_eval` `6.02k → 5.97k µm²`（`−0.9%`），均 DRC `0/0`。
  - 全模块 `bpu` Tier 2c 12nm 商用工艺 DC 同口径 A/B（BASE `3cdd0d4` vs NEW `rtl/bpu-smart-uftb`，8C 标准 `compile_ultra`，`0.667 ns`，`ULVT=0`，`TEST1=0/RME=0`，`real` SRAM，`bpu_char_s3.tcl`，`CHAR_TCL_MISSES=0`）：**`WNS −0.3361 → −0.3156 ns`（`+20.5 ps` 更快）、`CPL 0.9442 → 0.9212 ns`、`TNS −11,690.3 → −11,106.3 ns`（`−5.0%`）、`126` 宏不变、Cell Area `938,080.5 → 920,757.8 µm²`（`−17,322.7 µm²` / stdcell `−8.7%` / `u_ftb0 −31.0%`）、DRC `1/1 → 0/0`**（详见第 6.1 节）。

## 9. 参数与开关速查

- 无开关（`BPU_FAST_OVR` 2026-11-28 删除，`BPU_BTBX_*` 实验开关随 `btbx_8k_u256_opt` 落地一并清除，固定为唯一默认配置）。
- 尺寸常量见第 2 节。

## 10. 变更记录
- 2026-12-26（`rtl/s1a-extage-rtl`，S1a `u_ah_ex_tage` Folded 2-Slot + 2-Bank 逐表 Write-Wins 落地，对齐 `exp/s1a-extage-rtl @ a54db9c`）：零开关干净默认落地，`trace-model/include/config.h` 导出 `BPU_EX_TAGE_SLOTS = 2`、`BPU_EX_TAGE_BANKS = 2` 经 `make cfg` 同步至 `ttg_cfg_pkg.sv`：① `bpu_stage_pkg.sv` / `bpu_types_pkg.sv`：`BPU_AH_TAGE_BANKS = 2`、`EX_TAGE_SLOTS = 2`、`ex_tage_raw_t` 减半至 2 物理槽（额外省去 `bpu.sv` `ah_a1_raw_q`/`self0_raw_q` 中 `816` FF），`ah_ex_tage_select_slot` 新增编译期常数 `tag_msb_inv` 翻转 `tag[10]`；② `bpu_ftb_ex_tage.sv`：重映射为 `6×2×2 = 24` 颗现成 `sm12_hssram_1024x32_wm` 1RW 宏（`WAY_W = 32`、`BK_DEPTH = 1024`），`upd_sl`/`rst_sl_q`/`wrb_ent_t.sl` 均收窄为 1-bit，新增逐 `(table, way, bank)` 非综合 1RW `!(re && we)` 与 `!(wr && rst)` SVA 断言；③ `bpu_ftb_arrays.sv` / `bpu_eval.sv` / `bpu.sv`：T1 训练侧对逻辑槽 `2/3` 翻转 `upd_ah_ex_ix.tag[t][10]` 并折叠 `tage_update_q.slot = ftb1_sl_idx[0] ^ (upd_ah_v && path_bit)`，S0 与 S2 `self0` 读出同步折叠映射，读写银行仲裁参数化为 `AH_TAGE_BK_W = 1`；④ 全量门禁与 4C 12nm DC 通过：`doc_lint=0`、`svlint=0`、`lint.sh 42 dirs+chip+soc=0`、`s1a_extage_eq 5/5`（100k+20k sim/synth + 3/3 FI）与 `bpu_aftb_eq`/`bpu_btbx_eq`/`bpu_s3_late_eq` 全过、8T `core_tb` `fm_gate 91/91 PASS`（0 周期差）、TM `192/192 PASS`、全量 446/446 SPEC06 `−0.136%`（`17.989 → 17.964`）、4C 12nm DC `bpu_ftb_ex_tage` `301.63k → 151.77k µm²`（`−149.86k µm²` / `−49.7%`、`24 × 1024×32_wm`、`WNS −0.09 ns`、`DRC 0/0`），宏数更新 `bpu 126→102` / `core_tile 279→255` / 全片 `423→399`。
- 2026-12-26（`rtl/s5-mbff-va`，严格 0 周期 Sv39 规范 VA 位宽裁剪与 `bpu_pdq` 检查点收紧）：① `bpu_ftb_tab.sv` 将 `clr_pend_base_q`/`clr_pend_pc_q`/`clr_t1_base_q`/`clr_t1_pc_q` 由 64b 压缩为 38b Sv39 `FTB_VA_BITS`（经 `sv39_pack`/`sv39_unpack`，因所有 `clr` 路径仅在预译码发现假分支的合法取指块触发，地址必为规范半字对齐 PC，净省 `−104` FF）；② `bpu_pdq.sv` 的 `pdq_ent_t.ck` 由 `ck_t` 改为 `ck_slim_t`（`pack_ck_slim`/`unpack_ck_slim`，清除 32 项各 18 位常数 0；`base` 已于前期压缩至 38b `FTB_VA_BITS`）。验证：`doc_lint=0`、`lint=0`（42 目录 + `lint_chip` + `lint_soc`）、`fm_gate` 87/87 PASS（0 周期差）。
- 2026-12-18（`rtl/bpu-smart-uftb`，Area-Saver Smart-uFTB 落地，对齐 `exp/bpu-smart-uftb-g2`）：在 `3cdd0d4`（`AFTB-4K 8w`）基础上将 `u_ftb0` 升级为 **Compact 2-Slot `uFTB-256`（`32×8w`，`88b/e` = `1b v + 13b tag + 58b uftb_pay_t + 14b ftb0_pre_t + 2b rrpv`，保持 `w18 = base[18:1]` 双射无别名）+ `AFTB_PRIO=1` + `EXCL3` 4 级 2b-SRRIP**（1 拍延迟 S0→S1 `rd_q` 写口，保护 `rrpv==0`）：① `bpu_types_pkg.sv` 定义 20b `uftb_cond_slot_t` / 37b `uftb_slot1_t` / 58b `uftb_pay_t`（1b `bias` + 2b `orig_slot`）与 14b `ftb0_pre_t`；② `bpu_uftb.sv` 重写为 `32×8w` Compact 2-Slot，W0 `t=0` 并行预计算 4 槽 `f_lo/carry/off_in_rng`、`src_sc_gt`、`src_off_lt/ne`、`t0_k1/t0_k2_fb` 并用 `hit_oh` 独热 mux 解耦 14b `ex_meta` 读取，W0/C0 均对在途 `C1→W1` 实施精确旁路（彻底消除 `orig_slot` 重排、同路换 tag 与连续清槽竞争，同步对齐 `BPU_pipe.h`），S1 延迟 `rd_*_q` 落实 `EXCL3`；③ `bpu_eval.sv` 将 Path U 精简为 2 槽解码并切换至 `AFTB_PRIO=1`（`aftb_hit ? g0_a : g0_u`）；④ 全门禁与综合闭环通过：`doc_lint=0`、`svlint=0`、`lint.sh 42 dirs+chip+soc=0`、`bpu_aftb_eq`/`bpu_btbx_eq`（独立 4 槽黄金模型 + 定向竞争测试 + `FI_C0_NOBYP`）/`bpu_s3_late_eq`（sim + `-DSYNTHESIS` + 8/8 FI）全过、`fm_gate 78/78`（0 周期差）、`soc_gate 8/8`、Linux `26/26` PT/UP 逐拍全等；SPEC06 INT 386 GM IPC `2.4382`（`+1.71%` vs `main C0`，`−0.04%` vs `AFTB-G2`）；12nm 商用工艺 全模块 `bpu` Tier 2c DC 同口径 A/B（`CHAR_TCL_MISSES=0`）：WNS **`−0.3361 → −0.3156 ns`（`+20.5 ps` 更快）**、TNS `−11,690.3 → −11,106.3 ns`（`−5.0%`）、Cell Area **`938.1k → 920.8k µm²`（`−17.3k µm²`，stdcell `−8.7%`，`u_ftb0 55.1k → 38.0k µm² −31.0%`）**、DRC **`1/1 → 0/0`**。
- 2026-12-17（`rtl/bpu-ahead-ftb`，Ahead-FTB 4K 8-Way 1-Bank 落地，对齐 `exp/bpu-ahead-ftb`）：Phase-1 12nm 商用工艺 独立子模块 A/B DC 实测 `FTB1-S0`（`u_ftb1` SRAM Q → S1 override）受物理延迟限制（Mode 1 `-0.57 ns`、Mode 2 `-0.51 ns`，较基线 `-0.334 ns` 退化 `+176..236 ps`）予以放弃；采纳时序干净的最优配置 **3-Block Ahead FTB (`AFTB-4K 8w 1-Bank`, `12 × 512x72` 1RW 宏, `+12m` → `126` 宏, `0` 新增 `u_rec` 位) + `uFTB-256 (SEL=1)`**（终版 SPEC06 INT 386 **`+1.75%`** IPC）：① 新增 `bpu_aftb.sv`（`PC-only` 索引、`HOLD_RD0=1` 抗停顿、`WrBuf=4` PAW 仲裁、8 项 tag-only WRB、单口 `bpu_plru` 与 1 拍 `aftb_enq_q` S2→S3 切拍）；② `bpu_eval.sv` 实施 S0 双路径并行求值（保留 `uFTB` `ftb0_pre_t` 路径零扰动，纯 FF `ah_aftb_a1_q` 8 路 13 位折叠 tag 匹配并与 `s0_ah_dir_itt` 并行预排 `a_ord`/`a_lt_ord`/`a_in_rng`，末级 `ftb0_hit` 单 2:1 mux 切合）；③ `bpu_ftb_arrays.sv` 提交写口 `u_ftb0` 增加 `SEL=1` 门控（`has_taken = upd_br.actual_dir && !upd_ah_v`）。全门禁通过（`doc_lint=0`、`lint.sh 42 dirs+chip+soc=0`、`bpu_aftb_eq/bpu_btbx_eq/bpu_s3_late_eq` 全过、`fm_gate 78/78` `0` 周期差、`soc_gate 8/8`、Linux `26/26` PT/UP 逐拍一致）；全模块 `bpu` Tier 2c DC `WNS −0.3361 ns`（`+1.9 ps`，Top-100 `0` 条 AFTB 路径）、`126` 宏、`938.1k µm²`、DRC `1/1`。
- 2026-12-17（`rtl/bpu-late-s3`，严格子模块 DC A/B 门禁精选 0 周期纯 RTL 收敛至 `TEST1=0` `<= -0.334 ns`，保持对齐 `1266aaa`）：针对 `87740c6` 全模块 `TEST1=0` DC（`-0.371 ns`）仅保留子模块独立 A/B 实测纯正向改动（`bpu_spec.sv` `-0.17 ns` 与 `bpu_loop_hw.sv` `-0.30 ns` 保持 `7b8f277`）：① `bpu_types_pkg.sv` + `bpu_eval.sv` 在 uFTB `W0` `ftb0_pre_t`（`36b/项`）中进一步预存 `off_in_rng[3:0]`、按 `(offset,slot)` 预排序的 `ord[3:0]` 与 `lt_ord[5:0]`（对 `C1` 清槽严格不变），S0 `g0` 与 `s0_blk_hist` 彻底移除 5b `offset<nslots` 比较器、4×4 `bef/leq`、`rk` 计数与散射 mux（独立 DC A/B：`-0.28 -> -0.25 ns`）；② `bpu_sc.sv` + `bpu_s2_late_eval.sv` 将 `+5` 折叠进 S1 `b7`（7b 有符号 `[-43,+50]`，S1 零额外门并省 16 FF），S2 改用 9b 进位保存 `(ps0/1_s, ps0/1_c)` 彻底取消 `bpu_sc` S2 串行 CPA #1，在 `bpu_s2_late_eval` 以单级 9b CSA+CPA 计算 `raw9=sum10+5`，同时移除 `ovr_s3` 上冗余 `any_flip` 依赖并并行预比 6 对 `s2_slot_off`（独立 DC：`bpu_sc -0.19 ns`、`bpu_s2_late_eval -0.27 ns`）；③ `bpu_ctl.sv` 将 `hold_n` 化简为 2 门直算（切断 `refetch -> override_squash_n -> hold_n[0]` 路径）。
- 2026-12-16（`rtl/bpu-late-s3`，两刀精准收口 `TEST1=0` `<= -0.334 ns`，保持对齐 `1266aaa`）：在已清零 4 条 `-0.427 ns` 路径族（`u_rf_rec -> bt_fh`、`r_s3_q -> u_loop -> r_s3_q`、`u_sc -> u_s2_late`、`r1_q -> u_spec/rp_q`）基础上精准修复剩余 2 条：① `bpu_uftb.sv` + `bpu_eval.sv` 利用 `w18 = base[18:1]` 双射无别名特性，在 uFTB `W0` 写口预计算并存储 `ftb0_pre_t`（`30b/项`：3 个条件槽 `f_lo[3b]+carry[2b]` + 尾槽 `ts_f_lo[3b]` + 6 对槽位有序矩阵 `lt[6b]/eq[6b]`），将 S0 `hbits`、`s0_win` 与 `s0_blk_hist` 上的 14b 加法器、4 级 `fold3` XOR 树与 4b 偏移比较器彻底移除（附 `bpu.sv` 非综合逐拍不变式断言）；② `bpu_loop_hw.sv` 在 `t=0` 预计算 `s3_post_p1[4]`、`eff_next_64` 与 `eff_exit_64` 置于 16:1 `off_res` mux 之前（旁路后 0 14b 加法器、16:1 mux 后 0 14b 比较器）。
- 2026-12-16（`rtl/bpu-late-s3`，平衡 4 级 BPU 6 路 0 周期纯 RTL 收敛至 `TEST1=0` 基线 `<= -0.334 ns`，保持对齐 `1266aaa`）：针对 `3445d1b` 在 `TEST1=0/RME=0` 口径下暴露的 6 条 `-0.427 ns` 路径族实施一次性全覆盖切链：① `bpu_eval.sv` S0 槽 0..2 将 3 输入 `sum14` 改为 `t=0` 预计算 `s0_lo14_off/m2` 2 输入加 + 预 XOR `s0_pc_hi*` + 平衡 XOR 树，槽 3 `s0_slot_is_bwd[3]` 改为 `t=0` `far_hi` 预比对 + 20b 低位比较；② `bpu_loop_hw.sv` 将 64 项 S3→S2 旁路与 64 组 14b `+1` 加法器收窄为 `t=0` 预计算 `s3_post_p1[4]` + 16 组纯 FF 匹配后仅对 4 个选中槽做 4×4 旁路；③ `bpu_hist_vec.sv` 共享 4×256 Level-1 与 16×64 Level-2 平衡 `MUX4` 阵列（总 `MUX4` 降 4.4×、`h.head[1:0]` 扇出降 9×）；④ `bpu_sc.sv` + `bpu_s2_late_eval.sv` 将 SC Level-1 3:2 CSA 与 16×3-Bias 预和迁回 S1（`TEST1=0` 实测 `+80..150 ps` 正余量），在 S1 旁路寄存 `s2_pupd_th_q`（消除 S2 128:1 mux），并在 `bpu_s2_late_eval` 于 `t=0` 并行预计算 4 槽 × 16 路 `bidx` 判决使晚到 `s2_ah_meta` 仅经 16:1 单比特 mux；⑤ `bpu_spec.sv` `t=0` 预计算 `M_CK/M_HOLD` 全部 3 种 RAS 指针操作并将 `spec_q1` 压至末级单 2:1 mux；⑥ `bpu_sc_hist.sv` 压平 `push_scalar_blk` `clr` 并行掩码并将 `s0_sc_next` 压至末级单 2:1 mux。
- 2026-12-16（`rtl/bpu-late-s3`，整模块末轮 4 刀严格 0 周期纯 RTL 收敛至基线 `<= -0.38 ns`，保持对齐 `1266aaa`）：针对 `5fb133e` 全模块 `bpu` DC 剩余 4 条 `-0.49 ns` 路径族实施纯 RTL 切链与重定时：① `bpu_sc.sv` 将 7 表 Wallace CSA 与 16×3-Bias 预和由 S1（半周期 SRAM Q 后）重定时至 S2 纯 FF 起点，S1 仅寄存原始 220b 读数（0 加法器）；② `bpu_s2_late_eval.sv` 以单级并行 11 位 `csa_add_neg11` 替代串行 `lsum` 加法+比较，并去除 `r_s3_d.{s3_fin,s3_pred_dir,s3_blk_hist}` 上冗余的 `ovr_s3` 末级 mux（全部读者已由 `sc_patch` 严格门控）；③ `bpu_sc_hist.sv` 将 8 路提交 `arch_sc_d` 由串行 8 级 `imli+1` 改为 `t=0` 预计算 `p_imli[0..8]` + 并行位压紧（附非综合逐拍自检）；④ `bpu_hist_vec.sv` 将 `h_next.ring` 写口压平为单级 `AOI2222` 独热和积，缩短 `pc_q → u_spec/spec_q` 关键路径。
- 2026-12-16（`rtl/bpu-late-s3`，整模块 4 刀严格 0 周期纯 RTL 时序收敛，保持对齐 `1266aaa`）：针对全模块 `bpu` 12nm 商用工艺 Tier 2c DC 暴露的 4 条剩余 `-0.62 ns` 路径族实施纯 RTL 切链：① `bpu_hist_vec.sv` 用无加法器常量旋位 `ring_rot_rd()` 显式 5 级平衡 `MUX4` 树替代 36 组 10b `head - L` 减法器；② `bpu_sc_hist.sv` 用 `t=0` 预计算 `cur.imli + 1..4` 与并行 mux 替代 4 级串行 8b 加法器；③ `bpu_eval.sv` 用 2 门符号/回绕判定（槽 0..2）与 38b 无符号比较（槽 3）替代 64b `slot_is_bwd` 比较器；④ `bpu_loop_hw.sv` 在 `t=0` 基于纯 FF `s2_base` 并行预匹配 16 组+carried 项并预旋位，末级仅留 16:1 mux，同时 `bpu.sv` 解耦 `refetch` 与 S3→S2 旁路使能。
- 2026-12-16（`rtl/bpu-late-s3`，硅片时序彻底收敛对齐 `trace-model-bpu-s3-g2 @ 1266aaa`）：针对 12nm 商用工艺 DC 暴露的两处时序墙实施 TM+RTL 双边闭环：① `bpu_loop_hw.sv` 提交口改用 `BRQ T1` 纯 FF 单分支/拍（`upd_en && BR_DIRECT`），投机叠加由 16 项 4-touch 串行 LRU CAM `ovl16` 升级为直接索引 `64` 项 `ovl_v/spec_iter/inf_cnt`（0 CAM、0 LRU），投机更新移至 S3 纯 FF `apply_s3` 并带 1 拍 S3→S2 旁路（`bpu_s2_late_eval.sv` 彻底消除 `ord_k`/串行循环/14b 加法器）；② `bpu_sc.sv` RMW 流水升级为严格独热三段纯 FF 流水（`Read → Latch 50b rmw_cmp_wt_q → Compute(CSA) → Write rmw_wb_q`），彻底切断半周期 SRAM Q 后 10 项加法与同拍 SRAM→SRAM 路径（独立 `bpu_sc` WNS `-0.59 → -0.33 ns`，优于 `bpu` 基线 `-0.38 ns`）。
- 2026-12-15（`rtl/bpu-late-s3`，Unified S3 Late-Override BPU，对齐 `trace-model-bpu-s3-g2 @ 87e8547`）：文档先行更新；落地 `BPU_SKEW_TAGE`（+0 宏）、`BackTAGE 4t`（`8×512×72_wm`）、`Compact SC 8m`（`1×512×72_wm + 7×256×64_wm`）、`LoopPredHw ovl16`（0 宏）、`HR_BITS=1024`（`bpu_hist_vec` `t=0` 独热/基值解耦保护 `pc_q → u_spec`）与纯 FF `r_s3_q` 原地 FTQ 修补，总宏数 `95 → 114`（100% 1RW）。
- 2026-12-14（BTB-X T1 0-Cycle 外科切链）：针对 8 核 `bpu` DC 暴露的 `u_brq/train_t1_rc_q[base] → u_arrays/u_ftb1/u_wrb/data_q` 后台训练长链，实施 4 刀严格 0 周期纯 RTL 切链：① `bpu_ftb_brq.sv` T0 预计算 `ftb_upd_pre_t`（`off12_val` 仅用 FF `q_head.pc/target` 与 `u_rec` SRAM 完全并行，`set_idx`/`tag`/`is_far_upd` 紧接 `rc.base` 并行于原 38b `carried` 比较）寄存至 `train_t1_pre_q`，T1 零门延迟直驱 `u_wrb` CAM 与 `u_plru`；② `bpu_types_pkg.sv::ftb_upsert_branch` 将尾槽条件分支救援的 38b 加 + 39b 减 + 28b 比较拆解为 `bpu_ftb_tab.sv` 并行 FF `far_hi_q` 三值预比对 + 4b/12b 减法，并将 4 路 `min_c` 淘汰改 2 级平衡树；③ 在 `ftb_upsert_branch` 并行产出精确 1-bit `ent_changed`（与 `!ftb_ent_payload_eq(new_ent, cur_ent)` 100% 逐位等价，且在救援/新分配分支恒为 1 彻底脱离数据路径），切断 108-bit 比较器串联；④ `bpu_wrbypass.sv` 升级为双写源复用读口 `rd_match` 独热向量（`wr0` 复用 `rd_key` 匹配、`wr1` 并行匹配 `clr_key`），彻底消除 `new_ftb_wr` 后的 24-bit 写口 CAM 与优先编码器。
- 2026-12-11（审计 3A 零周期时序清理）：① `bpu_ftb_tab.sv` 删 `u_wrb` 命中后冗余的 `wrb_ent.tag == upd_tg` 比较；② `bpu_ftb_ex_tage.sv` 利用 `wrb_q` 键唯一性（附 SVA），将 13 处串行 `wrb_lookup` 合并为共享 `upd_sl` / `(tbl, row)` 比较的并行独热 OR-mux（provider 直接复用 6×2 结果，`wrb_d` 更新并行复用匹配掩码），并将 6 级串行空表扫描替换为 `ttg_pick_k #(.N(6), .K(2))`（全零周期变化）。
- 2026-12-08：修复 `bpu_spec.sv::arch_to_hist` 中 `h.ring[HR_PTR_W'(0) - HR_PTR_W'(1) - HR_PTR_W'(k)]` 全有符号位宽转换导致的 IEEE 1800-2017 §6.24.1 语义分歧（`k = 0..127` 求值为负越界，Yosys `read_slang` / 严格综合前端静默丢弃 `h.ring[255:128]` 写入而 Verilator 按无符号回绕），改为显式非负索引 `h.ring[HR_BITS - 1 - k] = a.sr[k]`（Verilator 0 周期差，综合与仿真语义严格等价）。
- 2026-12-06（EXP-087 Wave 8 `bpu` + 前端预译码 8 刀时序收敛，同步 `trace-model` `BpuFtb.h` / `BPU_pipe.h`）：① `bpu_eval.sv`（0 周期）：S0 复用 S2 `T=0` 预计算 `s0_pc_off` / `s0_hsym_pc_off` / `s0_ras_*` + 并行 4 槽评估（切断 `u_ftb0` 后 64b 加法与 `hsym_of` XOR 树）；② `bpu_uftb.sv`（0 周期）：S0 读口改 4 路并行 `rd_w_match` + `ttg_first_set` + `ttg_onehot_mux`；③ `bpu_spec.sv`（0 周期）：`u_n1_ck` 脱离 `h_mode`/`ovr` 直接基于 FF `hist_restore(spec_q, h_ck)` 并行计算，`s_d1_ck`/`s_d1_ar` 并行计算，末尾仅留 2:1 mux 接 `ovr`/`rep_ok`；④ `bpu_ftb_arrays.sv`（同步 `BPU_pipe.h` / `BpuFtb.h`）：`u_ftb0` 写口增 1 拍寄存 `uftb_wr_*_q`（与 `tage_update_v_q` 对齐，切断 `u_ftb1 → u_ftb0`）；⑤ `bpu.sv` + `bpu_cmd.sv`（0 周期）：`u_rf_rec` 后 64b 减法改为 `T=0` 38b Sv39 预计算相等比较，`bpu_cmd` 的 `hr_ck`/`rr_ck` 不再等 `rep_ok`；⑥ `bpu_ftb_brq.sv`（0 周期）：64b `block_bnd`/减法改 27b 同页 + 11b 页内差，`train_t1_*_q` 改由 `if (do_pop)` 使能消除 1000+ FF 扇出。12nm 商用工艺 1.5 GHz（`0.667 ns`, `dc-ultra-fast`, `real`）DC：`bpu` WNS **`−0.62 → −0.37 ns`**（CPL `1.23 → 0.98 ns` +26% Fmax，TNS `−35,075 → −20,286` **−42.2%**，面积 `735.4k → 737.3k µm²` +0.26%），SPEC06 386 点 **`2.3274 → 2.3263 (−0.05%)`**，`fm_gate` 78/78、`soc_gate` 8/8、Linux 26/26 PASS。
- 2026-11-30（EXP-075 前端 `fe_mega` 时序优化）：① 主 FTB1/ExTAGE/ITT 训练写全流水化至 T2（`bpu_ftb_arrays.sv` / `bpu_ftb_tab.sv` / `bpu.sv`），T1 仅做 WRBypass 查询与合并写进写缓冲寄存器 `wb_*_q`，T2 由纯寄存器驱动 SRAM 写口与读-写银行仲裁（同步 `trace-model` `BpuFtb.h` / `BPU_pipe.h`）；② `bpu_eval.sv` 与 `bpu_spec.sv` 预计算恢复历史候选并切分 `bpu_ftb_brq.sv` / `bpu_pdq.sv`；③ `bpu_types_pkg.sv` / `bpu_stage_pkg.sv` 收窄前端 PC/target 位宽至 Sv39 有效位（39/40 位）。验证：`lint_chip` 0、`fm_gate` 77/77（0 周期差）、Linux 26/26 窗 PT/UP 全等。
- 2026-11-29 清理 F：`bpu_spec` 的投机 RAS 写覆盖层 `rov_t` 由 3 槽收为 1 槽（`w` / `idx` / `val` / `nos` 不再是数组）：每条路径（`s_old`、`s_d1`、`s_q1`）只做一次 `do_op`、至多写一槽（原来 `s_q1` 写槽 2，其余写槽 0，槽 1 清理 C 起无人写），`do_op` 去掉 `slot` 参数；随机对拍 `tests/fe_clean_f/run.sh spec`（逐拍比较输出、`rp_q`、`aras_q`、`spec_q` 和 64 项 `st_q / nos_q`）（周期不变）。
- 2026-11-29 清理 E：改名 `ptab_write_enable` → `s2_wr_req`、`ptab_base_pc` → `s2_base_pc`（S2 块写统一 FTQ；`front_pred_path` 里对应 `bpu_s2_wr_req` / `bpu_s2_base_pc`）（只改名字，周期不变）。
- 2026-11-29 清理 D：去重（周期不变）。`bpu_uftb` / `bpu_ftb_tab` 各自的 `set_idx` / `norm_tag` 合为 `bpu_stage_pkg::ftb_set_hash` / `ftb_tag_hash`（宽度作参数，调用处截位），两处预译码清槽的 `clr_car / clr_vok / clr_off` 合为 `ftb_clr_pos`；逐槽清除循环未合并（`u_ftb0` 是 `uftb_ent_t` 原地改整组，`u_ftb1` 是 `ftb_ent_t` 取出单项并记路号，类型和结构都不同）。`make_ah_ex_tage_index` / `make_ah_itt_index` 改为调用共用散列核 `ah_idx_hash` / `ah_tag_hash` / `ah_tag_salt`；`bpu.sv` 的读发起不再传占位参数，改用只算索引的 `ah_ex_tage_idx` / `ah_itt_idx`（读索引的 `w` / `tag` 字段原本无人读，现为 0），`ah_rd_ex_fh_eff`（整个 `ex_fh_t`）收为 `ah_rd_key_fh`（`ex_fh0_t`）。`bpu_hist_vec` 的 `rotl_const_ex` / `rotl_sym_ex` 与 `bpu_spec` 的 `arch_rotl_*` 逐字相同，移入 `bpu_stage_pkg` 一份（函数体未改，`bpu_hist_vec` 两种写法的形式等价不受影响，未重证；`-DSYNTHESIS` 下新旧 `bpu_hist_vec` 随机对拍 0 差）。`bpu_spec::arch_push_vec` 与 `bpu_hist_vec` 综合写法的折叠更新核心仍是两份：合并要改动已证明等价的综合写法（宽度 3·MAX_SYM 对 24、出位来源环对移位器），需重做形式证明，本轮不做。随机对拍（旧函数副本对新函数，100 万组）0 差。
- 2026-11-29：文档补记 uFTB 目标高位的重拼规则；模型 `s0_lookup_with_ah` 改成与之一致（trace-model 侧修复，RTL 未改），Linux s04 / s12 窗口 RTL 与模型指纹全等。
- 2026-11-29 清理 C：删 EXP-051 2-taken 双块残留（EXP-070 起不再产生）：`bpu.sv` 的 `pair_valid / pair_addr2 / pair_a_len / pair_b_len`、`ptab_is_pair / ptab_base_b / ptab_a_len` 输出（原恒 0）与 `pd_ras_op2 / pd_ras_val2 / pd_nb_base` 输入，`clr_base_eff` 改为直接用 `pd_base`（`pd_nb_base` 恒 0）；`pd_hn` / `hr_push_n` 由 2 位收为 1 位、`pd_hbits` / `hr_push_bits` 由 6 位收为 `HSYM_W` 位；`bpu_cmd` 删 `rr_op2 / rr_val2`；`bpu_spec` 删第二个 `do_op`（槽 1），`pack_syms` 收为单符号 `pack_sym`，`u_r1_ck` 由 `MAX_SYM = 2` 改为 1，删 `hr_push_n ≤ 2` 的 SVA（单符号时 `bpu_hist_vec` 前提恒成立）（周期不变）。
- 2026-11-28 清理：删 `BPU_FAST_OVR`（只取过 1）及慢覆盖状态 `ovr_pend_q` / `ovr_ck_q` / `ovr_out_q` / `ovr_base_q` / `issue_no_ovr`、`bpu_ctl.ovr_pend`、`bpu_cmd` 的 `ovr_pend / ovr_ck / ovr_out` 口与 `act_*` 选择、`bpu_spec.ovr` 口与恒假三目；3-block ahead 键的折叠历史只存 `k = 0` 片（新类型 `ex_fh0_t`，`ah_key_q` / `ah_a1_raw_q` / `r0_q` / `r1_q` / `ftb_rec_t`（`u_rec` SRAM 宽度 −144 位）/ `train_t1_rc_q` 各少 144 位，原 `[2:1]` 片只写不读）；删 `bpu_ftb_tab.clr_hold_valid_q`（只写不读）、包内死项 `bpu_pkg::PC_W / BANK_W`、`bpu_stage_pkg::LANE_W / hist_push / hist_push_sym / ras_push / ras_pop`，`u_rf_rec` / `u_rec` 不再显式传 `WRITE_FIRST`（`ttg_sram_1r1w` 固定写优先）；删不起作用的 `UNUSED*` 豁免，`bpu.sv` 的 `unused_ok` 汇点去掉其实有读者的项（只留 `upd_pc`、`next_rf_blk` 高位）（周期不变；第 4 节 `u_rec` 宏数未重测）。
- 2026-11-28（`rtl/fe-2ahead`）：基于 `main`（`6c42731` Clean BPU v11 + EXP-071 快速 PPA 工具链）重构为 **Pure Single-Set Unified 3-block ahead BPU**，修复 `bpu.sv` `u_spec.issue` 在 `BPU_FAST_OVR=1` 下的 override 门控后通过 `lint`/`lint_chip`/77 程序 `fm_gate`（0 周期差），并在 `eda` 集群完成 `Tier 0-elab` 与 `Tier 1` 实测（含 `BPU_FAST_OVR=0` A/B 对照与 `front_top` 整前端综合）。
- 2026-12-21（Wave 5 `W5-A` `rtl/w5a-fe-ftq-bpu`，0 周期时序 + Bundle D `F16`）：
  1. **`bpu_loop_hw.sv`（`W5-7` R2）**：`t=0` 从纯 FF `r_s3_q.lp_upd` 预读 4 项 `s3_m_exit/s3_post_p1[0..3]`，与 `wm[0..3]` 并行计算 `eff_exit_64/eff_next_64`（消除 64 次 14b 比较且不在 16:1 `off_res` 后串联 S3 匹配），并将 `w_hi0 ± 1` 改为显式 5 级并行前缀树 `inc28_prefix/dec28_prefix`；
  2. **`bpu_s2_late_eval.sv`（`W5-7` R2）**：(a) SC 阈值比较改为 `t=0` 预计算 `b9 - th_h` / `b9 + th_h - 1` 后经显式 3 级 Kogge-Stone `csa_sign9` 并行求 9b 符号位（取代 DC 综合出的慢速 `AD1` 串行行波链）；(b) 将 `use_sc`/`sc_flip` 预折入 `t=0` 查找表 `pre_dir_m0/m1[k][bi]`，省去 `u_eval` 后的分支仲裁逻辑；(c) `skip_k` 维持 `!lp_upd_c.t[k].valid`（因 `after_win=1` 的槽即使 `s2_lp[k].hit=1` 也不更新 LoopPred）。
  3. **`bpu.sv` + `bpu_stage_pkg.sv` + `bpu_types_pkg.sv`（Bundle D `F16`）**：新增 `s3_slim_blk_t`（删 `r_s3_q.blk` 死字段 `valid/sq/ah_hit/s0_aftb_*/ah_dir_itt/g` 并只留 `g_hit`）与 `s3_pred_t`（`s3_fin.ras_val` 64b→38b Sv39；`r0_q/r1_q/r_s3_q.blk.base` 与 `s3_fin.next` 保留全 64b 以精确传递非规范投机取指 PC），在 `bpu.sv` 内以 `blk_pipe_t` 将 `r0_q/r1_q` 其余 Sv39 PC（`ah_key_base`/`prev_base`/`g.ras_val`）压缩为 38b Sv39（保留 `pc_q` 64b 直驱 `icache`），并在 `r0_q/r1_q/r_s3_q/bpu_rf_rec_t` 中裁除 `ex_fh[1..2]` 恒 0 高位 18b（`u_rf_rec` 519b→501b，保留 `base`/`next` 64b 后较原 F16 仅 +156 FF，0 周期等价）。
  - **实测验证（R2，12nm 商用工艺 Tier 2c DC `ULVT=0`/8C，0 port misses，58 处 UID-95 均为 F16 已删寄存器 `set_register_merging`）**：vs `w4e_g3_r2_dc/bpu_cand`（`8a90296`），面积 `909,143.44 → 907,372.48 µm²`（−1,770.96 µm²，Seq `77,364 → 76,508` **−856 FF**），WNS `−0.42 → −0.41 ns`（**+10 ps**；较 R1 `−0.43 ns` +20 ps，top r2r 已转为未拥有 `u_arrays/uftb_wr_w18_q → u_ftb0/w1_pay_q`），TNS `−12,437.50 → −11,824.82 ns`（**−612.68 ns**），违规路径 `46,377 → 45,836`；vs `w4a_fe_dc/bpu`（`−0.41 ns`）持平 WNS 且 TNS −447.41 ns、面积 −2,068.99 µm²。`bpu_s3_late_eq` 100k（sim/synth + 4/4 FI）、`lp_wrap_tb`（28b `inc/dec` 边界+wrap+`s3_m_exit` + 3/3 FI）、`lint` 0 警告、8T `fm_gate 78/78 PASS`（0 周期差）。
- 2026-12-25（Wave 8 `W8-B` `rtl/w8b-bpu`，严格 0 周期 4 刀纯 RTL 关键路径切分，零模型/零接口变动）：① **`C2a`（`bpu.sv`）**：增 `256×10b` 纯 FF 影子阵列 `rf_head_arr_q` + `16×10b` 分拍寄存 `rf_head_b_q`（Cycle T-1 `next_rf_blk[7:4]` 16:1 + Cycle T `rf_blk[3:0]` 16:1），切离 `u_rf_rec` `256×140` SRAM `CK→Q` 对 `u_spec/u_r1_ck` 的驱动（附非综合 SVA 逐拍比对 `rf_head_sel === rf_rc.ck.head`）；② **`C2c`（`bpu_types_pkg.sv` / `bpu_s2_late_eval.sv` / `bpu.sv`）**：将 `s3_can_skip_mask` 迁至 S3 纯 FF `bpu_s3_can_skip_mask(r_s3_q)`（`s3_blk_t` 删 16b `can_skip_mask` 换 4b `s3_in_rng` + 4b `s3_final_dir`，净省 `−8` FF），并以 `after_win = |(s3_slot_tk_pre & off_gt[k])` 解耦 `s3_win → final_dir / lp_upd`；③ **`C2b`（`bpu_spec.sv`）**：`u_q1` 写死 `sym_n=4'd1` 并提升 `use_q1 = !refetch && issue && g0_h_en` 至末级 `spec_d` mux（附 SVA 断言 `!(issue && (refetch || h_mode == M_CK))`）；④ **`#100`（`bpu_sc_hist.sv`）**：`push_scalar_blk` `imli` 改 2 级 Pair-A/Pair-B 并行 MUX3 + 2 位 `inc_after`，并将互斥的 `use_s0` 提至 `spec_sc_d` 末级 2:1 mux。验证闭环：`doc_lint=0`、`svlint=0`、`lint.sh 42 dirs+chip+soc=0`、`fm_gate 85/85 PASS (cycle_diffs=0)`、4 套 eq+FI（`w8b_bpu_eq`/`bpu_s3_late_eq`/`bpu_aftb_eq`/`bpu_btbx_eq` 12/12 FI + 4 种子随机复位）全过、Yosys+Bitwuzla 形式 CEC 3/3 PROVED + 4/4 FI + `bpu_hist_vec` PROVED；12nm 商用工艺 Tier 2c DC（`ULVT=0`, 8C, `CHAR_TCL_MISSES=0`）vs Wave 6 同 RTL 基线：WNS `−0.3753 → −0.3599 ns`（`+15.4 ps`）、r2r CPL `0.9907 → 0.9646 ns`（`−26.1 ps`）、Area `909.1k → 912.0k µm²`（`+0.32%`, 126 宏不变）、DRC `2/2 → 0/0`，`u_rf_rec`/`rf_head`/`can_skip` 全 `0/100` 退出 Top-100。
- 2026-12-21（Wave 6 `W6-D` `rtl/w6d-bpu` Commit 1，0 周期时序修复）：打破 Wave 5 `bpu` 顶部 `pc_q_reg[34] -> u_eval -> s0_blk_hist[bwd][0] -> u_sc_hist/spec_sc_q_reg[imli][0..7]/D`（`1.1012 ns`，37 级）：① `bpu_eval.sv` 将 `s0_bnd_nz`/`s0_nslots` 与 `block_bnd(s0_base)` 64 位加法器/比较器/判零树解耦（等价重写为 `s0_base[XLEN_BITS-1:5] != '1` 与 `s0_base[11:5]` 跨页检测），并将 `s0_bhi_lt_p1`/`s0_bhi_lt_m1` 改为零加法器边界判断（`!= 18'h3ffff` / `== 18'd0`）；② `bpu_sc_hist.sv` 将 `spec_sc_q[imli]` 饱和递增/清零后的 `s0_sc_next` 选择压平至末级并行 MUX（零行为变更，严格 0 周期等价）。
- 2026-11-28（`rtl/fe-2ahead`）：文档按 TEMPLATE 十节重排（新增第 2 节常量表、第 3 节端口表、文件行数），补 SRAM 复位清零说明，门禁改为对 `scripts/ref_cycles.txt`；`front_top` 的 32 KiB ICache 数字标为已被取代。
