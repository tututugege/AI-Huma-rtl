// Formal CEC miters for Wave 8 W8-B (bpu) combinational refactors (Yosys + slang + Bitwuzla):
//   1. cec_w8b_c2c:     REAL bpu_s2_late_eval (parallel after_win) + REAL bpu_s3_can_skip_mask
//                       vs verbatim pre-W8B s3_win-based after_win + S2 can_skip_mask
//   2. cec_w8b_c2b:     REAL bpu_spec (hardwired u_q1 sym_n=1 + hoisted use_q1)
//                       vs verbatim pre-W8B u_q1 (sym_n={3'd0, g0_h_en}, use_q1=!refetch && issue)
//   3. cec_w8b_sc_hist: REAL bpu_sc_hist (Pair-A/Pair-B push_scalar_blk + outer use_s0)
//                       vs verbatim sequential push_scalar_one + pre-W8B mux ordering
`default_nettype none

module cec_w8b_c2c
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
  import bpu_types_pkg::*;
(
  input  logic                    d_valid,
  input  logic                    refetch,
  input  logic [FTB_BLK_ID_W-1:0] blk_seq_q,
  input  blk_t                    r1_q,
  input  logic                    s2_ftb_hit,
  input  ftb_ent_t                s2_ftb_ent,
  input  logic                    s2_ah_self0,
  input  ah_pred_meta_t           s2_ah_meta,
  input  logic                    s2_out_taken,
  input  logic [XLEN_BITS-1:0]    s2_bnd,
  input  logic [4:0]              s2_nslots,
  input  logic [FTB_SLOTS-1:0]    s2_in_rng,
  input  logic [FTB_SLOTS-1:0]    s2_win,
  input  logic [XLEN_BITS-1:0]    s2_slot_next0, s2_slot_next1, s2_slot_next2, s2_slot_next3,
  input  logic [HSYM_W-1:0]       s2_slot_hb0,   s2_slot_hb1,   s2_slot_hb2,   s2_slot_hb3,
  input  logic [1:0]              s2_slot3_ras_op,
  input  logic [XLEN_BITS-1:0]    s2_slot3_ras_val,
  input  logic                    s2_slot3_rvc,
  input  logic [FTB_SLOTS-1:0]    s2_slot_is_bwd,
  input  bt_s2_pre_t              s2_bt_pre,
  input  sc_s2_pre_t              s2_sc_pre,
  input  logic [7:0]              s2_upd_th_hi,
  input  logic signed [6:0]       s2_pupd_th,
  input  logic                    s2_first_h_neg,
  input  logic                    s2_second_h_neg,
  input  lp_s2_slot_out_t         s2_lp0, s2_lp1, s2_lp2, s2_lp3,
  output logic                    trigger
);
  (* keep *) logic assume_ok;

  logic [3:0]           s2_slot_off   [FTB_SLOTS];
  logic [2:0]           s2_slot_ty    [FTB_SLOTS];
  logic [XLEN_BITS-1:0] s2_slot_next  [FTB_SLOTS];
  logic [HSYM_W-1:0]    s2_slot_hbits [FTB_SLOTS];
  lp_s2_slot_out_t      s2_lp         [FTB_SLOTS];
  ftb1_lookup_meta_t    s2_ftb1_meta;
  s3_blk_t              dut_s3;
  logic [NLANE-1:0]     dut_cskip;

  always_comb begin
    s2_slot_off[0]   = s2_ftb_ent.pay.cs[0].offset;
    s2_slot_off[1]   = s2_ftb_ent.pay.cs[1].offset;
    s2_slot_off[2]   = s2_ftb_ent.pay.cs[2].offset;
    s2_slot_off[3]   = s2_ftb_ent.pay.ts.offset;
    s2_slot_ty[0]    = BR_DIRECT;
    s2_slot_ty[1]    = BR_DIRECT;
    s2_slot_ty[2]    = BR_DIRECT;
    s2_slot_ty[3]    = s2_ftb_ent.pay.ts.br_type;
    s2_slot_next[0]  = s2_slot_next0; s2_slot_next[1] = s2_slot_next1;
    s2_slot_next[2]  = s2_slot_next2; s2_slot_next[3] = s2_slot_next3;
    s2_slot_hbits[0] = s2_slot_hb0;   s2_slot_hbits[1] = s2_slot_hb1;
    s2_slot_hbits[2] = s2_slot_hb2;   s2_slot_hbits[3] = s2_slot_hb3;
    s2_lp[0] = s2_lp0; s2_lp[1] = s2_lp1; s2_lp[2] = s2_lp2; s2_lp[3] = s2_lp3;
    s2_ftb1_meta = '{hit: s2_ftb_hit, way: 2'd0, ent: s2_ftb_hit ? s2_ftb_ent : '0};
  end

  bpu_s2_late_eval u_dut (
    .d_valid, .refetch, .blk_seq_q, .epoch_q('0), .s2_use_r0_aat(1'b0), .s2_r0_aat('0), .r1_q,
    .s2_ftb_hit, .s2_ftb_ent, .s2_ah_self0, .s2_ftb1_meta, .s2_ah_meta, .s2_out_taken,
    .s2_bnd, .s2_nslots, .s2_in_rng, .s2_win,
    .s2_slot_off, .s2_slot_ty, .s2_slot_next, .s2_slot_hbits,
    .s2_slot3_ras_op, .s2_slot3_ras_val, .s2_slot3_rvc, .s2_slot_is_bwd,
    .s2_bt_pre, .s2_sc_pre,
    .s2_upd_th_hi, .s2_pupd_th, .s2_first_h_neg, .s2_second_h_neg,
    .s2_lp, .r_s3_d(dut_s3)
  );
  assign dut_cskip = bpu_s3_can_skip_mask(dut_s3);

  // Verbatim pre-W8B/W9 reference for after_win -> final_dir / lp_upd / s3_blk_hist / can_skip_mask
  // (reusing u_dut's t=0 pre-folded SC verdict LUTs so Bitwuzla focuses on W8-B C2c & W9 s3_blk_hist!)
  logic [FTB_SLOTS-1:0] ref_final_dir;
  lp_s2_upd_t           ref_lp_upd;
  sc_blk_hist_t         ref_s3_bh;
  logic [NLANE-1:0]     ref_cskip;

  always_comb begin
    logic eff_ah_v, s2_late_ok, s3_found_r;
    logic [FTB_SLOTS-1:0] is_cond, pre_lp_dir, cand_dir, s3_tk_pre, s3_win_r;
    logic [FTB_SLOTS-1:0] off_bef [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] off_gt  [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] off_leq [FTB_SLOTS];

    eff_ah_v   = r1_q.ah_v || s2_ah_self0;
    s2_late_ok = s2_ftb_hit && s2_bt_pre.valid && s2_sc_pre.valid;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      is_cond[k]    = s2_in_rng[k] && (s2_slot_ty[k] == BR_DIRECT);
      off_bef[k]    = '0;
      off_gt[k]     = '0;
      off_leq[k]    = '0;
      off_leq[k][k] = 1'b1;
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

    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic        bt_len_ge, main_weak, bt_weak, bt_used;
      logic        sc_tp, sc_ph, sc_ap, sc_lo, sc_med, sc_hi, ad;
      logic [2:0]  sc_pc;
      logic [3:0]  bidx;
      ex_tage_slot_meta_t am;
      bt_s2_slot_pre_t    bp;

      am = s2_ah_meta.ex_tage[k];
      bp = s2_bt_pre.s[k];
      bt_len_ge = (bp.pcpn == 2'd0) ? ((am.pcpn <= 4'd3) || (am.pcpn >= 4'd6)) : 1'b1;
      main_weak = (am.pcpn >= 4'd6) || (am.prov_cnt == 3'd3) || (am.prov_cnt == 3'd4);
      bt_weak   = (bp.prov_cnt == 3'd3) || (bp.prov_cnt == 3'd4);
      bt_used   = bp.hit && (!eff_ah_v || bt_len_ge || main_weak) && !(bt_weak && (bp.prov_u == 2'd0));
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
      ad            = (sc_ap != sc_tp);
      bidx          = {sc_tp, sc_lo && ad, sc_hi, ad};
      pre_lp_dir[k] = sc_med ? u_dut.pre_dir_m1[k][bidx] : u_dut.pre_dir_m0[k][bidx];
      cand_dir[k]   = (s2_lp[k].hit && s2_lp[k].exit_ready) ? !s2_lp[k].dir : pre_lp_dir[k];
      s3_tk_pre[k]  = s2_in_rng[k] && (is_cond[k] ? cand_dir[k] : 1'b1);
    end

    for (int k = 0; k < FTB_SLOTS; k++)
      s3_win_r[k] = s3_tk_pre[k] && !(|(s3_tk_pre & off_bef[k]));

    // Original s3_win-based after_win -> ref_final_dir & ref_lp_upd
    ref_final_dir = '0;
    ref_lp_upd    = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic after_win_r;
      after_win_r = |(s3_win_r & off_gt[k]);
      if (s2_late_ok && s2_in_rng[k]) begin
        if (!is_cond[k]) begin
          ref_final_dir[k] = 1'b1;
        end else begin
          ref_final_dir[k] = after_win_r ? pre_lp_dir[k] : cand_dir[k];
          if (!after_win_r && s2_lp[k].hit) begin
            ref_lp_upd.t[k] = '{
              valid:     1'b1,
              idx:       s2_lp[k].idx,
              post_iter: (cand_dir[k] == s2_lp[k].dir) ? s2_lp[k].next_iter : {LP_ITER_W{1'b0}}
            };
          end
        end
      end
    end

    // Original s3_win + off_leq s3_blk_hist loop
    s3_found_r = |s3_win_r;
    begin
      logic [FTB_SLOTS-1:0] elig_r, pre_m_r;
      logic [1:0]           rk_r;
      for (int k = 0; k < FTB_SLOTS; k++)
        elig_r[k] = is_cond[k] && (!s3_found_r || (|(s3_win_r & off_leq[k])));
      ref_s3_bh = '0;
      pre_m_r   = '0;
      rk_r      = 2'd0;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        pre_m_r = elig_r & off_bef[k];
        rk_r    = {1'b0, pre_m_r[0]} + {1'b0, pre_m_r[1]} + {1'b0, pre_m_r[2]} + {1'b0, pre_m_r[3]};
        if (elig_r[k]) begin
          ref_s3_bh.dirs[rk_r] = s3_tk_pre[k];
          ref_s3_bh.bwd[rk_r]  = s2_slot_is_bwd[k];
        end
      end
      ref_s3_bh.n = {2'b00, elig_r[0]} + {2'b00, elig_r[1]} + {2'b00, elig_r[2]} + {2'b00, elig_r[3]};
    end

    // Original S2 s3_cskip_c loop
    ref_cskip = '0;
    if (s2_late_ok) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic [1:0] sl_ctr;
        logic       pdir, ftb_sat, ex_sat, bt_sat, sc_sat, itt_sat, skip_k;
        ex_tage_slot_meta_t am_s;
        sl_ctr  = (k < 3) ? s2_ftb_ent.pay.cs[k].ctr : s2_ftb_ent.pay.ts.ctr;
        pdir    = ref_final_dir[k];
        am_s    = s2_ah_meta.ex_tage[k];
        ftb_sat = pdir ? (sl_ctr == 2'd3) : (sl_ctr == 2'd0);
        ex_sat  = !eff_ah_v || (
                    (am_s.pred == pdir) &&
                    ((am_s.pcpn >= 4'(EX_TN)) ||
                     ((pdir ? (am_s.prov_cnt == 3'd7) : (am_s.prov_cnt == 3'd0)) &&
                      ((pdir == am_s.alt) || (am_s.prov_u == 2'd3))))
                  );
        bt_sat  = !dut_s3.bt_meta.s[k].hit ||
                  (pdir ? (dut_s3.bt_meta.s[k].prov_cnt == 3'd7) : (dut_s3.bt_meta.s[k].prov_cnt == 3'd0));
        sc_sat  = !dut_s3.sc_low_conf_mask[k] && (dut_s3.sc_pred_mask[k] == pdir);
        itt_sat = !eff_ah_v || (s2_ah_meta.itt.hit && (s2_ah_meta.itt.conf == 2'd3) &&
                                s2_ah_meta.itt.u_mask[s2_ah_meta.itt.hit_k]);
        if (!s2_in_rng[k])                   skip_k = 1'b0;
        else if (is_cond[k])                 skip_k = ftb_sat && ex_sat && bt_sat && sc_sat && !ref_lp_upd.t[k].valid;
        else if (ftb_br_ind(s2_slot_ty[k]))  skip_k = (sl_ctr == 2'd3) && itt_sat;
        else                                 skip_k = (sl_ctr == 2'd3);
        if (skip_k) ref_cskip[s2_slot_off[k]] = 1'b1;
      end
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = (dut_cskip != ref_cskip) ||
                     (dut_s3.s3_final_dir != ref_final_dir) ||
                     (dut_s3.lp_upd != ref_lp_upd) ||
                     (dut_s3.s3_blk_hist != ref_s3_bh);
endmodule

module cec_w8b_c2b
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 arch_taken_valid,
  input  logic [HSYM_W-1:0]    arch_hsym,
  input  logic [1:0]           arch_ras_op,
  input  logic [XLEN_BITS-1:0] arch_ras_val,
  input  logic [1:0]           h_mode,
  input  hist_ck_t             h_ck,
  input  logic                 h_push_en,
  input  logic [HSYM_W-1:0]    h_push_bits,
  input  logic [1:0]           r_mode,
  input  ras_ck_t              r_ck,
  input  logic [1:0]           r_op,
  input  logic [XLEN_BITS-1:0] r_val,
  input  sc_scalar_ck_t        spec_sc_ck,
  input  logic                 refetch,
  input  logic                 issue,
  input  logic [RASQ_N-1:0]    ck_write_slot_q,
  input  logic                 g0_h_en,
  input  logic [HSYM_W-1:0]    g0_h_bits,
  input  logic [1:0]           g0_r_op,
  input  logic [XLEN_BITS-1:0] g0_r_val,
  input  logic [1:0]           hr_mode,
  input  hist_ck_t             hr_ck,
  input  logic                 hr_push_n,
  input  logic [HSYM_W-1:0]    hr_push_bits,
  input  logic [1:0]           rr_mode,
  input  ras_ck_t              rr_ck,
  input  logic [1:0]           rr_op,
  input  logic [XLEN_BITS-1:0] rr_val,
  output logic                 trigger
);
  localparam logic [1:0] M_CK = 2'd2;
  (* keep *) logic assume_ok;

  ck_t                  spec_ck_o;
  logic                 spec_ras_nonempty_o;
  logic [XLEN_BITS-1:0] spec_ras_top_o;
  ex_fh_t               spec_ex_fh_o;
  sc_fh_t               spec_sc_fh_o;
  bt_fh_t               spec_bt_fh_o;

  bpu_spec u_dut (
    .clk, .rst_n,
    .arch_taken_valid, .arch_hsym, .arch_ras_op, .arch_ras_val,
    .h_mode, .h_ck, .h_push_en, .h_push_bits,
    .r_mode, .r_ck, .r_op, .r_val,
    .spec_sc_ck, .rf_post_sc_ck('0),
    .spec_ck(spec_ck_o), .spec_ras_nonempty(spec_ras_nonempty_o), .spec_ras_top(spec_ras_top_o),
    .spec_ex_fh(spec_ex_fh_o), .spec_sc_fh(spec_sc_fh_o), .spec_bt_fh(spec_bt_fh_o),
    .spec_ring_o(),
    .rf_post_ck(), .rf_post_ras_nonempty(), .rf_post_ras_top(),
    .rf_post_ex_fh(), .rf_post_sc_fh(), .rf_post_bt_fh(),
    .rf_ck_ras_ne(), .rf_ck_ras_fold(), .rf_ar_ras_ne(), .rf_ar_ras_fold(),
    .rf_ck_ex_fh0(), .rf_ar_ex_fh0(),
    .refetch, .issue, .rf_s0_go(1'b0), .ck_write_slot_q,
    .g0_h_en, .g0_h_bits, .g0_r_op, .g0_r_val, .g0_r_fold(fold3_u32(g0_r_val[32:1])),
    .rf_g0_ck_h_en(1'b0), .rf_g0_ck_h_bits('0), .rf_g0_ar_h_en(1'b0), .rf_g0_ar_h_bits('0),
    .rf_g0_r_op('0), .rf_g0_r_val('0), .rf_g0_r_fold('0),
    .rf_s0_tosr('0), .rf_s0_cnt('0), .rf_s0_rop('0), .rf_s0_rval('0),
    .hr_mode, .hr_ck, .hr_push_n, .hr_push_bits,
    .rr_mode, .rr_ck, .rr_op, .rr_val
  );

  function automatic logic [23:0] pack_sym(input logic en, input logic [HSYM_W-1:0] b);
    return en ? {21'd0, b[0], b[1], b[2]} : 24'd0;
  endfunction

  // Reference (pre-W8B): u_q1 gated by g0_h_en, ref_use_q1 = !refetch && issue
  hist_t ref_q1, ref_d;
  logic  ref_use_n1, ref_use_q1;
  bpu_hist_vec #(.MAX_SYM(1)) u_ref_q1 (
    .h(u_dut.spec_q), .sym_n({3'd0, g0_h_en}), .d(pack_sym(g0_h_en, g0_h_bits)), .h_next(ref_q1)
  );
  assign ref_use_n1 = !refetch && !issue && (h_mode == M_CK) && h_push_en;
  assign ref_use_q1 = !refetch &&  issue;
  assign ref_d      = ref_use_n1 ? u_dut.spec_n1_ck1 : (ref_use_q1 ? ref_q1 : u_dut.spec_early);

  // SVA-verified contract in bpu_spec.sv: issue==1 => !refetch && h_mode != M_CK
  // Plus reachable upper padding bits of folded history == 0 (same invariant as cec_bpu_hist_vec)
  always_comb begin
    assume_ok = !(issue && (refetch || (h_mode == M_CK)));
    for (int i = 0; i < EX_TN; i++) begin
      if (u_dut.spec_q.ex_fh[1][i][11]    != 1'b0)  assume_ok = 1'b0;
      if (u_dut.spec_q.ex_fh[2][i][11:10] != 2'b00) assume_ok = 1'b0;
    end
  end
  assign trigger = assume_ok && (u_dut.spec_d != ref_d);
endmodule

module cec_w8b_sc_hist
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    refetch,
  input  logic                    pd_restore,
  input  logic                    rep_ok,
  input  sc_scalar_ck_t           pd_sc_ck,
  input  sc_scalar_ck_t           rf_sc_ck,
  input  logic [FTB_VA_BITS-1:0]  rf_rec_base,
  input  logic [2:0]              rf_type,
  input  logic [XLEN_BITS-1:0]    rf_pc,
  input  logic                    rf_is_rvc,
  input  logic [XLEN_BITS-1:0]    refetch_address,
  input  logic                    ovr,
  input  logic                    sc_ovr,
  input  logic                    issue,
  input  logic [XLEN_BITS-1:0]    s0_base,
  input  sc_blk_hist_t            s0_blk_hist,
  input  logic                    r0_valid,
  input  logic [XLEN_BITS-1:0]    r0_base,
  input  logic [SC_BLKLHT_B-1:0]  r0_s0_blk_lht,
  input  logic                    r1_valid,
  input  logic [XLEN_BITS-1:0]    r1_base,
  input  logic [SC_BLKLHT_B-1:0]  r1_s0_blk_lht,
  input  sc_scalar_ck_t           r1_sc_ck,
  input  sc_blk_hist_t            s2_blk_hist,
  input  logic [XLEN_BITS-1:0]    s3_base,
  input  logic [SC_BLKLHT_B-1:0]  s3_s0_blk_lht,
  input  sc_scalar_ck_t           s3_sc_ck,
  input  sc_blk_hist_t            s3_blk_hist,
  input  logic                    train_valid,
  input  logic [XLEN_BITS-1:0]    train_pc,
  input  logic [2:0]              train_br_type,
  input  logic                    train_actual_dir,
  input  logic [XLEN_BITS-1:0]    train_target,
  input  logic                    t0_pop_cond,
  input  logic [FTB_VA_BITS-1:0]  t0_pop_base,
  input  logic                    t0_pop_dir,
  output logic                    trigger
);
  (* keep *) logic assume_ok;

  sc_scalar_ck_t          spec_sc_ck_o;
  logic [SC_BLKLHT_B-1:0] s0_blk_lht_o;

  bpu_sc_hist u_dut (
    .clk, .rst_n,
    .refetch, .pd_restore, .rep_ok, .pd_sc_ck, .rf_sc_ck,
    .rf_rec_base, .rf_type, .rf_pc, .rf_is_rvc, .refetch_address,
    .ovr, .sc_ovr, .issue, .rf_s0_go(1'b0), .s0_base, .s0_blk_hist,
    .rf_s0_blk_hist_ck('0), .rf_s0_blk_hist_ar('0),
    .r0_valid, .r0_base, .r0_s0_blk_lht,
    .r1_valid, .r1_base, .r1_s0_blk_lht, .r1_sc_ck, .s2_blk_hist,
    .s3_base, .s3_s0_blk_lht, .s3_sc_ck, .s3_blk_hist,
    .train_valid, .train_pc, .train_br_type, .train_actual_dir, .train_target,
    .t0_pop_cond, .t0_pop_base, .t0_pop_dir,
    .spec_sc_ck(spec_sc_ck_o), .s0_blk_lht(s0_blk_lht_o),
    .rf_post_sc_ck(), .rf_post_s0_blk_lht()
  );

  // Verbatim sequential push_scalar_one specification
  function automatic sc_scalar_ck_t ref_push_one(input sc_scalar_ck_t c, input logic tk, input logic bwd);
    sc_scalar_ck_t n;
    n.cghr    = {c.cghr[SC_CGHR_W-2:0], tk};
    n.bw_hist = {c.bw_hist[SC_BW_W-2:0], tk && bwd};
    n.imli    = c.imli;
    if (bwd) begin
      if (!tk)                 n.imli = 8'd0;
      else if (c.imli < 8'hff) n.imli = c.imli + 8'd1;
    end
    return n;
  endfunction

  function automatic sc_scalar_ck_t ref_push_blk(input sc_scalar_ck_t cur, input sc_blk_hist_t bh);
    sc_scalar_ck_t s;
    s = cur;
    for (int i = 0; i < 4; i++) begin
      if (3'(i) < bh.n) s = ref_push_one(s, bh.dirs[i], bh.bwd[i]);
    end
    return s;
  endfunction

  sc_scalar_ck_t ref_spec_sc_d;

  always_comb begin
    logic [XLEN_BITS-1:0] rf_pc_next;
    logic                 rf_is_cond, rf_tk, rf_bwd;
    sc_scalar_ck_t        rf_sc_rep, s2_sc_n, s3_sc_n, s0_sc_n, early_sc, non_s2;
    logic                 use_s0, use_s2_ovr;

    rf_pc_next = rf_pc + (rf_is_rvc ? XLEN_BITS'(2) : XLEN_BITS'(4));
    rf_is_cond = (rf_type == BR_DIRECT);
    rf_tk      = (refetch_address != rf_pc_next);
    rf_bwd     = (refetch_address < rf_pc);
    rf_sc_rep  = rf_is_cond ? ref_push_one(rf_sc_ck, rf_tk, rf_bwd) : rf_sc_ck;

    s2_sc_n = ref_push_blk(r1_sc_ck,        s2_blk_hist);
    s3_sc_n = ref_push_blk(s3_sc_ck,        s3_blk_hist);
    s0_sc_n = ref_push_blk(u_dut.spec_sc_q, s0_blk_hist);

    if (refetch)  early_sc = pd_restore ? pd_sc_ck : (rep_ok ? rf_sc_rep : u_dut.arch_sc_q);
    else if (ovr) early_sc = s3_sc_n;
    else          early_sc = u_dut.spec_sc_q;

    use_s0        = !refetch && !ovr && issue;
    use_s2_ovr    = !refetch &&  ovr && !sc_ovr;
    non_s2        = use_s0 ? s0_sc_n : early_sc;
    ref_spec_sc_d = use_s2_ovr ? s2_sc_n : non_s2;
  end

  assign assume_ok = (s0_blk_hist.n <= 3'd4) && (s2_blk_hist.n <= 3'd4) && (s3_blk_hist.n <= 3'd4);
  assign trigger   = assume_ok && (u_dut.spec_sc_d != ref_spec_sc_d);
endmodule

`default_nettype wire
