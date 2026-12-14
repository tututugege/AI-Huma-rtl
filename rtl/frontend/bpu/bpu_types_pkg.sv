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
    ftb_ent_t ent; logic slot_found; logic [FTB_SLOT_W-1:0] slot_idx; logic [1:0] slot_ctr; logic used_far_tail;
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

  // BTB-X heterogeneous slot upsert (exact match to BpuFtb::upsert_branch)
  //   - slots 0..2: BR_DIRECT only (12b signed halfword relative offset from bpc)
  //   - slot 3: tail slot (BR_DIRECT or unconditional jump; 20b + FarHi-16)
  function automatic ftb_upsert_res_t ftb_upsert_branch(input logic [XLEN_BITS-1:0] base,
                                                        input ftb_ent_t ent,
                                                        input ftb_br_upd_t b,
                                                        input far_hi_state_t far_st,
                                                        input logic [FTB_FAR_W-1:0] far_sel_idx);
    ftb_upsert_res_t res;
    logic [FTB_VA_BITS-1:0] base_va, tgt_va, bpc_va;
    logic [FTB_VA_BITS:0]   diff39;
    logic                   off12_ok, tgt20_ok, is_far_upd;
    logic [11:0]            off12_val;
    logic [19:0]            tgt20_val;
    logic                   hit_found, free_found, has_off0;
    logic [FTB_SLOT_W-1:0]  hit_k, free_k, pos;
    logic [2:0]             min_c;

    res = '0;
    res.ent = ent;

    base_va    = sv39_pack(base);
    tgt_va     = sv39_pack(b.target);
    bpc_va     = (b.offset == 4'd0 && b.carried) ? (base_va - FTB_VA_BITS'(1))
                                                 : (base_va + FTB_VA_BITS'(b.offset));
    diff39     = {tgt_va[FTB_VA_BITS-1], tgt_va} - {bpc_va[FTB_VA_BITS-1], bpc_va};
    off12_ok   = (diff39[FTB_VA_BITS:11] == {(FTB_VA_BITS - 10){diff39[11]}});
    off12_val  = off12_ok ? diff39[11:0] : 12'd0;
    tgt20_ok   = (base_va[FTB_VA_BITS-1:20] == tgt_va[FTB_VA_BITS-1:20]);
    tgt20_val  = tgt_va[19:0];
    is_far_upd = b.actual_dir && (b.br_type != BR_RET) && !tgt20_ok;

    if (b.br_type == BR_DIRECT) begin
      hit_found = 1'b0; hit_k = '0;
      free_found = 1'b0; free_k = '0;
      for (int k = 0; k < 3; k++) begin
        if (!hit_found && ent.pay.cs[k].valid && (ent.pay.cs[k].offset == b.offset)) begin
          hit_found = 1'b1; hit_k = FTB_SLOT_W'(k);
        end
        if (!free_found && !ent.pay.cs[k].valid) begin
          free_found = 1'b1; free_k = FTB_SLOT_W'(k);
        end
      end
      if (!hit_found && ent.pay.ts.valid && (ent.pay.ts.offset == b.offset)) begin
        hit_found = 1'b1; hit_k = 2'd3;
      end
      if (!free_found && !ent.pay.ts.valid) begin
        free_found = 1'b1; free_k = 2'd3;
      end

      if (hit_found) begin
        if (hit_k < 2'd3) begin
          btbx_cond_slot_t nc;
          nc = ent.pay.cs[hit_k];
          if (b.actual_dir) nc.off12 = off12_val;
          nc.ctr = b.actual_dir ? ((nc.ctr < 2'd3) ? (nc.ctr + 2'd1) : 2'd3)
                                : ((nc.ctr > 2'd0) ? (nc.ctr - 2'd1) : 2'd0);
          res.ent.pay.cs[hit_k] = nc;
          res.slot_ctr          = nc.ctr;
        end else begin
          btbx_tail_slot_t nt;
          nt         = ent.pay.ts;
          nt.br_type = BR_DIRECT;
          nt.is_rvc  = b.is_rvc;
          if (b.actual_dir) begin
            nt.is_far  = is_far_upd;
            nt.far_idx = is_far_upd ? far_sel_idx : '0;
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
        pos = free_found ? free_k : 2'd0;
        if (!free_found) begin
          min_c = 3'd7;
          for (int k = 0; k < 3; k++) begin
            if ({1'b0, ent.pay.cs[k].ctr} < min_c) begin
              min_c = {1'b0, ent.pay.cs[k].ctr}; pos = FTB_SLOT_W'(k);
            end
          end
          if ((ent.pay.ts.br_type == BR_DIRECT) && ({1'b0, ent.pay.ts.ctr} < min_c)) begin
            min_c = {1'b0, ent.pay.ts.ctr}; pos = 2'd3;
          end
        end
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
            far_idx: is_far_upd ? far_sel_idx : '0,
            tgt20:   tgt20_val
          };
          res.slot_ctr      = b.actual_dir ? 2'd2 : 2'd1;
          res.used_far_tail = is_far_upd;
        end
        res.slot_found = 1'b1;
        res.slot_idx   = pos;
      end
    end else begin
      // Unconditional jump -> strictly tail slot 3
      for (int k = 0; k < 3; k++) begin
        if (res.ent.pay.cs[k].valid && (res.ent.pay.cs[k].offset == b.offset))
          res.ent.pay.cs[k] = '0;
      end
      if (res.ent.pay.ts.valid && (res.ent.pay.ts.offset == b.offset)) begin
        btbx_tail_slot_t nt;
        nt         = res.ent.pay.ts;
        nt.br_type = b.br_type;
        nt.is_rvc  = b.is_rvc;
        nt.ctr     = 2'd3;
        if (b.actual_dir) begin
          nt.is_far  = is_far_upd;
          nt.far_idx = is_far_upd ? far_sel_idx : '0;
          nt.tgt20   = tgt20_val;
          res.used_far_tail = is_far_upd;
        end
        res.ent.pay.ts = nt;
      end else begin
        // Rescue existing BR_DIRECT in slot 3 into a free conditional slot 0..2 if off12 fits
        if (res.ent.pay.ts.valid && (res.ent.pay.ts.br_type == BR_DIRECT)) begin
          logic                   fc_found, use_far_old, r_ok;
          logic [1:0]             fc_k;
          logic [17:0]            old_hi18;
          logic [FTB_VA_BITS-1:0] old_tgt_va, old_bpc_va;
          logic [FTB_VA_BITS:0]   r_diff39;
          fc_found = 1'b0; fc_k = 2'd0;
          for (int k = 0; k < 3; k++) begin
            if (!fc_found && !res.ent.pay.cs[k].valid) begin
              fc_found = 1'b1; fc_k = 2'(k);
            end
          end
          if (fc_found) begin
            use_far_old = res.ent.pay.ts.is_far && far_st.valid[res.ent.pay.ts.far_idx];
            old_hi18    = use_far_old ? far_st.hi18[res.ent.pay.ts.far_idx] : base_va[FTB_VA_BITS-1:20];
            old_tgt_va  = {old_hi18, res.ent.pay.ts.tgt20};
            old_bpc_va  = (res.ent.pay.ts.offset == 4'd0 && res.ent.pay.carried)
                          ? (base_va - FTB_VA_BITS'(1))
                          : (base_va + FTB_VA_BITS'(res.ent.pay.ts.offset));
            r_diff39    = {old_tgt_va[FTB_VA_BITS-1], old_tgt_va} - {old_bpc_va[FTB_VA_BITS-1], old_bpc_va};
            r_ok        = (r_diff39[FTB_VA_BITS:11] == {(FTB_VA_BITS - 10){r_diff39[11]}});
            if (r_ok) begin
              res.ent.pay.cs[fc_k] = '{
                valid:  1'b1,
                offset: res.ent.pay.ts.offset,
                ctr:    res.ent.pay.ts.ctr,
                off12:  r_diff39[11:0]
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
          far_idx: is_far_upd ? far_sel_idx : '0,
          tgt20:   tgt20_val
        };
        res.used_far_tail = is_far_upd;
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
