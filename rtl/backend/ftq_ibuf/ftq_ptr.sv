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
  output logic [FTQ_IDX_WIDTH-1:0]     comm_ptr_nxt,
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

  assign train_ptr    = train_ptr_q;
  assign comm_ptr     = comm_ptr_q;
  assign comm_ptr_nxt = comm_ptr_d;
  assign pd_ptr       = pd_ptr_q;
  assign s2_ptr       = s2_ptr_q;
  assign ifu_ptr      = ifu_ptr_q;
  assign bpu_ptr      = bpu_ptr_q;
  assign bpu_ptr_oh   = bpu_ptr_oh_q;

  // Wave 4 W4-1 + Wave 7.5 W7.5-C: pure-FF bpu_ptr offsets, zero-gate wire rotations of bpu_ptr_oh_q,
  // 4-bit one-hot drop_eff_oh, and 5-bit one-hot s0_cand_oh at t=0.
  logic [W-1:0]        bpu_p1;
  logic [W-1:0]        bpu_m     [4];
  logic [W-1:0]        bpu_cand  [5];
  logic [FTQ_SIZE-1:0] oh_bpu_p1;
  logic [FTQ_SIZE-1:0] oh_bpu_m  [4];
  logic [FTQ_SIZE-1:0] oh_bpu_cand [5];
  logic [FTQ_SIZE-1:0] oh_pd, oh_pd_p1;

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
  end

  // 4-bit one-hot drop_n_eff = min(s0_drop_tail_n, ifu_cnt_sat) directly from 2b s0_drop_tail_n + pure-FF ifu_cnt_sat
  logic [3:0]          drop_eff_oh;
  logic [4:0]          s0_cand_oh;
  logic [W-1:0]        bpu_after_drop, bpu_after_s0;
  logic [FTQ_SIZE-1:0] bpu_oh_after_s0;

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

  // Wave 1-C S1:
  //   1) empty_blk_q is ONLY read inside the active decoded window [comm_ptr_q, pd_ptr_q), where every entry
  //      was written by pd_fire in the current generation. All 576x6b range-clearing comparators (eb_flush,
  //      eb_rec, clr_fl, clr_norm, clr_s0, clr_pd) are redundant and removed -> empty_blk_d is completely
  //      decoupled from late commit_valid / commit_trap_off / s0_drop_tail_n / pd_flush!
  //   2) Precompute all 9 normal commit candidates (commit_ftq_idx[0..7]+1/+2 and comm_ptr_q/+1 with skip_empty)
  //      at t=0 in parallel, so late commit_valid[0..7] & commit_is_last[0..7] only drive a flat 9-bit priority
  //      one-hot encoder + 9:1 one-hot MUX!
  logic [W-1:0]        pd_ptr_norm, pd_m1, pd_cmp_norm;
  logic [FTQ_SIZE-1:0] empty_blk_rot1;
  assign pd_ptr_norm    = pd_ptr_q + W'(pd_fire);
  assign pd_m1          = pd_ptr_q - W'(1);
  assign pd_cmp_norm    = pd_fire ? pd_ptr_q : pd_m1;
  // Zero-gate wire rotation: empty_blk_rot1[idx] === empty_blk_q[(idx + 1) mod FTQ_SIZE]
  assign empty_blk_rot1 = {empty_blk_q[0], empty_blk_q[FTQ_SIZE-1:1]};

  logic [W-1:0] step1_cand [COMMIT_WIDTH + 1];
  logic [W-1:0] step2_cand [COMMIT_WIDTH + 1];
  logic [W-1:0] comm_cand  [COMMIT_WIDTH + 1];

  always_comb begin
    logic eb_stay, skip_stay;
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      logic eb_k, skip_k;
      step1_cand[k] = commit_ftq_idx[k] + W'(1);
      step2_cand[k] = commit_ftq_idx[k] + W'(2);
      // Index rotated empty_blk_rot1 directly by commit_ftq_idx[k] (removes +1 adder before 64:1 mux & compares!)
      eb_k          = (pd_fire && (commit_ftq_idx[k] == pd_m1)) ? pd_empty_blk : empty_blk_rot1[commit_ftq_idx[k]];
      skip_k        = (commit_ftq_idx[k] != pd_cmp_norm) && eb_k;
      comm_cand[k]  = skip_k ? step2_cand[k] : step1_cand[k];
    end
    step1_cand[COMMIT_WIDTH] = comm_ptr_q;
    step2_cand[COMMIT_WIDTH] = comm_ptr_q + W'(1);
    eb_stay                  = (pd_fire && (comm_ptr_q == pd_ptr_q)) ? pd_empty_blk : empty_blk_q[comm_ptr_q];
    skip_stay                = (comm_ptr_q != pd_ptr_norm) && eb_stay;
    comm_cand[COMMIT_WIDTH]  = skip_stay ? step2_cand[COMMIT_WIDTH] : step1_cand[COMMIT_WIDTH];
  end

  logic [COMMIT_WIDTH-1:0] cm_last;
  logic [COMMIT_WIDTH:0]   cm_last_oh;
  logic [W-1:0]            comm_ptr_norm;

  assign cm_last = commit_valid & commit_is_last;
  assign cm_last_oh[COMMIT_WIDTH-1] = cm_last[COMMIT_WIDTH-1];
  for (genvar k = 0; k < COMMIT_WIDTH - 1; k++) begin : g_cm_oh
    assign cm_last_oh[k] = cm_last[k] && !(|cm_last[COMMIT_WIDTH-1 : k+1]);
  end
  assign cm_last_oh[COMMIT_WIDTH] = !(|cm_last);

  ttg_onehot_mux #(.N(COMMIT_WIDTH + 1), .W(W)) u_comm_norm (
    .sel(cm_last_oh), .data(comm_cand), .out(comm_ptr_norm)
  );

  // Single-port PD write into empty_blk_q (0 dependence on commit_valid / commit_trap_off / s0 / pd_flush)
  always_comb begin
    empty_blk_d = empty_blk_q;
    if (pd_fire && !flush && !(recover && !flush_now)) begin
      empty_blk_d[pd_ptr_q] = pd_empty_blk;
    end
  end

  // Pointer next-state with flush_now / pd_flush hoisted to final MUX2
  logic [W-1:0]        bpu_ptr_no_pdfl, ifu_ptr_no_pdfl, s2_ptr_no_pdfl;
  logic [FTQ_SIZE-1:0] bpu_oh_no_pdfl;
  logic                pd_flush_act;

  always_comb begin
    logic [W-1:0] recover_tail, comm_fl_t0, comm_fl_t1, comm_ptr_fl;
    logic         trap_nz, rec_only;

    train_ptr_d     = train_active && train_adv ? (train_ptr_q + W'(1)) : train_ptr_q;
    recover_tail    = recover_idx + W'(1);
    rec_only        = recover && !flush_now;

    trap_nz         = (commit_trap_off != '0);
    comm_fl_t0      = commit_ftq_idx[0];
    comm_fl_t1      = commit_ftq_idx[0] + W'(1);
    comm_ptr_fl     = commit_valid[0] ? (trap_nz ? comm_fl_t1 : comm_fl_t0) : comm_ptr_q;

    comm_ptr_d      = (flush || rec_only) ? comm_ptr_q : (flush_now ? comm_ptr_fl : comm_ptr_norm);
    pd_ptr_d        = flush ? comm_ptr_q : (rec_only ? recover_tail : pd_ptr_norm);
    bpu_ptr_no_pdfl = flush ? comm_ptr_q : (rec_only ? recover_tail : bpu_after_s0);
    bpu_oh_no_pdfl  = flush ? (FTQ_SIZE'(1) << comm_ptr_q)
                            : (rec_only ? (FTQ_SIZE'(1) << recover_tail) : bpu_oh_after_s0);
    ifu_ptr_no_pdfl = flush ? comm_ptr_q : (rec_only ? recover_tail : (ifu_ptr_q + W'(s0_ifu_pop)));
    s2_ptr_no_pdfl  = flush ? comm_ptr_q : (rec_only ? recover_tail : (s2_ptr_q  + W'(s2_wr_en)));
  end

  // Late pd_flush final MUX2 (zero gating ahead of pd_flush!)
  assign pd_flush_act = !flush && !(recover && !flush_now) && pd_fire;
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

  // Shadow reference for range-cleared empty_blk_q: verifies 100% equivalence at every read point!
  logic [FTQ_SIZE-1:0] sva_eb_ref_q, sva_eb_ref_d;
  logic [W-1:0]        sva_comm_step1;
  logic                sva_check_read;
  always_comb begin
    logic [W-1:0]        rec_t, d_rec, d_fl, fl_s0, cm_sp, s1_n, pd_p1_r, d_pd;
    logic                last_v, sk, eb_r, t_nz;
    logic [W-1:0]        last_i;
    logic [FTQ_SIZE-1:0] eb_fl, eb_rc, eb_pd, clr_n, clr_f, clr_s, clr_p, eb_np;
    rec_t   = recover_idx + W'(1);
    d_rec   = bpu_ptr_q - rec_t;
    d_fl    = bpu_ptr_q - comm_ptr_q;
    pd_p1_r = pd_ptr_q + W'(1);
    d_pd    = bpu_after_s0 - pd_p1_r;
    eb_fl   = sva_eb_ref_q;
    eb_rc   = sva_eb_ref_q;
    clr_p   = '0;
    for (int i = 0; i < FTQ_SIZE; i++) begin
      if ((W'(i) - comm_ptr_q) < d_fl)  eb_fl[i] = 1'b0;
      if ((W'(i) - rec_t)      < d_rec) eb_rc[i] = 1'b0;
      if ((W'(i) - pd_p1_r)    < d_pd)  clr_p[i] = 1'b1;
    end
    eb_pd = sva_eb_ref_q;
    if (pd_fire) eb_pd[pd_ptr_q] = pd_empty_blk;
    t_nz  = (commit_trap_off != '0);
    fl_s0 = commit_ftq_idx[0] - comm_ptr_q;
    clr_f = '0;
    if (commit_valid[0]) begin
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((W'(i) - comm_ptr_q) < (fl_s0 + W'(t_nz))) clr_f[i] = 1'b1;
      end
    end
    last_v = 1'b0;
    last_i = comm_ptr_q;
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      if (commit_valid[k] && commit_is_last[k]) begin
        last_v = 1'b1;
        last_i = commit_ftq_idx[k];
      end
    end
    s1_n  = last_v ? (last_i + W'(1)) : comm_ptr_q;
    cm_sp = s1_n - comm_ptr_q;
    clr_n = '0;
    for (int i = 0; i < FTQ_SIZE; i++) begin
      if ((W'(i) - comm_ptr_q) < cm_sp) clr_n[i] = 1'b1;
    end
    eb_r = (pd_fire && (s1_n == pd_ptr_q)) ? pd_empty_blk : sva_eb_ref_q[s1_n];
    sk   = (s1_n != pd_ptr_norm) && eb_r;
    clr_s = ({FTQ_SIZE{s0_wr_en && drop_eff_oh[0]}} & oh_bpu_m[0])
          | ({FTQ_SIZE{!drop_eff_oh[0]}}             & oh_bpu_m[1])
          | ({FTQ_SIZE{drop_eff_oh[2] || drop_eff_oh[3]}} & oh_bpu_m[2])
          | ({FTQ_SIZE{s0_wr_en && drop_eff_oh[3]}}  & oh_bpu_m[3]);
    if (pd_fire) clr_s = clr_s & ~oh_pd;
    eb_np = flush ? eb_fl
                  : ((recover && !flush_now) ? eb_rc
                  : (((flush_now ? (eb_pd & ~clr_f)
                                 : ((eb_pd & ~clr_n) & ~(sk ? (FTQ_SIZE'(1) << s1_n) : '0))) & ~clr_s)));
    sva_eb_ref_d   = (pd_flush && pd_flush_act) ? (eb_np & ~clr_p) : eb_np;
    sva_comm_step1 = s1_n;
    sva_check_read = !flush && !recover && !flush_now && (s1_n != pd_ptr_norm) && !(pd_fire && (s1_n == pd_ptr_q));
  end

  always_ff @(posedge clk) begin
    if (!rst_n) sva_eb_ref_q <= '0;
    else        sva_eb_ref_q <= sva_eb_ref_d;
  end

  assert property (@(posedge clk) disable iff (!rst_n)
    bpu_ptr_oh_q === (FTQ_SIZE'(1) << bpu_ptr_q));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(!flush && !recover && !flush_now && s0_wr_en && (total_cnt >= W'(FTQ_SIZE - 1))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(!flush && !recover && !flush_now && (comm_ptr_d != pd_ptr_d) && empty_blk_d[comm_ptr_d]));
  assert property (@(posedge clk) disable iff (!rst_n)
    sva_check_read |-> (empty_blk_q[sva_comm_step1] === sva_eb_ref_q[sva_comm_step1]));
`endif

endmodule

`default_nettype wire
