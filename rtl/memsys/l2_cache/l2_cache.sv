`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L2.cpp  class AXI_L2
// 1 MiB 8-way 4-bank TRUE 6T 1RW Private L2 Cache top (EXP-076):
// - Strictly Moore 4R / 2W upstream master ports (ICache=0, DCache=1, PTW=2, Extra=3; DCache WB=0, Extra=1).
// - 4 independent 256 KiB TRUE 6T 1RW banks (l2_bank[0..3]).
// - Embedded BOP + Bingo 4KB spatial prefetchers (DCache demand only, BOP > Bingo).
// - Race-free ICache HoL avoidance (ic_switch_hold_q).
// - 256-bit AXI4 downstream master (AR priority PTW > Demand/Bypass > PF; AW round-robin across banks).
module l2_cache
  import l2_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // Upstream 4 read master ports
  input  logic               m_rd_valid      [L2_NR],
  input  logic [L2_PA_W-1:0] m_rd_addr       [L2_NR],
  input  logic [7:0]   m_rd_size       [L2_NR],
  input  logic [3:0]   m_rd_id         [L2_NR],
  input  logic         m_rd_bypass     [L2_NR],
  input  logic         m_rd_resp_ready [L2_NR],
  input  logic [11:0]  m_rd_dcache_pc_hash,
  // Pure-FF external direct-to-L2 prefetch sideband (from dcache_pf ext_pf_r_q)
  input  logic                 ext_pf_valid,
  input  logic [L2_LINE_W-1:0] ext_pf_line,
  output logic                 ext_pf_near_full,
  output logic         m_rd_req_ready  [L2_NR],
  output logic         m_rd_accepted   [L2_NR],
  output logic [3:0]   m_rd_accepted_id[L2_NR],
  output logic         m_rd_acc_new    [L2_NR],
  output logic [3:0]   m_rd_acc_new_id [L2_NR],
  output logic         m_rd_resp_valid [L2_NR],
  output logic [3:0]   m_rd_resp_id    [L2_NR],
  output logic [511:0] m_rd_resp_data  [L2_NR],
  // Upstream 2 write master ports
  input  logic               m_wr_valid      [L2_NW],
  input  logic [L2_PA_W-1:0] m_wr_addr       [L2_NW],
  input  logic [511:0] m_wr_data       [L2_NW],
  input  logic [63:0]  m_wr_strb       [L2_NW],
  input  logic [7:0]   m_wr_size       [L2_NW],
  input  logic [3:0]   m_wr_id         [L2_NW],
  input  logic         m_wr_bypass     [L2_NW],
  input  logic         m_wr_resp_ready [L2_NW],
  output logic         m_wr_req_ready  [L2_NW],
  output logic         m_wr_accepted   [L2_NW],
  output logic         m_wr_acc_new    [L2_NW],
  output logic         m_wr_resp_valid [L2_NW],
  output logic [3:0]   m_wr_resp_id    [L2_NW],
  output logic [1:0]   m_wr_resp_resp  [L2_NW],
  // Downstream 256-bit AXI4 master (to L3 or SimDDR)
  input  logic         d_arready,
  input  logic         d_rvalid,
  input  logic [5:0]   d_rid,
  input  logic [255:0] d_rdata,
  input  logic         d_awready,
  input  logic         d_wready,
  input  logic         d_bvalid,
  input  logic [5:0]   d_bid,
  input  logic [1:0]   d_bresp,
  output logic               d_arvalid,
  output logic [5:0]         d_arid,
  output logic [L2_PA_W-1:0] d_araddr,
  output logic [7:0]         d_arlen,
  output logic               d_rready,
  output logic               d_awvalid,
  output logic [5:0]         d_awid,
  output logic [L2_PA_W-1:0] d_awaddr,
  output logic [7:0]   d_awlen,
  output logic         d_wvalid,
  output logic [255:0] d_wdata,
  output logic [31:0]  d_wstrb,
  output logic         d_wlast,
  output logic         d_bready
);

  // =========================================================================
  // Types & State Registers
  // =========================================================================
  typedef struct packed {
    logic               v;
    logic [L2_PA_W-1:0] addr;
    logic [7:0]         total_size;
    logic [3:0]         id;
    logic               bypass;
    logic [11:0]        pc_hash;
  } up_rd_slot_t;

  typedef struct packed {
    logic               v;
    logic [L2_PA_W-1:0] addr;
    logic [7:0]         total_size;
    logic [3:0]         id;
    logic               bypass;
    logic [511:0]       wdata;
    logic [63:0]        wstrb;
  } up_wr_slot_t;

  typedef struct packed {
    logic [3:0]   id;
    logic [511:0] data;
  } up_r_ent_t;

  typedef struct packed {
    logic [3:0]              id;
    logic [L2_UP_EXT_DW-1:0] data;
  } up_ext_r_ent_t;

  typedef struct packed {
    logic [3:0] id;
    logic [1:0] resp;
  } up_b_ent_t;

  typedef struct packed {
    logic                 v;
    logic [L2_BANK_W-1:0] bank;
    logic [L2_MSHR_W-1:0] slot;
    logic [L2_PA_W-1:0]   addr;
    logic                 len;
    logic                 is_bypass;
  } dn_ar_t;

  typedef struct packed {
    logic                 act;
    logic                 aw_done;
    logic                 w_done;
    logic [L2_BANK_W-1:0] bank;
    logic [L2_VQD_W-1:0]  slot;
    logic [L2_PA_W-1:0]   addr;
    logic                 len;
    logic                 beat;
    logic                 is_bypass;
  } dn_wr_t;

  localparam int IC_RQ_IW  = $clog2(L2_IC_RQ_N);
  localparam int IC_RQ_CW  = $clog2(L2_IC_RQ_N + 1);
  localparam int DC_RQ_CW  = $clog2(L2_UP_RQ_N + 1);
  localparam int DC_BUF_N  = L2_UP_RQ_N - 1;
  localparam int DC_BUF_IW = $clog2(DC_BUF_N);

  function automatic logic [DC_BUF_IW-1:0] dc_buf_inc(input logic [DC_BUF_IW-1:0] idx);
    return (idx == DC_BUF_IW'(DC_BUF_N - 1)) ? '0 : (idx + DC_BUF_IW'(1));
  endfunction

  up_rd_slot_t up_rd_q       [L2_NR];
  up_wr_slot_t up_wr_q       [L2_NW];
  logic        rd_acc_q      [L2_NR];
  logic [3:0]  rd_acc_id_q   [L2_NR];
  logic        wr_acc_q      [L2_NW];

  // ICache 2-queue priority ring buffers (A3b: 4 entries each, Demand id<8 > Prefetch id>=8, WR_PORTS=1 each)
  up_r_ent_t            ic_dem_q      [L2_IC_RQ_N];
  logic [IC_RQ_IW-1:0]  ic_dem_head_q, ic_dem_tail_q;
  logic [IC_RQ_CW-1:0]  ic_dem_cnt_q;
  up_r_ent_t            ic_pf_q       [L2_IC_RQ_N];
  logic [IC_RQ_IW-1:0]  ic_pf_head_q, ic_pf_tail_q;
  logic [IC_RQ_CW-1:0]  ic_pf_cnt_q;
  logic                 ic_sel_q;
  logic [7:0]           ic_front_stall_q;
  logic                 ic_switch_hold_q;

  // Non-ICache read master ring buffers (F1 + A3b: per-master depth & width specialization, WR_PORTS=1 each)
  // - m=1 (DCache MSHR):     4 x 516b = 1 pure-FF head register + 3 non-duplicate backing ring slots
  // - m=2 (PTW):             2 x 516b (max 1 outstanding read in mem_route)
  // - m=3 (Peripheral MMIO): 2 x  36b (max 1 outstanding 32b read in peripheral_axi)
  up_r_ent_t            dc_r_buf_q [DC_BUF_N];
  logic [DC_BUF_IW-1:0] dc_r_buf_head_q, dc_r_buf_tail_q;
  logic [DC_RQ_CW-1:0]  dc_r_cnt_q;
  logic                 dc_r_head_v_q, dc_r_head_v_d, dc_r_head_we, dc_r_buf_we;
  logic [3:0]           dc_r_head_id_q;
  logic [511:0]         dc_r_head_data_q;
  up_r_ent_t            dc_r_head_ent_next;
  logic                 dc_r_push_v;
  up_r_ent_t            dc_r_push_ent;

  up_r_ent_t     ptw_r_q [L2_UP_PTW_RQ_N];
  logic          ptw_r_head_q, ptw_r_tail_q;
  logic [1:0]    ptw_r_cnt_q;
  logic          ptw_r_push_v;
  up_r_ent_t     ptw_r_push_ent;

  up_ext_r_ent_t ext_r_q [L2_UP_EXT_RQ_N];
  logic          ext_r_head_q, ext_r_tail_q;
  logic [1:0]    ext_r_cnt_q;
  logic          ext_r_push_v;
  up_ext_r_ent_t ext_r_push_ent;

  // Write master B response ring buffers
  logic [3:0]  up_b_head_q   [L2_NW];
  logic [3:0]  up_b_tail_q   [L2_NW];
  logic [4:0]  up_b_cnt_q    [L2_NW];
  up_b_ent_t   up_b_head_ent [L2_NW];
  logic [L2_NW-1:0] b_push1_v, b_push2_v;
  logic [3:0]  b_push1_idx   [L2_NW];
  logic [3:0]  b_push2_idx   [L2_NW];
  up_b_ent_t   b_push1_ent   [L2_NW];
  up_b_ent_t   b_push2_ent   [L2_NW];

  dn_ar_t               dn_ar_q;
  dn_wr_t               dn_wr_q;
  logic [L2_BANK_W-1:0] dn_ar_rr_q, dn_aw_rr_q, up_r_rr_q;
  logic [1:0]           up_rd_rr_q;

  // =========================================================================
  // Bank Interconnect Wires
  // =========================================================================
  logic                 bk_egress_pop    [L2_BANKS];
  logic                 bk_rout_v        [L2_BANKS];
  l2_rout_t             bk_rout_head     [L2_BANKS];

  logic                 bk_ar_cand_v     [L2_BANKS];
  logic [1:0]           bk_ar_cand_prio  [L2_BANKS];
  logic [L2_MSHR_W-1:0] bk_ar_cand_slot  [L2_BANKS];
  logic [L2_PA_W-1:0]   bk_ar_cand_addr  [L2_BANKS];
  logic                 bk_ar_cand_len   [L2_BANKS];
  logic                 bk_ar_cand_byp   [L2_BANKS];
  logic                 bk_aw_cand_v     [L2_BANKS];
  logic [L2_VQD_W-1:0]  bk_aw_cand_slot  [L2_BANKS];
  logic [L2_PA_W-1:0]   bk_aw_cand_addr  [L2_BANKS];
  logic                 bk_aw_cand_len   [L2_BANKS];
  logic                 bk_aw_cand_byp   [L2_BANKS];
  logic                 bk_dn_b_is_byp   [L2_BANKS];
  logic [1:0]           bk_dn_b_master   [L2_BANKS];
  logic [3:0]           bk_dn_b_up_id    [L2_BANKS];
  logic [255:0]         bk_dn_w_data     [L2_BANKS];
  logic [31:0]          bk_dn_w_strb     [L2_BANKS];

  logic                 bk_pf_s3_trig_v     [L2_BANKS];
  logic                 bk_pf_s3_trig_pf    [L2_BANKS];
  logic                 bk_pf_s3_trig_bop   [L2_BANKS];
  logic [L2_LINE_W-1:0] bk_pf_s3_trig_line  [L2_BANKS];
  logic [11:0]          bk_pf_s3_trig_pch   [L2_BANKS];
  logic                 bk_pf_s4_trig_v     [L2_BANKS];
  logic                 bk_pf_s4_trig_pf    [L2_BANKS];
  logic                 bk_pf_s4_trig_bop   [L2_BANKS];
  logic [L2_LINE_W-1:0] bk_pf_s4_trig_line  [L2_BANKS];
  logic [11:0]          bk_pf_s4_trig_pch   [L2_BANKS];
  logic                 bk_pf_fill_v     [L2_BANKS];
  logic                 bk_pf_fill_pf    [L2_BANKS];
  logic [L2_LINE_W-1:0] bk_pf_fill_line  [L2_BANKS];
  logic                 bk_pf_evict_v    [L2_BANKS];
  logic [L2_LINE_W-1:0] bk_pf_evict_line [L2_BANKS];
  logic                 bk_pf_bingo_sent [L2_BANKS];

  logic                 bk_pf_has_room   [L2_BANKS];
  logic                 bk_pf_push_v     [L2_BANKS];
  l2_pf_req_t           bk_pf_push_req   [L2_BANKS];

  logic [2:0]           bk_wr_cnt_p      [L2_BANKS];
  logic [3:0]           bk_ptw_cnt_p     [L2_BANKS];
  logic [3:0]           bk_rd_cnt_p      [L2_BANKS];
  logic [L2_NW-1:0]     bk_wr_push_v     [L2_BANKS];
  l2_wr_req_t           bk_wr_push_req   [L2_BANKS * L2_NW];
  logic                 bk_ptw_push_v    [L2_BANKS];
  l2_rd_req_t           bk_ptw_push_req  [L2_BANKS];
  logic [L2_NR-1:0]     bk_rd_push_v     [L2_BANKS];
  l2_rd_req_t           bk_rd_push_req   [L2_BANKS * L2_NR];

  // =========================================================================
  // Ring Buffer Storage (Zero-shift, WR_PORTS=1 per read queue)
  // =========================================================================
  always_ff @(posedge clk) begin
    if (dc_r_buf_we)  dc_r_buf_q[dc_r_buf_tail_q] <= dc_r_push_ent;
    if (dc_r_head_we) dc_r_head_data_q            <= dc_r_head_ent_next.data;
    if (ptw_r_push_v) ptw_r_q[ptw_r_tail_q]       <= ptw_r_push_ent;
    if (ext_r_push_v) ext_r_q[ext_r_tail_q]       <= ext_r_push_ent;
  end

  for (genvar w = 0; w < L2_NW; w++) begin : g_up_b_buf
    up_b_ent_t q_q [L2_UP_BQ_N];
    always_ff @(posedge clk) begin
      if (b_push1_v[w]) q_q[b_push1_idx[w]] <= b_push1_ent[w];
      if (b_push2_v[w]) q_q[b_push2_idx[w]] <= b_push2_ent[w];
    end
    assign up_b_head_ent[w] = q_q[up_b_head_q[w]];
  end

  // =========================================================================
  // Strictly Moore Outputs (read *_q registers only)
  // =========================================================================
  logic ic_cur_v;
  assign ic_cur_v = ic_sel_q ? (ic_pf_cnt_q != '0) : (ic_dem_cnt_q != '0);

  for (genvar m = 0; m < L2_NR; m++) begin : g_moore_rd
    localparam bit SAME_CYC = (m == L2_M_DCACHE_R);
    assign m_rd_req_ready[m]   = !up_rd_q[m].v && (SAME_CYC || !rd_acc_q[m]);
    assign m_rd_accepted[m]    = rd_acc_q[m];
    assign m_rd_accepted_id[m] = rd_acc_id_q[m];
    if (m == L2_M_ICACHE) begin : g_ic_out
      up_r_ent_t ic_head;
      assign ic_head            = ic_sel_q ? ic_pf_q[ic_pf_head_q] : ic_dem_q[ic_dem_head_q];
      assign m_rd_resp_valid[m] = ic_cur_v && !ic_switch_hold_q;
      assign m_rd_resp_id[m]    = m_rd_resp_valid[m] ? ic_head.id   : 4'd0;
      assign m_rd_resp_data[m]  = m_rd_resp_valid[m] ? ic_head.data : 512'd0;
    end else if (m == L2_M_DCACHE_R) begin : g_dc_out
      // Wave 9 T7: 1-entry registered head mirror (0-gate pure-FF valid/id outputs; eliminates 16:1 mux)
      assign m_rd_resp_valid[m] = dc_r_head_v_q;
      assign m_rd_resp_id[m]    = dc_r_head_id_q;
      assign m_rd_resp_data[m]  = dc_r_head_v_q ? dc_r_head_data_q : 512'd0;
    end else if (m == L2_M_PTW_R) begin : g_ptw_out
      up_r_ent_t ptw_head;
      assign ptw_head           = ptw_r_q[ptw_r_head_q];
      assign m_rd_resp_valid[m] = (ptw_r_cnt_q != 2'd0);
      assign m_rd_resp_id[m]    = m_rd_resp_valid[m] ? ptw_head.id   : 4'd0;
      assign m_rd_resp_data[m]  = m_rd_resp_valid[m] ? ptw_head.data : 512'd0;
    end else begin : g_ext_out
      up_ext_r_ent_t ext_head;
      assign ext_head           = ext_r_q[ext_r_head_q];
      assign m_rd_resp_valid[m] = (ext_r_cnt_q != 2'd0);
      assign m_rd_resp_id[m]    = m_rd_resp_valid[m] ? ext_head.id : 4'd0;
      assign m_rd_resp_data[m]  = m_rd_resp_valid[m] ? {{(512-L2_UP_EXT_DW){1'b0}}, ext_head.data} : 512'd0;
    end
  end

  for (genvar w = 0; w < L2_NW; w++) begin : g_moore_wr
    localparam bit SAME_CYC = (w == L2_M_DCACHE_W);
    assign m_wr_req_ready[w]  = !up_wr_q[w].v && (SAME_CYC || !wr_acc_q[w]);
    assign m_wr_accepted[w]   = wr_acc_q[w];
    assign m_wr_resp_valid[w] = (up_b_cnt_q[w] != 5'd0);
    assign m_wr_resp_id[w]    = m_wr_resp_valid[w] ? up_b_head_ent[w].id   : 4'd0;
    assign m_wr_resp_resp[w]  = m_wr_resp_valid[w] ? up_b_head_ent[w].resp : 2'd0;
  end

  // Downstream DDR/L3 AXI4 master outputs (Moore)
  assign d_arvalid = dn_ar_q.v;
  assign d_arid    = dn_ar_q.v ? {1'b0, dn_ar_q.bank, dn_ar_q.slot} : 6'd0;
  assign d_araddr  = dn_ar_q.v
                     ? ((dn_ar_q.is_bypass && !dn_ar_q.len) ? {dn_ar_q.addr[L2_PA_W-1:5], 5'd0} : dn_ar_q.addr)
                     : '0;
  assign d_arlen   = dn_ar_q.v ? {7'd0, dn_ar_q.len} : 8'd0;
  assign d_rready  = 1'b1;

  assign d_awvalid = dn_wr_q.act && !dn_wr_q.aw_done;
  assign d_awid    = d_awvalid ? {1'b0, dn_wr_q.bank, 1'b0, dn_wr_q.slot} : 6'd0;
  assign d_awaddr  = d_awvalid
                     ? ((dn_wr_q.is_bypass && !dn_wr_q.len) ? {dn_wr_q.addr[L2_PA_W-1:5], 5'd0} : dn_wr_q.addr)
                     : '0;
  assign d_awlen   = d_awvalid ? {7'd0, dn_wr_q.len} : 8'd0;

  assign d_wvalid  = dn_wr_q.act && dn_wr_q.aw_done && !dn_wr_q.w_done;
  always_comb begin
    if (d_wvalid) begin
      if (dn_wr_q.is_bypass && !dn_wr_q.len) begin
        d_wdata = bk_dn_w_data[dn_wr_q.bank] << {dn_wr_q.addr[4:0], 3'b000};
        d_wstrb = bk_dn_w_strb[dn_wr_q.bank] << dn_wr_q.addr[4:0];
      end else begin
        d_wdata = bk_dn_w_data[dn_wr_q.bank];
        d_wstrb = bk_dn_w_strb[dn_wr_q.bank];
      end
      d_wlast = (dn_wr_q.beat == dn_wr_q.len);
    end else begin
      d_wdata = 256'd0;
      d_wstrb = 32'd0;
      d_wlast = 1'b0;
    end
  end
  assign d_bready = 1'b1;

  // =========================================================================
  // Step 1: Upstream Egress (pop consumed R/B + drain bank r_out_q + ICache 2Q)
  // =========================================================================
  logic [IC_RQ_IW-1:0]  ic_dem_head_d, ic_dem_tail_d;
  logic [IC_RQ_CW-1:0]  ic_dem_cnt_d;
  logic                 ic_dem_push_v;
  up_r_ent_t            ic_dem_push_ent;
  logic [IC_RQ_IW-1:0]  ic_pf_head_d, ic_pf_tail_d;
  logic [IC_RQ_CW-1:0]  ic_pf_cnt_d;
  logic                 ic_pf_push_v;
  up_r_ent_t            ic_pf_push_ent;
  logic                 ic_sel_d;
  logic [7:0]           ic_front_stall_d;
  logic                 ic_switch_hold_d;

  logic [DC_BUF_IW-1:0] dc_r_buf_head_d, dc_r_buf_tail_d;
  logic [DC_RQ_CW-1:0]  dc_r_cnt_d;
  logic                 ptw_r_head_d, ptw_r_tail_d;
  logic [1:0]           ptw_r_cnt_p, ptw_r_cnt_d;
  logic                 ext_r_head_d, ext_r_tail_d;
  logic [1:0]           ext_r_cnt_p, ext_r_cnt_d;
  logic [3:0]           up_b_head_d  [L2_NW];
  logic [4:0]           up_b_cnt_s1  [L2_NW];
  logic [L2_BANK_W-1:0] up_r_rr_d;

  always_comb begin
    logic [L2_BANK_W-1:0] b;
    logic [1:0]           m_dst;
    logic                 ic_pop, ic_dem_pop, ic_pf_pop;
    logic [IC_RQ_CW-1:0]  ic_dem_cnt_p, ic_pf_cnt_p;
    logic                 dc_pop, dc_head_load_p, dc_r_buf_pop, ptw_pop, ext_pop_r;
    logic [DC_RQ_CW-1:0]  dc_r_cnt_p;

    b     = '0;
    m_dst = 2'd0;

    // 1.1 Pop consumed upstream responses
    // Note: ic_pop is NOT gated by !ic_switch_hold_q so if ICache accepts the
    // adapter-latched response during the 1-cycle hold window, it is popped cleanly.
    ic_pop        = ic_cur_v && m_rd_resp_ready[L2_M_ICACHE];
    ic_dem_pop    = ic_pop && !ic_sel_q;
    ic_pf_pop     = ic_pop &&  ic_sel_q;
    ic_dem_head_d = ic_dem_pop ? (ic_dem_head_q + IC_RQ_IW'(1)) : ic_dem_head_q;
    ic_dem_cnt_p  = ic_dem_pop ? (ic_dem_cnt_q  - IC_RQ_CW'(1)) : ic_dem_cnt_q;
    ic_pf_head_d  = ic_pf_pop  ? (ic_pf_head_q  + IC_RQ_IW'(1)) : ic_pf_head_q;
    ic_pf_cnt_p   = ic_pf_pop  ? (ic_pf_cnt_q   - IC_RQ_CW'(1)) : ic_pf_cnt_q;

    dc_pop       = dc_r_head_v_q && m_rd_resp_ready[L2_M_DCACHE_R];
    dc_r_cnt_p   = dc_pop ? (dc_r_cnt_q - DC_RQ_CW'(1)) : dc_r_cnt_q;

    ptw_pop      = (ptw_r_cnt_q != 2'd0) && m_rd_resp_ready[L2_M_PTW_R];
    ptw_r_head_d = ptw_pop ? ~ptw_r_head_q : ptw_r_head_q;
    ptw_r_cnt_p  = ptw_pop ? (ptw_r_cnt_q - 2'd1) : ptw_r_cnt_q;

    ext_pop_r    = (ext_r_cnt_q != 2'd0) && m_rd_resp_ready[3];
    ext_r_head_d = ext_pop_r ? ~ext_r_head_q : ext_r_head_q;
    ext_r_cnt_p  = ext_pop_r ? (ext_r_cnt_q - 2'd1) : ext_r_cnt_q;

    for (int w = 0; w < L2_NW; w++) begin
      logic pop_w;
      pop_w          = (up_b_cnt_q[w] != 5'd0) && m_wr_resp_ready[w];
      up_b_head_d[w] = pop_w ? (up_b_head_q[w] + 4'd1) : up_b_head_q[w];
      up_b_cnt_s1[w] = pop_w ? (up_b_cnt_q[w]  - 5'd1) : up_b_cnt_q[w];
    end

    // 1.2 Drain up to 1 ready read response per destination queue (RR across banks, WR_PORTS=1)
    for (int bi = 0; bi < L2_BANKS; bi++) bk_egress_pop[bi] = 1'b0;
    ic_dem_push_v   = 1'b0; ic_dem_push_ent = '0;
    ic_pf_push_v    = 1'b0; ic_pf_push_ent  = '0;
    dc_r_push_v     = 1'b0; dc_r_push_ent   = '0;
    ptw_r_push_v    = 1'b0; ptw_r_push_ent  = '0;
    ext_r_push_v    = 1'b0; ext_r_push_ent  = '0;
    for (int k = 0; k < L2_BANKS; k++) begin
      b = up_r_rr_q + L2_BANK_W'(k);
      if (bk_rout_v[b]) begin
        m_dst = bk_rout_head[b].master;
        if (m_dst == 2'(L2_M_ICACHE)) begin
          if (!bk_rout_head[b].id[3]) begin
            if (!ic_dem_push_v && (ic_dem_cnt_p < IC_RQ_CW'(L2_IC_RQ_N))) begin
              ic_dem_push_v    = 1'b1;
              ic_dem_push_ent  = '{id: bk_rout_head[b].id, data: bk_rout_head[b].data};
              bk_egress_pop[b] = 1'b1;
            end
          end else begin
            if (!ic_pf_push_v && (ic_pf_cnt_p < IC_RQ_CW'(L2_IC_RQ_N))) begin
              ic_pf_push_v     = 1'b1;
              ic_pf_push_ent   = '{id: bk_rout_head[b].id, data: bk_rout_head[b].data};
              bk_egress_pop[b] = 1'b1;
            end
          end
        end else if (m_dst == 2'(L2_M_DCACHE_R)) begin
          if (!dc_r_push_v && (dc_r_cnt_p < DC_RQ_CW'(L2_UP_RQ_N))) begin
            dc_r_push_v      = 1'b1;
            dc_r_push_ent    = '{id: bk_rout_head[b].id, data: bk_rout_head[b].data};
            bk_egress_pop[b] = 1'b1;
          end
        end else if (m_dst == 2'(L2_M_PTW_R)) begin
          // Wave 10 H3: pure-FF ptw_r_cnt_q < 2 severs m_rd_resp_ready[2] -> bk_egress_pop -> l2_bank/rout_cnt_q
          // (mem_route allows max 1 outstanding PTW read; SVA in g_f1_bp_sva guards ptw_r_cnt_q < 2).
          if (!ptw_r_push_v && (ptw_r_cnt_q < 2'(L2_UP_PTW_RQ_N))) begin
            ptw_r_push_v     = 1'b1;
            ptw_r_push_ent   = '{id: bk_rout_head[b].id, data: bk_rout_head[b].data};
            bk_egress_pop[b] = 1'b1;
          end
        end else begin
          // Wave 10 H3: pure-FF ext_r_cnt_q < 2 severs m_rd_resp_ready[3] -> bk_egress_pop -> l2_bank/rout_cnt_q
          // (peripheral_axi allows max 1 outstanding read; SVA in g_f1_bp_sva guards ext_r_cnt_q < 2).
          if (!ext_r_push_v && (ext_r_cnt_q < 2'(L2_UP_EXT_RQ_N))) begin
            ext_r_push_v     = 1'b1;
            ext_r_push_ent   = '{id: bk_rout_head[b].id, data: bk_rout_head[b].data[L2_UP_EXT_DW-1:0]};
            bk_egress_pop[b] = 1'b1;
          end
        end
      end
    end
    ic_dem_cnt_d  = ic_dem_cnt_p + {{(IC_RQ_CW-1){1'b0}}, ic_dem_push_v};
    ic_dem_tail_d = ic_dem_tail_q + {{(IC_RQ_IW-1){1'b0}}, ic_dem_push_v};
    ic_pf_cnt_d   = ic_pf_cnt_p + {{(IC_RQ_CW-1){1'b0}}, ic_pf_push_v};
    ic_pf_tail_d  = ic_pf_tail_q + {{(IC_RQ_IW-1){1'b0}}, ic_pf_push_v};
    dc_r_cnt_d         = dc_r_cnt_p + {{(DC_RQ_CW-1){1'b0}}, dc_r_push_v};
    dc_r_head_v_d      = (dc_r_cnt_d != '0);
    dc_head_load_p     = !dc_r_head_v_q || ((dc_r_cnt_q == DC_RQ_CW'(1)) && dc_pop);
    dc_r_buf_we        = dc_r_push_v && !dc_head_load_p;
    dc_r_buf_pop       = dc_pop && (dc_r_cnt_q > DC_RQ_CW'(1));
    dc_r_head_we       = (dc_head_load_p && dc_r_push_v) || dc_r_buf_pop;
    dc_r_head_ent_next = dc_head_load_p ? dc_r_push_ent : dc_r_buf_q[dc_r_buf_head_q];
    dc_r_buf_head_d    = dc_r_buf_pop ? dc_buf_inc(dc_r_buf_head_q) : dc_r_buf_head_q;
    dc_r_buf_tail_d    = dc_r_buf_we  ? dc_buf_inc(dc_r_buf_tail_q) : dc_r_buf_tail_q;
    ptw_r_cnt_d   = ptw_r_cnt_p + {1'b0, ptw_r_push_v};
    ptw_r_tail_d  = ptw_r_push_v ? ~ptw_r_tail_q : ptw_r_tail_q;
    ext_r_cnt_d   = ext_r_cnt_p + {1'b0, ext_r_push_v};
    ext_r_tail_d  = ext_r_push_v ? ~ext_r_tail_q : ext_r_tail_q;
    up_r_rr_d = up_r_rr_q + L2_BANK_W'(1);

    // 1.3 MASTER_ICACHE 2:1 priority arbitration (Demand > Prefetch) + race-free HoL escape hatch
    ic_sel_d         = ic_sel_q;
    ic_front_stall_d = ic_front_stall_q;
    ic_switch_hold_d = 1'b0;
    if (!ic_cur_v || ic_pop) begin
      ic_front_stall_d = 8'd0;
      ic_sel_d         = (ic_dem_cnt_d != '0) ? 1'b0 : (ic_pf_cnt_d != '0) ? 1'b1 : 1'b0;
    end else if (ic_switch_hold_q) begin
      ic_front_stall_d = 8'd0;
      if (ic_sel_q && (ic_dem_cnt_d != '0)) ic_sel_d = 1'b0;
    end else if (ic_sel_q) begin
      ic_front_stall_d = (ic_front_stall_q < 8'd255) ? (ic_front_stall_q + 8'd1) : 8'd255;
      if ((ic_front_stall_d >= 8'd16) && (ic_dem_cnt_d != '0)) ic_switch_hold_d = 1'b1;
    end else begin
      ic_front_stall_d = 8'd0;
    end
  end

  // =========================================================================
  // Step 2: Downstream DDR/L3 Handshakes & Next AR / AW Selection
  // =========================================================================
  logic                 ar_hs_g, r_hs_g, w_last_hs_g, b_hs_g;
  logic [L2_BANK_W-1:0] r_bank_g, b_bank_g;
  logic [L2_MSHR_W-1:0] r_slot_g;
  logic [L2_VQD_W-1:0]  b_slot_g;

  assign ar_hs_g     = dn_ar_q.v && d_arready;
  assign r_hs_g      = d_rvalid;
  assign r_bank_g    = d_rid[3 +: L2_BANK_W];
  assign r_slot_g    = d_rid[L2_MSHR_W-1:0];
  assign w_last_hs_g = d_wvalid && d_wready && d_wlast;
  assign b_hs_g      = d_bvalid;
  assign b_bank_g    = d_bid[3 +: L2_BANK_W];
  assign b_slot_g    = d_bid[L2_VQD_W-1:0];

  dn_ar_t               dn_ar_d;
  dn_wr_t               dn_wr_d;
  logic [L2_BANK_W-1:0] dn_ar_rr_d, dn_aw_rr_d;
  logic [3:0]           up_b_tail_s2 [L2_NW];
  logic [4:0]           up_b_cnt_s2  [L2_NW];

  always_comb begin
    logic                 ar_picked, aw_picked, cand;
    logic [1:0]           bm;
    logic [L2_BANK_W-1:0] b;
    bm   = 2'd0;
    b    = '0;
    cand = 1'b0;

    // Bypass write B response push (Step 2.4)
    for (int w = 0; w < L2_NW; w++) begin
      b_push1_v[w]    = 1'b0;
      b_push1_idx[w]  = up_b_tail_q[w];
      b_push1_ent[w]  = '0;
      up_b_tail_s2[w] = up_b_tail_q[w];
      up_b_cnt_s2[w]  = up_b_cnt_s1[w];
    end
    if (b_hs_g && bk_dn_b_is_byp[b_bank_g]) begin
      bm = bk_dn_b_master[b_bank_g];
      if ((bm < 2'(L2_NW)) && (up_b_cnt_s1[bm[0]] < 5'(L2_UP_BQ_N))) begin
        b_push1_v[bm[0]]    = 1'b1;
        b_push1_idx[bm[0]]  = up_b_tail_q[bm[0]];
        b_push1_ent[bm[0]]  = '{id: bk_dn_b_up_id[b_bank_g], resp: d_bresp};
        up_b_tail_s2[bm[0]] = up_b_tail_q[bm[0]] + 4'd1;
        up_b_cnt_s2[bm[0]]  = up_b_cnt_s1[bm[0]] + 5'd1;
      end
    end

    // Step 2.1 + 2.5: AR completion & next AR pick (PTW > Demand/Bypass > PF)
    dn_ar_d    = dn_ar_q;
    dn_ar_rr_d = dn_ar_rr_q;
    if (ar_hs_g) dn_ar_d.v = 1'b0;
    ar_picked = dn_ar_d.v;
    for (int prio = 0; prio < 3; prio++) begin
      for (int k = 0; k < L2_BANKS; k++) begin
        b    = dn_ar_rr_q + L2_BANK_W'(k);
        cand = bk_ar_cand_v[b] && (bk_ar_cand_prio[b] == 2'(prio));
        if (!ar_picked && cand) begin
          dn_ar_d    = '{v: 1'b1, bank: b, slot: bk_ar_cand_slot[b],
                         addr: bk_ar_cand_addr[b], len: bk_ar_cand_len[b], is_bypass: bk_ar_cand_byp[b]};
          dn_ar_rr_d = b + L2_BANK_W'(1);
          ar_picked  = 1'b1;
        end
      end
    end

    // Step 2.3 + 2.6: AW/W completion & next AW pick (round-robin across banks)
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
    for (int k = 0; k < L2_BANKS; k++) begin
      b = dn_aw_rr_q + L2_BANK_W'(k);
      if (!aw_picked && bk_aw_cand_v[b]) begin
        dn_wr_d    = '{act: 1'b1, aw_done: 1'b0, w_done: 1'b0, bank: b, slot: bk_aw_cand_slot[b],
                       addr: bk_aw_cand_addr[b], len: bk_aw_cand_len[b], beat: 1'b0, is_bypass: bk_aw_cand_byp[b]};
        dn_aw_rr_d = b + L2_BANK_W'(1);
        aw_picked  = 1'b1;
      end
    end
  end

  // =========================================================================
  // 4 Independent Homogeneous 256 KiB TRUE 6T 1RW Banks (Step-and-Repeat)
  // =========================================================================
  for (genvar b = 0; b < L2_BANKS; b++) begin : g_bank
    l2_wr_req_t   b_wr_push_req  [L2_NW];
    l2_rd_req_t   b_rd_push_req  [L2_NR];

    for (genvar w = 0; w < L2_NW; w++) begin : g_wr_flat
      assign b_wr_push_req[w] = bk_wr_push_req[b * L2_NW + w];
    end
    for (genvar k = 0; k < L2_NR; k++) begin : g_rd_flat
      assign b_rd_push_req[k] = bk_rd_push_req[b * L2_NR + k];
    end

    l2_bank u_bank (
      .clk               (clk),
      .rst_n             (rst_n),
      .rst_sw_addr       (rst_sw_addr),
      .sram_cfg          (sram_cfg),
      .bank_id_i         (L2_BANK_W'(b)),
      .egress_pop        (bk_egress_pop[b]),
      .rout_valid        (bk_rout_v[b]),
      .rout_head         (bk_rout_head[b]),
      .dn_ar_hs          (ar_hs_g && (dn_ar_q.bank == L2_BANK_W'(b))),
      .dn_ar_hs_slot     (dn_ar_q.slot),
      .dn_ar_cur_v       (dn_ar_q.v && (dn_ar_q.bank == L2_BANK_W'(b))),
      .dn_ar_cur_slot    (dn_ar_q.slot),
      .dn_r_hs           (r_hs_g && (r_bank_g == L2_BANK_W'(b))),
      .dn_r_slot         (r_slot_g),
      .dn_r_data         (d_rdata),
      .dn_w_last_hs      (w_last_hs_g && (dn_wr_q.bank == L2_BANK_W'(b))),
      .dn_w_slot         (dn_wr_q.slot),
      .dn_w_beat         (dn_wr_q.beat && !(dn_wr_q.is_bypass && !dn_wr_q.len)),
      .dn_b_hs           (b_hs_g && (b_bank_g == L2_BANK_W'(b))),
      .dn_b_slot         (b_slot_g),
      .ar_cand_v         (bk_ar_cand_v[b]),
      .ar_cand_prio      (bk_ar_cand_prio[b]),
      .ar_cand_slot      (bk_ar_cand_slot[b]),
      .ar_cand_addr      (bk_ar_cand_addr[b]),
      .ar_cand_len       (bk_ar_cand_len[b]),
      .ar_cand_byp       (bk_ar_cand_byp[b]),
      .aw_cand_v         (bk_aw_cand_v[b]),
      .aw_cand_slot      (bk_aw_cand_slot[b]),
      .aw_cand_addr      (bk_aw_cand_addr[b]),
      .aw_cand_len       (bk_aw_cand_len[b]),
      .aw_cand_byp       (bk_aw_cand_byp[b]),
      .dn_b_is_byp       (bk_dn_b_is_byp[b]),
      .dn_b_master       (bk_dn_b_master[b]),
      .dn_b_up_id        (bk_dn_b_up_id[b]),
      .dn_w_data         (bk_dn_w_data[b]),
      .dn_w_strb         (bk_dn_w_strb[b]),
      .pf_s3_trig_v      (bk_pf_s3_trig_v[b]),
      .pf_s3_trig_pf     (bk_pf_s3_trig_pf[b]),
      .pf_s3_trig_bop_pf (bk_pf_s3_trig_bop[b]),
      .pf_s3_trig_line   (bk_pf_s3_trig_line[b]),
      .pf_s3_trig_pch    (bk_pf_s3_trig_pch[b]),
      .pf_s4_trig_v      (bk_pf_s4_trig_v[b]),
      .pf_s4_trig_pf     (bk_pf_s4_trig_pf[b]),
      .pf_s4_trig_bop_pf (bk_pf_s4_trig_bop[b]),
      .pf_s4_trig_line   (bk_pf_s4_trig_line[b]),
      .pf_s4_trig_pch    (bk_pf_s4_trig_pch[b]),
      .pf_fill_v         (bk_pf_fill_v[b]),
      .pf_fill_pf        (bk_pf_fill_pf[b]),
      .pf_fill_line      (bk_pf_fill_line[b]),
      .pf_evict_v        (bk_pf_evict_v[b]),
      .pf_evict_line     (bk_pf_evict_line[b]),
      .pf_bingo_sent     (bk_pf_bingo_sent[b]),
      .pf_q_has_room     (bk_pf_has_room[b]),
      .pf_push_v         (bk_pf_push_v[b]),
      .pf_push_req       (bk_pf_push_req[b]),
      .wr_q_cnt_p        (bk_wr_cnt_p[b]),
      .ptw_q_cnt_p       (bk_ptw_cnt_p[b]),
      .rd_q_cnt_p        (bk_rd_cnt_p[b]),
      .wr_push_v         (bk_wr_push_v[b]),
      .wr_push_req       (b_wr_push_req),
      .ptw_push_v        (bk_ptw_push_v[b]),
      .ptw_push_req      (bk_ptw_push_req[b]),
      .rd_push_v         (bk_rd_push_v[b]),
      .rd_push_req       (b_rd_push_req)
    );
  end

  // =========================================================================
  // Step 5: Embedded L2 Prefetchers (ext_pf[32] > 1-FF Fair BOP<->Bingo RR -> Target Bank pf_q)
  // =========================================================================
  localparam int EXT_IW = $clog2(L2_EXT_PF_Q);
  localparam int EXT_CW = $clog2(L2_EXT_PF_Q + 1);

  logic                 ev_trig_v, ev_trig_pf, ev_fill_v, ev_fill_pf, ev_evict_v, ev_bingo_sent;
  logic [L2_LINE_W-1:0] ev_trig_line, ev_fill_line, ev_evict_line;
  logic [11:0]          ev_trig_pch;
  // Wave 3B (W4): 1-cycle registered event stage between l2_bank and {u_bop, u_bingo}
  logic                 ev_trig_v_q, ev_trig_pf_q, ev_fill_v_q, ev_fill_pf_q, ev_bingo_sent_q;
  logic [L2_LINE_W-1:0] ev_trig_line_q, ev_fill_line_q;
  logic [11:0]          ev_trig_pch_q;
  logic                 bop_bingo_rr_q, bop_bingo_rr_d;
  logic                 ext_empty, ext_pop, bop_empty, bop_pop, bg_empty, bg_pop;
  logic [L2_LINE_W-1:0] ext_head, bop_head, bg_head;

  // 32-entry deduplicated external L2 prefetch ring buffer (pure-FF ext_pf_near_full backpressure at >= 28)
  logic [L2_LINE_W-1:0]   ext_q_line_q [L2_EXT_PF_Q];
  logic [L2_EXT_PF_Q-1:0] ext_q_valid_q, ext_valid_p, ext_valid_d;
  logic [EXT_IW-1:0]      ext_head_q, ext_head_p, ext_head_d;
  logic [EXT_IW-1:0]      ext_tail_q, ext_tail_d;
  logic [EXT_CW-1:0]      ext_cnt_q, ext_cnt_p, ext_cnt_d;
  logic                   ext_dup, ext_push;

  assign ext_empty        = (ext_cnt_q == '0);
  assign ext_head         = ext_q_line_q[ext_head_q];
  assign ext_pf_near_full = (ext_cnt_q >= EXT_CW'(L2_EXT_PF_BP));

  // Fold per-bank events: all banks' Step 3 triggers (0..3) beat Step 4 triggers (0..3), matching AXI_L2::seq
  always_comb begin
    ev_trig_v     = 1'b0; ev_trig_pf   = 1'b0; ev_trig_line = '0; ev_trig_pch = 12'd0;
    ev_fill_v     = 1'b0; ev_fill_pf   = 1'b0; ev_fill_line = '0;
    ev_evict_v    = 1'b0; ev_evict_line = '0;
    ev_bingo_sent = 1'b0;
    for (int b = L2_BANKS - 1; b >= 0; b--) begin
      if (bk_pf_s4_trig_v[b]) begin
        ev_trig_v    = 1'b1;
        ev_trig_pf   = bk_pf_s4_trig_pf[b];
        ev_trig_line = bk_pf_s4_trig_line[b];
        ev_trig_pch  = bk_pf_s4_trig_pch[b];
      end
    end
    for (int b = L2_BANKS - 1; b >= 0; b--) begin
      if (bk_pf_s3_trig_v[b]) begin
        ev_trig_v    = 1'b1;
        ev_trig_pf   = bk_pf_s3_trig_pf[b];
        ev_trig_line = bk_pf_s3_trig_line[b];
        ev_trig_pch  = bk_pf_s3_trig_pch[b];
      end
      if (bk_pf_fill_v[b]) begin
        ev_fill_v    = 1'b1;
        ev_fill_pf   = bk_pf_fill_pf[b];
        ev_fill_line = bk_pf_fill_line[b];
      end
      if (bk_pf_evict_v[b]) begin
        ev_evict_v    = 1'b1;
        ev_evict_line = bk_pf_evict_line[b];
      end
      if (bk_pf_bingo_sent[b]) ev_bingo_sent = 1'b1;
    end
  end

  always_comb begin
    logic [L2_BANK_W-1:0] ext_bk, bop_bk, bg_bk;
    logic                 bop_can, bg_can;
    ext_pop        = 1'b0;
    bop_pop        = 1'b0;
    bg_pop         = 1'b0;
    bop_bingo_rr_d = bop_bingo_rr_q;
    for (int b = 0; b < L2_BANKS; b++) begin
      bk_pf_push_v[b]   = 1'b0;
      bk_pf_push_req[b] = '0;
    end
    ext_bk  = ext_head[L2_BANK_W-1:0];
    bop_bk  = bop_head[L2_BANK_W-1:0];
    bg_bk   = bg_head[L2_BANK_W-1:0];
    bop_can = !bop_empty && bk_pf_has_room[bop_bk];
    bg_can  = !bg_empty && (!l2_ram_line_ok(bg_head) || bk_pf_has_room[bg_bk]);

    if (!ext_empty) begin
      if (bk_pf_has_room[ext_bk]) begin
        bk_pf_push_v[ext_bk]   = 1'b1;
        bk_pf_push_req[ext_bk] = '{line: ext_head, from_bingo: 1'b0};
        ext_pop                = 1'b1;
      end
    end else if (bop_bingo_rr_q) begin
      if (bg_can) begin
        bg_pop         = 1'b1;
        bop_bingo_rr_d = 1'b0;
        if (l2_ram_line_ok(bg_head)) begin
          bk_pf_push_v[bg_bk]   = 1'b1;
          bk_pf_push_req[bg_bk] = '{line: bg_head, from_bingo: 1'b1};
        end
      end else if (bop_can) begin
        bk_pf_push_v[bop_bk]   = 1'b1;
        bk_pf_push_req[bop_bk] = '{line: bop_head, from_bingo: 1'b0};
        bop_pop                = 1'b1;
        bop_bingo_rr_d         = 1'b1;
      end
    end else begin
      if (bop_can) begin
        bk_pf_push_v[bop_bk]   = 1'b1;
        bk_pf_push_req[bop_bk] = '{line: bop_head, from_bingo: 1'b0};
        bop_pop                = 1'b1;
        bop_bingo_rr_d         = 1'b1;
      end else if (bg_can) begin
        bg_pop         = 1'b1;
        bop_bingo_rr_d = 1'b0;
        if (l2_ram_line_ok(bg_head)) begin
          bk_pf_push_v[bg_bk]   = 1'b1;
          bk_pf_push_req[bg_bk] = '{line: bg_head, from_bingo: 1'b1};
        end
      end
    end
  end

  always_comb begin
    ext_valid_p = ext_pop ? (ext_q_valid_q & ~(L2_EXT_PF_Q'(1) << ext_head_q)) : ext_q_valid_q;
    ext_head_p  = ext_pop ? (ext_head_q + EXT_IW'(1)) : ext_head_q;
    ext_cnt_p   = ext_pop ? (ext_cnt_q - EXT_CW'(1)) : ext_cnt_q;

    ext_dup = 1'b0;
    for (int i = 0; i < L2_EXT_PF_Q; i++) begin
      if (ext_valid_p[i] && (ext_q_line_q[i] == ext_pf_line)) ext_dup = 1'b1;
    end
    ext_push = ext_pf_valid && l2_ram_line_ok(ext_pf_line) && !ext_dup;

    ext_head_d  = ext_head_p;
    ext_tail_d  = ext_tail_q;
    ext_valid_d = ext_valid_p;
    ext_cnt_d   = ext_cnt_p;
    if (ext_push) begin
      ext_tail_d = ext_tail_q + EXT_IW'(1);
      if (ext_cnt_p == EXT_CW'(L2_EXT_PF_Q)) begin
        ext_head_d = ext_head_p + EXT_IW'(1);
      end else begin
        ext_valid_d = ext_valid_p | (L2_EXT_PF_Q'(1) << ext_tail_q);
        ext_cnt_d   = ext_cnt_p + EXT_CW'(1);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      bop_bingo_rr_q <= 1'b0;
      ext_q_valid_q  <= '0;
      ext_head_q     <= '0;
      ext_tail_q     <= '0;
      ext_cnt_q      <= '0;
    end else begin
      bop_bingo_rr_q <= bop_bingo_rr_d;
      ext_q_valid_q  <= ext_valid_d;
      ext_head_q     <= ext_head_d;
      ext_tail_q     <= ext_tail_d;
      ext_cnt_q      <= ext_cnt_d;
    end
  end

  always_ff @(posedge clk) begin
    if (ext_push) ext_q_line_q[ext_tail_q] <= ext_pf_line;
  end

  l2_bop u_bop (
    .clk, .rst_n,
    .pop_head    (bop_pop),
    .fill_v      (ev_fill_v_q),
    .fill_pf     (ev_fill_pf_q),
    .fill_line   (ev_fill_line_q),
    .trig_v      (ev_trig_v_q),
    .trig_line   (ev_trig_line_q),
    .q_empty     (bop_empty),
    .q_head_line (bop_head)
  );

  l2_bingo u_bingo (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .pop_head    (bg_pop),
    .pf_sent     (ev_bingo_sent_q),
    .trig_v      (ev_trig_v_q),
    .trig_pf     (ev_trig_pf_q),
    .trig_line   (ev_trig_line_q),
    .trig_pch    (ev_trig_pch_q),
    .evict_v     (ev_evict_v),
    .evict_reg   (ev_evict_line[L2_LINE_W-1:6]),
    .q_empty     (bg_empty),
    .q_head_line (bg_head)
  );

  // =========================================================================
  // Step 6: Upstream Ingress (Dispatch up_wr_q / up_rd_q + Accept New Reqs)
  // =========================================================================
  up_wr_slot_t up_wr_d     [L2_NW];
  up_rd_slot_t up_rd_d     [L2_NR];
  logic        rd_acc_d    [L2_NR];
  logic [3:0]  rd_acc_id_d [L2_NR];
  logic        wr_acc_d    [L2_NW];
  logic [3:0]  up_b_tail_d [L2_NW];
  logic [4:0]  up_b_cnt_d  [L2_NW];
  logic [1:0]  up_rd_rr_d;

  always_comb begin
    logic [2:0]           wr_cnt_cur  [L2_BANKS];
    logic                 full_cacheable, can_push, can_post_b;
    logic [L2_BANK_W-1:0] wb;
    logic [1:0]           m_rr;
    logic                 same_cyc, can_acc;

    full_cacheable = 1'b0; can_push = 1'b0; can_post_b = 1'b0;
    wb = '0; m_rr = 2'd0;
    same_cyc = 1'b0; can_acc = 1'b0;

    for (int b = 0; b < L2_BANKS; b++) begin
      wr_cnt_cur[b]    = bk_wr_cnt_p[b];
      bk_wr_push_v[b]  = '0;
      bk_ptw_push_v[b] = 1'b0;
      bk_ptw_push_req[b] = '0;
      bk_rd_push_v[b]  = '0;
      for (int w = 0; w < L2_NW; w++) bk_wr_push_req[b * L2_NW + w] = '0;
      for (int k = 0; k < L2_NR; k++) bk_rd_push_req[b * L2_NR + k] = '0;
    end
    for (int w = 0; w < L2_NW; w++) begin
      up_wr_d[w]     = up_wr_q[w];
      b_push2_v[w]   = 1'b0;
      b_push2_idx[w] = up_b_tail_s2[w];
      b_push2_ent[w] = '0;
      up_b_tail_d[w] = up_b_tail_s2[w];
      up_b_cnt_d[w]  = up_b_cnt_s2[w];
    end
    for (int m = 0; m < L2_NR; m++) up_rd_d[m] = up_rd_q[m];

    // 6.1 Dispatch captured up_wr_q -> target bank wr_q (Posted B for full 64B cacheable RAM writes)
    // Wave 3B (W16b): check pure-FF up_b_cnt_q[w] < (L2_UP_BQ_N - 1) to sever d_bid -> Step 2.4 -> Step 6.1
    for (int w = 0; w < L2_NW; w++) begin
      if (up_wr_q[w].v) begin
        full_cacheable = !up_wr_q[w].bypass && (up_wr_q[w].total_size == 8'd63) &&
                         (up_wr_q[w].addr[5:0] == 6'd0) && (&up_wr_q[w].wstrb) &&
                         l2_ram_line_ok(up_wr_q[w].addr[L2_PA_W-1:6]);
        wb         = l2_bank_of(up_wr_q[w].addr);
        can_push   = (wr_cnt_cur[wb] < 3'(L2_WRQ_N));
        can_post_b = !full_cacheable || (up_b_cnt_q[w] < 5'(L2_UP_BQ_N - 1));
        if (can_push && can_post_b) begin
          bk_wr_push_v[wb][w]       = 1'b1;
          bk_wr_push_req[{wb, 1'(w)}] = '{master: 2'(w), addr: up_wr_q[w].addr, total_size: up_wr_q[w].total_size,
                                          id: up_wr_q[w].id, is_bypass: !full_cacheable,
                                          wdata: up_wr_q[w].wdata, strb: up_wr_q[w].wstrb};
          wr_cnt_cur[wb] = wr_cnt_cur[wb] + 3'd1;
          if (full_cacheable) begin
            b_push2_v[w]   = 1'b1;
            b_push2_idx[w] = up_b_tail_s2[w];
            b_push2_ent[w] = '{id: up_wr_q[w].id, resp: 2'd0};
            up_b_tail_d[w] = up_b_tail_s2[w] + 4'd1;
            up_b_cnt_d[w]  = up_b_cnt_s2[w] + 5'd1;
          end
          up_wr_d[w].v   = 1'b0;
        end
      end
    end

    // 6.2 Dispatch captured up_rd_q -> target bank ptw_q / rd_q (RR, RAW check vs start-of-cycle up_wr_q)
    // Wave 3B (W16b): check pure-FF up_wr_q[w].v (strictly conservative, decouples Step 6.1 -> Step 6.2)
    // Wave 10 H4a: hoist fixed-master RAW/cacheable/bank checks off up_rd_rr_q, dispatch PTW directly,
    // rotate only 16 1-bit want flags by up_rd_rr_q, and compute bk_rd_push_v via parallel 4-bit prefix
    // against pure-FF bk_rd_cnt_p thresholds (strictly 0-cycle bit-exact).
    begin
      logic [L2_NR-1:0]     m_wr_haz, m_cacheable, m_elig, m_is_ptw;
      logic [L2_BANK_W-1:0] m_rb       [L2_NR];
      l2_rd_req_t           m_req_rd   [L2_NR];
      logic [L2_BANKS-1:0]  m_want_rd  [L2_NR];
      l2_rd_req_t           k_req_rd   [L2_NR];
      logic                 ptw_go;
      logic [L2_BANK_W-1:0] ptw_rb;

      // 6.2a Fixed-master parallel precompute (pure FF, zero up_rd_rr_q dependency)
      for (int m = 0; m < L2_NR; m++) begin
        m_wr_haz[m] = 1'b0;
        for (int w = 0; w < L2_NW; w++) begin
          if (up_wr_q[w].v && (up_wr_q[w].addr[L2_PA_W-1:6] == up_rd_q[m].addr[L2_PA_W-1:6]))
            m_wr_haz[m] = 1'b1;
        end
        m_cacheable[m] = !up_rd_q[m].bypass && (up_rd_q[m].total_size == 8'd63) &&
                         (up_rd_q[m].addr[5:0] == 6'd0) && l2_ram_line_ok(up_rd_q[m].addr[L2_PA_W-1:6]);
        m_rb[m]        = l2_bank_of(up_rd_q[m].addr);
        m_elig[m]      = up_rd_q[m].v && !m_wr_haz[m];
        m_is_ptw[m]    = (m == L2_M_PTW_R) && m_cacheable[m];
        m_req_rd[m]    = '{master: 2'(m), addr: up_rd_q[m].addr, total_size: up_rd_q[m].total_size,
                           id: up_rd_q[m].id, is_bypass: !m_cacheable[m], pc_hash: up_rd_q[m].pc_hash};
        for (int b = 0; b < L2_BANKS; b++) begin
          m_want_rd[m][b] = m_elig[m] && !m_is_ptw[m] && (m_rb[m] == L2_BANK_W'(b));
        end
      end

      // 6.2b Direct PTW dispatch (only m == L2_M_PTW_R can push to ptw_q; zero up_rd_rr_q dependency)
      ptw_rb = m_rb[L2_M_PTW_R];
      ptw_go = m_elig[L2_M_PTW_R] && m_is_ptw[L2_M_PTW_R] && (bk_ptw_cnt_p[ptw_rb] < 4'(L2_RDQ_N));
      if (ptw_go) begin
        bk_ptw_push_v[ptw_rb]   = 1'b1;
        bk_ptw_push_req[ptw_rb] = '{master: 2'(L2_M_PTW_R), addr: up_rd_q[L2_M_PTW_R].addr,
                                    total_size: up_rd_q[L2_M_PTW_R].total_size, id: up_rd_q[L2_M_PTW_R].id,
                                    is_bypass: 1'b0, pc_hash: up_rd_q[L2_M_PTW_R].pc_hash};
        up_rd_d[L2_M_PTW_R].v   = 1'b0;
      end

      // 6.2c Rotate 4 request payloads directly from pure FFs (broadcast across banks; l2_bank gates by rd_push_v)
      for (int k = 0; k < L2_NR; k++) begin
        m_rr = up_rd_rr_q + 2'(k);
        k_req_rd[k] = m_req_rd[m_rr];
      end

      // 6.2d Per-bank 4-bit parallel monotone prefix against pure-FF bk_rd_cnt_p thresholds
      for (int b = 0; b < L2_BANKS; b++) begin
        logic free_ge1, free_ge2, free_ge3, free_ge4;
        logic w0, w1, w2, w3;
        logic p3_eq0, p3_le1, p3_le2;
        free_ge1 = (bk_rd_cnt_p[b] <= 4'(L2_RDQ_N - 1));
        free_ge2 = (bk_rd_cnt_p[b] <= 4'(L2_RDQ_N - 2));
        free_ge3 = (bk_rd_cnt_p[b] <= 4'(L2_RDQ_N - 3));
        free_ge4 = (bk_rd_cnt_p[b] <= 4'(L2_RDQ_N - 4));

        w0 = m_want_rd[up_rd_rr_q + 2'd0][b];
        w1 = m_want_rd[up_rd_rr_q + 2'd1][b];
        w2 = m_want_rd[up_rd_rr_q + 2'd2][b];
        w3 = m_want_rd[up_rd_rr_q + 2'd3][b];

        p3_eq0 = !w0 && !w1 && !w2;
        p3_le1 = (!w0 && !w1) || (!w0 && !w2) || (!w1 && !w2);
        p3_le2 = !(w0 && w1 && w2);

        bk_rd_push_v[b][0] = w0 && free_ge1;
        bk_rd_push_v[b][1] = w1 && (w0 ? free_ge2 : free_ge1);
        bk_rd_push_v[b][2] = w2 && (free_ge3 || (free_ge2 && !(w0 && w1)) || (free_ge1 && !w0 && !w1));
        bk_rd_push_v[b][3] = w3 && (free_ge4 || (free_ge3 && p3_le2) || (free_ge2 && p3_le1) || (free_ge1 && p3_eq0));

        for (int k = 0; k < L2_NR; k++) begin
          bk_rd_push_req[b * L2_NR + k] = k_req_rd[k];
        end
      end

      for (int k = 0; k < L2_NR; k++) begin
        m_rr = up_rd_rr_q + 2'(k);
        if (bk_rd_push_v[0][k] || bk_rd_push_v[1][k] || bk_rd_push_v[2][k] || bk_rd_push_v[3][k]) begin
          up_rd_d[m_rr].v = 1'b0;
        end
      end
    end
    up_rd_rr_d = up_rd_rr_q + 2'd1;

    // 6.3 Accept new upstream read / write requests into free slots (checks post-6.1/6.2 up_rd_d/up_wr_d!)
    for (int m = 0; m < L2_NR; m++) begin
      same_cyc = (m == L2_M_DCACHE_R);
      can_acc  = !up_rd_d[m].v && (same_cyc || !rd_acc_q[m]);
      if (can_acc && m_rd_valid[m]) begin
        up_rd_d[m]     = '{v: 1'b1, addr: m_rd_addr[m], total_size: m_rd_size[m], id: m_rd_id[m],
                           bypass: m_rd_bypass[m],
                           pc_hash: (m == L2_M_DCACHE_R) ? m_rd_dcache_pc_hash : 12'd0};
        rd_acc_d[m]    = 1'b1;
        rd_acc_id_d[m] = m_rd_id[m];
      end else begin
        rd_acc_d[m]    = 1'b0;
        rd_acc_id_d[m] = 4'd0;
      end
      m_rd_acc_new[m]    = rd_acc_d[m];
      m_rd_acc_new_id[m] = rd_acc_id_d[m];
    end

    for (int w = 0; w < L2_NW; w++) begin
      same_cyc = (w == L2_M_DCACHE_W);
      can_acc  = !up_wr_d[w].v && (same_cyc || !wr_acc_q[w]);
      if (can_acc && m_wr_valid[w]) begin
        up_wr_d[w]  = '{v: 1'b1, addr: m_wr_addr[w], total_size: m_wr_size[w], id: m_wr_id[w],
                        bypass: m_wr_bypass[w], wdata: m_wr_data[w], wstrb: m_wr_strb[w]};
        wr_acc_d[w] = 1'b1;
      end else begin
        wr_acc_d[w] = 1'b0;
      end
      m_wr_acc_new[w] = wr_acc_d[w];
    end
  end

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int m = 0; m < L2_NR; m++) begin
        up_rd_q[m]     <= '0;
        rd_acc_q[m]    <= 1'b0;
        rd_acc_id_q[m] <= 4'd0;
      end
      dc_r_buf_head_q  <= '0;
      dc_r_buf_tail_q  <= '0;
      dc_r_cnt_q       <= '0;
      dc_r_head_v_q    <= 1'b0;
      dc_r_head_id_q   <= 4'd0;
      ptw_r_head_q     <= 1'b0;
      ptw_r_tail_q     <= 1'b0;
      ptw_r_cnt_q      <= 2'd0;
      ext_r_head_q     <= 1'b0;
      ext_r_tail_q     <= 1'b0;
      ext_r_cnt_q      <= 2'd0;
      ic_dem_head_q    <= '0;
      ic_dem_tail_q    <= '0;
      ic_dem_cnt_q     <= '0;
      ic_pf_head_q     <= '0;
      ic_pf_tail_q     <= '0;
      ic_pf_cnt_q      <= '0;
      ic_sel_q         <= 1'b0;
      ic_front_stall_q <= 8'd0;
      ic_switch_hold_q <= 1'b0;
      for (int w = 0; w < L2_NW; w++) begin
        up_wr_q[w]     <= '0;
        wr_acc_q[w]    <= 1'b0;
        up_b_head_q[w] <= 4'd0;
        up_b_tail_q[w] <= 4'd0;
        up_b_cnt_q[w]  <= 5'd0;
      end
      dn_ar_q          <= '0;
      dn_wr_q          <= '0;
      dn_ar_rr_q       <= '0;
      dn_aw_rr_q       <= '0;
      up_r_rr_q        <= '0;
      up_rd_rr_q       <= 2'd0;
      ev_trig_v_q      <= 1'b0;
      ev_trig_pf_q     <= 1'b0;
      ev_trig_line_q   <= '0;
      ev_trig_pch_q    <= 12'd0;
      ev_fill_v_q      <= 1'b0;
      ev_fill_pf_q     <= 1'b0;
      ev_fill_line_q   <= '0;
      ev_bingo_sent_q  <= 1'b0;
    end else begin
      for (int m = 0; m < L2_NR; m++) begin
        up_rd_q[m]     <= up_rd_d[m];
        rd_acc_q[m]    <= rd_acc_d[m];
        rd_acc_id_q[m] <= rd_acc_id_d[m];
      end
      dc_r_buf_head_q  <= dc_r_buf_head_d;
      dc_r_buf_tail_q  <= dc_r_buf_tail_d;
      dc_r_cnt_q       <= dc_r_cnt_d;
      dc_r_head_v_q    <= dc_r_head_v_d;
      if (!dc_r_head_v_d)     dc_r_head_id_q <= 4'd0;
      else if (dc_r_head_we)  dc_r_head_id_q <= dc_r_head_ent_next.id;
      ptw_r_head_q     <= ptw_r_head_d;
      ptw_r_tail_q     <= ptw_r_tail_d;
      ptw_r_cnt_q      <= ptw_r_cnt_d;
      ext_r_head_q     <= ext_r_head_d;
      ext_r_tail_q     <= ext_r_tail_d;
      ext_r_cnt_q      <= ext_r_cnt_d;
      ic_dem_head_q    <= ic_dem_head_d;
      ic_dem_tail_q    <= ic_dem_tail_d;
      ic_dem_cnt_q     <= ic_dem_cnt_d;
      ic_pf_head_q     <= ic_pf_head_d;
      ic_pf_tail_q     <= ic_pf_tail_d;
      ic_pf_cnt_q      <= ic_pf_cnt_d;
      ic_sel_q         <= ic_sel_d;
      ic_front_stall_q <= ic_front_stall_d;
      ic_switch_hold_q <= ic_switch_hold_d;
      for (int w = 0; w < L2_NW; w++) begin
        up_wr_q[w]     <= up_wr_d[w];
        wr_acc_q[w]    <= wr_acc_d[w];
        up_b_head_q[w] <= up_b_head_d[w];
        up_b_tail_q[w] <= up_b_tail_d[w];
        up_b_cnt_q[w]  <= up_b_cnt_d[w];
      end
      dn_ar_q          <= dn_ar_d;
      dn_wr_q          <= dn_wr_d;
      dn_ar_rr_q       <= dn_ar_rr_d;
      dn_aw_rr_q       <= dn_aw_rr_d;
      up_r_rr_q        <= up_r_rr_d;
      up_rd_rr_q       <= up_rd_rr_d;
      ev_trig_v_q      <= ev_trig_v;
      ev_trig_pf_q     <= ev_trig_pf;
      ev_trig_line_q   <= ev_trig_line;
      ev_trig_pch_q    <= ev_trig_pch;
      ev_fill_v_q      <= ev_fill_v;
      ev_fill_pf_q     <= ev_fill_pf;
      ev_fill_line_q   <= ev_fill_line;
      ev_bingo_sent_q  <= ev_bingo_sent;
    end
  end

  always_ff @(posedge clk) begin
    if (ic_dem_push_v) ic_dem_q[ic_dem_tail_q] <= ic_dem_push_ent;
    if (ic_pf_push_v)  ic_pf_q[ic_pf_tail_q]   <= ic_pf_push_ent;
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, d_rid[5], d_bid[5], d_bid[2], ev_evict_line[5:0],
                       bk_pf_s3_trig_bop[0], bk_pf_s3_trig_bop[1], bk_pf_s3_trig_bop[2], bk_pf_s3_trig_bop[3],
                       bk_pf_s4_trig_bop[0], bk_pf_s4_trig_bop[1], bk_pf_s4_trig_bop[2], bk_pf_s4_trig_bop[3]};

`ifndef SYNTHESIS
  for (genvar w = 0; w < L2_NW; w++) begin : g_w16b_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      up_b_cnt_d[w] <= 5'(L2_UP_BQ_N));
    assert property (@(posedge clk) disable iff (!rst_n)
      b_push2_v[w] |-> (up_b_cnt_s2[w] < 5'(L2_UP_BQ_N)));
    assert property (@(posedge clk) disable iff (!rst_n)
      !(b_push1_v[w] && b_push2_v[w] && (b_push1_idx[w] == b_push2_idx[w])));
  end
  // F1 + A3b SVA guards: per-master specialized up_r buffers never overflow and m=3 MMIO read fits in 32b
  localparam int DC_RQ_IW_SVA = $clog2(L2_UP_RQ_N);
  up_r_ent_t               _sva_dc_ref_q [L2_UP_RQ_N];
  logic [DC_RQ_IW_SVA-1:0] _sva_dc_head_q, _sva_dc_tail_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      _sva_dc_head_q <= '0;
      _sva_dc_tail_q <= '0;
    end else begin
      if (dc_r_head_v_q && m_rd_resp_ready[L2_M_DCACHE_R]) _sva_dc_head_q <= _sva_dc_head_q + DC_RQ_IW_SVA'(1);
      if (dc_r_push_v) begin
        _sva_dc_ref_q[_sva_dc_tail_q] <= dc_r_push_ent;
        _sva_dc_tail_q                <= _sva_dc_tail_q + DC_RQ_IW_SVA'(1);
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) dc_r_cnt_d <= DC_RQ_CW'(L2_UP_RQ_N));
  assert property (@(posedge clk) disable iff (!rst_n) ic_dem_cnt_d <= IC_RQ_CW'(L2_IC_RQ_N));
  assert property (@(posedge clk) disable iff (!rst_n) ic_pf_cnt_d  <= IC_RQ_CW'(L2_IC_RQ_N));
  assert property (@(posedge clk) disable iff (!rst_n)
    (dc_r_buf_head_q < DC_BUF_IW'(DC_BUF_N)) && (dc_r_buf_tail_q < DC_BUF_IW'(DC_BUF_N)));
  // Wave 9 T7 + A3b SVA guards: 1-head + 3-backing FIFO matches 4-entry reference ring bit-for-bit
  assert property (@(posedge clk) disable iff (!rst_n)
    dc_r_head_v_q == (dc_r_cnt_q != '0));
  assert property (@(posedge clk) disable iff (!rst_n)
    dc_r_head_v_q |-> ((dc_r_head_id_q == _sva_dc_ref_q[_sva_dc_head_q].id) &&
                       (dc_r_head_data_q == _sva_dc_ref_q[_sva_dc_head_q].data)));
  assert property (@(posedge clk) disable iff (!rst_n)
    !dc_r_head_v_q |-> (dc_r_head_id_q == 4'd0));
  assert property (@(posedge clk) disable iff (!rst_n) ptw_r_cnt_d <= 2'(L2_UP_PTW_RQ_N));
  assert property (@(posedge clk) disable iff (!rst_n) ext_r_cnt_d <= 2'(L2_UP_EXT_RQ_N));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(ptw_r_push_v && (ptw_r_cnt_p >= 2'(L2_UP_PTW_RQ_N))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(ext_r_push_v && (ext_r_cnt_p >= 2'(L2_UP_EXT_RQ_N))));
  assert property (@(posedge clk) disable iff (!rst_n)
    m_rd_valid[3] |-> (m_rd_size[3] < 8'(L2_UP_EXT_DW / 8)));
  for (genvar b = 0; b < L2_BANKS; b++) begin : g_f1_bp_sva
    // Wave 10 H3 strengthened SVA: pure-FF ptw_r_cnt_q / ext_r_cnt_q < 2 whenever bk_rout_v holds m=2/3
    assert property (@(posedge clk) disable iff (!rst_n)
      !(bk_rout_v[b] && (bk_rout_head[b].master == 2'(L2_M_PTW_R)) &&
        (ptw_r_cnt_q >= 2'(L2_UP_PTW_RQ_N))));
    assert property (@(posedge clk) disable iff (!rst_n)
      !(bk_rout_v[b] && (bk_rout_head[b].master == 2'd3) &&
        (ext_r_cnt_q >= 2'(L2_UP_EXT_RQ_N))));
  end
`endif

endmodule
`default_nettype wire
