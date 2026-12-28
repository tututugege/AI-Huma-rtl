`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L2.cpp  bop_q / bingo_q (deduplicated FIFO, drops oldest on full)
// Parameterized deduplicated prefetch candidate FIFO for L2 BOP and Bingo.
module ref_l2_pfq #(
  parameter int N         = 8,
  parameter int NCAND     = 1,
  parameter int W         = 26,
  parameter int SELW      = (NCAND > 1) ? $clog2(NCAND) : 1
) (
  input  logic            clk,
  input  logic            rst_n,
  input  logic            pop,
  input  logic            push_v,
  input  logic [W-1:0]    cand_line [NCAND],
  input  logic [SELW-1:0] cand_sel,
  output logic            empty,
  output logic [W-1:0]    head
);
  localparam int CW = $clog2(N + 1);
  localparam int IW = $clog2(N);

  logic [W-1:0]     q_line_q [N];
  logic [N-1:0]     q_valid_q, valid_p, valid_d;
  logic [IW-1:0]    head_q, head_p, head_d;
  logic [IW-1:0]    tail_q, tail_d;
  logic [CW-1:0]    q_cnt_q, cnt_p, cnt_d;
  logic [NCAND-1:0] dup_v;
  logic             q_push;

  assign empty = (q_cnt_q == '0);
  assign head  = q_line_q[head_q];

  always_comb begin
    valid_p = pop ? (q_valid_q & ~(N'(1) << head_q)) : q_valid_q;
    head_p  = pop ? (head_q + IW'(1)) : head_q;
    cnt_p   = pop ? (q_cnt_q - CW'(1)) : q_cnt_q;

    for (int c = 0; c < NCAND; c++) begin
      dup_v[c] = 1'b0;
      for (int i = 0; i < N; i++) begin
        if (valid_p[i] && (q_line_q[i] == cand_line[c])) dup_v[c] = 1'b1;
      end
    end
    q_push = push_v && !dup_v[cand_sel];

    head_d  = head_p;
    tail_d  = tail_q;
    valid_d = valid_p;
    cnt_d   = cnt_p;
    if (q_push) begin
      tail_d = tail_q + IW'(1);
      if (cnt_p == CW'(N)) begin
        // Full: drop oldest (tail_q == head_p for power-of-2 ring buffer)
        head_d = head_p + IW'(1);
      end else begin
        valid_d = valid_p | (N'(1) << tail_q);
        cnt_d   = cnt_p + CW'(1);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      q_valid_q <= '0;
      head_q    <= '0;
      tail_q    <= '0;
      q_cnt_q   <= '0;
    end else begin
      q_valid_q <= valid_d;
      head_q    <= head_d;
      tail_q    <= tail_d;
      q_cnt_q   <= cnt_d;
    end
  end

  always_ff @(posedge clk) begin
    if (q_push) q_line_q[tail_q] <= cand_line[cand_sel];
  end
endmodule
`default_nettype wire
