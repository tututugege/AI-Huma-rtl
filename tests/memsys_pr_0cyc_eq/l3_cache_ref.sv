`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L3.cpp (AXI_L3)
// 16 MiB 4-slice 16-way TRUE 6T 1RW Shared L3 (LLC) with XOR slice hashing, SRRIP, NINE,
// 32-entry PLRU bidirectional Stream Prefetcher, and 256-bit AXI4 Slave / Master ports.
module l3_cache_ref
  import l3_pkg::*;
  import ttg_sram_pkg::SRAM_SWEEP_AW;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  // Upstream 256-bit AXI4 Slave port (facing l2_cache)
  input  logic         up_arvalid,
  input  logic [5:0]   up_arid,
  input  logic [31:0]  up_araddr,
  input  logic [7:0]   up_arlen,
  input  logic         up_rready,
  input  logic         up_awvalid,
  input  logic [5:0]   up_awid,
  input  logic [31:0]  up_awaddr,
  input  logic [7:0]   up_awlen,
  input  logic         up_wvalid,
  input  logic [255:0] up_wdata,
  input  logic [31:0]  up_wstrb,
  input  logic         up_wlast,
  input  logic         up_bready,
  output logic         up_arready,
  output logic         up_rvalid,
  output logic [5:0]   up_rid,
  output logic [255:0] up_rdata,
  output logic         up_rlast,
  output logic         up_awready,
  output logic         up_wready,
  output logic         up_bvalid,
  output logic [5:0]   up_bid,
  output logic [1:0]   up_bresp,
  // Downstream 256-bit AXI4 Master port (facing DDR)
  input  logic         d_arready,
  input  logic         d_rvalid,
  input  logic [5:0]   d_rid,
  input  logic [255:0] d_rdata,
  input  logic         d_awready,
  input  logic         d_wready,
  input  logic         d_bvalid,
  input  logic [5:0]   d_bid,
  input  logic [1:0]   d_bresp,
  output logic         d_arvalid,
  output logic [5:0]   d_arid,
  output logic [31:0]  d_araddr,
  output logic [7:0]   d_arlen,
  output logic         d_rready,
  output logic         d_awvalid,
  output logic [5:0]   d_awid,
  output logic [31:0]  d_awaddr,
  output logic [7:0]   d_awlen,
  output logic         d_wvalid,
  output logic [255:0] d_wdata,
  output logic [31:0]  d_wstrb,
  output logic         d_wlast,
  output logic         d_bready
);

  // =========================================================================
  // Top-Level Types & Registered State (Moore outputs read *_q only)
  // =========================================================================
  typedef struct packed {
    logic [5:0]  id;
    logic [31:0] addr;
    logic        len;
    logic        is_bypass;
  } up_ar_t;

  typedef struct packed {
    logic [5:0]  id;
    logic [31:0] addr;
    logic        len;
  } up_aw_t;

  typedef struct packed {
    logic [255:0] data;
    logic [31:0]  strb;
  } up_w_t;

  typedef struct packed {
    logic [5:0] id;
    logic [1:0] resp;
  } up_b_t;

  typedef struct packed {
    logic                  v;
    logic [L3_SLICE_W-1:0] slice;
    logic [L3_MSHR_W-1:0]  slot;
    logic [31:0]           addr;
    logic                  len;
    logic                  is_bypass;
  } dn_ar_t;

  typedef struct packed {
    logic                  act;
    logic                  aw_done;
    logic                  w_done;
    logic [L3_SLICE_W-1:0] slice;
    logic [L3_VQD_W-1:0]   slot;
    logic [31:0]           addr;
    logic                  len;
    logic                  beat;
    logic                  is_bypass;
  } dn_wr_t;

  // Zero-shift ring buffers (WR_PORTS=1 for AR, AW, W, R; 2-push for B)
  up_ar_t   up_ar_q [L3_UP_ARQ_N];
  logic [2:0] up_ar_head_q, up_ar_tail_q;
  logic [3:0] up_ar_cnt_q;
  up_aw_t   up_aw_q [L3_UP_AWQ_N];
  logic [L3_UP_AWQ_N-1:0] up_aw_v_q;
  logic [2:0] up_aw_head_q, up_aw_tail_q;
  logic [3:0] up_aw_cnt_q;
  up_w_t    up_w_q  [L3_UP_WQ_N];
  logic [3:0] up_w_head_q, up_w_tail_q;
  logic [4:0] up_w_cnt_q;
  l3_up_r_t up_r_q  [L3_UP_RQ_N];
  logic [3:0] up_r_head_q, up_r_tail_q;
  logic       up_r_beat_q;
  logic [4:0] up_r_cnt_q;
  up_b_t    up_b_q  [L3_UP_BQ_N];
  logic [3:0] up_b_head_q, up_b_tail_q;
  logic [4:0] up_b_cnt_q;

  dn_ar_t                dn_ar_q;
  dn_wr_t                dn_wr_q;
  logic [L3_SLICE_W-1:0] dn_ar_rr_q, dn_aw_rr_q, up_r_rr_q;

  // =========================================================================
  // Slice Interconnect Wires
  // =========================================================================
  logic                 sl_egress_pop   [L3_SLICES];
  logic                 sl_rout_v       [L3_SLICES];
  l3_up_r_t             sl_rout_head    [L3_SLICES];

  logic [L3_MSHR_N-1:0] sl_ar_dem       [L3_SLICES];
  logic [L3_MSHR_N-1:0] sl_ar_pf        [L3_SLICES];
  logic [31:0]          sl_ar_addr      [L3_SLICES * L3_MSHR_N];
  logic                 sl_ar_len       [L3_SLICES * L3_MSHR_N];
  logic                 sl_ar_byp       [L3_SLICES * L3_MSHR_N];
  logic [L3_VQD_N-1:0]  sl_aw_cand      [L3_SLICES];
  logic [31:0]          sl_aw_addr      [L3_SLICES * L3_VQD_N];
  logic                 sl_aw_len       [L3_SLICES * L3_VQD_N];
  logic                 sl_aw_byp       [L3_SLICES * L3_VQD_N];
  logic                 sl_vqd_q_byp    [L3_SLICES * L3_VQD_N];
  logic [5:0]           sl_vqd_byp_id   [L3_SLICES * L3_VQD_N];
  logic [511:0]         sl_vqd_wdata    [L3_SLICES * L3_VQD_N];
  logic [63:0]          sl_vqd_strb     [L3_SLICES * L3_VQD_N];

  logic                 sl_pf_s3_v      [L3_SLICES];
  logic [L3_LINE_W-1:0] sl_pf_s3_line   [L3_SLICES];
  logic                 sl_pf_s3_miss   [L3_SLICES];
  logic                 sl_pf_s4_v      [L3_SLICES];
  logic [L3_LINE_W-1:0] sl_pf_s4_line   [L3_SLICES];

  logic [3:0]           sl_wr_cnt_p     [L3_SLICES];
  logic [3:0]           sl_rd_cnt_p     [L3_SLICES];
  logic                 sl_pf_has_room  [L3_SLICES];
  logic                 sl_wr_push_v    [L3_SLICES];
  l3_wr_req_t           sl_wr_push_req  [L3_SLICES];
  logic                 sl_rd_push_v    [L3_SLICES];
  l3_rd_req_t           sl_rd_push_req  [L3_SLICES];
  logic                 sl_pf_push_v    [L3_SLICES];
  logic [L3_LINE_W-1:0] sl_pf_push_line [L3_SLICES];

  // =========================================================================
  // Strictly Moore Outputs (read *_q registers only)
  // =========================================================================
  assign up_arready = (up_ar_cnt_q < 4'(L3_UP_ARQ_N));
  assign up_awready = (up_aw_cnt_q < 4'(L3_UP_AWQ_N));
  assign up_wready  = (up_w_cnt_q  < 5'(L3_UP_WQ_N));

  l3_up_r_t up_r_head;
  assign up_r_head  = up_r_q[up_r_head_q];
  assign up_rvalid  = (up_r_cnt_q != 5'd0);
  assign up_rid     = up_rvalid ? up_r_head.id : 6'd0;
  assign up_rlast   = up_rvalid && (up_r_beat_q == up_r_head.len);
  assign up_rdata   = up_rvalid ? (up_r_beat_q ? up_r_head.data[511:256] : up_r_head.data[255:0]) : 256'd0;

  assign up_bvalid  = (up_b_cnt_q != 5'd0);
  assign up_bid     = up_bvalid ? up_b_q[up_b_head_q].id   : 6'd0;
  assign up_bresp   = up_bvalid ? up_b_q[up_b_head_q].resp : 2'd0;

  assign d_arvalid  = dn_ar_q.v;
  assign d_arid     = dn_ar_q.v ? {dn_ar_q.slice, 1'b0, dn_ar_q.slot} : 6'd0;
  assign d_araddr   = dn_ar_q.v ? ((dn_ar_q.is_bypass && !dn_ar_q.len) ? {dn_ar_q.addr[31:5], 5'd0} : dn_ar_q.addr)
                                : 32'd0;
  assign d_arlen    = dn_ar_q.v ? {7'd0, dn_ar_q.len} : 8'd0;
  assign d_rready   = 1'b1;

  assign d_awvalid  = dn_wr_q.act && !dn_wr_q.aw_done;
  assign d_awid     = d_awvalid ? {dn_wr_q.slice, 1'b0, dn_wr_q.slot} : 6'd0;
  assign d_awaddr   = d_awvalid ? ((dn_wr_q.is_bypass && !dn_wr_q.len) ? {dn_wr_q.addr[31:5], 5'd0} : dn_wr_q.addr)
                                : 32'd0;
  assign d_awlen    = d_awvalid ? {7'd0, dn_wr_q.len} : 8'd0;

  assign d_wvalid   = dn_wr_q.act && dn_wr_q.aw_done && !dn_wr_q.w_done;
  always_comb begin
    logic [511:0] wd;
    logic [63:0]  ws;
    wd = sl_vqd_wdata[{dn_wr_q.slice, dn_wr_q.slot}];
    ws = sl_vqd_strb[{dn_wr_q.slice, dn_wr_q.slot}];
    if (d_wvalid) begin
      d_wdata = dn_wr_q.beat ? wd[511:256] : wd[255:0];
      d_wstrb = dn_wr_q.beat ? ws[63:32]   : ws[31:0];
      d_wlast = (dn_wr_q.beat == dn_wr_q.len);
    end else begin
      d_wdata = 256'd0;
      d_wstrb = 32'd0;
      d_wlast = 1'b0;
    end
  end
  assign d_bready = (up_b_cnt_q < 5'(L3_UP_BQ_N));

  // =========================================================================
  // Step 1: Upstream Egress (pop R/B + RR drain 1 slice r_out_q -> up_r_q)
  // =========================================================================
  logic [3:0]            up_r_head_d, up_r_tail_d;
  logic                  up_r_beat_d, up_r_push_v;
  l3_up_r_t              up_r_push_ent;
  logic [4:0]            up_r_cnt_d;
  logic [3:0]            up_b_head_d;
  logic [4:0]            up_b_cnt_s1;
  logic [L3_SLICE_W-1:0] up_r_rr_d;

  always_comb begin
    logic                  pop_r, inc_r, pop_b;
    logic [4:0]            up_r_cnt_p;
    logic [L3_SLICE_W-1:0] s;

    pop_r       = (up_r_cnt_q != 5'd0) && up_rready && (up_r_beat_q == up_r_head.len);
    inc_r       = (up_r_cnt_q != 5'd0) && up_rready && (up_r_beat_q != up_r_head.len);
    up_r_head_d = pop_r ? (up_r_head_q + 4'd1) : up_r_head_q;
    up_r_beat_d = pop_r ? 1'b0 : (inc_r ? 1'b1 : up_r_beat_q);
    up_r_cnt_p  = pop_r ? (up_r_cnt_q - 5'd1) : up_r_cnt_q;

    pop_b       = (up_b_cnt_q != 5'd0) && up_bready;
    up_b_head_d = pop_b ? (up_b_head_q + 4'd1) : up_b_head_q;
    up_b_cnt_s1 = pop_b ? (up_b_cnt_q - 5'd1) : up_b_cnt_q;

    for (int si = 0; si < L3_SLICES; si++) sl_egress_pop[si] = 1'b0;
    up_r_rr_d     = up_r_rr_q;
    up_r_push_v   = 1'b0;
    up_r_push_ent = '0;
    s             = '0;
    if (up_r_cnt_p < 5'(L3_UP_RQ_N)) begin
      for (int k = 0; k < L3_SLICES; k++) begin
        s = up_r_rr_q + L3_SLICE_W'(k);
        if (!up_r_push_v && sl_rout_v[s]) begin
          up_r_push_v      = 1'b1;
          up_r_push_ent    = sl_rout_head[s];
          sl_egress_pop[s] = 1'b1;
          up_r_rr_d        = s + L3_SLICE_W'(1);
        end
      end
    end
    up_r_cnt_d  = up_r_cnt_p + {4'd0, up_r_push_v};
    up_r_tail_d = up_r_tail_q + {3'd0, up_r_push_v};
  end

  // =========================================================================
  // Step 2: Downstream DDR Handshakes & Next AR / AW Selection
  // =========================================================================
  logic                  ar_hs_g, r_hs_g, w_last_hs_g, b_hs_g;
  logic [L3_SLICE_W-1:0] r_slice_g, b_slice_g;
  logic [L3_MSHR_W-1:0]  r_slot_g;
  logic [L3_VQD_W-1:0]   b_slot_g;

  assign ar_hs_g     = dn_ar_q.v && d_arready;
  assign r_hs_g      = d_rvalid;
  assign r_slice_g   = d_rid[4 +: L3_SLICE_W];
  assign r_slot_g    = d_rid[L3_MSHR_W-1:0];
  assign w_last_hs_g = d_wvalid && d_wready && d_wlast;
  assign b_hs_g      = d_bvalid && d_bready;
  assign b_slice_g   = d_bid[4 +: L3_SLICE_W];
  assign b_slot_g    = d_bid[L3_VQD_W-1:0];

  dn_ar_t                dn_ar_d;
  dn_wr_t                dn_wr_d;
  logic [L3_SLICE_W-1:0] dn_ar_rr_d, dn_aw_rr_d;
  logic                  b_push1_v;
  up_b_t                 b_push1_ent;
  logic [3:0]            up_b_tail_s2;
  logic [4:0]            up_b_cnt_s2;

  always_comb begin
    logic                  ar_picked, aw_picked, cand;
    logic [L3_SLICE_W-1:0] s;
    logic [L3_SLICE_W+L3_MSHR_W-1:0] ar_flat;
    logic [L3_SLICE_W+L3_VQD_W-1:0]  aw_flat, b_flat;
    s       = '0;
    cand    = 1'b0;
    ar_flat = '0;
    aw_flat = '0;
    b_flat  = {b_slice_g, b_slot_g};

    b_push1_v    = 1'b0;
    b_push1_ent  = '0;
    up_b_tail_s2 = up_b_tail_q;
    up_b_cnt_s2  = up_b_cnt_s1;
    if (b_hs_g && sl_vqd_q_byp[b_flat]) begin
      if (up_b_cnt_s1 < 5'(L3_UP_BQ_N)) begin
        b_push1_v    = 1'b1;
        b_push1_ent  = '{id: sl_vqd_byp_id[b_flat], resp: d_bresp};
        up_b_tail_s2 = up_b_tail_q + 4'd1;
        up_b_cnt_s2  = up_b_cnt_s1 + 5'd1;
      end
    end

    // AR completion & next AR pick (Demand/Bypass > Prefetch, RR across slices)
    dn_ar_d    = dn_ar_q;
    dn_ar_rr_d = dn_ar_rr_q;
    if (ar_hs_g) dn_ar_d.v = 1'b0;
    ar_picked = dn_ar_d.v;
    for (int prio = 0; prio < 2; prio++) begin
      for (int k = 0; k < L3_SLICES; k++) begin
        s = dn_ar_rr_q + L3_SLICE_W'(k);
        for (int sl = 0; sl < L3_MSHR_N; sl++) begin
          ar_flat = {s, L3_MSHR_W'(sl)};
          cand = (prio == 0) ? sl_ar_dem[s][sl] : sl_ar_pf[s][sl];
          if (!ar_picked && cand) begin
            dn_ar_d    = '{v: 1'b1, slice: s, slot: L3_MSHR_W'(sl),
                           addr: sl_ar_addr[ar_flat], len: sl_ar_len[ar_flat], is_bypass: sl_ar_byp[ar_flat]};
            dn_ar_rr_d = s + L3_SLICE_W'(1);
            ar_picked  = 1'b1;
          end
        end
      end
    end

    // AW/W completion & next AW pick (RR across slices)
    dn_wr_d    = dn_wr_q;
    dn_aw_rr_d = dn_aw_rr_q;
    if (dn_wr_q.act) begin
      if (!dn_wr_q.aw_done && d_awready) begin
        dn_wr_d.aw_done = 1'b1;
      end else if (dn_wr_q.aw_done && !dn_wr_q.w_done && d_wready) begin
        if (dn_wr_q.beat == dn_wr_q.len) begin
          dn_wr_d.w_done = 1'b1;
          dn_wr_d.act    = 1'b0;
        end else begin
          dn_wr_d.beat   = 1'b1;
        end
      end
    end
    aw_picked = dn_wr_d.act;
    for (int k = 0; k < L3_SLICES; k++) begin
      s = dn_aw_rr_q + L3_SLICE_W'(k);
      for (int sl = 0; sl < L3_VQD_N; sl++) begin
        aw_flat = {s, L3_VQD_W'(sl)};
        if (!aw_picked && sl_aw_cand[s][sl]) begin
          dn_wr_d    = '{act: 1'b1, aw_done: 1'b0, w_done: 1'b0, slice: s, slot: L3_VQD_W'(sl),
                         addr: sl_aw_addr[aw_flat], len: sl_aw_len[aw_flat], beat: 1'b0, is_bypass: sl_aw_byp[aw_flat]};
          dn_aw_rr_d = s + L3_SLICE_W'(1);
          aw_picked  = 1'b1;
        end
      end
    end
  end

  // =========================================================================
  // 4 Independent 4 MiB TRUE 6T 1RW Slices
  // =========================================================================
  for (genvar s = 0; s < L3_SLICES; s++) begin : g_slice
    logic [31:0]  s_ar_addr    [L3_MSHR_N];
    logic         s_ar_len     [L3_MSHR_N];
    logic         s_ar_byp     [L3_MSHR_N];
    logic [31:0]  s_aw_addr    [L3_VQD_N];
    logic         s_aw_len     [L3_VQD_N];
    logic         s_aw_byp     [L3_VQD_N];
    logic         s_vqd_q_byp  [L3_VQD_N];
    logic [5:0]   s_vqd_byp_id [L3_VQD_N];
    logic [511:0] s_vqd_wdata  [L3_VQD_N];
    logic [63:0]  s_vqd_strb   [L3_VQD_N];

    for (genvar sl = 0; sl < L3_MSHR_N; sl++) begin : g_mshr_flat
      assign sl_ar_addr[s * L3_MSHR_N + sl] = s_ar_addr[sl];
      assign sl_ar_len[s * L3_MSHR_N + sl]  = s_ar_len[sl];
      assign sl_ar_byp[s * L3_MSHR_N + sl]  = s_ar_byp[sl];
    end
    for (genvar sl = 0; sl < L3_VQD_N; sl++) begin : g_vqd_flat
      assign sl_aw_addr[s * L3_VQD_N + sl]    = s_aw_addr[sl];
      assign sl_aw_len[s * L3_VQD_N + sl]     = s_aw_len[sl];
      assign sl_aw_byp[s * L3_VQD_N + sl]     = s_aw_byp[sl];
      assign sl_vqd_q_byp[s * L3_VQD_N + sl]  = s_vqd_q_byp[sl];
      assign sl_vqd_byp_id[s * L3_VQD_N + sl] = s_vqd_byp_id[sl];
      assign sl_vqd_wdata[s * L3_VQD_N + sl]  = s_vqd_wdata[sl];
      assign sl_vqd_strb[s * L3_VQD_N + sl]   = s_vqd_strb[sl];
    end

    l3_slice_ref #(.SLICE_ID(L3_SLICE_W'(s))) u_slice (
      .clk             (clk),
      .rst_n           (rst_n),
      .rst_sw_addr     (rst_sw_addr),
      .egress_pop      (sl_egress_pop[s]),
      .rout_valid      (sl_rout_v[s]),
      .rout_head       (sl_rout_head[s]),
      .dn_ar_hs        (ar_hs_g && (dn_ar_q.slice == L3_SLICE_W'(s))),
      .dn_ar_hs_slot   (dn_ar_q.slot),
      .dn_ar_cur_v     (dn_ar_q.v && (dn_ar_q.slice == L3_SLICE_W'(s))),
      .dn_ar_cur_slot  (dn_ar_q.slot),
      .dn_r_hs         (r_hs_g && (r_slice_g == L3_SLICE_W'(s))),
      .dn_r_slot       (r_slot_g),
      .dn_r_data       (d_rdata),
      .dn_w_last_hs    (w_last_hs_g && (dn_wr_q.slice == L3_SLICE_W'(s))),
      .dn_w_slot       (dn_wr_q.slot),
      .dn_b_hs         (b_hs_g && (b_slice_g == L3_SLICE_W'(s))),
      .dn_b_slot       (b_slot_g),
      .mshr_ar_cand_dem(sl_ar_dem[s]),
      .mshr_ar_cand_pf (sl_ar_pf[s]),
      .mshr_ar_addr    (s_ar_addr),
      .mshr_ar_len     (s_ar_len),
      .mshr_ar_byp     (s_ar_byp),
      .vqd_aw_cand     (sl_aw_cand[s]),
      .vqd_aw_addr     (s_aw_addr),
      .vqd_aw_len      (s_aw_len),
      .vqd_aw_byp      (s_aw_byp),
      .vqd_q_byp       (s_vqd_q_byp),
      .vqd_byp_id      (s_vqd_byp_id),
      .vqd_wdata_q     (s_vqd_wdata),
      .vqd_strb_q      (s_vqd_strb),
      .pf_s3_trig_v    (sl_pf_s3_v[s]),
      .pf_s3_trig_line (sl_pf_s3_line[s]),
      .pf_s3_trig_miss (sl_pf_s3_miss[s]),
      .pf_s4_trig_v    (sl_pf_s4_v[s]),
      .pf_s4_trig_line (sl_pf_s4_line[s]),
      .wr_q_cnt_p      (sl_wr_cnt_p[s]),
      .rd_q_cnt_p      (sl_rd_cnt_p[s]),
      .pf_q_has_room   (sl_pf_has_room[s]),
      .wr_push_v       (sl_wr_push_v[s]),
      .wr_push_req     (sl_wr_push_req[s]),
      .rd_push_v       (sl_rd_push_v[s]),
      .rd_push_req     (sl_rd_push_req[s]),
      .pf_push_v       (sl_pf_push_v[s]),
      .pf_push_line    (sl_pf_push_line[s])
    );
  end

  // =========================================================================
  // 32-Entry PLRU Bidirectional Stream Prefetcher (all S3 triggers > S4)
  // =========================================================================
  logic                 ev_pf_v, ev_pf_miss;
  logic [L3_LINE_W-1:0] ev_pf_line;
  logic                 pf_cand_v;
  logic [L3_LINE_W-1:0] pf_cand_line;

  always_comb begin
    ev_pf_v    = 1'b0;
    ev_pf_line = '0;
    ev_pf_miss = 1'b0;
    for (int s = L3_SLICES - 1; s >= 0; s--) begin
      if (sl_pf_s4_v[s]) begin
        ev_pf_v    = 1'b1;
        ev_pf_line = sl_pf_s4_line[s];
        ev_pf_miss = 1'b1;
      end
    end
    for (int s = L3_SLICES - 1; s >= 0; s--) begin
      if (sl_pf_s3_v[s]) begin
        ev_pf_v    = 1'b1;
        ev_pf_line = sl_pf_s3_line[s];
        ev_pf_miss = sl_pf_s3_miss[s];
      end
    end
  end

  l3_stream_pf u_pf (
    .clk        (clk),
    .rst_n      (rst_n),
    .train_v    (ev_pf_v),
    .train_line (ev_pf_line),
    .train_miss (ev_pf_miss),
    .cand_v     (pf_cand_v),
    .cand_line  (pf_cand_line)
  );

  // =========================================================================
  // Step 5: Upstream Ingress (Capture AR/AW/W -> Dispatch AW+W & AR -> PF Push)
  // =========================================================================
  logic                   ar_push_v, aw_push_v, w_push_v, b_push2_v;
  up_ar_t                 ar_push_ent;
  up_aw_t                 aw_push_ent;
  up_w_t                  w_push_ent;
  up_b_t                  b_push2_ent;
  logic [2:0]             up_ar_head_d, up_ar_tail_d;
  logic [3:0]             up_ar_cnt_d;
  logic [L3_UP_AWQ_N-1:0] up_aw_v_d;
  logic [2:0]             up_aw_head_d, up_aw_tail_d;
  logic [3:0]             up_aw_cnt_d;
  logic [3:0]             up_w_head_d, up_w_tail_d;
  logic [4:0]             up_w_cnt_d;
  logic [3:0]             up_b_tail_d;
  logic [4:0]             up_b_cnt_d;

  always_comb begin
    up_ar_t                 ar_head;
    logic [3:0]             ar_cnt_m;
    up_aw_t                 aw_head;
    logic [3:0]             aw_cnt_m;
    up_w_t                  w_head0, w_head1;
    logic [4:0]             w_cnt_m;
    logic                   ar_cacheable, full_cacheable, can_push_wr, can_post_b, aw_haz;
    logic                   aw_pop_v, aw_new_rem;
    logic [L3_UP_AWQ_N-1:0] aw_v_rem;
    logic [1:0]             need_beats;
    logic [63:0]            strb64;
    logic [511:0]           wline;
    logic [L3_SLICE_W-1:0]  ws, rs, ps;

    ar_cacheable = 1'b0; full_cacheable = 1'b0; can_push_wr = 1'b0; can_post_b = 1'b0; aw_haz = 1'b0;
    aw_pop_v = 1'b0;
    need_beats = 2'd0; strb64 = '0; wline = '0;
    ws = '0; rs = '0; ps = '0;

    for (int s = 0; s < L3_SLICES; s++) begin
      sl_wr_push_v[s]    = 1'b0;
      sl_wr_push_req[s]  = '0;
      sl_rd_push_v[s]    = 1'b0;
      sl_rd_push_req[s]  = '0;
      sl_pf_push_v[s]    = 1'b0;
      sl_pf_push_line[s] = '0;
    end
    b_push2_v   = 1'b0;
    b_push2_ent = '0;
    up_b_tail_d = up_b_tail_s2;
    up_b_cnt_d  = up_b_cnt_s2;

    // 5.1 Accept incoming AR / AW / W beats first (matching AXI_L3::step_upstream_ingress)
    ar_push_v    = up_arvalid && up_arready;
    ar_cacheable = (up_arlen == 8'd1) && (up_araddr[5:0] == 6'd0) && l3_ram_line_ok(up_araddr[31:6]);
    ar_push_ent  = '{id: up_arid, addr: up_araddr, len: up_arlen[0], is_bypass: !ar_cacheable};
    ar_head      = (up_ar_cnt_q == 4'd0) ? ar_push_ent : up_ar_q[up_ar_head_q];
    ar_cnt_m     = ar_push_v ? (up_ar_cnt_q + 4'd1) : up_ar_cnt_q;
    up_ar_tail_d = ar_push_v ? (up_ar_tail_q + 3'd1) : up_ar_tail_q;

    aw_push_v    = up_awvalid && up_awready;
    aw_push_ent  = '{id: up_awid, addr: up_awaddr, len: up_awlen[0]};
    aw_head      = (up_aw_cnt_q == 4'd0) ? aw_push_ent : up_aw_q[up_aw_head_q];
    aw_cnt_m     = aw_push_v ? (up_aw_cnt_q + 4'd1) : up_aw_cnt_q;
    up_aw_tail_d = aw_push_v ? (up_aw_tail_q + 3'd1) : up_aw_tail_q;

    w_push_v     = up_wvalid && up_wready;
    w_push_ent   = '{data: up_wdata, strb: up_wstrb};
    w_head0      = (up_w_cnt_q == 5'd0) ? w_push_ent : up_w_q[up_w_head_q];
    w_head1      = (up_w_cnt_q == 5'd1) ? w_push_ent : up_w_q[up_w_head_q + 4'd1];
    w_cnt_m      = w_push_v ? (up_w_cnt_q + 5'd1) : up_w_cnt_q;
    up_w_tail_d  = w_push_v ? (up_w_tail_q + 4'd1) : up_w_tail_q;

    // 5.2 Dispatch head of up_aw_q + matching W beats -> slice wr_q (+ posted B if full cacheable)
    up_aw_head_d = up_aw_head_q;
    up_aw_cnt_d  = aw_cnt_m;
    up_w_head_d  = up_w_head_q;
    up_w_cnt_d   = w_cnt_m;

    if (aw_cnt_m != 4'd0) begin
      need_beats = aw_head.len ? 2'd2 : 2'd1;
      if (w_cnt_m >= {3'd0, need_beats}) begin
        ws     = l3_slice_of(aw_head.addr);
        strb64 = aw_head.len ? {w_head1.strb, w_head0.strb} : {32'd0, w_head0.strb};
        wline  = aw_head.len ? {w_head1.data, w_head0.data} : {256'd0, w_head0.data};
        full_cacheable = aw_head.len && (aw_head.addr[5:0] == 6'd0) && (&strb64) &&
                         l3_ram_line_ok(aw_head.addr[31:6]);
        can_push_wr = (sl_wr_cnt_p[ws] < 4'(L3_WRQ_N));
        can_post_b  = !full_cacheable || (up_b_cnt_s2 < 5'(L3_UP_BQ_N));
        if (can_push_wr && can_post_b) begin
          aw_pop_v           = 1'b1;
          sl_wr_push_v[ws]   = 1'b1;
          sl_wr_push_req[ws] = '{addr: aw_head.addr, up_id: aw_head.id, len: aw_head.len,
                                 is_bypass: !full_cacheable, strb: strb64, data: wline};
          if (full_cacheable) begin
            b_push2_v   = 1'b1;
            b_push2_ent = '{id: aw_head.id, resp: 2'd0};
            up_b_tail_d = up_b_tail_s2 + 4'd1;
            up_b_cnt_d  = up_b_cnt_s2 + 5'd1;
          end
          up_aw_head_d = up_aw_head_q + 3'd1;
          up_aw_cnt_d  = aw_cnt_m - 4'd1;
          up_w_head_d  = up_w_head_q + {2'd0, need_beats};
          up_w_cnt_d   = w_cnt_m - {3'd0, need_beats};
        end
      end
    end

    // Remaining valid AW entries after 5.2 (for RAW check in 5.3 & next up_aw_v_q)
    aw_v_rem   = up_aw_v_q & ~((aw_pop_v && (up_aw_cnt_q != 4'd0)) ? (L3_UP_AWQ_N'(1) << up_aw_head_q) : '0);
    aw_new_rem = aw_push_v && !(aw_pop_v && (up_aw_cnt_q == 4'd0));
    up_aw_v_d  = aw_v_rem | (aw_new_rem ? (L3_UP_AWQ_N'(1) << up_aw_tail_q) : '0);

    // 5.3 Dispatch head of up_ar_q -> slice rd_q (respect RAW vs remaining up_aw)
    up_ar_head_d = up_ar_head_q;
    up_ar_cnt_d  = ar_cnt_m;

    if (ar_cnt_m != 4'd0) begin
      aw_haz = aw_new_rem && (aw_push_ent.addr[31:6] == ar_head.addr[31:6]);
      for (int i = 0; i < L3_UP_AWQ_N; i++) begin
        if (aw_v_rem[i] && (up_aw_q[i].addr[31:6] == ar_head.addr[31:6])) aw_haz = 1'b1;
      end
      rs = l3_slice_of(ar_head.addr);
      if (!aw_haz && (sl_rd_cnt_p[rs] < 4'(L3_RDQ_N))) begin
        sl_rd_push_v[rs]   = 1'b1;
        sl_rd_push_req[rs] = '{addr: ar_head.addr, up_id: ar_head.id, len: ar_head.len, is_bypass: ar_head.is_bypass};
        up_ar_head_d       = up_ar_head_q + 3'd1;
        up_ar_cnt_d        = ar_cnt_m - 4'd1;
      end
    end

    // 5.4 Push popped Stream Prefetcher candidate -> target slice pf_q
    if (pf_cand_v) begin
      ps = l3_slice_of({pf_cand_line, 6'd0});
      if (sl_pf_has_room[ps]) begin
        sl_pf_push_v[ps]    = 1'b1;
        sl_pf_push_line[ps] = pf_cand_line;
      end
    end
  end

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      up_ar_head_q <= 3'd0;
      up_ar_tail_q <= 3'd0;
      up_ar_cnt_q  <= 4'd0;
      up_aw_v_q    <= '0;
      up_aw_head_q <= 3'd0;
      up_aw_tail_q <= 3'd0;
      up_aw_cnt_q  <= 4'd0;
      up_w_head_q  <= 4'd0;
      up_w_tail_q  <= 4'd0;
      up_w_cnt_q   <= 5'd0;
      up_r_head_q  <= 4'd0;
      up_r_tail_q  <= 4'd0;
      up_r_beat_q  <= 1'b0;
      up_r_cnt_q   <= 5'd0;
      up_b_head_q  <= 4'd0;
      up_b_tail_q  <= 4'd0;
      up_b_cnt_q   <= 5'd0;
      dn_ar_q      <= '0;
      dn_wr_q      <= '0;
      dn_ar_rr_q   <= '0;
      dn_aw_rr_q   <= '0;
      up_r_rr_q    <= '0;
    end else begin
      up_ar_head_q <= up_ar_head_d;
      up_ar_tail_q <= up_ar_tail_d;
      up_ar_cnt_q  <= up_ar_cnt_d;
      up_aw_v_q    <= up_aw_v_d;
      up_aw_head_q <= up_aw_head_d;
      up_aw_tail_q <= up_aw_tail_d;
      up_aw_cnt_q  <= up_aw_cnt_d;
      up_w_head_q  <= up_w_head_d;
      up_w_tail_q  <= up_w_tail_d;
      up_w_cnt_q   <= up_w_cnt_d;
      up_r_head_q  <= up_r_head_d;
      up_r_tail_q  <= up_r_tail_d;
      up_r_beat_q  <= up_r_beat_d;
      up_r_cnt_q   <= up_r_cnt_d;
      up_b_head_q  <= up_b_head_d;
      up_b_tail_q  <= up_b_tail_d;
      up_b_cnt_q   <= up_b_cnt_d;
      dn_ar_q      <= dn_ar_d;
      dn_wr_q      <= dn_wr_d;
      dn_ar_rr_q   <= dn_ar_rr_d;
      dn_aw_rr_q   <= dn_aw_rr_d;
      up_r_rr_q    <= up_r_rr_d;
    end
  end

  always_ff @(posedge clk) begin
    if (ar_push_v)   up_ar_q[up_ar_tail_q] <= ar_push_ent;
    if (aw_push_v)   up_aw_q[up_aw_tail_q] <= aw_push_ent;
    if (w_push_v)    up_w_q[up_w_tail_q]   <= w_push_ent;
    if (up_r_push_v) up_r_q[up_r_tail_q]   <= up_r_push_ent;
    if (b_push1_v)   up_b_q[up_b_tail_q]   <= b_push1_ent;
    if (b_push2_v)   up_b_q[up_b_tail_s2]  <= b_push2_ent;
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, up_awlen[7:1], up_wlast, d_rid[3], d_bid[3], up_r_head.beat};

endmodule
`default_nettype wire
