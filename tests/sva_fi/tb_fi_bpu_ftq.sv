`default_nettype none

module fi_tb
  import ttg_cfg_pkg::*;
  import ftq_ibuf_pkg::*;
  import bpu_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W;
(
  input logic clk,
  input logic rst_n
);
  int fault_id;
  initial begin
    fault_id = 0;
    void'($value$plusargs("FAULT=%d", fault_id));
  end

  int cyc;
  always_ff @(posedge clk) begin
    if (!rst_n) cyc <= 0;
    else        cyc <= cyc + 1;
  end

  // FTQ signals
  logic [FTQ_IDX_WIDTH-1:0] train_ptr, comm_ptr, pd_ptr, s2_ptr, ifu_ptr, bpu_ptr, s0_wr_idx, s2_wr_idx;
  logic                     ftq_full, train_active;
  logic                     s0_wr_eff, s2_wr_eff, sc_patch_eff, pd_fire_eff, mispred_eff, rob_bcast_flush;
  logic [IB_COUNT_W-1:0]    ib_count;
  logic [DECODE_WIDTH:0]    ib_pop_oh;
  logic [LANE_CNT_W-1:0]    push_cnt;
  logic                     queue_clear;
  logic [DECODE_WIDTH-1:0]  idu_consume_fire, ibuf2idu_valid;

  sva_ftq u_ftq (.*);

  // BPU signals
  logic                    refetch, icache_read_valid, s2_wr_req, sc_patch_en, override_valid;
  logic [1:0]              override_squash_n;
  logic                    d_valid, s2_ovr, s3_ovr_ff, s0_late_rd;
  logic                    r0_valid, r1_valid, r_s3_valid, r_s3_ovr;
  logic                    rf_valid, next_rf_valid, pd_restore, rep_ok;
  logic [FTB_BLK_ID_W-1:0] rf_blk, next_rf_blk;

  sva_bpu u_bpu (.*);

  always_comb begin
    // Valid circular 6-ptr order: train(2) <= comm(4) <= pd(6) <= s2(8) <= ifu(10) <= bpu(12)
    train_ptr = FTQ_IDX_WIDTH'(2);
    comm_ptr  = FTQ_IDX_WIDTH'(4);
    pd_ptr    = FTQ_IDX_WIDTH'(6);
    s2_ptr    = FTQ_IDX_WIDTH'(8);
    ifu_ptr   = FTQ_IDX_WIDTH'(10);
    bpu_ptr   = FTQ_IDX_WIDTH'(12);
    s0_wr_idx = bpu_ptr;
    s2_wr_idx = s2_ptr;
    ftq_full  = 1'b0;
    train_active    = 1'b1;
    s0_wr_eff       = 1'b0;
    s2_wr_eff       = 1'b0;
    sc_patch_eff    = 1'b0;
    pd_fire_eff     = 1'b0;
    mispred_eff     = 1'b0;
    rob_bcast_flush = 1'b0;
    ib_count        = IB_COUNT_W'(4);
    ib_pop_oh       = (DECODE_WIDTH + 1)'(1); // pop 0
    push_cnt        = '0;
    queue_clear     = 1'b0;
    idu_consume_fire = '0;
    ibuf2idu_valid   = '0;

    refetch           = 1'b0;
    icache_read_valid = 1'b0;
    s2_wr_req         = 1'b0;
    sc_patch_en       = 1'b0;
    override_valid    = 1'b0;
    override_squash_n = 2'd0;
    d_valid           = 1'b0;
    s2_ovr            = 1'b0;
    s3_ovr_ff         = 1'b0;
    s0_late_rd        = 1'b0;
    r0_valid          = 1'b0;
    r1_valid          = 1'b0;
    r_s3_valid        = 1'b0;
    r_s3_ovr          = 1'b0;
    rf_valid          = 1'b0;
    rf_blk            = '0;
    next_rf_valid     = 1'b0;
    next_rf_blk       = '0;
    pd_restore        = 1'b0;
    rep_ok            = 1'b0;

    if (fault_id == 1 && cyc == 6) begin
      // FAULT 1: 6-pointer cyclic ordering violated (pd_ptr behind comm_ptr!)
      pd_ptr = FTQ_IDX_WIDTH'(3);
    end else if (fault_id == 2 && cyc == 6) begin
      // FAULT 2: IBuf push overflow
      ib_count = IB_COUNT_W'(IDU_INST_BUFFER_SIZE - 2);
      push_cnt = LANE_CNT_W'(4);
    end else if (fault_id == 3 && cyc == 6) begin
      // FAULT 3: BPU s2_wr_req and sc_patch_en simultaneously asserted
      s2_wr_req   = 1'b1;
      sc_patch_en = 1'b1;
      r_s3_valid  = 1'b1;
      r_s3_ovr    = 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n && cyc == 15) $finish;
  end
endmodule
`default_nettype wire
