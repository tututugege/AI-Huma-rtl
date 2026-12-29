// Ref: back-end/BackTop.cpp  class BackTop
// Instances: u_ftq_ibuf, u_br_redirect, u_idu, u_ren, u_dis, u_isu, u_prf, u_exu, u_csr, u_rob, u_dtlb, u_lsu, u_glue.
`default_nettype none

module back_top
  import ttg_cfg_pkg::*;
  import front_pkg::ftq_fe_view_t;
  import front_pkg::fe_ftq_s0_t;
  import front_pkg::fe_ftq_s2_t;
  import front_pkg::fe_ftq_pd_t;
  import front_pkg::ftq_train_pkt_t;
  import front_pkg::ftq_arch_blk_t;
  import tlb_mmu_pkg::*;
  import fp_pkg::*;
  import ftq_ibuf_pkg::ib_entry_t;
  import ren_pkg::ren_inst_t;
  import ren_pkg::ren_out_uop_t;
  import dis_pkg::dis_iss_uop_t;
  import dis_pkg::dis_rob_uop_t;
  import isu_pkg::isu_uop_t;
  import exu_ctrl_pkg::xc_inst_t;
  import exu_ctrl_pkg::xc_prf_wb_t;
  import exu_ctrl_pkg::xc_rob_wb_t;
  import exu_ctrl_pkg::xc_agu_req_t;
  import exu_ctrl_pkg::xc_vio_req_t;
  import ttg_sram_pkg::*;
(
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // ---- in: front end -> back end (trimmed ibuf payload + Unified FTQ-64 write requests)
  input  logic [31:0]                    front2ftq_inst [BACKEND_FETCH_WIDTH],
  input  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_page_fault_inst,
  input  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_pf_inst_hi,
  input  logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_valid,
  input  logic [FTQ_IDX_WIDTH-1:0]       front2ftq_ftq_idx,
  input  fe_ftq_s0_t                     fe2ftq_s0,
  input  fe_ftq_s2_t                     fe2ftq_s2,
  input  fe_ftq_pd_t                     fe2ftq_pd,
  output ftq_fe_view_t                   ftq2fe,
  // ---- in: MemSubsystem -> LSU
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
  // ---- in: PMU 20-event bus (core_top u_pmu_ev -> u_csr)
  input  logic [3:0] hpm_ev_inc [csr_pkg::HPM_EV_NUM],
  // ---- in: interrupt injection (MemSubsystem -> Csr)
  input  logic interrupt_inject_software_irq_pending,
  input  logic interrupt_inject_software_irq_pending_valid,
  input  logic interrupt_inject_external_irq_pending,
  input  logic interrupt_inject_external_irq_pending_valid,
  input  logic interrupt_inject_supervisor_external_irq_pending,
  input  logic interrupt_inject_supervisor_external_irq_pending_valid,
  input  logic interrupt_inject_timer_irq_pending,
  input  logic interrupt_inject_timer_irq_pending_valid,
  input  logic [63:0] clint_mtime,
  // ---- in: MemSubsystem -> LSU (peripheral)
  input  logic peripheral_resp_is_mmio,
  input  logic [XLEN_BITS-1:0] peripheral_resp_mmio_rdata,
  input  logic peripheral_resp_ready,
  // ---- in: MemSubsystem PTW walk port -> DTLB
  input  logic ptw_walk_req_ready,
  input  logic ptw_walk_resp_fault,
  input  logic [LVL_W-1:0] ptw_walk_resp_leaf_level,
  input  logic [7:0] ptw_walk_resp_leaf_perm,
  input  logic [PPN_W-1:0] ptw_walk_resp_leaf_ppn,
  input  logic ptw_walk_resp_valid,
  input  logic [VPN_W-1:0] ptw_walk_resp_vpn,
  // ---- out: to core_top / front end
  output logic [XLEN_BITS-1:0] csr_status_mstatus,
  output logic [1:0] csr_status_privilege,
  output logic [XLEN_BITS-1:0] csr_status_satp,
  output logic [XLEN_BITS-1:0] csr_status_sstatus,
  output ftq_train_pkt_t ftq_train_pkt,
  output ftq_arch_blk_t  ftq_arch_blk,
`ifndef SYNTHESIS
  output logic [XLEN_BITS-1:0] ftq_commit_info_resp_pc [COMMIT_WIDTH],
`endif
  output logic out_mispred,
  output logic out_no_mispred,
  output logic [XLEN_BITS-1:0] out_redirect_pc,
  output logic [9:0] out_rf_blk,
  output logic [XLEN_BITS-1:0] out_rf_pc,
  output logic out_rf_is_rvc,
  output logic [2:0] out_rf_type,
  output logic out_rf_valid,
  output logic out_stall,
  output logic [BACKEND_FETCH_WIDTH-1:0] ftq2front_fire,
  output logic ftq2front_ready,
  // ---- out: PMU
  output logic [DECODE_WIDTH-1:0] dis2rob_dis_fire,
  // ---- out: LSU -> MemSubsystem
  output logic [PA_BITS-1:0] lsu2dcache_load_ports_addr [LSU_LDU_COUNT],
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
  output logic [30:0] lsu2dcache_load_ports_req_id [LSU_LDU_COUNT],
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
  output logic pmu_dispatch_flush, pmu_branch_mispred,
  output logic pmu_slot_valid [8],
  // ---- out: DTLB -> MemSubsystem PTW walk port
  output logic ptw_walk_flush,
  output logic [PPN_W-1:0] ptw_walk_req_root_ppn,
  output logic ptw_walk_req_valid,
  output logic [VPN_W-1:0] ptw_walk_req_vpn,
  output logic ptw_walk_resp_consumed,
  // ---- out: ROB broadcasts
  output logic rob_bcast_exception,
  output logic rob_bcast_fence,
  output logic rob_bcast_fence_i,
  output logic rob_bcast_flush,
  output logic rob_bcast_interrupt,
  output logic rob_bcast_flush_self,
  output logic rob_bcast_mret,
  output logic [XLEN_BITS-1:0] rob_bcast_pc,
  output logic rob_bcast_sret,
  // ---- out: ROB commit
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
`ifndef SYNTHESIS
  ,
  // ---- out: 8-wide standard RVFI observation interface (purely observational, off by default) ----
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

  // FLUSH_REG delayed flush / fence broadcasts (+ S6a committing head protection for Hi-pool flush)
  logic rob_flush_q, rob_exc_q, rob_fence_q, rob_fence_i_q, rob_fence_raw, rob_fence_i_raw;
  logic rob_flush_keep_head_q;
  logic [ROB_IDX_WIDTH-1:0] rob_flush_head_idx_q;
  logic rob_flush_head_flag_q;
  logic rob_hi_ovf_seen_q, rob_hi_ovf_flush_q;

  // ---- ftq_ibuf -> idu / prf / rob / dispatch ----
  logic [XLEN_BITS-1:0]          ftq_prf_pc_resp_next_pc [FTQ_PRF_PC_PORT_NUM];
  logic [XLEN_BITS-1:0]          ftq_prf_pc_resp_pc      [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_pred_taken;
  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_is_rvc;
  logic [XLEN_BITS-1:0]          ftq_rob_pc_resp_pc [1];
  logic [FTQ_ROB_PC_PORT_NUM-1:0] ftq_rob_pc_resp_is_rvc;
  logic [DECODE_WIDTH-1:0]       ibuf2idu_valid;
  ib_entry_t                     ibuf2idu_entry [DECODE_WIDTH];
  logic [LSU_MDP_BITS-1:0]       ren2dis_uop_mdp [DECODE_WIDTH];
  logic [31:0]                   ren2dis_uop_pc  [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       ren2dis_uop_is_rvc;
  logic [FTQ_IDX_WIDTH-1:0]      ren2dis_ftq_idx [DECODE_WIDTH];
  logic [FTQ_OFFSET_WIDTH-1:0]   ren2dis_ftq_off [DECODE_WIDTH];
  logic [FTQ_IDX_WIDTH-1:0]      ftq_head_out;

  // ---- idu / br_redirect -> ren / global mispredict ----
  logic [XLEN_BITS-1:0]          br_redirect_br_pc;
  logic                          br_redirect_is_rvc;
  logic                          br_redirect_taken;
  logic [5:0]                    br_redirect_ftq_idx;
  logic [FTQ_OFFSET_WIDTH-1:0]   br_redirect_ftq_offset;
  logic                          br_redirect_mispred;
  logic [XLEN_BITS-1:0]          br_redirect_pc;
  logic [DECODE_WIDTH-1:0]       dec2ren_valid;
  ren_inst_t                     dec2ren_uop [DECODE_WIDTH];
  logic                          dec_bcast_mispred;
  logic [ROB_IDX_WIDTH-1:0]      dec_bcast_redirect_rob_idx;
  logic                          dec_bcast_redirect_rob_flag;
  logic [DECODE_WIDTH-1:0]       idu_consume_fire;

  // ---- ren -> dispatch / rob / prf ----
  logic                          ren2dec_ready;
  logic                          ren2rob_walking;
  logic [COMMIT_WIDTH-1:0]       ren2prf_reclaim_valid;
  logic [PRF_IDX_WIDTH-1:0]      ren2prf_reclaim_preg [COMMIT_WIDTH];
  logic                          prf2ren_hi_low;
  logic [DECODE_WIDTH:1]         prf2ren_hi_ge;
  xc_vio_req_t                   prf2rob_hi_ovf_vio;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: tb only (core_tb.cpp reads it through core_public.vlt)
  logic [PRF_IDX_WIDTH-1:0]      ren_commit_dest_preg [COMMIT_WIDTH];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [DECODE_WIDTH-1:0]       ren2dis_valid;
  ren_out_uop_t                  ren2dis_uop [DECODE_WIDTH];
  for (genvar i = 0; i < DECODE_WIDTH; i++) begin : g_ren_ftq
    assign ren2dis_ftq_idx[i] = ren2dis_uop[i].ftq_idx;
    assign ren2dis_ftq_off[i] = ren2dis_uop[i].ftq_offset;
  end

  // ---- dispatch -> isu / rob / lsu ----
  logic                          dis2ren_ready;
  dis_rob_uop_t                  dis2rob_uop [DECODE_WIDTH];
  logic [dis_pkg::IQ_NUM*dis_pkg::IQ_PORTS-1:0]                        dis2iss_req_valid;
  logic [dis_pkg::IQ_NUM*dis_pkg::IQ_PORTS*dis_pkg::DIS_ISS_UOP_W-1:0] dis2iss_req_uop;
  logic [DECODE_WIDTH-1:0]       dis2lsu_alloc_req;
  logic [DECODE_WIDTH-1:0]       dis2lsu_ldq_alloc_req;
  logic [5:0]                    dis2lsu_ldq_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dis2lsu_ldq_rob_flag;
  logic [LSU_MDP_BITS-1:0]       dis2lsu_ldq_mdp [DECODE_WIDTH];
  logic [31:0]                   dis2lsu_ldq_pc  [DECODE_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      dis2lsu_ldq_rob_idx [DECODE_WIDTH];
  logic [DECODE_WIDTH-1:0]       dis2lsu_rob_flag;
  logic [ROB_IDX_WIDTH-1:0]      dis2lsu_rob_idx [DECODE_WIDTH];
  logic [LSU_MDP_BITS-1:0]       dis2lsu_stq_mdp [DECODE_WIDTH];
  logic                          dis2lsu_amo_rmw;
  logic [4:0]                    dis2lsu_amo_op;

  // ---- isu -> prf / dispatch ----
  logic [IQ_READY_NUM_WIDTH-1:0] iss2dis_ready_num [dis_pkg::IQ_NUM];
  logic [ISSUE_WIDTH-1:0]        iss2prf_valid;
  isu_uop_t                      iss2prf_uop       [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]            iss2prf_src1_byp  [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]            iss2prf_src2_byp  [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]        iss2prf_src1_lsubyp;
  logic [ISSUE_WIDTH-1:0]        iss2prf_src2_lsubyp;
  logic [ISSUE_WIDTH-1:0]        iss2prf_src3_lsubyp;
  logic [ISSUE_WIDTH-1:0]        iss2prf_src1_wbbyp;
  logic [ISSUE_WIDTH-1:0]        iss2prf_src2_wbbyp;
  logic [LSU_LDU_COUNT-1:0]      iss2prf_spec_mask [ISSUE_WIDTH];
  logic [PRF_IDX_WIDTH-1:0]      iss_awake_wake_preg [MAX_WAKEUP_PORTS];
  logic [MAX_WAKEUP_PORTS-1:0]   iss_awake_wake_valid;
  logic [ALU_NUM-1:0]            iss_awake_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0]      iss_awake_cancel_preg [ALU_NUM];

  // ---- iss_rr_reg -> prf ----
  localparam int N_INT_RD = 2 * ALU_NUM + LSU_AGU_COUNT + LSU_SDU_COUNT;
  localparam int N_AGU_EQ = (LSU_AGU_COUNT > 1) ? (LSU_AGU_COUNT * (LSU_AGU_COUNT - 1) / 2) : 1;
  localparam int N_FP_RD  = 10;
  localparam int N_FP_DUP = 7;
  localparam int FP_WB_D_N = 9;
  localparam int FP_W_BT   = $clog2(FPRF_NUM);
  localparam int FP_WB_WL_BT [FP_WB_D_N] = '{
    WB_ALU_BASE + 2, WB_ALU_BASE + 3,
    WB_FP_BASE + 0, WB_FP_BASE + 1, WB_FP_BASE + 2,
    WB_LD_BASE + 0, WB_LD_BASE + 1, WB_LD_BASE + 2, WB_LD_BASE + 3
  };

  logic [ISSUE_WIDTH-1:0]        rr_raw_valid;
  logic [ISSUE_WIDTH-1:0]        rr_valid;
  isu_uop_t                      rr_uop       [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]            rr_src1_byp  [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]            rr_src2_byp  [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]        rr_src1_lsubyp;
  logic [ISSUE_WIDTH-1:0]        rr_src2_lsubyp;
  logic [ISSUE_WIDTH-1:0]        rr_src3_lsubyp;
  logic [ISSUE_WIDTH-1:0]        rr_src1_wbbyp;
  logic [ISSUE_WIDTH-1:0]        rr_src2_wbbyp;
  logic [N_INT_RD-1:0]           rr_rf_req_valid;
  logic [N_INT_RD-1:0][PRF_BANK_NUM-1:0] rr_bank_oh;
  logic [ALU_NUM-1:0]            rr_pair_eq;
  logic [N_AGU_EQ-1:0]           rr_agu_row_eq;
  logic                          rr_std_eq;
  logic [PRF_BANK_NUM-1:0][N_INT_RD-1:2*ALU_NUM] rr_int_b_uniq;
  logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]          rr_int_pr_p1;
  logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]          rr_int_pr_p2;
  logic [N_FP_RD-1:0]            rr_fp_rf_req_valid;
  logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0] rr_fp_b_valid;
  logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0] rr_fp_b_uniq;
  logic [N_FP_DUP-1:0]           rr_fp_dup_cmp;
  logic [FP_WB_D_N-1:0]          wb_fp_d_valid;
  logic [FP_W_BT-1:0]            wb_fp_d_preg [FP_WB_D_N];
  logic [1:0]                    exu_fpu_due_now_bank  [FPRF_WR_BANK_NUM];
  logic [1:0]                    exu_fpu_due_next_bank [FPRF_WR_BANK_NUM];
  logic [PRF_BANK_NUM-1:0]       exu_f2i_due_now_bank;
  logic [PRF_BANK_NUM-1:0]       exu_f2i_due_next_bank;
  logic                          exu_fdiv_byp_next_v;
  logic [PRF_IDX_WIDTH-1:0]      exu_fdiv_byp_next_preg;
  logic [LDQ_IDX_WIDTH-1:0]      rr_ld_ldq_idx  [LSU_LDU_COUNT];
  logic [ROB_IDX_WIDTH-1:0]      rr_ld_rob_idx  [LSU_LDU_COUNT];
  logic [LSU_LDU_COUNT-1:0]      rr_ld_rob_flag;
  for (genvar k = 0; k < LSU_LDU_COUNT; k++) begin : g_rr_ld
    assign rr_ld_ldq_idx[k]  = rr_uop[IQ_AGU_PORT_BASE + k].ldq_idx;
    assign rr_ld_rob_idx[k]  = rr_uop[IQ_AGU_PORT_BASE + k].rob_idx;
    assign rr_ld_rob_flag[k] = rr_uop[IQ_AGU_PORT_BASE + k].rob_flag;
  end

  // ---- prf -> exu / ftq / isu ----
  logic [5:0]                    ftq_prf_pc_req_ftq_idx    [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]   ftq_prf_pc_req_ftq_offset [FTQ_PRF_PC_PORT_NUM];
  logic [ISSUE_WIDTH-1:0]        prf2iss_rf_cancel;
  logic [ISSUE_WIDTH-1:0]        prf2exe_valid;
  xc_inst_t                      prf2exe_uop [ISSUE_WIDTH];
  logic [CSR_IDX_WIDTH-1:0]      prf2exe_csr_idx;
  logic [PRF_IDX_WIDTH-1:0]      prf_awake_wake_preg [LSU_LOAD_WB_WIDTH];
  logic [LSU_LOAD_WB_WIDTH-1:0]  prf_awake_wake_valid;

  // ---- exu -> prf / rob / csr / lsu / br_redirect ----
  logic [11:0]                   exe2csr_idx;
  logic [1:0]                    exe2csr_wcmd;
  logic [XLEN_BITS-1:0]          exe2csr_wdata;
  logic                          exe2csr_we;
  logic                          exe2iss_div_wb_in2;
  logic                          exe2iss_div_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]      exe2iss_div_wake_preg;
  xc_prf_wb_t                    exe2prf [WB_LANES];
  xc_rob_wb_t                    exu2rob [ROB_WB_WIDTH];
  xc_agu_req_t                   exe2lsu_agu [LSU_AGU_COUNT];
  logic [XLEN_BITS-1:0]          exe2lsu_sdu_req_uop_result    [LSU_SDU_COUNT];
  logic [LSU_SDU_COUNT-1:0]      exe2lsu_sdu_req_uop_rob_flag;
  logic [ROB_IDX_WIDTH-1:0]      exe2lsu_sdu_req_uop_rob_idx   [LSU_SDU_COUNT];
  logic [5:0]                    exe2lsu_sdu_req_uop_stq_idx   [LSU_SDU_COUNT];
  logic [LSU_SDU_COUNT-1:0]      exe2lsu_sdu_req_valid;
  logic [XLEN_BITS-1:0]          exu2id_br_pc;
  logic                          exu2id_br_is_rvc;
  logic                          exu2id_br_taken;
  logic [5:0]                    exu2id_ftq_idx;
  logic [FTQ_OFFSET_WIDTH-1:0]   exu2id_ftq_offset;
  logic                          exu2id_mispred;
  logic [XLEN_BITS-1:0]          exu2id_redirect_pc;
  logic [ROB_IDX_WIDTH-1:0]      exu2id_redirect_rob_idx;
  logic                          exu2id_redirect_rob_flag;

  // ---- csr / rob / dtlb / lsu / glue ----
  logic [XLEN_BITS-1:0]          csr2exe_rdata, csr2front_epc, csr2front_trap_pc;
  logic                          csr2rob_interrupt_req, csr2rob_fs_off;
  logic [2:0]                    csr2exe_frm;
  logic                          csr_status_menvcfg_stce;
  logic [2+HPM_NUM:0]            csr_status_mcounteren, csr_status_scounteren;

  logic [5:0]                    ftq_rob_pc_req_ftq_idx [1];
  logic [FTQ_OFFSET_WIDTH-1:0]   ftq_rob_pc_req_ftq_offset [1];
  logic                          rob2csr_commit, rob2csr_fs_dirty, rob2csr_interrupt_resp;
  logic [4:0]                    rob2csr_fflags;
  logic [3:0]                    rob2csr_retire_cnt;
  logic                          rob2dis_empty, rob2dis_ready, rob2dis_rob_flag, rob2dis_stall;
  logic [ROB_IDX_WIDTH-1:0]      rob2dis_enq_idx;
  logic [ROB_IDX_WIDTH:0]        rob2dis_free;
  logic                          rob_bcast_breakpoint, rob_bcast_ecall, rob_bcast_head_incomplete_valid;
  logic                          rob_bcast_head_valid, rob_bcast_illegal_inst;
  logic                          rob_bcast_page_fault_inst, rob_bcast_page_fault_load, rob_bcast_page_fault_store;
  logic                          rob_bcast_misalign_load, rob_bcast_misalign_store;
  logic [ROB_IDX_WIDTH-1:0]      rob_bcast_head_incomplete_rob_idx, rob_bcast_head_rob_idx;
  logic [ROB_IDX_WIDTH-1:0]      rob_bcast_head_tag_idx;
  logic                          rob_bcast_head_tag_flag;
  logic [XLEN_BITS-1:0]          rob_bcast_trap_val;
  logic [5:0]                    rob_commit_uop_ftq_idx [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_ftq_is_last;
  logic [FTQ_OFFSET_WIDTH-1:0]   rob_commit_uop_ftq_offset [COMMIT_WIDTH];
  logic [6:0]                    rob_commit_uop_func7 [COMMIT_WIDTH];
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_illegal_inst;
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_misalign_load, rob_commit_uop_misalign_store;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: tb only (core_tb.cpp reads it through core_public.vlt)
  logic [COMMIT_WIDTH-1:0]       rob_commit_uop_dest_fp;
  /* verilator lint_on UNUSEDSIGNAL */

  logic [5:0]                    mmu2lsu_resp_entry_idx [LSU_AGU_COUNT];
  logic [PA_BITS-1:0]            mmu2lsu_resp_paddr     [LSU_AGU_COUNT];
  logic [PA_ADJ_W-1:0]           mmu2lsu_resp_paddr_p1  [LSU_AGU_COUNT];
  logic [PA_ADJ_W-1:0]           mmu2lsu_resp_paddr_m1  [LSU_AGU_COUNT];
  logic [LSU_AGU_COUNT-1:0]      mmu2lsu_resp_mmio;
  logic [LSU_AGU_COUNT-1:0]      mmu2lsu_resp_pa_ovf;
  logic [1:0]                    mmu2lsu_resp_result    [LSU_AGU_COUNT];
  logic [LSU_AGU_COUNT-1:0]      mmu2lsu_resp_valid;
  logic [LSU_AGU_COUNT-1:0]      lsu2mmu_req_is_pf;

  logic [5:0]                    lsu2dis_ldq_alloc_idx [DECODE_WIDTH];
  logic [6:0]                    lsu2dis_ldq_free, lsu2dis_stq_free;
  logic [5:0]                    lsu2dis_stq_tail;
  logic                          lsu2dis_stq_tail_flag;
  logic [XLEN_BITS-1:0]          lsu2exe_sta_wb_uop_diag_val [LSU_STA_COUNT];
  logic [LSU_STA_COUNT-1:0]      lsu2exe_sta_wb_uop_page_fault_store;
  logic [LSU_STA_COUNT-1:0]      lsu2exe_sta_wb_uop_misalign_store;
  logic [XLEN_BITS-1:0]          lsu2exe_sta_wb_uop_result [LSU_STA_COUNT];
  logic [ROB_IDX_WIDTH-1:0]      lsu2exe_sta_wb_uop_rob_idx [LSU_STA_COUNT];
  logic [LSU_STA_COUNT-1:0]      lsu2exe_sta_wb_uop_rob_flag;
  logic [LSU_STA_COUNT-1:0]      lsu2exe_sta_wb_valid;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_dest_en;
  logic [PRF_IDX_WIDTH-1:0]      lsu2exe_wb_uop_dest_preg [LSU_LOAD_WB_WIDTH];
  logic [XLEN_BITS-1:0]          lsu2exe_wb_uop_diag_val [LSU_LOAD_WB_WIDTH];
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_page_fault_load;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_page_fault_store;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_misalign_load;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_misalign_store;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_is_w;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_is_h;
  xc_vio_req_t                   lsu2exe_vio_req [LSU_STA_COUNT];
  xc_vio_req_t                   exu2rob_vio [LSU_STA_COUNT];
  logic [LSU_RQ_IDX_WIDTH:0]     lsu2iss_rq_active;
  logic [3:0]                    exe2iss_inflight_loads;
  logic [XLEN_BITS-1:0]          lsu2exe_wb_uop_result [LSU_LOAD_WB_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]      lsu2exe_wb_uop_rob_idx [LSU_LOAD_WB_WIDTH];
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_uop_rob_flag;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2exe_wb_valid;
  logic [5:0]                    lsu2mmu_req_entry_idx [LSU_AGU_COUNT];
  logic [XLEN_BITS-1:0]          lsu2mmu_req_vaddr     [LSU_AGU_COUNT];
  logic [LSU_AGU_COUNT-1:0]      lsu2mmu_req_valid, lsu2mmu_req_is_store;
  logic                          lsu2rob_committed_store_pending;
  // Fast Track 3: direct-L3 bypass from u_lsu to u_prf (bypasses 32-lv lp_wb & s3_fail)
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2prf_byp_valid;
  logic [PRF_IDX_WIDTH-1:0]      lsu2prf_byp_dest_preg [LSU_LOAD_WB_WIDTH];
  logic [XLEN_BITS-1:0]          lsu2prf_byp_result    [LSU_LOAD_WB_WIDTH];
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2prf_byp_is_w;
  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu2prf_byp_is_h;
  logic [3*LSU_LDU_COUNT+1:0]    lsu2iss_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]      lsu2iss_wake_preg [3*LSU_LDU_COUNT+2];
  logic [LSU_LDU_COUNT-1:0]      lsu2iss_l2spec_mask;
  logic [LSU_LDU_COUNT-1:0]      lsu2iss_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0]      lsu2iss_cancel_preg [LSU_LDU_COUNT];

  logic [1:0]                    csr_status_mstatus_mpp;
  logic                          csr_status_mstatus_mprv, csr_status_mstatus_mxr, csr_status_mstatus_sum;
  logic [4:0]                    rob_commit_uop_amo_op [COMMIT_WIDTH];

  // tb only: core_tb prints it in its LSU trace; dispatch takes LDQ entries by ldq_free
  /* verilator lint_off UNUSEDSIGNAL */
  logic [DECODE_WIDTH-1:0]       nc_lsu2dis_ldq_alloc_valid;
  /* verilator lint_on UNUSEDSIGNAL */

`ifdef RVFI
`ifndef SYNTHESIS
  logic [PRF_IDX_WIDTH-1:0]      rvfi_rd_preg  [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]          rvfi_rd_rdata [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]          rvfi_csr_regs [csr_pkg::NREG];
  logic                          rvfi_amo_wr_v;
  logic [ROB_IDX_WIDTH-1:0]      rvfi_amo_rob_idx;
  logic [XLEN_BITS-1:0]          rvfi_amo_wdata;
`endif
`endif

  // ================= ftq_ibuf: FTQ + InstructionBuffer
  ftq_ibuf u_ftq_ibuf (
    .clk(clk), .rst_n(rst_n),
    .br_redirect_ftq_idx(br_redirect_ftq_idx), .br_redirect_ftq_offset(br_redirect_ftq_offset),
    .br_redirect_pc(br_redirect_pc), .br_redirect_mispred(br_redirect_mispred),
    .br_redirect_taken(br_redirect_taken),
    .idu_consume_fire(idu_consume_fire),
    .ftq_prf_pc_req_ftq_idx(ftq_prf_pc_req_ftq_idx),
    .ftq_prf_pc_req_ftq_offset(ftq_prf_pc_req_ftq_offset),
    .ftq_dis_req_ftq_idx(ren2dis_ftq_idx), .ftq_dis_req_ftq_offset(ren2dis_ftq_off),
    .ftq_dis_resp_mdp(ren2dis_uop_mdp), .ftq_dis_resp_pc(ren2dis_uop_pc), .ftq_dis_resp_is_rvc(ren2dis_uop_is_rvc),
    .ftq_rob_pc_req_ftq_idx(ftq_rob_pc_req_ftq_idx),
    .ftq_rob_pc_req_ftq_offset(ftq_rob_pc_req_ftq_offset),
    .rob_bcast_flush(rob_flush_q),
    .rob_flush_now(rob_bcast_flush),
    .rob_commit_uop_ftq_idx(rob_commit_uop_ftq_idx),
    .rob_commit_uop_ftq_is_last(rob_commit_uop_ftq_is_last),
    .rob_commit_uop_ftq_offset(rob_commit_uop_ftq_offset),
    .rob_commit_valid(rob_commit_valid),
    .front2ftq_inst(front2ftq_inst),
    .front2ftq_page_fault_inst(front2ftq_page_fault_inst), .front2ftq_pf_inst_hi(front2ftq_pf_inst_hi),
    .front2ftq_valid(front2ftq_valid), .front2ftq_ftq_idx(front2ftq_ftq_idx),
    .fe2ftq_s0(fe2ftq_s0), .fe2ftq_s2(fe2ftq_s2), .fe2ftq_pd(fe2ftq_pd), .ftq2fe(ftq2fe),
    .ftq_head_out(ftq_head_out),
    .ftq2front_ready(ftq2front_ready), .out_rf_blk(out_rf_blk), .out_rf_type(out_rf_type),
    .ftq2front_fire(ftq2front_fire),
    .ibuf2idu_valid(ibuf2idu_valid), .ibuf2idu_entry(ibuf2idu_entry),
    .ftq_prf_pc_resp_pc(ftq_prf_pc_resp_pc),
    .ftq_prf_pc_resp_pred_taken(ftq_prf_pc_resp_pred_taken),
    .ftq_prf_pc_resp_is_rvc(ftq_prf_pc_resp_is_rvc),
    .ftq_prf_pc_resp_next_pc(ftq_prf_pc_resp_next_pc),
    .ftq_rob_pc_resp_pc(ftq_rob_pc_resp_pc),
    .ftq_rob_pc_resp_is_rvc(ftq_rob_pc_resp_is_rvc),
    .ftq_train_pkt(ftq_train_pkt),
    .ftq_arch_blk(ftq_arch_blk)
`ifndef SYNTHESIS
    ,.ftq_commit_info_resp_pc(ftq_commit_info_resp_pc)
`endif
  );

  // ================= br_redirect + idu
  back_br_redirect u_br_redirect (
    .clk(clk), .rst_n(rst_n), .rob_flush(rob_flush_q),
    .exu_mispred(exu2id_mispred), .exu_redirect_pc(exu2id_redirect_pc),
    .exu_redirect_rob_idx(exu2id_redirect_rob_idx), .exu_redirect_rob_flag(exu2id_redirect_rob_flag),
    .exu_ftq_idx(exu2id_ftq_idx), .exu_ftq_offset(exu2id_ftq_offset),
    .exu_br_pc(exu2id_br_pc), .exu_br_is_rvc(exu2id_br_is_rvc), .exu_br_taken(exu2id_br_taken),
    .mispred(dec_bcast_mispred), .redirect_pc(br_redirect_pc),
    .redirect_rob_idx(dec_bcast_redirect_rob_idx), .redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .ftq_idx(br_redirect_ftq_idx), .ftq_offset(br_redirect_ftq_offset),
    .br_pc(br_redirect_br_pc), .br_is_rvc(br_redirect_is_rvc), .br_taken(br_redirect_taken)
  );
  assign br_redirect_mispred = dec_bcast_mispred;
  assign pmu_branch_mispred = dec_bcast_mispred;
  assign pmu_dispatch_flush = rob_flush_q;

  idu u_idu (
    .ibuf2idu_valid(ibuf2idu_valid), .ibuf2idu_entry(ibuf2idu_entry),
    .ren2dec_ready(ren2dec_ready), .rob_bcast_flush(rob_flush_q), .dec_bcast_mispred(dec_bcast_mispred),
    .dec2ren_valid(dec2ren_valid), .dec2ren_uop(dec2ren_uop), .idu_consume_fire(idu_consume_fire)
  );

  // ================= ren
  ren u_ren (
    .clk(clk), .rst_n(rst_n),
    .dis2ren_ready(dis2ren_ready),
    .dec2ren_valid(dec2ren_valid), .dec2ren_uop(dec2ren_uop),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx), .dec_bcast_mispred(dec_bcast_mispred),
    .rob_bcast_flush(rob_flush_q), .rob_bcast_interrupt(rob_bcast_interrupt || rob_bcast_flush_self),
    .rob_bcast_hi_ovf_flush(rob_hi_ovf_flush_q),
    .rob_commit_uop_illegal_inst(rob_commit_uop_illegal_inst),
    .rob_commit_uop_page_fault_inst(rob_commit_uop_page_fault_inst),
    .rob_commit_uop_page_fault_load(rob_commit_uop_page_fault_load | rob_commit_uop_misalign_load),
    .rob_commit_uop_page_fault_store(rob_commit_uop_page_fault_store | rob_commit_uop_misalign_store),
    .rob_commit_uop_type(rob_commit_uop_type),
    .rob_commit_valid(rob_commit_valid),
    .prf2ren_hi_low(prf2ren_hi_low), .prf2ren_hi_ge(prf2ren_hi_ge),
    .ren2dec_ready(ren2dec_ready), .ren2rob_walking(ren2rob_walking),
    .ren_commit_dest_preg(ren_commit_dest_preg),
    .ren2prf_reclaim_valid(ren2prf_reclaim_valid), .ren2prf_reclaim_preg(ren2prf_reclaim_preg),
    .ren2dis_valid(ren2dis_valid), .ren2dis_uop(ren2dis_uop)
  );

  // ================= dispatch
  dispatch u_dis (
    .clk(clk), .rst_n(rst_n),
    .dec_bcast_mispred(dec_bcast_mispred),
    .iss2dis_ready_num(iss2dis_ready_num),
    .iss_awake_wake_preg(iss_awake_wake_preg), .iss_awake_wake_valid(iss_awake_wake_valid),
    .iss_awake_cancel_valid(iss_awake_cancel_valid), .iss_awake_cancel_preg(iss_awake_cancel_preg),
    .lsu2iss_wake_valid(lsu2iss_wake_valid), .lsu2iss_wake_preg(lsu2iss_wake_preg),
    .lsu2iss_cancel_valid(lsu2iss_cancel_valid), .lsu2iss_cancel_preg(lsu2iss_cancel_preg),
    .lsu2dis_ldq_alloc_idx(lsu2dis_ldq_alloc_idx),
    .lsu2dis_ldq_free(lsu2dis_ldq_free), .lsu2dis_stq_free(lsu2dis_stq_free),
    .lsu2dis_stq_tail(lsu2dis_stq_tail), .lsu2dis_stq_tail_flag(lsu2dis_stq_tail_flag),
    .ren2dis_valid(ren2dis_valid), .ren2dis_uop(ren2dis_uop),
    .ren2dis_uop_mdp(ren2dis_uop_mdp), .ren2dis_uop_pc(ren2dis_uop_pc), .ren2dis_uop_is_rvc(ren2dis_uop_is_rvc),
    .rob2dis_empty(rob2dis_empty), .rob2dis_enq_idx(rob2dis_enq_idx), .rob2dis_free(rob2dis_free),
    .rob2dis_ready(rob2dis_ready), .rob2dis_rob_flag(rob2dis_rob_flag), .rob2dis_stall(rob2dis_stall),
    .rob_bcast_flush(rob_flush_q),
    .csr2rob_fs_off(csr2rob_fs_off),
    .dis2ren_ready(dis2ren_ready), .pmu_slot_valid(pmu_slot_valid),
    .dis2rob_dis_fire(dis2rob_dis_fire), .dis2rob_uop(dis2rob_uop),
    .dis2iss_req_valid(dis2iss_req_valid), .dis2iss_req_uop(dis2iss_req_uop),
    .dis2lsu_alloc_req(dis2lsu_alloc_req), .dis2lsu_rob_idx(dis2lsu_rob_idx), .dis2lsu_rob_flag(dis2lsu_rob_flag),
    .dis2lsu_stq_mdp(dis2lsu_stq_mdp),
    .dis2lsu_amo_rmw(dis2lsu_amo_rmw), .dis2lsu_amo_op(dis2lsu_amo_op),
    .dis2lsu_ldq_alloc_req(dis2lsu_ldq_alloc_req), .dis2lsu_ldq_idx(dis2lsu_ldq_idx),
    .dis2lsu_ldq_rob_idx(dis2lsu_ldq_rob_idx), .dis2lsu_ldq_rob_flag(dis2lsu_ldq_rob_flag),
    .dis2lsu_ldq_mdp(dis2lsu_ldq_mdp), .dis2lsu_ldq_pc(dis2lsu_ldq_pc)
  );

  // ================= isu
  isu u_isu (
    .clk(clk), .rst_n(rst_n),
    .lsu2iss_wake_valid(lsu2iss_wake_valid), .lsu2iss_wake_preg(lsu2iss_wake_preg),
    .lsu2iss_l2spec_mask(lsu2iss_l2spec_mask),
    .lsu2iss_cancel_valid(lsu2iss_cancel_valid), .lsu2iss_cancel_preg(lsu2iss_cancel_preg),
    .lsu2iss_rq_active(lsu2iss_rq_active),
    .dis2iss_req_valid(dis2iss_req_valid), .dis2iss_req_uop(dis2iss_req_uop),
    .exe2iss_div_wb_in2(exe2iss_div_wb_in2),
    .exe2iss_div_wake_valid(exe2iss_div_wake_valid), .exe2iss_div_wake_preg(exe2iss_div_wake_preg),
    .exe2iss_inflight_loads(exe2iss_inflight_loads),
    .dec_bcast_mispred(dec_bcast_mispred),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .dec_bcast_redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .prf_awake_wake_preg(prf_awake_wake_preg), .prf_awake_wake_valid(prf_awake_wake_valid),
    .prf2iss_rf_cancel(prf2iss_rf_cancel),
    .rob_bcast_flush(rob_flush_q),
    .rob_bcast_head_incomplete_valid(rob_bcast_head_incomplete_valid),
    .rob_bcast_head_incomplete_rob_idx(rob_bcast_head_incomplete_rob_idx),
    .iss2dis_ready_num(iss2dis_ready_num),
    .iss2prf_valid(iss2prf_valid), .iss2prf_uop(iss2prf_uop),
    .iss2prf_src1_byp(iss2prf_src1_byp), .iss2prf_src2_byp(iss2prf_src2_byp),
    .iss2prf_src1_lsubyp(iss2prf_src1_lsubyp), .iss2prf_src2_lsubyp(iss2prf_src2_lsubyp),
    .iss2prf_src3_lsubyp(iss2prf_src3_lsubyp),
    .iss2prf_src1_wbbyp(iss2prf_src1_wbbyp), .iss2prf_src2_wbbyp(iss2prf_src2_wbbyp),
    .iss2prf_spec_mask(iss2prf_spec_mask),
    .iss_awake_wake_valid(iss_awake_wake_valid), .iss_awake_wake_preg(iss_awake_wake_preg),
    .iss_awake_cancel_valid(iss_awake_cancel_valid), .iss_awake_cancel_preg(iss_awake_cancel_preg)
  );

  // ================= iss_rr_reg
  for (genvar k = 0; k < FP_WB_D_N; k++) begin : g_wb_fp_d
    localparam int L = FP_WB_WL_BT[k];
    // Zero ttg_rob_younger: iss_valid==0 whenever flush||mispred, so wb_killed is dead on valid ISS uops!
    assign wb_fp_d_valid[k] = exe2prf[L].valid && exe2prf[L].dest_en && exe2prf[L].dest_preg[PRF_IDX_WIDTH-1];
    assign wb_fp_d_preg[k]  = exe2prf[L].dest_preg[FP_W_BT-1:0];
  end

  iss_rr_reg u_iss_rr (
    .clk(clk), .rst_n(rst_n),
    .flush(rob_flush_q), .mispred(dec_bcast_mispred),
    .dec_rob_idx(dec_bcast_redirect_rob_idx), .dec_rob_flag(dec_bcast_redirect_rob_flag),
    .cancel_valid(lsu2iss_cancel_valid),
    .iss_valid(iss2prf_valid), .iss_uop(iss2prf_uop),
    .iss_src1_byp(iss2prf_src1_byp), .iss_src2_byp(iss2prf_src2_byp),
    .iss_src1_lsubyp(iss2prf_src1_lsubyp), .iss_src2_lsubyp(iss2prf_src2_lsubyp),
    .iss_src3_lsubyp(iss2prf_src3_lsubyp),
    .iss_src1_wbbyp(iss2prf_src1_wbbyp), .iss_src2_wbbyp(iss2prf_src2_wbbyp),
    .iss_spec_mask(iss2prf_spec_mask),
    .wb_fp_d_valid(wb_fp_d_valid), .wb_fp_d_preg(wb_fp_d_preg),
    .fdiv_byp_next_v(exu_fdiv_byp_next_v), .fdiv_byp_next_preg(exu_fdiv_byp_next_preg[FP_W_BT-1:0]),
    .rr_raw_valid(rr_raw_valid), .rr_valid(rr_valid), .rr_uop(rr_uop),
    .rr_src1_byp(rr_src1_byp), .rr_src2_byp(rr_src2_byp),
    .rr_src1_lsubyp(rr_src1_lsubyp), .rr_src2_lsubyp(rr_src2_lsubyp),
    .rr_src3_lsubyp(rr_src3_lsubyp),
    .rr_src1_wbbyp(rr_src1_wbbyp), .rr_src2_wbbyp(rr_src2_wbbyp),
    .rr_rf_req_valid(rr_rf_req_valid), .rr_bank_oh(rr_bank_oh),
    .rr_pair_eq(rr_pair_eq),
    .rr_agu_row_eq(rr_agu_row_eq), .rr_std_eq(rr_std_eq),
    .rr_int_b_uniq(rr_int_b_uniq), .rr_int_pr_p1(rr_int_pr_p1), .rr_int_pr_p2(rr_int_pr_p2),
    .rr_fp_rf_req_valid(rr_fp_rf_req_valid),
    .rr_fp_b_valid(rr_fp_b_valid), .rr_fp_b_uniq(rr_fp_b_uniq),
    .rr_fp_dup_cmp(rr_fp_dup_cmp)
  );

  // ================= prf
  prf #(.USE_SEP_WB_BOX(1'b1)) u_prf (
    .clk(clk), .rst_n(rst_n),
    .lsu_byp_valid(lsu2prf_byp_valid), .lsu_byp_dest_preg(lsu2prf_byp_dest_preg),
    .lsu_byp_result(lsu2prf_byp_result), .lsu_byp_is_w(lsu2prf_byp_is_w), .lsu_byp_is_h(lsu2prf_byp_is_h),
    .lsu_wb_is_w(lsu2exe_wb_uop_is_w), .lsu_wb_is_h(lsu2exe_wb_uop_is_h),
    .exe2prf(exe2prf),
    .dec_bcast_mispred(dec_bcast_mispred),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .dec_bcast_redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .iss2prf_raw_valid(rr_raw_valid),
    .iss2prf_valid(rr_valid), .iss2prf_uop(rr_uop),
    .iss2prf_src1_byp(rr_src1_byp), .iss2prf_src2_byp(rr_src2_byp),
    .iss2prf_src1_lsubyp(rr_src1_lsubyp), .iss2prf_src2_lsubyp(rr_src2_lsubyp),
    .iss2prf_src3_lsubyp(rr_src3_lsubyp),
    .iss2prf_src1_wbbyp(rr_src1_wbbyp), .iss2prf_src2_wbbyp(rr_src2_wbbyp),
    .iss2prf_rf_req_valid(rr_rf_req_valid), .iss2prf_bank_oh(rr_bank_oh),
    .iss2prf_pair_eq(rr_pair_eq),
    .iss2prf_agu_row_eq(rr_agu_row_eq), .iss2prf_std_eq(rr_std_eq),
    .iss2prf_int_b_uniq(rr_int_b_uniq), .iss2prf_int_pr_p1(rr_int_pr_p1), .iss2prf_int_pr_p2(rr_int_pr_p2),
    .iss2prf_fp_rf_req_valid(rr_fp_rf_req_valid),
    .iss2prf_fp_b_valid(rr_fp_b_valid), .iss2prf_fp_b_uniq(rr_fp_b_uniq),
    .iss2prf_fp_dup_cmp(rr_fp_dup_cmp),
    .exu2prf_fdiv_byp_next_v(exu_fdiv_byp_next_v),
    .exu2prf_fdiv_byp_next_preg(exu_fdiv_byp_next_preg),
    .ftq_prf_pc_resp_next_pc(ftq_prf_pc_resp_next_pc),
    .ftq_prf_pc_resp_pc(ftq_prf_pc_resp_pc),
    .ftq_prf_pc_resp_pred_taken(ftq_prf_pc_resp_pred_taken),
    .ftq_prf_pc_resp_is_rvc(ftq_prf_pc_resp_is_rvc),
    .rob_bcast_flush(rob_flush_q),
    .rob_flush_keep_head(rob_flush_keep_head_q),
    .rob_flush_head_idx(rob_flush_head_idx_q),
    .rob_flush_head_flag(rob_flush_head_flag_q),
    .rob_head_tag_idx(rob_bcast_head_tag_idx),
    .rob_head_tag_flag(rob_bcast_head_tag_flag),
    .ren2prf_reclaim_valid(ren2prf_reclaim_valid),
    .ren2prf_reclaim_preg(ren2prf_reclaim_preg),
    .ftq_prf_pc_req_ftq_idx(ftq_prf_pc_req_ftq_idx),
    .ftq_prf_pc_req_ftq_offset(ftq_prf_pc_req_ftq_offset),
    .prf_awake_wake_valid(prf_awake_wake_valid), .prf_awake_wake_preg(prf_awake_wake_preg),
    .prf2iss_rf_cancel(prf2iss_rf_cancel),
    .prf2ren_hi_low(prf2ren_hi_low), .prf2ren_hi_ge(prf2ren_hi_ge),
    .prf2rob_hi_ovf_vio(prf2rob_hi_ovf_vio),
    .prf2exe_valid(prf2exe_valid), .prf2exe_uop(prf2exe_uop), .prf2exe_csr_idx(prf2exe_csr_idx)
`ifdef RVFI
`ifndef SYNTHESIS
    ,
    .rvfi_rd_preg(rvfi_rd_preg), .rvfi_rd_rdata(rvfi_rd_rdata)
`endif
`endif
  );

  // ================= exu
  exu u_exu (
    .clk(clk), .rst_n(rst_n),
    .csr2exe_rdata(csr2exe_rdata), .csr2exe_frm(csr2exe_frm),
    .dec_bcast_mispred(dec_bcast_mispred),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .dec_bcast_redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .lsu2exe_sta_wb_uop_diag_val(lsu2exe_sta_wb_uop_diag_val),
    .lsu2exe_sta_wb_uop_page_fault_store(lsu2exe_sta_wb_uop_page_fault_store),
    .lsu2exe_sta_wb_uop_misalign_store(lsu2exe_sta_wb_uop_misalign_store),
    .lsu2exe_sta_wb_uop_result(lsu2exe_sta_wb_uop_result),
    .lsu2exe_sta_wb_uop_rob_idx(lsu2exe_sta_wb_uop_rob_idx),
    .lsu2exe_sta_wb_uop_rob_flag(lsu2exe_sta_wb_uop_rob_flag),
    .lsu2exe_sta_wb_valid(lsu2exe_sta_wb_valid),
    .lsu2exe_wb_uop_dest_en(lsu2exe_wb_uop_dest_en),
    .lsu2exe_wb_uop_dest_preg(lsu2exe_wb_uop_dest_preg),
    .lsu2exe_wb_uop_diag_val(lsu2exe_wb_uop_diag_val),
    .lsu2exe_wb_uop_page_fault_load(lsu2exe_wb_uop_page_fault_load),
    .lsu2exe_wb_uop_page_fault_store(lsu2exe_wb_uop_page_fault_store),
    .lsu2exe_wb_uop_misalign_load(lsu2exe_wb_uop_misalign_load),
    .lsu2exe_wb_uop_misalign_store(lsu2exe_wb_uop_misalign_store),
    .lsu2exe_wb_uop_is_w(lsu2exe_wb_uop_is_w),
    .lsu2exe_wb_uop_is_h(lsu2exe_wb_uop_is_h),
    .lsu2exe_wb_uop_result(lsu2exe_wb_uop_result),
    .lsu2exe_wb_uop_rob_idx(lsu2exe_wb_uop_rob_idx),
    .lsu2exe_wb_uop_rob_flag(lsu2exe_wb_uop_rob_flag),
    .lsu2exe_wb_valid(lsu2exe_wb_valid),
    .lsu2exe_vio_req(lsu2exe_vio_req),
    .prf2exe_valid(prf2exe_valid), .prf2exe_uop(prf2exe_uop), .prf2exe_csr_idx(prf2exe_csr_idx),
    .rob_bcast_flush(rob_flush_q),
    .exe2csr_we(exe2csr_we), .exe2csr_idx(exe2csr_idx),
    .exe2csr_wdata(exe2csr_wdata), .exe2csr_wcmd(exe2csr_wcmd),
    .exe2iss_div_wb_in2(exe2iss_div_wb_in2),
    .exe2iss_div_wake_valid(exe2iss_div_wake_valid), .exe2iss_div_wake_preg(exe2iss_div_wake_preg),
    .exe2prf(exe2prf), .exu2rob(exu2rob), .exu2rob_vio(exu2rob_vio),
    .exe2lsu_agu(exe2lsu_agu),
    .exe2lsu_sdu_req_valid(exe2lsu_sdu_req_valid),
    .exe2lsu_sdu_req_uop_result(exe2lsu_sdu_req_uop_result),
    .exe2lsu_sdu_req_uop_rob_idx(exe2lsu_sdu_req_uop_rob_idx),
    .exe2lsu_sdu_req_uop_rob_flag(exe2lsu_sdu_req_uop_rob_flag),
    .exe2lsu_sdu_req_uop_stq_idx(exe2lsu_sdu_req_uop_stq_idx),
    .exu2id_mispred(exu2id_mispred), .exu2id_redirect_pc(exu2id_redirect_pc),
    .exu2id_redirect_rob_idx(exu2id_redirect_rob_idx), .exu2id_redirect_rob_flag(exu2id_redirect_rob_flag),
    .exu2id_ftq_idx(exu2id_ftq_idx), .exu2id_ftq_offset(exu2id_ftq_offset),
    .exu2id_br_pc(exu2id_br_pc), .exu2id_br_is_rvc(exu2id_br_is_rvc), .exu2id_br_taken(exu2id_br_taken),
    .exu_fpu_due_now_bank(exu_fpu_due_now_bank), .exu_fpu_due_next_bank(exu_fpu_due_next_bank),
    .exu_f2i_due_now_bank(exu_f2i_due_now_bank), .exu_f2i_due_next_bank(exu_f2i_due_next_bank),
    .exu_fdiv_byp_next_v(exu_fdiv_byp_next_v), .exu_fdiv_byp_next_preg(exu_fdiv_byp_next_preg)
  );

  // ================= csr
  csr u_csr (
    .clk(clk), .rst_n(rst_n),
    .exe2csr_idx(exe2csr_idx), .exe2csr_wcmd(exe2csr_wcmd),
    .exe2csr_wdata(exe2csr_wdata), .exe2csr_we(exe2csr_we),
    .rob2csr_commit(rob2csr_commit), .rob2csr_fflags(rob2csr_fflags),
    .rob2csr_fs_dirty(rob2csr_fs_dirty), .rob2csr_interrupt_resp(rob2csr_interrupt_resp),
    .rob2csr_retire_cnt(rob2csr_retire_cnt), .clint_mtime(clint_mtime), .hpm_ev_inc(hpm_ev_inc),
    .rob_bcast_flush(rob_bcast_flush),
    .rob_bcast_breakpoint(rob_bcast_breakpoint), .rob_bcast_ecall(rob_bcast_ecall),
    .rob_bcast_illegal_inst(rob_bcast_illegal_inst), .rob_bcast_mret(rob_bcast_mret),
    .rob_bcast_page_fault_inst(rob_bcast_page_fault_inst),
    .rob_bcast_page_fault_load(rob_bcast_page_fault_load),
    .rob_bcast_page_fault_store(rob_bcast_page_fault_store),
    .rob_bcast_misalign_load(rob_bcast_misalign_load),
    .rob_bcast_misalign_store(rob_bcast_misalign_store),
    .rob_bcast_pc(rob_bcast_pc), .rob_bcast_sret(rob_bcast_sret), .rob_bcast_trap_val(rob_bcast_trap_val),
    .interrupt_inject_software_irq_pending(interrupt_inject_software_irq_pending),
    .interrupt_inject_software_irq_pending_valid(interrupt_inject_software_irq_pending_valid),
    .interrupt_inject_external_irq_pending(interrupt_inject_external_irq_pending),
    .interrupt_inject_external_irq_pending_valid(interrupt_inject_external_irq_pending_valid),
    .interrupt_inject_supervisor_external_irq_pending(interrupt_inject_supervisor_external_irq_pending),
    .interrupt_inject_supervisor_external_irq_pending_valid(interrupt_inject_supervisor_external_irq_pending_valid),
    .interrupt_inject_timer_irq_pending(interrupt_inject_timer_irq_pending),
    .interrupt_inject_timer_irq_pending_valid(interrupt_inject_timer_irq_pending_valid),
    .csr2exe_rdata(csr2exe_rdata), .csr2exe_frm(csr2exe_frm),
    .csr2rob_interrupt_req(csr2rob_interrupt_req), .csr2rob_fs_off(csr2rob_fs_off),
    .csr2front_epc(csr2front_epc), .csr2front_trap_pc(csr2front_trap_pc),
    .csr_status_sstatus(csr_status_sstatus), .csr_status_mstatus(csr_status_mstatus),
    .csr_status_satp(csr_status_satp), .csr_status_privilege(csr_status_privilege),
    .csr_status_menvcfg_stce(csr_status_menvcfg_stce),
    .csr_status_mcounteren(csr_status_mcounteren),
    .csr_status_scounteren(csr_status_scounteren)
`ifdef RVFI
`ifndef SYNTHESIS
    ,
    .rvfi_csr_regs(rvfi_csr_regs)
`endif
`endif
  );

  // ================= FLUSH_REG
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rob_flush_q           <= 1'b0;
      rob_exc_q             <= 1'b0;
      rob_fence_q           <= 1'b0;
      rob_fence_i_q         <= 1'b0;
      rob_flush_keep_head_q <= 1'b0;
      rob_flush_head_idx_q  <= '0;
      rob_flush_head_flag_q <= 1'b0;
      rob_hi_ovf_seen_q     <= 1'b0;
      rob_hi_ovf_flush_q    <= 1'b0;
    end else begin
      rob_flush_q           <= rob_bcast_flush;
      rob_exc_q             <= rob_bcast_exception;
      rob_fence_q           <= rob_fence_raw;
      rob_fence_i_q         <= rob_fence_i_raw;
      rob_flush_keep_head_q <= rob_bcast_flush && !rob_bcast_exception &&
                               !rob_bcast_interrupt && !rob_bcast_flush_self;
      rob_flush_head_idx_q  <= rob_bcast_head_tag_idx;
      rob_flush_head_flag_q <= rob_bcast_head_tag_flag;
      rob_hi_ovf_flush_q    <= rob_bcast_flush && rob_bcast_flush_self && rob_hi_ovf_seen_q;
      rob_hi_ovf_seen_q     <= rob_bcast_flush ? 1'b0 : (rob_hi_ovf_seen_q || prf2rob_hi_ovf_vio.valid);
    end
  end
  assign rob_bcast_fence   = rob_fence_q;
  assign rob_bcast_fence_i = rob_fence_i_q;

  // In-flight loads between IQ_MEM and L1 AGU (RR stage + EX AGU stage, pure FF-derived)
  always_comb begin
    exe2iss_inflight_loads = 4'd0;
    for (int p = IQ_AGU_PORT_BASE; p < IQ_AGU_PORT_BASE + LSU_AGU_COUNT; p++)
      if (rr_raw_valid[p] && rr_uop[p].op == dis_pkg::UOP_LOAD) exe2iss_inflight_loads = exe2iss_inflight_loads + 4'd1;
    for (int a = 0; a < LSU_AGU_COUNT; a++) begin
      if (exe2lsu_agu[a].valid && exe2lsu_agu[a].op == dis_pkg::UOP_LOAD)
        exe2iss_inflight_loads = exe2iss_inflight_loads + 4'd1;
    end
  end

  // ================= rob
  rob u_rob (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr), .sram_cfg(sram_cfg),
    .csr2rob_interrupt_req(csr2rob_interrupt_req), .csr2rob_fs_off(csr2rob_fs_off),
    .csr_status_privilege(csr_status_privilege),
    .csr_status_mstatus_tvm(csr_status_mstatus[csr_pkg::MSTATUS_TVM]),
    .csr_status_mstatus_tw(csr_status_mstatus[csr_pkg::MSTATUS_TW]),
    .csr_status_mstatus_tsr(csr_status_mstatus[csr_pkg::MSTATUS_TSR]),
    .csr_status_menvcfg_stce(csr_status_menvcfg_stce),
    .csr_status_mcounteren(csr_status_mcounteren),
    .csr_status_scounteren(csr_status_scounteren),
    .dis2rob_dis_fire(dis2rob_dis_fire), .dis2rob_uop(dis2rob_uop),
    .exu2rob(exu2rob), .exu2rob_vio(exu2rob_vio), .prf2rob_hi_ovf_vio(prf2rob_hi_ovf_vio),
    .dec_bcast_mispred(dec_bcast_mispred), .ren2rob_walking(ren2rob_walking),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .lsu2rob_committed_store_pending(lsu2rob_committed_store_pending),
    .ftq_rob_pc_resp_pc(ftq_rob_pc_resp_pc),
    .ftq_rob_pc_resp_is_rvc(ftq_rob_pc_resp_is_rvc),
    .ftq_head(ftq_head_out),
    .rob2dis_stall(rob2dis_stall), .rob2dis_empty(rob2dis_empty), .rob2dis_ready(rob2dis_ready),
    .rob2dis_enq_idx(rob2dis_enq_idx), .rob2dis_free(rob2dis_free), .rob2dis_rob_flag(rob2dis_rob_flag),
    .rob2csr_commit(rob2csr_commit), .rob2csr_fflags(rob2csr_fflags),
    .rob2csr_fs_dirty(rob2csr_fs_dirty), .rob2csr_interrupt_resp(rob2csr_interrupt_resp),
    .rob2csr_retire_cnt(rob2csr_retire_cnt),
    .rob_commit_valid(rob_commit_valid),
    .rob_commit_uop_dest_areg(rob_commit_uop_dest_areg),
    .rob_commit_uop_dest_fp(rob_commit_uop_dest_fp),
    .rob_commit_uop_ftq_idx(rob_commit_uop_ftq_idx),
    .rob_commit_uop_ftq_offset(rob_commit_uop_ftq_offset),
    .rob_commit_uop_ftq_is_last(rob_commit_uop_ftq_is_last),
    .rob_commit_uop_dest_en(rob_commit_uop_dest_en),
    .rob_commit_uop_func7(rob_commit_uop_func7),
    .rob_commit_uop_rob_idx(rob_commit_uop_rob_idx),
    .rob_commit_uop_rob_flag(rob_commit_uop_rob_flag),
    .rob_commit_uop_stq_idx(rob_commit_uop_stq_idx),
    .rob_commit_uop_stq_flag(rob_commit_uop_stq_flag),
    .rob_commit_uop_page_fault_inst(rob_commit_uop_page_fault_inst),
    .rob_commit_uop_page_fault_load(rob_commit_uop_page_fault_load),
    .rob_commit_uop_page_fault_store(rob_commit_uop_page_fault_store),
    .rob_commit_uop_misalign_load(rob_commit_uop_misalign_load),
    .rob_commit_uop_misalign_store(rob_commit_uop_misalign_store),
    .rob_commit_uop_illegal_inst(rob_commit_uop_illegal_inst),
    .rob_commit_uop_type(rob_commit_uop_type),
    .rob_bcast_flush(rob_bcast_flush), .flush_pend(rob_flush_q),
    .rob_bcast_mret(rob_bcast_mret), .rob_bcast_sret(rob_bcast_sret),
    .rob_bcast_ecall(rob_bcast_ecall), .rob_bcast_breakpoint(rob_bcast_breakpoint),
    .rob_bcast_exception(rob_bcast_exception),
    .rob_bcast_fence(rob_fence_raw), .rob_bcast_fence_i(rob_fence_i_raw),
    .rob_bcast_page_fault_inst(rob_bcast_page_fault_inst),
    .rob_bcast_page_fault_load(rob_bcast_page_fault_load),
    .rob_bcast_page_fault_store(rob_bcast_page_fault_store),
    .rob_bcast_misalign_load(rob_bcast_misalign_load),
    .rob_bcast_misalign_store(rob_bcast_misalign_store),
    .rob_bcast_illegal_inst(rob_bcast_illegal_inst), .rob_bcast_interrupt(rob_bcast_interrupt),
    .rob_bcast_flush_self(rob_bcast_flush_self),
    .rob_bcast_trap_val(rob_bcast_trap_val),
    .rob_bcast_pc(rob_bcast_pc),
    .rob_bcast_head_rob_idx(rob_bcast_head_rob_idx), .rob_bcast_head_valid(rob_bcast_head_valid),
    .rob_bcast_head_tag_idx(rob_bcast_head_tag_idx), .rob_bcast_head_tag_flag(rob_bcast_head_tag_flag),
    .rob_bcast_head_incomplete_rob_idx(rob_bcast_head_incomplete_rob_idx),
    .rob_bcast_head_incomplete_valid(rob_bcast_head_incomplete_valid),
    .ftq_rob_pc_req_ftq_idx(ftq_rob_pc_req_ftq_idx),
    .ftq_rob_pc_req_ftq_offset(ftq_rob_pc_req_ftq_offset)
  );

  // ================= dtlb
  tlb_mmu u_dtlb (
    .clk(clk), .rst_n(rst_n),
    .csr_status_privilege(csr_status_privilege), .csr_status_satp(csr_status_satp),
    .csr_status_mstatus_mpp(csr_status_mstatus_mpp), .csr_status_mstatus_mprv(csr_status_mstatus_mprv),
    .csr_status_mstatus_mxr(csr_status_mstatus_mxr), .csr_status_mstatus_sum(csr_status_mstatus_sum),
    .dec_bcast_mispred(dec_bcast_mispred),
    .req_entry_idx(lsu2mmu_req_entry_idx), .req_vaddr(lsu2mmu_req_vaddr),
    .req_valid(lsu2mmu_req_valid), .req_is_store(lsu2mmu_req_is_store),
    .req_is_pf(lsu2mmu_req_is_pf),
    .rob_bcast_fence(rob_fence_q), .rob_bcast_flush(rob_flush_q),
    .ptw_walk_req_ready(ptw_walk_req_ready), .ptw_walk_resp_fault(ptw_walk_resp_fault),
    .ptw_walk_resp_leaf_level(ptw_walk_resp_leaf_level), .ptw_walk_resp_leaf_perm(ptw_walk_resp_leaf_perm),
    .ptw_walk_resp_leaf_ppn(ptw_walk_resp_leaf_ppn), .ptw_walk_resp_valid(ptw_walk_resp_valid),
    .ptw_walk_resp_vpn(ptw_walk_resp_vpn),
    .resp_valid(mmu2lsu_resp_valid), .resp_result(mmu2lsu_resp_result),
    .resp_paddr(mmu2lsu_resp_paddr), .resp_paddr_p1(mmu2lsu_resp_paddr_p1), .resp_paddr_m1(mmu2lsu_resp_paddr_m1),
    .resp_mmio(mmu2lsu_resp_mmio), .resp_pa_ovf(mmu2lsu_resp_pa_ovf),
    .resp_entry_idx(mmu2lsu_resp_entry_idx),
    .ptw_walk_req_valid(ptw_walk_req_valid), .ptw_walk_req_vpn(ptw_walk_req_vpn),
    .ptw_walk_req_root_ppn(ptw_walk_req_root_ppn), .ptw_walk_resp_consumed(ptw_walk_resp_consumed),
    .ptw_walk_flush(ptw_walk_flush)
  );

  // ================= lsu
  lsu u_lsu (
    .clk(clk), .rst_n(rst_n),
    .dis2lsu_alloc_req(dis2lsu_alloc_req), .dis2lsu_ldq_alloc_req(dis2lsu_ldq_alloc_req),
    .dis2lsu_ldq_idx(dis2lsu_ldq_idx), .dis2lsu_ldq_rob_flag(dis2lsu_ldq_rob_flag),
    .dis2lsu_ldq_mdp(dis2lsu_ldq_mdp), .dis2lsu_ldq_pc(dis2lsu_ldq_pc),
    .dis2lsu_ldq_rob_idx(dis2lsu_ldq_rob_idx), .dis2lsu_rob_flag(dis2lsu_rob_flag), .dis2lsu_rob_idx(dis2lsu_rob_idx),
    .dis2lsu_stq_mdp(dis2lsu_stq_mdp),
    .dis2lsu_amo_rmw(dis2lsu_amo_rmw), .dis2lsu_amo_op(dis2lsu_amo_op),
    .mmu2lsu_resp_entry_idx(mmu2lsu_resp_entry_idx), .mmu2lsu_resp_paddr(mmu2lsu_resp_paddr),
    .mmu2lsu_resp_paddr_p1(mmu2lsu_resp_paddr_p1), .mmu2lsu_resp_paddr_m1(mmu2lsu_resp_paddr_m1),
    .mmu2lsu_resp_mmio(mmu2lsu_resp_mmio), .mmu2lsu_resp_pa_ovf(mmu2lsu_resp_pa_ovf),
    .mmu2lsu_resp_result(mmu2lsu_resp_result), .mmu2lsu_resp_valid(mmu2lsu_resp_valid),
    .exe2lsu_agu(exe2lsu_agu),
    .rr_ld_ldq_idx(rr_ld_ldq_idx), .rr_ld_rob_idx(rr_ld_rob_idx), .rr_ld_rob_flag(rr_ld_rob_flag),
    .exe2lsu_sdu_req_uop_result(exe2lsu_sdu_req_uop_result),
    .exe2lsu_sdu_req_uop_rob_flag(exe2lsu_sdu_req_uop_rob_flag),
    .exe2lsu_sdu_req_uop_rob_idx(exe2lsu_sdu_req_uop_rob_idx),
    .exe2lsu_sdu_req_uop_stq_idx(exe2lsu_sdu_req_uop_stq_idx),
    .exe2lsu_sdu_req_valid(exe2lsu_sdu_req_valid),
    .exu_fpu_due_now_bank(exu_fpu_due_now_bank),
    .exu_fpu_due_next_bank(exu_fpu_due_next_bank),
    .exu_f2i_due_now_bank(exu_f2i_due_now_bank),
    .exu_f2i_due_next_bank(exu_f2i_due_next_bank),
    .rob_commit_uop_amo_op(rob_commit_uop_amo_op),
    .dec_bcast_mispred(dec_bcast_mispred),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .dec_bcast_redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .rob_bcast_flush(rob_flush_q), .rob_bcast_exception(rob_exc_q), .rob_flush_now(rob_bcast_flush),
    .rob_bcast_head_incomplete_rob_idx(rob_bcast_head_incomplete_rob_idx),
    .rob_bcast_head_incomplete_valid(rob_bcast_head_incomplete_valid),
    .rob_bcast_head_rob_idx(rob_bcast_head_rob_idx), .rob_bcast_head_valid(rob_bcast_head_valid),
    .rob_commit_uop_stq_idx(rob_commit_uop_stq_idx),
    .rob_commit_uop_rob_idx(rob_commit_uop_rob_idx),
    .rob_commit_uop_rob_flag(rob_commit_uop_rob_flag),
    .rob_commit_uop_type(rob_commit_uop_type),
    .rob_commit_valid(rob_commit_valid),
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
    .eff_asid(((csr_status_privilege == 2'd3) && csr_status_mstatus[17])
              ? ((csr_status_mstatus[12:11] == 2'd3 || csr_status_satp[63:60] != 4'd8) ? 16'd0 : csr_status_satp[59:44])
              : ((csr_status_privilege == 2'd3 || csr_status_satp[63:60] != 4'd8) ? 16'd0 : csr_status_satp[59:44])),
    .dcache2lsu_load_retry_busy(dcache2lsu_load_retry_busy),
    .dcache2lsu_store_retry_busy(dcache2lsu_store_retry_busy),
    .dcache2lsu_mshr_fill(dcache2lsu_mshr_fill), .dcache2lsu_mshr_fill_line(dcache2lsu_mshr_fill_line),
    .dcache2lsu_store_resps_replay(dcache2lsu_store_resps_replay),
    .dcache2lsu_store_resps_req_id(dcache2lsu_store_resps_req_id),
    .dcache2lsu_store_resps_valid(dcache2lsu_store_resps_valid),
    .peripheral_resp_is_mmio(peripheral_resp_is_mmio),
    .peripheral_resp_mmio_rdata(peripheral_resp_mmio_rdata),
    .peripheral_resp_ready(peripheral_resp_ready),
    .lsu2dis_stq_tail(lsu2dis_stq_tail), .lsu2dis_stq_tail_flag(lsu2dis_stq_tail_flag),
    .lsu2dis_stq_free(lsu2dis_stq_free), .lsu2dis_ldq_free(lsu2dis_ldq_free),
    .lsu2dis_ldq_alloc_valid(nc_lsu2dis_ldq_alloc_valid), .lsu2dis_ldq_alloc_idx(lsu2dis_ldq_alloc_idx),
    .lsu2rob_committed_store_pending(lsu2rob_committed_store_pending),
    .lsu2iss_wake_valid(lsu2iss_wake_valid), .lsu2iss_wake_preg(lsu2iss_wake_preg),
    .lsu2iss_l2spec_mask(lsu2iss_l2spec_mask),
    .lsu2iss_cancel_valid(lsu2iss_cancel_valid), .lsu2iss_cancel_preg(lsu2iss_cancel_preg),
    .lsu2iss_rq_active(lsu2iss_rq_active),
    .lsu2exe_wb_valid(lsu2exe_wb_valid), .lsu2exe_wb_uop_diag_val(lsu2exe_wb_uop_diag_val),
    .lsu2exe_wb_uop_result(lsu2exe_wb_uop_result),
    .lsu2exe_wb_uop_dest_preg(lsu2exe_wb_uop_dest_preg),
    .lsu2exe_wb_uop_rob_idx(lsu2exe_wb_uop_rob_idx),
    .lsu2exe_wb_uop_rob_flag(lsu2exe_wb_uop_rob_flag),
    .lsu2exe_wb_uop_dest_en(lsu2exe_wb_uop_dest_en),
    .lsu2exe_wb_uop_page_fault_load(lsu2exe_wb_uop_page_fault_load),
    .lsu2exe_wb_uop_page_fault_store(lsu2exe_wb_uop_page_fault_store),
    .lsu2exe_wb_uop_misalign_load(lsu2exe_wb_uop_misalign_load),
    .lsu2exe_wb_uop_misalign_store(lsu2exe_wb_uop_misalign_store),
    .lsu2exe_wb_uop_is_w(lsu2exe_wb_uop_is_w),
    .lsu2exe_wb_uop_is_h(lsu2exe_wb_uop_is_h),
    .lsu2prf_byp_valid(lsu2prf_byp_valid),
    .lsu2prf_byp_dest_preg(lsu2prf_byp_dest_preg),
    .lsu2prf_byp_result(lsu2prf_byp_result),
    .lsu2prf_byp_is_w(lsu2prf_byp_is_w),
    .lsu2prf_byp_is_h(lsu2prf_byp_is_h),
    .lsu2exe_vio_req(lsu2exe_vio_req),
    .lsu2exe_sta_wb_valid(lsu2exe_sta_wb_valid),
    .lsu2exe_sta_wb_uop_diag_val(lsu2exe_sta_wb_uop_diag_val),
    .lsu2exe_sta_wb_uop_result(lsu2exe_sta_wb_uop_result),
    .lsu2exe_sta_wb_uop_rob_idx(lsu2exe_sta_wb_uop_rob_idx),
    .lsu2exe_sta_wb_uop_rob_flag(lsu2exe_sta_wb_uop_rob_flag),
    .lsu2exe_sta_wb_uop_page_fault_store(lsu2exe_sta_wb_uop_page_fault_store),
    .lsu2exe_sta_wb_uop_misalign_store(lsu2exe_sta_wb_uop_misalign_store),
    .peripheral_req_is_mmio(peripheral_req_is_mmio), .peripheral_req_wen(peripheral_req_wen),
    .peripheral_req_mmio_addr(peripheral_req_mmio_addr), .peripheral_req_mmio_wdata(peripheral_req_mmio_wdata),
    .peripheral_req_mmio_func3(peripheral_req_mmio_func3),
    .lsu2dcache_load_ports_valid(lsu2dcache_load_ports_valid),
    .lsu2dcache_load_ports_pa_known(lsu2dcache_load_ports_pa_known),
    .lsu2dcache_load_ports_utag(lsu2dcache_load_ports_utag),
    .lsu2dcache_load_ports_utag_v(lsu2dcache_load_ports_utag_v),
    .lsu2dcache_load_ports_utag_byp(lsu2dcache_load_ports_utag_byp),
    .lsu2dcache_load_ports_replay(lsu2dcache_load_ports_replay),
    .lsu2dcache_load_ports_pc(lsu2dcache_load_ports_pc), .lsu2dcache_load_ports_va(lsu2dcache_load_ports_va),
    .pf_xq_v, .pf_xq_va, .pf_xq_llc,
    .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor, .pf_xans_utag, .pf_xans_utag_v,
    .lsu2dcache_load_ports_addr(lsu2dcache_load_ports_addr),
    .lsu2dcache_load_ports_req_id(lsu2dcache_load_ports_req_id),
    .lsu2dcache_store_ports_valid(lsu2dcache_store_ports_valid),
    .lsu2dcache_store_ports_addr(lsu2dcache_store_ports_addr),
    .lsu2dcache_store_ports_vcolor(lsu2dcache_store_ports_vcolor),
    .lsu2dcache_store_ports_data(lsu2dcache_store_ports_data),
    .lsu2dcache_store_ports_strb(lsu2dcache_store_ports_strb),
    .lsu2dcache_store_ports_req_id(lsu2dcache_store_ports_req_id),
    .lsu2dcache_store_ports_utag(lsu2dcache_store_ports_utag),
    .lsu2dcache_store_ports_utag_v(lsu2dcache_store_ports_utag_v),
    .dtlb2dc_ok(dtlb2dc_ok), .dtlb2dc_pa(dtlb2dc_pa), .dtlb2dc_eff_asid(dtlb2dc_eff_asid),
    .lsu2mmu_req_valid(lsu2mmu_req_valid), .lsu2mmu_req_vaddr(lsu2mmu_req_vaddr),
    .lsu2mmu_req_entry_idx(lsu2mmu_req_entry_idx), .lsu2mmu_req_is_store(lsu2mmu_req_is_store),
    .lsu2mmu_req_is_pf(lsu2mmu_req_is_pf)
`ifdef RVFI
`ifndef SYNTHESIS
    ,
    .rvfi_amo_wr_v(rvfi_amo_wr_v), .rvfi_amo_rob_idx(rvfi_amo_rob_idx), .rvfi_amo_wdata(rvfi_amo_wdata)
`endif
`endif
  );

  // ================= glue
  back_top_glue u_glue (
    .clk(clk), .rst_n(rst_n),
    .csr2front_epc(csr2front_epc), .csr2front_trap_pc(csr2front_trap_pc),
    .csr_status_mstatus(csr_status_mstatus),
    .br_redirect_br_pc(br_redirect_br_pc), .br_redirect_is_rvc(br_redirect_is_rvc),
    .br_redirect_pc(br_redirect_pc), .dec_bcast_mispred(dec_bcast_mispred),
    .ftq2front_ready(ftq2front_ready),
    .rob_bcast_exception(rob_bcast_exception), .rob_bcast_flush_self(rob_bcast_flush_self),
    .rob_bcast_flush(rob_bcast_flush), .flush_q(rob_flush_q),
    .rob_bcast_mret(rob_bcast_mret), .rob_bcast_pc(rob_bcast_pc),
    .rob_bcast_is_rvc(ftq_rob_pc_resp_is_rvc[0]), .rob_bcast_sret(rob_bcast_sret),
    .rob_commit_uop_func7(rob_commit_uop_func7),
    .out_mispred(out_mispred), .out_no_mispred(out_no_mispred), .out_stall(out_stall),
    .out_redirect_pc(out_redirect_pc), .out_rf_valid(out_rf_valid),
    .out_rf_pc(out_rf_pc), .out_rf_is_rvc(out_rf_is_rvc),
    .csr_status_mstatus_mxr(csr_status_mstatus_mxr), .csr_status_mstatus_sum(csr_status_mstatus_sum),
    .csr_status_mstatus_mprv(csr_status_mstatus_mprv), .csr_status_mstatus_mpp(csr_status_mstatus_mpp),
    .rob_commit_uop_amo_op(rob_commit_uop_amo_op)
  );

`ifdef RVFI
`ifndef SYNTHESIS
  // ================= RVFI 8-wide standard retire observation block (purely observational)
  back_rvfi u_rvfi (
    .clk(clk), .rst_n(rst_n),
    .dis2rob_dis_fire(dis2rob_dis_fire), .dis2rob_uop(dis2rob_uop),
    .pd_fire(fe2ftq_pd.fire && !rob_flush_q && !dec_bcast_mispred),
    .pd_idx(ftq2fe.pd_idx), .pd_is_rvc(fe2ftq_pd.is_rvc),
    .rob_commit_uop_ftq_idx(rob_commit_uop_ftq_idx), .rob_commit_uop_ftq_offset(rob_commit_uop_ftq_offset),
    .lsu2exe_wb_valid(lsu2exe_wb_valid), .lsu2exe_wb_uop_rob_idx(lsu2exe_wb_uop_rob_idx),
    .lsu2exe_wb_uop_result(lsu2exe_wb_uop_result),
    .exe2lsu_sdu_req_valid(exe2lsu_sdu_req_valid), .exe2lsu_sdu_req_uop_rob_idx(exe2lsu_sdu_req_uop_rob_idx),
    .exe2lsu_sdu_req_uop_result(exe2lsu_sdu_req_uop_result),
    .amo_stq_wr_v(rvfi_amo_wr_v), .amo_stq_rob_idx(rvfi_amo_rob_idx), .amo_stq_wdata(rvfi_amo_wdata),
    .rob_commit_valid(rob_commit_valid), .rob_commit_uop_rob_idx(rob_commit_uop_rob_idx),
    .rob_commit_uop_dest_areg(rob_commit_uop_dest_areg), .rob_commit_uop_dest_en(rob_commit_uop_dest_en),
    .rob_commit_uop_dest_fp(rob_commit_uop_dest_fp), .ren_commit_dest_preg(ren_commit_dest_preg),
    .ftq_commit_info_resp_pc(ftq_commit_info_resp_pc),
    .rob_bcast_exception(rob_bcast_exception), .rob_bcast_interrupt(rob_bcast_interrupt),
    .rob_bcast_flush_self(rob_bcast_flush_self), .rob_bcast_mret(rob_bcast_mret), .rob_bcast_sret(rob_bcast_sret),
    .csr_status_privilege(csr_status_privilege), .csr2front_trap_pc(csr2front_trap_pc),
    .csr2front_epc(csr2front_epc), .csr_regs(rvfi_csr_regs),
    .rvfi_rd_preg(rvfi_rd_preg), .rvfi_rd_rdata(rvfi_rd_rdata),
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
  );
`endif
`endif

`ifndef SYNTHESIS
  // Fast Track 3 SVA: prove direct-L3 lsu2prf_byp_* is 100% bit-exact vs post-lp_wb lsu2exe_wb_* for all valid RR
  // operands (zero WBP/SC/AMO bypass misses AND zero s3_fail false hits on pure-FF wbw_busy)
  logic [ISSUE_WIDTH-1:0][2:0] sva_rr_src_en;
  logic [PRF_IDX_WIDTH-1:0]    sva_rr_src_preg [ISSUE_WIDTH][3];
  always_comb begin
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      sva_rr_src_en[p][0]   = rr_uop[p].src1_en;
      sva_rr_src_en[p][1]   = rr_uop[p].src2_en;
      sva_rr_src_en[p][2]   = rr_uop[p].src3_en;
      sva_rr_src_preg[p][0] = rr_uop[p].src1_preg;
      sva_rr_src_preg[p][1] = rr_uop[p].src2_preg;
      sva_rr_src_preg[p][2] = rr_uop[p].src3_preg;
    end
  end
  always_ff @(posedge clk) if (rst_n) begin
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      if (rr_valid[p]) begin
        for (int s = 0; s < 3; s++) begin
          if (sva_rr_src_en[p][s] && (sva_rr_src_preg[p][s] != '0)) begin
            for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
              if (lsu2exe_wb_valid[k] && lsu2exe_wb_uop_dest_en[k] &&
                  (lsu2exe_wb_uop_dest_preg[k] == sva_rr_src_preg[p][s])) begin
                assert (lsu2prf_byp_valid[k] && (lsu2prf_byp_dest_preg[k] == sva_rr_src_preg[p][s]) &&
                        (lsu2prf_byp_result[k] == lsu2exe_wb_uop_result[k]) &&
                        (lsu2prf_byp_is_w[k] == lsu2exe_wb_uop_is_w[k]) &&
                        (lsu2prf_byp_is_h[k] == lsu2exe_wb_uop_is_h[k]))
                  else $error("[back_top] direct-L3 lsu_byp missed WBP/SC/AMO port=%0d src=%0d preg=%0d k=%0d",
                              p, s, sva_rr_src_preg[p][s], k);
              end
              if (lsu2prf_byp_valid[k] && (lsu2prf_byp_dest_preg[k] == sva_rr_src_preg[p][s])) begin
                assert (lsu2exe_wb_valid[k] && lsu2exe_wb_uop_dest_en[k] &&
                        (lsu2exe_wb_uop_dest_preg[k] == sva_rr_src_preg[p][s]) &&
                        (lsu2prf_byp_result[k] == lsu2exe_wb_uop_result[k]) &&
                        (lsu2prf_byp_is_w[k] == lsu2exe_wb_uop_is_w[k]) &&
                        (lsu2prf_byp_is_h[k] == lsu2exe_wb_uop_is_h[k]))
                  else $error("[back_top] direct-L3 lsu_byp false hit (s3_fail) port=%0d src=%0d preg=%0d k=%0d",
                              p, s, sva_rr_src_preg[p][s], k);
              end
            end
          end
        end
      end
    end
  end
`endif

endmodule

`default_nettype wire
