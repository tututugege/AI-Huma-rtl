// Ref: back-end/Lsu/LsuPipeOutputs.cpp  RealLsu::cal / lsu2dis / lsu2rob (free ldmeta, RQ active, STQ tail/free)
`default_nettype none

// Views of the LSU queues for dispatch (free ldmeta[64] slots, STQ tail / free count), ISU (RQ[24] active count),
// and the ROB (committed store pending).
module ref_lp_out
  import ttg_cfg_pkg::*;
  import ref_lp_pkg::*;
(
  input  logic [LM-1:0]       meta_empty,
  input  logic [LQ-1:0]       rq_empty,
  input  logic [SQW-1:0]      head_q,
  input  logic                head_flag_q,
  input  logic [CNTW-1:0]     count_q,
  input  logic [CNTW-1:0]     ccount_q,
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
  logic [LM-1:0] ld_free_oh [NDIS];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [LMW-1:0] ld_free_ix [NDIS];
  logic [NDIS-1:0] ld_free_v;
  logic [$clog2(NDIS+1)-1:0] ld_free_cnt;
  lp_pickn #(.N(LM), .K(NDIS)) u_alloc (.vec(meta_empty), .onehot(ld_free_oh), .idx(ld_free_ix), .v(ld_free_v));
  // Dispatch only checks ld_rank[0..NDIS-1] < o_ldq_free: NDIS-bit popcount of ld_free_v replaces 64-bit popcount
  ttg_popcount #(.N(NDIS), .CW($clog2(NDIS+1))) u_cnt (.bits(ld_free_v), .count(ld_free_cnt));
  // Active ReplayQueue[24] occupancy for IQ_MEM load admission credit flow
  ttg_popcount #(.N(LQ), .CW(RQCW)) u_rqact (.bits(~rq_empty), .count(o_rq_active));

  assign o_ldq_alloc_valid = ld_free_v;
  assign o_ldq_free        = CNTW'(ld_free_cnt);
  always_comb begin
    for (int i = 0; i < NDIS; i++) o_ldq_alloc_idx[i] = ld_free_ix[i];
  end
  logic [CNTW:0] tail_sum;
  assign tail_sum        = (CNTW+1)'(head_q) + (CNTW+1)'(count_q);
  assign o_stq_tail      = head_q + SQW'(count_q);
  assign o_stq_tail_flag = (tail_sum >= (CNTW+1)'(SQ)) ? !head_flag_q : head_flag_q;
  assign o_stq_free      = CNTW'(SQ) - count_q;
  assign o_committed_store_pending = (ccount_q != '0);

endmodule

`default_nettype wire
