// Ref: back-end/Lsu/RealLsuPipe.cpp  RealLsu (staged LSU: wiring of L1 / L2 / write-back / replay / drain, docs/anal
`default_nettype none

module lp_core
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
  import memcpu_pkg::REPLAY_HIT;
(
  input  logic                clk,
  input  logic                rst_n,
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
  // EXP-121: pure-FF FPU per-write-bank due counts for 4B x 2W_sh_2fpu admission & WBP pick
  input  logic [1:0]          fpu_due_now_bank  [FPRF_WR_BANK_NUM],
  input  logic [1:0]          fpu_due_next_bank [FPRF_WR_BANK_NUM],
  // peripheral response
  input  logic                periph_is_mmio,
  input  logic [XLEN_BITS-1:0]         periph_rdata,
  // DCache
  input  logic [NLD-1:0]      dcl_valid,
  input  logic [31:0]         dcl_req_id [NLD],
  input  logic [XLEN_BITS-1:0]         dcl_data [NLD],
  input  logic [1:0]          dcl_replay [NLD],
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
  output logic [NLD-1:0]      dcl_req_tlb_ok,
  output logic [NLD-1:0]      dcl_req_replay,
  output logic [PA_BITS-1:0]    dcl_req_addr [NLD],
  output logic [31:0]           dcl_req_pc   [NLD],
  output logic [38:0]           dcl_req_va   [NLD],
  output logic [30:0]           dcl_req_id_o [NLD],
  output logic [NST_DC-1:0]     dcs_req_valid,
  output logic [PA_BITS-1:0]    dcs_req_addr   [NST_DC],
  output logic [1:0]            dcs_req_vcolor [NST_DC],
  output logic [DST_DATA_W-1:0] dcs_req_data   [NST_DC],
  output logic [DST_STRB_W-1:0] dcs_req_strb   [NST_DC],
  output logic [SQW-1:0]        dcs_req_id_o   [NST_DC],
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
  output logic [1:0]          pf_xans_vcolor [NLD]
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
  logic [NRP-1:0]  rp_v_q;
  logic [LQW-1:0]  rp_ldq_q [NRP];
  logic            srp_v_q;
  logic [SQW-1:0]  srp_stq_q;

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
  logic [LQ-1:0]   empty_w, pipe_st, dcw_st, wb3_st, wbp_st, kill_cur, rdy9;
  logic [FPRF_WR_BANK_NUM:0][LQ-1:0] wbp_cls;
  logic [XLEN_BITS-1:0]     res_v [LQ];
  logic [NLD-1:0]  ag_acc;
  logic            mi_v;
  logic [LQW-1:0]  mi_idx;
  logic [PA_BITS-1:0] mi_addr;
  logic [2:0]      mi_func3;
  logic [SQW-1:0]  head_q;
  logic [SQ-1:0]   head_ge_q, head_oh_q;
  logic            head_flag_q;
  /* verilator lint_off UNUSEDSIGNAL */  // count_q & ev_ret are read by sva_lsu bind / ifndef SYNTHESIS SVA
  logic [CNTW-1:0] count_q;
  logic [SQ-1:0]   ev_ret;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CNTW-1:0] ccount_q, tail_tag_q, stq_free_q;
  logic [SQ-1:0]   alive_w, win13, alive_post, alive_fl, cm_go, al_v, done_q_v;
  logic [NRET-1:0] ret_pfx;
  logic [SQ*NDIS_ST-1:0] al_slot;
  logic [SQ-1:0]   trp_v, d_elig, sd_acc;
  lp_sta_info_t    vw [SQ];
  logic [NST-1:0]  sa_acc;
  // Micro-WCB pure-FF views & events
  logic [WCB_ENQ_W-1:0]   wcb_enq_pop;
  logic [NWCB-1:0]        wcb_valid;
  logic [LINEW-1:0]       wcb_line  [NWCB];
  logic [DST_STRB_W-1:0]  wcb_bmask [NWCB];
  logic [DST_DATA_W-1:0]  wcb_data  [NWCB];
  logic                   wcb_any_valid;
  logic [NWCB-1:0]        wcb_drain_hit_mask;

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
  lp_pl2b_t        pl2b_q [NLD];
  lp_l2dec_t       l2a_dec [NLD], l2b_dec [NLD], l2a_dec_eff [NLD], l2b_dec_eff [NLD];
  logic [XLEN_BITS-1:0]     fwd_data [NLD];
  logic [NLD-1:0][XLEN_BITS-1:0] fwd_data_p;
  logic [NLD-1:0]  wbd_l2a, wbd_l2b, wbd_l2b_ep, wbd_l2, rs_dir_raw, rs_dir, wbd_v, wbd_hasdata;
  logic [NLD-1:0]  fp_defer_l2b, fp_defer_rs, rs_busy_eff, cam_en, cam_unk, cam_mdp_blk;
  logic [SQW:0]    cam_lo_tag [NLD];
  logic [LQW-1:0]  rs_idx [NLD], wbd_idx [NLD];
  logic [XLEN_BITS-1:0]     wbd_data [NLD];
  logic [EPW-1:0]  ldq_ep [LQ];
  logic [FPRF_WR_BANK_NUM-1:0][1:0] fpu_due_now_p;
  always_comb begin
    for (int e = 0; e < LQ; e++) ldq_ep[e] = ldq_q[e].epoch;
    for (int p = 0; p < NLD; p++) fwd_data_p[p] = fwd_data[p];
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) fpu_due_now_p[b] = fpu_due_now_bank[b];
  end
  lp_l2 u_l2 (.clk(clk), .rst_n(rst_n), .pl12(pl12_q), .pipe_st(pipe_st), .ldq_ep(ldq_ep), .sq(sq),
              .head_q(head_q), .head_ge_q(head_ge_q), .head_flag_q(head_flag_q), .alive_w(alive_w),
              .can_spec(can_spec),
              .wcb_valid(wcb_valid), .wcb_line(wcb_line),
              .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
              .pl2b_o(pl2b_q), .cam_en(cam_en), .cam_unk(cam_unk),
              .cam_mdp_blk(cam_mdp_blk), .cam_lo_tag(cam_lo_tag),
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

  // Wave 9 T2: Parallel 2-bit unary cap=2 prefix for EXP-121 4B x 2W_sh_2fpu L3 FP write-bank admission
  // (L2b p=0..3 > DCache HIT p=0..3). Eliminates 8-step serial fp_bused adder chain & 4x24:1 pl2b ldq_q muxes!
  logic [NLD-1:0]  wbd_is_fp, wbd_dest_en;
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
    logic [NLD-1:0]                        l2b_is_fp, rs_is_fp, wbd_l2a_raw;
    logic [1:0]                            l2b_bank [NLD], rs_bank [NLD];

    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      cap_ge2[b] = (fpu_due_next_bank[b] == 2'd0);
      cap_ge1[b] = (fpu_due_next_bank[b] <= 2'd1);
    end

    // Pass 1 (parallel across banks 0..3): L2b STLF / WCB forwards (pure-FF pl2b_dest_q!)
    for (int p = 0; p < NLD; p++) begin
      l2b_is_fp[p] = (pl2b_dest_q[p] >= PRFW'(FP_TAG_BASE));
      l2b_bank[p]  = pl2b_dest_q[p][1:0];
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

    for (int p = 0; p < NLD; p++) begin
      fp_defer_l2b[p] = wbd_l2b[p] && l2b_is_fp[p] && !l2b_b_al[l2b_bank[p]][p];
      l2b_dec_eff[p]  = l2b_dec[p];
      if (fp_defer_l2b[p]) l2b_dec_eff[p].act = L2_WBP;
      wbd_l2b_ep[p]  = wbd_l2b[p] && !fp_defer_l2b[p];
      wbd_l2a_raw[p] = pl12_q[p].v && (pl12_q[p].tlb == PL12_TLB_PF) &&
                       pipe_st[pl12_q[p].ldq] && (pl12_q[p].epoch == ldq_q[pl12_q[p].ldq].epoch);
      wbd_l2a[p]     = wbd_l2a_raw[p] && !wbd_l2b_ep[p];
      l2a_dec_eff[p] = l2a_dec[p];
      if (wbd_l2a[p]) l2a_dec_eff[p].act = L2_WBD;
      wbd_l2[p]      = wbd_l2b_ep[p] || wbd_l2a_raw[p];
    end

    // Pass 2 (parallel across banks 0..3): DCache HIT completions
    for (int p = 0; p < NLD; p++) begin
      logic rs_l2a_dcw, rs_in_range;
      rs_in_range = (dcl_req_id[p][LMW-1:0] < LMW'(LQ));
      rs_idx[p]   = dcl_req_id[p][LQW-1:0];
      rs_l2a_dcw  = 1'b0;
      for (int q = 0; q < NLD; q++) begin
        if (pl12_q[q].v && (pl12_q[q].ldq == rs_idx[p]) &&
            (pl12_q[q].epoch == dcl_req_id[p][LMW +: EPW]) && (l2a_dec[q].act == L2_DCW)) begin
          rs_l2a_dcw = 1'b1;
        end
      end
      rs_dir_raw[p] = dcl_valid[p] && !dcl_req_id[p][31] && rs_in_range &&
                      (dcw_st[rs_idx[p]] || (pipe_st[rs_idx[p]] && rs_l2a_dcw)) &&
                      (dcl_req_id[p][LMW +: EPW] == ldq_q[rs_idx[p]].epoch) &&
                      dcl_replay[p] == REPLAY_HIT && !wbd_l2[p];
      rs_is_fp[p]   = !ldq_q[rs_idx[p]].pf && !ldq_q[rs_idx[p]].ma &&
                      (ldq_q[rs_idx[p]].dest_preg >= PRFW'(FP_TAG_BASE));
      rs_bank[p]    = ldq_q[rs_idx[p]].dest_preg[1:0];
    end

    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      for (int p = 0; p < NLD; p++) begin
        rs_b_req[b][p] = rs_dir_raw[p] && rs_is_fp[p] && (rs_bank[p] == 2'(b));
      end
      rs_b_al[b] = unary_cap2_allow4(rem2_ge1[b], rem2_ge2[b], rs_b_req[b][2:0]);
    end

    for (int p = 0; p < NLD; p++) begin
      fp_defer_rs[p] = rs_dir_raw[p] && rs_is_fp[p] && !rs_b_al[rs_bank[p]][p];
      rs_dir[p]      = rs_dir_raw[p] && !fp_defer_rs[p];
      rs_busy_eff[p] = wbd_l2[p] || fp_defer_rs[p];
      wbd_v[p]       = wbd_l2[p] || rs_dir[p];
      wbd_idx[p]     = wbd_l2b_ep[p]
                       ? pl2b_q[p].ldq : (wbd_l2a[p] ? pl12_q[p].ldq : rs_idx[p]);
      wbd_hasdata[p] = wbd_l2b_ep[p]
                       ? 1'b1 : (wbd_l2a[p] ? 1'b0 : 1'b1);
      // Wave 9 T1+T8: pre-register L3 dest/is_fp/dest_en into lp_l3
      wbd_dest[p]    = wbd_l2b_ep[p] ? pl2b_dest_q[p]
                                     : (wbd_l2a[p] ? PRFW'(0) : ldq_q[rs_idx[p]].dest_preg);
      wbd_is_fp[p]   = wbd_l2b_ep[p] ? l2b_is_fp[p]
                                     : (wbd_l2a[p] ? 1'b0     : rs_is_fp[p]);
      wbd_dest_en[p] = !wbd_l2a[p] && (wbd_dest[p] != PRFW'(0));
      // W5-2b: carry faulting vaddr in wbd_data on wbd_l2a (PL12_TLB_PF) so lp_wb reads l3_data_q directly (0.18 ns!)
      wbd_data[p]    = wbd_l2b_ep[p] ? fwd_data[p]
                   : (wbd_l2a[p]     ? ldq_q[pl12_q[p].ldq].result
                                     : extract_data(dcl_data[p], ldq_q[rs_idx[p]].paddr[OW-1:0],
                                                    ldq_q[rs_idx[p]].func3));
    end
  end

  // ------------------------------------------------------------------ L3 register
  logic [NLD-1:0]  wbd_kill;
  logic [NLD-1:0]  wbw_v, wbw_hd, wbw_is_fp, wbw_dest_en;
  logic [1:0]      wbw_fp_bank [NLD];
  logic [PRFW-1:0] wbw_dest [NLD];
  logic [LQW-1:0]  wbw_idx [NLD];
  logic [XLEN_BITS-1:0]     wbw_data [NLD];
  logic [NWBP-1:0] wb_wp_acc, wb_wp_wk_en;
  logic [LQ-1:0]   wb_wp_oh [NWBP];
  logic [PRFW-1:0] wb_wp_wk_dest [NWBP];
  logic [NLD-1:0]  l1_spec_w;
  lp_l1in_t        l1 [NLD];
  logic [LQW-1:0]  pl2b_idx [NLD];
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
    .clk(clk), .rst_n(rst_n), .wbd_v(wbd_v), .wbd_kill(wbd_kill), .wbd_idx(wbd_idx),
    .wbd_hasdata(wbd_hasdata), .wbd_data(wbd_data), .wbd_is_fp(wbd_is_fp),
    .wbd_dest(wbd_dest), .wbd_dest_en(wbd_dest_en), .wb3_st(wb3_st),
    .wbw_v(wbw_v), .wbw_idx(wbw_idx), .wbw_hd(wbw_hd),
    .wbw_data(wbw_data), .wbw_is_fp(wbw_is_fp), .wbw_fp_bank(wbw_fp_bank),
    .wbw_dest(wbw_dest), .wbw_dest_en(wbw_dest_en));
  logic [7:0]      ag_pc8 [NLD];
  lp_wake #(.USE_PRE_META(1'b1)) u_wake (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .dec_rob_idx(dec_rob_idx), .dec_rob_flag(dec_rob_flag),
    .l1(l1), .ag_pc8(ag_pc8), .ld_retry_busy(ld_retry_busy),
    .pl12(pl12_q), .pl2b_idx(pl2b_idx), .pipe_st(pipe_st), .ldq_q(ldq_q),
    .wbd_v(wbd_v), .wbd_idx(wbd_idx), .wbd_l2b_ep(wbd_l2b_ep),
    .wbw_v(wbw_v), .wbw_idx(wbw_idx),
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

  lp_wb #(.USE_EXT_SIDECAR(1'b1), .USE_PRE_L3_FP(1'b1), .USE_PRE_WBP_CLS(1'b1)) u_wb (
    .clk(clk), .rst_n(rst_n), .flush(rb_flush), .mispred(dec_mispred),
    .wbd_v(wbw_v), .wbd_idx(wbw_idx), .wbd_hasdata(wbw_hd), .wbd_data(wbw_data),
    .ldq_q(ldq_q), .ldq_res(res_v), .wbp_vec(wbp_sel), .sq(sq), .alive_w(alive_w), .head_ge_q(head_ge_q),
    .rsv_valid(rsv_valid_q), .rsv_addr(rsv_addr_q), .fpu_due_now_bank(fpu_due_now_p), .sq_nc(sq_nc),
    .l3_is_fp(wbw_is_fp), .l3_fp_bank(wbw_fp_bank), .l3_dest_in(wbw_dest), .l3_dest_en_in(wbw_dest_en),
    .wbp_cls_in(wbp_cls),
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

  // ------------------------------------------------------------------ L1 (P6 .. P9, P12)
  lp_tl_t          tl_l [NLD], tl_s [NST];
  logic [1:0]      l_tlb [NLD];
  logic            l_hit [NLD], l_mmio [NLD];
  logic [PA_BITS-1:0]  l_paddr [NLD];
  logic [PA_ADJ_W-1:0] l_paddr_p1 [NLD], l_paddr_m1 [NLD];
  logic [PA_ADJ_W-1:0] tl_s_p1 [NST], tl_s_m1 [NST];
  logic [NRP-1:0]       rp_cons, rp_pipe, rp_kill, rp_need_q;
  logic [2:0]           rp_s_rank_q [NRP], rp_p_rank_q [NRP], rp_np_rank_q [NRP];
  logic [NRP-1:0]       rp_s_rank_oh_q [NRP], rp_p_rank_oh_q [NRP];
  logic [NLD-1:0]       ag_kill, l1_kill, ag_bloom;
  lp_rp_ent_t           rp_f_q [NRP];
  logic [XLEN_BITS-1:0] srp_vaddr_q;
  logic [40:0]          sq_va41 [SQ];
  logic [EPW-1:0]       ag_epoch [NLD];
  logic [NLD-1:0]       ag_ss_v;
  logic [SSIDW-1:0]     ag_ssid [NLD];
  logic [MDPW-1:0]      ag_mdp [NLD];
  logic [NST-1:0]       s1_v, s1_replay, tl_s_miss;
  logic [SQW-1:0]       s1_stq [NST];
  logic                 srp_cons, srp_ok, pf_any;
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
    for (int r = 0; r < NRP; r++) begin
      rp_kill[r] = rb_flush || (dec_mispred && ttg_rob_younger(rp_f_q[r].rob_idx, rp_f_q[r].rob_flag,
                                                               dec_rob_idx, dec_rob_flag));
    end
    for (int j = 0; j < SQ; j++) sq_va41[j] = sq[j].vaddr[40:0];
    // Registered replay invariants (guarded by SVA below): eliminates 64:1 pipe_st/sq muxes before lp_l1 -> mmu_req
    rp_pipe = rp_v_q;
    srp_ok  = srp_v_q;
  end

  lp_l1 #(.USE_PRE_RP_RANK(1'b1)) u_l1 (
    .ag(agl), .ag_acc(ag_acc), .ag_kill(ag_kill), .ag_rq(ag_rq), .ag_epoch(ag_epoch),
    .ag_ss_v(ag_ss_v), .ag_ssid(ag_ssid), .ag_pc8(ag_pc8), .ag_mdp(ag_mdp),
    .sa(ags), .sa_acc(sa_acc),
    .rp_v(rp_v_q), .rp_ldq(rp_ldq_q), .rp_pipe(rp_pipe), .rp_kill(rp_kill), .rp_f(rp_f_q),
    .rp_need_pre(rp_need_q), .rp_s_rank_pre(rp_s_rank_q), .rp_p_rank_pre(rp_p_rank_q),
    .rp_np_rank_pre(rp_np_rank_q), .rp_s_rank_oh_pre(rp_s_rank_oh_q), .rp_p_rank_oh_pre(rp_p_rank_oh_q),
    .srp_v(srp_v_q), .srp_stq(srp_stq_q), .srp_ok(srp_ok), .srp_vaddr(srp_vaddr_q),
    .amo_want_dcl0(amo_want_dcl0),
    .mmu_valid(mmu_valid), .mmu_paddr(mmu_paddr), .mmu_paddr_p1(mmu_paddr_p1), .mmu_paddr_m1(mmu_paddr_m1),
    .mmu_mmio(mmu_mmio), .mmu_pa_ovf(mmu_pa_ovf), .mmu_result(mmu_result), .mmu_entry(mmu_entry),
    .mmu_req_valid(mmu_req_valid), .mmu_req_vaddr(mmu_req_vaddr), .mmu_req_idx(mmu_req_idx),
    .mmu_req_st(mmu_req_st), .mmu_req_is_pf(mmu_req_is_pf),
    .l1(l1), .l1_kill(l1_kill), .tl_l(tl_l), .l_tlb(l_tlb), .l_hit(l_hit), .l_paddr(l_paddr),
    .l_paddr_p1(l_paddr_p1), .l_paddr_m1(l_paddr_m1), .l_mmio(l_mmio), .rp_cons(rp_cons),
    .s1_v(s1_v), .s1_replay(s1_replay), .s1_stq(s1_stq), .tl_s(tl_s),
    .tl_s_p1(tl_s_p1), .tl_s_m1(tl_s_m1), .tl_s_miss(tl_s_miss),
    .srp_cons(srp_cons), .pf_any(pf_any), .pf_xq_v, .pf_xq_va, .pf_xq_llc,
    .pf_xq_pop, .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor);

  // memory speculation: 1-cycle registered post-DTLB 32-bit PA check + decoupled RawQueue[64] + LSU Store Sets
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
      logic [2:0]     st_f3;
      ix                    = s1_stq[k];
      st_f3                 = s1_replay[k] ? sq[srp_stq_q].func3    : ags[k].func3;
      sta_chk_d[k]          = '0;
      sta_chk_d[k].v        = s1_v[k] && tl_s[k].hit && !tl_s[k].mmio &&
                              !rb_flush && !(dec_mispred && !alive_fl[ix]);
      sta_chk_d[k].stq      = ix;
      sta_chk_d[k].stq_oh   = SQ'(64'd1) << ix;
      sta_chk_d[k].rob_idx  = s1_replay[k] ? sq[srp_stq_q].rob_idx  : ags[k].rob_idx;
      sta_chk_d[k].rob_flag = s1_replay[k] ? sq[srp_stq_q].rob_flag : ags[k].rob_flag;
      sta_chk_d[k].pa_h     = s3b_rawq_hash18(tl_s[k].paddr);
      sta_chk_d[k].bmask    = byte_mask8(tl_s[k].paddr[2:0], st_f3);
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
    logic [2:0] st_f3_sva;
    assign st_f3_sva = s1_replay[k] ? sq[srp_stq_q].func3 : ags[k].func3;
    assert property (@(posedge clk) disable iff (!rst_n)
      sta_chk_d[k].v |-> !is_addr_misaligned(tl_s[k].paddr[2:0], st_f3_sva[1:0]))
      else $error("[lp_core] S3b natural-alignment violated on sta_chk[%0d] pa=%h f3=%b",
                  k, tl_s[k].paddr, st_f3_sva);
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
    .pl12(pl12_q), .pipe_st(pipe_st), .ldq_q(ldq_q),
    .cam_unk(cam_unk), .cam_lo_tag(cam_lo_tag),
    .mdp_trn_keep(mdp_trn_keep),
    .can_spec(can_spec), .l2a_rawq_slot(l2a_rawq_slot),
    .rawq_o(rawq_q), .rawq_v_o(rawq_v_q), .vio_new(vio_new), .vio_req(o_vio_req)
  );
  // 256-bit registered STQ word-address bloom filter (vaddr[10:3]) for L1 speculative DCache launch gating
  // 2x(4->16) factored pre-decode + parallel OR-reduction (eliminates 256x67 8-bit comparator grid, 0-cycle change).
  localparam int BLOOM_N = SQ + NST;
  logic [255:0]             stq_bloom_q, stq_bloom_d;
  logic [BLOOM_N-1:0][15:0] bloom_lo, bloom_hi;
  always_comb begin
    for (int j = 0; j < SQ; j++) begin
      logic       en_j;
      logic [7:0] idx_j;
      en_j  = alive_w[j] && sq[j].va_v && !sq[j].suppress;
      idx_j = sq[j].vaddr[10:3];
      for (int d = 0; d < 16; d++) begin
        bloom_lo[j][d] = en_j && (idx_j[3:0] == 4'(d));
        bloom_hi[j][d] = (idx_j[7:4] == 4'(d));
      end
    end
    for (int k = 0; k < NST; k++) begin
      logic [7:0] idx_k;
      idx_k = ags[k].vaddr[10:3];
      for (int d = 0; d < 16; d++) begin
        bloom_lo[SQ + k][d] = sa_acc[k] && (idx_k[3:0] == 4'(d));
        bloom_hi[SQ + k][d] = (idx_k[7:4] == 4'(d));
      end
    end
    for (int b = 0; b < 256; b++) begin
      logic [BLOOM_N-1:0] hit_b;
      for (int s = 0; s < BLOOM_N; s++) begin
        hit_b[s] = bloom_lo[s][b & 15] & bloom_hi[s][b >> 4];
      end
      stq_bloom_d[b] = |hit_b;
    end
  end
  always_ff @(posedge clk) begin
    if (!rst_n) stq_bloom_q <= '0;
    else        stq_bloom_q <= stq_bloom_d;
  end

  // W2: lookup 256-bit STQ bloom filter directly on agl[k].vaddr[10:3] in parallel with lp_l1 (replays bypass bloom)
  always_comb begin
    for (int k = 0; k < NLD; k++) ag_bloom[k] = stq_bloom_q[agl[k].vaddr[10:3]];
  end

  logic [NLD-1:0]      l1b_dcl_req_valid, l1b_dcl_req_tlb_ok;
  logic [PA_BITS-1:0]  l1b_dcl_req_addr [NLD];
  logic [30:0]         l1b_dcl_req_id_o [NLD];

  lp_l1b u_l1b (.clk(clk),
                .l1(l1), .l1_kill(l1_kill), .ag_bloom(ag_bloom),
                .l_hit(l_hit), .l_mmio(l_mmio), .l_paddr(l_paddr),
                .l_paddr_p1(l_paddr_p1), .l_paddr_m1(l_paddr_m1), .l_tlb(l_tlb),
                .ld_retry_busy(ld_retry_busy),
                .l1_spec_w(l1_spec_w),
                .l1_launch_pre(l1_launch_pre), .dcl_req_valid(l1b_dcl_req_valid),
                .dcl_req_tlb_ok(l1b_dcl_req_tlb_ok), .dcl_req_addr(l1b_dcl_req_addr),
                .dcl_req_id_o(l1b_dcl_req_id_o), .pl12_q(pl12_q));

  // Port 0 shares idle DCache load slot with 1-entry Post-STQ lp_amo engine (pure-FF amo_dc_fire mux)
  assign dcl_req_valid[0]  = amo_dc_fire ? 1'b1        : l1b_dcl_req_valid[0];
  assign dcl_req_tlb_ok[0] = amo_dc_fire ? 1'b1        : l1b_dcl_req_tlb_ok[0];
  assign dcl_req_replay[0] = amo_dc_fire ? 1'b1
                             : (l1b_dcl_req_valid[0] && l1[0].replay && (ldq_q[l1[0].ldq].rtype != REPLAY_HIT));
  assign dcl_req_addr[0]   = amo_dc_fire ? amo_dc_addr : l1b_dcl_req_addr[0];
  assign dcl_req_pc[0]     = amo_dc_fire ? 32'd0       : (l1[0].replay ? ldq_q[l1[0].ldq].pc : ag_meta[0].pc);
  assign dcl_req_va[0]     = amo_dc_fire ? amo_dc_va   : l1[0].vaddr[38:0];
  assign dcl_req_id_o[0]   = amo_dc_fire ? amo_dc_id   : l1b_dcl_req_id_o[0];

  for (genvar k = 1; k < NLD; k++) begin : g_rpl  // EXP-009/048: replay flag, load PC, and Sv39 VA for Berti
    assign dcl_req_valid[k]  = l1b_dcl_req_valid[k];
    assign dcl_req_tlb_ok[k] = l1b_dcl_req_tlb_ok[k];
    assign dcl_req_replay[k] = l1b_dcl_req_valid[k] && l1[k].replay && (ldq_q[l1[k].ldq].rtype != REPLAY_HIT);
    assign dcl_req_addr[k]   = l1b_dcl_req_addr[k];
    assign dcl_req_pc[k]     = l1[k].replay ? ldq_q[l1[k].ldq].pc : ag_meta[k].pc;
    assign dcl_req_va[k]     = l1[k].vaddr[38:0];
    assign dcl_req_id_o[k]   = l1b_dcl_req_id_o[k];
  end

  // ------------------------------------------------------------------ STA events broadcast to the wake-up (P13)
  // vw carries pre-DTLB STQ fields in parallel with DTLB; tl_s[k] / tl_s_p1 / tl_s_m1 overlay directly (no 64:1 mux or
  // 29b adder after DTLB)
  lp_sta_info_t sta_info [NST];
  logic [SQ-1:0] ev_sta, ev_sc;
  always_comb begin
    ev_sta = '0;
    for (int k = 0; k < NST; k++) begin
      sta_info[k]          = vw[s1_stq[k]];
      sta_info[k].v        = s1_v[k] && (!s1_replay[k] || tl_s[k].hit || tl_s[k].pf || tl_s[k].ma);
      sta_info[k].stq      = s1_stq[k];
      sta_info[k].pa_v     = tl_s[k].hit ? 1'b1          : vw[s1_stq[k]].pa_v;
      sta_info[k].paddr    = tl_s[k].hit ? tl_s[k].paddr : vw[s1_stq[k]].paddr;
      sta_info[k].paddr_p1 = tl_s[k].hit ? tl_s_p1[k]    : PA_ADJ_W'(1);
      sta_info[k].paddr_m1 = tl_s[k].hit ? tl_s_m1[k]    : {PA_ADJ_W{1'b1}};
      if (sta_info[k].v) ev_sta[s1_stq[k]] = 1'b1;
    end
  end
  assign ev_sc = sc_go;

  // STAEV_REG (model CFG_LSU_STAEV_REG): the STA / STD events and the broadcast views (the STQ entry after this
  // cycle's DTLB result / STD write)
  // are registered: a parked load is woken one cycle later, from the registered view, so the DTLB result -> STQ update
  // -> wake-up confirm chain
  // is cut here. The retire and SC events and the alive check are not delayed.
  logic [SQ-1:0] ev_sta_w, ev_data_w;
  lp_sta_info_t  sta_info_w [NST];
  lp_std_t       sdw_w [NSD];
  logic [SQ-1:0] ev_sta_q, ev_data_q;
  lp_sta_info_t  sta_info_q [NST];
  lp_std_t       sdw_q [NSD];
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ev_sta_q <= '0;
      ev_data_q <= '0;
      for (int k = 0; k < NST; k++) sta_info_q[k] <= '0;
      for (int k = 0; k < NSD; k++) sdw_q[k] <= '0;
    end else begin
      ev_sta_q <= ev_sta;
      ev_data_q <= sd_acc;
      for (int k = 0; k < NST; k++) sta_info_q[k] <= sta_info[k];
      for (int k = 0; k < NSD; k++) sdw_q[k] <= sdw[k];
    end
  end
  assign ev_sta_w = ev_sta_q;
  assign ev_data_w = ev_data_q;
  for (genvar k = 0; k < NST; k++) begin : g_si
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
    .sdw(sdw), .ags(ags), .s1_v(s1_v), .s1_stq(s1_stq), .tl_s_miss(tl_s_miss), .tl_s(tl_s),
    .al_v(al_v), .al_slot(al_slot), .dis_st(dis_stw_act),
    .dr_mmio(dr_mmio), .srp_take(srp_take),
    .amo_stq_mask(amo_stq_mask), .amo_stq_wr_v(amo_stq_wr_v), .amo_stq_wr_data(amo_stq_wr_data),
    .sq(sq), .sq_nc(sq_nc), .vw(vw), .trp_v(trp_v),
    .d_elig(d_elig), .sd_acc(sd_acc), .sa_acc(sa_acc));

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
    .pl12(pl12_q), .l2a_dec(l2a_dec_eff), .pl2b(pl2b_q), .l2b_dec(l2b_dec_eff), .l2b_fwd_data(fwd_data_p),
    .dcl_valid(dcl_valid), .dcl_req_id(dcl_req_id), .dcl_data(dcl_data),
    .dcl_replay(dcl_replay), .rs_busy(rs_busy_eff),
    .wb_go(wb_go),
    .cam_en(cam_en), .cam_unk(cam_unk), .cam_mdp_blk(cam_mdp_blk), .l2a_rawq_slot(l2a_rawq_slot),
    .fb_new_v(fb_new_v), .fb_new_hit(fb_new_hit),
    .agl(agl), .ag_acc(ag_acc), .ag_meta(ag_meta), .ag_rq(ag_rq),
    .l1(l1), .tl_l(tl_l), .l1_launch_pre(l1_launch_pre), .l1_tlb_ok(l1b_dcl_req_tlb_ok),
    .rb_hi_valid(rb_hi_valid), .rb_hi_rob_idx(rb_hi_rob_idx), .rb_head_valid(rb_head_valid),
    .rb_head_rob_idx(rb_head_rob_idx), .stq_head_tag({head_flag_q, head_q}), .unc_busy(unc_valid_post_resp),
    .head_tag({head_flag_q, head_q}),
    .ev_sta(ev_sta_w), .ev_data(ev_data_w), .ret_pfx(ret_pfx), .ev_sc(ev_sc),
    .stq_va_v(stq_va_v), .stq_data_v(stq_data_v), .stq_sc_ok(stq_sc_ok),
    .alive_post(alive_w),
    .sta_info(sta_info_w), .sdw(sdw_w), .fill_v(fill_en), .fill_line(fill_line),
    .wcb_valid_q(wcb_valid), .wcb_drain_hit_mask(wcb_drain_hit_mask),
    .rp_pick(rp_pick),
    .q_o(ldq_q), .empty_w(empty_w), .res_v(res_v),
    .pipe_st(pipe_st), .dcw_st(dcw_st), .wb3_st(wb3_st), .wbp_st(wbp_st), .wbp_cls_o(wbp_cls),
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
    .clk(clk), .rst_n(rst_n), .sq(sq), .d_elig(d_elig), .win13(win13), .head_q(head_q), .head_oh_q(head_oh_q),
    .retry_busy(dcs_busy_in), .unc_busy(unc_valid_q), .dcs_valid(dcs_valid), .dcs_req_id(dcs_req_id),
    .dcs_replay(dcs_replay), .fill_v(fill_en), .fill_line(fill_line),
    .enq_pop(wcb_enq_pop), .dr_mmio(dr_mmio),
    .req_valid(dcs_req_valid), .req_addr(dcs_req_addr), .req_vcolor(dcs_req_vcolor),
    .req_data(dcs_req_data), .req_strb(dcs_req_strb), .req_id(dcs_req_id_o),
    .wcb_valid(wcb_valid), .wcb_line(wcb_line), .wcb_bmask(wcb_bmask), .wcb_data(wcb_data),
    .wcb_any_valid(wcb_any_valid), .wcb_drain_hit_mask(wcb_drain_hit_mask),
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

  lp_rsv u_rsvm (.clk(clk), .rst_n(rst_n),
                 .cm_valid(cm_valid), .cm_rob_idx(cm_rob_idx), .cm_rob_flag(cm_rob_flag),
                 .lr1_v(lr1_v), .lr1_addr(lr1_addr), .lr1_rob_idx(lr1_rob_idx), .lr1_rob_flag(lr1_rob_flag),
                 .sc_clr(sc_clr),
                 .lr2_v(lr2_v), .lr2_addr(lr2_addr), .lr2_rob_idx(lr2_rob_idx), .lr2_rob_flag(lr2_rob_flag),
                 .pf_any(pf_any), .rb_flush(rb_flush), .rb_exception(rb_exception), .mispred(dec_mispred),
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
