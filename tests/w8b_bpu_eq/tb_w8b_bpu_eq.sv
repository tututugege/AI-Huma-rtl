// Wave 8 W8-B (bpu) Dedicated 0-Cycle Equivalence + 4/4 Fault-Injection Verification Suite:
//   1. C2a (bpu.sv): full 256x10b split-cycle shadow FF (rf_head_arr_q + 16x10b rf_head_b_q + rf_head_sel)
//      vs ttg_sram_1rw u_rf_rec (read priority, wraparound, idle hold, reset sweep) + live full-bpu SVA stress
//   2. C2c (bpu_s2_late_eval + bpu_s3_can_skip_mask): bit-exact equivalence vs verbatim pre-W8B S2 algorithm
//      (covering parallel after_win identity AND all 16 bits of can_skip_mask incl. duplicate offsets & ITT/Loop)
//   3. C2b (bpu_spec): u_q1 hardwired sym_n=1 + hoisted use_q1 vs independent pre-W8B behavioral golden model
//   4. #100 (bpu_sc_hist): Pair-A/Pair-B push_scalar_blk + outer use_s0 vs verbatim sequential golden model
// Supports FAULT_INJ = 1..4 (1-bit fault per cut, all verified CAUGHT rc=1).
`default_nettype none

module tb_w8b_bpu_eq
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;
  import bpu_types_pkg::*;
  import ttg_sram_pkg::*;
#(
  parameter int NCYC      = 50000,
  parameter int FAULT_INJ = 0
) ();

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;
  sram_cfg_t sram_cfg = DEFAULT_SRAM_CFG;

  longint unsigned rng = 64'h243f_6a88_85a3_08d3;
  function automatic longint unsigned rnd();
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
  endfunction

  task automatic tick();
    #1 clk = 1'b1;
    #1 clk = 1'b0;
  endtask

  // =========================================================================
  // 1. C2a: Split-cycle 256x10b shadow FF vs ttg_sram_1rw u_rf_rec + live bpu
  // =========================================================================
  localparam int RF_BITS = $bits(bpu_rf_rec_t);
  logic                    c2a_next_rf_v, c2a_d_valid, c2a_rf_v;
  logic [FTB_RF_REC_W-1:0] c2a_next_rf_blk, c2a_rf_blk, c2a_blk_seq;
  logic [HR_PTR_W-1:0]     c2a_wr_head;
  bpu_rf_rec_t             c2a_rf_wd, c2a_rf_rc;
  logic [RF_BITS-1:0]      c2a_rf_raw;

  always_comb begin
    c2a_rf_wd         = '0;
    c2a_rf_wd.valid   = 1'b1;
    c2a_rf_wd.id      = FTB_BLK_ID_W'(c2a_blk_seq);
    c2a_rf_wd.ck.head = c2a_wr_head;
    c2a_rf_rc         = bpu_rf_rec_t'(c2a_rf_raw);
  end

  ttg_sram_1rw #(
    .DEPTH(FTB_RF_REC_N), .WIDTH(RF_BITS), .MASK_W(1), .TAG("W8B_RF_REC")
  ) u_c2a_sram (
    .clk, .rst_n, .rst_sw_addr,
    .en   (c2a_next_rf_v || c2a_d_valid),
    .we   (c2a_d_valid && !c2a_next_rf_v),
    .addr (c2a_next_rf_v ? c2a_next_rf_blk : c2a_blk_seq),
    .wdata(RF_BITS'(c2a_rf_wd)),
    .wmask(1'b1),
    .rdata(c2a_rf_raw),
    .sram_cfg(sram_cfg)
  );

  // Exact shadow logic from bpu.sv
  logic [FTB_RF_REC_N-1:0][HR_PTR_W-1:0] sh_arr_q;
  logic [15:0][HR_PTR_W-1:0]             sh_b_q;
  logic [HR_PTR_W-1:0]                   sh_head_sel;
  always_ff @(posedge clk) begin
    if (!rst_n)                             sh_arr_q <= '0;
    else if (c2a_d_valid && !c2a_next_rf_v) sh_arr_q[c2a_blk_seq] <= c2a_wr_head;
  end
  always_ff @(posedge clk) begin
    if (!rst_n)          sh_b_q <= '0;
    else if (c2a_next_rf_v) begin
      for (int b = 0; b < 16; b++)
        sh_b_q[b] <= sh_arr_q[{c2a_next_rf_blk[FTB_RF_REC_W-1:4], 4'(b)}];
    end
  end
  assign sh_head_sel = sh_b_q[c2a_rf_blk[3:0]];

  // Also instantiate full bpu to exercise live internal SVAs (C2a shadow SVA + C2b spec SVA + C2c S3 mask)
  logic                    b_refetch, b_refetch_pd, b_ic_rdy;
  logic [XLEN_BITS-1:0]    b_refetch_addr;
  logic                    b_rf_v, b_next_rf_v, b_rf_rvc;
  logic [FTB_BLK_ID_W-1:0] b_rf_blk, b_next_rf_blk;
  logic [2:0]              b_rf_type;
  logic [XLEN_BITS-1:0]    b_rf_pc;
  logic                    b_ic_v, b_ovr_v, b_s2_wr, b_sc_p, b_s3_v;
  logic [1:0]              b_sq_n, b_hld_n;
  logic [NLANE-1:0]        b_s3_cskip, b_pdir;
  logic [XLEN_BITS-1:0]    b_faddr, b_s2_pc, b_nxt_pc;
  logic [FTB_BLK_ID_W-1:0] b_out_id;

  bpu u_bpu_live (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .refetch(b_refetch), .refetch_address(b_refetch_addr), .refetch_pd(b_refetch_pd),
    .icache_read_ready(b_ic_rdy),
    .rf_valid(b_rf_v), .rf_blk(b_rf_blk), .next_rf_valid(b_next_rf_v), .next_rf_blk(b_next_rf_blk),
    .rf_type(b_rf_type), .rf_pc(b_rf_pc), .rf_is_rvc(b_rf_rvc),
    .pd_valid(1'b0), .pd_flush(1'b0), .pd_hn(1'b0), .pd_hbits('0),
    .pd_ras_op('0), .pd_ras_val('0), .pd_nb_valid(1'b0), .pd_nb_pc('0),
    .train_valid(1'b0), .train_pc('0), .train_actual_dir(1'b0), .train_is_rvc(1'b0),
    .train_br_type('0), .train_target('0), .train_pred_dir(1'b0), .train_blk_id('0),
    .arch_taken_valid(1'b0), .arch_hsym('0), .arch_ras_op('0), .arch_ras_val('0),
    .icache_read_valid(b_ic_v), .fetch_address(b_faddr),
    .override_valid(b_ovr_v), .override_squash_n(b_sq_n), .hold_n(b_hld_n),
    .s2_wr_req(b_s2_wr), .sc_patch_en(b_sc_p), .s3_valid(b_s3_v), .s3_can_skip_mask(b_s3_cskip),
    .s2_base_pc(b_s2_pc), .predict_next_fetch_address(b_nxt_pc),
    .out_pred_dir(b_pdir), .out_blk_id(b_out_id)
  );

  // =========================================================================
  // 2. C2c: bpu_s2_late_eval + bpu_s3_can_skip_mask vs verbatim pre-W8B model
  // =========================================================================
  logic                    le_d_v, le_ref, le_hit, le_self0, le_s2_tk, le_s3_rvc;
  logic [FTB_BLK_ID_W-1:0] le_seq;
  blk_t                    le_r1;
  ftb_ent_t                le_ent;
  ftb1_lookup_meta_t       le_fmeta;
  ah_pred_meta_t           le_ameta;
  logic [XLEN_BITS-1:0]    le_bnd, le_s3_rval;
  logic [4:0]              le_nslots;
  logic [FTB_SLOTS-1:0]    le_in_rng, le_s2_win, le_is_bwd;
  logic [3:0]              le_off [FTB_SLOTS];
  logic [2:0]              le_ty  [FTB_SLOTS];
  logic [XLEN_BITS-1:0]    le_nxt [FTB_SLOTS];
  logic [HSYM_W-1:0]       le_hb  [FTB_SLOTS];
  logic [1:0]              le_s3_rop;
  bt_s2_pre_t              le_bt;
  sc_s2_pre_t              le_sc;
  logic [7:0]              le_th_hi;
  logic signed [6:0]       le_pth;
  logic                    le_fh_neg, le_sh_neg;
  lp_s2_slot_out_t         le_lp [FTB_SLOTS];
  s3_blk_t                 le_out;

  bpu_s2_late_eval u_c2c_dut (
    .d_valid(le_d_v), .refetch(le_ref), .blk_seq_q(le_seq), .epoch_q('0),
    .s2_use_r0_aat(1'b0), .s2_r0_aat('0), .r1_q(le_r1),
    .s2_ftb_hit(le_hit), .s2_ftb_ent(le_ent), .s2_ah_self0(le_self0),
    .s2_ftb1_meta(le_fmeta), .s2_ah_meta(le_ameta), .s2_out_taken(le_s2_tk),
    .s2_bnd(le_bnd), .s2_nslots(le_nslots), .s2_in_rng(le_in_rng), .s2_win(le_s2_win),
    .s2_slot_off(le_off), .s2_slot_ty(le_ty), .s2_slot_next(le_nxt), .s2_slot_hbits(le_hb),
    .s2_slot3_ras_op(le_s3_rop), .s2_slot3_ras_val(le_s3_rval), .s2_slot3_rvc(le_s3_rvc),
    .s2_slot_is_bwd(le_is_bwd),
    .s2_bt_pre(le_bt), .s2_sc_pre(le_sc),
    .s2_upd_th_hi(le_th_hi), .s2_pupd_th(le_pth),
    .s2_first_h_neg(le_fh_neg), .s2_second_h_neg(le_sh_neg),
    .s2_lp(le_lp), .r_s3_d(le_out)
  );

  // Verbatim pre-Wave-8 golden model for C2c (uses original s3_win-based after_win & S2 can_skip_mask)
  typedef struct packed {
    logic [NLANE-1:0] can_skip;
    logic [NLANE-1:0] pred_dir;
    lp_s2_upd_t       lp_upd;
    logic [FTB_SLOTS-1:0] final_dir;
  } c2c_gold_t;

  function automatic c2c_gold_t ref_c2c_eval();
    c2c_gold_t res;
    logic              eff_ah_v, s2_late_ok;
    logic [FTB_SLOTS-1:0] is_cond, pre_lp_dir, cand_dir, s3_tk_pre, s3_win, s3_tk;
    logic [FTB_SLOTS-1:0] sc_pm, sc_lm;
    bt_meta_t          bt_m;
    logic signed [9:0] th_raw, th_p, th2_p, th4_p;
    logic signed [8:0] th_h, th2_h, th4_h;

    res        = '0;
    eff_ah_v   = le_r1.ah_v || le_self0;
    s2_late_ok = le_hit && le_bt.valid && le_sc.valid;
    th_raw     = $signed({2'b00, le_th_hi}) + $signed({{3{le_pth[6]}}, le_pth});
    th_p       = (th_raw < 10'sd4) ? 10'sd4 : th_raw;
    th2_p      = $signed({1'b0, th_p[9:1]});
    th4_p      = $signed({2'b00, th_p[9:2]});
    th_h       = 9'((th_p  + 10'sd1) >>> 1);
    th2_h      = 9'((th2_p + 10'sd1) >>> 1);
    th4_h      = 9'((th4_p + 10'sd1) >>> 1);

    is_cond    = '0;
    pre_lp_dir = '0;
    sc_pm      = '0;
    sc_lm      = s2_late_ok ? 4'b0000 : 4'b1111;
    bt_m       = '0;
    bt_m.valid = s2_late_ok;

    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic bt_len_ge, main_weak, bt_weak, bt_used;
      logic sc_tp, sc_ph, sc_ap, sc_lo, sc_med, sc_hi, ad, sp, lt_th, lt_th2, lt_th4, use_sc;
      logic [2:0] sc_pc;
      logic [3:0] bidx;
      logic signed [8:0] raw9;
      ex_tage_slot_meta_t am;
      bt_s2_slot_pre_t    bp;

      is_cond[k] = le_in_rng[k] && (le_ty[k] == BR_DIRECT);
      am = le_ameta.ex_tage[k];
      bp = le_bt.s[k];
      bt_len_ge = (bp.pcpn == 2'd0) ? ((am.pcpn <= 4'd3) || (am.pcpn >= 4'd6)) : 1'b1;
      main_weak = (am.pcpn >= 4'd6) || (am.prov_cnt == 3'd3) || (am.prov_cnt == 3'd4);
      bt_weak   = (bp.prov_cnt == 3'd3) || (bp.prov_cnt == 3'd4);
      bt_used   = bp.hit && (!eff_ah_v || bt_len_ge || main_weak) && !(bt_weak && (bp.prov_u == 2'd0));
      if (s2_late_ok && is_cond[k]) begin
        bt_m.s[k].hit      = bp.hit;
        bt_m.s[k].prov_cnt = bp.hit ? bp.prov_cnt : 3'd4;
      end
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
      raw9 = $signed((sc_tp ? (le_sc.ps1_s[k] + le_sc.ps1_c[k]) : (le_sc.ps0_s[k] + le_sc.ps0_c[k]))
                     + {{2{le_sc.b7[bidx][6]}}, le_sc.b7[bidx]});
      sp     = !raw9[8];
      lt_th  = sp ? (raw9 < th_h)  : (raw9 > -th_h);
      lt_th2 = sp ? (raw9 < th2_h) : (raw9 > -th2_h);
      lt_th4 = sp ? (raw9 < th4_h) : (raw9 > -th4_h);
      if (sc_med)     use_sc = lt_th4 ? le_fh_neg : 1'b1;
      else if (sc_hi) use_sc = lt_th4 ? 1'b0 : (lt_th2 ? le_sh_neg : 1'b1);
      else            use_sc = 1'b1;
      pre_lp_dir[k] = ((sp != sc_tp) && use_sc) ? sp : sc_tp;
      if (s2_late_ok && is_cond[k]) begin
        sc_pm[k] = sp;
        sc_lm[k] = lt_th;
      end
    end

    // Original s3_win + original s3_win-based after_win
    for (int k = 0; k < FTB_SLOTS; k++) begin
      cand_dir[k]  = (le_lp[k].hit && le_lp[k].exit_ready) ? !le_lp[k].dir : pre_lp_dir[k];
      s3_tk_pre[k] = le_in_rng[k] && (is_cond[k] ? cand_dir[k] : 1'b1);
    end
    for (int k = 0; k < FTB_SLOTS; k++) begin
      s3_win[k] = s3_tk_pre[k];
      for (int j = 0; j < FTB_SLOTS; j++) begin
        if (j < k)      s3_win[k] &= (!s3_tk_pre[j] || (le_off[k] <  le_off[j]));
        else if (j > k) s3_win[k] &= (!s3_tk_pre[j] || (le_off[k] <= le_off[j]));
      end
    end
    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic after_win;
      after_win = 1'b0;
      for (int j = 0; j < FTB_SLOTS; j++)
        if (s3_win[j] && (le_off[j] < le_off[k])) after_win = 1'b1;
      if (s2_late_ok && le_in_rng[k]) begin
        if (!is_cond[k]) begin
          res.final_dir[k] = 1'b1;
        end else begin
          res.final_dir[k] = after_win ? pre_lp_dir[k] : cand_dir[k];
          if (!after_win && le_lp[k].hit) begin
            res.lp_upd.t[k] = '{
              valid: 1'b1, idx: le_lp[k].idx,
              post_iter: (cand_dir[k] == le_lp[k].dir) ? le_lp[k].next_iter : {LP_ITER_W{1'b0}}
            };
          end
        end
      end
    end
    for (int k = 0; k < FTB_SLOTS; k++)
      s3_tk[k] = le_in_rng[k] && (is_cond[k] ? res.final_dir[k] : 1'b1);
    if (le_hit) begin
      for (int k = 0; k < FTB_SLOTS; k++)
        if (btbx_slot_valid(le_ent.pay, FTB_SLOT_W'(k)) && ({1'b0, le_off[k]} < le_nslots))
          res.pred_dir[le_off[k]] = s3_tk[k];
    end
    // Verbatim original S2 can_skip_mask loop
    if (s2_late_ok) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic [1:0] sl_ctr;
        logic       pdir, ftb_sat, ex_sat, bt_sat, sc_sat, itt_sat, skip_k;
        ex_tage_slot_meta_t am_s;
        sl_ctr  = (k < 3) ? le_ent.pay.cs[k].ctr : le_ent.pay.ts.ctr;
        pdir    = res.final_dir[k];
        am_s    = le_ameta.ex_tage[k];
        ftb_sat = pdir ? (sl_ctr == 2'd3) : (sl_ctr == 2'd0);
        ex_sat  = !eff_ah_v || (
                    (am_s.pred == pdir) &&
                    ((am_s.pcpn >= 4'(EX_TN)) ||
                     ((pdir ? (am_s.prov_cnt == 3'd7) : (am_s.prov_cnt == 3'd0)) &&
                      ((pdir == am_s.alt) || (am_s.prov_u == 2'd3))))
                  );
        bt_sat  = !bt_m.s[k].hit || (pdir ? (bt_m.s[k].prov_cnt == 3'd7) : (bt_m.s[k].prov_cnt == 3'd0));
        sc_sat  = !sc_lm[k] && (sc_pm[k] == pdir);
        itt_sat = !eff_ah_v || (le_ameta.itt.hit && (le_ameta.itt.conf == 2'd3) &&
                                le_ameta.itt.u_mask[le_ameta.itt.hit_k]);
        if (!le_in_rng[k])             skip_k = 1'b0;
        else if (is_cond[k])           skip_k = ftb_sat && ex_sat && bt_sat && sc_sat && !res.lp_upd.t[k].valid;
        else if (ftb_br_ind(le_ty[k])) skip_k = (sl_ctr == 2'd3) && itt_sat;
        else                           skip_k = (sl_ctr == 2'd3);
        if (skip_k) res.can_skip[le_off[k]] = 1'b1;
      end
    end
    return res;
  endfunction

  // =========================================================================
  // 3. C2b: bpu_spec (u_q1 sym_n=1 + hoisted use_q1) vs pre-W8B behavioral ref
  // =========================================================================
  logic                sp_arch_tv, sp_h_pen, sp_ref, sp_iss, sp_g0_en, sp_hr_pn;
  logic [HSYM_W-1:0]   sp_arch_hsym, sp_h_pbits, sp_g0_bits, sp_hr_pbits;
  logic [1:0]          sp_arch_rop, sp_h_mode, sp_r_mode, sp_r_op, sp_g0_rop, sp_hr_mode, sp_rr_mode, sp_rr_op;
  logic [XLEN_BITS-1:0] sp_arch_rval, sp_r_val, sp_g0_rval, sp_rr_val;
  hist_ck_t            sp_h_ck, sp_hr_ck;
  ras_ck_t             sp_r_ck, sp_rr_ck;
  logic [RASQ_N-1:0]   sp_ck_wslot;
  sc_scalar_ck_t       sp_sc_ck_in;
  ck_t                 sp_spec_ck;
  logic                sp_ras_ne;
  logic [XLEN_BITS-1:0] sp_ras_top;
  ex_fh_t              sp_ex_fh;
  sc_fh_t              sp_sc_fh;
  bt_fh_t              sp_bt_fh;

  bpu_spec u_c2b_dut (
    .clk, .rst_n,
    .arch_taken_valid(sp_arch_tv), .arch_hsym(sp_arch_hsym),
    .arch_ras_op(sp_arch_rop), .arch_ras_val(sp_arch_rval),
    .h_mode(sp_h_mode), .h_ck(sp_h_ck), .h_push_en(sp_h_pen), .h_push_bits(sp_h_pbits),
    .r_mode(sp_r_mode), .r_ck(sp_r_ck), .r_op(sp_r_op), .r_val(sp_r_val),
    .spec_sc_ck(sp_sc_ck_in), .rf_post_sc_ck('0), .spec_ck(sp_spec_ck),
    .spec_ras_nonempty(sp_ras_ne), .spec_ras_top(sp_ras_top),
    .spec_ex_fh(sp_ex_fh), .spec_sc_fh(sp_sc_fh), .spec_bt_fh(sp_bt_fh),
    .spec_ring_o(),
    .rf_post_ck(), .rf_post_ras_nonempty(), .rf_post_ras_top(),
    .rf_post_ex_fh(), .rf_post_sc_fh(), .rf_post_bt_fh(),
    .rf_ck_ras_ne(), .rf_ck_ras_fold(), .rf_ar_ras_ne(), .rf_ar_ras_fold(),
    .rf_ck_ex_fh0(), .rf_ar_ex_fh0(),
    .refetch(sp_ref), .issue(sp_iss), .rf_s0_go(1'b0), .ck_write_slot_q(sp_ck_wslot),
    .g0_h_en(sp_g0_en), .g0_h_bits(sp_g0_bits), .g0_r_op(sp_g0_rop), .g0_r_val(sp_g0_rval),
    .g0_r_fold(fold3_u32(sp_g0_rval[32:1])),
    .rf_g0_ck_h_en(1'b0), .rf_g0_ck_h_bits('0), .rf_g0_ar_h_en(1'b0), .rf_g0_ar_h_bits('0),
    .rf_g0_r_op('0), .rf_g0_r_val('0), .rf_g0_r_fold('0),
    .rf_s0_tosr('0), .rf_s0_cnt('0), .rf_s0_rop('0), .rf_s0_rval('0),
    .hr_mode(sp_hr_mode), .hr_ck(sp_hr_ck), .hr_push_n(sp_hr_pn), .hr_push_bits(sp_hr_pbits),
    .rr_mode(sp_rr_mode), .rr_ck(sp_rr_ck), .rr_op(sp_rr_op), .rr_val(sp_rr_val)
  );

  // Independent golden history model for bpu_spec (bit-by-bit HistRing::push, pre-W8B u_q1 semantics)
  hist_t ref_sp_q, ref_arch_h;
  hist_ck_t ref_ck_pool [8];

  function automatic hist_t gold_push_bit(input hist_t h, input logic dir);
    hist_t n;
    n = h;
    for (int i = 0; i < EX_TN; i++) begin
      logic ob;
      ob = h.ring[h.head - HR_PTR_W'(ex_ghr_len(i))];
      for (int k = 0; k < EX_FH_K; k++) begin
        int unsigned fl;
        logic [EX_FH_W-1:0] v, msk;
        fl  = ex_fh_len(k);
        msk = EX_FH_W'((32'd1 << fl) - 32'd1);
        v   = h.ex_fh[k][i];
        v   = (((v << 1) & msk) | EX_FH_W'(dir ^ v[fl - 1])) ^ (EX_FH_W'(ob) << (ex_ghr_len(i) % fl));
        n.ex_fh[k][i] = v;
      end
    end
    begin
      logic ob0, ob1, ob2;
      logic [8:0] v0;
      ob0 = h.ring[h.head - HR_PTR_W'(4)];
      ob1 = h.ring[h.head - HR_PTR_W'(10)];
      ob2 = h.ring[h.head - HR_PTR_W'(40)];
      v0  = {5'd0, h.sc_fh.f0};
      v0  = {v0[7:0], dir ^ v0[8]} ^ (9'(ob0) << (4 % 9));
      n.sc_fh.f0 = v0[3:0];
      n.sc_fh.f1 = {h.sc_fh.f1[7:0], dir ^ h.sc_fh.f1[8]} ^ (9'(ob1) << (10 % 9));
      n.sc_fh.f2 = {h.sc_fh.f2[7:0], dir ^ h.sc_fh.f2[8]} ^ (9'(ob2) << (40 % 9));
    end
    for (int i = 0; i < BT_TN; i++) begin
      logic ob;
      int unsigned gl;
      gl = bt_ghr_len(i);
      ob = h.ring[h.head - HR_PTR_W'(gl)];
      n.bt_fh.f0[i] = {h.bt_fh.f0[i][7:0],  dir ^ h.bt_fh.f0[i][8]}  ^ (9'(ob)  << (gl % 9));
      n.bt_fh.f1[i] = {h.bt_fh.f1[i][10:0], dir ^ h.bt_fh.f1[i][11]} ^ (12'(ob) << (gl % 12));
      n.bt_fh.f2[i] = {h.bt_fh.f2[i][9:0],  dir ^ h.bt_fh.f2[i][10]} ^ (11'(ob) << (gl % 11));
    end
    n.ring[h.head] = dir;
    n.head         = h.head + HR_PTR_W'(1);
    return n;
  endfunction

  function automatic hist_t gold_push_sym(input hist_t h, input logic en, input logic [HSYM_W-1:0] sym);
    hist_t n;
    n = h;
    if (en) begin
      n = gold_push_bit(n, sym[0]);
      n = gold_push_bit(n, sym[1]);
      n = gold_push_bit(n, sym[2]);
    end
    return n;
  endfunction

  // =========================================================================
  // 4. #100: bpu_sc_hist vs verbatim sequential golden model
  // =========================================================================
  logic                   sh_ref, sh_pd_r, sh_rep_ok, sh_ovr, sh_sc_ovr, sh_iss;
  sc_scalar_ck_t          sh_pd_ck, sh_rf_ck, sh_r1_ck, sh_s3_ck, sh_spec_ck_o;
  logic [FTB_VA_BITS-1:0] sh_rf_base, sh_t0_base;
  logic [2:0]             sh_rf_ty, sh_tr_ty;
  logic [XLEN_BITS-1:0]   sh_rf_pc, sh_ref_addr, sh_s0_base, sh_r0_base, sh_r1_base, sh_s3_base;
  logic [XLEN_BITS-1:0]   sh_tr_pc, sh_tr_tgt;
  logic                   sh_rf_rvc, sh_r0_v, sh_r1_v, sh_tr_v, sh_tr_dir, sh_t0_cond, sh_t0_dir;
  logic [SC_BLKLHT_B-1:0] sh_r0_lht, sh_r1_lht, sh_s3_lht, sh_s0_lht_o;
  sc_blk_hist_t           sh_s0_bh, sh_s2_bh, sh_s3_bh;

  bpu_sc_hist u_sc_hist_dut (
    .clk, .rst_n,
    .refetch(sh_ref), .pd_restore(sh_pd_r), .rep_ok(sh_rep_ok),
    .pd_sc_ck(sh_pd_ck), .rf_sc_ck(sh_rf_ck), .rf_rec_base(sh_rf_base),
    .rf_type(sh_rf_ty), .rf_pc(sh_rf_pc), .rf_is_rvc(sh_rf_rvc), .refetch_address(sh_ref_addr),
    .ovr(sh_ovr), .sc_ovr(sh_sc_ovr), .issue(sh_iss), .rf_s0_go(1'b0),
    .s0_base(sh_s0_base), .s0_blk_hist(sh_s0_bh), .rf_s0_blk_hist_ck('0), .rf_s0_blk_hist_ar('0),
    .r0_valid(sh_r0_v), .r0_base(sh_r0_base), .r0_s0_blk_lht(sh_r0_lht),
    .r1_valid(sh_r1_v), .r1_base(sh_r1_base), .r1_s0_blk_lht(sh_r1_lht),
    .r1_sc_ck(sh_r1_ck), .s2_blk_hist(sh_s2_bh),
    .s3_base(sh_s3_base), .s3_s0_blk_lht(sh_s3_lht), .s3_sc_ck(sh_s3_ck), .s3_blk_hist(sh_s3_bh),
    .train_valid(sh_tr_v), .train_pc(sh_tr_pc), .train_br_type(sh_tr_ty),
    .train_actual_dir(sh_tr_dir), .train_target(sh_tr_tgt),
    .t0_pop_cond(sh_t0_cond), .t0_pop_base(sh_t0_base), .t0_pop_dir(sh_t0_dir),
    .spec_sc_ck(sh_spec_ck_o), .s0_blk_lht(sh_s0_lht_o),
    .rf_post_sc_ck(), .rf_post_s0_blk_lht()
  );

  sc_scalar_ck_t ref_sc_q, ref_arch_sc_q;
  logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] ref_lht_q, ref_arch_lht_q;

  function automatic sc_scalar_ck_t gold_sc_push_one(input sc_scalar_ck_t cur, input logic tk, input logic bwd);
    sc_scalar_ck_t nxt;
    nxt.cghr    = {cur.cghr[SC_CGHR_W-2:0], tk};
    nxt.bw_hist = {cur.bw_hist[SC_BW_W-2:0], tk && bwd};
    nxt.imli    = cur.imli;
    if (bwd) begin
      if (!tk)                   nxt.imli = 8'd0;
      else if (cur.imli < 8'hff) nxt.imli = cur.imli + 8'd1;
    end
    return nxt;
  endfunction

  function automatic sc_scalar_ck_t gold_sc_push_blk(input sc_scalar_ck_t cur, input sc_blk_hist_t bh);
    sc_scalar_ck_t s;
    s = cur;
    for (int i = 0; i < 4; i++) begin
      if (3'(i) < bh.n) s = gold_sc_push_one(s, bh.dirs[i], bh.bwd[i]);
    end
    return s;
  endfunction

  function automatic logic [SC_BLKLHT_B-1:0] gold_lht_push_blk(input logic [SC_BLKLHT_B-1:0] cur, input sc_blk_hist_t bh);
    logic [SC_BLKLHT_B-1:0] v;
    v = cur;
    for (int i = 0; i < 4; i++) if (3'(i) < bh.n) v = {v[SC_BLKLHT_B-2:0], bh.dirs[i]};
    return v;
  endfunction

  // =========================================================================
  // Main test driver
  // =========================================================================
  int nerr = 0;
  int n_c2a_chk = 0, n_c2c_nz = 0, n_c2b_iss = 0, n_sc_clr = 0;

  initial begin
    c2a_next_rf_v = 0; c2a_d_valid = 0; c2a_rf_v = 0;
    c2a_next_rf_blk = '0; c2a_rf_blk = '0; c2a_blk_seq = '0; c2a_wr_head = '0;
    b_refetch = 0; b_refetch_pd = 0; b_ic_rdy = 0; b_refetch_addr = 64'h8000_0000;
    b_rf_v = 0; b_next_rf_v = 0; b_rf_rvc = 0; b_rf_blk = '0; b_next_rf_blk = '0;
    b_rf_type = BR_DIRECT; b_rf_pc = 64'h8000_0000;
    le_d_v = 0; le_ref = 0; le_hit = 0; le_self0 = 0; le_s2_tk = 0; le_s3_rvc = 0;
    le_seq = '0; le_r1 = '0; le_ent = '0; le_fmeta = '0; le_ameta = '0;
    le_bnd = 64'h8000_0020; le_s3_rval = '0; le_nslots = 5'd16; le_in_rng = '0;
    le_s2_win = '0; le_is_bwd = '0; le_s3_rop = '0; le_bt = '0; le_sc = '0;
    le_th_hi = 8'd16; le_pth = '0; le_fh_neg = 0; le_sh_neg = 0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      le_off[k] = 4'(k); le_ty[k] = BR_DIRECT; le_nxt[k] = '0; le_hb[k] = '0; le_lp[k] = '0;
    end
    sp_arch_tv = 0; sp_h_pen = 0; sp_ref = 0; sp_iss = 0; sp_g0_en = 0; sp_hr_pn = 0;
    sp_arch_hsym = '0; sp_h_pbits = '0; sp_g0_bits = '0; sp_hr_pbits = '0;
    sp_arch_rop = '0; sp_h_mode = '0; sp_r_mode = '0; sp_r_op = '0; sp_g0_rop = '0;
    sp_hr_mode = '0; sp_rr_mode = '0; sp_rr_op = '0;
    sp_arch_rval = '0; sp_r_val = '0; sp_g0_rval = '0; sp_rr_val = '0;
    sp_h_ck = '0; sp_hr_ck = '0; sp_r_ck = '0; sp_rr_ck = '0; sp_ck_wslot = '0; sp_sc_ck_in = '0;
    sh_ref = 0; sh_pd_r = 0; sh_rep_ok = 0; sh_ovr = 0; sh_sc_ovr = 0; sh_iss = 0;
    sh_pd_ck = '0; sh_rf_ck = '0; sh_r1_ck = '0; sh_s3_ck = '0;
    sh_rf_base = '0; sh_t0_base = '0; sh_rf_ty = BR_DIRECT; sh_tr_ty = BR_DIRECT;
    sh_rf_pc = '0; sh_ref_addr = '0; sh_s0_base = '0; sh_r0_base = '0; sh_r1_base = '0; sh_s3_base = '0;
    sh_tr_pc = '0; sh_tr_tgt = '0; sh_rf_rvc = 0; sh_r0_v = 0; sh_r1_v = 0; sh_tr_v = 0; sh_tr_dir = 0;
    sh_t0_cond = 0; sh_t0_dir = 0; sh_r0_lht = '0; sh_r1_lht = '0; sh_s3_lht = '0;
    sh_s0_bh = '0; sh_s2_bh = '0; sh_s3_bh = '0;

    // 520-cycle reset sweep (covers 512-deep SRAMs inside u_bpu_live & 256-deep u_c2a_sram)
    rst_n = 1'b0;
    for (int c = 0; c < 520; c++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(c);
      tick();
    end
    rst_n = 1'b1;

    ref_sp_q = '0; ref_arch_h = '0;
    for (int i = 0; i < 8; i++) ref_ck_pool[i] = '0;
    ref_sc_q = '0; ref_arch_sc_q = '0;
    ref_lht_q = '0; ref_arch_lht_q = '0;

    begin
      logic prev_c2a_rd;
      logic [FTB_RF_REC_W-1:0] prev_c2a_addr;
      logic prev_b_rd;
      logic [FTB_BLK_ID_W-1:0] prev_b_addr;
      prev_c2a_rd = 1'b0; prev_c2a_addr = '0;
      prev_b_rd   = 1'b0; prev_b_addr   = '0;

      for (int cyc = 0; cyc < NCYC; cyc++) begin
        longint unsigned r0, r1, r2, r3;
        r0 = rnd(); r1 = rnd(); r2 = rnd(); r3 = rnd();

        // --- 1. C2a: drive u_c2a_sram + shadow (covers all 256 slots, read-over-write, idle hold) ---
        c2a_rf_v        = prev_c2a_rd;
        c2a_rf_blk      = prev_c2a_addr;
        c2a_next_rf_v   = (cyc < 256) ? 1'b0 : r0[0];
        c2a_next_rf_blk = r0[8:1];
        c2a_d_valid     = (cyc < 256) ? 1'b1 : r0[9];
        c2a_blk_seq     = (cyc < 256) ? FTB_RF_REC_W'(cyc) : r0[17:10];
        c2a_wr_head     = r0[27:18];

        // Live full-bpu stress for first 5,000 cycles (protocol-compliant next_rf_valid -> rf_valid)
        b_ic_rdy       = (cyc < 5000) ? r0[28] : 1'b0;
        b_rf_v         = prev_b_rd;
        b_rf_blk       = prev_b_addr;
        b_refetch      = (cyc < 5000) && (prev_b_rd ? r0[29] : (r0[32:29] == 4'd0));
        b_refetch_addr = 64'h0000_0000_8000_1000 + {50'd0, r0[45:33], 1'b0};
        b_rf_pc        = 64'h0000_0000_8000_1000 + {50'd0, r0[58:46], 1'b0};
        b_rf_type      = r0[61:59];
        b_rf_rvc       = r0[62];
        b_next_rf_v    = (cyc < 5000) && (r0[63] && r1[0]);
        b_next_rf_blk  = FTB_BLK_ID_W'(r1[10:1]);

        // --- 2. C2c: drive bpu_s2_late_eval (bias high saturation & duplicate offsets!) ---
        le_d_v   = 1'b1;
        le_ref   = 1'b0;
        le_seq   = FTB_BLK_ID_W'(cyc);
        le_r1    = '0;
        le_r1.valid = 1'b1;
        le_r1.base  = 64'h0000_0000_8000_1000 + {52'd0, r1[18:11], 4'd0};
        le_r1.ah_v  = r1[19];
        le_self0    = !r1[19] && r1[20];
        le_hit      = (r1[22:21] != 2'd0); // 75% hit
        le_s2_tk    = r1[23];
        le_bnd      = block_bnd(le_r1.base);
        le_nslots   = 5'd16;
        le_in_rng   = r1[27:24];
        le_s2_win   = '0;
        le_is_bwd   = r1[31:28];
        le_s3_rop   = r1[33:32];
        le_s3_rval  = le_r1.base + 64'd4;
        le_s3_rvc   = r1[34];
        le_ent      = '0;
        le_ent.valid = le_hit;
        le_ent.pay.carried = r1[35];
        le_ameta    = '0;
        le_ameta.itt.hit    = r1[36];
        le_ameta.itt.hit_k  = r1[38:37];
        le_ameta.itt.conf   = r1[39] ? 2'd3 : r1[41:40];
        le_ameta.itt.u_mask = r1[45:42];
        le_bt       = '0;
        le_bt.valid = (r1[47:46] != 2'd0); // 75% valid
        le_sc       = '0;
        le_sc.valid = (r1[49:48] != 2'd0); // 75% valid
        le_th_hi    = r1[57:50];
        le_pth      = $signed(r2[6:0]);
        le_fh_neg   = r2[7];
        le_sh_neg   = r2[8];
        for (int bi = 0; bi < 16; bi++) begin
          le_sc.b7[bi] = $signed(7'(-43 + (int'((r2 >> ((bi & 3) * 7)) & 7'h7f) % 94)));
        end
        for (int k = 0; k < FTB_SLOTS; k++) begin
          int s7;
          logic [3:0] off_k;
          logic [1:0] ctr_k;
          // Mix distinct offsets and occasional duplicate offsets to test full unconditional equivalence!
          off_k = (cyc[3:0] == 4'd0) ? r2[12 + (k & 1)*4 -: 4] : 4'((r2[12:9] + 4'(k * 3)) & 4'hf);
          ctr_k = r2[20 + k] ? (r2[24 + k] ? 2'd3 : 2'd0) : r2[29 + k*2 -: 2];
          le_off[k] = off_k;
          le_ty[k]  = (k < 3) ? BR_DIRECT : (r2[37] ? BR_DIRECT : (r2[38] ? BR_IDIRECT : (r2[39] ? BR_ICALL : BR_JAL)));
          le_nxt[k] = 64'h8000_2000 + {56'd0, r2[47 + k*2 -: 2], 6'd0};
          le_hb[k]  = r2[55 + k -: 3];
          if (k < 3) begin
            le_ent.pay.cs[k].valid  = le_in_rng[k];
            le_ent.pay.cs[k].offset = off_k;
            le_ent.pay.cs[k].ctr    = ctr_k;
          end else begin
            le_ent.pay.ts.valid   = le_in_rng[k];
            le_ent.pay.ts.offset  = off_k;
            le_ent.pay.ts.br_type = le_ty[k];
            le_ent.pay.ts.ctr     = ctr_k;
          end
          le_ameta.ex_tage[k].pcpn     = r3[k] ? 4'd6 : {1'b0, r3[4 + k*3 +: 3]};
          le_ameta.ex_tage[k].pred     = r3[16 + k];
          le_ameta.ex_tage[k].alt      = r3[20 + k];
          le_ameta.ex_tage[k].prov_cnt = r3[24 + k] ? (r3[16 + k] ? 3'd7 : 3'd0) : r3[28 + k*3 +: 3];
          le_ameta.ex_tage[k].prov_u   = r3[40 + k] ? 2'd3 : r3[44 + k*2 +: 2];
          le_ameta.ex_tage[k].base_cnt = ctr_k;
          le_bt.s[k].hit      = r3[52 + k];
          le_bt.s[k].pcpn     = r3[56 + k*2 +: 2];
          le_bt.s[k].prov_cnt = r3[24 + k] ? (r3[16 + k] ? 3'd7 : 3'd0) : r2[40 + k*3 +: 3];
          le_bt.s[k].prov_u   = r2[52 + k*2 +: 2];
          s7 = -112 + (int'((r1 >> (k * 8)) & 10'h3ff) % 218);
          le_sc.ps0_s[k] = 9'(s7); le_sc.ps0_c[k] = 9'd0;
          le_sc.ps1_s[k] = 9'(s7); le_sc.ps1_c[k] = 9'd0;
          le_lp[k] = '{hit: (r0[40 + k] && r1[58 + k]), exit_ready: r1[62], dir: r1[63],
                       idx: LP_IDX_W'(k + cyc[3:0]), next_iter: LP_ITER_W'(cyc[13:0])};
        end
        le_fmeta = '{hit: le_hit, way: 2'd0, ent: le_hit ? le_ent : '0};

        // --- 3. C2b: drive bpu_spec obeying !(issue && (refetch || h_mode == M_CK)) ---
        sp_ref       = (r0[3:0] == 4'd0); // ~6% refetch
        sp_iss       = !sp_ref && r0[4];  // ~47% issue (both g0_h_en=0 & 1!)
        sp_g0_en     = r0[5];
        sp_g0_bits   = r0[8:6];
        sp_h_mode    = (!sp_ref && !sp_iss && r0[9]) ? 2'd2 : 2'd0; // M_CK only when !issue!
        sp_h_pen     = (sp_h_mode == 2'd2) && r0[10];
        sp_h_pbits   = r0[13:11];
        sp_h_ck      = ref_ck_pool[r0[16:14]];
        sp_hr_mode   = r0[17] ? 2'd2 : 2'd3;
        sp_hr_ck     = ref_ck_pool[r0[20:18]];
        sp_hr_pn     = r0[21];
        sp_hr_pbits  = r0[24:22];
        sp_arch_tv   = r0[25];
        sp_arch_hsym = r0[28:26];
        sp_r_mode    = sp_h_mode;
        sp_r_op      = (!sp_ref && !sp_iss) ? r0[30:29] : 2'd0;
        sp_g0_rop    = r0[32:31];
        sp_rr_mode   = sp_hr_mode;
        sp_rr_op     = r0[34:33];
        sp_arch_rop  = r0[36:35];
        sp_ck_wslot  = 64'd1 << sp_r_ck.tosw;

        // --- 4. #100: drive bpu_sc_hist (cover all imli corners 0,251..255, bh.n 0..4, dirs/bwd, refetch/ovr/issue) ---
        sh_ref    = (r2[3:0] == 4'd0);
        sh_pd_r   = r2[4];
        sh_rep_ok = r2[5];
        sh_ovr    = !sh_ref && (r2[7:6] == 2'd0);
        sh_sc_ovr = r2[8];
        sh_iss    = !sh_ref && !sh_ovr && r2[9];
        sh_pd_ck  = '{cghr: r2[21:10], bw_hist: r2[31:22], imli: r2[32] ? (8'd251 + {5'd0, r2[35:33]}) : r2[40:33]};
        sh_rf_ck  = '{cghr: r3[11:0],  bw_hist: r3[21:12], imli: r3[22] ? (8'd251 + {5'd0, r3[25:23]}) : r3[30:23]};
        sh_r1_ck  = '{cghr: r1[11:0],  bw_hist: r1[21:12], imli: r1[22] ? (8'd251 + {5'd0, r1[25:23]}) : r1[30:23]};
        sh_s3_ck  = '{cghr: r0[11:0],  bw_hist: r0[21:12], imli: r0[22] ? (8'd251 + {5'd0, r0[25:23]}) : r0[30:23]};
        sh_s0_bh  = '{n: 3'(r2[43:41] % 5), dirs: r2[47:44], bwd: r2[51:48]};
        sh_s2_bh  = '{n: 3'(r2[54:52] % 5), dirs: r2[58:55], bwd: r2[62:59]};
        sh_s3_bh  = '{n: 3'(r3[33:31] % 5), dirs: r3[37:34], bwd: r3[41:38]};
        sh_rf_ty  = r3[42] ? BR_DIRECT : BR_JAL;
        sh_rf_pc  = 64'h8000_1000 + {56'd0, r3[49:43], 1'b0};
        sh_rf_rvc = r3[50];
        sh_ref_addr = 64'h8000_1000 + {56'd0, r3[57:51], 1'b0};
        sh_rf_base  = FTB_VA_BITS'(r3[63:58]);
        sh_s0_base  = 64'h8000_1000 + {56'd0, r0[55:48]};
        sh_r0_v     = r0[56]; sh_r0_base = 64'h8000_1000 + {56'd0, r1[55:48]}; sh_r0_lht = r1[47:38];
        sh_r1_v     = r0[57]; sh_r1_base = 64'h8000_1000 + {56'd0, r2[27:20]}; sh_r1_lht = r2[19:10];
        sh_s3_base  = 64'h8000_1000 + {56'd0, r3[27:20]}; sh_s3_lht = r3[19:10];
        sh_tr_v     = r0[58]; sh_tr_ty = r0[59] ? BR_DIRECT : BR_JAL;
        sh_tr_dir   = r0[60]; sh_tr_pc = sh_rf_pc; sh_tr_tgt = sh_ref_addr;
        sh_t0_cond  = r0[61]; sh_t0_base = sh_rf_base; sh_t0_dir = r0[62];

        #1;

        // ---- CHECK 1 (C2a): shadow rf_head_sel === SRAM rf_rc.ck.head ----
        if (c2a_rf_v) begin
          logic [HR_PTR_W-1:0] exp_hd;
          exp_hd = c2a_rf_rc.ck.head;
          if (FAULT_INJ == 1 && cyc >= 500) exp_hd ^= 10'd1;
          if (sh_head_sel !== exp_hd) begin
            $display("FAIL [C2a rf_head] cyc=%0d blk=%0h shadow=%0h sram=%0h",
                     cyc, c2a_rf_blk, sh_head_sel, exp_hd);
            nerr++;
          end
          n_c2a_chk++;
        end

        // ---- CHECK 2 (C2c): bpu_s2_late_eval + bpu_s3_can_skip_mask vs verbatim pre-W8B ----
        begin
          c2c_gold_t g;
          logic [NLANE-1:0] got_cskip;
          g         = ref_c2c_eval();
          got_cskip = bpu_s3_can_skip_mask(le_out);
          if (FAULT_INJ == 2 && cyc == 500) g.can_skip ^= 16'h0001;
          if (got_cskip !== g.can_skip ||
              le_out.s3_pred_dir !== g.pred_dir ||
              le_out.lp_upd !== g.lp_upd ||
              le_out.s3_final_dir !== g.final_dir) begin
            $display("FAIL [C2c s3_can_skip/after_win] cyc=%0d cskip=%04h/%04h pdir=%04h/%04h fdir=%0h/%0h",
                     cyc, got_cskip, g.can_skip, le_out.s3_pred_dir, g.pred_dir, le_out.s3_final_dir, g.final_dir);
            nerr++;
          end
          if (got_cskip != '0) n_c2c_nz++;
        end

        // ---- CHECK 3 (C2b): bpu_spec outputs vs independent golden hist model ----
        begin
          ex_fh_t exp_ex;
          exp_ex = ref_sp_q.ex_fh;
          if (FAULT_INJ == 3 && cyc == 500) exp_ex[0][0][0] ^= 1'b1;
          if (sp_spec_ck.h.head !== ref_sp_q.head ||
              sp_ex_fh !== exp_ex ||
              sp_sc_fh !== ref_sp_q.sc_fh ||
              sp_bt_fh !== ref_sp_q.bt_fh) begin
            $display("FAIL [C2b bpu_spec] cyc=%0d head=%0h/%0h", cyc, sp_spec_ck.h.head, ref_sp_q.head);
            nerr++;
          end
          if (sp_iss) n_c2b_iss++;
        end

        // ---- CHECK 4 (#100): bpu_sc_hist outputs vs verbatim sequential golden model ----
        begin
          sc_scalar_ck_t exp_sc;
          logic [SC_BLKLHT_W-1:0] s0i;
          exp_sc = ref_sc_q;
          s0i    = blk_lht_idx(32'(sh_s0_base >> SLOT_SHIFT));
          if (FAULT_INJ == 4 && cyc == 500) exp_sc.imli ^= 8'd1;
          if (sh_spec_ck_o !== exp_sc || sh_s0_lht_o !== ref_lht_q[s0i]) begin
            $display("FAIL [#100 bpu_sc_hist] cyc=%0d imli=%0h/%0h cghr=%0h/%0h bw=%0h/%0h",
                     cyc, sh_spec_ck_o.imli, exp_sc.imli, sh_spec_ck_o.cghr, exp_sc.cghr,
                     sh_spec_ck_o.bw_hist, exp_sc.bw_hist);
            nerr++;
          end
        end

        if (nerr >= 10) begin
          $display("FAIL tb_w8b_bpu_eq: aborting after %0d errors at cyc=%0d", nerr, cyc);
          $fatal(1);
        end

        // ---- Advance golden models & clock edge ----
        begin
          hist_t nxt_sp, nxt_arch;
          sc_scalar_ck_t nxt_sc, nxt_asc;
          logic [SC_BLKLHT_N-1:0][SC_BLKLHT_B-1:0] nxt_lht, nxt_alht;

          // Golden bpu_spec next state (pre-W8B semantics: u_q1 uses g0_h_en directly)
          nxt_arch = gold_push_sym(ref_arch_h, sp_arch_tv, sp_arch_hsym);
          if (sp_ref) begin
            if (sp_hr_mode == 2'd2) nxt_sp = gold_push_sym(hist_restore(ref_sp_q, sp_hr_ck), sp_hr_pn, sp_hr_pbits);
            else begin
              // arch_to_hist maps arch_sr_q[0..703] into ring[1023..320] with head=0
              nxt_sp       = '0;
              nxt_sp.head  = '0;
              nxt_sp.ex_fh = ref_arch_h.ex_fh;
              nxt_sp.sc_fh = ref_arch_h.sc_fh;
              nxt_sp.bt_fh = ref_arch_h.bt_fh;
              for (int k = 0; k < 704; k++)
                nxt_sp.ring[HR_BITS - 1 - k] = ref_arch_h.ring[ref_arch_h.head - HR_PTR_W'(1 + k)];
            end
          end else if (sp_iss) begin
            nxt_sp = gold_push_sym(ref_sp_q, sp_g0_en, sp_g0_bits);
          end else if (sp_h_mode == 2'd2) begin
            nxt_sp = gold_push_sym(hist_restore(ref_sp_q, sp_h_ck), sp_h_pen, sp_h_pbits);
          end else begin
            nxt_sp = ref_sp_q;
          end

          // Golden bpu_sc_hist next state (verbatim sequential push_scalar_one loop)
          nxt_asc  = (sh_tr_v && (sh_tr_ty == BR_DIRECT))
                     ? gold_sc_push_one(ref_arch_sc_q, sh_tr_dir, (sh_tr_tgt < sh_tr_pc))
                     : ref_arch_sc_q;
          nxt_alht = ref_arch_lht_q;
          if (sh_t0_cond) begin
            logic [SC_BLKLHT_W-1:0] ti;
            ti = blk_lht_idx(sh_t0_base[31:0]);
            nxt_alht[ti] = {ref_arch_lht_q[ti][SC_BLKLHT_B-2:0], sh_t0_dir};
          end
          if (sh_ref) begin
            if (sh_pd_r) begin
              nxt_sc  = sh_pd_ck;
              nxt_lht = ref_arch_lht_q;
            end else if (sh_rep_ok) begin
              logic rf_tk, rf_bwd;
              logic [XLEN_BITS-1:0] rpn;
              rpn    = sh_rf_pc + (sh_rf_rvc ? 64'd2 : 64'd4);
              rf_tk  = (sh_ref_addr != rpn);
              rf_bwd = (sh_ref_addr < sh_rf_pc);
              nxt_sc = (sh_rf_ty == BR_DIRECT) ? gold_sc_push_one(sh_rf_ck, rf_tk, rf_bwd) : sh_rf_ck;
              nxt_lht = ref_arch_lht_q;
              if (sh_rf_ty == BR_DIRECT) begin
                logic [SC_BLKLHT_W-1:0] rfi;
                rfi = blk_lht_idx(sh_rf_base[31:0]);
                nxt_lht[rfi] = {ref_arch_lht_q[rfi][SC_BLKLHT_B-2:0], rf_tk};
              end
            end else begin
              nxt_sc  = ref_arch_sc_q;
              nxt_lht = ref_arch_lht_q;
            end
          end else if (sh_ovr) begin
            logic [SC_BLKLHT_W-1:0] r0i, r1i, s3i;
            r0i = blk_lht_idx(32'(sh_r0_base >> SLOT_SHIFT));
            r1i = blk_lht_idx(32'(sh_r1_base >> SLOT_SHIFT));
            s3i = blk_lht_idx(32'(sh_s3_base >> SLOT_SHIFT));
            nxt_sc  = sh_sc_ovr ? gold_sc_push_blk(sh_s3_ck, sh_s3_bh) : gold_sc_push_blk(sh_r1_ck, sh_s2_bh);
            nxt_lht = ref_lht_q;
            if (sh_r0_v) nxt_lht[r0i] = sh_r0_lht;
            if (sh_sc_ovr && sh_r1_v) nxt_lht[r1i] = sh_r1_lht;
            if (sh_sc_ovr) nxt_lht[s3i] = gold_lht_push_blk(sh_s3_lht, sh_s3_bh);
            else           nxt_lht[r1i] = gold_lht_push_blk(sh_r1_lht, sh_s2_bh);
          end else if (sh_iss) begin
            logic [SC_BLKLHT_W-1:0] s0i;
            s0i = blk_lht_idx(32'(sh_s0_base >> SLOT_SHIFT));
            nxt_sc  = gold_sc_push_blk(ref_sc_q, sh_s0_bh);
            nxt_lht = ref_lht_q;
            nxt_lht[s0i] = gold_lht_push_blk(ref_lht_q[s0i], sh_s0_bh);
            if (nxt_sc.imli < ref_sc_q.imli) n_sc_clr++;
          end else begin
            nxt_sc  = ref_sc_q;
            nxt_lht = ref_lht_q;
          end

          tick();
          prev_c2a_rd   = c2a_next_rf_v;
          prev_c2a_addr = c2a_next_rf_blk;
          prev_b_rd     = b_next_rf_v;
          prev_b_addr   = b_next_rf_blk;
          ref_sp_q      = nxt_sp;
          ref_arch_h    = nxt_arch;
          ref_ck_pool[cyc[2:0]] = '{head: ref_sp_q.head, ex_fh: ref_sp_q.ex_fh,
                                    sc_fh: ref_sp_q.sc_fh, bt_fh: ref_sp_q.bt_fh};
          ref_sc_q       = nxt_sc;
          ref_arch_sc_q  = nxt_asc;
          ref_lht_q      = nxt_lht;
          ref_arch_lht_q = nxt_alht;
        end
      end
    end

    if (nerr == 0) begin
      $display("PASS tb_w8b_bpu_eq: %0d cyc, 0 mismatches (c2a_rd=%0d c2c_nz=%0d c2b_iss=%0d sc_clr=%0d)",
               NCYC, n_c2a_chk, n_c2c_nz, n_c2b_iss, n_sc_clr);
      $finish;
    end else begin
      $display("FAIL tb_w8b_bpu_eq: %0d mismatches", nerr);
      $fatal(1);
    end
  end

endmodule
`default_nettype wire
