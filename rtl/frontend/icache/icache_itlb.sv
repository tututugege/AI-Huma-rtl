// Ref: front-end/icache/ICacheTop.cpp  comb_mmu_view;  back-end/Lsu/TlbMmu.cpp  TlbMmu (Kind::ITLB)
`default_nettype none

// Instruction TLB with page-table-walk client: the shared tlb_mmu_core with one fetch port.  The I-cache asks
// for the page of
// the fetch ({vtag, 12'b0}, access type fetch); the answer is (ppn_valid, ppn) for a hit, (ppn_valid, page_fault) for a
// permission/translation fault, nothing for a miss (the I-cache simply asks again next cycle).
// Modes per cycle (fence > cancel > translate): SFENCE.VMA flush, refetch cancels the walk.  Assumption
// (docs/modules/icache.md):
// itlb_flush always comes together with refetch, as in BackTop (SFENCE.VMA also flushes the pipe).
module icache_itlb import ttg_cfg_pkg::*; import icache_pkg::*; import tlb_mmu_pkg::*; #(
  parameter int ENTRIES = 64
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        itlb_flush,
  input  logic        refetch,
  input  logic        mmu_req_valid,
  input  logic [XLEN_BITS-13:0] mmu_req_vtag,
  input  logic [XLEN_BITS-1:0] csr_satp,
  input  logic [1:0]  csr_privilege,
  input  logic        csr_mxr,
  input  logic        csr_sum,
  input  logic        csr_mprv,
  input  logic [1:0]  csr_mpp,
  input  logic        ptw_req_ready,
  input  logic        ptw_resp_valid,
  input  logic        ptw_resp_fault,
  input  logic [VPN_W-1:0] ptw_resp_vpn,
  input  logic [LVL_W-1:0]        ptw_resp_leaf_level,
  input  logic [PPN_W-1:0] ptw_resp_leaf_ppn,
  input  logic [PERM_W-1:0] ptw_resp_leaf_perm,
  // 1 read-only CAM peek port (FDIP head; Block B is always same-page -> zero ITLB lookup!)
  input  logic [XLEN_BITS-1:0] peek_fdip_vaddr,
  output logic        peek_fdip_ok,
  output logic [31:0] peek_fdip_paddr,
  output logic        ppn_valid,
  output logic        page_fault,
  output logic [PPN_W-1:0] ppn,
  output logic        ptw_req_valid,
  output logic [VPN_W-1:0] ptw_req_vpn,
  output logic [21:0] ptw_req_root_ppn,
  output logic        ptw_resp_consumed,
  output logic        ptw_flush
);

  // 1-cycle boundary register on PTW response: cuts ptw_walk_resp_* input port from ITLB/ICache/dc_req_addr.
  tlb_mmu_ptw_resp_t ptw_resp_in, ptw_r_q;
  logic              ptw_r_v_q, ptw_r_v_d, ptw_take, core_ptw_consumed, core_ptw_req_ready;
  assign ptw_resp_in = '{fault: ptw_resp_fault, vpn: ptw_resp_vpn, level: ptw_resp_leaf_level,
                         ppn: ptw_resp_leaf_ppn, perm: ptw_resp_leaf_perm};
  assign ptw_take           = ptw_resp_valid && !ptw_r_v_q && !refetch && !itlb_flush && !ptw_req_valid;
  assign ptw_resp_consumed  = ptw_take;
  assign core_ptw_req_ready = ptw_req_ready && !ptw_r_v_q;
  assign ptw_r_v_d          = (refetch || itlb_flush) ? 1'b0
                            : (ptw_take ? 1'b1 : (ptw_r_v_q && !core_ptw_consumed && !ptw_req_valid));

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ptw_r_v_q <= 1'b0;
      ptw_r_q   <= '0;
    end else begin
      ptw_r_v_q <= ptw_r_v_d;
      if (ptw_take) ptw_r_q <= ptw_resp_in;
    end
  end

  logic        lane_req_valid [1];
  logic [XLEN_BITS-1:0] lane_req_vaddr [1];
  logic        lane_resp_valid [1];
  logic [1:0]  lane_resp_result [1];
  logic [31:0] lane_resp_paddr [1];
  logic [XLEN_BITS-1:0] peek_vaddr [1];
  logic        peek_ok    [1];
  logic [31:0] peek_paddr [1];

  assign lane_req_valid[0] = mmu_req_valid;
  assign lane_req_vaddr[0] = {mmu_req_vtag, 12'b0};
  assign peek_vaddr[0]     = peek_fdip_vaddr;
  assign peek_fdip_ok      = peek_ok[0];
  assign peek_fdip_paddr   = peek_paddr[0];

  /* verilator lint_off UNUSEDSIGNAL */
  logic             nc_walk_v;
  logic [VPN_W-1:0] nc_walk_vpn;
  logic [28:0]      nc_resp_paddr_p1 [1];
  logic [28:0]      nc_resp_paddr_m1 [1];
  /* verilator lint_on UNUSEDSIGNAL */

  tlb_mmu_core #(.LANES(1), .FETCH(1'b1), .ENTRIES(ENTRIES), .NPEEK(1)) u_core (
    .req_is_store('{default: 1'b0}),
    .clk, .rst_n, .fence(itlb_flush), .cancel(refetch),
    .satp(csr_satp), .privilege(csr_privilege), .mxr(csr_mxr), .sum(csr_sum), .mprv(csr_mprv), .mpp(csr_mpp),
    .req_valid(lane_req_valid), .req_vaddr(lane_req_vaddr),
    .ptw_req_ready(core_ptw_req_ready), .ptw_resp_valid(ptw_r_v_q), .ptw_resp(ptw_r_q),
    .pf_page_set(1'b0), .pf_page_vpn('0),
    .peek_vaddr, .peek_ok, .peek_paddr,
    .resp_valid(lane_resp_valid), .resp_result(lane_resp_result), .resp_paddr(lane_resp_paddr),
    .resp_paddr_p1(nc_resp_paddr_p1), .resp_paddr_m1(nc_resp_paddr_m1),
    .ptw_req_valid, .ptw_req_vpn, .ptw_req_root_ppn, .ptw_resp_consumed(core_ptw_consumed), .ptw_flush,
    .walk_next_v(nc_walk_v), .walk_next_vpn(nc_walk_vpn)
  );

  always_comb begin
    ppn_valid  = lane_resp_valid[0] && (lane_resp_result[0] == RES_HIT || lane_resp_result[0] == RES_FAULT);
    page_fault = lane_resp_valid[0] && lane_resp_result[0] == RES_FAULT;
    ppn        = (ppn_valid && !page_fault) ? lane_resp_paddr[0][31:12] : '0;
  end

  // lane_resp_paddr[11:0] and the page-fault paddr are not consumed
`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(itlb_flush && !refetch))
    else $error("icache_itlb: itlb_flush without refetch (assumption of the ITLB mode selection)");
`endif

endmodule

`default_nettype wire
