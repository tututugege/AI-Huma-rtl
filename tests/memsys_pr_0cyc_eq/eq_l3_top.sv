`default_nettype none
// Cycle-by-cycle side-by-side equivalence test: new l3_cache (P&R 0-cyc) vs frozen 2f1a3a2 l3_cache_ref
module eq_l3_top
  import l3_pkg::*;
  import ttg_sram_pkg::*;
#(
  parameter int NCYC = 60000
);
  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic                     rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;

  // Shared upstream inputs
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

  // Shared downstream inputs
  logic         d_arready;
  logic         d_rvalid;
  logic [5:0]   d_rid;
  logic [255:0] d_rdata;
  logic         d_awready;
  logic         d_wready;
  logic         d_bvalid;
  logic [5:0]   d_bid;
  logic [1:0]   d_bresp;

  // REF & DUT outputs
  logic         r_up_arready, d_up_arready;
  logic         r_up_rvalid,  d_up_rvalid;
  logic [5:0]   r_up_rid,     d_up_rid;
  logic [255:0] r_up_rdata,   d_up_rdata;
  logic         r_up_rlast,   d_up_rlast;
  logic         r_up_awready, d_up_awready;
  logic         r_up_wready,  d_up_wready;
  logic         r_up_bvalid,  d_up_bvalid;
  logic [5:0]   r_up_bid,     d_up_bid;
  logic [1:0]   r_up_bresp,   d_up_bresp;

  logic         r_d_arvalid,  d_d_arvalid;
  logic [5:0]   r_d_arid,     d_d_arid;
  logic [31:0]  r_d_araddr,   d_d_araddr;
  logic [7:0]   r_d_arlen,    d_d_arlen;
  logic         r_d_rready,   d_d_rready;
  logic         r_d_awvalid,  d_d_awvalid;
  logic [5:0]   r_d_awid,     d_d_awid;
  logic [31:0]  r_d_awaddr,   d_d_awaddr;
  logic [7:0]   r_d_awlen,    d_d_awlen;
  logic         r_d_wvalid,   d_d_wvalid;
  logic [255:0] r_d_wdata,    d_d_wdata;
  logic [31:0]  r_d_wstrb,    d_d_wstrb;
  logic         r_d_wlast,    d_d_wlast;
  logic         r_d_bready,   d_d_bready;

  l3_cache_ref u_ref (
    .clk, .rst_n, .rst_sw_addr,
    .up_arvalid, .up_arid, .up_araddr, .up_arlen, .up_rready,
    .up_awvalid, .up_awid, .up_awaddr, .up_awlen,
    .up_wvalid, .up_wdata, .up_wstrb, .up_wlast, .up_bready,
    .up_arready(r_up_arready), .up_rvalid(r_up_rvalid), .up_rid(r_up_rid),
    .up_rdata(r_up_rdata), .up_rlast(r_up_rlast),
    .up_awready(r_up_awready), .up_wready(r_up_wready),
    .up_bvalid(r_up_bvalid), .up_bid(r_up_bid), .up_bresp(r_up_bresp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata,
    .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid(r_d_arvalid), .d_arid(r_d_arid), .d_araddr(r_d_araddr), .d_arlen(r_d_arlen), .d_rready(r_d_rready),
    .d_awvalid(r_d_awvalid), .d_awid(r_d_awid), .d_awaddr(r_d_awaddr), .d_awlen(r_d_awlen),
    .d_wvalid(r_d_wvalid), .d_wdata(r_d_wdata), .d_wstrb(r_d_wstrb), .d_wlast(r_d_wlast), .d_bready(r_d_bready)
  );

  l3_cache u_dut (
    .clk, .rst_n, .rst_sw_addr,
    .up_arvalid, .up_arid, .up_araddr, .up_arlen, .up_rready,
    .up_awvalid, .up_awid, .up_awaddr, .up_awlen,
    .up_wvalid, .up_wdata, .up_wstrb, .up_wlast, .up_bready,
    .up_arready(d_up_arready), .up_rvalid(d_up_rvalid), .up_rid(d_up_rid),
    .up_rdata(d_up_rdata), .up_rlast(d_up_rlast),
    .up_awready(d_up_awready), .up_wready(d_up_wready),
    .up_bvalid(d_up_bvalid), .up_bid(d_up_bid), .up_bresp(d_up_bresp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata,
    .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid(d_d_arvalid), .d_arid(d_d_arid), .d_araddr(d_d_araddr), .d_arlen(d_d_arlen), .d_rready(d_d_rready),
    .d_awvalid(d_d_awvalid), .d_awid(d_d_awid), .d_awaddr(d_d_awaddr), .d_awlen(d_d_awlen),
    .d_wvalid(d_d_wvalid), .d_wdata(d_d_wdata), .d_wstrb(d_d_wstrb), .d_wlast(d_d_wlast), .d_bready(d_d_bready)
  );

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
    logic [5:0]  id;
    int          delay;
  } pend_b_t;

  localparam int PEND_N = 64;
  pend_r_t    pend_r [PEND_N];
  pend_b_t    pend_b [PEND_N];
  int         wr_aw_head, wr_aw_tail;
  logic [5:0] wr_aw_fifo [PEND_N];

  // Track upstream W beats owed for accepted upstream AWs
  int         up_w_beats_owed;
  logic       up_w_is_full;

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

  function automatic logic [31:0] gen_addr(input logic [63:0] r, input logic allow_hi32);
    logic [1:0]  sl_raw;
    logic [11:0] st;
    logic [11:0] tg;
    logic [5:0]  off;
    sl_raw = r[1:0];
    // Use 2 sets with varying set[7:6] so XOR slice hash (slice = addr[7:6] ^ set[7:6]) is heavily exercised!
    st     = {4'd0, r[3:2], 5'd0, r[4]};
    // 24 tags in 0x8000_0000+ (16-way -> guaranteed heavy dirty evictions on all 4 slices!)
    tg     = {7'h40, r[9:5]};
    off    = allow_hi32 ? {r[10], 5'd0} : 6'd0;
    return {tg, st, sl_raw, off};
  endfunction

  int cyc;
  int cnt_dn_ar, cnt_dn_aw, cnt_dn_w, cnt_dn_b, cnt_up_r, cnt_up_b, cnt_byp_aw, cnt_evict_aw;

  task automatic check_eq(input int c);
    if (d_up_arready !== r_up_arready || d_up_rvalid !== r_up_rvalid ||
        d_up_rid     !== r_up_rid     || d_up_rdata  !== r_up_rdata  || d_up_rlast !== r_up_rlast ||
        d_up_awready !== r_up_awready || d_up_wready !== r_up_wready ||
        d_up_bvalid  !== r_up_bvalid  || d_up_bid    !== r_up_bid    || d_up_bresp !== r_up_bresp) begin
      $display("FAIL L3 EQ cyc=%0d up ar_rdy=%b/%b rv=%b/%b rid=%h/%h rlast=%b/%b rdata_eq=%b aw_rdy=%b/%b w_rdy=%b/%b bv=%b/%b bid=%h/%h",
               c, d_up_arready, r_up_arready, d_up_rvalid, r_up_rvalid, d_up_rid, r_up_rid,
               d_up_rlast, r_up_rlast, (d_up_rdata === r_up_rdata),
               d_up_awready, r_up_awready, d_up_wready, r_up_wready,
               d_up_bvalid, r_up_bvalid, d_up_bid, r_up_bid);
      $fatal(1, "L3 upstream port mismatch");
    end
    if (d_d_arvalid !== r_d_arvalid || d_d_arid !== r_d_arid ||
        d_d_araddr  !== r_d_araddr  || d_d_arlen !== r_d_arlen || d_d_rready !== r_d_rready) begin
      $display("FAIL L3 EQ cyc=%0d d_ar v=%b/%b id=%h/%h addr=%h/%h len=%h/%h",
               c, d_d_arvalid, r_d_arvalid, d_d_arid, r_d_arid, d_d_araddr, r_d_araddr, d_d_arlen, r_d_arlen);
      $fatal(1, "L3 downstream AR mismatch");
    end
    if (d_d_awvalid !== r_d_awvalid || d_d_awid !== r_d_awid ||
        d_d_awaddr  !== r_d_awaddr  || d_d_awlen !== r_d_awlen ||
        d_d_wvalid  !== r_d_wvalid  || d_d_wdata !== r_d_wdata ||
        d_d_wstrb   !== r_d_wstrb   || d_d_wlast !== r_d_wlast || d_d_bready !== r_d_bready) begin
      $display("FAIL L3 EQ cyc=%0d d_aw/w awv=%b/%b awid=%h/%h awaddr=%h/%h wv=%b/%b wlast=%b/%b wstrb=%h/%h wdata_eq=%b",
               c, d_d_awvalid, r_d_awvalid, d_d_awid, r_d_awid, d_d_awaddr, r_d_awaddr,
               d_d_wvalid, r_d_wvalid, d_d_wlast, r_d_wlast, d_d_wstrb, r_d_wstrb,
               (d_d_wdata === r_d_wdata));
      $fatal(1, "L3 downstream AW/W mismatch");
    end
  endtask

  initial begin
    rng = 64'h9E37_79B9_7F4A_7C15;
    rst_n = 1'b0;
    rst_sw_addr = '0;
    up_arvalid = 1'b0; up_arid = '0; up_araddr = '0; up_arlen = '0; up_rready = 1'b1;
    up_awvalid = 1'b0; up_awid = '0; up_awaddr = '0; up_awlen = '0;
    up_wvalid  = 1'b0; up_wdata = '0; up_wstrb = '0; up_wlast = 1'b0; up_bready = 1'b1;
    d_arready = 1'b0; d_rvalid = 1'b0; d_rid = '0; d_rdata = '0;
    d_awready = 1'b0; d_wready = 1'b0; d_bvalid = 1'b0; d_bid = '0; d_bresp = '0;
    for (int i = 0; i < PEND_N; i++) begin
      pend_r[i] = '{default: '0};
      pend_b[i] = '{default: '0};
    end
    wr_aw_head = 0; wr_aw_tail = 0;
    up_w_beats_owed = 0; up_w_is_full = 1'b1;
    cnt_dn_ar = 0; cnt_dn_aw = 0; cnt_dn_w = 0; cnt_dn_b = 0;
    cnt_up_r = 0; cnt_up_b = 0; cnt_byp_aw = 0; cnt_evict_aw = 0;

    for (int i = 0; i < SRAM_SWEEP_CYCLES; i++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    #1;
    rst_n = 1'b1;

    for (cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1;
      logic        r_sent, b_sent;

      #1;
      check_eq(cyc);

      // Track handshakes
      if (up_awvalid && r_up_awready) begin
        up_w_beats_owed += (up_awlen[0] ? 2 : 1);
      end
      if (up_wvalid && r_up_wready && up_w_beats_owed > 0) begin
        up_w_beats_owed--;
      end
      if (r_up_rvalid && up_rready) cnt_up_r++;
      if (r_up_bvalid && up_bready) cnt_up_b++;

      if (r_d_arvalid && d_arready) begin
        cnt_dn_ar++;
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
        cnt_dn_aw++;
        if (r_d_awlen[0]) cnt_evict_aw++;
        wr_aw_fifo[wr_aw_tail % PEND_N] = r_d_awid;
        wr_aw_tail++;
      end
      if (r_d_wvalid && d_wready) begin
        cnt_dn_w++;
        if (r_d_wlast) begin
          logic [5:0] wid;
          wid = wr_aw_fifo[wr_aw_head % PEND_N];
          wr_aw_head++;
          for (int i = 0; i < PEND_N; i++) begin
            if (!pend_b[i].v) begin
              r0 = next_rng();
              pend_b[i] = '{v: 1'b1, id: wid, delay: int'(r0[2:0]) + 1};
              break;
            end
          end
        end
      end

      @(posedge clk);
      #1;

      // Downstream responder
      r0 = next_rng();
      d_arready = (r0[2:0] != 3'd0);
      d_awready = (r0[5:3] != 3'd0);
      d_wready  = (r0[8:6] != 3'd0);

      r_sent = 1'b0;
      d_rvalid = 1'b0; d_rid = '0; d_rdata = '0;
      for (int i = 0; i < PEND_N; i++) begin
        if (pend_r[i].v) begin
          if (pend_r[i].delay > 0) pend_r[i].delay--;
          else if (!r_sent) begin
            r1 = next_rng();
            d_rvalid = 1'b1;
            d_rid    = pend_r[i].id;
            d_rdata  = {r1, r1 ^ 64'h55AA_AA55_1357_2468,
                        {pend_r[i].addr, 24'hBEEF00, 7'd0, pend_r[i].beat},
                        r1 ^ 64'h1234_5678_9ABC_DEF0};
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
          else if (!b_sent && r_d_bready) begin
            r1 = next_rng();
            d_bvalid = 1'b1;
            d_bid    = pend_b[i].id;
            d_bresp  = r1[1:0];
            pend_b[i].v = 1'b0;
            b_sent = 1'b1;
            cnt_dn_b++;
          end
        end
      end

      // Upstream AXI4 master (include occasional idle windows to stress dreq_*_q gating!)
      r0 = next_rng();
      up_rready = (r0[2:0] != 3'd0);
      up_bready = (r0[5:3] != 3'd0);

      // Upstream AR
      r1 = next_rng();
      if ((cyc % 37 >= 6) && (r1[2:0] < 3'd5)) begin
        logic is_byp;
        is_byp     = (r1[5:3] == 3'd0);
        up_arvalid = 1'b1;
        up_arid    = r1[11:6];
        up_araddr  = gen_addr(r1 >> 12, is_byp);
        up_arlen   = is_byp ? 8'd0 : 8'd1;
      end else begin
        up_arvalid = 1'b0;
      end

      // Upstream AW (only issue when up_w_beats_owed is small so W stays paired)
      r1 = next_rng();
      if ((cyc % 37 >= 6) && (up_w_beats_owed == 0) && (r1[2:0] < 3'd4)) begin
        logic is_byp;
        is_byp       = (r1[5:3] == 3'd0);
        up_awvalid   = 1'b1;
        up_awid      = r1[11:6];
        up_awaddr    = gen_addr(r1 >> 12, is_byp);
        up_awlen     = is_byp ? 8'd0 : 8'd1;
        up_w_is_full = !is_byp && (r1[6] || r1[7]);
        if (is_byp) cnt_byp_aw++;
      end else begin
        up_awvalid = 1'b0;
      end

      // Upstream W beats
      r1 = next_rng();
      if ((up_w_beats_owed > 0) && (r1[2:0] != 3'd0)) begin
        up_wvalid = 1'b1;
        up_wdata  = {r1 ^ {32'(cyc), 32'hA5A5_0003},
                     r1 ^ {32'(cyc), 32'h5A5A_0002},
                     r1 ^ {32'(cyc), 32'hC3C3_0001},
                     r1 ^ {32'(cyc), 32'h3C3C_0000}};
        up_wstrb  = up_w_is_full ? 32'hFFFF_FFFF : (r1[31:0] | 32'h0000_0001);
        up_wlast  = (up_w_beats_owed == 1);
      end else begin
        up_wvalid = 1'b0;
        up_wlast  = 1'b0;
      end
    end

    $display("PASS L3 EQ: %0d cycles 0 mismatches (dn_ar=%0d dn_aw=%0d evict_aw=%0d dn_w=%0d dn_b=%0d up_r=%0d up_b=%0d byp_aw=%0d)",
             NCYC, cnt_dn_ar, cnt_dn_aw, cnt_evict_aw, cnt_dn_w, cnt_dn_b, cnt_up_r, cnt_up_b, cnt_byp_aw);
    $finish;
  end
endmodule
`default_nettype wire
