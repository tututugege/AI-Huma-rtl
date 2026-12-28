// Wave 9 Track 1 (T1/T2/T3/T4/T5) cycle-exact directed + random equivalence testbench:
//   1. T1 (lp_wb): 5-class parallel first_2_set + pre-registered l3_is_fp/dest vs frozen 8add1a7 ref_lp_wb
//   2. T2 (lp_core FP bank admission): 2-stage parallel unary cap=2 prefix vs 8add1a7 8-step serial fp_bused loop
//   3. T3 + T4 (lp_l1 + tlb_mmu_core): forward mmu_req_is_pf + pre-registered rp ranks + decoupled STA port q=4
//      + parallel pf_oh vs frozen 8add1a7 ref_lp_l1 + legacy boomerang tlb_mmu_core(FWD_REQ_IS_PF=0)
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import lp_pkg::*;
  import tlb_mmu_pkg::*;
#(
  parameter int NVEC = 100000
);

  logic clk, rst_n;
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  // =========================================================================
  // 1. T1: lp_wb (USE_PRE_L3_FP=1) vs 8add1a7 ref_lp_wb
  // =========================================================================
  logic                 wb_flush, wb_mispred, wb_rsv_v;
  logic [PA_BITS-1:0]   wb_rsv_addr;
  logic [NLD-1:0]       wb_wbd_v, wb_wbd_hd, wb_l3_is_fp, wb_l3_dest_en;
  logic [1:0]           wb_l3_fp_bank [NLD];
  logic [PRFW-1:0]      wb_l3_dest    [NLD];
  logic [LQW-1:0]       wb_wbd_idx    [NLD];
  logic [XLEN_BITS-1:0] wb_wbd_data   [NLD], wb_ldq_res [LQ];
  lp_ldq_t              wb_ldq [LQ];
  logic [LQ-1:0]        wb_wbp_vec;
  lp_stq_t              wb_sq [SQ];
  logic [SQ-1:0]        wb_alive, wb_head_ge;
  logic [FPRF_WR_BANK_NUM-1:0][1:0] wb_fpu_due_now;

  logic [LQ-1:0]        d_wb_go, r_wb_go;
  logic [SQ-1:0]        d_wb_go_s, r_wb_go_s, d_sc_go, r_sc_go;
  logic [NWBP-1:0]      d_wp_acc, r_wp_acc;
  logic [LQ-1:0]        d_wp_oh [NWBP], r_wp_oh [NWBP];
  logic [NLD-1:0]       d_wb_v, r_wb_v, d_wb_rf, r_wb_rf, d_wb_de, r_wb_de;
  logic [NLD-1:0]       d_wb_pfl, r_wb_pfl, d_wb_pfs, r_wb_pfs, d_wb_mal, r_wb_mal, d_wb_mas, r_wb_mas;
  logic [NLD-1:0]       d_wb_isw, r_wb_isw, d_wb_ish, r_wb_ish;
  logic [XLEN_BITS-1:0] d_wb_diag [NLD], r_wb_diag [NLD], d_wb_res [NLD], r_wb_res [NLD];
  logic [PRFW-1:0]      d_wb_dst [NLD], r_wb_dst [NLD];
  logic [ROBW-1:0]      d_wb_rob [NLD], r_wb_rob [NLD];
  logic [NST-1:0]       d_sta_v, r_sta_v, d_sta_rf, r_sta_rf, d_sta_pf, r_sta_pf, d_sta_ma, r_sta_ma;
  logic [XLEN_BITS-1:0] d_sta_va [NST], r_sta_va [NST];
  logic [ROBW-1:0]      d_sta_rob [NST], r_sta_rob [NST];
  logic                 d_lr1_v, r_lr1_v, d_lr1_rf, r_lr1_rf, d_sc_clr, r_sc_clr;
  logic                 d_lr2_v, r_lr2_v, d_lr2_rf, r_lr2_rf, d_amo_f, r_amo_f;
  logic [PA_BITS-1:0]   d_lr1_a, r_lr1_a, d_lr2_a, r_lr2_a;
  logic [ROBW-1:0]      d_lr1_r, r_lr1_r, d_lr2_r, r_lr2_r;

  always_comb begin
    for (int p = 0; p < NLD; p++) begin
      logic flt_p;
      flt_p            = wb_ldq[wb_wbd_idx[p]].pf || wb_ldq[wb_wbd_idx[p]].ma;
      wb_l3_is_fp[p]   = !flt_p && (wb_ldq[wb_wbd_idx[p]].dest_preg >= PRFW'(FP_TAG_BASE));
      wb_l3_fp_bank[p] = wb_ldq[wb_wbd_idx[p]].dest_preg[1:0];
      wb_l3_dest[p]    = flt_p ? PRFW'(0) : wb_ldq[wb_wbd_idx[p]].dest_preg;
      wb_l3_dest_en[p] = !flt_p && (wb_ldq[wb_wbd_idx[p]].dest_preg != '0);
    end
  end

  logic [PRFW-1:0]      d_wp_wk_dest [NWBP];
  logic [NWBP-1:0]      d_wp_wk_en;
  logic [FPRF_WR_BANK_NUM:0][LQ-1:0] wb_wbp_cls;
  always_comb begin
    wb_wbp_cls = '0;
    for (int e = 0; e < LQ; e++) begin
      logic fp_e;
      fp_e = !wb_ldq[e].pf && !wb_ldq[e].ma && (wb_ldq[e].dest_preg >= PRFW'(FP_TAG_BASE));
      if (wb_wbp_vec[e]) begin
        if (fp_e) wb_wbp_cls[{1'b0, wb_ldq[e].dest_preg[1:0]}][e] = 1'b1;
        else      wb_wbp_cls[FPRF_WR_BANK_NUM][e]                 = 1'b1;
      end
    end
  end

  lp_wb #(.USE_EXT_SIDECAR(1'b0), .USE_PRE_L3_FP(1'b1), .USE_PRE_WBP_CLS(1'b1)) u_dut_wb (
    .clk, .rst_n, .flush(wb_flush), .mispred(wb_mispred),
    .wbd_v(wb_wbd_v), .wbd_idx(wb_wbd_idx), .wbd_hasdata(wb_wbd_hd), .wbd_data(wb_wbd_data),
    .ldq_q(wb_ldq), .ldq_res(wb_ldq_res), .wbp_vec(wb_wbp_vec),
    .sq(wb_sq), .alive_w(wb_alive), .head_ge_q(wb_head_ge),
    .rsv_valid(wb_rsv_v), .rsv_addr(wb_rsv_addr),
    .fpu_due_now_bank(wb_fpu_due_now), .sq_nc('0),
    .l3_is_fp(wb_l3_is_fp), .l3_fp_bank(wb_l3_fp_bank), .l3_dest_in(wb_l3_dest), .l3_dest_en_in(wb_l3_dest_en),
    .wbp_cls_in(wb_wbp_cls),
    .amo_wb_v(1'b0), .amo_wb_stq('0), .amo_wb_pf(1'b0), .amo_wb_ma(1'b0),
    .amo_wb_dest_en(1'b0), .amo_wb_dest('0), .amo_wb_rob('0), .amo_wb_rob_flag(1'b0),
    .amo_wb_vaddr('0), .amo_wb_old('0), .amo_wb_fire(d_amo_f),
    .wb_go(d_wb_go), .wb_go_s(d_wb_go_s), .sc_go(d_sc_go),
    .wp_acc(d_wp_acc), .wp_oh(d_wp_oh),
    .wp_wk_dest(d_wp_wk_dest), .wp_wk_en(d_wp_wk_en),
    .wb_valid(d_wb_v), .wb_diag(d_wb_diag), .wb_result(d_wb_res),
    .wb_dest(d_wb_dst), .wb_rob(d_wb_rob), .wb_rob_flag(d_wb_rf),
    .wb_dest_en(d_wb_de), .wb_pf_load(d_wb_pfl), .wb_pf_store(d_wb_pfs),
    .wb_ma_load(d_wb_mal), .wb_ma_store(d_wb_mas), .wb_isw(d_wb_isw), .wb_ish(d_wb_ish),
    .sta_valid(d_sta_v), .sta_vaddr(d_sta_va), .sta_rob(d_sta_rob),
    .sta_rob_flag(d_sta_rf), .sta_pf(d_sta_pf), .sta_ma(d_sta_ma),
    .lr1_v(d_lr1_v), .lr1_addr(d_lr1_a), .lr1_rob_idx(d_lr1_r), .lr1_rob_flag(d_lr1_rf),
    .sc_clr(d_sc_clr),
    .lr2_v(d_lr2_v), .lr2_addr(d_lr2_a), .lr2_rob_idx(d_lr2_r), .lr2_rob_flag(d_lr2_rf)
  );

  ref_lp_wb #(.USE_EXT_SIDECAR(1'b0)) u_ref_wb (
    .clk, .rst_n, .flush(wb_flush), .mispred(wb_mispred),
    .wbd_v(wb_wbd_v), .wbd_idx(wb_wbd_idx), .wbd_hasdata(wb_wbd_hd), .wbd_data(wb_wbd_data),
    .ldq_q(wb_ldq), .ldq_res(wb_ldq_res), .wbp_vec(wb_wbp_vec),
    .sq(wb_sq), .alive_w(wb_alive), .head_ge_q(wb_head_ge),
    .rsv_valid(wb_rsv_v), .rsv_addr(wb_rsv_addr),
    .fpu_due_now_bank(wb_fpu_due_now), .sq_nc('0),
    .amo_wb_v(1'b0), .amo_wb_stq('0), .amo_wb_pf(1'b0), .amo_wb_ma(1'b0),
    .amo_wb_dest_en(1'b0), .amo_wb_dest('0), .amo_wb_rob('0), .amo_wb_rob_flag(1'b0),
    .amo_wb_vaddr('0), .amo_wb_old('0), .amo_wb_fire(r_amo_f),
    .wb_go(r_wb_go), .wb_go_s(r_wb_go_s), .sc_go(r_sc_go),
    .wp_acc(r_wp_acc), .wp_oh(r_wp_oh),
    .wb_valid(r_wb_v), .wb_diag(r_wb_diag), .wb_result(r_wb_res),
    .wb_dest(r_wb_dst), .wb_rob(r_wb_rob), .wb_rob_flag(r_wb_rf),
    .wb_dest_en(r_wb_de), .wb_pf_load(r_wb_pfl), .wb_pf_store(r_wb_pfs),
    .wb_ma_load(r_wb_mal), .wb_ma_store(r_wb_mas), .wb_isw(r_wb_isw), .wb_ish(r_wb_ish),
    .sta_valid(r_sta_v), .sta_vaddr(r_sta_va), .sta_rob(r_sta_rob),
    .sta_rob_flag(r_sta_rf), .sta_pf(r_sta_pf), .sta_ma(r_sta_ma),
    .lr1_v(r_lr1_v), .lr1_addr(r_lr1_a), .lr1_rob_idx(r_lr1_r), .lr1_rob_flag(r_lr1_rf),
    .sc_clr(r_sc_clr),
    .lr2_v(r_lr2_v), .lr2_addr(r_lr2_a), .lr2_rob_idx(r_lr2_r), .lr2_rob_flag(r_lr2_rf)
  );

  // =========================================================================
  // 2. T2: lp_core parallel unary cap=2 FP bank admission vs 8add1a7 serial loop
  // =========================================================================
  function automatic logic [3:0] unary_cap2_allow4(
    input logic       ge1,
    input logic       ge2,
    input logic [3:0] req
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

  logic [1:0]     t2_fpu_next [FPRF_WR_BANK_NUM];
  logic [NLD-1:0] t2_wbd_l2b, t2_l2b_fp, t2_l2a_pf_raw, t2_rs_raw_ok, t2_rs_fp;
  logic [1:0]     t2_l2b_bk [NLD], t2_rs_bk [NLD];

  logic [NLD-1:0] d_defer_l2b, r_defer_l2b, d_l2b_ep, r_l2b_ep, d_l2a, r_l2a, d_wbd_l2, r_wbd_l2;
  logic [NLD-1:0] d_defer_rs, r_defer_rs, d_rs_dir, r_rs_dir, d_rs_busy, r_rs_busy, d_wbd_v, r_wbd_v;

  // DUT (exact T2 logic from lp_core.sv)
  always_comb begin
    logic [FPRF_WR_BANK_NUM-1:0]          cap_ge1, cap_ge2, rem2_ge1, rem2_ge2;
    logic [FPRF_WR_BANK_NUM-1:0][NLD-1:0] l2b_b_req, l2b_b_al, rs_b_req, rs_b_al;
    logic [NLD-1:0]                       rs_raw;
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      cap_ge2[b] = (t2_fpu_next[b] == 2'd0);
      cap_ge1[b] = (t2_fpu_next[b] <= 2'd1);
    end
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      logic l2b_zero_b, l2b_le1_b;
      for (int p = 0; p < NLD; p++) l2b_b_req[b][p] = t2_wbd_l2b[p] && t2_l2b_fp[p] && (t2_l2b_bk[p] == 2'(b));
      l2b_b_al[b] = unary_cap2_allow4(cap_ge1[b], cap_ge2[b], l2b_b_req[b]);
      l2b_zero_b  = ~(|l2b_b_req[b]);
      l2b_le1_b   = ~((l2b_b_req[b][0] & l2b_b_req[b][1]) | (l2b_b_req[b][0] & l2b_b_req[b][2]) |
                      (l2b_b_req[b][0] & l2b_b_req[b][3]) | (l2b_b_req[b][1] & l2b_b_req[b][2]) |
                      (l2b_b_req[b][1] & l2b_b_req[b][3]) | (l2b_b_req[b][2] & l2b_b_req[b][3]));
      rem2_ge2[b] = cap_ge2[b] && l2b_zero_b;
      rem2_ge1[b] = (cap_ge2[b] && l2b_le1_b) || (cap_ge1[b] && l2b_zero_b);
    end
    for (int p = 0; p < NLD; p++) begin
      d_defer_l2b[p] = t2_wbd_l2b[p] && t2_l2b_fp[p] && !l2b_b_al[t2_l2b_bk[p]][p];
      d_l2b_ep[p]    = t2_wbd_l2b[p] && !d_defer_l2b[p];
      d_l2a[p]       = t2_l2a_pf_raw[p] && !d_l2b_ep[p];
      d_wbd_l2[p]    = d_l2b_ep[p] || t2_l2a_pf_raw[p];
      rs_raw[p]      = t2_rs_raw_ok[p] && !d_wbd_l2[p];
    end
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      for (int p = 0; p < NLD; p++) rs_b_req[b][p] = rs_raw[p] && t2_rs_fp[p] && (t2_rs_bk[p] == 2'(b));
      rs_b_al[b] = unary_cap2_allow4(rem2_ge1[b], rem2_ge2[b], rs_b_req[b]);
    end
    for (int p = 0; p < NLD; p++) begin
      d_defer_rs[p] = rs_raw[p] && t2_rs_fp[p] && !rs_b_al[t2_rs_bk[p]][p];
      d_rs_dir[p]   = rs_raw[p] && !d_defer_rs[p];
      d_rs_busy[p]  = d_wbd_l2[p] || d_defer_rs[p];
      d_wbd_v[p]    = d_wbd_l2[p] || d_rs_dir[p];
    end
  end

  // REF (exact 8add1a7 8-step serial fp_bused loop)
  always_comb begin
    logic [1:0] fp_bcap [FPRF_WR_BANK_NUM], fp_bused [FPRF_WR_BANK_NUM];
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      fp_bcap[b]  = (t2_fpu_next[b] >= 2'(FPRF_WR_BANK_PORTS)) ? 2'd0 : (2'(FPRF_WR_BANK_PORTS) - t2_fpu_next[b]);
      fp_bused[b] = 2'd0;
    end
    for (int p = 0; p < NLD; p++) begin
      r_defer_l2b[p] = 1'b0;
      if (t2_wbd_l2b[p] && t2_l2b_fp[p]) begin
        if (fp_bused[t2_l2b_bk[p]] < fp_bcap[t2_l2b_bk[p]]) fp_bused[t2_l2b_bk[p]] = fp_bused[t2_l2b_bk[p]] + 2'd1;
        else                                                r_defer_l2b[p] = 1'b1;
      end
      r_l2b_ep[p] = t2_wbd_l2b[p] && !r_defer_l2b[p];
      r_l2a[p]    = t2_l2a_pf_raw[p] && !r_l2b_ep[p];
      r_wbd_l2[p] = r_l2b_ep[p] || r_l2a[p];
    end
    for (int p = 0; p < NLD; p++) begin
      logic rs_raw_p;
      rs_raw_p      = t2_rs_raw_ok[p] && !r_wbd_l2[p];
      r_defer_rs[p] = 1'b0;
      if (rs_raw_p && t2_rs_fp[p]) begin
        if (fp_bused[t2_rs_bk[p]] < fp_bcap[t2_rs_bk[p]]) fp_bused[t2_rs_bk[p]] = fp_bused[t2_rs_bk[p]] + 2'd1;
        else                                              r_defer_rs[p] = 1'b1;
      end
      r_rs_dir[p]  = rs_raw_p && !r_defer_rs[p];
      r_rs_busy[p] = r_wbd_l2[p] || r_defer_rs[p];
      r_wbd_v[p]   = r_wbd_l2[p] || r_rs_dir[p];
    end
  end

  // =========================================================================
  // 3. T3 + T4: Closed-loop lp_l1(USE_PRE_RP_RANK=1) + tlb_mmu_core(FWD_REQ_IS_PF=1)
  //             vs frozen 8add1a7 ref_lp_l1 + tlb_mmu_core(FWD_REQ_IS_PF=0)
  // =========================================================================
  lp_agu_ld_t           l1_ag [NLD];
  logic [NLD-1:0]       l1_ag_acc, l1_ag_kill, l1_ag_ss_v;
  logic [LQW-1:0]       l1_ag_rq [NLD];
  logic [EPW-1:0]       l1_ag_ep [NLD];
  logic [SSIDW-1:0]     l1_ag_ssid [NLD];
  logic [7:0]           l1_ag_pc8 [NLD];
  logic [MDPW-1:0]      l1_ag_mdp [NLD];
  lp_agu_st_t           l1_sa [NST];
  logic [NST-1:0]       l1_sa_acc;
  logic [NRP-1:0]       l1_rp_v, l1_rp_kill, l1_rp_need_pre;
  logic [LQW-1:0]       l1_rp_ldq [NRP];
  lp_rp_ent_t           l1_rp_f [NRP];
  logic [2:0]           l1_rp_sr [NRP], l1_rp_pr [NRP], l1_rp_npr [NRP];
  logic [NRP-1:0]       l1_rp_sr_oh [NRP], l1_rp_pr_oh [NRP];
  logic                 l1_srp_v, l1_srp_ok, l1_amo_dcl0;
  logic [SQW-1:0]       l1_srp_stq;
  logic [XLEN_BITS-1:0] l1_srp_va;
  logic [NLD-1:0]       l1_pf_xq_v, l1_pf_xq_llc;
  logic [38:0]          l1_pf_xq_va [NLD];

  logic                 tlb_fence, tlb_cancel, tlb_mxr, tlb_sum, tlb_mprv;
  logic [1:0]           tlb_priv, tlb_mpp;
  logic [XLEN_BITS-1:0] tlb_satp;
  logic                 tlb_ptw_rdy, tlb_ptw_rv;
  tlb_mmu_ptw_resp_t    tlb_ptw_resp;

  always_comb begin
    logic [2:0] sr, npr, pr;
    sr = 3'd0; npr = 3'd0; pr = 3'd0;
    for (int r = 0; r < NRP; r++) begin
      l1_rp_need_pre[r] = l1_rp_v[r] && !l1_rp_f[r].pa_v;
      l1_rp_sr[r]       = sr;
      l1_rp_pr[r]       = pr;
      l1_rp_npr[r]      = npr;
      l1_rp_sr_oh[r]    = (NRP'(1) << sr[1:0]);
      l1_rp_pr_oh[r]    = l1_rp_need_pre[r] ? (NRP'(1) << pr[1:0]) : '0;
      if (l1_rp_v[r]) begin
        sr = sr + 3'd1;
        if (l1_rp_need_pre[r]) pr  = pr  + 3'd1;
        else                   npr = npr + 3'd1;
      end
    end
  end

  // DUT L1 <-> DTLB (T3 forward req_is_pf, zero boomerang!)
  logic [LSU_AGU_COUNT-1:0] dm_rv, dm_rst, dm_rpf, dm_v, dm_mmio, dm_ovf;
  logic [XLEN_BITS-1:0]     dm_rva [LSU_AGU_COUNT];
  logic [5:0]               dm_ridx [LSU_AGU_COUNT], dm_ent [LSU_AGU_COUNT];
  logic [PA_BITS-1:0]       dm_pa [LSU_AGU_COUNT];
  logic [PA_ADJ_W-1:0]      dm_p1 [LSU_AGU_COUNT], dm_m1 [LSU_AGU_COUNT];
  logic [1:0]               dm_res [LSU_AGU_COUNT];
  logic                     dm_ptw_v, dm_ptw_con, dm_ptw_fl;
  logic [VPN_W-1:0]         dm_ptw_vpn;
  logic [PPN_W-1:0]         dm_ptw_root;
  lp_l1in_t                 d_l1 [NLD];
  logic [NLD-1:0]           d_l1_kill;
  lp_tl_t                   d_tl_l [NLD], d_tl_s [NST];
  logic [1:0]               d_l_tlb [NLD];
  logic                     d_l_hit [NLD], d_l_mmio [NLD];
  logic [PA_BITS-1:0]       d_l_pa [NLD];
  logic [PA_ADJ_W-1:0]      d_l_p1 [NLD], d_l_m1 [NLD], d_ts_p1 [NST], d_ts_m1 [NST];
  logic [NRP-1:0]           d_rp_cons;
  logic [NST-1:0]           d_s1_v, d_s1_rp, d_ts_miss;
  logic [SQW-1:0]           d_s1_stq [NST];
  logic                     d_srp_cons, d_pf_any;
  logic [2:0]               d_pf_pop;
  logic [NLD-1:0]           d_pf_av, d_pf_allc;
  logic [LINEW-1:0]         d_pf_aline [NLD];
  logic [1:0]               d_pf_avc [NLD];

  // REF L1 <-> DTLB (8add1a7 boomerang)
  logic [LSU_AGU_COUNT-1:0] rm_rv, rm_rst, rm_v, rm_mmio, rm_ovf;
  logic [XLEN_BITS-1:0]     rm_rva [LSU_AGU_COUNT];
  logic [5:0]               rm_ridx [LSU_AGU_COUNT], rm_ent [LSU_AGU_COUNT];
  logic [PA_BITS-1:0]       rm_pa [LSU_AGU_COUNT];
  logic [PA_ADJ_W-1:0]      rm_p1 [LSU_AGU_COUNT], rm_m1 [LSU_AGU_COUNT];
  logic [1:0]               rm_res [LSU_AGU_COUNT];
  logic                     rm_ptw_v, rm_ptw_con, rm_ptw_fl, rm_wnv, rm_pf_set;
  logic [VPN_W-1:0]         rm_ptw_vpn, rm_wnvpn, rm_pf_vpn;
  logic [PPN_W-1:0]         rm_ptw_root;
  lp_l1in_t                 r_l1 [NLD];
  logic [NLD-1:0]           r_l1_kill;
  lp_tl_t                   r_tl_l [NLD], r_tl_s [NST];
  logic [1:0]               r_l_tlb [NLD];
  logic                     r_l_hit [NLD], r_l_mmio [NLD];
  logic [PA_BITS-1:0]       r_l_pa [NLD];
  logic [PA_ADJ_W-1:0]      r_l_p1 [NLD], r_l_m1 [NLD], r_ts_p1 [NST], r_ts_m1 [NST];
  logic [NRP-1:0]           r_rp_cons;
  logic [NST-1:0]           r_s1_v, r_s1_rp, r_ts_miss;
  logic [SQW-1:0]           r_s1_stq [NST];
  logic                     r_srp_cons, r_pf_any;
  logic [2:0]               r_pf_pop;
  logic [NLD-1:0]           r_pf_av, r_pf_allc;
  logic [LINEW-1:0]         r_pf_aline [NLD];
  logic [1:0]               r_pf_avc [NLD];

  lp_l1 #(.USE_PRE_RP_RANK(1'b1)) u_dut_l1 (
    .ag(l1_ag), .ag_acc(l1_ag_acc), .ag_kill(l1_ag_kill), .ag_rq(l1_ag_rq), .ag_epoch(l1_ag_ep),
    .ag_ss_v(l1_ag_ss_v), .ag_ssid(l1_ag_ssid), .ag_pc8(l1_ag_pc8), .ag_mdp(l1_ag_mdp),
    .sa(l1_sa), .sa_acc(l1_sa_acc),
    .rp_v(l1_rp_v), .rp_ldq(l1_rp_ldq), .rp_pipe(l1_rp_v), .rp_kill(l1_rp_kill), .rp_f(l1_rp_f),
    .rp_need_pre(l1_rp_need_pre), .rp_s_rank_pre(l1_rp_sr), .rp_p_rank_pre(l1_rp_pr),
    .rp_np_rank_pre(l1_rp_npr), .rp_s_rank_oh_pre(l1_rp_sr_oh), .rp_p_rank_oh_pre(l1_rp_pr_oh),
    .srp_v(l1_srp_v), .srp_stq(l1_srp_stq), .srp_ok(l1_srp_ok), .srp_vaddr(l1_srp_va),
    .amo_want_dcl0(l1_amo_dcl0),
    .mmu_valid(dm_v), .mmu_paddr(dm_pa), .mmu_paddr_p1(dm_p1), .mmu_paddr_m1(dm_m1),
    .mmu_mmio(dm_mmio), .mmu_pa_ovf(dm_ovf), .mmu_result(dm_res), .mmu_entry(dm_ent),
    .mmu_req_valid(dm_rv), .mmu_req_vaddr(dm_rva), .mmu_req_idx(dm_ridx),
    .mmu_req_st(dm_rst), .mmu_req_is_pf(dm_rpf),
    .l1(d_l1), .l1_kill(d_l1_kill), .tl_l(d_tl_l), .l_tlb(d_l_tlb), .l_hit(d_l_hit),
    .l_paddr(d_l_pa), .l_paddr_p1(d_l_p1), .l_paddr_m1(d_l_m1), .l_mmio(d_l_mmio),
    .rp_cons(d_rp_cons), .s1_v(d_s1_v), .s1_replay(d_s1_rp), .s1_stq(d_s1_stq),
    .tl_s(d_tl_s), .tl_s_p1(d_ts_p1), .tl_s_m1(d_ts_m1), .tl_s_miss(d_ts_miss),
    .srp_cons(d_srp_cons), .pf_any(d_pf_any),
    .pf_xq_v(l1_pf_xq_v), .pf_xq_va(l1_pf_xq_va), .pf_xq_llc(l1_pf_xq_llc),
    .pf_xq_pop(d_pf_pop), .pf_xans_v(d_pf_av), .pf_xans_line(d_pf_aline),
    .pf_xans_llc(d_pf_allc), .pf_xans_vcolor(d_pf_avc)
  );

  tlb_mmu u_dut_dtlb (
    .clk, .rst_n,
    .req_valid(dm_rv), .req_vaddr(dm_rva), .req_entry_idx(dm_ridx),
    .req_is_store(dm_rst), .req_is_pf(dm_rpf),
    .csr_status_satp(tlb_satp), .csr_status_privilege(tlb_priv),
    .csr_status_mstatus_mxr(tlb_mxr), .csr_status_mstatus_sum(tlb_sum),
    .csr_status_mstatus_mprv(tlb_mprv), .csr_status_mstatus_mpp(tlb_mpp),
    .rob_bcast_fence(tlb_fence), .rob_bcast_flush(tlb_cancel), .dec_bcast_mispred(1'b0),
    .ptw_walk_req_ready(tlb_ptw_rdy), .ptw_walk_resp_valid(tlb_ptw_rv),
    .ptw_walk_resp_fault(tlb_ptw_resp.fault), .ptw_walk_resp_vpn(tlb_ptw_resp.vpn),
    .ptw_walk_resp_leaf_ppn(tlb_ptw_resp.ppn), .ptw_walk_resp_leaf_perm(tlb_ptw_resp.perm),
    .ptw_walk_resp_leaf_level(tlb_ptw_resp.level),
    .resp_valid(dm_v), .resp_result(dm_res), .resp_paddr(dm_pa),
    .resp_paddr_p1(dm_p1), .resp_paddr_m1(dm_m1), .resp_mmio(dm_mmio),
    .resp_pa_ovf(dm_ovf), .resp_entry_idx(dm_ent),
    .ptw_walk_req_valid(dm_ptw_v), .ptw_walk_req_vpn(dm_ptw_vpn),
    .ptw_walk_req_root_ppn(dm_ptw_root), .ptw_walk_resp_consumed(dm_ptw_con),
    .ptw_walk_flush(dm_ptw_fl)
  );

  ref_lp_l1 u_ref_l1 (
    .ag(l1_ag), .ag_acc(l1_ag_acc), .ag_kill(l1_ag_kill), .ag_rq(l1_ag_rq), .ag_epoch(l1_ag_ep),
    .ag_ss_v(l1_ag_ss_v), .ag_ssid(l1_ag_ssid), .ag_pc8(l1_ag_pc8), .ag_mdp(l1_ag_mdp),
    .sa(l1_sa), .sa_acc(l1_sa_acc),
    .rp_v(l1_rp_v), .rp_ldq(l1_rp_ldq), .rp_pipe(l1_rp_v), .rp_kill(l1_rp_kill), .rp_f(l1_rp_f),
    .srp_v(l1_srp_v), .srp_stq(l1_srp_stq), .srp_ok(l1_srp_ok), .srp_vaddr(l1_srp_va),
    .amo_want_dcl0(l1_amo_dcl0),
    .mmu_valid(rm_v), .mmu_paddr(rm_pa), .mmu_paddr_p1(rm_p1), .mmu_paddr_m1(rm_m1),
    .mmu_mmio(rm_mmio), .mmu_pa_ovf(rm_ovf), .mmu_result(rm_res), .mmu_entry(rm_ent),
    .mmu_req_valid(rm_rv), .mmu_req_vaddr(rm_rva), .mmu_req_idx(rm_ridx), .mmu_req_st(rm_rst),
    .l1(r_l1), .l1_kill(r_l1_kill), .tl_l(r_tl_l), .l_tlb(r_l_tlb), .l_hit(r_l_hit),
    .l_paddr(r_l_pa), .l_paddr_p1(r_l_p1), .l_paddr_m1(r_l_m1), .l_mmio(r_l_mmio),
    .rp_cons(r_rp_cons), .s1_v(r_s1_v), .s1_replay(r_s1_rp), .s1_stq(r_s1_stq),
    .tl_s(r_tl_s), .tl_s_p1(r_ts_p1), .tl_s_m1(r_ts_m1), .tl_s_miss(r_ts_miss),
    .srp_cons(r_srp_cons), .pf_any(r_pf_any),
    .pf_xq_v(l1_pf_xq_v), .pf_xq_va(l1_pf_xq_va), .pf_xq_llc(l1_pf_xq_llc),
    .dtlb_walk_next_v(rm_wnv), .dtlb_walk_next_vpn(rm_wnvpn),
    .pf_xq_pop(r_pf_pop), .pf_xans_v(r_pf_av), .pf_xans_line(r_pf_aline),
    .pf_xans_llc(r_pf_allc), .pf_xans_vcolor(r_pf_avc),
    .dtlb_pf_page_set(rm_pf_set), .dtlb_pf_page_vpn(rm_pf_vpn)
  );

  // Reference DTLB using legacy boomerang mode (FWD_REQ_IS_PF=0)
  logic                 ref_lane_rv [LSU_AGU_COUNT], ref_lane_rst [LSU_AGU_COUNT];
  logic                 ref_lane_v  [LSU_AGU_COUNT], ref_lane_mmio [LSU_AGU_COUNT];
  logic [XLEN_BITS-1:0] ref_lane_va [LSU_AGU_COUNT];
  logic [1:0]           ref_lane_res [LSU_AGU_COUNT];
  logic [PA_BITS-1:0]   ref_lane_pa [LSU_AGU_COUNT];
  logic [PA_ADJ_W-1:0]  ref_lane_p1 [LSU_AGU_COUNT], ref_lane_m1 [LSU_AGU_COUNT];
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 ref_pk_ok [1];
  logic [PA_BITS-1:0]   ref_pk_pa [1];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0]           ref_eff_priv;
  logic                 ref_bare;
  assign ref_eff_priv = effective_priv(ACC_LOAD, tlb_priv, tlb_mprv, tlb_mpp);
  assign ref_bare     = (ref_eff_priv == 2'd3) || !satp_on(tlb_satp);
  for (genvar i = 0; i < LSU_AGU_COUNT; i++) begin : g_ref_dtlb_port
    assign ref_lane_rv[i]  = rm_rv[i];
    assign ref_lane_rst[i] = rm_rst[i];
    assign ref_lane_va[i]  = rm_rva[i];
    assign rm_v[i]         = ref_lane_v[i];
    assign rm_res[i]       = ref_lane_res[i];
    assign rm_pa[i]        = ref_lane_pa[i];
    assign rm_p1[i]        = ref_lane_p1[i];
    assign rm_m1[i]        = ref_lane_m1[i];
    assign rm_mmio[i]      = ref_lane_mmio[i];
    assign rm_ovf[i]       = ref_bare && RV64 && ((64'(rm_rva[i]) >> PA_BITS) != 64'd0);
    assign rm_ent[i]       = rm_ridx[i];
  end

  tlb_mmu_core #(.LANES(LSU_AGU_COUNT), .FETCH(1'b0), .ENTRIES(DTLB_ENTRIES), .NPEEK(0), .FWD_REQ_IS_PF(1'b0)) u_ref_dtlb (
    .clk, .rst_n,
    .fence(tlb_fence), .cancel(tlb_cancel),
    .satp(tlb_satp), .privilege(tlb_priv), .mxr(tlb_mxr), .sum(tlb_sum), .mprv(tlb_mprv), .mpp(tlb_mpp),
    .req_valid(ref_lane_rv), .req_vaddr(ref_lane_va), .req_is_store(ref_lane_rst),
    .ptw_req_ready(tlb_ptw_rdy), .ptw_resp_valid(tlb_ptw_rv), .ptw_resp(tlb_ptw_resp),
    .pf_page_set(rm_pf_set), .pf_page_vpn(rm_pf_vpn),
    .peek_vaddr('{default: '0}), .peek_ok(ref_pk_ok), .peek_paddr(ref_pk_pa),
    .resp_valid(ref_lane_v), .resp_result(ref_lane_res), .resp_paddr(ref_lane_pa),
    .resp_paddr_p1(ref_lane_p1), .resp_paddr_m1(ref_lane_m1), .resp_mmio(ref_lane_mmio),
    .ptw_req_valid(rm_ptw_v), .ptw_req_vpn(rm_ptw_vpn), .ptw_req_root_ppn(rm_ptw_root),
    .ptw_resp_consumed(rm_ptw_con), .ptw_flush(rm_ptw_fl),
    .walk_next_v(rm_wnv), .walk_next_vpn(rm_wnvpn)
  );

  // =========================================================================
  // Verification tasks & main test loop
  // =========================================================================
  int errs;

  task automatic clear_all();
    wb_flush = 1'b0; wb_mispred = 1'b0; wb_rsv_v = 1'b0; wb_rsv_addr = '0;
    wb_wbd_v = '0; wb_wbd_hd = '0; wb_wbp_vec = '0; wb_alive = '0; wb_head_ge = '1;
    wb_fpu_due_now = '0;
    for (int p = 0; p < NLD; p++) begin wb_wbd_idx[p] = '0; wb_wbd_data[p] = '0; end
    for (int e = 0; e < LQ; e++) begin wb_ldq[e] = '0; wb_ldq_res[e] = '0; end
    for (int j = 0; j < SQ; j++) wb_sq[j] = '0;

    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) t2_fpu_next[b] = '0;
    t2_wbd_l2b = '0; t2_l2b_fp = '0; t2_l2a_pf_raw = '0; t2_rs_raw_ok = '0; t2_rs_fp = '0;
    for (int p = 0; p < NLD; p++) begin t2_l2b_bk[p] = '0; t2_rs_bk[p] = '0; end

    l1_ag_acc = '0; l1_ag_kill = '0; l1_ag_ss_v = '0; l1_sa_acc = '0;
    l1_rp_v = '0; l1_rp_kill = '0;
    l1_srp_v = 1'b0; l1_srp_ok = 1'b0; l1_amo_dcl0 = 1'b0; l1_srp_stq = '0; l1_srp_va = '0;
    l1_pf_xq_v = '0; l1_pf_xq_llc = '0;
    for (int i = 0; i < NLD; i++) begin
      l1_ag[i] = '0; l1_ag_rq[i] = '0; l1_ag_ep[i] = '0; l1_ag_ssid[i] = '0;
      l1_ag_pc8[i] = '0; l1_ag_mdp[i] = '0; l1_pf_xq_va[i] = '0;
    end
    for (int k = 0; k < NST; k++) l1_sa[k] = '0;
    for (int r = 0; r < NRP; r++) begin l1_rp_ldq[r] = '0; l1_rp_f[r] = '0; end

    tlb_fence = 1'b0; tlb_cancel = 1'b0; tlb_mxr = 1'b0; tlb_sum = 1'b0; tlb_mprv = 1'b0;
    tlb_priv = 2'd0; tlb_mpp = 2'd0;
    tlb_satp = 64'h8000_0000_0008_0000; // Sv39 enabled
    tlb_ptw_rdy = 1'b1; tlb_ptw_rv = 1'b0; tlb_ptw_resp = '0;
  endtask

  task automatic check_t1(input int cyc);
    if ((d_wb_go !== r_wb_go) || (d_wb_go_s !== r_wb_go_s) || (d_sc_go !== r_sc_go) ||
        (d_wp_acc !== r_wp_acc) || (d_wb_v !== r_wb_v) || (d_wb_rf !== r_wb_rf) ||
        (d_wb_de !== r_wb_de) || (d_wb_pfl !== r_wb_pfl) || (d_wb_pfs !== r_wb_pfs) ||
        (d_wb_mal !== r_wb_mal) || (d_wb_mas !== r_wb_mas) || (d_wb_isw !== r_wb_isw) ||
        (d_wb_ish !== r_wb_ish) || (d_sta_v !== r_sta_v) || (d_sta_rf !== r_sta_rf) ||
        (d_sta_pf !== r_sta_pf) || (d_sta_ma !== r_sta_ma) || (d_lr1_v !== r_lr1_v) ||
        (d_lr1_a !== r_lr1_a) || (d_lr1_r !== r_lr1_r) || (d_lr1_rf !== r_lr1_rf) ||
        (d_sc_clr !== r_sc_clr) || (d_lr2_v !== r_lr2_v) || (d_lr2_a !== r_lr2_a) ||
        (d_lr2_r !== r_lr2_r) || (d_lr2_rf !== r_lr2_rf) || (d_amo_f !== r_amo_f)) begin
      $display("FAIL [T1 lp_wb scalar] cyc=%0d d_wb_go=%h r_wb_go=%h d_wp_acc=%b r_wp_acc=%b",
               cyc, d_wb_go, r_wb_go, d_wp_acc, r_wp_acc);
      errs++;
    end
    for (int m = 0; m < NWBP; m++) begin
      logic            exp_wk_en;
      logic [PRFW-1:0] exp_wk_dest;
      exp_wk_en   = 1'b0;
      exp_wk_dest = '0;
      for (int e = 0; e < LQ; e++) begin
        if (r_wp_oh[m][e]) begin
          exp_wk_en   = !wb_ldq[e].pf && !wb_ldq[e].ma && (wb_ldq[e].dest_preg != '0);
          exp_wk_dest = (wb_ldq[e].pf || wb_ldq[e].ma) ? PRFW'(0) : wb_ldq[e].dest_preg;
        end
      end
      if (d_wp_oh[m] !== r_wp_oh[m]) begin
        $display("FAIL [T1 wp_oh[%0d]] cyc=%0d d=%h r=%h", m, cyc, d_wp_oh[m], r_wp_oh[m]);
        errs++;
      end
      if ((d_wp_wk_en[m] !== exp_wk_en) || (exp_wk_en && (d_wp_wk_dest[m] !== exp_wk_dest))) begin
        $display("FAIL [W10-T2 wp_wk[%0d]] cyc=%0d en=%b/%b dst=%0d/%0d",
                 m, cyc, d_wp_wk_en[m], exp_wk_en, d_wp_wk_dest[m], exp_wk_dest);
        errs++;
      end
    end
    for (int p = 0; p < NLD; p++) begin
      if ((d_wb_diag[p] !== r_wb_diag[p]) || (d_wb_res[p] !== r_wb_res[p]) ||
          (d_wb_dst[p] !== r_wb_dst[p]) || (d_wb_rob[p] !== r_wb_rob[p])) begin
        $display("FAIL [T1 wb_port[%0d]] cyc=%0d d_dst=%0d r_dst=%0d d_res=%h r_res=%h",
                 p, cyc, d_wb_dst[p], r_wb_dst[p], d_wb_res[p], r_wb_res[p]);
        errs++;
      end
    end
    for (int k = 0; k < NST; k++) begin
      if ((d_sta_va[k] !== r_sta_va[k]) || (d_sta_rob[k] !== r_sta_rob[k])) begin
        $display("FAIL [T1 sta[%0d]] cyc=%0d", k, cyc);
        errs++;
      end
    end
  endtask

  task automatic check_t2(input int cyc);
    if ((d_defer_l2b !== r_defer_l2b) || (d_l2b_ep !== r_l2b_ep) || (d_l2a !== r_l2a) ||
        (d_wbd_l2 !== r_wbd_l2) || (d_defer_rs !== r_defer_rs) || (d_rs_dir !== r_rs_dir) ||
        (d_rs_busy !== r_rs_busy) || (d_wbd_v !== r_wbd_v)) begin
      $display("FAIL [T2 fp_bused] cyc=%0d d_dl2b=%b/%b d_drs=%b/%b d_busy=%b/%b",
               cyc, d_defer_l2b, r_defer_l2b, d_defer_rs, r_defer_rs, d_rs_busy, r_rs_busy);
      errs++;
    end
  endtask

  task automatic check_t3_t4(input int cyc);
    if ((dm_rv !== rm_rv) || (d_rp_cons !== r_rp_cons) || (d_s1_v !== r_s1_v) ||
        (d_s1_rp !== r_s1_rp) || (d_ts_miss !== r_ts_miss) || (d_srp_cons !== r_srp_cons) ||
        (d_pf_any !== r_pf_any) || (d_pf_pop !== r_pf_pop) || (d_pf_av !== r_pf_av) ||
        (d_pf_allc !== r_pf_allc) || (d_l1_kill !== r_l1_kill) ||
        (dm_ptw_v !== rm_ptw_v) || (dm_ptw_vpn !== rm_ptw_vpn) || (dm_ptw_root !== rm_ptw_root) ||
        (dm_ptw_con !== rm_ptw_con) || (dm_ptw_fl !== rm_ptw_fl) ||
        (u_dut_dtlb.u_core.g_multi_walk.slot_is_pf_q !== u_ref_dtlb.g_multi_walk.slot_is_pf_q) ||
        (u_dut_dtlb.u_core.g_multi_walk.pf_page_v_q  !== u_ref_dtlb.g_multi_walk.pf_page_v_q) ||
        (u_dut_dtlb.u_core.g_multi_walk.pf_page_v_q &&
         (u_dut_dtlb.u_core.g_multi_walk.pf_page_q !== u_ref_dtlb.g_multi_walk.pf_page_q))) begin
      $display("FAIL [T3/T4] cyc=%0d dm_rv=%b/%b rp_cons=%b/%b pf_pop=%0d/%0d slot_pf=%b/%b pfv=%b/%b",
               cyc, dm_rv, rm_rv, d_rp_cons, r_rp_cons, d_pf_pop, r_pf_pop,
               u_dut_dtlb.u_core.g_multi_walk.slot_is_pf_q, u_ref_dtlb.g_multi_walk.slot_is_pf_q,
               u_dut_dtlb.u_core.g_multi_walk.pf_page_v_q, u_ref_dtlb.g_multi_walk.pf_page_v_q);
      errs++;
    end
    for (int q = 0; q < LSU_AGU_COUNT; q++) begin
      if (dm_rv[q]) begin
        if ((dm_rva[q] !== rm_rva[q]) || (dm_ridx[q] !== rm_ridx[q]) || (dm_rst[q] !== rm_rst[q])) begin
          $display("FAIL [T4 mmu_req[%0d]] cyc=%0d va=%h/%h idx=%0d/%0d st=%b/%b",
                   q, cyc, dm_rva[q], rm_rva[q], dm_ridx[q], rm_ridx[q], dm_rst[q], rm_rst[q]);
          errs++;
        end
      end
      if ((dm_v[q] !== rm_v[q]) || (dm_v[q] && (dm_res[q] !== rm_res[q]))) begin
        $display("FAIL [T3 dtlb_resp[%0d]] cyc=%0d v=%b/%b res=%0d/%0d", q, cyc, dm_v[q], rm_v[q], dm_res[q], rm_res[q]);
        errs++;
      end
    end
    for (int k = 0; k < NLD; k++) begin
      if ((d_l1[k] !== r_l1[k]) || (d_tl_l[k] !== r_tl_l[k]) || (d_l_tlb[k] !== r_l_tlb[k]) ||
          (d_l_hit[k] !== r_l_hit[k]) || (d_l_mmio[k] !== r_l_mmio[k]) ||
          (d_pf_av[k] && ((d_pf_aline[k] !== r_pf_aline[k]) || (d_pf_avc[k] !== r_pf_avc[k])))) begin
        $display("FAIL [T4 load_slot[%0d]] cyc=%0d", k, cyc);
        errs++;
      end
    end
    for (int k = 0; k < NST; k++) begin
      if ((d_s1_stq[k] !== r_s1_stq[k]) || (d_tl_s[k] !== r_tl_s[k])) begin
        $display("FAIL [T4 sta_slot[%0d]] cyc=%0d", k, cyc);
        errs++;
      end
    end
  endtask

  initial begin
    rng  = 64'hCAFE_BABE_1234_5678;
    errs = 0;
    clear_all();
    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    // ---- Directed T3 corner: demand load on lane 0 + prefetch on lane 2 hitting IDENTICAL VPN ----
    clear_all();
    l1_ag[0].occ   = 1'b1; l1_ag[0].v = 1'b1; l1_ag[0].vaddr = 64'h0000_0000_1234_5000; l1_ag[0].func3 = 3'd3;
    l1_ag_acc[0]   = 1'b1; l1_ag_rq[0] = 5'd3;
    l1_ag[1].occ   = 1'b1; l1_ag[1].v = 1'b1; l1_ag[1].vaddr = 64'h0000_0000_1234_6000; l1_ag[1].func3 = 3'd3;
    l1_ag_acc[1]   = 1'b1; l1_ag_rq[1] = 5'd4;
    // Free load port 2 receives pf_xq_va[0] with SAME VPN 27'h0012345 as lane 0!
    l1_pf_xq_v[0]  = 1'b1; l1_pf_xq_va[0] = 39'h00_1234_5040;
    #1;
    check_t3_t4(-1);
    @(posedge clk); #1;
    check_t3_t4(-2); // Verify slot_is_pf_q[0] == 1 on BOTH DUT and REF!
    // Issue walk to PTW and inject hard fault -> both must silently drop without setting fault_pending!
    clear_all(); @(posedge clk); #1; check_t3_t4(-3);
    clear_all();
    tlb_ptw_rv = 1'b1;
    tlb_ptw_resp = '{fault: 1'b1, vpn: 27'h0012345, level: 2'd0, ppn: '0, perm: 8'd0};
    #1; check_t3_t4(-4);
    @(posedge clk); #1; check_t3_t4(-5);

    // ---- Directed T1 corner: all 4 banks saturated + mixed INT/FP WBP + rem=0/1/2 ----
    clear_all();
    for (int b = 0; b < 4; b++) wb_fpu_due_now[b] = 2'(b & 1);
    wb_wbd_v = 4'b0101;
    wb_wbd_idx[0] = 5'd0; wb_wbd_idx[2] = 5'd2;
    wb_ldq[0].dest_preg = PRFW'(FP_TAG_BASE + 0); wb_wbd_hd[0] = 1'b1; wb_wbd_data[0] = 64'hAAAA;
    wb_ldq[2].dest_preg = PRFW'(FP_TAG_BASE + 0); wb_wbd_hd[2] = 1'b1; wb_wbd_data[2] = 64'hBBBB;
    wb_wbp_vec = 24'hFF_FF00;
    for (int e = 8; e < 24; e++) begin
      wb_ldq[e].dest_preg = (e % 5 == 4) ? PRFW'(e) : PRFW'(FP_TAG_BASE + (e & 3) + ((e & 12) << 1));
      wb_ldq_res[e]       = 64'h1000_0000 + 64'(e);
    end
    #1;
    check_t1(-10);
    @(posedge clk);

    // ---- Main randomized stress loop (NVEC cycles covering T1 + T2 + T3/T4 simultaneously) ----
    for (int cyc = 0; cyc < NVEC; cyc++) begin
      logic [63:0] r0, r1, r2, r3;
      r0 = next_rng(); r1 = next_rng(); r2 = next_rng(); r3 = next_rng();

      // --- T1 lp_wb stimulus (respecting legal L3 invariants & fp_wr_bank budget) ---
      wb_flush   = (r0[3:0] == 4'd0);
      wb_mispred = (r0[7:4] == 4'd0);
      wb_rsv_v   = r0[8];
      wb_rsv_addr= r1[PA_BITS-1:0];
      wb_alive   = r2;
      if (u_dut_wb.sc_req_v_q) wb_alive[u_dut_wb.sc_req_idx_q] = 1'b1;
      wb_head_ge = SQ'(64'(-1) << r0[14:9]);
      wb_wbp_vec = r3[LQ-1:0];
      for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
        logic [1:0] rv_b;
        rv_b = r0[16 + 2*b +: 2];
        wb_fpu_due_now[b] = (rv_b == 2'd3) ? 2'd2 : rv_b;
      end
      for (int e = 0; e < LQ; e++) begin
        logic [63:0] re;
        re = next_rng();
        wb_ldq[e]           = '0;
        wb_ldq[e].pf        = (re[3:0] == 4'd0);
        wb_ldq[e].ma        = (re[7:4] == 4'd0) && !wb_ldq[e].pf;
        wb_ldq[e].lrsc      = (re[11:8] == 4'd0);
        wb_ldq[e].res_raw   = re[12] && !wb_ldq[e].pf && !wb_ldq[e].ma;
        wb_ldq[e].func3     = re[15:13];
        wb_ldq[e].rwait     = re[18:16];
        wb_ldq[e].rob_idx   = re[26:19];
        wb_ldq[e].rob_flag  = re[27];
        // Bias ~65% FP dest_preg so FP bank picker is heavily stressed
        wb_ldq[e].dest_preg = (re[29:28] != 2'd0)
                              ? PRFW'(FP_TAG_BASE + {2'd0, re[35:30]})
                              : PRFW'({3'd0, re[35:30]});
        wb_ldq[e].vaddr     = {re[63:36], 36'(e)};
        wb_ldq[e].paddr     = {re[59:36], 12'(e)};
        wb_ldq_res[e]       = re ^ 64'h5555_AAAA_0000_0000;
      end
      begin
        logic [2:0] used_b [FPRF_WR_BANK_NUM];
        for (int b = 0; b < FPRF_WR_BANK_NUM; b++) used_b[b] = {1'b0, wb_fpu_due_now[b]};
        wb_wbd_v = '0;
        for (int p = 0; p < NLD; p++) begin
          logic [LQW-1:0] ix;
          logic           want_v, is_fp_p, flt_p;
          logic [1:0]     bk_p;
          ix = LQW'((int'(r1[p*5 +: 5])) % LQ);
          wb_wbd_idx[p] = ix;
          flt_p         = wb_ldq[ix].pf || wb_ldq[ix].ma;
          is_fp_p       = !flt_p && (wb_ldq[ix].dest_preg >= PRFW'(FP_TAG_BASE));
          bk_p          = wb_ldq[ix].dest_preg[1:0];
          want_v        = r1[24 + p];
          if (want_v && (!is_fp_p || (used_b[bk_p] < 3'(FPRF_WR_BANK_PORTS)))) begin
            wb_wbd_v[p]    = 1'b1;
            wb_wbd_hd[p]   = !flt_p;
            wb_wbd_data[p] = flt_p ? wb_ldq[ix].vaddr : (r2 ^ 64'(p));
            if (is_fp_p) used_b[bk_p] = used_b[bk_p] + 3'd1;
          end else begin
            wb_wbd_hd[p]   = 1'b0;
            wb_wbd_data[p] = '0;
          end
        end
      end
      // Keep sq stable while sc_req_v_q is active (same legal SC immutability rule as w8c_lsu_eq)
      if (!u_dut_wb.sc_req_v_q) begin
        for (int j = 0; j < SQ; j++) begin
          wb_sq[j].wbp      = r2[j];
          wb_sq[j].lrsc     = r3[j] && (j[2:0] == 3'd0);
          wb_sq[j].pf       = (j[3:0] == 4'd1) && r0[31];
          wb_sq[j].ma       = 1'b0;
          wb_sq[j].dest_preg= PRFW'(j + 1);
          wb_sq[j].rob_idx  = ROBW'(j);
          wb_sq[j].rob_flag = r1[j];
          wb_sq[j].vaddr    = {28'd0, 36'(j << 4)};
          wb_sq[j].paddr    = PA_BITS'(j << 4);
        end
      end

      // --- T2 lp_core FP bank admission stimulus ---
      for (int b = 0; b < FPRF_WR_BANK_NUM; b++) t2_fpu_next[b] = r3[32 + 2*b +: 2];
      t2_wbd_l2b    = r3[43:40];
      t2_l2b_fp     = r3[47:44];
      t2_l2a_pf_raw = r3[51:48];
      t2_rs_raw_ok  = r3[55:52];
      t2_rs_fp      = r3[59:56];
      for (int p = 0; p < NLD; p++) begin
        t2_l2b_bk[p] = r1[40 + 2*p +: 2];
        t2_rs_bk[p]  = r1[48 + 2*p +: 2];
      end

      // --- T3 + T4 lp_l1 + tlb_mmu_core closed-loop stimulus ---
      if (cyc < 50000) begin
        logic [2:0] small_vpn_base;
        small_vpn_base = r0[42:40];
        tlb_fence      = (r0[47:43] == 5'd0);
        tlb_cancel     = (r0[51:48] == 4'd0);
        tlb_priv       = (r0[53:52] == 2'd3) ? 2'd3 : {1'b0, r0[52]};
        tlb_satp       = r0[54] ? 64'h8000_0000_0008_0000 : 64'd0;
        tlb_mxr        = r0[55];
        tlb_sum        = r0[56];
        tlb_mprv       = r0[57];
        tlb_mpp        = r0[59:58];
        tlb_ptw_rdy    = r0[60];
        tlb_ptw_rv     = (r0[63:61] == 3'd0);
        tlb_ptw_resp   = '{
          fault: r1[63],
          vpn:   {24'd0, r1[62:60]},
          level: 2'd0,
          ppn:   {16'd0, r2[7:0]},
          perm:  {r2[15:10], 1'b1, r2[8]}
        };

        l1_amo_dcl0 = r2[16];
        l1_srp_v    = r2[17];
        l1_srp_ok   = r2[18] ? l1_srp_v : 1'b0;
        l1_srp_stq  = r2[24:19];
        l1_srp_va   = {25'd0, 24'd0, r2[27:25], 12'h008};
        l1_pf_xq_v  = r2[31:28]; // Includes non-compact patterns!
        l1_pf_xq_llc= r2[35:32];
        for (int i = 0; i < NLD; i++) begin
          l1_ag[i]          = '0;
          l1_ag[i].occ      = r2[36 + i];
          l1_ag[i].v        = l1_ag[i].occ && r2[40 + i];
          l1_ag_acc[i]      = l1_ag[i].v;
          l1_ag_kill[i]     = r2[44 + i];
          l1_ag[i].vaddr    = {25'd0, 24'd0, (small_vpn_base ^ 3'(i)), 9'd0, r3[i*3 +: 3]};
          l1_ag[i].func3    = r3[12 + i*3 +: 3];
          l1_ag_rq[i]       = LQW'((int'(r2[48 + i*3 +: 3]) + i) % LQ);
          l1_pf_xq_va[i]    = {24'd0, (small_vpn_base ^ 3'(r3[24 + i*2 +: 2])), 12'h040};
        end
        for (int k = 0; k < NST; k++) begin
          l1_sa[k]       = '0;
          l1_sa[k].occ   = r1[32 + k] && !((k > 0) && l1_ag[NLD - k].occ);
          l1_sa[k].v     = l1_sa[k].occ && r1[35 + k];
          l1_sa_acc[k]   = l1_sa[k].v;
          l1_sa[k].stq   = SQW'(r1[20 + k*4 +: 4]);
          l1_sa[k].vaddr = {25'd0, 24'd0, (small_vpn_base ^ 3'(k + 4)), 12'h010};
          l1_sa[k].func3 = 3'd3;
        end
        l1_rp_v    = r1[3:0];
        l1_rp_kill = r1[7:4];
        for (int r = 0; r < NRP; r++) begin
          l1_rp_ldq[r]      = LQW'(r + 10);
          l1_rp_f[r]        = '0;
          l1_rp_f[r].pa_v   = r1[8 + r];
          l1_rp_f[r].vaddr  = {25'd0, 24'd0, (small_vpn_base ^ 3'(r)), 12'h020};
          l1_rp_f[r].paddr  = PA_BITS'(36'h8000_0020 + (36'(r) << 12));
          l1_rp_f[r].func3  = 3'd3;
          l1_rp_f[r].epoch  = EPW'(r);
        end
      end

      #1;
      check_t1(cyc);
      check_t2(cyc);
      if (cyc < 50000) check_t3_t4(cyc);
      if (errs > 20) begin
        $display("ABORT: >20 errors at cyc=%0d", cyc);
        $fatal(1);
      end
      @(posedge clk);
    end

    if (errs == 0) begin
      $display("PASS: w9_lsu_dtlb_eq (T1 lp_wb %0d cyc + T2 fp_bused %0d cyc + T3/T4 lp_l1+dtlb 50000 cyc + directed corners)",
               NVEC, NVEC);
    end else begin
      $display("FAIL: w9_lsu_dtlb_eq (%0d errors)", errs);
      $fatal(1);
    end
    $finish;
  end

endmodule
`default_nettype wire
