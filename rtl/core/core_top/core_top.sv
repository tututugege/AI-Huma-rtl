// Ref: rv_simu_mmu_v2.cpp  SimCpu::cycle (front end + back end + the registers between them); BackTop; FrontTop
`default_nettype none

// Core without the memory subsystem: front_top + back_top + the SimCpu glue between them (core_front).
//   core_back2front : back2front register (redirect, fence flushes, stall, BPU training data), one cycle late
//   core_front2back : front.out -> back.in (stall hold register; no_taken cut is in front_pred_path)
// Boundary = everything outside the core: the icache AXI read master / DCache probe / ITLB walk client, the LSU's
// DCache / MMIO / DTLB walk ports, interrupt injection; plus the retirement stream (rob_commit / rob_bcast).
// Order of SimCpu::cycle(): registered back2front -> front comb -> back comb -> back2front / hold registers.
module core_top import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W; import icache_pkg::*; import tlb_mmu_pkg::*;
  import ttg_sram_pkg::*; (
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // ---- icache memory side (AXI read master, DCache coherent probe) ----
  input  logic mem_req_ready,
  input  logic mem_req_accepted,
  input  logic [3:0] mem_req_accepted_id,
  input  logic mem_resp_valid,
  input  logic [3:0] mem_resp_id,
  input  logic [31:0] mem_resp_data [ICACHE_WORD_NUM],
  input  logic dc_resp_valid,
  input  logic dc_resp_retry,
  input  logic dc_resp_miss,
  input  logic dc_resp_l2_stale,
  input  logic [31:0] dc_resp_data,
  // ---- walk clients of the page table walker: ITLB (front) and DTLB (back) ----
  input  logic itlb_walk_req_ready,
  input  logic itlb_walk_resp_valid,
  input  logic itlb_walk_resp_fault,
  input  logic [VPN_W-1:0] itlb_walk_resp_vpn,
  input  logic [PPN_W-1:0] itlb_walk_resp_leaf_ppn,
  input  logic [PERM_W-1:0] itlb_walk_resp_leaf_perm,
  input  logic [LVL_W-1:0] itlb_walk_resp_leaf_level,
  input  logic dtlb_walk_req_ready,
  input  logic dtlb_walk_resp_valid,
  input  logic dtlb_walk_resp_fault,
  input  logic [VPN_W-1:0] dtlb_walk_resp_vpn,
  input  logic [PPN_W-1:0] dtlb_walk_resp_leaf_ppn,
  input  logic [PERM_W-1:0] dtlb_walk_resp_leaf_perm,
  input  logic [LVL_W-1:0] dtlb_walk_resp_leaf_level,
  // ---- LSU <-> DCache / MMIO, interrupt injection ----
  input  logic [XLEN_BITS-1:0] dcache2lsu_load_resps_data [LSU_LDU_COUNT],
  input  logic [1:0] dcache2lsu_load_resps_replay [LSU_LDU_COUNT],
  input  logic [31:0] dcache2lsu_load_resps_req_id [LSU_LDU_COUNT],
  input  logic dcache2lsu_load_resps_valid [LSU_LDU_COUNT],
  input  logic dcache2lsu_s3_resps_valid [LSU_LDU_COUNT],
  input  logic [31:0] dcache2lsu_s3_resps_req_id [LSU_LDU_COUNT],
  input  logic [1:0] dcache2lsu_s3_resps_replay [LSU_LDU_COUNT],
  input  logic dcache2lsu_s3_resps_verify_fail [LSU_LDU_COUNT],
  input  logic dcache2lsu_s3_resps_utag_misp [LSU_LDU_COUNT],
  input  logic dcache2lsu_s3_resps_wb_fwd [LSU_LDU_COUNT],
  input  logic dcache2lsu_s3_resps_tlb_cancel [LSU_LDU_COUNT],
  input  logic dcache2lsu_wb_fwd_valid [LSU_LDU_COUNT],
  input  logic [31:0] dcache2lsu_wb_fwd_req_id [LSU_LDU_COUNT],
  input  logic [XLEN_BITS-1:0] dcache2lsu_wb_fwd_data [LSU_LDU_COUNT],
  input  logic dcache2lsu_load_retry_busy [LSU_LDU_COUNT],
  input  logic dcache2lsu_store_retry_busy [DCACHE_STORE_PORTS],
  input  logic dcache2lsu_mshr_fill,
  input  logic [PA_LINE_BITS-1:0] dcache2lsu_mshr_fill_line,
  input  logic [1:0] dcache2lsu_store_resps_replay [DCACHE_STORE_PORTS],
  input  logic [31:0] dcache2lsu_store_resps_req_id [DCACHE_STORE_PORTS],
  input  logic dcache2lsu_store_resps_valid [DCACHE_STORE_PORTS],
  input  logic [2:0] pmu_dc_ld_hit_q,
  input  logic [2:0] pmu_dc_ld_miss_q,
  input  logic interrupt_inject_software_irq_pending,
  input  logic interrupt_inject_software_irq_pending_valid,
  input  logic interrupt_inject_external_irq_pending,
  input  logic interrupt_inject_external_irq_pending_valid,
  input  logic interrupt_inject_supervisor_external_irq_pending,
  input  logic interrupt_inject_supervisor_external_irq_pending_valid,
  input  logic interrupt_inject_timer_irq_pending,
  input  logic interrupt_inject_timer_irq_pending_valid,
  input  logic [63:0] clint_mtime,
  input  logic peripheral_resp_is_mmio,
  input  logic [XLEN_BITS-1:0] peripheral_resp_mmio_rdata,
  input  logic peripheral_resp_ready,
  // ---- outputs: icache memory side ----
  output logic mem_req_valid,
  output logic [PA_BITS-1:0] mem_req_addr,
  output logic [7:0] mem_req_total_size,
  output logic mem_req_bypass,
  output logic [3:0] mem_req_id,
  output logic mem_resp_ready,
  output logic dc_req_valid,
  output logic [PA_BITS-1:0] dc_req_addr,
  output logic itlb_walk_req_valid,
  output logic [VPN_W-1:0] itlb_walk_req_vpn,
  output logic [PPN_BITS-1:0] itlb_walk_req_root_ppn,
  output logic itlb_walk_resp_consumed,
  output logic itlb_walk_flush,
  // ---- outputs: LSU memory side, DTLB walk client, retirement stream ----
  output logic dtlb_walk_flush,
  output logic [PPN_BITS-1:0] dtlb_walk_req_root_ppn,
  output logic dtlb_walk_req_valid,
  output logic [VPN_W-1:0] dtlb_walk_req_vpn,
  output logic dtlb_walk_resp_consumed,
  output logic [PA_BITS-1:0] lsu2dcache_load_ports_addr [LSU_LDU_COUNT],
  output logic [30:0] lsu2dcache_load_ports_req_id [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_replay [LSU_LDU_COUNT],
  output logic [31:0] lsu2dcache_load_ports_pc [LSU_LDU_COUNT],
  output logic [38:0] lsu2dcache_load_ports_va [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] pf_xq_v,
  input  logic [38:0] pf_xq_va [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] pf_xq_llc,
  output logic [2:0] pf_xq_pop,
  output logic [LSU_LDU_COUNT-1:0] pf_xans_v,
  output logic [PA_LINE_BITS-1:0] pf_xans_line [LSU_LDU_COUNT],
  output logic [LSU_LDU_COUNT-1:0] pf_xans_llc,
  output logic [1:0] pf_xans_vcolor [LSU_LDU_COUNT],
  output logic [DCACHE_UTAG_BITS-1:0] pf_xans_utag [LSU_LDU_COUNT],
  output logic [LSU_LDU_COUNT-1:0] pf_xans_utag_v,
  output logic lsu2dcache_load_ports_valid [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_pa_known [LSU_LDU_COUNT],
  output logic [DCACHE_UTAG_BITS-1:0] lsu2dcache_load_ports_utag [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_utag_v [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_utag_byp [LSU_LDU_COUNT],
  output logic [PA_BITS-1:0] lsu2dcache_store_ports_addr [DCACHE_STORE_PORTS],
  output logic [1:0] lsu2dcache_store_ports_vcolor [DCACHE_STORE_PORTS],
  output logic [DST_DATA_W-1:0] lsu2dcache_store_ports_data [DCACHE_STORE_PORTS],
  output logic [5:0] lsu2dcache_store_ports_req_id [DCACHE_STORE_PORTS],
  output logic [DST_STRB_W-1:0] lsu2dcache_store_ports_strb [DCACHE_STORE_PORTS],
  output logic lsu2dcache_store_ports_valid [DCACHE_STORE_PORTS],
  output logic [DCACHE_UTAG_BITS-1:0] lsu2dcache_store_ports_utag [DCACHE_STORE_PORTS],
  output logic lsu2dcache_store_ports_utag_v [DCACHE_STORE_PORTS],
  output logic dtlb2dc_ok [LSU_LDU_COUNT],
  output logic [PA_BITS-1:0] dtlb2dc_pa [LSU_LDU_COUNT],
  output logic [15:0] dtlb2dc_eff_asid,
  output logic peripheral_req_is_mmio,
  output logic [PA_BITS-1:0] peripheral_req_mmio_addr,
  output logic [2:0] peripheral_req_mmio_func3,
  output logic [XLEN_BITS-1:0] peripheral_req_mmio_wdata,
  output logic peripheral_req_wen,
  output logic rob_bcast_fence
`ifndef SYNTHESIS
  ,
  output logic [XLEN_BITS-1:0] ftq_commit_info_resp_pc [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0] out_commit_entry_uop_diag_val [COMMIT_WIDTH],
  output logic out_mispred,
  output logic [XLEN_BITS-1:0] out_redirect_pc,
  output logic rob_bcast_exception,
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
  output logic [COMMIT_WIDTH-1:0] rob_commit_valid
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

`ifdef SYNTHESIS
  // Purely observational retirement/debug signals stripped from synthesis boundary ports (0 functional change)
  logic                          out_mispred;
  logic [XLEN_BITS-1:0]          out_redirect_pc;
  logic                          rob_bcast_exception;
  logic                          rob_bcast_fence_i;
  logic                          rob_bcast_flush;
  logic                          rob_bcast_mret;
  logic [XLEN_BITS-1:0]          rob_bcast_pc;
  logic                          rob_bcast_sret;
  logic [5:0]                    rob_commit_uop_dest_areg [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_dest_en;
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_page_fault_inst;
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_page_fault_load;
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_page_fault_store;
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_rob_flag;
  logic [ROB_IDX_WIDTH-1:0]      rob_commit_uop_rob_idx [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_stq_flag;
  logic [5:0]                    rob_commit_uop_stq_idx [COMMIT_WIDTH];
  logic [4:0]                    rob_commit_uop_type [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]       rob_commit_valid;

  logic unused_obs;
  always_comb begin
    unused_obs = ^{rob_bcast_mret, rob_bcast_sret, rob_bcast_pc,
                   rob_commit_uop_dest_en,
                   rob_commit_uop_page_fault_inst, rob_commit_uop_page_fault_load,
                   rob_commit_uop_page_fault_store, rob_commit_uop_rob_flag, rob_commit_uop_stq_flag};
    for (int i = 0; i < COMMIT_WIDTH; i++) begin
      unused_obs ^= ^{rob_commit_uop_dest_areg[i], rob_commit_uop_rob_idx[i], rob_commit_uop_stq_idx[i]};
    end
  end
`else
  assign rob_commit_uop_br_taken = '0;
  always_comb begin
    for (int i = 0; i < COMMIT_WIDTH; i++) out_commit_entry_uop_diag_val[i] = '0;
  end
`endif

  // ---- PMU event bus, tier 1 (EXP-013): read by the testbench; the pmu counters are not on a CSR yet ----
  logic rob_bcast_interrupt, rob_bcast_flush_self;
  logic [COMMIT_WIDTH-1:0] dis2rob_dis_fire, pmu_slot_valid_vec;  // dispatch slots = DECODE_WIDTH = COMMIT_WIDTH
  logic pmu_dispatch_flush, pmu_branch_mispred;
  logic pmu_slot_valid [COMMIT_WIDTH];
  always_comb begin
    for (int i = 0; i < COMMIT_WIDTH; i++) pmu_slot_valid_vec[i] = pmu_slot_valid[i];
  end
  /* verilator lint_off UNUSEDSIGNAL */  // read by the testbench only
  logic [pmu_ev_pkg::PMU_NUM_EV*pmu_ev_pkg::PMU_INC_W-1:0] pmu_ev_inc;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [3:0] hpm_ev_inc [csr_pkg::HPM_EV_NUM];

  // ---- nets between the glue blocks and the back end ----
  logic        out_rf_valid;
  logic [FTB_BLK_ID_W-1:0] out_rf_blk;
  logic [2:0]  out_rf_type;
  logic [XLEN_BITS-1:0] out_rf_pc;
  logic        out_rf_is_rvc;
  logic [31:0]                    front2ftq_inst [BACKEND_FETCH_WIDTH];
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_page_fault_inst;
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_pf_inst_hi;
  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_valid;
  logic [FTQ_IDX_WIDTH-1:0]       front2ftq_ftq_idx;
  ftq_fe_view_t                   ftq2fe;
  fe_ftq_s0_t                     fe2ftq_s0;
  fe_ftq_s2_t                     fe2ftq_s2;
  fe_ftq_pd_t                     fe2ftq_pd;
  ftq_train_pkt_t                 ftq_train_pkt;
  ftq_arch_blk_t                  ftq_arch_blk;
  logic [XLEN_BITS-1:0] csr_status_mstatus;
  logic [1:0] csr_status_privilege;
  logic [XLEN_BITS-1:0] csr_status_satp;
  logic out_stall;

  pmu_ev_core #(.COMMIT_W(COMMIT_WIDTH)) u_pmu_ev (
    .commit_valid(rob_commit_valid), .commit_type(rob_commit_uop_type),
    .interrupt(rob_bcast_interrupt || rob_bcast_flush_self), .flush(rob_bcast_flush), .exception(rob_bcast_exception),
    .branch_mispred(pmu_branch_mispred), .dispatch_flush(pmu_dispatch_flush), .slot_valid(pmu_slot_valid_vec),
    .slot_fire(dis2rob_dis_fire), .dc_ld_hit_q(pmu_dc_ld_hit_q), .dc_ld_miss_q(pmu_dc_ld_miss_q),
    .clk(clk), .rst_n(rst_n), .ev_inc(pmu_ev_inc), .hpm_ev_inc(hpm_ev_inc));

  // ---- back end (explicitly sink diagnostic/debug outputs unused at core_top; no PINMISSING waiver) ----
  logic [XLEN_BITS-1:0]           unused_csr_sstatus;
  logic                           unused_out_no_mispred, unused_ftq2front_ready;
  logic [BACKEND_FETCH_WIDTH-1:0] unused_ftq2front_fire;
  logic                           unused_back_ok;
  assign unused_back_ok = ^{unused_csr_sstatus, unused_out_no_mispred,
                            unused_ftq2front_ready, unused_ftq2front_fire};
  back_top u_back (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .out_rf_valid(out_rf_valid),
    .out_rf_blk(out_rf_blk),
    .out_rf_type(out_rf_type),
    .out_rf_pc(out_rf_pc),
    .out_rf_is_rvc(out_rf_is_rvc),
    .front2ftq_inst(front2ftq_inst),
    .front2ftq_page_fault_inst(front2ftq_page_fault_inst),
    .front2ftq_pf_inst_hi(front2ftq_pf_inst_hi),
    .front2ftq_valid(front2ftq_valid),
    .front2ftq_ftq_idx(front2ftq_ftq_idx),
    .fe2ftq_s0(fe2ftq_s0),
    .fe2ftq_s2(fe2ftq_s2),
    .fe2ftq_pd(fe2ftq_pd),
    .ftq2fe(ftq2fe),
    .csr_status_sstatus(unused_csr_sstatus),
    .out_no_mispred(unused_out_no_mispred),
    .ftq2front_fire(unused_ftq2front_fire),
    .ftq2front_ready(unused_ftq2front_ready),
    .dcache2lsu_load_resps_data(dcache2lsu_load_resps_data),
    .dcache2lsu_load_resps_replay(dcache2lsu_load_resps_replay),
    .dcache2lsu_load_resps_req_id(dcache2lsu_load_resps_req_id),
    .dcache2lsu_load_resps_valid(dcache2lsu_load_resps_valid),
    .dcache2lsu_s3_resps_valid(dcache2lsu_s3_resps_valid),
    .dcache2lsu_s3_resps_req_id(dcache2lsu_s3_resps_req_id),
    .dcache2lsu_s3_resps_replay(dcache2lsu_s3_resps_replay),
    .dcache2lsu_s3_resps_verify_fail(dcache2lsu_s3_resps_verify_fail),
    .dcache2lsu_s3_resps_utag_misp(dcache2lsu_s3_resps_utag_misp),
    .dcache2lsu_s3_resps_wb_fwd(dcache2lsu_s3_resps_wb_fwd),
    .dcache2lsu_s3_resps_tlb_cancel(dcache2lsu_s3_resps_tlb_cancel),
    .dcache2lsu_wb_fwd_valid(dcache2lsu_wb_fwd_valid),
    .dcache2lsu_wb_fwd_req_id(dcache2lsu_wb_fwd_req_id),
    .dcache2lsu_wb_fwd_data(dcache2lsu_wb_fwd_data),
    .dcache2lsu_load_retry_busy(dcache2lsu_load_retry_busy),
    .dcache2lsu_store_retry_busy(dcache2lsu_store_retry_busy),
    .dcache2lsu_mshr_fill(dcache2lsu_mshr_fill),
    .dcache2lsu_mshr_fill_line(dcache2lsu_mshr_fill_line),
    .dcache2lsu_store_resps_replay(dcache2lsu_store_resps_replay),
    .dcache2lsu_store_resps_req_id(dcache2lsu_store_resps_req_id),
    .dcache2lsu_store_resps_valid(dcache2lsu_store_resps_valid),
    .hpm_ev_inc(hpm_ev_inc),
    .interrupt_inject_software_irq_pending(interrupt_inject_software_irq_pending),
    .interrupt_inject_software_irq_pending_valid(interrupt_inject_software_irq_pending_valid),
    .interrupt_inject_external_irq_pending(interrupt_inject_external_irq_pending),
    .interrupt_inject_external_irq_pending_valid(interrupt_inject_external_irq_pending_valid),
    .interrupt_inject_supervisor_external_irq_pending(interrupt_inject_supervisor_external_irq_pending),
    .interrupt_inject_supervisor_external_irq_pending_valid(interrupt_inject_supervisor_external_irq_pending_valid),
    .interrupt_inject_timer_irq_pending(interrupt_inject_timer_irq_pending),
    .interrupt_inject_timer_irq_pending_valid(interrupt_inject_timer_irq_pending_valid),
    .clint_mtime(clint_mtime),
    .peripheral_resp_is_mmio(peripheral_resp_is_mmio),
    .peripheral_resp_mmio_rdata(peripheral_resp_mmio_rdata),
    .peripheral_resp_ready(peripheral_resp_ready),
    .ptw_walk_req_ready(dtlb_walk_req_ready),
    .ptw_walk_resp_fault(dtlb_walk_resp_fault),
    .ptw_walk_resp_leaf_level(dtlb_walk_resp_leaf_level),
    .ptw_walk_resp_leaf_perm(dtlb_walk_resp_leaf_perm),
    .ptw_walk_resp_leaf_ppn(dtlb_walk_resp_leaf_ppn),
    .ptw_walk_resp_valid(dtlb_walk_resp_valid),
    .ptw_walk_resp_vpn(dtlb_walk_resp_vpn),
    .csr_status_mstatus(csr_status_mstatus),
    .csr_status_privilege(csr_status_privilege),
    .csr_status_satp(csr_status_satp),
    .ftq_train_pkt(ftq_train_pkt),
    .ftq_arch_blk(ftq_arch_blk),
`ifndef SYNTHESIS
    .ftq_commit_info_resp_pc(ftq_commit_info_resp_pc),
`endif
    .out_mispred(out_mispred),
    .out_redirect_pc(out_redirect_pc),
    .out_stall(out_stall),
    .lsu2dcache_load_ports_addr(lsu2dcache_load_ports_addr),
    .lsu2dcache_load_ports_req_id(lsu2dcache_load_ports_req_id),
    .lsu2dcache_load_ports_replay(lsu2dcache_load_ports_replay),
    .lsu2dcache_load_ports_pc(lsu2dcache_load_ports_pc),
    .lsu2dcache_load_ports_va(lsu2dcache_load_ports_va),
    .pf_xq_v, .pf_xq_va, .pf_xq_llc, .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor,
    .pf_xans_utag, .pf_xans_utag_v,
    .lsu2dcache_load_ports_valid(lsu2dcache_load_ports_valid),
    .lsu2dcache_load_ports_pa_known(lsu2dcache_load_ports_pa_known),
    .lsu2dcache_load_ports_utag(lsu2dcache_load_ports_utag),
    .lsu2dcache_load_ports_utag_v(lsu2dcache_load_ports_utag_v),
    .lsu2dcache_load_ports_utag_byp(lsu2dcache_load_ports_utag_byp),
    .lsu2dcache_store_ports_addr(lsu2dcache_store_ports_addr),
    .lsu2dcache_store_ports_vcolor(lsu2dcache_store_ports_vcolor),
    .lsu2dcache_store_ports_data(lsu2dcache_store_ports_data),
    .lsu2dcache_store_ports_req_id(lsu2dcache_store_ports_req_id),
    .lsu2dcache_store_ports_strb(lsu2dcache_store_ports_strb),
    .lsu2dcache_store_ports_valid(lsu2dcache_store_ports_valid),
    .lsu2dcache_store_ports_utag(lsu2dcache_store_ports_utag),
    .lsu2dcache_store_ports_utag_v(lsu2dcache_store_ports_utag_v),
    .dtlb2dc_ok(dtlb2dc_ok), .dtlb2dc_pa(dtlb2dc_pa), .dtlb2dc_eff_asid(dtlb2dc_eff_asid),
    .peripheral_req_is_mmio(peripheral_req_is_mmio),
    .peripheral_req_mmio_addr(peripheral_req_mmio_addr),
    .peripheral_req_mmio_func3(peripheral_req_mmio_func3),
    .peripheral_req_mmio_wdata(peripheral_req_mmio_wdata),
    .peripheral_req_wen(peripheral_req_wen),
    .ptw_walk_flush(dtlb_walk_flush),
    .ptw_walk_req_root_ppn(dtlb_walk_req_root_ppn),
    .ptw_walk_req_valid(dtlb_walk_req_valid),
    .ptw_walk_req_vpn(dtlb_walk_req_vpn),
    .ptw_walk_resp_consumed(dtlb_walk_resp_consumed),
    .rob_bcast_exception(rob_bcast_exception),
    .rob_bcast_fence(rob_bcast_fence),
    .rob_bcast_fence_i(rob_bcast_fence_i),
    .rob_bcast_flush(rob_bcast_flush),
    .rob_bcast_interrupt(rob_bcast_interrupt),
    .rob_bcast_flush_self(rob_bcast_flush_self),
    .dis2rob_dis_fire(dis2rob_dis_fire),
    .pmu_slot_valid(pmu_slot_valid), .pmu_branch_mispred, .pmu_dispatch_flush,
    .rob_bcast_mret(rob_bcast_mret),
    .rob_bcast_pc(rob_bcast_pc),
    .rob_bcast_sret(rob_bcast_sret),
    .rob_commit_uop_dest_areg(rob_commit_uop_dest_areg),
    .rob_commit_uop_dest_en(rob_commit_uop_dest_en),
    .rob_commit_uop_page_fault_inst(rob_commit_uop_page_fault_inst),
    .rob_commit_uop_page_fault_load(rob_commit_uop_page_fault_load),
    .rob_commit_uop_page_fault_store(rob_commit_uop_page_fault_store),
    .rob_commit_uop_rob_flag(rob_commit_uop_rob_flag),
    .rob_commit_uop_rob_idx(rob_commit_uop_rob_idx),
    .rob_commit_uop_stq_flag(rob_commit_uop_stq_flag),
    .rob_commit_uop_stq_idx(rob_commit_uop_stq_idx),
    .rob_commit_uop_type(rob_commit_uop_type),
    .rob_commit_valid(rob_commit_valid)
`ifdef RVFI
`ifndef SYNTHESIS
    ,
    .rvfi_valid, .rvfi_order, .rvfi_insn, .rvfi_trap, .rvfi_halt, .rvfi_intr, .rvfi_mode, .rvfi_ixl,
    .rvfi_rs1_addr, .rvfi_rs2_addr, .rvfi_rs1_rdata, .rvfi_rs2_rdata, .rvfi_rd_addr, .rvfi_rd_wdata,
    .rvfi_pc_rdata, .rvfi_pc_wdata, .rvfi_mem_addr, .rvfi_mem_rmask, .rvfi_mem_wmask,
    .rvfi_mem_rdata, .rvfi_mem_wdata,
    .rvfi_csr_mstatus_rmask, .rvfi_csr_mstatus_wmask, .rvfi_csr_mstatus_rdata, .rvfi_csr_mstatus_wdata,
    .rvfi_csr_misa_rmask, .rvfi_csr_misa_wmask, .rvfi_csr_misa_rdata, .rvfi_csr_misa_wdata,
    .rvfi_csr_medeleg_rmask, .rvfi_csr_medeleg_wmask, .rvfi_csr_medeleg_rdata, .rvfi_csr_medeleg_wdata,
    .rvfi_csr_mideleg_rmask, .rvfi_csr_mideleg_wmask, .rvfi_csr_mideleg_rdata, .rvfi_csr_mideleg_wdata,
    .rvfi_csr_mie_rmask, .rvfi_csr_mie_wmask, .rvfi_csr_mie_rdata, .rvfi_csr_mie_wdata,
    .rvfi_csr_mtvec_rmask, .rvfi_csr_mtvec_wmask, .rvfi_csr_mtvec_rdata, .rvfi_csr_mtvec_wdata,
    .rvfi_csr_mepc_rmask, .rvfi_csr_mepc_wmask, .rvfi_csr_mepc_rdata, .rvfi_csr_mepc_wdata,
    .rvfi_csr_mcause_rmask, .rvfi_csr_mcause_wmask, .rvfi_csr_mcause_rdata, .rvfi_csr_mcause_wdata,
    .rvfi_csr_mtval_rmask, .rvfi_csr_mtval_wmask, .rvfi_csr_mtval_rdata, .rvfi_csr_mtval_wdata,
    .rvfi_csr_mip_rmask, .rvfi_csr_mip_wmask, .rvfi_csr_mip_rdata, .rvfi_csr_mip_wdata,
    .rvfi_csr_stvec_rmask, .rvfi_csr_stvec_wmask, .rvfi_csr_stvec_rdata, .rvfi_csr_stvec_wdata,
    .rvfi_csr_sepc_rmask, .rvfi_csr_sepc_wmask, .rvfi_csr_sepc_rdata, .rvfi_csr_sepc_wdata,
    .rvfi_csr_scause_rmask, .rvfi_csr_scause_wmask, .rvfi_csr_scause_rdata, .rvfi_csr_scause_wdata,
    .rvfi_csr_stval_rmask, .rvfi_csr_stval_wmask, .rvfi_csr_stval_rdata, .rvfi_csr_stval_wdata,
    .rvfi_csr_satp_rmask, .rvfi_csr_satp_wmask, .rvfi_csr_satp_rdata, .rvfi_csr_satp_wdata,
    .rvfi_csr_fcsr_rmask, .rvfi_csr_fcsr_wmask, .rvfi_csr_fcsr_rdata, .rvfi_csr_fcsr_wdata
`endif
`endif
  );

  core_front u_front (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .out_mispred,
    .out_rf_valid,
    .out_rf_blk,
    .out_rf_type,
    .out_rf_pc,
    .out_rf_is_rvc,
    .out_stall,
    .out_redirect_pc,
    .ftq2fe,
    .rob_bcast_fence,
    .rob_bcast_fence_i,
    .ftq_train_pkt,
    .ftq_arch_blk,
    .csr_status_satp,
    .csr_status_privilege,
    .csr_status_mstatus,
    .mem_req_ready,
    .mem_req_accepted,
    .mem_req_accepted_id,
    .mem_resp_valid,
    .mem_resp_id,
    .mem_resp_data,
    .dc_resp_valid,
    .dc_resp_retry,
    .dc_resp_miss,
    .dc_resp_l2_stale,
    .dc_resp_data,
    .itlb_walk_req_ready,
    .itlb_walk_resp_valid,
    .itlb_walk_resp_fault,
    .itlb_walk_resp_vpn,
    .itlb_walk_resp_leaf_ppn,
    .itlb_walk_resp_leaf_perm,
    .itlb_walk_resp_leaf_level,
    .mem_req_valid,
    .mem_req_addr,
    .mem_req_total_size,
    .mem_req_bypass,
    .mem_req_id,
    .mem_resp_ready,
    .dc_req_valid,
    .dc_req_addr,
    .itlb_walk_req_valid,
    .itlb_walk_req_vpn,
    .itlb_walk_req_root_ppn,
    .itlb_walk_resp_consumed,
    .itlb_walk_flush,
    .front2ftq_valid,
    .front2ftq_inst,
    .front2ftq_page_fault_inst,
    .front2ftq_pf_inst_hi,
    .front2ftq_ftq_idx,
    .fe2ftq_s0,
    .fe2ftq_s2,
    .fe2ftq_pd
  );

endmodule

`default_nettype wire
