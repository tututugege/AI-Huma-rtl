`default_nettype none
// Cycle-exact & bit-exact equivalence testbench for Wave 9 T7 l2_cache.sv (dc_r_head_ent_q) vs frozen 8add1a7 ref_l2_cache.
module tb_l2_dc_r_eq;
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

  // Ref outputs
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

  logic [63:0] rng = 64'hDEAD_BEEF_F00D_1337;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  // Simple downstream DDR responder queue (handles 2-beat 512b reads & B resps)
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

  // Track outstanding DCache IDs (0..15) so we stress dc_r_q full/empty/wrap/pop+push
  logic [15:0] dc_inflight = 16'd0;
  int n_dc_resp = 0, n_dc_stall = 0, n_dc_sim_pop_push = 0;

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

    // Reset + SRAM sweep (L2 has 512 sets -> 600 cycles sweep)
    rst_n = 1'b0;
    for (int sw = 0; sw < 600; sw++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(sw);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      int free_id;
      @(negedge clk);
      r0 = next_rng();
      r1 = next_rng();

      // Downstream AR/R & AW/W/B responder
      d_arready = (ar_c < 60);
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
      d_awready = (b_c < 60);
      d_wready  = 1'b1;
      d_bvalid  = (b_c > 0);
      d_bid     = (b_c > 0) ? b_q[b_h] : 6'd0;
      d_bresp   = 2'd0;

      // Upstream DCache read traffic (heavy bursts + alternating ready stalls to hit dc_r_cnt 0,1,2..16!)
      // Stagger ready patterns across phases to hit both empty/1-entry pop+push AND deep queue fill/drain
      if (cyc[7:4] == 4'hF)      m_rd_resp_ready[L2_M_DCACHE_R] = 1'b0; // burst fill dc_r_q
      else if (cyc[7:4] == 4'hE) m_rd_resp_ready[L2_M_DCACHE_R] = 1'b1; // burst drain dc_r_q
      else                       m_rd_resp_ready[L2_M_DCACHE_R] = r0[0]; // random 50%

      m_rd_valid[L2_M_DCACHE_R] = 1'b0;
      free_id = -1;
      for (int k = 0; k < 16; k++) begin
        int id_try;
        id_try = (int'(r0[4:1]) + k) & 15;
        if (!dc_inflight[id_try]) begin free_id = id_try; break; end
      end
      if (free_id >= 0 && r0[6:5] != 2'b00) begin
        m_rd_valid[L2_M_DCACHE_R] = 1'b1;
        // RAM addresses in [0x8000_0000 ..], 64B aligned, small working set (64 lines -> mix of hits & misses!)
        m_rd_addr[L2_M_DCACHE_R]  = {24'h080000, r0[12:7], 6'd0};
        m_rd_size[L2_M_DCACHE_R]  = 8'd63;
        m_rd_id[L2_M_DCACHE_R]    = 4'(free_id);
        m_rd_bypass[L2_M_DCACHE_R]= 1'b0;
        m_rd_dcache_pc_hash       = r0[24:13];
      end

      // Occasional DCache 64B writeback
      m_wr_valid[L2_M_DCACHE_W] = (r0[28:25] == 4'h3);
      m_wr_addr[L2_M_DCACHE_W]  = {24'h080000, r1[5:0], 6'd0};
      m_wr_data[L2_M_DCACHE_W]  = {8{r1}};
      m_wr_strb[L2_M_DCACHE_W]  = 64'hFFFF_FFFF_FFFF_FFFF;
      m_wr_size[L2_M_DCACHE_W]  = 8'd63;
      m_wr_id[L2_M_DCACHE_W]    = r1[9:6];

      #1;
      // Compare ALL outputs between ref_l2_cache and l2_cache
      if (dut_ext_nf !== ref_ext_nf || dut_d_arv !== ref_d_arv || dut_d_arid !== ref_d_arid ||
          dut_d_ara !== ref_d_ara || dut_d_arl !== ref_d_arl || dut_d_awv !== ref_d_awv ||
          dut_d_awid !== ref_d_awid || dut_d_awa !== ref_d_awa || dut_d_wv !== ref_d_wv ||
          dut_d_wd !== ref_d_wd || dut_d_ws !== ref_d_ws || dut_d_wl !== ref_d_wl) begin
        $display("MISMATCH tb_l2_dc_r_eq downstream cyc=%0d", cyc);
        $fatal(1);
      end
      for (int m = 0; m < L2_NR; m++) begin
        if (dut_rd_rdy[m] !== ref_rd_rdy[m] || dut_rd_acc[m] !== ref_rd_acc[m] ||
            dut_rd_aid[m] !== ref_rd_aid[m] || dut_rd_an[m] !== ref_rd_an[m] ||
            dut_rd_ani[m] !== ref_rd_ani[m] || dut_rd_rv[m] !== ref_rd_rv[m] ||
            dut_rd_rid[m] !== ref_rd_rid[m] || dut_rd_dat[m] !== ref_rd_dat[m]) begin
          $display("MISMATCH tb_l2_dc_r_eq m_rd[%0d] cyc=%0d: rv=%b/%b rid=%0d/%0d dat0=%h/%h acc=%b/%b",
                   m, cyc, dut_rd_rv[m], ref_rd_rv[m], dut_rd_rid[m], ref_rd_rid[m],
                   dut_rd_dat[m][63:0], ref_rd_dat[m][63:0], dut_rd_acc[m], ref_rd_acc[m]);
          $fatal(1);
        end
      end
      for (int w = 0; w < L2_NW; w++) begin
        if (dut_wr_rdy[w] !== ref_wr_rdy[w] || dut_wr_acc[w] !== ref_wr_acc[w] ||
            dut_wr_rv[w] !== ref_wr_rv[w] || dut_wr_rid[w] !== ref_wr_rid[w] ||
            dut_wr_rsp[w] !== ref_wr_rsp[w]) begin
          $display("MISMATCH tb_l2_dc_r_eq m_wr[%0d] cyc=%0d", w, cyc);
          $fatal(1);
        end
      end

      // Bookkeep DCache inflight & downstream queues
      if (ref_rd_an[L2_M_DCACHE_R]) dc_inflight[ref_rd_ani[L2_M_DCACHE_R]] = 1'b1;
      if (ref_rd_rv[L2_M_DCACHE_R] && m_rd_resp_ready[L2_M_DCACHE_R]) begin
        dc_inflight[ref_rd_rid[L2_M_DCACHE_R]] = 1'b0;
        n_dc_resp++;
      end else if (ref_rd_rv[L2_M_DCACHE_R]) begin
        n_dc_stall++;
      end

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
        ar_q[ar_t] = '{v: 1'b1, id: ref_d_arid, len: ref_d_arl, beat: 1'b0, lat: r1[13:10]};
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

    $display("PASS tb_l2_dc_r_eq: %0d cyc, 0 mismatches (dc_resp=%0d dc_stall=%0d)",
             NCYC, n_dc_resp, n_dc_stall);
    $finish;
  end
endmodule
`default_nettype wire
