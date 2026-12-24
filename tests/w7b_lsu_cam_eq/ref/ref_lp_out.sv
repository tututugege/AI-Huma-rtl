// Ref: back-end/Lsu/LsuPipeOutputs.cpp  RealLsu::cal / lsu2dis / lsu2rob (free ldmeta, RQ active, STQ tail/free)
`default_nettype none

// Views of the LSU queues for dispatch (free ldmeta[64] slots, STQ tail / free count), ISU (RQ[24] active count),
// and the ROB (committed store pending).
// OPT-D1c: o_ldq_free, o_stq_tail, o_stq_tail_flag, o_stq_free are 0-level registered FFs from lp_ldmeta/lp_ptr;
// lp_pickn is pruned from 64->8 to 64->6 (NDIS_LD=6 active load dispatch ports).
module ref_lp_out
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic [LM-1:0]       meta_empty,
  input  logic [CNTW-1:0]     meta_free_cnt_q,
  input  logic [LQ-1:0]       rq_empty,
  input  logic [CNTW-1:0]     tail_tag_q,
  input  logic [CNTW-1:0]     stq_free_q,
  input  logic [CNTW-1:0]     ccount_q,
  input  logic                wcb_any_valid,
  output logic [SQW-1:0]      o_stq_tail,
  output logic                o_stq_tail_flag,
  output logic [CNTW-1:0]     o_stq_free,
  output logic [CNTW-1:0]     o_ldq_free,
  output logic [NDIS-1:0]     o_ldq_alloc_valid,
  output logic [LMW-1:0]      o_ldq_alloc_idx [NDIS],
  output logic [RQCW-1:0]     o_rq_active,
  output logic                o_committed_store_pending
);

  /* verilator lint_off UNUSEDSIGNAL */  // primitive output not needed here
  logic [LM-1:0]      ld_free_oh [NDIS_LD];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [LMW-1:0]     ld_free_ix [NDIS_LD];
  logic [NDIS_LD-1:0] ld_free_v;
  lp_pickn #(.N(LM), .K(NDIS_LD)) u_alloc (.vec(meta_empty), .onehot(ld_free_oh), .idx(ld_free_ix), .v(ld_free_v));
  // Active ReplayQueue[24] occupancy for IQ_MEM load admission credit flow
  ttg_popcount #(.N(LQ), .CW(RQCW)) u_rqact (.bits(~rq_empty), .count(o_rq_active));

  assign o_ldq_free      = meta_free_cnt_q;
  assign o_stq_tail      = tail_tag_q[SQW-1:0];
  assign o_stq_tail_flag = tail_tag_q[SQW];
  assign o_stq_free      = stq_free_q;
  assign o_committed_store_pending = (ccount_q != '0) || wcb_any_valid;

  always_comb begin
    o_ldq_alloc_valid = '0;
    for (int i = 0; i < NDIS; i++) o_ldq_alloc_idx[i] = '0;
    for (int i = 0; i < NDIS_LD; i++) begin
      o_ldq_alloc_valid[i] = ld_free_v[i];
      o_ldq_alloc_idx[i]   = ld_free_ix[i];
    end
  end

endmodule

`default_nettype wire
