// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (staged LSU: wiring of L1 / L2 / C3 / write-back / replay / drain)
`default_nettype none

module lp_core
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import memcpu_pkg::REPLAY_HIT;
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
  /* verilator lint_off UNUSEDSIGNAL */  // count_q / ev_ret are read by sva_lsu bind / ifndef SYNTHESIS SVA
  logic [CNTW-1:0] count_q;
  logic [SQ-1:0]   ev_ret;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CNTW-1:0] ccount_q, tail_tag_q, stq_free_q;
  logic [SQ-1:0]   alive_w, win13, alive_fl, cm_go, al_v, done_q_v;
  logic [SQ*NDIS_ST-1:0] al_slot;
  logic [SQ-1:0]   trp_v, d_elig, sd_acc;
  lp_stq_vw_t      vw [SQ];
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

  // ------------------------------------------------------------------ L2a / L2b, Admission, L3 & C3 Verify
  lp_tl_t          tl_l [NLD], tl_s [NST];
  lp_pl2b_t        pl2b_q [NLD];
  logic [PRFW-1:0] pl2b_dest_q    [NLD];
  logic [ROBW-1:0] pl2b_rob_idx_q [NLD];
  logic [NLD-1:0]  pl2b_rob_flag_q, pl2b_lrsc_q;
  lp_l2dec_t       l2a_dec [NLD], l2b_dec [NLD], l2a_dec_eff [NLD], l2b_dec_eff [NLD];
  logic [1:0]      l2_tlb [NLD];
  logic [NLD-1:0]  l2_mmio, l2_alive, l2a_kill;
  logic [PA_BITS-1:0]  l2_paddr [NLD];
  logic [PA_ADJ_W-1:0] l2_paddr_p1 [NLD], l2_paddr_m1 [NLD];
  logic [XLEN_BITS-1:0]     fwd_data [NLD];
  logic [NLD-1:0][XLEN_BITS-1:0] fwd_data_p;
  /* verilator lint_off UNUSEDSIGNAL */  // wbd_l2a checked by SVA under !SYNTHESIS
  logic [NLD-1:0]  wbd_l2a;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NLD-1:0]  wbd_l2b, wbd_l2b_ep, l2a_ma_wbp, rs_busy_eff;
  logic [NLD-1:0]  wbd_v, wbd_kill, wbd_hasdata, wbd_raw, wbd_is_fp, wbd_is_int, wbd_dest_en;
  logic [NLD-1:0]  wbd_from_dc, wbd_fp_defer, wbd_pf, wbd_ma, wbd_lrsc, wbd_pa_v, wbd_mmio;
  logic [NLD-1:0]  wbd_syn_nopa, cam_en, cam_unk, cam_mdp_blk, cam_syn_nopa;
  logic [SQW:0]    cam_lo_tag [NLD];
  logic [LQW-1:0]  wbd_idx [NLD];
  logic [LQ-1:0]   wbd_idx_oh [NLD];
  logic [EPW-1:0]  wbd_ep [NLD];
  logic [OW-1:0]   wbd_off [NLD];
  logic [2:0]      wbd_f3  [NLD];
  logic [XLEN_BITS-1:0] wbd_data [NLD];
  logic [PRFW-1:0] wbd_dest [NLD];
  logic [ROBW-1:0] wbd_rob_idx [NLD];
  logic [NLD-1:0]  wbd_rob_flag;
  logic [PA_BITS-1:0] wbd_paddr [NLD];
  logic [7:0]      wbd_bmask8 [NLD];
  logic [31:0]     wbd_syn_mask [NLD], cam_syn_mask [NLD];
  logic [EPW-1:0]  ldq_ep [LQ];
  logic [FPRF_WR_BANK_NUM-1:0][1:0] fpu_due_now_p;
  lp_s3pend_t      s3_pend_q [NLD];

  always_comb begin
    for (int e = 0; e < LQ; e++) ldq_ep[e] = ldq_q[e].epoch;
    for (int p = 0; p < NLD; p++) begin
      fwd_data_p[p] = fwd_data[p];
      l2_alive[p]   = pl12_q[p].v && pipe_st[pl12_q[p].ldq];
      l2a_kill[p]   = rb_flush || (dec_mispred && ttg_rob_younger(pl12_q[p].rob_idx, pl12_q[p].rob_flag,
                                                                  dec_rob_idx, dec_rob_flag));
    end
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) fpu_due_now_p[b] = fpu_due_now_bank[b];
  end

  lp_l2 u_l2 (
    .clk(clk), .rst_n(rst_n), .pl12(pl12_q), .l2_alive(l2_alive), .l2a_kill(l2a_kill),
    .l2_tlb(l2_tlb), .l2_mmio(l2_mmio), .l2_paddr(l2_paddr),
    .l2_paddr_p1(l2_paddr_p1), .l2_paddr_m1(l2_paddr_m1),
    .pipe_st(pipe_st), .sq(sq),
    .sq_ppn_h_in(sq_ppn_h), .sq_va_h6_in(sq_va_h6), .sq_ppn_h5_in(sq_ppn_h5),
    .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q), .alive_w(alive_w),
    .can_spec(can_spec),
    .pl2b_o(pl2b_q), .pl2b_dest(pl2b_dest_q), .pl2b_rob_idx(pl2b_rob_idx_q),
    .pl2b_rob_flag(pl2b_rob_flag_q), .pl2b_lrsc(pl2b_lrsc_q),
    .cam_en(cam_en), .cam_unk(cam_unk), .cam_mdp_blk(cam_mdp_blk), .cam_lo_tag(cam_lo_tag),
    .cam_syn_nopa(cam_syn_nopa), .cam_syn_mask(cam_syn_mask),
    .dec_a(l2a_dec), .dec_b(l2b_dec), .wbd_l2b(wbd_l2b), .fwd_data(fwd_data)
  );

  lp_l2_admit u_admit (
    .clk(clk), .rst_n(rst_n),
    .rb_flush(rb_flush), .dec_mispred(dec_mispred), .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .fpu_due_next_bank(fpu_due_next_bank), .f2i_due_next_bank(f2i_due_next_bank),
    .pl12_q(pl12_q), .l2_alive(l2_alive), .l2a_kill(l2a_kill), .l2a_dec(l2a_dec),
    .pl2b_q(pl2b_q), .pl2b_dest(pl2b_dest_q), .pl2b_rob_idx(pl2b_rob_idx_q),
    .pl2b_rob_flag(pl2b_rob_flag_q), .pl2b_lrsc(pl2b_lrsc_q),
    .l2b_dec(l2b_dec), .wbd_l2b(wbd_l2b), .fwd_data(fwd_data),
    .dcl_valid(dcl_valid), .dcl_req_id(dcl_req_id), .dcl_data(dcl_data), .dcl_replay(dcl_replay),
    .dcw_st(dcw_st), .kill_cur(kill_cur), .ldq_q(ldq_q), .tl_l(tl_l),
    .cam_syn_nopa(cam_syn_nopa), .cam_syn_mask(cam_syn_mask),
    .l2a_dec_eff(l2a_dec_eff), .l2b_dec_eff(l2b_dec_eff),
    .wbd_l2a(wbd_l2a), .wbd_l2b_ep(wbd_l2b_ep), .l2a_ma_wbp(l2a_ma_wbp), .rs_busy_eff(rs_busy_eff),
    .wbd_v(wbd_v), .wbd_kill(wbd_kill), .wbd_idx(wbd_idx), .wbd_idx_oh(wbd_idx_oh), .wbd_ep(wbd_ep),
    .wbd_hasdata(wbd_hasdata), .wbd_raw(wbd_raw), .wbd_off(wbd_off), .wbd_f3(wbd_f3), .wbd_data(wbd_data),
    .wbd_is_fp(wbd_is_fp), .wbd_is_int(wbd_is_int), .wbd_dest(wbd_dest), .wbd_dest_en(wbd_dest_en),
    .wbd_rob_idx(wbd_rob_idx), .wbd_rob_flag(wbd_rob_flag),
    .wbd_from_dc(wbd_from_dc), .wbd_fp_defer(wbd_fp_defer),
    .wbd_pf(wbd_pf), .wbd_ma(wbd_ma), .wbd_lrsc(wbd_lrsc),
    .wbd_pa_v(wbd_pa_v), .wbd_mmio(wbd_mmio), .wbd_paddr(wbd_paddr), .wbd_bmask8(wbd_bmask8),
    .wbd_syn_nopa(wbd_syn_nopa), .wbd_syn_mask(wbd_syn_mask),
    .s3_pend_q(s3_pend_q)
  );

  logic [NLD-1:0]  wbw_v, wbw_v_emit, wbw_busy, s3_fail, wbw_hd;
  logic [NLD-1:0]  wbw_is_fp, wbw_is_int, wbw_dest_en, wbw_isw, wbw_ish, wbw_rob_flag;
  logic [NLD-1:0]  wbw_from_dc, wbw_fp_defer, wbw_pf, wbw_ma, wbw_lrsc, wbw_pa_v, wbw_mmio, wbw_syn_nopa;
  logic [1:0]      wbw_fp_bank [NLD];
  logic [PRFW-1:0] wbw_dest [NLD];
  logic [ROBW-1:0] wbw_rob_idx [NLD];
  logic [LQW-1:0]  wbw_idx [NLD];
  logic [LQ-1:0]   wbw_idx_oh [NLD];
  logic [EPW-1:0]  wbw_ep [NLD];
  logic [PA_BITS-1:0]     wbw_paddr [NLD];
  logic [S3A_PPN_H5W-1:0] wbw_lh5   [NLD];
  logic [7:0]      wbw_bmask8 [NLD];
  logic [31:0]     wbw_syn_mask [NLD];
  logic [XLEN_BITS-1:0] wbw_data [NLD];
  logic [NWBP-1:0] wb_wp_acc, wb_wp_wk_en;
  /* verilator lint_off UNUSEDSIGNAL */  // wb_wp_oh checked by SVA under !SYNTHESIS
  logic [LQ-1:0]   wb_wp_oh [NWBP];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [PRFW-1:0] wb_wp_wk_dest [NWBP];
  logic [NLD-1:0]  l1_spec_w;
  lp_l1in_t        l1 [NLD];
  lp_c3_act_t      c3_act [LQ];

  lp_l3 u_l3 (
    .clk(clk), .rst_n(rst_n), .wbd_v(wbd_v), .wbd_kill(wbd_kill), .wbd_idx(wbd_idx), .wbd_ep(wbd_ep),
    .wbd_hasdata(wbd_hasdata), .wbd_raw(wbd_raw), .wbd_off(wbd_off), .wbd_f3(wbd_f3),
    .wbd_data(wbd_data), .wbd_is_fp(wbd_is_fp), .wbd_is_int(wbd_is_int), .wbd_dest(wbd_dest), .wbd_dest_en(wbd_dest_en),
    .wbd_rob_idx(wbd_rob_idx), .wbd_rob_flag(wbd_rob_flag),
    .wbd_from_dc(wbd_from_dc), .wbd_fp_defer(wbd_fp_defer),
    .wbd_idx_oh(wbd_idx_oh), .wbd_pf(wbd_pf), .wbd_ma(wbd_ma), .wbd_lrsc(wbd_lrsc),
    .wbd_pa_v(wbd_pa_v), .wbd_mmio(wbd_mmio), .wbd_paddr(wbd_paddr), .wbd_bmask8(wbd_bmask8),
    .wbd_syn_nopa(wbd_syn_nopa), .wbd_syn_mask(wbd_syn_mask),
    .wb3_st(wb3_st), .wbw_v(wbw_v), .wbw_idx(wbw_idx), .wbw_idx_oh(wbw_idx_oh),
    .wbw_ep(wbw_ep), .wbw_hd(wbw_hd),
    .wbw_data(wbw_data), .wbw_is_fp(wbw_is_fp), .wbw_is_int(wbw_is_int), .wbw_fp_bank(wbw_fp_bank),
    .wbw_dest(wbw_dest), .wbw_dest_en(wbw_dest_en), .wbw_isw(wbw_isw), .wbw_ish(wbw_ish),
    .wbw_rob_idx(wbw_rob_idx), .wbw_rob_flag(wbw_rob_flag),
    .wbw_from_dc(wbw_from_dc), .wbw_fp_defer(wbw_fp_defer),
    .wbw_pf(wbw_pf), .wbw_ma(wbw_ma), .wbw_lrsc(wbw_lrsc),
    .wbw_pa_v(wbw_pa_v), .wbw_mmio(wbw_mmio), .wbw_paddr(wbw_paddr), .wbw_lh5(wbw_lh5),
    .wbw_bmask8(wbw_bmask8), .wbw_syn_nopa(wbw_syn_nopa), .wbw_syn_mask(wbw_syn_mask)
  );

  // Fast Track 3: direct-L3 bypass to u_prf (2-gate pure-FF valid, 0-gate dest, 6-lv extract_data)
  assign lsu_byp_valid  = wbw_busy & wbw_dest_en;
  assign lsu_byp_dest   = wbw_dest;
  assign lsu_byp_result = wbw_data;
  assign lsu_byp_isw    = wbw_isw;
  assign lsu_byp_ish    = wbw_ish;

  lp_c3_verify u_c3 (
    .clk(clk), .rst_n(rst_n),
    .wbw_v(wbw_v), .wbw_idx(wbw_idx), .wbw_idx_oh(wbw_idx_oh), .wbw_ep(wbw_ep),
    .wbw_from_dc(wbw_from_dc), .wbw_fp_defer(wbw_fp_defer),
    .wbw_pf(wbw_pf), .wbw_pa_v(wbw_pa_v), .wbw_mmio(wbw_mmio),
    .wbw_paddr(wbw_paddr), .wbw_lh5(wbw_lh5), .wbw_bmask8(wbw_bmask8),
    .wbw_syn_nopa(wbw_syn_nopa), .wbw_syn_mask(wbw_syn_mask),
    .s3_pend_q(s3_pend_q),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line), .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
    .wcb_drain_prev(wcb_drain_prev),
    .dcl_s3_valid(dcl_s3_valid), .dcl_s3_req_id(dcl_s3_req_id), .dcl_s3_replay(dcl_s3_replay),
    .dcl_s3_verify_fail(dcl_s3_verify_fail), .dcl_s3_utag_misp(dcl_s3_utag_misp),
    .dcl_s3_wb_fwd(dcl_s3_wb_fwd), .dcl_s3_tlb_cancel(dcl_s3_tlb_cancel),
    .wb3_st(wb3_st), .dcw_st(dcw_st), .rpw_st(rpw_st), .ldq_ep(ldq_ep),
    .s3_fail(s3_fail), .wbw_v_emit(wbw_v_emit), .wbw_busy(wbw_busy), .c3_act(c3_act)
  );

  logic [7:0] ag_pc8 [NLD];
  lp_wake u_wake (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .l1(l1), .ag_pc8(ag_pc8), .ld_retry_busy(ld_retry_busy),
    .pl12(pl12_q), .l2_alive(l2_alive),
    .wbd_v(wbd_v), .wbd_from_dc(wbd_from_dc), .wbd_fp_defer(wbd_fp_defer),
    .wbd_idx(wbd_idx), .wbd_l2b_ep(wbd_l2b_ep),
    .wbw_v(wbw_v_emit),
    .c3_s3_fail(s3_fail), .l3_from_dc(wbw_from_dc),
    .pl2b_dest(pl2b_dest_q), .pl2b_rob_idx(pl2b_rob_idx_q), .pl2b_rob_flag(pl2b_rob_flag_q),
    .l3_dest(wbw_dest), .l3_dest_en(wbw_dest_en),
    .wp_wk_dest(wb_wp_wk_dest), .wp_wk_en(wb_wp_wk_en),
    .wp_acc(wb_wp_acc),
    .l1_spec_w(l1_spec_w), .l2_spec_w(o_l2_spec_w), .wk_valid(o_wk_valid), .wk_preg(o_wk_preg),
    .cn_valid(o_cn_valid), .cn_preg(o_cn_preg)
  );

  // ------------------------------------------------------------------ write-back (P5)
  logic [LQ-1:0]   wb_go;
  logic [SQ-1:0]   wb_go_s, sc_go;
  logic            lr1_v, sc_clr, lr2_v;
  logic [PA_BITS-1:0] lr1_addr, lr2_addr;
  logic [ROBW-1:0] lr1_rob_idx, lr2_rob_idx;
  logic            lr1_rob_flag, lr2_rob_flag;
  lp_stq_nc_t      sq_nc;

  lp_wb u_wb (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .wbd_v(wbw_v_emit), .wbd_idx(wbw_idx), .wbd_hasdata(wbw_hd), .wbd_data(wbw_data),
    .ldq_q(ldq_q), .ldq_res(res_v), .wbp_vec(wbp_st), .sq(sq), .alive_w(alive_w), .head_ge_q(head_ge_q),
    .rsv_valid(rsv_valid_q), .rsv_addr(rsv_addr_q), .fpu_due_now_bank(fpu_due_now_p),
    .f2i_due_now_bank(f2i_due_now_bank), .sq_nc(sq_nc),
    .l3_is_fp(wbw_is_fp), .l3_is_int(wbw_is_int), .l3_fp_bank(wbw_fp_bank),
    .l3_dest_in(wbw_dest), .l3_dest_en_in(wbw_dest_en),
    .l3_rob_idx(wbw_rob_idx), .l3_rob_flag(wbw_rob_flag),
    .l3_pf(wbw_pf), .l3_ma(wbw_ma), .l3_lrsc(wbw_lrsc), .l3_paddr(wbw_paddr),
    .l3_isw(wbw_isw), .l3_ish(wbw_ish),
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
    .lr2_v(lr2_v), .lr2_addr(lr2_addr), .lr2_rob_idx(lr2_rob_idx), .lr2_rob_flag(lr2_rob_flag)
  );

  // ------------------------------------------------------------------ L1 & Cycle-2 DTLB (P6 .. P9, P12)
  logic [PA_ADJ_W-1:0]  tl_s_p1 [NST], tl_s_m1 [NST];
  logic [NRP-1:0]       rp_cons, rp_pipe, rp_kill, rp_need_q;
  logic [2:0]           rp_s_rank_q [NRP], rp_p_rank_q [NRP], rp_np_rank_q [NRP];
  logic [NRP-1:0]       rp_s_rank_oh_q [NRP], rp_p_rank_oh_q [NRP];
  logic [NLD-1:0]       ag_kill, l1_kill;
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

  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      ag_epoch[i] = ldq_q[ag_rq[i]].epoch;
      ag_ss_v[i]  = ag_meta[i].ss_v;
      ag_ssid[i]  = ag_meta[i].ssid;
      ag_pc8[i]   = ag_meta[i].pc[8:1];
      ag_mdp[i]   = ag_meta[i].mdp;
      ag_kill[i]  = rb_flush || (dec_mispred && ttg_rob_younger(agl[i].rob_idx, agl[i].rob_flag,
                                                                dec_rob_idx, dec_rob_flag));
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

  lp_l1 u_l1 (
    .clk(clk), .rst_n(rst_n), .eff_asid(eff_asid),
    .ag(agl), .ag_acc(ag_acc), .ag_kill(ag_kill), .ag_rq(ag_rq), .ag_epoch(ag_epoch),
    .ag_ss_v(ag_ss_v), .ag_ssid(ag_ssid), .ag_pc8(ag_pc8), .ag_mdp(ag_mdp),
    .sa(ags), .sa_acc(sa_acc),
    .rp_v(rp_v_q), .rp_ldq(rp_ldq_q), .rp_pipe(rp_pipe), .rp_kill(rp_kill), .rp_f(rp_f_q),
    .rp_need_pre(rp_need_q), .rp_s_rank_pre(rp_s_rank_q), .rp_p_rank_pre(rp_p_rank_q),
    .rp_np_rank_pre(rp_np_rank_q), .rp_s_rank_oh_pre(rp_s_rank_oh_q), .rp_p_rank_oh_pre(rp_p_rank_oh_q),
    .srp_v(srp_v_q), .srp_stq(srp_stq_q), .srp_ok(srp_ok),
    .amo_want_dcl0(amo_want_dcl0),
    .pl12(pl12_q), .ps12(ps12_q), .s2_alive(s2_alive),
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
    .pf_xq_v, .pf_xq_va, .pf_xq_llc,
    .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor, .pf_xans_utag, .pf_xans_utag_v
  );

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

  lp_ldmeta u_ldmeta (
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
    .pl12(pl12_q), .l2_alive(l2_alive), .l2_tlb(l2_tlb), .l2_mmio(l2_mmio), .l2_paddr(l2_paddr),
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
    .s1_v(s1_v), .s1_stq(s1_stq), .s1_phys(s1_phys), .s1_ma(s1_ma),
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

  for (genvar k = 1; k < NLD; k++) begin : g_rpl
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

  // ------------------------------------------------------------------ Split C1/C2 STA events broadcast (P13)
  // W12: compact lp_sta_c1_t (~41b vs 208b, -501 FFs!) for C1 VA-arrival + lp_sta_c2_t for C2 PA-resolution.
  lp_sta_c1_t    sta_c1_d [NST], sta_c1_q [NST];
  lp_sta_c2_t    sta_c2_d [NST], sta_c2_q [NST];
  logic [SQ-1:0] ev_sta, ev_sc, ev_sta_q, ev_data_q;
  lp_std_t       sdw_q [NSD];

  always_comb begin
    ev_sta = '0;
    for (int k = 0; k < NST; k++) begin
      lp_stq_vw_t v2;
      v2 = vw[ps12_q[k].stq];

      // Cycle 1: compact VA-arrival view (pa_v == 0, never carries PA/data)
      sta_c1_d[k] = '{
        v:        s1_v[k] && !s1_replay[k],
        stq:      s1_stq[k],
        va_v:     vw[s1_stq[k]].va_v,
        voff:     vw[s1_stq[k]].voff,
        voff_p1:  vw[s1_stq[k]].voff[11:3] + 9'd1,
        voff_m1:  vw[s1_stq[k]].voff[11:3] - 9'd1,
        f3_lo:    vw[s1_stq[k]].f3_lo,
        suppress: vw[s1_stq[k]].suppress
      };
      if (sta_c1_d[k].v) ev_sta[s1_stq[k]] = 1'b1;

      // Cycle 2: DTLB PA resolution (hit / pf / ma)
      sta_c2_d[k] = '{
        v:        s2_alive[k] && (tl_s[k].hit || tl_s[k].pf || tl_s[k].ma),
        stq:      ps12_q[k].stq,
        va_v:     v2.va_v,
        voff:     v2.voff,
        voff_p1:  v2.voff[11:3] + 9'd1,
        voff_m1:  v2.voff[11:3] - 9'd1,
        f3_lo:    v2.f3_lo,
        pa_v:     tl_s[k].hit ? 1'b1          : v2.pa_v,
        paddr:    tl_s[k].hit ? tl_s[k].paddr : v2.paddr,
        paddr_p1: tl_s[k].hit ? tl_s_p1[k]    : PA_ADJ_W'(1),
        paddr_m1: tl_s[k].hit ? tl_s_m1[k]    : {PA_ADJ_W{1'b1}},
        data_v:   v2.data_v,
        hold_sc:  v2.hold_sc,
        suppress: v2.suppress,
        data:     v2.data
      };
      if (sta_c2_d[k].v) ev_sta[ps12_q[k].stq] = 1'b1;
    end
  end
  assign ev_sc = sc_go;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ev_sta_q  <= '0;
      ev_data_q <= '0;
      for (int k = 0; k < NST; k++) begin
        sta_c1_q[k] <= '0;
        sta_c2_q[k] <= '0;
      end
      for (int k = 0; k < NSD; k++) sdw_q[k] <= '0;
    end else begin
      ev_sta_q  <= ev_sta;
      ev_data_q <= sd_acc;
      for (int k = 0; k < NST; k++) begin
        sta_c1_q[k] <= sta_c1_d[k];
        sta_c2_q[k] <= sta_c2_d[k];
      end
      for (int k = 0; k < NSD; k++) sdw_q[k] <= sdw[k];
    end
  end

  // ------------------------------------------------------------------ queues
  logic [LQ-1:0]   rp_pick;
  logic [ROBW-1:0] sq_rob_idx [SQ];
  logic [SQ-1:0]   sq_rob_flag, srp_take, wbd_vec, alive_flushed, dr_mmio;
  logic [NDIS_ST-1:0] st_al_req;
  lp_dis_st_t         dis_stw_act [NDIS_ST];

  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      sq_rob_idx[j]  = sq[j].rob_idx;
      sq_rob_flag[j] = sq[j].rob_flag;
      wbd_vec[j]     = sq[j].wbd;
    end
    for (int i = 0; i < NDIS_ST; i++) begin
      st_al_req[i]   = dis_st[i].v;
      dis_stw_act[i] = dis_stw[i];
    end
  end

  for (genvar j = 0; j < SQ; j++) begin : g_dq
    assign done_q_v[j] = sq[j].done;
  end

  lp_ptr u_ptr (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .cm_valid(cm_valid), .cm_type(cm_type), .cm_amo_op(cm_amo_op), .cm_stq_idx(cm_stq_idx), .wbd_vec(wbd_vec),
    .cm_go(cm_go), .al_req(st_al_req), .al_v(al_v), .al_slot(al_slot),
    .sq_rob_idx(sq_rob_idx), .sq_rob_flag(sq_rob_flag),
    .done_q_vec(done_q_v), .wcb_enq_pop(wcb_enq_pop),
    .ev_ret(ev_ret), .head_w(head_q), .head_ge_q(head_ge_q),
    .head_oh_q(head_oh_q), .head_flag_w(head_flag_q),
    .tail_tag_w(tail_tag_q), .stq_free_w(stq_free_q),
    .count_w(count_q), .ccount_w(ccount_q),
    .alive_w(alive_w), .win13(win13),
    .alive_flushed(alive_flushed), .alive_fl(alive_fl)
  );

  logic fill_en;
  assign fill_en = fill_valid;

  lp_stq u_stq (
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
    .sq_ppn_h(sq_ppn_h), .sq_va_h6(sq_va_h6), .sq_ppn_h5(sq_ppn_h5)
  );

  logic [SQ-1:0] stq_va_v, stq_data_v, stq_sc_ok;
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      stq_va_v[j]   = sq[j].pa_v;
      stq_data_v[j] = sq[j].data_v;
      stq_sc_ok[j]  = sq[j].lrsc && (sq[j].sc_pass || sq[j].suppress);
    end
  end

  lp_ldq u_ldq (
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
    .ev_sta(ev_sta_q), .ev_data(ev_data_q), .ev_sc(ev_sc),
    .stq_va_v(stq_va_v), .stq_data_v(stq_data_v), .stq_sc_ok(stq_sc_ok),
    .alive_post(alive_w),
    .sta_c1(sta_c1_q), .sta_c2(sta_c2_q), .sdw(sdw_q), .fill_v(fill_en), .fill_line(fill_line),
    .wcb_valid_q(wcb_valid), .wcb_drain_hit_mask(wcb_drain_hit_mask),
    .rp_pick(rp_pick),
    .q_o(ldq_q), .empty_w(empty_w), .res_v(res_v),
    .pipe_st(pipe_st), .dcw_st(dcw_st), .rpw_st(rpw_st), .wb3_st(wb3_st), .wbp_st(wbp_st), .wbp_cls_o(wbp_cls),
    .kill_cur(kill_cur), .rdy9(rdy9),
    .mi_v(mi_v), .mi_idx(mi_idx), .mi_addr(mi_addr), .mi_func3(mi_func3)
  );

  // ------------------------------------------------------------------ store drain (P13), uncached unit, reservation
  logic [NST_DC-1:0] dcs_busy_in;
  logic              st_set;
  logic [PA_BITS-1:0] st_addr;
  logic [XLEN_BITS-1:0] st_wdata;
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
    .st_set(st_set), .st_addr(st_addr), .st_wdata(st_wdata), .st_func3(st_func3), .st_idx(st_idx)
  );

  lp_amo u_amo (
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
    .st_idx(st_idx)
  );

  logic unc_send;
  assign unc_send    = periph_ready && unc_valid_post_resp &&
                       !(unc_is_load_q && (rb_flush || (dec_mispred && !unc_is_amo_q)));
  assign per_is_mmio = unc_send;
  assign per_wen     = unc_send && !unc_is_load_q;
  assign per_addr    = unc_addr_q;
  assign per_wdata   = unc_wdata_q;
  assign per_func3   = unc_func3_q;

  // A1-v2: dead wrong-path Cycle-2 load/STA PF/MA must not spuriously clear an older right-path LR/SC reservation
  logic pf_ld_rsv, pf_st_rsv;
  always_comb begin
    pf_ld_rsv = 1'b0;
    for (int i = 0; i < NLD; i++) begin
      if (l2_alive[i] && (tl_l[i].pf || tl_l[i].ma) && !l2a_kill[i])
        pf_ld_rsv = 1'b1;
    end
    pf_st_rsv = 1'b0;
    for (int k = 0; k < NST; k++) begin
      if (s2_alive[k] && (tl_s[k].pf || tl_s[k].ma) && !rb_flush &&
          !(dec_mispred && ttg_rob_younger(ps12_q[k].rob_idx, ps12_q[k].rob_flag, dec_rob_idx, dec_rob_flag)))
        pf_st_rsv = 1'b1;
    end
  end

  lp_rsv u_rsvm (
    .clk(clk), .rst_n(rst_n),
    .cm_valid(cm_valid), .cm_rob_idx(cm_rob_idx), .cm_rob_flag(cm_rob_flag),
    .lr1_v(lr1_v), .lr1_addr(lr1_addr), .lr1_rob_idx(lr1_rob_idx), .lr1_rob_flag(lr1_rob_flag),
    .sc_clr(sc_clr),
    .lr2_v(lr2_v), .lr2_addr(lr2_addr), .lr2_rob_idx(lr2_rob_idx), .lr2_rob_flag(lr2_rob_flag),
    .pf_ld_any(pf_ld_rsv), .pf_st_any(pf_st_rsv),
    .rb_flush(rb_flush), .rb_exception(rb_exception), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .rsv_valid_q(rsv_valid_q), .rsv_addr_q(rsv_addr_q)
  );

  lp_rp u_rp (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred), .rdy9(rdy9),
    .rp_kill(rp_kill), .rp_cons(rp_cons), .srp_cons(srp_cons),
    .trp_v(trp_v), .alive_w(alive_w), .alive_fl(alive_fl), .ldq_q(ldq_q),
    .sq_va41(sq_va41), .sq_nc(sq_nc),
    .rp_v_q(rp_v_q), .rp_ldq_q(rp_ldq_q), .rp_f_q(rp_f_q),
    .rp_need_q(rp_need_q), .rp_s_rank_q(rp_s_rank_q), .rp_p_rank_q(rp_p_rank_q),
    .rp_np_rank_q(rp_np_rank_q), .rp_s_rank_oh_q(rp_s_rank_oh_q), .rp_p_rank_oh_q(rp_p_rank_oh_q),
    .rp_pick(rp_pick),
    .srp_v_q(srp_v_q), .srp_stq_q(srp_stq_q), .srp_vaddr_q(srp_vaddr_q),
    .srp_take(srp_take)
  );

  // outputs to dispatch / ISU / ROB
  lp_out u_out (
    .meta_empty(meta_empty), .meta_free_cnt_q(meta_free_cnt), .rq_empty(empty_w),
    .tail_tag_q(tail_tag_q), .stq_free_q(stq_free_q), .ccount_q(ccount_q),
    .wcb_any_valid(wcb_any_valid),
    .o_stq_tail(o_stq_tail), .o_stq_tail_flag(o_stq_tail_flag), .o_stq_free(o_stq_free),
    .o_ldq_free(o_ldq_free), .o_ldq_alloc_valid(o_ldq_alloc_valid), .o_ldq_alloc_idx(o_ldq_alloc_idx),
    .o_rq_active(o_rq_active), .o_committed_store_pending(o_committed_store_pending)
  );

`ifndef SYNTHESIS
  // W12 debug shadow epochs proving latch-killed pl12 / pl2b / s3_pend never carry stale epoch
  logic [EPW-1:0] dbg_pl12_ep_q [NLD], dbg_pl2b_ep_q [NLD], dbg_sp_ep_q [NLD];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int p = 0; p < NLD; p++) begin
        dbg_pl12_ep_q[p] <= '0;
        dbg_pl2b_ep_q[p] <= '0;
        dbg_sp_ep_q[p]   <= '0;
      end
    end else begin
      for (int p = 0; p < NLD; p++) begin
        dbg_pl12_ep_q[p] <= l1_launch_pre[p] ? (l1[p].epoch + EPW'(1)) : l1[p].epoch;
        dbg_pl2b_ep_q[p] <= dbg_pl12_ep_q[p];
        dbg_sp_ep_q[p]   <= dbg_pl12_ep_q[p];
      end
    end
  end

  for (genvar p = 0; p < NLD; p++) begin : g_w12_pipe_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      pl12_q[p].v |-> (pipe_st[pl12_q[p].ldq] && (dbg_pl12_ep_q[p] == ldq_q[pl12_q[p].ldq].epoch)))
      else $error("[lp_core] W12 pl12_q[%0d] stale pipe_st or epoch!", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      pl2b_q[p].v |-> (pipe_st[pl2b_q[p].ldq] && (dbg_pl2b_ep_q[p] == ldq_q[pl2b_q[p].ldq].epoch)))
      else $error("[lp_core] W12 pl2b_q[%0d] stale pipe_st or epoch!", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (s3_pend_q[p].v && (s3_pend_q[p].from_dcblk ? rpw_st[s3_pend_q[p].ldq] : dcw_st[s3_pend_q[p].ldq])) |->
        (dbg_sp_ep_q[p] == ldq_q[s3_pend_q[p].ldq].epoch))
      else $error("[lp_core] W12 s3_pend_q[%0d] stale epoch!", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      l2_alive[p] |->
        ((pl12_q[p].spec_preg == ldq_q[pl12_q[p].ldq].dest_preg) &&
         (pl12_q[p].rob_idx   == ldq_q[pl12_q[p].ldq].rob_idx) &&
         (pl12_q[p].rob_flag  == ldq_q[pl12_q[p].ldq].rob_flag)))
      else $error("[lp_core] T8 pl12[%0d] metadata mismatch vs ldq_q", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      wbd_l2b_ep[p] |->
        ((pl2b_dest_q[p]     == ldq_q[pl2b_q[p].ldq].dest_preg) &&
         (pl2b_rob_idx_q[p]  == ldq_q[pl2b_q[p].ldq].rob_idx) &&
         (pl2b_rob_flag_q[p] == ldq_q[pl2b_q[p].ldq].rob_flag) &&
         (pl2b_lrsc_q[p]     == ldq_q[pl2b_q[p].ldq].lrsc)))
      else $error("[lp_core] T8 pl2b[%0d] metadata mismatch vs ldq_q", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      wbw_v_emit[p] |->
        ((wbw_dest_en[p] == (!ldq_q[wbw_idx[p]].pf && !ldq_q[wbw_idx[p]].ma &&
                             (ldq_q[wbw_idx[p]].dest_preg != '0))) &&
         (!wbw_dest_en[p] || (wbw_dest[p] == ldq_q[wbw_idx[p]].dest_preg))))
      else $error("[lp_core] T8 l3[%0d] metadata mismatch vs ldq_q", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      wbd_l2a[p] == ((l2a_dec_eff[p].act == L2_WBD) && l2_alive[p]))
      else $error("[lp_core] W5-1b wbd_l2a[%0d] mismatch vs l2a_dec_eff", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      wbd_l2b[p] |-> (!ldq_q[pl2b_q[p].ldq].pf && !ldq_q[pl2b_q[p].ldq].ma &&
                      (pl2b_dest_q[p] == ldq_q[pl2b_q[p].ldq].dest_preg)))
      else $error("[lp_core] T2 pl2b_dest_q[%0d] mismatch vs ldq_q", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (wbw_v[p] && wbw_from_dc[p]) |->
        ((wbw_pf[p] == ldq_q[wbw_idx[p]].pf) &&
         (wbw_pa_v[p] == ldq_q[wbw_idx[p]].pa_v) &&
         (!wbw_pa_v[p] || ((wbw_mmio[p] == ldq_q[wbw_idx[p]].mmio) &&
                           (wbw_paddr[p] == ldq_q[wbw_idx[p]].paddr)))))
      else $error("[lp_core] l3 C3 DTLB shadow mismatch on port %0d", p);
    assert property (@(posedge clk) disable iff (!rst_n)
      (s3_pend_q[p].v && (s3_pend_q[p].from_dcblk ? rpw_st[s3_pend_q[p].ldq] : dcw_st[s3_pend_q[p].ldq])) |->
        ((s3_pend_q[p].pf == ldq_q[s3_pend_q[p].ldq].pf) &&
         (s3_pend_q[p].pa_v == ldq_q[s3_pend_q[p].ldq].pa_v) &&
         (!s3_pend_q[p].pa_v || ((s3_pend_q[p].mmio == ldq_q[s3_pend_q[p].ldq].mmio) &&
                                 (s3_pend_q[p].paddr == ldq_q[s3_pend_q[p].ldq].paddr)))))
      else $error("[lp_core] s3_pend C3 DTLB shadow mismatch on port %0d", p);
    for (genvar q = 0; q < NLD; q++) begin : g_dcl_port_sva
      if (q != p) begin : g_neq
        assert property (@(posedge clk) disable iff (!rst_n)
          !(dcl_valid[p] && !dcl_req_id[p][31] && (dcl_req_id[p][LMW-1:0] < LMW'(LQ)) &&
            pl12_q[q].v && pipe_st[dcl_req_id[p][LQW-1:0]] && (l2a_dec[q].act == L2_DCW) &&
            (pl12_q[q].ldq == dcl_req_id[p][LQW-1:0]) &&
            (dbg_pl12_ep_q[q] == dcl_req_id[p][LMW +: EPW])))
          else $error("[lp_core] Track B cross-port DCache S2 hit: dcl[%0d] matched pl12[%0d]!", p, q);
      end
    end
  end

  for (genvar m = 0; m < NWBP; m++) begin : g_w10_wbp_sva
    logic            sva_elig;
    logic [PRFW-1:0] sva_dest;
    always_comb begin
      sva_elig = 1'b0;
      sva_dest = '0;
      for (int e = 0; e < LQ; e++) begin
        if (wb_wp_oh[m][e]) begin
          sva_elig = !ldq_q[e].pf && !ldq_q[e].ma && (ldq_q[e].dest_preg != '0);
          sva_dest = ldq_q[e].dest_preg;
        end
      end
    end
    assert property (@(posedge clk) disable iff (!rst_n)
      wb_wp_acc[m] |-> ((wb_wp_wk_en[m] == sva_elig) && (!wb_wp_wk_en[m] || (wb_wp_wk_dest[m] == sva_dest))))
      else $error("[lp_core] W10-T2 wp_wk[%0d] mismatch vs wb_wp_oh", m);
  end

  for (genvar k = 0; k < NST; k++) begin : g_s3b_st_align_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      sta_chk_d[k].v |-> !is_addr_misaligned(tl_s[k].paddr[2:0], ps12_q[k].func3[1:0]))
      else $error("[lp_core] S3b natural-alignment violated on sta_chk[%0d] pa=%h f3=%b",
                  k, tl_s[k].paddr, ps12_q[k].func3);
  end

  assert property (@(posedge clk) disable iff (!rst_n) (trp_v & ev_ret) == '0);
  assert property (@(posedge clk) disable iff (!rst_n) (ev_sta_q & ev_ret) == '0)
    else $error("[lp_core] W7-B2 invariant violated: ev_sta_q & ev_ret = %h", ev_sta_q & ev_ret);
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
  assert property (@(posedge clk) disable iff (!rst_n) (al_v & alive_w) == '0);
  assert property (@(posedge clk) disable iff (!rst_n)
    (o_stq_tail == (head_q + SQW'(count_q))) &&
    (o_stq_tail_flag == ((((CNTW+1)'(head_q) + (CNTW+1)'(count_q)) >= (CNTW+1)'(SQ)) ? !head_flag_q : head_flag_q)));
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

endmodule

`default_nettype wire
