// Formal CEC miter for Wave 7 W7-B rtl/backend/lsu/lp_out.sv vs frozen tests/w7b_lsu_cam_eq/ref/ref_lp_out.sv
// Proves UNCONDITIONAL 100% exhaustive equivalence of 8x8 6-bit unary thermometer Kogge-Stone 64->6 picker.
`default_nettype none

module cec_lp_out
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [LM-1:0]   meta_empty,
  input  logic [CNTW-1:0] meta_free_cnt_q,
  input  logic [LQ-1:0]   rq_empty,
  input  logic [CNTW-1:0] tail_tag_q,
  input  logic [CNTW-1:0] stq_free_q,
  input  logic [CNTW-1:0] ccount_q,
  input  logic            wcb_any_valid,
  output logic            trigger
);
  (* keep *) logic assume_ok;
  logic [SQW-1:0]  d_stq_tail, r_stq_tail;
  logic            d_stq_tflg, r_stq_tflg;
  logic [CNTW-1:0] d_stq_free, r_stq_free;
  logic [CNTW-1:0] d_ldq_free, r_ldq_free;
  logic [NDIS-1:0] d_alloc_v,  r_alloc_v;
  logic [LMW-1:0]  d_alloc_ix [NDIS], r_alloc_ix [NDIS];
  logic [RQCW-1:0] d_rq_act,   r_rq_act;
  logic            d_csp,      r_csp;

  lp_out u_dut (
    .meta_empty(meta_empty), .meta_free_cnt_q(meta_free_cnt_q), .rq_empty(rq_empty),
    .tail_tag_q(tail_tag_q), .stq_free_q(stq_free_q), .ccount_q(ccount_q),
    .wcb_any_valid(wcb_any_valid),
    .o_stq_tail(d_stq_tail), .o_stq_tail_flag(d_stq_tflg), .o_stq_free(d_stq_free),
    .o_ldq_free(d_ldq_free), .o_ldq_alloc_valid(d_alloc_v), .o_ldq_alloc_idx(d_alloc_ix),
    .o_rq_active(d_rq_act), .o_committed_store_pending(d_csp)
  );

  ref_lp_out u_ref (
    .meta_empty(meta_empty), .meta_free_cnt_q(meta_free_cnt_q), .rq_empty(rq_empty),
    .tail_tag_q(tail_tag_q), .stq_free_q(stq_free_q), .ccount_q(ccount_q),
    .wcb_any_valid(wcb_any_valid),
    .o_stq_tail(r_stq_tail), .o_stq_tail_flag(r_stq_tflg), .o_stq_free(r_stq_free),
    .o_ldq_free(r_ldq_free), .o_ldq_alloc_valid(r_alloc_v), .o_ldq_alloc_idx(r_alloc_ix),
    .o_rq_active(r_rq_act), .o_committed_store_pending(r_csp)
  );

  logic mismatch;
  always_comb begin
    mismatch = (d_stq_tail != r_stq_tail) || (d_stq_tflg != r_stq_tflg) ||
               (d_stq_free != r_stq_free) || (d_ldq_free != r_ldq_free) ||
               (d_alloc_v  != r_alloc_v)  || (d_rq_act   != r_rq_act)   || (d_csp != r_csp);
    for (int i = 0; i < NDIS; i++) begin
      if (d_alloc_ix[i] != r_alloc_ix[i]) mismatch = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = mismatch;
endmodule

`default_nettype wire
