`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L2.cpp  bop_q / bingo_q (deduplicated FIFO, drops oldest on full)
// Parameterized deduplicated prefetch candidate FIFO for L2 BOP and Bingo.
module l2_pfq #(
  parameter int N         = 8,
  parameter int NCAND     = 1,
  parameter int W         = 26,
  parameter bit RST_LINES = 1'b1,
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

  logic [W-1:0]     q_line_q [N], q_p [N], q_d [N];
  logic [CW-1:0]    q_cnt_q, cnt_p, cnt_d;
  logic [NCAND-1:0] dup_v;
  logic             q_push;

  assign empty = (q_cnt_q == '0);
  assign head  = q_line_q[0];

  always_comb begin
    for (int i = 0; i < N; i++) q_p[i] = (pop && (i + 1 < N)) ? q_line_q[i + 1] : q_line_q[i];
    cnt_p = pop ? (q_cnt_q - CW'(1)) : q_cnt_q;

    for (int c = 0; c < NCAND; c++) begin
      dup_v[c] = 1'b0;
      for (int i = 0; i < N; i++) if ((CW'(i) < cnt_p) && (q_p[i] == cand_line[c])) dup_v[c] = 1'b1;
    end
    q_push = push_v && !dup_v[cand_sel];

    for (int i = 0; i < N; i++) q_d[i] = q_p[i];
    cnt_d = cnt_p;
    if (q_push) begin
      if (cnt_p == CW'(N)) begin
        for (int i = 0; i < N - 1; i++) q_d[i] = q_p[i + 1];
        q_d[N - 1] = cand_line[cand_sel];
      end else begin
        q_d[cnt_p[IW-1:0]] = cand_line[cand_sel];
        cnt_d = cnt_p + CW'(1);
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) q_cnt_q <= '0;
    else        q_cnt_q <= cnt_d;
  end

  if (RST_LINES) begin : g_rst
    always_ff @(posedge clk) begin
      if (!rst_n) for (int i = 0; i < N; i++) q_line_q[i] <= '0;
      else        for (int i = 0; i < N; i++) q_line_q[i] <= q_d[i];
    end
  end else begin : g_nrst
    always_ff @(posedge clk) begin
      for (int i = 0; i < N; i++) q_line_q[i] <= q_d[i];
    end
  end
endmodule
`default_nettype wire
