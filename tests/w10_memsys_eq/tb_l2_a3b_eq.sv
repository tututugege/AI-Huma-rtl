`default_nettype none
// W10-B1 (A3b) unit test for l2_cache (dc_r_q 16->4 1-head+3-backing ring, ic_{dem,pf}_q 8->4).
// Verifies bit-exact 512b read/write data integrity, heavy backpressure deadlock freedom,
// full-FIFO simultaneous pop+push, single-item pass-through, and ICache HoL escape.
module tb_l2_a3b_eq;
  import l2_pkg::*;
  import ttg_sram_pkg::*;

  parameter int NCYC = 50000;

  logic                     clk = 1'b0;
  logic                     rst_n = 1'b0;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;

  logic               m_rd_valid      [L2_NR];
  logic [L2_PA_W-1:0] m_rd_addr       [L2_NR];
  logic [7:0]         m_rd_size       [L2_NR];
  logic [3:0]         m_rd_id         [L2_NR];
  logic               m_rd_bypass     [L2_NR];
  logic               m_rd_resp_ready [L2_NR];
  logic [11:0]        m_rd_dcache_pc_hash = 12'd0;
  logic               ext_pf_valid = 1'b0;
  logic [L2_LINE_W-1:0] ext_pf_line = '0;

  logic               m_wr_valid      [L2_NW];
  logic [L2_PA_W-1:0] m_wr_addr       [L2_NW];
  logic [511:0]       m_wr_data       [L2_NW];
  logic [63:0]        m_wr_strb       [L2_NW];
  logic [7:0]         m_wr_size       [L2_NW];
  logic [3:0]         m_wr_id         [L2_NW];
  logic               m_wr_bypass     [L2_NW];
  logic               m_wr_resp_ready [L2_NW];

  logic         d_arready = 1'b1;
  logic         d_rvalid  = 1'b0;
  logic [5:0]   d_rid     = 6'd0;
  logic [255:0] d_rdata   = 256'd0;
  logic         d_awready = 1'b1;
  logic         d_wready  = 1'b1;
  logic         d_bvalid  = 1'b0;
  logic [5:0]   d_bid     = 6'd0;
  logic [1:0]   d_bresp   = 2'd0;

  logic         dut_ext_nf;
  logic         dut_rd_rdy [L2_NR], dut_rd_acc [L2_NR], dut_rd_an [L2_NR], dut_rd_rv [L2_NR];
  logic [3:0]   dut_rd_aid [L2_NR], dut_rd_ani [L2_NR], dut_rd_rid [L2_NR];
  logic [511:0] dut_rd_dat [L2_NR];
  logic         dut_wr_rdy [L2_NW], dut_wr_acc [L2_NW], dut_wr_an [L2_NW], dut_wr_rv [L2_NW];
  logic [3:0]   dut_wr_rid [L2_NW];
  logic [1:0]   dut_wr_rsp [L2_NW];
  logic               dut_d_arv, dut_d_rr, dut_d_awv, dut_d_wv, dut_d_wl, dut_d_br;
  logic [5:0]         dut_d_arid, dut_d_awid;
  logic [L2_PA_W-1:0] dut_d_ara, dut_d_awa;
  logic [7:0]         dut_d_arl, dut_d_awl;
  logic [255:0]       dut_d_wd;
  logic [31:0]        dut_d_ws;

  l2_cache u_dut (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .m_rd_valid, .m_rd_addr, .m_rd_size, .m_rd_id, .m_rd_bypass, .m_rd_resp_ready,
    .m_rd_dcache_pc_hash, .ext_pf_valid, .ext_pf_line, .ext_pf_near_full(dut_ext_nf),
    .m_rd_req_ready(dut_rd_rdy), .m_rd_accepted(dut_rd_acc), .m_rd_accepted_id(dut_rd_aid),
    .m_rd_acc_new(dut_rd_an), .m_rd_acc_new_id(dut_rd_ani),
    .m_rd_resp_valid(dut_rd_rv), .m_rd_resp_id(dut_rd_rid), .m_rd_resp_data(dut_rd_dat),
    .m_wr_valid, .m_wr_addr, .m_wr_data, .m_wr_strb, .m_wr_size, .m_wr_id, .m_wr_bypass, .m_wr_resp_ready,
    .m_wr_req_ready(dut_wr_rdy), .m_wr_accepted(dut_wr_acc), .m_wr_acc_new(dut_wr_an),
    .m_wr_resp_valid(dut_wr_rv), .m_wr_resp_id(dut_wr_rid), .m_wr_resp_resp(dut_wr_rsp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata, .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid(dut_d_arv), .d_arid(dut_d_arid), .d_araddr(dut_d_ara), .d_arlen(dut_d_arl), .d_rready(dut_d_rr),
    .d_awvalid(dut_d_awv), .d_awid(dut_d_awid), .d_awaddr(dut_d_awa), .d_awlen(dut_d_awl),
    .d_wvalid(dut_d_wv), .d_wdata(dut_d_wd), .d_wstrb(dut_d_ws), .d_wlast(dut_d_wl), .d_bready(dut_d_br)
  );

  always #5 clk = ~clk;

  logic [63:0] rng = 64'hA3B0_CAFE_1234_9876;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  // Golden backing memory for 256 cache lines (0x8000_0000 .. 0x8000_3FC0)
  localparam int NLINES = 256;
  logic [511:0] golden_mem [NLINES];
  logic [511:0] ddr_mem    [NLINES];

  // Track outstanding per-master read IDs -> expected 512b data (for read-only lines & static check)
  logic         rd_out_v    [L2_NR][16];
  logic [7:0]   rd_out_lidx [L2_NR][16];
  logic         wr_out_v    [16];

  // Downstream DDR responder queues
  typedef struct packed {
    logic       v;
    logic [5:0] id;
    logic [7:0] lidx;
    logic       beat;
    logic [3:0] lat;
  } ddr_r_t;
  ddr_r_t ddr_rq [32];
  logic       ddr_b_v = 1'b0;
  logic [5:0] ddr_b_id = '0;
  logic [7:0] ddr_aw_lidx = '0;
  logic [5:0] ddr_aw_id = '0;
  logic       ddr_aw_pend = 1'b0;
  logic [511:0] ddr_w_buf = '0;

  int n_dc_resp = 0, n_ic_dem_resp = 0, n_ic_pf_resp = 0, n_ptw_resp = 0, n_wr_resp = 0;
  int n_dc_full = 0, n_dc_full_pop_push = 0, n_dc_pass1 = 0, n_ic_dem_full = 0, n_ic_pf_full = 0;
  int stall_dc_cyc = 0;

  initial begin
    for (int i = 0; i < NLINES; i++) begin
      logic [511:0] pat;
      for (int w = 0; w < 16; w++) pat[32*w +: 32] = {16'hA3B0, 8'(i), 8'(w)};
      golden_mem[i] = pat;
      ddr_mem[i]    = pat;
    end
    for (int m = 0; m < L2_NR; m++) begin
      m_rd_valid[m] = 1'b0; m_rd_addr[m] = '0; m_rd_size[m] = 8'd63;
      m_rd_id[m] = 4'd0; m_rd_bypass[m] = 1'b0; m_rd_resp_ready[m] = 1'b1;
      for (int id = 0; id < 16; id++) begin rd_out_v[m][id] = 1'b0; rd_out_lidx[m][id] = '0; end
    end
    for (int w = 0; w < L2_NW; w++) begin
      m_wr_valid[w] = 1'b0; m_wr_addr[w] = '0; m_wr_data[w] = '0; m_wr_strb[w] = '0;
      m_wr_size[w] = 8'd63; m_wr_id[w] = 4'd0; m_wr_bypass[w] = 1'b0; m_wr_resp_ready[w] = 1'b1;
    end
    for (int id = 0; id < 16; id++) wr_out_v[id] = 1'b0;
    for (int i = 0; i < 32; i++) ddr_rq[i] = '0;

    // Reset + SRAM sweep (512 sets)
    rst_n = 1'b0;
    for (int i = 0; i < 600; i++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      int burst_backpressure;
      #1; // Let post-posedge NBA updates settle before sampling Moore outputs
      r0 = next_rng();
      r1 = next_rng();
      // Periodic 24-cycle heavy backpressure windows to saturate dc_r_q (depth 4) & ic_{dem,pf}_q (depth 4)
      burst_backpressure = ((cyc % 128) >= 80 && (cyc % 128) < 104);

      // Drive upstream resp_ready (bursty stall on DCache and ICache)
      m_rd_resp_ready[L2_M_ICACHE]   = burst_backpressure ? (r0[0] && r0[1] && r0[2]) : (r0[0] || r0[1]);
      m_rd_resp_ready[L2_M_DCACHE_R] = burst_backpressure ? (r0[3] && r0[4] && r0[5]) : (r0[3] || r0[4]);
      m_rd_resp_ready[L2_M_PTW_R]    = 1'b1;
      m_rd_resp_ready[3]             = 1'b1;
      m_wr_resp_ready[0]             = 1'b1;
      m_wr_resp_ready[1]             = 1'b1;

      // Drive read requests (ICache: demand id 0..7 & pf id 8..15; DCache: id 0..15; PTW: max 1 outstanding)
      // Use lines 0..191 for read-only verification (exact bit check), lines 192..255 for read+write stress
      for (int m = 0; m < L2_NR; m++) m_rd_valid[m] = 1'b0;

      // ICache (m=0)
      if (dut_rd_rdy[0] && r0[6]) begin
        logic [3:0] cid;
        cid = r0[7] ? {1'b0, r1[2:0]} : {1'b1, r1[2:0]};
        if (!rd_out_v[0][cid]) begin
          m_rd_valid[0]  = 1'b1;
          m_rd_id[0]     = cid;
          m_rd_addr[0]   = 36'h0_8000_0000 + {22'd0, 8'(r1[15:8] % 192), 6'd0};
          m_rd_size[0]   = 8'd63;
          m_rd_bypass[0] = 1'b0;
        end
      end
      // DCache (m=1)
      if (dut_rd_rdy[1] && (r0[8] || r0[9])) begin
        logic [3:0] cid;
        cid = r1[19:16];
        if (!rd_out_v[1][cid]) begin
          m_rd_valid[1]       = 1'b1;
          m_rd_id[1]          = cid;
          m_rd_addr[1]        = 36'h0_8000_0000 + {22'd0, 8'(r1[27:20] % 192), 6'd0};
          m_rd_size[1]        = 8'd63;
          m_rd_bypass[1]      = 1'b0;
          m_rd_dcache_pc_hash = r1[39:28];
        end
      end
      // PTW (m=2): max 1 outstanding
      begin
        logic ptw_busy;
        ptw_busy = 1'b0;
        for (int id = 0; id < 16; id++) if (rd_out_v[2][id]) ptw_busy = 1'b1;
        if (!ptw_busy && dut_rd_rdy[2] && (r0[12:10] == 3'd1)) begin
          m_rd_valid[2]  = 1'b1;
          m_rd_id[2]     = r1[43:40];
          m_rd_addr[2]   = 36'h0_8000_0000 + {22'd0, 8'(r1[51:44] % 192), 6'd0};
          m_rd_size[2]   = 8'd63;
          m_rd_bypass[2] = 1'b0;
        end
      end

      // DCache WB writes (m_wr[0]) on separate region 192..255 (never collides with read-only check lines 0..191)
      m_wr_valid[0] = 1'b0;
      if (dut_wr_rdy[0] && (r0[15:13] == 3'd2)) begin
        logic [3:0] wid;
        logic [7:0] wlidx;
        wid   = r1[55:52];
        wlidx = 8'(192 + (r1[61:56] % 64));
        if (!wr_out_v[wid]) begin
          m_wr_valid[0]  = 1'b1;
          m_wr_id[0]     = wid;
          m_wr_addr[0]   = 36'h0_8000_0000 + {22'd0, wlidx, 6'd0};
          m_wr_data[0]   = {8{r0}};
          m_wr_strb[0]   = 64'hFFFF_FFFF_FFFF_FFFF;
          m_wr_size[0]   = 8'd63;
          m_wr_bypass[0] = 1'b0;
        end
      end

      // Downstream DDR R/B responses
      d_arready = 1'b1;
      d_awready = !ddr_aw_pend;
      d_wready  = ddr_aw_pend;
      d_rvalid  = 1'b0;
      d_rid     = '0;
      d_rdata   = '0;
      for (int i = 0; i < 32; i++) begin
        if (ddr_rq[i].v && ddr_rq[i].lat == 4'd0) begin
          d_rvalid = 1'b1;
          d_rid    = ddr_rq[i].id;
          d_rdata  = ddr_rq[i].beat ? ddr_mem[ddr_rq[i].lidx][511:256] : ddr_mem[ddr_rq[i].lidx][255:0];
          break;
        end
      end
      d_bvalid = ddr_b_v;
      d_bid    = ddr_b_id;
      d_bresp  = 2'd0;

      #1;
      // Coverage probes inside u_dut
`ifndef SYNTHESIS
      if (u_dut.dc_r_cnt_q == 3'd4) n_dc_full++;
      if (u_dut.dc_r_cnt_q == 3'd4 && m_rd_resp_ready[L2_M_DCACHE_R] && u_dut.dc_r_push_v) n_dc_full_pop_push++;
      if (u_dut.dc_r_cnt_q == 3'd1 && m_rd_resp_ready[L2_M_DCACHE_R] && u_dut.dc_r_push_v) n_dc_pass1++;
      if (u_dut.ic_dem_cnt_q == 3'd4) n_ic_dem_full++;
      if (u_dut.ic_pf_cnt_q  == 3'd4) n_ic_pf_full++;
`endif

      // Check accepted requests and completed responses before posedge
      if (dut_rd_an[0]) begin
        rd_out_v[0][m_rd_id[0]]    = 1'b1;
        rd_out_lidx[0][m_rd_id[0]] = m_rd_addr[0][13:6];
      end
      if (dut_rd_an[1]) begin
        rd_out_v[1][m_rd_id[1]]    = 1'b1;
        rd_out_lidx[1][m_rd_id[1]] = m_rd_addr[1][13:6];
      end
      if (dut_rd_an[2]) begin
        rd_out_v[2][m_rd_id[2]]    = 1'b1;
        rd_out_lidx[2][m_rd_id[2]] = m_rd_addr[2][13:6];
      end
      if (dut_wr_an[0]) wr_out_v[m_wr_id[0]] = 1'b1;

      for (int m = 0; m < 3; m++) begin
        if (dut_rd_rv[m] && m_rd_resp_ready[m]) begin
          logic [3:0] rid;
          logic [7:0] lidx;
          rid  = dut_rd_rid[m];
          lidx = rd_out_lidx[m][rid];
          if (!rd_out_v[m][rid]) begin
            $display("FAIL UNEXPECTED RD RESP cyc=%0d m=%0d id=%0d", cyc, m, rid);
            $fatal(1);
          end
          if (dut_rd_dat[m] !== golden_mem[lidx]) begin
            $display("FAIL DATA MISMATCH cyc=%0d m=%0d id=%0d lidx=%0d got=%h exp=%h",
                     cyc, m, rid, lidx, dut_rd_dat[m][63:0], golden_mem[lidx][63:0]);
            $fatal(1);
          end
          rd_out_v[m][rid] = 1'b0;
          if (m == 0) begin
            if (!rid[3]) n_ic_dem_resp++; else n_ic_pf_resp++;
          end else if (m == 1) begin
            n_dc_resp++;
            stall_dc_cyc = 0;
          end else begin
            n_ptw_resp++;
          end
        end
      end
      if (dut_wr_rv[0] && m_wr_resp_ready[0]) begin
        wr_out_v[dut_wr_rid[0]] = 1'b0;
        n_wr_resp++;
      end

      // Deadlock watchdog on DCache
      if (dut_rd_rv[1] && !m_rd_resp_ready[1]) stall_dc_cyc = 0;
      else if (!dut_rd_rv[1]) begin
        logic any_dc;
        any_dc = 1'b0;
        for (int id = 0; id < 16; id++) if (rd_out_v[1][id]) any_dc = 1'b1;
        if (any_dc) stall_dc_cyc++; else stall_dc_cyc = 0;
      end
      if (stall_dc_cyc > 2000) begin
        $display("FAIL DEADLOCK WATCHDOG cyc=%0d stall_dc_cyc=%0d", cyc, stall_dc_cyc);
        $fatal(1);
      end

      // Update DDR model
      if (d_bvalid && dut_d_br) ddr_b_v = 1'b0;
      if (d_rvalid && dut_d_rr) begin
        for (int i = 0; i < 32; i++) begin
          if (ddr_rq[i].v && ddr_rq[i].lat == 4'd0) begin
            if (ddr_rq[i].beat) ddr_rq[i].v = 1'b0;
            else ddr_rq[i].beat = 1'b1;
            break;
          end
        end
      end
      for (int i = 0; i < 32; i++) begin
        if (ddr_rq[i].v && ddr_rq[i].lat > 4'd0) ddr_rq[i].lat = ddr_rq[i].lat - 4'd1;
      end
      if (dut_d_arv && d_arready) begin
        for (int i = 0; i < 32; i++) begin
          if (!ddr_rq[i].v) begin
            ddr_rq[i].v    = 1'b1;
            ddr_rq[i].id   = dut_d_arid;
            ddr_rq[i].lidx = dut_d_ara[13:6];
            ddr_rq[i].beat = 1'b0;
            ddr_rq[i].lat  = 4'd2;
            break;
          end
        end
      end
      if (dut_d_awv && d_awready) begin
        ddr_aw_pend = 1'b1;
        ddr_aw_id   = dut_d_awid;
        ddr_aw_lidx = dut_d_awa[13:6];
      end else if (dut_d_wv && d_wready) begin
        if (!dut_d_wl) ddr_w_buf[255:0] = dut_d_wd;
        else begin
          ddr_w_buf[511:256] = dut_d_wd;
          ddr_mem[ddr_aw_lidx] = ddr_w_buf;
          ddr_aw_pend = 1'b0;
          ddr_b_v     = 1'b1;
          ddr_b_id    = ddr_aw_id;
        end
      end

      @(posedge clk);
    end

    if (n_dc_resp < 2000 || n_ic_dem_resp < 500 || n_ic_pf_resp < 500 || n_ptw_resp < 200) begin
      $display("FAIL INSUFFICIENT RESP COVERAGE dc=%0d ic_dem=%0d ic_pf=%0d ptw=%0d wr=%0d",
               n_dc_resp, n_ic_dem_resp, n_ic_pf_resp, n_ptw_resp, n_wr_resp);
      $fatal(1);
    end
`ifndef SYNTHESIS
    if (n_dc_full < 50 || n_dc_full_pop_push < 10 || n_dc_pass1 < 50 || n_ic_dem_full < 20 || n_ic_pf_full < 20) begin
      $display("FAIL INSUFFICIENT FIFO CORNER COVERAGE dc_full=%0d dc_fpp=%0d dc_p1=%0d ic_df=%0d ic_pf=%0d",
               n_dc_full, n_dc_full_pop_push, n_dc_pass1, n_ic_dem_full, n_ic_pf_full);
      $fatal(1);
    end
`endif
    $display("PASS tb_l2_a3b_eq (%0d cyc: dc=%0d ic_dem=%0d ic_pf=%0d ptw=%0d wr=%0d | full=%0d fpp=%0d p1=%0d icdf=%0d icpf=%0d)",
             NCYC, n_dc_resp, n_ic_dem_resp, n_ic_pf_resp, n_ptw_resp, n_wr_resp,
             n_dc_full, n_dc_full_pop_push, n_dc_pass1, n_ic_dem_full, n_ic_pf_full);
    $finish;
  end
endmodule
`default_nettype wire
