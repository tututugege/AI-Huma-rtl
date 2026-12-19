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
  assign ifu_ptr   = ifu_ptr_q;
  assign bpu_ptr   = bpu_ptr_q;

  // Wave 4 W4-1: precompute pure-FF bpu_ptr offsets, one-hot masks, and 5 candidate pd_flush range masks at t=0
  // so late s0_drop_tail_n / s0_wr_en only drive shallow muxes + 1 AND gate into empty_blk_q/D.
  logic [W-1:0]        bpu_p1, pd_p1;
  logic [W-1:0]        bpu_m     [4];
  logic [W-1:0]        bpu_cand  [5];
  logic [FTQ_SIZE-1:0] oh_bpu_m  [4];
  logic [FTQ_SIZE-1:0] oh_pd;
  logic [FTQ_SIZE-1:0] clr_pd_cand [5];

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
    for (int k = 0; k < 4; k++) begin
      oh_bpu_m[k] = FTQ_SIZE'(1) << bpu_m[k];
    end
    oh_pd = FTQ_SIZE'(1) << pd_ptr_q;
    for (int c = 0; c < 5; c++) begin
      logic [W-1:0] disc_c;
      disc_c = bpu_cand[c] - pd_p1;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        clr_pd_cand[c][i] = ((W'(i) - pd_p1) < disc_c);
      end
    end
  end

  logic [1:0]          drop_n_eff;
  logic [2:0]          s0_cand_sel;
  logic [W-1:0]        bpu_after_drop, bpu_after_s0;
  logic [FTQ_SIZE-1:0] clr_s0, clr_s0_eff, clr_pd, clr_late;
  assign drop_n_eff     = (s0_drop_tail_n < ifu_cnt_sat) ? s0_drop_tail_n : ifu_cnt_sat;
  assign bpu_after_drop = bpu_m[drop_n_eff];
  assign s0_wr_idx      = bpu_after_drop;
  always_comb begin
    case ({s0_wr_en, drop_n_eff})
      3'b1_00: s0_cand_sel = 3'd0; // bpu + 1
      3'b0_00,
      3'b1_01: s0_cand_sel = 3'd1; // bpu
      3'b0_01,
      3'b1_10: s0_cand_sel = 3'd2; // bpu - 1
      3'b0_10,
      3'b1_11: s0_cand_sel = 3'd3; // bpu - 2
      default: s0_cand_sel = 3'd4; // bpu - 3
    endcase
    bpu_after_s0 = bpu_cand[s0_cand_sel];
    clr_s0       = ((drop_n_eff >= 2'd1) ? oh_bpu_m[1] : '0)
                 | ((drop_n_eff >= 2'd2) ? oh_bpu_m[2] : '0)
                 | (s0_wr_en             ? oh_bpu_m[drop_n_eff] : '0);
    clr_s0_eff   = pd_fire ? (clr_s0 & ~oh_pd) : clr_s0;
    clr_pd       = clr_pd_cand[s0_cand_sel];
    clr_late     = clr_s0_eff | ((pd_fire && pd_flush) ? clr_pd : '0);
  end

`ifndef SYNTHESIS
  logic         sva_check_skip;
  logic [W-1:0] sva_comm_step1;
  logic         sva_eb_at_comm1;
`endif

  always_comb begin
    logic [W-1:0]        recover_tail, disc_rec, disc_fl;
    logic                last_cm_v, skip_empty, eb_at_comm1;
    logic [W-1:0]        last_cm_idx, comm_step1, cm_span;
    logic [FTQ_SIZE-1:0] eb_no_s0;

    train_ptr_d  = train_active && train_adv ? (train_ptr_q + W'(1)) : train_ptr_q;
    comm_ptr_d   = comm_ptr_q;
    pd_ptr_d     = pd_ptr_q;
    s2_ptr_d     = s2_ptr_q;
    ifu_ptr_d    = ifu_ptr_q;
    bpu_ptr_d    = bpu_ptr_q;
    eb_no_s0     = empty_blk_q;
    empty_blk_d  = empty_blk_q;
    last_cm_v    = 1'b0;
    last_cm_idx  = '0;
    comm_step1   = '0;
    cm_span      = '0;
    skip_empty   = 1'b0;
    eb_at_comm1  = 1'b0;
`ifndef SYNTHESIS
    sva_check_skip  = 1'b0;
    sva_comm_step1  = '0;
    sva_eb_at_comm1 = 1'b0;
`endif

    recover_tail = recover_idx + W'(1);
    disc_rec     = bpu_ptr_q - recover_tail;
    disc_fl      = bpu_ptr_q - comm_ptr_q;

    if (flush) begin
      // Preserve [train_ptr .. comm_ptr-1] for in-place BPU training drain; discard >= comm_ptr
      comm_ptr_d   = comm_ptr_q;
      pd_ptr_d     = comm_ptr_q;
      s2_ptr_d     = comm_ptr_q;
      ifu_ptr_d    = comm_ptr_q;
      bpu_ptr_d    = comm_ptr_q;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((W'(i) - comm_ptr_q) < disc_fl) eb_no_s0[i] = 1'b0;
      end
      empty_blk_d  = eb_no_s0;
    end else if (recover && !flush_now) begin
      comm_ptr_d   = comm_ptr_q;
      pd_ptr_d     = recover_tail;
      s2_ptr_d     = recover_tail;
      ifu_ptr_d    = recover_tail;
      bpu_ptr_d    = recover_tail;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((W'(i) - recover_tail) < disc_rec) eb_no_s0[i] = 1'b0;
      end
      empty_blk_d = eb_no_s0;
    end else begin
      // 1-3. Pointer updates (S0 allocate/drop, IFU pop, S2 fill, PD fire/flush)
      pd_ptr_d = pd_ptr_q + W'(pd_fire);
      if (pd_fire && pd_flush) begin
        bpu_ptr_d = pd_ptr_d;
        ifu_ptr_d = pd_ptr_d;
        s2_ptr_d  = pd_ptr_d;
      end else begin
        bpu_ptr_d = bpu_after_s0;
        ifu_ptr_d = ifu_ptr_q + W'(s0_ifu_pop);
        s2_ptr_d  = s2_ptr_q + W'(s2_wr_en);
      end

      if (pd_fire) begin
        eb_no_s0[pd_ptr_q] = pd_empty_blk;
      end

      // 4. ROB commit retire (decoupled from late s0_drop_tail_n / s0_wr_en / pd_flush!)
      if (flush_now) begin
        if (commit_valid[0]) begin
          comm_step1 = (commit_trap_off != '0) ? (commit_ftq_idx[0] + W'(1)) : commit_ftq_idx[0];
          cm_span    = comm_step1 - comm_ptr_q;
          for (int i = 0; i < FTQ_SIZE; i++) begin
            if ((W'(i) - comm_ptr_q) < cm_span) eb_no_s0[i] = 1'b0;
          end
          comm_ptr_d = comm_step1;
        end
        empty_blk_d = eb_no_s0 & ~clr_late;
      end else begin
        last_cm_v   = 1'b0;
        last_cm_idx = comm_ptr_q;
        for (int k = 0; k < COMMIT_WIDTH; k++) begin
          if (commit_valid[k] && commit_is_last[k]) begin
            last_cm_v   = 1'b1;
            last_cm_idx = commit_ftq_idx[k];
          end
        end
        comm_step1 = last_cm_v ? (last_cm_idx + W'(1)) : comm_ptr_q;
        cm_span    = comm_step1 - comm_ptr_q;
        for (int i = 0; i < FTQ_SIZE; i++) begin
          if ((W'(i) - comm_ptr_q) < cm_span) eb_no_s0[i] = 1'b0;
        end
        // Retiring ROB tail comm_step1 (< pd_ptr_d) cannot alias S0/pd_flush speculative tail clears.
        eb_at_comm1 = (pd_fire && (comm_step1 == pd_ptr_q)) ? pd_empty_blk : empty_blk_q[comm_step1];
        skip_empty  = (comm_step1 != pd_ptr_d) && eb_at_comm1;
        if (skip_empty) eb_no_s0[comm_step1] = 1'b0;
        comm_ptr_d  = comm_step1 + W'(skip_empty);
        empty_blk_d = eb_no_s0 & ~clr_late;
`ifndef SYNTHESIS
        sva_check_skip  = (comm_step1 != pd_ptr_d);
        sva_comm_step1  = comm_step1;
        sva_eb_at_comm1 = eb_at_comm1;
`endif
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      train_ptr_q  <= '0;
      comm_ptr_q   <= '0;
      pd_ptr_q     <= '0;
      s2_ptr_q     <= '0;
      ifu_ptr_q    <= '0;
      bpu_ptr_q    <= '0;
      empty_blk_q  <= '0;
    end else begin
      train_ptr_q  <= train_ptr_d;
      comm_ptr_q   <= comm_ptr_d;
      pd_ptr_q     <= pd_ptr_d;
      s2_ptr_q     <= s2_ptr_d;
      ifu_ptr_q    <= ifu_ptr_d;
      bpu_ptr_q    <= bpu_ptr_d;
      empty_blk_q  <= empty_blk_d;
    end
  end

`ifndef SYNTHESIS
  if ((FTQ_SIZE & (FTQ_SIZE - 1)) != 0) begin : g_pow2_check
    $error("FTQ_SIZE must be a power of 2");
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    !(!flush && !recover && !flush_now && s0_wr_en && (total_cnt >= W'(FTQ_SIZE - 1))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(!flush && !recover && !flush_now && (comm_ptr_d != pd_ptr_d) && empty_blk_d[comm_ptr_d]));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(sva_check_skip && sva_eb_at_comm1 && clr_late[sva_comm_step1]));
`endif

endmodule

`default_nettype wire
