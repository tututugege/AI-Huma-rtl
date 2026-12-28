// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlock::comb_response
`default_nettype none

// Response side: demuxes DCache P3 4-color probe responses (ICache + PTW lookup-only coherence probe),
// tracks dirty-eviction snoops + WB drain for speculative parallel L2 reads, and delivers PTW -> L2 PTEs.
module mem_route_resp import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic                      resp_valid     [NLD],
  input  logic [31:0]               resp_req_id    [NLD],
  input  logic [XLEN_BITS-1:0]      resp_data      [NLD],
  input  logic [1:0]                resp_replay    [NLD],
  input  logic                      p3_wb_byp,
  input  logic [XLEN_BITS-1:0]      p3_wb_data,
  input  logic                      resp3_retry,
  input  logic                      resp3_bconf,
  input  logic                      dirty_evict_valid,
  input  logic [FILL_LINE_W-1:0]    dirty_evict_line,
  input  logic [DCACHE_WB_ENTRIES-1:0] wb_valid_mask,
  input  logic [FILL_LINE_W-1:0]    wb_line_addr [DCACHE_WB_ENTRIES],
  input  route_owner_e              issued_owner_q,
  input  logic [RT_ID_W-1:0]        issued_id_q,
  input  logic [PA_BITS-1:0]        issued_addr_q,
  input  logic                      lsu_replay_valid_q,
  input  logic [LD_ID_W-1:0]        lsu_replay_id_q,
  // 4-color probe & snoop registered state
  input  logic                      probe_active_q,
  input  route_owner_e              probe_owner_q,
  input  logic [PA_BITS-1:0]        probe_addr_q,
  input  logic [1:0]                probe_step_q,
  input  logic [1:0]                probe_c0_q,
  input  logic [1:0]                ic_hint_color_q,
  input  logic                      ic_dirty_evict_seen_q,
  input  logic                      ic_wait_wb_q,
  // Direct PTW -> L2 channel state & inputs
  input  logic                      ptw_l2_busy_q,
  input  logic                      ptw_l2_sent_q,
  input  logic                      ptw_l2_discard_q,
  input  logic                      ptw_dirty_evict_seen_q,
  input  logic                      ptw_wait_wb_q,
  input  logic                      ptw_l2_reissue_q,
  input  logic [PA_BITS-1:0]        ptw_l2_addr_q,
  input  logic [RT_ID_W-1:0]        ptw_l2_req_id_q,
  input  logic                      ptw_axi_req_accepted,
  input  logic                      ptw_axi_resp_valid,
  input  logic [511:0]              ptw_axi_resp_data,
  // LSU view of the load responses
  output logic                      lsu_valid     [NLD],
  output logic [31:0]               lsu_req_id    [NLD],
  output logic [XLEN_BITS-1:0]      lsu_data      [NLD],
  output logic [1:0]                lsu_replay    [NLD],
  // ICache response
  output logic                      ic_valid,
  output logic                      ic_retry,
  output logic                      ic_miss,
  output logic                      ic_l2_stale,
  output logic [31:0]               ic_data,
  // PTW feedback & next-state handoff signals
  output logic                      ptw_event_valid,
  output logic [XLEN_BITS-1:0]      ptw_event_data,
  output logic [RT_ID_W-1:0]        ptw_event_req_id,
  output logic                      wakeup_walk,
  output logic                      probe_cont_d,
  output logic [1:0]                probe_next_step_d,
  output logic                      probe_resp_done,
  output logic                      ic_hint_upd,
  output logic [1:0]                ic_hint_next,
  output logic                      ic_dirty_snoop,
  output logic                      ic_enter_wait_wb,
  output logic                      ic_wb_done,
  output logic                      ptw_l2_acc,
  output logic                      ptw_l2_done,
  output logic                      ptw_l2_cancel,
  output logic                      ptw_l2_drop_stale,
  output logic                      ptw_dirty_snoop,
  output logic                      ptw_wb_drained,
  output logic                      ptw_l2_mark_discard,
  output logic                      resp_ptw_l2_start,
  output logic [PA_BITS-1:0]        resp_ptw_l2_start_addr,
  output logic [RT_ID_W-1:0]        resp_ptw_l2_start_id
);

  function automatic logic wb_has_line(input logic [FILL_LINE_W-1:0] pa_line);
    logic hit;
    hit = dirty_evict_valid && (dirty_evict_line == pa_line);
    for (int k = 0; k < DCACHE_WB_ENTRIES; k++) begin
      if (wb_valid_mask[k] && (wb_line_addr[k] == pa_line)) hit = 1'b1;
    end
    return hit;
  endfunction

  // ---- which load responses belong to the route block ----
  logic route_resp [NLD];
  for (genvar p = 0; p < NLD; p++) begin : g_route_flag
    assign route_resp[p] = resp_req_id[p][31];
  end

  wire id_match   = resp_req_id[P3][RT_ID_W-1:0] == issued_id_q;
  wire own_resp   = (issued_owner_q != OWN_NONE) && resp_valid[P3] && route_resp[P3] && id_match;
  wire owner_ic   = issued_owner_q == OWN_ICACHE;
  wire owner_walk = issued_owner_q == OWN_WALK;
  wire [1:0] rp   = resp_replay[P3];
  wire is_hit     = own_resp && (rp == REPLAY_HIT);
  wire is_conf    = own_resp && (rp == REPLAY_CONFLICT);
  wire is_wait    = own_resp && (rp == REPLAY_MSHR_HIT || rp == REPLAY_MSHR_FULL);

  // ---- LSU view: route responses vanish; displaced P3 LSU request gets CONFLICT ----
  for (genvar p = 0; p < NLD; p++) begin : g_lsu
    if (p == P3) begin : g_shared
      assign lsu_valid[p]     = own_resp ? lsu_replay_valid_q : (resp_valid[p] && !route_resp[p]);
      assign lsu_req_id[p]    = own_resp ? {1'b0, lsu_replay_id_q} : resp_req_id[p];
      assign lsu_data[p]      = own_resp ? '0 : resp_data[p];
      assign lsu_replay[p]    = own_resp ? REPLAY_CONFLICT : resp_replay[p];
    end else begin : g_plain
      assign lsu_valid[p]     = resp_valid[p] && !route_resp[p];
      assign lsu_req_id[p]    = resp_req_id[p];
      assign lsu_data[p]      = resp_data[p];
      assign lsu_replay[p]    = resp_replay[p];
    end
  end

  // P3 probe WB bypass mux sits ONLY on the ICache/PTW path (0 ps on all 4 LSU load data ports!)
  wire [XLEN_BITS-1:0] p3_probe_data = p3_wb_byp ? p3_wb_data : resp_data[P3];

  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN_BITS-1:0] ic_word;
  /* verilator lint_on UNUSEDSIGNAL */
  assign ic_word = issued_addr_q[2] ? (p3_probe_data >> 32) : p3_probe_data;

  wire probe_in_wb = wb_has_line(probe_addr_q[PA_BITS-1:6]);
  assign ic_dirty_snoop =
      ((probe_active_q && (probe_owner_q == OWN_ICACHE)) || ic_wait_wb_q) &&
      dirty_evict_valid && (dirty_evict_line == probe_addr_q[PA_BITS-1:6]);
  assign ic_wb_done = ic_wait_wb_q && !probe_in_wb;

  // ---- P3 4-color probe response handling ----
  always_comb begin
    ic_valid               = 1'b0;
    ic_retry               = 1'b0;
    ic_miss                = 1'b0;
    ic_l2_stale            = 1'b0;
    ic_data                = 32'd0;
    wakeup_walk            = 1'b0;
    probe_cont_d           = 1'b0;
    probe_next_step_d      = 2'd0;
    probe_resp_done        = 1'b0;
    ic_hint_upd            = 1'b0;
    ic_hint_next           = ic_hint_color_q;
    ic_enter_wait_wb       = 1'b0;
    ptw_l2_mark_discard    = 1'b0;
    resp_ptw_l2_start      = 1'b0;
    resp_ptw_l2_start_addr = '0;
    resp_ptw_l2_start_id   = '0;

    if (ic_wb_done) begin
      ic_valid    = 1'b1;
      ic_retry    = 1'b1;
      ic_miss     = 1'b0;
      ic_l2_stale = 1'b1;
    end

    if (is_hit) begin
      probe_resp_done = 1'b1;
      if (owner_ic) begin
        ic_hint_upd  = 1'b1;
        ic_hint_next = probe_c0_q + probe_step_q;
        ic_valid     = 1'b1;
        ic_retry     = 1'b0;
        ic_miss      = 1'b0;
        ic_l2_stale  = 1'b0;
        ic_data      = ic_word[31:0];
      end else if (owner_walk && ptw_l2_busy_q) begin
        ptw_l2_mark_discard = 1'b1;
      end
    end else if (is_conf) begin
      if (resp3_retry && resp3_bconf && probe_active_q) begin
        // 1-cycle S1 bank conflict: retry the SAME color step next cycle
        probe_cont_d      = 1'b1;
        probe_next_step_d = probe_step_q;
      end else if (!resp3_retry && probe_active_q && (probe_step_q < 2'd3)) begin
        // Clean miss in current color: advance 4-color probe to next color
        probe_cont_d      = 1'b1;
        probe_next_step_d = probe_step_q + 2'd1;
      end else begin
        probe_resp_done = 1'b1;
        if (owner_ic) begin
          if (!resp3_retry && (ic_dirty_evict_seen_q || ic_dirty_snoop || probe_in_wb)) begin
            if (probe_in_wb) begin
              ic_enter_wait_wb = 1'b1;
            end else begin
              ic_valid    = 1'b1;
              ic_retry    = 1'b1;
              ic_miss     = 1'b0;
              ic_l2_stale = 1'b1;
            end
          end else begin
            ic_valid    = 1'b1;
            ic_retry    = resp3_retry;
            ic_miss     = !resp3_retry;
            ic_l2_stale = 1'b0;
          end
        end
        if (owner_walk) begin
          if (!resp3_retry) begin
            if (!ptw_l2_busy_q) begin
              resp_ptw_l2_start      = 1'b1;
              resp_ptw_l2_start_addr = issued_addr_q;
              resp_ptw_l2_start_id   = issued_id_q;
            end
          end else begin
            wakeup_walk = 1'b1;
            if (ptw_l2_busy_q) ptw_l2_mark_discard = 1'b1;
          end
        end
      end
    end else if (is_wait) begin
      probe_resp_done = 1'b1;
      if (owner_ic) begin
        ic_valid    = 1'b1;
        ic_retry    = 1'b0;
        ic_miss     = 1'b1;
        ic_l2_stale = 1'b0;
      end
    end
  end

  // ---- Direct PTW -> L2 response path (parallel with 4-color probe, pure-FF !probe_active_q delivery gate) ----
  logic ptw_l2_deliver;
  logic [XLEN_BITS-1:0] ptw_l2_pte;
  assign ptw_l2_pte = ptw_axi_resp_data[32'(ptw_l2_addr_q[5:3]) * 64 +: XLEN_BITS];

  always_comb begin
    logic sent_now, discard_now, ptw_dirty_hit, ptw_in_wb, need_reissue;
    sent_now          = 1'b0;
    discard_now       = 1'b0;
    ptw_dirty_hit     = 1'b0;
    ptw_in_wb         = 1'b0;
    need_reissue      = 1'b0;
    ptw_l2_acc        = 1'b0;
    ptw_l2_done       = 1'b0;
    ptw_l2_deliver    = 1'b0;
    ptw_l2_cancel     = 1'b0;
    ptw_l2_drop_stale = 1'b0;
    ptw_dirty_snoop   = 1'b0;
    ptw_wb_drained    = 1'b0;

    if (ptw_l2_busy_q) begin
      ptw_l2_acc    = !ptw_l2_sent_q && ptw_axi_req_accepted;
      sent_now      = ptw_l2_sent_q || ptw_l2_acc;
      discard_now   = ptw_l2_discard_q || ptw_l2_mark_discard;
      ptw_dirty_hit = !discard_now && dirty_evict_valid && (dirty_evict_line == ptw_l2_addr_q[PA_BITS-1:6]);
      ptw_in_wb     = wb_has_line(ptw_l2_addr_q[PA_BITS-1:6]);
      ptw_dirty_snoop = ptw_dirty_hit;
      need_reissue  = ptw_l2_reissue_q || ptw_dirty_evict_seen_q || ptw_dirty_hit;

      if (discard_now && !sent_now) begin
        ptw_l2_cancel = 1'b1;
      end else if (sent_now && ptw_axi_resp_valid) begin
        if (discard_now) begin
          ptw_l2_done = 1'b1;
        end else if (need_reissue) begin
          ptw_l2_drop_stale = 1'b1;
        end else if (!probe_active_q && !ptw_wait_wb_q) begin
          ptw_l2_done    = 1'b1;
          ptw_l2_deliver = 1'b1;
        end
      end

      if (!discard_now && !ptw_l2_done && !ptw_l2_cancel && !ptw_l2_drop_stale &&
          (ptw_wait_wb_q || ptw_dirty_evict_seen_q) && !ptw_l2_reissue_q && !sent_now &&
          !ptw_dirty_hit && !ptw_in_wb) begin
        ptw_wb_drained = 1'b1;
      end
    end
  end

  // ---- PTW feedback ----
  assign ptw_event_valid  = ptw_l2_deliver || (owner_walk && is_hit);
  assign ptw_event_data   = ptw_l2_deliver ? ptw_l2_pte : p3_probe_data;
  assign ptw_event_req_id = ptw_l2_deliver ? ptw_l2_req_id_q : issued_id_q;

  logic unused_ok;
  assign unused_ok = &{1'b0, ptw_l2_addr_q[2:0], probe_addr_q[5:0]};

endmodule

`default_nettype wire
