// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (staged LSU: wiring of L1 / L2 / write-back / replay / drain, docs/anal
`default_nettype none

module lp_core
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::replay_wait;
(
  input  logic                clk,
  input  logic                rst_n,
  input  logic [15:0]         eff_asid,       // A1 Scheme A: effective Sv39 ASID (0 in M-mode / bare)
  // ROB / IDU broadcasts, commit
  input  logic [NCM-1:0]      cm_valid,
  input  logic [4:0]          cm_type [NCM],
  input  logic [4:0]          cm_amo_op [NCM],
  input  logic [SQW-1:0]      cm_stq_idx [NCM],
  input  logic [ROBW-1:0]     cm_rob_idx [NCM],
  input  logic [NCM-1:0]      cm_rob_flag,
  input  logic                rb_flush,
  input  logic                rb_exception,
  input  logic                rb_flush_now,   // the flush decided in this cycle: qualifies the store commits
  input  logic                rb_head_valid,
  input  logic [ROBW-1:0]     rb_head_rob_idx,
  input  logic                rb_hi_valid,
  input  logic [ROBW-1:0]     rb_hi_rob_idx,
  input  logic                dec_mispred,
  input  logic [ROBW-1:0]     dec_rob_idx,
  input  logic                dec_rob_flag,
  // dispatch, EXU
  input  lp_dis_ld_t          dis_ld [NDIS],
  input  lp_dis_st_t          dis_st [NDIS],
  input  logic                dis_amo_rmw,
  input  logic [4:0]          dis_amo_op,
  input  lp_std_t             sdw [NSD],
  input  lp_agu_ld_t          agl [NLD],
  input  lp_agu_st_t          ags [NST],
  input  logic [LMW-1:0]      rr_ld_ldq_idx  [NLD],
  input  logic [ROBW-1:0]     rr_ld_rob_idx  [NLD],
  input  logic [NLD-1:0]      rr_ld_rob_flag,
  // EXP-121 + v4a_2p2_lsu2: pure-FF FPU & Port-15 F2I per-write-bank due counts for admission & WBP pick
  input  logic [1:0]          fpu_due_now_bank  [FPRF_WR_BANK_NUM],
  input  logic [1:0]          fpu_due_next_bank [FPRF_WR_BANK_NUM],
  input  logic [PRF_BANK_NUM-1:0] f2i_due_now_bank,
  input  logic [PRF_BANK_NUM-1:0] f2i_due_next_bank,
  // peripheral response
  input  logic                periph_is_mmio,
  input  logic [XLEN_BITS-1:0]         periph_rdata,
  // DCache
  input  logic [NLD-1:0]      dcl_valid,
  input  logic [31:0]         dcl_req_id [NLD],
  input  logic [XLEN_BITS-1:0]         dcl_data [NLD],
  input  logic [1:0]          dcl_replay [NLD],
  input  logic [NLD-1:0]      dcl_s3_valid,
  input  logic [31:0]         dcl_s3_req_id [NLD],
  input  logic [1:0]          dcl_s3_replay [NLD],
  input  logic [NLD-1:0]      dcl_s3_verify_fail,
  input  logic [NLD-1:0]      dcl_s3_utag_misp,
  input  logic [NLD-1:0]      dcl_s3_wb_fwd,
  input  logic [NLD-1:0]      dcl_s3_tlb_cancel,
  input  logic [NLD-1:0]      dcl_wbf_valid,
  input  logic [31:0]         dcl_wbf_req_id [NLD],
  input  logic [XLEN_BITS-1:0] dcl_wbf_data [NLD],
  input  logic [NST_DC-1:0]   dcs_valid,
  input  logic [31:0]         dcs_req_id [NST_DC],
  input  logic [1:0]          dcs_replay [NST_DC],
  input  logic                fill_valid,
  input  logic [LINEW-1:0]    fill_line,
  input  logic [NLD-1:0]      ld_retry_busy,
  input  logic [NST_DC-1:0]   st_retry_busy,
  // MMU
  input  logic [LSU_AGU_COUNT-1:0] mmu_valid,
  input  logic [PA_BITS-1:0]       mmu_paddr [LSU_AGU_COUNT],
  input  logic [PA_ADJ_W-1:0]      mmu_paddr_p1 [LSU_AGU_COUNT],
  input  logic [PA_ADJ_W-1:0]      mmu_paddr_m1 [LSU_AGU_COUNT],
  input  logic [LSU_AGU_COUNT-1:0] mmu_mmio,
  input  logic [LSU_AGU_COUNT-1:0] mmu_pa_ovf,
  input  logic [1:0]               mmu_result [LSU_AGU_COUNT],
  input  logic [5:0]               mmu_entry [LSU_AGU_COUNT],
  // outputs
  output logic [SQW-1:0]      o_stq_tail,
  output logic                o_stq_tail_flag,
  output logic [CNTW-1:0]     o_stq_free,
  output logic [CNTW-1:0]     o_ldq_free,
  output logic [NDIS-1:0]     o_ldq_alloc_valid,
  output logic [LMW-1:0]      o_ldq_alloc_idx [NDIS],
  output logic [RQCW-1:0]     o_rq_active,
  output logic                o_committed_store_pending,
  // Wake-ups of the load consumers: [0..NLD-1] L1 spec, [NLD..2*NLD-1] L3, [2*NLD..3*NLD-1] L2b/L2a, [3*NLD..NWK-1] WBP
  output logic [NWK-1:0]      o_wk_valid,
  output logic [PRFW-1:0]     o_wk_preg [NWK],
  output logic [NLD-1:0]      o_l2_spec_w,
  output logic [NLD-1:0]      o_cn_valid,
  output logic [PRFW-1:0]     o_cn_preg [NLD],
  output logic [NLD-1:0]      wb_valid,
  output logic [XLEN_BITS-1:0]         wb_diag [NLD],
  output logic [XLEN_BITS-1:0]         wb_result [NLD],
  output logic [PRFW-1:0]     wb_dest [NLD],
  output logic [ROBW-1:0]     wb_rob [NLD],
  output logic [NLD-1:0]      wb_rob_flag,
  output logic [NLD-1:0]      wb_dest_en,
  output logic [NLD-1:0]      wb_pf_load,
  output logic [NLD-1:0]      wb_pf_store,
  output logic [NLD-1:0]      wb_ma_load,
  output logic [NLD-1:0]      wb_ma_store,
  output logic [NLD-1:0]      wb_isw,
  output logic [NLD-1:0]      wb_ish,
  // Fast Track 3: direct-L3 bypass to u_prf (bypasses 32-lv lp_wb & s3_fail)
  output logic [NLD-1:0]      lsu_byp_valid,
  output logic [PRFW-1:0]     lsu_byp_dest   [NLD],
  output logic [XLEN_BITS-1:0] lsu_byp_result [NLD],
  output logic [NLD-1:0]      lsu_byp_isw,
  output logic [NLD-1:0]      lsu_byp_ish,
  output lp_vio_req_t         o_vio_req [NST],
  output logic [NST-1:0]      sta_valid,
  output logic [XLEN_BITS-1:0]         sta_vaddr [NST],
  output logic [ROBW-1:0]     sta_rob [NST],
  output logic [NST-1:0]      sta_rob_flag,
  output logic [NST-1:0]      sta_pf,
  output logic [NST-1:0]      sta_ma,
  output logic                per_is_mmio,
  output logic                per_wen,
  output logic [PA_BITS-1:0]  per_addr,
  output logic [XLEN_BITS-1:0]         per_wdata,
  output logic [2:0]          per_func3,
  input  logic                periph_ready,
  output logic [NLD-1:0]      dcl_req_valid,
  output logic [NLD-1:0]      dcl_req_pa_known,
  output logic [NLD-1:0]      dcl_req_replay,
  output logic [PA_BITS-1:0]    dcl_req_addr [NLD],
  output logic [31:0]           dcl_req_pc   [NLD],
  output logic [38:0]           dcl_req_va   [NLD],
  output logic [30:0]           dcl_req_id_o [NLD],
  output logic [UTAGW-1:0]      dcl_req_utag [NLD],
  output logic [NLD-1:0]        dcl_req_utag_v,
  output logic [NLD-1:0]        dcl_req_utag_byp,
  output logic [NST_DC-1:0]     dcs_req_valid,
  output logic [PA_BITS-1:0]    dcs_req_addr   [NST_DC],
  output logic [1:0]            dcs_req_vcolor [NST_DC],
  output logic [DST_DATA_W-1:0] dcs_req_data   [NST_DC],
  output logic [DST_STRB_W-1:0] dcs_req_strb   [NST_DC],
  output logic [SQW-1:0]        dcs_req_id_o   [NST_DC],
  output logic [UTAGW-1:0]      dcs_req_utag   [NST_DC],
  output logic [NST_DC-1:0]     dcs_req_utag_v,
  // A1 Scheme A: Cycle-2 DTLB sideband to DCache / WB / MSHR Stage 2
  output logic [NLD-1:0]        dtlb2dc_ok,
  output logic [PA_BITS-1:0]    dtlb2dc_pa [NLD],
  output logic [15:0]           dtlb2dc_eff_asid,
  output logic [LSU_AGU_COUNT-1:0] mmu_req_valid,
  output logic [XLEN_BITS-1:0]     mmu_req_vaddr [LSU_AGU_COUNT],
  output logic [5:0]               mmu_req_idx [LSU_AGU_COUNT],
  output logic [LSU_AGU_COUNT-1:0] mmu_req_st,
  output logic [LSU_AGU_COUNT-1:0] mmu_req_is_pf,
  input  logic [NLD-1:0]      pf_xq_v,
  input  logic [38:0]         pf_xq_va [NLD],
  input  logic [NLD-1:0]      pf_xq_llc,
  output logic [2:0]          pf_xq_pop,
  output logic [NLD-1:0]      pf_xans_v,
  output logic [LINEW-1:0]    pf_xans_line [NLD],
  output logic [NLD-1:0]      pf_xans_llc,
  output logic [1:0]          pf_xans_vcolor [NLD],
  output logic [UTAGW-1:0]    pf_xans_utag [NLD],
  output logic [NLD-1:0]      pf_xans_utag_v
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  output logic                rvfi_amo_wr_v,
  output logic [ROBW-1:0]     rvfi_amo_rob_idx,
  output logic [XLEN_BITS-1:0] rvfi_amo_wdata
`endif
`endif
);
  // ------------------------------------------------------------------ registers outside the queues
  lp_pl12_t        pl12_q [NLD];
  lp_ps12_t        ps12_q [NST];
  logic [LSU_AGU_COUNT-1:0] c2_lsu_v_q, c2_lsu_st_q;
  logic [XLEN_BITS-1:0]     c2_lsu_va_q  [LSU_AGU_COUNT];
  logic [5:0]               c2_lsu_idx_q [LSU_AGU_COUNT];
  logic [NRP-1:0]  rp_v_q;
  logic [LQW-1:0]  rp_ldq_q [NRP];
  logic            srp_v_q;
  logic [SQW-1:0]  srp_stq_q;
  assign dtlb2dc_eff_asid = eff_asid;

  // ------------------------------------------------------------------ queue state / views
  lp_ldq_t         ldq_q [LQ];
  lp_stq_t         sq [SQ];
  logic [LM-1:0]   meta_empty;
  logic [CNTW-1:0] meta_free_cnt;
  lp_ldmeta_t      ag_meta [NLD];
  logic [LQW-1:0]  ag_rq [NLD];
  lp_rawq_t        rawq_q [RAWQ];
  logic [RAWQ-1:0] rawq_v_q, mdp_trn_keep;
  logic [NLD-1:0]  can_spec;
  logic [RAWQW-1:0] l2a_rawq_slot [NLD];
  logic [LQ-1:0]   empty_w, pipe_st, dcw_st, rpw_st, wb3_st, wbp_st, kill_cur, rdy9;
  localparam int WBP_NCLS = FPRF_WR_BANK_NUM + PRF_BANK_NUM + 1;
  logic [WBP_NCLS-1:0][LQ-1:0] wbp_cls;
  logic [XLEN_BITS-1:0]     res_v [LQ];
  logic [NLD-1:0]  ag_acc;
  logic            mi_v;
  logic [LQW-1:0]  mi_idx;
  logic [PA_BITS-1:0] mi_addr;
  logic [2:0]      mi_func3;
  logic [SQW-1:0]  head_q;
  logic [SQ-1:0]   head_ge_q, head_oh_q;
  logic            head_flag_q;
  /* verilator lint_off UNUSEDSIGNAL */  // count_q / ev_ret / ret_pfx are read by sva_lsu bind / ifndef SYNTHESIS SVA
  logic [CNTW-1:0] count_q;
  logic [SQ-1:0]   ev_ret;
  logic [NRET-1:0] ret_pfx;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CNTW-1:0] ccount_q, tail_tag_q, stq_free_q;
  logic [SQ-1:0]   alive_w, win13, alive_post, alive_fl, cm_go, al_v, done_q_v;
  logic [SQ*NDIS_ST-1:0] al_slot;
  logic [SQ-1:0]   trp_v, d_elig, sd_acc;
  lp_sta_info_t    vw [SQ];
  logic [NST-1:0]  sa_acc;
  logic [S3A_PPN_HW-1:0]  sq_ppn_h  [SQ];
  logic [S3A_PPN_HW-1:0]  sq_va_h6  [SQ];
  logic [S3A_PPN_H5W-1:0] sq_ppn_h5 [SQ];
  // Micro-WCB pure-FF views & events
  logic [WCB_ENQ_W-1:0]   wcb_enq_pop;
  logic [NWCB-1:0]        wcb_valid;
  logic [LINEW-1:0]       wcb_line  [NWCB];
  logic [DST_STRB_W-1:0]  wcb_bmask [NWCB];
  logic [DST_DATA_W-1:0]  wcb_data  [NWCB];
  logic                   wcb_any_valid;
  logic [NWCB-1:0]        wcb_drain_hit_mask;
  lp_wcb_prev_t           wcb_drain_prev;

  // ------------------------------------------------------------------ uncached unit, reservation, lp_amo
  logic            unc_valid_q, unc_is_load_q, unc_is_amo_q, unc_valid_post_resp;
  logic [SQW-1:0]  unc_idx_q;
  logic [PA_BITS-1:0] unc_addr_q;
  logic [XLEN_BITS-1:0] unc_wdata_q;
  logic [2:0]      unc_func3_q;
  logic            rsv_valid_q;
  logic [PA_BITS-1:0] rsv_addr_q;
  logic            resp_fire;
  assign resp_fire = periph_is_mmio && unc_valid_q;

  logic [SQ-1:0]        amo_stq_mask;
  logic                 amo_stq_wr_v;
  logic [XLEN_BITS-1:0] amo_stq_wr_data;
  logic                 amo_want_dcl0, amo_dc_fire;
  logic [PA_BITS-1:0]   amo_dc_addr;
  logic [38:0]          amo_dc_va;
  logic [30:0]          amo_dc_id;
  logic                 amo_mmio_set;
  logic [PA_BITS-1:0]   amo_mmio_addr;
  logic [2:0]           amo_mmio_func3;
  logic [SQW-1:0]       amo_mmio_idx;
  logic                 amo_wb_v, amo_wb_fire, amo_wb_pf, amo_wb_ma, amo_wb_dest_en, amo_wb_rob_flag;
  logic [SQW-1:0]       amo_wb_stq;
  logic [PRFW-1:0]      amo_wb_dest;
  logic [ROBW-1:0]      amo_wb_rob;
  logic [XLEN_BITS-1:0] amo_wb_vaddr, amo_wb_old;

  // ------------------------------------------------------------------ L2a / L2b and DCache responses (P3)
  lp_tl_t          tl_l [NLD], tl_s [NST];
  lp_pl2b_t        pl2b_q [NLD];
  lp_l2dec_t       l2a_dec [NLD], l2b_dec [NLD], l2a_dec_eff [NLD], l2b_dec_eff [NLD];
  logic [1:0]      l2_tlb [NLD];
  logic [NLD-1:0]  l2_mmio;
  logic [PA_BITS-1:0]  l2_paddr [NLD];
  logic [PA_ADJ_W-1:0] l2_paddr_p1 [NLD], l2_paddr_m1 [NLD];
  logic [XLEN_BITS-1:0]     fwd_data [NLD];
  logic [NLD-1:0][XLEN_BITS-1:0] fwd_data_p;
  logic [NLD-1:0]  wbd_l2a, wbd_l2b, wbd_l2b_ep, wbd_l2, l2a_ma_wbp, rs_dir_raw, wbd_v, wbd_hasdata, wbd_raw;
  logic [NLD-1:0]  wbd_from_dc, wbd_fp_defer, wbd_pf, wbd_pa_v, wbd_mmio, wbd_syn_nopa, cam_syn_nopa;
  logic [LQ-1:0]   wbd_idx_oh [NLD];
  logic [PA_BITS-1:0] wbd_paddr [NLD];
  logic [7:0]      wbd_bmask8 [NLD];
  logic [31:0]     wbd_syn_mask [NLD], cam_syn_mask [NLD];
  logic [EPW-1:0]  wbd_ep [NLD];
  logic [ROBW-1:0] wbd_rob_idx [NLD];
  logic [NLD-1:0]  wbd_rob_flag;
  logic [OW-1:0]   wbd_off [NLD];
  logic [2:0]      wbd_f3  [NLD];
  logic [NLD-1:0]  fp_defer_l2b, fp_defer_rs, int_defer_l2b, int_defer_rs, rs_busy_eff, cam_en, cam_unk, cam_mdp_blk;
  logic [SQW:0]    cam_lo_tag [NLD];
  logic [LQW-1:0]  rs_idx [NLD], wbd_idx [NLD];
  logic [XLEN_BITS-1:0]     wbd_data [NLD];
  logic [EPW-1:0]  ldq_ep [LQ];
  logic [FPRF_WR_BANK_NUM-1:0][1:0] fpu_due_now_p;
  lp_s3pend_t      s3_pend_q [NLD], s3_pend_d [NLD];
  always_comb begin
    for (int e = 0; e < LQ; e++) ldq_ep[e] = ldq_q[e].epoch;
    for (int p = 0; p < NLD; p++) fwd_data_p[p] = fwd_data[p];
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) fpu_due_now_p[b] = fpu_due_now_bank[b];
  end
  lp_l2 #(.USE_PRE_SQ_HASH(1'b1)) u_l2 (.clk(clk), .rst_n(rst_n), .pl12(pl12_q),
              .l2_tlb(l2_tlb), .l2_mmio(l2_mmio), .l2_paddr(l2_paddr),
              .l2_paddr_p1(l2_paddr_p1), .l2_paddr_m1(l2_paddr_m1),
              .pipe_st(pipe_st), .ldq_ep(ldq_ep), .sq(sq),
              .sq_ppn_h_in(sq_ppn_h), .sq_va_h6_in(sq_va_h6), .sq_ppn_h5_in(sq_ppn_h5),
              .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q), .alive_w(alive_w),
              .can_spec(can_spec),
              .pl2b_o(pl2b_q), .cam_en(cam_en), .cam_unk(cam_unk),
              .cam_mdp_blk(cam_mdp_blk), .cam_lo_tag(cam_lo_tag),
              .cam_syn_nopa(cam_syn_nopa), .cam_syn_mask(cam_syn_mask),
              .dec_a(l2a_dec), .dec_b(l2b_dec), .wbd_l2b(wbd_l2b), .fwd_data(fwd_data));

  // Wave 9 T2+T8: 72-FF parallel pl2b metadata shadow (zero lp_l2.sv change -> preserves cec_lp_l2 100%!)
  logic [PRFW-1:0] pl2b_dest_q    [NLD];
  logic [ROBW-1:0] pl2b_rob_idx_q [NLD];
  logic [NLD-1:0]  pl2b_rob_flag_q;
  always_ff @(posedge clk) begin
    for (int p = 0; p < NLD; p++) begin
      pl2b_dest_q[p]     <= pl12_q[p].spec_preg;
      pl2b_rob_idx_q[p]  <= pl12_q[p].rob_idx;
      pl2b_rob_flag_q[p] <= pl12_q[p].rob_flag;
    end
  end

  // Wave 9 T2 + v4a_2p2_lsu2: Parallel 2-bit unary cap=2 prefix for L3 FP & INT write-bank admission
  // (L2b p=0..3 > DCache HIT p=0..3). Eliminates serial bused adder chains & 4x24:1 pl2b ldq_q muxes!
  logic [NLD-1:0]  wbd_is_fp, wbd_is_int, wbd_dest_en;
  logic [PRFW-1:0] wbd_dest [NLD];

  function automatic logic [3:0] unary_cap2_allow4(
    input logic       ge1,
    input logic       ge2,
    input logic [2:0] req
  );
    logic [3:0] al;
    logic       none2, le1_3, none3;
    none2 = !req[0] && !req[1];
    none3 = none2 && !req[2];
    le1_3 = ~((req[0] & req[1]) | (req[0] & req[2]) | (req[1] & req[2]));
    al[0] = ge1;
    al[1] = ge2 || (ge1 && !req[0]);
    al[2] = (ge2 && !(req[0] && req[1])) || (ge1 && none2);
    al[3] = (ge2 && le1_3) || (ge1 && none3);
    return al;
  endfunction

  always_comb begin
    logic [FPRF_WR_BANK_NUM-1:0]           cap_ge1, cap_ge2, rem2_ge1, rem2_ge2;
    logic [FPRF_WR_BANK_NUM-1:0][NLD-1:0]  l2b_b_req, l2b_b_al, rs_b_req, rs_b_al;
    logic [PRF_BANK_NUM-1:0]               icap_ge1, icap_ge2, irem2_ge1, irem2_ge2;
    logic [PRF_BANK_NUM-1:0][NLD-1:0]      l2b_ib_req, l2b_ib_al, rs_ib_req, rs_ib_al;
    logic [NLD-1:0]                        l2b_is_fp, l2b_is_int, rs_is_fp, rs_is_int, wbd_l2a_raw;
    logic [1:0]                            l2b_bank [NLD], rs_bank [NLD];

    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      cap_ge2[b] = (fpu_due_next_bank[b] == 2'd0);
      cap_ge1[b] = (fpu_due_next_bank[b] <= 2'd1);
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      icap_ge2[b] = !f2i_due_next_bank[b];
      icap_ge1[b] = 1'b1;
    end

    // Pass 1 (parallel across banks 0..3): L2b STLF / WCB forwards (pure-FF pl2b_dest_q!)
    for (int p = 0; p < NLD; p++) begin
      l2b_is_fp[p]  = (pl2b_dest_q[p] >= PRFW'(FP_TAG_BASE));
      l2b_is_int[p] = (pl2b_dest_q[p] != PRFW'(0)) && (pl2b_dest_q[p] < PRFW'(PRF_NUM));
      l2b_bank[p]   = pl2b_dest_q[p][1:0];
    end
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      logic l2b_zero_b, l2b_le1_b;
      for (int p = 0; p < NLD; p++) begin
        l2b_b_req[b][p] = wbd_l2b[p] && l2b_is_fp[p] && (l2b_bank[p] == 2'(b));
      end
      l2b_b_al[b] = unary_cap2_allow4(cap_ge1[b], cap_ge2[b], l2b_b_req[b][2:0]);
      l2b_zero_b  = ~(|l2b_b_req[b]);
      l2b_le1_b   = ~((l2b_b_req[b][0] & l2b_b_req[b][1]) | (l2b_b_req[b][0] & l2b_b_req[b][2]) |
                      (l2b_b_req[b][0] & l2b_b_req[b][3]) | (l2b_b_req[b][1] & l2b_b_req[b][2]) |
                      (l2b_b_req[b][1] & l2b_b_req[b][3]) | (l2b_b_req[b][2] & l2b_b_req[b][3]));
      rem2_ge2[b] = cap_ge2[b] && l2b_zero_b;
      rem2_ge1[b] = (cap_ge2[b] && l2b_le1_b) || (cap_ge1[b] && l2b_zero_b);
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      logic l2b_izero_b, l2b_ile1_b;
      for (int p = 0; p < NLD; p++) begin
        l2b_ib_req[b][p] = wbd_l2b[p] && l2b_is_int[p] && (l2b_bank[p] == 2'(b));
      end
      l2b_ib_al[b] = unary_cap2_allow4(icap_ge1[b], icap_ge2[b], l2b_ib_req[b][2:0]);
      l2b_izero_b  = ~(|l2b_ib_req[b]);
      l2b_ile1_b   = ~((l2b_ib_req[b][0] & l2b_ib_req[b][1]) | (l2b_ib_req[b][0] & l2b_ib_req[b][2]) |
                       (l2b_ib_req[b][0] & l2b_ib_req[b][3]) | (l2b_ib_req[b][1] & l2b_ib_req[b][2]) |
                       (l2b_ib_req[b][1] & l2b_ib_req[b][3]) | (l2b_ib_req[b][2] & l2b_ib_req[b][3]));
      irem2_ge2[b] = icap_ge2[b] && l2b_izero_b;
      irem2_ge1[b] = (icap_ge2[b] && l2b_ile1_b) || (icap_ge1[b] && l2b_izero_b);
    end

    for (int p = 0; p < NLD; p++) begin
      logic l2b_defer_p;
      fp_defer_l2b[p]  = wbd_l2b[p] && l2b_is_fp[p]  && !l2b_b_al[l2b_bank[p]][p];
      int_defer_l2b[p] = wbd_l2b[p] && l2b_is_int[p] && !l2b_ib_al[l2b_bank[p]][p];
      l2b_defer_p      = fp_defer_l2b[p] || int_defer_l2b[p];
      l2b_dec_eff[p]   = l2b_dec[p];
      if (l2b_defer_p) l2b_dec_eff[p].act = L2_WBP;
      wbd_l2b_ep[p]    = wbd_l2b[p] && !l2b_defer_p;
      // A1-v2: ZERO DTLB in L2a! Only pure-FF misaligned loads claim wbd_l2a; DTLB PF/miss/MMIO verify in C3!
      wbd_l2a_raw[p] = pl12_q[p].v && pl12_q[p].ma &&
                       pipe_st[pl12_q[p].ldq] && (pl12_q[p].epoch == ldq_q[pl12_q[p].ldq].epoch);
      wbd_l2a[p]     = wbd_l2a_raw[p] && !wbd_l2b_ep[p];
      l2a_ma_wbp[p]  = pl12_q[p].v && pl12_q[p].ma && wbd_l2b_ep[p];
      l2a_dec_eff[p] = l2a_dec[p];
      if (wbd_l2a[p]) l2a_dec_eff[p].act = L2_WBD;
      wbd_l2[p]      = wbd_l2b_ep[p] || wbd_l2a_raw[p];
    end

    // Pass 2 (parallel across banks 0..3): DCache Track-1 fast utag HIT completions (ZERO DTLB!)
    // Track B: DCache S1->S2 load ports are strictly 1-to-1 (q == p, SVA-guarded) + pure-FF l2_alive[p]!
    for (int p = 0; p < NLD; p++) begin
      logic rs_in_range, rs_pl12_same, rs_l2a_dcw;
      rs_in_range  = (dcl_req_id[p][LMW-1:0] < LMW'(LQ));
      rs_idx[p]    = dcl_req_id[p][LQW-1:0];
      rs_pl12_same = l2_alive[p] && (pl12_q[p].ldq == rs_idx[p]) &&
                     (pl12_q[p].epoch == dcl_req_id[p][LMW +: EPW]);
      rs_l2a_dcw   = rs_pl12_same && (l2a_dec[p].act == L2_DCW);
      rs_dir_raw[p] = dcl_valid[p] && !dcl_req_id[p][31] && rs_in_range &&
                      (dcw_st[rs_idx[p]] || rs_l2a_dcw) &&
                      (dcl_req_id[p][LMW +: EPW] == ldq_q[rs_idx[p]].epoch) &&
                      dcl_replay[p] == REPLAY_HIT && !wbd_l2[p];
      rs_is_fp[p]   = !ldq_q[rs_idx[p]].pf && !ldq_q[rs_idx[p]].ma &&
                      (ldq_q[rs_idx[p]].dest_preg >= PRFW'(FP_TAG_BASE));
      rs_is_int[p]  = !ldq_q[rs_idx[p]].pf && !ldq_q[rs_idx[p]].ma &&
                      (ldq_q[rs_idx[p]].dest_preg != PRFW'(0)) &&
                      (ldq_q[rs_idx[p]].dest_preg < PRFW'(PRF_NUM));
      rs_bank[p]    = ldq_q[rs_idx[p]].dest_preg[1:0];
    end

    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      for (int p = 0; p < NLD; p++) begin
        rs_b_req[b][p] = rs_dir_raw[p] && rs_is_fp[p] && (rs_bank[p] == 2'(b));
      end
      rs_b_al[b] = unary_cap2_allow4(rem2_ge1[b], rem2_ge2[b], rs_b_req[b][2:0]);
    end
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      for (int p = 0; p < NLD; p++) begin
        rs_ib_req[b][p] = rs_dir_raw[p] && rs_is_int[p] && (rs_bank[p] == 2'(b));
      end
      rs_ib_al[b] = unary_cap2_allow4(irem2_ge1[b], irem2_ge2[b], rs_ib_req[b][2:0]);
    end

    for (int p = 0; p < NLD; p++) begin
      logic l2a_live_p, l2a_dcw_p, l2a_dcblk_p, l2a_took_l3_p;
      fp_defer_rs[p]  = rs_dir_raw[p] && rs_is_fp[p]  && !rs_b_al[rs_bank[p]][p];
      int_defer_rs[p] = rs_dir_raw[p] && rs_is_int[p] && !rs_ib_al[rs_bank[p]][p];
      // A1-v2: FP/INT-bank-deferred DCache fast hits still enter lp_l3 (fp_defer=1) so C3 verifies PA first!
      rs_busy_eff[p]  = wbd_l2[p];
      wbd_v[p]        = wbd_l2[p] || rs_dir_raw[p];
      wbd_from_dc[p]  = !wbd_l2[p] && rs_dir_raw[p];
      wbd_fp_defer[p] = fp_defer_rs[p] || int_defer_rs[p];
      wbd_idx[p]     = wbd_l2b_ep[p]
                       ? pl2b_q[p].ldq : (wbd_l2a[p] ? pl12_q[p].ldq : rs_idx[p]);
      wbd_ep[p]      = wbd_l2b_ep[p]
                       ? pl2b_q[p].epoch : (wbd_l2a[p] ? pl12_q[p].epoch : dcl_req_id[p][LMW +: EPW]);
      wbd_hasdata[p] = wbd_l2b_ep[p]
                       ? 1'b1 : (wbd_l2a[p] ? 1'b0 : 1'b1);
      // Wave 9 T1+T8 + A1-v2 + v4a: pre-register L3 dest/is_fp/is_int/dest_en/rob into lp_l3
      wbd_dest[p]    = wbd_l2b_ep[p] ? pl2b_dest_q[p]
                                     : (wbd_l2a[p] ? PRFW'(0) : ldq_q[rs_idx[p]].dest_preg);
      wbd_is_fp[p]   = wbd_l2b_ep[p] ? l2b_is_fp[p]
                                     : (wbd_l2a[p] ? 1'b0     : rs_is_fp[p]);
      wbd_is_int[p]  = wbd_l2b_ep[p] ? l2b_is_int[p]
                                     : (wbd_l2a[p] ? 1'b0     : rs_is_int[p]);
      wbd_dest_en[p] = !wbd_l2a[p] && (wbd_dest[p] != PRFW'(0));
      wbd_rob_idx[p] = wbd_l2b_ep[p] ? pl2b_rob_idx_q[p]
                                     : (wbd_l2a[p] ? pl12_q[p].rob_idx : ldq_q[rs_idx[p]].rob_idx);
      wbd_rob_flag[p] = wbd_l2b_ep[p] ? pl2b_rob_flag_q[p]
                                      : (wbd_l2a[p] ? pl12_q[p].rob_flag : ldq_q[rs_idx[p]].rob_flag);
      // A1-v2: latch raw 64b dcl_data[p] directly into l3_data_q; extract_data runs in Cycle 3 Track 1!
      wbd_raw[p]     = !wbd_l2[p];
      wbd_off[p]     = ldq_q[rs_idx[p]].vaddr[OW-1:0];
      wbd_f3[p]      = wbd_l2b_ep[p] ? pl2b_q[p].func3 : ldq_q[rs_idx[p]].func3;
      wbd_data[p]    = wbd_l2b_ep[p] ? fwd_data[p]
                   : (wbd_l2a[p]     ? pl12_q[p].vaddr
                                     : dcl_data[p]);
      // Pre-register one-hot idx, 8-bit lane mask, and C2 DTLB outcome into lp_l3 & s3_pend_q FF D-pins
      // (ZERO DTLB comb in C2; eliminates 8x24:1 ldq_q muxes and 8x64b extract_data in Cycle 3!)
      wbd_idx_oh[p]   = LQ'(1) << wbd_idx[p];
      wbd_bmask8[p]   = byte_mask8(ldq_q[rs_idx[p]].vaddr[2:0], ldq_q[rs_idx[p]].func3);
      begin
        logic rs_pl12_hit_p, rs_tl_hit, rs_tl_pf, rs_tl_mmio;
        // Track B: direct q == p match on pure-FF l2_alive[p] (cuts 24:1 pipe_st & 4-way loop off dcl_req_id!)
        rs_pl12_hit_p = l2_alive[p] && (pl12_q[p].ldq == rs_idx[p]) &&
                        (pl12_q[p].epoch == dcl_req_id[p][LMW +: EPW]);
        rs_tl_hit     = rs_pl12_hit_p && tl_l[p].hit;
        rs_tl_pf      = rs_pl12_hit_p && tl_l[p].pf;
        rs_tl_mmio    = rs_tl_hit && tl_l[p].mmio;
        wbd_pf[p]     = ldq_q[rs_idx[p]].pf   || rs_tl_pf;
        wbd_pa_v[p]   = ldq_q[rs_idx[p]].pa_v || rs_tl_hit;
        wbd_mmio[p]   = rs_tl_hit ? rs_tl_mmio   : ldq_q[rs_idx[p]].mmio;
        wbd_paddr[p]  = rs_tl_hit ? tl_l[p].paddr : ldq_q[rs_idx[p]].paddr;
      end
      // Track L2a -> L3 / s3_pend Sv39 synonym masks (ZERO DTLB!)
      l2a_live_p    = pl12_q[p].v && pipe_st[pl12_q[p].ldq] && (pl12_q[p].epoch == ldq_q[pl12_q[p].ldq].epoch);
      l2a_dcw_p     = l2a_live_p && (l2a_dec_eff[p].act == L2_DCW);
      l2a_dcblk_p   = l2a_live_p && (l2a_dec_eff[p].act == L2_PARK) && pl12_q[p].dcblk;
      l2a_took_l3_p = wbd_v[p] && wbd_from_dc[p] && l2a_dcw_p && (wbd_idx[p] == pl12_q[p].ldq);
      wbd_syn_nopa[p] = l2a_took_l3_p ? cam_syn_nopa[p] : 1'b0;
      wbd_syn_mask[p] = l2a_took_l3_p ? cam_syn_mask[p] : 32'd0;
      s3_pend_d[p]    = '0;
      if (l2a_dcblk_p || (l2a_dcw_p && !l2a_took_l3_p)) begin
        s3_pend_d[p] = '{
          v:              1'b1,
          ldq:            pl12_q[p].ldq,
          ldq_oh:         LQ'(1) << pl12_q[p].ldq,
          epoch:          pl12_q[p].epoch,
          from_dcblk:     l2a_dcblk_p,
          pf:             ldq_q[pl12_q[p].ldq].pf   || tl_l[p].pf,
          pa_v:           ldq_q[pl12_q[p].ldq].pa_v || tl_l[p].hit,
          mmio:           tl_l[p].hit ? tl_l[p].mmio  : ldq_q[pl12_q[p].ldq].mmio,
          paddr:          tl_l[p].hit ? tl_l[p].paddr : ldq_q[pl12_q[p].ldq].paddr,
          bmask8:         byte_mask8(pl12_q[p].vaddr[2:0], pl12_q[p].func3),
          syn_nopa:       cam_syn_nopa[p],
          syn_ppnh5_mask: cam_syn_mask[p]
        };
      end
    end
  end

  always_ff @(posedge clk) begin
    for (int p = 0; p < NLD; p++) begin
      if (!rst_n) s3_pend_q[p] <= '0;
      else        s3_pend_q[p] <= s3_pend_d[p];
    end
  end

  // ------------------------------------------------------------------ L3 register & A1-v2 Cycle-3 Pure-FF Verify
  logic [NLD-1:0]  wbd_kill;
  logic [NLD-1:0]  wbw_v, wbw_v_emit, wbw_busy, s3_fail, wbw_hd;
  logic [NLD-1:0]  wbw_is_fp, wbw_is_int, wbw_dest_en, wbw_isw, wbw_ish, wbw_rob_flag;
  logic [NLD-1:0]  wbw_from_dc, wbw_fp_defer, wbw_pf, wbw_pa_v, wbw_mmio, wbw_syn_nopa;
  logic [1:0]      wbw_fp_bank [NLD];
  logic [PRFW-1:0] wbw_dest [NLD];
  logic [ROBW-1:0] wbw_rob_idx [NLD];
  logic [LQW-1:0]  wbw_idx [NLD];
  logic [LQ-1:0]   wbw_idx_oh [NLD];
  logic [EPW-1:0]  wbw_ep [NLD];
  logic [PA_BITS-1:0] wbw_paddr [NLD];
  logic [7:0]      wbw_bmask8 [NLD];
  logic [31:0]     wbw_syn_mask [NLD];
  logic [XLEN_BITS-1:0]     wbw_data [NLD];
  logic [NWBP-1:0] wb_wp_acc, wb_wp_wk_en;
  logic [LQ-1:0]   wb_wp_oh [NWBP];
  logic [PRFW-1:0] wb_wp_wk_dest [NWBP];
  logic [NLD-1:0]  l1_spec_w;
  lp_l1in_t        l1 [NLD];
  logic [LQW-1:0]  pl2b_idx [NLD];
  lp_c3_act_t      c3_l3_act [NLD], c3_sp_act [NLD], c3_s3_act [NLD], c3_db_act [NLD], c3_act [LQ];
  lp_c3_act_t      c3_l3_act_q [NLD], c3_sp_act_q [NLD], c3_s3_act_q [NLD];
  logic [LQ-1:0]   c3_l3_oh_q [NLD], c3_sp_oh_q [NLD], c3_s3_oh_q [NLD];
  logic [LQW-1:0]  c3_s3_idx [NLD];
  logic [LQ-1:0]   sp_acted_vec;

  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      logic l2b_k, l2a_k, rs_k;
      pl2b_idx[p] = pl2b_q[p].ldq;
      // W10-T2: parallel kill check per L3 source so lp_l3 pre-qualifies l3_v_q (wbw_v = pure FF!)
      l2b_k       = rb_flush || (dec_mispred && ttg_rob_younger(pl2b_rob_idx_q[p], pl2b_rob_flag_q[p],
                                                                dec_rob_idx, dec_rob_flag));
      l2a_k       = rb_flush || (dec_mispred && ttg_rob_younger(pl12_q[p].rob_idx, pl12_q[p].rob_flag,
                                                                dec_rob_idx, dec_rob_flag));
      rs_k        = kill_cur[rs_idx[p]];
      wbd_kill[p] = wbd_l2b_ep[p] ? l2b_k : (wbd_l2a[p] ? l2a_k : rs_k);
    end
  end
  lp_l3 #(.USE_PRE_LIVE(1'b1)) u_l3 (
    .clk(clk), .rst_n(rst_n), .wbd_v(wbd_v), .wbd_kill(wbd_kill), .wbd_idx(wbd_idx), .wbd_ep(wbd_ep),
    .wbd_hasdata(wbd_hasdata), .wbd_raw(wbd_raw), .wbd_off(wbd_off), .wbd_f3(wbd_f3),
    .wbd_data(wbd_data), .wbd_is_fp(wbd_is_fp), .wbd_is_int(wbd_is_int), .wbd_dest(wbd_dest), .wbd_dest_en(wbd_dest_en),
    .wbd_rob_idx(wbd_rob_idx), .wbd_rob_flag(wbd_rob_flag),
    .wbd_from_dc(wbd_from_dc), .wbd_fp_defer(wbd_fp_defer),
    .wbd_idx_oh(wbd_idx_oh), .wbd_pf(wbd_pf), .wbd_pa_v(wbd_pa_v), .wbd_mmio(wbd_mmio),
    .wbd_paddr(wbd_paddr), .wbd_bmask8(wbd_bmask8),
    .wbd_syn_nopa(wbd_syn_nopa), .wbd_syn_mask(wbd_syn_mask),
    .wb3_st(wb3_st), .wbw_v(wbw_v), .wbw_idx(wbw_idx), .wbw_idx_oh(wbw_idx_oh),
    .wbw_ep(wbw_ep), .wbw_hd(wbw_hd),
    .wbw_data(wbw_data), .wbw_is_fp(wbw_is_fp), .wbw_is_int(wbw_is_int), .wbw_fp_bank(wbw_fp_bank),
    .wbw_dest(wbw_dest), .wbw_dest_en(wbw_dest_en), .wbw_isw(wbw_isw), .wbw_ish(wbw_ish),
    .wbw_rob_idx(wbw_rob_idx), .wbw_rob_flag(wbw_rob_flag),
    .wbw_from_dc(wbw_from_dc), .wbw_fp_defer(wbw_fp_defer),
    .wbw_pf(wbw_pf), .wbw_pa_v(wbw_pa_v), .wbw_mmio(wbw_mmio),
    .wbw_paddr(wbw_paddr), .wbw_bmask8(wbw_bmask8),
    .wbw_syn_nopa(wbw_syn_nopa), .wbw_syn_mask(wbw_syn_mask)
  );

  // Fast Track 3: direct-L3 bypass to u_prf (2-gate pure-FF valid, 0-gate dest, 6-lv extract_data)
  assign lsu_byp_valid  = wbw_busy & wbw_dest_en;
  assign lsu_byp_dest   = wbw_dest;
  assign lsu_byp_result = wbw_data;
  assign lsu_byp_isw    = wbw_isw;
  assign lsu_byp_ish    = wbw_ish;

  // A1-v2 + Fast Track 3 (WCB_1C): C3 pure-FF verify for lp_l3[0..NLD-1]; recovery c3_l3_act registered 1c!
  always_comb begin
    // 1. Cycle-3 lp_l3 verify (driven strictly by pure-FF wbw_* outputs from lp_l3)
    s3_fail    = '0;
    wbw_v_emit = '0;
    wbw_busy   = '0;
    for (int p = 0; p < NLD; p++) begin
      logic                   dtlb_pf, dtlb_miss, dtlb_mmio;
      logic                   wcb_prev_hit, wcb_any_hit, wcb_cov, wcb_part, syn_fail, dc_match, dc_fail, fail_p;
      logic [LINEW-1:0]       ld_line;
      logic [2:0]             ld_word;
      logic [7:0]             bm8, prev_m8;
      logic [NWCB-1:0]        khit_v, kcov, kpart;
      logic [XLEN_BITS-1:0]   kdw [NWCB];
      logic [SQW-1:0]         wcb_blk;
      logic [XLEN_BITS-1:0]   wcb_res;
      logic [S3A_PPN_H5W-1:0] l_h5;

      c3_l3_act[p] = '0;
      dtlb_pf      = wbw_pf[p];
      dtlb_miss    = !wbw_pa_v[p] && !dtlb_pf;
      dtlb_mmio    = wbw_pa_v[p] && wbw_mmio[p];
      ld_line      = wbw_paddr[p][PA_BITS-1:DCACHE_OFFSET_BITS];
      ld_word      = wbw_paddr[p][5:3];
      bm8          = wbw_bmask8[p];
      prev_m8      = wcb_drain_prev.bmask[{ld_word, 3'b000} +: 8];
      wcb_prev_hit = wbw_pa_v[p] && !wbw_mmio[p] && wcb_drain_prev.v &&
                     (wcb_drain_prev.line == ld_line) && |(prev_m8 & bm8);
      khit_v       = '0;
      kcov         = '0;
      kpart        = '0;
      wcb_blk      = SQW'(NWCB);
      wcb_res      = '0;
      for (int k = 0; k < NWCB; k++) begin
        logic [7:0] km8;
        logic       khit;
        km8       = wcb_bmask[k][{ld_word, 3'b000} +: 8];
        khit      = wcb_valid[k] && (wcb_line[k] == ld_line) && |(km8 & bm8);
        khit_v[k] = khit;
        kcov[k]   = khit && ((km8 & bm8) == bm8);
        kpart[k]  = khit && !kcov[k];
        kdw[k]    = wcb_data[k][{ld_word, 6'd0} +: XLEN_BITS];
        wcb_res   = wcb_res | ({XLEN_BITS{kcov[k]}} & kdw[k]);
        if (kpart[k]) wcb_blk = SQW'(k);
      end
      wcb_any_hit  = wbw_pa_v[p] && !wbw_mmio[p] && (|khit_v);
      wcb_cov      = wbw_pa_v[p] && !wbw_mmio[p] && !wcb_prev_hit && (|kcov);
      wcb_part     = wbw_pa_v[p] && !wbw_mmio[p] && !wcb_prev_hit && !wcb_cov && (|kpart);
      l_h5         = s3a_ppn_h5(wbw_paddr[p][PA_BITS-1:12]);
      syn_fail     = wbw_pa_v[p] && !wbw_mmio[p] && (wbw_syn_nopa[p] || wbw_syn_mask[p][l_h5]);
      dc_match     = dcl_s3_valid[p] && !dcl_s3_req_id[p][31] &&
                     (dcl_s3_req_id[p][LMW-1:0] == LMW'(wbw_idx[p])) &&
                     (dcl_s3_req_id[p][LMW +: EPW] == wbw_ep[p]);
      dc_fail      = !dc_match || dcl_s3_verify_fail[p];
      fail_p       = 1'b0;

      if (wbw_v[p]) begin
        wbw_busy[p] = !wbw_fp_defer[p];
        if (!wbw_from_dc[p]) begin
          wbw_v_emit[p] = 1'b1;
        end else begin
          fail_p     = dtlb_pf || dtlb_miss || dtlb_mmio || wcb_prev_hit || wcb_any_hit || syn_fail || dc_fail;
          s3_fail[p] = fail_p;
          if (!fail_p) begin
            if (wbw_fp_defer[p]) begin
              c3_l3_act[p].en = 1'b1;
              c3_l3_act[p].st = LS_WBP;
            end else begin
              wbw_v_emit[p] = 1'b1;
            end
          end else begin
            c3_l3_act[p].en = 1'b1;
            if (dtlb_pf) begin
              c3_l3_act[p].st = LS_WBP;
            end else if (dtlb_miss) begin
              c3_l3_act[p].st             = LS_RDY;
              c3_l3_act[p].set_no_l1_spec = 1'b1;
            end else if (dtlb_mmio) begin
              c3_l3_act[p].st = LS_MMW;
            end else if (wcb_prev_hit) begin
              c3_l3_act[p].st = LS_RDY;
            end else if (wcb_cov) begin
              c3_l3_act[p].st      = LS_WBP;
              c3_l3_act[p].set_res = 1'b1;
              c3_l3_act[p].res     = wcb_res;
            end else if (wcb_part) begin
              c3_l3_act[p].st       = LS_RPW;
              c3_l3_act[p].set_park = 1'b1;
              c3_l3_act[p].rcause   = RC_SBUF;
              c3_l3_act[p].blk      = wcb_blk;
              c3_l3_act[p].rwait    = '0;
            end else if (syn_fail) begin
              c3_l3_act[p].st = LS_RDY;
            end else if (dc_match && dcl_s3_wb_fwd[p]) begin
              c3_l3_act[p].st = LS_DCW;
            end else if (dc_match) begin
              c3_l3_act[p].st             = LS_RPW;
              c3_l3_act[p].set_park       = 1'b1;
              c3_l3_act[p].rcause         = RC_DC;
              c3_l3_act[p].blk            = '0;
              c3_l3_act[p].rwait          = replay_wait(dcl_s3_replay[p]);
              c3_l3_act[p].set_rtype      = 1'b1;
              c3_l3_act[p].rtype          = dcl_s3_replay[p];
              c3_l3_act[p].set_utag_rep   = dcl_s3_utag_misp[p];
              c3_l3_act[p].set_no_l1_spec = (dcl_s3_replay[p] != REPLAY_CONFLICT);
            end else begin
              c3_l3_act[p].st = LS_RDY;
            end
          end
        end
      end
    end
  end

  // A1-v2 + Fast Track 3 (WCB_1C): Cycle-3 pure-FF s3_pend_q & dcl_s3 verification;
  //   - from_dcblk (2-gate pure-FF pf/!pa_v/mmio on LS_RPW) stays in Cycle 3 (c3_db_act, ZERO WCB/paddr)
  //   - c3_l3_act (LS_WB3), c3_sp_act (!from_dcblk, LS_DCW), c3_s3_act (LS_DCW) register 1c before lp_ldq!
  always_comb begin
    // 2. Cycle-3 s3_pend_q verify (driven strictly by pure-FF s3_pend_q — ZERO 24:1 ldq_q data/addr mux!)
    sp_acted_vec = '0;
    for (int p = 0; p < NLD; p++) begin
      lp_s3pend_t             sp;
      logic                   live_db, live_dcw, wcb_prev_hit, wcb_cov, wcb_part, syn_fail;
      logic [LINEW-1:0]       ld_line;
      logic [2:0]             ld_word;
      logic [7:0]             bm8, prev_m8;
      logic [NWCB-1:0]        kcov, kpart;
      logic [XLEN_BITS-1:0]   kdw [NWCB];
      logic [SQW-1:0]         wcb_blk;
      logic [XLEN_BITS-1:0]   wcb_res;
      logic [S3A_PPN_H5W-1:0] l_h5;

      sp           = s3_pend_q[p];
      c3_db_act[p] = '0;
      c3_sp_act[p] = '0;
      live_db      = sp.v &&  sp.from_dcblk && |(sp.ldq_oh & rpw_st) && (ldq_q[sp.ldq].epoch == sp.epoch);
      live_dcw     = sp.v && !sp.from_dcblk && |(sp.ldq_oh & dcw_st) && (ldq_q[sp.ldq].epoch == sp.epoch);
      ld_line      = sp.paddr[PA_BITS-1:DCACHE_OFFSET_BITS];
      ld_word      = sp.paddr[5:3];
      bm8          = sp.bmask8;
      prev_m8      = wcb_drain_prev.bmask[{ld_word, 3'b000} +: 8];
      wcb_prev_hit = wcb_drain_prev.v && (wcb_drain_prev.line == ld_line) && |(prev_m8 & bm8);
      kcov         = '0;
      kpart        = '0;
      wcb_blk      = SQW'(NWCB);
      wcb_res      = '0;
      for (int k = 0; k < NWCB; k++) begin
        logic [7:0] km8;
        logic       khit;
        km8      = wcb_bmask[k][{ld_word, 3'b000} +: 8];
        khit     = wcb_valid[k] && (wcb_line[k] == ld_line) && |(km8 & bm8);
        kcov[k]  = khit && ((km8 & bm8) == bm8);
        kpart[k] = khit && !kcov[k];
        kdw[k]   = wcb_data[k][{ld_word, 6'd0} +: XLEN_BITS];
        wcb_res  = wcb_res | ({XLEN_BITS{kcov[k]}} & kdw[k]);
        if (kpart[k]) wcb_blk = SQW'(k);
      end
      wcb_cov  = |kcov;
      wcb_part = !wcb_cov && (|kpart);
      l_h5     = s3a_ppn_h5(sp.paddr[PA_BITS-1:12]);
      syn_fail = sp.syn_nopa || sp.syn_ppnh5_mask[l_h5];

      if (live_db) begin
        if (sp.pf) begin
          c3_db_act[p].en = 1'b1;
          c3_db_act[p].st = LS_WBP;
        end else if (!sp.pa_v) begin
          c3_db_act[p].en             = 1'b1;
          c3_db_act[p].st             = LS_RDY;
          c3_db_act[p].set_no_l1_spec = 1'b1;
        end else if (sp.mmio) begin
          c3_db_act[p].en = 1'b1;
          c3_db_act[p].st = LS_MMW;
        end
      end

      if (live_dcw) begin
        if (sp.pf) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_WBP;
        end else if (!sp.pa_v) begin
          c3_sp_act[p].en             = 1'b1;
          c3_sp_act[p].st             = LS_RDY;
          c3_sp_act[p].set_no_l1_spec = 1'b1;
        end else if (sp.mmio) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_MMW;
        end else if (wcb_prev_hit) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_RDY;
        end else if (wcb_part) begin
          c3_sp_act[p].en       = 1'b1;
          c3_sp_act[p].st       = LS_RPW;
          c3_sp_act[p].set_park = 1'b1;
          c3_sp_act[p].rcause   = RC_SBUF;
          c3_sp_act[p].blk      = wcb_blk;
          c3_sp_act[p].rwait    = '0;
        end else if (wcb_cov) begin
          c3_sp_act[p].en      = 1'b1;
          c3_sp_act[p].st      = LS_WBP;
          c3_sp_act[p].set_res = 1'b1;
          c3_sp_act[p].res     = wcb_res;
        end else if (syn_fail) begin
          c3_sp_act[p].en = 1'b1;
          c3_sp_act[p].st = LS_RDY;
        end
        if (c3_sp_act[p].en) sp_acted_vec = sp_acted_vec | sp.ldq_oh;
      end
    end

    // 3. Cycle-3 dcl_s3 responses for remaining LS_DCW loads (utag miss / L2b-collided fast hit / hidden retry)
    for (int p = 0; p < NLD; p++) begin
      logic [LQW-1:0] ix;
      c3_s3_act[p] = '0;
      c3_s3_idx[p] = dcl_s3_req_id[p][LQW-1:0];
      ix           = dcl_s3_req_id[p][LQW-1:0];
      if (dcl_s3_valid[p] && !dcl_s3_req_id[p][31] && (dcl_s3_req_id[p][LMW-1:0] < LMW'(LQ))) begin
        if (dcw_st[ix] && !sp_acted_vec[ix] &&
            (ldq_q[ix].epoch == dcl_s3_req_id[p][LMW +: EPW])) begin
          if (!dcl_s3_verify_fail[p]) begin
            c3_s3_act[p].en        = 1'b1;
            c3_s3_act[p].st        = LS_WBP;
            c3_s3_act[p].set_rtype = 1'b1;
            c3_s3_act[p].rtype     = REPLAY_HIT;
          end else if (!dcl_s3_wb_fwd[p] && !dcl_s3_tlb_cancel[p]) begin
            c3_s3_act[p].en             = 1'b1;
            c3_s3_act[p].st             = LS_RPW;
            c3_s3_act[p].set_park       = 1'b1;
            c3_s3_act[p].rcause         = RC_DC;
            c3_s3_act[p].blk            = '0;
            c3_s3_act[p].rwait          = replay_wait(dcl_s3_replay[p]);
            c3_s3_act[p].set_rtype      = 1'b1;
            c3_s3_act[p].rtype          = dcl_s3_replay[p];
            c3_s3_act[p].set_utag_rep   = dcl_s3_utag_misp[p];
            c3_s3_act[p].set_no_l1_spec = (dcl_s3_replay[p] != REPLAY_CONFLICT);
          end
        end
      end
    end
  end

  // Fast Track 3 (WCB_1C): 1-cycle pipeline registers breaking u_wcb/line_q & l3_paddr_q -> u_core -> u_ldq!
  always_ff @(posedge clk) begin
    for (int p = 0; p < NLD; p++) begin
      if (!rst_n) begin
        c3_l3_act_q[p] <= '0;
        c3_sp_act_q[p] <= '0;
        c3_s3_act_q[p] <= '0;
        c3_l3_oh_q[p]  <= '0;
        c3_sp_oh_q[p]  <= '0;
        c3_s3_oh_q[p]  <= '0;
      end else begin
        c3_l3_act_q[p] <= c3_l3_act[p];
        c3_sp_act_q[p] <= c3_sp_act[p];
        c3_s3_act_q[p] <= c3_s3_act[p];
        c3_l3_oh_q[p]  <= wbw_idx_oh[p];
        c3_sp_oh_q[p]  <= s3_pend_q[p].ldq_oh;
        c3_s3_oh_q[p]  <= LQ'(1) << c3_s3_idx[p];
      end
    end
  end

  // Flat 1-level one-hot OR-reduce per ReplayQueue entry from pure FFs (c3_*_q + 2-gate pure-FF c3_db_act)
  always_comb begin
    localparam int C3AW = $bits(lp_c3_act_t);
    for (int e = 0; e < LQ; e++) begin
      logic [C3AW-1:0] acc;
      acc = '0;
      for (int p = 0; p < NLD; p++) begin
        logic hl3, hsp, hs3, hdb;
        hl3 = c3_l3_act_q[p].en && c3_l3_oh_q[p][e] && wb3_st[e];
        hsp = c3_sp_act_q[p].en && c3_sp_oh_q[p][e] && dcw_st[e];
        hs3 = c3_s3_act_q[p].en && c3_s3_oh_q[p][e] && dcw_st[e];
        hdb = c3_db_act[p].en   && s3_pend_q[p].ldq_oh[e] && rpw_st[e];
        acc = acc | ({C3AW{hl3}} & C3AW'(c3_l3_act_q[p]))
                  | ({C3AW{hsp}} & C3AW'(c3_sp_act_q[p]))
                  | ({C3AW{hs3}} & C3AW'(c3_s3_act_q[p]))
                  | ({C3AW{hdb}} & C3AW'(c3_db_act[p]));
      end
      c3_act[e] = lp_c3_act_t'(acc);
    end
  end
`ifndef SYNTHESIS
  for (genvar p = 0; p < NLD; p++) begin : g_c3_shadow_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      (wbw_v[p] && wbw_from_dc[p]) |->
        ((wbw_pf[p] == ldq_q[wbw_idx[p]].pf) &&
         (wbw_pa_v[p] == ldq_q[wbw_idx[p]].pa_v) &&
         (!wbw_pa_v[p] || ((wbw_mmio[p] == ldq_q[wbw_idx[p]].mmio) &&
                           (wbw_paddr[p] == ldq_q[wbw_idx[p]].paddr)))))
      else $error("[lp_core] l3 C3 DTLB shadow mismatch on port %0d", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (s3_pend_q[p].v && (ldq_q[s3_pend_q[p].ldq].epoch == s3_pend_q[p].epoch) &&
       (s3_pend_q[p].from_dcblk ? rpw_st[s3_pend_q[p].ldq] : dcw_st[s3_pend_q[p].ldq])) |->
        ((s3_pend_q[p].pf == ldq_q[s3_pend_q[p].ldq].pf) &&
         (s3_pend_q[p].pa_v == ldq_q[s3_pend_q[p].ldq].pa_v) &&
         (!s3_pend_q[p].pa_v || ((s3_pend_q[p].mmio == ldq_q[s3_pend_q[p].ldq].mmio) &&
                                 (s3_pend_q[p].paddr == ldq_q[s3_pend_q[p].ldq].paddr)))))
      else $error("[lp_core] s3_pend C3 DTLB shadow mismatch on port %0d", p);
  end
  for (genvar e = 0; e < LQ; e++) begin : g_c3_oh_sva
    logic [4*NLD-1:0] c3_src_e;
    always_comb begin
      for (int p = 0; p < NLD; p++) begin
        c3_src_e[p]         = c3_l3_act_q[p].en && c3_l3_oh_q[p][e] && wb3_st[e];
        c3_src_e[NLD + p]   = c3_sp_act_q[p].en && c3_sp_oh_q[p][e] && dcw_st[e];
        c3_src_e[2*NLD + p] = c3_s3_act_q[p].en && c3_s3_oh_q[p][e] && dcw_st[e];
        c3_src_e[3*NLD + p] = c3_db_act[p].en   && s3_pend_q[p].ldq_oh[e] && rpw_st[e];
      end
    end
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(c3_src_e))
      else $error("[lp_core] c3_act[%0d] multiple Cycle-3 writers: %b", e, c3_src_e);
  end
`endif
  logic [7:0]      ag_pc8 [NLD];
  lp_wake #(.USE_PRE_META(1'b1)) u_wake (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .l1(l1), .ag_pc8(ag_pc8), .ld_retry_busy(ld_retry_busy),
    .pl12(pl12_q), .pl2b_idx(pl2b_idx), .pipe_st(pipe_st), .ldq_q(ldq_q),
    .wbd_v(wbd_v), .wbd_from_dc(wbd_from_dc), .wbd_fp_defer(wbd_fp_defer),
    .wbd_idx(wbd_idx), .wbd_l2b_ep(wbd_l2b_ep),
    .wbw_v(wbw_v_emit), .wbw_idx(wbw_idx),
    .c3_s3_fail(s3_fail), .l3_from_dc(wbw_from_dc), .l3_rob_idx(wbw_rob_idx), .l3_rob_flag(wbw_rob_flag),
    .pl2b_dest(pl2b_dest_q), .pl2b_rob_idx(pl2b_rob_idx_q), .pl2b_rob_flag(pl2b_rob_flag_q),
    .l3_dest(wbw_dest), .l3_dest_en(wbw_dest_en),
    .wp_wk_dest(wb_wp_wk_dest), .wp_wk_en(wb_wp_wk_en),
    .wp_acc(wb_wp_acc), .wp_oh(wb_wp_oh),
    .l1_spec_w(l1_spec_w), .l2_spec_w(o_l2_spec_w), .wk_valid(o_wk_valid), .wk_preg(o_wk_preg),
    .cn_valid(o_cn_valid), .cn_preg(o_cn_preg));

  // ------------------------------------------------------------------ write-back (P5)
  logic [LQ-1:0]   wb_go;
  logic [SQ-1:0]   wb_go_s, sc_go;
  logic            lr1_v, sc_clr, lr2_v;
  logic [PA_BITS-1:0] lr1_addr, lr2_addr;
  logic [ROBW-1:0] lr1_rob_idx, lr2_rob_idx;
  logic            lr1_rob_flag, lr2_rob_flag;

  logic [LQ-1:0]   wbp_sel;
  // Purely registered WBP bits (MMIO response writes back next cycle; decouples lp_unc -> lp_wb)
  assign wbp_sel   = wbp_st;
  lp_stq_nc_t      sq_nc;

  lp_wb #(.USE_EXT_SIDECAR(1'b1), .USE_PRE_L3_FP(1'b1), .USE_WBD_BUSY(1'b1),
          .USE_PRE_WBP_CLS(1'b1), .INT_WB_CAP2(1'b1)) u_wb (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .wbd_v(wbw_v_emit), .wbd_idx(wbw_idx), .wbd_hasdata(wbw_hd), .wbd_data(wbw_data),
    .ldq_q(ldq_q), .ldq_res(res_v), .wbp_vec(wbp_sel), .sq(sq), .alive_w(alive_w), .head_ge_q(head_ge_q),
    .rsv_valid(rsv_valid_q), .rsv_addr(rsv_addr_q), .fpu_due_now_bank(fpu_due_now_p),
    .f2i_due_now_bank(f2i_due_now_bank), .sq_nc(sq_nc),
    .l3_is_fp(wbw_is_fp), .l3_is_int(wbw_is_int), .l3_fp_bank(wbw_fp_bank),
    .l3_dest_in(wbw_dest), .l3_dest_en_in(wbw_dest_en),
    .wbd_busy(wbw_busy), .wbp_cls_in(wbp_cls),
    .amo_wb_v(amo_wb_v), .amo_wb_stq(amo_wb_stq), .amo_wb_pf(amo_wb_pf), .amo_wb_ma(amo_wb_ma),
    .amo_wb_dest_en(amo_wb_dest_en), .amo_wb_dest(amo_wb_dest), .amo_wb_rob(amo_wb_rob),
    .amo_wb_rob_flag(amo_wb_rob_flag), .amo_wb_vaddr(amo_wb_vaddr), .amo_wb_old(amo_wb_old),
    .amo_wb_fire(amo_wb_fire),
    .wb_go(wb_go), .wb_go_s(wb_go_s),
    .sc_go(sc_go), .wp_acc(wb_wp_acc), .wp_oh(wb_wp_oh),
    .wp_wk_dest(wb_wp_wk_dest), .wp_wk_en(wb_wp_wk_en),
    .wb_valid(wb_valid), .wb_diag(wb_diag), .wb_result(wb_result), .wb_dest(wb_dest),
    .wb_rob(wb_rob), .wb_rob_flag(wb_rob_flag), .wb_dest_en(wb_dest_en), .wb_pf_load(wb_pf_load),
    .wb_pf_store(wb_pf_store), .wb_ma_load(wb_ma_load), .wb_ma_store(wb_ma_store), .wb_isw(wb_isw), .wb_ish(wb_ish),
    .sta_valid(sta_valid), .sta_vaddr(sta_vaddr), .sta_rob(sta_rob), .sta_rob_flag(sta_rob_flag),
    .sta_pf(sta_pf), .sta_ma(sta_ma),
    .lr1_v(lr1_v), .lr1_addr(lr1_addr), .lr1_rob_idx(lr1_rob_idx), .lr1_rob_flag(lr1_rob_flag), .sc_clr(sc_clr),
    .lr2_v(lr2_v), .lr2_addr(lr2_addr), .lr2_rob_idx(lr2_rob_idx), .lr2_rob_flag(lr2_rob_flag));

  // ------------------------------------------------------------------ L1 & Cycle-2 DTLB (P6 .. P9, P12)
  logic [PA_ADJ_W-1:0]  tl_s_p1 [NST], tl_s_m1 [NST];
  logic [NRP-1:0]       rp_cons, rp_pipe, rp_kill, rp_need_q;
  logic [2:0]           rp_s_rank_q [NRP], rp_p_rank_q [NRP], rp_np_rank_q [NRP];
  logic [NRP-1:0]       rp_s_rank_oh_q [NRP], rp_p_rank_oh_q [NRP];
  logic [NLD-1:0]       ag_kill, l1_kill, l2_alive;
  lp_rp_ent_t           rp_f_q [NRP];
  logic [XLEN_BITS-1:0] srp_vaddr_q;
  logic [40:0]          sq_va41 [SQ];
  logic [EPW-1:0]       ag_epoch [NLD];
  logic [NLD-1:0]       ag_ss_v;
  logic [SSIDW-1:0]     ag_ssid [NLD];
  logic [MDPW-1:0]      ag_mdp [NLD];
  logic [NST-1:0]       s1_v, s1_replay, s1_ma, s2_alive, tl_s_miss;
  logic [SQW-1:0]       s1_stq [NST], s2_stq [NST];
  logic [2:0]           s1_phys [NST];
  logic [XLEN_BITS-1:0] s1_vaddr [NST];
  logic [2:0]           s1_func3 [NST];
  logic [ROBW-1:0]      s1_rob_idx [NST];
  logic [NST-1:0]       s1_rob_flag;
  logic                 srp_cons, srp_ok;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 pf_ld_any, pf_st_any;
  /* verilator lint_on UNUSEDSIGNAL */
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      ag_epoch[i] = ldq_q[ag_rq[i]].epoch;
      ag_ss_v[i]  = ag_meta[i].ss_v;
      ag_ssid[i]  = ag_meta[i].ssid;
      ag_pc8[i]   = ag_meta[i].pc[8:1];
      ag_mdp[i]   = ag_meta[i].mdp;
      ag_kill[i]  = rb_flush || (dec_mispred && ttg_rob_younger(agl[i].rob_idx, agl[i].rob_flag,
                                                                dec_rob_idx, dec_rob_flag));
      l2_alive[i] = pl12_q[i].v && pipe_st[pl12_q[i].ldq] && (ldq_q[pl12_q[i].ldq].epoch == pl12_q[i].epoch);
    end
    for (int k = 0; k < NST; k++) begin
      s1_vaddr[k]    = s1_replay[k] ? srp_vaddr_q          : ags[k].vaddr;
      s1_func3[k]    = s1_replay[k] ? sq[srp_stq_q].func3  : ags[k].func3;
      s1_rob_idx[k]  = s1_replay[k] ? sq[srp_stq_q].rob_idx  : ags[k].rob_idx;
      s1_rob_flag[k] = s1_replay[k] ? sq[srp_stq_q].rob_flag : ags[k].rob_flag;
      s2_stq[k]      = ps12_q[k].stq;
      s2_alive[k]    = ps12_q[k].v && alive_w[ps12_q[k].stq] &&
                       (sq[ps12_q[k].stq].rob_idx  == ps12_q[k].rob_idx) &&
                       (sq[ps12_q[k].stq].rob_flag == ps12_q[k].rob_flag);
    end
    for (int r = 0; r < NRP; r++) begin
      rp_kill[r] = rb_flush || (dec_mispred && ttg_rob_younger(rp_f_q[r].rob_idx, rp_f_q[r].rob_flag,
                                                               dec_rob_idx, dec_rob_flag));
    end
    for (int j = 0; j < SQ; j++) sq_va41[j] = sq[j].vaddr[40:0];
    // Registered replay invariants (guarded by SVA below): eliminates 64:1 pipe_st/sq muxes before lp_l1
    rp_pipe = rp_v_q;
    srp_ok  = srp_v_q;
  end

  lp_l1 #(.USE_PRE_RP_RANK(1'b1), .USE_PRE_C2_DTLB(1'b1)) u_l1 (
    .clk(clk), .rst_n(rst_n), .eff_asid(eff_asid),
    .ag(agl), .ag_acc(ag_acc), .ag_kill(ag_kill), .ag_rq(ag_rq), .ag_epoch(ag_epoch),
    .ag_ss_v(ag_ss_v), .ag_ssid(ag_ssid), .ag_pc8(ag_pc8), .ag_mdp(ag_mdp),
    .sa(ags), .sa_acc(sa_acc),
    .rp_v(rp_v_q), .rp_ldq(rp_ldq_q), .rp_pipe(rp_pipe), .rp_kill(rp_kill), .rp_f(rp_f_q),
    .rp_need_pre(rp_need_q), .rp_s_rank_pre(rp_s_rank_q), .rp_p_rank_pre(rp_p_rank_q),
    .rp_np_rank_pre(rp_np_rank_q), .rp_s_rank_oh_pre(rp_s_rank_oh_q), .rp_p_rank_oh_pre(rp_p_rank_oh_q),
    .srp_v(srp_v_q), .srp_stq(srp_stq_q), .srp_ok(srp_ok),
    .amo_want_dcl0(amo_want_dcl0),
    .pl12(pl12_q), .l2_alive(l2_alive), .ps12(ps12_q), .s2_alive(s2_alive),
    .c2_lsu_v_in(c2_lsu_v_q), .c2_lsu_va_in(c2_lsu_va_q),
    .c2_lsu_idx_in(c2_lsu_idx_q), .c2_lsu_st_in(c2_lsu_st_q),
    .mmu_valid(mmu_valid), .mmu_paddr(mmu_paddr), .mmu_paddr_p1(mmu_paddr_p1), .mmu_paddr_m1(mmu_paddr_m1),
    .mmu_mmio(mmu_mmio), .mmu_pa_ovf(mmu_pa_ovf), .mmu_result(mmu_result), .mmu_entry(mmu_entry),
    .mmu_req_valid(mmu_req_valid), .mmu_req_vaddr(mmu_req_vaddr), .mmu_req_idx(mmu_req_idx),
    .mmu_req_st(mmu_req_st), .mmu_req_is_pf(mmu_req_is_pf),
    .l1(l1), .l1_kill(l1_kill), .rp_cons(rp_cons),
    .s1_v(s1_v), .s1_replay(s1_replay), .s1_stq(s1_stq), .s1_phys(s1_phys), .s1_ma(s1_ma), .srp_cons(srp_cons),
    .tl_l(tl_l), .l2_tlb(l2_tlb), .l2_mmio(l2_mmio),
    .l2_paddr(l2_paddr), .l2_paddr_p1(l2_paddr_p1), .l2_paddr_m1(l2_paddr_m1),
    .dtlb2dc_ok(dtlb2dc_ok), .dtlb2dc_pa(dtlb2dc_pa),
    .tl_s(tl_s), .tl_s_p1(tl_s_p1), .tl_s_m1(tl_s_m1), .tl_s_miss(tl_s_miss),
    .pf_ld_any(pf_ld_any), .pf_st_any(pf_st_any), .pf_xq_v, .pf_xq_va, .pf_xq_llc,
    .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor, .pf_xans_utag, .pf_xans_utag_v);

  // memory speculation: 1-cycle registered post-DTLB 18-bit hashed-PA check + decoupled RawQueue[64] + LSU Store Sets
  logic [NLD-1:0]  l1_launch_pre;
  logic            unk_any;
  logic [SQ-1:0]   has_older_unk;
  logic [SQW-1:0]  sc_rank [NST];
  logic [NST-1:0]  sc_v;
  logic [RAWQ-1:0] vio_new;
  logic [LQ-1:0]   fb_new_v, fb_new_hit;
  lp_dis_ld_t      dis_ldw [NDIS];
  lp_dis_st_t      dis_stw [NDIS];
  lp_sta_chk_t     sta_chk_q [NST], sta_chk_d [NST];

  always_comb begin
    for (int k = 0; k < NST; k++) begin
      logic [SQW-1:0] ix;
      ix                    = ps12_q[k].stq;
      sta_chk_d[k]          = '0;
      sta_chk_d[k].v        = s2_alive[k] && tl_s[k].hit && !tl_s[k].mmio &&
                              !rb_flush && !(dec_mispred && !alive_fl[ix]);
      sta_chk_d[k].stq      = ix;
      sta_chk_d[k].stq_oh   = SQ'(64'd1) << ix;
      sta_chk_d[k].rob_idx  = ps12_q[k].rob_idx;
      sta_chk_d[k].rob_flag = ps12_q[k].rob_flag;
      sta_chk_d[k].pa_h     = s3b_rawq_hash18(tl_s[k].paddr);
      sta_chk_d[k].bmask    = byte_mask8(tl_s[k].paddr[2:0], ps12_q[k].func3);
      sta_chk_d[k].mdp      = sq[ix].mdp;
    end
  end
  always_ff @(posedge clk) begin
    for (int k = 0; k < NST; k++) begin
      if (!rst_n) sta_chk_q[k] <= '0;
      else        sta_chk_q[k] <= sta_chk_d[k];
    end
  end
`ifndef SYNTHESIS
  for (genvar k = 0; k < NST; k++) begin : g_s3b_st_align_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      sta_chk_d[k].v |-> !is_addr_misaligned(tl_s[k].paddr[2:0], ps12_q[k].func3[1:0]))
      else $error("[lp_core] S3b natural-alignment violated on sta_chk[%0d] pa=%h f3=%b",
                  k, tl_s[k].paddr, ps12_q[k].func3);
  end
`endif

  lp_ms u_ms (
    .clk(clk), .rst_n(rst_n), .sq(sq), .alive_w(alive_w), .head_q(head_q), .head_ge_q(head_ge_q),
    .sta_chk_q(sta_chk_q), .dis_ld(dis_ld), .dis_st(dis_st),
    .vio_new(vio_new), .rawq_v_q(rawq_v_q), .rawq_q(rawq_q),
    .fb_new_v(fb_new_v), .fb_new_hit(fb_new_hit),
    .empty_w(empty_w), .ldq_q(ldq_q),
    .unk_any(unk_any), .has_older_unk(has_older_unk),
    .sc_v(sc_v), .sc_rank(sc_rank), .mdp_trn_keep(mdp_trn_keep),
    .dis_ldw(dis_ldw), .dis_stw(dis_stw)
  );

  lp_dis_ld_t dis_ldw_act [NDIS_LD];
  always_comb begin
    for (int i = 0; i < NDIS_LD; i++) dis_ldw_act[i] = dis_ldw[i];
  end

  lp_ldmeta #(.USE_RR_PRE(1'b1)) u_ldmeta (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .dis(dis_ldw_act), .agl(agl),
    .rr_ldq_idx(rr_ld_ldq_idx), .rr_rob_idx(rr_ld_rob_idx), .rr_rob_flag(rr_ld_rob_flag),
    .ag_acc(ag_acc), .ag_meta(ag_meta), .meta_empty(meta_empty), .meta_free_cnt(meta_free_cnt)
  );

  lp_rawq u_rawq (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag), .rb_head_rob_idx(rb_head_rob_idx),
    .head_tag({head_flag_q, head_q}), .unk_any(unk_any), .has_older_unk(has_older_unk),
    .sc_v(sc_v), .sc_rank(sc_rank), .sta_chk_q(sta_chk_q),
    .pl12(pl12_q), .l2_tlb(l2_tlb), .l2_mmio(l2_mmio), .l2_paddr(l2_paddr),
    .pipe_st(pipe_st), .ldq_q(ldq_q),
    .cam_unk(cam_unk), .cam_lo_tag(cam_lo_tag),
    .mdp_trn_keep(mdp_trn_keep),
    .can_spec(can_spec), .l2a_rawq_slot(l2a_rawq_slot),
    .rawq_o(rawq_q), .rawq_v_o(rawq_v_q), .vio_new(vio_new), .vio_req(o_vio_req)
  );

  logic [NLD-1:0]      l1b_dcl_req_valid, l1b_dcl_req_pa_known;
  logic [PA_BITS-1:0]  l1b_dcl_req_addr [NLD];
  logic [30:0]         l1b_dcl_req_id_o [NLD];
  logic [UTAGW-1:0]    l1b_dcl_req_utag [NLD];
  logic [NLD-1:0]      l1b_dcl_req_utag_v, l1b_dcl_req_utag_byp;

  lp_l1b u_l1b (
    .clk(clk), .rst_n(rst_n), .eff_asid(eff_asid),
    .l1(l1), .l1_kill(l1_kill), .ld_retry_busy(ld_retry_busy), .l1_spec_w(l1_spec_w),
    .s1_v(s1_v), .s1_replay(s1_replay), .s1_stq(s1_stq), .s1_phys(s1_phys), .s1_ma(s1_ma),
    .s1_vaddr(s1_vaddr), .s1_func3(s1_func3), .s1_rob_idx(s1_rob_idx), .s1_rob_flag(s1_rob_flag),
    .alive_fl(alive_fl),
    .l1_launch_pre(l1_launch_pre), .dcl_req_valid(l1b_dcl_req_valid),
    .dcl_req_pa_known(l1b_dcl_req_pa_known), .dcl_req_addr(l1b_dcl_req_addr),
    .dcl_req_id_o(l1b_dcl_req_id_o),
    .dcl_req_utag(l1b_dcl_req_utag), .dcl_req_utag_v(l1b_dcl_req_utag_v), .dcl_req_utag_byp(l1b_dcl_req_utag_byp),
    .pl12_q(pl12_q), .ps12_q(ps12_q),
    .c2_lsu_v_q(c2_lsu_v_q), .c2_lsu_va_q(c2_lsu_va_q),
    .c2_lsu_idx_q(c2_lsu_idx_q), .c2_lsu_st_q(c2_lsu_st_q)
  );

  // Port 0 shares idle DCache load slot with 1-entry Post-STQ lp_amo engine (pure-FF amo_dc_fire mux)
  assign dcl_req_valid[0]    = amo_dc_fire ? 1'b1        : l1b_dcl_req_valid[0];
  assign dcl_req_pa_known[0] = amo_dc_fire ? 1'b1        : l1b_dcl_req_pa_known[0];
  assign dcl_req_replay[0]   = amo_dc_fire ? 1'b1
                               : (l1b_dcl_req_valid[0] && l1[0].replay && (ldq_q[l1[0].ldq].rtype != REPLAY_HIT));
  assign dcl_req_addr[0]     = amo_dc_fire ? amo_dc_addr : l1b_dcl_req_addr[0];
  assign dcl_req_pc[0]       = amo_dc_fire ? 32'd0       : (l1[0].replay ? ldq_q[l1[0].ldq].pc : ag_meta[0].pc);
  assign dcl_req_va[0]       = amo_dc_fire ? amo_dc_va   : l1[0].vaddr[38:0];
  assign dcl_req_id_o[0]     = amo_dc_fire ? amo_dc_id   : l1b_dcl_req_id_o[0];
  assign dcl_req_utag[0]     = amo_dc_fire ? '0          : l1b_dcl_req_utag[0];
  assign dcl_req_utag_v[0]   = amo_dc_fire ? 1'b0        : l1b_dcl_req_utag_v[0];
  assign dcl_req_utag_byp[0] = amo_dc_fire ? 1'b1        : l1b_dcl_req_utag_byp[0];

  for (genvar k = 1; k < NLD; k++) begin : g_rpl  // EXP-009/048 + A1 Scheme A
    assign dcl_req_valid[k]    = l1b_dcl_req_valid[k];
    assign dcl_req_pa_known[k] = l1b_dcl_req_pa_known[k];
    assign dcl_req_replay[k]   = l1b_dcl_req_valid[k] && l1[k].replay && (ldq_q[l1[k].ldq].rtype != REPLAY_HIT);
    assign dcl_req_addr[k]     = l1b_dcl_req_addr[k];
    assign dcl_req_pc[k]       = l1[k].replay ? ldq_q[l1[k].ldq].pc : ag_meta[k].pc;
    assign dcl_req_va[k]       = l1[k].vaddr[38:0];
    assign dcl_req_id_o[k]     = l1b_dcl_req_id_o[k];
    assign dcl_req_utag[k]     = l1b_dcl_req_utag[k];
    assign dcl_req_utag_v[k]   = l1b_dcl_req_utag_v[k];
    assign dcl_req_utag_byp[k] = l1b_dcl_req_utag_byp[k];
  end

  // ------------------------------------------------------------------ STA events broadcast to the wake-up (P13)
  // A1 Scheme A: slots [0..NST-1] carry Cycle-1 VA-arrival STA events (sa_acc, pa_v=0);
  // slots [NST..2*NST-1] carry Cycle-2 PA-resolution STA events (ps12_q + tl_s hit/pf/ma).
  lp_sta_info_t sta_info [NSTA_EV];
  logic [SQ-1:0] ev_sta, ev_sc;
  always_comb begin
    ev_sta = '0;
    for (int k = 0; k < NST; k++) begin
      // Cycle 1: VA arrival (partial 12-bit offset known, PA pending Cycle-2 DTLB)
      sta_info[k]          = vw[s1_stq[k]];
      sta_info[k].v        = s1_v[k] && !s1_replay[k];
      sta_info[k].stq      = s1_stq[k];
      sta_info[k].voff_p1  = vw[s1_stq[k]].voff[11:3] + 9'd1;
      sta_info[k].voff_m1  = vw[s1_stq[k]].voff[11:3] - 9'd1;
      sta_info[k].paddr_p1 = PA_ADJ_W'(1);
      sta_info[k].paddr_m1 = {PA_ADJ_W{1'b1}};
      if (sta_info[k].v) ev_sta[s1_stq[k]] = 1'b1;

      // Cycle 2: DTLB PA resolution (hit / pf / ma)
      sta_info[NST + k]          = vw[ps12_q[k].stq];
      sta_info[NST + k].v        = s2_alive[k] && (tl_s[k].hit || tl_s[k].pf || tl_s[k].ma);
      sta_info[NST + k].stq      = ps12_q[k].stq;
      sta_info[NST + k].voff_p1  = vw[ps12_q[k].stq].voff[11:3] + 9'd1;
      sta_info[NST + k].voff_m1  = vw[ps12_q[k].stq].voff[11:3] - 9'd1;
      sta_info[NST + k].pa_v     = tl_s[k].hit ? 1'b1          : vw[ps12_q[k].stq].pa_v;
      sta_info[NST + k].paddr    = tl_s[k].hit ? tl_s[k].paddr : vw[ps12_q[k].stq].paddr;
      sta_info[NST + k].paddr_p1 = tl_s[k].hit ? tl_s_p1[k]    : PA_ADJ_W'(1);
      sta_info[NST + k].paddr_m1 = tl_s[k].hit ? tl_s_m1[k]    : {PA_ADJ_W{1'b1}};
      if (sta_info[NST + k].v) ev_sta[ps12_q[k].stq] = 1'b1;
    end
  end
  assign ev_sc = sc_go;

  // STAEV_REG (model CFG_LSU_STAEV_REG): registered STA / STD events & broadcast views
  logic [SQ-1:0] ev_sta_w, ev_data_w;
  lp_sta_info_t  sta_info_w [NSTA_EV];
  lp_std_t       sdw_w [NSD];
  logic [SQ-1:0] ev_sta_q, ev_data_q;
  lp_sta_info_t  sta_info_q [NSTA_EV];
  lp_std_t       sdw_q [NSD];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ev_sta_q <= '0;
      ev_data_q <= '0;
      for (int k = 0; k < NSTA_EV; k++) sta_info_q[k] <= '0;
      for (int k = 0; k < NSD; k++) sdw_q[k] <= '0;
    end else begin
      ev_sta_q <= ev_sta;
      ev_data_q <= sd_acc;
      for (int k = 0; k < NSTA_EV; k++) sta_info_q[k] <= sta_info[k];
      for (int k = 0; k < NSD; k++) sdw_q[k] <= sdw[k];
    end
  end
  assign ev_sta_w = ev_sta_q;
  assign ev_data_w = ev_data_q;
  for (genvar k = 0; k < NSTA_EV; k++) begin : g_si
    assign sta_info_w[k] = sta_info_q[k];
  end
  for (genvar k = 0; k < NSD; k++) begin : g_sd
    assign sdw_w[k] = sdw_q[k];
  end

  // ------------------------------------------------------------------ queues
  logic [LQ-1:0] rp_pick;
  logic [ROBW-1:0] sq_rob_idx [SQ];
  logic [SQ-1:0]   sq_rob_flag;
  logic [SQ-1:0] srp_take;
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      sq_rob_idx[j]  = sq[j].rob_idx;
      sq_rob_flag[j] = sq[j].rob_flag;
    end
  end

  logic [NDIS_ST-1:0] st_al_req;
  lp_dis_st_t         dis_stw_act [NDIS_ST];
  always_comb begin
    for (int i = 0; i < NDIS_ST; i++) begin
      st_al_req[i]   = dis_st[i].v;
      dis_stw_act[i] = dis_stw[i];
    end
  end

  logic [SQ-1:0] wbd_vec;
  always_comb begin
    for (int j = 0; j < SQ; j++) wbd_vec[j] = sq[j].wbd;
  end

  for (genvar j = 0; j < SQ; j++) begin : g_dq
    assign done_q_v[j] = sq[j].done;
  end
  logic [SQ-1:0] alive_flushed;
  lp_ptr u_ptr (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .cm_valid(cm_valid), .cm_type(cm_type), .cm_amo_op(cm_amo_op), .cm_stq_idx(cm_stq_idx), .wbd_vec(wbd_vec),
    .cm_go(cm_go), .al_req(st_al_req), .al_v(al_v), .al_slot(al_slot),
    .sq_rob_idx(sq_rob_idx), .sq_rob_flag(sq_rob_flag),
    .done_q_vec(done_q_v), .wcb_enq_pop(wcb_enq_pop),
    .ev_ret(ev_ret), .ret_pfx_o(ret_pfx), .head_w(head_q), .head_ge_q(head_ge_q),
    .head_oh_q(head_oh_q), .head_flag_w(head_flag_q),
    .tail_tag_w(tail_tag_q), .stq_free_w(stq_free_q),
    .count_w(count_q), .ccount_w(ccount_q),
    .alive_w(alive_w), .win13(win13), .alive_post(alive_post),
    .alive_flushed(alive_flushed), .alive_fl(alive_fl));

  logic [SQ-1:0] dr_mmio;
  logic fill_en;
  assign fill_en = fill_valid;

  lp_stq #(.USE_EXT_SIDECAR(1'b1)) u_stq (
    .clk(clk), .rst_n(rst_n), .rb_flush(rb_flush_now),
    .stq_head(head_q), .alive_w(alive_w),
    .win13(win13), .cm_go(cm_go),
    .mm_done(resp_fire && !unc_is_load_q), .mm_idx(unc_idx_q),
    .wb_go_s(wb_go_s), .sc_go(sc_go), .rsv_valid(rsv_valid_q), .rsv_addr(rsv_addr_q),
    .sdw(sdw), .ags(ags), .s2_alive(s2_alive), .s2_stq(s2_stq), .tl_s_miss(tl_s_miss), .tl_s(tl_s),
    .al_v(al_v), .al_slot(al_slot), .dis_st(dis_stw_act),
    .dr_mmio(dr_mmio), .srp_take(srp_take),
    .amo_stq_mask(amo_stq_mask), .amo_stq_wr_v(amo_stq_wr_v), .amo_stq_wr_data(amo_stq_wr_data),
    .sq(sq), .sq_nc(sq_nc), .vw(vw), .trp_v(trp_v),
    .d_elig(d_elig), .sd_acc(sd_acc), .sa_acc(sa_acc),
    .sq_ppn_h(sq_ppn_h), .sq_va_h6(sq_va_h6), .sq_ppn_h5(sq_ppn_h5));

  logic [SQ-1:0] stq_va_v, stq_data_v, stq_sc_ok;
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      stq_va_v[j]   = sq[j].pa_v;
      stq_data_v[j] = sq[j].data_v;
      stq_sc_ok[j]  = sq[j].lrsc && (sq[j].sc_pass || sq[j].suppress);
    end
  end

  lp_ldq #(.INT_WB_CAP2(1'b1)) u_ldq (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .mm_go(resp_fire && unc_is_load_q && !unc_is_amo_q), .mm_idx(unc_idx_q[LQW-1:0]), .mm_data(periph_rdata),
    .pl12(pl12_q), .l2a_dec(l2a_dec_eff), .pl2b(pl2b_q), .l2b_dec(l2b_dec_eff),
    .l2b_fwd_data(fwd_data_p), .l2a_ma_wbp(l2a_ma_wbp),
    .dcl_valid(dcl_valid), .dcl_req_id(dcl_req_id), .dcl_data(dcl_data),
    .dcl_replay(dcl_replay), .c3_act(c3_act),
    .dcl_wbf_valid(dcl_wbf_valid), .dcl_wbf_req_id(dcl_wbf_req_id), .dcl_wbf_data(dcl_wbf_data),
    .rs_busy(rs_busy_eff),
    .wb_go(wb_go),
    .cam_en(cam_en), .cam_unk(cam_unk), .cam_mdp_blk(cam_mdp_blk), .l2a_rawq_slot(l2a_rawq_slot),
    .fb_new_v(fb_new_v), .fb_new_hit(fb_new_hit),
    .agl(agl), .ag_acc(ag_acc), .ag_meta(ag_meta), .ag_rq(ag_rq),
    .l1(l1), .tl_l(tl_l), .l1_launch_pre(l1_launch_pre),
    .rb_hi_valid(rb_hi_valid), .rb_hi_rob_idx(rb_hi_rob_idx), .rb_head_valid(rb_head_valid),
    .rb_head_rob_idx(rb_head_rob_idx), .stq_head_tag({head_flag_q, head_q}), .unc_busy(unc_valid_post_resp),
    .head_tag({head_flag_q, head_q}),
    .ev_sta(ev_sta_w), .ev_data(ev_data_w), .ret_pfx('0), .ev_sc(ev_sc),
    .stq_va_v(stq_va_v), .stq_data_v(stq_data_v), .stq_sc_ok(stq_sc_ok),
    .alive_post(alive_w),
    .sta_info(sta_info_w), .sdw(sdw_w), .fill_v(fill_en), .fill_line(fill_line),
    .wcb_valid_q(wcb_valid), .wcb_drain_hit_mask(wcb_drain_hit_mask),
    .rp_pick(rp_pick),
    .q_o(ldq_q), .empty_w(empty_w), .res_v(res_v),
    .pipe_st(pipe_st), .dcw_st(dcw_st), .rpw_st(rpw_st), .wb3_st(wb3_st), .wbp_st(wbp_st), .wbp_cls_o(wbp_cls),
    .kill_cur(kill_cur), .rdy9(rdy9),
    .mi_v(mi_v), .mi_idx(mi_idx), .mi_addr(mi_addr), .mi_func3(mi_func3));

  // ------------------------------------------------------------------ store drain (P13), uncached unit, reservation
  logic [NST_DC-1:0] dcs_busy_in;
  logic              st_set;
  logic [PA_BITS-1:0] st_addr;  logic [XLEN_BITS-1:0] st_wdata;
  logic [2:0]        st_func3;
  logic [SQW-1:0]    st_idx;
  logic [SQ-1:0]     st_mmw;
  always_comb begin
    for (int j = 0; j < SQ; j++) st_mmw[j] = sq[j].mmw;
    dcs_busy_in = st_retry_busy;
  end

  lp_drain u_drain (
    .clk(clk), .rst_n(rst_n), .eff_asid(eff_asid),
    .sq(sq), .d_elig(d_elig), .win13(win13), .head_q(head_q), .head_oh_q(head_oh_q),
    .retry_busy(dcs_busy_in), .unc_busy(unc_valid_q), .dcs_valid(dcs_valid), .dcs_req_id(dcs_req_id),
    .dcs_replay(dcs_replay), .fill_v(fill_en), .fill_line(fill_line),
    .enq_pop(wcb_enq_pop), .dr_mmio(dr_mmio),
    .req_valid(dcs_req_valid), .req_addr(dcs_req_addr), .req_vcolor(dcs_req_vcolor),
    .req_data(dcs_req_data), .req_strb(dcs_req_strb), .req_id(dcs_req_id_o),
    .req_utag(dcs_req_utag), .req_utag_v(dcs_req_utag_v),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line), .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
    .wcb_any_valid(wcb_any_valid), .wcb_drain_hit_mask(wcb_drain_hit_mask), .wcb_drain_prev(wcb_drain_prev),
    .st_set(st_set), .st_addr(st_addr), .st_wdata(st_wdata), .st_func3(st_func3), .st_idx(st_idx));

  lp_amo #(.USE_EXT_SIDECAR(1'b1)) u_amo (
    .clk(clk), .rst_n(rst_n),
    .rb_flush(rb_flush), .rb_head_valid(rb_head_valid), .rb_head_rob_idx(rb_head_rob_idx),
    .dis_amo_rmw(dis_amo_rmw), .dis_amo_op(dis_amo_op),
    .dis_st0_v(dis_st[0].v), .dis_st0_rob_idx(dis_st[0].rob_idx), .dis_st0_rob_flag(dis_st[0].rob_flag),
    .stq_tail(tail_tag_q[SQW-1:0]),
    .sq(sq), .sq_nc(sq_nc), .head_q(head_q), .wcb_any_valid(wcb_any_valid),
    .sdw(sdw),
    .agl0_occ(agl[0].occ), .ld_retry_busy0(ld_retry_busy[0]),
    .dcl_valid0(dcl_valid[0]), .dcl_req_id0_is_pf(dcl_req_id[0][31]),
    .dcl_req_id0_idx(dcl_req_id[0][LMW-1:0]), .dcl_req_id0_ep(dcl_req_id[0][LMW +: EPW]),
    .dcl_data0(dcl_data[0]), .dcl_replay0(dcl_replay[0]),
    .dcl_s3_valid0(dcl_s3_valid[0]), .dcl_s3_id0_is_pf(dcl_s3_req_id[0][31]),
    .dcl_s3_id0_idx(dcl_s3_req_id[0][LMW-1:0]), .dcl_s3_id0_ep(dcl_s3_req_id[0][LMW +: EPW]),
    .dcl_s3_replay0(dcl_s3_replay[0]), .dcl_s3_verify_fail0(dcl_s3_verify_fail[0]),
    .dcl_s3_wb_fwd0(dcl_s3_wb_fwd[0]),
    .dcl_wbf_valid0(dcl_wbf_valid[0]), .dcl_wbf_id0_is_pf(dcl_wbf_req_id[0][31]),
    .dcl_wbf_id0_idx(dcl_wbf_req_id[0][LMW-1:0]), .dcl_wbf_id0_ep(dcl_wbf_req_id[0][LMW +: EPW]),
    .dcl_wbf_data0(dcl_wbf_data[0]),
    .fill_valid(fill_en), .fill_line(fill_line),
    .unc_valid_post_resp(unc_valid_post_resp),
    .mmio_amo_resp(resp_fire && unc_is_load_q && unc_is_amo_q), .periph_rdata(periph_rdata),
    .amo_wb_fire(amo_wb_fire),
    .amo_stq_mask(amo_stq_mask), .amo_stq_wr_v(amo_stq_wr_v), .amo_stq_wr_data(amo_stq_wr_data),
    .amo_want_dcl0(amo_want_dcl0), .amo_dc_fire(amo_dc_fire),
    .amo_dc_addr(amo_dc_addr), .amo_dc_va(amo_dc_va), .amo_dc_id(amo_dc_id),
    .amo_mmio_set(amo_mmio_set), .amo_mmio_addr(amo_mmio_addr),
    .amo_mmio_func3(amo_mmio_func3), .amo_mmio_idx(amo_mmio_idx),
    .amo_wb_v(amo_wb_v), .amo_wb_stq(amo_wb_stq), .amo_wb_pf(amo_wb_pf), .amo_wb_ma(amo_wb_ma),
    .amo_wb_dest_en(amo_wb_dest_en), .amo_wb_dest(amo_wb_dest),
    .amo_wb_rob(amo_wb_rob), .amo_wb_rob_flag(amo_wb_rob_flag),
    .amo_wb_vaddr(amo_wb_vaddr), .amo_wb_old(amo_wb_old)
  );

`ifdef RVFI
`ifndef SYNTHESIS
  assign rvfi_amo_wr_v    = amo_stq_wr_v;
  assign rvfi_amo_rob_idx = amo_wb_rob;
  assign rvfi_amo_wdata   = amo_stq_wr_data;
`endif
`endif

  lp_unc u_unc (
    .clk(clk), .rst_n(rst_n), .resp_fire(resp_fire), .valid_q(unc_valid_q), .is_load_q(unc_is_load_q),
    .is_amo_q(unc_is_amo_q),
    .idx_q(unc_idx_q), .addr_q(unc_addr_q), .wdata_q(unc_wdata_q), .func3_q(unc_func3_q),
    .valid_post_resp(unc_valid_post_resp),
    .ld_set((mi_v || amo_mmio_set) && !unc_valid_post_resp),
    .ld_is_amo(amo_mmio_set),
    .ld_addr(amo_mmio_set ? amo_mmio_addr : mi_addr),
    .ld_func3(amo_mmio_set ? amo_mmio_func3 : mi_func3),
    .ld_idx(amo_mmio_set ? amo_mmio_idx : SQW'(mi_idx)),
    .flush(rb_flush), .mispred(dec_mispred), .ld_empty(kill_cur),
    .st_mmw(st_mmw), .alive_flushed(alive_flushed),
    .alive_final(alive_fl), .st_set(st_set), .st_addr(st_addr), .st_wdata(st_wdata), .st_func3(st_func3),
    .st_idx(st_idx));

  // Registered MMIO output (breaks rob_commit -> u_ptr -> u_stq -> u_drain -> u_unc -> per_addr critical path)
  logic unc_send;
  assign unc_send    = periph_ready && unc_valid_post_resp &&
                       !(unc_is_load_q && (rb_flush || (dec_mispred && !unc_is_amo_q)));
  assign per_is_mmio = unc_send;
  assign per_wen     = unc_send && !unc_is_load_q;
  assign per_addr    = unc_addr_q;
  assign per_wdata   = unc_wdata_q;
  assign per_func3   = unc_func3_q;

  // A1-v2: dead wrong-path (flush/mispred-killed) Cycle-2 load/STA PF/MA must not spuriously clear an older
  // right-path LR/SC reservation (aligns RTL SC verdict with architectural right-path reservation semantics).
  logic pf_ld_rsv, pf_st_rsv;
  always_comb begin
    pf_ld_rsv = 1'b0;
    for (int i = 0; i < NLD; i++) begin
      if (l2_alive[i] && (tl_l[i].pf || tl_l[i].ma) && !rb_flush &&
          !(dec_mispred && ttg_rob_younger(pl12_q[i].rob_idx, pl12_q[i].rob_flag, dec_rob_idx, dec_rob_flag)))
        pf_ld_rsv = 1'b1;
    end
    pf_st_rsv = 1'b0;
    for (int k = 0; k < NST; k++) begin
      if (s2_alive[k] && (tl_s[k].pf || tl_s[k].ma) && !rb_flush &&
          !(dec_mispred && ttg_rob_younger(ps12_q[k].rob_idx, ps12_q[k].rob_flag, dec_rob_idx, dec_rob_flag)))
        pf_st_rsv = 1'b1;
    end
  end

  lp_rsv u_rsvm (.clk(clk), .rst_n(rst_n),
                 .cm_valid(cm_valid), .cm_rob_idx(cm_rob_idx), .cm_rob_flag(cm_rob_flag),
                 .lr1_v(lr1_v), .lr1_addr(lr1_addr), .lr1_rob_idx(lr1_rob_idx), .lr1_rob_flag(lr1_rob_flag),
                 .sc_clr(sc_clr),
                 .lr2_v(lr2_v), .lr2_addr(lr2_addr), .lr2_rob_idx(lr2_rob_idx), .lr2_rob_flag(lr2_rob_flag),
                 .pf_ld_any(pf_ld_rsv), .pf_st_any(pf_st_rsv),
                 .rb_flush(rb_flush), .rb_exception(rb_exception), .mispred(dec_mispred),
                 .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
                 .rsv_valid_q(rsv_valid_q), .rsv_addr_q(rsv_addr_q));

  lp_rp u_rp (.clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred), .rdy9(rdy9),
              .rp_kill(rp_kill), .rp_cons(rp_cons), .srp_cons(srp_cons),
              .trp_v(trp_v), .alive_w(alive_w), .alive_fl(alive_fl), .ldq_q(ldq_q),
              .sq_va41(sq_va41), .sq_nc(sq_nc),
              .rp_v_q(rp_v_q), .rp_ldq_q(rp_ldq_q), .rp_f_q(rp_f_q),
              .rp_need_q(rp_need_q), .rp_s_rank_q(rp_s_rank_q), .rp_p_rank_q(rp_p_rank_q),
              .rp_np_rank_q(rp_np_rank_q), .rp_s_rank_oh_q(rp_s_rank_oh_q), .rp_p_rank_oh_q(rp_p_rank_oh_q),
              .rp_pick(rp_pick),
              .srp_v_q(srp_v_q), .srp_stq_q(srp_stq_q), .srp_vaddr_q(srp_vaddr_q),
              .srp_take(srp_take));

  logic unused_alive_post;
  assign unused_alive_post = ^alive_post;
`ifndef SYNTHESIS
  for (genvar p = 0; p < NLD; p++) begin : g_wbd_l2a_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      wbd_l2a[p] == ((l2a_dec_eff[p].act == L2_WBD) && pipe_st[pl12_q[p].ldq] &&
                     (pl12_q[p].epoch == ldq_q[pl12_q[p].ldq].epoch)))
      else $error("[lp_core] W5-1b wbd_l2a[%0d] mismatch vs l2a_dec_eff", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      wbd_l2b[p] |-> (!ldq_q[pl2b_q[p].ldq].pf && !ldq_q[pl2b_q[p].ldq].ma &&
                      (pl2b_dest_q[p] == ldq_q[pl2b_q[p].ldq].dest_preg)))
      else $error("[lp_core] T2 pl2b_dest_q[%0d] mismatch vs ldq_q", p);
    for (genvar q = 0; q < NLD; q++) begin : g_dcl_port_sva
      if (q != p) begin : g_neq
        assert property (@(posedge clk) disable iff (!rst_n)
          !(dcl_valid[p] && !dcl_req_id[p][31] && (dcl_req_id[p][LMW-1:0] < LMW'(LQ)) &&
            pl12_q[q].v && pipe_st[dcl_req_id[p][LQW-1:0]] && (l2a_dec[q].act == L2_DCW) &&
            (pl12_q[q].ldq == dcl_req_id[p][LQW-1:0]) &&
            (pl12_q[q].epoch == dcl_req_id[p][LMW +: EPW])))
          else $error("[lp_core] Track B cross-port DCache S2 hit: dcl[%0d] matched pl12[%0d]!", p, q);
      end
    end
  end
  for (genvar k = 0; k < NST; k++) begin : g_sta_c1_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      sta_info_q[k].v |-> !sta_info_q[k].pa_v)
      else $error("[lp_core] Track B C1 sta_info_q[%0d] unexpectedly had pa_v=1!", k);
  end
  assert property (@(posedge clk) disable iff (!rst_n) (trp_v & ev_ret) == '0);
  // W7-B2 invariant: STA broadcast (ev_sta_w) fires >=2 cycles before commit/WCB retire (ev_ret)
  assert property (@(posedge clk) disable iff (!rst_n) (ev_sta_w & ev_ret) == '0)
    else $error("[lp_core] W7-B2 invariant violated: ev_sta_w & ev_ret = %h", ev_sta_w & ev_ret);
  // Registered replay invariants justifying rp_pipe = rp_v_q, srp_ok = srp_v_q, and srp_vaddr_q shadow register
  assert property (@(posedge clk) disable iff (!rst_n)
    !srp_v_q || (alive_w[srp_stq_q] && sq[srp_stq_q].va_v && !sq[srp_stq_q].pa_v &&
                 !sq[srp_stq_q].pf && !sq[srp_stq_q].ma &&
                 (srp_vaddr_q == stq_unpack_va(sq[srp_stq_q].vaddr[40:0], srp_stq_q, sq_nc))));
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int r = 0; r < NRP; r++) begin
        assert (!rp_v_q[r] || pipe_st[rp_ldq_q[r]])
          else $error("[lp_core] rp_v_q[%0d] active while !pipe_st[%0d]", r, rp_ldq_q[r]);
      end
    end
  end
  // OPT-D1a invariant: newly allocated STQ entries are never already alive (justifies dropping !al_v in lp_stq_ent)
  assert property (@(posedge clk) disable iff (!rst_n) (al_v & alive_w) == '0);
  // OPT-D1c invariant: 0-level tail_tag_q / stq_free_q match head_q + count_q
  assert property (@(posedge clk) disable iff (!rst_n)
    (o_stq_tail == (head_q + SQW'(count_q))) &&
    (o_stq_tail_flag == ((((CNTW+1)'(head_q) + (CNTW+1)'(count_q)) >= (CNTW+1)'(SQ)) ? !head_flag_q : head_flag_q)));
  // lp_amo structural safety invariants (Candidate 2)
  assert property (@(posedge clk) disable iff (!rst_n) !(amo_dc_fire && l1b_dcl_req_valid[0]))
    else $error("[lp_core] lp_amo collided with l1b_dcl_req_valid[0]");
  assert property (@(posedge clk) disable iff (!rst_n) !(mi_v && amo_mmio_set))
    else $error("[lp_core] lp_amo MMIO read collided with normal MMIO load");
  assert property (@(posedge clk) disable iff (!rst_n) !(amo_mmio_set && st_set))
    else $error("[lp_core] lp_amo MMIO read collided with MMIO store drain");
  assert property (@(posedge clk) disable iff (!rst_n)
    !(dec_mispred && (amo_stq_mask != '0) && ttg_rob_younger(amo_wb_rob, amo_wb_rob_flag, dec_rob_idx, dec_rob_flag)))
    else $error("[lp_core] active lp_amo younger than mispred redirect");
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = NDIS_LD; i < NDIS; i++) begin
        assert (!dis_ld[i].v) else $error("[lp_core] unexpected load dispatch on port %0d", i);
      end
      for (int i = NDIS_ST; i < NDIS; i++) begin
        assert (!dis_st[i].v) else $error("[lp_core] unexpected store dispatch on port %0d", i);
      end
    end
  end
`endif

  // outputs to dispatch / ISU / ROB
  lp_out u_out (.meta_empty(meta_empty), .meta_free_cnt_q(meta_free_cnt), .rq_empty(empty_w),
                .tail_tag_q(tail_tag_q), .stq_free_q(stq_free_q), .ccount_q(ccount_q),
                .wcb_any_valid(wcb_any_valid),
                .o_stq_tail(o_stq_tail), .o_stq_tail_flag(o_stq_tail_flag), .o_stq_free(o_stq_free),
                .o_ldq_free(o_ldq_free), .o_ldq_alloc_valid(o_ldq_alloc_valid), .o_ldq_alloc_idx(o_ldq_alloc_idx),
                .o_rq_active(o_rq_active), .o_committed_store_pending(o_committed_store_pending));
endmodule
`default_nettype wire
