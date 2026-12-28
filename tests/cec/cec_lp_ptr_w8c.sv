// Formal CEC miter for Wave 8 W8-C rtl/backend/lsu/lp_ptr.sv (C3c + C3e):
// Instantiates ACTUAL production lp_ptr (EVERT_DFF=1 frees all pointer/mask FFs!) under the exact SVA-proved
// structural invariants head_ge_q == (64'(-1) << head_w) and head_oh_q == (64'd1 << head_w), and proves:
//   1. tail_tag_d and stq_free_d (parallel first_ok=0/1 + zero-first_ix hi/lo arithmetic) match pre-W8C bit-for-bit!
//   2. ret_pfx_o + blk_ret_oh matches ev_ret[j] for ALL j in 0..63!
`default_nettype none

module cec_lp_ptr_w8c
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  input  logic [NCM-1:0]      cm_valid,
  input  logic [4:0]          cm_type [NCM],
  input  logic [4:0]          cm_amo_op [NCM],
  input  logic [SQW-1:0]      cm_stq_idx [NCM],
  input  logic [SQ-1:0]       wbd_vec,
  input  logic [NDIS_ST-1:0]  al_req,
  input  logic [ROBW-1:0]     sq_rob_idx [SQ],
  input  logic [SQ-1:0]       sq_rob_flag,
  input  logic [SQ-1:0]       done_q_vec,
  input  logic [NRET-1:0]     wcb_enq_pop,
  output logic                trigger
);
  (* keep *) logic assume_ok;

  logic [SQ-1:0]        d_cm_go, d_al_v, d_ev_ret, d_head_ge_q, d_head_oh_q;
  logic [SQ*NDIS_ST-1:0] d_al_slot;
  logic [NRET-1:0]      d_ret_pfx;
  logic [SQW-1:0]       d_head_w;
  logic                 d_head_flag_w;
  logic [CNTW-1:0]      d_tail_tag_w, d_stq_free_w, d_count_w, d_ccount_w;
  logic [SQ-1:0]        d_alive_w, d_win13, d_alive_post, d_alive_flushed, d_alive_fl;

  lp_ptr u_dut (
    .clk, .rst_n, .flush, .mispred, .dec_rob_idx, .dec_rob_flag,
    .cm_valid, .cm_type, .cm_amo_op, .cm_stq_idx, .wbd_vec, .cm_go(d_cm_go),
    .al_req, .al_v(d_al_v), .al_slot(d_al_slot),
    .sq_rob_idx, .sq_rob_flag, .done_q_vec, .wcb_enq_pop,
    .ev_ret(d_ev_ret), .ret_pfx_o(d_ret_pfx),
    .head_w(d_head_w), .head_ge_q(d_head_ge_q), .head_oh_q(d_head_oh_q),
    .head_flag_w(d_head_flag_w), .tail_tag_w(d_tail_tag_w), .stq_free_w(d_stq_free_w),
    .count_w(d_count_w), .ccount_w(d_ccount_w),
    .alive_w(d_alive_w), .win13(d_win13), .alive_post(d_alive_post),
    .alive_flushed(d_alive_flushed), .alive_fl(d_alive_fl)
  );

  // Structural FF invariants (reset + every cycle in lp_ptr.sv SVA L207/L362-L378):
  //   head_ge_q, head_oh_q, alive_q, alive_q&cmt_q, count<=SQ, ccount<=count, and !(mispred && |(hit_slot & cm_go))
  function automatic logic [SQ-1:0] ring_mask_ref(input logic [SQW-1:0] head, input logic [CNTW-1:0] cnt);
    logic [SQ-1:0] thermo;
    thermo = (cnt >= CNTW'(SQ)) ? '1 : ~('1 << cnt[SQW-1:0]);
    return SQ'(rotl64(64'(thermo), head));
  endfunction

  assign assume_ok = (d_head_ge_q == SQ'(64'(-1) << d_head_w)) &&
                     (d_head_oh_q == SQ'(64'd1   << d_head_w)) &&
                     (d_count_w   <= CNTW'(SQ)) &&
                     (d_ccount_w  <= d_count_w) &&
                     (u_dut.alive_q == ring_mask_ref(d_head_w, d_count_w)) &&
                     ((u_dut.alive_q & u_dut.cmt_q) == ring_mask_ref(d_head_w, d_ccount_w)) &&
                     !(mispred && (|(u_dut.hit_slot & d_cm_go)));

  // Pre-W8C/W10 golden reference formulas on the EXACT same internal FF & input values
  // (independently scans unmasked hit_slot & ~cmt_q with sequential priority scan + ref_hit_lt_cnt + ref_hit_lt_cmt!)
  logic [SQ-1:0]   ref_uncmt, ref_hi, ref_lo;
  logic            ref_any_hi, ref_any_lo, ref_any_hit;
  logic [SQW-1:0]  ref_hi_ix, ref_lo_ix, ref_first_ix;
  logic [CNTW-1:0] ref_ccount_d, ref_keep_tag, ref_free_if_cmt, ref_free_flush;
  logic [CNTW-1:0] ref_tail_hit, ref_free_hit, ref_tail_exc, ref_free_exc;
  logic [CNTW-1:0] ref_tail_d, ref_free_d;
  logic            ref_cmt_gt_cnt, ref_hit_lt_cnt, ref_hit_lt_cmt, ref_use_hit_m;
  logic [SQ-1:0]   ref_ev_ret;
  logic            mismatch;

  always_comb begin
    ref_uncmt  = u_dut.hit_slot & ~u_dut.cmt_q;
    ref_hi     = ref_uncmt & d_head_ge_q;
    ref_lo     = ref_uncmt & ~d_head_ge_q;
    ref_any_hi = 1'b0;
    ref_hi_ix  = '0;
    for (int s = SQ - 1; s >= 0; s--) begin
      if (ref_hi[s]) begin
        ref_any_hi = 1'b1;
        ref_hi_ix  = SQW'(s);
      end
    end
    ref_any_lo = 1'b0;
    ref_lo_ix  = '0;
    for (int s = SQ - 1; s >= 0; s--) begin
      if (ref_lo[s]) begin
        ref_any_lo = 1'b1;
        ref_lo_ix  = SQW'(s);
      end
    end
    ref_any_hit     = ref_any_hi || ref_any_lo;
    ref_first_ix    = (ref_any_hi ? ref_hi_ix : ref_lo_ix) - d_head_w;
    ref_ccount_d    = u_dut.first_ok ? (d_ccount_w + u_dut.n_m_raw) : d_ccount_w;
    ref_cmt_gt_cnt  = (ref_ccount_d > d_count_w);
    ref_keep_tag    = ref_cmt_gt_cnt ? d_tail_tag_w : u_dut.commit_tag_d;
    ref_free_if_cmt = u_dut.first_ok ? u_dut.free_if_cmt_ok : u_dut.free_if_cmt_base;
    ref_free_flush  = ref_cmt_gt_cnt ? u_dut.stq_free_ret : ref_free_if_cmt;

    ref_tail_hit    = u_dut.head_tag_q + CNTW'(ref_first_ix);
    ref_free_hit    = (CNTW'(SQ) + u_dut.n_ret) - CNTW'(ref_first_ix);
    ref_hit_lt_cnt  = (CNTW'(ref_first_ix) < d_count_w);
    ref_hit_lt_cmt  = (CNTW'(ref_first_ix) < ref_ccount_d);
    ref_use_hit_m   = ref_any_hit && ref_hit_lt_cnt && (!flush || ref_hit_lt_cmt);

    ref_tail_exc    = (mispred && ref_use_hit_m) ? ref_tail_hit   :
                      flush                      ? ref_keep_tag   :
                                                   d_tail_tag_w;
    ref_free_exc    = (mispred && ref_use_hit_m) ? ref_free_hit   :
                      flush                      ? ref_free_flush :
                                                   u_dut.stq_free_ret;
    ref_tail_d      = (flush || mispred) ? ref_tail_exc : u_dut.tail_tag_al;
    ref_free_d      = (flush || mispred) ? ref_free_exc : u_dut.stq_free_norm;

    for (int j = 0; j < SQ; j++) begin
      logic [SQW-1:0]  rk;
      logic [NRET-1:0] oh;
      rk = SQW'(j) - d_head_w;
      for (int k = 0; k < NRET; k++) oh[k] = (rk == SQW'(k));
      ref_ev_ret[j] = |(oh & d_ret_pfx);
    end

    mismatch = (u_dut.tail_tag_d != ref_tail_d) ||
               (u_dut.stq_free_d != ref_free_d) ||
               (d_ev_ret         != ref_ev_ret);
  end

  assign trigger = assume_ok && mismatch;
endmodule

`default_nettype wire
