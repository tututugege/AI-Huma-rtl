// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlock (comb_response / comb_request / seq)
`default_nettype none

// LSU / ICache / PTW <-> DCache VIPT 4-color PA probe routing + direct PTW -> L2 (MASTER_PTW_R) channel.
module mem_route import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic clk,
  input  logic rst_n,
  // DCache response
  input  logic        dcache_resp_load_valid     [NLD],
  input  logic [31:0] dcache_resp_load_req_id    [NLD],
  input  logic [XLEN_BITS-1:0] dcache_resp_load_data [NLD],
  input  logic [1:0]  dcache_resp_load_replay       [NLD],
  input  logic        dcache_resp_s3_valid          [NLD],
  input  logic [31:0] dcache_resp_s3_req_id         [NLD],
  input  logic [1:0]  dcache_resp_s3_replay         [NLD],
  input  logic        dcache_resp_s3_verify_fail    [NLD],
  input  logic        dcache_resp_s3_utag_misp      [NLD],
  input  logic        dcache_resp_s3_wb_fwd         [NLD],
  input  logic        dcache_resp_s3_tlb_cancel     [NLD],
  input  logic        dcache_wb_fwd_valid           [NLD],
  input  logic [31:0] dcache_wb_fwd_id           [NLD],
  input  logic [XLEN_BITS-1:0] dcache_wb_fwd_data [NLD],
  input  logic        dcache_p3_wb_byp,
  input  logic [XLEN_BITS-1:0] dcache_p3_wb_data,
  input  logic        dcache_resp_load3_retry,
  input  logic        dcache_resp_load3_bconf,
  input  logic        dcache_dirty_evict_valid,
  input  logic [FILL_LINE_W-1:0] dcache_dirty_evict_line,
  input  logic [DCACHE_WB_ENTRIES-1:0] dcache_wb_valid_mask,
  input  logic [FILL_LINE_W-1:0] dcache_wb_line_addr [DCACHE_WB_ENTRIES],
  input  logic        dcache_resp_store_valid   [NST],
  input  logic [31:0] dcache_resp_store_req_id  [NST],
  input  logic [1:0]  dcache_resp_store_replay  [NST],
  input  logic        dcache_resp_mshr_fill,
  input  logic [FILL_LINE_W-1:0] dcache_resp_mshr_fill_line,
  // LSU requests
  input  logic               lsu_req_load_valid        [NLD],
  input  logic               lsu_req_load_pa_known     [NLD],
  input  logic [PA_BITS-1:0] lsu_req_load_addr         [NLD],
  input  logic [LD_ID_W-1:0] lsu_req_load_req_id       [NLD],
  input  logic               lsu_req_load_replay       [NLD],
  input  logic [31:0]        lsu_req_load_pc           [NLD],
  input  logic [38:0]        lsu_req_load_va           [NLD],
  input  logic [DCACHE_UTAG_BITS-1:0] lsu_req_load_utag [NLD],
  input  logic               lsu_req_load_utag_v       [NLD],
  input  logic               lsu_req_load_utag_byp     [NLD],
  input  logic                 lsu_req_store_valid  [NST],
  input  logic [PA_BITS-1:0]   lsu_req_store_addr   [NST],
  input  logic [1:0]           lsu_req_store_vcolor [NST],
  input  logic [DCACHE_UTAG_BITS-1:0] lsu_req_store_utag [NST],
  input  logic                 lsu_req_store_utag_v [NST],
  input  logic [ST_DATA_W-1:0] lsu_req_store_data   [NST],
  input  logic [ST_STRB_W-1:0] lsu_req_store_strb   [NST],
  input  logic [ST_ID_W-1:0]   lsu_req_store_req_id [NST],
  // ICache and PTW walk requests
  input  logic               icache_req_valid,
  input  logic [PA_BITS-1:0] icache_req_addr,
  input  logic               ptw_walk_req_valid,
  input  logic [PA_BITS-1:0] ptw_walk_req_addr,
  // Direct PTW -> L2 AXI master port (MASTER_PTW_R)
  input  logic               ptw_axi_req_accepted,
  input  logic               ptw_axi_resp_valid,
  input  logic [511:0]       ptw_axi_resp_data,
  output logic               ptw_axi_req_valid,
  output logic [PA_BITS-1:0] ptw_axi_req_addr,
  output logic [3:0]  ptw_axi_req_id,
  output logic        ptw_axi_resp_ready,
  // outputs: response side
  output logic        lsu_resp_load_valid       [NLD],
  output logic [31:0] lsu_resp_load_req_id      [NLD],
  output logic [XLEN_BITS-1:0] lsu_resp_load_data [NLD],
  output logic [1:0]  lsu_resp_load_replay          [NLD],
  output logic        lsu_resp_s3_valid             [NLD],
  output logic [31:0] lsu_resp_s3_req_id            [NLD],
  output logic [1:0]  lsu_resp_s3_replay            [NLD],
  output logic        lsu_resp_s3_verify_fail       [NLD],
  output logic        lsu_resp_s3_utag_misp         [NLD],
  output logic        lsu_resp_s3_wb_fwd            [NLD],
  output logic        lsu_resp_s3_tlb_cancel        [NLD],
  output logic        lsu_wb_fwd_valid              [NLD],
  output logic [31:0] lsu_wb_fwd_id             [NLD],
  output logic [XLEN_BITS-1:0] lsu_wb_fwd_data  [NLD],
  output logic        lsu_resp_store_valid      [NST],
  output logic [31:0] lsu_resp_store_req_id     [NST],
  output logic [1:0]  lsu_resp_store_replay     [NST],
  output logic        lsu_resp_mshr_fill,
  output logic [FILL_LINE_W-1:0] lsu_resp_mshr_fill_line,
  output logic        icache_resp_valid,
  output logic        icache_resp_retry,
  output logic        icache_resp_miss,
  output logic        icache_resp_l2_stale,
  output logic [31:0] icache_resp_data,
  output logic        ptw_event_valid,
  output logic [XLEN_BITS-1:0] ptw_event_data,
  output logic [PT_ID_W-1:0] ptw_event_req_id,
  output logic        ptw_wakeup_walk,
  // outputs: request side
  output logic               dcache_req_load_valid     [NLD],
  output logic               dcache_req_load_pa_known  [NLD],
  output logic [PA_BITS-1:0] dcache_req_load_addr      [NLD],
  output logic [31:0]        dcache_req_load_req_id    [NLD],
  output logic               dcache_req_load_replay    [NLD],
  output logic [31:0]        dcache_req_load_pc        [NLD],
  output logic [38:0]        dcache_req_load_va        [NLD],
  output logic [DCACHE_UTAG_BITS-1:0] dcache_req_load_utag [NLD],
  output logic               dcache_req_load_utag_v    [NLD],
  output logic               dcache_req_load_utag_byp  [NLD],
  output logic                 dcache_req_store_valid  [NST],
  output logic [PA_BITS-1:0]   dcache_req_store_addr   [NST],
  output logic [1:0]           dcache_req_store_vcolor [NST],
  output logic [DCACHE_UTAG_BITS-1:0] dcache_req_store_utag [NST],
  output logic                 dcache_req_store_utag_v [NST],
  output logic [ST_DATA_W-1:0] dcache_req_store_data   [NST],
  output logic [ST_STRB_W-1:0] dcache_req_store_strb   [NST],
  output logic [ST_ID_W-1:0]   dcache_req_store_req_id [NST],
  output logic        dcache_req_icache_probe,
  output logic        ptw_grant_valid,
  output logic [PT_ID_W-1:0] ptw_grant_req_id
);

  route_owner_e              issued_owner_q, probe_owner_q, owner_d;
  logic [RT_ID_W-1:0]        issued_id_q, next_id_q, probe_req_id_q, req_id_used;
  logic [PA_BITS-1:0]        issued_addr_q, route_addr_d, probe_addr_q, ic_pend_addr_q, ic_pend_set_addr;
  logic                      lsu_replay_valid_q, lsu_replay_valid_d;
  logic [LD_ID_W-1:0]        lsu_replay_id_q, lsu_replay_id_d;
  logic                      probe_active_q, probe_cont_q, probe_cont_d, probe_resp_done;
  logic [1:0]                probe_next_step_q, probe_next_step_d, probe_step_q, probe_c0_q;
  logic [1:0]                req_c0, req_step, ic_hint_color_q, ic_hint_next;
  logic                      req_is_cont, ic_hint_upd, ic_pend_valid_q, ic_pend_take, ic_pend_set;
  logic                      ic_dirty_evict_seen_q, ic_wait_wb_q, ic_dirty_snoop, ic_enter_wait_wb, ic_wb_done;
  logic                      ptw_l2_busy_q, ptw_l2_sent_q, ptw_l2_discard_q;
  logic                      ptw_dirty_evict_seen_q, ptw_wait_wb_q, ptw_l2_reissue_q;
  logic [PA_BITS-1:0]        ptw_l2_addr_q, ptw_l2_start_addr, resp_ptw_l2_start_addr;
  logic [RT_ID_W-1:0]        ptw_l2_req_id_q, ptw_l2_start_id, resp_ptw_l2_start_id;
  logic [3:0]                ptw_l2_axi_id_q;
  logic                      ptw_l2_acc, ptw_l2_done, ptw_l2_cancel, ptw_l2_drop_stale;
  logic                      ptw_dirty_snoop, ptw_wb_drained, ptw_l2_mark_discard;
  logic                      ptw_l2_start, resp_ptw_l2_start;
  logic                      ptw_event_valid_d, ptw_event_valid_q;
  logic [XLEN_BITS-1:0]      ptw_event_data_d, ptw_event_data_q;
  logic [RT_ID_W-1:0]        ptw_event_req_id_d, ptw_event_req_id_q;
  logic                      ptw_wakeup_walk_d, ptw_wakeup_walk_q;

  // 1-cycle registered PTW event & wakeup outputs (severs dcache/l2 -> mem_route -> ptw)
  assign ptw_event_valid  = ptw_event_valid_q;
  assign ptw_event_data   = ptw_event_data_q;
  assign ptw_event_req_id = ptw_event_req_id_q;
  assign ptw_wakeup_walk  = ptw_wakeup_walk_q;

  mem_route_state u_state (
    .dirty_evict_valid (dcache_dirty_evict_valid),
    .dirty_evict_line  (dcache_dirty_evict_line),
    .*
  );

  mem_route_resp u_resp (
    .resp_valid        (dcache_resp_load_valid),
    .resp_req_id       (dcache_resp_load_req_id),
    .resp_data         (dcache_resp_load_data),
    .resp_replay       (dcache_resp_load_replay),
    .p3_wb_byp         (dcache_p3_wb_byp),
    .p3_wb_data        (dcache_p3_wb_data),
    .resp3_retry       (dcache_resp_load3_retry),
    .resp3_bconf       (dcache_resp_load3_bconf),
    .dirty_evict_valid (dcache_dirty_evict_valid),
    .dirty_evict_line  (dcache_dirty_evict_line),
    .wb_valid_mask     (dcache_wb_valid_mask),
    .wb_line_addr      (dcache_wb_line_addr),
    .lsu_valid         (lsu_resp_load_valid),
    .lsu_req_id        (lsu_resp_load_req_id),
    .lsu_data          (lsu_resp_load_data),
    .lsu_replay        (lsu_resp_load_replay),
    .ic_valid          (icache_resp_valid),
    .ic_retry          (icache_resp_retry),
    .ic_miss           (icache_resp_miss),
    .ic_l2_stale       (icache_resp_l2_stale),
    .ic_data           (icache_resp_data),
    .ptw_event_valid   (ptw_event_valid_d),
    .ptw_event_data    (ptw_event_data_d),
    .ptw_event_req_id  (ptw_event_req_id_d),
    .wakeup_walk       (ptw_wakeup_walk_d),
    .*
  );

  mem_route_req u_req (
    .lsu_load_valid      (lsu_req_load_valid),
    .lsu_load_pa_known   (lsu_req_load_pa_known),
    .lsu_load_addr       (lsu_req_load_addr),
    .lsu_load_req_id     (lsu_req_load_req_id),
    .lsu_load_replay     (lsu_req_load_replay),
    .lsu_load_pc         (lsu_req_load_pc),
    .lsu_load_va         (lsu_req_load_va),
    .lsu_load_utag       (lsu_req_load_utag),
    .lsu_load_utag_v     (lsu_req_load_utag_v),
    .lsu_load_utag_byp   (lsu_req_load_utag_byp),
    .walk_req_valid      (ptw_walk_req_valid),
    .walk_req_addr       (ptw_walk_req_addr),
    .dcache_load_valid   (dcache_req_load_valid),
    .dcache_load_pa_known(dcache_req_load_pa_known),
    .dcache_load_addr    (dcache_req_load_addr),
    .dcache_load_req_id  (dcache_req_load_req_id),
    .dcache_load_replay  (dcache_req_load_replay),
    .dcache_load_pc      (dcache_req_load_pc),
    .dcache_load_va      (dcache_req_load_va),
    .dcache_load_utag    (dcache_req_load_utag),
    .dcache_load_utag_v  (dcache_req_load_utag_v),
    .dcache_load_utag_byp(dcache_req_load_utag_byp),
    .dcache_icache_probe (dcache_req_icache_probe),
    .grant_valid         (ptw_grant_valid),
    .grant_req_id        (ptw_grant_req_id),
    .*
  );

  // pass-through paths: C3 s3_resps (hide route IDs), WB forward sideband, store responses, MSHR fill, store requests
  for (genvar p = 0; p < NLD; p++) begin : g_wbf
    assign lsu_resp_s3_valid[p]       = dcache_resp_s3_valid[p] && !dcache_resp_s3_req_id[p][31];
    assign lsu_resp_s3_req_id[p]      = dcache_resp_s3_req_id[p];
    assign lsu_resp_s3_replay[p]      = dcache_resp_s3_replay[p];
    assign lsu_resp_s3_verify_fail[p] = dcache_resp_s3_verify_fail[p];
    assign lsu_resp_s3_utag_misp[p]   = dcache_resp_s3_utag_misp[p];
    assign lsu_resp_s3_wb_fwd[p]      = dcache_resp_s3_wb_fwd[p];
    assign lsu_resp_s3_tlb_cancel[p]  = dcache_resp_s3_tlb_cancel[p];
    assign lsu_wb_fwd_valid[p]        = dcache_wb_fwd_valid[p];
    assign lsu_wb_fwd_id[p]           = dcache_wb_fwd_id[p];
    assign lsu_wb_fwd_data[p]         = dcache_wb_fwd_data[p];
  end
  for (genvar s = 0; s < NST; s++) begin : g_store
    assign lsu_resp_store_valid[s]    = dcache_resp_store_valid[s];
    assign lsu_resp_store_req_id[s]   = dcache_resp_store_req_id[s];
    assign lsu_resp_store_replay[s]   = dcache_resp_store_replay[s];
    assign dcache_req_store_valid[s]  = lsu_req_store_valid[s];
    assign dcache_req_store_addr[s]   = lsu_req_store_addr[s];
    assign dcache_req_store_vcolor[s] = lsu_req_store_vcolor[s];
    assign dcache_req_store_utag[s]   = lsu_req_store_utag[s];
    assign dcache_req_store_utag_v[s] = lsu_req_store_utag_v[s];
    assign dcache_req_store_data[s]   = lsu_req_store_data[s];
    assign dcache_req_store_strb[s]   = lsu_req_store_strb[s];
    assign dcache_req_store_req_id[s] = lsu_req_store_req_id[s];
  end
  assign lsu_resp_mshr_fill      = dcache_resp_mshr_fill;
  assign lsu_resp_mshr_fill_line = dcache_resp_mshr_fill_line;

`ifndef SYNTHESIS
  // W13B coherence guard: a registered stale/delayed ptw_event or ptw_wakeup pulse must never coincide
  // with a new OWN_WALK grant (prevents 4-bit RT_ID_W wrap-around aliasing onto a fresh walk in ptw_walk_engine).
  assert property (@(posedge clk) disable iff (!rst_n) !(ptw_grant_valid && ptw_event_valid_q));
  assert property (@(posedge clk) disable iff (!rst_n) !(ptw_grant_valid && ptw_wakeup_walk_q));
`endif

endmodule

`default_nettype wire
