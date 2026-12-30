`default_nettype none
// Ref: MemSubSystem/include/BopHw.h + axi-interconnect-kit/axi_interconnect/AXI_L2.cpp (Wave 3B W4)
// 2-stage pipelined Private L2 Best-Offset Prefetcher (26 offsets, 256-entry 19b bijective RR, 8-entry dedup FIFO):
// - Stage 1: RR table write + probe (same-cycle fill forwarding) using pre-registered s1_off_q,
//            plus parallel 6-bit intra-page candidate pre-compute (using registered best_q / on_q).
//            Bijection proof: idx = val[7:0] ^ val[15:8] uniquely recovers val[7:0] from idx and val[15:8],
//            so comparing 19b tag val[26:8] at matching idx is unconditionally bit-exact to 27b val[26:0].
// - Stage 2: 10-FF running-max (cur_best_sc_q, cur_best_idx_q) + phase FSM in parallel with NCAND=1 l2_pfq push.
module l2_bop
  import l2_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic                 pop_head,
  input  logic                 fill_v,
  input  logic                 fill_pf,
  input  logic [L2_LINE_W-1:0] fill_line,
  input  logic                 trig_v,
  input  logic [L2_LINE_W-1:0] trig_line,
  output logic                 q_empty,
  output logic [L2_LINE_W-1:0] q_head_line
);
  localparam int RR_VAL_W = L2_LINE_W + 1;
  localparam int RR_TAG_W = RR_VAL_W - L2_BOP_RR_BITS;
  localparam logic [5:0] OFF_ROM [L2_BOP_OFFS] = '{
    6'd1,  6'd2,  6'd3,  6'd4,  6'd5,  6'd6,  6'd8,  6'd9,  6'd10, 6'd12,
    6'd15, 6'd16, 6'd18, 6'd20, 6'd24, 6'd25, 6'd27, 6'd30, 6'd32, 6'd36,
    6'd40, 6'd45, 6'd48, 6'd50, 6'd54, 6'd60
  };

  // Stage 1 state (bijective RR tag: val[RR_VAL_W-1:8], lossless since idx = val[7:0] ^ val[15:8])
  logic [RR_TAG_W-1:0]           rr_tag_q [L2_BOP_RR_SZ];
  logic [L2_BOP_RR_SZ-1:0]       rr_v_q;
  logic [4:0]                    s1_test_q, s1_test_d;
  logic [5:0]                    s1_off_q, s1_off_d;

  // Stage 1 -> Stage 2 pipeline registers (sync reset for 4-state X-safety)
  logic                 p1_v_q;
  logic                 p1_rr_hit_q;
  logic [4:0]           p1_test_q;
  logic                 p1_cand_ok_q;
  logic [L2_LINE_W-1:0] p1_cand_ln_q;

  // Stage 2 state (P1-1: 10-FF running-max replaces 5-level 32-leaf max-tree; 0-cycle exact since score_q is monotone)
  logic [L2_BOP_OFFS-1:0][4:0]   score_q;
  logic [4:0]                    cur_best_sc_q, cur_best_idx_q;
  logic [4:0]                    step_q, step_d;
  logic [6:0]                    round_q, round_d;
  logic [5:0]                    best_q, best_d;
  logic                          on_q, on_d;

  // =========================================================================
  // Stage 1: RR Fill + Probe & Parallel 6-bit Intra-Page Candidate Precompute
  // =========================================================================
  logic                      rr_we, rr_hit_arr, rr_hit;
  logic [RR_VAL_W-1:0]       rr_wval, probe_val;
  logic [L2_BOP_RR_BITS-1:0] rr_widx, probe_idx;
  logic [6:0]                off_sum;
  logic [L2_LINE_W-1:0]      cand_ln_s1;
  logic                      cand_ok_s1;

  always_comb begin
    rr_we      = fill_v && (fill_pf || !on_q);
    rr_wval    = fill_pf ? ({1'b0, fill_line} - {{(RR_VAL_W-6){1'b0}}, best_q}) : {1'b0, fill_line};
    rr_widx    = rr_wval[7:0] ^ rr_wval[15:8];

    probe_val  = {1'b0, trig_line} - {{(RR_VAL_W-6){1'b0}}, s1_off_q};
    probe_idx  = probe_val[7:0] ^ probe_val[15:8];
    rr_hit_arr = rr_v_q[probe_idx] && (rr_tag_q[probe_idx] == probe_val[RR_VAL_W-1:8]);
    rr_hit     = (rr_we && (rr_widx == probe_idx)) ? (rr_wval[RR_VAL_W-1:8] == probe_val[RR_VAL_W-1:8]) : rr_hit_arr;

    off_sum    = {1'b0, trig_line[5:0]} + {1'b0, best_q};
    cand_ln_s1 = {trig_line[L2_LINE_W-1:6], off_sum[5:0]};
    cand_ok_s1 = trig_v && on_q && !off_sum[6] && l2_ram_line_ok(cand_ln_s1);

    s1_test_d  = trig_v ? ((s1_test_q == 5'(L2_BOP_OFFS - 1)) ? 5'd0 : (s1_test_q + 5'd1)) : s1_test_q;
    s1_off_d   = OFF_ROM[s1_test_d];
  end

  // =========================================================================
  // Stage 2A: Score Update & Phase-End Selection (10-FF running-max, 0-cycle exact)
  // =========================================================================
  logic [4:0] score_inc, best_sc, best_idx;
  logic       hit_max, last_step, end_round, do_end_phase, test_wins;

  always_comb begin
    score_inc    = score_q[p1_test_q] + 5'd1;
    hit_max      = p1_rr_hit_q && (score_inc >= 5'(L2_BOP_SCORE_MX));
    last_step    = (step_q == 5'(L2_BOP_OFFS - 1));
    end_round    = !hit_max && last_step && (round_q + 7'd1 >= 7'(L2_BOP_ROUNDS));
    do_end_phase = p1_v_q && (hit_max || end_round);

    test_wins = p1_rr_hit_q &&
                ((score_inc > cur_best_sc_q) || ((score_inc == cur_best_sc_q) && (p1_test_q < cur_best_idx_q)));
    best_sc   = test_wins ? score_inc : cur_best_sc_q;
    best_idx  = test_wins ? p1_test_q : cur_best_idx_q;

    on_d    = on_q;
    best_d  = best_q;
    step_d  = step_q;
    round_d = round_q;
    if (do_end_phase) begin
      on_d = (best_sc > 5'(L2_BOP_BAD));
      if (on_d) best_d = OFF_ROM[best_idx];
      step_d  = 5'd0;
      round_d = 7'd0;
    end else if (p1_v_q) begin
      if (last_step) begin
        step_d  = 5'd0;
        round_d = round_q + 7'd1;
      end else begin
        step_d  = step_q + 5'd1;
      end
    end
  end

  // =========================================================================
  // Stage 2B: Deduplicated Candidate Queue (pure-FF inputs from Stage 1)
  // =========================================================================
  logic [L2_LINE_W-1:0] cand_lines [1];
  logic                 q_near_full_unused;
  assign cand_lines[0] = p1_cand_ln_q;

  l2_pfq #(.N(L2_BOP_Q), .NCAND(1), .W(L2_LINE_W)) u_q (
    .clk, .rst_n, .pop(pop_head), .push_v(p1_cand_ok_q), .cand_line(cand_lines), .cand_sel(1'b0),
    .empty(q_empty), .head(q_head_line), .near_full(q_near_full_unused)
  );
  logic unused_ok;
  assign unused_ok = &{1'b0, q_near_full_unused};

  // =========================================================================
  // Sequential Registers
  // =========================================================================
  always_ff @(posedge clk) begin
    if (rr_we) rr_tag_q[rr_widx] <= rr_wval[RR_VAL_W-1:8];
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rr_v_q       <= '0;
      s1_test_q    <= 5'd0;
      s1_off_q     <= OFF_ROM[0];
      p1_v_q       <= 1'b0;
      p1_rr_hit_q  <= 1'b0;
      p1_test_q    <= 5'd0;
      p1_cand_ok_q <= 1'b0;
      p1_cand_ln_q <= '0;
      score_q        <= '0;
      cur_best_sc_q  <= 5'd0;
      cur_best_idx_q <= 5'd0;
      step_q         <= 5'd0;
      round_q        <= 7'd0;
      best_q         <= 6'd1;
      on_q           <= 1'b1;
    end else begin
      if (rr_we) rr_v_q[rr_widx] <= 1'b1;
      s1_test_q    <= s1_test_d;
      s1_off_q     <= s1_off_d;
      p1_v_q       <= trig_v;
      p1_rr_hit_q  <= trig_v && rr_hit;
      p1_test_q    <= s1_test_q;
      p1_cand_ok_q <= cand_ok_s1;
      p1_cand_ln_q <= cand_ln_s1;
      if (do_end_phase) begin
        score_q        <= '0;
        cur_best_sc_q  <= 5'd0;
        cur_best_idx_q <= 5'd0;
      end else if (p1_v_q && p1_rr_hit_q) begin
        score_q[p1_test_q] <= score_inc;
        cur_best_sc_q      <= best_sc;
        cur_best_idx_q     <= best_idx;
      end
      step_q       <= step_d;
      round_q      <= round_d;
      best_q       <= best_d;
      on_q         <= on_d;
    end
  end

`ifndef SYNTHESIS
  logic [4:0] sva_best_sc, sva_best_idx;
  always_comb begin
    sva_best_sc  = score_q[0];
    sva_best_idx = 5'd0;
    for (int i = 1; i < L2_BOP_OFFS; i++) begin
      if (score_q[i] > sva_best_sc) begin
        sva_best_sc  = score_q[i];
        sva_best_idx = 5'(i);
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) s1_test_q < 5'(L2_BOP_OFFS));
  assert property (@(posedge clk) disable iff (!rst_n) p1_test_q < 5'(L2_BOP_OFFS));
  assert property (@(posedge clk) disable iff (!rst_n) step_q    < 5'(L2_BOP_OFFS));
  assert property (@(posedge clk) disable iff (!rst_n) s1_off_q == OFF_ROM[s1_test_q]);
  assert property (@(posedge clk) disable iff (!rst_n)
    (cur_best_sc_q == sva_best_sc) && (cur_best_idx_q == sva_best_idx));
`endif
endmodule
`default_nettype wire
