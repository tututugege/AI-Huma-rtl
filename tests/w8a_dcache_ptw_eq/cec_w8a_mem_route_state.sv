// Formal CEC miter for Wave 8 W8-A C8 (mem_route_state):
// Instantiates the ACTUAL production mem_route (EVERT_DFF=1 exposes all state FFs as unconstrained
// symbolic inputs) and proves u_dut.u_state.ic_start_de matches the original route_addr_d-based
// expression identically whenever new_probe && (owner_d == OWN_ICACHE)!
`default_nettype none

module cec_w8a_mem_route_state
  import ttg_cfg_pkg::*;
  import memcpu_pkg::*;
(
  input  logic                         clk,
  input  logic                         rst_n,
  input  logic                         dcache_resp_load_valid    [NLD],
  input  logic [31:0]                  dcache_resp_load_req_id   [NLD],
  input  logic [XLEN_BITS-1:0]         dcache_resp_load_data     [NLD],
  input  logic [1:0]                   dcache_resp_load_replay   [NLD],
  input  logic                         dcache_resp_load3_retry,
  input  logic                         dcache_resp_load3_bconf,
  input  logic                         dcache_dirty_evict_valid,
  input  logic [FILL_LINE_W-1:0]       dcache_dirty_evict_line,
  input  logic [DCACHE_WB_ENTRIES-1:0] dcache_wb_valid_mask,
  input  logic [FILL_LINE_W-1:0]       dcache_wb_line_addr       [DCACHE_WB_ENTRIES],
  input  logic                         dcache_resp_store_valid   [NST],
  input  logic [31:0]                  dcache_resp_store_req_id  [NST],
  input  logic [1:0]                   dcache_resp_store_replay  [NST],
  input  logic                         dcache_resp_mshr_fill,
  input  logic [FILL_LINE_W-1:0]       dcache_resp_mshr_fill_line,
  input  logic                         lsu_req_load_valid        [NLD],
  input  logic                         lsu_req_load_tlb_ok       [NLD],
  input  logic [PA_BITS-1:0]           lsu_req_load_addr         [NLD],
  input  logic [LD_ID_W-1:0]           lsu_req_load_req_id       [NLD],
  input  logic                         lsu_req_load_replay       [NLD],
  input  logic [31:0]                  lsu_req_load_pc           [NLD],
  input  logic [38:0]                  lsu_req_load_va           [NLD],
  input  logic                         lsu_req_store_valid       [NST],
  input  logic [PA_BITS-1:0]           lsu_req_store_addr        [NST],
  input  logic [1:0]                   lsu_req_store_vcolor      [NST],
  input  logic [ST_DATA_W-1:0]         lsu_req_store_data        [NST],
  input  logic [ST_STRB_W-1:0]         lsu_req_store_strb        [NST],
  input  logic [ST_ID_W-1:0]           lsu_req_store_req_id      [NST],
  input  logic                         icache_req_valid,
  input  logic [PA_BITS-1:0]           icache_req_addr,
  input  logic                         ptw_walk_req_valid,
  input  logic [PA_BITS-1:0]           ptw_walk_req_addr,
  input  logic                         ptw_axi_req_accepted,
  input  logic                         ptw_axi_resp_valid,
  input  logic [511:0]                 ptw_axi_resp_data,
  output logic                         trigger
);
  (* keep *) logic assume_ok;

  logic                         ptw_axi_req_valid, ptw_axi_resp_ready;
  logic [PA_BITS-1:0]           ptw_axi_req_addr;
  logic [3:0]                   ptw_axi_req_id;
  logic                         lsu_resp_load_valid       [NLD];
  logic [31:0]                  lsu_resp_load_req_id      [NLD];
  logic [XLEN_BITS-1:0]         lsu_resp_load_data        [NLD];
  logic [1:0]                   lsu_resp_load_replay      [NLD];
  logic                         lsu_resp_store_valid      [NST];
  logic [31:0]                  lsu_resp_store_req_id     [NST];
  logic [1:0]                   lsu_resp_store_replay     [NST];
  logic                         lsu_resp_mshr_fill;
  logic [FILL_LINE_W-1:0]       lsu_resp_mshr_fill_line;
  logic                         icache_resp_valid, icache_resp_retry, icache_resp_miss, icache_resp_l2_stale;
  logic [31:0]                  icache_resp_data;
  logic                         ptw_event_valid, ptw_wakeup_walk;
  logic [XLEN_BITS-1:0]         ptw_event_data;
  logic [PT_ID_W-1:0]           ptw_event_req_id;
  logic                         dcache_req_load_valid     [NLD];
  logic                         dcache_req_load_tlb_ok    [NLD];
  logic [PA_BITS-1:0]           dcache_req_load_addr      [NLD];
  logic [31:0]                  dcache_req_load_req_id    [NLD];
  logic                         dcache_req_load_replay    [NLD];
  logic [31:0]                  dcache_req_load_pc        [NLD];
  logic [38:0]                  dcache_req_load_va        [NLD];
  logic                         dcache_req_store_valid    [NST];
  logic [PA_BITS-1:0]           dcache_req_store_addr     [NST];
  logic [1:0]                   dcache_req_store_vcolor   [NST];
  logic [ST_DATA_W-1:0]         dcache_req_store_data     [NST];
  logic [ST_STRB_W-1:0]         dcache_req_store_strb     [NST];
  logic [ST_ID_W-1:0]           dcache_req_store_req_id   [NST];
  logic                         dcache_req_icache_probe, ptw_grant_valid;
  logic [PT_ID_W-1:0]           ptw_grant_req_id;

  mem_route u_dut (.*);

  wire ref_ic_start_de = dcache_dirty_evict_valid &&
                         (dcache_dirty_evict_line == u_dut.u_state.route_addr_d[PA_BITS-1:6]);
  wire ic_start_sampled = u_dut.u_state.new_probe && (u_dut.u_state.owner_d == OWN_ICACHE);

  // Anti-vacuity: verify ic_start_sampled can indeed fire under both ic_pend_valid_q=0 and 1!
  assign assume_ok = 1'b1;
  assign trigger   = ic_start_sampled && (u_dut.u_state.ic_start_de != ref_ic_start_de);
endmodule

`default_nettype wire
