// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlock::comb_request
`default_nettype none

// Request side: 100% pure-FF driven 4-color PA coherence probe FSM on Load port P3 (ICache / PTW),
// with zero combinational dependency on dcache_resp. Launches speculative parallel MASTER_PTW_R L2 reads
// on PTW step 0 with pure-FF AXI AR gating.
module mem_route_req import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic                      lsu_load_valid    [NLD],
  input  logic                      lsu_load_pa_known [NLD],
  input  logic [PA_BITS-1:0]        lsu_load_addr     [NLD],
  input  logic [LD_ID_W-1:0]        lsu_load_req_id   [NLD],
  input  logic                      lsu_load_replay   [NLD],
  input  logic [31:0]               lsu_load_pc       [NLD],
  input  logic [38:0]               lsu_load_va       [NLD],
  input  logic [DCACHE_UTAG_BITS-1:0] lsu_load_utag   [NLD],
  input  logic                      lsu_load_utag_v   [NLD],
  input  logic                      lsu_load_utag_byp [NLD],
  input  logic                      icache_req_valid,
  input  logic [PA_BITS-1:0]        icache_req_addr,
  input  logic                      walk_req_valid,
  input  logic [PA_BITS-1:0]        walk_req_addr,
  input  route_owner_e              issued_owner_q,
  input  logic [RT_ID_W-1:0]        next_id_q,
  // Registered 4-color probe state (pure FF!)
  input  logic                      probe_active_q,
  input  logic                      probe_cont_q,
  input  logic [1:0]                probe_next_step_q,
  input  route_owner_e              probe_owner_q,
  input  logic [PA_BITS-1:0]        probe_addr_q,
  input  logic [RT_ID_W-1:0]        probe_req_id_q,
  input  logic [1:0]                probe_c0_q,
  input  logic [1:0]                ic_hint_color_q,
  input  logic                      ic_pend_valid_q,
  input  logic [PA_BITS-1:0]        ic_pend_addr_q,
  input  logic                      ic_wait_wb_q,
  input  logic                      ptw_wakeup_walk_q,
  input  logic                      ptw_event_valid_q,
  // PTW -> L2 channel state & resp comb flags
  input  logic                      ptw_l2_busy_q,
  input  logic                      ptw_l2_sent_q,
  input  logic                      ptw_l2_discard_q,
  input  logic                      ptw_dirty_evict_seen_q,
  input  logic                      ptw_wait_wb_q,
  input  logic                      ptw_l2_reissue_q,
  input  logic [PA_BITS-1:0]        ptw_l2_addr_q,
  input  logic [3:0]                ptw_l2_axi_id_q,
  input  logic                      ptw_l2_acc,
  input  logic                      ptw_l2_done,
  input  logic                      ptw_l2_cancel,
  input  logic                      ptw_l2_mark_discard,
  input  logic                      ptw_dirty_snoop,
  input  logic                      resp_ptw_l2_start,
  input  logic [PA_BITS-1:0]        resp_ptw_l2_start_addr,
  input  logic [RT_ID_W-1:0]        resp_ptw_l2_start_id,
  // Outputs to DCache
  output logic                      dcache_load_valid    [NLD],
  output logic                      dcache_load_pa_known [NLD],
  output logic [PA_BITS-1:0]        dcache_load_addr     [NLD],
  output logic [31:0]               dcache_load_req_id   [NLD],
  output logic                      dcache_load_replay   [NLD],
  output logic [31:0]               dcache_load_pc       [NLD],
  output logic [38:0]               dcache_load_va       [NLD],
  output logic [DCACHE_UTAG_BITS-1:0] dcache_load_utag   [NLD],
  output logic                      dcache_load_utag_v   [NLD],
  output logic                      dcache_load_utag_byp [NLD],
  output logic                      dcache_icache_probe,
  // Outputs to state & PTW
  output route_owner_e              owner_d,
  output logic [PA_BITS-1:0]        route_addr_d,
  output logic [RT_ID_W-1:0]        req_id_used,
  output logic                      req_is_cont,
  output logic [1:0]                req_c0,
  output logic [1:0]                req_step,
  output logic                      ic_pend_take,
  output logic                      ic_pend_set,
  output logic [PA_BITS-1:0]        ic_pend_set_addr,
  output logic                      grant_valid,
  output logic [RT_ID_W-1:0]        grant_req_id,
  output logic                      lsu_replay_valid_d,
  output logic [LD_ID_W-1:0]        lsu_replay_id_d,
  output logic                      ptw_l2_start,
  output logic [PA_BITS-1:0]        ptw_l2_start_addr,
  output logic [RT_ID_W-1:0]        ptw_l2_start_id,
  // Direct PTW -> L2 AXI master port (MASTER_PTW_R)
  output logic                      ptw_axi_req_valid,
  output logic [PA_BITS-1:0]        ptw_axi_req_addr,
  output logic [3:0]                ptw_axi_req_id,
  output logic                      ptw_axi_resp_ready
);

  logic req_ptw_l2_start;

  // ---- 100% pure-FF driven P3 arbitration (ZERO combinational dependency on dcache_resp!) ----
  always_comb begin
    owner_d          = OWN_NONE;
    route_addr_d     = '0;
    req_is_cont      = 1'b0;
    req_c0           = 2'd0;
    req_step         = 2'd0;
    req_id_used      = next_id_q;
    ic_pend_take     = 1'b0;
    ic_pend_set      = 1'b0;
    ic_pend_set_addr = '0;
    req_ptw_l2_start = 1'b0;

    if (probe_cont_q) begin
      owner_d      = probe_owner_q;
      route_addr_d = probe_addr_q;
      req_is_cont  = 1'b1;
      req_c0       = probe_c0_q;
      req_step     = probe_next_step_q;
      req_id_used  = probe_req_id_q;
      if (icache_req_valid && !ic_pend_valid_q && (probe_owner_q != OWN_ICACHE)) begin
        ic_pend_set      = 1'b1;
        ic_pend_set_addr = icache_req_addr;
      end
    end else if (probe_active_q) begin
      // Current color step is in S2 this cycle (P3 is free for LSU loads)
      if (icache_req_valid && !ic_pend_valid_q && (probe_owner_q != OWN_ICACHE)) begin
        ic_pend_set      = 1'b1;
        ic_pend_set_addr = icache_req_addr;
      end
    end else if (ic_wait_wb_q) begin
      // Waiting for dirty evicted instruction line to drain from WB
    end else if (ic_pend_valid_q) begin
      owner_d      = OWN_ICACHE;
      route_addr_d = ic_pend_addr_q;
      req_c0       = ic_hint_color_q;
      req_step     = 2'd0;
      req_id_used  = next_id_q;
      ic_pend_take = 1'b1;
    end else if (icache_req_valid && (issued_owner_q != OWN_ICACHE)) begin
      owner_d      = OWN_ICACHE;
      route_addr_d = icache_req_addr;
      req_c0       = ic_hint_color_q;
      req_step     = 2'd0;
      req_id_used  = next_id_q;
    end else if (walk_req_valid && (issued_owner_q != OWN_WALK) && !ptw_l2_busy_q &&
                 !ptw_wakeup_walk_q && !ptw_event_valid_q) begin
      owner_d          = OWN_WALK;
      route_addr_d     = walk_req_addr;
      req_c0           = walk_req_addr[13:12];
      req_step         = 2'd0;
      req_id_used      = next_id_q;
      req_ptw_l2_start = 1'b1;
    end
  end

  assign ptw_l2_start      = req_ptw_l2_start || resp_ptw_l2_start;
  assign ptw_l2_start_addr = req_ptw_l2_start ? route_addr_d : resp_ptw_l2_start_addr;
  assign ptw_l2_start_id   = req_ptw_l2_start ? req_id_used  : resp_ptw_l2_start_id;

  wire       granted   = (owner_d != OWN_NONE);
  wire [1:0] cur_color = req_c0 + req_step;

  // ---- DCache load ports: pass-through, port P3 replaced by the route probe ----
  for (genvar p = 0; p < NLD; p++) begin : g_port
    if (p == P3) begin : g_shared
      assign dcache_load_valid[p]    = granted ? 1'b1 : lsu_load_valid[p];
      assign dcache_load_pa_known[p] = granted ? 1'b1 : lsu_load_pa_known[p];
      assign dcache_load_addr[p]     = granted ? route_addr_d : lsu_load_addr[p];
      assign dcache_load_req_id[p]   = granted
        ? {1'b1, {(31 - RT_ID_W){1'b0}}, req_id_used} : {1'b0, lsu_load_req_id[p]};
      assign dcache_load_replay[p]   = granted ? 1'b0 : lsu_load_replay[p];
      assign dcache_load_pc[p]       = granted ? 32'd0 : lsu_load_pc[p];
      assign dcache_load_va[p]       = granted ? {25'd0, cur_color, route_addr_d[11:0]} : lsu_load_va[p];
      assign dcache_load_utag[p]     = granted ? '0   : lsu_load_utag[p];
      assign dcache_load_utag_v[p]   = granted ? 1'b0 : lsu_load_utag_v[p];
      assign dcache_load_utag_byp[p] = granted ? 1'b1 : lsu_load_utag_byp[p];
    end else begin : g_lsu_only
      assign dcache_load_valid[p]    = lsu_load_valid[p];
      assign dcache_load_pa_known[p] = lsu_load_pa_known[p];
      assign dcache_load_addr[p]     = lsu_load_addr[p];
      assign dcache_load_req_id[p]   = {1'b0, lsu_load_req_id[p]};
      assign dcache_load_replay[p]   = lsu_load_replay[p];
      assign dcache_load_pc[p]       = lsu_load_pc[p];
      assign dcache_load_va[p]       = lsu_load_va[p];
      assign dcache_load_utag[p]     = lsu_load_utag[p];
      assign dcache_load_utag_v[p]   = lsu_load_utag_v[p];
      assign dcache_load_utag_byp[p] = lsu_load_utag_byp[p];
    end
  end

  assign dcache_icache_probe = (owner_d == OWN_ICACHE) || (owner_d == OWN_WALK);
  assign grant_valid         = (owner_d == OWN_WALK) && !req_is_cont;
  assign grant_req_id        = req_id_used;
  assign lsu_replay_valid_d  = lsu_load_valid[P3];
  assign lsu_replay_id_d     = lsu_load_req_id[P3];

  // ---- Direct PTW -> L2 AXI master port (pure-FF AR gating!) ----
  wire sent_now      = ptw_l2_sent_q || ptw_l2_acc;
  wire l2_still_busy = ptw_l2_busy_q && !ptw_l2_done && !ptw_l2_cancel;

  always_comb begin
    ptw_axi_req_valid  = 1'b0;
    ptw_axi_req_addr   = '0;
    ptw_axi_req_id     = 4'd0;
    ptw_axi_resp_ready = 1'b0;
    if (l2_still_busy) begin
      if (!sent_now) begin
        if (!ptw_wait_wb_q && !ptw_l2_reissue_q && !ptw_dirty_evict_seen_q && !ptw_l2_discard_q) begin
          ptw_axi_req_valid = 1'b1;
          ptw_axi_req_addr  = {ptw_l2_addr_q[PA_BITS-1:6], 6'd0};
          ptw_axi_req_id    = ptw_l2_axi_id_q;
        end
      end else begin
        ptw_axi_resp_ready = ptw_l2_discard_q || ptw_l2_mark_discard || ptw_l2_reissue_q ||
                             ptw_dirty_evict_seen_q || ptw_dirty_snoop ||
                             (!probe_active_q && !ptw_wait_wb_q);
      end
    end else if (ptw_l2_done) begin
      ptw_axi_resp_ready = 1'b1;
      if (ptw_l2_start) begin
        ptw_axi_req_valid = 1'b1;
        ptw_axi_req_addr  = {ptw_l2_start_addr[PA_BITS-1:6], 6'd0};
        ptw_axi_req_id    = ptw_l2_axi_id_q + 4'd1;
      end
    end else if (ptw_l2_start) begin
      ptw_axi_req_valid = 1'b1;
      ptw_axi_req_addr  = {ptw_l2_start_addr[PA_BITS-1:6], 6'd0};
      ptw_axi_req_id    = ptw_l2_axi_id_q;
    end
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, ptw_l2_addr_q[5:0], ptw_l2_start_addr[5:0]};

endmodule

`default_nettype wire
