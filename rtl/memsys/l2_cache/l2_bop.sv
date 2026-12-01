`default_nettype none
// Ref: MemSubSystem/include/Bop.h + axi-interconnect-kit/axi_interconnect/AXI_L2.cpp (step_prefetchers)
// Private L2 Best-Offset Prefetcher (26 offsets, 256-entry RR table, 8-entry deduplicated candidate queue).
module l2_bop
  import l2_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        pop_head,
  input  logic        fill_v,
  input  logic        fill_pf,
  input  logic [25:0] fill_line,
  input  logic        trig_v,
  input  logic [25:0] trig_line,
  output logic        q_empty,
  output logic [25:0] q_head_line
);
  localparam logic [5:0] OFF_ROM [L2_BOP_OFFS] = '{
    6'd1,  6'd2,  6'd3,  6'd4,  6'd5,  6'd6,  6'd8,  6'd9,  6'd10, 6'd12,
    6'd15, 6'd16, 6'd18, 6'd20, 6'd24, 6'd25, 6'd27, 6'd30, 6'd32, 6'd36,
    6'd40, 6'd45, 6'd48, 6'd50, 6'd54, 6'd60
  };

  logic [31:0]             rr_tag_q [L2_BOP_RR_SZ];
  logic [L2_BOP_RR_SZ-1:0] rr_v_q;
  logic [4:0]              score_q [L2_BOP_OFFS];
  logic [4:0]              test_q;
  logic [6:0]              round_q;
  logic [5:0]              best_q;
  logic                    on_q;

  // RR fill + probe (same-cycle fill forwarded to learn)
  logic                     rr_we, rr_hit;
  logic [31:0]              rr_wval, probe_val;
  logic [L2_BOP_RR_BITS-1:0] rr_widx, probe_idx;
  logic [5:0]               cur_off;

  always_comb begin
    rr_we     = fill_v && (fill_pf || !on_q);
    rr_wval   = fill_pf ? ({6'b0, fill_line} - {26'b0, best_q}) : {6'b0, fill_line};
    rr_widx   = rr_wval[7:0] ^ rr_wval[15:8];
    cur_off   = OFF_ROM[test_q];
    probe_val = {6'b0, trig_line} - {26'b0, cur_off};
    probe_idx = probe_val[7:0] ^ probe_val[15:8];
    if (rr_we && (rr_widx == probe_idx)) rr_hit = (rr_wval == probe_val);
    else                                 rr_hit = rr_v_q[probe_idx] && (rr_tag_q[probe_idx] == probe_val);
  end

  typedef struct packed {
    logic       v;
    logic [4:0] sc;
    logic [4:0] idx;
  } bop_cand_t;

  function automatic bop_cand_t max_bop(input bop_cand_t a, input bop_cand_t b);
    if (a.v && (!b.v || (a.sc >= b.sc))) return a;
    else                                 return b;
  endfunction

  logic [4:0] score_inc, base_best_sc, base_best_idx, best_sc, best_idx;
  logic [4:0] test_d;
  logic [6:0] round_d;
  logic [5:0] best_d;
  logic       hit_max, last_off, end_round, do_end_phase, on_d, test_wins;

  always_comb begin
    bop_cand_t b0 [32], b1 [16], b2 [8], b3 [4], b4 [2];
    /* verilator lint_off UNUSEDSIGNAL */
    bop_cand_t b5;
    /* verilator lint_on UNUSEDSIGNAL */
    for (int i = 0; i < 32; i++) begin
      if (i < L2_BOP_OFFS) b0[i] = '{v: 1'b1, sc: score_q[i], idx: 5'(i)};
      else                 b0[i] = '{v: 1'b0, sc: 5'd0,       idx: 5'd0};
    end
    for (int i = 0; i < 16; i++) b1[i] = max_bop(b0[2*i], b0[2*i+1]);
    for (int i = 0; i < 8;  i++) b2[i] = max_bop(b1[2*i], b1[2*i+1]);
    for (int i = 0; i < 4;  i++) b3[i] = max_bop(b2[2*i], b2[2*i+1]);
    for (int i = 0; i < 2;  i++) b4[i] = max_bop(b3[2*i], b3[2*i+1]);
    b5            = max_bop(b4[0], b4[1]);
    base_best_sc  = b5.sc;
    base_best_idx = b5.idx;
  end

  always_comb begin
    score_inc    = score_q[test_q] + 5'd1;
    hit_max      = rr_hit && (score_inc >= 5'(L2_BOP_SCORE_MX));
    last_off     = (test_q == 5'(L2_BOP_OFFS - 1));
    end_round    = !hit_max && last_off && (round_q + 7'd1 >= 7'(L2_BOP_ROUNDS));
    do_end_phase = trig_v && (hit_max || end_round);

    test_wins = rr_hit && ((score_inc > base_best_sc) || ((score_inc == base_best_sc) && (test_q < base_best_idx)));
    best_sc   = test_wins ? score_inc : base_best_sc;
    best_idx  = test_wins ? test_q    : base_best_idx;

    on_d    = on_q;
    best_d  = best_q;
    test_d  = test_q;
    round_d = round_q;
    if (do_end_phase) begin
      on_d = (best_sc > 5'(L2_BOP_BAD));
      if (on_d) best_d = OFF_ROM[best_idx];
      test_d  = 5'd0;
      round_d = 7'd0;
    end else if (trig_v) begin
      if (last_off) begin
        test_d  = 5'd0;
        round_d = round_q + 7'd1;
      end else begin
        test_d  = test_q + 5'd1;
      end
    end
  end

  logic [5:0]  cand_off [3];
  logic [25:0] cand_ln  [3];
  logic [2:0]  cand_ok_v;
  logic [1:0]  cand_sel;
  logic        cand_ok;

  always_comb begin
    cand_off[0] = best_q;
    cand_off[1] = OFF_ROM[base_best_idx];
    cand_off[2] = cur_off;

    for (int c = 0; c < 3; c++) begin
      logic [31:0] s;
      s            = {6'b0, trig_line} + {26'b0, cand_off[c]};
      cand_ln[c]   = s[25:0];
      cand_ok_v[c] = (s[31:6] == {6'b0, trig_line[25:6]}) && l2_ram_line_ok(s[25:0]);
    end

    if (do_end_phase && on_d) begin
      cand_sel = test_wins ? 2'd2 : 2'd1;
      cand_ok  = trig_v && (test_wins ? cand_ok_v[2] : cand_ok_v[1]);
    end else begin
      cand_sel = 2'd0;
      cand_ok  = trig_v && on_d && cand_ok_v[0];
    end
  end

  l2_pfq #(.N(L2_BOP_Q), .NCAND(3), .W(26), .RST_LINES(1'b1)) u_q (
    .clk, .rst_n, .pop(pop_head), .push_v(cand_ok), .cand_line(cand_ln), .cand_sel,
    .empty(q_empty), .head(q_head_line)
  );

  always_ff @(posedge clk) begin
    if (rr_we) rr_tag_q[rr_widx] <= rr_wval;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rr_v_q <= '0;
      for (int i = 0; i < L2_BOP_OFFS; i++) score_q[i] <= '0;
      test_q  <= '0;
      round_q <= '0;
      best_q  <= 6'd1;
      on_q    <= 1'b1;
    end else begin
      if (rr_we) rr_v_q[rr_widx] <= 1'b1;
      if (do_end_phase) begin
        for (int i = 0; i < L2_BOP_OFFS; i++) score_q[i] <= '0;
      end else if (trig_v && rr_hit) begin
        score_q[test_q] <= score_inc;
      end
      test_q  <= test_d;
      round_q <= round_d;
      best_q  <= best_d;
      on_q    <= on_d;
    end
  end
endmodule
`default_nettype wire
