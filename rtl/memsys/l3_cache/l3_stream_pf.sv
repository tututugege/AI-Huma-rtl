`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L3.cpp (AXI_L3::StreamPrefetcher)
// 32-entry 5-bit Tree-PLRU bidirectional Stream Prefetcher for Shared L3 (Wave 1B P0-4).
// - 1-cycle registered training input (trn_*_q) decouples l3_slice -> l3_cache -> l3_stream_pf.
// - Step B split into 2 stages:
//   * S1: parallel 32-entry narrow-delta CAM (shared hi+/-1 + 6b sub) + S1->S2 hazard squash.
//   * S2: ent_q/plru_q update + S2-side victim selection from registered ent_q[*].v / plru_q.
// - Step A (pop_candidate) and Step B-S2 execute in parallel reading registered ent_q only;
//   Step B-S2 wins on same-entry collision.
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
    logic [4:0]           ahead;     // 1..17: distance of next line to emit from last_line along dir
    logic                 next_ok;   // precomputed in-RAM & range & page-boundary check for next line
    logic [4:0]           pend_cnt;  // 0..16
  } pf_ent_t;

  pf_ent_t                  ent_q [L3_PF_ENTRIES];
  logic [L3_PF_ENTRIES-2:0] plru_q;    // 31-bit binary tree PLRU
  logic [L3_PF_IDX_W-1:0]   emit_rr_q;

  // 1-cycle registered training input
  logic                     trn_v_q;
  logic [L3_LINE_W-1:0]     trn_line_q;
  logic                     trn_miss_q;

  // Step B Stage S1 -> S2 pipeline registers (P0-4)
  logic                     s2_v_q, s2_v_d;
  logic                     s2_hit_any_q, s2_hit_any_d;
  logic [L3_PF_IDX_W-1:0]   s2_hit_idx_q, s2_hit_idx_d;
  logic [L3_PF_ENTRIES-1:0] s2_hit_oh_q, s2_hit_oh_d;
  logic                     s2_hit_pos_q, s2_hit_pos_d;
  logic [4:0]               s2_step_m_q, s2_step_m_d;
  logic [L3_LINE_W-1:0]     s2_line_q, s2_line_d;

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

  localparam int PG_W = L3_LINE_W - 6;
  localparam int HI_W = L3_LINE_W - 5;

  function automatic logic check_next_ok(
    input logic                 in_rng,
    input logic [L3_LINE_W-1:0] nln,
    input logic [PG_W-1:0]      last_pg,
    input logic [1:0]           conf
  );
    logic page_ok;
    page_ok = (conf >= 2'd2) || (nln[L3_LINE_W-1:6] == last_pg);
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
      tdist         = target_dist_of(ent_q[i].conf);
      pop_elig[i]   = ent_q[i].v && (ent_q[i].dir != 2'sd0) && (ent_q[i].pend_cnt != 5'd0);
      pop_good[i]   = pop_elig[i] && ent_q[i].next_ok && (ent_q[i].ahead <= tdist);
      pop_hi_req[i] = pop_good[i] && (L3_PF_IDX_W'(i) >= emit_rr_q);
    end
  end

  ttg_first_set #(.N(L3_PF_ENTRIES)) u_pop_hi (.req(pop_hi_req), .onehot(pop_hi_oh), .any(pop_hi_any));
  ttg_first_set #(.N(L3_PF_ENTRIES)) u_pop_lo (.req(pop_good),   .onehot(pop_lo_oh), .any(pop_lo_any));

  assign cand_v     = pop_lo_any;
  assign pop_win_oh = pop_hi_any ? pop_hi_oh : pop_lo_oh;
  ttg_onehot_to_idx #(.N(L3_PF_ENTRIES), .IDXW(L3_PF_IDX_W)) u_pop_idx (.onehot(pop_win_oh), .idx(pop_win_idx));

  // One-hot winner readout (bypasses pop_win_idx encode -> 32:1 binary mux)
  typedef struct packed {
    logic [L3_LINE_W-1:0] last_line;
    logic signed [1:0]    dir;
    logic [1:0]           conf;
    logic [4:0]           ahead;
  } win_sel_t;

  localparam int WIN_SEL_BITS = $bits(win_sel_t);
  logic [WIN_SEL_BITS-1:0] win_sel_bits;
  win_sel_t                win_sel;

  always_comb begin
    win_sel_bits = '0;
    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      if (pop_win_oh[i]) begin
        win_sel_bits |= {ent_q[i].last_line, ent_q[i].dir, ent_q[i].conf, ent_q[i].ahead};
      end
    end
  end
  assign win_sel = win_sel_t'(win_sel_bits);

  // Parallel derivation of cand_line (last_line +/- ahead) and next-cycle a_next_ok (last_line +/- (ahead+1))
  logic                 a_next_ok;
  logic [4:0]           a_ahead;

  always_comb begin
    logic [L3_LINE_W-1:0] win_last_ln, win_next_ln;
    logic signed [1:0]    win_dir;
    logic [1:0]           win_conf;
    logic [4:0]           win_ahead;
    logic [L3_LINE_W:0]   nxt_ext;

    win_last_ln = win_sel.last_line;
    win_dir     = win_sel.dir;
    win_conf    = win_sel.conf;
    win_ahead   = win_sel.ahead;

    win_next_ln = (win_dir > 2'sd0)
                  ? (win_last_ln + {{(L3_LINE_W-5){1'b0}}, win_ahead})
                  : (win_last_ln - {{(L3_LINE_W-5){1'b0}}, win_ahead});
    cand_line   = cand_v ? win_next_ln : '0;
    emit_rr_d   = cand_v ? (pop_win_idx + 5'd1) : emit_rr_q;

    a_ahead     = (win_ahead < 5'd31) ? (win_ahead + 5'd1) : 5'd31;
    nxt_ext     = (win_dir > 2'sd0)
                  ? ({1'b0, win_last_ln} + {{(L3_LINE_W-4){1'b0}}, a_ahead})
                  : ({1'b0, win_last_ln} - {{(L3_LINE_W-4){1'b0}}, a_ahead});
    a_next_ok   = check_next_ok(!nxt_ext[L3_LINE_W], nxt_ext[L3_LINE_W-1:0], win_last_ln[L3_LINE_W-1:6], win_conf);
  end

  // =========================================================================
  // Step B - Stage S2 (Update): consumes registered s2_*_q & pre-step ent_q/plru_q
  // =========================================================================
  logic [L3_PF_ENTRIES-1:0] trn_inv, inv_oh;
  logic                     inv_any;
  logic [L3_PF_IDX_W-1:0]   inv_idx, vic_idx, s2_wr_idx;

  always_comb begin
    for (int i = 0; i < L3_PF_ENTRIES; i++) trn_inv[i] = !ent_q[i].v;
  end

  ttg_first_set #(.N(L3_PF_ENTRIES)) u_trn_inv (.req(trn_inv), .onehot(inv_oh), .any(inv_any));
  ttg_onehot_to_idx #(.N(L3_PF_ENTRIES), .IDXW(L3_PF_IDX_W)) u_inv_i (.onehot(inv_oh), .idx(inv_idx));

  assign vic_idx   = inv_any ? inv_idx : plru_pick(plru_q);
  assign s2_wr_idx = s2_hit_any_q ? s2_hit_idx_q : vic_idx;

  pf_ent_t                  trn_hit_ent, trn_alloc_ent;
  logic [L3_PF_ENTRIES-2:0] plru_d;

  always_comb begin
    pf_ent_t            e;
    logic [4:0]         old_pf_ahead, cur_ahead, tdist, room, add_c, sum_c;
    logic [L3_LINE_W:0] nxt_ext;

    e            = ent_q[s2_hit_idx_q];
    old_pf_ahead = (e.ahead != 5'd0) ? (e.ahead - 5'd1) : 5'd0;
    nxt_ext      = '0;
    room         = 5'd0;
    add_c        = 5'd0;
    sum_c        = 5'd0;

    if (e.dir == 2'sd0) begin
      e.dir       = s2_hit_pos_q ? 2'sd1 : -2'sd1;
      e.conf      = 2'd1;
      e.last_line = s2_line_q;
      cur_ahead   = 5'd0;
      e.ahead     = 5'd1;
    end else begin
      if (e.conf < 2'd3) e.conf = e.conf + 2'd1;
      e.last_line = s2_line_q;
      if (old_pf_ahead > s2_step_m_q) begin
        cur_ahead = old_pf_ahead - s2_step_m_q;
        e.ahead   = cur_ahead + 5'd1;
      end else begin
        cur_ahead = 5'd0;
        e.ahead   = 5'd1;
      end
    end

    nxt_ext   = (e.dir > 2'sd0)
                ? ({1'b0, s2_line_q} + {{(L3_LINE_W-4){1'b0}}, e.ahead})
                : ({1'b0, s2_line_q} - {{(L3_LINE_W-4){1'b0}}, e.ahead});
    e.next_ok = check_next_ok(!nxt_ext[L3_LINE_W], nxt_ext[L3_LINE_W-1:0], s2_line_q[L3_LINE_W-1:6], e.conf);

    tdist = target_dist_of(e.conf);
    if (cur_ahead < tdist) begin
      room       = tdist - cur_ahead;
      add_c      = (5'(L3_PF_DEG) < room) ? 5'(L3_PF_DEG) : room;
      sum_c      = e.pend_cnt + add_c;
      e.pend_cnt = (sum_c < room) ? sum_c : room;
    end
    trn_hit_ent = e;

    trn_alloc_ent = '{
      v: 1'b1, dir: 2'sd0, conf: 2'd0,
      last_line: s2_line_q,
      ahead: 5'd0, next_ok: 1'b0, pend_cnt: 5'd0
    };

    plru_d = s2_v_q ? plru_touch(plru_q, s2_wr_idx) : plru_q;
  end

  // =========================================================================
  // Step B - Stage S1 (Lookup): parallel narrow-delta CAM + S1->S2 hazard squash
  // =========================================================================
  logic [HI_W-1:0]          t_hi, t_hi_p1, t_hi_m1;
  logic                     t_hi_nz, t_hi_nmax;
  logic [4:0]               t_lo;
  logic [L3_PF_ENTRIES-1:0] trn_match, trn_pos_v;
  logic [4:0]               trn_step_mag [L3_PF_ENTRIES];
  logic [L3_PF_ENTRIES-1:0] s1_hit_oh;
  logic                     s1_hit_any;
  logic [L3_PF_IDX_W-1:0]   s1_hit_idx;
  logic                     s1_haz_same_ent, s1_haz_same_line;

  always_comb begin
    t_hi      = trn_line_q[L3_LINE_W-1:5];
    t_lo      = trn_line_q[4:0];
    t_hi_p1   = t_hi + HI_W'(1);
    t_hi_m1   = t_hi - HI_W'(1);
    t_hi_nz   = |t_hi;
    t_hi_nmax = ~(&t_hi);

    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      logic [HI_W-1:0] e_hi;
      logic [4:0]      e_lo, neg_mag;
      logic [5:0]      dlo;
      logic            hi_eq, hi_m1, hi_p1;
      logic            pos_ok, neg_ok;

      e_hi    = ent_q[i].last_line[L3_LINE_W-1:5];
      e_lo    = ent_q[i].last_line[4:0];
      dlo     = {1'b0, t_lo} - {1'b0, e_lo};
      neg_mag = 5'd0 - dlo[4:0];

      hi_eq  = (e_hi == t_hi);
      hi_m1  = t_hi_nz   && (e_hi == t_hi_m1);
      hi_p1  = t_hi_nmax && (e_hi == t_hi_p1);

      pos_ok = (hi_eq && !dlo[5] && (dlo[4:0] != 5'd0) && (dlo[4:0] <= 5'd20)) ||
               (hi_m1 &&  dlo[5] && (dlo[4:0] != 5'd0) && (dlo[4:0] <= 5'd20));
      neg_ok = (hi_eq &&  dlo[5] && (neg_mag <= 5'd20)) ||
               (hi_p1 && !dlo[5] && (dlo[4:0] >= 5'd12));

      trn_pos_v[i]    = pos_ok;
      trn_step_mag[i] = pos_ok ? dlo[4:0] : neg_mag;

      if (!ent_q[i].v) begin
        trn_match[i] = 1'b0;
      end else if (ent_q[i].dir == 2'sd0) begin
        trn_match[i] = (trn_line_q[L3_LINE_W-1:6] == ent_q[i].last_line[L3_LINE_W-1:6]) &&
                       ((pos_ok && (dlo[4:0] <= 5'd4)) || (neg_ok && (neg_mag <= 5'd4)));
      end else if (ent_q[i].dir > 2'sd0) begin
        trn_match[i] = pos_ok;
      end else begin
        trn_match[i] = neg_ok;
      end
    end
  end

  ttg_first_set #(.N(L3_PF_ENTRIES)) u_trn_hit (.req(trn_match), .onehot(s1_hit_oh), .any(s1_hit_any));
  ttg_onehot_to_idx #(.N(L3_PF_ENTRIES), .IDXW(L3_PF_IDX_W)) u_hit_i (.onehot(s1_hit_oh), .idx(s1_hit_idx));

  always_comb begin
    s1_haz_same_ent  = s2_v_q && s1_hit_any && (s1_hit_idx == s2_wr_idx);
    s1_haz_same_line = s2_v_q && (trn_line_q == s2_line_q);
    s2_v_d           = trn_v_q && (s1_hit_any || trn_miss_q) && !(s1_haz_same_ent || s1_haz_same_line);
    s2_hit_any_d     = s1_hit_any;
    s2_hit_idx_d     = s1_hit_any ? s1_hit_idx : '0;
    s2_hit_oh_d      = s1_hit_oh;
    s2_hit_pos_d     = s1_hit_any ? trn_pos_v[s1_hit_idx] : 1'b0;
    s2_step_m_d      = s1_hit_any ? trn_step_mag[s1_hit_idx] : 5'd0;
    s2_line_d        = trn_line_q;
  end

  // =========================================================================
  // Parallel merge of Step A and Step B-S2 into ent_d (Step B-S2 wins on collision)
  // =========================================================================
  pf_ent_t ent_d [L3_PF_ENTRIES];

  always_comb begin
    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      ent_d[i] = ent_q[i];
      if (pop_elig[i] && !pop_good[i]) begin
        ent_d[i].pend_cnt = 5'd0;
      end
      if (cand_v && pop_win_oh[i]) begin
        ent_d[i].next_ok   = a_next_ok;
        ent_d[i].ahead     = a_ahead;
        ent_d[i].pend_cnt  = ent_q[i].pend_cnt - 5'd1;
      end
      if (s2_v_q) begin
        if (s2_hit_any_q && s2_hit_oh_q[i]) begin
          ent_d[i] = trn_hit_ent;
        end else if (!s2_hit_any_q && (vic_idx == L3_PF_IDX_W'(i))) begin
          ent_d[i] = trn_alloc_ent;
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      plru_q       <= '0;
      emit_rr_q    <= '0;
      trn_v_q      <= 1'b0;
      trn_line_q   <= '0;
      trn_miss_q   <= 1'b0;
      s2_v_q       <= 1'b0;
      s2_hit_any_q <= 1'b0;
      s2_hit_idx_q <= '0;
      s2_hit_oh_q  <= '0;
      s2_hit_pos_q <= 1'b0;
      s2_step_m_q  <= '0;
      s2_line_q    <= '0;
      for (int i = 0; i < L3_PF_ENTRIES; i++) ent_q[i] <= '0;
    end else begin
      plru_q       <= plru_d;
      emit_rr_q    <= emit_rr_d;
      trn_v_q      <= train_v;
      trn_line_q   <= train_line;
      trn_miss_q   <= train_miss;
      s2_v_q       <= s2_v_d;
      s2_hit_any_q <= s2_hit_any_d;
      s2_hit_idx_q <= s2_hit_idx_d;
      s2_hit_oh_q  <= s2_hit_oh_d;
      s2_hit_pos_q <= s2_hit_pos_d;
      s2_step_m_q  <= s2_step_m_d;
      s2_line_q    <= s2_line_d;
      for (int i = 0; i < L3_PF_ENTRIES; i++) ent_q[i] <= ent_d[i];
    end
  end

`ifndef SYNTHESIS
  logic sva_post_rst_q;
  always_ff @(posedge clk) begin
    if (!rst_n) sva_post_rst_q <= 1'b1;
    else        sva_post_rst_q <= 1'b0;
  end
  // Synchronous reset safety on pipeline registers
  assert property (@(posedge clk) disable iff (!rst_n)
    sva_post_rst_q |-> (!trn_v_q && !s2_v_q && !s2_hit_any_q && (s2_hit_oh_q == '0)));
  // S1->S2 squash guarantees S2 hit target entry remains valid
  assert property (@(posedge clk) disable iff (!rst_n)
    (s2_v_q && s2_hit_any_q) |-> ent_q[s2_hit_idx_q].v);
  // Registered one-hot mirror matches s2_hit_idx_q
  assert property (@(posedge clk) disable iff (!rst_n)
    (s2_v_q && s2_hit_any_q) |-> ($onehot(s2_hit_oh_q) && s2_hit_oh_q[s2_hit_idx_q]));
  // S1->S2 same-entry or same-line hazard strictly squashes S2 issue
  assert property (@(posedge clk) disable iff (!rst_n)
    (s1_haz_same_ent || s1_haz_same_line) |-> !s2_v_d);
  // F13 invariant: ahead never saturates (bounded by L3_PF_MAX_DIST + 1 = 17 < 31)
  assert property (@(posedge clk) disable iff (!rst_n)
    cand_v |-> (win_sel.ahead <= 5'(L3_PF_MAX_DIST)));
`endif
endmodule
`default_nettype wire
