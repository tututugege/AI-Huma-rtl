// Ref: docs/modules/core_tile.md  Pure clk_core physical partition (core_top + L1/PTW/route/MMIO + private L2)
`default_nettype none

// Tapeout physical CoreTile partition (pure clk_core domain):
//   - Thin logic wrapper u_core (core_top: u_front + u_back + u_pmu_ev; no hard P&R fence)
//   - u_route (mem_route), dc_resp_*_q, u_ptw (ptw_walk), u_dcache (dcache),
//     u_periph_wrap (mem_periph_wrap), u_l2_subsys (core_tile_mem: u_l2 + u_adapt)
// Exposes only narrow physical interfaces at synthesis: clk/rst_n/rst_sw_addr/dft_scan_en/sram_cfg,
// interrupts, 1x 256-bit AXI4 L2 master (l2_*), and 1x 64-bit AXI4 MMIO master (mmio_*).
// Purely observational retirement/debug outputs (rob_commit_*, etc.) and sim env_* are guarded by `ifndef SYNTHESIS.
module core_tile
  import ttg_cfg_pkg::*;
  import memcpu_pkg::*;
  import tlb_mmu_pkg::*;
  import ttg_sram_pkg::*;
#(
  parameter bit EXT_MMIO_EN = 1'b1
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  logic                     dft_scan_en = 1'b0,
`else
  input  logic                     dft_scan_en,
`endif
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg    = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // ---- Interrupt inputs ----
  input  logic interrupt_inject_software_irq_pending,
  input  logic interrupt_inject_software_irq_pending_valid,
  input  logic interrupt_inject_external_irq_pending,
  input  logic interrupt_inject_external_irq_pending_valid,
  input  logic interrupt_inject_supervisor_external_irq_pending,
  input  logic interrupt_inject_supervisor_external_irq_pending_valid,
  input  logic interrupt_inject_timer_irq_pending,
  input  logic interrupt_inject_timer_irq_pending_valid,
  input  logic [63:0] clint_mtime,
  // ---- 256-bit AXI4 Master port (to u_l2_l3_cdc -> u_l3_subsys) ----
  input  logic         l2_arready,
  input  logic         l2_rvalid,
  input  logic [5:0]   l2_rid,
  input  logic [255:0] l2_rdata,
  input  logic         l2_awready,
  input  logic         l2_wready,
  input  logic         l2_bvalid,
  input  logic [5:0]   l2_bid,
  input  logic [1:0]   l2_bresp,
  output logic               l2_arvalid,
  output logic [5:0]         l2_arid,
  output logic [PA_BITS-1:0] l2_araddr,
  output logic [7:0]         l2_arlen,
  output logic               l2_rready,
  output logic               l2_awvalid,
  output logic [5:0]         l2_awid,
  output logic [PA_BITS-1:0] l2_awaddr,
  output logic [7:0]   l2_awlen,
  output logic         l2_wvalid,
  output logic [255:0] l2_wdata,
  output logic [31:0]  l2_wstrb,
  output logic         l2_wlast,
  output logic         l2_bready,
  // ---- 64-bit Full-AXI4 MMIO Master port (active when EXT_MMIO_EN = 1) ----
  input  logic        mmio_arready,
  input  logic        mmio_rvalid,
  input  logic        mmio_rlast,
  input  logic        mmio_awready,
  input  logic        mmio_wready,
  input  logic        mmio_bvalid,
  input  logic [3:0]  mmio_rid,
  input  logic [3:0]  mmio_bid,
  input  logic [63:0] mmio_rdata,
  input  logic [1:0]  mmio_rresp,
  input  logic [1:0]  mmio_bresp,
  output logic        mmio_arvalid,
  output logic        mmio_rready,
  output logic        mmio_awvalid,
  output logic        mmio_wvalid,
  output logic        mmio_wlast,
  output logic        mmio_bready,
  output logic        mmio_arlock,
  output logic        mmio_awlock,
  output logic [3:0]  mmio_arid,
  output logic [3:0]  mmio_awid,
  output logic [3:0]  mmio_arcache,
  output logic [3:0]  mmio_awcache,
  output logic [3:0]  mmio_arqos,
  output logic [3:0]  mmio_awqos,
  output logic [3:0]  mmio_arregion,
  output logic [3:0]  mmio_awregion,
  output logic [PA_BITS-1:0] mmio_araddr,
  output logic [PA_BITS-1:0] mmio_awaddr,
  output logic [7:0]  mmio_arlen,
  output logic [7:0]  mmio_awlen,
  output logic [7:0]  mmio_wstrb,
  output logic [2:0]  mmio_arsize,
  output logic [2:0]  mmio_awsize,
  output logic [2:0]  mmio_arprot,
  output logic [2:0]  mmio_awprot,
  output logic [1:0]  mmio_arburst,
  output logic [1:0]  mmio_awburst,
  output logic [63:0] mmio_wdata
`ifndef SYNTHESIS
  ,
  // ---- Simulation-only peripheral model interface (used when EXT_MMIO_EN = 0) ----
  input  logic                 env_modeled,
  input  logic [XLEN_BITS-1:0] env_rdata,
  output logic                 env_rd_en,
  output logic [PA_BITS-1:0]   env_rd_addr,
  output logic [2:0]           env_rd_func3,
  // ---- Simulation-only retirement & redirect observation stream (stripped under SYNTHESIS) ----
  output logic [XLEN_BITS-1:0]     ftq_commit_info_resp_pc [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0]     out_commit_entry_uop_diag_val [COMMIT_WIDTH],
  output logic                     out_mispred,
  output logic [XLEN_BITS-1:0]     out_redirect_pc,
  output logic                     rob_bcast_exception,
  output logic                     rob_bcast_fence,
  output logic                     rob_bcast_fence_i,
  output logic                     rob_bcast_flush,
  output logic                     rob_bcast_mret,
  output logic [XLEN_BITS-1:0]     rob_bcast_pc,
  output logic                     rob_bcast_sret,
  output logic [COMMIT_WIDTH-1:0]  rob_commit_uop_br_taken,
  output logic [5:0]               rob_commit_uop_dest_areg [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]  rob_commit_uop_dest_en,
  output logic [COMMIT_WIDTH-1:0]  rob_commit_uop_page_fault_inst,
  output logic [COMMIT_WIDTH-1:0]  rob_commit_uop_page_fault_load,
  output logic [COMMIT_WIDTH-1:0]  rob_commit_uop_page_fault_store,
  output logic [COMMIT_WIDTH-1:0]  rob_commit_uop_rob_flag,
  output logic [ROB_IDX_WIDTH-1:0] rob_commit_uop_rob_idx [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]  rob_commit_uop_stq_flag,
  output logic [5:0]               rob_commit_uop_stq_idx [COMMIT_WIDTH],
  output logic [4:0]               rob_commit_uop_type [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0]  rob_commit_valid
`ifdef RVFI
  ,
  output logic [COMMIT_WIDTH-1:0]                rvfi_valid,
  output logic [COMMIT_WIDTH*64-1:0]             rvfi_order,
  output logic [COMMIT_WIDTH*32-1:0]             rvfi_insn,
  output logic [COMMIT_WIDTH-1:0]                rvfi_trap,
  output logic [COMMIT_WIDTH-1:0]                rvfi_halt,
  output logic [COMMIT_WIDTH-1:0]                rvfi_intr,
  output logic [COMMIT_WIDTH*2-1:0]              rvfi_mode,
  output logic [COMMIT_WIDTH*2-1:0]              rvfi_ixl,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rs1_addr,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rs2_addr,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rs1_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rs2_rdata,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rd_addr,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rd_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_pc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_pc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_addr,
  output logic [COMMIT_WIDTH*(XLEN_BITS/8)-1:0]  rvfi_mem_rmask,
  output logic [COMMIT_WIDTH*(XLEN_BITS/8)-1:0]  rvfi_mem_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_wdata
`endif
`endif
);

  // Compile-time guard: legacy TICKS=16 clock division is retired; core_tile runs strictly at 1:1 clk_core.
  if (AXI_SUBSYSTEM_FREQ_DIV != 1) begin : g_bad_freq_div
    $error("AXI_SUBSYSTEM_FREQ_DIV must be 1");
  end

  localparam int NLD_ = LSU_LDU_COUNT;
  localparam int NST_ = DCACHE_STORE_PORTS;

`ifdef SYNTHESIS
  logic                 rob_bcast_fence;
  logic                 env_modeled;
  logic [XLEN_BITS-1:0] env_rdata;
  logic                 env_rd_en;
  logic [PA_BITS-1:0]   env_rd_addr;
  logic [2:0]           env_rd_func3;
  assign env_modeled = 1'b0;
  assign env_rdata   = '0;
  logic unused_sim_env;
  assign unused_sim_env = &{1'b0, env_rd_en, env_rd_addr, env_rd_func3};
`endif

  // ---- Internal core_top <-> local memory subsystem nets (probed via core_public.vlt in sim) ----
  logic               mem_req_ready, mem_req_accepted, mem_resp_valid, mem_req_valid, mem_req_bypass, mem_resp_ready;
  logic [3:0]         mem_req_accepted_id, mem_resp_id, mem_req_id;
  logic [PA_BITS-1:0] mem_req_addr, dc_req_addr;
  logic [31:0]        mem_resp_data [ICACHE_WORD_NUM], dc_resp_data;
  logic [7:0]         mem_req_total_size;
  logic               dc_resp_valid, dc_resp_retry, dc_resp_miss, dc_resp_l2_stale, dc_req_valid;
  logic               itlb_walk_req_ready, itlb_walk_resp_valid, itlb_walk_resp_fault;
  logic               itlb_walk_req_valid, itlb_walk_resp_consumed, itlb_walk_flush;
  logic [VPN_W-1:0]   itlb_walk_resp_vpn, itlb_walk_req_vpn;
  logic [PPN_W-1:0]   itlb_walk_resp_leaf_ppn;
  logic [PERM_W-1:0]  itlb_walk_resp_leaf_perm;
  logic [LVL_W-1:0]   itlb_walk_resp_leaf_level;
  logic [PPN_BITS-1:0] itlb_walk_req_root_ppn;
  logic               dtlb_walk_req_ready, dtlb_walk_resp_valid, dtlb_walk_resp_fault;
  logic               dtlb_walk_req_valid, dtlb_walk_resp_consumed, dtlb_walk_flush;
  logic [VPN_W-1:0]   dtlb_walk_resp_vpn, dtlb_walk_req_vpn;
  logic [PPN_W-1:0]   dtlb_walk_resp_leaf_ppn;
  logic [PERM_W-1:0]  dtlb_walk_resp_leaf_perm;
  logic [LVL_W-1:0]   dtlb_walk_resp_leaf_level;
  logic [PPN_BITS-1:0] dtlb_walk_req_root_ppn;
  logic [XLEN_BITS-1:0] dcache2lsu_load_resps_data [NLD_];
  logic [1:0]         dcache2lsu_load_resps_replay [NLD_];
  logic [31:0]        dcache2lsu_load_resps_req_id [NLD_];
  logic               dcache2lsu_load_resps_valid [NLD_];
  logic               dcache2lsu_s3_resps_valid [NLD_];
  logic [31:0]        dcache2lsu_s3_resps_req_id [NLD_];
  logic [1:0]         dcache2lsu_s3_resps_replay [NLD_];
  logic               dcache2lsu_s3_resps_verify_fail [NLD_];
  logic               dcache2lsu_s3_resps_utag_misp [NLD_];
  logic               dcache2lsu_s3_resps_wb_fwd [NLD_];
  logic               dcache2lsu_s3_resps_tlb_cancel [NLD_];
  logic               dcache2lsu_wb_fwd_valid [NLD_];
  logic [31:0]        dcache2lsu_wb_fwd_req_id [NLD_];
  logic [XLEN_BITS-1:0] dcache2lsu_wb_fwd_data [NLD_];
  logic               dcache2lsu_load_retry_busy [NLD_];
  logic               dcache2lsu_store_retry_busy [NST_];
  logic               dcache2lsu_mshr_fill;
  logic [PA_LINE_BITS-1:0] dcache2lsu_mshr_fill_line;
  logic [1:0]         dcache2lsu_store_resps_replay [NST_];
  logic [31:0]        dcache2lsu_store_resps_req_id [NST_];
  logic               dcache2lsu_store_resps_valid [NST_];
  logic [PA_BITS-1:0] lsu2dcache_load_ports_addr [NLD_];
  logic [30:0]        lsu2dcache_load_ports_req_id [NLD_];
  logic               lsu2dcache_load_ports_replay [NLD_];
  logic [31:0]        lsu2dcache_load_ports_pc [NLD_];
  logic [38:0]        lsu2dcache_load_ports_va [NLD_];
  logic [DCACHE_UTAG_BITS-1:0] lsu2dcache_load_ports_utag [NLD_];
  logic               lsu2dcache_load_ports_utag_v [NLD_];
  logic               lsu2dcache_load_ports_utag_byp [NLD_];
  logic [NLD_-1:0]    pf_xq_v, pf_xq_llc, pf_xans_v, pf_xans_llc, pf_xans_utag_v;
  logic [1:0]         pf_xans_vcolor [NLD_];
  logic [DCACHE_UTAG_BITS-1:0] pf_xans_utag [NLD_];
  logic [38:0]        pf_xq_va [NLD_];
  logic [2:0]         pf_xq_pop;
  logic [PA_LINE_BITS-1:0] pf_xans_line [NLD_];
  logic               lsu2dcache_load_ports_valid [NLD_];
  logic               lsu2dcache_load_ports_pa_known [NLD_];
  logic [PA_BITS-1:0]    lsu2dcache_store_ports_addr [NST_];
  logic [1:0]            lsu2dcache_store_ports_vcolor [NST_];
  logic [DCACHE_UTAG_BITS-1:0] lsu2dcache_store_ports_utag [NST_];
  logic                  lsu2dcache_store_ports_utag_v [NST_];
  logic [DST_DATA_W-1:0] lsu2dcache_store_ports_data [NST_];
  logic [5:0]            lsu2dcache_store_ports_req_id [NST_];
  logic [DST_STRB_W-1:0] lsu2dcache_store_ports_strb [NST_];
  logic                  lsu2dcache_store_ports_valid [NST_];
  logic                  dtlb2dc_ok [NLD_];
  logic [NLD_-1:0]       dtlb2dc_ok_vec;
  logic [PA_BITS-1:0]    dtlb2dc_pa [NLD_];
  logic [15:0]           dtlb2dc_eff_asid;
  for (genvar d = 0; d < NLD_; d++) begin : g_dtlb2dc_ok
    assign dtlb2dc_ok_vec[d] = dtlb2dc_ok[d];
  end
  logic [2:0]            pmu_dc_ld_hit_q, pmu_dc_ld_miss_q;
  logic               peripheral_req_is_mmio, peripheral_req_wen;
  logic [PA_BITS-1:0] peripheral_req_mmio_addr;
  logic [2:0]  peripheral_req_mmio_func3;
  logic [XLEN_BITS-1:0] peripheral_req_mmio_wdata;
  logic        peripheral_resp_is_mmio, peripheral_resp_ready;
  logic [XLEN_BITS-1:0] peripheral_resp_mmio_rdata;

  // ======================= core_top (thin logic wrapper) =======================
  core_top u_core (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .*
  );

  // ======================= mem_route =======================
  logic        rt_icache_resp_valid, rt_icache_resp_retry, rt_icache_resp_miss, rt_icache_resp_l2_stale;
  logic [31:0] rt_icache_resp_data;
  logic        rt_ptw_event_valid, rt_ptw_wakeup_walk, rt_ptw_grant_valid;
  logic [XLEN_BITS-1:0] rt_ptw_event_data;
  logic [PT_ID_W-1:0] rt_ptw_event_req_id, rt_ptw_grant_req_id;
  logic               rt_dc_ld_valid [NLD_], rt_dc_ld_pa_known [NLD_];
  logic [PA_BITS-1:0] rt_dc_ld_addr [NLD_];
  logic [31:0]        rt_dc_ld_id [NLD_];
  logic               rt_dc_ld_replay [NLD_];
  logic [31:0]        rt_dc_ld_pc [NLD_];
  logic [38:0]        rt_dc_ld_va [NLD_];
  logic [DCACHE_UTAG_BITS-1:0] rt_dc_ld_utag [NLD_];
  logic               rt_dc_ld_utag_v [NLD_], rt_dc_ld_utag_byp [NLD_];
  logic                  rt_dc_st_valid [NST_];
  logic [PA_BITS-1:0]    rt_dc_st_addr [NST_];
  logic [1:0]            rt_dc_st_vcolor [NST_];
  logic [DCACHE_UTAG_BITS-1:0] rt_dc_st_utag [NST_];
  logic                  rt_dc_st_utag_v [NST_];
  logic [ST_DATA_W-1:0]  rt_dc_st_data [NST_];
  logic [ST_STRB_W-1:0]  rt_dc_st_strb [NST_];
  logic [ST_ID_W-1:0]    rt_dc_st_id [NST_];
  logic        rt_dc_icache_probe;

  // dcache -> route
  logic        dc_ld_resp_valid [NLD_], dc_ld_resp_retry [NLD_], dc_ld_resp_bconf [NLD_];
  logic [XLEN_BITS-1:0] dc_ld_resp_data [NLD_];
  logic [31:0] dc_ld_resp_id [NLD_];
  logic [1:0]  dc_ld_resp_replay [NLD_];
  logic        dc_s3_resp_valid [NLD_], dc_s3_resp_verify_fail [NLD_], dc_s3_resp_utag_misp [NLD_];
  logic        dc_s3_resp_wb_fwd [NLD_], dc_s3_resp_tlb_cancel [NLD_];
  logic [31:0] dc_s3_resp_id [NLD_];
  logic [1:0]  dc_s3_resp_replay [NLD_];
  logic        dc_wb_fwd_valid [NLD_];
  logic [31:0] dc_wb_fwd_id [NLD_];
  logic [XLEN_BITS-1:0] dc_wb_fwd_data [NLD_];
  logic        dc_p3_wb_byp;
  logic [XLEN_BITS-1:0] dc_p3_wb_data;
  logic        dc_st_resp_valid [NST_];
  logic [1:0]  dc_st_resp_replay [NST_];
  logic [31:0] dc_st_resp_id [NST_];
  logic               dc_mshr_fill;
  logic [PA_BITS-1:0] dc_mshr_fill_addr;
  logic               dc_dirty_evict_valid;
  logic [FILL_LINE_W-1:0] dc_dirty_evict_line;
  logic [DCACHE_WB_ENTRIES-1:0] dc_wb_valid_mask;
  logic [FILL_LINE_W-1:0] dc_wb_line_addr [DCACHE_WB_ENTRIES];

  // ptw_walk -> route, route <-> L2 (MASTER_PTW_R)
  logic               pw_issue_walk_read;
  logic [PA_BITS-1:0] pw_walk_read_addr;
  logic               ptw_axi_req_valid, ptw_axi_resp_ready, ptw_axi_req_accepted, ptw_axi_resp_valid;
  logic [PA_BITS-1:0] ptw_axi_req_addr;
  logic [3:0]  ptw_axi_req_id;
  logic [511:0] ptw_axi_resp_data;

  mem_route u_route (
    .clk, .rst_n,
    .dcache_resp_load_valid(dc_ld_resp_valid), .dcache_resp_load_req_id(dc_ld_resp_id),
    .dcache_resp_load_data(dc_ld_resp_data), .dcache_resp_load_replay(dc_ld_resp_replay),
    .dcache_resp_s3_valid(dc_s3_resp_valid), .dcache_resp_s3_req_id(dc_s3_resp_id),
    .dcache_resp_s3_replay(dc_s3_resp_replay), .dcache_resp_s3_verify_fail(dc_s3_resp_verify_fail),
    .dcache_resp_s3_utag_misp(dc_s3_resp_utag_misp), .dcache_resp_s3_wb_fwd(dc_s3_resp_wb_fwd),
    .dcache_resp_s3_tlb_cancel(dc_s3_resp_tlb_cancel),
    .dcache_wb_fwd_valid(dc_wb_fwd_valid), .dcache_wb_fwd_id(dc_wb_fwd_id), .dcache_wb_fwd_data(dc_wb_fwd_data),
    .dcache_p3_wb_byp(dc_p3_wb_byp), .dcache_p3_wb_data(dc_p3_wb_data),
    .dcache_resp_load3_retry(dc_ld_resp_retry[NLD_-1]),
    .dcache_resp_load3_bconf(dc_ld_resp_bconf[NLD_-1]),
    .dcache_dirty_evict_valid(dc_dirty_evict_valid),
    .dcache_dirty_evict_line(dc_dirty_evict_line),
    .dcache_wb_valid_mask(dc_wb_valid_mask),
    .dcache_wb_line_addr(dc_wb_line_addr),
    .dcache_resp_store_valid(dc_st_resp_valid), .dcache_resp_store_req_id(dc_st_resp_id),
    .dcache_resp_store_replay(dc_st_resp_replay),
    .dcache_resp_mshr_fill(dc_mshr_fill), .dcache_resp_mshr_fill_line(dc_mshr_fill_addr[PA_BITS-1:6]),
    .lsu_req_load_valid(lsu2dcache_load_ports_valid),
    .lsu_req_load_pa_known(lsu2dcache_load_ports_pa_known),
    .lsu_req_load_addr(lsu2dcache_load_ports_addr),
    .lsu_req_load_req_id(lsu2dcache_load_ports_req_id), .lsu_req_load_replay(lsu2dcache_load_ports_replay),
    .lsu_req_load_pc(lsu2dcache_load_ports_pc), .lsu_req_load_va(lsu2dcache_load_ports_va),
    .lsu_req_load_utag(lsu2dcache_load_ports_utag), .lsu_req_load_utag_v(lsu2dcache_load_ports_utag_v),
    .lsu_req_load_utag_byp(lsu2dcache_load_ports_utag_byp),
    .lsu_req_store_valid(lsu2dcache_store_ports_valid), .lsu_req_store_addr(lsu2dcache_store_ports_addr),
    .lsu_req_store_vcolor(lsu2dcache_store_ports_vcolor),
    .lsu_req_store_utag(lsu2dcache_store_ports_utag), .lsu_req_store_utag_v(lsu2dcache_store_ports_utag_v),
    .lsu_req_store_data(lsu2dcache_store_ports_data), .lsu_req_store_strb(lsu2dcache_store_ports_strb),
    .lsu_req_store_req_id(lsu2dcache_store_ports_req_id),
    .icache_req_valid(dc_req_valid), .icache_req_addr(dc_req_addr),
    .ptw_walk_req_valid(pw_issue_walk_read), .ptw_walk_req_addr(pw_walk_read_addr),
    .ptw_axi_req_accepted, .ptw_axi_resp_valid, .ptw_axi_resp_data,
    .ptw_axi_req_valid, .ptw_axi_req_addr, .ptw_axi_req_id, .ptw_axi_resp_ready,
    .lsu_resp_load_valid(dcache2lsu_load_resps_valid), .lsu_resp_load_req_id(dcache2lsu_load_resps_req_id),
    .lsu_resp_load_data(dcache2lsu_load_resps_data), .lsu_resp_load_replay(dcache2lsu_load_resps_replay),
    .lsu_resp_s3_valid(dcache2lsu_s3_resps_valid), .lsu_resp_s3_req_id(dcache2lsu_s3_resps_req_id),
    .lsu_resp_s3_replay(dcache2lsu_s3_resps_replay), .lsu_resp_s3_verify_fail(dcache2lsu_s3_resps_verify_fail),
    .lsu_resp_s3_utag_misp(dcache2lsu_s3_resps_utag_misp), .lsu_resp_s3_wb_fwd(dcache2lsu_s3_resps_wb_fwd),
    .lsu_resp_s3_tlb_cancel(dcache2lsu_s3_resps_tlb_cancel),
    .lsu_wb_fwd_valid(dcache2lsu_wb_fwd_valid), .lsu_wb_fwd_id(dcache2lsu_wb_fwd_req_id),
    .lsu_wb_fwd_data(dcache2lsu_wb_fwd_data),
    .lsu_resp_store_valid(dcache2lsu_store_resps_valid), .lsu_resp_store_req_id(dcache2lsu_store_resps_req_id),
    .lsu_resp_store_replay(dcache2lsu_store_resps_replay),
    .lsu_resp_mshr_fill(dcache2lsu_mshr_fill), .lsu_resp_mshr_fill_line(dcache2lsu_mshr_fill_line),
    .icache_resp_valid(rt_icache_resp_valid), .icache_resp_retry(rt_icache_resp_retry),
    .icache_resp_miss(rt_icache_resp_miss), .icache_resp_l2_stale(rt_icache_resp_l2_stale),
    .icache_resp_data(rt_icache_resp_data),
    .ptw_event_valid(rt_ptw_event_valid), .ptw_event_data(rt_ptw_event_data), .ptw_event_req_id(rt_ptw_event_req_id),
    .ptw_wakeup_walk(rt_ptw_wakeup_walk),
    .dcache_req_load_valid(rt_dc_ld_valid), .dcache_req_load_pa_known(rt_dc_ld_pa_known),
    .dcache_req_load_addr(rt_dc_ld_addr), .dcache_req_load_req_id(rt_dc_ld_id),
    .dcache_req_load_replay(rt_dc_ld_replay), .dcache_req_load_pc(rt_dc_ld_pc), .dcache_req_load_va(rt_dc_ld_va),
    .dcache_req_load_utag(rt_dc_ld_utag), .dcache_req_load_utag_v(rt_dc_ld_utag_v),
    .dcache_req_load_utag_byp(rt_dc_ld_utag_byp),
    .dcache_req_store_valid(rt_dc_st_valid), .dcache_req_store_addr(rt_dc_st_addr),
    .dcache_req_store_vcolor(rt_dc_st_vcolor),
    .dcache_req_store_utag(rt_dc_st_utag), .dcache_req_store_utag_v(rt_dc_st_utag_v),
    .dcache_req_store_data(rt_dc_st_data), .dcache_req_store_strb(rt_dc_st_strb),
    .dcache_req_store_req_id(rt_dc_st_id),
    .dcache_req_icache_probe(rt_dc_icache_probe),
    .ptw_grant_valid(rt_ptw_grant_valid), .ptw_grant_req_id(rt_ptw_grant_req_id)
  );

  // ICache runs before MemSubsystem::comb_outputs, so it reads the probe response from the previous cycle.
  logic        dc_resp_valid_q, dc_resp_retry_q, dc_resp_miss_q, dc_resp_l2_stale_q;
  logic [31:0] dc_resp_data_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      dc_resp_valid_q <= 1'b0; dc_resp_retry_q <= 1'b0; dc_resp_miss_q <= 1'b0;
      dc_resp_l2_stale_q <= 1'b0; dc_resp_data_q <= 32'd0;
    end else begin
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
  logic [PT_NCLIENT-1:0]  pw_c_req_valid;
  logic [PT_VPN_W-1:0]    pw_c_req_vpn [PT_NCLIENT];
  logic [PT_PPN_IN_W-1:0] pw_c_req_root [PT_NCLIENT];
  logic                   pw_c_consumed [PT_NCLIENT], pw_c_flush [PT_NCLIENT];
  logic                   pw_c_req_ready [PT_NCLIENT], pw_c_resp_valid [PT_NCLIENT], pw_c_resp_fault [PT_NCLIENT];
  logic [PT_VPN_W-1:0]    pw_c_resp_vpn [PT_NCLIENT];
  logic [PT_PPN_W-1:0]    pw_c_resp_ppn [PT_NCLIENT];
  logic [PT_PERM_W-1:0]   pw_c_resp_perm [PT_NCLIENT];
  logic [PT_LVL_W-1:0]    pw_c_resp_level [PT_NCLIENT];

  assign pw_c_req_valid[0] = dtlb_walk_req_valid; assign pw_c_req_vpn[0] = dtlb_walk_req_vpn;
  assign pw_c_req_root[0]  = dtlb_walk_req_root_ppn; assign pw_c_consumed[0] = dtlb_walk_resp_consumed;
  assign pw_c_flush[0]     = dtlb_walk_flush;
  assign pw_c_req_valid[1] = itlb_walk_req_valid; assign pw_c_req_vpn[1] = itlb_walk_req_vpn;
  assign pw_c_req_root[1]  = itlb_walk_req_root_ppn; assign pw_c_consumed[1] = itlb_walk_resp_consumed;
  assign pw_c_flush[1]     = itlb_walk_flush;

  ptw_walk u_ptw (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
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
  logic                    mshr_req_valid, mshr_resp_ready, wb_req_valid;
  logic [PA_BITS-1:0]      mshr_req_addr, wb_req_addr;
  logic [dcache_pkg::MSHR_IDW-1:0] mshr_req_id;
  logic [11:0]             mshr_req_pc_hash;
  logic                    dc_ext_pf_valid, dc_ext_pf_near_full;
  logic [PA_LINE_BITS-1:0] dc_ext_pf_line;
  logic [31:0] wb_req_data [DCACHE_WORD_NUM];
  logic [31:0] mshr_resp_data [DCACHE_WORD_NUM];

  logic [2:0] dc_icache_req;
  assign dc_icache_req = rt_dc_icache_probe ? 3'(NLD_ - 1) : 3'(NLD_);

  logic [31:0] rt_dc_st_id32 [NST_];
  for (genvar s = 0; s < NST_; s++) begin : g_stconv
    assign rt_dc_st_id32[s] = 32'(rt_dc_st_id[s]);
  end

  logic        ax_mshr_acc, ax_mshr_rv, ax_wb_acc, ax_wb_rv;
  logic [3:0]  ax_mshr_acc_id, ax_mshr_rid;
  logic        ax_pa_rd_acc, ax_pa_rd_rv, ax_pa_wr_acc, ax_pa_wr_rv;
  logic [31:0] ax_pa_rd_data;

  dcache u_dcache (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .ld_req_valid(rt_dc_ld_valid), .ld_req_pa_known(rt_dc_ld_pa_known), .ld_req_addr(rt_dc_ld_addr),
    .ld_req_id(rt_dc_ld_id), .ld_req_replay(rt_dc_ld_replay), .ld_req_pc(rt_dc_ld_pc), .ld_req_va(rt_dc_ld_va),
    .ld_req_utag(rt_dc_ld_utag), .ld_req_utag_v(rt_dc_ld_utag_v), .ld_req_utag_byp(rt_dc_ld_utag_byp),
    .dtlb2dc_ok(dtlb2dc_ok_vec), .dtlb2dc_pa(dtlb2dc_pa), .dtlb2dc_eff_asid(dtlb2dc_eff_asid),
    .pf_xq_v, .pf_xq_va, .pf_xq_llc, .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor,
    .pf_xans_utag, .pf_xans_utag_v,
    .st_req_valid(rt_dc_st_valid), .st_req_addr(rt_dc_st_addr), .st_req_vcolor(rt_dc_st_vcolor),
    .st_req_utag(rt_dc_st_utag), .st_req_utag_v(rt_dc_st_utag_v),
    .st_req_data(rt_dc_st_data), .st_req_strb(rt_dc_st_strb), .st_req_id(rt_dc_st_id32),
    .icache_req(dc_icache_req),
    .pmu_dc_ld_hit_q(pmu_dc_ld_hit_q), .pmu_dc_ld_miss_q(pmu_dc_ld_miss_q),
    .mshr_req_accepted(ax_mshr_acc), .mshr_req_accepted_id({4'b0, ax_mshr_acc_id}),
    .mshr_resp_valid(ax_mshr_rv), .mshr_resp_id({4'b0, ax_mshr_rid}),
    .mshr_resp_data(mshr_resp_data),
    .wb_req_accepted(ax_wb_acc), .wb_resp_valid(ax_wb_rv),
    .ld_resp_valid(dc_ld_resp_valid), .ld_resp_data(dc_ld_resp_data), .ld_resp_id(dc_ld_resp_id),
    .ld_resp_retry(dc_ld_resp_retry), .ld_resp_bconf(dc_ld_resp_bconf), .ld_resp_replay(dc_ld_resp_replay),
    .s3_resp_valid(dc_s3_resp_valid), .s3_resp_id(dc_s3_resp_id), .s3_resp_replay(dc_s3_resp_replay),
    .s3_resp_verify_fail(dc_s3_resp_verify_fail), .s3_resp_utag_misp(dc_s3_resp_utag_misp),
    .s3_resp_wb_fwd(dc_s3_resp_wb_fwd), .s3_resp_tlb_cancel(dc_s3_resp_tlb_cancel),
    .wb_fwd_valid(dc_wb_fwd_valid), .wb_fwd_id(dc_wb_fwd_id), .wb_fwd_data(dc_wb_fwd_data),
    .p3_wb_byp(dc_p3_wb_byp), .p3_wb_data(dc_p3_wb_data),
    .ld_retry_busy(dcache2lsu_load_retry_busy), .st_retry_busy(dcache2lsu_store_retry_busy),
    .st_resp_valid(dc_st_resp_valid), .st_resp_replay(dc_st_resp_replay), .st_resp_id(dc_st_resp_id),
    .mshr_fill(dc_mshr_fill), .mshr_fill_addr(dc_mshr_fill_addr),
    .dirty_evict_valid(dc_dirty_evict_valid), .dirty_evict_line(dc_dirty_evict_line),
    .wb_valid_mask(dc_wb_valid_mask), .wb_line_addr(dc_wb_line_addr),
    .mshr_req_valid(mshr_req_valid), .mshr_req_addr(mshr_req_addr),
    .mshr_req_id(mshr_req_id), .mshr_req_pc_hash(mshr_req_pc_hash),
    .mshr_resp_ready(mshr_resp_ready),
    .wb_req_valid(wb_req_valid), .wb_req_addr(wb_req_addr), .wb_req_data(wb_req_data),
    .ext_pf_valid(dc_ext_pf_valid), .ext_pf_line(dc_ext_pf_line), .ext_pf_near_full(dc_ext_pf_near_full)
  );

  // ======================= peripheral_axi / external AXI4 MMIO + hold =======================
  logic               pa_rd_valid, pa_rd_resp_ready, pa_wr_valid, pa_wr_resp_ready;
  logic [PA_BITS-1:0] pa_rd_addr, pa_wr_addr;
  logic [31:0]        pa_wr_wdata;
  logic [PA_SIZE_W-1:0] pa_rd_size, pa_wr_size;
  logic [3:0]  pa_wr_wstrb;

  mem_periph_wrap #(.EXT_MMIO_EN(EXT_MMIO_EN)) u_periph_wrap (
    .clk, .rst_n,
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

  // ======================= Private L2 Subsystem (u_l2 + u_adapt) =======================
  core_tile_mem u_l2_subsys (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .mem_req_valid, .mem_req_addr, .mem_req_total_size, .mem_req_bypass, .mem_req_id, .mem_resp_ready,
    .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id, .mem_resp_data,
    .mshr_req_valid, .mshr_req_addr, .mshr_req_id(4'(mshr_req_id)), .mshr_req_pc_hash,
    .ext_pf_valid(dc_ext_pf_valid), .ext_pf_line(dc_ext_pf_line), .ext_pf_near_full(dc_ext_pf_near_full),
    .mshr_resp_ready,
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

  // Reserved DFT scan-enable hook for future per-block ttg_icg clock gating inside core_tile.
  logic unused_core_tile;
  assign unused_core_tile = &{1'b0, dc_mshr_fill_addr[5:0], dft_scan_en};

endmodule
`default_nettype wire
