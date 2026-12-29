// Ref: front-end/BPU/BPU_pipe.h (Single-Set 2-Ahead BPU + BTB-X btbx_u256_opt: S0/S2 fold3 + direct slot-3 RAS)
`default_nettype none

module bpu_eval import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                    refetch,
  // S0 inputs
  input  logic [XLEN_BITS-1:0]    s0_base,
  input  logic [XLEN_BITS-1:0]    s0_bnd,
  input  ex_fh_t                  spec_ex_fh,
  input  logic [XLEN_BITS-1:0]    prev_base_q,
  input  logic                    s0_ras_nonempty,
  input  logic [XLEN_BITS-1:0]    s0_ras_top,
  input  ftb_ah_pipe_t            ah_a1_raw_q,
  input  aftb_set_t               ah_aftb_a1_q,
  input  logic                    ah_a1_hold_b1_q,
  input  aat_pred_t               s0_aat_src,
  input  logic                    ftb0_hit,
  input  uftb_pay_t               ftb0_pay,
  input  ftb0_pre_t               ftb0_pre,
  input  far_hi_state_t           far_hi,
  input  logic [63:0]             ah_use_alt,
  // S2 inputs (r1_q + Main FTB1 SRAM + self0 FF)
  /* verilator lint_off UNUSEDSIGNAL */
  input  blk_t                    r1_q,
  /* verilator lint_on UNUSEDSIGNAL */
  input  ah_pred_meta_t           r1_ah_meta_q,
  input  logic                    self0_v_q,
  input  ftb_ah_raw_t             self0_raw_q,
  input  logic                    s2_ftb_hit,
  input  logic [1:0]              s2_ftb_way,
  input  ftb_ent_t                s2_ftb_ent,
  input  logic [FTB_BLK_ID_W-1:0] blk_seq_q,
  // S0 outputs
  output logic                    ah_src_v,
  output logic                    ah_hit,
  output ah_dir_itt_t             s0_ah_dir_itt,
  output pred_t                   g0,
  output logic [HSYM_W-1:0]       g0_r_fold,
  output sc_blk_hist_t            s0_blk_hist,
  output logic                    s0_imli_bwd_nt,
  output logic                    s0_imli_bwd_tk,
  output ah_pred_meta_t           s0_ah_meta,
  output logic                    s0_aftb_hit,
  output logic                    s0_aftb_used,
  output logic                    s0_aat_used,
  output logic [AFTB_WAY_W-1:0]   s0_aftb_way,
  output logic                    s0_aftb_inv_v,
  output logic [AFTB_WAY_W-1:0]   s0_aftb_inv_way,
  // S2 outputs
  output pred_t                   fin,
  output logic                    fin_diff,
  output sc_blk_hist_t            s2_blk_hist,
  output logic                    s2_imli_bwd_nt,
  output logic                    s2_imli_bwd_tk,
  output logic                    s2_ah_self0,
  output ftb1_lookup_meta_t       s2_ftb1_meta,
  output ah_pred_meta_t           s2_ah_meta,
  // Decoded S2 slot vectors shared with bpu_s2_late_eval (zero duplicate BTB-X decoders)
  output logic [XLEN_BITS-1:0]    s2_bnd_o,
  output logic [4:0]              s2_nslots_o,
  output logic [FTB_SLOTS-1:0]    s2_in_rng_o,
  output logic [FTB_SLOTS-1:0]    s2_win_o,
  output logic [3:0]              s2_slot_off_o    [FTB_SLOTS],
  output logic [2:0]              s2_slot_ty_o     [FTB_SLOTS],
  output logic [XLEN_BITS-1:0]    s2_slot_next_o   [FTB_SLOTS],
  output logic [HSYM_W-1:0]       s2_slot_hbits_o  [FTB_SLOTS],
  output logic [1:0]              s2_slot3_ras_op_o,
  output logic [XLEN_BITS-1:0]    s2_slot3_ras_val_o,
  output logic                    s2_slot3_rvc_o,
  output logic [FTB_SLOTS-1:0]    s2_slot_is_bwd_o,
  output logic [NLANE-1:0]        out_pred_dir,
  output logic [FTB_BLK_ID_W-1:0] out_blk_id
);

  // Fast 2-level 4-bit popcount (avoids 4-stage serial XOR chain on blk_hist.n[1])
  function automatic logic [2:0] eval_popcnt4(input logic [3:0] e);
    logic a01, o01, a23, o23;
    a01 = e[0] & e[1];
    o01 = e[0] | e[1];
    a23 = e[2] & e[3];
    o23 = e[2] | e[3];
    return {a01 & a23, ((a01 | a23) | (o01 & o23)) & ~(a01 & a23), (e[0] ^ e[1]) ^ (e[2] ^ e[3])};
  endfunction

  // Fast 2-level balanced ExTAGE slot selector (flattens serial 6-step p_oh/a_oh loop and outputs p0/p1 directly!)
  typedef struct packed {
    ah_slot_tage_t      st;
    ex_tage_slot_meta_t meta;
    logic               p0;
    logic               p1;
  } eval_tage_sel_t;

  function automatic eval_tage_sel_t eval_ex_tage_select(
    input logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] tag_v,
    input logic                                ua_le,
    input ex_tage_slot_raw_t                   r,
    input logic                                tag_msb_inv
  );
    eval_tage_sel_t    res;
    logic [EX_TN-1:0]  h0, h1, hit, p_oh, a_oh, t_way, t_ge4, t_ualt;
    logic [2:0]        t_cnt [EX_TN];
    logic [1:0]        t_u   [EX_TN];
    logic              h54_any, h54_one, h32_any, h32_one;
    logic              any_p, any_a, prov_dir, alt_dir, use_alt;
    logic [3:0]        pcpn;
    logic [2:0]        prov_cnt_h;
    logic [1:0]        prov_u_h;

    res = '0;
    for (int t = 0; t < EX_TN; t++) begin
      logic [EX_TAGE_TAG_W-1:0] exp_tag;
      exp_tag   = {tag_v[t][EX_TAGE_TAG_W-1] ^ tag_msb_inv, tag_v[t][EX_TAGE_TAG_W-2:0]};
      h0[t]     = !r.sup_mask_w[0][t] && (r.tag[t][0] == exp_tag);
      h1[t]     = !r.sup_mask_w[1][t] && (r.tag[t][1] == exp_tag);
      hit[t]    = h0[t] || h1[t];
      t_way[t]  = h0[t] ? 1'b0 : 1'b1;
      t_cnt[t]  = h0[t] ? r.cnt[t][0] : r.cnt[t][1];
      t_u[t]    = h0[t] ? r.useful[t][0] : r.useful[t][1];
      t_ge4[t]  = t_cnt[t][2];
      t_ualt[t] = ((t_cnt[t] == 3'd3) || (t_cnt[t] == 3'd4)) && (t_u[t] == 2'd0) && ua_le;
    end

    h54_any = hit[5] | hit[4];
    h54_one = hit[5] ^ hit[4];
    h32_any = hit[3] | hit[2];
    h32_one = hit[3] ^ hit[2];

    p_oh[5] = hit[5];
    p_oh[4] = hit[4] & ~hit[5];
    p_oh[3] = hit[3] & ~h54_any;
    p_oh[2] = hit[2] & ~h54_any & ~hit[3];
    p_oh[1] = hit[1] & ~h54_any & ~h32_any;
    p_oh[0] = hit[0] & ~h54_any & ~h32_any & ~hit[1];

    a_oh[5] = 1'b0;
    a_oh[4] = hit[4] & hit[5];
    a_oh[3] = hit[3] & h54_one;
    a_oh[2] = hit[2] & ((h54_one & ~hit[3]) | (~h54_any & hit[3]));
    a_oh[1] = hit[1] & ((h54_one & ~h32_any) | (~h54_any & h32_one));
    a_oh[0] = hit[0] & ((h54_one & ~h32_any & ~hit[1]) |
                        (~h54_any & h32_one & ~hit[1]) |
                        (~h54_any & ~h32_any & hit[1]));

    any_p      = h54_any | h32_any | hit[1] | hit[0];
    any_a      = |a_oh;
    pcpn       = 4'(EX_TN);
    prov_cnt_h = 3'd0;
    prov_u_h   = 2'd0;
    for (int t = 0; t < EX_TN; t++) begin
      if (p_oh[t]) begin
        pcpn       = 4'(t);
        prov_cnt_h = t_cnt[t];
        prov_u_h   = t_u[t];
      end
    end
    prov_dir              = |(p_oh & t_ge4);
    alt_dir               = |(a_oh & t_ge4);
    use_alt               = |(p_oh & t_ualt);
    res.st.pcpn           = pcpn;
    res.st.prov_dir       = prov_dir;
    res.st.alt_is_tagged  = any_a;
    res.st.alt_dir        = alt_dir;
    res.st.use_alt        = use_alt;
    res.meta.pcpn         = pcpn;
    res.meta.prov_way     = |(p_oh & t_way);
    res.meta.prov_cnt     = prov_cnt_h;
    res.meta.prov_u       = prov_u_h;
    res.meta.useful       = r.useful;
    res.p0                = use_alt ? alt_dir : prov_dir;
    res.p1                = !any_p || (use_alt ? (!any_a || alt_dir) : prov_dir);
    return res;
  endfunction

  // ---- S0 Stage 1: 2-Ahead FF select (balanced XOR tag hash, zero dead idx/idx1!) ----
  logic [FTB_SLOTS-1:0] s0_sel_p0, s0_sel_p1;

  always_comb begin
    logic [31:0]                         wc;
    logic [10:0]                         wk11, s0_salt11;
    logic [EX_TAGE_TAG_W-1:0]            s0_ex_base_x;
    logic [FTB_TAG_W-1:0]                s0_itt_base_x;
    logic [3:0]                          s0_ua_idx;
    logic                                s0_ua_le;
    logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] s0_ex_tag;
    itt_ix_t                             s0_itt_ix;
    eval_tage_sel_t                      sl_sel;
    ftb_itt_sel_t                        s0_itt;

    ah_src_v      = !refetch && ah_a1_raw_q.valid && !ah_a1_hold_b1_q;
    wk11          = ah_a1_raw_q.key_base[10:0];
    wc            = ah_blk_w(s0_base);
    s0_ua_idx     = (wc != 32'd0) ? wc[5:2] : wk11[5:2];
    s0_ua_le      = (ah_use_alt[{s0_ua_idx, 2'b00} +: 4] <= FTB_USE_ALT_THR);
    s0_salt11     = (prev_base_q != '0) ? (prev_base_q[11:1] ^ prev_base_q[17:7]) : 11'd0;
    // Balanced 2-level XOR for PC+salt part shared across all 6 ExTAGE / 4 ITT tables
    s0_ex_base_x  = (wc[10:0] ^ wc[21:11]) ^ (wk11 ^ s0_salt11);
    s0_itt_base_x = (wc[9:0]  ^ wc[19:10]) ^ (wk11[9:0] ^ s0_salt11[9:0]);
    for (int t = 0; t < EX_TN; t++) begin
      s0_ex_tag[t] = s0_ex_base_x ^ (spec_ex_fh[1][t][10:0] ^ {spec_ex_fh[2][t][9:0], 1'b0});
    end
    s0_itt_ix = '0;
    for (int k = 0; k < NITT; k++) begin
      s0_itt_ix.tag[k] = s0_itt_base_x ^
                         (spec_ex_fh[1][ITT_EX_MAP[k]][9:0] ^ {spec_ex_fh[2][ITT_EX_MAP[k]][8:0], 1'b0});
    end

    sl_sel        = '0;
    s0_itt        = '0;
    s0_ah_dir_itt = '0;
    s0_ah_meta    = '0;
    s0_sel_p0     = '0;
    s0_sel_p1     = 4'b1111;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      s0_ah_dir_itt.s[k].pcpn     = 4'(EX_TN);
      s0_ah_meta.ex_tage[k].pcpn  = 4'(EX_TN);
    end

    if (ah_src_v) begin
      s0_ah_meta.path_bit = ah_a1_raw_q.path_bit;
      s0_ah_dir_itt.valid = 1'b1;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_sel = eval_ex_tage_select(
          s0_ex_tag,
          s0_ua_le,
          ah_a1_raw_q.raw.ex_tage_raw[(((k & 1) != 0) ? 1'b1 : 1'b0) ^ ah_a1_raw_q.path_bit],
          (k >= EX_TAGE_SLOTS) ? 1'b1 : 1'b0
        );
        s0_ah_dir_itt.s[k]    = sl_sel.st;
        s0_ah_meta.ex_tage[k] = sl_sel.meta;
        s0_sel_p0[k]          = sl_sel.p0;
        s0_sel_p1[k]          = sl_sel.p1;
      end
      s0_itt                = ftb_itt_select(s0_itt_ix, ah_a1_raw_q.raw.itt_raw);
      s0_ah_dir_itt.itt_hit = s0_itt.hit;
      s0_ah_dir_itt.itt_tgt = sv39_pack(s0_itt.target);
      s0_ah_meta.itt        = ftb_itt_meta(s0_itt_ix, ah_a1_raw_q.raw.itt_raw);
    end
  end

  // ---- S0 Stage 1b: Pure-FF 8-way AFTB 13b folded tag match (starts at t=0.05ns, ~300ps earlier than uFTB!) ----
  logic [AFTB_TAG_W-1:0]        aftb_rd_tag;
  logic [AFTB_WAYS-1:0]         aftb_m, aftb_oh, aftb_inv, aftb_inv_oh;
  logic                         aftb_hit_raw, aftb_hit, aftb_inv_v_raw;
  logic [AFTB_WAY_W-1:0]        aftb_way_raw, aftb_inv_way_raw;
  logic [$bits(btbx_pay_t)-1:0] aftb_pay_arr [AFTB_WAYS];
  logic [$bits(btbx_pay_t)-1:0] aftb_pay_bits;
  btbx_pay_t                    aftb_pay;

  assign aftb_rd_tag = aftb_tag_hash(s0_base);
  for (genvar w = 0; w < AFTB_WAYS; w++) begin : g_aftb_way
    assign aftb_m[w]       = ah_aftb_a1_q[w].valid && (ah_aftb_a1_q[w].tag == aftb_rd_tag);
    assign aftb_inv[w]     = !ah_aftb_a1_q[w].valid;
    assign aftb_pay_arr[w] = ah_aftb_a1_q[w].pay;
  end
  ttg_first_set #(.N(AFTB_WAYS)) u_aftb_hit_fs (
    .req(aftb_m), .any(aftb_hit_raw), .onehot(aftb_oh)
  );
  ttg_first_set #(.N(AFTB_WAYS)) u_aftb_inv_fs (
    .req(aftb_inv), .any(aftb_inv_v_raw), .onehot(aftb_inv_oh)
  );
  ttg_onehot_mux #(.N(AFTB_WAYS), .W($bits(btbx_pay_t))) u_aftb_pay_mux (
    .sel(aftb_oh), .data(aftb_pay_arr), .out(aftb_pay_bits)
  );
  assign aftb_pay        = btbx_pay_t'(aftb_pay_bits);
  assign aftb_hit        = ah_src_v && ah_a1_raw_q.aftb_valid && aftb_hit_raw;
  assign s0_aftb_hit     = aftb_hit;
  // AFTB_PRIO=1: full 4-slot AFTB wins over Compact 2-Slot uFTB whenever AFTB hits
  assign s0_aftb_used    = aftb_hit;
  assign s0_aftb_inv_v   = ah_src_v && ah_a1_raw_q.aftb_valid && aftb_inv_v_raw;
  always_comb begin
    aftb_way_raw     = '0;
    aftb_inv_way_raw = '0;
    for (int w = 0; w < AFTB_WAYS; w++) begin
      if (aftb_oh[w])     aftb_way_raw     = AFTB_WAY_W'(w);
      if (aftb_inv_oh[w]) aftb_inv_way_raw = AFTB_WAY_W'(w);
    end
    s0_aftb_way     = aftb_hit ? aftb_way_raw : '0;
    s0_aftb_inv_way = s0_aftb_inv_v ? aftb_inv_way_raw : '0;
  end

  // ---- S0 Stage 2: Split-Path Parallel S0 Eval (Path U Compact 2-Slot uFTB || Path A 4-Slot AFTB; AFTB_PRIO=1) ----
  logic [FTB_SLOTS-1:0] a0_in_rng, a0_slot_tk, a0_win;

  always_comb begin
    logic                   s0_bnd_nz, s0_car_ok;
    logic [5:0]             s0_diff6;
    logic [4:0]             s0_nslots;
    logic [FTB_VA_BITS-1:0] s0_base_va;
    logic [11:0]            s0_base_lo;
    logic [25:0]            s0_base_hi, s0_base_hi_p1, s0_base_hi_m1;
    logic [HSYM_W-1:0]      s0_hsym_hi_0, s0_hsym_hi_p1, s0_hsym_hi_m1, s0_hsym_s3_hi;
    logic [XLEN_BITS-1:0]   s0_itt_tgt;
    logic                   s0_itt_hit;
    logic [XLEN_BITS-1:0]   s0_pc_m2;
    logic [HSYM_W-1:0]      s0_hsym_pc_m2;
    logic [HSYM_W-1:0]      s0_hsym_pc_off  [NLANE];
    logic [HSYM_W-1:0]      s0_pc_hi0_m2, s0_pc_hip1_m2, s0_pc_him1_m2;
    logic [HSYM_W-1:0]      s0_pc_hi0_off   [NLANE];
    logic [HSYM_W-1:0]      s0_pc_hip1_off  [NLANE];
    logic [HSYM_W-1:0]      s0_pc_him1_off  [NLANE];
    logic [17:0]            s0_bhi18_0, s0_bhi18_p1, s0_bhi18_m1;
    logic [FTB_FAR_N-1:0]   s0_far_lt0, s0_far_eq0, s0_far_ltp, s0_far_eqp, s0_far_ltm, s0_far_eqm;
    logic                   s0_bhi_lt_p1, s0_bhi_lt_m1, s0_m2_wrap;
    logic [NLANE-1:0]       s0_off_wrap;
    logic [XLEN_BITS-1:0]   s0_ras_m2_rvc, s0_ras_m2_32;
    logic [XLEN_BITS-1:0]   s0_ras_rvc      [NLANE];
    logic [XLEN_BITS-1:0]   s0_ras_32       [NLANE];
    logic [HSYM_W-1:0]      s0_ras_m2_rvc_f, s0_ras_m2_32_f;
    logic [HSYM_W-1:0]      s0_ras_rvc_f    [NLANE];
    logic [HSYM_W-1:0]      s0_ras_32_f     [NLANE];
    logic [HSYM_W-1:0]      u_s1_rfold, a_s3_rfold, aat_rfold;
    logic [HSYM_W-1:0]      s0_hsym_tgt_ras, s0_hsym_tgt_itt;
    logic [XLEN_BITS-1:0]   s0_pc_off [NLANE];
    logic [FTB_SLOTS-1:0]   s0_ah_p0, s0_ah_p1;
    logic                   aat_hit;
    logic                   u_imli_bwd_nt, u_imli_bwd_tk, a_imli_bwd_nt, a_imli_bwd_tk;
    logic                   aat_imli_bwd_nt, aat_imli_bwd_tk;
    pred_t                  g0_u, g0_a, g0_aat;
    sc_blk_hist_t           hist_u, hist_a, hist_aat;

    // Wave 6 W6-D: bypass 64b block_bnd adder/cmp/zero-detect for s0_bnd_nz and s0_nslots
    // (cuts pc_q[34] -> u_eval -> s0_blk_hist -> spec_sc_q[imli] critical path).
    // block_bnd(base) == 0 iff base[XLEN_BITS-1:5] == '1; page-cross occurs iff base[11:5] == 7'h7f.
    s0_bnd_nz       = (s0_base[XLEN_BITS-1:5] != {(XLEN_BITS-5){1'b1}});
    s0_diff6        = (&s0_base[11:5]) ? (6'd0 - s0_base[5:0]) : 6'd32;
    s0_nslots       = s0_bnd_nz ? ((&s0_base[11:5]) ? 5'((s0_diff6 + 6'd1) >> 1) : 5'd16) : 5'd0;
    s0_car_ok       = s0_bnd_nz && (|s0_base[XLEN_BITS-1:1]);
    s0_base_va      = sv39_pack(s0_base);
    s0_base_lo      = s0_base_va[11:0];
    s0_base_hi      = s0_base_va[FTB_VA_BITS-1:12];
    s0_base_hi_p1   = s0_base_hi + 26'd1;
    s0_base_hi_m1   = s0_base_hi - 26'd1;
    s0_hsym_hi_0    = fold3_hi20(s0_base_hi[19:0]);
    s0_hsym_hi_p1   = fold3_hi20(s0_base_hi_p1[19:0]);
    s0_hsym_hi_m1   = fold3_hi20(s0_base_hi_m1[19:0]);
    s0_hsym_s3_hi   = fold3_hi12(s0_base_va[31:20]);

    s0_itt_hit      = ah_src_v && s0_ah_dir_itt.itt_hit;
    s0_itt_tgt      = sv39_unpack(s0_ah_dir_itt.itt_tgt);
    s0_pc_m2        = s0_base - XLEN_BITS'(SLOT_BYTES);
    s0_hsym_pc_m2   = hsym_pc_part(s0_pc_m2);
    s0_pc_hi0_m2    = s0_hsym_pc_m2 ^ s0_hsym_hi_0;
    s0_pc_hip1_m2   = s0_hsym_pc_m2 ^ s0_hsym_hi_p1;
    s0_pc_him1_m2   = s0_hsym_pc_m2 ^ s0_hsym_hi_m1;
    s0_ras_m2_rvc   = s0_base;
    s0_ras_m2_32    = s0_base + XLEN_BITS'(2);
    s0_ras_m2_rvc_f = fold3_u32(s0_ras_m2_rvc[32:1]);
    s0_ras_m2_32_f  = fold3_u32(s0_ras_m2_32[32:1]);
    s0_bhi18_0      = s0_base_va[FTB_VA_BITS-1:20];
    s0_bhi18_p1     = s0_bhi18_0 + 18'd1;
    s0_bhi18_m1     = s0_bhi18_0 - 18'd1;
    s0_bhi_lt_p1    = (s0_bhi18_0 != 18'h3ffff);
    s0_bhi_lt_m1    = (s0_bhi18_0 == 18'd0);
    s0_m2_wrap      = (s0_base_va[19:0] == 20'd0);
    for (int f = 0; f < FTB_FAR_N; f++) begin
      s0_far_lt0[f] = (far_hi.hi18[f] <  s0_bhi18_0);
      s0_far_eq0[f] = (far_hi.hi18[f] == s0_bhi18_0);
      s0_far_ltp[f] = (far_hi.hi18[f] <  s0_bhi18_p1);
      s0_far_eqp[f] = (far_hi.hi18[f] == s0_bhi18_p1);
      s0_far_ltm[f] = (far_hi.hi18[f] <  s0_bhi18_m1);
      s0_far_eqm[f] = (far_hi.hi18[f] == s0_bhi18_m1);
    end
    for (int i = 0; i < NLANE; i++) begin
      s0_pc_off[i]      = s0_base + XLEN_BITS'(i * SLOT_BYTES);
      s0_hsym_pc_off[i] = hsym_pc_part(s0_pc_off[i]);
      s0_pc_hi0_off[i]  = s0_hsym_pc_off[i] ^ s0_hsym_hi_0;
      s0_pc_hip1_off[i] = s0_hsym_pc_off[i] ^ s0_hsym_hi_p1;
      s0_pc_him1_off[i] = s0_hsym_pc_off[i] ^ s0_hsym_hi_m1;
      s0_off_wrap[i]    = ({1'b0, s0_base_va[19:0]} + 21'(i)) >= 21'h100000;
      s0_ras_rvc[i]     = s0_base + XLEN_BITS'(i * SLOT_BYTES + 2);
      s0_ras_32[i]      = s0_base + XLEN_BITS'(i * SLOT_BYTES + 4);
      s0_ras_rvc_f[i]   = fold3_u32(s0_ras_rvc[i][32:1]);
      s0_ras_32_f[i]    = fold3_u32(s0_ras_32[i][32:1]);
    end
    s0_hsym_tgt_ras = fold3_u32(32'(s0_ras_top >> SLOT_SHIFT));
    s0_hsym_tgt_itt = fold3_u32(s0_ah_dir_itt.itt_tgt[31:0]);
    s0_ah_p0        = s0_sel_p0;
    s0_ah_p1        = s0_sel_p1;

    // ---- Path U: Compact 2-Slot uFTB (s0=cond, s1=tail or 2nd cond; 14b ftb0_pre_t, 1b s1_before_s0) ----
    begin
      logic                 u_is_car0, u_is_car1, u_s1_is_tail;
      logic [1:0]           u_in_rng, u_cond, u_bwd, u_dir, u_tk, u_win;
      logic [1:0]           u_ord_tk, u_ord_cond, u_ord_bwd;
      logic                 ue0, ue1;
      logic [11:0]          u_sum12_0, u_sum12_1c;
      logic [25:0]          u_hi_sel0, u_hi_sel1c;
      logic [HSYM_W-1:0]    u_fhi0, u_fhi1c, u_hb0, u_hb1_c, u_hb1_t, u_hb1;
      logic [XLEN_BITS-1:0] u_next0, u_next1_c, u_next1_t, u_next1;
      logic                 u_bwd1_c, u_bwd1_t;
      logic [2:0]           u_ty1;
      logic [1:0]           u_s1_rop;
      logic [XLEN_BITS-1:0] u_s1_rval;
      logic                 u_use_far1, u_use_ras1, u_use_itt1, u_hi_lt1, u_hi_eq1;
      logic [17:0]          u_hi18_1;
      logic [19:0]          u_bpc_lo20_1;
      logic [HSYM_W-1:0]    u_hi_fold1, u_raw_fold1, u_hpc1, u_htgt1;

      // Slot 0 (always cond)
      u_is_car0   = (ftb0_pay.s0.offset == 4'd0) && ftb0_pay.carried;
      u_in_rng[0] = ftb0_hit && ftb0_pay.s0.valid && ftb0_pre.off_in_rng[0] &&
                    (u_is_car0 ? s0_car_ok : s0_bnd_nz);
      u_hi_sel0   = ftb0_pre.carry0[1] ? s0_base_hi_m1
                  : (ftb0_pre.carry0[0] ? s0_base_hi_p1 : s0_base_hi);
      u_sum12_0   = s0_base_lo + ftb0_pay.s0.off12 + (u_is_car0 ? 12'hfff : {8'd0, ftb0_pay.s0.offset});
      u_next0     = sv39_unpack({u_hi_sel0, u_sum12_0});
      u_fhi0      = ftb0_pre.carry0[1] ? (u_is_car0 ? s0_pc_him1_m2 : s0_pc_him1_off[ftb0_pay.s0.offset])
                  : (ftb0_pre.carry0[0] ? (u_is_car0 ? s0_pc_hip1_m2 : s0_pc_hip1_off[ftb0_pay.s0.offset])
                                        : (u_is_car0 ? s0_pc_hi0_m2  : s0_pc_hi0_off[ftb0_pay.s0.offset]));
      u_hb0       = ftb0_pre.f_lo0 ^ u_fhi0;
      u_bwd[0]    = (u_hi_sel0[25] == (u_is_car0 ? s0_pc_m2[38] : s0_pc_off[ftb0_pay.s0.offset][38]))
                    ? ftb0_pay.s0.off12[11] : !u_hi_sel0[25];
      u_cond[0]   = u_in_rng[0];
      u_dir[0]    = ah_src_v ? (ftb0_pay.s0.bias ? s0_ah_p1[ftb0_pay.s0.orig_slot] : s0_ah_p0[ftb0_pay.s0.orig_slot])
                             : ftb0_pay.s0.bias;
      u_tk[0]     = u_in_rng[0] && u_dir[0];

      // Slot 1 (tail when orig_slot == 3, else 2nd cond slot with off12 in tgt20[11:0])
      u_s1_is_tail = (ftb0_pay.s1.orig_slot == 2'd3);
      u_is_car1    = (ftb0_pay.s1.offset == 4'd0) && ftb0_pay.carried;
      u_in_rng[1]  = ftb0_hit && ftb0_pay.s1.valid && ftb0_pre.off_in_rng[1] &&
                     (u_is_car1 ? s0_car_ok : s0_bnd_nz);

      // Cond view of Slot 1
      u_hi_sel1c  = ftb0_pre.carry1[1] ? s0_base_hi_m1
                  : (ftb0_pre.carry1[0] ? s0_base_hi_p1 : s0_base_hi);
      u_sum12_1c  = s0_base_lo + ftb0_pay.s1.tgt20[11:0] + (u_is_car1 ? 12'hfff : {8'd0, ftb0_pay.s1.offset});
      u_next1_c   = sv39_unpack({u_hi_sel1c, u_sum12_1c});
      u_fhi1c     = ftb0_pre.carry1[1] ? (u_is_car1 ? s0_pc_him1_m2 : s0_pc_him1_off[ftb0_pay.s1.offset])
                  : (ftb0_pre.carry1[0] ? (u_is_car1 ? s0_pc_hip1_m2 : s0_pc_hip1_off[ftb0_pay.s1.offset])
                                        : (u_is_car1 ? s0_pc_hi0_m2  : s0_pc_hi0_off[ftb0_pay.s1.offset]));
      u_hb1_c     = ftb0_pre.f_lo1 ^ u_fhi1c;
      u_bwd1_c    = (u_hi_sel1c[25] == (u_is_car1 ? s0_pc_m2[38] : s0_pc_off[ftb0_pay.s1.offset][38]))
                    ? ftb0_pay.s1.tgt20[11] : !u_hi_sel1c[25];

      // Tail view of Slot 1
      u_use_far1   = ftb0_pay.s1.is_far && far_hi.valid[ftb0_pay.s1.far_idx];
      u_hi18_1     = u_use_far1 ? far_hi.hi18[ftb0_pay.s1.far_idx] : s0_base_va[FTB_VA_BITS-1:20];
      u_hi_fold1   = u_use_far1 ? far_hi.fold[ftb0_pay.s1.far_idx] : s0_hsym_s3_hi;
      u_raw_fold1  = ftb0_pre.f_lo1 ^ u_hi_fold1;
      u_use_ras1   = (ftb0_pay.s1.br_type == BR_RET) && s0_ras_nonempty;
      u_use_itt1   = !u_use_ras1 && ftb_br_ind(ftb0_pay.s1.br_type) && s0_itt_hit;
      u_hpc1       = u_is_car1 ? s0_hsym_pc_m2 : s0_hsym_pc_off[ftb0_pay.s1.offset];
      u_htgt1      = u_use_ras1 ? s0_hsym_tgt_ras : (u_use_itt1 ? s0_hsym_tgt_itt : u_raw_fold1);
      u_next1_t    = u_use_ras1 ? s0_ras_top : (u_use_itt1 ? s0_itt_tgt : sv39_unpack({u_hi18_1, ftb0_pay.s1.tgt20}));
      u_hb1_t      = u_hpc1 ^ u_htgt1;
      u_bpc_lo20_1 = u_is_car1 ? s0_pc_m2[20:1] : s0_pc_off[ftb0_pay.s1.offset][20:1];
      if (u_is_car1 && s0_m2_wrap) begin
        u_hi_lt1 = u_use_far1 ? s0_far_ltm[ftb0_pay.s1.far_idx] : s0_bhi_lt_m1;
        u_hi_eq1 = u_use_far1 ? s0_far_eqm[ftb0_pay.s1.far_idx] : 1'b0;
      end else if (!u_is_car1 && s0_off_wrap[ftb0_pay.s1.offset]) begin
        u_hi_lt1 = u_use_far1 ? s0_far_ltp[ftb0_pay.s1.far_idx] : s0_bhi_lt_p1;
        u_hi_eq1 = u_use_far1 ? s0_far_eqp[ftb0_pay.s1.far_idx] : 1'b0;
      end else begin
        u_hi_lt1 = u_use_far1 ? s0_far_lt0[ftb0_pay.s1.far_idx] : 1'b0;
        u_hi_eq1 = u_use_far1 ? s0_far_eq0[ftb0_pay.s1.far_idx] : 1'b1;
      end
      u_bwd1_t    = u_hi_lt1 || (u_hi_eq1 && (ftb0_pay.s1.tgt20 < u_bpc_lo20_1));

      u_next1     = u_s1_is_tail ? u_next1_t : u_next1_c;
      u_hb1       = u_s1_is_tail ? u_hb1_t   : u_hb1_c;
      u_bwd[1]    = u_s1_is_tail ? u_bwd1_t  : u_bwd1_c;
      u_ty1       = u_s1_is_tail ? ftb0_pay.s1.br_type : BR_DIRECT;
      u_cond[1]   = u_in_rng[1] && (!u_s1_is_tail || (ftb0_pay.s1.br_type == BR_DIRECT));
      u_dir[1]    = ah_src_v ? (ftb0_pay.s1.bias ? s0_ah_p1[ftb0_pay.s1.orig_slot] : s0_ah_p0[ftb0_pay.s1.orig_slot])
                             : ftb0_pay.s1.bias;
      u_tk[1]     = u_in_rng[1] && ((!u_s1_is_tail || (ftb0_pay.s1.br_type == BR_DIRECT)) ? u_dir[1] : 1'b1);
      u_s1_rop    = ftb_br_call(ftb0_pay.s1.br_type) ? 2'd1 : ((ftb0_pay.s1.br_type == BR_RET) ? 2'd2 : 2'd0);
      u_s1_rval   = u_is_car1 ? (ftb0_pay.s1.is_rvc ? s0_ras_m2_rvc : s0_ras_m2_32)
                              : (ftb0_pay.s1.is_rvc ? s0_ras_rvc[ftb0_pay.s1.offset] : s0_ras_32[ftb0_pay.s1.offset]);
      u_s1_rfold  = u_is_car1 ? (ftb0_pay.s1.is_rvc ? s0_ras_m2_rvc_f : s0_ras_m2_32_f)
                              : (ftb0_pay.s1.is_rvc ? s0_ras_rvc_f[ftb0_pay.s1.offset]
                                                    : s0_ras_32_f[ftb0_pay.s1.offset]);

      // 2-slot order via 1-bit ftb0_pre.s1_before_s0
      u_ord_tk    = ftb0_pre.s1_before_s0 ? {u_tk[0],   u_tk[1]}   : {u_tk[1],   u_tk[0]};
      u_ord_cond  = ftb0_pre.s1_before_s0 ? {u_cond[0], u_cond[1]} : {u_cond[1], u_cond[0]};
      u_ord_bwd   = ftb0_pre.s1_before_s0 ? {u_bwd[0],  u_bwd[1]}  : {u_bwd[1],  u_bwd[0]};

      u_win[0]    = ftb0_pre.s1_before_s0 ? (!u_tk[1] && u_tk[0]) : u_tk[0];
      u_win[1]    = ftb0_pre.s1_before_s0 ? u_tk[1]               : (!u_tk[0] && u_tk[1]);

      ue0         = u_ord_cond[0];
      ue1         = u_ord_cond[1] && !(u_ord_tk[0] && ftb0_pre.off_neq);
      hist_u      = '0;
      hist_u.dirs = {2'b00, (ue0 && ue1) ? u_ord_tk[1]  : 1'b0, ue0 ? u_ord_tk[0]  : (ue1 ? u_ord_tk[1]  : 1'b0)};
      hist_u.bwd  = {2'b00, (ue0 && ue1) ? u_ord_bwd[1] : 1'b0, ue0 ? u_ord_bwd[0] : (ue1 ? u_ord_bwd[1] : 1'b0)};
      hist_u.n    = {1'b0, (ue0 && ue1), (ue0 ^ ue1)};
      begin
        logic u_after0, u_after1;
        u_after0      =  ftb0_pre.s1_before_s0 && ftb0_pre.off_neq && u_tk[1];
        u_after1      = !ftb0_pre.s1_before_s0 && ftb0_pre.off_neq && u_tk[0];
        u_imli_bwd_nt = (u_cond[0] && !u_tk[0] && !u_after0 && u_bwd[0]) ||
                        (u_cond[1] && !u_tk[1] && !u_after1 && u_bwd[1]);
        u_imli_bwd_tk = (u_cond[0] &&  u_tk[0] && !u_after0 && u_bwd[0]) ||
                        (u_cond[1] &&  u_tk[1] && !u_after1 && u_bwd[1]);
      end

      g0_u         = '0;
      g0_u.hit     = ftb0_hit;
      g0_u.taken   = |u_tk;
      g0_u.next    = u_win[0] ? u_next0 : (u_win[1] ? u_next1 : s0_bnd);
      g0_u.slot    = u_win[0] ? UB_SLOT_W'(ftb0_pay.s0.offset)
                              : (u_win[1] ? UB_SLOT_W'(ftb0_pay.s1.offset) : '0);
      g0_u.ty      = u_win[0] ? BR_DIRECT : (u_win[1] ? u_ty1 : BR_NONCTL);
      g0_u.hbits   = u_win[0] ? u_hb0     : (u_win[1] ? u_hb1 : '0);
      g0_u.carried = u_win[0] ? u_is_car0 : (u_win[1] ? u_is_car1 : 1'b0);
      g0_u.rvc     = (u_win[1] && u_s1_is_tail) ? ftb0_pay.s1.is_rvc : 1'b0;
      g0_u.ras_op  = (u_win[1] && u_s1_is_tail) ? u_s1_rop : 2'd0;
      g0_u.ras_val = u_s1_rval;
    end

    // ---- Path A: Pure-FF AFTB 8w parallel BTB-X decode + static off_bef/off_gt/rk_hit (0 4x4 sort!) ----
    begin
      logic [3:0]             a_off      [FTB_SLOTS];
      logic [2:0]             a_ty       [FTB_SLOTS];
      logic [XLEN_BITS-1:0]   a_next     [FTB_SLOTS];
      logic [HSYM_W-1:0]      a_hb       [FTB_SLOTS];
      logic [1:0]             a_s3_rop;
      logic [XLEN_BITS-1:0]   a_s3_rval;
      logic                   a_s3_rvc;
      logic [FTB_SLOTS-1:0]   a_cond, a_bwd, a_after_win, a_elig;
      logic [FTB_SLOTS-1:0]   a_off_bef [FTB_SLOTS];
      logic [FTB_SLOTS-1:0]   a_off_gt  [FTB_SLOTS];
      logic [FTB_SLOTS-1:0]   a_rk_hit  [FTB_SLOTS];

      for (int k = 0; k < 3; k++) begin
        btbx_cond_slot_t        ck;
        logic                   is_car_k, dir_k;
        logic [13:0]            slot_delta, sum14;
        logic [25:0]            hi_sel;
        logic [FTB_VA_BITS-1:0] tgt_va_k;
        logic [HSYM_W-1:0]      f_lo_a, f_lo_b, f_hi_pc;

        ck           = aftb_pay.cs[k];
        is_car_k     = (ck.offset == 4'd0) && aftb_pay.carried;
        a0_in_rng[k] = ck.valid && (is_car_k ? s0_car_ok : ({1'b0, ck.offset} < s0_nslots));
        slot_delta   = is_car_k ? 14'h3fff : {10'd0, ck.offset};
        sum14        = {2'b00, s0_base_lo} + {{2{ck.off12[11]}}, ck.off12} + slot_delta;
        hi_sel       = sum14[13] ? s0_base_hi_m1 : (sum14[12] ? s0_base_hi_p1 : s0_base_hi);
        tgt_va_k     = {hi_sel, sum14[11:0]};
        f_lo_a       = sum14[2:0] ^ sum14[5:3];
        f_lo_b       = sum14[8:6] ^ sum14[11:9];
        f_hi_pc      = sum14[13] ? (is_car_k ? s0_pc_him1_m2 : s0_pc_him1_off[ck.offset])
                                 : (sum14[12] ? (is_car_k ? s0_pc_hip1_m2 : s0_pc_hip1_off[ck.offset])
                                              : (is_car_k ? s0_pc_hi0_m2  : s0_pc_hi0_off[ck.offset]));
        a_off[k]      = ck.offset;
        a_ty[k]       = BR_DIRECT;
        a_next[k]     = sv39_unpack(tgt_va_k);
        a_hb[k]       = f_lo_a ^ f_lo_b ^ f_hi_pc;
        a_cond[k]     = a0_in_rng[k];
        a_bwd[k]      = (hi_sel[25] == (is_car_k ? s0_pc_m2[38] : s0_pc_off[ck.offset][38]))
                        ? ck.off12[11] : !hi_sel[25];
        dir_k         = ah_src_v ? (ck.ctr[1] ? s0_ah_p1[k] : s0_ah_p0[k]) : ck.ctr[1];
        a0_slot_tk[k] = a0_in_rng[k] && dir_k;
      end

      begin
        btbx_tail_slot_t        tk;
        logic                   is_car_3, use_far_3, use_ras_3, use_itt_3, dir_3, hi_lt_3, hi_eq_3;
        logic [17:0]            hi18_3;
        logic [19:0]            bpc_lo20_3;
        logic [HSYM_W-1:0]      hi_fold_3, raw_tgt_fold_3, hsym_pc_3, hsym_tgt_3;
        logic [FTB_VA_BITS-1:0] raw_tgt_va_3;

        tk             = aftb_pay.ts;
        is_car_3       = (tk.offset == 4'd0) && aftb_pay.carried;
        a0_in_rng[3]   = tk.valid && (is_car_3 ? s0_car_ok : ({1'b0, tk.offset} < s0_nslots));
        use_far_3      = tk.is_far && far_hi.valid[tk.far_idx];
        hi18_3         = use_far_3 ? far_hi.hi18[tk.far_idx] : s0_base_va[FTB_VA_BITS-1:20];
        hi_fold_3      = use_far_3 ? far_hi.fold[tk.far_idx] : s0_hsym_s3_hi;
        raw_tgt_va_3   = {hi18_3, tk.tgt20};
        raw_tgt_fold_3 = fold3_tgt20(tk.tgt20) ^ hi_fold_3;
        use_ras_3      = (tk.br_type == BR_RET) && s0_ras_nonempty;
        use_itt_3      = !use_ras_3 && ftb_br_ind(tk.br_type) && s0_itt_hit;
        hsym_pc_3      = is_car_3 ? s0_hsym_pc_m2 : s0_hsym_pc_off[tk.offset];
        hsym_tgt_3     = use_ras_3 ? s0_hsym_tgt_ras : (use_itt_3 ? s0_hsym_tgt_itt : raw_tgt_fold_3);
        a_off[3]       = tk.offset;
        a_ty[3]        = tk.br_type;
        a_next[3]      = use_ras_3 ? s0_ras_top : (use_itt_3 ? s0_itt_tgt : sv39_unpack(raw_tgt_va_3));
        a_hb[3]        = hsym_pc_3 ^ hsym_tgt_3;
        a_cond[3]      = a0_in_rng[3] && (tk.br_type == BR_DIRECT);
        bpc_lo20_3     = is_car_3 ? s0_pc_m2[20:1] : s0_pc_off[tk.offset][20:1];
        if (is_car_3 && s0_m2_wrap) begin
          hi_lt_3 = use_far_3 ? s0_far_ltm[tk.far_idx] : s0_bhi_lt_m1;
          hi_eq_3 = use_far_3 ? s0_far_eqm[tk.far_idx] : 1'b0;
        end else if (!is_car_3 && s0_off_wrap[tk.offset]) begin
          hi_lt_3 = use_far_3 ? s0_far_ltp[tk.far_idx] : s0_bhi_lt_p1;
          hi_eq_3 = use_far_3 ? s0_far_eqp[tk.far_idx] : 1'b0;
        end else begin
          hi_lt_3 = use_far_3 ? s0_far_lt0[tk.far_idx] : 1'b0;
          hi_eq_3 = use_far_3 ? s0_far_eq0[tk.far_idx] : 1'b1;
        end
        a_bwd[3]      = hi_lt_3 || (hi_eq_3 && (tk.tgt20 < bpc_lo20_3));
        a_s3_rop      = ftb_br_call(tk.br_type) ? 2'd1 : ((tk.br_type == BR_RET) ? 2'd2 : 2'd0);
        a_s3_rval     = is_car_3 ? (tk.is_rvc ? s0_ras_m2_rvc : s0_ras_m2_32)
                                 : (tk.is_rvc ? s0_ras_rvc[tk.offset] : s0_ras_32[tk.offset]);
        a_s3_rfold    = is_car_3 ? (tk.is_rvc ? s0_ras_m2_rvc_f : s0_ras_m2_32_f)
                                 : (tk.is_rvc ? s0_ras_rvc_f[tk.offset] : s0_ras_32_f[tk.offset]);
        a_s3_rvc      = tk.is_rvc;
        dir_3         = ah_src_v ? (tk.ctr[1] ? s0_ah_p1[3] : s0_ah_p0[3]) : tk.ctr[1];
        a0_slot_tk[3] = a0_in_rng[3] && ((tk.br_type == BR_DIRECT) ? dir_3 : 1'b1);
      end

      // Static t=0 pairwise offset matrices & conditional rank (0 4x4 sort, 0 a_ord 4:1 muxes!)
      for (int k = 0; k < FTB_SLOTS; k++) begin
        a_off_bef[k] = '0;
        a_off_gt[k]  = '0;
      end
      for (int j = 0; j < FTB_SLOTS; j++) begin
        for (int k = j + 1; k < FTB_SLOTS; k++) begin
          logic lt_jk, eq_jk;
          lt_jk           = (a_off[j] <  a_off[k]);
          eq_jk           = (a_off[j] == a_off[k]);
          a_off_bef[k][j] =  lt_jk || eq_jk;
          a_off_bef[j][k] = !lt_jk && !eq_jk;
          a_off_gt[k][j]  =  lt_jk;
          a_off_gt[j][k]  = !lt_jk && !eq_jk;
        end
      end
      for (int r = 0; r < FTB_SLOTS; r++) a_rk_hit[r] = '0;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        logic [FTB_SLOTS-1:0] pre_a;
        logic [1:0]           rk_a;
        pre_a = a_cond & a_off_bef[k];
        rk_a  = {1'b0, pre_a[0]} + {1'b0, pre_a[1]} + {1'b0, pre_a[2]} + {1'b0, pre_a[3]};
        for (int r = 0; r < FTB_SLOTS; r++)
          a_rk_hit[r][k] = a_cond[k] && (rk_a == 2'(r));
      end

      for (int k = 0; k < FTB_SLOTS; k++) begin
        a0_win[k]      = a0_slot_tk[k] && !(|(a0_slot_tk & a_off_bef[k]));
        a_after_win[k] = |(a0_slot_tk & a_off_gt[k]);
        a_elig[k]      = a_cond[k] && !a_after_win[k];
      end

      a_imli_bwd_nt = |(a_elig & ~a0_slot_tk & a_bwd);
      a_imli_bwd_tk = |(a_elig &  a0_slot_tk & a_bwd);

      hist_a = '0;
      for (int r = 0; r < FTB_SLOTS; r++) begin
        hist_a.dirs[r] = |(a_rk_hit[r] & ~a_after_win & a0_slot_tk);
        hist_a.bwd[r]  = |(a_rk_hit[r] & ~a_after_win & a_bwd);
      end
      hist_a.n = eval_popcnt4(a_elig);

      g0_a         = '0;
      g0_a.hit     = 1'b1;
      g0_a.taken   = |a0_slot_tk;
      g0_a.next    = s0_bnd;
      g0_a.ty      = BR_NONCTL;
      g0_a.rvc     = a0_win[3] ? a_s3_rvc : 1'b0;
      g0_a.ras_op  = a0_win[3] ? a_s3_rop : 2'd0;
      g0_a.ras_val = a_s3_rval;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        if (a0_win[k]) begin
          g0_a.slot    = UB_SLOT_W'(a_off[k]);
          g0_a.ty      = a_ty[k];
          g0_a.next    = a_next[k];
          g0_a.hbits   = a_hb[k];
          g0_a.carried = (a_off[k] == 4'd0) && aftb_pay.carried;
        end
      end
    end

    // ---- Path AAT: Pure-FF 75-bit Seznec AaT/AaN prediction for cold B0 (!ah_src_v) ----
    begin
      logic       aat_is_car, aat_use_ras;
      logic [3:0] aat_act;
      aat_hit     = !ah_src_v && s0_aat_src.valid && (s0_aat_src.base_tag == aat_base_tag(s0_base));
      aat_is_car  = (s0_aat_src.slot == 4'd0) && s0_aat_src.carried;
      aat_use_ras = (s0_aat_src.ty == BR_RET) && s0_ras_nonempty;
      hist_aat    = s0_aat_src.blk_hist;
      aat_act     = {hist_aat.n[2], hist_aat.n[2] || (hist_aat.n[1] && hist_aat.n[0]),
                     hist_aat.n[2] || hist_aat.n[1], |hist_aat.n};
      aat_imli_bwd_nt = |(aat_act & hist_aat.bwd & ~hist_aat.dirs);
      aat_imli_bwd_tk = |(aat_act & hist_aat.bwd &  hist_aat.dirs);
      g0_aat         = '0;
      g0_aat.hit     = 1'b1;
      g0_aat.taken   = s0_aat_src.taken;
      g0_aat.slot    = s0_aat_src.slot;
      g0_aat.ty      = s0_aat_src.ty;
      g0_aat.rvc     = s0_aat_src.rvc;
      g0_aat.carried = s0_aat_src.carried;
      aat_rfold      = '0;
      if (!s0_aat_src.taken) begin
        g0_aat.next = s0_bnd;
      end else if (aat_use_ras) begin
        g0_aat.next   = s0_ras_top;
        g0_aat.hbits  = s0_aat_src.pc_hbits ^ s0_hsym_tgt_ras;
        g0_aat.ras_op = 2'd2;
      end else begin
        g0_aat.next    = sv39_unpack(s0_aat_src.next);
        g0_aat.hbits   = s0_aat_src.hbits;
        g0_aat.ras_op  = ftb_br_call(s0_aat_src.ty) ? 2'd1 : ((s0_aat_src.ty == BR_RET) ? 2'd2 : 2'd0);
        g0_aat.ras_val = ftb_br_call(s0_aat_src.ty)
                         ? (aat_is_car ? (s0_aat_src.rvc ? s0_ras_m2_rvc : s0_ras_m2_32)
                                       : (s0_aat_src.rvc ? s0_ras_rvc[s0_aat_src.slot] : s0_ras_32[s0_aat_src.slot]))
                         : '0;
        aat_rfold      = ftb_br_call(s0_aat_src.ty)
                         ? (aat_is_car ? (s0_aat_src.rvc ? s0_ras_m2_rvc_f : s0_ras_m2_32_f)
                                       : (s0_aat_src.rvc ? s0_ras_rvc_f[s0_aat_src.slot]
                                                         : s0_ras_32_f[s0_aat_src.slot]))
                         : '0;
      end
    end

    // Single final mux: aftb_hit & aat_hit are mutually exclusive and both arrive much earlier than u_ftb0/Path U;
    // placing Path U (g0_u / hist_u) at the outer 2:1 mux guarantees 0 ps added delay on normal S0 critical path!
    begin
      logic         use_non_u;
      pred_t        g0_non_u;
      sc_blk_hist_t hist_non_u;
      logic [HSYM_W-1:0] rfold_non_u;
      logic         imli_nt_non_u, imli_tk_non_u;
      use_non_u     = aftb_hit || aat_hit;
      g0_non_u      = aftb_hit ? g0_a            : g0_aat;
      hist_non_u    = aftb_hit ? hist_a          : hist_aat;
      rfold_non_u   = aftb_hit ? a_s3_rfold      : aat_rfold;
      imli_nt_non_u = aftb_hit ? a_imli_bwd_nt   : aat_imli_bwd_nt;
      imli_tk_non_u = aftb_hit ? a_imli_bwd_tk   : aat_imli_bwd_tk;
      g0             = use_non_u ? g0_non_u      : g0_u;
      s0_blk_hist    = use_non_u ? hist_non_u    : hist_u;
      g0_r_fold      = use_non_u ? rfold_non_u   : u_s1_rfold;
      s0_imli_bwd_nt = use_non_u ? imli_nt_non_u : u_imli_bwd_nt;
      s0_imli_bwd_tk = use_non_u ? imli_tk_non_u : u_imli_bwd_tk;
    end
    s0_aat_used = aat_hit;
    ah_hit      = g0.hit && ah_src_v;
  end

  // ---- S2 Stage 1: self0 A0-reuse eval IN PARALLEL with u_ftb1 SRAM read ----
  logic                 eff_ah_v;
  ah_dir_itt_t          eff_di;
  ah_pred_meta_t        base_ah_meta;
  logic [FTB_SLOTS-1:0] eff_p0, eff_p1, eff_a0, eff_a1;

  always_comb begin
    logic                                s2_ua_le;
    logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] s0_rf_ex_tag;
    itt_ix_t                             s0_rf_itt_ix;
    ah_dir_itt_t                         self0_di;
    ah_pred_meta_t                       self0_meta;
    eval_tage_sel_t                      sl_sel;
    ftb_itt_sel_t                        self0_itt;
    logic [FTB_SLOTS-1:0]                self0_p0, self0_p1, self0_a0, self0_a1;
    logic [FTB_SLOTS-1:0]                r1_p0, r1_p1, r1_a0, r1_a1;

    s2_ah_self0  = !r1_q.ah_v && self0_v_q;
    s2_ua_le     = (ah_use_alt[{r1_q.base[6:3], 2'b00} +: 4] <= FTB_USE_ALT_THR);
    // In self0, wk === wc === s2_w so (wc ^ wk) cancels to 0! Balanced 2-level XOR!
    for (int t = 0; t < EX_TN; t++) begin
      s0_rf_ex_tag[t] = (r1_q.base[22:12] ^ 11'h555) ^
                        (r1_q.ck.h.ex_fh[1][t][10:0] ^ {r1_q.ck.h.ex_fh[2][t][9:0], 1'b0});
    end
    s0_rf_itt_ix = '0;
    for (int k = 0; k < NITT; k++) begin
      s0_rf_itt_ix.tag[k] = (r1_q.base[20:11] ^ 10'h2aa) ^
                            (r1_q.ck.h.ex_fh[1][ITT_EX_MAP[k]][9:0] ^
                             {r1_q.ck.h.ex_fh[2][ITT_EX_MAP[k]][8:0], 1'b0});
    end

    sl_sel     = '0;
    self0_itt  = '0;
    self0_di   = '0;
    self0_meta = '0;
    self0_p0   = '0;
    self0_p1   = 4'b1111;
    self0_a0   = '0;
    self0_a1   = 4'b1111;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      self0_di.s[k].pcpn         = 4'(EX_TN);
      self0_meta.ex_tage[k].pcpn = 4'(EX_TN);
    end
    if (s2_ah_self0) begin
      self0_di.valid = 1'b1;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_sel = eval_ex_tage_select(
          s0_rf_ex_tag,
          s2_ua_le,
          self0_raw_q.ex_tage_raw[((k & 1) != 0) ? 1'b1 : 1'b0],
          (k >= EX_TAGE_SLOTS) ? 1'b1 : 1'b0
        );
        self0_di.s[k]         = sl_sel.st;
        self0_meta.ex_tage[k] = sl_sel.meta;
        self0_p0[k]           = sl_sel.p0;
        self0_p1[k]           = sl_sel.p1;
        self0_a0[k]           = sl_sel.st.alt_is_tagged ? sl_sel.st.alt_dir : 1'b0;
        self0_a1[k]           = sl_sel.st.alt_is_tagged ? sl_sel.st.alt_dir : 1'b1;
      end
      self0_itt        = ftb_itt_select(s0_rf_itt_ix, self0_raw_q.itt_raw);
      self0_di.itt_hit = self0_itt.hit;
      self0_di.itt_tgt = sv39_pack(self0_itt.target);
      self0_meta.itt   = ftb_itt_meta(s0_rf_itt_ix, self0_raw_q.itt_raw);
    end

    for (int k = 0; k < FTB_SLOTS; k++) begin
      ah_slot_tage_t ts;
      ts       = r1_q.ah_dir_itt.s[k];
      r1_a0[k] = ts.alt_is_tagged ? ts.alt_dir : 1'b0;
      r1_a1[k] = ts.alt_is_tagged ? ts.alt_dir : 1'b1;
      r1_p0[k] = (ts.pcpn >= 4'(EX_TN)) ? 1'b0 : (ts.use_alt ? r1_a0[k] : ts.prov_dir);
      r1_p1[k] = (ts.pcpn >= 4'(EX_TN)) ? 1'b1 : (ts.use_alt ? r1_a1[k] : ts.prov_dir);
    end

    eff_ah_v     = r1_q.ah_v || s2_ah_self0;
    eff_di       = s2_ah_self0 ? self0_di : r1_q.ah_dir_itt;
    base_ah_meta = s2_ah_self0 ? self0_meta : r1_ah_meta_q;
    eff_p0       = s2_ah_self0 ? self0_p0 : r1_p0;
    eff_p1       = s2_ah_self0 ? self0_p1 : r1_p1;
    eff_a0       = s2_ah_self0 ? self0_a0 : r1_a0;
    eff_a1       = s2_ah_self0 ? self0_a1 : r1_a1;
  end

  // ---- S2 Stage 2: T=0 pre-folded base_hi+-1 + parallel BTB-X slot decode & Cut A2 diff ----
  logic [XLEN_BITS-1:0] s2_bnd;
  logic [4:0]           s2_nslots;
  logic [FTB_SLOTS-1:0] s2_in_rng, s2_diff_slot;
  logic                 s2_diff_ft, s2_itt_hit;
  logic [3:0]           s2_slot_off    [FTB_SLOTS];
  logic [2:0]           s2_slot_ty     [FTB_SLOTS];
  logic [XLEN_BITS-1:0] s2_slot_next   [FTB_SLOTS];
  logic [HSYM_W-1:0]    s2_slot_hbits  [FTB_SLOTS];
  logic [1:0]           s2_slot3_ras_op;
  logic [XLEN_BITS-1:0] s2_slot3_ras_val;
  logic                 s2_slot3_rvc;
  logic [FTB_SLOTS-1:0] s2_slot_is_bwd;

  always_comb begin
    logic                   s2_bnd_nz, s2_car_ok;
    logic [5:0]             s2_diff6;
    logic [FTB_VA_BITS-1:0] s2_base_va;
    logic [11:0]            s2_base_lo;
    logic [25:0]            s2_base_hi, s2_base_hi_p1, s2_base_hi_m1;
    logic [HSYM_W-1:0]      s2_hsym_hi_0, s2_hsym_hi_p1, s2_hsym_hi_m1, s2_hsym_s3_hi;
    logic [XLEN_BITS-1:0]   s2_itt_tgt, s2_ras_top_u;
    logic                   s2_ras_ne;
    logic [XLEN_BITS-1:0]   s2_pc_m2;
    logic [XLEN_BITS-1:0]   s2_pc_off       [NLANE];
    logic [HSYM_W-1:0]      s2_hsym_pc_m2;
    logic [HSYM_W-1:0]      s2_hsym_pc_off  [NLANE];
    logic [XLEN_BITS-1:0]   s2_ras_m2_rvc, s2_ras_m2_32;
    logic [XLEN_BITS-1:0]   s2_ras_rvc      [NLANE];
    logic [XLEN_BITS-1:0]   s2_ras_32       [NLANE];
    logic                   g_ras_eq_m2_rvc, g_ras_eq_m2_32;
    logic [NLANE-1:0]       g_ras_eq_rvc, g_ras_eq_32;
    logic [FTB_VA_BITS-1:0] g_next_va38;
    logic                   g_next_canon, g_next_eq_ras, g_next_eq_itt;
    logic [HSYM_W-1:0]      s2_hsym_tgt_ras, s2_hsym_tgt_itt;
    pred_t                  s2_ft_pred;

    // Wave 6 W6-D fast nslots/bnd_nz applied to S2 (cuts ~150 ps off s2_in_rng -> bpu_aat_s2 & bpu_s2_late_eval!)
    s2_bnd          = block_bnd(r1_q.base);
    s2_bnd_nz       = (r1_q.base[XLEN_BITS-1:5] != {(XLEN_BITS-5){1'b1}});
    s2_diff6        = (&r1_q.base[11:5]) ? (6'd0 - r1_q.base[5:0]) : 6'd32;
    s2_nslots       = s2_bnd_nz ? ((&r1_q.base[11:5]) ? 5'((s2_diff6 + 6'd1) >> 1) : 5'd16) : 5'd0;
    s2_car_ok       = s2_bnd_nz && (|r1_q.base[XLEN_BITS-1:1]);
    s2_base_va      = sv39_pack(r1_q.base);
    s2_base_lo      = s2_base_va[11:0];
    s2_base_hi      = s2_base_va[FTB_VA_BITS-1:12];
    s2_base_hi_p1   = s2_base_hi + 26'd1;
    s2_base_hi_m1   = s2_base_hi - 26'd1;
    s2_hsym_hi_0    = fold3_hi20(s2_base_hi[19:0]);
    s2_hsym_hi_p1   = fold3_hi20(s2_base_hi_p1[19:0]);
    s2_hsym_hi_m1   = fold3_hi20(s2_base_hi_m1[19:0]);
    s2_hsym_s3_hi   = fold3_hi12(s2_base_va[31:20]);

    s2_ras_ne       = (r1_q.ck.r.cnt != '0);
    s2_itt_hit      = eff_ah_v && eff_di.itt_hit;
    s2_itt_tgt      = sv39_unpack(eff_di.itt_tgt);
    s2_ras_top_u    = sv39_unpack(r1_q.ck.r.top);

    s2_pc_m2        = r1_q.base - XLEN_BITS'(SLOT_BYTES);
    s2_hsym_pc_m2   = hsym_pc_part(s2_pc_m2);
    s2_ras_m2_rvc   = r1_q.base;
    s2_ras_m2_32    = r1_q.base + XLEN_BITS'(2);
    g_ras_eq_m2_rvc = (s2_ras_m2_rvc == r1_q.g.ras_val);
    g_ras_eq_m2_32  = (s2_ras_m2_32  == r1_q.g.ras_val);
    for (int i = 0; i < NLANE; i++) begin
      s2_pc_off[i]      = r1_q.base + XLEN_BITS'(i * SLOT_BYTES);
      s2_hsym_pc_off[i] = hsym_pc_part(s2_pc_off[i]);
      s2_ras_rvc[i]     = r1_q.base + XLEN_BITS'(i * SLOT_BYTES + 2);
      s2_ras_32[i]      = r1_q.base + XLEN_BITS'(i * SLOT_BYTES + 4);
      g_ras_eq_rvc[i]   = (s2_ras_rvc[i] == r1_q.g.ras_val);
      g_ras_eq_32[i]    = (s2_ras_32[i]  == r1_q.g.ras_val);
    end
    g_next_va38     = sv39_pack(r1_q.g.next);
    g_next_canon    = (r1_q.g.next == sv39_unpack(g_next_va38));
    g_next_eq_ras   = g_next_canon && (r1_q.ck.r.top == g_next_va38);
    g_next_eq_itt   = g_next_canon && (eff_di.itt_tgt == g_next_va38);
    s2_hsym_tgt_ras = fold3_u32(r1_q.ck.r.top[31:0]);
    s2_hsym_tgt_itt = fold3_u32(eff_di.itt_tgt[31:0]);

    s2_ft_pred      = '0;
    s2_ft_pred.hit  = s2_ftb_hit;
    s2_ft_pred.next = s2_bnd;
    s2_ft_pred.ty   = BR_NONCTL;
    s2_diff_ft      = pred_differs(s2_ft_pred, r1_q.g);

    // Slots 0..2 (BR_DIRECT only)
    for (int k = 0; k < 3; k++) begin
      /* verilator lint_off UNUSEDSIGNAL */
      btbx_cond_slot_t        ck;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                   is_car_k, next_eq_k;
      logic [13:0]            slot_delta, sum14;
      logic [25:0]            hi_sel;
      logic [FTB_VA_BITS-1:0] tgt_va_k;
      logic [HSYM_W-1:0]      hsym_pc_k, pc_hi0, pc_hip1, pc_him1, f_lo_a, f_lo_b, f_hi_pc, hbits_k;

      ck           = s2_ftb_ent.pay.cs[k];
      is_car_k     = (ck.offset == 4'd0) && s2_ftb_ent.pay.carried;
      s2_in_rng[k] = ck.valid && (is_car_k ? s2_car_ok : ({1'b0, ck.offset} < s2_nslots));

      slot_delta = is_car_k ? 14'h3fff : {10'd0, ck.offset};
      sum14      = {2'b00, s2_base_lo} + {{2{ck.off12[11]}}, ck.off12} + slot_delta;
      hi_sel     = sum14[13] ? s2_base_hi_m1 : (sum14[12] ? s2_base_hi_p1 : s2_base_hi);
      tgt_va_k   = {hi_sel, sum14[11:0]};

      hsym_pc_k  = is_car_k ? s2_hsym_pc_m2 : s2_hsym_pc_off[ck.offset];
      pc_hi0     = hsym_pc_k ^ s2_hsym_hi_0;
      pc_hip1    = hsym_pc_k ^ s2_hsym_hi_p1;
      pc_him1    = hsym_pc_k ^ s2_hsym_hi_m1;
      f_lo_a     = sum14[2:0] ^ sum14[5:3];
      f_lo_b     = sum14[8:6] ^ sum14[11:9];
      f_hi_pc    = sum14[13] ? pc_him1 : (sum14[12] ? pc_hip1 : pc_hi0);
      hbits_k    = f_lo_a ^ f_lo_b ^ f_hi_pc;

      next_eq_k        = g_next_canon && (tgt_va_k == g_next_va38);
      s2_slot_off[k]    = ck.offset;
      s2_slot_ty[k]     = BR_DIRECT;
      s2_slot_next[k]   = sv39_unpack(tgt_va_k);
      s2_slot_hbits[k]  = hbits_k;
      s2_slot_is_bwd[k] = (tgt_va_k[FTB_VA_BITS-1] == (is_car_k ? s2_pc_m2[38] : s2_pc_off[ck.offset][38]))
                          ? ck.off12[11] : !tgt_va_k[FTB_VA_BITS-1];
      s2_diff_slot[k]   = !next_eq_k || !r1_q.g.taken || (hbits_k != r1_q.g.hbits) || (r1_q.g.ras_op != 2'd0);
    end

    // Slot 3 (tail)
    begin
      /* verilator lint_off UNUSEDSIGNAL */
      btbx_tail_slot_t        tk;
      /* verilator lint_on UNUSEDSIGNAL */
      logic                   is_car_3, use_far_3, use_ras_3, use_itt_3, next_eq_3, ras_eq_3;
      logic [17:0]            hi18_3;
      logic [HSYM_W-1:0]      hi_fold_3, raw_tgt_fold_3, hsym_pc_3, hsym_tgt_3, hbits_3;
      logic [FTB_VA_BITS-1:0] raw_tgt_va_3;

      tk           = s2_ftb_ent.pay.ts;
      is_car_3     = (tk.offset == 4'd0) && s2_ftb_ent.pay.carried;
      s2_in_rng[3] = tk.valid && (is_car_3 ? s2_car_ok : ({1'b0, tk.offset} < s2_nslots));

      use_far_3      = tk.is_far && far_hi.valid[tk.far_idx];
      hi18_3         = use_far_3 ? far_hi.hi18[tk.far_idx] : s2_base_va[FTB_VA_BITS-1:20];
      hi_fold_3      = use_far_3 ? far_hi.fold[tk.far_idx] : s2_hsym_s3_hi;
      raw_tgt_va_3   = {hi18_3, tk.tgt20};
      raw_tgt_fold_3 = fold3_tgt20(tk.tgt20) ^ hi_fold_3;

      use_ras_3 = (tk.br_type == BR_RET) && s2_ras_ne;
      use_itt_3 = !use_ras_3 && ftb_br_ind(tk.br_type) && s2_itt_hit;

      hsym_pc_3        = is_car_3 ? s2_hsym_pc_m2 : s2_hsym_pc_off[tk.offset];
      hsym_tgt_3       = use_ras_3 ? s2_hsym_tgt_ras : (use_itt_3 ? s2_hsym_tgt_itt : raw_tgt_fold_3);
      hbits_3          = hsym_pc_3 ^ hsym_tgt_3;
      s2_slot3_ras_op  = ftb_br_call(tk.br_type) ? 2'd1 : ((tk.br_type == BR_RET) ? 2'd2 : 2'd0);
      s2_slot3_ras_val = is_car_3 ? (tk.is_rvc ? s2_ras_m2_rvc : s2_ras_m2_32)
                                  : (tk.is_rvc ? s2_ras_rvc[tk.offset] : s2_ras_32[tk.offset]);
      s2_slot3_rvc     = tk.is_rvc;
      ras_eq_3         = is_car_3 ? (tk.is_rvc ? g_ras_eq_m2_rvc : g_ras_eq_m2_32)
                                  : (tk.is_rvc ? g_ras_eq_rvc[tk.offset] : g_ras_eq_32[tk.offset]);
      next_eq_3        = use_ras_3 ? g_next_eq_ras
                                   : (use_itt_3 ? g_next_eq_itt : (g_next_canon && (raw_tgt_va_3 == g_next_va38)));

      s2_slot_off[3]    = tk.offset;
      s2_slot_ty[3]     = tk.br_type;
      s2_slot_next[3]   = use_ras_3 ? s2_ras_top_u : (use_itt_3 ? s2_itt_tgt : sv39_unpack(raw_tgt_va_3));
      s2_slot_hbits[3]  = hbits_3;
      s2_slot_is_bwd[3] = raw_tgt_va_3 < (is_car_3 ? s2_pc_m2[38:1] : s2_pc_off[tk.offset][38:1]);
      s2_diff_slot[3]   = !next_eq_3 || !r1_q.g.taken || (hbits_3 != r1_q.g.hbits) ||
                         (s2_slot3_ras_op != r1_q.g.ras_op) || ((s2_slot3_ras_op == 2'd1) && !ras_eq_3);
    end
  end

  // ---- S2 Stage 3: ctr dir resolve, static off_bef/off_gt/rk_hit winner & s2_blk_hist (0 4x4 sort!) ----
  logic [FTB_SLOTS-1:0] s2_slot_tk, s2_win_c;

  always_comb begin
    logic [FTB_SLOTS-1:0] s2_dirs, s2_win, s2_alt, s2_cond_rng, s2_after_win, s2_elig;
    logic [FTB_SLOTS-1:0] s2_off_bef [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] s2_off_gt  [FTB_SLOTS];
    logic [FTB_SLOTS-1:0] s2_rk_hit  [FTB_SLOTS];
    logic                 s2_found, sl_v_k, sl_cond_k;
    logic [1:0]           sl_ctr;

    sl_ctr       = '0; sl_v_k = 1'b0; sl_cond_k = 1'b0;
    s2_ftb1_meta = '{hit: s2_ftb_hit, way: s2_ftb_way, ent: s2_ftb_hit ? s2_ftb_ent : '0};
    s2_ah_meta   = base_ah_meta;
    s2_dirs      = '0; s2_alt = '0; s2_slot_tk = '0; s2_win = '0; s2_cond_rng = '0;

    if (s2_ftb_hit) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_v_k    = btbx_slot_valid(s2_ftb_ent.pay, FTB_SLOT_W'(k));
        sl_cond_k = btbx_slot_is_cond(s2_ftb_ent.pay, FTB_SLOT_W'(k));
        // Unoccupied FTB slots default to ctr=2 (weakly taken) in BpuFtb.h
        sl_ctr     = sl_v_k ? btbx_slot_ctr(s2_ftb_ent.pay, FTB_SLOT_W'(k)) : 2'd2;
        s2_dirs[k] = eff_ah_v ? (sl_ctr[1] ? eff_p1[k] : eff_p0[k]) : sl_ctr[1];
        s2_alt[k]  = eff_ah_v ? (sl_ctr[1] ? eff_a1[k] : eff_a0[k]) : sl_ctr[1];
        s2_ah_meta.ex_tage[k].base_cnt = sl_ctr;
        s2_ah_meta.ex_tage[k].alt      = s2_alt[k];
        s2_ah_meta.ex_tage[k].pred     = s2_dirs[k];
        if (s2_ah_meta.ex_tage[k].pcpn >= 4'(EX_TN))
          s2_ah_meta.ex_tage[k].prov_cnt = {1'b0, sl_ctr};
        s2_slot_tk[k]  = s2_in_rng[k] && (sl_cond_k ? s2_dirs[k] : 1'b1);
        s2_cond_rng[k] = s2_in_rng[k] && sl_cond_k;
      end
    end

    // Static t=0 pairwise offset matrices & conditional rank (runs in parallel with self0 eff_di!)
    for (int k = 0; k < FTB_SLOTS; k++) begin
      s2_off_bef[k] = '0;
      s2_off_gt[k]  = '0;
    end
    for (int j = 0; j < FTB_SLOTS; j++) begin
      for (int k = j + 1; k < FTB_SLOTS; k++) begin
        logic lt_jk, eq_jk;
        lt_jk            = (s2_slot_off[j] <  s2_slot_off[k]);
        eq_jk            = (s2_slot_off[j] == s2_slot_off[k]);
        s2_off_bef[k][j] =  lt_jk || eq_jk;
        s2_off_bef[j][k] = !lt_jk && !eq_jk;
        s2_off_gt[k][j]  =  lt_jk;
        s2_off_gt[j][k]  = !lt_jk && !eq_jk;
      end
    end
    for (int r = 0; r < FTB_SLOTS; r++) s2_rk_hit[r] = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      logic [FTB_SLOTS-1:0] pre_s2;
      logic [1:0]           rk_s2;
      pre_s2 = s2_cond_rng & s2_off_bef[k];
      rk_s2  = {1'b0, pre_s2[0]} + {1'b0, pre_s2[1]} + {1'b0, pre_s2[2]} + {1'b0, pre_s2[3]};
      for (int r = 0; r < FTB_SLOTS; r++)
        s2_rk_hit[r][k] = s2_cond_rng[k] && (rk_s2 == 2'(r));
    end

    for (int k = 0; k < FTB_SLOTS; k++) begin
      s2_win[k]       = s2_slot_tk[k] && !(|(s2_slot_tk & s2_off_bef[k]));
      s2_after_win[k] = |(s2_slot_tk & s2_off_gt[k]);
      s2_elig[k]      = s2_cond_rng[k] && !s2_after_win[k];
    end
    s2_win_c = s2_win;

    s2_imli_bwd_nt = |(s2_elig & ~s2_slot_tk & s2_slot_is_bwd);
    s2_imli_bwd_tk = |(s2_elig &  s2_slot_tk & s2_slot_is_bwd);

    s2_blk_hist = '0;
    for (int r = 0; r < FTB_SLOTS; r++) begin
      s2_blk_hist.dirs[r] = |(s2_rk_hit[r] & ~s2_after_win & s2_slot_tk);
      s2_blk_hist.bwd[r]  = |(s2_rk_hit[r] & ~s2_after_win & s2_slot_is_bwd);
    end
    s2_blk_hist.n = eval_popcnt4(s2_elig);

    s2_found    = |s2_slot_tk;
    fin_diff    = (|(s2_win & s2_diff_slot)) || (!s2_found && s2_diff_ft);
    fin         = '0;
    fin.hit     = s2_ftb_hit;
    fin.taken   = s2_found;
    fin.next    = s2_bnd;
    fin.ty      = BR_NONCTL;
    fin.rvc     = s2_win[3] ? s2_slot3_rvc : 1'b0;
    fin.ras_op  = s2_win[3] ? s2_slot3_ras_op : 2'd0;
    fin.ras_val = s2_slot3_ras_val;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      if (s2_win[k]) begin
        fin.slot    = UB_SLOT_W'(s2_slot_off[k]);
        fin.ty      = s2_slot_ty[k];
        fin.next    = s2_slot_next[k];
        fin.hbits   = s2_slot_hbits[k];
        fin.carried = (s2_slot_off[k] == 4'd0) && s2_ftb_ent.pay.carried;
      end
    end

    out_pred_dir = '0; out_blk_id = blk_seq_q;
    if (s2_ftb_hit) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        if (btbx_slot_valid(s2_ftb_ent.pay, FTB_SLOT_W'(k)) && ({1'b0, s2_slot_off[k]} < s2_nslots)) begin
          out_pred_dir[s2_slot_off[k]] = s2_slot_tk[k];
        end
      end
    end
  end

  assign s2_bnd_o           = s2_bnd;
  assign s2_nslots_o        = s2_nslots;
  assign s2_in_rng_o        = s2_in_rng;
  assign s2_win_o           = s2_win_c;
  assign s2_slot_off_o      = s2_slot_off;
  assign s2_slot_ty_o       = s2_slot_ty;
  assign s2_slot_next_o     = s2_slot_next;
  assign s2_slot_hbits_o    = s2_slot_hbits;
  assign s2_slot3_ras_op_o  = s2_slot3_ras_op;
  assign s2_slot3_ras_val_o = s2_slot3_ras_val;
  assign s2_slot3_rvc_o     = s2_slot3_rvc;
  assign s2_slot_is_bwd_o   = s2_slot_is_bwd;

  logic unused_ok;
  assign unused_ok = ^{eff_di.valid, eff_di.s, ah_a1_raw_q.key_base[FTB_VA_BITS-1:11],
                       ah_a1_raw_q.key_ex_fh, spec_ex_fh};

endmodule
`default_nettype wire
