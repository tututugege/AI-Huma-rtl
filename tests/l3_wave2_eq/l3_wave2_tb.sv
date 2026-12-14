`default_nettype none
// Directed + Randomized Verification Testbench for L3 Wave-2 (l3_cache + 4x l3_slice):
// - P0-3a: 4-quadrant 4:1 Data readback (ways 0..15 across Q0..Q3) + 2-cycle ev_cap dirty eviction capture
// - P0-3b: Top-level l3_cache <-> l3_slice 1-cycle Reg-Slice (req +1c, resp +1c -> 13c empty L3 hit)
// - P0-3c: MASK_W=1 with BYPASS_WR Clean-Invalidate & Dirty 4-cycle RMW (low/high 32B & 2-beat partial)
// - HotTagSkip: skip redundant Tag write on DEMAND_RD hit when rrpv==0 && pf==0
// - P1 .LS: >=64-cycle idle hysteresis Light Sleep + >=4-cycle early wakeup SVA (incl. >80c DDR miss)
module l3_wave2_tb
  import l3_pkg::*;
  import ttg_sram_pkg::*;
#(
  parameter int RAND_OPS = 2500
);
  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                     rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;

  // Upstream AXI4 Slave port
  logic         up_arvalid;
  logic [5:0]   up_arid;
  logic [31:0]  up_araddr;
  logic [7:0]   up_arlen;
  logic         up_rready;
  logic         up_awvalid;
  logic [5:0]   up_awid;
  logic [31:0]  up_awaddr;
  logic [7:0]   up_awlen;
  logic         up_wvalid;
  logic [255:0] up_wdata;
  logic [31:0]  up_wstrb;
  logic         up_wlast;
  logic         up_bready;

  logic         up_arready;
  logic         up_rvalid;
  logic [5:0]   up_rid;
  logic [255:0] up_rdata;
  logic         up_rlast;
  logic         up_awready;
  logic         up_wready;
  logic         up_bvalid;
  logic [5:0]   up_bid;
  logic [1:0]   up_bresp;

  // Downstream AXI4 Master port
  logic         d_arready;
  logic         d_rvalid;
  logic [5:0]   d_rid;
  logic [255:0] d_rdata;
  logic         d_awready;
  logic         d_wready;
  logic         d_bvalid;
  logic [5:0]   d_bid;
  logic [1:0]   d_bresp;

  logic         d_arvalid;
  logic [5:0]   d_arid;
  logic [31:0]  d_araddr;
  logic [7:0]   d_arlen;
  logic         d_rready;
  logic         d_awvalid;
  logic [5:0]   d_awid;
  logic [31:0]  d_awaddr;
  logic [7:0]   d_awlen;
  logic         d_wvalid;
  logic [255:0] d_wdata;
  logic [31:0]  d_wstrb;
  logic         d_wlast;
  logic         d_bready;

  l3_cache u_dut (
    .clk         (clk),
    .rst_n       (rst_n),
    .rst_sw_addr (rst_sw_addr),
    .up_arvalid  (up_arvalid),
    .up_arid     (up_arid),
    .up_araddr   (up_araddr),
    .up_arlen    (up_arlen),
    .up_rready   (up_rready),
    .up_awvalid  (up_awvalid),
    .up_awid     (up_awid),
    .up_awaddr   (up_awaddr),
    .up_awlen    (up_awlen),
    .up_wvalid   (up_wvalid),
    .up_wdata    (up_wdata),
    .up_wstrb    (up_wstrb),
    .up_wlast    (up_wlast),
    .up_bready   (up_bready),
    .up_arready  (up_arready),
    .up_rvalid   (up_rvalid),
    .up_rid      (up_rid),
    .up_rdata    (up_rdata),
    .up_rlast    (up_rlast),
    .up_awready  (up_awready),
    .up_wready   (up_wready),
    .up_bvalid   (up_bvalid),
    .up_bid      (up_bid),
    .up_bresp    (up_bresp),
    .d_arready   (d_arready),
    .d_rvalid    (d_rvalid),
    .d_rid       (d_rid),
    .d_rdata     (d_rdata),
    .d_awready   (d_awready),
    .d_wready    (d_wready),
    .d_bvalid    (d_bvalid),
    .d_bid       (d_bid),
    .d_bresp     (d_bresp),
    .d_arvalid   (d_arvalid),
    .d_arid      (d_arid),
    .d_araddr    (d_araddr),
    .d_arlen     (d_arlen),
    .d_rready    (d_rready),
    .d_awvalid   (d_awvalid),
    .d_awid      (d_awid),
    .d_awaddr    (d_awaddr),
    .d_awlen     (d_awlen),
    .d_wvalid    (d_wvalid),
    .d_wdata     (d_wdata),
    .d_wstrb     (d_wstrb),
    .d_wlast     (d_wlast),
    .d_bready    (d_bready)
  );

  // =========================================================================
  // Backing DDR Memory + Golden Shadow Memory (byte-addressable over test region)
  // Address range: 0x8000_0000 + [tag: 0..63][set: 0..1][slice: 0..3][off: 0..63]
  // Index: line_key = addr[31:6] -> associative array of 64B lines
  // =========================================================================
  logic [511:0] ddr_mem    [int unsigned];
  logic [511:0] golden_mem [int unsigned];

  function automatic logic [511:0] init_line_pattern(input int unsigned line_idx);
    logic [511:0] pat;
    for (int w = 0; w < 16; w++) begin
      pat[w*32 +: 32] = 32'hA500_0000 ^ (line_idx * 32'h0101_0007) ^ (32'(w) * 32'h1111_0013);
    end
    return pat;
  endfunction

  function automatic logic [511:0] ddr_read_line(input logic [31:0] addr);
    int unsigned ln = addr[31:6];
    if (!ddr_mem.exists(ln)) ddr_mem[ln] = init_line_pattern(ln);
    return ddr_mem[ln];
  endfunction

  function automatic logic [511:0] golden_read_line(input logic [31:0] addr);
    int unsigned ln = addr[31:6];
    if (!golden_mem.exists(ln)) golden_mem[ln] = init_line_pattern(ln);
    return golden_mem[ln];
  endfunction

  function automatic void merge_mem(
    ref logic [511:0] mem_arr [int unsigned],
    input logic [31:0] addr,
    input logic [7:0]  len,
    input logic [511:0] wdata,
    input logic [63:0]  wstrb
  );
    int unsigned ln = addr[31:6];
    logic [511:0] cur;
    logic [511:0] eff_d;
    logic [63:0]  eff_s;
    if (!mem_arr.exists(ln)) cur = init_line_pattern(ln);
    else                     cur = mem_arr[ln];
    if ((len == 8'd0) && addr[5]) begin
      eff_d = {wdata[255:0], 256'd0};
      eff_s = {wstrb[31:0], 32'd0};
    end else begin
      eff_d = wdata;
      eff_s = (len == 8'd0) ? {32'd0, wstrb[31:0]} : wstrb;
    end
    for (int b = 0; b < 64; b++) begin
      if (eff_s[b]) cur[b*8 +: 8] = eff_d[b*8 +: 8];
    end
    mem_arr[ln] = cur;
  endfunction

  // =========================================================================
  // Downstream DDR Slave Responder (configurable latency & random backpressure)
  // =========================================================================
  typedef struct {
    logic [5:0]   id;
    logic [31:0]  addr;
    logic [7:0]   len;
    int           rem_cyc;
    int           beat;
    logic [511:0] rdata;
  } ddr_rd_t;

  typedef struct {
    logic [5:0]  id;
    int          rem_cyc;
  } ddr_b_t;

  ddr_rd_t ddr_rd_q[$];
  ddr_b_t  ddr_b_q[$];
  bit      ddr_w_act;
  logic [5:0]   ddr_aw_id;
  logic [31:0]  ddr_aw_addr;
  logic [7:0]   ddr_aw_len;
  int           ddr_w_beat;
  logic [511:0] ddr_w_buf;
  logic [63:0]  ddr_w_strb;

  int ddr_rd_lat_cfg = 4;
  int ddr_wr_lat_cfg = 3;
  bit ddr_rand_bp    = 1'b0;
  int unsigned rng_s = 32'h1357_9BDF;
  int ddr_ar_cnt     = 0;
  int ddr_aw_cnt     = 0;
  int ddr_evict_cnt  = 0;

  function automatic int unsigned next_rng();
    rng_s = rng_s ^ (rng_s << 13);
    rng_s = rng_s ^ (rng_s >> 17);
    rng_s = rng_s ^ (rng_s << 5);
    return rng_s;
  endfunction

  // Telemetry monitors (for coverage verification)
  int cyc_cnt          = 0;
  int cov_hot_skip     = 0;
  int cov_cold_tagwr   = 0;
  int cov_ev_cap1      = 0;
  int cov_ev_cap2      = 0;
  int cov_rmw_states   = 0; // bitmask of observed RMW states
  int cov_ls_high      = 0;
  int cov_ls_wake      = 0;
  bit prev_ls0         = 1'b0;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ddr_rd_q.delete();
      ddr_b_q.delete();
      ddr_w_act   <= 1'b0;
      ddr_w_beat  <= 0;
      d_arready   <= 1'b1;
      d_awready   <= 1'b1;
      d_wready    <= 1'b0;
      d_rvalid    <= 1'b0;
      d_rid       <= '0;
      d_rdata     <= '0;
      d_bvalid    <= 1'b0;
      d_bid       <= '0;
      d_bresp     <= 2'd0;
      prev_ls0    <= 1'b0;
    end else begin
      cyc_cnt <= cyc_cnt + 1;

      // Coverage sampling on slice 0
      if (u_dut.g_slice[0].u_slice.s3_exec &&
          (u_dut.g_slice[0].u_slice.s3_q.kind == L3_OP_DEMAND_RD) &&
          u_dut.g_slice[0].u_slice.s3_hit_any) begin
        if (u_dut.g_slice[0].u_slice.s3_tag_wr_en) cov_cold_tagwr <= cov_cold_tagwr + 1;
        else                                       cov_hot_skip   <= cov_hot_skip + 1;
      end
      if (u_dut.g_slice[0].u_slice.ev_cap1_v_q) cov_ev_cap1 <= cov_ev_cap1 + 1;
      if (u_dut.g_slice[0].u_slice.ev_cap2_v_q) cov_ev_cap2 <= cov_ev_cap2 + 1;
      if (u_dut.g_slice[0].u_slice.ev_st_q == L3_EV_RMW_RD)   cov_rmw_states <= cov_rmw_states | 1;
      if (u_dut.g_slice[0].u_slice.ev_st_q == L3_EV_RMW_HOLD) cov_rmw_states <= cov_rmw_states | 2;
      if (u_dut.g_slice[0].u_slice.ev_st_q == L3_EV_RMW_CAP)  cov_rmw_states <= cov_rmw_states | 4;
      if (u_dut.g_slice[0].u_slice.ev_st_q == L3_EV_RMW_WR)   cov_rmw_states <= cov_rmw_states | 8;
      if (u_dut.g_slice[0].u_slice.data_ls_q) cov_ls_high <= cov_ls_high + 1;
      if (prev_ls0 && !u_dut.g_slice[0].u_slice.data_ls_q) cov_ls_wake <= cov_ls_wake + 1;
      prev_ls0 <= u_dut.g_slice[0].u_slice.data_ls_q;

      // Accept downstream AR
      if (d_arvalid && d_arready) begin
        ddr_rd_t req;
        req.id      = d_arid;
        req.addr    = d_araddr;
        req.len     = d_arlen;
        req.rem_cyc = ddr_rd_lat_cfg;
        req.beat    = 0;
        req.rdata   = ddr_read_line(d_araddr);
        ddr_rd_q.push_back(req);
        ddr_ar_cnt <= ddr_ar_cnt + 1;
      end

      // Accept downstream AW
      if (d_awvalid && d_awready) begin
        ddr_w_act   <= 1'b1;
        ddr_aw_id   <= d_awid;
        ddr_aw_addr <= d_awaddr;
        ddr_aw_len  <= d_awlen;
        ddr_w_beat  <= 0;
        ddr_w_buf   <= '0;
        ddr_w_strb  <= '0;
        ddr_aw_cnt  <= ddr_aw_cnt + 1;
      end

      // Accept downstream W beats
      if (d_wvalid && d_wready) begin
        logic [511:0] nb;
        logic [63:0]  ns;
        nb = ddr_w_buf;
        ns = ddr_w_strb;
        if (ddr_w_beat == 0) begin
          nb[255:0] = d_wdata;
          ns[31:0]  = d_wstrb;
        end else begin
          nb[511:256] = d_wdata;
          ns[63:32]   = d_wstrb;
        end
        ddr_w_buf  <= nb;
        ddr_w_strb <= ns;
        if (d_wlast) begin
          ddr_b_t b;
          merge_mem(ddr_mem, ddr_aw_addr, ddr_aw_len, nb, ns);
          if (ddr_aw_len == 8'd1 && (&ns)) begin
            ddr_evict_cnt <= ddr_evict_cnt + 1;
            // Verify evicted full line matches golden memory!
            if (nb !== golden_read_line(ddr_aw_addr)) begin
              $display("FAIL [DDR-EVICT-MISMATCH] cyc=%0d addr=0x%08x\n  got = %h\n  exp = %h",
                       cyc_cnt, ddr_aw_addr, nb, golden_read_line(ddr_aw_addr));
              $fatal(1);
            end
          end
          b.id      = ddr_aw_id;
          b.rem_cyc = ddr_wr_lat_cfg;
          ddr_b_q.push_back(b);
          ddr_w_act <= 1'b0;
        end else begin
          ddr_w_beat <= ddr_w_beat + 1;
        end
      end

      // Advance DDR read queue & drive d_rvalid
      for (int i = 0; i < ddr_rd_q.size(); i++) begin
        if (ddr_rd_q[i].rem_cyc > 0) ddr_rd_q[i].rem_cyc--;
      end
      d_rvalid <= 1'b0;
      if (ddr_rd_q.size() > 0 && ddr_rd_q[0].rem_cyc == 0) begin
        logic [511:0] ln_d;
        ln_d = ddr_rd_q[0].rdata;
        d_rvalid <= 1'b1;
        d_rid    <= ddr_rd_q[0].id;
        if (ddr_rd_q[0].len == 8'd0 && ddr_rd_q[0].addr[5]) begin
          d_rdata <= ln_d[511:256];
        end else begin
          d_rdata <= (ddr_rd_q[0].beat == 0) ? ln_d[255:0] : ln_d[511:256];
        end
        if (ddr_rd_q[0].beat == int'(ddr_rd_q[0].len)) begin
          void'(ddr_rd_q.pop_front());
        end else begin
          ddr_rd_q[0].beat++;
        end
      end

      // Advance DDR B queue & drive d_bvalid
      if (d_bvalid && d_bready) begin
        d_bvalid <= 1'b0;
      end
      for (int i = 0; i < ddr_b_q.size(); i++) begin
        if (ddr_b_q[i].rem_cyc > 0) ddr_b_q[i].rem_cyc--;
      end
      if ((!d_bvalid || d_bready) && ddr_b_q.size() > 0 && ddr_b_q[0].rem_cyc == 0) begin
        d_bvalid <= 1'b1;
        d_bid    <= ddr_b_q[0].id;
        d_bresp  <= 2'd0;
        void'(ddr_b_q.pop_front());
      end

      // Ready generation
      if (ddr_rand_bp) begin
        d_arready <= ((next_rng() & 32'd3) != 32'd0);
        d_awready <= !ddr_w_act && ((next_rng() & 32'd3) != 32'd0);
        d_wready  <= ddr_w_act && ((next_rng() & 32'd3) != 32'd0);
      end else begin
        d_arready <= 1'b1;
        d_awready <= !ddr_w_act;
        d_wready  <= ddr_w_act;
      end
    end
  end

  // =========================================================================
  // Upstream Transaction Tasks
  // =========================================================================
  function automatic logic [31:0] mk_addr(
    input logic [11:0] tag,
    input logic [11:0] set_idx,
    input logic [1:0]  slice_id,
    input logic [5:0]  off
  );
    logic [1:0] raw_s;
    raw_s = slice_id ^ set_idx[7:6];
    return {tag, set_idx, raw_s, off};
  endfunction

  task automatic do_read(
    input  logic [5:0]   id,
    input  logic [31:0]  addr,
    input  logic [7:0]   len,
    output logic [511:0] rdata,
    output int           lat_cyc
  );
    int t_hs, beat_i;
    logic [511:0] acc;
    @(negedge clk);
    up_arvalid = 1'b1;
    up_arid    = id;
    up_araddr  = addr;
    up_arlen   = len;
    up_rready  = 1'b1;
    do @(posedge clk); while (!up_arready);
    t_hs = cyc_cnt;
    @(negedge clk);
    up_arvalid = 1'b0;

    acc = '0;
    beat_i = 0;
    lat_cyc = -1;
    forever begin
      @(posedge clk);
      if (up_rvalid && up_rready) begin
        if (lat_cyc < 0) lat_cyc = cyc_cnt - t_hs;
        if (up_rid !== id) begin
          $display("FAIL [RID-MISMATCH] cyc=%0d got=%0d exp=%0d", cyc_cnt, up_rid, id);
          $fatal(1);
        end
        if (beat_i == 0) acc[255:0]   = up_rdata;
        else             acc[511:256] = up_rdata;
        beat_i++;
        if (up_rlast) break;
      end
    end
    rdata = acc;
  endtask

  task automatic do_write(
    input logic [5:0]   id,
    input logic [31:0]  addr,
    input logic [7:0]   len,
    input logic [511:0] wdata,
    input logic [63:0]  wstrb
  );
    int b;
    int total_b;
    bit aw_sent;
    total_b = int'(len) + 1;
    aw_sent = 1'b0;
    b = 0;
    @(negedge clk);
    up_bready = 1'b1;
    while (!aw_sent || (b < total_b)) begin
      up_awvalid = !aw_sent;
      up_awid    = id;
      up_awaddr  = addr;
      up_awlen   = len;
      up_wvalid  = (b < total_b);
      up_wdata   = (b == 0) ? wdata[255:0] : wdata[511:256];
      up_wstrb   = (b == 0) ? wstrb[31:0]  : wstrb[63:32];
      up_wlast   = (b == total_b - 1);
      @(posedge clk);
      if (up_awvalid && up_awready) aw_sent = 1'b1;
      if (up_wvalid && up_wready)   b++;
      @(negedge clk);
    end
    up_awvalid = 1'b0;
    up_wvalid  = 1'b0;
    up_wlast   = 1'b0;
    // Wait for B response
    forever begin
      @(posedge clk);
      if (up_bvalid && up_bready) begin
        if (up_bid !== id || up_bresp !== 2'd0) begin
          $display("FAIL [B-MISMATCH] cyc=%0d bid=%0d exp=%0d resp=%0d", cyc_cnt, up_bid, id, up_bresp);
          $fatal(1);
        end
        break;
      end
    end
    // Update golden memory
    merge_mem(golden_mem, addr, len, wdata, wstrb);
  endtask

  task automatic check_read_golden(
    input string        tag_s,
    input logic [5:0]   id,
    input logic [31:0]  addr,
    input logic [7:0]   len,
    output int          lat_cyc
  );
    logic [511:0] got, exp_ln, exp;
    do_read(id, addr, len, got, lat_cyc);
    exp_ln = golden_read_line(addr);
    if (len == 8'd0) begin
      exp = addr[5] ? {256'd0, exp_ln[511:256]} : {256'd0, exp_ln[255:0]};
    end else begin
      exp = exp_ln;
    end
    if (got !== exp) begin
      $display("FAIL [%s] cyc=%0d addr=0x%08x len=%0d\n  got = %h\n  exp = %h",
               tag_s, cyc_cnt, addr, len, got, exp);
      $fatal(1);
    end
  endtask

  // =========================================================================
  // Main Directed + Randomized Test Sequence
  // =========================================================================
  initial begin
    int lat, ar_before, ev_before, cold_before, hot_before;
    logic [31:0] a;
    logic [511:0] wd;
    logic [63:0]  ws;

    up_arvalid = 1'b0; up_arid = '0; up_araddr = '0; up_arlen = '0; up_rready = 1'b1;
    up_awvalid = 1'b0; up_awid = '0; up_awaddr = '0; up_awlen = '0;
    up_wvalid  = 1'b0; up_wdata = '0; up_wstrb = '0; up_wlast = 1'b0; up_bready = 1'b1;

    // Reset with full 4100-cycle SRAM sweep
    rst_n = 1'b0;
    rst_sw_addr = '0;
    for (int i = 0; i < SRAM_SWEEP_CYCLES; i++) begin
      @(negedge clk);
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);

    // -----------------------------------------------------------------------
    // PHASE 1: 4-Quadrant Readback (ways 0..15 across Q0..Q3) + P0-3b 13c Hit + HotTagSkip
    // -----------------------------------------------------------------------
    $display("[PHASE 1] 4-Quadrant 16-way readback + 13c L3 hit latency + HotTagSkip...");
    // Fill all 16 ways of Set 0, Slice 0 via DEMAND_RD misses (Clean lines, rrpv=2)
    for (int w = 0; w < 16; w++) begin
      a = mk_addr(12'h800 + 12'(w), 12'd0, 2'd0, 6'd0);
      check_read_golden("P1_FILL", 6'(w), a, 8'd1, lat);
    end
    // First hit on all 16 ways (all 4 quadrants Q0..Q3): cold hit (rrpv=2 -> 0, tag_wr_en=1)
    cold_before = cov_cold_tagwr;
    hot_before  = cov_hot_skip;
    for (int w = 0; w < 16; w++) begin
      a = mk_addr(12'h800 + 12'(w), 12'd0, 2'd0, 6'd0);
      repeat (6) @(posedge clk); // drain pipelines so empty-load hit latency is exact
      ar_before = ddr_ar_cnt;
      check_read_golden("P1_QREAD_COLD", 6'(16 + w), a, 8'd1, lat);
      if (ddr_ar_cnt != ar_before) begin
        $display("FAIL [P1_UNEXPECTED_MISS] way=%0d", w);
        $fatal(1);
      end
      // Empty L3 hit: old 10c + P0-3a (+1c) + P0-3b (+2c) = 13c
      if (lat != 13) begin
        $display("FAIL [P1_HIT_LAT] way=%0d got=%0d exp=13", w, lat);
        $fatal(1);
      end
    end
    if ((cov_cold_tagwr - cold_before) != 16) begin
      $display("FAIL [P1_COLD_TAGWR] got=%0d exp=16", cov_cold_tagwr - cold_before);
      $fatal(1);
    end
    // Second hit on all 16 ways: hot hit (rrpv==0 && pf==0 -> HotTagSkip, tag_wr_en=0!)
    for (int w = 0; w < 16; w++) begin
      a = mk_addr(12'h800 + 12'(w), 12'd0, 2'd0, 6'd0);
      ar_before = ddr_ar_cnt;
      check_read_golden("P1_QREAD_HOT", 6'(32 + w), a, 8'd1, lat);
      if (ddr_ar_cnt != ar_before) begin
        $display("FAIL [P1_HOT_MISS] way=%0d", w);
        $fatal(1);
      end
    end
    if ((cov_hot_skip - hot_before) != 16) begin
      $display("FAIL [P1_HOT_TAGSKIP] got=%0d exp=16", cov_hot_skip - hot_before);
      $fatal(1);
    end
    // Also test BYPASS_RD hit on high 32B (addr[5]=1, len=0) across all 4 quadrants
    for (int q = 0; q < 4; q++) begin
      a = mk_addr(12'h800 + 12'(q * 4 + 2), 12'd0, 2'd0, 6'd32);
      ar_before = ddr_ar_cnt;
      check_read_golden("P1_BYP_HI", 6'(q), a, 8'd0, lat);
      if (ddr_ar_cnt != ar_before) begin
        $display("FAIL [P1_BYP_HI_MISS] q=%0d", q);
        $fatal(1);
      end
    end

    // -----------------------------------------------------------------------
    // PHASE 2: Dirty Eviction 2-Cycle 4-Quadrant Capture (ev_cap1 -> ev_cap2)
    // -----------------------------------------------------------------------
    $display("[PHASE 2] Dirty eviction 2-cycle 4-quadrant ev_cap capture...");
    // Overwrite all 16 ways in Set 1, Slice 0 with Dirty full-line CACHE_WRs
    for (int w = 0; w < 16; w++) begin
      a = mk_addr(12'h820 + 12'(w), 12'd1, 2'd0, 6'd0);
      for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hD100_0000 | (32'(w) << 16) | 32'(i);
      do_write(6'(w), a, 8'd1, wd, 64'hFFFF_FFFF_FFFF_FFFF);
    end
    // Evict all 16 dirty ways across all 4 quadrants using 16 new tags in Set 1, Slice 0
    ev_before = ddr_evict_cnt;
    for (int w = 0; w < 16; w++) begin
      a = mk_addr(12'h840 + 12'(w), 12'd1, 2'd0, 6'd0);
      for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hD200_0000 | (32'(w) << 16) | 32'(i);
      do_write(6'(16 + w), a, 8'd1, wd, 64'hFFFF_FFFF_FFFF_FFFF);
    end
    repeat (250) @(posedge clk);
    if ((ddr_evict_cnt - ev_before) < 16 || cov_ev_cap1 < 16 || cov_ev_cap2 < 16) begin
      $display("FAIL [P2_EVICT_COV] ev=%0d cap1=%0d cap2=%0d",
               ddr_evict_cnt - ev_before, cov_ev_cap1, cov_ev_cap2);
      $fatal(1);
    end
    // Read back evicted lines from DDR to confirm exact persistence
    for (int w = 0; w < 16; w++) begin
      a = mk_addr(12'h820 + 12'(w), 12'd1, 2'd0, 6'd0);
      check_read_golden("P2_EVICT_READBACK", 6'(w), a, 8'd1, lat);
    end

    // -----------------------------------------------------------------------
    // PHASE 3: P0-3c BYPASS_WR Clean-Invalidate & Dirty 4-Cycle RMW
    // -----------------------------------------------------------------------
    $display("[PHASE 3] P0-3c BYPASS_WR Clean-Invalidate & Dirty 4-cycle RMW...");
    // 3A: Clean-Invalidate (low 32B, high 32B, and 2-beat partial strobe)
    for (int c = 0; c < 3; c++) begin
      a = mk_addr(12'h880 + 12'(c), 12'd2, 2'd0, 6'd0);
      // Install Clean line via DEMAND_RD
      check_read_golden("P3_CLEAN_INSTALL", 6'(c), a, 8'd1, lat);
      // Issue partial BYPASS_WR hitting Clean line
      for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hC100_0000 | (32'(c) << 16) | 32'(i);
      if (c == 0) begin
        // 1-beat low 32B partial
        do_write(6'(10 + c), a, 8'd0, wd, 64'h0000_0000_0F0F_3355);
      end else if (c == 1) begin
        // 1-beat high 32B partial (addr[5]=1)
        do_write(6'(10 + c), a | 32'd32, 8'd0, wd, 64'h0000_0000_AA55_F00F);
      end else begin
        // 2-beat 64B partial strobe
        do_write(6'(10 + c), a, 8'd1, wd, 64'h55AA_0F0F_F0F0_1234);
      end
      // Subsequent DEMAND_RD MUST MISS L3 (line was invalidated) and fetch merged line from DDR!
      ar_before = ddr_ar_cnt;
      check_read_golden("P3_CLEAN_AFTER_INV", 6'(20 + c), a, 8'd1, lat);
      if (ddr_ar_cnt != ar_before + 1) begin
        $display("FAIL [P3_CLEAN_NOT_INVALIDATED] case=%0d ar_delta=%0d", c, ddr_ar_cnt - ar_before);
        $fatal(1);
      end
    end

    // 3B: Dirty 4-Cycle RMW (across multiple quadrants, low/high 32B & 2-beat partial)
    for (int q = 0; q < 4; q++) begin
      // Install 4 lines in Set 3, Slice 0 (dirty), hitting ways across quadrants
      for (int sub = 0; sub < 4; sub++) begin
        int idx;
        idx = q * 4 + sub;
        a = mk_addr(12'h8A0 + 12'(idx), 12'd3, 2'd0, 6'd0);
        for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hE000_0000 | (32'(idx) << 16) | 32'(i);
        do_write(6'(idx), a, 8'd1, wd, 64'hFFFF_FFFF_FFFF_FFFF);
      end
    end
    // Now perform Dirty BYPASS_WR hits on 1 line in each of the 4 quadrants
    for (int q = 0; q < 4; q++) begin
      int idx;
      idx = q * 4 + 1;
      a = mk_addr(12'h8A0 + 12'(idx), 12'd3, 2'd0, 6'd0);
      for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hF100_0000 | (32'(q) << 16) | 32'(i);
      // 1-beat low 32B partial
      do_write(6'(q), a, 8'd0, wd, 64'h0000_0000_5A3C_00FF);
      // 1-beat high 32B partial (addr[5]=1)
      for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hF200_0000 | (32'(q) << 16) | 32'(i);
      do_write(6'(q + 4), a | 32'd32, 8'd0, wd, 64'h0000_0000_FF00_C3A5);
      // 2-beat 64B partial strobe
      for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hF300_0000 | (32'(q) << 16) | 32'(i);
      do_write(6'(q + 8), a, 8'd1, wd, 64'h00FF_0000_0000_FF00);

      // Must HIT L3 (no DDR AR!) and return exact 3x-merged dirty line!
      ar_before = ddr_ar_cnt;
      check_read_golden("P3_DIRTY_RMW_HIT", 6'(q + 12), a, 8'd1, lat);
      if (ddr_ar_cnt != ar_before) begin
        $display("FAIL [P3_DIRTY_RMW_UNEXPECTED_MISS] q=%0d", q);
        $fatal(1);
      end
    end
    if (cov_rmw_states != 4'hF) begin
      $display("FAIL [P3_RMW_STATES_COV] got=0x%h exp=0xF", cov_rmw_states);
      $fatal(1);
    end
    // Evict all 16 lines of Set 3 to verify merged dirty lines also evict cleanly to DDR!
    for (int idx = 0; idx < 16; idx++) begin
      a = mk_addr(12'h8C0 + 12'(idx), 12'd3, 2'd0, 6'd0);
      for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'hB000_0000 | (32'(idx) << 16) | 32'(i);
      do_write(6'(idx), a, 8'd1, wd, 64'hFFFF_FFFF_FFFF_FFFF);
    end
    repeat (250) @(posedge clk);

    // -----------------------------------------------------------------------
    // PHASE 4: P1 .LS Light Sleep >=64c Hysteresis + >=4c Early Wakeup SVA
    // -----------------------------------------------------------------------
    $display("[PHASE 4] P1 .LS Light Sleep >=64c hysteresis + >=4c wakeup (incl. >80c DDR miss)...");
    repeat (80) @(posedge clk);
    if (!u_dut.g_slice[0].u_slice.data_ls_q) begin
      $display("FAIL [P4_LS_DID_NOT_SLEEP] data_ls_q stayed 0 after 80 idle cycles");
      $fatal(1);
    end
    // Wake with DEMAND_RD hit
    a = mk_addr(12'h800, 12'd0, 2'd0, 6'd0);
    check_read_golden("P4_WAKE_RD_HIT", 6'd1, a, 8'd1, lat);
    if (lat != 13) begin
      $display("FAIL [P4_WAKE_LAT_PENALTY] got=%0d exp=13 (0-cycle wakeup violated!)", lat);
      $fatal(1);
    end
    // Sleep again, then wake with CACHE_WR
    repeat (80) @(posedge clk);
    if (!u_dut.g_slice[0].u_slice.data_ls_q) begin
      $display("FAIL [P4_LS_SLEEP_2]");
      $fatal(1);
    end
    a = mk_addr(12'h900, 12'd4, 2'd0, 6'd0);
    for (int i = 0; i < 16; i++) wd[i*32 +: 32] = 32'h5151_0000 | 32'(i);
    do_write(6'd2, a, 8'd1, wd, 64'hFFFF_FFFF_FFFF_FFFF);
    check_read_golden("P4_WAKE_WR_CHK", 6'd3, a, 8'd1, lat);
    // Sleep again, then issue a DEMAND_RD MISS with 90-cycle DDR latency so slice sleeps mid-miss!
    ddr_rd_lat_cfg = 90;
    repeat (80) @(posedge clk);
    a = mk_addr(12'h910, 12'd4, 2'd0, 6'd0);
    check_read_golden("P4_WAKE_LONG_MISS", 6'd4, a, 8'd1, lat);
    ddr_rd_lat_cfg = 4;
    if (cov_ls_high < 30 || cov_ls_wake < 3) begin
      $display("FAIL [P4_LS_COV] high=%0d wake=%0d", cov_ls_high, cov_ls_wake);
      $fatal(1);
    end

    // -----------------------------------------------------------------------
    // PHASE 5: Randomized Multi-Slice Stress (with Backpressure & Mixed Ops)
    // -----------------------------------------------------------------------
    $display("[PHASE 5] Randomized stress (%0d ops across 4 slices, random BP & bypass/dirty mix)...", RAND_OPS);
    ddr_rand_bp = 1'b1;
    for (int op = 0; op < RAND_OPS; op++) begin
      int unsigned r0, r1;
      logic [11:0] rtag, rset;
      logic [1:0]  rslice;
      logic [5:0]  rid;
      int          kind;
      r0     = next_rng();
      r1     = next_rng();
      rtag   = 12'h800 + {8'd0, r0[3:0]}; // 16-24 tags -> heavy evictions & hits
      rset   = {11'd0, r0[4]};            // 2 sets
      rslice = r0[6:5];                   // all 4 slices
      rid    = r0[12:7];
      kind   = int'(r0[15:13]);
      if (op % 400 == 0) begin
        // Periodic idle gap to exercise .LS sleep/wake under random traffic
        repeat (72) @(posedge clk);
      end
      ddr_rd_lat_cfg = (op % 200 == 0) ? 75 : (2 + int'(r1[2:0]));
      a = mk_addr(rtag, rset, rslice, 6'd0);
      if (kind <= 2) begin
        // DEMAND_RD (full 64B)
        check_read_golden("P5_RAND_DRD", rid, a, 8'd1, lat);
      end else if (kind == 3) begin
        // BYPASS_RD (1-beat low or high 32B)
        check_read_golden("P5_RAND_BRD", rid, a | {26'd0, r1[3], 5'd0}, 8'd0, lat);
      end else if (kind <= 5) begin
        // CACHE_WR (full 64B)
        for (int i = 0; i < 16; i++) wd[i*32 +: 32] = next_rng();
        do_write(rid, a, 8'd1, wd, 64'hFFFF_FFFF_FFFF_FFFF);
      end else if (kind == 6) begin
        // BYPASS_WR (1-beat low or high 32B partial)
        for (int i = 0; i < 16; i++) wd[i*32 +: 32] = next_rng();
        ws = {32'd0, next_rng() | 32'd1};
        do_write(rid, a | {26'd0, r1[4], 5'd0}, 8'd0, wd, ws);
      end else begin
        // BYPASS_WR (2-beat partial 64B strobe)
        for (int i = 0; i < 16; i++) wd[i*32 +: 32] = next_rng();
        ws = {next_rng(), next_rng()} & 64'hFFFF_FFFF_FFFF_FFFE; // ensure non-full -> bypass
        do_write(rid, a, 8'd1, wd, ws);
      end
    end
    ddr_rand_bp = 1'b0;
    repeat (100) @(posedge clk);

    $display("PASS l3_wave2_tb: cyc=%0d ops=%0d cold_tagwr=%0d hot_skip=%0d ev_cap1=%0d ev_cap2=%0d rmw_mask=0x%h ls_high=%0d ls_wake=%0d",
             cyc_cnt, RAND_OPS, cov_cold_tagwr, cov_hot_skip, cov_ev_cap1, cov_ev_cap2,
             cov_rmw_states, cov_ls_high, cov_ls_wake);
    $finish;
  end
endmodule
`default_nettype wire
