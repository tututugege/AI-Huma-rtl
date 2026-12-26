`default_nettype none
// Cycle-by-cycle side-by-side equivalence test: new l2_cache (P&R 0-cyc) vs frozen 2f1a3a2 l2_cache_ref
module eq_l2_top
  import l2_pkg::*;
  import ttg_sram_pkg::*;
#(
  parameter int NCYC = 60000
);
  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                     rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;

  // Shared inputs
  logic         m_rd_valid      [L2_NR];
  logic [31:0]  m_rd_addr       [L2_NR];
  logic [7:0]   m_rd_size       [L2_NR];
  logic [3:0]   m_rd_id         [L2_NR];
  logic         m_rd_bypass     [L2_NR];
  logic         m_rd_resp_ready [L2_NR];
  logic [11:0]  m_rd_dcache_pc_hash;

  logic         m_wr_valid      [L2_NW];
  logic [31:0]  m_wr_addr       [L2_NW];
  logic [511:0] m_wr_data       [L2_NW];
  logic [63:0]  m_wr_strb       [L2_NW];
  logic [7:0]   m_wr_size       [L2_NW];
  logic [3:0]   m_wr_id         [L2_NW];
  logic         m_wr_bypass     [L2_NW];
  logic         m_wr_resp_ready [L2_NW];

  logic         d_arready;
  logic         d_rvalid;
  logic [5:0]   d_rid;
  logic [255:0] d_rdata;
  logic         d_awready;
  logic         d_wready;
  logic         d_bvalid;
  logic [5:0]   d_bid;
  logic [1:0]   d_bresp;

  // REF outputs
  logic         r_rd_req_ready  [L2_NR], d_rd_req_ready  [L2_NR];
  logic         r_rd_accepted   [L2_NR], d_rd_accepted   [L2_NR];
  logic [3:0]   r_rd_accepted_id[L2_NR], d_rd_accepted_id[L2_NR];
  logic         r_rd_acc_new    [L2_NR], d_rd_acc_new    [L2_NR];
  logic [3:0]   r_rd_acc_new_id [L2_NR], d_rd_acc_new_id [L2_NR];
  logic         r_rd_resp_valid [L2_NR], d_rd_resp_valid [L2_NR];
  logic [3:0]   r_rd_resp_id    [L2_NR], d_rd_resp_id    [L2_NR];
  logic [511:0] r_rd_resp_data  [L2_NR], d_rd_resp_data  [L2_NR];

  logic         r_wr_req_ready  [L2_NW], d_wr_req_ready  [L2_NW];
  logic         r_wr_accepted   [L2_NW], d_wr_accepted   [L2_NW];
  logic         r_wr_acc_new    [L2_NW], d_wr_acc_new    [L2_NW];
  logic         r_wr_resp_valid [L2_NW], d_wr_resp_valid [L2_NW];
  logic [3:0]   r_wr_resp_id    [L2_NW], d_wr_resp_id    [L2_NW];
  logic [1:0]   r_wr_resp_resp  [L2_NW], d_wr_resp_resp  [L2_NW];

  logic         r_d_arvalid, d_d_arvalid;
  logic [5:0]   r_d_arid,    d_d_arid;
  logic [31:0]  r_d_araddr,  d_d_araddr;
  logic [7:0]   r_d_arlen,   d_d_arlen;
  logic         r_d_rready,  d_d_rready;
  logic         r_d_awvalid, d_d_awvalid;
  logic [5:0]   r_d_awid,    d_d_awid;
  logic [31:0]  r_d_awaddr,  d_d_awaddr;
  logic [7:0]   r_d_awlen,   d_d_awlen;
  logic         r_d_wvalid,  d_d_wvalid;
  logic [255:0] r_d_wdata,   d_d_wdata;
  logic [31:0]  r_d_wstrb,   d_d_wstrb;
  logic         r_d_wlast,   d_d_wlast;
  logic         r_d_bready,  d_d_bready;

  l2_cache_ref u_ref (
    .clk, .rst_n, .rst_sw_addr,
    .m_rd_valid, .m_rd_addr, .m_rd_size, .m_rd_id, .m_rd_bypass, .m_rd_resp_ready,
    .m_rd_dcache_pc_hash,
    .m_rd_req_ready  (r_rd_req_ready),
    .m_rd_accepted   (r_rd_accepted),
    .m_rd_accepted_id(r_rd_accepted_id),
    .m_rd_acc_new    (r_rd_acc_new),
    .m_rd_acc_new_id (r_rd_acc_new_id),
    .m_rd_resp_valid (r_rd_resp_valid),
    .m_rd_resp_id    (r_rd_resp_id),
    .m_rd_resp_data  (r_rd_resp_data),
    .m_wr_valid, .m_wr_addr, .m_wr_data, .m_wr_strb, .m_wr_size, .m_wr_id, .m_wr_bypass, .m_wr_resp_ready,
    .m_wr_req_ready  (r_wr_req_ready),
    .m_wr_accepted   (r_wr_accepted),
    .m_wr_acc_new    (r_wr_acc_new),
    .m_wr_resp_valid (r_wr_resp_valid),
    .m_wr_resp_id    (r_wr_resp_id),
    .m_wr_resp_resp  (r_wr_resp_resp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata,
    .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid(r_d_arvalid), .d_arid(r_d_arid), .d_araddr(r_d_araddr), .d_arlen(r_d_arlen), .d_rready(r_d_rready),
    .d_awvalid(r_d_awvalid), .d_awid(r_d_awid), .d_awaddr(r_d_awaddr), .d_awlen(r_d_awlen),
    .d_wvalid(r_d_wvalid), .d_wdata(r_d_wdata), .d_wstrb(r_d_wstrb), .d_wlast(r_d_wlast), .d_bready(r_d_bready)
  );

  l2_cache u_dut (
    .clk, .rst_n, .rst_sw_addr,
    .m_rd_valid, .m_rd_addr, .m_rd_size, .m_rd_id, .m_rd_bypass, .m_rd_resp_ready,
    .m_rd_dcache_pc_hash,
    .ext_pf_valid    (1'b0),
    .ext_pf_line     ('0),
    .ext_pf_near_full(),
    .m_rd_req_ready  (d_rd_req_ready),
    .m_rd_accepted   (d_rd_accepted),
    .m_rd_accepted_id(d_rd_accepted_id),
    .m_rd_acc_new    (d_rd_acc_new),
    .m_rd_acc_new_id (d_rd_acc_new_id),
    .m_rd_resp_valid (d_rd_resp_valid),
    .m_rd_resp_id    (d_rd_resp_id),
    .m_rd_resp_data  (d_rd_resp_data),
    .m_wr_valid, .m_wr_addr, .m_wr_data, .m_wr_strb, .m_wr_size, .m_wr_id, .m_wr_bypass, .m_wr_resp_ready,
    .m_wr_req_ready  (d_wr_req_ready),
    .m_wr_accepted   (d_wr_accepted),
    .m_wr_acc_new    (d_wr_acc_new),
    .m_wr_resp_valid (d_wr_resp_valid),
    .m_wr_resp_id    (d_wr_resp_id),
    .m_wr_resp_resp  (d_wr_resp_resp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata,
    .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid(d_d_arvalid), .d_arid(d_d_arid), .d_araddr(d_d_araddr), .d_arlen(d_d_arlen), .d_rready(d_d_rready),
    .d_awvalid(d_d_awvalid), .d_awid(d_d_awid), .d_awaddr(d_d_awaddr), .d_awlen(d_d_awlen),
    .d_wvalid(d_d_wvalid), .d_wdata(d_d_wdata), .d_wstrb(d_d_wstrb), .d_wlast(d_d_wlast), .d_bready(d_d_bready)
  );

  // Simple downstream AXI4 slave scoreboard (tracks in-flight ARs and AW/Ws)
  typedef struct {
    logic        v;
    logic [5:0]  id;
    logic [31:0] addr;
    logic        len;
    logic        beat;
    int          delay;
  } pend_r_t;

  typedef struct {
    logic        v;
    logic        w_done;
    logic [5:0]  id;
    int          delay;
  } pend_b_t;

  localparam int PEND_N = 64;
  pend_r_t pend_r [PEND_N];
  pend_b_t pend_b [PEND_N];
  int      wr_aw_head, wr_aw_tail;
  logic [5:0] wr_aw_fifo [PEND_N];

  // PRNG (xorshift64*)
  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x = x ^ (x >> 12);
    x = x ^ (x << 25);
    x = x ^ (x >> 27);
    rng = x;
    return x * 64'h2545_F491_4F6C_DD1D;
  endfunction

  function automatic logic [31:0] gen_addr(input logic [63:0] r, input logic allow_off);
    logic [1:0]  bk;
    logic [8:0]  st;
    logic [14:0] tg;
    logic [5:0]  off;
    bk  = r[1:0];
    st  = {7'd0, r[3:2]};     // 4 hot sets to maximize 8-way conflicts & dirty evictions!
    tg  = {11'h400, r[7:4]};  // RAM address 0x8000_0000+, 16 tags -> heavy conflict evictions!
    off = allow_off ? r[13:8] : 6'd0;
    return {tg, st, bk, off};
  endfunction

  int cyc;
  int cnt_ar, cnt_aw, cnt_w, cnt_b, cnt_r_resp, cnt_b_resp, cnt_byp_rd, cnt_byp_wr;

  task automatic check_eq(input int c);
    for (int m = 0; m < L2_NR; m++) begin
      if (d_rd_req_ready[m]   !== r_rd_req_ready[m]   ||
          d_rd_accepted[m]    !== r_rd_accepted[m]    ||
          d_rd_accepted_id[m] !== r_rd_accepted_id[m] ||
          d_rd_acc_new[m]     !== r_rd_acc_new[m]     ||
          d_rd_acc_new_id[m]  !== r_rd_acc_new_id[m]  ||
          d_rd_resp_valid[m]  !== r_rd_resp_valid[m]  ||
          d_rd_resp_id[m]     !== r_rd_resp_id[m]     ||
          d_rd_resp_data[m]   !== r_rd_resp_data[m]) begin
        $display("FAIL L2 EQ cyc=%0d master_rd=%0d req_rdy=%b/%b acc=%b/%b resp_v=%b/%b id=%h/%h data_eq=%b",
                 c, m, d_rd_req_ready[m], r_rd_req_ready[m], d_rd_accepted[m], r_rd_accepted[m],
                 d_rd_resp_valid[m], r_rd_resp_valid[m], d_rd_resp_id[m], r_rd_resp_id[m],
                 (d_rd_resp_data[m] === r_rd_resp_data[m]));
        $fatal(1, "L2 read port mismatch");
      end
    end
    for (int w = 0; w < L2_NW; w++) begin
      if (d_wr_req_ready[w]  !== r_wr_req_ready[w]  ||
          d_wr_accepted[w]   !== r_wr_accepted[w]   ||
          d_wr_acc_new[w]    !== r_wr_acc_new[w]    ||
          d_wr_resp_valid[w] !== r_wr_resp_valid[w] ||
          d_wr_resp_id[w]    !== r_wr_resp_id[w]    ||
          d_wr_resp_resp[w]  !== r_wr_resp_resp[w]) begin
        $display("FAIL L2 EQ cyc=%0d master_wr=%0d req_rdy=%b/%b resp_v=%b/%b id=%h/%h resp=%h/%h",
                 c, w, d_wr_req_ready[w], r_wr_req_ready[w],
                 d_wr_resp_valid[w], r_wr_resp_valid[w], d_wr_resp_id[w], r_wr_resp_id[w],
                 d_wr_resp_resp[w], r_wr_resp_resp[w]);
        $fatal(1, "L2 write port mismatch");
      end
    end
    if (d_d_arvalid !== r_d_arvalid || d_d_arid !== r_d_arid ||
        d_d_araddr  !== r_d_araddr  || d_d_arlen !== r_d_arlen || d_d_rready !== r_d_rready) begin
      $display("FAIL L2 EQ cyc=%0d d_ar v=%b/%b id=%h/%h addr=%h/%h len=%h/%h",
               c, d_d_arvalid, r_d_arvalid, d_d_arid, r_d_arid, d_d_araddr, r_d_araddr, d_d_arlen, r_d_arlen);
      $fatal(1, "L2 downstream AR mismatch");
    end
    if (d_d_awvalid !== r_d_awvalid || d_d_awid !== r_d_awid ||
        d_d_awaddr  !== r_d_awaddr  || d_d_awlen !== r_d_awlen ||
        d_d_wvalid  !== r_d_wvalid  || d_d_wdata !== r_d_wdata ||
        d_d_wstrb   !== r_d_wstrb   || d_d_wlast !== r_d_wlast || d_d_bready !== r_d_bready) begin
      $display("FAIL L2 EQ cyc=%0d d_aw/w awv=%b/%b awid=%h/%h awaddr=%h/%h wv=%b/%b wlast=%b/%b wstrb=%h/%h wdata_eq=%b",
               c, d_d_awvalid, r_d_awvalid, d_d_awid, r_d_awid, d_d_awaddr, r_d_awaddr,
               d_d_wvalid, r_d_wvalid, d_d_wlast, r_d_wlast, d_d_wstrb, r_d_wstrb,
               (d_d_wdata === r_d_wdata));
      $fatal(1, "L2 downstream AW/W mismatch");
    end
  endtask

  initial begin
    rng = 64'hCAFE_BABE_1234_5678;
    rst_n = 1'b0;
    rst_sw_addr = '0;
    for (int m = 0; m < L2_NR; m++) begin
      m_rd_valid[m] = 1'b0; m_rd_addr[m] = '0; m_rd_size[m] = 8'd63;
      m_rd_id[m] = '0; m_rd_bypass[m] = 1'b0; m_rd_resp_ready[m] = 1'b1;
    end
    m_rd_dcache_pc_hash = 12'd0;
    for (int w = 0; w < L2_NW; w++) begin
      m_wr_valid[w] = 1'b0; m_wr_addr[w] = '0; m_wr_data[w] = '0;
      m_wr_strb[w] = '0; m_wr_size[w] = 8'd63; m_wr_id[w] = '0;
      m_wr_bypass[w] = 1'b0; m_wr_resp_ready[w] = 1'b1;
    end
    d_arready = 1'b0; d_rvalid = 1'b0; d_rid = '0; d_rdata = '0;
    d_awready = 1'b0; d_wready = 1'b0; d_bvalid = 1'b0; d_bid = '0; d_bresp = '0;
    for (int i = 0; i < PEND_N; i++) begin
      pend_r[i] = '{default: '0};
      pend_b[i] = '{default: '0};
    end
    wr_aw_head = 0; wr_aw_tail = 0;
    cnt_ar = 0; cnt_aw = 0; cnt_w = 0; cnt_b = 0;
    cnt_r_resp = 0; cnt_b_resp = 0; cnt_byp_rd = 0; cnt_byp_wr = 0;

    // Reset sweep (full SRAM_SWEEP_CYCLES so all Tag/PHT SRAMs initialize cleanly)
    for (int i = 0; i < SRAM_SWEEP_CYCLES; i++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    #1;
    rst_n = 1'b1;

    for (cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      logic        r_sent, b_sent;
      int          pidx;

      // Sample current Moore/comb outputs BEFORE clock edge and check exact equivalence
      #1;
      check_eq(cyc);

      // Track downstream handshakes that will occur on this posedge
      if (r_d_arvalid && d_arready) begin
        cnt_ar++;
        for (int i = 0; i < PEND_N; i++) begin
          if (!pend_r[i].v) begin
            r0 = next_rng();
            pend_r[i] = '{v: 1'b1, id: r_d_arid, addr: r_d_araddr, len: r_d_arlen[0],
                          beat: 1'b0, delay: int'(r0[2:0]) + 1};
            break;
          end
        end
      end
      if (r_d_awvalid && d_awready) begin
        cnt_aw++;
        wr_aw_fifo[wr_aw_tail % PEND_N] = r_d_awid;
        wr_aw_tail++;
      end
      if (r_d_wvalid && d_wready) begin
        cnt_w++;
        if (r_d_wlast) begin
          logic [5:0] wid;
          wid = wr_aw_fifo[wr_aw_head % PEND_N];
          wr_aw_head++;
          for (int i = 0; i < PEND_N; i++) begin
            if (!pend_b[i].v) begin
              r0 = next_rng();
              pend_b[i] = '{v: 1'b1, w_done: 1'b1, id: wid, delay: int'(r0[2:0]) + 1};
              break;
            end
          end
        end
      end
      for (int m = 0; m < L2_NR; m++) begin
        if (r_rd_resp_valid[m] && m_rd_resp_ready[m]) cnt_r_resp++;
      end
      for (int w = 0; w < L2_NW; w++) begin
        if (r_wr_resp_valid[w] && m_wr_resp_ready[w]) cnt_b_resp++;
      end

      @(posedge clk);
      #1;

      // Drive next cycle's inputs cleanly after posedge
      r0 = next_rng();
      d_arready = (r0[2:0] != 3'd0);
      d_awready = (r0[5:3] != 3'd0);
      d_wready  = (r0[8:6] != 3'd0);

      // Decrement delays & emit at most 1 R beat and 1 B response
      r_sent = 1'b0;
      d_rvalid = 1'b0; d_rid = '0; d_rdata = '0;
      for (int i = 0; i < PEND_N; i++) begin
        if (pend_r[i].v) begin
          if (pend_r[i].delay > 0) pend_r[i].delay--;
          else if (!r_sent) begin
            r1 = next_rng();
            d_rvalid = 1'b1;
            d_rid    = pend_r[i].id;
            d_rdata  = {r1, r1 ^ 64'hA5A5_5A5A_1111_2222,
                        {pend_r[i].addr, 24'hC0FFEE, 7'd0, pend_r[i].beat},
                        r1 ^ 64'hDEAD_BEEF_F00D_CAFE};
            r_sent = 1'b1;
            if (pend_r[i].beat == pend_r[i].len) pend_r[i].v = 1'b0;
            else                                 pend_r[i].beat = 1'b1;
          end
        end
      end

      b_sent = 1'b0;
      d_bvalid = 1'b0; d_bid = '0; d_bresp = 2'd0;
      for (int i = 0; i < PEND_N; i++) begin
        if (pend_b[i].v) begin
          if (pend_b[i].delay > 0) pend_b[i].delay--;
          else if (!b_sent) begin
            r1 = next_rng();
            d_bvalid = 1'b1;
            d_bid    = pend_b[i].id;
            d_bresp  = r1[1:0];
            pend_b[i].v = 1'b0;
            b_sent = 1'b1;
            cnt_b++;
          end
        end
      end

      // Upstream read masters (4 masters)
      r0 = next_rng();
      m_rd_dcache_pc_hash = r0[11:0];
      for (int m = 0; m < L2_NR; m++) begin
        r1 = next_rng();
        m_rd_resp_ready[m] = (r1[2:0] != 3'd0); // occasional backpressure
        if (r1[4:3] != 2'd0) begin
          logic is_byp;
          is_byp = (m == 3) ? (r1[5] || r1[6]) : (m == 1) ? (r1[7:5] == 3'd0) : 1'b0;
          m_rd_valid[m]  = 1'b1;
          m_rd_bypass[m] = is_byp;
          m_rd_addr[m]   = gen_addr(r1 >> 8, is_byp);
          m_rd_size[m]   = is_byp ? (r1[24] ? 8'd7 : 8'd39) : 8'd63;
          m_rd_id[m]     = r1[28:25];
          if (is_byp) cnt_byp_rd++;
        end else begin
          m_rd_valid[m] = 1'b0;
        end
      end

      // Upstream write masters (2 masters: WB full cacheable + bypass partial/full)
      for (int w = 0; w < L2_NW; w++) begin
        r1 = next_rng();
        m_wr_resp_ready[w] = (r1[2:0] != 3'd0);
        if (r1[4:3] == 2'd1) begin
          logic is_byp;
          is_byp = (w == 1) ? (r1[5] || r1[6]) : (r1[7:5] == 3'd0);
          m_wr_valid[w]  = 1'b1;
          m_wr_bypass[w] = is_byp;
          m_wr_addr[w]   = gen_addr(r1 >> 8, is_byp);
          m_wr_size[w]   = is_byp ? (r1[24] ? 8'd3 : 8'd47) : 8'd63;
          m_wr_id[w]     = r1[28:25];
          m_wr_strb[w]   = is_byp ? (r1[24] ? {56'd0, r1[36:29]} : {r1[63:32], r1[63:32]})
                                  : 64'hFFFF_FFFF_FFFF_FFFF;
          m_wr_data[w]   = {r1 ^ 64'h7777_1111_AAAA_0007 ^ {32'(cyc), 32'(w)},
                            r1 ^ 64'h6666_2222_BBBB_0006 ^ {32'(cyc), 32'(w)},
                            r1 ^ 64'h5555_3333_CCCC_0005 ^ {32'(cyc), 32'(w)},
                            r1 ^ 64'h4444_4444_DDDD_0004 ^ {32'(cyc), 32'(w)},
                            r1 ^ 64'h3333_5555_EEEE_0003 ^ {32'(cyc), 32'(w)},
                            r1 ^ 64'h2222_6666_FFFF_0002 ^ {32'(cyc), 32'(w)},
                            r1 ^ 64'h1111_7777_9999_0001 ^ {32'(cyc), 32'(w)},
                            r1 ^ 64'h0000_8888_8888_0000 ^ {32'(cyc), 32'(w)}};
          if (is_byp) cnt_byp_wr++;
        end else begin
          m_wr_valid[w] = 1'b0;
        end
      end
    end

    $display("PASS L2 EQ: %0d cycles 0 mismatches (ar=%0d aw=%0d w=%0d b=%0d r_resp=%0d b_resp=%0d byp_rd=%0d byp_wr=%0d)",
             NCYC, cnt_ar, cnt_aw, cnt_w, cnt_b, cnt_r_resp, cnt_b_resp, cnt_byp_rd, cnt_byp_wr);
    $finish;
  end
endmodule
`default_nettype wire
