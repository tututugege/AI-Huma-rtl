// Ref: MemSubSystem/MemRouteBlock.cpp  MemRouteBlock::comb_request
`default_nettype none

// Request side: ICache / PTW lookup-only coherence probes share load port P3 (ICACHE > WALK);
// neither allocates an L1D MSHR (dcache_icache_probe = 1 for both). On PTW probe miss,
// mem_route_req drives MASTER_PTW_R directly to private L2 with zero launch bubble (EXP-076).
module mem_route_req import ttg_cfg_pkg::*; import memcpu_pkg::*; (
  input  logic                      lsu_load_valid   [NLD],
  input  logic [31:0]               lsu_load_addr    [NLD],
  input  logic [LD_ID_W-1:0]        lsu_load_req_id  [NLD],
  input  logic                      lsu_load_replay  [NLD],
  input  logic [31:0]               lsu_load_pc      [NLD],
  input  logic [38:0]               lsu_load_va      [NLD],
  input  logic                      icache_req_valid,
  input  logic [31:0]               icache_req_addr,
  input  logic                      walk_req_valid,
  input  logic [31:0]               walk_req_addr,
  input  route_owner_e              issued_owner_q,
  input  logic [RT_ID_W-1:0]        next_id_q,
  // PTW -> L2 channel state & comb flags
  input  logic                      ptw_l2_busy_q,
  input  logic                      ptw_l2_sent_q,
  input  logic [31:0]               ptw_l2_addr_q,
  input  logic [3:0]                ptw_l2_axi_id_q,
  input  logic                      ptw_l2_acc,
  input  logic                      ptw_l2_done,
  input  logic                      ptw_l2_start,
  input  logic [31:0]               ptw_l2_start_addr,
  output logic                      dcache_load_valid  [NLD],
  output logic [31:0]               dcache_load_addr   [NLD],
  output logic [31:0]               dcache_load_req_id [NLD],
  output logic                      dcache_load_replay [NLD],
  output logic [31:0]               dcache_load_pc     [NLD],
  output logic [38:0]               dcache_load_va     [NLD],
  output logic                      dcache_icache_probe,
  output logic [31:0]               route_addr_d,
  output logic                      grant_valid,
  output logic [RT_ID_W-1:0]        grant_req_id,
  output route_owner_e              owner_d,
  output logic                      lsu_replay_valid_d,
  output logic [LD_ID_W-1:0]        lsu_replay_id_d,
  // Direct PTW -> L2 AXI master port (MASTER_PTW_R)
  output logic                      ptw_axi_req_valid,
  output logic [31:0]               ptw_axi_req_addr,
  output logic [3:0]                ptw_axi_req_id,
  output logic                      ptw_axi_resp_ready
);

  // ---- arbitration (ICACHE > WALK; PTW gated while an L2 read is in flight) ----
  wire icache_cand = icache_req_valid && (issued_owner_q != OWN_ICACHE);
  wire walk_cand   = walk_req_valid && (issued_owner_q != OWN_WALK) &&
                     !(ptw_l2_busy_q || ptw_l2_start);

  always_comb begin
    if (icache_cand)    owner_d = OWN_ICACHE;
    else if (walk_cand) owner_d = OWN_WALK;
    else                owner_d = OWN_NONE;
  end

  wire granted = owner_d != OWN_NONE;
  assign route_addr_d = (owner_d == OWN_ICACHE) ? icache_req_addr : walk_req_addr;

  // ---- DCache load ports: pass-through, port P3 replaced by the route probe ----
  for (genvar p = 0; p < NLD; p++) begin : g_port
    if (p == P3) begin : g_shared
      assign dcache_load_valid[p]  = granted ? 1'b1 : lsu_load_valid[p];
      assign dcache_load_addr[p]   = granted ? route_addr_d : lsu_load_addr[p];
      assign dcache_load_req_id[p] = granted ? {1'b1, {(31 - RT_ID_W){1'b0}}, next_id_q} : {1'b0, lsu_load_req_id[p]};
      assign dcache_load_replay[p] = granted ? 1'b0 : lsu_load_replay[p];
      assign dcache_load_pc[p]     = granted ? 32'd0 : lsu_load_pc[p];
      assign dcache_load_va[p]     = granted ? 39'd0 : lsu_load_va[p];
    end else begin : g_lsu_only
      assign dcache_load_valid[p]  = lsu_load_valid[p];
      assign dcache_load_addr[p]   = lsu_load_addr[p];
      assign dcache_load_req_id[p] = {1'b0, lsu_load_req_id[p]};
      assign dcache_load_replay[p] = lsu_load_replay[p];
      assign dcache_load_pc[p]     = lsu_load_pc[p];
      assign dcache_load_va[p]     = lsu_load_va[p];
    end
  end

  // Both ICache and PTW perform lookup-only L1D coherence probes (zero L1D MSHR allocation)
  assign dcache_icache_probe = (owner_d == OWN_ICACHE) || (owner_d == OWN_WALK);
  assign grant_valid         = (owner_d == OWN_WALK);
  assign grant_req_id        = next_id_q;
  assign lsu_replay_valid_d  = lsu_load_valid[P3];
  assign lsu_replay_id_d     = lsu_load_req_id[P3];

  // ---- Direct PTW -> L2 AXI master port ----
  wire sent_now = ptw_l2_sent_q || ptw_l2_acc;
  always_comb begin
    ptw_axi_req_valid  = 1'b0;
    ptw_axi_req_addr   = 32'd0;
    ptw_axi_req_id     = 4'd0;
    ptw_axi_resp_ready = 1'b0;
    if (ptw_l2_busy_q && !ptw_l2_done) begin
      if (!sent_now) begin
        ptw_axi_req_valid = 1'b1;
        ptw_axi_req_addr  = {ptw_l2_addr_q[31:6], 6'd0};
        ptw_axi_req_id    = ptw_l2_axi_id_q;
      end else begin
        ptw_axi_resp_ready = 1'b1;
      end
    end else if (ptw_l2_done) begin
      ptw_axi_resp_ready = 1'b1;
    end else if (ptw_l2_start) begin
      ptw_axi_req_valid = 1'b1;
      ptw_axi_req_addr  = {ptw_l2_start_addr[31:6], 6'd0};
      ptw_axi_req_id    = ptw_l2_axi_id_q;
    end
  end

  logic unused_ok;
  assign unused_ok = &{1'b0, ptw_l2_addr_q[5:0], ptw_l2_start_addr[5:0]};

endmodule

`default_nettype wire
