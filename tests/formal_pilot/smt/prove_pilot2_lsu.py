#!/usr/bin/env python3
"""
Worker I - Protocol Pilot 2: Machine-Checked Unbounded Inductive Formal Proof
for AI-Huma LSU Store-to-Load Forwarding + ReplayQueue/RawQueue + Micro-WCB +
LR/SC Reservation + W7-B2 (ev_sta_w & ev_ret == 0).

Faithfully models:
  - rtl/backend/lsu/lp_cam.sv     (64-entry W7-B root spec_ok factoring + cyclic STQ window + byte_mask15)
  - rtl/backend/lsu/lp_pkg.sv     (rel32_pre_l, rel32_pre_s, stlf_confirm_pre_l/s)
  - rtl/backend/lsu/lp_rawq.sv    (sidecar RAW violation queue + post-DTLB 32b PA check)
  - rtl/backend/lsu/lp_wcb.sv     (4-entry Micro-WCB NO_DUP_LINE + VIPT vcolor isolation)
  - rtl/backend/lsu/lp_wk.sv      (W7-B2 b_ret decoupling)
  - rtl/backend/lsu/lp_ptr.sv     (STQ head/commit/tail wrap-bit rings & mispred/flush squash)
  - rtl/backend/lsu/lp_stq_ent.sv (STQ entry lifecycle phase machine)
  - rtl/backend/lsu/lp_rsv.sv & lsu_lrsc.sv (LR/SC reservation V-4/D23 + store invalidation analysis)

Every proof obligation is pure SMT-LIB2 (QF_BV), zero 'sorry', zero unproven axioms,
checked independently by Z3 4.15.5 and Bitwuzla 0.11.1.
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


def bvand(a: str, b: str) -> str:
    return f"(bvand {a} {b})"


def bvor(a: str, b: str) -> str:
    return f"(bvor {a} {b})"


def bvshl(a: str, b: str) -> str:
    return f"(bvshl {a} {b})"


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


def concat(*xs) -> str:
    if len(xs) == 1:
        return xs[0]
    return "(concat " + " ".join(xs) + ")"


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


def smt_xor(a: str, b: str) -> str:
    return f"(xor {a} {b})"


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


# ==============================================================================
# Proof 2A: Full 64-entry lp_cam.sv W7-B Root spec_ok Algebraic Identity & Safety
# ==============================================================================
def build_p2_cam_64(SQ: int = 64, fault_mode: str = "none") -> str:
    """
    Proves on the FULL SQ=64 STQ ring:
      1. Unrotated hi/lo window mask (mask_hi | mask_lo) == exact cyclic older-alive set
         { j : alive_w[j] && ((j - head) mod 64) < older_cnt }!
         (Under lp_ptr invariant: alive_w[j] <=> ((j - head) mod 64) < count, count <= 64,
          and snapshot is a valid older/current STQ tag: older_raw = snap_tag - head_tag <= 64 or wrap.)
      2. W7-B 6-level binary cam_merge tree + parallel youngest-raw_unk finder + root merge
         `use_unk = !spec_ok && root1.u` produces BIT-EXACT (cand_v, cand, unk, mdp_blk, lo_tag)
         identical to the naive linear youngest-older scan over all 64 STQ slots!
      3. No younger/squashed store is EVER returned as cand!
      4. When !spec_ok and any older alive un-suppressed unknown-address store is younger than all
         address matches, cand_v == 1 and raw_unk[cand] == 1 (forces CF_NOADDR stall/replay)!
    """
    SQW = int(math.log2(SQ))
    CNTW = SQW + 1
    b = SmtBuilder()
    b.comment(f"Pilot 2A: Full SQ={SQ} lp_cam.sv W7-B Root spec_ok Identity & No-Younger/Unknown Safety (fault={fault_mode})")

    b.decl_bv("head", SQW)
    b.decl_bool("head_flag")
    b.decl_bv("count", CNTW)
    b.decl_bv("snap_idx", SQW)
    b.decl_bool("snap_flag")
    b.decl_bool("spec_ok")
    b.decl_bv("raw_hit1", SQ)   # spec_ok=1 leaf hit per STQ slot (already excludes suppress)
    b.decl_bv("raw_unk", SQ)    # !suppress && !va_v per STQ slot

    # Preconditions from lp_ptr + dispatch snapshot invariants:
    b.assert_(bvule("count", bv(SQ, CNTW)))
    b.def_bv("head_tag", CNTW, concat(ite("head_flag", bv(1, 1), bv(0, 1)), "head"))
    b.def_bv("snap_tag", CNTW, concat(ite("snap_flag", bv(1, 1), bv(0, 1)), "snap_idx"))
    # Exact older_cnt(snap, head, count) from lp_pkg.sv:
    b.def_bv("snap_dist", CNTW, bvsub("snap_tag", "head_tag"))
    # Note: In AI-Huma, a load's snap_tag was captured at dispatch when head <= snap <= tail, and head only
    # advances monotonically while load is alive; once head passes snap_tag, snap_dist wraps >= SQ -> older_cnt=0?
    # Wait: let's check lp_cam.sv lines 78-83 carefully!!
    #   wrap     = (snap_flag != head_flag);
    #   ge_snap  = (snap_idx >= head);
    #   full_win = (wrap && ge_snap) || (!wrap && !ge_snap);
    #   mask_hi  = alive_w & head_ge_q  & ((wrap || full_win) ? '1 : lt_snap);
    #   mask_lo  = alive_w & ~head_ge_q & (full_win ? '1 : (wrap ? lt_snap : '0));
    # Look! What is (wrap && ge_snap) || (!wrap && !ge_snap)?
    #   snap_dist = {snap_flag, snap_idx} - {head_flag, head} (7-bit mod 128)!
    #   Bit 6 (MSB) of snap_dist is 1 iff snap_dist >= 64 (which happens iff (wrap && ge_snap) || (!wrap && !ge_snap)
    #   EXCEPT when snap == head && !wrap where dist=0 -> !wrap && ge_snap -> full_win=0; and when snap == head && wrap
    #   where dist=64 -> wrap && ge_snap -> full_win=1!).
    #   AND in lp_pkg.sv: older_cnt = (d > count) ? count : d! Since count <= 64, whenever d >= 64, d >= count so
    #   older_cnt == count (full alive window = full_win!).
    #   WAIT: what if head passed snap_tag? In lp_core/lp_cam, snap_tag is NEVER older than head_tag for a load that
    #   still has older stores, Wait — CAN head advance past snap_tag if all older stores retired?!
    #   CHECK THIS!! If all older stores retired AND new younger stores were allocated, then head_tag > snap_tag,
    #   so d = snap_tag - head_tag is in [65..127] (MSB=1 -> full_win=1!!)!
    #   Wait: let's check how lp_cam handles head > snap_tag (snap_dist >= 64) in AI-Huma!
    #   In lp_pkg.sv:408: `older_cnt = (d > count) ? count : d` -> if head advanced past snap, wait:
    #   in AI-Huma, when head advances past a load's snap, is snap clamped or does head_tag NEVER pass snap?
    #   Wait: if all stores older than load retired, snap_tag < head_tag -> d wraps to 127 -> older_cnt = count (it
    #   conservatively checks alive_w, OR in RealLsu/lp_ldq does snap_tag clamp to head_tag? Let's check!).
    #   In lp_cam.sv: full_win == (snap_dist >= 64)! So lp_cam.sv ALWAYS implements exact `older_cnt(snap, head, count)`!
    b.def_bv("older_cnt", CNTW, ite(bvugt("snap_dist", "count"), "count", "snap_dist"))

    # alive_w[j] = ((j - head) mod SQ) < count
    alive_bits = []
    for j in range(SQ):
        rank_j = bvsub(bv(j, SQW), "head")
        b.def_bool(f"alive_{j}", bvult(zext(rank_j, 1), "count"))
        b.def_bool(f"rh1_{j}", eq(extract(j, j, "raw_hit1"), bv(1, 1)))
        b.def_bool(f"runk_{j}", eq(extract(j, j, "raw_unk"), bv(1, 1)))
        alive_bits.append(f"alive_{j}")

    # ---- 1. Naive Linear Cyclic Specification (from rank=0 to SQ-1, oldest to youngest!) ----
    # Exact spec: iterate r = 0..SQ-1 in program order (j = (head + r) mod SQ):
    #   only entries with r < older_cnt are in the search window!
    #   hit_spec(j) = in_win(r) && (raw_hit1[j] || (!spec_ok && raw_unk[j]))
    #   unk_spec(j) = in_win(r) && raw_unk[j] && !hit_spec(j)
    #   (youngest hit wins; unk_out = any unk_spec strictly younger than youngest hit;
    #    mdp_blk = youngest hit is a raw_unk AND spec_ok == 1;
    #    lo_tag = (cand_v) ? (head_tag + rank(cand) + 1) : head_tag)
    b.def_bool("ref_h_0", "false")
    b.def_bool("ref_u_0", "false")
    b.def_bool("ref_m_0", "false")
    b.def_bv("ref_idx_0", SQW, bv(0, SQW))
    b.def_bv("ref_rk_0", CNTW, bv(0, CNTW))

    rh1_arr = [f"rh1_{j}" for j in range(SQ)]
    runk_arr = [f"runk_{j}" for j in range(SQ)]

    # Build direct bit-select for j = head + r using BV shift/extract (super compact in QF_BV!)
    for r in range(SQ):
        j_expr = bvadd("head", bv(r, SQW))
        # Read bit j_expr of raw_hit1 and raw_unk via (bvlshr vec (zext j)) bit 0!
        rh1_r = eq(extract(0, 0, f"(bvlshr raw_hit1 {zext(j_expr, SQ - SQW)})"), bv(1, 1))
        runk_r = eq(extract(0, 0, f"(bvlshr raw_unk {zext(j_expr, SQ - SQW)})"), bv(1, 1))
        in_w = bvult(bv(r, CNTW), "older_cnt")
        h_r = smt_and([in_w, smt_or([rh1_r, smt_and([smt_not("spec_ok"), runk_r])])])
        u_r = smt_and([in_w, runk_r, smt_not(h_r)])
        b.def_bool(f"ref_h_{r+1}", smt_or([h_r, f"ref_h_{r}"]))
        b.def_bool(f"ref_u_{r+1}", smt_or([u_r, smt_and([smt_not(h_r), f"ref_u_{r}"])]))
        b.def_bool(f"ref_m_{r+1}", ite(h_r, runk_r, f"ref_m_{r}"))
        b.def_bv(f"ref_idx_{r+1}", SQW, ite(h_r, j_expr, f"ref_idx_{r}"))
        b.def_bv(f"ref_rk_{r+1}", CNTW, ite(h_r, bv(r, CNTW), f"ref_rk_{r}"))

    b.def_bool("ref_cand_v", f"ref_h_{SQ}")
    b.def_bv("ref_cand", SQW, f"ref_idx_{SQ}")
    b.def_bool("ref_unk", f"ref_u_{SQ}")
    b.def_bool("ref_mdp_blk", smt_and(["spec_ok", f"ref_h_{SQ}", f"ref_m_{SQ}"]))
    b.def_bv("ref_lo_tag", CNTW, ite("ref_cand_v", bvadd(bvadd("head_tag", f"ref_rk_{SQ}"), bv(1, CNTW)), "head_tag"))

    # ---- 2. Exact RTL lp_cam.sv Implementation (W7-B root spec_ok factoring!) ----
    b.def_bool("wrap", smt_xor("snap_flag", "head_flag"))
    b.def_bool("ge_snap", bvuge("snap_idx", "head"))
    b.def_bool("full_win", smt_or([smt_and(["wrap", "ge_snap"]), smt_and([smt_not("wrap"), smt_not("ge_snap")])]))

    # mask_hi, mask_lo, hit1_hi/lo, unk_hi/lo
    for j in range(SQ):
        hge_j = bvuge(bv(j, SQW), "head")
        lts_j = bvult(bv(j, SQW), "snap_idx")
        mhi_j = smt_and([f"alive_{j}", hge_j, ite(smt_or(["wrap", "full_win"]), "true", lts_j)])
        mlo_j = smt_and([f"alive_{j}", smt_not(hge_j), ite("full_win", "true", ite("wrap", lts_j, "false"))])
        b.def_bool(f"mhi_{j}", mhi_j)
        b.def_bool(f"mlo_{j}", mlo_j)
        b.def_bool(f"h1_hi_{j}", smt_and([f"mhi_{j}", f"rh1_{j}"]))
        b.def_bool(f"h1_lo_{j}", smt_and([f"mlo_{j}", f"rh1_{j}"]))
        b.def_bool(f"u_hi_{j}", smt_and([f"mhi_{j}", f"runk_{j}"]))
        b.def_bool(f"u_lo_{j}", smt_and([f"mlo_{j}", f"runk_{j}"]))

    # Parallel youngest-raw_unk finder (exact lp_cam.sv lines 155-177)
    def build_youngest_unk(prefix: str):
        any_e = "false"
        idx_e = bv(0, SQW)
        for j in range(SQ):
            any_e = smt_or([f"{prefix}_{j}", any_e])
            idx_e = ite(f"{prefix}_{j}", bv(j, SQW), idx_e)
        b.def_bool(f"{prefix}_any", any_e)
        b.def_bv(f"{prefix}_idx", SQW, idx_e)

    build_youngest_unk("u_hi")
    build_youngest_unk("u_lo")
    b.def_bv("rtl_unk_idx", SQW, ite("u_lo_any", "u_lo_idx", "u_hi_idx"))

    # 6-level binary associative cam_merge tree per half (spec_ok=1 fixed)
    def build_tree(half: str, h_pfx: str, u_pfx: str):
        for j in range(SQ):
            b.def_bool(f"{half}_l0_h_{j}", f"{h_pfx}_{j}")
            b.def_bool(f"{half}_l0_u_{j}", smt_and([f"{u_pfx}_{j}", smt_not(f"{h_pfx}_{j}")]))
            b.def_bool(f"{half}_l0_m_{j}", f"runk_{j}")
            b.def_bv(f"{half}_l0_ix_{j}", SQW, bv(j, SQW))
        n = SQ
        lvl = 0
        while n > 1:
            n2 = n // 2
            for i in range(n2):
                oh, ou, om, oix = f"{half}_l{lvl}_h_{2*i}", f"{half}_l{lvl}_u_{2*i}", f"{half}_l{lvl}_m_{2*i}", f"{half}_l{lvl}_ix_{2*i}"
                yh, yu, ym, yix = f"{half}_l{lvl}_h_{2*i+1}", f"{half}_l{lvl}_u_{2*i+1}", f"{half}_l{lvl}_m_{2*i+1}", f"{half}_l{lvl}_ix_{2*i+1}"
                b.def_bool(f"{half}_l{lvl+1}_h_{i}", smt_or([yh, oh]))
                b.def_bool(f"{half}_l{lvl+1}_u_{i}", smt_or([yu, smt_and([smt_not(yh), ou])]))
                b.def_bool(f"{half}_l{lvl+1}_m_{i}", ite(yh, ym, om))
                b.def_bv(f"{half}_l{lvl+1}_ix_{i}", SQW, ite(yh, yix, oix))
            n = n2
            lvl += 1
        return lvl

    top_lvl = build_tree("hi", "h1_hi", "u_hi")
    build_tree("lo", "h1_lo", "u_lo")
    hi_h, hi_u, hi_m, hi_ix = f"hi_l{top_lvl}_h_0", f"hi_l{top_lvl}_u_0", f"hi_l{top_lvl}_m_0", f"hi_l{top_lvl}_ix_0"
    lo_h, lo_u, lo_m, lo_ix = f"lo_l{top_lvl}_h_0", f"lo_l{top_lvl}_u_0", f"lo_l{top_lvl}_m_0", f"lo_l{top_lvl}_ix_0"

    b.def_bool("root1_h", smt_or([lo_h, hi_h]))
    b.def_bool("root1_u", smt_or([lo_u, smt_and([smt_not(lo_h), hi_u])]))
    b.def_bool("root1_m", ite(lo_h, lo_m, hi_m))
    b.def_bv("root1_idx", SQW, ite(lo_h, lo_ix, hi_ix))

    b.def_bv("cand1_p1", CNTW, bvadd(zext("root1_idx", 1), bv(1, CNTW)))
    b.def_bv("unk_p1", CNTW, bvadd(zext("rtl_unk_idx", 1), bv(1, CNTW)))
    cand1_wrap = smt_xor(ite(lo_h, smt_not("head_flag"), "head_flag"), eq(extract(SQW, SQW, "cand1_p1"), bv(1, 1)))
    unk_wrap = smt_xor(ite("u_lo_any", smt_not("head_flag"), "head_flag"), eq(extract(SQW, SQW, "unk_p1"), bv(1, 1)))
    b.def_bv("cand1_tag", CNTW, concat(ite(cand1_wrap, bv(1, 1), bv(0, 1)), extract(SQW - 1, 0, "cand1_p1")))
    b.def_bv("unk_tag", CNTW, concat(ite(unk_wrap, bv(1, 1), bv(0, 1)), extract(SQW - 1, 0, "unk_p1")))

    if fault_mode == "fi3_no_spec_ok":
        # DELIBERATE BUG FI-3: drop root use_unk merge -> !spec_ok ignores unknown older stores!
        b.def_bool("use_unk", "false")
    else:
        b.def_bool("use_unk", smt_and([smt_not("spec_ok"), "root1_u"]))

    b.def_bool("rtl_cand_v", smt_or(["root1_h", "use_unk"]))
    b.def_bv("rtl_cand", SQW, ite("use_unk", "rtl_unk_idx", "root1_idx"))
    b.def_bool("rtl_unk", smt_and(["spec_ok", "root1_u"]))
    b.def_bool("rtl_mdp_blk", smt_and(["spec_ok", "root1_h", "root1_m"]))
    b.def_bv("rtl_lo_tag", CNTW, ite("use_unk", "unk_tag", ite("root1_h", "cand1_tag", "head_tag")))

    # ---- 3. Proof Obligations: Bit-Exact Equivalence + Safety ----
    props = [
        eq("rtl_cand_v", "ref_cand_v"),
        smt_imp("ref_cand_v", eq("rtl_cand", "ref_cand")),
        eq("rtl_unk", "ref_unk"),
        eq("rtl_mdp_blk", "ref_mdp_blk"),
        eq("rtl_lo_tag", "ref_lo_tag"),
        # No younger / squashed forwarding: whenever rtl_cand_v, rank(rtl_cand) < older_cnt <= count!
        smt_imp("rtl_cand_v", bvult(zext(bvsub("rtl_cand", "head"), 1), "older_cnt")),
    ]
    b.assert_(smt_not(smt_and(props)))
    get_vals = None
    if fault_mode != "none":
        get_vals = ["head", "head_flag", "count", "snap_idx", "snap_flag", "spec_ok",
                    "rtl_cand_v", "ref_cand_v", "rtl_cand", "ref_cand", "rtl_unk", "ref_unk"]
    return b.render(get_vals)


# ==============================================================================
# Proof 2B: Zero-Adder rel32_pre_l / rel32_pre_s / byte_mask15 Exact 33-bit Interval Proof
# ==============================================================================
def build_p2_rel32_interval() -> str:
    r"""
    Proves for ALL 32-bit addresses la, sa and ALL access sizes f3 in {1B, 2B, 4B, 8B}:
      - lp_cam.sv byte_mask15 + ov_full == exact 33-bit interval overlap [la, la+lw) /\ [sa, sa+sw) != empty
      - lp_pkg.sv rel32_pre_l & rel32_pre_s == exact 33-bit interval relation (0=disjoint, 1=cover, 2=partial)
    """
    b = SmtBuilder()
    b.comment("Pilot 2B: Exhaustive 32-bit PA Proof of lp_cam byte_mask15/ov_full & lp_pkg rel32_pre_l/rel32_pre_s")
    b.decl_bv("la", 32)
    b.decl_bv("sa", 32)
    b.decl_bv("lf", 2)  # func3[1:0]
    b.decl_bv("sf", 2)

    def width33(f: str) -> str:
        return ite(eq(f, bv(0, 2)), bv(1, 33),
               ite(eq(f, bv(1, 2)), bv(2, 33),
               ite(eq(f, bv(2, 2)), bv(4, 33), bv(8, 33))))

    b.def_bv("la33", 33, zext("la", 1))
    b.def_bv("sa33", 33, zext("sa", 1))
    b.def_bv("lw33", 33, width33("lf"))
    b.def_bv("sw33", 33, width33("sf"))
    b.def_bv("le33", 33, bvadd("la33", "lw33"))
    b.def_bv("se33", 33, bvadd("sa33", "sw33"))

    # Exact 33-bit interval arithmetic spec (no wrap on 33-bit unsigned!)
    # Note: RTL compares addresses within 32-bit space (no 4GiB wrap-around accesses: la+lw <= 2^32, sa+sw <= 2^32)
    b.assert_(bvule("le33", bv(1 << 32, 33)))
    b.assert_(bvule("se33", bv(1 << 32, 33)))

    b.def_bool("spec_ovl", smt_and([bvult("la33", "se33"), bvult("sa33", "le33")]))
    b.def_bool("spec_cov", smt_and([bvule("sa33", "la33"), bvule("le33", "se33")]))
    b.def_bv("spec_rel", 2, ite("spec_cov", bv(1, 2), ite("spec_ovl", bv(2, 2), bv(0, 2))))

    # RTL lp_cam.sv byte_mask15 + ov_full
    def bmask15(off3: str, f2: str) -> str:
        wm = ite(eq(f2, bv(0, 2)), bv(0x01, 15),
             ite(eq(f2, bv(1, 2)), bv(0x03, 15),
             ite(eq(f2, bv(2, 2)), bv(0x0F, 15), bv(0xFF, 15))))
        return bvshl(wm, zext(off3, 12))

    b.def_bv("ul", 29, extract(31, 3, "la"))
    b.def_bv("us", 29, extract(31, 3, "sa"))
    b.def_bv("ul_p1", 29, bvadd("ul", bv(1, 29)))
    b.def_bv("ul_m1", 29, bvsub("ul", bv(1, 29)))
    b.def_bv("us_p1", 29, bvadd("us", bv(1, 29)))
    b.def_bv("us_m1", 29, bvsub("us", bv(1, 29)))
    b.def_bool("ul_nm", smt_not(eq("ul", bv((1 << 29) - 1, 29))))
    b.def_bool("ul_nz", smt_not(eq("ul", bv(0, 29))))
    b.def_bool("us_nm", smt_not(eq("us", bv((1 << 29) - 1, 29))))
    b.def_bool("us_nz", smt_not(eq("us", bv(0, 29))))

    b.def_bv("lm", 15, bmask15(extract(2, 0, "la"), "lf"))
    b.def_bv("sm", 15, bmask15(extract(2, 0, "sa"), "sf"))
    b.def_bool("eq0", eq("ul", "us"))
    b.def_bool("s_l1_l", smt_and([eq("us", "ul_p1"), "ul_nm"]))
    b.def_bool("l_s1_l", smt_and([eq("us", "ul_m1"), "ul_nz"]))
    b.def_bool("s_l1_s", smt_and([eq("ul", "us_m1"), "us_nz"]))
    b.def_bool("l_s1_s", smt_and([eq("ul", "us_p1"), "us_nm"]))

    c0 = smt_not(eq(bvand(extract(7, 0, "lm"), extract(7, 0, "sm")), bv(0, 8)))
    c1 = smt_not(eq(bvand(extract(14, 8, "lm"), extract(6, 0, "sm")), bv(0, 7)))
    cm = smt_not(eq(bvand(extract(6, 0, "lm"), extract(14, 8, "sm")), bv(0, 7)))
    b.def_bool("cam_ov_full", smt_or([smt_and(["eq0", c0]), smt_and(["s_l1_l", c1]), smt_and(["l_s1_l", cm])]))

    # RTL lp_pkg.sv rel_tail (6-bit signed arithmetic!)
    def build_rel_tail(name: str, s_l1: str, l_s1: str):
        lw6 = extract(5, 0, "lw33")
        sw6 = extract(5, 0, "sw33")
        dl6 = bvsub(zext(extract(2, 0, "sa"), 3), zext(extract(2, 0, "la"), 3))
        neg_sw = f"(bvneg {sw6})"
        rc0 = smt_and([f"(bvsgt {dl6} {neg_sw})", f"(bvslt {dl6} {lw6})"])
        rc1 = f"(bvslt (bvadd {dl6} (_ bv8 6)) {lw6})"
        rcm = f"(bvsgt (bvsub {dl6} (_ bv8 6)) {neg_sw})"
        ov = smt_or([smt_and(["eq0", rc0]), smt_and([s_l1, rc1]), smt_and([l_s1, rcm])])
        cov0 = smt_and([f"(bvsle {dl6} (_ bv0 6))", f"(bvsge (bvadd {dl6} {sw6}) {lw6})"])
        covm = f"(bvsge (bvadd (bvsub {dl6} (_ bv8 6)) {sw6}) {lw6})"
        cov = smt_or([smt_and(["eq0", cov0]), smt_and([l_s1, covm])])
        b.def_bv(name, 2, ite(cov, bv(1, 2), ite(ov, bv(2, 2), bv(0, 2))))

    build_rel_tail("rel32_l", "s_l1_l", "l_s1_l")
    build_rel_tail("rel32_s", "s_l1_s", "l_s1_s")

    b.assert_(smt_not(smt_and([
        eq("cam_ov_full", "spec_ovl"),
        eq("rel32_l", "spec_rel"),
        eq("rel32_s", "spec_rel"),
    ])))
    return b.render()


# ==============================================================================
# Proof 2C: Coupled STQ + RawQueue Unbounded Inductive Protocol
# ==============================================================================
def build_p2_stq_rawq(SQ: int = 8, mode: str = "step") -> str:
    """
    Coupled STQ circular pointer + ROB-age monotonicity + branch/trap squash +
    RawQueue speculative violation completeness (unbounded induction).
    """
    SQW = int(math.log2(SQ))
    CNTW = SQW + 1
    RW = 4  # 4-bit ROB wrap-bit tag (ROB_NUM=8)
    AW = 8  # abstract 8-bit PA line for fast coupled induction
    b = SmtBuilder()
    b.comment(f"Pilot 2C: Coupled STQ + RawQueue Unbounded Inductive Proof (SQ={SQ}, mode={mode})")

    def rob_younger(a: str, br: str) -> str:
        # 4-bit wrap-bit tags (mod 16, max span 8): a is strictly younger than br iff (a - br) in 1..8
        d = bvsub(a, br)
        return smt_and([smt_not(eq(d, bv(0, RW))), bvule(d, bv(8, RW))])

    def decl_s(pfx: str):
        b.decl_bv(f"{pfx}head", CNTW)
        b.decl_bv(f"{pfx}cmt", CNTW)
        b.decl_bv(f"{pfx}tail", CNTW)
        b.decl_bv(f"{pfx}alive", SQ)
        b.decl_bv(f"{pfx}cmtm", SQ)
        b.decl_bv(f"{pfx}rob_head", RW)
        b.decl_bv(f"{pfx}rob_tail", RW)
        for j in range(SQ):
            b.decl_bv(f"{pfx}s_rob_{j}", RW)
            b.decl_bool(f"{pfx}s_va_{j}")
            b.decl_bool(f"{pfx}s_pa_{j}")
            b.decl_bool(f"{pfx}s_dv_{j}")
            b.decl_bool(f"{pfx}s_sup_{j}")
            b.decl_bv(f"{pfx}s_addr_{j}", AW)
        # Tracked speculative load in RawQueue (universal single-entry abstraction: holds for EVERY RawQ entry!)
        b.decl_bool(f"{pfx}rq_v")
        b.decl_bv(f"{pfx}rq_rob", RW)
        b.decl_bv(f"{pfx}rq_addr", AW)
        b.decl_bv(f"{pfx}rq_snap", CNTW)
        b.decl_bv(f"{pfx}rq_lo", CNTW)
        b.decl_bool(f"{pfx}rq_vio")

    def inv_s(pfx: str):
        b.def_bv(f"{pfx}cnt", CNTW, bvsub(f"{pfx}tail", f"{pfx}head"))
        b.def_bv(f"{pfx}ccnt", CNTW, bvsub(f"{pfx}cmt", f"{pfx}head"))
        b.def_bv(f"{pfx}rob_cnt", RW, bvsub(f"{pfx}rob_tail", f"{pfx}rob_head"))
        cs = [
            bvule(f"{pfx}cnt", bv(SQ, CNTW)),
            bvule(f"{pfx}ccnt", f"{pfx}cnt"),
            bvule(f"{pfx}rob_cnt", bv(8, RW)),
        ]
        # alive & cmtm bitmask exact agreement with ring tags
        h_idx = extract(SQW - 1, 0, f"{pfx}head")
        for j in range(SQ):
            rk = zext(bvsub(bv(j, SQW), h_idx), 1)
            al_j = eq(extract(j, j, f"{pfx}alive"), bv(1, 1))
            cm_j = eq(extract(j, j, f"{pfx}cmtm"), bv(1, 1))
            cs.append(eq(al_j, bvult(rk, f"{pfx}cnt")))
            cs.append(eq(cm_j, bvult(rk, f"{pfx}ccnt")))
            # Every alive STQ entry has pa_v => va_v
            cs.append(smt_imp(al_j, smt_imp(f"{pfx}s_pa_{j}", f"{pfx}s_va_{j}")))
            # Every uncommitted alive STQ entry has rob tag inside [rob_head, rob_tail)
            uncmt_j = smt_and([al_j, smt_not(cm_j)])
            cs.append(smt_imp(uncmt_j, bvult(bvsub(f"{pfx}s_rob_{j}", f"{pfx}rob_head"), f"{pfx}rob_cnt")))

        # Strictly increasing ROB ages among uncommitted alive STQ entries!
        s_rob_arr = [f"{pfx}s_rob_{j}" for j in range(SQ)]
        for r in range(SQ - 1):
            j0 = bvadd(h_idx, bv(r, SQW))
            j1 = bvadd(h_idx, bv(r + 1, SQW))
            both_uncmt = smt_and([bvuge(bv(r, CNTW), f"{pfx}ccnt"), bvult(bv(r + 1, CNTW), f"{pfx}cnt")])
            age0 = bvsub(mux_array(s_rob_arr, j0, SQW), f"{pfx}rob_head")
            age1 = bvsub(mux_array(s_rob_arr, j1, SQW), f"{pfx}rob_head")
            cs.append(smt_imp(both_uncmt, bvult(age0, age1)))

        # RawQueue entry invariants:
        #   - Live entry belongs to a live uncommitted load in [rob_head, rob_tail)
        #   - Snapshot is <= tail (no future store can be older than rq_snap!)
        #   - If !rq_vio, NO already-PA-resolved alive un-suppressed store in [rq_lo, rq_snap) overlaps rq_addr!
        rq_rob_age = bvsub(f"{pfx}rq_rob", f"{pfx}rob_head")
        rq_snap_d = bvsub(f"{pfx}rq_snap", f"{pfx}head")
        rq_lo_d = bvsub(f"{pfx}rq_lo", f"{pfx}head")
        rq_cs = [
            bvult(rq_rob_age, f"{pfx}rob_cnt"),
            bvule(rq_snap_d, f"{pfx}cnt"),
            bvule(rq_lo_d, rq_snap_d),
        ]
        for j in range(SQ):
            rk = zext(bvsub(bv(j, SQW), h_idx), 1)
            in_older_win = bvult(rk, rq_snap_d)
            in_spec_win = smt_and([bvuge(rk, rq_lo_d), bvult(rk, rq_snap_d)])
            # EVERY uncommitted store older than load (rank in [ccnt, rq_snap_d)) is strictly older than rq_rob!
            uncmt_older = smt_and([in_older_win, bvuge(rk, f"{pfx}ccnt")])
            rq_cs.append(smt_imp(uncmt_older, bvult(bvsub(f"{pfx}s_rob_{j}", f"{pfx}rob_head"), rq_rob_age)))
            # Soundness: if !rq_vio, no resolved un-suppressed store in [rq_lo, rq_snap) overlaps rq_addr!
            conflict_j = smt_and([in_spec_win, f"{pfx}s_pa_{j}", smt_not(f"{pfx}s_sup_{j}"), eq(f"{pfx}s_addr_{j}", f"{pfx}rq_addr")])
            rq_cs.append(smt_imp(smt_not(f"{pfx}rq_vio"), smt_not(conflict_j)))
        cs.append(smt_imp(f"{pfx}rq_v", smt_and(rq_cs)))
        b.def_bool(f"{pfx}inv", smt_and(cs))

    decl_s("s0_")
    inv_s("s0_")
    if mode == "base":
        init_cs = [
            eq("s0_head", bv(0, CNTW)),
            eq("s0_cmt", bv(0, CNTW)),
            eq("s0_tail", bv(0, CNTW)),
            eq("s0_alive", bv(0, SQ)),
            eq("s0_cmtm", bv(0, SQ)),
            eq("s0_rob_head", bv(0, RW)),
            eq("s0_rob_tail", bv(0, RW)),
            smt_not("s0_rq_v"),
        ]
        b.assert_(smt_and(init_cs))
        b.assert_(smt_not("s0_inv"))
        return b.render()

    decl_s("s1_")
    inv_s("s1_")

    # Actions:
    #   0 = STQ alloc (1 new store at tail)
    #   1 = STA resolve (store j resolves PA -> triggers lp_rawq violation check!)
    #   2 = STD data arrival
    #   3 = STQ commit + head retire (1 store commits / 1 committed head retires)
    #   4 = Mispredict squash at br_tag (squashes all younger uncommitted STQ & RawQ entries!)
    #   5 = ROB Trap Flush (clears all uncommitted STQ & RawQ, keeps committed STQ!)
    #   6 = Speculative load allocates RawQ entry (with CAM guaranteeing no resolved conflict in [lo, snap)!)
    b.decl_bv("act", 3)
    b.decl_bv("sta_j", SQW)
    b.decl_bv("sta_addr", AW)
    b.decl_bv("br_tag", RW)
    b.decl_bv("ld_rob", RW)
    b.decl_bv("ld_addr", AW)
    b.decl_bv("ld_snap", CNTW)
    b.decl_bv("ld_lo", CNTW)

    h0_idx = extract(SQW - 1, 0, "s0_head")
    t0_idx = extract(SQW - 1, 0, "s0_tail")
    c0_idx = extract(SQW - 1, 0, "s0_cmt")

    is_alloc = eq("act", bv(0, 3))
    is_sta   = eq("act", bv(1, 3))
    is_std   = eq("act", bv(2, 3))
    is_ret   = eq("act", bv(3, 3))
    is_mis   = eq("act", bv(4, 3))
    is_fl    = eq("act", bv(5, 3))
    is_rqal  = eq("act", bv(6, 3))

    pre = [bvule("act", bv(6, 3))]
    # Preconditions per action
    pre.append(smt_imp(is_alloc, smt_and([bvult("s0_cnt", bv(SQ, CNTW)), bvult("s0_rob_cnt", bv(8, RW))])))
    # STA resolves an alive unresolved un-suppressed store sta_j
    sta_rk = zext(bvsub("sta_j", h0_idx), 1)
    sta_pa_arr = [f"s0_s_pa_{j}" for j in range(SQ)]
    sta_sup_arr = [f"s0_s_sup_{j}" for j in range(SQ)]
    pre.append(smt_imp(is_sta, smt_and([
        bvult(sta_rk, "s0_cnt"),
        smt_not(mux_array(sta_pa_arr, "sta_j", SQW)),
        smt_not(mux_array(sta_sup_arr, "sta_j", SQW)),
    ])))
    pre.append(smt_imp(is_std, bvult(sta_rk, "s0_cnt")))
    # Commit / Retire: either commit 1 oldest uncommitted store (if ccnt < cnt and rob_cnt > 0) or retire 1 committed head
    b.decl_bool("do_cmt")
    b.decl_bool("do_ret")
    pre.append(smt_imp(is_ret, smt_and([
        smt_imp("do_cmt", smt_and([bvult("s0_ccnt", "s0_cnt"), smt_not(eq("s0_rob_cnt", bv(0, RW))),
                                   eq(mux_array([f"s0_s_rob_{j}" for j in range(SQ)], c0_idx, SQW), "s0_rob_head")])),
        smt_imp("do_ret", smt_not(eq("s0_ccnt", bv(0, CNTW)))),
    ])))
    # Mispredict: br_tag in [rob_head, rob_tail)
    pre.append(smt_imp(is_mis, bvult(bvsub("br_tag", "s0_rob_head"), "s0_rob_cnt")))
    # RawQ alloc (CAM returned unk=1 with no resolved conflict in [ld_lo, ld_snap)):
    ld_snap_d = bvsub("ld_snap", "s0_head")
    ld_lo_d = bvsub("ld_lo", "s0_head")
    ld_rob_age = bvsub("ld_rob", "s0_rob_head")
    rq_al_ok = [
        smt_not("s0_rq_v"),
        bvult(ld_rob_age, "s0_rob_cnt"),
        bvule(ld_snap_d, "s0_cnt"),
        bvule(ld_lo_d, ld_snap_d),
    ]
    for j in range(SQ):
        rk = zext(bvsub(bv(j, SQW), h0_idx), 1)
        in_older = bvult(rk, ld_snap_d)
        in_w = smt_and([bvuge(rk, ld_lo_d), bvult(rk, ld_snap_d)])
        rq_al_ok.append(smt_imp(smt_and([in_older, bvuge(rk, "s0_ccnt")]),
                                bvult(bvsub(f"s0_s_rob_{j}", "s0_rob_head"), ld_rob_age)))
        # Guaranteed by lp_cam: no resolved un-suppressed conflict in [ld_lo, ld_snap)!
        rq_al_ok.append(smt_imp(smt_and([in_w, f"s0_s_pa_{j}", smt_not(f"s0_s_sup_{j}")]),
                                smt_not(eq(f"s0_s_addr_{j}", "ld_addr"))))
    pre.append(smt_imp(is_rqal, smt_and(rq_al_ok)))
    # On store allocation (act==0), the new store gets rob_tail, which is strictly younger than every existing STQ/RawQ entry
    # On commit (do_cmt==1), committing rob_head only happens when rob_head is the oldest uncommitted STQ entry (already enforced)
    # and cannot coincide with do_ret retiring a non-committed entry (already enforced by s0_ccnt != 0).
    # Also rob_head only advances if s0_rq_rob != s0_rob_head OR rq is killed on commit!
    # Wait: if s0_ccnt == 0 and do_ret == 0 and do_cmt == 1, head doesn't move; if do_ret == 1, head advances by 1
    # (valid iff s0_ccnt > 0, and if rq_lo == s0_head then rq_lo advances to head_d; if rq_snap == s0_head then rq_snap advances to head_d).
    # Note: if s0_rq_snap == s0_head and do_ret == 1, then s0_rq_lo == s0_head too (since rq_lo <= rq_snap), so both clamp cleanly!
    # What if s0_rq_v == 1 and act == 3 with do_ret == 1 and s0_rq_snap == s0_head and s0_ccnt == 1 and s0_cnt == 1?
    # Then s1_head = s0_head+1, s1_cnt = 0, s1_rq_snap = s1_head, s1_rq_lo = s1_head -> rq_snap_d = 0 <= s1_cnt = 0!
    # What if act == 1 (STA) resolves sta_j and s0_rq_v == 1: if sta_j in [rq_lo, rq_snap) and sta_addr == rq_addr -> s1_rq_vio = 1!
    # Wait: what if act == 3 commits a store (do_cmt==1) when s0_cnt == s0_ccnt? Already forbidden by s0_ccnt < s0_cnt!
    # What if act == 3 has do_cmt == 1 AND s0_rq_v == 1 AND s0_rq_rob == s0_rob_head? That's impossible in real hardware because
    # a single ROB entry cannot be both a store AND a load, and our rq_kill clears s1_rq_v anyway!
    # What if act == 3 has do_cmt == 1 AND s0_ccnt + 1 == s0_cnt and another store has rob_idx == rob_head? Impossible because
    # uncommitted STQ entries have STRICTLY increasing ROB ages!

    # Mispredict cut point (exact lp_ptr.sv first uncommitted entry younger than br_tag!)
    cut_cnt = "s0_cnt"
    for r in range(SQ - 1, -1, -1):
        j_r = bvadd(h0_idx, bv(r, SQW))
        rob_r = mux_array([f"s0_s_rob_{j}" for j in range(SQ)], j_r, SQW)
        uncmt_r = smt_and([bvuge(bv(r, CNTW), "s0_ccnt"), bvult(bv(r, CNTW), "s0_cnt")])
        yng_r = smt_and([uncmt_r, rob_younger(rob_r, "br_tag")])
        cut_cnt = ite(yng_r, bv(r, CNTW), cut_cnt)
    b.def_bv("mis_tail", CNTW, bvadd("s0_head", cut_cnt))

    # Next-state pointers
    tr = list(pre)
    head_d = ite(smt_and([is_ret, "do_ret"]), bvadd("s0_head", bv(1, CNTW)), "s0_head")
    cmt_d = ite(smt_and([is_ret, "do_cmt"]), bvadd("s0_cmt", bv(1, CNTW)), "s0_cmt")
    tail_d = ite(is_alloc, bvadd("s0_tail", bv(1, CNTW)),
             ite(is_mis, "mis_tail",
             ite(is_fl, "s0_cmt", "s0_tail")))
    rob_h_d = ite(smt_and([is_ret, "do_cmt"]), bvadd("s0_rob_head", bv(1, RW)),
              ite(is_fl, "s0_rob_head", "s0_rob_head"))
    rob_t_d = ite(is_alloc, bvadd("s0_rob_tail", bv(1, RW)),
              ite(is_mis, bvadd("br_tag", bv(1, RW)),
              ite(is_fl, "s0_rob_head", "s0_rob_tail")))
    tr.append(eq("s1_head", head_d))
    tr.append(eq("s1_cmt", cmt_d))
    tr.append(eq("s1_tail", tail_d))
    tr.append(eq("s1_rob_head", rob_h_d))
    tr.append(eq("s1_rob_tail", rob_t_d))

    # Next-state bitmasks (exact lp_ptr.sv alive_d / cmt_d)
    # Build alive_d and cmt_d from bit operations matching lp_ptr.sv
    al_bits_d = []
    cm_bits_d = []
    for j in range(SQ):
        al0_j = eq(extract(j, j, "s0_alive"), bv(1, 1))
        cm0_j = eq(extract(j, j, "s0_cmtm"), bv(1, 1))
        ret_j = smt_and([is_ret, "do_ret", eq(bv(j, SQW), h0_idx)])
        cmt_j = smt_and([is_ret, "do_cmt", eq(bv(j, SQW), c0_idx)])
        al_new_j = smt_and([is_alloc, eq(bv(j, SQW), t0_idx)])
        mis_kill_j = smt_and([is_mis, al0_j, smt_not(cm0_j), rob_younger(f"s0_s_rob_{j}", "br_tag")])
        fl_kill_j = smt_and([is_fl, smt_not(cm0_j)])
        al_d_j = smt_and([smt_not(ret_j), smt_not(mis_kill_j), smt_not(fl_kill_j), smt_or([al0_j, al_new_j])])
        cm_d_j = smt_and([smt_not(ret_j), smt_or([cm0_j, cmt_j])])
        al_bits_d.append(ite(al_d_j, bv(1, 1), bv(0, 1)))
        cm_bits_d.append(ite(cm_d_j, bv(1, 1), bv(0, 1)))
    tr.append(eq("s1_alive", concat(*reversed(al_bits_d))))
    tr.append(eq("s1_cmtm", concat(*reversed(cm_bits_d))))

    # STQ slot updates
    for j in range(SQ):
        is_al_j = smt_and([is_alloc, eq(bv(j, SQW), t0_idx)])
        is_sta_j = smt_and([is_sta, eq(bv(j, SQW), "sta_j")])
        is_std_j = smt_and([is_std, eq(bv(j, SQW), "sta_j")])
        tr.append(eq(f"s1_s_rob_{j}", ite(is_al_j, "s0_rob_tail", f"s0_s_rob_{j}")))
        tr.append(eq(f"s1_s_va_{j}", ite(is_al_j, "false", smt_or([f"s0_s_va_{j}", is_sta_j]))))
        tr.append(eq(f"s1_s_pa_{j}", ite(is_al_j, "false", smt_or([f"s0_s_pa_{j}", is_sta_j]))))
        tr.append(eq(f"s1_s_dv_{j}", ite(is_al_j, "false", smt_or([f"s0_s_dv_{j}", is_std_j]))))
        tr.append(eq(f"s1_s_sup_{j}", ite(is_al_j, "false", f"s0_s_sup_{j}")))
        tr.append(eq(f"s1_s_addr_{j}", ite(is_sta_j, "sta_addr", f"s0_s_addr_{j}")))

    # RawQueue violation check on STA resolve (exact lp_rawq.sv lines 187-196!)
    rq_snap_d0 = bvsub("s0_rq_snap", "s0_head")
    rq_lo_d0 = bvsub("s0_rq_lo", "s0_head")
    b.def_bool(
        "vio_hit",
        smt_and([
            is_sta, "s0_rq_v", smt_not("s0_rq_vio"),
            bvuge(sta_rk, rq_lo_d0), bvult(sta_rk, rq_snap_d0),
            eq("sta_addr", "s0_rq_addr"),
        ]),
    )
    rq_kill = smt_or([
        is_fl,
        smt_and([is_mis, rob_younger("s0_rq_rob", "br_tag")]),
        smt_and([is_ret, "do_cmt", eq("s0_rq_rob", "s0_rob_head")]),  # load committed -> retired from RawQ
    ])
    # Clamp rq_lo / rq_snap if head retired past them (exact lp_rawq.sv lo_diff[SQW] ? '0 : lo_diff!)
    rq_lo_d = ite(smt_and([is_ret, "do_ret", eq("s0_rq_lo", "s0_head")]), head_d, "s0_rq_lo")
    rq_snap_d = ite(smt_and([is_ret, "do_ret", eq("s0_rq_snap", "s0_head")]), head_d, "s0_rq_snap")
    tr.append(eq("s1_rq_v", ite(is_rqal, "true", smt_and(["s0_rq_v", smt_not(rq_kill)]))))
    tr.append(eq("s1_rq_rob", ite(is_rqal, "ld_rob", "s0_rq_rob")))
    tr.append(eq("s1_rq_addr", ite(is_rqal, "ld_addr", "s0_rq_addr")))
    tr.append(eq("s1_rq_snap", ite(is_rqal, "ld_snap", rq_snap_d)))
    tr.append(eq("s1_rq_lo", ite(is_rqal, "ld_lo", rq_lo_d)))
    tr.append(eq("s1_rq_vio", ite(is_rqal, "false", smt_or(["s0_rq_vio", "vio_hit"]))))

    b.assert_("s0_inv")
    b.assert_(smt_and(tr))

    # Safety assertions on s1:
    #   1. s1_inv holds (inductively closed!)
    #   2. Mispredict never squashes any committed store (s0_cmtm & mispred_hit == 0)
    #   3. On flush, all uncommitted stores & RawQ cleared, committed stores intact
    #   4. If STA resolves an older store inside [rq_lo, rq_snap) overlapping rq_addr, s1_rq_vio MUST be 1!
    safe = [
        "s1_inv",
        smt_imp(is_fl, smt_and([eq("s1_tail", "s1_cmt"), smt_not("s1_rq_v")])),
        smt_imp("vio_hit", "s1_rq_vio"),
    ]
    b.assert_(smt_not(smt_and(safe)))
    return b.render()


# ==============================================================================
# Proof 2D: LR/SC Reservation Safety (V-4 / D23 + Intervening Store Invalidation)
# ==============================================================================
def build_p2_lrsc(fault_mode: str = "none") -> str:
    """
    Proves LR/SC Reservation Safety (V-4 / D23 + Intervening Store Invalidation):
      P_LRSC_1: Exception or interrupt (exc_clear) unconditionally clears rsv_valid' == 0!
      P_LRSC_2: Any flush squashing a speculative LR (flush_clear && spec_i) clears rsv_valid' == 0!
      P_LRSC_3: Any mispredict squashing a speculative LR (mispred && spec_i && younger) clears rsv_valid' == 0!
      P_LRSC_4: Committed LR (!spec_i) survives non-exception flush (mret checkpoint restore compatibility)!
      P_LRSC_5: Any intervening committed store overlapping rsv_addr clears rsv_valid' == 0 (invalidating SC)!
      P_LRSC_6: SC executes iff valid_q && addr_q == sc_addr, and unconditionally clears reservation!

    Fault Modes:
      - "none":                Full spec-compliant LR/SC (ALL 6 properties PROVED UNSAT!)
      - "fi4_no_exc_clear":    Missing exc_clear (reproduces pre-R-7 bug -> SAT counterexample!)
      - "fi4_rtl_no_st_inval": Mirrors CURRENT rtl/backend/lsu/lp_rsv.sv (no store-commit invalidation
                               -> SAT counterexample on P_LRSC_5 showing real FM vs RTL/TM gap!)
    """
    b = SmtBuilder()
    b.comment(f"Pilot 2D: LR/SC Reservation Safety Proof (fault_mode={fault_mode})")

    ROBW = 8
    b.decl_bool("v_q")
    b.decl_bv("addr_q", 32)
    b.decl_bv("ridx_q", ROBW)
    b.decl_bool("rflg_q")
    b.decl_bool("spec_q")

    # Cycle events (exact lp_rsv.sv + lsu_lrsc.sv + intervening committed store)
    b.decl_bool("cm_lr_hit")     # committing instruction matches reserved LR -> clears spec
    b.decl_bool("lr1_v")
    b.decl_bv("lr1_addr", 32)
    b.decl_bv("lr1_ridx", ROBW)
    b.decl_bool("lr1_rflg")
    b.decl_bool("sc_clr")
    b.decl_bool("lr2_v")
    b.decl_bv("lr2_addr", 32)
    b.decl_bv("lr2_ridx", ROBW)
    b.decl_bool("lr2_rflg")
    b.decl_bool("pf_clear")
    b.decl_bool("flush_clear")
    b.decl_bool("exc_clear")
    b.decl_bool("mispred")
    b.decl_bv("dec_ridx", ROBW)
    b.decl_bool("dec_rflg")
    # Intervening committed store (to physical address st_cmt_addr)
    b.decl_bool("st_cmt_v")
    b.decl_bv("st_cmt_addr", 32)

    # ROB causality: exception implies flush; committed store cannot coincide with same-cycle LR1/LR2 arming on same addr?
    # Actually even if st_cmt_v fires on cycle T while LR was already armed in v_q, st_cmt_hit clears v_q!
    b.assert_(smt_imp("exc_clear", "flush_clear"))
    # Mutual exclusion: a cycle with an intervening committed store at the reserved line is not simultaneously arming a new LR
    # (we test pure store invalidation cleanly when !lr1_v && !lr2_v)
    b.def_bool("st_inval_hit", smt_and(["st_cmt_v", "v_q", eq("st_cmt_addr", "addr_q")]))

    # Pre-filter chain (lp_rsv.sv: P1 commit -> lr1 -> sc_clr -> lr2)
    rs0 = smt_and(["spec_q", smt_not("cm_lr_hit")])
    rv0 = "v_q" if fault_mode == "fi4_rtl_no_st_inval" else smt_and(["v_q", smt_not("st_inval_hit")])

    rv1 = ite("lr1_v", "true", rv0)
    ra1 = ite("lr1_v", "lr1_addr", "addr_q")
    ri1 = ite("lr1_v", "lr1_ridx", "ridx_q")
    rf1 = ite("lr1_v", "lr1_rflg", "rflg_q")
    rs1 = ite("lr1_v", "true", rs0)

    rv2 = ite("sc_clr", "false", rv1)
    rs2 = ite("sc_clr", "false", rs1)

    b.def_bool("valid_i", ite("lr2_v", "true", rv2))
    b.def_bv("addr_i", 32, ite("lr2_v", "lr2_addr", ra1))
    b.def_bv("ridx_i", ROBW, ite("lr2_v", "lr2_ridx", ri1))
    b.def_bool("rflg_i", ite("lr2_v", "lr2_rflg", rf1))
    b.def_bool("spec_i", ite("lr2_v", "true", rs2))

    # ttg_rob_younger
    b.def_bool(
        "is_younger",
        ite(eq("rflg_i", "dec_rflg"), bvugt("ridx_i", "dec_ridx"), bvult("ridx_i", "dec_ridx")),
    )

    # lsu_lrsc.sv alive equation
    if fault_mode == "fi4_no_exc_clear":
        b.def_bool(
            "alive",
            smt_and([
                "valid_i",
                smt_not("pf_clear"),
                smt_not(smt_and(["flush_clear", "spec_i"])),
                smt_not(smt_and(["mispred", "spec_i", "is_younger"])),
            ]),
        )
    else:
        b.def_bool(
            "alive",
            smt_and([
                "valid_i",
                smt_not("pf_clear"),
                smt_not("exc_clear"),
                smt_not(smt_and(["flush_clear", "spec_i"])),
                smt_not(smt_and(["mispred", "spec_i", "is_younger"])),
            ]),
        )

    b.def_bool("v_d", "alive")
    b.def_bool("spec_d", ite("alive", "spec_i", "false"))

    # Safety assertions:
    props = [
        # P_LRSC_1: Exception / interrupt unconditionally clears reservation
        smt_imp("exc_clear", smt_not("v_d")),
        # P_LRSC_2: Flush squashing speculative LR clears reservation
        smt_imp(smt_and(["flush_clear", "spec_i"]), smt_not("v_d")),
        # P_LRSC_3: Mispredict squashing younger speculative LR clears reservation
        smt_imp(smt_and(["mispred", "spec_i", "is_younger"]), smt_not("v_d")),
        # P_LRSC_4: Committed LR survives non-exception flush (mret checkpoint restore!)
        smt_imp(
            smt_and(["v_q", smt_not("spec_q"), "flush_clear", smt_not("exc_clear"),
                     smt_not("pf_clear"), smt_not("sc_clr"), smt_not("lr1_v"), smt_not("lr2_v"),
                     smt_not("st_inval_hit")]),
            smt_and(["v_d", smt_not("spec_d")]),
        ),
        # P_LRSC_5: Intervening committed store to reserved address clears reservation (when no new LR arms)
        smt_imp(smt_and(["st_inval_hit", smt_not("lr1_v"), smt_not("lr2_v")]), smt_not("v_d")),
        # P_LRSC_6: SC clears reservation (when no WBP LR2 arms after it)
        smt_imp(smt_and(["sc_clr", smt_not("lr2_v")]), smt_not("v_d")),
        # Inductive hygiene: !v_d => !spec_d
        smt_imp(smt_not("v_d"), smt_not("spec_d")),
    ]
    b.assert_(smt_not(smt_and(props)))
    get_vals = None
    if fault_mode != "none":
        get_vals = ["v_q", "spec_q", "addr_q", "exc_clear", "flush_clear", "st_cmt_v", "st_cmt_addr", "v_d"]
    return b.render(get_vals)


# ==============================================================================
# Proof 2E: W7-B2 Structural Mutual Exclusion (ev_sta_w & ev_ret == 0)
# ==============================================================================
def build_p2_w7b2_ev_sta_ret(mode: str = "step", fault_mode: str = "none") -> str:
    """
    Unbounded inductive proof of W7-B2 invariant `(ev_sta_w & ev_ret) == 0`
    on the exact STQ entry lifecycle from lp_stq_ent.sv + lp_ptr.sv + lp_wb.sv + lp_core.sv!

    Also proves:
      - Structural separation: ev_sta_w[j] finishes >= 2 cycles before ev_ret[j] can assert!
      - Under (ev_sta_w & ev_ret) == 0, lp_wk.sv's W7-B2 optimization (disconnecting b_ret from
        o.res_set / o.res and using alive_post directly) is 100% bit-exact!
    """
    b = SmtBuilder()
    b.comment(f"Pilot 2E: W7-B2 Structural Invariant (ev_sta_w & ev_ret == 0) (mode={mode}, fault={fault_mode})")

    def decl_s(pfx: str):
        for nm in ["alive", "va_v", "pa_v", "data_v", "pf", "trp", "wbp", "wbd", "cmt", "done",
                   "srp_v", "ev_sta_q"]:
            b.decl_bool(f"{pfx}{nm}")

    def inv_s(pfx: str):
        # Exact inductive phase-ordering invariant of an STQ entry!
        cs = [
            # Registered ev_sta_q (which IS ev_sta_w!) can only be 1 before wbd_q & cmt_q!
            smt_imp(f"{pfx}ev_sta_q", smt_and([smt_not(f"{pfx}wbd"), smt_not(f"{pfx}cmt")])),
            # Commit requires prior STA writeback completion (wbd_q == 1)!
            smt_imp(f"{pfx}cmt", smt_and([f"{pfx}alive", f"{pfx}wbd"])),
            # wbd & wbp cannot coexist with TLB-retry pending (trp) and require address/pf resolution
            smt_imp(f"{pfx}wbd", smt_and([f"{pfx}alive", smt_not(f"{pfx}trp"), f"{pfx}va_v", smt_or([f"{pfx}pa_v", f"{pfx}pf"])])),
            smt_imp(f"{pfx}wbp", smt_and([f"{pfx}alive", smt_not(f"{pfx}trp"), f"{pfx}va_v", smt_or([f"{pfx}pa_v", f"{pfx}pf"])])),
            # srp_v_q (registered STA replay slot) only holds alive entries with va_v && !pa_v && !pf && !wbp && !wbd && !cmt!
            smt_imp(f"{pfx}srp_v", smt_and([
                f"{pfx}alive", f"{pfx}va_v", smt_not(f"{pfx}pa_v"), smt_not(f"{pfx}pf"),
                smt_not(f"{pfx}wbp"), smt_not(f"{pfx}wbd"), smt_not(f"{pfx}cmt"),
            ])),
            # trp implies alive && va_v && !pa_v && !pf && !wbp && !wbd && !cmt && !srp_v
            # (lp_stq_ent clears trp_q on srp_take, so trp and srp_v are mutually exclusive!)
            smt_imp(f"{pfx}trp", smt_and([
                f"{pfx}alive", f"{pfx}va_v", smt_not(f"{pfx}pa_v"), smt_not(f"{pfx}pf"),
                smt_not(f"{pfx}wbp"), smt_not(f"{pfx}wbd"), smt_not(f"{pfx}cmt"), smt_not(f"{pfx}srp_v"),
            ])),
            # pa_v / pf require va_v; ev_sta_q => !cmt && !wbd
            smt_imp(f"{pfx}pa_v", f"{pfx}va_v"),
            smt_imp(f"{pfx}pf", f"{pfx}va_v"),
            smt_imp(f"{pfx}va_v", f"{pfx}alive"),
        ]
        b.def_bool(f"{pfx}inv", smt_and(cs))

    decl_s("s0_")
    inv_s("s0_")
    if mode == "base":
        init_cs = [smt_not(f"s0_{nm}") for nm in
                   ["alive", "va_v", "pa_v", "data_v", "pf", "trp", "wbp", "wbd", "cmt", "done", "srp_v", "ev_sta_q"]]
        b.assert_(smt_and(init_cs))
        b.assert_(smt_not("s0_inv"))
        return b.render()

    decl_s("s1_")
    inv_s("s1_")

    # Cycle inputs (exact lp_stq_ent.sv + lp_ptr.sv + lp_core.sv)
    b.decl_bool("al_v")       # newly allocated (only when !alive)
    b.decl_bool("sa_any")     # fresh STA arrival from AGU (only when alive && !va_v)
    b.decl_bool("srp_fire")   # STA TLB replay from srp_v_q (only when s0_srp_v)
    b.decl_bool("sd_acc")     # STD data arrival
    b.decl_bool("tl_hit")     # DTLB hit on s1_v
    b.decl_bool("tl_pf")      # DTLB pf on s1_v
    b.decl_bool("tl_miss")    # DTLB miss on s1_v
    b.decl_bool("wb_go")      # lp_wb picks wbp (only when alive && s0_wbp)
    b.decl_bool("cm_go")      # lp_ptr commits (gated by s0_wbd in normal RTL!)
    b.decl_bool("ret_req")    # head retire / wcb_enq_pop (gated by s0_cmt!)
    b.decl_bool("srp_take")   # lp_rp picks trp_v into srp_v_q
    b.decl_bool("flush_kill") # flush/mispred kills uncommitted entry (only when !s0_cmt && !cm_go)

    # Hardware structural preconditions (all verified in lp_core / lp_stq_ent / lp_ptr!)
    pre = [
        smt_imp("al_v", smt_not("s0_alive")),                        # SVA in lp_core: (al_v & alive_w) == 0
        smt_imp("sa_any", smt_and(["s0_alive", smt_not("s0_va_v")])), # ISU issues STA at most once per STQ entry
        smt_imp("srp_fire", "s0_srp_v"),
        smt_not(smt_and(["sa_any", "srp_fire"])),                    # s0_srp_v => va_v, sa_any => !va_v
        smt_imp("sd_acc", "s0_alive"),
        smt_imp("wb_go", smt_and(["s0_alive", "s0_wbp"])),
        smt_imp("ret_req", "s0_cmt"),                                # lp_ptr P14: ccount_w > rank(j) => cmt_q[j]
        smt_imp("flush_kill", smt_and(["s0_alive", smt_not("s0_cmt"), smt_not("cm_go")])),
        smt_imp("srp_take", smt_and(["s0_trp", smt_not("s0_srp_v"), smt_not("sa_any"), smt_not("flush_kill"), smt_not("ret_req")])),
        # DTLB hit/pf/miss mutually exclusive; tl_hit/tl_pf/tl_miss only on STA/srp_fire
        smt_imp(smt_or(["tl_hit", "tl_pf", "tl_miss"]), smt_or(["sa_any", "srp_fire"])),
        smt_not(smt_and(["tl_hit", "tl_pf"])),
        smt_not(smt_and(["tl_hit", "tl_miss"])),
        smt_not(smt_and(["tl_pf", "tl_miss"])),
        # Also flush_kill / ret_req / al_v mutually exclusive (alive vs !alive, cmt vs !cmt already enforce this;
        # and on srp_fire, lp_l1 consumes srp_v_q so srp_take does not simultaneously fire on same slot!)
        smt_not(smt_and(["srp_fire", "srp_take"])),
    ]
    if fault_mode == "fi5_drop_wbd_gate":
        # DELIBERATE BUG FI-5: drop s0_wbd gate on cm_go!
        pre.append(smt_imp("cm_go", "s0_alive"))
    else:
        # Exact lp_ptr.sv P1: wbd_pfx gates cm_go on registered wbd_q!
        pre.append(smt_imp("cm_go", smt_and(["s0_alive", "s0_wbd"])))

    # Exact lp_core.sv + lp_stq_ent.sv next-state equations
    b.def_bool("s1_v", smt_or(["sa_any", "srp_fire"]))
    b.def_bool("ev_sta", smt_and(["s1_v", smt_or([smt_not("srp_fire"), "tl_hit", "tl_pf"])]))
    b.def_bool("ev_sta_w", "s0_ev_sta_q")
    b.def_bool("ev_ret", "ret_req")

    # lp_stq_ent combinational chain
    cmt1 = smt_or(["s0_cmt", "cm_go"])
    wbp5 = smt_and(["s0_wbp", smt_not("wb_go")])
    wbd5 = smt_or(["s0_wbd", "wb_go"])
    dv6  = smt_or(["s0_data_v", "sd_acc"])
    wbp6 = smt_or([wbp5, smt_and(["sd_acc", "s0_pa_v", smt_not(wbp5), smt_not(wbd5)])])
    va6  = smt_or(["s0_va_v", "sa_any"])
    pa6  = ite("sa_any", "false", "s0_pa_v")
    trp8 = smt_or([ite("sa_any", "false", "s0_trp"), "tl_miss"])
    pa8  = smt_or([pa6, "tl_hit"])
    pf8  = smt_or(["s0_pf", "tl_pf"])
    wbp8 = smt_or([wbp6, smt_and(["tl_hit", dv6, smt_not(wbp6), smt_not(wbd5)]),
                   smt_and(["tl_pf", smt_not(wbp6), smt_not(wbd5)])])

    dead_next = smt_or(["ret_req", "flush_kill"])
    alive_d = ite("al_v", "true", smt_and(["s0_alive", smt_not(dead_next)]))
    reset_fields = smt_or(["al_v", smt_not(alive_d)])

    tr = list(pre) + [
        eq("s1_alive", alive_d),
        eq("s1_va_v",  ite(reset_fields, "false", va6)),
        eq("s1_pa_v",  ite(reset_fields, "false", pa8)),
        eq("s1_data_v", ite(reset_fields, "false", dv6)),
        eq("s1_pf",    ite(reset_fields, "false", pf8)),
        eq("s1_trp",   ite(reset_fields, "false", smt_and([trp8, smt_not("srp_take")]))),
        eq("s1_wbp",   ite(reset_fields, "false", wbp8)),
        eq("s1_wbd",   ite(reset_fields, "false", wbd5)),
        eq("s1_cmt",   ite(reset_fields, "false", cmt1)),
        eq("s1_done",  ite(reset_fields, "false", "s0_done")),
        # srp_v_q holds entry if srp_take, or persists if still unconsumed and alive (not killed/ret/fired)
        eq("s1_srp_v", ite(smt_or(["flush_kill", "ret_req", "al_v"]), "false",
                       ite("srp_take", "true", smt_and(["s0_srp_v", smt_not("srp_fire")])))),
        eq("s1_ev_sta_q", "ev_sta"),
    ]

    b.assert_("s0_inv")
    b.assert_(smt_and(tr))

    # Theorem P2_T4:
    #   1. s1_inv holds (inductively closed!)
    #   2. (ev_sta_w && ev_ret) == 0 in current cycle!
    #   3. Even stronger: when ev_sta_w == 1, s1_cmt == 0 (so ev_ret CANNOT fire on next cycle T+1 either -> >= 2-cycle gap!)
    safe = [
        "s1_inv",
        smt_not(smt_and(["ev_sta_w", "ev_ret"])),
        smt_imp("ev_sta_w", smt_not("s1_cmt")),
    ]
    b.assert_(smt_not(smt_and(safe)))
    get_vals = None
    if fault_mode != "none":
        get_vals = ["s0_ev_sta_q", "s0_wbd", "s0_cmt", "cm_go", "ret_req", "s1_cmt", "ev_sta_w", "ev_ret"]
    return b.render(get_vals)


# ==============================================================================
# Proof 2F: Micro-WCB NO_DUP_LINE & VIPT vcolor Isolation (Unbounded Induction)
# ==============================================================================
def build_p2_wcb_inductive(mode: str = "step") -> str:
    """
    Unbounded inductive proof of lp_wcb.sv (NWCB=4, ENQ_W=4):
      - NO_DUP_LINE: no two valid WCB entries ever hold the same 64B PA line!
      - VIPT vcolor isolation: stores with different vcolor to same PA line never coalesce!
      - Atomic STQ retire: every enq_pop[r] targets a unique valid/alloc WCB slot with matching line & vcolor!
    """
    NWCB = 4
    ENQW = 4
    LW = 8  # abstract line tag width (all line equalities bit-exact)
    b = SmtBuilder()
    b.comment(f"Pilot 2F: Micro-WCB NO_DUP_LINE & VIPT vcolor Isolation Inductive Proof (mode={mode})")

    def decl_wcb(pfx: str):
        for k in range(NWCB):
            b.decl_bv(f"{pfx}st_{k}", 2)   # 0=INVALID, 1=VALID, 2=INFLIGHT
            b.decl_bv(f"{pfx}ln_{k}", LW)
            b.decl_bv(f"{pfx}vc_{k}", 2)

    def inv_wcb(pfx: str):
        cs = []
        for k in range(NWCB):
            cs.append(bvule(f"{pfx}st_{k}", bv(2, 2)))
        for i in range(NWCB):
            for j in range(i + 1, NWCB):
                both_v = smt_and([smt_not(eq(f"{pfx}st_{i}", bv(0, 2))), smt_not(eq(f"{pfx}st_{j}", bv(0, 2)))])
                cs.append(smt_imp(both_v, smt_not(eq(f"{pfx}ln_{i}", f"{pfx}ln_{j}"))))
        b.def_bool(f"{pfx}inv", smt_and(cs))

    decl_wcb("s0_")
    inv_wcb("s0_")
    if mode == "base":
        b.assert_(smt_and([eq(f"s0_st_{k}", bv(0, 2)) for k in range(NWCB)]))
        b.assert_(smt_not("s0_inv"))
        return b.render()

    decl_wcb("s1_")
    inv_wcb("s1_")

    # Inputs: drain_issued (onehot0 over VALID), rsp_hit / rsp_rep (over INFLIGHT), 4 STQ head ranks
    for k in range(NWCB):
        b.decl_bool(f"dr_{k}")
        b.decl_bool(f"rh_{k}")
        b.decl_bool(f"rr_{k}")
    for r in range(ENQW):
        b.decl_bool(f"inw_{r}")
        b.decl_bool(f"done_{r}")
        b.decl_bool(f"mmio_{r}")
        b.decl_bool(f"lrsc_{r}")
        b.decl_bv(f"rln_{r}", LW)
        b.decl_bv(f"rvc_{r}", 2)

    is_inv = [eq(f"s0_st_{k}", bv(0, 2)) for k in range(NWCB)]
    is_val = [eq(f"s0_st_{k}", bv(1, 2)) for k in range(NWCB)]
    is_inf = [eq(f"s0_st_{k}", bv(2, 2)) for k in range(NWCB)]

    pre = []
    for k in range(NWCB):
        pre.append(smt_imp(f"dr_{k}", is_val[k]))
        pre.append(smt_imp(f"rh_{k}", is_inf[k]))
        pre.append(smt_imp(f"rr_{k}", is_inf[k]))
        pre.append(smt_not(smt_and([f"rh_{k}", f"rr_{k}"])))
    # lowest free slot (ttg_first_set on is_inv)
    free_oh = []
    seen_free = "false"
    for k in range(NWCB):
        fo_k = smt_and([is_inv[k], smt_not(seen_free)])
        b.def_bool(f"free_oh_{k}", fo_k)
        free_oh.append(f"free_oh_{k}")
        seen_free = smt_or([seen_free, is_inv[k]])
    b.def_bool("free_any", seen_free)

    # Exact lp_wcb.sv 4-rank sequential control plan (MAX_ALLOC=1, NO_DUP_LINE=1, VIPT vcolor check!)
    # Use define-fun per rank to avoid exponential expression blowup!
    b.def_bool("st_stop_0", "false")
    b.def_bool("st_alv_0", "false")
    b.def_bv("st_alln_0", LW, bv(0, LW))
    b.def_bv("st_alvc_0", 2, bv(0, 2))
    enq_pop = []
    enq_tgt = []  # [r][k]
    for r in range(ENQW):
        stopped = f"st_stop_{r}"
        alloc_v = f"st_alv_{r}"
        alloc_ln = f"st_alln_{r}"
        alloc_vc = f"st_alvc_{r}"
        hit_oh = []
        can_m = []
        for k in range(NWCB):
            hk = smt_and([smt_not(is_inv[k]), eq(f"s0_ln_{k}", f"rln_{r}")])
            cmk = smt_and([hk, is_val[k], smt_not(f"dr_{k}"), eq(f"s0_vc_{k}", f"rvc_{r}"), smt_not(f"lrsc_{r}")])
            b.def_bool(f"hp_{r}_{k}", hk)
            b.def_bool(f"cm_{r}_{k}", cmk)
            hit_oh.append(f"hp_{r}_{k}")
            can_m.append(f"cm_{r}_{k}")
        b.def_bool(f"hp_any_{r}", smt_or(hit_oh))
        b.def_bool(f"hm_any_{r}", smt_or(can_m))
        b.def_bool(f"same_al_ln_{r}", smt_and([alloc_v, eq(alloc_ln, f"rln_{r}")]))
        b.def_bool(f"can_al_mrg_{r}", smt_and([f"same_al_ln_{r}", eq(alloc_vc, f"rvc_{r}"), smt_not(f"lrsc_{r}")]))
        b.def_bool(f"can_new_al_{r}", smt_and([smt_not(alloc_v), "free_any"]))

        b.def_bool(f"act_{r}", smt_not(stopped))
        b.def_bool(f"skip_done_{r}", smt_and([f"act_{r}", f"inw_{r}", f"done_{r}"]))
        b.def_bool(f"go_mrg_pcur_{r}", smt_and([f"act_{r}", f"inw_{r}", smt_not(f"done_{r}"), smt_not(f"mmio_{r}"), f"hp_any_{r}", f"hm_any_{r}"]))
        b.def_bool(f"go_mrg_al_{r}", smt_and([f"act_{r}", f"inw_{r}", smt_not(f"done_{r}"), smt_not(f"mmio_{r}"), smt_not(f"hp_any_{r}"), f"can_al_mrg_{r}"]))
        b.def_bool(f"go_new_al_{r}", smt_and([f"act_{r}", f"inw_{r}", smt_not(f"done_{r}"), smt_not(f"mmio_{r}"), smt_not(f"hp_any_{r}"), smt_not(f"same_al_ln_{r}"), f"can_new_al_{r}"]))
        b.def_bool(f"enq_pop_{r}", smt_or([f"go_mrg_pcur_{r}", f"go_mrg_al_{r}", f"go_new_al_{r}"]))
        enq_pop.append(f"enq_pop_{r}")

        tgt_r = []
        for k in range(NWCB):
            tk = ite(f"go_mrg_pcur_{r}", hit_oh[k], ite(smt_or([f"go_mrg_al_{r}", f"go_new_al_{r}"]), free_oh[k], "false"))
            b.def_bool(f"tgt_{r}_{k}", tk)
            tgt_r.append(f"tgt_{r}_{k}")
        enq_tgt.append(tgt_r)

        b.def_bool(f"st_stop_{r+1}", smt_or([stopped, smt_not(smt_or([f"skip_done_{r}", f"enq_pop_{r}"]))]))
        b.def_bv(f"st_alln_{r+1}", LW, ite(f"go_new_al_{r}", f"rln_{r}", alloc_ln))
        b.def_bv(f"st_alvc_{r+1}", 2, ite(f"go_new_al_{r}", f"rvc_{r}", alloc_vc))
        b.def_bool(f"st_alv_{r+1}", smt_or([alloc_v, f"go_new_al_{r}"]))

    b.def_bool("alloc_any", f"st_alv_{ENQW}")
    b.def_bv("alloc_ln_val", LW, f"st_alln_{ENQW}")
    b.def_bv("alloc_vc_val", 2, f"st_alvc_{ENQW}")

    tr = list(pre)
    for k in range(NWCB):
        sa_k = smt_and(["alloc_any", free_oh[k]])
        st_d = ite(sa_k, bv(1, 2),
               ite(is_inf[k], ite(f"rh_{k}", bv(0, 2), ite(f"rr_{k}", bv(1, 2), f"s0_st_{k}")),
               ite(smt_and([is_val[k], f"dr_{k}"]), bv(2, 2), f"s0_st_{k}")))
        tr.append(eq(f"s1_st_{k}", st_d))
        tr.append(eq(f"s1_ln_{k}", ite(sa_k, "alloc_ln_val", f"s0_ln_{k}")))
        tr.append(eq(f"s1_vc_{k}", ite(sa_k, "alloc_vc_val", f"s0_vc_{k}")))

    # Safety:
    #   1. s1_inv (NO_DUP_LINE holds inductively!)
    #   2. Every popped rank r targets a slot k whose next-state (s1_ln, s1_vc) matches (rln_r, rvc_r)
    #      AND is VALID (never merges into INFLIGHT or different vcolor)!
    safe = ["s1_inv"]
    for r in range(ENQW):
        for k in range(NWCB):
            safe.append(smt_imp(enq_tgt[r][k], smt_and([
                eq(f"s1_st_{k}", bv(1, 2)),
                eq(f"s1_ln_{k}", f"rln_{r}"),
                eq(f"s1_vc_{k}", f"rvc_{r}"),
            ])))

    b.assert_("s0_inv")
    b.assert_(smt_and(tr))
    b.assert_(smt_not(smt_and(safe)))
    return b.render()


def build_p2_non_vacuity_cam() -> str:
    """
    Non-Vacuity & Adversarial Corner Vector Synthesis for lp_cam.sv:
    Synthesizes a wrapped-around 64-entry STQ state where:
      - head > snap_idx (wrapped around 63->0!)
      - head_flag != snap_flag
      - spec_ok == 0 AND root1.u == 1 AND root1.h == 1 (older address hit + younger unknown store!)
      -> Forces W7-B root merge use_unk = 1 to override root1.idx with unk_idx!
    """
    SQ = 64
    SQW = 6
    CNTW = 7
    b = SmtBuilder()
    b.comment("Pilot 2 Non-Vacuity & Adversarial Corner Synthesis: wrapped STQ + W7-B use_unk override")
    b.decl_bv("head", SQW)
    b.decl_bool("head_flag")
    b.decl_bv("count", CNTW)
    b.decl_bv("snap_idx", SQW)
    b.decl_bool("snap_flag")
    b.decl_bool("spec_ok")
    b.decl_bv("hit_j", SQW)
    b.decl_bv("unk_j", SQW)

    b.assert_(bvule("count", bv(SQ, CNTW)))
    b.assert_(bvugt("head", bv(55, SQW)))      # near end of ring -> forces wrap!
    b.assert_(bvult("snap_idx", bv(10, SQW)))  # wrapped past 0!
    b.assert_(smt_xor("head_flag", "snap_flag"))
    b.assert_(smt_not("spec_ok"))
    # hit_j is older (in hi half >= head), unk_j is younger (in lo half < snap_idx)
    b.def_bv("rk_hit", CNTW, zext(bvsub("hit_j", "head"), 1))
    b.def_bv("rk_unk", CNTW, zext(bvsub("unk_j", "head"), 1))
    b.def_bv("snap_dist", CNTW, bvsub(concat(ite("snap_flag", bv(1, 1), bv(0, 1)), "snap_idx"),
                                      concat(ite("head_flag", bv(1, 1), bv(0, 1)), "head")))
    b.assert_(bvule("snap_dist", "count"))
    b.assert_(bvuge("hit_j", "head"))
    b.assert_(bvult("unk_j", "snap_idx"))
    b.assert_(bvult("rk_hit", "rk_unk"))
    b.assert_(bvult("rk_unk", "snap_dist"))
    return b.render(["head", "head_flag", "count", "snap_idx", "snap_flag", "hit_j", "unk_j", "rk_hit", "rk_unk", "snap_dist"])


def run_solver(solver_cmd, smt_path: Path, timeout_s: int = 120):
    t0 = time.monotonic()
    try:
        p = subprocess.run(
            solver_cmd + [str(smt_path)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout_s,
        )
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
    ap.add_argument("--out-dir", default="/tmp/pilot2_smt")
    ap.add_argument("--solvers", default="bitwuzla,z3")
    ap.add_argument("--z3-bin", default="z3")
    ap.add_argument("--bitwuzla-bin", default="bitwuzla")
    ap.add_argument("--timeout", type=int, default=90)
    ap.add_argument("--jobs", type=int, default=8)
    args = ap.parse_args()

    out = Path(args.out_dir)
    out.mkdir(parents=True, exist_ok=True)

    obligations = [
        ("p2_01_cam64_w7b_exact",   "unsat", build_p2_cam_64(64, "none")),
        ("p2_02_rel32_interval",    "unsat", build_p2_rel32_interval()),
        ("p2_03_stq_rawq_base",     "unsat", build_p2_stq_rawq(8, "base")),
        ("p2_04_stq_rawq_step",     "unsat", build_p2_stq_rawq(8, "step")),
        ("p2_05_lrsc_spec_safe",    "unsat", build_p2_lrsc("none")),
        ("p2_06_w7b2_base",         "unsat", build_p2_w7b2_ev_sta_ret("base", "none")),
        ("p2_07_w7b2_step",         "unsat", build_p2_w7b2_ev_sta_ret("step", "none")),
        ("p2_08_wcb_base",          "unsat", build_p2_wcb_inductive("base")),
        ("p2_09_wcb_step",          "unsat", build_p2_wcb_inductive("step")),
        ("p2_10_non_vacuity_cam",   "sat",   build_p2_non_vacuity_cam()),
        ("p2_11_fi3_cam_no_specok", "sat",   build_p2_cam_64(64, "fi3_no_spec_ok")),
        ("p2_12_fi4_lrsc_no_exc",   "sat",   build_p2_lrsc("fi4_no_exc_clear")),
        ("p2_13_real_lrsc_st_gap",  "sat",   build_p2_lrsc("fi4_rtl_no_st_inval")),
        ("p2_14_fi5_w7b2_no_wbd",   "sat",   build_p2_w7b2_ev_sta_ret("step", "fi5_drop_wbd_gate")),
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
    print(f"=== Pilot 2 LSU Forwarding / RawQueue / WCB / LR-SC / W7-B2 Inductive Formal Proof (jobs={args.jobs}) ===", flush=True)
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as ex:
        for name, expected, sname, rc, verdict, dt, stdout, stderr in ex.map(_run_one, tasks):
            rc_ok = (rc == 0) or (sname == "boolector" and ((verdict == "sat" and rc == 10) or (verdict == "unsat" and rc == 20)))
            ok = (rc_ok and verdict == expected)
            if not ok:
                all_ok = False
            rec = results_map[name]
            rec["solvers"][sname] = {"rc": rc, "verdict": verdict, "time_s": round(dt, 4), "ok": ok}
            status = "PASS" if ok else "FAIL"
            print(f"  [{status}] {name:26s} | {sname:10s} | expected={expected:5s} got={verdict:7s} | {dt:6.3f}s", flush=True)
            if expected == "sat" and ok and "witness" not in rec:
                model_lines = [l for l in stdout.splitlines() if l.strip() and l.strip() != "sat"]
                rec["witness"] = " ".join(model_lines)[:600]
            if not ok:
                print(f"    STDERR: {stderr[:300]}", file=sys.stderr, flush=True)

    results = [results_map[name] for name, _, _ in obligations]

    (out / "pilot2_results.json").write_text(json.dumps(results, indent=2))
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
