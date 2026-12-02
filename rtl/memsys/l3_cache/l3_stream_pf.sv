`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L3.cpp (AXI_L3::StreamPrefetcher)
// 32-entry 5-bit Tree-PLRU bidirectional Stream Prefetcher for Shared L3 (Wave 1c).
// - 1-cycle registered training input (trn_*_q) decouples l3_slice -> l3_cache -> l3_stream_pf.
// - Step A (pop_candidate) and Step B (train) execute in parallel reading registered ent_q only
//   (no ent_p chaining); Step B wins on same-entry collision.
// - Per-entry precomputed next_line/ahead/next_ok eliminates 32x28b subtractors in Step A;
//   shared hi+/-1 + 6-bit low sub eliminates 32x28b subtractors in Step B;
//   dual ttg_first_set(32) replaces variable << emit_rr_q shifter.
module l3_stream_pf
  import l3_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 train_v,
  input  logic [L3_LINE_W-1:0] train_line,
  input  logic                 train_miss,
  output logic                 cand_v,
  output logic [L3_LINE_W-1:0] cand_line
);
  typedef struct packed {
    logic                 v;
    logic signed [1:0]    dir;       // 0, +1, -1
    logic [1:0]           conf;      // 0..3
    logic [L3_LINE_W-1:0] last_line;
    logic [L3_LINE_W-1:0] next_line; // next line to emit (= pf_line + dir)
    logic [4:0]           ahead;     // 1..31: distance of next_line from last_line along dir
    logic                 next_ok;   // precomputed in-RAM & range & page-boundary check for next_line
    logic [4:0]           pend_cnt;  // 0..16
  } pf_ent_t;

  pf_ent_t                  ent_q [L3_PF_ENTRIES];
  logic [L3_PF_ENTRIES-2:0] plru_q;    // 31-bit binary tree PLRU
  logic [L3_PF_IDX_W-1:0]   emit_rr_q;

  // 1-cycle registered training input
  logic                     trn_v_q;
  logic [L3_LINE_W-1:0]     trn_line_q;
  logic                     trn_miss_q;

  function automatic logic [L3_PF_ENTRIES-2:0] plru_touch(
    input logic [L3_PF_ENTRIES-2:0] bits,
    input logic [L3_PF_IDX_W-1:0]   idx
  );
    logic [L3_PF_ENTRIES-2:0] nb;
    logic [5:0]               node;
    logic                     dir;
    nb   = bits;
    node = 6'd0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      dir = idx[lvl];
      nb[node[4:0]] = !dir;
      node = (node << 1) + 6'd1 + {5'd0, dir};
    end
    return nb;
  endfunction

  function automatic logic [L3_PF_IDX_W-1:0] plru_pick(input logic [L3_PF_ENTRIES-2:0] bits);
    logic [5:0]             node;
    logic [L3_PF_IDX_W-1:0] idx;
    logic                   dir;
    node = 6'd0;
    idx  = 5'd0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      dir  = bits[node[4:0]];
      idx  = {idx[3:0], dir};
      node = (node << 1) + 6'd1 + {5'd0, dir};
    end
    return idx;
  endfunction

  function automatic logic [4:0] target_dist_of(input logic [1:0] conf);
    return (conf == 2'd1) ? 5'd4 : (conf == 2'd2) ? 5'd8 : 5'(L3_PF_MAX_DIST);
  endfunction

  function automatic logic check_next_ok(
    input logic                 in_rng,
    input logic [L3_LINE_W-1:0] nln,
    input logic [19:0]          last_pg,
    input logic [1:0]           conf
  );
    logic page_ok;
    page_ok = (conf >= 2'd2) || (nln[25:6] == last_pg);
    return in_rng && page_ok && l3_ram_line_ok(nln);
  endfunction

  // =========================================================================
  // Step A: Pure-FF eligibility + dual ttg_first_set circular priority pick
  // =========================================================================
  logic [L3_PF_ENTRIES-1:0] pop_elig, pop_good, pop_hi_req;
  logic [L3_PF_ENTRIES-1:0] pop_hi_oh, pop_lo_oh, pop_win_oh;
  logic                     pop_hi_any, pop_lo_any;
  logic [L3_PF_IDX_W-1:0]   pop_win_idx, emit_rr_d;

  always_comb begin
    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      logic [4:0] tdist;
      tdist       = target_dist_of(ent_q[i].conf);
      pop_elig[i] = ent_q[i].v && (ent_q[i].dir != 2'sd0) && (ent_q[i].pend_cnt != 5'd0);
      pop_good[i] = pop_elig[i] && ent_q[i].next_ok && (ent_q[i].ahead <= tdist);
      pop_hi_req[i] = pop_good[i] && (L3_PF_IDX_W'(i) >= emit_rr_q);
    end
  end

  ttg_first_set #(.N(L3_PF_ENTRIES)) u_pop_hi (.req(pop_hi_req), .onehot(pop_hi_oh), .any(pop_hi_any));
  ttg_first_set #(.N(L3_PF_ENTRIES)) u_pop_lo (.req(pop_good),   .onehot(pop_lo_oh), .any(pop_lo_any));

  assign cand_v     = pop_lo_any;
  assign pop_win_oh = pop_hi_any ? pop_hi_oh : pop_lo_oh;
  ttg_onehot_to_idx #(.N(L3_PF_ENTRIES), .IDXW(L3_PF_IDX_W)) u_pop_idx (.onehot(pop_win_oh), .idx(pop_win_idx));

  // Single 26-bit inc/dec ONLY for the 1 winning entry
  logic [L3_LINE_W-1:0] a_next_ln;
  logic                 a_next_ok;
  logic [4:0]           a_ahead;

  always_comb begin
    logic [L3_LINE_W-1:0] win_next_ln;
    logic signed [1:0]    win_dir;
    logic [19:0]          win_last_pg;
    logic [1:0]           win_conf;
    logic [4:0]           win_ahead;
    logic [L3_LINE_W:0]   nxt_ext;

    win_next_ln = ent_q[pop_win_idx].next_line;
    win_dir     = ent_q[pop_win_idx].dir;
    win_last_pg = ent_q[pop_win_idx].last_line[25:6];
    win_conf    = ent_q[pop_win_idx].conf;
    win_ahead   = ent_q[pop_win_idx].ahead;

    cand_line = cand_v ? win_next_ln : '0;
    emit_rr_d = cand_v ? (pop_win_idx + 5'd1) : emit_rr_q;

    nxt_ext   = {1'b0, win_next_ln} + ((win_dir > 2'sd0) ? 27'd1 : 27'h7FF_FFFF);
    a_next_ln = nxt_ext[L3_LINE_W-1:0];
    a_next_ok = check_next_ok(!nxt_ext[L3_LINE_W], a_next_ln, win_last_pg, win_conf);
    a_ahead   = (win_ahead < 5'd31) ? (win_ahead + 5'd1) : 5'd31;
  end

  // =========================================================================
  // Step B: Parallel narrow-delta CAM on ent_q (shared hi+/-1 + 6b sub)
  // =========================================================================
  logic [20:0]              t_hi, t_hi_p1, t_hi_m1;
  logic [4:0]               t_lo;
  logic [L3_PF_ENTRIES-1:0] trn_match, trn_inv;
  logic [L3_PF_ENTRIES-1:0] trn_pos_v;
  logic [4:0]               trn_step_mag [L3_PF_ENTRIES];
  logic [L3_PF_ENTRIES-1:0] hit_oh, inv_oh;
  logic                     hit_any, inv_any;
  logic [L3_PF_IDX_W-1:0]   hit_idx, inv_idx;

  always_comb begin
    t_hi    = trn_line_q[25:5];
    t_lo    = trn_line_q[4:0];
    t_hi_p1 = t_hi + 21'd1;
    t_hi_m1 = t_hi - 21'd1;

    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      logic [20:0] e_hi;
      logic [4:0]  e_lo, neg_mag;
      logic [5:0]  dlo;
      logic        hi_eq, hi_m1, hi_p1;
      logic        pos_ok, neg_ok;

      trn_inv[i] = !ent_q[i].v;
      e_hi       = ent_q[i].last_line[25:5];
      e_lo       = ent_q[i].last_line[4:0];
      dlo        = {1'b0, t_lo} - {1'b0, e_lo};
      neg_mag    = 5'd0 - dlo[4:0];

      hi_eq  = (e_hi == t_hi);
      hi_m1  = (e_hi == t_hi_m1);
      hi_p1  = (e_hi == t_hi_p1);

      pos_ok = (hi_eq && !dlo[5] && (dlo[4:0] != 5'd0) && (dlo[4:0] <= 5'd20)) ||
               (hi_m1 &&  dlo[5] && (dlo[4:0] != 5'd0) && (dlo[4:0] <= 5'd20));
      neg_ok = (hi_eq &&  dlo[5] && (neg_mag <= 5'd20)) ||
               (hi_p1 && !dlo[5] && (dlo[4:0] >= 5'd12));

      trn_pos_v[i]    = pos_ok;
      trn_step_mag[i] = pos_ok ? dlo[4:0] : neg_mag;

      if (!ent_q[i].v) begin
        trn_match[i] = 1'b0;
      end else if (ent_q[i].dir == 2'sd0) begin
        trn_match[i] = (trn_line_q[25:6] == ent_q[i].last_line[25:6]) &&
                       ((pos_ok && (dlo[4:0] <= 5'd4)) || (neg_ok && (neg_mag <= 5'd4)));
      end else if (ent_q[i].dir > 2'sd0) begin
        trn_match[i] = pos_ok;
      end else begin
        trn_match[i] = neg_ok;
      end
    end
  end

  ttg_first_set #(.N(L3_PF_ENTRIES)) u_trn_hit (.req(trn_match), .onehot(hit_oh), .any(hit_any));
  ttg_onehot_to_idx #(.N(L3_PF_ENTRIES), .IDXW(L3_PF_IDX_W)) u_hit_i (.onehot(hit_oh), .idx(hit_idx));
  ttg_first_set #(.N(L3_PF_ENTRIES)) u_trn_inv (.req(trn_inv),   .onehot(inv_oh), .any(inv_any));
  ttg_onehot_to_idx #(.N(L3_PF_ENTRIES), .IDXW(L3_PF_IDX_W)) u_inv_i (.onehot(inv_oh), .idx(inv_idx));

  // Compute Step B next entry purely from ent_q[hit_idx]
  pf_ent_t                  trn_hit_ent, trn_alloc_ent;
  logic [L3_PF_IDX_W-1:0]   vic_idx;
  logic [L3_PF_ENTRIES-2:0] plru_d;

  always_comb begin
    pf_ent_t            e;
    logic [4:0]         step_m, old_pf_ahead, cur_ahead, tdist, room, add_c, sum_c;
    logic [L3_LINE_W:0] nxt_ext;

    e            = ent_q[hit_idx];
    step_m       = trn_step_mag[hit_idx];
    old_pf_ahead = (e.ahead != 5'd0) ? (e.ahead - 5'd1) : 5'd0;
    nxt_ext      = '0;
    room         = 5'd0;
    add_c        = 5'd0;
    sum_c        = 5'd0;

    if (e.dir == 2'sd0) begin
      e.dir       = trn_pos_v[hit_idx] ? 2'sd1 : -2'sd1;
      e.conf      = 2'd1;
      e.last_line = trn_line_q;
      cur_ahead   = 5'd0;
      nxt_ext     = {1'b0, trn_line_q} + ((e.dir > 2'sd0) ? 27'd1 : 27'h7FF_FFFF);
      e.next_line = nxt_ext[L3_LINE_W-1:0];
      e.next_ok   = check_next_ok(!nxt_ext[L3_LINE_W], e.next_line, trn_line_q[25:6], 2'd1);
      e.ahead     = 5'd1;
    end else begin
      if (e.conf < 2'd3) e.conf = e.conf + 2'd1;
      e.last_line = trn_line_q;
      if (old_pf_ahead > step_m) begin
        cur_ahead = old_pf_ahead - step_m;
        e.ahead   = cur_ahead + 5'd1;
        // Re-check next_ok because conf/last_line changed (page_ok may have changed)
        e.next_ok = check_next_ok(1'b1, e.next_line, trn_line_q[25:6], e.conf) &&
                    ((e.dir > 2'sd0) ? (e.next_line > trn_line_q) : (e.next_line < trn_line_q));
      end else begin
        cur_ahead   = 5'd0;
        nxt_ext     = {1'b0, trn_line_q} + ((e.dir > 2'sd0) ? 27'd1 : 27'h7FF_FFFF);
        e.next_line = nxt_ext[L3_LINE_W-1:0];
        e.next_ok   = check_next_ok(!nxt_ext[L3_LINE_W], e.next_line, trn_line_q[25:6], e.conf);
        e.ahead     = 5'd1;
      end
    end

    tdist = target_dist_of(e.conf);
    if (cur_ahead < tdist) begin
      room  = tdist - cur_ahead;
      add_c = (5'(L3_PF_DEG) < room) ? 5'(L3_PF_DEG) : room;
      sum_c = e.pend_cnt + add_c;
      e.pend_cnt = (sum_c < room) ? sum_c : room;
    end
    trn_hit_ent = e;

    vic_idx       = inv_any ? inv_idx : plru_pick(plru_q);
    trn_alloc_ent = '{
      v: 1'b1, dir: 2'sd0, conf: 2'd0,
      last_line: trn_line_q, next_line: trn_line_q,
      ahead: 5'd0, next_ok: 1'b0, pend_cnt: 5'd0
    };

    plru_d = plru_q;
    if (trn_v_q) begin
      if (hit_any)         plru_d = plru_touch(plru_q, hit_idx);
      else if (trn_miss_q) plru_d = plru_touch(plru_q, vic_idx);
    end
  end

  // =========================================================================
  // Parallel merge of Step A and Step B into ent_d (Step B wins on collision)
  // =========================================================================
  pf_ent_t ent_d [L3_PF_ENTRIES];

  always_comb begin
    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      ent_d[i] = ent_q[i];
      if (pop_elig[i] && !pop_good[i]) begin
        ent_d[i].pend_cnt = 5'd0;
      end
      if (cand_v && pop_win_oh[i]) begin
        ent_d[i].next_line = a_next_ln;
        ent_d[i].next_ok   = a_next_ok;
        ent_d[i].ahead     = a_ahead;
        ent_d[i].pend_cnt  = ent_q[i].pend_cnt - 5'd1;
      end
      if (trn_v_q) begin
        if (hit_any && hit_oh[i]) begin
          ent_d[i] = trn_hit_ent;
        end else if (!hit_any && trn_miss_q && (vic_idx == L3_PF_IDX_W'(i))) begin
          ent_d[i] = trn_alloc_ent;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      plru_q     <= '0;
      emit_rr_q  <= '0;
      trn_v_q    <= 1'b0;
      trn_line_q <= '0;
      trn_miss_q <= 1'b0;
      for (int i = 0; i < L3_PF_ENTRIES; i++) ent_q[i] <= '0;
    end else begin
      plru_q     <= plru_d;
      emit_rr_q  <= emit_rr_d;
      trn_v_q    <= train_v;
      trn_line_q <= train_line;
      trn_miss_q <= train_miss;
      for (int i = 0; i < L3_PF_ENTRIES; i++) ent_q[i] <= ent_d[i];
    end
  end
endmodule
`default_nettype wire
