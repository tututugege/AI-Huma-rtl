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
// - 16-entry ring-buffer r_out_q with single-level parallel waiter write; registered *_cnt_q & AR/AW exported.
module l2_bank_ref
  import l2_pkg::*;
  import ttg_sram_pkg::SRAM_SWEEP_AW;
#(
  parameter logic [L2_BANK_W-1:0] BANK_ID = '0
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  // Egress pop (Step 1: bank r_out_q front -> up_r_q)
  input  logic                 egress_pop,
  output logic                 rout_valid,
  output l2_rout_t             rout_head,
  // Downstream DDR/L3 handshake events (Step 2) & registered active AR
  input  logic                 dn_ar_hs,
  input  logic [L2_MSHR_W-1:0] dn_ar_hs_slot,
  input  logic                 dn_ar_cur_v,
  input  logic [L2_MSHR_W-1:0] dn_ar_cur_slot,
  input  logic                 dn_r_hs,
  input  logic [L2_MSHR_W-1:0] dn_r_slot,
  input  logic [255:0]         dn_r_data,
  input  logic                 dn_w_last_hs,
  input  logic [L2_VQD_W-1:0]  dn_w_slot,
  input  logic                 dn_b_hs,
  input  logic [L2_VQD_W-1:0]  dn_b_slot,
  // MSHR / VQD views for downstream AR/AW arbitration (registered *_q state)
  output logic [L2_MSHR_N-1:0] mshr_ar_cand_ptw,
  output logic [L2_MSHR_N-1:0] mshr_ar_cand_dem,
  output logic [L2_MSHR_N-1:0] mshr_ar_cand_pf,
  output logic [31:0]          mshr_ar_addr  [L2_MSHR_N],
  output logic                 mshr_ar_len   [L2_MSHR_N],
  output logic                 mshr_ar_byp   [L2_MSHR_N],
  output logic [L2_VQD_N-1:0]  vqd_aw_cand,
  output logic [31:0]          vqd_aw_addr   [L2_VQD_N],
  output logic                 vqd_aw_len    [L2_VQD_N],
  output logic                 vqd_aw_byp    [L2_VQD_N],
  output logic                 vqd_q_byp     [L2_VQD_N],
  output logic [1:0]           vqd_byp_master[L2_VQD_N],
  output logic [3:0]           vqd_byp_id    [L2_VQD_N],
  output logic [511:0]         vqd_wdata_q   [L2_VQD_N],
  output logic [63:0]          vqd_strb_q    [L2_VQD_N],
  // Prefetcher events emitted this cycle (Steps 3 & 4 kept separate so l2_cache prioritizes all S3 > S4)
  output logic                 pf_s3_trig_v,
  output logic                 pf_s3_trig_pf,
  output logic                 pf_s3_trig_bop_pf,
  output logic [L2_LINE_W-1:0] pf_s3_trig_line,
  output logic [11:0]          pf_s3_trig_pch,
  output logic                 pf_s4_trig_v,
  output logic                 pf_s4_trig_pf,
  output logic                 pf_s4_trig_bop_pf,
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
    logic [31:0]          addr;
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
    logic [511:0] data;
  } dp_data_t;

  typedef struct packed {
    l2_mshr_st_e          state;
    logic [31:0]          addr;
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
    l2_vqd_st_e  state;
    logic [31:0] addr;
    logic        len;
    logic [1:0]  master;
    logic [3:0]  up_id;
    logic        is_bypass;
  } vqd_ctrl_t;

  // Zero-shift ring-buffer queues (head_q / tail_q / cnt_q; valid_q bitmap for wr_q hazard & pf_q dup)
  l2_rd_req_t            ptw_q_q  [L2_RDQ_N];
  logic [2:0]            ptw_head_q, ptw_tail_q;
  logic [3:0]            ptw_cnt_q;
  l2_rd_req_t            rd_q_q   [L2_RDQ_N];
  logic [2:0]            rd_head_q, rd_tail_q;
  logic [3:0]            rd_cnt_q;
  l2_wr_req_t            wr_q_q   [L2_WRQ_N];
  logic [1:0]            wr_head_q, wr_tail_q;
  logic [2:0]            wr_cnt_q;
  logic [L2_WRQ_N-1:0]   wr_valid_q;
  l2_pf_req_t            pf_q_q   [L2_PFQ_N];
  logic [2:0]            pf_head_q, pf_tail_q;
  logic [3:0]            pf_cnt_q;
  logic [L2_PFQ_N-1:0]   pf_valid_q;

  l2_rout_t   rout_q_q [L2_ROUT_N];
  logic [3:0] rout_head_q, rout_tail_q;
  logic [4:0] rout_cnt_q;

  // Pipelines, registered 1-entry tag_wr_q, 2-cycle Data read-hold & 3-cycle dirty eviction
  tag_pipe_t                  s1_q, s2_q;
  logic [L2_SET_META_W-1:0]   s2_meta_q;
  logic                       s1_hold_v_q;
  logic [L2_SET_META_W-1:0]   s1_hold_meta_q;

  logic                       tag_wr_v_q;
  logic [L2_SET_W-1:0]        tag_wr_set_q;
  logic [L2_SET_META_W-1:0]   tag_wr_data_q;

  dp_meta_t                   dp0_q, dp1_q;
  dp_data_t                   dp2_q;
  logic [1:0]                 dp_rout_cnt_q;
  logic                       data_rd_hold_q;
  l2_ev_st_e                  ev_st_q;
  logic [L2_SET_W-1:0]        ev_set_q;
  logic [L2_WAY_W-1:0]        ev_way_q;
  logic [L2_VQD_W-1:0]        ev_vqd_slot_q;
  logic [511:0]               ev_wdata_q;

  // MSHR & VQD state
  mshr_ctrl_t   mshr_q      [L2_MSHR_N];
  logic [511:0] mshr_data_q [L2_MSHR_N];
  vqd_ctrl_t    vqd_q       [L2_VQD_N];

  assign rout_valid    = (rout_cnt_q != 5'd0);
  assign rout_head     = rout_q_q[rout_head_q];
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
    .rdata (tag_rdata)
  );

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(tag_re && tag_we));
`endif

  logic                 data_re, data_we;
  logic [L2_WAY_W-1:0]  data_way;
  logic [L2_SET_W-1:0]  data_addr;
  logic [511:0]         data_wdata;
  logic [511:0]         data_rdata [L2_WAYS];

  for (genvar w = 0; w < L2_WAYS; w++) begin : g_dway
    logic we_w, re_w;
    assign we_w = data_we && (data_way == L2_WAY_W'(w));
    assign re_w = data_re && (data_way == L2_WAY_W'(w));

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
      .rdata (data_rdata[w])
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
  // Downstream AR / AW Candidates (Pure Registered *_q State — Decoupled!)
  // =========================================================================
  always_comb begin
    for (int i = 0; i < L2_MSHR_N; i++) begin
      logic in_vqd, is_pure_pf, elig, just_hs;
      in_vqd = 1'b0;
      for (int v = 0; v < L2_VQD_N; v++) begin
        if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[31:6] == mshr_q[i].addr[31:6])) in_vqd = 1'b1;
      end
      just_hs    = dn_ar_hs && (dn_ar_hs_slot == L2_MSHR_W'(i));
      is_pure_pf = mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 4'd0);
      elig       = (mshr_q[i].state == MS_WAIT_AR) && !mshr_q[i].stale_drop && !just_hs && !in_vqd;
      mshr_ar_cand_ptw[i] = elig && mshr_q[i].is_ptw;
      mshr_ar_cand_dem[i] = elig && !mshr_q[i].is_ptw && !is_pure_pf;
      mshr_ar_cand_pf[i]  = elig && is_pure_pf;
      mshr_ar_addr[i]     = mshr_q[i].addr;
      mshr_ar_len[i]      = mshr_q[i].len;
      mshr_ar_byp[i]      = mshr_q[i].is_bypass;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      logic blk_mshr, just_wlast;
      blk_mshr = 1'b0;
      for (int i = 0; i < L2_MSHR_N; i++) begin
        if ((mshr_q[i].state == MS_WAIT_R || mshr_q[i].state == MS_WAIT_REFILL) &&
            (mshr_q[i].addr[31:6] == vqd_q[v].addr[31:6])) blk_mshr = 1'b1;
      end
      just_wlast        = dn_w_last_hs && (dn_w_slot == L2_VQD_W'(v));
      vqd_aw_cand[v]    = (vqd_q[v].state == VQ_WAIT_AW) && !just_wlast && !blk_mshr;
      vqd_aw_addr[v]    = vqd_q[v].addr;
      vqd_aw_len[v]     = vqd_q[v].len;
      vqd_aw_byp[v]     = vqd_q[v].is_bypass;
      vqd_q_byp[v]      = vqd_q[v].is_bypass;
      vqd_byp_master[v] = vqd_q[v].master;
      vqd_byp_id[v]     = vqd_q[v].up_id;
    end
  end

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
  assign s2_meta_eff = (tag_wr_v_q && (s2_set == tag_wr_set_q)) ? tag_wr_data_q : s2_meta_q;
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

  logic [L2_WAYS-1:0]  s2_hit_vec;
  logic                s2_hit_any;
  logic [L2_WAY_W-1:0] s2_hit_way, s2_vic_way;

  // Local copy of removed baseline l2_pkg::l2_srrip_victim for golden reference comparison
  function automatic logic [L2_WAY_W-1:0] ref_srrip_victim(
    input l2_way_meta_t ways [L2_WAYS]
  );
    logic                has_inv;
    logic [L2_WAY_W-1:0] inv_w;
    logic [1:0]          max_r;
    logic [L2_WAY_W-1:0] vic;
    has_inv = 1'b0;
    inv_w   = '0;
    for (int w = L2_WAYS - 1; w >= 0; w--) begin
      if (!ways[w].v) begin
        has_inv = 1'b1;
        inv_w   = L2_WAY_W'(w);
      end
    end
    max_r = 2'd0;
    vic   = '0;
    for (int w = 0; w < L2_WAYS; w++) begin
      if (ways[w].rrpv > max_r) begin
        max_r = ways[w].rrpv;
        vic   = L2_WAY_W'(w);
      end
    end
    return has_inv ? inv_w : vic;
  endfunction

  always_comb begin
    s2_hit_vec = '0;
    s2_hit_way = '0;
    for (int w = L2_WAYS - 1; w >= 0; w--) begin
      if (s2_ways[w].v && (s2_ways[w].tag == s2_tag)) begin
        s2_hit_vec[w] = 1'b1;
        s2_hit_way    = L2_WAY_W'(w);
      end
    end
    s2_hit_any = |s2_hit_vec;
    s2_vic_way = ref_srrip_victim(s2_ways);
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

  function automatic logic [L2_SET_META_W-1:0] pack_srrip_insert(
    input l2_way_meta_t        base_w [L2_WAYS],
    input logic [L2_WAY_W-1:0] way,
    input l2_way_meta_t        new_w
  );
    logic [1:0] max_r, add_r;
    l2_way_meta_t tmp [L2_WAYS];
    logic [L2_SET_META_W-1:0] out_v;
    max_r = 2'd0;
    for (int w = 0; w < L2_WAYS; w++) begin
      if (base_w[w].rrpv > max_r) max_r = base_w[w].rrpv;
    end
    add_r = 2'd3 - max_r;
    for (int w = 0; w < L2_WAYS; w++) begin
      tmp[w] = base_w[w];
      tmp[w].rrpv = base_w[w].rrpv + add_r;
    end
    tmp[way] = new_w;
    tmp[way].rrpv = 2'd2;
    for (int w = 0; w < L2_WAYS; w++) begin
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

  logic                     s3_trig_v, s3_trig_pf, s3_trig_bop_pf;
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

    // 2-cycle Data SRAM read capture: dp0 -> dp1 -> dp2 (captures data_rdata[dp1_q.way])
    dp1_d = dp0_q;
    dp2_d = '0;
    if (dp1_q.v) begin
      dp2_d.v      = 1'b1;
      dp2_d.master = dp1_q.master;
      dp2_d.id     = dp1_q.id;
      dp2_d.data   = dp1_q.is_bypass ? (data_rdata[dp1_q.way] >> {dp1_q.addr_off, 3'b000})
                                     : data_rdata[dp1_q.way];
    end
    dp0_d = '0;

    // Defaults
    s2_tag_wr_en   = 1'b0;
    s2_tag_wr_set  = s2_set;
    s2_tag_wr_data = s2_meta_eff;

    data_re        = 1'b0;
    data_we        = (ev_st_q == L2_EV_DO_WR);
    data_way       = ev_way_q;
    data_addr      = ev_set_q;
    data_wdata     = ev_wdata_q;
    data_rd_hold_d = 1'b0;

    ev_st_d        = (ev_st_q == L2_EV_WAIT_RD) ? L2_EV_DO_WR : L2_EV_IDLE;
    ev_set_d       = ev_set_q;
    ev_way_d       = ev_way_q;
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
    s3_trig_bop_pf = 1'b0;
    s3_trig_line   = '0;
    s3_trig_pch    = 12'd0;
    pf_fill_v      = 1'b0;
    pf_fill_pf     = 1'b0;
    pf_fill_line   = '0;
    pf_evict_v     = 1'b0;
    pf_evict_line  = '0;
    pf_bingo_sent  = 1'b0;

    for (int w = 0; w < L2_WAYS; w++) nw[w] = s2_ways[w];
    vic_v     = s2_ways[s2_vic_way].v;
    vic_dirty = s2_ways[s2_vic_way].d;
    vic_line  = {s2_ways[s2_vic_way].tag, s2_set, BANK_ID};

    if (s2_exec) begin
      case (s2_q.kind)
        OP_PTW_RD, OP_DEMAND_RD: begin
          if (s2_hit_any) begin
            nw[s2_hit_way].rrpv = 2'd0;
            if (s2_ways[s2_hit_way].pf) begin
              nw[s2_hit_way].pf       = 1'b0;
              nw[s2_hit_way].pf_bingo = 1'b0;
              if (s2_q.master == 2'(L2_M_DCACHE_R)) begin
                s3_trig_v      = 1'b1;
                s3_trig_pf     = s2_ways[s2_hit_way].pf_bingo;
                s3_trig_bop_pf = !s2_ways[s2_hit_way].pf_bingo;
                s3_trig_line   = s2_q.addr[31:6];
                s3_trig_pch    = s2_q.pc_hash;
              end
            end
            s2_tag_wr_en   = 1'b1;
            s2_tag_wr_data = pack_ways(nw);
            data_re        = 1'b1;
            data_way       = s2_hit_way;
            data_addr      = s2_set;
            data_rd_hold_d = 1'b1;
            dp0_d          = '{v: 1'b1, master: s2_q.master, id: s2_q.id,
                               is_bypass: 1'b0, addr_off: s2_q.addr[5:0], way: s2_hit_way};
          end else begin
            if (s2_q.master == 2'(L2_M_DCACHE_R)) begin
              s3_trig_v      = 1'b1;
              s3_trig_pf     = 1'b0;
              s3_trig_bop_pf = 1'b0;
              s3_trig_line   = s2_q.addr[31:6];
              s3_trig_pch    = s2_q.pc_hash;
            end
            s3_mshr_alloc_v               = 1'b1;
            s3_mshr_alloc_val.state       = MS_WAIT_AR;
            s3_mshr_alloc_val.addr        = {s2_q.addr[31:6], 6'd0};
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
            data_way       = s2_hit_way;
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
            s3_mshr_alloc_val.addr          = {s2_q.addr[31:6], 6'd0};
            s3_mshr_alloc_val.len           = 1'b1;
            s3_mshr_alloc_val.is_pf         = 1'b1;
            s3_mshr_alloc_val.pf_from_bingo = s2_q.from_bingo;
            s3_mshr_alloc_val.waiter_cnt    = 4'd0;
          end
        end

        OP_CACHE_WR: begin
          s2_tag_wr_en = 1'b1;
          if (s2_hit_any) begin
            nw[s2_hit_way].d        = 1'b1;
            nw[s2_hit_way].pf       = 1'b0;
            nw[s2_hit_way].pf_bingo = 1'b0;
            nw[s2_hit_way].rrpv     = 2'd0;
            s2_tag_wr_data = pack_ways(nw);
            data_we        = 1'b1;
            data_way       = s2_hit_way;
            data_addr      = s2_set;
            data_wdata     = s2_q.wdata;
          end else begin
            ins_w          = '{v: 1'b1, d: 1'b1, pf: 1'b0, pf_bingo: 1'b0, tag: s2_tag, rrpv: 2'd2};
            s2_tag_wr_data = pack_srrip_insert(s2_ways, s2_vic_way, ins_w);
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
              data_way          = s2_vic_way;
              data_addr         = s2_set;
              ev_st_d           = L2_EV_WAIT_RD;
              ev_set_d          = s2_set;
              ev_way_d          = s2_vic_way;
              ev_vqd_slot_d     = free_vqd_q_idx;
              ev_wdata_d        = s2_q.wdata;
            end else begin
              data_we    = 1'b1;
              data_way   = s2_vic_way;
              data_addr  = s2_set;
              data_wdata = s2_q.wdata;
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
                nw[s2_hit_way].rrpv = 2'd0;
                s2_tag_wr_data = pack_ways(nw);
                if (!s2_ways[s2_hit_way].d) begin
                  data_we    = 1'b1;
                  data_way   = s2_hit_way;
                  data_addr  = s2_set;
                  data_wdata = ms_d;
                end
              end else begin
                pure_pf = mshr_q[s2_q.mshr_slot].is_pf && (mshr_q[s2_q.mshr_slot].waiter_cnt == 4'd0);
                ins_w   = '{v: 1'b1, d: 1'b0, pf: pure_pf,
                            pf_bingo: (pure_pf && mshr_q[s2_q.mshr_slot].pf_from_bingo),
                            tag: s2_tag, rrpv: 2'd2};
                s2_tag_wr_data = pack_srrip_insert(s2_ways, s2_vic_way, ins_w);
                pf_fill_v      = 1'b1;
                pf_fill_pf     = pure_pf && !mshr_q[s2_q.mshr_slot].pf_from_bingo;
                pf_fill_line   = mshr_q[s2_q.mshr_slot].addr[31:6];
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
                  data_way          = s2_vic_way;
                  data_addr         = s2_set;
                  ev_st_d           = L2_EV_WAIT_RD;
                  ev_set_d          = s2_set;
                  ev_way_d          = s2_vic_way;
                  ev_vqd_slot_d     = free_vqd_q_idx;
                  ev_wdata_d        = ms_d;
                end else begin
                  data_we    = 1'b1;
                  data_way   = s2_vic_way;
                  data_addr  = s2_set;
                  data_wdata = ms_d;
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
  l2_rout_t   rout_d [L2_ROUT_N];
  logic [3:0] rout_head_d, rout_tail_d;
  logic [4:0] rout_cnt_d;

  always_comb begin
    logic       do_pop;
    logic [3:0] base_ref;
    logic [4:0] push_cnt;

    do_pop   = egress_pop && (rout_cnt_q != 5'd0);
    base_ref = rout_tail_q + {3'd0, dp2_q.v};
    push_cnt = {4'd0, dp2_q.v} + (s3_refill_push_v ? {1'b0, s3_refill_wcnt} : 5'd0);

    rout_head_d = do_pop ? (rout_head_q + 4'd1) : rout_head_q;
    rout_tail_d = rout_tail_q + push_cnt[3:0];
    rout_cnt_d  = rout_cnt_q - {4'd0, do_pop} + push_cnt;

    for (int i = 0; i < L2_ROUT_N; i++) begin
      logic [3:0] rel;
      rout_d[i] = rout_q_q[i];
      rel       = 4'(i) - base_ref;
      if (dp2_q.v && (4'(i) == rout_tail_q)) begin
        rout_d[i] = '{master: dp2_q.master, id: dp2_q.id, data: dp2_q.data};
      end else if (s3_refill_push_v && (rel < s3_refill_wcnt)) begin
        rout_d[i] = '{master: s3_refill_wmaster[rel[2:0]],
                      id: s3_refill_wid[rel[2:0]],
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
  logic [3:0] avail_mshr, avail_vqd;
  logic [4:0] tp_rout_c, dp_rout_c, used_rout_c, avail_rout;

  always_comb begin
    tp_mshr_c = 4'd0; tp_pf_c = 4'd0; tp_vqd_c = 4'd0; tp_rout_c = 5'd0;
    for (int k = 0; k < 2; k++) begin
      logic       pv, p_need_vqd;
      l2_op_e     pk;
      logic [3:0] p_wcnt;
      pv         = (k == 0) ? s2_q.v            : s1_q.v;
      pk         = (k == 0) ? s2_q.kind         : s1_q.kind;
      p_wcnt     = (k == 0) ? s2_q.ref_wcnt     : s1_q.ref_wcnt;
      p_need_vqd = (k == 0) ? s2_q.ref_need_vqd : s1_q.ref_need_vqd;
      if (pv) begin
        if ((pk == OP_DEMAND_RD) || (pk == OP_PTW_RD) || (pk == OP_BYPASS_RD)) begin
          tp_mshr_c = tp_mshr_c + 4'd1;
          tp_rout_c = tp_rout_c + 5'd1;
        end else if (pk == OP_PREFETCH) begin
          tp_mshr_c = tp_mshr_c + 4'd1;
          tp_pf_c   = tp_pf_c + 4'd1;
        end else if ((pk == OP_CACHE_WR) || (pk == OP_BYPASS_WR)) begin
          tp_vqd_c  = tp_vqd_c + 4'd1;
        end else if (pk == OP_REFILL) begin
          if (p_need_vqd) tp_vqd_c = tp_vqd_c + 4'd1;
          tp_rout_c = tp_rout_c + {1'b0, p_wcnt};
        end
      end
    end
    free_mshr_c = 4'd0; inf_pf_c = 4'd0;
    for (int i = 0; i < L2_MSHR_N; i++) begin
      if (mshr_q[i].state == MS_FREE) free_mshr_c = free_mshr_c + 4'd1;
      if ((mshr_q[i].state != MS_FREE) && mshr_q[i].is_pf &&
          (mshr_q[i].waiter_cnt == 4'd0) && !mshr_q[i].stale_drop) inf_pf_c = inf_pf_c + 4'd1;
    end
    free_vqd_c = 4'd0;
    for (int i = 0; i < L2_VQD_N; i++) begin
      if (vqd_q[i].state == VQ_FREE) free_vqd_c = free_vqd_c + 4'd1;
    end
    dp_rout_c   = {3'd0, dp_rout_cnt_q};
    avail_mshr  = (free_mshr_c > tp_mshr_c) ? (free_mshr_c - tp_mshr_c) : 4'd0;
    avail_vqd   = (free_vqd_c  > tp_vqd_c)  ? (free_vqd_c  - tp_vqd_c)  : 4'd0;
    used_rout_c = rout_cnt_q + dp_rout_c + tp_rout_c;
    avail_rout  = (5'(L2_ROUT_N) > used_rout_c) ? (5'(L2_ROUT_N) - used_rout_c) : 5'd0;
  end

  // Ring-buffer head entries
  l2_wr_req_t wr_head_e;
  l2_rd_req_t ptw_head_e, rd_head_e;
  l2_pf_req_t pf_head_e;
  assign wr_head_e  = wr_q_q[wr_head_q];
  assign ptw_head_e = ptw_q_q[ptw_head_q];
  assign rd_head_e  = rd_q_q[rd_head_q];
  assign pf_head_e  = pf_q_q[pf_head_q];

  // Parallel 5-way candidate evaluation (all reading *_q only!)
  logic                 c_ref_v, c_wr_v, c_ptw_v, c_rd_v, c_pf_v;
  logic [L2_MSHR_W-1:0] c_ref_slot;
  logic                 c_wr_stale;
  logic [L2_MSHR_W-1:0] c_wr_ms_idx;
  logic                 c_ptw_merge, c_rd_merge;
  logic [L2_MSHR_W-1:0] c_ptw_ms_idx, c_rd_ms_idx;
  logic                 c_pf_drop;

  always_comb begin
    logic [L2_LINE_W-1:0] wln, pln, rln, fln;
    logic [L2_SET_W-1:0]  wset, pset, rset, fset;
    logic                 in_vqd, ms_hit, haz;
    logic [L2_MSHR_W-1:0] ms_idx;

    // Candidate 1: Refill
    c_ref_v    = 1'b0;
    c_ref_slot = '0;
    for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
      logic ok_i;
      ok_i = tag_avail && (mshr_q[i].state == MS_WAIT_REFILL) && !mshr_q[i].stale_drop &&
             !refill_in_pipe_q_fn(s2_q.v, s2_q.kind, s2_q.mshr_slot,
                                  s1_q.v, s1_q.kind, s1_q.mshr_slot, L2_MSHR_W'(i)) &&
             (avail_rout >= {1'b0, mshr_q[i].waiter_cnt}) &&
             (mshr_q[i].is_bypass ||
              (!in_pipe_q_fn(s2_q.v, s2_q.addr[31:6], s1_q.v, s1_q.addr[31:6],
                             mshr_q[i].addr[31:6]) && (avail_vqd >= 4'd1)));
      if (ok_i) begin
        c_ref_v    = 1'b1;
        c_ref_slot = L2_MSHR_W'(i);
      end
    end

    // Candidate 2: Write (wr_head_e)
    wln         = wr_head_e.addr[31:6];
    wset        = l2_set_of(wr_head_e.addr);
    in_vqd      = 1'b0;
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[31:6] == wln)) in_vqd = 1'b1;
    end
    ms_hit = 1'b0; ms_idx = '0;
    for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
      if ((mshr_q[i].state != MS_FREE) && !mshr_q[i].stale_drop && (mshr_q[i].addr[31:6] == wln)) begin
        ms_hit = 1'b1;
        ms_idx = L2_MSHR_W'(i);
      end
    end
    c_wr_ms_idx = ms_idx;
    c_wr_stale  = ms_hit && !wr_head_e.is_bypass && mshr_q[ms_idx].is_pf && (mshr_q[ms_idx].waiter_cnt == 4'd0);
    c_wr_v      = tag_avail && (wr_cnt_q != 3'd0) &&
                  !in_pipe_q_fn(s2_q.v, s2_q.addr[31:6], s1_q.v, s1_q.addr[31:6], wln) &&
                  (wr_head_e.is_bypass ||
                   !evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, wset)) &&
                  !in_vqd && (avail_vqd >= 4'd1) &&
                  (!ms_hit || c_wr_stale);

    // Candidate 3: PTW Read (ptw_head_e)
    pln  = ptw_head_e.addr[31:6];
    pset = l2_set_of(ptw_head_e.addr);
    haz  = in_pipe_q_fn(s2_q.v, s2_q.addr[31:6], s1_q.v, s1_q.addr[31:6], pln) ||
           evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, pset);
    for (int w = 0; w < L2_WRQ_N; w++) begin
      if (wr_valid_q[w] && (wr_q_q[w].addr[31:6] == pln)) haz = 1'b1;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[31:6] == pln)) haz = 1'b1;
    end
    ms_hit = 1'b0; ms_idx = '0;
    for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
      if ((mshr_q[i].state != MS_FREE) && !mshr_q[i].stale_drop && (mshr_q[i].addr[31:6] == pln)) begin
        ms_hit = 1'b1;
        ms_idx = L2_MSHR_W'(i);
      end
    end
    c_ptw_ms_idx = ms_idx;
    c_ptw_merge  = ms_hit && !ptw_head_e.is_bypass && !mshr_q[ms_idx].is_bypass &&
                   (mshr_q[ms_idx].waiter_cnt < 4'(L2_WAIT_N)) &&
                   !refill_in_pipe_q_fn(s2_q.v, s2_q.kind, s2_q.mshr_slot, s1_q.v, s1_q.kind, s1_q.mshr_slot, ms_idx);
    c_ptw_v      = tag_avail && (ptw_cnt_q != 4'd0) && !haz &&
                   (c_ptw_merge || (!ms_hit && (avail_mshr >= 4'd1) && (avail_rout >= 5'd1)));

    // Candidate 4: Demand / Bypass Read (rd_head_e)
    rln  = rd_head_e.addr[31:6];
    rset = l2_set_of(rd_head_e.addr);
    haz  = in_pipe_q_fn(s2_q.v, s2_q.addr[31:6], s1_q.v, s1_q.addr[31:6], rln) ||
           evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, rset);
    for (int w = 0; w < L2_WRQ_N; w++) begin
      if (wr_valid_q[w] && (wr_q_q[w].addr[31:6] == rln)) haz = 1'b1;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[31:6] == rln)) haz = 1'b1;
    end
    ms_hit = 1'b0; ms_idx = '0;
    for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
      if ((mshr_q[i].state != MS_FREE) && !mshr_q[i].stale_drop && (mshr_q[i].addr[31:6] == rln)) begin
        ms_hit = 1'b1;
        ms_idx = L2_MSHR_W'(i);
      end
    end
    c_rd_ms_idx = ms_idx;
    c_rd_merge  = ms_hit && !rd_head_e.is_bypass && !mshr_q[ms_idx].is_bypass &&
                  (mshr_q[ms_idx].waiter_cnt < 4'(L2_WAIT_N)) &&
                  !refill_in_pipe_q_fn(s2_q.v, s2_q.kind, s2_q.mshr_slot, s1_q.v, s1_q.kind, s1_q.mshr_slot, ms_idx);
    c_rd_v      = tag_avail && (rd_cnt_q != 4'd0) && !haz &&
                  (c_rd_merge || (!ms_hit && (avail_mshr >= 4'(1 + L2_PTW_RES)) && (avail_rout >= 5'd1)));

    // Candidate 5: Prefetch (pf_head_e, only when demand queues are empty)
    fln       = pf_head_e.line;
    fset      = l2_set_of({fln, 6'd0});
    c_pf_drop = in_pipe_q_fn(s2_q.v, s2_q.addr[31:6], s1_q.v, s1_q.addr[31:6], fln);
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((vqd_q[v].state != VQ_FREE) && (vqd_q[v].addr[31:6] == fln)) c_pf_drop = 1'b1;
    end
    for (int i = 0; i < L2_MSHR_N; i++) begin
      if ((mshr_q[i].state != MS_FREE) && (mshr_q[i].addr[31:6] == fln)) c_pf_drop = 1'b1;
    end
    c_pf_v = tag_avail && (pf_cnt_q != 4'd0) &&
             (ptw_cnt_q == 4'd0) && (rd_cnt_q == 4'd0) && (wr_cnt_q == 3'd0) &&
             (c_pf_drop || (!evict_set_haz_q_fn(s2_q.v, s2_q.kind, s2_set, s1_q.v, s1_q.kind, s1_set, fset) &&
                            (avail_mshr > 4'(L2_PF_RES + L2_PTW_RES)) &&
                            ((inf_pf_c + tp_pf_c) < 4'(L2_PF_MAX_INF))));
  end

  // Flat 5:1 Priority Mux
  logic win_ref, win_wr, win_ptw, win_rd, win_pf;
  assign win_ref = c_ref_v;
  assign win_wr  = !c_ref_v && c_wr_v;
  assign win_ptw = !c_ref_v && !c_wr_v && c_ptw_v;
  assign win_rd  = !c_ref_v && !c_wr_v && !c_ptw_v && c_rd_v;
  assign win_pf  = !c_ref_v && !c_wr_v && !c_ptw_v && !c_rd_v && c_pf_v;

  tag_pipe_t            s1_d;
  logic                 pop_wr, pop_ptw, pop_rd, pop_pf;
  logic                 s4_trig_v, s4_trig_pf, s4_trig_bop_pf;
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

    s4_trig_v      = 1'b0;
    s4_trig_pf     = 1'b0;
    s4_trig_bop_pf = 1'b0;
    s4_trig_line   = '0;
    s4_trig_pch    = 12'd0;

    if (win_ref) begin
      s1_d              = '0;
      s1_d.v            = 1'b1;
      s1_d.kind         = OP_REFILL;
      s1_d.addr         = mshr_q[c_ref_slot].addr;
      s1_d.mshr_slot    = c_ref_slot;
      s1_d.ref_wcnt     = mshr_q[c_ref_slot].waiter_cnt;
      s1_d.ref_need_vqd = !mshr_q[c_ref_slot].stale_drop && !mshr_q[c_ref_slot].is_bypass;
      tag_re            = !mshr_q[c_ref_slot].is_bypass;
      tag_rset          = l2_set_of(mshr_q[c_ref_slot].addr);
    end else if (win_wr) begin
      s1_d     = '{v: 1'b1, kind: (wr_head_e.is_bypass ? OP_BYPASS_WR : OP_CACHE_WR),
                   master: wr_head_e.master, addr: wr_head_e.addr, total_size: wr_head_e.total_size,
                   id: wr_head_e.id, pc_hash: 12'd0, mshr_slot: '0, ref_wcnt: 4'd0, ref_need_vqd: 1'b0,
                   from_bingo: 1'b0, wdata: wr_head_e.wdata, strb: wr_head_e.strb};
      tag_re   = 1'b1;
      tag_rset = l2_set_of(wr_head_e.addr);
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
        if (mshr_q[c_rd_ms_idx].is_pf && (mshr_q[c_rd_ms_idx].waiter_cnt == 4'd0) &&
            (rd_head_e.master == 2'(L2_M_DCACHE_R))) begin
          s4_trig_v      = 1'b1;
          s4_trig_pf     = mshr_q[c_rd_ms_idx].pf_from_bingo;
          s4_trig_bop_pf = !mshr_q[c_rd_ms_idx].pf_from_bingo;
          s4_trig_line   = rd_head_e.addr[31:6];
          s4_trig_pch    = rd_head_e.pc_hash;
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
                   (((mshr_q[i].state == MS_WAIT_REFILL) &&
                     !refill_in_pipe_q_fn(s2_q.v, s2_q.kind, s2_q.mshr_slot,
                                          s1_q.v, s1_q.kind, s1_q.mshr_slot, L2_MSHR_W'(i))) ||
                    ((mshr_q[i].state == MS_WAIT_AR) && !(dn_ar_cur_v && (dn_ar_cur_slot == L2_MSHR_W'(i)))));
      if (s3_mshr_alloc_v && (s3_mshr_alloc_idx == L2_MSHR_W'(i))) begin
        mshr_d[i] = s3_mshr_alloc_val;
      end else if ((s3_mshr_free_v && (s3_mshr_free_idx == L2_MSHR_W'(i))) || drop_stale) begin
        mshr_d[i] = '0;
      end

      // Step 4: S0 disjoint field updates (stale_drop or waiter merge on existing non-stale slot)
      if (win_wr && c_wr_stale && (c_wr_ms_idx == L2_MSHR_W'(i))) begin
        mshr_d[i].stale_drop = 1'b1;
      end else if (win_ptw && c_ptw_merge && (c_ptw_ms_idx == L2_MSHR_W'(i))) begin
        if (mshr_q[i].is_pf && (mshr_q[i].waiter_cnt == 4'd0)) mshr_d[i].is_pf = 1'b0;
        mshr_d[i].is_ptw                             = 1'b1;
        mshr_d[i].w_master[mshr_q[i].waiter_cnt[2:0]] = ptw_head_e.master;
        mshr_d[i].w_id[mshr_q[i].waiter_cnt[2:0]]     = ptw_head_e.id;
        mshr_d[i].waiter_cnt                         = mshr_q[i].waiter_cnt + 4'd1;
      end else if (win_rd && c_rd_merge && (c_rd_ms_idx == L2_MSHR_W'(i))) begin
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

  assign pf_s3_trig_v      = s3_trig_v;
  assign pf_s3_trig_pf     = s3_trig_pf;
  assign pf_s3_trig_bop_pf = s3_trig_bop_pf;
  assign pf_s3_trig_line   = s3_trig_line;
  assign pf_s3_trig_pch    = s3_trig_pch;
  assign pf_s4_trig_v      = s4_trig_v;
  assign pf_s4_trig_pf     = s4_trig_pf;
  assign pf_s4_trig_bop_pf = s4_trig_bop_pf;
  assign pf_s4_trig_line   = s4_trig_line;
  assign pf_s4_trig_pch    = s4_trig_pch;

  // =========================================================================
  // Step 5 & Step 6: Zero-Shift Ring-Buffer Queue Pop + Push
  // =========================================================================
  l2_rd_req_t          ptw_d [L2_RDQ_N];
  logic [2:0]          ptw_head_d, ptw_tail_d;
  logic [3:0]          ptw_cnt_d;
  l2_rd_req_t          rd_d  [L2_RDQ_N];
  logic [2:0]          rd_head_d, rd_tail_d;
  logic [3:0]          rd_cnt_d;
  l2_wr_req_t          wr_d  [L2_WRQ_N];
  logic [1:0]          wr_head_d, wr_tail_d;
  logic [2:0]          wr_cnt_d;
  logic [L2_WRQ_N-1:0] wr_valid_d;
  l2_pf_req_t          pf_d  [L2_PFQ_N];
  logic [2:0]          pf_head_d, pf_tail_d;
  logic [3:0]          pf_cnt_d;
  logic [L2_PFQ_N-1:0] pf_valid_d;

  logic [1:0]          dp_rout_cnt_d;
  assign dp_rout_cnt_d = dp_rout_cnt_q + {1'b0, dp0_d.v} - {1'b0, dp2_q.v};

  always_comb begin
    logic pf_dup;

    // wr_q ring buffer
    for (int i = 0; i < L2_WRQ_N; i++) wr_d[i] = wr_q_q[i];
    wr_head_d  = wr_head_q + {1'b0, pop_wr};
    wr_tail_d  = wr_tail_q;
    wr_cnt_d   = pop_wr ? (wr_cnt_q - 3'd1) : wr_cnt_q;
    wr_valid_d = wr_valid_q;
    if (pop_wr) wr_valid_d[wr_head_q] = 1'b0;
    for (int w = 0; w < L2_NW; w++) begin
      if (wr_push_v[w] && (wr_cnt_d < 3'(L2_WRQ_N))) begin
        wr_d[wr_tail_d]       = wr_push_req[w];
        wr_valid_d[wr_tail_d] = 1'b1;
        wr_tail_d             = wr_tail_d + 2'd1;
        wr_cnt_d              = wr_cnt_d + 3'd1;
      end
    end

    // ptw_q ring buffer
    for (int i = 0; i < L2_RDQ_N; i++) ptw_d[i] = ptw_q_q[i];
    ptw_head_d = ptw_head_q + {2'd0, pop_ptw};
    ptw_tail_d = ptw_tail_q;
    ptw_cnt_d  = pop_ptw ? (ptw_cnt_q - 4'd1) : ptw_cnt_q;
    if (ptw_push_v && (ptw_cnt_d < 4'(L2_RDQ_N))) begin
      ptw_d[ptw_tail_d] = ptw_push_req;
      ptw_tail_d        = ptw_tail_d + 3'd1;
      ptw_cnt_d         = ptw_cnt_d + 4'd1;
    end

    // rd_q ring buffer
    for (int i = 0; i < L2_RDQ_N; i++) rd_d[i] = rd_q_q[i];
    rd_head_d = rd_head_q + {2'd0, pop_rd};
    rd_tail_d = rd_tail_q;
    rd_cnt_d  = pop_rd ? (rd_cnt_q - 4'd1) : rd_cnt_q;
    for (int k = 0; k < L2_NR; k++) begin
      if (rd_push_v[k] && (rd_cnt_d < 4'(L2_RDQ_N))) begin
        rd_d[rd_tail_d] = rd_push_req[k];
        rd_tail_d       = rd_tail_d + 3'd1;
        rd_cnt_d        = rd_cnt_d + 4'd1;
      end
    end

    // pf_q ring buffer (pf_dup checks registered pf_valid_q / pf_q_q)
    pf_dup = 1'b0;
    for (int i = 0; i < L2_PFQ_N; i++) begin
      if (pf_valid_q[i] && (pf_q_q[i].line == pf_push_req.line)) pf_dup = 1'b1;
    end
    for (int i = 0; i < L2_PFQ_N; i++) pf_d[i] = pf_q_q[i];
    pf_head_d  = pf_head_q + {2'd0, pop_pf};
    pf_tail_d  = pf_tail_q;
    pf_cnt_d   = pop_pf ? (pf_cnt_q - 4'd1) : pf_cnt_q;
    pf_valid_d = pf_valid_q;
    if (pop_pf) pf_valid_d[pf_head_q] = 1'b0;
    if (pf_push_v && pf_q_has_room && !pf_dup) begin
      pf_d[pf_tail_d]       = pf_push_req;
      pf_valid_d[pf_tail_d] = 1'b1;
      pf_tail_d             = pf_tail_d + 3'd1;
      pf_cnt_d              = pf_cnt_d + 4'd1;
    end
  end

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ptw_head_q     <= 3'd0;
      ptw_tail_q     <= 3'd0;
      ptw_cnt_q      <= 4'd0;
      rd_head_q      <= 3'd0;
      rd_tail_q      <= 3'd0;
      rd_cnt_q       <= 4'd0;
      wr_head_q      <= 2'd0;
      wr_tail_q      <= 2'd0;
      wr_cnt_q       <= 3'd0;
      wr_valid_q     <= '0;
      pf_head_q      <= 3'd0;
      pf_tail_q      <= 3'd0;
      pf_cnt_q       <= 4'd0;
      pf_valid_q     <= '0;
      rout_head_q    <= 4'd0;
      rout_tail_q    <= 4'd0;
      rout_cnt_q     <= 5'd0;
      s1_q           <= '0;
      s2_q           <= '0;
      s1_hold_v_q    <= 1'b0;
      tag_wr_v_q     <= 1'b0;
      dp0_q          <= '0;
      dp1_q          <= '0;
      dp2_q          <= '0;
      dp_rout_cnt_q  <= 2'd0;
      data_rd_hold_q <= 1'b0;
      ev_st_q        <= L2_EV_IDLE;
      for (int i = 0; i < L2_MSHR_N; i++) mshr_q[i] <= '0;
      for (int i = 0; i < L2_VQD_N;  i++) vqd_q[i]  <= '0;
    end else begin
      ptw_head_q     <= ptw_head_d;
      ptw_tail_q     <= ptw_tail_d;
      ptw_cnt_q      <= ptw_cnt_d;
      rd_head_q      <= rd_head_d;
      rd_tail_q      <= rd_tail_d;
      rd_cnt_q       <= rd_cnt_d;
      wr_head_q      <= wr_head_d;
      wr_tail_q      <= wr_tail_d;
      wr_cnt_q       <= wr_cnt_d;
      wr_valid_q     <= wr_valid_d;
      pf_head_q      <= pf_head_d;
      pf_tail_q      <= pf_tail_d;
      pf_cnt_q       <= pf_cnt_d;
      pf_valid_q     <= pf_valid_d;
      rout_head_q    <= rout_head_d;
      rout_tail_q    <= rout_tail_d;
      rout_cnt_q     <= rout_cnt_d;
      s1_q           <= s1_d;
      s2_q           <= s2_d;
      s1_hold_v_q    <= s1_hold_v_d;
      tag_wr_v_q     <= s2_tag_wr_en;
      dp0_q          <= dp0_d;
      dp1_q          <= dp1_d;
      dp2_q          <= dp2_d;
      dp_rout_cnt_q  <= dp_rout_cnt_d;
      data_rd_hold_q <= data_rd_hold_d;
      ev_st_q        <= ev_st_d;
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
`endif

  always_ff @(posedge clk) begin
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
    for (int i = 0; i < L2_ROUT_N; i++) rout_q_q[i]    <= rout_d[i];
    for (int i = 0; i < L2_MSHR_N; i++) mshr_data_q[i] <= mshr_data_d[i];
    for (int i = 0; i < L2_VQD_N;  i++) begin
      vqd_wdata_q[i] <= vqd_wdata_d[i];
      vqd_strb_q[i]  <= vqd_strb_d[i];
    end
  end

endmodule
`default_nettype wire
