// Parameterized Full-AXI4 protocol compliance SVA checker for soc_top and chip_top buses.
// Checks:
//   1. AWVALID / WVALID / ARVALID / RVALID / BVALID payload stability while !READY
//   2. WLAST beat count == AWLEN + 1 (supports AW-before-W, W-before-AW, and simultaneous AW+W)
//   3. RLAST beat count == ARLEN + 1 (when HAS_RLAST=1, supports out-of-order/interleaved RIDs)
//   4. BVALID / RVALID never fire with 0 outstanding txns (no orphan response)
//   5. BID / RID match an active outstanding transaction ID; BVALID never beats WLAST
// Strictly guarded by `ifndef SYNTHESIS for zero synthesis impact.
`default_nettype none
`ifndef SYNTHESIS

module sva_axi_soc #(
  parameter int    DATA_W         = 256,
  parameter int    ADDR_W         = 32,
  parameter int    ID_W           = 6,
  parameter int    MAX_OUT        = 32,
  parameter bit    HAS_RLAST      = 1'b1,
  parameter bit    CHECK_R_STABLE = 1'b1,
  parameter bit    CHECK_B_STABLE = 1'b1,
  parameter string NAME           = "axi4"
) (
  input logic                clk,
  input logic                rst_n,
  // AR channel
  input logic                arvalid,
  input logic                arready,
  input logic [ID_W-1:0]     arid,
  input logic [ADDR_W-1:0]   araddr,
  input logic [7:0]          arlen,
  // R channel
  input logic                rvalid,
  input logic                rready,
  input logic [ID_W-1:0]     rid,
  input logic [DATA_W-1:0]   rdata,
  input logic                rlast,
  // AW channel
  input logic                awvalid,
  input logic                awready,
  input logic [ID_W-1:0]     awid,
  input logic [ADDR_W-1:0]   awaddr,
  input logic [7:0]          awlen,
  // W channel
  input logic                wvalid,
  input logic                wready,
  input logic [DATA_W-1:0]   wdata,
  input logic [DATA_W/8-1:0] wstrb,
  input logic                wlast,
  // B channel
  input logic                bvalid,
  input logic                bready,
  input logic [ID_W-1:0]     bid,
  input logic [1:0]          bresp
);

  localparam int IDX_W = $clog2(MAX_OUT);
  localparam int CNT_W = $clog2(MAX_OUT + 1);

  // =========================================================================
  // 1. AXI4 Channel VALID & Payload Stability While !READY
  // =========================================================================
  a_axi4_ar_stable: assert property (@(posedge clk) disable iff (!rst_n)
    (arvalid && !arready) |=> (arvalid && $stable(arid) && $stable(araddr) && $stable(arlen)))
    else $error("[SVA_AXI4][%s] AR channel unstable while !arready", NAME);

  a_axi4_aw_stable: assert property (@(posedge clk) disable iff (!rst_n)
    (awvalid && !awready) |=> (awvalid && $stable(awid) && $stable(awaddr) && $stable(awlen)))
    else $error("[SVA_AXI4][%s] AW channel unstable while !awready", NAME);

  a_axi4_w_stable: assert property (@(posedge clk) disable iff (!rst_n)
    (wvalid && !wready) |=> (wvalid && $stable(wdata) && $stable(wstrb) && $stable(wlast)))
    else $error("[SVA_AXI4][%s] W channel unstable while !wready", NAME);

  if (CHECK_R_STABLE) begin : g_r_stab
    a_axi4_r_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (rvalid && !rready) |=> (rvalid && $stable(rid) && $stable(rdata) && (!HAS_RLAST || $stable(rlast))))
      else $error("[SVA_AXI4][%s] R channel unstable while !rready", NAME);
  end

  if (CHECK_B_STABLE) begin : g_b_stab
    a_axi4_b_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (bvalid && !bready) |=> (bvalid && $stable(bid) && $stable(bresp)))
      else $error("[SVA_AXI4][%s] B channel unstable while !bready", NAME);
  end

  // =========================================================================
  // 2. Outstanding Read Tracker (R orphan, RID match, RLAST == ARLEN + 1)
  // =========================================================================
  wire ar_fire = arvalid && arready;
  wire r_fire  = rvalid  && rready;
  wire aw_fire = awvalid && awready;
  wire w_fire  = wvalid  && wready;
  wire b_fire  = bvalid  && bready;

  logic              rd_v_q   [MAX_OUT], rd_v_d   [MAX_OUT];
  logic [ID_W-1:0]   rd_id_q  [MAX_OUT], rd_id_d  [MAX_OUT];
  logic [8:0]        rd_rem_q [MAX_OUT], rd_rem_d [MAX_OUT];
  logic [CNT_W-1:0]  rd_cnt_q, rd_cnt_d;

  logic err_ar_ovf, err_r_orphan, err_r_id_miss, err_rlast_mismatch;

  always_comb begin
    logic             hit_v, slot_v, beat_done;
    logic [IDX_W-1:0] hit_i, slot_i;
    logic [CNT_W-1:0] cnt_n;

    hit_v = 1'b0; hit_i = '0; slot_v = 1'b0; slot_i = '0; beat_done = 1'b0;
    err_ar_ovf         = 1'b0;
    err_r_orphan       = 1'b0;
    err_r_id_miss      = 1'b0;
    err_rlast_mismatch = 1'b0;
    cnt_n              = rd_cnt_q;

    for (int i = 0; i < MAX_OUT; i++) begin
      rd_v_d[i]   = rd_v_q[i];
      rd_id_d[i]  = rd_id_q[i];
      rd_rem_d[i] = rd_rem_q[i];
    end

    if (rvalid) begin
      if (rd_cnt_q == '0) err_r_orphan = 1'b1;
      for (int i = 0; i < MAX_OUT; i++) begin
        if (!hit_v && rd_v_q[i] && (rd_id_q[i] == rid)) begin
          hit_v = 1'b1;
          hit_i = IDX_W'(i);
        end
      end
      if ((rd_cnt_q != '0) && !hit_v) err_r_id_miss = 1'b1;
      if (hit_v && HAS_RLAST && ((rd_rem_q[hit_i] == 9'd1) != rlast)) err_rlast_mismatch = 1'b1;
    end

    if (r_fire && hit_v) begin
      beat_done = HAS_RLAST ? rlast : (rd_rem_q[hit_i] == 9'd1);
      if (beat_done) begin
        cnt_n = cnt_n - CNT_W'(1);
        for (int i = 0; i < MAX_OUT - 1; i++) begin
          if (IDX_W'(i) >= hit_i) begin
            rd_v_d[i]   = rd_v_q[i + 1];
            rd_id_d[i]  = rd_id_q[i + 1];
            rd_rem_d[i] = rd_rem_q[i + 1];
          end
        end
        rd_v_d[MAX_OUT - 1] = 1'b0;
      end else begin
        rd_rem_d[hit_i] = rd_rem_q[hit_i] - 9'd1;
      end
    end

    if (ar_fire) begin
      for (int i = 0; i < MAX_OUT; i++) begin
        if (!slot_v && !rd_v_d[i]) begin
          slot_v = 1'b1;
          slot_i = IDX_W'(i);
        end
      end
      if (!slot_v) begin
        err_ar_ovf = 1'b1;
      end else begin
        rd_v_d[slot_i]   = 1'b1;
        rd_id_d[slot_i]  = arid;
        rd_rem_d[slot_i] = 9'(arlen) + 9'd1;
        cnt_n            = cnt_n + CNT_W'(1);
      end
    end
    rd_cnt_d = cnt_n;
  end

  // =========================================================================
  // 3. Outstanding Write & B Tracker (WLAST == AWLEN + 1, B orphan, BID match)
  // =========================================================================
  logic [8:0]       aw_wlen_q [MAX_OUT], aw_wlen_d [MAX_OUT];
  logic [CNT_W-1:0] aw_wcnt_q, aw_wcnt_d;
  logic [8:0]       w_early_q [MAX_OUT], w_early_d [MAX_OUT];
  logic [CNT_W-1:0] w_early_cnt_q, w_early_cnt_d;
  logic [8:0]       w_cur_beats_q, w_cur_beats_d;
  logic [CNT_W-1:0] wlast_pend_q, wlast_pend_d;

  logic             b_v_q  [MAX_OUT], b_v_d  [MAX_OUT];
  logic [ID_W-1:0]  b_id_q [MAX_OUT], b_id_d [MAX_OUT];
  logic [CNT_W-1:0] b_cnt_q, b_cnt_d;

  logic err_aw_ovf, err_wlast_mismatch, err_we_mismatch, err_b_orphan, err_b_id_miss, err_b_early;

  always_comb begin
    logic             bs_v, bh_v;
    logic [IDX_W-1:0] bs_i, bh_i;
    logic [CNT_W-1:0] awc, wec, bcn;
    logic [8:0]       nb, exp_l;

    bs_v = 1'b0; bs_i = '0; bh_v = 1'b0; bh_i = '0;
    err_aw_ovf         = 1'b0;
    err_wlast_mismatch = 1'b0;
    err_we_mismatch    = 1'b0;
    err_b_orphan       = 1'b0;
    err_b_id_miss      = 1'b0;
    err_b_early        = 1'b0;

    awc           = aw_wcnt_q;
    wec           = w_early_cnt_q;
    bcn           = b_cnt_q;
    w_cur_beats_d = w_cur_beats_q;
    nb            = w_cur_beats_q + 9'd1;
    exp_l         = 9'd0;

    for (int i = 0; i < MAX_OUT; i++) begin
      aw_wlen_d[i] = aw_wlen_q[i];
      w_early_d[i] = w_early_q[i];
      b_v_d[i]     = b_v_q[i];
      b_id_d[i]    = b_id_q[i];
    end

    if (bvalid) begin
      if (b_cnt_q == '0) err_b_orphan = 1'b1;
      for (int i = 0; i < MAX_OUT; i++) begin
        if (!bh_v && b_v_q[i] && (b_id_q[i] == bid)) begin
          bh_v = 1'b1;
          bh_i = IDX_W'(i);
        end
      end
      if ((b_cnt_q != '0) && !bh_v) err_b_id_miss = 1'b1;
      if (b_fire && (wlast_pend_q == '0) && !(w_fire && wlast)) err_b_early = 1'b1;
    end

    if (b_fire && bh_v) begin
      b_v_d[bh_i] = 1'b0;
      bcn         = bcn - CNT_W'(1);
    end

    if (aw_fire) begin
      for (int i = 0; i < MAX_OUT; i++) begin
        if (!bs_v && !b_v_d[i]) begin
          bs_v = 1'b1;
          bs_i = IDX_W'(i);
        end
      end
      if (!bs_v) begin
        err_aw_ovf = 1'b1;
      end else begin
        b_v_d[bs_i]  = 1'b1;
        b_id_d[bs_i] = awid;
        bcn          = bcn + CNT_W'(1);
      end
      if (wec != '0) begin
        err_we_mismatch = (w_early_q[0] != (9'(awlen) + 9'd1));
        for (int i = 0; i < MAX_OUT - 1; i++) w_early_d[i] = w_early_q[i + 1];
        wec = wec - CNT_W'(1);
      end else if (awc < CNT_W'(MAX_OUT)) begin
        aw_wlen_d[awc[IDX_W-1:0]] = 9'(awlen) + 9'd1;
        awc = awc + CNT_W'(1);
      end
    end

    if (w_fire) begin
      if (wlast) begin
        w_cur_beats_d = 9'd0;
        if (awc != '0) begin
          exp_l = (aw_wcnt_q != '0) ? aw_wlen_q[0] : (9'(awlen) + 9'd1);
          err_wlast_mismatch = (nb != exp_l);
          for (int i = 0; i < MAX_OUT - 1; i++) aw_wlen_d[i] = aw_wlen_d[i + 1];
          awc = awc - CNT_W'(1);
        end else if (wec < CNT_W'(MAX_OUT)) begin
          w_early_d[wec[IDX_W-1:0]] = nb;
          wec = wec + CNT_W'(1);
        end
      end else begin
        w_cur_beats_d = nb;
      end
    end

    aw_wcnt_d     = awc;
    w_early_cnt_d = wec;
    b_cnt_d       = bcn;
    wlast_pend_d  = wlast_pend_q + CNT_W'(w_fire && wlast) - CNT_W'(b_fire && bh_v);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_cnt_q      <= '0;
      aw_wcnt_q     <= '0;
      w_early_cnt_q <= '0;
      w_cur_beats_q <= 9'd0;
      wlast_pend_q  <= '0;
      b_cnt_q       <= '0;
      for (int i = 0; i < MAX_OUT; i++) begin
        rd_v_q[i]    <= 1'b0; rd_id_q[i]  <= '0; rd_rem_q[i] <= 9'd0;
        b_v_q[i]     <= 1'b0; b_id_q[i]   <= '0;
        aw_wlen_q[i] <= 9'd0; w_early_q[i] <= 9'd0;
      end
    end else begin
      rd_cnt_q      <= rd_cnt_d;
      aw_wcnt_q     <= aw_wcnt_d;
      w_early_cnt_q <= w_early_cnt_d;
      w_cur_beats_q <= w_cur_beats_d;
      wlast_pend_q  <= wlast_pend_d;
      b_cnt_q       <= b_cnt_d;
      for (int i = 0; i < MAX_OUT; i++) begin
        rd_v_q[i]    <= rd_v_d[i];    rd_id_q[i]  <= rd_id_d[i];   rd_rem_q[i] <= rd_rem_d[i];
        b_v_q[i]     <= b_v_d[i];     b_id_q[i]   <= b_id_d[i];
        aw_wlen_q[i] <= aw_wlen_d[i]; w_early_q[i] <= w_early_d[i];
      end
    end
  end

  // =========================================================================
  // 4. Protocol Assertions
  // =========================================================================
  a_axi4_ar_ovf: assert property (@(posedge clk) disable iff (!rst_n) !err_ar_ovf)
    else $error("[SVA_AXI4][%s] read tracker overflow (>%0d outstanding)", NAME, MAX_OUT);

  a_axi4_r_no_orphan: assert property (@(posedge clk) disable iff (!rst_n) !err_r_orphan)
    else $error("[SVA_AXI4][%s] orphan RVALID with 0 outstanding reads (RID=%0d)", NAME, rid);

  a_axi4_r_id_match: assert property (@(posedge clk) disable iff (!rst_n) !err_r_id_miss)
    else $error("[SVA_AXI4][%s] RID=%0d does not match any active ARID", NAME, rid);

  a_axi4_rlast_match: assert property (@(posedge clk) disable iff (!rst_n) !err_rlast_mismatch)
    else $error("[SVA_AXI4][%s] RLAST=%0b beat count != ARLEN+1 for RID=%0d", NAME, rlast, rid);

  a_axi4_aw_ovf: assert property (@(posedge clk) disable iff (!rst_n) !err_aw_ovf)
    else $error("[SVA_AXI4][%s] write tracker overflow (>%0d outstanding)", NAME, MAX_OUT);

  a_axi4_wlast_match: assert property (@(posedge clk) disable iff (!rst_n) !err_wlast_mismatch && !err_we_mismatch)
    else $error("[SVA_AXI4][%s] WLAST beat count != AWLEN+1", NAME);

  a_axi4_b_no_orphan: assert property (@(posedge clk) disable iff (!rst_n) !err_b_orphan)
    else $error("[SVA_AXI4][%s] orphan BVALID with 0 outstanding writes (BID=%0d)", NAME, bid);

  a_axi4_b_id_match: assert property (@(posedge clk) disable iff (!rst_n) !err_b_id_miss)
    else $error("[SVA_AXI4][%s] BID=%0d does not match any active AWID", NAME, bid);

  a_axi4_b_after_wlast: assert property (@(posedge clk) disable iff (!rst_n) !err_b_early)
    else $error("[SVA_AXI4][%s] BVALID handshake before WLAST completed (BID=%0d)", NAME, bid);

  // ---- Functional coverage ----
  c_axi4_ar_hs:    cover property (@(posedge clk) disable iff (!rst_n) ar_fire);
  c_axi4_r_last:   cover property (@(posedge clk) disable iff (!rst_n) r_fire && (!HAS_RLAST || rlast));
  c_axi4_aw_hs:    cover property (@(posedge clk) disable iff (!rst_n) aw_fire);
  c_axi4_w_last:   cover property (@(posedge clk) disable iff (!rst_n) w_fire && wlast);
  c_axi4_b_hs:     cover property (@(posedge clk) disable iff (!rst_n) b_fire);

endmodule

`endif
`default_nettype wire
