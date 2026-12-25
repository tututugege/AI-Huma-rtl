# Lean 4 Mirror Specification (Uncompiled Reference Mirror)

> **IMPORTANT HONESTY & AUDIT NOTICE**:
> The Lean 4 toolchain (`lean` / `lake` / `elan`) is **NOT** pre-installed on `dev-host` or the offline `eda` compute cluster.
> Consequently, the `.lean` files in this directory are **uncompiled specification mirrors** showing how the exact protocol definitions, inductive invariants, and theorem statements map to Lean 4 dependent types.
>
> **ALL machine-checked, zero-`sorry`, zero-unchecked-axiom unbounded proofs** in this pilot are executed and verified with **exit code 0** by our installed formal verification stack:
> 1. **SMT-LIB2 Unbounded Inductive Invariant Proofs** (`../smt/prove_pilot1_rename.py`, `../smt/prove_pilot2_lsu.py`) — independently verified by **Bitwuzla 0.11.1** AND **Z3 4.15.5**.
> 2. **Direct-RTL SymbiYosys Unbounded Proofs** (`../sby/*.sby`) — verified directly on production SystemVerilog RTL via **Yosys 0.71+52 + yosys-slang + SBY v0.71 + smtbmc/Bitwuzla**.
> 3. **Closed-Loop Verilator 5.052 SVA + Adversarial Vector Validation** (`../rtl_val/`).
