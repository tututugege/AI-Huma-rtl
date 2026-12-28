// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (replay registers: comb_tlb_out_p consume, comb_flush_p clear, comb_che
`default_nettype none

// Replay registers of the staged LSU: RP[r] holds a load that re-enters L1 (consumed when a slot is free, cleared
// when its
// entry died, filled from the RDY vector by a find-first rotated by a round-robin pointer; this includes entries
// woken in
// the same cycle), and the STA replay register (round-robin over the stores with a pending DTLB retry).
module lp_rp
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic                flush,
  input  logic                mispred,
  input  logic [LQ-1:0]       rdy9,
  input  logic [NRP-1:0]      rp_kill,
  input  logic [NRP-1:0]      rp_cons,
  input  logic                srp_cons,
  input  logic [SQ-1:0]       trp_v,
  input  logic [SQ-1:0]       alive_w,
  input  logic [SQ-1:0]       alive_fl,
  input  lp_ldq_t             ldq_q [LQ],
  input  logic [40:0]         sq_va41 [SQ],
  input  lp_stq_nc_t          sq_nc,
  output logic [NRP-1:0]      rp_v_q,
  output logic [LQW-1:0]      rp_ldq_q [NRP],
  output lp_rp_ent_t          rp_f_q [NRP],
  // Wave 9 T4: pure-FF pre-registered replay ranks (cuts 19-level rp_f[pa_v] rank chain in lp_l1)
  output logic [NRP-1:0]      rp_need_q,
  output logic [2:0]          rp_s_rank_q  [NRP],
  output logic [2:0]          rp_p_rank_q  [NRP],
  output logic [2:0]          rp_np_rank_q [NRP],
  output logic [NRP-1:0]      rp_s_rank_oh_q [NRP],
  output logic [NRP-1:0]      rp_p_rank_oh_q [NRP],
  output logic [LQ-1:0]       rp_pick,
  output logic                srp_v_q,
  output logic [SQW-1:0]      srp_stq_q,
  output logic [XLEN_BITS-1:0] srp_vaddr_q,
  output logic [SQ-1:0]       srp_take
);

  // Inclusive prefix-OR on bits [0..LQ-2] shifted left by 1 -> exact (>= picked+1) mask for ReplayQueue[LQ]
  function automatic logic [LQ-1:0] prefix_or_ge_lq(input logic [LQ-2:0] vec_lo, input logic top_bit);
    logic [LQ-2:0] p;
    p = vec_lo;
    for (int sh = 1; sh < LQ - 1; sh = sh * 2) p = p | (p << sh);
    return top_bit ? {LQ{1'b1}} : {p, 1'b0};
  endfunction

  // 6-level Kogge-Stone inclusive prefix-OR on bits [0..62] shifted left by 1 -> exact (>= picked+1) mask for STQ[64]
  function automatic logic [63:0] prefix_or_ge(input logic [62:0] vec_lo, input logic top_bit);
    logic [62:0] p;
    p = vec_lo;
    p = p | (p << 1);
    p = p | (p << 2);
    p = p | (p << 4);
    p = p | (p << 8);
    p = p | (p << 16);
    p = p | (p << 32);
    return top_bit ? 64'hFFFF_FFFF_FFFF_FFFF : {p, 1'b0};
  endfunction

  logic [LQ-1:0]   rp_ge_q, rp_ge_d, rp_last_oh;
  logic [NRP-1:0]  rp_v_c, rp_take;
  logic            rp_any_take;
  logic [LQ-1:0]   rdy_hi, rdy_lo, hi_oh [NRP], lo_oh [NRP], rp_oh_unrot [NRP], rp_selo [NRP];
  logic [LQW-1:0]  hi_ix [NRP], lo_ix [NRP], rp_ix [NRP], rp_new [NRP];
  logic [NRP-1:0]  hi_v, lo_v, rp_pv;
  logic [2:0]      hi_cnt;
  lp_rp_ent_t      ldq_rp_v [LQ], rp_cand_f [NRP], rp_new_f [NRP];

  // Parallel hi/lo split on registered rp_ge_q (eliminates both 64-bit rotr64 and rotl64 barrel shifters)
  assign rdy_hi = rdy9 & rp_ge_q;
  assign rdy_lo = rdy9 & ~rp_ge_q;
  lp_pickn #(.N(LQ), .K(NRP)) u_rp_hi (.vec(rdy_hi), .onehot(hi_oh), .idx(hi_ix), .v(hi_v));
  lp_pickn #(.N(LQ), .K(NRP)) u_rp_lo (.vec(rdy_lo), .onehot(lo_oh), .idx(lo_ix), .v(lo_v));

  always_comb begin
    hi_cnt = '0;
    for (int j = 0; j < NRP; j++) hi_cnt = hi_cnt + 3'(hi_v[j]);
    for (int j = 0; j < NRP; j++) begin
      logic [1:0] lo_k;
      lo_k = 2'(3'(j) - hi_cnt);
      if (hi_v[j]) begin
        rp_pv[j]       = 1'b1;
        rp_ix[j]       = hi_ix[j];
        rp_oh_unrot[j] = hi_oh[j];
      end else begin
        rp_pv[j]       = lo_v[lo_k];
        rp_ix[j]       = lo_ix[lo_k];
        rp_oh_unrot[j] = lo_oh[lo_k];
      end
    end
  end

  // Select each candidate's immutable payload directly via one-hot mux (in parallel with nfb[r], no 64:1 binary mux!)
  always_comb begin
    for (int e = 0; e < LQ; e++) begin
      ldq_rp_v[e].vaddr     = ldq_q[e].vaddr;
      ldq_rp_v[e].func3     = ldq_q[e].func3;
      ldq_rp_v[e].snap_idx  = ldq_q[e].snap_idx;
      ldq_rp_v[e].snap_flag = ldq_q[e].snap_flag;
      ldq_rp_v[e].pa_v      = ldq_q[e].pa_v;
      ldq_rp_v[e].paddr     = ldq_q[e].paddr;
      ldq_rp_v[e].mmio      = ldq_q[e].mmio;
      ldq_rp_v[e].lrsc      = ldq_q[e].lrsc;
      ldq_rp_v[e].epoch     = ldq_q[e].epoch;
      ldq_rp_v[e].ss_v      = ldq_q[e].ss_v;
      ldq_rp_v[e].ssid      = ldq_q[e].ssid;
      ldq_rp_v[e].dest_preg  = ldq_q[e].dest_preg;
      ldq_rp_v[e].rob_idx    = ldq_q[e].rob_idx;
      ldq_rp_v[e].rob_flag      = ldq_q[e].rob_flag;
      ldq_rp_v[e].no_l1_spec    = ldq_q[e].no_l1_spec;
      ldq_rp_v[e].utag_replayed = ldq_q[e].utag_replayed;
      ldq_rp_v[e].mdp           = ldq_q[e].mdp;
      ldq_rp_v[e].rawq_v     = ldq_q[e].rawq_v;
      ldq_rp_v[e].rawq_idx   = ldq_q[e].rawq_idx;
    end
  end
  for (genvar j = 0; j < NRP; j++) begin : g_rpf
    ttg_onehot_mux #(.N(LQ), .W($bits(lp_rp_ent_t))) u_mux (
      .sel(rp_oh_unrot[j]), .data(ldq_rp_v), .out(rp_cand_f[j])
    );
  end

  // W10C: compute replay-register fill purely from registered rdy9 and rp_v_hold (outside flush/mispred cycles
  // empty8/rp_kill are identically 0); gate rp_take / rp_pick / rp_ge_d by scalar (!flush && !mispred) at the D-pin.
  logic [NRP-1:0] rp_v_hold, rp_take_raw;
  logic [LQ-1:0]  rp_pick_raw, rp_ge_new;
  logic           rp_en, rp_any_take_raw;
  logic [2:0]     nfb [NRP];  // free registers before r
  always_comb begin
    rp_en       = !flush && !mispred;
    rp_pick_raw = '0;
    rp_last_oh  = '0;
    for (int r = 0; r < NRP; r++) begin
      rp_v_hold[r] = rp_v_q[r] && !rp_cons[r];
      rp_v_c[r]    = rp_v_hold[r] && !rp_kill[r];
      nfb[r] = '0;
      for (int k = 0; k < r; k++) nfb[r] = nfb[r] + 3'(!rp_v_hold[k]);
      rp_take_raw[r] = 1'b0;
      rp_new[r]      = '0;
      rp_new_f[r]    = '0;
      rp_selo[r]     = '0;
      for (int j = 0; j < NRP; j++) begin
        if (nfb[r] == 3'(j)) begin
          rp_take_raw[r] = !rp_v_hold[r] && rp_pv[j];
          rp_new[r]      = rp_ix[j];
          rp_new_f[r]    = rp_cand_f[j];
          rp_selo[r]     = rp_oh_unrot[j];
        end
      end
      rp_take[r] = rp_en && rp_take_raw[r];
    end
    for (int r = 0; r < NRP; r++) begin
      if (rp_take_raw[r]) begin
        rp_pick_raw = rp_pick_raw | rp_selo[r];
        rp_last_oh  = rp_selo[r];
      end
    end
    rp_any_take_raw = |rp_take_raw;
    rp_any_take     = rp_en && rp_any_take_raw;
    rp_pick         = rp_en ? rp_pick_raw : '0;
    rp_ge_new       = prefix_or_ge_lq(rp_last_oh[LQ-2:0], rp_last_oh[LQ-1]);
    rp_ge_d         = rp_any_take ? rp_ge_new : rp_ge_q;
  end

  // Wave 9 T4: pre-compute next-cycle pure-FF replay ranks from rp_v_d and rp_need_d
  logic [NRP-1:0] rp_v_d, rp_need_d;
  logic [2:0]     rp_s_rank_d  [NRP];
  logic [2:0]     rp_p_rank_d  [NRP];
  logic [2:0]     rp_np_rank_d [NRP];
  logic [NRP-1:0] rp_s_rank_oh_d [NRP];
  logic [NRP-1:0] rp_p_rank_oh_d [NRP];
  always_comb begin
    logic [2:0] sr, npr, pr;
    rp_v_d = rp_v_c | rp_take;
    sr     = 3'd0;
    npr    = 3'd0;
    pr     = 3'd0;
    for (int r = 0; r < NRP; r++) begin
      logic pa_v_nx;
      pa_v_nx        = rp_take[r] ? rp_new_f[r].pa_v : rp_f_q[r].pa_v;
      rp_need_d[r]   = rp_v_d[r] && !pa_v_nx;
      rp_s_rank_d[r] = sr;
      rp_p_rank_d[r] = pr;
      rp_np_rank_d[r]= npr;
      rp_s_rank_oh_d[r] = (NRP'(1) << sr[1:0]);
      rp_p_rank_oh_d[r] = rp_need_d[r] ? (NRP'(1) << pr[1:0]) : '0;
      if (rp_v_d[r]) begin
        sr = sr + 3'd1;
        if (rp_need_d[r]) pr  = pr  + 3'd1;
        else              npr = npr + 3'd1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rp_v_q    <= '0;
      rp_ge_q   <= '1;
      rp_need_q <= '0;
      for (int r = 0; r < NRP; r++) begin
        rp_s_rank_q[r]    <= '0;
        rp_p_rank_q[r]    <= '0;
        rp_np_rank_q[r]   <= '0;
        rp_s_rank_oh_q[r] <= '0;
        rp_p_rank_oh_q[r] <= '0;
      end
    end else begin
      rp_v_q    <= rp_v_d;
      rp_ge_q   <= rp_ge_d;
      rp_need_q <= rp_need_d;
      for (int r = 0; r < NRP; r++) begin
        rp_s_rank_q[r]    <= rp_s_rank_d[r];
        rp_p_rank_q[r]    <= rp_p_rank_d[r];
        rp_np_rank_q[r]   <= rp_np_rank_d[r];
        rp_s_rank_oh_q[r] <= rp_s_rank_oh_d[r];
        rp_p_rank_oh_q[r] <= rp_p_rank_oh_d[r];
      end
    end
    for (int r = 0; r < NRP; r++) begin
      if (rp_take[r]) begin
        rp_ldq_q[r] <= rp_new[r];
        rp_f_q[r]   <= rp_new_f[r];
      end
    end
  end

  // STA replay register: store with a pending DTLB retry, taken when free (outside flush/mispred cycles so trp_vec
  // uses registered alive_w instead of alive_post). Rotates via prefix_or_ge (no 64-bit barrel shifter).
  logic [SQ-1:0]  trp_vec, trp_hi, trp_oh_hi, trp_oh_lo, trp_oh, trp_ge_q, trp_ge_d, trp_hi_ge, trp_lo_ge;
  logic [SQW-1:0]       trp_ix, srp_new;
  logic [40:0]          trp_va41;
  logic [XLEN_BITS-1:0] trp_vaddr;
  logic                 trp_any, trp_any_hi, trp_any_lo, srp_v_c, srp_v_nofl, srp_take_any;
  always_comb begin
    srp_v_c      = srp_v_q && !srp_cons && alive_fl[srp_stq_q];
    // Wave 9 T5b: under !flush && !mispred, alive_fl === alive_w (pure FF); severs cmt_mask -> trp_ge_q!
    srp_v_nofl   = srp_v_q && !srp_cons && alive_w[srp_stq_q];
    trp_vec      = trp_v & alive_w;
    trp_hi       = trp_vec & trp_ge_q;
    trp_any      = trp_any_hi || trp_any_lo;
    trp_oh       = trp_any_hi ? trp_oh_hi : trp_oh_lo;
    srp_new      = trp_ix;
    srp_take_any = !flush && !mispred && !srp_v_nofl && trp_any;
    trp_hi_ge    = SQ'(prefix_or_ge(63'(trp_hi[SQ-2:0]), trp_oh_hi[SQ-1]));
    trp_lo_ge    = SQ'(prefix_or_ge(63'(trp_vec[SQ-2:0]), trp_oh_lo[SQ-1]));
    trp_ge_d     = srp_take_any ? (trp_any_hi ? trp_hi_ge : trp_lo_ge) : trp_ge_q;
    trp_vaddr    = stq_unpack_va(trp_va41, trp_ix, sq_nc);
  end
  ttg_first_set #(.N(SQ)) u_trp_hi (.req(trp_hi),  .onehot(trp_oh_hi), .any(trp_any_hi));
  ttg_first_set #(.N(SQ)) u_trp_lo (.req(trp_vec), .onehot(trp_oh_lo), .any(trp_any_lo));
  ttg_onehot_to_idx #(.N(SQ)) u_trpi (.onehot(trp_oh), .idx(trp_ix));
  ttg_onehot_mux #(.N(SQ), .W(41)) u_trp_va (.sel(trp_oh), .data(sq_va41), .out(trp_va41));
  assign srp_take = srp_take_any ? trp_oh : '0;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      srp_v_q   <= 1'b0;
      trp_ge_q  <= '1;
    end else begin
      srp_v_q   <= srp_v_c || srp_take_any;
      trp_ge_q  <= trp_ge_d;
    end
    if (srp_take_any) begin
      srp_stq_q   <= srp_new;
      srp_vaddr_q <= trp_vaddr;
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    (!flush && !mispred) |-> (alive_fl == alive_w))
    else $error("[lp_rp] T5b invariant violated: alive_fl != alive_w under !flush && !mispred");
  logic [NRP-1:0] sva_exp_need;
  logic [2:0]     sva_exp_sr  [NRP];
  logic [2:0]     sva_exp_pr  [NRP];
  logic [2:0]     sva_exp_npr [NRP];
  always_comb begin
    logic [2:0] sr_c, pr_c, npr_c;
    sr_c  = 3'd0;
    pr_c  = 3'd0;
    npr_c = 3'd0;
    for (int r = 0; r < NRP; r++) begin
      sva_exp_need[r] = rp_v_q[r] && !rp_f_q[r].pa_v;
      sva_exp_sr[r]   = sr_c;
      sva_exp_pr[r]   = pr_c;
      sva_exp_npr[r]  = npr_c;
      if (rp_v_q[r]) begin
        sr_c = sr_c + 3'd1;
        if (sva_exp_need[r]) pr_c  = pr_c  + 3'd1;
        else                 npr_c = npr_c + 3'd1;
      end
    end
  end
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int r = 0; r < NRP; r++) begin
        assert (rp_need_q[r] == sva_exp_need[r]) else $error("[lp_rp] T4 rp_need_q[%0d] mismatch", r);
        assert (rp_s_rank_q[r] == sva_exp_sr[r]) else $error("[lp_rp] T4 rp_s_rank_q[%0d] mismatch", r);
        assert (rp_p_rank_q[r] == sva_exp_pr[r]) else $error("[lp_rp] T4 rp_p_rank_q[%0d] mismatch", r);
        assert (rp_np_rank_q[r] == sva_exp_npr[r]) else $error("[lp_rp] T4 rp_np_rank_q[%0d] mismatch", r);
      end
    end
  end
`endif

endmodule

`default_nettype wire
