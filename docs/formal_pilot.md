# Formal Protocol Verification Pilot (`tests/formal_pilot/`)

> Status: **Pilot Complete (100% Machine-Checked, Zero `sorry`, Zero Unproven Axioms)**
> Branch: `rtl/lean4-formal` (base `rtl/main @ 759cfba`, zero production `.sv` edits)
> Entrypoint: `bash tests/formal_pilot/run_all.sh`

## 1. Objective & Tooling Architecture

Dynamic simulation (`fm_gate`, SPEC06, Linux 26-window, RV64GC Fuzzer) cannot exhaustively cover multi-event same-cycle concurrency corners (e.g., simultaneous 8-wide commit + 8-wide rename + intra-group RAW/WAW + move-elimination + branch mispredict rollback + wrapped circular buffers). This pilot evaluates **machine-checked, unbounded inductive formal protocol proofs** on AI-Huma's two highest-concurrency control protocols:

1. **Pilot 1 — Rename + FreeList + ROB Flush/Recovery + Move-Elimination Refcount** (`rtl/backend/ren/`, `rtl/backend/rob/`).
2. **Pilot 2 — LSU Store-to-Load Forwarding (`lp_cam` W7-B) + Sidecar RawQueue (`lp_rawq`) + Micro-WCB (`lp_wcb`) + LR/SC Reservation (`lp_rsv` / `lsu_lrsc`) + W7-B2 Structural Mutual Exclusion (`lp_stq_ent` / `lp_wk`)**.

### Formal Stack (100% Installed & Offline on EDA Cluster)

| Layer | Engine & Version | Role | Machine-Checked? |
|---|---|---|---|
| **Layer 1: Protocol Induction** | SMT-LIB2 (`QF_BV`) dual-checked by **Bitwuzla 0.11.1** + **Boolector** (plus **Z3 4.15.5** cross-check) | Unbounded inductive proofs (Base + Inductive Step) of abstract architectural/microarchitectural protocols + non-vacuity witnesses + fault-injection counterexamples | **YES** (30/30 obligations × 2 solvers = **60/60 PASS**, exit code `0`) |
| **Layer 2: Direct-RTL Formal** | **SymbiYosys `sby` v0.71** + **Yosys `0.71+52`** + **`yosys-slang`** + **`yosys-smtbmc`/Bitwuzla 0.11.1** | Unbounded k-induction & exhaustive combinational proofs **directly on unmodified production `.sv` modules**, eliminating Spec-to-RTL drift | **YES** (8/8 proofs PASS + 3/3 Direct-RTL FI CEX caught = **11/11 PASS**, `1m19s`) |
| **Layer 3: Closed-Loop RTL + SVA** | **Verilator 5.052** (`-Wall --assert --x-initial unique`) | Derived SVA protocol monitors (`sva_formal_pilot.sv`) + SMT-synthesized adversarial corner vectors + multi-10K-cycle stress on production RTL | **YES** (Pilot 1 & Pilot 2 **100% PASS**, exit code `0`) |
| **Lean 4 Mirror** | `tests/formal_pilot/lean4_mirror/*.lean` | Executable specification mirror showing direct correspondence with the proved SMT invariants | **NO** (`lean` is not installed on offline dev/EDA hosts; explicitly separated from authoritative machine-checked proofs) |

---

## 2. Pilot 1: Rename + FreeList + ROB Flush/Recovery

### 2.1 Compositional Unbounded Inductive Proof (`tests/formal_pilot/smt/prove_pilot1_rename.py`)

Rather than feeding a monolithic 8-wide transition + quadratic `distinct(16 × 4b)` (which hits Haken's exponential Pigeonhole Principle lower bound in CDCL), the proof uses two reusable proof-engineering techniques:
- **Explicit Ghost Inverse Bijection (`inv_map`)**: Replaces quadratic distinctness with linear bijective coupling (`inv[tbl[i]] == i` and `tbl[inv[p]] == p`), yielding a `>150×` solver speedup on flush/mispredict transitions (`p1_07_step_flush_t3`: `0.398s` Bitwuzla).
- **Compositional 8-Wide Decomposition**: Proves 1-wide Commit and 1-wide Rename preserve the full inductive invariant `Inv(S)`, then proves 8-wide parallel RTL Commit (`commit8`) and 8-wide parallel RTL Rename (`rename8`, including intra-group RAW/WAW hazard forwarding) are bit-exact equal to 8 sequential 1-wide steps, and proves simultaneous 8-wide Commit + 8-wide Rename commutes with `seq(commit8, rename8)` (zero double-free, zero aliasing).

| # | Obligation | Theorem / Check | Expected | Bitwuzla 0.11.1 | Boolector | Z3 4.15.5 |
|---|---|---|---|---:|---:|---:|
| 1 | `p1_01_base` | Reset satisfies full inductive invariant `Inv(S_0)` | `unsat` | `0.066s` | `0.014s` | `0.036s` |
| 2 | `p1_02_step_commit1` | 1-wide Commit preserves `Inv` (Bijection + FreeList + ROB) | `unsat` | `2.145s` | `3.523s` | — |
| 3 | `p1_03_commit8_eq_seq` | 8-wide parallel Commit == 8 sequential 1-wide Commits | `unsat` | `2.570s` | `3.943s` | `49.833s` |
| 4 | `p1_04_step_rename1` | 1-wide Rename preserves `Inv` (`x0 -> p0` pinned, alloc from FreeList) | `unsat` | `3.783s` | `9.188s` | — |
| 5 | `p1_05_rename8_eq_seq` | 8-wide parallel Rename (RAW/WAW bypass) == 8 sequential 1-wide Renames | `unsat` | `2.399s` | `4.612s` | `12.860s` |
| 6 | `p1_06_simul_commute` | Simultaneous 8-wide Commit + 8-wide Rename == `rename8(commit8(S))` | `unsat` | `1.805s` | `2.962s` | `3.639s` |
| 7 | `p1_07_step_flush_t3` | **T3 (Exact Trap Recovery)**: `rob_flush` restores `SpecRAT == ArchRAT` & `FreeList == Universe \ ArchRAT` + preserves `Inv` | `unsat` | `0.398s` | `2.042s` | `6.886s` |
| 8 | `p1_08_step_mispred_t4` | **T4 (Exact Branch Mispredict Rollback)**: checkpoint & arch-walk rollback restores exact `SpecRAT`, returns all younger `new_preg`s to `FreeList`, preserves older live mappings + `Inv` | `unsat` | `34.283s` | `19.855s` | — |
| 9 | `p1_09_safe_t1_t2` | **T1 & T2 (Conservation & Disjointness)**: `Inv(S) => |ArchRAT_live| + |InFlight_new_pregs| + |FreeList| == PRF_NUM` & pairwise disjoint + `p0` never allocated | `unsat` | `8.699s` | `11.608s` | — |
| 10 | `p1_10_t5_full256_bypass` | **T5 (Full-Scale W=8, A=32, P=256)**: RTL `ren_dep_check` + `ren_last_write` + `ren_elim_sel` exact equivalence to sequential 8-wide RAW/WAW semantics | `unsat` | `4.296s` | `9.722s` | — |
| 11 | `p1_11_t6_me_base` | **T6 (Move-Elimination `ren_arch_cnt`)**: Reset base case (`cnt[p] == |{a: ArchRAT[a]==p}|`) | `unsat` | `0.016s` | `0.004s` | `0.019s` |
| 12 | `p1_12a_t6_me_step1` | **T6**: 1-wide Commit preserves `ren_arch_cnt` exact multiplicity & free-eligibility | `unsat` | `1.566s` | `2.870s` | `9.446s` |
| 13 | `p1_12b_t6_me_par8_eq` | **T6**: 8-wide parallel refcount delta + `free_old` decision == 8 sequential commits | `unsat` | `34.378s` | `23.479s` | — |
| 14 | `p1_13_non_vacuity` | Non-vacuity witness: wrapped ROB + wrapped FreeList + active checkpoint satisfies `Inv(S)` | `sat` | `0.048s` | `0.032s` | `0.077s` |
| 15 | `p1_14_fi1_mispred_bug` | **FI-1**: Off-by-one mispredict FreeList `head` restore automatically yields minimal CEX | `sat` | `0.133s` | `0.076s` | `0.137s` |
| 16 | `p1_15_fi2_bypass_bug` | **FI-2**: Missing WAW/RAW lane priority in 8-wide bypass automatically yields minimal CEX | `sat` | `0.243s` | `0.093s` | `0.386s` |

*(Z3 `—` denotes >60s single-solver cap on heavy bitvector steps; Bitwuzla 0.11.1 + Boolector independently proved **16/16**.)*

### 2.2 Direct-RTL SymbiYosys Proofs (`tests/formal_pilot/sby/`)

| Task | Unmodified Production RTL | Scope & Property Proved | Result & Time |
|---|---|---|---|
| `ren_free_list_int_pow2` | `rtl/backend/ren/ren_free_list.sv` | Unbounded k-induction (`POW2=1`, `N=4, C=4, NUM=16, RESV=4`): exact `free_count_q`, `free_ge_q[1..N]`, `win_dirty_q`, trap flush & checkpoint/walk rollback | **PASS** (`6.83s`) |
| `ren_free_list_fp_mod12` | `rtl/backend/ren/ren_free_list.sv` | Unbounded k-induction (`POW2=0`, non-pow2 modulo `NUM=12` FP FreeList path): exact modulo pointer & `free_count_q` invariants | **PASS** (`5.43s`) |
| `ren_rat_dep_prove` | `ren_rat.sv` + `ren_dep_check.sv` + `ren_elim_sel.sv` | Unbounded k-induction: `x0 -> p0` invariance, exact trap & checkpoint recovery, 4-wide RAW/WAW/move-elim bypass equivalence | **PASS** (`5.45s`) |
| `fi_rtl_ren_fl_flush_off1` | Temp copy of `ren_free_list.sv` | Deliberate off-by-one bug in flush `head` restore caught directly by `sby` BMC | **CEX CAUGHT** (`1.16s`) |

---

## 3. Pilot 2: LSU Store-to-Load Forwarding, RawQueue, WCB, LR/SC & W7-B2

### 3.1 Compositional Unbounded Inductive Proof (`tests/formal_pilot/smt/prove_pilot2_lsu.py`)

| # | Obligation | Theorem / Check | Expected | Bitwuzla 0.11.1 | Boolector | Z3 4.15.5 |
|---|---|---|---|---:|---:|---:|
| 1 | `p2_01_cam64_w7b_exact` | **T1 & T2 (Full SQ=64 `lp_cam`)**: W7-B root factoring (`use_unk = !spec_ok && root1.u`) bit-exact equal to golden cyclic youngest-older scan; zero younger/squashed forwarding; `!spec_ok` blocks on unknown older store | `unsat` | `51.854s` | `44.355s` | — |
| 2 | `p2_02_rel32_interval` | **T2b (Full 32-bit PA)**: RTL `rel32_pre_l`/`rel32_pre_s` + `byte_mask15` 100% equivalent to 33-bit exact interval overlap/containment across 4 GiB PA space | `unsat` | `0.303s` | `0.492s` | `0.303s` |
| 3 | `p2_03_stq_rawq_base` | Coupled STQ + Sidecar RawQueue (`lp_rawq`) reset satisfies `Inv_LSU` | `unsat` | `0.014s` | `0.003s` | `0.021s` |
| 4 | `p2_04_stq_rawq_step` | Coupled STQ + RawQueue step (alloc, STA, commit, mispredict, flush, wake) preserves monotonic age & no-missed-hazard invariant | `unsat` | `5.802s` | `7.175s` | `27.861s` |
| 5 | `p2_05_lrsc_spec_safe` | **T3 (LR/SC `V-4`/`D23`)**: `exc_clear` / `pf_clear` unconditionally clears `valid_q`; `flush` / `mispred` squashing speculative `LR` clears `valid_q`; committed `LR` survives non-exception flush; `valid_q || !spec_q` | `unsat` | `0.010s` | `0.003s` | `0.025s` |
| 6 | `p2_06_w7b2_base` | **T4 (W7-B2)**: Reset satisfies `lp_stq_ent` phase invariant | `unsat` | `0.012s` | `0.002s` | `0.019s` |
| 7 | `p2_07_w7b2_step` | **T4 (W7-B2)**: Inductive step proves `!(ev_sta_w & ev_ret)` structurally for all reachable states (commit requires `wbd=1`, whereas STA event requires `addr_v=0 && wbd=0`) | `unsat` | `0.013s` | `0.005s` | `0.021s` |
| 8 | `p2_08_wcb_base` | **T5 (Micro-WCB)**: Reset satisfies `NO_DUP_LINE`, VIPT `vcolor` isolation, strict age antisymmetry | `unsat` | `0.012s` | `0.001s` | `0.018s` |
| 9 | `p2_09_wcb_step` | **T5 (Micro-WCB)**: Coalesce/alloc/drain/invalidate step preserves `NO_DUP_LINE`, VIPT `vcolor`, and strict total age order | `unsat` | `0.140s` | `0.165s` | `0.250s` |
| 10 | `p2_10_non_vacuity_cam` | Non-vacuity witness: wrapped 64-entry STQ (`head=56, count=64, snap=1`) with simultaneous older hit & unknown older store | `sat` | `0.016s` | `0.004s` | `0.028s` |
| 11 | `p2_11_fi3_cam_no_specok` | **FI-3**: Dropping `!spec_ok` guard in W7-B root yields minimal CEX (`head=11, spec_ok=0, rtl_cand=11 != ref_cand=63`) | `sat` | `0.158s` | `0.125s` | `0.092s` |
| 12 | `p2_12_fi4_lrsc_no_exc` | **FI-4**: Dropping `exc_clear` in `lsu_lrsc` yields minimal CEX (`v_q=1, spec_q=0, exc_clear=1 => v_d=1`) | `sat` | `0.018s` | `0.005s` | `0.026s` |
| 13 | `p2_13_real_lrsc_st_gap` | **REAL GAP**: Proves committed same-hart store to `reserve_addr` fails to clear `rsv_valid_q` in current `lp_rsv` (see §4) | `sat` | `0.018s` | `0.003s` | `0.028s` |
| 14 | `p2_14_fi5_w7b2_no_wbd` | **FI-5**: Allowing commit without `wbd=1` breaks W7-B2 mutual exclusion (`s0_wbd=0, cm_go=1 => s1_cmt=1`) | `sat` | `0.015s` | `0.009s` | `0.022s` |

### 3.2 Direct-RTL SymbiYosys Proofs (`tests/formal_pilot/sby/`)

| Task | Unmodified Production RTL | Scope & Property Proved | Result & Time |
|---|---|---|---|
| `lp_cam_64_prove` | **Full 64-entry** `rtl/backend/lsu/lp_cam.sv` | Exhaustive proof: leaf0 exact 32-bit/12-bit interval equivalence + full 64-entry cyclic priority tree & W7-B `use_unk = !spec_ok && root1.u` + zero younger/squashed forwarding | **PASS** (`55.71s`) |
| `lsu_lrsc_prove` | `lp_rsv.sv` + `lsu_lrsc.sv` | Unbounded k-induction: `exc_clear`/`pf_clear`/`flush`/`mispred` safety & `valid_q \|\| !spec_q` hygiene | **PASS** (`0.53s`) |
| `lsu_lrsc_gap_check` | `lp_rsv.sv` + `lsu_lrsc.sv` | Direct-RTL check for intervening committed store invalidation (catches real gap §4!) | **GAP CAUGHT** (`0.58s`) |
| `lp_wcb_prove` | `rtl/backend/lsu/lp_wcb.sv` | Unbounded k-induction: `NO_DUP_LINE`, VIPT `vcolor` safety, strict age antisymmetry | **PASS** (`5.63s`) |
| `lp_wk_w7b2_prove` | `lp_stq_ent.sv` + `lp_wk.sv` | Unbounded k-induction on `lp_stq_ent` phase (`!(ev_sta_w & ev_ret)`) + exhaustive equivalence of W7-B2 `lp_wk` single-event mux vs priority encoder | **PASS** (`1.36s`) |
| `fi_rtl_lp_cam_no_specok` | Temp copy of `lp_cam.sv` | Deliberate removal of `!spec_ok` guard caught directly on 64-entry RTL | **CEX CAUGHT** (`6.20s`) |
| `fi_rtl_lrsc_no_exc` | Temp copy of `lsu_lrsc.sv` | Deliberate removal of `!exc_clear` caught directly on RTL | **CEX CAUGHT** (`0.48s`) |

---

## 4. Real Protocol Discrepancy Discovered (`LR; ST; SC` Same-Hart Store Gap)

While proving Pilot 2 Requirement 3 (*"any intervening committed store to the reserved line invalidates `SC`"*), the formal tools **automatically uncovered a genuine, undocumented FM-vs-RTL/TM divergence**:

- **`function-model/exec.cpp`** (lines `1987`, `2023`, `4340`): Every committed store checks `if (state.reserve_valid && state.reserve_addr == p) state.reserve_valid = false;`.
- **`rtl/backend/lsu/lp_rsv.sv`** & **`lsu_lrsc.sv`** and **`trace-model/back-end/Lsu/LsuPipeRequests.cpp` / `LsuPipeWriteback.cpp`**: Neither RTL nor `trace-model` has any store-commit address invalidation port into `lrsc_unit`. Only `sc_clr`, `pf_any`, `rb_exception`, `rb_flush && spec`, and `mispred && spec && younger` clear `rsv_valid_q`.
- **Concrete Architectural Divergence**: On `LR.W t0, (a0); SW t1, (a0); SC.W t2, t3, (a0)` (same physical address, same hart, no exception):
  - `function-model` returns `t2 = 1` (SC fails, memory retains `t1`).
  - `rtl` and `trace-model` return `t2 = 0` (SC succeeds, memory overwritten with `t3`).
- **Independently Reproduced in All 3 Layers**:
  1. SMT (`p2_13_real_lrsc_st_gap`, `0.018s`),
  2. Direct-RTL SymbiYosys (`lsu_lrsc_gap_check`, `0.577s`),
  3. Verilator simulation (`tb_pilot2_lsu_rtl.sv`, `[DIAG-REAL-GAP]` on unmodified `lp_rsv.sv`).
- **Disposition**: Left unpatched in production RTL on `rtl/lean4-formal` per scope rules (fixing requires synchronized 3-repo update across `trace-model` + `rtl` and checking RISC-V Zalrsc single-hart constrained-store semantics vs FM lockstep).

---

## 5. Closed-Loop SVA & Verilator RTL Validation (`tests/formal_pilot/rtl_val/`)

Derived invariants are compiled into two non-synthesized SVA monitor modules in `sva_formal_pilot.sv` (`sva_formal_pilot_ren` with 9 assertions; `sva_formal_pilot_lsu` with 7 assertions) and verified via **Verilator 5.052 (`-Wall --assert --x-initial unique`)**:
- **`tb_pilot1_rename_rtl.sv`**: Instantiates production `ren_free_list`, `ren_rat`, `ren_dep_check`, `ren_elim_sel`, `ren_arch_cnt`, `ren_alloc_sel`, `ren_rank`, `ren_last_write` + `sva_formal_pilot_ren`. Drives SMT-synthesized wrapped-ROB/FreeList corners + 20,160+ randomized cycles (`ren_ops=73,547`, `cmt_ops=44,413`, `elims=16,674`, `mispreds=1,293`, `flushes=708`): **100% PASS** (`4.6s`).
- **`tb_pilot2_lsu_rtl.sv`**: Instantiates production `lp_cam`, `lp_wcb`, `lp_stq_ent`, `lp_rsv`, `lsu_lrsc` + `sva_formal_pilot_lsu`. Drives SMT-extracted wrapped-64-STQ / 32-bit interval / `spec_ok` corners + 10,000+ CAM vectors, 500 WCB cycles, 20 W7-B2 lifecycles, and LR/SC V-4/D23 tests: **100% PASS** (`0.055s`), plus live `[DIAG-REAL-GAP]` reproduction.

---

## 6. How to Reproduce

```bash
# 1. Local dev-host: Verilator 5.052 RTL + Derived SVA Validation (JOBS=4)
JOBS=4 bash tests/formal_pilot/rtl_val/run_verilator_val.sh

# 2. EDA cluster (inside an acquired sim node lock via scripts/agent_flow/eda_lock.sh):
bash tests/formal_pilot/smt/run_smt_suite.sh   # 30 SMT obligations x Bitwuzla + Boolector (~1.5 min)
bash tests/formal_pilot/sby/run_sby_suite.sh   # 11 Direct-RTL SBY proofs & FIs (~1.3 min)
```
