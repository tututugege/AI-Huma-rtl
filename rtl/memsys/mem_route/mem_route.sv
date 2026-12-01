// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlock (comb_response / comb_request / seq)
`default_nettype none

// LSU / ICache / PTW <-> DCache probe routing + direct PTW -> L2 (MASTER_PTW_R) channel.
module mem_route import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic clk,
  input  logic rst_n,
  input  logic cpu_en,
  // DCache response (published at tick 0)
  input  logic        dcache_resp_load_valid    [NLD],
  input  logic [31:0] dcache_resp_load_req_id   [NLD],
  input  logic [XLEN_BITS-1:0] dcache_resp_load_data [NLD],
  input  logic [1:0]  dcache_resp_load_replay   [NLD],
  input  logic        dcache_resp_load3_retry,
  input  logic        dcache_resp_store_valid   [NST],
  input  logic [31:0] dcache_resp_store_req_id  [NST],
  input  logic [1:0]  dcache_resp_store_replay  [NST],
  input  logic        dcache_resp_mshr_fill,
  input  logic [FILL_LINE_W-1:0] dcache_resp_mshr_fill_line,
  // LSU requests
  input  logic        lsu_req_load_valid        [NLD],
  input  logic [31:0] lsu_req_load_addr         [NLD],
  input  logic [LD_ID_W-1:0] lsu_req_load_req_id [NLD],
  input  logic               lsu_req_load_replay [NLD],
  input  logic [31:0]        lsu_req_load_pc     [NLD],
  input  logic [38:0]        lsu_req_load_va     [NLD],
  input  logic        lsu_req_store_valid       [NST],
  input  logic [31:0] lsu_req_store_addr        [NST],
  input  logic [XLEN_BITS-1:0] lsu_req_store_data [NST],
  input  logic [ST_STRB_W-1:0] lsu_req_store_strb [NST],
  input  logic [DST_L2_W-1:0]  lsu_req_store_l2   [NST],
  input  logic [ST_ID_W-1:0]   lsu_req_store_req_id [NST],
  // ICache and PTW walk requests
  input  logic        icache_req_valid,
  input  logic [31:0] icache_req_addr,
  input  logic        ptw_walk_req_valid,
  input  logic [31:0] ptw_walk_req_addr,
  // Direct PTW -> L2 AXI master port (MASTER_PTW_R)
  input  logic        ptw_axi_req_accepted,
  input  logic        ptw_axi_resp_valid,
  input  logic [511:0] ptw_axi_resp_data,
  output logic        ptw_axi_req_valid,
  output logic [31:0] ptw_axi_req_addr,
  output logic [3:0]  ptw_axi_req_id,
  output logic        ptw_axi_resp_ready,
  // outputs: response side
  output logic        lsu_resp_load_valid       [NLD],
  output logic [31:0] lsu_resp_load_req_id      [NLD],
  output logic [XLEN_BITS-1:0] lsu_resp_load_data [NLD],
  output logic [1:0]  lsu_resp_load_replay      [NLD],
  output logic        lsu_resp_store_valid      [NST],
  output logic [31:0] lsu_resp_store_req_id     [NST],
  output logic [1:0]  lsu_resp_store_replay     [NST],
  output logic        lsu_resp_mshr_fill,
  output logic [FILL_LINE_W-1:0] lsu_resp_mshr_fill_line,
  output logic        icache_resp_valid,
  output logic        icache_resp_retry,
  output logic        icache_resp_miss,
  output logic [31:0] icache_resp_data,
  output logic        ptw_event_valid,
  output logic [XLEN_BITS-1:0] ptw_event_data,
  output logic [PT_ID_W-1:0] ptw_event_req_id,
  output logic        ptw_wakeup_walk,
  // outputs: request side
  output logic        dcache_req_load_valid     [NLD],
  output logic [31:0] dcache_req_load_addr      [NLD],
  output logic [31:0] dcache_req_load_req_id    [NLD],
  output logic        dcache_req_load_replay    [NLD],
  output logic [31:0] dcache_req_load_pc        [NLD],
  output logic [38:0] dcache_req_load_va        [NLD],
  output logic        dcache_req_store_valid    [NST],
  output logic [31:0] dcache_req_store_addr     [NST],
  output logic [XLEN_BITS-1:0] dcache_req_store_data [NST],
  output logic [ST_STRB_W-1:0] dcache_req_store_strb [NST],
  output logic [DST_L2_W-1:0]  dcache_req_store_l2   [NST],
  output logic [ST_ID_W-1:0]   dcache_req_store_req_id [NST],
  output logic        dcache_req_icache_probe,
  output logic        ptw_grant_valid,
  output logic [PT_ID_W-1:0] ptw_grant_req_id
);

  route_owner_e              issued_owner_q;
  logic [RT_ID_W-1:0]        issued_id_q;
  logic [31:0]               issued_addr_q;
  logic [31:0]               route_addr_d;
  logic [RT_ID_W-1:0]        next_id_q;
  logic                      lsu_replay_valid_q;
  logic [LD_ID_W-1:0]        lsu_replay_id_q;
  route_owner_e              owner_d;
  logic                      lsu_replay_valid_d;
  logic [LD_ID_W-1:0]        lsu_replay_id_d;
  logic                      ptw_l2_busy_q, ptw_l2_sent_q;
  logic [31:0]               ptw_l2_addr_q;
  logic [RT_ID_W-1:0]        ptw_l2_req_id_q;
  logic [3:0]                ptw_l2_axi_id_q;
  logic                      ptw_l2_acc, ptw_l2_done, ptw_l2_start;
  logic [31:0]               ptw_l2_start_addr;
  logic [RT_ID_W-1:0]        ptw_l2_start_id;

  mem_route_state u_state (.*);

  mem_route_resp u_resp (
    .resp_valid  (dcache_resp_load_valid),
    .resp_req_id (dcache_resp_load_req_id),
    .resp_data   (dcache_resp_load_data),
    .resp_replay (dcache_resp_load_replay),
    .resp3_retry (dcache_resp_load3_retry),
    .lsu_valid   (lsu_resp_load_valid),
    .lsu_req_id  (lsu_resp_load_req_id),
    .lsu_data    (lsu_resp_load_data),
    .lsu_replay  (lsu_resp_load_replay),
    .ic_valid    (icache_resp_valid),
    .ic_retry    (icache_resp_retry),
    .ic_miss     (icache_resp_miss),
    .ic_data     (icache_resp_data),
    .wakeup_walk (ptw_wakeup_walk),
    .*
  );

  mem_route_req u_req (
    .lsu_load_valid      (lsu_req_load_valid),
    .lsu_load_addr       (lsu_req_load_addr),
    .lsu_load_req_id     (lsu_req_load_req_id),
    .lsu_load_replay     (lsu_req_load_replay),
    .lsu_load_pc         (lsu_req_load_pc),
    .lsu_load_va         (lsu_req_load_va),
    .walk_req_valid      (ptw_walk_req_valid),
    .walk_req_addr       (ptw_walk_req_addr),
    .dcache_load_valid   (dcache_req_load_valid),
    .dcache_load_addr    (dcache_req_load_addr),
    .dcache_load_req_id  (dcache_req_load_req_id),
    .dcache_load_replay  (dcache_req_load_replay),
    .dcache_load_pc      (dcache_req_load_pc),
    .dcache_load_va      (dcache_req_load_va),
    .dcache_icache_probe (dcache_req_icache_probe),
    .grant_valid         (ptw_grant_valid),
    .grant_req_id        (ptw_grant_req_id),
    .*
  );

  // pass-through paths: store responses, MSHR fill notification, store requests
  for (genvar s = 0; s < NST; s++) begin : g_store
    assign lsu_resp_store_valid[s]   = dcache_resp_store_valid[s];
    assign lsu_resp_store_req_id[s]  = dcache_resp_store_req_id[s];
    assign lsu_resp_store_replay[s]  = dcache_resp_store_replay[s];
    assign dcache_req_store_valid[s]  = lsu_req_store_valid[s];
    assign dcache_req_store_addr[s]   = lsu_req_store_addr[s];
    assign dcache_req_store_data[s]   = lsu_req_store_data[s];
    assign dcache_req_store_strb[s]   = lsu_req_store_strb[s];
    assign dcache_req_store_l2[s]     = lsu_req_store_l2[s];
    assign dcache_req_store_req_id[s] = lsu_req_store_req_id[s];
  end
  assign lsu_resp_mshr_fill      = dcache_resp_mshr_fill;
  assign lsu_resp_mshr_fill_line = dcache_resp_mshr_fill_line;

endmodule

`default_nettype wire
