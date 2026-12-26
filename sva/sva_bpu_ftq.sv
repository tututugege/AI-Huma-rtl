// SVA checkers for Unified FTQ-64 / IBuf (sva_ftq) and S3 Late-Override BPU (sva_bpu).
// Strictly guarded by `ifndef SYNTHESIS for zero synthesis impact.
`default_nettype none
`ifndef SYNTHESIS
/* verilator lint_off DECLFILENAME */ // multi-checker SVA file: sva_ftq + sva_bpu

// =========================================================================
// 1. Unified FTQ-64 & IBuf Checker (bound to ftq_ibuf)
// =========================================================================
module sva_ftq
  import ttg_cfg_pkg::*;
  import ftq_ibuf_pkg::*;
(
  input logic                       clk,
  input logic                       rst_n,
  // Unified FTQ-64 6-pointer ring
  input logic [FTQ_IDX_WIDTH-1:0]   train_ptr,
  input logic [FTQ_IDX_WIDTH-1:0]   comm_ptr,
  input logic [FTQ_IDX_WIDTH-1:0]   pd_ptr,
  input logic [FTQ_IDX_WIDTH-1:0]   s2_ptr,
  input logic [FTQ_IDX_WIDTH-1:0]   ifu_ptr,
  input logic [FTQ_IDX_WIDTH-1:0]   bpu_ptr,
  input logic [FTQ_IDX_WIDTH-1:0]   s0_wr_idx,
  input logic [FTQ_IDX_WIDTH-1:0]   s2_wr_idx,
  input logic                       ftq_full,
  input logic                       train_active,
  // ftq_pc write enables
  input logic                       s0_wr_eff,
  input logic                       s2_wr_eff,
  input logic                       sc_patch_eff,
  input logic                       pd_fire_eff,
  input logic                       mispred_eff,
  input logic                       rob_bcast_flush,
  // IBuf state & handshake
  input logic [IB_COUNT_W-1:0]      ib_count,
  input logic [DECODE_WIDTH:0]      ib_pop_oh,
  input logic [LANE_CNT_W-1:0]      push_cnt,
  input logic                       queue_clear,
  input logic [DECODE_WIDTH-1:0]    idu_consume_fire,
  input logic [DECODE_WIDTH-1:0]    ibuf2idu_valid
);

  localparam int W = FTQ_IDX_WIDTH;

  // ---- 1. Unified FTQ-64 6-pointer cyclic ordering invariant ----
  // True circular order: train <= comm <= pd <= {ifu, s2} <= bpu (within FTQ_SIZE ring without wrap)
  wire [W-1:0] d_comm     = comm_ptr - train_ptr;
  wire [W-1:0] d_pd       = pd_ptr   - train_ptr;
  wire [W-1:0] d_s2       = s2_ptr   - train_ptr;
  wire [W-1:0] d_ifu      = ifu_ptr  - train_ptr;
  wire [W-1:0] d_bpu      = bpu_ptr  - train_ptr;
  wire [W-1:0] total_cnt  = bpu_ptr  - comm_ptr;
  wire [W-1:0] ifu_cnt    = bpu_ptr  - ifu_ptr;

  a_ftq_ptr_order_s2: assert property (@(posedge clk) disable iff (!rst_n)
    (d_comm <= d_pd) && (d_pd <= d_s2) && (d_s2 <= d_bpu))
    else $error("[SVA_FTQ] 6-ptr cyclic order violated (S2 chain): tr=%0d cm=%0d pd=%0d s2=%0d bpu=%0d",
                train_ptr, comm_ptr, pd_ptr, s2_ptr, bpu_ptr);

  a_ftq_ptr_order_ifu: assert property (@(posedge clk) disable iff (!rst_n)
    (d_comm <= d_pd) && (d_pd <= d_ifu) && (d_ifu <= d_bpu))
    else $error("[SVA_FTQ] 6-ptr cyclic order violated (IFU chain): tr=%0d cm=%0d pd=%0d ifu=%0d bpu=%0d",
                train_ptr, comm_ptr, pd_ptr, ifu_ptr, bpu_ptr);

  a_ftq_no_wrap_alias: assert property (@(posedge clk) disable iff (!rst_n)
    (total_cnt != '0) |-> (d_bpu != '0))
    else $error("[SVA_FTQ] bpu_ptr wrapped onto train_ptr while total_cnt=%0d", total_cnt);

  a_ftq_ifu_depth_bound: assert property (@(posedge clk) disable iff (!rst_n)
    ifu_cnt <= W'(15))
    else $error("[SVA_FTQ] ifu_cnt=%0d exceeds bound 15 (ifu=%0d bpu=%0d)", ifu_cnt, ifu_ptr, bpu_ptr);

  a_ftq_full_match: assert property (@(posedge clk) disable iff (!rst_n)
    ftq_full == ((total_cnt >= W'(FTQ_SIZE - 1)) || (ifu_cnt >= W'(15))))
    else $error("[SVA_FTQ] ftq_full=%0b disagrees with total_cnt=%0d ifu_cnt=%0d",
                ftq_full, total_cnt, ifu_cnt);

  // ---- 2. IBuf bounds, no push-overflow / pop-underflow ----
  logic [IB_COUNT_W-1:0] pop_cnt;
  always_comb begin
    pop_cnt = '0;
    for (int k = 0; k <= DECODE_WIDTH; k++) begin
      if (ib_pop_oh[k]) pop_cnt = IB_COUNT_W'(k);
    end
  end

  a_ibuf_count_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    ib_count <= IB_COUNT_W'(IDU_INST_BUFFER_SIZE))
    else $error("[SVA_FTQ] ib_count=%0d exceeds IDU_INST_BUFFER_SIZE=%0d", ib_count, IDU_INST_BUFFER_SIZE);

  a_ibuf_pop_oh: assert property (@(posedge clk) disable iff (!rst_n)
    $onehot(ib_pop_oh))
    else $error("[SVA_FTQ] ib_pop_oh=%b is not one-hot", ib_pop_oh);

  a_ibuf_no_push_overflow: assert property (@(posedge clk) disable iff (!rst_n)
    !queue_clear |-> ((int'(ib_count) + int'(push_cnt)) <= IDU_INST_BUFFER_SIZE))
    else $error("[SVA_FTQ] ibuf push overflow: ib_count=%0d + push_cnt=%0d > %0d",
                ib_count, push_cnt, IDU_INST_BUFFER_SIZE);

  a_ibuf_no_pop_underflow: assert property (@(posedge clk) disable iff (!rst_n)
    !queue_clear |-> (int'(pop_cnt) <= (int'(ib_count) + int'(push_cnt))))
    else $error("[SVA_FTQ] ibuf pop underflow: pop_cnt=%0d > ib_count=%0d + push_cnt=%0d",
                pop_cnt, ib_count, push_cnt);

  a_ibuf_nonempty_pop_bound: assert property (@(posedge clk) disable iff (!rst_n)
    (!queue_clear && (ib_count != '0)) |-> (pop_cnt <= ib_count))
    else $error("[SVA_FTQ] ibuf non-empty pop_cnt=%0d > ib_count=%0d", pop_cnt, ib_count);

  a_ibuf_clear_empty: assert property (@(posedge clk) disable iff (!rst_n)
    queue_clear |=> (ib_count == '0))
    else $error("[SVA_FTQ] ibuf not cleared to 0 after queue_clear (ib_count=%0d)", ib_count);

  for (genvar k = 1; k < DECODE_WIDTH; k++) begin : g_ib_pfx
    a_ibuf_fire_prefix: assert property (@(posedge clk) disable iff (!rst_n)
      idu_consume_fire[k] |-> idu_consume_fire[k - 1])
      else $error("[SVA_FTQ] idu_consume_fire=%b has hole at lane %0d", idu_consume_fire, k);
  end
  for (genvar k = 0; k < DECODE_WIDTH; k++) begin : g_ib_vld
    a_ibuf_fire_valid: assert property (@(posedge clk) disable iff (!rst_n)
      (!queue_clear && idu_consume_fire[k]) |-> ibuf2idu_valid[k])
      else $error("[SVA_FTQ] idu_consume_fire[%0d]=1 while ibuf2idu_valid[%0d]=0", k, k);
  end

  // ---- 3. ftq_pc write-port mutual exclusion invariants ----
  wire s2_wr_any = s2_wr_eff || sc_patch_eff;

  a_ftq_pc_s2_sc_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(s2_wr_eff && sc_patch_eff))
    else $error("[SVA_FTQ] ftq_pc s2_wr_eff and sc_patch_eff both active");

  a_ftq_pc_mispred_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(mispred_eff && (s0_wr_eff || s2_wr_any || pd_fire_eff)))
    else $error("[SVA_FTQ] ftq_pc frontend write active during mispred_eff");

  a_ftq_pc_flush_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(rob_bcast_flush && (s0_wr_eff || s2_wr_any || pd_fire_eff || mispred_eff)))
    else $error("[SVA_FTQ] ftq_pc writer active during rob_bcast_flush");

  a_ftq_pc_s0_s2_idx_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(s0_wr_eff && s2_wr_any && (s0_wr_idx == s2_wr_idx)))
    else $error("[SVA_FTQ] ftq_pc S0 and S2/S3 write collision at idx=%0d", s0_wr_idx);

  a_ftq_pc_s0_pd_idx_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(s0_wr_eff && pd_fire_eff && (s0_wr_idx == pd_ptr)))
    else $error("[SVA_FTQ] ftq_pc S0 and PD write collision at idx=%0d", s0_wr_idx);

  a_ftq_pc_s2_pd_idx_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(s2_wr_any && pd_fire_eff && (s2_wr_idx == pd_ptr)))
    else $error("[SVA_FTQ] ftq_pc S2/S3 and PD write collision at idx=%0d", s2_wr_idx);

  a_ftq_train_no_clobber: assert property (@(posedge clk) disable iff (!rst_n)
    !(train_active && s0_wr_eff && (s0_wr_idx == train_ptr)))
    else $error("[SVA_FTQ] S0 write clobbered active train_ptr=%0d", train_ptr);

  c_ftq_full:       cover property (@(posedge clk) disable iff (!rst_n) ftq_full);
  c_ftq_ibuf_full:  cover property (@(posedge clk) disable iff (!rst_n) ib_count == IB_COUNT_W'(IDU_INST_BUFFER_SIZE));
  c_ftq_sc_patch:   cover property (@(posedge clk) disable iff (!rst_n) sc_patch_eff);
  c_ftq_mispred:    cover property (@(posedge clk) disable iff (!rst_n) mispred_eff);

endmodule

// =========================================================================
// 2. BPU S3 Override / u_rf_rec / Flush Checker (bound to bpu)
// =========================================================================
module sva_bpu
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W;
  import bpu_types_pkg::FTB_RF_REC_W;
(
  input logic                    clk,
  input logic                    rst_n,
  input logic                    refetch,
  input logic                    rf_s0_go,
  input logic                    icache_read_valid,
  input logic                    s2_wr_req,
  input logic                    sc_patch_en,
  input logic                    override_valid,
  input logic [1:0]              override_squash_n,
  input logic                    d_valid,
  input logic                    s2_ovr,
  input logic                    s3_ovr_ff,
  input logic                    s0_late_rd,
  input logic                    r0_valid,
  input logic                    r1_valid,
  input logic                    r_s3_valid,
  input logic                    r_s3_ovr,
  input logic                    rf_valid,
  /* verilator lint_off UNUSEDSIGNAL */ // upper bits [FTB_BLK_ID_W-1:FTB_RF_REC_W] unused by 256-entry u_rf_rec
  input logic [FTB_BLK_ID_W-1:0] rf_blk,
  input logic                    next_rf_valid,
  input logic [FTB_BLK_ID_W-1:0] next_rf_blk,
  /* verilator lint_on UNUSEDSIGNAL */
  input logic                    pd_restore,
  input logic                    rep_ok
);

  // Track 1RW u_rf_rec pre-launch alignment
  logic                    prev_rf_v_q;
  logic [FTB_RF_REC_W-1:0] prev_rf_id_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      prev_rf_v_q  <= 1'b0;
      prev_rf_id_q <= '0;
    end else begin
      prev_rf_v_q  <= next_rf_valid;
      prev_rf_id_q <= next_rf_blk[FTB_RF_REC_W-1:0];
    end
  end

  a_bpu_rf_rec_prelaunch: assert property (@(posedge clk) disable iff (!rst_n)
    rf_valid |-> (prev_rf_v_q && (prev_rf_id_q == rf_blk[FTB_RF_REC_W-1:0])))
    else $error("[SVA_BPU] u_rf_rec 1RW pre-launch mismatch: prev_v=%0b prev_id=%0h rf_blk=%0h",
                prev_rf_v_q, prev_rf_id_q, rf_blk[FTB_RF_REC_W-1:0]);

  a_bpu_s2_sc_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(s2_wr_req && sc_patch_en))
    else $error("[SVA_BPU] s2_wr_req and sc_patch_en simultaneously asserted");

  a_bpu_s3_s2_ovr_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(sc_patch_en && s2_ovr))
    else $error("[SVA_BPU] sc_patch_en and s2_ovr simultaneously asserted");

  a_bpu_refetch_quiesce: assert property (@(posedge clk) disable iff (!rst_n)
    refetch |-> (!s2_wr_req && !sc_patch_en && !override_valid && (icache_read_valid == rf_s0_go)))
    else $error("[SVA_BPU] BPU output active during refetch (s2=%0b sc=%0b ovr=%0b ic=%0b rf_s0_go=%0b)",
                s2_wr_req, sc_patch_en, override_valid, icache_read_valid, rf_s0_go);

  a_bpu_ovr_no_issue: assert property (@(posedge clk) disable iff (!rst_n)
    override_valid |-> !icache_read_valid)
    else $error("[SVA_BPU] S0 icache_read_valid asserted during override_valid");

  a_bpu_squash_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    (override_squash_n <= 2'd2) && (override_valid || (override_squash_n == 2'd0)))
    else $error("[SVA_BPU] illegal override_squash_n=%0d (override_valid=%0b)",
                override_squash_n, override_valid);

  a_bpu_sc_patch_src: assert property (@(posedge clk) disable iff (!rst_n)
    sc_patch_en |-> (r_s3_valid && r_s3_ovr))
    else $error("[SVA_BPU] sc_patch_en fired without valid r_s3_ovr");

  a_bpu_s2_ovr_src: assert property (@(posedge clk) disable iff (!rst_n)
    s2_ovr |-> (!sc_patch_en && d_valid))
    else $error("[SVA_BPU] s2_ovr fired without d_valid or during sc_patch_en");

  a_bpu_s3_ovr_no_late_rd: assert property (@(posedge clk) disable iff (!rst_n)
    !(!refetch && s3_ovr_ff && s0_late_rd))
    else $error("[SVA_BPU] s0_late_rd asserted while s3_ovr_ff=1");

  a_bpu_refetch_flushes_pipe: assert property (@(posedge clk) disable iff (!rst_n)
    refetch |=> ((r0_valid == $past(rf_s0_go)) && !r1_valid))
    else $error("[SVA_BPU] refetch failed to flush r0/r1 pipeline stages (r0=%0b r1=%0b)", r0_valid, r1_valid);

  a_bpu_ovr_flushes_pipe: assert property (@(posedge clk) disable iff (!rst_n)
    override_valid |=> (!r0_valid && !r1_valid))
    else $error("[SVA_BPU] override failed to flush r0/r1 pipeline stages");

  a_bpu_pd_rep_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(pd_restore && rep_ok))
    else $error("[SVA_BPU] pd_restore and rep_ok simultaneously asserted");

  c_bpu_s2_ovr:     cover property (@(posedge clk) disable iff (!rst_n) s2_ovr);
  c_bpu_sc_patch:   cover property (@(posedge clk) disable iff (!rst_n) sc_patch_en);
  c_bpu_pd_restore: cover property (@(posedge clk) disable iff (!rst_n) pd_restore);
  c_bpu_rep_ok:     cover property (@(posedge clk) disable iff (!rst_n) rep_ok);
  c_bpu_rf_s0_go:   cover property (@(posedge clk) disable iff (!rst_n) rf_s0_go);

endmodule

/* verilator lint_on DECLFILENAME */
`endif
`default_nettype wire
