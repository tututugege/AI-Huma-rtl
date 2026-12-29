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
  input  logic [EPOCH_W-1:0]      epoch_q,
  input  logic                    s2_use_r0_aat,
  input  aat_pred_t               s2_r0_aat,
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
  // Pre-reduced S1->S2 pure-FF inputs (BackTAGE 4t, Compact SC + S1 precomputed -th_h/-th_hi/-th4_h, LoopPredHw)
  input  bt_s2_pre_t              s2_bt_pre,
  input  sc_s2_pre_t              s2_sc_pre,
  input  logic [7:0]              s2_neg_th_h,
  input  logic [6:0]              s2_neg_th_hi,
  input  logic [5:0]              s2_neg_th4_h,
  input  logic                    s2_first_h_neg,
  input  lp_s2_slot_out_t         s2_lp [FTB_SLOTS],
  // Output to S3 pure-FF register r_s3_q (includes lp_upd for pure-FF S3 graduation apply_s3!)
  output s3_blk_t                 r_s3_d
);

  // Reachable bidx[2:0] codes: 000(0), 001(1), 010(2), 011(3), 101(5). (100/110/111 are mathematically unreachable
  // because b2=sc_lo&&ad => b0=ad=1 and sc_lo,sc_hi are mutually exclusive!)
  localparam int N_REACH_B = 10;
  localparam logic [3:0] REACH_BI [N_REACH_B] = '{
    4'd0, 4'd1, 4'd2, 4'd3, 4'd5, 4'd8, 4'd9, 4'd10, 4'd11, 4'd13
  };

  logic [FTB_SLOTS-1:0][N_REACH_B-1:0] pre_sc_pred, pre_lt_th;
  logic [FTB_SLOTS-1:0][13:0]          pre_dir_all; // [0..9]=m0 for REACH_BI[0..9], [10..13]=m1 for {0,1,8,9}

  // 9-bit sign-bit of (fs + fc) with explicit 3-level Kogge-Stone carry tree (XOR2 on late c8!)
  function automatic logic add_sign9(input logic [8:0] fs, input logic [8:0] fc);
    logic [7:0] g0;
    logic [7:1] p0;
    logic       g1_7, g1_5, g1_3, g1_1, p1_7, p1_5, p1_3, g2_7, g2_3, p2_7, c8, s8;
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
    s8   = fs[8] ^ fc[8];
    return s8 ^ c8;
  endfunction

  // True 4:2 compressor + 3-level Kogge-Stone 9-bit sign-bit of (sv + cv + b9 + k9):
  //   Inputs p_sc = sv ^ cv, cin = {MAJ(sv,cv,b9)[7:0], 1'b0}, and p_bk = b9 ^ k9 are pre-shared!
  function automatic logic csa42_sign9(
    input logic [8:0] p_sc,
    input logic [8:0] cin,
    input logic [8:0] p_bk,
    input logic [7:0] k8
  );
    logic [8:0] p4, fs, fc;
    p4 = p_sc ^ p_bk;
    fs = p4 ^ cin;
    fc = {((p4[7:0] & cin[7:0]) | (~p4[7:0] & k8)), 1'b0};
    return add_sign9(fs, fc);
  endfunction

  // Fast 2-level 4-bit popcount (avoids 4-stage serial XOR chain on s3_bh_c.n[1])
  function automatic logic [2:0] popcnt4(input logic [3:0] e);
    logic a01, o01, a23, o23;
    a01 = e[0] & e[1];
    o01 = e[0] | e[1];
    a23 = e[2] & e[3];
    o23 = e[2] | e[3];
    return {a01 & a23, ((a01 | a23) | (o01 & o23)) & ~(a01 & a23), (e[0] ^ e[1]) ^ (e[2] ^ e[3])};
  endfunction

  // 1. t=0 Pure-FF 4:2 Compressor SC Verdict Tables (S1-precomputed -th_h/-th_hi/-th4_h, 0 CPAs, 0 th muxes!):
  //    - th_hm1 === ~neg_th_h (2's complement identity: ~(-x) == x - 1, 0 adders!).
  //    - s2_neg_th_hi already folds second_h_neg at S1 FF; first_h_neg folds into sel_dir (t=0 parallel!).
  //    - Pre-computes b9 ^ k once across all 4 slots (cuts 4x fanout on b7 & k!).
  always_comb begin
    logic [8:0] neg_th_h, th_hm1, k_hi0, k_hi1, k_med0, k_med1;
    logic [N_REACH_B-1:0][8:0] b9_r, pbk_nth, pbk_thm1, pbk_dir;

    neg_th_h = {1'b1,   s2_neg_th_h};
    th_hm1   = {1'b0,  ~s2_neg_th_h};
    k_hi0    = {2'b11,  s2_neg_th_hi};
    k_hi1    = {2'b00, ~s2_neg_th_hi};
    k_med0   = {3'b111, s2_neg_th4_h};
    k_med1   = {3'b000, ~s2_neg_th4_h};

    for (int ri = 0; ri < N_REACH_B; ri++) begin
      logic [3:0] bi;
      logic [8:0] b9_v;
      bi           = REACH_BI[ri];
      b9_v         = {{2{s2_sc_pre.b7[bi][6]}}, s2_sc_pre.b7[bi]};
      b9_r[ri]     = b9_v;
      pbk_nth[ri]  = b9_v ^ neg_th_h;
      pbk_thm1[ri] = b9_v ^ th_hm1;
      if ((ri == 2) || (ri == 3))      pbk_dir[ri] = b9_v ^ k_hi0;
      else if ((ri == 7) || (ri == 8)) pbk_dir[ri] = b9_v ^ k_hi1;
      else if ((ri == 0) || (ri == 1)) pbk_dir[ri] = b9_v ^ k_med0;
      else if ((ri == 5) || (ri == 6)) pbk_dir[ri] = b9_v ^ k_med1;
      else                             pbk_dir[ri] = 9'd0;
    end

    pre_sc_pred = '0;
    pre_lt_th   = '0;
    pre_dir_all = '0;

    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic [8:0] p_sc0, p_sc1;
      p_sc0 = s2_sc_pre.ps0_s[k] ^ s2_sc_pre.ps0_c[k];
      p_sc1 = s2_sc_pre.ps1_s[k] ^ s2_sc_pre.ps1_c[k];
      for (int ri = 0; ri < N_REACH_B; ri++) begin
        logic [7:0] sv, cv;
        logic [8:0] p_sc, b9, s1, cin;
        logic       tp, sp, lt_th;
        tp   = REACH_BI[ri][3];
        sv   = tp ? s2_sc_pre.ps1_s[k][7:0] : s2_sc_pre.ps0_s[k][7:0];
        cv   = tp ? s2_sc_pre.ps1_c[k][7:0] : s2_sc_pre.ps0_c[k][7:0];
        p_sc = tp ? p_sc1                   : p_sc0;
        b9   = b9_r[ri];
        s1   = p_sc ^ b9;
        cin  = {((sv & cv) | (cv & b9[7:0]) | (sv & b9[7:0])), 1'b0};

        sp    = !add_sign9(s1, cin);
        lt_th = sp ? csa42_sign9(p_sc, cin, pbk_nth[ri], neg_th_h[7:0])
                   : !csa42_sign9(p_sc, cin, pbk_thm1[ri], th_hm1[7:0]);

        pre_sc_pred[k][ri] = sp;
        pre_lt_th[k][ri]   = lt_th;

        if ((ri == 2) || (ri == 3) || (ri == 7) || (ri == 8)) begin
          pre_dir_all[k][ri] = !csa42_sign9(p_sc, cin, pbk_dir[ri], tp ? k_hi1[7:0] : k_hi0[7:0]);
        end else begin
          pre_dir_all[k][ri] = sp;
          if ((ri == 0) || (ri == 1) || (ri == 5) || (ri == 6)) begin
            logic [3:0] m1i;
            m1i                 = (ri < 5) ? (4'd10 + 4'(ri)) : (4'd7 + 4'(ri));
            pre_dir_all[k][m1i] = !csa42_sign9(p_sc, cin, pbk_dir[ri], tp ? k_med1[7:0] : k_med0[7:0]);
          end
        end
      end
    end
  end

  always_comb begin
    logic              eff_ah_v, s2_late_ok, s2_found, s3_found, ovr_s3;
    logic [FTB_SLOTS-1:0] is_cond_in_rng, pre_lp_dir, cand_dir, final_dir, s3_slot_tk_pre, s3_slot_tk, s3_win;
    logic [FTB_SLOTS-1:0] after_win_v;
    logic [FTB_SLOTS-1:0] sc_pm, sc_lm, slot_diff_s2;
    logic [FTB_SLOTS-1:0] pair_diff [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] off_bef   [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] off_gt    [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] rk_hit    [FTB_SLOTS];
    bt_meta_t             bt_m;
    pred_t                s3_fin_c;
    logic [NLANE-1:0]     s3_pdir_c;
    sc_blk_hist_t         s3_bh_c;
    lp_s2_upd_t           lp_upd_c;

    eff_ah_v   = r1_q.ah_v || s2_ah_self0;
    s2_late_ok = s2_ftb_hit && s2_bt_pre.valid && s2_sc_pre.valid;

    // 2. Parallel 4x4 pairwise slot disagree & offset order matrices (precomputed alongside SC/Loop!)
    s2_found = |s2_win;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      off_bef[k]    = '0;
      off_gt[k]     = '0;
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
      logic        sc_tp, sc_ph, sc_ap, sc_lo, sc_med, sc_med_nz, sc_hi, ad;
      logic [2:0]  sc_pc;
      logic [4:0]  sel5;
      logic [N_REACH_B-1:0] sel10;
      logic [13:0] sel_dir, sel_tk;
      logic        sc_pred, lt_th, lp_ovr, tk_c1, tk_use_sc;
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
      ad        = (sc_ap != sc_tp);
      sc_med_nz = sc_med && !s2_first_h_neg;
      // 1-hot select over the 5 reachable (sc_lo&&ad, sc_hi, ad) codes: {5, 3, 2, 1, 0}
      // Note: when ad==0 && !sc_hi, bidx[2:0] == 3'b000 regardless of sc_lo (sc_lo&&ad == 0)!
      sel5  = {sc_lo && ad, sc_hi && ad, sc_hi && !ad, !sc_lo && !sc_hi && ad, !sc_hi && !ad};
      sel10 = {({5{sc_tp}} & sel5), ({5{!sc_tp}} & sel5)};

      // Fold sc_med_nz into single 14-way one-hot select AND fuse LoopPredHw into s3_slot_tk_pre!
      sel_dir = {
        sc_med_nz &&  sc_tp && sel5[1],
        sc_med_nz &&  sc_tp && sel5[0],
        sc_med_nz && !sc_tp && sel5[1],
        sc_med_nz && !sc_tp && sel5[0],
        sel10[9], sel10[8], sel10[7],
        !sc_med_nz && sel10[6], !sc_med_nz && sel10[5],
        sel10[4], sel10[3], sel10[2],
        !sc_med_nz && sel10[1], !sc_med_nz && sel10[0]
      };

      sc_pred       = |(sel10 & pre_sc_pred[k]);
      lt_th         = |(sel10 & pre_lt_th[k]);
      pre_lp_dir[k] = |(sel_dir & pre_dir_all[k]);

      lp_ovr            = s2_lp[k].hit && s2_lp[k].exit_ready;
      cand_dir[k]       = lp_ovr ? !s2_lp[k].dir : pre_lp_dir[k];
      tk_c1             = s2_in_rng[k] && (!is_cond || (lp_ovr && !s2_lp[k].dir));
      tk_use_sc         = is_cond && !lp_ovr;
      sel_tk            = {14{tk_use_sc}} & sel_dir;
      s3_slot_tk_pre[k] = tk_c1 || (|(sel_tk & pre_dir_all[k]));

      if (s2_late_ok && is_cond) begin
        sc_pm[k] = sc_pred;
        sc_lm[k] = lt_th;
      end
    end

    // 4. 100% Parallel 4-slot winner & after_win (0 4b cmps; s3_found === |s3_slot_tk_pre!)
    for (int k = 0; k < FTB_SLOTS; k++)
      s3_win[k] = s3_slot_tk_pre[k] && !(|(s3_slot_tk_pre & off_bef[k]));

    s3_found = |s3_slot_tk_pre;

    // Direct ovr_s3 off s3_win & slot_diff_s2 (any_flip is mathematically implied whenever s3_win differs from s2_win!)
    ovr_s3 = s2_late_ok && (s3_found ? (|(s3_win & slot_diff_s2)) : s2_found);

    // Gate post-winner slots back to pre_lp_dir & pack pure-FF S3 lp_upd_c (exact match to BpuFtb::s2_late_eval!)
    // Algebraic identity: (after_win ? pre_lp_dir : (lp_ovr ? !lp.dir : pre_lp_dir))
    //                     === ((lp_ovr && !after_win) ? !lp.dir : pre_lp_dir) (single 2:1 mux on pre_lp_dir!)
    final_dir   = '0;
    lp_upd_c    = '0;
    after_win_v = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic after_win, lp_ovr_k;
      after_win      = |(s3_slot_tk_pre & off_gt[k]);
      after_win_v[k] = after_win;
      lp_ovr_k       = s2_lp[k].hit && s2_lp[k].exit_ready;
      if (s2_late_ok && s2_in_rng[k]) begin
        if (!is_cond_in_rng[k]) begin
          final_dir[k] = 1'b1;
        end else begin
          final_dir[k] = (lp_ovr_k && !after_win) ? !s2_lp[k].dir : pre_lp_dir[k];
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

    // 6. S3 final prediction (flat 1-hot AND-OR mux, zero 4-level priority chain!), pred_dir & sc_blk_hist
    s3_fin_c         = '0;
    s3_fin_c.hit     = s2_ftb_hit;
    s3_fin_c.taken   = s3_found;
    s3_fin_c.rvc     = s3_win[3] ? s2_slot3_rvc     : 1'b0;
    s3_fin_c.ras_op  = s3_win[3] ? s2_slot3_ras_op  : 2'd0;
    s3_fin_c.ras_val = s2_slot3_ras_val;
    s3_fin_c.slot    = ({UB_SLOT_W{s3_win[0]}} & UB_SLOT_W'(s2_slot_off[0])) |
                       ({UB_SLOT_W{s3_win[1]}} & UB_SLOT_W'(s2_slot_off[1])) |
                       ({UB_SLOT_W{s3_win[2]}} & UB_SLOT_W'(s2_slot_off[2])) |
                       ({UB_SLOT_W{s3_win[3]}} & UB_SLOT_W'(s2_slot_off[3]));
    s3_fin_c.ty      = ({3{!s3_found}}  & BR_NONCTL)      |
                       ({3{s3_win[0]}}  & s2_slot_ty[0])  |
                       ({3{s3_win[1]}}  & s2_slot_ty[1])  |
                       ({3{s3_win[2]}}  & s2_slot_ty[2])  |
                       ({3{s3_win[3]}}  & s2_slot_ty[3]);
    s3_fin_c.next    = ({XLEN_BITS{!s3_found}} & s2_bnd)          |
                       ({XLEN_BITS{s3_win[0]}} & s2_slot_next[0]) |
                       ({XLEN_BITS{s3_win[1]}} & s2_slot_next[1]) |
                       ({XLEN_BITS{s3_win[2]}} & s2_slot_next[2]) |
                       ({XLEN_BITS{s3_win[3]}} & s2_slot_next[3]);
    s3_fin_c.hbits   = ({HSYM_W{s3_win[0]}} & s2_slot_hbits[0]) |
                       ({HSYM_W{s3_win[1]}} & s2_slot_hbits[1]) |
                       ({HSYM_W{s3_win[2]}} & s2_slot_hbits[2]) |
                       ({HSYM_W{s3_win[3]}} & s2_slot_hbits[3]);
    s3_fin_c.carried = s2_ftb_ent.pay.carried && (
                         (s3_win[0] && (s2_slot_off[0] == 4'd0)) ||
                         (s3_win[1] && (s2_slot_off[1] == 4'd0)) ||
                         (s3_win[2] && (s2_slot_off[2] == 4'd0)) ||
                         (s3_win[3] && (s2_slot_off[3] == 4'd0))
                       );

    // t=0 pre-decoded highest-k lane match matrix -> flat 1-level 4-way OR for s3_pdir_c (0 4-level priority mux!)
    begin
      logic [FTB_SLOTS-1:0] slot_pdir_v;
      for (int k = 0; k < FTB_SLOTS; k++)
        slot_pdir_v[k] = s2_ftb_hit && btbx_slot_valid(s2_ftb_ent.pay, FTB_SLOT_W'(k)) &&
                         ({1'b0, s2_slot_off[k]} < s2_nslots);
      for (int lane = 0; lane < NLANE; lane++) begin
        logic [FTB_SLOTS-1:0] lm, loh;
        for (int k = 0; k < FTB_SLOTS; k++)
          lm[k] = slot_pdir_v[k] && (s2_slot_off[k] == 4'(lane));
        loh[3] = lm[3];
        loh[2] = lm[2] && !lm[3];
        loh[1] = lm[1] && !lm[3] && !lm[2];
        loh[0] = lm[0] && !lm[3] && !lm[2] && !lm[1];
        s3_pdir_c[lane] = |(loh & s3_slot_tk);
      end
    end

    // Wave 9 Track 6 (#7): static t=0 conditional rank matrix + direct !after_win_v eligibility!
    // Proof:
    //   1) off_leq[k][j] === !off_gt[k][j] => elig[k] === is_cond_in_rng[k] && !after_win_v[k] (0 s3_win dep!)
    //   2) elig[k]==1 => every j with off_bef[k][j]==1 satisfies off[j]<=off[k]<=off[win] => after_win_v[j]==0
    //      => (elig & off_bef[k]) === (is_cond_in_rng & off_bef[k])!
    //   Thus rk[k] depends ONLY on static FTB slot offsets (ready at t=0.12 ns); s3_bh_c.{dirs,bwd} is a flat
    //   4-way masked OR cutting 16 gate levels (310 ps) -> 3 gate levels (~90 ps)!
    begin
      logic [FTB_SLOTS-1:0] elig;
      for (int r = 0; r < FTB_SLOTS; r++) rk_hit[r] = '0;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic [FTB_SLOTS-1:0] pre_s;
        logic [1:0]           rk_s;
        pre_s = is_cond_in_rng & off_bef[k];
        rk_s  = {1'b0, pre_s[0]} + {1'b0, pre_s[1]} + {1'b0, pre_s[2]} + {1'b0, pre_s[3]};
        for (int r = 0; r < FTB_SLOTS; r++) begin
          rk_hit[r][k] = is_cond_in_rng[k] && (rk_s == 2'(r));
        end
        elig[k] = is_cond_in_rng[k] && !after_win_v[k];
      end
      s3_bh_c = '0;
      for (int r = 0; r < FTB_SLOTS; r++) begin
        s3_bh_c.dirs[r] = |(rk_hit[r] & ~after_win_v & s3_slot_tk_pre);
        s3_bh_c.bwd[r]  = |(rk_hit[r] & ~after_win_v & s2_slot_is_bwd);
      end
      s3_bh_c.n = popcnt4(elig);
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
    r_s3_d.epoch            = epoch_q;
    r_s3_d.sc_pred_mask     = sc_pm;
    r_s3_d.sc_low_conf_mask = sc_lm;
    r_s3_d.s3_in_rng        = s2_in_rng;
    r_s3_d.s3_final_dir     = final_dir;
    r_s3_d.blk              = '{
      ah_v:         r1_q.ah_v,
      g_hit:        r1_q.g.hit,
      ah_key_base:  sv39_pack(r1_q.ah_key_base),
      prev_base:    sv39_pack(r1_q.prev_base),
      ah_key_ex_fh: r1_q.ah_key_ex_fh,
      base:         r1_q.base,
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
    r_s3_d.use_r0_aat       = s2_use_r0_aat;
    r_s3_d.r0_aat           = s2_r0_aat;
  end

  logic unused_ok;
  assign unused_ok = ^{s2_ftb_ent, s2_sc_pre.b7[4], s2_sc_pre.b7[6], s2_sc_pre.b7[7],
                       s2_sc_pre.b7[12], s2_sc_pre.b7[14], s2_sc_pre.b7[15]};

endmodule
`default_nettype wire
