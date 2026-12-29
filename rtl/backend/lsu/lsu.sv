// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu  (LSU top: port adaptation to the staged LSU lp_core, docs/modules/lsu.md)
`default_nettype none

module lsu
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import dis_pkg::AMO_LR, dis_pkg::AMO_SC;
  import exu_ctrl_pkg::xc_agu_req_t, exu_ctrl_pkg::xc_vio_req_t, dis_pkg::UOP_LOAD, dis_pkg::UOP_STA;
(
  input  logic clk,
  input  logic rst_n,
  input  logic [15:0] eff_asid,
  input  logic [COMMIT_WIDTH-1:0] rob_commit_valid,
  input  logic [4:0] rob_commit_uop_type [COMMIT_WIDTH],
  input  logic [4:0] rob_commit_uop_amo_op [COMMIT_WIDTH],
  input  logic [5:0] rob_commit_uop_stq_idx [COMMIT_WIDTH],
  input  logic [ROB_IDX_WIDTH-1:0] rob_commit_uop_rob_idx [COMMIT_WIDTH],
  input  logic [COMMIT_WIDTH-1:0] rob_commit_uop_rob_flag,
  input  logic rob_bcast_flush,
  input  logic rob_bcast_exception,
  // the flush decided in this cycle (rob_bcast_flush is delayed by FLUSH_REG): it qualifies this cycle's store commits
  input  logic rob_flush_now,
  input  logic rob_bcast_head_valid,
  input  logic [ROB_IDX_WIDTH-1:0] rob_bcast_head_rob_idx,
  input  logic rob_bcast_head_incomplete_valid,
  input  logic [ROB_IDX_WIDTH-1:0] rob_bcast_head_incomplete_rob_idx,
  input  logic dec_bcast_mispred,
  input  logic [ROB_IDX_WIDTH-1:0] dec_bcast_redirect_rob_idx,
  input  logic dec_bcast_redirect_rob_flag,
  input  logic [DECODE_WIDTH-1:0] dis2lsu_alloc_req,
  input  logic [ROB_IDX_WIDTH-1:0] dis2lsu_rob_idx [DECODE_WIDTH],
  input  logic [DECODE_WIDTH-1:0] dis2lsu_rob_flag,
  input  logic [LSU_MDP_BITS-1:0] dis2lsu_stq_mdp [DECODE_WIDTH],
  input  logic                    dis2lsu_amo_rmw,
  input  logic [4:0]              dis2lsu_amo_op,
  input  logic [DECODE_WIDTH-1:0] dis2lsu_ldq_alloc_req,
  input  logic [5:0] dis2lsu_ldq_idx [DECODE_WIDTH],
  input  logic [ROB_IDX_WIDTH-1:0] dis2lsu_ldq_rob_idx [DECODE_WIDTH],
  input  logic [DECODE_WIDTH-1:0] dis2lsu_ldq_rob_flag,
  input  logic [LSU_MDP_BITS-1:0] dis2lsu_ldq_mdp [DECODE_WIDTH],
  input  logic [31:0] dis2lsu_ldq_pc [DECODE_WIDTH],   // load PC: memory-speculation wait-table index
  input  logic [LSU_SDU_COUNT-1:0] exe2lsu_sdu_req_valid,
  input  logic [XLEN_BITS-1:0] exe2lsu_sdu_req_uop_result [LSU_SDU_COUNT],
  input  logic [ROB_IDX_WIDTH-1:0] exe2lsu_sdu_req_uop_rob_idx [LSU_SDU_COUNT],
  input  logic [LSU_SDU_COUNT-1:0] exe2lsu_sdu_req_uop_rob_flag,
  input  logic [5:0] exe2lsu_sdu_req_uop_stq_idx [LSU_SDU_COUNT],
  input  xc_agu_req_t exe2lsu_agu [LSU_AGU_COUNT],
  input  logic [LMW-1:0] rr_ld_ldq_idx [LSU_LDU_COUNT],
  input  logic [ROB_IDX_WIDTH-1:0] rr_ld_rob_idx [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] rr_ld_rob_flag,
  input  logic [1:0] exu_fpu_due_now_bank  [FPRF_WR_BANK_NUM],
  input  logic [1:0] exu_fpu_due_next_bank [FPRF_WR_BANK_NUM],
  input  logic [PRF_BANK_NUM-1:0] exu_f2i_due_now_bank,
  input  logic [PRF_BANK_NUM-1:0] exu_f2i_due_next_bank,
  input  logic peripheral_resp_is_mmio,
  input  logic peripheral_resp_ready,
  input  logic [XLEN_BITS-1:0] peripheral_resp_mmio_rdata,
  input  logic dcache2lsu_load_resps_valid [LSU_LDU_COUNT],
  input  logic [31:0] dcache2lsu_load_resps_req_id [LSU_LDU_COUNT],
  input  logic [XLEN_BITS-1:0] dcache2lsu_load_resps_data [LSU_LDU_COUNT],
  input  logic [1:0] dcache2lsu_load_resps_replay [LSU_LDU_COUNT],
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
  input  logic dcache2lsu_store_resps_valid [DCACHE_STORE_PORTS],
  input  logic [31:0] dcache2lsu_store_resps_req_id [DCACHE_STORE_PORTS],
  input  logic [1:0] dcache2lsu_store_resps_replay [DCACHE_STORE_PORTS],
  input  logic dcache2lsu_mshr_fill,
  input  logic [PA_LINE_BITS-1:0] dcache2lsu_mshr_fill_line,
  // hidden DCache bank-retry latches (registered bits)
  input  logic dcache2lsu_load_retry_busy [LSU_LDU_COUNT],
  input  logic dcache2lsu_store_retry_busy [DCACHE_STORE_PORTS],
  input  logic [LSU_AGU_COUNT-1:0] mmu2lsu_resp_valid,
  input  logic [PA_BITS-1:0] mmu2lsu_resp_paddr [LSU_AGU_COUNT],
  input  logic [PA_ADJ_W-1:0] mmu2lsu_resp_paddr_p1 [LSU_AGU_COUNT],
  input  logic [PA_ADJ_W-1:0] mmu2lsu_resp_paddr_m1 [LSU_AGU_COUNT],
  input  logic [LSU_AGU_COUNT-1:0] mmu2lsu_resp_mmio,
  input  logic [LSU_AGU_COUNT-1:0] mmu2lsu_resp_pa_ovf,
  input  logic [1:0] mmu2lsu_resp_result [LSU_AGU_COUNT],
  input  logic [5:0] mmu2lsu_resp_entry_idx [LSU_AGU_COUNT],
  output logic [5:0] lsu2dis_stq_tail,
  output logic lsu2dis_stq_tail_flag,
  output logic [6:0] lsu2dis_stq_free,
  output logic [6:0] lsu2dis_ldq_free,
  output logic [DECODE_WIDTH-1:0] lsu2dis_ldq_alloc_valid,
  output logic [5:0] lsu2dis_ldq_alloc_idx [DECODE_WIDTH],
  output logic lsu2rob_committed_store_pending,
  // wake-ups of the load consumers driven by the LSU: L1 spec + L3 + L2b/L2a + WBP
  output logic [NWK-1:0] lsu2iss_wake_valid,
  output logic [PRF_IDX_WIDTH-1:0] lsu2iss_wake_preg [NWK],
  output logic [LSU_LDU_COUNT-1:0] lsu2iss_l2spec_mask,
  output logic [LSU_LDU_COUNT-1:0] lsu2iss_cancel_valid,
  output logic [PRF_IDX_WIDTH-1:0] lsu2iss_cancel_preg [LSU_LDU_COUNT],
  output logic [LSU_RQ_IDX_WIDTH:0] lsu2iss_rq_active,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_valid,
  output logic [XLEN_BITS-1:0] lsu2exe_wb_uop_diag_val [LSU_LOAD_WB_WIDTH],
  output logic [XLEN_BITS-1:0] lsu2exe_wb_uop_result [LSU_LOAD_WB_WIDTH],
  output logic [PRF_IDX_WIDTH-1:0] lsu2exe_wb_uop_dest_preg [LSU_LOAD_WB_WIDTH],
  output logic [ROB_IDX_WIDTH-1:0] lsu2exe_wb_uop_rob_idx [LSU_LOAD_WB_WIDTH],
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_rob_flag,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_dest_en,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_page_fault_load,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_page_fault_store,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_misalign_load,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_misalign_store,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_is_w,         // word load: flw data is NaN-boxed
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_is_h,         // halfword load: flh data is NaN-boxed
  // Fast Track 3: direct-L3 bypass to u_prf (bypasses 32-lv lp_wb & s3_fail)
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2prf_byp_valid,
  output logic [PRF_IDX_WIDTH-1:0]     lsu2prf_byp_dest_preg [LSU_LOAD_WB_WIDTH],
  output logic [XLEN_BITS-1:0]         lsu2prf_byp_result    [LSU_LOAD_WB_WIDTH],
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2prf_byp_is_w,
  output logic [LSU_LOAD_WB_WIDTH-1:0] lsu2prf_byp_is_h,
  output xc_vio_req_t lsu2exe_vio_req [LSU_STA_COUNT],
  output logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_valid,
  output logic [XLEN_BITS-1:0] lsu2exe_sta_wb_uop_diag_val [LSU_STA_COUNT],
  output logic [XLEN_BITS-1:0] lsu2exe_sta_wb_uop_result [LSU_STA_COUNT],
  output logic [ROB_IDX_WIDTH-1:0] lsu2exe_sta_wb_uop_rob_idx [LSU_STA_COUNT],
  output logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_uop_rob_flag,
  output logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_uop_page_fault_store,
  output logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_uop_misalign_store,
  output logic peripheral_req_is_mmio,
  output logic peripheral_req_wen,
  output logic [PA_BITS-1:0] peripheral_req_mmio_addr,
  output logic [XLEN_BITS-1:0] peripheral_req_mmio_wdata,
  output logic [2:0] peripheral_req_mmio_func3,
  output logic lsu2dcache_load_ports_valid [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_pa_known [LSU_LDU_COUNT],
  output logic [PA_BITS-1:0] lsu2dcache_load_ports_addr [LSU_LDU_COUNT],
  output logic [30:0] lsu2dcache_load_ports_req_id [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_replay [LSU_LDU_COUNT],
  output logic [31:0] lsu2dcache_load_ports_pc [LSU_LDU_COUNT],
  output logic [38:0] lsu2dcache_load_ports_va [LSU_LDU_COUNT],
  output logic [UTAGW-1:0] lsu2dcache_load_ports_utag [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_utag_v [LSU_LDU_COUNT],
  output logic lsu2dcache_load_ports_utag_byp [LSU_LDU_COUNT],
  output logic lsu2dcache_store_ports_valid [DCACHE_STORE_PORTS],
  output logic [PA_BITS-1:0] lsu2dcache_store_ports_addr [DCACHE_STORE_PORTS],
  output logic [1:0] lsu2dcache_store_ports_vcolor [DCACHE_STORE_PORTS],
  output logic [DST_DATA_W-1:0] lsu2dcache_store_ports_data [DCACHE_STORE_PORTS],
  output logic [DST_STRB_W-1:0] lsu2dcache_store_ports_strb [DCACHE_STORE_PORTS],
  output logic [5:0] lsu2dcache_store_ports_req_id [DCACHE_STORE_PORTS],
  output logic [UTAGW-1:0] lsu2dcache_store_ports_utag [DCACHE_STORE_PORTS],
  output logic lsu2dcache_store_ports_utag_v [DCACHE_STORE_PORTS],
  output logic dtlb2dc_ok [LSU_LDU_COUNT],
  output logic [PA_BITS-1:0] dtlb2dc_pa [LSU_LDU_COUNT],
  output logic [15:0] dtlb2dc_eff_asid,
  output logic [LSU_AGU_COUNT-1:0] lsu2mmu_req_valid,
  output logic [XLEN_BITS-1:0] lsu2mmu_req_vaddr [LSU_AGU_COUNT],
  output logic [5:0] lsu2mmu_req_entry_idx [LSU_AGU_COUNT],
  output logic [LSU_AGU_COUNT-1:0] lsu2mmu_req_is_store,
  output logic [LSU_AGU_COUNT-1:0] lsu2mmu_req_is_pf,
  input  logic [LSU_LDU_COUNT-1:0] pf_xq_v,
  input  logic [38:0] pf_xq_va [LSU_LDU_COUNT],
  input  logic [LSU_LDU_COUNT-1:0] pf_xq_llc,
  output logic [2:0] pf_xq_pop,
  output logic [LSU_LDU_COUNT-1:0] pf_xans_v,
  output logic [PA_LINE_BITS-1:0] pf_xans_line [LSU_LDU_COUNT],
  output logic [LSU_LDU_COUNT-1:0] pf_xans_llc,
  output logic [1:0] pf_xans_vcolor [LSU_LDU_COUNT],
  output logic [UTAGW-1:0] pf_xans_utag [LSU_LDU_COUNT],
  output logic [LSU_LDU_COUNT-1:0] pf_xans_utag_v
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  output logic                    rvfi_amo_wr_v,
  output logic [ROB_IDX_WIDTH-1:0] rvfi_amo_rob_idx,
  output logic [XLEN_BITS-1:0]    rvfi_amo_wdata
`endif
`endif
);

  // ---- struct packing of the flat ports ----
  lp_dis_ld_t   dis_ld [NDIS];
  lp_dis_st_t   dis_st [NDIS];
  lp_std_t      std_w [NSD];
  lp_agu_ld_t   agl [NLD];
  lp_agu_st_t   ags [NST];
  logic [NCM-1:0] cm_valid_w;
  logic [NLD-1:0] dcl_valid_w, dcl_wbf_valid_w, ld_rbusy_w;
  logic [NLD-1:0] dcl_s3_valid_w, dcl_s3_verify_fail_w, dcl_s3_utag_misp_w, dcl_s3_wb_fwd_w, dcl_s3_tlb_cancel_w;
  logic [NST_DC-1:0] dcs_valid_w, st_rbusy_w;

  always_comb begin
    for (int i = 0; i < NDIS; i++) begin
      dis_ld[i].v = dis2lsu_ldq_alloc_req[i];
      dis_ld[i].ldq = dis2lsu_ldq_idx[i];
      dis_ld[i].rob_idx = dis2lsu_ldq_rob_idx[i];
      dis_ld[i].rob_flag = dis2lsu_ldq_rob_flag[i];
      dis_ld[i].mdp = dis2lsu_ldq_mdp[i];
      dis_ld[i].pc  = dis2lsu_ldq_pc[i];
      dis_ld[i].ss_v = 1'b0;
      dis_ld[i].ssid = '0;
      dis_st[i].v = dis2lsu_alloc_req[i];
      dis_st[i].rob_idx = dis2lsu_rob_idx[i];
      dis_st[i].rob_flag = dis2lsu_rob_flag[i];
      dis_st[i].func3 = '0;
      dis_st[i].mdp = dis2lsu_stq_mdp[i];
      dis_st[i].ss_v = 1'b0;
      dis_st[i].ssid = '0;
    end
    for (int i = 0; i < NSD; i++) begin
      std_w[i].v = exe2lsu_sdu_req_valid[i];
      std_w[i].stq = exe2lsu_sdu_req_uop_stq_idx[i];
      std_w[i].rob_idx = exe2lsu_sdu_req_uop_rob_idx[i];
      std_w[i].rob_flag = exe2lsu_sdu_req_uop_rob_flag[i];
      std_w[i].data = exe2lsu_sdu_req_uop_result[i];
    end
    for (int i = 0; i < NLD; i++) begin
      logic is_ld;
      is_ld           = (exe2lsu_agu[i].op == UOP_LOAD);
      agl[i].v        = exe2lsu_agu[i].valid && is_ld;
      agl[i].occ      = exe2lsu_agu[i].raw   && is_ld;
      agl[i].ldq      = exe2lsu_agu[i].ldq_idx;
      agl[i].rob_idx  = exe2lsu_agu[i].rob_idx;
      agl[i].rob_flag = exe2lsu_agu[i].rob_flag;
      agl[i].vaddr    = exe2lsu_agu[i].result;
      agl[i].dest     = exe2lsu_agu[i].dest_preg;
      agl[i].func3    = exe2lsu_agu[i].func3;
      agl[i].snap_idx = exe2lsu_agu[i].stq_idx;
      agl[i].snap_flag = exe2lsu_agu[i].stq_flag;
      agl[i].lr               = exe2lsu_agu[i].is_atomic && (exe2lsu_agu[i].amo_op == AMO_LR);
      dcl_valid_w[i]          = dcache2lsu_load_resps_valid[i];
      dcl_s3_valid_w[i]       = dcache2lsu_s3_resps_valid[i];
      dcl_s3_verify_fail_w[i] = dcache2lsu_s3_resps_verify_fail[i];
      dcl_s3_utag_misp_w[i]   = dcache2lsu_s3_resps_utag_misp[i];
      dcl_s3_wb_fwd_w[i]      = dcache2lsu_s3_resps_wb_fwd[i];
      dcl_s3_tlb_cancel_w[i]  = dcache2lsu_s3_resps_tlb_cancel[i];
      dcl_wbf_valid_w[i]      = dcache2lsu_wb_fwd_valid[i];
      ld_rbusy_w[i]           = dcache2lsu_load_retry_busy[i];
    end
    for (int k = 0; k < NST; k++) begin
      logic [2:0] p;
      logic is_sta;
      p               = (k < (NST - LSU_AGU_SHARED)) ? 3'(NLD + k) : 3'(NLD - 1 - (k - (NST - LSU_AGU_SHARED)));
      is_sta          = (exe2lsu_agu[p].op == UOP_STA);
      ags[k].v        = exe2lsu_agu[p].valid && is_sta;
      ags[k].occ      = exe2lsu_agu[p].raw   && is_sta;
      ags[k].stq      = exe2lsu_agu[p].stq_idx;
      ags[k].rob_idx  = exe2lsu_agu[p].rob_idx;
      ags[k].rob_flag = exe2lsu_agu[p].rob_flag;
      ags[k].vaddr    = exe2lsu_agu[p].result;
      ags[k].dest     = exe2lsu_agu[p].dest_preg;
      ags[k].func3    = exe2lsu_agu[p].func3;
      ags[k].sc       = exe2lsu_agu[p].is_atomic && (exe2lsu_agu[p].amo_op == AMO_SC);
    end
    for (int k = 0; k < NST_DC; k++) begin
      dcs_valid_w[k]  = dcache2lsu_store_resps_valid[k];
      st_rbusy_w[k]   = dcache2lsu_store_retry_busy[k];
    end
    cm_valid_w = rob_commit_valid;
  end

  logic [XLEN_BITS-1:0] sta_vaddr_w [NST];
  logic [NLD-1:0] dcl_req_valid_w, dcl_req_pa_known_w, dcl_req_replay_w;
  logic [NLD-1:0] dcl_req_utag_v_w, dcl_req_utag_byp_w, dtlb2dc_ok_w;
  logic [NST_DC-1:0] dcs_req_valid_w, dcs_req_utag_v_w;
  lp_vio_req_t    vio_req_w [NST];

  lp_core u_core (
    .clk(clk), .rst_n(rst_n), .eff_asid(eff_asid),
    .cm_valid(cm_valid_w), .cm_type(rob_commit_uop_type), .cm_amo_op(rob_commit_uop_amo_op),
    .cm_stq_idx(rob_commit_uop_stq_idx),
    .cm_rob_idx(rob_commit_uop_rob_idx), .cm_rob_flag(rob_commit_uop_rob_flag),
    .rb_flush(rob_bcast_flush), .rb_exception(rob_bcast_exception), .rb_flush_now(rob_flush_now),
    .rb_head_valid(rob_bcast_head_valid),
    .rb_head_rob_idx(rob_bcast_head_rob_idx), .rb_hi_valid(rob_bcast_head_incomplete_valid),
    .rb_hi_rob_idx(rob_bcast_head_incomplete_rob_idx), .dec_mispred(dec_bcast_mispred),
    .dec_rob_idx(dec_bcast_redirect_rob_idx), .dec_rob_flag(dec_bcast_redirect_rob_flag),
    .dis_ld(dis_ld), .dis_st(dis_st), .dis_amo_rmw(dis2lsu_amo_rmw), .dis_amo_op(dis2lsu_amo_op),
    .sdw(std_w), .agl(agl), .ags(ags),
    .rr_ld_ldq_idx(rr_ld_ldq_idx), .rr_ld_rob_idx(rr_ld_rob_idx), .rr_ld_rob_flag(rr_ld_rob_flag),
    .fpu_due_now_bank(exu_fpu_due_now_bank), .fpu_due_next_bank(exu_fpu_due_next_bank),
    .f2i_due_now_bank(exu_f2i_due_now_bank), .f2i_due_next_bank(exu_f2i_due_next_bank),
    .periph_is_mmio(peripheral_resp_is_mmio), .periph_rdata(peripheral_resp_mmio_rdata),
    .periph_ready(peripheral_resp_ready),
    .dcl_valid(dcl_valid_w), .dcl_req_id(dcache2lsu_load_resps_req_id), .dcl_data(dcache2lsu_load_resps_data),
    .dcl_replay(dcache2lsu_load_resps_replay),
    .dcl_s3_valid(dcl_s3_valid_w), .dcl_s3_req_id(dcache2lsu_s3_resps_req_id),
    .dcl_s3_replay(dcache2lsu_s3_resps_replay), .dcl_s3_verify_fail(dcl_s3_verify_fail_w),
    .dcl_s3_utag_misp(dcl_s3_utag_misp_w), .dcl_s3_wb_fwd(dcl_s3_wb_fwd_w),
    .dcl_s3_tlb_cancel(dcl_s3_tlb_cancel_w),
    .dcl_wbf_valid(dcl_wbf_valid_w), .dcl_wbf_req_id(dcache2lsu_wb_fwd_req_id), .dcl_wbf_data(dcache2lsu_wb_fwd_data),
    .dcs_valid(dcs_valid_w), .dcs_req_id(dcache2lsu_store_resps_req_id),
    .dcs_replay(dcache2lsu_store_resps_replay), .fill_valid(dcache2lsu_mshr_fill),
    .fill_line(dcache2lsu_mshr_fill_line), .ld_retry_busy(ld_rbusy_w), .st_retry_busy(st_rbusy_w),
    .mmu_valid(mmu2lsu_resp_valid), .mmu_paddr(mmu2lsu_resp_paddr),
    .mmu_paddr_p1(mmu2lsu_resp_paddr_p1), .mmu_paddr_m1(mmu2lsu_resp_paddr_m1),
    .mmu_mmio(mmu2lsu_resp_mmio), .mmu_pa_ovf(mmu2lsu_resp_pa_ovf),
    .mmu_result(mmu2lsu_resp_result), .mmu_entry(mmu2lsu_resp_entry_idx),
    .o_stq_tail(lsu2dis_stq_tail), .o_stq_tail_flag(lsu2dis_stq_tail_flag), .o_stq_free(lsu2dis_stq_free),
    .o_ldq_free(lsu2dis_ldq_free), .o_ldq_alloc_valid(lsu2dis_ldq_alloc_valid), .o_ldq_alloc_idx(lsu2dis_ldq_alloc_idx),
    .o_rq_active(lsu2iss_rq_active),
    .o_committed_store_pending(lsu2rob_committed_store_pending),
    .o_wk_valid(lsu2iss_wake_valid), .o_wk_preg(lsu2iss_wake_preg), .o_l2_spec_w(lsu2iss_l2spec_mask),
    .o_cn_valid(lsu2iss_cancel_valid),
    .o_cn_preg(lsu2iss_cancel_preg),
    .wb_valid(lsu2exe_wb_valid), .wb_diag(lsu2exe_wb_uop_diag_val), .wb_result(lsu2exe_wb_uop_result),
    .wb_dest(lsu2exe_wb_uop_dest_preg), .wb_rob(lsu2exe_wb_uop_rob_idx),
    .wb_rob_flag(lsu2exe_wb_uop_rob_flag),
    .wb_dest_en(lsu2exe_wb_uop_dest_en), .wb_pf_load(lsu2exe_wb_uop_page_fault_load),
    .wb_pf_store(lsu2exe_wb_uop_page_fault_store),
    .wb_ma_load(lsu2exe_wb_uop_misalign_load),
    .wb_ma_store(lsu2exe_wb_uop_misalign_store),
    .wb_isw(lsu2exe_wb_uop_is_w),
    .wb_ish(lsu2exe_wb_uop_is_h),
    .lsu_byp_valid(lsu2prf_byp_valid),
    .lsu_byp_dest(lsu2prf_byp_dest_preg),
    .lsu_byp_result(lsu2prf_byp_result),
    .lsu_byp_isw(lsu2prf_byp_is_w),
    .lsu_byp_ish(lsu2prf_byp_is_h),
    .o_vio_req(vio_req_w),
    .sta_valid(lsu2exe_sta_wb_valid), .sta_vaddr(sta_vaddr_w),
    .sta_rob(lsu2exe_sta_wb_uop_rob_idx), .sta_rob_flag(lsu2exe_sta_wb_uop_rob_flag),
    .sta_pf(lsu2exe_sta_wb_uop_page_fault_store),
    .sta_ma(lsu2exe_sta_wb_uop_misalign_store),
    .per_is_mmio(peripheral_req_is_mmio), .per_wen(peripheral_req_wen), .per_addr(peripheral_req_mmio_addr),
    .per_wdata(peripheral_req_mmio_wdata), .per_func3(peripheral_req_mmio_func3),
    .dcl_req_valid(dcl_req_valid_w), .dcl_req_pa_known(dcl_req_pa_known_w), .dcl_req_replay(dcl_req_replay_w),
    .dcl_req_addr(lsu2dcache_load_ports_addr),
    .dcl_req_pc(lsu2dcache_load_ports_pc), .dcl_req_va(lsu2dcache_load_ports_va),
    .dcl_req_id_o(lsu2dcache_load_ports_req_id),
    .dcl_req_utag(lsu2dcache_load_ports_utag), .dcl_req_utag_v(dcl_req_utag_v_w), .dcl_req_utag_byp(dcl_req_utag_byp_w),
    .dcs_req_valid(dcs_req_valid_w), .dcs_req_addr(lsu2dcache_store_ports_addr),
    .dcs_req_vcolor(lsu2dcache_store_ports_vcolor), .dcs_req_data(lsu2dcache_store_ports_data),
    .dcs_req_strb(lsu2dcache_store_ports_strb),
    .dcs_req_id_o(lsu2dcache_store_ports_req_id),
    .dcs_req_utag(lsu2dcache_store_ports_utag), .dcs_req_utag_v(dcs_req_utag_v_w),
    .dtlb2dc_ok(dtlb2dc_ok_w), .dtlb2dc_pa(dtlb2dc_pa), .dtlb2dc_eff_asid(dtlb2dc_eff_asid),
    .mmu_req_valid(lsu2mmu_req_valid), .mmu_req_vaddr(lsu2mmu_req_vaddr), .mmu_req_idx(lsu2mmu_req_entry_idx),
    .mmu_req_st(lsu2mmu_req_is_store), .mmu_req_is_pf(lsu2mmu_req_is_pf),
    .pf_xq_v, .pf_xq_va, .pf_xq_llc,
    .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor, .pf_xans_utag, .pf_xans_utag_v
`ifdef RVFI
`ifndef SYNTHESIS
    ,
    .rvfi_amo_wr_v(rvfi_amo_wr_v), .rvfi_amo_rob_idx(rvfi_amo_rob_idx), .rvfi_amo_wdata(rvfi_amo_wdata)
`endif
`endif
  );

  for (genvar i = 0; i < NLD; i++) begin : g_dcl
    assign lsu2dcache_load_ports_valid[i]    = dcl_req_valid_w[i];
    assign lsu2dcache_load_ports_pa_known[i] = dcl_req_pa_known_w[i];
    assign lsu2dcache_load_ports_replay[i]   = dcl_req_replay_w[i];
    assign lsu2dcache_load_ports_utag_v[i]   = dcl_req_utag_v_w[i];
    assign lsu2dcache_load_ports_utag_byp[i] = dcl_req_utag_byp_w[i];
    assign dtlb2dc_ok[i]                     = dtlb2dc_ok_w[i];
  end
  for (genvar i = 0; i < NST_DC; i++) begin : g_dcs_req
    assign lsu2dcache_store_ports_valid[i]  = dcs_req_valid_w[i];
    assign lsu2dcache_store_ports_utag_v[i] = dcs_req_utag_v_w[i];
  end
  for (genvar i = 0; i < NST; i++) begin : g_dcs
    assign lsu2exe_sta_wb_uop_diag_val[i] = sta_vaddr_w[i];
    assign lsu2exe_sta_wb_uop_result[i] = sta_vaddr_w[i];
    assign lsu2exe_vio_req[i] = '{
      valid:    vio_req_w[i].valid,
      rob_idx:  vio_req_w[i].rob_idx,
      rob_flag: vio_req_w[i].rob_flag
    };
  end

endmodule

`default_nettype wire
