`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L2.cpp  step_bank_pipes / resolve_bank_op / step_bank_s0
// One 256 KiB 8-way TRUE 6T 1RW Private L2 Bank (512 sets x 8 ways x 64 B, 4 banks = 1 MiB, EXP-076):
// - Tag+Meta SRAM: 1 x ttg_sram_1rw(512, 168, MASK_W=1, INIT_SWEEP=1) -> 3 x 512x72 1RW macros.
// - Data SRAM: 8 ways x ttg_sram_1rw(512, 512, MASK_W=1, INIT_SWEEP=0), single-way Serial Tag->Data access.
// - 2-stage stallable Tag pipeline (S0->S1->S2) with S2->S1 same-set write bypass and 1RW Tag exclusion.
// - 2-cycle dirty-victim eviction (Cycle 1: Data SRAM read victim -> VQD; Cycle 2: ev_pend_q writes new line).
// - 3-stage Data return pipeline (data_lat=3), 6 MSHRs (ptw_res=1, pf_res=2), 4 VQDs, SRRIP replacement.
module l2_bank
  import l2_pkg::*;
#(
  parameter logic [L2_BANK_W-1:0] BANK_ID = '0
) (
  input  logic                 clk,
  input  logic                 rst_n,
  // Egress pop (Step 1: bank r_out_q front -> up_r_q)
  input  logic                 egress_pop,
  output logic                 rout_valid,
  output l2_rout_t             rout_head,
  // Downstream DDR/L3 handshake events (Step 2) & post-Step-2 active AR (Step 4)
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
  // MSHR / VQD views for downstream AR/AW arbitration (post-Step-2 handshake state)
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
  // Prefetch candidate push (Step 5)
  output logic                 pf_q_has_room,
  input  logic                 pf_push_v,
  input  l2_pf_req_t           pf_push_req,
  // Upstream ingress pushes (Step 6; post-Step-4 occupancy exported for multi-master dispatch)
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
  } dp0_t;

  typedef struct packed {
    logic         v;
    logic [1:0]   master;
    logic [3:0]   id;
    logic [511:0] data;
  } dp_t;

  typedef struct packed {
    logic                 v;
    logic [L2_SET_W-1:0]  set;
    logic [L2_WAY_W-1:0]  way;
    logic [L2_VQD_W-1:0]  vqd_slot;
    logic [511:0]         data;
  } ev_pend_t;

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

  // Queues (oldest at index 0)
  l2_rd_req_t ptw_q_q  [L2_RDQ_N];
  logic [3:0] ptw_cnt_q;
  l2_rd_req_t rd_q_q   [L2_RDQ_N];
  logic [3:0] rd_cnt_q;
  l2_wr_req_t wr_q_q   [L2_WRQ_N];
  logic [2:0] wr_cnt_q;
  l2_pf_req_t pf_q_q   [L2_PFQ_N];
  logic [3:0] pf_cnt_q;
  l2_rout_t   rout_q_q [L2_ROUT_N];
  logic [4:0] rout_cnt_q;

  // Pipelines & 2nd-cycle dirty eviction write latch
  tag_pipe_t                  s1_q, s2_q;
  logic [L2_SET_META_W-1:0]   s2_meta_q;
  logic                       s1_hold_v_q;
  logic [L2_SET_META_W-1:0]   s1_hold_meta_q;
  dp0_t                       dp0_q;
  dp_t                        dp1_q, dp2_q;
  ev_pend_t                   ev_pend_q;

  // MSHR & VQD state
  mshr_ctrl_t   mshr_q      [L2_MSHR_N];
  logic [511:0] mshr_data_q [L2_MSHR_N];
  vqd_ctrl_t    vqd_q       [L2_VQD_N];

  assign rout_valid = (rout_cnt_q != 5'd0);
  assign rout_head  = rout_q_q[0];

  // =========================================================================
  // TRUE 6T 1RW SRAM Macros (Tag+Meta + 8 way-selected Data arrays)
  // =========================================================================
  logic                       tag_re, tag_we;
  logic [L2_SET_W-1:0]        tag_rset, tag_wset;
  logic [L2_SET_META_W-1:0]   tag_wdata, tag_rdata;

  ttg_sram_1rw #(
    .DEPTH      (L2_SETS),
    .WIDTH      (L2_SET_META_W),
    .MASK_W     (1),
    .INIT_VAL   (L2_SET_META_INIT),
    .INIT_SWEEP (1'b1),
    .TAG        ("L2_TAG_META")
  ) u_tag_sram (
    .clk   (clk),
    .rst_n (rst_n),
    .en    (tag_re || tag_we),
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
      .clk   (clk),
      .rst_n (rst_n),
      .en    (re_w || we_w),
      .we    (we_w),
      .addr  (data_addr),
      .wdata (data_wdata),
      .wmask (1'b1),
      .rdata (data_rdata[w])
    );

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n) !(re_w && we_w));
`endif
  end

  // =========================================================================
  // Step 1 & Step 2: Egress Pop + Downstream DDR Handshakes -> *_s2 state
  // =========================================================================
  l2_rout_t   rout_s1 [L2_ROUT_N];
  logic [4:0] rout_cnt_s1;
  always_comb begin
    for (int i = 0; i < L2_ROUT_N; i++) begin
      rout_s1[i] = (egress_pop && (i + 1 < L2_ROUT_N)) ? rout_q_q[i + 1] : rout_q_q[i];
    end
    rout_cnt_s1 = (egress_pop && (rout_cnt_q != 5'd0)) ? (rout_cnt_q - 5'd1) : rout_cnt_q;
  end

  mshr_ctrl_t   mshr_s2      [L2_MSHR_N];
  logic [511:0] mshr_data_s2 [L2_MSHR_N];
  vqd_ctrl_t    vqd_s2       [L2_VQD_N];
  logic [511:0] vqd_wdata_s2 [L2_VQD_N];
  logic [63:0]  vqd_strb_s2  [L2_VQD_N];

  always_comb begin
    logic [1:0] bd_n;
    bd_n = 2'd0;
    for (int i = 0; i < L2_MSHR_N; i++) begin
      mshr_s2[i]      = mshr_q[i];
      mshr_data_s2[i] = mshr_data_q[i];
    end
    for (int i = 0; i < L2_VQD_N; i++) begin
      vqd_s2[i]       = vqd_q[i];
      vqd_wdata_s2[i] = vqd_wdata_q[i];
      vqd_strb_s2[i]  = vqd_strb_q[i];
    end

    // Cycle 2 of dirty-victim eviction: capture victim 512b line from Data SRAM Q into VQD
    if (ev_pend_q.v) begin
      vqd_wdata_s2[ev_pend_q.vqd_slot] = data_rdata[ev_pend_q.way];
    end

    // Step 2.1: AR handshake completion
    if (dn_ar_hs && (mshr_s2[dn_ar_hs_slot].state == MS_WAIT_AR)) begin
      mshr_s2[dn_ar_hs_slot].state      = MS_WAIT_R;
      mshr_s2[dn_ar_hs_slot].beats_done = 2'd0;
    end

    // Step 2.2: R beat arrival
    if (dn_r_hs) begin
      if (mshr_s2[dn_r_slot].is_bypass && !mshr_s2[dn_r_slot].len) begin
        mshr_data_s2[dn_r_slot] = {256'd0, dn_r_data >> {mshr_s2[dn_r_slot].addr[4:0], 3'b000}};
      end else if (mshr_s2[dn_r_slot].beats_done == 2'd0) begin
        mshr_data_s2[dn_r_slot][255:0] = dn_r_data;
      end else begin
        mshr_data_s2[dn_r_slot][511:256] = dn_r_data;
      end
      bd_n = mshr_s2[dn_r_slot].beats_done + 2'd1;
      mshr_s2[dn_r_slot].beats_done = bd_n;
      if (bd_n > {1'b0, mshr_s2[dn_r_slot].len}) begin
        mshr_s2[dn_r_slot].state = MS_WAIT_REFILL;
      end
    end

    // Step 2.3: W last handshake -> VQ_WAIT_B
    if (dn_w_last_hs) begin
      vqd_s2[dn_w_slot].state = VQ_WAIT_B;
    end

    // Step 2.4: B response -> free VQD entry
    if (dn_b_hs) begin
      vqd_s2[dn_b_slot] = '0;
    end
  end

  // Downstream AR / AW candidates (evaluated on post-Step-2.1..2.4 state, matching step_downstream_ddr)
  always_comb begin
    for (int i = 0; i < L2_MSHR_N; i++) begin
      logic in_vqd, is_pure_pf, elig;
      in_vqd = 1'b0;
      for (int v = 0; v < L2_VQD_N; v++) begin
        if ((vqd_s2[v].state != VQ_FREE) && (vqd_s2[v].addr[31:6] == mshr_s2[i].addr[31:6])) in_vqd = 1'b1;
      end
      is_pure_pf = mshr_s2[i].is_pf && (mshr_s2[i].waiter_cnt == 4'd0);
      elig       = (mshr_s2[i].state == MS_WAIT_AR) && !mshr_s2[i].stale_drop && !in_vqd;
      mshr_ar_cand_ptw[i] = elig && mshr_s2[i].is_ptw;
      mshr_ar_cand_dem[i] = elig && !mshr_s2[i].is_ptw && !is_pure_pf;
      mshr_ar_cand_pf[i]  = elig && is_pure_pf;
      mshr_ar_addr[i]     = mshr_s2[i].addr;
      mshr_ar_len[i]      = mshr_s2[i].len;
      mshr_ar_byp[i]      = mshr_s2[i].is_bypass;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      logic blk_mshr;
      blk_mshr = 1'b0;
      for (int i = 0; i < L2_MSHR_N; i++) begin
        if ((mshr_s2[i].state == MS_WAIT_R || mshr_s2[i].state == MS_WAIT_REFILL) &&
            (mshr_s2[i].addr[31:6] == vqd_s2[v].addr[31:6])) blk_mshr = 1'b1;
      end
      vqd_aw_cand[v]    = (vqd_s2[v].state == VQ_WAIT_AW) && !blk_mshr;
      vqd_aw_addr[v]    = vqd_s2[v].addr;
      vqd_aw_len[v]     = vqd_s2[v].len;
      vqd_aw_byp[v]     = vqd_s2[v].is_bypass;
      vqd_q_byp[v]      = vqd_q[v].is_bypass;
      vqd_byp_master[v] = vqd_q[v].master;
      vqd_byp_id[v]     = vqd_q[v].up_id;
    end
  end

  // =========================================================================
  // Step 3: Advance Data Pipe + S2 Resolve + S1->S2 Shift -> *_s3 state
  // =========================================================================
  l2_way_meta_t s2_ways [L2_WAYS];
  always_comb begin
    for (int w = 0; w < L2_WAYS; w++) begin
      s2_ways[w] = l2_way_meta_t'(s2_meta_q[w * L2_WAY_META_W +: L2_WAY_META_W]);
    end
  end

  // S2 Tag compare & SRRIP victim
  logic [L2_WAYS-1:0]  s2_hit_vec;
  logic                s2_hit_any;
  logic [L2_WAY_W-1:0] s2_hit_way, s2_vic_way;
  logic [L2_SET_W-1:0] s2_set;
  logic [L2_TAG_W-1:0] s2_tag;

  assign s2_set = l2_set_of(s2_q.addr);
  assign s2_tag = l2_tag_of(s2_q.addr);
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
    s2_vic_way = l2_srrip_victim(s2_ways);
  end

  // Free MSHR / VQD pickers for S2 Resolve
  logic [L2_MSHR_N-1:0] free_mshr_s2_v;
  logic                 free_mshr_s2_any;
  logic [L2_MSHR_W-1:0] free_mshr_s2_idx;
  logic [L2_VQD_N-1:0]  free_vqd_s2_v;
  logic                 free_vqd_s2_any;
  logic [L2_VQD_W-1:0]  free_vqd_s2_idx;

  always_comb begin
    free_mshr_s2_v   = '0;
    free_mshr_s2_any = 1'b0;
    free_mshr_s2_idx = '0;
    for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
      if (mshr_s2[i].state == MS_FREE) begin
        free_mshr_s2_v[i] = 1'b1;
        free_mshr_s2_any  = 1'b1;
        free_mshr_s2_idx  = L2_MSHR_W'(i);
      end
    end
    free_vqd_s2_v   = '0;
    free_vqd_s2_any = 1'b0;
    free_vqd_s2_idx = '0;
    for (int i = L2_VQD_N - 1; i >= 0; i--) begin
      if (vqd_s2[i].state == VQ_FREE) begin
        free_vqd_s2_v[i] = 1'b1;
        free_vqd_s2_any  = 1'b1;
        free_vqd_s2_idx  = L2_VQD_W'(i);
      end
    end
  end

  // S2 stall check on 1RW Data SRAM conflict (ev_pend_q uses Data SRAM on Cycle 2)
  logic s2_needs_data, s2_stalled, s2_exec;
  assign s2_needs_data = s2_q.v && ((s2_q.kind == OP_CACHE_WR) || (s2_q.kind == OP_REFILL) ||
                                    (s2_q.kind == OP_DEMAND_RD) || (s2_q.kind == OP_PTW_RD) ||
                                    (s2_q.kind == OP_BYPASS_RD));
  assign s2_stalled    = ev_pend_q.v && s2_needs_data;
  assign s2_exec       = s2_q.v && !s2_stalled;

  // Step 3 outputs
  mshr_ctrl_t   mshr_s3      [L2_MSHR_N];
  logic [511:0] mshr_data_s3 [L2_MSHR_N];
  vqd_ctrl_t    vqd_s3       [L2_VQD_N];
  logic [511:0] vqd_wdata_s3 [L2_VQD_N];
  logic [63:0]  vqd_strb_s3  [L2_VQD_N];
  l2_rout_t     rout_s3      [L2_ROUT_N];
  logic [4:0]   rout_cnt_s3;
  dp0_t         dp0_d;
  dp_t          dp1_d, dp2_d;
  ev_pend_t     ev_pend_d;
  logic         s3_trig_v, s3_trig_pf, s3_trig_bop_pf;
  logic [L2_LINE_W-1:0] s3_trig_line;
  logic [11:0]  s3_trig_pch;

  // Helper: SRRIP insert RRPV aging on a set
  function automatic logic [L2_SET_META_W-1:0] pack_srrip_insert(
    input l2_way_meta_t       base_w [L2_WAYS],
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

  always_comb begin
    l2_way_meta_t         nw [L2_WAYS];
    l2_way_meta_t         ins_w;
    logic [L2_LINE_W-1:0] vic_line;
    logic                 vic_v, vic_dirty, pure_pf;
    logic [511:0]         ms_d;

    ins_w   = '0;
    pure_pf = 1'b0;
    ms_d    = '0;

    for (int i = 0; i < L2_MSHR_N; i++) begin
      mshr_s3[i]      = mshr_s2[i];
      mshr_data_s3[i] = mshr_data_s2[i];
    end
    for (int i = 0; i < L2_VQD_N; i++) begin
      vqd_s3[i]       = vqd_s2[i];
      vqd_wdata_s3[i] = vqd_wdata_s2[i];
      vqd_strb_s3[i]  = vqd_strb_s2[i];
    end
    for (int i = 0; i < L2_ROUT_N; i++) rout_s3[i] = rout_s1[i];
    rout_cnt_s3 = rout_cnt_s1;

    // 1. Advance data_pipe: dp2 -> r_out_q, dp1 -> dp2, dp0 -> dp1 (capture Data SRAM Q)
    if (dp2_q.v) begin
      rout_s3[rout_cnt_s3[3:0]] = '{master: dp2_q.master, id: dp2_q.id, data: dp2_q.data};
      rout_cnt_s3 = rout_cnt_s3 + 5'd1;
    end
    dp2_d = dp1_q;
    dp1_d = '0;
    if (dp0_q.v) begin
      dp1_d.v      = 1'b1;
      dp1_d.master = dp0_q.master;
      dp1_d.id     = dp0_q.id;
      dp1_d.data   = dp0_q.is_bypass ? (data_rdata[dp0_q.way] >> {dp0_q.addr_off, 3'b000})
                                     : data_rdata[dp0_q.way];
    end
    dp0_d = '0;

    // Default SRAM write/read controls & events
    tag_we    = 1'b0;
    tag_wset  = s2_set;
    tag_wdata = s2_meta_q;

    data_re    = 1'b0;
    data_we    = ev_pend_q.v;
    data_way   = ev_pend_q.way;
    data_addr  = ev_pend_q.set;
    data_wdata = ev_pend_q.data;
    ev_pend_d  = '0;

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
            tag_we    = 1'b1;
            tag_wdata = pack_ways(nw);
            data_re   = 1'b1;
            data_way  = s2_hit_way;
            data_addr = s2_set;
            dp0_d     = '{v: 1'b1, master: s2_q.master, id: s2_q.id,
                          is_bypass: 1'b0, addr_off: s2_q.addr[5:0], way: s2_hit_way};
          end else begin
            if (s2_q.master == 2'(L2_M_DCACHE_R)) begin
              s3_trig_v      = 1'b1;
              s3_trig_pf     = 1'b0;
              s3_trig_bop_pf = 1'b0;
              s3_trig_line   = s2_q.addr[31:6];
              s3_trig_pch    = s2_q.pc_hash;
            end
            mshr_s3[free_mshr_s2_idx]               = '0;
            mshr_s3[free_mshr_s2_idx].state         = MS_WAIT_AR;
            mshr_s3[free_mshr_s2_idx].addr          = {s2_q.addr[31:6], 6'd0};
            mshr_s3[free_mshr_s2_idx].len           = 1'b1;
            mshr_s3[free_mshr_s2_idx].is_ptw        = (s2_q.kind == OP_PTW_RD);
            mshr_s3[free_mshr_s2_idx].waiter_cnt    = 4'd1;
            mshr_s3[free_mshr_s2_idx].w_master[0]   = s2_q.master;
            mshr_s3[free_mshr_s2_idx].w_id[0]       = s2_q.id;
          end
        end

        OP_BYPASS_RD: begin
          if (s2_hit_any) begin
            data_re   = 1'b1;
            data_way  = s2_hit_way;
            data_addr = s2_set;
            dp0_d     = '{v: 1'b1, master: s2_q.master, id: s2_q.id,
                          is_bypass: 1'b1, addr_off: s2_q.addr[5:0], way: s2_hit_way};
          end else begin
            mshr_s3[free_mshr_s2_idx]             = '0;
            mshr_s3[free_mshr_s2_idx].state       = MS_WAIT_AR;
            mshr_s3[free_mshr_s2_idx].addr        = s2_q.addr;
            mshr_s3[free_mshr_s2_idx].len         = (s2_q.total_size >= 8'd32);
            mshr_s3[free_mshr_s2_idx].is_bypass   = 1'b1;
            mshr_s3[free_mshr_s2_idx].waiter_cnt  = 4'd1;
            mshr_s3[free_mshr_s2_idx].w_master[0] = s2_q.master;
            mshr_s3[free_mshr_s2_idx].w_id[0]     = s2_q.id;
          end
        end

        OP_PREFETCH: begin
          if (!s2_hit_any) begin
            pf_bingo_sent                         = s2_q.from_bingo;
            mshr_s3[free_mshr_s2_idx]             = '0;
            mshr_s3[free_mshr_s2_idx].state       = MS_WAIT_AR;
            mshr_s3[free_mshr_s2_idx].addr        = {s2_q.addr[31:6], 6'd0};
            mshr_s3[free_mshr_s2_idx].len         = 1'b1;
            mshr_s3[free_mshr_s2_idx].is_pf       = 1'b1;
            mshr_s3[free_mshr_s2_idx].pf_from_bingo = s2_q.from_bingo;
            mshr_s3[free_mshr_s2_idx].waiter_cnt  = 4'd0;
          end
        end

        OP_CACHE_WR: begin
          tag_we = 1'b1;
          if (s2_hit_any) begin
            nw[s2_hit_way].d        = 1'b1;
            nw[s2_hit_way].pf       = 1'b0;
            nw[s2_hit_way].pf_bingo = 1'b0;
            nw[s2_hit_way].rrpv     = 2'd0;
            tag_wdata  = pack_ways(nw);
            data_we    = 1'b1;
            data_way   = s2_hit_way;
            data_addr  = s2_set;
            data_wdata = s2_q.wdata;
          end else begin
            ins_w = '{v: 1'b1, d: 1'b1, pf: 1'b0, pf_bingo: 1'b0, tag: s2_tag, rrpv: 2'd2};
            tag_wdata = pack_srrip_insert(s2_ways, s2_vic_way, ins_w);
            if (vic_v) begin
              pf_evict_v    = 1'b1;
              pf_evict_line = vic_line;
            end
            if (vic_v && vic_dirty) begin
              vqd_s3[free_vqd_s2_idx]      = '{state: VQ_WAIT_AW, addr: {vic_line, 6'd0}, len: 1'b1,
                                               master: 2'd0, up_id: 4'd0, is_bypass: 1'b0};
              vqd_strb_s3[free_vqd_s2_idx] = 64'hFFFF_FFFF_FFFF_FFFF;
              data_re   = 1'b1;
              data_way  = s2_vic_way;
              data_addr = s2_set;
              ev_pend_d = '{v: 1'b1, set: s2_set, way: s2_vic_way,
                            vqd_slot: free_vqd_s2_idx, data: s2_q.wdata};
            end else begin
              data_we    = 1'b1;
              data_way   = s2_vic_way;
              data_addr  = s2_set;
              data_wdata = s2_q.wdata;
            end
          end
        end

        OP_BYPASS_WR: begin
          vqd_s3[free_vqd_s2_idx]       = '{state: VQ_WAIT_AW, addr: s2_q.addr,
                                            len: (s2_q.total_size >= 8'd32),
                                            master: s2_q.master, up_id: s2_q.id, is_bypass: 1'b1};
          vqd_wdata_s3[free_vqd_s2_idx] = s2_q.wdata;
          vqd_strb_s3[free_vqd_s2_idx]  = s2_q.strb;
        end

        OP_REFILL: begin
          ms_d = mshr_data_s2[s2_q.mshr_slot];
          if (mshr_s2[s2_q.mshr_slot].stale_drop) begin
            mshr_s3[s2_q.mshr_slot] = '0;
          end else begin
            if (!mshr_s2[s2_q.mshr_slot].is_bypass) begin
              tag_we = 1'b1;
              if (s2_hit_any) begin
                nw[s2_hit_way].rrpv = 2'd0;
                tag_wdata = pack_ways(nw);
                if (!s2_ways[s2_hit_way].d) begin
                  data_we    = 1'b1;
                  data_way   = s2_hit_way;
                  data_addr  = s2_set;
                  data_wdata = ms_d;
                end
              end else begin
                pure_pf = mshr_s2[s2_q.mshr_slot].is_pf && (mshr_s2[s2_q.mshr_slot].waiter_cnt == 4'd0);
                ins_w   = '{v: 1'b1, d: 1'b0, pf: pure_pf,
                            pf_bingo: (pure_pf && mshr_s2[s2_q.mshr_slot].pf_from_bingo),
                            tag: s2_tag, rrpv: 2'd2};
                tag_wdata    = pack_srrip_insert(s2_ways, s2_vic_way, ins_w);
                pf_fill_v    = 1'b1;
                pf_fill_pf   = pure_pf && !mshr_s2[s2_q.mshr_slot].pf_from_bingo;
                pf_fill_line = mshr_s2[s2_q.mshr_slot].addr[31:6];
                if (vic_v) begin
                  pf_evict_v    = 1'b1;
                  pf_evict_line = vic_line;
                end
                if (vic_v && vic_dirty) begin
                  vqd_s3[free_vqd_s2_idx]      = '{state: VQ_WAIT_AW, addr: {vic_line, 6'd0}, len: 1'b1,
                                                   master: 2'd0, up_id: 4'd0, is_bypass: 1'b0};
                  vqd_strb_s3[free_vqd_s2_idx] = 64'hFFFF_FFFF_FFFF_FFFF;
                  data_re   = 1'b1;
                  data_way  = s2_vic_way;
                  data_addr = s2_set;
                  ev_pend_d = '{v: 1'b1, set: s2_set, way: s2_vic_way,
                                vqd_slot: free_vqd_s2_idx, data: ms_d};
                end else begin
                  data_we    = 1'b1;
                  data_way   = s2_vic_way;
                  data_addr  = s2_set;
                  data_wdata = ms_d;
                end
              end
            end
            for (int wi = 0; wi < L2_WAIT_N; wi++) begin
              if (4'(wi) < mshr_s2[s2_q.mshr_slot].waiter_cnt) begin
                rout_s3[rout_cnt_s3[3:0]] = '{master: mshr_s2[s2_q.mshr_slot].w_master[wi],
                                              id: mshr_s2[s2_q.mshr_slot].w_id[wi], data: ms_d};
                rout_cnt_s3 = rout_cnt_s3 + 5'd1;
              end
            end
            mshr_s3[s2_q.mshr_slot] = '0;
          end
        end

        default: begin
        end
      endcase
    end
  end

  // Post-Step-3 tag pipe state (for S0 hazard & credit calculations)
  tag_pipe_t                s2_d, s1_after_s3;
  logic [L2_SET_META_W-1:0] s2_meta_d;
  logic                     s1_hold_v_d;
  logic [L2_SET_META_W-1:0] s1_hold_meta_d;

  always_comb begin
    logic [L2_SET_META_W-1:0] s1_meta_cur;
    s1_meta_cur = s1_hold_v_q ? s1_hold_meta_q : tag_rdata;
    if (s2_stalled) begin
      s2_d           = s2_q;
      s2_meta_d      = s2_meta_q;
      s1_after_s3    = s1_q;
      s1_hold_v_d    = s1_q.v;
      s1_hold_meta_d = s1_meta_cur;
    end else begin
      s2_d           = s1_q;
      s2_meta_d      = (tag_we && s1_q.v && (l2_set_of(s1_q.addr) == tag_wset)) ? tag_wdata : s1_meta_cur;
      s1_after_s3    = '0;
      s1_hold_v_d    = 1'b0;
      s1_hold_meta_d = s1_hold_meta_q;
    end
  end

  // =========================================================================
  // Step 4: S0 Credit Arbitration (Refill > Write > PTW > Demand > PF)
  // =========================================================================
  function automatic logic in_tp_line(
    input logic p2_v, input logic [L2_LINE_W-1:0] p2_ln,
    input logic p1_v, input logic [L2_LINE_W-1:0] p1_ln,
    input logic [L2_LINE_W-1:0] ln
  );
    return (p2_v && (p2_ln == ln)) || (p1_v && (p1_ln == ln));
  endfunction

  function automatic logic refill_in_tp(
    input logic p2_v, input l2_op_e p2_k, input logic [L2_MSHR_W-1:0] p2_sl,
    input logic p1_v, input l2_op_e p1_k, input logic [L2_MSHR_W-1:0] p1_sl,
    input logic [L2_MSHR_W-1:0] sl
  );
    return (p2_v && (p2_k == OP_REFILL) && (p2_sl == sl)) ||
           (p1_v && (p1_k == OP_REFILL) && (p1_sl == sl));
  endfunction

  logic [3:0] tp_mshr, tp_pf, tp_vqd, free_mshr_s3, free_vqd_s3, inf_pf_s3;
  logic [3:0] avail_mshr, avail_vqd;
  logic [4:0] tp_rout, dp_rout, used_rout, avail_rout;

  always_comb begin
    tp_mshr = 4'd0; tp_pf = 4'd0; tp_vqd = 4'd0; tp_rout = 5'd0;
    for (int k = 0; k < 2; k++) begin
      logic                 pv;
      l2_op_e               pk;
      logic [L2_MSHR_W-1:0] psl;
      pv  = (k == 0) ? s2_d.v         : s1_after_s3.v;
      pk  = (k == 0) ? s2_d.kind      : s1_after_s3.kind;
      psl = (k == 0) ? s2_d.mshr_slot : s1_after_s3.mshr_slot;
      if (pv) begin
        if ((pk == OP_DEMAND_RD) || (pk == OP_PTW_RD) || (pk == OP_BYPASS_RD)) begin
          tp_mshr = tp_mshr + 4'd1;
          tp_rout = tp_rout + 5'd1;
        end else if (pk == OP_PREFETCH) begin
          tp_mshr = tp_mshr + 4'd1;
          tp_pf   = tp_pf + 4'd1;
        end else if ((pk == OP_CACHE_WR) || (pk == OP_BYPASS_WR)) begin
          tp_vqd  = tp_vqd + 4'd1;
        end else if (pk == OP_REFILL) begin
          if (!mshr_s3[psl].stale_drop && !mshr_s3[psl].is_bypass) tp_vqd = tp_vqd + 4'd1;
          tp_rout = tp_rout + {1'b0, mshr_s3[psl].waiter_cnt};
        end
      end
    end
    free_mshr_s3 = 4'd0; inf_pf_s3 = 4'd0;
    for (int i = 0; i < L2_MSHR_N; i++) begin
      if (mshr_s3[i].state == MS_FREE) free_mshr_s3 = free_mshr_s3 + 4'd1;
      if ((mshr_s3[i].state != MS_FREE) && mshr_s3[i].is_pf &&
          (mshr_s3[i].waiter_cnt == 4'd0) && !mshr_s3[i].stale_drop) inf_pf_s3 = inf_pf_s3 + 4'd1;
    end
    free_vqd_s3 = 4'd0;
    for (int i = 0; i < L2_VQD_N; i++) begin
      if (vqd_s3[i].state == VQ_FREE) free_vqd_s3 = free_vqd_s3 + 4'd1;
    end
    dp_rout    = {4'd0, dp0_d.v} + {4'd0, dp1_d.v} + {4'd0, dp2_d.v};
    avail_mshr = (free_mshr_s3 > tp_mshr) ? (free_mshr_s3 - tp_mshr) : 4'd0;
    avail_vqd  = (free_vqd_s3  > tp_vqd)  ? (free_vqd_s3  - tp_vqd)  : 4'd0;
    used_rout  = rout_cnt_s3 + dp_rout + tp_rout;
    avail_rout = (5'(L2_ROUT_N) > used_rout) ? (5'(L2_ROUT_N) - used_rout) : 5'd0;
  end

  // S0 decision outputs -> *_s4 state
  tag_pipe_t    s1_d;
  mshr_ctrl_t   mshr_d      [L2_MSHR_N];
  logic [511:0] mshr_data_d [L2_MSHR_N];
  l2_rout_t     rout_d      [L2_ROUT_N];
  logic [4:0]   rout_cnt_d;
  logic         pop_wr, pop_ptw, pop_rd, pop_pf;
  logic         s4_trig_v, s4_trig_pf, s4_trig_bop_pf;
  logic [L2_LINE_W-1:0] s4_trig_line;
  logic [11:0]  s4_trig_pch;

  always_comb begin
    logic                 s0_done, tag_avail;
    l2_wr_req_t           wreq;
    l2_rd_req_t           rreq;
    l2_pf_req_t           preq;
    logic [L2_LINE_W-1:0] wln, rln;
    logic                 in_vqd, blk, haz, ms_hit, drop_pf;
    logic [L2_MSHR_W-1:0] ms_idx;

    wreq = '0; rreq = '0; preq = '0;
    wln = '0; rln = '0;
    in_vqd = 1'b0; blk = 1'b0; haz = 1'b0; ms_hit = 1'b0; drop_pf = 1'b0;
    ms_idx = '0;

    for (int i = 0; i < L2_MSHR_N; i++) begin
      mshr_d[i]      = mshr_s3[i];
      mshr_data_d[i] = mshr_data_s3[i];
    end
    for (int i = 0; i < L2_ROUT_N; i++) rout_d[i] = rout_s3[i];
    rout_cnt_d = rout_cnt_s3;

    s1_d           = s1_after_s3;
    tag_re         = 1'b0;
    tag_rset       = '0;
    pop_wr         = 1'b0;
    pop_ptw        = 1'b0;
    pop_rd         = 1'b0;
    pop_pf         = 1'b0;
    s4_trig_v      = 1'b0;
    s4_trig_pf     = 1'b0;
    s4_trig_bop_pf = 1'b0;
    s4_trig_line   = '0;
    s4_trig_pch    = 12'd0;
    s0_done        = 1'b0;
    tag_avail      = !s2_stalled && !tag_we;

    // Priority 1: Refill (WAIT_REFILL MSHRs)
    for (int i = 0; i < L2_MSHR_N; i++) begin
      if (!s0_done && (mshr_s3[i].state == MS_WAIT_REFILL) &&
          !refill_in_tp(s2_d.v, s2_d.kind, s2_d.mshr_slot, s1_after_s3.v, s1_after_s3.kind, s1_after_s3.mshr_slot,
                        L2_MSHR_W'(i))) begin
        if (mshr_s3[i].stale_drop) begin
          mshr_d[i] = '0;
          s0_done   = 1'b1;
        end else if (mshr_s3[i].is_bypass) begin
          if (avail_rout >= {1'b0, mshr_s3[i].waiter_cnt}) begin
            for (int wi = 0; wi < L2_WAIT_N; wi++) begin
              if (4'(wi) < mshr_s3[i].waiter_cnt) begin
                rout_d[rout_cnt_d[3:0]] = '{master: mshr_s3[i].w_master[wi],
                                            id: mshr_s3[i].w_id[wi], data: mshr_data_s3[i]};
                rout_cnt_d = rout_cnt_d + 5'd1;
              end
            end
            mshr_d[i] = '0;
            s0_done   = 1'b1;
          end
        end else if (tag_avail &&
                     !in_tp_line(s2_d.v, s2_d.addr[31:6], s1_after_s3.v, s1_after_s3.addr[31:6],
                                 mshr_s3[i].addr[31:6]) &&
                     (avail_vqd >= 4'd1) && (avail_rout >= {1'b0, mshr_s3[i].waiter_cnt})) begin
          s1_d           = '0;
          s1_d.v         = 1'b1;
          s1_d.kind      = OP_REFILL;
          s1_d.addr      = mshr_s3[i].addr;
          s1_d.mshr_slot = L2_MSHR_W'(i);
          tag_re         = 1'b1;
          tag_rset       = l2_set_of(mshr_s3[i].addr);
          s0_done        = 1'b1;
        end
      end
    end

    // Priority 2: Write (wr_q[0])
    if (!s0_done && tag_avail && (wr_cnt_q != 3'd0)) begin
      wreq   = wr_q_q[0];
      wln    = wreq.addr[31:6];
      in_vqd = 1'b0;
      for (int v = 0; v < L2_VQD_N; v++) begin
        if ((vqd_s3[v].state != VQ_FREE) && (vqd_s3[v].addr[31:6] == wln)) in_vqd = 1'b1;
      end
      ms_hit = 1'b0; ms_idx = '0;
      for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
        if ((mshr_s3[i].state != MS_FREE) && !mshr_s3[i].stale_drop && (mshr_s3[i].addr[31:6] == wln)) begin
          ms_hit = 1'b1;
          ms_idx = L2_MSHR_W'(i);
        end
      end
      blk = in_tp_line(s2_d.v, s2_d.addr[31:6], s1_after_s3.v, s1_after_s3.addr[31:6], wln) ||
            in_vqd || (avail_vqd < 4'd1);
      if (!blk && ms_hit) begin
        if (!wreq.is_bypass && mshr_s3[ms_idx].is_pf && (mshr_s3[ms_idx].waiter_cnt == 4'd0)) begin
          if ((mshr_s3[ms_idx].state == MS_WAIT_AR) && !(dn_ar_cur_v && (dn_ar_cur_slot == ms_idx))) begin
            mshr_d[ms_idx] = '0;
          end else begin
            mshr_d[ms_idx].stale_drop = 1'b1;
          end
        end else begin
          blk = 1'b1;
        end
      end
      if (!blk) begin
        s1_d = '{v: 1'b1, kind: (wreq.is_bypass ? OP_BYPASS_WR : OP_CACHE_WR),
                 master: wreq.master, addr: wreq.addr, total_size: wreq.total_size, id: wreq.id,
                 pc_hash: 12'd0, mshr_slot: '0, from_bingo: 1'b0, wdata: wreq.wdata, strb: wreq.strb};
        tag_re   = 1'b1;
        tag_rset = l2_set_of(wreq.addr);
        pop_wr   = 1'b1;
        s0_done  = 1'b1;
      end
    end

    // Priority 3: PTW Read (ptw_q[0])
    if (!s0_done && tag_avail && (ptw_cnt_q != 4'd0)) begin
      rreq = ptw_q_q[0];
      rln  = rreq.addr[31:6];
      haz  = in_tp_line(s2_d.v, s2_d.addr[31:6], s1_after_s3.v, s1_after_s3.addr[31:6], rln);
      for (int w = 0; w < L2_WRQ_N; w++) begin
        if ((3'(w) < wr_cnt_q) && (wr_q_q[w].addr[31:6] == rln)) haz = 1'b1;
      end
      for (int v = 0; v < L2_VQD_N; v++) begin
        if ((vqd_s3[v].state != VQ_FREE) && (vqd_s3[v].addr[31:6] == rln)) haz = 1'b1;
      end
      ms_hit = 1'b0; ms_idx = '0;
      for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
        if ((mshr_s3[i].state != MS_FREE) && !mshr_s3[i].stale_drop && (mshr_s3[i].addr[31:6] == rln)) begin
          ms_hit = 1'b1;
          ms_idx = L2_MSHR_W'(i);
        end
      end
      if (!haz) begin
        if (ms_hit) begin
          if (!rreq.is_bypass && !mshr_s3[ms_idx].is_bypass &&
              (mshr_s3[ms_idx].waiter_cnt < 4'(L2_WAIT_N)) &&
              !refill_in_tp(s2_d.v, s2_d.kind, s2_d.mshr_slot, s1_after_s3.v, s1_after_s3.kind,
                            s1_after_s3.mshr_slot, ms_idx)) begin
            if (mshr_s3[ms_idx].is_pf && (mshr_s3[ms_idx].waiter_cnt == 4'd0)) begin
              mshr_d[ms_idx].is_pf = 1'b0;
            end
            mshr_d[ms_idx].is_ptw = 1'b1;
            mshr_d[ms_idx].w_master[mshr_s3[ms_idx].waiter_cnt[2:0]] = rreq.master;
            mshr_d[ms_idx].w_id[mshr_s3[ms_idx].waiter_cnt[2:0]]     = rreq.id;
            mshr_d[ms_idx].waiter_cnt = mshr_s3[ms_idx].waiter_cnt + 4'd1;
            pop_ptw = 1'b1;
            s0_done = 1'b1;
          end
        end else if ((avail_mshr >= 4'd1) && (avail_rout >= 5'd1)) begin
          s1_d = '{v: 1'b1, kind: (rreq.is_bypass ? OP_BYPASS_RD : OP_PTW_RD),
                   master: rreq.master, addr: rreq.addr, total_size: rreq.total_size, id: rreq.id,
                   pc_hash: rreq.pc_hash, mshr_slot: '0, from_bingo: 1'b0, wdata: '0, strb: '0};
          tag_re   = 1'b1;
          tag_rset = l2_set_of(rreq.addr);
          pop_ptw  = 1'b1;
          s0_done  = 1'b1;
        end
      end
    end

    // Priority 4: Demand / Bypass Read (rd_q[0])
    if (!s0_done && tag_avail && (rd_cnt_q != 4'd0)) begin
      rreq = rd_q_q[0];
      rln  = rreq.addr[31:6];
      haz  = in_tp_line(s2_d.v, s2_d.addr[31:6], s1_after_s3.v, s1_after_s3.addr[31:6], rln);
      for (int w = 0; w < L2_WRQ_N; w++) begin
        if ((3'(w) < wr_cnt_q) && (wr_q_q[w].addr[31:6] == rln)) haz = 1'b1;
      end
      for (int v = 0; v < L2_VQD_N; v++) begin
        if ((vqd_s3[v].state != VQ_FREE) && (vqd_s3[v].addr[31:6] == rln)) haz = 1'b1;
      end
      ms_hit = 1'b0; ms_idx = '0;
      for (int i = L2_MSHR_N - 1; i >= 0; i--) begin
        if ((mshr_s3[i].state != MS_FREE) && !mshr_s3[i].stale_drop && (mshr_s3[i].addr[31:6] == rln)) begin
          ms_hit = 1'b1;
          ms_idx = L2_MSHR_W'(i);
        end
      end
      if (!haz) begin
        if (ms_hit) begin
          if (!rreq.is_bypass && !mshr_s3[ms_idx].is_bypass &&
              (mshr_s3[ms_idx].waiter_cnt < 4'(L2_WAIT_N)) &&
              !refill_in_tp(s2_d.v, s2_d.kind, s2_d.mshr_slot, s1_after_s3.v, s1_after_s3.kind,
                            s1_after_s3.mshr_slot, ms_idx)) begin
            if (mshr_s3[ms_idx].is_pf && (mshr_s3[ms_idx].waiter_cnt == 4'd0)) begin
              mshr_d[ms_idx].is_pf = 1'b0;
              if (rreq.master == 2'(L2_M_DCACHE_R)) begin
                s4_trig_v      = 1'b1;
                s4_trig_pf     = mshr_s3[ms_idx].pf_from_bingo;
                s4_trig_bop_pf = !mshr_s3[ms_idx].pf_from_bingo;
                s4_trig_line   = rln;
                s4_trig_pch    = rreq.pc_hash;
              end
            end
            mshr_d[ms_idx].w_master[mshr_s3[ms_idx].waiter_cnt[2:0]] = rreq.master;
            mshr_d[ms_idx].w_id[mshr_s3[ms_idx].waiter_cnt[2:0]]     = rreq.id;
            mshr_d[ms_idx].waiter_cnt = mshr_s3[ms_idx].waiter_cnt + 4'd1;
            pop_rd  = 1'b1;
            s0_done = 1'b1;
          end
        end else if ((avail_mshr >= 4'(1 + L2_PTW_RES)) && (avail_rout >= 5'd1)) begin
          s1_d = '{v: 1'b1, kind: (rreq.is_bypass ? OP_BYPASS_RD : OP_DEMAND_RD),
                   master: rreq.master, addr: rreq.addr, total_size: rreq.total_size, id: rreq.id,
                   pc_hash: rreq.pc_hash, mshr_slot: '0, from_bingo: 1'b0, wdata: '0, strb: '0};
          tag_re   = 1'b1;
          tag_rset = l2_set_of(rreq.addr);
          pop_rd   = 1'b1;
          s0_done  = 1'b1;
        end
      end
    end

    // Priority 5: Prefetch (pf_q[0], only when demand queues are empty)
    if (!s0_done && tag_avail && (pf_cnt_q != 4'd0) &&
        (ptw_cnt_q == 4'd0) && (rd_cnt_q == 4'd0) && (wr_cnt_q == 3'd0)) begin
      preq    = pf_q_q[0];
      drop_pf = in_tp_line(s2_d.v, s2_d.addr[31:6], s1_after_s3.v, s1_after_s3.addr[31:6], preq.line);
      for (int v = 0; v < L2_VQD_N; v++) begin
        if ((vqd_s3[v].state != VQ_FREE) && (vqd_s3[v].addr[31:6] == preq.line)) drop_pf = 1'b1;
      end
      for (int i = 0; i < L2_MSHR_N; i++) begin
        if ((mshr_s3[i].state != MS_FREE) && (mshr_s3[i].addr[31:6] == preq.line)) drop_pf = 1'b1;
      end
      if (drop_pf) begin
        pop_pf  = 1'b1;
        s0_done = 1'b1;
      end else if ((avail_mshr > 4'(L2_PF_RES + L2_PTW_RES)) &&
                   ((inf_pf_s3 + tp_pf) < 4'(L2_PF_MAX_INF))) begin
        s1_d = '{v: 1'b1, kind: OP_PREFETCH, master: 2'd0, addr: {preq.line, 6'd0},
                 total_size: 8'd63, id: 4'd0, pc_hash: 12'd0, mshr_slot: '0,
                 from_bingo: preq.from_bingo, wdata: '0, strb: '0};
        tag_re   = 1'b1;
        tag_rset = l2_set_of({preq.line, 6'd0});
        pop_pf   = 1'b1;
        s0_done  = 1'b1;
      end
    end
  end

  // Export Step 3 (pipe resolve) and Step 4 (MSHR late-merge) prefetcher triggers separately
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
  // Step 5 & Step 6: Queue Pop + Push (post-Step-4 counts)
  // =========================================================================
  l2_rd_req_t ptw_p [L2_RDQ_N], ptw_d [L2_RDQ_N];
  logic [3:0] ptw_cnt_p, ptw_cnt_d;
  l2_rd_req_t rd_p  [L2_RDQ_N], rd_d  [L2_RDQ_N];
  logic [3:0] rd_cnt_p, rd_cnt_d;
  l2_wr_req_t wr_p  [L2_WRQ_N], wr_d  [L2_WRQ_N];
  logic [2:0] wr_cnt_p, wr_cnt_d;
  l2_pf_req_t pf_p  [L2_PFQ_N], pf_d  [L2_PFQ_N];
  logic [3:0] pf_cnt_p, pf_cnt_d;

  // Block A: Post-Step-4 queue pops & free room (no dependence on Step 5/6 push inputs)
  always_comb begin
    for (int i = 0; i < L2_WRQ_N; i++) wr_p[i] = (pop_wr && (i + 1 < L2_WRQ_N)) ? wr_q_q[i + 1] : wr_q_q[i];
    wr_cnt_p   = pop_wr ? (wr_cnt_q - 3'd1) : wr_cnt_q;
    wr_q_cnt_p = wr_cnt_p;

    for (int i = 0; i < L2_RDQ_N; i++) ptw_p[i] = (pop_ptw && (i + 1 < L2_RDQ_N)) ? ptw_q_q[i + 1] : ptw_q_q[i];
    ptw_cnt_p   = pop_ptw ? (ptw_cnt_q - 4'd1) : ptw_cnt_q;
    ptw_q_cnt_p = ptw_cnt_p;

    for (int i = 0; i < L2_RDQ_N; i++) rd_p[i] = (pop_rd && (i + 1 < L2_RDQ_N)) ? rd_q_q[i + 1] : rd_q_q[i];
    rd_cnt_p   = pop_rd ? (rd_cnt_q - 4'd1) : rd_cnt_q;
    rd_q_cnt_p = rd_cnt_p;

    for (int i = 0; i < L2_PFQ_N; i++) pf_p[i] = (pop_pf && (i + 1 < L2_PFQ_N)) ? pf_q_q[i + 1] : pf_q_q[i];
    pf_cnt_p      = pop_pf ? (pf_cnt_q - 4'd1) : pf_cnt_q;
    pf_q_has_room = (pf_cnt_p < 4'(L2_PFQ_N));
  end

  // Block B: Step 5/6 queue pushes (reads post-Step-4 *_p and *_push_* inputs)
  always_comb begin
    logic pf_dup;
    for (int i = 0; i < L2_WRQ_N; i++) wr_d[i] = wr_p[i];
    wr_cnt_d = wr_cnt_p;
    for (int w = 0; w < L2_NW; w++) begin
      if (wr_push_v[w] && (wr_cnt_d < 3'(L2_WRQ_N))) begin
        wr_d[wr_cnt_d[1:0]] = wr_push_req[w];
        wr_cnt_d = wr_cnt_d + 3'd1;
      end
    end

    for (int i = 0; i < L2_RDQ_N; i++) ptw_d[i] = ptw_p[i];
    ptw_cnt_d = ptw_cnt_p;
    if (ptw_push_v && (ptw_cnt_d < 4'(L2_RDQ_N))) begin
      ptw_d[ptw_cnt_d[2:0]] = ptw_push_req;
      ptw_cnt_d = ptw_cnt_d + 4'd1;
    end

    for (int i = 0; i < L2_RDQ_N; i++) rd_d[i] = rd_p[i];
    rd_cnt_d = rd_cnt_p;
    for (int k = 0; k < L2_NR; k++) begin
      if (rd_push_v[k] && (rd_cnt_d < 4'(L2_RDQ_N))) begin
        rd_d[rd_cnt_d[2:0]] = rd_push_req[k];
        rd_cnt_d = rd_cnt_d + 4'd1;
      end
    end

    pf_dup = 1'b0;
    for (int i = 0; i < L2_PFQ_N; i++) begin
      if ((4'(i) < pf_cnt_p) && (pf_p[i].line == pf_push_req.line)) pf_dup = 1'b1;
    end
    for (int i = 0; i < L2_PFQ_N; i++) pf_d[i] = pf_p[i];
    pf_cnt_d = pf_cnt_p;
    if (pf_push_v && pf_q_has_room && !pf_dup) begin
      pf_d[pf_cnt_p[2:0]] = pf_push_req;
      pf_cnt_d = pf_cnt_p + 4'd1;
    end
  end

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ptw_cnt_q   <= 4'd0;
      rd_cnt_q    <= 4'd0;
      wr_cnt_q    <= 3'd0;
      pf_cnt_q    <= 4'd0;
      rout_cnt_q  <= 5'd0;
      s1_q        <= '0;
      s2_q        <= '0;
      s1_hold_v_q <= 1'b0;
      dp0_q       <= '0;
      dp1_q       <= '0;
      dp2_q       <= '0;
      ev_pend_q   <= '0;
      for (int i = 0; i < L2_MSHR_N; i++) mshr_q[i] <= '0;
      for (int i = 0; i < L2_VQD_N;  i++) vqd_q[i]  <= '0;
    end else begin
      ptw_cnt_q   <= ptw_cnt_d;
      rd_cnt_q    <= rd_cnt_d;
      wr_cnt_q    <= wr_cnt_d;
      pf_cnt_q    <= pf_cnt_d;
      rout_cnt_q  <= rout_cnt_d;
      s1_q        <= s1_d;
      s2_q        <= s2_d;
      s1_hold_v_q <= s1_hold_v_d;
      dp0_q       <= dp0_d;
      dp1_q       <= dp1_d;
      dp2_q       <= dp2_d;
      ev_pend_q   <= ev_pend_d;
      for (int i = 0; i < L2_MSHR_N; i++) mshr_q[i] <= mshr_d[i];
      for (int i = 0; i < L2_VQD_N;  i++) vqd_q[i]  <= vqd_s3[i];
    end
  end

  always_ff @(posedge clk) begin
    s2_meta_q      <= s2_meta_d;
    s1_hold_meta_q <= s1_hold_meta_d;
    for (int i = 0; i < L2_RDQ_N;  i++) ptw_q_q[i]     <= ptw_d[i];
    for (int i = 0; i < L2_RDQ_N;  i++) rd_q_q[i]      <= rd_d[i];
    for (int i = 0; i < L2_WRQ_N;  i++) wr_q_q[i]      <= wr_d[i];
    for (int i = 0; i < L2_PFQ_N;  i++) pf_q_q[i]      <= pf_d[i];
    for (int i = 0; i < L2_ROUT_N; i++) rout_q_q[i]    <= rout_d[i];
    for (int i = 0; i < L2_MSHR_N; i++) mshr_data_q[i] <= mshr_data_d[i];
    for (int i = 0; i < L2_VQD_N;  i++) begin
      vqd_wdata_q[i] <= vqd_wdata_s3[i];
      vqd_strb_q[i]  <= vqd_strb_s3[i];
    end
  end

`ifndef SYNTHESIS
  logic unused_ok;
  assign unused_ok = &{1'b0, free_mshr_s2_v, free_mshr_s2_any, free_vqd_s2_v, free_vqd_s2_any};
`endif

endmodule
`default_nettype wire
