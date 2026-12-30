`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L2.cpp  bop_q / bingo_q (deduplicated FIFO, drops oldest on full)
// Parameterized deduplicated prefetch candidate FIFO for L2 BOP and Bingo.
// Wave 10 H4b (0-cycle):
// - Pure-FF head mirror (head_val_q) & empty_q eliminate the N:1 head read mux from the l2_cache arb loop.
// - Pure-FF dedup CAM computes dup_no_pop / dup_pop (using 1-hot head_oh_q) completely off pop.
// - Precomputed pop=0 / pop=1 next-states reduce the pop -> FF path inside l2_pfq to a single late 2:1 mux.
module l2_pfq #(
  parameter int N         = 8,
  parameter int NCAND     = 1,
  parameter int W         = 26,
  parameter int BP_THR    = N,
  parameter int SELW      = (NCAND > 1) ? $clog2(NCAND) : 1
) (
  input  logic            clk,
  input  logic            rst_n,
  input  logic            pop,
  input  logic            push_v,
  input  logic [W-1:0]    cand_line [NCAND],
  input  logic [SELW-1:0] cand_sel,
  output logic            empty,
  output logic [W-1:0]    head,
  output logic            near_full
);
  localparam int CW = $clog2(N + 1);

  logic [W-1:0]     q_line_q [N];
  logic [N-1:0]     q_valid_q, valid_d0, valid_d1, valid_d;
  logic [N-1:0]     head_oh_q, head_oh_p1, head_oh_d0, head_oh_d1, head_oh_d;
  logic [N-1:0]     tail_oh_q, tail_oh_p1, tail_oh_d0, tail_oh_d1, tail_oh_d;
  logic [CW-1:0]    q_cnt_q, cnt_d0, cnt_d1, cnt_d;
  logic             empty_q, empty_d;
  logic [W-1:0]     head_val_q, head_val_d0, head_val_d1, head_val_d;
  logic [W-1:0]     head_p1_val;
  logic [W-1:0]     cand_sel_line;
  logic [NCAND-1:0] dup_no_pop, dup_pop;
  logic             q_push_no_pop, q_push_pop, q_push;

  assign empty      = empty_q;
  assign head       = head_val_q;
  assign near_full  = (q_cnt_q >= CW'(BP_THR));
  assign head_oh_p1 = {head_oh_q[N-2:0], head_oh_q[N-1]};
  assign tail_oh_p1 = {tail_oh_q[N-2:0], tail_oh_q[N-1]};

  // Pre-read head+1 entry from pure FFs via balanced 1-hot mux (zero dependency on pop or q_push)
  ttg_onehot_mux #(.N(N), .W(W)) u_head_p1_mux (
    .sel  (head_oh_p1),
    .data (q_line_q),
    .out  (head_p1_val)
  );

  always_comb begin
    logic [N-1:0]  valid_p1;
    logic [CW-1:0] cnt_p1;
    logic          is_full, is_zero, is_one;

    cand_sel_line = cand_line[cand_sel];

    // Pure-FF dedup CAM (zero dependency on pop!)
    for (int c = 0; c < NCAND; c++) begin
      logic [N-1:0] eq_raw;
      for (int i = 0; i < N; i++) begin
        eq_raw[i] = q_valid_q[i] && (q_line_q[i] == cand_line[c]);
      end
      dup_no_pop[c] = |eq_raw;
      dup_pop[c]    = |(eq_raw & ~head_oh_q);
    end
    q_push_no_pop = push_v && !dup_no_pop[cand_sel];
    q_push_pop    = push_v && !dup_pop[cand_sel];
    q_push        = pop ? q_push_pop : q_push_no_pop;

    is_full = (q_cnt_q == CW'(N));
    is_zero = empty_q;
    is_one  = (q_cnt_q == CW'(1));

    // Branch 0: pop == 0 (pure FF!)
    head_oh_d0  = (q_push_no_pop && is_full) ? head_oh_p1 : head_oh_q;
    tail_oh_d0  = q_push_no_pop              ? tail_oh_p1 : tail_oh_q;
    valid_d0    = (q_push_no_pop && !is_full) ? (q_valid_q | tail_oh_q) : q_valid_q;
    cnt_d0      = (q_push_no_pop && !is_full) ? (q_cnt_q + CW'(1))      : q_cnt_q;
    head_val_d0 = (q_push_no_pop && is_zero) ? cand_sel_line :
                  (q_push_no_pop && is_full) ? head_p1_val   : head_val_q;

    // Branch 1: pop == 1 (pure FF! Note pop implies q_cnt_q >= 1 so cnt_p1 = q_cnt_q - 1 <= N - 1 < N)
    valid_p1    = q_valid_q & ~head_oh_q;
    cnt_p1      = q_cnt_q - CW'(1);
    head_oh_d1  = head_oh_p1;
    tail_oh_d1  = q_push_pop ? tail_oh_p1 : tail_oh_q;
    valid_d1    = q_push_pop ? (valid_p1 | tail_oh_q) : valid_p1;
    cnt_d1      = q_push_pop ? q_cnt_q : cnt_p1;
    head_val_d1 = (q_push_pop && is_one) ? cand_sel_line : head_p1_val;

    // Single late 2:1 mux on pop
    head_oh_d   = pop ? head_oh_d1  : head_oh_d0;
    tail_oh_d   = pop ? tail_oh_d1  : tail_oh_d0;
    valid_d     = pop ? valid_d1    : valid_d0;
    cnt_d       = pop ? cnt_d1      : cnt_d0;
    empty_d     = pop ? (!q_push_pop && is_one) : (!q_push_no_pop && is_zero);
    head_val_d  = pop ? head_val_d1 : head_val_d0;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      q_valid_q  <= '0;
      head_oh_q  <= N'(1);
      tail_oh_q  <= N'(1);
      q_cnt_q    <= '0;
      empty_q    <= 1'b1;
      head_val_q <= '0;
    end else begin
      q_valid_q  <= valid_d;
      head_oh_q  <= head_oh_d;
      tail_oh_q  <= tail_oh_d;
      q_cnt_q    <= cnt_d;
      empty_q    <= empty_d;
      head_val_q <= head_val_d;
    end
  end

  always_ff @(posedge clk) begin
    for (int i = 0; i < N; i++) begin
      if (q_push && tail_oh_q[i]) q_line_q[i] <= cand_sel_line;
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(pop && empty_q));
  assert property (@(posedge clk) disable iff (!rst_n) empty_q == (q_cnt_q == '0));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot(head_oh_q));
  assert property (@(posedge clk) disable iff (!rst_n) $onehot(tail_oh_q));
  for (genvar gi = 0; gi < N; gi++) begin : g_pfq_sva
    assert property (@(posedge clk) disable iff (!rst_n)
      (!empty_q && head_oh_q[gi]) |-> (head_val_q == q_line_q[gi]));
  end
`endif
endmodule
`default_nettype wire
