`default_nettype none
// Cycle-exact & bit-exact equivalence testbench for Wave 10 Group B (H3 + H4a + H4b) l2_cache.sv
// vs frozen eee98e6 ref_l2_cache.sv.
// Drives ALL 4 read masters (ICache, DCache, PTW max-1-outstanding, Ext MMIO max-1-outstanding 32b),
// BOTH write masters (DCache WB + Ext MMIO), ext_pf bursts, heavy same-bank contention (rd_q near full),
// RAW hazards between up_wr_q and up_rd_q, and BOP/Bingo prefetch traffic.
module tb_l2_cache_h_eq;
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

  // Ref vs DUT outputs
  logic         ref_ext_nf, dut_ext_nf;
  logic         ref_rd_rdy [L2_NR], dut_rd_rdy [L2_NR];
  logic         ref_rd_acc [L2_NR], dut_rd_acc [L2_NR];
  logic [3:0]   ref_rd_aid [L2_NR], dut_rd_aid [L2_NR];
  logic         ref_rd_an  [L2_NR], dut_rd_an  [L2_NR];
  logic [3:0]   ref_rd_ani [L2_NR], dut_rd_ani [L2_NR];
  logic         ref_rd_rv  [L2_NR], dut_rd_rv  [L2_NR];
  logic [3:0]   ref_rd_rid [L2_NR], dut_rd_rid [L2_NR];
  logic [511:0] ref_rd_dat [L2_NR], dut_rd_dat [L2_NR];
  logic         ref_wr_rdy [L2_NW], dut_wr_rdy [L2_NW];
  logic         ref_wr_acc [L2_NW], dut_wr_acc [L2_NW];
  logic         ref_wr_an  [L2_NW], dut_wr_an  [L2_NW];
  logic         ref_wr_rv  [L2_NW], dut_wr_rv  [L2_NW];
  logic [3:0]   ref_wr_rid [L2_NW], dut_wr_rid [L2_NW];
  logic [1:0]   ref_wr_rsp [L2_NW], dut_wr_rsp [L2_NW];
  logic               ref_d_arv, dut_d_arv, ref_d_rr, dut_d_rr;
  logic [5:0]         ref_d_arid, dut_d_arid;
  logic [L2_PA_W-1:0] ref_d_ara, dut_d_ara;
  logic [7:0]         ref_d_arl, dut_d_arl;
  logic               ref_d_awv, dut_d_awv, ref_d_wv, dut_d_wv, ref_d_wl, dut_d_wl, ref_d_br, dut_d_br;
  logic [5:0]         ref_d_awid, dut_d_awid;
  logic [L2_PA_W-1:0] ref_d_awa, dut_d_awa;
  logic [7:0]         ref_d_awl, dut_d_awl;
  logic [255:0]       ref_d_wd, dut_d_wd;
  logic [31:0]        ref_d_ws, dut_d_ws;

  ref_l2_cache u_ref (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .m_rd_valid, .m_rd_addr, .m_rd_size, .m_rd_id, .m_rd_bypass, .m_rd_resp_ready,
    .m_rd_dcache_pc_hash, .ext_pf_valid, .ext_pf_line, .ext_pf_near_full(ref_ext_nf),
    .m_rd_req_ready(ref_rd_rdy), .m_rd_accepted(ref_rd_acc), .m_rd_accepted_id(ref_rd_aid),
    .m_rd_acc_new(ref_rd_an), .m_rd_acc_new_id(ref_rd_ani),
    .m_rd_resp_valid(ref_rd_rv), .m_rd_resp_id(ref_rd_rid), .m_rd_resp_data(ref_rd_dat),
    .m_wr_valid, .m_wr_addr, .m_wr_data, .m_wr_strb, .m_wr_size, .m_wr_id, .m_wr_bypass, .m_wr_resp_ready,
    .m_wr_req_ready(ref_wr_rdy), .m_wr_accepted(ref_wr_acc), .m_wr_acc_new(ref_wr_an),
    .m_wr_resp_valid(ref_wr_rv), .m_wr_resp_id(ref_wr_rid), .m_wr_resp_resp(ref_wr_rsp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata, .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid(ref_d_arv), .d_arid(ref_d_arid), .d_araddr(ref_d_ara), .d_arlen(ref_d_arl), .d_rready(ref_d_rr),
    .d_awvalid(ref_d_awv), .d_awid(ref_d_awid), .d_awaddr(ref_d_awa), .d_awlen(ref_d_awl),
    .d_wvalid(ref_d_wv), .d_wdata(ref_d_wd), .d_wstrb(ref_d_ws), .d_wlast(ref_d_wl), .d_bready(ref_d_br)
  );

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

  logic [63:0] rng = 64'hA5A5_5A5A_1020_3040;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  typedef struct packed {
    logic       v;
    logic [5:0] id;
    logic [7:0] len;
    logic       beat;
    logic [3:0] lat;
  } ar_q_t;
  ar_q_t ar_q [64];
  int ar_h = 0, ar_t = 0, ar_c = 0;
  logic [5:0] b_q [64];
  int b_h = 0, b_t = 0, b_c = 0;

  logic [15:0] ic_inflight = 16'd0;
  logic [15:0] dc_inflight = 16'd0;
  logic        ptw_inflight = 1'b0;
  logic        ext_inflight = 1'b0;
  logic [3:0]  ptw_id = 4'd0;
  int n_ic = 0, n_dc = 0, n_ptw = 0, n_ext = 0;

  initial begin
    for (int m = 0; m < L2_NR; m++) begin
      m_rd_valid[m] = 1'b0; m_rd_addr[m] = '0; m_rd_size[m] = 8'd63;
      m_rd_id[m] = '0; m_rd_bypass[m] = 1'b0; m_rd_resp_ready[m] = 1'b1;
    end
    for (int w = 0; w < L2_NW; w++) begin
      m_wr_valid[w] = 1'b0; m_wr_addr[w] = '0; m_wr_data[w] = '0; m_wr_strb[w] = '1;
      m_wr_size[w] = 8'd63; m_wr_id[w] = '0; m_wr_bypass[w] = 1'b0; m_wr_resp_ready[w] = 1'b1;
    end
    for (int i = 0; i < 64; i++) ar_q[i] = '0;

    rst_n = 1'b0;
    for (int sw = 0; sw < 600; sw++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(sw);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1, r2;
      logic [1:0]  hot_bk;
      int free_ic, free_dc;
      @(negedge clk);
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();

      // Downstream DDR responder (occasionally backpressures to build bank rd_q congestion!)
      d_arready = (ar_c < 56) && !(cyc[8:5] == 4'hF && r2[0]);
      d_rvalid  = 1'b0;
      if (ar_c > 0) begin
        if (ar_q[ar_h].lat > 4'd0) begin
          ar_q[ar_h].lat = ar_q[ar_h].lat - 4'd1;
        end else begin
          d_rvalid = 1'b1;
          d_rid    = ar_q[ar_h].id;
          d_rdata  = {4{r1 ^ {56'd0, ar_q[ar_h].id, 1'b0, ar_q[ar_h].beat}}};
        end
      end
      d_awready = (b_c < 56);
      d_wready  = 1'b1;
      d_bvalid  = (b_c > 0);
      d_bid     = (b_c > 0) ? b_q[b_h] : 6'd0;
      d_bresp   = 2'd0;

      // Focus traffic onto a single hot bank during bursts to slam Step 6.2 multi-master rd_q full/near-full!
      hot_bk = cyc[10:9];

      // Response ready with random stalls on all 4 read masters (stresses H3 ptw/ext backpressure too!)
      m_rd_resp_ready[0] = (cyc[7:4] == 4'hE) ? 1'b0 : r0[0];
      m_rd_resp_ready[1] = (cyc[7:4] == 4'hD) ? 1'b0 : r0[1];
      m_rd_resp_ready[2] = (cyc[7:4] == 4'hC) ? 1'b0 : r0[2];
      m_rd_resp_ready[3] = (cyc[7:4] == 4'hB) ? 1'b0 : r0[3];

      // Master 0: ICache (demand id<8 & prefetch id>=8)
      m_rd_valid[0] = 1'b0;
      free_ic = -1;
      for (int k = 0; k < 16; k++) begin
        int id_try;
        id_try = (int'(r0[7:4]) + k) & 15;
        if (!ic_inflight[id_try]) begin free_ic = id_try; break; end
      end
      if (free_ic >= 0 && r0[8]) begin
        logic [1:0] bk0;
        bk0 = cyc[6] ? hot_bk : r0[10:9];
        m_rd_valid[0]  = 1'b1;
        m_rd_addr[0]   = {24'h080000, r0[14:11], bk0, 6'd0};
        m_rd_size[0]   = 8'd63;
        m_rd_id[0]     = 4'(free_ic);
        m_rd_bypass[0] = 1'b0;
      end

      // Master 1: DCache MSHR (cacheable 64B, sequential/strided mix to trigger BOP & Bingo!)
      m_rd_valid[1] = 1'b0;
      free_dc = -1;
      for (int k = 0; k < 16; k++) begin
        int id_try;
        id_try = (int'(r0[18:15]) + k) & 15;
        if (!dc_inflight[id_try]) begin free_dc = id_try; break; end
      end
      if (free_dc >= 0 && r0[19]) begin
        logic [1:0] bk1;
        bk1 = cyc[6] ? hot_bk : r0[21:20];
        m_rd_valid[1]        = 1'b1;
        m_rd_addr[1]         = {24'h080000, r0[25:22], bk1, 6'd0};
        m_rd_size[1]         = 8'd63;
        m_rd_id[1]           = 4'(free_dc);
        m_rd_bypass[1]       = 1'b0;
        m_rd_dcache_pc_hash  = r0[37:26];
      end

      // Master 2: PTW (max 1 outstanding, mostly cacheable 64B + occasional bypass to hit both ptw_q & rd_q)
      m_rd_valid[2] = 1'b0;
      if (!ptw_inflight && r0[38]) begin
        logic [1:0] bk2;
        bk2 = cyc[6] ? hot_bk : r0[40:39];
        m_rd_valid[2]  = 1'b1;
        m_rd_addr[2]   = {24'h080000, r0[44:41], bk2, 6'd0};
        m_rd_size[2]   = 8'd63;
        m_rd_id[2]     = ptw_id;
        m_rd_bypass[2] = (r0[47:45] == 3'd7); // occasional non-cacheable bypass PTW read
      end

      // Master 3: Peripheral MMIO (max 1 outstanding, bypass 32b read)
      m_rd_valid[3] = 1'b0;
      if (!ext_inflight && r0[48]) begin
        logic [1:0] bk3;
        bk3 = cyc[6] ? hot_bk : r0[50:49];
        m_rd_valid[3]  = 1'b1;
        m_rd_addr[3]   = {24'h010000, r0[54:51], bk3, r0[58:55], 2'b00};
        m_rd_size[3]   = 8'd3; // 4B (< 32b)
        m_rd_id[3]     = 4'd0;
        m_rd_bypass[3] = 1'b1;
      end

      // External direct-to-L2 prefetch sideband
      ext_pf_valid = r2[1] && !ref_ext_nf;
      ext_pf_line  = {24'h080000, r2[7:2]};

      // Write masters (trigger RAW hazards vs up_rd_q!)
      m_wr_valid[0]  = (r1[3:0] == 4'h5);
      m_wr_addr[0]   = {24'h080000, r1[7:4], hot_bk, 6'd0};
      m_wr_data[0]   = {8{r1}};
      m_wr_strb[0]   = 64'hFFFF_FFFF_FFFF_FFFF;
      m_wr_size[0]   = 8'd63;
      m_wr_id[0]     = r1[11:8];
      m_wr_bypass[0] = 1'b0;

      m_wr_valid[1]  = (r1[15:12] == 4'hA);
      m_wr_addr[1]   = {24'h010000, r1[19:16], hot_bk, 6'd0};
      m_wr_data[1]   = {8{r2}};
      m_wr_strb[1]   = 64'h0000_0000_0000_000F;
      m_wr_size[1]   = 8'd3;
      m_wr_id[1]     = 4'd0;
      m_wr_bypass[1] = 1'b1;

      #1;
      if (dut_ext_nf !== ref_ext_nf || dut_d_arv !== ref_d_arv || dut_d_arid !== ref_d_arid ||
          dut_d_ara !== ref_d_ara || dut_d_arl !== ref_d_arl || dut_d_awv !== ref_d_awv ||
          dut_d_awid !== ref_d_awid || dut_d_awa !== ref_d_awa || dut_d_wv !== ref_d_wv ||
          dut_d_wd !== ref_d_wd || dut_d_ws !== ref_d_ws || dut_d_wl !== ref_d_wl) begin
        $display("MISMATCH tb_l2_cache_h_eq downstream cyc=%0d", cyc);
        $fatal(1);
      end
      for (int m = 0; m < L2_NR; m++) begin
        if (dut_rd_rdy[m] !== ref_rd_rdy[m] || dut_rd_acc[m] !== ref_rd_acc[m] ||
            dut_rd_aid[m] !== ref_rd_aid[m] || dut_rd_an[m] !== ref_rd_an[m] ||
            dut_rd_ani[m] !== ref_rd_ani[m] || dut_rd_rv[m] !== ref_rd_rv[m] ||
            dut_rd_rid[m] !== ref_rd_rid[m] || dut_rd_dat[m] !== ref_rd_dat[m]) begin
          $display("MISMATCH tb_l2_cache_h_eq m_rd[%0d] cyc=%0d: rdy=%b/%b an=%b/%b rv=%b/%b rid=%0d/%0d",
                   m, cyc, dut_rd_rdy[m], ref_rd_rdy[m], dut_rd_an[m], ref_rd_an[m],
                   dut_rd_rv[m], ref_rd_rv[m], dut_rd_rid[m], ref_rd_rid[m]);
          $fatal(1);
        end
      end
      for (int w = 0; w < L2_NW; w++) begin
        if (dut_wr_rdy[w] !== ref_wr_rdy[w] || dut_wr_acc[w] !== ref_wr_acc[w] ||
            dut_wr_an[w] !== ref_wr_an[w] || dut_wr_rv[w] !== ref_wr_rv[w] ||
            dut_wr_rid[w] !== ref_wr_rid[w] || dut_wr_rsp[w] !== ref_wr_rsp[w]) begin
          $display("MISMATCH tb_l2_cache_h_eq m_wr[%0d] cyc=%0d", w, cyc);
          $fatal(1);
        end
      end

      // Bookkeep master inflight trackers
      if (ref_rd_an[0]) ic_inflight[ref_rd_ani[0]] = 1'b1;
      if (ref_rd_rv[0] && m_rd_resp_ready[0]) begin ic_inflight[ref_rd_rid[0]] = 1'b0; n_ic++; end

      if (ref_rd_an[1]) dc_inflight[ref_rd_ani[1]] = 1'b1;
      if (ref_rd_rv[1] && m_rd_resp_ready[1]) begin dc_inflight[ref_rd_rid[1]] = 1'b0; n_dc++; end

      if (ref_rd_an[2]) begin ptw_inflight = 1'b1; ptw_id = ptw_id + 4'd1; end
      if (ref_rd_rv[2] && m_rd_resp_ready[2]) begin ptw_inflight = 1'b0; n_ptw++; end

      if (ref_rd_an[3]) ext_inflight = 1'b1;
      if (ref_rd_rv[3] && m_rd_resp_ready[3]) begin ext_inflight = 1'b0; n_ext++; end

      // Advance downstream queues
      if (d_rvalid && ref_d_rr) begin
        if (ar_q[ar_h].beat == ar_q[ar_h].len[0]) begin
          ar_h = (ar_h + 1) & 63;
          ar_c--;
        end else begin
          ar_q[ar_h].beat = 1'b1;
        end
      end
      if (ref_d_arv && d_arready) begin
        ar_q[ar_t] = '{v: 1'b1, id: ref_d_arid, len: ref_d_arl, beat: 1'b0, lat: r2[11:8]};
        ar_t = (ar_t + 1) & 63;
        ar_c++;
      end
      if (d_bvalid && ref_d_br) begin
        b_h = (b_h + 1) & 63;
        b_c--;
      end
      if (ref_d_wv && d_wready && ref_d_wl) begin
        b_q[b_t] = ref_d_awid;
        b_t = (b_t + 1) & 63;
        b_c++;
      end

      @(posedge clk);
    end

    $display("PASS tb_l2_cache_h_eq: %0d cyc, 0 mismatches (ic=%0d dc=%0d ptw=%0d ext=%0d)",
             NCYC, n_ic, n_dc, n_ptw, n_ext);
    $finish;
  end
endmodule
`default_nettype wire
