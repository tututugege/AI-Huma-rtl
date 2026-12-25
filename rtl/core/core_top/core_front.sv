// Ref: SimCpu.cpp  SimCpu::cycle (the front-end half + core_back2front + core_front2back)
`default_nettype none

module core_front import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*;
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
  // ---- from the back end (cycle t) ----
  input  logic        out_mispred,
  input  logic        out_rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] out_rf_blk,
  input  logic [2:0]  out_rf_type,
  input  logic [XLEN_BITS-1:0] out_rf_pc,
  input  logic        out_rf_is_rvc,
  input  logic        out_stall,
  input  logic [XLEN_BITS-1:0] out_redirect_pc,
  input  ftq_fe_view_t ftq2fe,
  input  logic        rob_bcast_fence,
  input  logic        rob_bcast_fence_i,
  input  ftq_train_pkt_t ftq_train_pkt,
  input  ftq_arch_blk_t  ftq_arch_blk,
  input  logic [XLEN_BITS-1:0] csr_status_satp,
  input  logic [1:0]  csr_status_privilege,
  /* verilator lint_off UNUSEDSIGNAL */   // only the mxr / sum / mprv / mpp bits go to the ITLB
  input  logic [XLEN_BITS-1:0] csr_status_mstatus,
  /* verilator lint_on UNUSEDSIGNAL */
  // ---- memory side of the front end ----
  input  logic        mem_req_ready,
  input  logic        mem_req_accepted,
  input  logic [3:0]  mem_req_accepted_id,
  input  logic        mem_resp_valid,
  input  logic [3:0]  mem_resp_id,
  input  logic [31:0] mem_resp_data [ICACHE_WORD_NUM],
  input  logic        dc_resp_valid,
  input  logic        dc_resp_retry,
  input  logic        dc_resp_miss,
  input  logic        dc_resp_l2_stale,
  input  logic [31:0] dc_resp_data,
  input  logic        itlb_walk_req_ready,
  input  logic        itlb_walk_resp_valid,
  input  logic        itlb_walk_resp_fault,
  input  logic [VPN_W-1:0]  itlb_walk_resp_vpn,
  input  logic [PPN_W-1:0]  itlb_walk_resp_leaf_ppn,
  input  logic [PERM_W-1:0] itlb_walk_resp_leaf_perm,
  input  logic [LVL_W-1:0]  itlb_walk_resp_leaf_level,
  output logic               mem_req_valid,
  output logic [PA_BITS-1:0] mem_req_addr,
  output logic [7:0]         mem_req_total_size,
  output logic               mem_req_bypass,
  output logic [3:0]         mem_req_id,
  output logic               mem_resp_ready,
  output logic               dc_req_valid,
  output logic [PA_BITS-1:0] dc_req_addr,
  output logic               itlb_walk_req_valid,
  output logic [VPN_W-1:0]   itlb_walk_req_vpn,
  output logic [PPN_BITS-1:0] itlb_walk_req_root_ppn,
  output logic        itlb_walk_resp_consumed,
  output logic        itlb_walk_flush,
  // ---- to the back end (trimmed ibuf payload + Unified FTQ-64 write requests) ----
  output logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_valid,
  output logic [31:0]                    front2ftq_inst [BACKEND_FETCH_WIDTH],
  output logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_page_fault_inst,
  output logic [BACKEND_FETCH_WIDTH-1:0] front2ftq_pf_inst_hi,
  output logic [FTQ_IDX_WIDTH-1:0]       front2ftq_ftq_idx,
  output fe_ftq_s0_t                     fe2ftq_s0,
  output fe_ftq_s2_t                     fe2ftq_s2,
  output fe_ftq_pd_t                     fe2ftq_pd
);

  // ---- back end -> front end: registered back2front ----
  logic        b2f_refetch, b2f_itlb_flush, b2f_fence_i, b2f_stall;
  logic [XLEN_BITS-1:0] b2f_refetch_address;
  logic        b2f_rf_valid;
  logic [FTB_BLK_ID_W-1:0] b2f_rf_blk;
  logic [2:0]  b2f_rf_type;
  logic [XLEN_BITS-1:0] b2f_rf_pc;
  logic        b2f_rf_is_rvc;
  ftq_train_pkt_t b2f_train_pkt;
  ftq_arch_blk_t  b2f_arch_blk;

  core_back2front u_b2f (
    .clk, .rst_n,
    .out_mispred             (out_mispred),
    .out_stall               (out_stall),
    .out_redirect_pc         (out_redirect_pc),
    .out_rf_valid, .out_rf_blk, .out_rf_type, .out_rf_pc, .out_rf_is_rvc,
    .rob_bcast_fence         (rob_bcast_fence),
    .rob_bcast_fence_i       (rob_bcast_fence_i),
    .ftq_train_pkt,
    .ftq_arch_blk,
    .refetch_q               (b2f_refetch),
    .refetch_address_q       (b2f_refetch_address),
    .rf_valid_q              (b2f_rf_valid),
    .rf_blk_q                (b2f_rf_blk),
    .rf_type_q               (b2f_rf_type),
    .rf_pc_q                 (b2f_rf_pc),
    .rf_is_rvc_q             (b2f_rf_is_rvc),
    .itlb_flush_q            (b2f_itlb_flush),
    .fence_i_q               (b2f_fence_i),
    .stall_q                 (b2f_stall),
    .train_pkt_q             (b2f_train_pkt),
    .arch_blk_q              (b2f_arch_blk)
  );

  // ---- front end ----
  logic can_read;
  assign can_read = !b2f_stall || b2f_refetch;

  logic [FETCH_WIDTH-1:0]   fe_lane_valid;
  logic [31:0]              fe_instructions [FETCH_WIDTH];
  logic [FETCH_WIDTH-1:0]   fe_page_fault_inst;
  logic [FETCH_WIDTH-1:0]   fe_pf_inst_hi;
  logic [FTQ_IDX_WIDTH-1:0] fe_ftq_idx;

  front_top u_front (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .be_refetch                 (b2f_refetch),
    .be_refetch_address         (b2f_refetch_address),
    .be_rf_valid                (b2f_rf_valid),
    .be_rf_blk                  (b2f_rf_blk),
    .be_next_rf_valid           (out_rf_valid),
    .be_next_rf_blk             (out_rf_blk),
    .be_rf_type                 (b2f_rf_type),
    .be_rf_pc                   (b2f_rf_pc),
    .be_rf_is_rvc               (b2f_rf_is_rvc),
    .itlb_flush                 (b2f_itlb_flush),
    .fence_i                    (b2f_fence_i),
    .fifo_read_enable           (can_read),
    .ftq2fe                     (ftq2fe),
    .csr_status_satp            (csr_status_satp),
    .csr_status_privilege       (csr_status_privilege),
    .csr_status_mstatus_mxr     (csr_status_mstatus[19]),
    .csr_status_mstatus_sum     (csr_status_mstatus[18]),
    .csr_status_mstatus_mprv    (csr_status_mstatus[17]),
    .csr_status_mstatus_mpp     (csr_status_mstatus[12:11]),
    .train_pkt                  (b2f_train_pkt),
    .arch_blk                   (b2f_arch_blk),
    .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id, .mem_resp_data,
    .dc_resp_valid, .dc_resp_retry, .dc_resp_miss, .dc_resp_l2_stale, .dc_resp_data,
    .ptw_walk_req_ready         (itlb_walk_req_ready),
    .ptw_walk_resp_valid        (itlb_walk_resp_valid),
    .ptw_walk_resp_fault        (itlb_walk_resp_fault),
    .ptw_walk_resp_vpn          (itlb_walk_resp_vpn),
    .ptw_walk_resp_leaf_ppn     (itlb_walk_resp_leaf_ppn),
    .ptw_walk_resp_leaf_perm    (itlb_walk_resp_leaf_perm),
    .ptw_walk_resp_leaf_level   (itlb_walk_resp_leaf_level),
    .out_lane_valid             (fe_lane_valid),
    .out_instructions           (fe_instructions),
    .out_page_fault_inst        (fe_page_fault_inst),
    .out_pf_inst_hi             (fe_pf_inst_hi),
    .out_ftq_idx                (fe_ftq_idx),
    .fe2ftq_s0, .fe2ftq_s2, .fe2ftq_pd,
    .mem_req_valid, .mem_req_addr, .mem_req_total_size, .mem_req_bypass, .mem_req_id, .mem_resp_ready,
    .dc_req_valid, .dc_req_addr,
    .ptw_walk_req_valid         (itlb_walk_req_valid),
    .ptw_walk_req_vpn           (itlb_walk_req_vpn),
    .ptw_walk_req_root_ppn      (itlb_walk_req_root_ppn),
    .ptw_walk_resp_consumed     (itlb_walk_resp_consumed),
    .ptw_walk_flush             (itlb_walk_flush)
  );

  // ---- front end -> back end (compact stall hold register) ----
  core_front2back u_f2b (
    .clk, .rst_n,
    .can_read,
    .lane_valid       (fe_lane_valid),
    .instructions     (fe_instructions),
    .page_fault_inst  (fe_page_fault_inst),
    .pf_inst_hi       (fe_pf_inst_hi),
    .ftq_idx          (fe_ftq_idx),
    .front2ftq_valid,
    .front2ftq_inst,
    .front2ftq_page_fault_inst,
    .front2ftq_pf_inst_hi,
    .front2ftq_ftq_idx
  );

endmodule

`default_nettype wire
