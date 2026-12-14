// Ref: rv_simu_mmu_v2.cpp  SimCpu::cycle + bridge_*_axi_* (MemSubsystem + AXI interconnect + LLC); MemSubsystem.cpp
`default_nettype none

// Memory subsystem top: the whole 16x-clocked memory domain behind the core's memory-side ports.
//   mem_route (LSU/ICache-probe/PTW -> DCache routing) -> dcache -> axi_subsys (interconnect + LLC) -> DDR slave port,
//   ptw_walk (page-table walker for the two TLBs), peripheral_axi (uncached / MMIO accesses) and the CPU-side view
//   registers of the non-DCache AXI masters (axi_cpu_port_adapter).
// `clk` is the fast tick clock (16 ticks per CPU cycle); `phase0` is tick 0 of a CPU cycle.
// CPU-domain registers update on `phase0`; the core is clocked once per cycle at the end of tick 0.
// Port names are the core_top names with the direction flipped, so soc_top can connect the two with `.*`.
module mem_top import ttg_cfg_pkg::*; import memcpu_pkg::*; import tlb_mmu_pkg::*;
  import ttg_sram_pkg::SRAM_SWEEP_AW;
#(
  parameter bit EXT_MMIO_EN  = 1'b0,
  parameter bit L3_ASYNC_EN  = 1'b0,
  parameter int L3_CDC_DEPTH = 8
) (
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  // L3 async clock/reset integration contract (L3_ASYNC_EN=1):
  //   rst_n (clk_core domain) and rst_uncore_n (raw async reset into l3_subsys clk_uncore domain)
  //   MUST be driven from a single joint functional reset source (e.g. por_rst_n & rst_uncore_n &
  //   ~sw_rst_req in chip_top) so both sides of u_l2_l3_cdc always enter reset together and never
  //   perform a unilateral hot-reset of only one clock domain.
  input  logic clk_uncore,
  input  logic rst_uncore_n,
  input  logic dft_test_mode,
  output logic l3_rst_n_o,
  output logic l3_init_done,
  output logic phase0,
  // ---- core -> memory: ICache AXI read master / DCache probe / TLB walk clients / LSU ports / peripheral ----
  input  logic mem_req_valid,
  input  logic [31:0] mem_req_addr,
  input  logic [7:0] mem_req_total_size,
  input  logic mem_req_bypass,
  input  logic [3:0] mem_req_id,
  input  logic mem_resp_ready,
  input  logic dc_req_valid,
  input  logic [31:0] dc_req_addr,
  input  logic itlb_walk_req_valid,
  input  logic [VPN_W-1:0] itlb_walk_req_vpn,
  input  logic [21:0] itlb_walk_req_root_ppn,
  input  logic itlb_walk_resp_consumed,
  input  logic itlb_walk_flush,
  input  logic dtlb_walk_flush,
  input  logic [21:0] dtlb_walk_req_root_ppn,
  input  logic dtlb_walk_req_valid,
  input  logic [VPN_W-1:0] dtlb_walk_req_vpn,
  input  logic dtlb_walk_resp_consumed,
  input  logic rob_bcast_fence,
  input  logic [31:0] lsu2dcache_load_ports_addr [LSU_LDU_COUNT],
  input  logic [30:0] lsu2dcache_load_ports_req_id [LSU_LDU_COUNT],
  input  logic lsu2dcache_load_ports_replay [LSU_LDU_COUNT],
  input  logic [31:0] lsu2dcache_load_ports_pc [LSU_LDU_COUNT],
  input  logic [38:0] lsu2dcache_load_ports_va [LSU_LDU_COUNT],
  output logic [LSU_LDU_COUNT-1:0] pf_xq_v,
  output logic [38:0] pf_xq_va [LSU_LDU_COUNT],
  output logic [LSU_LDU_COUNT-1:0] pf_xq_llc,
  input  logic [2:0] pf_xq_pop,
  input  logic [LSU_LDU_COUNT-1:0] pf_xans_v,
  input  logic [25:0] pf_xans_line [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] pf_xans_llc,
  input  logic [1:0] pf_xans_vcolor [LSU_LDU_COUNT],
  input  logic lsu2dcache_load_ports_valid [LSU_LDU_COUNT],
  input  logic lsu2dcache_load_ports_tlb_ok [LSU_LDU_COUNT],
  input  logic [31:0] lsu2dcache_store_ports_addr [LSU_STA_COUNT],
  input  logic [1:0] lsu2dcache_store_ports_vcolor [LSU_STA_COUNT],
  input  logic [XLEN_BITS-1:0] lsu2dcache_store_ports_data [LSU_STA_COUNT],
  input  logic [5:0] lsu2dcache_store_ports_req_id [LSU_STA_COUNT],
  input  logic [DST_STRB_W-1:0] lsu2dcache_store_ports_strb [LSU_STA_COUNT],
  input  logic [DST_L2_W-1:0] lsu2dcache_store_ports_l2 [LSU_STA_COUNT],
  input  logic lsu2dcache_store_ports_valid [LSU_STA_COUNT],
  input  logic peripheral_req_is_mmio,
  input  logic [31:0] peripheral_req_mmio_addr,
  input  logic [2:0] peripheral_req_mmio_func3,
  input  logic [XLEN_BITS-1:0] peripheral_req_mmio_wdata,
  input  logic peripheral_req_wen,
  // ---- memory -> core ----
  output logic mem_req_ready,
  output logic mem_req_accepted,
  output logic [3:0] mem_req_accepted_id,
  output logic mem_resp_valid,
  output logic [3:0] mem_resp_id,
  output logic [31:0] mem_resp_data [ICACHE_WORD_NUM],
  output logic dc_resp_valid,
  output logic dc_resp_retry,
  output logic dc_resp_miss,
  output logic dc_resp_l2_stale,
  output logic [31:0] dc_resp_data,
  output logic itlb_walk_req_ready,
  output logic itlb_walk_resp_valid,
  output logic itlb_walk_resp_fault,
  output logic [VPN_W-1:0] itlb_walk_resp_vpn,
  output logic [PPN_W-1:0] itlb_walk_resp_leaf_ppn,
  output logic [PERM_W-1:0] itlb_walk_resp_leaf_perm,
  output logic [LVL_W-1:0] itlb_walk_resp_leaf_level,
  output logic dtlb_walk_req_ready,
  output logic dtlb_walk_resp_valid,
  output logic dtlb_walk_resp_fault,
  output logic [VPN_W-1:0] dtlb_walk_resp_vpn,
  output logic [PPN_W-1:0] dtlb_walk_resp_leaf_ppn,
  output logic [PERM_W-1:0] dtlb_walk_resp_leaf_perm,
  output logic [LVL_W-1:0] dtlb_walk_resp_leaf_level,
  output logic [XLEN_BITS-1:0] dcache2lsu_load_resps_data [LSU_LDU_COUNT],
  output logic [1:0] dcache2lsu_load_resps_replay [LSU_LDU_COUNT],
  output logic [31:0] dcache2lsu_load_resps_req_id [LSU_LDU_COUNT],
  output logic dcache2lsu_load_resps_valid [LSU_LDU_COUNT],
  output logic dcache2lsu_load_retry_busy [LSU_LDU_COUNT], dcache2lsu_store_retry_busy [LSU_STA_COUNT],
  output logic dcache2lsu_mshr_fill,
  output logic [25:0] dcache2lsu_mshr_fill_line,
  output logic [1:0] dcache2lsu_store_resps_replay [LSU_STA_COUNT],
  output logic [31:0] dcache2lsu_store_resps_req_id [LSU_STA_COUNT],
  output logic dcache2lsu_store_resps_valid [LSU_STA_COUNT],
  output logic peripheral_resp_is_mmio,
  output logic [XLEN_BITS-1:0] peripheral_resp_mmio_rdata,
  output logic peripheral_resp_ready,
  // ---- peripheral environment (testbench side: PeripheralModel) ----
  input  logic env_modeled,
  input  logic [XLEN_BITS-1:0] env_rdata,
  output logic env_rd_en,
  output logic [31:0] env_rd_addr,
  output logic [2:0] env_rd_func3,
  // ---- DDR slave port (testbench side: SimDDR) ----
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
  output logic d_wlast,
  // ---- optional external full 64-bit AXI4 MMIO master (active when EXT_MMIO_EN = 1) ----
  input  logic mmio_arready, mmio_rvalid, mmio_rlast, mmio_awready, mmio_wready, mmio_bvalid,
  input  logic [3:0]  mmio_rid, mmio_bid,
  input  logic [63:0] mmio_rdata,
  input  logic [1:0]  mmio_rresp, mmio_bresp,
  output logic mmio_arvalid, mmio_rready, mmio_awvalid, mmio_wvalid, mmio_wlast, mmio_bready,
  output logic mmio_arlock, mmio_awlock,
  output logic [3:0]  mmio_arid, mmio_awid, mmio_arcache, mmio_awcache, mmio_arqos, mmio_awqos,
  output logic [3:0]  mmio_arregion, mmio_awregion,
  output logic [31:0] mmio_araddr, mmio_awaddr,
  output logic [7:0]  mmio_arlen, mmio_awlen, mmio_wstrb,
  output logic [2:0]  mmio_arsize, mmio_awsize, mmio_arprot, mmio_awprot,
  output logic [1:0]  mmio_arburst, mmio_awburst,
  output logic [63:0] mmio_wdata
);
  localparam int NLD_ = LSU_LDU_COUNT;
  localparam int NST_ = LSU_STA_COUNT;
  // ---- tick phase: 0 = the CPU tick, TICKS-1 = the last one of the cycle ----
  // TICKS = AXI_SUBSYSTEM_FREQ_DIV (trace-model config.h): 1 = the memory domain runs at the CPU clock (phase0 and
  // phase_last are both always true), 16 = the original divided arrangement.
  localparam int TICKS = AXI_SUBSYSTEM_FREQ_DIV;
  // TICKS == 1: phase0/phase_last are constant 1'b1; keep phase_q in sim only (probed by core_tb.cpp).
  logic phase_last;
`ifndef SYNTHESIS
  /* verilator lint_off UNUSEDSIGNAL */
  logic [3:0] phase_q;
  /* verilator lint_on UNUSEDSIGNAL */
  always_ff @(posedge clk) begin
    if (!rst_n)                       phase_q <= 4'd0;
    else if (phase_q == 4'(TICKS - 1)) phase_q <= 4'd0;
    else                              phase_q <= phase_q + 4'd1;
  end
`else
  if (TICKS != 1) begin : g_ph_reg
    logic [3:0] phase_q;
    always_ff @(posedge clk) begin
      if (!rst_n)                       phase_q <= 4'd0;
      else if (phase_q == 4'(TICKS - 1)) phase_q <= 4'd0;
      else                              phase_q <= phase_q + 4'd1;
    end
  end
`endif
  if (TICKS == 1) begin : g_ph_const
    assign phase0     = 1'b1;
    assign phase_last = 1'b1;
  end else begin : g_ph_cnt
`ifndef SYNTHESIS
    assign phase0     = (phase_q == 4'd0);
    assign phase_last = (phase_q == 4'(TICKS - 1));
`else
    assign phase0     = (g_ph_reg.phase_q == 4'd0);
    assign phase_last = (g_ph_reg.phase_q == 4'(TICKS - 1));
`endif
  end

  // ======================= mem_route =======================
  logic        rt_icache_resp_valid, rt_icache_resp_retry, rt_icache_resp_miss, rt_icache_resp_l2_stale;
  logic [31:0] rt_icache_resp_data;
  logic        rt_ptw_event_valid, rt_ptw_wakeup_walk, rt_ptw_grant_valid;
  logic [XLEN_BITS-1:0] rt_ptw_event_data;
  logic [PT_ID_W-1:0] rt_ptw_event_req_id, rt_ptw_grant_req_id;
  logic        rt_dc_ld_valid [NLD_], rt_dc_ld_tlb_ok [NLD_];
  logic [31:0] rt_dc_ld_addr [NLD_], rt_dc_ld_id [NLD_];
  logic        rt_dc_ld_replay [NLD_]; logic [31:0] rt_dc_ld_pc [NLD_]; logic [38:0] rt_dc_ld_va [NLD_];
  logic        rt_dc_st_valid [NST_];
  logic [31:0] rt_dc_st_addr [NST_];
  logic [1:0]  rt_dc_st_vcolor [NST_];
  logic [XLEN_BITS-1:0] rt_dc_st_data [NST_];
  logic [ST_STRB_W-1:0] rt_dc_st_strb [NST_];
  logic [DST_L2_W-1:0] rt_dc_st_l2 [NST_];  logic [ST_ID_W-1:0] rt_dc_st_id [NST_];
  logic        rt_dc_icache_probe;

  // dcache -> route
  logic        dc_ld_resp_valid [NLD_], dc_ld_resp_retry [NLD_], dc_ld_resp_bconf [NLD_];
  logic [XLEN_BITS-1:0] dc_ld_resp_data [NLD_];
  logic [31:0] dc_ld_resp_id [NLD_];
  logic [1:0]  dc_ld_resp_replay [NLD_];
  logic        dc_st_resp_valid [NST_];
  logic [1:0]  dc_st_resp_replay [NST_];
  logic [31:0] dc_st_resp_id [NST_];
  logic        dc_mshr_fill;
  logic [31:0] dc_mshr_fill_addr;
  logic        dc_dirty_evict_valid;
  logic [FILL_LINE_W-1:0] dc_dirty_evict_line;
  logic [DCACHE_WB_ENTRIES-1:0] dc_wb_valid_mask;
  logic [FILL_LINE_W-1:0] dc_wb_line_addr [DCACHE_WB_ENTRIES];

  // ptw_walk -> route, route <-> axi (MASTER_PTW_R)
  logic        pw_issue_walk_read;
  logic [31:0] pw_walk_read_addr;
  logic        ptw_axi_req_valid, ptw_axi_resp_ready, ptw_axi_req_accepted, ptw_axi_resp_valid;
  logic [31:0] ptw_axi_req_addr;
  logic [3:0]  ptw_axi_req_id;
  logic [511:0] ptw_axi_resp_data;

  mem_route u_route (
    .clk, .rst_n, .cpu_en(phase0),
    .dcache_resp_load_valid(dc_ld_resp_valid), .dcache_resp_load_req_id(dc_ld_resp_id),
    .dcache_resp_load_data(dc_ld_resp_data), .dcache_resp_load_replay(dc_ld_resp_replay),
    .dcache_resp_load3_retry(dc_ld_resp_retry[NLD_-1]),
    .dcache_resp_load3_bconf(dc_ld_resp_bconf[NLD_-1]),
    .dcache_dirty_evict_valid(dc_dirty_evict_valid),
    .dcache_dirty_evict_line(dc_dirty_evict_line),
    .dcache_wb_valid_mask(dc_wb_valid_mask),
    .dcache_wb_line_addr(dc_wb_line_addr),
    .dcache_resp_store_valid(dc_st_resp_valid), .dcache_resp_store_req_id(dc_st_resp_id),
    .dcache_resp_store_replay(dc_st_resp_replay),
    .dcache_resp_mshr_fill(dc_mshr_fill), .dcache_resp_mshr_fill_line(dc_mshr_fill_addr[31:6]),
    .lsu_req_load_valid(lsu2dcache_load_ports_valid),
    .lsu_req_load_tlb_ok(lsu2dcache_load_ports_tlb_ok),
    .lsu_req_load_addr(lsu2dcache_load_ports_addr),
    .lsu_req_load_req_id(lsu2dcache_load_ports_req_id), .lsu_req_load_replay(lsu2dcache_load_ports_replay),
    .lsu_req_load_pc(lsu2dcache_load_ports_pc), .lsu_req_load_va(lsu2dcache_load_ports_va),
    .lsu_req_store_valid(lsu2dcache_store_ports_valid), .lsu_req_store_addr(lsu2dcache_store_ports_addr),
    .lsu_req_store_vcolor(lsu2dcache_store_ports_vcolor),
    .lsu_req_store_data(lsu2dcache_store_ports_data), .lsu_req_store_strb(lsu2dcache_store_ports_strb),
    .lsu_req_store_l2(lsu2dcache_store_ports_l2), .lsu_req_store_req_id(lsu2dcache_store_ports_req_id),
    .icache_req_valid(dc_req_valid), .icache_req_addr(dc_req_addr),
    .ptw_walk_req_valid(pw_issue_walk_read), .ptw_walk_req_addr(pw_walk_read_addr),
    .ptw_axi_req_accepted, .ptw_axi_resp_valid, .ptw_axi_resp_data,
    .ptw_axi_req_valid, .ptw_axi_req_addr, .ptw_axi_req_id, .ptw_axi_resp_ready,
    .lsu_resp_load_valid(dcache2lsu_load_resps_valid), .lsu_resp_load_req_id(dcache2lsu_load_resps_req_id),
    .lsu_resp_load_data(dcache2lsu_load_resps_data), .lsu_resp_load_replay(dcache2lsu_load_resps_replay),
    .lsu_resp_store_valid(dcache2lsu_store_resps_valid), .lsu_resp_store_req_id(dcache2lsu_store_resps_req_id),
    .lsu_resp_store_replay(dcache2lsu_store_resps_replay),
    .lsu_resp_mshr_fill(dcache2lsu_mshr_fill), .lsu_resp_mshr_fill_line(dcache2lsu_mshr_fill_line),
    .icache_resp_valid(rt_icache_resp_valid), .icache_resp_retry(rt_icache_resp_retry),
    .icache_resp_miss(rt_icache_resp_miss), .icache_resp_l2_stale(rt_icache_resp_l2_stale),
    .icache_resp_data(rt_icache_resp_data),
    .ptw_event_valid(rt_ptw_event_valid), .ptw_event_data(rt_ptw_event_data), .ptw_event_req_id(rt_ptw_event_req_id),
    .ptw_wakeup_walk(rt_ptw_wakeup_walk),
    .dcache_req_load_valid(rt_dc_ld_valid), .dcache_req_load_tlb_ok(rt_dc_ld_tlb_ok),
    .dcache_req_load_addr(rt_dc_ld_addr), .dcache_req_load_req_id(rt_dc_ld_id),
    .dcache_req_load_replay(rt_dc_ld_replay), .dcache_req_load_pc(rt_dc_ld_pc), .dcache_req_load_va(rt_dc_ld_va),
    .dcache_req_store_valid(rt_dc_st_valid), .dcache_req_store_addr(rt_dc_st_addr),
    .dcache_req_store_vcolor(rt_dc_st_vcolor),
    .dcache_req_store_data(rt_dc_st_data), .dcache_req_store_strb(rt_dc_st_strb),
    .dcache_req_store_l2(rt_dc_st_l2), .dcache_req_store_req_id(rt_dc_st_id),
    .dcache_req_icache_probe(rt_dc_icache_probe),
    .ptw_grant_valid(rt_ptw_grant_valid), .ptw_grant_req_id(rt_ptw_grant_req_id)
  );

  // The ICache runs (front_comb_before_back) before MemSubsystem::comb_outputs in a CPU cycle, so it reads the probe
  // response the
  // route block produced in the PREVIOUS cycle: one register stage on the route's icache response.
  logic        dc_resp_valid_q, dc_resp_retry_q, dc_resp_miss_q, dc_resp_l2_stale_q;
  logic [31:0] dc_resp_data_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      dc_resp_valid_q <= 1'b0; dc_resp_retry_q <= 1'b0; dc_resp_miss_q <= 1'b0;
      dc_resp_l2_stale_q <= 1'b0; dc_resp_data_q <= 32'd0;
    end else if (phase0) begin
      dc_resp_valid_q <= rt_icache_resp_valid; dc_resp_retry_q <= rt_icache_resp_retry;
      dc_resp_miss_q <= rt_icache_resp_miss; dc_resp_l2_stale_q <= rt_icache_resp_l2_stale;
      dc_resp_data_q <= rt_icache_resp_data;
    end
  end
  assign dc_resp_valid    = dc_resp_valid_q;
  assign dc_resp_retry    = dc_resp_retry_q;
  assign dc_resp_miss     = dc_resp_miss_q;
  assign dc_resp_l2_stale = dc_resp_l2_stale_q;
  assign dc_resp_data     = dc_resp_data_q;

  // ======================= ptw_walk =======================
  // client 0 = DTLB, 1 = ITLB
  logic [PT_NCLIENT-1:0] pw_c_req_valid;
  logic [PT_VPN_W-1:0]  pw_c_req_vpn [PT_NCLIENT];
  logic [PT_PPN_IN_W-1:0] pw_c_req_root [PT_NCLIENT];
  logic                 pw_c_consumed [PT_NCLIENT], pw_c_flush [PT_NCLIENT];
  logic                 pw_c_req_ready [PT_NCLIENT], pw_c_resp_valid [PT_NCLIENT], pw_c_resp_fault [PT_NCLIENT];
  logic [PT_VPN_W-1:0]  pw_c_resp_vpn [PT_NCLIENT];
  logic [PT_PPN_W-1:0]  pw_c_resp_ppn [PT_NCLIENT];
  logic [PT_PERM_W-1:0] pw_c_resp_perm [PT_NCLIENT];
  logic [PT_LVL_W-1:0]  pw_c_resp_level [PT_NCLIENT];

  assign pw_c_req_valid[0] = dtlb_walk_req_valid; assign pw_c_req_vpn[0] = dtlb_walk_req_vpn;
  assign pw_c_req_root[0]  = dtlb_walk_req_root_ppn; assign pw_c_consumed[0] = dtlb_walk_resp_consumed;
  assign pw_c_flush[0]     = dtlb_walk_flush;
  assign pw_c_req_valid[1] = itlb_walk_req_valid; assign pw_c_req_vpn[1] = itlb_walk_req_vpn;
  assign pw_c_req_root[1]  = itlb_walk_req_root_ppn; assign pw_c_consumed[1] = itlb_walk_resp_consumed;
  assign pw_c_flush[1]     = itlb_walk_flush;

  ptw_walk u_ptw (
    .clk, .rst_n, .rst_sw_addr, .cpu_en(phase0),
    .client_req_valid(pw_c_req_valid), .client_req_vpn(pw_c_req_vpn), .client_req_root_ppn(pw_c_req_root),
    .client_resp_consumed(pw_c_consumed), .client_flush(pw_c_flush),
    .sfence_flush(rob_bcast_fence),
    .grant_valid(rt_ptw_grant_valid), .grant_req_id(rt_ptw_grant_req_id),
    .event_valid(rt_ptw_event_valid), .event_data(rt_ptw_event_data), .event_req_id(rt_ptw_event_req_id),
    .wakeup_walk(rt_ptw_wakeup_walk),
    .client_req_ready(pw_c_req_ready), .client_resp_valid(pw_c_resp_valid), .client_resp_fault(pw_c_resp_fault),
    .client_resp_vpn(pw_c_resp_vpn), .client_resp_leaf_ppn(pw_c_resp_ppn), .client_resp_leaf_perm(pw_c_resp_perm),
    .client_resp_leaf_level(pw_c_resp_level),
    .issue_walk_read(pw_issue_walk_read), .walk_read_addr(pw_walk_read_addr)
  );

  assign dtlb_walk_req_ready = pw_c_req_ready[0]; assign dtlb_walk_resp_valid = pw_c_resp_valid[0];
  assign dtlb_walk_resp_fault = pw_c_resp_fault[0]; assign dtlb_walk_resp_vpn = pw_c_resp_vpn[0];
  assign dtlb_walk_resp_leaf_ppn = pw_c_resp_ppn[0]; assign dtlb_walk_resp_leaf_perm = pw_c_resp_perm[0];
  assign dtlb_walk_resp_leaf_level = pw_c_resp_level[0];
  assign itlb_walk_req_ready = pw_c_req_ready[1]; assign itlb_walk_resp_valid = pw_c_resp_valid[1];
  assign itlb_walk_resp_fault = pw_c_resp_fault[1]; assign itlb_walk_resp_vpn = pw_c_resp_vpn[1];
  assign itlb_walk_resp_leaf_ppn = pw_c_resp_ppn[1]; assign itlb_walk_resp_leaf_perm = pw_c_resp_perm[1];
  assign itlb_walk_resp_leaf_level = pw_c_resp_level[1];

  // ======================= dcache =======================
  logic        mshr_req_valid, mshr_resp_ready, wb_req_valid;
  logic [31:0] mshr_req_addr, wb_req_addr;
  logic [dcache_pkg::MSHR_IDW-1:0] mshr_req_id;
  logic [11:0] mshr_req_pc_hash;
  logic [31:0] wb_req_data [DCACHE_WORD_NUM];
  logic [31:0] mshr_resp_data [DCACHE_WORD_NUM];



  // LSU requests reach the DCache domain in tick 0 only; ticks 1..15 present an empty request (dcache_fast_comb(false))
  logic dc_ld_valid_in [NLD_], dc_st_valid_in [NST_];
  for (genvar l = 0; l < NLD_; l++) begin : g_ldgate
    assign dc_ld_valid_in[l] = rt_dc_ld_valid[l] & phase0;
  end
  for (genvar s = 0; s < NST_; s++) begin : g_stgate
    assign dc_st_valid_in[s] = rt_dc_st_valid[s] & phase0;
  end
  logic [2:0] dc_icache_req;
  assign dc_icache_req = (phase0 && rt_dc_icache_probe) ? 3'(NLD_ - 1) : 3'(NLD_);

  logic [dcache_pkg::SBW-1:0] rt_dc_st_strb4 [NST_];  dcache_pkg::st2_t rt_dc_st_l2c [NST_];
  logic [31:0] rt_dc_st_id32 [NST_];
  for (genvar s = 0; s < NST_; s++) begin : g_stconv
    assign rt_dc_st_strb4[s] = rt_dc_st_strb[s][dcache_pkg::SBW-1:0];
    assign rt_dc_st_l2c[s]   = dcache_pkg::st2_t'(rt_dc_st_l2[s]);
    assign rt_dc_st_id32[s]  = 32'(rt_dc_st_id[s]);
  end

  // AXI-side handshake wires (declared before their first use by u_dcache)
  logic        ax_mshr_acc, ax_mshr_rv, ax_wb_acc, ax_wb_rv;
  logic [3:0]  ax_mshr_acc_id, ax_mshr_rid;
  logic        ax_pa_rd_acc, ax_pa_rd_rv, ax_pa_wr_acc, ax_pa_wr_rv;
  logic [31:0] ax_pa_rd_data;

  dcache u_dcache (
    .clk, .rst_n, .rst_sw_addr, .cpu_phase0(phase0),
    .ld_req_valid(dc_ld_valid_in), .ld_req_tlb_ok(rt_dc_ld_tlb_ok), .ld_req_addr(rt_dc_ld_addr),
    .ld_req_id(rt_dc_ld_id), .ld_req_replay(rt_dc_ld_replay), .ld_req_pc(rt_dc_ld_pc), .ld_req_va(rt_dc_ld_va),
    .pf_xq_v, .pf_xq_va, .pf_xq_llc, .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor,
    .st_req_valid(dc_st_valid_in), .st_req_addr(rt_dc_st_addr), .st_req_vcolor(rt_dc_st_vcolor),
    .st_req_data(rt_dc_st_data), .st_req_strb(rt_dc_st_strb4), .st_req_l2(rt_dc_st_l2c), .st_req_id(rt_dc_st_id32),
    .icache_req(dc_icache_req),
    .mshr_req_accepted(ax_mshr_acc), .mshr_req_accepted_id({4'b0, ax_mshr_acc_id}),
    .mshr_resp_valid(ax_mshr_rv), .mshr_resp_id({4'b0, ax_mshr_rid}),
    .mshr_resp_data(mshr_resp_data),
    .wb_req_accepted(ax_wb_acc), .wb_resp_valid(ax_wb_rv),
    .ld_resp_valid(dc_ld_resp_valid), .ld_resp_data(dc_ld_resp_data), .ld_resp_id(dc_ld_resp_id),
    .ld_resp_retry(dc_ld_resp_retry), .ld_resp_bconf(dc_ld_resp_bconf), .ld_resp_replay(dc_ld_resp_replay),
    .ld_retry_busy(dcache2lsu_load_retry_busy), .st_retry_busy(dcache2lsu_store_retry_busy),
    .st_resp_valid(dc_st_resp_valid), .st_resp_replay(dc_st_resp_replay), .st_resp_id(dc_st_resp_id),
    .mshr_fill(dc_mshr_fill), .mshr_fill_addr(dc_mshr_fill_addr),
    .dirty_evict_valid(dc_dirty_evict_valid), .dirty_evict_line(dc_dirty_evict_line),
    .wb_valid_mask(dc_wb_valid_mask), .wb_line_addr(dc_wb_line_addr),
    .mshr_req_valid(mshr_req_valid), .mshr_req_addr(mshr_req_addr),
    .mshr_req_id(mshr_req_id), .mshr_req_pc_hash(mshr_req_pc_hash),
    .mshr_resp_ready(mshr_resp_ready),
    .wb_req_valid(wb_req_valid), .wb_req_addr(wb_req_addr), .wb_req_data(wb_req_data)
  );

  // ======================= peripheral_axi / external AXI4 MMIO + hold =======================
  logic        pa_rd_valid, pa_rd_resp_ready, pa_wr_valid, pa_wr_resp_ready;
  logic [31:0] pa_rd_addr, pa_wr_addr, pa_wr_wdata;
  logic [PA_SIZE_W-1:0] pa_rd_size, pa_wr_size;
  logic [3:0]  pa_wr_wstrb;

  mem_periph_wrap #(.EXT_MMIO_EN(EXT_MMIO_EN)) u_periph_wrap (
    .clk, .rst_n, .phase0,
    .req_is_mmio(peripheral_req_is_mmio), .req_wen(peripheral_req_wen),
    .req_addr(peripheral_req_mmio_addr), .req_wdata(peripheral_req_mmio_wdata),
    .req_func3(peripheral_req_mmio_func3),
    .env_modeled, .env_rdata,
    .ax_pa_rd_acc, .ax_pa_rd_rv, .ax_pa_rd_data, .ax_pa_wr_acc, .ax_pa_wr_rv,
    .pa_rd_valid, .pa_rd_addr, .pa_rd_size, .pa_rd_resp_ready,
    .pa_wr_valid, .pa_wr_addr, .pa_wr_size, .pa_wr_wstrb, .pa_wr_wdata, .pa_wr_resp_ready,
    .env_rd_en, .env_rd_addr, .env_rd_func3,
    .peripheral_resp_ready, .peripheral_resp_is_mmio, .peripheral_resp_mmio_rdata,
    .mmio_arvalid, .mmio_arready, .mmio_arid, .mmio_araddr, .mmio_arlen, .mmio_arsize, .mmio_arburst,
    .mmio_arlock, .mmio_arcache, .mmio_arprot, .mmio_arqos, .mmio_arregion,
    .mmio_rvalid, .mmio_rready, .mmio_rid, .mmio_rdata, .mmio_rresp, .mmio_rlast,
    .mmio_awvalid, .mmio_awready, .mmio_awid, .mmio_awaddr, .mmio_awlen, .mmio_awsize, .mmio_awburst,
    .mmio_awlock, .mmio_awcache, .mmio_awprot, .mmio_awqos, .mmio_awregion,
    .mmio_wvalid, .mmio_wready, .mmio_wdata, .mmio_wstrb, .mmio_wlast,
    .mmio_bvalid, .mmio_bready, .mmio_bid, .mmio_bresp
  );
  // ======================= CoreTile L2 <-> CDC Bridge <-> L3 Subsystem =======================
  // Clean physical partition: CoreTile (clk_core) and L3Subsys (clk_uncore when L3_ASYNC_EN=1)
  // communicate exclusively across a single 256-bit AXI4 boundary via axi4_async_bridge.
  logic         l2_arvalid, l2_arready, l2_rvalid, l2_rready, l2_rlast;
  logic [5:0]   l2_arid, l2_rid;
  logic [31:0]  l2_araddr;
  logic [7:0]   l2_arlen;
  logic [255:0] l2_rdata;
  logic         l2_awvalid, l2_awready, l2_wvalid, l2_wready, l2_wlast;
  logic [5:0]   l2_awid, l2_bid;
  logic [31:0]  l2_awaddr;
  logic [7:0]   l2_awlen;
  logic [255:0] l2_wdata;
  logic [31:0]  l2_wstrb;
  logic         l2_bvalid, l2_bready;
  logic [1:0]   l2_bresp;

  logic         l3_up_arvalid, l3_up_arready, l3_up_rvalid, l3_up_rready, l3_up_rlast;
  logic [5:0]   l3_up_arid, l3_up_rid;
  logic [31:0]  l3_up_araddr;
  logic [7:0]   l3_up_arlen;
  logic [255:0] l3_up_rdata;
  logic         l3_up_awvalid, l3_up_awready, l3_up_wvalid, l3_up_wready, l3_up_wlast;
  logic [5:0]   l3_up_awid, l3_up_bid;
  logic [31:0]  l3_up_awaddr;
  logic [7:0]   l3_up_awlen;
  logic [255:0] l3_up_wdata;
  logic [31:0]  l3_up_wstrb;
  logic         l3_up_bvalid, l3_up_bready;
  logic [1:0]   l3_up_bresp;

  logic l3_clk, l3_rst_in_n, l3_rst_n_int;
  if (L3_ASYNC_EN) begin : g_l3_clk_async
    assign l3_clk      = clk_uncore;
    assign l3_rst_in_n = rst_uncore_n;
  end else begin : g_l3_clk_sync
    assign l3_clk      = clk;
    assign l3_rst_in_n = rst_n;
    logic unused_uncore_crg;
    assign unused_uncore_crg = &{1'b0, clk_uncore, rst_uncore_n};
  end
  assign l3_rst_n_o = l3_rst_n_int;

  core_tile_mem u_core_tile_mem (
    .clk, .rst_n, .rst_sw_addr, .phase0, .phase_last,
    .mem_req_valid, .mem_req_addr, .mem_req_total_size, .mem_req_bypass, .mem_req_id, .mem_resp_ready,
    .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id, .mem_resp_data,
    .mshr_req_valid, .mshr_req_addr, .mshr_req_id(4'(mshr_req_id)), .mshr_req_pc_hash, .mshr_resp_ready,
    .wb_req_valid, .wb_req_addr, .wb_req_data,
    .mshr_req_accepted(ax_mshr_acc), .mshr_req_accepted_id(ax_mshr_acc_id), .mshr_resp_valid(ax_mshr_rv),
    .mshr_resp_id(ax_mshr_rid), .mshr_resp_data,
    .wb_req_accepted(ax_wb_acc), .wb_resp_valid(ax_wb_rv),
    .ptw_axi_req_valid, .ptw_axi_req_addr, .ptw_axi_req_id, .ptw_axi_resp_ready,
    .ptw_axi_req_accepted, .ptw_axi_resp_valid, .ptw_axi_resp_data,
    .pa_rd_valid, .pa_rd_addr, .pa_rd_size, .pa_rd_resp_ready, .pa_wr_valid, .pa_wr_addr, .pa_wr_size,
    .pa_wr_wstrb, .pa_wr_wdata, .pa_wr_resp_ready,
    .pa_rd_accepted(ax_pa_rd_acc), .pa_rd_resp_valid(ax_pa_rd_rv), .pa_rd_resp_data(ax_pa_rd_data),
    .pa_wr_accepted(ax_pa_wr_acc), .pa_wr_resp_valid(ax_pa_wr_rv),
    .l2_arready, .l2_rvalid, .l2_rid, .l2_rdata,
    .l2_awready, .l2_wready, .l2_bvalid, .l2_bid, .l2_bresp,
    .l2_arvalid, .l2_arid, .l2_araddr, .l2_arlen, .l2_rready,
    .l2_awvalid, .l2_awid, .l2_awaddr, .l2_awlen,
    .l2_wvalid, .l2_wdata, .l2_wstrb, .l2_wlast, .l2_bready
  );

  axi4_async_bridge #(
    .BYPASS      (!L3_ASYNC_EN),
    .ID_W        (6),
    .ADDR_W      (32),
    .DATA_W      (256),
    .FIFO_DEPTH  (L3_CDC_DEPTH),
    .SYNC_STAGES (2)
  ) u_l2_l3_cdc (
    .s_clk     (clk),
    .s_rst_n   (rst_n),
    .s_arvalid (l2_arvalid),
    .s_arready (l2_arready),
    .s_arid    (l2_arid),
    .s_araddr  (l2_araddr),
    .s_arlen   (l2_arlen),
    .s_rvalid  (l2_rvalid),
    .s_rready  (l2_rready),
    .s_rid     (l2_rid),
    .s_rdata   (l2_rdata),
    .s_rlast   (l2_rlast),
    .s_awvalid (l2_awvalid),
    .s_awready (l2_awready),
    .s_awid    (l2_awid),
    .s_awaddr  (l2_awaddr),
    .s_awlen   (l2_awlen),
    .s_wvalid  (l2_wvalid),
    .s_wready  (l2_wready),
    .s_wdata   (l2_wdata),
    .s_wstrb   (l2_wstrb),
    .s_wlast   (l2_wlast),
    .s_bvalid  (l2_bvalid),
    .s_bready  (l2_bready),
    .s_bid     (l2_bid),
    .s_bresp   (l2_bresp),
    .m_clk     (l3_clk),
    .m_rst_n   (l3_rst_n_int),
    .m_arvalid (l3_up_arvalid),
    .m_arready (l3_up_arready),
    .m_arid    (l3_up_arid),
    .m_araddr  (l3_up_araddr),
    .m_arlen   (l3_up_arlen),
    .m_rvalid  (l3_up_rvalid),
    .m_rready  (l3_up_rready),
    .m_rid     (l3_up_rid),
    .m_rdata   (l3_up_rdata),
    .m_rlast   (l3_up_rlast),
    .m_awvalid (l3_up_awvalid),
    .m_awready (l3_up_awready),
    .m_awid    (l3_up_awid),
    .m_awaddr  (l3_up_awaddr),
    .m_awlen   (l3_up_awlen),
    .m_wvalid  (l3_up_wvalid),
    .m_wready  (l3_up_wready),
    .m_wdata   (l3_up_wdata),
    .m_wstrb   (l3_up_wstrb),
    .m_wlast   (l3_up_wlast),
    .m_bvalid  (l3_up_bvalid),
    .m_bready  (l3_up_bready),
    .m_bid     (l3_up_bid),
    .m_bresp   (l3_up_bresp)
  );

  l3_subsys #(
    .L3_ASYNC_EN (L3_ASYNC_EN)
  ) u_l3_subsys (
    .clk            (l3_clk),
    .rst_n          (l3_rst_in_n),
    .dft_test_mode  (dft_test_mode),
    .rst_sw_addr    (rst_sw_addr),
    .l3_rst_n_o     (l3_rst_n_int),
    .l3_init_done_o (l3_init_done),
    .up_arvalid     (l3_up_arvalid),
    .up_arid        (l3_up_arid),
    .up_araddr      (l3_up_araddr),
    .up_arlen       (l3_up_arlen),
    .up_rready      (l3_up_rready),
    .up_awvalid     (l3_up_awvalid),
    .up_awid        (l3_up_awid),
    .up_awaddr      (l3_up_awaddr),
    .up_awlen       (l3_up_awlen),
    .up_wvalid      (l3_up_wvalid),
    .up_wdata       (l3_up_wdata),
    .up_wstrb       (l3_up_wstrb),
    .up_wlast       (l3_up_wlast),
    .up_bready      (l3_up_bready),
    .up_arready     (l3_up_arready),
    .up_rvalid      (l3_up_rvalid),
    .up_rid         (l3_up_rid),
    .up_rdata       (l3_up_rdata),
    .up_rlast       (l3_up_rlast),
    .up_awready     (l3_up_awready),
    .up_wready      (l3_up_wready),
    .up_bvalid      (l3_up_bvalid),
    .up_bid         (l3_up_bid),
    .up_bresp       (l3_up_bresp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata, .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_rready, .d_bready, .d_arvalid, .d_arid, .d_araddr, .d_arlen, .d_awvalid, .d_awid, .d_awaddr, .d_awlen,
    .d_wvalid, .d_wdata, .d_wstrb, .d_wlast
  );

  logic unused_fill;
  assign unused_fill = &{1'b0, dc_mshr_fill_addr[5:0], l2_rlast};
endmodule
`default_nettype wire
