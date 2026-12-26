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

  // ---- S0 Stage 1: 2-Ahead FF select (with current H_t & MORSL prev_base) ----
  always_comb begin
    ex_tage_ix_t       s0_ex_ix;
    itt_ix_t           s0_itt_ix;
    ah_tage_slot_sel_t sl_sel;
    ftb_itt_sel_t      s0_itt;

    ah_src_v  = !refetch && ah_a1_raw_q.valid && !ah_a1_hold_b1_q;
    s0_ex_ix  = make_ah_ex_tage_index(sv39_unpack(ah_a1_raw_q.key_base), s0_base, ah_a1_raw_q.key_ex_fh,
                                      spec_ex_fh, prev_base_q, 1'b0);
    s0_itt_ix = make_ah_itt_index(sv39_unpack(ah_a1_raw_q.key_base), s0_base, ah_a1_raw_q.key_ex_fh,
                                  spec_ex_fh, prev_base_q, 1'b0);

    sl_sel        = '0;
    s0_itt        = '0;
    s0_ah_dir_itt = '0;
    s0_ah_meta    = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      s0_ah_dir_itt.s[k].pcpn     = 4'(EX_TN);
      s0_ah_meta.ex_tage[k].pcpn  = 4'(EX_TN);
    end

    if (ah_src_v) begin
      s0_ah_meta.path_bit = ah_a1_raw_q.path_bit;
      s0_ah_dir_itt.valid = 1'b1;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_sel = ah_ex_tage_select_slot(
          s0_ex_ix,
          ah_a1_raw_q.raw.ex_tage_raw[(((k & 1) != 0) ? 1'b1 : 1'b0) ^ ah_a1_raw_q.path_bit],
          ah_use_alt,
          (k >= EX_TAGE_SLOTS) ? 1'b1 : 1'b0
        );
        s0_ah_dir_itt.s[k]    = sl_sel.st;
        s0_ah_meta.ex_tage[k] = sl_sel.meta;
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
  logic [FTB_SLOTS-1:0][2:0] a0_r3;
  logic [FTB_SLOTS-1:0]      a0_in_rng, a0_slot_tk, a0_win;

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
    for (int k = 0; k < FTB_SLOTS; k++) begin
      ah_slot_tage_t ts;
      ts = s0_ah_dir_itt.s[k];
      s0_ah_p0[k] = (ts.pcpn >= 4'(EX_TN)) ? 1'b0 : (ts.use_alt ? (ts.alt_is_tagged ? ts.alt_dir : 1'b0) : ts.prov_dir);
      s0_ah_p1[k] = (ts.pcpn >= 4'(EX_TN)) ? 1'b1 : (ts.use_alt ? (ts.alt_is_tagged ? ts.alt_dir : 1'b1) : ts.prov_dir);
    end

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

    // ---- Path A: Pure-FF AFTB 8w parallel BTB-X decode + pre-sorted a_ord/a_lt_ord (parallel w/ s0_ah_dir_itt!) ----
    begin
      logic [3:0]             a_off      [FTB_SLOTS];
      logic [2:0]             a_ty       [FTB_SLOTS];
      logic [XLEN_BITS-1:0]   a_next     [FTB_SLOTS];
      logic [HSYM_W-1:0]      a_hb       [FTB_SLOTS];
      logic [1:0]             a_s3_rop;
      logic [XLEN_BITS-1:0]   a_s3_rval;
      logic                   a_s3_rvc;
      logic [FTB_SLOTS-1:0]   a_cond, a_bwd;
      logic [1:0]             a_ord      [FTB_SLOTS];
      logic [5:0]             a_lt_ord;
      logic [FTB_SLOTS-1:0]   a_ord_tk, a_ord_cond, a_ord_bwd, a_win_ord, ae;
      logic                   ae0, ae1, ae2, ae3;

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
        a0_r3[k]      = resolve_ah_dir(s0_ah_dir_itt.s[k], ck.ctr);
        dir_k         = ah_src_v ? a0_r3[k][0] : ck.ctr[1];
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
        a0_r3[3]      = resolve_ah_dir(s0_ah_dir_itt.s[3], tk.ctr);
        dir_3         = ah_src_v ? a0_r3[3][0] : tk.ctr[1];
        a0_slot_tk[3] = a0_in_rng[3] && ((tk.br_type == BR_DIRECT) ? dir_3 : 1'b1);
      end

      // Pure-FF pre-sort of AFTB slot offsets (runs in parallel with s0_ah_dir_itt; cuts 4x4 sort off s0_blk_hist!)
      for (int p = 0; p < FTB_SLOTS; p++) a_ord[p] = 2'(p);
      for (int k = 0; k < FTB_SLOTS; k++) begin
        int rk;
        rk = 0;
        for (int j = 0; j < FTB_SLOTS; j++) begin
          if ((j < k) && (a_off[j] <= a_off[k])) rk++;
          if ((j > k) && (a_off[j] <  a_off[k])) rk++;
        end
        a_ord[rk] = 2'(k);
      end
      a_lt_ord[0] = (a_off[a_ord[0]] < a_off[a_ord[1]]);
      a_lt_ord[1] = (a_off[a_ord[0]] < a_off[a_ord[2]]);
      a_lt_ord[2] = (a_off[a_ord[1]] < a_off[a_ord[2]]);
      a_lt_ord[3] = (a_off[a_ord[0]] < a_off[a_ord[3]]);
      a_lt_ord[4] = (a_off[a_ord[1]] < a_off[a_ord[3]]);
      a_lt_ord[5] = (a_off[a_ord[2]] < a_off[a_ord[3]]);

      for (int p = 0; p < FTB_SLOTS; p++) begin
        a_ord_tk[p]   = a0_slot_tk[a_ord[p]];
        a_ord_cond[p] = a_cond[a_ord[p]];
        a_ord_bwd[p]  = a_bwd[a_ord[p]];
      end
      a_win_ord[0] =  a_ord_tk[0];
      a_win_ord[1] = !a_ord_tk[0] &&  a_ord_tk[1];
      a_win_ord[2] = !a_ord_tk[0] && !a_ord_tk[1] &&  a_ord_tk[2];
      a_win_ord[3] = !a_ord_tk[0] && !a_ord_tk[1] && !a_ord_tk[2] && a_ord_tk[3];
      a0_win = '0;
      for (int p = 0; p < FTB_SLOTS; p++) if (a_win_ord[p]) a0_win[a_ord[p]] = 1'b1;

      ae0 = a_ord_cond[0];
      ae1 = a_ord_cond[1] && !(a_ord_tk[0] && a_lt_ord[0]);
      ae2 = a_ord_cond[2] && !(a_ord_tk[0] && a_lt_ord[1]) && !(a_ord_tk[1] && a_lt_ord[2]);
      ae3 = a_ord_cond[3] && !(a_ord_tk[0] && a_lt_ord[3]) && !(a_ord_tk[1] && a_lt_ord[4]) &&
                             !(a_ord_tk[2] && a_lt_ord[5]);
      ae  = {ae3, ae2, ae1, ae0};

      hist_a         = '0;
      hist_a.dirs[0] = ae0 ? a_ord_tk[0] : (ae1 ? a_ord_tk[1] : (ae2 ? a_ord_tk[2] : (ae3 ? a_ord_tk[3] : 1'b0)));
      hist_a.dirs[1] = (ae0 && ae1) ? a_ord_tk[1]
                     : (((ae0 ^ ae1) && ae2) ? a_ord_tk[2]
                     : (((ae0 || ae1 || ae2) && ae3) ? a_ord_tk[3] : 1'b0));
      hist_a.dirs[2] = (ae0 && ae1 && ae2) ? a_ord_tk[2]
                     : ((((ae0 && ae1) || (ae0 && ae2) || (ae1 && ae2)) && ae3) ? a_ord_tk[3] : 1'b0);
      hist_a.dirs[3] = (ae0 && ae1 && ae2 && ae3) ? a_ord_tk[3] : 1'b0;

      hist_a.bwd[0]  = ae0 ? a_ord_bwd[0] : (ae1 ? a_ord_bwd[1] : (ae2 ? a_ord_bwd[2] : (ae3 ? a_ord_bwd[3] : 1'b0)));
      hist_a.bwd[1]  = (ae0 && ae1) ? a_ord_bwd[1]
                     : (((ae0 ^ ae1) && ae2) ? a_ord_bwd[2]
                     : (((ae0 || ae1 || ae2) && ae3) ? a_ord_bwd[3] : 1'b0));
      hist_a.bwd[2]  = (ae0 && ae1 && ae2) ? a_ord_bwd[2]
                     : ((((ae0 && ae1) || (ae0 && ae2) || (ae1 && ae2)) && ae3) ? a_ord_bwd[3] : 1'b0);
      hist_a.bwd[3]  = (ae0 && ae1 && ae2 && ae3) ? a_ord_bwd[3] : 1'b0;

      hist_a.n       = {2'b00, ae[0]} + {2'b00, ae[1]} + {2'b00, ae[2]} + {2'b00, ae[3]};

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
      logic aat_is_car, aat_use_ras;
      aat_hit     = !ah_src_v && s0_aat_src.valid && (s0_aat_src.base_tag == aat_base_tag(s0_base));
      aat_is_car  = (s0_aat_src.slot == 4'd0) && s0_aat_src.carried;
      aat_use_ras = (s0_aat_src.ty == BR_RET) && s0_ras_nonempty;
      hist_aat    = s0_aat_src.blk_hist;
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
      use_non_u   = aftb_hit || aat_hit;
      g0_non_u    = aftb_hit ? g0_a       : g0_aat;
      hist_non_u  = aftb_hit ? hist_a     : hist_aat;
      rfold_non_u = aftb_hit ? a_s3_rfold : aat_rfold;
      g0          = use_non_u ? g0_non_u    : g0_u;
      s0_blk_hist = use_non_u ? hist_non_u  : hist_u;
      g0_r_fold   = use_non_u ? rfold_non_u : u_s1_rfold;
    end
    s0_aat_used = aat_hit;
    ah_hit      = g0.hit && ah_src_v;
  end

  // ---- S2 Stage 1: self0 A0-reuse eval IN PARALLEL with u_ftb1 SRAM read ----
  logic          eff_ah_v;
  ah_dir_itt_t   eff_di;
  ah_pred_meta_t base_ah_meta;

  always_comb begin
    ex_tage_ix_t       s0_rf_ex_ix;
    itt_ix_t           s0_rf_itt_ix;
    ah_dir_itt_t       self0_di;
    ah_pred_meta_t     self0_meta;
    ah_tage_slot_sel_t sl_sel;
    ftb_itt_sel_t      self0_itt;

    s2_ah_self0  = !r1_q.ah_v && self0_v_q;
    s0_rf_ex_ix  = make_ah_ex_tage_index(r1_q.base, r1_q.base, r1_q.ck.h.ex_fh[0], r1_q.ck.h.ex_fh, '0, 1'b1);
    s0_rf_itt_ix = make_ah_itt_index(r1_q.base, r1_q.base, r1_q.ck.h.ex_fh[0], r1_q.ck.h.ex_fh, '0, 1'b1);

    sl_sel     = '0;
    self0_itt  = '0;
    self0_di   = '0;
    self0_meta = '0;
    for (int k = 0; k < FTB_SLOTS; k++) begin
      self0_di.s[k].pcpn         = 4'(EX_TN);
      self0_meta.ex_tage[k].pcpn = 4'(EX_TN);
    end
    if (s2_ah_self0) begin
      self0_di.valid = 1'b1;
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_sel = ah_ex_tage_select_slot(
          s0_rf_ex_ix,
          self0_raw_q.ex_tage_raw[((k & 1) != 0) ? 1'b1 : 1'b0],
          ah_use_alt,
          (k >= EX_TAGE_SLOTS) ? 1'b1 : 1'b0
        );
        self0_di.s[k]         = sl_sel.st;
        self0_meta.ex_tage[k] = sl_sel.meta;
      end
      self0_itt        = ftb_itt_select(s0_rf_itt_ix, self0_raw_q.itt_raw);
      self0_di.itt_hit = self0_itt.hit;
      self0_di.itt_tgt = sv39_pack(self0_itt.target);
      self0_meta.itt   = ftb_itt_meta(s0_rf_itt_ix, self0_raw_q.itt_raw);
    end

    eff_ah_v     = r1_q.ah_v || s2_ah_self0;
    eff_di       = s2_ah_self0 ? self0_di : r1_q.ah_dir_itt;
    base_ah_meta = s2_ah_self0 ? self0_meta : r1_ah_meta_q;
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

  // ---- S2 Stage 3: ctr dir resolve, pre-sorted winner & s2_blk_hist (Wave 4 W4-2), metadata & FTQ S2 output ----
  logic [FTB_SLOTS-1:0]      s2_slot_tk, s2_win_c;
  logic [FTB_SLOTS-1:0][2:0] s2_r3;

  always_comb begin
    logic [FTB_SLOTS-1:0] s2_dirs, s2_win, s2_alt, s2_cond_rng;
    logic [1:0]           s2_ord     [FTB_SLOTS];
    logic [5:0]           s2_lt_ord;
    logic [FTB_SLOTS-1:0] s2_ord_tk, s2_ord_cond, s2_ord_bwd, s2_ord_diff, s2_win_ord;
    logic [3:0]           s2_ord_off   [FTB_SLOTS];
    logic [2:0]           s2_ord_ty    [FTB_SLOTS];
    logic [XLEN_BITS-1:0] s2_ord_next  [FTB_SLOTS];
    logic [HSYM_W-1:0]    s2_ord_hbits [FTB_SLOTS];
    logic                 se0, se1, se2, se3;
    logic                 s2_found, sl_v_k, sl_cond_k;
    logic [1:0]           sl_ctr;

    sl_ctr       = '0; sl_v_k = 1'b0; sl_cond_k = 1'b0;
    s2_ftb1_meta = '{hit: s2_ftb_hit, way: s2_ftb_way, ent: s2_ftb_hit ? s2_ftb_ent : '0};
    s2_ah_meta   = base_ah_meta;
    s2_dirs      = '0; s2_alt = '0; s2_slot_tk = '0; s2_win = '0; s2_cond_rng = '0;
    for (int k = 0; k < FTB_SLOTS; k++) s2_r3[k] = '0;

    // Pre-sort FTB1 slot offsets in parallel with self0 eff_di (cuts serial 4x4 compare & sc_make_blk_hist off S2!)
    for (int p = 0; p < FTB_SLOTS; p++) s2_ord[p] = 2'(p);
    for (int k = 0; k < FTB_SLOTS; k++) begin
      int rk;
      rk = 0;
      for (int j = 0; j < FTB_SLOTS; j++) begin
        if ((j < k) && (s2_slot_off[j] <= s2_slot_off[k])) rk++;
        if ((j > k) && (s2_slot_off[j] <  s2_slot_off[k])) rk++;
      end
      s2_ord[rk] = 2'(k);
    end
    s2_lt_ord[0] = (s2_slot_off[s2_ord[0]] < s2_slot_off[s2_ord[1]]);
    s2_lt_ord[1] = (s2_slot_off[s2_ord[0]] < s2_slot_off[s2_ord[2]]);
    s2_lt_ord[2] = (s2_slot_off[s2_ord[1]] < s2_slot_off[s2_ord[2]]);
    s2_lt_ord[3] = (s2_slot_off[s2_ord[0]] < s2_slot_off[s2_ord[3]]);
    s2_lt_ord[4] = (s2_slot_off[s2_ord[1]] < s2_slot_off[s2_ord[3]]);
    s2_lt_ord[5] = (s2_slot_off[s2_ord[2]] < s2_slot_off[s2_ord[3]]);
    for (int p = 0; p < FTB_SLOTS; p++) begin
      s2_ord_off[p]   = s2_slot_off[s2_ord[p]];
      s2_ord_ty[p]    = s2_slot_ty[s2_ord[p]];
      s2_ord_next[p]  = s2_slot_next[s2_ord[p]];
      s2_ord_hbits[p] = s2_slot_hbits[s2_ord[p]];
      s2_ord_diff[p]  = s2_diff_slot[s2_ord[p]];
      s2_ord_bwd[p]   = s2_slot_is_bwd[s2_ord[p]];
    end

    if (s2_ftb_hit) begin
      for (int k = 0; k < FTB_SLOTS; k++) begin
        sl_v_k    = btbx_slot_valid(s2_ftb_ent.pay, FTB_SLOT_W'(k));
        sl_cond_k = btbx_slot_is_cond(s2_ftb_ent.pay, FTB_SLOT_W'(k));
        // Unoccupied FTB slots default to ctr=2 (weakly taken) in BpuFtb.h
        sl_ctr     = sl_v_k ? btbx_slot_ctr(s2_ftb_ent.pay, FTB_SLOT_W'(k)) : 2'd2;
        s2_r3[k]   = resolve_ah_dir(eff_di.s[k], sl_ctr);
        s2_dirs[k] = eff_ah_v ? s2_r3[k][0] : sl_ctr[1];
        s2_alt[k]  = eff_ah_v ? s2_r3[k][1] : sl_ctr[1];
        s2_ah_meta.ex_tage[k].base_cnt = sl_ctr;
        s2_ah_meta.ex_tage[k].alt      = s2_alt[k];
        s2_ah_meta.ex_tage[k].pred     = s2_dirs[k];
        if (s2_ah_meta.ex_tage[k].pcpn >= 4'(EX_TN))
          s2_ah_meta.ex_tage[k].prov_cnt = {1'b0, sl_ctr};
        s2_slot_tk[k]  = s2_in_rng[k] && (sl_cond_k ? s2_dirs[k] : 1'b1);
        s2_cond_rng[k] = s2_in_rng[k] && sl_cond_k;
      end
    end

    for (int p = 0; p < FTB_SLOTS; p++) begin
      s2_ord_tk[p]   = s2_slot_tk[s2_ord[p]];
      s2_ord_cond[p] = s2_cond_rng[s2_ord[p]];
    end
    s2_win_ord[0] =  s2_ord_tk[0];
    s2_win_ord[1] = !s2_ord_tk[0] &&  s2_ord_tk[1];
    s2_win_ord[2] = !s2_ord_tk[0] && !s2_ord_tk[1] &&  s2_ord_tk[2];
    s2_win_ord[3] = !s2_ord_tk[0] && !s2_ord_tk[1] && !s2_ord_tk[2] && s2_ord_tk[3];
    for (int p = 0; p < FTB_SLOTS; p++) if (s2_win_ord[p]) s2_win[s2_ord[p]] = 1'b1;
    s2_win_c = s2_win;

    se0 = s2_ord_cond[0];
    se1 = s2_ord_cond[1] && !(s2_ord_tk[0] && s2_lt_ord[0]);
    se2 = s2_ord_cond[2] && !(s2_ord_tk[0] && s2_lt_ord[1]) && !(s2_ord_tk[1] && s2_lt_ord[2]);
    se3 = s2_ord_cond[3] && !(s2_ord_tk[0] && s2_lt_ord[3]) && !(s2_ord_tk[1] && s2_lt_ord[4]) &&
                            !(s2_ord_tk[2] && s2_lt_ord[5]);
    s2_blk_hist         = '0;
    s2_blk_hist.dirs[0] = se0 ? s2_ord_tk[0]
                        : (se1 ? s2_ord_tk[1] : (se2 ? s2_ord_tk[2] : (se3 ? s2_ord_tk[3] : 1'b0)));
    s2_blk_hist.dirs[1] = (se0 && se1) ? s2_ord_tk[1]
                        : (((se0 ^ se1) && se2) ? s2_ord_tk[2]
                        : (((se0 || se1 || se2) && se3) ? s2_ord_tk[3] : 1'b0));
    s2_blk_hist.dirs[2] = (se0 && se1 && se2) ? s2_ord_tk[2]
                        : ((((se0 && se1) || (se0 && se2) || (se1 && se2)) && se3) ? s2_ord_tk[3] : 1'b0);
    s2_blk_hist.dirs[3] = (se0 && se1 && se2 && se3) ? s2_ord_tk[3] : 1'b0;

    s2_blk_hist.bwd[0]  = se0 ? s2_ord_bwd[0]
                        : (se1 ? s2_ord_bwd[1] : (se2 ? s2_ord_bwd[2] : (se3 ? s2_ord_bwd[3] : 1'b0)));
    s2_blk_hist.bwd[1]  = (se0 && se1) ? s2_ord_bwd[1]
                        : (((se0 ^ se1) && se2) ? s2_ord_bwd[2]
                        : (((se0 || se1 || se2) && se3) ? s2_ord_bwd[3] : 1'b0));
    s2_blk_hist.bwd[2]  = (se0 && se1 && se2) ? s2_ord_bwd[2]
                        : ((((se0 && se1) || (se0 && se2) || (se1 && se2)) && se3) ? s2_ord_bwd[3] : 1'b0);
    s2_blk_hist.bwd[3]  = (se0 && se1 && se2 && se3) ? s2_ord_bwd[3] : 1'b0;

    s2_blk_hist.n       = {2'b00, se0} + {2'b00, se1} + {2'b00, se2} + {2'b00, se3};

    s2_found    = |s2_ord_tk;
    fin_diff    = (|(s2_win_ord & s2_ord_diff)) || (!s2_found && s2_diff_ft);
    fin         = '0;
    fin.hit     = s2_ftb_hit;
    fin.taken   = s2_found;
    fin.next    = s2_bnd;
    fin.ty      = BR_NONCTL;
    fin.rvc     = s2_win[3] ? s2_slot3_rvc : 1'b0;
    fin.ras_op  = s2_win[3] ? s2_slot3_ras_op : 2'd0;
    fin.ras_val = s2_slot3_ras_val;
    for (int p = 0; p < FTB_SLOTS; p++) begin
      if (s2_win_ord[p]) begin
        fin.slot    = UB_SLOT_W'(s2_ord_off[p]);
        fin.ty      = s2_ord_ty[p];
        fin.next    = s2_ord_next[p];
        fin.hbits   = s2_ord_hbits[p];
        fin.carried = (s2_ord_off[p] == 4'd0) && s2_ftb_ent.pay.carried;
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
  assign unused_ok = ^{eff_di.valid, a0_r3, s2_r3};

endmodule
`default_nettype wire
