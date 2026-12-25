// Ref: MemSubSystem/include/MemPtwBlock.h  MemPtwBlock (DTLB 4-slot decoupled STLB + ITLB client + shared walker)
`default_nettype none

// Page-table walker shared by the DTLB (client 0, 4-slot decoupled STLB queue) and ITLB (client 1, 1-slot).
// Top-level ports are unchanged.
module ptw_walk_ref import memcpu_pkg::*; import ttg_cfg_pkg::*; import ttg_sram_pkg::*; (
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  input  logic [PT_NCLIENT-1:0] client_req_valid,
  input  logic [PT_VPN_W-1:0]     client_req_vpn       [PT_NCLIENT],
  input  logic [PT_PPN_IN_W-1:0]  client_req_root_ppn  [PT_NCLIENT],
  input  logic                    client_resp_consumed [PT_NCLIENT],
  input  logic                    client_flush         [PT_NCLIENT],
  input  logic                    sfence_flush,
  input  logic                    grant_valid,
  input  logic [PT_ID_W-1:0]      grant_req_id,
  input  logic                    event_valid,
  input  logic [XLEN_BITS-1:0]    event_data,
  input  logic [PT_ID_W-1:0]      event_req_id,
  input  logic                    wakeup_walk,
  output logic                    client_req_ready       [PT_NCLIENT],
  output logic                    client_resp_valid      [PT_NCLIENT],
  output logic                    client_resp_fault      [PT_NCLIENT],
  output logic [PT_VPN_W-1:0]     client_resp_vpn        [PT_NCLIENT],
  output logic [PT_PPN_W-1:0]     client_resp_leaf_ppn   [PT_NCLIENT],
  output logic [PT_PERM_W-1:0]    client_resp_leaf_perm  [PT_NCLIENT],
  output logic [PT_LVL_W-1:0]     client_resp_leaf_level [PT_NCLIENT],
  output logic                    issue_walk_read,
  output logic [PA_BITS-1:0]      walk_read_addr
);

  // Client 1 (ITLB): standard 1-slot ptw_walk_client
  logic                 itlb_pending_a, itlb_sel, itlb_publish;
  logic [PT_VPN_W-1:0]  itlb_vpn_a;
  logic [PT_PPN_W-1:0]  itlb_root_a;
  logic                 pub_fault;
  logic [PT_LVL_W-1:0]  pub_level;
  logic [PT_PPN_W-1:0]  pub_ppn;
  logic [PT_PERM_W-1:0] pub_perm;

  ptw_walk_client u_itlb_client (
    .clk, .rst_n,
    .req_valid       (client_req_valid[1]),
    .req_vpn         (client_req_vpn[1]),
    .req_root_ppn    (client_req_root_ppn[1]),
    .resp_consumed   (client_resp_consumed[1]),
    .flush           (client_flush[1]),
    .req_ready       (client_req_ready[1]),
    .resp_valid      (client_resp_valid[1]),
    .resp_fault      (client_resp_fault[1]),
    .resp_vpn        (client_resp_vpn[1]),
    .resp_leaf_ppn   (client_resp_leaf_ppn[1]),
    .resp_leaf_perm  (client_resp_leaf_perm[1]),
    .resp_leaf_level (client_resp_leaf_level[1]),
    .pending_a       (itlb_pending_a),
    .vpn_a           (itlb_vpn_a),
    .root_ppn_a      (itlb_root_a),
    .sel             (itlb_sel),
    .publish         (itlb_publish),
    .pub_fault, .pub_ppn, .pub_perm, .pub_level
  );

  // Shared walker engine + DTLB 4-slot decoupled STLB queue
  ptw_walk_engine_ref u_engine (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .dtlb_req_valid        (client_req_valid[0]),
    .dtlb_req_vpn          (client_req_vpn[0]),
    .dtlb_req_root_ppn     (client_req_root_ppn[0]),
    .dtlb_resp_consumed    (client_resp_consumed[0]),
    .dtlb_flush            (client_flush[0]),
    .dtlb_req_ready        (client_req_ready[0]),
    .dtlb_resp_valid       (client_resp_valid[0]),
    .dtlb_resp_fault       (client_resp_fault[0]),
    .dtlb_resp_vpn         (client_resp_vpn[0]),
    .dtlb_resp_leaf_ppn    (client_resp_leaf_ppn[0]),
    .dtlb_resp_leaf_perm   (client_resp_leaf_perm[0]),
    .dtlb_resp_leaf_level  (client_resp_leaf_level[0]),
    .itlb_pending_a        (itlb_pending_a),
    .itlb_vpn_a            (itlb_vpn_a),
    .itlb_root_ppn_a       (itlb_root_a),
    .itlb_flush            (client_flush[1]),
    .itlb_sel              (itlb_sel),
    .itlb_publish          (itlb_publish),
    .pub_fault, .pub_ppn, .pub_perm, .pub_level,
    .sfence_flush          (sfence_flush),
    .grant_valid, .grant_req_id, .event_valid, .event_data, .event_req_id, .wakeup_walk,
    .issue_walk_read, .walk_read_addr
  );

endmodule

`default_nettype wire
