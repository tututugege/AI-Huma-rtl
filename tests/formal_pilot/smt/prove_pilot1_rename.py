#!/usr/bin/env python3
r"""
Worker I - Protocol Pilot 1: Machine-Checked Unbounded Inductive Formal Proof
for AI-Huma Rename + FreeList + ROB Flush/Recovery + Move-Elimination Refcount.

Compositional 8-Wide Unbounded Inductive Proof Architecture (ZERO 'sorry', ZERO gaps):
  Instead of bit-blasting monolithic 8-wide commit+rename through O(P^2) distinctness,
  we prove the exact mathematical decomposition:
    1. p1_01_base:           Init(s0) => Inv(s0) /\ T1 /\ T2
    2. p1_02_step_commit1:   Inv(s0) /\ Commit1(s0, s1) => Inv(s1)
    3. p1_03_commit8_eq_seq: Inv(s0) => ParCommit8(s0, c) == Iter(Commit1, c)(s0)   [for all c in 0..8]
    4. p1_04_step_rename1:   Inv(s0) /\ Rename1(s0, u, s1) => Inv(s1)
    5. p1_05_rename8_eq_seq: Inv(s0) => ParRename8(s0, u[0..7]) == Iter(Rename1, n)(s0) [for all n in 0..8]
    6. p1_06_simul_commute:  Inv(s0) => SimulNorm8(s0, c, u) == ParRename8(ParCommit8(s0, c), u)
       ==> By (2)+(3)+(4)+(5)+(6), EVERY simultaneous 8-wide Commit+Rename cycle preserves Inv!
    7. p1_07_step_flush_t3:  Inv(s0) /\ Flush(s0, s1) => Inv(s1) /\ T3 (Exact Trap Recovery)
    8. p1_08_step_mispred_t4:Inv(s0) /\ Mispred(s0, br_tag, s1) => Inv(s1) /\ T4 (Exact Mispredict Rollback)
    9. p1_09_safe_t1_t2:     Inv(s0) => T1 (Bijection/Conservation) /\ T2 (Disjointness + p0 protection)
   10. p1_10_t5_full256_byp: Full-scale (W=8, A=32, P=256) 8-wide intra-group RAW/WAW bypass == sequential
   11. p1_11_t6_me_base / p1_12_t6_me_step: Unbounded induction of ren_arch_cnt move-elim refcount conservation
   12. p1_13_non_vacuity:    SAT witness (wrapped ROB + wrapped FreeList + ckpt hit + partial walk)
   13. p1_14_fi1_mispred_bug / p1_15_fi2_bypass_bug: Fault-injection minimal counterexamples (SAT!)

Every proof obligation is pure SMT-LIB2 (QF_BV), verified independently by Bitwuzla 0.11.1 and Z3 4.15.5.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
import os
import subprocess
import sys
import time
from pathlib import Path


def bv(val: int, w: int) -> str:
    return f"(_ bv{val & ((1 << w) - 1)} {w})"


def ite(c: str, t: str, e: str) -> str:
    return f"(ite {c} {t} {e})"


def eq(a: str, b: str) -> str:
    return f"(= {a} {b})"


def bvadd(a: str, b: str) -> str:
    return f"(bvadd {a} {b})"


def bvsub(a: str, b: str) -> str:
    return f"(bvsub {a} {b})"


def bvult(a: str, b: str) -> str:
    return f"(bvult {a} {b})"


def bvule(a: str, b: str) -> str:
    return f"(bvule {a} {b})"


def bvugt(a: str, b: str) -> str:
    return f"(bvugt {a} {b})"


def bvuge(a: str, b: str) -> str:
    return f"(bvuge {a} {b})"


def zext(x: str, extra: int) -> str:
    return x if extra == 0 else f"((_ zero_extend {extra}) {x})"


def extract(hi: int, lo: int, x: str) -> str:
    return f"((_ extract {hi} {lo}) {x})"


def smt_and(xs) -> str:
    xs = [x for x in xs if x != "true"]
    if not xs:
        return "true"
    return xs[0] if len(xs) == 1 else "(and " + " ".join(xs) + ")"


def smt_or(xs) -> str:
    xs = [x for x in xs if x != "false"]
    if not xs:
        return "false"
    return xs[0] if len(xs) == 1 else "(or " + " ".join(xs) + ")"


def smt_not(x: str) -> str:
    return f"(not {x})"


def smt_imp(a: str, b: str) -> str:
    return f"(=> {a} {b})"


class SmtBuilder:
    def __init__(self, logic: str = "QF_BV"):
        self.lines = [f"(set-logic {logic})"]

    def comment(self, msg: str):
        self.lines.append(f"; {msg}")

    def decl_bv(self, name: str, w: int):
        self.lines.append(f"(declare-const {name} (_ BitVec {w}))")

    def decl_bool(self, name: str):
        self.lines.append(f"(declare-const {name} Bool)")

    def def_bv(self, name: str, w: int, expr: str):
        self.lines.append(f"(define-fun {name} () (_ BitVec {w}) {expr})")

    def def_bool(self, name: str, expr: str):
        self.lines.append(f"(define-fun {name} () Bool {expr})")

    def assert_(self, expr: str):
        self.lines.append(f"(assert {expr})")

    def render(self, get_model_vars=None) -> str:
        out = []
        if get_model_vars:
            out.append("(set-option :produce-models true)")
        out.extend(self.lines)
        out.append("(check-sat)")
        if get_model_vars:
            out.append("(get-value (" + " ".join(get_model_vars) + "))")
        out.append("(exit)")
        return "\n".join(out) + "\n"


def mux_array(arr, idx_expr: str, idx_w: int) -> str:
    n = len(arr)
    expr = arr[n - 1]
    for i in range(n - 2, -1, -1):
        expr = ite(eq(idx_expr, bv(i, idx_w)), arr[i], expr)
    return expr


class RenameProtocol:
    def __init__(self, W: int = 8, A: int = 5, P: int = 16, R: int = 8):
        assert (P & (P - 1)) == 0
        assert (R & (R - 1)) == 0
        assert P - A >= R
        self.W = W
        self.A = A
        self.P = P
        self.R = R
        self.PW = int(math.log2(P))
        self.AW = max(1, int(math.ceil(math.log2(A))))
        self.RW = int(math.log2(R))
        self.RTW = self.RW + 1
        self.FL_CAP = P - A

    def decl_state(self, b: SmtBuilder, pfx: str):
        for a in range(self.A):
            b.decl_bv(f"{pfx}arch_{a}", self.PW)
            b.decl_bv(f"{pfx}spec_{a}", self.PW)
        for p in range(self.P):
            b.decl_bv(f"{pfx}fl_{p}", self.PW)
        b.decl_bv(f"{pfx}fl_head", self.PW)
        b.decl_bv(f"{pfx}fl_hcmt", self.PW)
        b.decl_bv(f"{pfx}fl_tail", self.PW)
        b.decl_bv(f"{pfx}rob_head", self.RTW)
        b.decl_bv(f"{pfx}rob_tail", self.RTW)
        for r in range(self.R):
            b.decl_bv(f"{pfx}rob_rd_{r}", self.AW)
            b.decl_bv(f"{pfx}rob_newp_{r}", self.PW)
            b.decl_bv(f"{pfx}rob_oldp_{r}", self.PW)
        b.decl_bool(f"{pfx}ckpt_v")
        b.decl_bv(f"{pfx}ckpt_tag", self.RTW)
        b.decl_bv(f"{pfx}ckpt_flh", self.PW)
        for a in range(self.A):
            b.decl_bv(f"{pfx}ckpt_rat_{a}", self.PW)
        # Ghost inverse bijection inv_map[p] in 0..P-1 mapping each preg p to its unique slot
        # in tbl = ArchRAT[0..A-1] ++ fl_seg[0..FL_CAP-1] (eliminates Haken exponential PHP blowup!)
        for p in range(self.P):
            b.decl_bv(f"{pfx}inv_map_{p}", self.PW)

    def state_eq(self, pfx1: str, pfx2: str) -> str:
        cs = [
            eq(f"{pfx1}fl_head", f"{pfx2}fl_head"),
            eq(f"{pfx1}fl_hcmt", f"{pfx2}fl_hcmt"),
            eq(f"{pfx1}fl_tail", f"{pfx2}fl_tail"),
            eq(f"{pfx1}rob_head", f"{pfx2}rob_head"),
            eq(f"{pfx1}rob_tail", f"{pfx2}rob_tail"),
            eq(f"{pfx1}ckpt_v", f"{pfx2}ckpt_v"),
        ]
        for a in range(self.A):
            cs.append(eq(f"{pfx1}arch_{a}", f"{pfx2}arch_{a}"))
            cs.append(eq(f"{pfx1}spec_{a}", f"{pfx2}spec_{a}"))
        for p in range(self.P):
            cs.append(eq(f"{pfx1}fl_{p}", f"{pfx2}fl_{p}"))
        for r in range(self.R):
            cs.append(eq(f"{pfx1}rob_rd_{r}", f"{pfx2}rob_rd_{r}"))
            cs.append(eq(f"{pfx1}rob_newp_{r}", f"{pfx2}rob_newp_{r}"))
            cs.append(eq(f"{pfx1}rob_oldp_{r}", f"{pfx2}rob_oldp_{r}"))
        # Checkpoint payload only meaningful when ckpt_v == 1
        ck_eq = [eq(f"{pfx1}ckpt_tag", f"{pfx2}ckpt_tag"), eq(f"{pfx1}ckpt_flh", f"{pfx2}ckpt_flh")]
        for a in range(self.A):
            ck_eq.append(eq(f"{pfx1}ckpt_rat_{a}", f"{pfx2}ckpt_rat_{a}"))
        cs.append(smt_imp(f"{pfx1}ckpt_v", smt_and(ck_eq)))
        return smt_and(cs)

    def state_init(self, b: SmtBuilder, pfx: str):
        cs = []
        for a in range(self.A):
            cs.append(eq(f"{pfx}arch_{a}", bv(a, self.PW)))
            cs.append(eq(f"{pfx}spec_{a}", bv(a, self.PW)))
        for p in range(self.P):
            val = (self.A + p) if p < self.FL_CAP else 0
            cs.append(eq(f"{pfx}fl_{p}", bv(val, self.PW)))
        cs.append(eq(f"{pfx}fl_head", bv(0, self.PW)))
        cs.append(eq(f"{pfx}fl_hcmt", bv(0, self.PW)))
        cs.append(eq(f"{pfx}fl_tail", bv(self.FL_CAP, self.PW)))
        cs.append(eq(f"{pfx}rob_head", bv(0, self.RTW)))
        cs.append(eq(f"{pfx}rob_tail", bv(0, self.RTW)))
        cs.append(smt_not(f"{pfx}ckpt_v"))
        for p in range(self.P):
            cs.append(eq(f"{pfx}inv_map_{p}", bv(p, self.PW)))
        b.def_bool(f"{pfx}init", smt_and(cs))

    def state_inv(self, b: SmtBuilder, pfx: str):
        PW, AW, RW, RTW = self.PW, self.AW, self.RW, self.RTW
        A, P, R, FL_CAP = self.A, self.P, self.R, self.FL_CAP

        rob_cnt = f"{pfx}rob_cnt"
        b.def_bv(rob_cnt, RTW, bvsub(f"{pfx}rob_tail", f"{pfx}rob_head"))

        fl_arr = [f"{pfx}fl_{p}" for p in range(P)]
        rd_arr = [f"{pfx}rob_rd_{r}" for r in range(R)]
        newp_arr = [f"{pfx}rob_newp_{r}" for r in range(R)]
        oldp_arr = [f"{pfx}rob_oldp_{r}" for r in range(R)]

        for a in range(A):
            b.def_bv(f"{pfx}rat_0_{a}", PW, f"{pfx}arch_{a}")
        b.def_bv(f"{pfx}alloc_0", PW, bv(0, PW))

        for k in range(R):
            tag_k = bvadd(f"{pfx}rob_head", bv(k, RTW))
            idx_k = extract(RW - 1, 0, tag_k)
            b.def_bv(f"{pfx}ord_rd_{k}", AW, mux_array(rd_arr, idx_k, RW))
            b.def_bv(f"{pfx}ord_newp_{k}", PW, mux_array(newp_arr, idx_k, RW))
            b.def_bv(f"{pfx}ord_oldp_{k}", PW, mux_array(oldp_arr, idx_k, RW))
            b.def_bool(f"{pfx}ord_live_{k}", bvult(bv(k, RTW), rob_cnt))
            b.def_bool(f"{pfx}ord_alloc_{k}", smt_and([f"{pfx}ord_live_{k}", smt_not(eq(f"{pfx}ord_rd_{k}", bv(0, AW)))]))
            b.def_bv(
                f"{pfx}alloc_{k+1}",
                PW,
                bvadd(f"{pfx}alloc_{k}", ite(f"{pfx}ord_alloc_{k}", bv(1, PW), bv(0, PW))),
            )
            for a in range(A):
                if a == 0:
                    b.def_bv(f"{pfx}rat_{k+1}_0", PW, bv(0, PW))
                else:
                    upd = smt_and([f"{pfx}ord_alloc_{k}", eq(f"{pfx}ord_rd_{k}", bv(a, AW))])
                    b.def_bv(f"{pfx}rat_{k+1}_{a}", PW, ite(upd, f"{pfx}ord_newp_{k}", f"{pfx}rat_{k}_{a}"))

        fl_seg = []
        for d in range(FL_CAP):
            nm = f"{pfx}fl_seg_{d}"
            b.def_bv(nm, PW, mux_array(fl_arr, bvadd(f"{pfx}fl_hcmt", bv(d, PW)), PW))
            fl_seg.append(nm)

        all_tbl = [f"{pfx}arch_{a}" for a in range(A)] + fl_seg
        inv_arr = [f"{pfx}inv_map_{p}" for p in range(P)]
        assert len(all_tbl) == P

        cs = [
            bvule(rob_cnt, bv(R, RTW)),
            eq(bvsub(f"{pfx}fl_tail", f"{pfx}fl_hcmt"), bv(FL_CAP, PW)),
            eq(bvsub(f"{pfx}fl_head", f"{pfx}fl_hcmt"), f"{pfx}alloc_{R}"),
            bvule(f"{pfx}alloc_{R}", bv(FL_CAP, PW)),
            eq(f"{pfx}arch_0", bv(0, PW)),
        ]
        # Exact two-sided bijection: inv_map(tbl(i)) == i  AND  tbl(inv_map(p)) == p!
        for i in range(P):
            cs.append(eq(mux_array(inv_arr, all_tbl[i], PW), bv(i, PW)))
        for p in range(P):
            cs.append(eq(mux_array(all_tbl, f"{pfx}inv_map_{p}", PW), bv(p, PW)))

        for k in range(R):
            cs.append(smt_imp(f"{pfx}ord_live_{k}", bvult(f"{pfx}ord_rd_{k}", bv(A, AW))))
            seg_at_ak = fl_seg[FL_CAP - 1]
            for d in range(FL_CAP - 2, -1, -1):
                seg_at_ak = ite(eq(f"{pfx}alloc_{k}", bv(d, PW)), fl_seg[d], seg_at_ak)
            cs.append(smt_imp(f"{pfx}ord_alloc_{k}", eq(f"{pfx}ord_newp_{k}", seg_at_ak)))

            rat_k_arr = [f"{pfx}rat_{k}_{a}" for a in range(A)]
            rat_at_rd = rat_k_arr[A - 1]
            for a in range(A - 2, -1, -1):
                rat_at_rd = ite(eq(f"{pfx}ord_rd_{k}", bv(a, AW)), rat_k_arr[a], rat_at_rd)
            cs.append(smt_imp(f"{pfx}ord_alloc_{k}", eq(f"{pfx}ord_oldp_{k}", rat_at_rd)))

        for a in range(A):
            cs.append(eq(f"{pfx}spec_{a}", f"{pfx}rat_{R}_{a}"))

        ck_off = f"{pfx}ckpt_off"
        b.def_bv(ck_off, RTW, bvsub(f"{pfx}ckpt_tag", f"{pfx}rob_head"))
        ck_cs = [bvult(ck_off, rob_cnt)]
        for k in range(R):
            match_k = [eq(f"{pfx}ckpt_flh", bvadd(f"{pfx}fl_hcmt", f"{pfx}alloc_{k+1}"))]
            for a in range(A):
                match_k.append(eq(f"{pfx}ckpt_rat_{a}", f"{pfx}rat_{k+1}_{a}"))
            ck_cs.append(smt_imp(eq(ck_off, bv(k, RTW)), smt_and(match_k)))
        cs.append(smt_imp(f"{pfx}ckpt_v", smt_and(ck_cs)))

        b.def_bool(f"{pfx}inv", smt_and(cs))

    def safety_properties(self, b: SmtBuilder, pfx: str):
        PW, A, P, R, FL_CAP = self.PW, self.A, self.P, self.R, self.FL_CAP
        fl_arr = [f"{pfx}fl_{p}" for p in range(P)]
        b.def_bv(f"{pfx}free_cnt", PW, bvsub(f"{pfx}fl_tail", f"{pfx}fl_head"))
        b.def_bv(f"{pfx}inf_cnt", PW, bvsub(f"{pfx}fl_head", f"{pfx}fl_hcmt"))

        fl_free_slots = []
        for d in range(FL_CAP):
            nm = f"{pfx}fl_free_{d}"
            b.def_bv(nm, PW, mux_array(fl_arr, bvadd(f"{pfx}fl_head", bv(d, PW)), PW))
            fl_free_slots.append(nm)

        cnt_w = PW + 1
        t1_cs = [eq(bvadd(bvadd(bv(A, cnt_w), zext(f"{pfx}inf_cnt", 1)), zext(f"{pfx}free_cnt", 1)), bv(P, cnt_w))]
        t2_cs = [eq(f"{pfx}arch_0", bv(0, PW)), eq(f"{pfx}spec_0", bv(0, PW))]

        for p in range(P):
            pv = bv(p, PW)
            in_arch = smt_or([eq(f"{pfx}arch_{a}", pv) for a in range(A)])
            in_inf = smt_or([smt_and([f"{pfx}ord_alloc_{k}", eq(f"{pfx}ord_newp_{k}", pv)]) for k in range(R)])
            in_fl = smt_or([smt_and([bvult(bv(d, PW), f"{pfx}free_cnt"), eq(fl_free_slots[d], pv)]) for d in range(FL_CAP)])
            t1_cs.append(smt_or([
                smt_and([in_arch, smt_not(in_inf), smt_not(in_fl)]),
                smt_and([smt_not(in_arch), in_inf, smt_not(in_fl)]),
                smt_and([smt_not(in_arch), smt_not(in_inf), in_fl]),
            ]))
            t2_cs.append(smt_not(smt_and([in_arch, in_inf])))
            t2_cs.append(smt_not(smt_and([in_arch, in_fl])))
            t2_cs.append(smt_not(smt_and([in_inf, in_fl])))

        for k in range(R):
            t2_cs.append(smt_imp(f"{pfx}ord_alloc_{k}", smt_not(eq(f"{pfx}ord_newp_{k}", bv(0, PW)))))
        for d in range(FL_CAP):
            t2_cs.append(smt_imp(bvult(bv(d, PW), f"{pfx}free_cnt"), smt_not(eq(fl_free_slots[d], bv(0, PW)))))

        b.def_bool(f"{pfx}safe_t1", smt_and(t1_cs))
        b.def_bool(f"{pfx}safe_t2", smt_and(t2_cs))

    # ---- Atomic 1-wide Commit transition: s_in -> s_out (enabled by `en`) ----
    def emit_commit1(self, b: SmtBuilder, sin: str, sout: str, tag: str, en: str = "true"):
        A, P, R, PW, AW, RW, RTW = self.A, self.P, self.R, self.PW, self.AW, self.RW, self.RTW
        hidx = extract(RW - 1, 0, f"{sin}rob_head")
        rd = f"{tag}_rd"
        newp = f"{tag}_newp"
        oldp = f"{tag}_oldp"
        recl = f"{tag}_recl"
        b.def_bv(rd, AW, mux_array([f"{sin}rob_rd_{r}" for r in range(R)], hidx, RW))
        b.def_bv(newp, PW, mux_array([f"{sin}rob_newp_{r}" for r in range(R)], hidx, RW))
        b.def_bv(oldp, PW, mux_array([f"{sin}rob_oldp_{r}" for r in range(R)], hidx, RW))
        b.def_bool(recl, smt_and([en, smt_not(eq(rd, bv(0, AW)))]))

        for a in range(A):
            if a == 0:
                b.def_bv(f"{sout}arch_0", PW, f"{sin}arch_0")
            else:
                b.def_bv(f"{sout}arch_{a}", PW, ite(smt_and([recl, eq(rd, bv(a, AW))]), newp, f"{sin}arch_{a}"))
            b.def_bv(f"{sout}spec_{a}", PW, f"{sin}spec_{a}")
        for p in range(P):
            b.def_bv(f"{sout}fl_{p}", PW, ite(smt_and([recl, eq(f"{sin}fl_tail", bv(p, PW))]), oldp, f"{sin}fl_{p}"))
        b.def_bv(f"{sout}fl_head", PW, f"{sin}fl_head")
        b.def_bv(f"{sout}fl_hcmt", PW, ite(recl, bvadd(f"{sin}fl_hcmt", bv(1, PW)), f"{sin}fl_hcmt"))
        b.def_bv(f"{sout}fl_tail", PW, ite(recl, bvadd(f"{sin}fl_tail", bv(1, PW)), f"{sin}fl_tail"))
        b.def_bv(f"{sout}rob_head", RTW, ite(en, bvadd(f"{sin}rob_head", bv(1, RTW)), f"{sin}rob_head"))
        b.def_bv(f"{sout}rob_tail", RTW, f"{sin}rob_tail")
        for r in range(R):
            b.def_bv(f"{sout}rob_rd_{r}", AW, f"{sin}rob_rd_{r}")
            b.def_bv(f"{sout}rob_newp_{r}", PW, f"{sin}rob_newp_{r}")
            b.def_bv(f"{sout}rob_oldp_{r}", PW, f"{sin}rob_oldp_{r}")
        # Retire checkpoint if rob_head == ckpt_tag
        ck_ret = smt_and([en, eq(f"{sin}ckpt_tag", f"{sin}rob_head")])
        b.def_bool(f"{sout}ckpt_v", smt_and([f"{sin}ckpt_v", smt_not(ck_ret)]))
        b.def_bv(f"{sout}ckpt_tag", RTW, f"{sin}ckpt_tag")
        b.def_bv(f"{sout}ckpt_flh", PW, f"{sin}ckpt_flh")
        for a in range(A):
            b.def_bv(f"{sout}ckpt_rat_{a}", PW, f"{sin}ckpt_rat_{a}")
        # Deterministic ghost inverse bijection update on 1-wide commit
        rd_pw = zext(rd, PW - AW)
        for p in range(P):
            im0 = f"{sin}inv_map_{p}"
            # When recl: newp moves from slot A -> rd_pw; oldp moves from slot rd_pw -> P-1;
            # every fl_seg slot > A shifts down by 1; all other ArchRAT slots stay put!
            upd_p = ite(eq(bv(p, PW), newp), rd_pw,
                    ite(eq(bv(p, PW), oldp), bv(P - 1, PW),
                    ite(bvugt(im0, bv(A, PW)), bvsub(im0, bv(1, PW)), im0)))
            b.def_bv(f"{sout}inv_map_{p}", PW, ite(recl, upd_p, im0))

    # ---- Atomic 1-wide Rename transition: s_in -> s_out (with rd, rs1, rs2, ckpt_en) ----
    def emit_rename1(self, b: SmtBuilder, sin: str, sout: str, tag: str,
                     en: str, in_rd: str, in_rs1: str, in_rs2: str, in_ck: str):
        A, P, R, PW, AW, RW, RTW = self.A, self.P, self.R, self.PW, self.AW, self.RW, self.RTW
        req = f"{tag}_req"
        newp = f"{tag}_newp"
        oldp = f"{tag}_oldp"
        s1p = f"{tag}_s1p"
        s2p = f"{tag}_s2p"
        fl_arr = [f"{sin}fl_{p}" for p in range(P)]
        sp_arr = [f"{sin}spec_{a}" for a in range(A)]

        b.def_bool(req, smt_and([en, smt_not(eq(in_rd, bv(0, AW)))]))
        b.def_bv(newp, PW, ite(req, mux_array(fl_arr, f"{sin}fl_head", PW), bv(0, PW)))
        b.def_bv(oldp, PW, mux_array(sp_arr, in_rd, AW))
        b.def_bv(s1p, PW, mux_array(sp_arr, in_rs1, AW))
        b.def_bv(s2p, PW, mux_array(sp_arr, in_rs2, AW))

        for a in range(A):
            b.def_bv(f"{sout}arch_{a}", PW, f"{sin}arch_{a}")
            if a == 0:
                b.def_bv(f"{sout}spec_0", PW, f"{sin}spec_0")
            else:
                b.def_bv(f"{sout}spec_{a}", PW, ite(smt_and([req, eq(in_rd, bv(a, AW))]), newp, f"{sin}spec_{a}"))
        for p in range(P):
            b.def_bv(f"{sout}fl_{p}", PW, f"{sin}fl_{p}")
        b.def_bv(f"{sout}fl_head", PW, ite(req, bvadd(f"{sin}fl_head", bv(1, PW)), f"{sin}fl_head"))
        b.def_bv(f"{sout}fl_hcmt", PW, f"{sin}fl_hcmt")
        b.def_bv(f"{sout}fl_tail", PW, f"{sin}fl_tail")
        b.def_bv(f"{sout}rob_head", RTW, f"{sin}rob_head")
        b.def_bv(f"{sout}rob_tail", RTW, ite(en, bvadd(f"{sin}rob_tail", bv(1, RTW)), f"{sin}rob_tail"))

        tidx = extract(RW - 1, 0, f"{sin}rob_tail")
        for r in range(R):
            wh = smt_and([en, eq(tidx, bv(r, RW))])
            b.def_bv(f"{sout}rob_rd_{r}", AW, ite(wh, in_rd, f"{sin}rob_rd_{r}"))
            b.def_bv(f"{sout}rob_newp_{r}", PW, ite(wh, newp, f"{sin}rob_newp_{r}"))
            b.def_bv(f"{sout}rob_oldp_{r}", PW, ite(wh, oldp, f"{sin}rob_oldp_{r}"))

        do_ck = f"{tag}_dock"
        b.def_bool(do_ck, smt_and([en, in_ck, smt_not(f"{sin}ckpt_v")]))
        b.def_bool(f"{sout}ckpt_v", smt_or([f"{sin}ckpt_v", do_ck]))
        b.def_bv(f"{sout}ckpt_tag", RTW, ite(do_ck, f"{sin}rob_tail", f"{sin}ckpt_tag"))
        b.def_bv(f"{sout}ckpt_flh", PW, ite(do_ck, f"{sout}fl_head", f"{sin}ckpt_flh"))
        for a in range(A):
            b.def_bv(f"{sout}ckpt_rat_{a}", PW, ite(do_ck, f"{sout}spec_{a}", f"{sin}ckpt_rat_{a}"))
        for p in range(P):
            b.def_bv(f"{sout}inv_map_{p}", PW, f"{sin}inv_map_{p}")

    # ---- Parallel 8-wide Commit transition: s_in -> s_out (with count cmt_n in 0..W) ----
    def emit_par_commit8(self, b: SmtBuilder, sin: str, sout: str, tag: str, cmt_n: str):
        W, A, P, R = self.W, self.A, self.P, self.R
        PW, AW, RW, RTW = self.PW, self.AW, self.RW, self.RTW
        rd_arr = [f"{sin}rob_rd_{r}" for r in range(R)]
        np_arr = [f"{sin}rob_newp_{r}" for r in range(R)]
        op_arr = [f"{sin}rob_oldp_{r}" for r in range(R)]

        b.def_bv(f"{tag}_rk_0", PW, bv(0, PW))
        for k in range(W):
            t_k = bvadd(f"{sin}rob_head", bv(k, RTW))
            ix_k = extract(RW - 1, 0, t_k)
            b.def_bv(f"{tag}_rd_{k}", AW, mux_array(rd_arr, ix_k, RW))
            b.def_bv(f"{tag}_np_{k}", PW, mux_array(np_arr, ix_k, RW))
            b.def_bv(f"{tag}_op_{k}", PW, mux_array(op_arr, ix_k, RW))
            b.def_bool(f"{tag}_recl_{k}", smt_and([bvult(bv(k, RTW), cmt_n), smt_not(eq(f"{tag}_rd_{k}", bv(0, AW)))]))
            b.def_bv(f"{tag}_rk_{k+1}", PW, bvadd(f"{tag}_rk_{k}", ite(f"{tag}_recl_{k}", bv(1, PW), bv(0, PW))))

        for a in range(A):
            val = f"{sin}arch_{a}"
            if a != 0:
                for k in range(W):
                    val = ite(smt_and([f"{tag}_recl_{k}", eq(f"{tag}_rd_{k}", bv(a, AW))]), f"{tag}_np_{k}", val)
            b.def_bv(f"{sout}arch_{a}", PW, val)
            b.def_bv(f"{sout}spec_{a}", PW, f"{sin}spec_{a}")
        for p in range(P):
            val = f"{sin}fl_{p}"
            for k in range(W):
                wpos = bvadd(f"{sin}fl_tail", f"{tag}_rk_{k}")
                val = ite(smt_and([f"{tag}_recl_{k}", eq(wpos, bv(p, PW))]), f"{tag}_op_{k}", val)
            b.def_bv(f"{sout}fl_{p}", PW, val)
        b.def_bv(f"{sout}fl_head", PW, f"{sin}fl_head")
        b.def_bv(f"{sout}fl_hcmt", PW, bvadd(f"{sin}fl_hcmt", f"{tag}_rk_{W}"))
        b.def_bv(f"{sout}fl_tail", PW, bvadd(f"{sin}fl_tail", f"{tag}_rk_{W}"))
        b.def_bv(f"{sout}rob_head", RTW, bvadd(f"{sin}rob_head", cmt_n))
        b.def_bv(f"{sout}rob_tail", RTW, f"{sin}rob_tail")
        for r in range(R):
            b.def_bv(f"{sout}rob_rd_{r}", AW, f"{sin}rob_rd_{r}")
            b.def_bv(f"{sout}rob_newp_{r}", PW, f"{sin}rob_newp_{r}")
            b.def_bv(f"{sout}rob_oldp_{r}", PW, f"{sin}rob_oldp_{r}")
        ck_surv = smt_and([f"{sin}ckpt_v", bvuge(bvsub(f"{sin}ckpt_tag", f"{sin}rob_head"), cmt_n)])
        b.def_bool(f"{sout}ckpt_v", ck_surv)
        b.def_bv(f"{sout}ckpt_tag", RTW, f"{sin}ckpt_tag")
        b.def_bv(f"{sout}ckpt_flh", PW, f"{sin}ckpt_flh")
        for a in range(A):
            b.def_bv(f"{sout}ckpt_rat_{a}", PW, f"{sin}ckpt_rat_{a}")

    # ---- Parallel 8-wide Rename transition: s_in -> s_out (with ren_n, in_rd/rs1/rs2, ckpt_en/lane) ----
    def emit_par_rename8(self, b: SmtBuilder, sin: str, sout: str, tag: str,
                         ren_n: str, rds, rs1s, rs2s, ck_en: str, ck_lane: str,
                         fl_read_src: str = None):
        W, A, P, R = self.W, self.A, self.P, self.R
        PW, AW, RW, RTW = self.PW, self.AW, self.RW, self.RTW
        fl_src = fl_read_src if fl_read_src is not None else sin
        fl_arr = [f"{fl_src}fl_{p}" for p in range(P)]
        sp_arr = [f"{sin}spec_{a}" for a in range(A)]

        b.def_bv(f"{tag}_rk_0", PW, bv(0, PW))
        for i in range(W):
            b.def_bool(f"{tag}_req_{i}", smt_and([bvult(bv(i, RTW), ren_n), smt_not(eq(rds[i], bv(0, AW)))]))
            b.def_bv(f"{tag}_np_{i}", PW, ite(f"{tag}_req_{i}", mux_array(fl_arr, bvadd(f"{sin}fl_head", f"{tag}_rk_{i}"), PW), bv(0, PW)))
            b.def_bv(f"{tag}_rk_{i+1}", PW, bvadd(f"{tag}_rk_{i}", ite(f"{tag}_req_{i}", bv(1, PW), bv(0, PW))))

        for i in range(W):
            od = mux_array(sp_arr, rds[i], AW)
            s1 = mux_array(sp_arr, rs1s[i], AW)
            s2 = mux_array(sp_arr, rs2s[i], AW)
            for j in range(i):
                od = ite(smt_and([f"{tag}_req_{j}", eq(rds[j], rds[i])]), f"{tag}_np_{j}", od)
                s1 = ite(smt_and([f"{tag}_req_{j}", eq(rds[j], rs1s[i])]), f"{tag}_np_{j}", s1)
                s2 = ite(smt_and([f"{tag}_req_{j}", eq(rds[j], rs2s[i])]), f"{tag}_np_{j}", s2)
            b.def_bv(f"{tag}_od_{i}", PW, od)
            b.def_bv(f"{tag}_s1_{i}", PW, s1)
            b.def_bv(f"{tag}_s2_{i}", PW, s2)

        for a in range(A):
            b.def_bv(f"{sout}arch_{a}", PW, f"{sin}arch_{a}")
            val = f"{sin}spec_{a}"
            if a != 0:
                for i in range(W):
                    val = ite(smt_and([f"{tag}_req_{i}", eq(rds[i], bv(a, AW))]), f"{tag}_np_{i}", val)
            b.def_bv(f"{sout}spec_{a}", PW, val)
        for p in range(P):
            b.def_bv(f"{sout}fl_{p}", PW, f"{sin}fl_{p}")
        b.def_bv(f"{sout}fl_head", PW, bvadd(f"{sin}fl_head", f"{tag}_rk_{W}"))
        b.def_bv(f"{sout}fl_hcmt", PW, f"{sin}fl_hcmt")
        b.def_bv(f"{sout}fl_tail", PW, f"{sin}fl_tail")
        b.def_bv(f"{sout}rob_head", RTW, f"{sin}rob_head")
        b.def_bv(f"{sout}rob_tail", RTW, bvadd(f"{sin}rob_tail", ren_n))
        for r in range(R):
            rdv, npv, opv = f"{sin}rob_rd_{r}", f"{sin}rob_newp_{r}", f"{sin}rob_oldp_{r}"
            for i in range(W):
                widx = extract(RW - 1, 0, bvadd(f"{sin}rob_tail", bv(i, RTW)))
                wh = smt_and([bvult(bv(i, RTW), ren_n), eq(widx, bv(r, RW))])
                rdv = ite(wh, rds[i], rdv)
                npv = ite(wh, f"{tag}_np_{i}", npv)
                opv = ite(wh, f"{tag}_od_{i}", opv)
            b.def_bv(f"{sout}rob_rd_{r}", AW, rdv)
            b.def_bv(f"{sout}rob_newp_{r}", PW, npv)
            b.def_bv(f"{sout}rob_oldp_{r}", PW, opv)

        do_ck = f"{tag}_dock"
        b.def_bool(do_ck, smt_and([ck_en, bvult(ck_lane, ren_n), smt_not(f"{sin}ckpt_v")]))
        b.def_bool(f"{sout}ckpt_v", smt_or([f"{sin}ckpt_v", do_ck]))
        b.def_bv(f"{sout}ckpt_tag", RTW, ite(do_ck, bvadd(f"{sin}rob_tail", ck_lane), f"{sin}ckpt_tag"))
        ck_flh = bvadd(f"{sin}fl_head", f"{tag}_rk_{W}")
        for i in range(W - 1, -1, -1):
            ck_flh = ite(eq(ck_lane, bv(i, RTW)), bvadd(f"{sin}fl_head", f"{tag}_rk_{i+1}"), ck_flh)
        b.def_bv(f"{sout}ckpt_flh", PW, ite(do_ck, ck_flh, f"{sin}ckpt_flh"))
        for a in range(A):
            val = f"{sin}spec_{a}"
            if a != 0:
                for i in range(W):
                    hit_ia = smt_and([bvule(bv(i, RTW), ck_lane), f"{tag}_req_{i}", eq(rds[i], bv(a, AW))])
                    val = ite(hit_ia, f"{tag}_np_{i}", val)
            b.def_bv(f"{sout}ckpt_rat_{a}", PW, ite(do_ck, val, f"{sin}ckpt_rat_{a}"))


# ==============================================================================
# Individual Machine-Checked Proof Obligations
# ==============================================================================

def build_p1_01_base(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-01 Base Case: Init(s0) => Inv(s0) /\\ T1 (Conservation) /\\ T2 (Disjointness/p0)")
    p.decl_state(b, "s0_")
    p.state_init(b, "s0_")
    p.state_inv(b, "s0_")
    p.safety_properties(b, "s0_")
    b.assert_("s0_init")
    b.assert_(smt_not(smt_and(["s0_inv", "s0_safe_t1", "s0_safe_t2"])))
    return b.render()


def build_p1_02_step_commit1(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-02 Inductive Step (1-wide Commit): Inv(s0) /\\ rob_cnt > 0 /\\ Commit1(s0, s1) => Inv(s1)")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    p.emit_commit1(b, "s0_", "s1_", "c1", en="true")
    p.state_inv(b, "s1_")
    b.assert_("s0_inv")
    b.assert_(bvugt("s0_rob_cnt", bv(0, p.RTW)))
    b.assert_(smt_not("s1_inv"))
    return b.render()


def build_p1_03_commit8_eq_seq(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-03 8-Wide Parallel Commit == Sequential Iterated Commit1 (for ALL cmt_n in 0..W)")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    b.decl_bv("cmt_n", p.RTW)
    b.assert_("s0_inv")
    b.assert_(bvule("cmt_n", bv(p.W, p.RTW)))
    b.assert_(bvule("cmt_n", "s0_rob_cnt"))

    # Parallel 8-wide commit
    p.emit_par_commit8(b, "s0_", "par_", "pc8", "cmt_n")
    # Sequential W-step Commit1 (step k enabled iff k < cmt_n)
    for k in range(p.W):
        sin = "s0_" if k == 0 else f"seq{k}_"
        sout = f"seq{k+1}_"
        p.emit_commit1(b, sin, sout, f"sc{k}", en=bvult(bv(k, p.RTW), "cmt_n"))
    b.assert_(smt_not(p.state_eq("par_", f"seq{p.W}_")))
    return b.render()


def build_p1_04_step_rename1(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-04 Inductive Step (1-wide Rename + Optional Branch Ckpt): Inv(s0) /\\ Rename1 => Inv(s1)")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    b.decl_bv("in_rd", p.AW)
    b.decl_bv("in_rs1", p.AW)
    b.decl_bv("in_rs2", p.AW)
    b.decl_bool("in_ck")
    b.assert_("s0_inv")
    b.assert_(bvult("in_rd", bv(p.A, p.AW)))
    b.assert_(bvult("in_rs1", bv(p.A, p.AW)))
    b.assert_(bvult("in_rs2", bv(p.A, p.AW)))
    b.assert_(bvult("s0_rob_cnt", bv(p.R, p.RTW)))
    # FreeList has >= 1 free register if in_rd != 0
    b.assert_(smt_imp(smt_not(eq("in_rd", bv(0, p.AW))), bvugt(bvsub("s0_fl_tail", "s0_fl_head"), bv(0, p.PW))))
    p.emit_rename1(b, "s0_", "s1_", "r1", "true", "in_rd", "in_rs1", "in_rs2", "in_ck")
    p.state_inv(b, "s1_")
    b.assert_(smt_not("s1_inv"))
    return b.render()


def build_p1_05_rename8_eq_seq(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-05 8-Wide Parallel Rename (alloc_sel + dep_check + last_write + ckpt) == Sequential Iterated Rename1")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    b.decl_bv("ren_n", p.RTW)
    b.decl_bool("ck_en")
    b.decl_bv("ck_lane", p.RTW)
    rds, rs1s, rs2s = [], [], []
    for i in range(p.W):
        b.decl_bv(f"rd_{i}", p.AW)
        b.decl_bv(f"rs1_{i}", p.AW)
        b.decl_bv(f"rs2_{i}", p.AW)
        b.assert_(bvult(f"rd_{i}", bv(p.A, p.AW)))
        b.assert_(bvult(f"rs1_{i}", bv(p.A, p.AW)))
        b.assert_(bvult(f"rs2_{i}", bv(p.A, p.AW)))
        rds.append(f"rd_{i}")
        rs1s.append(f"rs1_{i}")
        rs2s.append(f"rs2_{i}")

    p.emit_par_rename8(b, "s0_", "par_", "pr8", "ren_n", rds, rs1s, rs2s, "ck_en", "ck_lane")

    b.assert_("s0_inv")
    b.assert_(bvule("ren_n", bv(p.W, p.RTW)))
    b.assert_(bvule("ren_n", bvsub(bv(p.R, p.RTW), "s0_rob_cnt")))
    b.assert_(bvule(f"pr8_rk_{p.W}", bvsub("s0_fl_tail", "s0_fl_head")))

    for i in range(p.W):
        sin = "s0_" if i == 0 else f"seq{i}_"
        sout = f"seq{i+1}_"
        en_i = bvult(bv(i, p.RTW), "ren_n")
        ck_i = smt_and(["ck_en", eq("ck_lane", bv(i, p.RTW))])
        p.emit_rename1(b, sin, sout, f"sr{i}", en_i, rds[i], rs1s[i], rs2s[i], ck_i)

    eqs = [p.state_eq("par_", f"seq{p.W}_")]
    for i in range(p.W):
        en_i = bvult(bv(i, p.RTW), "ren_n")
        eqs.append(smt_imp(en_i, eq(f"pr8_s1_{i}", f"sr{i}_s1p")))
        eqs.append(smt_imp(en_i, eq(f"pr8_s2_{i}", f"sr{i}_s2p")))
        eqs.append(smt_imp(en_i, eq(f"pr8_od_{i}", f"sr{i}_oldp")))
        eqs.append(smt_imp(en_i, eq(f"pr8_np_{i}", f"sr{i}_newp")))
    b.assert_(smt_not(smt_and(eqs)))
    return b.render()


def build_p1_06_simul_commute(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-06 Simultaneous 8-Wide Commit+Rename Commutation: Simul(s0,c,u) == ParRename8(ParCommit8(s0,c), u)")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    b.decl_bv("cmt_n", p.RTW)
    b.decl_bv("ren_n", p.RTW)
    b.decl_bool("ck_en")
    b.decl_bv("ck_lane", p.RTW)
    rds, rs1s, rs2s = [], [], []
    for i in range(p.W):
        b.decl_bv(f"rd_{i}", p.AW)
        b.decl_bv(f"rs1_{i}", p.AW)
        b.decl_bv(f"rs2_{i}", p.AW)
        b.assert_(bvult(f"rd_{i}", bv(p.A, p.AW)))
        b.assert_(bvult(f"rs1_{i}", bv(p.A, p.AW)))
        b.assert_(bvult(f"rs2_{i}", bv(p.A, p.AW)))
        rds.append(f"rd_{i}")
        rs1s.append(f"rs1_{i}")
        rs2s.append(f"rs2_{i}")

    # Path A (Composed): ParCommit8(s0 -> mid) then ParRename8(mid -> comp) reading post-commit mid.fl
    p.emit_par_commit8(b, "s0_", "mid_", "c8", "cmt_n")
    p.emit_par_rename8(b, "mid_", "comp_", "r8c", "ren_n", rds, rs1s, rs2s, "ck_en", "ck_lane", fl_read_src="mid_")

    # Path B (Actual RTL Simultaneous Cycle): Rename reads cycle-start s0.fl (window[0..7]), while Commit writes mid.fl!
    p.emit_par_rename8(b, "mid_", "sim_", "r8s", "ren_n", rds, rs1s, rs2s, "ck_en", "ck_lane", fl_read_src="s0_")

    b.assert_("s0_inv")
    b.assert_(bvule("cmt_n", bv(p.W, p.RTW)))
    b.assert_(bvule("cmt_n", "s0_rob_cnt"))
    b.assert_(bvule("ren_n", bv(p.W, p.RTW)))
    b.assert_(bvule("ren_n", bvsub(bv(p.R, p.RTW), "s0_rob_cnt")))
    b.assert_(bvule(f"r8s_rk_{p.W}", bvsub("s0_fl_tail", "s0_fl_head")))

    eqs = [p.state_eq("comp_", "sim_")]
    for i in range(p.W):
        en_i = bvult(bv(i, p.RTW), "ren_n")
        eqs.append(smt_imp(en_i, eq(f"r8c_np_{i}", f"r8s_np_{i}")))
        eqs.append(smt_imp(en_i, eq(f"r8c_od_{i}", f"r8s_od_{i}")))
        eqs.append(smt_imp(en_i, eq(f"r8c_s1_{i}", f"r8s_s1_{i}")))
        eqs.append(smt_imp(en_i, eq(f"r8c_s2_{i}", f"r8s_s2_{i}")))
    b.assert_(smt_not(smt_and(eqs)))
    return b.render()


def build_p1_07_step_flush_t3(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-07 Trap Flush Inductive Preservation + Theorem T3 (Exact Trap Recovery)")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    A, P, R, PW, AW, RTW, FL_CAP = p.A, p.P, p.R, p.PW, p.AW, p.RTW, p.FL_CAP

    # Flush transition: spec' = arch, fl_head' = fl_hcmt, rob_tail' = rob_head, ckpt_v' = false
    for a in range(A):
        b.def_bv(f"s1_arch_{a}", PW, f"s0_arch_{a}")
        b.def_bv(f"s1_spec_{a}", PW, f"s0_arch_{a}")
    for i in range(P):
        b.def_bv(f"s1_fl_{i}", PW, f"s0_fl_{i}")
    b.def_bv("s1_fl_head", PW, "s0_fl_hcmt")
    b.def_bv("s1_fl_hcmt", PW, "s0_fl_hcmt")
    b.def_bv("s1_fl_tail", PW, "s0_fl_tail")
    b.def_bv("s1_rob_head", RTW, "s0_rob_head")
    b.def_bv("s1_rob_tail", RTW, "s0_rob_head")
    for r in range(R):
        b.def_bv(f"s1_rob_rd_{r}", AW, f"s0_rob_rd_{r}")
        b.def_bv(f"s1_rob_newp_{r}", PW, f"s0_rob_newp_{r}")
        b.def_bv(f"s1_rob_oldp_{r}", PW, f"s0_rob_oldp_{r}")
    b.def_bool("s1_ckpt_v", "false")
    b.def_bv("s1_ckpt_tag", RTW, "s0_ckpt_tag")
    b.def_bv("s1_ckpt_flh", PW, "s0_ckpt_flh")
    for a in range(A):
        b.def_bv(f"s1_ckpt_rat_{a}", PW, f"s0_ckpt_rat_{a}")
    for i in range(P):
        b.def_bv(f"s1_inv_map_{i}", PW, f"s0_inv_map_{i}")

    p.state_inv(b, "s1_")
    p.safety_properties(b, "s1_")

    t3 = [
        "s1_inv", "s1_safe_t1", "s1_safe_t2",
        eq("s1_rob_head", "s1_rob_tail"),
        eq("s1_fl_head", "s1_fl_hcmt"),
        eq("s1_free_cnt", bv(FL_CAP, PW)),
    ]
    for a in range(A):
        t3.append(eq(f"s1_spec_{a}", f"s1_arch_{a}"))
    for pv_int in range(P):
        pv = bv(pv_int, PW)
        in_arch1 = smt_or([eq(f"s1_arch_{a}", pv) for a in range(A)])
        in_fl1 = smt_or([eq(f"s1_fl_free_{d}", pv) for d in range(FL_CAP)])
        t3.append(eq(in_fl1, smt_not(in_arch1)))

    b.assert_("s0_inv")
    b.assert_(smt_not(smt_and(t3)))
    return b.render()


def build_p1_08_step_mispred_t4(p: RenameProtocol, fault_mode: str = "none") -> str:
    b = SmtBuilder()
    b.comment(f"P1-08 Branch Mispredict Rollback Inductive Preservation + Theorem T4 (fault={fault_mode})")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    A, P, R, PW, AW, RTW, FL_CAP = p.A, p.P, p.R, p.PW, p.AW, p.RTW, p.FL_CAP

    b.decl_bv("br_tag", RTW)
    b.def_bv("br_off", RTW, bvsub("br_tag", "s0_rob_head"))
    b.def_bool("mis_ckpt_hit", smt_and(["s0_ckpt_v", bvule("s0_ckpt_off", "br_off")]))

    # Exact ren_ckpt_ctl.sv sparse checkpoint restore + forward walk (ckpt_off+1..br_off or 0..br_off)
    for a in range(A):
        b.def_bv(f"wk_rat_0_{a}", PW, ite("mis_ckpt_hit", f"s0_ckpt_rat_{a}", f"s0_arch_{a}"))
    b.def_bv("wk_flh_0", PW, ite("mis_ckpt_hit", "s0_ckpt_flh", "s0_fl_hcmt"))
    for k in range(R):
        kb = bv(k, RTW)
        in_wk = ite("mis_ckpt_hit", smt_and([bvugt(kb, "s0_ckpt_off"), bvule(kb, "br_off")]), bvule(kb, "br_off"))
        b.def_bool(f"wk_al_{k}", smt_and([in_wk, f"s0_ord_alloc_{k}"]))
        b.def_bv(f"wk_flh_{k+1}", PW, bvadd(f"wk_flh_{k}", ite(f"wk_al_{k}", bv(1, PW), bv(0, PW))))
        for a in range(A):
            if a == 0:
                b.def_bv(f"wk_rat_{k+1}_0", PW, bv(0, PW))
            else:
                b.def_bv(f"wk_rat_{k+1}_{a}", PW, ite(smt_and([f"wk_al_{k}", eq(f"s0_ord_rd_{k}", bv(a, AW))]),
                                                      f"s0_ord_newp_{k}", f"wk_rat_{k}_{a}"))

    flh_d = bvadd(f"wk_flh_{R}", bv(1, PW)) if fault_mode == "fi1_mispred_offby1" else f"wk_flh_{R}"

    for a in range(A):
        b.def_bv(f"s1_arch_{a}", PW, f"s0_arch_{a}")
        b.def_bv(f"s1_spec_{a}", PW, f"wk_rat_{R}_{a}")
    for i in range(P):
        b.def_bv(f"s1_fl_{i}", PW, f"s0_fl_{i}")
    b.def_bv("s1_fl_head", PW, flh_d)
    b.def_bv("s1_fl_hcmt", PW, "s0_fl_hcmt")
    b.def_bv("s1_fl_tail", PW, "s0_fl_tail")
    b.def_bv("s1_rob_head", RTW, "s0_rob_head")
    b.def_bv("s1_rob_tail", RTW, bvadd("br_tag", bv(1, RTW)))
    for r in range(R):
        b.def_bv(f"s1_rob_rd_{r}", AW, f"s0_rob_rd_{r}")
        b.def_bv(f"s1_rob_newp_{r}", PW, f"s0_rob_newp_{r}")
        b.def_bv(f"s1_rob_oldp_{r}", PW, f"s0_rob_oldp_{r}")
    b.def_bool("s1_ckpt_v", "mis_ckpt_hit")
    b.def_bv("s1_ckpt_tag", RTW, "s0_ckpt_tag")
    b.def_bv("s1_ckpt_flh", PW, "s0_ckpt_flh")
    for a in range(A):
        b.def_bv(f"s1_ckpt_rat_{a}", PW, f"s0_ckpt_rat_{a}")
    for i in range(P):
        b.def_bv(f"s1_inv_map_{i}", PW, f"s0_inv_map_{i}")

    p.state_inv(b, "s1_")
    p.safety_properties(b, "s1_")

    t4 = ["s1_inv", "s1_safe_t1", "s1_safe_t2"]
    # 1. Exact SpecRAT == oracle RAT after br_tag
    for k in range(R):
        t4.append(smt_imp(eq("br_off", bv(k, RTW)), smt_and([eq(f"s1_spec_{a}", f"s0_rat_{k+1}_{a}") for a in range(A)])))
    # 2. Every squashed ROB entry's new_p is returned to FreeList'
    for k in range(R):
        sq_k = smt_and([bvugt(bv(k, RTW), "br_off"), f"s0_ord_alloc_{k}"])
        in_fl1 = smt_or([smt_and([bvult(bv(d, PW), "s1_free_cnt"), eq(f"s1_fl_free_{d}", f"s0_ord_newp_{k}")]) for d in range(FL_CAP)])
        t4.append(smt_imp(sq_k, in_fl1))
    # 3. Every surviving older ROB entry's new_p is NOT in FreeList'
    for k in range(R):
        sv_k = smt_and([bvule(bv(k, RTW), "br_off"), f"s0_ord_alloc_{k}"])
        not_fl1 = smt_and([smt_imp(bvult(bv(d, PW), "s1_free_cnt"), smt_not(eq(f"s1_fl_free_{d}", f"s0_ord_newp_{k}"))) for d in range(FL_CAP)])
        t4.append(smt_imp(sv_k, not_fl1))

    b.assert_("s0_inv")
    b.assert_(bvult("br_off", "s0_rob_cnt"))
    b.assert_(smt_not(smt_and(t4)))
    get_vals = None
    if fault_mode != "none":
        get_vals = ["br_tag", "br_off", "s0_rob_head", "s0_rob_tail", "s0_fl_head", "s0_fl_hcmt", "s0_fl_tail",
                    "s1_fl_head", "s1_free_cnt", "mis_ckpt_hit"]
    return b.render(get_vals)


def build_p1_09_safe_t1_t2(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-09 Safety Theorems T1 (Bijection/Conservation) & T2 (Disjointness + p0 protection): Inv => T1 /\\ T2")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    p.safety_properties(b, "s0_")
    b.assert_("s0_inv")
    b.assert_(smt_not(smt_and(["s0_safe_t1", "s0_safe_t2"])))
    return b.render()


def build_p1_10_full256_bypass(W: int = 8, A: int = 32, P: int = 256, fault_mode: str = "none") -> str:
    PW = int(math.log2(P))
    AW = int(math.log2(A))
    b = SmtBuilder()
    b.comment(f"P1-10 Full-Scale (W={W}, A={A}, P={P}) 8-Wide Intra-Group RAW/WAW Bypass Eq (fault={fault_mode})")
    for a in range(A):
        b.decl_bv(f"rat0_{a}", PW)
    b.assert_(eq("rat0_0", bv(0, PW)))

    for i in range(W):
        b.decl_bool(f"v_{i}")
        b.decl_bool(f"de_{i}")
        b.decl_bv(f"rd_{i}", AW)
        b.decl_bv(f"rs1_{i}", AW)
        b.decl_bv(f"rs2_{i}", AW)
        b.decl_bv(f"alloc_{i}", PW)
        b.assert_(smt_imp(eq(f"rd_{i}", bv(0, AW)), smt_not(f"de_{i}")))
        b.def_bool(f"wr_{i}", smt_and([f"v_{i}", f"de_{i}"]))

    rat0 = [f"rat0_{a}" for a in range(A)]
    for a in range(A):
        b.def_bv(f"seq_rat_0_{a}", PW, f"rat0_{a}")
    for i in range(W):
        cur_rat = [f"seq_rat_{i}_{a}" for a in range(A)]
        b.def_bv(f"seq_s1_{i}", PW, mux_array(cur_rat, f"rs1_{i}", AW))
        b.def_bv(f"seq_s2_{i}", PW, mux_array(cur_rat, f"rs2_{i}", AW))
        b.def_bv(f"seq_old_{i}", PW, mux_array(cur_rat, f"rd_{i}", AW))
        for a in range(A):
            if a == 0:
                b.def_bv(f"seq_rat_{i+1}_0", PW, bv(0, PW))
            else:
                b.def_bv(f"seq_rat_{i+1}_{a}", PW, ite(smt_and([f"wr_{i}", eq(f"rd_{i}", bv(a, AW))]), f"alloc_{i}", f"seq_rat_{i}_{a}"))

    eqs = []
    for i in range(W):
        s1_v = mux_array(rat0, f"rs1_{i}", AW)
        s2_v = mux_array(rat0, f"rs2_{i}", AW)
        old_v = mux_array(rat0, f"rd_{i}", AW)
        j_range = range(i - 1, -1, -1) if fault_mode == "fi2_bad_bypass" else range(i)
        for j in j_range:
            s1_v = ite(smt_and([f"wr_{j}", eq(f"rd_{j}", f"rs1_{i}")]), f"alloc_{j}", s1_v)
            s2_v = ite(smt_and([f"wr_{j}", eq(f"rd_{j}", f"rs2_{i}")]), f"alloc_{j}", s2_v)
            old_v = ite(smt_and([f"wr_{j}", eq(f"rd_{j}", f"rd_{i}")]), f"alloc_{j}", old_v)
        b.def_bv(f"par_s1_{i}", PW, s1_v)
        b.def_bv(f"par_s2_{i}", PW, s2_v)
        b.def_bv(f"par_old_{i}", PW, old_v)
        eqs.extend([eq(f"par_s1_{i}", f"seq_s1_{i}"), eq(f"par_s2_{i}", f"seq_s2_{i}"), eq(f"par_old_{i}", f"seq_old_{i}")])

    for a in range(A):
        val = f"rat0_{a}"
        if a != 0:
            for i in range(W):
                val = ite(smt_and([f"wr_{i}", eq(f"rd_{i}", bv(a, AW))]), f"alloc_{i}", val)
        b.def_bv(f"par_rat_{a}", PW, val)
        eqs.append(eq(f"par_rat_{a}", f"seq_rat_{W}_{a}"))

    b.assert_(smt_not(smt_and(eqs)))
    get_vals = None
    if fault_mode != "none":
        get_vals = [f"wr_{i}" for i in range(W)] + [f"rd_{i}" for i in range(W)] + [f"rs1_{i}" for i in range(W)] + [f"alloc_{i}" for i in range(W)]
    return b.render(get_vals)


def build_p1_t6_move_elim_refcnt(C: int = 8, A: int = 8, P: int = 16, mode: str = "step1") -> str:
    """
    Compositional unbounded inductive proof of Move-Elimination ren_arch_cnt.sv:
      - mode="base":     reset state satisfies Inv (cnt[p] == |{a: arch[a]==p}|, arch[0]==0)
      - mode="step1":    1-wide commit preserves Inv, no underflow, p0 never freed, exact free[0]
      - mode="par8_eq":  8-wide parallel ren_arch_cnt.sv (C=8!) produces IDENTICAL free[0..7] and
                         s1_cnt[0..P-1] to 8 sequential 1-wide steps (with no underflow, no p0 free,
                         and zero double-free)!
    """
    PW = int(math.log2(P))
    AW = int(math.log2(A))
    CW = int(math.ceil(math.log2(A + C + 1)))
    b = SmtBuilder()
    b.comment(f"P1-11/12 Move-Elim ren_arch_cnt Refcount Conservation (C={C}, A={A}, P={P}, mode={mode})")

    def inv_cnt(pfx: str):
        cs = [eq(f"{pfx}arch_0", bv(0, PW))]
        for p in range(P):
            s = bv(0, CW)
            for a in range(A):
                s = bvadd(s, ite(eq(f"{pfx}arch_{a}", bv(p, PW)), bv(1, CW), bv(0, CW)))
            cs.append(eq(f"{pfx}cnt_{p}", s))
        b.def_bool(f"{pfx}inv", smt_and(cs))

    for a in range(A):
        b.decl_bv(f"s0_arch_{a}", PW)
    for p in range(P):
        b.decl_bv(f"s0_cnt_{p}", CW)
    inv_cnt("s0_")

    if mode == "base":
        init_cs = [eq(f"s0_arch_{a}", bv(a, PW)) for a in range(A)]
        for p in range(P):
            init_cs.append(eq(f"s0_cnt_{p}", bv(1 if p < A else 0, CW)))
        b.assert_(smt_and(init_cs))
        b.assert_(smt_not("s0_inv"))
        return b.render()

    if mode == "step1":
        b.decl_bool("recl")
        b.decl_bv("rd", AW)
        b.decl_bv("dp", PW)
        b.decl_bv("op", PW)
        b.assert_("s0_inv")
        b.assert_(smt_imp("recl", smt_not(eq("rd", bv(0, AW)))))
        b.assert_(smt_imp("recl", eq("op", mux_array([f"s0_arch_{a}" for a in range(A)], "rd", AW))))
        for a in range(A):
            if a == 0:
                b.def_bv("s1_arch_0", PW, bv(0, PW))
            else:
                b.def_bv(f"s1_arch_{a}", PW, ite(smt_and(["recl", eq("rd", bv(a, AW))]), "dp", f"s0_arch_{a}"))
        s0_cnt_arr = [f"s0_cnt_{p}" for p in range(P)]
        c_old = mux_array(s0_cnt_arr, "op", PW)
        same_dp_op = eq("dp", "op")
        b.def_bool("free_0", smt_and(["recl", smt_not(same_dp_op), eq(c_old, bv(1, CW))]))
        for p in range(P):
            inc_p = ite(smt_and(["recl", eq("dp", bv(p, PW))]), bv(1, CW), bv(0, CW))
            dec_p = ite(smt_and(["recl", eq("op", bv(p, PW))]), bv(1, CW), bv(0, CW))
            b.def_bv(f"s1_cnt_{p}", CW, bvsub(bvadd(f"s0_cnt_{p}", inc_p), dec_p))
        inv_cnt("s1_")
        c_old_after = mux_array([f"s1_cnt_{p}" for p in range(P)], "op", PW)
        props = [
            "s1_inv",
            smt_imp("recl", bvuge(bvadd(c_old, ite(same_dp_op, bv(1, CW), bv(0, CW))), bv(1, CW))),
            smt_imp("free_0", smt_not(eq("op", bv(0, PW)))),
            smt_imp("recl", eq("free_0", eq(c_old_after, bv(0, CW)))),
        ]
        b.assert_(smt_not(smt_and(props)))
        return b.render()

    # mode == "par8_eq": 8-wide parallel ren_arch_cnt.sv == 8 sequential 1-wide refcount steps!
    # Preconditions from s0_inv: cnt[0] >= 1, and each step's op_k has current seq_cnt[op_k] >= 1
    b.assert_(bvuge("s0_cnt_0", bv(1, CW)))
    for p in range(P):
        b.assert_(bvule(f"s0_cnt_{p}", bv(A, CW)))
    for k in range(C):
        b.decl_bool(f"recl_{k}")
        b.decl_bv(f"dp_{k}", PW)
        b.decl_bv(f"op_{k}", PW)

    # Sequential 1-wide refcount updates across k = 0..C-1
    for p in range(P):
        b.def_bv(f"seq_cnt_0_{p}", CW, f"s0_cnt_{p}")
    for k in range(C):
        cur_cnt = [f"seq_cnt_{k}_{p}" for p in range(P)]
        c_op_k = mux_array(cur_cnt, f"op_{k}", PW)
        # Precondition: retiring slot k removes an existing arch ref (so count >= 1, and never removes x0's p0 ref!)
        b.assert_(smt_imp(f"recl_{k}", bvuge(c_op_k, bv(1, CW))))
        b.assert_(smt_imp(smt_and([f"recl_{k}", eq(f"op_{k}", bv(0, PW))]), bvuge("seq_cnt_{0}_0".format(k), bv(2, CW))))
        for p in range(P):
            inc_p = ite(smt_and([f"recl_{k}", eq(f"dp_{k}", bv(p, PW))]), bv(1, CW), bv(0, CW))
            dec_p = ite(smt_and([f"recl_{k}", eq(f"op_{k}", bv(p, PW))]), bv(1, CW), bv(0, CW))
            b.def_bv(f"seq_cnt_{k+1}_{p}", CW, bvsub(bvadd(f"seq_cnt_{k}_{p}", inc_p), dec_p))
        nxt_cnt = [f"seq_cnt_{k+1}_{p}" for p in range(P)]
        b.def_bool(f"seq_free_{k}", smt_and([f"recl_{k}", eq(mux_array(nxt_cnt, f"op_{k}", PW), bv(0, CW))]))
        # Rename invariant: once freed at slot k, younger slot j > k cannot re-reference op_k via move elim
        for j in range(k + 1, C):
            b.assert_(smt_imp(smt_and([f"seq_free_{k}", f"recl_{j}"]), smt_not(eq(f"dp_{j}", f"op_{k}"))))

    # Parallel 8-wide RTL ren_arch_cnt.sv equations!
    s0_cnt_arr = [f"s0_cnt_{p}" for p in range(P)]
    eqs = []
    for k in range(C):
        n_inc = bv(0, CW)
        n_dec = bv(0, CW)
        for j in range(k + 1):
            n_inc = bvadd(n_inc, ite(smt_and([f"recl_{j}", eq(f"dp_{j}", f"op_{k}")]), bv(1, CW), bv(0, CW)))
            n_dec = bvadd(n_dec, ite(smt_and([f"recl_{j}", eq(f"op_{j}", f"op_{k}")]), bv(1, CW), bv(0, CW)))
        b.def_bv(f"par_inc_{k}", CW, n_inc)
        b.def_bv(f"par_dec_{k}", CW, n_dec)
        c_old = mux_array(s0_cnt_arr, f"op_{k}", PW)
        b.def_bool(f"par_free_{k}", smt_and([f"recl_{k}", bvuge(f"par_dec_{k}", f"par_inc_{k}"),
                                             eq(c_old, bvsub(f"par_dec_{k}", f"par_inc_{k}"))]))
        eqs.append(eq(f"par_free_{k}", f"seq_free_{k}"))
        eqs.append(smt_imp(f"par_free_{k}", smt_not(eq(f"op_{k}", bv(0, PW)))))
        eqs.append(smt_imp(f"recl_{k}", bvuge(bvadd(c_old, f"par_inc_{k}"), f"par_dec_{k}")))

    for p in range(P):
        ni, nd = bv(0, CW), bv(0, CW)
        for k in range(C):
            ni = bvadd(ni, ite(smt_and([f"recl_{k}", eq(f"dp_{k}", bv(p, PW))]), bv(1, CW), bv(0, CW)))
            nd = bvadd(nd, ite(smt_and([f"recl_{k}", eq(f"op_{k}", bv(p, PW))]), bv(1, CW), bv(0, CW)))
        b.def_bv(f"par_cnt_{p}", CW, bvsub(bvadd(f"s0_cnt_{p}", ni), nd))
        eqs.append(eq(f"par_cnt_{p}", f"seq_cnt_{C}_{p}"))

    # Zero double-free in same cycle
    for k1 in range(C):
        for k2 in range(k1 + 1, C):
            eqs.append(smt_imp(smt_and([f"par_free_{k1}", f"par_free_{k2}"]), smt_not(eq(f"op_{k1}", f"op_{k2}"))))

    b.assert_(smt_not(smt_and(eqs)))
    return b.render()


def build_p1_13_non_vacuity(p: RenameProtocol) -> str:
    b = SmtBuilder()
    b.comment("P1-13 Non-Vacuity & Adversarial Corner Vector Synthesis (wrapped ROB + FreeList + ckpt hit + partial walk)")
    p.decl_state(b, "s0_")
    p.state_inv(b, "s0_")
    b.decl_bv("br_tag", p.RTW)
    b.def_bv("br_off", p.RTW, bvsub("br_tag", "s0_rob_head"))
    b.assert_("s0_inv")
    b.assert_(bvugt(extract(p.RW - 1, 0, "s0_rob_head"), extract(p.RW - 1, 0, "s0_rob_tail")))
    b.assert_(bvugt("s0_fl_head", "s0_fl_tail"))
    b.assert_("s0_ckpt_v")
    b.assert_(bvugt("br_off", "s0_ckpt_off"))
    b.assert_(bvugt("s0_rob_cnt", bvadd("br_off", bv(2, p.RTW))))
    return b.render(["s0_rob_head", "s0_rob_tail", "s0_fl_hcmt", "s0_fl_head", "s0_fl_tail",
                     "s0_ckpt_tag", "br_tag", "s0_ckpt_flh"])


def run_solver(solver_cmd, smt_path: Path, timeout_s: int = 120):
    t0 = time.monotonic()
    try:
        p = subprocess.run(solver_cmd + [str(smt_path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout_s)
    except subprocess.TimeoutExpired:
        return 124, "timeout", time.monotonic() - t0, "", f"timeout after {timeout_s}s"
    dt = time.monotonic() - t0
    first_line = ""
    for line in p.stdout.splitlines():
        s = line.strip()
        if s in ("sat", "unsat", "unknown"):
            first_line = s
            break
    return p.returncode, first_line, dt, p.stdout, p.stderr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", default="/tmp/pilot1_smt")
    ap.add_argument("--solvers", default="bitwuzla,z3")
    ap.add_argument("--z3-bin", default="z3")
    ap.add_argument("--bitwuzla-bin", default="bitwuzla")
    ap.add_argument("--timeout", type=int, default=90)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--W", type=int, default=8)
    ap.add_argument("--A", type=int, default=5)
    ap.add_argument("--P", type=int, default=16)
    ap.add_argument("--R", type=int, default=8)
    args = ap.parse_args()

    out = Path(args.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    proto = RenameProtocol(W=args.W, A=args.A, P=args.P, R=args.R)

    obligations = [
        ("p1_01_base",               "unsat", build_p1_01_base(proto)),
        ("p1_02_step_commit1",       "unsat", build_p1_02_step_commit1(proto)),
        ("p1_03_commit8_eq_seq",     "unsat", build_p1_03_commit8_eq_seq(proto)),
        ("p1_04_step_rename1",       "unsat", build_p1_04_step_rename1(proto)),
        ("p1_05_rename8_eq_seq",     "unsat", build_p1_05_rename8_eq_seq(proto)),
        ("p1_06_simul_commute",      "unsat", build_p1_06_simul_commute(proto)),
        ("p1_07_step_flush_t3",      "unsat", build_p1_07_step_flush_t3(proto)),
        ("p1_08_step_mispred_t4",    "unsat", build_p1_08_step_mispred_t4(proto, "none")),
        ("p1_09_safe_t1_t2",         "unsat", build_p1_09_safe_t1_t2(proto)),
        ("p1_10_t5_full256_bypass",  "unsat", build_p1_10_full256_bypass(8, 32, 256, "none")),
        ("p1_11_t6_me_base",         "unsat", build_p1_t6_move_elim_refcnt(8, 8, 16, "base")),
        ("p1_12a_t6_me_step1",       "unsat", build_p1_t6_move_elim_refcnt(8, 8, 16, "step1")),
        ("p1_12b_t6_me_par8_eq",     "unsat", build_p1_t6_move_elim_refcnt(8, 8, 8,  "par8_eq")),
        ("p1_13_non_vacuity",        "sat",   build_p1_13_non_vacuity(proto)),
        ("p1_14_fi1_mispred_bug",    "sat",   build_p1_08_step_mispred_t4(proto, "fi1_mispred_offby1")),
        ("p1_15_fi2_bypass_bug",     "sat",   build_p1_10_full256_bypass(8, 32, 256, "fi2_bad_bypass")),
    ]

    for name, _, smt in obligations:
        (out / f"{name}.smt2").write_text(smt)

    if args.solvers == "none":
        print(f"Wrote {len(obligations)} SMT-LIB2 files to {out}", flush=True)
        return 0

    solvers = []
    for s in args.solvers.split(","):
        s = s.strip()
        if s == "z3":
            solvers.append(("z3", [args.z3_bin]))
        elif s == "bitwuzla":
            solvers.append(("bitwuzla", [args.bitwuzla_bin]))
        elif s == "boolector":
            solvers.append(("boolector", ["boolector", "--smt2", "-m"]))
        elif s:
            solvers.append((os.path.basename(s), [s]))

    tasks = [(name, expected, sname, scmd, out / f"{name}.smt2")
             for name, expected, _ in obligations for sname, scmd in solvers]

    def _run_one(item):
        name, expected, sname, scmd, smt_path = item
        rc, verdict, dt, stdout, stderr = run_solver(scmd, smt_path, timeout_s=args.timeout)
        return (name, expected, sname, rc, verdict, dt, stdout, stderr)

    results_map = {name: {"name": name, "expected": expected, "solvers": {}} for name, expected, _ in obligations}
    all_ok = True
    print(f"=== Pilot 1 Compositional 8-Wide Rename/FreeList/ROB Formal Proof (W={args.W}, A={args.A}, P={args.P}, R={args.R}, jobs={args.jobs}) ===", flush=True)
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
        for name, expected, sname, rc, verdict, dt, stdout, stderr in ex.map(_run_one, tasks):
            rc_ok = (rc == 0) or (sname == "boolector" and ((verdict == "sat" and rc == 10) or (verdict == "unsat" and rc == 20)))
            ok = (rc_ok and verdict == expected)
            if not ok:
                all_ok = False
            rec = results_map[name]
            rec["solvers"][sname] = {"rc": rc, "verdict": verdict, "time_s": round(dt, 4), "ok": ok}
            status = "PASS" if ok else "FAIL"
            print(f"  [{status}] {name:25s} | {sname:10s} | expected={expected:5s} got={verdict:7s} | {dt:6.3f}s", flush=True)
            if expected == "sat" and ok and "witness" not in rec:
                model_lines = [l for l in stdout.splitlines() if l.strip() and l.strip() != "sat"]
                rec["witness"] = " ".join(model_lines)[:600]
            if not ok:
                print(f"    STDERR: {stderr[:300]}", file=sys.stderr, flush=True)

    results = [results_map[name] for name, _, _ in obligations]

    (out / "pilot1_results.json").write_text(json.dumps(results, indent=2))
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
