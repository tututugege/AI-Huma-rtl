// Ref: front-end/BPU/BPU_pipe.h & BpuFtb.h
// Area-Saver Smart-uFTB: 32x8w=256 Compact 2-Slot FF (88b/e: 1b v + 13b tag + 58b pay + 14b pre + 2b rrpv)
// W0/C0 pre-decoded write/clear + 1-cycle delayed S0->S1 EXCL3 4-tier 2-bit SRRIP (0 S0 critical path!)
`default_nettype none

module bpu_uftb import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                                        clk,
  input  logic                                        rst_n,
  // 0-cycle combinational S0 lookup (58b Compact 2-Slot payload + 14b W0 pre-folded helper)
  input  logic [FTB_S0_TAG_W+$clog2(FTB_S0_SETS)-1:0] rd_w18,
  output logic                                        rd_hit,
  output uftb_pay_t                                   rd_pay,
  output ftb0_pre_t                                   rd_pre,
  // 1-cycle delayed S0->S1 EXCL3 read-hit touch inputs (only rd_valid_q uses rd_touch_en!)
  input  logic                                        rd_touch_en,
  input  logic                                        rd_ah_cold,
  input  logic                                        rd_aftb_hit,
  // Registered W0 write input (from bpu_ftb_arrays uftb_wr_*_q; priority: commit mirror > S2/S3 FastFill)
  input  logic                                        wr_en,
  input  logic [FTB_S0_TAG_W+$clog2(FTB_S0_SETS)-1:0] wr_w18,
  input  btbx_pay_t                                   wr_pay,
  input  logic                                        wr_has_taken,
  input  logic                                        wr_is_fastfill,
  input  logic                                        wr_is_ah_cold,
  input  logic [3:0]                                  wr_pref_off,
  // Registered C0 predecode false-branch slot clear input (from bpu_ftb_arrays uftb_clr_*_q)
  input  logic                                        clr_en,
  input  logic [FTB_S0_TAG_W+$clog2(FTB_S0_SETS)-1:0] clr_w18,
  input  logic [3:0]                                  clr_off
);

  localparam int SETS      = FTB_S0_SETS;   // 32
  localparam int WAYS      = FTB_S0_WAYS;   // 8
  localparam int TAG_W     = FTB_S0_TAG_W;  // 13
  localparam int SET_W     = $clog2(SETS);  // 5
  localparam int WAY_W     = $clog2(WAYS);  // 3
  localparam int EX_META_W = 14;            // {s0.v, s0.off, s0.orig, s1.v, s1.off, s1.orig}

  function automatic logic [1:0] sat_add2(input logic [1:0] a, input logic [1:0] b);
    logic [2:0] s;
    s = {1'b0, a} + {1'b0, b};
    return s[2] ? 2'd3 : s[1:0];
  endfunction

  // Separated FF arrays (1D unpacked only; total 256 x 88b = 22,528 FFs, -38.8% vs 4-slot 64x4w!)
  uftb_pay_t [WAYS-1:0]            pay_q   [SETS];
  ftb0_pre_t [WAYS-1:0]            pre_q   [SETS];
  logic [WAYS-1:0][TAG_W-1:0]      tag_q   [SETS];
  logic [SETS-1:0][WAYS-1:0]       valid_q;
  logic [SETS-1:0][WAYS-1:0][1:0]  rrpv_q;

  // Stage S0->S1 1-cycle delayed EXCL3 read-hit touch register (0 S0 timing cost)
  logic             rd_valid_q;
  logic             rd_ah_cold_q;
  logic             rd_aftb_hit_q;
  logic [SET_W-1:0] rd_set_q;
  logic [WAY_W-1:0] rd_way_q;

  // Stage W0 -> W1 & C0 -> C1 pre-decoded pipeline registers (pure FF drives 32-set array)
  logic             w1_fire_q, w1_fire_d;
  logic [SET_W-1:0] w1_set_q;
  logic [WAY_W-1:0] w1_way_q, w1_way_d;
  logic [WAYS-1:0]  w1_woh_q, w1_woh_d;
  logic [TAG_W-1:0] w1_tag_q;
  uftb_pay_t        w1_pay_q, w1_pay_d;
  ftb0_pre_t        w1_pre_q, w1_pre_d;
  logic [1:0]       w1_ins_rrpv_q, w1_ins_rrpv_d;
  logic [1:0]       w1_age_delta_q, w1_age_delta_d;

  logic             c1_fire_q, c1_fire_d;
  logic [SET_W-1:0] c1_set_q;
  logic [WAYS-1:0]  c1_woh_q, c1_woh_d;
  logic [1:0]       c1_smask_q, c1_smask_d;
  logic             c1_kill_way_q, c1_kill_way_d;
  logic             c1_kill_car_q, c1_kill_car_d;

  logic [SET_W-1:0] rd_s, wr_s, clr_s;
  logic [TAG_W-1:0] rd_tg, wr_tg, clr_tg;

  assign rd_s   = rd_w18[SET_W-1:0] ^ rd_w18[2*SET_W-1:SET_W];
  assign wr_s   = wr_w18[SET_W-1:0] ^ wr_w18[2*SET_W-1:SET_W];
  assign clr_s  = clr_w18[SET_W-1:0] ^ clr_w18[2*SET_W-1:SET_W];
  assign rd_tg  = rd_w18[SET_W +: TAG_W];
  assign wr_tg  = wr_w18[SET_W +: TAG_W];
  assign clr_tg = clr_w18[SET_W +: TAG_W];

  // ---- Stage W0 t=0 Parallel Pre-Compute from pure FF wr_w18 + wr_pay + wr_pref_off ----
  // Completely decouples 14b adders, 7b score compares, 4b offset compares, k1 & fallback k2 from tag/RRPV lookup!
  logic [3:0]      src_v;
  logic [3:0][3:0] src_off;
  logic [3:0][2:0] src_f_lo;
  logic [3:0][1:0] src_carry;
  logic [3:0]      src_off_in_rng;
  logic [3:0][3:0] src_sc_gt;  // src_sc_gt[i][j] = (src_sc[i] > src_sc[j])
  logic [3:0][3:0] src_off_lt; // src_off_lt[i][j] = (src_off[j] < src_off[i])
  logic [3:0][3:0] src_off_ne; // src_off_ne[i][j] = (src_off[i] != src_off[j])
  logic            t0_k1_v, t0_k2_fb_v;
  logic [1:0]      t0_k1, t0_k2_fb;

  always_comb begin
    logic [11:0]     base_lo;
    logic [4:0]      nslots;
    logic [3:0][6:0] src_sc;
    logic [6:0]      bsc1, bsc2;

    base_lo = wr_w18[11:0];
    nslots  = (&base_lo[10:4]) ? (5'd16 - {1'b0, base_lo[3:0]}) : 5'd16;
    for (int k = 0; k < 3; k++) begin
      logic        is_car_k;
      logic [13:0] sd_k, s14_k;
      src_v[k]          = wr_pay.cs[k].valid;
      src_off[k]        = wr_pay.cs[k].offset;
      src_sc[k]         = {1'b0, wr_pay.cs[k].ctr, ~wr_pay.cs[k].offset};
      is_car_k          = (wr_pay.cs[k].offset == 4'd0) && wr_pay.carried;
      sd_k              = is_car_k ? 14'h3fff : {10'd0, wr_pay.cs[k].offset};
      s14_k             = {2'b00, base_lo} + {{2{wr_pay.cs[k].off12[11]}}, wr_pay.cs[k].off12} + sd_k;
      src_f_lo[k]       = (s14_k[2:0] ^ s14_k[5:3]) ^ (s14_k[8:6] ^ s14_k[11:9]);
      src_carry[k]      = s14_k[13:12];
      src_off_in_rng[k] = is_car_k || ({1'b0, wr_pay.cs[k].offset} < nslots);
    end
    src_v[3]          = wr_pay.ts.valid;
    src_off[3]        = wr_pay.ts.offset;
    src_sc[3]         = (wr_pay.ts.br_type != BR_DIRECT)
                        ? {1'b1, 2'b00, ~wr_pay.ts.offset}
                        : {1'b0, wr_pay.ts.ctr, ~wr_pay.ts.offset};
    src_f_lo[3]       = fold3_tgt20(wr_pay.ts.tgt20);
    src_carry[3]      = 2'd0;
    src_off_in_rng[3] = ((wr_pay.ts.offset == 4'd0) && wr_pay.carried) || ({1'b0, wr_pay.ts.offset} < nslots);

    for (int i = 0; i < 4; i++) begin
      for (int j = 0; j < 4; j++) begin
        src_sc_gt[i][j]  = (src_sc[i] > src_sc[j]);
        src_off_lt[i][j] = (src_off[j] < src_off[i]);
        src_off_ne[i][j] = (src_off[i] != src_off[j]);
      end
    end

    // k1 (independent of hit_f/ex_meta!)
    t0_k1_v = 1'b0; t0_k1 = 2'd0; bsc1 = 7'd0;
    for (int k = 0; k < 4; k++) begin
      if (!t0_k1_v && src_v[k] && (src_off[k] == wr_pref_off)) begin
        t0_k1_v = 1'b1; t0_k1 = 2'(k);
      end
    end
    if (!t0_k1_v) begin
      for (int k = 0; k < 4; k++) begin
        if (src_v[k] && (!t0_k1_v || (src_sc[k] > bsc1))) begin
          t0_k1_v = 1'b1; t0_k1 = 2'(k); bsc1 = src_sc[k];
        end
      end
    end

    // Fallback k2 (used when !hit_f or no existing slot != k1; independent of hit_f/ex_meta!)
    t0_k2_fb_v = 1'b0; t0_k2_fb = 2'd0; bsc2 = 7'd0;
    if (t0_k1_v) begin
      for (int k = 0; k < 4; k++) begin
        if ((2'(k) != t0_k1) && src_v[k] && (!t0_k2_fb_v || (src_sc[k] > bsc2))) begin
          t0_k2_fb_v = 1'b1; t0_k2_fb = 2'(k); bsc2 = src_sc[k];
        end
      end
    end
  end

  // ---- Stage W0 Part A: Set lookup, C1->RD->W1 bypass, tag compare & parallel 14b ex_meta mux ----
  logic [WAYS-1:0]              w0_v_cur, w0_m_wr, w0_hit_oh;
  logic [WAYS-1:0][1:0]         w0_r_cur;
  logic                         w0_hit_f;
  logic [EX_META_W-1:0]         w0_ex_ways [WAYS];
  logic [EX_META_W-1:0]         w0_ex_meta;

  always_comb begin
    logic [WAYS-1:0][TAG_W-1:0] t_cur;
    w0_v_cur = valid_q[wr_s];
    t_cur    = tag_q[wr_s];
    w0_r_cur = rrpv_q[wr_s];

    if (c1_fire_q && c1_kill_way_q && (c1_set_q == wr_s)) begin
      w0_v_cur = w0_v_cur & ~c1_woh_q;
    end
    if (rd_valid_q && (rd_set_q == wr_s)) begin
      w0_r_cur[rd_way_q] = uftb_excl3_rd_rrpv(w0_r_cur[rd_way_q], rd_ah_cold_q, rd_aftb_hit_q);
    end
    if (w1_fire_q && (w1_set_q == wr_s)) begin
      w0_v_cur[w1_way_q] = 1'b1;
      t_cur[w1_way_q]    = w1_tag_q;
      for (int w = 0; w < WAYS; w++) begin
        w0_r_cur[w] = sat_add2(w0_r_cur[w], w1_age_delta_q);
      end
      w0_r_cur[w1_way_q] = w1_ins_rrpv_q;
    end

    for (int w = 0; w < WAYS; w++) begin
      logic w1_hw, c1_hw;
      w1_hw = w1_fire_q && (w1_set_q == wr_s) && w1_woh_q[w];
      c1_hw = !w1_hw && c1_fire_q && (c1_set_q == wr_s) && c1_woh_q[w];
      w0_m_wr[w]    = w0_v_cur[w] && (t_cur[w] == wr_tg);
      w0_ex_ways[w] = w1_hw
                      ? {w1_pay_q.s0.valid, w1_pay_q.s0.offset, w1_pay_q.s0.orig_slot,
                         w1_pay_q.s1.valid, w1_pay_q.s1.offset, w1_pay_q.s1.orig_slot}
                      : {(pay_q[wr_s][w].s0.valid && !(c1_hw && c1_smask_q[0])),
                         pay_q[wr_s][w].s0.offset, pay_q[wr_s][w].s0.orig_slot,
                         (pay_q[wr_s][w].s1.valid && !(c1_hw && c1_smask_q[1])),
                         pay_q[wr_s][w].s1.offset, pay_q[wr_s][w].s1.orig_slot};
    end
  end

  ttg_first_set #(.N(WAYS)) u_w0_hit_fs (
    .req(w0_m_wr), .any(w0_hit_f), .onehot(w0_hit_oh)
  );
  // Selects 14b existing metadata straight from hit_oh (zero dependency on rrpv_q/vic_w/sel_w!)
  ttg_onehot_mux #(.N(WAYS), .W(EX_META_W)) u_w0_ex_mux (
    .sel(w0_hit_oh), .data(w0_ex_ways), .out(w0_ex_meta)
  );

  // ---- Stage W0 Part B: SRRIP victim/RRPV (parallel with Compact 2-Slot pack!) ----
  always_comb begin
    logic [WAYS-1:0]  m_inv, m_r3, m_r2, m_r1, vic_mask;
    logic [WAY_W-1:0] hit_w, inv_w, vic_w, sel_w;
    logic             inv_f, vic_f, any3, any2, any1;
    logic [1:0]       age_delta, new_rrpv;

    for (int w = 0; w < WAYS; w++) begin
      m_inv[w] = !w0_v_cur[w];
      m_r3[w]  = (w0_r_cur[w] == 2'd3);
      m_r2[w]  = (w0_r_cur[w] == 2'd2);
      m_r1[w]  = (w0_r_cur[w] == 2'd1);
    end
    any3     = |m_r3;
    any2     = |m_r2;
    any1     = |m_r1;
    vic_mask = any3 ? m_r3 : (any2 ? m_r2 : (any1 ? m_r1 : {WAYS{1'b1}}));

    hit_w = '0; inv_f = 1'b0; inv_w = '0; vic_f = 1'b0; vic_w = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (w0_hit_oh[w])          hit_w = WAY_W'(w);
      if (!inv_f && m_inv[w])    begin inv_f = 1'b1; inv_w = WAY_W'(w); end
      if (!vic_f && vic_mask[w]) begin vic_f = 1'b1; vic_w = WAY_W'(w); end
    end

    sel_w     = w0_hit_f ? hit_w : (inv_f ? inv_w : vic_w);
    age_delta = (!w0_hit_f && !inv_f) ? (any3 ? 2'd0 : (any2 ? 2'd1 : (any1 ? 2'd2 : 2'd3))) : 2'd0;

    if (!w0_hit_f) begin
      new_rrpv = wr_is_ah_cold ? 2'd0 : 2'd2;
    end else if (wr_is_ah_cold && wr_has_taken) begin
      new_rrpv = 2'd0;
    end else if (!wr_is_ah_cold && wr_is_fastfill) begin
      new_rrpv = (w0_r_cur[hit_w] == 2'd3) ? 2'd2 : w0_r_cur[hit_w];
    end else begin
      new_rrpv = w0_r_cur[hit_w];
    end

    w1_way_d       = sel_w;
    w1_woh_d       = WAYS'(1) << sel_w;
    w1_ins_rrpv_d  = new_rrpv;
    w1_age_delta_d = age_delta;
  end

  // ---- Stage W0 Part C: Ultra-shallow Compact 2-Slot pack & 14b pre mux (zero adders/7b-cmps!) ----
  always_comb begin
    logic       ex_s0_v, ex_s1_v, ex_match_pref, k2_ex_v, k2_v, any_v, has_off0, c0_v, c1_v;
    logic [3:0] ex_s0_off, ex_s1_off;
    logic [1:0] ex_s0_orig, ex_s1_orig, k2_ex, k2_sel, c0, c1;
    logic [3:0] ex_has_k, cand_ex, keep_mask;
    logic [2:0] win_ex;

    {ex_s0_v, ex_s0_off, ex_s0_orig, ex_s1_v, ex_s1_off, ex_s1_orig} = w0_ex_meta;
    for (int k = 0; k < 4; k++) begin
      ex_has_k[k] = (ex_s0_v && (ex_s0_orig == 2'(k))) || (ex_s1_v && (ex_s1_orig == 2'(k)));
      cand_ex[k]  = (2'(k) != t0_k1) && ex_has_k[k] && src_v[k];
    end
    ex_match_pref = (ex_s0_v && (ex_s0_off == wr_pref_off)) || (ex_s1_v && (ex_s1_off == wr_pref_off));

    // 2-gate max-score select among cand_ex using precomputed src_sc_gt (ties broken by smaller k!)
    win_ex = 3'b000;
    for (int k = 0; k < 3; k++) begin
      logic ok;
      ok = cand_ex[k];
      for (int j = 0; j < 4; j++) begin
        if (j < k)      ok = ok && !(cand_ex[j] && !src_sc_gt[k][j]);
        else if (j > k) ok = ok && !(cand_ex[j] &&  src_sc_gt[j][k]);
      end
      win_ex[k] = ok;
    end
    k2_ex_v = w0_hit_f && (|cand_ex);
    k2_ex   = win_ex[0] ? 2'd0 : (win_ex[1] ? 2'd1 : (win_ex[2] ? 2'd2 : 2'd3));
    k2_v    = k2_ex_v || t0_k2_fb_v;
    k2_sel  = k2_ex_v ? k2_ex : t0_k2_fb;

    keep_mask = 4'b0000;
    if (!wr_has_taken) begin
      if (w0_hit_f && ex_match_pref) keep_mask = ex_has_k & src_v;
    end else if (t0_k1_v) begin
      keep_mask[t0_k1] = 1'b1;
      if (k2_v) keep_mask[k2_sel] = 1'b1;
    end

    // Canonical packing of keep_mask (|keep_mask| <= 2) into uftb_pay_t (s0 = cond, s1 = tail or 2nd cond)
    any_v    = |keep_mask;
    w1_pay_d = '0;
    c0_v = 1'b0; c0 = 2'd0;
    c1_v = 1'b0; c1 = 2'd0;
    for (int k = 0; k < 3; k++) begin
      if (keep_mask[k]) begin
        if (!c0_v) begin c0_v = 1'b1; c0 = 2'(k); end
        else       begin c1_v = 1'b1; c1 = 2'(k); end
      end
    end
    if (c0_v) begin
      w1_pay_d.s0 = '{
        valid:     1'b1,
        offset:    wr_pay.cs[c0].offset,
        bias:      wr_pay.cs[c0].ctr[1],
        orig_slot: c0,
        off12:     wr_pay.cs[c0].off12
      };
    end
    if (keep_mask[3]) begin
      w1_pay_d.s1 = '{
        valid:     1'b1,
        offset:    wr_pay.ts.offset,
        bias:      wr_pay.ts.ctr[1],
        orig_slot: 2'd3,
        is_rvc:    wr_pay.ts.is_rvc,
        br_type:   wr_pay.ts.br_type,
        is_far:    wr_pay.ts.is_far,
        far_idx:   wr_pay.ts.far_idx,
        tgt20:     wr_pay.ts.tgt20
      };
    end else if (c1_v) begin
      w1_pay_d.s1 = '{
        valid:     1'b1,
        offset:    wr_pay.cs[c1].offset,
        bias:      wr_pay.cs[c1].ctr[1],
        orig_slot: c1,
        is_rvc:    1'b0,
        br_type:   BR_DIRECT,
        is_far:    1'b0,
        far_idx:   '0,
        tgt20:     {8'd0, wr_pay.cs[c1].off12}
      };
    end
    has_off0         = (w1_pay_d.s0.valid && (w1_pay_d.s0.offset == 4'd0)) ||
                       (w1_pay_d.s1.valid && (w1_pay_d.s1.offset == 4'd0));
    w1_pay_d.carried = has_off0 && wr_pay.carried;

    // Pure 4:1 mux of t=0 pre-folded src_pre + pre-compared off_lt/off_ne (zero comparators here!)
    w1_pre_d              = '0;
    w1_pre_d.f_lo0        = src_f_lo[w1_pay_d.s0.orig_slot];
    w1_pre_d.carry0       = src_carry[w1_pay_d.s0.orig_slot];
    w1_pre_d.off_in_rng[0]= src_off_in_rng[w1_pay_d.s0.orig_slot];
    w1_pre_d.f_lo1        = src_f_lo[w1_pay_d.s1.orig_slot];
    w1_pre_d.carry1       = src_carry[w1_pay_d.s1.orig_slot];
    w1_pre_d.off_in_rng[1]= src_off_in_rng[w1_pay_d.s1.orig_slot];
    w1_pre_d.s1_before_s0 = src_off_lt[w1_pay_d.s0.orig_slot][w1_pay_d.s1.orig_slot];
    w1_pre_d.off_neq      = src_off_ne[w1_pay_d.s0.orig_slot][w1_pay_d.s1.orig_slot];

    w1_fire_d = wr_en && any_v && (w0_hit_f || wr_has_taken);
  end

  // ---- Stage C0: pre-decode clear way & 2b slot mask (exact C1->W1 in-flight bypass) ----
  always_comb begin
    logic [WAYS-1:0]  m_clr;
    logic [WAY_W-1:0] clr_w;
    logic             clr_f, any_rem, c_w1_sel, c_c1_sel;
    logic [1:0]       smask;
    logic             c_v0, c_v1;
    logic [3:0]       c_o0, c_o1;

    m_clr = '0; clr_f = 1'b0; clr_w = '0;
    for (int w = 0; w < WAYS; w++) begin
      logic             c_w1_hw, c_c1_hw, ev;
      logic [TAG_W-1:0] etg;
      c_w1_hw  = w1_fire_q && (w1_set_q == clr_s) && w1_woh_q[w];
      c_c1_hw  = !c_w1_hw && c1_fire_q && (c1_set_q == clr_s) && c1_woh_q[w];
      ev       = c_w1_hw ? 1'b1 : (c_c1_hw && c1_kill_way_q ? 1'b0 : valid_q[clr_s][w]);
      etg      = c_w1_hw ? w1_tag_q : tag_q[clr_s][w];
      m_clr[w] = ev && (etg == clr_tg);
      if (!clr_f && m_clr[w]) begin clr_f = 1'b1; clr_w = WAY_W'(w); end
    end
    c_w1_sel = w1_fire_q && (w1_set_q == clr_s) && (w1_way_q == clr_w);
    c_c1_sel = !c_w1_sel && c1_fire_q && (c1_set_q == clr_s) && c1_woh_q[clr_w];
    c_v0     = c_w1_sel ? w1_pay_q.s0.valid  : (pay_q[clr_s][clr_w].s0.valid && !(c_c1_sel && c1_smask_q[0]));
    c_o0     = c_w1_sel ? w1_pay_q.s0.offset : pay_q[clr_s][clr_w].s0.offset;
    c_v1     = c_w1_sel ? w1_pay_q.s1.valid  : (pay_q[clr_s][clr_w].s1.valid && !(c_c1_sel && c1_smask_q[1]));
    c_o1     = c_w1_sel ? w1_pay_q.s1.offset : pay_q[clr_s][clr_w].s1.offset;

    smask = 2'b00; any_rem = 1'b0;
    if (clr_f) begin
      if (c_v0 && (c_o0 == clr_off)) smask[0] = 1'b1;
      else if (c_v0)                 any_rem  = 1'b1;
      if (c_v1 && (c_o1 == clr_off)) smask[1] = 1'b1;
      else if (c_v1)                 any_rem  = 1'b1;
    end

    c1_fire_d     = clr_en && clr_f && (|smask);
    c1_woh_d      = WAYS'(1) << clr_w;
    c1_smask_d    = smask;
    c1_kill_way_d = !any_rem;
    c1_kill_car_d = !any_rem || (clr_off == 4'd0);
  end

  // ---- Combinational S0 lookup (32:1 set mux + parallel 8-way 13b tag compare + 72b onehot mux) ----
  logic [WAYS-1:0]               rd_s0_valid, rd_w_match, rd_w_oh;
  logic [WAYS-1:0][TAG_W-1:0]    rd_s0_tag;
  uftb_pay_t [WAYS-1:0]          rd_s0_pay;
  ftb0_pre_t [WAYS-1:0]          rd_s0_pre;
  logic [$bits(uftb_pay_t)-1:0]  rd_way_bits [WAYS];
  logic [$bits(ftb0_pre_t)-1:0]  rd_pre_bits [WAYS];
  logic [$bits(uftb_pay_t)-1:0]  rd_m_bits;
  logic [$bits(ftb0_pre_t)-1:0]  rd_pre_m_bits;
  logic [WAY_W-1:0]              rd_way_bin;

  assign rd_s0_valid = valid_q[rd_s];
  assign rd_s0_tag   = tag_q[rd_s];
  assign rd_s0_pay   = pay_q[rd_s];
  assign rd_s0_pre   = pre_q[rd_s];
  for (genvar w = 0; w < WAYS; w++) begin : g_rd_way
    assign rd_w_match[w]  = rd_s0_valid[w] && (rd_s0_tag[w] == rd_tg);
    assign rd_way_bits[w] = rd_s0_pay[w];
    assign rd_pre_bits[w] = rd_s0_pre[w];
  end
  ttg_first_set #(.N(WAYS)) u_rd_hit_fs (
    .req(rd_w_match), .any(rd_hit), .onehot(rd_w_oh)
  );
  ttg_onehot_mux #(.N(WAYS), .W($bits(uftb_pay_t))) u_rd_way_mux (
    .sel(rd_w_oh), .data(rd_way_bits), .out(rd_m_bits)
  );
  ttg_onehot_mux #(.N(WAYS), .W($bits(ftb0_pre_t))) u_rd_pre_mux (
    .sel(rd_w_oh), .data(rd_pre_bits), .out(rd_pre_m_bits)
  );
  assign rd_pay = uftb_pay_t'(rd_m_bits);
  assign rd_pre = ftb0_pre_t'(rd_pre_m_bits);

  always_comb begin
    rd_way_bin = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (rd_w_oh[w]) rd_way_bin = WAY_W'(w);
    end
  end

  // ---- Pipeline registers: W0->W1, C0->C1, and S0->S1 EXCL3 rd_q ----
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      w1_fire_q      <= 1'b0; w1_set_q <= '0; w1_way_q <= '0; w1_woh_q <= '0; w1_tag_q <= '0;
      w1_pay_q       <= '0; w1_pre_q <= '0; w1_ins_rrpv_q <= 2'd3; w1_age_delta_q <= 2'd0;
      c1_fire_q      <= 1'b0; c1_set_q <= '0; c1_woh_q <= '0; c1_smask_q <= '0;
      c1_kill_way_q  <= 1'b0; c1_kill_car_q <= 1'b0;
      rd_valid_q     <= 1'b0; rd_ah_cold_q <= 1'b0; rd_aftb_hit_q <= 1'b0;
      rd_set_q       <= '0; rd_way_q <= '0;
    end else begin
      w1_fire_q <= w1_fire_d;
      if (w1_fire_d) begin
        w1_set_q       <= wr_s;
        w1_way_q       <= w1_way_d;
        w1_woh_q       <= w1_woh_d;
        w1_tag_q       <= wr_tg;
        w1_pay_q       <= w1_pay_d;
        w1_pre_q       <= w1_pre_d;
        w1_ins_rrpv_q  <= w1_ins_rrpv_d;
        w1_age_delta_q <= w1_age_delta_d;
      end
      c1_fire_q <= c1_fire_d;
      if (c1_fire_d) begin
        c1_set_q      <= clr_s;
        c1_woh_q      <= c1_woh_d;
        c1_smask_q    <= c1_smask_d;
        c1_kill_way_q <= c1_kill_way_d;
        c1_kill_car_q <= c1_kill_car_d;
      end
      // Only 1-bit rd_valid_q depends on rd_touch_en (s0_go); payload fields load cleanly on rd_hit!
      rd_valid_q <= rd_touch_en && rd_hit;
      if (rd_hit) begin
        rd_ah_cold_q  <= rd_ah_cold;
        rd_aftb_hit_q <= rd_aftb_hit;
        rd_set_q      <= rd_s;
        rd_way_q      <= rd_way_bin;
      end
    end
  end

  // ---- Stage W1 / C1 / RD: array updates (W1 wins over C1 & RD on same set/way) ----
  logic [1:0] r_rd_new;
  assign r_rd_new = uftb_excl3_rd_rrpv(rrpv_q[rd_set_q][rd_way_q], rd_ah_cold_q, rd_aftb_hit_q);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q <= '0;
      rrpv_q  <= '1; // Reset all RRPV to 2'd3
    end else begin
      if (c1_fire_q && c1_kill_way_q) begin
        for (int w = 0; w < WAYS; w++) begin
          if (c1_woh_q[w]) valid_q[c1_set_q][w] <= 1'b0;
        end
      end
      if (w1_fire_q) begin
        for (int w = 0; w < WAYS; w++) begin
          if (w1_woh_q[w]) valid_q[w1_set_q][w] <= 1'b1;
        end
      end

      // EXCL3 2-bit RRPV update (exact order: RD touch first, then W1 aging + W1 insert!)
      if (w1_fire_q) begin
        for (int w = 0; w < WAYS; w++) begin
          rrpv_q[w1_set_q][w] <= w1_woh_q[w] ? w1_ins_rrpv_q
            : sat_add2((rd_valid_q && (rd_set_q == w1_set_q) && (rd_way_q == WAY_W'(w)))
                       ? r_rd_new : rrpv_q[w1_set_q][w], w1_age_delta_q);
        end
      end
      if (rd_valid_q && !(w1_fire_q && (w1_set_q == rd_set_q))) begin
        rrpv_q[rd_set_q][rd_way_q] <= r_rd_new;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (c1_fire_q) begin
        for (int w = 0; w < WAYS; w++) begin
          if (c1_woh_q[w]) begin
            if (c1_smask_q[0]) pay_q[c1_set_q][w].s0.valid <= 1'b0;
            if (c1_smask_q[1]) pay_q[c1_set_q][w].s1.valid <= 1'b0;
            if (c1_kill_car_q) pay_q[c1_set_q][w].carried  <= 1'b0;
          end
        end
      end
      if (w1_fire_q) begin
        for (int w = 0; w < WAYS; w++) begin
          if (w1_woh_q[w]) begin
            tag_q[w1_set_q][w] <= w1_tag_q;
            pay_q[w1_set_q][w] <= w1_pay_q;
            pre_q[w1_set_q][w] <= w1_pre_q;
          end
        end
      end
    end
  end

endmodule
`default_nettype wire
