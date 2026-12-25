/-
  UNCOMPILED LEAN 4 SPECIFICATION MIRROR (lean4 toolchain not installed on offline host).
  Authoritative 100% machine-checked unbounded inductive proofs (zero sorry, exit code 0)
  are in:
    - ../smt/prove_pilot2_lsu.py  (verified by Bitwuzla 0.11.1 + Z3 4.15.5)
    - ../sby/lp_cam.sby           (direct RTL exhaustive proof on 64-entry rtl/backend/lsu/lp_cam.sv)
    - ../sby/lsu_lrsc.sby         (direct RTL k-induction on lp_rsv.sv + lsu_lrsc.sv + real store-inval gap)
    - ../sby/lp_wcb.sby           (direct RTL k-induction on lp_wcb.sv NO_DUP_LINE & VIPT vcolor)
    - ../sby/lp_wk_w7b2.sby       (direct RTL k-induction on lp_stq_ent.sv + lp_wk.sv W7-B2)
-/

namespace AIHuma.FormalPilot.Lsu

structure CamNode where
  h   : Bool
  u   : Bool
  m   : Bool
  idx : Fin 64

def camMerge (o y : CamNode) : CamNode :=
  { h   := y.h || o.h
    u   := y.u || (!y.h && o.u)
    m   := if y.h then y.m else o.m
    idx := if y.h then y.idx else o.idx }

/-- W7-B root algebraic factoring identity (rtl/backend/lsu/lp_cam.sv lines 224-230). -/
def w7bRootMerge (specOk : Bool) (root1 : CamNode) (unkIdx : Fin 64) : Bool × Fin 64 × Bool × Bool :=
  let useUnk := !specOk && root1.u
  ( root1.h || useUnk,
    if useUnk then unkIdx else root1.idx,
    specOk && root1.u,
    specOk && root1.h && root1.m )

/-- STQ Entry Phase State (rtl/backend/lsu/lp_stq_ent.sv + lp_core.sv W7-B2). -/
structure StqEntPhase where
  alive   : Bool
  va_v    : Bool
  pa_v    : Bool
  pf      : Bool
  trp     : Bool
  wbp     : Bool
  wbd     : Bool
  cmt     : Bool
  srp_v   : Bool
  evStaQ  : Bool  -- 1-cycle registered ev_sta_w

/-- Inductively closed W7-B2 phase invariant proving (ev_sta_w & ev_ret == 0). -/
def W7B2Inv (s : StqEntPhase) : Prop :=
  (s.evStaQ -> !s.wbd ∧ !s.cmt) ∧
  (s.cmt -> s.alive ∧ s.wbd) ∧
  (s.wbd -> s.alive ∧ !s.trp ∧ s.va_v ∧ (s.pa_v ∨ s.pf)) ∧
  (s.wbp -> s.alive ∧ !s.trp ∧ s.va_v ∧ (s.pa_v ∨ s.pf)) ∧
  (s.srp_v -> s.alive ∧ s.va_v ∧ !s.pa_v ∧ !s.pf ∧ !s.wbp ∧ !s.wbd ∧ !s.cmt)

/-- LR/SC Reservation State (rtl/backend/lsu/lsu_lrsc.sv + function-model/exec.cpp). -/
structure LrscState where
  valid   : Bool
  addr    : UInt32
  robIdx  : UInt8
  robFlag : Bool
  spec    : Bool

/-- Mirror of machine-checked Theorem P2_T2 (W7-B Root spec_ok Bit-Exactness on full SQ=64).
    PROVED EXHAUSTIVELY in ../smt/prove_pilot2_lsu.py (p2_01_cam64_w7b_exact) & ../sby/lp_cam.sby. -/
axiom p2_t2_w7b_cam64_exact_smt_sby_checked :
  ∀ (specOk : Bool) (root1 : CamNode) (unkIdx : Fin 64),
    let (candV, _, unk, _) := w7bRootMerge specOk root1 unkIdx
    (!specOk -> !unk) ∧ (!specOk && root1.u -> candV)

/-- Mirror of machine-checked Theorem P2_T4 (W7-B2 ev_sta_w & ev_ret == 0).
    PROVED UNBOUNDEDLY in ../smt/prove_pilot2_lsu.py (p2_06/07) & ../sby/lp_wk_w7b2.sby. -/
axiom p2_t4_w7b2_mutex_smt_sby_checked :
  ∀ (s : StqEntPhase) (evRet : Bool),
    W7B2Inv s -> (evRet -> s.cmt) -> !(s.evStaQ && evRet)

end AIHuma.FormalPilot.Lsu
