// Ref: back-end/Lsu/TlbMmu.cpp  class TlbMmu  (reference model commit 2f31e8d; DTLB instance of BackTop::comb_lsu_mmu)
`default_nettype none

// Back-end DTLB with page-table-walk client: one translation port per physical AGU (LSU_AGU_COUNT; with shared AGUs a
// port serves a load or a store address, the type comes with the request). During fence / cancel cycles no request is
// answered (mmu2lsu_io is all zero in the reference model).
module tlb_mmu import ttg_cfg_pkg::*; import tlb_mmu_pkg::*; #(
  parameter int IDX_W = (LDQ_IDX_WIDTH > STQ_IDX_WIDTH) ? LDQ_IDX_WIDTH : STQ_IDX_WIDTH   // LSU_MMU_IDX_WIDTH
) (
  input  logic clk,
  input  logic rst_n,
  input  logic [LSU_AGU_COUNT-1:0] req_valid,
  input  logic [XLEN_BITS-1:0] req_vaddr [LSU_AGU_COUNT],
  input  logic [IDX_W-1:0] req_entry_idx [LSU_AGU_COUNT],
  input  logic [LSU_AGU_COUNT-1:0] req_is_store,
  input  logic [LSU_AGU_COUNT-1:0] req_is_pf,
  input  logic [XLEN_BITS-1:0] csr_status_satp,
  input  logic [1:0] csr_status_privilege,
  input  logic csr_status_mstatus_mxr,
  input  logic csr_status_mstatus_sum,
  input  logic csr_status_mstatus_mprv,
  input  logic [1:0] csr_status_mstatus_mpp,
  input  logic rob_bcast_fence,
  input  logic rob_bcast_flush,
  input  logic dec_bcast_mispred,
  input  logic ptw_walk_req_ready,
  input  logic ptw_walk_resp_valid,
  input  logic ptw_walk_resp_fault,
  input  logic [VPN_W-1:0] ptw_walk_resp_vpn,
  input  logic [PPN_W-1:0] ptw_walk_resp_leaf_ppn,
  input  logic [PERM_W-1:0] ptw_walk_resp_leaf_perm,
  input  logic [LVL_W-1:0] ptw_walk_resp_leaf_level,
  output logic [LSU_AGU_COUNT-1:0] resp_valid,
  output logic [1:0] resp_result [LSU_AGU_COUNT],
  output logic [PA_BITS-1:0] resp_paddr [LSU_AGU_COUNT],
  output logic [PA_ADJ_W-1:0] resp_paddr_p1 [LSU_AGU_COUNT],
  output logic [PA_ADJ_W-1:0] resp_paddr_m1 [LSU_AGU_COUNT],
  output logic [LSU_AGU_COUNT-1:0] resp_mmio,
  output logic [LSU_AGU_COUNT-1:0] resp_pa_ovf,
  output logic [IDX_W-1:0] resp_entry_idx [LSU_AGU_COUNT],
  output logic ptw_walk_req_valid,
  output logic [VPN_W-1:0] ptw_walk_req_vpn,
  output logic [PPN_W-1:0] ptw_walk_req_root_ppn,
  output logic ptw_walk_resp_consumed,
  output logic ptw_walk_flush
);

  localparam int LANES = LSU_AGU_COUNT;

  logic        lane_req_valid [LANES];
  logic        lane_req_is_store [LANES];
  logic [XLEN_BITS-1:0] lane_req_vaddr [LANES];
  logic        lane_resp_valid [LANES];
  logic [1:0]  lane_resp_result [LANES];
  logic [PA_BITS-1:0]  lane_resp_paddr [LANES];
  logic [PA_ADJ_W-1:0] lane_resp_paddr_p1 [LANES];
  logic [PA_ADJ_W-1:0] lane_resp_paddr_m1 [LANES];
  logic        lane_resp_mmio [LANES];
  tlb_mmu_ptw_resp_t ptw_resp;

  assign ptw_resp = '{fault: ptw_walk_resp_fault, vpn: ptw_walk_resp_vpn, level: ptw_walk_resp_leaf_level,
                      ppn: ptw_walk_resp_leaf_ppn, perm: ptw_walk_resp_leaf_perm};

  /* verilator lint_off UNUSEDSIGNAL */
  logic               nc_peek_ok    [1];
  logic [PA_BITS-1:0] nc_peek_paddr [1];
  logic               nc_walk_v;
  logic [VPN_W-1:0]   nc_walk_vpn;
  /* verilator lint_on UNUSEDSIGNAL */

  tlb_mmu_core #(.LANES(LANES), .FETCH(1'b0), .ENTRIES(DTLB_ENTRIES), .NPEEK(0), .FWD_REQ_IS_PF(1'b1)) u_core (
    .clk, .rst_n,
    .fence(rob_bcast_fence), .cancel(rob_bcast_flush || dec_bcast_mispred),
    .satp(csr_status_satp), .privilege(csr_status_privilege), .mxr(csr_status_mstatus_mxr),
    .sum(csr_status_mstatus_sum), .mprv(csr_status_mstatus_mprv), .mpp(csr_status_mstatus_mpp),
    .req_valid(lane_req_valid), .req_vaddr(lane_req_vaddr), .req_is_store(lane_req_is_store),
    .ptw_req_ready(ptw_walk_req_ready), .ptw_resp_valid(ptw_walk_resp_valid), .ptw_resp,
    .pf_page_set(1'b0), .pf_page_vpn({{(VPN_W-LANES){1'b0}}, req_is_pf}),
    .peek_vaddr('{default: '0}), .peek_ok(nc_peek_ok), .peek_paddr(nc_peek_paddr),
    .resp_valid(lane_resp_valid), .resp_result(lane_resp_result), .resp_paddr(lane_resp_paddr),
    .resp_paddr_p1(lane_resp_paddr_p1), .resp_paddr_m1(lane_resp_paddr_m1), .resp_mmio(lane_resp_mmio),
    .ptw_req_valid(ptw_walk_req_valid), .ptw_req_vpn(ptw_walk_req_vpn), .ptw_req_root_ppn(ptw_walk_req_root_ppn),
    .ptw_resp_consumed(ptw_walk_resp_consumed), .ptw_flush(ptw_walk_flush),
    .walk_next_v(nc_walk_v), .walk_next_vpn(nc_walk_vpn)
  );

  logic [1:0]  dtlb_eff_priv;
  logic        dtlb_bare;
  assign dtlb_eff_priv = effective_priv(ACC_LOAD, csr_status_privilege,
                                        csr_status_mstatus_mprv, csr_status_mstatus_mpp);
  assign dtlb_bare     = (dtlb_eff_priv == 2'd3) || !satp_on(csr_status_satp);

  for (genvar i = 0; i < LANES; i++) begin : g_port
    assign lane_req_valid[i] = req_valid[i];
    assign lane_req_is_store[i] = req_is_store[i];
    assign lane_req_vaddr[i] = req_vaddr[i];
    assign resp_valid[i] = lane_resp_valid[i];
    assign resp_result[i] = lane_resp_result[i];
    assign resp_paddr[i] = lane_resp_paddr[i];
    assign resp_paddr_p1[i] = lane_resp_paddr_p1[i];
    assign resp_paddr_m1[i] = lane_resp_paddr_m1[i];
    assign resp_mmio[i] = lane_resp_mmio[i];
    assign resp_pa_ovf[i] = dtlb_bare && RV64 && ((64'(req_vaddr[i]) >> PA_BITS) != 64'd0);
    assign resp_entry_idx[i] = req_entry_idx[i];
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = 0; i < LANES; i++) begin
        if (resp_valid[i] && (resp_result[i] == RES_HIT)) begin
          if (resp_pa_ovf[i] && !(resp_mmio[i] && (resp_paddr[i] == PA_BITS'(32'h7fff_ffff))))
            $error("tlb_mmu: lane %0d resp_pa_ovf=1 without clamped PA (mmio=%b pa=%h)",
                   i, resp_mmio[i], resp_paddr[i]);
          if (!resp_pa_ovf[i] && (resp_paddr[i][11:0] != req_vaddr[i][11:0]))
            $error("tlb_mmu: lane %0d resp_pa_ovf=0 with mismatched offset (va=%h pa=%h)",
                   i, req_vaddr[i], resp_paddr[i]);
          if ({resp_paddr[i][PA_BITS-1:12], resp_pa_ovf[i] ? 12'hfff : req_vaddr[i][11:0]} != resp_paddr[i])
            $error("tlb_mmu: lane %0d pa_ovf reconstruction mismatch (va=%h pa=%h ovf=%b)",
                   i, req_vaddr[i], resp_paddr[i], resp_pa_ovf[i]);
        end
      end
    end
  end
`endif

endmodule

`default_nettype wire
