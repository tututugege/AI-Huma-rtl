`default_nettype none
// Ref: MemSubSystem/include/PmpHw.h (S4c MICRO'22 PMP-6.75K-Tagged / Wave 1B P0-2 L2 Spatial Prefetcher)
// Filter Table (32 FIFO) + Accumulation Table (32 31b tree-PLRU) + 4-entry commit FIFO + pending latch.
// P0-2 timing cuts:
// - 1-cycle registered eviction input (evict_v_q / evict_reg_q, sync reset) severs l2_bank -> u_agt path.
// - Parallel evict_q > a_match priority via !(evict_v_q && treg==evict_reg_q) eliminates eviction serialization.
// - Unique-region & AGT/FT disjointness invariants eliminate all three 32b ttg_first_set CAM encoders
//   (ev_match / a_match_raw / f_match_raw are 1-hot), move (ft_off_q[i] != toff) into parallel FT CAM,
//   and use direct balanced ttg_onehot_mux + per-slot agt_mask_d updates.
// - Pure-FF a_vict (~agt_v_q) decouples u_ainv_fs from ev_match while post-evict agt_v_ev[a_vict] prevents
//   double-commit on a_vict == ev_idx.
// S4c deduplication: store 12b pch alongside 6b off (reconstruct 18b key = {pch, off} on outputs), saving 426 FFs
// with 100% port & cycle-exact compatibility.
module l2_bingo_agt
  import l2_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 trig_v,
  input  logic [L2_LINE_W-1:0] trig_line,
  input  logic [11:0]          trig_pch,
  input  logic                 evict_v,
  input  logic [L2_LINE_W-7:0] evict_reg,
  input  logic                 pred_consume,
  input  logic                 cmt_pop,
  output logic                 pred_pend_v_q,
  output logic [L2_LINE_W-7:0] pred_pend_reg_q,
  output logic [11:0]          pred_pend_pch_q,
  output logic [5:0]           pred_pend_off_q,
  output logic                 cmt_empty,
  output logic [17:0]          cmt_head_key,
  output logic [5:0]           cmt_head_off,
  output logic [63:0]          cmt_head_mask
);
  localparam int REG_W  = L2_LINE_W - 6;
  localparam int FT_N   = L2_BG_FT_N;
  localparam int AGT_N  = L2_BG_AGT_N;
  localparam int CMTQ_N = L2_BG_CMTQ_N;

  function automatic logic [30:0] plru32_update(input logic [30:0] p, input logic [4:0] s);
    logic [30:0] n;
    logic [4:0]  node;
    n    = p;
    node = 5'd0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      if (s[lvl]) begin
        n[node] = 1'b0;
        node    = {node[3:0], 1'b0} + 5'd2;
      end else begin
        n[node] = 1'b1;
        node    = {node[3:0], 1'b1};
      end
    end
    return n;
  endfunction

  function automatic logic [4:0] plru32_victim(input logic [30:0] p);
    logic [4:0] s;
    logic [4:0] node;
    s    = 5'd0;
    node = 5'd0;
    for (int lvl = 4; lvl >= 0; lvl--) begin
      s[lvl] = p[node];
      node   = p[node] ? ({node[3:0], 1'b0} + 5'd2) : {node[3:0], 1'b1};
    end
    return s;
  endfunction

  // P0-2: 1-cycle registered eviction input (sync reset for 4-state X-safety)
  logic             evict_v_q;
  logic [REG_W-1:0] evict_reg_q;

  logic [FT_N-1:0]  ft_v_q, ft_v_d;
  logic [REG_W-1:0] ft_reg_q [FT_N], ft_reg_d [FT_N];
  logic [11:0]      ft_pch_q [FT_N], ft_pch_d [FT_N];
  logic [5:0]       ft_off_q [FT_N], ft_off_d [FT_N];
  logic [4:0]       ft_ptr_q, ft_ptr_d;

  logic [AGT_N-1:0] agt_v_q, agt_v_ev, agt_v_d;
  logic [AGT_N-1:0] agt_has_other_q, agt_has_other_d;
  logic [REG_W-1:0] agt_reg_q [AGT_N], agt_reg_d [AGT_N];
  logic [11:0]      agt_pch_q [AGT_N], agt_pch_d [AGT_N];
  logic [5:0]       agt_off_q [AGT_N], agt_off_d [AGT_N];
  logic [63:0]      agt_mask_q [AGT_N], agt_mask_d [AGT_N];
  logic [30:0]      agt_plru_q, agt_plru_d;

  logic             pred_pend_v_d;
  logic [REG_W-1:0] pred_pend_reg_d;
  logic [11:0]      pred_pend_pch_d;
  logic [5:0]       pred_pend_off_d;

  logic [11:0]      cmt_q_pch_q [CMTQ_N], cmt_p_pch [CMTQ_N], cmt_q_pch_d [CMTQ_N];
  logic [5:0]       cmt_q_off_q [CMTQ_N], cmt_p_off [CMTQ_N], cmt_q_off_d [CMTQ_N];
  logic [63:0]      cmt_q_mask_q [CMTQ_N], cmt_p_mask [CMTQ_N], cmt_q_mask_d [CMTQ_N];
  logic [2:0]       cmt_cnt_q, cmt_p_cnt, cmt_cnt_d;

  assign cmt_empty       = (cmt_cnt_q == 3'd0);
  assign cmt_head_key    = {cmt_q_pch_q[0], cmt_q_off_q[0]};
  assign cmt_head_off    = cmt_q_off_q[0];
  assign cmt_head_mask   = cmt_q_mask_q[0];

  // =========================================================================
  // Track 1: Eviction CAM on registered evict_v_q / evict_reg_q (pure FF, 1-hot)
  // =========================================================================
  logic             ev_cmt_v;
  logic [11:0]      ev_cmt_pch;
  logic [5:0]       ev_cmt_off;
  logic [63:0]      ev_cmt_mask;
  logic [AGT_N-1:0] ev_match;

  always_comb begin
    for (int i = 0; i < AGT_N; i++) begin
      ev_match[i] = evict_v_q && agt_v_q[i] && (agt_reg_q[i] == evict_reg_q);
    end
  end
  assign agt_v_ev = agt_v_q & ~ev_match;

  ttg_onehot_mux #(.N(AGT_N), .W(12)) u_ev_pch_mux  (.sel(ev_match), .data(agt_pch_q),  .out(ev_cmt_pch));
  ttg_onehot_mux #(.N(AGT_N), .W(6))  u_ev_off_mux  (.sel(ev_match), .data(agt_off_q),  .out(ev_cmt_off));
  ttg_onehot_mux #(.N(AGT_N), .W(64)) u_ev_mask_mux (.sel(ev_match), .data(agt_mask_q), .out(ev_cmt_mask));
  // P1-1: 1b/slot agt_has_other_q replaces 64b (ev_cmt_mask & ~(1<<ev_cmt_off)) != 0
  assign ev_cmt_v = |(ev_match & agt_has_other_q);

  // =========================================================================
  // Track 2: Flat 1-hot Trigger CAM (parallel evict_q > a_match & ft_off != toff)
  // Track 3: Pure-FF promotion victim a_vict from pre-evict ~agt_v_q
  // =========================================================================
  logic [REG_W-1:0] treg;
  logic [5:0]       toff;
  logic             ev_blocks_trig;
  logic [AGT_N-1:0] a_match_raw, a_hit_slot, a_inv_oh, a_vict_oh;
  logic [FT_N-1:0]  f_match_raw, f_prom_match_raw;
  logic             a_hit_raw, f_hit_raw, f_prom_hit_raw, a_hit, f_hit, a_inv_any;
  logic [4:0]       a_idx, a_inv_idx, a_plru_vict, a_vict;
  logic [11:0]      f_hit_pch;
  logic [5:0]       f_hit_off;
  logic [63:0]      ft_off_mask [FT_N];
  logic [63:0]      f_hit_off_mask, toff_mask, prom_mask;

  assign treg           = trig_line[L2_LINE_W-1:6];
  assign toff           = trig_line[5:0];
  assign ev_blocks_trig = evict_v_q && (treg == evict_reg_q);
  assign toff_mask      = 64'd1 << toff;

  always_comb begin
    for (int i = 0; i < AGT_N; i++) begin
      a_match_raw[i] = agt_v_q[i] && (agt_reg_q[i] == treg);
      a_hit_slot[i]  = trig_v && !ev_blocks_trig && a_match_raw[i];
    end
    for (int i = 0; i < FT_N; i++) begin
      f_match_raw[i]      = ft_v_q[i] && (ft_reg_q[i] == treg);
      f_prom_match_raw[i] = f_match_raw[i] && (ft_off_q[i] != toff);
      ft_off_mask[i]      = 64'd1 << ft_off_q[i];
    end
  end

  assign a_hit_raw      = |a_match_raw;
  assign f_hit_raw      = |f_match_raw;
  assign f_prom_hit_raw = |f_prom_match_raw;
  assign a_hit          = trig_v && !ev_blocks_trig && a_hit_raw;
  assign f_hit          = trig_v && f_hit_raw;

  ttg_onehot_to_idx #(.N(AGT_N), .IDXW(5)) u_a_idx      (.onehot(a_match_raw), .idx(a_idx));
  ttg_onehot_mux    #(.N(FT_N),  .W(12))   u_f_pch_mux  (.sel(f_match_raw),    .data(ft_pch_q),    .out(f_hit_pch));
  ttg_onehot_mux    #(.N(FT_N),  .W(6))    u_f_off_mux  (.sel(f_match_raw),    .data(ft_off_q),    .out(f_hit_off));
  ttg_onehot_mux    #(.N(FT_N),  .W(64))   u_f_mask_mux (
    .sel(f_match_raw), .data(ft_off_mask), .out(f_hit_off_mask)
  );
  assign prom_mask = f_hit_off_mask | toff_mask;

  ttg_first_set     #(.N(AGT_N))           u_ainv_fs  (.req(~agt_v_q), .onehot(a_inv_oh), .any(a_inv_any));
  ttg_onehot_to_idx #(.N(AGT_N), .IDXW(5)) u_ainv_idx (.onehot(a_inv_oh), .idx(a_inv_idx));
  assign a_plru_vict = plru32_victim(agt_plru_q);
  assign a_vict      = a_inv_any ? a_inv_idx : a_plru_vict;
  assign a_vict_oh   = a_inv_any ? a_inv_oh  : (32'd1 << a_plru_vict);

  logic        pr_cmt_v, do_promote, do_trigger;
  logic [11:0] pr_cmt_pch;
  logic [5:0]  pr_cmt_off;
  logic [63:0] pr_cmt_mask;

  always_comb begin
    // Disjointness invariant (AGT ∩ FT == ∅): f_prom_hit_raw == 1 guarantees !a_hit
    do_promote = trig_v && f_prom_hit_raw;
    do_trigger = trig_v && !a_hit && !f_hit;

    ft_v_d          = ft_v_q;
    ft_ptr_d        = ft_ptr_q;
    agt_v_d         = agt_v_ev;
    agt_has_other_d = agt_has_other_q & ~ev_match;
    agt_plru_d      = agt_plru_q;
    for (int i = 0; i < FT_N; i++) begin
      ft_reg_d[i] = ft_reg_q[i];
      ft_pch_d[i] = ft_pch_q[i];
      ft_off_d[i] = ft_off_q[i];
    end
    for (int i = 0; i < AGT_N; i++) begin
      agt_reg_d[i]  = agt_reg_q[i];
      agt_pch_d[i]  = agt_pch_q[i];
      agt_off_d[i]  = agt_off_q[i];
      agt_mask_d[i] = agt_mask_q[i];
      if (a_hit_slot[i]) begin
        agt_mask_d[i]      = agt_mask_q[i] | toff_mask;
        agt_has_other_d[i] = agt_has_other_q[i] || (toff != agt_off_q[i]);
      end else if (do_promote && a_vict_oh[i]) begin
        agt_v_d[i]         = 1'b1;
        agt_has_other_d[i] = (f_hit_off != toff);
        agt_reg_d[i]       = treg;
        agt_pch_d[i]       = f_hit_pch;
        agt_off_d[i]       = f_hit_off;
        agt_mask_d[i]      = prom_mask;
      end
    end

    // Double-commit guard: post-evict agt_v_ev[a_vict] suppresses pr_cmt_v if a_vict == ev_idx
    pr_cmt_pch  = agt_pch_q[a_vict];
    pr_cmt_off  = agt_off_q[a_vict];
    pr_cmt_mask = agt_mask_q[a_vict];
    pr_cmt_v    = do_promote && |(a_vict_oh & agt_v_ev & agt_has_other_q);

    pred_pend_v_d   = pred_consume ? 1'b0 : pred_pend_v_q;
    pred_pend_reg_d = pred_pend_reg_q;
    pred_pend_pch_d = pred_pend_pch_q;
    pred_pend_off_d = pred_pend_off_q;

    if (a_hit) begin
      agt_plru_d = plru32_update(agt_plru_q, a_idx);
    end else if (do_promote) begin
      agt_plru_d = plru32_update(agt_plru_q, a_vict);
      ft_v_d     = ft_v_q & ~f_match_raw;
    end else if (do_trigger) begin
      ft_v_d[ft_ptr_q]   = 1'b1;
      ft_reg_d[ft_ptr_q] = treg;
      ft_pch_d[ft_ptr_q] = trig_pch;
      ft_off_d[ft_ptr_q] = toff;
      ft_ptr_d           = ft_ptr_q + 5'd1;
      pred_pend_v_d      = 1'b1;
      pred_pend_reg_d    = treg;
      pred_pend_pch_d    = trig_pch;
      pred_pend_off_d    = toff;
    end
  end

  // Parallel 2-push commit FIFO update (evict_q strictly ordered before promote)
  always_comb begin
    logic [2:0] cmt_p_cnt_p1, cmt_p_cnt_p2;
    logic [1:0] pr_slot;
    logic       do_ev_push, do_pr_push, pr_has_room;

    for (int i = 0; i < CMTQ_N; i++) begin
      cmt_p_pch[i]  = (cmt_pop && (i + 1 < CMTQ_N)) ? cmt_q_pch_q[i + 1]  : cmt_q_pch_q[i];
      cmt_p_off[i]  = (cmt_pop && (i + 1 < CMTQ_N)) ? cmt_q_off_q[i + 1]  : cmt_q_off_q[i];
      cmt_p_mask[i] = (cmt_pop && (i + 1 < CMTQ_N)) ? cmt_q_mask_q[i + 1] : cmt_q_mask_q[i];
    end
    cmt_p_cnt    = (cmt_pop && (cmt_cnt_q != 3'd0)) ? (cmt_cnt_q - 3'd1) : cmt_cnt_q;
    cmt_p_cnt_p1 = cmt_p_cnt + 3'd1;
    cmt_p_cnt_p2 = cmt_p_cnt + 3'd2;

    do_ev_push  = ev_cmt_v && (cmt_p_cnt < 3'(CMTQ_N));
    pr_slot     = do_ev_push ? cmt_p_cnt_p1[1:0] : cmt_p_cnt[1:0];
    pr_has_room = do_ev_push ? (cmt_p_cnt_p1 < 3'(CMTQ_N)) : (cmt_p_cnt < 3'(CMTQ_N));
    do_pr_push  = pr_cmt_v && pr_has_room;

    for (int i = 0; i < CMTQ_N; i++) begin
      cmt_q_pch_d[i]  = cmt_p_pch[i];
      cmt_q_off_d[i]  = cmt_p_off[i];
      cmt_q_mask_d[i] = cmt_p_mask[i];
      if (do_ev_push && (cmt_p_cnt[1:0] == 2'(i))) begin
        cmt_q_pch_d[i]  = ev_cmt_pch;
        cmt_q_off_d[i]  = ev_cmt_off;
        cmt_q_mask_d[i] = ev_cmt_mask;
      end else if (do_pr_push && (pr_slot == 2'(i))) begin
        cmt_q_pch_d[i]  = pr_cmt_pch;
        cmt_q_off_d[i]  = pr_cmt_off;
        cmt_q_mask_d[i] = pr_cmt_mask;
      end
    end

    if (do_ev_push && do_pr_push)      cmt_cnt_d = cmt_p_cnt_p2;
    else if (do_ev_push || do_pr_push) cmt_cnt_d = cmt_p_cnt_p1;
    else                               cmt_cnt_d = cmt_p_cnt;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      evict_v_q     <= 1'b0;
      evict_reg_q   <= '0;
      ft_v_q        <= '0;
      ft_ptr_q      <= 5'd0;
      agt_v_q         <= '0;
      agt_has_other_q <= '0;
      agt_plru_q      <= 31'd0;
      pred_pend_v_q   <= 1'b0;
      cmt_cnt_q       <= 3'd0;
    end else begin
      evict_v_q       <= evict_v;
      evict_reg_q     <= evict_reg;
      ft_v_q          <= ft_v_d;
      ft_ptr_q        <= ft_ptr_d;
      agt_v_q         <= agt_v_d;
      agt_has_other_q <= agt_has_other_d;
      agt_plru_q      <= agt_plru_d;
      pred_pend_v_q   <= pred_pend_v_d;
      cmt_cnt_q       <= cmt_cnt_d;
    end
  end

  always_ff @(posedge clk) begin
    pred_pend_reg_q <= pred_pend_reg_d;
    pred_pend_pch_q <= pred_pend_pch_d;
    pred_pend_off_q <= pred_pend_off_d;
    for (int i = 0; i < FT_N; i++) begin
      ft_reg_q[i] <= ft_reg_d[i];
      ft_pch_q[i] <= ft_pch_d[i];
      ft_off_q[i] <= ft_off_d[i];
    end
    for (int i = 0; i < AGT_N; i++) begin
      agt_reg_q[i]  <= agt_reg_d[i];
      agt_pch_q[i]  <= agt_pch_d[i];
      agt_off_q[i]  <= agt_off_d[i];
      agt_mask_q[i] <= agt_mask_d[i];
    end
    for (int i = 0; i < CMTQ_N; i++) begin
      cmt_q_pch_q[i]  <= cmt_q_pch_d[i];
      cmt_q_off_q[i]  <= cmt_q_off_d[i];
      cmt_q_mask_q[i] <= cmt_q_mask_d[i];
    end
  end

`ifndef SYNTHESIS
  logic             ev_any;
  assign ev_any = |ev_match;
  logic             sva_post_rst_q;
  logic [AGT_N-1:0] sva_a_match_ref;
  always_ff @(posedge clk) begin
    if (!rst_n) sva_post_rst_q <= 1'b1;
    else        sva_post_rst_q <= 1'b0;
  end
  always_comb begin
    for (int i = 0; i < AGT_N; i++) begin
      sva_a_match_ref[i] = trig_v && agt_v_ev[i] && (agt_reg_q[i] == treg);
    end
  end
  // Synchronous reset safety on registered eviction input
  assert property (@(posedge clk) disable iff (!rst_n)
    sva_post_rst_q |-> (!evict_v_q && (evict_reg_q == '0)));
  // Unique regions in AGT & FT (1-hot CAM matches) and strict AGT/FT disjointness
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(ev_match));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(a_match_raw));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(f_match_raw));
  assert property (@(posedge clk) disable iff (!rst_n) !(a_hit_raw && f_hit_raw));
  // Parallel !(evict_v_q && treg==evict_reg_q) is bit-exact equivalent to post-evict agt_v_ev CAM
  assert property (@(posedge clk) disable iff (!rst_n) a_hit_slot == sva_a_match_ref);
  // Double-commit guard: when a_vict == ev_idx under ev_any, pr_cmt_v MUST be suppressed
  assert property (@(posedge clk) disable iff (!rst_n)
    (ev_any && ev_match[a_vict]) |-> !pr_cmt_v);
  // Disjointness implies evict_q hitting treg never coincides with do_promote
  assert property (@(posedge clk) disable iff (!rst_n)
    (ev_any && ev_blocks_trig) |-> !do_promote);
  // Commit queue count bound
  assert property (@(posedge clk) disable iff (!rst_n)
    cmt_cnt_q <= 3'(CMTQ_N));
  // 1b/slot agt_has_other_q equivalence to 64b mask check
  for (genvar gi = 0; gi < AGT_N; gi++) begin : g_has_other_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      agt_v_q[gi] |-> (agt_has_other_q[gi] == ((agt_mask_q[gi] & ~(64'd1 << agt_off_q[gi])) != 64'd0)));
  end
`endif
endmodule
`default_nettype wire
