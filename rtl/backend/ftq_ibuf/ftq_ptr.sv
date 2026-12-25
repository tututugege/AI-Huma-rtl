// Ref: back-end/FtqIbuf.cpp  Unified FTQ-64 6-pointer ring (train <= comm <= pd <= {ifu, s2} <= bpu)
`default_nettype none

module ftq_ptr import ttg_cfg_pkg::*; import ftq_ibuf_pkg::*; (
  input  logic                         clk,
  input  logic                         rst_n,
  input  logic                         flush,            // delayed ROB flush (Cycle T+1): discard >= comm_ptr
  input  logic                         flush_now,        // ROB flush decision (Cycle T): truncate trapping block
  input  logic                         recover,          // branch mispredict: drop entries younger than recover_idx
  input  logic [FTQ_IDX_WIDTH-1:0]     recover_idx,
  // Frontend S0 / IFU / S2 / PD pointer operations
  input  logic                         s0_wr_en,
  input  logic [1:0]                   s0_drop_tail_n,
  input  logic                         s0_ifu_pop,
  input  logic                         s2_wr_en,
  input  logic                         pd_fire,
  input  logic                         pd_flush,
  input  logic                         pd_empty_blk,
  // ROB commit retire
  input  logic [COMMIT_WIDTH-1:0]      commit_valid,
  input  logic [COMMIT_WIDTH-1:0]      commit_is_last,
  input  logic [FTQ_IDX_WIDTH-1:0]     commit_ftq_idx [COMMIT_WIDTH],
  input  logic [FTQ_OFFSET_WIDTH-1:0]  commit_trap_off,
  // In-place train_ptr drain advance (from ftq_bpu)
  input  logic                         train_adv,
  // Registered pointers
  output logic [FTQ_IDX_WIDTH-1:0]     train_ptr,
  output logic [FTQ_IDX_WIDTH-1:0]     comm_ptr,
  output logic [FTQ_IDX_WIDTH-1:0]     pd_ptr,
  output logic [FTQ_IDX_WIDTH-1:0]     s2_ptr,
  output logic [FTQ_IDX_WIDTH-1:0]     ifu_ptr,
  output logic [FTQ_IDX_WIDTH-1:0]     bpu_ptr,
  output logic [FTQ_IDX_WIDTH-1:0]     s0_wr_idx,
  // Wave 7.5 W7.5-C: pure-FF one-hot bpu_ptr for zero-decode S0 write in ftq_pc / ftq_bpu
  output logic [FTQ_SIZE-1:0]          bpu_ptr_oh,
  // Registered frontend flow-control flags & train_ptr lag status
  output logic                         ftq_full,
  output logic                         ifu_empty,
  output logic [1:0]                   ifu_cnt_sat,
  output logic                         s2_empty,
  output logic                         pd_at_s2_m1,
  output logic                         train_active,
  output logic                         train_force_evict
);

  localparam int W = FTQ_IDX_WIDTH;

  logic [W-1:0] train_ptr_q, train_ptr_d;
  logic [W-1:0] comm_ptr_q,  comm_ptr_d;
  logic [W-1:0] pd_ptr_q,    pd_ptr_d;
  logic [W-1:0] s2_ptr_q,    s2_ptr_d;
  logic [W-1:0] ifu_ptr_q,   ifu_ptr_d;
  logic [W-1:0] bpu_ptr_q,   bpu_ptr_d;
  logic [FTQ_SIZE-1:0] bpu_ptr_oh_q, bpu_ptr_oh_d;
  logic [FTQ_SIZE-1:0] empty_blk_q, empty_blk_d;

  logic [W-1:0] total_cnt, ifu_cnt, train_lag, tot_tr_cnt;
  assign total_cnt         = bpu_ptr_q - comm_ptr_q;
  assign ifu_cnt           = bpu_ptr_q - ifu_ptr_q;
  assign train_lag         = comm_ptr_q - train_ptr_q;
  assign tot_tr_cnt        = bpu_ptr_q - train_ptr_q;
  assign ftq_full          = (total_cnt >= W'(FTQ_SIZE - 1)) || (ifu_cnt >= W'(15));
  assign ifu_empty         = (ifu_ptr_q == bpu_ptr_q);
  assign ifu_cnt_sat       = (ifu_cnt >= W'(3)) ? 2'd3 : ifu_cnt[1:0];
  assign s2_empty          = (pd_ptr_q == s2_ptr_q);
  assign pd_at_s2_m1       = (pd_ptr_q == (s2_ptr_q - W'(1)));
  assign train_active      = (train_ptr_q != comm_ptr_q);
  assign train_force_evict = (train_lag > W'(FTQ_TRAIN_LAG)) || (tot_tr_cnt >= W'(FTQ_SIZE - 2));

  assign train_ptr = train_ptr_q;
  assign comm_ptr  = comm_ptr_q;
  assign pd_ptr    = pd_ptr_q;
  assign s2_ptr    = s2_ptr_q;
  assign ifu_ptr    = ifu_ptr_q;
  assign bpu_ptr    = bpu_ptr_q;
  assign bpu_ptr_oh = bpu_ptr_oh_q;

  // Wave 4 W4-1 + Wave 7.5 W7.5-C: pure-FF bpu_ptr offsets, zero-gate wire rotations of bpu_ptr_oh_q,
  // 4-bit one-hot drop_eff_oh, 5-bit one-hot s0_cand_oh, and 5 candidate pd_flush range masks at t=0.
  logic [W-1:0]        bpu_p1, pd_p1;
  logic [W-1:0]        bpu_m     [4];
  logic [W-1:0]        bpu_cand  [5];
  logic [FTQ_SIZE-1:0] oh_bpu_p1;
  logic [FTQ_SIZE-1:0] oh_bpu_m  [4];
  logic [FTQ_SIZE-1:0] oh_bpu_cand [5];
  logic [FTQ_SIZE-1:0] oh_pd, oh_pd_p1;
  logic [FTQ_SIZE-1:0] clr_pd_cand [5];

  assign oh_bpu_p1      = {bpu_ptr_oh_q[FTQ_SIZE-2:0], bpu_ptr_oh_q[FTQ_SIZE-1]};
  assign oh_bpu_m[0]    = bpu_ptr_oh_q;
  assign oh_bpu_m[1]    = {bpu_ptr_oh_q[0],   bpu_ptr_oh_q[FTQ_SIZE-1:1]};
  assign oh_bpu_m[2]    = {bpu_ptr_oh_q[1:0], bpu_ptr_oh_q[FTQ_SIZE-1:2]};
  assign oh_bpu_m[3]    = {bpu_ptr_oh_q[2:0], bpu_ptr_oh_q[FTQ_SIZE-1:3]};
  assign oh_bpu_cand[0] = oh_bpu_p1;
  assign oh_bpu_cand[1] = oh_bpu_m[0];
  assign oh_bpu_cand[2] = oh_bpu_m[1];
  assign oh_bpu_cand[3] = oh_bpu_m[2];
  assign oh_bpu_cand[4] = oh_bpu_m[3];

  always_comb begin
    bpu_p1      = bpu_ptr_q + W'(1);
    pd_p1       = pd_ptr_q  + W'(1);
    bpu_m[0]    = bpu_ptr_q;
    bpu_m[1]    = bpu_ptr_q - W'(1);
    bpu_m[2]    = bpu_ptr_q - W'(2);
    bpu_m[3]    = bpu_ptr_q - W'(3);
    bpu_cand[0] = bpu_p1;
    bpu_cand[1] = bpu_m[0];
    bpu_cand[2] = bpu_m[1];
    bpu_cand[3] = bpu_m[2];
    bpu_cand[4] = bpu_m[3];
    oh_pd       = FTQ_SIZE'(1) << pd_ptr_q;
    oh_pd_p1    = {oh_pd[FTQ_SIZE-2:0], oh_pd[FTQ_SIZE-1]};
    for (int c = 0; c < 5; c++) begin
      logic [W-1:0] disc_c;
      disc_c = bpu_cand[c] - pd_p1;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        clr_pd_cand[c][i] = ((W'(i) - pd_p1) < disc_c);
      end
    end
  end

  // 4-bit one-hot drop_n_eff = min(s0_drop_tail_n, ifu_cnt_sat) directly from 2b s0_drop_tail_n + pure-FF ifu_cnt_sat
  logic [3:0]          drop_eff_oh;
  logic [4:0]          s0_cand_oh;
  logic [W-1:0]        bpu_after_drop, bpu_after_s0;
  logic [FTQ_SIZE-1:0] bpu_oh_after_s0;
  logic [FTQ_SIZE-1:0] clr_s0, clr_s0_eff, clr_pd;

  assign drop_eff_oh[0] = (s0_drop_tail_n == 2'd0) || (ifu_cnt_sat == 2'd0);
  assign drop_eff_oh[1] = (ifu_cnt_sat == 2'd1) ? (s0_drop_tail_n != 2'd0)
                                                : ((ifu_cnt_sat >= 2'd2) && (s0_drop_tail_n == 2'd1));
  assign drop_eff_oh[2] = (ifu_cnt_sat == 2'd2) ? s0_drop_tail_n[1]
                                                : ((ifu_cnt_sat == 2'd3) && (s0_drop_tail_n == 2'd2));
  assign drop_eff_oh[3] = (ifu_cnt_sat == 2'd3) && (s0_drop_tail_n == 2'd3);

  ttg_onehot_mux #(.N(4), .W(W)) u_s0_wr_idx (
    .sel(drop_eff_oh), .data(bpu_m), .out(bpu_after_drop));
  assign s0_wr_idx = bpu_after_drop;

  assign s0_cand_oh[0] =  s0_wr_en && drop_eff_oh[0];
  assign s0_cand_oh[1] = (!s0_wr_en && drop_eff_oh[0]) || (s0_wr_en && drop_eff_oh[1]);
  assign s0_cand_oh[2] = (!s0_wr_en && drop_eff_oh[1]) || (s0_wr_en && drop_eff_oh[2]);
  assign s0_cand_oh[3] = (!s0_wr_en && drop_eff_oh[2]) || (s0_wr_en && drop_eff_oh[3]);
  assign s0_cand_oh[4] = !s0_wr_en && drop_eff_oh[3];

  ttg_onehot_mux #(.N(5), .W(W))        u_bpu_after_s0    (.sel(s0_cand_oh), .data(bpu_cand),    .out(bpu_after_s0));
  ttg_onehot_mux #(.N(5), .W(FTQ_SIZE)) u_bpu_oh_after_s0 (.sel(s0_cand_oh), .data(oh_bpu_cand), .out(bpu_oh_after_s0));
  ttg_onehot_mux #(.N(5), .W(FTQ_SIZE)) u_clr_pd_mux      (.sel(s0_cand_oh), .data(clr_pd_cand), .out(clr_pd));

  always_comb begin
    logic clr_m0, clr_m1, clr_m2, clr_m3;
    clr_m0     = s0_wr_en && drop_eff_oh[0];
    clr_m1     = !drop_eff_oh[0];
    clr_m2     = drop_eff_oh[2] || drop_eff_oh[3];
    clr_m3     = s0_wr_en && drop_eff_oh[3];
    clr_s0     = ({FTQ_SIZE{clr_m0}} & oh_bpu_m[0])
               | ({FTQ_SIZE{clr_m1}} & oh_bpu_m[1])
               | ({FTQ_SIZE{clr_m2}} & oh_bpu_m[2])
               | ({FTQ_SIZE{clr_m3}} & oh_bpu_m[3]);
    clr_s0_eff = pd_fire ? (clr_s0 & ~oh_pd) : clr_s0;
  end

`ifndef SYNTHESIS
  logic                sva_check_skip;
  logic [W-1:0]        sva_comm_step1;
  logic                sva_eb_at_comm1;
  logic [FTQ_SIZE-1:0] sva_clr_late;
  assign sva_clr_late = clr_s0_eff | ((pd_fire && pd_flush) ? clr_pd : '0);
`endif

  // Compute all next-state values assuming pd_flush==0, then factor late pd_flush to a single final gate/MUX2.
  // Wave 8 W8-D (C10): factor |commit_trap_off completely out of comm_step1/cm_span/64x6b comparators by
  // pre-computing clr_fl0 = [comm_ptr_q, commit_ftq_idx[0]) and clr_fl1 = (&fl_span0) ? '0 : (clr_fl0 | oh_f0),
  // selecting via trap_nz at a single MUX2 and hoisting flush_now to the final MUX2 before clr_s0_eff/pd_flush.
  logic [W-1:0]        bpu_ptr_no_pdfl, ifu_ptr_no_pdfl, s2_ptr_no_pdfl;
  logic [FTQ_SIZE-1:0] bpu_oh_no_pdfl, eb_no_pdfl;
  logic                pd_flush_act;
  logic [FTQ_SIZE-1:0] clr_pd_mask;

  always_comb begin
    logic [W-1:0]        recover_tail, disc_rec, disc_fl, pd_ptr_norm;
    logic                last_cm_v, skip_empty, eb_at_comm1, trap_nz, fl_wrap63, take_fl_or_rec;
    logic [W-1:0]        last_cm_idx, comm_step1_norm, cm_span_norm, comm_ptr_norm;
    logic [W-1:0]        fl_span0, comm_fl_t0, comm_fl_t1, comm_ptr_fl;
    logic [FTQ_SIZE-1:0] eb_flush, eb_rec, eb_after_pd, eb_norm_pre, eb_fl_pre, eb_body_pre;
    logic [FTQ_SIZE-1:0] clr_norm, oh_f0, clr_fl0, clr_fl1, clr_fl;

    train_ptr_d     = train_active && train_adv ? (train_ptr_q + W'(1)) : train_ptr_q;
    recover_tail    = recover_idx + W'(1);
    disc_rec        = bpu_ptr_q - recover_tail;
    disc_fl         = bpu_ptr_q - comm_ptr_q;
    pd_ptr_norm     = pd_ptr_q + W'(pd_fire);

    // 1. Flush & mispredict-recover empty_blk masks (pure FF inputs)
    eb_flush = empty_blk_q;
    eb_rec   = empty_blk_q;
    for (int i = 0; i < FTQ_SIZE; i++) begin
      if ((W'(i) - comm_ptr_q) < disc_fl)    eb_flush[i] = 1'b0;
      if ((W'(i) - recover_tail) < disc_rec) eb_rec[i]   = 1'b0;
    end

    // 2. Shared PD write into empty_blk (applies to both normal and flush_now paths)
    eb_after_pd = empty_blk_q;
    if (pd_fire) begin
      eb_after_pd[pd_ptr_q] = pd_empty_blk;
    end

    // 3a. flush_now commit retire (commit_trap_off factored out of adder & 64x6b comparators!)
    trap_nz    = (commit_trap_off != '0);
    fl_span0   = commit_ftq_idx[0] - comm_ptr_q;
    fl_wrap63  = &fl_span0;
    oh_f0      = FTQ_SIZE'(1) << commit_ftq_idx[0];
    for (int i = 0; i < FTQ_SIZE; i++) begin
      clr_fl0[i] = ((W'(i) - comm_ptr_q) < fl_span0);
    end
    clr_fl1     = fl_wrap63 ? '0 : (clr_fl0 | oh_f0);
    clr_fl      = commit_valid[0] ? (trap_nz ? clr_fl1 : clr_fl0) : '0;
    eb_fl_pre   = eb_after_pd & ~clr_fl;
    comm_fl_t0  = commit_ftq_idx[0];
    comm_fl_t1  = commit_ftq_idx[0] + W'(1);
    comm_ptr_fl = commit_valid[0] ? (trap_nz ? comm_fl_t1 : comm_fl_t0) : comm_ptr_q;

    // 3b. Normal commit retire (decoupled from late s0_drop_tail_n / s0_wr_en / pd_flush!)
    last_cm_v   = 1'b0;
    last_cm_idx = comm_ptr_q;
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      if (commit_valid[k] && commit_is_last[k]) begin
        last_cm_v   = 1'b1;
        last_cm_idx = commit_ftq_idx[k];
      end
    end
    comm_step1_norm = last_cm_v ? (last_cm_idx + W'(1)) : comm_ptr_q;
    cm_span_norm    = comm_step1_norm - comm_ptr_q;
    for (int i = 0; i < FTQ_SIZE; i++) begin
      clr_norm[i] = ((W'(i) - comm_ptr_q) < cm_span_norm);
    end
    // Retiring ROB tail comm_step1 (< pd_ptr_norm) cannot alias S0/pd_flush speculative tail clears.
    eb_at_comm1   = (pd_fire && (comm_step1_norm == pd_ptr_q)) ? pd_empty_blk : empty_blk_q[comm_step1_norm];
    skip_empty    = (comm_step1_norm != pd_ptr_norm) && eb_at_comm1;
    eb_norm_pre   = eb_after_pd & ~clr_norm;
    if (skip_empty) eb_norm_pre[comm_step1_norm] = 1'b0;
    comm_ptr_norm = comm_step1_norm + W'(skip_empty);

    // 4. Final selection with flush_now hoisted to MUX2 ahead of clr_s0_eff / pd_flush
    take_fl_or_rec  = flush || (recover && !flush_now);
    eb_body_pre     = flush_now ? eb_fl_pre : eb_norm_pre;
    eb_no_pdfl      = take_fl_or_rec ? (flush ? eb_flush : eb_rec) : (eb_body_pre & ~clr_s0_eff);
    comm_ptr_d      = flush ? comm_ptr_q : (flush_now ? comm_ptr_fl : (recover ? comm_ptr_q : comm_ptr_norm));
    pd_ptr_d        = flush ? comm_ptr_q : ((recover && !flush_now) ? recover_tail : pd_ptr_norm);
    bpu_ptr_no_pdfl = flush ? comm_ptr_q : ((recover && !flush_now) ? recover_tail : bpu_after_s0);
    bpu_oh_no_pdfl  = flush ? (FTQ_SIZE'(1) << comm_ptr_q)
                            : ((recover && !flush_now) ? (FTQ_SIZE'(1) << recover_tail) : bpu_oh_after_s0);
    ifu_ptr_no_pdfl = flush ? comm_ptr_q : ((recover && !flush_now) ? recover_tail : (ifu_ptr_q + W'(s0_ifu_pop)));
    s2_ptr_no_pdfl  = flush ? comm_ptr_q : ((recover && !flush_now) ? recover_tail : (s2_ptr_q  + W'(s2_wr_en)));

`ifndef SYNTHESIS
    sva_check_skip  = !flush && !recover && !flush_now && (comm_step1_norm != pd_ptr_norm);
    sva_comm_step1  = comm_step1_norm;
    sva_eb_at_comm1 = eb_at_comm1;
`endif
  end

  // Late pd_flush final MUX2 (zero gating ahead of pd_flush!)
  logic [FTQ_SIZE-1:0] eb_with_pdfl;
  assign pd_flush_act = !flush && !(recover && !flush_now) && pd_fire;
  assign clr_pd_mask  = pd_flush_act ? clr_pd : '0;
  assign eb_with_pdfl = eb_no_pdfl & ~clr_pd_mask;
  assign empty_blk_d  = pd_flush ? eb_with_pdfl : eb_no_pdfl;
  assign bpu_ptr_d    = pd_flush ? (pd_flush_act ? pd_ptr_d : bpu_ptr_no_pdfl) : bpu_ptr_no_pdfl;
  assign ifu_ptr_d    = pd_flush ? (pd_flush_act ? pd_ptr_d : ifu_ptr_no_pdfl) : ifu_ptr_no_pdfl;
  assign s2_ptr_d     = pd_flush ? (pd_flush_act ? pd_ptr_d : s2_ptr_no_pdfl)  : s2_ptr_no_pdfl;
  assign bpu_ptr_oh_d = pd_flush ? (pd_flush_act ? oh_pd_p1 : bpu_oh_no_pdfl)  : bpu_oh_no_pdfl;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      train_ptr_q  <= '0;
      comm_ptr_q   <= '0;
      pd_ptr_q     <= '0;
      s2_ptr_q     <= '0;
      ifu_ptr_q    <= '0;
      bpu_ptr_q    <= '0;
      bpu_ptr_oh_q <= FTQ_SIZE'(1);
      empty_blk_q  <= '0;
    end else begin
      train_ptr_q  <= train_ptr_d;
      comm_ptr_q   <= comm_ptr_d;
      pd_ptr_q     <= pd_ptr_d;
      s2_ptr_q     <= s2_ptr_d;
      ifu_ptr_q    <= ifu_ptr_d;
      bpu_ptr_q    <= bpu_ptr_d;
      bpu_ptr_oh_q <= bpu_ptr_oh_d;
      empty_blk_q  <= empty_blk_d;
    end
  end

`ifndef SYNTHESIS
  if ((FTQ_SIZE & (FTQ_SIZE - 1)) != 0) begin : g_pow2_check
    $error("FTQ_SIZE must be a power of 2");
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    bpu_ptr_oh_q === (FTQ_SIZE'(1) << bpu_ptr_q));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(!flush && !recover && !flush_now && s0_wr_en && (total_cnt >= W'(FTQ_SIZE - 1))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(!flush && !recover && !flush_now && (comm_ptr_d != pd_ptr_d) && empty_blk_d[comm_ptr_d]));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(sva_check_skip && sva_eb_at_comm1 && sva_clr_late[sva_comm_step1]));
`endif

endmodule

`default_nettype wire
