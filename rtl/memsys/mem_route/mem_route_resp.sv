// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlock::comb_response
`default_nettype none

// Response side: demuxes DCache P3 probe responses (ICache + PTW lookup-only coherence probe)
// and direct PTW -> L2 (MASTER_PTW_R) read responses (EXP-076).
module mem_route_resp import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic                      resp_valid   [NLD],
  input  logic [31:0]               resp_req_id  [NLD],
  input  logic [XLEN_BITS-1:0]      resp_data    [NLD],
  input  logic [1:0]                resp_replay  [NLD],
  input  logic                      resp3_retry,
  input  route_owner_e              issued_owner_q,
  input  logic [RT_ID_W-1:0]        issued_id_q,
  input  logic [31:0]               issued_addr_q,
  input  logic                      lsu_replay_valid_q,
  input  logic [LD_ID_W-1:0]        lsu_replay_id_q,
  // Direct PTW -> L2 channel state & inputs
  input  logic                      ptw_l2_busy_q,
  input  logic                      ptw_l2_sent_q,
  input  logic [31:0]               ptw_l2_addr_q,
  input  logic [RT_ID_W-1:0]        ptw_l2_req_id_q,
  input  logic                      ptw_axi_req_accepted,
  input  logic                      ptw_axi_resp_valid,
  input  logic [511:0]              ptw_axi_resp_data,
  // LSU view of the load responses
  output logic                      lsu_valid    [NLD],
  output logic [31:0]               lsu_req_id   [NLD],
  output logic [XLEN_BITS-1:0]      lsu_data     [NLD],
  output logic [1:0]                lsu_replay   [NLD],
  // ICache response
  output logic                      ic_valid,
  output logic                      ic_retry,
  output logic                      ic_miss,
  output logic [31:0]               ic_data,
  // PTW feedback & PTW -> L2 handoff signals
  output logic                      ptw_event_valid,
  output logic [XLEN_BITS-1:0]      ptw_event_data,
  output logic [RT_ID_W-1:0]        ptw_event_req_id,
  output logic                      wakeup_walk,
  output logic                      ptw_l2_acc,
  output logic                      ptw_l2_done,
  output logic                      ptw_l2_start,
  output logic [31:0]               ptw_l2_start_addr,
  output logic [RT_ID_W-1:0]        ptw_l2_start_id
);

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

  // ---- Direct PTW -> L2 response path ----
  assign ptw_l2_acc  = ptw_l2_busy_q && !ptw_l2_sent_q && ptw_axi_req_accepted;
  assign ptw_l2_done = ptw_l2_busy_q && (ptw_l2_sent_q || ptw_l2_acc) && ptw_axi_resp_valid;
  logic [XLEN_BITS-1:0] ptw_l2_pte;
  assign ptw_l2_pte  = ptw_axi_resp_data[32'(ptw_l2_addr_q[5:3]) * 64 +: XLEN_BITS];

  // ---- LSU view: route responses vanish; displaced P3 LSU request gets CONFLICT ----
  for (genvar p = 0; p < NLD; p++) begin : g_lsu
    if (p == P3) begin : g_shared
      assign lsu_valid[p]  = own_resp ? lsu_replay_valid_q : (resp_valid[p] && !route_resp[p]);
      assign lsu_req_id[p] = own_resp ? {1'b0, lsu_replay_id_q} : resp_req_id[p];
      assign lsu_data[p]   = own_resp ? '0 : resp_data[p];
      assign lsu_replay[p] = own_resp ? REPLAY_CONFLICT : resp_replay[p];
    end else begin : g_plain
      assign lsu_valid[p]  = resp_valid[p] && !route_resp[p];
      assign lsu_req_id[p] = resp_req_id[p];
      assign lsu_data[p]   = resp_data[p];
      assign lsu_replay[p] = resp_replay[p];
    end
  end

  // ---- ICache response ----
  assign ic_valid = owner_ic && (is_hit || is_conf || is_wait);
  assign ic_retry = owner_ic && is_conf && resp3_retry;
  assign ic_miss  = owner_ic && (is_wait || (is_conf && !resp3_retry));
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN_BITS-1:0] ic_word;
  /* verilator lint_on UNUSEDSIGNAL */
  assign ic_word  = issued_addr_q[2] ? (resp_data[P3] >> 32) : resp_data[P3];
  assign ic_data  = (owner_ic && is_hit) ? ic_word[31:0] : 32'd0;

  // ---- PTW lookup-only L1D probe miss -> launch L2 read immediately ----
  assign ptw_l2_start      = owner_walk && is_conf && !resp3_retry;
  assign ptw_l2_start_addr = issued_addr_q;
  assign ptw_l2_start_id   = issued_id_q;

  // ---- PTW feedback ----
  assign ptw_event_valid  = ptw_l2_done || (owner_walk && is_hit);
  assign ptw_event_data   = ptw_l2_done ? ptw_l2_pte : resp_data[P3];
  assign ptw_event_req_id = ptw_l2_done ? ptw_l2_req_id_q : issued_id_q;
  assign wakeup_walk      = owner_walk && is_conf && resp3_retry;

  logic unused_ok;
  assign unused_ok = &{1'b0, ptw_l2_addr_q[31:6], ptw_l2_addr_q[2:0]};

endmodule

`default_nettype wire
