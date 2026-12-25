`default_nettype none

module fi_tb
  import l2_pkg::*;
  import l3_pkg::*;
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

  // L2 bank signals
  logic                                l2_s2_exec;
  l2_op_e                              l2_s2_kind;
  logic [L2_MSHR_W-1:0]                l2_s2_mshr_slot;
  logic [L2_WAYS-1:0]                  l2_s2_hit_vec;
  l2_mshr_st_e [L2_MSHR_N-1:0]         l2_mshr_state;
  logic [L2_MSHR_N-1:0][L2_LINE_W-1:0] l2_mshr_line;
  logic [L2_MSHR_N-1:0]                l2_mshr_stale_drop, l2_mshr_is_bypass;
  logic [L2_MSHR_N-1:0][3:0]           l2_mshr_waiter_cnt;
  logic [L2_MSHR_N-1:0][1:0]           l2_mshr_beats_done;
  l2_vqd_st_e  [L2_VQD_N-1:0]          l2_vqd_state;
  logic                                l2_s3_mshr_alloc_v, l2_s3_vqd_alloc_v, l2_dn_r_hs, l2_dn_b_hs;
  logic [L2_MSHR_W-1:0]                l2_s3_mshr_alloc_idx, l2_dn_r_slot;
  logic [L2_VQD_W-1:0]                 l2_s3_vqd_alloc_idx, l2_dn_b_slot;
  logic [3:0]                          l2_ptw_cnt, l2_rd_cnt, l2_pf_cnt;
  logic [2:0]                          l2_wr_cnt;
  logic [4:0]                          l2_rout_cnt;

  sva_l2_bank #(.WATCHDOG_CYC(12)) u_l2 (
    .clk, .rst_n, .bank_id_i(L2_BANK_W'(0)),
    .s2_exec(l2_s2_exec), .s2_kind(l2_s2_kind), .s2_mshr_slot(l2_s2_mshr_slot), .s2_hit_vec(l2_s2_hit_vec),
    .mshr_state(l2_mshr_state), .mshr_line(l2_mshr_line), .mshr_stale_drop(l2_mshr_stale_drop),
    .mshr_is_bypass(l2_mshr_is_bypass), .mshr_waiter_cnt(l2_mshr_waiter_cnt), .mshr_beats_done(l2_mshr_beats_done),
    .vqd_state(l2_vqd_state), .s3_mshr_alloc_v(l2_s3_mshr_alloc_v), .s3_mshr_alloc_idx(l2_s3_mshr_alloc_idx),
    .s3_vqd_alloc_v(l2_s3_vqd_alloc_v), .s3_vqd_alloc_idx(l2_s3_vqd_alloc_idx),
    .dn_r_hs(l2_dn_r_hs), .dn_r_slot(l2_dn_r_slot), .dn_b_hs(l2_dn_b_hs), .dn_b_slot(l2_dn_b_slot),
    .ptw_cnt_q(l2_ptw_cnt), .rd_cnt_q(l2_rd_cnt), .wr_cnt_q(l2_wr_cnt),
    .pf_cnt_q(l2_pf_cnt), .rout_cnt_q(l2_rout_cnt)
  );

  // L3 slice signals
  logic                                l3_s3_exec;
  l3_op_e                              l3_s3_kind;
  logic [L3_MSHR_W-1:0]                l3_s3_mshr_slot;
  logic [L3_WAYS-1:0]                  l3_s3_hit_vec;
  l3_mshr_st_e [L3_MSHR_N-1:0]         l3_mshr_state;
  logic [L3_MSHR_N-1:0][L3_LINE_W-1:0] l3_mshr_line;
  logic [L3_MSHR_N-1:0]                l3_mshr_stale_drop, l3_mshr_is_bypass;
  logic [L3_MSHR_N-1:0][2:0]           l3_mshr_waiter_cnt;
  logic [L3_MSHR_N-1:0][1:0]           l3_mshr_beats_done;
  l3_vqd_st_e  [L3_VQD_N-1:0]          l3_vqd_state;
  logic                                l3_s3_mshr_alloc_v, l3_s3_vqd_alloc_v, l3_dn_r_hs, l3_dn_b_hs;
  logic [L3_MSHR_W-1:0]                l3_s3_mshr_alloc_idx, l3_dn_r_slot;
  logic [L3_VQD_W-1:0]                 l3_s3_vqd_alloc_idx, l3_dn_b_slot;
  logic [3:0]                          l3_rd_cnt, l3_wr_cnt, l3_pf_cnt;
  logic [4:0]                          l3_rout_cnt;

  sva_l3_slice #(.WATCHDOG_CYC(12)) u_l3 (
    .clk, .rst_n, .slice_id_i(L3_SLICE_W'(0)),
    .s3_exec(l3_s3_exec), .s3_kind(l3_s3_kind), .s3_mshr_slot(l3_s3_mshr_slot), .s3_hit_vec(l3_s3_hit_vec),
    .mshr_state(l3_mshr_state), .mshr_line(l3_mshr_line), .mshr_stale_drop(l3_mshr_stale_drop),
    .mshr_is_bypass(l3_mshr_is_bypass), .mshr_waiter_cnt(l3_mshr_waiter_cnt), .mshr_beats_done(l3_mshr_beats_done),
    .vqd_state(l3_vqd_state), .s3_mshr_alloc_v(l3_s3_mshr_alloc_v), .s3_mshr_alloc_idx(l3_s3_mshr_alloc_idx),
    .s3_vqd_alloc_v(l3_s3_vqd_alloc_v), .s3_vqd_alloc_idx(l3_s3_vqd_alloc_idx),
    .dn_r_hs(l3_dn_r_hs), .dn_r_slot(l3_dn_r_slot), .dn_b_hs(l3_dn_b_hs), .dn_b_slot(l3_dn_b_slot),
    .rd_cnt_q(l3_rd_cnt), .wr_cnt_q(l3_wr_cnt), .pf_cnt_q(l3_pf_cnt), .rout_cnt_q(l3_rout_cnt)
  );

  // L2 <-> L3 coherence signals
  logic       up_arvalid, up_arready, up_rvalid, up_rready, up_rlast;
  logic       up_awvalid, up_awready, up_bvalid, up_bready;
  logic [5:0] up_arid, up_rid, up_awid, up_bid;
  logic       d_arvalid, d_arready, d_rvalid, d_rready, d_awvalid, d_awready, d_bvalid, d_bready;
  logic [5:0] d_arid, d_rid, d_awid, d_bid;
  logic [7:0] d_arlen;

  sva_l2_l3_coh u_coh (
    .clk, .rst_n,
    .up_arvalid, .up_arready, .up_arid, .up_rvalid, .up_rready, .up_rid, .up_rlast,
    .up_awvalid, .up_awready, .up_awid, .up_bvalid, .up_bready, .up_bid,
    .up_ar_cnt_q(4'd0), .up_aw_cnt_q(4'd0), .up_w_cnt_q(5'd0), .up_r_cnt_q(5'd0), .up_b_cnt_q(5'd0),
    .d_arvalid, .d_arready, .d_arid, .d_arlen, .d_rvalid, .d_rready, .d_rid,
    .d_awvalid, .d_awready, .d_awid, .d_bvalid, .d_bready, .d_bid
  );

  always_comb begin
    l2_s2_exec = 1'b0; l2_s2_kind = OP_DEMAND_RD; l2_s2_mshr_slot = '0; l2_s2_hit_vec = '0;
    for (int i = 0; i < L2_MSHR_N; i++) begin
      l2_mshr_state[i]      = MS_FREE;
      l2_mshr_line[i]       = L2_LINE_W'(i + 1);
      l2_mshr_stale_drop[i] = 1'b0;
      l2_mshr_is_bypass[i]  = 1'b0;
      l2_mshr_waiter_cnt[i] = 4'd0;
      l2_mshr_beats_done[i] = 2'd0;
    end
    for (int v = 0; v < L2_VQD_N; v++) l2_vqd_state[v] = VQ_FREE;
    l2_s3_mshr_alloc_v = 1'b0; l2_s3_mshr_alloc_idx = '0;
    l2_s3_vqd_alloc_v  = 1'b0; l2_s3_vqd_alloc_idx  = '0;
    l2_dn_r_hs = 1'b0; l2_dn_r_slot = '0; l2_dn_b_hs = 1'b0; l2_dn_b_slot = '0;
    l2_ptw_cnt = '0; l2_rd_cnt = '0; l2_wr_cnt = '0; l2_pf_cnt = '0; l2_rout_cnt = '0;

    l3_s3_exec = 1'b0; l3_s3_kind = L3_OP_DEMAND_RD; l3_s3_mshr_slot = '0; l3_s3_hit_vec = '0;
    for (int i = 0; i < L3_MSHR_N; i++) begin
      l3_mshr_state[i]      = L3_MS_FREE;
      l3_mshr_line[i]       = L3_LINE_W'(i + 1);
      l3_mshr_stale_drop[i] = 1'b0;
      l3_mshr_is_bypass[i]  = 1'b0;
      l3_mshr_waiter_cnt[i] = 3'd0;
      l3_mshr_beats_done[i] = 2'd0;
    end
    for (int v = 0; v < L3_VQD_N; v++) l3_vqd_state[v] = L3_VQ_FREE;
    l3_s3_mshr_alloc_v = 1'b0; l3_s3_mshr_alloc_idx = '0;
    l3_s3_vqd_alloc_v  = 1'b0; l3_s3_vqd_alloc_idx  = '0;
    l3_dn_r_hs = 1'b0; l3_dn_r_slot = '0; l3_dn_b_hs = 1'b0; l3_dn_b_slot = '0;
    l3_rd_cnt = '0; l3_wr_cnt = '0; l3_pf_cnt = '0; l3_rout_cnt = '0;

    up_arvalid = 1'b0; up_arready = 1'b1; up_arid = 6'd3;
    up_rvalid  = 1'b0; up_rready  = 1'b1; up_rid  = 6'd3; up_rlast = 1'b0;
    up_awvalid = 1'b0; up_awready = 1'b1; up_awid = 6'd4;
    up_bvalid  = 1'b0; up_bready  = 1'b1; up_bid  = 6'd4;
    d_arvalid  = 1'b0; d_arready  = 1'b1; d_arid  = 6'd0; d_arlen  = 8'd1;
    d_rvalid   = 1'b0; d_rready   = 1'b1; d_rid   = 6'd0;
    d_awvalid  = 1'b0; d_awready  = 1'b1; d_awid  = 6'd0;
    d_bvalid   = 1'b0; d_bready   = 1'b1; d_bid   = 6'd0;

    // Clean baseline transaction: AR at cyc 4, R beats at cyc 6..7
    if (cyc == 4) begin up_arvalid = 1'b1; up_arid = 6'd5; end
    if (cyc == 6) begin up_rvalid  = 1'b1; up_rid  = 6'd5; up_rlast = 1'b0; end
    if (cyc == 7) begin up_rvalid  = 1'b1; up_rid  = 6'd5; up_rlast = 1'b1; end

    if (fault_id == 1 && cyc == 10) begin
      // FAULT 1: L2 duplicate tag way hit
      l2_s2_exec    = 1'b1;
      l2_s2_hit_vec = L2_WAYS'(8'b0000_0011);
    end else if (fault_id == 2 && cyc == 10) begin
      // FAULT 2: L3 duplicate active MSHR line
      l3_mshr_state[0] = L3_MS_WAIT_R;
      l3_mshr_state[2] = L3_MS_WAIT_R;
      l3_mshr_line[0]  = L3_LINE_W'(26'h3CAFE);
      l3_mshr_line[2]  = L3_LINE_W'(26'h3CAFE);
    end else if (fault_id == 3 && cyc == 10) begin
      // FAULT 3: L2<->L3 orphan R beat (no active ARID=7)
      up_rvalid = 1'b1;
      up_rready = 1'b1;
      up_rid    = 6'd7;
      up_rlast  = 1'b1;
    end else if (fault_id == 4 && cyc >= 5) begin
      // FAULT 4: L2 MSHR[0] stuck in MS_WAIT_R past WATCHDOG_CYC=12
      l2_mshr_state[0] = MS_WAIT_R;
      l2_mshr_line[0]  = L2_LINE_W'(26'hDEAD);
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n && cyc == 30) $finish;
  end
endmodule
`default_nettype wire
