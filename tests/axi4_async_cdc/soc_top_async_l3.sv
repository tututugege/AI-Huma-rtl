`default_nettype none
// Ref: tests/axi4_async_cdc  Dual-clock soc_top wrapper with mem_top #(.L3_ASYNC_EN(1'b1))
// Verification-only wrapper: clocks core_top + core_tile_mem on clk (clk_core) and l3_subsys + SimDDR
// on independent clk_uncore (e.g. 1/2 clk_core) to prove full-core 0-FM-diff execution across the async bridge.
module soc_top_async_l3 import ttg_cfg_pkg::*; import tlb_mmu_pkg::*;
(
  input  logic clk,
  input  logic clk_cpu,
  input  logic clk_uncore,
  input  logic rst_n,
  input  logic rst_uncore_n,
  output logic init_done,
  output logic l3_init_done,
  input  logic interrupt_inject_external_irq_pending,
  input  logic interrupt_inject_external_irq_pending_valid,
  input  logic interrupt_inject_supervisor_external_irq_pending,
  input  logic interrupt_inject_supervisor_external_irq_pending_valid,
  input  logic interrupt_inject_timer_irq_pending,
  input  logic interrupt_inject_timer_irq_pending_valid,
  output logic [XLEN_BITS-1:0] ftq_commit_info_resp_pc [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0] out_commit_entry_uop_diag_val [COMMIT_WIDTH],
  output logic out_mispred,
  output logic [XLEN_BITS-1:0] out_redirect_pc,
  output logic rob_bcast_exception,
  output logic rob_bcast_fence,
  output logic rob_bcast_fence_i,
  output logic rob_bcast_flush,
  output logic rob_bcast_mret,
  output logic [XLEN_BITS-1:0] rob_bcast_pc,
  output logic rob_bcast_sret,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_br_taken,
  output logic [5:0] rob_commit_uop_dest_areg [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_dest_en,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_page_fault_inst,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_page_fault_load,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_page_fault_store,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_rob_flag,
  output logic [ROB_IDX_WIDTH-1:0] rob_commit_uop_rob_idx [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_stq_flag,
  output logic [5:0] rob_commit_uop_stq_idx [COMMIT_WIDTH],
  output logic [4:0] rob_commit_uop_type [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0] rob_commit_valid,
  output logic phase0,
  input  logic env_modeled,
  input  logic [XLEN_BITS-1:0] env_rdata,
  output logic env_rd_en,
  output logic [31:0] env_rd_addr,
  output logic [2:0] env_rd_func3,
  input  logic d_arready,
  input  logic d_rvalid,
  input  logic [5:0] d_rid,
  input  logic [255:0] d_rdata,
  input  logic d_awready,
  input  logic d_wready,
  input  logic d_bvalid,
  input  logic [5:0] d_bid,
  input  logic [1:0] d_bresp,
  output logic d_rready,
  output logic d_bready,
  output logic d_arvalid,
  output logic [5:0] d_arid,
  output logic [31:0] d_araddr,
  output logic [7:0] d_arlen,
  output logic d_awvalid,
  output logic [5:0] d_awid,
  output logic [31:0] d_awaddr,
  output logic [7:0] d_awlen,
  output logic d_wvalid,
  output logic [255:0] d_wdata,
  output logic [31:0] d_wstrb,
  output logic d_wlast
);
  logic mem_req_ready, mem_req_accepted, mem_resp_valid, mem_req_valid, mem_req_bypass, mem_resp_ready;
  logic [3:0]  mem_req_accepted_id, mem_resp_id, mem_req_id;
  logic [31:0] mem_req_addr, mem_resp_data [ICACHE_WORD_NUM], dc_resp_data, dc_req_addr;
  logic [7:0]  mem_req_total_size;
  logic dc_resp_valid, dc_resp_retry, dc_resp_miss, dc_req_valid;
  logic itlb_walk_req_ready, itlb_walk_resp_valid, itlb_walk_resp_fault;
  logic itlb_walk_req_valid, itlb_walk_resp_consumed, itlb_walk_flush;
  logic [VPN_W-1:0]  itlb_walk_resp_vpn, itlb_walk_req_vpn;
  logic [PPN_W-1:0]  itlb_walk_resp_leaf_ppn;
  logic [PERM_W-1:0] itlb_walk_resp_leaf_perm;
  logic [LVL_W-1:0]  itlb_walk_resp_leaf_level;
  logic [21:0]       itlb_walk_req_root_ppn;
  logic dtlb_walk_req_ready, dtlb_walk_resp_valid, dtlb_walk_resp_fault;
  logic dtlb_walk_req_valid, dtlb_walk_resp_consumed, dtlb_walk_flush;
  logic [VPN_W-1:0]  dtlb_walk_resp_vpn, dtlb_walk_req_vpn;
  logic [PPN_W-1:0]  dtlb_walk_resp_leaf_ppn;
  logic [PERM_W-1:0] dtlb_walk_resp_leaf_perm;
  logic [LVL_W-1:0]  dtlb_walk_resp_leaf_level;
  logic [21:0]       dtlb_walk_req_root_ppn;
  logic [XLEN_BITS-1:0] dcache2lsu_load_resps_data [LSU_LDU_COUNT];
  logic [1:0]  dcache2lsu_load_resps_replay [LSU_LDU_COUNT];
  logic [31:0] dcache2lsu_load_resps_req_id [LSU_LDU_COUNT];
  logic        dcache2lsu_load_resps_valid [LSU_LDU_COUNT];
  logic        dcache2lsu_load_retry_busy [LSU_LDU_COUNT], dcache2lsu_store_retry_busy [LSU_STA_COUNT];
  logic        dcache2lsu_mshr_fill;
  logic [25:0] dcache2lsu_mshr_fill_line;
  logic [1:0]  dcache2lsu_store_resps_replay [LSU_STA_COUNT];
  logic [31:0] dcache2lsu_store_resps_req_id [LSU_STA_COUNT];
  logic        dcache2lsu_store_resps_valid [LSU_STA_COUNT];
  logic [31:0] lsu2dcache_load_ports_addr [LSU_LDU_COUNT], lsu2dcache_load_ports_pc [LSU_LDU_COUNT];
  logic [30:0] lsu2dcache_load_ports_req_id [LSU_LDU_COUNT];
  logic        lsu2dcache_load_ports_replay [LSU_LDU_COUNT], lsu2dcache_load_ports_valid [LSU_LDU_COUNT];
  logic [38:0] lsu2dcache_load_ports_va [LSU_LDU_COUNT];
  logic [LSU_LDU_COUNT-1:0] pf_xq_v, pf_xq_llc, pf_xans_v, pf_xans_llc;
  logic [38:0] pf_xq_va [LSU_LDU_COUNT];
  logic [2:0]  pf_xq_pop;
  logic [25:0] pf_xans_line [LSU_LDU_COUNT];
  logic [31:0] lsu2dcache_store_ports_addr [LSU_STA_COUNT];
  logic [XLEN_BITS-1:0] lsu2dcache_store_ports_data [LSU_STA_COUNT];
  logic [5:0]  lsu2dcache_store_ports_req_id [LSU_STA_COUNT];
  logic [DST_STRB_W-1:0] lsu2dcache_store_ports_strb [LSU_STA_COUNT];
  logic [DST_L2_W-1:0]   lsu2dcache_store_ports_l2 [LSU_STA_COUNT];
  logic        lsu2dcache_store_ports_valid [LSU_STA_COUNT];
  logic        peripheral_req_is_mmio, peripheral_req_wen;
  logic [31:0] peripheral_req_mmio_addr;
  logic [2:0]  peripheral_req_mmio_func3;
  logic [XLEN_BITS-1:0] peripheral_req_mmio_wdata;
  logic        peripheral_resp_is_mmio, peripheral_resp_ready;
  logic [XLEN_BITS-1:0] peripheral_resp_mmio_rdata;

  /* verilator lint_off UNUSEDSIGNAL */
  logic        unused_mmio_arvalid, unused_mmio_rready, unused_mmio_awvalid, unused_mmio_wvalid;
  logic        unused_mmio_wlast, unused_mmio_bready, unused_mmio_arlock, unused_mmio_awlock;
  logic [3:0]  unused_mmio_arid, unused_mmio_awid, unused_mmio_arcache, unused_mmio_awcache;
  logic [3:0]  unused_mmio_arqos, unused_mmio_awqos, unused_mmio_arregion, unused_mmio_awregion;
  logic [31:0] unused_mmio_araddr, unused_mmio_awaddr;
  logic [7:0]  unused_mmio_arlen, unused_mmio_awlen, unused_mmio_wstrb;
  logic [2:0]  unused_mmio_arsize, unused_mmio_awsize, unused_mmio_arprot, unused_mmio_awprot;
  logic [1:0]  unused_mmio_arburst, unused_mmio_awburst;
  logic [63:0] unused_mmio_wdata;
  logic        unused_l3_rst_n;
  /* verilator lint_on UNUSEDSIGNAL */

  logic                                   core_rst_n;
  logic [ttg_sram_pkg::SRAM_SWEEP_AW-1:0] rst_sw_addr;
  ttg_rst_sweep u_rst_sweep (.clk, .rst_n_i(rst_n), .rst_n_o(core_rst_n), .sw_addr_o(rst_sw_addr), .init_done);

  core_top u_core (
    .clk(clk_cpu),
    .rst_n(core_rst_n),
    .rst_sw_addr(rst_sw_addr),
    .interrupt_inject_software_irq_pending(1'b0),
    .interrupt_inject_software_irq_pending_valid(1'b0),
    .*
  );

  mem_top #(.EXT_MMIO_EN(1'b0), .L3_ASYNC_EN(1'b1), .L3_CDC_DEPTH(8)) u_mem (
    .clk,
    .rst_n(core_rst_n),
    .rst_sw_addr(rst_sw_addr),
    .clk_uncore(clk_uncore),
    .rst_uncore_n(rst_uncore_n),
    .dft_test_mode(1'b0),
    .l3_rst_n_o(unused_l3_rst_n),
    .l3_init_done(l3_init_done),
    .mmio_arready(1'b0), .mmio_rvalid(1'b0), .mmio_rid(4'd0), .mmio_rdata(64'd0), .mmio_rresp(2'd0), .mmio_rlast(1'b0),
    .mmio_awready(1'b0), .mmio_wready(1'b0), .mmio_bvalid(1'b0), .mmio_bid(4'd0), .mmio_bresp(2'd0),
    .mmio_arvalid(unused_mmio_arvalid), .mmio_rready(unused_mmio_rready),
    .mmio_arid(unused_mmio_arid), .mmio_araddr(unused_mmio_araddr), .mmio_arlen(unused_mmio_arlen),
    .mmio_arsize(unused_mmio_arsize), .mmio_arburst(unused_mmio_arburst), .mmio_arlock(unused_mmio_arlock),
    .mmio_arcache(unused_mmio_arcache), .mmio_arprot(unused_mmio_arprot), .mmio_arqos(unused_mmio_arqos),
    .mmio_arregion(unused_mmio_arregion),
    .mmio_awvalid(unused_mmio_awvalid), .mmio_wvalid(unused_mmio_wvalid), .mmio_wlast(unused_mmio_wlast),
    .mmio_bready(unused_mmio_bready), .mmio_awid(unused_mmio_awid), .mmio_awaddr(unused_mmio_awaddr),
    .mmio_awlen(unused_mmio_awlen), .mmio_awsize(unused_mmio_awsize), .mmio_awburst(unused_mmio_awburst),
    .mmio_awlock(unused_mmio_awlock), .mmio_awcache(unused_mmio_awcache), .mmio_awprot(unused_mmio_awprot),
    .mmio_awqos(unused_mmio_awqos), .mmio_awregion(unused_mmio_awregion),
    .mmio_wdata(unused_mmio_wdata), .mmio_wstrb(unused_mmio_wstrb),
    .*
  );
endmodule
`default_nettype wire
