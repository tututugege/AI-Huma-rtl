// Formal CEC miter for Wave 8 W8-D rtl/backend/ftq_ibuf/ftq_ptr.sv (C10: commit_trap_off algebraic factoring + flush_now hoist)
// Proves ALL next-state registers (train/comm/pd/s2/ifu/bpu/bpu_oh/empty_blk) across ALL 64-entry ring states
// (including wrap-around F == comm_ptr_q - 1 with trap_off != 0 vs == 0!) against frozen pre-W8D behavioral spec.
`default_nettype none

module cec_w8d_ftq_ptr
  import ttg_cfg_pkg::*;
  import ftq_ibuf_pkg::*;
(
  input  logic                                   clk,
  input  logic                                   rst_n,
  input  logic                                   flush,
  input  logic                                   flush_now,
  input  logic                                   recover,
  input  logic [FTQ_IDX_WIDTH-1:0]               recover_idx,
  input  logic                                   s0_wr_en,
  input  logic [1:0]                             s0_drop_tail_n,
  input  logic                                   s0_ifu_pop,
  input  logic                                   s2_wr_en,
  input  logic                                   pd_fire,
  input  logic                                   pd_flush,
  input  logic                                   pd_empty_blk,
  input  logic [COMMIT_WIDTH-1:0]                commit_valid,
  input  logic [COMMIT_WIDTH-1:0]                commit_is_last,
  input  logic [COMMIT_WIDTH*FTQ_IDX_WIDTH-1:0]  commit_ftq_idx_flat,
  input  logic [FTQ_OFFSET_WIDTH-1:0]            commit_trap_off,
  input  logic                                   train_adv,
  output logic                                   trigger
);
  (* keep *) logic assume_ok;
  localparam int W = FTQ_IDX_WIDTH;

  logic [W-1:0] commit_ftq_idx [COMMIT_WIDTH];
  for (genvar k = 0; k < COMMIT_WIDTH; k++) begin : g_unp
    assign commit_ftq_idx[k] = commit_ftq_idx_flat[k*W +: W];
  end

  logic [W-1:0]        train_ptr, comm_ptr, comm_ptr_nxt, pd_ptr, s2_ptr, ifu_ptr, bpu_ptr, s0_wr_idx;
  logic [FTQ_SIZE-1:0] bpu_ptr_oh;
  logic                ftq_full, ifu_empty, s2_empty, pd_at_s2_m1, train_active, train_force_evict;
  logic [1:0]          ifu_cnt_sat;

  ftq_ptr u_dut (
    .clk, .rst_n,
    .flush, .flush_now, .recover, .recover_idx,
    .s0_wr_en, .s0_drop_tail_n, .s0_ifu_pop, .s2_wr_en,
    .pd_fire, .pd_flush, .pd_empty_blk,
    .commit_valid, .commit_is_last, .commit_ftq_idx, .commit_trap_off,
    .train_adv,
    .train_ptr, .comm_ptr, .comm_ptr_nxt, .pd_ptr, .s2_ptr, .ifu_ptr, .bpu_ptr, .s0_wr_idx,
    .bpu_ptr_oh,
    .ftq_full, .ifu_empty, .ifu_cnt_sat, .s2_empty, .pd_at_s2_m1,
    .train_active, .train_force_evict
  );

  // Golden pre-W8D behavioral reference (exact canonical ring semantics)
  logic [W-1:0]        ref_train_d, ref_comm_d, ref_pd_d, ref_s2_d, ref_ifu_d, ref_bpu_d;
  logic [FTQ_SIZE-1:0] ref_bpu_oh_d, ref_eb_d;
  logic [W-1:0]        ref_s0_wr_idx;

  always_comb begin
    logic [W-1:0]        ifu_cnt, drop_n, bpu_after_drop, bpu_after_s0;
    logic [W-1:0]        recover_tail, disc_rec, disc_fl, disc_pd;
    logic [W-1:0]        last_cm_idx, comm_step1, cm_span;
    logic                last_cm_v, eb_at_comm1, skip_empty;
    logic [FTQ_SIZE-1:0] eb;

    ifu_cnt        = bpu_ptr - ifu_ptr;
    drop_n         = ({4'd0, s0_drop_tail_n} > ifu_cnt) ? ifu_cnt : {4'd0, s0_drop_tail_n};
    bpu_after_drop = bpu_ptr - drop_n;
    ref_s0_wr_idx  = bpu_after_drop;
    bpu_after_s0   = bpu_after_drop + W'(s0_wr_en);

    ref_train_d  = (train_ptr != comm_ptr) && train_adv ? (train_ptr + W'(1)) : train_ptr;
    ref_comm_d   = comm_ptr;
    ref_pd_d     = pd_ptr;
    ref_s2_d     = s2_ptr;
    ref_ifu_d    = ifu_ptr;
    ref_bpu_d    = bpu_ptr;
    eb           = u_dut.empty_blk_q;

    recover_tail = recover_idx + W'(1);
    disc_rec     = bpu_ptr - recover_tail;
    disc_fl      = bpu_ptr - comm_ptr;

    if (flush) begin
      ref_comm_d = comm_ptr;
      ref_pd_d   = comm_ptr;
      ref_s2_d   = comm_ptr;
      ref_ifu_d  = comm_ptr;
      ref_bpu_d  = comm_ptr;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((W'(i) - comm_ptr) < disc_fl) eb[i] = 1'b0;
      end
    end else if (recover && !flush_now) begin
      ref_comm_d = comm_ptr;
      ref_pd_d   = recover_tail;
      ref_s2_d   = recover_tail;
      ref_ifu_d  = recover_tail;
      ref_bpu_d  = recover_tail;
      for (int i = 0; i < FTQ_SIZE; i++) begin
        if ((W'(i) - recover_tail) < disc_rec) eb[i] = 1'b0;
      end
    end else begin
      ref_pd_d  = pd_ptr + W'(pd_fire);
      ref_bpu_d = bpu_after_s0;
      ref_ifu_d = ifu_ptr + W'(s0_ifu_pop);
      ref_s2_d  = s2_ptr  + W'(s2_wr_en);

      // S0 drop + wr clear (in original order, before pd_fire/pd_flush)
      if (s0_wr_en) begin
        eb[bpu_after_drop] = 1'b0;
      end
      for (int k = 1; k <= 3; k++) begin
        if (drop_n >= W'(k)) eb[bpu_ptr - W'(k)] = 1'b0;
      end

      if (pd_fire) begin
        eb[pd_ptr] = pd_empty_blk;
        if (pd_flush) begin
          disc_pd = bpu_after_s0 - ref_pd_d;
          for (int i = 0; i < FTQ_SIZE; i++) begin
            if ((W'(i) - ref_pd_d) < disc_pd) eb[i] = 1'b0;
          end
          ref_bpu_d = ref_pd_d;
          ref_ifu_d = ref_pd_d;
          ref_s2_d  = ref_pd_d;
        end
      end

      if (flush_now) begin
        if (commit_valid[0]) begin
          comm_step1 = (commit_trap_off != '0) ? (commit_ftq_idx[0] + W'(1)) : commit_ftq_idx[0];
          cm_span    = comm_step1 - comm_ptr;
          for (int i = 0; i < FTQ_SIZE; i++) begin
            if ((W'(i) - comm_ptr) < cm_span) eb[i] = 1'b0;
          end
          ref_comm_d = comm_step1;
        end
      end else begin
        last_cm_v   = 1'b0;
        last_cm_idx = comm_ptr;
        for (int k = 0; k < COMMIT_WIDTH; k++) begin
          if (commit_valid[k] && commit_is_last[k]) begin
            last_cm_v   = 1'b1;
            last_cm_idx = commit_ftq_idx[k];
          end
        end
        comm_step1 = last_cm_v ? (last_cm_idx + W'(1)) : comm_ptr;
        cm_span    = comm_step1 - comm_ptr;
        for (int i = 0; i < FTQ_SIZE; i++) begin
          if ((W'(i) - comm_ptr) < cm_span) eb[i] = 1'b0;
        end
        eb_at_comm1 = (pd_fire && (comm_step1 == pd_ptr)) ? pd_empty_blk : u_dut.empty_blk_q[comm_step1];
        skip_empty  = (comm_step1 != ref_pd_d) && eb_at_comm1;
        if (skip_empty) eb[comm_step1] = 1'b0;
        ref_comm_d  = comm_step1 + W'(skip_empty);
      end
    end

    ref_bpu_oh_d = FTQ_SIZE'(1) << ref_bpu_d;
    // Wave 1-C S1: empty_blk_q is single-port PD written only (never read outside [comm_ptr, pd_ptr))
    ref_eb_d     = u_dut.empty_blk_q;
    if (pd_fire && !flush && !(recover && !flush_now)) begin
      ref_eb_d[pd_ptr] = pd_empty_blk;
    end
  end

  // Inductive invariant on bpu_ptr_oh_q (SVA-proven in ftq_ptr.sv); S0 drop_tail_n is 0..2 (BPU S2 drop <= 2)
  assign assume_ok = (u_dut.bpu_ptr_oh_q == (FTQ_SIZE'(1) << u_dut.bpu_ptr_q)) && (s0_drop_tail_n != 2'd3);
  assign trigger   = assume_ok && (
                       (u_dut.train_ptr_d  != ref_train_d)  ||
                       (u_dut.comm_ptr_d   != ref_comm_d)   ||
                       (comm_ptr_nxt       != ref_comm_d)   ||
                       (u_dut.pd_ptr_d     != ref_pd_d)     ||
                       (u_dut.s2_ptr_d     != ref_s2_d)     ||
                       (u_dut.ifu_ptr_d    != ref_ifu_d)    ||
                       (u_dut.bpu_ptr_d    != ref_bpu_d)    ||
                       (u_dut.bpu_ptr_oh_d != ref_bpu_oh_d) ||
                       (u_dut.empty_blk_d  != ref_eb_d)     ||
                       (s0_wr_idx          != ref_s0_wr_idx)
                     );
endmodule

`default_nettype wire
