// Formal-Pilot Derived SVA Protocol Monitors (simulation & formal; never synthesized)
// Directly derived from the machine-checked inductive invariants proved in:
//   - tests/formal_pilot/smt/prove_pilot1_rename.py
//   - tests/formal_pilot/smt/prove_pilot2_lsu.py
//   - tests/formal_pilot/sby/*.sby
`default_nettype none

// -----------------------------------------------------------------------------
// SVA Monitor 1: Rename + FreeList + RAT Bijection, Disjointness & Recovery
// -----------------------------------------------------------------------------
module sva_formal_pilot_ren
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N   = DECODE_WIDTH,
  parameter int C   = COMMIT_WIDTH,
  parameter int NUM = PRF_NUM,
  parameter int ENTRIES = RAT_NUM,
  parameter int PW  = $clog2(NUM)
) (
  input logic                      clk,
  input logic                      rst_n,
  input logic [PW-1:0]             fl_head_q,
  input logic [PW-1:0]             fl_hcmt_q,
  input logic [PW-1:0]             fl_tail_q,
  input logic [PW-1:0]             fl_free_cnt_q,
  input logic [N:1]                fl_free_ge_q,
  input logic                      fl_win_dirty_q,
  input logic [ENTRIES-1:0][PW-1:0] rat_spec_q,
  input logic [ENTRIES-1:0][PW-1:0] rat_arch_q,
  input logic                      flush,
  input logic                      mispred,
  input logic                      ckpt_hit,
  input logic [ENTRIES*PW-1:0]     ckpt_rat,
  input logic [PW-1:0]             ckpt_head
);

  logic [PW-1:0] free_ref, inf_ref, cap_ref;
  assign free_ref = fl_tail_q - fl_head_q;
  assign inf_ref  = fl_head_q - fl_hcmt_q;
  assign cap_ref  = fl_tail_q - fl_hcmt_q;

  // P1_T1: FreeList cardinality conservation (free + in_flight == tail - head_commit)
  a_fp_ren_fl_cnt_exact: assert property (@(posedge clk) disable iff (!rst_n)
    fl_free_cnt_q == free_ref)
    else $error("[SVA_FP_REN] free_count_q=%0d != tail-head=%0d", fl_free_cnt_q, free_ref);

  a_fp_ren_fl_sum: assert property (@(posedge clk) disable iff (!rst_n)
    (free_ref + inf_ref) == cap_ref)
    else $error("[SVA_FP_REN] free+inf != cap");

  // P1_T2: x0 -> p0 invariance
  a_fp_ren_x0_arch: assert property (@(posedge clk) disable iff (!rst_n)
    rat_arch_q[0] == '0)
    else $error("[SVA_FP_REN] arch_RAT[0]=%0d != 0", rat_arch_q[0]);

  a_fp_ren_x0_spec: assert property (@(posedge clk) disable iff (!rst_n)
    rat_spec_q[0] == '0)
    else $error("[SVA_FP_REN] spec_RAT[0]=%0d != 0", rat_spec_q[0]);

  // P1_T2: FreeList threshold bitmap exactness
  for (genvar k = 1; k <= N; k++) begin : g_ge
    a_fp_ren_ge: assert property (@(posedge clk) disable iff (!rst_n)
      fl_free_ge_q[k] == (free_ref >= PW'(k)))
      else $error("[SVA_FP_REN] free_ge_q[%0d] mismatch", k);
  end

  // P1_T3: Exact Trap Recovery (flush |=> spec_RAT == arch_RAT && fl_head == fl_head_commit)
  a_fp_ren_trap_rat: assert property (@(posedge clk) disable iff (!rst_n)
    flush |=> (rat_spec_q == rat_arch_q))
    else $error("[SVA_FP_REN] post-flush spec_RAT != arch_RAT");

  a_fp_ren_trap_fl: assert property (@(posedge clk) disable iff (!rst_n)
    flush |=> (fl_head_q == fl_hcmt_q))
    else $error("[SVA_FP_REN] post-flush fl_head_q != fl_hcmt_q");

  // P1_T4: Exact Checkpoint Restore (mispred && ckpt_hit && !flush |=> spec_RAT == $past(ckpt_rat) && fl_head == $past(ckpt_head))
  a_fp_ren_ckpt_rat: assert property (@(posedge clk) disable iff (!rst_n)
    (!flush && mispred && ckpt_hit) |=> (rat_spec_q == $past(ckpt_rat)))
    else $error("[SVA_FP_REN] post-mispred ckpt_hit spec_RAT != ckpt_rat");

  a_fp_ren_ckpt_fl: assert property (@(posedge clk) disable iff (!rst_n)
    (!flush && mispred && ckpt_hit) |=> (fl_head_q == $past(ckpt_head)))
    else $error("[SVA_FP_REN] post-mispred ckpt_hit fl_head_q != ckpt_head");

  // P1_T4: Arch-walk restore start (!flush && mispred && !ckpt_hit |=> spec_RAT == arch_RAT && fl_head == fl_hcmt)
  a_fp_ren_walk_start: assert property (@(posedge clk) disable iff (!rst_n)
    (!flush && mispred && !ckpt_hit) |=> ((rat_spec_q == rat_arch_q) && (fl_head_q == fl_hcmt_q)))
    else $error("[SVA_FP_REN] post-mispred !ckpt_hit failed to restore arch baseline");

endmodule

// -----------------------------------------------------------------------------
// SVA Monitor 2: LSU CAM + Micro-WCB + LR/SC + W7-B2 Protocol Invariants
// -----------------------------------------------------------------------------
module sva_formal_pilot_lsu
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input logic                  clk,
  input logic                  rst_n,
  // CAM outputs & window
  input logic                  cam_en,
  input logic                  cam_spec_ok,
  input logic                  cam_cand_v,
  input logic [SQW-1:0]        cam_cand,
  input logic                  cam_unk,
  input logic [SQW-1:0]        stq_head,
  input logic                  stq_head_flag,
  input logic [CNTW-1:0]       stq_count,
  input logic [SQW-1:0]        ld_snap_idx,
  input logic                  ld_snap_flag,
  input logic [SQ-1:0]         stq_alive_w,
  // WCB state
  input logic [NWCB-1:0]       wcb_valid,
  input logic [LINEW-1:0]      wcb_line [NWCB],
  // LR/SC signals
  input logic                  rsv_valid_q,
  input logic                  rsv_spec_q,
  input logic                  rb_exception,
  input logic                  rb_flush,
  input logic                  pf_any,
  // W7-B2 signals
  input logic [SQ-1:0]         ev_sta_w,
  input logic [SQ-1:0]         ev_ret
);

  logic [CNTW-1:0] older_n;
  assign older_n = older_cnt(ld_snap_flag, ld_snap_idx, stq_head_flag, stq_head, stq_count);

  // P2_T1: No younger or squashed store forwarding in lp_cam
  a_fp_lsu_cam_no_younger: assert property (@(posedge clk) disable iff (!rst_n)
    (cam_en && cam_cand_v) |-> (({1'b0, (cam_cand - stq_head)} < older_n) && stq_alive_w[cam_cand]))
    else $error("[SVA_FP_LSU] CAM returned younger/dead store cand=%0d head=%0d older_n=%0d",
                cam_cand, stq_head, older_n);

  // P2_T1: !spec_ok NEVER outputs unk=1 (must block via cand_v=1 on youngest unknown store)
  a_fp_lsu_cam_nospec: assert property (@(posedge clk) disable iff (!rst_n)
    (cam_en && !cam_spec_ok) |-> !cam_unk)
    else $error("[SVA_FP_LSU] CAM asserted unk=1 while spec_ok=0");

  // P2_T5: Micro-WCB NO_DUP_LINE invariant
  for (genvar i = 0; i < NWCB; i++) begin : g_wcb_i
    for (genvar j = i + 1; j < NWCB; j++) begin : g_wcb_j
      a_fp_lsu_wcb_nodup: assert property (@(posedge clk) disable iff (!rst_n)
        !(wcb_valid[i] && wcb_valid[j] && (wcb_line[i] == wcb_line[j])))
        else $error("[SVA_FP_LSU] WCB duplicate PA line %0h in slots %0d and %0d", wcb_line[i], i, j);
    end
  end

  // P2_T3 (V-4 / D23): Exception or interrupt unconditionally clears LR/SC reservation!
  a_fp_lsu_lrsc_exc: assert property (@(posedge clk) disable iff (!rst_n)
    rb_exception |=> !rsv_valid_q)
    else $error("[SVA_FP_LSU] LR/SC reservation survived exception/interrupt!");

  a_fp_lsu_lrsc_pf: assert property (@(posedge clk) disable iff (!rst_n)
    pf_any |=> !rsv_valid_q)
    else $error("[SVA_FP_LSU] LR/SC reservation survived page fault!");

  a_fp_lsu_lrsc_hygiene: assert property (@(posedge clk) disable iff (!rst_n)
    rsv_valid_q || !rsv_spec_q)
    else $error("[SVA_FP_LSU] LR/SC spec_q=1 while valid_q=0");

  // P2_T4: W7-B2 structural mutual exclusion (ev_sta_w & ev_ret) == 0
  a_fp_lsu_w7b2_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    (ev_sta_w & ev_ret) == '0)
    else $error("[SVA_FP_LSU] W7-B2 violated: ev_sta_w & ev_ret = %h", ev_sta_w & ev_ret);

endmodule
`default_nettype wire
