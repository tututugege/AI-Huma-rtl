`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L2.cpp  step_bank_pipes / resolve_bank_op / step_bank_s0
// One 256 KiB 8-way TRUE 6T 1RW Private L2 Bank (512 sets x 8 ways x 64 B, 4 banks = 1 MiB, Wave 1c):
// - Tag+Meta SRAM: 1 x ttg_sram_1rw(512, 168, MASK_W=1, INIT_SWEEP=1) with 1-entry registered tag_wr_q
//   write buffer + pure-FF S1/S2 forwarding (severs S2 Tag compare -> tag_we -> S0).
// - Data SRAM: 8 ways x ttg_sram_1rw(512, 512, MASK_W=1, INIT_SWEEP=0) with 2-cycle multi-cycle read
//   (data_rd_hold_q / L2_EV_WAIT_RD holds en==0 on cycle t+1 so SRAM t_cq + 8:1 512b way-mux settle over
//   2 cycles with 0 extra read latency: data_lat=3).
// - Decoupled S0 arbitration: reads registered *_q state only with conservative credits & evict_set_haz_q,
//   evaluates all 5 candidates in parallel with flat 5:1 priority mux; BYPASS_RD refill routed via S0->S1->S2.
// - 8-entry ring-buffer r_out_q with single-level parallel waiter write; registered *_cnt_q & AR/AW exported.
module l2_bank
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
  input  logic [L2_BANK_W-1:0]     bank_id_i,
  // Egress pop (Step 1: bank r_out_q front -> up_r_q)
  input  logic                 egress_pop,
  output logic                 rout_valid,
  output l2_rout_t             rout_head,
  // Downstream DDR/L3 handshake events (Step 2) & registered active AR / W / B
  input  logic                 dn_ar_hs,
  input  logic [L2_MSHR_W-1:0] dn_ar_hs_slot,
  input  logic                 dn_ar_cur_v,
  input  logic [L2_MSHR_W-1:0] dn_ar_cur_slot,
  input  logic                 dn_r_hs,
  input  logic [L2_MSHR_W-1:0] dn_r_slot,
  input  logic [255:0]         dn_r_data,
  input  logic                 dn_w_last_hs,
  input  logic [L2_VQD_W-1:0]  dn_w_slot,
  input  logic                 dn_w_beat,
  input  logic                 dn_b_hs,
  input  logic [L2_VQD_W-1:0]  dn_b_slot,
  // Pre-selected downstream AR / AW candidates & active W / B views (registered *_q state)
  output logic                 ar_cand_v,
  output logic [1:0]           ar_cand_prio,
  output logic [L2_MSHR_W-1:0] ar_cand_slot,
  output logic [L2_PA_W-1:0]   ar_cand_addr,
  output logic                 ar_cand_len,
  output logic                 ar_cand_byp,
  output logic                 aw_cand_v,
  output logic [L2_VQD_W-1:0]  aw_cand_slot,
  output logic [L2_PA_W-1:0]   aw_cand_addr,
  output logic                 aw_cand_len,
  output logic                 aw_cand_byp,
  output logic                 dn_b_is_byp,
  output logic [1:0]           dn_b_master,
  output logic [3:0]           dn_b_up_id,
  output logic [255:0]         dn_w_data,
  output logic [31:0]          dn_w_strb,
  // Prefetcher events emitted this cycle (Steps 3 & 4 kept separate so l2_cache prioritizes all S3 > S4)
  output logic                 pf_s3_trig_v,
  output logic                 pf_s3_trig_pf,
  output logic [L2_LINE_W-1:0] pf_s3_trig_line,
  output logic [11:0]          pf_s3_trig_pch,
  output logic                 pf_s4_trig_v,
  output logic                 pf_s4_trig_pf,
  output logic [L2_LINE_W-1:0] pf_s4_trig_line,
  output logic [11:0]          pf_s4_trig_pch,
  output logic                 pf_fill_v,
  output logic                 pf_fill_pf,
  output logic [L2_LINE_W-1:0] pf_fill_line,
  output logic                 pf_evict_v,
  output logic [L2_LINE_W-1:0] pf_evict_line,
  output logic                 pf_bingo_sent,
  // Prefetch candidate push (Step 5; registered occupancy)
  output logic                 pf_q_has_room,
  input  logic                 pf_push_v,
  input  l2_pf_req_t           pf_push_req,
  // Upstream ingress pushes (Step 6; registered occupancy exported for multi-master dispatch)
  output logic [2:0]           wr_q_cnt_p,
  output logic [3:0]           ptw_q_cnt_p,
  output logic [3:0]           rd_q_cnt_p,
  input  logic [L2_NW-1:0]     wr_push_v,
  input  l2_wr_req_t           wr_push_req   [L2_NW],
  input  logic                 ptw_push_v,
  input  l2_rd_req_t           ptw_push_req,
  input  logic [L2_NR-1:0]     rd_push_v,
  input  l2_rd_req_t           rd_push_req   [L2_NR]
);

  // =========================================================================
  // Types & State Registers
  // =========================================================================
  typedef struct packed {
    logic                 v;
    l2_op_e               kind;
    logic [1:0]           master;
    logic [L2_PA_W-1:0]   addr;
    logic [7:0]           total_size;
    logic [3:0]           id;
    logic [11:0]          pc_hash;
    logic [L2_MSHR_W-1:0] mshr_slot;
    logic [3:0]           ref_wcnt;
    logic                 ref_need_vqd;
    logic                 from_bingo;
    logic [511:0]         wdata;
    logic [63:0]          strb;
  } tag_pipe_t;

  typedef struct packed {
    logic                 v;
    logic [1:0]           master;
    logic [3:0]           id;
    logic                 is_bypass;
    logic [5:0]           addr_off;
    logic [L2_WAY_W-1:0]  way;
  } dp_meta_t;

  typedef struct packed {
    logic         v;
    logic [1:0]   master;
    logic [3:0]   id;
    logic         is_bypass;
    logic [5:0]   addr_off;
    logic [511:0] data;
  } dp_data_t;

  typedef struct packed {
    l2_mshr_st_e          state;
    logic [L2_PA_W-1:0]   addr;
    logic                 len;
    logic                 is_pf;
    logic                 pf_from_bingo;
    logic                 is_ptw;
    logic                 is_bypass;
    logic                 stale_drop;
    logic [1:0]           beats_done;
    logic [3:0]           waiter_cnt;
    logic [L2_WAIT_N-1:0][1:0] w_master;
    logic [L2_WAIT_N-1:0][3:0] w_id;
  } mshr_ctrl_t;

  typedef struct packed {
    l2_vqd_st_e         state;
    logic [L2_PA_W-1:0] addr;
    logic               len;
    logic [1:0]         master;
    logic [3:0]         up_id;
    logic               is_bypass;
  } vqd_ctrl_t;

  typedef struct packed {
    logic [1:0]         master;
    logic [L2_PA_W-1:0] addr;
    logic [7:0]         total_size;
    logic [3:0]         id;
    logic               is_bypass;
  } wr_ctrl_t;

  function automatic logic [L2_MSHR_N-1:0] first_set_oh6(input logic [L2_MSHR_N-1:0] v);
    logic [L2_MSHR_N-1:0] oh;
    oh[0] = v[0];
    oh[1] = v[1] & ~v[0];
    oh[2] = v[2] & ~(|v[1:0]);
    oh[3] = v[3] & ~(|v[2:0]);
    oh[4] = v[4] & ~(|v[3:0]);
    oh[5] = v[5] & ~(|v[4:0]);
    return oh;
  endfunction

  function automatic logic [L2_WAYS-1:0] first_set_oh8(input logic [L2_WAYS-1:0] v);
    logic [L2_WAYS-1:0] oh;
    oh[0] = v[0];
    oh[1] = v[1] & ~v[0];
    oh[2] = v[2] & ~(|v[1:0]);
    oh[3] = v[3] & ~(|v[2:0]);
    oh[4] = v[4] & ~(|v[3:0]);
    oh[5] = v[5] & ~(|v[4:0]);
    oh[6] = v[6] & ~(|v[5:0]);
    oh[7] = v[7] & ~(|v[6:0]);
    return oh;
  endfunction

  function automatic logic [L2_WAY_W-1:0] oh8_to_way(input logic [L2_WAYS-1:1] oh);
    return {oh[4] | oh[5] | oh[6] | oh[7],
            oh[2] | oh[3] | oh[6] | oh[7],
            oh[1] | oh[3] | oh[5] | oh[7]};
  endfunction

  function automatic logic [L2_MSHR_W-1:0] oh6_to_mshr(input logic [L2_MSHR_N-1:1] oh);
    return {oh[4] | oh[5],
            oh[2] | oh[3],
            oh[1] | oh[3] | oh[5]};
  endfunction

  // Zero-shift ring-buffer queues (head_q / head_oh_q / front_q / tail_q / cnt_q; valid_q bitmap for wr_q & pf_q)
  l2_rd_req_t            ptw_q_q  [L2_RDQ_N];
  logic [2:0]            ptw_head_q, ptw_tail_q;
  logic [L2_RDQ_N-1:0]   ptw_head_oh_q;
  l2_rd_req_t            ptw_front_q;
  logic [3:0]            ptw_cnt_q;
  l2_rd_req_t            rd_q_q   [L2_RDQ_N];
  logic [2:0]            rd_head_q, rd_tail_q;
  logic [L2_RDQ_N-1:0]   rd_head_oh_q;
  l2_rd_req_t            rd_front_q;
  logic [3:0]            rd_cnt_q;
  l2_wr_req_t            wr_q_q   [L2_WRQ_N];
  logic [1:0]            wr_head_q, wr_tail_q;
  logic [L2_WRQ_N-1:0]   wr_head_oh_q;
  wr_ctrl_t              wr_front_ctrl_q;
  logic [2:0]            wr_cnt_q;
  logic [L2_WRQ_N-1:0]   wr_valid_q;
  l2_pf_req_t            pf_q_q   [L2_PFQ_N];
  logic [2:0]            pf_head_q, pf_tail_q;
  logic [L2_PFQ_N-1:0]   pf_head_oh_q;
  l2_pf_req_t            pf_front_q;
  logic [3:0]            pf_cnt_q;
  logic [L2_PFQ_N-1:0]   pf_valid_q;

  // A3: 8-entry r_out_q ring buffer per bank (0.00% IPC delta; -16,576 FFs across 4 banks)
  localparam int BANK_ROUT_N  = (L2_ROUT_N >= 8) ? 8 : L2_ROUT_N;
  localparam int BANK_ROUT_W  = $clog2(BANK_ROUT_N);
  localparam int BANK_ROUT_CW = $clog2(BANK_ROUT_N + 1);

  l2_rout_t                  rout_q_q [BANK_ROUT_N];
  logic [BANK_ROUT_W-1:0]    rout_head_q, rout_tail_q;
  logic [BANK_ROUT_N-1:0]    rout_head_oh_q;
  logic [BANK_ROUT_CW-1:0]   rout_cnt_q;

  // Pipelines, registered 1-entry tag_wr_q, 2-cycle Data read-hold & 3-cycle dirty eviction
  tag_pipe_t                  s1_q, s2_q;
  logic [L2_SET_META_W-1:0]   s2_meta_q;
  logic                       s1_hold_v_q;
  logic [L2_SET_META_W-1:0]   s1_hold_meta_q;

  logic                       tag_wr_v_q;
  logic [L2_SET_W-1:0]        tag_wr_set_q;
  logic [L2_SET_META_W-1:0]   tag_wr_data_q;
  logic                       s2_tag_fwd_q;

  dp_meta_t                   dp0_q, dp1_q;
  dp_data_t                   dp2_q;
  logic [1:0]                 dp_rout_cnt_q;
  logic                       data_rd_hold_q;
  l2_ev_st_e                  ev_st_q;
  logic [L2_SET_W-1:0]        ev_set_q;
  logic [L2_WAY_W-1:0]        ev_way_q;
  logic [L2_WAYS-1:0]         ev_way_oh_q;
  logic [L2_VQD_W-1:0]        ev_vqd_slot_q;
  logic [511:0]               ev_wdata_q;

  // MSHR & VQD state
  mshr_ctrl_t   mshr_q      [L2_MSHR_N];
  logic [511:0] mshr_data_q [L2_MSHR_N];
  vqd_ctrl_t    vqd_q       [L2_VQD_N];
  logic [511:0] vqd_wdata_q [L2_VQD_N];
  logic [63:0]  vqd_strb_q  [L2_VQD_N];

  localparam int ROUT_BITS    = $bits(l2_rout_t);
  localparam int RD_REQ_BITS  = $bits(l2_rd_req_t);
  localparam int WR_CTRL_BITS = $bits(wr_ctrl_t);
  localparam int PF_REQ_BITS  = $bits(l2_pf_req_t);

  logic [ROUT_BITS-1:0] rout_q_bits [BANK_ROUT_N];
  logic [ROUT_BITS-1:0] rout_head_bits;
  for (genvar i = 0; i < BANK_ROUT_N; i++) begin : g_rout_bits
    assign rout_q_bits[i] = rout_q_q[i];
  end
  ttg_onehot_mux #(.N(BANK_ROUT_N), .W(ROUT_BITS)) u_rout_head_mux (
    .sel  (rout_head_oh_q),
    .data (rout_q_bits),
    .out  (rout_head_bits)
  );

  assign rout_valid    = (rout_cnt_q != '0);
  assign rout_head     = l2_rout_t'(rout_head_bits);
  assign wr_q_cnt_p    = wr_cnt_q;
  assign ptw_q_cnt_p   = ptw_cnt_q;
  assign rd_q_cnt_p    = rd_cnt_q;
  assign pf_q_has_room = (pf_cnt_q < 4'(L2_PFQ_N));

  // =========================================================================
  // TRUE 6T 1RW SRAM Macros (Tag+Meta + 8 way-selected Data arrays)
  // =========================================================================
  logic                       tag_re, tag_we;
  logic [L2_SET_W-1:0]        tag_rset, tag_wset;
  logic [L2_SET_META_W-1:0]   tag_wdata, tag_rdata;

  assign tag_we    = tag_wr_v_q;
  assign tag_wset  = tag_wr_set_q;
  assign tag_wdata = tag_wr_data_q;

  ttg_sram_1rw #(
    .DEPTH      (L2_SETS),
    .WIDTH      (L2_SET_META_W),
    .MASK_W     (1),
    .INIT_VAL   (L2_SET_META_INIT),
    .INIT_SWEEP (1'b1),
    .TAG        ("L2_TAG_META")
  ) u_tag_sram (
    .clk         (clk),
    .rst_n       (rst_n),
    .rst_sw_addr (rst_sw_addr),
    .en          (tag_re || tag_we),
    .we    (tag_we),
    .addr  (tag_we ? tag_wset : tag_rset),
    .wdata (tag_wdata),
    .wmask (1'b1),
    .rdata (tag_rdata),
    .sram_cfg (sram_cfg)
  );

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(tag_re && tag_we));
`endif

  logic                 data_re, data_we;
  logic [L2_WAYS-1:0]   data_way_oh;
  logic [L2_SET_W-1:0]  data_addr;
  logic [511:0]         data_wdata;
  logic [511:0]         data_rdata [L2_WAYS];

  for (genvar w = 0; w < L2_WAYS; w++) begin : g_dway
    logic we_w, re_w;
    assign we_w = data_we && data_way_oh[w];
    assign re_w = data_re && data_way_oh[w];

    ttg_sram_1rw #(
      .DEPTH      (L2_SETS),
      .WIDTH      (512),
      .MASK_W     (1),
      .INIT_SWEEP (1'b0),
      .TAG        ("L2_DATA")
    ) u_data_sram (
      .clk         (clk),
      .rst_n       (rst_n),
      .rst_sw_addr (rst_sw_addr),
      .en          (re_w || we_w),
      .we    (we_w),
      .addr  (data_addr),
      .wdata (data_wdata),
      .wmask (1'b1),
      .rdata (data_rdata[w]),
      .sram_cfg (sram_cfg)
    );

`ifndef SYNTHESIS
    logic prev_re_q;
    always_ff @(posedge clk) begin
      if (!rst_n) prev_re_q <= 1'b0;
      else        prev_re_q <= re_w;
    end
    assert property (@(posedge clk) disable iff (!rst_n) !(re_w && we_w));
    assert property (@(posedge clk) disable iff (!rst_n) prev_re_q |-> !(re_w || we_w));
`endif
  end

  // =========================================================================
  // Downstream AR / AW Candidate Pre-Selection & Active W / B Bank Muxes
  // (Pure Registered *_q State — Decoupled & Bus-Minimized!)
  // =========================================================================
  always_comb begin
    logic [L2_MSHR_N-1:0] mshr_ar_cand_ptw, mshr_ar_cand_dem, mshr_ar_cand_pf;
    logic [L2_VQD_N-1:0]  vqd_aw_cand;
    logic                 ptw_v, dem_v, pf_v;
    logic [L2_MSHR_W-1:0] ptw_slot, dem_slot, pf_slot, ar_slot;

    for (int i = 0; i < L2_MSHR_N; i++) begin
      logic in_vqd, is_pure_pf, elig, just_hs;
      in_vqd = 1'b0;
      for (int v = 0; v < L2_VQD_N; v++) begin
        if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[L2_PA_W-1:6] == mshr_q[i].addr[L2_PA_W-1:6])) in_vqd = 1'b1;
      end
      just_hs    = dn_ar_hs && (dn_ar_hs_slot == L2_MSHR_W'(i));
      is_pure_pf = mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 4'd0);
      elig       = (mshr_q[i].state == MS_WAIT_AR) && !mshr_q[i].stale_drop && !just_hs && !in_vqd;
      mshr_ar_cand_ptw[i] = elig && mshr_q[i].is_ptw;
      mshr_ar_cand_dem[i] = elig && !mshr_q[i].is_ptw && !is_pure_pf;
      mshr_ar_cand_pf[i]  = elig && is_pure_pf;
    end
    ptw_v    = 1'b0; ptw_slot = '0;
    dem_v    = 1'b0; dem_slot = '0;
    pf_v     = 1'b0; pf_slot  = '0;
    for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
      if (mshr_ar_cand_ptw[i]) begin ptw_v = 1'b1; ptw_slot = L2_MSHR_W'(i); end
      if (mshr_ar_cand_dem[i]) begin dem_v = 1'b1; dem_slot = L2_MSHR_W'(i); end
      if (mshr_ar_cand_pf[i])  begin pf_v  = 1'b1; pf_slot  = L2_MSHR_W'(i); end
    end
    ar_slot      = ptw_v ? ptw_slot : dem_v ? dem_slot : pf_slot;
    ar_cand_v    = ptw_v || dem_v || pf_v;
    ar_cand_prio = ptw_v ? 2'd0 : dem_v ? 2'd1 : 2'd2;
    ar_cand_slot = ar_slot;
    ar_cand_addr = mshr_q[ar_slot].addr;
    ar_cand_len  = mshr_q[ar_slot].len;
    ar_cand_byp  = mshr_q[ar_slot].is_bypass;

    for (int v = 0; v < L2_VQD_N; v++) begin
      logic blk_mshr, just_wlast;
      blk_mshr = 1'b0;
      for (int i = 0; i < L2_MSHR_N; i++) begin
        if ((mshr_q[i].state == MS_WAIT_R || mshr_q[i].state == MS_WAIT_REFILL) &&
            (mshr_q[i].addr[L2_PA_W-1:6] == vqd_q[v].addr[L2_PA_W-1:6])) blk_mshr = 1'b1;
      end
      just_wlast     = dn_w_last_hs && (dn_w_slot == L2_VQD_W'(v));
      vqd_aw_cand[v] = (vqd_q[v].state == VQ_WAIT_AW) && !just_wlast && !blk_mshr;
    end
    aw_cand_v    = 1'b0;
    aw_cand_slot = '0;
    for (int v = L2_VQD_N - 1; v >= 0; v--) begin
      if (vqd_aw_cand[v]) begin
        aw_cand_v    = 1'b1;
        aw_cand_slot = L2_VQD_W'(v);
      end
    end
    aw_cand_addr = vqd_q[aw_cand_slot].addr;
    aw_cand_len  = vqd_q[aw_cand_slot].len;
    aw_cand_byp  = vqd_q[aw_cand_slot].is_bypass;
  end

  assign dn_w_data   = dn_w_beat ? vqd_wdata_q[dn_w_slot][511:256] : vqd_wdata_q[dn_w_slot][255:0];
  assign dn_w_strb   = dn_w_beat ? vqd_strb_q[dn_w_slot][63:32]    : vqd_strb_q[dn_w_slot][31:0];
  assign dn_b_is_byp = vqd_q[dn_b_slot].is_bypass;
  assign dn_b_master = vqd_q[dn_b_slot].master;
  assign dn_b_up_id  = vqd_q[dn_b_slot].up_id;

  // =========================================================================
  // Pure-FF S2 Stall & Tag Pipe Forwarding
  // =========================================================================
  logic s2_stalled, s2_exec, tag_avail;
  assign s2_stalled = s2_q.v && (data_rd_hold_q || (ev_st_q != L2_EV_IDLE));
  assign s2_exec    = s2_q.v && !s2_stalled;
  assign tag_avail  = !s2_stalled && !tag_wr_v_q;

  logic [L2_SET_W-1:0]      s1_set, s2_set;
  logic [L2_TAG_W-1:0]      s2_tag;
  logic [L2_SET_META_W-1:0] s2_meta_eff, s1_meta_raw, s1_meta_eff;

  assign s1_set      = l2_set_of(s1_q.addr);
  assign s2_set      = l2_set_of(s2_q.addr);
  assign s2_tag      = l2_tag_of(s2_q.addr);
  // Pre-registered 1-bit s2_tag_fwd_q eliminates 9b (s2_set == tag_wr_set_q) comparator from S2 -> u_bop/u_bingo
  assign s2_meta_eff = s2_tag_fwd_q ? tag_wr_data_q : s2_meta_q;
  assign s1_meta_raw = s1_hold_v_q ? s1_hold_meta_q : tag_rdata;
  assign s1_meta_eff = (tag_wr_v_q && (s1_set == tag_wr_set_q)) ? tag_wr_data_q : s1_meta_raw;

  // =========================================================================
  // Step 3: S2 Tag Compare, Data Pipe, Eviction FSM, & Tag Write Buffer
  // =========================================================================
  l2_way_meta_t s2_ways [L2_WAYS];
  always_comb begin
    for (int w = 0; w < L2_WAYS; w++) begin
      s2_ways[w] = l2_way_meta_t'(s2_meta_eff[w * L2_WAY_META_W +: L2_WAY_META_W]);
    end
  end

  logic [L2_WAYS-1:0]  s2_hit_vec, s2_hit_oh, s2_vic_oh;
  logic [L2_WAYS-1:0]  s2_way_pf_vec, s2_way_pf_bingo_vec, s2_way_dirty_vec;
  logic                s2_hit_any;
  logic [L2_WAY_W-1:0] s2_hit_way, s2_vic_way;
  logic [1:0]          s2_add_r;

  always_comb begin
    logic [L2_WAYS-1:0] inv_vec, r3_vec, r2_vec, r1_vec;
    logic               any_inv, any_r3, any_r2, any_r1;
    for (int w = 0; w < L2_WAYS; w++) begin
      s2_hit_vec[w]          = s2_ways[w].v && (s2_ways[w].tag == s2_tag);
      s2_way_pf_vec[w]       = s2_ways[w].pf;
      s2_way_pf_bingo_vec[w] = s2_ways[w].pf_bingo;
      s2_way_dirty_vec[w]    = s2_ways[w].d;
      inv_vec[w]             = !s2_ways[w].v;
      r3_vec[w]              = (s2_ways[w].rrpv == 2'd3);
      r2_vec[w]              = (s2_ways[w].rrpv == 2'd2);
      r1_vec[w]              = (s2_ways[w].rrpv == 2'd1);
    end
    s2_hit_any = |s2_hit_vec;
    // P0-9: set tags are unique ($onehot0 SVA below) — bypass redundant 8b first_set_oh8 off S2->Data SRAM
    s2_hit_oh  = s2_hit_vec;
    s2_hit_way = oh8_to_way(s2_hit_oh[L2_WAYS-1:1]);

    any_inv   = |inv_vec;
    any_r3    = |r3_vec;
    any_r2    = |r2_vec;
    any_r1    = |r1_vec;
    s2_vic_oh = any_inv ? first_set_oh8(inv_vec) :
                any_r3  ? first_set_oh8(r3_vec)  :
                any_r2  ? first_set_oh8(r2_vec)  :
                any_r1  ? first_set_oh8(r1_vec)  : 8'b0000_0001;
    s2_vic_way = oh8_to_way(s2_vic_oh[L2_WAYS-1:1]);
    s2_add_r   = any_r3 ? 2'd0 : any_r2 ? 2'd1 : any_r1 ? 2'd2 : 2'd3;
  end

  // Free MSHR / VQD pickers from registered *_q
  logic [L2_MSHR_W-1:0] free_mshr_q_idx;
  logic [L2_VQD_W-1:0]  free_vqd_q_idx;
  always_comb begin
    free_mshr_q_idx = '0;
    for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
      if (mshr_q[i].state == MS_FREE) free_mshr_q_idx = L2_MSHR_W'(i);
    end
    free_vqd_q_idx = '0;
    for (int i = L2_VQD_N - 1; i >= 0; i--) begin
      if (vqd_q[i].state == VQ_FREE) free_vqd_q_idx = L2_VQD_W'(i);
    end
  end

  function automatic logic [L2_SET_META_W-1:0] pack_srrip_insert_fast(
    input l2_way_meta_t       base_w [L2_WAYS],
    input logic [L2_WAYS-1:0] vic_oh,
    input logic [1:0]         add_r,
    input l2_way_meta_t       new_w
  );
    l2_way_meta_t tmp [L2_WAYS];
    logic [L2_SET_META_W-1:0] out_v;
    for (int w = 0; w < L2_WAYS; w++) begin
      if (vic_oh[w]) begin
        tmp[w]      = new_w;
        tmp[w].rrpv = 2'd2;
      end else begin
        tmp[w]      = base_w[w];
        tmp[w].rrpv = base_w[w].rrpv + add_r;
      end
      out_v[w * L2_WAY_META_W +: L2_WAY_META_W] = tmp[w];
    end
    return out_v;
  endfunction

  function automatic logic [L2_SET_META_W-1:0] pack_ways(input l2_way_meta_t ws [L2_WAYS]);
    logic [L2_SET_META_W-1:0] out_v;
    for (int w = 0; w < L2_WAYS; w++) out_v[w * L2_WAY_META_W +: L2_WAY_META_W] = ws[w];
    return out_v;
  endfunction

  // Step 3 outputs (disjoint from Step 2 & Step 4)
  logic                     s2_tag_wr_en;
  logic [L2_SET_W-1:0]      s2_tag_wr_set;
  logic [L2_SET_META_W-1:0] s2_tag_wr_data;
  dp_meta_t                 dp0_d, dp1_d;
  dp_data_t                 dp2_d;
  logic                     data_rd_hold_d;
  l2_ev_st_e                ev_st_d;
  logic [L2_SET_W-1:0]      ev_set_d;
  logic [L2_WAY_W-1:0]      ev_way_d;
  logic [L2_WAYS-1:0]       ev_way_oh_d;
  logic [L2_VQD_W-1:0]      ev_vqd_slot_d;
  logic [511:0]             ev_wdata_d;

  logic                     s3_mshr_alloc_v, s3_mshr_free_v;
  logic [L2_MSHR_W-1:0]     s3_mshr_alloc_idx, s3_mshr_free_idx;
  mshr_ctrl_t               s3_mshr_alloc_val;
  logic                     s3_vqd_alloc_v;
  logic [L2_VQD_W-1:0]      s3_vqd_alloc_idx;
  vqd_ctrl_t                s3_vqd_alloc_val;
  logic [511:0]             s3_vqd_alloc_wdata;
  logic [63:0]              s3_vqd_alloc_strb;
  logic                     s3_refill_push_v;
  logic [3:0]               s3_refill_wcnt;
  logic [L2_WAIT_N-1:0][1:0] s3_refill_wmaster;
  logic [L2_WAIT_N-1:0][3:0] s3_refill_wid;
  logic [511:0]             s3_refill_data;

  logic                     s3_trig_v, s3_trig_pf;
  logic [L2_LINE_W-1:0]     s3_trig_line;
  logic [11:0]              s3_trig_pch;

  always_comb begin
    l2_way_meta_t         nw [L2_WAYS];
    l2_way_meta_t         ins_w;
    logic [L2_LINE_W-1:0] vic_line;
    logic                 vic_v, vic_dirty, pure_pf;
    logic [511:0]         ms_d;

    ins_w   = '0;
    pure_pf = 1'b0;
    ms_d    = '0;

    // 2-cycle Data SRAM read capture: dp0 -> dp1 -> dp2 (pure 8:1 mux; bypass shift moved post-dp2_q)
    dp1_d = dp0_q;
    dp2_d = '0;
    if (dp1_q.v) begin
      dp2_d.v         = 1'b1;
      dp2_d.master    = dp1_q.master;
      dp2_d.id        = dp1_q.id;
      dp2_d.is_bypass = dp1_q.is_bypass;
      dp2_d.addr_off  = dp1_q.addr_off;
      dp2_d.data      = data_rdata[dp1_q.way];
    end
    dp0_d = '0;

    // Defaults
    s2_tag_wr_en   = 1'b0;
    s2_tag_wr_set  = s2_set;
    s2_tag_wr_data = s2_meta_eff;

    data_re        = 1'b0;
    data_we        = (ev_st_q == L2_EV_DO_WR);
    data_way_oh    = ev_way_oh_q;
    data_addr      = ev_set_q;
    data_wdata     = ev_wdata_q;
    data_rd_hold_d = 1'b0;

    ev_st_d        = (ev_st_q == L2_EV_WAIT_RD) ? L2_EV_DO_WR : L2_EV_IDLE;
    ev_set_d       = ev_set_q;
    ev_way_d       = ev_way_q;
    ev_way_oh_d    = ev_way_oh_q;
    ev_vqd_slot_d  = ev_vqd_slot_q;
    ev_wdata_d     = ev_wdata_q;

    s3_mshr_alloc_v    = 1'b0;
    s3_mshr_alloc_idx  = free_mshr_q_idx;
    s3_mshr_alloc_val  = '0;
    s3_mshr_free_v     = 1'b0;
    s3_mshr_free_idx   = s2_q.mshr_slot;
    s3_vqd_alloc_v     = 1'b0;
    s3_vqd_alloc_idx   = free_vqd_q_idx;
    s3_vqd_alloc_val   = '0;
    s3_vqd_alloc_wdata = '0;
    s3_vqd_alloc_strb  = 64'hFFFF_FFFF_FFFF_FFFF;
    s3_refill_push_v   = 1'b0;
    s3_refill_wcnt     = 4'd0;
    s3_refill_wmaster  = '0;
    s3_refill_wid      = '0;
    s3_refill_data     = '0;

    s3_trig_v      = 1'b0;
    s3_trig_pf     = 1'b0;
    s3_trig_line   = '0;
    s3_trig_pch    = 12'd0;
    pf_fill_v      = 1'b0;
    pf_fill_pf     = 1'b0;
    pf_fill_line   = '0;
    pf_evict_v     = 1'b0;
    pf_evict_line  = '0;
    pf_bingo_sent  = 1'b0;

    for (int w = 0; w < L2_WAYS; w++) nw[w] = s2_ways[w];
    begin
      logic [L2_TAG_W-1:0] vic_tag;
      vic_v     = 1'b0;
      vic_dirty = 1'b0;
      vic_tag   = '0;
      for (int w = 0; w < L2_WAYS; w++) begin
        if (s2_vic_oh[w]) begin
          vic_v     = vic_v     | s2_ways[w].v;
          vic_dirty = vic_dirty | s2_ways[w].d;
          vic_tag   = vic_tag   | s2_ways[w].tag;
        end
      end
      vic_line = {vic_tag, s2_set, bank_id_i};
    end

    if (s2_exec) begin
      case (s2_q.kind)
        OP_PTW_RD, OP_DEMAND_RD: begin
          if (s2_hit_any) begin
            for (int w = 0; w < L2_WAYS; w++) begin
              if (s2_hit_oh[w]) begin
                nw[w].rrpv = 2'd0;
                if (s2_ways[w].pf) begin
                  nw[w].pf       = 1'b0;
                  nw[w].pf_bingo = 1'b0;
                end
              end
            end
            if (|(s2_hit_oh & s2_way_pf_vec) && (s2_q.master == 2'(L2_M_DCACHE_R))) begin
              s3_trig_v    = 1'b1;
              s3_trig_pf   = |(s2_hit_oh & s2_way_pf_bingo_vec);
              s3_trig_line = s2_q.addr[L2_PA_W-1:6];
              s3_trig_pch  = s2_q.pc_hash;
            end
            s2_tag_wr_en   = 1'b1;
            s2_tag_wr_data = pack_ways(nw);
            data_re        = 1'b1;
            data_way_oh    = s2_hit_oh;
            data_addr      = s2_set;
            data_rd_hold_d = 1'b1;
            dp0_d          = '{v: 1'b1, master: s2_q.master, id: s2_q.id,
                               is_bypass: 1'b0, addr_off: s2_q.addr[5:0], way: s2_hit_way};
          end else begin
            if (s2_q.master == 2'(L2_M_DCACHE_R)) begin
              s3_trig_v    = 1'b1;
              s3_trig_pf   = 1'b0;
              s3_trig_line = s2_q.addr[L2_PA_W-1:6];
              s3_trig_pch  = s2_q.pc_hash;
            end
            s3_mshr_alloc_v               = 1'b1;
            s3_mshr_alloc_val.state       = MS_WAIT_AR;
            s3_mshr_alloc_val.addr        = {s2_q.addr[L2_PA_W-1:6], 6'd0};
            s3_mshr_alloc_val.len         = 1'b1;
            s3_mshr_alloc_val.is_ptw      = (s2_q.kind == OP_PTW_RD);
            s3_mshr_alloc_val.waiter_cnt  = 4'd1;
            s3_mshr_alloc_val.w_master[0] = s2_q.master;
            s3_mshr_alloc_val.w_id[0]     = s2_q.id;
          end
        end

        OP_BYPASS_RD: begin
          if (s2_hit_any) begin
            data_re        = 1'b1;
            data_way_oh    = s2_hit_oh;
            data_addr      = s2_set;
            data_rd_hold_d = 1'b1;
            dp0_d          = '{v: 1'b1, master: s2_q.master, id: s2_q.id,
                               is_bypass: 1'b1, addr_off: s2_q.addr[5:0], way: s2_hit_way};
          end else begin
            s3_mshr_alloc_v               = 1'b1;
            s3_mshr_alloc_val.state       = MS_WAIT_AR;
            s3_mshr_alloc_val.addr        = s2_q.addr;
            s3_mshr_alloc_val.len         = (s2_q.total_size >= 8'd32);
            s3_mshr_alloc_val.is_bypass   = 1'b1;
            s3_mshr_alloc_val.waiter_cnt  = 4'd1;
            s3_mshr_alloc_val.w_master[0] = s2_q.master;
            s3_mshr_alloc_val.w_id[0]     = s2_q.id;
          end
        end

        OP_PREFETCH: begin
          if (!s2_hit_any) begin
            pf_bingo_sent                   = s2_q.from_bingo;
            s3_mshr_alloc_v                 = 1'b1;
            s3_mshr_alloc_val.state         = MS_WAIT_AR;
            s3_mshr_alloc_val.addr          = {s2_q.addr[L2_PA_W-1:6], 6'd0};
            s3_mshr_alloc_val.len           = 1'b1;
            s3_mshr_alloc_val.is_pf         = 1'b1;
            s3_mshr_alloc_val.pf_from_bingo = s2_q.from_bingo;
            s3_mshr_alloc_val.waiter_cnt    = 4'd0;
          end
        end

        OP_CACHE_WR: begin
          s2_tag_wr_en = 1'b1;
          if (s2_hit_any) begin
            for (int w = 0; w < L2_WAYS; w++) begin
              if (s2_hit_oh[w]) begin
                nw[w].d        = 1'b1;
                nw[w].pf       = 1'b0;
                nw[w].pf_bingo = 1'b0;
                nw[w].rrpv     = 2'd0;
              end
            end
            s2_tag_wr_data = pack_ways(nw);
            data_we        = 1'b1;
            data_way_oh    = s2_hit_oh;
            data_addr      = s2_set;
            data_wdata     = s2_q.wdata;
          end else begin
            ins_w          = '{v: 1'b1, d: 1'b1, pf: 1'b0, pf_bingo: 1'b0, tag: s2_tag, rrpv: 2'd2};
            s2_tag_wr_data = pack_srrip_insert_fast(s2_ways, s2_vic_oh, s2_add_r, ins_w);
            if (vic_v) begin
              pf_evict_v    = 1'b1;
              pf_evict_line = vic_line;
            end
            if (vic_v && vic_dirty) begin
              s3_vqd_alloc_v    = 1'b1;
              s3_vqd_alloc_val  = '{state: VQ_WAIT_DATA, addr: {vic_line, 6'd0}, len: 1'b1,
                                    master: 2'd0, up_id: 4'd0, is_bypass: 1'b0};
              s3_vqd_alloc_strb = 64'hFFFF_FFFF_FFFF_FFFF;
              data_re           = 1'b1;
              data_way_oh       = s2_vic_oh;
              data_addr         = s2_set;
              ev_st_d           = L2_EV_WAIT_RD;
              ev_set_d          = s2_set;
              ev_way_d          = s2_vic_way;
              ev_way_oh_d       = s2_vic_oh;
              ev_vqd_slot_d     = free_vqd_q_idx;
              ev_wdata_d        = s2_q.wdata;
            end else begin
              data_we     = 1'b1;
              data_way_oh = s2_vic_oh;
              data_addr   = s2_set;
              data_wdata  = s2_q.wdata;
            end
          end
        end

        OP_BYPASS_WR: begin
          s3_vqd_alloc_v     = 1'b1;
          s3_vqd_alloc_val   = '{state: VQ_WAIT_AW, addr: s2_q.addr,
                                 len: (s2_q.total_size >= 8'd32),
                                 master: s2_q.master, up_id: s2_q.id, is_bypass: 1'b1};
          s3_vqd_alloc_wdata = s2_q.wdata;
          s3_vqd_alloc_strb  = s2_q.strb;
        end

        OP_REFILL: begin
          ms_d           = mshr_data_q[s2_q.mshr_slot];
          s3_mshr_free_v = 1'b1;
          if (!mshr_q[s2_q.mshr_slot].stale_drop) begin
            if (!mshr_q[s2_q.mshr_slot].is_bypass) begin
              s2_tag_wr_en = 1'b1;
              if (s2_hit_any) begin
                for (int w = 0; w < L2_WAYS; w++) begin
                  if (s2_hit_oh[w]) nw[w].rrpv = 2'd0;
                end
                s2_tag_wr_data = pack_ways(nw);
                if (!(|(s2_hit_oh & s2_way_dirty_vec))) begin
                  data_we     = 1'b1;
                  data_way_oh = s2_hit_oh;
                  data_addr   = s2_set;
                  data_wdata  = ms_d;
                end
              end else begin
                pure_pf = mshr_q[s2_q.mshr_slot].is_pf && (mshr_q[s2_q.mshr_slot].waiter_cnt == 4'd0);
                ins_w   = '{v: 1'b1, d: 1'b0, pf: pure_pf,
                            pf_bingo: (pure_pf && mshr_q[s2_q.mshr_slot].pf_from_bingo),
                            tag: s2_tag, rrpv: 2'd2};
                s2_tag_wr_data = pack_srrip_insert_fast(s2_ways, s2_vic_oh, s2_add_r, ins_w);
                pf_fill_v      = 1'b1;
                pf_fill_pf     = pure_pf && !mshr_q[s2_q.mshr_slot].pf_from_bingo;
                pf_fill_line   = mshr_q[s2_q.mshr_slot].addr[L2_PA_W-1:6];
                if (vic_v) begin
                  pf_evict_v    = 1'b1;
                  pf_evict_line = vic_line;
                end
                if (vic_v && vic_dirty) begin
                  s3_vqd_alloc_v    = 1'b1;
                  s3_vqd_alloc_val  = '{state: VQ_WAIT_DATA, addr: {vic_line, 6'd0}, len: 1'b1,
                                        master: 2'd0, up_id: 4'd0, is_bypass: 1'b0};
                  s3_vqd_alloc_strb = 64'hFFFF_FFFF_FFFF_FFFF;
                  data_re           = 1'b1;
                  data_way_oh       = s2_vic_oh;
                  data_addr         = s2_set;
                  ev_st_d           = L2_EV_WAIT_RD;
                  ev_set_d          = s2_set;
                  ev_way_d          = s2_vic_way;
                  ev_way_oh_d       = s2_vic_oh;
                  ev_vqd_slot_d     = free_vqd_q_idx;
                  ev_wdata_d        = ms_d;
                end else begin
                  data_we     = 1'b1;
                  data_way_oh = s2_vic_oh;
                  data_addr   = s2_set;
                  data_wdata  = ms_d;
                end
              end
            end
            s3_refill_push_v  = (mshr_q[s2_q.mshr_slot].waiter_cnt != 4'd0);
            s3_refill_wcnt    = mshr_q[s2_q.mshr_slot].waiter_cnt;
            s3_refill_wmaster = mshr_q[s2_q.mshr_slot].w_master;
            s3_refill_wid     = mshr_q[s2_q.mshr_slot].w_id;
            s3_refill_data    = ms_d;
          end
        end

        default: begin
        end
      endcase
    end
  end

  // S1 -> S2 pipe advance (pure-FF stall preservation of forwarded tag_wr_q)
  tag_pipe_t                s2_d;
  logic [L2_SET_META_W-1:0] s2_meta_d;
  logic                     s1_hold_v_d;
  logic [L2_SET_META_W-1:0] s1_hold_meta_d;

  always_comb begin
    if (s2_stalled) begin
      s2_d           = s2_q;
      s2_meta_d      = s2_meta_eff;
      s1_hold_v_d    = s1_q.v;
      s1_hold_meta_d = s1_meta_eff;
    end else begin
      s2_d           = s1_q;
      s2_meta_d      = s1_meta_eff;
      s1_hold_v_d    = 1'b0;
      s1_hold_meta_d = s1_hold_meta_q;
    end
  end

  // =========================================================================
  // Ring-Buffer r_out_q Next State (Step 1 pop + dp2_q + Step 3 refill waiters)
  // =========================================================================
  l2_rout_t                rout_d [BANK_ROUT_N];
  logic [BANK_ROUT_W-1:0]  rout_head_d, rout_tail_d;
  logic [BANK_ROUT_N-1:0]  rout_head_oh_d;
  logic [BANK_ROUT_CW-1:0] rout_cnt_d;

  always_comb begin
    logic                    do_pop;
    logic [BANK_ROUT_W-1:0]  base_ref;
    logic [BANK_ROUT_CW-1:0] push_cnt;
    logic [511:0]            dp2_data_eff;

    do_pop       = egress_pop && (rout_cnt_q != '0);
    base_ref     = rout_tail_q + BANK_ROUT_W'(dp2_q.v);
    push_cnt     = BANK_ROUT_CW'(dp2_q.v) + (s3_refill_push_v ? BANK_ROUT_CW'(s3_refill_wcnt) : '0);
    dp2_data_eff = dp2_q.is_bypass ? (dp2_q.data >> {dp2_q.addr_off, 3'b000}) : dp2_q.data;

    rout_head_d    = do_pop ? (rout_head_q + BANK_ROUT_W'(1)) : rout_head_q;
    rout_head_oh_d = do_pop ? {rout_head_oh_q[BANK_ROUT_N-2:0], rout_head_oh_q[BANK_ROUT_N-1]} : rout_head_oh_q;
    rout_tail_d    = rout_tail_q + push_cnt[BANK_ROUT_W-1:0];
    rout_cnt_d     = rout_cnt_q - BANK_ROUT_CW'(do_pop) + push_cnt;

    for (int i = 0; i < BANK_ROUT_N; i++) begin
      logic [BANK_ROUT_W-1:0] rel;
      rout_d[i] = rout_q_q[i];
      rel       = BANK_ROUT_W'(i) - base_ref;
      if (dp2_q.v && (BANK_ROUT_W'(i) == rout_tail_q)) begin
        rout_d[i] = '{master: dp2_q.master, id: dp2_q.id, data: dp2_data_eff};
      end else if (s3_refill_push_v && (4'(rel) < s3_refill_wcnt)) begin
        rout_d[i] = '{master: s3_refill_wmaster[rel],
                      id: s3_refill_wid[rel],
                      data: s3_refill_data};
      end
    end
  end

  // =========================================================================
  // Step 4: Decoupled S0 Credit Arbitration (Pure Registered *_q + Parallel 5-Way)
  // =========================================================================
  function automatic logic in_pipe_q_fn(
    input logic p2_v, input logic [L2_LINE_W-1:0] p2_ln,
    input logic p1_v, input logic [L2_LINE_W-1:0] p1_ln,
    input logic [L2_LINE_W-1:0] ln
  );
    return (p2_v && (p2_ln == ln)) || (p1_v && (p1_ln == ln));
  endfunction

  function automatic logic refill_in_pipe_q_fn(
    input logic p2_v, input l2_op_e p2_k, input logic [L2_MSHR_W-1:0] p2_sl,
    input logic p1_v, input l2_op_e p1_k, input logic [L2_MSHR_W-1:0] p1_sl,
    input logic [L2_MSHR_W-1:0] sl
  );
    return (p2_v && (p2_k == OP_REFILL) && (p2_sl == sl)) ||
           (p1_v && (p1_k == OP_REFILL) && (p1_sl == sl));
  endfunction

  function automatic logic evict_set_haz_q_fn(
    input logic p2_v, input l2_op_e p2_k, input logic [L2_SET_W-1:0] p2_st,
    input logic p1_v, input l2_op_e p1_k, input logic [L2_SET_W-1:0] p1_st,
    input logic [L2_SET_W-1:0] st
  );
    return (p2_v && ((p2_k == OP_REFILL) || (p2_k == OP_CACHE_WR)) && (p2_st == st)) ||
           (p1_v && ((p1_k == OP_REFILL) || (p1_k == OP_CACHE_WR)) && (p1_st == st));
  endfunction

  // Conservative credits from registered *_q only (carry ref_wcnt/ref_need_vqd in s1_q/s2_q, no mshr_q index)
  logic [3:0] tp_mshr_c, tp_pf_c, tp_vqd_c, free_mshr_c, free_vqd_c, inf_pf_c;
  logic [4:0] used_rout_c;
  logic       mshr_ok_ptw, mshr_ok_rd, mshr_ok_pf, vqd_has_1, rout_has_1, pf_inf_ok;

  always_comb begin
    logic [1:0] s1_mshr, s2_mshr, s1_pf, s2_pf, s1_vqd, s2_vqd;
    logic [4:0] s1_rout, s2_rout, rout_base_c, tp_rout_c;
    logic [1:0] fm_lo, fm_hi, ip_lo, ip_hi, fv_lo, fv_hi;
    logic [L2_MSHR_N-1:0] ms_free_v, ms_inf_pf_v;

    s1_mshr = (s1_q.v && ((s1_q.kind == OP_DEMAND_RD) || (s1_q.kind == OP_PTW_RD) ||
                          (s1_q.kind == OP_BYPASS_RD) || (s1_q.kind == OP_PREFETCH))) ? 2'd1 : 2'd0;
    s2_mshr = (s2_q.v && ((s2_q.kind == OP_DEMAND_RD) || (s2_q.kind == OP_PTW_RD) ||
                          (s2_q.kind == OP_BYPASS_RD) || (s2_q.kind == OP_PREFETCH))) ? 2'd1 : 2'd0;
    s1_pf   = (s1_q.v && (s1_q.kind == OP_PREFETCH)) ? 2'd1 : 2'd0;
    s2_pf   = (s2_q.v && (s2_q.kind == OP_PREFETCH)) ? 2'd1 : 2'd0;
    s1_vqd  = (s1_q.v && ((s1_q.kind == OP_CACHE_WR) || (s1_q.kind == OP_BYPASS_WR) ||
                          ((s1_q.kind == OP_REFILL) && s1_q.ref_need_vqd))) ? 2'd1 : 2'd0;
    s2_vqd  = (s2_q.v && ((s2_q.kind == OP_CACHE_WR) || (s2_q.kind == OP_BYPASS_WR) ||
                          ((s2_q.kind == OP_REFILL) && s2_q.ref_need_vqd))) ? 2'd1 : 2'd0;
    s1_rout = (!s1_q.v) ? 5'd0 :
              ((s1_q.kind == OP_DEMAND_RD) || (s1_q.kind == OP_PTW_RD) || (s1_q.kind == OP_BYPASS_RD)) ? 5'd1 :
              (s1_q.kind == OP_REFILL) ? {1'b0, s1_q.ref_wcnt} : 5'd0;
    s2_rout = (!s2_q.v) ? 5'd0 :
              ((s2_q.kind == OP_DEMAND_RD) || (s2_q.kind == OP_PTW_RD) || (s2_q.kind == OP_BYPASS_RD)) ? 5'd1 :
              (s2_q.kind == OP_REFILL) ? {1'b0, s2_q.ref_wcnt} : 5'd0;

    tp_mshr_c = {2'd0, s1_mshr} + {2'd0, s2_mshr};
    tp_pf_c   = {2'd0, s1_pf}   + {2'd0, s2_pf};
    tp_vqd_c  = {2'd0, s1_vqd}  + {2'd0, s2_vqd};

    for (int i = 0; i < L2_MSHR_N; i++) begin
      ms_free_v[i]   = (mshr_q[i].state == MS_FREE);
      ms_inf_pf_v[i] = (mshr_q[i].state != MS_FREE) && mshr_q[i].is_pf &&
                       (mshr_q[i].waiter_cnt == 4'd0) && !mshr_q[i].stale_drop;
    end
    fm_lo       = {1'b0, ms_free_v[0]}   + {1'b0, ms_free_v[1]}   + {1'b0, ms_free_v[2]};
    fm_hi       = {1'b0, ms_free_v[3]}   + {1'b0, ms_free_v[4]}   + {1'b0, ms_free_v[5]};
    free_mshr_c = {2'd0, fm_lo} + {2'd0, fm_hi};

    ip_lo       = {1'b0, ms_inf_pf_v[0]} + {1'b0, ms_inf_pf_v[1]} + {1'b0, ms_inf_pf_v[2]};
    ip_hi       = {1'b0, ms_inf_pf_v[3]} + {1'b0, ms_inf_pf_v[4]} + {1'b0, ms_inf_pf_v[5]};
    inf_pf_c    = {2'd0, ip_lo} + {2'd0, ip_hi};

    fv_lo       = {1'b0, (vqd_q[0].state == VQ_FREE)} + {1'b0, (vqd_q[1].state == VQ_FREE)};
    fv_hi       = {1'b0, (vqd_q[2].state == VQ_FREE)} + {1'b0, (vqd_q[3].state == VQ_FREE)};
    free_vqd_c  = {2'd0, fv_lo} + {2'd0, fv_hi};

    // Balanced 2-level 5-bit adder tree for used_rout_c
    rout_base_c = 5'(rout_cnt_q) + {3'd0, dp_rout_cnt_q};
    tp_rout_c   = s1_rout + s2_rout;
    used_rout_c = rout_base_c + tp_rout_c;

    // Direct threshold comparisons (eliminates subtract->clamp->compare chain)
    mshr_ok_ptw = (free_mshr_c > tp_mshr_c);
    mshr_ok_rd  = (free_mshr_c >= (tp_mshr_c + 4'(1 + L2_PTW_RES)));
    mshr_ok_pf  = (free_mshr_c >= (tp_mshr_c + 4'(1 + L2_PF_RES + L2_PTW_RES)));
    vqd_has_1   = (free_vqd_c  > tp_vqd_c);
    rout_has_1  = (used_rout_c < 5'(BANK_ROUT_N));
    pf_inf_ok   = ((inf_pf_c + tp_pf_c) < 4'(L2_PF_MAX_INF));
  end

  // Pre-registered ring-buffer head entries (zero mux on S0 arbitration!) + one-hot payload mux for wr_q
  wr_ctrl_t   wr_head_ctrl;
  l2_rd_req_t ptw_head_e, rd_head_e;
  l2_pf_req_t pf_head_e;
  assign wr_head_ctrl = wr_front_ctrl_q;
  assign ptw_head_e   = ptw_front_q;
  assign rd_head_e    = rd_front_q;
  assign pf_head_e    = pf_front_q;

  logic [511:0] wr_q_wdata_arr [L2_WRQ_N];
  logic [63:0]  wr_q_strb_arr  [L2_WRQ_N];
  logic [511:0] wr_head_wdata;
  logic [63:0]  wr_head_strb;
  for (genvar i = 0; i < L2_WRQ_N; i++) begin : g_wr_payload_arr
    assign wr_q_wdata_arr[i] = wr_q_q[i].wdata;
    assign wr_q_strb_arr[i]  = wr_q_q[i].strb;
  end
  ttg_onehot_mux #(.N(L2_WRQ_N), .W(512)) u_wr_head_wdata_mux (
    .sel(wr_head_oh_q), .data(wr_q_wdata_arr), .out(wr_head_wdata)
  );
  ttg_onehot_mux #(.N(L2_WRQ_N), .W(64)) u_wr_head_strb_mux (
    .sel(wr_head_oh_q), .data(wr_q_strb_arr), .out(wr_head_strb)
  );

  // Pre-computed per-MSHR pure-FF flags (independent of queue heads)
  logic [L2_MSHR_N-1:0] mshr_active_v, mshr_pure_pf_v, mshr_pf_bingo_v, mshr_in_pipe_v, mshr_can_merge_v;
  always_comb begin
    for (int i = 0; i < L2_MSHR_N; i++) begin
      mshr_active_v[i]    = (mshr_q[i].state != MS_FREE) && !mshr_q[i].stale_drop;
      mshr_pure_pf_v[i]   = mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 4'd0);
      mshr_pf_bingo_v[i]  = mshr_q[i].pf_from_bingo;
      mshr_in_pipe_v[i]   = refill_in_pipe_q_fn(s2_q.v, s2_q.kind, s2_q.mshr_slot,
                                                s1_q.v, s1_q.kind, s1_q.mshr_slot, L2_MSHR_W'(i));
      mshr_can_merge_v[i] = !mshr_q[i].is_bypass &&
                            (mshr_q[i].waiter_cnt < 4'(L2_WAIT_N)) &&
                            !mshr_in_pipe_v[i];
    end
  end

  // Parallel 5-way candidate evaluation (all reading *_q only, one-hot MSHR match!)
  logic                 c_ref_v, c_wr_v, c_ptw_v, c_rd_v, c_pf_v;
  logic [L2_MSHR_N-1:0] c_ref_oh, c_wr_ms_oh, c_ptw_ms_oh, c_rd_ms_oh;
  logic [L2_MSHR_W-1:0] c_ref_slot;
  logic                 c_wr_stale;
  logic                 c_ptw_merge, c_rd_merge;
  logic                 c_pf_drop;

  always_comb begin
    logic [L2_LINE_W-1:0] wln, pln, rln, fln;
    logic [L2_SET_W-1:0]  wset, pset, rset, fset;
    logic                 in_vqd, ms_hit, haz;
    logic [L2_MSHR_N-1:0] ref_ok_v, ms_match;

    // Candidate 1: Refill (direct rout limit comparison, no subtract->clamp->compare)
    for (int i = 0; i < L2_MSHR_N; i++) begin
      logic [4:0] rout_lim_i;
      logic       rout_ok_i;
      rout_lim_i  = 5'(BANK_ROUT_N) - {1'b0, mshr_q[i].waiter_cnt};
      rout_ok_i   = (mshr_q[i].waiter_cnt == 4'd0) || (used_rout_c <= rout_lim_i);
      ref_ok_v[i] = tag_avail && (mshr_q[i].state == MS_WAIT_REFILL) && !mshr_q[i].stale_drop &&
                    !mshr_in_pipe_v[i] && rout_ok_i &&
                    (mshr_q[i].is_bypass ||
                     (!in_pipe_q_fn(s2_q.v, s2_q.addr[L2_PA_W-1:6], s1_q.v, s1_q.addr[L2_PA_W-1:6],
                                    mshr_q[i].addr[L2_PA_W-1:6]) && vqd_has_1));
    end
    c_ref_v    = |ref_ok_v;
    c_ref_oh   = first_set_oh6(ref_ok_v);
    c_ref_slot = oh6_to_mshr(c_ref_oh[L2_MSHR_N-1:1]);

    // Candidate 2: Write (wr_head_ctrl)
    wln    = wr_head_ctrl.addr[L2_PA_W-1:6];
    wset   = l2_set_of(wr_head_ctrl.addr);
    in_vqd = 1'b0;
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[L2_PA_W-1:6] == wln)) in_vqd = 1'b1;
    end
    for (int i = 0; i < L2_MSHR_N; i++) begin
      ms_match[i] = mshr_active_v[i] && (mshr_q[i].addr[L2_PA_W-1:6] == wln);
    end
    ms_hit     = |ms_match;
    c_wr_ms_oh = first_set_oh6(ms_match);
    c_wr_stale = !wr_head_ctrl.is_bypass && |(c_wr_ms_oh & mshr_pure_pf_v);
    c_wr_v     = tag_avail && (wr_cnt_q != 3'd0) &&
                 !in_pipe_q_fn(s2_q.v, s2_q.addr[L2_PA_W-1:6], s1_q.v, s1_q.addr[L2_PA_W-1:6], wln) &&
                 (wr_head_ctrl.is_bypass ||
                  !evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, wset)) &&
                 !in_vqd && vqd_has_1 &&
                 (!ms_hit || c_wr_stale);

    // Candidate 3: PTW Read (ptw_head_e)
    pln  = ptw_head_e.addr[L2_PA_W-1:6];
    pset = l2_set_of(ptw_head_e.addr);
    haz  = in_pipe_q_fn(s2_q.v, s2_q.addr[L2_PA_W-1:6], s1_q.v, s1_q.addr[L2_PA_W-1:6], pln) ||
           evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, pset);
    for (int w = 0; w < L2_WRQ_N; w++) begin
      if (wr_valid_q[w] && (wr_q_q[w].addr[L2_PA_W-1:6] == pln)) haz = 1'b1;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[L2_PA_W-1:6] == pln)) haz = 1'b1;
    end
    for (int i = 0; i < L2_MSHR_N; i++) begin
      ms_match[i] = mshr_active_v[i] && (mshr_q[i].addr[L2_PA_W-1:6] == pln);
    end
    ms_hit      = |ms_match;
    c_ptw_ms_oh = first_set_oh6(ms_match);
    c_ptw_merge = !ptw_head_e.is_bypass && |(c_ptw_ms_oh & mshr_can_merge_v);
    c_ptw_v     = tag_avail && (ptw_cnt_q != 4'd0) && !haz &&
                  (c_ptw_merge || (!ms_hit && mshr_ok_ptw && rout_has_1));

    // Candidate 4: Demand / Bypass Read (rd_head_e)
    rln  = rd_head_e.addr[L2_PA_W-1:6];
    rset = l2_set_of(rd_head_e.addr);
    haz  = in_pipe_q_fn(s2_q.v, s2_q.addr[L2_PA_W-1:6], s1_q.v, s1_q.addr[L2_PA_W-1:6], rln) ||
           evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, rset);
    for (int w = 0; w < L2_WRQ_N; w++) begin
      if (wr_valid_q[w] && (wr_q_q[w].addr[L2_PA_W-1:6] == rln)) haz = 1'b1;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[L2_PA_W-1:6] == rln)) haz = 1'b1;
    end
    for (int i = 0; i < L2_MSHR_N; i++) begin
      ms_match[i] = mshr_active_v[i] && (mshr_q[i].addr[L2_PA_W-1:6] == rln);
    end
    ms_hit     = |ms_match;
    c_rd_ms_oh = first_set_oh6(ms_match);
    c_rd_merge = !rd_head_e.is_bypass && |(c_rd_ms_oh & mshr_can_merge_v);
    c_rd_v     = tag_avail && (rd_cnt_q != 4'd0) && !haz &&
                 (c_rd_merge || (!ms_hit && mshr_ok_rd && rout_has_1));

    // Candidate 5: Prefetch (pf_head_e, only when demand queues are empty)
    fln       = pf_head_e.line;
    fset      = l2_set_of({fln, 6'd0});
    c_pf_drop = in_pipe_q_fn(s2_q.v, s2_q.addr[L2_PA_W-1:6], s1_q.v, s1_q.addr[L2_PA_W-1:6], fln);
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[L2_PA_W-1:6] == fln)) c_pf_drop = 1'b1;
    end
    for (int i = 0; i < L2_MSHR_N; i++) begin
      if ((mshr_q[i].state != MS_FREE) && (mshr_q[i].addr[L2_PA_W-1:6] == fln)) c_pf_drop = 1'b1;
    end
    c_pf_v = tag_avail && (pf_cnt_q != 4'd0) &&
             (ptw_cnt_q == 4'd0) && (rd_cnt_q == 4'd0) && (wr_cnt_q == 3'd0) &&
             (c_pf_drop || (!evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, fset) &&
                            mshr_ok_pf && pf_inf_ok));
  end

  // One-hot Refill payload selection (eliminates c_ref_slot encode -> 6:1 mux roundtrip)
  typedef struct packed {
    logic [L2_PA_W-1:0] addr;
    logic [3:0]         waiter_cnt;
    logic               is_bypass;
  } ref_sel_t;
  localparam int REF_SEL_BITS = $bits(ref_sel_t);
  logic [REF_SEL_BITS-1:0] ref_sel_arr [L2_MSHR_N];
  logic [REF_SEL_BITS-1:0] ref_sel_bits;
  ref_sel_t                c_ref_info;
  for (genvar i = 0; i < L2_MSHR_N; i++) begin : g_ref_sel_arr
    assign ref_sel_arr[i] = {mshr_q[i].addr, mshr_q[i].waiter_cnt, mshr_q[i].is_bypass};
  end
  ttg_onehot_mux #(.N(L2_MSHR_N), .W(REF_SEL_BITS)) u_ref_sel_mux (
    .sel(c_ref_oh), .data(ref_sel_arr), .out(ref_sel_bits)
  );
  assign c_ref_info = ref_sel_t'(ref_sel_bits);

  // Flat 5:1 Priority Mux
  logic win_ref, win_wr, win_ptw, win_rd, win_pf;
  assign win_ref = c_ref_v;
  assign win_wr  = !c_ref_v && c_wr_v;
  assign win_ptw = !c_ref_v && !c_wr_v && c_ptw_v;
  assign win_rd  = !c_ref_v && !c_wr_v && !c_ptw_v && c_rd_v;
  assign win_pf  = !c_ref_v && !c_wr_v && !c_ptw_v && !c_rd_v && c_pf_v;

  tag_pipe_t            s1_d;
  logic                 pop_wr, pop_ptw, pop_rd, pop_pf;
  logic                 s4_trig_v, s4_trig_pf;
  logic [L2_LINE_W-1:0] s4_trig_line;
  logic [11:0]          s4_trig_pch;

  always_comb begin
    s1_d     = s2_stalled ? s1_q : '0;
    tag_re   = 1'b0;
    tag_rset = '0;
    pop_wr   = win_wr;
    pop_ptw  = win_ptw;
    pop_rd   = win_rd;
    pop_pf   = win_pf;

    s4_trig_v    = 1'b0;
    s4_trig_pf   = 1'b0;
    s4_trig_line = '0;
    s4_trig_pch  = 12'd0;

    if (win_ref) begin
      s1_d              = '0;
      s1_d.v            = 1'b1;
      s1_d.kind         = OP_REFILL;
      s1_d.addr         = c_ref_info.addr;
      s1_d.mshr_slot    = c_ref_slot;
      s1_d.ref_wcnt     = c_ref_info.waiter_cnt;
      s1_d.ref_need_vqd = !c_ref_info.is_bypass;
      tag_re            = !c_ref_info.is_bypass;
      tag_rset          = l2_set_of(c_ref_info.addr);
    end else if (win_wr) begin
      s1_d     = '{v: 1'b1, kind: (wr_head_ctrl.is_bypass ? OP_BYPASS_WR : OP_CACHE_WR),
                   master: wr_head_ctrl.master, addr: wr_head_ctrl.addr, total_size: wr_head_ctrl.total_size,
                   id: wr_head_ctrl.id, pc_hash: 12'd0, mshr_slot: '0, ref_wcnt: 4'd0, ref_need_vqd: 1'b0,
                   from_bingo: 1'b0, wdata: wr_head_wdata, strb: wr_head_strb};
      tag_re   = 1'b1;
      tag_rset = l2_set_of(wr_head_ctrl.addr);
    end else if (win_ptw) begin
      if (!c_ptw_merge) begin
        s1_d     = '{v: 1'b1, kind: (ptw_head_e.is_bypass ? OP_BYPASS_RD : OP_PTW_RD),
                     master: ptw_head_e.master, addr: ptw_head_e.addr, total_size: ptw_head_e.total_size,
                     id: ptw_head_e.id, pc_hash: ptw_head_e.pc_hash, mshr_slot: '0, ref_wcnt: 4'd0, ref_need_vqd: 1'b0,
                     from_bingo: 1'b0, wdata: '0, strb: '0};
        tag_re   = 1'b1;
        tag_rset = l2_set_of(ptw_head_e.addr);
      end
    end else if (win_rd) begin
      if (c_rd_merge) begin
        if (|(c_rd_ms_oh & mshr_pure_pf_v) && (rd_head_e.master == 2'(L2_M_DCACHE_R))) begin
          s4_trig_v    = 1'b1;
          s4_trig_pf   = |(c_rd_ms_oh & mshr_pf_bingo_v);
          s4_trig_line = rd_head_e.addr[L2_PA_W-1:6];
          s4_trig_pch  = rd_head_e.pc_hash;
        end
      end else begin
        s1_d     = '{v: 1'b1, kind: (rd_head_e.is_bypass ? OP_BYPASS_RD : OP_DEMAND_RD),
                     master: rd_head_e.master, addr: rd_head_e.addr, total_size: rd_head_e.total_size,
                     id: rd_head_e.id, pc_hash: rd_head_e.pc_hash, mshr_slot: '0, ref_wcnt: 4'd0, ref_need_vqd: 1'b0,
                     from_bingo: 1'b0, wdata: '0, strb: '0};
        tag_re   = 1'b1;
        tag_rset = l2_set_of(rd_head_e.addr);
      end
    end else if (win_pf && !c_pf_drop) begin
      s1_d     = '{v: 1'b1, kind: OP_PREFETCH, master: 2'd0, addr: {pf_head_e.line, 6'd0},
                   total_size: 8'd63, id: 4'd0, pc_hash: 12'd0, mshr_slot: '0, ref_wcnt: 4'd0, ref_need_vqd: 1'b0,
                   from_bingo: pf_head_e.from_bingo, wdata: '0, strb: '0};
      tag_re   = 1'b1;
      tag_rset = l2_set_of({pf_head_e.line, 6'd0});
    end
  end

  // =========================================================================
  // Disjoint Merge of MSHR & VQD Updates (Steps 2, 3, 4 in Parallel!)
  // =========================================================================
  mshr_ctrl_t   mshr_d      [L2_MSHR_N];
  logic [511:0] mshr_data_d [L2_MSHR_N];
  vqd_ctrl_t    vqd_d       [L2_VQD_N];
  logic [511:0] vqd_wdata_d [L2_VQD_N];
  logic [63:0]  vqd_strb_d  [L2_VQD_N];

  always_comb begin
    for (int i = 0; i < L2_MSHR_N; i++) begin
      logic [1:0] bd_n;
      logic       drop_stale;
      bd_n           = 2'd0;
      mshr_d[i]      = mshr_q[i];
      mshr_data_d[i] = mshr_data_q[i];

      // Step 2: Downstream AR / R handshakes (touches state, beats_done, rdata on WAIT_AR / WAIT_R)
      if (dn_ar_hs && (dn_ar_hs_slot == L2_MSHR_W'(i)) && (mshr_q[i].state == MS_WAIT_AR)) begin
        mshr_d[i].state      = MS_WAIT_R;
        mshr_d[i].beats_done = 2'd0;
      end
      if (dn_r_hs && (dn_r_slot == L2_MSHR_W'(i))) begin
        if (mshr_q[i].is_bypass && !mshr_q[i].len) begin
          mshr_data_d[i] = {256'd0, dn_r_data >> {mshr_q[i].addr[4:0], 3'b000}};
        end else if (mshr_q[i].beats_done == 2'd0) begin
          mshr_data_d[i][255:0] = dn_r_data;
        end else begin
          mshr_data_d[i][511:256] = dn_r_data;
        end
        bd_n = mshr_q[i].beats_done + 2'd1;
        mshr_d[i].beats_done = bd_n;
        if (bd_n > {1'b0, mshr_q[i].len}) begin
          mshr_d[i].state = MS_WAIT_REFILL;
        end
      end

      // Step 3: S2 alloc (MS_FREE) / refill free (s2_q.mshr_slot) / independent FF stale_drop cleanup
      drop_stale = mshr_q[i].stale_drop &&
                   (((mshr_q[i].state == MS_WAIT_REFILL) && !mshr_in_pipe_v[i]) ||
                    ((mshr_q[i].state == MS_WAIT_AR) && !(dn_ar_cur_v && (dn_ar_cur_slot == L2_MSHR_W'(i)))));
      if (s3_mshr_alloc_v && (s3_mshr_alloc_idx == L2_MSHR_W'(i))) begin
        mshr_d[i] = s3_mshr_alloc_val;
      end else if ((s3_mshr_free_v && (s3_mshr_free_idx == L2_MSHR_W'(i))) || drop_stale) begin
        mshr_d[i] = '0;
      end

      // Step 4: S0 disjoint field updates (one-hot MSHR match: stale_drop or waiter merge)
      if (win_wr && c_wr_stale && c_wr_ms_oh[i]) begin
        mshr_d[i].stale_drop = 1'b1;
      end else if (win_ptw && c_ptw_merge && c_ptw_ms_oh[i]) begin
        if (mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 4'd0)) mshr_d[i].is_pf = 1'b0;
        mshr_d[i].is_ptw                             = 1'b1;
        mshr_d[i].w_master[mshr_q[i].waiter_cnt[2:0]] = ptw_head_e.master;
        mshr_d[i].w_id[mshr_q[i].waiter_cnt[2:0]]     = ptw_head_e.id;
        mshr_d[i].waiter_cnt                         = mshr_q[i].waiter_cnt + 4'd1;
      end else if (win_rd && c_rd_merge && c_rd_ms_oh[i]) begin
        if (mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 4'd0)) mshr_d[i].is_pf = 1'b0;
        mshr_d[i].w_master[mshr_q[i].waiter_cnt[2:0]] = rd_head_e.master;
        mshr_d[i].w_id[mshr_q[i].waiter_cnt[2:0]]     = rd_head_e.id;
        mshr_d[i].waiter_cnt                         = mshr_q[i].waiter_cnt + 4'd1;
      end
    end

    for (int v = 0; v < L2_VQD_N; v++) begin
      vqd_d[v]       = vqd_q[v];
      vqd_wdata_d[v] = vqd_wdata_q[v];
      vqd_strb_d[v]  = vqd_strb_q[v];

      // Step 2: Downstream W_last / B handshakes
      if (dn_w_last_hs && (dn_w_slot == L2_VQD_W'(v))) begin
        vqd_d[v].state = VQ_WAIT_B;
      end
      if (dn_b_hs && (dn_b_slot == L2_VQD_W'(v))) begin
        vqd_d[v] = '0;
      end

      // Step 3: Eviction DO_WR victim data capture (2 cycles settled) & S2 alloc (VQ_FREE)
      if ((ev_st_q == L2_EV_DO_WR) && (ev_vqd_slot_q == L2_VQD_W'(v))) begin
        vqd_d[v].state = VQ_WAIT_AW;
        vqd_wdata_d[v] = data_rdata[ev_way_q];
      end
      if (s3_vqd_alloc_v && (s3_vqd_alloc_idx == L2_VQD_W'(v))) begin
        vqd_d[v]       = s3_vqd_alloc_val;
        vqd_wdata_d[v] = s3_vqd_alloc_wdata;
        vqd_strb_d[v]  = s3_vqd_alloc_strb;
      end
    end
  end

  assign pf_s3_trig_v    = s3_trig_v;
  assign pf_s3_trig_pf   = s3_trig_pf;
  assign pf_s3_trig_line = s3_trig_line;
  assign pf_s3_trig_pch  = s3_trig_pch;
  assign pf_s4_trig_v    = s4_trig_v;
  assign pf_s4_trig_pf   = s4_trig_pf;
  assign pf_s4_trig_line = s4_trig_line;
  assign pf_s4_trig_pch  = s4_trig_pch;

  // =========================================================================
  // Step 5 & Step 6: Parallel Ring-Buffer Pop + Push & Pre-Registered Fronts
  // =========================================================================
  // Pre-read head+1 via rotated one-hot head pointers (completely independent of pop_*)
  logic [L2_RDQ_N-1:0] ptw_head_oh_p1, rd_head_oh_p1;
  logic [L2_WRQ_N-1:0] wr_head_oh_p1;
  logic [L2_PFQ_N-1:0] pf_head_oh_p1;
  assign ptw_head_oh_p1 = {ptw_head_oh_q[L2_RDQ_N-2:0], ptw_head_oh_q[L2_RDQ_N-1]};
  assign rd_head_oh_p1  = {rd_head_oh_q[L2_RDQ_N-2:0],  rd_head_oh_q[L2_RDQ_N-1]};
  assign wr_head_oh_p1  = {wr_head_oh_q[L2_WRQ_N-2:0],  wr_head_oh_q[L2_WRQ_N-1]};
  assign pf_head_oh_p1  = {pf_head_oh_q[L2_PFQ_N-2:0],  pf_head_oh_q[L2_PFQ_N-1]};

  logic [RD_REQ_BITS-1:0]  ptw_q_bits [L2_RDQ_N];
  logic [RD_REQ_BITS-1:0]  ptw_head_p1_bits;
  logic [RD_REQ_BITS-1:0]  rd_q_bits  [L2_RDQ_N];
  logic [RD_REQ_BITS-1:0]  rd_head_p1_bits;
  logic [WR_CTRL_BITS-1:0] wr_q_ctrl_bits [L2_WRQ_N];
  logic [WR_CTRL_BITS-1:0] wr_head_p1_ctrl_bits;
  logic [PF_REQ_BITS-1:0]  pf_q_bits  [L2_PFQ_N];
  logic [PF_REQ_BITS-1:0]  pf_head_p1_bits;

  for (genvar i = 0; i < L2_RDQ_N; i++) begin : g_rd_ptw_bits
    assign ptw_q_bits[i] = ptw_q_q[i];
    assign rd_q_bits[i]  = rd_q_q[i];
  end
  for (genvar i = 0; i < L2_WRQ_N; i++) begin : g_wr_ctrl_bits
    assign wr_q_ctrl_bits[i] = {wr_q_q[i].master, wr_q_q[i].addr, wr_q_q[i].total_size,
                                wr_q_q[i].id, wr_q_q[i].is_bypass};
  end
  for (genvar i = 0; i < L2_PFQ_N; i++) begin : g_pf_bits
    assign pf_q_bits[i] = pf_q_q[i];
  end

  ttg_onehot_mux #(.N(L2_RDQ_N), .W(RD_REQ_BITS)) u_ptw_head_p1_mux (
    .sel(ptw_head_oh_p1), .data(ptw_q_bits), .out(ptw_head_p1_bits)
  );
  ttg_onehot_mux #(.N(L2_RDQ_N), .W(RD_REQ_BITS)) u_rd_head_p1_mux (
    .sel(rd_head_oh_p1), .data(rd_q_bits), .out(rd_head_p1_bits)
  );
  ttg_onehot_mux #(.N(L2_WRQ_N), .W(WR_CTRL_BITS)) u_wr_head_p1_mux (
    .sel(wr_head_oh_p1), .data(wr_q_ctrl_bits), .out(wr_head_p1_ctrl_bits)
  );
  ttg_onehot_mux #(.N(L2_PFQ_N), .W(PF_REQ_BITS)) u_pf_head_p1_mux (
    .sel(pf_head_oh_p1), .data(pf_q_bits), .out(pf_head_p1_bits)
  );

  l2_rd_req_t ptw_head_p1_e, rd_head_p1_e;
  wr_ctrl_t   wr_head_p1_ctrl;
  l2_pf_req_t pf_head_p1_e;
  assign ptw_head_p1_e   = l2_rd_req_t'(ptw_head_p1_bits);
  assign rd_head_p1_e    = l2_rd_req_t'(rd_head_p1_bits);
  assign wr_head_p1_ctrl = wr_ctrl_t'(wr_head_p1_ctrl_bits);
  assign pf_head_p1_e    = l2_pf_req_t'(pf_head_p1_bits);

  l2_rd_req_t          ptw_d [L2_RDQ_N];
  logic [2:0]          ptw_head_d, ptw_tail_d;
  logic [L2_RDQ_N-1:0] ptw_head_oh_d;
  l2_rd_req_t          ptw_front_d;
  logic [3:0]          ptw_cnt_d;
  l2_rd_req_t          rd_d  [L2_RDQ_N];
  logic [2:0]          rd_head_d, rd_tail_d;
  logic [L2_RDQ_N-1:0] rd_head_oh_d;
  l2_rd_req_t          rd_front_d;
  logic [3:0]          rd_cnt_d;
  l2_wr_req_t          wr_d  [L2_WRQ_N];
  logic [1:0]          wr_head_d, wr_tail_d;
  logic [L2_WRQ_N-1:0] wr_head_oh_d;
  wr_ctrl_t            wr_front_ctrl_d;
  logic [2:0]          wr_cnt_d;
  logic [L2_WRQ_N-1:0] wr_valid_d;
  l2_pf_req_t          pf_d  [L2_PFQ_N];
  logic [2:0]          pf_head_d, pf_tail_d;
  logic [L2_PFQ_N-1:0] pf_head_oh_d;
  l2_pf_req_t          pf_front_d;
  logic [3:0]          pf_cnt_d;
  logic [L2_PFQ_N-1:0] pf_valid_d;

  logic [1:0]          dp_rout_cnt_d;
  assign dp_rout_cnt_d = dp_rout_cnt_q + {1'b0, dp0_d.v} - {1'b0, dp2_q.v};

  always_comb begin
    // ---- wr_q parallel compacting push + pop-decoupled update (L2_WRQ_N=4, L2_NW=2) ----
    l2_wr_req_t wr_compact [L2_NW];
    logic [1:0] wr_p_tot, wr_push_n_nopop, wr_push_n_pop;
    logic [2:0] wr_space_nopop, wr_space_pop;
    logic       wr_first_push_v;
    wr_ctrl_t   wr_first_ctrl, wr_front_nopop, wr_front_pop;

    wr_compact[0]   = wr_push_v[0] ? wr_push_req[0] : wr_push_req[1];
    wr_compact[1]   = wr_push_req[1];
    wr_p_tot        = {1'b0, wr_push_v[0]} + {1'b0, wr_push_v[1]};
    wr_first_push_v = |wr_push_v;
    wr_first_ctrl   = '{master: wr_compact[0].master, addr: wr_compact[0].addr,
                        total_size: wr_compact[0].total_size, id: wr_compact[0].id,
                        is_bypass: wr_compact[0].is_bypass};

    wr_space_nopop  = 3'(L2_WRQ_N) - wr_cnt_q;
    wr_space_pop    = 3'(L2_WRQ_N + 1) - wr_cnt_q;
    wr_push_n_nopop = ({1'b0, wr_p_tot} <= wr_space_nopop) ? wr_p_tot : wr_space_nopop[1:0];
    wr_push_n_pop   = ({1'b0, wr_p_tot} <= wr_space_pop)   ? wr_p_tot : wr_space_pop[1:0];

    wr_head_d       = pop_wr ? (wr_head_q + 2'd1) : wr_head_q;
    wr_head_oh_d    = pop_wr ? wr_head_oh_p1 : wr_head_oh_q;
    wr_tail_d       = pop_wr ? (wr_tail_q + wr_push_n_pop) : (wr_tail_q + wr_push_n_nopop);
    wr_cnt_d        = pop_wr ? ((wr_cnt_q - 3'd1) + {1'b0, wr_push_n_pop})
                             : (wr_cnt_q + {1'b0, wr_push_n_nopop});

    wr_front_nopop  = (wr_cnt_q == 3'd0) ? (wr_first_push_v ? wr_first_ctrl : wr_front_ctrl_q) : wr_front_ctrl_q;
    wr_front_pop    = (wr_cnt_q == 3'd1) ? (wr_first_push_v ? wr_first_ctrl : wr_front_ctrl_q) : wr_head_p1_ctrl;
    wr_front_ctrl_d = pop_wr ? wr_front_pop : wr_front_nopop;

    for (int i = 0; i < L2_WRQ_N; i++) begin
      logic [1:0] off_i;
      logic       we_nopop, we_pop, we_i;
      l2_wr_req_t cand_i;
      off_i         = 2'(i) - wr_tail_q;
      cand_i        = off_i[0] ? wr_compact[1] : wr_compact[0];
      we_nopop      = !off_i[1] && (off_i < wr_push_n_nopop);
      we_pop        = !off_i[1] && (off_i < wr_push_n_pop);
      we_i          = pop_wr ? we_pop : we_nopop;
      wr_d[i]       = we_i ? cand_i : wr_q_q[i];
      // Push overrides pop clear when full queue pops and pushes on the same wrapped slot
      wr_valid_d[i] = we_i ? 1'b1 : ((pop_wr && wr_head_oh_q[i]) ? 1'b0 : wr_valid_q[i]);
    end

    // ---- ptw_q pop-decoupled update (L2_RDQ_N=8, 1 push port) ----
    begin
      logic       ptw_do_push_nopop, ptw_do_push_pop, ptw_do_push;
      l2_rd_req_t ptw_front_nopop, ptw_front_pop;
      ptw_do_push_nopop = ptw_push_v && !ptw_cnt_q[3];
      ptw_do_push_pop   = ptw_push_v;
      ptw_do_push       = pop_ptw ? ptw_do_push_pop : ptw_do_push_nopop;

      ptw_head_d    = pop_ptw ? (ptw_head_q + 3'd1) : ptw_head_q;
      ptw_head_oh_d = pop_ptw ? ptw_head_oh_p1 : ptw_head_oh_q;
      ptw_tail_d    = ptw_do_push ? (ptw_tail_q + 3'd1) : ptw_tail_q;
      ptw_cnt_d     = pop_ptw ? (ptw_do_push_pop   ? ptw_cnt_q : (ptw_cnt_q - 4'd1))
                              : (ptw_do_push_nopop ? (ptw_cnt_q + 4'd1) : ptw_cnt_q);

      ptw_front_nopop = (ptw_cnt_q == 4'd0) ? (ptw_push_v ? ptw_push_req : ptw_front_q) : ptw_front_q;
      ptw_front_pop   = (ptw_cnt_q == 4'd1) ? (ptw_push_v ? ptw_push_req : ptw_front_q) : ptw_head_p1_e;
      ptw_front_d     = pop_ptw ? ptw_front_pop : ptw_front_nopop;

      for (int i = 0; i < L2_RDQ_N; i++) begin
        ptw_d[i] = (ptw_do_push && (3'(i) == ptw_tail_q)) ? ptw_push_req : ptw_q_q[i];
      end
    end

    // ---- rd_q pop_rd=0/1 parallel precompute + zero-adder candidate cascade (P0-9) ----
    // Pre-computes count/tail/front/slot-enable candidates for pop_rd=0 and pop_rd=1 in parallel with S0
    // arbitration (sharing per-slot wdata muxes) so late pop_rd drives only a single final 2:1 mux.
    begin
      logic [3:0] rd_cnt_b0, rd_cnt_b1, rd_space0, rd_space1;
      logic [3:0] rd_cnt_c0 [5], rd_cnt_c1 [5];
      logic [2:0] rd_tail_c0 [5], rd_tail_c1 [5];
      logic [1:0] rd_p01;
      logic       rd_any01, rd_first_v;
      logic [3:0] cnt0_p2_0, cnt0_p2_1, cnt0_p2_2, cnt0_v3_0, cnt0_v3_1, rd_cnt_d0;
      logic [3:0] cnt1_p2_0, cnt1_p2_1, cnt1_p2_2, cnt1_v3_0, cnt1_v3_1, rd_cnt_d1;
      logic [2:0] tail0_p2_0, tail0_p2_1, tail0_p2_2, tail0_v3_0, tail0_v3_1, rd_tail_d0;
      logic [2:0] tail1_p2_0, tail1_p2_1, tail1_p2_2, tail1_v3_0, tail1_v3_1, rd_tail_d1;
      l2_rd_req_t rd_c01 [2];
      l2_rd_req_t rd_first_012, rd_first_req, rd_front_d0, rd_front_d1;

      rd_head_d    = pop_rd ? (rd_head_q + 3'd1) : rd_head_q;
      rd_head_oh_d = pop_rd ? rd_head_oh_p1 : rd_head_oh_q;

      // Pure-FF count/tail candidates for pop_rd=0 and pop_rd=1 (zero dependency on pop_rd or rd_push_v)
      rd_cnt_b0 = rd_cnt_q;
      rd_cnt_b1 = rd_cnt_q - 4'd1;
      rd_space0 = 4'(L2_RDQ_N) - rd_cnt_q;
      rd_space1 = 4'(L2_RDQ_N + 1) - rd_cnt_q;
      for (int d = 0; d <= 4; d++) begin
        logic [2:0] eff_d0, eff_d1;
        eff_d0        = (4'(d) <= rd_space0) ? 3'(d) : rd_space0[2:0];
        eff_d1        = (4'(d) <= rd_space1) ? 3'(d) : rd_space1[2:0];
        rd_cnt_c0[d]  = rd_cnt_b0 + {1'b0, eff_d0};
        rd_tail_c0[d] = rd_tail_q + eff_d0;
        rd_cnt_c1[d]  = rd_cnt_b1 + {1'b0, eff_d1};
        rd_tail_c1[d] = rd_tail_q + eff_d1;
      end

      // Early ports 0..1 (rd_push_v[1:0])
      rd_p01    = {1'b0, rd_push_v[0]} + {1'b0, rd_push_v[1]}; // 0, 1, 2
      rd_any01  = rd_push_v[0] || rd_push_v[1];
      rd_c01[0] = rd_push_v[0] ? rd_push_req[0] : rd_push_req[1];
      rd_c01[1] = rd_push_req[1];

      // Parallel count/tail selection for pop_rd=0 and pop_rd=1
      cnt0_p2_0  = (rd_p01 == 2'd0) ? rd_cnt_c0[0]  : (rd_p01 == 2'd1) ? rd_cnt_c0[1]  : rd_cnt_c0[2];
      cnt0_p2_1  = (rd_p01 == 2'd0) ? rd_cnt_c0[1]  : (rd_p01 == 2'd1) ? rd_cnt_c0[2]  : rd_cnt_c0[3];
      cnt0_p2_2  = (rd_p01 == 2'd0) ? rd_cnt_c0[2]  : (rd_p01 == 2'd1) ? rd_cnt_c0[3]  : rd_cnt_c0[4];
      tail0_p2_0 = (rd_p01 == 2'd0) ? rd_tail_c0[0] : (rd_p01 == 2'd1) ? rd_tail_c0[1] : rd_tail_c0[2];
      tail0_p2_1 = (rd_p01 == 2'd0) ? rd_tail_c0[1] : (rd_p01 == 2'd1) ? rd_tail_c0[2] : rd_tail_c0[3];
      tail0_p2_2 = (rd_p01 == 2'd0) ? rd_tail_c0[2] : (rd_p01 == 2'd1) ? rd_tail_c0[3] : rd_tail_c0[4];
      cnt0_v3_0  = rd_push_v[2] ? cnt0_p2_1  : cnt0_p2_0;
      cnt0_v3_1  = rd_push_v[2] ? cnt0_p2_2  : cnt0_p2_1;
      rd_cnt_d0  = rd_push_v[3] ? cnt0_v3_1  : cnt0_v3_0;
      tail0_v3_0 = rd_push_v[2] ? tail0_p2_1 : tail0_p2_0;
      tail0_v3_1 = rd_push_v[2] ? tail0_p2_2 : tail0_p2_1;
      rd_tail_d0 = rd_push_v[3] ? tail0_v3_1 : tail0_v3_0;

      cnt1_p2_0  = (rd_p01 == 2'd0) ? rd_cnt_c1[0]  : (rd_p01 == 2'd1) ? rd_cnt_c1[1]  : rd_cnt_c1[2];
      cnt1_p2_1  = (rd_p01 == 2'd0) ? rd_cnt_c1[1]  : (rd_p01 == 2'd1) ? rd_cnt_c1[2]  : rd_cnt_c1[3];
      cnt1_p2_2  = (rd_p01 == 2'd0) ? rd_cnt_c1[2]  : (rd_p01 == 2'd1) ? rd_cnt_c1[3]  : rd_cnt_c1[4];
      tail1_p2_0 = (rd_p01 == 2'd0) ? rd_tail_c1[0] : (rd_p01 == 2'd1) ? rd_tail_c1[1] : rd_tail_c1[2];
      tail1_p2_1 = (rd_p01 == 2'd0) ? rd_tail_c1[1] : (rd_p01 == 2'd1) ? rd_tail_c1[2] : rd_tail_c1[3];
      tail1_p2_2 = (rd_p01 == 2'd0) ? rd_tail_c1[2] : (rd_p01 == 2'd1) ? rd_tail_c1[3] : rd_tail_c1[4];
      cnt1_v3_0  = rd_push_v[2] ? cnt1_p2_1  : cnt1_p2_0;
      cnt1_v3_1  = rd_push_v[2] ? cnt1_p2_2  : cnt1_p2_1;
      rd_cnt_d1  = rd_push_v[3] ? cnt1_v3_1  : cnt1_v3_0;
      tail1_v3_0 = rd_push_v[2] ? tail1_p2_1 : tail1_p2_0;
      tail1_v3_1 = rd_push_v[2] ? tail1_p2_2 : tail1_p2_1;
      rd_tail_d1 = rd_push_v[3] ? tail1_v3_1 : tail1_v3_0;

      // Single final 2:1 mux on pop_rd
      rd_cnt_d  = pop_rd ? rd_cnt_d1  : rd_cnt_d0;
      rd_tail_d = pop_rd ? rd_tail_d1 : rd_tail_d0;

      // Front register: pop_rd-independent first-push pick -> final 2:1 mux on pop_rd
      rd_first_012 = rd_any01 ? rd_c01[0] : rd_push_req[2];
      rd_first_req = (rd_any01 || rd_push_v[2]) ? rd_first_012 : rd_push_req[3];
      rd_first_v   = rd_any01 || rd_push_v[2] || rd_push_v[3];
      rd_front_d0  = ((rd_cnt_q == 4'd0) && rd_first_v) ? rd_first_req : rd_front_q;
      rd_front_d1  = (rd_cnt_q == 4'd1) ? (rd_first_v ? rd_first_req : rd_front_q) : rd_head_p1_e;
      rd_front_d   = pop_rd ? rd_front_d1 : rd_front_d0;

      // Per-slot write: shared wdata_i/want_any_i (off pop_rd) + 1-bit pop_rd mux on write-enable
      for (int i = 0; i < L2_RDQ_N; i++) begin
        logic [2:0] off_i;
        logic       want01_i, want2_i, want3_i, want_any_i;
        logic       we0_i, we1_i, we_i;
        l2_rd_req_t wdata_012_i, wdata_i;
        off_i       = 3'(i) - rd_tail_q;
        want01_i    = !off_i[2] && (off_i < {1'b0, rd_p01});
        want2_i     = !off_i[2] && rd_push_v[2] && (off_i == {1'b0, rd_p01});
        want3_i     = !off_i[2] && rd_push_v[3] &&
                      (rd_push_v[2] ? (off_i == ({1'b0, rd_p01} + 3'd1)) : (off_i == {1'b0, rd_p01}));
        want_any_i  = want01_i || want2_i || want3_i;
        wdata_012_i = want2_i ? rd_push_req[2] : (off_i[0] ? rd_c01[1] : rd_c01[0]);
        wdata_i     = want3_i ? rd_push_req[3] : wdata_012_i;

        we0_i       = want_any_i && ({1'b0, off_i} < rd_space0);
        we1_i       = want_any_i && ({1'b0, off_i} < rd_space1);
        we_i        = pop_rd ? we1_i : we0_i;
        rd_d[i]     = we_i ? wdata_i : rd_q_q[i];
      end
    end

    // ---- pf_q ring buffer (pf_dup checks registered pf_valid_q / pf_q_q) ----
    begin
      logic       pf_dup, pf_do_push;
      l2_pf_req_t pf_front_nopop, pf_front_pop;
      pf_dup = 1'b0;
      for (int i = 0; i < L2_PFQ_N; i++) begin
        if (pf_valid_q[i] && (pf_q_q[i].line == pf_push_req.line)) pf_dup = 1'b1;
      end
      pf_do_push    = pf_push_v && pf_q_has_room && !pf_dup;
      pf_head_d     = pop_pf ? (pf_head_q + 3'd1) : pf_head_q;
      pf_head_oh_d  = pop_pf ? pf_head_oh_p1 : pf_head_oh_q;
      pf_tail_d     = pf_do_push ? (pf_tail_q + 3'd1) : pf_tail_q;
      pf_cnt_d      = pop_pf ? (pf_do_push ? pf_cnt_q : (pf_cnt_q - 4'd1))
                             : (pf_do_push ? (pf_cnt_q + 4'd1) : pf_cnt_q);

      pf_front_nopop = (pf_cnt_q == 4'd0) ? (pf_do_push ? pf_push_req : pf_front_q) : pf_front_q;
      pf_front_pop   = (pf_cnt_q == 4'd1) ? (pf_do_push ? pf_push_req : pf_front_q) : pf_head_p1_e;
      pf_front_d     = pop_pf ? pf_front_pop : pf_front_nopop;

      for (int i = 0; i < L2_PFQ_N; i++) begin
        logic we_pf_i;
        we_pf_i       = pf_do_push && (3'(i) == pf_tail_q);
        pf_d[i]       = we_pf_i ? pf_push_req : pf_q_q[i];
        pf_valid_d[i] = we_pf_i ? 1'b1 : ((pop_pf && pf_head_oh_q[i]) ? 1'b0 : pf_valid_q[i]);
      end
    end
  end

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ptw_head_q      <= 3'd0;
      ptw_head_oh_q   <= {{(L2_RDQ_N-1){1'b0}}, 1'b1};
      ptw_front_q     <= '0;
      ptw_tail_q      <= 3'd0;
      ptw_cnt_q       <= 4'd0;
      rd_head_q       <= 3'd0;
      rd_head_oh_q    <= {{(L2_RDQ_N-1){1'b0}}, 1'b1};
      rd_front_q      <= '0;
      rd_tail_q       <= 3'd0;
      rd_cnt_q        <= 4'd0;
      wr_head_q       <= 2'd0;
      wr_head_oh_q    <= {{(L2_WRQ_N-1){1'b0}}, 1'b1};
      wr_front_ctrl_q <= '0;
      wr_tail_q       <= 2'd0;
      wr_cnt_q        <= 3'd0;
      wr_valid_q      <= '0;
      pf_head_q       <= 3'd0;
      pf_head_oh_q    <= {{(L2_PFQ_N-1){1'b0}}, 1'b1};
      pf_front_q      <= '0;
      pf_tail_q       <= 3'd0;
      pf_cnt_q        <= 4'd0;
      pf_valid_q      <= '0;
      rout_head_q     <= '0;
      rout_head_oh_q  <= {{(BANK_ROUT_N-1){1'b0}}, 1'b1};
      rout_tail_q     <= '0;
      rout_cnt_q      <= '0;
      s1_q            <= '0;
      s2_q            <= '0;
      s1_hold_v_q     <= 1'b0;
      tag_wr_v_q      <= 1'b0;
      s2_tag_fwd_q    <= 1'b0;
      dp0_q           <= '0;
      dp1_q           <= '0;
      dp2_q.v         <= 1'b0;
      dp_rout_cnt_q   <= 2'd0;
      data_rd_hold_q  <= 1'b0;
      ev_st_q         <= L2_EV_IDLE;
      ev_way_oh_q     <= {{(L2_WAYS-1){1'b0}}, 1'b1};
      for (int i = 0; i < L2_MSHR_N; i++) mshr_q[i] <= '0;
      for (int i = 0; i < L2_VQD_N;  i++) vqd_q[i]  <= '0;
    end else begin
      ptw_head_q      <= ptw_head_d;
      ptw_head_oh_q   <= ptw_head_oh_d;
      ptw_front_q     <= ptw_front_d;
      ptw_tail_q      <= ptw_tail_d;
      ptw_cnt_q       <= ptw_cnt_d;
      rd_head_q       <= rd_head_d;
      rd_head_oh_q    <= rd_head_oh_d;
      rd_front_q      <= rd_front_d;
      rd_tail_q       <= rd_tail_d;
      rd_cnt_q        <= rd_cnt_d;
      wr_head_q       <= wr_head_d;
      wr_head_oh_q    <= wr_head_oh_d;
      wr_front_ctrl_q <= wr_front_ctrl_d;
      wr_tail_q       <= wr_tail_d;
      wr_cnt_q        <= wr_cnt_d;
      wr_valid_q      <= wr_valid_d;
      pf_head_q       <= pf_head_d;
      pf_head_oh_q    <= pf_head_oh_d;
      pf_front_q      <= pf_front_d;
      pf_tail_q       <= pf_tail_d;
      pf_cnt_q        <= pf_cnt_d;
      pf_valid_q      <= pf_valid_d;
      rout_head_q     <= rout_head_d;
      rout_head_oh_q  <= rout_head_oh_d;
      rout_tail_q     <= rout_tail_d;
      rout_cnt_q      <= rout_cnt_d;
      s1_q            <= s1_d;
      s2_q            <= s2_d;
      s1_hold_v_q     <= s1_hold_v_d;
      tag_wr_v_q      <= s2_tag_wr_en;
      s2_tag_fwd_q    <= s2_tag_wr_en && (s1_set == s2_set);
      dp0_q           <= dp0_d;
      dp1_q           <= dp1_d;
      dp2_q.v         <= dp2_d.v;
      dp_rout_cnt_q   <= dp_rout_cnt_d;
      data_rd_hold_q  <= data_rd_hold_d;
      ev_st_q         <= ev_st_d;
      ev_way_oh_q     <= ev_way_oh_d;
      for (int i = 0; i < L2_MSHR_N; i++) mshr_q[i] <= mshr_d[i];
      for (int i = 0; i < L2_VQD_N;  i++) vqd_q[i]  <= vqd_d[i];
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    dp_rout_cnt_q == ({1'b0, dp0_q.v} + {1'b0, dp1_q.v} + {1'b0, dp2_q.v}));
  assert property (@(posedge clk) disable iff (!rst_n)
    (s1_q.v && (s1_q.kind == OP_REFILL)) |->
      ((s1_q.ref_wcnt == mshr_q[s1_q.mshr_slot].waiter_cnt) &&
       (s1_q.ref_need_vqd == (!mshr_q[s1_q.mshr_slot].stale_drop && !mshr_q[s1_q.mshr_slot].is_bypass))));
  assert property (@(posedge clk) disable iff (!rst_n)
    (s2_q.v && (s2_q.kind == OP_REFILL)) |->
      ((s2_q.ref_wcnt == mshr_q[s2_q.mshr_slot].waiter_cnt) &&
       (s2_q.ref_need_vqd == (!mshr_q[s2_q.mshr_slot].stale_drop && !mshr_q[s2_q.mshr_slot].is_bypass))));
  assert property (@(posedge clk) disable iff (!rst_n) 3'($countones(wr_valid_q)) == wr_cnt_q);
  assert property (@(posedge clk) disable iff (!rst_n) 4'($countones(pf_valid_q)) == pf_cnt_q);
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot(rd_head_oh_q) && (rd_head_oh_q == (L2_RDQ_N'(1) << rd_head_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot(ptw_head_oh_q) && (ptw_head_oh_q == (L2_RDQ_N'(1) << ptw_head_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot(wr_head_oh_q) && (wr_head_oh_q == (L2_WRQ_N'(1) << wr_head_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot(pf_head_oh_q) && (pf_head_oh_q == (L2_PFQ_N'(1) << pf_head_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot(rout_head_oh_q) && (rout_head_oh_q == (BANK_ROUT_N'(1) << rout_head_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    rout_cnt_q <= BANK_ROUT_CW'(BANK_ROUT_N));
  assert property (@(posedge clk) disable iff (!rst_n)
    (rd_cnt_q != 4'd0) |-> (rd_front_q == rd_q_q[rd_head_q]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (ptw_cnt_q != 4'd0) |-> (ptw_front_q == ptw_q_q[ptw_head_q]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (wr_cnt_q != 3'd0) |-> (wr_front_ctrl_q == '{master: wr_q_q[wr_head_q].master,
                                                 addr: wr_q_q[wr_head_q].addr,
                                                 total_size: wr_q_q[wr_head_q].total_size,
                                                 id: wr_q_q[wr_head_q].id,
                                                 is_bypass: wr_q_q[wr_head_q].is_bypass}));
  assert property (@(posedge clk) disable iff (!rst_n)
    (pf_cnt_q != 4'd0) |-> (pf_front_q == pf_q_q[pf_head_q]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (ev_st_q != L2_EV_IDLE) |-> ($onehot(ev_way_oh_q) && (ev_way_oh_q == (L2_WAYS'(1) << ev_way_q))));
  assert property (@(posedge clk) disable iff (!rst_n)
    s2_tag_fwd_q == (tag_wr_v_q && (s2_set == tag_wr_set_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    s2_q.v |-> $onehot0(s2_hit_vec));
`endif

  always_ff @(posedge clk) begin
    if (dp2_d.v) begin
      dp2_q.master    <= dp2_d.master;
      dp2_q.id        <= dp2_d.id;
      dp2_q.is_bypass <= dp2_d.is_bypass;
      dp2_q.addr_off  <= dp2_d.addr_off;
      dp2_q.data      <= dp2_d.data;
    end
    s2_meta_q      <= s2_meta_d;
    s1_hold_meta_q <= s1_hold_meta_d;
    tag_wr_set_q   <= s2_tag_wr_set;
    tag_wr_data_q  <= s2_tag_wr_data;
    ev_set_q       <= ev_set_d;
    ev_way_q       <= ev_way_d;
    ev_vqd_slot_q  <= ev_vqd_slot_d;
    ev_wdata_q     <= ev_wdata_d;
    for (int i = 0; i < L2_RDQ_N;  i++) ptw_q_q[i]     <= ptw_d[i];
    for (int i = 0; i < L2_RDQ_N;  i++) rd_q_q[i]      <= rd_d[i];
    for (int i = 0; i < L2_WRQ_N;  i++) wr_q_q[i]      <= wr_d[i];
    for (int i = 0; i < L2_PFQ_N;  i++) pf_q_q[i]      <= pf_d[i];
    for (int i = 0; i < BANK_ROUT_N; i++) rout_q_q[i] <= rout_d[i];
    for (int i = 0; i < L2_MSHR_N; i++) mshr_data_q[i] <= mshr_data_d[i];
    for (int i = 0; i < L2_VQD_N;  i++) begin
      vqd_wdata_q[i] <= vqd_wdata_d[i];
      vqd_strb_q[i]  <= vqd_strb_d[i];
    end
  end

endmodule
`default_nettype wire
