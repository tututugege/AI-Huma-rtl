// Ref: front-end/front_top.cpp  FrontCore (BPU + 4-bank/FDIP ICache + inst_fifo + checker, backed by Unified FTQ-64)
`default_nettype none

module front_top import ttg_cfg_pkg::*; import front_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*;
  import bpu_types_pkg::FTB_BLK_ID_W; import icache_pkg::*; import tlb_mmu_pkg::*;
  import ttg_sram_pkg::*; (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // ---- back end -> front end (registered back2front + registered Unified FTQ-64 view) ----
  input  logic        be_refetch,
  input  logic [XLEN_BITS-1:0] be_refetch_address,
  input  logic        be_rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] be_rf_blk,
  input  logic        be_next_rf_valid,
  input  logic [FTB_BLK_ID_W-1:0] be_next_rf_blk,
  input  logic [2:0]  be_rf_type,
  input  logic [XLEN_BITS-1:0] be_rf_pc,
  input  logic        be_rf_is_rvc,
  input  logic        itlb_flush,
  input  logic        fence_i,
  input  logic        fifo_read_enable,
  input  ftq_fe_view_t ftq2fe,
  input  logic [XLEN_BITS-1:0] csr_status_satp,
  input  logic [1:0]  csr_status_privilege,
  input  logic        csr_status_mstatus_mxr,
  input  logic        csr_status_mstatus_sum,
  input  logic        csr_status_mstatus_mprv,
  input  logic [1:0]  csr_status_mstatus_mpp,
  input  ftq_train_pkt_t train_pkt,
  input  ftq_arch_blk_t  arch_blk,
  // ---- memory side inputs ----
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
  input  logic        ptw_walk_req_ready,
  input  logic        ptw_walk_resp_valid,
  input  logic        ptw_walk_resp_fault,
  input  logic [VPN_W-1:0]  ptw_walk_resp_vpn,
  input  logic [PPN_W-1:0]  ptw_walk_resp_leaf_ppn,
  input  logic [PERM_W-1:0] ptw_walk_resp_leaf_perm,
  input  logic [LVL_W-1:0]  ptw_walk_resp_leaf_level,
  // ---- front end -> back end (trimmed instruction delivery + Unified FTQ-64 write requests) ----
  output logic [FETCH_WIDTH-1:0]   out_lane_valid,
  output logic [31:0]              out_instructions [FETCH_WIDTH],
  output logic [FETCH_WIDTH-1:0]   out_page_fault_inst,
  output logic [FETCH_WIDTH-1:0]   out_pf_inst_hi,
  output logic [FTQ_IDX_WIDTH-1:0] out_ftq_idx,
  output fe_ftq_s0_t               fe2ftq_s0,
  output fe_ftq_s2_t               fe2ftq_s2,
  output fe_ftq_pd_t               fe2ftq_pd,
  // ---- memory side outputs ----
  output logic        mem_req_valid,
  output logic [PA_BITS-1:0] mem_req_addr,
  output logic [7:0]  mem_req_total_size,
  output logic        mem_req_bypass,
  output logic [3:0]  mem_req_id,
  output logic        mem_resp_ready,
  output logic        dc_req_valid,
  output logic [PA_BITS-1:0] dc_req_addr,
  output logic        ptw_walk_req_valid,
  output logic [VPN_W-1:0] ptw_walk_req_vpn,
  output logic [PPN_W-1:0] ptw_walk_req_root_ppn,
  output logic        ptw_walk_resp_consumed,
  output logic        ptw_walk_flush
);

  // ---- control ----
  logic        global_refetch;
  logic [XLEN_BITS-1:0] refetch_address;
  logic        ifu_rd_en, predecode_can_run, bpu_icache_read_ready;
  logic        s0_wr_en, s2_wr_en, s2_sc_patch_en, do_predecode_flush;
  logic        inst_empty, inst_fifo_room;
  logic [1:0]  s0_drop_tail_n, bpu_override_squash_n, bpu_hold_n;
  logic        refetch_pd;
  logic        bpu_icache_read_valid, bpu_s2_wr_req, bpu_sc_patch;
  logic        checker_flush_enable;
  logic [XLEN_BITS-1:0] checker_flush_address;
  logic        icache_ready;

  front_ctrl u_ctrl (
    .clk, .rst_n,
    .be_refetch, .be_refetch_address,
    .be_fifo_read_enable   (fifo_read_enable),
    .icache_ready,
    .ftq_full              (ftq2fe.ftq_full),
    .ifu_empty             (ftq2fe.ifu_empty),
    .ifu_cnt_sat           (ftq2fe.ifu_cnt_sat),
    .bpu_hold_n,
    .inst_empty, .inst_fifo_room,
    .s2_empty              (ftq2fe.s2_empty),
    .ftq_pd_at_s2_m1       (ftq2fe.pd_at_s2_m1),
    .bpu_icache_read_valid,
    .bpu_s2_wr_req,
    .bpu_sc_patch,
    .checker_flush_enable, .checker_flush_address,
    .bpu_override_squash_n,
    .global_refetch, .refetch_address, .ifu_rd_en, .predecode_can_run, .bpu_icache_read_ready,
    .s0_wr_en, .s0_drop_tail_n, .s2_wr_en, .s2_sc_patch_en, .do_predecode_flush
  );

  // ---- fetch side & FDIP wires ----
  logic [XLEN_BITS-1:0] bpu_fetch_address, ifu_rd_address, ic_fetch_pc, fdip_s2_va;
  logic                 ifu_rd_valid, ic_read_complete, ic_fetch_single_word;
  logic                 b_hit, b_is_straddle, b_is_tail, fdip_s2_en, fdip_s2_clear;
  logic [1:0]           ic_inflight;
  logic [3:0]           b_a_len, b_actual_n;
  logic [FETCH_WIDTH-1:0] ic_inst_valid, ic_page_fault_inst;
  logic [15:0]          ic_fetch_half [FETCH_WIDTH], b_half [FETCH_WIDTH], ic_fetch_up16;
  inst_fifo_entry_t     inst_rd;

  // S4a: pure-FF 3-way select for F0 synchronous 1RW Tag SRAM pre-launch (zero late BPU/PD signals!)
  logic       ic_pre_use_bpu, ic_pre_rd_valid;
  logic [8:0] ic_pre_rd_pc_lo;
  always_comb begin
    ic_pre_use_bpu  = (!ifu_rd_en && ftq2fe.ifu_empty) || (ifu_rd_en && (ftq2fe.ifu_cnt_sat == 2'd1));
    ic_pre_rd_valid = !global_refetch && (!ic_pre_use_bpu || !ftq2fe.ftq_full);
    ic_pre_rd_pc_lo = ic_pre_use_bpu ? bpu_fetch_address[13:5]
                    : (ifu_rd_en     ? ftq2fe.ifu_next_pc_lo
                                     : ftq2fe.ifu_addr[13:5]);
  end

  icache u_icache (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .refetch         (global_refetch),
    .itlb_flush, .fence_i,
    .invalidate      (do_predecode_flush),
    .req_valid       (ifu_rd_valid),
    .fetch_address   (ifu_rd_address),
    .pre_rd_valid    (ic_pre_rd_valid),
    .pre_rd_pc_lo    (ic_pre_rd_pc_lo),
    .fdip_s2_en, .fdip_s2_va, .fdip_s2_clear,
    .csr_status_satp, .csr_status_privilege, .csr_status_mstatus_mxr, .csr_status_mstatus_sum,
    .csr_status_mstatus_mprv, .csr_status_mstatus_mpp,
    .mem_req_ready, .mem_req_accepted, .mem_req_accepted_id, .mem_resp_valid, .mem_resp_id, .mem_resp_data,
    .dc_resp_valid, .dc_resp_retry, .dc_resp_miss, .dc_resp_l2_stale, .dc_resp_data,
    .ptw_walk_req_ready, .ptw_walk_resp_valid, .ptw_walk_resp_fault, .ptw_walk_resp_vpn,
    .ptw_walk_resp_leaf_ppn, .ptw_walk_resp_leaf_perm, .ptw_walk_resp_leaf_level,
    .icache_ready,
    .ic_inflight,
    .read_complete     (ic_read_complete),
    .fetch_pc          (ic_fetch_pc),
    .inst_valid        (ic_inst_valid),
    .page_fault_inst   (ic_page_fault_inst),
    .fetch_half        (ic_fetch_half),
    .fetch_up16        (ic_fetch_up16),
    .fetch_single_word (ic_fetch_single_word),
    .b_hit, .b_is_straddle, .b_is_tail, .b_a_len, .b_actual_n, .b_half,
    .mem_req_valid, .mem_req_addr, .mem_req_total_size, .mem_req_bypass, .mem_req_id, .mem_resp_ready,
    .dc_req_valid, .dc_req_addr,
    .ptw_walk_req_valid, .ptw_walk_req_vpn, .ptw_walk_req_root_ppn, .ptw_walk_resp_consumed, .ptw_walk_flush
  );

  front_fetch_buf u_fetch_buf (
    .clk, .rst_n, .global_refetch,
    .ftq_ifu_addr        (ftq2fe.ifu_addr),
    .ifu_rd_en,
    .ifu_rd_valid, .ifu_rd_address, .inst_fifo_room,
    .ic_inflight,
    .ic_read_complete, .ic_fetch_pc, .ic_inst_valid, .ic_page_fault_inst, .ic_fetch_half, .ic_fetch_up16,
    .ic_fetch_single_word,
    .ic_b_is_straddle(b_is_straddle), .ic_b_is_tail(b_is_tail), .ic_b_a_len(b_a_len),
    .b_hit, .b_actual_n, .b_half,
    .inst_rd_en          (predecode_can_run),
    .inst_empty,
    .inst_rd
  );

  // ---- prediction side + Unified FTQ-64 S2/PD write requests ----
  front_pred_path u_pred_path (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .global_refetch, .refetch_address, .be_refetch,
    .refetch_pd, .rf_valid(be_rf_valid), .rf_blk(be_rf_blk),
    .next_rf_valid(be_next_rf_valid), .next_rf_blk(be_next_rf_blk), .rf_type(be_rf_type),
    .rf_pc(be_rf_pc), .rf_is_rvc(be_rf_is_rvc),
    .bpu_icache_read_ready, .s2_wr_en, .s2_sc_patch_en, .predecode_can_run,
    .ftq_s2_idx      (ftq2fe.s2_idx),
    .ftq_pd_idx      (ftq2fe.pd_idx),
    .ftq_pd_base_pc  (ftq2fe.pd_base_pc),
    .ftq_pd_pred_dir (ftq2fe.pd_pred_dir),
    .ftq_pd_next_pc  (ftq2fe.pd_next_pc),
    .train_pkt, .arch_blk,
    .inst_rd,
    .bpu_icache_read_valid, .bpu_fetch_address, .bpu_s2_wr_req, .bpu_sc_patch,
    .bpu_override_squash_n, .bpu_hold_n, .fdip_s2_en, .fdip_s2_va, .fdip_s2_clear,
    .checker_flush_enable, .checker_flush_address,
    .fe2ftq_s2, .fe2ftq_pd,
    .out_lane_valid, .out_instructions, .out_page_fault_inst, .out_pf_inst_hi, .out_ftq_idx
  );

  assign refetch_pd = global_refetch && !be_refetch;

  // S0 allocate / S3-override tail drop_n (0..2) / ICache issue pop -> ftq_ibuf
  always_comb begin
    fe2ftq_s0             = '0;
    fe2ftq_s0.wr_en       = s0_wr_en;
    fe2ftq_s0.addr        = bpu_fetch_address;
    fe2ftq_s0.drop_tail_n = s0_drop_tail_n;
    fe2ftq_s0.ifu_pop     = ifu_rd_valid;
  end

endmodule

`default_nettype wire
