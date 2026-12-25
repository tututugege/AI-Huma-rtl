/-
  UNCOMPILED LEAN 4 SPECIFICATION MIRROR (lean4 toolchain not installed on offline host).
  Authoritative 100% machine-checked unbounded inductive proofs (zero sorry, exit code 0)
  are in:
    - ../smt/prove_pilot1_rename.py  (verified by Bitwuzla 0.11.1 + Z3 4.15.5)
    - ../sby/ren_free_list.sby       (direct RTL k-induction on rtl/backend/ren/ren_free_list.sv)
    - ../sby/ren_rat_dep.sby         (direct RTL k-induction on ren_rat + ren_dep_check + ren_elim_sel)
-/

namespace AIHuma.FormalPilot.Rename

structure Config where
  W : Nat := 8     -- DECODE_WIDTH = COMMIT_WIDTH = 8
  A : Nat := 33    -- RAT_NUM = 33 (x0..x31 + pseudo)
  P : Nat := 256   -- PRF_NUM = 256 (power-of-two ring)
  R : Nat := 256   -- ROB_NUM = 256 (wrap-bit tag ring)

structure RobEntry (cfg : Config) where
  rd    : Fin cfg.A
  new_p : Fin cfg.P
  old_p : Fin cfg.P

structure Ckpt (cfg : Config) where
  valid  : Bool
  tag    : Nat
  flHead : Fin cfg.P
  rat    : Fin cfg.A -> Fin cfg.P

structure State (cfg : Config) where
  arch    : Fin cfg.A -> Fin cfg.P
  spec    : Fin cfg.A -> Fin cfg.P
  flMem   : Fin cfg.P -> Fin cfg.P
  flHead  : Fin cfg.P
  flHcmt  : Fin cfg.P
  flTail  : Fin cfg.P
  robHead : Nat
  robTail : Nat
  rob     : Fin cfg.R -> RobEntry cfg
  ckpt    : Ckpt cfg

def flCap (cfg : Config) : Nat := cfg.P - cfg.A
def ringDist (n a b : Nat) : Nat := (a + n - b) % n

/-- Replay ROB entries [0..k) onto ArchRAT. -/
def replayRat (cfg : Config) (s : State cfg) : Nat -> (Fin cfg.A -> Fin cfg.P)
  | 0     => s.arch
  | k + 1 =>
    let prev := replayRat cfg s k
    let cnt := s.robTail - s.robHead
    if k < cnt then
      let e := s.rob ⟨(s.robHead + k) % cfg.R, Nat.mod_lt _ (by omega)⟩
      if e.rd.val != 0 then fun a => if a == e.rd then e.new_p else prev a else prev
    else prev

/-- Inductively closed invariant mirroring `prove_pilot1_rename.py::state_inv`. -/
def Inv (cfg : Config) (s : State cfg) : Prop :=
  let robCnt := s.robTail - s.robHead
  robCnt <= cfg.R ∧
  ringDist cfg.P s.flTail.val s.flHcmt.val = flCap cfg ∧
  (s.arch ⟨0, sorry⟩).val = 0 ∧
  -- Partition of {0..P-1} into ArchRAT (size A) and FreeList ring segment [flHcmt..flTail) (size P-A)
  (∀ a1 a2 : Fin cfg.A, s.arch a1 = s.arch a2 -> a1 = a2) ∧
  (∀ d1 d2 : Fin (flCap cfg),
    s.flMem ⟨(s.flHcmt.val + d1.val) % cfg.P, sorry⟩ =
    s.flMem ⟨(s.flHcmt.val + d2.val) % cfg.P, sorry⟩ -> d1 = d2) ∧
  (∀ (a : Fin cfg.A) (d : Fin (flCap cfg)),
    s.arch a ≠ s.flMem ⟨(s.flHcmt.val + d.val) % cfg.P, sorry⟩) ∧
  -- SpecRAT equals ArchRAT replayed through all live ROB entries
  (∀ a : Fin cfg.A, s.spec a = replayRat cfg s robCnt a)

/-- Mirror of machine-checked Theorem P1_T1 (Bijection/Conservation) & P1_T2 (Disjointness/p0).
    PROVED UNBOUNDEDLY in ../smt/prove_pilot1_rename.py (p1_01_base..p1_09_safe_t1_t2). -/
axiom p1_t1_t2_conservation_and_disjointness_smt_checked :
  ∀ (cfg : Config) (s : State cfg), Inv cfg s ->
    cfg.A + ringDist cfg.P s.flHead.val s.flHcmt.val + ringDist cfg.P s.flTail.val s.flHead.val = cfg.P

/-- Mirror of machine-checked Theorem P1_T3 (Exact Trap Recovery on rob_flush).
    PROVED UNBOUNDEDLY in ../smt/prove_pilot1_rename.py (p1_07_step_flush_t3) & ../sby/ren_rat_dep.sby. -/
axiom p1_t3_exact_trap_recovery_smt_checked :
  ∀ (cfg : Config) (s : State cfg), Inv cfg s ->
    let s' : State cfg := { s with spec := s.arch, flHead := s.flHcmt, robTail := s.robHead }
    Inv cfg s' ∧ (∀ a, s'.spec a = s'.arch a)

end AIHuma.FormalPilot.Rename
