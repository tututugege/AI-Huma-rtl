# AI-Huma Formal Protocol Proof Pilot (`tests/formal_pilot/`)

Machine-checked, unbounded inductive formal verification pilot for AI-Huma's two highest-concurrency microarchitectural protocols:
1. **Protocol Pilot 1**: 8-wide Rename + FreeList + ROB Flush/Recovery + Move-Elimination Refcount (`rtl/backend/ren/`, `rtl/backend/rob/`).
2. **Protocol Pilot 2**: LSU Store-to-Load Forwarding (`lp_cam` W7-B) + Sidecar RawQueue (`lp_rawq`) + Micro-WCB (`lp_wcb`) + LR/SC Reservation (`lp_rsv` / `lsu_lrsc`) + W7-B2 Structural Mutual Exclusion (`ev_sta_w & ev_ret == 0`).

## Directory Structure

- `smt/`: Compositional unbounded inductive SMT-LIB2 (`QF_BV`) proof suites (`prove_pilot1_rename.py`, `prove_pilot2_lsu.py`, `run_smt_suite.sh`), independently double-checked by **Bitwuzla 0.11.1** and **Boolector** (plus **Z3 4.15.5** cross-check), including non-vacuity witnesses and 6 fault-injection / real-gap counterexample checks.
- `sby/`: Direct-RTL SymbiYosys (`sby` + `yosys-slang` + `smtbmc/bitwuzla`) unbounded k-induction & exhaustive combinational proofs directly on unmodified production `.sv` modules (`lp_cam.sv`, `lp_rsv.sv` + `lsu_lrsc.sv`, `ren_free_list.sv`, `ren_rat.sv` + `ren_dep_check.sv` + `ren_elim_sel.sv`, `lp_wcb.sv`, `lp_stq_ent.sv` + `lp_wk.sv`), plus Direct-RTL fault-injection counterexample tests (`run_sby_suite.sh`).
- `rtl_val/`: Derived SVA protocol monitors (`sva_formal_pilot.sv`) and Verilator 5.052 validation testbenches (`tb_pilot1_rename_rtl.sv`, `tb_pilot2_lsu_rtl.sv`, `run_verilator_val.sh`) driving SMT-synthesized adversarial corner cases and multi-10K-cycle stress directly against production RTL.
- `lean4_mirror/`: Uncompiled Lean 4 specification mirror (`Pilot1Rename.lean`, `Pilot2Lsu.lean`) documenting syntax correspondence (explicitly separated from the 100% machine-checked SMT/SBY proofs since `lean` is not installed on the offline cluster).

See `../../docs/formal_pilot.md` for full theorem catalog, real protocol discovery (`LR; ST; SC` intervening-store gap between `function-model` and `rtl`/`trace-model`), counterexample traces, and ROI analysis.
