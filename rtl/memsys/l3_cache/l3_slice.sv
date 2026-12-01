`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L3.cpp (AXI_L3::Slice)
// One independent 4 MiB TRUE 6T 1RW Shared L3 slice (4096 sets x 16 ways x 64 B, NINE, SRRIP).
// - Tag+Meta SRAM: ttg_sram_1rw(4096, 272, INIT_SWEEP=1, INIT_VAL=L3_SET_META_INIT), SVA !(re && we)
// - Data SRAMs: 16 x ttg_sram_1rw(4096, 512, MASK_W=64, INIT_SWEEP=0), SVA !(re && we) per way
// - 3-stage stallable Tag pipeline (tag_lat=3: S0->S1->S2->S3), 15-stage Data return pipeline (ret_lat=15)
// - 2-cycle dirty-victim Data SRAM eviction (Cycle 1 reads victim -> VQD, Cycle 2 writes new line)
module l3_slice
  import l3_pkg::*;
#(
  parameter logic [L3_SLICE_W-1:0] SLICE_ID = '0
) (
  input  logic                  clk,
  input  logic                  rst_n,
  // Step 1: Egress drain to l3_cache up_r_q
  input  logic                  egress_pop,
  output logic                  rout_valid,
  output l3_up_r_t              rout_head,
  // Step 2: Downstream DDR handshakes & AR/AW arbitration
  input  logic                  dn_ar_hs,
  input  logic [L3_MSHR_W-1:0]  dn_ar_hs_slot,
  input  logic                  dn_ar_cur_v,
  input  logic [L3_MSHR_W-1:0]  dn_ar_cur_slot,
  input  logic                  dn_r_hs,
  input  logic [L3_MSHR_W-1:0]  dn_r_slot,
  input  logic [255:0]          dn_r_data,
  input  logic                  dn_w_last_hs,
  input  logic [L3_VQD_W-1:0]   dn_w_slot,
  input  logic                  dn_b_hs,
  input  logic [L3_VQD_W-1:0]   dn_b_slot,
  output logic [L3_MSHR_N-1:0]  mshr_ar_cand_dem,
  output logic [L3_MSHR_N-1:0]  mshr_ar_cand_pf,
  output logic [31:0]           mshr_ar_addr   [L3_MSHR_N],
  output logic                  mshr_ar_len    [L3_MSHR_N],
  output logic                  mshr_ar_byp    [L3_MSHR_N],
  output logic [L3_VQD_N-1:0]   vqd_aw_cand,
  output logic [31:0]           vqd_aw_addr    [L3_VQD_N],
  output logic                  vqd_aw_len     [L3_VQD_N],
  output logic                  vqd_aw_byp     [L3_VQD_N],
  output logic                  vqd_q_byp      [L3_VQD_N],
  output logic [5:0]            vqd_byp_id     [L3_VQD_N],
  output logic [511:0]          vqd_wdata_q    [L3_VQD_N],
  output logic [63:0]           vqd_strb_q     [L3_VQD_N],
  // Stream Prefetcher train events (S3 and S4 kept separate so l3_cache prioritizes all S3 > S4)
  output logic                  pf_s3_trig_v,
  output logic [L3_LINE_W-1:0]  pf_s3_trig_line,
  output logic                  pf_s3_trig_miss,
  output logic                  pf_s4_trig_v,
  output logic [L3_LINE_W-1:0]  pf_s4_trig_line,
  // Step 5: Upstream ingress pushes (post-Step-4 occupancy exported)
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
    logic [31:0]          addr;
    logic [5:0]           up_id;
    logic                 len;
    logic [L3_MSHR_W-1:0] mshr_slot;
    logic [63:0]          strb;
    logic [511:0]         wdata;
  } tag_pipe_t;

  typedef struct packed {
    logic                v;
    logic [5:0]          up_id;
    logic                len;
    logic                is_byp_hi;
    logic [L3_WAY_W-1:0] way;
  } dp0_t;

  typedef struct packed {
    logic         v;
    logic [5:0]   up_id;
    logic         len;
    logic [511:0] data;
  } dp_t;

  typedef struct packed {
    l3_mshr_st_e state;
    logic [31:0] addr;
    logic        len;
    logic        is_pf;
    logic        is_bypass;
    logic        stale_drop;
    logic [1:0]  beats_done;
    logic [2:0]  waiter_cnt;
    logic [L3_WAIT_N-1:0][5:0] w_id;
    logic [L3_WAIT_N-1:0]      w_len;
  } mshr_ctrl_t;

  typedef struct packed {
    l3_vqd_st_e  state;
    logic [31:0] addr;
    logic        len;
    logic [5:0]  up_id;
    logic        is_bypass;
  } vqd_ctrl_t;

  typedef struct packed {
    logic                v;
    logic [L3_SET_W-1:0] set;
    logic [L3_WAY_W-1:0] way;
    logic [L3_VQD_W-1:0] vqd_slot;
    logic [511:0]        data;
  } ev_pend_t;

  // Queues
  l3_rd_req_t           rd_q_q   [L3_RDQ_N];
  logic [3:0]           rd_cnt_q;
  l3_wr_req_t           wr_q_q   [L3_WRQ_N];
  logic [3:0]           wr_cnt_q;
  logic [L3_LINE_W-1:0] pf_q_q   [L3_PFQ_N];
  logic [3:0]           pf_cnt_q;
  l3_up_r_t             rout_q_q [L3_ROUT_N];
  logic [4:0]           rout_cnt_q;

  // 3-stage Tag pipeline & 15-stage Data return pipeline
  tag_pipe_t                s1_q, s2_q, s3_q;
  logic [L3_SET_META_W-1:0] s2_meta_q, s3_meta_q;
  logic                     s1_hold_v_q;
  logic [L3_SET_META_W-1:0] s1_hold_meta_q;

  dp0_t dp0_q;
  dp_t  dp_q [1:L3_RET_LAT-1]; // dp_q[1]..dp_q[14]

  // MSHR / VQD / 2-cycle dirty-victim eviction state
  mshr_ctrl_t   mshr_q      [L3_MSHR_N];
  logic [511:0] mshr_data_q [L3_MSHR_N];
  vqd_ctrl_t    vqd_q       [L3_VQD_N];
  ev_pend_t     ev_pend_q;

  assign rout_valid = (rout_cnt_q != 5'd0);
  assign rout_head  = rout_q_q[0];

  // =========================================================================
  // TRUE 6T 1RW SRAMs: 1 Tag+Meta (4096x272) + 16 Way-Selected Data (4096x512)
  // =========================================================================
  logic                     tag_re, tag_we;
  logic [L3_SET_W-1:0]      tag_rset, tag_wset, tag_addr;
  logic [L3_SET_META_W-1:0] tag_wdata, tag_rdata;

  assign tag_addr = tag_we ? tag_wset : tag_rset;

  ttg_sram_1rw #(
    .DEPTH      (L3_SETS),
    .WIDTH      (L3_SET_META_W),
    .MASK_W     (1),
    .INIT_VAL   (L3_SET_META_INIT),
    .INIT_SWEEP (1'b1),
    .TAG        ("L3_TAG_META")
  ) u_tag_ram (
    .clk   (clk),
    .rst_n (rst_n),
    .en    (tag_re || tag_we),
    .we    (tag_we),
    .addr  (tag_addr),
    .wdata (tag_wdata),
    .wmask (1'b1),
    .rdata (tag_rdata)
  );

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(tag_re && tag_we));
`endif

  logic                data_re, data_we;
  logic [L3_WAY_W-1:0] data_way;
  logic [L3_SET_W-1:0] data_addr;
  logic [511:0]        data_wdata;
  logic [63:0]         data_wmask;
  logic [511:0]        data_rdata [L3_WAYS];

  for (genvar w = 0; w < L3_WAYS; w++) begin : g_data_way
    logic re_w, we_w;
    assign re_w = data_re && (data_way == L3_WAY_W'(w));
    assign we_w = data_we && (data_way == L3_WAY_W'(w));

    ttg_sram_1rw #(
      .DEPTH      (L3_SETS),
      .WIDTH      (512),
      .MASK_W     (64),
      .INIT_VAL   ('0),
      .INIT_SWEEP (1'b0),
      .TAG        ("L3_DATA")
    ) u_data_ram (
      .clk   (clk),
      .rst_n (rst_n),
      .en    (re_w || we_w),
      .we    (we_w),
      .addr  (data_addr),
      .wdata (data_wdata),
      .wmask (data_wmask),
      .rdata (data_rdata[w])
    );

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n) !(re_w && we_w));
`endif
  end

  // =========================================================================
  // Step 1 & Step 2: Egress Pop + Downstream DDR Handshakes -> *_s2 state
  // =========================================================================
  l3_up_r_t   rout_s1 [L3_ROUT_N];
  logic [4:0] rout_cnt_s1;
  always_comb begin
    for (int i = 0; i < L3_ROUT_N; i++) begin
      rout_s1[i] = (egress_pop && (i + 1 < L3_ROUT_N)) ? rout_q_q[i + 1] : rout_q_q[i];
    end
    rout_cnt_s1 = (egress_pop && (rout_cnt_q != 5'd0)) ? (rout_cnt_q - 5'd1) : rout_cnt_q;
  end

  mshr_ctrl_t   mshr_s2      [L3_MSHR_N];
  logic [511:0] mshr_data_s2 [L3_MSHR_N];
  vqd_ctrl_t    vqd_s2       [L3_VQD_N];
  logic [511:0] vqd_wdata_s2 [L3_VQD_N];
  logic [63:0]  vqd_strb_s2  [L3_VQD_N];

  always_comb begin
    logic [1:0] bd_n;
    bd_n = 2'd0;
    for (int i = 0; i < L3_MSHR_N; i++) begin
      mshr_s2[i]      = mshr_q[i];
      mshr_data_s2[i] = mshr_data_q[i];
    end
    for (int i = 0; i < L3_VQD_N; i++) begin
      vqd_s2[i]       = vqd_q[i];
      vqd_wdata_s2[i] = vqd_wdata_q[i];
      vqd_strb_s2[i]  = vqd_strb_q[i];
    end

    // Cycle 2 of dirty-victim eviction: capture victim 512b line from Data SRAM Q into VQD
    if (ev_pend_q.v) begin
      vqd_wdata_s2[ev_pend_q.vqd_slot] = data_rdata[ev_pend_q.way];
    end

    // Step 2.1: AR handshake completion
    if (dn_ar_hs && (mshr_s2[dn_ar_hs_slot].state == L3_MS_WAIT_AR)) begin
      mshr_s2[dn_ar_hs_slot].state      = L3_MS_WAIT_R;
      mshr_s2[dn_ar_hs_slot].beats_done = 2'd0;
    end

    // Step 2.2: R beat arrival
    if (dn_r_hs) begin
      if (mshr_s2[dn_r_slot].beats_done == 2'd0) begin
        mshr_data_s2[dn_r_slot][255:0] = dn_r_data;
      end else begin
        mshr_data_s2[dn_r_slot][511:256] = dn_r_data;
      end
      bd_n = mshr_s2[dn_r_slot].beats_done + 2'd1;
      mshr_s2[dn_r_slot].beats_done = bd_n;
      if (bd_n > {1'b0, mshr_s2[dn_r_slot].len}) begin
        mshr_s2[dn_r_slot].state = L3_MS_WAIT_REFILL;
      end
    end

    // Step 2.3: W last handshake -> L3_VQ_WAIT_B
    if (dn_w_last_hs) begin
      vqd_s2[dn_w_slot].state = L3_VQ_WAIT_B;
    end

    // Step 2.4: B response -> free VQD entry
    if (dn_b_hs) begin
      vqd_s2[dn_b_slot] = '0;
    end
  end

  // Downstream AR / AW candidates (post-Step-2.1..2.4 state, matching AXI_L3::step_downstream)
  always_comb begin
    for (int i = 0; i < L3_MSHR_N; i++) begin
      logic in_vqd, is_pure_pf, elig;
      in_vqd = 1'b0;
      for (int v = 0; v < L3_VQD_N; v++) begin
        if ((vqd_s2[v].state != L3_VQ_FREE) && (vqd_s2[v].addr[31:6] == mshr_s2[i].addr[31:6])) in_vqd = 1'b1;
      end
      is_pure_pf          = mshr_s2[i].is_pf && (mshr_s2[i].waiter_cnt == 3'd0);
      elig                = (mshr_s2[i].state == L3_MS_WAIT_AR) && !mshr_s2[i].stale_drop && !in_vqd;
      mshr_ar_cand_dem[i] = elig && !is_pure_pf;
      mshr_ar_cand_pf[i]  = elig && is_pure_pf;
      mshr_ar_addr[i]     = mshr_s2[i].addr;
      mshr_ar_len[i]      = mshr_s2[i].len;
      mshr_ar_byp[i]      = mshr_s2[i].is_bypass;
    end
    for (int v = 0; v < L3_VQD_N; v++) begin
      logic blk_mshr;
      blk_mshr = 1'b0;
      for (int i = 0; i < L3_MSHR_N; i++) begin
        if ((mshr_s2[i].state == L3_MS_WAIT_R || mshr_s2[i].state == L3_MS_WAIT_REFILL) &&
            (mshr_s2[i].addr[31:6] == vqd_s2[v].addr[31:6])) blk_mshr = 1'b1;
      end
      vqd_aw_cand[v] = (vqd_s2[v].state == L3_VQ_WAIT_AW) && !blk_mshr;
      vqd_aw_addr[v] = vqd_s2[v].addr;
      vqd_aw_len[v]  = vqd_s2[v].len;
      vqd_aw_byp[v]  = vqd_s2[v].is_bypass;
      vqd_q_byp[v]   = vqd_q[v].is_bypass;
      vqd_byp_id[v]  = vqd_q[v].up_id;
    end
  end

  // =========================================================================
  // Step 3: Advance 15-Stage Data Pipe + S3 Resolve + S1->S2->S3 Shift
  // =========================================================================
  l3_way_meta_t s3_ways [L3_WAYS];
  always_comb begin
    for (int w = 0; w < L3_WAYS; w++) begin
      s3_ways[w] = l3_way_meta_t'(s3_meta_q[w * L3_WAY_META_W +: L3_WAY_META_W]);
    end
  end

  logic [L3_WAYS-1:0]  s3_hit_vec;
  logic                s3_hit_any;
  logic [L3_WAY_W-1:0] s3_hit_way, s3_vic_way;
  logic [L3_SET_W-1:0] s3_set;
  logic [L3_TAG_W-1:0] s3_tag;

  assign s3_set = l3_set_of(s3_q.addr);
  assign s3_tag = l3_tag_of(s3_q.addr);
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

  // Free MSHR / VQD pickers for S3 Resolve
  logic [L3_MSHR_W-1:0] free_mshr_s2_idx;
  logic [L3_VQD_W-1:0]  free_vqd_s2_idx;
  always_comb begin
    free_mshr_s2_idx = '0;
    for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
      if (mshr_s2[i].state == L3_MS_FREE) free_mshr_s2_idx = L3_MSHR_W'(i);
    end
    free_vqd_s2_idx = '0;
    for (int i = L3_VQD_N - 1; i >= 0; i--) begin
      if (vqd_s2[i].state == L3_VQ_FREE) free_vqd_s2_idx = L3_VQD_W'(i);
    end
  end

  // S3 stall on 1RW Data SRAM conflict (ev_pend_q uses Data SRAM on Cycle 2)
  logic s3_needs_data, s3_stalled, s3_exec;
  assign s3_needs_data = s3_q.v && ((s3_q.kind == L3_OP_CACHE_WR) || (s3_q.kind == L3_OP_BYPASS_WR) ||
                                    (s3_q.kind == L3_OP_REFILL) || (s3_q.kind == L3_OP_DEMAND_RD) ||
                                    (s3_q.kind == L3_OP_BYPASS_RD));
  assign s3_stalled    = ev_pend_q.v && s3_needs_data;
  assign s3_exec       = s3_q.v && !s3_stalled;

  // Step 3 outputs
  mshr_ctrl_t   mshr_s3      [L3_MSHR_N];
  logic [511:0] mshr_data_s3 [L3_MSHR_N];
  vqd_ctrl_t    vqd_s3       [L3_VQD_N];
  logic [511:0] vqd_wdata_s3 [L3_VQD_N];
  logic [63:0]  vqd_strb_s3  [L3_VQD_N];
  l3_up_r_t     rout_s3      [L3_ROUT_N];
  logic [4:0]   rout_cnt_s3;
  dp0_t         dp0_d;
  dp_t          dp_d         [1:L3_RET_LAT-1];
  ev_pend_t     ev_pend_d;

  function automatic logic [L3_SET_META_W-1:0] pack_srrip_insert(
    input l3_way_meta_t       base_w [L3_WAYS],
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

  always_comb begin
    l3_way_meta_t         nw [L3_WAYS];
    l3_way_meta_t         ins_w;
    logic [L3_LINE_W-1:0] vic_line;
    logic                 vic_v, vic_dirty, pure_pf;
    logic [511:0]         ms_d;

    ins_w   = '0;
    pure_pf = 1'b0;
    ms_d    = '0;

    for (int i = 0; i < L3_MSHR_N; i++) begin
      mshr_s3[i]      = mshr_s2[i];
      mshr_data_s3[i] = mshr_data_s2[i];
    end
    for (int i = 0; i < L3_VQD_N; i++) begin
      vqd_s3[i]       = vqd_s2[i];
      vqd_wdata_s3[i] = vqd_wdata_s2[i];
      vqd_strb_s3[i]  = vqd_strb_s2[i];
    end
    for (int i = 0; i < L3_ROUT_N; i++) rout_s3[i] = rout_s1[i];
    rout_cnt_s3 = rout_cnt_s1;

    // 1. Advance 15-stage data_pipe: dp_q[14] -> r_out_q, dp_q[k-1] -> dp_d[k], dp0_q -> dp_d[1]
    if (dp_q[L3_RET_LAT-1].v) begin
      rout_s3[rout_cnt_s3[3:0]] = '{id: dp_q[L3_RET_LAT-1].up_id, len: dp_q[L3_RET_LAT-1].len,
                                    beat: 1'b0, data: dp_q[L3_RET_LAT-1].data};
      rout_cnt_s3 = rout_cnt_s3 + 5'd1;
    end
    for (int k = 2; k < L3_RET_LAT; k++) dp_d[k] = dp_q[k - 1];
    dp_d[1] = '0;
    if (dp0_q.v) begin
      dp_d[1].v     = 1'b1;
      dp_d[1].up_id = dp0_q.up_id;
      dp_d[1].len   = dp0_q.len;
      dp_d[1].data  = dp0_q.is_byp_hi ? {256'd0, data_rdata[dp0_q.way][511:256]}
                                      : data_rdata[dp0_q.way];
    end
    dp0_d = '0;

    // Default SRAM write/read controls & prefetcher trigger
    tag_we    = 1'b0;
    tag_wset  = s3_set;
    tag_wdata = s3_meta_q;

    data_re    = 1'b0;
    data_we    = ev_pend_q.v;
    data_way   = ev_pend_q.way;
    data_addr  = ev_pend_q.set;
    data_wdata = ev_pend_q.data;
    data_wmask = 64'hFFFF_FFFF_FFFF_FFFF;
    ev_pend_d  = '0;

    pf_s3_trig_v    = 1'b0;
    pf_s3_trig_line = '0;
    pf_s3_trig_miss = 1'b0;

    for (int w = 0; w < L3_WAYS; w++) nw[w] = s3_ways[w];
    vic_v     = s3_ways[s3_vic_way].v;
    vic_dirty = s3_ways[s3_vic_way].d;
    vic_line  = l3_line_of_sst(SLICE_ID, s3_set, s3_ways[s3_vic_way].tag);

    if (s3_exec) begin
      case (s3_q.kind)
        L3_OP_DEMAND_RD: begin
          pf_s3_trig_v    = 1'b1;
          pf_s3_trig_line = s3_q.addr[31:6];
          pf_s3_trig_miss = !s3_hit_any;
          if (s3_hit_any) begin
            nw[s3_hit_way].rrpv = 2'd0;
            nw[s3_hit_way].pf   = 1'b0;
            tag_we    = 1'b1;
            tag_wdata = pack_ways(nw);
            data_re   = 1'b1;
            data_way  = s3_hit_way;
            data_addr = s3_set;
            dp0_d     = '{v: 1'b1, up_id: s3_q.up_id, len: s3_q.len, is_byp_hi: 1'b0, way: s3_hit_way};
          end else begin
            mshr_s3[free_mshr_s2_idx]            = '0;
            mshr_s3[free_mshr_s2_idx].state      = L3_MS_WAIT_AR;
            mshr_s3[free_mshr_s2_idx].addr       = {s3_q.addr[31:6], 6'd0};
            mshr_s3[free_mshr_s2_idx].len        = 1'b1;
            mshr_s3[free_mshr_s2_idx].waiter_cnt = 3'd1;
            mshr_s3[free_mshr_s2_idx].w_id[0]    = s3_q.up_id;
            mshr_s3[free_mshr_s2_idx].w_len[0]   = s3_q.len;
          end
        end

        L3_OP_BYPASS_RD: begin
          if (s3_hit_any) begin
            data_re   = 1'b1;
            data_way  = s3_hit_way;
            data_addr = s3_set;
            dp0_d     = '{v: 1'b1, up_id: s3_q.up_id, len: s3_q.len,
                          is_byp_hi: (!s3_q.len && s3_q.addr[5]), way: s3_hit_way};
          end else begin
            mshr_s3[free_mshr_s2_idx]            = '0;
            mshr_s3[free_mshr_s2_idx].state      = L3_MS_WAIT_AR;
            mshr_s3[free_mshr_s2_idx].addr       = s3_q.addr;
            mshr_s3[free_mshr_s2_idx].len        = s3_q.len;
            mshr_s3[free_mshr_s2_idx].is_bypass  = 1'b1;
            mshr_s3[free_mshr_s2_idx].waiter_cnt = 3'd1;
            mshr_s3[free_mshr_s2_idx].w_id[0]    = s3_q.up_id;
            mshr_s3[free_mshr_s2_idx].w_len[0]   = s3_q.len;
          end
        end

        L3_OP_PREFETCH: begin
          if (!s3_hit_any) begin
            mshr_s3[free_mshr_s2_idx]            = '0;
            mshr_s3[free_mshr_s2_idx].state      = L3_MS_WAIT_AR;
            mshr_s3[free_mshr_s2_idx].addr       = {s3_q.addr[31:6], 6'd0};
            mshr_s3[free_mshr_s2_idx].len        = 1'b1;
            mshr_s3[free_mshr_s2_idx].is_pf      = 1'b1;
            mshr_s3[free_mshr_s2_idx].waiter_cnt = 3'd0;
          end
        end

        L3_OP_CACHE_WR: begin
          tag_we = 1'b1;
          if (s3_hit_any) begin
            nw[s3_hit_way].d    = 1'b1;
            nw[s3_hit_way].pf   = 1'b0;
            nw[s3_hit_way].rrpv = 2'd0;
            tag_wdata  = pack_ways(nw);
            data_we    = 1'b1;
            data_way   = s3_hit_way;
            data_addr  = s3_set;
            data_wdata = s3_q.wdata;
            data_wmask = s3_q.strb;
          end else begin
            ins_w     = '{v: 1'b1, d: 1'b1, pf: 1'b0, tag: s3_tag, rrpv: 2'd2};
            tag_wdata = pack_srrip_insert(s3_ways, s3_vic_way, ins_w);
            if (vic_v && vic_dirty) begin
              vqd_s3[free_vqd_s2_idx]      = '{state: L3_VQ_WAIT_AW, addr: {vic_line, 6'd0}, len: 1'b1,
                                               up_id: 6'd0, is_bypass: 1'b0};
              vqd_strb_s3[free_vqd_s2_idx] = 64'hFFFF_FFFF_FFFF_FFFF;
              data_re   = 1'b1;
              data_way  = s3_vic_way;
              data_addr = s3_set;
              ev_pend_d = '{v: 1'b1, set: s3_set, way: s3_vic_way,
                            vqd_slot: free_vqd_s2_idx, data: s3_q.wdata};
            end else begin
              data_we    = 1'b1;
              data_way   = s3_vic_way;
              data_addr  = s3_set;
              data_wdata = s3_q.wdata;
              data_wmask = 64'hFFFF_FFFF_FFFF_FFFF;
            end
          end
        end

        L3_OP_BYPASS_WR: begin
          if (s3_hit_any) begin
            data_we   = 1'b1;
            data_way  = s3_hit_way;
            data_addr = s3_set;
            if (!s3_q.len && s3_q.addr[5]) begin
              data_wdata = {s3_q.wdata[255:0], 256'd0};
              data_wmask = {s3_q.strb[31:0], 32'd0};
            end else begin
              data_wdata = s3_q.wdata;
              data_wmask = s3_q.strb;
            end
          end
          vqd_s3[free_vqd_s2_idx]       = '{state: L3_VQ_WAIT_AW, addr: s3_q.addr, len: s3_q.len,
                                            up_id: s3_q.up_id, is_bypass: 1'b1};
          vqd_wdata_s3[free_vqd_s2_idx] = s3_q.wdata;
          vqd_strb_s3[free_vqd_s2_idx]  = s3_q.strb;
        end

        L3_OP_REFILL: begin
          ms_d = mshr_data_s2[s3_q.mshr_slot];
          if (mshr_s2[s3_q.mshr_slot].stale_drop) begin
            mshr_s3[s3_q.mshr_slot] = '0;
          end else begin
            if (!mshr_s2[s3_q.mshr_slot].is_bypass) begin
              tag_we = 1'b1;
              if (s3_hit_any) begin
                nw[s3_hit_way].rrpv = 2'd0;
                tag_wdata = pack_ways(nw);
                if (!s3_ways[s3_hit_way].d) begin
                  data_we    = 1'b1;
                  data_way   = s3_hit_way;
                  data_addr  = s3_set;
                  data_wdata = ms_d;
                  data_wmask = 64'hFFFF_FFFF_FFFF_FFFF;
                end
              end else begin
                pure_pf   = mshr_s2[s3_q.mshr_slot].is_pf && (mshr_s2[s3_q.mshr_slot].waiter_cnt == 3'd0);
                ins_w     = '{v: 1'b1, d: 1'b0, pf: pure_pf, tag: s3_tag, rrpv: 2'd2};
                tag_wdata = pack_srrip_insert(s3_ways, s3_vic_way, ins_w);
                if (vic_v && vic_dirty) begin
                  vqd_s3[free_vqd_s2_idx]      = '{state: L3_VQ_WAIT_AW, addr: {vic_line, 6'd0}, len: 1'b1,
                                                   up_id: 6'd0, is_bypass: 1'b0};
                  vqd_strb_s3[free_vqd_s2_idx] = 64'hFFFF_FFFF_FFFF_FFFF;
                  data_re   = 1'b1;
                  data_way  = s3_vic_way;
                  data_addr = s3_set;
                  ev_pend_d = '{v: 1'b1, set: s3_set, way: s3_vic_way,
                                vqd_slot: free_vqd_s2_idx, data: ms_d};
                end else begin
                  data_we    = 1'b1;
                  data_way   = s3_vic_way;
                  data_addr  = s3_set;
                  data_wdata = ms_d;
                  data_wmask = 64'hFFFF_FFFF_FFFF_FFFF;
                end
              end
            end
            for (int wi = 0; wi < L3_WAIT_N; wi++) begin
              if (3'(wi) < mshr_s2[s3_q.mshr_slot].waiter_cnt) begin
                rout_s3[rout_cnt_s3[3:0]] = '{id: mshr_s2[s3_q.mshr_slot].w_id[wi],
                                              len: mshr_s2[s3_q.mshr_slot].w_len[wi],
                                              beat: 1'b0, data: ms_d};
                rout_cnt_s3 = rout_cnt_s3 + 5'd1;
              end
            end
            mshr_s3[s3_q.mshr_slot] = '0;
          end
        end

        default: begin
        end
      endcase
    end
  end

  // Post-Step-3 3-stage Tag pipe state (S3->S2 and S3->S1 metadata forwarding)
  tag_pipe_t                s3_d, s2_d, s1_after_s3;
  logic [L3_SET_META_W-1:0] s3_meta_d, s2_meta_d;
  logic                     s1_hold_v_d;
  logic [L3_SET_META_W-1:0] s1_hold_meta_d;

  always_comb begin
    logic [L3_SET_META_W-1:0] s1_meta_cur;
    s1_meta_cur = s1_hold_v_q ? s1_hold_meta_q : tag_rdata;
    if (s3_stalled) begin
      s3_d           = s3_q;
      s3_meta_d      = s3_meta_q;
      s2_d           = s2_q;
      s2_meta_d      = s2_meta_q;
      s1_after_s3    = s1_q;
      s1_hold_v_d    = s1_q.v;
      s1_hold_meta_d = s1_meta_cur;
    end else begin
      s3_d           = s2_q;
      s3_meta_d      = (tag_we && s2_q.v && (l3_set_of(s2_q.addr) == tag_wset)) ? tag_wdata : s2_meta_q;
      s2_d           = s1_q;
      s2_meta_d      = (tag_we && s1_q.v && (l3_set_of(s1_q.addr) == tag_wset)) ? tag_wdata : s1_meta_cur;
      s1_after_s3    = '0;
      s1_hold_v_d    = 1'b0;
      s1_hold_meta_d = s1_hold_meta_q;
    end
  end

  // =========================================================================
  // Step 4: S0 Credit Arbitration (Refill > Write > Demand/Bypass > Prefetch)
  // =========================================================================
  function automatic logic in_tp_line(
    input logic p3_v, input logic [L3_LINE_W-1:0] p3_ln,
    input logic p2_v, input logic [L3_LINE_W-1:0] p2_ln,
    input logic p1_v, input logic [L3_LINE_W-1:0] p1_ln,
    input logic [L3_LINE_W-1:0] ln
  );
    return (p3_v && (p3_ln == ln)) || (p2_v && (p2_ln == ln)) || (p1_v && (p1_ln == ln));
  endfunction

  function automatic logic refill_in_tp(
    input logic p3_v, input l3_op_e p3_k, input logic [L3_MSHR_W-1:0] p3_sl,
    input logic p2_v, input l3_op_e p2_k, input logic [L3_MSHR_W-1:0] p2_sl,
    input logic p1_v, input l3_op_e p1_k, input logic [L3_MSHR_W-1:0] p1_sl,
    input logic [L3_MSHR_W-1:0] sl
  );
    return (p3_v && (p3_k == L3_OP_REFILL) && (p3_sl == sl)) ||
           (p2_v && (p2_k == L3_OP_REFILL) && (p2_sl == sl)) ||
           (p1_v && (p1_k == L3_OP_REFILL) && (p1_sl == sl));
  endfunction

  logic [3:0] tp_mshr, tp_pf, tp_vqd, free_mshr_s3, free_vqd_s3, inf_pf_s3;
  logic [3:0] avail_mshr, avail_vqd;
  logic [4:0] tp_rout, dp_rout, used_rout, avail_rout;

  always_comb begin
    tp_mshr = 4'd0; tp_pf = 4'd0; tp_vqd = 4'd0; tp_rout = 5'd0;
    for (int k = 0; k < 3; k++) begin
      logic                 pv;
      l3_op_e               pk;
      logic [L3_MSHR_W-1:0] psl;
      pv  = (k == 0) ? s3_d.v         : (k == 1) ? s2_d.v         : s1_after_s3.v;
      pk  = (k == 0) ? s3_d.kind      : (k == 1) ? s2_d.kind      : s1_after_s3.kind;
      psl = (k == 0) ? s3_d.mshr_slot : (k == 1) ? s2_d.mshr_slot : s1_after_s3.mshr_slot;
      if (pv) begin
        if ((pk == L3_OP_DEMAND_RD) || (pk == L3_OP_BYPASS_RD)) begin
          tp_mshr = tp_mshr + 4'd1;
          tp_rout = tp_rout + 5'd1;
        end else if (pk == L3_OP_PREFETCH) begin
          tp_mshr = tp_mshr + 4'd1;
          tp_pf   = tp_pf + 4'd1;
        end else if ((pk == L3_OP_CACHE_WR) || (pk == L3_OP_BYPASS_WR)) begin
          tp_vqd  = tp_vqd + 4'd1;
        end else if (pk == L3_OP_REFILL) begin
          if (!mshr_s3[psl].stale_drop && !mshr_s3[psl].is_bypass) tp_vqd = tp_vqd + 4'd1;
          tp_rout = tp_rout + {2'b0, mshr_s3[psl].waiter_cnt};
        end
      end
    end
    free_mshr_s3 = 4'd0; inf_pf_s3 = 4'd0;
    for (int i = 0; i < L3_MSHR_N; i++) begin
      if (mshr_s3[i].state == L3_MS_FREE) free_mshr_s3 = free_mshr_s3 + 4'd1;
      if ((mshr_s3[i].state != L3_MS_FREE) && mshr_s3[i].is_pf &&
          (mshr_s3[i].waiter_cnt == 3'd0) && !mshr_s3[i].stale_drop) inf_pf_s3 = inf_pf_s3 + 4'd1;
    end
    free_vqd_s3 = 4'd0;
    for (int i = 0; i < L3_VQD_N; i++) begin
      if (vqd_s3[i].state == L3_VQ_FREE) free_vqd_s3 = free_vqd_s3 + 4'd1;
    end
    dp_rout = {4'd0, dp0_d.v};
    for (int k = 1; k < L3_RET_LAT; k++) dp_rout = dp_rout + {4'd0, dp_d[k].v};
    avail_mshr = (free_mshr_s3 > tp_mshr) ? (free_mshr_s3 - tp_mshr) : 4'd0;
    avail_vqd  = (free_vqd_s3  > tp_vqd)  ? (free_vqd_s3  - tp_vqd)  : 4'd0;
    used_rout  = rout_cnt_s3 + dp_rout + tp_rout;
    avail_rout = (5'(L3_ROUT_N) > used_rout) ? (5'(L3_ROUT_N) - used_rout) : 5'd0;
  end

  // S0 decision outputs -> *_d state
  tag_pipe_t    s1_d;
  mshr_ctrl_t   mshr_d      [L3_MSHR_N];
  logic [511:0] mshr_data_d [L3_MSHR_N];
  l3_up_r_t     rout_d      [L3_ROUT_N];
  logic [4:0]   rout_cnt_d;
  logic         pop_wr, pop_rd, pop_pf;

  always_comb begin
    logic                 s0_done, tag_avail;
    l3_wr_req_t           wreq;
    l3_rd_req_t           rreq;
    logic [L3_LINE_W-1:0] wln, rln, pln;
    logic                 in_vqd, blk, haz, ms_hit, drop_pf;
    logic [L3_MSHR_W-1:0] ms_idx;

    wreq = '0; rreq = '0;
    wln = '0; rln = '0; pln = '0;
    in_vqd = 1'b0; blk = 1'b0; haz = 1'b0; ms_hit = 1'b0; drop_pf = 1'b0;
    ms_idx = '0;

    for (int i = 0; i < L3_MSHR_N; i++) begin
      mshr_d[i]      = mshr_s3[i];
      mshr_data_d[i] = mshr_data_s3[i];
    end
    for (int i = 0; i < L3_ROUT_N; i++) rout_d[i] = rout_s3[i];
    rout_cnt_d = rout_cnt_s3;

    s1_d            = s1_after_s3;
    tag_re          = 1'b0;
    tag_rset        = '0;
    pop_wr          = 1'b0;
    pop_rd          = 1'b0;
    pop_pf          = 1'b0;
    pf_s4_trig_v    = 1'b0;
    pf_s4_trig_line = '0;
    s0_done         = 1'b0;
    tag_avail       = !s3_stalled && !tag_we;

    // Priority 1: Refill (WAIT_REFILL MSHRs)
    for (int i = 0; i < L3_MSHR_N; i++) begin
      if (!s0_done && (mshr_s3[i].state == L3_MS_WAIT_REFILL) &&
          !refill_in_tp(s3_d.v, s3_d.kind, s3_d.mshr_slot, s2_d.v, s2_d.kind, s2_d.mshr_slot,
                        s1_after_s3.v, s1_after_s3.kind, s1_after_s3.mshr_slot, L3_MSHR_W'(i))) begin
        if (mshr_s3[i].stale_drop) begin
          mshr_d[i] = '0;
          s0_done   = 1'b1;
        end else if (mshr_s3[i].is_bypass) begin
          if (avail_rout >= {2'b0, mshr_s3[i].waiter_cnt}) begin
            for (int wi = 0; wi < L3_WAIT_N; wi++) begin
              if (3'(wi) < mshr_s3[i].waiter_cnt) begin
                rout_d[rout_cnt_d[3:0]] = '{id: mshr_s3[i].w_id[wi], len: mshr_s3[i].w_len[wi],
                                            beat: 1'b0, data: mshr_data_s3[i]};
                rout_cnt_d = rout_cnt_d + 5'd1;
              end
            end
            mshr_d[i] = '0;
            s0_done   = 1'b1;
          end
        end else if (tag_avail &&
                     !in_tp_line(s3_d.v, s3_d.addr[31:6], s2_d.v, s2_d.addr[31:6],
                                 s1_after_s3.v, s1_after_s3.addr[31:6], mshr_s3[i].addr[31:6]) &&
                     (avail_vqd >= 4'd1) && (avail_rout >= {2'b0, mshr_s3[i].waiter_cnt})) begin
          s1_d           = '0;
          s1_d.v         = 1'b1;
          s1_d.kind      = L3_OP_REFILL;
          s1_d.addr      = mshr_s3[i].addr;
          s1_d.mshr_slot = L3_MSHR_W'(i);
          tag_re         = 1'b1;
          tag_rset       = l3_set_of(mshr_s3[i].addr);
          s0_done        = 1'b1;
        end
      end
    end

    // Priority 2: L2 Writeback / Bypass Write (wr_q[0])
    if (!s0_done && tag_avail && (wr_cnt_q != 4'd0)) begin
      wreq   = wr_q_q[0];
      wln    = wreq.addr[31:6];
      in_vqd = 1'b0;
      for (int v = 0; v < L3_VQD_N; v++) begin
        if ((vqd_s3[v].state != L3_VQ_FREE) && (vqd_s3[v].addr[31:6] == wln)) in_vqd = 1'b1;
      end
      ms_hit = 1'b0; ms_idx = '0;
      for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
        if ((mshr_s3[i].state != L3_MS_FREE) && !mshr_s3[i].stale_drop && (mshr_s3[i].addr[31:6] == wln)) begin
          ms_hit = 1'b1;
          ms_idx = L3_MSHR_W'(i);
        end
      end
      blk = in_tp_line(s3_d.v, s3_d.addr[31:6], s2_d.v, s2_d.addr[31:6],
                       s1_after_s3.v, s1_after_s3.addr[31:6], wln) ||
            in_vqd || (avail_vqd < 4'd1);
      if (!blk && ms_hit) begin
        if (!wreq.is_bypass && mshr_s3[ms_idx].is_pf && (mshr_s3[ms_idx].waiter_cnt == 3'd0)) begin
          if ((mshr_s3[ms_idx].state == L3_MS_WAIT_AR) && !(dn_ar_cur_v && (dn_ar_cur_slot == ms_idx))) begin
            mshr_d[ms_idx] = '0;
          end else begin
            mshr_d[ms_idx].stale_drop = 1'b1;
          end
        end else begin
          blk = 1'b1;
        end
      end
      if (!blk) begin
        s1_d = '{v: 1'b1, kind: (wreq.is_bypass ? L3_OP_BYPASS_WR : L3_OP_CACHE_WR),
                 addr: wreq.addr, up_id: wreq.up_id, len: wreq.len,
                 mshr_slot: '0, strb: wreq.strb, wdata: wreq.data};
        tag_re   = 1'b1;
        tag_rset = l3_set_of(wreq.addr);
        pop_wr   = 1'b1;
        s0_done  = 1'b1;
      end
    end

    // Priority 3: Demand / Bypass Read (rd_q[0])
    if (!s0_done && tag_avail && (rd_cnt_q != 4'd0)) begin
      rreq = rd_q_q[0];
      rln  = rreq.addr[31:6];
      haz  = in_tp_line(s3_d.v, s3_d.addr[31:6], s2_d.v, s2_d.addr[31:6],
                        s1_after_s3.v, s1_after_s3.addr[31:6], rln);
      for (int w = 0; w < L3_WRQ_N; w++) begin
        if ((4'(w) < wr_cnt_q) && (wr_q_q[w].addr[31:6] == rln)) haz = 1'b1;
      end
      for (int v = 0; v < L3_VQD_N; v++) begin
        if ((vqd_s3[v].state != L3_VQ_FREE) && (vqd_s3[v].addr[31:6] == rln)) haz = 1'b1;
      end
      ms_hit = 1'b0; ms_idx = '0;
      for (int i = L3_MSHR_N - 1; i >= 0; i--) begin
        if ((mshr_s3[i].state != L3_MS_FREE) && !mshr_s3[i].stale_drop && (mshr_s3[i].addr[31:6] == rln)) begin
          ms_hit = 1'b1;
          ms_idx = L3_MSHR_W'(i);
        end
      end
      if (!haz) begin
        if (ms_hit) begin
          if (!rreq.is_bypass && !mshr_s3[ms_idx].is_bypass &&
              (mshr_s3[ms_idx].waiter_cnt < 3'(L3_WAIT_N)) &&
              !refill_in_tp(s3_d.v, s3_d.kind, s3_d.mshr_slot, s2_d.v, s2_d.kind, s2_d.mshr_slot,
                            s1_after_s3.v, s1_after_s3.kind, s1_after_s3.mshr_slot, ms_idx)) begin
            if (mshr_s3[ms_idx].is_pf && (mshr_s3[ms_idx].waiter_cnt == 3'd0)) begin
              mshr_d[ms_idx].is_pf = 1'b0;
            end
            mshr_d[ms_idx].w_id[mshr_s3[ms_idx].waiter_cnt[1:0]]  = rreq.up_id;
            mshr_d[ms_idx].w_len[mshr_s3[ms_idx].waiter_cnt[1:0]] = rreq.len;
            mshr_d[ms_idx].waiter_cnt = mshr_s3[ms_idx].waiter_cnt + 3'd1;
            pf_s4_trig_v    = 1'b1;
            pf_s4_trig_line = rln;
            pop_rd          = 1'b1;
            s0_done         = 1'b1;
          end
        end else if ((avail_mshr >= 4'd1) && (avail_rout >= 5'd1)) begin
          s1_d = '{v: 1'b1, kind: (rreq.is_bypass ? L3_OP_BYPASS_RD : L3_OP_DEMAND_RD),
                   addr: rreq.addr, up_id: rreq.up_id, len: rreq.len,
                   mshr_slot: '0, strb: '0, wdata: '0};
          tag_re   = 1'b1;
          tag_rset = l3_set_of(rreq.addr);
          pop_rd   = 1'b1;
          s0_done  = 1'b1;
        end
      end
    end

    // Priority 4: Hardware Stream Prefetch (pf_q[0], only when rd_q & wr_q are empty)
    if (!s0_done && tag_avail && (pf_cnt_q != 4'd0) && (rd_cnt_q == 4'd0) && (wr_cnt_q == 4'd0)) begin
      pln     = pf_q_q[0];
      drop_pf = in_tp_line(s3_d.v, s3_d.addr[31:6], s2_d.v, s2_d.addr[31:6],
                           s1_after_s3.v, s1_after_s3.addr[31:6], pln);
      for (int v = 0; v < L3_VQD_N; v++) begin
        if ((vqd_s3[v].state != L3_VQ_FREE) && (vqd_s3[v].addr[31:6] == pln)) drop_pf = 1'b1;
      end
      for (int i = 0; i < L3_MSHR_N; i++) begin
        if ((mshr_s3[i].state != L3_MS_FREE) && (mshr_s3[i].addr[31:6] == pln)) drop_pf = 1'b1;
      end
      if (drop_pf) begin
        pop_pf  = 1'b1;
        s0_done = 1'b1;
      end else if ((avail_mshr > 4'(L3_PF_RES)) && ((inf_pf_s3 + tp_pf) < 4'(L3_PF_MAX_INF))) begin
        s1_d = '{v: 1'b1, kind: L3_OP_PREFETCH, addr: {pln, 6'd0}, up_id: 6'd0, len: 1'b1,
                 mshr_slot: '0, strb: '0, wdata: '0};
        tag_re   = 1'b1;
        tag_rset = l3_set_of({pln, 6'd0});
        pop_pf   = 1'b1;
        s0_done  = 1'b1;
      end
    end
  end

  // =========================================================================
  // Step 5: Queue Pop + Push (split into Block A / Block B to prevent UNOPTFLAT)
  // =========================================================================
  l3_wr_req_t           wr_p [L3_WRQ_N], wr_d [L3_WRQ_N];
  logic [3:0]           wr_cnt_p, wr_cnt_d;
  l3_rd_req_t           rd_p [L3_RDQ_N], rd_d [L3_RDQ_N];
  logic [3:0]           rd_cnt_p, rd_cnt_d;
  logic [L3_LINE_W-1:0] pf_p [L3_PFQ_N], pf_d [L3_PFQ_N];
  logic [3:0]           pf_cnt_p, pf_cnt_d;

  // Block A: post-Step-4 pops & occupancy export
  always_comb begin
    for (int i = 0; i < L3_WRQ_N; i++) wr_p[i] = (pop_wr && (i + 1 < L3_WRQ_N)) ? wr_q_q[i + 1] : wr_q_q[i];
    wr_cnt_p   = pop_wr ? (wr_cnt_q - 4'd1) : wr_cnt_q;
    wr_q_cnt_p = wr_cnt_p;

    for (int i = 0; i < L3_RDQ_N; i++) rd_p[i] = (pop_rd && (i + 1 < L3_RDQ_N)) ? rd_q_q[i + 1] : rd_q_q[i];
    rd_cnt_p   = pop_rd ? (rd_cnt_q - 4'd1) : rd_cnt_q;
    rd_q_cnt_p = rd_cnt_p;

    for (int i = 0; i < L3_PFQ_N; i++) pf_p[i] = (pop_pf && (i + 1 < L3_PFQ_N)) ? pf_q_q[i + 1] : pf_q_q[i];
    pf_cnt_p      = pop_pf ? (pf_cnt_q - 4'd1) : pf_cnt_q;
    pf_q_has_room = (pf_cnt_p < 4'(L3_PFQ_N));
  end

  // Block B: Step 5 pushes
  always_comb begin
    logic pf_dup;
    for (int i = 0; i < L3_WRQ_N; i++) wr_d[i] = wr_p[i];
    wr_cnt_d = wr_cnt_p;
    if (wr_push_v && (wr_cnt_p < 4'(L3_WRQ_N))) begin
      wr_d[wr_cnt_p[2:0]] = wr_push_req;
      wr_cnt_d = wr_cnt_p + 4'd1;
    end

    for (int i = 0; i < L3_RDQ_N; i++) rd_d[i] = rd_p[i];
    rd_cnt_d = rd_cnt_p;
    if (rd_push_v && (rd_cnt_p < 4'(L3_RDQ_N))) begin
      rd_d[rd_cnt_p[2:0]] = rd_push_req;
      rd_cnt_d = rd_cnt_p + 4'd1;
    end

    pf_dup = 1'b0;
    for (int i = 0; i < L3_PFQ_N; i++) begin
      if ((4'(i) < pf_cnt_p) && (pf_p[i] == pf_push_line)) pf_dup = 1'b1;
    end
    for (int i = 0; i < L3_PFQ_N; i++) pf_d[i] = pf_p[i];
    pf_cnt_d = pf_cnt_p;
    if (pf_push_v && pf_q_has_room && !pf_dup) begin
      pf_d[pf_cnt_p[2:0]] = pf_push_line;
      pf_cnt_d = pf_cnt_p + 4'd1;
    end
  end

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rd_cnt_q    <= 4'd0;
      wr_cnt_q    <= 4'd0;
      pf_cnt_q    <= 4'd0;
      rout_cnt_q  <= 5'd0;
      s1_q        <= '0;
      s2_q        <= '0;
      s3_q        <= '0;
      s1_hold_v_q <= 1'b0;
      dp0_q       <= '0;
      for (int k = 1; k < L3_RET_LAT; k++) dp_q[k] <= '0;
      ev_pend_q   <= '0;
      for (int i = 0; i < L3_MSHR_N; i++) mshr_q[i] <= '0;
      for (int i = 0; i < L3_VQD_N;  i++) vqd_q[i]  <= '0;
    end else begin
      rd_cnt_q    <= rd_cnt_d;
      wr_cnt_q    <= wr_cnt_d;
      pf_cnt_q    <= pf_cnt_d;
      rout_cnt_q  <= rout_cnt_d;
      s1_q        <= s1_d;
      s2_q        <= s2_d;
      s3_q        <= s3_d;
      s1_hold_v_q <= s1_hold_v_d;
      dp0_q       <= dp0_d;
      for (int k = 1; k < L3_RET_LAT; k++) dp_q[k] <= dp_d[k];
      ev_pend_q   <= ev_pend_d;
      for (int i = 0; i < L3_MSHR_N; i++) mshr_q[i] <= mshr_d[i];
      for (int i = 0; i < L3_VQD_N;  i++) vqd_q[i]  <= vqd_s3[i];
    end
  end

  always_ff @(posedge clk) begin
    s2_meta_q      <= s2_meta_d;
    s3_meta_q      <= s3_meta_d;
    s1_hold_meta_q <= s1_hold_meta_d;
    for (int i = 0; i < L3_RDQ_N;  i++) rd_q_q[i]      <= rd_d[i];
    for (int i = 0; i < L3_WRQ_N;  i++) wr_q_q[i]      <= wr_d[i];
    for (int i = 0; i < L3_PFQ_N;  i++) pf_q_q[i]      <= pf_d[i];
    for (int i = 0; i < L3_ROUT_N; i++) rout_q_q[i]    <= rout_d[i];
    for (int i = 0; i < L3_MSHR_N; i++) mshr_data_q[i] <= mshr_data_d[i];
    for (int i = 0; i < L3_VQD_N;  i++) begin
      vqd_wdata_q[i] <= vqd_wdata_s3[i];
      vqd_strb_q[i]  <= vqd_strb_s3[i];
    end
  end
endmodule
`default_nettype wire
