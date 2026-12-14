// Ref: front-end/BPU/BpuFtb.h & BpuExTage.h  (Single-Set 2-Ahead BPU: uFTB256 + FTB1 + 2-Way ExTAGE + 4-Tbl ITT)
`default_nettype none
package bpu_types_pkg;
  import ttg_cfg_pkg::*;
  import bpu_pkg::*;
  import bpu_stage_pkg::*;

  // ---- Geometry (BTB-X btbx_8k_u256_opt; sourced from ttg_cfg_pkg) ----
  localparam int FTB_SLOTS     = 4;
  localparam int FTB_SLOT_W    = 2;
  localparam int FTB_TAG_W     = 10;
  localparam int FTB_S0_SETS   = BPU_FTB0_SETS;  // 64 sets x 4 ways = 256 FF uFTB (106b + 1b valid)
  localparam int FTB_S0_WAYS   = BPU_FTB0_WAYS;  // 4
  localparam int FTB_S0_TAG_W  = BPU_FTB0_TAGB;  // 12
  localparam int FTB_S0_TGT_B  = BPU_FTB0_TGTB;  // 20
  localparam int FTB_S1_SETS   = BPU_FTB1_SETS;  // 2048 sets x 4 ways = 4-Bank 512x4w (108b/way -> 24 x 512x72 macros)
  localparam int FTB_S1_WAYS   = BPU_FTB1_WAYS;  // 4
  localparam int FTB_S1_TAG_W  = BPU_FTB1_TAGB;  // 13
  localparam int FTB_FAR_N     = BPU_FAR_HI_N;   // 16 x 18b shared FarHi FF pool
  localparam int FTB_FAR_W     = $clog2(FTB_FAR_N); // 4
  localparam int EX_TAGE_N     = 4096;
  localparam int EX_TAGE_WAYS  = 2;
  localparam int EX_TAGE_SETS  = EX_TAGE_N / EX_TAGE_WAYS;  // 2048 sets x 2 ways (4-Bank 512x128b)
  localparam int EX_TAGE_IDX_W = $clog2(EX_TAGE_SETS);      // 11
  localparam int EX_TAGE_TAG_W = 11;
  localparam int EX_TAGE_URST  = 11;
  localparam int FTB_ITT_N     = 512;
  localparam int FTB_ITT_IDX_W = $clog2(FTB_ITT_N);         // 9
  localparam int FTB_BRQ_N     = 16;
  localparam int FTB_REC_N     = 512;
  localparam int FTB_REC_W     = 9;
  localparam int FTB_RF_REC_N  = 256;
  localparam int FTB_RF_REC_W  = 8;
  localparam int FTB_BLK_ID_W  = T_IDX_W;
  localparam logic [3:0] FTB_USE_ALT_INIT = 4'd7;
  localparam logic [3:0] FTB_USE_ALT_THR  = 4'd8;

  // ---- Packed BTB-X structures (exact lossless storage: block carried + 3x19b off12 + 36b tgt20/FarHi-16) ----
  typedef struct packed {
    logic        valid;
    logic [3:0]  offset;
    logic [1:0]  ctr;
    logic [11:0] off12;
  } btbx_cond_slot_t; // 19 bits

  typedef struct packed {
    logic                    valid;
    logic [3:0]              offset;
    logic                    is_rvc;
    logic [2:0]              br_type;
    logic [1:0]              ctr;
    logic                    is_far;
    logic [FTB_FAR_W-1:0]    far_idx;
    logic [FTB_S0_TGT_B-1:0] tgt20;
  } btbx_tail_slot_t; // 36 bits

  typedef struct packed {
    logic                  carried; // 1b block-level (invariant: carried => offset == 0)
    btbx_cond_slot_t [2:0] cs;      // 57b (slots 0..2: BR_DIRECT only)
    btbx_tail_slot_t       ts;      // 36b (slot 3: tail slot)
  } btbx_pay_t; // 94 bits

  typedef struct packed {
    logic                    valid;
    logic [FTB_S1_TAG_W-1:0] tag;   // 13b
    btbx_pay_t               pay;   // 94b
  } ftb_ent_t; // 108 bits (4 ways = 432b = exact 6 x 72b -> 24 x sm12_hsrf_512x72_wm)

  typedef struct packed {
    logic [FTB_FAR_N-1:0]       valid;
    logic [FTB_FAR_N-1:0][17:0] hi18;
    logic [FTB_FAR_N-1:0][2:0]  fold;
  } far_hi_state_t;

  typedef struct packed {
    logic [31:0] w;
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] idx;
    logic [EX_TN-1:0][EX_TAGE_TAG_W-1:0] tag;
  } ex_tage_ix_t;

  typedef struct packed {
    logic [EX_TN-1:0] sup_mask;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][EX_TAGE_TAG_W-1:0] tag;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][2:0] cnt;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][1:0] useful;
  } ex_tage_slot_raw_t;

  typedef ex_tage_slot_raw_t [FTB_SLOTS-1:0] ex_tage_raw_t;

  typedef struct packed {
    logic [NITT-1:0][FTB_ITT_IDX_W-1:0] idx;
    logic [NITT-1:0][FTB_TAG_W-1:0]     tag;
  } itt_ix_t;

  typedef struct packed {
    logic valid; logic [FTB_TAG_W-1:0] tag; logic [1:0] conf; logic u;
    logic [FTB_VA_BITS-1:0] target;
  } ftb_itt_ent_t; // 52 bits

  typedef ftb_itt_ent_t [NITT-1:0] ftb_itt_raw_t;
  typedef struct packed { logic hit; logic [XLEN_BITS-1:0] target; } ftb_itt_sel_t;

  typedef struct packed {
    logic [3:0] offset; logic carried, is_rvc; logic [2:0] br_type;
    logic actual_dir, pred_dir, alt_pred; logic [PCPN_W-1:0] pcpn; logic [XLEN_BITS-1:0] target;
  } ftb_br_upd_t;

  typedef struct packed { logic hit; logic [1:0] way; ftb_ent_t ent; } ftb1_lookup_meta_t;

  typedef struct packed {
    logic [3:0] pcpn; logic prov_way, pred, alt;
    logic [1:0] base_cnt; logic [2:0] prov_cnt; logic [1:0] prov_u;
    logic [EX_TN-1:0][EX_TAGE_WAYS-1:0][1:0] useful;
  } ex_tage_slot_meta_t;

  typedef ex_tage_slot_meta_t [FTB_SLOTS-1:0] ex_tage_meta_t;

  typedef struct packed {
    logic hit; logic [1:0] hit_k, conf; logic [NITT-1:0] valid_mask, u_mask;
    logic [FTB_VA_BITS-1:0] target;
  } itt_meta_t;

  typedef struct packed { logic path_bit; ex_tage_meta_t ex_tage; itt_meta_t itt; } ah_pred_meta_t;
  typedef struct packed { ah_slot_tage_t st; ex_tage_slot_meta_t meta; } ah_tage_slot_sel_t;

  typedef struct packed {
    logic valid; logic [FTB_BLK_ID_W-1:0] id; logic [FTB_VA_BITS-1:0] base; ex_fh_t ex_fh;
    logic ah_v, ah_self0; logic [FTB_VA_BITS-1:0] ah_key_base, prev_base;
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] train_idx;
    ftb1_lookup_meta_t ftb1_meta; ah_pred_meta_t ah_meta;
  } ftb_rec_t;

  typedef struct packed {
    logic valid; logic [FTB_BLK_ID_W-1:0] id; logic [EPOCH_W-1:0] epoch;
    logic [FTB_VA_BITS-1:0] base; ck_t ck;
  } bpu_rf_rec_t;

  typedef struct packed { ex_tage_raw_t ex_tage_raw; ftb_itt_raw_t itt_raw; } ftb_ah_raw_t;
  typedef struct packed {
    logic valid; logic [FTB_VA_BITS-1:0] key_base; ex_fh0_t key_ex_fh; logic path_bit; ftb_ah_raw_t raw;
  } ftb_ah_pipe_t;
  typedef struct packed {
    logic [$clog2(FTB_S1_SETS)-1:0] set_idx;
    logic [FTB_S1_TAG_W-1:0]        tag;
    logic [11:0]                    off12_val;
    logic                           is_far_upd;
  } ftb_upd_pre_t;

  typedef struct packed {
    logic [FTB_FAR_N-1:0] eq_0;
    logic [FTB_FAR_N-1:0] eq_p1;
    logic [FTB_FAR_N-1:0] eq_m1;
  } ftb_far_eq_t;

  typedef struct packed {
    ftb_ent_t ent; logic slot_found; logic [FTB_SLOT_W-1:0] slot_idx; logic [1:0] slot_ctr;
    logic used_far_tail; logic ent_changed;
  } ftb_upsert_res_t;

  // ---- Pure helper functions ----
  function automatic logic ftb_br_ind(input logic [2:0] ty);
    return (ty == BR_IDIRECT) || (ty == BR_ICALL);
  endfunction

  function automatic logic ftb_br_call(input logic [2:0] ty);
    return (ty == BR_CALL) || (ty == BR_ICALL);
  endfunction

  function automatic logic ftb_ent_payload_eq(input ftb_ent_t a, input ftb_ent_t b);
    return (a == b);
  endfunction

  // ---- 2-Ahead ExTAGE / ITT index & tag hash: one core, per-table shift (ExTAGE 11, ITT 10) ----
  // idx = wk ^ (wk >> sh) ^ key_fh;  tag = wc ^ (wc >> sh) ^ wk ^ fh1 ^ (fh2 << 1) ^ salt
  // wk = key block, wc = current block; salt = MORSL prev_base term, or the self0 constant.
  function automatic logic [31:0] ah_blk_w(input logic [XLEN_BITS-1:0] base);
    return 32'(base >> SLOT_SHIFT);
  endfunction

  function automatic logic [31:0] ah_idx_hash(input logic [31:0] wk, input int unsigned sh, input logic [31:0] fh);
    return wk ^ (wk >> sh) ^ fh;
  endfunction

  function automatic logic [31:0] ah_tag_hash(input logic [31:0] wk, input logic [31:0] wc, input int unsigned sh,
                                              input logic [31:0] fh1, input logic [31:0] fh2, input logic [31:0] salt);
    return wc ^ (wc >> sh) ^ wk ^ fh1 ^ (fh2 << 1) ^ salt;
  endfunction

  function automatic logic [31:0] ah_tag_salt(input logic [XLEN_BITS-1:0] prev_base, input logic is_self0,
                                              input logic [31:0] self_c);
    logic [31:0] sec;
    sec = (!is_self0 && (prev_base != '0)) ? (32'(prev_base >> 1) ^ 32'(prev_base >> 7)) : 32'd0;
    return sec ^ (is_self0 ? self_c : 32'd0);
  endfunction

  // Index only (array read launch: needs neither the current block nor the tag)
  function automatic logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] ah_ex_tage_idx(input logic [XLEN_BITS-1:0] key_base,
                                                                        input ex_fh0_t key_ex_fh);
    logic [EX_TN-1:0][EX_TAGE_IDX_W-1:0] r;
    for (int t = 0; t < EX_TN; t++) r[t] = EX_TAGE_IDX_W'(ah_idx_hash(ah_blk_w(key_base), 11, 32'(key_ex_fh[t])));
    return r;
  endfunction

  function automatic logic [NITT-1:0][FTB_ITT_IDX_W-1:0] ah_itt_idx(input logic [XLEN_BITS-1:0] key_base,
                                                                   input ex_fh0_t key_ex_fh);
    logic [NITT-1:0][FTB_ITT_IDX_W-1:0] r;
    for (int k = 0; k < NITT; k++)
      r[k] = FTB_ITT_IDX_W'(ah_idx_hash(ah_blk_w(key_base), 10, 32'(key_ex_fh[ITT_EX_MAP[k]])));
    return r;
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic btbx_slot_valid(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? pay.ts.valid : pay.cs[k].valid;
  endfunction

  function automatic logic [3:0] btbx_slot_off(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? pay.ts.offset : pay.cs[k].offset;
  endfunction

  function automatic logic [1:0] btbx_slot_ctr(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? pay.ts.ctr : pay.cs[k].ctr;
  endfunction

  function automatic logic btbx_slot_is_cond(input btbx_pay_t pay, input logic [FTB_SLOT_W-1:0] k);
    return (k == 2'd3) ? (pay.ts.br_type == BR_DIRECT) : 1'b1;
  endfunction

  function automatic ex_tage_ix_t make_ah_ex_tage_index(input logic [XLEN_BITS-1:0] key_base,
                                                        input logic [XLEN_BITS-1:0] cur_base,
                                                        input ex_fh0_t key_ex_fh, input ex_fh_t tag_ex_fh,
                                                        input logic [XLEN_BITS-1:0] prev_base, input logic is_self0);
    ex_tage_ix_t ix;
    logic [31:0] wk, wc, salt;
    wk     = ah_blk_w(key_base);
    wc     = ah_blk_w(cur_base);
    salt   = ah_tag_salt(prev_base, is_self0, 32'h555);
    ix.w   = (wc != 32'd0) ? wc : wk;
    ix.idx = ah_ex_tage_idx(key_base, key_ex_fh);
    for (int t = 0; t < EX_TN; t++)
      ix.tag[t] = EX_TAGE_TAG_W'(ah_tag_hash(wk, wc, 11, 32'(tag_ex_fh[1][t]), 32'(tag_ex_fh[2][t]), salt));
    return ix;
  endfunction

  function automatic itt_ix_t make_ah_itt_index(input logic [XLEN_BITS-1:0] key_base,
                                                input logic [XLEN_BITS-1:0] cur_base,
                                                input ex_fh0_t key_ex_fh, input ex_fh_t tag_ex_fh,
                                                input logic [XLEN_BITS-1:0] prev_base, input logic is_self0);
    itt_ix_t     ix;
    logic [31:0] wk, wc, salt;
    wk     = ah_blk_w(key_base);
    wc     = ah_blk_w(cur_base);
    salt   = ah_tag_salt(prev_base, is_self0, 32'h2aa);
    ix.idx = ah_itt_idx(key_base, key_ex_fh);
    for (int k = 0; k < NITT; k++)
      ix.tag[k] = FTB_TAG_W'(ah_tag_hash(wk, wc, 10, 32'(tag_ex_fh[1][ITT_EX_MAP[k]]),
                                         32'(tag_ex_fh[2][ITT_EX_MAP[k]]), salt));
    return ix;
  endfunction

  function automatic ah_tage_slot_sel_t ah_ex_tage_select_slot(input ex_tage_ix_t ix,
                                                               input ex_tage_slot_raw_t r,
                                                               input logic [63:0] use_alt_vec);
    ah_tage_slot_sel_t res;
    logic [EX_TN-1:0]  h0, h1, hit, p_oh, a_oh, t_way, t_ge4, t_ualt;
    logic [2:0]        t_cnt [EX_TN];
    logic [1:0]        t_u   [EX_TN];
    logic [3:0]        pcpn;
    logic [2:0]        prov_cnt_h;
    logic [1:0]        prov_u_h;
    logic              any_p, any_a, ua_le;

    res   = '0;
    ua_le = (use_alt_vec[{ix.w[5:2], 2'b00} +: 4] <= FTB_USE_ALT_THR);
    for (int t = 0; t < EX_TN; t++) begin
      h0[t]     = !r.sup_mask[t] && (r.tag[t][0] == ix.tag[t]);
      h1[t]     = !r.sup_mask[t] && (r.tag[t][1] == ix.tag[t]);
      hit[t]    = h0[t] || h1[t];
      t_way[t]  = h0[t] ? 1'b0 : 1'b1;
      t_cnt[t]  = h0[t] ? r.cnt[t][0] : r.cnt[t][1];
      t_u[t]    = h0[t] ? r.useful[t][0] : r.useful[t][1];
      t_ge4[t]  = t_cnt[t][2];
      t_ualt[t] = ((t_cnt[t] == 3'd3) || (t_cnt[t] == 3'd4)) && (t_u[t] == 2'd0) && ua_le;
    end
    p_oh = '0; a_oh = '0;
    for (int t = 0; t < EX_TN; t++) begin
      logic any_hi, one_hi;
      any_hi = 1'b0; one_hi = 1'b0;
      for (int j = t + 1; j < EX_TN; j++) begin
        one_hi = (one_hi & ~hit[j]) | (~any_hi & hit[j]);
        any_hi = any_hi | hit[j];
      end
      p_oh[t] = hit[t] & ~any_hi;
      a_oh[t] = hit[t] & one_hi;
    end
    any_p = |hit; any_a = |a_oh; pcpn = 4'(EX_TN); prov_cnt_h = 3'd0; prov_u_h = 2'd0;
    for (int t = 0; t < EX_TN; t++) begin
      if (p_oh[t]) begin pcpn = 4'(t); prov_cnt_h = t_cnt[t]; prov_u_h = t_u[t]; end
    end
    res.st.pcpn = pcpn; res.st.prov_dir = any_p && (|(p_oh & t_ge4));
    res.st.alt_is_tagged = any_a; res.st.alt_dir = any_a && (|(a_oh & t_ge4));
    res.st.use_alt = any_p && (|(p_oh & t_ualt));
    res.meta.pcpn = pcpn; res.meta.prov_way = any_p ? (|(p_oh & t_way)) : 1'b0;
    res.meta.prov_cnt = prov_cnt_h; res.meta.prov_u = prov_u_h; res.meta.useful = r.useful;
    return res;
  endfunction

  function automatic logic [2:0] resolve_ah_dir(input ah_slot_tage_t ts, input logic [1:0] ftb_ctr);
    logic bp, alt_o, ualt_o, pred_o;
    bp = ftb_ctr[1];
    alt_o = ts.alt_is_tagged ? ts.alt_dir : bp;
    if (ts.pcpn >= 4'(EX_TN)) begin ualt_o = 1'b0; pred_o = bp; end
    else begin ualt_o = ts.use_alt; pred_o = ts.use_alt ? alt_o : ts.prov_dir; end
    return {ualt_o, alt_o, pred_o};
  endfunction

  function automatic ftb_itt_sel_t ftb_itt_select(input itt_ix_t ix, input ftb_itt_raw_t r);
    ftb_itt_sel_t res;
    res = '0;
    for (int k = 0; k < NITT; k++) begin
      if (r[k].valid && r[k].tag == ix.tag[k]) begin
        res.hit = 1'b1; res.target = sv39_unpack(r[k].target);
      end
    end
    return res;
  endfunction

  function automatic itt_meta_t ftb_itt_meta(input itt_ix_t ix, input ftb_itt_raw_t r);
    itt_meta_t m;
    m = '0;
    for (int k = 0; k < NITT; k++) begin
      m.valid_mask[k] = r[k].valid; m.u_mask[k] = r[k].u;
      if (r[k].valid && r[k].tag == ix.tag[k]) begin
        m.hit = 1'b1; m.hit_k = 2'(k); m.conf = r[k].conf; m.target = r[k].target;
      end
    end
    return m;
  endfunction

  // T0 precomputation helper (shared by bpu_ftb_brq T0 and unit testbenches):
  //   - off12_val depends only on (bpc_va, tgt_va) -> zero SRAM latency in bpu_ftb_brq T0
  //   - set_idx, tag, is_far_upd depend on base_va -> 1 XOR / 18-bit compare in parallel with T0 in_blk
  function automatic ftb_upd_pre_t ftb_make_upd_pre(input logic [FTB_VA_BITS-1:0] base_va,
                                                    input logic [FTB_VA_BITS-1:0] bpc_va,
                                                    input logic [FTB_VA_BITS-1:0] tgt_va,
                                                    input logic [2:0]             br_type,
                                                    input logic                   actual_dir);
    ftb_upd_pre_t         p;
    logic [FTB_VA_BITS:0] diff39;
    logic                 off12_ok, tgt20_ok;
    logic [XLEN_BITS-1:0] base_full;
    base_full    = sv39_unpack(base_va);
    diff39       = {tgt_va[FTB_VA_BITS-1], tgt_va} - {bpc_va[FTB_VA_BITS-1], bpc_va};
    off12_ok     = (diff39[FTB_VA_BITS:11] == {(FTB_VA_BITS - 10){diff39[11]}});
    tgt20_ok     = (base_va[FTB_VA_BITS-1:20] == tgt_va[FTB_VA_BITS-1:20]);
    p.set_idx    = ($clog2(FTB_S1_SETS))'(ftb_set_hash(base_full, $clog2(FTB_S1_SETS)));
    p.tag        = FTB_S1_TAG_W'(ftb_tag_hash(base_full, $clog2(FTB_S1_SETS), FTB_S1_TAG_W));
    p.off12_val  = off12_ok ? diff39[11:0] : 12'd0;
    p.is_far_upd = actual_dir && (br_type != BR_RET) && !tgt20_ok;
    return p;
  endfunction

  // Parallel T1 FF pre-comparison of all 16 FarHi entries against base_hi18 / base_hi18 +/- 1
  function automatic ftb_far_eq_t ftb_make_far_eq(input logic [FTB_VA_BITS-1:0] base_va,
                                                  input far_hi_state_t          far_st);
    ftb_far_eq_t fe;
    logic [17:0] bhi, bhi_p1, bhi_m1;
    bhi    = base_va[FTB_VA_BITS-1:20];
    bhi_p1 = bhi + 18'd1;
    bhi_m1 = bhi - 18'd1;
    for (int i = 0; i < FTB_FAR_N; i++) begin
      fe.eq_0[i]  = (far_st.hi18[i] == bhi);
      fe.eq_p1[i] = (far_st.hi18[i] == bhi_p1);
      fe.eq_m1[i] = (far_st.hi18[i] == bhi_m1);
    end
    return fe;
  endfunction

  // BTB-X heterogeneous slot upsert (exact match to BpuFtb::upsert_branch)
  //   - slots 0..2: BR_DIRECT only (12b signed halfword relative offset from bpc)
  //   - slot 3: tail slot (BR_DIRECT or unconditional jump; 20b + FarHi-16)
  //   - Uses T0-precomputed pre (off12_val, is_far_upd), parallel far_eq, 4b/12b rescue,
  //     2-level min_c tree, and exact parallel ent_changed (zero 108-bit tail compare).
  function automatic ftb_upsert_res_t ftb_upsert_branch(input logic [XLEN_BITS-1:0] base,
                                                        input ftb_ent_t             ent,
                                                        input ftb_br_upd_t          b,
                                                        input ftb_upd_pre_t         pre,
                                                        input logic [FTB_FAR_N-1:0] far_valid,
                                                        input ftb_far_eq_t          far_eq,
                                                        input logic [FTB_FAR_W-1:0] far_sel_idx);
    ftb_upsert_res_t        res;
    logic [FTB_VA_BITS-1:0] base_va, tgt_va;
    logic                   is_far_upd;
    logic [11:0]            off12_val;
    logic [19:0]            tgt20_val;
    logic                   hit_found, free_found, has_off0, old_has_off0, car_chg;
    logic [FTB_SLOT_W-1:0]  hit_k, free_k, pos;
    logic [FTB_FAR_W-1:0]   upd_far_idx;
    // Base-only precomputations (run from FF at t=0 in parallel with u_wrb CAM)
    logic [11:0]            base_lo12_m1;
    logic [7:0]             base_mid_p1, base_mid8, base_mid8_p1, base_mid8_m1;
    logic                   base_lo12_z, base_lo12_hi, base_mid8_ff, base_mid8_z;
    logic                   not_min_neg, not_max_pos;

    res     = '0;
    res.ent = ent;

    base_va      = sv39_pack(base);
    tgt_va       = sv39_pack(b.target);
    off12_val    = pre.off12_val;
    tgt20_val    = tgt_va[19:0];
    is_far_upd   = pre.is_far_upd;
    upd_far_idx  = is_far_upd ? far_sel_idx : '0;

    base_lo12_m1 = base_va[11:0] - 12'd1;
    base_mid_p1  = base_va[11:4] + 8'd1;
    base_lo12_z  = (base_va[11:0] == 12'd0);
    base_lo12_hi = (base_va[11:4] == 8'hff);
    base_mid8    = base_va[19:12];
    base_mid8_p1 = base_mid8 + 8'd1;
    base_mid8_m1 = base_mid8 - 8'd1;
    base_mid8_ff = (base_mid8 == 8'hff);
    base_mid8_z  = (base_mid8 == 8'h00);
    not_min_neg  = (base_va[FTB_VA_BITS-1:12] != 26'h200_0000);
    not_max_pos  = (base_va[FTB_VA_BITS-1:12] != 26'h1ff_ffff);

    old_has_off0 = (ent.pay.ts.valid && (ent.pay.ts.offset == 4'd0)) ||
                   (ent.pay.cs[0].valid && (ent.pay.cs[0].offset == 4'd0)) ||
                   (ent.pay.cs[1].valid && (ent.pay.cs[1].offset == 4'd0)) ||
                   (ent.pay.cs[2].valid && (ent.pay.cs[2].offset == 4'd0));
    car_chg      = (b.offset == 4'd0) ? (ent.pay.carried != b.carried)
                                      : (ent.pay.carried && !old_has_off0);

    if (b.br_type == BR_DIRECT) begin
      logic [3:0] hit_m, free_m;
      hit_m[0]  = ent.pay.cs[0].valid && (ent.pay.cs[0].offset == b.offset);
      hit_m[1]  = ent.pay.cs[1].valid && (ent.pay.cs[1].offset == b.offset);
      hit_m[2]  = ent.pay.cs[2].valid && (ent.pay.cs[2].offset == b.offset);
      hit_m[3]  = ent.pay.ts.valid    && (ent.pay.ts.offset    == b.offset);
      free_m[0] = !ent.pay.cs[0].valid;
      free_m[1] = !ent.pay.cs[1].valid;
      free_m[2] = !ent.pay.cs[2].valid;
      free_m[3] = !ent.pay.ts.valid;

      hit_found  = |hit_m;
      hit_k      = hit_m[0] ? 2'd0 : (hit_m[1] ? 2'd1 : (hit_m[2] ? 2'd2 : 2'd3));
      free_found = |free_m;
      free_k     = free_m[0] ? 2'd0 : (free_m[1] ? 2'd1 : (free_m[2] ? 2'd2 : 2'd3));

      if (hit_found) begin
        if (hit_k < 2'd3) begin
          btbx_cond_slot_t nc;
          logic            ctr_chg, off_chg;
          nc      = ent.pay.cs[hit_k];
          ctr_chg = b.actual_dir ? (nc.ctr != 2'd3) : (nc.ctr != 2'd0);
          off_chg = b.actual_dir && (nc.off12 != off12_val);
          if (b.actual_dir) nc.off12 = off12_val;
          nc.ctr = b.actual_dir ? ((nc.ctr < 2'd3) ? (nc.ctr + 2'd1) : 2'd3)
                                : ((nc.ctr > 2'd0) ? (nc.ctr - 2'd1) : 2'd0);
          res.ent.pay.cs[hit_k] = nc;
          res.slot_ctr          = nc.ctr;
          res.ent_changed       = ctr_chg || off_chg || car_chg;
        end else begin
          btbx_tail_slot_t nt;
          logic            ctr_chg, tgt_chg;
          nt      = ent.pay.ts;
          ctr_chg = b.actual_dir ? (nt.ctr != 2'd3) : (nt.ctr != 2'd0);
          tgt_chg = b.actual_dir && ((nt.is_far != is_far_upd) || (nt.far_idx != upd_far_idx) ||
                                     (nt.tgt20 != tgt20_val));
          res.ent_changed = (nt.br_type != BR_DIRECT) || (nt.is_rvc != b.is_rvc) ||
                            ctr_chg || tgt_chg || car_chg;
          nt.br_type = BR_DIRECT;
          nt.is_rvc  = b.is_rvc;
          if (b.actual_dir) begin
            nt.is_far  = is_far_upd;
            nt.far_idx = upd_far_idx;
            nt.tgt20   = tgt20_val;
            res.used_far_tail = is_far_upd;
          end
          nt.ctr = b.actual_dir ? ((nt.ctr < 2'd3) ? (nt.ctr + 2'd1) : 2'd3)
                                : ((nt.ctr > 2'd0) ? (nt.ctr - 2'd1) : 2'd0);
          res.ent.pay.ts = nt;
          res.slot_ctr   = nt.ctr;
        end
        res.slot_found = 1'b1;
        res.slot_idx   = hit_k;
      end else if (free_found || b.actual_dir) begin
        // 2-level balanced tournament tree for min_c (strict '<', lower index wins ties)
        logic [2:0] c0, c1, c2, c3, c01, c23;
        logic [1:0] p01, p23, ev_pos;
        c0  = {1'b0, ent.pay.cs[0].ctr};
        c1  = {1'b0, ent.pay.cs[1].ctr};
        c2  = {1'b0, ent.pay.cs[2].ctr};
        c3  = (ent.pay.ts.br_type == BR_DIRECT) ? {1'b0, ent.pay.ts.ctr} : 3'd7;
        p01 = (c1 < c0) ? 2'd1 : 2'd0;
        c01 = (c1 < c0) ? c1   : c0;
        p23 = (c3 < c2) ? 2'd3 : 2'd2;
        c23 = (c3 < c2) ? c3   : c2;
        ev_pos = (c23 < c01) ? p23 : p01;
        pos    = free_found ? free_k : ev_pos;

        if (pos < 2'd3) begin
          res.ent.pay.cs[pos] = '{
            valid:  1'b1,
            offset: b.offset,
            ctr:    b.actual_dir ? 2'd2 : 2'd1,
            off12:  off12_val
          };
          res.slot_ctr = b.actual_dir ? 2'd2 : 2'd1;
        end else begin
          res.ent.pay.ts = '{
            valid:   1'b1,
            offset:  b.offset,
            is_rvc:  b.is_rvc,
            br_type: BR_DIRECT,
            ctr:     b.actual_dir ? 2'd2 : 2'd1,
            is_far:  is_far_upd,
            far_idx: upd_far_idx,
            tgt20:   tgt20_val
          };
          res.slot_ctr      = b.actual_dir ? 2'd2 : 2'd1;
          res.used_far_tail = is_far_upd;
        end
        res.slot_found  = 1'b1;
        res.slot_idx    = pos;
        res.ent_changed = 1'b1; // !hit_found guarantees slot was invalid or had different offset
      end else begin
        res.ent_changed = 1'b0;
      end
    end else begin
      // Unconditional jump -> strictly tail slot 3
      logic [2:0] cs_clr_m;
      logic       cs_clr_any;
      for (int k = 0; k < 3; k++) begin
        cs_clr_m[k] = res.ent.pay.cs[k].valid && (res.ent.pay.cs[k].offset == b.offset);
        if (cs_clr_m[k]) res.ent.pay.cs[k] = '0;
      end
      cs_clr_any = |cs_clr_m;

      if (res.ent.pay.ts.valid && (res.ent.pay.ts.offset == b.offset)) begin
        btbx_tail_slot_t nt;
        logic            tgt_chg;
        nt      = res.ent.pay.ts;
        tgt_chg = b.actual_dir && ((nt.is_far != is_far_upd) || (nt.far_idx != upd_far_idx) ||
                                   (nt.tgt20 != tgt20_val));
        res.ent_changed = cs_clr_any || (nt.br_type != b.br_type) || (nt.is_rvc != b.is_rvc) ||
                          (nt.ctr != 2'd3) || tgt_chg || car_chg;
        nt.br_type = b.br_type;
        nt.is_rvc  = b.is_rvc;
        nt.ctr     = 2'd3;
        if (b.actual_dir) begin
          nt.is_far  = is_far_upd;
          nt.far_idx = upd_far_idx;
          nt.tgt20   = tgt20_val;
          res.used_far_tail = is_far_upd;
        end
        res.ent.pay.ts = nt;
      end else begin
        // Rescue existing BR_DIRECT in slot 3 into a free conditional slot 0..2 if off12 fits
        // Exact algebraic split: 4b add + 12b sub + parallel far_eq & 8b mid compare (zero 39b sub!)
        if (res.ent.pay.ts.valid && (res.ent.pay.ts.br_type == BR_DIRECT)) begin
          logic       fc_found, use_far_old, r_ok;
          logic [1:0] fc_k;
          logic [2:0] fc_m;
          fc_m[0]  = !res.ent.pay.cs[0].valid;
          fc_m[1]  = !res.ent.pay.cs[1].valid;
          fc_m[2]  = !res.ent.pay.cs[2].valid;
          fc_found = |fc_m;
          fc_k     = fc_m[0] ? 2'd0 : (fc_m[1] ? 2'd1 : 2'd2);
          if (fc_found) begin
            logic                 ts_is_car, bpc_bor, bpc_cry, nib_cry;
            logic [4:0]           nib_sum5;
            logic [11:0]          bpc_lo12;
            logic [12:0]          d13;
            logic                 b12, need_0, need_p1, need_m1;
            logic                 hi18_eq_0, hi18_eq_p1, hi18_eq_m1;
            logic                 t_eq_0, t_eq_p1, t_eq_m1;
            logic [7:0]           t_mid8;
            logic [FTB_FAR_W-1:0] fidx;

            fidx        = res.ent.pay.ts.far_idx;
            use_far_old = res.ent.pay.ts.is_far && far_valid[fidx];
            ts_is_car   = (res.ent.pay.ts.offset == 4'd0) && res.ent.pay.carried;
            nib_sum5    = {1'b0, base_va[3:0]} + {1'b0, res.ent.pay.ts.offset};
            nib_cry     = nib_sum5[4];
            bpc_bor     = ts_is_car && base_lo12_z;
            bpc_cry     = !ts_is_car && base_lo12_hi && nib_cry;
            bpc_lo12    = ts_is_car ? base_lo12_m1
                                    : {nib_cry ? base_mid_p1 : base_va[11:4], nib_sum5[3:0]};
            d13         = {1'b0, res.ent.pay.ts.tgt20[11:0]} - {1'b0, bpc_lo12};
            b12         = d13[12];
            need_0      = (b12 == d13[11]);
            need_p1     =  b12 && !d13[11];
            need_m1     = !b12 &&  d13[11];

            hi18_eq_0   = use_far_old ? far_eq.eq_0[fidx]  : 1'b1;
            hi18_eq_p1  = use_far_old ? far_eq.eq_p1[fidx] : 1'b0;
            hi18_eq_m1  = use_far_old ? far_eq.eq_m1[fidx] : 1'b0;

            t_mid8      = res.ent.pay.ts.tgt20[19:12];
            t_eq_0      = hi18_eq_0 && (t_mid8 == base_mid8);
            t_eq_p1     = (base_mid8_ff ? hi18_eq_p1 : hi18_eq_0) && (t_mid8 == base_mid8_p1);
            t_eq_m1     = (base_mid8_z  ? hi18_eq_m1 : hi18_eq_0) && (t_mid8 == base_mid8_m1);

            if (bpc_bor)      r_ok = (need_0 && t_eq_m1) || (need_p1 && not_min_neg && t_eq_0);
            else if (bpc_cry) r_ok = (need_0 && t_eq_p1) || (need_m1 && not_max_pos && t_eq_0);
            else              r_ok = (need_0 && t_eq_0)  || (need_p1 && not_max_pos && t_eq_p1) ||
                                     (need_m1 && not_min_neg && t_eq_m1);
            if (r_ok) begin
              res.ent.pay.cs[fc_k] = '{
                valid:  1'b1,
                offset: res.ent.pay.ts.offset,
                ctr:    res.ent.pay.ts.ctr,
                off12:  d13[11:0]
              };
            end
          end
        end
        res.ent.pay.ts = '{
          valid:   1'b1,
          offset:  b.offset,
          is_rvc:  b.is_rvc,
          br_type: b.br_type,
          ctr:     2'd3,
          is_far:  is_far_upd,
          far_idx: upd_far_idx,
          tgt20:   tgt20_val
        };
        res.used_far_tail = is_far_upd;
        res.ent_changed   = 1'b1; // ts was invalid or had different offset; independent of rescue!
      end
      res.slot_found = 1'b1;
      res.slot_idx   = 2'd3;
      res.slot_ctr   = 2'd3;
    end

    // Sync block-level ent.pay.carried (carried => offset == 0) whenever upsert succeeded
    if (res.slot_found) begin
      if (b.offset == 4'd0) begin
        res.ent.pay.carried = b.carried;
      end else begin
        has_off0 = (res.ent.pay.ts.valid && (res.ent.pay.ts.offset == 4'd0));
        for (int k = 0; k < 3; k++)
          if (res.ent.pay.cs[k].valid && (res.ent.pay.cs[k].offset == 4'd0)) has_off0 = 1'b1;
        if (!has_off0) res.ent.pay.carried = 1'b0;
      end
    end
    return res;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

endpackage

`default_nettype wire
