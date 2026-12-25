`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L3.cpp (AXI_L3::Slice)
// One independent 4 MiB TRUE 6T 1RW Shared L3 slice (4096 sets x 16 ways x 64 B, NINE, SRRIP, Wave 2):
// - Tag+Meta SRAM: ttg_sram_1rw(4096, 272, INIT_SWEEP=1) with 1-entry registered tag_wr_q write buffer,
//   2-cycle multi-cycle read (tag_rd_hold_q holds en==0 on t+1), and HotTagSkip (skip write on rrpv==0&&pf==0).
// - Data SRAMs: 16 x ttg_sram_1rw(4096, 512, MASK_W=1, INIT_SWEEP=0) with 2-cycle multi-cycle read,
//   4-quadrant 4:1 local readback pipe (dp0..dp2 -> dp3_qdata_q[0..3] -> dp4_q, data_lat=5), 2-cycle ev_cap,
//   Clean-Invalidate / Dirty 4-cycle RMW on BYPASS_WR hit, and >=64-cycle idle hysteresis .LS light sleep.
// - Decoupled S0 arbitration reading registered *_q only + evict_set_haz_q + parallel 4-way priority mux.
// - 16-entry ring-buffer r_out_q + 1-entry full-throughput output reg-slice rout_reg_q.
module l3_slice
  import l3_pkg::*;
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
  input  logic [L3_SLICE_W-1:0]    slice_id_i,
  // Step 1: Egress drain to l3_cache up_r_q
  input  logic                  egress_pop,
  output logic                  rout_valid,
  output l3_up_r_t              rout_head,
  // Step 2: Downstream DDR handshakes & registered active AR / W / B
  input  logic                  dn_ar_hs,
  input  logic [L3_MSHR_W-1:0]  dn_ar_hs_slot,
  input  logic                  dn_ar_cur_v,
  input  logic [L3_MSHR_W-1:0]  dn_ar_cur_slot,
  input  logic                  dn_r_hs,
  input  logic [L3_MSHR_W-1:0]  dn_r_slot,
  input  logic [255:0]          dn_r_data,
  input  logic                  dn_w_last_hs,
  input  logic [L3_VQD_W-1:0]   dn_w_slot,
  input  logic                  dn_w_beat,
  input  logic                  dn_b_hs,
  input  logic [L3_VQD_W-1:0]   dn_b_slot,
  // Pre-selected downstream AR / AW candidates & active W / B views (registered *_q state)
  output logic                  ar_cand_v,
  output logic                  ar_cand_is_dem,
  output logic [L3_MSHR_W-1:0]  ar_cand_slot,
  output logic [L3_PA_W-1:0]    ar_cand_addr,
  output logic                  ar_cand_len,
  output logic                  ar_cand_byp,
  output logic                  aw_cand_v,
  output logic [L3_VQD_W-1:0]   aw_cand_slot,
  output logic [L3_PA_W-1:0]    aw_cand_addr,
  output logic                  aw_cand_len,
  output logic                  aw_cand_byp,
  output logic                  dn_b_is_byp,
  output logic [5:0]            dn_b_up_id,
  output logic [255:0]          dn_w_data,
  output logic [31:0]           dn_w_strb,
  // Stream Prefetcher train events (S3 and S4 kept separate so l3_cache prioritizes all S3 > S4)
  output logic                  pf_s3_trig_v,
  output logic [L3_LINE_W-1:0]  pf_s3_trig_line,
  output logic                  pf_s3_trig_miss,
  output logic                  pf_s4_trig_v,
  output logic [L3_LINE_W-1:0]  pf_s4_trig_line,
  // Step 5: Upstream ingress pushes (registered occupancy exported)
  output logic [3:0]            wr_q_cnt_p,
  output logic [3:0]            rd_q_cnt_p,
  output logic                  pf_q_has_room,
  input  logic                  wr_push_v,
  input  l3_wr_req_t            wr_push_req,
  input  logic                  rd_push_v,
  input  l3_rd_req_t            rd_push_req,
  input  logic                  pf_push_v,
  input  logic [L3_LINE_W-1:0]  pf_push_line
);

  // =========================================================================
  // Types & State Registers
  // =========================================================================
  typedef struct packed {
    logic                 v;
    l3_op_e               kind;
    logic [L3_PA_W-1:0]   addr;
    logic [5:0]           up_id;
    logic                 len;
    logic [L3_MSHR_W-1:0] mshr_slot;
    logic [2:0]           ref_wcnt;
    logic                 ref_need_vqd;
    logic [63:0]          strb;
    logic [511:0]         wdata;
  } tag_pipe_t;

  typedef struct packed {
    logic                v;
    logic [5:0]          up_id;
    logic                len;
    logic                is_byp_hi;
    logic [L3_WAY_W-1:0] way;
  } dp_meta_t;

  typedef struct packed {
    logic       v;
    logic [5:0] up_id;
    logic       len;
    logic       is_byp_hi;
    logic [1:0] quad_sel;
  } dp3_meta_t;

  typedef struct packed {
    logic         v;
    logic [5:0]   up_id;
    logic         len;
    logic [511:0] data;
  } dp_data_t;

  typedef struct packed {
    l3_mshr_st_e        state;
    logic [L3_PA_W-1:0] addr;
    logic               len;
    logic               is_pf;
    logic               is_bypass;
    logic               stale_drop;
    logic [1:0]         beats_done;
    logic [2:0]         waiter_cnt;
    logic [L3_WAIT_N-1:0][5:0] w_id;
    logic [L3_WAIT_N-1:0]      w_len;
  } mshr_ctrl_t;

  typedef struct packed {
    l3_vqd_st_e         state;
    logic [L3_PA_W-1:0] addr;
    logic               len;
    logic [5:0]         up_id;
    logic               is_bypass;
  } vqd_ctrl_t;

  // Queues (zero-shift ring buffers for rd_q, wr_q, pf_q, and rout_q)
  l3_rd_req_t           rd_q_q   [L3_RDQ_N];
  logic [2:0]           rd_head_q, rd_tail_q;
  logic [3:0]           rd_cnt_q;
  l3_wr_req_t           wr_q_q   [L3_WRQ_N];
  logic [2:0]           wr_head_q, wr_tail_q;
  logic [L3_WRQ_N-1:0]  wr_v_q;
  logic [3:0]           wr_cnt_q;
  logic [L3_LINE_W-1:0] pf_q_q   [L3_PFQ_N];
  logic [2:0]           pf_head_q, pf_tail_q;
  logic [L3_PFQ_N-1:0]  pf_v_q;
  logic [3:0]           pf_cnt_q;

  l3_up_r_t             rout_q_q [L3_ROUT_N];
  logic [3:0]           rout_head_q, rout_tail_q;
  logic [4:0]           rout_cnt_q;
  logic                 rout_reg_v_q;
  l3_up_r_t             rout_reg_q;
  logic [4:0]           dp_rout_cnt_q, dp_rout_cnt_d;

  // 3-stage Tag pipeline + 1-entry tag_wr_q + 2-cycle Tag read-hold
  tag_pipe_t                s1_q, s2_q, s3_q;
  logic                     s1_cap_v_q, s2_cap_v_q;
  logic [L3_SET_META_W-1:0] s1_cap_meta_q, s2_cap_meta_q, s3_meta_q;

  logic                     tag_wr_v_q, tag_rd_hold_q;
  logic [L3_SET_W-1:0]      tag_wr_set_q;
  logic [L3_SET_META_W-1:0] tag_wr_data_q;

  // 5-stage 4-quadrant Data return pipe (dreq_q -> dp1_q -> dp2_q -> dp3_meta_q/dp3_qdata_q[0..3] -> dp4_q)
  dp_meta_t                 dp0_q, dp1_q, dp2_q;
  dp3_meta_t                dp3_meta_q;
  logic [511:0]             dp3_qdata_q [4];
  dp_data_t                 dp4_q;
  logic                     data_rd_hold_q;
  l3_ev_st_e                ev_st_q;
  logic [L3_SET_W-1:0]      ev_set_q;
  logic [L3_WAY_W-1:0]      ev_way_q;
  logic [L3_VQD_W-1:0]      ev_vqd_slot_q;
  logic [511:0]             ev_wdata_q;
  logic [63:0]              ev_wstrb_q;
  logic                     ev_cap1_v_q, ev_cap1_rmw_q;
  logic [L3_WAY_W-1:0]      ev_cap1_way_q;
  logic [L3_VQD_W-1:0]      ev_cap1_vqd_slot_q;
  logic                     ev_cap2_v_q;
  logic [1:0]               ev_cap2_quad_q;
  logic [L3_VQD_W-1:0]      ev_cap2_vqd_slot_q;

  // Registered Data SRAM request (decouples S3 tag compare from 32-macro Data SRAM ADR/EN/WE/D; MASK_W=1)
  logic                     dreq_re_q, dreq_we_q;
  logic [L3_WAY_W-1:0]      dreq_way_q;
  logic [L3_SET_W-1:0]      dreq_addr_q;
  logic [511:0]             dreq_wdata_q;

  // Data macro Light Sleep (.LS) idle hysteresis (>=64 idle cycles -> LS=1; 0-cycle wakeup hidden in S0..dreq_q)
  logic [5:0]               data_idle_cnt_q, data_idle_cnt_d;
  logic                     data_ls_q, data_ls_d;

  // MSHR & VQD state
  mshr_ctrl_t   mshr_q      [L3_MSHR_N];
  logic [511:0] mshr_data_q [L3_MSHR_N];
  vqd_ctrl_t    vqd_q       [L3_VQD_N];
  logic [511:0] vqd_wdata_q [L3_VQD_N];
  logic [63:0]  vqd_strb_q  [L3_VQD_N];

  assign rout_valid    = rout_reg_v_q;
  assign rout_head     = rout_reg_q;
  assign wr_q_cnt_p    = wr_cnt_q;
  assign rd_q_cnt_p    = rd_cnt_q;
  assign pf_q_has_room = (pf_cnt_q < 4'(L3_PFQ_N));

  // =========================================================================
  // TRUE 6T 1RW SRAMs: 1 Tag+Meta (4096x272) + 16 Way-Selected Data (4096x512)
  // =========================================================================
  logic                     tag_re, tag_we;
  logic [L3_SET_W-1:0]      tag_rset, tag_wset, tag_addr;
  logic [L3_SET_META_W-1:0] tag_wdata, tag_rdata;

  assign tag_we    = tag_wr_v_q && !tag_rd_hold_q;
  assign tag_wset  = tag_wr_set_q;
  assign tag_wdata = tag_wr_data_q;
  assign tag_addr  = tag_we ? tag_wset : tag_rset;

  ttg_sram_1rw #(
    .DEPTH      (L3_SETS),
    .WIDTH      (L3_SET_META_W),
    .MASK_W     (1),
    .INIT_VAL   (L3_SET_META_INIT),
    .INIT_SWEEP (1'b1),
    .TAG        ("L3_TAG_META")
  ) u_tag_ram (
    .clk         (clk),
    .rst_n       (rst_n),
    .rst_sw_addr (rst_sw_addr),
    .en          (tag_re || tag_we),
    .we    (tag_we),
    .addr  (tag_addr),
    .wdata (tag_wdata),
    .wmask (1'b1),
    .rdata (tag_rdata),
    .sram_cfg (sram_cfg)
  );

`ifndef SYNTHESIS
  logic prev_tag_re_q;
  always_ff @(posedge clk) begin
    if (!rst_n) prev_tag_re_q <= 1'b0;
    else        prev_tag_re_q <= tag_re;
  end
  assert property (@(posedge clk) disable iff (!rst_n) !(tag_re && tag_we));
  assert property (@(posedge clk) disable iff (!rst_n) prev_tag_re_q |-> !(tag_re || tag_we));
`endif

  logic                data_re, data_we;
  logic [L3_WAY_W-1:0] data_way;
  logic [L3_SET_W-1:0] data_addr;
  logic [511:0]        data_wdata;
  logic [511:0]        data_rdata [L3_WAYS];

  for (genvar w = 0; w < L3_WAYS; w++) begin : g_data_way
    logic re_w, we_w;
    assign re_w = dreq_re_q && (dreq_way_q == L3_WAY_W'(w));
    assign we_w = dreq_we_q && (dreq_way_q == L3_WAY_W'(w));

    l3_data_sram #(
      .DEPTH (L3_SETS),
      .WIDTH (512)
    ) u_data_ram (
      .clk   (clk),
      .rst_n (rst_n),
      .ls_i  (data_ls_q),
      .en    (re_w || we_w),
      .we    (we_w),
      .addr  (dreq_addr_q),
      .wdata (dreq_wdata_q),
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
  // Downstream AR / AW Candidate Pre-Selection & Active W / B Slice Muxes
  // (Pure Registered *_q State — Decoupled & Bus-Minimized!)
  // =========================================================================
  always_comb begin
    logic [L3_MSHR_N-1:0] mshr_ar_cand_dem, mshr_ar_cand_pf;
    logic [L3_VQD_N-1:0]  vqd_aw_cand;
    logic                 dem_v, pf_v;
    logic [L3_MSHR_W-1:0] dem_slot, pf_slot, ar_slot;

    for (int i = 0; i < L3_MSHR_N; i++) begin
      logic in_vqd, is_pure_pf, elig, just_hs;
      in_vqd = 1'b0;
      for (int v = 0; v < L3_VQD_N; v++) begin
        if ((vqd_q[v].state != L3_VQ_FREE) &&
            (vqd_q[v].addr[L3_PA_W-1:6] == mshr_q[i].addr[L3_PA_W-1:6])) in_vqd = 1'b1;
      end
      just_hs             = dn_ar_hs && (dn_ar_hs_slot == L3_MSHR_W'(i));
      is_pure_pf          = mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 3'd0);
      elig                = (mshr_q[i].state == L3_MS_WAIT_AR) && !mshr_q[i].stale_drop && !just_hs && !in_vqd;
      mshr_ar_cand_dem[i] = elig && !is_pure_pf;
      mshr_ar_cand_pf[i]  = elig && is_pure_pf;
    end
    dem_v    = 1'b0;
    dem_slot = '0;
    pf_v     = 1'b0;
    pf_slot  = '0;
    for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
      if (mshr_ar_cand_dem[i]) begin
        dem_v    = 1'b1;
        dem_slot = L3_MSHR_W'(i);
      end
      if (mshr_ar_cand_pf[i]) begin
        pf_v    = 1'b1;
        pf_slot = L3_MSHR_W'(i);
      end
    end
    ar_slot        = dem_v ? dem_slot : pf_slot;
    ar_cand_v      = dem_v || pf_v;
    ar_cand_is_dem = dem_v;
    ar_cand_slot   = ar_slot;
    ar_cand_addr   = mshr_q[ar_slot].addr;
    ar_cand_len    = mshr_q[ar_slot].len;
    ar_cand_byp    = mshr_q[ar_slot].is_bypass;

    for (int v = 0; v < L3_VQD_N; v++) begin
      logic blk_mshr, just_wlast;
      blk_mshr = 1'b0;
      for (int i = 0; i < L3_MSHR_N; i++) begin
        if ((mshr_q[i].state == L3_MS_WAIT_R || mshr_q[i].state == L3_MS_WAIT_REFILL) &&
            (mshr_q[i].addr[L3_PA_W-1:6] == vqd_q[v].addr[L3_PA_W-1:6])) blk_mshr = 1'b1;
      end
      just_wlast     = dn_w_last_hs && (dn_w_slot == L3_VQD_W'(v));
      vqd_aw_cand[v] = (vqd_q[v].state == L3_VQ_WAIT_AW) && !just_wlast && !blk_mshr;
    end
    aw_cand_v    = 1'b0;
    aw_cand_slot = '0;
    for (int v = L3_VQD_N - 1; v >= 0; v--) begin
      if (vqd_aw_cand[v]) begin
        aw_cand_v    = 1'b1;
        aw_cand_slot = L3_VQD_W'(v);
      end
    end
    aw_cand_addr = vqd_q[aw_cand_slot].addr;
    aw_cand_len  = vqd_q[aw_cand_slot].len;
    aw_cand_byp  = vqd_q[aw_cand_slot].is_bypass;
  end

  assign dn_w_data   = dn_w_beat ? vqd_wdata_q[dn_w_slot][511:256] : vqd_wdata_q[dn_w_slot][255:0];
  assign dn_w_strb   = dn_w_beat ? vqd_strb_q[dn_w_slot][63:32]    : vqd_strb_q[dn_w_slot][31:0];
  assign dn_b_is_byp = vqd_q[dn_b_slot].is_bypass;
  assign dn_b_up_id  = vqd_q[dn_b_slot].up_id;

  // =========================================================================
  // Pure-FF S3 Stall & 2-Cycle Tag Pipe Forwarding
  // =========================================================================
  logic s3_stalled, s3_exec, tag_avail;
  assign s3_stalled = s3_q.v && (data_rd_hold_q || (ev_st_q != L3_EV_IDLE) || (tag_wr_v_q && tag_rd_hold_q));
  assign s3_exec    = s3_q.v && !s3_stalled;
  assign tag_avail  = !s3_stalled && !tag_wr_v_q && !tag_rd_hold_q;

  logic [L3_SET_W-1:0]      s1_set, s2_set, s3_set;
  logic [L3_TAG_W-1:0]      s3_tag;
  logic [L3_SET_META_W-1:0] s3_meta_eff, s2_meta_raw, s2_meta_eff, s1_meta_raw, s1_meta_eff;

  assign s1_set      = l3_set_of(s1_q.addr);
  assign s2_set      = l3_set_of(s2_q.addr);
  assign s3_set      = l3_set_of(s3_q.addr);
  assign s3_tag      = l3_tag_of(s3_q.addr);
  assign s3_meta_eff = (tag_wr_v_q && (s3_set == tag_wr_set_q)) ? tag_wr_data_q : s3_meta_q;
  assign s2_meta_raw = s2_cap_v_q ? s2_cap_meta_q : tag_rdata;
  assign s2_meta_eff = (tag_wr_v_q && (s2_set == tag_wr_set_q)) ? tag_wr_data_q : s2_meta_raw;
  assign s1_meta_raw = s1_cap_v_q ? s1_cap_meta_q : tag_rdata;
  assign s1_meta_eff = (tag_wr_v_q && (s1_set == tag_wr_set_q)) ? tag_wr_data_q : s1_meta_raw;

  // =========================================================================
  // Step 3: S3 Tag Compare, 15-Stage Data Pipe, Eviction FSM, & Tag Write Buffer
  // =========================================================================
  l3_way_meta_t s3_ways [L3_WAYS];
  always_comb begin
    for (int w = 0; w < L3_WAYS; w++) begin
      s3_ways[w] = l3_way_meta_t'(s3_meta_eff[w * L3_WAY_META_W +: L3_WAY_META_W]);
    end
  end

  logic [L3_WAYS-1:0]  s3_hit_vec;
  logic                s3_hit_any;
  logic [L3_WAY_W-1:0] s3_hit_way, s3_vic_way;

  always_comb begin
    s3_hit_vec = '0;
    s3_hit_way = '0;
    for (int w = L3_WAYS - 1; w >= 0; w--) begin
      if (s3_ways[w].v && (s3_ways[w].tag == s3_tag)) begin
        s3_hit_vec[w] = 1'b1;
        s3_hit_way    = L3_WAY_W'(w);
      end
    end
    s3_hit_any = |s3_hit_vec;
    s3_vic_way = l3_srrip_victim(s3_ways);
  end

  // Free MSHR / VQD pickers from registered *_q
  logic [L3_MSHR_W-1:0] free_mshr_q_idx;
  logic [L3_VQD_W-1:0]  free_vqd_q_idx;
  always_comb begin
    free_mshr_q_idx = '0;
    for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
      if (mshr_q[i].state == L3_MS_FREE) free_mshr_q_idx = L3_MSHR_W'(i);
    end
    free_vqd_q_idx = '0;
    for (int i = L3_VQD_N - 1; i >= 0; i--) begin
      if (vqd_q[i].state == L3_VQ_FREE) free_vqd_q_idx = L3_VQD_W'(i);
    end
  end

  function automatic logic [L3_SET_META_W-1:0] pack_srrip_insert(
    input l3_way_meta_t        base_w [L3_WAYS],
    input logic [L3_WAY_W-1:0] way,
    input l3_way_meta_t        new_w
  );
    logic [1:0]               max_r, add_r;
    l3_way_meta_t             tmp [L3_WAYS];
    logic [L3_SET_META_W-1:0] out_v;
    max_r = 2'd0;
    for (int w = 0; w < L3_WAYS; w++) begin
      if (base_w[w].rrpv > max_r) max_r = base_w[w].rrpv;
    end
    add_r = 2'd3 - max_r;
    for (int w = 0; w < L3_WAYS; w++) begin
      tmp[w]      = base_w[w];
      tmp[w].rrpv = base_w[w].rrpv + add_r;
    end
    tmp[way]      = new_w;
    tmp[way].rrpv = 2'd2;
    for (int w = 0; w < L3_WAYS; w++) begin
      out_v[w * L3_WAY_META_W +: L3_WAY_META_W] = tmp[w];
    end
    return out_v;
  endfunction

  function automatic logic [L3_SET_META_W-1:0] pack_ways(input l3_way_meta_t ws [L3_WAYS]);
    logic [L3_SET_META_W-1:0] out_v;
    for (int w = 0; w < L3_WAYS; w++) out_v[w * L3_WAY_META_W +: L3_WAY_META_W] = ws[w];
    return out_v;
  endfunction

  // Step 3 outputs (disjoint from Step 2 & Step 4)
  logic                     s3_tag_wr_en;
  logic [L3_SET_W-1:0]      s3_tag_wr_set;
  logic [L3_SET_META_W-1:0] s3_tag_wr_data;
  dp_meta_t                 dp0_d, dp1_d, dp2_d;
  dp3_meta_t                dp3_meta_d;
  dp_data_t                 dp4_d;
  logic                     data_rd_hold_d;
  l3_ev_st_e                ev_st_d;
  logic [L3_SET_W-1:0]      ev_set_d;
  logic [L3_WAY_W-1:0]      ev_way_d;
  logic [L3_VQD_W-1:0]      ev_vqd_slot_d;
  logic [511:0]             ev_wdata_d;
  logic [63:0]              ev_wstrb_d;
  logic                     ev_cap1_v_d, ev_cap1_rmw_d;
  logic [L3_WAY_W-1:0]      ev_cap1_way_d;
  logic [L3_VQD_W-1:0]      ev_cap1_vqd_slot_d;
  logic                     ev_cap2_v_d;
  logic [1:0]               ev_cap2_quad_d;
  logic [L3_VQD_W-1:0]      ev_cap2_vqd_slot_d;

  // Shared 4-quadrant local 4:1 Data capture (dp2_q & ev_cap1_v_q are mutually exclusive -> 2,048b post-FF)
  logic                     qcap_v;
  logic [L3_WAY_W-1:0]      qcap_way;
  logic [3:0]               qcap_en;
  logic [511:0]             qcap_data [4];

  assign qcap_v   = dp2_q.v || ev_cap1_v_q;
  assign qcap_way = ev_cap1_v_q ? ev_cap1_way_q : dp2_q.way;
  always_comb begin
    for (int q = 0; q < 4; q++) begin
      qcap_en[q]   = qcap_v && (qcap_way[3:2] == 2'(q));
      qcap_data[q] = data_rdata[{2'(q), qcap_way[1:0]}];
    end
  end

  logic                     s3_mshr_alloc_v, s3_mshr_free_v;
  logic [L3_MSHR_W-1:0]     s3_mshr_alloc_idx, s3_mshr_free_idx;
  mshr_ctrl_t               s3_mshr_alloc_val;
  logic                     s3_vqd_alloc_v;
  logic [L3_VQD_W-1:0]      s3_vqd_alloc_idx;
  vqd_ctrl_t                s3_vqd_alloc_val;
  logic [511:0]             s3_vqd_alloc_wdata;
  logic [63:0]              s3_vqd_alloc_strb;
  logic                     s3_refill_push_v;
  logic [2:0]               s3_refill_wcnt;
  logic [L3_WAIT_N-1:0][5:0] s3_refill_wid;
  logic [L3_WAIT_N-1:0]      s3_refill_wlen;
  logic [511:0]             s3_refill_data;

  always_comb begin
    l3_way_meta_t         nw [L3_WAYS];
    l3_way_meta_t         ins_w;
    logic [L3_LINE_W-1:0] vic_line;
    logic                 vic_v, vic_dirty, pure_pf;
    logic [511:0]         ms_d, rmw_old_data, rmw_merged;

    ins_w   = '0;
    pure_pf = 1'b0;
    ms_d    = mshr_data_q[s3_q.mshr_slot];

    // 5-stage 4-quadrant Data pipe: dp0 -> dp1 -> dp2 -> (dp3_qdata_q[0..3] + dp3_meta_q) -> dp4_q
    dp1_d = dp0_q;
    dp2_d = dp1_q;
    dp3_meta_d = '0;
    if (dp2_q.v) begin
      dp3_meta_d = '{v: 1'b1, up_id: dp2_q.up_id, len: dp2_q.len,
                     is_byp_hi: dp2_q.is_byp_hi, quad_sel: dp2_q.way[3:2]};
    end
    dp4_d = '0;
    if (dp3_meta_q.v) begin
      dp4_d.v     = 1'b1;
      dp4_d.up_id = dp3_meta_q.up_id;
      dp4_d.len   = dp3_meta_q.len;
      dp4_d.data  = dp3_meta_q.is_byp_hi ? {256'd0, dp3_qdata_q[dp3_meta_q.quad_sel][511:256]}
                                         : dp3_qdata_q[dp3_meta_q.quad_sel];
    end
    dp0_d = '0;

    // Single central 64B byte-merge for Dirty BYPASS_WR RMW (MASK_W=1)
    rmw_old_data = dp3_qdata_q[ev_way_q[3:2]];
    for (int b = 0; b < 64; b++) begin
      rmw_merged[b * 8 +: 8] = ev_wstrb_q[b] ? ev_wdata_q[b * 8 +: 8] : rmw_old_data[b * 8 +: 8];
    end

    // Pure-FF muxes for data_wdata & ev_wdata_d/ev_wstrb_d (decoupled from s3_hit_any / vic_dirty!)
    if (ev_st_q == L3_EV_RMW_WR)        data_wdata = rmw_merged;
    else if (ev_st_q == L3_EV_DO_WR)    data_wdata = ev_wdata_q;
    else if (s3_q.kind == L3_OP_REFILL) data_wdata = ms_d;
    else                                data_wdata = s3_q.wdata;

    if (s3_q.kind == L3_OP_REFILL) begin
      ev_wdata_d = ms_d;
      ev_wstrb_d = 64'hFFFF_FFFF_FFFF_FFFF;
    end else if ((s3_q.kind == L3_OP_BYPASS_WR) && !s3_q.len && s3_q.addr[5]) begin
      ev_wdata_d = {s3_q.wdata[255:0], 256'd0};
      ev_wstrb_d = {s3_q.strb[31:0], 32'd0};
    end else begin
      ev_wdata_d = s3_q.wdata;
      ev_wstrb_d = s3_q.strb;
    end

    // Defaults
    s3_tag_wr_en   = 1'b0;
    s3_tag_wr_set  = s3_set;
    s3_tag_wr_data = s3_meta_eff;

    data_re        = 1'b0;
    data_we        = (ev_st_q == L3_EV_DO_WR) || (ev_st_q == L3_EV_RMW_WR);
    data_way       = ev_way_q;
    data_addr      = ev_set_q;
    data_rd_hold_d = 1'b0;

    case (ev_st_q)
      L3_EV_WAIT_RD:  ev_st_d = L3_EV_DO_WR;
      L3_EV_DO_WR:    ev_st_d = L3_EV_IDLE;
      L3_EV_RMW_RD:   ev_st_d = L3_EV_RMW_HOLD;
      L3_EV_RMW_HOLD: ev_st_d = L3_EV_RMW_CAP;
      L3_EV_RMW_CAP:  ev_st_d = L3_EV_RMW_WR;
      L3_EV_RMW_WR:   ev_st_d = L3_EV_IDLE;
      default:        ev_st_d = L3_EV_IDLE;
    endcase
    ev_set_d           = ev_set_q;
    ev_way_d           = ev_way_q;
    ev_vqd_slot_d      = ev_vqd_slot_q;
    ev_cap1_v_d        = (ev_st_q == L3_EV_DO_WR) || (ev_st_q == L3_EV_RMW_HOLD);
    ev_cap1_rmw_d      = (ev_st_q == L3_EV_RMW_HOLD);
    ev_cap1_way_d      = ev_way_q;
    ev_cap1_vqd_slot_d = ev_vqd_slot_q;
    ev_cap2_v_d        = ev_cap1_v_q && !ev_cap1_rmw_q;
    ev_cap2_quad_d     = ev_cap1_way_q[3:2];
    ev_cap2_vqd_slot_d = ev_cap1_vqd_slot_q;

    s3_mshr_alloc_v    = 1'b0;
    s3_mshr_alloc_idx  = free_mshr_q_idx;
    s3_mshr_alloc_val  = '0;
    s3_mshr_free_v     = 1'b0;
    s3_mshr_free_idx   = s3_q.mshr_slot;
    s3_vqd_alloc_v     = 1'b0;
    s3_vqd_alloc_idx   = free_vqd_q_idx;
    s3_vqd_alloc_val   = '0;
    s3_vqd_alloc_wdata = '0;
    s3_vqd_alloc_strb  = 64'hFFFF_FFFF_FFFF_FFFF;
    s3_refill_push_v   = 1'b0;
    s3_refill_wcnt     = 3'd0;
    s3_refill_wid      = '0;
    s3_refill_wlen     = '0;
    s3_refill_data     = '0;

    pf_s3_trig_v    = 1'b0;
    pf_s3_trig_line = '0;
    pf_s3_trig_miss = 1'b0;

    for (int w = 0; w < L3_WAYS; w++) nw[w] = s3_ways[w];
    vic_v     = s3_ways[s3_vic_way].v;
    vic_dirty = s3_ways[s3_vic_way].d;
    vic_line  = l3_line_of_sst(slice_id_i, s3_set, s3_ways[s3_vic_way].tag);

    if (s3_exec) begin
      case (s3_q.kind)
        L3_OP_DEMAND_RD: begin
          pf_s3_trig_v    = 1'b1;
          pf_s3_trig_line = s3_q.addr[L3_PA_W-1:6];
          pf_s3_trig_miss = !s3_hit_any;
          if (s3_hit_any) begin
            // HotTagSkip: skip redundant Tag SRAM write when line is already hot (rrpv==0 && pf==0)
            if ((s3_ways[s3_hit_way].rrpv != 2'd0) || s3_ways[s3_hit_way].pf) begin
              nw[s3_hit_way].rrpv = 2'd0;
              nw[s3_hit_way].pf   = 1'b0;
              s3_tag_wr_en        = 1'b1;
              s3_tag_wr_data      = pack_ways(nw);
            end
            data_re        = 1'b1;
            data_way       = s3_hit_way;
            data_addr      = s3_set;
            data_rd_hold_d = 1'b1;
            dp0_d          = '{v: 1'b1, up_id: s3_q.up_id, len: s3_q.len, is_byp_hi: 1'b0, way: s3_hit_way};
          end else begin
            s3_mshr_alloc_v              = 1'b1;
            s3_mshr_alloc_val.state      = L3_MS_WAIT_AR;
            s3_mshr_alloc_val.addr       = {s3_q.addr[L3_PA_W-1:6], 6'd0};
            s3_mshr_alloc_val.len        = 1'b1;
            s3_mshr_alloc_val.waiter_cnt = 3'd1;
            s3_mshr_alloc_val.w_id[0]    = s3_q.up_id;
            s3_mshr_alloc_val.w_len[0]   = s3_q.len;
          end
        end

        L3_OP_BYPASS_RD: begin
          if (s3_hit_any) begin
            data_re        = 1'b1;
            data_way       = s3_hit_way;
            data_addr      = s3_set;
            data_rd_hold_d = 1'b1;
            dp0_d          = '{v: 1'b1, up_id: s3_q.up_id, len: s3_q.len,
                               is_byp_hi: (!s3_q.len && s3_q.addr[5]), way: s3_hit_way};
          end else begin
            s3_mshr_alloc_v              = 1'b1;
            s3_mshr_alloc_val.state      = L3_MS_WAIT_AR;
            s3_mshr_alloc_val.addr       = s3_q.addr;
            s3_mshr_alloc_val.len        = s3_q.len;
            s3_mshr_alloc_val.is_bypass  = 1'b1;
            s3_mshr_alloc_val.waiter_cnt = 3'd1;
            s3_mshr_alloc_val.w_id[0]    = s3_q.up_id;
            s3_mshr_alloc_val.w_len[0]   = s3_q.len;
          end
        end

        L3_OP_PREFETCH: begin
          if (!s3_hit_any) begin
            s3_mshr_alloc_v              = 1'b1;
            s3_mshr_alloc_val.state      = L3_MS_WAIT_AR;
            s3_mshr_alloc_val.addr       = {s3_q.addr[L3_PA_W-1:6], 6'd0};
            s3_mshr_alloc_val.len        = 1'b1;
            s3_mshr_alloc_val.is_pf      = 1'b1;
            s3_mshr_alloc_val.waiter_cnt = 3'd0;
          end
        end

        L3_OP_CACHE_WR: begin
          s3_tag_wr_en = 1'b1;
          if (s3_hit_any) begin
            nw[s3_hit_way].d    = 1'b1;
            nw[s3_hit_way].pf   = 1'b0;
            nw[s3_hit_way].rrpv = 2'd0;
            s3_tag_wr_data = pack_ways(nw);
            data_we        = 1'b1;
            data_way       = s3_hit_way;
            data_addr      = s3_set;
          end else begin
            ins_w          = '{v: 1'b1, d: 1'b1, pf: 1'b0, tag: s3_tag, rrpv: 2'd2};
            s3_tag_wr_data = pack_srrip_insert(s3_ways, s3_vic_way, ins_w);
            if (vic_v && vic_dirty) begin
              s3_vqd_alloc_v    = 1'b1;
              s3_vqd_alloc_val  = '{state: L3_VQ_WAIT_DATA, addr: {vic_line, 6'd0}, len: 1'b1,
                                    up_id: 6'd0, is_bypass: 1'b0};
              s3_vqd_alloc_strb = 64'hFFFF_FFFF_FFFF_FFFF;
              data_re           = 1'b1;
              data_way          = s3_vic_way;
              data_addr         = s3_set;
              ev_st_d           = L3_EV_WAIT_RD;
              ev_set_d          = s3_set;
              ev_way_d          = s3_vic_way;
              ev_vqd_slot_d     = free_vqd_q_idx;
            end else begin
              data_we   = 1'b1;
              data_way  = s3_vic_way;
              data_addr = s3_set;
            end
          end
        end

        L3_OP_BYPASS_WR: begin
          if (s3_hit_any) begin
            if (!s3_ways[s3_hit_way].d) begin
              // P0-3c: Clean bypass write hit -> invalidate Tag entry (0 Data SRAM access)
              nw[s3_hit_way] = L3_WAY_INIT;
              s3_tag_wr_en   = 1'b1;
              s3_tag_wr_data = pack_ways(nw);
            end else begin
              // P0-3c: Dirty bypass write hit -> 4-cycle full-line RMW via ev_st_q (MASK_W=1)
              data_re   = 1'b1;
              data_way  = s3_hit_way;
              data_addr = s3_set;
              ev_st_d   = L3_EV_RMW_RD;
              ev_set_d  = s3_set;
              ev_way_d  = s3_hit_way;
            end
          end
          s3_vqd_alloc_v     = 1'b1;
          s3_vqd_alloc_val   = '{state: L3_VQ_WAIT_AW, addr: s3_q.addr, len: s3_q.len,
                                 up_id: s3_q.up_id, is_bypass: 1'b1};
          s3_vqd_alloc_wdata = s3_q.wdata;
          s3_vqd_alloc_strb  = s3_q.strb;
        end

        L3_OP_REFILL: begin
          s3_mshr_free_v = 1'b1;
          if (!mshr_q[s3_q.mshr_slot].stale_drop) begin
            if (!mshr_q[s3_q.mshr_slot].is_bypass) begin
              s3_tag_wr_en = 1'b1;
              if (s3_hit_any) begin
                nw[s3_hit_way].rrpv = 2'd0;
                s3_tag_wr_data = pack_ways(nw);
                if (!s3_ways[s3_hit_way].d) begin
                  data_we   = 1'b1;
                  data_way  = s3_hit_way;
                  data_addr = s3_set;
                end
              end else begin
                pure_pf        = mshr_q[s3_q.mshr_slot].is_pf && (mshr_q[s3_q.mshr_slot].waiter_cnt == 3'd0);
                ins_w          = '{v: 1'b1, d: 1'b0, pf: pure_pf, tag: s3_tag, rrpv: 2'd2};
                s3_tag_wr_data = pack_srrip_insert(s3_ways, s3_vic_way, ins_w);
                if (vic_v && vic_dirty) begin
                  s3_vqd_alloc_v    = 1'b1;
                  s3_vqd_alloc_val  = '{state: L3_VQ_WAIT_DATA, addr: {vic_line, 6'd0}, len: 1'b1,
                                        up_id: 6'd0, is_bypass: 1'b0};
                  s3_vqd_alloc_strb = 64'hFFFF_FFFF_FFFF_FFFF;
                  data_re           = 1'b1;
                  data_way          = s3_vic_way;
                  data_addr         = s3_set;
                  ev_st_d           = L3_EV_WAIT_RD;
                  ev_set_d          = s3_set;
                  ev_way_d          = s3_vic_way;
                  ev_vqd_slot_d     = free_vqd_q_idx;
                end else begin
                  data_we   = 1'b1;
                  data_way  = s3_vic_way;
                  data_addr = s3_set;
                end
              end
            end
            s3_refill_push_v = (mshr_q[s3_q.mshr_slot].waiter_cnt != 3'd0);
            s3_refill_wcnt   = mshr_q[s3_q.mshr_slot].waiter_cnt;
            s3_refill_wid    = mshr_q[s3_q.mshr_slot].w_id;
            s3_refill_wlen   = mshr_q[s3_q.mshr_slot].w_len;
            s3_refill_data   = ms_d;
          end
        end

        default: begin
        end
      endcase
    end
  end

  // Tag write buffer next-state (holds during tag_rd_hold_q)
  logic                     tag_wr_hold;
  logic                     tag_wr_v_d;
  logic [L3_SET_W-1:0]      tag_wr_set_d;
  logic [L3_SET_META_W-1:0] tag_wr_data_d;

  assign tag_wr_hold   = tag_wr_v_q && tag_rd_hold_q;
  assign tag_wr_v_d    = tag_wr_hold || s3_tag_wr_en;
  assign tag_wr_set_d  = tag_wr_hold ? tag_wr_set_q  : s3_tag_wr_set;
  assign tag_wr_data_d = tag_wr_hold ? tag_wr_data_q : s3_tag_wr_data;

  // 3-stage Tag pipe advance (NEVER samples tag_rdata while tag_rd_hold_q==1 -> true 2-cycle MCP!)
  tag_pipe_t                s3_d, s2_d;
  logic                     s2_cap_v_d, s1_cap_v_d;
  logic [L3_SET_META_W-1:0] s3_meta_d, s2_cap_meta_d, s1_cap_meta_d;

  always_comb begin
    if (s3_stalled) begin
      s3_d          = s3_q;
      s3_meta_d     = s3_meta_eff;
      s2_d          = s2_q;
      s2_cap_v_d    = s2_q.v && (s2_cap_v_q || !tag_rd_hold_q);
      s2_cap_meta_d = s2_meta_eff;
      s1_cap_v_d    = s1_q.v && (s1_cap_v_q || !tag_rd_hold_q);
      s1_cap_meta_d = s1_meta_eff;
    end else begin
      s3_d          = s2_q;
      s3_meta_d     = s2_meta_eff;
      s2_d          = s1_q;
      s2_cap_v_d    = s1_q.v && (s1_cap_v_q || !tag_rd_hold_q);
      s2_cap_meta_d = s1_meta_eff;
      s1_cap_v_d    = 1'b0;
      s1_cap_meta_d = s1_cap_meta_q;
    end
  end

  // =========================================================================
  // Ring-Buffer r_out_q + 1-Entry Full-Throughput Output Reg-Slice (P0-3b)
  // Targeted ring-buffer writes (zero full-table rout_d writeback).
  // =========================================================================
  logic [3:0] rout_head_d, rout_tail_d, rout_base_ref;
  logic [4:0] rout_cnt_d;
  logic       rout_dp_push, rout_do_pop, rout_reg_v_d;

  always_comb begin
    logic       reg_free;
    logic [4:0] push_cnt;

    reg_free      = !rout_reg_v_q || egress_pop;
    rout_do_pop   = reg_free && (rout_cnt_q != 5'd0);
    rout_reg_v_d  = rout_do_pop || (rout_reg_v_q && !egress_pop);
    rout_dp_push  = dp4_q.v;
    rout_base_ref = rout_tail_q + {3'd0, rout_dp_push};
    push_cnt      = {4'd0, rout_dp_push} + (s3_refill_push_v ? {2'b0, s3_refill_wcnt} : 5'd0);

    rout_head_d = rout_do_pop ? (rout_head_q + 4'd1) : rout_head_q;
    rout_tail_d = rout_tail_q + push_cnt[3:0];
    rout_cnt_d  = rout_cnt_q - {4'd0, rout_do_pop} + push_cnt;
  end

  // =========================================================================
  // Step 4: Decoupled S0 Credit Arbitration (Pure Registered *_q + Parallel 4-Way)
  // =========================================================================
  function automatic logic in_pipe_q_fn(
    input logic p3_v, input logic [L3_LINE_W-1:0] p3_ln,
    input logic p2_v, input logic [L3_LINE_W-1:0] p2_ln,
    input logic p1_v, input logic [L3_LINE_W-1:0] p1_ln,
    input logic [L3_LINE_W-1:0] ln
  );
    return (p3_v && (p3_ln == ln)) || (p2_v && (p2_ln == ln)) || (p1_v && (p1_ln == ln));
  endfunction

  function automatic logic refill_in_pipe_q_fn(
    input logic p3_v, input l3_op_e p3_k, input logic [L3_MSHR_W-1:0] p3_sl,
    input logic p2_v, input l3_op_e p2_k, input logic [L3_MSHR_W-1:0] p2_sl,
    input logic p1_v, input l3_op_e p1_k, input logic [L3_MSHR_W-1:0] p1_sl,
    input logic [L3_MSHR_W-1:0] sl
  );
    return (p3_v && (p3_k == L3_OP_REFILL) && (p3_sl == sl)) ||
           (p2_v && (p2_k == L3_OP_REFILL) && (p2_sl == sl)) ||
           (p1_v && (p1_k == L3_OP_REFILL) && (p1_sl == sl));
  endfunction

  function automatic logic evict_set_haz_q_fn(
    input logic p3_v, input l3_op_e p3_k, input logic [L3_SET_W-1:0] p3_st,
    input logic p2_v, input l3_op_e p2_k, input logic [L3_SET_W-1:0] p2_st,
    input logic p1_v, input l3_op_e p1_k, input logic [L3_SET_W-1:0] p1_st,
    input logic [L3_SET_W-1:0] st
  );
    return (p3_v && ((p3_k == L3_OP_REFILL) || (p3_k == L3_OP_CACHE_WR)) && (p3_st == st)) ||
           (p2_v && ((p2_k == L3_OP_REFILL) || (p2_k == L3_OP_CACHE_WR)) && (p2_st == st)) ||
           (p1_v && ((p1_k == L3_OP_REFILL) || (p1_k == L3_OP_CACHE_WR)) && (p1_st == st));
  endfunction

  logic [3:0] tp_mshr_c, tp_pf_c, tp_vqd_c, free_mshr_c, free_vqd_c, inf_pf_c;
  logic [3:0] avail_mshr, avail_vqd;
  logic [4:0] tp_rout_c, dp_rout_c, used_rout_c, avail_rout;

  always_comb begin
    tp_mshr_c = 4'd0; tp_pf_c = 4'd0; tp_vqd_c = 4'd0; tp_rout_c = 5'd0;
    for (int k = 0; k < 3; k++) begin
      logic       pv, pnvqd;
      l3_op_e     pk;
      logic [2:0] pwcnt;
      pv    = (k == 0) ? s3_q.v            : (k == 1) ? s2_q.v            : s1_q.v;
      pk    = (k == 0) ? s3_q.kind         : (k == 1) ? s2_q.kind         : s1_q.kind;
      pwcnt = (k == 0) ? s3_q.ref_wcnt     : (k == 1) ? s2_q.ref_wcnt     : s1_q.ref_wcnt;
      pnvqd = (k == 0) ? s3_q.ref_need_vqd : (k == 1) ? s2_q.ref_need_vqd : s1_q.ref_need_vqd;
      if (pv) begin
        if ((pk == L3_OP_DEMAND_RD) || (pk == L3_OP_BYPASS_RD)) begin
          tp_mshr_c = tp_mshr_c + 4'd1;
          tp_rout_c = tp_rout_c + 5'd1;
        end else if (pk == L3_OP_PREFETCH) begin
          tp_mshr_c = tp_mshr_c + 4'd1;
          tp_pf_c   = tp_pf_c + 4'd1;
        end else if ((pk == L3_OP_CACHE_WR) || (pk == L3_OP_BYPASS_WR)) begin
          tp_vqd_c  = tp_vqd_c + 4'd1;
        end else if (pk == L3_OP_REFILL) begin
          if (pnvqd) tp_vqd_c = tp_vqd_c + 4'd1;
          tp_rout_c = tp_rout_c + {2'b0, pwcnt};
        end
      end
    end
    free_mshr_c = 4'd0; inf_pf_c = 4'd0;
    for (int i = 0; i < L3_MSHR_N; i++) begin
      if (mshr_q[i].state == L3_MS_FREE) free_mshr_c = free_mshr_c + 4'd1;
      if ((mshr_q[i].state != L3_MS_FREE) && mshr_q[i].is_pf &&
          (mshr_q[i].waiter_cnt == 3'd0) && !mshr_q[i].stale_drop) inf_pf_c = inf_pf_c + 4'd1;
    end
    free_vqd_c = 4'd0;
    for (int i = 0; i < L3_VQD_N; i++) begin
      if (vqd_q[i].state == L3_VQ_FREE) free_vqd_c = free_vqd_c + 4'd1;
    end
    dp_rout_c     = dp_rout_cnt_q;
    dp_rout_cnt_d = dp_rout_cnt_q + {4'd0, dp0_d.v} - {4'd0, dp4_q.v};
    avail_mshr  = (free_mshr_c > tp_mshr_c) ? (free_mshr_c - tp_mshr_c) : 4'd0;
    avail_vqd   = (free_vqd_c  > tp_vqd_c)  ? (free_vqd_c  - tp_vqd_c)  : 4'd0;
    used_rout_c = rout_cnt_q + dp_rout_c + tp_rout_c;
    avail_rout  = (5'(L3_ROUT_N) > used_rout_c) ? (5'(L3_ROUT_N) - used_rout_c) : 5'd0;
  end

  // Parallel 4-way candidate evaluation (all reading *_q only!)
  logic                 c_ref_v, c_wr_v, c_rd_v, c_pf_v;
  logic [L3_MSHR_W-1:0] c_ref_slot;
  logic                 c_wr_stale;
  logic [L3_MSHR_W-1:0] c_wr_ms_idx;
  logic                 c_rd_merge;
  logic [L3_MSHR_W-1:0] c_rd_ms_idx;
  logic                 c_pf_drop;

  always_comb begin
    logic [L3_LINE_W-1:0] wln, rln, pln;
    logic [L3_SET_W-1:0]  wset, rset, pset;
    logic                 in_vqd, ms_hit, haz;
    logic [L3_MSHR_W-1:0] ms_idx;

    // Candidate 1: Refill
    c_ref_v    = 1'b0;
    c_ref_slot = '0;
    for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
      logic ok_i;
      ok_i = tag_avail && (mshr_q[i].state == L3_MS_WAIT_REFILL) && !mshr_q[i].stale_drop &&
             !refill_in_pipe_q_fn(s3_q.v, s3_q.kind, s3_q.mshr_slot, s2_q.v, s2_q.kind, s2_q.mshr_slot,
                                  s1_q.v, s1_q.kind, s1_q.mshr_slot, L3_MSHR_W'(i)) &&
             (avail_rout >= {2'b0, mshr_q[i].waiter_cnt}) &&
             (mshr_q[i].is_bypass ||
              (!in_pipe_q_fn(s3_q.v, s3_q.addr[L3_PA_W-1:6], s2_q.v, s2_q.addr[L3_PA_W-1:6],
                             s1_q.v, s1_q.addr[L3_PA_W-1:6], mshr_q[i].addr[L3_PA_W-1:6]) &&
               (avail_vqd >= 4'd1)));
      if (ok_i) begin
        c_ref_v    = 1'b1;
        c_ref_slot = L3_MSHR_W'(i);
      end
    end

    // Candidate 2: Write (wr_q ring head)
    wln    = wr_q_q[wr_head_q].addr[L3_PA_W-1:6];
    wset   = l3_set_of(wr_q_q[wr_head_q].addr);
    in_vqd = 1'b0;
    for (int v = 0; v < L3_VQD_N; v++) begin
      if ((vqd_q[v].state != L3_VQ_FREE) && (vqd_q[v].addr[L3_PA_W-1:6] == wln)) in_vqd = 1'b1;
    end
    ms_hit = 1'b0; ms_idx = '0;
    for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
      if ((mshr_q[i].state != L3_MS_FREE) && !mshr_q[i].stale_drop && (mshr_q[i].addr[L3_PA_W-1:6] == wln)) begin
        ms_hit = 1'b1;
        ms_idx = L3_MSHR_W'(i);
      end
    end
    c_wr_ms_idx = ms_idx;
    c_wr_stale  = ms_hit && !wr_q_q[wr_head_q].is_bypass && mshr_q[ms_idx].is_pf && (mshr_q[ms_idx].waiter_cnt == 3'd0);
    c_wr_v      = tag_avail && (wr_cnt_q != 4'd0) &&
                  !in_pipe_q_fn(s3_q.v, s3_q.addr[L3_PA_W-1:6], s2_q.v, s2_q.addr[L3_PA_W-1:6],
                                s1_q.v, s1_q.addr[L3_PA_W-1:6], wln) &&
                  (wr_q_q[wr_head_q].is_bypass ||
                   !evict_set_haz_q_fn(s3_q.v, s3_q.kind, s3_set, s2_q.v, s2_q.kind, s2_set,
                                       s1_q.v, s1_q.kind, s1_set, wset)) &&
                  !in_vqd && (avail_vqd >= 4'd1) &&
                  (!ms_hit || c_wr_stale);

    // Candidate 3: Demand / Bypass Read (rd_q[0])
    rln  = rd_q_q[rd_head_q].addr[L3_PA_W-1:6];
    rset = l3_set_of(rd_q_q[rd_head_q].addr);
    haz  = in_pipe_q_fn(s3_q.v, s3_q.addr[L3_PA_W-1:6], s2_q.v, s2_q.addr[L3_PA_W-1:6],
                        s1_q.v, s1_q.addr[L3_PA_W-1:6], rln) ||
           evict_set_haz_q_fn(s3_q.v, s3_q.kind, s3_set, s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, rset);
    for (int w = 0; w < L3_WRQ_N; w++) begin
      if (wr_v_q[w] && (wr_q_q[w].addr[L3_PA_W-1:6] == rln)) haz = 1'b1;
    end
    for (int v = 0; v < L3_VQD_N; v++) begin
      if ((vqd_q[v].state != L3_VQ_FREE) && (vqd_q[v].addr[L3_PA_W-1:6] == rln)) haz = 1'b1;
    end
    ms_hit = 1'b0; ms_idx = '0;
    for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
      if ((mshr_q[i].state != L3_MS_FREE) && !mshr_q[i].stale_drop && (mshr_q[i].addr[L3_PA_W-1:6] == rln)) begin
        ms_hit = 1'b1;
        ms_idx = L3_MSHR_W'(i);
      end
    end
    c_rd_ms_idx = ms_idx;
    c_rd_merge  = ms_hit && !rd_q_q[rd_head_q].is_bypass && !mshr_q[ms_idx].is_bypass &&
                  (mshr_q[ms_idx].waiter_cnt < 3'(L3_WAIT_N)) &&
                  !refill_in_pipe_q_fn(s3_q.v, s3_q.kind, s3_q.mshr_slot, s2_q.v, s2_q.kind, s2_q.mshr_slot,
                                       s1_q.v, s1_q.kind, s1_q.mshr_slot, ms_idx);
    c_rd_v      = tag_avail && (rd_cnt_q != 4'd0) && !haz &&
                  (c_rd_merge || (!ms_hit && (avail_mshr >= 4'd1) && (avail_rout >= 5'd1)));

    // Candidate 4: Hardware Stream Prefetch (pf_q[0], only when rd_q & wr_q are empty)
    pln       = pf_q_q[pf_head_q];
    pset      = l3_set_of({pln, 6'd0});
    c_pf_drop = in_pipe_q_fn(s3_q.v, s3_q.addr[L3_PA_W-1:6], s2_q.v, s2_q.addr[L3_PA_W-1:6],
                             s1_q.v, s1_q.addr[L3_PA_W-1:6], pln);
    for (int v = 0; v < L3_VQD_N; v++) begin
      if ((vqd_q[v].state != L3_VQ_FREE) && (vqd_q[v].addr[L3_PA_W-1:6] == pln)) c_pf_drop = 1'b1;
    end
    for (int i = 0; i < L3_MSHR_N; i++) begin
      if ((mshr_q[i].state != L3_MS_FREE) && (mshr_q[i].addr[L3_PA_W-1:6] == pln)) c_pf_drop = 1'b1;
    end
    c_pf_v = tag_avail && (pf_cnt_q != 4'd0) && (rd_cnt_q == 4'd0) && (wr_cnt_q == 4'd0) &&
             (c_pf_drop || (!evict_set_haz_q_fn(s3_q.v, s3_q.kind, s3_set, s2_q.v, s2_q.kind, s2_set,
                                                s1_q.v, s1_q.kind, s1_set, pset) &&
                            (avail_mshr > 4'(L3_PF_RES)) &&
                            ((inf_pf_c + tp_pf_c) < 4'(L3_PF_MAX_INF))));
  end

  // Flat 4:1 Priority Mux
  logic win_ref, win_wr, win_rd, win_pf;
  assign win_ref = c_ref_v;
  assign win_wr  = !c_ref_v && c_wr_v;
  assign win_rd  = !c_ref_v && !c_wr_v && c_rd_v;
  assign win_pf  = !c_ref_v && !c_wr_v && !c_rd_v && c_pf_v;

  tag_pipe_t s1_d;
  logic      pop_wr, pop_rd, pop_pf;

  always_comb begin
    s1_d            = s3_stalled ? s1_q : '0;
    tag_re          = 1'b0;
    tag_rset        = '0;
    pop_wr          = win_wr;
    pop_rd          = win_rd;
    pop_pf          = win_pf;
    pf_s4_trig_v    = 1'b0;
    pf_s4_trig_line = '0;

    if (win_ref) begin
      s1_d              = '0;
      s1_d.v            = 1'b1;
      s1_d.kind         = L3_OP_REFILL;
      s1_d.addr         = mshr_q[c_ref_slot].addr;
      s1_d.mshr_slot    = c_ref_slot;
      s1_d.ref_wcnt     = mshr_q[c_ref_slot].waiter_cnt;
      s1_d.ref_need_vqd = !mshr_q[c_ref_slot].stale_drop && !mshr_q[c_ref_slot].is_bypass;
      tag_re            = !mshr_q[c_ref_slot].is_bypass;
      tag_rset          = l3_set_of(mshr_q[c_ref_slot].addr);
    end else if (win_wr) begin
      s1_d     = '{v: 1'b1, kind: (wr_q_q[wr_head_q].is_bypass ? L3_OP_BYPASS_WR : L3_OP_CACHE_WR),
                   addr: wr_q_q[wr_head_q].addr, up_id: wr_q_q[wr_head_q].up_id, len: wr_q_q[wr_head_q].len,
                   mshr_slot: '0, ref_wcnt: 3'd0, ref_need_vqd: 1'b0,
                   strb: wr_q_q[wr_head_q].strb, wdata: wr_q_q[wr_head_q].data};
      tag_re   = 1'b1;
      tag_rset = l3_set_of(wr_q_q[wr_head_q].addr);
    end else if (win_rd) begin
      if (c_rd_merge) begin
        pf_s4_trig_v    = 1'b1;
        pf_s4_trig_line = rd_q_q[rd_head_q].addr[L3_PA_W-1:6];
      end else begin
        s1_d     = '{v: 1'b1, kind: (rd_q_q[rd_head_q].is_bypass ? L3_OP_BYPASS_RD : L3_OP_DEMAND_RD),
                     addr: rd_q_q[rd_head_q].addr, up_id: rd_q_q[rd_head_q].up_id, len: rd_q_q[rd_head_q].len,
                     mshr_slot: '0, ref_wcnt: 3'd0, ref_need_vqd: 1'b0, strb: '0, wdata: '0};
        tag_re   = 1'b1;
        tag_rset = l3_set_of(rd_q_q[rd_head_q].addr);
      end
    end else if (win_pf && !c_pf_drop) begin
      s1_d     = '{v: 1'b1, kind: L3_OP_PREFETCH, addr: {pf_q_q[pf_head_q], 6'd0},
                   up_id: 6'd0, len: 1'b1, mshr_slot: '0, ref_wcnt: 3'd0, ref_need_vqd: 1'b0,
                   strb: '0, wdata: '0};
      tag_re   = 1'b1;
      tag_rset = l3_set_of({pf_q_q[pf_head_q], 6'd0});
    end
  end

  // =========================================================================
  // Disjoint Merge of MSHR & VQD Updates (Steps 2, 3, 4 in Parallel!)
  // =========================================================================
  mshr_ctrl_t   mshr_d      [L3_MSHR_N];
  logic [511:0] mshr_data_d [L3_MSHR_N];
  vqd_ctrl_t    vqd_d       [L3_VQD_N];
  logic [511:0] vqd_wdata_d [L3_VQD_N];
  logic [63:0]  vqd_strb_d  [L3_VQD_N];

  always_comb begin
    for (int i = 0; i < L3_MSHR_N; i++) begin
      logic [1:0] bd_n;
      logic       drop_stale;
      bd_n           = 2'd0;
      mshr_d[i]      = mshr_q[i];
      mshr_data_d[i] = mshr_data_q[i];

      // Step 2: Downstream AR / R handshakes
      if (dn_ar_hs && (dn_ar_hs_slot == L3_MSHR_W'(i)) && (mshr_q[i].state == L3_MS_WAIT_AR)) begin
        mshr_d[i].state      = L3_MS_WAIT_R;
        mshr_d[i].beats_done = 2'd0;
      end
      if (dn_r_hs && (dn_r_slot == L3_MSHR_W'(i))) begin
        if (mshr_q[i].beats_done == 2'd0) mshr_data_d[i][255:0]   = dn_r_data;
        else                              mshr_data_d[i][511:256] = dn_r_data;
        bd_n = mshr_q[i].beats_done + 2'd1;
        mshr_d[i].beats_done = bd_n;
        if (bd_n > {1'b0, mshr_q[i].len}) begin
          mshr_d[i].state = L3_MS_WAIT_REFILL;
        end
      end

      // Step 3: S3 alloc / refill free / independent FF stale_drop cleanup
      drop_stale = mshr_q[i].stale_drop &&
                   (((mshr_q[i].state == L3_MS_WAIT_REFILL) &&
                     !refill_in_pipe_q_fn(s3_q.v, s3_q.kind, s3_q.mshr_slot, s2_q.v, s2_q.kind, s2_q.mshr_slot,
                                          s1_q.v, s1_q.kind, s1_q.mshr_slot, L3_MSHR_W'(i))) ||
                    ((mshr_q[i].state == L3_MS_WAIT_AR) && !(dn_ar_cur_v && (dn_ar_cur_slot == L3_MSHR_W'(i)))));
      if (s3_mshr_alloc_v && (s3_mshr_alloc_idx == L3_MSHR_W'(i))) begin
        mshr_d[i] = s3_mshr_alloc_val;
      end else if ((s3_mshr_free_v && (s3_mshr_free_idx == L3_MSHR_W'(i))) || drop_stale) begin
        mshr_d[i] = '0;
      end

      // Step 4: S0 disjoint field updates
      if (win_wr && c_wr_stale && (c_wr_ms_idx == L3_MSHR_W'(i))) begin
        mshr_d[i].stale_drop = 1'b1;
      end else if (win_rd && c_rd_merge && (c_rd_ms_idx == L3_MSHR_W'(i))) begin
        if (mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 3'd0)) mshr_d[i].is_pf = 1'b0;
        mshr_d[i].w_id[mshr_q[i].waiter_cnt[1:0]]  = rd_q_q[rd_head_q].up_id;
        mshr_d[i].w_len[mshr_q[i].waiter_cnt[1:0]] = rd_q_q[rd_head_q].len;
        mshr_d[i].waiter_cnt                       = mshr_q[i].waiter_cnt + 3'd1;
      end
    end

    for (int v = 0; v < L3_VQD_N; v++) begin
      vqd_d[v]       = vqd_q[v];
      vqd_wdata_d[v] = vqd_wdata_q[v];
      vqd_strb_d[v]  = vqd_strb_q[v];

      // Step 2: Downstream W_last / B handshakes
      if (dn_w_last_hs && (dn_w_slot == L3_VQD_W'(v))) begin
        vqd_d[v].state = L3_VQ_WAIT_B;
      end
      if (dn_b_hs && (dn_b_slot == L3_VQD_W'(v))) begin
        vqd_d[v] = '0;
      end

      // Step 3: 2-cycle 4-quadrant eviction victim data capture (post-FF dp3_qdata_q) & S3 alloc
      if (ev_cap2_v_q && (ev_cap2_vqd_slot_q == L3_VQD_W'(v))) begin
        vqd_d[v].state = L3_VQ_WAIT_AW;
        vqd_wdata_d[v] = dp3_qdata_q[ev_cap2_quad_q];
      end
      if (s3_vqd_alloc_v && (s3_vqd_alloc_idx == L3_VQD_W'(v))) begin
        vqd_d[v]       = s3_vqd_alloc_val;
        vqd_wdata_d[v] = s3_vqd_alloc_wdata;
        vqd_strb_d[v]  = s3_vqd_alloc_strb;
      end
    end
  end

  // =========================================================================
  // Step 5: Queue Pop + Push (zero-shift ring buffers, WR_PORTS=1 each)
  // =========================================================================
  logic                 wr_do_push, rd_do_push, pf_do_push;
  logic [2:0]           wr_head_d, wr_tail_d;
  logic [L3_WRQ_N-1:0]  wr_v_d;
  logic [3:0]           wr_cnt_p, wr_cnt_d;
  logic [2:0]           rd_head_d, rd_tail_d;
  logic [3:0]           rd_cnt_p, rd_cnt_d;
  logic [2:0]           pf_head_d, pf_tail_d;
  logic [L3_PFQ_N-1:0]  pf_v_d;
  logic [3:0]           pf_cnt_p, pf_cnt_d;

  always_comb begin
    logic pf_dup;
    wr_cnt_p   = pop_wr ? (wr_cnt_q - 4'd1) : wr_cnt_q;
    wr_head_d  = pop_wr ? (wr_head_q + 3'd1) : wr_head_q;
    wr_do_push = wr_push_v && (wr_cnt_p < 4'(L3_WRQ_N));
    wr_tail_d  = wr_do_push ? (wr_tail_q + 3'd1) : wr_tail_q;
    wr_cnt_d   = wr_do_push ? (wr_cnt_p + 4'd1) : wr_cnt_p;
    wr_v_d     = wr_v_q;
    if (pop_wr)     wr_v_d[wr_head_q] = 1'b0;
    if (wr_do_push) wr_v_d[wr_tail_q] = 1'b1;

    rd_cnt_p   = pop_rd ? (rd_cnt_q - 4'd1) : rd_cnt_q;
    rd_head_d  = pop_rd ? (rd_head_q + 3'd1) : rd_head_q;
    rd_do_push = rd_push_v && (rd_cnt_p < 4'(L3_RDQ_N));
    rd_tail_d  = rd_do_push ? (rd_tail_q + 3'd1) : rd_tail_q;
    rd_cnt_d   = rd_do_push ? (rd_cnt_p + 4'd1) : rd_cnt_p;

    pf_dup = 1'b0;
    for (int i = 0; i < L3_PFQ_N; i++) begin
      if (pf_v_q[i] && (pf_q_q[i] == pf_push_line)) pf_dup = 1'b1;
    end
    pf_cnt_p   = pop_pf ? (pf_cnt_q - 4'd1) : pf_cnt_q;
    pf_head_d  = pop_pf ? (pf_head_q + 3'd1) : pf_head_q;
    pf_do_push = pf_push_v && pf_q_has_room && !pf_dup;
    pf_tail_d  = pf_do_push ? (pf_tail_q + 3'd1) : pf_tail_q;
    pf_cnt_d   = pf_do_push ? (pf_cnt_p + 4'd1) : pf_cnt_p;
    pf_v_d     = pf_v_q;
    if (pop_pf)     pf_v_d[pf_head_q] = 1'b0;
    if (pf_do_push) pf_v_d[pf_tail_q] = 1'b1;
  end

  // =========================================================================
  // Data Macro Light Sleep (.LS) Hysteresis Controller (P1, 0-Cycle Wakeup)
  // =========================================================================
  logic data_active;
  always_comb begin
    logic any_mshr_wait_refill;
    any_mshr_wait_refill = 1'b0;
    for (int i = 0; i < L3_MSHR_N; i++) begin
      if (mshr_q[i].state == L3_MS_WAIT_REFILL) any_mshr_wait_refill = 1'b1;
    end
    data_active = rd_push_v || wr_push_v || pf_push_v || dn_r_hs ||
                  (rd_cnt_q != 4'd0) || (wr_cnt_q != 4'd0) || (pf_cnt_q != 4'd0) ||
                  s1_q.v || s2_q.v || s3_q.v ||
                  dp0_q.v || dp1_q.v || dp2_q.v || dp3_meta_q.v ||
                  dreq_re_q || dreq_we_q || (ev_st_q != L3_EV_IDLE) ||
                  ev_cap1_v_q || ev_cap2_v_q || any_mshr_wait_refill;
    if (data_active) begin
      data_idle_cnt_d = 6'd0;
      data_ls_d       = 1'b0;
    end else if (data_idle_cnt_q == 6'd63) begin
      data_idle_cnt_d = 6'd63;
      data_ls_d       = 1'b1;
    end else begin
      data_idle_cnt_d = data_idle_cnt_q + 6'd1;
      data_ls_d       = 1'b0;
    end
  end

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_head_q       <= 3'd0;
      rd_tail_q       <= 3'd0;
      rd_cnt_q        <= 4'd0;
      wr_head_q       <= 3'd0;
      wr_tail_q       <= 3'd0;
      wr_v_q          <= '0;
      wr_cnt_q        <= 4'd0;
      pf_head_q       <= 3'd0;
      pf_tail_q       <= 3'd0;
      pf_v_q          <= '0;
      pf_cnt_q        <= 4'd0;
      rout_head_q     <= 4'd0;
      rout_tail_q     <= 4'd0;
      rout_cnt_q      <= 5'd0;
      rout_reg_v_q    <= 1'b0;
      dp_rout_cnt_q   <= 5'd0;
      s1_q            <= '0;
      s2_q            <= '0;
      s3_q            <= '0;
      s1_cap_v_q      <= 1'b0;
      s2_cap_v_q      <= 1'b0;
      tag_wr_v_q      <= 1'b0;
      tag_rd_hold_q   <= 1'b0;
      dp0_q           <= '0;
      dp1_q           <= '0;
      dp2_q           <= '0;
      dp3_meta_q      <= '0;
      dp4_q.v         <= 1'b0;
      data_rd_hold_q  <= 1'b0;
      ev_st_q         <= L3_EV_IDLE;
      ev_cap1_v_q     <= 1'b0;
      ev_cap1_rmw_q   <= 1'b0;
      ev_cap2_v_q     <= 1'b0;
      dreq_re_q       <= 1'b0;
      dreq_we_q       <= 1'b0;
      data_idle_cnt_q <= 6'd0;
      data_ls_q       <= 1'b0;
      for (int i = 0; i < L3_MSHR_N; i++) mshr_q[i] <= '0;
      for (int i = 0; i < L3_VQD_N;  i++) vqd_q[i]  <= '0;
    end else begin
      rd_head_q       <= rd_head_d;
      rd_tail_q       <= rd_tail_d;
      rd_cnt_q        <= rd_cnt_d;
      wr_head_q       <= wr_head_d;
      wr_tail_q       <= wr_tail_d;
      wr_v_q          <= wr_v_d;
      wr_cnt_q        <= wr_cnt_d;
      pf_head_q       <= pf_head_d;
      pf_tail_q       <= pf_tail_d;
      pf_v_q          <= pf_v_d;
      pf_cnt_q        <= pf_cnt_d;
      rout_head_q     <= rout_head_d;
      rout_tail_q     <= rout_tail_d;
      rout_cnt_q      <= rout_cnt_d;
      rout_reg_v_q    <= rout_reg_v_d;
      dp_rout_cnt_q   <= dp_rout_cnt_d;
      s1_q            <= s1_d;
      s2_q            <= s2_d;
      s3_q            <= s3_d;
      s1_cap_v_q      <= s1_cap_v_d;
      s2_cap_v_q      <= s2_cap_v_d;
      tag_wr_v_q      <= tag_wr_v_d;
      tag_rd_hold_q   <= tag_re;
      dp0_q           <= dp0_d;
      dp1_q           <= dp1_d;
      dp2_q           <= dp2_d;
      dp3_meta_q      <= dp3_meta_d;
      dp4_q.v         <= dp4_d.v;
      data_rd_hold_q  <= data_rd_hold_d;
      ev_st_q         <= ev_st_d;
      ev_cap1_v_q     <= ev_cap1_v_d;
      ev_cap1_rmw_q   <= ev_cap1_rmw_d;
      ev_cap2_v_q     <= ev_cap2_v_d;
      dreq_re_q       <= data_re;
      dreq_we_q       <= data_we;
      data_idle_cnt_q <= data_idle_cnt_d;
      data_ls_q       <= data_ls_d;
      for (int i = 0; i < L3_MSHR_N; i++) mshr_q[i] <= mshr_d[i];
      for (int i = 0; i < L3_VQD_N;  i++) vqd_q[i]  <= vqd_d[i];
    end
  end

  // Pure-FF ICG enables for wide 576b ev_wdata_q/ev_wstrb_q & 512b dreq_wdata_q (off s3_hit_any/vic_dirty!)
  logic ev_data_load_en, dreq_wdata_load_en;
  assign ev_data_load_en    = s3_exec && ((s3_q.kind == L3_OP_CACHE_WR) ||
                                          (s3_q.kind == L3_OP_BYPASS_WR) ||
                                          (s3_q.kind == L3_OP_REFILL));
  assign dreq_wdata_load_en = (ev_st_q == L3_EV_DO_WR) || (ev_st_q == L3_EV_RMW_WR) ||
                              (s3_exec && ((s3_q.kind == L3_OP_CACHE_WR) || (s3_q.kind == L3_OP_REFILL)));

  always_ff @(posedge clk) begin
    s1_cap_meta_q <= s1_cap_meta_d;
    s2_cap_meta_q <= s2_cap_meta_d;
    s3_meta_q     <= s3_meta_d;
    tag_wr_set_q  <= tag_wr_set_d;
    tag_wr_data_q <= tag_wr_data_d;
    if ((ev_st_d == L3_EV_WAIT_RD) || (ev_st_d == L3_EV_RMW_RD)) begin
      ev_set_q      <= ev_set_d;
      ev_way_q      <= ev_way_d;
      ev_vqd_slot_q <= ev_vqd_slot_d;
    end
    if (ev_data_load_en) begin
      ev_wdata_q <= ev_wdata_d;
      ev_wstrb_q <= ev_wstrb_d;
    end
    if (ev_cap1_v_d) begin
      ev_cap1_way_q      <= ev_cap1_way_d;
      ev_cap1_vqd_slot_q <= ev_cap1_vqd_slot_d;
    end
    if (ev_cap2_v_d) begin
      ev_cap2_quad_q     <= ev_cap2_quad_d;
      ev_cap2_vqd_slot_q <= ev_cap2_vqd_slot_d;
    end
    for (int q = 0; q < 4; q++) begin
      if (qcap_en[q]) dp3_qdata_q[q] <= qcap_data[q];
    end
    if (data_re || data_we) begin
      dreq_way_q  <= data_way;
      dreq_addr_q <= data_addr;
    end
    if (dp4_d.v) begin
      dp4_q.up_id <= dp4_d.up_id;
      dp4_q.len   <= dp4_d.len;
      dp4_q.data  <= dp4_d.data;
    end
    if (dreq_wdata_load_en) begin
      dreq_wdata_q <= data_wdata;
    end
    if (rout_do_pop) rout_reg_q <= rout_q_q[rout_head_q];
    if (rd_do_push) rd_q_q[rd_tail_q] <= rd_push_req;
    if (wr_do_push) wr_q_q[wr_tail_q] <= wr_push_req;
    if (pf_do_push) pf_q_q[pf_tail_q] <= pf_push_line;
    if (rout_dp_push) begin
      rout_q_q[rout_tail_q] <= '{id: dp4_q.up_id, len: dp4_q.len, beat: 1'b0, data: dp4_q.data};
    end
    for (int w = 0; w < L3_WAIT_N; w++) begin
      if (s3_refill_push_v && (3'(w) < s3_refill_wcnt)) begin
        rout_q_q[4'(rout_base_ref + 4'(w))] <= '{id: s3_refill_wid[w], len: s3_refill_wlen[w],
                                                 beat: 1'b0, data: s3_refill_data};
      end
    end
    for (int i = 0; i < L3_MSHR_N; i++) mshr_data_q[i] <= mshr_data_d[i];
    for (int i = 0; i < L3_VQD_N;  i++) begin
      vqd_wdata_q[i] <= vqd_wdata_d[i];
      vqd_strb_q[i]  <= vqd_strb_d[i];
    end
  end

`ifndef SYNTHESIS
  logic [4:0] dp_rout_chk;
  logic [3:0] ls_zero_hist_q;
  always_ff @(posedge clk) begin
    if (!rst_n) ls_zero_hist_q <= 4'b1111;
    else        ls_zero_hist_q <= {ls_zero_hist_q[2:0], !data_ls_q};
  end
  always_comb begin
    dp_rout_chk = {4'd0, dp0_q.v} + {4'd0, dp1_q.v} + {4'd0, dp2_q.v} +
                  {4'd0, dp3_meta_q.v} + {4'd0, dp4_q.v};
  end
  assert property (@(posedge clk) disable iff (!rst_n) dp_rout_cnt_q == dp_rout_chk);
  assert property (@(posedge clk) disable iff (!rst_n) !(dp2_q.v && ev_cap1_v_q));
  assert property (@(posedge clk) disable iff (!rst_n) !(dp3_meta_q.v && ev_cap2_v_q));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(s3_exec && (s3_q.kind == L3_OP_CACHE_WR)) || (&s3_q.strb));
  assert property (@(posedge clk) disable iff (!rst_n)
    (dreq_re_q || dreq_we_q) |-> (!data_ls_q && (&ls_zero_hist_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(s1_q.v && s1_q.kind == L3_OP_REFILL) ||
    ((s1_q.ref_wcnt == mshr_q[s1_q.mshr_slot].waiter_cnt) &&
     (s1_q.ref_need_vqd == (!mshr_q[s1_q.mshr_slot].stale_drop && !mshr_q[s1_q.mshr_slot].is_bypass))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(s2_q.v && s2_q.kind == L3_OP_REFILL) ||
    ((s2_q.ref_wcnt == mshr_q[s2_q.mshr_slot].waiter_cnt) &&
     (s2_q.ref_need_vqd == (!mshr_q[s2_q.mshr_slot].stale_drop && !mshr_q[s2_q.mshr_slot].is_bypass))));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(s3_q.v && s3_q.kind == L3_OP_REFILL) ||
    ((s3_q.ref_wcnt == mshr_q[s3_q.mshr_slot].waiter_cnt) &&
     (s3_q.ref_need_vqd == (!mshr_q[s3_q.mshr_slot].stale_drop && !mshr_q[s3_q.mshr_slot].is_bypass))));
`endif
endmodule
`default_nettype wire
