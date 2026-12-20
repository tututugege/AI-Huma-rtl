// Ref: front-end/BPU/BpuFtb.h::s2_late_eval & BPU_pipe.h::comb (S2 late-override merge -> pure-FF r_s3_q)
`default_nettype none

// Unified S2 Late-Override Evaluation:
//   - Consumes pure-FF S1->S2 pre-reduced inputs (s2_bt_pre_q, s2_sc_pre_q, bpu_loop_hw) + bpu_eval decoded slots.
//   - Priority: LoopPredHw (ovl16) > Compact SC (5b static, 16:1 pre-summed bias mux + single 10b add + parallel signed
//     range compare, 0 abs() CPA) > BackTAGE 4t (pol=2) > S2 ExBlockTage.
//   - Uses 4-bit exact slot_diff_s2 disagree (0 38-bit mux+compare on ovr_s3!) and packs pure-FF r_s3_d for S3 patch!
module bpu_s2_late_eval import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                    d_valid,
  input  logic                    refetch,
  input  logic [FTB_BLK_ID_W-1:0] blk_seq_q,
  /* verilator lint_off UNUSEDSIGNAL */
  input  blk_t                    r1_q,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                    s2_ftb_hit,
  input  ftb_ent_t                s2_ftb_ent,
  input  logic                    s2_ah_self0,
  input  ftb1_lookup_meta_t       s2_ftb1_meta,
  input  ah_pred_meta_t           s2_ah_meta,
  input  logic                    s2_out_taken,
  // Reused decoded S2 slot vectors from bpu_eval (zero duplicate BTB-X decoders!)
  input  logic [XLEN_BITS-1:0]    s2_bnd,
  input  logic [4:0]              s2_nslots,
  input  logic [FTB_SLOTS-1:0]    s2_in_rng,
  input  logic [FTB_SLOTS-1:0]    s2_win,
  input  logic [3:0]              s2_slot_off    [FTB_SLOTS],
  input  logic [2:0]              s2_slot_ty     [FTB_SLOTS],
  input  logic [XLEN_BITS-1:0]    s2_slot_next   [FTB_SLOTS],
  input  logic [HSYM_W-1:0]       s2_slot_hbits  [FTB_SLOTS],
  input  logic [1:0]              s2_slot3_ras_op,
  input  logic [XLEN_BITS-1:0]    s2_slot3_ras_val,
  input  logic                    s2_slot3_rvc,
  input  logic [FTB_SLOTS-1:0]    s2_slot_is_bwd,
  // Pre-reduced S1->S2 pure-FF inputs (BackTAGE 4t, Compact SC, LoopPredHw)
  input  bt_s2_pre_t              s2_bt_pre,
  input  sc_s2_pre_t              s2_sc_pre,
  input  logic [7:0]              s2_upd_th_hi,
  input  logic signed [6:0]       s2_pupd_th,
  input  logic                    s2_first_h_neg,
  input  logic                    s2_second_h_neg,
  input  lp_s2_slot_out_t         s2_lp [FTB_SLOTS],
  // Output to S3 pure-FF register r_s3_q (includes lp_upd for pure-FF S3 graduation apply_s3!)
  output s3_blk_t                 r_s3_d
);

  logic [FTB_SLOTS-1:0][15:0] pre_sc_pred, pre_lt_th, pre_dir_m0, pre_dir_m1;

  // Carry-save 9-bit sign-bit only (bounds proof: raw9 in [-155,+155], th_h in [2,159],
  // so raw9-th_h in [-202,+153] and raw9+th_h-1 in [-154,+208] never overflow signed 9-bit [-256,+255]).
  // Carry-save 9-bit sign-bit with explicit 3-level Kogge-Stone carry tree (6 shallow levels vs 13 ripple AD1!).
  // Bounds proof: raw9 in [-155,+155], th_h in [2,159], so raw9-th_h and raw9+th_h-1 never overflow signed 9-bit.
  function automatic logic csa_sign9(input logic [8:0] a, input logic [8:0] b, input logic [8:0] c);
    logic [8:0] fs, fc;
    logic [7:0] g0;
    logic [7:1] p0;
    logic       g1_7, g1_5, g1_3, g1_1, p1_7, p1_5, p1_3, g2_7, g2_3, p2_7, c8;
    fs   = a ^ b ^ c;
    fc   = {((a[7:0] & b[7:0]) | (b[7:0] & c[7:0]) | (a[7:0] & c[7:0])), 1'b0};
    g0   = fs[7:0] & fc[7:0];
    p0   = fs[7:1] | fc[7:1];
    g1_7 = g0[7] | (p0[7] & g0[6]);
    g1_5 = g0[5] | (p0[5] & g0[4]);
    g1_3 = g0[3] | (p0[3] & g0[2]);
    g1_1 = g0[1] | (p0[1] & g0[0]);
    p1_7 = p0[7] & p0[6];
    p1_5 = p0[5] & p0[4];
    p1_3 = p0[3] & p0[2];
    g2_7 = g1_7  | (p1_7  & g1_5);
    g2_3 = g1_3  | (p1_3  & g1_1);
    p2_7 = p1_7  & p1_5;
    c8   = g2_7  | (p2_7  & g2_3);
    return fs[8] ^ fc[8] ^ c8;
  endfunction

  // 1. t=0 Pure-FF CSA-folded SC Threshold & Pre-Folded Direction Lookup (Wave 5 W5-7):
  //    - Eliminates serial 9b CPA + 9b comparators after ps0/1_{s,c} (~150 ps off s2_p1a_q -> can_skip_mask).
  //    - Pre-folds use_sc / sc_flip into pre_dir_m0/m1[k][bi] (~120 ps off u_eval -> s3_fin/can_skip_mask).
  always_comb begin
    logic signed [9:0] th_raw, th_p, th2_p, th4_p;
    logic [8:0]        th_h, th_hm1, th2_h, th2_hm1, th4_h, th4_hm1;
    logic [15:0][8:0]  b9_v, b9_m_th, b9_p_thm1, b9_m_th2, b9_p_th2m1, b9_m_th4, b9_p_th4m1;

    th_raw = $signed({2'b00, s2_upd_th_hi}) + $signed({{3{s2_pupd_th[6]}}, s2_pupd_th});
    th_p   = (th_raw < 10'sd4) ? 10'sd4 : th_raw;
    th2_p  = $signed({1'b0, th_p[9:1]});
    th4_p  = $signed({2'b00, th_p[9:2]});

    th_h    = 9'((th_p  + 10'sd1) >>> 1);
    th2_h   = 9'((th2_p + 10'sd1) >>> 1);
    th4_h   = 9'((th4_p + 10'sd1) >>> 1);
    th_hm1  = th_h  - 9'd1;
    th2_hm1 = th2_h - 9'd1;
    th4_hm1 = th4_h - 9'd1;

    for (int bi = 0; bi < 16; bi++) begin
      logic [8:0] b9;
      b9             = {{2{s2_sc_pre.b7[bi][6]}}, s2_sc_pre.b7[bi]};
      b9_v[bi]       = b9;
      b9_m_th[bi]    = b9 - th_h;
      b9_p_thm1[bi]  = b9 + th_hm1;
      b9_m_th2[bi]   = b9 - th2_h;
      b9_p_th2m1[bi] = b9 + th2_hm1;
      b9_m_th4[bi]   = b9 - th4_h;
      b9_p_th4m1[bi] = b9 + th4_hm1;
    end

    for (int k = 0; k < FTB_SLOTS; k++) begin
      for (int bi = 0; bi < 16; bi++) begin
        logic [8:0] sv, cv;
        logic       sp, lt_th, lt_th2, lt_th4, use_m0, use_m1;
        sv     = bi[3] ? s2_sc_pre.ps1_s[k] : s2_sc_pre.ps0_s[k];
        cv     = bi[3] ? s2_sc_pre.ps1_c[k] : s2_sc_pre.ps0_c[k];
        sp     = !csa_sign9(sv, cv, b9_v[bi]);
        lt_th  = sp ? csa_sign9(sv, cv, b9_m_th[bi])  : !csa_sign9(sv, cv, b9_p_thm1[bi]);
        lt_th2 = sp ? csa_sign9(sv, cv, b9_m_th2[bi]) : !csa_sign9(sv, cv, b9_p_th2m1[bi]);
        lt_th4 = sp ? csa_sign9(sv, cv, b9_m_th4[bi]) : !csa_sign9(sv, cv, b9_p_th4m1[bi]);
        use_m0 = bi[1] ? (lt_th4 ? 1'b0 : (lt_th2 ? s2_second_h_neg : 1'b1)) : 1'b1;
        use_m1 = lt_th4 ? s2_first_h_neg : 1'b1;
        pre_sc_pred[k][bi] = sp;
        pre_lt_th[k][bi]   = lt_th;
        pre_dir_m0[k][bi]  = ((sp != bi[3]) && use_m0) ? sp : bi[3];
        pre_dir_m1[k][bi]  = ((sp != bi[3]) && use_m1) ? sp : bi[3];
      end
    end
  end

  always_comb begin
    logic              eff_ah_v, s2_late_ok, s2_found, s3_found, ovr_s3;
    logic [FTB_SLOTS-1:0] is_cond_in_rng, pre_lp_dir, cand_dir, final_dir, s3_slot_tk_pre, s3_slot_tk, s3_win;
    logic [FTB_SLOTS-1:0] sc_pm, sc_lm, slot_diff_s2;
    logic [FTB_SLOTS-1:0] pair_diff [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] off_bef   [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] off_gt    [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] off_leq   [FTB_SLOTS];
    bt_meta_t             bt_m;
    pred_t                s3_fin_c;
    logic [NLANE-1:0]     s3_pdir_c;
    logic [NLANE-1:0]     s3_cskip_c;
    sc_blk_hist_t         s3_bh_c;
    lp_s2_upd_t           lp_upd_c;

    eff_ah_v   = r1_q.ah_v || s2_ah_self0;
    s2_late_ok = s2_ftb_hit && s2_bt_pre.valid && s2_sc_pre.valid;

    // 2. Parallel 4x4 pairwise slot disagree & offset order matrices (precomputed alongside SC/Loop!)
    s2_found = |s2_win;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      off_bef[k]    = '0;
      off_gt[k]     = '0;
      off_leq[k]    = '0;
      off_leq[k][k] = 1'b1;
      for (int j = 0; j < FTB_SLOTS; j++) begin
        if (k == j) begin
          pair_diff[k][j] = 1'b0;
        end else begin
          pair_diff[k][j] = (s2_slot_next[k] != s2_slot_next[j]) ||
                            (s2_slot_hbits[k] != s2_slot_hbits[j]) ||
                            (((k == 3) || (j == 3)) && (s2_slot3_ras_op != 2'd0));
        end
      end
      slot_diff_s2[k] = !s2_found || (|(s2_win & pair_diff[k]));
    end
    for (int j = 0; j < FTB_SLOTS; j++) begin
      for (int k = j + 1; k < FTB_SLOTS; k++) begin
        logic lt_jk, eq_jk;
        lt_jk         = (s2_slot_off[j] <  s2_slot_off[k]);
        eq_jk         = (s2_slot_off[j] == s2_slot_off[k]);
        off_bef[k][j] =  lt_jk || eq_jk;
        off_bef[j][k] = !lt_jk && !eq_jk;
        off_gt[k][j]  =  lt_jk;
        off_gt[j][k]  = !lt_jk && !eq_jk;
        off_leq[j][k] =  lt_jk || eq_jk;
        off_leq[k][j] = !lt_jk;
      end
    end

    // 3. Per-slot BackTAGE pol=2 + SC 16:1 bias mux + single 10b add + parallel range compares
    is_cond_in_rng = '0;
    pre_lp_dir     = '0;
    sc_pm          = '0;
    sc_lm          = s2_late_ok ? 4'b0000 : 4'b1111;
    bt_m           = '0;
    bt_m.valid     = s2_late_ok;
    bt_m.ix        = s2_late_ok ? s2_bt_pre.ix : '0;

    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic        is_cond, bt_len_ge, main_weak, bt_weak, bt_used;
      logic        sc_tp, sc_ph, sc_ap, sc_lo, sc_med, sc_hi, ad;
      logic [2:0]  sc_pc;
      logic [3:0]  bidx;
      logic        sc_pred, lt_th;
      /* verilator lint_off UNUSEDSIGNAL */
      ex_tage_slot_meta_t am;
      /* verilator lint_on UNUSEDSIGNAL */
      bt_s2_slot_pre_t    bp;

      is_cond           = s2_in_rng[k] && (s2_slot_ty[k] == BR_DIRECT);
      is_cond_in_rng[k] = is_cond;
      am                = s2_ah_meta.ex_tage[k];
      bp                = s2_bt_pre.s[k];

      // BackTAGE pol=2 arbitration
      case (bp.pcpn)
        2'd0:    bt_len_ge = (am.pcpn <= 4'd3) || (am.pcpn >= 4'd6);
        default: bt_len_ge = 1'b1;
      endcase
      main_weak    = (am.pcpn >= 4'd6) || (am.prov_cnt == 3'd3) || (am.prov_cnt == 3'd4);
      bt_weak      = (bp.prov_cnt == 3'd3) || (bp.prov_cnt == 3'd4);
      bt_used      = bp.hit && (!eff_ah_v || bt_len_ge || main_weak) && !(bt_weak && (bp.prov_u == 2'd0));

      if (s2_late_ok && is_cond) begin
        bt_m.s[k].hit      = bp.hit;
        bt_m.s[k].pcpn     = bp.hit ? bp.pcpn     : 2'd0;
        bt_m.s[k].prov_way = bp.hit ? bp.prov_way : 1'b0;
        bt_m.s[k].prov_cnt = bp.hit ? bp.prov_cnt : 3'd4;
        bt_m.s[k].used     = bt_used;
        bt_m.s[k].useful   = bp.useful;
      end

      // Compact SC fed by BackTAGE when bt_used
      sc_tp = bt_used ? bp.prov_cnt[2] : am.pred;
      sc_ph = bt_used ? 1'b1 : (eff_ah_v && (am.pcpn < 4'd6));
      sc_pc = bt_used ? bp.prov_cnt : am.prov_cnt;
      sc_ap = bt_used ? am.pred : am.alt;

      if (sc_ph) begin
        sc_lo  = (sc_pc == 3'd3) || (sc_pc == 3'd4);
        sc_med = (sc_pc == 3'd1) || (sc_pc == 3'd6);
        sc_hi  = (sc_pc == 3'd0) || (sc_pc == 3'd7);
      end else begin
        sc_lo  = (am.base_cnt == 2'd1) || (am.base_cnt == 2'd2);
        sc_med = !sc_lo;
        sc_hi  = 1'b0;
      end
      ad   = (sc_ap != sc_tp);
      bidx = {sc_tp, sc_lo && ad, sc_hi, ad};

      // 16:1 1-bit MUX from t=0 pre-folded SC verdict tables (0 use_sc/sc_flip logic after u_eval!)
      sc_pred       = pre_sc_pred[k][bidx];
      lt_th         = pre_lt_th[k][bidx];
      pre_lp_dir[k] = sc_med ? pre_dir_m1[k][bidx] : pre_dir_m0[k][bidx];
      if (s2_late_ok && is_cond) begin
        sc_pm[k] = sc_pred;
        sc_lm[k] = lt_th;
      end
    end

    // 4. 100% Parallel 4-slot LoopPredHw override + pre-decoded off_bef/off_gt winner & after_win (0 4b cmps!)
    for (int k = 0; k < FTB_SLOTS; k++) begin
      cand_dir[k]       = (s2_lp[k].hit && s2_lp[k].exit_ready) ? !s2_lp[k].dir : pre_lp_dir[k];
      s3_slot_tk_pre[k] = s2_in_rng[k] && (is_cond_in_rng[k] ? cand_dir[k] : 1'b1);
    end

    for (int k = 0; k < FTB_SLOTS; k++)
      s3_win[k] = s3_slot_tk_pre[k] && !(|(s3_slot_tk_pre & off_bef[k]));

    s3_found = |s3_win;

    // Direct ovr_s3 off s3_win & slot_diff_s2 (any_flip is mathematically implied whenever s3_win differs from s2_win!)
    ovr_s3 = s2_late_ok && (s3_found ? (|(s3_win & slot_diff_s2)) : s2_found);

    // Gate post-winner slots back to pre_lp_dir & pack pure-FF S3 lp_upd_c (exact match to BpuFtb::s2_late_eval!)
    final_dir = '0;
    lp_upd_c  = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic after_win;
      after_win = |(s3_win & off_gt[k]);
      if (s2_late_ok && s2_in_rng[k]) begin
        if (!is_cond_in_rng[k]) begin
          final_dir[k] = 1'b1;
        end else begin
          final_dir[k] = after_win ? pre_lp_dir[k] : cand_dir[k];
          if (!after_win && s2_lp[k].hit) begin
            lp_upd_c.t[k] = '{
              valid:     1'b1,
              idx:       s2_lp[k].idx,
              post_iter: (cand_dir[k] == s2_lp[k].dir) ? s2_lp[k].next_iter : {LP_ITER_W{1'b0}}
            };
          end
        end
      end
    end

    // Re-mask s3_slot_tk for s3_pdir_c using post-winner-gated final_dir
    for (int k = 0; k < FTB_SLOTS; k++)
      s3_slot_tk[k] = s2_in_rng[k] && (is_cond_in_rng[k] ? final_dir[k] : 1'b1);

    // 6. S3 final prediction, pred_dir mask & sc_blk_hist (muxed with s2_fin when !ovr_s3)
    s3_fin_c         = '0;
    s3_fin_c.hit     = s2_ftb_hit;
    s3_fin_c.taken   = s3_found;
    s3_fin_c.next    = s2_bnd;
    s3_fin_c.ty      = BR_NONCTL;
    s3_fin_c.rvc     = s3_win[3] ? s2_slot3_rvc     : 1'b0;
    s3_fin_c.ras_op  = s3_win[3] ? s2_slot3_ras_op  : 2'd0;
    s3_fin_c.ras_val = s2_slot3_ras_val;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      if (s3_win[k]) begin
        s3_fin_c.slot    = UB_SLOT_W'(s2_slot_off[k]);
        s3_fin_c.ty      = s2_slot_ty[k];
        s3_fin_c.next    = s2_slot_next[k];
        s3_fin_c.hbits   = s2_slot_hbits[k];
        s3_fin_c.carried = (s2_slot_off[k] == 4'd0) && s2_ftb_ent.pay.carried;
      end
    end

    s3_pdir_c  = '0;
    s3_cskip_c = '0;
    if (s2_ftb_hit) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        if (btbx_slot_valid(s2_ftb_ent.pay, FTB_SLOT_W'(k)) && ({1'b0, s2_slot_off[k]} < s2_nslots))
          s3_pdir_c[s2_slot_off[k]] = s3_slot_tk[k];
      end
    end
    // Strict per-slot saturation mask (EXP-109): FTB1 hit + slot ctr saturated + ExTAGE/BackTAGE/SC/ITT saturated
    if (s2_late_ok) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic [1:0] sl_ctr;
        logic       pdir, ftb_sat, ex_sat, bt_sat, sc_sat, itt_sat, skip_k;
        /* verilator lint_off UNUSEDSIGNAL */
        ex_tage_slot_meta_t am_s;
        /* verilator lint_on UNUSEDSIGNAL */
        sl_ctr = (k < 3) ? s2_ftb_ent.pay.cs[k].ctr : s2_ftb_ent.pay.ts.ctr;
        pdir   = final_dir[k];
        am_s   = s2_ah_meta.ex_tage[k];
        ftb_sat = pdir ? (sl_ctr == 2'd3) : (sl_ctr == 2'd0);
        ex_sat  = !eff_ah_v || (
                    (am_s.pred == pdir) &&
                    ((am_s.pcpn >= 4'(EX_TN)) ||
                     ((pdir ? (am_s.prov_cnt == 3'd7) : (am_s.prov_cnt == 3'd0)) &&
                      ((pdir == am_s.alt) || (am_s.prov_u == 2'd3))))
                  );
        bt_sat  = !bt_m.s[k].hit || (pdir ? (bt_m.s[k].prov_cnt == 3'd7) : (bt_m.s[k].prov_cnt == 3'd0));
        sc_sat  = !sc_lm[k] && (sc_pm[k] == pdir);
        itt_sat = !eff_ah_v || (s2_ah_meta.itt.hit && (s2_ah_meta.itt.conf == 2'd3) &&
                                s2_ah_meta.itt.u_mask[s2_ah_meta.itt.hit_k]);
        if (!s2_in_rng[k])             skip_k = 1'b0;
        else if (is_cond_in_rng[k])    skip_k = ftb_sat && ex_sat && bt_sat && sc_sat && !s2_lp[k].hit;
        else if (ftb_br_ind(s2_slot_ty[k])) skip_k = (sl_ctr == 2'd3) && itt_sat;
        else                           skip_k = (sl_ctr == 2'd3);
        if (skip_k) s3_cskip_c[s2_slot_off[k]] = 1'b1;
      end
    end

    // Pre-decoded off_bef/off_leq sc_blk_hist (0 4b comparators after s3_win!)
    begin
      logic [FTB_SLOTS-1:0] elig, pre_m;
      logic [1:0]           rk;
      for (int k = 0; k < FTB_SLOTS; k++)
        elig[k] = is_cond_in_rng[k] && (!s3_found || (|(s3_win & off_leq[k])));
      s3_bh_c = '0;
      pre_m   = '0;
      rk      = 2'd0;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        pre_m = elig & off_bef[k];
        rk    = {1'b0, pre_m[0]} + {1'b0, pre_m[1]} + {1'b0, pre_m[2]} + {1'b0, pre_m[3]};
        if (elig[k]) begin
          s3_bh_c.dirs[rk] = s3_slot_tk_pre[k];
          s3_bh_c.bwd[rk]  = s2_slot_is_bwd[k];
        end
      end
      s3_bh_c.n = {2'b00, elig[0]} + {2'b00, elig[1]} + {2'b00, elig[2]} + {2'b00, elig[3]};
    end

    // Pack next pure-FF S3 block register r_s3_d (all consumers of s3_fin/s3_pred_dir/s3_blk_hist
    // are strictly gated by sc_patch = r_s3_q.valid && r_s3_q.s3_ovr, so no ovr_s3 mux needed here!)
    r_s3_d                  = '0;
    r_s3_d.valid            = d_valid && !refetch;
    r_s3_d.s3_ovr           = ovr_s3;
    r_s3_d.ftb_hit          = s2_ftb_hit;
    r_s3_d.s2_out_taken     = s2_out_taken;
    r_s3_d.s2_ah_self0      = s2_ah_self0;
    r_s3_d.rec_id           = blk_seq_q;
    r_s3_d.sc_pred_mask     = sc_pm;
    r_s3_d.sc_low_conf_mask = sc_lm;
    r_s3_d.can_skip_mask    = s3_cskip_c;
    r_s3_d.blk              = '{
      ah_v:         r1_q.ah_v,
      g_hit:        r1_q.g.hit,
      ah_key_base:  sv39_pack(r1_q.ah_key_base),
      prev_base:    sv39_pack(r1_q.prev_base),
      ah_key_ex_fh: r1_q.ah_key_ex_fh,
      base:         sv39_pack(r1_q.base),
      ck:           pack_ck_slim(r1_q.ck),
      s0_blk_lht:   r1_q.s0_blk_lht
    };
    r_s3_d.s3_fin           = pack_s3_pred(s3_fin_c);
    r_s3_d.s3_pred_dir      = s3_pdir_c;
    r_s3_d.s3_blk_hist      = s3_bh_c;
    r_s3_d.s2_meta          = s2_ftb1_meta;
    r_s3_d.s2_ah_meta       = s2_ah_meta;
    r_s3_d.bt_meta          = bt_m;
    r_s3_d.lp_upd           = lp_upd_c;
  end

  logic unused_ok;
  assign unused_ok = ^{s2_ftb_ent.valid, s2_ftb_ent.tag};

endmodule
`default_nettype wire
