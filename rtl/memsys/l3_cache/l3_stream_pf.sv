`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L3.cpp (AXI_L3::StreamPrefetcher)
// 32-entry 5-bit Tree-PLRU bidirectional Stream Prefetcher for Shared L3.
// Per-cycle order matches AXI_L3::step_upstream_ingress: pop_candidate first, then train.
// Uses static per-entry evaluation + circular priority encoder (zero 32x32 barrel crossbar)
// and runs Step B CAM lookup directly on ent_q in parallel with Step A pop_candidate.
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
    logic [L3_LINE_W-1:0] pf_line;
    logic [4:0]           pend_cnt;  // 0..16
  } pf_ent_t;

  pf_ent_t                  ent_q [L3_PF_ENTRIES];
  logic [L3_PF_ENTRIES-2:0] plru_q;    // 31-bit binary tree PLRU
  logic [L3_PF_IDX_W-1:0]   emit_rr_q;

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

  // =========================================================================
  // Step A: Static per-entry pop_candidate evaluation + circular priority pick
  // =========================================================================
  logic [L3_PF_ENTRIES-1:0] pop_elig, pop_bad, pop_good;
  logic [L3_LINE_W-1:0]     pop_next_ln [L3_PF_ENTRIES];
  logic [L3_PF_IDX_W-1:0]   pop_win_idx, pop_rel_win, emit_rr_d;
  pf_ent_t                  ent_p [L3_PF_ENTRIES];

  always_comb begin
    logic [L3_PF_ENTRIES-1:0] ge_mask, good_hi, pick_vec;
    logic [4:0]               tdist;
    logic signed [27:0]       ahead, next_s;
    logic [L3_LINE_W-1:0]     nln;
    logic                     page_bad, ram_bad;

    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      pop_elig[i] = ent_q[i].v && (ent_q[i].dir != 2'sd0) && (ent_q[i].pend_cnt != 5'd0);
      tdist       = target_dist_of(ent_q[i].conf);
      ahead       = (ent_q[i].dir > 2'sd0)
                        ? ($signed({2'b0, ent_q[i].pf_line}) - $signed({2'b0, ent_q[i].last_line}))
                        : ($signed({2'b0, ent_q[i].last_line}) - $signed({2'b0, ent_q[i].pf_line}));
      next_s      = $signed({2'b0, ent_q[i].pf_line}) + $signed({{26{ent_q[i].dir[1]}}, ent_q[i].dir});
      nln         = next_s[L3_LINE_W-1:0];
      page_bad    = (ent_q[i].conf < 2'd2) && (nln[25:6] != ent_q[i].last_line[25:6]);
      ram_bad     = !l3_ram_line_ok(nln);
      pop_bad[i]  = (ahead >= $signed({23'd0, tdist})) || (next_s < 28'sd0) ||
                    (next_s >= 28'sd67108864) || page_bad || ram_bad;
      pop_good[i]    = pop_elig[i] && !pop_bad[i];
      pop_next_ln[i] = nln;
    end

    ge_mask  = 32'hFFFF_FFFF << emit_rr_q;
    good_hi  = pop_good & ge_mask;
    cand_v   = |pop_good;
    pick_vec = (|good_hi) ? good_hi : pop_good;

    pop_win_idx = 5'd0;
    for (int i = L3_PF_ENTRIES - 1; i >= 0; i--) begin
      if (pick_vec[i]) pop_win_idx = L3_PF_IDX_W'(i);
    end
    pop_rel_win = pop_win_idx - emit_rr_q;
    cand_line   = cand_v ? pop_next_ln[pop_win_idx] : '0;
    emit_rr_d   = cand_v ? (pop_win_idx + 5'd1) : emit_rr_q;

    for (int i = 0; i < L3_PF_ENTRIES; i++) begin
      ent_p[i] = ent_q[i];
      if (cand_v && (pop_win_idx == L3_PF_IDX_W'(i))) begin
        ent_p[i].pf_line  = pop_next_ln[i];
        ent_p[i].pend_cnt = ent_q[i].pend_cnt - 5'd1;
      end else if (pop_elig[i] && pop_bad[i] && (!cand_v || ((L3_PF_IDX_W'(i) - emit_rr_q) < pop_rel_win))) begin
        ent_p[i].pend_cnt = 5'd0;
      end
    end
  end

  // =========================================================================
  // Step B: Parallel CAM lookup on ent_q (v/dir/last_line unchanged by Step A) + update on ent_p
  // =========================================================================
  logic                     hit_any, inv_any;
  logic [L3_PF_IDX_W-1:0]   hit_idx, inv_idx;

  always_comb begin
    logic signed [27:0] diff, abs_d, step;
    hit_any = 1'b0;
    hit_idx = '0;
    inv_any = 1'b0;
    inv_idx = '0;
    diff = '0; abs_d = '0; step = '0;

    for (int i = L3_PF_ENTRIES - 1; i >= 0; i--) begin
      if (!ent_q[i].v) begin
        inv_any = 1'b1;
        inv_idx = L3_PF_IDX_W'(i);
      end else begin
        diff = $signed({2'b0, train_line}) - $signed({2'b0, ent_q[i].last_line});
        if (ent_q[i].dir == 2'sd0) begin
          abs_d = (diff < 28'sd0) ? -diff : diff;
          if ((diff != 28'sd0) && (abs_d <= 28'sd4) && (train_line[25:6] == ent_q[i].last_line[25:6])) begin
            hit_any = 1'b1;
            hit_idx = L3_PF_IDX_W'(i);
          end
        end else begin
          step = (ent_q[i].dir > 2'sd0) ? diff : -diff;
          if ((step >= 28'sd1) && (step <= 28'sd20)) begin
            hit_any = 1'b1;
            hit_idx = L3_PF_IDX_W'(i);
          end
        end
      end
    end
  end

  pf_ent_t                  ent_d  [L3_PF_ENTRIES];
  logic [L3_PF_ENTRIES-2:0] plru_d;

  always_comb begin
    logic [L3_PF_IDX_W-1:0] vic_idx;
    logic signed [27:0]     ahead;
    logic [4:0]             tdist, room, add_c, sum_c;
    pf_ent_t                e;

    for (int i = 0; i < L3_PF_ENTRIES; i++) ent_d[i] = ent_p[i];
    plru_d  = plru_q;
    vic_idx = '0; ahead = '0;
    tdist = 5'd0; room = 5'd0; add_c = 5'd0; sum_c = 5'd0;
    e = '0;

    if (train_v) begin
      if (hit_any) begin
        e      = ent_p[hit_idx];
        plru_d = plru_touch(plru_q, hit_idx);
        if (e.dir == 2'sd0) begin
          e.dir       = (train_line > e.last_line) ? 2'sd1 : -2'sd1;
          e.conf      = 2'd1;
          e.last_line = train_line;
          e.pf_line   = train_line;
        end else begin
          if (e.conf < 2'd3) e.conf = e.conf + 2'd1;
          e.last_line = train_line;
          if (((e.dir > 2'sd0) && (e.pf_line < train_line)) ||
              ((e.dir < 2'sd0) && (e.pf_line > train_line))) begin
            e.pf_line = train_line;
          end
        end
        tdist = target_dist_of(e.conf);
        ahead = (e.dir > 2'sd0)
                    ? ($signed({2'b0, e.pf_line}) - $signed({2'b0, e.last_line}))
                    : ($signed({2'b0, e.last_line}) - $signed({2'b0, e.pf_line}));
        if (ahead < $signed({23'd0, tdist})) begin
          room  = tdist - ahead[4:0];
          add_c = (5'(L3_PF_DEG) < room) ? 5'(L3_PF_DEG) : room;
          sum_c = e.pend_cnt + add_c;
          e.pend_cnt = (sum_c < room) ? sum_c : room;
        end
        ent_d[hit_idx] = e;
      end else if (train_miss) begin
        vic_idx = inv_any ? inv_idx : plru_pick(plru_q);
        ent_d[vic_idx] = '{v: 1'b1, dir: 2'sd0, conf: 2'd0,
                           last_line: train_line, pf_line: train_line, pend_cnt: 5'd0};
        plru_d = plru_touch(plru_q, vic_idx);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      plru_q    <= '0;
      emit_rr_q <= '0;
      for (int i = 0; i < L3_PF_ENTRIES; i++) ent_q[i] <= '0;
    end else begin
      plru_q    <= plru_d;
      emit_rr_q <= emit_rr_d;
      for (int i = 0; i < L3_PF_ENTRIES; i++) ent_q[i] <= ent_d[i];
    end
  end
endmodule
`default_nettype wire
