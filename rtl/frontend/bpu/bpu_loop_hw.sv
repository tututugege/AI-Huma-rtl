// Ref: front-end/BPU/BpuLoopHw.h  struct LoopPredHw (64e 16x4 FF + direct-indexed 64e speculative overlay)
`default_nettype none

// Hardware-clean bounded 64-entry (16x4 FF) Loop Predictor with direct-indexed 64-entry speculative overlay:
//   - Base table (64 x 50b FF): architectural state updated 1 branch/cycle from pure-FF BRQ T1 (train_t1_*_q)
//   - Direct-indexed overlay (64 x 21b FF): {ovl_v[64], spec_iter[64], inflight_cnt[64]}
//     -> ZERO CAM, ZERO LRU, ZERO eviction; O(1) 1-cycle ovl_v <= '0 clear on refetch!
//   - S3 graduation update (apply_s3): driven 100% from pure-FF r_s3_q.lp_upd (decoupled from S2!)
//   - S2 lookup: t=0 pure-FF S3->S2 bypass + pre-resolved exit_rdy[64] & next_iter[64] (0 14b adders in S2!)
module bpu_loop_hw import ttg_cfg_pkg::*; import bpu_pkg::*; import bpu_stage_pkg::*; import bpu_types_pkg::*; (
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    refetch,
  // S2 lookup (up to 4 conditional slots in one fetch block)
  input  logic [XLEN_BITS-1:0]    s2_base,
  input  logic [FTB_SLOTS-1:0]    s2_sl_cond_v,
  input  logic [3:0]              s2_sl_off   [FTB_SLOTS],
  input  logic                    s2_sl_carried,
  output lp_s2_slot_out_t         s2_lp_o     [FTB_SLOTS],
  // Pure-FF S3 graduation update & S3->S2 bypass (from r_s3_q.valid && !refetch, r_s3_q.lp_upd)
  input  logic                    s3_upd_v,
  input  lp_s2_upd_t              s3_upd_i,
  // Single-branch/cycle pure-FF BRQ T1 commit update (BR_DIRECT only)
  input  logic                    cm_valid,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]    cm_pc,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                    cm_actual_dir,
  input  logic                    cm_pred_dir
);

  localparam logic [LP_ITER_W-1:0] MAX_ITER = {LP_ITER_W{1'b1}}; // 16383
  localparam logic [2:0]           CONF_MAX = 3'd7;
  localparam logic [2:0]           AGE_MAX  = 3'd7;

  typedef struct packed {
    logic                 valid;
    logic [LP_TAG_W-1:0]  tag;
    logic [LP_ITER_W-1:0] past_iter;
    logic [LP_ITER_W-1:0] arch_iter;
    logic [2:0]           conf;
    logic [2:0]           age;
    logic                 dir;
  } lp_ent_t; // 50 bits

  lp_ent_t [LP_N-1:0]             e_q, e_d;
  logic [LP_N-1:0]                ovl_v_q, ovl_v_d;
  logic [LP_N-1:0][LP_ITER_W-1:0] spec_iter_q, spec_iter_d;
  logic [LP_N-1:0][5:0]           inf_cnt_q, inf_cnt_d;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [3:0] lp_set_of(input logic [31:0] w);
    return w[3:0];
  endfunction

  function automatic logic [LP_TAG_W-1:0] lp_tag_of(input logic [31:0] w);
    return w[17:4] ^ w[31:18];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- S2 Lookup: t=0 pure-FF S3 4-entry pre-lookup -> parallel eff_exit_64/eff_next_64 || prefix tag match ----
  // Zero 14b adders/comparators after S3 bypass AND zero S3 match after the 16:1 off_res mux!
  // Explicit 3-level parallel-prefix +1/-1 on w_hi0 eliminates DC's slow serial ripple chain for tg1/tgm1.
  logic [FTB_SLOTS-1:0][LP_ITER_W-1:0] s3_post_p1;
  logic [FTB_SLOTS-1:0]                s3_m_exit;
  logic [LP_N-1:0][LP_ITER_W-1:0]      eff_next_64;
  logic [LP_N-1:0]                     base_conf_64, eff_exit_64;
  lp_s2_slot_out_t                     set_res [LP_SETS];
  lp_s2_slot_out_t                     off_res [LP_SETS];
  lp_s2_slot_out_t                     car_res;

  // Fast 28-bit parallel-prefix +1 / -1 (all-ones / all-zeros prefix tree: 5 shallow stages vs 28b ripple)
  function automatic logic [27:0] inc28_prefix(input logic [27:0] x);
    logic [26:0] p0, p1, p2, p3, p4, p5;
    p0 = x[26:0];
    p1 = p0 & {p0[25:0], 1'b1};
    p2 = p1 & {p1[24:0], 2'b11};
    p3 = p2 & {p2[22:0], 4'hf};
    p4 = p3 & {p3[18:0], 8'hff};
    p5 = p4 & {p4[10:0], 16'hffff};
    return x ^ {p5, 1'b1};
  endfunction

  function automatic logic [27:0] dec28_prefix(input logic [27:0] x);
    logic [26:0] p0, p1, p2, p3, p4, p5;
    p0 = ~x[26:0];
    p1 = p0 & {p0[25:0], 1'b1};
    p2 = p1 & {p1[24:0], 2'b11};
    p3 = p2 & {p2[22:0], 4'hf};
    p4 = p3 & {p3[18:0], 8'hff};
    p5 = p4 & {p4[10:0], 16'hffff};
    return x ^ {p5, 1'b1};
  endfunction

  always_comb begin
    logic [3:0]          base_s, car_s;
    logic [27:0]         w_hi0, w_hi1, w_him1;
    logic [LP_TAG_W-1:0] tg0, tg1, tgm1, car_tg;

    // 1. t=0 pure-FF 4-entry S3 bypass precomputation (4x 64:1 mux + 4x 14b cmp instead of 64x 14b cmp!)
    for (int i = 0; i < LP_N; i++) begin
      base_conf_64[i] = (e_q[i].conf == CONF_MAX) && (e_q[i].past_iter >= LP_ITER_W'(3));
    end
    for (int m = 0; m < FTB_SLOTS; m++) begin
      logic [LP_IDX_W-1:0] mi;
      mi            = s3_upd_i.t[m].idx;
      s3_post_p1[m] = (s3_upd_i.t[m].post_iter == MAX_ITER)
                      ? MAX_ITER : (s3_upd_i.t[m].post_iter + LP_ITER_W'(1));
      s3_m_exit[m]  = base_conf_64[mi] && (s3_upd_i.t[m].post_iter == e_q[mi].past_iter);
    end

    // 2. Parallel eff_next_64 / eff_exit_64 (only 6b constant compare + 4-way AOI -> ready BEFORE wm[0..3]!)
    for (int i = 0; i < LP_N; i++) begin
      logic [LP_ITER_W-1:0] base_iter, base_p1, s3_p1_sel;
      logic                 base_exit, s3_hit, s3_exit_sel;
      base_iter = ovl_v_q[i] ? spec_iter_q[i] : e_q[i].arch_iter;
      base_p1   = (base_iter == MAX_ITER) ? MAX_ITER : (base_iter + LP_ITER_W'(1));
      base_exit = base_conf_64[i] && (base_iter == e_q[i].past_iter);

      s3_hit      = 1'b0;
      s3_p1_sel   = '0;
      s3_exit_sel = 1'b0;
      if (s3_upd_v) begin
        for (int m = 0; m < FTB_SLOTS; m++) begin
          if (s3_upd_i.t[m].valid && (s3_upd_i.t[m].idx == LP_IDX_W'(i))) begin
            s3_hit      = 1'b1;
            s3_p1_sel   = s3_post_p1[m];
            s3_exit_sel = s3_m_exit[m];
          end
        end
      end

      eff_next_64[i] = s3_hit ? s3_p1_sel : base_p1;
      eff_exit_64[i] = s3_hit ? s3_exit_sel : base_exit;
    end

    // 3. Fast prefix +1/-1 & 16-set + carried tag match (finishes in parallel with eff_exit_64!)
    base_s = s2_base[4:1];
    w_hi0  = s2_base[32:5];
    w_hi1  = inc28_prefix(w_hi0);
    w_him1 = dec28_prefix(w_hi0);
    tg0    = w_hi0[13:0]  ^ w_hi0[27:14];
    tg1    = w_hi1[13:0]  ^ w_hi1[27:14];
    tgm1   = w_him1[13:0] ^ w_him1[27:14];

    for (int s = 0; s < LP_SETS; s++) begin
      logic [LP_TAG_W-1:0] tg_s;
      logic [LP_WAYS-1:0]  wm;
      logic [1:0]          hw;
      logic [LP_IDX_W-1:0] hidx;
      tg_s = (4'(s) >= base_s) ? tg0 : tg1;
      for (int wy = 0; wy < LP_WAYS; wy++) begin
        logic [LP_IDX_W-1:0] ci;
        ci     = {4'(s), 2'(wy)};
        wm[wy] = e_q[ci].valid && (e_q[ci].tag == tg_s);
      end
      hw   = wm[0] ? 2'd0 : (wm[1] ? 2'd1 : (wm[2] ? 2'd2 : 2'd3));
      hidx = {4'(s), hw};

      set_res[s] = '0;
      if (|wm) begin
        set_res[s].hit        = 1'b1;
        set_res[s].exit_ready = eff_exit_64[hidx];
        set_res[s].dir        = e_q[hidx].dir;
        set_res[s].idx        = hidx;
        set_res[s].next_iter  = eff_next_64[hidx];
      end
    end

    car_s  = base_s - 4'd1;
    car_tg = (base_s == 4'd0) ? tgm1 : tg0;
    begin
      logic [LP_WAYS-1:0]  wm;
      logic [1:0]          hw;
      logic [LP_IDX_W-1:0] hidx;
      for (int wy = 0; wy < LP_WAYS; wy++) begin
        logic [LP_IDX_W-1:0] ci;
        ci     = {car_s, 2'(wy)};
        wm[wy] = e_q[ci].valid && (e_q[ci].tag == car_tg);
      end
      hw   = wm[0] ? 2'd0 : (wm[1] ? 2'd1 : (wm[2] ? 2'd2 : 2'd3));
      hidx = {car_s, hw};

      car_res = '0;
      if (|wm) begin
        car_res.hit        = 1'b1;
        car_res.exit_ready = eff_exit_64[hidx];
        car_res.dir        = e_q[hidx].dir;
        car_res.idx        = hidx;
        car_res.next_iter  = eff_next_64[hidx];
      end
    end

    // 4. Pre-rotate by base_s -> pure 16:1 mux straight out (0 logic after 16:1 mux!)
    for (int off = 0; off < LP_SETS; off++) begin
      off_res[off] = set_res[4'(base_s + 4'(off))];
    end

    for (int k = 0; k < FTB_SLOTS; k++) begin
      lp_s2_slot_out_t res_k;
      res_k      = (s2_sl_carried && (s2_sl_off[k] == 4'd0)) ? car_res : off_res[s2_sl_off[k]];
      s2_lp_o[k] = s2_sl_cond_v[k] ? res_k : '0;
    end
  end

  logic unused_s2_base;
  assign unused_s2_base = ^{s2_base[XLEN_BITS-1:33], s2_base[0]};

  // ---- Single-branch/cycle pure-FF BRQ T1 commit update (1 set, 4 ways, parallel kill_w + tag cmp!) ----
  logic                cm_ovl_clr_v, cm_ovl_dec_v;
  logic [LP_IDX_W-1:0] cm_ovl_idx;

  always_comb begin
    logic [31:0]           w_cm;
    logic [3:0]            s_cm;
    logic [LP_TAG_W-1:0]   tg_cm;
    lp_ent_t [LP_WAYS-1:0] st;
    logic [LP_WAYS-1:0]    hm, inv_m, az_m, kill_w, dec_w;
    logic                  hit_v, has_inv, has_az, alloc_v;
    logic [1:0]            hw, vw;
    logic [LP_ITER_W-1:0]  ni;

    e_d          = e_q;
    cm_ovl_clr_v = 1'b0;
    cm_ovl_dec_v = 1'b0;
    cm_ovl_idx   = '0;

    w_cm  = cm_pc[32:1];
    s_cm  = lp_set_of(w_cm);
    tg_cm = lp_tag_of(w_cm);
    for (int wy = 0; wy < LP_WAYS; wy++) begin
      logic same_d, ge3, eq_p, max_i;
      st[wy]     = e_q[{s_cm, 2'(wy)}];
      hm[wy]     = st[wy].valid && (st[wy].tag == tg_cm);
      inv_m[wy]  = !st[wy].valid;
      az_m[wy]   = (st[wy].age == 3'd0);
      same_d     = (cm_actual_dir == st[wy].dir);
      max_i      = (st[wy].arch_iter == MAX_ITER);
      ge3        = (st[wy].arch_iter >= LP_ITER_W'(3));
      eq_p       = (st[wy].arch_iter == st[wy].past_iter);
      kill_w[wy] = same_d ? max_i
                          : ((st[wy].past_iter == '0) ? !ge3 : (!eq_p && !ge3));
      dec_w[wy]  = !kill_w[wy];
    end
    hit_v   = |hm;
    hw      = hm[0] ? 2'd0 : (hm[1] ? 2'd1 : (hm[2] ? 2'd2 : 2'd3));
    has_inv = |inv_m;
    has_az  = |az_m;
    vw      = has_inv ? (inv_m[0] ? 2'd0 : (inv_m[1] ? 2'd1 : (inv_m[2] ? 2'd2 : 2'd3)))
                      : (az_m[0]  ? 2'd0 : (az_m[1]  ? 2'd1 : (az_m[2]  ? 2'd2 : 2'd3)));
    alloc_v = !hit_v && (cm_pred_dir != cm_actual_dir) && (has_inv || has_az);
    ni      = st[hw].arch_iter + LP_ITER_W'(1);

    if (cm_valid) begin
      cm_ovl_idx   = {s_cm, hit_v ? hw : vw};
      cm_ovl_clr_v = (hit_v && kill_w[hw]) || alloc_v;
      cm_ovl_dec_v =  hit_v && dec_w[hw];

      if (hit_v) begin
        if (cm_actual_dir == st[hw].dir) begin
          if (st[hw].arch_iter < MAX_ITER) begin
            st[hw].arch_iter = ni;
            if ((st[hw].past_iter != '0) && (ni > st[hw].past_iter)) begin
              st[hw].conf = 3'd0;
              if (st[hw].age > 3'd0) st[hw].age = st[hw].age - 3'd1;
            end
          end else begin
            st[hw] = '0;
          end
        end else begin
          if (kill_w[hw]) begin
            st[hw] = '0;
          end else begin
            if (st[hw].past_iter == '0) begin
              st[hw].past_iter = st[hw].arch_iter;
              st[hw].conf      = 3'd1;
            end else if (st[hw].arch_iter == st[hw].past_iter) begin
              if (st[hw].conf < CONF_MAX) st[hw].conf = st[hw].conf + 3'd1;
              if (st[hw].age  < AGE_MAX)  st[hw].age  = st[hw].age  + 3'd1;
            end else begin
              st[hw].past_iter = st[hw].arch_iter;
              st[hw].conf      = 3'd0;
              if (st[hw].age > 3'd0) st[hw].age = st[hw].age - 3'd1;
            end
            st[hw].arch_iter = '0;
          end
        end
      end else if (cm_pred_dir != cm_actual_dir) begin
        if (has_inv || has_az) begin
          st[vw] = '{valid: 1'b1, tag: tg_cm, past_iter: '0, arch_iter: '0,
                     conf: 3'd0, age: AGE_MAX, dir: !cm_actual_dir};
        end else begin
          for (int wy = 0; wy < LP_WAYS; wy++) begin
            if (st[wy].age > 3'd0) st[wy].age = st[wy].age - 3'd1;
          end
        end
      end

      for (int wy = 0; wy < LP_WAYS; wy++) begin
        e_d[{s_cm, 2'(wy)}] = st[wy];
      end
    end
  end

  // ---- Direct-indexed 64-entry overlay next state: commit dec/clr -> O(1) refetch OR parallel apply_s3 ----
  always_comb begin
    for (int i = 0; i < LP_N; i++) begin
      logic                 cm_hit, cm_v;
      logic [5:0]           cm_cnt;
      logic [FTB_SLOTS-1:0] s3_m;
      logic [LP_ITER_W-1:0] s3_post;

      cm_hit = (cm_ovl_idx == LP_IDX_W'(i));
      if (cm_hit && cm_ovl_clr_v) begin
        cm_v   = 1'b0;
        cm_cnt = 6'd0;
      end else if (cm_hit && cm_ovl_dec_v && ovl_v_q[i]) begin
        if (inf_cnt_q[i] <= 6'd1) begin
          cm_v   = 1'b0;
          cm_cnt = 6'd0;
        end else begin
          cm_v   = 1'b1;
          cm_cnt = inf_cnt_q[i] - 6'd1;
        end
      end else begin
        cm_v   = ovl_v_q[i];
        cm_cnt = inf_cnt_q[i];
      end

      s3_m    = '0;
      s3_post = spec_iter_q[i];
      for (int m = 0; m < FTB_SLOTS; m++) begin
        if (s3_upd_v && s3_upd_i.t[m].valid && (s3_upd_i.t[m].idx == LP_IDX_W'(i))) begin
          s3_m[m] = 1'b1;
          s3_post = s3_upd_i.t[m].post_iter;
        end
      end

      if (refetch) begin
        ovl_v_d[i]     = 1'b0;
        spec_iter_d[i] = spec_iter_q[i];
        inf_cnt_d[i]   = 6'd0;
      end else if (|s3_m) begin
        ovl_v_d[i]     = 1'b1;
        spec_iter_d[i] = s3_post;
        inf_cnt_d[i]   = cm_v ? ((cm_cnt < 6'd63) ? (cm_cnt + 6'd1) : 6'd63) : 6'd1;
      end else begin
        ovl_v_d[i]     = cm_v;
        spec_iter_d[i] = spec_iter_q[i];
        inf_cnt_d[i]   = cm_v ? cm_cnt : 6'd0;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      e_q         <= '0;
      ovl_v_q     <= '0;
      spec_iter_q <= '0;
      inf_cnt_q   <= '0;
    end else begin
      e_q         <= e_d;
      ovl_v_q     <= ovl_v_d;
      spec_iter_q <= spec_iter_d;
      inf_cnt_q   <= inf_cnt_d;
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (s3_upd_v) begin
        for (int a = 0; a < FTB_SLOTS; a++) begin
          for (int b = a + 1; b < FTB_SLOTS; b++) begin
            if (s3_upd_i.t[a].valid && s3_upd_i.t[b].valid && (s3_upd_i.t[a].idx == s3_upd_i.t[b].idx))
              $error("bpu_loop_hw: duplicate s3_upd_i idx=%0d in slots %0d & %0d", s3_upd_i.t[a].idx, a, b);
          end
        end
      end
      for (int i = 0; i < LP_N; i++) begin
        if (ovl_v_q[i] && (inf_cnt_q[i] == 6'd0))
          $error("bpu_loop_hw: ovl_v_q[%0d]=1 with inf_cnt_q=0", i);
        if (!ovl_v_q[i] && (inf_cnt_q[i] != 6'd0))
          $error("bpu_loop_hw: ovl_v_q[%0d]=0 with inf_cnt_q=%0d", i, inf_cnt_q[i]);
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) refetch |=> (ovl_v_q == '0));
`endif

endmodule

`default_nettype wire
